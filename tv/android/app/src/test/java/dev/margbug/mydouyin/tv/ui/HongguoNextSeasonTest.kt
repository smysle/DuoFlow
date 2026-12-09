package dev.margbug.mydouyin.tv.ui

import dev.margbug.mydouyin.tv.core.CoreClient
import dev.margbug.mydouyin.tv.core.CoreEndpoint
import dev.margbug.mydouyin.tv.core.CoreJson
import dev.margbug.mydouyin.tv.core.Detail
import dev.margbug.mydouyin.tv.core.Episode
import dev.margbug.mydouyin.tv.core.MediaCard
import dev.margbug.mydouyin.tv.core.Mode
import dev.margbug.mydouyin.tv.core.PlayActions
import dev.margbug.mydouyin.tv.core.PlayRequest
import dev.margbug.mydouyin.tv.core.PlaySession
import dev.margbug.mydouyin.tv.core.Route
import dev.margbug.mydouyin.tv.remote.RemoteState
import dev.margbug.mydouyin.tv.remote.UiIntent
import java.util.concurrent.CopyOnWriteArrayList
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.TestScope
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import okhttp3.mockwebserver.Dispatcher
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import okhttp3.mockwebserver.RecordedRequest
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import org.robolectric.shadows.ShadowLooper

@OptIn(ExperimentalCoroutinesApi::class)
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [26], qualifiers = "w960dp-h540dp-land-xhdpi")
class HongguoNextSeasonTest {

    private lateinit var server: MockWebServer
    private val playRequests = CopyOnWriteArrayList<PlayRequest>()
    private val detailRequests = CopyOnWriteArrayList<String>()

    private val season1Card = MediaCard(
        source = Mode.HONGGUO,
        id = "1001",
        title = "好一个乖乖女第一季",
        isVertical = true,
        totalEpisodes = 2,
    )

    private val season2Card = MediaCard(
        source = Mode.HONGGUO,
        id = "1002",
        title = "好一个乖乖女第二季",
        subtitle = "第1集",
        badge = "第2季",
        episode = 1,
        totalEpisodes = 2,
        isVertical = true,
    )

    private val season2Session = PlaySession(
        sessionId = "hg-s2-ep1",
        source = Mode.HONGGUO,
        id = "1002",
        title = "好一个乖乖女第二季",
        subtitle = "第1集",
        isVertical = true,
        streamUrl = "http://127.0.0.1/s2-ep1.m3u8",
        episodes = listOf(
            Episode(index = 0, id = "s2-ep-1", title = "第1集"),
            Episode(index = 1, id = "s2-ep-2", title = "第2集"),
        ),
        currentEpisodeIndex = 0,
        actions = PlayActions(canCollect = true),
    )

    private val season2Detail = Detail(
        card = season2Card,
        routes = listOf(
            Route(
                id = "route-0",
                name = "选集",
                episodes = listOf(
                    Episode(index = 0, id = "s2-ep-1", title = "第1集"),
                    Episode(index = 1, id = "s2-ep-2", title = "第2集"),
                ),
            ),
        ),
        resumeRouteId = "route-0",
    )

