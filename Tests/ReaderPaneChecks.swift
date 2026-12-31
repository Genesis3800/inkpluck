import AppKit
import Carbon.HIToolbox
import SwiftUI

/// A picture drawn here together with the reading a perfect reader would make of it, so a check knows where every word is.
struct DrawnPicture: Sendable {
    let pixels: CGImage
    var reading: TextReading
    var pixelsPerPoint = 2.0

    /// The place of some text in the picture, in pixels from the top left.
    func place(of text: String) throws -> CGRect {
        for line in reading.lines {
            guard let range = line.text.range(of: text) else { continue }
            let start = line.text.distance(from: line.text.startIndex, to: range.lowerBound)
            return line.boxes[start..<start + text.count].reduce(CGRect.null) { $0.union($1) }
        }
        throw CheckFailure("The picture doesn't say \(text).")
    }
}

/// Draws text in points from the top left and notes where each letter went.
@MainActor
final class PictureDrawing {
    private let size: CGSize
    private let scale: CGFloat
    private let context: CGContext
    private var lines: [TextReading.Line] = []
    private var text = ""

    init(_ width: CGFloat, _ height: CGFloat, scale: CGFloat = 2, color: UInt32 = 0xffffff) throws {
        size = CGSize(width: width, height: height)
        self.scale = scale
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: Int(width * scale), height: Int(height * scale), bitsPerComponent: 8, bytesPerRow: 0,
                                      space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { throw CheckFailure("No drawing context.") }
        context.translateBy(x: 0, y: height * scale)
        context.scaleBy(x: scale, y: -scale)
        self.context = context
        fill(CGRect(origin: .zero, size: size), color)
    }

    func fill(_ rect: CGRect, _ color: UInt32) {
        context.setFillColor(NSColor(Color.hex(color)).cgColor)
        context.fill(rect)
    }

    /// One printed line. Its parts can stand apart, as the cells of a table row do.
    func line(_ parts: [(text: String, x: CGFloat)], y: CGFloat, size fontSize: CGFloat = 15, bold: Bool = false, color: UInt32 = 0x12303a,
              paragraph: Int? = nil) {
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
        let font = NSFont.systemFont(ofSize: fontSize, weight: bold ? .bold : .regular)
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor(Color.hex(color))]
        var boxes: [CGRect] = []
        for part in parts {
            if !boxes.isEmpty { boxes.append(.null) }
            (part.text as NSString).draw(at: CGPoint(x: part.x, y: y), withAttributes: attributes)
            func width(_ count: Int) -> CGFloat { (String(part.text.prefix(count)) as NSString).size(withAttributes: attributes).width }
            let height = font.ascender - font.descender
            boxes += part.text.enumerated().map { offset, character in
                character == " " ? .null : CGRect(x: (part.x + width(offset)) * scale, y: y * scale,
                                                  width: (width(offset + 1) - width(offset)) * scale, height: height * scale)
            }
        }
        NSGraphicsContext.restoreGraphicsState()
        let string = parts.map(\.text).joined(separator: " ")
        if !text.isEmpty { text += "\n" }
        let follows = paragraph != nil && lines.last?.paragraph == paragraph
        if follows { lines[lines.count - 1].wraps = true }
        lines.append(TextReading.Line(text: string, boxes: boxes, bounds: boxes.reduce(CGRect.null) { $0.union($1) },
                                      direction: CGVector(dx: 1, dy: 0), wraps: false, paragraph: paragraph ?? 1000 + lines.count,
                                      selectable: true, start: text.count))
        text += string
    }

    /// Text in the picture that the reader is to miss, as it can miss a 0 that stands alone.
    func unread(_ text: String, x: CGFloat, y: CGFloat, size fontSize: CGFloat = 15, color: UInt32 = 0x12303a) {
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
        (text as NSString).draw(at: CGPoint(x: x, y: y), withAttributes: [.font: NSFont.systemFont(ofSize: fontSize),
                                                                         .foregroundColor: NSColor(Color.hex(color))])
        NSGraphicsContext.restoreGraphicsState()
    }

    func finish(tables: [DocumentTable] = [], links: [ImageLink] = []) throws -> DrawnPicture {
        guard let pixels = context.makeImage() else { throw CheckFailure("No picture.") }
        let size = CGSize(width: pixels.width, height: pixels.height)
        return DrawnPicture(pixels: pixels, reading: TextReading(size: size, text: text, lines: lines, tables: tables, links: links),
                            pixelsPerPoint: scale)
    }
}

@MainActor
enum ReaderPictures {
    static let columns: [CGFloat] = [36, 153, 270, 449, 587, 724]
    static let trips = [["Departs", "Arrives", "Days", "Adult", "Bike"], ["07:10", "07:45", "Mon to Fri", "£9.40", "£2.00"],
                        ["09:30", "10:05", "Daily", "£9.40", "£2.00"], ["12:15", "12:50", "Daily", "£9.40", "£2.00"],
                        ["15:40", "16:15", "Daily", "£9.40", "£2.00"], ["18:20", "18:55", "Fri to Sun", "£11.20", "£2.00"]]

    /// The timetable on the design board: a heading, a table, and a note with a link.
    static func ferries() throws -> DrawnPicture {
        let drawing = try PictureDrawing(760, 470)
        drawing.fill(CGRect(x: 0, y: 0, width: 760, height: 96), 0x0d5560)
        drawing.line([("Harbour Ferries", 36)], y: 16, size: 30, bold: true, color: 0xffffff)
        drawing.line([("Old Quay to Skerry Island", 36)], y: 56, color: 0xffffff)
        drawing.line([("From 4 January 2027", 576)], y: 38, color: 0xffffff)
        let tops: [CGFloat] = [116, 150, 189, 228, 267, 306, 345]
        for (row, cells) in trips.enumerated() {
            drawing.fill(CGRect(x: 36, y: tops[row + 1] - (row == 0 ? 2 : 1), width: 688, height: row == 0 ? 2 : 1), row == 0 ? 0x0d5560 : 0xd7e3e5)
            drawing.line(cells.enumerated().map { ($0.element, columns[$0.offset] + 12) }, y: tops[row] + (row == 0 ? 8 : 10),
                         size: row == 0 ? 14 : 16, bold: row == 0)
        }
        drawing.line([("Boarding closes 5 minutes before departure. In strong winds, check the live", 48)], y: 364, paragraph: 1)
        drawing.line([("status page before you travel. harbourferries.example/status", 48)], y: 388, paragraph: 1)
        func scaled(_ rect: CGRect) -> CGRect { rect.applying(CGAffineTransform(scaleX: 2, y: 2)) }
        let bounds = CGRect(x: 36, y: 116, width: 688, height: 229)
        guard let table = DocumentTable(rows: trips, bounds: scaled(bounds),
                                        rowBounds: zip(tops, tops.dropFirst()).map { scaled(CGRect(x: 36, y: $0, width: 688, height: $1 - $0)) },
                                        columnBounds: zip(columns, columns.dropFirst()).map { scaled(CGRect(x: $0, y: 116, width: $1 - $0, height: 229)) })
        else { throw CheckFailure("No table.") }
        var picture = try drawing.finish(tables: [table])
        guard let url = URL(string: "https://harbourferries.example/status"),
              let link = ImageLink(url: url, letters: [try picture.place(of: "harbourferries.example/status")]) else { throw CheckFailure("No link.") }
        picture.reading.links = [link]
        return picture
    }

