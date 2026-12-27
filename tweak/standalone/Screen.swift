// Whether the screen is off or locked. The home screen publishes both to whoever
// asks by name, and Apple documents neither, so this is in the add-on's build alone
// (IOS32_ADDON=1); see core/include/ios32/leaving.h for what it is asked for.
import Foundation
import notify

@objc(PurpleScreen)
public final class PurpleScreen: NSObject {
    /// 1, 0, or -1 when the system does not say. Asked on the main thread.
    @objc public static func isOff() -> Int32 {
        let states = [dark.isSet, locked.isSet]
        if states.contains(true) { return 1 }
        return states.contains(nil) ? -1 : 0
    }

    private static let dark = PublishedState(name: "com.apple.springboard.hasBlankedScreen")
    private static let locked = PublishedState(name: "com.apple.springboard.lockstate")
}

/// A number the system publishes by a name.
private final class PublishedState {
    private let name: String
    private var token = NOTIFY_TOKEN_INVALID

    init(name: String) { self.name = name }

    /// Nil when it cannot be had; the next time it is asked for again.
    var isSet: Bool? {
        if token == NOTIFY_TOKEN_INVALID, notify_register_check(name, &token) != NOTIFY_STATUS_OK {
            token = NOTIFY_TOKEN_INVALID
            return nil
        }
        var state: UInt64 = 0
        return notify_get_state(token, &state) == NOTIFY_STATUS_OK ? state != 0 : nil
    }
}
