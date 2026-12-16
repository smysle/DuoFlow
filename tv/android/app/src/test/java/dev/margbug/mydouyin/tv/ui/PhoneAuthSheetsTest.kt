package dev.margbug.mydouyin.tv.ui

import androidx.activity.ComponentActivity
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.ui.test.ExperimentalTestApi
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.hasSetTextAction
import androidx.compose.ui.test.junit4.createAndroidComposeRule
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performTextInput
import dev.margbug.mydouyin.tv.core.AuthModeStatus
import dev.margbug.mydouyin.tv.core.AuthStatus
import dev.margbug.mydouyin.tv.core.Mode
import dev.margbug.mydouyin.tv.core.ModeInfo
import dev.margbug.mydouyin.tv.remote.ModalKind
import dev.margbug.mydouyin.tv.remote.RemoteState
import dev.margbug.mydouyin.tv.ui.phone.CookiePaste
import dev.margbug.mydouyin.tv.ui.phone.LoginMethod
import dev.margbug.mydouyin.tv.ui.phone.loginMethodsFor
import dev.margbug.mydouyin.tv.ui.phone.parseCookiePaste
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode

@OptIn(ExperimentalTestApi::class)
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], qualifiers = "w390dp-h844dp-port-xhdpi")
@GraphicsMode(GraphicsMode.Mode.NATIVE)
class PhoneAuthSheetsTest {
    @get:Rule
    val compose = createAndroidComposeRule<ComponentActivity>()
    private val core = PhoneTestCore(compose)

    @Before
    fun setUp() {
        core.route = { req, _ ->
            when (req.requestUrl!!.encodedPath) {
                "/api/v1/modes/bili/channels" -> PhoneTestCore.json("""{"channels":[{"id":"home","title":"推荐","kind":"grid"}]}""")
                "/api/v1/auth/bili/import" -> PhoneTestCore.json("""{"signedIn":true,"account":"小明"}""")
                "/api/v1/auth/douyin/qr/start" -> PhoneTestCore.json("""{"sessionId":"s1","qrUrl":"https://www.douyin.com/qr/abc","expiresInSec":60}""")
                "/api/v1/auth/youtube/qr/start" ->
                    PhoneTestCore.json("""{"sessionId":"s2","userCode":"ABCD-EFGH","verificationUrl":"https://www.google.com/device","expiresInSec":60}""")
                else -> null
            }
        }
        core.start()
    }

    @After fun tearDown() = core.stop()

    @Test
    fun cookiePasteRecognisesHeadersAndExportedJson() {
        val json = parseCookiePaste("""[{"name":"SESSDATA","value":"x1","domain":".bilibili.com","expirationDate":1893456000.5,"httpOnly":true},{"name":"","value":"skip"}]""")
        val cookie = (json as CookiePaste.Json).cookies.single()
        assertEquals("SESSDATA", cookie.name)
        assertEquals(1893456000L, cookie.expires)
        assertEquals(true, cookie.httpOnly)

        assertEquals(CookiePaste.Header("SESSDATA=x1; bili_jct=y"), parseCookiePaste("Cookie: SESSDATA=x1; bili_jct=y"))
        assertEquals(CookiePaste.Invalid, parseCookiePaste("not a cookie"))
        assertEquals(CookiePaste.Invalid, parseCookiePaste("[1, 2]"))
    }

    @Test
    fun loginMethodsFollowWhatThePlatformSupports() {
        assertEquals(
            listOf(LoginMethod.QR, LoginMethod.WEB, LoginMethod.COOKIE, LoginMethod.COMPANION),
            loginMethodsFor(Mode.DOUYIN, ModeInfo(Mode.DOUYIN), AuthModeStatus(canQr = true, canImport = true)),
        )
        // TikTok has no QR login: web and cookie paste only.
        assertEquals(
            listOf(LoginMethod.WEB, LoginMethod.COOKIE, LoginMethod.COMPANION),
            loginMethodsFor(Mode.TIKTOK, ModeInfo(Mode.TIKTOK), AuthModeStatus(canImport = true)),
        )
    }

    private fun touchRoot(): AppViewModel {
        val vm = core.readyVm(Mode.BILI)
        compose.setContent { CompositionLocalProvider(LocalIsTv provides false) { AppRoot(vm) } }
        core.await { vm.channels is Load.Ready }
        return vm
    }

    @Test
    fun accountSheetImportsAPastedCookieHeader() {
        val vm = touchRoot()
        core.setState(vm, "auth", AuthStatus(mapOf("bili" to AuthModeStatus(canQr = true, canImport = true))))
        compose.runOnIdle { vm.openAccount(Mode.BILI) }
        compose.onNodeWithText("选择登录方式").assertIsDisplayed()
        compose.onNodeWithText("粘贴 Cookie").performClick()
        compose.onNode(hasSetTextAction()).performTextInput("Cookie: SESSDATA=abc; bili_jct=def")
        compose.onNodeWithText("导入登录").performClick()

        core.await { (vm.remote as? RemoteState.Modal)?.kind != ModalKind.LOGOUT }
        val body = core.requests.single { it.first.requestUrl!!.encodedPath == "/api/v1/auth/bili/import" }.second
        assertEquals("SESSDATA=abc; bili_jct=def", body)
    }

    @Test
    fun signedInAccountOffersSignOut() {
        val vm = touchRoot()
        core.setState(vm, "auth", AuthStatus(mapOf("bili" to AuthModeStatus(signedIn = true, account = "小明", canQr = true))))
        compose.runOnIdle { vm.openAccount(Mode.BILI) }
        compose.onNodeWithText("小明").assertIsDisplayed()
        compose.onNodeWithText("重新登录").assertIsDisplayed()
        compose.onNodeWithText("退出登录").performClick()
        core.await { "/api/v1/auth/bili/logout" in core.paths() }
    }

    @Test
    fun deviceCodeLoginShowsTheCodeWithCopyAndBrowserButtons() {
        val vm = touchRoot()
        compose.runOnIdle { vm.startLogin(Mode.YOUTUBE) }
        core.await { vm.login?.start is Load.Ready }
        compose.onNodeWithText("ABCD-EFGH").assertIsDisplayed()
        compose.onNodeWithText("复制设备码").assertIsDisplayed()
        compose.onNodeWithText("打开浏览器").assertIsDisplayed()
    }

    @Test
    fun douyinQrLoginKeepsTheAppDeepLink() {
        val vm = touchRoot()
        compose.runOnIdle { vm.startLogin(Mode.DOUYIN) }
        core.await { vm.login?.start is Load.Ready }
        compose.onNodeWithText("打开抖音 App 确认登录").assertIsDisplayed()
        assertEquals(ModalKind.LOGIN, (vm.remote as RemoteState.Modal).kind)
    }
}
