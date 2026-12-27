import Combine
import UIKit

/// What a person chose of the menu a standalone app's icon has on the home screen
/// (tweak/standalone/HomeMenu.swift): to have the app converted again. The menu's other
/// item says which of the app's code is converted, and starts the app as the icon does.
///
/// The home screen starts the app for it, or brings it forward as it runs, and the
/// question is asked there as the launcher asks it: before the app starts, by
/// StandaloneView, and over the running one, by GuestChromeOverlay.
@MainActor
final class StandaloneMenu: ObservableObject {
    static let shared = StandaloneMenu()
    /// The type of that item in the Info.plist.
    nonisolated static let convertAgain = "jp.i4m1k0su.purple-addon.convert-again"

    /// It was chosen, and nobody has been asked yet.
    @Published var chosen = false

    /// Whether `item` is one there is something to do for.
    @discardableResult
    func choose(_ item: UIApplicationShortcutItem?) -> Bool {
        guard item?.type == Self.convertAgain else { return false }
        chosen = true
        return true
    }
}

/// Hears of the menu in a standalone app that has its scene already. The one its scene is
/// made for comes with the scene (Ios32AppDelegate).
final class StandaloneSceneDelegate: NSObject, UIWindowSceneDelegate {
    func windowScene(_ windowScene: UIWindowScene, performActionFor item: UIApplicationShortcutItem,
                     completionHandler: @escaping (Bool) -> Void) {
        completionHandler(StandaloneMenu.shared.choose(item))
    }
}
