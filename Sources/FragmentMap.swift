import CoreGraphics
import Foundation

struct FragmentSpan: Codable, Equatable, Sendable {
    let range: Range<Int>
    let text: String
    /// One rectangle per selected line, in oriented bitmap pixels measured from the top left.
    let boxes: [CGRect]
    let firstLine: Int
}

struct FragmentMap: Sendable {
    fileprivate struct Line: Sendable {
        let start: Int
        let boxes: [CGRect]
        let bounds: CGRect
        let direction: CGVector
        var end: Int { start + boxes.count }
    }

    /// Where a printed line sits in the reader's own text, so a selection in the transcript can be found on the image.
    fileprivate struct Trace: Sendable {
        let start: Int
        let transcriptStart: Int
        /// The characters that Copy All kept: all of the line, or all but a dropped hyphen.
        let count: Int
    }

    let imageSize: CGSize
    fileprivate let characters: [Character]
    fileprivate let lines: [Line]
    fileprivate var traces: [Trace] = []
    /// The text that `traces` refer to.
    fileprivate var tracedText: String?
    var isEmpty: Bool { firstTextBounds == nil }
    var firstTextBounds: CGRect? { lines.first { !$0.bounds.isNull }?.bounds }
}

extension FragmentMap {
    /// The letters of a document reading. A line that can't be dragged across keeps its text but no letter positions.
    init(_ reading: TextReading) {
        var characters: [Character] = []
        var lines: [Line] = []
        var traces: [Trace] = []
        for source in reading.lines {
            if !lines.isEmpty { characters.append("\n") }
            let start = characters.count
            var boxes: [CGRect] = []
            var previous = CGRect.null
            for (index, character) in source.text.enumerated() {
                let placed = source.selectable && index < source.boxes.count ? source.boxes[index] : .null
                let box = placed.isEmpty ? CGRect.null : placed
                if !box.isNull && box == previous {
                    // Two characters with one shared box have no independent hit target.
                    boxes[boxes.count - 1] = .null
                    boxes.append(.null)
                } else {
                    boxes.append(box)
                }
                previous = box
                characters.append(character)
            }
            if let transcriptStart = source.start {
                traces.append(Trace(start: start, transcriptStart: transcriptStart,
                                    count: boxes.count - (source.dropsHyphen ? 1 : 0)))
            }
            lines.append(Line(start: start, boxes: boxes, bounds: boxes.reduce(CGRect.null) { $0.union($1) }, direction: source.direction))
        }
        self.init(imageSize: reading.size, characters: characters, lines: lines, traces: traces, tracedText: reading.text)
    }

    /// A caret is the insertion boundary on the side of the glyph nearest the pointer.
    func caret(at point: CGPoint, nearest: Bool) -> Int? {
        guard let (line, offset) = hit(at: point, nearest: nearest) else { return nil }
        let box = line.boxes[offset]
        let alongBaseline = (point.x - box.midX) * line.direction.dx + (point.y - box.midY) * line.direction.dy
        return line.start + offset + (alongBaseline > 0 ? 1 : 0)
    }

    func span(in range: Range<Int>) -> FragmentSpan? {
        guard !range.isEmpty, range.lowerBound >= 0, range.upperBound <= characters.count else { return nil }
        var boxes: [CGRect] = []
        var firstLine: Int?
        for (index, line) in lines.enumerated() {
            if line.start >= range.upperBound { break }
            let overlap = range.clamped(to: line.start..<line.end)
            guard !overlap.isEmpty else { continue }
            var bounds = CGRect.null
            for offset in overlap {
                let box = line.boxes[offset - line.start]
                // Missing whitespace geometry is common. A missing letter has no trustworthy source crop.
                if box.isNull && !characters[offset].isWhitespace { return nil }
                bounds = bounds.union(box)
            }
            if !bounds.isNull {
                if firstLine == nil { firstLine = index + 1 }
                boxes.append(bounds)
            }
        }
        guard let firstLine else { return nil }
        return FragmentSpan(range: range, text: String(characters[range]), boxes: boxes, firstLine: firstLine)
    }

    func whitespace(in range: Range<Int>) -> String? {
        guard range.lowerBound >= 0, range.upperBound <= characters.count,
              characters[range].allSatisfy(\.isWhitespace) else { return nil }
        return String(characters[range])
    }

