import CoreGraphics
import Foundation

/// The lines that a recognizer read, with one box per character.
typealias LinkReading = [(text: String, boxes: [CGRect])]

/// Finds the place of each link in another recognizer's text. The fast one reads "/" as "l", adds spaces inside links and
/// merges or drops letters, so a link rarely has the same text as in Live Text's transcript.
///
/// A button beside the wrong address is worse than a late or missing one, so a link gets a place only if its text and what
/// surrounds it fit well there, and no other address in the image could belong there instead.
struct LinkPlacement: Sendable {
    let urls: [URL]
    private let patterns: [LinkPattern]
    /// The number of each link's address. Addresses that look alike, such as /v1 and /vl, share one until something tells
    /// them apart.
    private let address: [Int]
    /// For each address, the different ways in which it appears in the transcript.
    private let forms: [[LinkPattern]]
    /// For each address, the longer ones that contain it.
    private let longer: [Set<Int>]
    private let containers: Set<Int>

    init(_ links: [(url: URL, range: Range<String.Index>)], in transcript: String) {
        urls = links.map(\.url)
        patterns = links.map { LinkPattern($0.range, in: transcript) }
        var numbers: [[UInt32]: Int] = [:]
        address = urls.map { url in
            let shapes = url.absoluteString.map { LinkGlyph($0).shape }
            let number = numbers[shapes] ?? numbers.count
            numbers[shapes] = number
            return number
        }
        var forms = [[LinkPattern]](repeating: [], count: numbers.count)
        for (number, pattern) in zip(address, patterns) where !forms[number].contains(where: pattern.isSame) { forms[number].append(pattern) }
        self.forms = forms
        longer = forms.indices.map { short in
            Set(forms.indices.filter { long in
                short != long && forms[long].contains { outer in forms[short].contains(where: outer.contains) }
            })
        }
        containers = longer.reduce(into: []) { $0.formUnion($1) }
    }

    // MARK: Places

    private struct Place {
        let line: Int
        let range: Range<Int>
        let cost: Int
    }

    /// The letter boxes of each link, or nil where there is any doubt.
    func places(in reading: LinkReading, isAccurate: Bool) -> [[CGRect]?] {
        // One misread letter may be all that separates two addresses. At the end of an address, the fast recognizer's misread
        // letter counts as one dropped and one left over. It misreads so many that slightly worse rivals matter as well.
        let doubt = isAccurate ? LinkPattern.misread : 2 * LinkPattern.gap
        let lines = reading.map { claims(in: $0.text.map(LinkGlyph.init), allowing: isAccurate ? 0 : doubt) }
        // An address needs a clear lead over every other one that fits the same place.
        var won: [Int: [Place]] = [:]
        for (index, line) in lines.enumerated() {
            for claim in line.claims where claim.fits && line.leads(claim, by: 2) {
                won[claim.address, default: []].append(Place(line: index, range: claim.range, cost: claim.cost))
            }
        }
        let count = Dictionary(address.map { ($0, 1) }, uniquingKeysWith: +)
        let missing = Set(count.keys.filter { won[$0, default: []].count < count[$0, default: 0] })
        var result = [[CGRect]?](repeating: nil, count: urls.count)
        for (address, links) in Dictionary(grouping: urls.indices, by: { address[$0] }) {
            // It needs a larger lead over an address that has too few places.
            let found = won[address, default: []].filter { place in
                let line = lines[place.line]
                return line.claims.contains { $0.address == address && $0.range == place.range && line.leads($0, by: doubt + 1, over: missing) }
            }
            // Without its ending, a longer address can look exactly like this one.
            let mayBeLonger = !longer[address].isDisjoint(with: missing)
            let hasExtra = found.count > links.count
            if isAccurate ? hasExtra && mayBeLonger : hasExtra || mayBeLonger { continue }
            let places = Array(found.sorted { ($0.cost, $0.line, $0.range.lowerBound) < ($1.cost, $1.line, $1.range.lowerBound) }.prefix(links.count))
            let pairs = if Set(links.map { urls[$0] }).count == 1 { Array(zip(links, places)) }
                else if isAccurate { tellApart(links, places, in: reading) } else { [(Int, Place)]() }
            for (link, place) in pairs { result[link] = Array(reading[place.line].boxes[place.range]) }
        }
        return result
    }

    /// Match look-alike addresses by their exact text. If the readers disagree about any of it, go by their order from the
    /// top instead, provided that each has a place.
    private func tellApart(_ links: [Int], _ places: [Place], in reading: LinkReading) -> [(Int, Place)] {
        var exact: [(Int, Place)] = []
        for same in Dictionary(grouping: links, by: { urls[$0] }).values {
            let texts = Set(same.map { patterns[$0].text })
            let found = places.filter { texts.contains(String(Array(reading[$0.line].text)[$0.range])) }
            if found.count == same.count { exact += zip(same, found) }
        }
        guard exact.count < links.count, places.count == links.count else { return exact }
        let fromTop = places.sorted { one, other in
            let (a, b) = (reading[one.line].boxes[one.range].bounds, reading[other.line].boxes[other.range].bounds)
            let isSameLine = abs(a.midY - b.midY) < min(a.height, b.height) / 2
            return isSameLine ? a.minX < b.minX : a.midY < b.midY
        }
        return Array(zip(links, fromTop))
    }

