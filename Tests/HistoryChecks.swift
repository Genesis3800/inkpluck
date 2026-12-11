import AppKit
import ImageIO
import Observation
import UniformTypeIdentifiers

private struct HistoryFailure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

@MainActor
enum HistoryChecks {
    private static func expect(_ condition: Bool, _ message: String) throws {
        guard condition else { throw HistoryFailure(message) }
        print("PASS", message)
    }

    private static func wait(_ label: String, until condition: () -> Bool) async throws {
        try await waitUntil(label, timeout: .seconds(30), condition)
    }

    private static func variant(_ image: CGImage, number: Int) throws -> Data {
        guard let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            throw HistoryFailure("No image context")
        }
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        context.setFillColor(gray: CGFloat(number) / 255, alpha: 1)
        context.fill(CGRect(x: 2, y: 2, width: 32, height: 32))
        let data = NSMutableData()
        guard let changed = context.makeImage(),
              let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
            throw HistoryFailure("Could not generate fixture")
        }
        CGImageDestinationAddImage(destination, changed, nil)
        guard CGImageDestinationFinalize(destination) else { throw HistoryFailure("Could not write fixture") }
        return data as Data
    }

    static func run(fixture: String, directory: URL, relaunch: Bool) async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let store = HistoryStore(directory: directory)
        let model = PanelModel(pasteboard: board, historyStore: store)
        let firstData = try Data(contentsOf: URL(fileURLWithPath: fixture))
        let pixels = try await ImageImport.decode(.bytes(firstData))
        func copyImage(_ data: Data) throws {
            board.clearContents()
            guard board.setData(data, forType: .png) else { throw HistoryFailure("Private clipboard unavailable") }
        }
        func wordParts() throws -> (FragmentSpan, FragmentSpan) {
            guard let map = model.result?.fragmentMap,
                  let airway = map.word(at: CGPoint(x: 230, y: 269)), airway.text == "AIRWAY",
                  let keypad = map.word(at: CGPoint(x: 110, y: 69)), keypad.text == "KEYPAD",
                  let way = map.span(in: (airway.range.upperBound - 3)..<airway.range.upperBound),
                  let key = map.span(in: keypad.range.lowerBound..<(keypad.range.lowerBound + 3)) else {
                throw HistoryFailure("Could not locate test words")
            }
            return (way, key)
        }
        func choose(_ id: UUID) async throws {
            model.selectHistory(id)
            try await wait("selected history entry") { model.activeHistoryID == id && model.canCopyAll }
        }

        model.startHistory()
        if !relaunch {
            try copyImage(firstData)
            try await wait("unopened panel capture") { model.historyEntries.count == 1 }
            try expect(model.result == nil, "Images arrive before the panel opens")
            let first = model.historyEntries[0].id
            model.opened()
            try await wait("first image OCR") { model.result?.fragmentMap != nil }
            let (way, key) = try wordParts()
            model.commitFragment(way, additive: false)
            model.commitFragment(key, additive: true)
            model.editCopyPreview("WAY · Key")
            try model.prepareForUpdateRelaunch()
            let originalIDs = model.fragments.map(\.id)
            let originalSpans = model.fragments.map(\.span)
            model.clearAllFragments()
            try expect(try store.selection(for: first).fragments.isEmpty, "Clear All persists the empty selection")
            model.undoClearFragments()
            let restored = try store.selection(for: first).fragments
            try expect(restored.map(\.id) == originalIDs && restored.map(\.text).joined() == "WAY · Key" &&
                       restored.map(\.span) == [way, key], "Undo saves the edited fragments and original ranges in order")

            try copyImage(variant(pixels, number: 1))
            try await wait("background capture while editing") { model.historyEntries.count == 2 }
            let second = model.historyEntries[0].id
            try expect(model.activeHistoryID == first && model.selectionText == "WAY · Key" && model.fragments.map(\.id) == originalIDs,
                       "An incoming image preserves the active editor and selected fragments")
            let version = board.changeCount
            try await choose(second)
            model.changeMode(.transcript)
            let sampleRange = (model.result!.analysis.transcript as NSString).range(of: "BUFFER")
            model.selectNative("BUFFER", ranges: [sampleRange])
            try await choose(first)
            try expect(model.mode == .verify && model.fragments.map(\.id) == originalIDs && model.fragments.map(\.span) == originalSpans &&
                       model.selectionText == "WAY · Key", "Switching away and back restores ordered highlights and the edited preview")
            try expect(board.changeCount == version, "Choosing a thumbnail preserves the clipboard")

            model.dismissed()
            try copyImage(firstData)
            try await wait("repeat capture") { model.historyEntries.first?.id == first }
            try expect(model.historyEntries.count == 2 && model.selectionText == "WAY · Key", "Recopying an image reuses its saved edits")
            let concealed = NSPasteboardItem()
            _ = concealed.setData(try variant(pixels, number: 9), forType: .png)
            _ = concealed.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
            board.clearContents()
            board.writeObjects([concealed])
            await model.finishHistory()
            let snapshot = try await store.snapshot()
            try expect(snapshot.entries.count == 2 && snapshot.activeID == first, "Private items are excluded and the active image survives quit")
            // The board may still contain an older image when Inkpluck relaunches.
            try copyImage(variant(pixels, number: 1))
            let reopened = PanelModel(pasteboard: board, historyStore: store)
            reopened.startHistory()
            await reopened.finishHistory()
            let unchanged = try await store.snapshot()
            try expect(unchanged.entries.map(\.id) == snapshot.entries.map(\.id) &&
                       unchanged.entries.map(\.date) == snapshot.entries.map(\.date),
                       "Relaunching preserves the order and dates of previously captured images")
            return
        }

        model.opened()
        try await wait("cold launch restore") { model.canCopySelection && model.historyEntries.count == 2 }
        let first = model.activeHistoryID!
        let second = model.historyEntries.first { $0.id != first }!.id
        try expect(model.selectionText == "WAY · Key" && model.fragments.map(\.span.text) == ["WAY", "KEY"] &&
                   model.fragments.allSatisfy { !$0.span.boxes.isEmpty },
                   "A separate process restores ordered source highlights and the exact edited preview")
        let firstSpan = model.fragments[0].span
        try await choose(second)
        try expect(model.mode == .transcript && model.selectionText == "BUFFER" && !model.nativeRanges.isEmpty,
                   "A previous transcript selection and its mode survive restart")
        try await choose(first)
        model.copy(all: false)
        try expect(board.string(forType: .string) == "WAY · Key", "Copy Selection uses the restored fragment order")
        model.copy(all: true)
        try expect(board.string(forType: .string) == model.result?.analysis.transcript, "Copy All retains the original transcript")
        var expectedNewest = model.historyEntries.map(\.id)
        for index in 2...21 {
            let previousNewest = model.historyEntries[0].id
            try copyImage(variant(pixels, number: index))
            model.opened()
            try await wait("history entry " + String(index)) { model.historyEntries.first?.id != previousNewest }
            expectedNewest.insert(model.historyEntries[0].id, at: 0)
        }
        try expect(model.historyEntries.map(\.id) == Array(expectedNewest.prefix(20)) && !model.historyEntries.contains { $0.id == first },
                   "Exactly the latest 20 distinct images remain in capture order")
        try expect(model.activeHistoryID == first && model.selectionText == "WAY · Key" && model.fragments[0].span == firstSpan,
                   "An evicted image remains editable while it is open")
        model.editCopyPreview("WayKEY")
        do {
            try model.prepareForUpdateRelaunch()
            throw HistoryFailure("An update could discard the edited preview of an evicted image")
        } catch UpdateCheckpointError.missingImage {
            try expect(model.selectionText == "WayKEY", "Update installation preserves an unsaved, evicted selection in the editor")
        }
        try copyImage(variant(pixels, number: 22))
        await model.finishHistory()
        let snapshot = try await store.snapshot()
        try expect(snapshot.entries.count == 20 && snapshot.entries[1].id == expectedNewest[0] &&
                   !snapshot.entries.contains { $0.id == first }, "Quitting flushes the newest clipboard image and keeps the 20-image limit on disk")

        let batchModel = PanelModel(pasteboard: board, historyStore: store)
        batchModel.startHistory()
        let batch = try [23, 24].map { index in
            let item = NSPasteboardItem()
            item.setData(try variant(pixels, number: index), forType: .png)
            return item
        }
        board.clearContents()
        board.writeObjects(batch)
        await batchModel.finishHistory()
        let afterBatch = try await store.snapshot()
        let firstOfBatch = try await ImageImport.decode(.bytes(variant(pixels, number: 23)))
        let matching = try await store.insert(firstOfBatch, at: .distantPast, promoteExisting: false)
        try expect(afterBatch.entries.count == 20 && afterBatch.entries[2].id == snapshot.entries[0].id &&
                   afterBatch.entries[0].id == matching?.id,
                   "Copying two images together adds both thumbnails in their original order")
    }
}

