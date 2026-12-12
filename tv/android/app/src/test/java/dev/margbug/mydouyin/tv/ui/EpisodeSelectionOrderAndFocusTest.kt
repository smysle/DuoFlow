package dev.margbug.mydouyin.tv.ui

import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.size
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.ui.Modifier
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.assertIsFocused
import androidx.compose.ui.test.hasClickAction
import androidx.compose.ui.test.hasText
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.unit.dp
import dev.margbug.mydouyin.tv.core.CoreClient
import dev.margbug.mydouyin.tv.core.CoreEndpoint
import dev.margbug.mydouyin.tv.core.CoreJson
import dev.margbug.mydouyin.tv.core.Detail
import dev.margbug.mydouyin.tv.core.Episode
import dev.margbug.mydouyin.tv.core.MediaCard
import dev.margbug.mydouyin.tv.core.Mode
import dev.margbug.mydouyin.tv.core.PlayRequest
import dev.margbug.mydouyin.tv.core.PlaySession
import dev.margbug.mydouyin.tv.core.Route
import dev.margbug.mydouyin.tv.core.RouteOption
import dev.margbug.mydouyin.tv.player.currentEpisodeListIndex
import dev.margbug.mydouyin.tv.remote.KeyInput
import dev.margbug.mydouyin.tv.remote.KeyPhase
import dev.margbug.mydouyin.tv.remote.LongPhase
import dev.margbug.mydouyin.tv.remote.RemoteKey
import dev.margbug.mydouyin.tv.remote.RemoteState
import dev.margbug.mydouyin.tv.remote.UiIntent
import java.util.concurrent.CopyOnWriteArrayList
import kotlinx.serialization.encodeToString
import okhttp3.mockwebserver.Dispatcher
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import okhttp3.mockwebserver.RecordedRequest
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import org.robolectric.shadows.ShadowLooper

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [26], qualifiers = "w960dp-h540dp-land-xhdpi")
class EpisodeSelectionOrderAndFocusTest {

    @get:Rule
    val composeRule = createComposeRule()

    private lateinit var server: MockWebServer
    private val recordedPlayRequests = CopyOnWriteArrayList<PlayRequest>()
    private val createdVms = mutableListOf<AppViewModel>()
    private lateinit var detailPayload: Detail

    @Before
    fun setUp() {
        recordedPlayRequests.clear()
        val episodes = List(70) { i ->
            Episode(index = i, id = "ep-${i + 1}", title = "第${i + 1}集")
        }
        val card = MediaCard(source = Mode.TVBOX, id = "drama-559", title = "长剧集测试", totalEpisodes = 70)
        detailPayload = Detail(
            card = card,
            routes = listOf(Route(id = "r1", name = "默认线路", episodes = episodes)),
            resumeRouteId = "r1",
            resumeEpisodeIndex = 34,
            resumePositionSec = 125,
        )
        server = MockWebServer()
        server.dispatcher = object : Dispatcher() {
            override fun dispatch(request: RecordedRequest): MockResponse {
                return when (request.requestUrl?.encodedPath) {
                    "/api/v1/modes/${detailPayload.card!!.source.id}/detail" -> MockResponse()
                        .setResponseCode(200)
                        .setBody(CoreJson.encodeToString(detailPayload))
                    "/api/v1/play" -> {
                        val req = CoreJson.decodeFromString(PlayRequest.serializer(), request.body.readUtf8())
                        recordedPlayRequests.add(req)
                        val single = req.source == Mode.DOUYIN && req.routeId.isEmpty()
                        val session = PlaySession(
                            sessionId = "s-${req.episodeIndex}",
                            source = req.source,
                            id = req.id,
                            title = detailPayload.card?.title.orEmpty(),
                            streamUrl = server.url("/video.mp4").toString(),
                            routes = if (single) listOf(RouteOption("mix:12", "短剧")) else listOf(RouteOption(id = req.routeId, active = true)),
                            episodes = if (single) emptyList() else detailPayload.routes.first().episodes,
                            currentEpisodeIndex = req.episodeIndex,
                        )
                        MockResponse().setResponseCode(200).setBody(CoreJson.encodeToString(session))
                    }
                    else -> MockResponse().setResponseCode(200).setBody("{}")
                }
            }
        }
        server.start()
    }

