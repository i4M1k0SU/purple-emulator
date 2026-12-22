import SwiftUI
import UIKit

/// Which home screen the grid is drawn after.
///
/// The apps these are were made for one of two screens, and they look like it.
/// An icon of 2010 was drawn to be cut by a small circular corner and given a
/// gloss on top. The same artwork in a modern squircle, with no gloss, at a
/// modern pitch, reads as somebody else's picture of it. So the grid follows
/// the screen the apps knew, and the other one stays here as a choice.
///
/// More than two is expected. iOS 7 changed every part of this, and the screen
/// that era's apps were made for is a third style with its own metrics. That is
/// why each style is a case with all of its numbers and every view asks it,
/// instead of being an `if classic` scattered through LauncherView.
///
/// Raw values are stored in defaults (see LauncherModel.homeStyle), so a case
/// keeps its number for ever. A new style takes the next one.
enum HomeStyle: Int, CaseIterable, Identifiable {
    /// iPhone OS 3 to iOS 6: 57-point icons on a 76-point pitch, circular
    /// corners, gloss, white bold names with a shadow, over a wallpaper.
    /// Measured from an iPhone 4 on iOS 5.
    case classic = 0
    /// iOS 26: 64-point icons on a 90-point pitch, continuous corners, no
    /// gloss, names in the system's caption face. What the grid was first
    /// drawn after.
    case modern = 1

    var id: Int { rawValue }

    /// The style the grid is drawn in until somebody chooses another.
    static let standard: HomeStyle = .classic
}

/// One style laid out across one width: every number a tile is drawn with.
///
/// Worked out once per pass of the grid and handed down through the
/// environment, so the icon, its press, its progress ring and the badges on it
/// all agree on one side and one corner.
struct HomeLook {
    let style: HomeStyle
    /// The icon's side, in points.
    let icon: CGFloat
    /// How wide one column is, icon and air together.
    let cell: CGFloat
    /// The margin at each side of the grid.
    let margin: CGFloat
    /// From the bottom of one row's names to the top of the next row's icons.
    let rowSpacing: CGFloat
    /// From the bottom of an icon to the top of its name.
    let labelGap: CGFloat
    /// How far the badges on an icon's top corners reach above it, rims and
    /// shadows included. The tile starts at the icon's top edge, so this much
    /// of a badge is outside it; see AppTile for where that matters.
    let badgeReach: CGFloat
    /// How many icons go across.
    let columns: Int
    /// How much the style's own numbers were scaled by to fill this width.
    let scale: CGFloat

    /// `width` is the whole width the grid is laid out in, margins included. A
    /// width that is not a number yet is the first pass, before there is any
    /// geometry; the phone's answer is the one used then, and the pass after
    /// it has the real width.
    init(style: HomeStyle, width: CGFloat) {
        self.style = style
        let known = width.isFinite && width > 0
        switch style {
        case .classic:
            // The iPhone 4 on iOS 5, in points: a 320-point screen, four
            // columns 76 points apart with 8 to spare at each side, a 57-point
            // icon, and rows 88 points apart -- the icon, a 3.5-point gap, a
            // 13-point line of name and 14.5 points of air.
            //
            // The gap is measured off a screenshot of the phone rather than
            // guessed: the capitals of a name start 6 points under the icon
            // and its baseline is 13.5 under it. A 2-point gap put the
            // capitals 4.4 under it, which read as the name touching the
            // icon. The air under the name gave up what the gap took, so a
            // row is still 88.
            //
            // Scaled to the width, the way the whole screen would be if the
            // phone were simply bigger. Capped, because a tablet is not a
            // giant phone: past 440 points across, the icons stay at the size
            // a large phone gives them and more of them go across instead.
            // The iPhone 18 Pro is 402 points across, so 1.256: a 72-point
            // icon on a 95-point pitch.
            let scale = known ? min(max(width, 320), 440) / 320 : 402.0 / 320
            self.scale = scale
            icon = 57 * scale
            cell = 76 * scale
            margin = 8 * scale
            labelGap = 3.5 * scale
            rowSpacing = 14.5 * scale
            // The delete badge's reach, the farther of the two: 0.3 of its
            // 26 points out, its rim and the top of its shadow -- 9.7 in all.
            badgeReach = 10 * scale
            columns = known ? max(4, Int((width - 2 * margin) / cell)) : 4
        case .modern:
            // Measured on the simulator, iPhone 17e, iOS 26.5: a screenshot of
            // SpringBoard is 1170 pixels across at 3x -- 390 points -- and the
            // centres of the four icons in a row come out 90.0 points apart,
            // the first of them 60.0 in from the leading edge, around an icon
            // whose opaque square is 192 pixels: 64 points.
            //
            // Four on a phone held upright and as many as the glass will take
            // everywhere else. An iPhone 17 Pro leaves 370 points and takes
            // four; an 11-inch iPad leaves 802 and takes eight. On the
            // narrowest phones the division answers three, and three across a
            // phone is a list with pictures, so the floor is four.
            scale = 1
            icon = 64
            cell = 90
            margin = 16
            labelGap = 6
            rowSpacing = 22
            // The minus badge, pushed 6 out, and its symbol's own margin.
            badgeReach = 8
            columns = known ? max(4, Int((width - 2 * margin) / cell)) : 4
        }
    }

