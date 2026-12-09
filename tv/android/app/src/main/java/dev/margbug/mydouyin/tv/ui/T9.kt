package dev.margbug.mydouyin.tv.ui

import java.nio.charset.Charset

/**
 * Remote-friendly search input: a T9 key offers its letters and digit to pick from (#305), and a
 * Chinese title is matched by the pinyin initials of its characters (三体 → "st").
 */
object T9 {
    val KEYS = linkedMapOf(
        "1" to "", "2" to "ABC", "3" to "DEF",
        "4" to "GHI", "5" to "JKL", "6" to "MNO",
        "7" to "PQRS", "8" to "TUV", "9" to "WXYZ",
        "0" to "",
    )

    /** What a key's picker offers, its letters then its digit (2 → A B C 2); empty for 0 and 1, typed directly. */
    fun options(key: String): List<String> {
        val letters = KEYS[key].orEmpty()
        return if (letters.isEmpty()) emptyList() else letters.map { it.toString() } + key
    }

    /** GB2312 level-1 characters are ordered by pinyin; these are where each initial starts. */
    private val BOUNDS = intArrayOf(
        45217, 45253, 45761, 46318, 46826, 47010, 47297, 47614, 48119, 49062, 49324, 49896,
        50371, 50614, 50622, 50906, 51387, 51446, 52218, 52698, 52980, 53689, 54481, 55290,
    )
    private const val INITIALS = "abcdefghjklmnopqrstwxyz"
    private val GB2312: Charset? = runCatching { Charset.forName("GB2312") }.getOrNull()

    /** Pinyin initial of a common Chinese character, the letter itself for Latin, else null. */
    fun initialOf(c: Char): Char? {
        if (c in 'a'..'z' || c in '0'..'9') return c
        if (c in 'A'..'Z') return c.lowercaseChar()
        if (c.code < 0x4E00 || c.code > 0x9FFF) return null
        val bytes = GB2312?.let { c.toString().toByteArray(it) } ?: return null
        if (bytes.size != 2) return null
        val code = (bytes[0].toInt() and 0xFF) * 256 + (bytes[1].toInt() and 0xFF)
        for (i in 0 until BOUNDS.size - 1) {
            if (code >= BOUNDS[i] && code < BOUNDS[i + 1]) return INITIALS[i]
        }
        return null
    }

    fun initials(text: String): String = text.mapNotNull(::initialOf).joinToString("")

    /** True when [query] (initials or plain text) appears in [text]'s pinyin initials or in [text] itself. */
    fun matches(query: String, text: String): Boolean {
        val q = query.trim().lowercase()
        return q.isEmpty() || initials(text).contains(q) || text.lowercase().contains(q)
    }
}
