package dev.margbug.mydouyin.tv

import android.Manifest
import android.content.pm.ActivityInfo
import android.content.pm.PackageManager
import android.content.res.Configuration
import android.graphics.Color
import android.os.Build
import android.os.Bundle
import android.os.SystemClock
import android.view.InputDevice
import android.view.KeyEvent
import android.view.MotionEvent
import android.view.WindowManager
import androidx.activity.ComponentActivity
import androidx.activity.compose.BackHandler
import androidx.activity.compose.setContent
import androidx.activity.viewModels
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat
import androidx.core.view.WindowCompat
import androidx.core.view.WindowInsetsCompat
import androidx.core.view.WindowInsetsControllerCompat
import androidx.lifecycle.lifecycleScope
import dev.margbug.mydouyin.tv.core.Mode
import dev.margbug.mydouyin.tv.remote.KeyInput
import dev.margbug.mydouyin.tv.remote.KeyPhase
import dev.margbug.mydouyin.tv.remote.KeyRepeatFilter
import dev.margbug.mydouyin.tv.remote.RemoteKey
import dev.margbug.mydouyin.tv.remote.RemoteState
import dev.margbug.mydouyin.tv.remote.ShortPhase
import dev.margbug.mydouyin.tv.remote.UiIntent
import dev.margbug.mydouyin.tv.ui.AppRoot
import dev.margbug.mydouyin.tv.ui.AppViewModel
import dev.margbug.mydouyin.tv.ui.LocalIsTv
import dev.margbug.mydouyin.tv.ui.Page
import dev.margbug.mydouyin.tv.ui.detectIsTvDevice
import dev.margbug.mydouyin.tv.ui.shouldKeepScreenOn
import kotlinx.coroutines.launch

class MainActivity : ComponentActivity() {
    private val vm: AppViewModel by viewModels()
    private val nativeTv by lazy { detectIsTvDevice(this) }
    private var isTv by mutableStateOf(false)
    private var orientation by mutableIntStateOf(Configuration.ORIENTATION_UNDEFINED)

    /** Key codes whose DOWN the state machine took; their UP must not reach Compose or onBackPressed. */
    private val swallowed = HashSet<Int>()

