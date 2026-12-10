package dev.margbug.mydouyin.tv.ui

import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.background
import androidx.compose.foundation.focusGroup
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.gestures.LocalBringIntoViewSpec
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawingPadding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyRow
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.remember
import androidx.compose.runtime.withFrameNanos
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusProperties
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.focus.focusRestorer
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.tv.material3.MaterialTheme
import androidx.tv.material3.Text
import dev.margbug.mydouyin.tv.core.Aspect
import dev.margbug.mydouyin.tv.core.Detail
import dev.margbug.mydouyin.tv.core.InteractAction
import dev.margbug.mydouyin.tv.core.Mode
import dev.margbug.mydouyin.tv.remote.KeyInput
import dev.margbug.mydouyin.tv.remote.KeyPhase
import dev.margbug.mydouyin.tv.remote.RemoteKey
import dev.margbug.mydouyin.tv.ui.theme.LocalAccent
import dev.margbug.mydouyin.tv.ui.theme.TvColors
import dev.margbug.mydouyin.tv.ui.theme.TvDims

const val EPISODES_PER_GROUP = 30

/** Rich detail: resume CTA, routes, grouped episodes and related titles. */
@OptIn(ExperimentalFoundationApi::class)
@Composable
fun DetailScreen(vm: AppViewModel, blocked: Boolean) {
    val ui = vm.detail ?: return
    val det = ui.load.valueOrNull
    val card = det?.card ?: ui.card
    val isTv = LocalIsTv.current
    val play = remember { FocusRequester() }
    Box(
        Modifier
            .fillMaxSize()
            .background(Color.Black)
            .focusProperties { onEnter = { if (blocked) cancelFocusChange() } }
            .focusGroup(),
    ) {
        Cover(LocalCoverUrl.current(card), Modifier.fillMaxWidth(0.62f).fillMaxHeight(0.75f).align(Alignment.TopEnd), alpha = 0.5f)
        Box(Modifier.fillMaxSize().background(Brush.horizontalGradient(0.3f to Color.Black, 0.75f to Color(0x80000000), 1f to Color.Transparent)))
        Box(Modifier.fillMaxSize().background(Brush.verticalGradient(0.45f to Color.Transparent, 0.8f to Color.Black)))
        CompositionLocalProvider(LocalBringIntoViewSpec provides PivotSpec(0.4f)) {
            LazyColumn(
                modifier = if (isTv) Modifier.fillMaxSize().padding(start = TvDims.overscanH + 24.dp, end = TvDims.overscanH)
                else Modifier.fillMaxSize().safeDrawingPadding().padding(horizontal = 16.dp),
                contentPadding = PaddingValues(top = if (isTv) TvDims.overscanV + 24.dp else 8.dp, bottom = if (isTv) 120.dp else 20.dp),
                verticalArrangement = Arrangement.spacedBy(18.dp),
            ) {
                if (!isTv) item("back") {
                    PillButton("返回", { vm.onKey(KeyInput(RemoteKey.BACK, KeyPhase.DOWN)) }, leading = "‹")
                }
                item("head") {
                    Column(Modifier.width(560.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                        Text(card.title, style = MaterialTheme.typography.displaySmall, color = TvColors.text, maxLines = 2, overflow = TextOverflow.Ellipsis)
                        val meta = listOfNotNull(
                            card.author.takeIf { (card.source == Mode.FANQIE || card.source == Mode.XIMALAYA) && it.isNotEmpty() },
                            card.score.takeIf { it.isNotEmpty() }?.let { "★ $it" },
                            det?.year?.takeIf { it.isNotEmpty() },
                            det?.area?.takeIf { it.isNotEmpty() },
                            card.badge.takeIf { it.isNotEmpty() },
                        ) + det?.tags.orEmpty().take(4)
                        if (meta.isNotEmpty()) Text(meta.joinToString("  ·  "), style = MaterialTheme.typography.bodyMedium, color = TvColors.textDim)
                        if (det != null && det.description.isNotEmpty()) {
                            Text(det.description, style = MaterialTheme.typography.bodyMedium, color = TvColors.text, maxLines = 4, overflow = TextOverflow.Ellipsis)
                        }
                        if (det != null && det.actors.isNotEmpty()) {
                            val roleLabel = if (card.source == Mode.XIMALAYA) "主播：" else "主演："
                            Text(roleLabel + det.actors.take(6).joinToString(" / "), style = MaterialTheme.typography.bodySmall, color = TvColors.textDim, maxLines = 1)
                        }
                    }
                }
                when (val load = ui.load) {
                    Load.Loading -> item("loading") { StatusMessage("加载详情…") }
                    is Load.Failed -> item("error") { ErrorPane(vm, load.error, autoFocus = true) { vm.openDetail(ui.card) } }
                    is Load.Ready -> detailBody(vm, ui, load.value, play, isTv)
                }
            }
        }
    }
    if (isTv) LaunchedEffect(det != null, blocked) {
        if (det != null && !blocked) {
            withFrameNanos { }
            runCatching { play.requestFocus() }
        }
    }
}

private fun androidx.compose.foundation.lazy.LazyListScope.detailBody(vm: AppViewModel, ui: DetailUi, det: Detail, play: FocusRequester, isTv: Boolean) {
    val route = det.routes.firstOrNull { it.id == ui.routeId } ?: det.routes.firstOrNull()
    val episodes = route?.episodes.orEmpty()
    val resumeEp = episodes.firstOrNull { it.index == det.resumeEpisodeIndex }
    val source = (det.card ?: ui.card).source
    // A book (MyFanqie) reads its chapters; it has been read when the core names a resume route.
    val book = source == Mode.FANQIE
    val audio = source == Mode.XIMALAYA
    val canResume = resumeEp != null && if (book) det.resumeRouteId.isNotEmpty() else det.resumePositionSec > 0
    item("actions") {
        val modifier = if (LocalIsTv.current) Modifier.focusRestorer() else Modifier.horizontalScroll(rememberScrollState())
        Row(horizontalArrangement = Arrangement.spacedBy(12.dp), modifier = modifier) {
            PillButton(
                when {
                    book && canResume -> "继续阅读 ${resumeEp.title}"
                    book -> "开始阅读"
                    canResume -> "继续播放 ${resumeEp.title.ifEmpty { "第${resumeEp.index + 1}集" }} ${formatTime(det.resumePositionSec.toLong())}"
                    audio && resumeEp != null && det.resumeEpisodeIndex > 0 -> "播放 ${resumeEp.title.ifEmpty { "第${resumeEp.index + 1}集" }}"
                    else -> "播放"
                },
                { vm.playFromDetail(resumeEp?.index ?: episodes.firstOrNull()?.index ?: 0, resume = canResume) },
                Modifier.focusRequester(play),
                selected = true,
                leading = "▶",
            )
            if (canResume) PillButton(if (book) "从第一章读" else "从头播放", { vm.playFromDetail(episodes.firstOrNull()?.index ?: 0, resume = false) })
            if (det.canCollect) {
                val label = when {
                    book -> if (det.collected) "已在书架" else "加入书架"
                    audio -> if (det.collected) "已订阅" else "订阅"
                    else -> if (det.collected) "已收藏" else "收藏"
                }
                PillButton(label, { vm.toggleDetailAction(InteractAction.COLLECT) }, selected = det.collected, leading = if (det.collected) "★" else "☆")
            }
            if (det.canFollow) {
                val followText = if (source == Mode.LIVE) {
                    if (det.followed) "已关注" else "关注主播"
                } else {
                    if (det.followed) "已追" else "追剧"
                }
                PillButton(followText, { vm.toggleDetailAction(InteractAction.FOLLOW) }, selected = det.followed)
            }
        }
    }
    if (det.routes.size > 1) {
        item("routes") {
            Column {
                SectionTitle(if (audio) "选集区间" else "线路")
                LazyRow(horizontalArrangement = Arrangement.spacedBy(10.dp), contentPadding = PaddingValues(4.dp), modifier = Modifier.focusRestorer()) {
                    itemsIndexed(det.routes, key = { i, r -> "${r.id}:$i" }) { _, r ->
                        PillButton("${r.name.ifEmpty { r.id }} (${r.episodes.size})", { vm.selectRoute(r.id) }, selected = r.id == route?.id)
                    }
                }
            }
        }
    }
    if (episodes.size > 1) {
        val groups = (episodes.size + EPISODES_PER_GROUP - 1) / EPISODES_PER_GROUP
        val safeGroup = ui.group.coerceIn(0, (groups - 1).coerceAtLeast(0))
        val shown = episodes.drop(safeGroup * EPISODES_PER_GROUP).take(EPISODES_PER_GROUP)
        item("episodes_head") {
            Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                SectionTitle(if (book) "目录 · 共 ${episodes.size} 章" else "选集 · 共 ${episodes.size} 集")
                if (groups > 1) {
                    val groupRowState = rememberLazyListState()
                    LaunchedEffect(safeGroup, groups) {
                        if (safeGroup in 0 until groups) groupRowState.scrollToItem(safeGroup)
                    }
                    LazyRow(
                        state = groupRowState,
                        horizontalArrangement = Arrangement.spacedBy(10.dp),
                        contentPadding = PaddingValues(4.dp),
                        modifier = Modifier.focusRestorer(),
                    ) {
                        items((0 until groups).toList()) { g ->
                            val from = g * EPISODES_PER_GROUP + 1
                            val to = minOf(episodes.size, (g + 1) * EPISODES_PER_GROUP)
                            PillButton("$from-$to", { vm.selectEpisodeGroup(g) }, selected = g == safeGroup)
                        }
                    }
                }
                if (isTv || !book) {
                    LazyRow(horizontalArrangement = Arrangement.spacedBy(10.dp), contentPadding = PaddingValues(4.dp), modifier = Modifier.focusRestorer()) {
                        itemsIndexed(shown, key = { i, e -> "${e.index}:$i" }) { _, ep ->
                            val here = canResume && ep.index == det.resumeEpisodeIndex
                            PillButton(
                                ep.title.ifEmpty { "第${ep.index + 1}集" },
                                { vm.playFromDetail(ep.index, resume = here) },
                                selected = here,
                            )
                        }
                    }
                }
            }
        }
        if (!isTv && book) {
            itemsIndexed(shown, key = { i, e -> "book_ch:${e.index}:$i" }) { _, ep ->
                val here = canResume && ep.index == det.resumeEpisodeIndex
                val accent = LocalAccent.current
                TvSurface(
                    onClick = { vm.playFromDetail(ep.index, resume = here) },
                    modifier = Modifier.fillMaxWidth(),
                    shape = RoundedCornerShape(10.dp),
                    container = if (here) accent.copy(alpha = 0.24f) else TvColors.surface.copy(alpha = 0.85f),
                    focusedContainer = if (here) accent.copy(alpha = 0.44f) else TvColors.focusFill,
                ) {
                    Row(
                        Modifier.fillMaxWidth().padding(horizontal = 14.dp, vertical = 12.dp),
                        horizontalArrangement = Arrangement.spacedBy(12.dp),
                        verticalAlignment = Alignment.CenterVertically,
                    ) {
                        Text(
                            "${ep.index + 1}",
                            style = MaterialTheme.typography.labelMedium,
                            color = if (here) accent else TvColors.textDim,
                            maxLines = 1,
                        )
                        Text(
                            ep.title.ifEmpty { "第${ep.index + 1}章" },
                            style = MaterialTheme.typography.bodyMedium,
                            fontWeight = if (here) FontWeight.SemiBold else FontWeight.Normal,
                            color = TvColors.text,
                            maxLines = 2,
                            overflow = TextOverflow.Ellipsis,
                            modifier = Modifier.weight(1f),
                        )
                        if (here) {
                            Text(
                                "正在读",
                                style = MaterialTheme.typography.labelSmall,
                                color = accent,
                                maxLines = 1,
                            )
                        }
                    }
                }
            }
        }
    }
    if (det.related.isNotEmpty()) {
        item("related") {
            Column {
                SectionTitle(if (source == Mode.HONGGUO) "相关作品" else "相关推荐")
                LazyRow(horizontalArrangement = Arrangement.spacedBy(16.dp), contentPadding = PaddingValues(vertical = 10.dp, horizontal = 6.dp), modifier = Modifier.focusRestorer()) {
                    itemsIndexed(det.related, key = { i, c -> "${c.source.id}:${c.id}:$i" }) { _, c ->
                        MediaCardView(c, if (c.aspect == Aspect.LANDSCAPE) Aspect.LANDSCAPE else Aspect.POSTER, onClick = { vm.openDetail(c) })
                    }
                }
            }
        }
    }
}
