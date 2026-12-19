import XCTest

final class PlayerRemoteTests: ReplayRemoteTestCase {
    private var video: XCUIElement { element("player.video") }
    private var timeline: XCUIElement { app.buttons["player.timeline"] }
    private var sourceButton: XCUIElement { app.buttons["player.hud.changeSource"] }
    private var sources: XCUIElement { element("player.sourcesPanel") }

    /// The replay persists progress. Read the episode offered now rather than assuming a reset
    /// to the initial Cloudline Express E1 save between tests.
    @discardableResult
    private func playFromHome() throws -> Int {
        launchHome()
        openReplaySettings()
        press(.left, times: 3)
        press(.down)
        XCTAssertTrue(focusedPlay.waitForExistence(timeout: 5))
        let number = focusedPlay.label.drop(while: { !$0.isNumber }).prefix(while: \.isNumber)
        let episode = try XCTUnwrap(Int(number))
        press(.select)
        waitForPlayback()
        return episode
    }

    private func waitForPlayback() {
        XCTAssertTrue(video.waitForExistence(timeout: 15))
        XCTAssertTrue(element("player.loading").waitForNonExistence(timeout: 30), "No first frame")
        XCTAssertFalse(app.staticTexts["Couldn't Play This Episode"].exists)
        XCTAssertTrue(video.exists)
    }

    private func backThroughHUDToHome() {
        press(.menu)
        XCTAssertTrue(timeline.waitForNonExistence(timeout: 3))
        XCTAssertTrue(video.exists, "Back hides only the HUD")
        press(.menu)
        XCTAssertTrue(video.waitForNonExistence(timeout: 5))
        XCTAssertTrue(focusedPlay.waitForExistence(timeout: 5), "Back returns to Home's play button")
    }

    func testSelectPausesBackCancelsPreviewAndSelectCommitsSeek() throws {
        try playFromHome()
        press(.select)
        let paused = app.buttons.matching(NSPredicate(
            format: "identifier == 'player.timeline' AND value CONTAINS 'Paused'"
        )).firstMatch
        XCTAssertTrue(paused.waitForExistence(timeout: 5))
        let original = try XCTUnwrap(paused.value as? String)
        let start = try seconds(in: paused)
        let preview = app.buttons.matching(NSPredicate(
            format: "identifier == 'player.timeline' AND value BEGINSWITH 'Preview '"
        )).firstMatch
        press(.right)
        XCTAssertTrue(preview.waitForExistence(timeout: 5))
        XCTAssertGreaterThan(try seconds(in: preview), start)
        press(.menu)
        XCTAssertTrue(paused.waitForExistence(timeout: 5))
        XCTAssertEqual(paused.value as? String, original, "Back keeps the paused playhead")

        // Seek toward the middle so repeated runs don't eventually reach Up Next on the 3-minute clip.
        press(start < 60 ? .right : .left)
        XCTAssertTrue(preview.waitForExistence(timeout: 5))
        let target = try seconds(in: preview)
        XCTAssertEqual(target, start < 60 ? start + 10 : start - 10)
        press(.select)
        XCTAssertTrue(timeline.waitForNonExistence(timeout: 5), "A committed seek resumes and hides the HUD")
        press(.up)
        XCTAssertTrue(timeline.waitForExistence(timeout: 5))
        XCTAssertFalse(paused.exists)
        XCTAssertFalse(preview.exists)
        XCTAssertEqual(try seconds(in: timeline), target, accuracy: 5, "Playback resumes at the previewed position")
        backThroughHUDToHome()
    }

    /// Replay accessibility values are “Preview 0:52 of 3:00” or “0:52 of 3:00”.
    private func seconds(in element: XCUIElement) throws -> Int {
        let value = try XCTUnwrap(element.value as? String)
        let time = try XCTUnwrap(value.split(separator: " ").first { $0.contains(":") })
        return try time.split(separator: ":", omittingEmptySubsequences: false).reduce(0) {
            try $0 * 60 + XCTUnwrap(Int($1))
        }
    }