    @After
    fun tearDown() {
        createdVms.forEach { vm ->
            runCatching { vm.playback.close() }
            runCatching { vm.client?.http?.connectionPool?.evictAll() }
        }
        createdVms.clear()
        server.shutdown()
    }

    private fun createReadyVm(): AppViewModel {
        val app = RuntimeEnvironment.getApplication()
        if (app.applicationInfo.nativeLibraryDir == null) {
            app.applicationInfo.nativeLibraryDir = app.cacheDir.absolutePath
        }
        val vm = AppViewModel(app)
        createdVms.add(vm)
        val deadline = System.currentTimeMillis() + 5_000
        while (vm.core == CoreUi.Starting && System.currentTimeMillis() < deadline) {
            Thread.sleep(10)
            ShadowLooper.idleMainLooper()
        }
        val endpoint = CoreEndpoint(apiBaseUrl = server.url("/").toString(), token = "test-token")
        AppViewModel::class.java.getDeclaredField("client").apply {
            isAccessible = true
            set(vm, CoreClient(endpoint))
        }
        val setCore = AppViewModel::class.java.declaredMethods.first { it.name == "setCore" }
        setCore.isAccessible = true
        setCore.invoke(vm, CoreUi.Ready)
        return vm
    }

    private fun pumpFrames() {
        repeat(4) {
            ShadowLooper.idleMainLooper()
            composeRule.waitForIdle()
        }
    }

    private fun waitForCondition(predicate: () -> Boolean) {
        val deadline = System.currentTimeMillis() + 5_000
        while (!predicate() && System.currentTimeMillis() < deadline) {
            Thread.sleep(15)
            ShadowLooper.idleMainLooper()
            composeRule.waitForIdle()
        }
    }

    @Test
    fun buildDetailEpisodeGroupsAndCurrentIndexPreserveOriginalEpisodeMetadata() {
        val eps = List(70) { Episode(index = it, id = "ep-${it + 1}", title = "第${it + 1}集") }
        val asc = buildDetailEpisodeGroups(eps, reversed = false)
        assertEquals(listOf("1-30", "31-60", "61-70"), asc.map { it.label })
        assertEquals(0, asc.first().episodes.first().index)
        assertEquals(69, asc.last().episodes.last().index)

        val desc = buildDetailEpisodeGroups(eps, reversed = true)
        assertEquals(listOf("70-61", "60-31", "30-1"), desc.map { it.label })
        assertEquals(69, desc.first().episodes.first().index)
        assertEquals("ep-70", desc.first().episodes.first().id)
        assertEquals(60, desc.first().episodes.last().index)
        assertEquals(0, desc.last().episodes.last().index)
        assertEquals("ep-1", desc.last().episodes.last().id)

        assertEquals(159, currentEpisodeListIndex(List(170) { Episode(index = it) }, 159))
        assertEquals(0, currentEpisodeListIndex(List(10) { Episode(index = it) }, 999))
    }

    @Test
    fun douyinShortDrawerStartsCollectionFromPlayingVideo() {
        val vm = createReadyVm()
        composeRule.setContent { CompositionLocalProvider(LocalIsTv provides true) { AppRoot(vm) } }
        composeRule.runOnIdle { vm.openCard(MediaCard(Mode.DOUYIN, "501")) }
        waitForCondition { vm.playback.session?.id == "501" }
        composeRule.runOnIdle { vm.openShortDrawer(ShortDrawerTab.COMMENTS) }
        pumpFrames()
        composeRule.onNode(hasText("从本集连播 · 短剧") and hasClickAction()).assertIsDisplayed().performClick()
        waitForCondition { recordedPlayRequests.size >= 2 }
        assertEquals("501", recordedPlayRequests[1].id)
        assertEquals("mix:12", recordedPlayRequests[1].routeId)
    }

