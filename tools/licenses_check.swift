// The licence screen's entries as the app reads them: ios32/LicenseEntry.swift, ios32/LicenseLayout.swift
// and ios32/Localisation.swift as the app compiles them, with this file for a main.
//
//   swiftc -parse-as-library ios32/LicenseEntry.swift ios32/LicenseLayout.swift ios32/Localisation.swift \
//       tools/licenses_check.swift
//
// Reads the file it is given, a list tools/licenses.py wrote, or with none the bundle's, and prints one JSON object: the app's own
// entry (or null) and the rest, in the list's order, each with every field, its row's summary and what
// its page shows of the text (`shown`, LicenseLayout's paragraphs as plain text, and `kinds`, each
// paragraph's blocks by kind). tests/checks/licenses.py builds and runs it, and holds each entry to the
// tool's (check_the_licenses_read_back_as_their_texts).
import Foundation

@main
enum LicensesCheck {
    static func fields(_ entry: LicenseEntry) -> [String: Any] {
        ["id": entry.id, "name": entry.name, "version": entry.version, "license": entry.license,
         "licenseName": entry.licenseName ?? NSNull(), "offered": entry.offered ?? NSNull(), "text": entry.text,
         "summary": entry.summary, "shown": LicenseLayout.shown(LicenseLayout.paragraphs(of: entry.text)),
         "kinds": LicenseLayout.paragraphs(of: entry.text).map { $0.map(kind) }]
    }

    static func kind(_ block: LicenseBlock) -> String {
        switch block {
        case .heading: return "heading"
        case .prose: return "prose"
        case .item: return "item"
        case .line: return "line"
        case .rule: return "rule"
        case .centered: return "centered"
        case .verbatim: return "verbatim"
        }
    }

    static func main() throws {
        let file = CommandLine.arguments.dropFirst().first
        let list = file.map { LicenseList.read(URL(fileURLWithPath: $0)) ?? LicenseList() } ?? LicenseList.built
        let all: [String: Any] = ["own": list.own.map(fields) ?? NSNull(), "thirdParty": list.thirdParty.map(fields)]
        let data = try JSONSerialization.data(withJSONObject: all, options: [.sortedKeys])
        FileHandle.standardOutput.write(data)
    }
}
