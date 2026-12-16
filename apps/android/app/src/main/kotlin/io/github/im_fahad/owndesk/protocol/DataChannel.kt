package io.github.im_fahad.owndesk.protocol

import org.json.JSONArray
import org.json.JSONObject

/**
 * The data channel protocol (spec sections 12 and 13): three channels, and small JSON frames on
 * them. Which channel a message belongs on is not a detail. A key press on the lossy channel could
 * vanish and leave a key stuck down, and a pointer move on the reliable channel would queue behind
 * retransmits until the cursor lags the finger.
 */
object DataChannel {
    const val LOSSY = "input-lossy"
    const val RELIABLE = "input-reliable"
    const val CONTROL = "control"
    const val MAX_BYTES = 4096
    /** `clipboard` alone may be larger: 32768 code points, escaped, fit in this. */
    const val MAX_CLIPBOARD_BYTES = 163840
    const val CLIPBOARD_MAX_CODE_POINTS = 32768

    /** Pointer moves are coalesced to this, which is about one frame at 240 Hz. */
    const val MOVE_COALESCE_MS = 4L

    fun channelFor(type: String): String = when (type) {
        "mouse_move", "mouse_move_rel" -> LOSSY
        "hello", "display_info", "capture_state", "stream_settings", "ping", "pong", "bye",
        "clipboard", "clipboard_sync", "display_list", "select_display" -> CONTROL
        else -> RELIABLE
    }

    private fun frame(type: String, ts: Long): JSONObject =
        JSONObject().put("v", Envelope.PROTOCOL_VERSION).put("type", type).put("ts", ts)

    fun hello(appVersion: String, ts: Long): JSONObject =
        frame("hello", ts)
            .put("versions", JSONArray(listOf(Envelope.PROTOCOL_VERSION)))
            .put("app", "android-controller")
            .put("app_version", appVersion)

    /** Pointer position as a fraction of the display, so the phone never needs its pixel size. */
    fun mouseMove(displayId: String, x: Double, y: Double, ts: Long): JSONObject =
        frame("mouse_move", ts)
            .put("display_id", displayId)
            .put("x", x.coerceIn(0.0, 1.0))
            .put("y", y.coerceIn(0.0, 1.0))

    /** A nudge rather than a position, for trackpad style control where the pointer stays put. */
    fun mouseMoveRel(dx: Double, dy: Double, ts: Long): JSONObject =
        frame("mouse_move_rel", ts)
            .put("dx", dx.coerceIn(-4096.0, 4096.0))
            .put("dy", dy.coerceIn(-4096.0, 4096.0))

    fun mouseDown(button: String, ts: Long): JSONObject = frame("mouse_down", ts).put("button", button)

    fun mouseUp(button: String, ts: Long): JSONObject = frame("mouse_up", ts).put("button", button)

    fun scroll(dx: Double, dy: Double, ts: Long): JSONObject =
        frame("scroll", ts).put("dx", dx).put("dy", dy).put("precise", true)

    fun text(value: String, ts: Long): JSONObject = frame("text", ts).put("text", value)

    fun keyDown(code: String, modifiers: List<String>, ts: Long): JSONObject =
        frame("key_down", ts).put("code", code).put("modifiers", JSONArray(modifiers)).put("repeat", false)

    fun keyUp(code: String, modifiers: List<String>, ts: Long): JSONObject =
        frame("key_up", ts).put("code", code).put("modifiers", JSONArray(modifiers))

    fun streamSettings(maxHeight: Int?, maxFps: Int?, prefer: String?, ts: Long): JSONObject =
        frame("stream_settings", ts).apply {
            maxHeight?.let { put("max_height", it) }
            maxFps?.let { put("max_fps", it) }
            prefer?.let { put("prefer", it) }
        }

    fun ping(nonce: Long, ts: Long): JSONObject = frame("ping", ts).put("nonce", nonce)

    fun pong(nonce: Long, ts: Long): JSONObject = frame("pong", ts).put("nonce", nonce)

    fun bye(reason: String, ts: Long): JSONObject = frame("bye", ts).put("reason", reason)

    /** Clipboard text, sent only while clipboard sync is on. Never logged. */
    fun clipboard(text: String, ts: Long): JSONObject = frame("clipboard", ts).put("text", text)

    /** Whether the person has clipboard sync on. */
    fun clipboardSync(enabled: Boolean, ts: Long): JSONObject = frame("clipboard_sync", ts).put("enabled", enabled)

