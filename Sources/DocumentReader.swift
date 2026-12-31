import CoreGraphics
import Foundation
import Vision

/// Everything the document reader found in one image: the text that Copy All copies, the printed lines with a box for each
/// letter, tables, links and QR codes.
struct TextReading: Sendable, Equatable {
    struct Line: Sendable, Equatable {
        /// The line as printed. Copy All may leave out its final hyphen.
        var text: String
        /// One box per character, in image pixels measured from the top left. A null box marks a character without a place.
        var boxes: [CGRect]
        var bounds: CGRect
        /// The reading direction along the line's baseline.
        var direction: CGVector
        var wraps: Bool?
        /// Lines of one paragraph share its number.
        var paragraph: Int
        /// Whether a drag can select letters on this line.
        var selectable: Bool
        /// Where the line starts in `TextReading.text`, counted in characters, or nil if it couldn't be traced there.
        var start: Int?
        /// Copy All joined this line's last word to the next line and left out the hyphen between them.
        var dropsHyphen = false
    }

    var size: CGSize
    /// What Copy All copies, and what search and the transcript show.
    var text: String
    var lines: [Line]
    var tables: [DocumentTable]
    /// Links in the printed lines, then QR codes that hold a web address.
    var links: [ImageLink]

    static func empty(size: CGSize) -> Self { Self(size: size, text: "", lines: [], tables: [], links: []) }

    /// Lines of one paragraph for joining wrapped lines in the copy preview.
    var paragraphs: [[DocumentLine]] {
        var groups: [[DocumentLine]] = []
        var current: Int?
        for line in lines {
            let documentLine = DocumentLine(text: line.text, bounds: line.bounds, shouldWrapToNextLine: line.wraps)
            if current == line.paragraph, !groups.isEmpty { groups[groups.count - 1].append(documentLine) }
            else { groups.append([documentLine]) }
            current = line.paragraph
        }
        return groups
    }

    /// Converts positions measured in a resized copy of the picture back to this picture's size.
    fileprivate func resized(to target: CGSize) -> Self {
        guard size.width > 0, size.height > 0 else { return self }
        let transform = CGAffineTransform(scaleX: target.width / size.width, y: target.height / size.height)
        func scale(_ rect: CGRect) -> CGRect { rect.isNull ? rect : rect.applying(transform) }
        var copy = self
        copy.size = target
        copy.lines = lines.map { line in
            var line = line
            line.boxes = line.boxes.map(scale)
            line.bounds = scale(line.bounds)
            return line
        }
        copy.tables = tables.map { $0.transformed(by: transform) }
        copy.links = links.compactMap { ImageLink(url: $0.url, letters: $0.letters.map(scale)) }
        return copy
    }
}

enum DocumentReadingError: Error {
    case unreadableImage
}

/// Reads images with Apple's document reader, tuned as in research/readers-2026-12-10: smaller text, language correction,
/// strips for large images, and letters placed inside the reader's word boxes from the picture's own ink.
enum DocumentReader {
    /// The smallest text the reader looks for, as a share of the picture's height.
    static let smallestText: Float = 0.015

    /// Reads one image as the app does, without its Live Text backup. An empty result is read once more at 88% of the
    /// picture's size, which brings back most lines that a badly prepared reader loses, and then on white if the picture
    /// can be seen through.
    @concurrent
    static func read(_ image: CGImage, fonts: LetterFonts = .installed) async throws -> TextReading {
        try await read(image, fonts: fonts, piece: readWhole)
    }

    /// Reads with `piece` reading each strip, or the whole image when it needs no strips. Checks replace it to make a strip
    /// fail or a reading come back empty.
    @concurrent
    static func read(_ image: CGImage, fonts: LetterFonts,
                     piece: @escaping @Sendable (CGImage, LetterFonts) async throws -> Piece) async throws -> TextReading {
        let reading = try await readPieces(image, fonts: fonts, piece: piece)
        guard reading.lines.isEmpty else { return reading }
        let width = Int((CGFloat(image.width) * 0.88).rounded()), height = Int((CGFloat(image.height) * 0.88).rounded())
        if width > 8, height > 8, let smaller = image.resized(width: width, height: height) {
            try Task.checkCancellation()
            let retried = try await readPieces(smaller, fonts: fonts, piece: piece)
            if !retried.lines.isEmpty { return retried.resized(to: reading.size) }
        }
        // The readers see a transparent background as black, so black text on it is lost. Such a picture is read once more,
        // drawn onto white. Only this copy is changed: the saved picture keeps its transparency. A QR code alone gives a link
        // without lines.
        guard let paper = image.drawnOnWhite() else { return reading }
        try Task.checkCancellation()
        let again = try await read(paper, fonts: fonts, piece: piece)
        return again.lines.isEmpty && again.links.isEmpty ? reading : again
    }

