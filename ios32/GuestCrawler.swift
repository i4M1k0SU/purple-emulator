import UIKit
import WebKit

/// The launcher walking a guest by itself: IOS32_CRAWL.
///
/// A compatibility survey launches a few hundred apps and has to find out more
/// about each than whether it starts: whether its buttons do anything, whether
/// the screen behind them comes up, whether something on the third screen
/// stops the interpreter. Driving that from outside means reading pixels; from
/// in here the guest's whole interface is a tree of real UIViews, and the
/// questions "what can be pressed" and "did the screen change" are answered by
/// reading it.
///
/// So the crawl reads the guest's windows, picks something it has not pressed
/// on this screen yet, presses it with a real touch (Ios32CrawlTouch), waits
/// for the screen to hold still, and writes down what it did and what came of
/// it -- a line per event in Documents/crawl/crawl.jsonl, and a line per press
/// in ios32.log, so that whatever the runtime says next is next to the press
/// that caused it. tools/compat/crawl.py drives it, one app per process, and
/// takes a screenshot whenever it is asked for one; tools/compat/report.py
/// reads the two logs back.
///
/// What it must not do is change a guest view itself. Reading is safe -- UIKit
/// reads the same properties on every layout pass -- but setting a property
/// sends the guest's own delegate methods from wherever the setter was called,
/// and from inside a bridge arm that is how the CPとは？ investigation took the
/// launcher down. Every change goes in the way UIKit would make it: as a
/// touch, or, where no touch can be made, as the one call UIKit itself makes
/// for that touch (a control's actions, a table's selection, an alert's
/// handler) -- always from the main queue between turns, never from inside one.
///
/// Settings, as `IOS32_CRAWL=key=value,key=value` (any of them may be left out):
///
///     steps     presses before stopping                      60
///     seconds   wall-clock budget, boot excluded             240
///     boot      seconds to leave the app alone first         4
///     settle    seconds the screen must hold still           1.2
///     patience  longest wait for it to                       6
///     motion    longest wait, once it is still, for the guest's
///               animations to end                            3
///     shot      seconds to wait for the driver's screenshot  8
///     restarts  times to start the app again when stuck      1
///     stuck     presses in a row that change nothing         6
///     dwell     seconds a screen is given before a restart   60
///     seed      for the order of equally good choices        1
@MainActor
final class GuestCrawler {
    struct Config {
        var steps = 60
        var seconds = 240.0
        var boot = 4.0
        var settle = 1.2
        var patience = 6.0
        var motion = 3.0
        var shot = 8.0
        var restarts = 1
        var stuck = 6
        var dwell = 60.0
        var seed: UInt64 = 1

        init(_ spec: String) {
            for pair in spec.split(separator: ",") {
                let kv = pair.split(separator: "=", maxSplits: 1).map {
                    $0.trimmingCharacters(in: .whitespaces)
                }
                guard kv.count == 2 else { continue }
                switch kv[0] {
                case "steps": steps = Int(kv[1]) ?? steps
                case "seconds": seconds = Double(kv[1]) ?? seconds
                case "boot": boot = Double(kv[1]) ?? boot
                case "settle": settle = Double(kv[1]) ?? settle
                case "patience": patience = Double(kv[1]) ?? patience
                case "motion": motion = Double(kv[1]) ?? motion
                case "shot": shot = Double(kv[1]) ?? shot
                case "restarts": restarts = Int(kv[1]) ?? restarts
                case "stuck": stuck = Int(kv[1]) ?? stuck
                case "dwell": dwell = Double(kv[1]) ?? dwell
                case "seed": seed = UInt64(kv[1]) ?? seed
                default: NSLog("ios32: crawl: unknown setting \(kv[0])")
                }
            }
        }

        var asJSON: [String: Any] {
            ["steps": steps, "seconds": seconds, "boot": boot, "settle": settle,
             "patience": patience, "motion": motion, "shot": shot, "restarts": restarts,
             "stuck": stuck, "dwell": dwell, "seed": seed]
        }
    }

    /// What a press is aimed at, best first. An alert is modal and is the only
    /// thing that can be pressed while it is up; a control is the thing an app
    /// of this era expects to be pressed; a word the driver read off the
    /// screenshot of a GL or self-drawn surface is where that surface drew a
    /// button; a guest view that handles its own touches is a button UIKit does
    /// not know about; and the points of a grid are guesses, because nothing
    /// on such a surface says where its buttons are. A link is what a web page
    /// says can be pressed: see addLinks.
    /// `fine` is a closer grid over a GL surface, offered once the coarse one
    /// has all been pressed: a button smaller than a third of the screen sits
    /// between the coarse points. One such button measured 50 points across, 48
    /// below the nearest point.
    /// `under` is the place just below a word read off the picture, offered
    /// before the closer grid: see addWords.
    enum Kind: String {
        case alert, control, cell, link, gesture, text, custom, gl, under, fine
        var rank: Int {
            switch self {
            case .alert: return 0
            case .control: return 1
            case .cell: return 2
            case .link: return 3
            case .gesture: return 4
            case .text: return 5
            case .custom: return 6
            case .gl: return 7
            case .under: return 8
            case .fine: return 9
            }
        }
    }

    struct Candidate {
        let key: String
        let kind: Kind
        let label: String
        let cls: String
        weak var window: UIWindow?
        /// In `window`'s own coordinates, which is what a touch is made in.
        let point: CGPoint
        weak var view: UIView?
        /// A way back: a navigation bar's leading button, or a word that closes.
        let back: Bool
        /// For an alert's button, which of its actions.
        weak var alert: UIAlertController?
        let actionIndex: Int
    }

    struct Snapshot {
        var tree = ""
        var candidates: [Candidate] = []
        var texts: [String] = []
        var controllers: [String] = []
        var glShare = 0.0
        var modal = ""
        var orientation = 0
        var screen = CGSize.zero
        /// The biggest GL or self-drawn surface the grid was laid over, which
        /// is where the words in the screenshot are taken to be buttons.
        weak var drawn: UIView?
        weak var drawnWindow: UIWindow?
        /// The web views that can be pressed, for addLinks.
        var pages: [(WKWebView, UIWindow)] = []
    }

    // MARK: - Starting

    static var requested: String? { ProcessInfo.processInfo.environment["IOS32_CRAWL"] }
    private static var current: GuestCrawler?

    /// How long a launch is given to say it is over before the walk begins
    /// without that word: for an app whose launch never returns. The first
    /// walk (LauncherModel's autolaunch) and a restarted one wait the same.
    static let launchFallback: TimeInterval = 45

    /// Called by the autolaunch once the attempt to start `app` is over,
    /// whether or not it got as far as running.
    /// Once per process: the autolaunch starts it when the app is up, and
    /// again after a while for an app that never says it is (see
    /// LauncherModel's autolaunch), and whichever comes first is the walk.
    static func start(model: LauncherModel, app: Ios32AppEntry, spec: String) {
        guard current == nil else { return }
        let crawler = GuestCrawler(model: model, app: app, config: Config(spec))
        current = crawler
        Task { @MainActor in await crawler.run() }
    }

    private weak var model: LauncherModel?
    private let app: Ios32AppEntry
    private let config: Config
    private let out: URL
    private var rng: UInt64
    private var began = Date()
    private var step = 0
    private var restartsLeft: Int
    private var shotsWanted = true
    private var shotsMissed = 0
    private var shotsAnswered = 0
    /// What has been pressed on each screen, by the screen's key.
    private var tried: [String: Set<String>] = [:]
    /// Where on each screen a word read off its picture, or a point on a drawn
    /// surface, has been pressed. The reading of one word changes from
    /// picture to picture -- one logo came back ten different ways, and the
    /// walk pressed it eleven times -- so a word is the one already pressed
    /// when it is read where that one was. See pressedByPlace.
    private var wordsPressed: [String: [CGPoint]] = [:]
    /// And where one has been pressed twice over. See chooseTwice.
    private var pressedTwice: [String: [CGPoint]] = [:]
    /// The screens that changed by themselves while their picture was being
    /// taken, by the screen's key, with the words read off that picture: such
    /// a screen is pressed without waiting for a picture the next time.
    private var fleeting: [String: [(CGPoint, String)]] = [:]

    /// The kinds that are a place on a drawn surface rather than a view of
    /// their own: what they name is where the tap lands.
    private static func pressedByPlace(_ k: Kind) -> Bool {
        k == .text || k == .custom || k == .gl || k == .under || k == .fine
    }
    private var visits: [String: Int] = [:]
    private var backs: [String: Int] = [:]

    /// Which press led from which screen to which, for a walk that has pressed
    /// everything where it stands to go back to a screen it left with parts of
    /// it not pressed yet.
    ///
    /// Without it a walk was over there. A title has one button, and the way
    /// back from the board it opens is the board's second: nearly six in ten of the
    /// walks that ended for want of anything to press stood one press away from
    /// a screen that had some.
    struct Ways {
        /// By screen, and by what was pressed on it: where that led last.
        private(set) var leads: [String: [String: String]] = [:]
        /// How much on each screen had not been pressed when it was last seen.
        private(set) var left: [String: Int] = [:]
        private var pressed: (part: String, screen: String)?

