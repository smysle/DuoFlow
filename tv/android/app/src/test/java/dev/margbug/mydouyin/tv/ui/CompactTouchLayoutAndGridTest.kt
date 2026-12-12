package dev.margbug.mydouyin.tv.ui

import androidx.activity.ComponentActivity
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.click
import androidx.compose.ui.test.getUnclippedBoundsInRoot
import androidx.compose.ui.test.hasSetTextAction
import androidx.compose.ui.test.junit4.createAndroidComposeRule
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.onRoot
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performImeAction
import androidx.compose.ui.test.performSemanticsAction
import androidx.compose.ui.test.performTextInput
import androidx.compose.ui.test.performTouchInput
import androidx.compose.ui.text.TextLayoutResult
import androidx.compose.ui.unit.dp
import dev.margbug.mydouyin.tv.core.Aspect
import dev.margbug.mydouyin.tv.core.CoreClient
import dev.margbug.mydouyin.tv.core.CoreEndpoint
import dev.margbug.mydouyin.tv.core.CoreJson
import dev.margbug.mydouyin.tv.core.FeedPage
import dev.margbug.mydouyin.tv.core.MediaCard
import dev.margbug.mydouyin.tv.core.Mode
import dev.margbug.mydouyin.tv.core.SearchResponse
import dev.margbug.mydouyin.tv.core.SearchSection
import java.util.concurrent.atomic.AtomicInteger
import okhttp3.mockwebserver.Dispatcher
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import okhttp3.mockwebserver.RecordedRequest
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode
import org.robolectric.shadows.ShadowLooper

private val videos = List(39) { index ->
    MediaCard(Mode.BILI, "$index", "第${index}集 关于轻小说与动画的长标题", subtitle = "作者 · 今天")
}
private val mixed = SearchSection(Mode.BILI, items = listOf(
    MediaCard(Mode.BILI, "series", "番剧", aspect = Aspect.PORTRAIT),
) + videos)

class CompactGridTest {
    @Test fun landscapeWinsAtHalfOrMoreEvenWhenTheFirstResultIsAPoster() {
        assertEquals(Aspect.LANDSCAPE, sectionGridAspect(mixed))
        assertEquals(Aspect.LANDSCAPE, sectionGridAspect(mixed.copy(items = mixed.items.take(2))))
        assertEquals(Aspect.PORTRAIT, sectionGridAspect(mixed.copy(items = mixed.items.take(1))))
        val vertical = listOf(videos[0], videos[1].copy(isVertical = true), videos[2].copy(source = Mode.DOUYIN))
        assertEquals(Aspect.VERTICAL, sectionGridAspect(mixed.copy(items = vertical)))
    }

    @Test fun narrowTouchGridsHaveTwoColumnsRegardlessOfCoverShape() {
        for (aspect in Aspect.entries) {
            assertEquals(1, searchGridColumns(239.dp, false, aspect))
            assertEquals(2, searchGridColumns(240.dp, false, aspect))
            assertEquals(2, searchGridColumns(420.dp, false, aspect))
            assertEquals(2, touchGridColumns(366.dp, aspect, 16.dp))
            assertEquals(2, searchGridColumns(599.dp, false, aspect))
        }
        assertEquals(4, searchGridColumns(600.dp, false, Aspect.VERTICAL))
        assertEquals(4, searchGridColumns(500.dp, true, Aspect.VERTICAL))
    }
}

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], qualifiers = "w390dp-h844dp-port-xhdpi")
@GraphicsMode(GraphicsMode.Mode.NATIVE)
class CompactTouchLayoutAndGridTest {
    @get:Rule val compose = createAndroidComposeRule<ComponentActivity>()
    private val server = MockWebServer()
    private val popularRequests = AtomicInteger()
    private lateinit var vm: AppViewModel

    private fun awaitResponse(ready: () -> Boolean) {
        compose.waitUntil(5_000) {
            ShadowLooper.idleMainLooper()
            ready()
        }
        compose.waitForIdle()
    }

    private fun openBrowse() {
        server.dispatcher = object : Dispatcher() {
            override fun dispatch(request: RecordedRequest): MockResponse {
                val url = requireNotNull(request.requestUrl)
                val body = when (url.encodedPath) {
                    "/api/v1/modes/bili/channels" -> """{"channels":[{"id":"home","title":"推荐","kind":"grid"},{"id":"hot","title":"热门","kind":"grid"}]}"""
                    "/api/v1/modes/bili/feed" -> {
                        val cards = if (url.queryParameter("channel") == "hot") {
                            listOf(MediaCard(Mode.BILI, "hot", "热门第${popularRequests.incrementAndGet()}次"))
                        } else videos
                        CoreJson.encodeToString(FeedPage.serializer(), FeedPage(items = cards))
                    }
                    "/api/v1/search" -> CoreJson.encodeToString(SearchResponse.serializer(), SearchResponse(listOf(mixed)))
                    else -> "{}"
                }
                return MockResponse().setBody(body)
            }
        }
        server.start()
        val app = compose.activity.application
        if (app.applicationInfo.nativeLibraryDir == null) app.applicationInfo.nativeLibraryDir = app.cacheDir.absolutePath
        vm = AppViewModel(app)
        awaitResponse { vm.core != CoreUi.Starting }
        AppViewModel::class.java.getDeclaredField("client").apply {
            isAccessible = true
            set(vm, CoreClient(CoreEndpoint(apiBaseUrl = server.url("/").toString())))
        }
        AppViewModel::class.java.getDeclaredMethod("setCore", CoreUi::class.java).apply {
            isAccessible = true
            invoke(vm, CoreUi.Ready)
        }
        vm.selectMode(Mode.BILI)
        compose.setContent { CompositionLocalProvider(LocalIsTv provides false) { AppRoot(vm) } }
        awaitResponse { vm.feeds["bili/home"]?.load is Load.Ready }
    }