    /// What an icon outside the grid would be drawn with -- the modern style,
    /// at no particular width -- which nothing is, since the list of rows that
    /// was drawn with it went. An environment value has to have something to
    /// answer where nobody set it.
    static let fallback = HomeLook(style: .modern, width: 0)

    /// The corner an icon of `side` is cut to.
    ///
    /// Classic is the iOS 3-6 mask: a circular arc of 10 points on a 57-point
    /// icon. Modern is iOS's own continuous corner at its own ratio.
    func radius(_ side: CGFloat) -> CGFloat {
        switch style {
        case .classic: return side * 10 / 57
        case .modern: return side * 0.225
        }
    }

    /// Circular arcs before iOS 7, the continuous curve after it.
    var corners: RoundedCornerStyle {
        style == .classic ? .circular : .continuous
    }

    /// The shape an icon of `side` is, for everything drawn on top of one.
    func shape(_ side: CGFloat) -> RoundedRectangle {
        RoundedRectangle(cornerRadius: radius(side), style: corners)
    }

    /// Whether this style puts the gloss on an icon that has not asked to go
    /// without. See ClassicGloss.
    var glosses: Bool { style == .classic }

    /// Whether icons shake while the screen is being edited, the way they did
    /// until iOS 7.
    var jiggles: Bool { style == .classic }
}

private struct HomeLookKey: EnvironmentKey {
    static let defaultValue = HomeLook.fallback
}

extension EnvironmentValues {
    /// The style and the numbers the icons here are drawn with.
    var homeLook: HomeLook {
        get { self[HomeLookKey.self] }
        set { self[HomeLookKey.self] = newValue }
    }
}

/// The picture behind the grid.
///
/// Classic draws a wallpaper, because the names under its icons are white with
/// a shadow and were never meant to sit on a white page. Not Apple's own
/// picture: a plain blue-grey wash with the light from the top. That is what
/// most of that era's wallpapers came to behind a row of icons, and it is
/// dark enough at the bottom for white names to read anywhere.
///
/// Darker in dark mode, though the springboard's wallpaper never followed an
/// appearance: the screen's title and its two buttons sit on the top of it,
/// and they do follow one. Light at the top for black letters, dark at the top
/// for white ones.
///
/// Modern draws nothing and leaves the system's background, which is what the
/// grid had before there were styles.
struct HomeWallpaper: View {
    let style: HomeStyle
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        switch style {
        case .classic:
            let light = scheme == .light
            ZStack {
                LinearGradient(colors: light
                                   ? [Color(red: 0.66, green: 0.73, blue: 0.77),
                                      Color(red: 0.34, green: 0.40, blue: 0.45)]
                                   : [Color(red: 0.27, green: 0.32, blue: 0.37),
                                      Color(red: 0.09, green: 0.11, blue: 0.14)],
                               startPoint: .top, endPoint: .bottom)
                RadialGradient(colors: [Color.white.opacity(0.28), .clear],
                               center: UnitPoint(x: 0.5, y: 0.08),
                               startRadius: 0, endRadius: 420)
            }
            .ignoresSafeArea()
        case .modern:
            EmptyView()
        }
    }
}

/// The shine iOS put over every icon until iOS 7.
///
/// SpringBoard drew it, not the artwork: an app shipped a flat square and got
/// the gloss on top unless its Info.plist said UIPrerenderedIcon, which is
/// what an app that had drawn its own shine asked for. So it is drawn here,
/// and left off the same icons iOS left it off -- see AppArtwork.prerendered.
///
/// The shape is the one everybody remembers: the top half lit, its lower edge
/// the bottom of a wide ellipse, so the light bows downwards in the middle and
/// the corners stay dark.
struct ClassicGloss: View {
    let side: CGFloat

