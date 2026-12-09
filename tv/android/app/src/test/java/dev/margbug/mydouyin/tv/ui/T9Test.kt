package dev.margbug.mydouyin.tv.ui

import dev.margbug.mydouyin.tv.core.SuggestResponse
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class T9Test {
    @Test
    fun chineseTitlesMatchByPinyinInitials() {
        assertEquals("st", T9.initials("三体"))
        assertEquals("lldq", T9.initials("流浪地球"))
        assertTrue(T9.matches("ST", "三体"))
        assertTrue("substring, not only prefix", T9.matches("dq", "流浪地球"))
        assertFalse(T9.matches("ww", "三体"))
        assertTrue(T9.matches("st2", "三体 2"))
        assertTrue("plain text still matches", T9.matches("fri", "Friends"))
    }

    @Test
    fun aLetteredKeyOffersItsLettersAndDigit() {
        assertEquals(listOf("A", "B", "C", "2"), T9.options("2"))
        assertEquals(listOf("P", "Q", "R", "S", "7"), T9.options("7"))
        assertEquals(listOf("W", "X", "Y", "Z", "9"), T9.options("9"))
        assertEquals(emptyList<String>(), T9.options("0"))
    }
}

/** #305: on the remote's nine-key pad a key picks one character instead of typing all its letters. */
class SearchKeyboardTest {
    @Test
    fun aT9KeyOpensItsPickerAndTypesOnlyThePickedCharacter() {
        val opened = SearchUi().press("7")
        assertEquals("7", opened.picking)
        assertEquals("", opened.text)

        val typed = opened.pick("S").press("8").pick("T")
        assertEquals("ST", typed.text)
        assertNull(typed.picking)
        assertEquals("ST2", typed.press("2").pick("2").text)
    }

    @Test
    fun zeroAndOneTypeDirectlyAndCancelTypesNothing() {
        assertEquals("01", SearchUi().press("0").press("1").text)
        val cancelled = SearchUi(text = "S").press("4").cancelPick()
        assertEquals("S", cancelled.text)
        assertNull(cancelled.picking)
    }

    @Test
    fun backspaceClearAndLayoutSwitchKeepTheBoxConsistent() {
        val s = SearchUi(text = "ST", picking = "2")
        assertEquals("S", s.backspace().text)
        assertNull(s.backspace().picking)
        assertEquals("", s.withText("").text)

        val letters = s.toggleLayout()
        assertEquals(KeyboardLayout.LETTERS, letters.layout)
        assertEquals("switching layout keeps what was typed", "ST", letters.text)
        assertEquals("STB", letters.press("B").text)
        assertEquals("A-Z types digits directly", "STB2", letters.press("B").press("2").text)
    }

    @Test
    fun candidatesAreTheSuggestionsThenRecentAndHotWordsMatchingTheInitials() {
        val idle = SearchUi().withSuggest(SuggestResponse(hot = listOf("三体", "流浪地球", "狂飙"), recent = listOf("繁花")))
        assertEquals(listOf("繁花", "三体", "流浪地球", "狂飙"), idle.candidates())

        // The core answers a typed query without hot words: the last ones still match locally.
        val typed = idle.press("7").pick("S").withSuggest(SuggestResponse(suggestions = listOf("三体动画", "三体"), recent = listOf("繁花")))
        assertEquals(listOf("三体动画", "三体"), typed.candidates())
        assertEquals(listOf("三体", "流浪地球", "狂飙"), typed.suggest.hot)
    }
}
