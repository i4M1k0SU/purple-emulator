import SwiftUI
import UIKit

@main
struct Ios32App: App {
    @UIApplicationDelegateAdaptor(Ios32AppDelegate.self) private var delegate

    init() {
        if !Ios32Runtime.alDiffRequested() { Ios32Runtime.readAhead() }
    }

    var body: some Scene {
        WindowGroup {
            // IOS32_ALDIFF makes the process m32run's --aldiff and nothing
            // else: the launcher is never made, so no catalog is read and no
            // guest can start. See core/host/guest_runtime/aldiff_in_app.mm.
            if Ios32Runtime.alDiffRequested() {
                AlDiffView()
            } else if Ios32Runtime.isStandalone() {
                StandaloneView()
            } else {
                LauncherView()
            }
        }
    }
}

/// What the screen shows while the app runs the OpenAL script, which ends the
/// process when it is done: where the answers go. A tool's line, not the
/// launcher's, so it is not translated.
struct AlDiffView: View {
    var body: some View {
        Text(verbatim: "aldiff: Documents/aldiff.txt")
            .onAppear { Ios32Runtime.startAlDiff() }
    }
}

/// Present only to answer one question: which way up the app may be.
///
/// A guest declares its orientation and, in its day, was simply given it. The
/// launcher has to be able to turn with it -- a landscape game inside an
/// upright launcher would be drawn sideways with its own chrome the right way
/// up -- and UIKit asks the application delegate, per window, every time it
/// reconsiders. Info.plist declares all four so that this can answer with any
/// of them; the real restriction is here, where the running app is known.
final class Ios32AppDelegate: NSObject, UIApplicationDelegate {
    /// What the launcher is currently willing to be. Set by the model around a
    /// launch, because only it knows when a guest starts and stops.
    // The app list follows the phone. It was locked upright, which is why a
    // landscape app had to be turned to and back again around every launch;
    // now the list is already where the phone is and the launch only has to
    // narrow it to what the app allows.
    //
    // Upside-down is not offered. Nothing in the list wants it, and a guest
    // that does gets it by saying so -- see HostOrientation.mask(for:).
    static var allowed: UIInterfaceOrientationMask = .allButUpsideDown

    func application(_ application: UIApplication,
                     willFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        if Ios32Runtime.isStandalone() { Ios32Runtime.hearOfNotifications() }
        return true
    }

    /// A standalone app's scene has a delegate, to hear of the menu its icon has on the
    /// home screen, and may be made for that menu. See StandaloneMenu. The launcher's is what
    /// it would be without this, by a configuration made here: SwiftUI shows nothing in the
    /// scene of one that is handed back (`session.configuration`).
    func application(_ application: UIApplication, configurationForConnecting session: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let configuration = UISceneConfiguration(name: session.configuration.name, sessionRole: session.role)
        if Ios32Runtime.isStandalone() {
            options.shortcutItem.map(StandaloneMenu.shared.choose)
            configuration.delegateClass = StandaloneSceneDelegate.self
        }
        return configuration
    }

    func application(_ application: UIApplication,
                     supportedInterfaceOrientationsFor window: UIWindow?)
        -> UIInterfaceOrientationMask {
        Ios32AppDelegate.allowed
    }
}

