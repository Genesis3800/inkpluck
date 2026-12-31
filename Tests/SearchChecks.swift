import AppKit
import SwiftUI

extension HistoryStore {
    func saveTranscript(_ original: String, for id: UUID) throws -> Bool {
        try saveNormalizedTranscript(TranscriptIndex.normalize(original), for: id) != .removed
    }
}

@MainActor
enum SearchChecks {
    static func run(fixture: URL, directory: URL) async throws {
        let bitmap = try await ImageImport.decode(.bytes(Data(contentsOf: fixture)))
        let ids = try await HistoryChecks.seedArchive(bitmap, directory: directory, count: 18, limit: 20)
        let store = HistoryStore(directory: directory)
        let board = NSPasteboard.forChecks()
        defer { board.releaseGlobally() }
        let reader = PanelModel(pasteboard: board, historyStore: store)
        guard let search = reader.historySearch else { throw CheckFailure("Missing history search.") }
        let preferences = Preferences(defaults: MemoryDefaults())
        preferences.startsWithNewestPicture = false
        let model = ClipboardModel(reader: reader, clips: ClipHistory(store: ClipStore(directory: directory.appending(path: "clips"))),
                                   preferences: preferences, pasteboard: board)

        // The whole window, because the search and the reader share its keyboard.
        let layout = PanelLayout(icon: nil, visible: CGRect(x: -16000, y: -16000, width: 1352, height: 849))
        let panel = GestureTestPanel(contentRect: CGRect(origin: CGPoint(x: -16000, y: -16000), size: layout.window.size),
                                     styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        let host = NSHostingView(rootView: ClipboardView(model: model, layout: layout).environment(\.accessibilityEnabled, true))
        panel.contentView = host
        panel.isReleasedWhenClosed = false
        panel.orderBack(nil)
        defer { panel.orderOut(nil) }
        model.opened()
        func settle() async throws {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(50))
            host.layoutSubtreeIfNeeded()
        }
        try await waitUntil("history") { reader.historyEntries.count == ids.count }
        model.query = "kEyPaD"
        model.click(ids[0])
        try await waitUntil("initial editor") { reader.canCopyAll && reader.result?.fragmentMap != nil }
        guard let map = reader.result?.fragmentMap,
              let airway = map.word(at: CGPoint(x: 230, y: 269)), let keypad = map.word(at: CGPoint(x: 110, y: 69)),
              let way = map.span(in: airway.range.upperBound - 3..<airway.range.upperBound),
              let key = map.span(in: keypad.range.lowerBound..<keypad.range.lowerBound + 3) else {
            throw CheckFailure("Missing WAY/KEY fixture geometry.")
        }
        reader.commitFragment(way, additive: false)
        reader.commitFragment(key, additive: true)
        let editor = try await focusPreview(in: host, showing: "WAYKEY")
        // Measure dispatch with Apple's worker active, independently of the time spent waiting for OCR.
        let found = model.results.count
        try await waitUntil("partial results while indexing") {
            search.indexingID != nil && model.results.count > found && search.indexedCount < ids.count
        }
        try await settle()
        try check(model.shown == ids[0] && reader.activeHistoryID == ids[0] && panel.firstResponder === editor,
                  "Partial matches appear during backfill without moving keyboard focus from an edit")
        let editStart = ProcessInfo.processInfo.systemUptime
        editor.insertText("QuillEdit", replacementRange: NSRange(location: 3, length: 3))
        let editMS = (ProcessInfo.processInfo.systemUptime - editStart) * 1000
        guard reader.selectionText == "WAYQuillEdit" else { throw CheckFailure("The combined preview edit was not committed on insertion.") }
        guard let surface: FragmentSelectionView = descendant(of: host, matching: { !$0.highlights.isEmpty }),
              panel.makeFirstResponder(surface), panel.firstResponder === surface else {
            throw CheckFailure("The screenshot did not regain keyboard focus.")
        }
        try check(reader.selectionText == "WAYQuillEdit", "Returning focus to the screenshot immediately preserves the current edit")
        try await waitUntil("background OCR during copy") { search.indexingID != nil }
        let copyStart = ProcessInfo.processInfo.systemUptime
        try copyShortcut(in: panel, clipboard: board, expected: "WAYQuillEdit", label: "During background OCR")
        let copyMS = (ProcessInfo.processInfo.systemUptime - copyStart) * 1000
        print(String(format: "MEASURE editor insertion %.2f ms; verified ⌘C %.2f ms during background OCR", editMS, copyMS))
        let originalIDs = reader.fragments.map(\.id)

        // The keyboard goes from the picture to its words and back, and the search takes it only when nothing else wants it.
        _ = try await focusPreview(in: host, showing: "WAYQuillEdit")
        try await settle()
        try check(panel.firstResponder === copyPreview(in: host), "The words keep the keyboard after it was in the picture")
        model.query = ""
        try await settle()
        guard let field: SearchTextField = descendant(of: host, matching: { _ in true }) else { throw CheckFailure("Missing search field.") }
        /// With text selected in it, ⌘C would write to the Mac's own clipboard, which checks never touch.
        func focusEmptySearch() async throws {
            let hasKeyboard = panel.makeFirstResponder(field)
            try await settle()
            guard hasKeyboard, field.currentEditor() != nil, field.stringValue.isEmpty else { throw CheckFailure("The empty search has no keyboard.") }
        }
        try await focusEmptySearch()
        board.clearContents()
        try copyShortcut(in: panel, clipboard: board, expected: "WAYQuillEdit", label: "Selected words from the search field")
        try await pressButton("toggleTranscript", in: host)
        reader.selectNative("KEYPAD", ranges: [NSRange(location: 0, length: 6)])
        try await settle()
        try await focusEmptySearch()
        try copyShortcut(in: panel, clipboard: board, expected: "KEYPAD", label: "Transcript from the search field")
        try await pressButton("toggleTranscript", in: host)

        let nova = try screenshot(lines: ["Project", "NOVA"])
        let approval = try screenshot(lines: ["Approval"])
        let first = try await capture(nova, board: board, model: reader, count: 19)
        let second = try await capture(approval, board: board, model: reader, count: 20)
        try await waitUntil("all original OCR indexed") { search.indexedCount == 20 }
        guard panel.makeFirstResponder(field), let queryEditor = panel.firstResponder as? NSTextView else {
            throw CheckFailure("Missing editable search.")
        }
        queryEditor.insertText("oVa", replacementRange: NSRange(location: 0, length: (queryEditor.string as NSString).length))
        try await waitUntil("typed substring results") { model.query == "oVa" && model.results.map(\.id) == [second, first] }
        try await settle()
        try check(panel.firstResponder === queryEditor && (try store.selection(for: ids[0])).fragments.map(\.id) == originalIDs,
                  "Typing a mixed-case substring filters to newest matching images, keeps the keyboard and the words selected before")
        let promoted = try await capture(nova, board: board, model: reader, count: 20)
        try check(promoted == first && search.indexedCount == 20, "Re-copy promotes an existing match without duplicating its index entry")
        try await settle()
        try check(model.results.map(\.id) == [second, first], "The results keep their order while the window is open")

        func filter(_ text: String, equals expected: [UUID]) async throws {
            model.query = text
            try await waitUntil("filter " + text) { !model.isLookingUp && model.results.map(\.id) == expected }
        }
        model.query = "superseded lookup"
        try await filter("PrOjEcT   NOVA", equals: [first])
        // The reader follows the results a moment later.
        try await waitUntil("the phrase's image in the reader") { model.shown == first }
        try check(true, "A phrase matches the original OCR across a line break")
        try await filter("approval", equals: [second])
        model.click(ids[0])
        try await waitUntil("the edited image") { reader.activeHistoryID == ids[0] && reader.hasSelection }
        try await filter("QuillEdit", equals: [])
        try check(reader.selectionText == "WAYQuillEdit", "Edited fragment text is excluded from search")
        try await filter("ova", equals: [second, first])
        try await settle()
        let rows = rowViews(in: host)
        guard rows.count == 2, let row = rows.first(where: { $0.id == first }) else { throw CheckFailure("No rows for the results.") }
        try PanelZoomChecks.click(in: panel, at: row.convert(CGPoint(x: 60, y: row.bounds.midY), to: nil))
        try await waitUntil("filtered image opens") { model.shown == first && reader.activeHistoryID == first && reader.canCopyAll }
        guard let clear = labelledButton("Clear search", in: host), clear.accessibilityPerformPress?() == true else {
            throw CheckFailure("Could not clear the search.")
        }
        try await waitUntil("restored unfiltered list") { field.stringValue.isEmpty && !model.isSearching && model.rows.count == 20 }
        try check(reader.historyEntries.first?.id == first && model.shown == first && reader.activeHistoryID == first,
                  "A matching row opens normally and clearing the field restores the whole list")

        await reader.requestImageLimit(1)
        reader.cancelStorageChange()
        try check(try store.searchTranscriptIDs("ova") == Set([first, second]), "Canceling a trim preserves searchable text")
        await reader.requestImageLimit(1)
        await reader.confirmStorageChange()
        try await filter("ova", equals: [first])
        let reopened = HistoryStore(directory: directory)
        try check(try reopened.indexedTranscriptIDs() == [first] && reopened.searchTranscriptIDs("ova") == [first],
                  "Only retained search records survive trim and a fresh store connection")
        await reader.requestClearHistory()
        await reader.confirmStorageChange()
        try check(try !store.saveTranscript("late OCR", for: first) && reopened.indexedTranscriptIDs().isEmpty,
                  "Clear History removes searchable text and a late OCR result cannot recreate it")
        model.closed()
        await reader.finishHistory()

        try await checkCacheRecovery(bitmap, directory: directory.appending(path: "recovery"))
        try await benchmark(bitmap, directory: directory.appending(path: "benchmark"))
    }

