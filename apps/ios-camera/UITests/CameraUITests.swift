import XCTest

/// First run, pairing and a recording controlled by the reference Studio in tools/ios_e2e.py.
/// The Simulator has no camera: frames are synthetic, but recorder, storage, network and interface are the shipped code.
final class CameraUITests: XCTestCase {
    private let app = XCUIApplication()

    private func shot(_ name: String) {
        Thread.sleep(forTimeInterval: 0.8)
        let a = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        a.name = name
        a.lifetime = .keepAlways
        add(a)
    }
    private func allow(_ id: String) {
        guard app.buttons[id].waitForExistence(timeout: 5) else { return }
        app.buttons[id].tap()
        let alert = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.firstMatch
        if alert.waitForExistence(timeout: 5) { alert.buttons.matching(NSPredicate(format: "label IN {'Allow', 'OK'}")).firstMatch.tap() }
    }
    private func tap(_ e: XCUIElement, _ seconds: Double = 20) { XCTAssert(e.waitForExistence(timeout: seconds), "Missing: \(e)"); e.tap() }
    private func state(_ s: String, _ seconds: Double = 30) {
        let e = app.staticTexts.matching(NSPredicate(format: "identifier == 'State' AND label == %@", s)).firstMatch
        XCTAssert(e.waitForExistence(timeout: seconds), "State is not \(s)")
    }

    func testFirstRunPairAndRecord() throws {
        continueAfterFailure = false
        let link = try XCTUnwrap(ProcessInfo.processInfo.environment["DENCAM_LINK"])
        app.launchArguments = ["-segment", "4"]
        app.launch()
        XCTAssert(app.staticTexts["Set up this camera"].waitForExistence(timeout: 60))
        allow("AllowCamera")
        allow("AllowMicrophone")
        allow("AllowNetwork")
        shot("1-welcome")
        app.swipeUp()
        tap(app.buttons["Finish setup"])
        state("Ready")
        shot("2-ready")
        tap(app.tabBars.buttons["Setup"])
        shot("3-setup")
        tap(app.buttons["Enter by hand"])
        shot("4-manual")
        tap(app.buttons["Cancel"])
        XCUIDevice.shared.system.open(URL(string: link)!)
        XCTAssert(app.buttons["ConfirmPair"].waitForExistence(timeout: 20))
        shot("5-approve")
        app.buttons["ConfirmPair"].tap()
        tap(app.tabBars.buttons["Camera"])
        XCTAssert(app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'connected'")).firstMatch.waitForExistence(timeout: 20))
        // From here the reference Studio starts and stops the recording.
        state("Recording", 60)
        shot("6-recording")
        tap(app.buttons["Dim for the stand"])
        XCTAssert(app.descendants(matching: .any)["StandMode"].waitForExistence(timeout: 10))
        shot("7-stand")
        XCUIDevice.shared.orientation = .landscapeLeft
        shot("8-stand-landscape")
        XCUIDevice.shared.orientation = .portrait
        let saved = app.descendants(matching: .any).matching(NSPredicate(format: "identifier == 'StandMode' AND (label CONTAINS 'Saved' OR label CONTAINS 'Ready')")).firstMatch
        XCTAssert(saved.waitForExistence(timeout: 60))
        app.descendants(matching: .any)["StandMode"].press(forDuration: 2.8)
        tap(app.tabBars.buttons["Recordings"])
        let copied = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'Copied and verified' AND NOT label CONTAINS '0 of'")).firstMatch
        XCTAssert(copied.waitForExistence(timeout: 60))
        shot("9-recordings")
        tap(app.buttons["Save to Files"])
        // The picker is drawn by another process, which can take a while on a loaded machine.
        let picker = app.buttons.matching(NSPredicate(format: "label IN {'Save', 'Move', 'Cancel'}")).firstMatch
        var shown = picker.waitForExistence(timeout: 60)
        if !shown { // On a freshly started Simulator iOS sometimes leaves its own save window blank. Close it and open it once more, as a person would.
            shot("10-export-blank")
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.09)).press(forDuration: 0.1, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.95)))
            Thread.sleep(forTimeInterval: 2)
            tap(app.buttons["Save to Files"])
            shown = picker.waitForExistence(timeout: 90)
        }
        shot("10-export")
        XCTAssert(shown, "The save window did not open: \(app.debugDescription)")
    }
}
