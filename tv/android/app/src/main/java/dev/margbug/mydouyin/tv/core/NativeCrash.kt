package dev.margbug.mydouyin.tv.core

import android.system.Os
import android.system.OsConstants
import java.io.File
import java.io.RandomAccessFile
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

/**
 * What a crash Go never reports leaves behind (#224): a signal before Go's runtime takes over, or
 * a seccomp kill. Android points an app's fd 2 at /dev/null and some TV boxes have no adb, so the
 * app keeps the core's stderr in a file and reads its own crash buffer from logcat.
 */
object NativeCrash {
    const val STDERR_LOG = "core-stderr.log"
    const val STDERR_PREV = "core-stderr.prev.log"
    private const val TAIL_BYTES = 16 * 1024
    private const val LOGCAT_TIMEOUT_MS = 3_000L
    private const val BACKTRACE_FRAMES = 6
    private const val JAVA_LINES = 4

    /** Points fd 2 at a fresh [STDERR_LOG], the last process's kept as [STDERR_PREV]. Never throws. */
    fun redirectStderr(dataDir: File) {
        runCatching {
            rotate(dataDir)
            val fd = Os.open(
                dataDir.resolve(STDERR_LOG).absolutePath,
                OsConstants.O_WRONLY or OsConstants.O_CREAT or OsConstants.O_TRUNC or OsConstants.O_APPEND,
                0x180, // 0600
            )
            try {
                Os.dup2(fd, OsConstants.STDERR_FILENO)
            } finally {
                Os.close(fd)
            }
        }
    }

    fun rotate(dataDir: File) {
        val log = dataDir.resolve(STDERR_LOG)
        if (log.length() > 0) log.renameTo(dataDir.resolve(STDERR_PREV))
    }

    /** The last [lines] non-blank lines of [file], reading at most its last 16 KB. */
    fun tail(file: File, lines: Int): List<String> = runCatching {
        RandomAccessFile(file, "r").use { f ->
            val start = maxOf(0L, f.length() - TAIL_BYTES)
            val bytes = ByteArray((f.length() - start).toInt())
            f.seek(start)
            f.readFully(bytes)
            val text = String(bytes, Charsets.UTF_8).lines()
            (if (start > 0) text.drop(1) else text).filter { it.isNotBlank() }.takeLast(lines).map(::redact)
        }
    }.getOrDefault(emptyList())

    /** This app's crash buffer, condensed by [crashLines]; empty when logcat fails or takes over 3 s. */
    suspend fun readCrashBuffer(): List<String> = withContext(Dispatchers.IO) {
        runCatching {
            val p = ProcessBuilder("logcat", "-d", "-b", "crash", "-t", "200").redirectErrorStream(true).start()
            coroutineScope {
                val killer = launch { delay(LOGCAT_TIMEOUT_MS); p.destroy() }
                try {
                    p.inputStream.bufferedReader().readLines()
                } finally {
                    killer.cancel()
                    p.destroy()
                }
            }
        }.map(::crashLines).getOrDefault(emptyList())
    }

    private val threadtime = Regex("""^\d\d-\d\d \S+\s+\d+\s+\d+\s+[VDIWEFA]\s+(\S+)\s*: ?(.*)$""")
    private val frame = Regex("""^#\d+ pc """)
    private val keyLine = Regex("""^(Fatal signal|signal \d+|Cause:|Abort message|ABI:|pid: )|SIGSYS|seccomp""")

    /**
     * The lines of the last crash in `logcat -b crash` output that name its cause: libc's fatal
     * signal, debuggerd's signal, cause (the syscall number of a seccomp kill) and first frames,
     * or the head of a Java crash. Each comes back as `tag: message`, private paths shortened.
     */
    fun crashLines(raw: List<String>): List<String> {
        val entries = raw.mapNotNull { threadtime.find(it) }.map { it.groupValues[1] to it.groupValues[2].trim() }
        val start = entries.indexOfLast { (_, msg) -> msg.startsWith("Fatal signal") || msg.startsWith("FATAL EXCEPTION") }
            .takeIf { it >= 0 } ?: entries.indexOfLast { (_, msg) -> msg.startsWith("*** ***") }.coerceAtLeast(0)
        var frames = 0
        var java = 0
        return entries.drop(start).filter { (tag, msg) ->
            when {
                tag == "AndroidRuntime" -> java++ < JAVA_LINES
                frame.containsMatchIn(msg) -> frames++ < BACKTRACE_FRAMES
                else -> keyLine.containsMatchIn(msg)
            }
        }.map { (tag, msg) -> redact("$tag: $msg") }
    }

    private val appPath = Regex("""/data/app/[^/\s]+/""")
    private val secret = Regex("""(?i)(token|cookie|sessionid|authorization)(\s*[=:]\s*)[^\s&;,)"']+""")

    private fun redact(line: String): String =
        secret.replace(appPath.replace(line, "/data/app/…/")) { "${it.groupValues[1]}${it.groupValues[2]}***" }
}
