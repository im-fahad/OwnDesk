package io.github.im_fahad.owndesk.protocol

import kotlinx.serialization.json.jsonObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

/** The same cases as the iPhone app's KeyCodesTests.swift, so a shortcut is the same from either. */
class AndroidKeyCodesTest {

    /** The keys the Mac has, from the table in the protocol package. It drops any other in silence. */
    private val macKeys: Set<String> = Vectors.json.parseToJsonElement(
        File(System.getProperty("owndesk.vectors")!!, "../keycodes/w3c-to-macos.json").readText(),
    ).jsonObject.getValue("codes").jsonObject.keys

    @Test
    fun `characters become the keys that type them`() {
        assertEquals(UsKey("KeyC", false), AndroidKeyCodes.keyFor('c'))
        assertEquals(UsKey("KeyC", true), AndroidKeyCodes.keyFor('C'))
        assertEquals(UsKey("Digit7", false), AndroidKeyCodes.keyFor('7'))
        assertEquals(UsKey("Digit1", true), AndroidKeyCodes.keyFor('!'))
        assertEquals(UsKey("Digit0", true), AndroidKeyCodes.keyFor(')'))
        assertEquals(UsKey("Slash", true), AndroidKeyCodes.keyFor('?'))
        assertEquals(UsKey("Space", false), AndroidKeyCodes.keyFor(' '))
        assertNull("a character with no US key is left to travel as text", AndroidKeyCodes.keyFor('é'))
        for (character in "abcXYZ019`-=[]\\;',./~!@#$%^&*()_+{}|:\"<>? \n\t") {
            val key = AndroidKeyCodes.keyFor(character)
            assertNotNull("no key for $character", key)
            assertTrue("$character maps to ${key!!.code}, which the Mac does not know", key.code in macKeys)
        }
    }

    @Test
    fun `every key on the bar is one the Mac accepts`() {
        for (key in SpecialKeys.keys) assertTrue("the Mac does not know ${key.code}", key.code in macKeys)
        assertEquals("a key is on the bar twice", SpecialKeys.keys.size, SpecialKeys.keys.map { it.code }.toSet().size)
    }

    @Test
    fun `held modifiers apply to one key, in the order the wire lists them`() {
        val held = HeldModifiers()
        held.toggle("meta")
        held.toggle("shift")
        assertTrue(held.isHeld("meta"))
        assertEquals(listOf("shift", "meta"), held.take())
        assertEquals("they outlived the key they were for", emptyList<String>(), held.take())

        held.toggle("control")
        held.toggle("control")
        assertEquals("tapped twice, it is let go", emptyList<String>(), held.take())
    }

    @Test
    fun `a character typed with a modifier held is a key press, and Shift comes with it`() {
        assertEquals(KeyPress("KeyC", listOf("meta")), KeyPress.forTyped("c", listOf("meta")))
        assertEquals(KeyPress("KeyZ", listOf("shift", "meta")), KeyPress.forTyped("Z", listOf("meta")))
        assertEquals(KeyPress("KeyZ", listOf("shift", "meta")), KeyPress.forTyped("Z", listOf("shift", "meta")))
        assertNull("with nothing held it is text", KeyPress.forTyped("c", emptyList()))
        assertNull("a word is text", KeyPress.forTyped("copy", listOf("meta")))
        assertNull("no such key", KeyPress.forTyped("é", listOf("meta")))
    }
}
