// What a standalone app's process begins as: the one program in its bundle
// (docs/standalone.md). It loads Purple Emulator from where the add-on's package
// has it and goes on as its main(), so that an app that is installed runs the
// one the device has now, and not the one it was installed with.
import Foundation

#if os(iOS)
import UIKit
#endif

@main
enum Start {
    private static let host = PurpleRootPath("/Library/PurpleAddon/ios32.app/ios32").map { String(cString: $0) } ?? ""

    static func main() {
        if let status = autoreleasepool(invoking: goOnAsTheHost) { exit(status) }
        #if os(iOS)
        UIApplicationMain(CommandLine.argc, CommandLine.unsafeArgv, nil, NSStringFromClass(PurpleAddonWithoutHost.self))
        #else
        exit(1)
        #endif
    }

    /// What the host's main() ended with. Nil without one.
    private static func goOnAsTheHost() -> Int32? {
        typealias Main = @convention(c) (Int32, UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) -> Int32
        typealias RootPath = @convention(c) (UnsafePointer<CChar>) -> UnsafePointer<CChar>?
        let loaded = dlopen(host, RTLD_NOW | RTLD_GLOBAL)
        let said = loaded == nil ? dlerror().map { String(cString: $0) } : nil
        if let loaded, let main = dlsym(loaded, "main") {
            // It is the same for every kind of jailbreak, and is told where this one's files are.
            dlsym(loaded, "PurpleAddonRootPath")?.storeBytes(of: PurpleRootPath, as: RootPath.self)
            return unsafeBitCast(main, to: Main.self)(CommandLine.argc, CommandLine.unsafeArgv)
        }
        NSLog("PurpleAddon: the host did not load: %@", said ?? "it has no main")
        #if os(iOS)
        if access(host, F_OK) == 0 { PurpleAddonWithoutHost.why = said ?? "main" }
        #endif
        return nil
    }
}

#if os(iOS)
/// Without it -- the package was removed, or what is there does not load -- an
/// app that only closed again would say nothing of why.
@objc(PurpleAddonWithoutHost)
final class PurpleAddonWithoutHost: UIResponder, UIApplicationDelegate {
    /// Nil where the host is not there at all.
    static var why: String?

    var window: UIWindow?

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        let window = UIWindow(frame: UIScreen.main.bounds), page = UIViewController()
        self.window = window
        window.rootViewController = page
        window.makeKeyAndVisible()
        let isJapanese = Locale.preferredLanguages.first?.hasPrefix("ja") == true
        let absent = isJapanese ? "このアプリの起動には Purple Addon が必要です。インストールしてから、もう一度開いてください。"
            : "This app needs Purple Addon to start. Install it, then open the app again."
        let alert = UIAlertController(title: isJapanese ? "Purple Addon を読み込めません" : "Purple Addon could not be loaded",
                                      message: Self.why ?? absent, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default) { _ in exit(1) })
        page.present(alert, animated: true)
        return true
    }
}
#endif
