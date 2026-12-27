import Foundation

/// User command. The config file maps a key chord to the text form of a command.
///
/// Text forms (one per case):
/// - `focus left|down|up|right`
/// - `move left|down|up|right`
/// - `space N` (N in 1...16)
/// - `back-and-forth` or `space back` (previous Space of the focused display)
/// - `move-to-space N` (N in 1...16)
/// - `fullscreen` (zoom inside the tree, not native fullscreen)
/// - `toggle-split` (flip the parent orientation of the focused window)
/// - `split horizontal|vertical` (wrap the focused window in a new container)
/// - `balance` (equal weights in every container)
/// - `resize D` (D is a signed fraction, for example `-0.05`)
public enum Command: Equatable, Sendable {
    case focus(Direction)
    case move(Direction)
    case gotoSpace(Int)
    case moveToSpace(Int)
    case toggleFullscreen
    case toggleSplit
    case split(Orientation)
    case balance
    case resize(Double)
    /// Toggles the focused window between tiled and floating.
    case toggleFloat
    /// Moves focus to the next display in a direction, without walking the tree.
    case focusMonitor(Direction)
    /// Moves the focused window to the next display in a direction.
    case moveToMonitor(Direction)
    /// Switches the focused display to its previous Space.
    case backAndForth

    /// Largest N of `space N` and `move-to-space N`. macOS allows at most 16
    /// desktops on one display.
    public static let maxSpaceNumber = 16

    /// Parses N of a Space command. Returns nil outside 1...`maxSpaceNumber`.
    private static func spaceNumber(_ text: String) -> Int? {
        Int(text).flatMap { (1...maxSpaceNumber).contains($0) ? $0 : nil }
    }

    /// Parses the text form. Returns nil for unknown text. Parsing is case-insensitive.
    public static func parse(_ text: String) -> Command? {
        let parts = text.lowercased().split(separator: " ").map(String.init)
        guard let head = parts.first else { return nil }
        let arg = parts.count > 1 ? parts[1] : nil
        switch (head, arg) {
        case ("focus", let d?):
            return Direction(rawValue: d).map(Command.focus)
        case ("move", let d?):
            return Direction(rawValue: d).map(Command.move)
        case ("back-and-forth", nil), ("space", "back"):
            return .backAndForth
        case ("space", let n?):
            return spaceNumber(n).map(Command.gotoSpace)
        case ("move-to-space", let n?):
            return spaceNumber(n).map(Command.moveToSpace)
        case ("fullscreen", nil), ("zoom", nil):
            return .toggleFullscreen
        case ("toggle-split", nil):
            return .toggleSplit
        case ("split", let o?):
            return Orientation(rawValue: o).map(Command.split)
        case ("balance", nil):
            return .balance
        case ("toggle-float", nil), ("float", nil):
            return .toggleFloat
        case ("focus-monitor", let d?):
            return Direction(rawValue: d).map(Command.focusMonitor)
        case ("move-to-monitor", let d?):
            return Direction(rawValue: d).map(Command.moveToMonitor)
        case ("resize", let d?):
            return Double(d).map(Command.resize)
        default:
            return nil
        }
    }
}
