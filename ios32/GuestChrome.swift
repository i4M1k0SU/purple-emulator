import SwiftUI
import UIKit.UIGestureRecognizerSubclass

/// The controls the launcher keeps over a running guest.
///
/// A strip inside the safe area is kept for them -- across the top when the
/// display is upright, down the trailing edge when it is turned -- and the
/// guest is given all of the safe area that is left and none of what is
/// outside it. So the way out is not over the picture and never where a
/// system gesture begins, and it does not have to be hunted for: it is in the
/// same corner of a strip that has nothing else in it.
///
/// Except where the strip would cost the picture its size: a guest that is the
/// display's own shape -- an iPad app on an iPad -- or one told the safe area
/// by "Use the whole screen" is given the whole safe area, and the way out sits over
/// its picture, half lit, taking no tap and pressed by a hold. See
/// GuestTransition.controlsOverlap and GuestHoldToLeave. Only where the
/// picture is under it, though: one held by the display's height on a display
/// wider than it -- a phone app on the open Duo, or on a tablet -- leaves the
/// corner black, and the way out is there, lit and pressed by a tap, as in
/// its strip; and it is never across the picture's edge. See WayOutPlace.
/// A screen of the host's over the way out's place -- the camera a guest
/// opens, which goes up full screen in the bridge's dialogue window, under
/// the way out -- is something it is over as well, for as long as it is
/// there. See WayOutOverHostScreens.
///
/// And where iOS 27.1 puts a vertical bar beside the launcher -- the iPhone
/// Duo closed, or open and turned -- the way out is not drawn over the guest
/// at all: it is an item of the launcher's own toolbar, the ＋'s, and the
/// system puts it in the bar's column, where nothing of the guest's or of
/// ours is over it. And so it is where the launcher's navigation bar takes
/// none of the room the picture is placed in -- the open Duo upright, where
/// the bar is in the row the status bar is in, above the safe area: the item
/// is at the end of that band across the top. See WayOutInTheBar.
///
/// The system information readout is the one thing allowed out of the strip.
/// Turned, the strip is exactly as wide as the way out and the readout's three
/// lines overhang it onto the guest's picture. It answers no touch, so what
/// that costs is forty-four points of a corner of the picture behind a readout
/// somebody asked to see -- against a strip that wide taken from every
/// landscape app whether they asked or not. See GuestTransition.bandDown.
///
/// It lives in a window of its own rather than in this SwiftUI hierarchy
/// because the guest's window sits above the launcher's: the guest is a whole
/// UIKit app that made its own key window, and nothing drawn beneath it can
/// be seen or tapped.
struct GuestChrome: ViewModifier {
    @ObservedObject var model: LauncherModel

    func body(content: Content) -> some View {
        content
            .onChange(of: model.running?.identifier) { _ in sync() }
            .onAppear { sync() }
            // Where the guest's windows are placed: the push runs before the
            // guest is made, so it measures none of them, and each one is met
            // here as it comes up instead. See fitNewWindows. Both
            // notifications, because a guest that shows a window and one that
            // takes the key away from the game are the same event from two
            // sides and neither implies the other.
            .onReceive(NotificationCenter.default.publisher(
                for: UIWindow.didBecomeVisibleNotification)) { _ in fitLate() }
            .onReceive(NotificationCenter.default.publisher(
                for: UIWindow.didBecomeKeyNotification)) { _ in fitLate() }
    }

    private func fitLate() {
        guard model.running != nil else { return }
        GuestTransition.fitNewWindows(mayResize: !model.starting)
        // The same errand for what is *inside* the guest's windows, and here
        // for the coverage rather than for this window: settleGuestBars runs
        // twice around the boot and then never again, so a bar the guest made
        // afterwards stays translucent -- and a window coming up is one of the
        // few moments the launcher still hears about while a guest owns the
        // screen. The keyboard's own window is enough to bring us through.
        GuestTransition.settleGuestBars()
    }

    private func sync() {
        if let app = model.running {
            // The readout reaches the bar here rather than only at the moment
            // it is changed, because a person can set it while no guest is
            // running and the answer has to survive to the next one.
            GuestChromeWindow.shared.setSystemInfoShown(model.showSystemInfo)
            // Named, because the question the way out asks is about this app
            // and there is nothing else on the screen that says which one it
            // is: the strip carries no title, and the picture below it is
            // whatever the app happens to be showing.
            GuestChromeWindow.shared.show(named: app.title,
                                          onStop: { model.stop() },
                                          onRestart: { model.restart() },
                                          onConvertAgain: { model.restart(convertingAgain: true) })
        } else {
            GuestChromeWindow.shared.hide()
        }
    }
}

extension View {
    func guestChrome(model: LauncherModel) -> some View {
        modifier(GuestChrome(model: model))
    }

    /// The way out as an item of the launcher's own toolbar, where the
    /// system puts a vertical bar or the navigation bar beside the status
    /// bar. See WayOutBarItem.
    func wayOutBarItem(title: String?) -> some View {
        modifier(WayOutBarItem(controls: GuestChromeWindow.shared.controls, title: title))
    }
}

/// The black the launcher lays over its own window behind a running guest:
/// over everything of the launcher's, its bars with the rest -- the list, the
/// title, Edit and the tab bar are under it -- edge to edge.
///
/// Except the bar the way out is an item of (GuestControls.inTheBar): the
/// column of iOS 27.1's vertical bar, or the band across the top the
/// launcher's navigation bar shares with the status bar. The black stops at
/// that edge of the safe area, and the column or the band is the system's to
/// draw -- the status bar and the way out's item over the black the
/// launcher's content is under it (WayOutBarItem). Nothing is cut round the
/// item, so nothing of it is cut off: the column is the whole height of the
/// window and the band its whole width, as deep as the system made them, and
/// a Liquid Glass button grows inside it when it is pressed.
///
/// Its own view, observing the controls, so that a change of theirs draws
/// this and not the launcher's whole view. Inside a reader because the way it
/// arrives has an origin -- see LauncherView, which hands the transition in.
struct GuestBackdrop: View {
    @ObservedObject var controls: GuestControls
    let running: Bool
    let arrival: (CGRect) -> AnyTransition

    var body: some View {
        GeometryReader { room in
            if running {
                Color.black
                    .transition(arrival(room.frame(in: .global)))
            }
        }
        .ignoresSafeArea(.all, edges: Self.edges(controls.inTheBar))
    }

    /// The edges the black reaches past the safe area to: all four, and
    /// where a bar holds the way out, the three that are not the bar's.
    static func edges(_ bar: WayOutInTheBar.Bar?) -> Edge.Set {
        switch bar {
        case .column(.leading)?: return [.top, .bottom, .trailing]
        case .column(.trailing)?: return [.top, .bottom, .leading]
        case .band?: return [.bottom, .leading, .trailing]
        case nil: return .all
        }
    }
}

/// The way out as an item of the launcher's own toolbar: the ＋'s placement
/// and the ＋'s make, a button labelled with a picture, which SwiftUI lets into
/// a vertical bar ("Image items support both axes", ToolbarItemAxisBehavior)
/// and puts at the trailing end of a navigation bar. Where in the bar is the
/// system's to say.
///
/// Put on the content of each of the launcher's NavigationStacks, the grid's
/// and Settings', so that the item is in the bar of whichever tab is up, and
/// offered only while the way out is the bar's (GuestControls.inTheBar): from
/// the moment the overlay goes up, which is before the push, so the item is
/// where it stays from the first frame of the session. A tap on it asks the
/// question, which the window over the guest puts up (GuestChromeOverlay).
///
/// With it, black over the launcher's content in the bar's column or band
/// and nowhere else, under the bar, so that the item is over black as the
/// rest of the margin is (GuestBackdrop leaves the column or the band to the
/// system). Nowhere else, because while the push plays the list beside it is
/// still in sight and the backdrop is on its way over it.
///
/// Beside a vertical bar nothing of the navigation bar is touched: its title
/// and Edit are not in the column, and are under the backdrop with the rest,
/// and the title keeps its shape, which SwiftUI does not give back as it was
/// once a large title has been made inline. In the band across the top the
/// title and Edit are in the bar with the item, beside the black and not
/// under it, so for as long as the band is the way out's the title says
/// nothing (LauncherTitle) and Edit and the ＋ are not offered
/// (LauncherBarItem): the band shows the status bar and the way out and
/// nothing of the launcher's.
struct WayOutBarItem: ViewModifier {
    @ObservedObject var controls: GuestControls
    let title: String?

    func body(content: Content) -> some View {
        content
            .overlay {
                if let bar = controls.inTheBar {
                    WayOutBarGround(bar: bar).allowsHitTesting(false)
                }
            }
            .toolbar {
                if controls.inTheBar != nil {
                    ToolbarItem(placement: .navigationBarTrailing) {
                        Button { controls.asking = true } label: {
                            Label("Stop", systemImage: "xmark")
                        }
                        .accessibilityLabel(Text("Stop %@".localised(title ?? "")))
                    }
                }
            }
    }
}

extension View {
    /// The title of one of the launcher's stacks, which says nothing while
    /// the way out is an item of the band across the top. See LauncherTitle.
    func launcherTitle(_ title: LocalizedStringKey) -> some View {
        modifier(LauncherTitle(controls: GuestChromeWindow.shared.controls, title: title))
    }
}

/// The title of one of the launcher's NavigationStacks -- Apps, Settings -- as
/// it is, except while the way out is an item of the band across the top
/// (GuestControls.inTheBar is .band): there the title is in the bar with the
/// item, beside the status bar over the launcher's black, and it is empty,
/// so that the band shows the way out and nothing of the launcher's. See
/// WayOutBarItem.
///
/// The words and nothing else: the title is the same title, the bar keeps
/// its height and a large title stays a large one -- SwiftUI does not give a
/// large title back as it was once it has been made inline -- and the words
/// are back where they were once the band is not the way out's. In the band
/// the large title is below the row of items, inside the safe area (82 to
/// 134.67 on the open Duo), under the launcher's black, and empty there
/// besides; an inline title is in the row beside the item. The title is
/// emptied rather than taken out of the bar: toolbar(removing: .title) left a
/// navigation bar's title where it was on Mac Catalyst's UIKit, and a title
/// set further out than this one does not reach the bar, since the one
/// nearest the content is the one the bar shows. Its own modifier,
/// observing the controls, as GuestBackdrop is a view of its own: a change
/// of theirs draws the title and not the launcher's whole view.
struct LauncherTitle: ViewModifier {
    @ObservedObject var controls: GuestControls
    let title: LocalizedStringKey

    func body(content: Content) -> some View {
        content.navigationTitle(controls.inTheBar == .band ? Text(verbatim: "") : Text(title))
    }
}

/// One of the launcher's own items of a stack's bar -- Edit and the ＋ -- as
/// it is, except while the way out is an item of the band across the top
/// (GuestControls.inTheBar is .band): there the bar is beside the status bar
/// over the launcher's black, and the item is not offered, so that the band
/// shows the way out and nothing of the launcher's. See WayOutBarItem.
///
/// Toolbar content of its own, observing the controls, so that the answer
/// reaches the bar and does not draw the launcher's whole view again, as
/// GuestBackdrop is a view of its own for. Everywhere else the item is the
/// ToolbarItem it was: beside a vertical bar Edit is not in the column and
/// is under the black.
struct LauncherBarItem<Content: View>: ToolbarContent {
    @ObservedObject var controls: GuestControls
    let placement: ToolbarItemPlacement
    @ViewBuilder let content: () -> Content

    @ToolbarContentBuilder
    var body: some ToolbarContent {
        if controls.inTheBar != .band {
            ToolbarItem(placement: placement, content: content)
        }
    }
}

/// Black in the safe area's inset the bar the way out is in has, under the
/// bar: on one side, the whole height of the window, for a vertical bar's
/// column; across the top, the whole width, for the band the navigation bar
/// shares with the status bar.
private struct WayOutBarGround: View {
    let bar: WayOutInTheBar.Bar

    var body: some View {
        GeometryReader { g in
            switch bar {
            case .column(let edge):
                let inset = edge == .leading ? g.safeAreaInsets.leading : g.safeAreaInsets.trailing
                HStack(spacing: 0) {
                    if edge == .trailing { Color.clear }
                    Color.black.frame(width: max(inset, 0))
                    if edge == .leading { Color.clear }
                }
                .ignoresSafeArea()
            case .band:
                VStack(spacing: 0) {
                    Color.black.frame(height: max(g.safeAreaInsets.top, 0))
                    Color.clear
                }
                .ignoresSafeArea()
            }
        }
    }
}

extension UIWindowScene {
    /// The size a window covering this scene has: the part of the display the
    /// launcher is given, the way round the interface is.
    ///
    /// The scene's coordinate space and not its screen. The two are the same
    /// on a phone, which is why the screen was asked for years without a
    /// difference, and they are not on a tablet in Split View or Stage
    /// Manager: there the scene is a window narrower than the screen it is on,
    /// and everything measured against the screen -- the overlay's frame, the
    /// safe area's search for a window of that size, the middle of the glass a
    /// picture is centred on -- reached past the edge the person sees into the
    /// app beside this one. The screen only where the scene has no extent yet.
    /// ios32::hostSceneSize (objc_bridge.h) is the same answer for the bridge.
    var windowSize: CGSize {
        let own = coordinateSpace.bounds.size
        return own.width > 0 && own.height > 0 ? own : screen.bounds.size
    }
}

/// What the running guest is costing, three numbers of it: the frames it
/// finishes in a second, the processor time this process uses, and the share
/// of the time the GPU spends on what this process handed it. What each one
/// is, exactly, is SystemInfoSample's to say (SystemInfo.swift).
///
/// Sampled rather than counted. The runtime keeps a running total of frames
/// at -presentRenderbuffer:, which both backends answer; the kernel keeps the
/// processor time of every thread this process has had; and the Metal
/// renderer adds up the time the GPU spent on each command buffer it
/// committed, while this is on the screen and not otherwise. This reads all
/// three twice a second and divides each by the same window. Twice a second
/// because that is a rate a person can read -- a number that changes sixty
/// times a second is a blur -- and because the whole instrument then costs
/// one timer tick, one atomic load, one getrusage and one uncontended lock
/// per half second, which is not a thing a frame budget can notice. The
/// alternative, updating a SwiftUI view per frame, would have been an
/// instrument that changed what it was measuring.
///
/// Nothing is sampled unless it is both asked for and over a guest: the timer
/// runs only while the setting is on and the overlay is up, and the renderer
/// is told to note the GPU's time only while the timer runs. With the setting
/// off a frame pays one relaxed load at each commit of a command buffer and
/// nothing else. See Ios32Runtime.setGpuTimeWanted.
///
/// The timer runs in the common modes: the guest holds the main thread for
/// most of every frame and the run loop is serviced from the bridge's pump, so
/// a timer in the default mode alone would fire in bursts or not at all.
@MainActor
final class SystemInfoReadout: ObservableObject {
    /// The numbers to draw, or nil when there is nothing to say yet: before
    /// the first whole window, and whenever nothing is being sampled.
    @Published private(set) var sample: SystemInfoSample?
    /// Whether the person has asked for it at all.
    @Published private(set) var shown = false

    /// Whether there is a guest on the screen to say it of.
    private var watching = false
    private var timer: Timer?
    private var lastFrames: UInt64 = 0
    private var lastProcessor: Double = 0
    /// On the clock that does not jump, which is also the one the GPU's
    /// intervals are told on.
    private var lastAt = ProcessInfo.processInfo.systemUptime

    func setShown(_ on: Bool) {
        shown = on
        settle()
    }

    /// A guest's overlay is up.
    func start() {
        watching = true
        settle()
    }

    /// ...and is down again.
    func stop() {
        watching = false
        settle()
    }

    /// The timer, and the renderer's measuring with it, for exactly as long
    /// as both are so.
    private func settle() {
        let sampling = shown && watching
        if sampling, timer == nil {
            lastFrames = Ios32Runtime.framesPresented()
            lastProcessor = SystemInfoMath.processorSeconds()
            lastAt = ProcessInfo.processInfo.systemUptime
            sample = nil
            Ios32Runtime.setGpuTimeWanted(true)
            let t = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.tick() }
            }
            RunLoop.main.add(t, forMode: .common)
            timer = t
        } else if !sampling, timer != nil {
            timer?.invalidate()
            timer = nil
            Ios32Runtime.setGpuTimeWanted(false)
            sample = nil
        }
    }

    private func tick() {
        let now = ProcessInfo.processInfo.systemUptime
        let frames = Ios32Runtime.framesPresented()
        let processor = SystemInfoMath.processorSeconds()
        // Taken on every tick, whether or not this one is drawn, so that what
        // the next one divides is the next window's alone.
        let gpu = Ios32Runtime.takeGpuSeconds()
        let window = now - lastAt
        defer {
            lastFrames = frames
            lastProcessor = processor
            lastAt = now
        }
        // A window too short to divide by, or a frame count that went
        // backwards -- a session that was restarted counts from nought again
        // -- says nothing this time and is the start of the next.
        guard window > 0.1, frames >= lastFrames, processor >= lastProcessor else { return }
        // Only where the guest is drawn through Metal, and no line at all
        // where it is not. See Ios32Runtime.gpuTimeIsMeasured.
        let measured = Ios32Runtime.gpuTimeIsMeasured()
        let next = SystemInfoSample(
            // A guest that never presents at all -- an app whose drawing is
            // all UIKit -- has no frame rate rather than one of 0, because
            // zero is a claim and "no frames have gone by" is not. Its
            // processor time is as real as anybody's.
            fps: frames == 0 ? nil : SystemInfoMath.rate(frames - lastFrames, over: window),
            cpu: SystemInfoMath.percent(processor - lastProcessor, over: window),
            gpu: measured ? SystemInfoMath.percent(gpu, over: window, limit: 100) : nil,
            gpuShown: measured)
        // Only when the drawn characters change, so three steady numbers cost
        // one comparison every half second and no redraw at all.
        //
        // And published from the main *queue* rather than from here.
        //
        // This timer is in the common modes because the run loop is serviced
        // from the bridge's pump -- which means it can fire inside a turn of
        // the run loop that this side took while a guest callback was running,
        // and a guest callback runs inside UIKit's update cycle. Setting a
        // @Published there mutates SwiftUI's state in the middle of SwiftUI's
        // own display-list walk. libdispatch does not drain the main queue
        // re-entrantly (see the note in Ios32WebView's evaluateJavaScript,
        // where that is measured), so a hop lands the change after the cycle
        // instead of inside it. A readout does not care about the few
        // milliseconds; SwiftUI's ViewCache cares a great deal.
        if next != sample {
            DispatchQueue.main.async { [weak self] in self?.publish(next) }
        }
    }

    /// The published half of `tick`, always from the queue and never from a
    /// nested turn of the run loop. Not after the sampling has stopped: a
    /// number that arrives then is of a guest that has gone.
    private func publish(_ next: SystemInfoSample) {
        guard timer != nil else { return }
        if next != sample { sample = next }
    }
}

/// A window that is only where its controls are.
///
/// This one is over the guest and the size of the screen, so anything it
/// claims is a touch the game does not get. It claims the way out, and while
/// the question that control asks is on the screen it claims everything --
/// the alert is presented inside this window, and a hit test that went on
/// letting all but one rectangle through would have handed the taps meant for
/// its buttons to the guest underneath.
///
/// Everything else goes straight through, and now that this window is the
/// front of the stack that includes what a guest raises. A dialogue of the
/// guest's is a full-screen window of the bridge's -- see Ios32HostWindow --
/// and it goes on taking every touch outside the forty points this claims,
/// because those are the ones this hit test refuses. What changed is only
/// that the way out is no longer among them. See ios32/host_windows.h. And
/// where a screen in it is over those forty points -- the camera, whose
/// switch is in that corner -- they are not claimed either: the way out is
/// pressed by a hold there, as over the guest's picture, and the screen has
/// its taps. See WayOutOverHostScreens.
final class GuestOverlayWindow: UIWindow {
    var claims: () -> [CGRect] = { [] }

    /// Only where something of ours is; everything else is the guest's.
    ///
    /// The rectangles are the window's own, and the window is not the display:
    /// for a guest that turns itself the scene is rotated, so this window's
    /// bounds are 874x402 with safe insets {0, 62, 20, 62} while the picture on
    /// the glass is upright. A tap on the control arrives here as {93, 33}.
    /// Both of those were measured rather than reasoned about, after a first
    /// version put the control's rectangle at x = 12 -- the padding SwiftUI
    /// applies is measured from the safe area, and in this orientation the
    /// leading safe inset is sixty-two points. The tap went to the game.
    ///
    /// -[UIHostingController view] cannot answer this instead: SwiftUI draws
    /// its whole content in one _UIHostingView and hit-tests inside it, so
    /// super.hitTest returns that same view for every point it wants and there
    /// is nothing to compare it against.
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard claims().contains(where: { $0.contains(point) }) else { return nil }
        return super.hitTest(point, with: event)
    }
}

/// A screen of the host's under the way out.
///
/// The way out is in front of every window, the bridge's dialogue window
/// included (ios32/host_windows.h), and the dialogue window is where the
/// host's own screens go up over a guest: the alert controller and the
/// stand-ins' alerts, the share sheet, the composers, and the screens of the
/// host's a guest presents -- the camera, the photo library, a document's
/// preview -- at the host's size, in the style each brings (docs/uikit.md, "A
/// screen of the host's the guest presents"). The camera comes up full
/// screen. It covers the strip the way out sits in as well as the guest's
/// picture, and its switch between the two cameras is at its top right,
/// under the cross. The way out was judged against the guest's picture
/// alone, so it stayed as it is in its strip -- lit, claimed by the window
/// over the guest, pressed by a tap -- and a tap meant for the switch asked
/// whether to quit.
///
/// So a screen there is something the way out is over, as the picture is:
/// where the view of a controller the dialogue window has up reaches the
/// control's rectangle, the way out is drawn at half strength, the window
/// over the guest lets a tap at it through to the screen, and the press is a
/// hold of two seconds, watched on the dialogue window as it is on the
/// guest's windows (GuestHoldToLeave), with VoiceOver's activation as well.
/// The way out goes back to what it was when the screen goes, or no longer
/// reaches it.
///
/// Whatever the screen is, by where it is: the camera, the photo library's
/// sheet where it reaches the corner, a composer or a share sheet whose top
/// does -- the composer's send button is at its top right -- and an alert
/// controller's action sheet, or a popover the guest pointed at that corner.
/// Each has controls of its own where it is, and a tap the way out took
/// would be one of them lost. Measured by the presented view's own
/// rectangle, and not by the dimming its presentation lays over the whole
/// window: a centred alert, whose dimming takes every touch but whose box is
/// in the middle, leaves the way out as it was -- lit and pressed by a tap,
/// which is the only way to leave an app whose alert cannot be answered (see
/// ios32/host_windows.h) -- and so does a sheet or a popover that does not
/// reach the corner. A screen on its way down is gone already, and so is what
/// it presented, as the dialogue window's own presenter counts them.
@MainActor
enum WayOutOverHostScreens {
    /// `IOS32_WAY_OUT_OVER_HOST_SCREENS=0` judges the way out by the guest's
    /// picture alone, as before, and puts no hold on the dialogue window.
    static let wanted = ProcessInfo.processInfo.environment["IOS32_WAY_OUT_OVER_HOST_SCREENS"] != "0"

    /// The bridge's dialogue windows in the scene the window over the guest
    /// is in -- one, kept per scene (Ios32HostPresenter) -- found by class,
    /// as the crawler finds it: it is the bridge's, and nothing of the
    /// launcher's names it.
    static func dialogueWindows(beside over: UIWindow) -> [UIWindow] {
        guard let kind = NSClassFromString("Ios32HostWindow"), let scene = over.windowScene else { return [] }
        return scene.windows.filter { $0.isKind(of: kind) }
    }

    /// The controller a dialogue window has up whose view reaches `close`,
    /// the way out's rectangle in `over`'s coordinates; nil where there is
    /// none. Up the chain from the window's root, short of a screen on its
    /// way down; the view by its own bounds, carried into `over` through the
    /// screen, so a sheet pushed back or a turned scene is where it is drawn.
    static func screen(under close: CGRect, in over: UIWindow) -> UIViewController? {
        guard wanted, close.width > 0, close.height > 0 else { return nil }
        for w in dialogueWindows(beside: over) where !w.isHidden {
            var next = w.rootViewController?.presentedViewController
            var depth = 0
            // Bounded, so a chain that came round to itself ends.
            while let up = next, depth < 16 {
                if up.isBeingDismissed { break }
                if let v = up.viewIfLoaded, v.window === w, !v.isHidden, v.alpha > 0 {
                    let met = v.convert(v.bounds, to: over).intersection(close)
                    if !met.isNull, met.width > 0, met.height > 0 { return up }
                }
                next = up.presentedViewController
                depth += 1
            }
        }
        return nil
    }
}

/// How the way out is pressed while it is over the guest's picture: held for
/// two seconds, with a ring filling round it, and a tap is not a press at
/// all.
///
/// The window over the guest does not claim the control's rectangle then -- see
/// GuestChromeWindow.show -- so a touch there is delivered to the guest, which
/// is the point: the corner of a game's screen is where its own pause button
/// tends to be, and a control drawn over it must not take its taps. So the hold
/// is watched from the guest's side, by a recogniser on each of the guest's
/// windows that receives only a touch that begins on the control and lets every
/// other touch past without seeing it. It recognises nothing it does not hold
/// for the whole two seconds, and until then it changes nothing about the
/// touch: nothing is delayed, the game gets its began, its moves and its end as
/// if this were not here, and a game's own recognisers recognise alongside it.
/// When the two seconds are up it recognises, and because it cancels touches
/// in its view, UIKit takes the touch back from the game with a cancel rather
/// than letting it end -- a hold that becomes the launcher's is not also a long
/// press on the game's button -- and the question is asked.
///
/// Two seconds, which no game asks of the corner of its screen: four times the
/// half second of the system's own long press. A tap, a press on a pause
/// button, a finger that rests there a moment: none of them is one. It was
/// three, which is a long time to keep a finger still for a person who has
/// already decided to leave. The ring shows it filling from a third of a
/// second in, so a quick tap on the game's own control does not flash it, and
/// the control lights up with it. A finger that slides more than a few points
/// off the control, or lifts, lets go of it.
///
/// The same over a screen of the host's: where the bridge's dialogue window
/// has one up over the control -- the camera, whose switch is in that corner
/// -- a touch there is the dialogue window's, so this is on that window too,
/// put there when it says what it holds has changed (see
/// WayOutOverHostScreens), and a hold of two seconds takes the touch back from
/// the camera's switch as it does from a game's button. It is also what
/// watches a hold over a guest's picture while an alert is up in that window,
/// whose dimming takes the touch there: none did before, and only VoiceOver
/// could ask.
final class GuestHoldToLeave: UIGestureRecognizer, UIGestureRecognizerDelegate {
    static let hold: TimeInterval = 2
    /// When the ring appears and the control lights, from the touch's start.
    static let quiet: TimeInterval = 0.3
    /// How far off the control a held finger may slide and still be holding.
    static let slack: CGFloat = 12

    private var tracked: UITouch?
    private var timers: [Timer] = []

    /// One on every window given that does not have one: the guest's, asked
    /// each time the windows are placed, which is when a guest's new window
    /// is first seen, and the dialogue window, each time it says what it holds
    /// has changed (GuestChromeWindow.dialogueWindowChanged).
    static func watch(_ windows: [UIWindow]) {
        for w in windows
        where !(w.gestureRecognizers ?? []).contains(where: { $0 is GuestHoldToLeave }) {
            w.addGestureRecognizer(GuestHoldToLeave())
        }
    }

    init() {
        super.init(target: nil, action: nil)
        cancelsTouchesInView = true
        delaysTouchesBegan = false
        delaysTouchesEnded = false
        delegate = self
    }

    /// Whether a touch is on the way out, measured in the window over the
    /// guest, which is where the control's rectangle is. The guest's window is
    /// under a transform and the scene may be turned; the two windows' own
    /// conversion is what accounts for both.
    private func onControl(_ t: UITouch, slack: CGFloat = 0) -> Bool {
        let chrome = GuestChromeWindow.shared
        let close = chrome.controls.close
        guard let over = chrome.window, let from = t.window, close.width > 0 else { return false }
        let p = from.convert(t.location(in: from), to: over)
        return close.insetBy(dx: -slack, dy: -slack).contains(p)
    }

    func gestureRecognizer(_ g: UIGestureRecognizer, shouldReceive t: UITouch) -> Bool {
        let controls = GuestChromeWindow.shared.controls
        return controls.overlapping && !controls.asking && tracked == nil && onControl(t)
    }

    func gestureRecognizer(_ g: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        true
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        guard tracked == nil, let t = touches.first else { return }
        tracked = t
        let chrome = GuestChromeWindow.shared
        chrome.ring.begin(round: chrome.controls.close, after: Self.quiet, lasting: Self.hold)
        // On the run loop in `.common`, as the readout's timer is: while a
        // guest runs, the main thread is inside it most of the time and the
        // run loop is what it comes back to. The ring does not wait for these
        // -- it is the render server's -- so a late one is a control lit a
        // frame late, not a ring that stalls.
        let lit = Timer(timeInterval: Self.quiet, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard self?.tracked != nil else { return }
                GuestChromeWindow.shared.controls.holding = true
            }
        }
        let done = Timer(timeInterval: Self.hold, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.held() }
        }
        for timer in [lit, done] { RunLoop.main.add(timer, forMode: .common) }
        timers = [lit, done]
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let t = tracked, touches.contains(t), !onControl(t, slack: Self.slack) else { return }
        letGo()
        state = .failed
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let t = tracked, touches.contains(t) else { return }
        letGo()
        state = .failed
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let t = tracked, touches.contains(t) else { return }
        letGo()
        state = .failed
    }

    override func reset() {
        super.reset()
        letGo()
    }

    /// Two seconds on the control. Recognised, which is what has UIKit cancel
    /// the touch in the game's views, and then the question.
    private func held() {
        guard tracked != nil, state == .possible else { return }
        letGo()
        state = .recognized
        GuestChromeWindow.shared.controls.asking = true
    }

    private func letGo() {
        for timer in timers { timer.invalidate() }
        timers = []
        tracked = nil
        let chrome = GuestChromeWindow.shared
        if chrome.controls.holding { chrome.controls.holding = false }
        chrome.ring.end()
    }
}

/// The ring round the way out while it is held over the picture.
///
/// Core Animation's, from the touch to the end of the hold, so that it fills
/// at the display's own rate whatever the main thread is doing: the guest it
/// is drawn over has the main thread most of the time, and a ring that waited
/// for it would stutter with the game. Hidden before it starts by the same
/// animation's backward fill, so the third of a second before it appears costs
/// no timer.
///
/// On the control's own rim, where it was five points outside it. The control
/// is kept inside the safe area, and a ring that reached past it did not stay
/// there: turned, the way out is hard against the safe area's trailing edge
/// (GuestControls.place), so the ring went five points into the sensor
/// housing's inset, and upright, two points from the top of the strip, it
/// went three into the status bar's. Moving the control in by the ring's
/// width instead would have moved it for a ring that is there only while it
/// is held -- and a hold can begin on a control in its strip, where a screen
/// of the host's came up under it a moment ago (WayOutOverHostScreens), so
/// the control would have had to move from under the finger holding it. On
/// the rim, neither the place nor the forty points a finger can press change,
/// and the ring is the shape of the system's own progress drawn round a
/// button's edge, the store's download button: forty points across where it
/// was fifty, over the disc's own edge.
final class GuestHoldRing: UIView {
    private let track = CAShapeLayer()
    private let fill = CAShapeLayer()

    init() {
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        isHidden = true
        for ring in [track, fill] {
            ring.fillColor = nil
            ring.lineWidth = 3
            ring.lineCap = .round
            layer.addSublayer(ring)
        }
        // The readout's dark wash under a white fill: the same pair the
        // control is drawn in over the picture, readable over a bright frame
        // and a dark one.
        track.strokeColor = UIColor.black.withAlphaComponent(0.45).cgColor
        fill.strokeColor = UIColor.white.cgColor
    }

    required init?(coder: NSCoder) { nil }

    /// Where the ring is drawn round `control`: the control's own rectangle,
    /// so that it reaches nowhere the control does not. See the type.
    static func frame(round control: CGRect) -> CGRect { control }

    /// From twelve o'clock clockwise, round `control` in the window this is in.
    func begin(round control: CGRect, after delay: TimeInterval, lasting total: TimeInterval) {
        guard control.width > 0 else { return }
        let r = Self.frame(round: control)
        let inside = CGRect(origin: .zero, size: r.size)
        let path = UIBezierPath(arcCenter: CGPoint(x: inside.midX, y: inside.midY),
                                radius: inside.width / 2 - 1.5,
                                startAngle: -.pi / 2, endAngle: 1.5 * .pi,
                                clockwise: true).cgPath
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        frame = r
        for ring in [track, fill] {
            ring.frame = inside
            ring.path = path
        }
        CATransaction.commit()
        let start = layer.convertTime(CACurrentMediaTime(), from: nil) + delay
        let appear = CABasicAnimation(keyPath: "opacity")
        appear.fromValue = 0
        appear.toValue = 1
        appear.beginTime = start
        appear.duration = 0.12
        appear.fillMode = .backwards
        layer.add(appear, forKey: "appear")
        let grow = CABasicAnimation(keyPath: "strokeEnd")
        grow.fromValue = 0
        grow.toValue = 1
        grow.beginTime = fill.convertTime(CACurrentMediaTime(), from: nil) + delay
        grow.duration = max(total - delay, 0.1)
        grow.fillMode = .backwards
        fill.add(grow, forKey: "grow")
        // Over the SwiftUI that draws the control, which a new root
        // controller would otherwise put back on top.
        superview?.bringSubviewToFront(self)
        isHidden = false
    }

    func end() {
        layer.removeAllAnimations()
        fill.removeAllAnimations()
        isHidden = true
    }
}

/// Where the way out goes once its corner is known, and whether it is over
/// the guest's picture there.
///
/// The corner is the far end of the strip (GuestTransition.wayOut), in the
/// safe area whether the strip is kept or given up. "Over the picture" used
/// to be the strip's being given up -- GuestTransition.controlsOverlap -- and
/// the two are not the same thing. A phone app told 320x568 on the open Duo's
/// inner display, 669x951 upright, is held by the display's height, so the
/// strip across the top would cost it its size and is given up; the picture,
/// on the middle of the glass, is 470 points wide with 99 of black on either
/// side, and the way out in the top right corner of the safe area is in that
/// black. It was drawn half lit and its rectangle was not claimed, since it
/// was "over the picture", and the hold that was to press it is watched on
/// the guest's windows, which end where the picture does: nothing answered a
/// touch there at all. Turned, the strip runs down the side and costs a
/// picture held by the height nothing, so it was kept and the way out
/// worked; on the closed phone's cover, a phone's display, an app told the
/// safe area by "Use the whole screen" fills it, and the picture under the way out
/// took the hold.
///
/// So it is asked of the two rectangles:
///
/// - A way out the picture does not reach is beside it, lit and pressed by a
///   tap, as in its strip -- the margin a picture leaves is as much the
///   launcher's black as the strip is.
/// - One the picture reaches is moved off it, beside it, where the safe area
///   has room for it there: to the trailing side or upwards, the two ways
///   that keep it in its corner, by the shorter, and a few points clear of
///   the artwork. It is then beside it as well.
/// - Where there is no such room it is moved wholly onto the picture, by as
///   little as that takes, and is over it: half lit, its tap the game's, and
///   pressed by a hold that the windows under the whole of it watch.
///
/// Never across the picture's edge, which is a way out part of which answers
/// nothing: neither a tap, which the window over the guest does not take
/// from a control that is over something, nor a hold, which no window under
/// the black watches. And never out of the safe area, which is where the
/// system keeps what is its own -- the leading or trailing inset of iOS
/// 27.1's vertical bar among them (UIViewController.h,
/// preferredVerticalBarBehavior) -- since the corner is in it, the moves stay
/// in it, and the picture is in it.
///
/// CoreGraphics alone, so that a check runs it on the Mac with the rest of
/// the placement (check_the_way_out_is_beside_the_picture_or_wholly_on_it).
enum WayOutPlace {
    /// How far a way out moved off the picture is kept from it, so that its
    /// disc does not sit on the artwork's edge.
    static let gap: CGFloat = 4
    /// Half a point, as fitted allows: the rectangles are arrived at by
    /// different arithmetic, and a picture that ends exactly where the strip
    /// begins does not reach the way out in it.
    static let slack: CGFloat = 0.5

    /// `corner`, the way out at the far end of the strip; `picture`, the
    /// guest's picture, nil where there is none to ask about; `safe`, the
    /// safe area. All three in the overlay's coordinates.
    static func place(corner: CGRect, picture: CGRect?, safe: CGRect) -> (close: CGRect, over: Bool) {
        guard let p = picture, p.width > 0, p.height > 0, meets(corner, p) else { return (corner, false) }
        var beside: [CGRect] = []
        let trailing = corner.offsetBy(dx: p.maxX + gap - corner.minX, dy: 0)
        if trailing.maxX <= safe.maxX + slack { beside.append(trailing) }
        let above = corner.offsetBy(dx: 0, dy: p.minY - gap - corner.maxY)
        if above.minY >= safe.minY - slack { beside.append(above) }
        func moved(_ r: CGRect) -> CGFloat { abs(r.minX - corner.minX) + abs(r.minY - corner.minY) }
        if let off = beside.min(by: { moved($0) < moved($1) }) { return (off, false) }
        let x = max(min(corner.minX, p.maxX - corner.width), p.minX)
        let y = min(max(corner.minY, p.minY), p.maxY - corner.height)
        return (CGRect(x: x, y: y, width: corner.width, height: corner.height), true)
    }

    /// Whether two rectangles share more than an edge.
    static func meets(_ a: CGRect, _ b: CGRect) -> Bool {
        let both = a.intersection(b)
        return !both.isNull && both.width > slack && both.height > slack
    }
}

/// The way out as an item of a bar of the launcher's that takes nothing of
/// the room the guest's picture is placed in: the vertical bar iOS 27.1 puts
/// beside the launcher, where it puts one, and the launcher's navigation bar
/// where it is beside the status bar, above the safe area.
///
/// The launcher's own toolbar has had the ＋ in such a bar all along. On the
/// iPhone Duo closed, and open and turned, the system stands the status bar
/// on its side in a column at the leading or trailing edge, adds the column
/// to the safe area on that side (UIViewController.h,
/// preferredVerticalBarBehavior) and puts there what of the toolbar can go
/// on either axis -- a button labelled with a picture. On the Duo open and
/// upright it puts the navigation bar -- Edit, the title, the ＋ -- in the
/// row the status bar is in, inside the safe area's top inset: on iOS 27.3,
/// in a scene of 669x951 points, the bar starts at 24, its row of items is
/// from 24 to 82, where the window's safe area starts, and the launcher's
/// large title is below that, from 82 to 134.67. So there the way
/// out is such a button in the launcher's toolbar (WayOutBarItem), and the
/// system puts it where it puts the ＋: in the column, or at the trailing end
/// of the band across the top. It is pressed by a tap, as a bar's button is,
/// since nothing is under it but the launcher's black: the guest's picture is
/// placed in the safe area, which the column and the band are outside of.
///
/// Whether it is, is asked of what the system says, never of the bar or its
/// items. A column first: the trait (UITraitCollection.verticalBarEdge, "the
/// system's preferred edge regardless of whether a vertical bar is currently
/// visible") and the safe area -- an edge, and a column of some width on
/// that side. Otherwise the band: where the system put the launcher's
/// navigation bar -- the top of the bar of the stack on the screen -- against
/// the top of the window's safe area, both in the window's coordinates.
/// Where the bar starts above the safe area, the system has put it beside
/// the status bar, in the window's top inset, and the band is that inset.
/// Where it starts at the safe area's top -- a phone, where the bar is under
/// the status bar, inside the safe area; a tablet; a phone turned, with no
/// status bar -- putting the way out there would cost the picture the bar's
/// height, and it is not done. The bar's top alone, never what is under the
/// bar: the launcher's titles are large, and a large title is below the row
/// of items, inside the safe area (82 to 134.67 on the open Duo), so the safe
/// area under the bar starts below the window's wherever the bar is. That is
/// what the first form of this asked, and on the open Duo it never found
/// the band. Where in the column or the band the item goes is the system's,
/// and so is how it grows when it is pressed. Everywhere else -- those, a
/// system before 27.1, an edge with no column, a navigation bar hidden --
/// the way out is the one drawn over the guest (WayOutPlace). The one
/// answer says which there is, so there is always exactly one.
///
/// For a touch on the item to reach it, nothing in front of the launcher's
/// window may be over the bar: the guest's windows are the picture's size
/// and in the safe area; the window over the guest claims nothing while the
/// way out is the bar's (GuestOverlayWindow); and the two windows of ours
/// that cover the whole scene -- the bridge's dialogue window, whose dimming
/// takes every touch while a guest's notice is up, and the launch card -- are
/// given the rest of the scene and not the column or the band (room; see
/// GuestChromeWindow.keepOutOfTheBar). So a notice a guest raises as it
/// starts, of a service that has ended, leaves the way out where it was.
///
/// CoreGraphics alone, so that a check runs it on the Mac
/// (check_the_way_out_is_an_item_of_the_vertical_bar,
/// check_the_way_out_is_an_item_of_the_band_across_the_top).
enum WayOutInTheBar {
    /// The two edges a vertical bar is put at, in the reading direction:
    /// leading is the left for a language written left to right.
    enum Edge: Equatable {
        case leading, trailing
    }

    /// The bar the way out is an item of.
    enum Bar: Equatable {
        /// A vertical bar's, in its column at that edge.
        case column(Edge)
        /// The navigation bar's, in the band across the top it shares with
        /// the status bar.
        case band
    }

    /// How far above the top of the window's safe area the navigation bar
    /// has to start to be beside the status bar: more than half a point, for
    /// the arithmetic of two layouts. A bar beside the status bar starts tens
    /// of points above it (24 against 82 on the open Duo); one under the
    /// status bar starts where it does.
    static let slack: CGFloat = 0.5

    /// UIVerticalBarEdge's value as an edge: 1 leading, 2 trailing. Nil for
    /// Unspecified, and for any value a later system adds, which this cannot
    /// know the side of.
    static func edge(_ raw: Int) -> Edge? {
        switch raw {
        case 1: return .leading
        case 2: return .trailing
        default: return nil
        }
    }

    /// The bar's column: the safe area's inset on the bar's side, the whole
    /// height of the scene. Nil where there is no edge or no inset there --
    /// a bar the trait prefers and the system has not put up, whose item
    /// would be in a bar across the top.
    static func column(scene: CGSize, left: CGFloat, right: CGFloat, edge: Edge?,
                       rightToLeft: Bool) -> CGRect? {
        guard let edge, scene.width > 0, scene.height > 0 else { return nil }
        let onTheLeft = (edge == .leading) != rightToLeft
        let inset = min(max(onTheLeft ? left : right, 0), scene.width)
        guard inset >= 1 else { return nil }
        return CGRect(x: onTheLeft ? 0 : scene.width - inset, y: 0, width: inset, height: scene.height)
    }

    /// The band across the top the navigation bar is in beside the status
    /// bar: the window's safe area's top inset, `top`, the whole width of the
    /// scene, where the navigation bar starts at `barTop`, in the window's
    /// coordinates, above it. Nil where the bar starts at the inset's foot or
    /// below -- it is inside the safe area and the picture's room would pay
    /// for it -- where there is no inset, and where there is no navigation bar
    /// to ask (`barTop` nil). How tall the bar is, and whether a large title
    /// hangs below its row of items into the safe area, does not count.
    static func band(scene: CGSize, top: CGFloat, barTop: CGFloat?) -> CGRect? {
        guard let barTop, scene.width > 0, scene.height > 0 else { return nil }
        let inset = min(max(top, 0), scene.height)
        guard inset >= 1, barTop < inset - slack else { return nil }
        return CGRect(x: 0, y: 0, width: scene.width, height: inset)
    }

    /// The bar the way out is an item of, and its column or band in the
    /// scene, from what the launcher's window says: its safe area's insets,
    /// the edge its trait prefers for a vertical bar, which way it is written
    /// and where its navigation bar starts. A column where there is one, the
    /// band where there is none and the navigation bar starts above the safe
    /// area, and nil -- the way out drawn over the guest -- where neither is.
    static func bar(scene: CGSize, top: CGFloat, left: CGFloat, right: CGFloat, edge: Edge?,
                    rightToLeft: Bool, barTop: CGFloat?) -> (bar: Bar, rect: CGRect)? {
        if let edge, let c = column(scene: scene, left: left, right: right, edge: edge,
                                    rightToLeft: rightToLeft) {
            return (.column(edge), c)
        }
        if let b = band(scene: scene, top: top, barTop: barTop) {
            return (.band, b)
        }
        return nil
    }

    /// The rest of the scene beside the column or below the band: what the
    /// dialogue window and the launch card are given. The whole scene where
    /// there is neither. A band is the scene's whole width; a column is not.
    static func room(scene: CGSize, bar: CGRect?) -> CGRect {
        guard let c = bar else { return CGRect(origin: .zero, size: scene) }
        if c.width >= scene.width {
            return CGRect(x: 0, y: c.maxY, width: scene.width, height: max(scene.height - c.maxY, 0))
        }
        return c.minX <= 0
            ? CGRect(x: c.maxX, y: 0, width: max(scene.width - c.maxX, 0), height: scene.height)
            : CGRect(x: 0, y: 0, width: c.minX, height: scene.height)
    }
}

/// The overlay's controller, and what answers for the system's preferences
/// while a guest is on the screen.
///
/// UIKit takes them from the topmost window's root controller, and this window
/// is topmost by construction -- see Ios32ChromeWindowLevel. Naming them here
/// rather than on the launcher's own view is what scopes them to a running
/// guest and to nothing else: this controller exists only while one is up. The
/// list behind it keeps the indicator, the edges and the bar it always had.
///
/// The status bar is the one of them that changes while a guest runs: hidden
/// over a guest the display's shape that hides its own, and back when that
/// guest shows its bar again -- see HostStatusBar, which decides it, and
/// GuestControls.hidesStatusBar, where it is published. Faded, as the bar of
/// the guest's own device faded. Its text is light or dark as the guest's own
/// bar's was where it is laid over that bar's band (GuestControls.barLook),
/// and the overlay's own anywhere else.
final class GuestOverlayHost<Content: View>: UIHostingController<Content> {
    override var prefersHomeIndicatorAutoHidden: Bool { true }
    override var preferredScreenEdgesDeferringSystemGestures: UIRectEdge { .all }
    override var prefersStatusBarHidden: Bool {
        GuestControls.overlayAsked += 1
        return GuestChromeWindow.shared.controls.hidesStatusBar
    }
    override var preferredStatusBarUpdateAnimation: UIStatusBarAnimation { .fade }
    override var preferredStatusBarStyle: UIStatusBarStyle {
        guard let look = GuestChromeWindow.shared.controls.barLook else { return .default }
        return look.lightText ? .lightContent : .darkContent
    }
    /// The scene turning under a running guest, which is the device turned
    /// among the orientations the host allows while the guest is followed:
    /// the guest is told once UIKit has made the turn, which is when the
    /// scene says where it is, and its windows are placed again where UIKit
    /// moved one as it made it. See HostFollow; the follower's tick is the
    /// same question asked twice a second.
    override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)
        coordinator.animate(alongsideTransition: nil) { _ in
            MainActor.assumeIsolated { HostFollow.transitionEnded() }
        }
    }
}

/// Where the launcher's own two controls are, and whether it is asking.
///
/// One place works both rectangles out, and both the window that claims them
/// and the view that draws them read the answer from here. Working them out
/// twice is what once put a claim sixty-two points away from the control it
/// was for: SwiftUI measures padding from the safe area, and for a guest that
/// turns itself the whole scene is rotated, so the window's axes are not the
/// display's.
@MainActor
final class GuestControls: ObservableObject {
    /// The way out and the system information readout, in the window's own
    /// coordinates.
    @Published private(set) var close: CGRect = .zero
    @Published private(set) var readout: CGRect = .zero
    /// Which way round the readout is written in that rectangle: one line
    /// along a strip across the top, three down one at the trailing edge.
    @Published private(set) var readoutLayout: SystemInfoLayout = .line
    /// Whether the way out is over something rather than beside it, in its
    /// strip or in the black a picture leaves: the guest's picture, or a
    /// screen of the host's the dialogue window has up over the control's
    /// place. See WayOutPlace and WayOutOverHostScreens, which decide the two
    /// halves, and GuestHoldToLeave, which is how a control over either is
    /// pressed.
    @Published private(set) var overlapping = false
    /// The first half, as the last placement found it: whether the picture is
    /// under the control. Wholly, when it is: see WayOutPlace.
    private var overThePicture = false
    /// The line the log was last told of the way out's place: of the first
    /// half, or, while the way out is the bar's, that the one over the guest
    /// is not drawn. See placeTheControls.
    private var placeSaid: String?
    /// The second half, as last asked: the class of the screen of the host's
    /// that is over the control, nil when there is none. See
    /// reconsiderTheHostsScreens.
    private var underTheControl: String?
    /// Where the way out is an item of the launcher's toolbar: the bar it is
    /// in -- a vertical bar's column at an edge, or the band across the top
    /// the navigation bar shares with the status bar. Nil where the way out
    /// is the one drawn over the guest. The one answer the item
    /// (WayOutBarItem), the black (GuestBackdrop), the launcher's own items
    /// and title beside it (LauncherBarItem, LauncherTitle), the way out over
    /// the guest's drawing and this window's claims are all made from, so
    /// that there is always one way out and never two. See WayOutInTheBar and
    /// reconsiderTheBar.
    @Published private(set) var inTheBar: WayOutInTheBar.Bar?
    /// The rest of the scene beside the bar's column or below its band, in
    /// the window's coordinates, while the way out is the bar's: what the
    /// dialogue window and the launch card are given. Nil otherwise.
    private(set) var room: CGRect?
    /// What the log was last told of the bar.
    private var barSaid: String?
    /// Whether a finger is holding the way out over the picture, which is
    /// what lights it up from the half it is drawn at. Set by GuestHoldToLeave.
    @Published var holding = false
    /// Whether the question is on the screen.
    ///
    /// One question with both answers in it -- Stop and Restart -- where there
    /// used to be a long press's menu that put one of two questions up. Read by
    /// the window as well as by the view: while it is asking, the overlay has
    /// to take every touch rather than one rectangle, because the alert is
    /// presented inside that window. See GuestOverlayWindow.
    @Published var asking = false
    /// Whether the other question is: to convert the app again (StandaloneMenu).
    @Published var askingToConvert = false
    /// Whether the host's status bar is hidden over the guest, which
    /// GuestOverlayHost tells UIKit. See HostStatusBar for when, and
    /// decideTheHostsBar for when it is asked.
    @Published private(set) var hidesStatusBar = false
    /// How the host's bar looks where it is laid over a guest's own, nil
    /// everywhere else. See dressTheHostsBar.
    @Published private(set) var barLook: HostStatusBar.Look?

    private var follower: Timer?
    /// Whether the host's bar follows the guest's, as last told to the
    /// runtime. See decideTheHostsBar.
    private var barFollowsTheGuest = false
    /// The display this was last measured against. See place.
    private var screen: CGSize = .zero
    /// Which way up the scene was, and the safe area it had, at the last
    /// tick. See watchTheTurn and watchTheSafeArea.
    private var orientation: UIInterfaceOrientation = .unknown
    private var insets: UIEdgeInsets?
    /// What the placement of a guest the display's shape was last said to be.
    /// See sayTheRoom.
    private var roomSaid: (shaped: Bool, device: Bool, hidden: Bool)?

    /// Twice a second, because the strip moves when the screen turns.
    ///
    /// Which around a boot it does: the launcher asks for the guest's
    /// orientation just before the transition and the scene finishes that
    /// request in its own time, so the first answer is often taken before the
    /// turn has happened.
    ///
    /// A Timer on the run loop in `.common`, which is what the system
    /// information readout uses and for the same reason: while a guest runs the main
    /// thread is inside callGuest most of the time, and the run loop is what
    /// it comes back to.
    func follow(_ window: UIWindow) {
        place(window)
        guard follower == nil else { return }
        let t = Timer(timeInterval: 0.5, repeats: true) { [weak self, weak window] _ in
            MainActor.assumeIsolated {
                guard let self, let window, !window.isHidden else { return }
                self.place(window)
            }
        }
        RunLoop.main.add(t, forMode: .common)
        follower = t
    }

    func stop() {
        follower?.invalidate()
        follower = nil
        close = .zero
        readout = .zero
        overlapping = false
        overThePicture = false
        underTheControl = nil
        holding = false
        asking = false
        // The bar is the list's again, and is put back by the launcher's own
        // controller as the overlay goes -- see GuestChromeWindow.hide.
        hidesStatusBar = false
        barLook = nil
        // The bar follows no guest once this one is gone; the runtime says the
        // same at its stop.
        if barFollowsTheGuest {
            barFollowsTheGuest = false
            Ios32Runtime.setHostBarFollowsTheGuest(false)
        }
        screen = .zero
        orientation = .unknown
        insets = nil
        roomSaid = nil
        placeSaid = nil
        inTheBar = nil
        room = nil
        barSaid = nil
    }

    /// Asks again whether the host's bar is hidden, now rather than at the
    /// next tick: the guest has just hidden or shown its own. See the status
    /// bar handler LauncherModel.boot leaves with the runtime.
    func reconsiderTheHostsBar() {
        guard let w = GuestChromeWindow.shared.window, !w.isHidden else { return }
        GuestTransition.measuringOnce(w) {
            decideTheHostsBar(w)
            dressTheHostsBar(w)
        }
    }

    /// Hides or shows the host's status bar as HostStatusBar says, and tells
    /// UIKit when that changes.
    ///
    /// Asked at every tick and whenever the guest hides or shows its own bar.
    /// What it is asked from is the guest's screen, its word about its bar and
    /// the whole of the scene -- never the safe area, which the bar is part
    /// of. See GuestTransition.whyTheHostsBarIsShown.
    ///
    /// Told through a property animator, which is what lets the bar fade (see
    /// GuestOverlayHost.preferredStatusBarUpdateAnimation) without going
    /// through +[UIView animateWithDuration:...]: a guest of this era may put
    /// a category over those class methods, for the reason the push gives.
    ///
    /// Nothing is placed again here. A guest the display's shape is placed
    /// the same way whether the bar is there or not (see HostStatusBar.room);
    /// where it is not -- a guest that shows its bar on a display whose bar is
    /// taller than the guest's own -- the safe area changes once the bar has,
    /// and watchTheSafeArea places it then.
    private func decideTheHostsBar(_ w: UIWindow) {
        let asked = GuestTransition.whyTheHostsBarIsShown(w)
        // Whether the bar follows this guest at all, told to the runtime as it
        // changes: from the shape worked out before the boot at the first tick,
        // and from the runtime's own afterwards. The guest is asked about its
        // bar only where it does (see Ios32Runtime.setHostBarFollowsTheGuest),
        // and once at once where it has just started to -- a turn that made it
        // the display's shape.
        if asked.follows != barFollowsTheGuest {
            barFollowsTheGuest = asked.follows
            Ios32Runtime.setHostBarFollowsTheGuest(asked.follows)
            if asked.follows { Ios32Runtime.askTheGuestAboutItsStatusBar() }
        }
        let next = asked.why == nil
        guard next != hidesStatusBar else { return }
        hidesStatusBar = next
        if next {
            NSLog("ios32: the host's status bar is hidden for a guest the display's shape (guest %@, "
                  + "display %@)", NSCoder.string(for: asked.guest), NSCoder.string(for: asked.display))
        } else {
            NSLog("ios32: the host's status bar is shown again (%@)", asked.why ?? "")
        }
        guard let host = w.rootViewController else { return }
        UIViewPropertyAnimator.runningPropertyAnimator(withDuration: 0.25, delay: 0, options: []) {
            host.setNeedsStatusBarAppearanceUpdate()
        }
        sayWhatUIKitDid(hidden: next, in: w)
    }

    /// How many times UIKit has asked the overlay's controller whether to
    /// hide the bar. See GuestOverlayHost.prefersStatusBarHidden and
    /// sayWhatUIKitDid.
    static var overlayAsked = 0

    /// Says, a second after the host's bar was to be hidden or shown, whether
    /// it was: what the scene's status bar manager says of the bar and its
    /// frame, and how many times UIKit asked the overlay's controller in
    /// between. A decision a device's log shows says nothing about whether
    /// UIKit followed it -- the overlay is at a level above the status bar's,
    /// and whether the topmost window's controller decides there was measured
    /// on Mac Catalyst, which has no bar. Zero asks and a bar still there say
    /// it is some other controller UIKit asks.
    private func sayWhatUIKitDid(hidden: Bool, in w: UIWindow) {
        let before = GuestControls.overlayAsked
        let later = Timer(timeInterval: 1, repeats: false) { [weak w] _ in
            MainActor.assumeIsolated {
                guard let scene = w?.windowScene else { return }
                let m = scene.statusBarManager
                NSLog("ios32: a second after the host's status bar was to be %@, the scene's status bar is "
                      + "%@ (frame %@), and the overlay's controller was asked %ld time(s) whether to "
                      + "hide it", hidden ? "hidden" : "shown",
                      m?.isStatusBarHidden == true ? "hidden" : "shown",
                      NSCoder.string(for: m?.statusBarFrame ?? .zero),
                      GuestControls.overlayAsked - before)
            }
        }
        RunLoop.main.add(later, forMode: .common)
    }

    /// Gives the host's bar the look of the guest's own where it is laid over
    /// the band that bar covered, and says how a guest the display's shape is
    /// placed each time that changes: as on its device with the host's bar
    /// hidden, as on its device with the host's bar over the guest's own, or
    /// below a host's bar that is taller than the guest's own was. Nothing for
    /// any other guest, whose bar keeps the overlay's own look.
    ///
    /// The look is the era's (see HostStatusBar.look): an opaque band of the
    /// bar's height under it for a guest built before iOS 7, drawn in the
    /// overlay and taking no touch, and the bar's text light or dark as the
    /// guest's style says (GuestOverlayHost.preferredStatusBarStyle).
    private func dressTheHostsBar(_ w: UIWindow) {
        let room = GuestTransition.devicesRoom(w)
        let shape = GuestTransition.guestShape()
        var look: HostStatusBar.Look?
        if let room, let shape, room.barOverTheGuest {
            look = HostStatusBar.look(behindBars: shape.behindBars, pad: shape.pad, style: shape.style)
        }
        GuestChromeWindow.shared.layTheBand(look, height: look == nil ? 0 : GuestTransition.eraBandHeight(w))
        if look != barLook {
            barLook = look
            if let look {
                let band: String
                switch look.band {
                case .none: band = "no band"
                case .black: band = "a black band"
                case .translucentBlack: band = "a translucent black band"
                case .grey: band = "a grey band"
                }
                NSLog("ios32: the host's status bar over the guest's own is drawn as the era's: %@, "
                      + "%@ text", band, look.lightText ? "light" : "dark")
            }
            w.rootViewController?.setNeedsStatusBarAppearanceUpdate()
        }
        guard let room else { return }
        let kind = (shaped: room.displaysShape, device: room.rect != nil, hidden: room.barHidden)
        defer { roomSaid = kind }
        if let was = roomSaid, was == kind { return }
        guard room.displaysShape else { return }
        if let rect = room.rect {
            NSLog("ios32: a guest the display's shape is placed as on its device, over the status bar's "
                  + "band, in %@; the host's bar %@", NSCoder.string(for: rect),
                  room.barHidden ? "is hidden" : "is laid over the guest's own")
        } else if room.barTooTall {
            NSLog("ios32: a guest the display's shape that shows its bar is placed below the host's, "
                  + "which is taller than the guest's own at the picture's scale")
        }
    }

    /// The way out at the far end of the strip, the readout at the near one.
    ///
    /// Upright that is the top right and the top left. Turned it is the top of
    /// the trailing strip and the foot of it -- the top right and the bottom
    /// right of the display -- so the two are never in the same corner and the
    /// readout is at the end of the strip a hand is least often over.
    ///
    /// Against the safe area on the trailing side, and padded in from it at
    /// the top and bottom. The two are not inconsistent, because the safe area
    /// is not the same distance from the glass on the two axes: turned, the
    /// side insets are sixty-two points of sensor housing and the top is zero,
    /// so a control hard against the trailing inset still has an inch of glass
    /// beside it while one hard against the top would be on the edge of the
    /// phone. Upright the side insets are zero and the padding is what keeps
    /// the control off the edge.
    ///
    /// The way out is inside the strip and nowhere near the picture, so there
    /// is no dimming and nothing to wake: the strip is the launcher's and the
    /// guest is not drawn in it. A control that faded out over its own black
    /// band would be harder to find for nothing.
    ///
    /// Unless there is no strip to be in. Where keeping one would make the
    /// picture smaller than the display allows -- an iPad app on an iPad, whose
    /// screen is the size the app was told -- the picture is given the whole
    /// safe area (GuestTransition.controlsOverlap), and then it depends on
    /// where the picture is. Where it reaches the corner and nothing beside it
    /// has room, the way out sits wholly over it, drawn at half strength and
    /// pressed by holding it (GuestHoldToLeave). Where the picture leaves the
    /// corner black -- a phone app on a tablet's display, held by its height
    /// -- the way out is in that black, lit and pressed by a tap, as in its
    /// strip; and where the picture reaches only part of the way out, it is
    /// moved off it into the black where that has room, and wholly onto it
    /// where it does not. See WayOutPlace.
    ///
    /// The readout is not, turned. The strip is the way out's own width now
    /// and the readout's three lines are forty-four points wider than that,
    /// so its left end hangs over the guest. Nothing here changes for that --
    /// it is placed from the same edge it always was; what changed is only
    /// what is behind it, and the readout is drawn dark enough for that. See
    /// GuestTransition.bandDown.
    ///
    /// And it is written the way the strip lies: one line along a strip that
    /// runs across the top, where there is the width of the display to write
    /// it in, and three lines at the foot of a strip that runs down the edge,
    /// where a line of three would reach a third of the way across the guest.
    private func place(_ w: UIWindow) {
        // Each watch notes what it saw whether or not another has asked for
        // a settle already, so that one change is not taken for a second at
        // the next tick; and one settle answers all of them. The three after
        // the first only once the guest has stopped building into its
        // windows: a settle resizes them, which is what a window raised while
        // the guest starts is kept from (see fitNewWindows), and the launch's
        // own settle comes after it with whatever the screen is by then.
        //
        // The turn and the resized window are the guard for the write-back
        // (see GuestTransition.keepOutOfTheScenesResize) and go with it under
        // IOS32_SCENE_SIZED_WINDOWS=1, so that the switch is the whole of the
        // old way. The safe area is the status bar's: it moves when the host's
        // bar comes or goes, and goes with that under
        // IOS32_HOST_STATUS_BAR=shown.
        // A turn of the device the guest is followed by, told before the
        // watches below see it: the turn may give the guest another screen,
        // which the settle they ask for then finds. See HostFollow.
        HostFollow.tick()
        // Whether the way out is an item of a bar of the launcher's: a
        // vertical bar's column or the band across the top. See
        // WayOutInTheBar.
        reconsiderTheBar(w)
        let resized = watchTheScreen(w)
        let turned = watchTheTurn(w)
        let moved = watchTheSafeArea(w)
        let past = !GuestTransition.guestIsStarting
        let guards = past && GuestTransition.placedWindowsLeaveTheScenesSize
        let undone = guards && GuestTransition.aPlacedWindowWasResized()
        // And a window UIKit moved as it finished a turn of the scene the
        // follower heard, which changes no size where it is a half turn. See
        // GuestTransition.aPlacedWindowWasMoved.
        let shifted = past && HostFollow.settling ? GuestTransition.aPlacedWindowWasMoved() : nil
        if let shifted {
            NSLog("ios32: a guest window %@ after a turn of the scene; placing it again", shifted)
        }
        if resized || (guards && turned) || (past && !GuestTransition.hostBarKept && moved) || undone ||
            shifted != nil {
            GuestTransition.settleGuestWindows()
        }
        // And a window kept upright, or no longer, by a change the bridge
        // does not hear -- a turn put on a view's layer, a panel taken out --
        // placed again without a settle. See GuestTransition.staysUpright.
        if past { GuestTransition.reconsiderUprightWindows() }
        // The rest from one measure of the guest and the scene: see
        // GuestTransition.measuringOnce.
        GuestTransition.measuringOnce(w) {
            decideTheHostsBar(w)
            dressTheHostsBar(w)
            placeTheControls(w)
        }
    }

    /// The readout, at the near end of the strip.
    ///
    /// Of the strip whether or not it is kept: a standalone app has none, for
    /// want of a way out to put in it, and its readout is over its picture.
    private func placeTheReadout(_ w: UIWindow) {
        let strip = GuestTransition.strip(w)
        guard strip.width > 0, strip.height > 0 else {
            if readout != .zero { readout = .zero }
            return
        }
        let pad = GuestChromeOverlay.inset
        // Which way the strip lies, which is which way round the display is.
        let across = strip.width > strip.height
        let nextLayout: SystemInfoLayout = across ? .line : .stack
        // Two fields where the guest is drawn by the framework's OpenGL ES,
        // which has no GPU line: the same answer the readout's own sample
        // takes, and one that does not change in a session.
        let pill = GuestChromeOverlay.readout(nextLayout, fields: SystemInfoText.fieldCount(
            gpuShown: Ios32Runtime.gpuTimeIsMeasured()))
        let nextReadout = across
            ? CGRect(x: strip.minX + pad, y: strip.midY - pill.height / 2,
                     width: pill.width, height: pill.height)
            : CGRect(x: strip.maxX - pill.width,
                     y: strip.maxY - pad - pill.height,
                     width: pill.width, height: pill.height)
        if nextReadout != readout { readout = nextReadout }
        if nextLayout != readoutLayout { readoutLayout = nextLayout }
    }

    /// The way out and the readout, where place has measured the screen.
    private func placeTheControls(_ w: UIWindow) {
        placeTheReadout(w)
        let band = GuestTransition.controlBand(w)
        guard band.width > 0, band.height > 0, let way = GuestTransition.wayOut(w) else {
            if close != .zero { close = .zero }
            overThePicture = false
            underTheControl = nil
            if overlapping { overlapping = false }
            return
        }
        // In the corner of the safe area either way, where a hand that is not
        // looking for it is least often: in the strip, in the black beside the
        // picture, or wholly over the picture. What the last changes is how it
        // is drawn and how it is pressed. See GuestTransition.wayOut.
        let nextClose = way.close
        let nextOverlap = way.over
        if nextClose != close { close = nextClose }
        overThePicture = nextOverlap
        // Said with the two rectangles it was decided from, which is what a
        // simulator's log is read by, whenever it would read differently: the
        // way out's form or place, the picture, or the bar. While the way out
        // is an item of a bar of the launcher's (inTheBar, asked first at the
        // tick: see place) the one over the guest is not drawn and claims
        // nothing, and the line says so and where it would be, never how it
        // is pressed; so the Duo opened, closed or turned, the way out going
        // into a bar or out of one, has it said again.
        let at = NSCoder.string(for: nextClose)
        let picture = GuestTransition.picture(w).map { NSCoder.string(for: $0) } ?? "unknown"
        let said: String
        if let bar = inTheBar {
            said = String(format: "ios32: the way out over the guest is not drawn and cannot be pressed while the "
                          + "way out is an item of the launcher's %@; drawn, it would be at %@, %@ the guest's "
                          + "picture (%@)", bar == .band ? "navigation bar" : "vertical bar", at,
                          nextOverlap ? "over" : "beside", picture)
        } else if nextOverlap {
            said = String(format: "ios32: the way out at %@ is over the guest's picture (%@): a tap there is the "
                          + "guest's, and the way out is held two seconds to ask", at, picture)
        } else {
            said = String(format: "ios32: the way out at %@ is beside the guest's picture (%@): a tap on it asks",
                          at, picture)
        }
        if said != placeSaid {
            placeSaid = said
            NSLog("%@", said)
        }
        // And a screen of the host's over it, asked of where it is now: a
        // turn moves the control as well as the screen.
        reconsiderTheHostsScreens(w)
    }

    /// Asks again whether a screen of the host's is over the way out, and
    /// draws and presses it as over something while one is or the picture
    /// is under it. See WayOutOverHostScreens.
    ///
    /// Asked at every tick, when the dialogue window says what it holds has
    /// changed, and at every touch the window over the guest is asked about
    /// (GuestChromeWindow.show): a screen that came up under the control a
    /// moment ago has its tap from the first touch, whatever the drawing
    /// has caught up with, and the hold watches that touch by the same
    /// answer. Said in the log each time it changes, which is what the
    /// simulator is read by.
    ///
    /// While the way out is the bar's, nothing is said of how the one over
    /// the guest is pressed, since it is not drawn: where a screen was said
    /// to be over it as the bar took it, that line is closed by one that says
    /// the question is not asked, and nothing more until the way out is
    /// drawn over the guest again, when a screen still over it is said again.
    func reconsiderTheHostsScreens(_ w: UIWindow) {
        // Not while the way out is an item of a bar of the launcher's: the
        // one over the guest is not drawn then, and nothing of the dialogue
        // window's is over the bar's column or band (reconsiderTheBar).
        let screen = inTheBar != nil ? nil : WayOutOverHostScreens.screen(under: close, in: w)
        let name = screen.map { NSStringFromClass(type(of: $0)) }
        if name != underTheControl {
            if let name {
                NSLog("ios32: %@, a screen on the host's side, is over the way out: a tap there is the "
                      + "screen's, and the way out is held two seconds to ask", name)
            } else if inTheBar != nil {
                NSLog("ios32: the way out over the guest is not drawn while the way out is an item of the "
                      + "launcher's bar, so whether a screen on the host's side is over it is not asked")
            } else {
                NSLog("ios32: no screen on the host's side is over the way out any more: %@",
                      overThePicture ? "it is still over the guest's picture and held to ask"
                                     : "a tap on it asks again")
            }
            underTheControl = name
        }
        let next = inTheBar == nil && (overThePicture || name != nil)
        if next != overlapping { overlapping = next }
    }

    /// Asks again whether the way out is an item of a bar of the launcher's
    /// -- a vertical bar's column, from the trait and the column it says the
    /// safe area has, or the band across the top, from where the navigation
    /// bar starts against the safe area (GuestTransition.launcherBar) -- and
    /// makes what follows from the one answer: the item and the black beside
    /// it (WayOutBarItem, GuestBackdrop), the launcher's own items and title in
    /// the band left out (LauncherBarItem, LauncherTitle), the way out over the
    /// guest not drawn and not claimed, and the rest of the scene given to the
    /// dialogue window and the launch card (GuestChromeWindow.keepOutOfTheBar).
    /// Said in the
    /// log each time it changes.
    ///
    /// Asked as the overlay goes up, which is before the push, so the way out
    /// is where it stays from the session's first frame; at every tick; when
    /// the dialogue window says what it holds changed, so that one made since
    /// is given the room; and when the launcher's window says its traits that
    /// decide the bar's edge changed (GuestChromeWindow.watchTheBar), which
    /// they do as the Duo is opened, closed or turned. Nothing of the bars is
    /// measured: where in the column or the band the item is, is the
    /// system's.
    func reconsiderTheBar(_ w: UIWindow) {
        let bar = GuestTransition.launcherBar()
        let size = w.windowScene?.windowSize ?? w.bounds.size
        let nextRoom = bar.map { WayOutInTheBar.room(scene: size, bar: $0.rect) }
        room = nextRoom
        GuestChromeWindow.shared.keepOutOfTheBar(nextRoom, over: w)
        let next = bar?.bar
        if next != inTheBar { inTheBar = next }
        let said: String
        if let bar, bar.bar == .band {
            said = "the way out is an item of the launcher's navigation bar, in its band across the top at "
                + "\(NSCoder.string(for: bar.rect)), beside the status bar: a tap on it asks, and the way out "
                + "over the guest is not drawn"
        } else if let bar {
            said = "the way out is an item of the launcher's vertical bar, in its column at "
                + "\(NSCoder.string(for: bar.rect)): a tap on it asks, and the way out over the guest is not drawn"
        } else {
            said = GuestChromeWindow.barWanted
                ? "the way out is drawn over the guest: there is no vertical bar's column beside the launcher, "
                    + "and its navigation bar is not in a band beside the status bar"
                : "the way out is drawn over the guest: IOS32_WAY_OUT_IN_THE_BAR=0"
        }
        if said != barSaid {
            barSaid = said
            NSLog("ios32: %@", said)
        }
        let over = inTheBar == nil && (overThePicture || underTheControl != nil)
        if over != overlapping { overlapping = over }
    }

    /// Fits everything again when the display changes shape under a guest.
    ///
    /// On a phone it does where the guest is turned with the device between
    /// portrait and landscape (see HostFollow), and otherwise never: the
    /// launcher narrows what it is willing to be to what the app allows, and
    /// the scene turns once before the boot and stays. On a tablet it does, because that request is refused --
    /// requestGeometryUpdate answers "changing the interface orientation
    /// programmatically is not permitted in the current window mode" for an
    /// app iPadOS considers resizable -- so the guest is wherever the person
    /// has the iPad, and they may turn it while an app is running.
    ///
    /// What that left was a picture still scaled and centred for the shape the
    /// screen had at the boot: a guest launched upright and turned came out
    /// wider than the display with its middle off the glass. Everything here is
    /// measured from the scene -- see UIWindowScene.windowSize -- and so is the
    /// guest's own placement, so both are taken again.
    ///
    /// Polled on the same tick rather than driven by a notification, because
    /// what has to be noticed is a *size* and not an orientation: on a tablet
    /// the window is resizable, and a size can change with no rotation in it
    /// at all -- the divider of Split View moved, or the app beside this one
    /// closed. Nothing happens on the first call -- that one only records
    /// where the screen was, so the push that is playing at that moment is not
    /// interrupted by a settle it does not need.
    ///
    /// Answers whether the guest's windows are to be settled; place settles
    /// them, once for whatever the watches found.
    private func watchTheScreen(_ w: UIWindow) -> Bool {
        let now = w.windowScene?.windowSize ?? .zero
        guard now.width > 0, now.height > 0 else { return false }
        defer { screen = now }
        guard screen != .zero, now != screen else { return false }
        NSLog("ios32: the screen became %@ under a running app",
              NSCoder.string(for: now))
        return true
    }

    /// Fits everything again when the scene turns with no change of size.
    ///
    /// A tablet turned upside down -- or turned the other way, landscape for
    /// landscape -- keeps its size, so the watch above sees nothing, and it
    /// is exactly what UIKit acts on: it measures the scene again and puts
    /// every window it counts as the scene's size back to the scene's
    /// rectangle. A guest window placed before that was kept from it (see
    /// GuestTransition.keepOutOfTheScenesResize) is not one of them; this is
    /// the guard for one that is, or for anything else the turn moved. A
    /// settle where nothing moved places nothing -- see GuestTransition.place.
    private func watchTheTurn(_ w: UIWindow) -> Bool {
        guard let scene = w.windowScene else { return false }
        let now = scene.interfaceOrientation
        defer { orientation = now }
        guard orientation != .unknown, now != .unknown, now != orientation else { return false }
        NSLog("ios32: the scene turned to orientation %ld under a running app", now.rawValue)
        return true
    }

    /// Fits everything again when the display's safe area changes under a
    /// guest: the host's status bar gone or come back, above all -- see
    /// HostStatusBar -- since the room a guest is fitted into is measured
    /// from the safe area. A guest the display's shape is placed the same way
    /// either side of the bar and the settle finds it where it is; one that
    /// shows its bar below a host's bar taller than its own was is placed
    /// again here, and so is every other guest whose room the change moved.
    private func watchTheSafeArea(_ w: UIWindow) -> Bool {
        guard let now = GuestTransition.hostSafeAreaInsets(w) else { return false }
        defer { insets = now }
        guard let was = insets, was != now else { return false }
        NSLog("ios32: the safe area became %.0f/%.0f/%.0f/%.0f under a running app",
              now.top, now.left, now.bottom, now.right)
        return true
    }
}

/// The window the launcher keeps over a running guest.
///
/// It used to be a bar across the top, forty-four points over the safe area,
/// with the picture fitted below it. It is the size of the screen now and lets
/// all but one rectangle through -- see GuestOverlayWindow -- and what it
/// holds sits in the strip that is kept out of the guest's room rather than in
/// a band the picture happened to leave.
@MainActor
final class GuestChromeWindow {
    static let shared = GuestChromeWindow()
    private(set) var window: UIWindow?
    let controls = GuestControls()
    /// The system information the bar draws, kept here rather than in the bar
    /// so that turning it on from the settings tab reaches a bar that is
    /// already on screen.
    let rate = SystemInfoReadout()
    /// The ring round the way out while it is held over the picture.
    let ring = GuestHoldRing()
    /// The opaque band of the era's bar under the host's, where the host's
    /// bar is laid over a guest built before iOS 7 that shows its own. See
    /// GuestControls.dressTheHostsBar.
    let band: UIView = {
        let v = UIView()
        v.isUserInteractionEnabled = false
        v.isHidden = true
        // Across the whole width through a turn, until the next tick lays it
        // again.
        v.autoresizingMask = [.flexibleWidth]
        return v
    }()
    /// Set while the bar is sliding off with the guest. The launcher clears
    /// `running` when the pop begins so the backdrop can slide out with it,
    /// and that would otherwise take the bar off screen instantly, halfway
    /// through the very animation it is part of.
    var isTransitioning = false
    /// What this was last shown with, for showAgain. Kept by hide(): a
    /// restart takes the overlay down with the session and puts it up again
    /// for the next.
    private var shownWith: (title: String, onStop: () -> Void, onRestart: () -> Void, onConvertAgain: () -> Void)?
    /// The dialogue window's word that what it holds changed, heard from the
    /// first show on. See dialogueWindowChanged.
    private var dialogueWatch: NSObjectProtocol?
    /// The launcher's window's word that its traits that decide the vertical
    /// bar's edge changed, heard while the overlay is up. See watchTheBar.
    private var barWatch: (window: UIWindow, registration: Any)?

    /// `IOS32_WAY_OUT_IN_THE_BAR=0` never makes the way out an item of a bar
    /// of the launcher's -- a vertical bar's column or the band across the
    /// top: it is drawn over the guest wherever it is, as before. See
    /// WayOutInTheBar.
    static let barWanted = ProcessInfo.processInfo.environment["IOS32_WAY_OUT_IN_THE_BAR"] != "0"

    /// The key, on this window's layer, of the rest of the scene beside the
    /// vertical bar's column or below the band across the top, read by the
    /// bridge where it fits its dialogue window (Ios32DialogueRoomKey,
    /// ios32/host_windows.h).
    static let roomKey: String = Ios32DialogueRoomKey()

    func show(named title: String, onStop: @escaping () -> Void,
              onRestart: @escaping () -> Void, onConvertAgain: @escaping () -> Void) {
        shownWith = (title, onStop, onRestart, onConvertAgain)
        guard let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive })
            ?? UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first
        else { return }

        rate.start()
        // The host's status bar as it is before this window can hide it: the
        // band a guest the display's shape is given back. See
        // GuestTransition.statusBarBand.
        GuestTransition.noteTheBar(scene)
        let overlay = GuestChromeOverlay(title: title, onStop: onStop,
                                         onRestart: onRestart, onConvertAgain: onConvertAgain,
                                         rate: rate, controls: controls)
        let host = GuestOverlayHost(rootView: overlay)
        host.view.backgroundColor = .clear

        let w = (window as? GuestOverlayWindow) ?? GuestOverlayWindow(windowScene: scene)
        // In front of everything, the guest's own dialogues included. See
        // ios32/host_windows.h for the whole stack and for why that last part
        // is worth the corner of a share sheet.
        w.windowLevel = Ios32ChromeWindowLevel()
        w.backgroundColor = .clear
        w.rootViewController = host
        // The size of the scene, where it used to be a strip across the top.
        // Everything it does not claim goes through to the guest -- see
        // GuestOverlayWindow.
        w.frame = CGRect(origin: .zero, size: scene.windowSize)
        w.claims = { [weak w, controls] in
            guard let w, !w.isHidden else { return [] }
            // Everything while the question is up, because the alert is
            // presented inside this window and its buttons are not the
            // rectangle below.
            if controls.asking || controls.askingToConvert { return [w.bounds] }
            if Ios32Runtime.isStandalone() { return [] }
            // Whether a screen of the host's is over the control, asked at
            // the touch rather than at the last tick: one that came up a
            // moment ago -- the camera -- has this tap, and its own switch in
            // this corner with it. See WayOutOverHostScreens.
            controls.reconsiderTheHostsScreens(w)
            // Nothing while the way out is an item of a bar of the
            // launcher's: the one over the guest is not drawn then, and a
            // touch in the bar's column or band goes through this window --
            // and past the guest's, which are the picture's size, and the
            // dialogue window, which is given the rest of the scene -- to the
            // launcher's window and the item. See WayOutInTheBar.
            if controls.inTheBar != nil { return [] }
            // Nothing while the way out is over the picture, or over such a
            // screen. A tap there is the game's -- the corner of a game's
            // screen is where its own pause button tends to be -- or the
            // screen's, and the press that is the launcher's is a hold, which
            // is watched from the window under it without taking the touch
            // until it is one. See GuestHoldToLeave.
            if controls.overlapping { return [] }
            // The readout is not among them, which is what lets it overhang
            // the picture at all: it answers no touch, so a finger that lands
            // on it goes through to the guest underneath exactly as if
            // it were not there.
            return [controls.close]
        }
        // The ring a hold draws round the way out, in this window and over the
        // SwiftUI that draws the control, because what fills it has to be the
        // render server: while a guest runs the main thread is inside
        // callGuest most of the time, and a ring that SwiftUI redrew a frame
        // at a time would stall with the game it is drawn over.
        if ring.superview !== w { w.addSubview(ring) }
        // Under everything the overlay draws, and touched by nothing: the
        // window lets every point through but the ones it claims, and the
        // band is none of them.
        if band.superview !== w { w.insertSubview(band, at: 0) }
        controls.follow(w)
        w.isHidden = false
        window = w
        watchTheBar()
        GuestHoldToLeave.watch(Ios32Runtime.guestWindows())
        // And the dialogue window, which says when what it holds changes:
        // the way out may be over a screen in it from then on. Heard for the
        // life of the process, since the window outlives a session; nothing
        // is done with it while no guest runs.
        if dialogueWatch == nil {
            dialogueWatch = NotificationCenter.default.addObserver(
                forName: Ios32DialogueWindowChangedNotification(), object: nil, queue: .main
            ) { _ in
                MainActor.assumeIsolated { GuestChromeWindow.shared.dialogueWindowChanged() }
            }
        }
        dialogueWindowChanged()
    }

    /// What the dialogue window holds has changed shape, or may have: a
    /// presentation in it began or ended, or it was laid out again by a turn.
    /// The hold is put on it -- a screen in it over the way out takes the
    /// touch there, so that is where a hold is watched -- and the way out
    /// asks again whether such a screen is over it. Neither under
    /// IOS32_WAY_OUT_OVER_HOST_SCREENS=0. See WayOutOverHostScreens.
    ///
    /// And a dialogue window made since the last answer is given the rest of
    /// the scene beside the vertical bar's column or below the band across
    /// the top, under the switch too, as the bridge gives it once it has been
    /// made (reconsiderTheBar).
    func dialogueWindowChanged() {
        guard let w = window, !w.isHidden else { return }
        controls.reconsiderTheBar(w)
        guard WayOutOverHostScreens.wanted else { return }
        GuestHoldToLeave.watch(WayOutOverHostScreens.dialogueWindows(beside: w))
        controls.reconsiderTheHostsScreens(w)
    }

    /// Gives the two windows of ours that cover the whole scene in front of
    /// the guest -- the bridge's dialogue window and the launch card -- the
    /// rest of it beside the vertical bar's column, or below the band across
    /// the top, while the way out is an item of that bar, and the whole scene
    /// back when it is not; `room` in `over`'s coordinates, which are the
    /// scene's. See WayOutInTheBar.
    ///
    /// The dialogue window is the bridge's and is fitted by the bridge as
    /// each presentation in it begins, so the room is put where the bridge
    /// reads it, on this window's layer (roomKey), as well as on the
    /// dialogue window there is now. Nothing is done while there is no room
    /// to give and none was given: the frames are the bridge's and the
    /// card's own then.
    func keepOutOfTheBar(_ room: CGRect?, over: UIWindow) {
        let value = room.map { NSValue(cgRect: $0) }
        let was = over.layer.value(forKey: Self.roomKey) as? NSValue
        if was != value { over.layer.setValue(value, forKey: Self.roomKey) }
        guard room != nil || was != nil else { return }
        let frame = room ?? CGRect(origin: .zero, size: over.windowScene?.windowSize ?? over.bounds.size)
        for d in WayOutOverHostScreens.dialogueWindows(beside: over) where d.frame != frame {
            d.frame = frame
        }
        LaunchIndicatorWindow.keep(in: frame)
    }

    /// Hears the launcher's window's word that its traits that decide the
    /// vertical bar's edge changed (UITraitCollection.
    /// systemTraitsAffectingVerticalBarEdge), and asks again then, a turn of
    /// the main queue later -- out of UIKit's trait update, where a change
    /// of SwiftUI's state would land in the middle of its own -- rather than
    /// at the next tick. The Duo closed, opened or turned changes the bar's
    /// edge, and with it which of the column, the band across the top and the
    /// way out over the guest there is; for the half second to the tick the
    /// item would be in a bar the black is over, with nothing drawn over the
    /// guest. The safe areas the band is read from follow the traits; one
    /// that changes a moment after them is taken at the tick. Until the
    /// overlay is taken down.
    private func watchTheBar() {
        guard Self.barWanted, #available(iOS 27.1, *),
              let root = GuestTransition.launcherRoot(), barWatch?.window !== root
        else { return }
        unwatchTheBar()
        let registration = root.registerForTraitChanges(UITraitCollection.systemTraitsAffectingVerticalBarEdge) {
            (_: UIWindow, _: UITraitCollection) in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    let chrome = GuestChromeWindow.shared
                    guard let w = chrome.window, !w.isHidden else { return }
                    chrome.controls.reconsiderTheBar(w)
                }
            }
        }
        barWatch = (root, registration)
    }

    private func unwatchTheBar() {
        guard let watch = barWatch else { return }
        barWatch = nil
        if #available(iOS 17.0, *), let registration = watch.registration as? any UITraitChangeRegistration {
            watch.window.unregisterForTraitChanges(registration)
        }
    }

    func hide() {
        guard !isTransitioning else { return }
        rate.stop()
        ring.end()
        // The dialogue window and the launch card given the whole scene
        // back, for what the next session or none raises in them.
        if let w = window { keepOutOfTheBar(nil, over: w) }
        unwatchTheBar()
        controls.stop()
        band.isHidden = true
        window?.isHidden = true
        window = nil
        // The status bar back for the list, now and not when UIKit next looks
        // for the window that decides it: the next boot measures the room a
        // phone app is told from the safe area, and a bar still hidden from
        // this session would give it twenty points the list does not have.
        // See LauncherModel.boot and HostStatusBar.
        GuestTransition.giveTheListItsBarBack()
    }

    /// Puts the overlay up again, new, as it was last shown: the next
    /// session's, for a restart. A launch has it put up by GuestChrome when
    /// the running app changes, and a restart does not change it -- the list
    /// is never shown in between (see LauncherModel.restart) -- so the
    /// restart asks here, after hide() has taken the last session's down.
    func showAgain() {
        guard let shownWith else { return }
        show(named: shownWith.title, onStop: shownWith.onStop, onRestart: shownWith.onRestart,
             onConvertAgain: shownWith.onConvertAgain)
    }

    /// Lays the era's band under the host's bar, across the top of the
    /// overlay at the bar's height, or takes it away. Black or grey as `look`
    /// says, and nothing for a look with no band or no look at all. See
    /// HostStatusBar.look.
    func layTheBand(_ look: HostStatusBar.Look?, height: CGFloat) {
        guard let w = window, let look, look.band != .none, height > 0 else {
            if !band.isHidden { band.isHidden = true }
            return
        }
        let frame = CGRect(x: 0, y: 0, width: w.bounds.width, height: height)
        if band.frame != frame { band.frame = frame }
        let colour: UIColor
        switch look.band {
        case .black: colour = .black
        case .translucentBlack: colour = UIColor.black.withAlphaComponent(0.5)
        case .grey, .none: colour = UIColor(white: 0.75, alpha: 1)
        }
        if band.backgroundColor != colour { band.backgroundColor = colour }
        if band.isHidden { band.isHidden = false }
    }

    /// Turns the readout on or off, from the settings tab, while a guest may
    /// already be running. On with no guest on the screen it samples nothing
    /// until there is one. See SystemInfoReadout.
    func setSystemInfoShown(_ on: Bool) { rate.setShown(on) }

    /// Re-fits the overlay over whatever the screen is now.
    ///
    /// It is made when the transition begins, and the turn the launcher asked
    /// for just before it -- see LauncherModel.launch -- is a request the scene
    /// finishes in its own time, so the size it was built with can be the one
    /// from before the rotation.
    func fitToScreen() {
        guard let w = window, let scene = w.windowScene else { return }
        w.frame = CGRect(origin: .zero, size: scene.windowSize)
    }
}

extension UIEdgeInsets {
    /// These less the others, side by side.
    fileprivate func less(_ others: UIEdgeInsets) -> UIEdgeInsets {
        UIEdgeInsets(top: top - others.top, left: left - others.left,
                     bottom: bottom - others.bottom, right: right - others.right)
    }
}

/// The push and pop the launcher shows around a guest.
///
/// A guest is a whole UIKit app that made its own key window, so there is no
/// navigation controller to hand this to and no view to attach a transition
/// to: the animation is applied to those windows themselves, and the
/// launcher's backdrop is animated alongside them so the two move as one.
///
/// The two ends are not symmetrical, and the boot is why. Nothing of ours draws
/// while Ios32Runtime's launch: has the main thread -- see LauncherModel.launch
/// -- so the push has to be finished before that call is made, and at that
/// moment there is no guest: what slides in is the backdrop and the bar, and
/// the guest's windows are placed one by one as they come up behind them. The
/// pop has a whole running app to take off the screen and takes it.
///
/// There are two shapes of it, and which one plays is decided by where the
/// person pressed rather than by anything about the app. A row is a line in a
/// list and the screen after it comes in from the side, which is what every
/// list on this phone does and what these two ends were written as. An icon is
/// not a line: it is a picture of the app sitting at a known place on the
/// glass, and what a home screen does with one is grow the app out of it and
/// shrink it back into it. Coming in from the right off an icon reads as the
/// wrong animation played by mistake, so the grid asks for the other one and
/// hands over the rectangle its icon is drawn in. A rectangle it does not have
/// -- the list, an app started by the harness with nobody looking -- is the
/// slide, which needs nothing to be true about the screen.
@MainActor
enum GuestTransition {
    static let duration = 0.35

    /// Where this session's guest is placed on the display.
    ///
    /// Held here rather than asked of the launcher because every place that
    /// wants it is a static call with no model in reach: the windows a guest
    /// raises arrive as notifications while the main thread is inside its
    /// launch, and the pop at the end is nobody's method either. Set once, at
    /// the start of a session -- see LauncherModel.boot.
    static var fit: ScreenFit = .automatic

    /// Whether the guest is still starting: LauncherModel.starting, kept
    /// here for the follower, which has no model in reach either. See
    /// GuestControls.place.
    static var guestIsStarting = false

    /// How thick the strip kept for the launcher's own controls is.
    ///
    /// Two numbers rather than one, because what has to fit in it is not the
    /// same in the two orientations. Across the top it is a forty-point disc
    /// with room to be padded off the edge of the glass. Down the trailing
    /// edge it is the disc and nothing else: the way out sits hard against the
    /// safe area on that side rather than padded in from it, so its own width
    /// is the whole of what the strip has to hold.
    ///
    /// It used to be the *width* of the frame counter's pill down there --
    /// sixty points, so that "60 fps" fitted beside the way out in a strip
    /// nothing of the guest was ever drawn in. That is twenty points of every
    /// landscape app's picture spent on an instrument, and the trade is the
    /// wrong way round: the readout is optional and the picture is the thing.
    /// So the readout is allowed over the guest now -- all three lines of the
    /// system information it has become -- and the strip is the way out's own
    /// width. See GuestChromeOverlay, where the readout is given a background
    /// dark enough to be read over artwork rather than only over the
    /// launcher's black.
    static let bandAcross: CGFloat = 44
    static let bandDown: CGFloat = GuestChromeOverlay.side

    /// Brings the guest's side of the screen in, and says when it is there.
    ///
    /// `completion` is the launcher's cue that the transition is over and the
    /// main thread may now be spent on the boot, so what it means is "a person
    /// is looking at the guest's side of this" -- which is exactly what the
    /// launch sequence is ordered around.
    ///
    /// `icon` is the rectangle the app's own icon is drawn in, in the window's
    /// coordinates, and giving one is what asks for the zoom instead of the
    /// slide. Nil from the list and from the harness.
    static func push(from icon: CGRect?, completion: @escaping () -> Void) {
        // Before anything of this session is on the screen: the black the
        // guest's side slides in over is the root's, and from here until the
        // session ends the root is below wherever a guest puts a window. See
        // lowerLauncherRoot.
        lowerLauncherRoot()
        let windows = sliding()
        for w in windows { layout(w) }
        // Where this ends, animated or not.
        func arrive() {
            // Fitted again at the end, because the turn the launcher asked for
            // before this slide began -- see LauncherModel.launch -- is a
            // request the scene may still have been finishing when the windows
            // were placed. This is where the finished screen is measured.
            GuestChromeWindow.shared.fitToScreen()
            for w in windows {
                layout(w); w.transform = resting(w); w.alpha = 1
                keepOutOfTheScenesResize(w)
            }
            completion()
        }
        // A standalone app has no list to come in over: the system has opened
        // it with an animation of its own, and a slide of black over black is
        // 0.35 s of its launch with nothing to see. The turn is the one thing
        // the length is still good for, where there is one to make.
        if Ios32Runtime.isStandalone(), !HostOrientation.isTurning { return arrive() }
        away(windows, icon)
        // A property animator and not +[UIView animateWithDuration:...]: a
        // guest of this era may put a category over those class methods, and
        // while it is installed the launcher's own slide would run the
        // guest's code. A category that keeps the animations block -- which
        // Swift hands over as non-escaping and checks on the way back -- ended
        // the launcher at the stop with "non-escaping closure has escaped".
        // No app of the era can know UIViewPropertyAnimator.
        UIViewPropertyAnimator.runningPropertyAnimator(
            withDuration: duration, delay: 0, options: [.curveEaseOut]
        ) {
            for w in windows { w.transform = resting(w); w.alpha = 1 }
        } completion: { _ in arrive() }
    }

    static func pop(to icon: CGRect?, completion: @escaping () -> Void) {
        let windows = sliding()
        GuestChromeWindow.shared.isTransitioning = true
        // A property animator for the reason push gives.
        UIViewPropertyAnimator.runningPropertyAnimator(
            withDuration: duration, delay: 0, options: [.curveEaseIn]
        ) {
            away(windows, icon)
        } completion: { _ in
            // Back to where they were before anything is torn down: a window
            // left holding a transform, or holding the alpha the zoom ended
            // on, would come back displaced or invisible if the same app is
            // started again.
            for w in windows { w.transform = resting(w); w.alpha = 1 }
            GuestChromeWindow.shared.isTransitioning = false
            GuestChromeWindow.shared.hide()
            completion()
        }
    }

    /// Fits a window of the guest's that the push did not place.
    ///
    /// Which is now every one of them, the app's first included: the push runs
    /// before launch: is called and so before the guest exists, and each window
    /// posts didBecomeVisible from inside the makeKeyAndVisible that raised it.
    /// GuestChrome hears those and this is where they arrive; settleGuestWindows
    /// below goes round again when the boot is over.
    ///
    /// That those are notifications and not turns is the whole reason this can
    /// work at all. A notification is a call on the thread that posted it, so
    /// it is the one thing of ours that still happens while the main thread is
    /// inside a launch -- which is what puts the app's splash on the screen at
    /// the size and place it belongs, rather than leaving it in the corner
    /// until the boot is over.
    ///
    /// The other half of the errand is the one it was written for: a guest is
    /// free to put up another window at any point later. A dashboard a game
    /// brings up from its title screen can be a UIWindow of its own. A window
    /// nothing has measured keeps the 320x480 frame and the identity transform
    /// and draws in the corner of the display. That corner is where the bar is,
    /// so a close button in such a window's top right is underneath the
    /// launcher's chrome and cannot be tapped.
    ///
    /// A window that already carries a transform has been through here before,
    /// which is what keeps this from fighting whatever it was left in the
    /// middle of.
    ///
    /// Only windows as big as a screen, because `layout` resizes to the guest's
    /// screen and a window the guest made smaller than any screen it could have
    /// been given is not one it means to fill.
    ///
    /// A window made with a bare `[[UIWindow alloc] init]` was read here as a
    /// case this test excludes, and it is not one. It comes out the size of the
    /// *host* display -- UIKit reads the real screen for `-init`, not the
    /// 320x480 the guest is told about -- so it is larger than any screen of
    /// the era and this test takes it. When such a window is painted a colour
    /// behind a small banner, confining it to the guest's rectangle is how a
    /// whole screen turns that colour, and leaving it alone would only have
    /// spread the same colour across the letterbox and the bar as well: by the
    /// time a window reaches here it is already the size of the phone. What
    /// that window is missing is the area it was meant to have -- none -- and
    /// that is given back in adoptWindow, which clears the background of a
    /// window the guest never framed. Fitting it is right once it is empty: the
    /// banner is a subview and belongs in the guest's rectangle at the guest's
    /// scale like everything else the app draws.
    ///
    /// Measured against the smallest screen of the era rather than against the
    /// guest's own, and short side against short side. A window built from an
    /// app's main nib carries the one screen that existed when it was drawn --
    /// upright, whichever way round the app runs -- so a landscape app's is
    /// 320x480 against a 480x320 screen, and against the guest's own screen as
    /// it came it failed both tests. It is the app's main window. Nothing
    /// showed while windows like it were the push's to place, where there was
    /// no test at all.
    ///
    /// `mayResize` is false for a window that arrives while the guest is still
    /// starting, and it is the difference between moving a window and reaching
    /// into the app. A transform and a centre leave the window's bounds alone,
    /// so the guest never learns of them; a resize is a bounds change and lands
    /// in the middle of whatever the app is building. Nothing here needs to know
    /// what an app would make of that, because it never used to happen: until
    /// the transition moved in front of the boot, no window of the guest's was
    /// touched at all until launch: had returned. Keeping the bounds alone is
    /// keeping that, and it costs only that a window the app made the wrong
    /// shape is letterboxed rather than corrected until settleGuestWindows.
    static func fitNewWindows(mayResize: Bool) {
        // Before a window is placed or laid out for the first time, so the
        // answer its views are given is the one they keep. See the definition.
        keepRootlessWindowsOutOfTheSafeArea()
        // And which windows are kept upright, so a new one is placed by the
        // answer and one placed before is turned, or no longer, at once. See
        // staysUpright.
        reconsiderUprightWindows()
        // First, and for every window rather than the ones placed below: a
        // window smaller than a screen is as much under the root as one that
        // fills it.
        keepLauncherRootUnderGuest()
        for w in Ios32Runtime.guestWindows()
        where !isPlaced(w) && (isScreenSized(w.bounds.size) || isSmall(w)) {
            place(w, resizing: mayResize)
        }
        GuestHoldToLeave.watch(Ios32Runtime.guestWindows())
    }

    /// Gives the windows the guest raised while it was starting the size they
    /// were kept from, now that it has stopped building into them.
    ///
    /// Called the moment launch: comes back, and again a transition's length
    /// later, once the rotation that follows it has finished. Unlike the above
    /// it does not pass over a window that has been placed already, because
    /// those are exactly the ones it is for: each was centred and scaled as it
    /// appeared and left at whatever size the app made it.
    static func settleGuestWindows() {
        // Before anything is measured or placed, because this is what may
        // change the answers: an app whose controller says UIKit would have
        // turned its view is moved to the landscape screen here, and the two
        // calls below then read the screen it has rather than the one it had.
        // See Ios32Runtime.reconsiderGuestRotation.
        //
        // Turned furniture counts only when it is something the app draws in,
        // and nothing unturned in the window is drawn with GL: the question
        // below is whether the view the app draws in has its quarter turn
        // already. A picture is not that view. An app may hang a turned splash
        // UIImageView on its window, and at the first settle that splash is all
        // the window holds -- the GL view goes in later, upright in a landscape
        // window, and one reported as "turned already" on the splash's account
        // is left there, a third of the picture cut off and the rest on its
        // side.
        Ios32Runtime.reconsiderGuestRotation(
            withTurnedFurniture: Ios32Runtime.guestWindows().contains { w in
                w.subviews.contains {
                    turnedFurniture.contains($0) && Ios32Runtime.turnOfOurs(on: $0) != 0 && !($0 is UIImageView)
                } &&
                    !w.subviews.contains { drawsUnturned($0) }
            })
        // Which windows are kept upright, asked after the screen is decided
        // -- the answer is for a guest handed the landscape one -- and before
        // anything is placed by it; the placements below place them. See
        // staysUpright.
        _ = Ios32Runtime.reconsiderUprightWindows()
        // Before any window is moved: a move is what changes a safe area.
        keepRootlessWindowsOutOfTheSafeArea()
        GuestChromeWindow.shared.fitToScreen()
        keepLauncherRootUnderGuest()
        for w in Ios32Runtime.guestWindows() where settlePlaces(w) {
            place(w, resizing: true)
        }
        for w in Ios32Runtime.guestWindows() {
            keepFurnitureToTheGlass(w)
            Ios32Runtime.settleViewsLeftUpright(in: w)
        }
        GuestHoldToLeave.watch(Ios32Runtime.guestWindows())
        undoEraTurns()
        adoptGuestRoots()
        settleGuestBars()
        // And the guest's controllers asked about its status bar, where they
        // are what decides it: the windows have their roots now, which is
        // when UIKit asked. See Ios32Runtime.askTheGuestAboutItsStatusBar.
        Ios32Runtime.askTheGuestAboutItsStatusBar()
        // Last, because each of the above may have turned something a film is
        // in -- the window, a controller's view, a root -- or taken a turn off
        // it, and a film is laid out by the turn it finds when it is laid out.
        // A window's own turn asks for this by itself; the views between a
        // film and its window do not.
        Ios32Runtime.layFilmsOutAgain()
    }

    /// Takes the era's quarter turn off a view whose window is now the long
    /// side across.
    ///
    /// The bridge turns a landscape controller's view the way UIKit did --
    /// swapped bounds and a quarter rotation -- while its window is upright
    /// (see tellControllerWhichWayUp), and marks it. A window can be laid on
    /// the landscape screen only afterwards: a guest may make its game window
    /// from the portrait UIScreen and keep it hidden until its first frame.
    /// There the turn is one too many -- the root adoption below gives the view
    /// the window's frame through the rotation, 768x1024 inside 1024x768, and
    /// the picture comes out on its side with a third of it off the edge. The
    /// bounds stay as they are, which is the landscape shape the guest has
    /// already drawn for; only the rotation goes.
    ///
    /// And the same turn where the guest made it itself. A guest that was
    /// not rotated through a root controller gave its view the window's size
    /// transposed and a quarter turn for the orientation the device reported,
    /// in the upright window of its day, and where its controller accepted
    /// the orientation UIKit's own turn set the transform outright to that
    /// very one. Its window laid on the landscape screen, the view is the
    /// window's size already and the turn is one too many in the same way:
    /// the window shows a 320x320 corner of a 480x320 menu on its side, and a
    /// third of the glass black. Only the window's content -- its own
    /// subview, or what a holder the window's size contains, which is where
    /// UIKit puts a root's view -- and only a turn that is neither the
    /// bridge's nor the launcher's; which views those are is
    /// Ios32Runtime.turnOneTooMany(of:in:)'s to say. Not for a guest that
    /// turns itself, whose window is turned as a whole and is upright inside.
    /// Before the root adoption, so the controller behind the view is adopted
    /// as any other is and not passed over for a turn it no longer has.
    static func undoEraTurns() {
        let landscapeScreen = !Ios32Runtime.guestTurnsItself()
        for w in Ios32Runtime.guestWindows() {
            let around = w.bounds.size
            guard around.width > around.height else { continue }
            var work: [UIView] = w.subviews
            while let v = work.popLast() {
                if landscapeScreen, carriesItsOwnTurn(v), let holder = v.superview,
                   holder === w || (abs(holder.bounds.width - around.width) < 0.5 &&
                                    abs(holder.bounds.height - around.height) < 0.5),
                   Ios32Runtime.turnOneTooMany(of: v, in: w) {
                    v.transform = .identity
                    v.frame = CGRect(origin: .zero, size: around)
                    NSLog("ios32: took the guest's own quarter turn off its %@: its window is %@ now",
                          NSStringFromClass(type(of: v)), NSCoder.string(for: around))
                    continue
                }
                if (v.layer.value(forKey: "ios32EraTurned") as? Bool) == true {
                    let inside = v.bounds.size
                    if abs(inside.width - around.width) < 0.5 &&
                        abs(inside.height - around.height) < 0.5 {
                        v.layer.setValue(nil, forKey: "ios32EraTurned")
                        v.transform = .identity
                        v.frame = CGRect(origin: .zero, size: around)
                        NSLog("ios32: took the era's turn off a guest's %@: its window is %@ now",
                              NSStringFromClass(type(of: v)), NSCoder.string(for: around))
                    }
                    continue
                }
                work.append(contentsOf: v.subviews)
            }
        }
    }

    /// Runs `then` on the turn after UIKit has run the blocks it keeps for
    /// after a Core Animation commit, `flushes` times over.
    ///
    /// What a root adoption leaves behind is in those blocks: the
    /// -viewDidDisappear: of the view the assignment took out of the window,
    /// and the end of the presentation that put it back. Nothing public says
    /// when they have run -- a root's presentation has no transition
    /// coordinator, and `isBeingPresented` is NO throughout -- but where they
    /// run is fixed: UIKit's own run loop observer, as the main run loop is
    /// about to wait. An observer ordered after it is called once they are
    /// done. A turn of the main queue is not that: a block queued from a timer
    /// can run in the same pass of the loop, before UIKit has flushed at all.
    static func afterUIKitFlushes(_ flushes: Int, then: @escaping () -> Void) {
        var left = flushes
        let activities = CFRunLoopActivity.beforeWaiting.rawValue | CFRunLoopActivity.exit.rawValue
        // UIKit's commit observer is ordered 2000000 and the one that runs the
        // deferred blocks just after it; this one comes after both.
        guard let observer = CFRunLoopObserverCreateWithHandler(
            kCFAllocatorDefault, activities, true, 3_000_000, { observer, _ in
                left -= 1
                guard left <= 0 else { return }
                CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes)
                DispatchQueue.main.async(execute: then)
            })
        else {
            DispatchQueue.main.async(execute: then)
            return
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
    }

    /// `IOS32_ROOTLESS_SAFE_AREA=0` leaves a guest window that has no root
    /// controller the safe area UIKit works out for it, as it was. See
    /// docs/debugging.md.
    private static let rootlessWindowsHaveNoSafeArea =
        ProcessInfo.processInfo.environment["IOS32_ROOTLESS_SAFE_AREA"] != "0"

    /// The guest windows `keepRootlessWindowsOutOfTheSafeArea` has seen. Weak,
    /// so a window goes from it when the guest lets it go. Read from the
    /// replaced getter, which UIKit calls on the main thread as it calls every
    /// layout method.
    ///
    /// Asked and written in a pool of its own, as every weak table here is
    /// that a guest's send can reach. Foundation reads a weak entry as a
    /// retain and an autorelease, and reads more of them than it is asked
    /// for: `contains` and `remove` the one they find, `add` the ones whose
    /// hash lands where it looks and all of them as the table grows. The
    /// getter runs inside any layout, a guest's included, and this file's
    /// placing inside the guest's `-makeKeyAndVisible`, which posts the
    /// notification GuestChrome hears; in the pool the guest has open, what
    /// was read stayed until the guest drained it. See g_ios32LiveWebViews in
    /// core/src/bridge/objc_bridge/standins_webview.mm.
    nonisolated(unsafe) private static let safeAreaLessWindows = NSHashTable<UIWindow>.weakObjects()
    private static var safeAreaAnswerInstalled = false
    private static var safeAreaLeftSaid = false

    /// Keeps a guest window that has no root view controller at a safe area
    /// of zero, wherever it is on the display and however that changes.
    ///
    /// A window with a root is dealt with in adoptGuestRoots: its root's view
    /// is handed the scene's insets and the controller's additional insets
    /// take them back. A window without one has nowhere to put a
    /// cancellation. Its views take their insets from the window, and the
    /// window's are the part of it that lies outside the scene's safe area,
    /// worked out again whenever the window or the scene moves. So a guest
    /// that put its one view straight on its window, as an app of iPhone OS 2
    /// did, had that view's safe area change under it -- and a view whose
    /// safe area changes is marked for layout.
    ///
    /// That is a -layoutSubviews the app's own device never sent. An app laid
    /// out once there can do all of its starting in it: its game object, its
    /// sound, its OpenAL device. An app that names its orientation while it
    /// launches is turned after its first layout, because the scene's turn
    /// arrives when the launch has returned; the window is then standing
    /// where the upright display had put it, half of it outside the turned
    /// one, its view's insets go from nothing to something, and the second
    /// layout opens a second device, gets none, and the app leaves.
    ///
    /// So the window answers zero for itself, and its views, asking it, are
    /// given zero each time: nothing changes and nothing is marked. That is
    /// also the truth of the matter. The window is the whole of the screen the
    /// guest was told it has, and the launcher has already kept it out of the
    /// system's insets -- see playfield.
    ///
    /// Answered by -[UIWindow safeAreaInsets] and for these windows alone:
    /// one the guest raised, seen here before it is first placed, for as long
    /// as it has no root. The getter is replaced once, for the process, and
    /// every other window gets what it got. A window is not given a class of
    /// its own for this, because the bridge reads a guest object's class.
    ///
    /// What is not known from here is whether UIKit asks the window through
    /// that getter for every view; it is the documented way to ask. So a
    /// window's own view that has a safe area all the same is said once, with
    /// the number, and that line in a log is this not having taken.
    static func keepRootlessWindowsOutOfTheSafeArea() {
        guard rootlessWindowsHaveNoSafeArea else { return }
        if !safeAreaAnswerInstalled {
            safeAreaAnswerInstalled = true
            let getter = #selector(getter: UIView.safeAreaInsets)
            guard let method = class_getInstanceMethod(UIWindow.self, getter) else { return }
            typealias Getter = @convention(c) (UIWindow, Selector) -> UIEdgeInsets
            let original = unsafeBitCast(method_getImplementation(method), to: Getter.self)
            let seen = safeAreaLessWindows
            let answer: @convention(block) (UIWindow) -> UIEdgeInsets = { window in
                if window.rootViewController == nil,
                   autoreleasepool(invoking: { seen.contains(window) }) { return .zero }
                return original(window, getter)
            }
            // On UIWindow itself, whether the method found was its own or
            // UIView's: either way the one replaced is the window's.
            class_replaceMethod(UIWindow.self, getter, imp_implementationWithBlock(answer),
                                method_getTypeEncoding(method))
        }
        for w in Ios32Runtime.guestWindows() {
            autoreleasepool {
                if !safeAreaLessWindows.contains(w) { safeAreaLessWindows.add(w) }
            }
            guard w.rootViewController == nil, !safeAreaLeftSaid,
                  let v = w.subviews.first(where: { $0.next === w && $0.safeAreaInsets != .zero })
            else { continue }
            safeAreaLeftSaid = true
            let e = v.safeAreaInsets
            NSLog("ios32: a guest window with no root answers no safe area, and its %@ has one "
                  + "of %.0f/%.0f/%.0f/%.0f all the same",
                  NSStringFromClass(type(of: v)), e.top, e.left, e.bottom, e.right)
        }
    }

    /// `views` with those of controllers in the order the guest put them into
    /// the window, each at a place one of them has.
    ///
    /// UIKit of before iOS 6 turned the first controller's view, wherever the
    /// app stacked it afterwards: on an iPhone 5, brought to the front, put in
    /// once more or with a later one's below it, the first was level in the
    /// landscape and the later one upright (fw.second.front.* in
    /// tools/devprobe). A game puts its GL view's controller in first, one of
    /// its pages' after it, and brings the GL view to the front. Taken by where
    /// they lie, the pages' controller, which knows no landscape, was the
    /// window's, and the game was played on its side.
    private static func asTheyCame(_ views: [UIView]) -> [UIView] {
        let came = views.map { v in
            (v.next as? UIViewController).map(Ios32Runtime.whenTheGuestPutIn) ?? 0
        }
        let places = views.indices.filter { came[$0] > 0 }
        var out = views
        for (place, from) in zip(places, places.sorted { came[$0] < came[$1] }) { out[place] = views[from] }
        return out
    }

    /// Whether `view` was in its window before it was its controller's: see
    /// ObjCBridge::aControllerIsGivenAView, which marks it.
    private static func wasInBeforeItsController(_ view: UIView) -> Bool {
        view.layer.value(forKey: "ios32InBeforeItsController") != nil
    }

    /// Gives the guest's window the view controller it never handed over.
    ///
    /// An app of this era ends its delegate with `[window addSubview:
    /// controller.view]` and leaves `rootViewController` nil -- the property
    /// arrived in iOS 4, after these apps were written, and every sample of
    /// 2009 showed the subview. UIKit still draws such a window perfectly
    /// well, so nothing about it looks wrong until something asks a question
    /// that only a controller can answer.
    ///
    /// A navigation bar asks one. Where its buttons go is decided by the
    /// layout margins of a private content view inside it, and UIKit derives
    /// those from the system's minimum layout margins -- which are established
    /// on a window *by its root view controller* and by nothing else. With
    /// none, the margins come out zero: a right-hand button sits hard against
    /// the right edge of the screen with part of it off the screen entirely,
    /// and a left-hand button against the left edge the same way. With one,
    /// they come out 16 and the buttons sit where they have sat since 2007.
    /// There is no way to set them directly; UIKit raises "attempting to change
    /// layout margins of a private view".
    ///
    /// Adopting the controller the guest already built costs nothing, because
    /// its view is the window's subview already -- UIKit finds it in place and
    /// leaves it there. What it does bring is a safe area: UIKit hands a root
    /// view controller the *scene's* insets rather than the window's, so this
    /// window -- fitted below the launcher's own bar, with insets of its own of
    /// zero -- was given a top inset of 62 and the guest's content moved down
    /// by that much and lost the bottom of itself behind the tab bar. So the
    /// inset is measured and then cancelled, which is what leaves the guest
    /// laid out exactly as it was: `0,44 320x387` under a 44-point bar, the
    /// arithmetic of 2009.
    ///
    /// Measured each time rather than remembered, and by zeroing the
    /// cancellation first: the natural inset changes with the device and the
    /// orientation, and a stale correction is a gap or a clipped edge that
    /// only appears after a rotation.
    static func adoptGuestRoots() {
        for w in Ios32Runtime.guestWindows() {
            if w.rootViewController == nil {
                // The responder chain is the way back from a view to the
                // controller that owns it, and here it is the only way: see
                // `controllers(in:)`, which reaches the guest's controllers the
                // same way for the same reason.
                let had = w.subviews
                var passedOne = false
                for sub in asTheyCame(had) {
                    // Not a view the guest is keeping hidden. An app may hang
                    // a controller's view on its window for later -- a tab bar
                    // controller of screens of its own, hidden until a
                    // button is pressed -- and what it has on the screen is
                    // views of its own beside it. Adopted, that controller was
                    // told it had appeared, and a child's -viewWillAppear:
                    // then did what it does when its screen is really opened:
                    // hid the game's drawing view, which nothing brings back
                    // because nothing was opened. The device sent that
                    // controller nothing here and gave the window no root. A
                    // view shown later is looked at again at the next settle,
                    // and a shown controller's view further along is adopted
                    // in its place.
                    guard !sub.isHidden else { continue }
                    // Nor one its window left upright: see left_upright.mm.
                    guard sub.layer.value(forKey: "ios32LeftUpright") == nil else { continue }
                    guard let vc = sub.next as? UIViewController else { continue }
                    // Nor one that was there before it was its controller's: the
                    // window of its day never heard of that one. See
                    // ObjCBridge::aControllerIsGivenAView.
                    guard !wasInBeforeItsController(sub) else { continue }
                    // Nor that of a controller the guest has let go of, which is
                    // on its way out. See ObjCBridge::sweepRootsLetGo.
                    guard !Ios32Runtime.guestHasLetGo(of: vc) else { continue }
                    // Nor a view UIKit would stretch over the guest's other
                    // views: see wouldBeStretchedOverASibling.
                    guard !wouldBeStretchedOverASibling(sub, in: w) else {
                        passOverItsOwnSize(sub, of: vc, in: w)
                        continue
                    }
                    // Nor a view the guest has turned itself, which is told it
                    // appeared and left where it is -- with the bounds the
                    // window of its day gave it, where the guest left those to
                    // the window. See passOverItsOwnTurn.
                    guard !carriesItsOwnTurn(sub) else {
                        passOverItsOwnTurn(sub, of: vc, first: !passedOne, in: w)
                        passedOne = true
                        continue
                    }
                    // Without telling the guest its controllers left: they
                    // are back in the window before this returns, and a
                    // guest that stops its game in -viewWillDisappear: would
                    // stop for good.
                    Ios32Runtime.controllersAreMoved(in: w)
                    Ios32Runtime.quietGuestDisappearance(true)
                    holdingItsTurnedViews(w, but: sub) {
                        Ios32Runtime.resize(sub, to: w.bounds.size) { w.rootViewController = vc }
                    }
                    Ios32Runtime.quietGuestDisappearance(false)
                    // And noted as a root that is the launcher's doing. The
                    // device's window had none, and what UIKit turned in a
                    // window with no root is not what it turned for a root:
                    // see +controllerTurnsItsView:inWindow:.
                    Ios32Runtime.noteAdoptedRoot(vc, in: w)
                    // And told which way up it is, as the window of its day
                    // told the controller of the first controller-backed
                    // view put into it: -willRotate, -willAnimateRotation
                    // and -didRotate, where it accepts the landscape the
                    // interface is in. The bridge sends those when the guest
                    // asks a controller for its -view, and a guest that
                    // gave the controller a view with -setView: and added
                    // that view to its window by reference never asks. One
                    // game's controller lines its touch receiver up with its
                    // GL picture in -willAnimateRotation and nowhere else;
                    // never told, the receiver stayed upright in a window
                    // laid the long side across and every press landed a
                    // quarter turn from the button it was aimed at. Once a
                    // controller, whoever asks first: the bridge keeps the
                    // count, and waits for the view to be in its window.
                    Ios32Runtime.tellAdoptedRootWhichWayUp(vc)
                    // And then told that it appeared, which UIKit does not do
                    // for it. The view was in the window before the controller
                    // owned it, so there is no appearance transition to run and
                    // UIKit runs none -- leaving the controller in the state it
                    // starts in, which is "not visible". A navigation
                    // controller under one of those pushes *without animating*,
                    // whatever it was asked for: a list changes screens in a
                    // single frame, and a recording of one such transition held
                    // 4 frames where the launcher's own holds 110. Saying so
                    // ends the cycle and the transitions come back.
                    //
                    // Said below rather than here, and only where UIKit really
                    // ran nothing. On a window that is already on the screen
                    // the assignment starts a cycle of its own -- it lifts the
                    // view into a transition view and a drop shadow and sends
                    // viewWillDisappear: and viewWillAppear: around the move --
                    // and that cycle is still open at this point. A second
                    // `begin` takes the count from one to two and the `end`
                    // brings it back to one rather than to zero, so the
                    // viewDidAppear: UIKit owed is never sent at all. The log
                    // line is UIKit's own: "Unbalanced calls to begin/end
                    // appearance transitions".
                    //
                    // Anything the assignment *removed* put back where it
                    // was. UIKit takes out the view it thinks was the old
                    // root, and an app that hung a second view on its window
                    // -- a splash still fading, an ad banner -- must not lose
                    // it.
                    //
                    // Removed, and not merely somewhere else. On an iPad this
                    // test used to read `superview !== w`, and UIKit does not
                    // only remove: setting a root on a visible window there
                    // wraps the new root's view in a transition view and a
                    // drop shadow of its own. So the guest's own view was
                    // pulled back out of that wrapper into the window, and the
                    // wrapper stayed -- empty, clear, the size of the guest,
                    // and on top of it. The app was drawn perfectly and
                    // answered nothing: every touch stopped at
                    // `UIWindow -> UITransitionView -> UIDropShadowView ->
                    // UIView`. That is the same three views the tablet fault
                    // on iOS 26 ended at, which is why the trait override
                    // there looked like the whole answer -- it stops the
                    // wrapper being built at all, and only from iOS 17.
                    for (i, v) in had.enumerated() where v.superview == nil {
                        w.insertSubview(v, at: min(i, w.subviews.count))
                    }
                    // And all of them in the guest's order again, the wrapper
                    // UIKit built standing in for the view it wraps. UIKit
                    // adds the wrapper on top, and putting back what it
                    // removed by index lands each view an index off once the
                    // wrapper has moved the count -- while the guest chose
                    // every one of those places. A game may hang a controller's
                    // plain view on the window and send it behind its GL view;
                    // wrapped and put back an index off, it comes up over the
                    // game, clear and full-size, and every tap lands in it.
                    for v in had {
                        var top: UIView? = v
                        while let up = top?.superview, up !== w { top = up }
                        if let top, top.superview === w { w.bringSubviewToFront(top) }
                    }
                    // The view still sitting straight in the window is what
                    // says UIKit ran no cycle of its own, which is the case
                    // the pair was written for: a window that is not on the
                    // screen yet when its root is adopted.
                    if vc.view.superview === w {
                        vc.beginAppearanceTransition(true, animated: false)
                        vc.endAppearanceTransition()
                    } else {
                        // And where UIKit did run one, saying so directly,
                        // because that cycle never finishes. Its own
                        // "Unbalanced calls to begin/end appearance
                        // transitions" is the notice: the count went to one on
                        // the move and never came back to zero, so the
                        // -viewDidAppear: it owed is never sent at all.
                        //
                        // What that costs is whatever the app does there. A
                        // guest whose -viewDidAppear: is the only thing that
                        // takes down the full-screen image it hangs over its
                        // own scene keeps that artwork on the glass for ever,
                        // with the game running underneath it.
                        //
                        // Two other answers were tried first and neither works:
                        // making the pair above conditional (which is what it
                        // now is, and changed nothing on its own), and setting
                        // the root before the window is shown, which cannot be
                        // done because giving a window a scene is what shows
                        // it.
                        //
                        // Sent on the next turn, so UIKit's own move has
                        // committed first, and only down this path -- a window
                        // whose root *we* adopted. An app that sets its own
                        // root never comes through here, and UIKit completes
                        // its cycle for that one normally.
                        //
                        // As a transition and not as a bare -viewDidAppear:.
                        // Calling the method runs the app's code and nothing
                        // else: UIKit's own idea of whether the controller has
                        // appeared does not move, and a UINavigationController
                        // that has not appeared runs no appearance transitions
                        // for anything pushed onto it. A menu that hides the
                        // bar in -viewWillAppear: and pushes a detail screen
                        // that puts it back in its own is left with no bar and
                        // no way back, because the second -viewWillAppear:
                        // never arrives. The pair is balanced here because by
                        // this turn UIKit's count is already zero; an unmatched
                        // `end` alone was tried first and took the Unbalanced
                        // warning from one to two, which is what said the count
                        // was zero.
                        //
                        // "By this turn" is not a turn of the main queue,
                        // though. The move leaves two things for after the
                        // next Core Animation commit -- the -viewDidDisappear:
                        // of the view it took out, and the presentation's own
                        // end -- and a pair sent ahead of the first is undone
                        // by it: the controller's `begin` lands on the
                        // presentation's open cycle, and the disappearance
                        // then marks it gone, so neither end sends the
                        // -viewDidAppear:. A block queued from here could run
                        // before UIKit flushed or after it depending on the
                        // pass of the run loop it landed in, which is why it
                        // held on one build and failed on the next, and on a
                        // phone held some launches and not others: an app
                        // that starts its update timer there never started
                        // it, and what that timer winds down stayed wound
                        // up. So the pair goes after UIKit's second flush
                        // since the move, which is after both of them.
                        let complete = { [weak vc] in
                            guard let vc, vc.viewIfLoaded?.window != nil else { return }
                            NSLog("ios32: %@ is told it appeared, now that UIKit's move of it is done",
                                  String(describing: type(of: vc)))
                            vc.beginAppearanceTransition(true, animated: false)
                            vc.endAppearanceTransition()
                        }
                        afterUIKitFlushes(2, then: complete)
                    }
                    break
                }
            }
            guard let vc = w.rootViewController else { continue }
            guard let rootView = rootView(of: vc, in: w) else { continue }
            // A phone's environment, because a guest is a phone's app.
            //
            // UIKit draws its own furniture from the traits of the view it is
            // in, not from what the app believes: on an iPad it gives a
            // UITabBarController the tablet presentation, and in iOS 26 that
            // puts a transition view and an empty container over the content.
            // A guest's form is then under it -- drawn, because the container
            // is clear, and unreachable, because the hit test stops at it:
            // every control in the app ignores a tap while the launcher's own
            // way back, a window level higher, still works.
            //
            // The guest is told it is on a phone as well -- see the
            // userInterfaceIdiom answer in objc_bridge -- but that is only the
            // half the app asks. This is the half UIKit asks itself, and both
            // are needed: one keeps the app on its phone code paths, the other
            // keeps UIKit's furniture the shape those paths were written for.
            // A guest's window is 320 points wide whatever it is on, which is
            // compact by every measure UIKit uses.
            //
            // Except a guest that runs as an iPad -- an iPad-only app, or a
            // universal one on an iPad -- which has been told it is on an iPad
            // and given a 768x1024 screen: its furniture is the tablet's, and
            // telling UIKit otherwise here undid what the bridge told the
            // guest for the root's whole subtree.
            if #available(iOS 17.0, *) {
                let pad = Ios32Runtime.guestIsPad()
                vc.traitOverrides.userInterfaceIdiom = pad ? .pad : .phone
                vc.traitOverrides.horizontalSizeClass = pad ? .regular : .compact
            }
            // The rotation UIKit used to do, which nothing does here.
            //
            // Until iOS 8, an app whose Info.plist named only landscape kept a
            // portrait window and UIKit gave its root controller's view the
            // swapped bounds and a quarter turn. So the app read the portrait
            // UIScreen, swapped it itself, and drew a landscape scene into a
            // landscape layer -- and a CAEAGLLayer on that view was landscape
            // too. This side turns the whole window instead, which is right for
            // an app that rotates its own world and wrong for one that expected
            // UIKit to do it: the window came out landscape, the view inside it
            // stayed the portrait shape its nib recorded, and a 1136x640
            // glViewport went into a 640x1136 drawable -- everything past the
            // first 640 pixels off the end, the picture a quarter turn from the
            // interface, and touches nowhere near what was drawn.
            //
            // Only when the two are transposes of each other, which is the
            // rotation case and nothing else. A guest whose root view is
            // deliberately smaller than its window -- a menu over a background,
            // a controller added at a frame of its own -- is left alone.
            turnToTheWindow(rootView, in: w)
            // Not measured again where nothing has moved since it last was.
            // Measuring means taking the cancellation off and laying the
            // window out, and that layout is the guest's: its views are laid
            // out with the safe area it was never meant to see, then dirtied
            // again when the cancellation goes back. The settle after the
            // launch did exactly that to a window it had not moved, and a guest
            // that makes its framebuffer and loads its game in its view's
            // -layoutSubviews loaded twice and raised the second time. The
            // window's place and turn are what the natural inset follows, and
            // the cancellation still being the one that was put there says
            // nobody else has touched it.
            //
            // And the scene's own insets, which the natural inset is: they
            // change under a window that has not moved when the host's status
            // bar is hidden or shown over a guest the display's shape, which
            // is placed the same either way (see HostStatusBar). A
            // cancellation kept from before would hand the guest's root the
            // twenty points the bar came back with.
            let sceneInsets = hostSafeAreaInsets(w)
            if let last = safeAreaCancelled.object(forKey: vc),
               last.frame == w.frame, last.transform == w.transform,
               last.scene == sceneInsets,
               last.applied == vc.additionalSafeAreaInsets.less(forItsBar(vc)) {
                continue
            }
            if vc.additionalSafeAreaInsets != forItsBar(vc) {
                vc.additionalSafeAreaInsets = forItsBar(vc)
                w.layoutIfNeeded()
            }
            takeBackTheSafeArea(of: vc, view: rootView, in: w, scene: sceneInsets)
        }
    }

    /// The view of a window's root controller, or nil where there is nothing to
    /// arrange.
    ///
    /// A window the guest keeps hidden has its root's view made when it is shown, as on
    /// a device, and may never be: the one a main storyboard's controller goes into
    /// stays hidden where the app shows a window of its own, and asked here that
    /// controller ran its -viewDidLoad for a screen nobody sees.
    ///
    /// And a controller whose -loadView failed in the guest has no view at all: UIKit
    /// answers its `view` with nil, and an implicitly unwrapped read of it would trap in
    /// the launcher.
    private static func rootView(of vc: UIViewController, in w: UIWindow) -> UIView? {
        w.isHidden ? vc.viewIfLoaded : vc.view as UIView?
    }

    /// The inset a controller has for its own navigation bar, which is not the
    /// scene's and stays (see Ios32Runtime.insetForTheBar).
    private static func forItsBar(_ vc: UIViewController) -> UIEdgeInsets {
        UIEdgeInsets(top: Ios32Runtime.insetForTheBar(of: vc), left: 0, bottom: 0, right: 0)
    }

    /// Takes off a root's view the safe area it is handed as it stands, and
    /// notes what was taken and where the window was.
    private static func takeBackTheSafeArea(of vc: UIViewController, view: UIView,
                                            in w: UIWindow, scene: UIEdgeInsets?) {
        let bar = forItsBar(vc)
        let before = view.safeAreaInsets
        let taken = bar.less(before.less(vc.additionalSafeAreaInsets))
        if vc.additionalSafeAreaInsets != taken {
            vc.additionalSafeAreaInsets = taken
        }
        safeAreaCancelled.setObject(
            SafeAreaCancelled(frame: w.frame, transform: w.transform,
                              applied: vc.additionalSafeAreaInsets.less(bar), scene: scene,
                              before: before),
            forKey: vc)
    }

    /// The same for the controllers the guest put into a window after its launch,
    /// which no settle has met: the root of a new window, the next screen's in the
    /// old one, or one whose view was added to a view. The navigation bar of one
    /// stood as far down the window as the display's sensor housing is high, and
    /// its page began below that. And for one that was met and is handed another
    /// inset since: see installTheWatchOnTheSafeArea in call_guest.mm.
    ///
    /// UIKit hands a controller that is no child of another's the scene's insets
    /// wherever its view is, whatever was taken off the controller around it. A
    /// presented one is the bridge's: see keepControllerOutOfTheSafeArea.
    private static func takeBackTheSafeArea(ofNewOnesAmong all: [UIViewController], in w: UIWindow) {
        guard !guestIsStarting, !w.isHidden else { return }
        for vc in all where vc.parent == nil && vc.presentingViewController == nil {
            let bar = forItsBar(vc), taken = vc.additionalSafeAreaInsets.less(bar)
            guard let view = vc.viewIfLoaded, view.window === w, view.safeAreaInsets != bar else { continue }
            if taken != .zero {
                guard let last = safeAreaCancelled.object(forKey: vc), last.applied == taken,
                      last.before != view.safeAreaInsets else { continue }
            }
            takeBackTheSafeArea(of: vc, view: view, in: w, scene: hostSafeAreaInsets(w))
        }
    }

    /// Whether a view has a transform the guest put on it: anything but the
    /// identity, short of the quarter turn the bridge gives a landscape
    /// controller's view and marks (see undoEraTurns) and the one this file
    /// gives furniture a window kept (see turnWhatTheWindowKept), and the one
    /// a view left upright has from the bridge (see left_upright.mm).
    private static func carriesItsOwnTurn(_ v: UIView) -> Bool {
        !v.transform.isIdentity
            && (v.layer.value(forKey: "ios32EraTurned") as? Bool) != true
            && !turnedFurniture.contains(v)
            && v.layer.value(forKey: "ios32LeftUpright") == nil
    }

    /// What adoptGuestRoots does with a controller whose view the guest has
    /// turned itself, in place of making it the window's root.
    ///
    /// A guest of the time with no root controller to be rotated through can
    /// make its own controller's view landscape by hand: a square of 480x480
    /// with a quarter turn on it, added to its upright key window, and beside
    /// it a library's dashboard turned the same way at 480x320. That is a
    /// finished arrangement and the window under it is the upright one it was
    /// written for. Given to the window as its root, UIKit takes the game's
    /// controller for a landscape one and transposes the window to suit, the
    /// settle puts the window back the shape the guest's screen is, and the
    /// dashboard beside it is autoresized on the way and comes out 160x640,
    /// the prompt inside it 640x160 with its buttons laid out for 480x320
    /// hanging off the end -- a prompt nobody could answer. The device gave
    /// such a window no root.
    ///
    /// The turn the bridge itself put on a landscape controller's view is not
    /// the guest's and is no reason: that view is adopted as it always was,
    /// and undoEraTurns is what takes its turn off again. See
    /// carriesItsOwnTurn.
    ///
    /// The controller is still told that it appeared, once, which is the
    /// other thing an adoption did for it and the device did too: until iOS 5
    /// a controller whose view went straight into a window was sent
    /// -viewWillAppear: and -viewDidAppear: by the window. Only the `first`
    /// such view at each settle, the one that would have been adopted -- one
    /// behind it is told when it comes to the front of that queue, as it was
    /// when adoption was what told it -- and the views behind it are still
    /// looked at for a controller the window can have.
    ///
    /// And it is given its bounds, where it left those to the window. That
    /// window rotated the controller of the first controller-backed view put
    /// into it, and rotating was the quarter turn and the window's size
    /// transposed for the view's bounds, both. A library's panel frames its
    /// view with the window's bounds, 320x480 out of its nib, sets the turn
    /// for the interface orientation itself, and lays nothing else out: the
    /// 480x320 its content is autoresized to came from the window. Adoption
    /// used to give it that by the way -- UIKit sizes a root's view to its
    /// holder through the turn -- and passed over with nothing else done, the
    /// view stayed 320x480 turned, its panel placed for the upright shape and
    /// the bottom of it off the screen. Which views are owed this is
    /// Ios32Runtime.turnedBounds(of:in:)'s to say, and it says no to a view
    /// the guest finished itself: the square above and the dashboard already
    /// 480x320 are left exactly as they were. Before the controller is told
    /// it appeared, as the window turned a view before it showed it, and
    /// through -setBounds: and -setCenter:, which is what a view of the day
    /// heard and what runs its subviews' masks. holdingItsTurnedViews keeps
    /// the new shape through the window's later resizes.
    private static func passOverItsOwnTurn(_ view: UIView, of controller: UIViewController,
                                           first: Bool, in w: UIWindow) {
        guard first, !toldOwnTurns.contains(view) else { return }
        toldOwnTurns.add(view)
        let transposed = Ios32Runtime.turnedBounds(of: view, in: w)
        if transposed != .zero {
            NSLog("ios32: gave a guest's %@'s view %@, its window's size transposed, "
                  + "as the window of its day did: the guest turned it itself and "
                  + "left it %@",
                  String(describing: type(of: controller)),
                  NSCoder.string(for: transposed), NSCoder.string(for: view.bounds.size))
            view.bounds = CGRect(origin: .zero, size: transposed)
            view.center = CGPoint(x: w.bounds.midX, y: w.bounds.midY)
        }
        NSLog("ios32: a guest's %@ is not made its window's root: its view "
              + "carries a turn of the guest's own; it is told it appeared",
              String(describing: type(of: controller)))
        controller.beginAppearanceTransition(true, animated: false)
        controller.endAppearanceTransition()
    }

    /// Whether making this view's controller its window's root would have
    /// UIKit stretch the view over something else the guest shows there.
    ///
    /// A root's view is given its window's size, and the device, which gave
    /// such a window no root, left every view the size the guest made it. A
    /// library that wants a controller to present from makes a bare one, sets
    /// its view's frame to nothing and adds it above the game's GL view:
    /// adopted, that view was the window's size, clear, and took every touch
    /// meant for the game under it. An app with a bar of its own along the
    /// bottom makes its navigation controller's view short enough to leave
    /// the bar showing: adopted, the view grew over the bar. A view passed
    /// over is looked at again at each settle, and a later view that fills
    /// the window is still adopted.
    ///
    /// Not a view that fills the window already, which the assignment leaves
    /// the size it is: the window's size, or that less the 20 points of a
    /// status bar -- a controller's view made from -applicationFrame, or laid
    /// out in a nib under a bar -- and either way round, since a landscape
    /// app's view may be the transpose of an upright window and the other way
    /// about (see turnToTheWindow). Larger counts as filling.
    ///
    /// And not a smaller view that has the window to itself: growing covers
    /// nothing, and such a view is adopted as it always was. What decides is
    /// another view of the guest's in the window, shown, that is not wholly
    /// inside this one -- beside it, under it or around it. UIKit's own
    /// containers for a presentation are not the guest's and are not counted.
    private static func wouldBeStretchedOverASibling(_ sub: UIView, in w: UIWindow) -> Bool {
        let inside = sub.bounds.size
        let around = w.bounds.size
        let bar: CGFloat = 20.5
        if inside.width >= around.width - bar, inside.height >= around.height - bar {
            return false
        }
        if inside.width >= around.height - bar, inside.height >= around.width - bar {
            return false
        }
        let own = sub.frame.insetBy(dx: -0.5, dy: -0.5)
        return w.subviews.contains { other in
            guard other !== sub, !other.isHidden, other.alpha > 0.01,
                  !other.bounds.isEmpty else { return false }
            // UIKit's containers by their classes' names, which the SDK does
            // not declare; why by name, see isPresentationFurniture in
            // core/src/bridge/objc_bridge/run_loop_chrome.mm.
            let name = NSStringFromClass(type(of: other))
            if name.hasPrefix("UITransitionView") || name.hasPrefix("UIDropShadowView")
                || name.hasPrefix("UIDimmingView") || name.hasPrefix("_UI") {
                return false
            }
            return !own.contains(other.frame)
        }
    }

    /// What adoptGuestRoots does with a controller whose view it has passed
    /// over for its size: says so, and tells the controller it appeared, once.
    ///
    /// The window of the day told the controller of a view put straight into
    /// it that it had appeared, whatever the view's size, and an adoption did
    /// the same here (see passOverItsOwnTurn). Nothing else is done to it: the
    /// view keeps the frame the guest gave it and the place it has among the
    /// window's views.
    private static func passOverItsOwnSize(_ view: UIView, of controller: UIViewController,
                                           in w: UIWindow) {
        guard !toldOwnSizes.contains(view) else { return }
        toldOwnSizes.add(view)
        NSLog("ios32: a guest's %@ is not made its window's root: its view is %@ in a "
              + "window of %@ and would be stretched over the %d other view(s) the guest "
              + "shows there; it is told it appeared",
              String(describing: type(of: controller)), NSCoder.string(for: view.frame),
              NSCoder.string(for: w.bounds.size), w.subviews.count - 1)
        controller.beginAppearanceTransition(true, animated: false)
        controller.endAppearanceTransition()
    }

    /// The views adoptGuestRoots has passed over for their size and told
    /// their controllers of, so that each is told and logged once and not at
    /// every settle. Weak, because they are the guest's.
    private static let toldOwnSizes = NSHashTable<UIView>.weakObjects()

    /// The turned views adoptGuestRoots has passed over and told their
    /// controllers of, so that each is told once and not at every settle.
    /// Weak, because they are the guest's.
    private static let toldOwnTurns = NSHashTable<UIView>.weakObjects()

    /// Where each adopted root's safe area was last cancelled, and with what.
    /// See adoptGuestRoots. Weak on the controller, so an entry goes with it
    /// and an address used again is not taken for the one it had.
    private final class SafeAreaCancelled {
        let frame: CGRect, transform: CGAffineTransform, applied: UIEdgeInsets
        let scene: UIEdgeInsets?
        /// What the view said its insets were before that was done. A view that
        /// is being covered goes on saying so for a while after it.
        let before: UIEdgeInsets
        init(frame: CGRect, transform: CGAffineTransform, applied: UIEdgeInsets,
             scene: UIEdgeInsets?, before: UIEdgeInsets) {
            self.frame = frame
            self.transform = transform
            self.applied = applied
            self.scene = scene
            self.before = before
        }
    }
    private static let safeAreaCancelled =
        NSMapTable<UIViewController, SafeAreaCancelled>.weakToStrongObjects()

    /// Gives a view the shape its window has, when the two are transposes.
    ///
    /// The root view and, separately, whatever the guest is drawing into. They
    /// are the same view where the GL view *is* the controller's view, and they
    /// are two views apart under Unity: UnityViewController_IOS6's own view
    /// came out landscape with the window while the GL view inside it stayed
    /// 320x568, so the drawable was portrait, the viewport matched it, and the
    /// picture was a quarter turn from the interface. Unity reads the screen
    /// and swaps it for landscape itself, exactly as the apps of its era did,
    /// and then expects UIKit to have turned the view under it.
    ///
    /// Found by its layer rather than by its class, because the class is the
    /// guest's and the layer is ours: a guest's CAEAGLLayer is a CAMetalLayer
    /// here, or a real CAEAGLLayer under the OpenGL ES backend, and either way
    /// it is the surface whose shape has to be the window's.
    private static func turnToTheWindow(_ v: UIView, in w: UIWindow) {
        // Not a view that has already turned itself, which is the other half
        // of the same story: a Unity view can arrive 320x568 inside a 568x320
        // window and be a transpose by every measure -- and carry a quarter
        // turn of its own, so it is already the right way up and turning it
        // again would put it back on its side. A view UIKit would have rotated
        // is one the app left alone.
        guard v.transform.isIdentity else { return }
        // Nor one inside a view that has: the bridge turns a root controller's
        // view the way UIKit did for an app that asked to be rotated (see
        // tellControllerWhichWayUp), and the GL view under it is then the
        // window's transpose because it is meant to be. Given back the portrait
        // shape here, it draws a landscape picture squeezed into it.
        var above = v.superview
        while let a = above, a !== w {
            if !a.transform.isIdentity { return }
            above = a.superview
        }
        let inside = v.bounds.size
        let around = w.bounds.size
        // Nor yet, while the window is the long side across on a guest screen
        // that is upright. That is no shape the window rests in: UIKit lays a
        // window out for its landscape scene as a root controller is handed to
        // it, and the settle gives it the guest screen's upright shape again
        // with a turn (see place). Between the two the guest's upright GL view
        // is the window's transpose, and turned here it was laid out the long
        // side across and, a settle later, upright again: two layouts where
        // the device, whose window never left the upright shape, made one. A
        // view that starts its engine's thread from -layoutSubviews started
        // it twice and raised. Nothing is noted on the layer either, since
        // what would be noted is the shape of a window that is about to go.
        // The bridge waits the same state out before it turns a controller's
        // view: see tellControllerWhichWayUp.
        let told = Ios32Runtime.guestScreenSize()
        if told.height > told.width, around.width > around.height + 0.5 {
            if ProcessInfo.processInfo.environment["IOS32_TURNWATCH"] != nil {
                NSLog("ios32: turnToTheWindow leaves %@ %@ in %@: the guest's screen is "
                      + "upright and the window has not been put back",
                      NSStringFromClass(type(of: v)), NSCoder.string(for: inside),
                      NSCoder.string(for: around))
            }
            return
        }
        // A GL view already the shape of a landscape window, that no
        // controller UIKit would have turned owns, of a guest that has said
        // it draws its world turned.
        // On a device that window was portrait -- windows never turned before
        // iOS 8 -- and the view made from its bounds was portrait with it, so
        // a guest that sets the bar to landscape and rotates its projection
        // was drawing the right way up. Given the landscape window, it drew
        // its quarter turn into a landscape surface: an app whose menus are
        // UIKit's, turned by UIKit, and whose cocos2d scene goes into an
        // EAGLView it puts straight into the window at the window's bounds, had
        // that scene come up on its side. Noted with the portrait shape it
        // would have had, and nothing more: the renderer gives it that shape
        // and the turn only if the guest goes on drawing turned. See
        // watchTheTurn.
        //
        // Owned is not turned here either. A view made the window's shape
        // because its controller is the window's root is such a view where
        // UIKit of the guest's years left that root upright: a root that
        // answers -shouldAutorotate with a no, from iOS 6, whose game draws
        // its quarter turn into the 640x1136 surface of a GL view it made
        // 320x568. See aTurnedControllerOwns.
        if ProcessInfo.processInfo.environment["IOS32_TURNWATCH"] != nil {
            NSLog("ios32: turnToTheWindow %@ %@ in %@, said landscape %d, owned %d, "
                  + "by a controller UIKit turned %d",
                  NSStringFromClass(type(of: v)), NSCoder.string(for: inside),
                  NSCoder.string(for: around), Ios32Runtime.guestSaidLandscape() ? 1 : 0,
                  aControllerOwns(v, below: w) ? 1 : 0,
                  aTurnedControllerOwns(v, below: w) ? 1 : 0)
        }
        if around.width > around.height,
           abs(inside.width - around.width) < 0.5, abs(inside.height - around.height) < 0.5,
           v.layer is CAMetalLayer || v.layer is CAEAGLLayer,
           Ios32Runtime.guestSaidLandscape(), !aTurnedControllerOwns(v, below: w),
           v.layer.value(forKey: "ios32TurnedFrom") == nil {
            v.layer.setValue(NSValue(cgSize: CGSize(width: inside.height, height: inside.width)),
                             forKey: "ios32TurnedFrom")
            NSLog("ios32: a guest's %@ fills its landscape window and the guest says it turns "
                  + "its own world; it is given the portrait shape back if it draws turned",
                  NSStringFromClass(type(of: v)))
            return
        }
        // Within half a point. A view whose bounds came back through a
        // rotation is 319.99999999999994 rather than 320, and an exact
        // comparison is one that never fires where it matters.
        guard inside.width > 0, inside.height > 0,
              abs(inside.width - inside.height) > 0.5,
              abs(inside.width - around.height) < 0.5,
              abs(inside.height - around.width) < 0.5
        else { return }
        // Nor a landscape view inside a controller's that has its turn to
        // come. UIKit turned the controller's view as it went into the
        // window, and the bridge does so at a later settle (see
        // tellControllerWhichWayUp): what is in it then stands the long side
        // across, as the guest made it. Given the upright window's shape in
        // between, a game's 480x320 picture was squeezed into two thirds of
        // the screen's width, its lower third cut off.
        if around.height > around.width, isInsideAViewStillToBeTurned(v, in: w) { return }
        // A view no controller owns is noted with the shape it had, because
        // UIKit never turned one of those: an app that wanted its picture
        // the long way across with its view straight in the window drew it
        // turned into the portrait surface. So is the view of a controller
        // UIKit left upright, which before iOS 6 was every controller that
        // did not accept the turn: owned is not turned. See
        // aTurnedControllerOwns. Most such apps follow whatever
        // shape their surface is given and are right as they are -- laying
        // their picture out flat in the landscape one -- so the turn stands,
        // and the renderer gives the view its old shape back only if the guest
        // goes on drawing portrait into it. See metalGlGuestDrawsTurned.
        //
        // Only into a landscape window, which is the only one the guest was
        // never given: a window the launcher turns is the portrait one the
        // device had, and a guest drawing turned into that is doing what it
        // always did. A view can be turned both ways in one launch, and given
        // back after the second it comes up on its side.
        if around.width > around.height && !aTurnedControllerOwns(v, below: w) {
            v.layer.setValue(NSValue(cgSize: inside), forKey: "ios32TurnedFrom")
        } else {
            v.layer.setValue(nil, forKey: "ios32TurnedFrom")
        }
        // Into an upright window the shape it had is kept apart, for a guest
        // that turns the view a quarter by itself afterwards. A view the
        // guest leaves as it is is right in the window's shape. One it turns
        // was a landscape view at the middle of the upright window on its
        // device, where nothing reshaped it, and its own quarter turn laid it
        // over the window exactly: turned in the window's shape instead it
        // lies across the window with a quarter of it bare. The bridge sees
        // the guest's -setTransform: before it arrives and gives the view
        // this shape back; see Ios32AGuestTurnsAViewShapedForItsWindow. Under
        // a key of its own, because "ios32TurnedFrom" is the renderer's to
        // act on, and only for a view straight in the window, which is the
        // only one the bridge gives a shape back to.
        if around.height > around.width, v.superview === w {
            v.layer.setValue(NSValue(cgSize: inside), forKey: "ios32ShapedForItsWindow")
            Ios32Runtime.aViewWasShapedForItsWindow()
        } else {
            v.layer.setValue(nil, forKey: "ios32ShapedForItsWindow")
        }
        Ios32Runtime.resize(v, to: around) {
            v.frame = CGRect(origin: .zero, size: around)
        }
        NSLog("ios32: turned a guest's %@ to %@, the shape its window has",
              NSStringFromClass(type(of: v)), NSCoder.string(for: around))
    }

    /// Whether `v` is inside the upright view of a controller that UIKit turned
    /// and nothing has yet: the window's content, whose quarter turn the
    /// bridge makes when it tells the controller which way up it is.
    ///
    /// Asked of a view no ancestor of which carries a turn; see
    /// turnToTheWindow. The controller's own view is not inside itself: that
    /// one is given the window's shape first and turned from it.
    private static func isInsideAViewStillToBeTurned(_ v: UIView, in w: UIWindow) -> Bool {
        var at = v.superview
        while let view = at, view !== w {
            if let vc = view.next as? UIViewController, let holder = view.superview,
               view.bounds.height > view.bounds.width,
               holder === w || (abs(holder.bounds.width - w.bounds.width) < 0.5
                                && abs(holder.bounds.height - w.bounds.height) < 0.5),
               Ios32Runtime.controllerTurnsItsView(vc, in: w) {
                return true
            }
            at = view.superview
        }
        return false
    }

    /// Whether `v` is a controller's view or inside one, short of the window.
    private static func aControllerOwns(_ v: UIView, below w: UIWindow) -> Bool {
        var at: UIView? = v
        while let view = at, view !== w {
            if view.next is UIViewController { return true }
            at = view.superview
        }
        return false
    }

    /// Whether `v` is the view of a controller UIKit would have turned, or
    /// inside one, short of the window.
    ///
    /// Owned is not turned. Before iOS 6 UIKit turned a controller's view only
    /// when the controller accepted the orientation, and one that never said
    /// kept its view upright for good: a game whose menus hang from a
    /// navigation controller UIKit turned, and whose GL view belongs to a
    /// second controller with no opinion, put that view straight into the
    /// window and drew its world a quarter round into the portrait surface.
    /// Read as turned, the view was laid the long side across with nothing
    /// noted, and the picture came up on its side in two thirds of the window.
    ///
    /// Every controller on the way up is asked, because a turn of any of them
    /// turned what is inside it; which of them UIKit turned is the runtime's to
    /// say. See +controllerTurnsItsView:inWindow:.
    private static func aTurnedControllerOwns(_ v: UIView, below w: UIWindow) -> Bool {
        var at: UIView? = v
        while let view = at, view !== w {
            if let vc = view.next as? UIViewController,
               Ios32Runtime.controllerTurnsItsView(vc, in: w) {
                return true
            }
            at = view.superview
        }
        return false
    }

    /// Whether `v`, or a view a few levels inside it, is drawn with GL and has
    /// no turn on it or above it: neither the furniture turn nor a transform
    /// of anybody's.
    private static func drawsUnturned(_ v: UIView, depth: Int = 0) -> Bool {
        if turnedFurniture.contains(v) || !v.transform.isIdentity { return false }
        if v.layer is CAMetalLayer || v.layer is CAEAGLLayer { return true }
        if depth >= 4 { return false }
        return v.subviews.contains { drawsUnturned($0, depth: depth + 1) }
    }

    /// The view the guest draws through, anywhere in this window.
    private static func drawingView(in v: UIView) -> UIView? {
        if v.layer is CAMetalLayer || v.layer is CAEAGLLayer { return v }
        for sub in v.subviews {
            if let found = drawingView(in: sub) { return found }
        }
        return nil
    }

    /// Tells the guest's own navigation and tab bars that they are opaque, so
    /// that what is under them is laid out below them rather than behind them --
    /// but for a bar the app asked to be seen through, and for the bars of an app
    /// built against iOS 7 or later, whose page began behind them. Which bars
    /// those are is the core's to say, `Ios32Runtime.barIsSeenThrough`; see
    /// docs/uikit.md, "A bar the app asked to be seen through".
    ///
    /// Left translucent, a bar lies over the first thing in a form and hides
    /// it; and with nothing scrolling under it a bar draws with no background
    /// at all, so its title lies across the text of the screen beneath.
    ///
    /// Nothing about the window is wrong, which is what makes this worth
    /// writing down. It is fitted at `0,171.5 402x603` -- below the launcher's
    /// bar, the right size, the right scale -- and everything above is doing
    /// its job. What moved is inside the guest, and it is a rule of UIKit's
    /// that changed under it. `edgesForExtendedLayout` has been `UIRectEdgeAll`
    /// since iOS 7, so a navigation controller now gives its child the whole of
    /// its own rectangle and expects the child to keep clear of the bar itself
    /// -- and a child written in 2011 positions every subview at an absolute
    /// coordinate out of a nib, with no layout guide or safe area anywhere in
    /// it, because on the system it was drawn for the rectangle it was handed
    /// already started at the bottom of the bar.
    ///
    /// The controllers are not the thing to change, though, and that is the
    /// whole of why this is short. `extendedLayoutIncludesOpaqueBars` is `NO`
    /// on every one of them already, and it means what it says: an *opaque* bar
    /// is one UIKit lays out below whatever the edges ask for. So the fix is to
    /// say these bars are opaque, which they were on the system this app ran
    /// on, and no controller of the guest's has to be reached into at all --
    /// including the ones it has not made yet, since a controller pushed onto
    /// one of these navigation controllers later meets the same bar with the
    /// same answer already in it. Which is the common case by a distance: a
    /// route search pushes its results.
    ///
    /// Walked as controllers rather than as views, and that is the difference
    /// between one tab and all of them. A UITabBarController keeps only the
    /// selected child's view in the hierarchy, so a sweep over `subviews` finds
    /// the selected tab's bar and none of those behind it -- and the fault
    /// would come back the moment somebody changed tabs. `children` holds every
    /// one, and asking a navigation controller for its bar does not load the
    /// screen under it: at the end of a boot only the selected tab's own
    /// controller has a view at all, and every bar comes out opaque.
    ///
    /// What this cannot catch is a navigation controller the guest *presents*
    /// after the last sweep, because nothing tells us that happened. A bar made
    /// then is translucent again until something else brings us back through
    /// here.
    ///
    /// And what it is not for: text over text in a table whose every cell
    /// arrives `320x1.19209e-07` is not a bar's doing. That height is 2^-23,
    /// the shape of a float returned by the guest and read out of the wrong
    /// place, not of a layout that went anywhere. That was the encoding a guest
    /// method is registered under, and it is fixed in the bridge; see
    /// `ObjCBridge::methodEncodingToRegister`.
    static func settleGuestBars() {
        for w in Ios32Runtime.guestWindows() {
            let all = controllers(in: w)
            takeBackTheSafeArea(ofNewOnesAmong: all, in: w)
            // The surface the guest draws into, which UIKit used to turn for a
            // landscape app and nothing turns here. Done on this sweep as well
            // as at adoption because a Unity view is built after the delegate
            // has returned, which is later than adoptGuestRoots first runs.
            if let drawn = drawingView(in: w) { turnToTheWindow(drawn, in: w) }
            for vc in all { settleBars(of: vc) }
            // And the ones the guest hung on a view rather than on a
            // controller, which is how an app of this era put a bar on screen
            // as often as not.
            settleControls(in: w)
            // The frames the change invalidates belong to views inside the
            // guest, and the guest is not running a layout pass of its own
            // while this is called from the launcher's side of the boot.
            w.setNeedsLayout()
        }
        // A popover's content is in a window of the launcher's.
        for content in Ios32Runtime.guestPopoverContents() {
            for vc in [content] + childControllers(of: content) { settleBars(of: vc) }
            if let view = content.viewIfLoaded { settleControls(in: view) }
        }
    }

    private static func settleBars(of vc: UIViewController) {
        if let nav = vc as? UINavigationController { makeOpaque(nav.navigationBar) }
        if let tabs = vc as? UITabBarController {
            makeOpaque(tabs.tabBar)
            // And the tabs with no slot on the bar. `tabBar.items`
            // holds the five that fit; an app with more has the rest as
            // rows in the More list with the same one icon apiece. See
            // keepItsOwnIcon.
            for child in tabs.viewControllers ?? [] {
                keepItsOwnIcon(child.tabBarItem)
            }
        }
        // A toolbar reaches the screen the same three ways a
        // navigation bar does and is the same kind of surface.
        if let nav = vc as? UINavigationController {
            makeOpaque(nav.toolbar, of: nav)
            Ios32Runtime.settleTheFoot(of: nav)
        }
    }

    /// A controller's children as UIKit keeps them, read through
    /// UIViewController's own -childViewControllers rather than `children`.
    ///
    /// The Swift property is a checked bridge: an element that is not a
    /// UIViewController is a fatal error, raised while the runtime spells out
    /// the element's type -- and a guest class's type does not spell. A guest
    /// can override the getter and put anything in the array, and the launcher
    /// then ends inside swift_getTypeName from this walk. Each element is
    /// checked as it is taken instead, and anything that is not a controller is
    /// left out.
    private static func childControllers(of vc: UIViewController) -> [UIViewController] {
        let sel = NSSelectorFromString("childViewControllers")
        guard let imp = class_getMethodImplementation(UIViewController.self, sel) else { return [] }
        typealias Getter = @convention(c) (AnyObject, Selector) -> Unmanaged<NSArray>?
        let get = unsafeBitCast(imp, to: Getter.self)
        guard let list = get(vc, sel)?.takeUnretainedValue() else { return [] }
        return list.compactMap { $0 as? UIViewController }
    }

    /// Every view controller the guest has in this window, the tabs it is not
    /// showing included.
    private static func controllers(in w: UIWindow) -> [UIViewController] {
        var found: [UIViewController] = []
        var seen = Set<ObjectIdentifier>()
        func walk(_ vc: UIViewController) {
            guard seen.insert(ObjectIdentifier(vc)).inserted else { return }
            found.append(vc)
            for child in childControllers(of: vc) { walk(child) }
            if let shown = vc.presentedViewController { walk(shown) }
            // The overflow controller is a navigation controller like the rest
            // and is not among `children`. It is also the only way the screens
            // past the fifth tab are ever reached: an app with ten tabs builds
            // ten navigation controllers, `children` holds the four with a slot
            // on the bar, and the other six are never pushed onto their own --
            // a row in the More list pushes that tab's root controller onto
            // *this* stack instead. So this one bar is the whole of the answer
            // for six of such an app's screens, and a table among them would
            // lose its first row.
            if let tabs = vc as? UITabBarController { walk(tabs.moreNavigationController) }
        }
        if let root = w.rootViewController { walk(root) }
        // An app of this era hands its window a *view* rather than a
        // controller -- its delegate ends with `[window addSubview:
        // tabBarController.view]` and never sets rootViewController, which is
        // what every sample of 2011 showed -- so there is nothing at the top of
        // the window to start from. What is in the window leads back to its
        // controller through the responder chain instead.
        //
        // At every depth, not only the window's own subviews: an app adds a
        // controller's view to a view of another controller's as often as it
        // adds it to the window, and nothing in containment then leads to it.
        // Where a UITabBarController's view is put inside the root screen's
        // view, a sweep of the window's own subviews reaches the bar of the tab
        // on show and never the bars of the others -- which the guest may
        // already have dressed, all at once, as the screen was built.
        var views: [UIView] = Array(w.subviews)
        while let v = views.popLast() {
            if let vc = v.next as? UIViewController { walk(vc) }
            views.append(contentsOf: v.subviews)
        }
        return found
    }

    /// Opaque in both senses the bar has one.
    ///
    /// `isTranslucent` is the one the layout above asks about. The appearance
    /// is a separate answer and needs saying too, because since iOS 15 a bar
    /// with no `scrollEdgeAppearance` of its own draws *transparent* whenever
    /// the scroll view under it is at its top -- which leaves a title floating
    /// over the app's own content and no bar visible around it at all. Handing
    /// it the standard appearance rather than a new opaque one keeps whatever
    /// the guest itself asked for: an app of this era that tinted its bar did
    /// it through properties UIKit still folds into `standardAppearance`, and
    /// building a fresh appearance here would throw that away for every app to
    /// fix the layout of one.
    /// The guest's standard controls, kept looking like their own era.
    ///
    /// The launcher itself is built for the current design and gets it; a
    /// guest is a 2010 app and must not. There is no per-window switch for
    /// that -- `UIDesignRequiresCompatibility` is the whole process or nothing
    /// -- so what is left is to say no on each surface that would otherwise
    /// take the new look. Bars carry it through their appearance objects, and
    /// a bar button item takes the shared glass background behind it unless it
    /// is told not to.
    ///
    /// A sweep rather than an interception because there is nowhere to
    /// intercept: these objects are made by guest code calling UIKit directly,
    /// and the first moment the launcher can see one is when it is already in
    /// a window. Run at the same two points the window fitting is, and again
    /// whenever a window appears -- see the modifier at the top of this file.
    ///
    /// It is a list, and a list is the honest shape of this: a control class
    /// nobody has thought of yet shows up inside an old app wearing this
    /// year's clothes. What it is not is a guess about how the design system
    /// works -- every line here is a documented property.
    private static func settleControls(in root: UIView) {
        for v in root.subviews {
            switch v {
            case let bar as UINavigationBar: makeOpaque(bar)
            case let bar as UITabBar: makeOpaque(bar)
            case let bar as UIToolbar: makeOpaque(bar)
            case let bar as UISearchBar:
                // The one search bar style that draws its own flat field
                // rather than sitting in the bar's shared background.
                bar.searchBarStyle = .prominent
                makeOpaque(bar)
            case let button as UIButton: keepItsOwnColours(button)
            default: break
            }
            settleControls(in: v)
        }
    }

    /// A guest's button, drawing the picture it was given rather than a
    /// silhouette of it.
    ///
    /// `UIButtonTypeRoundedRect` is what a nib of 2010 archives for a button
    /// with artwork on it, and modern UIKit answers that archived type with a
    /// system button -- which since iOS 7 draws its image as a *template*:
    /// every pixel replaced by the tint colour, keeping only the alpha. So the
    /// picture is not dropped, it is recoloured, and what reaches the screen is
    /// the shape of it in blue.
    ///
    /// A close button drawn as a red square with a white cross comes up a plain
    /// blue square. The button works the whole time -- it is the picture that
    /// is wrong -- which is the shape of fault that gets read as a dead
    /// control.
    ///
    /// Template rendering did not exist when any of these images was drawn, so
    /// the answer for all of them is the same: the image as it is. Asked of
    /// each image rather than of the button, so `.alwaysTemplate` set
    /// deliberately -- which nothing of this era can do -- would be left alone.
    ///
    /// A state whose image is the normal one is skipped rather than pinned:
    /// `-imageForState:` answers the normal image for a state that has none of
    /// its own, and writing that back would turn an inherited image into four
    /// explicit ones and take the system's own highlight with it.
    private static func keepItsOwnColours(_ button: UIButton) {
        guard button.buttonType != .custom else { return }
        let states: [UIControl.State] = [.normal, .highlighted, .selected, .disabled]
        let plainImage = button.image(for: .normal)
        let plainBack = button.backgroundImage(for: .normal)
        for state in states {
            if let image = button.image(for: state),
               state == .normal || image !== plainImage,
               image.renderingMode == .automatic {
                button.setImage(image.withRenderingMode(.alwaysOriginal),
                                for: state)
            }
            if let back = button.backgroundImage(for: state),
               state == .normal || back !== plainBack,
               back.renderingMode == .automatic {
                button.setBackgroundImage(back.withRenderingMode(.alwaysOriginal),
                                          for: state)
            }
        }
    }

    /// Bar button items do not sit in the view tree, so they are reached
    /// through the bar that holds them.
    ///
    /// Only an item that draws itself loses the shared background. One with a
    /// view of its own -- a UIButton with its own artwork, say -- draws exactly
    /// as the app drew it without the glass behind it. One UIKit draws for it
    /// -- a title, an image -- does not: on iOS 27 its content is part of the
    /// glass, and with the glass hidden it is not drawn at all. A back item
    /// made with a plain -initWithTitle:style:target:action: leaves the bar's
    /// left end empty and still taking the tap. Measured in one such bar: a
    /// plain title and an image both vanish, a done-style title alone survives,
    /// and every one of them is there with the glass left on.
    ///
    /// `white` is a bar whose items were written in white whatever its tint; see
    /// eraTint. An item takes its bar's, which is the colour it stands on -- or,
    /// where the app gave that no strength, nothing at all -- so one with no tint of
    /// its own is given white, for as long as its bar is such a one. A done item is
    /// drawn on its tint since iOS 26, and there keeps the bar's. A view of the
    /// app's own in such a bar stays a light one.
    private static func settleItems(_ items: [UIBarButtonItem]?, white: Bool = false) {
        for item in items ?? [] {
            if white { item.customView?.overrideUserInterfaceStyle = .light }
            var bare = white
            if #available(iOS 26.0, *), item.style == .done { bare = false }
            if bare, item.tintColor == nil {
                item.tintColor = .white
                whitened.add(item)
            } else if !bare, whitened.contains(item) {
                if item.tintColor == .white { item.tintColor = nil }
                whitened.remove(item)
            }
        }
        // The property arrived with the design it suppresses, so it is asked
        // for only where it exists; on anything older there is nothing to
        // suppress.
        guard #available(iOS 26.0, *), let items else { return }
        // Set both ways rather than only on: a sweep of an earlier build hid
        // it on every item, and nothing of the guest's can have set it.
        for item in items { item.hidesSharedBackground = item.customView != nil }
    }

    /// Leaves a space out of a navigation bar where that is nearer to what the app
    /// asked for than what UIKit makes of it.
    ///
    /// An app of iOS 7 put a space of less than nothing before a button to bring it
    /// nearer the bar's end: a view 16 points in stood 6 in after one of -10. Since iOS
    /// 26 a space is a thing of the bar's as a button is, 8 points wide at the least,
    /// and beside a view, whose ground is hidden, it is 12 from it besides: such a view
    /// stood 36 points in, and two with 10 between them 34 apart. With its own ground
    /// hidden too a space is nothing at all, and the views stand 12 apart.
    private static func settleSpaces(_ items: [UIBarButtonItem]?) {
        guard #available(iOS 26.0, *), let items else { return }
        let spaces = items.map { $0.customView == nil && Ios32Runtime.isAFixedSpace($0) }
        for i in items.indices where spaces[i] {
            let before = items.indices.last { $0 < i && !spaces[$0] }
            let after = items.indices.first { $0 > i && !spaces[$0] }
            let views = [before, after].filter { $0 != nil && items[$0!].customView != nil }.count
            let most = CGFloat(before == nil ? 12 * views : 12 + 12 * views)
            items[i].hidesSharedBackground = (before == nil || views > 0) && items[i].width <= most
        }
    }

    /// A toolbar is seen through where the app asked for it, but for a
    /// navigation controller's in an app of before iOS 7: its page ended above
    /// the toolbar whatever its style, and an opaque one is what UIKit ends a
    /// page above.
    private static func makeOpaque(_ bar: UIToolbar, of holder: UINavigationController? = nil) {
        let held = holder != nil || sequence(first: bar as UIResponder, next: { $0.next })
            .contains { ($0 as? UINavigationController)?.toolbar === bar }
        let seen = Ios32Runtime.barIsSeenThrough(bar)
            && (!held || Ios32Runtime.guestDrawsBehindItsBars())
        let flat = UIToolbarAppearance()
        flat.configureWithOpaqueBackground()
        let white = keepItsOwnLook(bar, in: flat)
        if seen { letThrough(flat) }
        bar.standardAppearance = flat
        bar.scrollEdgeAppearance = flat
        bar.compactAppearance = flat
        bar.compactScrollEdgeAppearance = flat
        if bar.isTranslucent != seen { bar.isTranslucent = seen }
        bar.overrideUserInterfaceStyle = white ? .dark : .unspecified
        standOnItsGround(bar, flat.backgroundColor)
        settleItems(bar.items, white: white)
    }

    /// Gives a toolbar the band its items stand on -- its colour, or its picture
    /// drawn to the bar's size -- which since iOS 26 UIKit draws of no appearance:
    /// the items float over the page. It is on a view of its own, the first of the
    /// bar's, which an app may hide, take out or put a picture over.
    ///
    /// Not one the app cleared, which is how two buttons were put at one end of a
    /// navigation bar: with a -drawRect: of its own class's that draws nothing,
    /// with a style of -1, or with an empty picture.
    private static func standOnItsGround(_ bar: UIToolbar, _ ground: UIColor?) {
        guard #available(iOS 26.0, *) else { return }
        let draw = #selector(UIView.draw(_:))
        let picture = picture(of: bar), size = bar.bounds.size
        let cleared = !(bar.barStyle == .default || isBlack(bar.barStyle)) || picture?.size.height == 0
            || class_getMethodImplementation(object_getClass(bar), draw)
                != class_getMethodImplementation(UIToolbar.self, draw)
        guard let under = Ios32Runtime.ground(ofABar: bar) else { return }
        // An app of iOS 7 or later that gave the bar a ground keeps it. An older
        // one's was never seen.
        if Ios32Runtime.guestDrawsBehindItsBars(), bar.backgroundColor != nil {
            under.backgroundColor = nil
            return
        }
        var band = cleared ? nil : ground
        if !cleared, let picture, size.width > 0, size.height > 0 {
            band = UIColor(patternImage: UIGraphicsImageRenderer(size: size).image { _ in
                picture.draw(in: CGRect(origin: .zero, size: size))
            })
        }
        under.backgroundColor = band
    }

    /// The items settleItems has written in white.
    private static let whitened = NSHashTable<UIBarButtonItem>.weakObjects()

    /// What a view has where nobody gave a tint.
    private static let systemsTint: UIColor = UIView().tintColor

    /// The colour an app of before iOS 7 gave a bar.
    ///
    /// It gave it as the bar's `tintColor`, which has been the colour of what is
    /// written on the bar since: an iPhone 5 on iOS 9 still draws such an app's
    /// bar in it, with the title and the items in white. Read off the bar, where
    /// a nib, an appearance proxy and the app itself all leave it, and told from
    /// a tint that is only inherited by what the view around it has -- a window
    /// nobody gave one has none at all, and passes on the system's. Under an
    /// alert every tint reads as its grey, so what was read before stands. At its
    /// full strength, as the device draws it whatever alpha the app gave it.
    private static func eraTint(of bar: UIView) -> UIColor? {
        guard !Ios32Runtime.guestDrawsBehindItsBars() else { return nil }
        let mark = "ios32BarTint"
        if let around = bar.superview, bar.tintAdjustmentMode != .dimmed {
            let passedOn: UIColor? = around.tintColor
            bar.layer.setValue(bar.tintColor == passedOn ?? systemsTint ? nil : bar.tintColor, forKey: mark)
        }
        guard let tint = bar.layer.value(forKey: mark) as? UIColor else { return nil }
        return tint.cgColor.alpha < 1 ? tint.withAlphaComponent(1) : tint
    }

    /// The look of a bar an app of before iOS 7 asked to be seen through: its
    /// colour, as strong as an iPhone 5 draws it -- six tenths of black and nine
    /// of any other -- or its background picture and nothing behind it. The bars
    /// of a later app keep the opaque look they have here -- see settleControls
    /// -- with the page behind them all the same.
    private static func letThrough(_ look: UIBarAppearance) {
        guard !Ios32Runtime.guestDrawsBehindItsBars() else { return }
        let ground = look.backgroundColor ?? .systemBackground
        look.backgroundEffect = nil
        look.backgroundColor = look.backgroundImage != nil
            ? .clear : ground.withAlphaComponent(ground == .black ? 0.6 : 0.9)
    }

    private static func makeOpaque(_ bar: UISearchBar) {
        bar.isTranslucent = false
        guard !Ios32Runtime.guestDrawsBehindItsBars() else { return }
        bar.barTintColor = eraTint(of: bar) ?? (isBlack(bar.barStyle) ? .black : nil)
    }

    private static func makeOpaque(_ bar: UINavigationBar) {
        // A fresh appearance configured opaque, not a copy of the standard
        // one. Under the current design the standard appearance *is* the glass
        // one, so copying it to the scroll edge only spreads what is being
        // suppressed -- which is how a guest comes up wearing this year's bars
        // the moment the launcher stops asking for the compatibility design.
        let seen = Ios32Runtime.barIsSeenThrough(bar)
        let flat = UINavigationBarAppearance()
        flat.configureWithOpaqueBackground()
        let white = keepItsOwnLook(bar, in: flat)
        if seen { letThrough(flat) }
        bar.standardAppearance = flat
        bar.scrollEdgeAppearance = flat
        bar.compactAppearance = flat
        bar.compactScrollEdgeAppearance = flat
        // What the page is laid out by, apart from the look: below an opaque
        // bar, from behind one that is seen through.
        if bar.isTranslucent != seen { bar.isTranslucent = seen }
        bar.overrideUserInterfaceStyle = white ? .dark : .unspecified
        for item in bar.items ?? [] {
            if white { item.titleView?.overrideUserInterfaceStyle = .light }
            for end in [item.leftBarButtonItems, item.rightBarButtonItems] {
                settleItems(end, white: white)
                settleSpaces(end)
            }
            if let one = item.backBarButtonItem { settleItems([one], white: white) }
        }
    }

    /// What the guest said its bar should look like, said again in the terms
    /// a fresh appearance understands.
    ///
    /// An app of this era dressed its bar through the bar's own properties --
    /// `-setBackgroundImage:forBarMetrics:` above all -- and since iOS 15 those
    /// are kept apart from the appearance objects. So the fresh appearance
    /// above knew nothing of them, and they were drawn only while the bar was
    /// in its standard state: at a scroll edge, which is where a screen sits
    /// when it opens, the picture was faded to nothing. Where a bar is a
    /// picture with the screen's title lettered into it, what is left is the
    /// back button floating on the table; and a bar swept before the guest
    /// dressed it comes up plain white instead, which is the same loss seen
    /// from the other side.
    ///
    /// The picture keeps its own height at the bottom of the bar. The bar is
    /// taller now than the 44 points it was drawn for, and the picture was
    /// tiled to fill it -- the lettering twice over, the second copy cut in
    /// half. The rows above it are the colour of its own top row instead, the
    /// way a bar of the era carried on into the status bar above it.
    ///
    /// Answers whether its items are written in white, as an app of before iOS 7
    /// had them on every bar and has them here on one it coloured or gave a
    /// picture.
    private static func keepItsOwnLook(_ bar: UINavigationBar,
                                       in look: UINavigationBarAppearance) -> Bool {
        let tint = eraTint(of: bar), black = isBlack(bar.barStyle)
        let picture = bar.backgroundImage(for: .any, barMetrics: .default)
            ?? bar.backgroundImage(for: .topAttached, barMetrics: .default)
        let white = tint != nil
            || ((black || picture != nil) && !Ios32Runtime.guestDrawsBehindItsBars())
        if let ground = tint ?? bar.barTintColor ?? (black ? .black : nil) {
            look.backgroundColor = ground
        }
        if white || black {
            look.titleTextAttributes[.foregroundColor] = UIColor.white
        }
        if white, #unavailable(iOS 26.0) {
            look.backButtonAppearance.normal.titleTextAttributes[.foregroundColor] = UIColor.white
            let chevron = UIImage(systemName: "chevron.backward")
            look.setBackIndicatorImage(chevron?.withTintColor(.white, renderingMode: .alwaysOriginal),
                                       transitionMaskImage: chevron)
        }
        if let attributes = bar.titleTextAttributes {
            look.titleTextAttributes.merge(attributes) { _, theirs in theirs }
        }
        if let shadow = bar.shadowImage { look.shadowImage = shadow }
        if let picture, let standing = standingOnItsFoot(picture) {
            look.backgroundImage = standing
            look.backgroundImageContentMode = .scaleToFill
        }
        return white
    }

    /// The same for a toolbar, which UIKit draws so until iOS 26. From then on
    /// standOnItsGround does.
    private static func keepItsOwnLook(_ bar: UIToolbar, in look: UIToolbarAppearance) -> Bool {
        let tint = eraTint(of: bar), black = isBlack(bar.barStyle)
        if let ground = tint ?? bar.barTintColor ?? (black ? .black : nil) {
            look.backgroundColor = ground
        }
        let picture = picture(of: bar)
        if let picture {
            look.backgroundImage = picture
            look.backgroundImageContentMode = .scaleToFill
        }
        return tint != nil || ((black || picture != nil)
                                   && !Ios32Runtime.guestDrawsBehindItsBars())
    }

    /// The two black styles, the second of them UIBarStyleBlackTranslucent. An app
    /// that cleared a bar gave it -1, which reads back as 7 from a toolbar.
    private static func isBlack(_ style: UIBarStyle) -> Bool { (1...2).contains(style.rawValue) }

    private static func picture(of bar: UIToolbar) -> UIImage? {
        for place in [UIBarPosition.any, .bottom, .top] {
            if let one = bar.backgroundImage(forToolbarPosition: place, barMetrics: .default) { return one }
        }
        return nil
    }

    /// `picture` with one row of its own top colour above it, stretchable
    /// there and nowhere else -- so however tall the bar is, the picture is
    /// drawn once, at its own height, along the bottom.
    private static func standingOnItsFoot(_ picture: UIImage) -> UIImage? {
        guard let cg = picture.cgImage, cg.width > 0, cg.height > 0 else { return picture }
        let scale = picture.scale
        // The top row's average, from a context one pixel tall that the
        // picture is drawn into so that only that row lands in it.
        let width = cg.width
        var row = [UInt8](repeating: 0, count: width * 4)
        let space = CGColorSpaceCreateDeviceRGB()
        let averaged: UIColor? = row.withUnsafeMutableBytes { bytes -> UIColor? in
            guard let ctx = CGContext(data: bytes.baseAddress, width: width, height: 1,
                                      bitsPerComponent: 8, bytesPerRow: width * 4,
                                      space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return nil }
            ctx.draw(cg, in: CGRect(x: 0, y: 1 - cg.height, width: width, height: cg.height))
            var sum = [Double](repeating: 0, count: 4)
            for x in 0..<width {
                for c in 0..<4 { sum[c] += Double(bytes[x * 4 + c]) }
            }
            let n = Double(width) * 255
            let alpha = sum[3] / n
            guard alpha > 0 else { return .clear }
            // Premultiplied in the context, so the colour is divided back out.
            return UIColor(red: sum[0] / n / alpha, green: sum[1] / n / alpha,
                           blue: sum[2] / n / alpha, alpha: alpha)
        }
        guard let averaged else { return picture }
        let size = CGSize(width: picture.size.width, height: picture.size.height + 1)
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        format.opaque = false
        let drawn = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            averaged.setFill()
            UIRectFill(CGRect(x: 0, y: 0, width: size.width, height: 1))
            // Drawn as itself: the bar's own copy is a resizable image that
            // tiles, and drawing that into its own size is the picture once.
            picture.draw(in: CGRect(x: 0, y: 1, width: picture.size.width,
                                    height: picture.size.height))
        }
        return drawn.resizableImage(
            withCapInsets: UIEdgeInsets(top: 0, left: 0, bottom: picture.size.height,
                                        right: 0),
            resizingMode: .stretch)
    }

    private static func makeOpaque(_ bar: UITabBar) {
        let flat = UITabBarAppearance()
        flat.configureWithOpaqueBackground()
        bar.standardAppearance = flat
        bar.scrollEdgeAppearance = flat
        if #available(iOS 26.0, *) {
            // Left translucent on the floating bar, and made so if the guest
            // said otherwise. The floating bar lies over the screen under it
            // whatever this says -- the screen is laid out the bar's full
            // height either way -- but an opaque one tells UIKit the screen
            // stops above it, so the children are handed no inset for it. A
            // table then scrolls its last row underneath the bar and stops
            // there: measured, a plain UITabBarController built in a guest's
            // window gives its table a bottom inset of 83 translucent and 0
            // opaque.
            if !bar.isTranslucent {
                bar.isTranslucent = true
                insetsAgain(under: bar)
            }
        } else {
            bar.isTranslucent = Ios32Runtime.barIsSeenThrough(bar)
        }
        if ProcessInfo.processInfo.environment["IOS32_BARWATCH"] != nil {
            NSLog("ios32: bar: a UITabBar with %d item(s), window %@",
                  bar.items?.count ?? -1, bar.window == nil ? "no" : "yes")
        }
        for item in bar.items ?? [] { keepItsOwnIcon(item) }
    }

    /// Makes the tab bar controller that owns `bar` hand its children their
    /// insets again.
    ///
    /// UIKit settles them as the controller is laid out and does not look
    /// again when the bar's translucency changes afterwards -- measured: a
    /// child left with no inset kept none through a layout pass. A change to
    /// the controller's own safe area is what makes it recompute, so it is
    /// given one and has it taken straight back; the value it ends with is
    /// the value it had, which is the bridge's to decide (see
    /// keepControllerOutOfTheSafeArea).
    private static func insetsAgain(under bar: UITabBar) {
        var next: UIResponder? = bar
        while let one = next {
            if let tabs = one as? UITabBarController, tabs.tabBar === bar {
                let had = tabs.additionalSafeAreaInsets
                tabs.additionalSafeAreaInsets = UIEdgeInsets(
                    top: had.top, left: had.left, bottom: had.bottom + 1, right: had.right)
                tabs.view.layoutIfNeeded()
                tabs.additionalSafeAreaInsets = had
                tabs.view.layoutIfNeeded()
                return
            }
            next = one.next
        }
    }

    /// A tab that has an icon for one state and none for the other gets it for
    /// both, because one icon is all the app ever drew.
    ///
    /// An app that sets its icons through the era's
    /// -setFinishedSelectedImage:withFinishedUnselectedImage: and passes nil
    /// for the unselected half lands with `selectedImage` set and `image` nil
    /// -- so on a design that draws the unselected state from `image` there is
    /// no picture to draw at all, and the tabs it is not showing have their
    /// labels and nothing above them.
    ///
    /// Only the missing side is filled in, and the rendering mode is left
    /// exactly as it was. That is narrower than it first looked, and the
    /// measurements are why -- taken with IOS32_BARWATCH and against an
    /// iOS 16.4 simulator, which is what these apps looked like before any of
    /// this design existed:
    ///
    ///   - An app that files **one object in both properties** has an icon
    ///     for both states already. Its unselected icons are a different
    ///     colour from the chosen one -- and they are on iOS 16 too. That is
    ///     UIKit colouring a template, not a picture going missing, and it is
    ///     not this side's to undo.
    ///   - Light artwork is the reason not to undo it anyway. An icon that
    ///     has only ever been visible *because* UIKit tints it disappears
    ///     completely when drawn as itself on this design's pale bar. An
    ///     earlier version of this method forced .alwaysOriginal on every
    ///     one-picture item and took such an icon away -- a fix that made a
    ///     second app worse than the first one was.
    ///
    /// So: a state with no icon gets the icon. A state whose icon UIKit
    /// colours differently is a state that has one.
    private static func keepItsOwnIcon(_ item: UITabBarItem) {
        if ProcessInfo.processInfo.environment["IOS32_BARWATCH"] != nil {
            func fingerprint(_ i: UIImage?) -> String {
                guard let i else { return "nil" }
                let bytes = i.pngData()?.count ?? -1
                return "\(i.size) mode \(i.renderingMode.rawValue) png \(bytes)"
            }
            let same = item.image != nil && item.image === item.selectedImage
            NSLog("ios32: bar: tab %@ image [%@] selected [%@]%@",
                  item.title ?? "(none)", fingerprint(item.image),
                  fingerprint(item.selectedImage), same ? " (one object)" : "")
        }
        // The one side that has no picture is given the one that does, and
        // nothing else is touched. An item with a picture on both sides has
        // one for both states already -- whether that is two drawings or one
        // object filed twice -- and how UIKit colours them is UIKit's.
        switch (item.image, item.selectedImage) {
        case (let one?, nil): item.selectedImage = one
        case (nil, let one?): item.image = one
        default: return
        }
    }

    private static func place(_ w: UIWindow, resizing: Bool) {
        // A window that is already where it would be put is left alone,
        // because putting it there again costs more than nothing. `layout`
        // takes the transform off before it measures, and a window whose
        // transform changes has its safe area change with it, which lays the
        // guest's views out again. An app of this era had its view laid out
        // once. One that starts its engine from its view's -layoutSubviews has
        // it start over on the second pass, with a canvas of 0x0, and throw.
        //
        // Near enough is where it is. The turn is a scale and a rotation
        // worked out again each time, and one placement can come out 1e-14 of a
        // point from the last: compared exactly, it is a different place, and
        // the window is put there anyway.
        // The upright screen for a window kept upright. See staysUpright.
        let want = guestScreen(for: w)
        // One smaller than the screen keeps the size it was made. Asked whether
        // or not this placement may resize: where the guest put its window is
        // noted before the first.
        let small = notesItIsSmall(w)
        let resizing = resizing && !small
        // On the way out by either return, the window put where it is now or
        // found there already: measured again by UIKit at that place (see
        // keepOutOfTheScenesResize), and noted as given the guest's screen by
        // a placement that may resize, which is what aPlacedWindowWasResized
        // asks of it later.
        defer {
            keepOutOfTheScenesResize(w)
            if resizing, want.width > 0, want.height > 0, nearly(w.bounds.size, want) {
                w.layer.setValue(true, forKey: "ios32GivenTheScreen")
            }
        }
        let resizes = resizing && want.width > 0 && want.height > 0 && !nearly(w.bounds.size, want)
        let now = w.transform
        let at = fitted(w).centre
        if !resizes, isInPlace(w, at: at, turn: resting(w)) { return }
        let was = w.center, had = w.bounds.size
        layout(w, resizing: resizing)
        w.transform = resting(w)
        // With the turn it was given and the one it had, because a quarter turn
        // either way round puts a window in the same frame: a placement can
        // print the last one's rectangle and be a half turn away. And with why
        // it moved at all -- a size it was not, a turn it did not have, or a
        // centre it was not at -- because a placement that prints the rectangle
        // the window already had says nothing about which.
        NSLog("ios32: fitted a guest window into %@ (turn %.3f %.3f %.3f %.3f, was %.3f %.3f %.3f %.3f; "
              + "%@ size %@ for %@, centre off by %.3f,%.3f)",
              NSCoder.string(for: w.frame), w.transform.a, w.transform.b, w.transform.c,
              w.transform.d, now.a, now.b, now.c, now.d, resizes ? "new" : "same",
              NSCoder.string(for: had), NSCoder.string(for: want), was.x - at.x, was.y - at.y)
        // And where the window is on its scene by UIKit's account, where that
        // is not where it was just put: a window that did not turn with its
        // scene has the frame it was given read in its own coordinates.
        if let scene = w.windowScene {
            let put = w.frame, seen = w.convert(w.bounds, to: scene.coordinateSpace)
            if abs(seen.minX - put.minX) >= 1 || abs(seen.minY - put.minY) >= 1 ||
                abs(seen.width - put.width) >= 1 || abs(seen.height - put.height) >= 1 {
                NSLog("ios32: a guest window whose frame is %@ is at %@ in its scene's coordinate space "
                      + "(scene orientation %ld)",
                      NSCoder.string(for: put), NSCoder.string(for: seen),
                      scene.interfaceOrientation.rawValue)
            }
        }
        keepDrawnWhereItIsPut(w, at: fitted(w).centre)
    }

    /// Where `w` is drawn on its scene by UIKit's account: its bounds carried
    /// into the scene's coordinate space, nil without a scene. Its frame and
    /// its centre are what was last set on it; this is where its picture is.
    private static func drawnAt(_ w: UIWindow) -> CGRect? {
        guard let scene = w.windowScene else { return nil }
        return w.convert(w.bounds, to: scene.coordinateSpace)
    }

    /// The middle of where `w` is drawn, less what its transform moves it by:
    /// where its centre is, by UIKit's account. A guest can move its window
    /// by a transform, which is not the launcher's to take back.
    private static func drawnMiddle(_ w: UIWindow) -> CGPoint? {
        drawnAt(w).map { CGPoint(x: $0.midX - w.transform.tx, y: $0.midY - w.transform.ty) }
    }

    /// Whether `w` is where a placement would put it, centred on `at` with
    /// the turn `turn`: by where it is drawn on its scene where there is one
    /// to ask, and by its centre where there is not. See
    /// isWhereItWouldBePut, and keepDrawnWhereItIsPut, after which the two
    /// can differ by however far UIKit draws the window from its centre.
    private static func isInPlace(_ w: UIWindow, at: CGPoint, turn: CGAffineTransform) -> Bool {
        isWhereItWouldBePut(centre: drawnMiddle(w) ?? w.center, at: at, transform: w.transform, turn: turn)
    }

    /// How far to move a window drawn with its middle at `drawn` for it to be
    /// drawn at `at`; nil within half a point, which is where it is.
    nonisolated static func shiftToBeDrawn(at: CGPoint, drawn: CGPoint) -> CGVector? {
        let dx = at.x - drawn.x, dy = at.y - drawn.y
        guard abs(dx) >= 0.5 || abs(dy) >= 0.5 else { return nil }
        return CGVector(dx: dx, dy: dy)
    }

    /// Moves `w`, just put with its centre at `at`, by however far UIKit
    /// draws it from there, so that its picture is where it was put.
    ///
    /// UIKit carries a window that has a root controller through a turn of
    /// its scene, and the picture of one placed off the scene's middle came
    /// out forty points right and twenty down of where the window was put,
    /// while nothing that read the window's centre found it anywhere but
    /// there. Measured as UIKit draws it (drawnAt), the window is moved by the
    /// difference and measured again; where the picture did not follow --
    /// moving the window is not what moves it -- it is put back at its centre
    /// and the log says so. Where nothing differs, as for every window that
    /// is drawn at its frame, nothing is done.
    private static func keepDrawnWhereItIsPut(_ w: UIWindow, at: CGPoint) {
        guard let drawn = drawnAt(w), let middle = drawnMiddle(w),
              let shift = shiftToBeDrawn(at: at, drawn: middle)
        else { return }
        let was = w.center
        w.center = CGPoint(x: was.x + shift.dx, y: was.y + shift.dy)
        if let now = drawnMiddle(w), shiftToBeDrawn(at: at, drawn: now) == nil {
            NSLog("ios32: a guest window centred at %.3f,%.3f was drawn at %@ on its scene; moved by "
                  + "%.3f,%.3f so that it is drawn where it was put",
                  was.x, was.y, NSCoder.string(for: drawn), shift.dx, shift.dy)
        } else {
            w.center = was
            NSLog("ios32: a guest window centred at %.3f,%.3f is drawn at %@ on its scene, and moving it "
                  + "did not move it there; left at its centre", was.x, was.y, NSCoder.string(for: drawn))
        }
    }

    /// `IOS32_SCENE_SIZED_WINDOWS=1` leaves a placed window counted as the
    /// scene's size where it entered the scene at it, as it was. See
    /// docs/debugging.md.
    /// Read by the follower as well, whose guards for the write-back go with
    /// it. See GuestControls.place.
    static let placedWindowsLeaveTheScenesSize =
        ProcessInfo.processInfo.environment["IOS32_SCENE_SIZED_WINDOWS"] != "1"

    /// Has UIKit measure a placed guest window again where it now is, so that
    /// a window that entered the scene at the scene's size is no longer
    /// counted as that size.
    ///
    /// UIKit keeps a mark on each window: whether its frame, transform and
    /// all, is the size of its scene. It measures that when the window enters
    /// the scene and on -setFrame: and -setBounds:, and not on -setCenter: or
    /// -setTransform:. A window with the mark and a root controller is put
    /// back to the scene's rectangle each time the scene's metrics are worked
    /// out again -- -[UIWindow _sceneBoundsDidChange] -- which a turn and a
    /// return from the background both do, with or without a change of size.
    /// A placement moves a window by its centre and its transform alone, so a
    /// guest window that entered the scene at the scene's size kept the mark
    /// through it: an iPad app told 768x1024 on an iPad of 768x1024, its
    /// window adopted at that size and fitted at 0.98 below the status bar.
    /// The first half turn gave it the scene's frame under the fit -- bounds
    /// of 783x1044, the picture drawn from the corner over the status bar with
    /// a margin right and below -- and the next turn wrote the same frame
    /// again, so turning back undid nothing.
    ///
    /// Writing the bounds it has is a -setBounds: of the same size: UIKit
    /// measures the frame it now has, which is not the scene's, and the mark
    /// goes. Measured with Mac Catalyst's UIKit: the write lays nothing out,
    /// and the window then stays where it was put through a recomputation of
    /// the scene's metrics and through a real change of the scene's size.
    /// See docs/uikit.md, and check_uikit_resizes_a_rooted_scene_sized_window,
    /// which runs this against that UIKit.
    ///
    /// A window placed exactly over the scene keeps the mark, because that is
    /// what it is: what UIKit would put it back to is where it already is.
    /// Not the overlay, which is the scene's size and is meant to follow it.
    private static func keepOutOfTheScenesResize(_ w: UIWindow) {
        guard placedWindowsLeaveTheScenesSize, w !== GuestChromeWindow.shared.window else { return }
        let bounds = w.bounds
        if let scene = w.windowScene, nearly(bounds.size, scene.windowSize),
           !nearly(w.frame.size, scene.windowSize),
           w.layer.value(forKey: "ios32SceneSizeSaid") == nil {
            w.layer.setValue(true, forKey: "ios32SceneSizeSaid")
            NSLog("ios32: a placed guest window the scene's size (%@) is kept out of UIKit's resize to its "
                  + "scene; its frame is %@", NSCoder.string(for: bounds.size), NSCoder.string(for: w.frame))
        }
        w.bounds = bounds
    }

    /// Whether a guest window a placement gave the guest's screen has been
    /// given another screen's size since, by UIKit or by anything else: the
    /// guard for keepOutOfTheScenesResize, asked at every tick of the
    /// follower (see GuestControls.place), which places the windows again
    /// when it answers yes. Each such window is said, and placed again up to
    /// four times a session: a guest that sets that size itself every time it
    /// is put back is left with it rather than laid out twice a second.
    ///
    /// Only a window that carries a transform of ours and that was given the
    /// guest's screen by a placement that may resize. A window raised while
    /// the guest starts is kept at the size the app made it until the launch
    /// is settled (see fitNewWindows), and that size is not this.
    /// Whether a window with `centre` and `transform` is where a placement
    /// would put it -- centred on `at`, with the turn `turn` -- near enough:
    /// the turn to a millionth, its translation and the centre to a hundredth
    /// of a point. A placement worked out again can come out 1e-14 of a point
    /// from the last, and compared exactly that is a different place. See
    /// place, which leaves such a window alone, and aPlacedWindowWasMoved.
    nonisolated static func isWhereItWouldBePut(centre: CGPoint, at: CGPoint,
                                                transform now: CGAffineTransform,
                                                turn: CGAffineTransform) -> Bool {
        abs(now.a - turn.a) < 1e-6 && abs(now.b - turn.b) < 1e-6 &&
            abs(now.c - turn.c) < 1e-6 && abs(now.d - turn.d) < 1e-6 &&
            abs(now.tx - turn.tx) < 0.01 && abs(now.ty - turn.ty) < 0.01 &&
            abs(centre.x - at.x) < 0.01 && abs(centre.y - at.y) < 0.01
    }

    /// A guest window a placement gave the guest's screen that is no longer
    /// where a placement would put it, said for the log; nil where there is
    /// none. Asked while a turn of the scene is settling (HostFollow.settling),
    /// at the end of UIKit's transition and at each tick of the follower, which
    /// places the windows again when there is one.
    ///
    /// UIKit carries a window that has a root controller through a turn of
    /// its scene: turned half round, from one landscape to the other, the
    /// window keeps its place on the glass and is turned about its own middle,
    /// so its frame comes out mirrored across the scene. A window that fills
    /// the scene does not move by it. Ours does not fill it -- the room it is
    /// fitted to leaves the way out's strip on the right and the home
    /// indicator's below -- and one placed at 77.975,0 came out at
    /// 117.975,20: the picture forty points right and twenty down, its foot
    /// cut off. It moves after the turn was heard and the windows were placed
    /// for it, as UIKit finishes the turn, and a turn between the landscapes
    /// changes no size, so nothing else placed it again.
    ///
    /// Only a window a settle places (see settleGuestWindows), so that one it
    /// would leave where it is is not asked about at every tick.
    static func aPlacedWindowWasMoved() -> String? {
        for w in Ios32Runtime.guestWindows()
        where isPlaced(w) && (w.layer.value(forKey: "ios32GivenTheScreen") != nil || isSmall(w)) &&
            settlePlaces(w) {
            let at = fitted(w).centre
            guard !isInPlace(w, at: at, turn: resting(w)) else { continue }
            let drawn = drawnAt(w)
            return String(format: "%@ (root %@) is centred at %.3f,%.3f and drawn at %@ with a turn of "
                          + "%.3f %.3f, where it would be put at %.3f,%.3f",
                          NSCoder.string(for: w.bounds.size),
                          w.rootViewController.map { NSStringFromClass(type(of: $0)) } ?? "none",
                          w.center.x, w.center.y, drawn.map { NSCoder.string(for: $0) } ?? "nowhere",
                          w.transform.a, w.transform.b, at.x, at.y)
        }
        return nil
    }

    /// Whether `frame`, in its holder's coordinates, fills a holder of
    /// `bounds`, to half a point.
    nonisolated static func fills(_ frame: CGRect, _ bounds: CGRect) -> Bool {
        abs(frame.minX - bounds.minX) < 0.5 && abs(frame.minY - bounds.minY) < 0.5 &&
            abs(frame.width - bounds.width) < 0.5 && abs(frame.height - bounds.height) < 0.5
    }

    /// Gives UIKit's own views between a guest window and its root
    /// controller's view -- the transition view, the drop shadow view a root
    /// is presented in -- their holder's bounds where a turn of the scene left
    /// one elsewhere, and says each.
    ///
    /// UIKit lays those views out to fill the window and turns the root inside
    /// them as the scene turns. A window the launcher fits does not fill the
    /// scene, and where UIKit lays them out for the scene's rectangle rather
    /// than the window's, the picture inside a window that is where it was put
    /// is moved by the window's distance from the scene's middle. Only a view
    /// of UIKit's (its class's name begins "UI" or "_UI"), level -- one
    /// turned is mid-turn, or the guest's own, and is left -- and never the
    /// root controller's view itself, which is the guest's and is laid out
    /// by its holder. Answers how many it moved.
    ///
    /// By the name, because nothing published says which of the views between
    /// a window and its root controller's view UIKit put there: those it puts
    /// there (UITransitionView, UIDropShadowView) are not in the SDK, and a
    /// view of the guest's can be of a public UIKit class, whose name begins
    /// the same way. Nothing could be measured against the names: a Mac Catalyst
    /// process without a window cannot make the window UIKit builds them in.
    /// See also isPresentationFurniture in
    /// core/src/bridge/objc_bridge/run_loop_chrome.mm.
    static func fillTheRootsHolders() -> Int {
        var moved = 0
        for w in Ios32Runtime.guestWindows() {
            guard let controller = w.rootViewController, let root = controller.viewIfLoaded,
                  root.isDescendant(of: w) else { continue }
            var holder = root.superview
            while let h = holder, h !== w, let around = h.superview {
                let name = NSStringFromClass(type(of: h))
                if (name.hasPrefix("UI") || name.hasPrefix("_UI")), h.transform.isIdentity,
                   !fills(h.frame, around.bounds) {
                    NSLog("ios32: %@ in a guest window (root %@) was at %@ in a holder of %@ after a turn of "
                          + "the scene; given its holder's bounds",
                          name, NSStringFromClass(type(of: controller)),
                          NSCoder.string(for: h.frame), NSCoder.string(for: around.bounds))
                    h.frame = around.bounds
                    moved += 1
                }
                holder = around
            }
        }
        return moved
    }

    /// Says, for the log, where each of the guest's windows is and is drawn
    /// after a turn of the scene, and where UIKit's views between it and its
    /// root are: `when` says which look this is. And any other window of the
    /// scene that carries a fit of ours, which no list of the guest's holds.
    /// The follower asks it a few times a turn (HostFollow.sayWhereTheWindowsAre).
    static func sayWhereTheWindowsAre(_ when: String) {
        let guests = Ios32Runtime.guestWindows()
        var all: [UIWindow] = guests
        for scene in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }) {
            for w in scene.windows where !guests.contains(where: { $0 === w }) &&
                w.layer.value(forKey: "ios32GivenTheScreen") != nil {
                all.append(w)
            }
        }
        for w in all.prefix(6) {
            let listed = guests.contains { $0 === w }
            var chain: [String] = []
            if let root = w.rootViewController?.viewIfLoaded {
                var v: UIView? = root
                while let u = v, u !== w, chain.count < 4 {
                    chain.append(String(format: "%@ %@%@", NSStringFromClass(type(of: u)),
                                        NSCoder.string(for: u.frame),
                                        u.transform.isIdentity ? "" : " turned"))
                    v = u.superview
                }
            }
            let at = fitted(w).centre, turn = resting(w)
            NSLog("ios32: %@: a guest window%@ %@, hidden %d, root %@: centre %.3f,%.3f, frame %@, drawn at %@, "
                  + "layer at %.3f,%.3f; would be put at %.3f,%.3f with a turn of %.3f %.3f (it has %.3f %.3f)%@; "
                  + "inside it %@",
                  when, listed ? "" : " in no list of the guest's", NSCoder.string(for: w.bounds.size),
                  w.isHidden ? 1 : 0,
                  w.rootViewController.map { NSStringFromClass(type(of: $0)) } ?? "none",
                  w.center.x, w.center.y, NSCoder.string(for: w.frame),
                  drawnAt(w).map { NSCoder.string(for: $0) } ?? "nowhere",
                  w.layer.position.x, w.layer.position.y, at.x, at.y, turn.a, turn.b,
                  w.transform.a, w.transform.b,
                  settlePlaces(w) ? "" : ", not one a settle places",
                  chain.isEmpty ? "nothing of a root" : chain.joined(separator: " < "))
        }
    }

    static func aPlacedWindowWasResized() -> Bool {
        let told = Ios32Runtime.guestScreenSize()
        guard told.width > 0, told.height > 0 else { return false }
        var found = false
        for w in Ios32Runtime.guestWindows()
        where !w.transform.isIdentity && w.layer.value(forKey: "ios32GivenTheScreen") != nil {
            // Upright for a window kept upright, which is that size on
            // purpose. See staysUpright.
            let want = guestScreen(for: w)
            let size = w.bounds.size
            guard !nearly(size, want), isScreenSized(size) else { continue }
            let times = (w.layer.value(forKey: "ios32ResizedUnderUs") as? Int) ?? 0
            guard times < 4 else { continue }
            w.layer.setValue(times + 1, forKey: "ios32ResizedUnderUs")
            NSLog("ios32: a guest window was resized to %@ (frame %@) under a running app; placing it "
                  + "again%@", NSCoder.string(for: size), NSCoder.string(for: w.frame),
                  times + 1 == 4 ? ", and not after this" : "")
            found = true
        }
        return found
    }

    /// Whether something this big was meant to be a whole screen.
    ///
    /// 320x480 either way round: the screen every one of these apps was drawn
    /// for, and the smallest of the four the runtime hands out -- the others
    /// are 480x320 and the two 568s, and the host's own display is larger than
    /// all of them in both directions.
    ///
    /// To a hundredth of a point, as `nearly` compares: a window whose frame
    /// UIKit sets through the transform of ours on it has the bounds that
    /// frame divided by the transform, and a 320x568 window UIKit carried
    /// upright came back 319.99999999999994 wide -- under 320, so no settle
    /// placed it and it stayed where UIKit carried it, centred and turned for
    /// the landscape it had left.
    nonisolated private static func isScreenSized(_ size: CGSize) -> Bool {
        min(size.width, size.height) >= 320 - 0.01 && max(size.width, size.height) >= 480 - 0.01
    }

    /// Whether a settle places a window of `size`, given the guest's screen
    /// `want`: one the screen's size, one of ours (`transformed`) a placement
    /// gave the guest's screen (`given`) whatever its size now, and one of
    /// ours whose size is neither the screen's nor the screen it was told
    /// (slipped). A window whose centre or turn is not where a placement would
    /// put it is then put there, whatever its size.
    nonisolated static func aSettlePlaces(size: CGSize, want: CGSize, transformed: Bool, given: Bool) -> Bool {
        if isScreenSized(size) { return true }
        guard transformed else { return false }
        return given || (want.width > 0 && want.height > 0 && !nearly(size, want))
    }

    /// The same, for `w`. See aSettlePlaces.
    private static func settlePlaces(_ w: UIWindow) -> Bool {
        isSmall(w) ||
            aSettlePlaces(size: w.bounds.size, want: guestScreen(for: w), transformed: isPlaced(w),
                          given: w.layer.value(forKey: "ios32GivenTheScreen") != nil)
    }

    /// A window we placed whose bounds is no longer the screen the guest was
    /// told about.
    ///
    /// `-[UIView setFrame:]` divides by the transform the window carries, so a
    /// guest that writes a frame back gets a bounds it never chose -- and the
    /// size it now has is not evidence about what it meant. This is the iPhone
    /// 5 adaptation every app of that year carries:
    ///
    ///     CGRect f = self.window.frame;
    ///     f.size.height = [UIScreen mainScreen].bounds.size.height;
    ///     self.window.frame = f;
    ///
    /// and `frame` answers in the host's display coordinates while
    /// `[UIScreen bounds]` answers in the guest's, so what it writes back is
    /// half of each. Divided by the fitting transform, one such window ended at
    /// 320x290.914 -- and `isScreenSized` then rejected it, so the settle pass
    /// skipped it and it stayed that way for the whole session, with its
    /// artwork drawn into 51% of the height it was made for.
    ///
    /// Only a window carrying a transform of ours, and only one whose bounds
    /// is neither the screen nor screen-shaped: a guest that genuinely wants a
    /// small window has no transform of ours on it.
    private static func slipped(_ w: UIWindow) -> Bool {
        guard !w.transform.isIdentity else { return false }
        let want = guestScreen(for: w)
        guard want.width > 0, want.height > 0 else { return false }
        return !nearly(w.bounds.size, want) && !isScreenSized(w.bounds.size)
    }

    /// The same size as far as a placement is concerned.
    ///
    /// A window's bounds are its frame divided by the transform of ours on it
    /// whenever something sets the frame while that transform is there, and
    /// the division is not exact: a 320x568 window came back
    /// 320x567.99999999999989 -- 713.55 over 1.25625 -- and the settle that
    /// follows the launch took that for a size to correct. Correcting it lays
    /// the guest out a second time, which a guest that makes its framebuffer
    /// and loads its game in -layoutSubviews does not survive. Within a
    /// hundredth of a point is the size it was, the way the turn and the centre
    /// are compared in `place`.
    nonisolated private static func nearly(_ a: CGSize, _ b: CGSize) -> Bool {
        abs(a.width - b.width) < 0.01 && abs(a.height - b.height) < 0.01
    }

    /// The fit the launcher gives a window: its scale and, for some, a turn.
    ///
    /// A guest sized its window from the 320x480 screen it was told it has, so
    /// left alone it draws a small rectangle in the corner of a modern
    /// display. Scaling the *window* rather than anything inside it is what
    /// keeps touches working: UIKit maps them back through this transform, so
    /// the guest goes on hit-testing in the coordinates it was built for.
    private static func launchersFit(_ w: UIWindow) -> CGAffineTransform {
        guard w !== GuestChromeWindow.shared.window else { return .identity }
        let k = fitted(w).scale
        let scale = CGAffineTransform(scaleX: k, y: k)
        // A landscape guest is turned back here.
        //
        // Every one of them was written for the upright 320x480 that UIScreen
        // reported to every app of the era -- see guestScreen -- and rotated
        // its own world into it, because that was the only way to be landscape.
        // So the window it is given is tall, with a landscape picture lying on
        // its side inside, and a quarter turn is what a person did by holding
        // the phone sideways. The window's transform is also what maps a touch
        // back into the guest's coordinates, so turning it here keeps a finger
        // over what is drawn under it -- which a rotation applied anywhere else
        // would not.
        //
        // And a window the guest keeps upright where its others are laid the
        // long side across, for the same reason: see staysUpright.
        //
        // Which way is the window's own question: see quarterTurn(for:).
        guard Ios32Runtime.guestTurnsItself() || staysUpright(w) else { return scale }
        return scale.rotated(by: quarterTurn(for: w))
    }

    /// Whether `w` is a window of a guest handed the landscape screen that
    /// is kept upright, the portrait screen it was framed as, and turned as a
    /// whole as every window of a guest that turns itself is.
    ///
    /// UIKit of iPhone OS 3 turned the view of a controller and nothing else,
    /// and UIScreen was 320x480 however the phone was held. A library that
    /// put a panel up in a window of its own -- a social SDK's notice, a
    /// window made with -init and framed as UIScreen's bounds -- turned the
    /// panel itself, for the orientation it was told, and moved it to the
    /// edge of the upright window that the hand holding the phone made the
    /// top. Laid the long side across here, that window had the panel on its
    /// side at the edge of the picture, and the follower then made it the
    /// landscape screen's shape, which moved nothing it held.
    ///
    /// The core decides it, as the guest frames the window, turns a view
    /// straight in it or adds one, and at every fit and settle, and keeps
    /// the answer on the window's layer, where this reads it the way
    /// `resting` reads a film window's turn: see
    /// ios32::aWindowStaysUpright for which windows, and
    /// +[Ios32Runtime reconsiderUprightWindows]. Such a window keeps its
    /// bounds (guestScreen(for:)), is given the launcher's quarter turn here
    /// and measured with its sides swapped in `fitted`, so it covers the
    /// picture the others do; the follower and the settle do not make it the
    /// landscape screen's shape, and undoEraTurns, which looks only at
    /// windows the long side across, never reaches it.
    /// IOS32_UPRIGHT_WINDOWS=0 keeps none.
    static func staysUpright(_ w: UIWindow) -> Bool {
        (w.layer.value(forKey: "ios32UprightWindow") as? Bool) == true
    }

    /// Whether `w`, a landscape game's window, lies upright for now, for a page
    /// made for the upright window that the guest put straight into it.
    ///
    /// A publisher's network page is 320x480, goes into the game's window with
    /// -addSubview:, and the status bar is set upright beside it. On a device
    /// that window was upright all along and the game's view turned inside it,
    /// so the page filled it; the person turned the device to read it, and back
    /// once it was gone (tools/devprobe, fw.bar.page). Here the window is laid
    /// the long side across, and the page hung off its lower edge. So the
    /// window is what it was then for as long as the page is up. See
    /// layUnderPages, and HostFollow, which turns the host.
    static func isUnderAPage(_ w: UIWindow) -> Bool {
        (w.layer.value(forKey: "ios32UnderAPage") as? Bool) == true
    }

    /// Whether `v`, straight in a window of the guest's, is such a page: seen,
    /// level, as wide as the upright screen, and too tall for the landscape one.
    /// One of 320x480 is that on a 320x568 screen too. Not what UIKit keeps the
    /// root's view in, or one presented from it: once the window is upright that
    /// is as large.
    private static func isAnUprightPage(_ v: UIView, in w: UIWindow) -> Bool {
        var controller = w.rootViewController
        while let c = controller {
            if c.viewIfLoaded?.isDescendant(of: v) == true { return false }
            controller = c.presentedViewController
        }
        let screen = Ios32Runtime.guestScreenSize(), f = v.frame
        return !v.isHidden && v.alpha > 0 && v.transform.isIdentity &&
            abs(f.minX) < 0.5 && abs(f.width - screen.height) < 0.5 && f.minY > -0.5 &&
            f.height > screen.height + 0.5 && f.maxY < screen.width + 0.5
    }

    /// Lays the guest's windows upright under a page put into them, and across
    /// again once it has gone, and answers whether one is under a page now. The
    /// game was turned for `landscape`.
    ///
    /// What fills the window is given the turn UIKit had given it there before
    /// the window has its other shape: UIKit keeps a root's view to its window
    /// by its frame, so its bounds are the same before and after and nothing
    /// in it is laid out again. undoEraTurns takes the turn off.
    static func layUnderPages(_ landscape: Landscape) -> Bool {
        let says = Ios32Runtime.guestSaysUprightOverItsLandscape()
        var under = false
        for w in Ios32Runtime.guestWindows() where isPlaced(w) && guestsTurn(of: w) == nil && !staysUpright(w) {
            let hasOne = says && w.subviews.contains { isAnUprightPage($0, in: w) }
            under = under || hasOne
            guard hasOne != isUnderAPage(w) else { continue }
            w.layer.setValue(hasOne ? true : nil, forKey: "ios32UnderAPage")
            var game: [UIView] = []
            if hasOne {
                let across = w.bounds.size
                let root = w.rootViewController?.viewIfLoaded
                game = (w.subviews.filter { root?.isDescendant(of: $0) != true } + (root.map { [$0] } ?? []))
                    .filter { $0.transform.isIdentity && nearly($0.bounds.size, across) }
                for v in game {
                    v.transform = CGAffineTransform(rotationAngle: landscape.uikitsTurn)
                    v.layer.setValue(true, forKey: "ios32EraTurned")
                }
            }
            place(w, resizing: true)
            // Held by its bounds and its centre as the window was resized, and
            // that centre was the other shape's.
            for v in game { v.center = CGPoint(x: w.bounds.midX, y: w.bounds.midY) }
            if !hasOne { undoEraTurns() }
            NSLog("ios32: a landscape game's window is %@", hasOne
                  ? "upright under a page the guest put into it, as its device's was"
                  : "the long side across again: the upright page put into it has gone")
        }
        return under
    }

    /// The screen `w` is given: the guest's, or that screen upright for a
    /// window the guest keeps upright. See staysUpright.
    ///
    /// One the guest turned a quarter itself has it with the sides exchanged,
    /// which is how the guest makes its bounds, unless it left them as they
    /// were: the picture is then what it put in them, off the window's own
    /// edges, and the bounds are the guest's.
    private static func guestScreen(for w: UIWindow) -> CGSize {
        let own = screenAround(w)
        guard turnedByHand(w) != nil, !nearly(w.bounds.size, own) else { return own }
        return CGSize(width: own.height, height: own.width)
    }

    /// The screen `w` lies in, whatever turn the guest gave it: the guest's,
    /// or that screen upright. See guestScreen(for:).
    private static func screenAround(_ w: UIWindow) -> CGSize {
        let want = Ios32Runtime.guestScreenSize()
        return staysUpright(w) || isUnderAPage(w) ? CGSize(width: want.height, height: want.width) : want
    }

    /// The turn the guest gave `w` itself, nil where it gave none. The bridge
    /// keeps it on the window's layer: see window_places.mm.
    private static func guestsTurn(of w: UIWindow) -> CGAffineTransform? {
        (w.layer.value(forKey: "ios32GuestTurn") as? NSValue)?.cgAffineTransformValue
    }

    /// The landscape the guest turned `w` for itself, a quarter one way or
    /// the other, or nil. Not a film's window, whose film is laid out by the
    /// orientation it is told: see ios32::filmTurnInItsWindow.
    private static func turnedByHand(_ w: UIWindow) -> Landscape? {
        guard w.layer.value(forKey: "ios32FilmWindow") == nil else { return nil }
        return guestsTurn(of: w).flatMap { Landscape(uikitsTurn: $0) }
    }

    /// Whether the launcher has placed `w`: it carries more than the turn the
    /// guest gave it.
    static func isPlaced(_ w: UIWindow) -> Bool {
        guard let own = guestsTurn(of: w) else { return !w.transform.isIdentity }
        // A scale of nothing leaves nothing of the fit in what it carries.
        if abs(own.a * own.d - own.b * own.c) < 1e-9 {
            return !((w.layer.value(forKey: "ios32FitUnder") as? NSValue)?.cgAffineTransformValue.isIdentity ?? true)
        }
        return !isWhereItWouldBePut(centre: .zero, at: .zero, transform: w.transform, turn: own)
    }

    /// Whether `w` is a window smaller than any screen of the era -- a notice,
    /// a strip over the status bar, a field above the keyboard -- which is
    /// placed where the guest put it on its screen and at the size it made it.
    ///
    /// Not one the launcher gave the guest's screen, whose size is a slip:
    /// see slipped.
    private static func isSmall(_ w: UIWindow) -> Bool {
        let size = w.bounds.size
        guard keepsWindowsTurns, size.width > 0, size.height > 0, !isScreenSized(size),
              w.layer.value(forKey: "ios32GivenTheScreen") == nil else { return false }
        return !isPlaced(w) || w.layer.value(forKey: "ios32SmallWindow") != nil
    }

    /// The same, asked as `w` is about to be placed: where the guest put a
    /// window that is small, or that it turned, is noted before the launcher
    /// first moves it from there, and that it is small for as long as it is.
    private static func notesItIsSmall(_ w: UIWindow) -> Bool {
        let small = isSmall(w)
        if !isPlaced(w), small || guestsTurn(of: w) != nil || screensCorner(in: w) != nil {
            w.layer.setValue(NSValue(cgPoint: w.frame.origin), forKey: "ios32GuestOrigin")
        }
        w.layer.setValue(small ? true : nil, forKey: "ios32SmallWindow")
        return small
    }

    /// IOS32_WINDOW_TURN=0: no window's own turn is kept, and one smaller
    /// than the screen is left where UIKit has it. See docs/debugging.md.
    static let keepsWindowsTurns = ProcessInfo.processInfo.environment["IOS32_WINDOW_TURN"] != "0"

    /// Asks the core again which of the guest's windows are kept upright,
    /// and where any answer changed places again, without a resize, every
    /// window placed already: the one whose answer changed is turned, or is
    /// no longer, and the rest are found where they are put. See
    /// staysUpright. A window not yet placed is the fit's to place, and
    /// reads the answer there.
    static func reconsiderUprightWindows() {
        guard Ios32Runtime.reconsiderUprightWindows() else { return }
        for w in Ios32Runtime.guestWindows() where isPlaced(w) {
            place(w, resizing: false)
        }
    }

    /// Places `w` again, without a resize, as the core has just changed its
    /// mind about whether it is kept upright: the guest has framed it,
    /// turned a view straight in it or added one, and the answer is not the
    /// one it was placed by. Only a window placed already. See
    /// Ios32Runtime.setUprightWindowHandler in LauncherModel.boot.
    static func placeAgain(_ w: UIWindow) {
        guard isPlaced(w) else { return }
        place(w, resizing: false)
    }

    /// Where a window sits when nothing is moving: the launcher's fit, and
    /// under it the turn the guest gave the window.
    ///
    /// A window lay in the upright screen on a device, and a guest turned one
    /// in those terms: a game that drew its landscape in a window it had
    /// turned a quarter and given the bounds with the sides exchanged, or one
    /// that sends the window its film plays in a half turn as the film starts
    /// and lays a button over the film for a window so turned. The bridge
    /// keeps the guest's turn on the window's layer (see window_places.mm)
    /// and it goes first, the fit after it, at every placement -- or the next
    /// settle writes the fit alone over a turn the guest still counts on.
    private static func resting(_ w: UIWindow) -> CGAffineTransform {
        let fit = launchersFit(w)
        if let turn = guestsTurn(of: w) { return turn.concatenating(fit) }
        return fit
    }

    /// Which quarter, which is the landscape the guest is told it is in.
    ///
    /// A person held the phone one way or the other, and the app turned its
    /// world to match the orientation it was told: LandscapeRight with the top
    /// of its picture along the upright window's right edge, LandscapeLeft
    /// along its left. The turn back has to be the same one. It was always the
    /// first, and every app told LandscapeLeft came up upside down inside a
    /// window turned the other way, with each tap landing on the far side of
    /// what was drawn under it.
    ///
    /// And a landscape, never "not LandscapeLeft": a guest told it is upright
    /// or upside down -- its own -setStatusBarOrientation: of 1 or 2, which
    /// did not turn the host (iOS 6's root that does not allow it, a phone
    /// with no upside down) -- is still turned as a landscape app, and draws
    /// for the landscape it had. Taken for LandscapeRight's, a LandscapeLeft
    /// app came round upside down at the next placement. Which landscape is
    /// Landscape.ofTheGuestsWorld's to say.
    ///
    /// And asked again at every placement, so it follows what the guest says
    /// of itself after its launch. The device turned from one landscape to
    /// the other turns the scene half round and tells such a guest nothing
    /// (see ios32::orientationsTheGuestTurnsTo): it is still drawn for the
    /// first, and the scene's half turn alone keeps it upright. One that says
    /// with the bar that it now draws for the other has its window's quarter
    /// turned the other way. See HostFollow.
    static var quarterTurn: CGFloat {
        Landscape.ofTheGuestsWorld(
            told: Ios32Runtime.guestInterfaceOrientation(),
            turnedFor: Ios32Runtime.orientations(for: Ios32Runtime.runningApp()).rawValue
        ).turnBack
    }

    /// The quarter turn of `w`, a window of a guest that turns its own world:
    /// back for the landscape the guest turned the view that fills it, where
    /// it turned one, and otherwise for the landscape it is told
    /// (quarterTurn). See Landscape.ofTheGuestsWindow.
    ///
    /// A phone of the day never turned such a window: the guest turned its
    /// root view itself, a quarter one way or the other, as UIKit turned a
    /// controller's, and the person held the phone the way that made it
    /// upright. Here the screen is the phone held, so the window is turned by
    /// the inverse of the view's own turn and the two come out level. Asked
    /// at every placement, and the bridge has a window placed again when the
    /// guest gives such a view a quarter turn (Ios32AGuestTurnsAView): a
    /// Unity 3 game turns its GL view for the landscape it is told as it
    /// starts and for the other after its splash, by its own setting, and
    /// tells no one. A window kept upright is turned for the panel in it,
    /// which is the orientation the guest is told (staysUpright).
    /// IOS32_OWN_ROOT_TURN=0 turns every window by the orientation the guest
    /// is told, as before.
    static func quarterTurn(for w: UIWindow) -> CGFloat {
        // The window the guest turned itself is its picture as much as such a
        // view is, and the two turns come out level.
        if followsTheGuestsOwnTurn, let own = turnedByHand(w) { return own.turnBack }
        guard !staysUpright(w), followsTheGuestsOwnTurn, let own = guestsOwnTurn(of: w)
        else { return quarterTurn }
        return Landscape.ofTheGuestsWindow(
            viewTurnedFor: own,
            told: Ios32Runtime.guestInterfaceOrientation(),
            turnedFor: Ios32Runtime.orientations(for: Ios32Runtime.runningApp()).rawValue
        ).turnBack
    }

    /// IOS32_OWN_ROOT_TURN=0: no window follows its guest's own turn.
    static let followsTheGuestsOwnTurn =
        ProcessInfo.processInfo.environment["IOS32_OWN_ROOT_TURN"] != "0"

    /// The landscape of the guest's own quarter turn of the view that fills
    /// `w` -- its picture -- or nil where there is none.
    ///
    /// Down from the window through what covers it -- UIKit's wrappers of a
    /// root controller's view, and whatever the guest put there itself --
    /// level and at least the window's size, frontmost first; the first that
    /// covers the window turned, a quarter and nothing else, is the one. A
    /// view that covers it turned any other way stops the search: that is not
    /// a picture turned for a landscape. A picture's size is read through its
    /// turn, so a 568x320 view turned in a 320x568 window covers it, and so
    /// does a square one turned in a narrower window.
    static func guestsOwnTurn(of w: UIWindow) -> Landscape? {
        let need = w.bounds.size
        func covers(_ v: UIView) -> Bool {
            let f = v.frame
            return f.minX <= 0.5 && f.minY <= 0.5 && f.maxX >= need.width - 0.5 && f.maxY >= need.height - 0.5
        }
        var level: [UIView] = [w]
        for _ in 0..<5 {
            var next: [UIView] = []
            for holder in level {
                for v in holder.subviews.reversed() where !v.isHidden && covers(v) {
                    if v.transform.isIdentity {
                        next.append(v)
                    } else {
                        return Landscape(uikitsTurn: v.transform)
                    }
                }
            }
            if next.isEmpty { return nil }
            level = next
        }
        return nil
    }

    /// Says, for each of the guest's windows, whether it turned with its scene
    /// when the device turned the scene half round: where UIKit has it on the
    /// scene, its axis carried into the scene's coordinate space against the
    /// one its transform gives it. A window turned with its scene keeps its
    /// picture upright, the scene being the way the device is held; one left
    /// half a turn behind shows it upside down, and would need the half turn
    /// added to its own. Said, not acted on: which of the two UIKit does with
    /// a guest's window -- one with no root controller above all -- is what
    /// this is here to find out on a device. See HostFollow.sceneTurned.
    static func sayWhetherTheWindowsTurnedWithTheScene(_ scene: UIWindowScene) {
        for w in Ios32Runtime.guestWindows() where !w.isHidden && w.windowScene === scene {
            let o = w.convert(CGPoint.zero, to: scene.coordinateSpace)
            let x = w.convert(CGPoint(x: 1, y: 0), to: scene.coordinateSpace)
            let behind = halfATurnBehind(seen: CGVector(dx: x.x - o.x, dy: x.y - o.y),
                                         meant: CGVector(dx: w.transform.a, dy: w.transform.b))
            NSLog("ios32: a guest window (%@, root %@) %@ its scene, now in orientation %ld",
                  NSCoder.string(for: w.bounds.size),
                  w.rootViewController.map { NSStringFromClass(type(of: $0)) } ?? "none",
                  behind ? "is half a turn behind" : "turned with",
                  scene.interfaceOrientation.rawValue)
        }
    }

    /// Whether a window's axis on its scene, `seen`, points the other way from
    /// the one its transform gives it, `meant`: half a turn behind.
    nonisolated static func halfATurnBehind(seen: CGVector, meant: CGVector) -> Bool {
        seen.dx * meant.dx + seen.dy * meant.dy < 0
    }

    /// The quarter turn of a picture the app shipped, for the landscape it was
    /// drawn for: the furniture a window kept (turnWhatTheWindowKept), which
    /// is the launch image's own fact -- see LaunchIndicatorWindow.splash.
    /// Not the landscape the scene settled in: a plist that names both
    /// landscapes leaves that to the system, which chose LandscapeRight for an
    /// app whose plist starts it in LandscapeLeft, and its picture was drawn
    /// for the second. See Landscape.ofTheAppsArtwork.
    static var artworkTurn: CGFloat {
        let app = Ios32Runtime.runningApp()
        return Landscape.ofTheAppsArtwork(
            launch: Ios32Runtime.launchOrientation(for: app),
            stated: Ios32Runtime.guestStatedOrientation().rawValue,
            told: Ios32Runtime.guestInterfaceOrientation()
        ).turnBack
    }

    /// The quarter turn of what a window kept, 1 clockwise and -1 the other way:
    /// its artwork's as the app was launched, and from the first turn with the
    /// device that of the landscape the app was turned to. See
    /// keepFurnitureToTheGlass.
    private static var furnitureTurn: Int {
        guard Ios32Runtime.guestWasTurned(),
              let now = Landscape(interface: Ios32Runtime.guestInterfaceOrientation())
        else { return artworkTurn > 0 ? 1 : -1 }
        return now.turnBack > 0 ? 1 : -1
    }

    /// Where a picture of a guest's screen goes, for something that is not the
    /// guest's window.
    ///
    /// Which is one thing: the app's own launch image, shown behind the
    /// progress card while the app is starting -- see
    /// LaunchIndicatorWindow.splash. That image is a picture of the screen the
    /// app was drawn for, exactly as the window that follows it is, so it is
    /// placed by the same two calls a window is: the fit, and the quarter turn
    /// a landscape app's own picture needs.
    ///
    /// `stored` is the image at its own size and the way round the file has it,
    /// which for a landscape app of this era is upright with the picture lying
    /// on its side: iOS put an iPhone app's launch image on the glass as the
    /// file is, with the phone already held the way the app starts, so the
    /// file is portrait and the artwork in it lies a quarter round for that
    /// landscape. `drawnFor` is that landscape, and nil for a picture that is
    /// not to be turned.
    ///
    /// Turned back for that landscape and no other -- the turn `resting` gives
    /// a guest's window drawn for it. It was always LandscapeRight's, so every
    /// app that starts in LandscapeLeft had its launch image upside down
    /// behind the card and the right way up once the app arrived.
    ///
    /// Nothing may ask the runtime for the turn at this moment, which is why it
    /// is an argument: this runs before the launch, and setScreenOverride --
    /// which is what decides `guestTurnsItself` -- is inside it. Asking would
    /// have answered for the app that ran last.
    static func splashPlacement(_ stored: CGSize, drawnFor: Landscape?, in w: UIWindow)
        -> (centre: CGPoint, transform: CGAffineTransform) {
        let f = fitted(w, have: stored, turning: drawnFor != nil)
        let scale = CGAffineTransform(scaleX: f.scale, y: f.scale)
        guard let drawnFor else { return (f.centre, scale) }
        return (f.centre, scale.rotated(by: drawnFor.turnBack))
    }

    /// How large the guest's picture is and where its middle goes.
    ///
    /// One answer for both because they are one decision: the scale settles
    /// the size, and the size settles whether the picture can sit on the
    /// middle of the display rather than on the middle of the room it was
    /// fitted into.
    ///
    /// The room is the safe area less the launcher's strip -- see playfield --
    /// and the fit inside it is uniform, so nothing of the guest is ever drawn
    /// in the system's insets or under the way out.
    ///
    /// Then it is put on the middle of the *display* wherever that still
    /// leaves it inside the room, and on the middle of the room otherwise. The
    /// strip is at one end of the screen and there is nothing at the other, so
    /// centring in what is left would push every guest away from the strip by
    /// half its thickness -- a picture visibly off-centre on the glass for a
    /// reason nobody looking at it can see. Where the room has slack the
    /// picture takes it back; where it has none it stays where it fits.
    ///
    /// `have` and `turning` are the window's own size and the runtime's answer
    /// unless they are given. They are given for one thing only: the launch
    /// image, which is a picture of a screen no window has yet -- see
    /// LaunchIndicatorWindow.splash. Putting that through this arithmetic
    /// rather than beside it is what makes the splash and the app that follows
    /// it the same rectangle on the glass, which is the whole of why it is
    /// worth showing at all.
    private static func fitted(_ w: UIWindow, have: CGSize? = nil,
                               turning: Bool? = nil)
        -> (scale: CGFloat, centre: CGPoint) {
        // Two rectangles, and they are two questions.
        //
        // `into` is the shape the picture is fitted to and `room` is where it
        // is then allowed to sit. For the automatic fit they are the same
        // rectangle. For 3:2 they are not, and conflating them is what made
        // that setting immovable: the stage is a 3:2 frame *already centred in
        // the room*, so a picture fitted to it exactly fills it, and a test
        // asking whether the picture could move within the stage is a test of
        // a rectangle against itself. A turned guest came out thirty points
        // left of the display's middle with nothing to say why.
        let room = room(w)
        let into = stage(w)
        let middle = CGPoint(x: room.midX, y: room.midY)
        // A window smaller than the guest's screen is part of its picture, at
        // the picture's scale; it is put in its place below.
        let small = have == nil && isSmall(w)
        let have = have ?? (small ? screenAround(w) : sizeOnItsScreen(w))
        guard have.width > 0, have.height > 0, into.width > 0, into.height > 0
        else { return (1, middle) }
        // Measured against what the window covers once turned, which swaps its
        // sides. See resting, and staysUpright for the one window of a guest
        // handed the landscape screen that is turned.
        let turned = turning ?? (Ios32Runtime.guestTurnsItself() || staysUpright(w))
        let extent = turned ? CGSize(width: have.height, height: have.width) : have
        let k = min(into.width / extent.width, into.height / extent.height)
        let size = CGSize(width: extent.width * k, height: extent.height * k)
        let screen = screenSize(w)
        let glass = CGPoint(x: screen.width / 2, y: screen.height / 2)
        // Each axis on its own, which is the whole of this.
        //
        // One test for both was the same question asked twice and it failed in
        // the ordinary case. A turned guest can fill the room's height exactly,
        // so a picture on the middle of the glass does not fit vertically --
        // and with a single test the *horizontal* answer fell back with it,
        // leaving the picture thirty-four points left of the display's middle
        // with the room's own slack unused. The axes do not constrain each
        // other: the strip is on one edge, and the other three are free.
        //
        // Half a point of slack on each. A picture that exactly fills the room
        // is the ordinary case rather than a rare one -- it is what the guest
        // is told its screen is whenever the screen setting says so -- and the
        // two rectangles are arrived at by different arithmetic.
        func middleOf(_ low: CGFloat, _ high: CGFloat,
                      _ want: CGFloat, _ extent: CGFloat) -> CGFloat {
            let fits = want - extent / 2 >= low - 0.5 && want + extent / 2 <= high + 0.5
            return fits ? want : (low + high) / 2
        }
        let centre = CGPoint(
            x: middleOf(room.minX, room.maxX, glass.x, size.width),
            y: middleOf(room.minY, room.maxY, glass.y, size.height))
        guard small else { return (k, centre) }
        let off = fromTheMiddleOfItsScreen(w, turnedWhole: turned)
        return (k, CGPoint(x: centre.x + off.x * k, y: centre.y + off.y * k))
    }

    /// The size `w` covers on the guest's screen: its bounds, or those with
    /// the sides exchanged where the guest turned it a quarter and gave it
    /// bounds the other way round from the screen.
    private static func sizeOnItsScreen(_ w: UIWindow) -> CGSize {
        let size = w.bounds.size, own = screenAround(w)
        guard turnedByHand(w) != nil, (size.width > size.height) != (own.width > own.height) else { return size }
        return CGSize(width: size.height, height: size.width)
    }

    /// Where the middle of `w`, a window smaller than the guest's screen, is
    /// from the middle of that screen, in the guest's points and turned as
    /// the picture is: `turnedWhole` where the launcher turns the window.
    ///
    /// By the corner of the frame the guest gave it, which the bridge keeps
    /// ("ios32GuestOrigin", window_places.mm), and the box its bounds have
    /// under the guest's turn of it. In a guest handed the landscape screen
    /// that corner is in the upright one all the same, whichever way the
    /// window itself is laid.
    private static func fromTheMiddleOfItsScreen(_ w: UIWindow, turnedWhole: Bool) -> CGPoint {
        let size = w.bounds.size
        let box = CGRect(x: -size.width / 2, y: -size.height / 2, width: size.width, height: size.height)
            .applying(guestsTurn(of: w) ?? .identity)
        let corner = (w.layer.value(forKey: "ios32GuestOrigin") as? NSValue)?.cgPointValue ?? w.frame.origin
        var screen = screenAround(w)
        let upright = !turnedWhole && Ios32Runtime.guestWindowsLieUpright()
        if upright { screen = CGSize(width: screen.height, height: screen.width) }
        let off = CGPoint(x: corner.x - box.minX - screen.width / 2, y: corner.y - box.minY - screen.height / 2)
        return turnedWhole || upright ? off.applying(CGAffineTransform(rotationAngle: quarterTurn(for: w))) : off
    }

    /// The shape a guest's picture is fitted to.
    ///
    /// Only the size of it is read -- `fitted` places the picture against the
    /// playfield, not against this -- so where this rectangle sits says
    /// nothing. For the automatic fit it *is* the playfield; for 3:2 it is a
    /// frame of that shape cut out of it.
    ///
    /// The fit is uniform, so a picture that is not this shape is letterboxed
    /// rather than stretched. That is not a preference. The window's transform is
    /// also what maps a touch back into the coordinates the guest hit-tests
    /// in, so a non-uniform scale is one that leaves a finger pointing at
    /// something other than what is drawn under it -- and a game of 2011
    /// pulled out to a modern aspect looks exactly as wrong as it sounds.
    private static func stage(_ w: UIWindow) -> CGRect {
        stage(in: room(w), w)
    }

    private static func stage(in room: CGRect, _ w: UIWindow) -> CGRect {
        switch fit {
        case .automatic:
            return room
        case .threeToTwo:
            guard room.width > 0, room.height > 0 else { return room }
            // 3:2 the way round the app runs, which is a question for the
            // display rather than for the window: the launcher has turned to
            // suit the app by the time anything is settled -- see
            // LauncherModel.boot -- where a landscape app's window has not,
            // since it comes out of a nib that records an upright screen. See
            // layout.
            let screen = screenSize(w)
            let want = screen.width > screen.height ? CGSize(width: 3, height: 2)
                                                    : CGSize(width: 2, height: 3)
            let k = min(room.width / want.width, room.height / want.height)
            let size = CGSize(width: want.width * k, height: want.height * k)
            return CGRect(x: room.midX - size.width / 2,
                          y: room.midY - size.height / 2,
                          width: size.width, height: size.height)
        }
    }

    /// The strip the launcher keeps for its own controls.
    ///
    /// Inside the safe area and against its edge: across the top of it when
    /// the display is upright, down its trailing side when the display is
    /// turned. Not over the picture, because the picture is not given this --
    /// see playfield, which is the same rectangle subtracted.
    ///
    /// Which way round comes from the safe area's own shape rather than from
    /// the interface orientation, because that rectangle is the one both this
    /// and the placement are measured in. The launcher has turned to suit the
    /// app by the time anything is settled, so a landscape session's safe area
    /// is wide and an upright one's is tall.
    ///
    /// Empty when there is no scene to ask, which is every moment before the
    /// first window is on it.
    ///
    /// Empty too in a standalone app, which has no way out of the launcher's
    /// over it, the system being the way out of one: the picture is given all
    /// of the room. See strip for what is still placed in it there.
    static func controlBand(_ w: UIWindow) -> CGRect {
        Ios32Runtime.isStandalone() ? .zero : strip(w)
    }

    /// Where that strip is, kept or not. In a standalone app it is not, and
    /// the system information is where it would be, over the picture.
    static func strip(_ w: UIWindow) -> CGRect {
        guard let safe = safeArea(w), safe.width > 0, safe.height > 0 else { return .zero }
        if safe.height >= safe.width {
            return CGRect(x: safe.minX, y: safe.minY, width: safe.width,
                          height: min(bandAcross, safe.height))
        }
        let side = min(bandDown, safe.width)
        return CGRect(x: safe.maxX - side, y: safe.minY,
                      width: side, height: safe.height)
    }

    /// The way out's rectangle and whether it is over the guest's picture,
    /// in `w`'s coordinates; nil where there is no strip to measure.
    ///
    /// Its corner first, at the far end of the strip: upright, padded in from
    /// the trailing edge of the safe area and on the middle of the strip
    /// across the top; turned, against the trailing edge and padded down from
    /// the top. The same corner whether the strip is kept or given up -- see
    /// GuestControls.place for why the two axes differ. Then off the picture
    /// or wholly on it, as WayOutPlace says, from where the picture is.
    static func wayOut(_ w: UIWindow) -> (close: CGRect, over: Bool)? {
        let band = controlBand(w)
        guard band.width > 0, band.height > 0, let safe = safeArea(w) else { return nil }
        let side = GuestChromeOverlay.side
        let pad = GuestChromeOverlay.inset
        let corner = band.width > band.height
            ? CGRect(x: band.maxX - pad - side, y: band.midY - side / 2, width: side, height: side)
            : CGRect(x: band.maxX - side, y: band.minY + pad, width: side, height: side)
        return WayOutPlace.place(corner: corner, picture: picture(w), safe: safe)
    }

    /// Where the guest's picture is, in `w`'s coordinates: the screen it was
    /// told, the way round it lies, placed by the arithmetic its windows are
    /// placed by (`fitted`). Nil where there is no guest to ask about.
    ///
    /// The screen it was told and not one of its windows, for the reason
    /// controlsOverlap gives: every window of a session gets the same answer,
    /// and a small one -- an alert's, a keyboard's -- cannot move the control.
    static func picture(_ w: UIWindow) -> CGRect? {
        guard let shape = guestShape(), shape.screen.width > 0, shape.screen.height > 0
        else { return nil }
        let f = fitted(w, have: shape.screen, turning: shape.turned)
        let extent = HostStatusBar.extent(shape.screen, turned: shape.turned)
        let size = CGSize(width: extent.width * f.scale, height: extent.height * f.scale)
        return CGRect(x: f.centre.x - size.width / 2, y: f.centre.y - size.height / 2,
                      width: size.width, height: size.height)
    }

    /// The part of the display a guest may use, and the whole of the rule.
    ///
    /// The safe area, less the strip above. Nothing of the guest is drawn in
    /// the system's insets and nothing under the launcher's own controls.
    /// Where the screen setting tells the guest a screen of the display's own
    /// room, it is told the safe area itself and given all of it, and the
    /// controls are over its picture: see safeAreaSize and controlsOverlap.
    ///
    /// What it costs is the one place this could have gone either way. A tab
    /// bar an app puts at the foot of its screen lands at the foot of *this*,
    /// which is above the home indicator rather than behind it, so a strip of
    /// black is left below it where a native app's bar would have carried its
    /// background down to the glass. Reaching past the safe area to close that
    /// would be drawing under the indicator for every guest to flatter the few
    /// that have a bar there, and it would put a game's own bottom row under
    /// it as well -- which is exactly what the setting is meant to prevent.
    static func playfield(_ w: UIWindow) -> CGRect? {
        guard let safe = safeArea(w), safe.width > 0, safe.height > 0
        else { return nil }
        let band = controlBand(w)
        guard band.width > 0, band.height > 0 else { return whole(safe) }
        if band.width >= safe.width {
            return whole(CGRect(x: safe.minX, y: band.maxY, width: safe.width,
                                height: max(safe.maxY - band.maxY, 0)))
        }
        return whole(CGRect(x: safe.minX, y: safe.minY,
                            width: max(band.minX - safe.minX, 0),
                            height: safe.height))
    }

    /// The same rectangle in whole points, and never a point larger.
    ///
    /// The guest is told this rectangle's size and its window is then fitted
    /// into the rectangle itself, so the two have to be the same number. A
    /// screen size is an integer -- guestScreen writes it as "402x734" -- and
    /// a room that kept a fraction the size did not is a scale of 0.9997 and a
    /// guest that has stopped drawing one pixel to one point. Inwards on both
    /// edges, because outwards is back over the inset the whole rule is about.
    /// Where a guest's picture is actually placed: the playfield, or the whole
    /// safe area when the strip is given up. See controlsOverlap.
    ///
    /// A guest told the safe area by "Use the whole screen" -- see safeAreaSize -- is
    /// one of the second: the strip would cost it the size it was told, so it
    /// has the whole of the safe area and the way out is over its picture.
    ///
    /// And for a guest the display's shape, the safe area with the status
    /// bar's band given back: placed as on its device, whether the host's bar
    /// is hidden over it or laid over the band its own bar covered. See
    /// devicesRoom and HostStatusBar.room.
    private static func room(_ w: UIWindow) -> CGRect {
        if let device = devicesRoom(w)?.rect { return whole(device) }
        if controlsOverlap(w), let safe = safeArea(w), safe.width > 0, safe.height > 0 {
            return whole(safe)
        }
        return playfield(w) ?? CGRect(origin: .zero, size: screenSize(w))
    }

    /// Whether keeping the strip would cost the picture its size, in which case
    /// the picture has the whole safe area and the strip is given up.
    ///
    /// Not whether the way out is over the picture, which it used to be taken
    /// for. That is where the picture then is: a picture held by the
    /// display's height on a display wider than it -- a phone app on the open
    /// Duo, or on a tablet -- leaves black at its sides and the way out in
    /// it. See WayOutPlace, which asks it of the two rectangles.
    ///
    /// The strip is free on most displays: a phone app of 320x480 on a phone of
    /// today is held by the display's width and has a band of black above and
    /// below it that the strip is part of, so the picture is the same size with
    /// it or without it. It is not free when the guest is the display's own
    /// shape. An iPad app on an iPad is told the iPad's 768x1024, and taking
    /// forty-four points off the top for a control meant drawing the whole app
    /// smaller than the iPad it ran on ever did -- a shrink no real one had.
    /// So the question is asked of the scale: fit the picture with the strip
    /// and without it, and if the strip makes it smaller, there is no room for
    /// one. The same is true of any guest told the safe area by "Use the whole screen"
    /// (safeAreaSize), which is the display's room less the system's and so,
    /// with the strip taken out as well, smaller than it was told.
    ///
    /// Asked of the screen the guest was told rather than of one of its
    /// windows, so every window of a session gets the same answer and a small
    /// one -- an alert's, a keyboard's -- cannot move the control. Through the
    /// same shape `fitted` uses: turned for a guest that turns itself, and the
    /// 3:2 frame when that is the fit, since a frame that is already narrower
    /// than the display may have the room the display does not.
    static func controlsOverlap(_ w: UIWindow) -> Bool {
        guard let safe = safeArea(w), safe.width > 0, safe.height > 0,
              let kept = playfield(w), kept.width > 0, kept.height > 0
        else { return false }
        let want = Ios32Runtime.guestScreenSize()
        guard want.width > 0, want.height > 0 else { return false }
        let extent = Ios32Runtime.guestTurnsItself()
            ? CGSize(width: want.height, height: want.width) : want
        func scale(_ room: CGRect) -> CGFloat {
            let into = stage(in: room, w)
            guard into.width > 0, into.height > 0 else { return 0 }
            return min(into.width / extent.width, into.height / extent.height)
        }
        // A thousandth, because the two rooms are whole points cut from the
        // same safe area and the strip is forty of them: a difference smaller
        // than that is arithmetic, not the strip.
        return scale(kept) < scale(whole(safe)) * 0.999
    }

    private static func whole(_ r: CGRect) -> CGRect {
        let x = r.minX.rounded(.up), y = r.minY.rounded(.up)
        return CGRect(x: x, y: y,
                      width: max(r.maxX.rounded(.down) - x, 0),
                      height: max(r.maxY.rounded(.down) - y, 0))
    }

    /// Puts a guest window at the size and place its contents expect.
    ///
    /// The window itself often comes out of the guest's main nib, which
    /// records the one screen that existed when it was drawn -- 320x480,
    /// upright, whichever way round the app actually runs. A landscape app
    /// then lays its views out across the 480x320 it was told UIScreen is,
    /// inside a window still shaped for a portrait phone, and the half that
    /// does not fit simply hangs off the side.
    ///
    /// Not while `resizing` is false, which is the one thing done here that a
    /// guest can feel -- see fitNewWindows. The centring below happens either
    /// way, because it does not.
    private static func layout(_ w: UIWindow, resizing: Bool = true) {
        guard w !== GuestChromeWindow.shared.window else { return }
        let small = notesItIsSmall(w)
        let resizing = resizing && !small
        let corner = screensCorner(in: w)
        w.transform = .identity
        let want = guestScreen(for: w)
        if resizing, want.width > 0, want.height > 0, !nearly(w.bounds.size, want) {
            turnWhatTheWindowKept(w, resizingTo: want)
            if let corner {
                w.bounds.origin = corner
                w.layer.setValue(true, forKey: "ios32BeyondTheScreen")
                NSLog("ios32: a guest's window reaches beyond its screen; what is at %@ in it is at the corner",
                      NSCoder.string(for: corner))
            }
        }
        w.center = fitted(w).centre
    }

    /// Where the corner of the guest's screen is in `w`, a window the guest
    /// made larger than the screen and to begin above it or left of it; nil
    /// for any other.
    ///
    /// A game of iPhone OS 2 makes its window 500 points tall and 10 points
    /// up, its view as tall and as far up in the window, and draws in the 480
    /// at the lower end. Given the screen's size like every window, with its
    /// view at the window's corner, it lost 10 points of its picture at one
    /// end and showed as much of nothing at the other. So such a window has
    /// the screen's size and shows what the guest had put on the screen: its
    /// bounds begin there. An iPhone 5 of iOS 9 keeps the frame a window is
    /// given by -setFrame:, and shows this. The one it is made with it makes
    /// the whole screen for an app linked before iOS 5, which cuts that game
    /// as it was cut here; no iPhone of the game's day did (tools/devprobe,
    /// fw.windowframe.*).
    ///
    /// Not a window a controller's view is in: UIKit lays that one out by the
    /// window's bounds. Nor one of a guest handed the landscape screen, whose
    /// window's frame is in the upright one.
    private static func screensCorner(in w: UIWindow) -> CGPoint? {
        guard keepsWindowsTurns, guestsTurn(of: w) == nil, w.rootViewController == nil,
              !w.subviews.contains(where: { $0.next is UIViewController }) else { return nil }
        let kept = (w.layer.value(forKey: "ios32GuestOrigin") as? NSValue)?.cgPointValue ?? .zero
        let corner = isPlaced(w) ? kept : w.frame.origin
        let size = w.bounds.size, screen = screenAround(w)
        guard screen.height > screen.width, corner != .zero, corner.x <= 0, corner.y <= 0,
              corner.x + size.width >= screen.width, corner.y + size.height >= screen.height else { return nil }
        return CGPoint(x: 0 - corner.x, y: 0 - corner.y)
    }

    /// The furniture a guest hung on its window itself, turned the way UIKit's
    /// own rotation left it.
    ///
    /// Only for the one app shape this can happen to: a landscape app UIKit
    /// turned, whose window is therefore given the landscape screen here --
    /// see guestScreen and reconsiderGuestRotation -- when the window the app
    /// built is the portrait one its nib records. UIKit turned the *root
    /// controller's view* and never the window, so anything else in that
    /// window was laid out in the screen's own coordinates and drawn without a
    /// quarter turn, which meant an app that wanted artwork behind its
    /// interface shipped that artwork lying on its side. It is the same fact
    /// the launch image is placed by -- see LaunchIndicatorWindow.splash,
    /// where a landscape app's Default.png is a portrait file with the picture
    /// turned -- and it is true here for the same reason.
    ///
    /// A main nib that holds a 320x480 window with a 320x480 image view in it
    /// is the case. Resized to the landscape window by its own autoresizing
    /// mask, that picture comes out a quarter turn from the game drawn on top
    /// of it and stretched 3:2 the wrong way.
    ///
    /// Only a subview that filled the window it was in, and never the root
    /// controller's view or whatever UIKit has wrapped it in: that one UIKit
    /// did turn, and turnToTheWindow gives it the window's own shape a moment
    /// later. Reached through the responder chain as well as through
    /// `rootViewController`, because on the first fit the window has neither --
    /// adoptGuestRoots runs after it, which is the same order and for the same
    /// reason as everything else here.
    ///
    /// It owns the resize rather than following one, because the two cannot be
    /// separated: setting the window's frame runs every subview's autoresizing
    /// mask, and "it filled the window" is a question that has to be asked
    /// before that happens or every one of them answers yes.
    private static func turnWhatTheWindowKept(_ w: UIWindow, resizingTo want: CGSize) {
        let was = w.bounds.size
        let kept = furnitureToTurn(w, from: was, to: want)
        let shaped = alreadyTheNewShape(w, from: was, to: want)
        holdingItsTurnedViews(w, and: turnedForTheUprightWindow(w, to: want)) {
            w.frame = CGRect(origin: .zero, size: want)
        }
        w.layer.setValue(nil, forKey: "ios32SizeBeforeUIKits")
        // Parents first, so a child put back is not moved again by its
        // parent's mask.
        for (v, frame) in shaped where !nearly(v.frame.size, frame.size) || v.frame.origin != frame.origin {
            v.frame = frame
            NSLog("ios32: kept a guest's %@ at %@, the shape its window has now",
                  NSStringFromClass(type(of: v)), NSCoder.string(for: frame.size))
        }
        // And the turn taken back from furniture that had it, once the app
        // turns out to turn its own world after all. reconsiderGuestRotation
        // decides that late, after a settle has already given the app the
        // landscape screen and turned what filled its window. The window then
        // goes back to the upright screen and is turned as a whole, so the
        // furniture's own turn would be a second one. Its bounds were never
        // changed, so with the turn gone it fills the window again exactly as
        // the app laid it out, and it is not laid out again. Left turned inside
        // the turned window, it hangs half off it, and the change of safe area
        // that causes lays it out a second time -- which starts over whatever
        // the app starts from -layoutSubviews.
        //
        // The table asked and written in a pool of its own: a window the
        // guest raises is placed inside its own send. See safeAreaLessWindows.
        if Ios32Runtime.guestTurnsItself() {
            autoreleasepool {
                for v in w.subviews where turnedFurniture.contains(v) {
                    turnedFurniture.remove(v)
                    turnFurniture(v, to: 0, in: w)
                    NSLog("ios32: took the turn back from the %@ its window kept",
                          NSStringFromClass(type(of: v)))
                }
            }
        }
        for v in kept {
            autoreleasepool { turnedFurniture.add(v) }
            // The mask is what stretched it, so it goes: the size it is being
            // given back is the one the app chose, and nothing may take it
            // away again on the next layout pass.
            v.autoresizingMask = []
            v.bounds = CGRect(origin: .zero, size: was)
            // The quarter turn `resting` puts on a whole window, for the same
            // reason: this is the turn a person made by holding the phone
            // sideways. In the direction the picture was drawn for, which is
            // the launch image's: see furnitureTurn.
            let quarter = furnitureTurn
            v.transform = Landscape.quarters(quarter)
            v.center = CGPoint(x: w.bounds.midX, y: w.bounds.midY)
            Ios32Runtime.setTurnOfOurs(quarter, on: v)
            NSLog("ios32: turned the %@ its window kept, %@ inside %@",
                  NSStringFromClass(type(of: v)), NSCoder.string(for: was),
                  NSCoder.string(for: w.bounds.size))
        }
    }

    /// What a window kept stays where it was on the glass, whichever way the app
    /// is turned after that: the device turned a controller's view and left the
    /// rest (fw.asked.gl and .any in tools/devprobe, on an iPhone 5). So its turn
    /// here is that of the landscape the app is in now, and in the upright window
    /// it has none. Left with the first one, a game that turns its own world by
    /// the orientation its controller is asked about was upside down in the other
    /// landscape, and on its side once it was upright again.
    ///
    /// What the guest gave such a view since -- a place, a size, a transform -- it
    /// gave it in the upright window, and keeps: see ios32::aViewHasATurnOfOurs.
    ///
    /// One the guest took out of the window has the turn no more, and is given it again
    /// where it is put back as it was (see ios32::aViewLeavesItsWindow). But not one
    /// it turned itself meanwhile, to fill the upright window: that one is level.
    private static func keepFurnitureToTheGlass(_ w: UIWindow) {
        guard !Ios32Runtime.guestTurnsItself() else { return }
        let upright = w.bounds.height > w.bounds.width
        let quarter = upright ? 0 : furnitureTurn
        // A pool of its own, as above.
        autoreleasepool {
            for v in w.subviews where turnedFurniture.contains(v) {
                if v.layer.value(forKey: "ios32TurnUndone") as? Bool == true {
                    turnedFurniture.remove(v)
                    continue
                }
                guard Ios32Runtime.turnOfOurs(on: v) != quarter else { continue }
                if upright { turnedFurniture.remove(v) }
                turnFurniture(v, to: quarter, in: w)
                NSLog("ios32: the %@ its window kept is %@, for orientation %ld", NSStringFromClass(type(of: v)),
                      upright ? "upright again" : "turned half round", Ios32Runtime.guestInterfaceOrientation())
            }
        }
    }

    /// Runs a resize of a guest window with the views in it that carry a turn
    /// left exactly as they are.
    ///
    /// A resize runs every subview's autoresizing mask by the window's change
    /// of size, and for a view under a rotation that arithmetic is done on
    /// its frame -- the box around the turned view -- and divided back through
    /// the turn. A view of 480x320 turned a quarter fills an upright window
    /// with a frame of 320x480; a window going from 480x320 to 320x480 takes
    /// 160 points off that frame's width and adds them to its height, and the
    /// view comes out 640x160 inside: a library's landscape dashboard, turned
    /// by hand on the window of an upright game, was left that shape with its
    /// buttons laid out for 480x320 off the end of it. A view somebody turned
    /// was placed by whoever turned it -- the guest, the bridge (see
    /// undoEraTurns, which expects the bounds it gave) or turnWhatTheWindowKept
    /// -- and a mask written for the upright view says nothing about where it
    /// goes now. So those keep their bounds and their centre across the
    /// resize, and what follows the resize here moves the ones that are ours.
    ///
    /// The mask comes off for the resize rather than the shape being put back
    /// after it: put back, the view's own subviews have been autoresized
    /// twice, down and up again, and a mask does not undo itself -- a child
    /// squeezed to nothing on the way down stays there. Then the shape is put
    /// back as well where it moved all the same.
    ///
    /// Not the root controller's view, nor the view (`but`) of one that is
    /// being made the root. UIKit sizes that one to its window itself, and what
    /// it does with it is as it was. But for the one (`and`) that has the turn
    /// the bridge made: see turnedForTheUprightWindow. Being given a root is
    /// such a resize too: UIKit turns the window inside it. See HeldTurnedViews
    /// in run_loop_chrome.mm for the guest's own.
    ///
    /// A view with no turn is not looked at, and is resized by its mask as it
    /// always was.
    private static func holdingItsTurnedViews(_ w: UIWindow, but rooted: UIView? = nil, and turned: UIView? = nil,
                                              resize: () -> Void) {
        let root = w.rootViewController?.viewIfLoaded
        let held = (w.subviews.filter { !$0.transform.isIdentity && $0 !== root && $0 !== rooted }
            + (turned.map { [$0] } ?? []))
            .map { (view: $0, mask: $0.autoresizingMask, bounds: $0.bounds, centre: $0.center) }
        for h in held { h.view.autoresizingMask = [] }
        resize()
        for h in held {
            h.view.autoresizingMask = h.mask
            if h.view.bounds != h.bounds { h.view.bounds = h.bounds }
            if h.view.center != h.centre { h.view.center = h.centre }
        }
    }

    /// The view of the window's root controller where the bridge turned it in
    /// the upright window and it has the landscape size of `want`, whichever way
    /// up the window is about to be.
    ///
    /// undoEraTurns takes that turn off once the window lies the long side
    /// across, and knows the view by its size. UIKit keeps a root's view to its
    /// window by its frame, and under a quarter turn that is the bounds
    /// transposed: a game that names no orientation and gives its root to a
    /// window its main nib had shown came out of the resize 320x480 and turned
    /// inside a 480x320 window, was not known again, and lay on its side for
    /// good. And a window that is given the upright shape back -- of a game that
    /// sets the bar to a landscape itself, whose window is turned as a whole, or
    /// under a page (layUnderPages) -- has the view turned in it as the device's
    /// had.
    private static func turnedForTheUprightWindow(_ w: UIWindow, to want: CGSize) -> UIView? {
        guard let v = w.rootViewController?.viewIfLoaded,
              (v.layer.value(forKey: "ios32EraTurned") as? Bool) == true,
              nearly(v.bounds.size, CGSize(width: max(want.width, want.height), height: min(want.width, want.height)))
        else { return nil }
        return v
    }

    /// Gives a view its window kept the quarter turn `quarter`, or none, in place
    /// of the one it has, about the middle of the window that lay across -- or, for
    /// one that has none, of the upright one its place is in.
    private static func turnFurniture(_ v: UIView, to quarter: Int, in w: UIWindow) {
        let had = Ios32Runtime.turnOfOurs(on: v)
        let by = Landscape.quarters(quarter - had), now = w.bounds.size
        let long = max(now.width, now.height) / 2, short = min(now.width, now.height) / 2
        let off = CGPoint(x: v.center.x - (had != 0 ? long : short),
                          y: v.center.y - (had != 0 ? short : long)).applying(by)
        v.transform = v.transform.concatenating(by)
        v.center = CGPoint(x: now.width / 2 + off.x, y: now.height / 2 + off.y)
        Ios32Runtime.setTurnOfOurs(quarter, on: v)
    }

    /// The views that fill the shape a window is about to be turned to, with
    /// the frames they have, asked before the resize -- the same question as
    /// furnitureToTurn's, the other way round.
    ///
    /// A view the app made from the upright screen sits in a landscape window
    /// as that window's transpose. Turned back upright, the window is the shape
    /// that view always was, but resizing the window runs the view's
    /// autoresizing mask by the window's change of size: a flexible view of
    /// 768x1024 loses 256 points across and gains them down, and came out
    /// 512x1280 -- a GL view beside its controller then draws into a drawable
    /// with most of the picture off the window. Put back afterwards, it fills
    /// the window as it did on a device.
    ///
    /// Through untransformed views only, a few levels down, parents before
    /// their children.
    private static func alreadyTheNewShape(_ w: UIWindow, from was: CGSize,
                                           to want: CGSize) -> [(UIView, CGRect)] {
        guard w.transform.isIdentity, was.width > 0, was.height > 0,
              abs(was.width - want.height) < 0.5, abs(was.height - want.width) < 0.5,
              abs(want.width - want.height) > 0.5 else { return [] }
        var found: [(UIView, CGRect)] = []
        func walk(_ v: UIView, depth: Int) {
            guard v.transform.isIdentity else { return }
            let r = v.convert(v.bounds, to: w)
            if abs(r.minX) < 0.5, abs(r.minY) < 0.5, nearly(r.size, want) {
                found.append((v, v.frame))
            }
            if depth < 4 { for sub in v.subviews { walk(sub, depth: depth + 1) } }
        }
        for v in w.subviews { walk(v, depth: 0) }
        return found
    }

    /// The furniture the turn above was put on, so that it can be taken off
    /// again. Weak, because the views are the guest's.
    private static let turnedFurniture = NSHashTable<UIView>.weakObjects()

    /// Which of a window's subviews the turn above is for, asked while the
    /// window is still the size the guest laid them out against.
    private static func furnitureToTurn(_ w: UIWindow, from was: CGSize,
                                        to want: CGSize) -> [UIView] {
        // Never a window the launcher itself turns. That one is given the
        // person's quarter turn as a whole -- see `resting` -- so its
        // furniture has already had it and a second would put it back on its
        // side. It is also the case where a transpose says nothing: such a
        // window carries a rotation, `-[UIView setFrame:]` divides by it, and
        // a frame written back comes out with the sides swapped for reasons
        // that have nothing to do with what is in it. Measured on a guest
        // forced to the pre-landscape geometry with IOS32_TURN=1: its bounds
        // came back 480x320.0000000000001 against a wanted 320x480, and this
        // turned a background that was already the right way up.
        guard !Ios32Runtime.guestTurnsItself() else { return [] }
        // Transposes and nothing else, which is the rotation case. A window
        // that merely grew -- the one a guest never framed, resized to the
        // screen it was told about -- has nothing to turn.
        guard was.width > 0, was.height > 0,
              abs(was.width - want.height) < 0.5,
              abs(was.height - want.width) < 0.5 else { return [] }
        // And only of one being laid the long side across: what filled the
        // upright window is what lay on its side there. The other way round
        // nothing did. UIKit gives an upright window the landscape shape for a
        // moment as the host turns, and a view that follows it by its mask
        // fills that too: a social library's upright page, put up by a
        // landscape game that says portrait for it, was turned on its side as
        // the window got its size back.
        guard want.width > want.height else { return [] }
        // Nor of one that is only given back the landscape size UIKit took from it.
        // UIKit gives every window of the scene the other shape as the host turns,
        // and a page that lay level in a window laid across is upright in it by its
        // mask for that moment: a social library's, put up as the game began, was
        // turned on its side over a game that lay level.
        if let had = w.layer.value(forKey: "ios32SizeBeforeUIKits") as? NSValue, nearly(had.cgSizeValue, want) {
            return []
        }
        // The root controller's view, however deep UIKit has since put it.
        // Setting a root on a window that is already visible wraps that view
        // in a UITransitionView and a UIDropShadowView of UIKit's own, and the
        // wrapper is the window's subview from then on -- it fills the window
        // and answers every test below, so a settle after the adoption turned
        // the whole app on its side.
        //
        // As long as it is there: the view of a root the launcher gave the window may
        // have gone, and the next controller's is the one that is turned.
        let roots = w.rootViewController?.viewIfLoaded.flatMap { $0.isDescendant(of: w) ? $0 : nil }
        let root = roots ?? asTheyCame(w.subviews).first {
            ($0.next as? UIViewController)?.view === $0 && !wasInBeforeItsController($0)
        }
        return w.subviews.filter { v in
            guard v.transform.isIdentity else { return false }
            if let root, root.isDescendant(of: v) { return false }
            // Nor UIKit's container for a controller's view at all, whether
            // or not the view is in it at the moment. A full-screen
            // presentation takes the presenter's view out of the window
            // until it is dismissed, and a window turned while a film is up
            // finds the wrapper around the game's view empty: turned as
            // furniture, it has the view come back into it on its side when the
            // film goes down, 768x1024 in a 1024x768 window. UIKit lays its own
            // containers out to the window; nothing the guest drew is in one.
            //
            // By the class's name, which the SDK does not declare: the empty
            // wrapper holds nothing a published call could know it by -- not
            // the root's view, the test above, nor any controller's view.
            // Whether a presentation's controller answers for it as its
            // containerView was not measured; see isPresentationFurniture in
            // core/src/bridge/objc_bridge/run_loop_chrome.mm.
            if NSStringFromClass(type(of: v)) == "UITransitionView" { return false }
            return abs(v.bounds.width - was.width) < 0.5
                && abs(v.bounds.height - was.height) < 0.5
        }
    }

    /// The screen "Use the whole screen" tells a guest: the safe area, the whole of
    /// the display that is not the system's, in whole points and upright.
    ///
    /// The safe area and not the playfield, which it was. The playfield is
    /// the safe area less the launcher's strip, and a guest told it fitted it
    /// exactly with the way out in a strip of black beside it -- forty-four
    /// points of the display no app was given. Told the safe area, the guest
    /// has all of it, and the strip is given up as it is for a guest the
    /// display's own shape: the way out sits over the picture at the same
    /// place, half lit, taking no tap -- a game's own control in that corner
    /// is still the game's -- and pressed by a hold of two seconds, with
    /// VoiceOver's activation as well. See controlsOverlap, GuestHoldToLeave
    /// and GuestOverlayWindow.
    ///
    /// Upright whichever way the display is at the moment, because that is the
    /// form guestScreen takes: it turns the size over itself for the one shape
    /// of app that is told a landscape screen. Nil when there is no scene to
    /// ask, which is every moment before the first window is on it.
    static func safeAreaSize() -> CGSize? {
        guard let w = GuestChromeWindow.shared.window
                ?? UIApplication.shared.connectedScenes
                    .compactMap({ $0 as? UIWindowScene }).first?.windows.first,
              let safe = safeArea(w), safe.width > 0, safe.height > 0 else { return nil }
        let r = whole(safe)
        guard r.width > 0, r.height > 0 else { return nil }
        return CGSize(width: min(r.width, r.height),
                      height: max(r.width, r.height))
    }

    /// The part of the display that is not the system's.
    ///
    /// Asked of the one window that is the size of the scene, which is the
    /// launcher's own: it is the only window in the scene UIKit lays out
    /// against the display. A guest's is the size of the screen it was *told*
    /// it has, sits under a transform and is never laid out against anything,
    /// so it keeps the insets it was born with and would answer for a screen
    /// it is not on.
    private static func safeArea(_ w: UIWindow) -> CGRect? {
        guard let host = hostInsets(w) else { return nil }
        let e = host.insets, screen = host.screen
        return CGRect(x: e.left, y: e.top,
                      width: max(screen.width - e.left - e.right, 0),
                      height: max(screen.height - e.top - e.bottom, 0))
    }

    /// The safe area's insets, and the size of the scene they are inside.
    ///
    /// Never a guest's window, though one can be the scene's size too -- an
    /// iPad app told 768x1024 on an iPad of 768x1024 -- and the scene's
    /// windows are listed in the order they entered it, not by level. The
    /// launcher's is first today; a list that put a guest's before it would
    /// have the safe area answered by insets the window was born with.
    /// Compared by identity, which sends a guest's window nothing.
    private static func hostInsets(_ w: UIWindow) -> (insets: UIEdgeInsets, screen: CGSize)? {
        guard let scene = w.windowScene ?? GuestChromeWindow.shared.window?.windowScene
        else { return nil }
        if let tick, tick.scene == ObjectIdentifier(scene) { return tick.host }
        return hostInsets(in: scene)
    }

    private static func hostInsets(in scene: UIWindowScene)
        -> (insets: UIEdgeInsets, screen: CGSize)? {
        let guests = Ios32Runtime.guestWindows()
        let screen = scene.windowSize
        guard let host = scene.windows.first(where: { candidate in
            !candidate.isHidden && candidate.bounds.size == screen
                && !guests.contains(where: { $0 === candidate })
        }) else { return nil }
        return (host.safeAreaInsets, screen)
    }

    /// The insets alone, for the follower's watch on them. See
    /// GuestControls.watchTheSafeArea.
    static func hostSafeAreaInsets(_ w: UIWindow) -> UIEdgeInsets? {
        hostInsets(w)?.insets
    }

    // MARK: - The status bar over a guest the display's shape

    /// What the host's status bar and the room of a guest the display's shape
    /// are decided from: the screen the guest is told, whether its window is
    /// turned, and whether it shows its own status bar now. See HostStatusBar.
    struct GuestShape {
        var screen: CGSize
        var turned: Bool
        var showsItsBar: Bool
        /// And what its own bar looked like, for the host's laid over it: see
        /// HostStatusBar.look. Whether it was built against iOS 7 or later,
        /// whether it runs as an iPad, and its UIStatusBarStyle number.
        var behindBars = false
        var pad = false
        var style = 0
    }

    /// The same, as far as it can be known before the guest runs, for the
    /// session being started. Set by LauncherModel.launch, from the screen the
    /// app will be told (LaunchIndicatorWindow.screenItIsTold), the way round
    /// it is held and its Info.plist's UIStatusBarHidden -- so that the bar
    /// is already what it will be while the push plays, and the launch image
    /// and the first window are placed where the app then stays.
    static var shapeBeforeTheBoot: GuestShape?

    /// The runtime's answer while a guest runs -- the screen it set, the turn
    /// it decided and the guest's last word about its bar -- and until then
    /// the one LauncherModel worked out before the boot.
    static func guestShape() -> GuestShape? {
        if let tick { return tick.shape }
        if Ios32Runtime.isRunning() {
            let told = Ios32Runtime.guestScreenSize()
            if told.width > 0, told.height > 0 {
                return GuestShape(screen: told, turned: Ios32Runtime.guestTurnsItself(),
                                  showsItsBar: Ios32Runtime.guestShowsTheStatusBarNow(),
                                  behindBars: Ios32Runtime.guestDrawsBehindItsBars(),
                                  pad: Ios32Runtime.guestIsPad(),
                                  style: Ios32Runtime.guestStatusBarStyleNow())
            }
        }
        return shapeBeforeTheBoot
    }

    /// What one tick of the follower measured once, for every question it
    /// asks after its settle: the guest's shape and the launcher window's
    /// safe area in the overlay's scene. Each of those reaches the runtime or
    /// walks the scene's windows, and a tick asks them a dozen times over --
    /// the decision, the room, the strip, the overlap. Nil outside one; a
    /// settle measures afresh, since a settle can change the guest's screen.
    private static var tick: (shape: GuestShape?, scene: ObjectIdentifier,
                              host: (insets: UIEdgeInsets, screen: CGSize)?)?

    /// Runs `body` with the guest's shape and the safe area measured once,
    /// for `w`'s scene. Inside another, it is that one's measure.
    static func measuringOnce(_ w: UIWindow, _ body: () -> Void) {
        guard tick == nil, let scene = w.windowScene ?? GuestChromeWindow.shared.window?.windowScene
        else { body(); return }
        tick = (guestShape(), ObjectIdentifier(scene), hostInsets(in: scene))
        defer { tick = nil }
        body()
    }

    /// `IOS32_HOST_STATUS_BAR=shown` keeps the host's bar over every guest
    /// and places every guest below it, as it was. See docs/debugging.md.
    static let hostBarKept =
        ProcessInfo.processInfo.environment["IOS32_HOST_STATUS_BAR"] == "shown"

    /// The host's status bar's height when it was last seen shown.
    private static var bandSeen: CGFloat = 0

    /// Notes the status bar's height while it is there to be measured: from
    /// GuestChromeWindow.show, before the overlay's controller may hide it.
    static func noteTheBar(_ scene: UIWindowScene) {
        _ = statusBarBand(scene)
    }

    /// The height of the band the host's status bar has when it is shown,
    /// whether it is shown now or not. Hidden, its frame is nothing, and the
    /// safe area gives the band up a moment after the bar fades: in between,
    /// the bar's own height would be no band at all while the inset is still
    /// there. HostStatusBar.room never reaches past the display's top edge, so
    /// a band larger than the inset left gives nothing more.
    static func statusBarBand(_ w: UIWindow) -> CGFloat {
        guard let scene = w.windowScene else { return 0 }
        return statusBarBand(scene)
    }

    private static func statusBarBand(_ scene: UIWindowScene) -> CGFloat {
        // A bar across the top only. Beside iOS 27.1's vertical bar the status
        // bar stands on its side in the bar's column (UIViewController.h,
        // preferredVerticalBarBehavior), and its frame's height is then the
        // display's and no band at the top at all. See WayOutInTheBar.
        let frame = scene.statusBarManager?.statusBarFrame ?? .zero
        let now = frame.width >= frame.height ? frame.height : 0
        if now > 0 { bandSeen = now }
        return max(now, bandSeen)
    }

    /// Why the host's bar is shown over the guest now, nil where it is
    /// hidden; with the guest's screen as it lies on the display and the
    /// display, for the line that says so. The scene's whole size, never the
    /// safe area -- see HostStatusBar.
    static func whyTheHostsBarIsShown(_ w: UIWindow)
        -> (why: String?, guest: CGSize, display: CGSize, follows: Bool) {
        let display = screenSize(w)
        guard let shape = guestShape() else { return ("no guest", .zero, display, false) }
        let why = HostStatusBar.whyShown(guest: shape.screen, turned: shape.turned, display: display,
                                         guestShowsItsBar: shape.showsItsBar,
                                         automaticFit: fit == .automatic, kept: hostBarKept)
        let follows = HostStatusBar.follows(guest: shape.screen, turned: shape.turned, display: display,
                                            automaticFit: fit == .automatic, kept: hostBarKept)
        return (why, HostStatusBar.extent(shape.screen, turned: shape.turned), display, follows)
    }

    /// How far down the display the era's band under the host's bar reaches
    /// over the guest's picture: see HostStatusBar.eraBandHeight. The picture
    /// is placed by the same arithmetic as the guest's window, from the
    /// screen it is told.
    static func eraBandHeight(_ w: UIWindow) -> CGFloat {
        guard let shape = guestShape() else { return statusBarBand(w) }
        let f = fitted(w, have: shape.screen, turning: shape.turned)
        let extent = HostStatusBar.extent(shape.screen, turned: shape.turned)
        return HostStatusBar.eraBandHeight(pictureTop: f.centre.y - extent.height * f.scale / 2,
                                           scale: f.scale, hostBar: statusBarBand(w))
    }

    /// Where a guest the display's shape is placed, and whether the host's
    /// bar is hidden over it; nil where there is no scene or no guest to ask
    /// about. Its rectangle is nil for every guest that is placed by the rule
    /// it always was. See HostStatusBar.room.
    static func devicesRoom(_ w: UIWindow) -> HostStatusBar.Room? {
        guard let shape = guestShape(),
              let scene = w.windowScene ?? GuestChromeWindow.shared.window?.windowScene,
              let host = hostInsets(w) else { return nil }
        let e = host.insets
        return HostStatusBar.room(
            insets: HostStatusBar.Insets(top: e.top, left: e.left, bottom: e.bottom, right: e.right),
            band: statusBarBand(scene), guest: shape.screen, turned: shape.turned, display: host.screen,
            guestShowsItsBar: shape.showsItsBar, automaticFit: fit == .automatic, kept: hostBarKept)
    }

    /// Has the launcher's own controllers say again what they want of the
    /// status bar, once the overlay that hid it is gone. See
    /// GuestChromeWindow.hide.
    static func giveTheListItsBarBack() {
        for w in launcherRoots() { w.rootViewController?.setNeedsStatusBarAppearanceUpdate() }
    }

    /// The part of the display the launcher has, asked through a scene that
    /// has one: the screen on a phone, the narrower window Split View gives on
    /// a tablet. See UIWindowScene.windowSize.
    ///
    /// The launcher's own window when the guest's has no scene, which is the
    /// same fallback `safeArea` above makes and for the same reason -- and
    /// leaving it out is what stopped a turned guest ever being centred on the
    /// glass. UIScreen.main under a scene session answers the *upright* screen
    /// whichever way the interface is: a landscape guest was measured against a
    /// 402x874 display while its room was 690x382, so the middle of the glass
    /// came out at (201, 437), neither axis could hold the picture there, and
    /// both fell back to the middle of the room. Thirty points left, in the one
    /// case the rule exists for.
    private static func screenSize(_ w: UIWindow) -> CGSize {
        let scene = w.windowScene ?? GuestChromeWindow.shared.window?.windowScene
        return scene?.windowSize ?? UIScreen.main.bounds.size
    }

    private static func sliding() -> [UIWindow] {
        var all = Ios32Runtime.guestWindows()
        if let bar = GuestChromeWindow.shared.window { all.append(bar) }
        return all
    }

    // MARK: - The launcher's root, under the guest

    /// The launcher's own windows: the ones the list is drawn in.
    ///
    /// Found rather than kept, because nothing here made them -- SwiftUI's
    /// WindowGroup did -- and told by what is in them: a hosting controller,
    /// in a window that is neither the guest's nor one of the three this
    /// project puts over a guest (see ios32/host_windows.h). A guest's window
    /// never holds a hosting controller, and the overlay's does but is the
    /// overlay's own class at a level above every one of these.
    private static func launcherRoots() -> [UIWindow] {
        let guests = Ios32Runtime.guestWindows()
        var roots: [UIWindow] = []
        for case let scene as UIWindowScene in UIApplication.shared.connectedScenes {
            for w in scene.windows
            where !(w is GuestOverlayWindow)
                && w.windowLevel.rawValue < Ios32LaunchingWindowLevel().rawValue
                && !guests.contains(w) {
                var hosting = false
                var c: AnyClass? = w.rootViewController.map { type(of: $0) }
                while let k = c, !hosting {
                    hosting = NSStringFromClass(k).contains("UIHostingController")
                    c = class_getSuperclass(k)
                }
                if hosting { roots.append(w) }
            }
        }
        return roots
    }

    /// The launcher's own window that is on the screen: the one whose toolbar
    /// the way out's item is in (WayOutBarItem).
    static func launcherRoot() -> UIWindow? {
        launcherRoots().first(where: { !$0.isHidden })
    }

    /// The bar of the launcher's the way out is an item of, and its column
    /// or band, in the launcher's window's coordinates, which are the scene's
    /// and the window over the guest's; nil where there is none: before iOS
    /// 27.1, under IOS32_WAY_OUT_IN_THE_BAR=0, and wherever WayOutInTheBar.bar
    /// finds neither a vertical bar's column nor a navigation bar in the
    /// window's top inset. What it is asked is what the system says of the
    /// launcher's window -- the trait, "the system's preferred edge
    /// regardless of whether a vertical bar is currently visible"
    /// (UIVerticalBarEdge.h), so the item's being in the bar does not change
    /// it, and the safe area's insets -- and where the system put the top of
    /// its navigation bar (navigationBarTop). See WayOutInTheBar.
    static func launcherBar() -> (bar: WayOutInTheBar.Bar, rect: CGRect)? {
        guard GuestChromeWindow.barWanted, #available(iOS 27.1, *), let root = launcherRoot() else { return nil }
        let safe = root.safeAreaInsets
        return WayOutInTheBar.bar(
            scene: root.bounds.size, top: safe.top, left: safe.left, right: safe.right,
            edge: WayOutInTheBar.edge(root.traitCollection.verticalBarEdge.rawValue),
            rightToLeft: root.effectiveUserInterfaceLayoutDirection == .rightToLeft,
            barTop: navigationBarTop(in: root))
    }

    /// Where the launcher's navigation bar starts, in `root`'s coordinates:
    /// the top of the bar of the stack on the screen, where the system put
    /// it -- under the status bar, at the top of the window's safe area, on a
    /// phone and a tablet; beside the status bar, above the safe area, on the
    /// Duo open and upright (24, against a safe area from 82). Nil where there
    /// is no stack on the screen, or its bar is hidden -- a bar that is not
    /// there takes nothing, and the way out is not put in it.
    ///
    /// The top and nothing else of the bar: not its height, which a large
    /// title makes 110.67 on the open Duo, reaching 52.67 into the safe area
    /// below the row of items, and not the safe area of what is under it,
    /// which starts below the large title wherever the bar is -- the
    /// launcher's titles are large, and that is what kept the first form of
    /// this, which asked the safe area under the bar, from ever finding the
    /// band. Nothing of the bar's items is asked either.
    static func navigationBarTop(in root: UIWindow) -> CGFloat? {
        guard let stack = stackOnTheScreen(root.rootViewController, in: root),
              !stack.isNavigationBarHidden, !stack.navigationBar.isHidden, stack.navigationBar.window === root
        else { return nil }
        let bar = stack.navigationBar
        return bar.convert(CGPoint(x: bar.bounds.minX, y: bar.bounds.minY), to: root).y
    }

    /// The navigation controller of the launcher's that is on the screen in
    /// `root`: of a tab bar controller, the selected tab's; otherwise the
    /// first among the children whose view is in the window. Each tab's
    /// NavigationStack is one.
    private static func stackOnTheScreen(_ c: UIViewController?, in root: UIWindow) -> UINavigationController? {
        guard let c, let view = c.viewIfLoaded, view.window === root, !view.isHidden else { return nil }
        if let stack = c as? UINavigationController { return stack }
        if let tabs = c as? UITabBarController, let shown = tabs.selectedViewController {
            return stackOnTheScreen(shown, in: root)
        }
        for child in c.children {
            if let stack = stackOnTheScreen(child, in: root) { return stack }
        }
        return nil
    }

    /// `IOS32_ROOT_UNDER_GUEST=0` leaves the root at UIWindowLevelNormal for
    /// the whole of a session, as it was. See docs/debugging.md.
    private static let rootGoesUnderGuest =
        ProcessInfo.processInfo.environment["IOS32_ROOT_UNDER_GUEST"] != "0"

    /// Moves the launcher's root below every level a guest's window has, for
    /// the length of a session.
    ///
    /// The root paints the black behind a running guest, opaque and edge to
    /// edge, and at UIWindowLevelNormal it painted it over every window the
    /// guest put below that level. A guest may: a library of the iPhone OS 3
    /// years shows its dashboard in a window at UIWindowLevelNormal - 1 and
    /// slides the app's own window off the glass to uncover it, and on a
    /// device there was nothing under an app's windows to cover it instead.
    ///
    /// From the push, which is before the guest exists and so before it has a
    /// window at any level. Nothing else of the launcher's moves: the order of
    /// every window that was over the root is the order it had, and the only
    /// windows that change sides are the guest's own below UIWindowLevelNormal.
    static func lowerLauncherRoot() {
        guard rootGoesUnderGuest else { return }
        let level = Ios32LauncherRootWindowLevel()
        for w in launcherRoots() where w.windowLevel.rawValue > level.rawValue {
            w.windowLevel = level
        }
    }

    /// Puts the launcher's root back at UIWindowLevelNormal, where it is
    /// whenever no guest runs. See LauncherModel.stop, which is the one place
    /// a session ends.
    static func restoreLauncherRoot() {
        for w in launcherRoots() where w.windowLevel != .normal {
            w.windowLevel = .normal
        }
    }

    /// Keeps the root below a guest window that has just been shown, and says
    /// so when it cannot.
    ///
    /// A guest is free to name any level, one below the root's own included.
    /// The root is moved to one below that, which is always possible short of
    /// a level that has no number below it -- see
    /// Ios32LauncherRootWindowLevel -- and the guest's own level is left as it
    /// is, because the order of a guest's windows among themselves is the
    /// guest's.
    ///
    /// The line it writes is for the case nothing here could mend: a guest
    /// window that is on the screen and under the launcher's black. With the
    /// root at UIWindowLevelNormal that is a window below it; with the root
    /// lowered it is one at the same level too, since nothing then says which
    /// of the two is in front. Once for each level a window is shown at.
    static func keepLauncherRootUnderGuest() {
        let roots = launcherRoots()
        guard !roots.isEmpty else { return }
        for w in Ios32Runtime.guestWindows() where !w.isHidden {
            let level = w.windowLevel.rawValue
            for root in roots {
                let lowered = root.windowLevel != .normal
                let under = lowered ? level - 1 : root.windowLevel.rawValue
                if lowered, level <= root.windowLevel.rawValue, under < level {
                    root.windowLevel = UIWindow.Level(rawValue: under)
                    NSLog("ios32: the launcher's root goes to level %g, under a guest "
                          + "window at level %g", Double(under), Double(level))
                }
                let at = root.windowLevel.rawValue
                let covered = lowered ? !(level > at) : level < at
                guard covered,
                      (w.layer.value(forKey: "ios32UnderRootSaid") as? Double) != Double(level)
                else { continue }
                w.layer.setValue(Double(level), forKey: "ios32UnderRootSaid")
                NSLog("ios32: a guest window at level %g is shown at or under the "
                      + "launcher's root at level %g and is covered by it; no crawl "
                      + "should ever say this", Double(level), Double(at))
            }
        }
    }

    /// Where these windows are when the guest is not on the screen, which is
    /// the state both ends of a transition start or finish in.
    ///
    /// One function for both shapes because the two ends must agree about it
    /// exactly: the push sets this and animates away from it, the pop animates
    /// into it, and a push and a pop that disagreed would put an app on the
    /// screen from one place and take it off towards another.
    private static func away(_ windows: [UIWindow], _ icon: CGRect?) {
        for w in windows {
            guard let icon, icon.width > 0 else {
                let width = screenSize(w).width
                w.transform = resting(w).concatenating(
                    CGAffineTransform(translationX: width, y: 0))
                continue
            }
            w.transform = shrunk(w, into: icon)
            // Faded as well as shrunk, and that is not decoration. What is
            // being scaled down is a whole screen of app, and a screen of app
            // at a fifth of its size is a legible little picture rather than
            // something on its way to being an icon -- the eye follows it and
            // then watches it vanish. Under a fade it is gone by the time it
            // is small enough to read, which is the part of a home screen's
            // animation the icon underneath is doing the rest of.
            w.alpha = 0
        }
    }

    /// The window as it looks when the app is the size of its own icon.
    ///
    /// The scale matches the icon's *width* and not its height. Nothing can
    /// match both -- an icon is square and no screen of this era or of this one
    /// is -- and a home screen answers that by covering the icon and clipping
    /// to its corners, which there is nothing here to do: these are windows,
    /// and a window is not a view that can be masked by another one. So the
    /// axis a grid is read along is the one that is made to agree, and the
    /// picture is a little taller than the icon for the moment it is visible at
    /// that size. Matching the height instead makes it narrower than the icon,
    /// which reads as coming out of the gap beside it rather than out of it.
    ///
    /// A window's transform is applied about its own centre, which is not where
    /// the icon is, so the scale alone would shrink every window towards the
    /// middle of the glass. What is wanted is the *screen* scaled about the
    /// icon's centre: a point p ends up at icon.centre + k(p - icon.centre), and
    /// for a window sitting at centre c that is the resting transform scaled by
    /// k and then moved by the difference between where c goes and where c is.
    private static func shrunk(_ w: UIWindow, into icon: CGRect) -> CGAffineTransform {
        let screen = screenSize(w)
        guard screen.width > 0 else { return resting(w) }
        let k = icon.width / screen.width
        let c = w.center
        return resting(w)
            .concatenating(CGAffineTransform(scaleX: k, y: k))
            .concatenating(CGAffineTransform(
                translationX: icon.midX + k * (c.x - icon.midX) - c.x,
                y: icon.midY + k * (c.y - icon.midY) - c.y))
    }
}

/// What the launcher shows over a running guest.
///
/// Two things and nothing else: the way out at the far end of the strip that
/// is kept out of the guest's room, the system information at the near one. The way
/// out is over the picture only where the picture has no room for the strip --
/// a guest the display's own shape, or one told the safe area by "Use the whole screen"
/// (GuestTransition.controlsOverlap) -- and is held there, below; everywhere
/// else the picture is not given the strip -- see GuestTransition.playfield.
/// The readout, turned, is: the strip is the
/// way out's own width and its three lines are wider, so it overhangs. See
/// GuestTransition.bandDown for the trade that is.
///
/// The way out is a cross rather than a chevron now, and it asks before it
/// acts. There is nothing to go back to in the middle of a game: leaving is
/// stopping the app, and the tap that does it sits a couple of centimetres
/// from the top corner of a picture people are playing in. So the control
/// says what it does and the sentence after it is where the decision is made.
///
/// The other thing a person may want of a running app -- starting it again --
/// is the alert's second answer. That is a second session and not a reload,
/// which goes straight to the launch card without the list -- see
/// LauncherModel.restart -- and it is worth an answer because the way to it
/// otherwise is quit, wait for the list, find the app, tap it. It used to be a
/// long press's menu hanging under the button; one question with Stop and Restart
/// in it is the same two choices without a gesture nobody can see, and the
/// press itself is now a hold wherever the control is over the picture.
///
/// Lit all the time in its strip, where it used to dim after three seconds. It
/// dimmed because it lived in whatever band the picture happened to leave and
/// could end up over the app's own artwork, and a control that fades out over
/// its own black strip is only harder to find.
///
/// Over the picture it is drawn at half strength on a dark disc, which is the
/// readout's treatment and for the readout's reason: it is over somebody's
/// game. A tap there is the game's, and the launcher's press is a hold of two
/// seconds with a ring that fills round the control -- see GuestHoldToLeave --
/// at the end of which it lights up and the same question is asked. So it is
/// over a screen of the host's that reaches it, the camera above all, whose
/// switch is in that corner (WayOutOverHostScreens).
///
/// No title. There is nowhere for one that is not the picture's own room, and
/// the picture says which app it is.
private struct GuestChromeOverlay: View {
    /// The running app's name, for the question the way out asks.
    let title: String
    let onStop: () -> Void
    let onRestart: () -> Void
    let onConvertAgain: () -> Void
    @ObservedObject var rate: SystemInfoReadout
    @ObservedObject var controls: GuestControls

    static let side: CGFloat = 40
    static let inset: CGFloat = 12
    /// The readout, at a size rather than at whatever the text comes out as,
    /// and each of its three fields at a width of its own inside it. A pill
    /// that changed width between `FPS: 9` and `FPS: 60` would twitch on the
    /// glass twice a second, and turned its left end is over the guest's
    /// picture, where the twitch would be against artwork; and a line whose
    /// second and third fields moved along whenever the first gained a digit
    /// would be three numbers nobody could keep an eye on.
    ///
    /// So a field is as wide as the longest thing it says in monospaced
    /// digits at twelve points -- `FPS: 120`, `CPU: 600%`, `GPU: 100%`, which
    /// measure 52, 66 and 67. Upright, a field's name is at its leading edge
    /// and its number at its trailing one, so a number with fewer digits
    /// leaves its blank between the two and the line ends where the pill
    /// does; turned, each line is written from the leading edge, as a list
    /// is. A phone has six cores and 600 is the most its processor can say;
    /// where there are more, a fourth digit is scaled to fit and nothing
    /// moves.
    static let readoutFields: [CGFloat] = [54, 68, 68]
    static let readoutGap: CGFloat = 6
    /// The least room between a field's name and its number, upright: the
    /// width of the space that is between them turned.
    static let readoutNameGap: CGFloat = 3.5
    static let readoutPad = CGSize(width: 8, height: 4)
    /// A row of the three lines. The one line is a pill of the height it has
    /// always been.
    static let readoutRow: CGFloat = 16
    static let readoutLineHeight: CGFloat = 22
    /// One line of the fields upright, a line a field turned -- 218 by 22 and
    /// 84 by 56 with the GPU's, 144 by 22 and 84 by 40 without it, the first
    /// `fields` of readoutFields being the ones there are.
    static func readout(_ layout: SystemInfoLayout, fields: Int) -> CGSize {
        let widths = readoutFields.prefix(fields)
        switch layout {
        case .line:
            return CGSize(width: 2 * readoutPad.width + widths.reduce(0, +)
                              + readoutGap * CGFloat(widths.count - 1),
                          height: readoutLineHeight)
        case .stack:
            return CGSize(width: 2 * readoutPad.width + (widths.max() ?? 0),
                          height: 2 * readoutPad.height
                              + readoutRow * CGFloat(widths.count))
        }
    }
    var body: some View {
        ZStack(alignment: .topLeading) {
            // Nothing interactive under the controls: the window decides what
            // it takes and everything else goes to the guest. See
            // GuestOverlayWindow.
            Color.clear.allowsHitTesting(false).ignoresSafeArea()
                .convertAgainQuestion(title, isPresented: $controls.askingToConvert, convert: onConvertAgain)
            if !Ios32Runtime.isStandalone() {
                Button {
                    // Reached by a tap only while the control is beside the
                    // picture, in its strip or in the black the picture leaves:
                    // over the picture, or over a screen of the host's, the
                    // window does not claim it, and the press is
                    // GuestHoldToLeave's. VoiceOver's activation still arrives
                    // here either way, which is the one press a hold has no way
                    // to be.
                    controls.asking = true
                } label: {
                    // Beside the picture, white on a disc lifted a little off the
                    // black behind it: there is no artwork for the control to
                    // compete with and no appearance to follow. Over the picture, the
                    // readout's dark disc, because white on a light wash is
                    // unreadable over a bright frame -- and at half strength until
                    // it is held, so a game's corner is not hidden behind it.
                    Image(systemName: "xmark")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: Self.side, height: Self.side)
                        .background(Circle().fill(controls.overlapping
                                                  ? Color.black.opacity(0.45)
                                                  : Color.white.opacity(0.14)))
                        .overlay(Circle().strokeBorder(.white.opacity(controls.overlapping ? 0.25 : 0.3),
                                                       lineWidth: 0.5))
                }
                .buttonStyle(.plain)
                // Opacity, so what plays the change is the render server and not a
                // main thread that is inside the guest.
                //
                // And none at all while the way out is an item of a bar of the
                // launcher's -- a vertical bar's column or the band across the
                // top -- which is then the one way out: not drawn, not read out by
                // VoiceOver, not claimed by the window and not held (see
                // GuestChromeWindow.show, GuestHoldToLeave and WayOutInTheBar).
                .opacity(controls.inTheBar != nil ? 0 : controls.overlapping && !controls.holding ? 0.5 : 1)
                .animation(.easeOut(duration: 0.15), value: controls.holding)
                .allowsHitTesting(controls.inTheBar == nil)
                .accessibilityHidden(controls.inTheBar != nil)
                .accessibilityLabel(Text("Stop %@".localised(title)))
                // Positioned at the rectangle the window claims, in the window's
                // own coordinates, rather than padded in from the safe area and
                // hoping the two agree. They did not: SwiftUI measures padding
                // from the safe area, and for a guest that turns itself the whole
                // scene is rotated, so the window's axes are not the display's.
                .position(x: controls.close.midX, y: controls.close.midY)
                .ignoresSafeArea()
            }
            if rate.shown, let sample = rate.sample, !controls.readout.isEmpty {
                systemInfo(SystemInfoText.rows(sample, controls.readoutLayout),
                           controls.readoutLayout)
                    .frame(width: controls.readout.width, height: controls.readout.height)
                    // Dark fill and a light edge, where the way out's disc is
                    // a light fill on the launcher's black. The two are not
                    // inconsistent: turned, this hangs over the guest's own
                    // artwork -- see GuestTransition.bandDown -- and white
                    // text on a light wash is unreadable over a bright frame.
                    // The edge is what keeps it a pill upright, where the
                    // black behind it is the launcher's own.
                    //
                    // A corner of half the one line's height, which upright
                    // is the capsule this always was and turned is the same
                    // corner on a box of three lines.
                    .background(Self.readoutShape.fill(Color.black.opacity(0.45)))
                    .overlay(Self.readoutShape.strokeBorder(.white.opacity(0.25),
                                                            lineWidth: 0.5))
                    .position(x: controls.readout.midX, y: controls.readout.midY)
                    .ignoresSafeArea()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        // In this window rather than in the launcher's, which is behind the
        // guest and cannot be seen. While it is up the window takes every
        // touch, because the alert is presented into this same hierarchy --
        // see GuestOverlayWindow and GuestChromeWindow.show.
        // One question with both answers. Stopping is what the control is
        // for and it is the red one; starting the app again is the other
        // thing a person may want of it, and it used to hang off a long
        // press nobody could see. Restart is the default button, the one drawn
        // with the most weight and the one Return presses, the destructive
        // answer being the one not to make easy; Cancel is last.
        .alert("Stop %@?".localised(title),
               isPresented: Binding(get: { controls.asking },
                                    set: { if !$0 { controls.asking = false } })) {
            Button("Stop".localised, role: .destructive) { onStop() }
            Button("Restart".localised) { onRestart() }
                .keyboardShortcut(.defaultAction)
            Button("Cancel".localised, role: .cancel) { }
        } message: {
            Text(("Choose “Stop” to go back to the list of apps. "
                  + "Choose “Restart” to stop the app and start it again.").localised)
        }
    }

    private static let readoutShape = RoundedRectangle(
        cornerRadius: GuestChromeOverlay.readoutLineHeight / 2, style: .continuous)

    /// The readout's words: SystemInfoText's rows, a row to a line and each
    /// field in the width that is its own.
    ///
    /// At a size in points rather than a text style. The box these are in is
    /// a size and the widths in it were measured at this one; a style that
    /// grew with the person's reading size would be a bigger word in the
    /// same box. What a number too long for its field gets is the scale
    /// factor, as the frame counter's had.
    private func systemInfo(_ rows: [[SystemInfoField]], _ layout: SystemInfoLayout) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(rows.indices, id: \.self) { row in
                HStack(spacing: Self.readoutGap) {
                    ForEach(rows[row].indices, id: \.self) { field in
                        systemInfoField(rows[row][field], layout)
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)
                            .frame(width: Self.fieldWidth(layout, field: field),
                                   height: Self.rowHeight(layout), alignment: .leading)
                    }
                }
            }
        }
        .font(.system(size: 12).monospacedDigit())
        .foregroundStyle(.white)
    }

    /// One field: upright, its name against the field's leading end and its
    /// number against the trailing one; turned, the two as one line of text.
    /// See readoutFields.
    @ViewBuilder
    private func systemInfoField(_ field: SystemInfoField, _ layout: SystemInfoLayout) -> some View {
        switch layout {
        case .line:
            HStack(spacing: 0) {
                Text(verbatim: field.label)
                Spacer(minLength: Self.readoutNameGap)
                Text(verbatim: field.value)
            }
        case .stack:
            Text(verbatim: field.text)
        }
    }

    /// In a line the fields are side by side, each its own width; in a stack
    /// each row is one field and all three are as wide as the widest.
    private static func fieldWidth(_ layout: SystemInfoLayout, field: Int) -> CGFloat {
        switch layout {
        case .line: return readoutFields[field]
        case .stack: return readoutFields.max() ?? 0
        }
    }

    private static func rowHeight(_ layout: SystemInfoLayout) -> CGFloat {
        switch layout {
        case .line: return readoutLineHeight
        case .stack: return readoutRow
        }
    }
}


/// The spinner the launcher shows while a guest is starting.
///
/// In a window of its own for one of the reasons the bar above is, and for one
/// of its own. The shared reason is that SwiftUI is not where this can live:
/// put in an .overlay beside the black backdrop, a UIViewRepresentable holding
/// this stopped the backdrop being drawn at all -- the guest came up with the
/// tab bar and the list's title still showing through the letterbox, which is
/// the exact fault the backdrop is there to prevent.
///
/// Its own reason is timing, and it is what decides the shape of the whole
/// thing. Ios32Runtime.launch opens the image, binds the app's symbols and
/// runs its initialisers on the main thread, and returns only once the guest's
/// delegate has been told it launched: between that call and the guest's first
/// frame there is not one pass of ours. So this has to be on screen, and its
/// animation already handed over, before it -- which is why the model raises it
/// directly rather than leaving it to a view to notice. It is the same fact
/// that puts the whole transition ahead of the call rather than after it; see
/// LauncherModel.launch.
///
/// A spinner rather than a bar for the same fact. The boot does report its
/// stages, and a bar driven by them would sit at whatever the last pass left
/// it at however many arrived, because drawing the next fraction needs the
/// thread that is inside the guest. A spinner's rotation is a CoreAnimation
/// animation and the render server plays those: it is the one indicator still
/// moving while nothing else can be.
@MainActor
enum LaunchIndicatorWindow {
    /// How the card arrives and leaves.
    ///
    /// It used to wait 0.15 s before fading in, so that a launch quick enough
    /// to beat it was never seen at all. That reads as a fault rather than as
    /// restraint: a light app relaunches in well under that, so closing it and
    /// opening it again showed *nothing* -- no bar, no caption, no
    /// acknowledgement that the tap had landed -- while a heavier app showed
    /// the whole sequence. One of the two had to be wrong and it was the
    /// silence.
    ///
    /// So it comes up immediately and leaves gently instead. A launch that
    /// takes 80 ms now fades the card in and straight back out, which reads as
    /// a brief acknowledgement rather than a flash, and the caption it gets to
    /// show is the last one -- "Starting the app" -- which is the true
    /// answer for a boot that had no time to be anything else.
    static let fadeIn: CFTimeInterval = 0.12
    static let fadeOut: CFTimeInterval = 0.16

    private static var window: UIWindow?
    /// The app's launch image on the card's window, which is placed in the
    /// scene's coordinates and moved with the window. See keep(in:).
    private static weak var art: UIView?
    private static weak var bar: UIProgressView?
    private static weak var stageLabel: UILabel?
    private static weak var titleLabel: UILabel?
    /// The app's name, kept for the second phase's title.
    private static var appTitle = ""

    /// What the card says is happening, over a bar of its own.
    ///
    /// An app that has never been converted is converted on its way to
    /// starting, and the card says so in two goes: "Converting …" with
    /// the conversion's stages under a bar that runs from empty to full, then
    /// "Starting …" with the boot's under a bar that starts again from
    /// empty. It was one bar the two shared, seven tenths and three, under
    /// the one title that said the app was starting -- which is not what it
    /// was doing for most of that bar, and there was nothing to tell a person
    /// the long part was a conversion that happens once rather than a start
    /// that would be that slow every time.
    enum Phase {
        case converting, starting

        func title(_ app: String) -> String {
            switch self {
            case .converting: return "Converting %@".localised(app)
            case .starting: return "Starting %@".localised(app)
            }
        }

        /// What the caption says before the first stage is reported: each
        /// phase's own first stage. See BuildStage and guest_runtime.mm.
        var opening: String {
            switch self {
            case .converting: return BuildStage.parsing.label
            case .starting: return "Opening the app".localised
            }
        }
    }

    /// One stage of the boot, from inside the launch.
    ///
    /// Called on the main thread while it is inside `launch:` -- which is the
    /// only thread there is at that moment -- so this touches UIKit directly
    /// and lets the runtime turn the run loop over beside it. Setting the
    /// layer's own value rather than animating: the main thread goes straight
    /// back into the boot and a UIView animation would want it back.
    ///
    /// The fraction is the whole bar's: each phase has all of it.
    static func progress(stage: String, fraction: Float) {
        stageLabel?.text = stage
        bar?.setProgress(min(max(fraction, 0), 1), animated: false)
    }

    /// Moves the card on to a phase: its title, its first words, an empty bar.
    ///
    /// Committed here and now, for the reason show() commits: what comes next
    /// on this thread is the boot, which keeps the thread until it is done.
    static func begin(_ phase: Phase) {
        titleLabel?.text = phase.title(appTitle)
        stageLabel?.text = phase.opening
        bar?.setProgress(0, animated: false)
        CATransaction.flush()
    }

    /// Raises the card, already saying the phase the launch starts in -- the
    /// conversion for an app that has no image yet. Told rather than left to
    /// begin(), because the first frame the card is seen in is this one, and
    /// a card that said "Starting …" and then changed its mind would be
    /// saying something that was not happening.
    static func show(title: String, for app: Ios32AppEntry? = nil,
                     phase: Phase = .starting) {
        guard window == nil, let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive })
            ?? UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first
        else { return }
        appTitle = title

        let host = UIViewController()
        // The same black as the margin behind it, half out. What it covers for
        // most of a boot is that margin, where it cannot be seen at all -- but
        // a guest that gets its splash up early has it on screen for the rest
        // of the boot, and this is what holds that back while the card is
        // being read.
        host.view.backgroundColor = UIColor.black.withAlphaComponent(0.55)

        let card = UIView()
        // Raised off that black rather than painted against it: this is the
        // launcher talking, so it follows the phone's appearance like the rest
        // of the chrome. The shadow is what makes it a card rather than a
        // patch, and it is worth keeping over a dark margin as well: in dark
        // mode secondarySystemBackground is a near-black of its own.
        card.backgroundColor = .secondarySystemBackground
        card.layer.cornerRadius = 16
        card.layer.cornerCurve = .continuous
        card.layer.shadowColor = UIColor.black.cgColor
        card.layer.shadowOpacity = 0.18
        card.layer.shadowRadius = 24
        card.layer.shadowOffset = CGSize(width: 0, height: 6)
        card.translatesAutoresizingMaskIntoConstraints = false
        host.view.addSubview(card)

        // A bar rather than a spinner, because the wait is no longer opaque:
        // opening the image, binding the classes and registering them are
        // named stages of ours and they are 77% of a launch on a phone. The
        // last stretch -- the app's own didFinishLaunching -- is the app's, and
        // the bar honestly stops at that point rather than inventing motion
        // through it. What moves then is the caption.
        let progress = UIProgressView(progressViewStyle: .default)
        progress.progress = 0
        progress.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(progress)
        bar = progress

        let stage = UILabel()
        stage.text = phase.opening
        stage.font = .preferredFont(forTextStyle: .footnote)
        stage.textColor = .secondaryLabel
        stage.textAlignment = .center
        stage.numberOfLines = 1
        stage.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(stage)
        stageLabel = stage

        let label = UILabel()
        label.text = phase.title(title)
        label.font = .preferredFont(forTextStyle: .footnote)
        label.textColor = .label
        label.textAlignment = .center
        label.numberOfLines = 2
        label.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(label)
        titleLabel = label

        NSLayoutConstraint.activate([
            card.centerXAnchor.constraint(equalTo: host.view.centerXAnchor),
            card.centerYAnchor.constraint(equalTo: host.view.centerYAnchor),
            card.widthAnchor.constraint(lessThanOrEqualTo: host.view.widthAnchor,
                                        multiplier: 0.72),
            label.topAnchor.constraint(equalTo: card.topAnchor, constant: 22),
            label.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 20),
            label.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -20),
            progress.topAnchor.constraint(equalTo: label.bottomAnchor, constant: 14),
            progress.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 20),
            progress.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -20),
            progress.widthAnchor.constraint(greaterThanOrEqualToConstant: 190),
            stage.topAnchor.constraint(equalTo: progress.bottomAnchor, constant: 10),
            stage.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 20),
            stage.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -20),
            stage.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -20),
        ])

        bar = progress
        let w = UIWindow(windowScene: scene)
        // Below the bar's level, and it is never up at the same time as a
        // dialogue anyway: this goes away in the same breath the guest arrives
        // in. See ios32/host_windows.h for the whole stack.
        w.windowLevel = Ios32LaunchingWindowLevel()
        w.backgroundColor = .clear
        w.rootViewController = host
        w.frame = CGRect(origin: .zero, size: scene.windowSize)
        w.isHidden = false
        window = w

        // The app's own launch image behind the card, in the rectangle the app
        // itself is about to fill. Under everything the card is made of and
        // over the black above, which is the order it has to be in: the black
        // is what covers the guest's half-built screen, and the picture is what
        // a person is meant to be looking at while they wait.
        //
        // Placed after the window exists because it is placed against the
        // window -- the room this fits into is the display's safe area less the
        // launcher's strip, and only a window on the scene can be asked for
        // that.
        if let app, let art = splash(for: app, in: w) {
            host.view.insertSubview(art, at: 0)
            Self.art = art
        }
        // And kept out of the column of a vertical bar, or the band across
        // the top, the way out is an item of, as the dialogue window is: the
        // card is in front of the launcher's window, and it covers the
        // guest's half of the screen, which the column and the band are not
        // part of. See WayOutInTheBar.
        if let room = GuestChromeWindow.shared.controls.room { keep(in: room) }

        // Handed over now and played by the render server, which is the whole
        // point: a plain timer or a SwiftUI animation would want the main
        // thread back, and the main thread is about to go into the guest and
        // not come out until it has finished starting. Backwards fill, so the
        // layer reads as transparent for the whole delay rather than only from
        // the moment the fade starts.
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0
        fade.toValue = 1
        fade.duration = fadeIn
        w.layer.add(fade, forKey: "ios32.launching")
        // Committed here rather than at the end of the turn. The next thing
        // this thread does is the boot, and a transaction still open when that
        // starts is a window the render server has not been told about.
        CATransaction.flush()
    }

    /// The app's own launch image, ready to be drawn where the app will be.
    ///
    /// What a person is owed while an app starts is the app, and every one of
    /// these bundles has a picture of itself in it: iOS drew `Default.png` on
    /// the glass from the moment the icon was tapped until the first frame, so
    /// the artwork exists and was made for exactly this wait. Nothing was
    /// showing it. What a boot looked like instead was the launcher's black
    /// with a card on it, and then -- for an app that takes a while -- whatever
    /// half-built screen the guest had got as far as, at a size it was not
    /// going to keep. An app that spends a minute inside
    /// `-application:didFinishLaunchingWithOptions:` waiting on a synchronous
    /// request to a server that has been gone for years made the case: that
    /// whole minute was a picture of a logo scaled wrong.
    ///
    /// nil for an app with no launch image at all, which is what a bundle that
    /// keeps its in an asset catalogue looks like from here: `Assets.car` is
    /// not read, so those launch exactly as they did before.
    ///
    /// Placed by GuestTransition, the way the guest's own window is, so the
    /// picture does not move when the app finally arrives underneath it.
    private static func splash(for app: Ios32AppEntry, in w: UIWindow) -> UIView? {
        // Turned only when both halves say so, and they are different
        // questions. iOS put an iPhone app's launch image on the glass as the
        // file is, and never turned it: a landscape app of this era ships a
        // *portrait* file with the artwork lying on its side, drawn for the
        // way the phone was held as the app started -- the landscape its
        // plist starts it in. For LandscapeLeft, the home button on the
        // left, the artwork's top is along the file's left edge, and for
        // LandscapeRight along its right; turned back, it is the turn
        // GuestTransition.resting gives a window drawn for the same landscape.
        // An app that ships a genuinely landscape file -- an iPad's
        // Default-Landscape -- has already done it and must be left alone.
        let sideways = HostOrientation.mask(for: app)
            .isDisjoint(with: [.portrait, .portraitUpsideDown])
        guard let art = launchImage(in: app.directory, pad: app.runsAsPad,
                                    landscape: sideways) else { return nil }
        // The plist's landscape, not the scene's: a plist that names both
        // leaves the scene to the system, which may settle in the other.
        let drawnFor: Landscape? = sideways && art.size.height > art.size.width
            ? Landscape.ofTheAppsArtwork(launch: Ios32Runtime.launchOrientation(for: app))
            : nil
        let place = GuestTransition.splashPlacement(art.size, drawnFor: drawnFor, in: w)

        let view = UIImageView(image: art.image)
        // Aspect fit, though by construction it fits exactly: the view is the
        // image's own size. It is the answer that cannot distort, and a bundle
        // whose only launch image is the wrong shape for the screen its app is
        // told about is better letterboxed than stretched.
        view.contentMode = .scaleAspectFit
        view.backgroundColor = .clear
        view.bounds = CGRect(origin: .zero, size: art.size)
        view.transform = place.transform
        view.center = place.centre
        // Which landscape it was turned for, and which way, so that a log says
        // what a picture upside down on the glass would otherwise be the only
        // sign of.
        let turned = drawnFor.map {
            ", turned \($0.turnBack > 0 ? "clockwise" : "anticlockwise") as drawn for orientation \($0.rawValue)"
        } ?? ""
        NSLog("ios32: launch image %@ %@%@, drawn into %@",
              art.name, NSCoder.string(for: art.size), turned, NSCoder.string(for: view.frame))
        return view
    }

    /// The launch image the device of the day would have chosen.
    ///
    /// iOS picked by pixel size and there is no modern screen any of these
    /// match, so the question here is the one the guest is answered with: the
    /// screen it is about to be *told* it has. That is 320x568 for a bundle
    /// carrying a 568-point image and 320x480 otherwise, which is the whole of
    /// the 2012 contract and is decided by exactly the same test the runtime
    /// decides it by -- see guestSupports568 in guest_runtime.mm, which also
    /// matches on the suffix rather than on the two exact names, because the
    /// era produced `LaunchImage-700-568h@2x.png` as well.
    ///
    /// So an image is measured in points, its scale read off the `@2x`/`@3x`
    /// in its name the way every loader of the era read it, and the one whose
    /// points are the screen wins. A bundle may carry three -- 568h, 667h and
    /// 736h -- and the last two are pictures of phones a guest is never told it
    /// is on. Where none matches, the largest is better than nothing.
    ///
    /// For a guest on a phone `~ipad` is skipped outright. A phone guest is told
    /// it is on a phone -- see the userInterfaceIdiom answer in objc_bridge --
    /// and an app that ships both would otherwise be given the wrong one on
    /// shape alone.
    ///
    /// A guest that runs as an iPad -- an iPad-only app, or a universal one on
    /// an iPad (Ios32AppEntry.runsAsPad) -- is the other way about, the way an
    /// iPad read its bundle: it is told 768x1024, its `~iphone` images are
    /// skipped, and at a size and shape that are equal a `~ipad` one wins over
    /// the plain name.
    /// An app that ships its launch images only as `Default-Portrait~ipad.png`
    /// and `Default-Landscape~ipad.png` is left without one by the phone
    /// reading. And since an iPad app ships a picture for each way up, the one
    /// the app stands in wins -- both are the screen once compared upright.
    private static func launchImage(in directory: String, pad: Bool, landscape: Bool)
        -> (image: UIImage, size: CGSize, name: String)? {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: directory)
        else { return nil }
        let want = screenItIsTold(names, pad: pad)

        var best: (image: UIImage, size: CGSize, name: String)?
        var bestScore = (exact: false, shape: false, named: false, pixels: CGFloat(0))
        for name in names.sorted() {
            guard name.hasSuffix(".png"), !name.contains(pad ? "~iphone" : "~ipad"),
                  name.hasPrefix("Default") || name.hasPrefix("LaunchImage")
            else { continue }
            let path = (directory as NSString).appendingPathComponent(name)
            guard let image = UIImage(contentsOfFile: path),
                  let bitmap = image.cgImage else { continue }
            // The pixels, whatever UIImage made of the name: an image loaded
            // from a path of its own carries whatever scale UIKit inferred, and
            // the point size wanted here is the one the *name* claims.
            let px = CGSize(width: CGFloat(bitmap.width),
                            height: CGFloat(bitmap.height))
            guard px.width > 0, px.height > 0 else { continue }
            let scale: CGFloat = name.contains("@3x") ? 3
                : name.contains("@2x") ? 2 : 1
            let size = CGSize(width: px.width / scale, height: px.height / scale)
            // Compared upright, so a bundle that ships its landscape app's
            // picture the way round it is drawn is measured against the same
            // screen as one that ships it the way round iOS stored it.
            let upright = CGSize(width: min(size.width, size.height),
                                 height: max(size.width, size.height))
            let score = (exact: upright == want,
                         shape: pad && (size.width > size.height) == landscape,
                         named: pad && name.contains("~ipad"),
                         pixels: px.width * px.height)
            let better = score.exact != bestScore.exact ? score.exact
                : score.shape != bestScore.shape ? score.shape
                : score.named != bestScore.named ? score.named
                : score.pixels > bestScore.pixels
            guard better else { continue }
            best = (UIImage(cgImage: bitmap, scale: scale, orientation: .up),
                    size, name)
            bestScore = score
        }
        return best
    }

    /// The screen an app is about to be told it has, upright, as the runtime
    /// will work it out: an iPad's for a guest that runs as one, and a phone's
    /// of 568 points for a bundle that carries a 568-point launch image and of
    /// 480 otherwise -- see guestScreen and guestSupports568 in
    /// guest_runtime.mm. Not the room the screen setting may offer a phone
    /// app instead, which is measured at the boot. Asked before the boot,
    /// which is when the runtime cannot be: for the launch image below, and
    /// for GuestTransition.shapeBeforeTheBoot.
    static func screenItIsTold(in directory: String, pad: Bool) -> CGSize {
        screenItIsTold((try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? [],
                       pad: pad)
    }

    private static func screenItIsTold(_ names: [String], pad: Bool) -> CGSize {
        let tall = names.contains { $0.hasSuffix("-568h@2x.png") }
        let want = pad ? CGSize(width: 768, height: 1024)
            : CGSize(width: 320, height: tall ? 568 : 480)
        return want
    }

    /// Puts the card's window at `frame`, in the scene's coordinates: the
    /// rest of the scene beside a vertical bar's column, or below the band
    /// across the top, the way out is an item of, or the whole scene. The
    /// launch image is moved by as much as the window, so it stays where the
    /// app is about to be; the card is centred by its constraints. See
    /// GuestChromeWindow.keepOutOfTheBar.
    static func keep(in frame: CGRect) {
        guard let w = window, w.frame != frame else { return }
        let dx = w.frame.minX - frame.minX, dy = w.frame.minY - frame.minY
        w.frame = frame
        if let art { art.center = CGPoint(x: art.center.x + dx, y: art.center.y + dy) }
    }

    /// Takes the card down, from whichever of its two moments comes first.
    ///
    /// One is `launch` returning. The other is the guest turning the main run
    /// loop from inside its launch -- see the handler LauncherModel leaves
    /// with setRunsInLaunchHandler -- which for an app that runs its whole
    /// session there is the only one that comes while it is running. An app
    /// that turns the loop and then returns reaches both, so the second call
    /// has to be nothing: the window is forgotten before anything else is
    /// done with it, and a call that finds none returns.
    static func hide() {
        guard let w = window else { return }
        window = nil
        // Untouchable from this instant, before anything is animated.
        //
        // What fades is the layer's opacity, and a hit test reads the view's
        // `alpha`, which stays at one throughout -- so between the decision to
        // go and the completion block that finally hides the window, this sits
        // invisible over the whole screen and takes every touch. It is at
        // UIWindowLevelAlert, which is above the guest, so what a person sees
        // is an app that draws and does not answer, while the launcher's own
        // way back still works, because that is a level higher again.
        //
        // Not `isHidden = true` here instead: that would end the fade before
        // it played. This is the half that matters and it costs nothing.
        w.isUserInteractionEnabled = false
        // Faded rather than snapped, and by the render server rather than by a
        // timer -- the main thread is about to go into the guest's own first
        // frame and would not come back to run one. The window is held by the
        // closure until the fade has played; nothing else refers to it by then.
        CATransaction.begin()
        CATransaction.setCompletionBlock { w.isHidden = true }
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = w.layer.presentation()?.opacity ?? 1
        fade.toValue = 0
        fade.duration = fadeOut
        fade.fillMode = .forwards
        fade.isRemovedOnCompletion = false
        w.layer.add(fade, forKey: "ios32.launched")
        CATransaction.commit()
    }
}
