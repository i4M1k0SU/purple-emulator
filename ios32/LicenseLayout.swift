import Foundation

/// How a licence's text is laid out on a phone, which is not how it is written.
///
/// The texts are kept exactly as published (LicenseEntry.text), and as published they are broken
/// into lines of some 72 to 80 characters. A text view that wraps those lines again at a phone's
/// width shows every paragraph ragged, a short line after each long one. So the page shows the
/// text's paragraphs, not its lines: within a paragraph -- lines between blank lines -- a line is
/// joined to the one before it unless it starts something of its own. Only what is shown changes;
/// the words, and their order, are the text's (a check holds every entry to that). What is copied
/// from the page is what it shows.
///
/// The rule, tried on the GPL, the BSD, MIT, zlib and Apache texts and the Rust standard library's
/// notices:
///
/// - A paragraph of one line that is a Markdown heading ("# ", "## ") or the notices' "== name =="
///   is a heading, without its marks.
/// - A paragraph whose lines are all indented twelve columns or more is centred lines, a line each
///   (the GPL's and the Apache License's titles).
/// - A paragraph with a line that has three spaces in a row inside it is a table, kept as written
///   (LLVM's list of directories).
/// - A paragraph of more than one line, all indented four columns or more past the text around it,
///   whose first line is no list item, is an indented block, kept as written (the GPL's sample
///   notices). The text around it is the indentation of the lines last joined, which a heading
///   forgets: a text indented as a whole, as some notices are, is not a block in itself.
/// - Otherwise a line starts a block of its own when it is a list item ("-", "*", "•", "(a)",
///   "a)", "1." and a space; a letter or a number only after a line that ends a sentence, so that
///   "section" at a line's end followed by "7." is one sentence), a copyright line ("Copyright",
///   "COPYRIGHT", "(c)", "©") or a line of one repeated character (a rule); and when it is
///   indented further than the block's first line, other than to the column a list item's text
///   starts at. Any other line is joined to the block, with a space -- or with none after a word
///   broken by a hyphen. A block that starts twelve columns in is a centred line. A copyright
///   line, a rule and a centred line take no continuation.
enum LicenseBlock: Equatable {
    /// A heading, without the marks it was written with.
    case heading(String)
    /// A paragraph's lines, joined.
    case prose(String)
    /// A list item and its continuation, joined, with its marker; `nested` where the item was
    /// indented in the text.
    case item(String, marker: String, nested: Bool)
    /// A copyright line, alone.
    case line(String)
    /// A line of one character repeated, kept whole.
    case rule(String)
    /// A line that was centred by its indentation.
    case centered(String)
    /// An indented block or a table: its lines as written.
    case verbatim(String)

    /// What the page shows of it.
    var shown: String {
        switch self {
        case .heading(let s), .prose(let s), .line(let s), .rule(let s), .centered(let s), .verbatim(let s):
            return s
        case .item(let s, _, _):
            return s
        }
    }
}

enum LicenseLayout {
    /// The text's paragraphs, each a list of blocks, by the rule above.
    static func paragraphs(of text: String) -> [[LicenseBlock]] {
        var paragraphs: [[Substring]] = []
        var current: [Substring] = []
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.allSatisfy(\.isWhitespace) {
                if !current.isEmpty { paragraphs.append(current); current = [] }
            } else {
                current.append(line)
            }
        }
        if !current.isEmpty { paragraphs.append(current) }

