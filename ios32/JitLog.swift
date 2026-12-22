#if IOS32_JIT
import Foundation

/// NSLog, for the launcher's Swift in a build with the JIT.
///
/// Foundation's writes a line to the log's file only while no debugger is
/// attached, and a build with the JIT is the one build a debugger other than
/// Xcode's attaches to -- that is how its JIT is enabled. The runtime has an
/// NSLog of its own for that, which writes the line where Foundation's would
/// not (core/host/log_under_debugger.h), and this is the same
/// for the Swift: a function of this module is found before Foundation's of
/// the same name, so every NSLog of the launcher comes here and nothing that
/// calls one is changed.
///
/// A build without the JIT has neither, and its NSLog is Foundation's.
func NSLog(_ format: String, _ arguments: CVarArg...) {
    withVaList(arguments) { Ios32LogV(format, $0) }
}
#endif
