// Which of the tweaks a jailbreak has installed are for a 32-bit app.
//
// A tweak is a library and, beside it, a property list of the same name whose
// `Filter` says what it is for. The jailbreak's own loader reads those and
// loads into a process what fits it. In a standalone app's that process is the
// host's, so a tweak of the app's 32 bits is not one it can load, and the host
// asks here instead and hands them to the guest (docs/addon.md, "Tweaks").
import Foundation
import MachO

@objc(PurpleTweaks)
public final class PurpleTweaks: NSObject {
    /// The libraries in `directory` for the app of this identifier and executable
    /// that have 32-bit ARM code, by their paths, in the order of their names. A
    /// library with no filter is for nobody, and one that fits by a framework alone
    /// and has 64-bit code too is the jailbreak's loader's. `say` is told what was
    /// looked at and left, in words for the log.
    @objc public static func installed(in directory: String, identifier: String, executable: String,
                                       say: (String) -> Void) -> [String] {
        let files: [String]
        do {
            files = try FileManager.default.contentsOfDirectory(atPath: directory)
        } catch {
            say("none can be read: \(error.localizedDescription)")
            return []
        }
        let libraries = files.map { URL(fileURLWithPath: directory).appendingPathComponent($0, isDirectory: false) }
            .filter { $0.pathExtension == "dylib" }.sorted { $0.path < $1.path }
        let ours = libraries.filter { library in
            guard let filter = Filter(ofLibraryAt: library),
                  filter.fits(identifier: identifier, executable: executable) else { return false }
            let code = ArmCode(ofFileAt: library.path)
            if !code.contains(.thirtyTwoBit) {
                say("\(library.lastPathComponent) is for this app and has no 32-bit code")
                return false
            }
            if code.contains(.sixtyFourBit), !filter.names(identifier: identifier, executable: executable) {
                // One for every app: the jailbreak's loader has put its other half
                // into the host, whose UIKit is the guest's too.
                say("\(library.lastPathComponent) is for every app, and is in the host already")
                return false
            }
            return true
        }
        say("\(libraries.count) installed, \(ours.count) for this app")
        return ours.map(\.path)
    }
}

/// What a tweak is for, by Substrate's rules.
private struct Filter {
    private let said: [String: Any]

    init?(ofLibraryAt library: URL) {
        let about = library.deletingPathExtension().appendingPathExtension("plist")
        guard let said = NSDictionary(contentsOf: about)?["Filter"] as? [String: Any] else { return nil }
        self.said = said
    }

    /// What it has under a key: a list, or one name alone. Nil without the key.
    private func list(_ key: String) -> [Any]? {
        said[key].map { $0 as? [Any] ?? [$0] }
    }

    /// The systems it is for, by CoreFoundation's version: from the first, and to
    /// before the second when there is one. The app is told the system's own.
    private var fitsSystem: Bool {
        let versions = list("CoreFoundationVersion") ?? []
        let numbers = versions.compactMap { ($0 as? NSNumber)?.doubleValue ?? ($0 as? NSString)?.doubleValue }
        guard numbers.count == versions.count else { return false }
        if let first = numbers.first, kCFCoreFoundationVersionNumber < first { return false }
        return numbers.count < 2 || kCFCoreFoundationVersionNumber < numbers[1]
    }

    /// Under each key one name that fits is enough, every key there is has to have
    /// one, and with `Mode` "Any" one key does.
    func fits(identifier: String, executable: String) -> Bool {
        guard fitsSystem else { return false }
        func anyFits(_ key: String, _ fits: (String) -> Bool) -> Bool? {
            list(key)?.contains { ($0 as? String).map(fits) == true }
        }
        let fitting = [
            // A bundle is the app's own or a framework's in the process: a tweak for
            // every app with a screen names com.apple.UIKit.
            anyFits("Bundles") { $0 == identifier || isInTheProcess($0) },
            anyFits("Executables") { $0 == executable },
            anyFits("Classes") { NSClassFromString($0) != nil },
        ].compactMap { $0 }
        return said["Mode"] as? String == "Any" ? fitting.contains(true) : !fitting.isEmpty && !fitting.contains(false)
    }

    /// Whether it is for this app by name, and not only for the frameworks in it.
    func names(identifier: String, executable: String) -> Bool {
        (list("Bundles") ?? []).contains { $0 as? String == identifier }
            || (list("Executables") ?? []).contains { $0 as? String == executable }
    }
}

/// Whether the framework with this identifier is in the process: an image X in
/// X.framework, for an identifier that ends in X, as every framework's of the era
/// does, whatever its case.
///
/// Not CFBundleGetBundleWithIdentifier: for an identifier it has not met it makes
/// a bundle of every image in the process first, 0.13 s on an iPad and three
/// times that where their pages had not been read -- at every launch, for a tweak
/// that is for some other app.
private func isInTheProcess(_ identifier: String) -> Bool {
    let last = (identifier as NSString).pathExtension
    guard !last.isEmpty else { return false }
    return last.withCString { name in
        (0..<_dyld_image_count()).contains { index in
            guard let image = _dyld_get_image_name(index), let slash = strrchr(image, Int32(UInt8(ascii: "/"))),
                  strcasecmp(slash + 1, name) == 0, let end = strstr(image, ".framework/") else { return false }
            let place = UnsafeRawBufferPointer(start: image, count: image.distance(to: end))
            return Bundle(path: String(decoding: place, as: UTF8.self) + ".framework")?.bundleIdentifier == identifier
        }
    }
}
