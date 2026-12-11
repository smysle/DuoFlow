package dev.margbug.mydouyin.tv.ui

import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.size
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.ui.Modifier
import androidx.compose.ui.test.hasClickAction
import androidx.compose.ui.test.hasText
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.unit.dp
import dev.margbug.mydouyin.tv.core.Comment
import dev.margbug.mydouyin.tv.core.CommentPage
import dev.margbug.mydouyin.tv.core.CoreClient
import dev.margbug.mydouyin.tv.core.CoreEndpoint
import dev.margbug.mydouyin.tv.core.CoreJson
import dev.margbug.mydouyin.tv.core.Episode
import dev.margbug.mydouyin.tv.core.Mode
import dev.margbug.mydouyin.tv.core.PlayActions
import dev.margbug.mydouyin.tv.core.PlayRequest
import dev.margbug.mydouyin.tv.core.PlaySession
import dev.margbug.mydouyin.tv.core.QualityOption
import dev.margbug.mydouyin.tv.player.DrawerTab
import dev.margbug.mydouyin.tv.player.drawerTabs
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
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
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
class BiliLongPlayerCommentsTest {

    @get:Rule
    val composeRule = createComposeRule()

    private lateinit var server: MockWebServer
    private val commentRequests = CopyOnWriteArrayList<Pair<String, String>>()

    @Before
    fun setUp() {
        commentRequests.clear()
        server = MockWebServer()
        server.dispatcher = object : Dispatcher() {
            override fun dispatch(request: RecordedRequest): MockResponse {
                val url = request.requestUrl ?: return MockResponse().setResponseCode(404)
                return when (url.encodedPath) {
                    "/api/v1/modes/bili/comments" -> {
                        val id = url.queryParameter("id").orEmpty()
                        val cursor = url.queryParameter("cursor").orEmpty()
                        commentRequests.add(id to cursor)
                        val page = if (cursor.isEmpty()) {
                            CommentPage(
                                items = listOf(
                                    Comment(id = "$id-1", author = "热评一号", text = "热评内容-$id-1", timeText = "2026-12-11 10:00", likeCount = 120, replyCount = 5),
                                    Comment(id = "$id-2", author = "热评二号", text = "热评内容-$id-2", timeText = "2026-12-11 10:05", likeCount = 88, replyCount = 2),
                                ),
                                nextCursor = "next-$id-2",
                                hasMore = true,
                            )
                        } else {
                            CommentPage(
                                items = listOf(
                                    Comment(id = "$id-2", author = "热评二号", text = "重复评论应去重", timeText = "2026-12-11 10:05", likeCount = 88, replyCount = 2),
                                    Comment(id = "$id-3", author = "翻页评论", text = "第二页评论-$id", timeText = "2026-12-11 10:10", likeCount = 19, replyCount = 1),
                                ),
                                nextCursor = "",
                                hasMore = false,
                            )
                        }
                        MockResponse().setResponseCode(200).setBody(CoreJson.encodeToString(page))
                    }
                    "/api/v1/play" -> {
                        val req = CoreJson.decodeFromString(PlayRequest.serializer(), request.body.readUtf8())
                        val nextSession = PlaySession(
                            sessionId = "s-bili-${req.id}-${req.episodeIndex}",
                            source = Mode.BILI,
                            id = req.id,
                            title = "番剧测试",
                            streamUrl = server.url("/video.mp4").toString(),
                            episodes = listOf(
                                Episode(index = 0, id = "ep101", title = "第1话"),
                                Episode(index = 1, id = "ep102", title = "第2话"),
                            ),
                            currentEpisodeIndex = req.episodeIndex,
                            qualities = listOf(QualityOption("80", "1080P", active = true)),
                        )
                        MockResponse().setResponseCode(200).setBody(CoreJson.encodeToString(nextSession))
                    }
                    else -> MockResponse().setResponseCode(200).setBody("{}")
                }
            }
        }
        server.start()
    }

    @After
    fun tearDown() {
        server.shutdown()
    }