extension HistoryChecks {
    static func settings(fixture: String, directory: URL) async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let store = HistoryStore(directory: directory)
        let original = try Data(contentsOf: URL(fileURLWithPath: fixture))
        let pixels = try await ImageImport.decode(.bytes(original))
        // A pre-settings archive has entries and an active ID, but no preferences key.
        guard let old = try await store.insert(pixels) else { throw HistoryFailure("Missing fixture entry") }
        try store.setActive(old.id)
        let index = directory.appending(path: "index.json")
        var legacy = try JSONSerialization.jsonObject(with: Data(contentsOf: index)) as! [String: Any]
        legacy.removeValue(forKey: "preferences")
        try JSONSerialization.data(withJSONObject: legacy).write(to: index, options: .atomic)

        func copyImage(_ number: Int) throws {
            let data = try variant(pixels, number: number)
            board.clearContents()
            guard board.setData(data, forType: .png) else { throw HistoryFailure("Private clipboard unavailable") }
        }
        func diskUsage() throws -> Int64 {
            var total: Int64 = 0
            for entry in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            where entry.lastPathComponent.hasPrefix("entry-") {
                for file in try FileManager.default.contentsOfDirectory(at: entry, includingPropertiesForKeys: [.fileSizeKey]) {
                    total += Int64(try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
                }
            }
            let database = directory.appending(path: "search-v1.sqlite")
            if FileManager.default.fileExists(atPath: database.path) {
                total += Int64(try database.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
            }
            return total
        }

        try await checkDeletionFailure(pixels, directory: directory.appending(path: "protected"))
        try await checkMissingIndex(pixels, directory: directory.appending(path: "missing-index"))
        try await checkLegacySelections(pixels, directory: directory.appending(path: "legacy-selections"))
        try await checkClearCustom(pixels, directory: directory.appending(path: "clear-custom"))
        try checkUpdateOffers()
        try checkQuitCheckpoint()
        try await checkFailedClearAtQuit(pixels, directory: directory.appending(path: "clear-at-quit"))
        try await checkUpdateRelaunch(pixels, directory: directory.appending(path: "update-relaunch"))
        try await checkClearDuringUpdateRestoration(pixels, directory: directory.appending(path: "clear-during-update"))
        try await checkEditsDuringCleanup(pixels, directory: directory.appending(path: "edit-during-cleanup"))
        try await checkMaximum(pixels, directory: directory.appending(path: "oversized"))
        try await checkLeftovers(pixels, directory: directory.appending(path: "leftovers"))
        try await checkInterruptedEviction(pixels, directory: directory.appending(path: "interrupted-eviction"))
        try await checkDamagedFiles(pixels, directory: directory.appending(path: "damaged-files"))
        try await checkLockedSearchCache(pixels, directory: directory.appending(path: "locked-search"))
        try await checkNoticesClear(pixels, directory: directory.appending(path: "notices"))
        let model = PanelModel(pasteboard: board, historyStore: store)
        model.opened()
        try await wait("legacy image") { model.historySettingsReady && model.result?.fragmentMap != nil }
        try expect(model.imageLimit == 20 && model.automaticCollection && model.activeHistoryID == old.id,
                   "Build 4 history opens with the previous image, automatic collection, and a limit of 20")
        await model.requestImageLimit(50)
        try expect(model.imageLimit == 50 && model.storageConfirmation == nil, "Raising the limit takes effect without confirmation")
        await model.requestImageLimit(27)
        await model.requestImageLimit(0)
        try expect(model.imageLimit == 27, "A custom limit is accepted and zero cannot replace it")
        guard let word = model.result?.fragmentMap?.word(at: CGPoint(x: 230, y: 269)) else { throw HistoryFailure("Missing word") }
        model.commitFragment(word, additive: false)
        model.editCopyPreview("edited")
        for count in 2...5 {
            try copyImage(count)
            model.opened()
            try await wait("copied image") { model.historyEntries.count == count }
        }
        try await wait("search storage accounting") {
            model.historySearch?.indexedCount == model.historyEntries.count && model.storageBytes == (try? diskUsage())
        }
        try expect(model.storageBytes == diskUsage(), "Storage usage matches the saved originals, thumbnails, edits, and OCR index on disk")

        await model.requestImageLimit(2)
        try expect(model.storageConfirmation?.removedCount == 3 && model.imageLimit == 27,
                   "Reducing the limit previews the exact removal count before changing anything")
        model.cancelStorageChange()
        try expect(model.historyEntries.count == 5 && model.imageLimit == 27, "Cancel preserves all five images and the old limit")

        await model.requestImageLimit(2)
        try copyImage(6)
        model.opened()
        try await wait("copy during trim") { model.historyEntries.count == 6 }
        await model.confirmStorageChange()
        try expect(model.historyEntries.count == 6 && model.storageConfirmation?.removedCount == 4,
                   "A copy arriving during confirmation requires a fresh trim decision")
        let keep = Array(model.historyEntries.prefix(2).map(\.id))
        await model.confirmStorageChange()
        try expect(model.imageLimit == 2 && model.historyEntries.map(\.id) == keep &&
                   model.activeHistoryID == old.id && model.selectionText == "edited",
                   "Confirmed trim retains the newest images and the open editor with its edits")
        try await wait("size after trim") { model.storageBytes == (try? diskUsage()) }
        try expect(model.storageBytes == diskUsage(), "Trimming releases the removed images’ disk usage")

        await model.setAutomaticCollection(false)
        try copyImage(7)
        model.opened()
        try await Task.sleep(for: .milliseconds(450))
        try expect(!model.automaticCollection && model.historyEntries.map(\.id) == keep,
                   "Paused collection ignores copied images even with the panel open")
        model.clearAllFragments()
        try expect(model.canUndoClearFragments, "The current image can undo a clear even after history eviction")
        model.selectHistory(keep[0])
        try await wait("open history while paused") { model.canCopyAll && model.activeHistoryID == keep[0] }
        model.undoClearFragments()
        try expect(!model.canUndoClearFragments && model.fragments.isEmpty, "Opening another history entry expires the previous image’s Undo")
        try expect(!model.automaticCollection && model.historyEntries.map(\.id) == keep,
                   "Opening a saved image while collection is paused preserves its history position")
        let pausedIDs = model.historyEntries.map(\.id)
        await model.finishHistory()

        let reopened = PanelModel(pasteboard: board, historyStore: store)
        reopened.opened()
        try await wait("preferences after relaunch") { reopened.historySettingsReady && reopened.canCopyAll }
        try expect(!reopened.automaticCollection && reopened.imageLimit == 2 && reopened.historyEntries.map(\.id) == pausedIDs,
                   "Collection and the image limit survive a fresh model and archive reload")
        await reopened.setAutomaticCollection(true)
        reopened.opened()
        try await Task.sleep(for: .milliseconds(450))
        try expect(reopened.historyEntries.map(\.id) == pausedIDs, "Resuming does not import an image copied during the pause")
        try copyImage(8)
        reopened.opened()
        try await wait("resumed collection") { reopened.historyEntries.first?.id != pausedIDs.first }

        await reopened.requestClearHistory()
        reopened.cancelStorageChange()
        try expect(reopened.historyEntries.count == 2 && reopened.canCopyAll, "Canceling Clear History keeps the archive and editor open")
        await reopened.requestClearHistory()
        let previousIDs = Set(reopened.historyEntries.map(\.id))
        try copyImage(9)
        reopened.opened()
        try await wait("copy during clear") { Set(reopened.historyEntries.map(\.id)) != previousIDs }
        await reopened.confirmStorageChange()
        try expect(reopened.storageConfirmation?.removedCount == 2 && reopened.historyEntries.count == 2,
                   "Clear requires a new decision when the affected images change but their count stays the same")
        let boardVersion = board.changeCount
        await reopened.confirmStorageChange()
        try expect(reopened.historyEntries.isEmpty && reopened.result == nil && !reopened.canCopyAll && board.changeCount == boardVersion,
                   "Confirmed Clear empties history and closes the editor while preserving the clipboard")
        try await wait("clear search storage") { reopened.storageBytes == 0 }
        try expect(reopened.storageBytes == 0 && diskUsage() == 0, "Clearing removes saved images, thumbnails, and edits from disk")
        await reopened.finishHistory()

        let cleared = PanelModel(pasteboard: board, historyStore: store)
        cleared.opened()
        try await wait("cleared archive ready") { cleared.historySettingsReady }
        try await Task.sleep(for: .milliseconds(450))
        try expect(cleared.historyEntries.isEmpty && cleared.result == nil, "A restart cannot reimport the just-cleared clipboard image")
        try copyImage(9)
        cleared.opened()
        try await wait("a fresh copy after Clear") { cleared.historyEntries.count == 1 }
        try expect(cleared.imageLimit == 2, "A new copy of the same image is collected after Clear")
        await cleared.requestImageLimit(27)
        for number in 10...30 {
            try copyImage(number)
            cleared.opened()
        }
        await cleared.finishHistory()
        let enlarged = try await store.snapshot()
        try expect(cleared.historyEntries.count == 22 && enlarged.entries.count == 22 && enlarged.settings.limit == 27,
                   "A custom limit above 20 is honored by both the sidebar and the persisted archive")
    }

    private static func checkUpdateOffers() throws {
        func artifact(_ file: String, signature: String) -> UpdateArtifact {
            let properties: NSDictionary = [
                "sparkle:version": "18",
                "enclosure": ["sparkle:edSignature": signature]
            ]
            return UpdateArtifact(fileURL: URL(string: "https://example.com/" + file), properties: properties)
        }
        let original = artifact("18.dmg", signature: "original")
        var guardState = UpdateOfferRecheck()
        func startRecheck() throws {
            guardState.request(original)
            guard guardState.finishCycle() else { throw HistoryFailure("Install did not request a fresh check") }
        }

        try startRecheck()
        // A withdrawn or unavailable feed ends the check without delivering a replacement item.
        try expect(!guardState.finishCycle() && guardState.evaluate(original, freshSignedCheck: true) == .present,
                   "An ended recheck discards prior approval even if the original release reappears")
        try startRecheck()
        try expect(guardState.evaluate(original, freshSignedCheck: false) == .reject,
                   "A cached or unverified offer cannot authorize the download")
        for changed in [artifact("other.dmg", signature: "original"), artifact("18.dmg", signature: "replaced")] {
            try startRecheck()
            try expect(guardState.evaluate(changed, freshSignedCheck: true) == .present,
                       "A changed URL or signature at the same build requires new user approval")
        }
        try startRecheck()
        let same = artifact("18.dmg", signature: "original")
        try expect(guardState.evaluate(same, freshSignedCheck: true) == .install &&
                   guardState.evaluate(same, freshSignedCheck: true) == .present,
                   "An identical, freshly verified release uses the install approval exactly once")
    }

    private static func checkQuitCheckpoint() throws {
        let checkpoint = UpdateEditorCheckpoint()
        var complete: (@MainActor (Bool) -> Void)?
        var attempts = 0
        var replies: [Bool] = []
        var recorded: String?
        func requestQuit(build: String?) -> Bool {
            checkpoint.checkpointForQuit(preparedBuild: build, start: { done in
                attempts += 1
                complete = done
            }, recordBuild: { recorded = $0 }, reply: { replies.append($0) })
        }
        try expect(!requestQuit(build: nil) && attempts == 0 && recorded == nil && replies.isEmpty,
                   "Ordinary Quit without a prepared update takes the normal termination path")
        try expect(requestQuit(build: "18") && requestQuit(build: "18") && attempts == 1 &&
                   recorded == nil && replies.isEmpty, "Quit at Ready waits for one editor checkpoint")
        complete?(false)
        try expect(replies == [false, false] && recorded == nil, "A failed save vetoes Quit and records no install")
        try expect(requestQuit(build: "18") && attempts == 2, "Quit retries the save after the failure")
        complete?(true)
        try expect(replies == [false, false, true] && recorded == "18",
                   "Quit records the prepared build only after the editor checkpoint succeeds")
        recorded = nil
        replies = []
        try expect(requestQuit(build: "18") && attempts == 3 && replies.isEmpty,
                   "A later Quit checkpoints new edits even after an earlier successful save")
        complete?(false)
        try expect(replies == [false] && recorded == nil,
                   "A save failure after earlier success still vetoes the current Quit")
        _ = requestQuit(build: "18")
        complete?(true)
        try expect(attempts == 4 && replies == [false, true] && recorded == "18",
                   "Retry after the later veto checkpoints and records the update")
        _ = checkpoint.reset()
        recorded = nil
        replies = []
        _ = requestQuit(build: "19")
        let cancelled = complete
        try expect(checkpoint.reset() && replies == [false],
                   "Cancelling the update while its save is pending releases a waiting Quit")
        _ = requestQuit(build: "20")
        cancelled?(true)
        try expect(replies == [false] && recorded == nil,
                   "A late result from the cancelled save cannot authorize another update")
        complete?(true)
        try expect(replies == [false, true] && recorded == "20",
                   "Only the new attempt can allow Quit after cancellation")
    }

    private static func checkFailedClearAtQuit(_ pixels: CGImage, directory: URL) async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let store = HistoryStore(directory: directory)
        guard let id = try await store.insert(pixels)?.id else { throw HistoryFailure("Missing quit fixture") }
        let model = PanelModel(pasteboard: board, historyStore: store)
        model.opened()
        try await wait("image for Clear All at Quit") { model.canCopyAll && model.result?.fragmentMap != nil }
        guard let word = model.result?.fragmentMap?.word(at: CGPoint(x: 230, y: 269)) else {
            throw HistoryFailure("Missing quit selection")
        }
        model.commitFragment(word, additive: false)
        model.editCopyPreview("older text on disk")
        let file = directory.appending(path: "entry-\(id)/selection.json")
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: file.path)
        defer { try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: file.path) }
        model.clearAllFragments()
        try expect(model.selectionText.isEmpty && model.historyNotice != nil &&
                   (try store.selection(for: id)).fragments.map(\.text).joined() == "older text on disk",
                   "A failed Clear All save leaves the editor empty and the older draft on disk")
        var blocked = false
        do { try await model.finishEditingForUpdate() } catch { blocked = true }
        try expect(blocked, "Quit at Ready vetoes an unsaved clear even with no visible selection")
        try FileManager.default.setAttributes([.immutable: false], ofItemAtPath: file.path)
        try await model.finishEditingForUpdate()
        let restored = try HistoryStore(directory: directory).selection(for: id)
        try expect(restored.fragments.isEmpty && restored.nativeText.isEmpty,
                   "Retrying Quit saves the cleared draft so the old text cannot return on reopen")
        await model.finishHistory()
    }

    private static func checkUpdateRelaunch(_ pixels: CGImage, directory: URL) async throws {
        enum ClipboardTiming: String, CaseIterable {
            case enqueued, unpolled, afterSuspension
        }

        let incoming = try variant(pixels, number: 1)
        let incomingImage = try await ImageImport.decode(.bytes(incoming))
        for timing in ClipboardTiming.allCases {
            let board = NSPasteboard.withUniqueName()
            defer { board.releaseGlobally() }
            func copyImage(_ data: Data) throws {
                board.clearContents()
                guard board.setData(data, forType: .png) else { throw HistoryFailure("Private clipboard unavailable") }
            }

            let archive = directory.appending(path: timing.rawValue)
            let store = HistoryStore(directory: archive)
            guard let entry = try await store.insert(pixels) else { throw HistoryFailure("Missing update fixture") }
            let model = PanelModel(pasteboard: board, historyStore: store)
            model.opened()
            try await wait("update fixture") { model.result?.fragmentMap != nil }
            await model.requestImageLimit(1)
            guard model.imageLimit == 1, let word = model.result?.fragmentMap?.word(at: CGPoint(x: 230, y: 269)) else {
                throw HistoryFailure("Missing update word or limit")
            }
            model.commitFragment(word, additive: false)
            model.editCopyPreview("keep this edit")
            if timing != .afterSuspension { try copyImage(incoming) }
            if timing == .enqueued {
                model.opened() // Runs the clipboard check synchronously and queues the capture.
                do {
                    try await model.finishEditingForUpdate()
                    throw HistoryFailure("Update accepted a draft evicted by a queued capture")
                } catch UpdateCheckpointError.missingImage {
                    try expect(model.activeHistoryID == entry.id && model.selectionText == "keep this edit",
                               "Eviction by an enqueued capture cancels relaunch and keeps the editor")
                }
                await model.finishHistory()
                continue
            }

            try await model.finishEditingForUpdate()
            if timing == .afterSuspension {
                try copyImage(variant(pixels, number: 2))
                try copyImage(incoming)
            }
            await model.finishHistory()

            let updatedStore = HistoryStore(directory: archive)
            let checkpoint = try await updatedStore.snapshot()
            let copiedWhen = timing == .unpolled ? "before suspension" : "after suspension"
            try expect(checkpoint.activeID == entry.id && checkpoint.entries.map(\.id) == [entry.id],
                       "The old app preserves the checkpoint with an unread image copied \(copiedWhen)")

            let relaunched = PanelModel(pasteboard: board, historyStore: updatedStore)
            relaunched.startHistory(restoringAfterUpdate: true)
            try await wait("updated editor and clipboard copied \(copiedWhen)") {
                relaunched.canCopySelection && relaunched.historyEntries.contains { $0.id != entry.id }
            }
            let captured = try await updatedStore.insert(incomingImage, at: .distantPast, promoteExisting: false)
            try expect(relaunched.activeHistoryID == entry.id && relaunched.selectionText == "keep this edit" &&
                       relaunched.historyEntries.count == 1 && relaunched.historyEntries.first?.id == captured?.id,
                       "Update restores the draft before capturing the latest image copied \(copiedWhen)")
            await relaunched.finishHistory()
        }
    }

    private static func checkClearDuringUpdateRestoration(_ pixels: CGImage, directory: URL) async throws {
        #if compiler(>=6.4)
        guard #available(macOS 27.0, *) else { return }
        let store = HistoryStore(directory: directory)
        guard let entry = try await store.insert(pixels) else { throw HistoryFailure("Missing update fixture") }
        try store.setActive(entry.id)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let model = PanelModel(pasteboard: board, historyStore: store)

        // Start the clear as soon as its row is available, before the history callback starts OCR.
        withObservationTracking(options: [.didSet]) {
            _ = model.historySettingsReady
        } onChange: { _ in
            MainActor.assumeIsolated {
                _ = Task.immediate(name: "Clear history before restoring editor") { @MainActor in
                    await model.requestClearHistory()
                    await model.confirmStorageChange()
                }
            }
        }
        model.startHistory(restoringAfterUpdate: true)
        try await wait("clear during update restoration") {
            model.historySettingsReady && model.historyEntries.isEmpty && !model.isChangingHistory
        }
        guard model.result == nil, model.activeHistoryID == nil else {
            throw HistoryFailure("Clearing during update restoration left the editor open")
        }

        board.clearContents()
        guard board.setData(try variant(pixels, number: 1), forType: .png) else {
            throw HistoryFailure("Private clipboard unavailable")
        }
        // The normal quit flush polls immediately. The editor stays closed throughout the check.
        await model.finishHistory()
        let saved = try await store.snapshot()
        try expect(saved.entries.count == 1 && saved.entries.first?.id != entry.id,
                   "Clearing history during update restoration resumes clipboard capture")
        #endif
    }

    private static func checkClearCustom(_ pixels: CGImage, directory: URL) async throws {
        let ids = try await seedArchive(pixels, directory: directory, count: 14, limit: 27) // oldest first
        let store = HistoryStore(directory: directory)
        for id in ids { _ = try store.saveTranscript("AIRWAY", for: id) }
        let first = ids[0]
        try store.setActive(first)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let model = PanelModel(pasteboard: board, historyStore: store)
        model.opened()
        try await wait("oldest screenshot in editor") { model.activeHistoryID == first && model.result?.fragmentMap != nil }
        guard let word = model.result?.fragmentMap?.word(at: CGPoint(x: 230, y: 269)) else { throw HistoryFailure("Missing word") }
        model.commitFragment(word, additive: false)
        model.editCopyPreview("Retained edit")
        let fragmentIDs = model.fragments.map(\.id)

        let frozen = model.historyEntries
        for number in [-1, 0, ids.count + 1, Int.max] {
            model.requestClearCustom(number...number, in: frozen)
            try expect(model.storageConfirmation == nil && model.historyEntries.count == 14,
                       "Invalid image number \(number) cannot start a deletion")
        }
        model.requestClearCustom(1...1, in: frozen)
        try expect(model.storageConfirmation?.plan.affectedIDs == [ids[13]],
                   "Number one identifies the most recently copied screenshot")
        model.cancelStorageChange()
        try expect(try store.indexedTranscriptIDs() == Set(ids) && model.historyEntries.map(\.id) == Array(ids.reversed()),
                   "Canceling numbered cleanup preserves history and its search index")

        // Re-copy between the first keystroke and the confirmation request.
        let png = try Data(contentsOf: directory.appending(path: "entry-\(first)/image.png"))
        board.clearContents()
        guard board.setData(png, forType: .png) else { throw HistoryFailure("Private clipboard unavailable") }
        model.opened()
        try await wait("oldest screenshot promoted by recopy") { model.historyEntries.first?.id == first }
        let version = board.changeCount
        model.requestClearCustom(9...13, in: frozen)
        let removed = Set(ids[1...5])
        try expect(model.storageConfirmation?.plan.affectedIDs == removed &&
                   model.storageConfirmation?.numberedEntries.map(\.number) == Array(9...13) &&
                   model.storageConfirmation?.numberedEntries.map(\.entry.id) == Array(ids[1...5].reversed()),
                   "An inclusive middle range confirms the five originally numbered thumbnails after a re-copy")
        await model.confirmStorageChange()
        let kept = [first] + ids.dropFirst(6).reversed()
        let saved = try await store.snapshot()
        try expect(saved.entries.map(\.id) == kept && saved.settings.limit == 27 && model.imageLimit == 27,
                   "One-time cleanup retains the nine unselected screenshots in order and preserves the saved limit")
        try expect(model.activeHistoryID == first && model.fragments.map(\.id) == fragmentIDs &&
                   model.selectionText == "Retained edit" && board.changeCount == version &&
                   (try store.selection(for: first)).fragments.map(\.text).joined() == "Retained edit",
                   "The retained image keeps its editor, saved edits and clipboard contents")
        let files = FileManager.default
        try expect(try store.searchTranscriptIDs("airway") == Set(kept) && removed.allSatisfy {
            !files.fileExists(atPath: directory.appending(path: "entry-\($0)").path)
        }, "Removed originals, thumbnails and search records disappear while retained images remain searchable")

        let oldest = ids[6]
        model.selectHistory(oldest)
        try await wait("editing the next oldest image") { model.activeHistoryID == oldest && model.canCopyAll }
        let deliveredBatch = HistoryClipboardVersion(board)
        try expect(try store.settings().ignoredClipboard == deliveredBatch,
                   "Partial cleanup remembers the clipboard batch already delivered")
        let previousDate = model.historyEntries.first?.date
        let pendingVersion = board.clearContents() // The owner will publish its PNG after confirmation.
        let last = kept.count
        model.requestClearCustom(last...last, in: model.historyEntries)
        await model.confirmStorageChange()
        try expect(model.activeHistoryID != oldest && model.historyEntries.map(\.id) == Array(kept.dropLast()),
                   "Removing the displayed oldest image leaves only the eight surviving entries")
        try expect(try store.settings().ignoredClipboard == deliveredBatch,
                   "Partial cleanup does not suppress an undelivered clipboard version")
        guard board.setData(png, forType: .png), board.changeCount == pendingVersion else {
            throw HistoryFailure("Could not complete the pending clipboard copy")
        }
        try await wait("late clipboard image accepted after partial cleanup") {
            model.historyEntries.first?.id == first && model.historyEntries.first?.date != previousDate
        }
        guard let nextOldest = model.historyEntries.last?.id else { throw HistoryFailure("Missing oldest image") }
        model.selectHistory(nextOldest)
        try await wait("opening image before external removal") { model.activeHistoryID == nextOldest && model.canCopyAll }
        let beforeExternal = model.historyEntries
        model.requestClearCustom(1...8, in: beforeExternal)
        // Another running copy can remove an image while this confirmation sheet is open.
        let other = HistoryStore(directory: directory)
        let one = HistoryChange.clearCustom(8...8).plan(for: beforeExternal.map(\.id))
        _ = try other.apply(one, clipboard: HistoryClipboardVersion(board), requestedAt: .now)
        await model.confirmStorageChange()
        try expect(model.historyEntries.count == 7 && model.storageConfirmation == nil && model.settingsError != nil,
                   "Losing a confirmed target cancels the entire batch without deleting the seven survivors")
        try expect(model.activeHistoryID == nil && model.result == nil && !model.canCopyAll,
                   "An image already deleted by another copy closes after the stale request")
        model.requestClearCustom(1...8, in: beforeExternal)
        try expect(model.storageConfirmation == nil && model.settingsError != nil,
                   "Missing targets are rejected even before a confirmation is presented")
        model.requestClearCustom(1...7, in: model.historyEntries)
        await model.confirmStorageChange()
        try expect(model.historyEntries.isEmpty && model.result == nil && model.imageLimit == 27 && board.changeCount == pendingVersion,
                   "Clearing exactly the remaining count empties the editor and archive and preserves the limit")
        await model.finishHistory()
        let reopened = PanelModel(pasteboard: board, historyStore: HistoryStore(directory: directory))
        reopened.startHistory()
        await reopened.finishHistory()
        try expect(try await store.snapshot().entries.isEmpty && store.indexedTranscriptIDs().isEmpty,
                   "Relaunch after clearing all by count cannot restore the old clipboard image or search results")

        let externalDirectory = directory.appending(path: "external-clear")
        let pair = try await seedArchive(pixels, directory: externalDirectory, count: 2, limit: 20)
        let externalStore = HistoryStore(directory: externalDirectory)
        try externalStore.setActive(pair[1])
        let emptyBoard = NSPasteboard.withUniqueName()
        defer { emptyBoard.releaseGlobally() }
        let reviewing = PanelModel(pasteboard: emptyBoard, historyStore: externalStore)
        reviewing.opened()
        try await wait("opening the newer image before external clear") { reviewing.activeHistoryID == pair[1] && reviewing.canCopyAll }
        reviewing.requestClearCustom(2...2, in: reviewing.historyEntries)
        // The selected image is re-copied and another image arrives while confirmation is open.
        let recopy = try await externalStore.insert(pixels)
        let newPixels = try await ImageImport.decode(.bytes(variant(pixels, number: 52)))
        guard let newImage = try await externalStore.insert(newPixels) else { throw HistoryFailure("Missing concurrent capture") }
        await reviewing.confirmStorageChange()
        try expect(recopy?.id == pair[0] && reviewing.historyEntries.map(\.id) == [newImage.id, pair[1]] &&
                   reviewing.activeHistoryID == pair[1] && reviewing.settingsError == nil,
                   "After capture and promotion only the originally confirmed image is removed")
        reviewing.requestClearCustom(1...1, in: reviewing.historyEntries)
        let all = HistoryChange.clear.plan(for: reviewing.historyEntries.map(\.id))
        _ = try externalStore.apply(all, clipboard: HistoryClipboardVersion(emptyBoard), requestedAt: .now)
        await reviewing.confirmStorageChange()
        try expect(reviewing.historyEntries.isEmpty && reviewing.storageConfirmation == nil &&
                   reviewing.activeHistoryID == nil && reviewing.result == nil && !reviewing.canCopyAll,
                   "An externally emptied archive closes the editor even when the newer open image was outside the original request")
        await reviewing.finishHistory()
    }

    private static func checkEditsDuringCleanup(_ pixels: CGImage, directory: URL) async throws {
        let ids = try await seedArchive(pixels, directory: directory, count: 3, limit: 20)
        let survivor = ids[2]
        let store = HistoryStore(directory: directory)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let history = ImageHistory(store: store, pasteboard: board)
        history.search.prioritizeEditor(true)
        history.start {}
        try await wait("loading history for concurrent edits") { history.isReady }
        for quitting in [false, true] {
            let previous = try store.selection(for: survivor).nativeText
            let last = history.entries.count
            let plan = history.plan(.clearCustom(last...last))
            let cleanup = Task.immediate { try await history.apply(plan) }
            let text = quitting ? "Saved at quit" : "Saved after cleanup"
            history.save(SavedSelection(nativeText: "First edit"), for: survivor)
            history.save(SavedSelection(nativeText: text), for: survivor)
            try expect(history.draft(for: survivor).nativeText == text && (try store.selection(for: survivor)).nativeText == previous,
                       "Edits are immediately available in memory while cleanup owns the writer")
            if quitting { await history.finish() }
            let outcome = try await cleanup.value
            try expect(outcome == .applied && (try store.selection(for: survivor)).nativeText == text,
                       quitting ? "Quitting during cleanup preserves the latest edit" : "Cleanup persists the latest surviving edit")
        }
    }

    static func seedArchive(_ pixels: CGImage, directory: URL, count: Int, limit: Int) async throws -> [UUID] {
        let store = HistoryStore(directory: directory)
        guard let seed = try await store.insert(pixels, at: .distantPast) else { throw HistoryFailure("Missing legacy image") }
        let index = directory.appending(path: "index.json")
        var archive = try JSONSerialization.jsonObject(with: Data(contentsOf: index)) as! [String: Any]
        var records = archive["entries"] as! [[String: Any]]
        let files = FileManager.default
        let seedFolder = directory.appending(path: "entry-\(seed.id)")
        // Share immutable fixture pixels so large history tests stay inexpensive.
        var ids = [seed.id]
        for number in 1..<count {
            let id = UUID()
            let folder = directory.appending(path: "entry-\(id)")
            try files.createDirectory(at: folder, withIntermediateDirectories: false)
            for name in ["image.png", "thumbnail.png"] {
                try files.linkItem(at: seedFolder.appending(path: name), to: folder.appending(path: name))
            }
            ids.append(id)
            records.append(["id": id.uuidString, "date": Double(number), "fingerprint": "fixture-\(number)"])
        }
        archive["entries"] = Array(records.reversed())
        archive["preferences"] = ["limit": limit, "isPaused": false]
        try JSONSerialization.data(withJSONObject: archive).write(to: index, options: .atomic)
        return ids
    }

    private static func checkMaximum(_ pixels: CGImage, directory: URL) async throws {
        let ids = try await seedArchive(pixels, directory: directory, count: 501, limit: 1000)
        let seedID = ids[0]
        let index = directory.appending(path: "index.json")
        let seedFolder = directory.appending(path: "entry-\(seedID)")
        let store = HistoryStore(directory: directory)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let model = PanelModel(pasteboard: board, historyStore: store)
        model.startHistory()
        try await wait("oversized history migration") { model.historySettingsReady }
        try expect(model.imageLimit == 499 && model.historyEntries.count == 501 && model.needsHistoryTrim,
                   "An oversized legacy archive adopts the 499 limit and preserves its images for review")
        let saved = try JSONSerialization.jsonObject(with: Data(contentsOf: index)) as! [String: Any]
        try expect((saved["preferences"] as? [String: Any])?["limit"] as? Int == 499,
                   "The upgraded image limit is persisted")
        await model.requestImageLimit(500)
        try expect(model.imageLimit == 499 && model.storageConfirmation == nil, "Settings rejects a custom limit of 500")
        let stamp = HistoryClipboardVersion(board)
        for bad in [0, 500, Int.max] {
            let proposal = HistoryChange.limit(bad).plan(for: model.historyEntries.map(\.id))
            do {
                _ = try store.apply(proposal, clipboard: stamp, requestedAt: .now)
                throw HistoryFailure("Archive accepted invalid limit")
            } catch is CocoaError { }
        }
        try expect(try store.settings().limit == 499, "The on-disk store enforces both ends of the 1–499 range")
        let different = try await ImageImport.decode(.bytes(variant(pixels, number: 75)))
        let blocked = try await store.insert(different)
        let beforeApproval = try await store.snapshot()
        try expect(blocked == nil && beforeApproval.entries.count == 501,
                   "A new capture cannot silently trim an oversized library before confirmation")
        board.clearContents()
        let source = try Data(contentsOf: seedFolder.appending(path: "image.png"))
        guard board.setData(source, forType: .png) else { throw HistoryFailure("Private clipboard unavailable") }
        try await wait("legacy duplicate promotion") { model.historyEntries.first?.id == seedID }
        try expect(model.historyEntries.count == 501, "Promoting a duplicate preserves all legacy rows in the sidebar")
        await model.requestImageLimit(499)
        try expect(model.storageConfirmation?.removedCount == 2, "Trimming 501 images to 499 previews two removals")
        model.cancelStorageChange()
        try expect(model.historyEntries.count == 501, "Cancel preserves the entire oversized archive")
        let retained = Array(model.historyEntries.prefix(499).map(\.id))
        await model.requestImageLimit(499)
        await model.confirmStorageChange()
        try expect(!model.needsHistoryTrim && model.historyEntries.map(\.id) == retained,
                   "Confirm retains exactly the newest 499 images")
        board.clearContents()
        guard board.setData(try variant(pixels, number: 75), forType: .png) else { throw HistoryFailure("Private clipboard unavailable") }
        try await wait("capture at the maximum") { model.historyEntries.first?.id != retained.first }
        try expect(model.historyEntries.count == 499 && model.historyEntries.dropFirst().map(\.id) == Array(retained.dropLast()),
                   "A capture at capacity replaces exactly the oldest image")
        await model.finishHistory()
        let restarted = try await HistoryStore(directory: directory).snapshot()
        try expect(restarted.settings.limit == 499 && restarted.entries.map(\.id) == model.historyEntries.map(\.id),
                   "Relaunch preserves all 499 retained rows in order")
        try await checkConcurrentScan(directory: directory, before: restarted)
    }

    private static func checkConcurrentScan(directory: URL, before: HistoryStore.Snapshot) async throws {
        guard let first = before.entries.first, let last = before.entries.last, first.id != last.id else {
            throw HistoryFailure("Missing scan fixtures")
        }
        let writer = HistoryStore(directory: directory)
        let reader = HistoryStore(directory: directory)
        let untouchedBytes = before.usedBytes - first.byteCount - last.byteCount
        var sizes = [first.byteCount, last.byteCount]
        var committedSizes: Set<[Int64]> = [sizes]
        async let reading = reader.snapshot()
        for length in 1...40 {
            let draft = SavedSelection(nativeText: String(repeating: "x", count: length))
            for (position, entry) in [first, last].enumerated() {
                guard let saved = try writer.saveSelection(draft, for: entry.id) else { throw HistoryFailure("Draft was lost") }
                sizes[position] = saved.bytes
                committedSizes.insert(sizes)
            }
            try await Task.sleep(for: .milliseconds(2))
        }
        let observed = try await reading
        guard let firstSize = observed.entries.first?.byteCount, let lastSize = observed.entries.last?.byteCount else {
            throw HistoryFailure("Snapshot lost the edited rows")
        }
        try expect(committedSizes.contains([firstSize, lastSize]) && observed.usedBytes == untouchedBytes + firstSize + lastSize,
                   "A scan overlapping edits reports a combination of file sizes that existed together")
        async let clearingScan = reader.snapshot()
        let board = HistoryClipboardVersion(board: "fixture", boot: "fixture", version: 1)
        let clear = HistoryChange.clear.plan(for: before.entries.map(\.id))
        _ = try writer.apply(clear, clipboard: board, requestedAt: .now)
        let concurrent = try await clearingScan
        let after = try await reader.snapshot()
        try expect((concurrent.entries.isEmpty || concurrent.entries.map(\.id) == before.entries.map(\.id)) &&
                   after.entries.isEmpty && after.usedBytes == 0,
                   "A concurrent Clear leaves no partially removed rows or restored thumbnails")
    }

    private static func checkMissingIndex(_ pixels: CGImage, directory: URL) async throws {
        let store = HistoryStore(directory: directory)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        try expect(try await store.snapshot().entries.isEmpty, "A first launch with no index opens empty history")
        let secondImage = try await ImageImport.decode(.bytes(variant(pixels, number: 2)))
        guard let first = try await store.insert(pixels), let second = try await store.insert(secondImage) else {
            throw HistoryFailure("Could not populate the missing-index fixture")
        }
        let draft = SavedSelection(nativePreview: "retained correction")
        try store.saveSelection(draft, for: first.id)
        let index = directory.appending(path: "index.json")
        let savedIndex = try Data(contentsOf: index)
        try FileManager.default.removeItem(at: index)

        let reopened = PanelModel(pasteboard: board, historyStore: HistoryStore(directory: directory))
        reopened.startHistory()
        await reopened.finishHistory()
        try expect(!reopened.historySettingsReady && reopened.historyNotice?.contains("history index is missing") == true,
                   "Relaunch with a missing index reports damaged history")
        do {
            _ = try await store.insert(pixels)
            throw HistoryFailure("An existing writer replaced the missing index")
        } catch let error as CocoaError where error.code == .fileReadCorruptFile { }

        let files = FileManager.default
        for id in [first.id, second.id] {
            let original = directory.appending(path: "entry-\(id.uuidString)/image.png")
            try expect(files.fileExists(atPath: original.path), "The original image survives the missing index")
        }
        try expect(!files.fileExists(atPath: index.path), "A writer cannot replace a missing index over existing images")

        try savedIndex.write(to: index, options: .atomic)
        let orphan = directory.appending(path: "entry-\(UUID().uuidString)")
        try files.createDirectory(at: orphan, withIntermediateDirectories: false)
        let recovered = try await store.snapshot()
        try expect(Set(recovered.entries.map(\.id)) == [first.id, second.id] &&
                   store.selection(for: first.id).nativePreview == draft.nativePreview && !files.fileExists(atPath: orphan.path),
                   "Restoring a valid index recovers images and edits and resumes ordinary orphan cleanup")
    }

    private static func checkDeletionFailure(_ pixels: CGImage, directory: URL) async throws {
        let store = HistoryStore(directory: directory)
        guard let entry = try await store.insert(pixels) else { throw HistoryFailure("Missing deletion fixture") }
        let plan = HistoryChange.clear.plan(for: [entry.id])
        let stamp = HistoryClipboardVersion(board: "fixture", boot: "fixture", version: 1)
        let image = directory.appending(path: "entry-\(entry.id.uuidString)/image.png")
        let index = directory.appending(path: "index.json")
        for file in [index, image] {
            try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: file.path)
            defer { try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: file.path) }
            var failed = false
            do { _ = try store.apply(plan, clipboard: stamp, requestedAt: .now) }
            catch { failed = true }
            let kept = try await store.snapshot()
            try expect(failed && kept.entries.map(\.id) == [entry.id] && FileManager.default.fileExists(atPath: image.path),
                       "A locked \(file.lastPathComponent) reports the failure and preserves the saved image")
        }
        let earlierImport = HistoryMoment.now
        let retry = try store.apply(plan, clipboard: stamp, requestedAt: .now)
        let empty = try await store.snapshot()
        try expect(retry == .applied && empty.entries.isEmpty && !FileManager.default.fileExists(atPath: image.path),
                   "Clear can be retried after unlocking the file")
        let late = try await store.insert(pixels, submittedAt: earlierImport)
        let fresh = try await store.insert(pixels, at: .distantPast)
        try expect(late == nil && fresh != nil, "Clear discards an older pending import and accepts a fresh copy after a clock correction")
        guard let fresh else { throw HistoryFailure("Missing fresh entry") }
        let thumbnail = directory.appending(path: "entry-\(fresh.id.uuidString)/thumbnail.png")
        let original = thumbnail.deletingLastPathComponent().appending(path: "image.png")
        let unchanged = try await store.snapshot()
        guard let preview = fresh.thumbnail else { throw HistoryFailure("Missing live thumbnail") }
        try expect(unchanged.entries.first?.thumbnail === preview,
                   "Refreshing Storage reuses the displayed thumbnail while its file is unchanged")
        let replacement = try Data(contentsOf: original)
        try replacement.write(to: thumbnail, options: .atomic)
        let updated = try await store.snapshot()
        try expect(updated.entries.first?.thumbnail?.width == pixels.width && updated.entries.first?.thumbnail !== preview &&
                   updated.usedBytes == Int64(2 * replacement.count),
                   "Replacing a thumbnail reloads its pixels and current file size")
        try FileManager.default.removeItem(at: thumbnail)
        let repaired = try await store.snapshot()
        try expect(repaired.entries.first?.id == fresh.id && FileManager.default.fileExists(atPath: thumbnail.path),
                   "A missing thumbnail is rebuilt from the original without losing the history entry")
        for file in [original, thumbnail] { try Data([0]).write(to: file) }
        let damaged = try await store.snapshot()
        guard let damagedEntry = damaged.entries.first else { throw HistoryFailure("Lost damaged entry") }
        let clear = HistoryChange.clear.plan(for: damaged.entries.map(\.id))
        let removed = try store.apply(clear, clipboard: stamp, requestedAt: .now)
        try expect(damagedEntry.thumbnail == nil && damaged.usedBytes == 2 && removed == .applied &&
                   !FileManager.default.fileExists(atPath: original.path),
                   "A damaged image remains counted and can be removed with Clear History")
    }
}

