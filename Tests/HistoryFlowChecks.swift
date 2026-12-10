import AppKit
import SwiftUI
import Synchronization
import UniformTypeIdentifiers

/// The everyday loop: copy screenshots, open them, go back to one, and clean up.
@MainActor
enum HistoryFlowChecks {
    static func run(directory: URL) async throws {
        try await checkReopening(directory: directory.appending(path: "reopen"))
        try await checkLargeCopy(directory: directory.appending(path: "batch"))
        try await checkQuitWithQueuedFiles(directory: directory.appending(path: "quit"))
        try await checkUnlocatedDrag()
        try await checkRepair(directory: directory.appending(path: "repair"))
        try await checkSearchRetry(directory: directory.appending(path: "retry"))
    }

    private static func checkReopening(directory: URL) async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let documents = Counter()
        let model = PanelModel(pasteboard: board, historyStore: HistoryStore(directory: directory), recognizeDocument: { _ in
            documents.add()
            return DocumentLayout()
        })
        model.startHistory()
        let amber = try await copy("AMBER HARBOR", to: board, in: model)
        let violet = try await copy("VIOLET CANYON", to: board, in: model)
        try await waitUntil("background indexing") { model.historySearch?.indexedCount == 2 }
        model.opened()
        try await waitUntil("initial image") { model.result?.document != nil }

        for (id, text) in [(amber, "AMBER HARBOR"), (violet, "VIOLET CANYON")] {
            let repeated = try await open(id, in: model)
            try check(!repeated && model.result?.analysis.transcript.contains(text) == true,
                      "\(text) opens with the text already read for search")
            try await waitUntil("document for " + text) { model.result?.document != nil }
        }
        let recognized = documents.count
        let repeated = try await open(amber, in: model)
        try check(!repeated && model.result?.fragmentMap != nil && model.result?.document != nil && documents.count == recognized,
                  "Going back to a screenshot reuses its text, characters and tables")
        guard let box = model.result?.fragmentMap?.firstTextBounds,
              let word = model.result?.fragmentMap?.word(at: CGPoint(x: box.minX + 12, y: box.midY)) else {
            throw CheckFailure("Reopened screenshot lost its characters.")
        }
        try check(word.text == "AMBER", "Reused character positions still belong to the screenshot on display")

