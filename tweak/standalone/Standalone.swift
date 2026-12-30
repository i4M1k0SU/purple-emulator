// Makes a 32-bit app one the system starts, with nothing changed in it, put into
// it or put beside it: a bundle in a directory of the add-on's, which is that app
// to the system and is run by the Purple Emulator the device has. See
// docs/standalone.md.
//
//   <UUID>/X.app/         the app as it was shipped, where the system put it
//   <identifier>/X.app/   what the system reads of the app, and starts:
//     ios32               a small program that loads the host (Start.swift)
//     Info.plist          the host's, with the app's identity put over it, and
//                         where the app is
//     Icon*.png ...       the app's icons
//     Shipped, Assets.car links to the app and to its catalog, for the pictures of the
//                         items its icon's menu has
//     xx.lproj/InfoPlist.strings   the app's name in each language
//     Settings.bundle     the app's page in the Settings app, where it has one
//
// Nothing in the app is changed because two readers look at it that closely:
// the app itself, which is told this directory is its bundle, and iOS, whose
// decryption goes by where in the file a page is and by the SC_Info beside it.
import Foundation

enum StandaloneError: LocalizedError, CustomNSError {
    case notAnApp
    case notThirtyTwoBit
    case files(String)
    case signature(String)

    static let errorDomain = "PurpleStandalone"

    var errorCode: Int {
        switch self {
        case .notAnApp: 1
        case .notThirtyTwoBit: 3
        case .files: 4
        case .signature: 5
        }
    }

    var errorDescription: String? {
        switch self {
        case .notAnApp: "it has no Info.plist with an identifier"
        case .notThirtyTwoBit: "its executable is not 32-bit ARM alone"
        case .files(let why), .signature(let why): why
        }
    }
}

// MARK: - The app

/// An app where the system put it. It is read and no more.
struct ShippedApp {
    let path: String
    let info: [String: Any]

    init(at path: String) {
        self.path = path
        info = propertyList(at: path.appending(component: "Info.plist")) ?? [:]
    }

    var identifier: String? { (info["CFBundleIdentifier"] as? String).flatMap { $0.isEmpty ? nil : $0 } }

    private var executable: String? {
        (info["CFBundleExecutable"] as? String).flatMap { $0.isEmpty ? nil : path.appending(component: $0) }
    }

    /// Whether it is one this is for: its executable has a 32-bit ARM slice and no
    /// 64-bit one.
    var isThirtyTwoBitOnly: Bool { executable.map(ArmCode.init(ofFileAt:)) == .thirtyTwoBit }

    /// The kind of 32-bit ARM it is converted from. Nil where its executable does not say.
    var architecture: String? {
        executable.flatMap { try? Data(contentsOf: URL(fileURLWithPath: $0), options: .mappedIfSafe) }
            .flatMap { FileBytes(data: $0).architecture }
    }

    fileprivate var entitlements: Entitlements { executable.map(Entitlements.init(shippedWithExecutableAt:)) ?? [:] }
}

// MARK: - Its bundle

/// The bundle that is such an app to the system.
struct StandaloneBundle {
    let path: String

    /// Where the app is, in the Info.plist of its bundle. The host reads it there
    /// (core/host/guest_runtime/host_places.mm).
    private static let guestKey = "PurpleAddonApp"
    /// The program in the host's bundle that a standalone app is given for its own.
    private static let start = "standalone-start"

    /// The one of an app in `directory`, which has the bundles of the apps that are
    /// installed: where it is, or would be. Nil when the app's identifier is not one a
    /// directory can be named for.
    init?(of app: ShippedApp, in directory: String) {
        // It is what a package says of itself, and is not to say another place. Its bytes
        // are looked at: to a String a slash with an accent on it is not a slash.
        guard let identifier = app.identifier, identifier.utf8.first != UInt8(ascii: "."),
              !identifier.utf8.contains(where: { $0 == UInt8(ascii: "/") || $0 == 0 }) else { return nil }
        path = directory.appending(component: identifier).appending(component: app.path.lastComponent)
    }