    private fun createReadyVm(): AppViewModel {
        val app = RuntimeEnvironment.getApplication()
        if (app.applicationInfo.nativeLibraryDir == null) {
            app.applicationInfo.nativeLibraryDir = app.cacheDir.absolutePath
        }
        val vm = AppViewModel(app)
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
    fun drawerTabsAndCommentTargetIdCoverBiliVodPgcAndExcludeLive() {
        val biliVod = PlaySession(
            sessionId = "s-vod",
            source = Mode.BILI,
            id = "BV1xx411c7mD",
            streamUrl = "http://127.0.0.1/v.mp4",
            episodes = listOf(Episode(0, "11", "P1")),
        )
        assertTrue(DrawerTab.COMMENTS in drawerTabs(biliVod))
        assertEquals("BV1xx411c7mD", commentTargetId(biliVod))

        val biliPgc = PlaySession(
            sessionId = "s-pgc",
            source = Mode.BILI,
            id = "ss33",
            streamUrl = "http://127.0.0.1/pgc.mp4",
            episodes = listOf(Episode(0, "ep101", "第1话"), Episode(1, "ep102", "第2话")),
            currentEpisodeIndex = 1,
        )
        assertTrue(DrawerTab.COMMENTS in drawerTabs(biliPgc))
        assertEquals("ep102", commentTargetId(biliPgc))

        val biliLive = PlaySession(
            sessionId = "s-live",
            source = Mode.BILI,
            id = "live:123",
            isLive = true,
            streamUrl = "http://127.0.0.1/live.flv",
        )
        assertFalse(DrawerTab.COMMENTS in drawerTabs(biliLive))

        val tvboxVod = PlaySession(
            sessionId = "s-tvbox",
            source = Mode.TVBOX,
            id = "movie-1",
            streamUrl = "http://127.0.0.1/m.mp4",
        )
        assertFalse(DrawerTab.COMMENTS in drawerTabs(tvboxVod))

        val merged = mergeCommentPage(
            CommentPage(items = listOf(Comment(id = "c1", text = "a")), nextCursor = "cur2", hasMore = true),
            CommentPage(items = listOf(Comment(id = "c1", text = "dup"), Comment(id = "c2", text = "b")), nextCursor = "cur2", hasMore = true),
        )
        assertEquals(listOf("c1", "c2"), merged.items.map { it.id })
        assertFalse("identical nextCursor must stop pagination", merged.hasMore)
    }

    @Test
    fun tvBiliLongPlayerLoadsPaginatedCommentsAndResetsOnSessionSwitch() {
        val vm = createReadyVm()
        val pgcEp1 = PlaySession(
            sessionId = "s-bili-ss33-0",
            source = Mode.BILI,
            id = "ss33",
            title = "番剧测试",
            streamUrl = server.url("/video.mp4").toString(),
            episodes = listOf(
                Episode(index = 0, id = "ep101", title = "第1话"),
                Episode(index = 1, id = "ep102", title = "第2话"),
            ),
            currentEpisodeIndex = 0,
            qualities = listOf(QualityOption("80", "1080P", active = true)),
            actions = PlayActions(canLike = true, commentCount = 56),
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
            vm.playback.applyOpenedState(pgcEp1, PlayRequest(Mode.BILI, "ss33", episodeIndex = 0, episodeId = "ep101"), startAtSec = 0)
            vm.onKey(KeyInput(RemoteKey.MENU, KeyPhase.DOWN))
        }
        pumpFrames()

        assertEquals(LongPhase.BottomDrawer, (vm.remote as? RemoteState.LongPlayer)?.phase)
        composeRule.onNode(hasText("评论 56") and hasClickAction()).performClick()

        // First page loads immediately; because only 2 items fit in viewport, scroll-bottom auto-loads page 2 as well.
        waitForCondition {
            val items = vm.comments?.load?.valueOrNull?.items.orEmpty()
            items.size >= 3
        }
        pumpFrames()

        assertEquals(listOf("ep101" to "", "ep101" to "next-ep101-2"), commentRequests.toList())
        composeRule.onNodeWithText("热评内容-ep101-1").assertExists()
        composeRule.onNodeWithText("第二页评论-ep101").assertExists()

        // Close drawer and switch episode to ep102 -> onSessionResolved must reset comments state to null.
        composeRule.runOnIdle {
            vm.onKey(KeyInput(RemoteKey.BACK, KeyPhase.DOWN))
            vm.playEpisode(1)
        }
        waitForCondition { vm.playback.session?.currentEpisodeIndex == 1 }
        pumpFrames()
        assertNull("switching session must reset comments state", vm.comments)

        // Reopen drawer on comments tab -> must load ep102 comments without stale ep101 items.
        composeRule.runOnIdle { vm.onKey(KeyInput(RemoteKey.MENU, KeyPhase.DOWN)) }
        pumpFrames()
        composeRule.onNode(hasText("评论", substring = true) and hasClickAction()).performClick()
        waitForCondition {
            vm.comments?.load?.valueOrNull?.items?.any { it.id == "ep102-1" } == true
        }
        pumpFrames()
        composeRule.onNodeWithText("热评内容-ep102-1").assertExists()
        assertFalse(vm.comments?.load?.valueOrNull?.items.orEmpty().any { it.id.startsWith("ep101-") })
    }

    @Test
    fun touchBiliLongPlayerOpensCommentsFromControlsAndPaginates() {
        val vm = createReadyVm()
        val biliVod = PlaySession(
            sessionId = "s-touch-bv1",
            source = Mode.BILI,
            id = "BV1xx411c7mD",
            title = "B站长视频",
            streamUrl = server.url("/video.mp4").toString(),
            qualities = listOf(QualityOption("80", "1080P", active = true)),
            actions = PlayActions(canLike = true, commentCount = 12),
        )

        composeRule.setContent {
            CompositionLocalProvider(LocalIsTv provides false) {
                Box(Modifier.size(412.dp, 844.dp)) {
                    AppRoot(vm)
                }
            }
        }
        composeRule.runOnIdle {
            vm.intent(UiIntent.PlayLong(live = false))
            vm.playback.applyOpenedState(biliVod, PlayRequest(Mode.BILI, "BV1xx411c7mD"), startAtSec = 0)
        }
        pumpFrames()

        composeRule.onNode(hasText("评论 12") and hasClickAction()).performClick()
        waitForCondition {
            vm.comments?.load?.valueOrNull?.items?.size == 3
        }
        pumpFrames()

        assertEquals(LongPhase.BottomDrawer, (vm.remote as? RemoteState.LongPlayer)?.phase)
        composeRule.onNodeWithText("热评内容-BV1xx411c7mD-1").assertExists()
        composeRule.onNodeWithText("第二页评论-BV1xx411c7mD").assertExists()
    }
}