    /** The MiTV 4 remote sends some presses twice: see [KeyRepeatFilter]. */
    private val repeats = KeyRepeatFilter(DUP_WINDOW_MS)
    private var requestedPostNotifications = false

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        isTv = nativeTv
        orientation = resources.configuration.orientation
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        if (isTv) {
            requestedOrientation = ActivityInfo.SCREEN_ORIENTATION_LANDSCAPE
        } else {
            configureTouchEdgeToEdge()
        }
        setContent {
            val ximalayaSession = vm.playback.session?.source == Mode.XIMALAYA
            // Phones/tablets let the screen dim and turn off while pure-audio Ximalaya plays (#463).
            val keepScreenOn = shouldKeepScreenOn(vm.sleepTimer.state) && (isTv || !ximalayaSession)
            LaunchedEffect(keepScreenOn) {
                if (keepScreenOn) {
                    window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                } else {
                    window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                }
            }
            val ximalayaPlaying = ximalayaSession && vm.playback.isPlaying
            LaunchedEffect(ximalayaPlaying) {
                if (ximalayaPlaying && !isTv) {
                    maybeRequestPostNotifications()
                }
            }
            val appDark = vm.themeMode.isDark(isSystemInDarkTheme())
            val inDarkPlayer = isPlayerRemoteState(vm.remote)
            LaunchedEffect(isTv, vm.touchOrientation, inDarkPlayer) {
                val target = when {
                    isTv -> ActivityInfo.SCREEN_ORIENTATION_LANDSCAPE
                    inDarkPlayer -> return@LaunchedEffect // TouchPlayerHeader owns per-video rotation.
                    else -> vm.touchOrientation.baseActivityOrientation()
                }
                if (requestedOrientation != target) requestedOrientation = target
            }
            val systemBarsDark = appDark || inDarkPlayer
            val hideSystemBars = shouldHideTouchSystemBars(isTv, orientation, vm.remote)
            LaunchedEffect(isTv, appDark, systemBarsDark, hideSystemBars) {
                applyWindowAppearance(appDark, systemBarsDark, hideSystemBars)
            }
            CompositionLocalProvider(LocalIsTv provides isTv) {
                BackHandler {
                    vm.onKey(KeyInput(RemoteKey.BACK, KeyPhase.DOWN))
                    vm.onKey(KeyInput(RemoteKey.BACK, KeyPhase.UP))
                }
                AppRoot(vm)
            }
        }
        lifecycleScope.launch { vm.exitRequests.collect { finish() } }
        lifecycleScope.launch {
            vm.injectKeys.collect { name ->
                val code = PHONE_KEYS[name] ?: return@collect
                val t = SystemClock.uptimeMillis()
                dispatchKeyEvent(KeyEvent(t, t, KeyEvent.ACTION_DOWN, code, 0))
                dispatchKeyEvent(KeyEvent(t, t, KeyEvent.ACTION_UP, code, 0))
            }
        }
    }

    @Suppress("DEPRECATION")
    private fun configureTouchEdgeToEdge() {
        window.clearFlags(WindowManager.LayoutParams.FLAG_FULLSCREEN)
        window.addFlags(WindowManager.LayoutParams.FLAG_DRAWS_SYSTEM_BAR_BACKGROUNDS)
        WindowCompat.setDecorFitsSystemWindows(window, false)
        window.statusBarColor = Color.TRANSPARENT
        window.navigationBarColor = Color.TRANSPARENT
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            window.isStatusBarContrastEnforced = false
            window.isNavigationBarContrastEnforced = false
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            window.attributes = window.attributes.apply {
                layoutInDisplayCutoutMode = WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_SHORT_EDGES
            }
        }
        applyTouchSystemBars(
            controller = WindowCompat.getInsetsController(window, window.decorView),
            hideSystemBars = false,
            systemBarsDark = true,
        )
        window.setSoftInputMode(WindowManager.LayoutParams.SOFT_INPUT_ADJUST_RESIZE)
    }

    private fun applyWindowAppearance(appDark: Boolean, systemBarsDark: Boolean, hideSystemBars: Boolean) {
        window.decorView.setBackgroundColor(if (appDark) Color.BLACK else 0xFFF4F5F7.toInt())
        if (!isTv) {
            applyTouchSystemBars(
                controller = WindowCompat.getInsetsController(window, window.decorView),
                hideSystemBars = hideSystemBars,
                systemBarsDark = systemBarsDark,
            )
        }
    }

    private fun syncTouchSystemBars(config: Configuration = resources.configuration) {
        if (orientation != config.orientation) orientation = config.orientation
        val systemDark = (config.uiMode and Configuration.UI_MODE_NIGHT_MASK) == Configuration.UI_MODE_NIGHT_YES
        val appDark = vm.themeMode.isDark(systemDark)
        val systemBarsDark = appDark || isPlayerRemoteState(vm.remote)
        val hideSystemBars = shouldHideTouchSystemBars(isTv, config.orientation, vm.remote)
        applyWindowAppearance(appDark, systemBarsDark, hideSystemBars)
    }

    override fun onConfigurationChanged(newConfig: Configuration) {
        super.onConfigurationChanged(newConfig)
        syncTouchSystemBars(newConfig)
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (hasFocus) syncTouchSystemBars()
    }

    override fun dispatchTouchEvent(ev: MotionEvent): Boolean {
        if (isTv && shouldRestoreTouchMode(nativeTv, ev.actionMasked, ev.source, ev.getToolType(0))) {
            isTv = false
            // The remote action dock pins the short feed and intercepts vertical steps.
            if ((vm.remote as? RemoteState.ShortFeed)?.phase == ShortPhase.ACTION_DOCK) {
                vm.intent(UiIntent.PickedFromList)
            }
            requestedOrientation = vm.touchOrientation.baseActivityOrientation()
            configureTouchEdgeToEdge()
            syncTouchSystemBars()
        }
        return super.dispatchTouchEvent(ev)
    }

    /** Every key passes the remote state machine first; what it does not consume goes to Compose focus. */
    override fun dispatchKeyEvent(event: KeyEvent): Boolean {
        val code = event.keyCode
        if (!isTv && event.action == KeyEvent.ACTION_DOWN && isTvPromotionKey(code)) {
            isTv = true
        }
        if (!isTv && (code == KeyEvent.KEYCODE_BACK || vm.page == Page.SEARCH && event.isPrintingKey)) {
            return super.dispatchKeyEvent(event)
        }
        if (code in KeyEvent.KEYCODE_0..KeyEvent.KEYCODE_9) {
            if (event.action == KeyEvent.ACTION_DOWN && event.repeatCount == 0 && vm.onDigit((code - KeyEvent.KEYCODE_0).toString())) {
                swallowed += code
                return true
            }
            if (event.action == KeyEvent.ACTION_UP && swallowed.remove(code)) return true
            return super.dispatchKeyEvent(event)
        }
        val key = remoteKeyOf(code) ?: return super.dispatchKeyEvent(event)
        if (event.action == KeyEvent.ACTION_DOWN && event.repeatCount == 0 && repeats.dropDown(code, event.eventTime)) return true
        if (event.action == KeyEvent.ACTION_UP && repeats.dropUp(code, event.eventTime)) return true
        when (event.action) {
            KeyEvent.ACTION_DOWN -> {
                val heldByStateMachine = event.repeatCount > 0 && code in swallowed
                if (vm.onKey(KeyInput(key, KeyPhase.DOWN, event.repeatCount)) || heldByStateMachine) {
                    swallowed += code
                    return true
                }
                swallowed -= code
            }
            KeyEvent.ACTION_UP -> if (swallowed.remove(code)) {
                vm.onKey(KeyInput(key, KeyPhase.UP))
                return true
            }
        }
        return super.dispatchKeyEvent(event)
    }

    override fun onStart() {
        super.onStart()
        vm.onStart()
    }

    override fun onResume() {
        super.onResume()
        vm.onResumed()
        syncTouchSystemBars()
    }

    private fun maybeRequestPostNotifications() {
        if (requestedPostNotifications || Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) return
        if (ContextCompat.checkSelfPermission(this, Manifest.permission.POST_NOTIFICATIONS) == PackageManager.PERMISSION_GRANTED) return
        requestedPostNotifications = true
        ActivityCompat.requestPermissions(this, arrayOf(Manifest.permission.POST_NOTIFICATIONS), REQ_POST_NOTIFICATIONS)
    }

    override fun onStop() {
        // Free video MediaCodec decoders on TV SoCs; pure-audio Ximalaya stays alive in PlaybackController (#463).
        vm.onStop()
        super.onStop()
    }

    @Deprecated("Deprecated in Java")
    override fun onTrimMemory(level: Int) {
        super.onTrimMemory(level)
        vm.trimMemory(level)
    }

    companion object {
        /** `remote.key` names from the phone remote page (contract §6). */
        val PHONE_KEYS = mapOf(
            "up" to KeyEvent.KEYCODE_DPAD_UP,
            "down" to KeyEvent.KEYCODE_DPAD_DOWN,
            "left" to KeyEvent.KEYCODE_DPAD_LEFT,
            "right" to KeyEvent.KEYCODE_DPAD_RIGHT,
            "ok" to KeyEvent.KEYCODE_DPAD_CENTER,
            "back" to KeyEvent.KEYCODE_BACK,
            "menu" to KeyEvent.KEYCODE_MENU,
            "play_pause" to KeyEvent.KEYCODE_MEDIA_PLAY_PAUSE,
        )

        /** How soon after a release a second DOWN is this remote's duplicate of the same press. */
        private const val DUP_WINDOW_MS = 50L
        private const val REQ_POST_NOTIFICATIONS = 4630

        fun remoteKeyOf(code: Int): RemoteKey? = when (code) {
            KeyEvent.KEYCODE_DPAD_UP -> RemoteKey.UP
            KeyEvent.KEYCODE_DPAD_DOWN -> RemoteKey.DOWN
            KeyEvent.KEYCODE_DPAD_LEFT -> RemoteKey.LEFT
            KeyEvent.KEYCODE_DPAD_RIGHT -> RemoteKey.RIGHT
            KeyEvent.KEYCODE_DPAD_CENTER, KeyEvent.KEYCODE_ENTER, KeyEvent.KEYCODE_NUMPAD_ENTER, KeyEvent.KEYCODE_BUTTON_A -> RemoteKey.OK
            KeyEvent.KEYCODE_BACK, KeyEvent.KEYCODE_ESCAPE, KeyEvent.KEYCODE_BUTTON_B -> RemoteKey.BACK
            KeyEvent.KEYCODE_MENU, KeyEvent.KEYCODE_SETTINGS, KeyEvent.KEYCODE_INFO -> RemoteKey.MENU
            KeyEvent.KEYCODE_MEDIA_PLAY_PAUSE, KeyEvent.KEYCODE_SPACE, KeyEvent.KEYCODE_HEADSETHOOK -> RemoteKey.PLAY_PAUSE
            KeyEvent.KEYCODE_MEDIA_PLAY -> RemoteKey.PLAY
            KeyEvent.KEYCODE_MEDIA_PAUSE -> RemoteKey.PAUSE
            KeyEvent.KEYCODE_CHANNEL_UP, KeyEvent.KEYCODE_PAGE_UP -> RemoteKey.CHANNEL_UP
            KeyEvent.KEYCODE_CHANNEL_DOWN, KeyEvent.KEYCODE_PAGE_DOWN -> RemoteKey.CHANNEL_DOWN
            KeyEvent.KEYCODE_MEDIA_FAST_FORWARD -> RemoteKey.FAST_FORWARD
            KeyEvent.KEYCODE_MEDIA_REWIND -> RemoteKey.REWIND
            KeyEvent.KEYCODE_MEDIA_NEXT -> RemoteKey.NEXT
            KeyEvent.KEYCODE_MEDIA_PREVIOUS -> RemoteKey.PREVIOUS
            else -> null
        }
    }
}