@MainActor
enum HostOrientation {
    /// Turns the launcher to suit the app about to run, or back to upright.
    ///
    /// Asking for a geometry the app does not allow is refused outright, so the
    /// permission has to widen before the request and narrow again after -- and
    /// the narrowing is what actually turns the device back, since UIKit
    /// re-reads the mask when it is told the answer changed.
    /// Which way the launcher is being held.
    ///
    /// The app list follows the phone, so this *is* the phone -- and it is also
    /// the answer when the phone is not being followed. Rotation lock has no
    /// public API to ask about; it does not need one here, because a locked
    /// phone simply leaves the list where it was, and "where the list is" is
    /// the whole of what the rules below need.
    static var current: UIInterfaceOrientation {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }?
            .interfaceOrientation
            ?? .portrait
    }

    /// Which way to turn for an app that is about to run.
    ///
    /// The guest's own word first, whatever it is: a guest that has called
    /// -setStatusBarOrientation: has told this side which way its scene is
    /// drawn, and nothing else in the process knows. Upside-down is only ever
    /// reached this way -- it is never chosen for an app that did not ask.
    ///
    /// Then the app's Info.plist, read against how the phone is being held:
    ///
    ///   * portrait only -- portrait, even from a landscape list. The app draws
    ///     one way up and turning the phone does not change that.
    ///   * landscape only -- the landscape the phone is nearest. Held upright,
    ///     or locked upright, that question has no answer and the app's own
    ///     declaration stands, which is what it has always got: the landscape
    ///     its plist starts it in, where the guest is turned with the device
    ///     after its launch (see HostFollow), and otherwise every landscape it
    ///     names, which the system settles in as it likes.
    ///   * both -- the way the phone is being held.
    static func mask(for app: Ios32AppEntry) -> UIInterfaceOrientationMask {
        let stated = Ios32Runtime.guestStatedOrientation()
        if !stated.isEmpty { return stated }

        let allows = Ios32Runtime.declaredOrientations(for: app)
        let landscape: UIInterfaceOrientationMask = [.landscapeLeft, .landscapeRight]
        let upright: UIInterfaceOrientationMask = [.portrait, .portraitUpsideDown]
        let now = current

        // The launcher's landscape as a mask, or nil when it is upright.
        //
        // Read from the *interface* and not from UIDevice, which is the pair
        // that crosses: a device held landscapeLeft presents a landscapeRight
        // interface. UIInterfaceOrientationMask is built from
        // UIInterfaceOrientation, so from here the two names agree and there
        // is nothing to swap; the pair is Landscape's.
        let held = Landscape(interface: now.rawValue).map { UIInterfaceOrientationMask(rawValue: $0.mask) }

        if allows.isDisjoint(with: landscape) { return .portrait }
        if allows.isDisjoint(with: upright) {
            // Landscape only. Follow the phone when it is turned, and only to
            // one the app allows -- an app that names a single landscape and
            // is handed the other draws its world upside down.
            if let held, allows.contains(held) { return held }
            // Held upright, the landscape its plist starts it in, where it
            // names both: the one iOS turned the status bar to before the
            // app's first line, and the one its launch image was drawn for.
            // Left to the system, a scene asked for either settles in
            // LandscapeRight whatever the plist says. Only where the guest is
            // turned with the device from its launch's last settle on, which
            // is where the device takes over (see HostFollow); otherwise the
            // scene stays where this puts it, as it always did.
            if Ios32Runtime.rotatesAfterLaunch(),
               let first = Landscape(interface: Ios32Runtime.launchOrientation(for: app)),
               allows.contains(UIInterfaceOrientationMask(rawValue: first.mask)) {
                return UIInterfaceOrientationMask(rawValue: first.mask)
            }
            return allows
        }
        // Both. Portrait unless the phone is turned.
        if let held, allows.contains(held) { return held }
        return .portrait
    }

    /// The scene that is turned.
    private static var scene: UIWindowScene? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
    }

    /// Whether the scene has yet to turn to what was last adopted.
    static var isTurning: Bool {
        guard let scene else { return false }
        return !Ios32AppDelegate.allowed.contains(
            UIInterfaceOrientationMask(rawValue: 1 << UInt(scene.interfaceOrientation.rawValue)))
    }

    static func adopt(_ mask: UIInterfaceOrientationMask) {
        Ios32AppDelegate.allowed = mask
        guard let scene else { return }

        for window in scene.windows {
            window.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
        }
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask)) { error in
            NSLog("ios32: could not turn the launcher: \(error.localizedDescription)")
        }
    }
}

/// A turn of the host the guest asked for, held while a presentation or a
/// dismissal is under way in one of the guest's windows.
///
/// UIKit does not turn a window with its scene while a transition is running
/// in it, and does not catch up afterwards: the window stays upright in a
/// scene that has turned, and the frame the launcher then fits it into, worked
/// out for the turned scene, is read in the window's upright coordinates. A
/// guest that declares landscape as its opening film is being taken down is
/// drawn on its side in the top left of the screen from then on.
///
/// So the turn waits for the change to end. The latest mask asked for is the
/// one turned to; it is looked at again every 50 ms, and made regardless once
/// it has waited as long as a queued modal change of the guest's waits -- a
/// presentation that ended part of the way up never finishes. With nothing
/// under way the turn is made at the call, as it always was.
///
/// What the scene is allowed while a guest is followed waits here as well: a
/// scene in none of what it is newly allowed is turned by UIKit at once. A
/// landscape game puts the bar upright under the picker it presents and back
/// as it takes it down; its word waited, the follower's tick allowed the
/// landscapes meanwhile, and the window was left behind by that turn.
@MainActor
enum HostTurnWait {
    /// The mask to turn to, while a turn the guest asked for is waiting.
    private static var waiting: UIInterfaceOrientationMask?
    /// Whether a look is on its way.
    private static var looking = false
    /// When it began to wait, in milliseconds of uptime, and for which app.
    private static var since: UInt64 = 0
    private static var app: String?