    @After fun close() {
        if (::vm.isInitialized) vm.playback.close()
        server.shutdown()
    }

    @Test fun drawerDismissesOnBackdropAndChannelOrModeSelection() {
        openBrowse()
        compose.onNodeWithContentDescription("展开导航").performClick()
        compose.onRoot().performTouchInput { click(centerRight) }
        compose.onNodeWithContentDescription("收起导航").assertDoesNotExist()
        compose.onNodeWithContentDescription("展开导航").performClick()
        compose.onNodeWithContentDescription("热门").performClick()
        compose.onNodeWithContentDescription("收起导航").assertDoesNotExist()
        awaitResponse { vm.feeds["bili/hot"]?.load is Load.Ready }
        compose.onNodeWithText("热门第1次").assertIsDisplayed()
        compose.onNodeWithContentDescription("展开导航").performClick()
        compose.onNodeWithText("MyBili · 切换模式").performClick()
        compose.onNodeWithText("切换模式").assertIsDisplayed()
        compose.onNodeWithContentDescription("收起导航").assertDoesNotExist()
    }

    @Test fun phoneUsesFullWidthAndCanSwitchRefreshAndNavigate() {
        openBrowse()
        compose.onNodeWithContentDescription("设置").assertDoesNotExist()
        val first = compose.onNodeWithText(videos[0].title).getUnclippedBoundsInRoot()
        val second = compose.onNodeWithText(videos[1].title).getUnclippedBoundsInRoot()
        val third = compose.onNodeWithText(videos[2].title).getUnclippedBoundsInRoot()
        assertTrue(first.left < 24.dp && second.right > 366.dp)
        assertEquals(first.top, second.top)
        assertTrue(third.top > first.top && third.left == first.left)
        compose.onNodeWithText("热门").performClick()
        awaitResponse { vm.feeds["bili/hot"]?.load is Load.Ready }
        compose.onNodeWithText("热门第1次").assertIsDisplayed()
        compose.onNodeWithContentDescription("刷新").performClick()
        awaitResponse { popularRequests.get() == 2 && vm.feeds["bili/hot"]?.load is Load.Ready }
        compose.onNodeWithText("热门第2次").assertIsDisplayed()
        compose.onNodeWithContentDescription("展开导航").performClick()
        compose.onNodeWithText("设置").performClick()
        compose.onNodeWithContentDescription("收起导航").assertDoesNotExist()
        assertEquals(Page.SETTINGS, vm.page)
        compose.onNodeWithContentDescription("返回浏览").performClick()
        compose.onNodeWithText("热门第2次").assertIsDisplayed()
        compose.onNodeWithText("哔哩哔哩").performClick()
        compose.onNodeWithText("切换模式").assertIsDisplayed()
    }

    @Test fun phoneSearchAlignsPosterWithLandscapeVideosAndBackDismissesDrawerFirst() {
        openBrowse()
        compose.onNodeWithContentDescription("搜索").performClick()
        compose.waitForIdle()
        assertEquals(Mode.BILI, vm.search.lockedMode)
        val field = compose.onNode(hasSetTextAction())
        field.performTextInput("动画")
        field.performImeAction()
        awaitResponse { vm.search.submission?.load is Load.Ready }
        val poster = compose.onNodeWithText("番剧").getUnclippedBoundsInRoot()
        val video = compose.onNodeWithText(videos[0].title).getUnclippedBoundsInRoot()
        val next = compose.onNodeWithText(videos[1].title).getUnclippedBoundsInRoot()
        assertEquals(poster.top, video.top)
        assertTrue(next.top > video.top && next.left == poster.left)
        val layouts = mutableListOf<TextLayoutResult>()
        compose.onNodeWithText(videos[0].title).performSemanticsAction(SemanticsActions.GetTextLayoutResult) { it(layouts) }
        assertEquals(2, layouts.single().lineCount)
        compose.onNodeWithContentDescription("展开导航").performClick()
        compose.runOnIdle { compose.activity.onBackPressedDispatcher.onBackPressed() }
        compose.onNodeWithContentDescription("收起导航").assertDoesNotExist()
        assertEquals(Page.SEARCH, vm.page)
    }

    @Test @Config(qualifiers = "w800dp-h600dp-land-xhdpi")
    fun tabletKeepsItsRailAndModeSearchBar() {
        openBrowse()
        compose.onNodeWithContentDescription("设置").assertIsDisplayed()
        compose.onNodeWithText("搜索${vm.modeInfo().label}", substring = true).assertIsDisplayed()
        compose.onNodeWithContentDescription("刷新").assertDoesNotExist()
    }
}