    // MARK: Strips

    /// A horizontal piece of a large picture. `core` decides which piece keeps a line that both can see.
    struct Strip: Sendable {
        let rect: CGRect
        let core: Range<CGFloat>
    }

    /// Very wide or very long images are read in overlapping horizontal strips. Without them, the reader shrinks large
    /// images until small text disappears.
    static func strips(width: Int, height: Int) -> [Strip] {
        let most: Double = width > 3600 ? 1100 : height > 3000 ? 1800 : .infinity
        let count = max(1, Int((Double(height) / most).rounded(.up)))
        let step = CGFloat(height) / CGFloat(count)
        let all = CGRect(x: 0, y: 0, width: width, height: height)
        return (0..<count).map { k in
            let top = CGFloat(k) * step, bottom = top + step
            let rect = CGRect(x: 0, y: top - 120, width: CGFloat(width), height: step + 240).intersection(all).integral
            return Strip(rect: rect, core: (k == 0 ? -.infinity : top)..<(k == count - 1 ? .infinity : bottom))
        }
    }

    @concurrent
    private static func readPieces(_ image: CGImage, fonts: LetterFonts,
                                   piece read: @escaping @Sendable (CGImage, LetterFonts) async throws -> Piece) async throws -> TextReading {
        let size = CGSize(width: image.width, height: image.height)
        let parts = strips(width: image.width, height: image.height)
        if parts.count == 1 {
            let piece = try await read(image, fonts)
            var lines = piece.lines
            trace(&lines, in: piece.transcript)
            let links = await textLinks(in: lines) + piece.codes
            return TextReading(size: size, text: piece.transcript, lines: lines, tables: piece.tables, links: links)
        }
        // Read every strip at once. If one fails, the whole reading fails, so no image is ever saved in part. The strips don't
        // look for QR codes, which would only take memory at the busiest moment: their codes aren't used.
        let pieces = try await withThrowingTaskGroup(of: (Int, Piece).self) { group in
            for (index, part) in parts.enumerated() {
                guard let crop = image.cropping(to: part.rect) else { throw DocumentReadingError.unreadableImage }
                group.addTask { (index, try await $piecesFindCodes.withValue(false) { try await read(crop, fonts) }) }
            }
            var found = [Piece?](repeating: nil, count: parts.count)
            for try await (index, piece) in group { found[index] = piece }
            return found.compactMap { $0 }
        }
        guard pieces.count == parts.count else { throw DocumentReadingError.unreadableImage }
        var kept = [[TextReading.Line]](repeating: [], count: parts.count)
        var tables: [DocumentTable] = []
        for (k, piece) in pieces.enumerated() {
            let top = parts[k].rect.minY, core = parts[k].core
            for var line in piece.lines {
                line.bounds = line.bounds.offsetBy(dx: 0, dy: top)
                guard (core.lowerBound - 5)..<(core.upperBound + 5) ~= line.bounds.midY else { continue }
                line.boxes = line.boxes.map { $0.isNull ? $0 : $0.offsetBy(dx: 0, dy: top) }
                line.paragraph += k * 100_000
                // A line right on a cut can appear in both strips. Keep the longer reading.
                if k > 0, let twin = kept[k - 1].lastIndex(where: { isSameLine($0.bounds, line.bounds) }) {
                    if line.text.count > kept[k - 1][twin].text.count { kept[k - 1][twin] = line }
                } else {
                    kept[k].append(line)
                }
            }
            for table in piece.tables { merge(table.offsetBy(y: top), into: &tables, strip: parts[k]) }
        }
        var lines = woven(kept)
        let text = joined(&lines)
        trace(&lines, in: text)
        // A QR code can be taller than the overlap between strips, so look for codes in the whole picture, once the strips are read.
        let links = await textLinks(in: lines) + (try await codes(in: image))
        return TextReading(size: size, text: text, lines: lines, tables: tables, links: links)
    }