private tailrec fun baseRemoteOf(state: RemoteState): RemoteState =
    if (state is RemoteState.Modal) baseRemoteOf(state.returnTo) else state

/** True when [state] (unwrapping any modal floating above it) is an active video or live player. */
internal fun isPlayerRemoteState(state: RemoteState): Boolean =
    when (baseRemoteOf(state)) {
        is RemoteState.LongPlayer, is RemoteState.ShortFeed -> true
        else -> false
    }

/**
 * Whether a non-TV window should hide Android system bars (status & navigation bars) during
 * landscape video or live playback (#568). TV mode keeps its fullscreen theme untouched; touch
 * portrait and non-player screens always restore system bars.
 */
internal fun shouldHideTouchSystemBars(
    isTv: Boolean,
    orientation: Int,
    remote: RemoteState,
): Boolean = !isTv && orientation == Configuration.ORIENTATION_LANDSCAPE && isPlayerRemoteState(remote)

/** Applies touch system-bar visibility and icon contrast for the current playback & theme state (#568). */
internal fun applyTouchSystemBars(
    controller: WindowInsetsControllerCompat,
    hideSystemBars: Boolean,
    systemBarsDark: Boolean,
) {
    controller.isAppearanceLightStatusBars = !systemBarsDark
    controller.isAppearanceLightNavigationBars = !systemBarsDark
    if (hideSystemBars) {
        controller.systemBarsBehavior = WindowInsetsControllerCompat.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE
        controller.hide(WindowInsetsCompat.Type.systemBars())
    } else {
        controller.show(WindowInsetsCompat.Type.systemBars())
    }
}

internal fun shouldRestoreTouchMode(nativeTv: Boolean, action: Int, source: Int, tool: Int): Boolean =
    !nativeTv && action == MotionEvent.ACTION_DOWN &&
        (source and InputDevice.SOURCE_TOUCHSCREEN == InputDevice.SOURCE_TOUCHSCREEN ||
            tool == MotionEvent.TOOL_TYPE_FINGER || tool == MotionEvent.TOOL_TYPE_STYLUS)

/** Hardware remote / D-pad keys that promote an undetected AOSP TV box into TV focus mode. */
internal fun isTvPromotionKey(code: Int): Boolean = when (code) {
    KeyEvent.KEYCODE_DPAD_UP,
    KeyEvent.KEYCODE_DPAD_DOWN,
    KeyEvent.KEYCODE_DPAD_LEFT,
    KeyEvent.KEYCODE_DPAD_RIGHT,
    KeyEvent.KEYCODE_DPAD_CENTER,
    KeyEvent.KEYCODE_MENU,
    KeyEvent.KEYCODE_CAPTIONS,
    KeyEvent.KEYCODE_CHANNEL_UP,
    KeyEvent.KEYCODE_CHANNEL_DOWN -> true
    else -> false
}