    static let seedColumns: [CGFloat] = [36, 216, 356, 520]
    static let seedTops: [CGFloat] = [48, 80, 112, 144, 176, 208, 240]

    /// A table of counts whose reading lacks the 0 of carrots and the 3 of fennel, as macOS's reader can leave out a digit that
    /// stands alone. Dill has no count, a long note runs over two empty cells, and fennel's price is only a dash. The reader
    /// places the cells a little to the right of and below the lines drawn between them.
    static func seeds() throws -> DrawnPicture {
        let drawing = try PictureDrawing(560, 270)
        drawing.line([("Seeds in stock", 36)], y: 12, size: 18, bold: true)
        let columns = seedColumns, tops = seedTops
        for top in tops { drawing.fill(CGRect(x: columns[0], y: top, width: columns[3] - columns[0], height: 1), 0x9aa9ad) }
        for x in columns {
            drawing.fill(CGRect(x: x, y: tops[0], width: 1, height: tops[4] - tops[0]), 0x9aa9ad)
            drawing.fill(CGRect(x: x, y: tops[5], width: 1, height: tops[6] - tops[5]), 0x9aa9ad)
        }
        drawing.fill(CGRect(x: columns[0], y: tops[4], width: 1, height: tops[5] - tops[4]), 0x9aa9ad)
        drawing.fill(CGRect(x: columns[3], y: tops[4], width: 1, height: tops[5] - tops[4]), 0x9aa9ad)
        func at(_ column: Int) -> CGFloat { columns[column] + 12 }
        drawing.line([("Seed", at(0)), ("Packets", at(1)), ("Price", at(2))], y: tops[0] + 8, size: 14, bold: true)
        drawing.line([("Basil", at(0)), ("4", at(1)), ("$3", at(2))], y: tops[1] + 7)
        drawing.line([("Carrot", at(0)), ("$5", at(2))], y: tops[2] + 7)
        drawing.unread("0", x: at(1), y: tops[2] + 7)
        drawing.line([("Dill", at(0)), ("$2", at(2))], y: tops[3] + 7)
        drawing.line([("Sown along the north bed of the garden in early spring", at(0))], y: tops[4] + 7)
        drawing.line([("Fennel", at(0))], y: tops[5] + 7)
        drawing.unread("3", x: at(1), y: tops[5] + 7)
        drawing.unread("–", x: at(2), y: tops[5] + 7)
        let rows = [["Seed", "Packets", "Price"], ["Basil", "4", "$3"], ["Carrot", "", "$5"], ["Dill", "", "$2"],
                    ["Sown along the north bed of the garden in early spring", "", ""], ["Fennel", "", ""]]
        func placed(_ rect: CGRect) -> CGRect { rect.offsetBy(dx: 5, dy: 3).applying(CGAffineTransform(scaleX: 2, y: 2)) }
        let bounds = CGRect(x: columns[0], y: tops[0], width: columns[3] - columns[0], height: tops[6] - tops[0])
        guard let table = DocumentTable(rows: rows, bounds: placed(bounds),
                                        rowBounds: zip(tops, tops.dropFirst()).map { placed(CGRect(x: bounds.minX, y: $0, width: bounds.width, height: $1 - $0)) },
                                        columnBounds: zip(columns, columns.dropFirst()).map { placed(CGRect(x: $0, y: bounds.minY, width: $1 - $0, height: bounds.height)) })
        else { throw CheckFailure("No table.") }
        return try drawing.finish(tables: [table])
    }

    /// A long page with one paragraph after another, far too tall for the pane.
    static func article() throws -> DrawnPicture {
        let drawing = try PictureDrawing(640, 1720, color: 0xfffdf8)
        drawing.line([("A day at the pottery by", 64)], y: 56, size: 42, bold: true, color: 0x24211c, paragraph: 0)
        drawing.line([("the canal", 64)], y: 106, size: 42, bold: true, color: 0x24211c, paragraph: 0)
        drawing.fill(CGRect(x: 64, y: 176, width: 512, height: 260), 0xf4c79a)
        for index in 0..<40 {
            drawing.line([("Hello Maya, thank you for the revised floor plan. The larger", 64)], y: 470 + CGFloat(index) * 30, size: 18,
                         color: 0x24211c, paragraph: 1 + index / 5)
        }
        return try drawing.finish()
    }

    static func booking() throws -> DrawnPicture {
        let drawing = try PictureDrawing(260, 104, color: 0xeaf3ee)
        drawing.line([("Table for 6", 18)], y: 14, size: 20, bold: true, color: 0x163326)
        drawing.line([("Friday 18 December at 19:30", 18)], y: 42, size: 16, color: 0x163326)
        drawing.line([("Reference 88213", 18)], y: 66, size: 16, color: 0x163326)
        return try drawing.finish()
    }

    /// A picture without words.
    static func hills() throws -> DrawnPicture {
        let drawing = try PictureDrawing(640, 480, color: 0xf4c79a)
        drawing.fill(CGRect(x: 0, y: 300, width: 640, height: 180), 0x6e3a3a)
        return try drawing.finish()
    }
}

/// The reader pane in a window far off the screen, or all of the clipboard window, with pictures that have been read before.
@MainActor
final class ReaderStage {
    let board = NSPasteboard.forChecks()
    let reader: PanelModel
    let model: ClipboardModel
    let panel: NSPanel
    let host: NSHostingView<AnyView>
    /// Keys that nothing in the window has used, which would sound the alert.
    let unusedKeys = KeyCounter()
    let readings = HeldReader<TextReading>()
    let clock = ManualReadingClock()
    private(set) var ids: [UUID] = []
    private let preparation = PreparationStandIn(remembered: ReadingStage.build)

    /// A picture whose reading is missing waits for `readings`. With a layout, this is all of the clipboard window.
    init(_ directory: URL, _ pictures: [DrawnPicture], from source: CopySource? = nil, unread: Set<Int> = [], liveText: String? = nil, width: CGFloat = PanelMetrics.readerPaneWidth,
         layout: PanelLayout? = nil) async throws {
        let store = HistoryStore(directory: directory)
        for (index, picture) in pictures.enumerated() {
            guard let entry = try await store.capture(picture.pixels, at: Date().addingTimeInterval(Double(index - pictures.count)), promoteExisting: true,
                                                      automaticClipboard: nil, submittedAt: .now, pixelsPerPoint: picture.pixelsPerPoint,
                                                      source: source)?.entry else { throw CheckFailure("Could not save a picture.") }
            _ = try store.saveTranscript(picture.reading.text, for: entry.id)
            if !unread.contains(index) { _ = try store.saveReading(picture.reading, for: entry.id) }
            ids.append(entry.id)
        }
        let readings = readings
        var backup: (@Sendable (CGImage) async throws -> String)?
        if let liveText { backup = { _ in liveText } }
        reader = PanelModel(pasteboard: board, historyStore: store,
                            readers: TextReaders(document: { try await readings.read($0) }, liveText: backup, clock: clock), preparation: preparation.steps)
        let preferences = Preferences(defaults: MemoryDefaults())
        preferences.startsWithNewestPicture = false
        model = ClipboardModel(reader: reader, clips: ClipHistory(store: ClipStore(directory: directory.appending(path: "clips"))),
                               preferences: preferences, pasteboard: board, clock: clock)
        let view: AnyView
        if let layout {
            panel = ClipboardPanel(model: model)
            panel.setFrame(layout.window, display: false)
            view = AnyView(ClipboardView(model: model, layout: layout))
        } else {
            panel = GestureTestPanel(contentRect: CGRect(x: -16000, y: -16000, width: width, height: PanelMetrics.height),
                                     styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            panel.isReleasedWhenClosed = false
            view = AnyView(ReaderPane(model: model))
        }
        host = NSHostingView(rootView: AnyView(view.environment(\.accessibilityEnabled, true)))
        host.sizingOptions = []
        panel.contentView = host
        panel.nextResponder = unusedKeys
        panel.orderBack(nil)
        model.opened()
        try await waitUntil("history") { reader.historySettingsReady && reader.historyEntries.count == pictures.count }
    }

    /// Opens a picture as a click on its row does.
    func open(_ index: Int) async throws {
        model.click(ids[index])
        try await waitUntil("picture \(index)") { reader.activeHistoryID == ids[index] && reader.result != nil && canvas != nil }
        try await settle()
    }

    func settle(_ seconds: Double = 0.15) async throws {
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .seconds(seconds))
        host.layoutSubtreeIfNeeded()
    }

