package dev.margbug.mydouyin.tv.ui.phone

import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import dev.margbug.mydouyin.tv.core.CoreClient
import dev.margbug.mydouyin.tv.core.CoreException
import dev.margbug.mydouyin.tv.core.DownloadItem
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.launch

/** The three groups of the 离线下载 tab (iOS `CoreDownloadItem.Phase`). */
internal enum class DownloadPhase(val title: String) {
    ACTIVE("正在下载"),
    COMPLETED("已下载"),
    FAILED("失败与已取消"),
}

internal val DownloadItem.phase: DownloadPhase
    get() = when (status) {
        "completed" -> DownloadPhase.COMPLETED
        "failed", "canceled" -> DownloadPhase.FAILED
        else -> DownloadPhase.ACTIVE
    }

/** [item] replaces the job with its id in place, or goes first when it is new. */
internal fun List<DownloadItem>.upsert(item: DownloadItem): List<DownloadItem> {
    val i = indexOfFirst { it.jobId == item.jobId }
    return if (i < 0) listOf(item) + this else toMutableList().also { it[i] = item }
}

/**
 * The core's offline downloads (`/api/v1/downloads`), kept current by `download.updated` events
 * ([onUpdated]); the 离线下载 tab reads [items] and runs cancel, retry and delete through here.
 */
internal class DownloadsStore(
    private val scope: CoroutineScope,
    private val client: () -> CoreClient?,
    private val notify: (String) -> Unit,
) {
    var items by mutableStateOf<List<DownloadItem>>(emptyList())
        private set
    var loading by mutableStateOf(false)
        private set
    var error by mutableStateOf<String?>(null)
        private set

    fun refresh() {
        val c = client() ?: return
        if (loading) return
        loading = true
        scope.launch {
            runCatching { c.downloads() }
                .onSuccess { items = it; error = null }
                .onFailure { if (it is CancellationException) throw it; error = messageOf(it) }
            loading = false
        }
    }

    fun onUpdated(item: DownloadItem) {
        items = items.upsert(item)
    }

    fun cancel(item: DownloadItem) = run("已取消下载") { c -> onUpdated(c.cancelDownload(item.jobId)) }

    fun retry(item: DownloadItem) = run("已重新开始下载") { c -> onUpdated(c.retryDownload(item.jobId)) }

    fun delete(item: DownloadItem) = run("已删除") { c ->
        c.deleteDownload(item.jobId)
        items = items.filterNot { it.jobId == item.jobId }
    }

    private fun run(done: String, action: suspend (CoreClient) -> Unit) {
        val c = client() ?: return
        scope.launch {
            runCatching { action(c) }
                .onSuccess { notify(done) }
                .onFailure { if (it is CancellationException) throw it; notify("操作失败：${messageOf(it)}") }
        }
    }

    private fun messageOf(e: Throwable): String = (e as? CoreException)?.detail?.message ?: e.message.orEmpty()
}
