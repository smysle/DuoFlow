package dev.margbug.mydouyin.tv.core

import android.webkit.CookieManager
import android.webkit.ValueCallback
import android.webkit.WebView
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

    private class RecordingCookieManager : CookieManager() {
        var acceptedCookie = false
        var thirdPartyWebView: WebView? = null
        var thirdPartyAccepted = false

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
        override fun getCookie(url: String?): String = ""
        @Deprecated("Deprecated in Java")
        override fun removeSessionCookie() = Unit
        override fun removeSessionCookies(callback: ValueCallback<Boolean>?) = Unit
        @Deprecated("Deprecated in Java")
        override fun removeAllCookie() = Unit
        override fun removeAllCookies(callback: ValueCallback<Boolean>?) = Unit
        override fun hasCookies(): Boolean = false
        @Deprecated("Deprecated in Java")
        override fun removeExpiredCookie() = Unit
        override fun flush() = Unit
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
}