    init(at path: String) { self.path = path }

    /// The app it is of, by the path the kernel has for it, whether or not that is
    /// there. Nil when this is not such a bundle.
    var guest: String? {
        let info = propertyList(at: path.appending(component: "Info.plist"))
        guard let app = info?[Self.guestKey] as? String, app.hasPrefix("/") else { return nil }
        return app
    }

    /// Whether it is the one of `app`, and not of another copy of it.
    func isOf(_ app: ShippedApp) -> Bool {
        guard let guest else { return false }
        return guest == app.path.resolved
    }

    /// Whether the system has been told of it as it is. LaunchServices and the home screen
    /// keep what a bundle said as they were told of the app, its menu and its words
    /// included, and do not look again; so what is changed in it afterwards has to be told
    /// of. Kept on the directory itself, where an update of the bundle's files is not.
    ///
    /// So is where the bundle was: what the system was told is a path, and the files of a
    /// jailbreak can come to have another. roothide's have one each time the device is
    /// jailbroken, and an app was then no more to the system than one without a bundle.
    var isTold: Bool {
        get {
            guard let here = path.resolved else { return false }
            var told = [UInt8](repeating: 0, count: Int(PATH_MAX))
            let count = path.withKernelsPath { getxattr($0, Self.toldKey, &told, told.count, 0, 0) } ?? -1
            return count > 0 && told[..<count].elementsEqual(here.utf8)
        }
        nonmutating set {
            let here = newValue ? path.resolved : nil
            path.withKernelsPath { at in
                _ = here.map { setxattr(at, Self.toldKey, $0, $0.utf8.count, 0, 0) } ?? removexattr(at, Self.toldKey, 0)
            }
        }
    }
    private static let toldKey = "jp.i4m1k0su.purple-addon.told"

    /// Makes it of the app and the host at `host`, signed ad hoc for the app's
    /// identifier (Signature.swift) and for where the app is, or brings the one that is
    /// there up to them: what is as it should be is not written. The directory it is in
    /// has nothing else. On a failure there is no bundle where there was none.
    func make(of app: ShippedApp, host: String) throws {
        guard let identifier = app.identifier else { throw StandaloneError.notAnApp }
        guard app.isThirtyTwoBitOnly else { throw StandaloneError.notThirtyTwoBit }
        let files = FileManager.default
        let own = path.parent, had = files.fileExists(atPath: path)
        do {
            for directory in [own, path] where !files.fileExists(atPath: directory) {
                try files.createDirectory(atPath: directory, withIntermediateDirectories: false)
                giveToTheBundles(directory)
            }
            try copyWhatIsTheApps(app)
            try writeWhatIsTheHosts(host, for: app, identifier: identifier)
        } catch {
            // One that was there runs as it did. Half of a new one is no bundle.
            if !had { try? files.removeItem(atPath: path) }
            own.withKernelsPath { _ = rmdir($0) }
            throw error
        }
        // An update may have called the app otherwise, and it is one app.
        for name in files.names(in: own) where name != path.lastComponent {
            try? files.removeItem(atPath: own.appending(component: name))
        }
    }

    /// Takes away the bundles in `directory` whose app is there no more, and answers
    /// how many.
    static func sweep(_ directory: String) -> Int {
        let files = FileManager.default
        return files.names(in: directory).filter { identifier in
            let own = directory.appending(component: identifier)
            let guests = files.names(in: own).compactMap { StandaloneBundle(at: own.appending(component: $0)).guest }
            // Where the apps are has to be seen, empty or not, for one to be missed there.
            let gone = !guests.isEmpty && guests.allSatisfy { app in
                (try? files.contentsOfDirectory(atPath: app.parent.parent)) != nil && !files.fileExists(atPath: app)
            }
            return gone && (try? files.removeItem(atPath: own)) != nil
        }.count
    }
}

