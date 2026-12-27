#if IOS32_JIT
import SwiftUI

/// What Settings shows under the engine's picker while a build with the JIT waits
/// for a debugger: a button that opens StikDebug to attach, and the footer
/// that says what it is for. The picker above it is LauncherView's, held at
/// Interpreter and greyed until the JIT is ready (JitState.Row.choosable).
///
/// The whole file is the build with the JIT's. The app is also published
/// without the JIT, and that build is to have nothing of this in it -- not
/// the view, not the address, not the name of the app that attaches -- so
/// the words are in a catalog of their own as well, JIT.xcstrings, which
/// only this build carries.
///
/// The button is there where LauncherModel.enablerURL has an address and
/// nowhere else, which is JitState.enablerURL's to say: the JIT waiting for
/// a debugger to come, and StikDebug installed. When the state becomes
/// ready, by this button or by any other means, the button is gone and the
/// picker can be changed.
struct JitWaitingRows: View {
    @ObservedObject var model: LauncherModel

    var body: some View {
        if let address = model.enablerURL {
            Button("Open StikDebug".localisedForTheJit) {
                model.openEnabler(address)
            }
        }
    }

    /// The section's footer while the JIT waits: one sentence, the same with
    /// the button and without it, since what it says is how JIT is reached
    /// and not what the button does.
    static var footer: String {
        "Start this app through StikDebug and “JIT” can be chosen.".localisedForTheJit
    }
}

extension String {
    /// This line of the JIT build's own English, in the reader's language:
    /// `localised`, from the catalog only that build has.
    var localisedForTheJit: String {
        NSLocalizedString(self, tableName: "JIT", bundle: .host, comment: "")
    }
}
#endif
