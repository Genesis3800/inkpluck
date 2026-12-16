import AppKit

/// Copy Image puts the saved picture itself on the clipboard and moves its row to the top.
@MainActor
enum CopyImageChecks {
    static func run(fixture: URL, directory: URL) async throws {
        let pixels = try await ImageImport.decode(.file(fixture))
        let other = try await ImageImport.decode(.file(fixture.deletingLastPathComponent().appending(path: "room-rates.png")))
        try await checkEditedPicture(pixels, other: other, directory: directory.appending(path: "edited"))
        try await checkChangingOrder(pixels, other: other, directory: directory.appending(path: "order"))
        try await checkQuitDuringCopy(pixels, other: other, directory: directory.appending(path: "quit"))
        try await checkButton(directory.appending(path: "button"))
    }

    private static func seed(_ pixels: CGImage, in store: HistoryStore) async throws -> UUID {
        guard let entry = try await store.insert(pixels) else { throw CheckFailure("Could not seed Copy Image history.") }
        return entry.id
    }

    private static func checkQuitDuringCopy(_ pixels: CGImage, other: CGImage, directory: URL) async throws {
        let board = NSPasteboard.forChecks()
        defer { board.releaseGlobally() }
        board.setString("before copy", forType: .string)
        let store = HistoryStore(directory: directory)
        let source = try await seed(pixels, in: store)
        let newer = try await seed(other, in: store)
        let original = try Data(contentsOf: directory.appending(path: "entry-\(source)/image.png"))
        let model = PanelModel(pasteboard: board, historyStore: store)
        model.startHistory()
        try await waitUntil("history ready for Copy Image and Quit") { model.historySettingsReady }

        // A Quit menu action can occupy the main dispatch queue while AppKit runs its nested modal loop.
        var finished = false
        let copy = Task.immediate {
            let copied = await model.copyPicture(source)
            finished = true
            return copied
        }
        guard let writes = model.stopHistoryCapture() else { throw CheckFailure("No writer to drain at Quit.") }
        try check(model.stopHistoryCapture() == writes, "Repeated Quit requests drain the same history writer")
        guard drainInModalLoop(writes) else { throw CheckFailure("Copy Image did not finish in the modal Quit loop.") }
        try check(!finished && board.data(forType: .png) == original,
                  "Quit drains the original PNG to the clipboard before Copy Image can finish on the main actor")
        let persisted = try await store.snapshot().entries.map(\.id)
        let copied = await copy.value
        await model.finishHistory()
        let restored = PanelModel(pasteboard: board, historyStore: HistoryStore(directory: directory))
        restored.startHistory()
        try await waitUntil("history after Quit") { restored.historySettingsReady }
        try check(copied && persisted == [source, newer] && restored.historyEntries.map(\.id) == persisted,
                  "The picture whose copy was interrupted by Quit is #1 after a restart, without a second entry")
        await restored.finishHistory()
    }

    private static func drainInModalLoop(_ writes: Task<Void, Never>) -> Bool {
        let timeout = Date(timeIntervalSinceNow: 10)
        let timer = Timer(fire: timeout, interval: 0, repeats: false) { _ in }
        RunLoop.current.add(timer, forMode: .modalPanel)
        defer { timer.invalidate() }
        let drained = DispatchSemaphore(value: 0)
        Task.detached {
            await writes.value
            drained.signal()
        }
        while drained.wait(timeout: .now()) != .success {
            guard Date() < timeout else { return false }
            _ = RunLoop.current.run(mode: .modalPanel, before: Date(timeIntervalSinceNow: 0.02))
        }
        return true
    }

