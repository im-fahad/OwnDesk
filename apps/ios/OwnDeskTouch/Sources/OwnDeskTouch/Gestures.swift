import Foundation
import OwnDeskProtocol

/// Where a gesture's effects go: the Mac's pointer and buttons, or the picture of the Mac.
@MainActor
public protocol GestureOutput: AnyObject {
    func moveTo(x: Double, y: Double)
    func moveBy(dx: Double, dy: Double)
    func click(_ button: MouseButton)
    func buttonDown(_ button: MouseButton)
    func buttonUp(_ button: MouseButton)
    func scroll(dx: Double, dy: Double)
    func pan(dx: Double, dy: Double)
    /// Shows, moves or hides the mark under a finger that has taken hold of something.
    func holding(x: Double, y: Double, held: Bool)
}

/// Delayed actions, behind a protocol so tests decide when time passes.
@MainActor
public protocol GestureScheduler: AnyObject {
    func after(_ delayMs: Int64, _ action: @escaping () -> Void) -> Int
    func cancel(_ token: Int)
}

/// What a finger means.
///
/// The same contract as the Android app's Gestures.kt, which follows what the established remote
/// desktop apps settled on, because those gestures are already in people's hands: a tap clicks, two
/// fingers scroll, pinch magnifies, and a drag with the button held has to be entered deliberately.
/// No app treats a plain finger drag as a drag, because then nothing could be pointed at without
/// dragging it, and without any drag there is no way to select text or move a window.
///
/// There are two ways in, because people try both. Hold a finger still until the mark appears, then
/// move it: that is how anything is picked up on a phone. Or tap, then touch again and move, which is
/// how a laptop trackpad does it. Held still and lifted, the first is a right click.
///
/// Coordinates are in the view's own units, points on an iPhone, and times in milliseconds. Touches
/// arrive on the main thread, so that is where this lives.
@MainActor
public final class Gestures {
    /// Where the pointer goes when a finger moves.
    public enum Mode: String, Sendable, CaseIterable {
        /// The pointer follows the finger to where it touched. Quick, hard to be precise.
        case touch
        /// The finger nudges the pointer from where it was, like a laptop trackpad. Precise.
        case trackpad
    }

    public struct Timing: Sendable {
        public var longPressMs: Int64 = 500
        public var doubleTapMs: Int64 = 320
        public var dragHoldMs: Int64 = 220
        public var tapMs: Int64 = 450
        /// How long a drag's moves wait for its press.
        public var pressLeadMs: Int64 = 40
        /// How far a finger may wander and still be holding still. The same as the Android app.
        public var touchSlop: Double = 8
        public var doubleTapSlop: Double = 30
        public var moveSlop: Double = 0.5

        public init() {}
    }

    public var mode: Mode = .touch
    /// While the picture is magnified, two fingers move the picture instead of scrolling the Mac.
    public var magnified = false
    /// Set while a pinch is being recognised, so the same fingers do not also scroll or click.
    public var pinching = false

    /// The mouse button is down on the Mac, and stays down until the finger lifts.
    public private(set) var dragging = false

    private weak var output: GestureOutput?
    private let scheduler: GestureScheduler
    private let timing: Timing

    private var maxPointers = 0
    private var downTime: Int64 = 0
    private var downX = 0.0, downY = 0.0
    private var lastX = 0.0, lastY = 0.0
    private var lastFocusX = 0.0, lastFocusY = 0.0
    private var moved = false
    private var multiMoved = false
    /// A finger rested long enough to take hold. Moving it drags; lifting it is a right click.
    private var held = false
    private var secondTap = false
    /// The finger that was dragging has gone, so what is left of this touch means nothing.
    private var spent = false
    private var waiting = false
    private var waitingDx = 0.0, waitingDy = 0.0
    // Far enough in the past that the first tap can never count as the second of a pair.
    private var lastTapUp: Int64 = .min / 2
    private var lastTapX = 0.0, lastTapY = 0.0
    private var pending: Int?

    public init(output: GestureOutput, scheduler: GestureScheduler, timing: Timing = Timing()) {
        self.output = output
        self.scheduler = scheduler
        self.timing = timing
    }

    public func down(x: Double, y: Double, time: Int64) {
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

        if mode == .touch { output?.moveTo(x: x, y: y) }

        secondTap = time - lastTapUp <= timing.doubleTapMs
            && hypot(x - lastTapX, y - lastTapY) <= timing.doubleTapSlop
        if secondTap {
            // Tapped twice and still down: held a moment longer, or moved, this becomes a drag.
            // Lifted sooner it is simply a double click.
            pending = scheduler.after(timing.dragHoldMs) { [weak self] in self?.startDrag() }
        } else {
            pending = scheduler.after(timing.longPressMs) { [weak self] in self?.takeHold() }
        }
    }

