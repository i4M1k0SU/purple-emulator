// In installd: the 32-bit apps that are installed, and their bundles. What it asks of
// an app, and when, is in PurpleAddonInstall.x; what it is answered is worked out here.
import Foundation

/// The bundles of the installed apps, among what is the jailbreak's, and there where
/// installd may write.
@objc(PurpleInstalledApps)
public final class PurpleInstalledApps: NSObject {
    private let host, link, apps: String

    /// - Parameters:
    ///   - host: the host's bundle, in the add-on's package.
    ///   - bundles: the directory that has the bundles, by the way that goes by the link
    ///     (see `way(to:)`).
    ///   - apps: where the system has the apps.
    @objc public init(host: String, bundles: String, apps: String) {
        self.host = host
        self.link = bundles
        self.apps = apps
    }

    /// The directory of the bundles as the kernel has it, since a rootless jailbreak's
    /// /var/jb is a link: LaunchServices keeps where an app is. The package makes it, and
    /// where it is not there no app is given a bundle.
    private var bundles: String? { link.resolved }

    /// The bundle of an app that is being installed: beside it, in the directory it was
    /// unpacked to, which installd takes away. Not by an app's name, or it would find two
    /// there.
    private func staged(_ app: ShippedApp) -> StandaloneBundle {
        let own = app.path.parent.appending(component: "PurpleAddon")
        return StandaloneBundle(at: own.appending(component: app.path.lastComponent))
    }

    private func placed(_ app: ShippedApp) -> StandaloneBundle? {
        bundles.flatMap { StandaloneBundle(of: app, in: $0) }
    }

    /// The bundle made of the app at `path`, where that is a 32-bit app that has one. An
    /// app is asked what it is each time: a package could hold a directory of that name
    /// beside any app, and what is in it would speak for the app.
    @objc public func bundle(of path: String) -> String? {
        let app = ShippedApp(at: path)
        var made = staged(app)
        if !FileManager.default.fileExists(atPath: made.path) {
            // An update has the identifier of the one that is there, and not its place.
            guard let placed = placed(app), placed.isOf(app) else { return nil }
            made = placed
        }
        return app.isThirtyTwoBitOnly ? made.path : nil
    }

    /// The way by which installd finds a bundle. It takes a path that begins with /private
    /// for one of /var or /tmp and looks without that, and what a rootless jailbreak's
    /// /var/jb is a link to is in /private/preboot, where that finds nothing. So it is given
    /// the way by the link, and has to be told where the bundle really is once it has looked.
    @objc public func way(to bundle: String) -> String {
        let own = bundle.parent
        guard own.parent == bundles else { return bundle }
        return link.appending(component: own.lastComponent).appending(component: bundle.lastComponent)
    }

    /// A package has been unpacked to `directory`. The bundle made here is for the checks
    /// that follow, and goes with the directory.
    @objc public func unpacked(to directory: String) {
        for name in FileManager.default.names(in: directory) where name.pathExtension == "app" {
            let app = ShippedApp(at: directory.appending(component: name))
            guard app.isThirtyTwoBitOnly else { continue }
            let bundle = staged(app)
            // Not the package's own, if it came with one.
            try? FileManager.default.removeItem(atPath: bundle.path.parent)
            do {
                try bundle.make(of: app, host: host)
                say("a 32-bit app is being installed")
            } catch {
                say("a 32-bit app is left to the system: \(error.localizedDescription)")
            }
        }
    }

    /// LaunchServices is about to be told of the app at `path`, which is where it stays by
    /// now. Where that is goes into the bundle, so this is where the bundle of an installed
    /// app is made. `take` has installd take the bundle for the app, or say why it does not.
    @objc public func tell(of path: String, take: (_ bundle: String, _ error: NSErrorPointer) -> Bool) {
        let app = ShippedApp(at: path)
        guard app.isThirtyTwoBitOnly else { return }
        guard let bundle = placed(app) else { return say("a 32-bit app has no bundle to start: there is no place for one") }
        var why: Error?
        do { try bundle.make(of: app, host: host) } catch { why = error }
        // The one it has does, where another cannot be made.
        let isThere = why == nil || bundle.isOf(app)
        var refused: NSError?
        if isThere, take(bundle.path, &refused) {
            bundle.isTold = true
            if let why { say("a 32-bit app keeps the bundle it has: \(why.localizedDescription)") }
            return
        }
        // One the system is not told of is not to stay: an app is given another as
        // installd starts by there being none.
        if isThere { try? FileManager.default.removeItem(atPath: bundle.path.parent) }
        why = refused ?? why
        say("a 32-bit app has no bundle to start: \(why?.localizedDescription ?? "there is no place for one")")
    }

    /// Takes away the bundles whose app is there no more.
    @objc public func sweep() {
        if let bundles { _ = StandaloneBundle.sweep(bundles) }
    }

    /// The apps and their bundles are in two places, and one can be without the other: a
    /// jailbreak that is taken away has the bundles with it. An app without one is given it
    /// as LaunchServices is told of the app again, which installd alone can have done:
    /// `register` has it do so for an identifier, or say why it did not. So is one whose
    /// bundle has been brought up to a new package since the system was told of it.
    @objc public func seeToTheApps(by register: (_ identifier: String, _ error: NSErrorPointer) -> Bool) {
        guard bundles != nil else { return }
        sweep()
        let files = FileManager.default
        for container in files.names(in: apps) {
            let directory = apps.appending(component: container)
            for name in files.names(in: directory) where name.pathExtension == "app" {
                let app = ShippedApp(at: directory.appending(component: name))
                guard app.isThirtyTwoBitOnly, let identifier = app.identifier, let bundle = placed(app) else { continue }
                let had = bundle.isOf(app)
                guard !had || !bundle.isTold else { continue }
                var why: NSError?
                if register(identifier, &why) {
                    say(had ? "the system is told of a 32-bit app's bundle as it is now" : "a 32-bit app has its bundle again")
                } else {
                    // Asked for its bundle, perhaps, and then not taking it.
                    bundle.isTold = false
                    say("the system was not told of a 32-bit app: \(why?.localizedDescription ?? "no reason is given")")
                }
            }
        }
    }

    /// What is said here is in the system's log under installd's name.
    private func say(_ words: String) { NSLog("PurpleAddon: %@", words) }
}
