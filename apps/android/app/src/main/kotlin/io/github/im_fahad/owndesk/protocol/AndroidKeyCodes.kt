package io.github.im_fahad.owndesk.protocol

import android.view.KeyEvent

/** A key on a US keyboard, and whether Shift is part of typing the character that led to it. */
data class UsKey(val code: String, val shift: Boolean)

/**
 * Android key codes to the W3C names the wire format uses. The protocol package carries the full
 * table; this is the part a phone can actually produce, which is a hardware keyboard and the few
 * keys a soft keyboard sends as events rather than as text. Printable characters travel as `text`.
 */
object AndroidKeyCodes {
    private val map: Map<Int, String> = mapOf(
        KeyEvent.KEYCODE_ENTER to "Enter",
        KeyEvent.KEYCODE_NUMPAD_ENTER to "NumpadEnter",
        KeyEvent.KEYCODE_DEL to "Backspace",
        KeyEvent.KEYCODE_FORWARD_DEL to "Delete",
        KeyEvent.KEYCODE_TAB to "Tab",
        KeyEvent.KEYCODE_ESCAPE to "Escape",
        KeyEvent.KEYCODE_SPACE to "Space",
        KeyEvent.KEYCODE_DPAD_UP to "ArrowUp",
        KeyEvent.KEYCODE_DPAD_DOWN to "ArrowDown",
        KeyEvent.KEYCODE_DPAD_LEFT to "ArrowLeft",
        KeyEvent.KEYCODE_DPAD_RIGHT to "ArrowRight",
        KeyEvent.KEYCODE_MOVE_HOME to "Home",
        KeyEvent.KEYCODE_MOVE_END to "End",
        KeyEvent.KEYCODE_PAGE_UP to "PageUp",
        KeyEvent.KEYCODE_PAGE_DOWN to "PageDown",
    )

    fun code(keyCode: Int): String? = map[keyCode]

    /**
     * The key that types [character] on a US layout, the same table as the iPhone app's KeyCodes.swift.
     *
     * Only needed while a modifier from the key bar is held: typed on its own a character travels as
     * text, which is right on any layout, but Command-C has to be a key press, since a Command-held
     * "c" is not text. Shortcuts are named by their US key on a Mac too, so this is the one layout to
     * know.
     */
    fun keyFor(character: Char): UsKey? = when (character) {
        in 'a'..'z' -> UsKey("Key${character.uppercaseChar()}", false)
        in 'A'..'Z' -> UsKey("Key$character", true)
        in '0'..'9' -> UsKey("Digit$character", false)
        else -> punctuation[character]
    }

    private val punctuation: Map<Char, UsKey> = buildMap {
        fun keys(code: String, plain: Char, shifted: Char) {
            put(plain, UsKey(code, false))
            put(shifted, UsKey(code, true))
        }
        put(' ', UsKey("Space", false))
        put('\n', UsKey("Enter", false))
        put('\t', UsKey("Tab", false))
        keys("Minus", '-', '_')
        keys("Equal", '=', '+')
        keys("BracketLeft", '[', '{')
        keys("BracketRight", ']', '}')
        keys("Backslash", '\\', '|')
        keys("Semicolon", ';', ':')
        keys("Quote", '\'', '"')
        keys("Backquote", '`', '~')
        keys("Comma", ',', '<')
        keys("Period", '.', '>')
        keys("Slash", '/', '?')
        "!@#$%^&*()".forEachIndexed { i, c -> put(c, UsKey("Digit${(i + 1) % 10}", true)) }
    }

    fun modifiers(event: KeyEvent): List<String> = buildList {
        if (event.isShiftPressed) add("shift")
        if (event.isCtrlPressed) add("control")
        if (event.isAltPressed) add("alt")
        if (event.isMetaPressed) add("meta")
    }
}
