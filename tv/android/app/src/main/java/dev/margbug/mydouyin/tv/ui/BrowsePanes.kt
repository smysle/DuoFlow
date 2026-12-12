package dev.margbug.mydouyin.tv.ui

import androidx.compose.animation.Crossfade
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.background
import androidx.compose.foundation.gestures.LocalBringIntoViewSpec
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyRow
import androidx.compose.foundation.lazy.grid.GridCells
import androidx.compose.foundation.lazy.grid.LazyVerticalGrid
import androidx.compose.foundation.lazy.grid.itemsIndexed
import androidx.compose.foundation.lazy.grid.rememberLazyGridState
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.snapshotFlow
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.focusRestorer
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.tv.material3.MaterialTheme
import androidx.tv.material3.Text
import dev.margbug.mydouyin.tv.core.Aspect
import dev.margbug.mydouyin.tv.core.ChannelKind
import dev.margbug.mydouyin.tv.core.ChannelTab
import dev.margbug.mydouyin.tv.core.FeedPage
import dev.margbug.mydouyin.tv.core.MediaCard
import dev.margbug.mydouyin.tv.core.Mode
import dev.margbug.mydouyin.tv.core.ModeInfo
import dev.margbug.mydouyin.tv.core.Shelf
import dev.margbug.mydouyin.tv.core.WebLoginSite
import dev.margbug.mydouyin.tv.core.isHongguoReservation
import dev.margbug.mydouyin.tv.ui.theme.TvColors

@OptIn(ExperimentalFoundationApi::class)
private val ColumnPivot = PivotSpec(0.42f)

@OptIn(ExperimentalFoundationApi::class)
private val RowPivot = PivotSpec(0.2f)

/** What a channel shows depends on its kind (contract §5 ChannelTab). */
@Composable
fun ChannelPane(vm: AppViewModel, tab: ChannelTab) {
    val info = vm.modeInfo()
    val searchable = modeSupportsSearch(vm.mode, info)
    Column(Modifier.fillMaxSize()) {
        if (searchable && !LocalCompactTouch.current) {
            ModeSearchBar(vm, info, tab)
        }
        Box(Modifier.weight(1f).fillMaxSize()) {
            when {
                tab.kind == ChannelKind.SOURCES -> SourcesPane(vm)
                tab.kind == ChannelKind.DISK -> DiskPane(vm)
                tab.kind == ChannelKind.LIVE && vm.mode == Mode.TVBOX -> LivePane(vm)
                else -> FeedPane(vm, tab)
            }
        }
    }
}

/** Compact right-pane top bar offering direct single-platform search (#469). */
@Composable
internal fun ModeSearchBar(vm: AppViewModel, info: ModeInfo, tab: ChannelTab) {
    val isTv = LocalIsTv.current
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .padding(top = 4.dp, end = 4.dp, bottom = if (isTv) 4.dp else 8.dp),
        horizontalArrangement = Arrangement.SpaceBetween,
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Text(
            text = "${info.label} · ${tab.title}",
            style = if (isTv) MaterialTheme.typography.titleMedium else MaterialTheme.typography.titleSmall,
            color = TvColors.textDim,
            maxLines = 1,
            overflow = TextOverflow.Ellipsis,
            modifier = Modifier.weight(1f).padding(end = 12.dp),
        )
        PillButton(
            text = modeSearchButtonLabel(info),
            onClick = { vm.openModeSearch() },
            leading = "⌕",
            onFocus = { if (it) vm.onNonCardContentFocused() },
        )
    }
}

@Composable
private fun FeedPane(vm: AppViewModel, tab: ChannelTab) {
    val key = vm.feedKey(vm.mode, tab.id)
    val state = vm.feeds[key] ?: return StatusMessage("加载中…")
    when (val load = state.load) {
        Load.Loading -> StatusMessage("加载中…")
        is Load.Failed -> ErrorPane(vm, load.error) { vm.reloadFeed() }
        is Load.Ready -> {
            val page = load.value
            val asGrid = tab.kind == ChannelKind.GRID || tab.kind == ChannelKind.SHORT_FEED || tab.kind == ChannelKind.LIVE ||
                page.shelves.isEmpty()
            if (asGrid) GridFeed(vm, key, tab, page, state) else ShelvesFeed(vm, key, page)
        }
    }
}

