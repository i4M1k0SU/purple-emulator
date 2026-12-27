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
    @ObservedObject private var menu = StandaloneMenu.shared
    /// Set once the app has been asked to start: what a message closes from
    /// then on is the process.
    @State private var started = false
    /// Whether the person is asked, before the app starts, if it is to be converted again.
    @State private var askingToConvert = false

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
            .background {
                // A view of its own, for its question not to be the message's above.
                Color.black.convertAgainQuestion(model.apps.first?.title, isPresented: $askingToConvert) {
                    launch(convertingAgain: true)
                } cancel: {
                    launch(convertingAgain: false)
                }
            }
            // Chosen of a running app: asked over it.
            .onChange(of: menu.chosen) { chosen in
                guard chosen, started else { return }
                menu.chosen = false
                model.askToConvertTheRunningAppAgain()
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
        // One that has not been converted yet is about to be.
        if menu.chosen, let app = model.apps.first, model.canReconvert(app) {
            askingToConvert = true
        } else {
            launch(convertingAgain: false)
        }
    }

    private func launch(convertingAgain: Bool) {
        menu.chosen = false
        started = true
        model.launchTheOneApp(convertingAgain: convertingAgain)
    }

    private func closed() {
        model.message = nil
        if started { exit(0) }
        start()
    }
}
