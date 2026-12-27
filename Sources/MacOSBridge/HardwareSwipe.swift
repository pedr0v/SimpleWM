import CoreGraphics
import Foundation

/// Reads the Dock swipes that the user makes on the trackpad.
///
/// The HID system state counts only events from hardware. The swipes that
/// `GestureSwitch` posts go to the session tap, so they are not in this
/// count. The reads need no permission and no event tap.
public enum HardwareSwipe {
    /// `kCGSEventDockControl`: began, changed, and ended events of a swipe.
    private static let dockControl = CGEventType(rawValue: 30)

    /// Count of hardware Dock swipe events since login. A new value after
    /// a moment means that the user swiped in that moment.
    public static func count() -> UInt32 {
        guard let dockControl else { return 0 }
        return CGEventSource.counterForEventType(.hidSystemState, eventType: dockControl)
    }

    /// Seconds since the last hardware Dock swipe event. The system rounds
    /// the event time to about 0.5 s. Use `count()` for an exact test.
    public static func secondsSinceLast() -> TimeInterval {
        guard let dockControl else { return .infinity }
        return CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: dockControl)
    }
}

/// Next step of `GestureSwitch` after a round that missed the target.
public enum SwipeMissAction: Equatable, Sendable {
    /// Post swipes again. `flipDirection` is true when the round moved the
    /// display the wrong way.
    case retry(flipDirection: Bool)
    /// Post nothing more. The user or a newer request owns the display now.
    case stop
}

/// Pure rules for the rounds of `GestureSwitch`.
public enum SwipeRules {
    /// Decides the step after a round that did not reach the target.
    ///
    /// - A trackpad swipe or a newer request during the round stops the
    ///   switch. More swipes would move the display away from the Space
    ///   that the user chose. The movement also says nothing about the
    ///   direction of our swipes, so the direction stays.
    /// - No movement: the Dock dropped the swipes. Retry.
    /// - A movement away from the target: flip the direction and retry.
    /// - A movement that is too short or too long: retry.
    ///
    /// `start`, `after`, and `target` are indexes into `Spaces[]`.
    public static func afterMiss(start: Int, after: Int, target: Int,
                                 userSwiped: Bool, superseded: Bool) -> SwipeMissAction {
        if userSwiped || superseded { return .stop }
        guard after != start else { return .retry(flipDirection: false) }
        return .retry(flipDirection: (after > start) != (target > start))
    }
}
