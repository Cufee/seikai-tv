import CoreGraphics
import XCTest
@testable import Seikai

/// The directional move the Mac's remote focus engine makes, on layouts Seikai's screens produce.
final class FocusGeometryTests: XCTestCase {
    private func rect(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat = 100, _ h: CGFloat = 100) -> CGRect {
        CGRect(x: x, y: y, width: w, height: h)
    }

    func testRightPrefersSameRowOverNearerItemAbove() {
        let origin = rect(0, 500)
        // A poster above and slightly right is closer in a straight line than the next one in the row.
        let above = rect(120, 360)
        let sameRow = rect(260, 500)
        XCTAssertEqual(FocusGeometry.best(from: origin, .right, among: [above, sameRow]), 1)
    }

    func testRightAtTheEndOfARowStaysPut() {
        // The last poster of a short row with the tab bar up and to the right: Right goes nowhere.
        let lastInRow = rect(360, 1180, 240, 465)
        let tab = rect(597, 54, 130, 52)
        XCTAssertNil(FocusGeometry.best(from: lastInRow, .right, among: [tab]))
        XCTAssertNil(FocusGeometry.best(from: tab, .left, among: [rect(0, 400)]))
    }

    func testDownFromWideButtonPicksItemUnderItsCentreNotTheFirst() {
        // A wide hero button over a row of posters: Down lands under the button, not at the row's start.
        let hero = rect(600, 100, 400, 80)
        let row = (0..<6).map { rect(CGFloat($0) * 300, 400, 200, 300) }
        XCTAssertEqual(FocusGeometry.best(from: hero, .down, among: row), 2)
    }

    func testNothingBehindTheArrowIsACandidate() {
        let origin = rect(500, 500)
        let left = rect(300, 500)
        let overlappingTaller = rect(480, 300, 100, 500)  // centre level with origin, not to its right
        XCTAssertNil(FocusGeometry.best(from: origin, .right, among: [left, overlappingTaller]))
        XCTAssertEqual(FocusGeometry.best(from: origin, .left, among: [left, overlappingTaller]), 0)
    }

    func testEnteringARowLandsUnderWhereFocusCameFrom() {
        let origin = rect(640, 100)
        let row = [rect(0, 400), rect(300, 400), rect(620, 400), rect(940, 400)]
        XCTAssertEqual(FocusGeometry.entry(from: origin, .down, among: row), 2)
    }

    /// Up from the page enters the tab bar at the selected tab, as on tvOS, even when focus last sat
    /// on another tab (the engine's launch focus lands on the bar's first one, Search).
    @MainActor
    func testUpIntoTheTabBarLandsOnTheSelectedTab() {
        let engine = RemoteFocusEngine.shared
        let bar = FocusSection()
        bar.frame = rect(0, 40, 600, 70)
        func control(_ frame: CGRect, in section: FocusSection?) -> FocusControl {
            let c = FocusControl()
            c.frame = frame
            c.layer = 900  // above anything the host app shows, so only these are candidates
            c.section = section
            c.activate = {}
            engine.register(c)
            return c
        }
        let search = control(rect(0, 50, 80, 50), in: bar)
        let home = control(rect(200, 50, 120, 50), in: bar)
        let library = control(rect(400, 50, 120, 50), in: bar)
        let play = control(rect(0, 500, 200, 60), in: nil)
        defer { [search, home, library, play].forEach(engine.unregister) }
        home.isSectionEntry = true

        engine.focus(search)
        engine.focus(play)
        engine.handle(.up)
        XCTAssertTrue(engine.isFocused(home))
    }
}
