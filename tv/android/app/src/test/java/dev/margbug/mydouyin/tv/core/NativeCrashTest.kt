package dev.margbug.mydouyin.tv.core

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class NativeCrashTest {
    /** `logcat -d -b crash` on Android 9 after two crashes: an old Java one, then a seccomp kill. */
    private val buffer = """
        --------- beginning of crash
        12-06 16:10:01.100  4000  4000 E AndroidRuntime: FATAL EXCEPTION: main
        12-06 16:10:01.100  4000  4000 E AndroidRuntime: Process: dev.margbug.mydouyin.tv, PID: 4000
        12-06 16:20:04.512  5123  5140 F libc    : Fatal signal 31 (SIGSYS), code 1 (SYS_SECCOMP) in tid 5140 (Thread-3), pid 5123 (margbug.mydouyin.tv)
        12-06 16:20:04.600  5160  5160 F DEBUG   : *** *** *** *** *** *** *** *** *** *** *** *** *** *** *** ***
        12-06 16:20:04.600  5160  5160 F DEBUG   : Build fingerprint: 'Fengmi/S5/S5:9/PPR1/1:user/release-keys'
        12-06 16:20:04.600  5160  5160 F DEBUG   : ABI: 'arm'
        12-06 16:20:04.600  5160  5160 F DEBUG   : pid: 5123, tid: 5140, name: Thread-3  >>> dev.margbug.mydouyin.tv <<<
        12-06 16:20:04.600  5160  5160 F DEBUG   : signal 31 (SIGSYS), code 1 (SYS_SECCOMP), fault addr --------
        12-06 16:20:04.600  5160  5160 F DEBUG   : Cause: seccomp prevented call to disallowed arm system call 403
        12-06 16:20:04.600  5160  5160 F DEBUG   :     r0 00000001  r1 bef7e6c8  r2 00000000  r3 00000000
        12-06 16:20:04.600  5160  5160 F DEBUG   : backtrace:
    """.trimIndent().lines() +
        (0..9).map { "12-06 16:20:04.600  5160  5160 F DEBUG   :     #0$it pc 0005c4a0  /data/app/dev.margbug.mydouyin.tv-Q8x_Zr2Kp==/lib/arm/libmydouyin_core.so (token=abc123)" }

    @Test fun theLastCrashIsCondensedToItsCause() {
        val lines = NativeCrash.crashLines(buffer)
        assertEquals("libc: Fatal signal 31 (SIGSYS), code 1 (SYS_SECCOMP) in tid 5140 (Thread-3), pid 5123 (margbug.mydouyin.tv)", lines.first())
        assertTrue(lines.toString(), "DEBUG: Cause: seccomp prevented call to disallowed arm system call 403" in lines)
        assertTrue(lines.toString(), "DEBUG: signal 31 (SIGSYS), code 1 (SYS_SECCOMP), fault addr --------" in lines)
        assertTrue("the older Java crash is left out: $lines", lines.none { "FATAL EXCEPTION" in it })
        assertTrue("registers and the fingerprint are left out: $lines", lines.none { "r0 " in it || "fingerprint" in it })
        assertEquals(6, lines.count { "pc 0005c4a0" in it })
    }

    @Test fun privatePathsAndTokensAreMasked() {
        val frame = NativeCrash.crashLines(buffer).first { "#00" in it }
        assertEquals("DEBUG: #00 pc 0005c4a0  /data/app/…/lib/arm/libmydouyin_core.so (token=***)", frame)
    }

    @Test fun aJavaCrashKeepsItsHead() {
        val lines = NativeCrash.crashLines(buffer.take(3))
        assertEquals(listOf("AndroidRuntime: FATAL EXCEPTION: main", "AndroidRuntime: Process: dev.margbug.mydouyin.tv, PID: 4000"), lines)
    }

    @Test fun anEmptyOrUnreadableBufferGivesNothing() {
        assertEquals(emptyList<String>(), NativeCrash.crashLines(emptyList()))
        assertEquals(emptyList<String>(), NativeCrash.crashLines(listOf("logcat: Unable to open log device '/dev/log/crash'")))
    }
}