    var scroll: SelectionScrollView? { descendant(of: host) { _ in true } }
    var canvas: FragmentSelectionView? { scroll?.fragments }
    var box: NSTextView? { copyPreview(in: host) }

    /// A point of the picture in window coordinates.
    private func place(_ pixel: CGPoint) throws -> CGPoint {
        guard let canvas else { throw CheckFailure("No picture.") }
        return canvas.convert(canvas.region(for: CGRect(origin: pixel, size: .zero), image: canvas.imageRect).origin, to: nil)
    }

    func drag(from start: CGPoint, to end: CGPoint, _ modifiers: NSEvent.ModifierFlags = []) async throws {
        let middle = CGPoint(x: (start.x + end.x) / 2, y: (start.y + end.y) / 2)
        for (type, point) in [(NSEvent.EventType.leftMouseDown, start), (.leftMouseDragged, middle), (.leftMouseDragged, end), (.leftMouseUp, end)] {
            guard let event = NSEvent.mouseEvent(with: type, location: try place(point), modifierFlags: modifiers,
                                                 timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber, context: nil,
                                                 eventNumber: 0, clickCount: 1, pressure: 1) else { throw CheckFailure("No mouse event.") }
            panel.sendEvent(event)
        }
        try await settle(0.05)
    }

    func click(_ point: CGPoint) async throws { try await drag(from: point, to: point) }

    private func event(_ code: Int, _ characters: String, _ modifiers: NSEvent.ModifierFlags, isRepeat: Bool = false) throws -> NSEvent {
        guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
                                           timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber, context: nil,
                                           characters: characters, charactersIgnoringModifiers: characters, isARepeat: isRepeat,
                                           keyCode: UInt16(code)) else { throw CheckFailure("No key event.") }
        return event
    }

    func key(_ code: Int, _ modifiers: NSEvent.ModifierFlags = [], _ characters: String = "", isRepeat: Bool = false) async throws {
        panel.sendEvent(try event(code, characters, modifiers, isRepeat: isRepeat))
        try await settle(0.03)
    }

    /// Whether anything in the pane took the shortcut.
    func command(_ character: String, _ code: Int) async throws -> Bool {
        let handled = panel.performKeyEquivalent(with: try event(code, character, .command))
        try await settle(0.03)
        return handled
    }

    /// Whether some text can be read in the pane, as VoiceOver finds it.
    func says(_ text: String) -> Bool {
        host.layoutSubtreeIfNeeded()
        func search(_ element: AnyObject) -> Bool {
            if element.accessibilityLabel?() == text { return true }
            // Other elements can hold a number, which isn't a string.
            if element.accessibilityRole?() == .staticText {
                let value: String? = element.accessibilityValue?()
                if value == text { return true }
            }
            return (element.accessibilityChildren?() ?? []).contains { search($0 as AnyObject) }
        }
        return search(host)
    }

    func button(_ id: String) -> AnyObject? {
        host.layoutSubtreeIfNeeded()
        return accessibilityButton(id, in: host)
    }

    func press(_ id: String) async throws {
        try await pressButton(id, in: host)
        try await settle(0.05)
    }

    /// The main buttons that are filled with the accent colour.
    func filledButtons() throws -> [String] {
        host.layoutSubtreeIfNeeded()
        guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { throw CheckFailure("The pane did not render.") }
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let scale = CGFloat(bitmap.pixelsWide) / host.bounds.width
        return ["copyShown", "copyAllText", "copySelection", "copyTable"].filter { id in
            guard let frame = button(id)?.accessibilityFrame?() else { return false }
            // Just inside the left end, where there is never a letter.
            let point = CGPoint(x: frame.minX - panel.frame.minX + 6, y: panel.frame.maxY - frame.midY)
            guard let color = bitmap.colorAt(x: Int(point.x * scale), y: Int(point.y * scale))?.usingColorSpace(.sRGB) else { return false }
            return color.alphaComponent > 0.9 && color.saturationComponent > 0.5
        }
    }

    func finish() async {
        panel.orderOut(nil)
        model.closed()
        readings.releaseAll()
        preparation.releaseAll()
        await reader.finishHistory()
        board.releaseGlobally()
    }
}

/// Comes after the window, in the place where AppKit would sound the alert.
final class KeyCounter: NSResponder {
    private(set) var count = 0
    override func keyDown(with event: NSEvent) { count += 1 }
}

@MainActor
enum ReaderPaneChecks {
    static func run(directory: URL) async throws {
        try checkHeaderWords()
        try await checkSearchPlaces()
        try await checkDrags(directory.appending(path: "drags"))
        try await checkTools(directory.appending(path: "tools"))
        try await checkKeyboard(directory.appending(path: "keyboard"))
        try await checkCellKeys(directory.appending(path: "cells"))
        try await checkUnreadCells(directory.appending(path: "unread"))
        try await checkTextBox(directory.appending(path: "box"))
        try await checkSizes(directory.appending(path: "sizes"))
        try await checkStates(directory.appending(path: "states"))
        try await checkWidths(directory.appending(path: "widths"))
        try await checkVoiceOver(directory.appending(path: "voiceover"))
    }

    private static func center(_ rect: CGRect) -> CGPoint { CGPoint(x: rect.midX, y: rect.midY) }
    private static func start(_ rect: CGRect) -> CGPoint { CGPoint(x: rect.minX + 1, y: rect.midY) }
    private static func end(_ rect: CGRect) -> CGPoint { CGPoint(x: rect.maxX - 1, y: rect.midY) }

    // MARK: Header

