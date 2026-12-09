package dev.margbug.mydouyin.tv.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.gestures.scrollBy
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
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.remember
import androidx.compose.runtime.snapshotFlow
import androidx.compose.runtime.withFrameNanos
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.em
import androidx.compose.ui.unit.sp
import androidx.tv.material3.MaterialTheme
import androidx.tv.material3.Text
import dev.margbug.mydouyin.tv.core.ReadChapter
import dev.margbug.mydouyin.tv.remote.RemoteState
import dev.margbug.mydouyin.tv.remote.UiIntent
import dev.margbug.mydouyin.tv.ui.theme.TvColors
import kotlinx.coroutines.flow.distinctUntilChanged

private val Paper = Color(0xFF15140F)
private val Ink = Color(0xFFD9D3C3)
private val InkDim = Color(0xFF8A8577)
private const val LINE_HEIGHT = 1.8f

internal fun readerFooterHint(isTv: Boolean): String =
    if (isTv) "← → 翻页 · 长按 OK 或菜单键：字号 · 目录" else "点击左右翻页 · 点中间：排版 · 目录"

/**
 * MyFanqie's reader: one chapter as a column of paragraphs that the remote pages through a screen
 * at a time (a line of the last page stays on top). Past a chapter's end the next one opens; before
 * its start, the previous one at its last page.
 */
@Composable
fun ReaderScreen(vm: AppViewModel, state: RemoteState.Reader) {
    val r = vm.reader ?: return
    Box(
        Modifier.fillMaxSize().background(Paper).pointerInput(Unit) {
            detectTapGestures { at ->
                when {
                    at.x < size.width / 3f -> vm.turnPage(-1)
                    at.x > size.width * 2f / 3f -> vm.turnPage(+1)
                    else -> vm.intent(UiIntent.OpenReaderMenu)
                }
            }
        },
    ) {
        when (val load = r.chapter) {
            Load.Loading -> Hint("正在打开 ${r.book.title}…")
            is Load.Failed -> Hint("没打开：${load.error.message}\n按 OK 重试，返回键退出")
            is Load.Ready -> ChapterPages(vm, r, load.value)
        }
        if (state.menu) ReaderMenu(vm, r.chapter.valueOrNull)
    }
}

@Composable
private fun Hint(text: String) {
    Box(
        Modifier.fillMaxSize().then(if (LocalIsTv.current) Modifier else Modifier.safeDrawingPadding()),
        contentAlignment = Alignment.Center,
    ) {
        Text(text, style = MaterialTheme.typography.bodyLarge, color = InkDim)
    }
}