    @Test
    fun douyinCollectionPlaysAllAndAdvancesToTheSecondVideo() {
        checkCollection(Mode.DOUYIN, "mix:12", resume = false, tv = true)
    }

    @Test
    fun biliCollectionOffersResumeAndRestartOnPhone() {
        checkCollection(Mode.BILI, "ugc_season:12", resume = true, tv = false)
    }

    private fun checkCollection(source: Mode, id: String, resume: Boolean, tv: Boolean) {
        val vm = createReadyVm()
        val card = MediaCard(source, id, title = "收藏的合集", totalEpisodes = 2)
        val ids = if (source == Mode.BILI) listOf("BV1", "BV2") else listOf("501", "502")
        val episodes = ids.mapIndexed { i, video -> Episode(index = i, id = video, title = "第${i + 1}集") }
        detailPayload = Detail(
            card = card,
            routes = listOf(Route(id = "collection", episodes = episodes)),
            resumeRouteId = "collection",
            resumeEpisodeIndex = if (resume) 1 else 0,
            resumePositionSec = if (resume) 125 else 0,
        )
        composeRule.setContent { CompositionLocalProvider(LocalIsTv provides tv) { AppRoot(vm) } }
        composeRule.runOnIdle { vm.openCard(card) }
        waitForCondition { vm.detail?.load is Load.Ready }
        pumpFrames()
        composeRule.onNodeWithText("选集 · 共 2 集").assertIsDisplayed()
        if (resume) composeRule.onNode(hasText("继续播放 第2集 02:05", substring = true)).assertIsDisplayed()
        val playAll = if (resume) "从头全部播放" else "▶ 全部播放"
        composeRule.onNode(hasText(playAll) and hasClickAction()).performClick()
        waitForCondition { vm.playback.session?.id == id }
        assertEquals(ids.first(), recordedPlayRequests.first().episodeId)
        composeRule.runOnIdle { vm.onPlaybackEnded() }
        waitForCondition { vm.playback.session?.currentEpisodeIndex == 1 }
        assertEquals(ids.last(), recordedPlayRequests.last().episodeId)
        assertEquals(ids.last(), commentTargetId(vm.playback.session!!))
        assertEquals(id, recordedPlayRequests.last().id)
    }

    @Test
    fun detailScreenOrderToggleReversesGroupsAndKeepsExactEpisodeAndResumeIds() {
        val vm = createReadyVm()
        composeRule.setContent {
            CompositionLocalProvider(LocalIsTv provides true) {
                Box(Modifier.size(960.dp, 540.dp)) {
                    AppRoot(vm)
                }
            }
        }
        composeRule.runOnIdle { vm.openDetail(detailPayload.card!!) }
        waitForCondition { vm.detail?.load is Load.Ready }
        pumpFrames()

        composeRule.onNodeWithText("选集 · 共 70 集").assertExists()
        composeRule.onNode(hasText("正序") and hasClickAction()).assertExists()
        composeRule.onNodeWithText("1-30").assertExists()
        composeRule.onNodeWithText("31-60").assertExists()
        composeRule.onNodeWithText("61-70").assertExists()

        // Toggle to descending order.
        composeRule.onNode(hasText("正序") and hasClickAction()).performClick()
        pumpFrames()

        composeRule.onNode(hasText("倒序") and hasClickAction()).assertExists()
        composeRule.onNodeWithText("70-61").assertExists()
        composeRule.onNodeWithText("60-31").assertExists()
        composeRule.onNodeWithText("30-1").assertExists()
        composeRule.onNode(hasText("第70集") and hasClickAction()).assertIsDisplayed()

        // While reversed order is active, clicking 继续播放 must still resume real episode index=34 (ep-35).
        composeRule.onNode(hasText("继续播放 第35集 02:05", substring = true) and hasClickAction()).performClick()
        waitForCondition { recordedPlayRequests.size >= 1 }
        assertEquals(34, recordedPlayRequests[0].episodeIndex)
        assertEquals("ep-35", recordedPlayRequests[0].episodeId)

        // Return to detail, toggle descending again, and click 第70集 -> must request real index=69 and id="ep-70".
        composeRule.runOnIdle { vm.onKey(KeyInput(RemoteKey.BACK, KeyPhase.DOWN)) }
        pumpFrames()
        assertEquals(RemoteState.DetailSheet, vm.remote)
        if (composeRule.onAllNodes(hasText("正序") and hasClickAction()).fetchSemanticsNodes().isNotEmpty()) {
            composeRule.onNode(hasText("正序") and hasClickAction()).performClick()
            pumpFrames()
        }
        composeRule.onNode(hasText("倒序") and hasClickAction()).assertExists()
        composeRule.onNode(hasText("第70集") and hasClickAction()).performClick()
        waitForCondition { recordedPlayRequests.size >= 2 }
        assertEquals(69, recordedPlayRequests[1].episodeIndex)
        assertEquals("ep-70", recordedPlayRequests[1].episodeId)
    }

