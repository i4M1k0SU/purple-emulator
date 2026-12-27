import CoreGraphics

/// A tap on the grid while it is being edited, and whether it ends the
/// editing.
///
/// The home screen's other way out of editing, beside Done: a tap that lands
/// on no app. An icon is its app's -- a tap on one does what it does while
/// the grid is edited, which is nothing, and the badge on its corner deletes
/// -- so what keeps a tap is an icon's rectangle with the reach of its badges
/// round it, and everything else on the grid ends the editing: the gaps
/// between the icons, the names under them, the wallpaper below the last row.
///
/// Everything here decides and nothing here draws or asks UIKit, so that the
/// rule is held by running it (tools/home_hold_check.swift, which
/// tests/checks/launcher.py builds with this file as the app compiles it).
/// The tap is watched by LauncherView's HomeTapRecogniser, which asks this
/// where it landed against the icons as the grid last drew them (see
/// LauncherModel.endsEditing); what a tap that ends the editing does is set
/// the edit mode to inactive, the value Done sets, through the same binding.
enum HomeTap {
    /// Whether a tap at `point` ends the editing: it is on none of `icons`,
    /// each grown by `reach` on every side, which is how far its badges hang
    /// over its corners (HomeLook.badgeReach).
    static func endsEditing(at point: CGPoint, icons: [CGRect], reach: CGFloat) -> Bool {
        !icons.contains { $0.insetBy(dx: -reach, dy: -reach).contains(point) }
    }
}