        var base: Int? = 0
        var out: [[LicenseBlock]] = []
        for lines in paragraphs {
            let first = trimmed(lines[0])
            if lines.count == 1, indentation(lines[0]) == 0, let title = heading(first) {
                out.append([.heading(title)])
                base = nil
                continue
            }
            if lines.allSatisfy({ indentation($0) >= 12 }) {
                out.append(lines.map { .centered(trimmed($0)) })
                continue
            }
            if lines.count > 1, lines.contains(where: { isTabular(trimmed($0)) }) {
                out.append([.verbatim(lines.joined(separator: "\n"))])
                continue
            }
            if let base, lines.count > 1, lines.allSatisfy({ indentation($0) >= base + 4 }),
               itemMarker(first) == nil {
                out.append([.verbatim(lines.joined(separator: "\n"))])
                continue
            }
            var blocks: [LicenseBlock] = []
            var open: Open?
            var continued: [Int] = []
            var previous: String?
            for raw in lines {
                let at = indentation(raw)
                let content = trimmed(raw)
                defer { previous = content }
                if isRule(content) {
                    if let o = open { blocks.append(o.block) }
                    open = nil
                    blocks.append(.rule(content))
                    continue
                }
                var marker = itemMarker(content)
                if let m = marker, !"-*•".contains(m.first!), let p = previous,
                   !(p.hasSuffix(".") || p.hasSuffix(":") || p.hasSuffix(";")) {
                    marker = nil
                }
                let copyright = isCopyright(content)
                if var o = open, o.joins, marker == nil, !copyright, at <= o.start || at == o.textColumn {
                    o.append(content)
                    open = o
                    continued.append(at)
                    continue
                }
                if let o = open { blocks.append(o.block) }
                if let m = marker {
                    open = Open(kind: .item(marker: m.trimmingCharacters(in: .whitespaces), nested: at > 0),
                                text: content, start: at, textColumn: at + m.count)
                } else if copyright {
                    open = Open(kind: .line, text: content, start: at, textColumn: at)
                } else if at >= 12 {
                    open = Open(kind: .centered, text: content, start: at, textColumn: at)
                } else {
                    open = Open(kind: .prose, text: content, start: at, textColumn: at)
                }
            }
            if let o = open { blocks.append(o.block) }
            if let least = continued.min() { base = least }
            out.append(blocks)
        }
        return out
    }

    /// What the page shows, as plain text: a block a line, paragraphs a blank line apart.
    static func shown(_ paragraphs: [[LicenseBlock]]) -> String {
        paragraphs.map { $0.map(\.shown).joined(separator: "\n") }.joined(separator: "\n\n")
    }

    // MARK: - The parts of the rule

    /// A block being gathered.
    private struct Open {
        enum Kind { case prose, line, centered, item(marker: String, nested: Bool) }
        var kind: Kind
        var text: String
        let start: Int
        let textColumn: Int

        /// Whether a line may be joined to it: prose and list items, and nothing kept whole.
        var joins: Bool {
            switch kind {
            case .prose, .item: return true
            case .line, .centered: return false
            }
        }

        mutating func append(_ content: String) {
            let broken = text.count >= 2 && text.hasSuffix("-") && text.dropLast().last!.isLetter
            if broken, content.first?.isLowercase == true {
                text += content
            } else {
                text += " " + content
            }
        }

        var block: LicenseBlock {
            switch kind {
            case .prose: return .prose(text)
            case .line: return .line(text)
            case .centered: return .centered(text)
            case .item(let marker, let nested): return .item(text, marker: marker, nested: nested)
            }
        }
    }

    /// Columns of indentation, a tab four.
    static func indentation<S: StringProtocol>(_ line: S) -> Int {
        var n = 0
        for c in line {
            if c == " " { n += 1 } else if c == "\t" { n += 4 } else { break }
        }
        return n
    }

    private static func trimmed<S: StringProtocol>(_ line: S) -> String {
        line.trimmingCharacters(in: .whitespaces)
    }

    /// A heading's words: "# Title" to "## Title", or "== name ==".
    static func heading(_ line: String) -> String? {
        let hashes = line.prefix(while: { $0 == "#" }).count
        if (1...6).contains(hashes), line.dropFirst(hashes).first == " " {
            let title = trimmed(line.dropFirst(hashes))
            return title.isEmpty ? nil : title
        }
        if line.count > 6, line.hasPrefix("== "), line.hasSuffix(" ==") {
            return trimmed(line.dropFirst(3).dropLast(3))
        }
        return nil
    }

    /// The marker a list item starts with, with the space after it: "- ", "* ", "• ", "(a) ", "a) ",
    /// "1. ".
    static func itemMarker(_ content: String) -> String? {
        let chars = Array(content)
        func space(at i: Int) -> String? {
            guard i < chars.count, chars[i] == " " || chars[i] == "\t" else { return nil }
            var j = i
            while j < chars.count, chars[j] == " " || chars[j] == "\t" { j += 1 }
            return String(chars[0..<j])
        }
        guard let first = chars.first else { return nil }
        if "-*•".contains(first) { return space(at: 1) }
        var i = first == "(" ? 1 : 0
        let alnum = i
        while i < chars.count, i - alnum < 3, chars[i].isASCII, chars[i].isLetter || chars[i].isNumber { i += 1 }
        let count = i - alnum
        guard count > 0, i < chars.count else { return nil }
        if chars[i] == ")" { return space(at: i + 1) }
        if first != "(", chars[i] == ".", chars[alnum..<i].allSatisfy(\.isNumber) { return space(at: i + 1) }
        return nil
    }

    /// A line of copyright: "Copyright", "COPYRIGHT" and then a space, a colon, a bracket or ©;
    /// "(c) " or "(C) "; or "©".
    static func isCopyright(_ content: String) -> Bool {
        for word in ["Copyright", "COPYRIGHT"] where content.hasPrefix(word) {
            guard let next = content.dropFirst(word.count).first else { return true }
            return next == " " || next == ":" || next == "(" || next == "©" || next == "\t"
        }
        return content.hasPrefix("(c) ") || content.hasPrefix("(C) ") || content.hasPrefix("©")
    }

    /// A line of one character repeated, five or more of it: "=====", "-----".
    static func isRule(_ content: String) -> Bool {
        guard content.count >= 5, let c = content.first, "=-_*~#".contains(c) else { return false }
        return content.allSatisfy { $0 == c }
    }

    /// A line with three spaces in a row inside it: a column of a table.
    static func isTabular(_ content: String) -> Bool {
        content.contains("   ")
    }
}