/** Faded poster behind the hero header; it follows the debounced focused card. */
@Composable
fun HeroBackdrop(vm: AppViewModel) {
    val hero = vm.hero ?: return
    Crossfade(hero, label = "backdrop") { card ->
        val ground = TvColors.ground
        Box(Modifier.fillMaxSize()) {
            Cover(LocalCoverUrl.current(card), Modifier.fillMaxWidth(0.68f).fillMaxHeight(0.62f).align(Alignment.TopEnd), alpha = if (TvColors.isDark) 0.55f else 0.28f)
            Box(Modifier.fillMaxSize().background(Brush.horizontalGradient(0.25f to ground, 0.6f to ground.copy(alpha = 0.6f), 1f to Color.Transparent)))
            Box(Modifier.fillMaxSize().background(Brush.verticalGradient(0.3f to Color.Transparent, 0.62f to ground)))
        }
    }
}

@Composable
private fun HeroHeader(card: MediaCard?, compact: Boolean = false) {
    Column(Modifier.fillMaxWidth().height(if (compact) 136.dp else 176.dp).padding(top = 4.dp, end = 280.dp), verticalArrangement = Arrangement.Bottom) {
        if (card == null) return@Column
        Text(card.title, style = MaterialTheme.typography.headlineMedium, color = TvColors.text, maxLines = 1, overflow = TextOverflow.Ellipsis)
        val meta = listOf(card.score.takeIf { it.isNotEmpty() }?.let { "★ $it" }, card.badge, card.author, card.subtitle)
            .filter { !it.isNullOrEmpty() }.joinToString("  ·  ")
        if (meta.isNotEmpty()) Text(meta, style = MaterialTheme.typography.bodyMedium, color = TvColors.textDim, maxLines = 2, modifier = Modifier.padding(top = 6.dp))
        if (card.progressSec > 0) {
            val verb = if (card.source == Mode.XIMALAYA) "听到" else "看到"
            Text(
                "$verb ${formatTime(card.progressSec.toLong())}" + if (card.totalEpisodes > 0) " · 第 ${card.episode.coerceAtLeast(1)}/${card.totalEpisodes} 集" else "",
                style = MaterialTheme.typography.labelMedium,
                color = TvColors.text,
                modifier = Modifier.padding(top = 8.dp),
            )
        }
    }
}

/** Horizontal modes: hero header plus rows; vertical modes: rows of 9:16 covers. */
@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun ShelvesFeed(vm: AppViewModel, key: String, page: FeedPage) {
    val isTv = LocalIsTv.current
    val horizontal = !vm.modeInfo().isVertical
    val continueRow = vm.history.valueOrNull?.filter { it.source == vm.mode && it.progressSec > 0 }.orEmpty()
    val shelves = buildList {
        if (horizontal && continueRow.isNotEmpty()) add(Shelf("continue", "继续观看", Aspect.LANDSCAPE, continueRow.take(20)))
        addAll(page.shelves.filter { it.items.isNotEmpty() })
        if (page.items.isNotEmpty()) add(Shelf("all", "全部", page.items.first().aspect, page.items))
    }
    if (shelves.isEmpty()) {
        StatusMessage("这里还没有内容")
        return
    }
    Column(Modifier.fillMaxSize()) {
        if (isTv && horizontal) {
            HeroHeader(
                card = vm.hero ?: page.hero ?: shelves.firstOrNull()?.items?.firstOrNull(),
                compact = modeSupportsSearch(vm.mode, vm.modeInfo()),
            )
        }
        CompositionLocalProvider(LocalBringIntoViewSpec provides ColumnPivot) {
            LazyColumn(
                Modifier.fillMaxSize().focusRestorer(),
                contentPadding = PaddingValues(top = 12.dp, bottom = if (isTv) 120.dp else 20.dp),
                verticalArrangement = Arrangement.spacedBy(20.dp),
            ) {
                itemsIndexed(shelves, key = { i, s -> "${s.id}:$i" }) { row, shelf -> ShelfRow(vm, key, shelf, first = row == 0) }
            }
        }
    }
}

@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun ShelfRow(vm: AppViewModel, key: String, shelf: Shelf, first: Boolean) {
    val aspect = if (vm.modeInfo().isVertical && shelf.aspect == Aspect.LANDSCAPE) Aspect.VERTICAL else shelf.aspect
    Column {
        SectionTitle(shelf.title)
        CompositionLocalProvider(LocalBringIntoViewSpec provides RowPivot) {
            LazyRow(
                Modifier.focusRestorer(),
                horizontalArrangement = Arrangement.spacedBy(16.dp),
                contentPadding = PaddingValues(vertical = 10.dp, horizontal = 6.dp),
            ) {
                itemsIndexed(shelf.items, key = { i, c -> "${c.source.id}:${c.id}:$i" }) { i, card ->
                    val focusKey = "$key/${shelf.id}/${card.id}/$i"
                    MediaCardView(
                        card = card,
                        aspect = aspect,
                        onClick = { vm.openCard(card, shelf.items, if (shelf.id == "all") key else null) },
                        onFocused = { vm.onCardFocused(card, focusKey, shelf.items, if (shelf.id == "all") key else null) },
                        restoreFocus = vm.restoreFocusKey == focusKey || (first && i == 0 && vm.restoreFocusKey == FOCUS_FIRST),
                        onRestored = { vm.restoreFocusKey = null },
                    )
                }
            }
        }
    }
}

