import XCTest
@testable import MacOSBridge

/// Tests the decision of `GestureSwitch` after a round that missed the target.
final class SwipeRulesTests: XCTestCase {
    private func action(start: Int, after: Int, target: Int,
                        userSwiped: Bool = false, superseded: Bool = false) -> SwipeMissAction {
        SwipeRules.afterMiss(start: start, after: after, target: target,
                             userSwiped: userSwiped, superseded: superseded)
    }

    func testDroppedSwipesRetryWithTheSameDirection() {
        XCTAssertEqual(action(start: 1, after: 1, target: 3), .retry(flipDirection: false))
        XCTAssertEqual(action(start: 3, after: 3, target: 0), .retry(flipDirection: false))
    }

    func testShortOrLongMoveRetriesWithTheSameDirection() {
        XCTAssertEqual(action(start: 0, after: 1, target: 3), .retry(flipDirection: false))
        XCTAssertEqual(action(start: 0, after: 3, target: 2), .retry(flipDirection: false))
        XCTAssertEqual(action(start: 4, after: 3, target: 1), .retry(flipDirection: false))
    }

    func testMoveAwayFromTheTargetFlipsTheDirection() {
        XCTAssertEqual(action(start: 2, after: 1, target: 3), .retry(flipDirection: true))
        XCTAssertEqual(action(start: 2, after: 3, target: 1), .retry(flipDirection: true))
    }

    /// The user swipes back while the app switches forward. The app must not
    /// post more swipes, and it must not learn a wrong direction.
    func testTrackpadSwipeStopsTheSwitch() {
        for after in 0...4 where after != 3 {
            XCTAssertEqual(action(start: 2, after: after, target: 3, userSwiped: true), .stop, "after = \(after)")
        }
    }

    func testNewerRequestStopsTheSwitch() {
        for after in 0...4 where after != 3 {
            XCTAssertEqual(action(start: 2, after: after, target: 3, superseded: true), .stop, "after = \(after)")
        }
    }
}
