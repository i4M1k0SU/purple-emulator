// standalone <X.app> <host.app> <directory>: makes the bundle Standalone.swift describes
// of X.app, in `directory`. For a Mac, where the suite asks it what it makes.
//
// standalone --refresh <host.app> <directory>: brings every such bundle in
// `directory` up to the host. On a device, as the package is installed, it is told
// neither: the host is the package's, and the directory the one that has those of the
// apps that are installed.
//
// standalone --sweep <directory>: StandaloneBundle.sweep, for the suite.
import Foundation

private func complain(_ words: String) {
    FileHandle.standardError.write(Data((words + "\n").utf8))
}

private func refresh(host: String, directory: String) -> Int32 {
    let files = FileManager.default
    var found = 0, done = 0
    for identifier in files.names(in: directory) {
        let own = directory.appending(component: identifier)
        for name in files.names(in: own) {
            let bundle = StandaloneBundle(at: own.appending(component: name))
            // One whose app is gone is installd's to take away.
            guard let app = bundle.guest, files.fileExists(atPath: app) else { continue }
            found += 1
            do {
                try bundle.make(of: ShippedApp(at: app), host: host)
                done += 1
            } catch {
                complain("error: \(name): \(error.localizedDescription)")
            }
        }
    }
    print("Purple Addon: \(done) of \(found) installed 32-bit apps are up to date")
    return done == found ? 0 : 1
}

private func make(_ path: String, host: String, directory: String) -> Int32? {
    let app = ShippedApp(at: path)
    guard let bundle = StandaloneBundle(of: app, in: directory) else { return nil }
    do {
        try bundle.make(of: app, host: host)
        return 0
    } catch {
        complain("error: \(error.localizedDescription)")
        let code = (error as NSError).code
        return (1..<100).contains(code) ? Int32(code) : 1
    }
}

private let arguments = Array(CommandLine.arguments.dropFirst())
private var status: Int32?
switch (arguments.first, arguments.count) {
#if PACKAGED
case ("--refresh", 1):
    let host = PurpleRootPath("/Library/PurpleAddon/ios32.app").map { String(cString: $0) }
    let directory = PurpleRootPath("/var/mobile/Library/PurpleAddon").map { String(cString: $0) }
    if let host, let directory { status = refresh(host: host, directory: directory) }
#endif
case ("--refresh", 3):
    status = refresh(host: arguments[1], directory: arguments[2])
case ("--sweep", 2):
    print(StandaloneBundle.sweep(arguments[1]))
    status = 0
case (_, 3):
    status = make(arguments[0], host: arguments[1], directory: arguments[2])
default:
    break
}
if status == nil {
    complain("""
        usage: standalone <X.app> <host.app> <directory>
               standalone --refresh <host.app> <directory>
               standalone --sweep <directory>
        """)
}
exit(status ?? 2)