internal fun gridFeedAspect(
    mode: Mode,
    isVerticalMode: Boolean,
    tab: ChannelTab,
    items: List<MediaCard>,
): Aspect = when {
    mode == Mode.DOUYIN && tab.id == "picks" -> Aspect.LANDSCAPE
    items.isNotEmpty() && items.all { it.aspect == Aspect.LANDSCAPE } -> Aspect.LANDSCAPE
    isVerticalMode -> Aspect.VERTICAL
    items.isNotEmpty() -> items.first().aspect
    else -> Aspect.LANDSCAPE
}

internal fun touchGridColumns(availableWidth: Dp, aspect: Aspect, spacing: Dp): Int = when {
    availableWidth < 240.dp -> 1
    availableWidth < CompactTouchWidth -> 2
    else -> tabletColumns(availableWidth - 12.dp, cardWidth(aspect), spacing)
}

/** Filterable, paging grid: 4 landscape or 6 portrait cards per row on TV. */
@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun GridFeed(vm: AppViewModel, key: String, tab: ChannelTab, page: FeedPage, state: FeedState) {
    val items = page.items.ifEmpty { page.shelves.flatMap { it.items } }
    val isTv = LocalIsTv.current
    val mode = vm.mode
    val aspect = gridFeedAspect(mode, vm.modeInfo().isVertical, tab, items)
    Column(Modifier.fillMaxSize()) {
        if (page.filters.isNotEmpty()) {
            Column(Modifier.padding(bottom = 8.dp).focusRestorer(), verticalArrangement = Arrangement.spacedBy(6.dp)) {
                page.filters.forEach { group ->
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        Text(group.label, style = MaterialTheme.typography.labelMedium, color = TvColors.textDim, modifier = Modifier.width(56.dp))
                        LazyRow(horizontalArrangement = Arrangement.spacedBy(8.dp), contentPadding = PaddingValues(vertical = 4.dp, horizontal = 4.dp)) {
                            itemsIndexed(group.options, key = { i, opt -> "${opt.value}:$i" }) { _, opt ->
                                val selected = (state.filter[group.key] ?: group.options.first().value) == opt.value
                                PillButton(opt.label, { vm.setFilter(group.key, opt.value) }, selected = selected)
                            }
                        }
                    }
                }
            }
        }
        if (mode == Mode.HONGGUO && tab.id == "track" && state.filter["track"] == "reservations" && items.isNotEmpty()) {
            Text(
                text = if (isTv) "按菜单键或长按确定键可移除「已上线」或取消预约" else "长按卡片可移除「已上线」或取消预约",
                style = MaterialTheme.typography.labelMedium,
                color = TvColors.textDim,
                modifier = Modifier.padding(start = 6.dp, bottom = 4.dp),
            )
        }
        // A page left with less than a row once live rooms and 图文 are dropped fetches the next
        // at once: a TV loads more only as focus nears the end, which one card never asks for (#377).
        if (page.hasMore && items.size < 6) LaunchedEffect(key, page.nextCursor) { vm.loadMore(mode, tab.id) }
        if (items.isEmpty()) {
            val empty = gridEmptyState(mode, tab.id, state.filter, vm.isSignedIn(Mode.FANQIE))
            if (empty.showFanqieLoginActions) {
                StatusMessage(
                    empty.message,
                    actionLabel = if (!isTv && WebLoginSite.forMode(Mode.FANQIE) != null) "网页登录" else "登录番茄小说",
                    onAction = { vm.startLogin(Mode.FANQIE, preferWeb = !isTv) },
                    secondLabel = "桌面伴侣同步",
                    onSecond = { vm.showPage(Page.COMPANION) },
                )
            } else {
                StatusMessage(empty.message)
            }
            return@Column
        }
        BoxWithConstraints(Modifier.fillMaxSize()) {
            val columns = if (isTv) {
                if (aspect == Aspect.LANDSCAPE) 4 else 6
            } else touchGridColumns(maxWidth, aspect, 16.dp)
            val inset = if (LocalCompactTouch.current) 0.dp else 6.dp
            val grid = rememberLazyGridState()
            if (!isTv && page.hasMore) {
                LaunchedEffect(grid, key, page.nextCursor, columns, items.size) {
                    snapshotFlow {
                        val layout = grid.layoutInfo
                        layout.totalItemsCount == items.size && nearGridEnd(layout.visibleItemsInfo.lastOrNull()?.index, items.size, columns)
                    }.collect { nearEnd ->
                        if (nearEnd) vm.loadMore(mode, tab.id)
                    }
                }
            }
            CompositionLocalProvider(LocalBringIntoViewSpec provides ColumnPivot) {
                LazyVerticalGrid(
                    columns = GridCells.Fixed(columns),
                    modifier = Modifier.fillMaxSize().focusRestorer(),
                    state = grid,
                    contentPadding = PaddingValues(top = 10.dp, bottom = if (isTv) 120.dp else 20.dp, start = inset, end = inset),
                    horizontalArrangement = Arrangement.spacedBy(16.dp),
                    verticalArrangement = Arrangement.spacedBy(18.dp),
                ) {
                    itemsIndexed(items, key = { i, c -> "${c.source.id}:${c.id}:$i" }) { i, card ->
                        val focusKey = "$key/grid/${card.id}/$i"
                        val cardLongClick: (() -> Unit)? = when {
                            card.isHongguoReservation -> ({ vm.openCardMenu(card, focusKey, items, key) })
                            mode == Mode.HONGGUO && tab.id == "track" && state.filter["track"] == "recent" -> ({
                                vm.openCardMenu(card, focusKey, items, key)
                            })
                            mode == Mode.DOUYIN && (tab.id == "recommend" || tab.id == "picks") &&
                                !card.isLive && !card.isCollection -> ({
                                vm.openCardMenu(card, focusKey, items, key)
                            })
                            else -> null
                        }
                        MediaCardView(
                            card = card,
                            aspect = aspect,
                            width = null,
                            onClick = { vm.openCard(card, items, key) },
                            onLongClick = cardLongClick,
                            onFocused = {
                                vm.onCardFocused(card, focusKey, items, key)
                                if (isTv && nearGridEnd(i, items.size, columns)) vm.loadMore(mode, tab.id)
                            },
                            restoreFocus = vm.restoreFocusKey == focusKey || (i == 0 && vm.restoreFocusKey == FOCUS_FIRST),
                            onRestored = { vm.restoreFocusKey = null },
                        )
                    }
                }
            }
        }
    }
}

