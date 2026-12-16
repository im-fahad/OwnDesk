import XCTest

/// Pairs with a real Mac host and drives a session: taps, holds, drags, two-finger taps, a pinch,
/// turning the phone, trackpad mode, the keyboard, the key bar, switching displays and clipboard
/// sync. It needs a host, so it skips unless one is named: scripts/test-ios-simulator.sh starts a
/// headless one that prints every input it receives, runs this, and then checks the host saw each
/// gesture as the right mouse or key event.
final class SessionUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    func testPairConnectAndDrive() throws {
        let env = ProcessInfo.processInfo.environment
        guard let code = env["OWNDESK_PAIR_CODE"], !code.isEmpty else {
            throw XCTSkip("no host to pair with; run scripts/test-ios-simulator.sh")
        }

        let app = XCUIApplication()
        app.launchArguments = ["-OwnDeskReset", "YES", "-OwnDeskPairCode", code]
        app.launch()

        // The host approves by itself in the test; the Mac then appears in the list.
        let mac = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'mac-'")).firstMatch
        XCTAssertTrue(mac.waitForExistence(timeout: 60), "the Mac never appeared: pairing did not finish")
        snap("home")
        mac.tap()

        let surface = app.descendants(matching: .any)["session-surface"]
        XCTAssertTrue(surface.waitForExistence(timeout: 15))

        // Connected and streaming H.264, read from the peer connection by the info panel.
        app.buttons["session-info"].tap()
        let codec = app.staticTexts["info-codec"]
        XCTAssertTrue(codec.waitForExistence(timeout: 30), "no video arrived")
        XCTAssertEqual(codec.label, "H264")
        snap("session-info")
        app.buttons["session-info"].tap()
        snap("session-portrait")

        // Each gesture is followed by a pause, so the host's log shows them apart.
        let centre = surface.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        centre.tap()                                   // left click at the centre
        pause()
        surface.twoFingerTap()                         // right click
        pause()
        centre.press(forDuration: 1.0)                 // held still: right click
        pause()
        let corner = surface.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.55))
        centre.press(forDuration: 0.8, thenDragTo: corner)   // held, then moved: a drag
        pause()
        // Magnify here, nothing sent. Turned while magnified, the picture starts again at full size.
        let picture = app.descendants(matching: .any)["session-picture"]
        func assertFullSize(_ message: String, line: UInt = #line) {
            XCTAssertEqual(picture.frame.width, surface.frame.width, accuracy: 1, message, line: line)
            XCTAssertEqual(picture.frame.height, surface.frame.height, accuracy: 1, message, line: line)
        }
        surface.pinch(withScale: 2.5, velocity: 2)
        pause()
        XCTAssertGreaterThan(picture.frame.width, surface.frame.width * 1.5, "the pinch did not magnify")
        XCUIDevice.shared.orientation = .landscapeLeft
        pause()
        assertFullSize("turning the phone left the picture the wrong size")
        // Magnified and back by pinching. Here rather than in portrait, where a pinch from XCUITest
        // starts so wide that one finger lands on the sidebar, and the picture sees no pinch.
        surface.pinch(withScale: 2.5, velocity: 2)
        pause()
        XCTAssertGreaterThan(picture.frame.width, surface.frame.width * 1.5, "the pinch did not magnify")
        surface.pinch(withScale: 0.2, velocity: -2)
        pause()
        assertFullSize("pinching back did not undo it")
        XCUIDevice.shared.orientation = .portrait
        pause()
        assertFullSize("turning the phone back left the picture the wrong size")

        app.buttons["session-mode"].tap()              // trackpad
        XCTAssertEqual(app.buttons["session-mode"].value as? String, "trackpad")
        let from = surface.coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: 0.5))
        let to = surface.coordinate(withNormalizedOffset: CGVector(dx: 0.6, dy: 0.5))
        from.press(forDuration: 0.1, thenDragTo: to)   // relative moves to the right
        pause()
        app.buttons["session-mode"].tap()              // back to touch
        XCTAssertEqual(app.buttons["session-mode"].value as? String, "touch")

        app.buttons["session-keyboard"].tap()
        XCTAssertTrue(app.buttons["key-Escape"].waitForExistence(timeout: 5), "the key bar did not appear")
        app.typeText("hi")                             // text, never logged, only counted
        pause()
        snap("keyboard")
        app.buttons["key-Escape"].tap()                // Escape
        pause()
        app.buttons["key-meta"].tap()                  // ⌘ then c: Command-C
        app.typeText("c")
        pause()
        // The sidebar stays above the keyboard, so its own icon closes it.
        app.buttons["session-keyboard"].tap()
        XCTAssertTrue(app.buttons["key-Escape"].waitForNonExistence(timeout: 5), "the keyboard did not close")

        // Landscape: the sidebar moves to the bar beside the picture, and a tap still lands where
        // the finger is.
        XCUIDevice.shared.orientation = .landscapeLeft
        pause()
        surface.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        pause()
        snap("session-landscape")
        app.buttons["session-keyboard"].tap()
        XCTAssertTrue(app.buttons["key-hide"].waitForExistence(timeout: 5))
        pause()
        snap("keyboard-landscape")
        app.buttons["key-hide"].tap()                  // pinned at the end of the bar
        XCTAssertTrue(app.buttons["key-Escape"].waitForNonExistence(timeout: 5), "the keyboard did not close")
        XCUIDevice.shared.orientation = .portrait
        pause()

        // The host's other display, chosen from the sidebar, and a tap on it.
        let displays = app.buttons["session-display"]
        XCTAssertEqual(displays.value as? String, "Test Display 1")
        displays.tap()
        let second = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Test Display 2'")).firstMatch
        XCTAssertTrue(second.waitForExistence(timeout: 5), "the menu of displays did not open")
        snap("display-menu")
        second.tap()
        let switched = expectation(for: NSPredicate(format: "value == 'Test Display 2'"), evaluatedWith: displays)
        wait(for: [switched], timeout: 15)
        pause()
        centre.tap()
        pause()
        snap("second-display")

        // Clipboard sync. The script put a line on the Simulator's clipboard and has the host share
        // its own test clipboard with this iPhone. Switching sync on sends this iPhone's line to the
        // host, once iOS's paste question is answered, and brings the host's line here.
        app.buttons["session-clipboard"].tap()
        allowPaste()
        Thread.sleep(forTimeInterval: 3)
        snap("clipboard")
        app.buttons["session-clipboard"].tap()         // left off, as it was
        pause()

        app.buttons["session-end"].tap()
        app.alerts.buttons["End"].tap()
        XCTAssertTrue(app.staticTexts["MACS YOU CAN CONTROL"].waitForExistence(timeout: 10), "the session did not close")
    }

    /// iOS asks before an app reads what another app copied. Someone would tap Allow Paste; the
    /// question belongs to the system, so it is looked for there, and the app waits until it is
    /// answered.
    private func allowPaste() {
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let allow = springboard.buttons["Allow Paste"]
        if allow.waitForExistence(timeout: 10) { allow.tap() }
    }

    private func pause() {
        Thread.sleep(forTimeInterval: 0.8)
    }

    /// Saves a screenshot when a folder is named, so the screens can be looked at after a run:
    /// SCREENSHOTS=<folder> scripts/test-ios-simulator.sh
    private func snap(_ name: String) {
        guard let folder = ProcessInfo.processInfo.environment["OWNDESK_SCREENSHOTS"], !folder.isEmpty else { return }
        let url = URL(fileURLWithPath: folder).appendingPathComponent("\(name).png")
        try? XCUIScreen.main.screenshot().pngRepresentation.write(to: url)
    }
}
