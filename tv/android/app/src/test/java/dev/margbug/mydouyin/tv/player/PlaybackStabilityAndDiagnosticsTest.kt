package dev.margbug.mydouyin.tv.player

import android.content.ClipboardManager
import android.content.Context
import android.os.Build
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.semantics.SemanticsProperties
import androidx.compose.ui.test.ExperimentalTestApi
import androidx.compose.ui.test.SemanticsMatcher
import androidx.compose.ui.test.hasAnyDescendant
import androidx.compose.ui.test.hasScrollToNodeAction
import androidx.compose.ui.test.hasText
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performKeyInput
import androidx.compose.ui.test.performScrollToNode
import androidx.compose.ui.test.pressKey
import androidx.media3.common.PlaybackException
import androidx.media3.common.Player
import androidx.media3.common.Timeline
import androidx.media3.common.VideoSize
import androidx.media3.exoplayer.analytics.AnalyticsListener
import dev.margbug.mydouyin.tv.BuildConfig
import dev.margbug.mydouyin.tv.core.CoreClient
import dev.margbug.mydouyin.tv.core.CoreEndpoint
import dev.margbug.mydouyin.tv.core.CoreJson
import dev.margbug.mydouyin.tv.core.Episode
import dev.margbug.mydouyin.tv.core.MediaCard
import dev.margbug.mydouyin.tv.core.Mode
import dev.margbug.mydouyin.tv.core.PlayRequest
import dev.margbug.mydouyin.tv.core.PlaySession
import dev.margbug.mydouyin.tv.core.QualityOption
import dev.margbug.mydouyin.tv.remote.KeyInput
import dev.margbug.mydouyin.tv.remote.RemoteKey
import dev.margbug.mydouyin.tv.ui.AppRoot
import dev.margbug.mydouyin.tv.ui.AppViewModel
import dev.margbug.mydouyin.tv.ui.CoreUi
import dev.margbug.mydouyin.tv.ui.LocalIsTv
import dev.margbug.mydouyin.tv.ui.Page
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import okhttp3.Call
import okhttp3.EventListener
import okhttp3.mockwebserver.Dispatcher
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import okhttp3.mockwebserver.RecordedRequest
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotSame
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import org.robolectric.shadows.ShadowLooper
import org.robolectric.shadows.ShadowToast

@OptIn(ExperimentalTestApi::class)
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [28], qualifiers = "w960dp-h540dp-land-television-xhdpi")
class PlaybackStabilityAndDiagnosticsTest {
    @get:Rule val compose = createComposeRule()
    private val server = MockWebServer()
    private val plays = CopyOnWriteArrayList<String>()
    private val closed = CopyOnWriteArrayList<String>()
    private val releaseB = CountDownLatch(1)
    private val receivedB = CountDownLatch(1)
    private lateinit var vm: AppViewModel

    @Before fun setUp() {
        server.dispatcher = object : Dispatcher() {
            override fun dispatch(request: RecordedRequest): MockResponse {
                val path = request.requestUrl!!.encodedPath
                if (request.method == "DELETE") {
                    closed += path.substringAfterLast('/')
                    return MockResponse().setBody("{}")
                }
                if (path != "/api/v1/play") return MockResponse().setResponseCode(404)
                val req = CoreJson.decodeFromString<PlayRequest>(request.body.readUtf8())
                plays += req.id
                if (req.id == "B") releaseB.await(5, TimeUnit.SECONDS)
                val session = PlaySession("sid-${req.id}", req.source, req.id, streamUrl = server.url("/video").toString())
                return MockResponse().setBody(CoreJson.encodeToString(session))
            }
        }
        server.start()
        val http = CoreClient.defaultHttp().newBuilder().eventListener(object : EventListener() {
            override fun responseBodyEnd(call: Call, byteCount: Long) {
                if (call.request().url.encodedPath == "/api/v1/play" && plays.last() == "B") receivedB.countDown()
            }
        }).build()
        val app = RuntimeEnvironment.getApplication()
        if (app.applicationInfo.nativeLibraryDir == null) app.applicationInfo.nativeLibraryDir = app.cacheDir.absolutePath
        vm = AppViewModel(app)
        waitFor { vm.core != CoreUi.Starting }
        AppViewModel::class.java.getDeclaredField("client").apply {
            isAccessible = true
            set(vm, CoreClient(CoreEndpoint(apiBaseUrl = server.url("/").toString()), http))
        }
        AppViewModel::class.java.getDeclaredMethod("setCore", CoreUi::class.java).apply {
            isAccessible = true
            invoke(vm, CoreUi.Ready)
        }
    }

