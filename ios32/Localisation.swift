import Foundation

/// The launcher in its two languages.
///
/// What is written in the source is Japanese, and the Japanese is the key as
/// well as the words: `Localizable.xcstrings` holds the English of each line
/// filed under the Japanese itself. Keeping it that way round is what lets the
/// comments around each string go on saying why it is worded the way it is --
/// a source full of `apps.delete.confirm` would leave every one of them
/// pointing at something the reader cannot see.
///
/// Which of the two a person gets is the system's own answer rather than a
/// setting here: the built app carries a ja.lproj and an en.lproj, so a phone
/// set to Japanese is handed Japanese and one set to English is handed
/// English. A phone set to neither falls back to CFBundleDevelopmentRegion,
/// which is ja -- see Info-ios32.plist, which says why that key has to be
/// there at all.
///
/// A line the catalog has never heard of comes back as itself, and itself is
/// the Japanese. That is the right way for this to fail: a missing translation
/// is a Japanese sentence in front of an English reader, rather than
/// `apps.delete.confirm` in front of everyone.
///
/// SwiftUI does all of this by itself for a *literal*. `Text("設定")`,
/// `Button("削除")`, `Label`, `Picker` and `navigationTitle` all take a
/// LocalizedStringKey, which is looked up in this same catalog -- so those are
/// left exactly as they were written. What is below is for everything else: a
/// sentence assembled from pieces, a String the model is holding, a UILabel's
/// text. That is most of what this launcher says.
///
/// They are looked up in the host's own bundle. That is the main one but in a
/// standalone app, where it is the app's and has none of these words
/// (docs/standalone.md): what such an app shows goes through here, a literal
/// too, and only `OK` is the same in both languages.
extension Bundle {
    private final class InTheHost {}
    static let host = Bundle(for: InTheHost.self)
}

extension String {
    /// This line of the launcher's Japanese, in the reader's own language.
    var localised: String {
        NSLocalizedString(self, bundle: .host, comment: "")
    }

    /// ...with the parts that are not words filled in.
    ///
    /// A format string rather than interpolation because the two languages do
    /// not put the pieces in the same places: 「%@」を削除しますか？ is
    /// Delete “%@”?, and 「%1$@」の変換に %2$@ かかります would be another
    /// order again in English. Only the catalog can know that, and it cannot
    /// know it about a sentence that was already assembled by the time it was
    /// asked.
    func localised(_ arguments: CVarArg...) -> String {
        String(format: NSLocalizedString(self, bundle: .host, comment: ""), arguments: arguments)
    }
}
