import CoreGraphics

/// Whether the host's status bar is shown over a running guest, and where a
/// guest the display's own shape is placed.
///
/// A device of the era drew its status bar over the top twenty points of the
/// app's own screen. An app that hid it drew there itself; one that showed it
/// had its root view laid out below it, at the application frame, and the bar
/// sat over the band that left. So a guest whose screen is the display's
/// shape -- an iPad app on an iPad of the same proportions, a 4-inch phone app
/// on a phone of 16:9 -- is placed as it was on its device: over all of the
/// display the system does not keep, the status bar's band included, at the
/// scale that fills it. The host's bar is then the guest's own. Hidden where
/// the guest hides its bar, and laid over the band the guest's would have
/// covered where it shows it. The picture does not move when the guest
/// changes its mind; only the bar comes and goes.
///
/// Only where the host's bar fits in that band as it is drawn: twenty of the
/// guest's points at the picture's scale, against the height of the host's
/// bar. Where it does not, a guest that shows its bar is placed below the
/// host's, as every guest was. A guest that hides its bar has the band
/// whatever its height, because the host's bar is not there.
///
/// The band is along the display's top edge for every guest that passes the
/// shape test, which is where the host's bar is. A guest that turns itself
/// drew its bar along the top of the interface it set -- its landscape, which
/// is a long side of its upright screen -- and the window's quarter turn puts
/// that side at the top of the scene, the turn being chosen so that the
/// guest's world stands upright on the glass; a guest whose screen follows its
/// orientation has its top where its window's is. So `turned` says only how
/// the guest's screen lies on the display, which is what its shape and its
/// scale are measured by.
///
/// A guest that is not the display's shape has margins round its picture
/// anyway, and is placed as it always was, under a bar that is shown: an
/// iPhone app on an iPad, a phone app on a phone with a sensor housing, and
/// every guest fitted to the 3:2 frame. So is every guest when
/// IOS32_HOST_STATUS_BAR=shown (`kept`).
///
/// Where the host's bar is laid over the guest's band it looks as the guest's
/// own did -- see look -- with an opaque band under it for a guest built
/// before iOS 7, whose bar was opaque and above its content.
///
/// Nothing here reads the safe area to decide whether the bar is hidden. The
/// bar is part of the safe area, so a decision that read it would change its
/// own input. The room reads it, and does not change with the bar either: the
/// bar's band is given back to it whether the bar is there or not.
///
/// Pure, and needs nothing but CoreGraphics, so that a check can compile it
/// for the Mac with a table of its own (tests/checks/launcher.py,
/// check_the_display_shape_gate). GuestTransition asks it with the scene, the
/// runtime's answers and the switch.
enum HostStatusBar {
    /// How far the two shapes may differ and still be one: a hundredth of the
    /// display's proportion. A 4-inch phone's 320x568 against a 16:9 phone's
    /// 375x667 is two thousandths apart and fills it to within a point and a
    /// half; an iPad's 768x1024 against an 11-inch iPad's 834x1194 is seven
    /// hundredths apart and leaves a band of forty points.
    static let shapeSlack: CGFloat = 0.01

    /// The status bar of every device these guests were written for, in that
    /// device's points: an iPhone's and an iPad's alike.
    static let guestsBar: CGFloat = 20

    /// The edges the system keeps, as UIKit's safe area has them.
    struct Insets: Equatable {
        var top: CGFloat
        var left: CGFloat
        var bottom: CGFloat
        var right: CGFloat
    }

    /// Where a guest goes, and whether the host's bar is hidden over it.
    struct Room: Equatable {
        /// The rectangle the picture is fitted into, in the scene's
        /// coordinates: the safe area with the status bar's band given back.
        /// Nil for the rule every other guest is placed by.
        var rect: CGRect?
        /// Whether the host's status bar is hidden. The same answer `hides`
        /// gives for the same guest.
        var barHidden: Bool
        /// Whether the guest is the display's shape, which is the whole of
        /// what this is about.
        var displaysShape: Bool
        /// Whether the guest shows its bar on a display whose bar is taller
        /// than the guest's own was drawn, which is why it has no `rect`.
        var barTooTall = false

        /// Whether the host's bar is laid over the band the guest's own bar
        /// covered: the one case `look` is for.
        var barOverTheGuest: Bool { displaysShape && rect != nil && !barHidden }
    }

    /// What is drawn under the host's bar where it is laid over a guest's
    /// band. See look.
    enum Band: Equatable {
        /// Nothing: the guest's own picture is under the bar, as it was.
        case none
        /// An opaque band the era's black bar was.
        case black
        /// The era's black translucent bar, over content laid out under it.
        case translucentBlack
        /// An opaque band the era's grey bar was.
        case grey
    }

    /// How the host's bar looks over a guest that shows its own: what is
    /// drawn under it, and whether its text is light.
    struct Look: Equatable {
        var band: Band
        var lightText: Bool
    }

    /// The era's look for the guest's bar, so that the host's bar laid over
    /// the band the guest's covered is the bar the guest was drawn under.
    ///
    /// Before iOS 7 the bar was its own band: black with light text on every
    /// iPad and for a guest whose style is BlackOpaque (2), black and half
    /// see-through over content laid out under it for BlackTranslucent (1),
    /// and grey with dark text otherwise. From iOS 7 the bar was its text
    /// alone over the app's own picture: light for a style that says light
    /// content (1, which BlackTranslucent became) or black, dark otherwise.
    /// `behindBars` is whether the guest was built against iOS 7 or later,
    /// `pad` whether it runs as an iPad, `style` its UIStatusBarStyle number.
    static func look(behindBars: Bool, pad: Bool, style: Int) -> Look {
        let black = style == 1 || style == 2
        if behindBars { return Look(band: .none, lightText: black) }
        if pad || style == 2 { return Look(band: .black, lightText: true) }
        if style == 1 { return Look(band: .translucentBlack, lightText: true) }
        return Look(band: .grey, lightText: false)
    }

