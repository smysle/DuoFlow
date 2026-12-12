package dev.margbug.mydouyin.tv.ui

import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawingPadding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyRow
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.graphics.ColorFilter
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.tv.material3.MaterialTheme
import androidx.tv.material3.Text
import dev.margbug.mydouyin.tv.remote.UiIntent
import dev.margbug.mydouyin.tv.ui.theme.TvColors
import dev.margbug.mydouyin.tv.ui.theme.TvIcons

internal val CompactTouchWidth = 600.dp
internal val LocalCompactTouch = staticCompositionLocalOf { false }

@Composable
internal fun CompactTouchChrome(
    vm: AppViewModel,
    railFocus: FocusRequester,
    contentFocus: FocusRequester,
    content: @Composable () -> Unit,
) {
    var drawerOpen by remember { mutableStateOf(false) }
    val focus = LocalFocusManager.current
    Column(
        Modifier.fillMaxSize().safeDrawingPadding().padding(horizontal = 12.dp)
            .then(if (drawerOpen) Modifier.clearAndSetSemantics {} else Modifier),
    ) {
        CompactTouchTopBar(vm) {
            focus.clearFocus()
            drawerOpen = true
        }
        CompositionLocalProvider(LocalCompactTouch provides true, content = content)
    }
    if (drawerOpen) RailDrawer(vm, railFocus, contentFocus) { drawerOpen = false }
}

@Composable
private fun RailDrawer(vm: AppViewModel, railFocus: FocusRequester, contentFocus: FocusRequester, dismiss: () -> Unit) {
    OverlayFrame(TvColors.scrim, dismiss, alignment = Alignment.CenterStart, touchPadding = 0.dp) {
        CompositionLocalProvider(LocalRailDrawerDismiss provides dismiss) {
            Rail(vm, railFocus, contentFocus, Modifier.background(TvColors.ground))
        }
    }
}

@Composable
private fun CompactTouchTopBar(vm: AppViewModel, openDrawer: () -> Unit) {
    val info = vm.modeInfo()
    val page = vm.page
    Row(Modifier.fillMaxWidth().height(56.dp), verticalAlignment = Alignment.CenterVertically) {
        TopBarAction("展开导航", openDrawer) {
            Image(TvIcons.Menu, null, Modifier.size(24.dp), colorFilter = ColorFilter.tint(TvColors.text))
        }
        Box(Modifier.weight(1f)) {
            PillButton(info.label, { vm.intent(UiIntent.OpenModePicker) }, selected = true)
        }
        if (page == Page.FEED) {
            TopBarAction("刷新", vm::refreshCurrentBrowseList) { Text("↻", fontSize = 26.sp, color = TvColors.text) }
            TopBarAction("搜索", {
                if (modeSupportsSearch(vm.mode, info)) vm.openModeSearch() else vm.openGlobalSearch()
            }) {
                Image(TvIcons.Search, null, Modifier.size(24.dp), colorFilter = ColorFilter.tint(TvColors.text))
            }
        } else {
            val title = when (page) {
                Page.SEARCH -> "搜索"
                Page.HISTORY -> "继续观看"
                Page.SETTINGS -> "设置"
                Page.COMPANION -> "桌面伴侣"
                Page.FEED -> "浏览"
            }
            Text(title, style = MaterialTheme.typography.titleSmall, color = TvColors.text, maxLines = 1, overflow = TextOverflow.Ellipsis)
            TopBarAction("返回浏览", { if (!vm.exitModeSearch()) vm.showPage(Page.FEED) }) { Text("←", fontSize = 24.sp, color = TvColors.text) }
        }
    }
    val channels = vm.channels.valueOrNull.orEmpty()
    if (page == Page.FEED && channels.size > 1) {
        val list = rememberLazyListState()
        LaunchedEffect(vm.mode, vm.channelId, channels) {
            val index = channels.indexOfFirst { it.id == vm.channelId }
            val layout = list.layoutInfo
            val item = layout.visibleItemsInfo.firstOrNull { it.index == index }
            if (index >= 0 && (item == null || item.offset < 0 || item.offset + item.size > layout.viewportEndOffset)) {
                list.scrollToItem(index)
            }
        }
        LazyRow(state = list, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            itemsIndexed(channels, key = { i, tab -> "${tab.id}:$i" }) { _, tab ->
                val active = vm.channelId == tab.id
                PillButton(tab.title, { vm.selectChannel(tab) }, Modifier.semantics { selected = active }, selected = active)
            }
        }
    }
}

@Composable
private fun TopBarAction(label: String, onClick: () -> Unit, icon: @Composable () -> Unit) {
    Box(
        Modifier.size(48.dp).clip(CircleShape).semantics { contentDescription = label }
            .clickable(role = Role.Button, onClick = onClick),
        contentAlignment = Alignment.Center,
    ) { icon() }
}