// MARK: What the system looks for in the bundle it knows, and is the app's

extension StandaloneBundle {
    /// Its icons, and its page in the Settings app. What is chosen there is in the
    /// app's own preferences.
    private func copyWhatIsTheApps(_ app: ShippedApp) throws {
        let files = FileManager.default
        let icons = IconNames(info: app.info)
        for file in files.names(in: app.path) where icons.has(file) || file == "Settings.bundle" {
            let from = app.path.appending(component: file), to = path.appending(component: file)
            if files.contentsEqual(atPath: from, andPath: to) { continue }
            isTold = false
            try? files.removeItem(atPath: to)
            try files.copyItem(atPath: from, toPath: to)
        }
        let catalog = "Assets.car"
        try link(Self.shipped, to: app.path.resolved)
        try link(catalog, to: files.fileExists(atPath: app.path.appending(component: catalog))
            ? Self.shipped.appending(component: catalog) : nil)
    }

    /// The app's directory, by a link in the bundle. The home screen draws the pictures of
    /// the items an icon's menu has, and looks for them in the bundle it knows; which they
    /// are an app can say as it runs, so they cannot be copied.
    private static let shipped = "Shipped"

    /// The name by which the home screen finds a picture of the app's: one that is a file
    /// by way of the link, and one of its catalog by its own. The host says the same of
    /// those an app names as it runs (core/src/bridge/objc_bridge/handed_from_outside.mm).
    static func wayTo(picture: String, of app: ShippedApp) -> String {
        let names = IconNames(file: picture.lastComponent)
        let isFile = FileManager.default.names(in: app.path.appending(component: picture.parent)).contains(where: names.has)
        // It looks for a file of the name it is given with .png after it.
        return isFile ? shipped.appending(component: picture.isPicture ? picture.withoutExtension : picture) : picture
    }

    /// Has a link of this name lead there, and be there only where there is something to.
    private func link(_ name: String, to there: String?) throws {
        let files = FileManager.default, at = path.appending(component: name)
        if (try? files.destinationOfSymbolicLink(atPath: at)) == there { return }
        isTold = false
        at.withKernelsPath { _ = unlink($0) }
        guard let there else { return }
        try files.createSymbolicLink(atPath: at, withDestinationPath: there)
        giveToTheBundles(at)
    }
}

/// The names a home screen icon may go by in the app's bundle.
private struct IconNames {
    /// Without scale or extension.
    private var stems: Set<String> = []

    init(file: String) { take(file) }

    init(info: [String: Any]) {
        take(info["CFBundleIconFile"])
        take(all: info["CFBundleIconFiles"])
        for key in ["CFBundleIcons", "CFBundleIcons~ipad"] {
            let primary = (info[key] as? [String: Any])?["CFBundlePrimaryIcon"] as? [String: Any]
            take(all: primary?["CFBundleIconFiles"])
        }
        // What a bundle that names none is asked for.
        if stems.isEmpty { stems = ["Icon", "Icon-72", "Icon-Small", "Icon-Small-50"] }
    }

    private mutating func take(all names: Any?) {
        for name in names as? [Any] ?? [] { take(name) }
    }

    private mutating func take(_ name: Any?) {
        guard let name = name as? String, !name.isEmpty, !name.contains("/") else { return }
        var stem = name.isPicture ? name.withoutExtension : name
        if stem.hasSuffix("@2x") || stem.hasSuffix("@3x") { stem.removeLast(3) }
        stems.insert(stem)
    }

    func has(_ file: String) -> Bool {
        guard file.isPicture else { return false }
        let name = file.withoutExtension
        return ["", "@2x", "@3x", "~ipad", "@2x~ipad", "~iphone", "@2x~iphone", "@3x~iphone"].contains {
            name.hasSuffix($0) && stems.contains(String(name.dropLast($0.count)))
        }
    }
}

// MARK: What it has of the host's

