import AppKit
import SwiftUI
import Synchronization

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
        try await checkNewestOnOpen(directory: directory.appending(path: "newest"))
        try await checkEvictedEditor(directory: directory.appending(path: "evicted"))
        try await checkDeleting(directory: directory.appending(path: "delete"))
        try await checkCaptureFormats(directory: directory.appending(path: "formats"))
        try await checkSeeThroughReadAgain(directory: directory.appending(path: "see-through"))
    }

    /// Earlier builds saved an empty reading for black text on a see-through background. Opening such a picture reads it
    /// again, once in each launch, and leaves the saved picture as it was. A QR code alone is read again only once.
    private static func checkSeeThroughReadAgain(directory: URL) async throws {
        let store = HistoryStore(directory: directory)
        let address = "https://example.com/seeds"
        var ids: [UUID] = []
        for png in [try screenshot("AMBER HARBOR", background: .clear), try screenshot("", background: .clear), try seeThroughCode(address)] {
            let pixels = try await ImageImport.decode(.bytes(png))
            guard let entry = try await store.insert(pixels) else { throw CheckFailure("Could not seed a see-through picture.") }
            // As an earlier build saved them.
            _ = try store.saveNormalizedTranscript("", for: entry.id, replacing: true)
            _ = try store.saveReading(.empty(size: CGSize(width: pixels.width, height: pixels.height)), for: entry.id)
            ids.append(entry.id)
        }
        let (harbor, blank, code) = (ids[0], ids[1], ids[2])
        let original = try store.original(harbor)
        let board = NSPasteboard.forChecks()
        defer { board.releaseGlobally() }
        let documents = Counter()
        var readers = TextReaders.system
        readers.document = { pixels in
            documents.add()
            return try await ReadingTurns.shared.run { try await DocumentReader.read(pixels) }
        }
        let model = PanelModel(pasteboard: board, historyStore: HistoryStore(directory: directory), readers: readers)
        model.startHistory()
        try await waitUntil("seeded history") { Set(model.historyEntries.map(\.id)) == Set(ids) }
        func show(_ id: UUID) async throws {
            model.selectHistory(id)
            try await waitUntil("opened picture", timeout: .seconds(120)) { model.activeHistoryID == id && model.result?.document != nil }
        }
        try await show(harbor)
        try check(model.result?.analysis.transcript.contains("AMBER HARBOR") == true && model.result?.fragmentMap != nil && documents.count == 1,
                  "A see-through picture that an earlier build saved with an empty reading is read again when it is opened")
        try await waitUntil("new reading saved") {
            if case .reading(let reading)? = try? store.savedReading(for: harbor) { return !reading.lines.isEmpty }
            return false
        }
        try await waitUntil("search row") { (try? store.searchTranscriptIDs(TranscriptIndex.normalize("harbor")))?.contains(harbor) == true }
        let kept = try await store.image(for: harbor)
        try check(try store.original(harbor) == original && seesThrough(kept),
                  "Its new reading is saved and found by search, and the saved picture keeps its transparency")
        try await show(blank)
        try check(documents.count == 2 && model.result?.analysis.transcript.isEmpty == true, "A see-through picture without text is read again too")
        try await show(harbor)
        try await show(blank)
        try check(documents.count == 2, "Each is read again only once in a launch")
        try await show(code)
        try check(documents.count == 3 && model.result?.links.map(\.url.absoluteString) == [address],
                  "A see-through picture of a black QR code alone is read again too, and then gives its link")
        try await waitUntil("its reading saved") {
            if case .reading(let reading)? = try? store.savedReading(for: code) { return !reading.links.isEmpty }
            return false
        }
        await model.finishHistory()
        let relaunched = PanelModel(pasteboard: board, historyStore: HistoryStore(directory: directory), readers: readers)
        relaunched.startHistory()
        try await waitUntil("the history after a relaunch") { Set(relaunched.historyEntries.map(\.id)) == Set(ids) }
        relaunched.selectHistory(code)
        try await waitUntil("opened code", timeout: .seconds(120)) { relaunched.activeHistoryID == code && relaunched.result?.document != nil }
        try check(documents.count == 3 && relaunched.result?.links.map(\.url.absoluteString) == [address],
                  "In the next launch it opens with its link, without being read again")
        await relaunched.finishHistory()
    }

    /// Only common picture formats are read automatically, from the copied bytes and from copied files alike.
    private static func checkCaptureFormats(directory: URL) async throws {
        let image = try await pixels("FORMATS")
        func encoded(_ type: String) throws -> Data {
            let data = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(data, type as CFString, 1, nil) else {
                throw CheckFailure("No \(type) encoder.")
            }
            CGImageDestinationAddImage(destination, image, nil)
            guard CGImageDestinationFinalize(destination) else { throw CheckFailure("Could not encode \(type).") }
            return data as Data
        }
        func decodes(_ input: ImageImport.Input) async -> Bool { (try? await ImageImport.decode(input)) != nil }
        var allowed = true
        for type in ["public.png", "public.jpeg", "public.tiff", "com.compuserve.gif", "public.heic", "public.avif", "com.microsoft.bmp"] {
            allowed = await decodes(.bytes(try encoded(type))) && allowed
        }
        try check(allowed, "PNG, JPEG, TIFF, GIF, HEIC, AVIF and BMP copies are still read")
        let photoshop = try encoded("com.adobe.photoshop-image")
        var refused = true
        for data in [photoshop, try encoded("com.truevision.tga-image"), try encoded("public.jpeg-2000"), try encoded("com.ilm.openexr-image")] {
            refused = !(await decodes(.bytes(data))) && refused
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let disguised = directory.appending(path: "disguised.png")
        try photoshop.write(to: disguised)
        refused = !(await decodes(.file(disguised))) && refused
        try check(refused,
                  "Photoshop, TGA, JPEG 2000 and OpenEXR content is never decoded, also from a file named .png")

        // ImageIO reads a GIF, WebP or BMP whole before it makes it smaller.
        let side = 6400
        guard let canvas = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
                                     space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue),
              let wide = canvas.makeImage() else { throw CheckFailure("Could not draw a large picture.") }
        func encodedLarge(_ type: String) throws -> Data {
            let data = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(data, type as CFString, 1, nil) else {
                throw CheckFailure("No \(type) encoder.")
            }
            CGImageDestinationAddImage(destination, wide, nil)
            guard CGImageDestinationFinalize(destination) else { throw CheckFailure("Could not encode \(type).") }
            return data as Data
        }
        func failure(_ data: Data) async -> ImageImport.Failure? {
            do { _ = try await ImageImport.decode(.bytes(data)) } catch { return error as? ImageImport.Failure }
            return nil
        }
        var failures: [ImageImport.Failure?] = []
        for data in [try encodedLarge("com.compuserve.gif"), webP(side: side), try encodedLarge("com.microsoft.bmp")] {
            failures.append(await failure(data))
        }
        try check(failures == [.tooLarge, .tooLarge, .tooLarge],
                  "A GIF, WebP or BMP of more than 40 million pixels is refused as too large before it is read")
        try check(await failure(try encodedLarge("public.png")) == nil, "A PNG of that size is still read")

        let board = NSPasteboard.forChecks()
        defer { board.releaseGlobally() }
        func inputs() -> [ImageImport.Input] { ImageImport.historyInputs(from: board, limit: 5).inputs }
        func bytes(_ input: [ImageImport.Input]) -> Data? {
            guard input.count == 1, case .bytes(let data) = input[0] else { return nil }
            return data
        }
        let tiff = try encoded("public.tiff")
        let raw = NSPasteboardItem()
        guard raw.setData(photoshop, forType: NSPasteboard.PasteboardType("com.adobe.raw-image")), raw.setData(tiff, forType: .tiff) else {
            throw CheckFailure("Could not prepare a camera RAW item.")
        }
        board.clearContents()
        board.writeObjects([raw])
        try check(bytes(inputs()) == tiff, "A copied item with a camera RAW type and a TIFF is read from its TIFF")

        let png = try encoded("public.png")
        let files = try ["photo.psd", "photo.dng", "photo.png"].map { name in
            let url = directory.appending(path: name)
            try (name.hasSuffix(".png") ? png : photoshop).write(to: url)
            return url
        }
        board.clearContents()
        guard board.writeObjects(files as [NSURL]) else { throw CheckFailure("Could not copy the files.") }
        let copied = inputs().map { input in
            switch input {
            case .file(let url): url.lastPathComponent
            case .bytes: "bytes"
            }
        }
        try check(copied == ["photo.png"], "Copied Photoshop and camera RAW files are skipped, and a PNG file beside them is read")

        let large = NSPasteboardItem()
        guard large.setData(Data(count: 129 * 1024 * 1024), forType: .tiff), large.setData(png, forType: .png) else {
            throw CheckFailure("Could not prepare a large item.")
        }
        board.clearContents()
        board.writeObjects([large])
        try check(bytes(inputs()) == png, "An image type too large to read is passed over for the next one in the same item")

        for concealing in [false, true] {
            let provider = MarkingProvider(png: png, concealing: concealing)
            let item = NSPasteboardItem()
            guard item.setDataProvider(provider, forTypes: [.png]) else { throw CheckFailure("Could not promise an image.") }
            board.clearContents()
            board.writeObjects([item])
            let version = board.changeCount
            let found = withExtendedLifetime(provider) { inputs() }
            guard board.changeCount == version else { throw CheckFailure("Marking the copy changed the pasteboard version.") }
            if concealing {
                try check(found.isEmpty, "A copy marked concealed while its image is read is not saved")
            } else {
                try check(bytes(found) == png, "A copy whose image is provided on request is read")
            }
        }
    }

    /// A lossless WebP of one grey, as ImageIO can't write WebP. Each colour has a code of one symbol, so the pixels take no bits.
    /// ImageIO refuses a file that is far smaller than its pixels, so the rest is padding.
    private static func webP(side: Int) -> Data {
        var stream: [UInt8] = [0x2F], bits: UInt64 = 0, count: UInt64 = 0
        func put(_ value: Int, _ width: UInt64) {
            bits |= UInt64(value) << count
            count += width
            while count >= 8 { stream.append(UInt8(bits & 0xFF)); bits >>= 8; count -= 8 }
        }
        put(side - 1, 14); put(side - 1, 14); put(0, 4) // no alpha, version 0
        put(0, 3) // no transform, colour cache or meta codes
        for symbol in [128, 128, 128, 255] { put(1, 1); put(0, 1); put(1, 1); put(symbol, 8) } // green, red, blue, alpha
        put(1, 1); put(0, 3) // distance 0
        stream.append(UInt8(bits & 0xFF))
        stream += [UInt8](repeating: 0, count: side * side / 4096)
        if stream.count % 2 == 1 { stream.append(0) }
        func le32(_ value: Int) -> [UInt8] { (0..<4).map { UInt8((value >> (8 * $0)) & 0xFF) } }
        return Data(Array("RIFF".utf8) + le32(12 + stream.count) + Array("WEBPVP8L".utf8) + le32(stream.count) + stream)
    }

    /// Provides an image when asked. A password manager may mark the same copy concealed only then.
    private final class MarkingProvider: NSObject, NSPasteboardItemDataProvider {
        let png: Data
        let concealing: Bool
        init(png: Data, concealing: Bool) {
            self.png = png
            self.concealing = concealing
        }

        func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
            if concealing, let pasteboard {
                let concealed = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")
                pasteboard.addTypes([concealed], owner: nil)
                pasteboard.setData(Data(), forType: concealed)
            }
            item.setData(png, forType: type)
        }
    }

    private static func checkReopening(directory: URL) async throws {
        let board = NSPasteboard.forChecks()
        defer { board.releaseGlobally() }
        let documents = Counter()
        var readers = TextReaders.system
        readers.document = { pixels in
            documents.add()
            // One document reading at a time, as in the app.
            return try await ReadingTurns.shared.run { try await DocumentReader.read(pixels) }
        }
        let model = PanelModel(pasteboard: board, historyStore: HistoryStore(directory: directory), readers: readers)
        model.startHistory()
        let amber = try await copy("AMBER HARBOR", to: board, in: model)
        let violet = try await copy("VIOLET CANYON", to: board, in: model)
        try await waitUntil("background indexing") { model.historySearch?.indexedCount == 2 }
        try await openImage(violet, in: model)
        try await waitUntil("initial image") { model.result?.document != nil }

        for (id, text) in [(amber, "AMBER HARBOR"), (violet, "VIOLET CANYON")] {
            let repeated = try await open(id, in: model)
            try check(!repeated && model.result?.analysis.transcript.contains(text) == true,
                      "\(text) opens with the reading saved by background indexing")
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

        // Hold background indexing so the first selection has to run OCR while the user switches images.
        model.historySearch?.prioritizeEditor(true)
        let copper = try await copy("COPPER MEADOW", to: board, in: model)
        let silver = try await copy("SILVER LAGOON", to: board, in: model)
        model.selectHistory(copper)
        try await waitUntil("first selected image to start reading") { model.activeHistoryID == copper && model.result?.awaitingText == true }
        model.selectHistory(silver)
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
        let board = NSPasteboard.forChecks()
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
        try check(model.historyNotice == "Skipped 16 images from this copy.", "A limited copy reports how many images were skipped")
        try store.saveSelection(SavedSelection(nativeText: "photo note"), for: first.id)
        await model.finishHistory()

        let relaunched = PanelModel(pasteboard: board, historyStore: HistoryStore(directory: directory))
        relaunched.startHistory()
        try await waitUntil("relaunch with the same copy") { relaunched.historySettingsReady && relaunched.historyNotice != nil }
        _ = try await copy("ONE MORE", to: board, in: relaunched)
        try check(Array(relaunched.historyEntries.map(\.id).dropFirst()) == Array(kept.dropLast()) &&
                  (try store.selection(for: first.id)).nativeText == "photo note" && relaunched.historyNotice == nil,
                  "Relaunching with the same files on the clipboard keeps every image and edit")
        board.clearContents()
        guard board.writeObjects(Array(files.prefix(6)) as [NSURL]) else { throw CheckFailure("Could not copy six image files.") }
        try await waitUntil("one skipped image") { relaunched.historyNotice == "Skipped 1 image from this copy." }
        relaunched.captureClip = ClipImport.capture(from:)
        board.clearContents()
        guard board.setString("Harbour Ferries", forType: .string) else { throw CheckFailure("Could not copy a text.") }
        relaunched.opened()
        try check(relaunched.historyNotice == nil, "The line about skipped images goes with the next copy, also one of text")
        await relaunched.finishHistory()
    }

    private static func checkQuitWithQueuedFiles(directory: URL) async throws {
        let files = try imageFiles(4, in: directory.appending(path: "photos"))
        let board = NSPasteboard.forChecks()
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
        // The middle word's letters have no position, as on a line whose letters the reader couldn't place.
        var reading = try await DocumentReader.read(pixels)
        guard let index = reading.lines.firstIndex(where: { $0.text.contains("LANTERN") }),
              let lantern = reading.lines[index].text.range(of: "LANTERN") else { throw CheckFailure("The reader missed the middle word.") }
        let text = reading.lines[index].text
        let lower = text.distance(from: text.startIndex, to: lantern.lowerBound), upper = text.distance(from: text.startIndex, to: lantern.upperBound)
        for offset in lower..<upper { reading.lines[index].boxes[offset] = .null }
        let map = FragmentMap(reading)
        guard let line = map.firstTextBounds else { throw CheckFailure("No text in the drag fixture.") }
        let image = NSImage(cgImage: pixels, size: NSSize(width: pixels.width, height: pixels.height))
        var selected: [String] = []
        var warnings = 0
        let host = NSHostingView(rootView: SelectionCanvas(image: image, fragmentMap: map, commitFragment: { span, _ in selected.append(span.text) },
                                                           unlocatedText: { warnings += 1 }, zoom: CanvasZoom()))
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
        let board = NSPasteboard.forChecks()
        defer { board.releaseGlobally() }
        let files = FileManager.default
        for unreadable in [false, true] {
            let folder = directory.appending(path: unreadable ? "unreadable" : "missing")
            let store = HistoryStore(directory: folder)
            var ids: [UUID] = []
            for number in 1...20 {
                guard let entry = try await store.insert(pixels("SAVED \(number)")) else { throw CheckFailure("Could not seed the repair fixture.") }
                ids.insert(entry.id, at: 0)
                try store.saveSelection(SavedSelection(nativeText: "edit \(entry.id)"), for: entry.id)
            }
            _ = try store.setPaused(true, clipboard: HistoryClipboardVersion(board))
            try store.setKeepTime(.day)
            let index = folder.appending(path: "index.json")
            if unreadable {
                try Data("{".utf8).write(to: index)
                // An image that can't be decoded must keep its folder and its row.
                try Data("damaged".utf8).write(to: folder.appending(path: "entry-\(ids[1])/image.png"))
            } else {
                try files.removeItem(at: index)
            }
            board.clearContents()
            guard board.setData(try screenshot("COPIED WHILE PAUSED"), forType: .png) else { throw CheckFailure("Private clipboard unavailable.") }
            let model = PanelModel(pasteboard: board, historyStore: HistoryStore(directory: folder))
            model.startHistory()
            try await waitUntil("damaged history") { model.historyNeedsRepair }
            try check(!model.historySettingsReady && !model.automaticCollection && model.historyNotice?.contains("Open Settings") == true,
                      "\(unreadable ? "An unreadable" : "A missing") index explains that new copies aren’t saved")
            await model.repairHistory()
            try check(model.historySettingsReady && !model.historyNeedsRepair && !model.automaticCollection && model.settingsError == nil &&
                      model.historyNotice == nil && (try store.settings()).isPaused, "Repair leaves collection paused on disk and in the app")
            try check(Set(model.historyEntries.map(\.id)) == Set(ids) &&
                      (try ids.allSatisfy { try store.selection(for: $0).nativeText == "edit \($0)" }),
                      "Repair keeps all 20 images and edits with another image on the clipboard")
            try check(model.keepTime == .forever, "Repair has lost the pins, so no image goes for its age until the user chooses again")
            if unreadable {
                let names = try files.contentsOfDirectory(atPath: folder.path)
                try check(names.contains { $0.hasPrefix("index-damaged-") } && names.contains("entry-\(ids[1])"),
                          "Repair sets the unreadable index aside and keeps an image it can't decode")
            } else {
                try check(model.historyEntries.map(\.id) == ids, "Repair restores the order from the saved files")
            }
            await model.setAutomaticCollection(true)
            try check(model.automaticCollection && (try store.settings()).ignoredClipboard == HistoryClipboardVersion(board),
                      "Explicitly resuming collection skips the image copied while paused")
            let next = try await copy("AFTER REPAIR", to: board, in: model)
            board.clearContents()
            guard board.setData(try screenshot("SAVED 20"), forType: .png) else { throw CheckFailure("Private clipboard unavailable.") }
            try await waitUntil("recopied image") { model.historyEntries.first?.id == ids[0] }
            try check(Set(model.historyEntries.map(\.id)) == Set(ids.dropLast()).union([next]) && model.historyEntries[1].id == next,
                      "After resuming, one new copy is saved and recopying a recovered image preserves its ID")
            if unreadable {
                await model.requestClearHistory()
                await model.confirmStorageChange()
                let names = try files.contentsOfDirectory(atPath: folder.path)
                try check(model.historyEntries.isEmpty && model.settingsError == nil && !names.contains { $0.hasPrefix("index-damaged-") },
                          "Clearing the pictures also removes the index that repair set aside")
            }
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
        let board = NSPasteboard.forChecks()
        defer { board.releaseGlobally() }
        let model = PanelModel(pasteboard: board, historyStore: store)
        model.startHistory()
        try await waitUntil("failed reading") { model.historySearch?.failedCount == 1 }
        try FileManager.default.moveItem(at: aside, to: image)
        model.historySearch?.query = "harbor"
        try await waitUntil("retried reading") { model.foundImages == [entry.id] }
        try check(model.historySearch?.failedCount == 0, "A new search tries again to read an image that failed before")
        await model.finishHistory()
    }

    /// The clipboard window over a history of its own, set to open with the newest picture, as the user can choose.
    private static func window(_ reader: PanelModel, _ board: NSPasteboard, _ directory: URL) -> ClipboardModel {
        let preferences = Preferences(defaults: MemoryDefaults())
        preferences.startsWithNewestPicture = true
        return ClipboardModel(reader: reader, clips: ClipHistory(store: ClipStore(directory: directory.appending(path: "clips"))),
                              preferences: preferences, pasteboard: board)
    }

    private static func checkNewestOnOpen(directory: URL) async throws {
        let board = NSPasteboard.forChecks()
        defer { board.releaseGlobally() }
        let reader = PanelModel(pasteboard: board, historyStore: HistoryStore(directory: directory))
        let model = window(reader, board, directory)
        reader.startHistory()
        func shows(_ id: UUID) -> Bool { model.shown == id && model.pane == .reader && reader.activeHistoryID == id && reader.canCopyAll }
        let amber = try await copy("AMBER HARBOR", to: board, in: reader)
        model.opened()
        try await waitUntil("first screenshot") { shows(amber) && reader.result?.fragmentMap != nil }
        try selectFirstWord(in: reader)
        reader.editCopyPreview("amber edit")
        model.query = "amber"
        model.closed()

        let violet = try await copy("VIOLET CANYON", to: board, in: reader)
        model.opened()
        try await waitUntil("new screenshot") { shows(violet) }
        try check(model.rows.map(\.id) == [violet, amber] && !model.isSearching,
                  "Opening the window shows the new screenshot, and an old search no longer hides it")
        _ = try await copy("COPPER MEADOW", to: board, in: reader)
        try await Task.sleep(for: .milliseconds(300))
        try check(shows(violet), "A copy made while the window is open leaves the image on display alone")
        model.click(amber)
        try await waitUntil("the screenshot from before") { shows(amber) }
        try check(reader.selectionText == "amber edit", "The replaced screenshot keeps its edits")

        // Open before the copy has reached history, as a quick click on the menu bar icon does.
        model.closed()
        board.clearContents()
        guard board.setData(try screenshot("SILVER LAGOON"), forType: .png) else { throw CheckFailure("Private clipboard unavailable.") }
        model.opened()
        try await waitUntil("copy that was still being saved") {
            reader.historyEntries.count == 4 && shows(reader.historyEntries[0].id)
        }
        try check(reader.result?.analysis.transcript.contains("SILVER") == true, "A copy still being saved appears as soon as it is ready")

        // An update saves the edit in progress. A screenshot that arrives meanwhile opens first, and the edit is where it was.
        model.click(amber)
        try await waitUntil("the edit in progress") { shows(amber) }
        try await reader.finishEditingForUpdate()
        model.closed()
        await reader.finishHistory()
        let restored = PanelModel(pasteboard: board, historyStore: HistoryStore(directory: directory))
        let reopened = window(restored, board, directory)
        restored.startHistory()
        try await waitUntil("the history after an update") { restored.historyEntries.count == 4 }
        let jade = try await copy("JADE ORCHARD", to: board, in: restored)
        reopened.opened()
        try await waitUntil("the newest screenshot") { reopened.shown == jade && restored.activeHistoryID == jade }
        reopened.click(amber)
        try await waitUntil("the edit after the update") { restored.activeHistoryID == amber && restored.canCopySelection }
        try check(restored.selectionText == "amber edit", "Its picture keeps the edit, also after a newer screenshot opened")
        reopened.closed()
        await restored.finishHistory()
    }

    private static func checkEvictedEditor(directory: URL) async throws {
        let board = NSPasteboard.forChecks()
        defer { board.releaseGlobally() }
        let model = PanelModel(pasteboard: board, historyStore: HistoryStore(directory: directory))
        model.startHistory()
        let oldest = try await copy("AMBER HARBOR", to: board, in: model)
        await model.requestImageLimit(1)
        try await openImage(oldest, in: model)
        try await waitUntil("only screenshot") { model.activeHistoryID == oldest && model.result?.fragmentMap != nil }
        try selectFirstWord(in: model)
        model.editCopyPreview("only in the editor")
        _ = try await copy("VIOLET CANYON", to: board, in: model)
        try check(model.activeHistoryID == nil && model.result == nil && !model.hasSelection,
                  "A screenshot that a newer one pushes out of the history leaves the reader too, as nothing shows it any more")
        try await model.finishEditingForUpdate()
        try check(true, "so an update doesn't wait for its text")
        await model.finishHistory()
    }

    private static func checkDeleting(directory: URL) async throws {
        let board = NSPasteboard.forChecks()
        defer { board.releaseGlobally() }
        let store = HistoryStore(directory: directory)
        let reader = PanelModel(pasteboard: board, historyStore: store)
        let model = window(reader, board, directory)
        reader.startHistory()
        var ids: [UUID] = []
        for text in ["AMBER HARBOR", "VIOLET CANYON", "COPPER MEADOW"] { ids.insert(try await copy(text, to: board, in: reader), at: 0) }
        let layout = PanelLayout(icon: nil, visible: CGRect(x: -16000, y: -16000, width: 1352, height: 849))
        let host = NSHostingView(rootView: ClipboardView(model: model, layout: layout).environment(\.accessibilityEnabled, true))
        let panel = NSPanel(contentRect: CGRect(origin: CGPoint(x: -16000, y: -16000), size: layout.window.size),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.contentView = host
        panel.orderBack(nil)
        defer { panel.orderOut(nil) }
        model.opened()
        try await waitUntil("newest screenshot in the window") { reader.activeHistoryID == ids[0] && reader.canCopyAll }

        func row(_ id: UUID) -> RowMouseView? {
            host.layoutSubtreeIfNeeded()
            return descendant(of: host) { $0.id == id && !$0.isHiddenOrHasHiddenAncestor }
        }
        func delete(_ id: UUID) async throws {
            try await waitUntil("its row") { row(id) != nil }
            guard let view = row(id), let click = NSEvent.mouseEvent(with: .rightMouseDown, location: view.convert(CGPoint(x: 60, y: 30), to: nil),
                                                                     modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                                     windowNumber: panel.windowNumber, context: nil, eventNumber: 0,
                                                                     clickCount: 1, pressure: 1),
                  let menu = view.menu(for: click), let item = menu.items.firstIndex(where: { $0.title == "Delete" }) else {
                throw CheckFailure("Could not ask to delete an image.")
            }
            menu.performActionForItem(at: item)
            try await waitUntil("its row gone") { row(id) == nil }
        }
        func isOnDisk(_ id: UUID) -> Bool { FileManager.default.fileExists(atPath: directory.appending(path: "entry-\(id)").path) }
        try await delete(ids[1])
        model.undoDelete()
        try await Task.sleep(for: .milliseconds(150))
        try check(row(ids[1]) != nil && isOnDisk(ids[1]) && model.shown == ids[0], "Undo keeps the image, and the pane stays")
        try await delete(ids[1])
        // A copy that arrives first moves the rows, but the deleted image stays the same.
        ids.insert(try await copy("SILVER LAGOON", to: board, in: reader), at: 0)
        model.commitDeletion()
        try await waitUntil("deleted image") { reader.historyEntries.map(\.id) == [ids[0], ids[1], ids[3]] }
        try check(model.shown == ids[1] && reader.activeHistoryID == ids[1] && !isOnDisk(ids[2]),
                  "Deleting another image from the list removes its files and keeps the editor")
        try await delete(ids[1])
        model.commitDeletion()
        try await waitUntil("closed image") { reader.activeHistoryID == nil }
        try check(try await store.snapshot().entries.map(\.id) == [ids[0], ids[3]] && model.pane == .closed,
                  "Deleting the image on display closes the pane")
        model.closed()
        await reader.finishHistory()
    }

    /// Whether any pixel of `image` can be seen through, judged here rather than by the app.
    private static func seesThrough(_ image: CGImage) -> Bool {
        let width = image.width, height = image.height
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue), let data = context.data else { return false }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let bytes = UnsafeBufferPointer(start: data.assumingMemoryBound(to: UInt8.self), count: width * height * 4)
        return stride(from: 3, to: bytes.count, by: 4).contains { bytes[$0] < 255 }
    }

    private static func selectFirstWord(in model: PanelModel) throws {
        guard let map = model.result?.fragmentMap, let box = map.firstTextBounds,
              let word = map.word(at: CGPoint(x: box.minX + 12, y: box.midY)) else { throw CheckFailure("No word to select.") }
        model.commitFragment(word, additive: false)
    }

    /// Opens a saved image and reports whether its text had to be read again.
    private static func open(_ id: UUID, in model: PanelModel) async throws -> Bool {
        var recognized = false
        model.selectHistory(id)
        let deadline = ContinuousClock.now + .seconds(30)
        while model.activeHistoryID != id || !model.canCopyAll {
            if model.activeHistoryID == id, model.result?.awaitingText == true { recognized = true }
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

    private static func screenshot(_ text: String, size: CGFloat = 48, background: NSColor = .white) throws -> Data {
        guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 640, pixelsHigh: 200, bitsPerSample: 8,
                                            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                            bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: bitmap) else { throw CheckFailure("Could not draw a screenshot.") }
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = context
        background.setFill()
        NSRect(x: 0, y: 0, width: 640, height: 200).fill()
        (text as NSString).draw(at: NSPoint(x: 40, y: 70), withAttributes: [
            .font: NSFont.systemFont(ofSize: size, weight: .medium), .foregroundColor: NSColor.black
        ])
        guard let png = bitmap.representation(using: .png, properties: [:]) else { throw CheckFailure("Could not encode a screenshot.") }
        return png
    }

    /// A black QR code with nothing else on a transparent background, as a PNG. Only its dark modules are drawn.
    private static func seeThroughCode(_ address: String) throws -> Data {
        guard let output = CIFilter(name: "CIQRCodeGenerator", parameters: ["inputMessage": Data(address.utf8)])?.outputImage,
              let code = CIContext().createCGImage(output, from: output.extent) else { throw CheckFailure("Could not make a QR code.") }
        let side = code.width, module = 14, size = side * module + 200
        var modules = [UInt8](repeating: 255, count: side * side)
        let read = modules.withUnsafeMutableBytes { raw -> Bool in
            guard let grey = CGContext(data: raw.baseAddress, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side,
                                       space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            grey.draw(code, in: CGRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        guard read, let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { throw CheckFailure("Could not draw a QR code.") }
        context.setFillColor(CGColor(gray: 0, alpha: 1))
        // The first row in memory is the top one, and the context counts from the bottom.
        for row in 0..<side {
            for column in 0..<side where modules[row * side + column] < 128 {
                context.fill(CGRect(x: 100 + column * module, y: 100 + (side - 1 - row) * module, width: module, height: module))
            }
        }
        guard let picture = context.makeImage(), let png = NSBitmapImageRep(cgImage: picture).representation(using: .png, properties: [:])
        else { throw CheckFailure("Could not encode a QR code.") }
        return png
    }

    private final class Counter: Sendable {
        private let value = Mutex(0)
        var count: Int { value.withLock { $0 } }
        func add() { value.withLock { $0 += 1 } }
    }
}
