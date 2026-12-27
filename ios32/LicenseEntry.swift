import Foundation

/// One part of the app and the licence it is used under: a row of Settings > Licenses and the
/// page it opens.
///
/// The entries themselves are generated, into ios32/LicenseTexts.swift, by tools/licenses.py from
/// licenses/licenses.toml, rust/Cargo.lock and the texts in licenses/; the suite fails while that
/// file is stale. They are Swift rather than a resource so that nothing has to be found in the
/// bundle at run time, and so that the checks compile exactly what the app compiles: this file,
/// that one and Localisation.swift need nothing but Foundation (tools/licenses_check.swift prints
/// every entry back).
///
/// `own` is the app's own licence -- GPL-3.0-only, with the App Store permission its maintainer
/// holds and the note on the names and the icon -- listed first in a section of its own.
/// `thirdParty` is everything else.
struct LicenseEntry: Identifiable, Equatable {
    /// The name of its text in licenses/, which is unique.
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
    /// The licence's text, exactly as licenses/<id>.txt has it but for that file's last newline.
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