    /// The rows on view. SwiftUI keeps some that are gone, hidden, for later.
    private static func rowViews(in view: NSView) -> [RowMouseView] {
        guard !view.isHidden else { return [] }
        return ((view as? RowMouseView).map { [$0] } ?? []) + view.subviews.flatMap(rowViews)
    }

    private static func labelledButton(_ label: String, in element: AnyObject) -> AnyObject? {
        if element.accessibilityRole?() == .button, element.accessibilityLabel?() == label { return element }
        return (element.accessibilityChildren?() ?? []).lazy.compactMap { labelledButton(label, in: $0 as AnyObject) }.first
    }

    private static func capture(_ data: Data, board: NSPasteboard, model: PanelModel, count: Int) async throws -> UUID {
        let prior = model.historyEntries.first?.id
        board.clearContents()
        guard board.setData(data, forType: .png) else { throw CheckFailure("Private clipboard write failed.") }
        try await waitUntil("copied screenshot") { model.historyEntries.count == count && model.historyEntries.first?.id != prior }
        return model.historyEntries[0].id
    }

    private static func screenshot(lines: [String]) throws -> Data {
        let width = 800, height = 300
        guard let cg = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 4 * width,
                                 space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { throw CheckFailure("Could not allocate screenshot.") }
        cg.setFillColor(gray: 1, alpha: 1)
        cg.fill(CGRect(x: 0, y: 0, width: width, height: height))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: cg, flipped: false)
        for (index, line) in lines.enumerated() {
            (line as NSString).draw(at: CGPoint(x: 40, y: 190 - index * 82),
                                    withAttributes: [.font: NSFont.systemFont(ofSize: 54), .foregroundColor: NSColor.black])
        }
        NSGraphicsContext.restoreGraphicsState()
        guard let pixels = cg.makeImage(), let png = NSBitmapImageRep(cgImage: pixels).representation(using: .png, properties: [:])
        else { throw CheckFailure("Could not encode screenshot.") }
        return png
    }

    private static func checkCacheRecovery(_ pixels: CGImage, directory: URL) async throws {
        let board = NSPasteboard.forChecks()
        defer { board.releaseGlobally() }
        let store = HistoryStore(directory: directory)
        guard let id = try await store.insert(pixels)?.id else { throw CheckFailure("Missing recovery image.") }
        _ = try store.saveTranscript("AIRWAY", for: id)
        let database = directory.appending(path: "search-v1.sqlite")
        try Data("damaged test cache".utf8).write(to: database, options: .atomic)
        let restored = PanelModel(pasteboard: board, historyStore: HistoryStore(directory: directory))
        restored.startHistory()
        restored.historySearch?.query = "keypad"
        try await waitUntil("rebuilt search database") { restored.foundImages == [id] &&
            restored.historySearch?.indexedCount == 1 && restored.historySearch?.matches == [id] }
        try check(try store.searchTranscriptIDs("airway") == [id], "A damaged search database rebuilds from the retained screenshot")
        await restored.requestImageLimit(2)
        guard restored.imageLimit == 2 else { throw CheckFailure("Recovery fixture must be limited to two images.") }
        let survivor = try await capture(screenshot(lines: ["NOVA"]), board: board, model: restored, count: 2)
        restored.historySearch?.query = "nova"
        try await waitUntil("indexed full history") {
            restored.historySearch?.indexedCount == 2 && restored.foundImages == [survivor]
        }
        // Capture over quota without issuing a new query. The eviction discovers and removes
        // the corrupt database. The live coordinator must rebuild both retained records.
        try Data("damaged at capacity".utf8).write(to: database, options: .atomic)
        let newest = try await capture(screenshot(lines: ["NOVA", "Today"]), board: board, model: restored, count: 2)
        try await waitUntil("retained OCR rebuilt after automatic eviction") {
            restored.foundImages == [newest, survivor] &&
                (try? store.searchTranscriptIDs("nova")) == Set([newest, survivor])
        }
        try check(try store.indexedTranscriptIDs() == Set([newest, survivor]),
                  "Automatic eviction recovers a damaged index and keeps all retained images searchable in the open app")
        await restored.finishHistory()

        // Older versions of Inkpluck could clear the image archive without knowing about the new cache.
        let index = directory.appending(path: "index.json")
        var archive = try JSONSerialization.jsonObject(with: Data(contentsOf: index)) as! [String: Any]
        archive["entries"] = []
        for entry in [newest, survivor] {
            try FileManager.default.removeItem(at: directory.appending(path: "entry-\(entry)"))
        }
        try JSONSerialization.data(withJSONObject: archive).write(to: index, options: .atomic)
        board.clearContents()
        let empty = PanelModel(pasteboard: board, historyStore: HistoryStore(directory: directory))
        empty.startHistory()
        try await waitUntil("discarded orphan OCR after legacy clear") {
            empty.historySettingsReady && !FileManager.default.fileExists(atPath: database.path)
        }
        try check(empty.historyEntries.isEmpty && empty.historySearch?.indexedCount == 0,
                  "Startup removes orphaned OCR after a legacy version cleared every image")
        await empty.finishHistory()
    }

    private static func benchmark(_ pixels: CGImage, directory: URL) async throws {
        let ids = try await HistoryChecks.seedArchive(pixels, directory: directory, count: 1000, limit: 1000)
        let store = HistoryStore(directory: directory)
        let filler = String(repeating: "sample screenshot text  ", count: 178)
        var expected: Set<UUID> = []
        for (i, id) in ids.enumerated() {
            let hit = i.isMultiple(of: 4)
            if hit { expected.insert(id) }
            let suffix = hit ? " OVAL 100%_confirmed" : " end"
            _ = try store.saveTranscript(filler + String(i) + suffix, for: id)
        }
        var times: [Double] = []
        for _ in 0..<21 {
            let start = ProcessInfo.processInfo.systemUptime
            let result = try store.searchTranscriptIDs(TranscriptIndex.normalize("oVa"))
            times.append((ProcessInfo.processInfo.systemUptime - start) * 1000)
            guard result == expected else { throw CheckFailure("1000-image search returned incorrect IDs.") }
        }
        try check(try store.searchTranscriptIDs("%_") == expected && store.searchTranscriptIDs("_wrong").isEmpty,
                  "Substring search treats wildcard characters literally at 1000 images")
        let bytes = try directory.appending(path: "search-v1.sqlite").resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard bytes > 0 else { throw CheckFailure("Search database missing.") }
        times.sort()
        print(String(format: "MEASURE 1000 ~4 KiB transcripts; %d hits; warm lookup median %.2f ms, p95 %.2f ms; %d index bytes",
                     expected.count, times[10], times[19], bytes))
    }
}
