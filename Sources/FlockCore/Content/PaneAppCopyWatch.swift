import Foundation

/// Attributes a pasteboard change to the pane whose app just took a
/// forwarded left-button release. An app that has claimed the mouse makes
/// its own selection and copies it itself. A herdr without the fork's
/// clipboard relay sends its OSC 52 write only to herdr's TUI client, so no
/// surface reports the copy: a pasteboard change count moving soon after the
/// release is the only sign flock gets.
public struct PaneAppCopyWatch: Sendable {
    /// Seconds after the release a change still counts as that pane's copy.
    public static let window: TimeInterval = 1.5

    private var armed: (pane: PaneID, baseline: Int, deadline: TimeInterval)?
    private var recentReports: [(pane: PaneID, text: String, at: TimeInterval)] = []

    public init() {}

    /// Whether a copy should be confirmed. A pane app on this Mac both runs
    /// pbcopy and writes OSC 52, which herdr relays to the surface, so one
    /// copy arrives twice: a repeat of the same text in the same pane within
    /// `window` is that copy again.
    public mutating func shouldReport(_ text: String, pane: PaneID, now: TimeInterval) -> Bool {
        recentReports.removeAll { now - $0.at > Self.window }
        if recentReports.contains(where: { $0.pane == pane && $0.text == text }) { return false }
        recentReports.append((pane, text, now))
        return true
    }

    public var isArmed: Bool { armed != nil }

    public mutating func arm(pane: PaneID, changeCount: Int, now: TimeInterval) {
        armed = (pane, changeCount, now + Self.window)
    }

    /// The pane the change belongs to, once; nil while nothing changed or
    /// after the window lapsed, which disarms the watch.
    public mutating func observe(changeCount: Int, now: TimeInterval) -> PaneID? {
        guard let current = armed else { return nil }
        guard now <= current.deadline else {
            armed = nil
            return nil
        }
        guard changeCount != current.baseline else { return nil }
        armed = nil
        return current.pane
    }
}