extension StandaloneBundle {
    /// Who the app is to the system, in the host's Info.plist, where that app is, the
    /// words it asks in, and the program that loads the host. The host itself is not in it.
    private func writeWhatIsTheHosts(_ host: String, for app: ShippedApp, identifier: String) throws {
        guard let its = propertyList(at: host.appending(component: "Info.plist")),
              let program = its["CFBundleExecutable"] as? String else {
            throw StandaloneError.files("the host has no Info.plist")
        }
        var info = Self.info(of: app.info, over: its)
        info[Self.guestKey] = app.path.resolved
        info.merge(HomeMenu(of: app).entries) { _, its in its }
        try write(info, to: path.appending(component: "Info.plist"))
        try writeNames(of: app)
        try writeProgram(path.appending(component: program), of: app, identifier: identifier, host: host)
    }

    /// What the system reads of an app and the host has no say in: who it is, how
    /// it is called and drawn on the home screen, what it opens, and what it may go
    /// on doing in the background.
    private static let identityKeys = [
        "CFBundleIdentifier", "CFBundleName", "CFBundleDisplayName", "CFBundleVersion",
        "CFBundleShortVersionString", "CFBundleDevelopmentRegion", "CFBundleLocalizations",
        "CFBundleAllowMixedLocalizations", "CFBundleIconFile", "CFBundleIconFiles",
        "CFBundleIcons", "CFBundleIcons~ipad", "UIPrerenderedIcon", "CFBundleURLTypes",
        "CFBundleDocumentTypes", "UTExportedTypeDeclarations", "UTImportedTypeDeclarations",
        "LSApplicationQueriesSchemes", "UIBackgroundModes", "UIFileSharingEnabled",
        "LSSupportsOpeningDocumentsInPlace", "UISupportedExternalAccessoryProtocols",
        "NSHumanReadableCopyright",
    ]

    /// The Info.plist of the bundle made of `app`'s and `host`'s.
    private static func info(of app: [String: Any], over host: [String: Any]) -> [String: Any] {
        var info = host
        // One the app does not have is taken away, and is not to be the host's: file
        // sharing above all, which would show a person an app's Documents the app never
        // offered.
        for key in identityKeys { info[key] = app[key] }
        for purpose in Purpose.all { info[purpose.key] = purpose.words(in: app) ?? purpose.english }
        // And for anything else the app has words for.
        for (key, words) in app where key.hasPrefix("NS") && key.hasSuffix("UsageDescription") {
            if let words = words as? String, !words.isEmpty { info[key] = words }
        }
        return info
    }

    /// The app's words for the system in each language it has them in -- its name,
    /// and what it asks for -- and the add-on's in the two it has, for what the app
    /// says nothing of in any and for the menu its icon has.
    private func writeNames(of app: ShippedApp) throws {
        var languages: [String: [String: Any]] = [:]
        // The longer name first, for the shorter to have the last word.
        let directories = FileManager.default.names(in: app.path).filter { $0.pathExtension == "lproj" }
            .sorted { $0.utf16.count > $1.utf16.count }
        for directory in directories {
            let strings = app.path.appending(component: directory).appending(component: "InfoPlist.strings")
            guard let words = propertyList(at: strings) else { continue }
            languages[Self.language(of: directory), default: [:]].merge(words) { _, shorter in shorter }
        }
        // In a language the app is not in, the system would have its words of this one.
        let first = (app.info["CFBundleDevelopmentRegion"] as? String).flatMap { languages[Self.language(of: $0)] }
            ?? languages["en"] ?? [:]
        for ours in ["en", "ja"] where languages[ours] == nil { languages[ours] = [:] }
        let menu = HomeMenu(of: app)
        for (language, its) in languages {
            var words = its
            for purpose in Purpose.all {
                words[purpose.key] = purpose.words(in: its) ?? purpose.words(in: app.info) ?? purpose.ours(in: language)
            }
            words.merge(menu.words(in: language, over: words, madeIn: first)) { _, more in more }
            try write(words, to: path.appending(component: "\(language).lproj").appending(component: "InfoPlist.strings"))
        }
    }

