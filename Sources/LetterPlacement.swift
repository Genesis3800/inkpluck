import AppKit
import CoreGraphics
import CoreText
import Foundation

/// The document reader mostly says only where each word is. These helpers find each letter inside its word, using the
/// picture itself: the gaps between letters, and the widths that letters have in common fonts.
enum LetterPlacement {
    /// A word of one line, with the reader's own box for each letter where it has one: numbers, prices, Chinese and Japanese.
    struct Word: Sendable {
        let letters: Range<Int>
        let box: CGRect
        var own: [CGRect]?
    }

    /// Boxes for every character of a line, in the same order. Characters outside words, such as spaces, get a null box.
    static func place(_ text: [Character], _ found: [Word], line: CGRect, ink: InkMap?, fonts: LetterFonts) -> [CGRect] {
        guard !found.isEmpty else { return Array(repeating: .null, count: text.count) }
        // Where the picture is no help, allow for the usual early start of a word that follows a space.
        func usual(_ word: Word) -> CGRect {
            let lead = min(0.13 * word.box.height, word.box.width * 0.3)
            guard word.letters.lowerBound != 0 else { return word.box }
            return CGRect(x: word.box.minX + lead, y: word.box.minY, width: word.box.width - lead, height: word.box.height)
        }
        let inked = ink?.trimmed(found) ?? Array(repeating: nil, count: found.count)
        var words = found.indices.map { index in
            let word = found[index]
            return Word(letters: word.letters, box: inked[index] ?? (word.own == nil ? usual(word) : word.box), own: word.own)
        }
        var out = [CGRect](repeating: .null, count: text.count)
        guard let reference = fonts.faces.first else {
            // Without any font, share each word's width out equally.
            for word in words { spreadEvenly(word, into: &out) }
            return out
        }
        // The right font gives every word in a line the same size.
        let long = words.filter { word in
            word.letters.count > 1 && word.own == nil && word.letters.allSatisfy { reference.knows(text[$0]) }
        }
        func span(_ face: LetterFace, _ range: Range<Int>) -> CGFloat {
            max(0.05, range.reduce(0) { $0 + face.width(text[$1]) } - face.before(text[range.lowerBound]) - face.after(text[range.upperBound - 1]))
        }
        func spread(_ face: LetterFace) -> CGFloat {
            let units = long.map { ($0.box.width / span(face, $0.letters), CGFloat($0.letters.count)) }
            let weight = units.reduce(0) { $0 + $1.1 }
            guard weight > 0 else { return 0 }
            let mean = units.reduce(0) { $0 + $1.0 * $1.1 } / weight
            guard mean > 0 else { return .infinity }
            return units.reduce(0) { $0 + abs($1.0 / mean - 1) * $1.1 } / weight
        }
        let face = long.count < 2 ? reference : fonts.faces.min { spread($0) < spread($1) } ?? reference
        // Now and then the reader gives a line's boxes to the wrong words. Then spread the letters over the whole line instead.
        let sizes = long.map { $0.box.width / span(face, $0.letters) }.sorted()
        if let least = sizes.first, let most = sizes.last, most > least * 1.6, let first = words.first, let last = words.last {
            let start = first.letters.lowerBound, end = last.letters.upperBound
            let unit = line.width / span(face, start..<end)
            var x = line.minX - face.before(text[start]) * unit
            var at: [CGFloat] = []
            for index in start..<end {
                at.append(x)
                x += face.width(text[index]) * unit
            }
            at.append(x)
            words = words.map { word in
                guard word.own == nil else { return word }
                let left = at[word.letters.lowerBound - start] + 0.06 * unit
                let right = at[word.letters.upperBound - start] - 0.06 * unit
                return Word(letters: word.letters, box: CGRect(x: left, y: line.minY, width: max(1, right - left), height: line.height))
            }
        }
        for word in words {
            if let own = word.own, own.count == word.letters.count {
                // Trust the reader's letters, and take only the outer edges from the picture.
                for (offset, index) in word.letters.enumerated() {
                    let box = own[offset]
                    guard !box.isNull else { continue }
                    let left = offset == 0 ? max(box.minX, min(word.box.minX - 1, box.midX)) : box.minX
                    let right = offset == own.count - 1 ? min(box.maxX, max(word.box.maxX + 1, box.midX)) : box.maxX
                    out[index] = CGRect(x: left, y: box.minY, width: max(0.5, right - left), height: box.height)
                }
                continue
            }
            if word.letters.contains(where: { !face.knows(text[$0]) }) {
                for (offset, box) in shaped(String(text[word.letters]), in: word.box).enumerated() where offset < word.letters.count {
                    out[word.letters.lowerBound + offset] = box
                }
                continue
            }
            let unit = word.box.width / span(face, word.letters)
            var edges = [word.box.minX - face.before(text[word.letters.lowerBound]) * unit]
            for index in word.letters { edges.append(edges[edges.count - 1] + face.width(text[index]) * unit) }
            if word.letters.count > 1, let columns = ink?.columns(word.box), let peak = columns.ink.max(), peak > 0 {
                let plan = edges
                var shift: CGFloat = 0
                // A wrong guess early in a word also moves the letters after it.
                for k in 1..<(edges.count - 1) {
                    let guess = plan[k] + shift
                    let reach = max(0.5, min(plan[k] - plan[k - 1], plan[k + 1] - plan[k]) * 0.42)
                    guard guess.isFinite, reach.isFinite else { continue }
                    var best = guess, lowest = CGFloat.infinity
                    let from = Int((guess - reach).rounded(.down)), to = Int((guess + reach).rounded(.up))
                    if from <= to {
                        for x in from...to {
                            let column = x - columns.start
                            guard columns.ink.indices.contains(column) else { continue }
                            let cost = columns.ink[column] / peak + 0.35 * abs(CGFloat(x) + 0.5 - guess) / max(1, reach)
                            if cost < lowest { lowest = cost; best = CGFloat(x) + 0.5 }
                        }
                    }
                    shift += (best - guess) * 0.6
                    edges[k] = max(best, edges[k - 1] + 0.5)
                }
            }
            for (offset, index) in word.letters.enumerated() {
                out[index] = CGRect(x: edges[offset], y: word.box.minY, width: max(0.5, edges[offset + 1] - edges[offset]),
                                    height: word.box.height)
            }
        }
        return out
    }

