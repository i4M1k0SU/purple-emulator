import CoreHaptics
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// How the guest's code is executed. The JIT is the fast one and the
/// interpreter is the reference implementation, so being able to switch is
/// what turns "this app misbehaves" into "and here is which half is wrong".
///
/// JIT first, and JIT is what a person who has chosen nothing gets -- wherever
/// a JIT can run, which is not this enum's to say: see JitState, and
/// effectiveEngine, which is where the two meet.
///
/// The numbers are the ones the setting was saved with while its other case
/// was the recompiler, and they still mean what they meant: 0 is the fast
/// engine and 1 is everything interpreted. So a choice somebody made then
/// reads as the same choice now, and nothing is migrated. The recompiler's
/// case is gone from the app because the app never carries recompiled code;
/// the recompiler itself is the harness's, and is where it was.
enum Engine: Int, CaseIterable, Identifiable {
    case jit
    case interpreter

    var id: Int { rawValue }
    var label: String {
        switch self {
        // The same three letters in either language.
        case .jit: return "JIT"
        case .interpreter: return "インタプリタ".localised
        }
    }
    var runtimeValue: Ios32Engine {
        switch self {
        case .jit: return .JIT
        case .interpreter: return .interpreter
        }
    }
}

extension UserDefaults {
    /// The launcher's own settings. Not `standard` by name: in a standalone app
    /// that is the app's (docs/standalone.md), and these are kept beside it.
    static let launcher: UserDefaults = Ios32Runtime.hostDefaults()
}

/// The JIT's state as the runtime answers it, made the launcher's own
/// (JitState.swift): the runtime's kind is closed, and so is what a waiting
/// one wants, so each is read by a switch with every case.
extension JitState {
    init(_ state: Ios32JitState) {
        switch state.kind {
        case .notBuilt: self = .notBuilt
        case .never: self = .never(state.runtimeWords)
        case .waitingForDebugger:
            switch state.waitsFor {
            case .debugger: self = .waitingForDebugger(.debugger)
            case .debuggerToPrepare: self = .waitingForDebugger(.debuggerToPrepare)
            case .nothing: self = .waitingForDebugger(.nothing)
            }
        case .ready: self = .ready(state.runtimeWords)
        case .failed: self = .failed(state.runtimeWords)
        }
    }
}

/// Which implementation answers the guest's OpenGL ES calls.
enum Renderer: Int, CaseIterable, Identifiable {
    case metal
    case openGLES

    var id: Int { rawValue }
    /// The two are spelt the same in both languages -- they are the names of
    /// Apple's and Khronos's own APIs rather than words -- so they are the one
    /// pair of labels here with nothing in the catalog.
    var label: String {
        switch self {
        case .metal: return "Metal"
        case .openGLES: return "OpenGL ES"
        }
    }
    var runtimeValue: Ios32Renderer {
        self == .metal ? .metal : .openGLES
    }
}

/// Which implementation answers the guest's OpenAL calls.
///
/// Unlike the renderer, this is not a choice between something that works and
/// something that does not: OpenAL still works, and is the default for that
/// reason. It has been deprecated since iOS 9, though, and the only way to
/// find out whether a replacement is good enough is to run the same app both
/// ways on the same phone. See core/src/al_engine.mm.
///
/// AVAudioEngine first, as the picker in 設定 has them, and OpenAL the
/// default all the same: the order is the picker's, the default is
/// `LauncherModel.init`'s and resetSettings', and neither says anything of
/// the other. The numbers are the ones the setting was saved with while
/// OpenAL came first, so a phone that chose either still has it, and nothing
/// is migrated.
enum AudioBackend: Int, CaseIterable, Identifiable {
    case engine = 1
    case openAL = 0

    var id: Int { rawValue }
    /// Both are Apple's and Khronos's own names for their APIs rather than
    /// words, so like the renderer's labels they have nothing in the catalog.
    var label: String {
        switch self {
        case .openAL: return "OpenAL"
        case .engine: return "AVAudioEngine"
        }
    }
    var runtimeValue: Ios32AudioBackend {
        self == .engine ? .engine : .openAL
    }
}

/// What a guest's request to vibrate becomes.
///
/// These apps ask for feedback the only way they could: the vibrate system
/// sound, which was a coarse motor buzz then and is the same buzz now. The
/// phone has a Taptic Engine. The buzz stays the default because it is what
/// the app asked for and what its author heard.
enum Haptics: Int, CaseIterable, Identifiable {
    case vibration
    case taptic

    /// Whether this device has a Taptic Engine to offer at all.
    ///
    /// An iPad has none, and nor does the simulator. There the choice would
    /// be a control that changes nothing, so 設定 leaves it out, and a guest's
    /// request is the vibrate sound it always was whatever was saved -- a
    /// value that can arrive with a backup restored from a phone. Asked of
    /// Core Haptics because that is the one question the system answers about
    /// the hardware; UIFeedbackGenerator only ever says nothing.
    static let tapticAvailable = CHHapticEngine.capabilitiesForHardware().supportsHaptics

    var id: Int { rawValue }
    var label: String {
        switch self {
        case .vibration: return "バイブレーション".localised
        case .taptic: return "Taptic"
        }
    }
    var runtimeValue: Ios32Haptics {
        self == .taptic && Self.tapticAvailable ? .taptic : .vibration
    }
}

/// Which libxml2 answers an app that links it.
///
/// バンドル版 is the library itself, built for armv7, shipped in the
/// launcher's bundle and loaded beside the app as guest code, so the tree the
/// app reads at its own offsets is the tree the library wrote. ホスト版 is the
/// host's libxml2 through the bridge, which copies the tree into guest memory
/// in the same layout. The second only covers the names the bridge has, so it
/// is used only for an app that asks for nothing else -- the runtime checks
/// that at launch and loads バンドル版 for any other. Measured on forty apps
/// both ways, neither did better. バンドル版 is the default because it
/// answers every app.
enum Libxml2Choice: Int, CaseIterable, Identifiable {
    case shipped
    case host

    var id: Int { rawValue }
    var label: String {
        switch self {
        case .shipped: return "バンドル版".localised
        case .host: return "ホスト版".localised
        }
    }
}

/// Where the guest's picture goes on a display far larger than any it was
/// drawn for.
///
/// Only where. What the guest is *told* it has is a separate question with a
/// separate answer -- guestScreen in the runtime reads it off the bundle,
/// 320x480 or the 320x568 an app that ships a -568h launch image is entitled
/// to -- and it is not a thing to put a setting under: an app of this era
/// hit-tests against that size, and an app's own 16:9 option exists only
/// because it is told 568. So neither of these changes what any app believes.
/// They move and scale the finished picture, which is the same errand the
/// window transform in GuestChrome has always been on.
enum ScreenFit: Int, CaseIterable, Identifiable {
    /// Everything between the bar and the home indicator.
    case automatic
    /// A frame the shape of the screen these apps were drawn for, in the
    /// middle of the display.
    case threeToTwo

    var id: Int { rawValue }
    /// 自動 is a word and the catalog has it. "3:2" is a ratio written the
    /// same in both languages, so it is not in there -- for the reason Metal
    /// and OpenGL ES are not.
    var label: String {
        switch self {
        case .automatic: return "自動".localised
        case .threeToTwo: return "3:2"
        }
    }
}

/// How much audio is kept ready ahead of the speaker.
///
/// Depth and latency are one number here, not two: what the guest has already
/// produced sits in front of what it produces next, so the queue is exactly
/// how far the sound runs behind the picture. Which makes this the rare
/// setting where more is not better. 標準 is about the delay the era's own
/// AudioQueue took to start, and a rhythm game's chart was written against
/// that delay -- its notes land where they land because of it.
///
/// 深め is for the other failure. Measured on the phone, a guest playing a song
/// can drop nothing at all while it plays and twice run its queue down to one
/// slice at a scene change, where the extra depth would have been room to
/// spare. It costs a tenth of a second between the note seen and the note
/// heard, for the whole song rather than for the transition -- so it is
/// offered rather than chosen, and the footer in 設定 says which way it cuts.
/// How much sound is kept ahead of the speaker, in milliseconds.
///
/// A number rather than named steps, because the useful range turned out to be
/// narrow and continuous: the two scene-change dropouts measured on the device
/// had 25 and 27 ms left against a 100 ms fill, so what a person is looking for
/// is the smallest depth that covers their own worst transition -- and every
/// millisecond of it is latency they pay for the whole song. Ten steps is a
/// slider, not a picker.
///
/// 100 ms is what the runtime has always used and what a rhythm chart of this
/// age was written against. The top is 150: past it the music is audibly
/// behind the picture, and the depth a scene change was measured to need is
/// well inside it. The bottom is 10, a tenth of the standard, for the game
/// whose timing is the game -- a depth that short is one slice or less, and
/// the pump fills at least a pull and a slice whatever is asked, so it is the
/// shallowest the queue can be rather than a promise of 10 ms; what it buys
/// and what it risks is the person's to hear. The emulator clamps to
/// [10, 1000] besides; this is the range worth offering, not the range that is
/// legal.
enum AudioDepth {
    static let standard = 100
    // Below the default rather than only above it. 100 ms is what an app of
    // this era is comfortable in and stays the answer nobody has to think
    // about; the room underneath is for the case the default cannot serve --
    // a game whose timing is the game, where the delay between the touch and
    // the sound is the thing being judged. It costs margin: a shorter buffer
    // is one the guest has less time to fill, and an interpreter that misses
    // is a gap you hear. That trade is the person's to make, which is why it
    // is a setting and not a rule.
    static let minimum = 10
    static let maximum = 150
    static let step = 10

    /// Snapped to a step and held inside the range, because a value read back
    /// from disk was written by some other version of this app.
    static func clamp(_ ms: Int) -> Int {
        let stepped = (Int((Double(ms) / Double(step)).rounded())) * step
        return min(max(stepped, minimum), maximum)
    }
}

/// How long freed guest memory is kept out of circulation.
///
/// The apps of this era write through pointers they have already freed -- a
/// texture loader still pushing pixels into a released PNG, a movie work area
/// carved out of what the sound loader just gave back -- and none of it hurts
/// anybody until those bytes have been handed to somebody else. Holding them
/// back is what buys the time; see GuestHeap::free, which names both cases.
///
/// So the trade here is the opposite way round from 音声バッファ: more is
/// safer. It is not free, though, and that is why these are steps rather than
/// a number. What is held back is held out of the guest's own 768 MB arena,
/// and one of the staged apps fills that arena by itself -- so a quarantine
/// deep enough to make any app safe is also deep enough to stop one running.
///
/// Two steps: the standard, and a deeper one. There was a shallower step of
/// 16 MB and it went. What it gave back was 32 MB of the 768 MB arena and the
/// 212 MB in front of it, which saves no app that runs out of that room, and
/// it cut short the time a stale write lands where nobody minds. Nor is there
/// a step of 64 MB between the two: a third more than the standard is too
/// near it to be a choice. 128 MB is the deep step, for an app whose stale
/// writes come later than the standard waits.
///
/// The numbers are the ones the setting was saved with while there were three
/// steps, so standard is 1 and large is 2, as they were. A phone that chose
/// 16 MB has 0 saved, which is no case now, and saved() answers a number with
/// no case with the default -- so that phone has 48 MB, and nothing is
/// migrated.
enum Quarantine: Int, CaseIterable, Identifiable {
    case standard = 1
    case large = 2

    var id: Int { rawValue }
    var megabytes: Int {
        switch self {
        case .standard: return 48
        case .large: return 128
        }
    }
    /// A size in megabytes is written the same in both languages, so these are
    /// not in the catalog -- for the reason Metal and 3:2 are not. Which one
    /// is the standard is in the footer rather than in a label, because it is
    /// a sentence about one of the steps and not a part of its name.
    var label: String { "\(megabytes) MB" }
}

/// What a delete takes with it.
///
/// Two answers because the two halves are different kinds of loss. A bundle
/// can be put back from the file it came from; a save from 2011 cannot be got
/// back from anywhere, and the service that might once have held it has been
/// gone for a decade.
enum Removal {
    /// The bundle, and nothing the guest wrote. Adding the same app again
    /// finds its saves where it left them.
    case appOnly
    /// The bundle and every directory this app's identifier names.
    case everything
}

/// Something to tell the person, and what they were doing when it came up.
///
/// One type for both outcomes because there is one alert: every verb here can
/// fail and wants its own words, and the one that puts a new app on the phone
/// is worth a word when it works as well -- it replaces what was there, and
/// the app it leaves behind needs converting before it will run.
struct LauncherMessage {
    let title: String
    let message: String
}

/// The stages the image builder reports, in the order they happen.
///
/// Each holds a fixed share of the whole, which is what turns six separate
/// fractions into one bar. The shares are measured rather than guessed, and
/// they barely move with the size of the app: disassembling and lowering are
/// 49% each from the smallest app staged to the largest -- 0.07 s against
/// 3.8 s -- and everything else together is the remaining 2%.
enum BuildStage: String {
    case parsing, binds, disassembling, lowering, writing, done

    var label: String {
        switch self {
        case .parsing: return "読み込んでいます".localised
        case .binds: return "シンボルを解決しています".localised
        case .disassembling: return "逆アセンブルしています".localised
        case .lowering: return "変換しています".localised
        case .writing: return "書き出しています".localised
        case .done: return "完了しました".localised
        }
    }