    private static func isSameLine(_ a: CGRect, _ b: CGRect) -> Bool {
        let shared = a.intersection(b)
        return !shared.isNull && shared.width * shared.height > 0.5 * min(a.width * a.height, b.width * b.height)
    }

    /// Joins the two halves of a table that a cut went through, and keeps each other table once.
    private static func merge(_ table: DocumentTable, into tables: inout [DocumentTable], strip: Strip) {
        let cut = strip.core.lowerBound
        if cut > -.infinity, table.bounds.minY < cut + 60,
           let match = tables.lastIndex(where: { $0.columnBounds.count == table.columnBounds.count && $0.bounds.maxY > cut - 60 &&
                                                   abs($0.bounds.midX - table.bounds.midX) < 0.1 * table.bounds.width }) {
            let upper = tables[match]
            let top = upper.rowBounds.indices.filter { upper.rowBounds[$0].midY < cut }
            // A row lying across the cut is measured a little differently in each strip. Continue below the last row kept
            // from above, so it is kept exactly once.
            let end = top.last.map { upper.rowBounds[$0].maxY } ?? -.infinity
            let low = table.rowBounds.indices.filter { table.rowBounds[$0].midY > end }
            let bounds = upper.bounds.union(table.bounds)
            let joined = DocumentTable(rows: top.map { upper.rows[$0] } + low.map { table.rows[$0] }, bounds: bounds,
                                       rowBounds: top.map { upper.rowBounds[$0] } + low.map { table.rowBounds[$0] },
                                       columnBounds: upper.columnBounds.map { CGRect(x: $0.minX, y: bounds.minY, width: $0.width, height: bounds.height) })
            if let joined { tables[match] = joined }
        } else if table.bounds.midY < strip.core.upperBound, table.bounds.midY >= cut || table.bounds.maxY > cut + 60 {
            tables.append(table)
        } else if table.bounds.midY >= strip.core.upperBound, table.bounds.minY < strip.core.upperBound - 60 {
            tables.append(table)
        }
    }

    /// Every strip lists one window after another. Follow each column down through the strips instead, so text from
    /// side-by-side windows isn't mixed together.
    static func woven(_ strips: [[TextReading.Line]]) -> [TextReading.Line] {
        struct Column {
            var lines: [TextReading.Line]
            var x: ClosedRange<CGFloat>
            var below: Int?
            var taken = false
        }
        var columns: [[Column]] = strips.map { lines in
            guard let top = lines.map(\.bounds.minY).min(), let low = lines.map(\.bounds.maxY).max() else { return [] }
            var out: [Column] = []
            var lowest = -CGFloat.infinity
            for line in lines {
                let x = line.bounds.minX...max(line.bounds.minX, line.bounds.maxX)
                let up = line.bounds.midY < lowest - min(3.5 * line.bounds.height, (low - top) * 0.3)
                let aside = out.last.map { $0.x.upperBound < x.lowerBound || x.upperBound < $0.x.lowerBound } ?? false
                let sameRow = out.last?.lines.last.map { abs($0.bounds.midY - line.bounds.midY) < 0.7 * line.bounds.height } ?? false
                // A new column starts where the text jumps back up, or moves sideways and isn't in the same row of a table.
                if out.isEmpty || up || aside && !sameRow {
                    out.append(Column(lines: [line], x: x))
                    lowest = line.bounds.midY
                } else {
                    let n = out.count - 1
                    out[n].lines.append(line)
                    out[n].x = min(out[n].x.lowerBound, x.lowerBound)...max(out[n].x.upperBound, x.upperBound)
                    lowest = max(lowest, line.bounds.midY)
                }
            }
            return out
        }
        func shared(_ a: ClosedRange<CGFloat>, _ b: ClosedRange<CGFloat>) -> CGFloat {
            let both = max(0, min(a.upperBound, b.upperBound) - max(a.lowerBound, b.lowerBound))
            let least = min(a.upperBound - a.lowerBound, b.upperBound - b.lowerBound)
            let all = max(a.upperBound, b.upperBound) - min(a.lowerBound, b.lowerBound)
            return both < 0.6 * least ? 0 : 0.5 + 0.5 * both / max(1, all)
        }
        for k in columns.indices.dropLast() {
            for i in columns[k].indices {
                let free = columns[k + 1].indices.filter { !columns[k + 1][$0].taken }
                let below = free.max { shared(columns[k][i].x, columns[k + 1][$0].x) < shared(columns[k][i].x, columns[k + 1][$1].x) }
                if let below, shared(columns[k][i].x, columns[k + 1][below].x) > 0.4 {
                    columns[k][i].below = below
                    columns[k + 1][below].taken = true
                }
            }
        }
        var out: [TextReading.Line] = []
        for k in columns.indices {
            for i in columns[k].indices where !columns[k][i].taken {
                var strip = k
                var column: Int? = i
                while let here = column, strip < columns.count {
                    out += columns[strip][here].lines
                    column = columns[strip][here].below
                    strip += 1
                }
            }
        }
        return out
    }