internal data class GridEmptyState(
    val message: String,
    val showFanqieLoginActions: Boolean = false,
)

internal fun gridEmptyState(
    mode: Mode,
    tabId: String,
    filter: Map<String, String>,
    fanqieSignedIn: Boolean,
): GridEmptyState {
    if (mode == Mode.FANQIE && tabId == "shelf") {
        val comic = filter["kind"] == "comic"
        return when {
            comic && !fanqieSignedIn -> GridEmptyState(
                message = "还没有同步番茄漫剧收藏。登录番茄小说账号可同步云端漫剧收藏。",
                showFanqieLoginActions = true,
            )
            comic -> GridEmptyState(message = "暂无番茄漫剧收藏")
            !fanqieSignedIn -> GridEmptyState(
                message = "书架还是空的。登录番茄小说账号可同步云端书架与阅读进度。",
                showFanqieLoginActions = true,
            )
            else -> GridEmptyState(message = "这里还没有内容")
        }
    }
    if (mode == Mode.BILI && tabId == "dynamic") {
        return GridEmptyState(
            message = if (filter["type"] == "video") "暂无关注 UP 主的新视频" else "暂无关注 UP 主的新动态",
        )
    }
    if (mode == Mode.DOUYIN && tabId == "mine") {
        return GridEmptyState(
            message = when (filter["tab"].orEmpty()) {
                "", "following" -> "还没有关注的创作者"
                "likes" -> "还没有喜欢的视频"
                "collect" -> "还没有收藏的视频"
                "mix" -> "还没有收藏的合集"
                "watch_later" -> "稍后再看还是空的"
                "public_posts" -> "没有标记为公开的作品"
                "posts" -> "还没有发布作品"
                else -> "这里还没有内容"
            },
        )
    }
    return GridEmptyState(message = "这里还没有内容")
}

internal fun tabletColumns(width: Dp, cardWidth: Dp, spacing: Dp): Int =
    ((width + spacing) / (cardWidth + spacing)).toInt().coerceAtLeast(1)

internal fun nearGridEnd(lastVisible: Int?, total: Int, columns: Int): Boolean =
    lastVisible != null && total > 0 && lastVisible >= total - columns * 2
