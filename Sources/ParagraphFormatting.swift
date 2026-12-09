import Foundation

/// Only change boundaries we can trace to two consecutive document lines.
/// Fragment boundaries are handled separately, so successive selections never gain a separator.
struct ParagraphFormatting: Sendable {
    private typealias Position = (paragraph: Int, line: Int)
    private let paragraphs: [[DocumentLine]]
    private let positionsByText: [String: [Position]]

    init(paragraphs: [[DocumentLine]]) {
        self.paragraphs = paragraphs
        var positions: [String: [Position]] = [:]
        for (p, paragraph) in paragraphs.enumerated() {
            for (i, line) in paragraph.enumerated() {
                positions[line.text.trimmingCharacters(in: .whitespaces), default: []].append((p, i))
            }
        }
        positionsByText = positions
    }

    func formatted(source: String, preview: String, boxes: [CGRect] = []) -> String? {
        guard source.contains("\n"), preview.contains("\n") else { return nil }
        let original = source.components(separatedBy: "\n")
        let edited = preview.components(separatedBy: "\n")
        // Adding or removing a line manually makes the original boundaries ambiguous.
        guard original.count == edited.count else { return nil }
        let usesBoxes = boxes.count == original.count
        let positions = original.enumerated().map { index, text in
            position(of: text, box: usesBoxes ? boxes[index] : nil, first: index == 0, last: index == original.count - 1)
        }
        var joined = false
        var result = edited[0]
        for index in 1..<edited.count {
            let left = index - 1
            var separator = "\n"
            if let a = positions[left], let b = positions[index],
               sameBoundary(original[left], original[index], edited[left], edited[index]) {
                if a.paragraph == b.paragraph && a.line + 1 == b.line && paragraphs[a.paragraph][a.line].shouldWrapToNextLine == true {
                    joined = true
                    separator = joinSeparator(after: edited[left], before: edited[index])
                } else if a.paragraph + 1 == b.paragraph && a.line == paragraphs[a.paragraph].count - 1 && b.line == 0 {
                    separator = "\n\n"
                }
            }
            result += separator + edited[index]
        }
        return joined ? result : nil
    }

    private func position(of source: String, box: CGRect?, first: Bool, last: Bool) -> Position? {
        let text = source.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return nil }
        var found: Position?
        func consider(_ positions: [Position]) -> Bool {
            for candidate in positions {
                if let box, !paragraphs[candidate.paragraph][candidate.line].bounds.intersects(box) { continue }
                guard found == nil else { return false }
                found = candidate
            }
            return true
        }
        if let exact = positionsByText[text], !consider(exact) { return nil }
        // Only the two ends of a drag can cut through a printed line.
        if first || last {
            for (recognized, positions) in positionsByText where recognized != text &&
                ((first && recognized.hasSuffix(text)) || (last && recognized.hasPrefix(text))) {
                if !consider(positions) { return nil }
            }
        }
        return found
    }

    private func sameBoundary(_ left: String, _ right: String, _ editedLeft: String, _ editedRight: String) -> Bool {
        if left == editedLeft && right == editedRight { return true }
        guard let end = left.split(whereSeparator: \.isWhitespace).last,
              let start = right.split(whereSeparator: \.isWhitespace).first else { return false }
        return editedLeft.hasSuffix(end) && editedRight.hasPrefix(start)
    }

    private func joinSeparator(after left: String, before right: String) -> String {
        guard let end = left.last, let start = right.first,
              !end.isWhitespace, !start.isWhitespace, !end.isHyphen,
              !end.usesUnspacedScript, !start.usesUnspacedScript else { return "" }
        return " "
    }
}

private extension Character {
    var isHyphen: Bool { self == "-" || self == "‐" || self == "‑" }

    var usesUnspacedScript: Bool {
        guard !isASCII else { return false }
        // Script_Extensions includes punctuation shared by Chinese and Japanese.
        return String(self).range(of: #"[\p{scx=Han}\p{scx=Hiragana}\p{scx=Katakana}]"#,
                                  options: .regularExpression) != nil
    }
}
