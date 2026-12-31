// The licence screen as the app draws it, run by Mac Catalyst's SwiftUI: ios32/LicensesView.swift
// with ios32/LicenseEntry.swift, ios32/LicenseLayout.swift and ios32/Localisation.swift, as the app
// compiles them, and this file for a main.
//
//   swiftc -parse-as-library -target arm64-apple-ios17.0-macabi ... ios32/LicenseEntry.swift \
//       ios32/LicenseLayout.swift ios32/LicensesView.swift ios32/Localisation.swift tools/licenses_view_check.swift
//
// Built into an app and opened by tests/checks/licenses.py
// (check_the_licenses_screen_lists_and_opens_each_text), and a second time with the page's reflow
// taken out of ios32/LicensesView.swift, to see the check fail without it. It draws the list in a navigation stack
// as 設定 pushes it, counts its rows, opens each row as a tap does -- the list's own
// selection of the row, the app's own first and then the rest -- and reads the page it pushes: the
// navigation title, the text view's text, whether it can be edited, selected and scrolled, and
// whether a part of it can be selected and the view scrolled to its end. Then it draws the list
// again without an entry of the app's own, which the list still has a shape for. One JSON object
// a line.
import SwiftUI
import UIKit

/// What the screen lists: the app's bundle has it, and this one's has none, so the check puts a
/// file tools/licenses.py wrote in place of the bundle's.
let list = LicenseList.built

func say(_ fields: [String: Any]) {
    let data = try! JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys])
    print(String(decoding: data, as: UTF8.self))
    fflush(stdout)
}

func all<T>(_ type: T.Type, in view: UIView) -> [T] {
    ((view as? T).map { [$0] } ?? []) + view.subviews.flatMap { all(type, in: $0) }
}

func navigation(_ controller: UIViewController) -> UINavigationController? {
    if let n = controller as? UINavigationController { return n }
    for child in controller.children {
        if let n = navigation(child) { return n }
    }
    return nil
}

@main final class AppDelegate: UIResponder, UIApplicationDelegate {
    var window: UIWindow?

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        let w = UIWindow(frame: CGRect(x: 0, y: 0, width: 420, height: 820))
        window = w
        show(LicensesView(own: list.own, thirdParty: list.thirdParty))
        w.makeKeyAndVisible()
        after {
            self.rows("the list", then: {
                let own = list.own.map { [$0] } ?? []
                self.open(0, of: own, section: 0, then: {
                    self.open(0, of: list.thirdParty, then: self.withoutOwn)
                })
            })
        }
        return true
    }

    func after(_ seconds: Double = 0.8, _ body: @escaping () -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: body)
    }

    func show(_ list: LicensesView) {
        window?.rootViewController = UIHostingController(rootView: NavigationStack { list })
    }

    var table: UICollectionView? {
        window.flatMap { all(UICollectionView.self, in: $0).first }
    }

    /// The list's title, its sections and the rows of each, and whether every row has a cell with
    /// room for its two lines. What a row says is SwiftUI's drawing and not a view to read; the page
    /// each row opens says whose row it is.
    func rows(_ name: String, then next: @escaping () -> Void) {
        guard let w = window, let table else {
            say(["step": name, "error": "no collection view"])
            exit(1)
        }
        w.layoutIfNeeded()
        let counts = (0..<table.numberOfSections).map { table.numberOfItems(inSection: $0) }
        var heights: [Double] = []
        for (section, count) in counts.enumerated() {
            for item in 0..<count {
                let path = IndexPath(item: item, section: section)
                table.scrollToItem(at: path, at: .centeredVertically, animated: false)
                table.layoutIfNeeded()
                heights.append(Double(table.cellForItem(at: path)?.bounds.height ?? 0))
            }
        }
        let title = navigation(w.rootViewController!)?.topViewController?.navigationItem.title ?? ""
        say(["step": name, "title": title, "rows": counts,
             "every row two lines high": heights.allSatisfy { $0 >= 2 * UIFont.preferredFont(forTextStyle: .footnote).lineHeight }])
        next()
    }

    /// Opens the k'th row as a tap does, reads the page, and goes back for the next.
    func open(_ k: Int, of entries: [LicenseEntry], section: Int? = nil, then next: @escaping () -> Void) {
        guard k < entries.count else { return next() }
        guard let w = window, let table else { exit(1) }
        let path = IndexPath(item: k, section: section ?? table.numberOfSections - 1)
        table.scrollToItem(at: path, at: .centeredVertically, animated: false)
        table.layoutIfNeeded()
        table.selectItem(at: path, animated: false, scrollPosition: [])
        table.delegate?.collectionView?(table, didSelectItemAt: path)
        after(1.0) {
            w.layoutIfNeeded()
            let nav = navigation(w.rootViewController!)
            let views = all(UITextView.self, in: w)
            var fields: [String: Any] = ["step": "open", "id": entries[k].id,
                                         "title": nav?.topViewController?.navigationItem.title ?? "",
                                         "depth": nav?.viewControllers.count ?? 0, "text views": views.count]
            if let view = views.first {
                let length = (view.text as NSString).length
                view.selectedRange = NSRange(location: 0, length: min(10, length))
                let selected = (view.text as NSString).substring(with: view.selectedRange)
                let bottom = max(0, view.contentSize.height - view.bounds.height + view.adjustedContentInset.bottom)
                view.setContentOffset(CGPoint(x: 0, y: bottom), animated: false)
                fields["text"] = view.text ?? ""
                fields["editable"] = view.isEditable
                fields["selectable"] = view.isSelectable
                fields["scrolls"] = view.isScrollEnabled
                fields["selected"] = selected
                fields["taller than its view"] = view.contentSize.height > view.bounds.height
                fields["scrolled to its end"] = bottom > 0 && abs(view.contentOffset.y - bottom) < 1
                fields["fills the width"] = abs(view.frame.width - w.bounds.width) < 1
                // Each run's face: its text style, or "monospaced"; and the runs set as headings.
                var faces = Set<String>()
                var headings: [String] = []
                let whole = view.attributedText!
                whole.enumerateAttribute(.font, in: NSRange(location: 0, length: whole.length)) { value, range, _ in
                    guard let font = value as? UIFont else { return }
                    let style = font.fontDescriptor.object(forKey: .textStyle) as? String
                    faces.insert(font.fontDescriptor.symbolicTraits.contains(.traitMonoSpace) ? "monospaced"
                                 : style ?? font.fontName)
                    if style == UIFont.TextStyle.headline.rawValue {
                        headings.append((whole.string as NSString).substring(with: range)
                            .trimmingCharacters(in: .newlines))
                    }
                }
                fields["fonts"] = faces.sorted()
                fields["headings"] = headings
            }
            say(fields)
            nav?.popToRootViewController(animated: false)
            self.after(0.5) { self.open(k + 1, of: entries, section: section, then: next) }
        }
    }

    /// The list without an entry of the app's own: the rest, alone.
    func withoutOwn() {
        show(LicensesView(own: nil, thirdParty: list.thirdParty))
        after { self.rows("without an own entry", then: { exit(0) }) }
    }
}