    private static func spreadEvenly(_ word: Word, into out: inout [CGRect]) {
        if let own = word.own, own.count == word.letters.count {
            for (offset, index) in word.letters.enumerated() { out[index] = own[offset] }
            return
        }
        let share = word.box.width / CGFloat(max(1, word.letters.count))
        for (offset, index) in word.letters.enumerated() {
            out[index] = CGRect(x: word.box.minX + CGFloat(offset) * share, y: word.box.minY, width: share, height: word.box.height)
        }
    }

    /// Arabic, Thai, Hindi and other scripts change a letter's shape and width with its neighbours, so let the system lay out
    /// the whole word and scale it into the reader's box.
    static func shaped(_ word: String, in box: CGRect) -> [CGRect] {
        let font = NSFont.systemFont(ofSize: 100) as CTFont
        let attributes = [NSAttributedString.Key(kCTFontAttributeName as String): font]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: word, attributes: attributes))
        let ink = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
        let scale = box.width / max(1, ink.width)
        return word.indices.map { index in
            let a = CTLineGetOffsetForStringIndex(line, index.utf16Offset(in: word), nil)
            let b = CTLineGetOffsetForStringIndex(line, word.index(after: index).utf16Offset(in: word), nil)
            return CGRect(x: box.minX + (min(a, b) - ink.minX) * scale, y: box.minY, width: max(0.5, abs(b - a) * scale), height: box.height)
        }
    }
}

/// Letter widths in one font, in ems.
struct LetterFace: Sendable {
    let name: String
    private let widths: [Character: CGFloat]
    /// The blank part of each letter's width, before and after its ink.
    private let bearings: [Character: Bearing]
    private let fallback: CGFloat