    private static func checkHeaderWords() throws {
        let now = Date()
        guard let yesterday = Calendar.current.date(byAdding: .day, value: -1, to: now),
              let earlier = Calendar.current.date(byAdding: .day, value: -9, to: now) else { throw CheckFailure("No dates.") }
        try check(ReaderHeader.time(of: now) == now.formatted(date: .omitted, time: .shortened) && ReaderHeader.time(of: yesterday) == "Yesterday" &&
                  ReaderHeader.time(of: earlier) == earlier.formatted(date: .abbreviated, time: .omitted),
                  "The header says when a picture was copied: the time today, then Yesterday, then the date")
        let picture = try ReaderPictures.booking().pixels
        try check(ReaderHeader.isScreenshot(picture, pixelsPerPoint: 2) && !ReaderHeader.isScreenshot(picture, pixelsPerPoint: 1),
                  "A Retina capture is called a screenshot, and another small picture an image")
        if let screen = NSScreen.main {
            let full = try PictureDrawing(screen.frame.width * screen.backingScaleFactor, screen.frame.height * screen.backingScaleFactor, scale: 1).finish()
            try check(ReaderHeader.isScreenshot(full.pixels, pixelsPerPoint: 1), "A picture as large as the whole screen is called a screenshot")
        }
    }

    // MARK: Search

    private static func checkSearchPlaces() async throws {
        let picture = try ReaderPictures.ferries()
        let map = FragmentMap(picture.reading)
        let found = await map.places(of: "  FERRIES ", in: picture.reading.text)
        let title = try picture.place(of: "Ferries"), link = try picture.place(of: "ferries.example")
        try check(found.count == 2 && found[0] == title && found[1].minX == link.minX && found[1].width < link.width,
                  "A search marks each match in the picture, in any case and inside a longer word")
        let across = await map.places(of: "the live status", in: picture.reading.text)
        try check(across == [try picture.place(of: "the live"), try picture.place(of: "status")],
                  "A match that runs over a line break is marked on both lines")
        let none = await map.places(of: "kiln", in: picture.reading.text)
        try check(none.isEmpty, "A search that doesn't match marks nothing")

        let drawing = try PictureDrawing(400, 60)
        drawing.line([("Cafe\u{301} au lait", 20)], y: 20)
        let cafe = try drawing.finish()
        let accented = await FragmentMap(cafe.reading).places(of: "caf\u{e9}", in: cafe.reading.text)
        let plain = await FragmentMap(cafe.reading).places(of: "cafe", in: cafe.reading.text)
        try check(accented.count == 1 && plain.isEmpty, "An accent matches however it is written, as in the search index")

        // The document reader joins a word that was divided at the end of a line.
        let divided = try PictureDrawing(400, 80)
        divided.line([("The next depar-", 20)], y: 10)
        divided.line([("ture is at noon", 20)], y: 40)
        var reading = try divided.finish().reading
        reading.text = "The next departure is at noon"
        reading.lines[0].dropsHyphen = true
        reading.lines[1].start = 14
        let joined = await FragmentMap(reading).places(of: "departure", in: reading.text)
        try check(joined.count == 2, "A word divided at the end of a line is marked in both places")
    }

    // MARK: Drags

    private static func checkDrags(_ directory: URL) async throws {
        let picture = try ReaderPictures.ferries()
        let stage = try await ReaderStage(directory, [picture])
        let reader = stage.reader
        try await stage.open(0)
        guard let table = reader.tables.first else { throw CheckFailure("No table.") }
        func cell(_ row: Int, _ column: Int) -> CGPoint { center(table.bounds(rows: row...row, columns: column...column)) }

        try await stage.drag(from: start(try picture.place(of: "Boarding")), to: end(try picture.place(of: "departure.")))
        try check(reader.selectionText == "Boarding closes 5 minutes before departure." && reader.picked == .words, "A drag over words selects them")
        try check(stage.model.hasUncopiedWork, "Selected words keep the pane on their picture until they are copied")

        // On the letters of one cell and into the next row and column.
        try await stage.drag(from: center(try picture.place(of: "Departs")), to: cell(3, 2))
        try check(reader.isSelectingCells && reader.previewRowIndices == [0, 1, 2, 3] && reader.previewColumnIndices == [0, 1, 2],
                  "A drag across table cells selects the cells by itself, also when it starts on a word")
        try await stage.drag(from: cell(4, 0), to: cell(5, 0), .command)
        try check(reader.previewRowIndices == [0, 1, 2, 3] && reader.notice != nil, "⌘-drag over other columns keeps the cells and says why")
        try await stage.drag(from: cell(5, 0), to: cell(5, 2), .command)
        try check(reader.previewRowIndices == [0, 1, 2, 3, 5], "⌘-drag over the same columns adds a row")

        try await stage.drag(from: start(try picture.place(of: "Old Quay")), to: end(try picture.place(of: "Old Quay")))
        try check(!reader.isSelectingCells && reader.selectionText == "Old Quay", "A drag over words beside the table goes back to words")
        let sunday = try picture.place(of: "Fri to Sun")
        try await stage.drag(from: start(sunday), to: end(sunday), .command)
        try check(reader.fragments.map(\.text) == ["Old Quay", "Fri to Sun"], "⌘-drag inside one cell adds its words to the selected words")
        try await stage.drag(from: start(sunday), to: cell(5, 4), .command)
        try check(!reader.isSelectingCells && reader.fragments.count > 1, "While words are selected, ⌘-drag across cells adds words")

        try await stage.drag(from: cell(1, 1), to: cell(2, 2))
        try check(reader.isSelectingCells && reader.previewRowIndices == [1, 2], "A plain drag across cells replaces the words with cells")
        let monday = try picture.place(of: "Mon to Fri")
        try await stage.drag(from: start(monday), to: end(monday))
        try check(!reader.isSelectingCells && reader.selectionText == "Mon to Fri", "A drag inside one cell selects its words, also after cells")
        try await stage.press("selectTable")
        try check(reader.isSelectingCells && reader.previewRowIndices == [1, 2], "The switch brings back the cells selected before")
        try await stage.click(cell(3, 3))
        try check(reader.isSelectingCells && reader.previewRowIndices == [3] && reader.previewColumnIndices == [3],
                  "While cells are selected, a click selects one cell")
        try await stage.click(center(try picture.place(of: "Skerry")))
        try check(!reader.isSelectingCells && reader.selectionText == "Skerry", "A click on a word beside the table selects that word")
        await stage.finish()

        let again = try await ReaderStage(directory.appending(path: "switch"), [picture])
        try await again.open(0)
        try await again.press("selectTable")
        try check(again.reader.previewRowIndices == Array(0...5) && again.reader.previewColumnIndices == Array(0...4),
                  "Chosen by hand with nothing selected, Table selects the whole table")
        try await again.press("selectWords")
        try check(!again.reader.isSelectingCells && again.reader.picked == .nothing, "Words goes back to words")
        await again.finish()
    }

    // MARK: Tools

