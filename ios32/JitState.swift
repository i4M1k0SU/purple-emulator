import Foundation

/// Whether this process can run a guest's code in the JIT, as the runtime
/// answers it (+[Ios32Runtime jitState]; core/host/jit_probe.h says what each
/// is). The runtime's own kind is closed and so is this: every place that
/// reads either says what it does for each case, and none has a default.
///
/// The words are the runtime's, in English, for a log. Nothing shows them.
///
/// In a file of its own, which needs nothing but Foundation: what Settings
/// show of the engine is decided here and nowhere else, and a check compiles
/// this file by itself and asks it (tools/jit_row_check.swift).
enum JitState: Equatable {
    /// This build has no JIT in it.
    case notBuilt
    /// This copy cannot run generated code however long it waits.
    case never(String)
    /// A device's build with the JIT, waiting for a debugger; with what
    /// would end the wait.
    case waitingForDebugger(Wanted)
    /// The code buffer is mapped and a block was run from it.
    case ready(String)
    /// A debugger was there and it could still not be done.
    case failed(String)

    /// What a waiting JIT is waiting for, which is what a person can do
    /// about it.
    enum Wanted: Equatable {
        /// A debugger to attach. On this phone that is all it takes.
        case debugger
        /// A debugger that prepares the memory code runs from, which is what
        /// it takes where TXM guards code signing: one that only attaches is
        /// not enough there.
        case debuggerToPrepare
        /// Nothing: a debugger is attached, and the code buffer is being
        /// made through it.
        case nothing
    }

    /// What the settings show of the engine.
    enum Row {
        /// JIT / Interpreter, to choose between.
        case picker
        /// The same picker held at Interpreter and greyed, which is what
        /// every launch runs in until a debugger has attached, with the
        /// button that opens StikDebug under it where it can be opened.
        case waiting
        /// Nothing at all: no "How apps run" section, not even its heading.
        case nothing

        /// Whether the picker can be changed: only where the JIT is ready.
        /// Where it waits, the picker shows the engine a launch will run in,
        /// which is the interpreter, and takes no choice.
        var choosable: Bool {
            switch self {
            case .picker: return true
            case .waiting, .nothing: return false
            }
        }
    }

    /// The picker where there is a choice to make; the picker held at the
    /// interpreter where there will be one once a debugger has attached; and
    /// nothing where there never will be in this process -- a build without
    /// the JIT, a copy that cannot run one, and one that tried and failed,
    /// whose reason is in the log and is nothing a person can act on from
    /// this screen.
    var row: Row {
        switch self {
        case .ready: return .picker
        case .waitingForDebugger: return .waiting
        case .notBuilt, .never, .failed: return .nothing
        }
    }
}

#if IOS32_JIT
/// The button that has StikDebug attach, which only a build with the JIT has:
/// a build without it has none of this, not the scheme's name and not the
/// function.
extension JitState {
    /// The scheme StikDebug answers to. The system is asked whether anything
    /// does (canOpenURL, which needs the scheme among the bundle's
    /// LSApplicationQueriesSchemes -- and it is, in this build's Info.plist
    /// alone), and that answer is `installed` below.
    static let enablerScheme = "stikdebug"

    /// Where the button leads, and whether there is a button at all: nil is
    /// none. One function of the state and of whether StikDebug is installed,
    /// so that the button cannot be anywhere this does not say.
    ///
    /// It is there only while the JIT is waiting for a debugger to come, and
    /// only where StikDebug can be opened. Not while one is attached and the
    /// buffer is being made through it. Not once the JIT is ready, by whatever
    /// means -- this button, another app that enables JIT, a debugger of any
    /// kind on a phone where attaching is enough: the state is ready then,
    /// the row is the picker, and nothing is left to enable. Not where the
    /// copy can never run a JIT or tried and failed, where StikDebug would
    /// change nothing. And not where it is not installed, where the button
    /// would do nothing at all.
    ///
    /// The address is StikDebug's own: enable-jit, for the bundle and the
    /// process this is, and with its universal.js only where the debugger is
    /// to prepare the code buffer -- elsewhere its attaching is all that is
    /// needed and no script is named.
    func enablerURL(installed: Bool, bundleIdentifier: String, pid: Int32) -> URL? {
        switch self {
        case .waitingForDebugger(let wanted):
            guard installed else { return nil }
            let script: [URLQueryItem]
            switch wanted {
            case .debugger: script = []
            case .debuggerToPrepare: script = [URLQueryItem(name: "script-name", value: "universal.js")]
            case .nothing: return nil
            }
            var address = URLComponents()
            address.scheme = Self.enablerScheme
            address.host = "enable-jit"
            address.queryItems = [URLQueryItem(name: "bundle-id", value: bundleIdentifier),
                                  URLQueryItem(name: "pid", value: String(pid))] + script
            return address.url
        case .notBuilt, .never, .ready, .failed:
            return nil
        }
    }
}
#endif