    private struct Bearing: Sendable {
        let before: CGFloat
        let after: CGFloat
    }

    /// The characters whose widths are measured: Latin, Greek, Cyrillic and common punctuation.
    private static let measured: [Character] = (Array(0x20...0x17F) + Array(0x370...0x4FF)).compactMap {
        UnicodeScalar($0).map(Character.init)
    } + Array("–—‘’“”•…€₹™×·")

    init(name: String, font: CTFont) {
        self.name = name
        let size = CTFontGetSize(font)
        let attributes = [NSAttributedString.Key(kCTFontAttributeName as String): font]
        var widths: [Character: CGFloat] = [:]
        var bearings: [Character: Bearing] = [:]
        for character in Self.measured where widths[character] == nil {
            // A letter that this font doesn't have would be measured in another font, which macOS then keeps loaded for as long
            // as the app runs. Leave it out: the font doesn't know it, and a word with it is laid out by the system.
            let units = Array(String(character).utf16)
            var glyphs = [CGGlyph](repeating: 0, count: units.count)
            guard CTFontGetGlyphsForCharacters(font, units, &glyphs, units.count) else { continue }
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: String(character), attributes: attributes))
            let width = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil)) / size
            widths[character] = width
            guard character != " " else { continue }
            let ink = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
            bearings[character] = Bearing(before: ink.minX / size, after: width - ink.maxX / size)
        }
        self.widths = widths
        self.bearings = bearings
        fallback = widths["n"] ?? 0.55
    }

    func width(_ character: Character) -> CGFloat { widths[character] ?? fallback }
    func knows(_ character: Character) -> Bool { widths[character] != nil }
    func before(_ character: Character) -> CGFloat { bearings[character]?.before ?? 0.06 }
    func after(_ character: Character) -> CGFloat { bearings[character]?.after ?? 0.06 }
}

/// The fonts that guide where letters sit inside a word. A font that has been removed or disabled is simply left out.
struct LetterFonts: Sendable {
    let faces: [LetterFace]

    /// Font names in the order they are tried. The system font comes first and is always present.
    static let names = ["Arial", "Georgia", "Verdana", "TimesNewRomanPSMT"]

    static let installed = LetterFonts(available: { NSFont(name: $0, size: 100) as CTFont? })

    /// `available` returns nil for a font that is missing.
    init(available: (String) -> CTFont?) {
        var faces = [LetterFace(name: "System", font: NSFont.systemFont(ofSize: 100) as CTFont),
                     LetterFace(name: "System semibold", font: NSFont.systemFont(ofSize: 100, weight: .semibold) as CTFont)]
        for name in Self.names {
            if let font = available(name) { faces.append(LetterFace(name: name, font: font)) }
        }
        faces.append(LetterFace(name: "Monospaced", font: NSFont.monospacedSystemFont(ofSize: 100, weight: .regular) as CTFont))
        self.faces = faces
    }
}

/// The brightness of every pixel of a picture, used to find the gaps between letters.
final class InkMap: Sendable {
    let width: Int
    let height: Int
    private let pixels: [UInt8]

