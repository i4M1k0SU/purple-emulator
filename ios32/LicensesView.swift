import SwiftUI
import UIKit

/// Settings > Licenses: the app's own licence, and what the app is made of that someone else
/// wrote, each with the licence it is used under, as an App Store app lists them. A row is a name,
/// and under it the version and the licence; it opens the licence's text.
///
/// The entries are LicenseList's, made as the app is built (see LicenseEntry). The app's own
/// licence is a section of its own above the rest, so that it is the first thing on the screen
/// and is not read as one more part among the others; its page is the permission for the App
/// Store, the note on the names and the icon, and the GPL's whole text, in that order. The list
/// takes the entries as arguments, with the build's for defaults, so that a check can draw
/// it with entries of its own (tools/licenses_view_check.swift).
///
/// Names, versions and licences are shown verbatim -- they are names, in both languages -- but for
/// a licence the manifest gives words for (LicenseEntry.shownLicense).
struct LicensesView: View {
    var own: LicenseEntry? = LicenseList.built.own
    var thirdParty: [LicenseEntry] = LicenseList.built.thirdParty

    var body: some View {
        List {
            if let own {
                Section {
                    LicenseRow(entry: own)
                }
            }
            Section {
                ForEach(thirdParty) { LicenseRow(entry: $0) }
            } footer: {
                Text("Software by other developers that is built into this app, and the licenses it is used under.")
            }
        }
        .navigationTitle("Licenses")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// One entry of the list: its name, the version and licence under it, and the way to its text.
private struct LicenseRow: View {
    let entry: LicenseEntry

    var body: some View {
        NavigationLink {
            LicenseTextPage(entry: entry)
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: entry.name)
                Text(verbatim: entry.summary)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

/// An entry's licence, whole: a few lines that say which version and which licence, and the text.
///
/// The page is one UITextView rather than SwiftUI's Text, because the text is to be selected --
/// a part of it, as anywhere else on the system -- and a Text with selection enabled offers to copy
/// all of itself and nothing less. The view scrolls the heading with the text, so that the whole
/// page is one thing to read and to select from.
struct LicenseTextPage: View {
    let entry: LicenseEntry

    var body: some View {
        LicenseTextView(heading: Self.heading(of: entry), text: entry.text)
            .navigationTitle(entry.name)
            .navigationBarTitleDisplayMode(.inline)
    }

    /// The lines over the text: the version where there is one, and the licence -- with what it
    /// was chosen from, where the part is offered under a choice, so that the page says why the
    /// text under it is that licence's and not another's.
    static func heading(of entry: LicenseEntry) -> String {
        var lines: [String] = []
        if !entry.version.isEmpty {
            lines.append("Version: %@".localised(entry.version))
        }
        if let offered = entry.offered {
            lines.append("License %1$@ (chosen from %2$@)".localised(entry.shownLicense, offered))
        } else {
            lines.append("License %@".localised(entry.shownLicense))
        }
        return lines.joined(separator: "\n")
    }
}

/// The text, read-only, selectable and scrolling: a UITextView that cannot be edited.
///
/// The heading is set in the secondary colour and the text in the body's, both at text styles, so
/// that they follow the reader's text size. The text is shown by its paragraphs rather than its
/// lines (LicenseLayout): a paragraph's lines joined, so that the view wraps it once at the
/// screen's width; a list item hanging from its marker; a heading in the headline's style without
/// its marks; a centred title centred; a table or an indented block as written, in a fixed-width
/// face; a rule clipped at the screen's edge rather than wrapped. What a selection copies is what
/// is shown -- the joined paragraphs -- with the same words as the text. No data detectors: an
/// address in a licence is part of its words, not a way out of the screen.
struct LicenseTextView: UIViewRepresentable {
    let heading: String
    let text: String

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.isEditable = false
        view.isSelectable = true
        view.isScrollEnabled = true
        view.alwaysBounceVertical = true
        view.adjustsFontForContentSizeCategory = true
        view.dataDetectorTypes = []
        view.backgroundColor = .systemBackground
        view.textContainerInset = UIEdgeInsets(top: 16, left: 12, bottom: 24, right: 12)
        view.attributedText = page
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        let wanted = page
        if view.attributedText.string != wanted.string {
            view.attributedText = wanted
        }
    }

    /// The heading, a blank line, and the text's paragraphs: a block a line, paragraphs a blank
    /// line apart -- LicenseLayout.shown's text, with each block's style.
    var page: NSAttributedString {
        let page = NSMutableAttributedString(string: heading + "\n\n", attributes: [
            .font: UIFont.preferredFont(forTextStyle: .subheadline),
            .foregroundColor: UIColor.secondaryLabel,
        ])
        let paragraphs = LicenseLayout.paragraphs(of: text)
        for (p, blocks) in paragraphs.enumerated() {
            if p > 0 {
                page.append(NSAttributedString(string: "\n", attributes: Self.style(of: .prose(""))))
            }
            for (b, block) in blocks.enumerated() {
                let last = p == paragraphs.count - 1 && b == blocks.count - 1
                page.append(NSAttributedString(string: block.shown + (last ? "" : "\n"),
                                               attributes: Self.style(of: block)))
            }
        }
        return page
    }

    /// How a block is set.
    static func style(of block: LicenseBlock) -> [NSAttributedString.Key: Any] {
        let body = UIFont.preferredFont(forTextStyle: .footnote)
        let paragraph = NSMutableParagraphStyle()
        var font = body
        var colour = UIColor.label
        switch block {
        case .heading:
            font = UIFont.preferredFont(forTextStyle: .headline)
            paragraph.paragraphSpacingBefore = 4
        case .prose, .line:
            break
        case .item(_, let marker, let nested):
            paragraph.firstLineHeadIndent = nested ? 12 : 0
            paragraph.headIndent = paragraph.firstLineHeadIndent
                + ((marker + " ") as NSString).size(withAttributes: [.font: body]).width
        case .rule:
            colour = .secondaryLabel
            paragraph.lineBreakMode = .byClipping
        case .centered:
            paragraph.alignment = .center
        case .verbatim:
            font = UIFontMetrics(forTextStyle: .footnote)
                .scaledFont(for: .monospacedSystemFont(ofSize: 12, weight: .regular))
        }
        return [.font: font, .foregroundColor: colour, .paragraphStyle: paragraph]
    }
}