    /// The language an .lproj is of. Until iOS 4 one was called Japanese as often as
    /// ja, and the system reads one of the two where a bundle has both.
    private static func language(of directory: String) -> String {
        let name = directory.withoutExtension
        let isWord = name.utf16.count > 4 && !name.contains("-") && !name.contains("_")
        return isWord ? Locale.canonicalLanguageIdentifier(from: name) : name
    }

    /// The program the system starts, signed for the app and for where it is. Made
    /// beside the one that is there and put in its place whole, and only when it is
    /// another.
    private func writeProgram(_ program: String, of app: ShippedApp, identifier: String, host: String) throws {
        let files = FileManager.default, made = program + ".new"
        try? files.removeItem(atPath: made)
        defer { try? files.removeItem(atPath: made) }
        try files.copyItem(atPath: host.appending(component: Self.start), toPath: made)
        let directory = (app.path.resolved ?? app.path).parent
        try sign(executableAt: made, as: identifier,
                 entitledTo: .standalone(identifier: identifier, directory: directory, shipped: app.entitlements))
        if files.contentsEqual(atPath: made, andPath: program) { return }
        giveToTheBundles(made)
        isTold = false
        let moved = made.withKernelsPath { from in program.withKernelsPath { to in rename(from, to) } }
        if moved != 0 { throw StandaloneError.files(String(cString: strerror(errno))) }
    }

    /// Puts a property list where the system reads it, unless it is what is there.
    private func write(_ list: [String: Any], to path: String) throws {
        if let there = NSDictionary(contentsOfFile: path), there.isEqual(to: list) { return }
        let files = FileManager.default, directory = path.parent
        if !files.fileExists(atPath: directory) {
            try files.createDirectory(atPath: directory, withIntermediateDirectories: false)
            giveToTheBundles(directory)
        }
        isTold = false
        let data = try PropertyListSerialization.data(fromPropertyList: list, format: .binary, options: 0)
        try (data as NSData).write(toFile: path, options: .atomic)
        giveToTheBundles(path)
    }

    /// Whose the bundle is, what is put into it is too: a device's installer takes
    /// an app away again as itself, and a package is installed as root.
    private func giveToTheBundles(_ path: String) {
        var whose = stat()
        guard path.parent.withKernelsPath({ stat($0, &whose) }) == 0 else { return }
        path.withKernelsPath { _ = lchown($0, whose.st_uid, whose.st_gid) }
    }
}

// MARK: -

/// What the system asks the person in, for each thing an app may ask for. The
/// words are the app's, under the key or under the one that asked for the same
/// thing before it; and the add-on's where the app has neither, since it is older
/// than most of the keys and iOS ends a process that asks without one. The
/// host's are the launcher's, which speaks of an app it started.
private struct Purpose {
    let key: String
    var elder: String?
    let english, japanese: String

    /// The app's words for it, of its Info.plist or of a language's strings.
    func words(in list: [String: Any]) -> String? {
        [key, elder].lazy.compactMap { $0 }.compactMap { list[$0] as? String }.first { !$0.isEmpty }
    }

    /// The add-on's, in the two languages it has.
    func ours(in language: String) -> String? {
        switch language {
        case "en": english
        case "ja": japanese
        default: nil
        }
    }

