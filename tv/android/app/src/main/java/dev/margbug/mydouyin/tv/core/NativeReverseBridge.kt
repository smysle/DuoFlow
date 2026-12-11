package dev.margbug.mydouyin.tv.core

import android.annotation.SuppressLint
import android.content.Context
import android.graphics.Bitmap
import android.net.ConnectivityManager
import android.net.LinkProperties
import android.net.Network
import android.net.ProxyInfo
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.view.View
import android.webkit.CookieManager
import android.webkit.JavascriptInterface
import android.webkit.RenderProcessGoneDetail
import android.webkit.WebChromeClient
import android.webkit.WebResourceError
import android.webkit.WebResourceRequest
import android.webkit.WebSettings
import android.webkit.WebView
import android.webkit.WebViewClient
import androidx.annotation.RequiresApi
import java.util.concurrent.ConcurrentHashMap
import kotlin.coroutines.resume
import kotlin.coroutines.resumeWithException
import kotlinx.coroutines.CancellableContinuation
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeout
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.decodeFromJsonElement
import kotlinx.serialization.json.encodeToJsonElement
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import okhttp3.Response
import okhttp3.WebSocket
import okhttp3.WebSocketListener

internal const val DESKTOP_CHROME_USER_AGENT = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) " +
    "AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"

internal enum class WebLoginSite(
    val mode: Mode,
    private val domain: String,
    val loginUrl: String,
    private val sessionCookies: Set<String>,
    val cookieUrl: String = "https://www.$domain/",
) {
    DOUYIN(Mode.DOUYIN, "douyin.com", "https://www.douyin.com/user/self", setOf("sessionid")),
    TIKTOK(Mode.TIKTOK, "tiktok.com", "https://www.tiktok.com/login", setOf("sessionid", "sessionid_ss", "sid_tt")),
    FANQIE(
        Mode.FANQIE,
        "fanqienovel.com",
        "https://fanqienovel.com/main/writer/login",
        setOf(
            "sessionid",
            "sessionid_ss",
            "sid_tt",
            "sid_guard",
            "sid_ucp_v1",
            "ssid_ucp_v1",
            "tt_sessionid",
            "uid_tt",
            "uid_tt_ss",
        ),
        cookieUrl = "https://fanqienovel.com/",
    ),
    XIMALAYA(Mode.XIMALAYA, "ximalaya.com", "https://passport.ximalaya.com/page/web/login", setOf("1&_token", "1%26_token", "_token"));

    fun allowsNavigation(url: String): Boolean {
        val target = url.toHttpUrlOrNull() ?: return false
        return target.isHttps && target.port == 443 && target.username.isEmpty() && target.password.isEmpty() &&
            (target.host == domain || target.host.endsWith(".$domain"))
    }

    fun cookiesForImport(header: String?): List<WebAuthCookie>? {
        val cookies = header.orEmpty().split(';').mapNotNull { pair ->
            val separator = pair.indexOf('=')
            if (separator < 0) return@mapNotNull null
            val name = pair.substring(0, separator).trim()
            val value = pair.substring(separator + 1).trim()
            if (name.isEmpty() || value.isEmpty()) null else WebAuthCookie(name, value)
        }
        return cookies.takeIf { it.any { cookie -> cookie.name in sessionCookies } }
    }

    companion object {
        fun forMode(mode: Mode): WebLoginSite? = entries.firstOrNull { it.mode == mode }
    }
}

/**
 * Android capabilities the Go core asks for (contract §4.1 "Reverse Bridge"):
 * the system HTTP proxy, pushed to `POST /api/v1/native/proxy` at startup and on changes on API 24+, and
 * `webview.eval` requests arriving on `WS /api/v1/native/bridge`.
 */