    private fun waitFor(condition: () -> Boolean) = compose.waitUntil(5_000) {
        ShadowLooper.idleMainLooper()
        condition()
    }

    @After fun tearDown() {
        releaseB.countDown()
        if (::vm.isInitialized) vm.playback.close()
        server.shutdown()
    }

    @Test fun downDuringPrefetchUsesOnePlayAndKeepsTheSessionOpen() {
        val cards = listOf("A", "B").map { MediaCard(Mode.DOUYIN, it) }
        vm.openCard(cards.first(), cards)
        waitFor { "B" in plays }
        vm.onKey(KeyInput(RemoteKey.DOWN))
        releaseB.countDown()
        waitFor { vm.playback.session?.id == "B" }
        assertEquals(listOf("A", "B"), plays.toList())
        assertTrue("sid-B" !in closed)
    }

    @Test fun skippingPrefetchWhileWaitingClosesOnlyTheSkippedSession() {
        val cards = listOf("A", "B", "C").map { MediaCard(Mode.DOUYIN, it) }
        vm.openCard(cards.first(), cards)
        waitFor { "B" in plays }
        repeat(2) { vm.onKey(KeyInput(RemoteKey.DOWN)) }
        waitFor { vm.playback.session?.id == "C" }
        releaseB.countDown()
        waitFor { "sid-A" in closed && "sid-B" in closed }
        assertEquals(listOf("A", "B", "C"), plays.toList())
        assertEquals(listOf("sid-A", "sid-B"), closed.sorted())
        assertEquals("C", vm.playback.session?.id)
    }

    @Test fun leavingFeedReleasesUnclaimedPrefetchWhenItArrives() {
        val cards = listOf("A", "B").map { MediaCard(Mode.DOUYIN, it) }
        vm.openCard(cards.first(), cards)
        waitFor { "B" in plays }
        vm.onKey(KeyInput(RemoteKey.BACK))
        releaseB.countDown()
        waitFor { "sid-A" in closed && "sid-B" in closed }
        assertNull(vm.playback.session)
    }

    @Test fun switchingWhenPlayResponseArrivesClosesTheSkippedSession() {
        vm.play(PlayRequest(Mode.DOUYIN, "B"), live = false)
        releaseB.countDown()
        // Hold the main thread until B's response arrives, then switch before its continuation runs.
        assertTrue(receivedB.await(5, TimeUnit.SECONDS))
        vm.play(PlayRequest(Mode.DOUYIN, "C"), live = false)
        waitFor { vm.playback.session?.id == "C" }
        waitFor { "sid-B" in closed }
        assertEquals(listOf("sid-B"), closed.toList())
    }

    private fun openVod() {
        val session = PlaySession(
            "private-session", Mode.DOUYIN, "item-42", streamUrl = server.url("/video").toString(),
            streamType = "mp4", qualities = listOf(QualityOption("hd", "1080P", active = true)),
            episodes = listOf(Episode(0), Episode(1)),
        )
        vm.playback.open(session, PlayRequest(session.source, session.id), startAtSec = 31)
    }

