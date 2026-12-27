// What a long press on the icon of a standalone app shows besides the system's own:
// which of the app's code is converted, and a way to have that done again. The
// launcher's menu has the same (ios32/LauncherView.swift, `menu(for:)`).
//
// They are the app's shortcut items. The home screen reads those in the Info.plist as
// it is told of the app, so nothing of the add-on's is in the home screen. Each of them
// starts the app, the one that only says something as well.
import Foundation
import MachO

struct HomeMenu {
    /// As the host is told which was chosen (ios32/StandaloneMenu.swift).
    private static let kind = "jp.i4m1k0su.purple-addon."

    private let architecture: String

    init(of app: ShippedApp) { architecture = app.architecture ?? "-" }

    /// The titles are the English words, and the keys of the other language's.
    var items: [[String: String]] {
        [["UIApplicationShortcutItemType": Self.kind + "architecture",
          "UIApplicationShortcutItemTitle": "Architecture",
          "UIApplicationShortcutItemSubtitle": architecture,
          "UIApplicationShortcutItemIconSymbolName": "cpu"],
         ["UIApplicationShortcutItemType": Self.kind + "convert-again",
          "UIApplicationShortcutItemTitle": "Convert again",
          "UIApplicationShortcutItemIconSymbolName": "arrow.clockwise"]]
    }

    /// The launcher's words for the titles in `language`, for its InfoPlist.strings.
    static func words(in language: String) -> [String: String] {
        language == "ja" ? ["Architecture": "アーキテクチャ", "Convert again": "再変換"] : [:]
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