    /// The same six stages in the width a grid label has.
    ///
    /// The wording above is a sentence, written for the launch card, which
    /// has the width of the screen to lie along. Under an icon there is one
    /// line of eleven points across a cell of about ninety. The longest of
    /// these is seven full-width characters -- 「逆アセンブル中」, seen fitting
    /// whole on an iPhone 17e -- where the sentence for that same stage,
    /// 「逆アセンブルしています」, is eleven. These are the same six stages in
    /// the shape iOS's own home screen uses while an app is still arriving,
    /// 「…中」, and nothing is merged: which stage a conversion is in is
    /// exactly what somebody watching a long build is reading.
    ///
    /// English is one word each for the same reason. "Disassembling", the
    /// longest of the six at thirteen characters, was seen fitting in the same
    /// cell; the sentence's "Resolving symbols" is four longer again.
    ///
    /// And the five that are still happening end in "...", which is the shape
    /// the home screen uses for the same thing. Appended here rather than
    /// written into each string, so the catalogue keys stay the words and both
    /// languages get it from one place. 完了 does not take one: it is not
    /// still happening.
    var brief: String {
        switch self {
        case .parsing: return "読み込み中".localised + "..."
        case .binds: return "シンボル解決中".localised + "..."
        case .disassembling: return "逆アセンブル中".localised + "..."
        case .lowering: return "変換中".localised + "..."
        case .writing: return "書き出し中".localised + "..."
        case .done: return "完了".localised
        }
    }

    /// Where this stage begins and ends in the whole.
    var span: (start: Double, end: Double) {
        switch self {
        case .parsing: return (0.00, 0.01)
        case .binds: return (0.01, 0.02)
        case .disassembling: return (0.02, 0.50)
        case .lowering: return (0.50, 0.98)
        case .writing: return (0.98, 1.00)
        case .done: return (1.00, 1.00)
        }
    }

    /// Where the build has got to overall, from a fraction within this stage.
    func overall(_ within: Float) -> Double {
        span.start + (span.end - span.start) * Double(min(max(within, 0), 1))
    }
}

/// A conversion in flight.
///
/// One at a time: the runtime refuses a second, and the largest app staged
/// wants a quarter of a gigabyte to build, which is not something to ask for
/// twice over on a phone.
struct Conversion {
    /// Which row this belongs to -- by directory, for the same reason the list
    /// is keyed by it: two bundles can carry the same identifier.
    let directory: String
    let stage: BuildStage
    /// 0..1 across the whole build, not within the stage.
    let fraction: Double
}

/// An .ipa being unpacked.
///
/// Named by the file rather than by the app: which app is inside it is not
/// known until the archive has been read, and the person has just picked the
/// file, so its name is the thing they will recognise.
struct Install {
    let file: String
    /// 0..1 across the whole bundle, by bytes written.
    let fraction: Double
}

/// The one piece of state the whole launcher shares: which app is running, if
/// any, and what it was started with.
@MainActor
final class LauncherModel: ObservableObject {
    /// All six start as whatever the person last chose. See `choose` for why
    /// nothing but that choice ever writes them back.
    ///
    /// `engine` is what the person chose, and not what a guest runs in: that
    /// is effectiveEngine, which asks `jitState` too.
    @Published var engine: Engine
    /// What this process's JIT can do, as the runtime last said it. It
    /// changes at most once while the app is up -- a debugger attached to a
    /// copy that was waiting for one -- and the runtime says so with a
    /// notification, on the main thread. Published, so that the settings
    /// show the picker the moment there is a choice to make, with the app
    /// still running.
    @Published private(set) var jitState: JitState
    private var jitStateObserver: NSObjectProtocol?
#if IOS32_JIT
    /// Whether StikDebug can be opened from here, as the system last said:
    /// half of what decides whether Settings offer the button that opens it
    /// (JitState.enablerURL is the whole). Asked as the launcher starts and
    /// each time it comes to the front again -- a person may have gone to
    /// install it -- and not on every drawing of the row.
    @Published private(set) var enablerInstalled = false
    private var enablerObserver: NSObjectProtocol?
    /// The time the system was asked for when the button was pressed, for as
    /// long as it is being used. See openEnabler.
    private var enablerTask = UIBackgroundTaskIdentifier.invalid
#endif
    @Published var renderer: Renderer
    @Published var audioBackend: AudioBackend
    @Published var haptics: Haptics
    @Published var libxml2: Libxml2Choice
    /// Whether a guest is told In-App Purchases are allowed.
    ///
    /// Off by default, which is a phone with them turned off: the store every
    /// one of these apps sold through has long stopped selling, and the answer
    /// most of them asked first is the one that hides their shop. On is for
    /// the few that never asked and stop when the store they took for granted
    /// is not there. A purchase fails either way -- there is nothing to buy
    /// from -- so this decides what an app shows, not what it can do.
    @Published var paymentsAllowed: Bool
    @Published var screen: ScreenFit
    /// Whether an app is told the safe area -- the display less the system's
    /// insets -- instead of the screen its own launch images claim. Only answerable while the picture is
    /// being fitted automatically -- a 3:2 frame is a shape, and a shape is not
    /// something a larger screen has anything to say about.
    @Published var expanded: Bool
    /// The same offer on an iPad, where it means something else to a person
    /// and the same thing to the app.
    ///
    /// An iPhone app on an iPad has always been shown at the size it was
    /// written for and scaled up to fill the glass, which is what iOS itself
    /// does with one. Told the iPad's own size it lays itself out at that size
    /// instead: the same mechanism as the switch above, which is why there is
    /// one of these settings in the runtime and two here. Two, because they
    /// are two decisions -- a person who wanted this on their phone has not
    /// thereby asked for it on their tablet.
    @Published var padOptimised: Bool

    /// Whether the launcher is on a tablet's screen, which decides which of the
    /// two is offered and which of them a launch reads.
    ///
    /// An iPad's always is. An iPhone Duo's is while the phone is open, and
    /// only then. Opened, the launcher is on a display of 951x669 points --
    /// wider on its short side than any other phone's and not far off an iPad
    /// mini's 744 -- and an iPhone app on it is the iPad's question exactly:
    /// scaled up to fill the glass, or laid out at the display's own size.
    /// Closed, it is on the 466x678 cover display, which is a phone's screen
    /// like any other and keeps the phone's switch. The open phone gets the
    /// iPad's decision rather than the phone's for the reason the iPad has one
    /// of its own: somebody who wanted a longer list on the cover has not
    /// thereby asked for every app to be laid out across the open display.
    ///
    /// Published, and measured again by the view whenever the room it is given
    /// changes, because opening or closing the phone changes nothing else that
    /// anything here hears about: the scene moves to the other display, and
    /// the switch on the screen has to move with it. See noteScreen.
    @Published private(set) var onTabletScreen: Bool

    /// Whether this is an iPad, which now decides only what the tablet's switch
    /// is called. An open iPhone Duo is offered the same switch under a name
    /// that does not call it an iPad.
    var isPad: Bool { UIDevice.current.userInterfaceIdiom == .pad }

    /// The one the screen in hand is asking about. Measured afresh rather than
    /// read from onTabletScreen, like the room handed over beside it: what
    /// counts is the display the app is about to be put on.
    var expandedForThisDevice: Bool {
        Self.screenIsATablets() ? padOptimised : expanded
    }

    /// The short side from which a phone's screen counts as a tablet's.
    ///
    /// Between the widest phone screen there is, which is the Duo's own cover
    /// display at 466, and the open Duo at 669 -- nearer the cover, to leave
    /// the open display room for Display Zoom, which takes a phone's points
    /// down by less than a tenth.
    private static let tabletShortSide: CGFloat = 560

    /// See onTabletScreen.
    ///
    /// Measured rather than asked. iOS 27.1's UIHinge says outright whether the
    /// phone is open, and on the simulator it agrees with this -- fully open on
    /// the 951x669 display, closed on the cover -- but it is in no SDK the
    /// release Xcode has, and the project still builds with that one. Nor is
    /// the hinge what the question is about: it is the display the scene is
    /// on, and that is what this reads. The scene's own screen rather than
    /// UIScreen.main, which is the deprecated spelling of a question that has
    /// more than one answer on a device with more than one display.
    private static func screenIsATablets() -> Bool {
        if UIDevice.current.userInterfaceIdiom == .pad { return true }
        let scene = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }
            ?? UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        guard let size = scene?.screen.bounds.size,
              size.width > 0, size.height > 0 else { return false }
        return min(size.width, size.height) >= tabletShortSide
    }

    /// Measures the screen again. Called by the view when the room it is given
    /// changes, which is the only sign there is that the phone was opened or
    /// closed.
    func noteScreen() {
        let now = Self.screenIsATablets()
        if now != onTabletScreen { onTabletScreen = now }
    }
    /// Milliseconds. See AudioDepth for why this is a number.
    @Published var audio: Int
    @Published var quarantine: Quarantine
    /// Whether the bar over a running guest shows the system information:
    /// how many frames a second the guest is finishing, the processor time
    /// this process is using and the GPU's time on what it draws. Off by
    /// default: it is a measuring instrument, and the bar over somebody
    /// playing a game should say the game's name and nothing else.
    @Published var showSystemInfo: Bool
    /// Which home screen the grid is drawn after. See HomeStyle.
    ///
    /// Stored, though nothing on 設定 offers it yet: there is one style a
    /// person is meant to see today, and the other is kept so that the choice
    /// can be offered without the grid being drawn again from nothing. Not part
    /// of resetSettings: that button is at the bottom of 設定 and lit while
    /// anything on that screen has moved, and a person who had a style chosen
    /// elsewhere would find it lit with nothing in front of them to explain it.
    @Published var homeStyle: HomeStyle
    @Published private(set) var running: Ios32AppEntry?
    /// Whether that app is still starting -- its transition has played and
    /// Ios32Runtime's launch: has the main thread and has not given it back.
    ///
    /// Nothing is drawn from this and nothing can be: no pass of ours happens
    /// while it is true. It is read from the one place that does run in there,
    /// which is a notification handler -- see GuestChrome.fitLate -- and what
    /// it answers is whether the guest is still building into its windows, so
    /// whether one of them may be resized. Plain rather than @Published for
    /// that reason: a view that redrew on it would redraw at neither edge.
    ///
    /// Handed to GuestTransition as it changes, for the follower over a
    /// running guest, which has no model to ask -- see GuestControls.place.
    private(set) var starting = false {
        didSet { GuestTransition.guestIsStarting = starting }
    }
    /// The rectangle this session's app grows out of and shrinks back into, or
    /// nil for a session that came in from the side. See GuestTransition for
    /// the two shapes and why an icon gets the other one.
    ///
    /// Published because half of the animation is a SwiftUI transition on the
    /// black backdrop and the other half is a transform on windows UIKit owns,
    /// and the two have to be told the same rectangle. Held on the model rather
    /// than handed to launch() and forgotten because it is wanted twice, a
    /// whole session apart, and the screen may have turned in between: a
    /// landscape app is launched from an upright grid and stopped from a
    /// sideways one, and the icon is not where it was. Every tile says where it
    /// is as it is laid out -- see noteIcon -- so by the time the way out is
    /// pressed this is the icon's place on the screen as it is now.
    @Published private(set) var openedFrom: CGRect?
    /// Where each app's icon is on the glass, by the directory the list is
    /// keyed on. Plain rather than @Published: it is written by every tile on
    /// every pass of the grid's layout, and nothing draws from it -- what is
    /// drawn from is `openedFrom`, which is the one entry that matters and is
    /// only ever the running app's.
    private var iconFrames: [String: CGRect] = [:]
    /// The next step of a restart, while there is one to come: the session's
    /// end on the turn after the question, then its boot. One at a time --
    /// a second restart asked before the first has booted replaces it -- and
    /// none once the app is stopped. See restart.
    private var relaunching: Timer?
    @Published var message: LauncherMessage?
    /// The conversion in flight, if any.
    @Published private(set) var converting: Conversion?
    /// The .ipa being unpacked, if any.
    @Published private(set) var installing: Install?

    /// Observable rather than fixed at init: half of these come from
    /// Documents/apps, which a person adds to and removes from with the app
    /// still installed and often still on screen.
    @Published private(set) var apps: [Ios32AppEntry] = Ios32Runtime.catalog()

    /// The apps whose `Documents/mods/<id>` is there, by bundle identifier, so
    /// that the long-press menu can grey out modディレクトリを作成 for them.
    /// Read again with the catalog, because a person can make or delete one in
    /// the Files app while the launcher is open.
    @Published private(set) var modDirectories: Set<String> =
        LauncherModel.modDirectories(of: Ios32Runtime.catalog())

    init() {
        engine = Self.saved(Self.engineKey, or: .jit)
        // Asked as the launcher starts and not at the first launch of a
        // guest: on a device the answer is "waiting", and the wait for a
        // debugger begins with the question.
        jitState = JitState(Ios32Runtime.jitState())
        renderer = Self.saved(Self.rendererKey, or: .metal)
        showSystemInfo = UserDefaults.launcher.bool(forKey: Self.systemInfoKey)
        audioBackend = Self.saved(Self.audioBackendKey, or: .openAL)
        haptics = Self.saved(Self.hapticsKey, or: .vibration)
        libxml2 = Self.saved(Self.libxml2Key, or: .shipped)
        screen = Self.saved(Self.screenKey, or: .automatic)
        // Off unless somebody has turned it on. bool(forKey:) is the right
        // reader here and not the wrong one it is for a default-on switch: the
        // false it answers for a key nobody has written is the answer wanted.
        expanded = UserDefaults.launcher.bool(forKey: Self.expandedKey)
        padOptimised = UserDefaults.launcher.bool(forKey: Self.padOptimisedKey)
        // Off unless somebody has turned it on, for the same reason.
        paymentsAllowed = UserDefaults.launcher.bool(forKey: Self.paymentsKey)
        // Before the scene may be active, so the view measures it again as it
        // appears. See noteScreen.
        onTabletScreen = Self.screenIsATablets()
        // Not through saved(): this one is a plain Int, and an absent key
        // reads as zero rather than as nothing.
        let savedAudio = UserDefaults.launcher.object(forKey: Self.audioKey) as? Int
        audio = AudioDepth.clamp(savedAudio ?? AudioDepth.standard)
        quarantine = Self.saved(Self.quarantineKey, or: .standard)
        homeStyle = Self.saved(Self.homeStyleKey, or: HomeStyle.standard)
        // One handler for the life of the process, not one per launch: the
        // runtime keeps it across every session and calls it on the main
        // thread, which is what lets this closure inherit the actor.
        Ios32Runtime.setCrashHandler { [weak self] crash in
            self?.guestStopped(crash, title: "アプリが停止しました".localised)
        }
        // The runtime posts it on the main thread, which is this actor's.
        // A guest that is running keeps the engine it was launched with:
        // nothing here touches a session, and the new state is read by the
        // next launch.
        jitStateObserver = NotificationCenter.default.addObserver(
            forName: .Ios32JitStateDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.jitState = JitState(Ios32Runtime.jitState())
#if IOS32_JIT
                self.endEnablerTask()
#endif
            }
        }