    @Test fun episodeSwitchStopsTheSourceAndKeepsTheMediaItem() {
        openVod()
        val p = checkNotNull(vm.playback.player)
        val item = p.currentMediaItem
        assertEquals(Player.STATE_BUFFERING, p.playbackState)
        vm.playback.onFirstFrameRendered()
        vm.playback.prepareEpisodeSwitch()
        assertEquals(Player.STATE_IDLE, p.playbackState)
        assertEquals(item, p.currentMediaItem)
        assertTrue(vm.playback.preserveSeriesFrame)
    }

    @Test fun decoderFailureRebuildsOnceAtCurrentPositionAndRecordsRecovery() {
        openVod()
        val pb = vm.playback
        val original = checkNotNull(pb.player)
        original.seekTo(31_234L)
        val failure = PlaybackException("decoder", null, PlaybackException.ERROR_CODE_DECODING_FAILED)
        pb.handlePlayerError(failure)
        ShadowLooper.idleMainLooper()
        val replacement = checkNotNull(pb.player)
        assertNotSame(original, replacement)
        assertEquals(31_234L, replacement.currentPosition)
        assertNull(pb.error)
        pb.handlePlayerError(failure)
        ShadowLooper.idleMainLooper()
        assertSame(replacement, pb.player)
        assertTrue(pb.error.orEmpty().contains("ERROR_CODE_DECODING_FAILED"))
        val report = pb.diagnostics.report(RuntimeEnvironment.getApplication())
        assertEquals(1, report.lines().count { "codec_recovery" in it })
        assertTrue(report.contains("codec_recovery ERROR_CODE_DECODING_FAILED @31234ms"))
    }

    @Test fun playerErrorsKeepTheCodeAndReportNestedCausesOnOneLine() {
        val pb = vm.playback
        val code = PlaybackException.ERROR_CODE_FAILED_RUNTIME_CHECK
        val prefix = "ERROR_CODE_FAILED_RUNTIME_CHECK (1004)"
        pb.handlePlayerError(PlaybackException("runtime", null, code))
        val cause = IllegalStateException("audio\r\n  sink", IllegalArgumentException("src == this"))
        pb.handlePlayerError(PlaybackException("runtime", cause, code))
        val records = pb.diagnostics.report(RuntimeEnvironment.getApplication()).lines().takeLast(2)
        assertEquals(listOf(prefix, "$prefix: IllegalStateException: audio sink <- IllegalArgumentException: src == this"),
            records.map { it.substringAfter("  ") })
    }

    @Test fun causeSummaryStopsAtCyclesAndThreeLevelsAndRedactsLongMessages() {
        val a = IllegalStateException("https://example.org/video Cookie: hidden")
        val b = IllegalArgumentException()
        a.initCause(b)
        b.initCause(a)
        val pb = vm.playback
        val code = PlaybackException.ERROR_CODE_FAILED_RUNTIME_CHECK
        pb.handlePlayerError(PlaybackException(null, a, code))
        val deep = RuntimeException("x".repeat(500), RuntimeException("second", RuntimeException("third", RuntimeException("fourth"))))
        pb.handlePlayerError(PlaybackException(null, deep, code))
        val (cycle, chain) = pb.diagnostics.report(RuntimeEnvironment.getApplication()).lines().takeLast(2)
        assertTrue(cycle.endsWith("(1004): IllegalStateException: [链接已隐藏] [已隐藏] <- IllegalArgumentException"))
        assertTrue(chain.length < 400)
        assertTrue(chain.endsWith(" <- RuntimeException: second <- RuntimeException: third"))
    }

    @Test fun freezeNeedsContinuousPlaybackWithNoRenderedFrames() {
        val tracker = VodFreezeTracker()
        repeat(12) { assertFalse(tracker.observe(it * 1000L, it * 1000L, it)) }
        repeat(12) { assertFalse(tracker.observe(12_000L + it * 1000L, 12_000L, null)) }
        repeat(8) { assertFalse(tracker.observe(24_000L + it * 1000L, 12_000L + it * 1000L, 12)) }
        assertTrue(tracker.observe(32_000L, 20_000L, 12))
    }

