// Tells a 32-bit app from the others in the App Store app: its name has "[32-bit]"
// before it, which is the same in every language, and its button is of the Purple
// Emulator's colour.
//
// The store's servers say which apps those are, to the app's script, and appstored
// does of what the account has bought. Either way the name is changed where it
// comes in, so that every page that shows it has the label. A button knows its app
// by number alone, so the numbers are kept.
import JavaScriptCore
import os
import UIKit

@objc(PurpleStoreLabel)
public final class PurpleStoreLabel: NSObject {
    private static let label = "[32-bit] "
    /// The numbers of the 32-bit apps there has been word of.
    private static let known = OSAllocatedUnfairLock(initialState: Set<String>())

    /// The name of a 32-bit app, as it is to be shown.
    @objc(name:ofApp:) public static func name(_ name: String?, ofApp number: Int64) -> String? {
        _ = known.withLock { $0.insert(String(number)) }
        guard let name, !name.hasPrefix(label) else { return name }
        return label + name
    }

    /// The name that was shown so, as it is.
    @objc(nameWithoutLabel:) public static func nameWithoutLabel(_ name: String?) -> String? {
        guard let name, name.hasPrefix(label) else { return name }
        return String(name.dropFirst(label.count))
    }

    /// The store's script takes what the servers say with JSON.parse. From now on that
    /// labels the 32-bit apps in it, in `context`, which is where the script is about to be
    /// evaluated. Most answers have none, and are not looked through.
    @objc(labelAppsIn:) public static func labelApps(in context: JSContext) {
        let found: @convention(block) (String) -> Void = { number in _ = known.withLock { $0.insert(number) } }
        context.evaluateScript("""
        (function (label, found) {
            const parse = JSON.parse;
            const isObject = value => value !== null && typeof value === "object";
            const isOnly = says => isObject(says) && (says.is32bitOnly === true || says.requires32bit === true);
            const look = value => {
                if (!isObject(value)) return;
                const says = value.attributes;
                if (isObject(says) && typeof says.name === "string"
                    && (isOnly(says) || isObject(says.platformAttributes) && isOnly(says.platformAttributes.ios))) {
                    found(String(value.id));
                    if (!says.name.startsWith(label)) says.name = label + says.name;
                }
                Object.values(value).forEach(look);
            };
            JSON.parse = function (text) {
                const value = parse.apply(this, arguments);
                if (/"(?:is32bitOnly|requires32bit)"\\s*:\\s*true/.test(text)) look(value);
                return value;
            };
        })
        """)?.call(withArguments: [label, unsafeBitCast(found, to: AnyObject.self)])
    }
}

extension PurpleStoreLabel {
    /// Two purples of the app's icon: its edge, and a lighter one to be seen on black.
    private static let purple = UIColor {
        $0.userInterfaceStyle == .dark ? UIColor(red: 0x94 / 255, green: 0x84 / 255, blue: 0xd4 / 255, alpha: 1)
            : UIColor(red: 0x6f / 255, green: 0x58 / 255, blue: 0xb7 / 255, alpha: 1)
    }
    @MainActor private static let coloured = NSHashTable<UIView>.weakObjects()

    /// `button`, of the class the app has for getting and opening an app, coloured if
    /// the app it is for is a 32-bit one. The cloud of an app that was bought is drawn
    /// in the button's tint. A row of a list is used again for another app, and its
    /// button with it, so this is asked each time one is laid out.
    @MainActor @objc(colour:) public static func colour(_ button: UIView) {
        // The app is Swift, and says the names of what its objects have.
        let app = Mirror(reflecting: button).descendant("presenter", "some", "offerDisplayProperties", "some", "adamId",
                                                        "underlyingAdamID") as? String
        let isOf32BitApp = app.map { app in known.withLock { $0.contains(app) } } ?? false
        guard isOf32BitApp != coloured.contains(button) else { return }
        button.tintColor = isOf32BitApp ? purple : nil
        if isOf32BitApp { coloured.add(button) } else { coloured.remove(button) }
    }
}