extension HistoryChecks {
    private static func checkLegacySelections(_ image: CGImage, directory: URL) async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let store = HistoryStore(directory: directory)
        guard let id = try await store.insert(image)?.id else { throw HistoryFailure("Missing legacy image") }
        try store.setActive(id)
        let file = directory.appending(path: "entry-\(id.uuidString)/selection.json")
        func oldDraft(text: String, ranges: [NSRange]) throws {
            let draft = SavedSelection(nativeText: text, nativeRanges: ranges)
            var json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(draft)) as! [String: Any]
            json["mode"] = "liveText"
            try JSONSerialization.data(withJSONObject: json).write(to: file, options: .atomic)
        }
        func reopen() async throws -> PanelModel {
            let model = PanelModel(pasteboard: board, historyStore: store)
            model.opened()
            try await wait("legacy selection and character map") { model.result?.fragmentMap != nil && model.canCopyAll }
            return model
        }

        let transcript = "KEYPAD\nBUFFER\nAIRWAY"
        let ranges = ["WAY", "KEY"].map { (transcript as NSString).range(of: $0) }
        try oldDraft(text: "WAY\nKEY", ranges: ranges)
        let model = PanelModel(pasteboard: board, historyStore: store)
        // As soon as Apple's transcript arrives, switch views before the separate geometry task runs.
        withObservationTracking {
            _ = model.result
        } onChange: {
            Task { @MainActor in model.changeMode(.transcript) }
        }
        model.opened()
        try await wait("geometry while viewing the legacy transcript") {
            model.mode == .transcript && model.result?.fragmentMap != nil && model.canCopyAll
        }
        try expect(model.fragments.isEmpty && model.selectionText == "WAY\nKEY",
                   "Opening the transcript during recognition keeps its legacy selection while geometry loads")
        model.changeMode(.verify)
        try expect(model.mode == .verify && model.fragments.map(\.text) == ["WAY", "KEY"] &&
                   model.fragments.map(\.span.firstLine) == [3, 1] && model.fragments.allSatisfy { !$0.span.boxes.isEmpty },
                   "A native-mode draft restores partial-word highlights in its stored range order")
        model.copy(all: false)
        try expect(board.string(forType: .string) == "WAYKEY", "Restored native fragments copy without a generated separator")
        model.editCopyPreview("WayKEY")
        let ids = model.fragments.map(\.id)
        model.changeMode(.transcript)
        model.selectNative("BUFFER", ranges: [(transcript as NSString).range(of: "BUFFER")])
        model.changeMode(.verify)
        try expect(model.fragments.map(\.id) == ids && model.selectionText == "WayKEY",
                   "Reading and selecting the transcript preserves image fragments and edits")
        await model.finishHistory()
        let restored = try await reopen()
        try expect(restored.fragments.map(\.id) == ids && restored.selectionText == "WayKEY",
                   "Migrated selections reopen with stable IDs and later edits")

        guard let map = restored.result?.fragmentMap else { throw HistoryFailure("Missing migration geometry") }
        let reordered = "EXTRA\nBUFFER\nAIRWAY\nKEYPAD"
        let shiftedRanges = ["KEY", "WAY"].map { (reordered as NSString).range(of: $0) }
        try expect(map.restoredSpans(for: shiftedRanges, in: reordered)?.map(\.firstLine) == [1, 3],
                   "Unique enclosing words recover source ranges when recognition orders differ")
        let repeated = "KEYPAD\nKEYPAD\nBUFFER"
        try expect(map.restoredSpans(for: [(repeated as NSString).range(of: "KEY")], in: repeated) == nil,
                   "A repeated word without a reliable matching position is never guessed")
        await restored.finishHistory()

        // A pre-preview Verify Selection draft stores editable text independently for each fragment.
        var legacyFragments = try store.selection(for: id).fragments
        legacyFragments[0].text = "old · "
        legacyFragments[1].text = "edit"
        let fields = try JSONSerialization.jsonObject(with: JSONEncoder().encode(legacyFragments))
        let legacyDraft: [String: Any] = ["fragments": fields, "nativeRanges": [], "nativeText": "", "mode": "verify"]
        try JSONSerialization.data(withJSONObject: legacyDraft).write(to: file, options: .atomic)
        let legacy = try await reopen()
        try expect(legacy.fragments.map(\.id) == ids && legacy.selectionText == "old · edit",
                   "An earlier Verify Selection draft joins its saved per-fragment edits in original order")
        await legacy.finishHistory()

        try oldDraft(text: "KEPT", ranges: [NSRange(location: 0, length: 4)])
        let fallback = try await reopen()
        try expect(fallback.fragments.isEmpty && fallback.nativeRanges.isEmpty && fallback.selectionText == "KEPT",
                   "Changed OCR retains legacy copy text without highlighting the wrong word")
        fallback.changeMode(.transcript)
        fallback.copy(all: false)
        try expect(board.string(forType: .string) == "KEPT" && fallback.canCopyAll,
                   "The transcript fallback keeps unmatched saved text available for copying")
        await fallback.finishHistory()
        let reopenedFallback = try await reopen()
        reopenedFallback.changeMode(.verify)
        try expect(reopenedFallback.selectionText == "KEPT" && reopenedFallback.fragments.isEmpty,
                   "Returning from a saved transcript after relaunch preserves unplaceable legacy text")
        await reopenedFallback.finishHistory()

        try oldDraft(text: "WAY\nLOST", ranges: [ranges[0], NSRange(location: 1000, length: 4)])
        let partial = try await reopen()
        partial.changeMode(.transcript)
        try expect(partial.nativeRanges == [ranges[0]] && partial.selectionText == "WAY\nLOST" && partial.fragments.isEmpty,
                   "Mixed-validity legacy ranges highlight the trustworthy portion and keep the complete copy text")
        await partial.finishHistory()

        guard let context = CGContext(data: nil, width: 640, height: 360, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { throw HistoryFailure("Cannot create a blank screenshot.") }
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 640, height: 360))
        guard let blank = context.makeImage(), let blankID = try await store.insert(blank)?.id else {
            throw HistoryFailure("Cannot store a blank screenshot.")
        }
        try store.setActive(blankID)
        _ = try store.saveSelection(SavedSelection(nativeText: "Retained", nativeRanges: [NSRange(location: 0, length: 8)],
                                                   preservesImageText: true), for: blankID)
        let emptyOCR = PanelModel(pasteboard: board, historyStore: store)
        emptyOCR.opened()
        try await wait("legacy text with an empty new recognition") { emptyOCR.result != nil && emptyOCR.canEditCopyPreview }
        try expect(!emptyOCR.canCopyAll && emptyOCR.selectionText == "Retained", "A saved preview stays editable when new OCR is empty")
        emptyOCR.editCopyPreview("Retained edit")
        emptyOCR.copy(all: false)
        try expect(board.string(forType: .string) == "Retained edit", "Retained preview edits copy without any new OCR")
        await emptyOCR.finishHistory()
    }
}