    /// How far down the display the era's band reaches: the guest's own bar
    /// as the picture draws it -- twenty of the guest's points at the
    /// picture's scale, from the picture's top -- and never short of the
    /// host's bar, which lies over it. `pictureTop` is where the guest's
    /// picture starts on the display, `scale` the picture's scale.
    static func eraBandHeight(pictureTop: CGFloat, scale: CGFloat, hostBar: CGFloat) -> CGFloat {
        max(pictureTop + guestsBar * scale, hostBar)
    }

    /// The guest's screen the way round it lies on the display: the sides
    /// swapped for a guest whose window is turned.
    static func extent(_ guest: CGSize, turned: Bool) -> CGSize {
        turned ? CGSize(width: guest.height, height: guest.width) : guest
    }

    /// Whether the guest's screen, lying as it does, is the display's shape.
    ///
    /// The whole of the scene, not its safe area: a status bar shown or hidden
    /// changes the one and not the other, and a decision about the bar must
    /// not be moved by the bar.
    static func isTheDisplaysShape(_ guest: CGSize, turned: Bool, display: CGSize) -> Bool {
        let e = extent(guest, turned: turned)
        guard e.width > 0, e.height > 0, display.width > 0, display.height > 0 else { return false }
        let mine = e.width / e.height, its = display.width / display.height
        return abs(mine - its) <= its * shapeSlack
    }

    /// Whether the host's bar follows the guest's at all: the guest is the
    /// display's shape, fitted to the display, and the bar is not kept. The
    /// shape alone, never the guest's word nor the bar's state, so that what
    /// it decides -- whether the guest is asked about its bar -- cannot feed
    /// back into it. Where it is false the bar is shown and the guest is asked
    /// nothing; see ios32::hostBarFollowsTheGuest.
    static func follows(guest: CGSize, turned: Bool, display: CGSize, automaticFit: Bool,
                        kept: Bool) -> Bool {
        !kept && automaticFit && guest.width > 0 && guest.height > 0
            && isTheDisplaysShape(guest, turned: turned, display: display)
    }

    /// Why the host's bar is shown over the guest, or nil where it is hidden.
    ///
    /// `automaticFit` is whether the picture is fitted to the display rather
    /// than to the 3:2 frame, which leaves margins whatever the guest's shape.
    static func whyShown(guest: CGSize, turned: Bool, display: CGSize, guestShowsItsBar: Bool,
                         automaticFit: Bool, kept: Bool) -> String? {
        if kept { return "IOS32_HOST_STATUS_BAR=shown" }
        guard guest.width > 0, guest.height > 0 else { return "no guest" }
        if !automaticFit { return "the picture is fitted to the 3:2 frame" }
        if !isTheDisplaysShape(guest, turned: turned, display: display) {
            return "the guest's screen is not the display's shape"
        }
        if guestShowsItsBar { return "the guest shows its own" }
        return nil
    }

    /// Whether the host's bar is hidden over the guest: only for a guest the
    /// display's shape that hides its own bar now.
    static func hides(guest: CGSize, turned: Bool, display: CGSize, guestShowsItsBar: Bool,
                      automaticFit: Bool, kept: Bool) -> Bool {
        whyShown(guest: guest, turned: turned, display: display, guestShowsItsBar: guestShowsItsBar,
                 automaticFit: automaticFit, kept: kept) == nil
    }

    /// Where a guest the display's shape goes.
    ///
    /// The safe area, `insets` from the edges of `display`, reaching up over
    /// the status bar's band: `band` above its top, and never past the
    /// display's edge. So an inset that is not the bar's still counts -- a
    /// home indicator, a sensor housing -- and the room is the same rectangle
    /// with the bar shown and with it hidden: shown, the safe area starts
    /// below the bar and the band is given back; hidden, it starts at the top
    /// and there is nothing to give. `band` is the bar's height as it is
    /// when it is shown, which the caller keeps while the bar is away: it
    /// fades, and the safe area follows it a moment later, so the height the
    /// bar has at that moment is not the inset it is leaving.
    ///
    /// The room for a guest that shows its bar is this only while the host's
    /// bar fits in the band the guest's own covered, at the scale the picture
    /// is drawn at in it.
    static func room(insets: Insets, band: CGFloat, guest: CGSize, turned: Bool,
                     display: CGSize, guestShowsItsBar: Bool, automaticFit: Bool,
                     kept: Bool) -> Room {
        let hidden = hides(guest: guest, turned: turned, display: display,
                           guestShowsItsBar: guestShowsItsBar, automaticFit: automaticFit, kept: kept)
        guard !kept, automaticFit, isTheDisplaysShape(guest, turned: turned, display: display)
        else { return Room(rect: nil, barHidden: hidden, displaysShape: false) }
        let top = max(insets.top - max(band, 0), 0)
        let device = CGRect(x: insets.left, y: top,
                            width: max(display.width - insets.left - insets.right, 0),
                            height: max(display.height - insets.bottom - top, 0))
        guard device.width > 0, device.height > 0
        else { return Room(rect: nil, barHidden: hidden, displaysShape: true) }
        if hidden { return Room(rect: device, barHidden: true, displaysShape: true) }
        let e = extent(guest, turned: turned)
        let k = min(device.width / e.width, device.height / e.height)
        // A hundredth of a point of slack, for a bar of twenty over a picture
        // drawn at exactly one.
        let fits = band <= guestsBar * k + 0.01
        return Room(rect: fits ? device : nil, barHidden: false, displaysShape: true,
                    barTooTall: !fits)
    }
}
