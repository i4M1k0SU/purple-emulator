import Foundation

/// One part of the app and the licence it is used under: a row of Settings > Licenses and the
/// page it opens.
///
/// The entries are made as the app is built, of what that build is made of: a phase of the project
/// has tools/licenses.py write them into the bundle, Licenses.json, from licenses/licenses.toml,
/// the crates rust/Cargo.lock pins and the Rust toolchain, each with its version and its text. So
/// none of it is in the repository to go stale, and the phase fails a build that has no list.
struct LicenseEntry: Identifiable, Equatable, Decodable {
    /// Unique in the list: the manifest's, or the crate's name.
    let id: String
    /// What it is called in the list and over its text.
    let name: String
    /// The version the app ships, or "" where there is none to give (the app's own).
    let version: String
    /// The terms the app uses it under, as an SPDX expression: "MIT", "BSD-3-Clause AND NCSA".
    let license: String
    /// The licence's name as the screen shows it where the expression alone does not say it, as
    /// a key of the catalog: the app's own, whose permission for the App Store is no SPDX
    /// expression. Nil to show `license`.
    let licenseName: String?
    /// What it is offered under where that is a choice ("MIT OR Apache-2.0"), and nil where it is
    /// not. `license` is the one chosen, and `text` is that one's.
    let offered: String?
    /// The licence's text, as its source has it but for the last newline.
    let text: String

    /// The licence as the screen names it, in the reader's language where it is words.
    var shownLicense: String {
        licenseName?.localised ?? license
    }

    /// The line under its name in the list: the version and the licence.
    var summary: String {
        version.isEmpty ? shownLicense : "\(version) · \(shownLicense)"
    }
}

/// The list: Licenses.json as tools/licenses.py writes it.
struct LicenseList: Decodable {
    /// The app's own licence -- GPL-3.0-only, with the App Store permission its maintainer holds and
    /// the note on the names and the icon -- listed first in a section of its own.
    var own: LicenseEntry?
    /// Everything else, in the order of the names.
    var thirdParty: [LicenseEntry] = []

    /// The build's, read the first time the screen asks. A program that is not the app -- a check's --
    /// has no list in its bundle, and an empty one here.
    static let built = Bundle.main.url(forResource: "Licenses", withExtension: "json").flatMap(read) ?? LicenseList()

    static func read(_ url: URL) -> LicenseList? {
        (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(LicenseList.self, from: $0) }
    }
}