#if IOS32_JIT
        enablerObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.lookForEnabler() }
        }
        lookForEnabler()
#endif
        // ...and whatever the last process left behind on its way down. Read
        // here rather than in the view's onAppear because it has to be read
        // exactly once per process, and a crash reported twice reads as two.
        if let crash = Ios32Runtime.takeCrashFromLastRun() {
            guestStopped(crash, title: "前回アプリが停止しました".localised)
        }
    }

    // Namespaced the way the crash record at the bottom of this file is, so
    // that a defaults dump reads as a few named lists rather than one heap.
    private static let engineKey = "setting.engine"
    private static let rendererKey = "setting.renderer"
    private static let audioBackendKey = "setting.audioBackend"
    private static let hapticsKey = "setting.haptics"
    private static let libxml2Key = "setting.libxml2"
    private static let paymentsKey = "setting.payments"
    private static let screenKey = "setting.screen"
    private static let expandedKey = "setting.expanded"
    private static let padOptimisedKey = "setting.padOptimised"
    private static let audioKey = "setting.audio"
    private static let quarantineKey = "setting.quarantine"
    // Under the name it was saved by while the readout was the frame rate
    // alone. What the value says has not changed -- whether the readout over
    // a running guest is on the screen -- so a phone that had it on has it
    // on, with two more numbers in it, and there is nothing to migrate
    // (docs/migrations.md).
    private static let systemInfoKey = "setting.frameRate"
    private static let homeStyleKey = "setting.homeStyle"

    /// Takes a setting the person just changed, and remembers it.
    ///
    /// Separate from `engine` and `renderer` -- rather than a didSet on them,
    /// which is the shorter way to write this -- because not every write to
    /// those is a choice someone made. The autolaunch spec names a renderer
    /// for its own session (see `autolaunch`), and a diagnostic run that
    /// quietly rewrote the setting a person had picked, on its way past, would
    /// be a poor trade for a measurement.
    func choose(engine: Engine) {
        self.engine = engine
        UserDefaults.launcher.set(engine.rawValue, forKey: Self.engineKey)
    }

    func choose(renderer: Renderer) {
        self.renderer = renderer
        UserDefaults.launcher.set(renderer.rawValue, forKey: Self.rendererKey)
    }

    func choose(audioBackend: AudioBackend) {
        self.audioBackend = audioBackend
        UserDefaults.launcher.set(audioBackend.rawValue,
                                  forKey: Self.audioBackendKey)
    }

    func choose(haptics: Haptics) {
        self.haptics = haptics
        UserDefaults.launcher.set(haptics.rawValue, forKey: Self.hapticsKey)
    }

    func choose(libxml2: Libxml2Choice) {
        self.libxml2 = libxml2
        UserDefaults.launcher.set(libxml2.rawValue, forKey: Self.libxml2Key)
    }

    func choose(paymentsAllowed: Bool) {
        self.paymentsAllowed = paymentsAllowed
        UserDefaults.launcher.set(paymentsAllowed, forKey: Self.paymentsKey)
    }

    func choose(screen: ScreenFit) {
        self.screen = screen
        UserDefaults.launcher.set(screen.rawValue, forKey: Self.screenKey)
    }

    func choose(expanded: Bool) {
        self.expanded = expanded
        UserDefaults.launcher.set(expanded, forKey: Self.expandedKey)
    }

    func choose(padOptimised: Bool) {
        self.padOptimised = padOptimised
        UserDefaults.launcher.set(padOptimised, forKey: Self.padOptimisedKey)
    }

    func choose(audio: Int) {
        let ms = AudioDepth.clamp(audio)
        self.audio = ms
        UserDefaults.launcher.set(ms, forKey: Self.audioKey)
    }

    /// Every setting back to what it ships as.
    ///
    /// Worth a button because two of these are diagnostics: somebody who has
    /// been switching things to find out where a symptom comes from should be
    /// able to get back to the shipped configuration in one move, rather than
    /// remembering which of five they touched. It writes through the same
    /// choose() methods so nothing is persisted by a path that does not
    /// normally persist -- see the autolaunch note on renderer.
    func resetSettings() {
        choose(engine: .jit)
        choose(renderer: .metal)
        choose(audioBackend: .openAL)
        choose(haptics: .vibration)
        choose(libxml2: .shipped)
        choose(paymentsAllowed: false)
        choose(screen: .automatic)
        choose(audio: AudioDepth.standard)
        choose(quarantine: .standard)
        choose(showSystemInfo: false)
        choose(expanded: false)
        choose(padOptimised: false)
    }

#if IOS32_JIT
    /// The state and whether StikDebug is installed, asked again. The state
    /// too, though the runtime says when it changes: what a waiting JIT
    /// wants becomes nothing while its buffer is being made, and nobody is
    /// told of that.
    func lookForEnabler() {
        jitState = JitState(Ios32Runtime.jitState())
        enablerInstalled = URL(string: JitState.enablerScheme + "://")
            .map(UIApplication.shared.canOpenURL) ?? false
    }

    /// Where the button leads, or nil where Settings have no button: what
    /// JitState.enablerURL says for the state as it is, this bundle and this
    /// process.
    var enablerURL: URL? {
        jitState.enablerURL(installed: enablerInstalled,
                            bundleIdentifier: Bundle.main.bundleIdentifier ?? "",
                            pid: getpid())
    }

    /// The button: StikDebug is opened at the address, and comes to the
    /// front in this app's place.
    ///
    /// The system is asked for time first. What happens next is the wait's
    /// thread seeing the debugger and, where the buffer is prepared through
    /// it, executing the breakpoint its script answers -- and an app that has
    /// just left the front is otherwise suspended within seconds, with that
    /// thread in it, until a person comes back. The time is given back when
    /// the state changes, when the system says it is up, or at once if the
    /// address was not opened.
    func openEnabler(_ address: URL) {
        let application = UIApplication.shared
        endEnablerTask()
        enablerTask = application.beginBackgroundTask(withName: "ios32 JIT") { [weak self] in
            MainActor.assumeIsolated { self?.endEnablerTask() }
        }
        NSLog("ios32: JIT: opening %@", address.absoluteString)
        application.open(address, options: [:]) { [weak self] opened in
            NSLog("ios32: JIT: the system %@", opened ? "opened it" : "did not open it")
            if !opened {
                MainActor.assumeIsolated { self?.endEnablerTask() }
            }
        }
    }

    private func endEnablerTask() {
        guard enablerTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(enablerTask)
        enablerTask = .invalid
    }
