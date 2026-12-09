import Foundation

@MainActor
enum ParagraphChecks {
    static func run() async throws {
        func line(_ string: String, _ row: Int, _ wrap: Bool?) -> DocumentLine {
            DocumentLine(text: string, bounds: CGRect(x: 10, y: row * 20, width: 150, height: 15),
                         shouldWrapToNextLine: wrap)
        }
        let lines = [line("The tide turns", 0, true), line("before noon.", 1, false),
                     line("The beach path", 3, true), line("stays dry.", 4, false)]
        let paragraphs = [Array(lines.prefix(2)), Array(lines.suffix(2))]
        let format = ParagraphFormatting(paragraphs: paragraphs)
        let source = lines.map(\.text).joined(separator: "\n")
        try check(format.formatted(source: source, preview: source, boxes: lines.map(\.bounds)) ==
                  "The tide turns before noon.\n\nThe beach path stays dry.",
                  "Join merges recognized wraps and preserves a genuine paragraph break")
        let partial = "tide turns\nbefore"
        try check(format.formatted(source: partial, preview: partial, boxes: lines.prefix(2).map(\.bounds)) ==
                  "tide turns before", "Partial first and last selected lines can form a paragraph")
        let edited = "An evening tide turns\nbefore noon."
        try check(format.formatted(source: "The tide turns\nbefore noon.", preview: edited) ==
                  "An evening tide turns before noon.", "Earlier preview corrections survive Join")
        let userBreak = "The tide\nturns\nbefore noon."
        try check(format.formatted(source: "The tide turns\nbefore noon.", preview: userBreak) == nil,
                  "Join protects line breaks inserted by the user")
        let ambiguous = ParagraphFormatting(paragraphs: [paragraphs[0], paragraphs[0]])
        try check(ambiguous.formatted(source: partial, preview: partial) == nil,
                  "A repeated line with no positional evidence is left alone")
        for (first, second) in [("明日の天気は", "晴れです。"), ("明天", "晴。")] {
            let asian = ParagraphFormatting(paragraphs: [[line(first, 0, true), line(second, 1, false)]])
            let original = first + "\n" + second
            try check(asian.formatted(source: original, preview: original) == first + second,
                      "Joining a Chinese or Japanese wrap preserves unspaced text")
        }
        for wrap in [false, nil] as [Bool?] {
            let uncertain = ParagraphFormatting(paragraphs: [[line("Blue", 0, wrap), line("sky", 1, nil)]])
            try check(uncertain.formatted(source: "Blue\nsky", preview: "Blue\nsky") == nil,
                      "A line without a positive Vision continuation signal keeps its break")
        }
        try check(format.formatted(source: "The tide turns", preview: "The tide turns") == nil,
                  "The paragraph action stays hidden for a single line")
    }
}