    var body: some View {
        Ellipse()
            .fill(LinearGradient(colors: [Color.white.opacity(0.55),
                                          Color.white.opacity(0.12)],
                                 startPoint: .top, endPoint: .bottom))
            .frame(width: side * 1.9, height: side * 1.1)
            .offset(y: -side * 0.34)
            .frame(width: side, height: side)
            .allowsHitTesting(false)
    }
}

/// The mark an app nobody has run yet carries, in the icon's top right corner.
///
/// Where iOS put every badge, and in the shape of the one the classic screen
/// put there: a glossy disc with a white rim and a shadow, blue rather than
/// red because it is news rather than a count. The modern style gets the flat
/// blue dot its own home screen uses for an app that has just arrived.
struct NewBadge: View {
    let look: HomeLook

    var body: some View {
        switch look.style {
        case .classic:
            // The era's red badge, measured off a screenshot of an iPhone 4
            // on iOS 5 beside a 57-point icon: 22.5 points across with its
            // rim, a white rim of 1.75, its centre 3.9 points in from the
            // icon's top and right edges. In those points, scaled with the
            // icon. The first drawing was 23.9 across with a rim of 2.2 --
            // close enough to pass a glance and big enough to be noticed on a
            // grid where every new app wears one.
            let u = look.icon / 57
            let d = 22.5 * u
            let rim = 1.75 * u
            let inset = 3.9 * u
            Circle()
                .fill(LinearGradient(colors: [Color(red: 0.36, green: 0.62, blue: 1.0),
                                              Color(red: 0.05, green: 0.33, blue: 0.86)],
                                     startPoint: .top, endPoint: .bottom))
                .frame(width: d, height: d)
                .overlay {
                    // The badge's own gloss: the top half lit, like the icon's,
                    // its lower edge the bottom of a wide ellipse.
                    Ellipse()
                        .fill(LinearGradient(colors: [Color.white.opacity(0.85),
                                                      Color.white.opacity(0.2)],
                                             startPoint: .top, endPoint: .bottom))
                        .frame(width: d * 1.3, height: d * 0.75)
                        .offset(y: -d * 0.3)
                }
                .clipShape(Circle())
                // Inside the circle, so `d` is the whole badge, rim and all.
                .overlay(Circle().strokeBorder(Color.white, lineWidth: rim))
                .shadow(color: .black.opacity(0.5), radius: d * 0.08, y: d * 0.06)
                .offset(x: d / 2 - inset, y: -(d / 2 - inset))
        case .modern:
            Circle()
                .fill(Color.accentColor)
                .overlay(Circle().stroke(Color(uiColor: .systemBackground), lineWidth: 2))
                .frame(width: 14, height: 14)
                .offset(x: 4, y: -4)
        }
    }
}

/// The badge that takes an app away while the screen is being edited, in the
/// icon's top left corner.
///
/// Classic is the black disc with a white rim and a white cross that every
/// shaking icon wore until iOS 7. Modern is the minus in a circle iOS draws
/// today.
struct DeleteBadge: View {
    let look: HomeLook

    var body: some View {
        switch look.style {
        case .classic:
            let d = look.icon * 0.46
            Circle()
                .fill(Color.black.opacity(0.85))
                .overlay(Circle().stroke(Color.white, lineWidth: max(2, d * 0.1)))
                .overlay(Image(systemName: "xmark")
                    .font(.system(size: d * 0.42, weight: .bold))
                    .foregroundStyle(.white))
                .frame(width: d, height: d)
                .shadow(color: .black.opacity(0.5), radius: d * 0.08, y: d * 0.06)
                .offset(x: -d * 0.3, y: -d * 0.3)
        case .modern:
            Image(systemName: "minus.circle.fill")
                .font(.system(size: 22))
                .symbolRenderingMode(.palette)
                .foregroundStyle(.white, Color.black.opacity(0.65))
                .offset(x: -6, y: -6)
        }
    }
}

/// An app's name under its icon, in the style's own lettering.
///
/// Classic is the springboard's: white Helvetica Bold with a dark shadow under
/// it, so it reads on any wallpaper. Modern is the system caption face in the
/// page's own colour.
struct HomeLabel: ViewModifier {
    let look: HomeLook

    func body(content: Content) -> some View {
        switch look.style {
        case .classic:
            content
                .font(.custom("Helvetica-Bold", size: 11 * look.scale))
                .foregroundStyle(.white)
                .shadow(color: .black.opacity(0.75), radius: 1, y: 1)
        case .modern:
            content
                .font(.caption2)
        }
    }
}
