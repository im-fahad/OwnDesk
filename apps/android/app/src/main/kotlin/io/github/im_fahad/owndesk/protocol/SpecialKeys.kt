package io.github.im_fahad.owndesk.protocol

/** A key to press and let go, and the modifiers held with it, as the wire names them. */
data class KeyPress(val code: String, val modifiers: List<String>) {
    companion object {
        /**
         * What typing [text] means while [held] modifiers apply to it: a shortcut, if it is one
         * character and a US keyboard has a key for it. Null means it is ordinary text.
         */
        fun forTyped(text: String, held: List<String>): KeyPress? {
            if (held.isEmpty() || text.length != 1) return null
            val key = AndroidKeyCodes.keyFor(text[0]) ?: return null
            return KeyPress(key.code, if (key.shift && "shift" !in held) listOf("shift") + held else held)
        }
    }
}

/**
 * Modifiers tapped on the key bar. Each applies to the next key only, because a finger cannot hold
 * one while another finger types.
 */
class HeldModifiers {
    private val held = mutableSetOf<String>()

    fun toggle(modifier: String) {
        if (!held.remove(modifier)) held += modifier
    }

    fun isHeld(modifier: String): Boolean = modifier in held

    /** What applies to the key being pressed now, in the order the wire lists them. Forgets them. */
    fun take(): List<String> = SpecialKeys.modifiers.map { it.code }.filter(held::contains).also { held.clear() }

    fun clear() = held.clear()
}

/** What a phone keyboard lacks and a Mac needs, in the order the key bar shows it. */
object SpecialKeys {
    /** [label] is what the key says, [name] what a screen reader says, [code] what the wire says. */
    data class Key(val label: String, val name: String, val code: String)

    /** In the order the wire lists them. */
    val modifiers = listOf(
        Key("SHIFT", "Shift", "shift"),
        Key("CTRL", "Control", "control"),
        Key("OPT", "Option", "alt"),
        Key("CMD", "Command", "meta"),
    )

    val beforeModifiers = listOf(
        Key("ESC", "Escape", "Escape"),
        Key("TAB", "Tab", "Tab"),
    )

    val afterModifiers = listOf(
        Key("←", "Left", "ArrowLeft"),
        Key("↑", "Up", "ArrowUp"),
        Key("↓", "Down", "ArrowDown"),
        Key("→", "Right", "ArrowRight"),
        Key("HOME", "Home", "Home"),
        Key("END", "End", "End"),
        Key("PGUP", "Page up", "PageUp"),
        Key("PGDN", "Page down", "PageDown"),
        Key("DEL", "Forward delete", "Delete"),
    )

    val keys = beforeModifiers + afterModifiers
}
