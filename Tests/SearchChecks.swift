import AppKit
import SwiftUI

@MainActor
enum SearchChecks {
    static func run(fixture: URL, directory: URL) async throws {
        let bitmap = try await ImageImport.decode(.bytes(Data(contentsOf: fixture)))
        let ids = try await HistoryChecks.seedArchive(bitmap, directory: directory, count: 18, limit: 20)
        let store = HistoryStore(directory: directory)
        try store.setActive(ids[0])
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let model = PanelModel(pasteboard: board, historyStore: store)
        guard let search = model.historySearch else { throw CheckFailure("Missing history search.") }

        let panel = NSPanel(contentRect: CGRect(x: -16000, y: -16000, width: 610, height: 680),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        let host = NSHostingView(rootView: PanelView(model: model).environment(\.accessibilityEnabled, true))
        panel.contentView = host
        panel.isReleasedWhenClosed = false
        panel.orderBack(nil)
        defer { panel.orderOut(nil) }
        model.opened()
        try await waitUntil("initial editor") { model.canCopyAll && model.result?.fragmentMap != nil }
        guard let map = model.result?.fragmentMap,
              let airway = map.word(at: CGPoint(x: 230, y: 269)), let keypad = map.word(at: CGPoint(x: 110, y: 69)),
              let way = map.span(in: airway.range.upperBound - 3..<airway.range.upperBound),
              let key = map.span(in: keypad.range.lowerBound..<keypad.range.lowerBound + 3) else {
            throw CheckFailure("Missing WAY/KEY fixture geometry.")
        }
        model.commitFragment(way, additive: false)
        model.commitFragment(key, additive: true)
        panel.setContentSize(host.fittingSize)
        try await waitUntil("fragment field") {
            host.layoutSubtreeIfNeeded()
            return descendant(of: host) { (field: NSTextField) in field.isEditable && field.stringValue == "KEY" } != nil
        }
        guard let field: NSTextField = descendant(of: host, matching: { $0.isEditable && $0.stringValue == "KEY" }),
              panel.makeFirstResponder(field), let editor = panel.firstResponder as? NSTextView else {
            throw CheckFailure("Fragment editor could not take focus.")
        }
        // Measure dispatch with Apple's worker active, independently of the time spent waiting for OCR.
        search.query = "kEyPaD"
        try await waitUntil("partial results while indexing") {
            search.indexingID != nil && !model.filteredHistoryEntries.isEmpty && search.indexedCount < ids.count
        }
        try check(model.activeHistoryID == ids[0] && panel.firstResponder === editor,
                  "Partial matches appear during backfill without moving keyboard focus from an edit")
        let editStart = ProcessInfo.processInfo.systemUptime
        editor.insertText("QuillEdit", replacementRange: NSRange(location: 0, length: (editor.string as NSString).length))
        let editMS = (ProcessInfo.processInfo.systemUptime - editStart) * 1000
        guard model.selectionText == "WAYQuillEdit" else { throw CheckFailure("Fragment edit was not committed on insertion.") }
        guard let surface: FragmentSelectionView = descendant(of: host, matching: { !$0.spans.isEmpty }),
              panel.makeFirstResponder(surface), panel.firstResponder === surface else {
            throw CheckFailure("The screenshot did not regain keyboard focus.")
        }
        try check(model.selectionText == "WAYQuillEdit", "Returning focus to the screenshot immediately preserves the current edit")
        try await waitUntil("background OCR during copy") { search.indexingID != nil }
        let copyStart = ProcessInfo.processInfo.systemUptime
        try copyShortcut(in: panel, clipboard: board, expected: "WAYQuillEdit", label: "During background OCR")
        let copyMS = (ProcessInfo.processInfo.systemUptime - copyStart) * 1000
        print(String(format: "MEASURE editor insertion %.2f ms; verified ⌘C %.2f ms during background OCR", editMS, copyMS))
        search.query = ""
        let originalIDs = model.fragments.map(\.id)
        let nova = try screenshot(lines: ["Project", "NOVA"])
        let approval = try screenshot(lines: ["Approval"])
        let first = try await capture(nova, board: board, model: model, count: 19)
        let second = try await capture(approval, board: board, model: model, count: 20)
        try await waitUntil("all original OCR indexed") { search.indexedCount == 20 }
        try await waitUntil("search field") {
            host.layoutSubtreeIfNeeded()
            return searchField(in: host) != nil
        }
        guard let queryField = searchField(in: host), panel.makeFirstResponder(queryField),
              let queryEditor = panel.firstResponder as? NSTextView else { throw CheckFailure("Missing editable sidebar search.") }
        queryEditor.insertText("oVa", replacementRange: NSRange(location: 0, length: (queryEditor.string as NSString).length))
        try await waitUntil("typed substring results") { search.query == "oVa" && model.filteredHistoryEntries.map(\.id) == [second, first] }
        try check(model.activeHistoryID == ids[0] && panel.firstResponder === queryEditor && model.fragments.map(\.id) == originalIDs,
                  "Typing a mixed-case substring filters to newest matching images and preserves the active editor")
        let promoted = try await capture(nova, board: board, model: model, count: 20)
        try await waitUntil("filtered recopy") { model.filteredHistoryEntries.map(\.id) == [first, second] }
        try check(promoted == first && search.indexedCount == 20, "Re-copy promotes an existing match without duplicating its index entry")

        func filter(_ text: String, equals expected: [UUID]) async throws {
            search.query = text
            try await waitUntil("filter " + text) { !search.isSearching && model.filteredHistoryEntries.map(\.id) == expected }
        }
        search.query = "superseded lookup"
        try await filter("PrOjEcT   NOVA", equals: [first])
        try check(model.activeHistoryID == ids[0], "A phrase matches the original OCR across a line break")
        try await filter("QuillEdit", equals: [])
        try check(model.selectionText == "WAYQuillEdit", "Edited fragment text is excluded from search")
        try await filter("ova", equals: [first, second])
        // Lazy thumbnails in an offscreen NSPanel have no AX children. Click the top visible thumbnail.
        let sidebarX = queryField.convert(queryField.bounds, to: host).midX
        guard let list: NSScrollView = descendant(of: host, matching: { scroll in
            let frame = scroll.convert(scroll.bounds, to: host)
            return (frame.minX...frame.maxX).contains(sidebarX)
        }), let rows = list.documentView else {
            throw CheckFailure("No sidebar thumbnail list.")
        }
        let top = rows.isFlipped ? rows.bounds.minY + 22 : rows.bounds.maxY - 22
        let location = rows.convert(CGPoint(x: rows.bounds.midX, y: top), to: nil)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            guard let event = NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
                                                 timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
                                                 context: nil, eventNumber: 0, clickCount: 1, pressure: 1) else {
                throw CheckFailure("Could not click the thumbnail.")
            }
            NSApp.postEvent(event, atStart: false)
            try await Task.sleep(for: .milliseconds(35))
        }
        try await waitUntil("filtered thumbnail opens") { model.activeHistoryID == first && model.canCopyAll }
        try await pressButton("clearHistorySearch", in: host)
        try await waitUntil("restored unfiltered list") { search.query.isEmpty && model.filteredHistoryEntries.count == 20 }
        try check(model.historyEntries.first?.id == first && model.activeHistoryID == first,
                  "A matching thumbnail opens normally and clearing the field restores the whole list")