    private static var nowMs: UInt64 { DispatchTime.now().uptimeNanoseconds / 1_000_000 }

    static func turn(to mask: UIInterfaceOrientationMask) {
        waiting = mask
        begin()
    }

    /// Whether what the scene is allowed is to wait, for a turn that waits or
    /// for a change under way; HostFollow.allowNow is called once it is over.
    static func holdsTheFollower() -> Bool {
        if !looking, !Ios32Runtime.guestModalChangeUnderWay() { return false }
        begin()
        return true
    }

    private static func begin() {
        // The look already on its way takes the latest mask.
        if looking { return }
        looking = true
        since = nowMs
        app = Ios32Runtime.runningApp()?.directory
        look()
    }

    private static func look() {
        // Not for a session that has ended, or for the app after it.
        guard Ios32Runtime.isRunning(), Ios32Runtime.runningApp()?.directory == app else {
            waiting = nil
            looking = false
            return
        }
        let waited = nowMs - since
        let underWay = Ios32Runtime.guestModalChangeUnderWay()
        if underWay, !Ios32Runtime.hostTurnHasWaitedLongEnough(waited) {
            if waited == 0 {
                NSLog("ios32: the host's turn waits for a modal change under way in the guest's windows")
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(50)) {
                MainActor.assumeIsolated { HostTurnWait.look() }
            }
            return
        }
        let said = waiting
        waiting = nil
        looking = false
        if waited > 0 {
            NSLog("ios32: the host turns after waiting %ld ms for a modal change in the guest's windows, %@",
                  Int(waited), underWay ? "which is still under way" : "which has ended")
        }
        guard let mask = said else {
            HostFollow.allowNow()
            return
        }
        // A guest followed with the device turns the host to its word's shape
        // and no further: the device says which of the two. See HostFollow.
        if HostFollow.following {
            HostFollow.guestSaid(mask)
        } else {
            HostOrientation.adopt(mask)
        }
        GuestTransition.settleGuestWindows()
    }
}

/// A running guest turned with the device.
///
/// A phone of the guest's day turned an app after its launch whenever it was
/// turned and the app said it would turn -- its controllers, by its SDK's
/// rules, or the app itself, listening to the device. The launcher used to
/// hold every guest to the orientation it started in. From the launch's last
/// settle on, the host allows the scene what the guest's rule allows (see
/// +[Ios32Runtime orientationsToFollow]), so UIKit turns the scene with the
/// device among those, and each turn of the scene is told to the runtime,
/// which tells the guest what its UIKit told it (+theDeviceTurnedTo:from:);
/// the windows are then placed again for the scene. A landscape guest is
/// followed between the two landscapes whatever it is told: its picture is
/// upright in either, since the scene is the way the device is held and the
/// window's own turn is the guest's (GuestTransition.quarterTurn). A phone is
/// never turned upside down. IOS32_ROTATE_AFTER_LAUNCH=0 follows nothing,
/// as before. See docs/uikit.md, "A device turned after the launch".
@MainActor
enum HostFollow {
    /// The scene's orientation as last told to the runtime; nil while no
    /// guest is followed.
    private static var seen: UIInterfaceOrientation?
    /// What the host last allowed the scene while following.
    private static var allowedNow: UIInterfaceOrientationMask?
    /// When the follower last heard the scene turn, on the system's uptime;
    /// nil before the first turn of a session.
    private static var turnedAt: TimeInterval?
    /// Where the guest has turned itself by setting its device's orientation, and how the
    /// device is held meanwhile, a UIDeviceOrientation: the host is held there until the
    /// device is held another way, which is when a device's own report took over again.
    private static var turnedItself: (to: Int, held: Int)?
    /// The observer of the device's own turns while a guest is followed: one the scene does
    /// not turn for is asked of by nobody else before the next tick.
    private static var deviceWatch: NSObjectProtocol?
    /// Which turn the looks after a turn are for: a look scheduled for one
    /// turn finds another has come since and does nothing (see lookAfterATurn).
    private static var turnNumber = 0
    /// How many times more the guest's windows are said in the log for the
    /// turn last heard. See sayWhereTheWindowsAre.
    private static var saysLeft = 0