    /// Each line says whether it wraps, just as it does in an image read in one piece. Lines that wrap into the next line of
    /// their column join with a space and share a paragraph.
    static func joined(_ lines: inout [TextReading.Line]) -> String {
        var text = ""
        var paragraph = 0
        var numbers: [Int: Int] = [:]
        for n in lines.indices {
            let local = lines[n].paragraph
            if n > 0 {
                let a = lines[n - 1], b = lines[n]
                let follows = b.bounds.midY > a.bounds.midY + 0.5 * a.bounds.height && b.bounds.minY - a.bounds.maxY < 1.5 * a.bounds.height
                let sameColumn = min(a.bounds.maxX, b.bounds.maxX) > max(a.bounds.minX, b.bounds.minX)
                let wraps = a.wraps == true && follows && sameColumn
                text += wraps ? " " : "\n"
                if wraps { numbers[local] = lines[n - 1].paragraph }
            }
            if let number = numbers[local] {
                lines[n].paragraph = number
            } else {
                numbers[local] = paragraph
                lines[n].paragraph = paragraph
                paragraph += 1
            }
            text += lines[n].text
        }
        return text
    }

    /// Finds each printed line in Copy All's text, in order. Copy All may put extra blank lines between them, and may leave
    /// out a hyphen at the end of a line where a word continues on the next one.
    static func trace(_ lines: inout [TextReading.Line], in text: String) {
        let characters = Array(text)
        var position = 0
        for n in lines.indices {
            lines[n].start = nil
            lines[n].dropsHyphen = false
            let printed = Array(lines[n].text)
            guard !printed.isEmpty else { continue }
            var at = position
            while at < characters.count, characters[at].isWhitespace, printed.first?.isWhitespace != true { at += 1 }
            func matches(_ count: Int) -> Bool {
                at + count <= characters.count && characters[at..<(at + count)].elementsEqual(printed[0..<count])
            }
            if matches(printed.count) {
                lines[n].start = at
                position = at + printed.count
            } else if printed.count > 1, let last = printed.last, ["-", "‐", "‑"].contains(last), matches(printed.count - 1),
                      at + printed.count - 1 < characters.count, !characters[at + printed.count - 1].isWhitespace {
                lines[n].start = at
                lines[n].dropsHyphen = true
                position = at + printed.count - 1
            } else if printed.count >= 4 {
                // Text the reader added between lines shouldn't stop the rest from being found.
                let limit = min(characters.count - printed.count, at + 400)
                guard at <= limit else { continue }
                for candidate in at...limit where characters[candidate..<(candidate + printed.count)].elementsEqual(printed) {
                    lines[n].start = candidate
                    position = candidate + printed.count
                    break
                }
            }
        }
    }

    // MARK: Reading one piece

    /// What the reader found in one strip, or in a whole image that needs no strips.
    struct Piece: Sendable {
        var transcript: String
        var lines: [TextReading.Line]
        var tables: [DocumentTable]
        var codes: [ImageLink]
    }

    /// Whether reading a piece also looks for QR codes. Strips don't, as their picture is searched for codes as a whole.
    @TaskLocal static var piecesFindCodes = true

