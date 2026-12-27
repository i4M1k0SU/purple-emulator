// What a long press on the icon of a standalone app shows besides the system's own: the
// items the app was shipped with, and after them two of the add-on's -- which of the
// app's code is converted, and a way to have that done again. The launcher's menu has
// the same two (ios32/LauncherView.swift, `menu(for:)`).
//
// All are the app's shortcut items to the home screen, which reads them in the
// Info.plist as it is told of the app. Each of them starts the app, the one that only
// says something as well. The home screen shows four of an app's and no more, and the
// add-on's would be among them: PurpleAddonHome.x has them come after the four.
import Foundation
import MachO

struct HomeMenu {
    /// What the type of each of the add-on's begins with. By it the host tells them from
    /// the app's (ios32/StandaloneMenu.swift), and so does the home screen's part.
    private static let kind = "jp.i4m1k0su.purple-addon."
    private static let key = "UIApplicationShortcutItems"

    private let app: ShippedApp

    init(of app: ShippedApp) { self.app = app }

    /// What the Info.plist has of it: the items, under the key and under those the app has
    /// for one kind of device alone (`~ipad`).
    var entries: [String: Any] {
        var entries: [String: Any] = [Self.key: own(under: Self.key) + ours]
        for key in app.info.keys where key.hasPrefix(Self.key + "~") { entries[key] = own(under: key) + ours }
        return entries
    }

    /// The app's, as it has them but for where the picture of one is.
    private func own(under key: String) -> [[String: Any]] {
        (app.info[key] as? [[String: Any]] ?? []).map { item in
            var item = item
            if let picture = item["UIApplicationShortcutItemIconFile"] as? String {
                item["UIApplicationShortcutItemIconFile"] = StandaloneBundle.wayTo(picture: picture, of: app)
            }
            return item
        }
    }

    /// The add-on's. The titles are the English words, and the keys of the other language's.
    private var ours: [[String: Any]] {
        [["UIApplicationShortcutItemType": Self.kind + "architecture",
          "UIApplicationShortcutItemTitle": "Architecture",
          "UIApplicationShortcutItemSubtitle": app.architecture ?? "-",
          "UIApplicationShortcutItemIconSymbolName": "cpu"],
         ["UIApplicationShortcutItemType": Self.kind + "convert-again",
          "UIApplicationShortcutItemTitle": "Convert again",
          "UIApplicationShortcutItemIconSymbolName": "arrow.clockwise"]]
    }

    /// What an InfoPlist.strings that has `words` needs besides for the titles: the app's
    /// for its own, of the language it was made in, where this one has none, and the
    /// launcher's for the add-on's.
    func words(in language: String, over words: [String: Any], madeIn first: [String: Any]) -> [String: Any] {
        var more: [String: Any] = [:]
        for key in app.info.keys where key.hasPrefix(Self.key) {
            for item in app.info[key] as? [[String: Any]] ?? [] {
                for part in ["UIApplicationShortcutItemTitle", "UIApplicationShortcutItemSubtitle"] {
                    if let title = item[part] as? String, words[title] == nil { more[title] = first[title] }
                }
            }
        }
        if language == "ja" { more.merge(["Architecture": "アーキテクチャ", "Convert again": "再変換"]) { _, ours in ours } }
        return more
    }
}

extension FileBytes {
    /// The kind of 32-bit ARM an app with this executable is converted from, which is
    /// known before anything is: the best of its slices, by the order of `SLICE_ORDER` in
    /// rust/crates/ios32-macho/src/lib.rs, but for one the system does not decrypt.
    var architecture: String? {
        guard sliceCount != nil else { return subtype(ofSliceAt: 0).map(Self.name) }
        let order = [CPU_SUBTYPE_ARM_V7S, CPU_SUBTYPE_ARM_V7, CPU_SUBTYPE_ARM_V6]
        let ranked = sliceIndices.compactMap(slice).filter { $0.cpu == CPU_TYPE_ARM }.map { slice in
            (rank: order.firstIndex(of: slice.subtype) ?? order.count, start: slice.offset)
        }
        // One it cannot be asked for is taken where there is no other, to be refused.
        let best = ranked.filter { canBeRead(sliceAt: $0.start) }.min { $0.rank < $1.rank }
        return (best ?? ranked.min { $0.rank < $1.rank }).flatMap { subtype(ofSliceAt: $0.start) }.map(Self.name)
    }

    private func subtype(ofSliceAt start: UInt64) -> cpu_subtype_t? {
        guard let header = value(mach_header.self, at: start), header.magic == MH_MAGIC, header.cputype == CPU_TYPE_ARM
        else { return nil }
        return header.cpusubtype & 0xFF
    }

    private static func name(_ subtype: cpu_subtype_t) -> String {
        switch subtype {
        case CPU_SUBTYPE_ARM_V6: "armv6"
        case CPU_SUBTYPE_ARM_V7: "armv7"
        case CPU_SUBTYPE_ARM_V7S: "armv7s"
        default: "arm?\(subtype)"
        }
    }
}
