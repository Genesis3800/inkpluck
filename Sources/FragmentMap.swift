import CoreGraphics
import Foundation
import Vision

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

    let imageSize: CGSize
    fileprivate let characters: [Character]
    fileprivate let lines: [Line]
    var isEmpty: Bool { !lines.contains { !$0.bounds.isNull } }
    var firstTextBounds: CGRect? { lines.first { !$0.bounds.isNull }?.bounds }

    /// The fast recognizer's result before it is compared with the transcript.
    struct Reading: Sendable {
        fileprivate struct Line: Sendable {
            let observation: RecognizedTextObservation
            let text: String
            let boxes: [CGRect]
        }
        fileprivate let size: CGSize
        fileprivate let lines: [Line]
        /// Everything that was read, including the letters that can't be selected.
        var rawLines: [(text: String, boxes: [CGRect])] { lines.map { ($0.text, $0.boxes) } }
    }

    @concurrent
    static func recognize(in image: CGImage, referenceText: String? = nil) async throws -> FragmentMap {
        try await read(image).map(referenceText: referenceText)
    }

    @concurrent
    static func read(_ image: CGImage) async throws -> Reading {
        try Task.checkCancellation()
        let size = CGSize(width: image.width, height: image.height)
        let imageRect = CGRect(origin: .zero, size: size)
        var request = RecognizeTextRequest()
        // The fast recognizer locates individual characters. The accurate recognizer gives word boxes.
        request.recognitionLevel = .fast
        request.usesLanguageCorrection = false
        request.minimumTextHeightFraction = min(request.minimumTextHeightFraction, Float(8 / size.height))
        let observations = try await request.perform(on: image, orientation: .up)
        // Vision answers one character at a time, and each answer costs more on a longer line.
        let lines = try await withThrowingTaskGroup(of: (Int, Reading.Line?).self) { group in
            for (index, observation) in observations.enumerated() {
                group.addTask {
                    guard let candidate = observation.topCandidates(1).first, !candidate.string.isEmpty else { return (index, nil) }
                    let text = candidate.string
                    var boxes: [CGRect] = []
                    for start in text.indices {
                        if boxes.count.isMultiple(of: 32) { try Task.checkCancellation() }
                        boxes.append(candidate.boundingBox(for: start..<text.index(after: start))?.boundingBox
                            .toImageCoordinates(size, origin: .upperLeft).intersection(imageRect) ?? .null)
                    }
                    return (index, Reading.Line(observation: observation, text: text, boxes: boxes))
                }
            }
            var ordered = [Reading.Line?](repeating: nil, count: observations.count)
            for try await (index, line) in group { ordered[index] = line }
            return ordered.compactMap { $0 }
        }
        return Reading(size: size, lines: lines)
    }
}

extension FragmentMap.Reading {
    func map(referenceText: String?) -> FragmentMap {
        let reference = referenceText.map(TranscriptVocabulary.init)
        var characters: [Character] = []
        var lines: [FragmentMap.Line] = []
        for source in self.lines {
            let text = source.text
            let observation = source.observation
            let trusted = reference?.trustedIndices(in: text)
            if !lines.isEmpty { characters.append("\n") }
            let start = characters.count
            var boxes: [CGRect] = []
            var previousBox = CGRect.null
            for index in text.indices {
                let rect = trusted?.contains(index) == false ? CGRect.null : source.boxes[boxes.count]
                let box = rect.isEmpty ? CGRect.null : rect
                if !box.isNull && box == previousBox {
                    // If Vision gives adjacent characters one shared box, neither has an independent hit target.
                    boxes[boxes.count - 1] = .null
                    boxes.append(.null)
                } else {
                    boxes.append(box)
                }
                previousBox = box
                characters.append(text[index])
            }
            // Use the recognized baseline for rotated lines and the logical direction for RTL text.
            let left = observation.topLeft.toImageCoordinates(size, origin: .upperLeft)
            let right = observation.topRight.toImageCoordinates(size, origin: .upperLeft)
            let direction: CGVector
            switch observation.textDirection {
            case .rightToLeft: direction = CGVector(dx: left.x - right.x, dy: left.y - right.y)
            case .topToBottom:
                let bottom = observation.bottomLeft.toImageCoordinates(size, origin: .upperLeft)
                direction = CGVector(dx: bottom.x - left.x, dy: bottom.y - left.y)
            default:
                if observation.textDirection == nil,
                   let first = boxes.first(where: { !$0.isNull }), let last = boxes.last(where: { !$0.isNull }), first != last {
                    direction = CGVector(dx: last.midX - first.midX, dy: last.midY - first.midY)
                } else {
                    direction = CGVector(dx: right.x - left.x, dy: right.y - left.y)
                }
            }
            let bounds = boxes.reduce(CGRect.null) { $0.union($1) }
            lines.append(FragmentMap.Line(start: start, boxes: boxes, bounds: bounds, direction: direction))
        }
        return FragmentMap(imageSize: size, characters: characters, lines: lines)
    }
}

extension FragmentMap {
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

    /// Recover saved Live Text positions against the fast recognizer's independent text.
    /// When its transcript differs, match a unique enclosing line or whole token on both sides.
    func restoredSpans(for ranges: [NSRange], in transcript: String) -> [FragmentSpan]? {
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

/// Fast OCR can return Latin letters for a script that Live Text reads correctly.
/// Leave uncorroborated words to the transcript while keeping small OCR disagreements editable.
private struct TranscriptVocabulary {
    private let words: Set<String>
    private let variants: Set<String>
    private let separators: Set<Character>

    init(_ transcript: String) {
        let words = Set(transcript.split(whereSeparator: Self.isSeparator).map(Self.fold))
        self.words = words
        self.variants = Set(words.lazy.flatMap(Self.substitutions))
        self.separators = Set(transcript.filter(Self.isSeparator))
    }

    func trustedIndices(in text: String) -> Set<String.Index> {
        let tokens = text.split(whereSeparator: Self.isSeparator)
        var indices: Set<String.Index> = []
        for token in tokens {
            let key = Self.fold(token)
            if words.contains(key) || Self.substitutions(key).contains(where: variants.contains) {
                indices.formUnion(token.indices)
            }
        }
        guard !indices.isEmpty || tokens.isEmpty else { return indices }
        for index in text.indices where separators.contains(text[index]) {
            indices.insert(index)
        }
        return indices
    }

    private static func isSeparator(_ character: Character) -> Bool {
        !character.isLetter && !character.isNumber
    }

    private static func fold(_ token: Substring) -> String {
        token.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
                      locale: Locale(identifier: "en_US_POSIX"))
    }

    // One differing character in a longer word is plausible; an arbitrary one-letter word is not.
    private static func substitutions(_ word: String) -> [String] {
        guard (4...24).contains(word.count) else { return [] }
        return word.indices.map { index in
            var variant = word
            variant.replaceSubrange(index..<word.index(after: index), with: "*")
            return variant
        }
    }
}
