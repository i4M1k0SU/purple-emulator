import CoreHaptics
import SwiftUI
import UIKit

// The launcher's settings: what each can be, what was chosen, and where it is
// kept.
//
// In a file of its own, which needs nothing of the runtime, because it is the
// model of two screens. The launcher's is LauncherModel, which is this and what
// a launcher is besides. The other is the add-on's page in the Settings app
// (tweak/settings/PurpleAddonSettings.swift), which is compiled from this file and
// SettingsSections.swift and writes the same keys for the standalone apps to
// read (docs/addon.md). Each of the two says what UserDefaults.launcher is.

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
        case .interpreter: return "Interpreter".localised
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
}

/// Which implementation answers the guest's OpenAL calls.
///
/// Unlike the renderer, this is not a choice between something that works and
/// something that does not: OpenAL still works, and is the default for that
/// reason. It has been deprecated since iOS 9, though, and the only way to
/// find out whether a replacement is good enough is to run the same app both
/// ways on the same phone. See core/src/al_engine.mm.
///
/// AVAudioEngine first, as the picker in Settings has them, and OpenAL the
/// default all the same: the order is the picker's, the default is
/// `SettingsModel.init`'s and resetSettings', and neither says anything of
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
    /// be a control that changes nothing, so Settings leaves it out, and a guest's
    /// request is the vibrate sound it always was whatever was saved -- a
    /// value that can arrive with a backup restored from a phone. Asked of
    /// Core Haptics because that is the one question the system answers about
    /// the hardware; UIFeedbackGenerator only ever says nothing.
    static let tapticAvailable = CHHapticEngine.capabilitiesForHardware().supportsHaptics

    var id: Int { rawValue }
    var label: String {
        switch self {
        case .vibration: return "Vibration".localised
        case .taptic: return "Taptic"
        }
    }
}

/// Which libxml2 answers an app that links it.
///
/// Automatic, the default, is the host's libxml2 through the bridge, which keeps
/// a copy of the tree in guest memory in the layout the app reads and carries
/// what the app writes there back. Bundled is the library itself, built for
/// armv7, shipped in the launcher's bundle and loaded beside the app as guest
/// code, so the tree the app reads at its own offsets is the tree the library
/// wrote. The first only covers the names the bridge has, so it is used only
/// for an app that asks for nothing else -- the runtime checks that at launch
/// and loads the library itself for any other. A choice is saved by its number.
enum Libxml2Choice: Int, CaseIterable, Identifiable {
    case automatic = 1
    case bundled = 0

    var id: Int { rawValue }
    var label: String {
        switch self {
        case .automatic: return "Automatic".localised
        case .bundled: return "Bundled".localised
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
    /// Automatic is a word and the catalog has it. "3:2" is a ratio written the
    /// same in both languages, so it is not in there -- for the reason Metal
    /// and OpenGL ES are not.
    var label: String {
        switch self {
        case .automatic: return "Automatic".localised
        case .threeToTwo: return "3:2"
        }
    }
}

/// How much audio is kept ready ahead of the speaker.
///
/// Depth and latency are one number here, not two: what the guest has already
/// produced sits in front of what it produces next, so the queue is exactly
/// how far the sound runs behind the picture. Which makes this the rare
/// setting where more is not better. The standard is about the delay the era's own
/// AudioQueue took to start, and a rhythm game's chart was written against
/// that delay -- its notes land where they land because of it.
///
/// A deeper one is for the other failure. Measured on the phone, a guest playing a song
/// can drop nothing at all while it plays and twice run its queue down to one
/// slice at a scene change, where the extra depth would have been room to
/// spare. It costs a tenth of a second between the note seen and the note
/// heard, for the whole song rather than for the transition -- so it is
/// offered rather than chosen, and the footer in Settings says which way it cuts.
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
/// So the trade here is the opposite way round from "Audio buffer": more is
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

/// The settings as they stand, and the only way to change one.
@MainActor
class SettingsModel: ObservableObject {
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
    @Published var jitState: JitState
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
    /// Whether that is this host's to say. The App Store says it to a
    /// standalone app; see AddonSettings.
    var answersForPayments: Bool { true }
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

    init(jitState: JitState) {
        engine = Self.saved(Self.engineKey, or: .jit)
        self.jitState = jitState
        renderer = Self.saved(Self.rendererKey, or: .metal)
        showSystemInfo = UserDefaults.launcher.bool(forKey: Self.systemInfoKey)
        audioBackend = Self.saved(Self.audioBackendKey, or: .openAL)
        haptics = Self.saved(Self.hapticsKey, or: .vibration)
        libxml2 = Self.saved(Self.libxml2Key, or: .automatic)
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

    func choose(quarantine: Quarantine) {
        self.quarantine = quarantine
        UserDefaults.launcher.set(quarantine.rawValue, forKey: Self.quarantineKey)
    }

    func choose(showSystemInfo: Bool) {
        self.showSystemInfo = showSystemInfo
        UserDefaults.launcher.set(showSystemInfo, forKey: Self.systemInfoKey)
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
        choose(libxml2: .automatic)
        choose(paymentsAllowed: false)
        choose(screen: .automatic)
        choose(audio: AudioDepth.standard)
        choose(quarantine: .standard)
        choose(showSystemInfo: false)
        choose(expanded: false)
        choose(padOptimised: false)
    }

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
            && libxml2 == .automatic && !(answersForPayments && paymentsAllowed)
            && screen == .automatic
            && audio == AudioDepth.standard
            && quarantine == .standard && !showSystemInfo
            && !expanded && !padOptimised
    }

    /// What was saved under `key`, or `fallback` when nothing was.
    ///
    /// Every setting is stored as its raw Int, so what comes back is a
    /// number a later build may have given away or never had -- and a picker
    /// with nothing selected in it is a worse answer to that than simply
    /// starting where the launcher would have started anyway.
    static func saved<T: RawRepresentable>(_ key: String, or fallback: T) -> T
        where T.RawValue == Int {
        guard let raw = UserDefaults.launcher.object(forKey: key) as? Int else {
            return fallback
        }
        return T(rawValue: raw) ?? fallback
    }
}