    @Before
    fun setUp() {
        playRequests.clear()
        detailRequests.clear()
        server = MockWebServer()
        server.dispatcher = object : Dispatcher() {
            override fun dispatch(request: RecordedRequest): MockResponse {
                val url = request.requestUrl ?: return MockResponse().setResponseCode(404)
                return when (url.encodedPath) {
                    "/api/v1/play" -> {
                        val req = CoreJson.decodeFromString<PlayRequest>(request.body.readUtf8())
                        playRequests.add(req)
                        MockResponse().setResponseCode(200).setBody(CoreJson.encodeToString(season2Session))
                    }
                    "/api/v1/modes/hongguo/detail" -> {
                        val id = url.queryParameter("id").orEmpty()
                        detailRequests.add(id)
                        val body = if (id == "1002") CoreJson.encodeToString(season2Detail) else "{}"
                        MockResponse().setResponseCode(200).setBody(body)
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

    private fun createReadyVm(sleepScope: TestScope = TestScope(StandardTestDispatcher())): AppViewModel {
        val app = RuntimeEnvironment.getApplication()
        if (app.applicationInfo.nativeLibraryDir == null) {
            app.applicationInfo.nativeLibraryDir = app.cacheDir.absolutePath
        }
        val vm = AppViewModel(
            app = app,
            sleepScope = sleepScope,
            sleepClockMs = { sleepScope.testScheduler.currentTime },
        )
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
        AppViewModel::class.java.declaredMethods.first { it.name == "setCore" }.apply {
            isAccessible = true
            invoke(vm, CoreUi.Ready)
        }
        return vm
    }

    private fun waitUntil(timeoutMs: Long = 5_000, predicate: () -> Boolean) {
        val deadline = System.currentTimeMillis() + timeoutMs
        while (!predicate() && System.currentTimeMillis() < deadline) {
            Thread.sleep(10)
            ShadowLooper.idleMainLooper()
        }
        assertTrue("timed out waiting for expected ViewModel state", predicate())
    }

    @Test
    fun nextPlaybackAfterEndResolvesEpisodesSeasonsAndGuards() {
        val midSeason = PlaySession(
            sessionId = "s1-e1",
            source = Mode.HONGGUO,
            id = "1001",
            streamUrl = "http://127.0.0.1/s1-e1.m3u8",
            episodes = listOf(Episode(0, "e1"), Episode(1, "e2")),
            currentEpisodeIndex = 0,
            nextCard = season1Card.copy(episode = 2),
        )
        assertEquals(
            EndOfPlaybackAction.Episode(1),
            nextPlaybackAfterEnd(midSeason, isShortFeed = true, autoplayNext = true),
        )

        val endOfSeason1 = midSeason.copy(sessionId = "s1-e2", currentEpisodeIndex = 1, nextCard = season2Card)
        assertEquals(
            EndOfPlaybackAction.NextCard(season2Card, seasonTransition = true),
            nextPlaybackAfterEnd(endOfSeason1, isShortFeed = true, autoplayNext = true),
        )
        assertEquals(
            EndOfPlaybackAction.NextCard(season2Card, seasonTransition = true),
            nextPlaybackAfterEnd(endOfSeason1, isShortFeed = false, autoplayNext = true),
        )
        assertEquals(
            EndOfPlaybackAction.ShowLastEpisodeToast,
            nextPlaybackAfterEnd(endOfSeason1, isShortFeed = true, autoplayNext = false),
        )
        assertEquals(
            EndOfPlaybackAction.None,
            nextPlaybackAfterEnd(endOfSeason1, isShortFeed = false, autoplayNext = false),
        )

        val singleEpSeason1 = endOfSeason1.copy(episodes = listOf(Episode(0, "e1")), currentEpisodeIndex = 0)
        assertEquals(
            EndOfPlaybackAction.NextCard(season2Card, seasonTransition = true),
            nextPlaybackAfterEnd(singleEpSeason1, isShortFeed = true, autoplayNext = true),
        )

        val reservationNext = season2Card.copy(extra = buildJsonObject { put("reservationOnly", true) })
        assertEquals(
            EndOfPlaybackAction.ShowLastEpisodeToast,
            nextPlaybackAfterEnd(endOfSeason1.copy(nextCard = reservationNext), isShortFeed = true, autoplayNext = true),
        )
        assertEquals(
            EndOfPlaybackAction.ShowLastEpisodeToast,
            nextPlaybackAfterEnd(endOfSeason1.copy(nextCard = null), isShortFeed = true, autoplayNext = true),
        )

        val douyin = PlaySession(
            sessionId = "dy-1",
            source = Mode.DOUYIN,
            id = "v1",
            streamUrl = "http://127.0.0.1/dy.mp4",
        )
        assertEquals(
            EndOfPlaybackAction.ShortQueueNext,
            nextPlaybackAfterEnd(douyin, isShortFeed = true, autoplayNext = true),
        )
    }

    @Test
    fun shortFeedFinalEpisodeAutoAdvancesToNextSeasonAndUpdatesDetailState() {
        val vm = createReadyVm()
        val endOfSeason1 = PlaySession(
            sessionId = "hg-s1-ep2",
            source = Mode.HONGGUO,
            id = "1001",
            title = "好一个乖乖女第一季",
            isVertical = true,
            streamUrl = "http://127.0.0.1/s1-ep2.m3u8",
            episodes = listOf(
                Episode(index = 0, id = "s1-ep-1", title = "第1集"),
                Episode(index = 1, id = "s1-ep-2", title = "第2集"),
            ),
            currentEpisodeIndex = 1,
            nextCard = season2Card,
        )

        vm.openDetail(season1Card)
        waitUntil { vm.detail?.card?.id == "1001" }
        vm.intent(UiIntent.PlayShort)
        AppViewModel::class.java.declaredMethods.first { it.name == "setPlaybackQueue" }.apply {
            isAccessible = true
            invoke(vm, PlaybackQueue(listOf(season1Card), 0, "hongguo/recommend"))
        }
        vm.playback.applyOpenedState(
            endOfSeason1,
            PlayRequest(Mode.HONGGUO, "1001", episodeIndex = 1, quality = "720p"),
            startAtSec = 0,
            origin = season1Card,
        )

        vm.onPlaybackEnded()

        waitUntil { playRequests.isNotEmpty() && vm.playback.session?.id == "1002" }
        waitUntil { vm.detail?.card?.id == "1002" && vm.detail?.load is Load.Ready }

        val req = playRequests.single()
        assertEquals(Mode.HONGGUO, req.source)
        assertEquals("1002", req.id)
        assertEquals(0, req.episodeIndex)
        assertEquals("720p", req.quality)

        assertEquals("1002", vm.playback.session?.id)
        assertEquals(0, vm.playback.session?.currentEpisodeIndex)
        assertEquals(listOf("s2-ep-1", "s2-ep-2"), vm.playback.session?.episodes?.map { it.id })
        assertEquals("1002", vm.playbackQueue?.current?.id)
        assertEquals("1002", vm.playOrigin?.id)
        assertEquals("1002", vm.detail?.load?.valueOrNull?.card?.id)
        assertEquals(listOf("s2-ep-1", "s2-ep-2"), vm.detail?.load?.valueOrNull?.routes?.first()?.episodes?.map { it.id })
        assertEquals("已自动连播下一季：第2季", vm.toast?.message)
        assertTrue(vm.remote is RemoteState.ShortFeed)
    }

    @Test
    fun finalSeasonWithNoNextCardStopsCleanlyWithoutLooping() {
        val vm = createReadyVm()
        val endOfFinalSeason = season2Session.copy(currentEpisodeIndex = 1, nextCard = null)

        vm.intent(UiIntent.PlayShort)
        vm.playback.applyOpenedState(
            endOfFinalSeason,
            PlayRequest(Mode.HONGGUO, "1002", episodeIndex = 1),
            startAtSec = 0,
            origin = season2Card,
        )

        vm.onPlaybackEnded()
        ShadowLooper.idleMainLooper()

        assertTrue("must not request playback when no next season exists", playRequests.isEmpty())
        assertEquals("1002", vm.playback.session?.id)
        assertEquals(1, vm.playback.session?.currentEpisodeIndex)
        assertEquals("已经是最后一集", vm.toast?.message)
    }

    @Test
    fun endOfEpisodeSleepTimerStillBlocksNextSeasonAutoAdvance() {
        val sleepScope = TestScope(StandardTestDispatcher())
        val vm = createReadyVm(sleepScope)
        val endOfSeason1 = PlaySession(
            sessionId = "hg-s1-ep2",
            source = Mode.HONGGUO,
            id = "1001",
            title = "好一个乖乖女第一季",
            isVertical = true,
            streamUrl = "http://127.0.0.1/s1-ep2.m3u8",
            episodes = listOf(Episode(0, "s1-ep-1"), Episode(1, "s1-ep-2")),
            currentEpisodeIndex = 1,
            nextCard = season2Card,
        )

        vm.intent(UiIntent.PlayShort)
        vm.playback.applyOpenedState(
            endOfSeason1,
            PlayRequest(Mode.HONGGUO, "1001", episodeIndex = 1),
            startAtSec = 0,
            origin = season1Card,
        )
        vm.selectSleepTimer(SleepTimerPreset.END_OF_EPISODE)

        vm.onPlaybackEnded()
        ShadowLooper.idleMainLooper()

        assertTrue("sleep timer must block next-season auto-advance", playRequests.isEmpty())
        assertEquals("1001", vm.playback.session?.id)
        assertEquals(SleepTimerState.Expired, vm.sleepTimer.state)
        assertFalse(vm.playback.isPlaying)
    }
}
