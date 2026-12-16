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
        let ranges = TranscriptIndex.ranges(of: query, in: transcript)
        // A match with letters that have no place in the picture leaves out only itself.
        let spans = restoredSpans(for: ranges, in: transcript) ?? ranges.flatMap { restoredSpans(for: [$0], in: transcript) ?? [] }
        return spans.flatMap(\.boxes)
    }
}
