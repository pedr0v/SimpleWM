import XCTest
@testable import LayoutEngine

final class LayoutEngineTests: XCTestCase {
    func testCommandParse() {
        XCTAssertEqual(Command.parse("focus left"), .focus(.left))
        XCTAssertEqual(Command.parse("move-to-space 3"), .moveToSpace(3))
        XCTAssertEqual(Command.parse("resize -0.05"), .resize(-0.05))
        XCTAssertEqual(Command.parse("toggle-float"), .toggleFloat)
        XCTAssertEqual(Command.parse("float"), .toggleFloat)
        XCTAssertEqual(Command.parse("focus-monitor left"), .focusMonitor(.left))
        XCTAssertEqual(Command.parse("move-to-monitor right"), .moveToMonitor(.right))
        XCTAssertNil(Command.parse("move-to-monitor"))
        XCTAssertNil(Command.parse("toggle-float x"))
        XCTAssertNil(Command.parse("space 0"))
        XCTAssertEqual(Command.parse("space 10"), .gotoSpace(10))
        XCTAssertEqual(Command.parse("space 16"), .gotoSpace(16))
        XCTAssertEqual(Command.parse("move-to-space 10"), .moveToSpace(10))
        XCTAssertEqual(Command.parse("move-to-space 16"), .moveToSpace(16))
        XCTAssertNil(Command.parse("space 17"))
        XCTAssertNil(Command.parse("move-to-space 17"))
        XCTAssertEqual(Command.parse("back-and-forth"), .backAndForth)
        XCTAssertEqual(Command.parse("space back"), .backAndForth)
        XCTAssertNil(Command.parse("back-and-forth x"))
        XCTAssertNil(Command.parse("bogus"))
    }

    func testRectHelpers() {
        let r = Rect(x: 0, y: 0, w: 100, h: 50)
        XCTAssertEqual(r.inset(by: 10), Rect(x: 10, y: 10, w: 80, h: 30))
        XCTAssertTrue(r.isClose(to: Rect(x: 1, y: 0, w: 100, h: 50), tolerance: 1))
    }

    func testRectContainsIsHalfOpen() {
        // Two displays share the edge x == 0. One point never lies in both.
        let left = Rect(x: -1376, y: 0, w: 1376, h: 900)
        let right = Rect(x: 0, y: 0, w: 1512, h: 982)
        XCTAssertFalse(left.contains(x: 0, y: 100))
        XCTAssertTrue(right.contains(x: 0, y: 100))
        XCTAssertTrue(left.contains(x: -1376, y: 0), "left and top edges belong to the rectangle")
        XCTAssertFalse(right.contains(x: 1512, y: 100))
        XCTAssertFalse(right.contains(x: 100, y: 982))
        XCTAssertTrue(right.contains(x: 1511.9, y: 981.9))
    }

    func testEmptyTreeAndPrune() {
        var state = WMState()
        let key = SpaceKey(display: DisplayID("A"), space: SpaceID(1))
        state.trees[key] = TilingTree(root: .horizontal)
        state.prune(live: [])
        XCTAssertTrue(state.trees.isEmpty)
    }
}