class NativeReverseBridge(
    private val context: Context,
    private val client: CoreClient,
    private val scope: CoroutineScope,
) {
    private val connectivity = context.getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager
    private var lastProxy: String? = null
    private var bridgeJob: Job? = null
    private val proxyCallback = object : ConnectivityManager.NetworkCallback() {
        override fun onLinkPropertiesChanged(network: Network, linkProperties: LinkProperties) {
            publishProxy(proxyUrl(linkProperties.httpProxy))
        }
        override fun onLost(network: Network) {
            publishProxy(currentProxy(context))
        }
    }

    fun start() {
        publishProxy(currentProxy(context))
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
            runCatching { connectivity?.registerDefaultNetworkCallback(proxyCallback) }
        }
        bridgeJob = scope.launch { runBridge() }
    }

    fun stop() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
            runCatching { connectivity?.unregisterNetworkCallback(proxyCallback) }
        }
        bridgeJob?.cancel()
        Handler(Looper.getMainLooper()).post {
            webView?.destroy()
            webView = null
            pageUrl = null
        }
    }

    private fun publishProxy(proxy: String) {
        if (proxy == lastProxy) return
        lastProxy = proxy
        scope.launch { runCatching { client.reportProxy(proxy) } }
    }

    private suspend fun runBridge() {
        var attempt = 0
        while (scope.isActive) {
            val closed = CompletableDeferred<Unit>()
            val socket = client.bridgeSocket(object : WebSocketListener() {
                override fun onOpen(webSocket: WebSocket, response: Response) { attempt = 0 }
                override fun onMessage(webSocket: WebSocket, text: String) {
                    scope.launch { webSocket.send(handle(text)) }
                }
                override fun onClosing(webSocket: WebSocket, code: Int, reason: String) {
                    webSocket.close(1000, null)
                    closed.complete(Unit)
                }
                override fun onClosed(webSocket: WebSocket, code: Int, reason: String) { closed.complete(Unit) }
                override fun onFailure(webSocket: WebSocket, t: Throwable, response: Response?) { closed.complete(Unit) }
            })
            try {
                closed.await()
            } finally {
                socket.cancel()
            }
            delay((1000L shl attempt++.coerceAtMost(4)).coerceAtMost(15_000L))
        }
    }

    /** Answers one bridge frame; failures become the reply's `error`, never a dropped request. */
    private suspend fun handle(frame: String): String {
        val request = runCatching { CoreJson.decodeFromString(BridgeRequest.serializer(), frame) }
            .getOrElse { return CoreJson.encodeToString(BridgeResponse.serializer(), BridgeResponse("", error = "bad request frame")) }
        val response = when (request.method) {
            "webview.eval" -> runCatching {
                val params = CoreJson.decodeFromJsonElement<WebEvalParams>(request.params)
                BridgeResponse(request.id, CoreJson.encodeToJsonElement(evalInWebView(params)))
            }.getOrElse { BridgeResponse(request.id, error = it.message ?: it.toString()) }
            else -> BridgeResponse(request.id, error = "unsupported method: ${request.method}")
        }
        return CoreJson.encodeToString(BridgeResponse.serializer(), response)
    }

    // One hidden WebView, kept across calls: YouTube's BotGuard and base.js signing keep state in the
    // page, so a call for the URL already loaded runs in it again instead of reloading it.
    // Touched on the main thread only, except [pending], which the JS interface thread also reads.
    private var webView: WebView? = null
    private var pageUrl: String? = null
    private var pageReady: CompletableDeferred<Unit>? = null
    private val pending = ConcurrentHashMap<String, CancellableContinuation<String>>()
    private val evalLock = Mutex()
    private var seq = 0L

    /**
     * Why this WebView cannot run the core's scripts, or null. They are async functions using `catch {}`
     * (internal/core/web.go bridgeEval, mode_youtube_sign.go): an engine before Chrome 66, such as
     * Android 5.1's stock Chrome 39, cannot parse them, and evaluateJavascript then never answers, so a
     * YouTube play waited out the 45s signing timeout with nothing to tell (#221).
     */
    private val oldWebView: String? by lazy {
        val chrome = chromeMajor(runCatching { WebSettings.getDefaultUserAgent(context) }.getOrDefault(""))
        if (chrome == null || chrome >= MIN_WEBVIEW_CHROME) {
            null
        } else {
            "这台电视的 WebView 是 Chrome $chrome，太旧，跑不了网页签名：请在电脑上打开 MyDouyin 的「客厅伴侣服务」并配对，" +
                "或把 Android System WebView 升级到 Chrome $MIN_WEBVIEW_CHROME 以上"
        }
    }

    private class PageReloadedException : IllegalStateException("页面正在跳转刷新")

    /**
     * Runs [WebEvalParams.js] (an expression whose value may be a Promise resolving to a JSON string,
     * internal/core/web.go bridgeEval) in the page at [WebEvalParams.url]. `evaluateJavascript` does not
     * await Promises, so the settled value comes back through a JS interface keyed by call id.
     */
    private suspend fun evalInWebView(params: WebEvalParams): WebEvalResult = evalLock.withLock {
        withContext(Dispatchers.Main) {
            oldWebView?.let { throw IllegalStateException(it) }
            withTimeout(params.timeoutMs) {
                var value: String? = null
                for (attempt in 0..1) {
                    val view = page(params.url, params.blank)
                    try {
                        value = suspendCancellableCoroutine { cont ->
                            val id = "e${++seq}"
                            pending[id] = cont
                            cont.invokeOnCancellation { pending.remove(id) }
                            view.evaluateJavascript(awaitScript(id, params.js), null)
                        }
                        break
                    } catch (e: PageReloadedException) {
                        // WAF or redirect reloaded the page mid-eval: await the new navigation and retry once (#574).
                        if (attempt == 1) throw e
                    }
                }
                val cookies = collectCookiesForUrl(params.url)
                WebEvalResult(value.orEmpty(), cookies)
            }
        }
    }

    /** The WebView with [url] loaded, or a blank page at its origin, loading it only when it is not the page already open. */
    @SuppressLint("SetJavaScriptEnabled", "JavascriptInterface")
    private suspend fun page(url: String, blank: Boolean): WebView {
        val view = webView ?: try {
            WebView(context).also { v ->
                configureReverseWebView(v)
                v.webChromeClient = WebChromeClient()
                v.addJavascriptInterface(object {
                    @JavascriptInterface fun done(id: String, value: String?) { pending.remove(id)?.resume(value.orEmpty()) }
                    @JavascriptInterface fun fail(id: String, message: String?) {
                        pending.remove(id)?.resumeWithException(IllegalStateException(message ?: "script failed"))
                    }
                }, JS_CALLBACK)
                v.webViewClient = object : WebViewClient() {
                    override fun onPageStarted(view: WebView, startedUrl: String?, favicon: Bitmap?) {
                        // A WAF challenge or redirect navigating the page invalidates any in-flight
                        // evaluateJavascript promise; fail it immediately instead of waiting out the
                        // full timeout, and make subsequent evals await the new page load (#574).
                        if (pageReady?.isCompleted == true) {
                            pageReady = CompletableDeferred()
                        }
                        cancelPendingEvals(PageReloadedException())
                    }

                    override fun onPageFinished(view: WebView, finished: String?) {
                        runCatching { CookieManager.getInstance().flush() }
                        pageReady?.complete(Unit)
                    }
                    @RequiresApi(Build.VERSION_CODES.M)
                    override fun onReceivedError(view: WebView, request: WebResourceRequest, error: WebResourceError) {
                        if (request.isForMainFrame) failPage(error.description.toString())
                    }

                    @Suppress("OVERRIDE_DEPRECATION")
                    override fun onReceivedError(view: WebView, code: Int, description: String?, failingUrl: String?) {
                        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M) failPage(description.orEmpty())
                    }

                    @RequiresApi(Build.VERSION_CODES.O)
                    override fun onRenderProcessGone(view: WebView, detail: RenderProcessGoneDetail): Boolean {
                        if (webView === view) {
                            webView = null
                            pageUrl = null
                            pageReady?.completeExceptionally(IllegalStateException("WebView 渲染进程已重启"))
                            pageReady = null
                            cancelPendingEvals(IllegalStateException("WebView 渲染进程已重启"))
                        }
                        runCatching { view.destroy() }
                        return true
                    }

                    private fun failPage(description: String) {
                        pageUrl = null // load it again next time
                        val err = IllegalStateException("页面打不开：$description")
                        pageReady?.completeExceptionally(err)
                        cancelPendingEvals(err)
                    }
                }
                webView = v
            }
        } catch (t: Throwable) {
            // Many TV ROMs ship without a WebView provider.
            throw IllegalStateException("此电视系统没有可用的 WebView：${t.message}")
        }
        val key = if (blank) "blank:$url" else url
        if (pageUrl != key) {
            val userAgent = if (WebLoginSite.entries.any { it.allowsNavigation(url) }) {
                DESKTOP_CHROME_USER_AGENT
            } else {
                WebSettings.getDefaultUserAgent(context)
            }
            if (view.settings.userAgentString != userAgent) view.settings.userAgentString = userAgent
            if (!blank && WebLoginSite.DOUYIN.allowsNavigation(url)) {
                // A detached WebView otherwise has a 0px viewport, hiding the centered login prompt.
                view.measure(
                    View.MeasureSpec.makeMeasureSpec(1280, View.MeasureSpec.EXACTLY),
                    View.MeasureSpec.makeMeasureSpec(800, View.MeasureSpec.EXACTLY),
                )
                view.layout(0, 0, view.measuredWidth, view.measuredHeight)
            }
            pageUrl = key
            pageReady = CompletableDeferred()
            if (blank) {
                view.loadDataWithBaseURL(url, "<!doctype html><html><head></head><body></body></html>", "text/html", "utf-8", null)
            } else {
                view.loadUrl(url)
            }
        }
        pageReady?.await()
        return view
    }

    private fun cancelPendingEvals(cause: Throwable) {
        val keys = pending.keys.toList()
        for (k in keys) {
            pending.remove(k)?.resumeWithException(cause)
        }
    }

    companion object {
        fun currentProxy(context: Context): String {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                val connectivity = context.getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager
                return proxyUrl(connectivity?.defaultProxy)
            }
            val host = System.getProperty("http.proxyHost")?.takeIf { it.isNotBlank() } ?: return ""
            val port = System.getProperty("http.proxyPort")?.toIntOrNull() ?: return ""
            return if (port > 0) "http://$host:$port" else ""
        }

        fun proxyUrl(info: ProxyInfo?): String {
            val host = info?.host?.takeIf { it.isNotBlank() } ?: return ""
            return if (info.port > 0) "http://$host:${info.port}" else ""
        }

        private const val JS_CALLBACK = "__mydouyinBridge"

        /** The first Chrome whose JavaScript has both async functions (55) and `catch {}` (66). */
        const val MIN_WEBVIEW_CHROME = 66

        /** The Chrome major version in a WebView's default user agent, or null when it names none. */
        fun chromeMajor(userAgent: String): Int? = Regex("""\bChrome/(\d+)\.""").find(userAgent)?.groupValues?.get(1)?.toIntOrNull()

        /**
         * Settles [js], an expression whose value may be a Promise, and reports it to [JS_CALLBACK] under
         * [id]. The expression is inlined rather than passed to `eval`, which a page's CSP may forbid.
         */
        fun awaitScript(id: String, js: String): String {
            val expr = js.trim().trimEnd(';')
            val key = JsonPrimitive(id)
            return "Promise.resolve().then(function(){ return (\n$expr\n); }).then(" +
                "function(v){ $JS_CALLBACK.done($key, typeof v === 'string' ? v : JSON.stringify(v === undefined ? null : v)); }," +
                "function(e){ $JS_CALLBACK.fail($key, String(e && e.message || e)); });"
        }
    }
}