@Composable
private fun ChapterPages(vm: AppViewModel, r: ReaderUi, ch: ReadChapter) {
    val list = rememberLazyListState()
    val fontSp = vm.readerFontSp
    val linePx = with(LocalDensity.current) { (fontSp * LINE_HEIGHT).sp.toPx() }
    val body = TextStyle(fontSize = fontSp.sp, lineHeight = LINE_HEIGHT.em, color = Ink)
    LaunchedEffect(r.gen) {
        // Item 0 is the chapter's title, so paragraph p is item p + 1.
        if (r.top == READER_AT_END) {
            list.scrollToItem(ch.paragraphs.size + 1)
        } else {
            list.scrollToItem(if (r.top <= 0) 0 else r.top + 1)
        }
        snapshotFlow { list.firstVisibleItemIndex }.distinctUntilChanged().collect { vm.onReaderAt((it - 1).coerceIn(0, ch.paragraphs.lastIndex.coerceAtLeast(0))) }
    }
    LaunchedEffect(r.gen, linePx) {
        vm.readerPages.collect { delta ->
            val page = list.layoutInfo.viewportSize.height - linePx
            when {
                delta > 0 && list.canScrollForward -> list.scrollBy(page)
                delta < 0 && list.canScrollBackward -> list.scrollBy(-page)
                else -> vm.turnChapter(delta)
            }
        }
    }
    val isTv = LocalIsTv.current
    val width = vm.readerWidth
    Column(
        Modifier.fillMaxSize()
            .then(if (isTv) Modifier else Modifier.safeDrawingPadding())
            .padding(
                horizontal = width.outerHorizontalPaddingDp(isTv).dp,
                vertical = if (isTv) 20.dp else 12.dp,
            ),
    ) {
        Text(
            listOf(r.book.title.ifEmpty { ch.bookTitle }, ch.title).filter { it.isNotEmpty() }.joinToString("  ·  "),
            style = MaterialTheme.typography.labelMedium, color = InkDim, maxLines = 1, overflow = TextOverflow.Ellipsis,
        )
        LazyColumn(
            state = list,
            modifier = Modifier.weight(1f).fillMaxWidth().padding(vertical = 10.dp),
            contentPadding = PaddingValues(horizontal = width.listHorizontalPaddingDp(isTv).dp),
        ) {
            item("title") {
                Column(Modifier.padding(top = 12.dp, bottom = 20.dp)) {
                    Text(ch.title, style = TextStyle(fontSize = (fontSp + 6).sp, lineHeight = 1.5.em, color = Ink))
                    if (ch.notice.isNotEmpty()) Text(ch.notice, style = MaterialTheme.typography.bodyMedium, color = Color(0xFFE0A050), modifier = Modifier.padding(top = 10.dp))
                }
            }
            items(ch.paragraphs) { p ->
                Text("\u3000\u3000" + p.trim(), style = body, modifier = Modifier.padding(bottom = (fontSp * 0.5f).dp))
            }
            item("end") {
                Text(
                    if (ch.nextId.isEmpty()) "全书完" else "本章完 · 再翻一页进入下一章",
                    style = MaterialTheme.typography.bodyMedium, color = InkDim,
                    modifier = Modifier.fillMaxWidth().padding(vertical = 40.dp),
                )
            }
        }
        Row(
            Modifier.fillMaxWidth(),
            horizontalArrangement = Arrangement.spacedBy(12.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Text(
                "第 ${ch.index + 1} / ${ch.total} 章",
                style = MaterialTheme.typography.labelMedium,
                color = InkDim,
                maxLines = 1,
            )
            Text(
                readerFooterHint(isTv),
                style = MaterialTheme.typography.labelMedium,
                color = InkDim,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
                textAlign = TextAlign.End,
                modifier = Modifier.weight(1f),
            )
        }
    }
}

/** 字号, 版心宽度, 上一章/下一章, 目录 and 退出; Back or MENU closes it. */
@Composable
private fun ReaderMenu(vm: AppViewModel, ch: ReadChapter?) {
    val isTv = LocalIsTv.current
    val first = remember { FocusRequester() }
    val close = { vm.intent(UiIntent.CloseReaderMenu) }
    if (isTv) {
        LaunchedEffect(Unit) {
            withFrameNanos { }
            runCatching { first.requestFocus() }
        }
    }
    Box(Modifier.fillMaxSize().background(Color(0x99000000)), contentAlignment = Alignment.CenterEnd) {
        val backdrop = Modifier.matchParentSize()
        if (isTv) Box(backdrop.tvPointerClick(onClick = close))
        else Box(backdrop.pointerInput(vm) { detectTapGestures { close() } })
        Column(
            Modifier.fillMaxHeight().width(300.dp).background(TvColors.surface)
                .pointerInput(Unit) { detectTapGestures {} }
                .then(if (isTv) Modifier else Modifier.safeDrawingPadding().verticalScroll(rememberScrollState()))
                .padding(24.dp),
            verticalArrangement = Arrangement.spacedBy(12.dp),
        ) {
            SectionTitle("阅读设置")
            Text("字号 ${vm.readerFontSp}", style = MaterialTheme.typography.bodyMedium, color = TvColors.textDim)
            Row(horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                PillButton("A−", { vm.setReaderFont(-2) }, if (isTv) Modifier.focusRequester(first) else Modifier)
                PillButton("A+", { vm.setReaderFont(+2) })
            }
            Text("版心宽度", style = MaterialTheme.typography.bodyMedium, color = TvColors.textDim)
            Row(horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                ReaderWidth.entries.forEach { preset ->
                    PillButton(
                        text = preset.label,
                        onClick = { vm.selectReaderWidth(preset) },
                        selected = vm.readerWidth == preset,
                    )
                }
            }
            if (ch != null) {
                Row(horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                    if (ch.prevId.isNotEmpty()) PillButton("上一章", { close(); vm.turnChapter(-1, atEnd = false) })
                    if (ch.nextId.isNotEmpty()) PillButton("下一章", { close(); vm.turnChapter(+1) })
                }
            }
            PillButton("目录", { vm.readerContents() })
            PillButton("退出阅读", { vm.intent(UiIntent.CloseReader) })
        }
    }
}