    /// The document reader almost always reads what Live Text read, so it has the last word. Where both agree, the fast
    /// recognizer's letter boxes stay, because they are more exact.
    func places(_ first: [[CGRect]?], correctedBy lines: LinkReading) -> [[CGRect]?] {
        let second = places(in: lines, isAccurate: true)
        return first.indices.map { link in
            guard let earlier = first[link] else { return second[link] }
            let here = earlier.bounds
            if let later = second[link] {
                let there = later.bounds
                let agree = abs(here.midY - there.midY) <= there.height / 2
                    && max(abs(here.minX - there.minX), abs(here.maxX - there.maxX)) < there.height * 1.5
                return agree ? earlier : later
            }
            // It may have read something else there.
            for line in lines {
                let letters = line.boxes.indices.filter { here.contains(CGPoint(x: line.boxes[$0].midX, y: line.boxes[$0].midY)) }
                guard let start = letters.first, let end = letters.last else { continue }
                let text = line.text.map(LinkGlyph.init)
                let matches = patterns[link].matches(in: text)
                return matches.contains { $0.range.overlaps(start..<(end + 1)) && patterns[link].fits($0, in: text) } ? earlier : nil
            }
            return earlier
        }
    }

    // MARK: Claims

    /// One address at one place in a line.
    private struct Claim {
        let address: Int
        let cost: Int
        let range: Range<Int>
        /// Good enough for a button. Other claims only cast doubt on this place.
        let fits: Bool
        /// The transcript has the same characters right before and after it, so they don't count against it.
        let joinsLeft: Bool
        let joinsRight: Bool
    }

    private struct Line {
        var claims: [Claim] = []
        /// How many characters other than spaces come before each position.
        let ink: [Int]

        /// "example.com" fits inside "support. example.com", but it leaves the first word unexplained.
        private func cost(of claim: Claim, beside other: Claim) -> Int {
            let left = claim.joinsLeft ? 0 : max(0, ink[claim.range.lowerBound] - ink[other.range.lowerBound])
            let right = claim.joinsRight ? 0 : max(0, ink[other.range.upperBound] - ink[claim.range.upperBound])
            return claim.cost + (left + right) * LinkPattern.gap
        }

        func lead(of claim: Claim, over other: Claim) -> Int { cost(of: other, beside: claim) - cost(of: claim, beside: other) }

        /// Whether a claim is this much better than all others for the same place. The closest come first.
        func leads(_ claim: Claim, by margin: Int, over addresses: Set<Int>? = nil) -> Bool {
            claims.allSatisfy {
                $0.address == claim.address || !$0.range.overlaps(claim.range) || addresses?.contains($0.address) == false
                    || lead(of: claim, over: $0) >= margin
            }
        }
    }

    private func claims(in text: [LinkGlyph], allowing more: Int) -> Line {
        var line = Line(ink: text.reduce(into: [0]) { $0.append($0[$0.count - 1] + ($1.isSpace ? 0 : 1)) })
        for (address, forms) in forms.enumerated() {
            // An address claims each place once, in its best form. Between equals, https:// belongs to it.
            var claims: [Claim] = []
            for form in forms {
                for match in form.matches(in: text, allowing: more) {
                    // "example.com | x.com" is two addresses, not a badly read example.com/x.com.
                    let fits = form.fits(match, in: text) && (match.cost <= 1 || !containers.contains(address))
                    let claim = Claim(address: address, cost: match.cost, range: match.range, fits: fits,
                                      joinsLeft: fits && match.range.lowerBound > 0 && !text[match.range.lowerBound - 1].isSpace,
                                      joinsRight: fits && match.range.upperBound < text.count && !text[match.range.upperBound].isSpace)
                    guard let same = claims.firstIndex(where: { $0.range.overlaps(claim.range) }) else {
                        claims.append(claim)
                        continue
                    }
                    let lead = line.lead(of: claim, over: claims[same])
                    let isBetter = fits == claims[same].fits ? claim.range.count > claims[same].range.count : fits
                    if lead > 0 || (lead == 0 && isBetter) { claims[same] = claim }
                }
            }
            line.claims += claims
        }
        line.claims.sort { ($0.cost, $0.range.lowerBound) < ($1.cost, $1.range.lowerBound) }
        return line
    }
}

private extension Collection where Element == CGRect {
    var bounds: CGRect { reduce(.null) { $1.isEmpty ? $0 : $0.union($1) } }
}

private struct LinkGlyph: Equatable, Sendable {
    let shape: UInt32
    let isSpace: Bool
    /// Between two other characters, these join the parts of an address. Otherwise they end a sentence.
    let joins: Bool

