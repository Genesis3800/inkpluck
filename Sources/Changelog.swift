import Foundation

/// One block of CHANGELOG.md, the single source of the Changelogs window and of the update window's release notes.
enum ChangelogBlock: Equatable {
    /// The first `#` heading, shown beside the app icon, and the plain line written right under it, if any.
    case header(title: String, subtitle: String)
    /// A `##` heading: the version, and the note written after it, such as "Build 31 · 18 December 2026".
    case version(String, note: String)
    /// A `###` or deeper heading.
    case heading(String)
    case bullet(String)
    /// A line of text. Each line keeps its own line, as written.
    case line(String)
    /// `---`, the line between versions.
    case divider
    /// One or more blank lines.
    case gap
}

enum Changelog {
    /// The copy of CHANGELOG.md built into the app, so Changelogs works offline and matches this build.
    static func bundled(in bundle: Bundle = .main) -> String? {
        guard let url = bundle.url(forResource: "CHANGELOG", withExtension: "md") else { return nil }
        return try? String(contentsOf: url, encoding: .utf8)
    }

    static func blocks(from markdown: String) -> [ChangelogBlock] {
        var blocks: [ChangelogBlock] = []
        for raw in withoutComments(markdown).components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            let block: ChangelogBlock
            if line.isEmpty {
                block = .gap
            } else if isDivider(line) {
                block = .divider
            } else if let text = heading(line, level: 1) {
                // Only the first `#` heading heads the window. A later one shows like a `###` heading.
                let headed = blocks.contains { if case .header = $0 { true } else { false } }
                block = headed ? .heading(text) : .header(title: text, subtitle: "")
            } else if let text = heading(line, level: 2) {
                block = version(text)
            } else if line.hasPrefix("###"), let text = deeperHeading(line) {
                block = .heading(text)
            } else if let marker = line.first, "-*+".contains(marker), line.dropFirst().first == " " {
                block = .bullet(line.dropFirst(2).trimmingCharacters(in: .whitespaces))
            } else {
                block = .line(line)
            }
            // A plain line right under the `#` heading is its subtitle.
            if case .line(let text) = block, case .header(let title, subtitle: "")? = blocks.last {
                blocks[blocks.count - 1] = .header(title: title, subtitle: text)
                continue
            }
            // Blank lines only separate blocks: no gap at the start, after a divider or twice in a row.
            if block == .gap, blocks.last == nil || blocks.last == .gap || blocks.last == .divider { continue }
            if block == .divider, blocks.last == .gap { blocks.removeLast() }
            blocks.append(block)
        }
        while blocks.last == .gap { blocks.removeLast() }
        return blocks
    }

    /// Removes `<!-- … -->` comments, which hold notes for whoever writes the file.
    private static func withoutComments(_ text: String) -> String {
        var result = ""
        var rest = Substring(text)
        while let start = rest.range(of: "<!--") {
            result += rest[..<start.lowerBound]
            guard let end = rest[start.upperBound...].range(of: "-->") else { return result }
            rest = rest[end.upperBound...]
        }
        return result + rest
    }

    private static func isDivider(_ line: String) -> Bool {
        let marks = line.filter { $0 != " " }
        guard marks.count >= 3, let first = marks.first, "-*_".contains(first) else { return false }
        return marks.allSatisfy { $0 == first }
    }

    private static func heading(_ line: String, level: Int) -> String? {
        let marks = String(repeating: "#", count: level)
        guard line.hasPrefix(marks + " ") else { return nil }
        let text = line.dropFirst(level + 1).trimmingCharacters(in: .whitespaces)
        return text.isEmpty ? nil : text
    }

    private static func deeperHeading(_ line: String) -> String? {
        let text = line.drop { $0 == "#" }
        guard text.first == " " else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// "1.0.1 · Build 31 · 18 December 2026" becomes the version "1.0.1" and the note after it.
    private static func version(_ text: String) -> ChangelogBlock {
        guard let space = text.firstIndex(where: \.isWhitespace) else { return .version(text, note: "") }
        let note = text[space...].trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: "·•—–-|,:")))
        return .version(String(text[..<space]), note: note)
    }
}