extension HistoryChecks {
    /// What a crash leaves behind: a full-size image in a staging or removal folder.
    private static func checkLeftovers(_ pixels: CGImage, directory: URL) async throws {
        let store = HistoryStore(directory: directory)
        guard let entry = try await store.insert(pixels) else { throw HistoryFailure("Missing leftover fixture") }
        let files = FileManager.default
        func names() throws -> [String] { try files.contentsOfDirectory(atPath: directory.path).filter { !$0.hasPrefix(".") } }
        try expect(try names().sorted() == ["entry-\(entry.id)", "index.json"], "A capture leaves no staging folder behind")
        let png = try Data(contentsOf: directory.appending(path: "entry-\(entry.id)/image.png"))
        func leftover(_ name: String, lockFile: Bool) throws -> URL {
            let folder = directory.appending(path: name)
            try files.createDirectory(at: folder, withIntermediateDirectories: false)
            try png.write(to: folder.appending(path: "image.png"))
            if lockFile { try Data().write(to: folder.appending(path: ".lock")) }
            return folder
        }
        let stopped = try [leftover("staging-\(UUID())", lockFile: true), leftover("staging-\(UUID())", lockFile: false),
                           leftover("removing-\(UUID())", lockFile: false)]
        let busy = try leftover("staging-\(UUID())", lockFile: true)
        // Another running copy still preparing its files holds this lock.
        let lock = open(busy.appending(path: ".lock").path, O_RDWR | O_CLOEXEC)
        guard lock >= 0, flock(lock, LOCK_EX) == 0 else { throw HistoryFailure("Could not lock the busy staging folder") }
        let reopened = try await HistoryStore(directory: directory).snapshot()
        try expect(reopened.entries.map(\.id) == [entry.id] && !stopped.contains { files.fileExists(atPath: $0.path) } &&
                   files.fileExists(atPath: busy.appending(path: "image.png").path),
                   "Opening history removes staging and removal leftovers, but not a folder another running copy is still preparing")
        _ = try leftover("removing-\(UUID())", lockFile: false)
        let stamp = HistoryClipboardVersion(board: "fixture", boot: "fixture", version: 1)
        let cleared = try store.apply(HistoryChange.clear.plan(for: [entry.id]), clipboard: stamp, requestedAt: .now)
        let onlyBusy = try await store.snapshot()
        close(lock)
        try expect(cleared == .applied && !onlyBusy.cleanupPending && (try names()).sorted() == [busy.lastPathComponent, "index.json"].sorted(),
                   "Clear History removes abandoned files and leaves the live capture and its lock alone")

        // With zero rows, a failed cleanup must still be visible and actionable after the next launch.
        let blocked = try leftover("removing-\(UUID())", lockFile: false).appending(path: "image.png")
        try files.setAttributes([.immutable: true], ofItemAtPath: blocked.path)
        defer { try? files.setAttributes([.immutable: false], ofItemAtPath: blocked.path) }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let model = PanelModel(pasteboard: board, historyStore: HistoryStore(directory: directory))
        model.startHistory()
        try await wait("pending cleanup with an empty sidebar") { model.historySettingsReady }
        try expect(model.historyCleanupPending && model.historyEntries.isEmpty && files.fileExists(atPath: blocked.path),
                   "An undeletable screenshot is reported as pending cleanup when history reopens with zero entries")
        await model.requestClearHistory()
        try expect(model.storageConfirmation?.plan.change == .clear, "Clear History can retry cleanup with zero entries")
        await model.confirmStorageChange()
        try expect(model.settingsError != nil && model.historyCleanupPending && files.fileExists(atPath: blocked.path),
                   "Clear History reports an error while an abandoned screenshot is still locked")
        try files.setAttributes([.immutable: false], ofItemAtPath: blocked.path)
        await model.requestClearHistory()
        await model.confirmStorageChange()
        try expect(model.settingsError == nil && !model.historyCleanupPending && !files.fileExists(atPath: blocked.path),
                   "Retry after unlocking the screenshot removes the leftover and clears the pending state")
        await model.finishHistory()
    }

