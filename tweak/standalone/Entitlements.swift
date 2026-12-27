// What a process may do by the signature of its program: what a standalone app has
// (docs/standalone.md), and what of it the app was shipped with.
import Foundation
import MachO

/// What an entitlement says, of the kinds there are among those here.
enum Entitlement {
    case flag(Bool)
    case name(String)
    case names([String])
}

typealias Entitlements = [String: Entitlement]

extension Entitlements {
    /// What a standalone app of this identifier is entitled to, whose app is in
    /// `directory`, a path with no link in it, and which was shipped with `shipped`.
    static func standalone(identifier: String, directory: String, shipped: Entitlements) -> Entitlements {
        let copies = copiesDirectory(ofApp: identifier)
        let own: Entitlements = [
            "application-identifier": .name(identifier),
            // The recompiler's buffer: two views of the same pages, one to write
            // and one to run.
            "dynamic-codesigning": .flag(true),
            "get-task-allow": .flag(true),
            // A guest has the low four gigabytes to itself.
            "com.apple.developer.kernel.extended-virtual-addressing": .flag(true),
            // It is the app Game Center knows by this identifier.
            "com.apple.developer.game-center": .flag(true),
            // The devices near it, under whatever name the app has for its service.
            // The names would else have to be in the Info.plist, and in the app they
            // are encrypted.
            "com.apple.developer.networking.multicast": .flag(true),
            // The add-on's settings, which are nobody's container's: read there and
            // written in the Settings app (core/include/ios32/host_defaults.h).
            "com.apple.security.exception.shared-preference.read-only": .names(["jp.i4m1k0su.purple-addon"]),
            // Its own container and a sandbox around it, which the system gives an app
            // for being where it installs them. The bundle is not there, and says so
            // as Apple's own apps do.
            "com.apple.private.security.container-required": .flag(true),
            // The app itself, which is not in the bundle: a process may read its own
            // bundle and no other. Of a path that ends in a slash it is all that is
            // under it.
            "com.apple.security.exception.files.absolute-path.read-only": .names([directory + "/"]),
            // Where it has the system decrypt what it does not in the app's own file: the
            // directory, to make and take away, and what is in it.
            "com.apple.security.exception.files.absolute-path.read-write": .names([copies, copies + "/"]),
        ]
        // What is filed under its team's name for it, where the maker's other apps,
        // the person's other devices and a backup have it.
        return own.merging(shipped) { _, shipped in shipped }
    }
}

// MARK: - What an app was shipped with

extension Entitlements {
    /// What an app has by the signature it was shipped with that is filed under its
    /// maker's team, for the bundle's signature to have too: its keychain groups, in
    /// the order the system goes by, since what names none goes to the first; the
    /// groups of apps whose files it shares; and its key-value store in iCloud. Empty
    /// for an executable that is not signed for a team.
    init(shippedWithExecutableAt path: String) {
        self = [:]
        guard let file = try? NSData(contentsOfFile: path, options: .mappedIfSafe) as Data else { return }
        let said = FileBytes(data: file).entitlements
        // The team's name for the app: ten characters, a full stop, and the identifier.
        guard let own = said["application-identifier"] as? String, let stop = own.firstIndex(of: "."),
              own[..<stop].utf16.count == 10 else { return }
        let team = String(own[...stop])

        let keychain = "keychain-access-groups"
        self[keychain] = .names(names(in: (said[keychain] as? [Any] ?? []) + [own], startingWith: team))
        // A group of apps has a name of its own, by which Apple gives it to a team.
        let groups = "com.apple.security.application-groups"
        let shared = names(in: said[groups] as? [Any] ?? [], startingWith: "group.")
        if !shared.isEmpty { self[groups] = .names(shared) }
        let store = "com.apple.developer.ubiquity-kvstore-identifier"
        if let kept = said[store], let name = names(in: [kept], startingWith: team).first { self[store] = .name(name) }
    }
}

