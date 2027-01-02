import XCTest

/// Drives the built app the way an operator does. tools/macos_ui_test.py runs the simulated phones.
final class StudioUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = false
        let env = ProcessInfo.processInfo.environment
        app = env["DENCAM_APP"].map { XCUIApplication(url: URL(fileURLWithPath: $0)) } ?? XCUIApplication(bundleIdentifier: "app.dencam.studio")
        app.launchEnvironment["DENCAM_PROFILE"] = env["DENCAM_PROFILE"] ?? "uitest"
    }

    private func shot(_ name: String) {
        Thread.sleep(forTimeInterval: 0.8)
        let a = XCTAttachment(screenshot: app.windows.firstMatch.screenshot())
        a.name = name
        a.lifetime = .keepAlways
        add(a)
    }
    private func text(_ s: String, _ seconds: Double = 30) {
        let e = app.staticTexts.matching(NSPredicate(format: "value CONTAINS %@ OR label CONTAINS %@", s, s)).firstMatch
        XCTAssert(e.waitForExistence(timeout: seconds), "Not shown: \(s)")
    }
    private func press(_ id: String) {
        let e = app.descendants(matching: .any).matching(identifier: id).firstMatch
        XCTAssert(e.waitForExistence(timeout: 20), "Not found: \(id)")
        e.click()
    }

    /// macOS asks once whether Studio may use the local network. The operator answers Allow; so does this test.
    private func answerLocalNetworkQuestion(_ seconds: Double) {
        let agent = XCUIApplication(bundleIdentifier: "com.apple.UserNotificationCenter"), end = Date() + seconds
        while Date() < end {
            if agent.state != .notRunning, agent.buttons["Allow"].firstMatch.exists { return agent.buttons["Allow"].firstMatch.click() }
            Thread.sleep(forTimeInterval: 0.5)
        }
    }

    func testPairRecordStopAndCopy() {
        app.launch()
        text("Add your first camera", 60)
        shot("1-first-run")
        answerLocalNetworkQuestion(10)
        for i in 1...4 {
            press("AddCamera")
            if i == 1 { text("This code works once"); shot("2-pairing") }
            press("CopyPairLink")
            text("is paired")
            press("ClosePairing")
        }
        answerLocalNetworkQuestion(5)
        app.activate()
        text("4 of 4 cameras ready")
        shot("3-ready")
        // Audacity, through the sandbox, as tools/fake_audacity.py plays it.
        press("NavSettings")
        let source = app.descendants(matching: .any).matching(identifier: "SoundSource").firstMatch, page = app.scrollViews.firstMatch
        for _ in 0..<8 where !source.exists || !source.isHittable { page.scroll(byDeltaX: 0, deltaY: -300) }
        source.click()
        app.menuItems["Audacity 3, run by Studio"].firstMatch.click()
        press("TestAudacity")
        text("Audacity is ready", 20)
        shot("3d-audacity")
        app.buttons["Close"].firstMatch.click()
        page.scroll(byDeltaX: 0, deltaY: -500)
        shot("3e-files")
        press("NavCameras")
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Sim 1'")).firstMatch.click()
        text("Camera settings")
        press("Zoom0.5×")
        text("Zoom 0.5×")
        press("Torch")
        Thread.sleep(forTimeInterval: 3)
        shot("3a-lens-and-light")
        press("Zoom1×")
        text("Zoom 1.0×")
        app.popUpButtons["Exposure"].firstMatch.click()
        app.menuItems["Manual"].firstMatch.click()
        text("Shutter 1/")
        shot("3b-manual-exposure")
        app.descendants(matching: .any).matching(identifier: "Exposure").firstMatch.scroll(byDeltaX: 0, deltaY: -600)
        shot("3c-more-controls")
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Sim 1'")).firstMatch.click() // closes the settings
        press("RecordAll")
        text("4 of 4 cameras recording")
        press("SyncCue")
        press("ConfirmPrompt")
        Thread.sleep(forTimeInterval: 1.5)
        shot("4a-cue")
        text("flashed", 20)
        app.buttons["Close"].firstMatch.click()
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Sim 1'")).firstMatch.click()
        text("Camera settings")
        press("SendDirect")
        let direct = app.descendants(matching: .any).matching(identifier: "SendDirect").firstMatch
        expectation(for: NSPredicate(format: "value == 1"), evaluatedWith: direct)
        waitForExpectations(timeout: 10)
        text("Audacity records", 15)
        Thread.sleep(forTimeInterval: 6)
        shot("4-recording")
        press("PauseAll")
        shot("4b-confirm-pause")
        press("ConfirmPrompt")
        text("Break after Set 1", 40)
        text("Everything so far is safe", 90)
        shot("4c-break")
        press("RecordAll")
        text("Set 2")
        text("4 of 4 cameras recording")
        Thread.sleep(forTimeInterval: 6)
        press("RecordAll")
        shot("5-confirm-stop")
        press("ConfirmPrompt")
        press("NavTransfers")
        shot("6-transfers")
        text("clips copied and verified", 90)
        shot("7-verified")
        press("NavCameras")
        text("You can pack up", 40)
        shot("7a-pack-up")
        press("NavSessions")
        text("Set 2 - Audio.wav", 60)
        shot("8-sessions")
        press("ExportForEditing")
        text("DaVinci Resolve", 20)
        shot("8a-export")
        app.buttons["Close"].firstMatch.click()
        press("NavSettings")
        shot("9-settings")
        press("ObsEnabled")
        text("OBS", 5)
        for i in 0..<2 {
            app.scrollViews.firstMatch.scroll(byDeltaX: 0, deltaY: -600)
            shot(i == 0 ? "9a-settings-more" : "9b-settings-end")
        }
        press("NavDiagnostics")
        shot("10-diagnostics")
    }
}