        mutating func see(_ count: Int, on screen: String) { left[screen] = count }

        mutating func press(_ part: String, on screen: String) {
            pressed = (part, screen)
            left[screen] = max(0, (left[screen] ?? 0) - 1)
        }

        /// The first screen seen after a press. One that led elsewhere the last
        /// time leads here now, so no way is followed twice to a place it does
        /// not come to.
        mutating func arrive(at screen: String) {
            guard let from = pressed else { return }
            pressed = nil
            leads[from.screen, default: [:]][from.part] = screen
        }

        /// The app was started again: what comes next is no press's doing.
        mutating func startOver() { pressed = nil }

        /// Which of `parts` to press on `screen` for the nearest screen with
        /// something left, by the presses it takes; nil when none leads to one.
        /// A screen that was given up on is gone through but not gone to.
        func on(from screen: String, by parts: [String], givenUp: Set<String>) -> Int? {
            var seen: Set<String> = []
            var front = parts.enumerated().compactMap { at, part in
                leads[screen]?[part].map { (screen: $0, by: at) }
            }
            while !front.isEmpty {
                front = front.filter { seen.insert($0.screen).inserted }
                if let there = front.first(where: { (left[$0.screen] ?? 0) > 0 && !givenUp.contains($0.screen) }) {
                    return there.by
                }
                front = front.flatMap { here in
                    (leads[here.screen] ?? [:]).values.map { (screen: $0, by: here.by) }
                }
            }
            return nil
        }
    }
    private var ways = Ways()
    private var exhausted: Set<String> = []
    /// Pictures seen per tree, so a GL screen that is the same picture with a
    /// little animation in it is the same screen. See stateKey.
    private var pictures: [String: [Picture]] = [:]

    /// What the driver says of a screenshot: its difference hash and, from a
    /// driver that sends it, the 9x8 grid of brightness the hash was made
    /// from -- both of where the guest drew, not of the whole screen.
    struct Picture {
        let hash: UInt64
        let grid: [UInt8]?

        /// Each cell of the grid is a byte, two hex digits.
        init?(hash: Substring, grid: Substring?) {
            guard let h = UInt64(hash, radix: 16) else { return nil }
            self.hash = h
            var cells: [UInt8] = []
            if let grid, grid.count == 144 {
                var at = grid.startIndex
                while at < grid.endIndex, let byte = UInt8(grid[at..<grid.index(at, offsetBy: 2)], radix: 16) {
                    cells.append(byte)
                    at = grid.index(at, offsetBy: 2)
                }
            }
            self.grid = cells.count == 72 ? cells : nil
        }

        /// The same screen with something moving on it: cells a mean of 14
        /// levels apart or less, or, without grids, hashes within 10 bits.
        ///
        /// Measured over three crawls' GL screens, against pairs the words
        /// read off them call different (nothing in common) or the same (all
        /// in common): hashes within 10 bits of the whole screen put 16% of
        /// the different pairs together; cells 14 apart of where the guest
        /// drew, 8%, for 7% of the same pairs apart rather than 4%. The hash
        /// of only where the guest drew, within 10 bits, put 7% together but
        /// 10% apart -- and 57 screens out of a guest's 60 looks, its dark
        /// field flipping bits wherever two cells were nearly alike.
        func alike(_ other: Picture) -> Bool {
            if let a = grid, let b = other.grid {
                return a.indices.reduce(0) { $0 + abs(Int(a[$1]) - Int(b[$1])) } <= 14 * a.count
            }
            return (hash ^ other.hash).nonzeroBitCount <= 10
        }
    }
    private var lastKey = ""
    private var unchanged = 0
    private var stopping = false
    private var notFrontSince: Date?
    private var leaving: NSObjectProtocol?
    /// The text inputs the walk has already typed into, so a field whose text
    /// changes the screen's key is not typed into again on the next step.
    private var typedInto: Set<ObjectIdentifier> = []
    /// When each screen was first seen, for `dwell`.
    private var firstSeen: [String: Date] = [:]

    private func young(_ key: String) -> Bool {
        guard let since = firstSeen[key] else { return false }
        return Date().timeIntervalSince(since) < config.dwell
    }

    /// Whether a drawn screen is all the walk has found so far, or all but one:
    /// `stuck` presses that change nothing give up on a screen to try another,
    /// and there is none. Its places are then pressed to the last of the close
    /// grid, which is where a small button is. Given up on as any other, a
    /// game's title screen had its coarse grid pressed and the app was started
    /// again to the same screen, already exhausted.
    ///
    /// So are they on every screen once the walk is at its end with steps left:
    /// see `turnsBack`.
    private func allThereIsToPress(_ snap: Snapshot) -> Bool {
        turnedBack || visits.count < 3 && snap.glShare >= 0.5
    }

    /// Whether a walk that is about to end for want of anything to press goes
    /// back to what it passed over, once: the screens it gave up on after
    /// `stuck` presses are pressed to the last. For one that has found few
    /// screens. A naval game's menu has its words under the buttons they name:
    /// a walk that had come to it by a question pressed the words and the wide
    /// grid between the buttons, and ended with a third of its steps unused.
    private func turnsBack() -> Bool {
        guard !turnedBack, visits.count < 6, !exhausted.isEmpty else { return false }
        turnedBack = true
        exhausted = []
        return true
    }
    private var turnedBack = false

    private init(model: LauncherModel, app: Ios32AppEntry, config: Config) {
        self.model = model
        self.app = app
        self.config = config
        self.rng = config.seed &* 0x9E37_79B9_7F4A_7C15 | 1
        self.restartsLeft = config.restarts
        let documents = FileManager.default.urls(for: .documentDirectory,
                                                 in: .userDomainMask)[0]
        out = documents.appendingPathComponent("crawl", isDirectory: true)
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
    }

    // MARK: - The walk

