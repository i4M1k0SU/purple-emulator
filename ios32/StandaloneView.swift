import SwiftUI

/// The whole of the screen of a standalone app: a process the system started
/// as one 32-bit app, by the bundle beside it (docs/standalone.md).
///
/// There is no list to come from or go back to. The app is started as the
/// scene comes up, its launch image over the conversion the first time, and
/// when it ends the process ends with it, as it did on the device the app was
/// made for. Leaving it is the system's: the home gesture, and the app
/// switcher.
struct StandaloneView: View {
    @StateObject private var model = LauncherModel()
    /// Set once the app has been asked to start: what a message closes from
    /// then on is the process.
    @State private var started = false

    var body: some View {
        Color.black
            .ignoresSafeArea()
            .persistentSystemOverlays(.hidden)
            .defersSystemGestures(on: .all)
            .guestChrome(model: model)
            .alert(model.message?.title ?? "",
                   isPresented: Binding(get: { model.message != nil },
                                        set: { if !$0 { model.message = nil } })) {
                Button("OK", role: .cancel) { closed() }
            } message: {
                Text(model.message?.message ?? "")
            }
            // A URL of the app's or a document it opens, whether the app was
            // running or was started for it.
            .onOpenURL { Ios32Runtime.openForTheGuest($0, from: nil) }
            .onAppear {
                // What the last run left to say is said first, and the app
                // starts when it has been read.
                if model.message == nil { start() }
            }
    }

    private func start() {
        guard !started else { return }
        started = true
        model.launchTheOneApp()
    }

    private func closed() {
        model.message = nil
        if started { exit(0) }
        start()
    }
}
