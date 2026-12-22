import XCTest

/// Run serially with TEST_RUNNER_SEIKAI_REPLAY_UDID set to the disposable tvOS simulator's UDID.
/// Start Scripts/demo.py and pair as Replay Viewer first.
@MainActor
class ReplayRemoteTestCase: XCTestCase {
    let app = XCUIApplication()
    let remote = XCUIRemote.shared

    override func setUpWithError() throws {
        continueAfterFailure = false
        #if targetEnvironment(simulator)
        let env = ProcessInfo.processInfo.environment
        guard let udid = env["SIMULATOR_UDID"], !udid.isEmpty, env["SEIKAI_REPLAY_UDID"] == udid else {
            throw XCTSkip("Opt in only on a pre-paired disposable simulator with TEST_RUNNER_SEIKAI_REPLAY_UDID")
        }
        #else
        throw XCTSkip("Seikai replay is simulator-only")
        #endif
    }

    func launchHome() {
        app.launch()
        XCTAssertTrue(focusedPlay.waitForExistence(timeout: 20),
                      "Expected seeded Home with focus on Play or Resume. Check the replay server and prior pairing.")
    }

    var focusedPlay: XCUIElement {
        app.buttons.matching(NSPredicate(format: "hasFocus == true AND (label BEGINSWITH 'Resume E' OR label BEGINSWITH 'Play E')")).firstMatch
    }

    func element(_ identifier: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: identifier).firstMatch
    }

    func press(_ button: XCUIRemote.Button, times: Int = 1) {
        for _ in 0..<times {
            remote.press(button)
            Thread.sleep(forTimeInterval: 0.35)
        }
    }

    func expectFocus(_ prefix: String, file: StaticString = #filePath, line: UInt = #line) {
        let match = app.descendants(matching: .any).matching(
            NSPredicate(format: "hasFocus == true AND label BEGINSWITH %@", prefix)
        ).firstMatch
        XCTAssertTrue(match.waitForExistence(timeout: 5), "Expected focus on \(prefix); \(RemoteDriver.focusedDescription(in: app))",
                      file: file, line: line)
    }

    /// Check the paired viewer in the app before letting playback write progress.
    func openReplaySettings() {
        press(.up)
        press(.right, times: 4)
        XCTAssertTrue(app.staticTexts["Match Content"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["localhost"].exists)
        XCTAssertTrue(app.staticTexts["Replay Viewer"].exists)
    }
}

final class BrowseRemoteTests: ReplayRemoteTestCase {
    func testBackDuringFirstShowPushKeepsHomeInFront() {
        launchHome()
        press(.right)
        expectFocus("Episodes")
        // Don't wait for the transition, episode list or initial focus to settle.
        remote.press(.select)
        remote.press(.menu)
        XCTAssertTrue(element("show.title").waitForNonExistence(timeout: 5))
        XCTAssertEqual(app.state, .runningForeground)
        expectFocus("Episodes")
    }

    func testContinueWatchingUpdatesHeroAndBackRestoresEpisodesFocus() {
        launchHome()
        // Progress writes can change which episode is first, but not the shows' list membership.
        press(.down)
        expectFocus("Cloudline Express")
        press(.right)
        expectFocus("Lantern Relay")
        XCTAssertTrue(app.staticTexts["Lantern Relay"].waitForExistence(timeout: 5))
        press(.up)
        expectFocus("Resume E3")
        press(.right)
        expectFocus("Episodes")
        press(.select)

        let title = app.staticTexts["show.title"]
        XCTAssertTrue(title.waitForExistence(timeout: 10))
        XCTAssertEqual(title.label, "Lantern Relay")
        expectFocus("Resume E3")
        press(.down)
        expectFocus("Episode 3")
        press(.right)
        expectFocus("Episode 4")
        press(.up)
        expectFocus("Resume E3")

        press(.up)
        press(.select)
        let synopsis = element("synopsisSheet")
        XCTAssertTrue(synopsis.waitForExistence(timeout: 5))
        press(.menu)
        XCTAssertTrue(synopsis.waitForNonExistence(timeout: 5))
        XCTAssertEqual(title.label, "Lantern Relay", "Back closed only the synopsis")
        press(.menu)
        XCTAssertTrue(title.waitForNonExistence(timeout: 5))
        expectFocus("Episodes")
        XCTAssertEqual(app.state, .runningForeground)
    }
}