    @Test fun diagnosticsRetainLastPlaybackAndOnlyTenEvents() {
        openVod()
        val diagnostics = vm.playback.diagnostics
        val event = AnalyticsListener.EventTime(0, Timeline.EMPTY, 0, null, 0, Timeline.EMPTY, 0, null, 0, 0)
        diagnostics.onVideoDecoderInitialized(event, "video-codec", 0, 0)
        diagnostics.onAudioDecoderInitialized(event, "audio-codec", 0, 0)
        diagnostics.onVideoSizeChanged(event, VideoSize(1920, 1080, 1.25f))
        diagnostics.onDroppedVideoFrames(event, 3, 100)
        diagnostics.onDroppedVideoFrames(event, 4, 200)
        diagnostics.sample(checkNotNull(vm.playback.player))
        repeat(11) { diagnostics.record("error-$it") }
        vm.playback.close()
        val text = diagnostics.report(RuntimeEnvironment.getApplication())
        listOf(BuildConfig.VERSION_NAME, Build.MODEL, "SDK=${Build.VERSION.SDK_INT}", "item-42", "1080P", "mp4",
            "video-codec", "audio-codec", "1920×1080", "pixelWidthHeightRatio=1.25", "累计掉帧  7", " ms", "error-10",
        ).forEach { assertTrue(it, it in text) }
        assertEquals(10, text.lines().count { "error-" in it })
        assertFalse("error-0" in text || "private-session" in text || "/video" in text)
    }

    private fun openDiagnosticsRow() {
        // Scrolling the lazy list removes the header used to identify it.
        val list = compose.onNode(hasScrollToNodeAction() and hasAnyDescendant(hasText("启动与播放")))
        val id = list.fetchSemanticsNode().id
        compose.onNode(SemanticsMatcher("通用设置列表") { it.id == id }).performScrollToNode(hasText("诊断信息"))
        compose.onNodeWithText("诊断信息").performClick()
    }

    @Config(qualifiers = "w360dp-h720dp-port-xhdpi")
    @Test fun touchSettingsDiagnostics() {
        openVod()
        vm.playback.close()
        compose.setContent { CompositionLocalProvider(LocalIsTv provides false) { AppRoot(vm) } }
        compose.runOnIdle { vm.showPage(Page.SETTINGS) }
        openDiagnosticsRow()
        compose.onNodeWithText("item-42", substring = true).assertExists()
        compose.onNodeWithText("复制诊断信息").performClick()
        assertEquals("已复制诊断信息", ShadowToast.getTextOfLatestToast())
        compose.onNodeWithText("关闭").performClick()
    }

    @Test fun tvSettingsOpenScrollRefreshCopyAndCloseDiagnostics() {
        repeat(10) { vm.playback.diagnostics.record("error-$it") }
        compose.setContent { CompositionLocalProvider(LocalIsTv provides true) { AppRoot(vm) } }
        compose.onNodeWithText("设置").performClick()
        openDiagnosticsRow()
        val copy = compose.onNodeWithText("复制诊断信息")
        copy.performKeyInput { pressKey(Key.DirectionUp) }
        val body = compose.onNodeWithText("SDK=", substring = true)
        body.performKeyInput { pressKey(Key.DirectionDown) }
        compose.waitForIdle()
        assertTrue(body.fetchSemanticsNode().config[SemanticsProperties.VerticalScrollAxisRange].value() > 0f)
        vm.playback.diagnostics.record("fresh-error")
        compose.onNodeWithText("刷新").performClick()
        copy.performClick()
        val clipboard = RuntimeEnvironment.getApplication().getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
        val copied = clipboard.primaryClip!!.getItemAt(0).text.toString()
        assertTrue("fresh-error" in copied)
        assertEquals(body.fetchSemanticsNode().config[SemanticsProperties.Text].single().text, copied)
        assertEquals("已复制诊断信息", ShadowToast.getTextOfLatestToast())
        compose.onNodeWithText("关闭").performClick()
        copy.assertDoesNotExist()
    }
}