    func testDownFocusesCurrentEpisodeAndSelectSwitchesInPlace() throws {
        let episode = try playFromHome()
        press(.down)
        let current = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'Now playing' AND hasFocus == true")).firstMatch
        XCTAssertTrue(current.waitForExistence(timeout: 5))
        XCTAssertTrue(current.label.contains("Episode \(episode)"))
        let other = episode == 1 ? 2 : episode - 1
        press(episode == 1 ? .right : .left)
        expectFocus("Episode \(other)")
        press(.select)
        waitForPlayback()
        press(.up)
        XCTAssertTrue(timeline.waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Episode \(other)"].exists, "The HUD names the newly selected episode")
        backThroughHUDToHome()
    }

    func testManualReleaseSwitchAndBackRestoresSourceButton() throws {
        // Start deterministically even if a prior replay left a saved preference.
        app.launchArguments = ["-pref.videoResolution", "720p"]
        let episode = try playFromHome()
        openSources(episode: episode, stream: "Local · 1280×720")
        let hd = release("720p")
        let sd = release("480p")
        XCTAssertTrue(hd.label.contains("Current"))
        XCTAssertTrue(hd.label.contains("Local"))
        XCTAssertTrue(sd.wait(for: \.hasFocus, toEqual: true, timeout: 5), "The alternative release receives focus")
        // The offline replay can label the second fixture as a feed match without fetching a torrent.
        let origin = ProcessInfo.processInfo.environment["SEIKAI_REPLAY_SD_ORIGIN"] ?? "Local"
        XCTAssertTrue(sd.label.contains(origin))
        press(.select)
        XCTAssertTrue(sources.waitForNonExistence(timeout: 5))
        waitForPlayback()

        // Closing the picker alone doesn't prove that the player actually changed release.
        openSources(episode: episode, stream: "\(origin) · 852×480")
        XCTAssertTrue(sd.label.contains("Current"))
        XCTAssertTrue(hd.wait(for: \.hasFocus, toEqual: true, timeout: 5))
        press(.menu)
        XCTAssertTrue(sources.waitForNonExistence(timeout: 5))
        XCTAssertTrue(sourceButton.wait(for: \.hasFocus, toEqual: true, timeout: 5))
        backThroughHUDToHome()

        // A fresh process should remember the quality independently of the old release ID.
        app.launchArguments = []
        try playFromHome()
        press(.up)
        XCTAssertTrue(timeline.waitForExistence(timeout: 5))
        let details = app.staticTexts.matching(NSPredicate(format: "label CONTAINS '852×480'")).firstMatch
        XCTAssertTrue(details.waitForExistence(timeout: 5))
        press(.up)
        press(.select)
        let quality = app.buttons["player.option.quality-480p"]
        XCTAssertTrue(quality.waitForExistence(timeout: 5))
        XCTAssertTrue(quality.isSelected)
        XCTAssertTrue(app.buttons["player.option.quality-auto"].exists)
        XCTAssertTrue(app.buttons["player.option.quality-720p"].exists)
    }

    private func release(_ resolution: String) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'player.source.row.' AND label CONTAINS %@", resolution)).firstMatch
    }

    private func openSources(episode: Int, stream: String) {
        press(.up)
        XCTAssertTrue(timeline.waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Episode \(episode)"].exists)
        let details = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", stream)).firstMatch
        XCTAssertTrue(details.waitForExistence(timeout: 5), "The HUD must describe the currently loaded stream")
        press(.up)
        // Settings → Playback Speed → Episodes → Change Source.
        press(.right, times: 3)
        XCTAssertTrue(sourceButton.wait(for: \.hasFocus, toEqual: true, timeout: 5))
        press(.select)
        XCTAssertTrue(sources.waitForExistence(timeout: 5))
        XCTAssertTrue(release("720p").waitForExistence(timeout: 5))
        XCTAssertTrue(release("480p").waitForExistence(timeout: 5))
    }
}