    private static func checkTools(_ directory: URL) async throws {
        let picture = try ReaderPictures.ferries()
        let stage = try await ReaderStage(directory, [picture])
        let reader = stage.reader
        try await stage.open(0)
        try check(stage.says("Drag over words or cells in the picture") && (try stage.filledButtons()) == ["copyShown"] &&
                  stage.button("clearAllFragments") == nil, "With nothing selected, only Copy Image is filled")
        try await stage.press("copyAllText")
        try check(stage.board.string(forType: .string) == picture.reading.text && stage.says("Copied") &&
                  !stage.says("Copied all text."), "Copy All Text copies all of it, and only its button says so")
        try await waitUntil("the button's own name again") { stage.says("Copy All Text") }

        let first = try picture.place(of: "Boarding"), last = try picture.place(of: "travel.")
        try await stage.drag(from: start(first), to: end(last))
        try check(stage.says("Hold ⌘ and drag to add more") && (try stage.filledButtons()) == ["copySelection"],
                  "With words selected, only Copy Selection is filled")
        let wrapped = reader.selectionText
        try await stage.press("joinWrappedLines")
        try check(wrapped.contains("live\nstatus") && reader.selectionText.contains("live status"), "Join Wrapped Lines joins the sentence")
        try await stage.press("undoJoinWrappedLines")
        try check(reader.selectionText == wrapped, "Its Undo restores the line break")
        try await stage.press("copySelection")
        try check(stage.board.string(forType: .string) == wrapped && !stage.model.hasUncopiedWork,
                  "Copy Selection copies the words and lets the pane follow the pointer again")
        try check(stage.says("Copied") && !stage.says("Copied selection."), "Its button says Copied, and nothing else does")
        try await stage.press("clearAllFragments")
        try check(reader.picked == .nothing && stage.box?.string == picture.reading.text, "Clear goes back to all of the text")
        try await stage.press("undoClearFragments")
        try check(reader.selectionText == wrapped, "Its Undo brings the words back")

        reader.selectCells(tableID: reader.tables[0].id, rows: 0...1, columns: 0...1, additive: false)
        try await stage.settle()
        let size: String? = stage.button("chooseTableCells")?.accessibilityValue?()
        try check(size == "2 rows, 2 columns" && (try stage.filledButtons()) == ["copyTable"] && !hasCheckbox(stage),
                  "With cells selected, only Copy Table is filled, and the selected headings need no Include headers")
        reader.selectCells(tableID: reader.tables[0].id, rows: 2...3, columns: 0...1, additive: false)
        try await stage.settle()
        try check(hasCheckbox(stage), "Include headers is offered when the headings aren't selected")
        reader.setIncludesTableHeaders(true)
        try await stage.press("copyTable")
        try check(stage.board.string(forType: .tabularText) == "Departs\tArrives\n09:30\t10:05\n12:15\t12:50", "Copy Table copies the cells with their headings")

        try await stage.press("selectWords")
        reader.clearAllFragments()
        guard let link = reader.links.first else { throw CheckFailure("No link.") }
        _ = reader.copyLink(link)
        try await stage.settle()
        try check(stage.says("Copied link.") && !stage.says("Drag over words or cells in the picture") && stage.says("Copy All Text"),
                  "A copied link is said in the hint's place")

        let quay = try picture.place(of: "Old Quay")
        try await stage.drag(from: start(quay), to: end(quay))
        try await stage.press("toggleTranscript")
        func transcript() -> NSTextView? { descendant(of: stage.host) { $0.accessibilityLabel() == "Extracted text" } }
        try check(transcript()?.string == picture.reading.text && stage.canvas == nil, "Show Transcript shows all of the text in place of the picture")
        transcript()?.setSelectedRange(NSRange(location: 0, length: 7))
        try await stage.settle()
        try check(reader.selectionText == "Harbour" && (try stage.filledButtons()) == ["copySelection"], "Text can be selected there too")
        try check(stage.model.readerHasKeyboard && stage.panel.firstResponder === transcript(), "The keyboard goes from the picture to its text")
        try await stage.key(kVK_Tab)
        try check(!stage.model.readerHasKeyboard && stage.panel.firstResponder !== transcript(), "Tab gives it back there too")
        try await stage.press("toggleTranscript")
        try check(stage.canvas?.highlights.count == 1 && reader.selectionText == "Old Quay", "Back on the picture, its own selection is there again")
        reader.clearAllFragments()

        stage.model.query = "ferries"
        try await waitUntil("marks on the matches") { stage.host.layoutSubtreeIfNeeded(); return stage.canvas?.matches.count == 2 }
        stage.model.query = ""
        try await waitUntil("no marks") { stage.host.layoutSubtreeIfNeeded(); return stage.canvas?.matches.isEmpty == true }
        try check(true, "The words of a search are marked in the picture for as long as the search lasts")
        await stage.finish()
    }

    private static func hasCheckbox(_ stage: ReaderStage) -> Bool { stage.says("Include headers") }

    // MARK: Keyboard

    private static func checkKeyboard(_ directory: URL) async throws {
        let picture = try ReaderPictures.ferries()
        let stage = try await ReaderStage(directory, [picture])
        let reader = stage.reader, model = stage.model
        var closed = 0
        model.closeWindow = { closed += 1 }
        try await stage.open(0)
        try check(model.press(.tab) && model.readerHasKeyboard, "Tab goes into the picture")
        try await stage.settle()
        try check(stage.panel.firstResponder === stage.canvas && stage.says("⇧ and arrows select, ↩ copies"), "The picture has the keyboard and says how to use it")
        func place() -> String? { stage.canvas?.wordPlace.map { stage.canvas?.words[$0.spot].text ?? "" } }
        try await stage.key(kVK_RightArrow)
        let first = place()
        try await stage.key(kVK_RightArrow)
        let second = place()
        try await stage.key(kVK_DownArrow)
        let below = place()
        try await stage.key(kVK_UpArrow)
        try check(first == "Harbour" && second == "Ferries" && below == "Island" && place() == "Ferries" && reader.picked == .nothing,
                  "The arrow keys go from word to word and from row to row without selecting")
        try await stage.key(kVK_RightArrow, .shift)
        try check(reader.selectionText == "Ferries", "The first arrow key with Shift selects the word itself")
        try await stage.key(kVK_RightArrow, .shift)
        try await stage.key(kVK_RightArrow, .shift)
        try check(reader.selectionText == "Ferries\nOld Quay", "The next ones add the words after it")
        try await stage.key(kVK_LeftArrow, .shift)
        try await stage.key(kVK_LeftArrow, .shift)
        try await stage.key(kVK_LeftArrow, .shift)
        try check(reader.selectionText == "Harbour Ferries", "Going back past the first word selects the other way")
        try await stage.key(kVK_Escape)
        try check(reader.picked == .nothing && model.pane == .reader && model.readerHasKeyboard, "Esc first clears the selection")
        try await stage.key(kVK_Tab)
        try check(!model.readerHasKeyboard && stage.panel.firstResponder !== stage.canvas, "Tab gives the keyboard back")

        try await stage.click(CGPoint(x: 1400, y: 900))
        try check(model.readerHasKeyboard && stage.panel.firstResponder === stage.canvas && !stage.says("⇧ and arrows select, ↩ copies"),
                  "A click in the picture gives it the keyboard too, without the ring")
        let words = try picture.place(of: "Skerry Island")
        try await stage.drag(from: start(words), to: end(words))
        try await stage.key(kVK_RightArrow, .shift)
        try check(reader.selectionText == "Skerry Island\nFrom", "Shift with an arrow key carries on from what the pointer selected")
        try await stage.key(kVK_Delete)
        try check(reader.picked == .nothing, "Delete removes the newest selection")
        let undone = try await stage.command("z", kVK_ANSI_Z)
        try check(undone && reader.selectionText == "Skerry Island\nFrom", "⌘Z brings it back")
        let copied = try await stage.command("c", kVK_ANSI_C)
        try check(copied && stage.board.string(forType: .string) == "Skerry Island\nFrom" && closed == 0, "⌘C copies the selection and stays open")
        reader.clearAllFragments()
        try await stage.settle()
        try await stage.key(kVK_LeftArrow)
        try await stage.key(kVK_Return)
        try check(stage.board.string(forType: .string) == "Island" && reader.notice == "Copied selection.",
                  "Return copies the word the arrow keys are at when nothing is selected")
        try await stage.clock.pass(ClipboardModel.rowFeedback)
        try check(closed == 1, "Then the window closes")
        await stage.finish()
    }