    private static func checkEditedPicture(_ pixels: CGImage, other: CGImage, directory: URL) async throws {
        let board = NSPasteboard.forChecks()
        defer { board.releaseGlobally() }
        let store = HistoryStore(directory: directory)
        let source = try await seed(pixels, in: store)
        let newer = try await seed(other, in: store)
        let model = PanelModel(pasteboard: board, historyStore: store)
        try await openImage(source, in: model)
        try await waitUntil("source text is selectable") { model.activeHistoryID == source && model.result?.fragmentMap != nil }
        guard let map = model.result?.fragmentMap, let box = map.firstTextBounds,
              let word = map.word(at: CGPoint(x: box.minX + 12, y: box.midY)) else { throw CheckFailure("Missing source word.") }
        model.commitFragment(word, additive: false)
        model.editCopyPreview("source correction")

        let original = try Data(contentsOf: directory.appending(path: "entry-\(source)/image.png"))
        try check(await model.copyPicture(source) && board.data(forType: .png) == original &&
                  (try Data(contentsOf: directory.appending(path: "entry-\(source)/image.png"))) == original,
                  "The clipboard contains the original saved PNG, without overlays")
        try check(model.historyEntries.map(\.id) == [source, newer] && model.activeHistoryID == source &&
                  model.selectionText == "source correction", "The copied picture is #1 and keeps its edits in the reader")
        let stamp = board.changeCount
        let copiedAt = model.historyEntries[0].date
        let observer = PanelModel(pasteboard: board, historyStore: HistoryStore(directory: directory.appending(path: "observer")))
        observer.startHistory()
        try await waitUntil("another running collector") { observer.historySettingsReady }
        await observer.finishHistory()
        try check(observer.historyEntries.isEmpty, "A separate collector sees the original PNG on the clipboard and skips this deliberate history copy")
        await model.finishHistory() // Drains automatic capture even if the normal poll has not run yet.
        let afterCapture = try await store.snapshot()
        try check(afterCapture.entries.map(\.id) == [source, newer] && afterCapture.entries[0].date == copiedAt,
                  "Collecting the clipboard after Copy Image does not insert or promote an image a second time")

        let restored = PanelModel(pasteboard: board, historyStore: HistoryStore(directory: directory))
        try await openImage(source, in: restored)
        try await waitUntil("original draft after restart") { restored.activeHistoryID == source && restored.selectionText == "source correction" }
        try check(restored.historyEntries.map(\.id) == [source, newer] && board.changeCount == stamp,
                  "Restart preserves the order and the picture's edits on the same clipboard")
        await restored.setAutomaticCollection(false)
        try check(await restored.copyPicture(source), "Copy Image also works on #1 while automatic collection is paused")
        try check(!restored.automaticCollection && restored.historyEntries.map(\.id) == [source, newer] && board.changeCount != stamp,
                  "Copying #1 adds no entry and writes the private clipboard")
        await restored.finishHistory()
    }

    private static func checkChangingOrder(_ pixels: CGImage, other: CGImage, directory: URL) async throws {
        let board = NSPasteboard.forChecks()
        defer { board.releaseGlobally() }
        board.setString("keep this clipboard", forType: .string)
        let store = HistoryStore(directory: directory)
        let oldest = try await seed(pixels, in: store)
        let newest = try await seed(other, in: store)
        let model = PanelModel(pasteboard: board, historyStore: store)
        model.startHistory()
        try await waitUntil("full two-image archive") { model.historySettingsReady }
        await model.requestImageLimit(2)

        // Change the ordering on disk without refreshing the list.
        _ = try await HistoryStore(directory: directory).insert(pixels)
        let copied = await model.copyPicture(newest)
        let full = try await store.snapshot().entries.map(\.id)
        try check(copied && model.historyEntries.map(\.id) == [newest, oldest] && full == [newest, oldest],
                  "With history full, copying the image that became oldest on disk removes nothing")

        _ = try store.apply(HistoryChange.remove([oldest]).plan(for: [newest, oldest]), clipboard: HistoryClipboardVersion(board), requestedAt: .now)
        let stamp = board.changeCount
        let copiedGone = await model.copyPicture(oldest)
        let remaining = try await store.snapshot().entries.map(\.id)
        try check(!copiedGone && board.changeCount == stamp && remaining == [newest],
                  "Copying an image that another running copy removed cannot copy or delete a different one")
        await model.finishHistory()
    }

    /// The button above the picture in the reader.
    private static func checkButton(_ directory: URL) async throws {
        let stage = try await ReaderStage(directory, [try ReaderPictures.booking(), try ReaderPictures.hills()])
        try await stage.open(0)
        let original = try Data(contentsOf: directory.appending(path: "entry-\(stage.ids[0])/image.png"))
        try await stage.press("copyShown")
        try await waitUntil("the copy") { stage.model.copied == .picture }
        try await stage.settle()
        try check(stage.board.data(forType: .png) == original && stage.reader.historyEntries.map(\.id) == stage.ids && stage.says("Copied"),
                  "Copy Image above the picture copies its saved PNG, says so, and moves it to the top of history")
        await stage.finish()
    }
}