    /// The characters a saved drag takes up in this reading, as runs of neighbouring characters.
    func ranges(of span: FragmentSpan) -> [Range<Int>] {
        // A drag made from this reading keeps its exact range, spaces at its ends included.
        if self.span(in: span.range) == span { return [span.range] }
        // One from an earlier reading is found by position. Spaces and line breaks have no place on the image: they join the
        // letters around them, and the drag takes as many at each end as it had.
        var covered: [Int] = []
        for line in lines where !line.bounds.isNull && span.boxes.contains(where: { $0.intersects(line.bounds) }) {
            for (offset, box) in line.boxes.enumerated() where !box.isNull {
                let center = CGPoint(x: box.midX, y: box.midY)
                if span.boxes.contains(where: { $0.contains(center) }) { covered.append(line.start + offset) }
            }
        }
        var runs: [Range<Int>] = []
        for index in covered.sorted() {
            if let last = runs.last, (last.upperBound..<index).allSatisfy({ !hasPlace($0) }) {
                runs[runs.count - 1] = last.lowerBound..<index + 1
            } else {
                runs.append(index..<index + 1)
            }
        }
        guard let first = runs.first, let last = runs.last else { return [] }
        var lower = first.lowerBound, upper = last.upperBound
        var leading = span.text.prefix(while: \.isWhitespace).count
        while leading > 0, lower > 0, characters[lower - 1].isWhitespace { lower -= 1; leading -= 1 }
        var trailing = span.text.reversed().prefix(while: \.isWhitespace).count
        while trailing > 0, upper < characters.count, characters[upper].isWhitespace { upper += 1; trailing -= 1 }
        runs[0] = lower..<runs[0].upperBound
        runs[runs.count - 1] = runs[runs.count - 1].lowerBound..<upper
        return runs
    }

    /// Whether a character has a place on the image. Line breaks between lines have none.
    private func hasPlace(_ index: Int) -> Bool {
        var low = 0, high = lines.count
        while low < high {
            let middle = (low + high) / 2
            if lines[middle].end <= index { low = middle + 1 } else { high = middle }
        }
        guard low < lines.count, lines[low].start <= index else { return false }
        return !lines[low].boxes[index - lines[low].start].isNull
    }

    /// The stretch of each line that a range covers, across any letters in it that have no position.
    func extent(of range: Range<Int>) -> [CGRect] {
        lines.compactMap { line in
            let bounds = range.clamped(to: line.start..<line.end).reduce(CGRect.null) { $0.union(line.boxes[$1 - line.start]) }
            return bounds.isNull ? nil : bounds
        }
    }

    /// Whether a range holds letters whose position, and so whose reading, can't be trusted.
    func hasUnlocatedText(in range: Range<Int>) -> Bool {
        lines.contains { line in
            range.clamped(to: line.start..<line.end).contains { line.boxes[$0 - line.start].isNull && !characters[$0].isWhitespace }
        }
    }

    func word(at point: CGPoint) -> FragmentSpan? {
        guard let (line, offset) = hit(at: point, nearest: false) else { return nil }
        let absoluteOffset = line.start + offset
        guard !characters[absoluteOffset].isWhitespace else { return nil }
        let text = String(characters[line.start..<line.end])
        let index = text.index(text.startIndex, offsetBy: offset)
        // Punctuation can also be selected, even when it doesn't belong to a word.
        var range = absoluteOffset..<(absoluteOffset + 1)
        text.enumerateSubstrings(in: text.startIndex..<text.endIndex, options: [.byWords, .substringNotRequired]) {
            _, word, _, stop in
            if word.contains(index) {
                let start = line.start + text.distance(from: text.startIndex, to: word.lowerBound)
                range = start..<(start + text.distance(from: word.lowerBound, to: word.upperBound))
                stop = true
            }
        }
        return span(in: range)
    }

