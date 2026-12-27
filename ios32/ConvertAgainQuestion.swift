import SwiftUI

extension View {
    /// The question before an app is converted again: of the launcher's long-press menu, and
    /// of the one a standalone app has on the home screen (StandaloneMenu).
    ///
    /// The time is the one thing worth saying before rather than after: a person who
    /// expected a moment would take a stalled phone for a broken one. Naming no app below
    /// the title, unlike the delete question: what this costs is the same whichever icon
    /// asked. An alert, as that one is and for its reason: a confirmation dialog with
    /// nothing to point at is a narrow panel on iOS 26 and later with no Cancel in it.
    func convertAgainQuestion(_ title: String?, isPresented: Binding<Bool>, convert: @escaping () -> Void,
                              cancel: @escaping () -> Void = {}) -> some View {
        alert(title.map { "Convert “%@” again?".localised($0) } ?? "", isPresented: isPresented) {
            // The default button, drawn with the most weight: converting again is what the
            // question was raised to do.
            Button("Convert again".localised, action: convert)
                .keyboardShortcut(.defaultAction)
            Button("Cancel".localised, role: .cancel, action: cancel)
        } message: {
            Text("The app is converted again. For some apps this can take a while.".localised)
        }
    }
}