#endif

    /// Whether anything is off its default, so the button can say so.
    var settingsAreDefault: Bool {
        // The engine counts only where its picker is on the screen: a choice
        // nobody can see is not one the button should offer to undo.
        let engineIsDefault: Bool
        switch jitState.row {
        case .picker: engineIsDefault = engine == .jit
        case .waiting, .nothing: engineIsDefault = true
        }
        return engineIsDefault
            && renderer == .metal && audioBackend == .openAL
            && (haptics == .vibration || !Haptics.tapticAvailable)
            && libxml2 == .shipped && !paymentsAllowed
            && screen == .automatic
            && audio == AudioDepth.standard
            && quarantine == .standard && !showSystemInfo
            && !expanded && !padOptimised
    }

    func choose(quarantine: Quarantine) {
        self.quarantine = quarantine
        UserDefaults.launcher.set(quarantine.rawValue, forKey: Self.quarantineKey)
    }

    /// Which home screen the grid is drawn after, and to draw it after next
    /// launch. Nothing calls this yet; it is where a picker will.
    func choose(homeStyle: HomeStyle) {
        self.homeStyle = homeStyle
        UserDefaults.launcher.set(homeStyle.rawValue, forKey: Self.homeStyleKey)
    }

    func choose(showSystemInfo: Bool) {
        self.showSystemInfo = showSystemInfo
        UserDefaults.launcher.set(showSystemInfo, forKey: Self.systemInfoKey)
        // Straight through to the bar, so a person can turn it on while a
        // guest is running and see it appear rather than having to go back.
        GuestChromeWindow.shared.setSystemInfoShown(showSystemInfo)
    }

    /// What was saved under `key`, or `fallback` when nothing was.
    ///
    /// Every setting is stored as its raw Int, so what comes back is a
    /// number a later build may have given away or never had -- and a picker
    /// with nothing selected in it is a worse answer to that than simply
    /// starting where the launcher would have started anyway.
    private static func saved<T: RawRepresentable>(_ key: String, or fallback: T) -> T
        where T.RawValue == Int {
        guard let raw = UserDefaults.launcher.object(forKey: key) as? Int else {
            return fallback
        }
        return T(rawValue: raw) ?? fallback
    }

    /// Asks for the catalog again. The runtime decides whether anything has
    /// actually changed, so this costs a directory listing when it has not.
    func refresh() {
        // Not under a running guest: the list is behind it and out of reach,
        // and the guest lives on the same main thread this would scan on.
        guard running == nil else { return }
        apps = Ios32Runtime.catalog()
        let modded = Self.modDirectories(of: apps)
        if modded != modDirectories { modDirectories = modded }
    }

    /// Which of these apps have a mod directory, by bundle identifier.
    private static func modDirectories(of apps: [Ios32AppEntry]) -> Set<String> {
        Set(apps.filter { Ios32Runtime.hasModDirectory(for: $0) }.map(\.identifier))
    }

    /// Whether this app's mod directory is there already.
    func hasModDirectory(_ app: Ios32AppEntry) -> Bool {
        modDirectories.contains(app.identifier)
    }

    /// Makes `Documents/mods/<id>` for this app, from the long-press menu.
    ///
    /// Only here: a launch reads a mod directory but never makes one, so that
    /// Documents/mods holds the apps a person meant to change and nothing else.
    func makeModDirectory(for app: Ios32AppEntry) {
        var error: NSString?
        guard Ios32Runtime.makeModDirectory(for: app, error: &error) else {
            message = LauncherMessage(title: "modディレクトリを作成できませんでした".localised,
                                      message: (error as String?)?.localised ?? "")
            return
        }
        modDirectories.insert(app.identifier)
    }

    /// What this app will actually be run with: the JIT where the setting
    /// says so and this process's JIT is ready, and the interpreter in every
    /// other case.
    ///
    /// Read at a launch and at no other time, so a change to the setting, or
    /// a debugger attaching, is used by the next guest launched and leaves a
    /// running one alone. The runtime is handed the answer and has the last
    /// word all the same: it asks the state itself, and its log says which
    /// engine ran and why (`ios32: engine: ...`).
    func effectiveEngine(for app: Ios32AppEntry) -> Engine {
        switch engine {
        case .interpreter:
            return .interpreter
        case .jit:
            switch jitState {
            case .ready: return .jit
            case .notBuilt, .never, .waitingForDebugger, .failed: return .interpreter
            }
        }
    }

    /// This app's conversion, if it is the one running.
    func conversion(for app: Ios32AppEntry) -> Conversion? {
        converting?.directory == app.directory ? converting : nil
    }

    /// Whether an app may be converted now, outside a launch. Only one at a
    /// time, and the runtime refuses one while a guest is running. An install
    /// in flight may be about to replace this very bundle, so it is not the
    /// moment to start writing an image into it either.
    ///
    /// Asked by the autolaunch queue, which converts ahead of its launch so
    /// that what it times is the boot. A person never converts by itself any
    /// more: a tap on a new app converts it on the way to starting it.
    func canConvert(_ app: Ios32AppEntry) -> Bool {
        app.state == .notLowered && converting == nil && installing == nil
    }

    /// Whether this row may offer to convert an app it has already converted.
    ///
    /// The same three refusals as above, since it is the same build, and one
    /// of its own: it has to be an app that has an image, because one without
    /// has the 変換 button and is not being asked this.
    func canReconvert(_ app: Ios32AppEntry) -> Bool {
        app.state == .ready && converting == nil && installing == nil
    }

    /// Builds the image for an app that arrived without one.
    ///
    /// The row puts itself back together afterwards: the catalog watches each
    /// app's image in images/X_app separately, so the image appearing is a
    /// change, and the refresh below is what asks.
    func convert(_ app: Ios32AppEntry, then: ((Bool) -> Void)? = nil) {
        build(app, progress: nil) { [weak self] failure in
            guard let self else { return }
            if let failure { message = failure }
            refresh()
            then?(failure == nil)
        }
    }

    /// The build itself, for `convert` and for a launch that has to convert
    /// first. `progress` hears every step `converting` is set to; `completion`
    /// is handed the words for a failure, or nil when the image is there.
    ///
    /// Nothing is said and the catalog is not read again here: the two callers
    /// want those at different moments. A conversion from the list says so at
    /// once and shows the row ready. A launch puts its failure up only once
    /// the list is back on screen, and reads the catalog while `running` is
    /// still set, which refresh() would refuse to do.
    private func build(_ app: Ios32AppEntry, progress: ((Conversion) -> Void)?,
                       completion: @escaping (LauncherMessage?) -> Void) {
        converting = Conversion(directory: app.directory, stage: .parsing, fraction: 0)
        Ios32Runtime.buildImage(for: app) { [weak self] stage, fraction in
            // An unrecognised stage leaves the bar where it was rather than
            // sending it back to zero: the builder may grow one, and a name
            // this does not know is not a reason to look broken.
            guard let self, let stage = BuildStage(rawValue: stage) else { return }
            let now = Conversion(directory: app.directory, stage: stage,
                                 fraction: stage.overall(fraction))
            converting = now
            progress?(now)
        } completion: { [weak self] ok, reason, detail in
            guard let self else { return }
            converting = nil
            completion(ok ? nil
                          : LauncherMessage(title: "変換できませんでした".localised,
                                            message: Self.reason(reason, detail: detail)))
        }
    }

    /// Builds an app's image again, over the one it already has.
    ///
    /// The reason to want this is that nothing else will ever do it. The image
    /// is built once, here, and kept -- so a fix to the emulator's own
    /// lowering arrives with a new build of Purple Emulator and reaches every
    /// app except the ones that were already converted on the phone it arrives
    /// on. Nothing detects that, because there is nothing in a finished image
    /// that says which lowering wrote it. This is the way to pick such a fix
    /// up, from the app's long-press menu.
    ///
    /// It starts by deleting the working image, which is not a detail: the
    /// builder accepts only an app in the notLowered state -- see
    /// buildImageFor: -- so there is no writing over one from out here.
    /// Deleting rather than setting it aside is also what keeps the room this
    /// needs the same as a first conversion's, and the image is most of what a
    /// conversion costs on disk: a phone with just enough space to convert an
    /// app has not got space to hold two of its images at once. What is paid
    /// for that instead is the failure -- a build that does not finish leaves
    /// an app that has to be converted before it will run again -- and that is
    /// what the confirmation in front of this says out loud.
    func reconvert(_ app: Ios32AppEntry) {
        guard canReconvert(app) else { return }
        do {
            try FileManager.default.removeItem(at: URL(fileURLWithPath: app.convertedImagePath))
        } catch {
            // Nothing has changed and the app still runs, so this one is only
            // worth the file system's own words. Under the conversion's title
            // all the same: it is the conversion that did not happen.
            message = LauncherMessage(title: "変換できませんでした".localised,
                                      message: (error as NSError).localizedDescription)
            return
        }
        // The entry the catalog makes now that the image has gone, rather than
        // the one this was handed: that one says the app is ready, which was
        // true when it was made and is what the builder would refuse.
        refresh()
        guard let again = apps.first(where: { $0.directory == app.directory }) else { return }
        convert(again)
    }

    /// What to tell someone whose app did not convert.
    ///
    /// The frame is the launcher's and the detail is the builder's, which is
    /// the half worth keeping: it names the architectures it actually found,
    /// and that is what turns "cannot run this" into something a person can
    /// check for themselves.
    private static func reason(_ reason: Ios32BuildFailure, detail: String?) -> String {
        let said: String?
        switch reason {
        case .notThirtyTwoBit:
            said = ("32ビット ARM のコードが含まれていません。"
                  + "使用できるのは 2017年より前の 32ビットアプリのみです。").localised
        case .encrypted:
            said = ("実行ファイルが暗号化されています。"
                  + "復号済みのファイルのみ追加することができます。").localised
        case .noExecutable:
            said = ".app の中に実行ファイルが見つかりません。".localised
        // Nothing better to say than what the builder said.
        default:
            said = nil
        }
        return [said, detail?.localised].compactMap { $0 }.joined(separator: "\n\n")
    }

    /// What the file types offered by the 追加 button are.
    ///
    /// The .ipa type is the one Info-ios32.plist imports -- the same
    /// declaration that puts Purple Emulator in the Files app's "open with"
    /// -- so the button and the share sheet offer a person exactly the same
    /// set of files. A .app is a package: a directory the system presents as
    /// one item, which is why both kinds fit in one picker and one button
    /// rather than needing a folder picker beside a file picker.
    static let importable: [UTType] = [
        // Never nil in practice: the declaration is in this app's own
        // Info.plist. The fallback is here so that a typo in that plist costs
        // a picker that offers too much rather than one that offers nothing.
        UTType("com.apple.itunes.ipa") ?? .zip,
        .applicationBundle,
    ]

    /// What the 追加 button hands over: an .ipa to unpack, or a .app to copy.
    ///
    /// Told apart by the extension rather than by asking the file system
    /// whether it is a directory. A .app is one and an .ipa is not, but that
    /// is a fact about how the two are stored rather than about what they are,
    /// and the picker has already decided which of the two types it handed
    /// back. Anything else goes the .ipa way, which is the route that has a
    /// sentence for a file that turns out not to be one.
    func add(_ url: URL) {
        if url.pathExtension.lowercased() == "app" {
            addBundle(url)
        } else {
            install(url)
        }
    }

    /// Takes the .app out of an .ipa the person opened with Purple Emulator.
    ///
    /// The row for it appears by itself afterwards: what this leaves in
    /// Documents/apps is a bundle with no image, which is a change to the
    /// directory the catalog watches, and the refresh below is what asks.
    func install(_ url: URL) {
        // A second delivery of the same file, which is what a launch that both
        // the scene and the application delegate are told about looks like.
        guard installing == nil else { return }
        installing = Install(file: url.lastPathComponent, fraction: 0)
        Ios32Runtime.installApp(fromIpa: url) { [weak self] fraction in
            guard let self else { return }
            installing = Install(file: url.lastPathComponent, fraction: Double(fraction))
        } completion: { [weak self] ok, reason, detail, installed, replaced in
            guard let self else { return }
            installing = nil
            if ok, let installed {
                message = LauncherMessage(title: "追加しました".localised,
                                          message: Self.welcome(installed, replaced: replaced))
            } else {
                message = LauncherMessage(title: "追加できませんでした".localised,
                                          message: Self.reason(reason, detail: detail))
            }
            refresh()
        }
    }

    /// What to tell someone whose app went in.
    ///
    /// Written once and called from both routes -- the .ipa the runtime
    /// unpacked and the .app copied in here -- because they leave a person in
    /// exactly the same place, holding a bundle that is on the phone. What is
    /// said is that it went in, and, where it took the place of one already
    /// here, that the save data stayed; the conversion is not mentioned, being
    /// part of the first start, which says so on its own card. (It used to say
    /// to press 「変換」, a button that went when converting became part of
    /// starting the app.)
    ///
    /// Whole sentences rather than a first half and a shared second: Japanese
    /// runs two sentences together and English puts a space between them, so
    /// a message assembled from pieces is one that has the separator of one
    /// language baked into it.
    private static func welcome(_ bundle: String, replaced: Bool) -> String {
        replaced
            ? "既存の %@ を置き換えました。セーブデータは残っています。".localised(bundle)
            : "%@ を追加しました。".localised(bundle)
    }

    /// What to tell someone whose .ipa did not go in.
    ///
    /// Every one of these is met by someone who has just picked a file in
    /// another app entirely and been switched here, so each says what was
    /// wrong with that file, and what would make it work where there is
    /// something to do. The detail is the extractor's and names the part
    /// only it saw -- which entry, which bundles, which compression method.
    private static func reason(_ reason: Ios32InstallFailure, detail: String?) -> String {
        let said: String?
        switch reason {
        case .busy:
            // Returned rather than joined with the detail: the runtime's words
            // for this one are three variations of "not now" and add nothing
            // to the sentence above, where every other detail names something
            // only the extractor saw.
            return ("現在処理が進行中です。"
                  + "完了後に、もう一度開いてください。").localised
        case .unreadable:
            said = ("ファイルを読み込むことができません。"
                  + "iCloud Drive にあるものは、先にダウンロードしてから開いてください。").localised
        case .notAZip:
            said = (".ipa として読み込むことができません。ZIP ではないか、"
                  + "ファイルが途切れている可能性があります。").localised
        case .corrupt:
            said = "ファイルが壊れています。".localised
        case .encrypted:
            said = ("パスワードで保護されています。"
                  + "パスワードが設定された .ipa を読み込むことはできません。").localised
        case .unsupported:
            said = ("この圧縮方式には対応していません。"
                  + "ZIP 圧縮形式で再度作成してください。").localised
        case .unsafe:
            said = (".app の外を指す項目（上の階層へのパス、リンク）が含まれています。"
                  + "通常の .ipa ではないため、追加することができません。").localised
        case .noPayload:
            said = "Payload の中に .app が見つかりません。".localised
        case .manyApps:
            said = ("Payload の中に .app が2つ以上含まれています。"
                  + "1つのみとしてください。").localised
        case .outOfSpace:
            // The detail here is a size rather than a name, and a bare "9 MB"
            // on a line of its own says nothing about which 9 MB it means. So
            // it goes inside the sentence -- and the sentence is written out
            // twice rather than built from a half and an ending, for the
            // reason `welcome` gives.
            guard let detail else { return "空き容量が足りません。".localised }
            return "空き容量が足りません。このアプリを入れるには %@ 必要です。".localised(detail)
        // Nothing better to say than what the file system said.
        default:
            said = nil
        }
        return [said, detail].compactMap { $0 }.joined(separator: "\n\n")
    }

    /// Copies a .app the person picked straight into Documents/apps.
    ///
    /// The same errand as the .ipa route with the unpacking already done, so
    /// it keeps that route's whole shape: the progress row, the staging name
    /// it is filled under, the swap into place at the end, and the sentences
    /// said afterwards. What it cannot borrow is the runtime call itself --
    /// there is no archive to read -- so the copy is here, and `contents`
    /// below says why it is spelt out rather than left to FileManager.
    func addBundle(_ url: URL) {
        // The same three things the runtime refuses an install for, asked on
        // this side because the copy below never reaches the runtime to be
        // refused by it.
        guard running == nil, converting == nil, installing == nil else {
            message = LauncherMessage(title: "追加できませんでした".localised,
                                      message: Self.reason(.busy, detail: nil))
            return
        }
        let name = url.deletingPathExtension().lastPathComponent
        // The catalog lists a directory under Documents/apps only when its
        // name ends in .app, and an identifier is refused for beginning with a
        // dot. A bundle named that way would be copied in full and then never
        // appear, which is the one outcome worth refusing outright rather than
        // leaving someone to wonder about.
        guard !name.isEmpty, !name.hasPrefix(".") else {
            message = LauncherMessage(
                title: "追加できませんでした".localised,
                message: ("名前がドット(.) で始まる .app は、一覧に表示されません。"
                        + "名前を変更後に追加し直してください。").localised)
            return
        }

        // A URL the picker handed back is not readable until this is asked
        // for. Asked here rather than on the queue below because the grant
        // belongs to the URL and has to outlast the whole recursive copy
        // rather than its first file, and it is given back once, on the main
        // thread, at the end. NO is not a failure: a URL that is not
        // security-scoped simply does not need one, which is the same thing
        // the runtime's own install path says about the copies it is handed.
        let scoped = url.startAccessingSecurityScopedResource()

        // The question the conversion would ask anyway, asked while the person
        // is still holding the thing they picked rather than a minute later,
        // under a button they have to press first to find out. Same sentence
        // either way, because it is the same missing file.
        guard Self.executable(in: url) != nil else {
            if scoped { url.stopAccessingSecurityScopedResource() }
            message = LauncherMessage(title: "追加できませんでした".localised,
                                      message: Self.reason(.noExecutable, detail: nil))
            return
        }

        let root = Self.userAppsRoot
        // Deliberately the name the runtime stages an .ipa under: the two can
        // never run at once, so one leftover from a process that was killed
        // part way is cleaned up by whichever route runs next.
        let staging = root.appendingPathComponent(".incoming")
        let destination = root.appendingPathComponent(name + ".app")
        let replaced = FileManager.default.fileExists(atPath: destination.path)
        installing = Install(file: url.lastPathComponent, fraction: 0)

        // The same assertion the runtime holds around an install, for the same
        // reason: the person has just come back from a file picker and may
        // leave again at once, and a bundle of a few hundred megabytes outlasts
        // the few seconds iOS gives an app that has been left.
        var assertion = UIBackgroundTaskIdentifier.invalid
        assertion = UIApplication.shared.beginBackgroundTask(withName: "ios32.add") {
            guard assertion != .invalid else { return }
            UIApplication.shared.endBackgroundTask(assertion)
            assertion = .invalid
        }

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let fm = FileManager()
            var wanted: Int64 = 0
            var failure: (Ios32InstallFailure, String?)?
            do {
                try fm.createDirectory(at: root, withIntermediateDirectories: true)
                // Whatever a process that was killed part way through left
                // behind. Nothing else is ever called this.
                try? fm.removeItem(at: staging)

                let items = try Self.contents(of: url, fm: fm)
                wanted = items.reduce(0) { $0 + $1.size }
                try Self.copy(items, from: url, to: staging, fm: fm) { fraction in
                    DispatchQueue.main.async {
                        guard let self else { return }
                        self.installing = Install(file: url.lastPathComponent,
                                                  fraction: fraction)
                    }
                }
                // Into place in one step, so that a person replacing an app
                // they already have never has a moment with neither -- which
                // is what the runtime's RENAME_SWAP is for on the other route.
                if replaced {
                    _ = try fm.replaceItemAt(destination, withItemAt: staging)
                } else {
                    try fm.moveItem(at: staging, to: destination)
                }
            } catch {
                failure = Self.refusal(error, wanted: wanted)
            }
            // A half-copied bundle after a failure. After a replacement there
            // is nothing left under this name to remove.
            try? fm.removeItem(at: staging)

            DispatchQueue.main.async {
                if scoped { url.stopAccessingSecurityScopedResource() }
                if assertion != .invalid {
                    UIApplication.shared.endBackgroundTask(assertion)
                    assertion = .invalid
                }
                guard let self else { return }
                self.installing = nil
                if let failure {
                    self.message = LauncherMessage(title: "追加できませんでした".localised,
                                                   message: Self.reason(failure.0,
                                                                        detail: failure.1))
                } else {
                    self.message = LauncherMessage(
                        title: "追加しました".localised,
                        message: Self.welcome(name + ".app", replaced: replaced))
                }
                self.refresh()
            }
        }
    }

    /// Where a person's own apps live.
    ///
    /// Asked of the runtime rather than worked out here as well.
    ///
    /// What this writes is what the runtime lists, so the two agreeing is the
    /// whole point -- and they used to agree by both spelling out
    /// `Documents/apps`, which is an agreement that lasts until somebody
    /// changes one of them. The scheme lives on the runtime's side because its
    /// harder half does: a guest's own `Documents/data/<id>` and `tmp/<id>`
    /// are set up inside the bridge, where this cannot reach.
    private nonisolated static var userAppsRoot: URL {
        URL(fileURLWithPath: Ios32Runtime.userAppsRoot())
    }

    /// One entry of a bundle's tree: where it is, and how big when it is a file.
    private struct BundleItem {
        let url: URL
        let isDirectory: Bool
        let size: Int64
    }

    /// Everything in a .app worth copying, parents before children.
    ///
    /// Links are left out, which is the whole reason this is spelt out instead
    /// of being one call to FileManager's own recursive copy. They are not a
    /// rare case: codesign leaves `CodeResources -> _CodeSignature/CodeResources`
    /// at the root of every signed bundle of this era, and that one link is
    /// what the .ipa extractor met and had to decide about. It drops them, and
    /// the reason holds on this side too -- nothing under Documents/apps is
    /// then a link, so no later write into a bundle can follow one out of it,
    /// and the conversion does write into a bundle. What is lost is a
    /// signature manifest nothing here reads.
    ///
    /// Anything that is neither a directory nor a regular file goes for the
    /// same reason and a plainer one: a bundle is not made of sockets.
    private nonisolated static func contents(of source: URL,
                                             fm: FileManager) throws -> [BundleItem] {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey,
                                         .isRegularFileKey, .fileSizeKey]
        guard let walk = fm.enumerator(at: source,
                                       includingPropertiesForKeys: Array(keys),
                                       options: [], errorHandler: nil) else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        var found: [BundleItem] = []
        for case let item as URL in walk {
            let about = try item.resourceValues(forKeys: keys)
            if about.isSymbolicLink == true {
                // Passed over, and nothing else done about it. Telling the
                // enumerator to skip what is under a link looks like the other
                // half of this and is wrong twice: it never walks into one
                // anyway -- a link to a directory comes back as a single entry
                // and the tree behind it is not visited -- and skipDescendants
                // applies to the last directory it opened rather than to the
                // link that asked. On the first real bundle this was tried
                // against, the root's CodeResources link cost the copy
                // _CodeSignature/CodeResources: a real file, in a directory
                // the link has nothing to do with.
                continue
            }
            if about.isDirectory == true {
                found.append(BundleItem(url: item, isDirectory: true, size: 0))
            } else if about.isRegularFile == true {
                found.append(BundleItem(url: item, isDirectory: false,
                                        size: Int64(about.fileSize ?? 0)))
            }
        }
        return found
    }

    /// Copies what `contents` found, saying how far through the bytes it is.
    ///
    /// Determinate from the first tick for the same reason the conversion's
    /// bar is, and coalesced to whole percent for the same reason too: that is
    /// all a bar can show, and an ordinary bundle of this era is a thousand
    /// files of a few kilobytes each.
    private nonisolated static func copy(_ items: [BundleItem], from source: URL,
                                         to destination: URL, fm: FileManager,
                                         progress: (Double) -> Void) throws {
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)
        let root = source.path.hasSuffix("/") ? source.path : source.path + "/"
        let total = items.reduce(Int64(0)) { $0 + $1.size }
        var done: Int64 = 0
        var shown = -1
        for item in items {
            guard item.url.path.hasPrefix(root) else { continue }
            // Component by component rather than by appending the relative
            // path whole: what is being appended came off a file system rather
            // than out of our own hands, and one component is the only thing a
            // name out there is guaranteed to be.
            var at = destination
            for part in item.url.path.dropFirst(root.count).split(separator: "/") {
                at.appendPathComponent(String(part))
            }
            if item.isDirectory {
                try fm.createDirectory(at: at, withIntermediateDirectories: true)
                continue
            }
            try fm.copyItem(at: item.url, to: at)
            done += item.size
            let percent = total > 0 ? Int(done * 100 / total) : 100
            if percent != shown {
                shown = percent
                progress(Double(percent) / 100)
            }
        }
    }

    /// Which of the .ipa route's refusals a file system error is.
    ///
    /// So that a copy which ran out of room is met by the sentence about
    /// running out of room -- and that one names a size rather than repeating
    /// what the file system said, which is why the size is passed in.
    private nonisolated static func refusal(_ error: Error, wanted: Int64)
        -> (Ios32InstallFailure, String?) {
        let err = error as NSError
        guard err.domain == NSCocoaErrorDomain else {
            return (.writeFailed, err.localizedDescription)
        }
        switch err.code {
        case NSFileWriteOutOfSpaceError:
            return (.outOfSpace, ByteCountFormatter.string(fromByteCount: wanted,
                                                           countStyle: .file))
        case NSFileReadNoPermissionError, NSFileReadNoSuchFileError:
            return (.unreadable, err.localizedDescription)
        default:
            return (.writeFailed, err.localizedDescription)
        }
    }

    /// The file a .app says to run, found the way the loader finds it: what
    /// CFBundleExecutable names, and failing that a file named after the
    /// bundle. Mirrors bundleExecutable in the runtime, which is what will
    /// look for it again when the app is converted.
    private nonisolated static func executable(in bundle: URL) -> URL? {
        let data = try? Data(contentsOf: bundle.appendingPathComponent("Info.plist"))
        let info = data.flatMap {
            try? PropertyListSerialization.propertyList(from: $0, format: nil)
        } as? [String: Any]
        for name in [info?["CFBundleExecutable"] as? String ?? "",
                     bundle.deletingPathExtension().lastPathComponent] {
            // A separator would reach outside the bundle, and this name came
            // out of a file the person picked rather than out of ours.
            guard !name.isEmpty, !name.contains("/") else { continue }
            let at = bundle.appendingPathComponent(name)
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: at.path, isDirectory: &isDirectory),
               !isDirectory.boolValue {
                return at
            }
        }
        return nil
    }

    func remove(_ app: Ios32AppEntry, _ removal: Removal) {
        var error: NSString?
        guard Ios32Runtime.removeApp(app, error: &error) else {
            message = LauncherMessage(title: "削除できませんでした".localised,
                                      message: (error as String?)?.localised ?? "")
            refresh()
            return
        }
        // Only once the bundle has actually gone. What that call refuses is
        // the app that is running, and taking a running guest's save data out
        // from under it would be the worst of the answers on offer here.
        if removal == .everything, ownsItsData(app) { Self.removeGuestData(of: app) }
        refresh()
    }

    /// Whether this app's data is this app's to delete.
    ///
    /// Not for a bundle that shadows another. Every directory a guest writes
    /// to is named by its bundle identifier, and a shadowed bundle's
    /// identifier is the identifier of the copy that won -- so "delete
    /// everything" would reach into that one's saves, which this bundle never
    /// wrote and never owned. The runtime declines to touch them for the same
    /// reason; see removeApp in guest_runtime.mm.
    func ownsItsData(_ app: Ios32AppEntry) -> Bool {
        app.state != .shadowed
    }

    /// Everything a guest of this identifier wrote.
    ///
    /// This list has to stay the same as the runtime's:
    /// ObjCBridge::setGuestContainer hands a guest a home whose Documents and
    /// Library are the two halves of Documents/data/<id> and whose tmp is
    /// tmp/<id>, and says there why. What is missed here is invisible
    /// afterwards -- a directory under the identifier of an app that is gone,
    /// which nothing will list again.
    ///
    /// Library/<id> is still asked for, though nothing has written there since
    /// a guest's Library moved under `data`. An install old enough to have
    /// left something there is one this cannot otherwise reach, and deleting
    /// an app should take everything of that app's with it. Removing a
    /// directory that is almost never there costs nothing.
    ///
    /// The converted image wants no line of its own and is on the right side
    /// without one: removeApp takes images/X_app with the bundle, under either
    /// answer. That is where it belongs -- it is something this phone built
    /// out of the app rather than anything a person wrote, and a stale one kept
    /// across a reinstall would be worse than the minute it costs to build
    /// again. The guest's own caches are inside its
    /// `Library` half and so go with the data rather than with the app, which
    /// is what keeping a save means: they are the guest's, not ours.
    ///
    /// The guest's preferences are inside that same `Library` half now -- see
    /// Ios32UserDefaults -- so they go too, and want no line here. They used to
    /// be in the launcher's own domain, where deleting the app left them
    /// behind for ever. Its keychain is in `data/<id>/Keychain`, beside
    /// Documents and Library, and goes the same way: a real phone keeps an
    /// app's keychain items across a delete, and that is precisely the
    /// behaviour nobody wants from a launcher where every guest would share
    /// one identity.
    private static func removeGuestData(of app: Ios32AppEntry) {
        let home = URL(fileURLWithPath: NSHomeDirectory())
        let fm = FileManager.default
        // MIGRATION: "Library" is where an earlier host kept a guest's Library;
        // see docs/migrations.md. Only "Documents/data" and "tmp" are current.
        for inside in ["Documents/data", "Library", "tmp"] {
            try? fm.removeItem(at: home.appendingPathComponent(inside)
                                       .appendingPathComponent(app.identifier))
        }
        // ...and the launcher's own note about it, which is a count of runs
        // that cannot be repeated now. See timesInARow.
        UserDefaults.launcher.removeObject(forKey: crashKey(app.identifier))
    }

    /// IOS32_AUTOLAUNCH=<bundle id>[:metal|:gles][,...] starts those apps in
    /// turn as soon as the list is up, each given IOS32_AUTOLAUNCH_DWELL
    /// seconds (30 by default) before it is stopped for the next.
    ///
    /// Every other diagnostic knob is an environment variable a `simctl launch`
    /// can set, and all of them were unreachable on any simulator but the one
    /// the tap tooling is allowed to touch -- an agent measuring on a private
    /// device could install and read logs but never get past this list. Off
    /// unless the variable is set, so it costs one getenv at launch.
    ///
    /// A list rather than a single name because the faults worth measuring are
    /// the ones a single session cannot show: what a stopped app leaves behind
    /// is only visible to the app after it. The object heap was found this way
    /// -- it is spent by playing rather than by launching, and the app that
    /// meets an empty one is whichever comes next. An entry may name the
    /// renderer for its own session for the same reason: the backend is one
    /// per process where a session is not, and the fault that mattered --
    /// metalGlReset leaving Metal enabled, so that choosing OpenGL ES after a
    /// Metal session went on drawing through Metal -- is invisible to any run
    /// that does not change the setting between two launches.
    func autolaunchIfRequested() {
        guard let want = ProcessInfo.processInfo.environment["IOS32_AUTOLAUNCH"],
              running == nil
        else { return }
        let dwell = ProcessInfo.processInfo.environment["IOS32_AUTOLAUNCH_DWELL"]
            .flatMap(Double.init) ?? 30
        autolaunch(want.split(separator: ",").map(String.init), dwell: dwell)
    }

    /// IOS32_GLDIFF runs the same GL calls through both backends and writes
    /// down where they disagree. See core/include/ios32/gl_diff.h.
    ///
    /// Beside the autolaunch queue rather than anywhere else for the same
    /// reason it is: this is the one moment per process when the list is up and
    /// no guest is running, and both of those are conditions the harness needs.
    /// It runs before the queue, because a Metal session a guest left standing
    /// is exactly what the harness would then measure.
    func glDiffIfRequested() {
        guard ProcessInfo.processInfo.environment["IOS32_GLDIFF"] != nil else { return }
        if let path = Ios32Runtime.runGlDiffIfRequested() {
            NSLog("ios32: gldiff: report at \(path)")
        }
    }

    /// Starts the first of `queue`, and hands the rest on after `dwell`.
    private func autolaunch(_ queue: [String], dwell: Double) {
        guard let entry = queue.first else { return }
        let rest = Array(queue.dropFirst())
        let parts = entry.split(separator: ":", maxSplits: 1).map(String.init)
        let want = parts[0]
        // A name nothing in the list answers to is skipped rather than fatal:
        // the point of the sequence is the apps after it. Said out loud,
        // though. A silent skip looks exactly like a variable that never
        // arrived -- `simctl launch DEVICE BUNDLE FOO=bar` passes FOO=bar as
        // an *argument*, and the environment needs SIMCTL_CHILD_FOO in the
        // calling shell -- and two launches went by here before the difference
        // was visible. One line separates the two: this one prints when the
        // variable was read and no app answered to it.
        guard let app = apps.first(where: { $0.identifier == want }) else {
            NSLog("ios32: autolaunch: no app here is \(want); the list holds "
                  + "\(apps.count): \(apps.map(\.identifier).joined(separator: ", "))")
            autolaunch(rest, dwell: dwell)
            return
        }
        // An app with no image is converted first, ahead of its launch. The
        // builder is the half of the launcher every app someone installs goes
        // through, and without this nothing reached it except a tap -- which a
        // simulator older than the tap tooling does not take, so on iOS 16 it
        // could not be run at all. Ahead of the launch rather than inside it,
        // the way a tap now does it, because what the queue measures is the
        // boot: a conversion inside the launch would spend the boot timeout.
        //
        // IOS32_AUTOLAUNCH_AS_TAP leaves it to the launch instead, which is
        // the way a person's tap goes -- converted on the launch card, see
        // prepare -- so that path can be watched without a touch.
        if app.state == .notLowered,
           ProcessInfo.processInfo.environment["IOS32_AUTOLAUNCH_AS_TAP"] == nil {
            guard canConvert(app) else {
                autolaunch(rest, dwell: dwell)
                return
            }
            NSLog("ios32: autolaunch: \(want) has no image; converting it first")
            convert(app) { [weak self] ok in
                guard let self else { return }
                if ok, let built = apps.first(where: { $0.identifier == want }),
                   built.state != .notLowered {
                    autolaunch(queue, dwell: dwell)
                } else {
                    NSLog("ios32: autolaunch: \(want) did not convert; skipped")
                    autolaunch(rest, dwell: dwell)
                }
            }
            return
        }
        // Set on the model rather than passed to launch(), because what is
        // being measured is the launcher's own setting outliving a session --
        // which is exactly what a person switching it between two apps does.
        if parts.count == 2 {
            renderer = parts[1] == "gles" ? .openGLES : .metal
        }
        // Counted from the moment the app is up rather than from the moment it
        // was asked for. launch() is no longer a call that returns with a guest
        // running -- the transition goes first and the boot follows it -- so a
        // dwell started here would spend a big app's seconds while it was still
        // starting, and an app that takes longer to boot than the dwell would
        // be stopped in the same breath it arrived in.
        launch(app) { [weak self] in
            guard let self else { return }
            // IOS32_CRAWL: the app is walked rather than left to dwell, and the
            // walk decides when it is over. One app per process --
            // tools/compat/crawl.py starts a fresh launcher for each, so that a
            // crash is the app's that caused it -- and so nothing after it in
            // the queue is handed on. See GuestCrawler. A build without the
            // crawler (IOS32_CRAWLER=0, the default) says so instead, once.
            #if IOS32_CRAWLER
            if let spec = GuestCrawler.requested {
                GuestCrawler.start(model: self, app: app, spec: spec)
                return
            }
            #else
            Self.sayTheCrawlerIsNotBuilt()
            #endif
            guard !rest.isEmpty else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + dwell) { [weak self] in
                guard let self else { return }
                stop()
                // stop() ends the session at the end of the pop, not at the
                // call, and the next launch is refused while one is still
                // running.
                DispatchQueue.main.asyncAfter(deadline: .now() + GuestTransition.duration + 1) {
                    self.autolaunch(rest, dwell: dwell)
                }
            }
        }
        // And the walk without that word, for an app that never gives it. A
        // guest that turns the run loop itself inside
        // -application:didFinishLaunchingWithOptions: -- the modal alert an
        // app of this era spun a loop under until it was answered, or a
        // splash that waits for its server -- never returns from the launch,
        // so the completion above never runs and the crawl waited out its
        // fifteen-minute boot timeout on a screen it could have pressed.
        // The main queue is still served from inside that loop, so the walk
        // can run there.
        #if IOS32_CRAWLER
        if let spec = GuestCrawler.requested {
            DispatchQueue.main.asyncAfter(deadline: .now() + GuestCrawler.launchFallback) {
                [weak self] in
                guard let self, self.running != nil, Ios32Runtime.isRunning() else { return }
                GuestCrawler.start(model: self, app: app, spec: spec)
            }
        }
        #endif
    }

    #if !IOS32_CRAWLER
    /// What a build without the crawler does with IOS32_CRAWL: says once that
    /// it has none, which tools/compat/crawl.py reads and stops at, rather
    /// than leave the app to dwell while the driver waits out its timeouts.
    /// The crawler presses with UIKit's private setters (CrawlTouch.m), so it
    /// is built only when asked for: IOS32_CRAWLER=1.
    private static func sayTheCrawlerIsNotBuilt() {
        guard !saidTheCrawlerIsNotBuilt, ProcessInfo.processInfo.environment["IOS32_CRAWL"] != nil else { return }
        saidTheCrawlerIsNotBuilt = true
        NSLog("ios32: crawl: IOS32_CRAWL is set, but this build has no crawler (build it with IOS32_CRAWLER=1)")
    }
    private static var saidTheCrawlerIsNotBuilt = false
    #endif

    /// Where an app's icon has just been drawn, told by the tile that drew it.
    ///
    /// In the launcher window's own coordinates, which for the one window that
    /// is the size of the screen is the screen's -- and the screen is what the
    /// guest's windows are placed in, so the two ends of the animation are
    /// measured in the same frame with nothing to convert.
    ///
    /// Kept for every app rather than for the one that is about to be tapped,
    /// because which one that is is not known until it is. And gone over again
    /// while a guest runs: the grid behind it is still laid out, so a screen
    /// that turned under a landscape app moves every icon, and the way back has
    /// to end where the icon is rather than where it was.
    func noteIcon(_ app: Ios32AppEntry, at frame: CGRect) {
        iconFrames[app.directory] = frame
        // Only for a session that grew out of an icon in the first place. A
        // launch with no icon to grow from -- one the harness started -- is
        // the slide at both ends, and an icon laid out afterwards should not
        // turn the way back into a zoom.
        if openedFrom != nil, running?.directory == app.directory, openedFrom != frame {
            openedFrom = frame
        }
    }

    /// Whether `point`, in the launcher window's coordinates, is on the icon
    /// of an app the grid shows, where the grid last drew it. Asked by the
    /// hold that edits the grid (LauncherView's HoldToEdit), so that a finger
    /// held between icons, on a name or on the wallpaper is no hold.
    func hasIcon(at point: CGPoint) -> Bool {
        apps.contains { iconFrames[$0.directory]?.contains(point) == true }
    }

    /// Whether a tap at `point`, in the launcher window's coordinates, lands
    /// on no app's icon as the grid last drew it, each icon with `reach` round
    /// it for the badges over its corners. Asked by the tap that ends the
    /// grid's editing (LauncherView's TapOffTheIcons); the rule is HomeTap's.
    func endsEditing(at point: CGPoint, reach: CGFloat) -> Bool {
        HomeTap.endsEditing(at: point, icons: apps.compactMap { iconFrames[$0.directory] }, reach: reach)
    }

    func launch(_ app: Ios32AppEntry) {
        launch(app, then: nil)
    }

    /// Starts the one app a standalone app carries. See StandaloneView.
    func launchTheCarriedApp() {
        guard let app = apps.first else {
            message = LauncherMessage(title: "起動できませんでした".localised,
                                      message: "起動に失敗しました".localised)
            return
        }
        launch(app)
    }

    /// Starts `app`, and runs `then` when the attempt is over -- whether the
    /// guest came up, or the launch was refused, or it failed and the list is
    /// back.
    ///
    /// Only the autolaunch sequence passes one, and it needs all three of those
    /// endings: what it measures is seconds of a running app, and a name it
    /// could not start has to hand the queue on rather than end it, because the
    /// point of the sequence is the apps after this one.
    /// Not private: the crawler starts an app again through it. See GuestCrawler.restart.
    func launch(_ app: Ios32AppEntry, then: (() -> Void)?) {
        // Not on top of a conversion or an install. The runtime refuses the
        // reverse -- for the memory in one case and for the directory being
        // swapped under a running guest in the other -- and this is the same
        // sum from the other side; the list is behind the guest while it runs,
        // so a person who started one and then started a game would have no
        // way back to watch it.
        guard converting == nil, installing == nil else {
            message = LauncherMessage(
                title: "起動できませんでした".localised,
                message: converting != nil
                    ? "現在アプリを変換しています。完了後に起動してください。".localised
                    : "現在アプリを追加しています。完了後に起動してください。".localised)
            then?()
            return
        }
        // Turned to suit the app before any of its code runs, which is where
        // iOS turned it: the plist's UIInterfaceOrientation was applied to the
        // status bar before -application:didFinishLaunching:, so a landscape
        // app of this era found the answer already waiting when it asked.
        //
        // That is not a nicety. It is the one thing a landscape guest is told
        // about its own orientation: UIScreen says 320x480 to everybody (see
        // guestScreen) and an app may decide whether to rotate its world by
        // reading -[UIApplication statusBarOrientation] in -viewDidLoad.
        // Turning after the boot -- which is what this used to do, and what the
        // transition and the launch: call in between still make tempting -- has
        // that read answer Portrait, and the app then lays a 480-wide world
        // across a 320-wide window and never turns it.
        //
        // Here rather than in the completion below so the rotation has the
        // transition's length to finish in: requestGeometryUpdate is a request,
        // and the main thread is inside launch: from the moment the boot starts
        // until the guest's delegate has been told it launched.
        //
        // It is asked for again after the boot, and has to be: a guest that
        // makes its own statement can name the *other* landscape -- declare
        // LandscapeRight and draw LandscapeLeft -- and that statement arrives
        // during the launch.
        //
        // And the way the device is held said first, because it is part of
        // the answer: an app whose plist names portrait and landscape starts
        // in it, and the runtime, asked before the boot as well as at it,
        // has to know it. See +[Ios32Runtime setHeldOrientation:].
        Ios32Runtime.setHeldOrientation(HostOrientation.current.rawValue)
        HostOrientation.adopt(HostOrientation.mask(for: app))
        // An app that captures has to have its permission settled before any
        // of its code runs, and only this side of the boot can afford to let
        // the person answer -- see settleCameraAccessFor. For the rest it
        // costs a status read and the transition follows in the same breath.
        // Ahead of the transition as well as ahead of the boot: a dialog is
        // something to be read and answered, and the place to do that is the
        // list a person is still looking at rather than a black screen.
        Ios32Runtime.settleCameraAccess(for: app) { [weak self] in
            guard let self else { return }
            // The whole transition happens here, before the guest is made and
            // while the main thread is still ours to draw with. Ios32Runtime's
            // launch: runs the app's initialisers and its entry point on this
            // thread and returns only once the delegate has been told it
            // launched, and not one pass of ours runs in between -- so an
            // animation asked for on the far side of it has already been
            // overtaken by the guest. What that looked like was the list
            // sitting there while the app's own splash came up in the corner
            // of it, a stall, and then the slide, once there was nothing left
            // to announce.
            //
            // The launcher has already been turned to suit the app, above, so
            // this slide happens on a screen that is the shape the guest is
            // about to be given.
            //
            // Which shape it is, decided here and in the same breath as the
            // state change it animates: the backdrop's transition is read off
            // `openedFrom` when SwiftUI puts it on the screen, so the answer has
            // to be in place before `running` is, and both have to be in the
            // one pass. An icon that has never been laid out has no rectangle
            // -- an app scrolled off the grid, or one the harness starts with
            // nobody looking -- and that is the slide, which needs nothing to
            // be true about the screen. See GuestTransition.
            self.openedFrom = self.iconFrames[app.directory]
            let from = self.openedFrom
            // Ahead of the transition rather than with the other per-session
            // settings in `boot`, which is where it used to be. The first thing
            // this session puts on the glass is the app's launch image, behind
            // the progress card, and it is fitted by the same arithmetic the
            // guest's own window is -- so the shape has to be this session's
            // before that picture is placed, and `boot` runs after it. Nothing
            // else moved: it is still read once a session and never again.
            GuestTransition.fit = self.screen
            // And the guest's screen and its word about its status bar, as far
            // as either can be known before it runs, for the same picture and
            // the bar over it: whether the host's bar is hidden over this app,
            // and where an app the display's shape goes, are decided from these
            // until the runtime has its own answers (see
            // GuestTransition.guestShape and HostStatusBar). So the bar is what
            // it will be while the push plays, and the launch image and the
            // first window are placed where the app stays. None for a phone
            // app told the room it is given: that room is measured at the boot
            // with the bar where it is, and is never the display's shape.
            //
            // Turned the way the runtime will turn it -- +guestTurnsItself is
            // +orientationsFor: naming a landscape -- and never by how the
            // device is held, which the runtime does not ask: an app whose
            // array names portrait and both landscapes is held to the way the
            // person holds the device by the launcher's own rule, and turned
            // by the runtime only where its plist starts it landscape. One
            // whose screen follows its orientation is told the landscape
            // screen upright rather than turned, which lies on the display
            // the same way.
            GuestTransition.shapeBeforeTheBoot = self.shapeBeforeTheBoot(of: app)
            withAnimation(.easeOut(duration: GuestTransition.duration)) { self.running = app }
            // After the state change rather than with it: the bar that slides
            // in with the guest is created in response to `running`, so it does
            // not exist yet at this point in the frame.
            DispatchQueue.main.async {
                GuestTransition.push(from: from) {
                    // Raised from here rather than left to a view to notice,
                    // and on the guest's side of the transition, which is what
                    // a person is looking at by now. Its own delay is what
                    // decides whether it is ever seen: a boot shorter than that
                    // spends it and arrives with nothing having been said.
                    // Handed the app as well as its name, because the picture
                    // behind the card is the app's own launch image and it is
                    // read out of the app's bundle. See
                    // LaunchIndicatorWindow.splash. And told which phase it
                    // opens on, by the test prepare() makes: an app with no
                    // image is converted first, under a title that says so.
                    LaunchIndicatorWindow.show(title: app.title, for: app,
                                               phase: app.state == .notLowered
                                                   ? .converting : .starting)
                    // See LaunchIndicatorWindow for why it has to be on screen
                    // before the next line rather than during it.
                    //
                    // From a timer rather than from the main queue, because the
                    // whole boot -- the guest's
                    // -application:didFinishLaunchingWithOptions: with it --
                    // runs inside this one callout, and libdispatch does not
                    // drain the main queue again from inside a block of its
                    // own. A guest that turns the run loop there was turning
                    // one that could never deliver anything sent by the main
                    // queue: WebKit's navigation is, and a tracking SDK that
                    // loads a page into a UIWebView and spins until
                    // -webView:shouldStartLoadWithRequest:navigationType: hands
                    // it a User-Agent never got one. Nor could the crawl's walk
                    // below, nor the stall watch's heartbeat. A timer still
                    // lets the indicator be committed first: the run loop goes
                    // past its before-waiting observers on the way to one.
                    let start = Timer(timeInterval: 0, repeats: false) { _ in
                        MainActor.assumeIsolated { self.prepare(app, then: then) }
                    }
                    RunLoop.main.add(start, forMode: .common)
                }
            }
        }
    }

    /// What can be known of `app`'s screen and its word about its status bar
    /// before it runs, for GuestTransition.shapeBeforeTheBoot: launch says why
    /// and when, and a restart asks it at the same point of its own start.
    private func shapeBeforeTheBoot(of app: Ios32AppEntry) -> GuestTransition.GuestShape? {
        expandedForThisDevice && screen == .automatic && !app.runsAsPad
            ? nil
            : GuestTransition.GuestShape(
                screen: LaunchIndicatorWindow.screenItIsTold(in: app.directory, pad: app.runsAsPad),
                turned: !Ios32Runtime.orientations(for: app).isDisjoint(with: .landscape),
                showsItsBar: !Ios32Runtime.guestHidesTheStatusBar(for: app),
                behindBars: Ios32Runtime.guestDrawsBehindItsBars(for: app),
                pad: app.runsAsPad,
                style: Ios32Runtime.guestStatusBarStyle(for: app))
    }

    /// The step between the transition and the boot. For an app that has never
    /// been converted, this is where it is.
    ///
    /// Converting is part of starting an app now, the way installing one was
    /// part of tapping it in the App Store: a person taps a new app and it
    /// starts. The card says it in two goes. First 「… を変換しています」, with
    /// the conversion's stages as the caption and a bar of its own from empty
    /// to full; then 「… を起動しています」 and a fresh bar for the boot's. See
    /// LaunchIndicatorWindow.Phase. The build runs off the main thread, so
    /// the card moves the whole time -- unlike the boot after it, which holds
    /// the thread.
    ///
    /// The way out stays where it always is during the conversion. Pressed,
    /// it ends the session as usual, and the build, which cannot be stopped
    /// half way, finishes in the background with the grid showing its ring;
    /// it simply has no boot to hand over to. A failure goes back to the list
    /// the way a failed boot does, with the reason after it.
    private func prepare(_ app: Ios32AppEntry, then: (() -> Void)?) {
        guard app.state == .notLowered else {
            boot(app, then: then)
            return
        }
        build(app, progress: { conversion in
            // Not the last one. 完了しました is a conversion's ending, and on
            // this card nothing stops there: the boot's title and bar follow
            // it, and until they did the card said 完了しました over an app that
            // had not started. Writing ends where done begins, so the bar has
            // nothing to move for it either, and the words stay the writing's
            // until the boot's phase replaces them.
            guard conversion.stage != .done else { return }
            LaunchIndicatorWindow.progress(stage: conversion.stage.label,
                                           fraction: Float(conversion.fraction))
        }) { [weak self] failure in
            guard let self else { return }
            // Stopped while it was being built: there is no session to start
            // any more. The list is back, so it is the list that hears.
            guard running?.directory == app.directory else {
                if let failure { message = failure }
                refresh()
                return
            }
            // Read now, while `running` still says this app: refresh() would
            // refuse. Nothing is running yet -- the boot has not started -- so
            // there is no guest on this thread for the scan to be under.
            apps = Ios32Runtime.catalog()
            guard failure == nil,
                  let built = apps.first(where: { $0.directory == app.directory }),
                  built.state == .ready else {
                NSLog("%@", "ios32: could not convert \(app.identifier) to launch it: "
                      + (failure?.message ?? "no image after the build"))
                LaunchIndicatorWindow.hide()
                let words = failure ?? LauncherMessage(title: "変換できませんでした".localised,
                                                       message: "変換に失敗しました".localised)
                stop(then: {
                    self.message = words
                    then?()
                })
                return
            }
            // The entry with the image, so that what the session says it is
            // running -- for a restart, above all -- is an app that boots and
            // not one that would be converted a second time.
            running = built
            LaunchIndicatorWindow.begin(.starting)
            // From a timer, for the reason the first boot is: the build's
            // completion arrives in a block on the main queue, and the guest
            // must not be started inside one. See launch.
            let start = Timer(timeInterval: 0, repeats: false) { _ in
                MainActor.assumeIsolated { self.boot(built, then: then) }
            }
            RunLoop.main.add(start, forMode: .common)
        }
    }

    /// The half of a launch that costs the main thread, run once the guest's
    /// side of the transition is the thing on screen.
    private func boot(_ app: Ios32AppEntry, then: (() -> Void)?) {
        var error: NSString?
        starting = true
        // Installed before the launch rather than after it, because the guest
        // speaks during the launch. launch: runs the whole boot on this thread,
        // and an app may set its status bar a millisecond after its window
        // appears -- so with the handler hung on the far side of that call the
        // very first app a run of the launcher started had its one statement
        // arrive with nobody listening, and came up squeezed into a strip down
        // the left of an upright screen. Every later launch was right, and for
        // a reason that hid the bug: the block is a process-wide slot that the
        // previous launch had already filled, so only the first app of a run
        // was ever wrong.
        //
        // Handing it in early does not turn the host early -- see the
        // adopt below for what that costs. The guest is inside a message send
        // when it speaks and the runtime answers that by hopping to the main
        // queue, which is this thread, blocked in launch:; the turn therefore
        // happens after the boot has finished and the guest exists, which is
        // exactly where it happened on the second and later launches.
        //
        // An app of this era is not rotated by UIKit -- it draws its scene the
        // way round it wants and sets the status bar to match -- so its own
        // call is the only statement that describes the drawing. The
        // Info.plist is what to turn to before it has spoken, and the two can
        // disagree: an app may declare LandscapeRight and draw for the other
        // one.
        Ios32Runtime.setOrientationHandler { mask in
            MainActor.assumeIsolated {
                guard Ios32Runtime.isRunning() else { return }
                // Not at once while a presentation or a dismissal is under
                // way in the guest's windows; see HostTurnWait.
                HostTurnWait.turn(to: mask)
            }
        }
        // And the bars of a controller the guest builds after the launch-time
        // sweeps have run -- a game may make a menu's navigation controller the
        // first time the menu is opened, and a bar that sweep never reached is
        // translucent, which puts the screen under it behind it rather than
        // below it. See GuestTransition.settleGuestBars.
        Ios32Runtime.setChromeHandler {
            MainActor.assumeIsolated {
                guard Ios32Runtime.isRunning() else { return }
                GuestTransition.settleGuestBars()
            }
        }
        // And the guest hiding or showing its own status bar, which the
        // host's follows over a guest the display's shape: hidden where the
        // guest hides its own, laid over the guest's own band where it shows
        // it. Asked at once rather than at the follower's next tick, so the
        // two bars change together. See HostStatusBar.
        Ios32Runtime.setStatusBarHandler { _ in
            MainActor.assumeIsolated {
                guard Ios32Runtime.isRunning() else { return }
                GuestChromeWindow.shared.controls.reconsiderTheHostsBar()
            }
        }
        // And a guest that turns the main run loop from inside its own launch,
        // which is the card's other way down. The card is taken down below
        // when `launch` returns, and for most apps that is the only moment
        // there is -- but an engine of the iPhone OS 2 years runs its whole
        // game loop inside -applicationDidFinishLaunching:, so `launch`
        // returns when the session ends and the card stood over the game,
        // dimming it and taking every touch, for as long as it was played.
        //
        // The turn rather than the first frame the guest presents. A touch
        // reaches a guest that has not returned only through a run loop it
        // turns itself, so the turn is the moment the card starts costing
        // something: before it nothing can be pressed whatever has been
        // drawn, and a splash drawn once at the top of a long launch is
        // exactly what the card is there to stand over. And it is what an
        // alert shown from inside the launch and waited on looks like too,
        // which draws no frame at all and cannot be answered through a card
        // at the alert's own level.
        //
        // Called on the main thread, inside `launch`, and hide() does nothing
        // the second time: an app that turns the loop for a moment and then
        // returns loses its card a little early and is met below by a hide
        // that finds no window.
        //
        // And the settle that waits for `launch` to return, for the same
        // reason: for that engine it waited for the session to end. The app's
        // Info.plist asks for a landscape and the host turned to it before
        // the boot, but everything that puts the guest's window the same way
        // round is below the return -- so its upright window stood unturned in
        // the middle of a landscape screen and the game was played on its
        // side. See settleTheLaunch, which this and the return share.
        var settledAtItsTurn = false
        Ios32Runtime.setRunsInLaunchHandler { [weak self] in
            MainActor.assumeIsolated {
                LaunchIndicatorWindow.hide()
                guard let self, self.running === app, Ios32Runtime.isRunning() else { return }
                NSLog("ios32: settling the launch at its first turn of the run loop, "
                      + "which is as far as it may ever get")
                settledAtItsTurn = true
                self.settleTheLaunch(of: app)
            }
        }
        // And a settle the runtime asks for itself, when the rotation question
        // reached a guest too busy to answer it and has to be put again.
        Ios32Runtime.setSettleHandler {
            MainActor.assumeIsolated {
                guard Ios32Runtime.isRunning() else { return }
                GuestTransition.settleGuestWindows()
            }
        }
        // And a window of the guest's that the core now keeps upright, or no
        // longer: the guest has framed it, turned a view straight in it or
        // added one -- a library's notice in a window of its own, framed as
        // the upright screen with its panel turned for the landscape it was
        // told. Placed again at once, without a resize, rather than at the
        // follower's next tick, so the panel is never seen on its side. See
        // GuestTransition.staysUpright.
        Ios32Runtime.setUprightWindowHandler { w in
            MainActor.assumeIsolated {
                guard Ios32Runtime.isRunning() else { return }
                GuestTransition.placeAgain(w)
            }
        }
        // And a guest that has exited with a failing status. On a device that
        // ends the process; here the session is what ends, and the alert is
        // the difference between an app that stopped and a screen that froze.
        // When an engine throws while a scene is loading and Mono exits 1, what
        // a person sees without this is a loading screen for as long as they
        // care to wait.
        Ios32Runtime.setGuestExitedHandler { [weak self] status in
            MainActor.assumeIsolated {
                guard let self, Ios32Runtime.isRunning() else { return }
                // A standalone app's exit is its process's, as it was on a
                // device: there is no list to say anything over.
                if Ios32Runtime.isStandalone() {
                    self.stop(then: { exit(Int32(status)) })
                    return
                }
                self.say(LauncherMessage(
                             title: "アプリが停止しました".localised,
                             message: String(format: "アプリ自身が終了を求めました（終了コード %d）。".localised,
                                             Int(status))),
                         afterStopping: true)
            }
        }
        // Fixed for the length of the session, like the settings around it.
        // Nothing can move any of them while an app runs anyway: the pickers
        // are in the 設定 tab, and the tab bar is behind the guest and hidden
        // besides -- so every change a person makes is a change to the next
        // launch, and there is no moment at which it could be applied late.
        //
        // Which is why the ones below go through launch: as well. Each was a
        // static read the first time the runtime wanted it, so the second app
        // launched inside one run of the launcher quietly kept the first one's
        // value -- a setting that works until someone changes it without
        // quitting, which is the way it would actually be used. See
        // audioSetQueueDepthMs and setQuarantineBudget.
        //
        // `GuestTransition.fit` used to be handed over here with them and is
        // set in `launch` above now, a transition earlier. It had to move: the
        // first thing a session puts on the glass is the app's own launch image
        // behind the progress card, that picture is placed by the same
        // arithmetic the guest's window is, and the arithmetic reads `fit` --
        // so from here it would have given every session's first picture the
        // *previous* session's shape. See LaunchIndicatorWindow.splash.
        //
        // The expanded screen, whose size is measured now rather than named
        // as a constant: it is the safe area, the whole of the display that
        // is not the system's -- see GuestTransition.safeAreaSize -- and
        // every display and every orientation has a different one. The
        // launcher's strip is not taken out of it: told the safe area, the
        // guest is given all of it and the way out sits over its picture,
        // pressed by a hold (GuestTransition.controlsOverlap). Nothing is told
        // if the setting is off or if the picture is being fitted to a shape,
        // in which case the app is told the screen its own launch images
        // claim, which is the rule iOS itself applies.
        let want = expandedForThisDevice && screen == .automatic
            ? (GuestTransition.safeAreaSize() ?? .zero) : .zero
        Ios32Runtime.setExpandedScreen(want)
        // And which libxml2, for the same reason: read at this launch and no
        // other. The runtime still loads バンドル版 for an app ホスト版 cannot
        // answer whole, so this is a preference and not a promise.
        Ios32Runtime.setHostLibxml2(libxml2 == .host)
        // And what the store says, which an app asks as it starts and seldom
        // again.
        Ios32Runtime.setPaymentsAllowed(paymentsAllowed)
        let ok = Ios32Runtime.launch(app,
                                     engine: effectiveEngine(for: app).runtimeValue,
                                     renderer: renderer.runtimeValue,
                                     audioBackend: audioBackend.runtimeValue,
                                     haptics: haptics.runtimeValue,
                                     audioMs: audio,
                                     quarantineMB: quarantine.megabytes,
                                     progress: { stage, fraction in
                                         // Localised here rather than where it
                                         // is written: the stages are named in
                                         // guest_runtime.mm, which has no
                                         // bundle of its own to look them up
                                         // in, and this is the boundary where
                                         // the launcher's own language starts.
                                         // Without it the bar reads Japanese
                                         // to an English reader, which is what
                                         // it did.
                                         LaunchIndicatorWindow.progress(
                                             stage: stage.localised,
                                             fraction: fraction)
                                     },
                                     error: &error)
        starting = false
        // The moment the thread is back: what is left on the screen is either
        // the guest or the way back to the list, and neither wants a spinner
        // over it.
        LaunchIndicatorWindow.hide()
        guard ok else {
            // In the log too, and whatever the reason. The alert below is
            // read once and dismissed, and a device log is all an agent
            // diagnosing it afterwards gets: without this a failed launch
            // leaves lines that end at "boot: opening image", with the words
            // that said why gone with the alert. Through "%@" rather than as
            // the format itself, because the reason quotes paths and an app's
            // own strings, and a "%" in either would be read as a conversion.
            NSLog("%@", "ios32: could not launch \(app.identifier): "
                  + ((error as String?) ?? "no reason given"))
            // Back the way the back button goes, and the words after it. The
            // transition ran before the boot did, so a failure is met by
            // someone looking at a black screen with a bar across the top
            // rather than at the list they tapped from -- and leaving them
            // there with an alert over it would be the worst answer available.
            // stop() is what puts them back: it pops what is on screen, turns
            // the launcher upright again, and ends a session that launch: has
            // in this case already abandoned.
            let words = LauncherMessage(title: "起動できませんでした".localised,
                                        message: (error as String?)?.localised
                                            ?? "起動に失敗しました".localised)
            stop(then: {
                self.message = words
                then?()
            })
            return
        }
        // A launch that was settled at its first turn of the run loop and has
        // come back with its session over, which is how an engine that runs
        // its whole game inside the launch comes back at all: there is nothing
        // left to settle, and the host has been given back to the list -- see
        // stop -- which adopting this app's orientation again would undo.
        if settledAtItsTurn, !(running === app && Ios32Runtime.isRunning()) {
            then?()
            return
        }
        // And one that was settled there and came back with the app still up
        // -- it turned the loop for a splash, or an alert -- is settled again,
        // for whatever it built afterwards. That costs nothing where nothing
        // moved: a window already in its place is not placed, a root already
        // measured is not measured and a view already laid out and drawn is
        // neither again.
        settleTheLaunch(of: app)
        then?()
    }

    /// What is owed a guest once its launch is over: the host turned the way
    /// the app has said, its windows given the guest's screen, laid out and
    /// drawn.
    ///
    /// From `boot`, when `launch` returns -- and from inside the launch, at
    /// the first turn the guest takes of the main run loop there, because a
    /// launch that turns the loop may never return (see the runs-in-launch
    /// handler in `boot`). There it runs inside a guest call on the main
    /// thread, which is where every part of it already ran from: the guest's
    /// own -setStatusBarOrientation: is answered with the first two lines, and
    /// a wait lays the windows out (see pumpDuringGuestWait).
    ///
    /// `starting` goes with it, so that a window the guest raises from here on
    /// is given the guest's screen as it appears: the app is past whatever it
    /// was building when the bounds were kept from it, or it never will be.
    private func settleTheLaunch(of app: Ios32AppEntry) {
        starting = false
        // Again, for the app that named the other landscape while it started:
        // orientationsFor: prefers the guest's own -setStatusBarOrientation:
        // over the plist, and that call is made during the launch above. The
        // first turn is in launch, before any of the guest's code ran, and says
        // why it has to be there.
        HostOrientation.adopt(HostOrientation.mask(for: app))
        // Whatever the guest raised while the thread was inside it. Each was
        // put in its place as it appeared -- every window posts
        // didBecomeVisible on its way up and GuestChrome hears it, which is the
        // one kind of pass of ours that still happens during a boot -- and left
        // at the size the app made it. This is where they are given the guest's
        // screen, which could not be done until now.
        GuestTransition.settleGuestWindows()
        // And laid out where they now are, still inside the turn of the run
        // loop the launch was. On a device the commit that lays a new window
        // out comes before any timer the app scheduled in its launch
        // callbacks; here UIKit would come to it later, and a draw timer that
        // comes first draws a game its -layoutSubviews has not made yet. After
        // the settle and not before: laid out at the size it was adopted with,
        // then again turned, an app that starts its engine from -layoutSubviews
        // starts it twice.
        //
        // And drawn, by the same call and for the same reason: the commit lays
        // out and then displays, so a view's first -drawRect: comes before
        // those timers too, and an app whose launch waits on a flag the end of
        // that -drawRect: sets waits for good if a timer of its own gets in
        // first. See ObjCBridge::displayGuestWindows.
        Ios32Runtime.layOutGuestWindows()
        // ...and again once the rotation the line above may have started has
        // finished, because everything was measured against the screen as it
        // was before it turned. The push's completion used to be where this
        // happened, and it is the same wait.
        DispatchQueue.main.asyncAfter(deadline: .now() + GuestTransition.duration) {
            guard self.running === app else { return }
            GuestTransition.settleGuestWindows()
            // And from here on the guest is turned with the device, among the
            // orientations its rule allows: the turn this launch asked for
            // has been made by now. See HostFollow.
            HostFollow.begin()
        }
    }

    func stop() {
        stop(then: nil)
    }

    /// `then` runs once the guest is off the screen and its session is down,
    /// and never if no guest is running. Not private, for GuestCrawler.
    func stop(then: (() -> Void)?) {
        guard running != nil else { return }
        // A restart still on its way to the boot has no session to start any
        // more. See restart.
        relaunching?.invalidate()
        relaunching = nil
        // The launch card, if this session never got as far as a guest: the
        // way out can be pressed while an app is being converted on its way to
        // starting, and nothing else would take the card down. A no-op
        // otherwise -- a boot that finished took it down itself.
        LaunchIndicatorWindow.hide()
        // Read before the state change and not after it: `openedFrom` follows
        // the running app's icon and there is no running app in a moment. It is
        // whatever the grid last said, so for a session that turned the screen
        // it is where the icon is now rather than where it was tapped.
        let to = openedFrom
        // Cleared first so the backdrop slides out with the guest instead of
        // vanishing from under it; the session itself is not stopped until
        // the guest is off screen, which is also what keeps the last frame of
        // the animation showing a live app rather than a frozen one.
        //
        // The rectangle stays until the end of the animation for the same
        // reason: SwiftUI removes the backdrop with the transition it was last
        // given, and taking it away in this breath would take that with it.
        withAnimation(.easeIn(duration: GuestTransition.duration)) { running = nil }
        GuestTransition.pop(to: to) {
            self.openedFrom = nil
            Ios32Runtime.stop()
            // The root back at the level it has whenever no guest runs, now
            // that the guest's windows are down: a window that is given a
            // level while others at that level are up has no promised place
            // among them, and the root's is behind.
            // Every session ends here -- the way out, a guest that stopped or
            // exited by itself, a launch or a conversion that failed -- but a
            // restarted one, which startAgain ends with the same lines and no
            // pop, so these are the two places it is owed.
            //
            // Unless the next session has begun already. An app tapped while
            // this one was still sliding off has had its push, and the root
            // is that session's to keep down.
            if self.running == nil { GuestTransition.restoreLauncherRoot() }
            // And what was worked out about this app before its boot, which is
            // nobody's now -- unless it is the next session's, for the same
            // reason. And the status bar asked of the list again, now that the
            // guest's windows -- which were the topmost once the overlay went
            // -- are down too: the next boot measures the room a phone app is
            // told under it. See GuestChromeWindow.hide.
            if self.running == nil {
                GuestTransition.shapeBeforeTheBoot = nil
                GuestTransition.giveTheListItsBarBack()
            }
            // Back to following the phone, only once the guest is gone:
            // widening while its window is still on screen would animate the
            // two rotations against each other. Not `.portrait` any more --
            // the list goes where the phone is, and a landscape app launched
            // from a landscape list now needs no turn at all. And the guest no
            // longer followed with the device, unless the next session has
            // begun already.
            if self.running == nil { HostFollow.end() }
            HostOrientation.adopt(.allButUpsideDown)
            then?()
        }
    }

    /// Ends this session and starts the same app again, going straight to the
    /// launch card with nothing of the list in between.
    ///
    /// A whole session ended and another begun, as before: the guest is a
    /// whole UIKit app that has built its own object graph, and the runtime
    /// has one teardown and one launch. What a person sees is no longer a
    /// quit and a launch, though. It was: the app shrank back into its icon,
    /// the list was there for a moment, and the app grew out of the icon
    /// again -- the pop and the push every session gets, with the list
    /// between them, because the restart was stop(then:) handing over to
    /// launch. Now `running` stays this app throughout, so the black behind a
    /// guest, the hidden tab bar and the way out stay where they are; the
    /// guest goes from under the launch card, which comes up at once with the
    /// app's launch image behind it, and the next boot fills the card's bar.
    /// See startAgain.
    ///
    /// On the turn after the question rather than inside its answer: the
    /// overlay the question was asked in is taken down and made again.
    ///
    /// On top of a conversion or an install it is what it was -- the stop,
    /// the list, and launch's refusal of either -- since the boot could not
    /// be started anyway: the conversion cannot be stopped half way. The app
    /// is read before the stop, because a moment later there is no running
    /// app to ask.
    func restart() {
        guard let app = running else { return }
        guard converting == nil, installing == nil else {
            stop(then: { [weak self] in self?.launch(app) })
            return
        }
        relaunching?.invalidate()
        let now = Timer(timeInterval: 0, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.startAgain(app) }
        }
        RunLoop.main.add(now, forMode: .common)
        relaunching = now
    }

    /// The restart: the session ended as stop() ends one and the next begun
    /// as launch begins one, with neither the pop nor the push, and with
    /// `running` left as it is.
    private func startAgain(_ app: Ios32AppEntry) {
        relaunching = nil
        guard running === app else { return }
        // The end of the session: what stop()'s pop completes with, but the
        // pop and the list. The overlay down -- its controls, its follower,
        // and the status bar given back as the list has it, which the next
        // boot measures the room it tells an app from -- the session stopped,
        // the root back at the level it has whenever no guest runs, and what
        // was worked out about this app before its boot forgotten.
        LaunchIndicatorWindow.hide()
        GuestChromeWindow.shared.hide()
        HostFollow.end()
        Ios32Runtime.stop()
        GuestTransition.restoreLauncherRoot()
        GuestTransition.shapeBeforeTheBoot = nil
        GuestTransition.giveTheListItsBarBack()
        // The start of the next: what launch does before its boot, but the
        // push and the change of `running`. Turned to suit the app as launch
        // turns it, from the app's own Info.plist now that the stop has
        // forgotten what the guest said, and not by way of the list's own
        // orientation, which the stop would have turned to first. The way the
        // device is held is the scene's now, the app's own as it ran.
        Ios32Runtime.setHeldOrientation(HostOrientation.current.rawValue)
        HostOrientation.adopt(HostOrientation.mask(for: app))
        Ios32Runtime.settleCameraAccess(for: app) { [weak self] in
            guard let self, self.running === app else { return }
            GuestTransition.fit = self.screen
            GuestTransition.shapeBeforeTheBoot = self.shapeBeforeTheBoot(of: app)
            // What the push does before it slides anything: the root under
            // wherever the guest will put a window. And the overlay up again
            // for this session, which GuestChrome does for a launch when
            // `running` changes.
            GuestTransition.lowerLauncherRoot()
            GuestChromeWindow.shared.showAgain()
            // The screen a restart goes to: the launch card, saying the phase
            // the boot opens on, over the app's own launch image. At once,
            // where a launch raises it at the end of its push.
            LaunchIndicatorWindow.show(title: app.title, for: app,
                                       phase: app.state == .notLowered ? .converting : .starting)
            // The boot from a timer, as launch starts it and for its reason,
            // and a push's length after the stop, which is the least there
            // ever was between a session's stop and the next boot: by then
            // UIKit has run what it keeps for after its commits -- the stopped
            // guest's -viewDidDisappear: among them, which must come before
            // the session is taken apart (see g_closing in guest_runtime.mm)
            // -- and the status bar given back has had the time a launch's
            // push gives it, before the boot measures the room from it.
            let start = Timer(timeInterval: GuestTransition.duration, repeats: false) { _ in
                MainActor.assumeIsolated {
                    self.relaunching = nil
                    guard self.running === app else { return }
                    self.prepare(app, then: nil)
                }
            }
            RunLoop.main.add(start, forMode: .common)
            self.relaunching = start
        }
    }

    /// A guest that ended its own session, either just now or in the process
    /// before this one.
    ///
    /// The way out is the way the back button goes: the runtime has one
    /// teardown and this is not a second one. What is different is only that
    /// nobody asked for it, so it is followed by an explanation.
    private func guestStopped(_ crash: Ios32Crash, title: String) {
        say(LauncherMessage(title: title,
                            message: Self.said(crash, times: Self.timesInARow(crash))),
            afterStopping: true)
    }

    /// Words for the person, put up once the guest is out of the way.
    ///
    /// The alert has to wait for the guest to go. A guest is a whole UIKit app
    /// with a key window of its own above the launcher's, so anything the
    /// launcher puts up underneath it is put up in the dark -- and the first
    /// moment the list is the thing on screen is the end of the pop.
    private func say(_ words: LauncherMessage, afterStopping: Bool) {
        guard afterStopping, running != nil else {
            message = words
            return
        }
        stop(then: { self.message = words })
    }

    /// How many runs in a row this app has ended in the same place.
    ///
    /// Two is worth saying where one is not: an app that dies at the same
    /// address every time will not come up on the fourth attempt either, and
    /// finding that out by trying is the part worth sparing someone. Reset the
    /// moment the place changes, because a different fault is a different
    /// story -- usually a better one, since it means something did get further.
    /// Where this app's record is kept. One place, because a delete has to be
    /// able to find it again -- see removeGuestData.
    private static func crashKey(_ identifier: String) -> String {
        "crash." + identifier
    }

    private static func timesInARow(_ crash: Ios32Crash) -> Int {
        let key = crashKey(crash.identifier)
        let before = UserDefaults.launcher.dictionary(forKey: key)
        let same = before?["where"] as? String == crash.detail
        let times = same ? ((before?["count"] as? Int) ?? 1) + 1 : 1
        UserDefaults.launcher.set(["where": crash.detail, "count": times], forKey: key)
        return times
    }

    /// What to tell someone whose app stopped by itself.
    ///
    /// Each sentence names how it stopped, because the failures leave a person
    /// in different places: after the two the emulator catches the launcher is
    /// still there, and after the one it cannot they are looking at a launcher
    /// that went away and came back.
    private static func said(_ crash: Ios32Crash, times: Int) -> String {
        let said: String
        switch crash.kind {
        case .memoryFault:
            said = "%@ が、領域外のメモリへのアクセスを行ったため停止しました。".localised(crash.title)
        case .exception:
            said = "%@ の中で処理できない例外が発生したため停止しました。".localised(crash.title)
        case .fatalSignal:
            said = "前回 %@ を動作させた際に、本エミュレータが異常終了しました。".localised(crash.title)
        // The runtime may grow a kind before this does, and a crash with no
        // words is still better reported than swallowed.
        @unknown default:
            said = "%@ が停止しました。".localised(crash.title)
        }
        let again = times >= 2
            ? "このアプリは %d 回続けて同じところで停止しています。".localised(times) : nil
        return [said, again, crash.detail].compactMap { $0 }.joined(separator: "\n\n")
    }
}
