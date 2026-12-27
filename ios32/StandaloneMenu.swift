import Combine
import UIKit

/// What a person chose of the menu a standalone app's icon has on the home screen
/// (tweak/standalone/HomeMenu.swift). An item of the app's own is the app's to hear of.
/// Of the add-on's two, one is to have the app converted again; the other says which of
/// the app's code is converted, and starts the app as the icon does.
///
/// The home screen starts the app for it, or brings it forward as it runs, and the
/// question is asked there as the launcher asks it: before the app starts, by
/// StandaloneView, and over the running one, by GuestChromeOverlay.
@MainActor
final class StandaloneMenu: ObservableObject {
    static let shared = StandaloneMenu()
    /// What the types of the add-on's begin with in the Info.plist, and that item's.
    nonisolated static let ours = "jp.i4m1k0su.purple-addon."
    nonisolated static let convertAgain = ours + "convert-again"

    /// It was chosen, and nobody has been asked yet.
    @Published var chosen = false

    func choose(_ item: UIApplicationShortcutItem) {
        if item.type == Self.convertAgain {
            chosen = true
        } else if !item.type.hasPrefix(Self.ours) {
            Ios32Runtime.chooseForTheGuest(item)
        }
    }
}

/// Hears of the menu in a standalone app that has its scene already. The one its scene is
/// made for comes with the scene (Ios32AppDelegate).
final class StandaloneSceneDelegate: NSObject, UIWindowSceneDelegate {
    func windowScene(_ windowScene: UIWindowScene, performActionFor item: UIApplicationShortcutItem,
                     completionHandler: @escaping (Bool) -> Void) {
        StandaloneMenu.shared.choose(item)
        completionHandler(true)
    }
}
