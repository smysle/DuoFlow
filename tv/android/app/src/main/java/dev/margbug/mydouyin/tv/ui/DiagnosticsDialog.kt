package dev.margbug.mydouyin.tv.ui

import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.widget.Toast
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.focusable
import androidx.compose.foundation.gestures.animateScrollBy
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.input.key.KeyEventType
import androidx.compose.ui.input.key.key
import androidx.compose.ui.input.key.onPreviewKeyEvent
import androidx.compose.ui.input.key.type
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import androidx.tv.material3.MaterialTheme
import androidx.tv.material3.Text
import dev.margbug.mydouyin.tv.ui.theme.TvColors
import dev.margbug.mydouyin.tv.ui.theme.TvDims
import kotlinx.coroutines.launch

@Composable
internal fun DiagnosticsDialog(vm: AppViewModel) {
    if (!vm.diagnosticsOpen) return
    val context = LocalContext.current
    val isTv = LocalIsTv.current
    val diagnostics = vm.playback.diagnostics
    var revision by remember { mutableIntStateOf(0) }
    var report by remember(revision) { mutableStateOf(diagnostics.report(context)) }
    LaunchedEffect(revision) { report += diagnostics.nativeSummary(context) }

    Dialog(onDismissRequest = vm::closeDiagnostics, properties = DialogProperties(usePlatformDefaultWidth = false)) {
        val focus = remember { FocusRequester() }
        val scroll = rememberScrollState()
        val scope = rememberCoroutineScope()
        var focused by remember { mutableStateOf(false) }
        val shape = RoundedCornerShape(10.dp)
        Column(
            Modifier.fillMaxWidth(if (isTv) .78f else .94f).fillMaxHeight(.86f)
                .background(TvColors.surface, RoundedCornerShape(18.dp)).padding(if (isTv) 24.dp else 14.dp),
            verticalArrangement = Arrangement.spacedBy(12.dp),
        ) {
            Text("诊断信息", style = MaterialTheme.typography.titleLarge, color = TvColors.text)
            Text(
                report,
                color = TvColors.text,
                style = MaterialTheme.typography.bodyMedium,
                modifier = Modifier.fillMaxWidth().weight(1f)
                    .background(TvColors.ground, shape)
                    .border(TvDims.focusBorder, if (focused) TvColors.focusRing else Color.Transparent, shape)
                    .onFocusChanged { focused = it.isFocused }
                    .onPreviewKeyEvent { event ->
                        if (event.type != KeyEventType.KeyDown) return@onPreviewKeyEvent false
                        val step = scroll.viewportSize * .8f
                        val delta = when {
                            event.key == Key.DirectionDown && scroll.canScrollForward -> step
                            event.key == Key.DirectionUp && scroll.canScrollBackward -> -step
                            else -> return@onPreviewKeyEvent false
                        }
                        scope.launch { scroll.animateScrollBy(delta) }
                        true
                    }
                    .focusable().verticalScroll(scroll).padding(12.dp),
            )
            FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                PillButton("复制诊断信息", {
                    val copied = runCatching {
                        val clipboard = context.getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
                        clipboard.setPrimaryClip(ClipData.newPlainText("诊断信息", report))
                    }.isSuccess
                    Toast.makeText(context, if (copied) "已复制诊断信息" else "无法访问剪贴板", Toast.LENGTH_SHORT).show()
                }, Modifier.focusRequester(focus))
                PillButton("刷新", { revision++ })
                PillButton("关闭", vm::closeDiagnostics)
            }
        }
        if (isTv) LaunchedEffect(Unit) { focus.requestFocus() }
    }
}