    static let all = [
        Purpose(key: "NSCameraUsageDescription",
                english: "This app is trying to use the camera.",
                japanese: "このアプリが、カメラを使用しようとしています。"),
        Purpose(key: "NSMicrophoneUsageDescription",
                english: "This app is trying to use the microphone.",
                japanese: "このアプリが、マイクを使用しようとしています。"),
        Purpose(key: "NSLocationWhenInUseUsageDescription", elder: "NSLocationUsageDescription",
                english: "This app is trying to get your current location.",
                japanese: "このアプリが、現在地を取得しようとしています。"),
        Purpose(key: "NSPhotoLibraryUsageDescription",
                english: "This app is trying to use your photo library.",
                japanese: "このアプリが、写真ライブラリを使用しようとしています。"),
        Purpose(key: "NSPhotoLibraryAddUsageDescription", elder: "NSPhotoLibraryUsageDescription",
                english: "This app is trying to save a picture to your photo library.",
                japanese: "このアプリが、写真ライブラリに画像を保存しようとしています。"),
        Purpose(key: "NSContactsUsageDescription",
                english: "This app is trying to use your contacts.",
                japanese: "このアプリが、連絡先を使用しようとしています。"),
        Purpose(key: "NSCalendarsUsageDescription",
                english: "This app is trying to use your calendars.",
                japanese: "このアプリが、カレンダーを使用しようとしています。"),
        Purpose(key: "NSCalendarsFullAccessUsageDescription", elder: "NSCalendarsUsageDescription",
                english: "This app is trying to use your calendars.",
                japanese: "このアプリが、カレンダーを使用しようとしています。"),
        Purpose(key: "NSRemindersUsageDescription",
                english: "This app is trying to use your reminders.",
                japanese: "このアプリが、リマインダーを使用しようとしています。"),
        Purpose(key: "NSRemindersFullAccessUsageDescription", elder: "NSRemindersUsageDescription",
                english: "This app is trying to use your reminders.",
                japanese: "このアプリが、リマインダーを使用しようとしています。"),
        Purpose(key: "NSAppleMusicUsageDescription",
                english: "This app is trying to use your music library.",
                japanese: "このアプリが、ミュージックライブラリを使用しようとしています。"),
        Purpose(key: "NSBluetoothAlwaysUsageDescription", elder: "NSBluetoothPeripheralUsageDescription",
                english: "This app is trying to use Bluetooth.",
                japanese: "このアプリが、Bluetoothを使用しようとしています。"),
        Purpose(key: "NSLocalNetworkUsageDescription",
                english: "This app is trying to connect to devices on your local network.",
                japanese: "このアプリが、ローカルネットワーク上の機器に接続しようとしています。"),
        Purpose(key: "NSFaceIDUsageDescription",
                english: "This app is trying to use Face ID.",
                japanese: "このアプリが、Face IDを使用しようとしています。"),
    ]
}

private func propertyList(at path: String) -> [String: Any]? {
    NSDictionary(contentsOfFile: path) as? [String: Any]
}

extension FileManager {
    /// What is in a directory, by name; nothing where it is not one.
    func names(in directory: String) -> [String] { (try? contentsOfDirectory(atPath: directory)) ?? [] }
}

/// Paths are strings here and not URLs: a signature, an Info.plist and installd have
/// them so, and one is held against another.
extension String {
    func appending(component: String) -> String { (self as NSString).appendingPathComponent(component) }
    var parent: String { (self as NSString).deletingLastPathComponent }
    var lastComponent: String { (self as NSString).lastPathComponent }
    var withoutExtension: String { (self as NSString).deletingPathExtension }
    var pathExtension: String { (self as NSString).pathExtension }
    fileprivate var isPicture: Bool { pathExtension.caseInsensitiveCompare("png") == .orderedSame }

    /// As the kernel has it: /var is a link, and what an entitlement says of a path is
    /// held against the file's own. Nil where nothing is there.
    var resolved: String? {
        var real = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard withKernelsPath({ realpath($0, &real) != nil }) == true else { return nil }
        return String(cString: real)
    }

    /// The path as a system call takes it. Nil where it cannot be one.
    @discardableResult
    func withKernelsPath<Result>(_ body: (UnsafePointer<CChar>) -> Result) -> Result? {
        var path = [CChar](repeating: 0, count: Int(PATH_MAX))
        return (self as NSString).getFileSystemRepresentation(&path, maxLength: path.count) ? body(path) : nil
    }
}
