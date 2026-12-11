package dev.margbug.mydouyin.tv.core

import android.webkit.CookieManager
import android.webkit.ValueCallback
import android.webkit.WebView
import org.junit.Assert.assertEquals
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config

/** Verifies Android 9+ WebView cookie and storage setup in NativeReverseBridge (#477). */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [28, 35])
class NativeReverseBridgeTest {

    private class RecordingCookieManager(
        private val cookiesByUrl: Map<String, String> = emptyMap(),
    ) : CookieManager() {
        var acceptedCookie = false
        var thirdPartyWebView: WebView? = null
        var thirdPartyAccepted = false
        var flushCalls = 0

        override fun setAcceptCookie(accept: Boolean) {
            acceptedCookie = accept
        }

        override fun acceptCookie(): Boolean = acceptedCookie

        override fun setAcceptThirdPartyCookies(webview: WebView?, accept: Boolean) {
            thirdPartyWebView = webview
            thirdPartyAccepted = accept
        }

        override fun acceptThirdPartyCookies(webview: WebView?): Boolean =
            thirdPartyAccepted && thirdPartyWebView === webview

        override fun setCookie(url: String?, value: String?) = Unit
        override fun setCookie(url: String?, value: String?, callback: ValueCallback<Boolean>?) = Unit
        override fun getCookie(url: String?): String = cookiesByUrl[url].orEmpty()
        @Deprecated("Deprecated in Java")
        override fun removeSessionCookie() = Unit
        override fun removeSessionCookies(callback: ValueCallback<Boolean>?) = Unit
        @Deprecated("Deprecated in Java")
        override fun removeAllCookie() = Unit
        override fun removeAllCookies(callback: ValueCallback<Boolean>?) = Unit
        override fun hasCookies(): Boolean = cookiesByUrl.isNotEmpty()
        @Deprecated("Deprecated in Java")
        override fun removeExpiredCookie() = Unit
        override fun flush() { flushCalls++ }
    }

    @Test
    @Suppress("DEPRECATION")
    fun configureReverseWebViewEnablesDatabaseAndThirdPartyCookies() {
        val context = RuntimeEnvironment.getApplication()
        val webView = WebView(context)
        val recorder = RecordingCookieManager()

        configureReverseWebView(webView, recorder)

        assertTrue("JavaScript must be enabled", webView.settings.javaScriptEnabled)
        assertTrue("DOM storage must be enabled", webView.settings.domStorageEnabled)
        assertTrue("Database storage must be enabled for Android 9 WebView", webView.settings.databaseEnabled)
        assertTrue("Wide viewport must be enabled for desktop login layouts", webView.settings.useWideViewPort)
        assertTrue("Overview mode must be enabled for desktop login layouts", webView.settings.loadWithOverviewMode)
        assertTrue("Cookies must be accepted", recorder.acceptedCookie)
        assertSame("Third-party cookies must target the created WebView", webView, recorder.thirdPartyWebView)
        assertTrue(
            "Third-party cookies must be enabled for cross-origin QR sessions (creator.douyin.com <-> sso.douyin.com)",
            recorder.thirdPartyAccepted,
        )

        // Default CookieManager path must also succeed without throwing on Robolectric SDK 28 and 35.
        configureReverseWebView(webView)
        assertTrue(CookieManager.getInstance().acceptCookie())
    }

    @Test
    fun collectCookiesForUrlMergesDouyinSubdomainAndPrimaryCookies() {
        val recorder = RecordingCookieManager(
            mapOf(
                "https://creator.douyin.com/?tv_login=abc" to "ttwid=t1; passport_csrf_token=csrf1",
                "https://www.douyin.com/" to "sessionid=sid-main; ttwid=t2",
            ),
        )

        val cookies = collectCookiesForUrl("https://creator.douyin.com/?tv_login=abc", recorder)

        assertTrue("CookieManager.flush() should be invoked", recorder.flushCalls >= 1)
        assertEquals(listOf("ttwid=t2", "passport_csrf_token=csrf1", "sessionid=sid-main"), cookies)
    }
}
