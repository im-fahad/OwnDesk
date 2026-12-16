import OwnDeskProtocol
import OwnDeskTouch
import Testing

/// The gesture contract, written down. The same cases as the Android app's GesturesTest.kt, so a
/// finger means the same thing on either phone.
@MainActor @Suite struct GesturesTests {
    final class Recorder: GestureOutput {
        var actions: [String] = []
        func moveTo(x: Double, y: Double) { actions.append("moveTo(\(Int(x)),\(Int(y)))") }
        func moveBy(dx: Double, dy: Double) { actions.append("moveBy(\(Int(dx)),\(Int(dy)))") }
        func click(_ button: MouseButton) { actions.append("click(\(button.rawValue))") }
        func buttonDown(_ button: MouseButton) { actions.append("down(\(button.rawValue))") }
        func buttonUp(_ button: MouseButton) { actions.append("up(\(button.rawValue))") }
        func scroll(dx: Double, dy: Double) { actions.append("scroll(\(Int(dx)),\(Int(dy)))") }
        func pan(dx: Double, dy: Double) { actions.append("pan(\(Int(dx)),\(Int(dy)))") }
        var held = false
        var markX = 0.0
        func holding(x: Double, y: Double, held: Bool) {
            // Following the finger is one hold, not many.
            if held != self.held { actions.append("holding(\(held))") }
            self.held = held
            markX = x
        }
    }

    /// Timers that fire only when a test says so, so the tests do not wait for real time.
    final class FakeScheduler: GestureScheduler {
        private var next = 0
        private var pending: [(Int, () -> Void)] = []
        func after(_ delayMs: Int64, _ action: @escaping () -> Void) -> Int {
            next += 1
            pending.append((next, action))
            return next
        }
        func cancel(_ token: Int) { pending.removeAll { $0.0 == token } }
        func fireAll() {
            let due = pending
            pending.removeAll()
            due.forEach { $0.1() }
        }
    }

    let recorder = Recorder()
    let scheduler = FakeScheduler()
    let gestures: Gestures

    init() {
        gestures = Gestures(output: recorder, scheduler: scheduler)
    }

    var actions: [String] { recorder.actions }

    @Test func aTapIsALeftClickWhereTheFingerLanded() {
        gestures.down(x: 500, y: 400, time: 0)
        gestures.up(x: 500, y: 400, time: 100)
        #expect(actions == ["moveTo(500,400)", "click(left)"])
    }

    @Test func twoQuickTapsAreTwoClicksWhichTheMacReadsAsADoubleClick() {
        gestures.down(x: 500, y: 400, time: 0)
        gestures.up(x: 500, y: 400, time: 80)
        gestures.down(x: 502, y: 401, time: 200)
        gestures.up(x: 502, y: 401, time: 260)
        #expect(actions.filter { $0 == "click(left)" }.count == 2)
    }

    @Test func tappingTwiceAndHoldingStartsADragWhichIsHowTextIsSelected() {
        gestures.down(x: 500, y: 400, time: 0)
        gestures.up(x: 500, y: 400, time: 80)
        gestures.down(x: 500, y: 400, time: 200)
        scheduler.fireAll()                                              // held past the drag threshold
        gestures.move(count: 1, x: 700, y: 400, focusX: 700, focusY: 400) // dragged across
        gestures.up(x: 700, y: 400, time: 900)

        #expect(actions.contains("down(left)"), "no button was held: \(actions)")
        #expect(actions.contains("holding(true)"), "the hold was not shown")
        #expect(actions.contains("up(left)"), "the button was never released")
        #expect(actions.contains("moveTo(700,400)"), "the pointer did not follow the finger")
        #expect(actions.filter { $0 == "click(left)" }.count == 1, "the drag also clicked")
    }

    @Test func holdingOneFingerStillIsARightClick() {
        gestures.down(x: 500, y: 400, time: 0)
        scheduler.fireAll()
        #expect(!actions.contains { $0.hasPrefix("click(") }, "it clicked before the finger lifted: \(actions)")
        gestures.up(x: 500, y: 400, time: 700)
        #expect(actions == ["moveTo(500,400)", "moveTo(500,400)", "holding(true)", "holding(false)", "click(right)"])
    }