/**
 * Configures the hidden reverse-bridge WebView with storage and third-party cookie support so
 * cross-origin QR sessions (e.g. creator.douyin.com <-> sso.douyin.com) work on Android 9 TV (#477).
 */
@SuppressLint("SetJavaScriptEnabled")
@Suppress("DEPRECATION")
internal fun configureReverseWebView(
    view: WebView,
    cookieManager: CookieManager? = runCatching { CookieManager.getInstance() }.getOrNull(),
) {
    view.settings.javaScriptEnabled = true
    view.settings.domStorageEnabled = true
    view.settings.databaseEnabled = true
    view.settings.useWideViewPort = true
    view.settings.loadWithOverviewMode = true
    view.settings.javaScriptCanOpenWindowsAutomatically = false
    runCatching {
        cookieManager?.setAcceptCookie(true)
        cookieManager?.setAcceptThirdPartyCookies(view, true)
    }
}

/**
 * Reads cookies for [url] plus the site's primary cookie origin when [url] is a subdomain
 * (e.g. creator.douyin.com / sso.douyin.com -> https://www.douyin.com/) so cross-subdomain
 * login cookies like `sessionid` are never missed on Android 9/10 WebViews (#574).
 */
internal fun collectCookiesForUrl(
    url: String,
    cookieManager: CookieManager? = runCatching { CookieManager.getInstance() }.getOrNull(),
): List<String> {
    if (cookieManager == null) return emptyList()
    runCatching { cookieManager.flush() }
    val urls = buildList {
        add(url)
        val site = WebLoginSite.entries.firstOrNull { it.allowsNavigation(url) }
        if (site != null && site.cookieUrl != url) add(site.cookieUrl)
    }
    val merged = LinkedHashMap<String, String>()
    for (u in urls) {
        val raw = runCatching { cookieManager.getCookie(u) }.getOrNull().orEmpty()
        for (part in raw.split(';')) {
            val trimmed = part.trim()
            val eq = trimmed.indexOf('=')
            if (eq > 0) {
                val name = trimmed.substring(0, eq).trim()
                if (name.isNotEmpty()) merged[name] = trimmed
            }
        }
    }
    return merged.values.toList()
}
