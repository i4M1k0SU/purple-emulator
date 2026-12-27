import Foundation

/// One finger on an icon, from where and when it landed: whether it is still
/// a hold, and when it has been one long enough to edit the grid.
///
/// Everything here decides and nothing here draws, asks UIKit or keeps a
/// clock, so that the rule is held by running it (tools/home_hold_check.swift,
/// which tests/checks/launcher.py builds with this file as the app compiles
/// it). The finger is watched by LauncherView's HomeHoldRecogniser, which
/// hands this where it is; what a hold does is set the navigation stack's
/// edit mode to active, the value Edit sets.
///
/// The menu comes up first, on the system's own terms -- a long press of
/// about half a second, or at once on a phone with 3D Touch, both of them
/// UIContextMenuInteraction's -- and a finger that stays on after it is the
/// home screen's way into editing: the menu goes and the icons start to
/// shake. The home screen does that about a second after its menu, so this
/// is a second and a half from the touch.
struct HomeHold {
    /// From the touch to the grid being edited, in seconds.
    static let duration: TimeInterval = 1.5
    /// How far the finger may drift and still be holding, in points: what
    /// UIKit allows a long press.
    static let slack: CGFloat = 10

    /// Where the finger landed, in the window's coordinates.
    let from: CGPoint
    /// When it landed, on the clock touches are stamped with.
    let began: TimeInterval
    /// Whether it is still a hold: not lifted, not drifted.
    private(set) var holding = true

    init(from: CGPoint, began: TimeInterval) {
        self.from = from
        self.began = began
    }

    /// The finger is at `p` now.
    mutating func moved(to p: CGPoint) {
        if hypot(p.x - from.x, p.y - from.y) > Self.slack { holding = false }
    }

    /// The finger is off the glass, or the touch was taken from it.
    mutating func lifted() {
        holding = false
    }

    /// When the hold becomes editing.
    var due: TimeInterval { began + Self.duration }

    /// Whether, at `now`, the hold has become editing.
    func done(at now: TimeInterval) -> Bool {
        holding && now >= due
    }
}