    /** Asks the Mac to show another of its displays, by an id from its own list. */
    fun selectDisplay(displayId: String, ts: Long): JSONObject = frame("select_display", ts).put("display_id", displayId)

    /**
     * What the Mac sends back on the control channel. Only the messages the phone acts on are
     * modelled; anything else decodes to null rather than an error, because a newer Mac is allowed
     * to send things this build has never heard of and dropping the session over that would be
     * worse than ignoring it.
     */
    sealed interface Incoming {
        /** The streamed display changed, mid-session. Pointer mapping depends on it. */
        data class Display(val info: DisplayInfo) : Incoming
        /** Every display the Mac can show, and the id of the one it is showing. */
        data class Displays(val displays: List<DisplayChoice>, val active: String) : Incoming
        /** Whether the Mac is really capturing, and why not if it isn't. */
        data class Capture(val state: String, val detail: String?) : Incoming
        /** The Mac ended the session over the data channel rather than signaling. */
        data class Bye(val reason: String) : Incoming
        /** The Mac's clipboard text. Never logged. */
        data class Clipboard(val text: String) : Incoming
        /** Whether the Mac shares its clipboard with this phone: a switch on the Mac. */
        data class ClipboardShared(val enabled: Boolean) : Incoming
    }

    /** One of the Mac's displays, as its list describes it. */
    data class DisplayChoice(val id: String, val name: String, val widthPx: Int, val heightPx: Int, val isMain: Boolean)

    const val MAX_DISPLAYS = 16

    val CAPTURE_STATES = setOf("active", "paused_locked", "paused_display_asleep", "paused_error")

    /**
     * Decodes one frame the Mac sent. Returns null for anything malformed, oversized, unknown, or
     * arriving on the wrong channel: the phone treats all of those the same way, by ignoring them.
     * Mirrors packages/protocol/src/datachannel.ts and the Swift DataChannelCodec.
     */
    fun parse(text: String, receivedOn: String): Incoming? {
        val size = text.toByteArray(Charsets.UTF_8).size
        if (size > MAX_CLIPBOARD_BYTES) return null
        val obj = runCatching { JSONObject(text) }.getOrNull() ?: return null
        val type = obj.optString("type").ifEmpty { return null }
        if (type != "clipboard" && size > MAX_BYTES) return null
        // A control message arriving on an input channel is a protocol error, not a surprise.
        if (channelFor(type) != receivedOn) return null
        return when (type) {
            "display_info" -> {
                val width = obj.optInt("width_px", 0)
                val height = obj.optInt("height_px", 0)
                val scale = obj.optDouble("scale", 0.0)
                val id = obj.optString("display_id").ifEmpty { return null }
                if (width !in 1..16384 || height !in 1..16384 || scale !in 0.5..4.0) return null
                Incoming.Display(DisplayInfo(id, width, height, scale))
            }
            "display_list" -> {
                val list = obj.optJSONArray("displays") ?: return null
                if (list.length() !in 1..MAX_DISPLAYS) return null
                val displays = (0 until list.length()).map { displayChoice(list.optJSONObject(it)) ?: return null }
                Incoming.Displays(displays, displayId(obj.opt("active")) ?: return null)
            }
            "capture_state" -> {
                val state = obj.optString("state")
                if (state !in CAPTURE_STATES) return null
                Incoming.Capture(state, obj.optString("detail").ifEmpty { null })
            }
            "bye" -> Incoming.Bye(obj.optString("reason").ifEmpty { "error" })
            "clipboard" -> {
                val value = obj.opt("text") as? String ?: return null
                val points = value.codePointCount(0, value.length)
                if (points !in 1..CLIPBOARD_MAX_CODE_POINTS) return null
                Incoming.Clipboard(value)
            }
            "clipboard_sync" -> Incoming.ClipboardShared(obj.opt("enabled") as? Boolean ?: return null)
            else -> null
        }
    }

    private fun displayId(value: Any?): String? = (value as? String)?.takeIf { it.codePointCount(0, it.length) in 1..64 }

    private fun displayChoice(obj: JSONObject?): DisplayChoice? {
        val id = displayId(obj?.opt("display_id")) ?: return null
        val name = (obj?.opt("name") as? String)?.takeIf { it.codePointCount(0, it.length) in 1..32 } ?: return null
        val width = obj.optInt("width_px", 0)
        val height = obj.optInt("height_px", 0)
        if (width !in 1..16384 || height !in 1..16384) return null
        return DisplayChoice(id, name, width, height, obj.opt("main") as? Boolean ?: return null)
    }
}