    @concurrent
    static func readWhole(_ image: CGImage, fonts: LetterFonts) async throws -> Piece {
        try Task.checkCancellation()
        let size = CGSize(width: image.width, height: image.height)
        var request = RecognizeDocumentsRequest()
        request.textRecognitionOptions.minimumTextHeightFraction = smallestText
        request.textRecognitionOptions.useLanguageCorrection = true
        request.textRecognitionOptions.automaticallyDetectLanguage = true
        request.barcodeDetectionOptions.enabled = piecesFindCodes
        request.barcodeDetectionOptions.symbologies = [.qr, .microQR]
        async let pixels = InkMap(image)
        let documents = try await request.perform(on: image, orientation: .up)
        let ink = await pixels
        var piece = Piece(transcript: "", lines: [], tables: [], codes: [])
        var transcripts: [String] = []
        var paragraphCount = 0
        for observation in documents {
            try Task.checkCancellation()
            let document = observation.document
            transcripts.append(document.text.transcript)
            // The paragraphs hold the same lines as the text. Note which paragraph each line belongs to.
            var paragraphOf: [String: Int] = [:]
            for paragraph in document.paragraphs {
                for line in paragraph.lines { paragraphOf[lineKey(line, size)] = paragraphCount }
                paragraphCount += 1
            }
            for observation in document.text.lines {
                guard let candidate = observation.topCandidates(1).first, !candidate.string.isEmpty else { continue }
                let paragraph: Int
                if let known = paragraphOf[lineKey(observation, size)] {
                    paragraph = known
                } else {
                    paragraph = paragraphCount
                    paragraphCount += 1
                }
                piece.lines.append(line(observation, candidate, size: size, paragraph: paragraph, ink: ink, fonts: fonts))
            }
            for table in document.tables {
                if let table = DocumentTable(table, imageSize: size) { piece.tables.append(table) }
            }
            for code in document.barcodes {
                if let link = await webLink(in: code, size: size) { piece.codes.append(link) }
            }
        }
        piece.transcript = transcripts.joined(separator: "\n")
        return piece
    }

    private static func lineKey(_ observation: RecognizedTextObservation, _ size: CGSize) -> String {
        let box = observation.boundingBox.toImageCoordinates(size, origin: .upperLeft)
        return "\(Int(box.minX.rounded())),\(Int(box.minY.rounded())),\(Int(box.width.rounded())),\(Int(box.height.rounded()))," +
            (observation.topCandidates(1).first?.string ?? "")
    }

    private static func line(_ observation: RecognizedTextObservation, _ candidate: RecognizedText, size: CGSize, paragraph: Int,
                             ink: InkMap?, fonts: LetterFonts) -> TextReading.Line {
        let text = candidate.string
        let bounds = observation.boundingBox.toImageCoordinates(size, origin: .upperLeft)
        func box(_ range: Range<String.Index>) -> CGRect {
            candidate.boundingBox(for: range)?.boundingBox.toImageCoordinates(size, origin: .upperLeft) ?? .null
        }
        var words: [LetterPlacement.Word] = []
        var offset = 0
        for word in text.split(omittingEmptySubsequences: false, whereSeparator: \.isWhitespace) {
            defer { offset += word.count + 1 }
            guard !word.isEmpty else { continue }
            let whole = box(word.startIndex..<word.endIndex)
            guard !whole.isNull, !whole.isEmpty else { continue }
            // The reader locates each character of numbers, Chinese and Japanese itself.
            let first = word.indices.prefix(4).map { box($0..<word.index(after: $0)) }
            let separate = word.count > 1 && zip(first, first.dropFirst()).allSatisfy { abs($0.midX - $1.midX) > 0.5 }
            words.append(LetterPlacement.Word(letters: offset..<(offset + word.count), box: whole,
                                              own: separate ? word.indices.map { box($0..<word.index(after: $0)) } : nil))
        }
        let boxes = LetterPlacement.place(Array(text), words, line: bounds, ink: ink, fonts: fonts)
        let left = observation.topLeft.toImageCoordinates(size, origin: .upperLeft)
        let right = observation.topRight.toImageCoordinates(size, origin: .upperLeft)
        let direction: CGVector
        let vertical: Bool
        switch observation.textDirection {
        case .rightToLeft:
            direction = CGVector(dx: left.x - right.x, dy: left.y - right.y)
            vertical = false
        case .topToBottom:
            let bottom = observation.bottomLeft.toImageCoordinates(size, origin: .upperLeft)
            direction = CGVector(dx: bottom.x - left.x, dy: bottom.y - left.y)
            vertical = true
        default:
            direction = CGVector(dx: right.x - left.x, dy: right.y - left.y)
            vertical = false
        }
        // An axis-aligned box per letter fits only level text. A tilted or vertical line keeps dragging only where the reader
        // placed every letter itself.
        let tilt = atan2(abs(right.y - left.y), abs(right.x - left.x)) * 180 / .pi
        let ownLetters = !words.isEmpty && words.allSatisfy { $0.own != nil }
        let leaning = vertical || tilt > 3
        let selectable = !text.unicodeScalars.contains(where: blocksDragging) && (!leaning || ownLetters)
        return TextReading.Line(text: text, boxes: boxes, bounds: bounds, direction: direction, wraps: observation.shouldWrapToNextLine,
                                paragraph: paragraph, selectable: selectable)
    }