    public func pointerDown(count: Int, focusX: Double, focusY: Double, time: Int64) {
        // A palm or a thumb landing mid-drag must not let go of the window.
        if dragging || spent { return }
        maxPointers = max(maxPointers, count)
        cancelPending()
        letGo()
        lastFocusX = focusX
        lastFocusY = focusY
        multiMoved = false
    }

    /// The first finger lifted while another stays down. What it was dragging is dropped there:
    /// carrying on with the other finger would throw the window across the screen to it.
    public func firstPointerUp(x: Double, y: Double) {
        guard dragging else { return }
        endDrag(x: x, y: y)
        spent = true
    }

    public func move(count: Int, x: Double, y: Double, focusX: Double, focusY: Double) {
        if spent { return }
        if count >= 2, !dragging {
            let dx = focusX - lastFocusX
            let dy = focusY - lastFocusY
            lastFocusX = focusX
            lastFocusY = focusY
            if abs(dx) > timing.moveSlop || abs(dy) > timing.moveSlop { multiMoved = true }
            if pinching { return }
            if magnified { output?.pan(dx: dx, dy: dy) } else if multiMoved { output?.scroll(dx: dx, dy: dy) }
            return
        }

        let dx = x - lastX
        let dy = y - lastY
        lastX = x; lastY = y
        if !moved, hypot(x - downX, y - downY) > timing.touchSlop {
            moved = true
            if !dragging {
                cancelPending()
                if held || secondTap { startDrag() }
            }
        }
        guard moved || dragging else { return }
        waiting = true
        waitingDx += dx
        waitingDy += dy
        guard dragging else {
            sendWaiting()
            return
        }
        if pending == nil { sendWaiting() }
        output?.holding(x: x, y: y, held: true)
    }

    public func up(x: Double, y: Double, time: Int64) {
        cancelPending()
        let heldFor = time - downTime
        if spent {
            // The drag ended when its own finger lifted.
        } else if dragging {
            endDrag(x: x, y: y)
        } else if maxPointers >= 3, !multiMoved, heldFor < timing.tapMs {
            // A tap with two or three fingers is a right or middle click, as long as those fingers
            // did not move: moving them was a scroll or a pinch.
            output?.click(.middle)
        } else if maxPointers == 2, !multiMoved, !pinching, heldFor < timing.tapMs {
            output?.click(.right)
        } else if maxPointers == 1, held {
            letGo()
            output?.click(.right)
        } else if maxPointers == 1, !moved, heldFor < timing.longPressMs {
            output?.click(.left)
            lastTapUp = time
            lastTapX = x
            lastTapY = y
        }
        spent = false
        maxPointers = 0
    }

    public func cancel() {
        cancelPending()
        letGo()
        if dragging { endDrag(x: lastX, y: lastY) }
        spent = false
        maxPointers = 0
    }

    private func takeHold() {
        pending = nil
        held = true
        // Said again before anything is pressed: the first one may have been lost on the way, and
        // pressing somewhere else would pick up the wrong window.
        if mode == .touch { output?.moveTo(x: downX, y: downY) }
        output?.holding(x: downX, y: downY, held: true)
    }

    private func letGo() {
        guard held else { return }
        held = false
        output?.holding(x: lastX, y: lastY, held: false)
    }

    /// Presses the button where the finger first landed, not where it has wandered to since.
    private func startDrag() {
        held = false
        dragging = true
        output?.buttonDown(.left)
        output?.holding(x: lastX, y: lastY, held: true)
        // The press and the moves travel on different channels, so a move can overtake the press and
        // grab whatever is further along. The moves wait a moment to let the press land first.
        pending = scheduler.after(timing.pressLeadMs) { [weak self] in
            self?.pending = nil
            self?.sendWaiting()
        }
    }

    private func endDrag(x: Double, y: Double) {
        cancelPending()
        sendWaiting()
        dragging = false
        output?.buttonUp(.left)
        output?.holding(x: x, y: y, held: false)
    }

    private func sendWaiting() {
        guard waiting else { return }
        switch mode {
        case .touch: output?.moveTo(x: lastX, y: lastY)
        case .trackpad: output?.moveBy(dx: waitingDx, dy: waitingDy)
        }
        dropWaiting()
    }

    private func dropWaiting() {
        waiting = false
        waitingDx = 0
        waitingDy = 0
    }

    private func cancelPending() {
        if let pending { scheduler.cancel(pending) }
        pending = nil
    }
}
