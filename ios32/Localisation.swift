import Foundation

/// The launcher in its two languages.
///
/// What is written in the source is English, and the English is the key as
/// well as the words: `Localizable.xcstrings` holds the Japanese of each line
/// filed under the English itself. Keeping it that way round is what lets the
/// comments around each string go on saying why it is worded the way it is --
/// a source full of `apps.delete.confirm` would leave every one of them
/// pointing at something the reader cannot see.
///
/// Which of the two a person gets is the system's own answer rather than a
/// setting here: the built app carries a ja.lproj and an en.lproj, so a phone
/// set to Japanese is handed Japanese and one set to English is handed
/// English. A phone set to neither is handed English, the project's
/// development region.
///
/// A line the catalog has never heard of comes back as itself, and itself is
/// the English: a sentence somebody can read, rather than
/// `apps.delete.confirm` in front of everyone. Two lines that are one in
/// English and two in Japanese need a key each; see BuildStage.brief.
///
/// SwiftUI does all of this by itself for a *literal*. `Text("Settings")`,
/// `Button("Delete")`, `Label`, `Picker` and `navigationTitle` all take a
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
    /// This line of the launcher's English, in the reader's own language.
    var localised: String {
        NSLocalizedString(self, bundle: .host, comment: "")
    }

    /// ...with the parts that are not words filled in.
    ///
    /// A format string rather than interpolation because the two languages do
    /// not put the pieces in the same places: "Starting %@" has the app's name
    /// last, and its Japanese has it first. Only the catalog can know that,
    /// and it cannot know it about a sentence that was already assembled by the
    /// time it was asked.
    func localised(_ arguments: CVarArg...) -> String {
        String(format: NSLocalizedString(self, bundle: .host, comment: ""), arguments: arguments)
    }
}
