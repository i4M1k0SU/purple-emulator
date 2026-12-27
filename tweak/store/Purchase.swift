// What a purchase came back with, of an app with no 64-bit code.
//
// The store's servers sell and hand out such an app as they do any other.
// appstored makes a StoreItem of each app in the answer, with whether it has no
// 64-bit code, and its PurchaseImportTask drops one that has none before there
// is a download: "Unsupported 32-Bit application", and to the person that the
// app's developer has to update it.
import Foundation
import ObjectiveC

@objc(PurplePurchase)
public final class PurplePurchase: NSObject {
    /// Has the items of `task`, a PurchaseImportTask that has not run yet, say that
    /// they have 64-bit code, and returns how many did not. Both are read by the
    /// names of their instance variables, and what does not have them, or has
    /// something else by the name, is left as it is.
    @objc public static func takeEveryItem(of task: AnyObject) -> Int {
        guard let (kept, type) = variable("_storeItems", of: task), type.hasPrefix("@"),
              let items = object_getIvar(task, kept) as? NSArray else { return 0 }
        return items.filter { item in
            let item = item as AnyObject
            // "B": a BOOL, as the compiler writes one in a class.
            guard let (only, type) = variable("_supports32BitOnly", of: item), type == "B" else { return false }
            let place = Unmanaged.passUnretained(item).toOpaque().advanced(by: ivar_getOffset(only))
                .assumingMemoryBound(to: ObjCBool.self)
            let had = place.pointee.boolValue
            place.pointee = false
            return had
        }.count
    }

    private static func variable(_ name: String, of object: AnyObject) -> (Ivar, type: String)? {
        guard let variable = class_getInstanceVariable(object_getClass(object), name),
              let type = ivar_getTypeEncoding(variable) else { return nil }
        return (variable, String(cString: type))
    }
}