    /// Letters of Thai and of right-to-left scripts, which the letter placement can't follow. Symbols such as ฿ don't count.
    static func blocksDragging(_ scalar: Unicode.Scalar) -> Bool {
        let properties = scalar.properties
        guard properties.isAlphabetic || properties.generalCategory == .nonspacingMark || properties.generalCategory == .spacingMark
        else { return false }
        switch scalar.value {
        case 0x0E01...0x0E3A, 0x0E40...0x0E5B: return true // Thai
        case 0x0590...0x08FF, 0xFB1D...0xFDFF, 0xFE70...0xFEFF, 0x10800...0x10FFF, 0x1E800...0x1EFFF: return true // Right to left
        default: return false
        }
    }

    // MARK: Links and codes

    /// Apple decides what is a link. Look in each line as printed, so that an address keeps a hyphen that Copy All may drop
    /// where it joins a wrapped line.
    private static func textLinks(in lines: [TextReading.Line]) async -> [ImageLink] {
        var links: [ImageLink] = []
        for line in lines where line.text.contains(".") || line.text.contains("://") {
            for (url, range) in await ImageLinks.webAddresses(in: line.text) {
                let lower = line.text.distance(from: line.text.startIndex, to: range.lowerBound)
                let upper = line.text.distance(from: line.text.startIndex, to: range.upperBound)
                guard lower >= 0, upper <= line.boxes.count, lower < upper else { continue }
                if let link = ImageLink(url: url, letters: Array(line.boxes[lower..<upper])) { links.append(link) }
            }
        }
        return links
    }

    @concurrent
    static func codes(in image: CGImage) async throws -> [ImageLink] {
        var request = DetectBarcodesRequest()
        request.symbologies = [.qr, .microQR]
        let size = CGSize(width: image.width, height: image.height)
        var links: [ImageLink] = []
        for code in try await request.perform(on: image, orientation: .up) {
            if let link = await webLink(in: code, size: size) { links.append(link) }
        }
        return links
    }

    /// A link for a QR code that holds a web address and nothing else.
    private static func webLink(in code: BarcodeObservation, size: CGSize) async -> ImageLink? {
        let bounds = code.boundingBox.toImageCoordinates(size, origin: .upperLeft).intersection(CGRect(origin: .zero, size: size))
        guard let payload = code.payloadString, let url = await ImageLinks.webAddress(inCode: payload) else { return nil }
        return ImageLink(url: url, letters: [bounds])
    }
}

extension CGImage {
    /// A smoothly resized copy, or nil if it can't be drawn.
    func resized(width: Int, height: Int) -> CGImage? {
        guard width > 0, height > 0, let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.interpolationQuality = .high
        context.draw(self, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }

    /// Whether any pixel can be seen through.
    var hasSeeThroughPixels: Bool {
        switch alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast: return false
        default: break
        }
        let width = width, height = height
        var alpha = [UInt8](repeating: 0, count: width * height)
        return alpha.withUnsafeMutableBytes { raw in
            guard let mask = CGContext(data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                                       space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue)
            else { return false }
            mask.draw(self, in: CGRect(x: 0, y: 0, width: width, height: height))
            return raw.contains { $0 < 255 }
        }
    }

    /// A copy drawn onto white for the readers, or nil if no pixel can be seen through.
    func drawnOnWhite() -> CGImage? {
        guard hasSeeThroughPixels, let space = CGColorSpace(name: CGColorSpace.sRGB),
              let paper = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        let all = CGRect(x: 0, y: 0, width: width, height: height)
        paper.setFillColor(CGColor(gray: 1, alpha: 1))
        paper.fill(all)
        paper.draw(self, in: all)
        return paper.makeImage()
    }
}