/// Those of the names in `list` that begin so and stand for one thing. A profile of
/// Apple's gives an app no other, and a signature nobody vouches for may claim any.
private func names(in list: [Any], startingWith start: String) -> [String] {
    var taken = Set<String>()
    return list.compactMap { $0 as? String }.filter { name in
        // By their bytes: to a String a letter with an accent on it is not that letter.
        name.utf8.starts(with: start.utf8) && !name.utf8.contains(UInt8(ascii: "*")) && taken.insert(name).inserted
    }
}

extension FileBytes {
    /// The property list in the signature of the first 32-bit slice that has one.
    fileprivate var entitlements: [String: Any] {
        guard let count = sliceCount else { return entitlements(ofSliceAt: 0) ?? [:] }
        for index in 0..<count {
            guard let slice = slice(index) else { break }
            if let found = entitlements(ofSliceAt: slice.offset) { return found }
        }
        return [:]
    }

    private func entitlements(ofSliceAt start: UInt64) -> [String: Any]? {
        guard let (_, at) = command(LC_CODE_SIGNATURE, ofThe32BitSliceAt: start),
              let command = value(linkedit_data_command.self, at: at) else { return nil }
        let signature = start + UInt64(command.dataoff)
        guard big32(at: signature) == SignatureBlob.all.rawValue, let count = big32(at: signature + 8) else { return nil }
        for index in 0..<UInt64(count) {
            let entry = signature + 12 + 8 * index
            guard let slot = big32(at: entry), let offset = big32(at: entry + 4) else { return nil }
            guard slot == SignatureSlot.entitlements.rawValue else { continue }
            let blob = signature + UInt64(offset)
            // Nobody has a megabyte of them, and what is taken from here is signed for again.
            guard big32(at: blob) == SignatureBlob.entitlements.rawValue, let length = big32(at: blob + 4),
                  (8...1 << 20).contains(length), let list = part(at: blob + 8, count: UInt64(length) - 8)
            else { return nil }
            return (try? PropertyListSerialization.propertyList(from: list, format: nil)) as? [String: Any]
        }
        return nil
    }
}

// MARK: - As a signature has them

extension Entitlements {
    var xml: Data {
        get throws {
            try PropertyListSerialization.data(fromPropertyList: mapValues(\.plist), format: .xml, options: 0)
        }
    }

    /// As DER, which iOS 15 and later read beside the property list and refuse a
    /// signature without: a version, and the pairs in the order of their keys' bytes.
    var der: Data {
        let pairs = sorted { $0.key.utf8.lexicographicallyPrecedes($1.key.utf8) }
            .map { DER.sequence([DER.string($0.key), $0.value.der]) }
        return DER.element(0x70, DER.element(0x02, Data([1])) + DER.element(0xb0, pairs.reduce(Data(), +)))
    }
}

extension Entitlement {
    fileprivate var plist: Any {
        switch self {
        case .flag(let value): value
        case .name(let value): value
        case .names(let values): values
        }
    }

    fileprivate var der: Data {
        switch self {
        case .flag(let value): DER.element(0x01, Data([value ? 0xff : 0]))
        case .name(let value): DER.string(value)
        case .names(let values): DER.sequence(values.map(DER.string))
        }
    }
}

private enum DER {
    static func element(_ tag: UInt8, _ content: Data) -> Data {
        guard content.count >= 0x80 else { return Data([tag, UInt8(content.count)]) + content }
        // The length's own bytes, as few as it has, after how many they are.
        let length = withUnsafeBytes(of: content.count.bigEndian) { Array($0.drop { $0 == 0 }) }
        return Data([tag, 0x80 | UInt8(length.count)] + length) + content
    }

    static func string(_ value: String) -> Data { element(0x0c, Data(value.utf8)) }
    static func sequence(_ elements: [Data]) -> Data { element(0x30, elements.reduce(Data(), +)) }
}
