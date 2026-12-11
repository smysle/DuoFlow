package dev.margbug.mydouyin.tv.ui

import androidx.compose.ui.unit.dp
import dev.margbug.mydouyin.tv.core.Aspect
import dev.margbug.mydouyin.tv.core.MediaCard
import dev.margbug.mydouyin.tv.core.Mode
import dev.margbug.mydouyin.tv.core.PlaySession
import dev.margbug.mydouyin.tv.core.SearchResponse
import dev.margbug.mydouyin.tv.core.SearchSection
import dev.margbug.mydouyin.tv.core.authorAvatarUrl
import dev.margbug.mydouyin.tv.core.creatorAuthorId
import dev.margbug.mydouyin.tv.core.isUserCard
import dev.margbug.mydouyin.tv.player.DockAction
import dev.margbug.mydouyin.tv.player.DrawerTab
import dev.margbug.mydouyin.tv.player.canOpenCreatorPage
import dev.margbug.mydouyin.tv.player.drawerTabs
import dev.margbug.mydouyin.tv.player.shortFeedButtons
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class DouyinSearchAndCreatorTest {
    @Test
    fun mergeSectionPageAppendsUniqueItemsAndUpdatesOnlyMatchingSection() {
        val users = SearchSection(
            source = Mode.DOUYIN,
            kind = "user",
            label = "用户",
            items = listOf(MediaCard(Mode.DOUYIN, "user:sec1", title = "姜姜是也", authorId = "sec1")),
        )
        val videos = SearchSection(
            source = Mode.DOUYIN,
            kind = "video",
            label = "视频",
            items = listOf(MediaCard(Mode.DOUYIN, "v1"), MediaCard(Mode.DOUYIN, "v2")),
            nextCursor = "search:猫#1",
        )
        val initial = SearchResponse(sections = listOf(users, videos))
        val page2 = SearchSection(
            source = Mode.DOUYIN,
            kind = "video",
            label = "视频",
            items = listOf(MediaCard(Mode.DOUYIN, "v2"), MediaCard(Mode.DOUYIN, "v3")),
            nextCursor = "search:猫#2",
        )

        val merged = initial.mergeSectionPage(videos.sectionKey, page2)
        assertEquals(2, merged.sections.size)
        assertEquals(listOf("user:sec1"), merged.sections[0].items.map { it.id })
        assertEquals(listOf("v1", "v2", "v3"), merged.sections[1].items.map { it.id })
        assertEquals("search:猫#2", merged.sections[1].nextCursor)
    }

    @Test
    fun userCardHelpersAndQueueFilteringHandleUserCardsCleanly() {
        val userCard = MediaCard(
            source = Mode.DOUYIN,
            id = "user:sec-u1",
            title = "姜姜是也",
            cover = "http://127.0.0.1/avatar.jpg",
            extra = buildJsonObject { put("kind", "user") },
        )
        val videoCard = MediaCard(
            source = Mode.DOUYIN,
            id = "v1",
            author = "姜姜是也",
            authorId = "sec-u1",
            extra = buildJsonObject { put("authorAvatar", "http://127.0.0.1/v-avatar.jpg") },
        )

        assertTrue(userCard.isUserCard)
        assertEquals("sec-u1", userCard.creatorAuthorId)
        assertEquals("http://127.0.0.1/avatar.jpg", userCard.authorAvatarUrl)
        assertFalse(videoCard.isUserCard)
        assertEquals("sec-u1", videoCard.creatorAuthorId)
        assertEquals("http://127.0.0.1/v-avatar.jpg", videoCard.authorAvatarUrl)

        val queue = PlaybackQueue(listOf(videoCard), 0, "search:douyin:video|猫")
            .append(listOf(userCard, videoCard, MediaCard(Mode.DOUYIN, "v2")))
        assertEquals(listOf("v1", "v2"), queue.cards.map { it.id })
    }

    @Test
    fun searchGridColumnsAndRowEndDetectionScaleForTabletAndTv() {
        assertTrue(searchGridColumns(420.dp, isTv = false, aspect = Aspect.VERTICAL) >= 3)
        assertTrue(searchGridColumns(900.dp, isTv = false, aspect = Aspect.VERTICAL) >= 6)
        assertEquals(4, searchGridColumns(500.dp, isTv = true, aspect = Aspect.VERTICAL))
        assertFalse(nearRowEnd(4, 10))
        assertTrue(nearRowEnd(7, 10))
    }

    @Test
    fun douyinPlayerExposesCreatorEntryPointOnlyWhenAuthorIdExists() {
        val withAuthor = PlaySession(
            sessionId = "s1",
            source = Mode.DOUYIN,
            id = "v1",
            author = "姜姜是也",
            authorId = "sec-u1",
            streamUrl = "http://127.0.0.1/v1.mp4",
        )
        val withoutAuthor = withAuthor.copy(authorId = "")
        val biliSession = withAuthor.copy(source = Mode.BILI)

        assertTrue(canOpenCreatorPage(withAuthor, null))
        assertFalse(canOpenCreatorPage(withoutAuthor, null))
        assertFalse(canOpenCreatorPage(biliSession, null))

        val buttons = shortFeedButtons(withAuthor, clean = false)
        assertTrue(buttons.any { it.action == DockAction.OpenCreator && it.text == "作者主页" })
        assertFalse(shortFeedButtons(withoutAuthor, clean = false).any { it.action == DockAction.OpenCreator })
        assertFalse(shortFeedButtons(biliSession, clean = false).any { it.action == DockAction.OpenCreator })

        val liveWithAuthor = withAuthor.copy(isLive = true)
        assertTrue(DrawerTab.INTERACT in drawerTabs(liveWithAuthor))
    }

    @Test
    fun creatorStatsFormatLargeCountsInChinese() {
        assertEquals("12.5万 粉丝  ·  1.2亿 获赞  ·  45 作品", formatCreatorStats(125_000, 120_000_000, 45))
        assertEquals("88 粉丝  ·  3 作品", formatCreatorStats(88, 0, 3))
    }

    @Test
    fun douyinMineGridEmptyStatesMatchEachPersonalCenterTab() {
        assertEquals("还没有关注的创作者", gridEmptyState(Mode.DOUYIN, "mine", emptyMap(), fanqieSignedIn = false).message)
        assertEquals("还没有关注的创作者", gridEmptyState(Mode.DOUYIN, "mine", mapOf("tab" to "following"), fanqieSignedIn = false).message)
        assertEquals("还没有喜欢的视频", gridEmptyState(Mode.DOUYIN, "mine", mapOf("tab" to "likes"), fanqieSignedIn = false).message)
        assertEquals("还没有收藏的视频", gridEmptyState(Mode.DOUYIN, "mine", mapOf("tab" to "collect"), fanqieSignedIn = false).message)
        assertEquals("稍后再看还是空的", gridEmptyState(Mode.DOUYIN, "mine", mapOf("tab" to "watch_later"), fanqieSignedIn = false).message)
        assertEquals("还没有发布作品", gridEmptyState(Mode.DOUYIN, "mine", mapOf("tab" to "posts"), fanqieSignedIn = false).message)
    }
}