    /// Finds transcript ranges on the image. The document reader's own text maps through its traced lines. Text that differs
    /// from the map's, such as Live Text's while it stands in, needs a unique enclosing line or whole token on both sides.
    func restoredSpans(for ranges: [NSRange], in transcript: String) -> [FragmentSpan]? {
        if !traces.isEmpty, tracedText == transcript { return tracedSpans(for: ranges, in: transcript) }
        let mapped = String(characters)
        let sameText = mapped == transcript
        var spans: [FragmentSpan] = []
        for range in ranges {
            guard let source = Range(range, in: transcript) else { return nil }
            let lower: Int
            if sameText {
                lower = transcript.distance(from: transcript.startIndex, to: source.lowerBound)
            } else {
                guard let match = Self.locate(source, from: transcript, in: mapped) else { return nil }
                lower = mapped.distance(from: mapped.startIndex, to: match)
            }
            let upper = lower + transcript.distance(from: source.lowerBound, to: source.upperBound)
            guard let span = span(in: lower..<upper), span.text == transcript[source] else { return nil }
            spans.append(span)
        }
        return spans
    }

    /// Every letter of the reader's own text belongs to a printed line, so a range there maps straight onto the image.
    private func tracedSpans(for ranges: [NSRange], in transcript: String) -> [FragmentSpan]? {
        func mapped(_ offset: Int) -> Int? {
            traces.first { (offset - $0.transcriptStart) >= 0 && offset - $0.transcriptStart < $0.count }
                .map { $0.start + offset - $0.transcriptStart }
        }
        let text = Array(transcript)
        var spans: [FragmentSpan] = []
        for range in ranges {
            guard let source = Range(range, in: transcript) else { return nil }
            let lower = transcript.distance(from: transcript.startIndex, to: source.lowerBound)
            let upper = transcript.distance(from: transcript.startIndex, to: source.upperBound)
            let letters = (lower..<upper).filter { !text[$0].isWhitespace }
            guard let first = letters.first, let last = letters.last,
                  letters.allSatisfy({ mapped($0) != nil }), let start = mapped(first), let end = mapped(last),
                  start <= end, let span = span(in: start..<(end + 1)) else { return nil }
            spans.append(span)
        }
        return spans
    }

    private static func locate(_ selection: Range<String.Index>, from source: String,
                               in mapped: String) -> String.Index? {
        func matchContext(stoppingAt separator: (Character) -> Bool) -> String.Index? {
            var start = selection.lowerBound
            var end = selection.upperBound
            while start > source.startIndex {
                let previous = source.index(before: start)
                if separator(source[previous]) { break }
                start = previous
            }
            while end < source.endIndex, !separator(source[end]) { source.formIndex(after: &end) }
            let context = String(source[start..<end])
            guard let match = mapped.range(of: context, options: .literal),
                  mapped.range(of: context, options: [.backwards, .literal]) == match,
                  source.range(of: context, options: .literal) == start..<end,
                  source.range(of: context, options: [.backwards, .literal]) == start..<end,
                  match.lowerBound == mapped.startIndex || separator(mapped[mapped.index(before: match.lowerBound)]),
                  match.upperBound == mapped.endIndex || separator(mapped[match.upperBound]) else { return nil }
            let offset = source.distance(from: start, to: selection.lowerBound)
            return mapped.index(match.lowerBound, offsetBy: offset)
        }
        return matchContext(stoppingAt: \.isNewline) ?? matchContext(stoppingAt: \.isWhitespace)
    }

    private func hit(at point: CGPoint, nearest: Bool) -> (Line, Int)? {
        guard point.x.isFinite, point.y.isFinite else { return nil }
        if !nearest && !CGRect(origin: .zero, size: imageSize).contains(point) { return nil }
        var best: (Line, Int)?
        var bestDistance = CGFloat.infinity
        var bestCenter = CGFloat.infinity
        for line in lines where !line.bounds.isNull {
            // Permit a drag to finish just past the line while keeping a new selection close to ink.
            let height = min(line.bounds.width, line.bounds.height)
            let tolerance = nearest ? max(3, height * 1.5) : max(2, height * 0.22)
            guard line.bounds.insetBy(dx: -tolerance, dy: -tolerance).contains(point) else { continue }
            for (offset, box) in line.boxes.enumerated() where !box.isNull {
                let dx = max(0, box.minX - point.x, point.x - box.maxX)
                let dy = max(0, box.minY - point.y, point.y - box.maxY)
                let distance = dx * dx + dy * dy
                guard distance <= tolerance * tolerance, distance <= bestDistance else { continue }
                let x = point.x - box.midX
                let y = point.y - box.midY
                let center = x * x + y * y
                if distance < bestDistance || center < bestCenter {
                    best = (line, offset)
                    bestDistance = distance
                    bestCenter = center
                }
            }
        }
        return best
    }
}