    @Test func holdingAndThenMovingDragsWhichIsHowAWindowIsMoved() {
        gestures.down(x: 500, y: 400, time: 0)
        scheduler.fireAll()                                              // held until the mark appears
        gestures.move(count: 1, x: 560, y: 400, focusX: 560, focusY: 400)
        scheduler.fireAll()                                              // the press has had time to land
        gestures.move(count: 1, x: 700, y: 450, focusX: 700, focusY: 450)
        #expect(recorder.markX == 700, "the mark did not follow the finger")
        gestures.up(x: 700, y: 450, time: 1200)
        #expect(actions == [
            "moveTo(500,400)", "moveTo(500,400)", "holding(true)",
            "down(left)", "moveTo(560,400)", "moveTo(700,450)", "up(left)", "holding(false)",
        ])
    }

    @Test func tappingAndThenDraggingAtOnceDragsTooWithoutWaitingForTheHold() throws {
        gestures.down(x: 500, y: 400, time: 0)
        gestures.up(x: 500, y: 400, time: 80)
        gestures.down(x: 500, y: 400, time: 200)
        gestures.move(count: 1, x: 530, y: 400, focusX: 530, focusY: 400)
        scheduler.fireAll()
        gestures.move(count: 1, x: 700, y: 400, focusX: 700, focusY: 400)
        gestures.up(x: 700, y: 400, time: 500)

        #expect(actions.filter { $0 == "down(left)" }.count == 1)
        #expect(actions.filter { $0 == "up(left)" }.count == 1)
        let press = try #require(actions.firstIndex(of: "down(left)"))
        let move = try #require(actions.firstIndex(of: "moveTo(530,400)"))
        #expect(press < move, "the press came after the pointer had left")
        #expect(actions.filter { $0.hasPrefix("click(") }.count == 1, "the drag also clicked")
    }

    @Test func aDragOverBeforeItsPressHasLandedStillEndsWhereTheFingerDid() {
        gestures.down(x: 500, y: 400, time: 0)
        scheduler.fireAll()
        gestures.move(count: 1, x: 560, y: 400, focusX: 560, focusY: 400)
        gestures.move(count: 1, x: 620, y: 400, focusX: 620, focusY: 400)
        #expect(!actions.contains("moveTo(560,400)"), "a move could overtake the press: \(actions)")
        gestures.up(x: 620, y: 400, time: 700)
        #expect(actions.suffix(4) == ["down(left)", "moveTo(620,400)", "up(left)", "holding(false)"])
    }

    @Test func inTrackpadModeADragLosesNoneOfTheFingersTravel() {
        gestures.mode = .trackpad
        gestures.down(x: 500, y: 400, time: 0)
        scheduler.fireAll()
        gestures.move(count: 1, x: 510, y: 400, focusX: 510, focusY: 400)
        gestures.move(count: 1, x: 530, y: 400, focusX: 530, focusY: 400)
        scheduler.fireAll()
        gestures.move(count: 1, x: 535, y: 400, focusX: 535, focusY: 400)
        gestures.up(x: 535, y: 400, time: 900)
        #expect(actions == ["holding(true)", "down(left)", "moveBy(30,0)", "moveBy(5,0)", "up(left)", "holding(false)"])
    }

    @Test func aSecondFingerLandingOnAHoldLetsGoOfItWithoutClicking() {
        gestures.down(x: 500, y: 400, time: 0)
        scheduler.fireAll()
        gestures.pointerDown(count: 2, focusX: 520, focusY: 400, time: 600)
        gestures.move(count: 2, x: 500, y: 360, focusX: 520, focusY: 360)
        gestures.up(x: 500, y: 360, time: 900)
        #expect(actions.last { $0.hasPrefix("holding(") } == "holding(false)")
        #expect(!actions.contains { $0.hasPrefix("click(") || $0.hasPrefix("down(") }, "the hold still clicked: \(actions)")
        #expect(actions.contains { $0.hasPrefix("scroll(") }, "nothing scrolled: \(actions)")
    }

    @Test func aSecondFingerLandingDuringADragDoesNotDropTheWindow() {
        gestures.down(x: 500, y: 400, time: 0)
        scheduler.fireAll()
        gestures.move(count: 1, x: 560, y: 400, focusX: 560, focusY: 400)
        scheduler.fireAll()
        gestures.pointerDown(count: 2, focusX: 700, focusY: 500, time: 700)
        gestures.move(count: 2, x: 600, y: 400, focusX: 680, focusY: 480)
        #expect(!actions.contains { $0.hasPrefix("scroll(") || $0.hasPrefix("up(") }, "the second finger took over: \(actions)")
        #expect(actions.contains("moveTo(600,400)"), "the drag stopped following the first finger")

        gestures.firstPointerUp(x: 600, y: 400)
        gestures.move(count: 1, x: 800, y: 600, focusX: 800, focusY: 600)
        gestures.up(x: 800, y: 600, time: 1000)
        #expect(actions.filter { $0 == "up(left)" }.count == 1)
        #expect(!actions.contains("moveTo(800,600)"), "the window jumped to the other finger: \(actions)")
    }

    @Test func tappingWithTwoFingersIsARightClick() {
        gestures.down(x: 500, y: 400, time: 0)
        gestures.pointerDown(count: 2, focusX: 520, focusY: 400, time: 20)
        gestures.up(x: 520, y: 400, time: 120)
        #expect(actions.contains("click(right)"), "expected a right click, got \(actions)")
        #expect(!actions.contains("click(left)"), "a left click slipped through")
    }

    @Test func tappingWithThreeFingersIsAMiddleClick() {
        gestures.down(x: 500, y: 400, time: 0)
        gestures.pointerDown(count: 2, focusX: 520, focusY: 400, time: 10)
        gestures.pointerDown(count: 3, focusX: 540, focusY: 400, time: 20)
        gestures.up(x: 540, y: 400, time: 120)
        #expect(actions.contains("click(middle)"), "expected a middle click, got \(actions)")
    }

    @Test func draggingTwoFingersScrollsAndIsNotAClick() {
        gestures.down(x: 500, y: 400, time: 0)
        gestures.pointerDown(count: 2, focusX: 520, focusY: 400, time: 20)
        gestures.move(count: 2, x: 520, y: 380, focusX: 520, focusY: 380)
        gestures.move(count: 2, x: 520, y: 340, focusX: 520, focusY: 340)
        gestures.up(x: 520, y: 340, time: 300)
        #expect(actions.contains { $0.hasPrefix("scroll(") }, "nothing scrolled: \(actions)")
        #expect(!actions.contains { $0.hasPrefix("click(") }, "a moved gesture also clicked")
    }

    @Test func twoFingersPanThePictureInsteadOfScrollingWhileItIsMagnified() {
        gestures.magnified = true
        gestures.down(x: 500, y: 400, time: 0)
        gestures.pointerDown(count: 2, focusX: 520, focusY: 400, time: 20)
        gestures.move(count: 2, x: 520, y: 360, focusX: 520, focusY: 360)
        gestures.up(x: 520, y: 360, time: 300)
        #expect(actions.contains { $0.hasPrefix("pan(") }, "nothing panned: \(actions)")
        #expect(!actions.contains { $0.hasPrefix("scroll(") }, "it scrolled the Mac as well")
    }

    @Test func aPinchNeitherScrollsNorClicks() {
        gestures.down(x: 500, y: 400, time: 0)
        gestures.pointerDown(count: 2, focusX: 520, focusY: 400, time: 20)
        gestures.pinching = true
        gestures.move(count: 2, x: 560, y: 400, focusX: 540, focusY: 400)
        gestures.up(x: 540, y: 400, time: 300)
        #expect(!actions.contains { $0.hasPrefix("scroll(") || $0.hasPrefix("click(") }, "a pinch produced \(actions)")
    }

    /// iPhone-specific: a quick pinch whose fingers move apart evenly leaves their midpoint still, so
    /// without the pinching flag surviving to the lift it would read as a two-finger tap.
    @Test func aQuickEvenPinchIsNotARightClick() {
        gestures.down(x: 500, y: 400, time: 0)
        gestures.pointerDown(count: 2, focusX: 520, focusY: 400, time: 20)
        gestures.pinching = true
        gestures.move(count: 2, x: 480, y: 400, focusX: 520, focusY: 400)
        gestures.up(x: 480, y: 400, time: 200)
        #expect(!actions.contains("click(right)"), "a pinch clicked: \(actions)")
    }

    @Test func inTrackpadModeTheFingerNudgesThePointerInsteadOfPlacingIt() {
        gestures.mode = .trackpad
        gestures.down(x: 500, y: 400, time: 0)
        gestures.move(count: 1, x: 540, y: 430, focusX: 540, focusY: 430)
        gestures.up(x: 540, y: 430, time: 200)
        #expect(!actions.contains { $0.hasPrefix("moveTo(") }, "the pointer was placed: \(actions)")
        #expect(actions.contains { $0.hasPrefix("moveBy(") }, "the pointer did not move: \(actions)")
    }

    @Test func movingAfterTouchingDownCancelsTheRightClick() {
        gestures.down(x: 500, y: 400, time: 0)
        gestures.move(count: 1, x: 600, y: 400, focusX: 600, focusY: 400)
        scheduler.fireAll()
        gestures.up(x: 600, y: 400, time: 800)
        #expect(!actions.contains("click(right)"), "holding still was assumed: \(actions)")
    }

    @Test func aCancelledGestureReleasesAHeldButton() {
        gestures.down(x: 500, y: 400, time: 0)
        gestures.up(x: 500, y: 400, time: 80)
        gestures.down(x: 500, y: 400, time: 200)
        scheduler.fireAll()
        gestures.cancel()
        #expect(actions.contains("up(left)"), "the button was left down")
        #expect(actions.contains("holding(false)"), "the hold mark was left showing")
    }

    @Test func aCancelledHoldHidesItsMarkAndClicksNothing() {
        gestures.down(x: 500, y: 400, time: 0)
        scheduler.fireAll()
        gestures.cancel()
        #expect(actions.last == "holding(false)")
        #expect(!actions.contains { $0.hasPrefix("click(") || $0.hasPrefix("up(") })
    }

    @Test func theFirstTapEverIsNotTakenForTheSecondOfAPair() {
        // At time zero, at the origin, where an uninitialised "last tap" would sit.
        gestures.down(x: 0, y: 0, time: 0)
        scheduler.fireAll()
        gestures.up(x: 0, y: 0, time: 700)
        #expect(actions.contains("click(right)"), "a hold at the start began a drag: \(actions)")
        #expect(!actions.contains("down(left)"))
    }
}