    private static func checkCellKeys(_ directory: URL) async throws {
        let stage = try await ReaderStage(directory, [try ReaderPictures.ferries()])
        let reader = stage.reader
        try await stage.open(0)
        reader.selectTable()
        _ = stage.model.press(.tab)
        try await stage.settle()
        func place() -> [Int]? { stage.canvas?.cellPlace.map { [$0.spot.row, $0.spot.column] } }
        try await stage.key(kVK_RightArrow)
        let first = place()
        try await stage.key(kVK_RightArrow)
        try await stage.key(kVK_DownArrow)
        try check(first == [0, 0] && place() == [1, 1] && reader.previewRowIndices.count == 6, "While cells are selected, the arrow keys go from cell to cell")
        try await stage.key(kVK_RightArrow, .shift)
        try check(reader.previewRowIndices == [1] && reader.previewColumnIndices == [1], "The first arrow key with Shift selects that cell")
        try await stage.key(kVK_RightArrow, .shift)
        try await stage.key(kVK_DownArrow, .shift)
        try check(reader.previewRowIndices == [1, 2] && reader.previewColumnIndices == [1, 2], "The next ones make the block larger")
        for _ in 0..<9 { try await stage.key(kVK_DownArrow, .shift) }
        try check(reader.previewRowIndices == [1, 2, 3, 4, 5], "The block stops at the table's edge")
        try await stage.key(kVK_Return)
        try check(stage.board.string(forType: .string)?.hasPrefix("07:45\tMon to Fri\n") == true, "Return copies the cells")
        await stage.finish()
    }

    // MARK: Cells that weren't read

    /// Which of the shown fields of Copy Table's grid say Not read, counted from the left. SwiftUI keeps hidden copies of rows
    /// that were shown before.
    static func unreadColumns(in host: NSView) -> [Int] {
        host.layoutSubtreeIfNeeded()
        func fields(_ view: NSView) -> [NSTextField] { (view as? NSTextField).map { [$0] } ?? view.subviews.flatMap(fields) }
        let shown = fields(host).filter { $0.isEditable && !$0.isHiddenOrHasHiddenAncestor }
            .sorted { $0.convert($0.bounds, to: nil).minX < $1.convert($1.bounds, to: nil).minX }
        return shown.indices.filter { shown[$0].placeholderString == "Not read" }
    }

    /// The reader can leave a cell empty although the picture shows a digit there. Such a cell is marked in the picture and in
    /// Copy Table's grid, so the digit can be typed. Nothing is copied for it until then.
    private static func checkUnreadCells(_ directory: URL) async throws {
        let picture = try ReaderPictures.seeds()
        let stage = try await ReaderStage(directory, [picture])
        let reader = stage.reader, board = stage.board
        try await stage.open(0)
        guard let table = reader.tables.first else { throw CheckFailure("No table.") }
        // The marks are worked out once the reading is shown.
        reader.selectCells(tableID: table.id, rows: 2...2, columns: 0...2, additive: false)
        let deadline = ContinuousClock.now + .seconds(10)
        while unreadColumns(in: stage.host).isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        var unread: [[Int]] = [], voiced: [[Int]] = []
        for row in table.rows.indices {
            reader.selectCells(tableID: table.id, rows: row...row, columns: 0...2, additive: false)
            try await stage.settle()
            unread += unreadColumns(in: stage.host).map { [row, $0] }
            voiced += (0...2).filter { stage.says("Row \(row + 1), column \($0 + 1), not read") }.map { [row, $0] }
        }
        let lost = [[2, 1], [5, 1]]
        try check(unread == lost && voiced == lost,
                  "Copy Table's grid says Not read in the two cells whose digit the reader left out, to VoiceOver too, but not in an empty cell, " +
                  "in cells a long note runs over, or where there is only a dash" + (unread == lost && voiced == lost ? "" : ", not \(unread) and \(voiced)"))
        reader.selectCells(tableID: table.id, rows: 2...2, columns: 0...2, additive: false)
        try await stage.press("copyTable")
        try check(board.string(forType: .tabularText) == "Carrot\t\t$5", "Copy Table leaves a cell that wasn't read empty")
        reader.selectCells(tableID: table.id, rows: 2...2, columns: 1...1, additive: false)
        try await stage.settle()
        guard let field: NSTextField = descendant(of: stage.host, matching: { $0.isEditable && $0.placeholderString == "Not read" }),
              stage.panel.makeFirstResponder(field), let editor = field.currentEditor() as? NSTextView else { throw CheckFailure("No cell to type in.") }
        try await stage.settle()
        editor.insertText("0", replacementRange: NSRange(location: 0, length: 0))
        editor.setSelectedRange(NSRange(location: 1, length: 0))
        let copied = try await stage.command("c", kVK_ANSI_C)
        try await stage.settle()
        try check(copied && board.string(forType: .string) == "0" && unreadColumns(in: stage.host).isEmpty && !stage.says("Row 3, column 2, not read"),
                  "What is typed into it is copied, and then it no longer says Not read")
        stage.panel.makeFirstResponder(nil)

        // In the picture, a dashed line inside each cell that wasn't read, while cells are chosen.
        _ = reader.removeNewestSelection()
        try await stage.settle()
        guard let canvas = stage.canvas, let bitmap = canvas.bitmapImageRepForCachingDisplay(in: canvas.bounds) else { throw CheckFailure("No picture.") }
        canvas.cacheDisplay(in: canvas.bounds, to: bitmap)
        let scale = CGFloat(bitmap.pixelsWide) / max(1, canvas.bounds.width)
        func marked(_ row: Int, _ column: Int) -> Bool {
            let place = canvas.region(for: table.bounds(rows: row...row, columns: column...column), image: canvas.imageRect).insetBy(dx: 1, dy: 1)
            var blue = 0
            for y in stride(from: Int(place.minY * scale), to: Int(place.maxY * scale), by: 2) {
                for x in stride(from: Int(place.minX * scale), to: Int(place.maxX * scale), by: 2) {
                    guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB), color.alphaComponent > 0.8 else { continue }
                    if color.blueComponent > 0.8, color.redComponent < 0.45, color.greenComponent < 0.6 { blue += 1 }
                }
            }
            return blue > 20
        }
        let lines = table.rows.indices.flatMap { row in (0...2).filter { marked(row, $0) }.map { [row, $0] } }
        try check(lines == lost, "In the picture, a dashed line marks the cells that weren't read, and no other cell" + (lines == lost ? "" : ", not \(lines)"))