        // Neither image is in history yet, so both start reading characters alongside their text.
        for text in ["COPPER MEADOW", "SILVER LAGOON"] {
            model.paste([NSItemProvider(item: try screenshot(text) as NSData, typeIdentifier: UTType.png.identifier)])
            if text.hasPrefix("COPPER") {
                try await waitUntil("first pasted image to start reading") { if case .recognizing = model.phase { true } else { false } }
            }
        }
        try await waitUntil("replacement image") { model.result?.analysis.transcript.contains("SILVER") == true && model.result?.fragmentMap != nil }
        let map = model.result?.fragmentMap
        let first = map?.firstTextBounds.flatMap { map?.word(at: CGPoint(x: $0.minX + 12, y: $0.midY)) }
        try check(first?.text == "SILVER", "Replacing an image while it is being read keeps only the newer one's characters")
        await model.finishHistory()
    }

    private static func checkLargeCopy(directory: URL) async throws {
        let seed = try await pixels("SEED IMAGE")
        let edited = try await HistoryChecks.seedArchive(seed, directory: directory, count: 20, limit: 20)
        let store = HistoryStore(directory: directory)
        for id in edited { try store.saveSelection(SavedSelection(nativeText: "correction"), for: id) }
        let files = try imageFiles(21, in: directory.appending(path: "photos"))
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let model = PanelModel(pasteboard: board, historyStore: store)
        model.startHistory()
        try await waitUntil("seeded history") { model.historySettingsReady }
        board.clearContents()
        guard board.writeObjects(files as [NSURL]) else { throw CheckFailure("Could not copy the image files.") }
        try await waitUntil("limited copy") { model.historyEntries.filter { !edited.contains($0.id) }.count == 5 }
        guard let first = try await store.insert(ImageImport.decode(.file(files[0])), at: .distantPast, promoteExisting: false) else {
            throw CheckFailure("The first copied file was not saved.")
        }
        let kept = model.historyEntries.map(\.id)
        try check(kept.count == 20 && kept[0] == first.id && Set(kept.dropFirst(5)) == Set(edited.suffix(15)),
                  "Copying 21 image files adds the first five and keeps the 15 newest edited screenshots")
        try check(model.historyNotice == "Saved the first 5 of 21 copied images.", "A limited copy says what was saved")
        try store.saveSelection(SavedSelection(nativeText: "photo note"), for: first.id)
        await model.finishHistory()

        let relaunched = PanelModel(pasteboard: board, historyStore: HistoryStore(directory: directory))
        relaunched.startHistory()
        try await waitUntil("relaunch with the same copy") { relaunched.historySettingsReady && relaunched.historyNotice != nil }
        _ = try await copy("ONE MORE", to: board, in: relaunched)
        try check(Array(relaunched.historyEntries.map(\.id).dropFirst()) == Array(kept.dropLast()) &&
                  (try store.selection(for: first.id)).nativeText == "photo note" && relaunched.historyNotice == nil,
                  "Relaunching with the same files on the clipboard keeps every image and edit")
        await relaunched.finishHistory()
    }

    private static func checkQuitWithQueuedFiles(directory: URL) async throws {
        let files = try imageFiles(4, in: directory.appending(path: "photos"))
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let store = HistoryStore(directory: directory.appending(path: "history"))
        let quitting = PanelModel(pasteboard: board, historyStore: store)
        quitting.startHistory()
        try await waitUntil("empty history") { quitting.historySettingsReady }
        board.clearContents()
        guard board.writeObjects(files as [NSURL]) else { throw CheckFailure("Could not copy the image files.") }
        await quitting.finishHistory()
        let saved = try await store.snapshot().entries.count
        let relaunched = PanelModel(pasteboard: board, historyStore: store)
        relaunched.startHistory()
        try await waitUntil("files offered again") { relaunched.historyEntries.count == 4 }
        try check(saved <= 1, "Quitting skips copied files that are still waiting, and the next launch saves them")
        await relaunched.finishHistory()
    }

    private static func checkUnlocatedDrag() async throws {
        let pixels = try await ImageImport.decode(.bytes(screenshot("HARBOR LANTERN MEADOW", size: 36)))
        // Live Text did not corroborate the middle word, so its letters have no trusted position.
        let map = try await FragmentMap.recognize(in: pixels, referenceText: "HARBOR MEADOW")
        guard let line = map.firstTextBounds else { throw CheckFailure("No text in the drag fixture.") }
        let image = NSImage(cgImage: pixels, size: NSSize(width: pixels.width, height: pixels.height))
        var selected: [String] = []
        var warnings = 0
        let host = NSHostingView(rootView: SelectionCanvas(image: image, fragmentMap: map, commitFragment: { span, _ in selected.append(span.text) },
                                                           unlocatedText: { warnings += 1 }))
        let panel = NSPanel(contentRect: CGRect(x: -16000, y: -16000, width: 640, height: 200),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.contentView = host
        panel.orderBack(nil)
        defer { panel.orderOut(nil) }
        var surface: NSImageView?
        try await waitUntil("drag surface") {
            host.layoutSubtreeIfNeeded()
            surface = descendant(of: host) { $0.image === image }
            return surface != nil
        }
        guard let surface else { throw CheckFailure("No drag surface.") }
        let start = CGPoint(x: line.minX + 1, y: line.midY)
        try await drag(in: surface, image: image, from: start, to: CGPoint(x: line.minX + 60, y: line.midY))
        try await waitUntil("trusted drag") { selected.count == 1 }
        try check(warnings == 0 && "HARBOR".hasPrefix(selected[0]), "A drag over located letters selects them without a message")
        try await drag(in: surface, image: image, from: start, to: CGPoint(x: line.maxX - 1, y: line.midY))
        try await waitUntil("warning for an unlocated word") { warnings == 1 }
        try check(selected.count == 1, "A drag across letters that can't be located says so and selects nothing")
    }

    private static func checkRepair(directory: URL) async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let files = FileManager.default
        for unreadable in [false, true] {
            let folder = directory.appending(path: unreadable ? "unreadable" : "missing")
            let store = HistoryStore(directory: folder)
            var ids: [UUID] = []
            for text in ["OLDEST", "MIDDLE", "NEWEST"] {
                guard let entry = try await store.insert(pixels(text)) else { throw CheckFailure("Could not seed the repair fixture.") }
                ids.insert(entry.id, at: 0)
                try await Task.sleep(for: .milliseconds(20)) // Distinct file dates.
            }
            try store.saveSelection(SavedSelection(nativeText: "kept edit"), for: ids[2])
            let index = folder.appending(path: "index.json")
            if unreadable {
                try Data("{".utf8).write(to: index)
                // An image that can't be decoded must keep its folder and its row.
                try Data("damaged".utf8).write(to: folder.appending(path: "entry-\(ids[1])/image.png"))
            } else {
                try files.removeItem(at: index)
            }
            board.clearContents()
            let model = PanelModel(pasteboard: board, historyStore: HistoryStore(directory: folder))
            model.startHistory()
            try await waitUntil("damaged history") { model.historyNeedsRepair }
            try check(!model.historySettingsReady && !model.automaticCollection && model.historyNotice?.contains("Manage History") == true,
                      "\(unreadable ? "An unreadable" : "A missing") index explains that new copies aren’t saved")
            await model.repairHistory()
            try check(model.historySettingsReady && !model.historyNeedsRepair && model.automaticCollection && model.settingsError == nil &&
                      model.historyNotice == nil && Set(model.historyEntries.map(\.id)) == Set(ids) &&
                      (try store.selection(for: ids[2])).nativeText == "kept edit", "Repair History brings back every image and edit")
            if unreadable {
                let names = try files.contentsOfDirectory(atPath: folder.path)
                try check(names.contains { $0.hasPrefix("index-damaged-") } && names.contains("entry-\(ids[1])"),
                          "Repair sets the unreadable index aside and keeps an image it can't decode")
            } else {
                try check(model.historyEntries.map(\.id) == ids, "Repair restores the order from the saved files")
            }
            let next = try await copy("AFTER REPAIR", to: board, in: model)
            board.clearContents()
            guard board.setData(try screenshot("OLDEST"), forType: .png) else { throw CheckFailure("Private clipboard unavailable.") }
            try await waitUntil("recopied image") { model.historyEntries.first?.id == ids[2] }
            try check(model.historyEntries.count == 4 && model.historyEntries[1].id == next,
                      "After a repair, new copies are saved and a known image is not duplicated")
            await model.finishHistory()
        }

        let large = directory.appending(path: "large")
        _ = try await HistoryChecks.seedArchive(pixels("SEED IMAGE"), directory: large, count: 23, limit: 27)
        try files.removeItem(at: large.appending(path: "index.json"))
        let store = HistoryStore(directory: large)
        try await store.repairIndex()
        let repaired = try await store.snapshot()
        try check(repaired.entries.count == 23 && repaired.settings.limit == 50, "A repaired history keeps room for every recovered image")
    }

    private static func checkSearchRetry(directory: URL) async throws {
        let store = HistoryStore(directory: directory)
        guard let entry = try await store.insert(pixels("AMBER HARBOR")) else { throw CheckFailure("Could not seed the search fixture.") }
        let image = directory.appending(path: "entry-\(entry.id)/image.png")
        let aside = directory.appending(path: "aside.png")
        try FileManager.default.moveItem(at: image, to: aside)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let model = PanelModel(pasteboard: board, historyStore: store)
        model.startHistory()
        try await waitUntil("failed reading") { model.historySearch?.failedCount == 1 }
        try FileManager.default.moveItem(at: aside, to: image)
        model.historySearch?.query = "harbor"
        try await waitUntil("retried reading") { model.filteredHistoryEntries.map(\.id) == [entry.id] }
        try check(model.historySearch?.failedCount == 0, "A new search tries again to read an image that failed before")
        await model.finishHistory()
    }

    /// Opens a saved image and reports whether its text had to be read again.
    private static func open(_ id: UUID, in model: PanelModel) async throws -> Bool {
        var recognized = false
        model.selectHistory(id)
        let deadline = ContinuousClock.now + .seconds(30)
        while model.activeHistoryID != id || !model.canCopyAll {
            if case .recognizing = model.phase { recognized = true }
            guard ContinuousClock.now < deadline else { throw CheckFailure("Timed out opening a saved image.") }
            try await Task.sleep(for: .milliseconds(1))
        }
        return recognized
    }

    private static func copy(_ text: String, to board: NSPasteboard, in model: PanelModel) async throws -> UUID {
        let known = Set(model.historyEntries.map(\.id))
        board.clearContents()
        guard board.setData(try screenshot(text), forType: .png) else { throw CheckFailure("Private clipboard unavailable.") }
        try await waitUntil("capture of " + text) { model.historyEntries.first.map { !known.contains($0.id) } == true }
        return model.historyEntries[0].id
    }

    private static func pixels(_ text: String) async throws -> CGImage { try await ImageImport.decode(.bytes(screenshot(text))) }

    private static func imageFiles(_ count: Int, in directory: URL) throws -> [URL] {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return try (1...count).map { number in
            let url = directory.appending(path: "photo-\(number).png")
            try screenshot("PHOTO \(number)").write(to: url)
            return url
        }
    }

    private static func screenshot(_ text: String, size: CGFloat = 48) throws -> Data {
        guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 640, pixelsHigh: 200, bitsPerSample: 8,
                                            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                            bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: bitmap) else { throw CheckFailure("Could not draw a screenshot.") }
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = context
        NSColor.white.setFill()
        NSRect(x: 0, y: 0, width: 640, height: 200).fill()
        (text as NSString).draw(at: NSPoint(x: 40, y: 70), withAttributes: [
            .font: NSFont.systemFont(ofSize: size, weight: .medium), .foregroundColor: NSColor.black
        ])
        guard let png = bitmap.representation(using: .png, properties: [:]) else { throw CheckFailure("Could not encode a screenshot.") }
        return png
    }

    private final class Counter: Sendable {
        private let value = Mutex(0)
        var count: Int { value.withLock { $0 } }
        func add() { value.withLock { $0 += 1 } }
    }
}
