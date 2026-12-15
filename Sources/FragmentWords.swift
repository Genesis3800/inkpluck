import CoreGraphics
import Foundation

extension FragmentMap {
    /// The words in reading order, as spaces and line breaks divide them. The arrow keys and VoiceOver go from one to the next.
    var words: [FragmentSpan] {
        var words: [FragmentSpan] = []
        var start = 0, index = 0
        // An empty range is whitespace wherever it lies inside the text, so this runs up to the last character.
        while whitespace(in: index + 1..<index + 1) != nil {
            if whitespace(in: index..<index + 1) != nil {
                if let word = span(in: start..<index) { words.append(word) }
                start = index + 1
            }
            index += 1
        }
        if let word = span(in: start..<index) { words.append(word) }
        return words
    }

    /// Where a search's words are in the picture. They are found as the search index finds them: in any case, and across
    /// spaces and line breaks.
    @concurrent
    func places(of query: String, in transcript: String) async -> [CGRect] {
        let wanted = Array(TranscriptIndex.normalize(query))
        guard !wanted.isEmpty else { return [] }
        // The normalized text, each character with its place in the transcript.
        var text: [Character] = []
        var places: [String.Index] = []
        for index in transcript.indices {
            if transcript[index].isWhitespace {
                if text.last != " " { text.append(" "); places.append(index) }
            } else {
                for character in TranscriptIndex.normalize(String(transcript[index])) { text.append(character); places.append(index) }
            }
        }
        var ranges: [NSRange] = []
        var start = 0
        while start + wanted.count <= text.count, !Task.isCancelled {
            if text[start..<start + wanted.count].elementsEqual(wanted) {
                let end = transcript.index(after: places[start + wanted.count - 1])
                ranges.append(NSRange(places[start]..<end, in: transcript))
                start += wanted.count
            } else {
                start += 1
            }
        }
        // A match with letters that have no place in the picture leaves out only itself.
        let spans = restoredSpans(for: ranges, in: transcript) ?? ranges.flatMap { restoredSpans(for: [$0], in: transcript) ?? [] }
        return spans.flatMap(\.boxes)
    }
}
