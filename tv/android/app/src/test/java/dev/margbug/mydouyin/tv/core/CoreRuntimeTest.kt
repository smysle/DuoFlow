package dev.margbug.mydouyin.tv.core

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

class CoreRuntimeTest {
    @get:Rule val dir = TemporaryFolder()

    @Test fun aStartThatReturnedLeavesNoReport() {
        assertNull(CoreRuntime.previousCrash(dir.root, "Android 9", emptyList()))
    }

    @Test fun aStartTheProcessDidNotSurviveIsReportedWithGosFatalError() {
        dir.newFile("starting").writeText("start")
        dir.newFile("crash.log").writeText("fatal error: unexpected signal during runtime execution\n[signal SIGSYS: bad system call code=0x1 addr=0x0 pc=0x5c4a0]\n")
        dir.newFile(NativeCrash.STDERR_LOG).writeText("fatal error: unexpected signal during runtime execution\n")
        val report = CoreRuntime.previousCrash(dir.root, "Android 9（API 28）· arm", emptyList())!!
        assertTrue(report, "startCore" in report)
        assertTrue(report, "Android 9（API 28）· arm" in report)
        assertTrue(report, "SIGSYS: bad system call" in report)
        assertFalse("crash.log already has what stderr repeats: $report", "stderr" in report)
    }

    @Test fun aCrashWhileLoadingTheLibrarySaysSo() {
        dir.newFile("starting").writeText("load")
        val report = CoreRuntime.previousCrash(dir.root, "Android 9", emptyList())!!
        assertTrue(report, "libmydouyin_core.so" in report)
        assertTrue(report, "adb logcat" in report)
    }

    @Test fun withoutGosCrashLogTheReportShowsStderrAndTheSystemCrashBuffer() {
        dir.newFile("starting").writeText("start")
        dir.newFile(NativeCrash.STDERR_LOG).writeText("runtime: mmap(0x0, 67108864) returned ENOMEM\nfatal error: runtime: cannot reserve arena virtual address space\n")
        val native = listOf("libc: Fatal signal 31 (SIGSYS), code 1 (SYS_SECCOMP)", "DEBUG: Cause: seccomp prevented call to disallowed arm system call 403")

        val reading = CoreRuntime.previousCrash(dir.root, "Android 9", null)!!
        assertTrue(reading, "cannot reserve arena" in reading)
        assertTrue(reading, "正在读取系统崩溃记录" in reading)

        val read = CoreRuntime.previousCrash(dir.root, "Android 9", native)!!
        assertTrue(read, "system call 403" in read)
        assertFalse(read, "adb logcat" in read)
    }

    @Test fun stderrRotatesSoTheCrashedProcesssOutputSurvivesTheNextStart() {
        dir.newFile(NativeCrash.STDERR_LOG).writeText("crashed run\n")
        NativeCrash.rotate(dir.root)
        assertEquals("crashed run\n", dir.root.resolve(NativeCrash.STDERR_PREV).readText())
        assertFalse(dir.root.resolve(NativeCrash.STDERR_LOG).exists())

        // An empty log from a run with nothing on stderr does not overwrite the one before it.
        dir.newFile(NativeCrash.STDERR_LOG)
        NativeCrash.rotate(dir.root)
        assertEquals("crashed run\n", dir.root.resolve(NativeCrash.STDERR_PREV).readText())
    }

    @Test fun tailKeepsTheLastLinesOfALongLog() {
        val log = dir.newFile(NativeCrash.STDERR_LOG)
        log.writeText((1..5000).joinToString("\n") { "goroutine line $it" } + "\n\n")
        assertEquals(listOf("goroutine line 4999", "goroutine line 5000"), NativeCrash.tail(log, 2))
        assertEquals(emptyList<String>(), NativeCrash.tail(dir.root.resolve("missing.log"), 2))
    }
}
