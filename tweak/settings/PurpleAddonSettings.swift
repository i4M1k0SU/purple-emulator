// The add-on's page in the Settings app, which PreferenceLoader puts there.
//
// It is the launcher's settings as the launcher shows them: the same model, the
// same sections and the same words, compiled in (ios32/SettingsModel.swift,
// ios32/SettingsSections.swift, ios32/Localizable.xcstrings), with one switch of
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

    private static let withoutTweaksKey = "addon.withoutTweaks"

    init() {
        withoutTweaks = UserDefaults.launcher.bool(forKey: Self.withoutTweaksKey)
        // The engine is there to choose: the JIT is the apps' to have, each in
        // its own process, and nothing of it is in this one to ask.
        super.init(jitState: .ready(""))
    }

    func choose(withoutTweaks: Bool) {
        self.withoutTweaks = withoutTweaks
        UserDefaults.launcher.set(withoutTweaks, forKey: Self.withoutTweaksKey)
    }

    override func resetSettings() {
        super.resetSettings()
        choose(withoutTweaks: false)
    }

    override var settingsAreDefault: Bool { super.settingsAreDefault && !withoutTweaks }
}

struct AddonPage: View {
    @StateObject private var model = AddonSettings()

    var body: some View {
        List {
            SettingsSections(model: model) {}
            Section {
                Toggle("Tweak の読み込みを無効化".ofTheAddOn,
                       isOn: Binding(get: { model.withoutTweaks }, set: { model.choose(withoutTweaks: $0) }))
            } header: {
                Text("Tweak".ofTheAddOn)
            } footer: {
                Text("「オン」にすると、Sileo などで導入した 32 ビットアプリ用の Tweak を読み込みません。".ofTheAddOn)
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
