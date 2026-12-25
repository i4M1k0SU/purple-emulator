// What Settings show of the engine for each state of the JIT, asked of the
// launcher's own file: ios32/JitState.swift, compiled with this one and
// nothing else of the app.
//
//   swiftc -parse-as-library -D IOS32_JIT ios32/JitState.swift tools/jit_row_check.swift
//   swiftc -parse-as-library              ios32/JitState.swift tools/jit_row_check.swift
//
// The first is the build with the JIT: a line a state and a "StikDebug
// installed" answer, with the row and, where there is a button, the address
// it opens. The second is the build without, which has no button to ask
// about: the rows alone. tests/checks/launcher.py compiles and runs both
// (check_the_button_that_opens_the_debugger_is_the_jit_builds).

import Foundation

@main
enum JitRowCheck {
    static let states: [(String, JitState)] = [
        ("not built", .notBuilt),
        ("never", .never("signed without get-task-allow")),
        ("waiting for a debugger", .waitingForDebugger(.debugger)),
        ("waiting for a debugger that prepares the buffer", .waitingForDebugger(.debuggerToPrepare)),
        ("waiting while the buffer is made", .waitingForDebugger(.nothing)),
        ("ready", .ready("two views")),
        ("failed", .failed("the test block answered 0")),
    ]

    /// The row, and for a picker whether it can be changed: where it cannot,
    /// it is held at the interpreter (SettingsSections.enginePicker).
    static func word(_ row: JitState.Row) -> String {
        switch row {
        case .picker, .waiting:
            return row.choosable ? "the picker" : "the picker, held at the interpreter"
        case .nothing: return "nothing"
        }
    }

    static func main() {
        for (name, state) in states {
#if IOS32_JIT
            for installed in [true, false] {
                let button = state.enablerURL(installed: installed, bundleIdentifier: "jp.example.app", pid: 4321)
                print("\(name) | StikDebug \(installed ? "installed" : "not installed") | \(word(state.row)) | "
                      + (button.map { "a button to \($0.absoluteString)" } ?? "no button"))
            }
#else
            print("\(name) | \(word(state.row))")
#endif
        }
    }
}