    private func run() async {
        // A press that takes the walk out of the app and never comes through
        // the guest's openURL:, so nothing refuses it: a link in a text view
        // that UIKit hands to Safari itself, directions handed to Maps. Said
        // while there is still time to say it -- a simulator app in the
        // background is suspended a few seconds later, the walk with it -- and
        // the driver brings it back.
        leaving = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                NSLog("ios32: crawl: the launcher went to the background after step \(self.step)")
                self.emit(["event": "left", "step": self.step])
            }
        }
        let missing = Ios32CrawlTouch.missingPieces()
        emit(["event": "start", "app": app.identifier, "title": app.title,
              "config": config.asJSON, "touch": missing.isEmpty ? "real" : "semantic",
              "missing": missing])
        NSLog("ios32: crawl: \(app.identifier), touches \(missing.isEmpty ? "real" : "semantic only: " + missing.joined(separator: ", "))")
        guard alive else { return await ended("did-not-launch") }
        await pause(config.boot)
        began = Date()
        while true {
            guard alive else { return await ended("session-ended") }
            if step >= config.steps { return await finish("steps") }
            if Date().timeIntervalSince(began) > config.seconds { return await finish("time") }
            // The simulator is shared: when something else is in front, a
            // screenshot is of that and a press of ours lands on nothing.
            //
            // Not for ever, though. A system dialogue -- the Apple Account
            // sign-in that a store SDK's request brings up -- stays in front
            // until a person answers it, and the second pilot spent the whole
            // budget of fifteen apps in a row waiting for it. Half a minute,
            // and the walk ends saying why; the driver stops the run there.
            if UIApplication.shared.applicationState != .active {
                let since = notFrontSince ?? Date()
                if notFrontSince == nil {
                    notFrontSince = since
                    emit(["event": "note", "text": "the launcher is not in front; waiting"])
                }
                if Date().timeIntervalSince(since) > 30 { return await finish("not-in-front") }
                await pause(2)
                continue
            }
            notFrontSince = nil
            await settle()
            guard alive else { return await ended("session-ended") }

            var snap = snapshot()
            await addLinks(to: &snap)
            // A screen that went away by itself while its picture was being
            // taken is pressed without waiting for another: the words read off
            // its first picture are its words, and a screen that is not mostly
            // GL is known by its tree alone. See stillThere.
            let kept = snap.glShare < 0.5 ? fleeting[stateKey(snap, picture: nil)] : nil
            var shot: (Picture?, [(CGPoint, String)]) = (nil, kept ?? [])
            if kept == nil { shot = await screenshot(snap) }
            let (picture, seen) = shot
            let read = addWords(seen, to: &snap)
            let key = stateKey(snap, picture: picture)
            let fresh = visits[key] == nil
            if fresh { firstSeen[key] = Date() }
            visits[key, default: 0] += 1
            ways.arrive(at: key)
            unchanged = key == lastKey ? unchanged + 1 : 0
            lastKey = key
            if unchanged >= config.stuck && !young(key) && !allThereIsToPress(snap) {
                exhausted.insert(key)
            }
            emit(["event": "state", "step": step, "key": key, "new": fresh,
                  "controllers": snap.controllers, "modal": snap.modal,
                  "texts": Array(snap.texts.prefix(30)),
                  "candidates": snap.candidates.count,
                  "kinds": Dictionary(grouping: snap.candidates, by: { $0.kind.rawValue })
                      .mapValues(\.count),
                  "words": read, "pictured": kept == nil,
                  "gl": snap.glShare, "frames": Ios32Runtime.framesPresented(),
                  "orientation": snap.orientation,
                  "screen": [Double(snap.screen.width), Double(snap.screen.height)]])

            // A text input with the keyboard up is a question the screen is
            // asking, and nothing the walk could press answers it: a player
            // name, a profile. A name is typed and the input is told the return
            // key was pressed -- once per input.
            if let input = textInput(), !typedInto.contains(ObjectIdentifier(input)) {
                typedInto.insert(ObjectIdentifier(input))
                let via = typeName(into: input)
                emit(["event": "press", "step": step, "key": key, "kind": "text",
                      "label": "ios32", "class": NSStringFromClass(type(of: input)),
                      "via": via, "back": false, "point": [0.0, 0.0]])
                NSLog("ios32: crawl: step \(step) text 「ios32」 \(NSStringFromClass(type(of: input))) via \(via)")
                step += 1
                continue
            }
            var twice = false
            var pick = choose(snap, key)
            if pick == nil, !young(key) {
                pick = chooseTwice(snap, key)
                twice = pick != nil
            }
            guard let pick else {
                // A screen that has been up for less than `dwell` seconds is
                // given the rest of them before the app is started again: a
                // press that changes nothing on a loading screen is not news.
                // A first start can unpack for over a minute behind a spinner,
                // and the walk would press six times, restart the app, and
                // press six more.
                if young(key) {
                    await pause(2)
                    continue
                }
                if restartsLeft > 0, await restart() { continue }
                if turnsBack() { continue }
                return await finish("exhausted")
            }
            // The screen was read before its picture was taken, and the
            // picture can take seconds; what was read is not always there by
            // then. A guest that hides its toolbars a few seconds after showing
            // them has hidden them before a slow picture comes back, and the
            // press meant for a toolbar button lands on the page under it.
            // Such a screen is not pressed this time, and when it comes back it
            // is pressed as soon as it holds still -- once: a pick that has
            // gone from a screen pressed without a picture is pressed anyway.
            if fleeting[key] == nil, !stillThere(pick) {
                fleeting[key] = seen
                emit(["event": "note", "step": step, "key": key,
                      "text": "the screen changed while its picture was taken; not pressed, "
                          + "and pressed without waiting for a picture when it comes back"])
                NSLog("ios32: crawl: step \(step) \(pick.kind.rawValue) 「\(pick.label)」 \(pick.cls) is gone from where it was read; the screen changed while its picture was taken")
                continue
            }
            tried[key, default: []].insert(pick.key)
            ways.press(pick.key, on: key)
            if Self.pressedByPlace(pick.kind) {
                wordsPressed[key, default: []].append(pick.point)
            }
            if pick.back { backs[key, default: 0] += 1 }
            var via = await press(pick)
            if twice {
                pressedTwice[key, default: []].append(pick.point)
                await pause(0.6)
                if stillThere(pick) { via += ", " + (await press(pick)) }
            }
            emit(["event": "press", "step": step, "key": key, "kind": pick.kind.rawValue,
                  "label": pick.label, "class": pick.cls, "via": via, "back": pick.back,
                  "point": [Double(pick.point.x), Double(pick.point.y)]])
            NSLog("ios32: crawl: step \(step) \(pick.kind.rawValue) 「\(pick.label)」 \(pick.cls) at \(Int(pick.point.x)),\(Int(pick.point.y)) via \(via)")
            step += 1
        }
    }

    private var alive: Bool {
        guard let model, !stopping else { return false }
        return model.running != nil && Ios32Runtime.isRunning()
    }

    /// Waits for the screen to hold still: the same tree for `settle` seconds,
    /// or `patience` seconds whatever it is doing. A GL game never holds still
    /// in pixels, which is why this reads the tree and not the picture.
    ///
    /// And then for the guest's animations to end, for at most `motion`
    /// seconds more (and within `patience`). The tree is the model's, which is
    /// where an animation puts things from its first frame, so a view sliding
    /// in reads as still the whole time it slides; and a touch made while it
    /// slides is not one the guest takes: UIKit hands no touches to a view an
    /// animation without .allowUserInteraction is moving. A guest can begin two
    /// animations, of 1.5 and 3 seconds, when its board is tapped; the walk's
    /// next press came 2.5 seconds after the tap, on a button in the page the
    /// second was bringing in, and did nothing. The walk took the button for
    /// one that changes nothing, went on into a video page it could not leave
    /// and ran out of presses there, where a press after the animation had
    /// opened the page the button was for. See animating().
    private func settle() async {
        let start = Date()
        var last = snapshot(candidates: false).tree
        var since = Date()
        var stillAt: Date?
        while Date().timeIntervalSince(start) < config.patience {
            await pause(0.25)
            guard alive else { return }
            let now = snapshot(candidates: false).tree
            if now != last {
                last = now
                since = Date()
                stillAt = nil
            } else if Date().timeIntervalSince(since) >= config.settle {
                let still = stillAt ?? Date()
                stillAt = still
                guard animating() else { return }
                if Date().timeIntervalSince(still) >= config.motion {
                    emit(["event": "note", "step": step,
                          "text": "the guest's animations still running \(config.motion) s after "
                              + "the screen held still; pressed anyway"])
                    return
                }
            }
        }
    }

    /// Whether a layer in the guest's windows is in the middle of an animation
    /// that ends by itself: begun, not yet over, shorter than ten seconds and
    /// not repeating. A spinner repeats for ever and a progress bar can run for
    /// a minute, and neither is a screen still arriving. An animation left on
    /// its layer after it ended (not removed on completion, filling forwards)
    /// is over once its time has gone by. One not yet committed has no begin
    /// time and is counted as running. Reads only, as the walk does.
    private func animating() -> Bool {
        let now = CACurrentMediaTime()
        var layers: [CALayer] = windows().map(\.layer)
        var looked = 0
        while let layer = layers.popLast(), looked < 20_000 {
            looked += 1
            for key in layer.animationKeys() ?? [] {
                guard let a = layer.animation(forKey: key) else { continue }
                if a.repeatCount > 1 || a.repeatDuration > 0 { continue }
                let once = a.duration > 0 ? a.duration : 0.25
                let speed = a.speed > 0 ? Double(a.speed) : 1
                let length = once * (a.autoreverses ? 2 : 1) / speed
                if length >= 10 { continue }
                if a.beginTime == 0 { return true }
                if layer.convertTime(now, from: nil) < a.beginTime + length { return true }
            }
            layers.append(contentsOf: layer.sublayers ?? [])
        }
        return false
    }

    /// The screen's identity: the tree, and for a screen that is mostly GL the
    /// picture as well, because a GL menu and the GL game behind it are the
    /// same tree. Two pictures alike are the same screen with something
    /// moving on it; see Picture.alike.
    ///
    /// Named by the hash of the first picture of the screen, and by its place
    /// among the screens of the tree as well when another has that hash: two
    /// pictures can share a hash and not be alike -- one brighter, the same
    /// shapes -- and one key for both would be one screen's presses for two.
    private func stateKey(_ snap: Snapshot, picture: Picture?) -> String {
        let tree = fnv(snap.tree + "|" + snap.controllers.joined(separator: ">") + "|" + snap.modal)
        guard snap.glShare >= 0.5, let picture else { return tree }
        var known = pictures[tree] ?? []
        let at: Int
        if let seen = known.firstIndex(where: { $0.alike(picture) }) {
            at = seen
        } else {
            known.append(picture)
            pictures[tree] = known
            at = known.count - 1
        }
        let first = known[at]
        let shared = known[..<at].contains { $0.hash == first.hash }
        return tree + "/" + String(first.hash, radix: 16) + (shared ? "." + String(at) : "")
    }

    /// Something not yet pressed on this screen, best kind first; or a way back
    /// once everything here has been; or what led to a screen that has something
    /// left; or nothing, and the caller restarts.
    private func choose(_ snap: Snapshot, _ key: String) -> Candidate? {
        let done = tried[key] ?? []
        let pressedAt = wordsPressed[key] ?? []
        // A word or a grid point within a few points of one already pressed
        // here is that press again: a tap at one place reaches the same view
        // whichever candidate offered it. One GL view can be offered as a grid
        // three times -- as a view that reads its own touches, as a GL surface,
        // and as the GL surface's container -- and the walk then presses the
        // same six points over, three keys for each.
        func pressedNear(_ c: Candidate) -> Bool {
            guard Self.pressedByPlace(c.kind) else { return false }
            return pressedAt.contains { hypot($0.x - c.point.x, $0.y - c.point.y) < 12 }
        }
        if !exhausted.contains(key) {
            let open = snap.candidates.filter {
                !done.contains($0.key) && !Self.dangerous($0.label) && !pressedNear($0)
            }
            ways.see(open.count, on: key)
            if let best = open.map(\.kind.rank).min() {
                let grid = open.filter { $0.kind == .custom || $0.kind == .gl }
                let tier = best == Kind.text.rank && !grid.isEmpty && Self.gridIsDue(done)
                    ? grid : open.filter { $0.kind.rank == best }
                // Forward before back on a screen's first visit: a "Cancel"
                // that is tried first leaves the dialogue without having seen
                // what is behind its other button.
                let forward = tier.filter { !$0.back }
                let pool = forward.isEmpty ? tier : forward
                return pool[Int(next() % UInt64(pool.count))]
            }
            // An alert in front is answered again rather than waited on. Its
            // buttons are the only way past it, and the same alert coming back
            // later is the same screen with its buttons already pressed:
            // the "Okay" after each purchase a store cannot make. Waited on,
            // the walk sits in front of it for its dwell and ends as exhausted
            // with the rest of the store unseen. An alert that does not go away
            // keeps the key, and `stuck` presses later the screen is exhausted
            // all the same.
            let answers = snap.candidates.filter { $0.kind == .alert && !Self.dangerous($0.label) }
            if !answers.isEmpty {
                return answers[Int(next() % UInt64(answers.count))]
            }
        }
        if (backs[key] ?? 0) < 3, let back = snap.candidates.first(where: { $0.back }) {
            return back
        }
        return ways.on(from: key, by: snap.candidates.map(\.key), givenUp: exhausted)
            .map { snap.candidates[$0] }
    }

    /// Whether a point of the grid is pressed next on a screen that still has
    /// words to press: after eight words, for each word more.
    ///
    /// The words of some screens never end. A menu over a ground of its own
    /// drifting name offered another piece of it for every one pressed, and a
    /// score that counts is a new word each time: one walk in twenty pressed
    /// words and nothing else until it was over, and a menu that is moved by a
    /// pad drawn beside it was never answered.
    private static func gridIsDue(_ done: Set<String>) -> Bool {
        func pressed(_ kinds: Kind...) -> Int {
            done.count { key in kinds.contains { key.hasPrefix($0.rawValue + "|") } }
        }
        return pressed(.custom, .gl) < pressed(.text) - 7
    }

    /// A place on a drawn screen to press twice over, once each place on it has
    /// been pressed and none led anywhere: words first, four to a screen.
    ///
    /// A menu a game draws itself often takes the first touch as a choice and
    /// the second, on what is chosen, as the answer. Pressing every place once
    /// moves such a menu's frame from item to item and never answers it: a
    /// role-playing game stood at its choice of language for a whole walk.
    private func chooseTwice(_ snap: Snapshot, _ key: String) -> Candidate? {
        let done = pressedTwice[key] ?? []
        guard done.count < 4 else { return nil }
        return snap.candidates.filter { c in
            Self.pressedByPlace(c.kind) && !Self.dangerous(c.label)
                && !done.contains { hypot($0.x - c.point.x, $0.y - c.point.y) < 12 }
        }.min { $0.kind.rank < $1.kind.rank }
    }

    /// Starts the app again, for a walk that has pressed everything it can
    /// reach from where it is and has no way back.
    private func restart() async -> Bool {
        guard let model, model.running != nil else { return false }
        restartsLeft -= 1
        emit(["event": "restart", "step": step])
        NSLog("ios32: crawl: starting \(app.identifier) again")
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            model.stop(then: { done.resume() })
        }
        // The launch's completion, or the wait the first walk had when that
        // never comes: an app whose launch is its main loop -- an engine that
        // turns the run loop itself from inside
        // -applicationDidFinishLaunching: -- does not return from the launch
        // until its session ends, and the first walk of such an app was begun
        // by LauncherModel's fallback and not by the completion. Waiting here
        // for the completion alone left the second walk waiting for the end
        // of the session it was meant to walk. The completion still runs at
        // that end, so whichever comes first resumes and the other finds it
        // done.
        let app = self.app
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            var resumed = false
            let once = {
                guard !resumed else { return }
                resumed = true
                done.resume()
            }
            model.launch(app, then: once)
            DispatchQueue.main.asyncAfter(deadline: .now() + GuestCrawler.launchFallback) {
                [weak model] in
                guard !resumed else { return }
                // Only for the app that is still the one running; a launch
                // that failed or was stopped is the completion's to report.
                guard let model, model.running === app, Ios32Runtime.isRunning() else { return }
                once()
            }
        }
        guard alive else { return false }
        emit(["event": "restarted", "step": step])
        lastKey = ""
        unchanged = 0
        ways.startOver()
        await pause(config.boot)
        return true
    }

    /// The walk's own end: say so, then stop the session the way the back
    /// button does, which is a teardown worth having exercised too.
    private func finish(_ reason: String) async {
        stopping = true
        summary(reason)
        guard let model, model.running != nil else { return wrote(["event": "stopped"]) }
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            model.stop(then: { done.resume() })
        }
        wrote(["event": "stopped"])
    }

    /// The session's end, when it was not ours: a crash, an exit, a launch
    /// that never got there. The launcher puts its explanation up after the
    /// pop, so it is waited for.
    private func ended(_ reason: String) async {
        stopping = true
        var said = model?.message
        for _ in 0..<20 where said == nil {
            await pause(0.25)
            said = model?.message
        }
        summary(reason, extra: ["message": [said?.title ?? "", said?.message ?? ""]])
        wrote(["event": "stopped"])
    }

    private func summary(_ reason: String, extra: [String: Any] = [:]) {
        var line: [String: Any] = ["event": "ended", "reason": reason, "steps": step,
                                   "screens": visits.count,
                                   "seconds": Date().timeIntervalSince(began)]
        line.merge(extra) { $1 }
        emit(line)
        NSLog("ios32: crawl: ended (\(reason)) after \(step) presses on \(visits.count) screens")
    }

    // MARK: - Pressing

    /// Whether what `c` was read from is still where it was read: in its
    /// window, shown, taking touches all the way up, and under the point -- the
    /// conditions the walk read it under. Reads only, as the walk does.
    /// Something with no view of its own (an alert's button, the outside of a
    /// popover) is taken as there.
    private func stillThere(_ c: Candidate) -> Bool {
        guard let w = c.window, windows().contains(where: { $0 === w }) else { return false }
        guard let v = c.view else { return true }
        var up: UIView? = v
        while let u = up, u !== w {
            if u.isHidden || u.alpha <= 0.01 || !u.isUserInteractionEnabled { return false }
            up = u.superview
        }
        return up === w && v.convert(v.bounds, to: w).contains(c.point)
    }

    /// A real touch where there can be one, and the public half of what a touch
    /// would have done where there cannot: a control's actions, a table's
    /// selection, an alert's handler. Answers how it was done.
    private func press(_ c: Candidate) async -> String {
        guard let window = c.window else { return "gone" }
        if Ios32CrawlTouch.missingPieces().isEmpty, c.point != .zero {
            let made: Bool = await withCheckedContinuation { done in
                let ok = Ios32CrawlTouch.tap(at: c.point, in: window, hold: 0.08) {
                    done.resume(returning: true)
                }
                if !ok { done.resume(returning: false) }
            }
            if made { return "touch" }
        }
        switch c.kind {
        case .control:
            guard let control = c.view as? UIControl else { return "gone" }
            control.sendActions(for: .touchUpInside)
            return "actions"
        case .cell:
            guard let cell = c.view as? UITableViewCell,
                  let table = Self.ancestor(of: cell, UITableView.self),
                  let path = table.indexPath(for: cell),
                  let delegate = table.delegate as? NSObject else { return "unpressable" }
            let selector = NSSelectorFromString("tableView:didSelectRowAtIndexPath:")
            guard delegate.responds(to: selector) else { return "unpressable" }
            table.selectRow(at: path, animated: false, scrollPosition: .none)
            _ = delegate.perform(selector, with: table, with: path)
            return "selection"
        case .alert:
            guard let alert = c.alert, c.actionIndex < alert.actions.count else { return "gone" }
            let action = alert.actions[c.actionIndex]
            // The handler is UIAlertAction's own, read the way KIF reads it.
            guard action.responds(to: NSSelectorFromString("handler")),
                  let handler = action.value(forKey: "handler") else { return "unpressable" }
            typealias Handler = @convention(block) (UIAlertAction) -> Void
            let block = unsafeBitCast(handler as AnyObject, to: Handler.self)
            alert.dismiss(animated: false) { block(action) }
            return "handler"
        case .link, .gesture, .text, .custom, .gl, .under, .fine:
            return "unpressable"
        }
    }

    /// The first responder in the guest's windows, when it takes typed text.
    ///
    /// Which is one that conforms to UIKeyInput, as a keyboard is only given
    /// to such a responder -- not any that answers -insertText:. The method's
    /// name is older than the protocol: a note-taking app built with the 3.1
    /// SDK has a scroll view with an -insertText: of its own that takes one of
    /// the app's objects, a stroke of handwriting, and no keyboard of its day
    /// ever sent it a string. Typed into, it filed the two strings among its
    /// strokes and raised on everything that read them afterwards. A class of
    /// the guest's that declares UIKeyInput or UITextInput conforms here as
    /// it did there: the bridge gives a guest class the protocols it declares
    /// (ObjCBridge::addGuestProtocols).
    ///
    /// Not a password's field, nor the name's beside one, not one on a page that
    /// speaks of an account, and not a field of a web page: what such a page asks
    /// for is most often a sign-in at a service on the network, and the return key
    /// sends it. See `asksForASignIn`.
    private func textInput() -> UIResponder? {
        func find(_ v: UIView) -> UIResponder? {
            if v.isFirstResponder { return v }
            for sub in v.subviews { if let r = find(sub) { return r } }
            return nil
        }
        for w in windows() {
            guard let r = find(w) else { continue }
            return r.conforms(to: UIKeyInput.self) && !Self.asksForASignIn(r) &&
                r.responds(to: #selector(UIKeyInput.insertText(_:))) ? r : nil
        }
        return nil
    }

    /// Whether what a first responder is typed is a password, a name that goes
    /// with one, or goes to a web page: it hides its text, a field shown in the
    /// same window does, or it is inside a web view. Or its page asks for it in a
    /// word of `account`: a score network has its members' names and addresses
    /// each on a page alone. The page is its controller's view, or the window.
    private static func asksForASignIn(_ input: UIResponder) -> Bool {
        func hidesItsText(_ v: UIView) -> Bool {
            !v.isHidden && ((v as? UITextField)?.isSecureTextEntry == true || v.subviews.contains(where: hidesItsText))
        }
        func speaksOfAnAccount(_ v: UIView) -> Bool {
            let says = (v as? UILabel)?.text ?? (v as? UITextField)?.placeholder ?? ""
            return !v.isHidden && (account.firstMatch(in: says, range: NSRange(says.startIndex..., in: says)) != nil
                || v.subviews.contains(where: speaksOfAnAccount))
        }
        if let asks = input as? UITextInputTraits, asks.isSecureTextEntry == true || asks.keyboardType == .emailAddress {
            return true
        }
        var top = input as? UIView, page: UIView?
        while let v = top {
            if v is WKWebView { return true }
            if page == nil, v.next is UIViewController { page = v }
            guard let above = v.superview else { return hidesItsText(v) || speaksOfAnAccount(page ?? v) }
            top = above
        }
        return false
    }
    private static let account = try! NSRegularExpression(
        pattern: "e-?mail|メール|password|パスワード|account|アカウント|user ?name|ユーザー?名|gamer ?(name|tag)"
            + "|ゲーマー ?(ネーム|タグ)|sign ?(in|up)|サインイン|log ?in|ログイン|会員|登録",
        options: [.caseInsensitive])

    /// Types a name, then what the return key would have done: a text field's
    /// delegate is asked -textFieldShouldReturn: and the field's end-on-exit
    /// actions are sent, as the keyboard sends them; anything else that takes
    /// keys is given a newline, which is how its return key arrives.
    ///
    /// Key by key, each asked about first: -insertText: puts text in without a
    /// word to the delegate, and a game with its text view off the screen reads
    /// the name, and the return key that ends it, from the questions alone.
    private func typeName(into input: UIResponder) -> String {
        func key(_ s: String) {
            var goes = true
            if let v = input as? UITextView {
                goes = v.delegate?.textView?(v, shouldChangeTextIn: v.selectedRange, replacementText: s) ?? true
            } else if let f = input as? UITextField, let at = f.selectedTextRange {
                let from = f.offset(from: f.beginningOfDocument, to: at.start)
                let range = NSRange(location: from, length: f.offset(from: at.start, to: at.end))
                goes = f.delegate?.textField?(f, shouldChangeCharactersIn: range, replacementString: s) ?? true
            }
            if goes { _ = input.perform(#selector(UIKeyInput.insertText(_:)), with: s) }
        }
        for c in "ios32" { key(String(c)) }
        if let field = input as? UITextField {
            let returns = field.delegate?.textFieldShouldReturn?(field) ?? true
            if returns { field.sendActions(for: .editingDidEndOnExit) }
            return "typed and returned"
        }
        key("\n")
        return "typed and a newline"
    }

    // MARK: - Reading the screen

    /// The windows a guest's interface can be in: its own, and the bridge's
    /// dialogue window while something is up in it (see Ios32HostPresenter).
    private func windows() -> [UIWindow] {
        var all = Ios32Runtime.guestWindows().filter { !$0.isHidden && $0.alpha > 0.01 }
        for case let scene as UIWindowScene in UIApplication.shared.connectedScenes {
            for w in scene.windows where NSStringFromClass(type(of: w)) == "Ios32HostWindow"
                && !w.isHidden && w.rootViewController?.presentedViewController != nil {
                all.append(w)
            }
        }
        return all.sorted { $0.windowLevel.rawValue < $1.windowLevel.rawValue }
    }

    private func snapshot(candidates collect: Bool = true) -> Snapshot {
        var snap = Snapshot()
        let ws = windows()
        if let scene = ws.first?.windowScene {
            snap.orientation = scene.interfaceOrientation.rawValue
            snap.screen = scene.screen.bounds.size
        }
        // The topmost thing presented anywhere is modal: while it is up, only
        // what is inside it can be pressed.
        var modalRoot: UIView?
        var modalWindow: UIWindow?
        var modalShown: UIViewController?
        for w in ws {
            var vc = w.rootViewController
            var chain: [String] = []
            while let v = vc {
                chain.append(Self.name(of: v))
                if let nav = v as? UINavigationController, let top = nav.topViewController {
                    chain.append("nav[\(nav.viewControllers.count)]:" + Self.name(of: top))
                }
                if let tab = v as? UITabBarController {
                    chain.append("tab[\(tab.selectedIndex)]")
                }
                if let shown = v.presentedViewController, !shown.isBeingDismissed {
                    modalRoot = shown.view
                    modalWindow = w
                    modalShown = shown
                    snap.modal = Self.name(of: shown)
                    vc = shown
                } else {
                    vc = nil
                }
            }
            snap.controllers.append(contentsOf: chain)
        }

        // And whatever the guest put in front of the presentation, in the same
        // window: a subview of the window above the one the presented view is
        // in. UIKit delivers touches to those first, as a device did -- an
        // OpenFeint dashboard adds its own view to the key window over the
        // game's modal -- and the walk used to offer only what is under the
        // presented view, so the one thing on top could never be pressed.
        var aboveModal: [UIView] = []
        if let root = modalRoot, let w = modalWindow {
            var top: UIView = root
            while let up = top.superview, up !== w { top = up }
            if top.superview === w, let at = w.subviews.firstIndex(where: { $0 === top }) {
                aboveModal = Array(w.subviews[(at + 1)...])
            }
        }

        var tree = ""
        var nodes = 0
        var glArea = 0.0
        var area = 0.0
        for w in ws {
            area += Double(w.bounds.width * w.bounds.height)
            tree += "W" + Self.name(of: w) + ";"
            // With nothing presented everything is pressable; with something
            // presented, only what is under the presented view or in front of
            // it, and so in no window but the one it is in.
            walk(w, in: w, depth: 0, interactive: true, insideModal: modalRoot == nil,
                 modal: modalWindow === w ? modalRoot : nil,
                 above: modalWindow === w ? aboveModal : [], collect: collect,
                 snap: &snap, tree: &tree, nodes: &nodes, glArea: &glArea)
        }
        snap.tree = tree
        snap.glShare = area > 0 ? min(glArea / area, 1) : 0
        // A popover is closed by a tap outside it, as on the iPad it was made
        // for, and nothing inside it need be a way back: a page in one can be a
        // link and the bar UIKit puts at its top, both pressed, and the walk
        // sat out its dwell in front of it and started the app again. So the
        // tap outside is offered as its way back -- unless the guest has said
        // a tap there does nothing.
        if collect, let shown = modalShown, shown.modalPresentationStyle == .popover,
           !shown.isModalInPresentation, let w = shown.viewIfLoaded?.window ?? modalWindow,
           let at = Self.outside(shown.view, in: w) {
            snap.candidates.append(Candidate(
                key: "control|outside|\(snap.modal)", kind: .control, label: "outside the popover",
                cls: "popover", window: w, point: at, view: nil, back: true, alert: nil,
                actionIndex: 0))
        }
        if collect, let alert = Self.alert(in: modalRoot) {
            snap.candidates = alertButtons(alert, in: modalWindow)
        }
        return snap
    }

    private func walk(_ v: UIView, in w: UIWindow, depth: Int, interactive: Bool,
                      insideModal: Bool, modal: UIView?, above: [UIView] = [], collect: Bool,
                      snap: inout Snapshot, tree: inout String, nodes: inout Int,
                      glArea: inout Double) {
        guard nodes < 4000, depth < 60, !v.isHidden, v.alpha > 0.01 else { return }
        nodes += 1
        let cls = Self.name(of: v)
        tree += String(depth) + cls + ";"
        let inside = insideModal || v === modal || above.contains(where: { $0 === v })
        let pressable = interactive && v.isUserInteractionEnabled
        let frame = v.convert(v.bounds, to: w)
        let onScreen = frame.intersects(w.bounds) && frame.width >= 4 && frame.height >= 4

        if let text = Self.text(of: v), !text.isEmpty, snap.texts.count < 60 {
            snap.texts.append(text)
        }
        if Self.isGLSurface(v) {
            glArea += Double(frame.width * frame.height)
        }
        var descend = true
        if collect, inside, pressable, onScreen {
            // Presses land on the part of the view inside the window. A view
            // can be far bigger than the screen -- one was some 1e20 points
            // across -- and a centre or grid point off the screen is a press
            // on nothing; that far off, its key's Int(p.x / 8) traps.
            let seen = frame.intersection(w.bounds)
            let centre = CGPoint(x: seen.midX, y: seen.midY)
            func add(_ kind: Kind, _ label: String, at p: CGPoint, back: Bool = false) {
                if Self.isCovered(v, at: p, in: w) { return }
                // A label that is only a number is the control's value, not
                // its name: see isValueLabel.
                let named = Self.isValueLabel(label) ? "#" : label
                let key = "\(kind.rawValue)|\(cls)|\(named)|\(Int(p.x / 8)),\(Int(p.y / 8))"
                snap.candidates.append(Candidate(key: key, kind: kind, label: label,
                                                 cls: cls, window: w, point: p, view: v,
                                                 back: back, alert: nil, actionIndex: 0))
            }
            // Nothing on a GL surface, or on a view that reads its own
            // touches, says where its buttons are, so it is offered as a
            // grid: three across, and as many down as keep the cells about
            // square.
            func grid(_ kind: Kind) {
                let biggest = snap.drawn.map { d -> Double in
                    let f = d.bounds.size
                    return Double(f.width * f.height)
                } ?? 0
                if Double(frame.width * frame.height) > biggest {
                    snap.drawn = v
                    snap.drawnWindow = w
                }
                // The fine grid is five across, the middle column among them,
                // and no more than six down.
                let across = kind == .fine ? 5 : 3
                let down = kind == .fine
                    ? min(6, max(3, Int((seen.height / seen.width * 5).rounded())))
                    : max(2, Int((seen.height / seen.width * 3).rounded()))
                for j in 0..<down {
                    for i in 0..<across {
                        let p = CGPoint(x: seen.minX + seen.width * (Double(i) + 0.5) / Double(across),
                                        y: seen.minY + seen.height * (Double(j) + 0.5) / Double(down))
                        add(kind, "grid \(i),\(j)", at: p)
                    }
                }
            }
            if let pager = v as? UIPageControl {
                // A page control turns one page for a press on the side of
                // the current dot that leads on, and the screen behind it
                // keeps its shape, so it is the same screen to the walk.
                // Pressed once in the middle -- the trailing side only from the
                // first page -- a first-run pager leaves the walk sitting on
                // its second page with that press done. So it is offered once a
                // page, named by the page, at the last dot, which is the
                // leading-on side from every page but the last; the last has no
                // press to offer.
                let pages = pager.numberOfPages
                if pager.isEnabled, pages > 1, pager.currentPage + 1 < pages {
                    let dots = pager.size(forNumberOfPages: pages).width
                    let b = pager.bounds
                    let last = CGPoint(x: b.midX + dots / 2 - dots / CGFloat(2 * pages), y: b.midY)
                    add(.control, "page \(pager.currentPage + 1) of \(pages)",
                        at: pager.convert(last, to: w))
                }
                descend = false
            } else if let control = v as? UIControl {
                if control.isEnabled {
                    let label = Self.label(of: v)
                    add(.control, label, at: centre, back: Self.isBack(v, label: label, in: w))
                }
                // A control's own subviews are its picture and its title,
                // not more controls.
                descend = false
                Self.collectTexts(under: v, into: &snap.texts)
            } else if v is UITableViewCell || v is UICollectionViewCell {
                add(.cell, Self.label(of: v), at: centre)
            } else if v.gestureRecognizers?.contains(where: {
                $0.isEnabled && ($0 is UITapGestureRecognizer || $0 is UILongPressGestureRecognizer)
            }) == true {
                add(.gesture, Self.label(of: v), at: centre)
                // A big one whose taps the guest's own code answers is a
                // surface that draws its buttons and reads the tap's place
                // itself, as a view that reads its own touches does. A picker
                // that is a view with a tap recognizer over a scroll view of
                // CALayer cards is one: offered only as itself, it is named by
                // the first text inside it -- which can be a purchase button
                // far below the cards, never pressed -- and the walk has
                // nothing on the screen it opens on. By the recognizer's
                // action, not the view's class: today's UIKit puts recognizers
                // of its own on every window and table, the guest's subclasses
                // of them included.
                //
                // Or one that reads its own touches and has UIKit's
                // recognizers on it besides. A game whose window subclass
                // takes -touchesBegan: and draws the whole screen into one
                // picture comes here, as a window, and not to the arm below
                // that would have made it a grid: offered at its middle
                // alone, a question it asks was never answered, the yes and
                // the no being to either side. Narrower than "a guest class"
                // in the same way: the class has to have written the touch
                // methods itself.
                if seen.width * seen.height >= w.bounds.width * w.bounds.height / 4,
                   Self.guestAnswersTaps(on: v) || Self.handlesItsOwnTouches(type(of: v)) {
                    grid(.custom)
                }
            } else if Self.handlesItsOwnTouches(type(of: v)) || Self.controllerReadsTouches(of: v) {
                add(.custom, Self.label(of: v), at: centre)
                // A big one is a screen that draws its own buttons -- a menu
                // of image views under one view that reads the touches -- and
                // its middle is rarely one of them.
                if seen.width * seen.height >= w.bounds.width * w.bounds.height / 4 {
                    grid(.custom)
                }
            }
            if Self.isGLSurface(v) {
                grid(.gl)
                grid(.fine)
            }
            if let page = v as? WKWebView { snap.pages.append((page, w)) }
        }
        guard descend else { return }
        for sub in v.subviews {
            walk(sub, in: w, depth: depth + 1, interactive: pressable, insideModal: inside,
                 modal: modal, above: depth == 0 ? above : [], collect: collect, snap: &snap,
                 tree: &tree, nodes: &nodes, glArea: &glArea)
        }
    }

    /// An alert's buttons, by its actions, placed where their titles are drawn.
    private func alertButtons(_ alert: UIAlertController, in w: UIWindow?) -> [Candidate] {
        guard let w else { return [] }
        var labels: [(String, CGPoint)] = []
        func find(_ v: UIView) {
            if let l = v as? UILabel, let t = l.text, !t.isEmpty, !l.isHidden {
                let f = l.convert(l.bounds, to: w)
                labels.append((t, CGPoint(x: f.midX, y: f.midY)))
            }
            v.subviews.forEach(find)
        }
        find(alert.view)
        return alert.actions.enumerated().map { i, action in
            let title = action.title ?? ""
            let at = labels.last(where: { $0.0 == title })?.1 ?? .zero
            return Candidate(key: "alert|\(i)|\(title)", kind: .alert, label: title,
                             cls: "UIAlertAction", window: w, point: at, view: nil,
                             back: action.style == .cancel || Self.closes(title),
                             alert: alert, actionIndex: i)
        }
    }

    // MARK: - Small answers

    private static func name(of o: AnyObject) -> String {
        NSStringFromClass(type(of: o))
    }

    private static func text(of v: UIView) -> String? {
        if let l = v as? UILabel { return l.text }
        if let t = v as? UITextView { return t.text.map { String($0.prefix(40)) } }
        if let f = v as? UITextField { return f.text ?? f.placeholder }
        return nil
    }

    private static func collectTexts(under v: UIView, into texts: inout [String]) {
        for sub in v.subviews where texts.count < 60 {
            if let t = text(of: sub), !t.isEmpty { texts.append(t) }
            collectTexts(under: sub, into: &texts)
        }
    }

    private static func label(of v: UIView) -> String {
        if let b = v as? UIButton, let t = b.currentTitle, !t.isEmpty { return t }
        if let s = v as? UISegmentedControl, s.numberOfSegments > 0 {
            return (0..<s.numberOfSegments).compactMap { s.titleForSegment(at: $0) }
                .joined(separator: "/")
        }
        if let a = v.accessibilityLabel, !a.isEmpty { return a }
        var found = ""
        func look(_ u: UIView, _ depth: Int) {
            guard found.isEmpty, depth < 4 else { return }
            if let t = text(of: u), !t.isEmpty { found = t; return }
            u.subviews.forEach { look($0, depth + 1) }
        }
        look(v, 0)
        return String(found.prefix(40))
    }

    /// A guest class whose own code takes touches: one of the guest's own
    /// classes (registered as ios32_...) that answers -touchesBegan: or
    /// -touchesEnded: with something other than the host class it is built on.
    /// Introspection only -- nothing is sent.
    private static func handlesItsOwnTouches(_ cls: AnyClass) -> Bool {
        guestImplements(cls, #selector(UIResponder.touchesBegan(_:with:)))
            || guestImplements(cls, #selector(UIResponder.touchesEnded(_:with:)))
    }

    /// Whether one of the guest's own classes answers `selector` with code of
    /// its own rather than the host class's it is built on.
    private static func guestImplements(_ cls: AnyClass, _ selector: Selector) -> Bool {
        guard isGuestClass(cls) else { return false }
        var host: AnyClass? = cls
        while let h = host, isGuestClass(h) {
            host = class_getSuperclass(h)
        }
        guard let base = host else { return false }
        return class_getMethodImplementation(cls, selector)
            != class_getMethodImplementation(base, selector)
    }

    /// One of the guest's own classes, which the bridge registers as ios32_...
    private static func isGuestClass(_ cls: AnyClass) -> Bool {
        NSStringFromClass(cls).hasPrefix("ios32_")
    }

    /// Whether a tap on the view reaches the guest's own code: one of its tap
    /// or long-press recognizers has a target whose action the guest wrote.
    /// Read from the recognizer's target list -- UIGestureRecognizer's
    /// `_targets`, each a UIGestureRecognizerTarget with `_target` and
    /// `_action` -- and no, if those are not there.
    private static func guestAnswersTaps(on v: UIView) -> Bool {
        guard let list = class_getInstanceVariable(UIGestureRecognizer.self, "_targets") else {
            return false
        }
        for r in v.gestureRecognizers ?? [] where r.isEnabled
            && (r is UITapGestureRecognizer || r is UILongPressGestureRecognizer) {
            guard let targets = object_getIvar(r, list) as? NSArray else { continue }
            for case let entry as NSObject in targets {
                guard let kind = object_getClass(entry),
                      let to = class_getInstanceVariable(kind, "_target"),
                      let act = class_getInstanceVariable(kind, "_action"),
                      let target = object_getIvar(entry, to) as AnyObject?,
                      let targetClass = object_getClass(target) else { continue }
                let base = UnsafeRawPointer(Unmanaged.passUnretained(entry).toOpaque())
                guard let action = base.load(fromByteOffset: ivar_getOffset(act),
                                             as: Selector?.self) else { continue }
                if guestImplements(targetClass, action) { return true }
            }
        }
        return false
    }

    /// A controller's own view whose touches the controller reads: the view
    /// is a plain UIView, so nothing about its class says so, and the touches
    /// reach the controller's -touchesBegan: up the responder chain. A menu can
    /// be image layers under such a view, and the walk pressed its middle --
    /// between two buttons -- and had nothing else.
    private static func controllerReadsTouches(of v: UIView) -> Bool {
        guard let vc = v.next as? UIViewController, vc.viewIfLoaded === v else { return false }
        return handlesItsOwnTouches(type(of: vc))
    }

    /// A label that is a number and nothing else: what a stepper, a counter
    /// or a slider holds now, which every press changes. Kept in the key, each
    /// press made the same control a new one: a stepper read 8, 9, 10 ... 27
    /// and the walk spent twenty presses on it. Buttons that are numbers -- a
    /// keypad, a level grid -- still differ by where they are.
    private static func isValueLabel(_ s: String) -> Bool {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.contains(where: \.isNumber) && t.allSatisfy { $0.isNumber || "+-.,:/%".contains($0) }
    }

    /// Whether a touch at `p` goes to a view in front of the one `v` is in, and
    /// so never to `v`: a game can keep the pages of its controllers in the
    /// window under its GL view, and a walk that was offered their buttons spent
    /// thirty presses of forty on the picture in front of them. A view whose
    /// class answers for itself what it is touched by, the guest's or UIKit's,
    /// is not asked and covers nothing.
    private static func isCovered(_ v: UIView, at p: CGPoint, in w: UIWindow) -> Bool {
        let own = [#selector(UIView.hitTest(_:with:)), #selector(UIView.point(inside:with:))]
        func takes(_ f: UIView) -> Bool {
            !f.isHidden && f.alpha > 0.01 && f.isUserInteractionEnabled
                && f.convert(f.bounds, to: w).contains(p)
                && own.allSatisfy {
                    class_getMethodImplementation(type(of: f), $0)
                        == class_getMethodImplementation(UIView.self, $0)
                }
        }
        var below = v
        while below !== w, let around = below.superview {
            let subs = around.subviews
            if let at = subs.firstIndex(where: { $0 === below }), subs[(at + 1)...].contains(where: takes) {
                return true
            }
            below = around
        }
        return false
    }

    private static func isGLSurface(_ v: UIView) -> Bool {
        if let eagl = NSClassFromString("CAEAGLLayer"), v.layer.isKind(of: eagl) { return true }
        if v.layer is CAMetalLayer { return true }
        return v.layer.sublayers?.contains(where: { $0 is CAMetalLayer }) == true
    }

    private static func alert(in root: UIView?) -> UIAlertController? {
        guard let root else { return nil }
        var r: UIResponder? = root
        while let next = r {
            if let ac = next as? UIAlertController { return ac }
            r = next.next
        }
        return nil
    }

    private static func ancestor<T: UIView>(of v: UIView, _: T.Type) -> T? {
        var s = v.superview
        while let u = s {
            if let t = u as? T { return t }
            s = u.superview
        }
        return nil
    }

    /// A way back: the leading button of a navigation bar, or a title that
    /// closes something.
    private static func isBack(_ v: UIView, label: String, in w: UIWindow) -> Bool {
        if let bar = ancestor(of: v, UINavigationBar.self) {
            let f = v.convert(v.bounds, to: bar)
            if f.midX < bar.bounds.width / 3 { return true }
        }
        return closes(label)
    }

    /// Where a tap lands outside a popover: the middle of the widest margin
    /// between what it draws and the window's edge; nil when it leaves no
    /// margin a finger fits in -- a popover UIKit made a sheet or a full
    /// screen.
    private static func outside(_ content: UIView, in w: UIWindow) -> CGPoint? {
        let b = w.bounds
        // What it draws is its content and every view above the content up
        // to the container a presentation is put in, which covers the window:
        // the arrow and the rounded background are those views.
        var drawn = content.convert(content.bounds, to: w)
        var up = content.superview
        while let u = up, u !== w {
            let f = u.convert(u.bounds, to: w)
            if f.width * f.height >= b.width * b.height * 0.9 { break }
            drawn = drawn.union(f)
            up = u.superview
        }
        let margins: [(CGFloat, CGPoint)] = [
            (drawn.minX - b.minX, CGPoint(x: (b.minX + drawn.minX) / 2, y: b.midY)),
            (b.maxX - drawn.maxX, CGPoint(x: (drawn.maxX + b.maxX) / 2, y: b.midY)),
            (drawn.minY - b.minY, CGPoint(x: b.midX, y: (b.minY + drawn.minY) / 2)),
            (b.maxY - drawn.maxY, CGPoint(x: b.midX, y: (drawn.maxY + b.maxY) / 2)),
        ]
        guard let widest = margins.max(by: { $0.0 < $1.0 }), widest.0 >= 44 else { return nil }
        return widest.1
    }

    private static let closing = try! NSRegularExpression(
        pattern: "^(戻る|もどる|閉じる|とじる|キャンセル|完了|Back|Close|Cancel|Done|×|✕|X)$",
        options: [.caseInsensitive])
    private static let destructive = try! NSRegularExpression(
        pattern: "購入|課金|買う|buy|purchase|削除|delete|消去|erase|reset|リセット|初期化|退会|log ?out|ログアウト|サインアウト|sign ?out"
            // What reaches someone outside the simulator when the app's
            // server is still alive: an action sheet may offer to report a
            // post or to tweet it side by side with its bookmarks, and a
            // shop's app takes orders.
            + "|送信|投稿|報告|通報|シェア|共有|ツイート|つぶや|招待|応募|注文|予約|発注|電話"
            + "|send|post|report|share|tweet|invite|order|reserve|book now|call"
            // And a link beside a password's field, whose page has the service
            // write to somebody.
            + "|\\bforgot\\b|パスワードを?忘れ|^忘れた[?？]?$"
            // And a button that quits: an app of this era could have one, and
            // it calls exit(0), which ends the crawl rather than the screen.
            // Anchored, so 編集終了 and the like stay. 出る is how a game menu
            // can put its Exit into Japanese, beside 遊び for Play.
            + "|^(アプリを?|ゲームを?)?(終了(する)?|出る)$|^(quit|exit)( app| game)?$"
            // The other button of a terms-of-use alert does the same: its
            // app has nothing to show someone who did not agree. Anchored
            // too, since an invitation's Decline is the whole label as well
            // and passing it over leaves the alert its other answer.
            + "|^(decline|disagree|i disagree|do not agree|don'?t agree|同意しない|同意しません)$",
        options: [.caseInsensitive])

    private static func closes(_ s: String) -> Bool {
        closing.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil
    }

    /// Never pressed: what spends money a test account does not have, throws
    /// away the very data a later screen needs, or sends something to a
    /// person or a service outside the simulator.
    static func dangerous(_ s: String) -> Bool {
        destructive.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil
    }

    /// What a web page has to press, read by a script in a world of its own, so
    /// that nothing the page or the guest does to the page's is met: each link,
    /// and each thing with a click handler written on it, that is on the screen
    /// with nothing in front of it. Not what is in a form -- pressing that may
    /// send the form to somebody -- nor a link that leaves for the phone, the
    /// mail or a store. The point is the middle of its first box, in the page's
    /// own pixels: a link that runs over two lines has nothing in the middle.
    private static let linksOnPage = """
        (() => {
          const found = [];
          for (const e of document.querySelectorAll('a[href], area[href], [onclick], button')) {
            if (found.length >= 40 || e.closest('form')) continue;
            const href = e.getAttribute('href') || '';
            if (/^(tel|mailto|sms|facetime|itms[a-z-]*|maps):|\\/\\/(itunes|apps|phobos)\\.apple\\.com/i.test(href)) continue;
            const b = e.getClientRects()[0];
            if (!b || b.width < 4 || b.height < 4) continue;
            const x = b.left + b.width / 2, y = b.top + b.height / 2;
            const top = document.elementFromPoint(x, y);
            if (!top || !(e === top || e.contains(top) || top.contains(e))) continue;
            const img = e.querySelector('img');
            const says = (e.innerText || e.title || (img && img.alt) || href.split('/').pop() || e.id || '');
            found.push([x + window.scrollX, y + window.scrollY, says.trim().replace(/\\s+/g, ' ').slice(0, 40)]);
          }
          return [location.pathname + '|' + document.title, found];
        })()
        """

    /// The links of the web pages on the screen, as candidates, and each page's
    /// path and title as part of what the screen is: every page of a guest that
    /// is one web view is the same tree. A page that does not answer in two
    /// seconds has none.
    private func addLinks(to snap: inout Snapshot) async {
        for (page, w) in snap.pages {
            guard let answer = await Self.ask(page, Self.linksOnPage) as? [Any], answer.count == 2,
                  let name = answer[0] as? String, let links = answer[1] as? [[Any]] else { continue }
            snap.tree += "page:" + name + ";"
            let zoom = page.scrollView.zoomScale
            let seen = page.convert(page.bounds, to: w).intersection(w.bounds)
            for link in links {
                guard link.count == 3, let x = link[0] as? Double, let y = link[1] as? Double,
                      let label = link[2] as? String else { continue }
                let at = page.scrollView.convert(CGPoint(x: x * zoom, y: y * zoom), to: w)
                guard seen.contains(at) else { continue }
                snap.candidates.append(Candidate(
                    key: "link|\(label)|\(Int(at.x / 8)),\(Int(at.y / 8))", kind: .link, label: label,
                    cls: Self.name(of: page), window: w, point: at, view: page,
                    back: Self.closes(label), alert: nil, actionIndex: 0))
            }
        }
    }

    /// What a page answers a script with, or nil once it has had two seconds.
    private static func ask(_ page: WKWebView, _ script: String) async -> Any? {
        await withCheckedContinuation { done in
            var waiting = true
            func answer(_ value: Any?) {
                guard waiting else { return }
                waiting = false
                done.resume(returning: value)
            }
            page.evaluateJavaScript(script, in: nil, in: .defaultClient) { answer(try? $0.get()) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { answer(nil) }
        }
    }

    // MARK: - The driver

    /// The words the driver read, as candidates on the drawn surface: kept
    /// only where the point lands inside that view, which leaves out the
    /// launcher's own close button and anything drawn around the guest. The
    /// ones kept, for the log.
    ///
    /// Each is offered a second time a little lower, for a page whose picture
    /// and whose places to press were made apart: a score network's page has its
    /// two buttons painted 35 points of 768 above where it takes a touch for
    /// them, and a walk that pressed only the words never got past it.
    private func addWords(_ seen: [(CGPoint, String)], to snap: inout Snapshot) -> [String] {
        guard let view = snap.drawn, let w = snap.drawnWindow, let scene = w.windowScene,
              !seen.isEmpty else { return [] }
        var kept: [String] = []
        let cls = Self.name(of: view)
        let lower = view.convert(view.bounds, to: scene.screen.coordinateSpace).height * 0.045
        func offer(_ p: CGPoint, _ label: String, _ kind: Kind) -> Bool {
            let inWindow = scene.screen.coordinateSpace.convert(p, to: w)
            guard view.bounds.contains(w.convert(inWindow, to: view)) else { return false }
            let key = "\(kind.rawValue)|\(cls)|\(label)|\(Int(inWindow.x / 16)),\(Int(inWindow.y / 16))"
            snap.candidates.append(Candidate(key: key, kind: kind, label: label, cls: cls,
                                             window: w, point: inWindow, view: view,
                                             back: Self.closes(label), alert: nil,
                                             actionIndex: 0))
            return true
        }
        for (p, label) in seen where offer(p, label, .text) {
            kept.append(label)
            _ = offer(CGPoint(x: p.x, y: p.y + lower), label, .under)
        }
        return kept
    }

    /// How many screenshots have been asked for. Each request carries its own
    /// number and only the answer that names it is taken; see screenshot.
    private var shotsAsked = 0

    /// Asks the driver for a screenshot and waits for it, answering the
    /// picture's hash when the driver sends one. Two misses in a row before
    /// any answer and it stops asking: nobody is there, and a crawl without
    /// screenshots is still a crawl.
    ///
    /// A driver that has answered is there, and a miss from it is a slow
    /// answer: a guest busy on every core leaves the host little for the
    /// screenshot, the shrink and the reading of words, and two answers that
    /// came after eight seconds each ended the pictures of a GL game that had
    /// just finished loading -- its menus were all one screen to the walk from
    /// then on. So each miss waits longer the next time, up to four times the
    /// first wait, and only four in a row end the asking.
    ///
    /// The answer is matched by the request's own number, not by the step.
    /// The step stays the same while a young screen is waited on and across
    /// a restart, and the driver's answer to the last request is still in the
    /// file, so asking at the same step took that answer at once. After a
    /// restart that was the picture taken while the app was being closed:
    /// an app's first screen after its restart was keyed by the launcher's
    /// picture and offered the launcher's words as things to press, while the
    /// app's own title screen was up. Every other screen waited on was a
    /// request behind.
    ///
    /// The request says where the guest drew -- the drawn surface, in the
    /// scene's points -- and the picture the driver answers with is of that
    /// alone: see Picture.
    private func screenshot(_ snap: Snapshot) async -> (Picture?, [(CGPoint, String)]) {
        guard shotsWanted else { return (nil, []) }
        let ack = out.appendingPathComponent("ack")
        shotsAsked += 1
        let ticket = shotsAsked
        var asked: [String: Any] = [
            "event": "shot", "step": step, "shot": ticket, "orientation": snap.orientation,
            "screen": [Double(snap.screen.width), Double(snap.screen.height)]]
        if let view = snap.drawn, let scene = snap.drawnWindow?.windowScene {
            let f = view.convert(view.bounds, to: scene.screen.coordinateSpace)
            if f.width >= 1, f.height >= 1 {
                asked["content"] = [Double(f.minX), Double(f.minY), Double(f.width), Double(f.height)]
            }
        }
        emit(asked)
        let deadline = Date().addingTimeInterval(config.shot * Double(min(shotsMissed + 1, 4)))
        while Date() < deadline {
            if let said = try? String(contentsOf: ack, encoding: .utf8) {
                // "shot hash grid", then "text<TAB>x<TAB>y<TAB>word" for each
                // word the driver read, in the scene's points.
                let lines = said.split(separator: "\n", omittingEmptySubsequences: true)
                let parts = lines.first?.split(separator: " ") ?? []
                if let first = parts.first, Int(first) == ticket {
                    shotsMissed = 0
                    shotsAnswered += 1
                    var words: [(CGPoint, String)] = []
                    for line in lines.dropFirst() {
                        let f = line.split(separator: "\t", maxSplits: 3,
                                           omittingEmptySubsequences: false)
                        guard f.count == 4, f[0] == "text", let x = Double(f[1]),
                              let y = Double(f[2]) else { continue }
                        words.append((CGPoint(x: x, y: y), String(f[3])))
                    }
                    return (parts.count > 1 ? Picture(hash: parts[1], grid: parts.count > 2 ? parts[2] : nil) : nil,
                            words)
                }
            }
            await pause(0.1)
        }
        shotsMissed += 1
        if shotsAnswered == 0 ? shotsMissed >= 2 : shotsMissed >= 4 {
            shotsWanted = false
            emit(["event": "note", "text": shotsAnswered == 0
                ? "no screenshots: nobody answered twice"
                : "no screenshots: four in a row went unanswered"])
        } else if shotsAnswered > 0 {
            emit(["event": "note", "text": "a screenshot went unanswered; the next is given longer"])
        }
        return (nil, [])
    }

    private func emit(_ line: [String: Any]) {
        var line = line
        line["t"] = Date().timeIntervalSince1970
        guard JSONSerialization.isValidJSONObject(line),
              var data = try? JSONSerialization.data(withJSONObject: line) else { return }
        data.append(0x0A)
        let file = out.appendingPathComponent("crawl.jsonl")
        if let h = try? FileHandle(forWritingTo: file) {
            h.seekToEndOfFile()
            h.write(data)
            try? h.close()
        } else {
            try? data.write(to: file)
        }
    }

    private func wrote(_ line: [String: Any]) { emit(line) }

    private func pause(_ seconds: Double) async {
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }

    private func next() -> UInt64 {
        // xorshift64*: the order of equally good choices, the same for a seed.
        rng ^= rng >> 12
        rng ^= rng << 25
        rng ^= rng >> 27
        return rng &* 0x2545_F491_4F6C_DD1D
    }

    private func fnv(_ s: String) -> String {
        var h: UInt64 = 0xCBF2_9CE4_8422_2325
        for b in s.utf8 {
            h ^= UInt64(b)
            h = h &* 0x0000_0100_0000_01B3
        }
        return String(h, radix: 16)
    }
}