    @Test
    fun longPlayerEpisodesTabAutoScrollsAndFocusesCurrentEpisodeOnTv() {
        val vm = createReadyVm()
        val episodes = List(170) { i ->
            Episode(index = i, id = "ep-${i + 1}", title = "第${i + 1}集")
        }
        val session = PlaySession(
            sessionId = "s-ep-160",
            source = Mode.TVBOX,
            id = "drama-170",
            title = "百集长剧",
            streamUrl = server.url("/video.mp4").toString(),
            episodes = episodes,
            currentEpisodeIndex = 159,
        )

        composeRule.setContent {
            CompositionLocalProvider(LocalIsTv provides true) {
                Box(Modifier.size(960.dp, 540.dp)) {
                    AppRoot(vm)
                }
            }
        }
        composeRule.runOnIdle {
            vm.intent(UiIntent.PlayLong(live = false))
            vm.playback.applyOpenedState(session, PlayRequest(Mode.TVBOX, "drama-170", episodeIndex = 159), startAtSec = 0)
            vm.onKey(KeyInput(RemoteKey.MENU, KeyPhase.DOWN))
        }
        pumpFrames()

        assertEquals(LongPhase.BottomDrawer, (vm.remote as? RemoteState.LongPlayer)?.phase)
        // Episode 160 must be scrolled into view and hold TV focus immediately.
        composeRule.onNode(hasText("第160集") and hasClickAction())
            .assertIsDisplayed()
            .assertIsFocused()

        // Switching to another tab and back to 选集 scrolls and focuses 第160集 again.
        composeRule.onNode(hasText("倍速") and hasClickAction()).performClick()
        pumpFrames()
        composeRule.onNode(hasText("选集") and hasClickAction()).performClick()
        pumpFrames()
        composeRule.onNode(hasText("第160集") and hasClickAction())
            .assertIsDisplayed()
            .assertIsFocused()
    }

    @Test
    fun touchLongPlayerEpisodesTabAutoScrollsToCurrentEpisode() {
        val vm = createReadyVm()
        val episodes = List(170) { i ->
            Episode(index = i, id = "ep-${i + 1}", title = "第${i + 1}集")
        }
        val session = PlaySession(
            sessionId = "s-touch-ep-160",
            source = Mode.TVBOX,
            id = "drama-170",
            title = "百集长剧",
            streamUrl = server.url("/video.mp4").toString(),
            episodes = episodes,
            currentEpisodeIndex = 159,
        )

        composeRule.setContent {
            CompositionLocalProvider(LocalIsTv provides false) {
                Box(Modifier.size(960.dp, 540.dp)) {
                    AppRoot(vm)
                }
            }
        }
        composeRule.runOnIdle {
            vm.intent(UiIntent.PlayLong(live = false))
            vm.playback.applyOpenedState(session, PlayRequest(Mode.TVBOX, "drama-170", episodeIndex = 159), startAtSec = 0)
        }
        pumpFrames()

        composeRule.onNode(hasText("选集") and hasClickAction()).performClick()
        pumpFrames()
        assertEquals(LongPhase.BottomDrawer, (vm.remote as? RemoteState.LongPlayer)?.phase)
        composeRule.onNode(hasText("第160集") and hasClickAction()).assertIsDisplayed()
    }
}