    /// When the guest's windows are looked at again after a turn of the
    /// scene, in seconds after it was heard: once UIKit's animation of a
    /// quarter turn is over, and once that of a half turn is.
    nonisolated static let looksAfterATurn: [TimeInterval] = [0.4, 1.2]

    /// How many times a turn has the guest's windows said in the log.
    nonisolated static let saysAfterATurn = 4

    /// How long after a turn of the scene the guest's windows are watched for
    /// a move of UIKit's: a turn between the landscapes is animated for about
    /// 0.8 of a second, and UIKit carries a window through it as it ends.
    nonisolated static let settlingFor: TimeInterval = 3

    /// Whether a turn `since` seconds ago is still settling; nil for none.
    nonisolated static func stillSettling(since: TimeInterval?) -> Bool {
        guard let since else { return false }
        return since >= 0 && since < settlingFor
    }

    /// Whether the scene turned so lately that UIKit may still move the
    /// guest's windows for it. See GuestTransition.aPlacedWindowWasMoved.
    static var settling: Bool {
        stillSettling(since: turnedAt.map { ProcessInfo.processInfo.systemUptime - $0 })
    }

    /// Whether a guest is being followed with the device.
    static var following: Bool { seen != nil }

    /// What the host allows the scene while a guest is followed: what its
    /// rule allows (`follows`, a UIInterfaceOrientationMask's bits), the
    /// orientation it is told, both landscapes where that is one, and
    /// upside down only where the host presents it (`pad`).
    nonisolated static func mask(told: Int, follows: UInt, pad: Bool) -> UIInterfaceOrientationMask {
        var m = UIInterfaceOrientationMask(rawValue: follows & 0x1e)
        if (1...4).contains(told) { m.insert(UIInterfaceOrientationMask(rawValue: 1 << UInt(told))) }
        if Landscape(interface: told) != nil { m.formUnion(.landscape) }
        if !pad { m.remove(.portraitUpsideDown) }
        return m.isEmpty ? .portrait : m
    }

    /// The names of a mask's orientations, for the log.
    nonisolated static func names(_ m: UIInterfaceOrientationMask) -> String {
        var out: [String] = []
        if m.contains(.portrait) { out.append("portrait") }
        if m.contains(.portraitUpsideDown) { out.append("upside down") }
        if m.contains(.landscapeRight) { out.append("landscape right") }
        if m.contains(.landscapeLeft) { out.append("landscape left") }
        return out.isEmpty ? "none" : out.joined(separator: ", ")
    }