        let said = Announced()
        canvas.announce = { said.messages.append($0) }
        reader.selectTable()
        _ = stage.model.press(.tab)
        try await stage.settle()
        for key in [kVK_RightArrow, kVK_RightArrow, kVK_DownArrow, kVK_DownArrow, kVK_DownArrow] { try await stage.key(key) }
        try check(said.messages.suffix(2) == ["Not read, row 3, column 2", "Empty, row 4, column 2"],
                  "The arrow keys say that a cell wasn't read, and that an empty one is empty" +
                  (said.messages.suffix(2) == ["Not read, row 3, column 2", "Empty, row 4, column 2"] ? "" : ", not \(said.messages)"))
        await stage.finish()
    }

    private final class Announced {
        var messages: [String] = []
    }

    // MARK: The text box

    private static func checkTextBox(_ directory: URL) async throws {
        let picture = try ReaderPictures.ferries()
        let stage = try await ReaderStage(directory, [picture])
        let reader = stage.reader, board = stage.board
        try await stage.open(0)
        guard let box = stage.box else { throw CheckFailure("No text box.") }
        try check(box.string == picture.reading.text && box.isSelectable && !box.isEditable, "The box shows all of the text to select from, not to change")
        box.setSelectedRange(NSRange(location: 8, length: 7))
        let elsewhere = try await stage.command("c", kVK_ANSI_C)
        try check(!elsewhere && board.string(forType: .string) == nil, "While the box doesn't have the keyboard, it leaves ⌘C to the window")
        stage.panel.makeFirstResponder(box)
        let part = try await stage.command("c", kVK_ANSI_C)
        try check(part && board.string(forType: .string) == "Ferries", "⌘C copies the text selected in the box")
        box.setSelectedRange(NSRange(location: 0, length: 0))
        _ = try await stage.command("c", kVK_ANSI_C)
        try check(board.string(forType: .string) == picture.reading.text, "⌘C with nothing selected in it copies all of the text")
        box.insertText("x", replacementRange: NSRange(location: 0, length: 0))
        try check(box.string == picture.reading.text && reader.picked == .nothing, "Typing in it changes nothing")
        let passedOn = stage.unusedKeys.count
        try await stage.key(kVK_ANSI_H)
        try check(stage.panel.firstResponder === box && stage.unusedKeys.count == passedOn + 1, "It leaves what is typed to the window, for the search")

        // What a drag out of the box carries.
        let dragged = NSPasteboard.forChecks()
        defer { dragged.releaseGlobally() }
        box.setSelectedRange(NSRange(location: 0, length: 7))
        try check(box.writeSelection(to: dragged, types: box.writablePasteboardTypes) && dragged.string(forType: .string) == "Harbour",
                  "Text dragged out of the box is plain text")
        try check(NSTextView.instancesRespond(to: #selector(NSDraggingSource.draggingSession(_:endedAt:operation:))),
                  "AppKit's text view still hears about the end of a drag, as the box passes it on")

        let words = try picture.place(of: "Old Quay")
        try await stage.drag(from: start(words), to: end(words))
        guard let field = stage.box, field.isEditable, stage.panel.makeFirstResponder(field) else { throw CheckFailure("The words can't be corrected.") }
        try await stage.settle()
        try check(field.string == "Old Quay" && stage.says("Type to correct it"), "The selected words can be corrected in the box")
        field.insertText("Quays", replacementRange: NSRange(location: 4, length: 4))
        _ = try await stage.command("c", kVK_ANSI_C)
        try check(reader.selectionText == "Old Quays" && board.string(forType: .string) == "Old Quays", "The corrected words are copied")
        let undone = try await stage.command("z", kVK_ANSI_Z)
        try check(undone && reader.selectionText == "Old Quay", "⌘Z undoes the correction")
        // The window's search field has the keyboard most of the time.
        let search = NSTextView(frame: CGRect(x: 0, y: 0, width: 80, height: 20))
        stage.host.addSubview(search)
        stage.panel.makeFirstResponder(search)
        try await stage.settle()
        let count = board.changeCount
        let taken = try await stage.command("c", kVK_ANSI_C)
        try check(!taken && board.changeCount == count, "While another field has the keyboard, the box leaves ⌘C alone, also with words selected")
        search.removeFromSuperview()
        stage.panel.makeFirstResponder(field)
        field.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        try await stage.settle()
        try check(reader.picked == .nothing && stage.model.pane == .reader, "Esc in the box clears the selection, as anywhere else")

        // A cell of the grid.
        reader.selectCells(tableID: reader.tables[0].id, rows: 1...2, columns: 0...1, additive: false)
        try await stage.settle()
        func cell() -> NSTextField? { descendant(of: stage.host) { $0.isEditable && $0.stringValue == "07:45" } }
        guard let cell = cell(), stage.panel.makeFirstResponder(cell), let editor = cell.currentEditor() as? NSTextView else { throw CheckFailure("No cell to correct.") }
        try await stage.settle()
        let work = reader.workCount
        editor.insertText("07:50", replacementRange: NSRange(location: 0, length: 5))
        editor.setSelectedRange(NSRange(location: 5, length: 0))
        let table = try await stage.command("c", kVK_ANSI_C)
        try check(table && board.string(forType: .string) == "07:10\t07:50\n09:30\t10:05" && reader.workCount > work,
                  "A corrected cell is copied with its table, with ⌘C from the cell itself")
        await stage.finish()
    }

    // MARK: Sizes

    private static func checkSizes(_ directory: URL) async throws {
        let stage = try await ReaderStage(directory, [try ReaderPictures.ferries(), try ReaderPictures.article(), try ReaderPictures.booking()])
        func shown() throws -> CGRect {
            guard let scroll = stage.scroll, let document = scroll.documentView else { throw CheckFailure("No picture.") }
            return document.convert(document.bounds, to: scroll)
        }
        func percent() -> Int? {
            let value: String? = stage.button("actualSize")?.accessibilityValue?()
            return value.flatMap { Int($0.dropLast()) }
        }
        try await stage.open(0)
        guard let scroll = stage.scroll else { throw CheckFailure("No picture.") }
        let area = scroll.bounds
        try check(abs(try shown().height - (area.height - 48)) < 1 && abs(try shown().midX - area.midX) < 1 && !scroll.hasVerticalScroller,
                  "A picture opens whole, with room around it")
        try await stage.press("actualSize")
        try check(percent() == 100 && abs(try shown().width - 760) < 1, "The zoom's number shows it at the size it had on screen")
        try await stage.press("actualSize")
        try check(abs(try shown().height - (area.height - 48)) < 1, "Pressed again, it fits the picture in the pane")
        let zoomed = try await stage.command("=", kVK_ANSI_Equal)
        try check(zoomed && (percent() ?? 0) > 100, "⌘= zooms in")
        _ = try await stage.command("-", kVK_ANSI_Minus)
        _ = try await stage.command("-", kVK_ANSI_Minus)
        try check(abs(try shown().height - (area.height - 48)) < 1, "⌘− zooms out as far as the whole picture")

        try await stage.open(1)
        try check(percent() == 100 && abs(try shown().width - 640) < 1 && abs(try shown().minY) < 1 && scroll.hasVerticalScroller,
                  "A very tall picture opens by its width from the top, and scrolls")
        try await stage.press("zoomOut")
        try await stage.press("zoomOut")
        for _ in 0..<6 { _ = try await stage.command("-", kVK_ANSI_Minus) }
        try check(abs(try shown().height - (area.height - 48)) < 1, "Zooming out shows all of it")
        try await stage.press("actualSize")
        try check(abs(try shown().width - 640) < 1 && abs(try shown().minY) < 1, "The zoom's number goes back to its width and its top")

        try await stage.open(2)
        try check(percent() == 100 && abs(try shown().width - 260) < 1 && abs(try shown().midY - area.midY) < 1,
                  "A very small picture is shown at its real size")
        await stage.finish()
    }

    // MARK: States

    private static func checkStates(_ directory: URL) async throws {
        let stage = try await ReaderStage(directory, [try ReaderPictures.hills(), try ReaderPictures.booking()], unread: [1])
        try await stage.open(1)
        try check(stage.says("Reading the text…") && stage.button("copyAllText")?.isAccessibilityEnabled?() == false &&
                  (try stage.filledButtons()) == ["copyShown"], "While a picture is read, the box says so and its button waits")
        try await waitUntil("the reader asked for text") { stage.readings.waiting == 1 }
        stage.readings.answer(failure: true)
        try await waitUntil("the failure") { stage.says("Couldn’t read the text in this picture") }
        guard let again: AnyObject = find("Try Again", in: stage.host), again.accessibilityPerformPress?() == true else { throw CheckFailure("No Try Again.") }
        try await waitUntil("a second try") { stage.readings.waiting == 1 }
        stage.readings.answer(with: try ReaderPictures.booking().reading)
        try await waitUntil("the text") { stage.says("Copy All Text") && stage.box?.string.hasPrefix("Table for 6") == true }
        try check(true, "After a failure, Try Again reads the picture once more")
        try await stage.open(0)
        try check(stage.says("No text found in this picture") && stage.button("copyAllText") == nil && stage.button("zoomIn") == nil,
                  "A picture without words says so in place of the tools")
        let before = stage.scroll?.magnification ?? 0
        let zoomed = try await stage.command("=", kVK_ANSI_Equal)
        try check(zoomed && (stage.scroll?.magnification ?? 0) > before, "It can still be zoomed with the keyboard")
        await stage.finish()

        let waiting = try await ReaderStage(directory.appending(path: "backup"), [try ReaderPictures.booking()], unread: [0], liveText: "Table for 6")
        try await waiting.open(0)
        try await waiting.clock.pass(3)
        try await waitUntil("Live Text's words") { waiting.box?.string == "Table for 6" }
        try check(waiting.says("Preparing image") && waiting.button("copyAllText")?.isAccessibilityEnabled?() == true &&
                  !waiting.says("Drag over words in the picture"), "Live Text's words stand in while the document reader works, and the ring goes on")
        waiting.readings.answer(with: try ReaderPictures.booking().reading)
        try await waitUntil("the document reader's words") { waiting.says("Drag over words in the picture") }
        try check(!waiting.says("Preparing image") && waiting.box?.string.contains("Reference") == true, "Its words take their place")
        await waiting.finish()
    }

    private static func find(_ label: String, in element: AnyObject) -> AnyObject? {
        if element.accessibilityRole?() == .button, element.accessibilityLabel?() == label { return element }
        for child in element.accessibilityChildren?() ?? [] {
            if let match = find(label, in: child as AnyObject) { return match }
        }
        return nil
    }

    // MARK: Widths

    private static func checkWidths(_ directory: URL) async throws {
        let picture = try ReaderPictures.ferries()
        let stage = try await ReaderStage(directory, [picture], from: "com.example.visual-studio-code-for-harbours")
        try await stage.open(0)
        let time = ReaderHeader.time(of: stage.model.item(stage.ids[0])?.date ?? .now)
        try check(stage.says("from \u{2068}Visual-Studio-Code-For-Harbours\u{2069}, \(time)"), "The pane names the app that a picture was copied in")
        let map = FragmentMap(picture.reading)
        guard let words = map.span(in: 0..<40) else { throw CheckFailure("No words.") }
        func buttons(_ element: AnyObject) -> [(String, CGRect)] {
            var found: [(String, CGRect)] = []
            if element.accessibilityRole?() == .button || element.accessibilityRole?() == .checkBox, let frame = element.accessibilityFrame?(), !frame.isEmpty {
                found.append((element.accessibilityLabel?() ?? "", frame))
            }
            return found + (element.accessibilityChildren?() ?? []).flatMap { buttons($0 as AnyObject) }
        }
        for width in [831, 600, 500, 420] as [CGFloat] {
            stage.panel.setContentSize(CGSize(width: width, height: PanelMetrics.height))
            for picked in [PanelModel.Picked.nothing, .words, .cells] {
                switch picked {
                case .nothing: stage.reader.clearAllFragments()
                case .words: stage.reader.selectWords(words, additive: false)
                case .cells: stage.reader.selectCells(tableID: stage.reader.tables[0].id, rows: 2...3, columns: 0...3, additive: false)
                }
                try await stage.settle()
                let all = buttons(stage.host)
                let overlap = all.indices.contains { a in all.indices.contains { b in b > a && all[a].1.insetBy(dx: 1, dy: 1).intersects(all[b].1.insetBy(dx: 1, dy: 1)) } }
                guard all.count >= 8, !overlap, all.allSatisfy({ stage.panel.frame.insetBy(dx: 4, dy: 4).contains($0.1) }) else {
                    throw CheckFailure("A button is clipped or covered at \(Int(width)) points with \(picked): \(all.map(\.0))")
                }
                if picked == .cells { stage.reader.toggleCellSelection() }
            }
        }
        try check(stage.button("actualSize") == nil && stage.button("zoomIn") != nil && !stage.says("Hold ⌘ and drag to add more"),
                  "At 420 points the hint and the zoom's number are left out, and every button stays whole")
        stage.panel.setContentSize(CGSize(width: 520, height: PanelMetrics.height))
        try await stage.settle()
        try check(stage.button("actualSize") != nil && !stage.says("Hold ⌘ and drag to add more"), "A little wider, only the hint is left out")
        await stage.finish()
    }

    // MARK: VoiceOver

    private static func checkVoiceOver(_ directory: URL) async throws {
        let picture = try ReaderPictures.ferries()
        let stage = try await ReaderStage(directory, [picture])
        try await stage.open(0)
        func words(_ element: AnyObject) -> [WordElement] {
            if let word = element as? WordElement { return [word] }
            return (element.accessibilityChildren?() ?? []).flatMap { words($0 as AnyObject) }
        }
        let found = words(stage.host)
        try check(found.count == picture.reading.text.split(whereSeparator: \.isWhitespace).count && found.first?.accessibilityValue() as? String == "Harbour",
                  "VoiceOver finds every word of the picture in reading order")
        guard let quay = found.first(where: { $0.span.text == "Quay" }), let skerry = found.first(where: { $0.span.text == "Skerry" }),
              let place = stage.canvas?.window?.frame else { throw CheckFailure("No words.") }
        try check(place.contains(quay.accessibilityFrame()) && quay.accessibilityPerformPress(), "Each word has its place on screen")
        try check(skerry.accessibilityCustomActions()?.first?.handler?() == true && stage.reader.fragments.map(\.text) == ["Quay", "Skerry"],
                  "VoiceOver can select a word and add another")
        try await stage.settle()
        try check(quay.isAccessibilitySelected() && found.first?.isAccessibilitySelected() == false, "It says which words are selected")
        await stage.finish()
    }
}
