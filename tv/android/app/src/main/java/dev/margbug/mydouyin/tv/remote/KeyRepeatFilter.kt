package dev.margbug.mydouyin.tv.remote

/**
 * Drops the second of two key presses the remote delivers for one button press. The MiTV 4 remote
 * makes the system dispatch KEYCODE_MENU twice, a couple of milliseconds apart (#112); the second
 * pair reached the state machine and undid the first, so 菜单键 opened the action dock and closed it
 * again in the same press.
 *
 * A DOWN of the same key within [windowMs] of that key's last UP is one repeat of the same press, and
 * so is the UP that follows it. A held key keeps its DOWN (the UP arrives after the window) and its
 * auto-repeats, so seeking and 2× still work. A deliberate second press comes after the window.
 */
class KeyRepeatFilter(private val windowMs: Long) {
    private var lastUpCode = 0
    private var lastUpAt = 0L
    private var dropping = false

    /** Whether this DOWN opens a repeat of the press just released (and should not reach the state machine). */
    fun dropDown(code: Int, at: Long): Boolean {
        if (code != lastUpCode || at - lastUpAt !in 0 until windowMs) return false
        lastUpAt = 0
        dropping = true
        return true
    }

    /**
     * Records the release of [code] and says whether it is the tail of a dropped repeat, which must not
     * reach the state machine either. Every UP is recorded, including one the UI handled: a DOWN after
     * it is what may be a duplicate.
     */
    fun dropUp(code: Int, at: Long): Boolean {
        lastUpCode = code
        lastUpAt = at
        val wasDropping = dropping
        dropping = false
        return wasDropping
    }
}