    /// Deleting an evicted image stops partway at a folder that can't be emptied, after it was renamed for removal.
    private static func checkInterruptedEviction(_ pixels: CGImage, directory: URL) async throws {
        let ids = try await seedArchive(pixels, directory: directory, count: 1, limit: 1)
        let files = FileManager.default
        let stuck = directory.appending(path: "entry-\(ids[0])/stuck")
        try files.createDirectory(at: stuck, withIntermediateDirectories: false)
        try Data([1]).write(to: stuck.appending(path: "file"))
        try files.setAttributes([.posixPermissions: 0o500], ofItemAtPath: stuck.path)
        func unstick() {
            for folder in ["entry-\(ids[0])", "removing-\(ids[0])"] {
                try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.appending(path: "\(folder)/stuck").path)
            }
        }
        defer { unstick() }
        let store = HistoryStore(directory: directory)
        let newer = try await ImageImport.decode(.bytes(variant(pixels, number: 3)))
        // The image was saved, so no error notice may show, and the sidebar must drop the evicted row.
        let saved = try? await store.capture(newer, at: Date(), promoteExisting: true, automaticClipboard: nil, submittedAt: .now)
        unstick()
        let after = try await store.snapshot()
        let names = try files.contentsOfDirectory(atPath: directory.path)
        try expect(saved != nil && saved?.evicted == [ids[0]] && after.entries.count == 1 && after.entries[0].id == saved?.entry.id &&
                   after.entries[0].thumbnail != nil &&
                   !names.contains("entry-\(ids[0])") && !names.contains { $0.hasPrefix("removing-") },
                   "An eviction stopped partway saves the new image without an error and drops the half-deleted one")
    }

    private static func checkDamagedFiles(_ pixels: CGImage, directory: URL) async throws {
        let store = HistoryStore(directory: directory)
        guard let entry = try await store.insert(pixels) else { throw HistoryFailure("Missing damaged-file fixture") }
        let files = FileManager.default
        let folder = directory.appending(path: "entry-\(entry.id)")
        let garbage = Data("{ not a selection".utf8)
        try garbage.write(to: folder.appending(path: "selection.json"))
        var reported = false
        do { _ = try store.selection(for: entry.id) } catch is DecodingError { reported = true }
        try store.saveSelection(SavedSelection(nativeText: "new edit"), for: entry.id)
        try expect(reported && (try? Data(contentsOf: folder.appending(path: "selection-damaged.json"))) == garbage &&
                   (try store.selection(for: entry.id)).nativeText == "new edit",
                   "An unreadable saved selection is reported and kept aside before the next edit replaces it")

        let draft = folder.appending(path: "selection.json")
        let secondGarbage = Data("{ another broken selection".utf8)
        try secondGarbage.write(to: draft, options: .atomic)
        try files.setAttributes([.immutable: true], ofItemAtPath: draft.path)
        defer { try? files.setAttributes([.immutable: false], ofItemAtPath: draft.path) }
        let other = HistoryStore(directory: directory)
        var restoreBlocked = false, saveBlocked = false
        do { _ = try store.selection(for: entry.id) } catch { restoreBlocked = true }
        do { _ = try other.saveSelection(SavedSelection(nativeText: "replacement"), for: entry.id) } catch { saveBlocked = true }
        try expect(restoreBlocked && saveBlocked && (try Data(contentsOf: draft)) == secondGarbage &&
                   (try Data(contentsOf: folder.appending(path: "selection-damaged.json"))) == garbage,
                   "A failed backup preserves both the damaged draft and the earlier backup across store instances")
        try files.setAttributes([.immutable: false], ofItemAtPath: draft.path)
        _ = try other.saveSelection(SavedSelection(nativeText: "retried"), for: entry.id)
        let backups = try files.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("selection-damaged") }
        try expect(Set(try backups.map { try Data(contentsOf: $0) }) == [garbage, secondGarbage] &&
                   (try store.selection(for: entry.id)).nativeText == "retried",
                   "Retrying the edit preserves each damaged draft then saves the corrected selection")

        let index = directory.appending(path: "index.json")
        var archive = try JSONSerialization.jsonObject(with: Data(contentsOf: index)) as! [String: Any]
        let records = archive["entries"] as! [[String: Any]]
        archive["entries"] = records + records
        try JSONSerialization.data(withJSONObject: archive).write(to: index, options: .atomic)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let history = ImageHistory(store: HistoryStore(directory: directory), pasteboard: board)
        history.search.prioritizeEditor(true)
        history.start {}
        try await wait("history with a repeated record") { history.isReady }
        let saved = try JSONSerialization.jsonObject(with: Data(contentsOf: index)) as! [String: Any]
        try expect(history.entries.map(\.id) == [entry.id] && (saved["entries"] as? [Any])?.count == 1 &&
                   files.fileExists(atPath: folder.appending(path: "image.png").path),
                   "An index that lists an image twice opens with one row, saves the repair and keeps the image")
        await history.finish()

        // A valid reading in a file over 8 MB: letter boxes of random bytes don't compress.
        let count = 600_000
        var boxes = [UInt8](repeating: 0, count: count * 16)
        arc4random_buf(&boxes, boxes.count)
        var huge = SavedReading(TextReading.empty(size: CGSize(width: 100, height: 100)))
        huge.lines = [SavedReading.Line(text: String(repeating: "a", count: count), boxes: Data(boxes), bounds: [0, 0, 10, 10],
                                        direction: [1, 0], wraps: nil, paragraph: 0, selectable: true, start: 0, dropsHyphen: false)]
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let packed = try (encoder.encode(huge) as NSData).compressed(using: .lzfse) as Data
        let readingFile = folder.appending(path: SavedReading.fileName)
        try packed.write(to: readingFile)
        let small = TextReading(size: CGSize(width: 100, height: 40), text: "kept", lines: [], tables: [], links: [])
        guard case .unusable? = try store.savedReading(for: entry.id), packed.count > 8 * 1024 * 1024,
              try store.saveReading(small, for: entry.id) != nil, case .reading(let replaced)? = try store.savedReading(for: entry.id) else {
            throw HistoryFailure("A saved reading over 8 MB was read")
        }
        try expect(replaced == small, "A saved reading over 8 MB is never read, and a new reading replaces it")

        // A small file that expands past 64 MB.
        var expanding = SavedReading(small)
        expanding.text = String(repeating: "a", count: 64 * 1024 * 1024 + 1)
        let bomb = try (encoder.encode(expanding) as NSData).compressed(using: .lzfse) as Data
        expanding.text = ""
        guard case .unusable = SavedReading.decode(bomb), bomb.count < 1024 * 1024 else {
            throw HistoryFailure("A saved reading that expands past 64 MB was read")
        }
        guard case .reading(let restored) = SavedReading.decode(try SavedReading.encode(small)) else {
            throw HistoryFailure("A small saved reading was unusable")
        }
        try expect(restored == small, "A saved reading that would expand past 64 MB is unusable, and an ordinary one still reads back")
    }

    private static func checkLockedSearchCache(_ pixels: CGImage, directory: URL) async throws {
        let ids = try await seedArchive(pixels, directory: directory, count: 2, limit: 2)
        let store = HistoryStore(directory: directory)
        let database = directory.appending(path: "search-v1.sqlite")
        func lockCache() throws {
            for id in try store.indexedImageIDs() { _ = try store.saveTranscript("AIRWAY", for: id) }
            try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: database.path)
        }
        try lockCache()
        let newer = try await ImageImport.decode(.bytes(variant(pixels, number: 4)))
        let captured = try? await store.insert(newer)
        let after = try await store.snapshot()
        try expect(captured != nil && after.entries.map(\.id) == [captured?.id, ids[1]] && !(try store.indexedTranscriptIDs()).contains(ids[0]),
                   "A search cache that can't be changed doesn't block a capture that evicts the oldest image")
        try lockCache()
        let stamp = HistoryClipboardVersion(board: "fixture", boot: "fixture", version: 1)
        let plan = HistoryChange.clearCustom(1...1).plan(for: after.entries.map(\.id))
        let deleted = try? store.apply(plan, clipboard: stamp, requestedAt: .now)
        let remaining = try await store.snapshot()
        try expect(deleted == .applied && remaining.entries.map(\.id) == [ids[1]] &&
                   (try store.searchTranscriptIDs("airway")).isEmpty,
                   "Deleting an image works with a search cache that can't be changed, and its text is gone")
    }

    /// A history notice goes away when the same kind of operation next succeeds.
    private static func checkNoticesClear(_ pixels: CGImage, directory: URL) async throws {
        let store = HistoryStore(directory: directory)
        guard let first = try await store.insert(pixels) else { throw HistoryFailure("Missing notice fixture") }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let history = ImageHistory(store: store, pasteboard: board)
        history.search.prioritizeEditor(true)
        history.start {}
        try await wait("history for notices") { history.isReady }
        let files = FileManager.default
        let folder = directory.appending(path: "entry-\(first.id)")
        let index = directory.appending(path: "index.json")
        func locked(_ url: URL, _ body: () async throws -> Void) async throws {
            try files.setAttributes([.immutable: true], ofItemAtPath: url.path)
            defer { try? files.setAttributes([.immutable: false], ofItemAtPath: url.path) }
            try await body()
        }

        var notice: String?
        try await locked(folder) {
            history.save(SavedSelection(nativeText: "blocked"), for: first.id)
            notice = history.notice
        }
        history.activate(first.id)
        let afterOtherSuccess = history.notice
        history.save(SavedSelection(nativeText: "saved"), for: first.id)
        try expect(notice?.hasPrefix("Couldn’t save the selection.") == true && afterOtherSuccess == notice && history.notice == nil,
                   "The next saved selection, not another kind of success, clears the notice about one that couldn’t be saved")

        try Data("not a selection".utf8).write(to: folder.appending(path: "selection.json"))
        _ = history.draft(for: first.id)
        notice = history.notice
        let restored = history.draft(for: first.id)
        try expect(notice?.hasPrefix("Couldn’t restore the saved selection.") == true && history.notice == nil && restored.nativeText.isEmpty,
                   "Opening the image again clears the notice about a selection that couldn’t be restored")

        try await locked(index) {
            history.activate(nil)
            notice = history.notice
        }
        history.activate(nil)
        try expect(notice?.hasPrefix("Couldn’t save the current image.") == true && history.notice == nil,
                   "Saving the current image again clears the notice about it")

        func copy(_ number: Int) throws {
            board.clearContents()
            guard board.setData(try variant(pixels, number: number), forType: .png) else { throw HistoryFailure("Private clipboard unavailable") }
            history.checkClipboard()
        }
        try await locked(index) {
            try copy(5)
            try await wait("capture failure notice") { history.notice?.hasPrefix("Couldn’t save the image in history.") == true }
        }
        try copy(6)
        try await wait("next capture") { history.entries.count == 2 }
        try expect(history.notice == nil, "The next saved capture clears the notice about one that couldn’t be saved")
        await history.finish()
    }
}
