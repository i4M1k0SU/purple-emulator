// The App Store app's script, for a device that can run a 32-bit app.
//
// The store's servers say of an app that has no 64-bit code that it is
// "is32bitOnly", or that it "requires32bit". The script asks for the two by
// those names, in one place each, and an app that has either is left out of
// lists and has its button disabled, with a line that its developer has to
// update it. Asked for by a name nobody sends, neither is ever true. All else
// the script decides stays as it is.
import Foundation
import JavaScriptCore

@objc(PurpleStoreScript)
public final class PurpleStoreScript: NSObject {
    /// `script` so changed, or nil when it does not ask for either.
    @objc public static func changed(_ script: String) -> String? {
        var ours: String?
        for name in ["is32bitOnly", "requires32bit"] {
            for quote in ["\"", "'"] {
                let asked = quote + name + quote
                guard script.range(of: asked, options: .literal) != nil else { continue }
                ours = (ours ?? script).replacingOccurrences(of: asked, with: "\(quote)-\(name)\(quote)", options: .literal)
            }
        }
        return ours
    }

    /// The app has the script in a file, and JavaScriptCore read it from there, by a
    /// class Apple does not publish: +[JSScript scriptOfType:memoryMappedFromASCIIFile:
    /// withSourceURL:andBytecodeCache:inVirtualMachine:error:]. The same script as
    /// that would make of `file`, but changed; nil when there is nothing to change,
    /// or no such class. Without a cache of what it compiles to: the one the app
    /// names is of the script as it was.
    @objc public static func script(ofType type: Int, file: URL, sourceURL: URL?,
                                    in machine: JSVirtualMachine?) -> AnyObject? {
        guard let maker = NSClassFromString("JSScript") as AnyObject?,
              let script = try? String(contentsOf: file, encoding: .ascii), let ours = changed(script) else { return nil }
        return maker.script?(ofType: type, source: ours, sourceURL: sourceURL, cache: nil, machine: machine, error: nil)
    }
}

/// What the class is asked, which is sent to it as to any object: what does not have
/// the method is not sent it.
@objc private protocol ScriptMaker {
    @objc(scriptOfType:withSource:andSourceURL:andBytecodeCache:inVirtualMachine:error:)
    func script(ofType type: Int, source: String, sourceURL: URL?, cache: URL?, machine: JSVirtualMachine?,
                error: NSErrorPointer) -> AnyObject?
}
