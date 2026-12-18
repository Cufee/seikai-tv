import XCTest

final class LibraryRemoteTests: ReplayRemoteTestCase {
    func testSettingsAndSearchAreReachableFromHome() {
        launchHome()
        openReplaySettings()
        press(.down)
        expectFocus("Play Next Episode Automatically")
        press(.down)
        expectFocus("Openings and Endings")
        press(.down)
        expectFocus("Playback Speed")
        press(.up, times: 3)
        press(.right)
        XCTAssertTrue(app.searchFields.firstMatch.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["search.genre.Action"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.state, .runningForeground)
    }

    func testDiscoverBackClosesTheCardMenuThenReturnsToTheCategory() {
        launchHome()
        press(.up)
        press(.right)
        XCTAssertTrue(element("discover.categories").waitForExistence(timeout: 5))
        press(.down)
        expectFocus("Now & Next")
        press(.right)
        expectFocus("Trending")
        XCTAssertTrue(app.staticTexts["Trending Now"].waitForExistence(timeout: 10))
        press(.down)
        press(.right)
        let title = "Paper Moons"
        expectFocus(title)
        let inspector = app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier == 'discover.inspector' AND label CONTAINS %@", title
        )).firstMatch
        XCTAssertTrue(inspector.waitForExistence(timeout: 5), "The header follows the focused poster")

        remote.press(.select, forDuration: 1)
        // The inspector behind the context menu also shows a persistent Planning badge.
        let menuPlay = app.descendants(matching: .any).matching(NSPredicate(format: "label == 'Play'")).firstMatch
        XCTAssertTrue(menuPlay.waitForExistence(timeout: 5), "The poster menu offers playback")
        XCTAssertFalse(app.staticTexts["show.title"].exists)
        press(.menu)
        XCTAssertTrue(menuPlay.waitForNonExistence(timeout: 5))
        expectFocus(title)
        press(.menu)
        expectFocus("Trending")
        XCTAssertEqual(app.state, .runningForeground)
    }

    func testWatchingGridReachesShortLastRowAndRestoresPosterAfterDetails() {
        launchHome()
        press(.up)
        press(.right, times: 2)
        press(.down)
        expectFocus("Continue Watching")
        press(.right)
        expectFocus("Watching")
        press(.down)
        expectFocus("Cloudline Express")
        press(.right, times: 5)
        expectFocus("Kite Circuit")

        // Eight seeded shows in six columns. Down past the end must still reach row two.
        press(.down)
        expectFocus("Violet Sound")
        press(.select)
        let title = app.staticTexts["show.title"]
        XCTAssertTrue(title.waitForExistence(timeout: 10))
        XCTAssertEqual(title.label, "Violet Sound")
        expectFocus("Play E1")
        press(.menu)
        XCTAssertTrue(title.waitForNonExistence(timeout: 5))
        expectFocus("Violet Sound")
        press(.up)
        expectFocus("Lantern Relay")
    }
}
