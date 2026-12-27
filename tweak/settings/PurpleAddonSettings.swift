// The add-on's page in the Settings app, which PreferenceLoader puts there.
//
// It is the launcher's settings as the launcher shows them: the same model, the
// same sections and the same words, compiled in (ios32/SettingsModel.swift,
// ios32/SettingsSections.swift, ios32/Localizable.xcstrings), with two switches of
// the add-on's own. They are kept in the add-on's domain, which every standalone
// app reads and none writes (docs/standalone.md), and an app takes them up as it
// starts.
import SwiftUI
import UIKit

extension UserDefaults {
    /// Nil only for the name of the process's own domain, which this is not.
    static let launcher = UserDefaults(suiteName: "jp.i4m1k0su.purple-addon")!
}

/// The launcher's settings, and the add-on's own.
@MainActor
final class AddonSettings: SettingsModel {
    /// Whether the tweaks a jailbreak has installed for 32-bit apps are left
    /// out of them.
    @Published private(set) var withoutTweaks: Bool
    /// Whether what is bought in an app is bought, and charged. A key of its
    /// own, and not the launcher's: that one says what an app is told where
    /// nothing can be bought, and who turned it on did not agree to pay.
    @Published private(set) var purchases: Bool

    private static let withoutTweaksKey = "addon.withoutTweaks"
    private static let purchasesKey = "addon.purchases"

    override var answersForPayments: Bool { false }

    init() {
        withoutTweaks = UserDefaults.launcher.bool(forKey: Self.withoutTweaksKey)
        purchases = UserDefaults.launcher.bool(forKey: Self.purchasesKey)
        // The engine is there to choose: the JIT is the apps' to have, each in
        // its own process, and nothing of it is in this one to ask.
        super.init(jitState: .ready(""))
    }

    func choose(withoutTweaks: Bool) {
        self.withoutTweaks = withoutTweaks
        UserDefaults.launcher.set(withoutTweaks, forKey: Self.withoutTweaksKey)
    }

    func choose(purchases: Bool) {
        self.purchases = purchases
        UserDefaults.launcher.set(purchases, forKey: Self.purchasesKey)
    }

    override func resetSettings() {
        super.resetSettings()
        choose(withoutTweaks: false)
        choose(purchases: false)
    }

    override var settingsAreDefault: Bool { super.settingsAreDefault && !withoutTweaks && !purchases }
}

struct AddonPage: View {
    @StateObject private var model = AddonSettings()

    var body: some View {
        List {
            SettingsSections(model: model) {}
            Section {
                Toggle("Enable Purchases".localised,
                       isOn: Binding(get: { model.purchases }, set: { model.choose(purchases: $0) }))
            } header: {
                Text("In-App Purchases".localised)
            } footer: {
                Text("When this is on, what you buy in an app is really bought, and charged to your Apple Account. When it is off, nothing can be bought, but past purchases can still be restored.".ofTheAddOn)
            }
            Section {
                Toggle("Disable tweak loading".ofTheAddOn,
                       isOn: Binding(get: { model.withoutTweaks }, set: { model.choose(withoutTweaks: $0) }))
            } header: {
                Text("Tweaks".ofTheAddOn)
            } footer: {
                Text("When this is on, tweaks for 32-bit apps, installed with Sileo or the like, are not loaded.".ofTheAddOn)
            }
            SettingsReset(model: model)
        }
        .onAppear { model.noteScreen() }
    }
}

extension String {
    /// This line of the add-on's own (Addon.xcstrings), in the reader's language.
    var ofTheAddOn: String { NSLocalizedString(self, tableName: "Addon", bundle: .host, comment: "") }
}

/// What the Settings app opens, by the name Info.plist and PreferenceLoader's
/// entry have.
@objc(PurpleAddonSettingsController)
final class PurpleAddonSettingsController: PSViewController {
    override func viewDidLoad() {
        super.viewDidLoad()
        title = "Purple Addon"
        let page = UIHostingController(rootView: AddonPage())
        addChild(page)
        page.view.frame = view.bounds
        page.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(page.view)
        page.didMove(toParent: self)
    }
}