    init(_ character: Character) {
        let scalar = character.unicodeScalars.first?.value ?? 0
        shape = scalar < 128 ? Self.shapes[Int(scalar)] : scalar
        isSpace = character.isWhitespace
        joins = character == "." || character == ":"
    }

    /// Characters that the fast recognizer confuses share one shape.
    private static let shapes: [UInt32] = {
        var shapes = (0..<128).map { UInt32($0) }
        for scalar in UnicodeScalar("A").value...UnicodeScalar("Z").value { shapes[Int(scalar)] = scalar + 32 }
        for group in ["lI1|/i!jJtf[](){}\\", "o0OQD", ".,:;'`\"", "-_=~", "sS5$", "bB8", "zZ2", "gq9", "cCG6", "vVuUyY"] {
            let scalars = group.unicodeScalars.map(\.value)
            for scalar in scalars { shapes[Int(scalar)] = scalars[0] }
        }
        return shapes
    }()
}

/// A link as Live Text read it, with the characters around it.
private struct LinkPattern: Sendable {
    typealias Match = (cost: Int, range: Range<Int>)
    static let gap = 2
    static let misread = 3

    let text: String
    private let glyphs: [LinkGlyph]
    /// Without http:// or https://.
    private let name: ArraySlice<LinkGlyph>
    private let before: LinkGlyph?
    private let after: [LinkGlyph]
    /// A fifth of a link can differ.
    private var limit: Int { max(1, glyphs.count / 5) }

    init(_ range: Range<String.Index>, in transcript: String) {
        let text = String(transcript[range])
        self.text = text
        glyphs = text.map(LinkGlyph.init)
        name = glyphs.dropFirst(["https://", "http://"].first { text.lowercased().hasPrefix($0) }?.count ?? 0)
        before = transcript[..<range.lowerBound].last.map(LinkGlyph.init)
        after = transcript[range.upperBound...].prefix(2).map(LinkGlyph.init)
    }

    /// Links with the same text and surroundings match the same places.
    func isSame(_ other: Self) -> Bool { glyphs == other.glyphs && before == other.before && after == other.after }

    func contains(_ other: Self) -> Bool {
        other.name.count < name.count && name.indices.contains { start in
            start + other.name.count <= name.endIndex && zip(name[start...], other.name).allSatisfy { $0.shape == $1.shape }
        }
    }

    /// Sellers' approximate substring search, with the best match at each place. Rows past the limit can't lead to a match,
    /// so they are skipped.
    func matches(in text: [LinkGlyph], allowing more: Int = 0) -> [Match] {
        let count = glyphs.count
        let limit = limit + more
        guard count > 0, text.count * 2 >= count else { return [] }
        var matches: [Match] = []
        var cost = (0...count).map { $0 * Self.gap }
        var start = [Int](repeating: 0, count: count + 1)
        var last = min(count, limit / Self.gap)
        for (position, read) in text.enumerated() {
            var diagonal = (cost: 0, start: position)
            start[0] = position + 1
            let top = min(count, last + 1)
            for row in 1...top {
                let old = (cost: cost[row], start: start[row])
                var best = (cost: diagonal.cost + (glyphs[row - 1].shape == read.shape ? 0 : Self.misread), start: diagonal.start)
                let added = old.cost + (read.isSpace ? 1 : Self.gap)
                if added < best.cost { best = (added, old.start) }
                let dropped = cost[row - 1] + Self.gap
                if dropped < best.cost { best = (dropped, start[row - 1]) }
                diagonal = old
                cost[row] = best.cost
                start[row] = best.start
            }
            last = top
            while last > 0, cost[last] > limit { last -= 1 }
            guard last == count, start[count] <= position else { continue }
            let match = (cost: cost[count], range: start[count]..<(position + 1))
            if let previous = matches.last, previous.range.overlaps(match.range) {
                if (match.cost, -match.range.count) < (previous.cost, -previous.range.count) { matches[matches.count - 1] = match }
            } else {
                matches.append(match)
            }
        }
        return matches
    }

    /// A close match with the same surroundings as in the transcript. "example.com" does not fit inside
    /// "support.example.com", "example.com/pricing" or "example.com.crt", but a period can follow it.
    func fits(_ match: Match, in text: [LinkGlyph]) -> Bool {
        guard match.cost <= limit else { return false }
        if match.range.lowerBound > 0 {
            let previous = text[match.range.lowerBound - 1]
            if !previous.isSpace, previous.shape != before?.shape { return false }
        }
        guard match.range.upperBound < text.count, !text[match.range.upperBound].isSpace else { return true }
        let next = text[match.range.upperBound]
        guard next.shape == after.first?.shape else { return false }
        guard next.joins, match.range.upperBound + 1 < text.count, !text[match.range.upperBound + 1].isSpace else { return true }
        return after.count == 2 && !after[1].isSpace
    }
}
