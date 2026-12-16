package io.github.im_fahad.owndesk.protocol

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

/**
 * Writes one of every frame the phone can send to a file, which `npm run android-frames` then
 * validates against the real JSON Schemas. A frame the Mac would refuse is refused in silence, so
 * being sure of their shape here is worth more than it looks.
 */
class DataChannelFrameTest {

    @Test
    fun `every frame the phone sends is written for schema validation`() {
        val ts = 1_757_203_200_000L
        val frames = listOf(
            DataChannel.hello("0.2.0-dev", ts),
            DataChannel.mouseMove("1", 0.25, 0.75, ts),
            DataChannel.mouseMoveRel(-12.5, 40.0, ts),
            DataChannel.mouseDown("left", ts),
            DataChannel.mouseUp("left", ts),
            DataChannel.mouseDown("right", ts),
            DataChannel.scroll(-12.0, 34.0, ts),
            DataChannel.text("hello", ts),
            DataChannel.keyDown("Enter", listOf("shift"), ts),
            DataChannel.keyUp("Enter", listOf("shift"), ts),
            DataChannel.streamSettings(720, 30, "quality", ts),
            DataChannel.ping(42, ts),
            DataChannel.bye("user", ts),
            DataChannel.clipboard("copied on the phone, ünïcödé 👋", ts),
            DataChannel.clipboard("x".repeat(30000), ts),
            DataChannel.clipboardSync(true, ts),
            DataChannel.selectDisplay("724043011", ts),
        )

        for (frame in frames) {
            val limit = if (frame.optString("type") == "clipboard") DataChannel.MAX_CLIPBOARD_BYTES else DataChannel.MAX_BYTES
            assertTrue("frame is too large: ${frame.optString("type")}", frame.toString().toByteArray().size <= limit)
        }
        assertEquals(DataChannel.CONTROL, DataChannel.channelFor("clipboard"))
        // Each type travels on one channel, and putting it on another is a protocol error.
        assertEquals(DataChannel.LOSSY, DataChannel.channelFor("mouse_move"))
        assertEquals(DataChannel.RELIABLE, DataChannel.channelFor("key_down"))
        assertEquals(DataChannel.CONTROL, DataChannel.channelFor("hello"))
        assertEquals(DataChannel.CONTROL, DataChannel.channelFor("select_display"))

        val out = File(System.getProperty("owndesk.frames.out") ?: "build/frames.json")
        out.parentFile?.mkdirs()
        out.writeText(frames.joinToString(",\n", "[\n", "\n]") { it.toString() })
    }
}