    init?(_ image: CGImage) {
        let width = image.width, height = image.height
        guard width > 0, height > 0 else { return nil }
        var buffer = [UInt8](repeating: 0, count: width * height)
        let drawn = buffer.withUnsafeMutableBytes { raw -> Bool in
            guard let context = CGContext(data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                                          space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            context.interpolationQuality = .none
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return nil }
        self.width = width
        self.height = height
        pixels = buffer
    }

    /// How much ink each column of a box holds. On a plain background that is the difference from the paper. On a photo, it is
    /// how sharp the edges are.
    func columns(_ box: CGRect) -> (start: Int, ink: [CGFloat], plain: Bool)? {
        guard box.minX.isFinite, box.maxX.isFinite, box.minY.isFinite, box.maxY.isFinite else { return nil }
        let x0 = max(1, Int(box.minX) - 2), x1 = min(width - 1, Int(box.maxX) + 3)
        let y0 = max(1, Int(box.minY)), y1 = min(height - 1, Int(box.maxY.rounded(.up)))
        guard x1 - x0 > 3, y1 - y0 > 3 else { return nil }
        let span = x1 - x0, rows = y1 - y0
        return pixels.withUnsafeBufferPointer { p in
            var counts = [Int](repeating: 0, count: 32)
            for y in y0..<y1 { for x in x0..<x1 { counts[Int(p[y * width + x]) >> 3] += 1 } }
            let top = counts.indices.max { counts[$0] < counts[$1] } ?? 0
            let paper = top * 8 + 4
            let near = (max(0, top - 1)...min(31, top + 1)).reduce(0) { $0 + counts[$1] }
            let plain = near * 100 > span * rows * 52
            var ink = [Int](repeating: 0, count: span * rows)
            var n = 0
            for y in y0..<y1 {
                for x in x0..<x1 {
                    let q = y * width + x
                    ink[n] = plain ? abs(Int(p[q]) - paper)
                        : max(abs(Int(p[q + 1]) - Int(p[q - 1])), abs(Int(p[q + width]) - Int(p[q - width])))
                    n += 1
                }
            }
            let floor = plain ? 14 : max(26, ink.sorted()[ink.count * 95 / 100] * 35 / 100)
            // Table rules and underlines cross the whole line. They are not letters.
            let letterRows = (0..<rows).filter { y in
                var count = 0
                for x in 0..<span where ink[y * span + x] > floor { count += 1 }
                return count * 10 < span * 9
            }
            let columns = (0..<span).map { x in
                CGFloat(letterRows.reduce(0) { total, y in
                    let value = ink[y * span + x]
                    return total + (value > floor ? value : 0)
                })
            }
            return (x0, columns, plain)
        }
    }

    /// Whether a cell shows something as tall as a letter besides the letters that were read and the table's lines: a digit
    /// that the reader left out, for one. Dashes, full stops and underlines are too low to count. A busy background tells nothing.
    func showsUnread(in cell: CGRect, besides letters: [CGRect], letterHeight: CGFloat) -> Bool {
        // A saved reading can be damaged, so every place is kept inside the picture before it is counted in pixels.
        func pixel(_ value: CGFloat, _ low: Int, _ high: Int) -> Int { value.isFinite ? Int(min(max(value, CGFloat(low)), CGFloat(high))) : low }
        let x0 = pixel(cell.minX.rounded(.up), 1, width - 1), x1 = pixel(cell.maxX, 1, width - 1)
        let y0 = pixel(cell.minY.rounded(.up), 1, height - 1), y1 = pixel(cell.maxY, 1, height - 1)
        let tall = max(4, pixel((letterHeight * 0.4).rounded(.up), 0, height))
        guard cell.minX.isFinite, cell.maxX.isFinite, cell.minY.isFinite, cell.maxY.isFinite, x1 - x0 > 3, y1 - y0 >= tall else { return false }
        let span = x1 - x0, rows = y1 - y0
        return pixels.withUnsafeBufferPointer { p in
            // The paper is the most common shade, as in `columns`.
            var counts = [Int](repeating: 0, count: 32)
            for y in y0..<y1 { for x in x0..<x1 { counts[Int(p[y * width + x]) >> 3] += 1 } }
            let top = counts.indices.max { counts[$0] < counts[$1] } ?? 0
            let near = (max(0, top - 1)...min(31, top + 1)).reduce(0) { $0 + counts[$1] }
            guard near * 100 > span * rows * 52 else { return false }
            let paper = top * 8 + 4
            var ink = [Bool](repeating: false, count: span * rows)
            var across = [Int](repeating: 0, count: rows), down = [Int](repeating: 0, count: span)
            for y in 0..<rows {
                let row = (y0 + y) * width + x0
                for x in 0..<span where abs(Int(p[row + x]) - paper) > 14 {
                    ink[y * span + x] = true
                    across[y] += 1
                    down[x] += 1
                }
            }
            // The letters that were read, with a little room for their edges.
            for letter in letters where letter.minX.isFinite && letter.maxX.isFinite && letter.minY.isFinite && letter.maxY.isFinite {
                let pad = max(1, letter.height * 0.15)
                let a = pixel((letter.minX - pad).rounded(.down), x0, x1), b = pixel((letter.maxX + pad).rounded(.up), x0, x1)
                let c = pixel((letter.minY - pad).rounded(.down), y0, y1), d = pixel((letter.maxY + pad).rounded(.up), y0, y1)
                for y in c..<d { for x in a..<b { ink[(y - y0) * span + x - x0] = false } }
            }
            // The table's own lines cross most of the cell, also where the cell reaches past the table. Letters never do. What
            // is left must be as tall as a letter: rows with ink, one after another.
            let post = down.map { $0 * 3 >= rows * 2 }
            var run = 0
            for y in 0..<rows {
                let crossed = across[y] * 3 >= span * 2
                run = !crossed && (0..<span).contains { ink[y * span + $0] && !post[$0] } ? run + 1 : 0
                if run >= tall { return true }
            }
            return false
        }
    }

    /// The reader's word boxes usually start inside the space before the word, sometimes inside the word before. Between
    /// neighbouring words, the widest blank stretch is the real space. Returns nil for a word on a busy background.
    func trimmed(_ words: [LetterPlacement.Word]) -> [CGRect?] {
        guard let first = words.first, let last = words.last else { return [] }
        let whole = words.reduce(first.box) { $0.union($1.box) }
        let height = words.map(\.box.height).sorted()[words.count / 2]
        let reach = height * 0.34
        guard let columns = columns(whole.insetBy(dx: -reach * 1.5, dy: 0)), !columns.ink.isEmpty else {
            return words.map { _ in nil }
        }
        // Judge blankness against the line's own ink, so a faint speck doesn't count as a letter.
        let strong = columns.ink.sorted()[columns.ink.count * 9 / 10]
        let blank = columns.ink.map { $0 <= max(strong * (columns.plain ? 0.03 : 0.1), 1) }
        func at(_ x: CGFloat) -> Int { x.isFinite ? max(0, min(blank.count - 1, Int(x) - columns.start)) : 0 }
        func widest(_ a: Int, _ b: Int) -> ClosedRange<Int>? {
            var best: ClosedRange<Int>?
            var i = a
            while i <= b {
                guard blank[i] else { i += 1; continue }
                var j = i
                while j < b, blank[j + 1] { j += 1 }
                if j - i + 1 > (best?.count ?? 0) { best = i...j }
                i = j + 1
            }
            return best
        }
        var left = [Int?](repeating: nil, count: words.count), right = left
        // The outer edges of the line: the ink nearest to where the reader put them.
        var l = at(first.box.minX)
        if blank[l] {
            while l < blank.count - 1, blank[l] { l += 1 }
            left[0] = l
        } else {
            let from = l
            while l > 0, !blank[l - 1], from - l < Int(reach) { l -= 1 }
            if from - l < Int(reach) { left[0] = l }
        }
        var r = at(last.box.maxX)
        if blank[r] {
            while r > 0, blank[r] { r -= 1 }
            right[words.count - 1] = r
        } else {
            let from = r
            while r < blank.count - 1, !blank[r + 1], r - from < Int(reach) { r += 1 }
            if r - from < Int(reach) { right[words.count - 1] = r }
        }
        for k in words.indices.dropLast() {
            let a = at(min(words[k].box.maxX, words[k + 1].box.minX) - reach)
            let b = at(max(words[k].box.maxX, words[k + 1].box.minX) + reach)
            if a <= b, let gap = widest(a, b), CGFloat(gap.count) >= height * 0.08 {
                right[k] = gap.lowerBound - 1
                left[k + 1] = gap.upperBound + 1
            }
        }
        return words.indices.map { k in
            guard let a = left[k], let b = right[k], b >= a else { return nil }
            return CGRect(x: CGFloat(columns.start + a), y: words[k].box.minY, width: CGFloat(b - a + 1), height: words[k].box.height)
        }
    }
}
