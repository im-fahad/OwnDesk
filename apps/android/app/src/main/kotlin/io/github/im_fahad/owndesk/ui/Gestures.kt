package io.github.im_fahad.owndesk.ui

import kotlin.math.abs
import kotlin.math.hypot

/**
 * What a finger means.
 *
 * The mapping follows what the established remote desktop apps settled on, because those gestures
 * are already in people's hands: a tap clicks, two fingers scroll, pinch magnifies, and a drag with
 * the button held has to be entered deliberately. No app treats a plain finger drag as a drag,
 * because then nothing could be pointed at without dragging it, and without any drag there is no way
 * to select text or move a window.
 *
 * There are two ways in, because people try both. Hold a finger still until the mark appears, then
 * move it: that is how anything is picked up on a phone. Or tap, then touch again and move, which is
 * how a laptop trackpad does it. Held still and lifted, the first is a right click.
 *
 * The logic is kept away from Android's event classes so it can be tested without a phone, which
 * matters here: multi-touch cannot be synthesised over the debugging bridge.
 */
class Gestures(
    private val out: Output,
    private val scheduler: Scheduler,
    /** Pixels in a density-independent pixel. A fingertip is the same size on every screen. */
    density: Float = 1f,
) {
    /** Where the pointer goes when a finger moves. */
    enum class Mode {
        /** The pointer follows the finger to where it touched. Quick, hard to be precise. */
        TOUCH,

        /** The finger nudges the pointer from where it was, like a laptop trackpad. Precise. */
        TRACKPAD,
    }

    interface Output {
        fun moveTo(x: Float, y: Float)
        fun moveBy(dx: Float, dy: Float)
        fun click(button: String)
        fun buttonDown(button: String)
        fun buttonUp(button: String)
        fun scroll(dx: Float, dy: Float)
        fun pan(dx: Float, dy: Float)
        /** Shows, moves or hides the mark under a finger that has taken hold of something. */
        fun holding(x: Float, y: Float, held: Boolean)
    }

    interface Scheduler {
        fun after(delayMs: Long, action: () -> Unit): Any
        fun cancel(token: Any)
    }

    var mode: Mode = Mode.TOUCH
    /** While the picture is magnified, two fingers move the picture instead of scrolling the Mac. */
    var magnified: Boolean = false
    /** Set while a pinch is being recognised, so the same fingers do not also scroll. */
    var pinching: Boolean = false

    /** The mouse button is down on the Mac, and stays down until the finger lifts. */
    var dragging: Boolean = false
        private set

    private val touchSlop = TOUCH_SLOP_DP * density
    private val doubleTapSlop = DOUBLE_TAP_SLOP_DP * density

    private var maxPointers = 0
    private var downTime = 0L
    private var downX = 0f
    private var downY = 0f
    private var lastX = 0f
    private var lastY = 0f
    private var lastFocusX = 0f
    private var lastFocusY = 0f
    private var moved = false
    private var multiMoved = false
    /** A finger rested long enough to take hold. Moving it drags; lifting it is a right click. */
    private var held = false
    private var secondTap = false
    /** The finger that was dragging has gone, so what is left of this touch means nothing. */
    private var spent = false
    private var waiting = false
    private var waitingDx = 0f
    private var waitingDy = 0f
    private var lastTapUp = 0L
    private var lastTapX = 0f
    private var lastTapY = 0f
    private var pending: Any? = null

    fun down(x: Float, y: Float, time: Long) {
        cancelPending()
        maxPointers = 1
        downTime = time
        downX = x; downY = y
        lastX = x; lastY = y
        moved = false
        multiMoved = false
        held = false
        dragging = false
        spent = false
        dropWaiting()

        if (mode == Mode.TOUCH) out.moveTo(x, y)

        secondTap = time - lastTapUp <= DOUBLE_TAP_MS &&
            hypot(x - lastTapX, y - lastTapY) <= doubleTapSlop
        pending = if (secondTap) {
            // Tapped twice and still down: held a moment longer, or moved, this becomes a drag.
            // Lifted sooner it is simply a double click.
            scheduler.after(DRAG_HOLD_MS) { startDrag() }
        } else {
            scheduler.after(LONG_PRESS_MS) { takeHold() }
        }
    }

    fun pointerDown(pointerCount: Int, focusX: Float, focusY: Float, time: Long) {
        // A palm or a thumb landing mid-drag must not let go of the window.
        if (dragging || spent) return
        maxPointers = maxOf(maxPointers, pointerCount)
        cancelPending()
        letGo()
        lastFocusX = focusX
        lastFocusY = focusY
        multiMoved = false
    }

    /**
     * The first finger lifted while another stays down. What it was dragging is dropped there:
     * carrying on with the other finger would throw the window across the screen to it.
     */
    fun firstPointerUp(x: Float, y: Float) {
        if (!dragging) return
        endDrag(x, y)
        spent = true
    }

    fun move(pointerCount: Int, x: Float, y: Float, focusX: Float, focusY: Float) {
        if (spent) return
        if (pointerCount >= 2 && !dragging) {
            val dx = focusX - lastFocusX
            val dy = focusY - lastFocusY
            lastFocusX = focusX
            lastFocusY = focusY
            if (abs(dx) > MOVE_SLOP || abs(dy) > MOVE_SLOP) multiMoved = true
            if (pinching) return
            if (magnified) out.pan(dx, dy) else if (multiMoved) out.scroll(dx, dy)
            return
        }

        val dx = x - lastX
        val dy = y - lastY
        lastX = x; lastY = y
        if (!moved && hypot(x - downX, y - downY) > touchSlop) {
            moved = true
            if (!dragging) {
                cancelPending()
                if (held || secondTap) startDrag()
            }
        }
        if (!moved && !dragging) return
        waiting = true
        waitingDx += dx
        waitingDy += dy
        if (!dragging) {
            sendWaiting()
            return
        }
        if (pending == null) sendWaiting()
        out.holding(x, y, true)
    }

    fun up(x: Float, y: Float, time: Long) {
        cancelPending()
        val heldFor = time - downTime
        when {
            spent -> Unit
            dragging -> endDrag(x, y)
            // A tap with two or three fingers is a right or middle click, as long as those fingers
            // did not move: moving them was a scroll or a pinch.
            maxPointers >= 3 && !multiMoved && heldFor < TAP_MS -> out.click("middle")
            maxPointers == 2 && !multiMoved && !pinching && heldFor < TAP_MS -> out.click("right")
            maxPointers == 1 && held -> {
                letGo()
                out.click("right")
            }
            maxPointers == 1 && !moved && heldFor < LONG_PRESS_MS -> {
                out.click("left")
                lastTapUp = time
                lastTapX = x
                lastTapY = y
            }
        }
        spent = false
        maxPointers = 0
    }

    fun cancel() {
        cancelPending()
        letGo()
        if (dragging) endDrag(lastX, lastY)
        spent = false
        maxPointers = 0
    }

    private fun takeHold() {
        pending = null
        held = true
        // Said again before anything is pressed: the first one may have been lost on the way, and
        // pressing somewhere else would pick up the wrong window.
        if (mode == Mode.TOUCH) out.moveTo(downX, downY)
        out.holding(downX, downY, true)
    }

    private fun letGo() {
        if (!held) return
        held = false
        out.holding(lastX, lastY, false)
    }

    /** Presses the button where the finger first landed, not where it has wandered to since. */
    private fun startDrag() {
        held = false
        dragging = true
        out.buttonDown("left")
        out.holding(lastX, lastY, true)
        // The press and the moves travel on different channels, so a move can overtake the press and
        // grab whatever is further along. The moves wait a moment to let the press land first.
        pending = scheduler.after(PRESS_LEAD_MS) {
            pending = null
            sendWaiting()
        }
    }

    private fun endDrag(x: Float, y: Float) {
        cancelPending()
        sendWaiting()
        dragging = false
        out.buttonUp("left")
        out.holding(x, y, false)
    }

    private fun sendWaiting() {
        if (!waiting) return
        when (mode) {
            Mode.TOUCH -> out.moveTo(lastX, lastY)
            Mode.TRACKPAD -> out.moveBy(waitingDx, waitingDy)
        }
        dropWaiting()
    }

    private fun dropWaiting() {
        waiting = false
        waitingDx = 0f
        waitingDy = 0f
    }

    private fun cancelPending() {
        pending?.let(scheduler::cancel)
        pending = null
    }

    companion object {
        const val LONG_PRESS_MS = 500L
        const val DOUBLE_TAP_MS = 320L
        const val DRAG_HOLD_MS = 220L
        const val TAP_MS = 450L
        /** How long a drag's moves wait for its press. */
        const val PRESS_LEAD_MS = 40L
        /** How far a finger may wander and still be holding still. The same as the iPhone app. */
        const val TOUCH_SLOP_DP = 8f
        const val DOUBLE_TAP_SLOP_DP = 30f
        const val MOVE_SLOP = 0.5f
    }
}