        await model.requestImageLimit(1)
        model.cancelStorageChange()
        try check(try store.searchTranscriptIDs("ova") == Set([first, second]), "Canceling a trim preserves searchable text")
        await model.requestImageLimit(1)
        await model.confirmStorageChange()
        try await filter("ova", equals: [first])
        let reopened = HistoryStore(directory: directory)
        try check(try reopened.indexedTranscriptIDs() == [first] && reopened.searchTranscriptIDs("ova") == [first],
                  "Only retained search records survive trim and a fresh store connection")
        await model.requestClearHistory()
        await model.confirmStorageChange()
        try check(try !store.saveTranscript("late OCR", for: first) && reopened.indexedTranscriptIDs().isEmpty,
                  "Clear History removes searchable text and a late OCR result cannot recreate it")
        await model.finishHistory()

        try await checkCacheRecovery(bitmap, directory: directory.appending(path: "recovery"))
        try await benchmark(bitmap, directory: directory.appending(path: "benchmark"))
    }

    private static func searchField(in host: NSView) -> NSTextField? {
        descendant(of: host) { field in
            field.isEditable && (field.accessibilityLabel() == "Search screenshots" ||
                                 field.placeholderString?.localizedCaseInsensitiveContains("search") == true)
        }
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
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let store = HistoryStore(directory: directory)
        guard let id = try await store.insert(pixels)?.id else { throw CheckFailure("Missing recovery image.") }
        _ = try store.saveTranscript("AIRWAY", for: id)
        let database = directory.appending(path: "search-v1.sqlite")
        try Data("damaged test cache".utf8).write(to: database, options: .atomic)
        let restored = PanelModel(pasteboard: board, historyStore: HistoryStore(directory: directory))
        restored.startHistory()
        restored.historySearch?.query = "keypad"
        try await waitUntil("rebuilt search database") { restored.filteredHistoryEntries.map(\.id) == [id] &&
            restored.historySearch?.indexedCount == 1 && restored.historySearch?.matches == [id] }
        try check(try store.searchTranscriptIDs("airway") == [id], "A damaged search database rebuilds from the retained screenshot")
        await restored.requestImageLimit(2)
        guard restored.imageLimit == 2 else { throw CheckFailure("Recovery fixture must be limited to two images.") }
        let survivor = try await capture(screenshot(lines: ["NOVA"]), board: board, model: restored, count: 2)
        restored.historySearch?.query = "nova"
        try await waitUntil("indexed full history") {
            restored.historySearch?.indexedCount == 2 && restored.filteredHistoryEntries.map(\.id) == [survivor]
        }
        // Capture over quota without issuing a new query. The eviction discovers and removes
        // the corrupt database. The live coordinator must rebuild both retained records.
        try Data("damaged at capacity".utf8).write(to: database, options: .atomic)
        let newest = try await capture(screenshot(lines: ["NOVA", "Today"]), board: board, model: restored, count: 2)
        try await waitUntil("retained OCR rebuilt after automatic eviction") {
            restored.filteredHistoryEntries.map(\.id) == [newest, survivor] &&
                (try? store.searchTranscriptIDs("nova")) == Set([newest, survivor])
        }
        try check(try store.indexedTranscriptIDs() == Set([newest, survivor]),
                  "Automatic eviction recovers a damaged index and keeps all retained images searchable in the open app")
        await restored.finishHistory()

        // Older versions of Inkpluck could clear the image archive without knowing about the new cache.
        let index = directory.appending(path: "index.json")
        var archive = try JSONSerialization.jsonObject(with: Data(contentsOf: index)) as! [String: Any]
        archive["entries"] = []
        archive.removeValue(forKey: "activeID")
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
        let ids = try await HistoryChecks.seedArchive(pixels, directory: directory, count: 499, limit: 499)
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
            guard result == expected else { throw CheckFailure("499-image search returned incorrect IDs.") }
        }
        try check(try store.searchTranscriptIDs("%_") == expected && store.searchTranscriptIDs("_wrong").isEmpty,
                  "Substring search treats wildcard characters literally at 499 images")
        let bytes = try directory.appending(path: "search-v1.sqlite").resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard bytes > 0 else { throw CheckFailure("Search database missing.") }
        times.sort()
        print(String(format: "MEASURE 499 ~4 KiB transcripts; %d hits; warm lookup median %.2f ms, p95 %.2f ms; %d index bytes",
                     expected.count, times[10], times[19], bytes))
    }
}
