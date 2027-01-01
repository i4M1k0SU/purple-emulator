import CoreGraphics

/// The two landscapes, and what goes with each, said once.
///
/// UIKit names a landscape twice. UIInterfaceOrientation says which way the
/// interface leans and UIDeviceOrientation which way the device does, and a
/// device turned one way shows an interface turned the other:
///
///   home button on the left, the device a quarter clockwise from upright:
///     UIInterfaceOrientationLandscapeLeft  = 4 = UIDeviceOrientationLandscapeRight
///   home button on the right, the device a quarter anticlockwise:
///     UIInterfaceOrientationLandscapeRight = 3 = UIDeviceOrientationLandscapeLeft
///
/// The numbers agree and the names cross. Everything here is in the
/// interface's names, as an Info.plist, the status bar, a scene and
/// UIInterfaceOrientationMask (one bit, 1 << the number) all are; the core
/// keeps the same pair for a plist's names in ios32::interfaceOrientationNamed.
/// Raw numbers rather than UIKit's types, so that this needs nothing but
/// CoreGraphics and check_a_picture_is_turned_for_the_landscape_it_was_drawn_for
/// compiles it on the Mac with a table.
///
/// The turns are CGAffineTransform's angles, in UIKit's coordinates with y
/// down, so a positive angle turns a picture clockwise on the glass.
enum Landscape: Int {
    /// UIInterfaceOrientationLandscapeRight: the home button on the right.
    case right = 3
    /// UIInterfaceOrientationLandscapeLeft: the home button on the left.
    case left = 4

    /// The landscape a UIInterfaceOrientation's number names; nil for the
    /// two portraits, for unknown and for anything else.
    init?(interface: Int) {
        self.init(rawValue: interface)
    }

    /// The landscape a UIInterfaceOrientationMask names, where it names one
    /// landscape and not both.
    init?(mask: UInt) {
        switch (mask & Landscape.left.mask != 0, mask & Landscape.right.mask != 0) {
        case (true, false): self = .left
        case (false, true): self = .right
        default: return nil
        }
    }

    /// Its bit of a UIInterfaceOrientationMask.
    var mask: UInt { 1 << UInt(rawValue) }

    /// The UIDeviceOrientation of the same hold: the same number under the
    /// other name. A device held LandscapeLeft shows LandscapeRight.
    var deviceOrientation: Int { rawValue }

    /// The quarter turn the UIKit of the era gave a root controller's view in
    /// its upright window for this landscape, and that a game turning its own
    /// view in an upright window made: a quarter clockwise for LandscapeRight,
    /// whose device was turned a quarter anticlockwise, and the other way for
    /// LandscapeLeft. A picture drawn for this landscape in an upright frame
    /// -- a launch image, a guest's window -- has its top along the frame's
    /// right edge for LandscapeRight and along its left edge for LandscapeLeft.
    var uikitsTurn: CGFloat { self == .right ? .pi / 2 : -.pi / 2 }

    /// The quarter turn that stands such a picture upright on a landscape
    /// screen: UIKit's turn undone. Anticlockwise for LandscapeRight, which
    /// brings the frame's right edge to the top; clockwise for LandscapeLeft,
    /// which brings the left edge there.
    var turnBack: CGFloat { -uikitsTurn }

    /// So many quarter turns clockwise, written out: one and the one back leave
    /// the identity, which a turn made from an angle does not.
    static func quarters(_ n: Int) -> CGAffineTransform {
        switch ((n % 4) + 4) % 4 {
        case 1: return CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 0, ty: 0)
        case 2: return CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: 0, ty: 0)
        case 3: return CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: 0)
        default: return .identity
        }
    }

    /// The landscape whose turn UIKit of the era gave a root view, where `t`
    /// is that turn: a quarter turn and nothing else -- no scale, no shear --
    /// to a thousandth, as a float's pi/2 leaves it. A quarter clockwise
    /// ([0,1,-1,0]) is LandscapeRight's and anticlockwise ([0,-1,1,0])
    /// LandscapeLeft's; nil for any other transform.
    init?(uikitsTurn t: CGAffineTransform) {
        guard abs(t.a) < 1e-3, abs(t.d) < 1e-3, abs(abs(t.b) - 1) < 1e-3, abs(t.b + t.c) < 1e-3
        else { return nil }
        self = t.b > 0 ? .right : .left
    }

    /// Which landscape the window of a guest that turns its own world is
    /// turned back for (GuestTransition.quarterTurn(for:)).
    ///
    /// The one its own turn of the view that fills the window is for
    /// (`viewTurnedFor`, Landscape(uikitsTurn:) of that view's transform),
    /// where the guest turned one: that view is its picture, and the turn
    /// back of its own landscape leaves it level on the screen, as a phone
    /// held that way did. On a device the window was never turned; the
    /// person held the phone the way the guest's view was turned, and here
    /// the screen stands for the phone held. A Unity 3 game told
    /// LandscapeLeft turns its GL view for LandscapeLeft as it starts and for
    /// LandscapeRight after its splash, by its own setting, and says nothing
    /// to the status bar: turned back for the orientation it is told, every
    /// screen after the splash was upside down. Otherwise, with no such view
    /// -- a GL world turned in its projection, a view not turned yet -- the
    /// landscape of its world (ofTheGuestsWorld).
    static func ofTheGuestsWindow(viewTurnedFor: Landscape?, told: Int, turnedFor: UInt) -> Landscape {
        viewTurnedFor ?? ofTheGuestsWorld(told: told, turnedFor: turnedFor)
    }

    /// Which landscape a guest that turns its own world is drawing for, and
    /// so which way the launcher turns its window back (GuestTransition.quarterTurn).
    ///
    /// The one it is told it is in (`told`: hostInterfaceOrientation, its own
    /// -setStatusBarOrientation: first and then its plist's), where that is a
    /// landscape; otherwise the one the launcher turns the host for
    /// (`turnedFor`: +orientationsFor:, its word that turned the host and then
    /// its plist's), which is what said it was landscape at all. A guest that
    /// sets the bar upright or upside down and is not turned by it -- iOS 6's
    /// root that does not allow it, a phone with no upside down -- draws for
    /// the landscape it had; read as LandscapeRight's for being "not 4", a
    /// LandscapeLeft app's window came round upside down at the next placement.
    /// LandscapeRight where neither names one, which is what an app of this
    /// era meant by turning the phone.
    static func ofTheGuestsWorld(told: Int, turnedFor: UInt) -> Landscape {
        Landscape(interface: told) ?? Landscape(mask: turnedFor) ?? .right
    }

    /// Which landscape a picture the app shipped was drawn for: its launch
    /// image, and a picture its main nib hangs straight on its window.
    ///
    /// iOS showed an iPhone app's launch image on the glass as the file is,
    /// a portrait file whatever the app, with the device already held the way
    /// the app starts -- so a landscape app's artwork lies in the file a
    /// quarter round for the one landscape its plist starts it in (`launch`:
    /// +launchOrientationFor:), and is never turned for another. The guest's
    /// own word that turned the host (`stated`) goes first, for the picture
    /// in a window: an app that turns itself to a landscape is held that way
    /// from then on. Then the plist's; then the landscape the guest is told
    /// (`told`), for an app whose plist starts it upright; then LandscapeRight.
    static func ofTheAppsArtwork(launch: Int, stated: UInt = 0, told: Int = 0) -> Landscape {
        Landscape(mask: stated) ?? Landscape(interface: launch)
            ?? Landscape(interface: told) ?? .right
    }
}
