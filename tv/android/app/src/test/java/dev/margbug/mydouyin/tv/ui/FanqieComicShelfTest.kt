package dev.margbug.mydouyin.tv.ui

import dev.margbug.mydouyin.tv.core.Aspect
import dev.margbug.mydouyin.tv.core.MediaCard
import dev.margbug.mydouyin.tv.core.Mode
import dev.margbug.mydouyin.tv.remote.OpenAction
import dev.margbug.mydouyin.tv.remote.openActionFor
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class FanqieComicShelfTest {
    @Test
    fun fanqieShelfEmptyStateDistinguishesComicAndNovelByLoginState() {
        val comicSignedOut = gridEmptyState(Mode.FANQIE, "shelf", mapOf("kind" to "comic"), fanqieSignedIn = false)
        assertEquals("还没有同步番茄漫剧收藏。登录番茄小说账号可同步云端漫剧收藏。", comicSignedOut.message)
        assertTrue(comicSignedOut.showFanqieLoginActions)

        val comicSignedIn = gridEmptyState(Mode.FANQIE, "shelf", mapOf("kind" to "comic"), fanqieSignedIn = true)
        assertEquals("暂无番茄漫剧收藏", comicSignedIn.message)
        assertFalse(comicSignedIn.showFanqieLoginActions)

        val novelSignedOut = gridEmptyState(Mode.FANQIE, "shelf", emptyMap(), fanqieSignedIn = false)
        assertEquals("书架还是空的。登录番茄小说账号可同步云端书架与阅读进度。", novelSignedOut.message)
        assertTrue(novelSignedOut.showFanqieLoginActions)

        val novelSignedIn = gridEmptyState(Mode.FANQIE, "shelf", mapOf("kind" to "novel"), fanqieSignedIn = true)
        assertEquals("这里还没有内容", novelSignedIn.message)
        assertFalse(novelSignedIn.showFanqieLoginActions)

        val otherTab = gridEmptyState(Mode.HONGGUO, "track", emptyMap(), fanqieSignedIn = false)
        assertEquals("这里还没有内容", otherTab.message)
        assertFalse(otherTab.showFanqieLoginActions)
    }

    @Test
    fun fanqieComicCardOpensInHongguoShortFeedAndSupportsDetailMenu() {
        val comicCard = MediaCard(
            source = Mode.HONGGUO,
            id = "7300000000000000002",
            title = "水合漫剧",
            badge = "漫剧",
            aspect = Aspect.POSTER,
            isVertical = true,
            totalEpisodes = 45,
        )
        assertEquals(OpenAction.SHORT_FEED, openActionFor(comicCard))
        assertTrue(cardSupportsDetailMenu(comicCard))
    }
}