    private static func scene() -> UIWindowScene? {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }
            ?? UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
    }

    /// From the launch's last settle: the guest is followed from here on.
    ///
    /// Once the scene is in the orientation the launch turned it to, and not
    /// before: a scene still on its way there would be taken for the device
    /// turned, and a guest answered from the scene told the one it left. A
    /// scene that never gets there -- an iPad's, which turns with the device
    /// whatever an app asks -- is followed from where it is after three
    /// seconds.
    static func begin(tries: Int = 12) {
        guard Ios32Runtime.rotatesAfterLaunch(), Ios32Runtime.isRunning(), let scene = scene() else { return }
        let now = scene.interfaceOrientation
        let there = Ios32AppDelegate.allowed.contains(UIInterfaceOrientationMask(rawValue: 1 << UInt(max(0, now.rawValue))))
        if !there, tries > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(250)) {
                MainActor.assumeIsolated { HostFollow.begin(tries: tries - 1) }
            }
            return
        }
        seen = now
        allowedNow = nil
        watchTheDevice()
        // An app that starts upright and names the way the device is held is
        // turned to it now, as its UIKit turned it at once after its launch:
        // its views were made at the upright size, and the turn grows them.
        // See +[Ios32Runtime turnWithTheDeviceAtTheLaunch].
        Ios32Runtime.turnWithTheDeviceAtTheLaunch()
        GuestTransition.settleGuestWindows()
        allow(scene)
    }

    /// UIDevice's orientation is unknown to a process that has not asked for its reports.
    private static func watchTheDevice() {
        guard deviceWatch == nil else { return }
        UIDevice.current.beginGeneratingDeviceOrientationNotifications()
        deviceWatch = NotificationCenter.default.addObserver(
            forName: UIDevice.orientationDidChangeNotification, object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                // And it may be taken now by a controller that refused it.
                let taken = Ios32Runtime.theDeviceIsHeld(in: UIDevice.current.orientation.rawValue)
                if taken || turnedItself != nil { tick() }
            }
        }
    }

    /// From the follower's tick: a turn of the scene nothing has told yet,
    /// and otherwise the mask again -- the guest's top controller may have
    /// changed, or its mind.
    static func tick() {
        guard let was = seen, Ios32Runtime.isRunning(), let scene = scene() else { return }
        if scene.interfaceOrientation != was, scene.interfaceOrientation != .unknown {
            sceneTurned()
        } else {
            allow(scene)
        }
        turnBackAfterAPage(scene)
    }

    /// Whether a page made for the upright window was up in a landscape game at
    /// the last tick.
    private static var pageWasUp = false
    /// The landscape the scene was in last.
    private static var lastLandscape = Landscape.right

    /// The host turned back as such a page goes. The guest turned it with its
    /// status bar, in place of the person who turned the device to read the
    /// page, and says nothing as it takes the page out: the game was in its
    /// landscape all along, and is told that one again. See
    /// GuestTransition.isUnderAPage.
    private static func turnBackAfterAPage(_ scene: UIWindowScene) {
        lastLandscape = Landscape(interface: scene.interfaceOrientation.rawValue) ?? lastLandscape
        let up = GuestTransition.layUnderPages(lastLandscape)
        defer { pageWasUp = up }
        guard pageWasUp, !up,
              Ios32Runtime.guestInterfaceOrientation() == UIInterfaceOrientation.portrait.rawValue else { return }
        NSLog("ios32: the upright page has gone from a landscape game; the host is turned back")
        Ios32Runtime.guestIs(backInItsLandscape: lastLandscape.rawValue)
        guestSetItsDevice(to: lastLandscape.rawValue)
    }

    /// The scene has turned under the guest: from the overlay's controller
    /// once UIKit has made the turn, and from the tick.
    static func sceneTurned() {
        guard let was = seen, Ios32Runtime.isRunning(), let scene = scene() else { return }
        let now = scene.interfaceOrientation
        guard now != .unknown, now != was else { return }
        seen = now
        turnedAt = ProcessInfo.processInfo.systemUptime
        turnNumber += 1
        saysLeft = saysAfterATurn
        let number = turnNumber
        for after in looksAfterATurn {
            DispatchQueue.main.asyncAfter(deadline: .now() + after) {
                MainActor.assumeIsolated {
                    lookAfterATurn(number, String(format: "%.1f s after the turn to %ld", after, now.rawValue))
                }
            }
        }
        NSLog("ios32: the scene turned from orientation %ld to %ld with the device under a running app",
              was.rawValue, now.rawValue)
        Ios32Runtime.theDeviceTurned(to: now.rawValue, from: was.rawValue)
        GuestTransition.settleGuestWindows()
        // A half turn -- between the landscapes, or upright and upside down --
        // is the one a window may be left behind by without a change of shape.
        if (Landscape(interface: was.rawValue) != nil) == (Landscape(interface: now.rawValue) != nil) {
            GuestTransition.sayWhetherTheWindowsTurnedWithTheScene(scene)
        }
        allow(scene)
        lookAfterATurn(turnNumber, String(format: "as the turn to %ld was heard", now.rawValue))
    }

    /// UIKit has finished a turn of the scene: the turn told where the tick has
    /// not told it yet, and the guest's windows placed again where UIKit moved
    /// one as it finished. Where it moves one later still, the tick places it
    /// (GuestControls.place), as long as the turn is settling.
    static func transitionEnded() {
        sceneTurned()
        lookAfterATurn(turnNumber, "as UIKit finished turning the scene")
    }

    /// Looks at the guest's windows after the turn numbered `number`, if it
    /// is still the last: says where they are (a few times a turn), gives
    /// UIKit's views around a root their holder's bounds where the turn left
    /// one elsewhere, and settles the windows where one is not where a
    /// placement would put it -- by where it is drawn on the scene. At the end
    /// of UIKit's transition and at each of looksAfterATurn, so that a turn
    /// that comes while the last is still animating is looked at once it is
    /// over, and one UIKit finishes after its transition's completion is too.
    static func lookAfterATurn(_ number: Int, _ when: String) {
        guard number == turnNumber, following, settling, Ios32Runtime.isRunning() else { return }
        if saysLeft > 0 {
            saysLeft -= 1
            GuestTransition.sayWhereTheWindowsAre(when)
        }
        let filled = GuestTransition.fillTheRootsHolders()
        let shifted = GuestTransition.aPlacedWindowWasMoved()
        if let shifted {
            NSLog("ios32: a guest window %@, %@; placing it again", shifted, when)
        }
        if shifted != nil || filled > 0 { GuestTransition.settleGuestWindows() }
    }

    /// The guest has said which way up it draws, and the wait for its
    /// windows is over (see HostTurnWait): the scene is turned to that
    /// word's shape -- portrait, or either landscape, whichever the device
    /// is nearer -- and allowed what the guest is followed among now.
    static func guestSaid(_ said: UIInterfaceOrientationMask) {
        guard let scene = scene() else { return }
        allowedNow = nil
        allow(scene, waited: true)
        let shape: UIInterfaceOrientationMask = said.isDisjoint(with: .landscape) ? said : .landscape
        let want = shape.intersection(Ios32AppDelegate.allowed)
        let now = UIInterfaceOrientationMask(rawValue: 1 << UInt(max(0, scene.interfaceOrientation.rawValue)))
        guard !want.isEmpty, want.isDisjoint(with: now) else { return }
        NSLog("ios32: the guest says it draws for %@; the host is turned to %@",
              names(said), names(want))
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: want)) { error in
            NSLog("ios32: could not turn the launcher: \(error.localizedDescription)")
        }
    }

    /// The guest has set its device's orientation, or asked to be turned to it, and was
    /// turned `to`: the host follows, once nothing is being presented.
    static func guestSetItsDevice(to: Int) {
        guard following, (1...4).contains(to) else { return }
        let held = UIDevice.current.orientation.rawValue
        turnedItself = held == to ? nil : (to, held)
        allowedNow = nil
        HostTurnWait.turn(to: UIInterfaceOrientationMask(rawValue: 1 << UInt(to)))
    }

    /// What the host allows while the guest has turned itself: that alone. Nil once the
    /// device is held another way than it was, or the guest is told something else.
    nonisolated static func mask(turnedItself: (to: Int, held: Int)?, told: Int, held: Int) -> UIInterfaceOrientationMask? {
        guard let turnedItself, turnedItself.to == told else { return nil }
        if (1...4).contains(held), held != turnedItself.held { return nil }
        return UIInterfaceOrientationMask(rawValue: 1 << UInt(told))
    }

    /// The wait for a change in the guest's windows is over, and it said
    /// nothing meanwhile. See HostTurnWait.holdsTheFollower.
    static func allowNow() {
        guard following, let scene = scene() else { return }
        allow(scene, waited: true)
    }

    /// The session is over, or another is beginning: nothing is followed.
    static func end() {
        seen = nil
        allowedNow = nil
        turnedAt = nil
        turnedItself = nil
        pageWasUp = false
        if let watch = deviceWatch {
            NotificationCenter.default.removeObserver(watch)
            UIDevice.current.endGeneratingDeviceOrientationNotifications()
            deviceWatch = nil
        }
    }

    /// Allows the scene what the guest is followed among, where that has
    /// changed, without asking for a turn: UIKit turns the scene when the
    /// device is turned to one of them, and turns it into one where it is in
    /// none -- which is why it waits for a presentation or a dismissal in the
    /// guest's windows, as a turn the guest asks for does.
    private static func allow(_ scene: UIWindowScene, waited: Bool = false) {
        let told = Ios32Runtime.guestInterfaceOrientation()
        let follows = UInt(Ios32Runtime.orientationsToFollow().rawValue)
        let held = UIDevice.current.orientation.rawValue
        // The first the device says of itself is how it was held all along.
        if turnedItself?.held == 0 { turnedItself?.held = held }
        let itself = mask(turnedItself: turnedItself, told: told, held: held)
        if itself == nil { turnedItself = nil }
        let m = itself ?? mask(told: told, follows: follows, pad: UIDevice.current.userInterfaceIdiom == .pad)
        guard m != allowedNow else { return }
        if !waited, HostTurnWait.holdsTheFollower() { return }
        allowedNow = m
        Ios32AppDelegate.allowed = m
        for window in scene.windows {
            window.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
        }
        NSLog("ios32: the host follows the device among %@ while the guest is told orientation %ld",
              names(m), told)
    }
}
