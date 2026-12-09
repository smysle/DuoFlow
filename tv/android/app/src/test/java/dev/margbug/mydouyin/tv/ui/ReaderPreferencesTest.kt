package dev.margbug.mydouyin.tv.ui

import android.content.SharedPreferences
import org.junit.Assert.assertEquals
import org.junit.Test

/** Verifies #433 device-aware reader font bounds, column-width presets, and touch footer hint. */
class ReaderPreferencesTest {
    @Test
    fun touchFontDefaultsAndStepsPastTvFloor() {
        val prefs = InMemorySharedPreferences()

        assertEquals(18, loadReaderFontSp(prefs, isTv = false))
        assertEquals(16, saveReaderFontSp(prefs, currentSp = 18, delta = -2, isTv = false))
        assertEquals(14, saveReaderFontSp(prefs, currentSp = 16, delta = -2, isTv = false))
        assertEquals(14, saveReaderFontSp(prefs, currentSp = 14, delta = -2, isTv = false))
        assertEquals(14, loadReaderFontSp(prefs, isTv = false))

        // Phone upgrading from the old 20sp TV floor can step down further.
        prefs.edit().putInt(READER_PREF_FONT_SP, 20).apply()
        assertEquals(20, loadReaderFontSp(prefs, isTv = false))
        assertEquals(18, saveReaderFontSp(prefs, currentSp = 20, delta = -2, isTv = false))

        // Upper bound clamps at 36sp both when stepping and when loading an older TV-range value.
        assertEquals(36, saveReaderFontSp(prefs, currentSp = 35, delta = +2, isTv = false))
        prefs.edit().putInt(READER_PREF_FONT_SP, 44).apply()
        assertEquals(36, loadReaderFontSp(prefs, isTv = false))
    }

    @Test
    fun tvFontKeepsTenFootDefaultsAndBounds() {
        val prefs = InMemorySharedPreferences()

        assertEquals(28, loadReaderFontSp(prefs, isTv = true))
        assertEquals(20, saveReaderFontSp(prefs, currentSp = 21, delta = -2, isTv = true))
        assertEquals(20, saveReaderFontSp(prefs, currentSp = 20, delta = -2, isTv = true))
        assertEquals(44, saveReaderFontSp(prefs, currentSp = 43, delta = +2, isTv = true))
        assertEquals(44, loadReaderFontSp(prefs, isTv = true))

        // Out-of-range saved values clamp into TV bounds on load.
        prefs.edit().putInt(READER_PREF_FONT_SP, 14).apply()
        assertEquals(20, loadReaderFontSp(prefs, isTv = true))
    }

    @Test
    fun readerWidthPersistsAndFallsBackToMedium() {
        val prefs = InMemorySharedPreferences()

        assertEquals(ReaderWidth.MEDIUM, loadReaderWidth(prefs))

        assertEquals(ReaderWidth.WIDE, saveReaderWidth(prefs, ReaderWidth.WIDE))
        assertEquals("wide", prefs.getString(READER_PREF_WIDTH_PRESET, null))
        assertEquals(ReaderWidth.WIDE, loadReaderWidth(prefs))

        assertEquals(ReaderWidth.NARROW, saveReaderWidth(prefs, ReaderWidth.NARROW))
        assertEquals(ReaderWidth.NARROW, loadReaderWidth(prefs))

        prefs.edit().putString(READER_PREF_WIDTH_PRESET, "unknown").apply()
        assertEquals(ReaderWidth.MEDIUM, loadReaderWidth(prefs))
    }

    @Test
    fun readerWidthPaddingMatchesTouchAndTvBudgets() {
        // Touch phones/tablets: 16dp outer padding + 0/8/28dp list padding = 16/24/44dp per side.
        assertEquals(16, ReaderWidth.WIDE.outerHorizontalPaddingDp(isTv = false))
        assertEquals(0, ReaderWidth.WIDE.listHorizontalPaddingDp(isTv = false))
        assertEquals(16, ReaderWidth.WIDE.totalHorizontalPaddingDp(isTv = false))
        assertEquals(24, ReaderWidth.MEDIUM.totalHorizontalPaddingDp(isTv = false))
        assertEquals(44, ReaderWidth.NARROW.totalHorizontalPaddingDp(isTv = false))

        // 10-foot TVs: 48dp outer padding + 8/72/144dp list padding = 56/120/192dp per side.
        assertEquals(48, ReaderWidth.MEDIUM.outerHorizontalPaddingDp(isTv = true))
        assertEquals(72, ReaderWidth.MEDIUM.listHorizontalPaddingDp(isTv = true))
        assertEquals(56, ReaderWidth.WIDE.totalHorizontalPaddingDp(isTv = true))
        assertEquals(120, ReaderWidth.MEDIUM.totalHorizontalPaddingDp(isTv = true))
        assertEquals(192, ReaderWidth.NARROW.totalHorizontalPaddingDp(isTv = true))
    }

    @Test
    fun footerHintAdaptsToTouchAndTv() {
        assertEquals("点击左右翻页 · 点中间：排版 · 目录", readerFooterHint(isTv = false))
        assertEquals("← → 翻页 · 长按 OK 或菜单键：字号 · 目录", readerFooterHint(isTv = true))
    }
}

private class InMemorySharedPreferences : SharedPreferences {
    private val values = LinkedHashMap<String, Any?>()

    override fun getAll(): MutableMap<String, *> = LinkedHashMap(values)
    override fun getString(key: String?, defValue: String?): String? = values[key] as? String ?: defValue
    @Suppress("UNCHECKED_CAST")
    override fun getStringSet(key: String?, defValues: MutableSet<String>?): MutableSet<String>? =
        (values[key] as? Set<String>)?.toMutableSet() ?: defValues
    override fun getInt(key: String?, defValue: Int): Int = values[key] as? Int ?: defValue
    override fun getLong(key: String?, defValue: Long): Long = values[key] as? Long ?: defValue
    override fun getFloat(key: String?, defValue: Float): Float = values[key] as? Float ?: defValue
    override fun getBoolean(key: String?, defValue: Boolean): Boolean = values[key] as? Boolean ?: defValue
    override fun contains(key: String?): Boolean = values.containsKey(key)
    override fun registerOnSharedPreferenceChangeListener(listener: SharedPreferences.OnSharedPreferenceChangeListener?) = Unit
    override fun unregisterOnSharedPreferenceChangeListener(listener: SharedPreferences.OnSharedPreferenceChangeListener?) = Unit

    override fun edit(): SharedPreferences.Editor = object : SharedPreferences.Editor {
        private val pending = LinkedHashMap<String, Any?>()
        private val removed = LinkedHashSet<String>()
        private var clearAll = false

        override fun putString(key: String?, value: String?) = apply { if (key != null) pending[key] = value }
        override fun putStringSet(key: String?, values: MutableSet<String>?) = apply { if (key != null) pending[key] = values?.toSet() }
        override fun putInt(key: String?, value: Int) = apply { if (key != null) pending[key] = value }
        override fun putLong(key: String?, value: Long) = apply { if (key != null) pending[key] = value }
        override fun putFloat(key: String?, value: Float) = apply { if (key != null) pending[key] = value }
        override fun putBoolean(key: String?, value: Boolean) = apply { if (key != null) pending[key] = value }
        override fun remove(key: String?) = apply { if (key != null) removed += key }
        override fun clear() = apply { clearAll = true }

        override fun commit(): Boolean {
            if (clearAll) values.clear()
            removed.forEach(values::remove)
            values.putAll(pending)
            return true
        }

        override fun apply() {
            commit()
        }
    }
}
