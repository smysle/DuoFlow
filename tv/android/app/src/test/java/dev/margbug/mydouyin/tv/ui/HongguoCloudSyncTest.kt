package dev.margbug.mydouyin.tv.ui

import dev.margbug.mydouyin.tv.core.AuthModeStatus
import dev.margbug.mydouyin.tv.core.AuthStatus
import dev.margbug.mydouyin.tv.core.CoreClient
import dev.margbug.mydouyin.tv.core.CoreEndpoint
import dev.margbug.mydouyin.tv.core.CoreJson
import dev.margbug.mydouyin.tv.core.FeedPage
import dev.margbug.mydouyin.tv.core.MediaCard
import dev.margbug.mydouyin.tv.core.Mode
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import okhttp3.mockwebserver.Dispatcher
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import okhttp3.mockwebserver.RecordedRequest
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import org.robolectric.shadows.ShadowLooper

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [26], qualifiers = "w960dp-h540dp-land-xhdpi")
class HongguoCloudSyncTest {

    private lateinit var server: MockWebServer
    private val signedIn = AtomicBoolean(true)
    private val recentSyncCalls = AtomicInteger(0)
    private val historyCalls = AtomicInteger(0)

    private val cloudCard = MediaCard(
        source = Mode.HONGGUO,
        id = "7300001",
        title = "跨设备短剧",
        subtitle = "看到第30集",
        episode = 30,
        progressSec = 47,
        isVertical = true,
    )

    @Before
    fun setUp() {
        signedIn.set(true)
        recentSyncCalls.set(0)
        historyCalls.set(0)
        server = MockWebServer()
        server.dispatcher = object : Dispatcher() {
            override fun dispatch(request: RecordedRequest): MockResponse {
                val url = request.requestUrl ?: return MockResponse().setResponseCode(404)
                return when (url.encodedPath) {
                    "/api/v1/auth/status" -> jsonResponse(
                        CoreJson.encodeToString(
                            AuthStatus(
                                modes = mapOf(
                                    Mode.HONGGUO.id to AuthModeStatus(
                                        signedIn = signedIn.get(),
                                        account = "测试号",
                                    ),
                                ),
                            ),
                        ),
                    )
                    "/api/v1/modes/hongguo/feed" -> {
                        if (url.queryParameter("channel") == "track" && url.queryParameter("filter") == "track=recent") {
                            recentSyncCalls.incrementAndGet()
                        }
                        jsonResponse(CoreJson.encodeToString(FeedPage(items = listOf(cloudCard))))
                    }
                    "/api/v1/hub/history" -> {
                        historyCalls.incrementAndGet()
                        jsonResponse(
                            buildJsonObject {
                                put("items", CoreJson.parseToJsonElement(CoreJson.encodeToString(listOf(cloudCard))))
                            }.toString(),
                        )
                    }
                    else -> MockResponse().setResponseCode(404)
                }
            }
        }
        server.start()
    }

    @After
    fun tearDown() {
        server.shutdown()
    }

    private fun jsonResponse(body: String): MockResponse =
        MockResponse().setResponseCode(200).addHeader("Content-Type", "application/json").setBody(body)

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
        assertTrue("timed out waiting for expected state", predicate())
    }

    @Test
    fun onResumedSyncsHongguoCloudWithDebounceAndUpdatesHistory() {
        var nowMs = 100_000L
        val vm = createReadyVm()
        vm.cloudSyncClockMs = { nowMs }

        // First onResumed pulls Hongguo cloud history and refreshes unified history.
        vm.onResumed()
        waitUntil { recentSyncCalls.get() == 1 && vm.history.valueOrNull?.any { it.id == "7300001" } == true }
        assertEquals(1, historyCalls.get())

        // Another onResumed 10s later is debounced.
        nowMs += 10_000L
        vm.onResumed()
        Thread.sleep(100)
        ShadowLooper.idleMainLooper()
        assertEquals(1, recentSyncCalls.get())

        // After the 45s debounce window, onResumed triggers a fresh cloud pull.
        nowMs += AppViewModel.HONGGUO_CLOUD_SYNC_DEBOUNCE_MS
        vm.onResumed()
        waitUntil { recentSyncCalls.get() == 2 && historyCalls.get() == 2 }
    }

    @Test
    fun onResumedSkipsCloudPullWhenHongguoSignedOut() {
        signedIn.set(false)
        val vm = createReadyVm()
        vm.cloudSyncClockMs = { 10_000L }

        vm.onResumed()
        Thread.sleep(150)
        ShadowLooper.idleMainLooper()
        assertEquals(0, recentSyncCalls.get())
        assertEquals(0, historyCalls.get())
    }
}
