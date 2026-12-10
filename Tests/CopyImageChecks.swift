import AppKit
import SwiftUI

@MainActor
enum CopyImageChecks {
    static func run(fixture: URL, directory: URL) async throws {
        let pixels = try await ImageImport.decode(.file(fixture))
        let other = try await ImageImport.decode(.file(fixture.deletingLastPathComponent().appending(path: "room-rates.png")))
        try await checkIndependentDrafts(pixels, other: other, directory: directory.appending(path: "drafts"))
        try await checkChangingOrder(pixels, other: other, directory: directory.appending(path: "order"))
        try await checkOnlyImage(pixels, directory: directory.appending(path: "one"))
        try await checkQuitDuringCopy(pixels, directory: directory.appending(path: "quit"))
        try await checkNewerClipboard(pixels, directory: directory.appending(path: "newer-clipboard"))
    }

    private static func seed(_ pixels: CGImage, in store: HistoryStore) async throws -> UUID {
        guard let entry = try await store.insert(pixels) else { throw CheckFailure("Could not seed Copy Image history.") }
        return entry.id
    }

    private static func checkQuitDuringCopy(_ pixels: CGImage, directory: URL) async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.setString("before copy", forType: .string)
        let store = HistoryStore(directory: directory)
        let source = try await seed(pixels, in: store)
        try store.setActive(source)
        let original = try Data(contentsOf: directory.appending(path: "entry-\(source)/image.png"))
        let model = PanelModel(pasteboard: board, historyStore: store)
        model.startHistory()
        try await waitUntil("history ready for Copy Image and Quit") { model.historySettingsReady }

        // A Quit menu action can occupy the main dispatch queue while AppKit runs its nested modal loop.
        let copy = Task.immediate { await model.copyImage(source) }
        guard let writes = model.stopHistoryCapture() else { throw CheckFailure("No writer to drain at Quit.") }
        try check(model.stopHistoryCapture() == writes, "Repeated Quit requests drain the same history writer")
        guard drainInModalLoop(writes) else { throw CheckFailure("Copy Image did not finish in the modal Quit loop.") }
        try check(model.isChangingHistory && board.data(forType: .png) == original,
                  "Quit drains the original PNG to the clipboard before Copy Image can finish on the main actor")
        // Sample the active ID before the main actor can update it on behalf of the editor.
        struct ActiveEditor: Decodable { let activeID: UUID? }
        let index = try Data(contentsOf: directory.appending(path: "index.json"))
        let activeAtQuit = try JSONDecoder().decode(ActiveEditor.self, from: index).activeID
        let snapshot = try await store.snapshot()
        let persisted = snapshot.entries.map(\.id)
        _ = await copy.value
        await model.finishHistory()
        let restored = PanelModel(pasteboard: board, historyStore: HistoryStore(directory: directory))
        restored.opened()
        try await waitUntil("reopened copied image") { restored.canCopyAll }
        try check(persisted.count == 2 && persisted.first != source && persisted.last == source &&
                  activeAtQuit == persisted.first && snapshot.activeID == persisted.first &&
                  restored.historyEntries.map(\.id) == persisted && restored.activeHistoryID == persisted.first,
                  "The copy interrupted by Quit reopens as #1 and the original stays in history")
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

    private static func checkNewerClipboard(_ pixels: CGImage, directory: URL) async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let store = HistoryStore(directory: directory)
        let source = try await seed(pixels, in: store)
        let model = PanelModel(pasteboard: board, historyStore: store)
        model.opened()
        try await waitUntil("source ready before later clipboard write") { model.activeHistoryID == source && model.canCopyAll }
        let copy = Task.immediate { await model.copyImage(source) }
        board.clearContents()
        board.setString("newer clipboard text", forType: .string)
        let laterVersion = board.changeCount
        _ = await copy.value
        try await waitUntil("fresh copy opens after a newer clipboard write") { model.activeHistoryID != source && model.canCopyAll }
        try check(model.historyEntries.count == 2 && model.activeHistoryID == model.historyEntries[0].id &&
                  model.historyEntries[1].id == source && board.changeCount == laterVersion &&
                  board.string(forType: .string) == "newer clipboard text" &&
                  model.footerNotice == "Created a history copy. Your newer clipboard item was kept.",
                  "A newer clipboard write survives while the fresh history copy opens and the footer explains")
        await model.finishHistory()
    }

    private static func checkIndependentDrafts(_ pixels: CGImage, other: CGImage, directory: URL) async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let store = HistoryStore(directory: directory)
        let source = try await seed(pixels, in: store)
        let newer = try await seed(other, in: store)
        let model = PanelModel(pasteboard: board, historyStore: store)
        model.opened()
        try await waitUntil("second screenshot is open") { model.activeHistoryID == newer && model.canCopyAll }
        model.selectHistory(source)
        try await waitUntil("source text is selectable") { model.activeHistoryID == source && model.result?.fragmentMap != nil }
        guard let map = model.result?.fragmentMap, let box = map.firstTextBounds,
              let word = map.word(at: CGPoint(x: box.minX + 12, y: box.midY)) else { throw CheckFailure("Missing source word.") }
        model.commitFragment(word, additive: false)
        model.editCopyPreview("source correction")
        model.selectHistory(newer)
        try await waitUntil("another screenshot is active") { model.activeHistoryID == newer && model.canCopyAll }
        model.historySearch?.query = "AIRWAY"
        try await waitUntil("filtered source") { model.filteredHistoryEntries.map(\.id) == [source] }

        try check(!(await model.copyImage(source)), "Copying a filtered thumbnail with free space needs no confirmation")
        guard let clone = model.historyEntries.first?.id else { throw CheckFailure("Missing fresh copy.") }
        try await waitUntil("fresh copy opens") { model.activeHistoryID == clone && model.canCopyAll }
        try check(clone != source && model.historyEntries.map(\.id) == [clone, newer, source] &&
                  model.historySearch?.query == "" && !model.hasSelection && model.tableSelection == nil &&
                  model.selectionText.isEmpty && !model.canUndoClearFragments,
                  "The fresh copy is #1, opens outside search, and starts with an empty editor")
        let original = try Data(contentsOf: directory.appending(path: "entry-\(source)/image.png"))
        try check(board.data(forType: .png) == original &&
                  (try Data(contentsOf: directory.appending(path: "entry-\(clone)/image.png"))) == original,
                  "The clipboard and fresh history entry contain the original saved PNG, without overlays")
        let stamp = board.changeCount
        let copiedAt = model.historyEntries[0].date
        let observer = PanelModel(pasteboard: board, historyStore: HistoryStore(directory: directory.appending(path: "observer")))
        observer.startHistory()
        try await waitUntil("another running collector") { observer.historySettingsReady }
        await observer.finishHistory()
        try check(observer.historyEntries.isEmpty, "A separate collector sees the original PNG on the clipboard and skips this deliberate history copy")
        model.selectHistory(source)
        try await waitUntil("original edits") { model.activeHistoryID == source && model.selectionText == "source correction" }
        await model.finishHistory() // Drains automatic capture even if the normal poll has not run yet.
        let afterCapture = try await store.snapshot()
        try check(afterCapture.entries.map(\.id) == [clone, newer, source] && afterCapture.entries[0].date == copiedAt,
                  "Collecting the clipboard after Copy Image does not insert or promote an image a second time")

        let restored = PanelModel(pasteboard: board, historyStore: HistoryStore(directory: directory))
        restored.opened()
        try await waitUntil("original draft after restart") { restored.activeHistoryID == source && restored.selectionText == "source correction" }
        restored.selectHistory(clone)
        try await waitUntil("fresh draft after restart") { restored.activeHistoryID == clone && restored.canCopyAll }
        try check(!restored.hasSelection && restored.historyEntries.map(\.id) == [clone, newer, source] && board.changeCount == stamp,
                  "Restart preserves both independent entries and their drafts on the same clipboard")
        await restored.setAutomaticCollection(false)
        try check(!(await restored.copyImage(clone)), "Copy Image also works on #1 while automatic collection is paused")
        try await waitUntil("copy of #1") {
            guard let newest = restored.historyEntries.first?.id else { return false }
            return newest != clone && restored.activeHistoryID == newest && restored.canCopyAll
        }
        try check(!restored.automaticCollection && Array(restored.historyEntries.dropFirst().map(\.id)) == [clone, newer, source] &&
                  board.changeCount != stamp, "Copying #1 makes another fresh entry and writes the private clipboard")
        await restored.finishHistory()
    }

    private static func checkChangingOrder(_ pixels: CGImage, other: CGImage, directory: URL) async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.setString("keep this clipboard", forType: .string)
        let store = HistoryStore(directory: directory)
        let oldest = try await seed(pixels, in: store)
        let newest = try await seed(other, in: store)
        let model = PanelModel(pasteboard: board, historyStore: store)
        model.opened()
        try await waitUntil("full two-image archive") { model.activeHistoryID == newest && model.canCopyAll }
        await model.requestImageLimit(2)

        // Change the ordering on disk without refreshing the sidebar.
        _ = try await HistoryStore(directory: directory).insert(pixels)
        let stamp = board.changeCount
        try check(await model.copyImage(newest), "An image that became oldest on disk requires confirmation despite its old sidebar position")
        let pending = try await store.snapshot()
        try check(board.changeCount == stamp && pending.entries.map(\.id) == [oldest, newest] &&
                  model.historyEntries.map(\.id) == [oldest, newest],
                  "Confirmation preserves the clipboard and shows the current history order")
        try check(!(await model.copyImage(oldest)), "With history full, copying a non-oldest source proceeds immediately")
        guard let copy = model.historyEntries.first?.id else { throw CheckFailure("No duplicate after eviction.") }
        try await waitUntil("copy at capacity") { model.activeHistoryID == copy && model.canCopyAll }
        let afterEviction = try await store.snapshot()
        try check(copy != oldest && copy != newest && afterEviction.entries.map(\.id) == [copy, oldest],
                  "Normal eviction removes only the oldest unrelated image")

        let afterCopy = board.changeCount
        _ = await model.copyImage(newest, allowingSourceRemoval: true)
        let afterMissingSource = try await store.snapshot()
        try check(board.changeCount == afterCopy && afterMissingSource.entries.map(\.id) == [copy, oldest],
                  "A confirmation targeting a disappeared source cannot copy or delete a different image")
        await model.finishHistory()
    }

    private static func checkOnlyImage(_ pixels: CGImage, directory: URL) async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.setString("unchanged unless confirmed", forType: .string)
        let store = HistoryStore(directory: directory)
        let source = try await seed(pixels, in: store)
        try store.saveSelection(SavedSelection(nativeText: "AIRWAY", nativeRanges: [], mode: .transcript,
                                              nativePreview: "keep on cancel"), for: source)
        let model = PanelModel(pasteboard: board, historyStore: store)
        model.startHistory()
        try await waitUntil("one entry") { model.historySettingsReady }
        await model.requestImageLimit(1)
        let host = NSHostingView(rootView: PanelView(model: model).environment(\.accessibilityEnabled, true))
        let panel = NSPanel(contentRect: CGRect(origin: CGPoint(x: -16000, y: -16000), size: host.fittingSize),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.contentView = host
        panel.orderBack(nil)
        defer { panel.orderOut(nil) }
        try await waitUntil("only image is open") { model.activeHistoryID == source && model.selectionText == "keep on cancel" }
        func requestCopy() async throws {
            var copy: NSAccessibilityCustomAction?
            try await waitUntil("thumbnail Copy Image action") {
                host.layoutSubtreeIfNeeded()
                guard let scroll: NSScrollView = descendant(of: host, matching: { $0.className.contains("HostingScrollView") }) else { return false }
                let area = panel.convertToScreen(scroll.convert(scroll.bounds, to: nil))
                for y in stride(from: area.maxY - 4, to: area.minY, by: -12) {
                    let node = host.accessibilityHitTest(CGPoint(x: area.midX, y: y)) as AnyObject
                    if node.accessibilityIdentifier?() == "historyImage-\(source.uuidString)" {
                        copy = node.accessibilityCustomActions?()?.first { $0.name == "Copy Image" }
                        return copy != nil
                    }
                }
                return false
            }
            guard copy?.handler?() == true else { throw CheckFailure("Could not request Copy Image.") }
            try await waitUntil("source eviction confirmation") { accessibilityButton("confirmCopyImage", in: host) != nil }
        }
        let stamp = board.changeCount
        try await requestCopy()
        try await pressButton("cancelCopyImage", in: host)
        try await waitUntil("cancel closes confirmation") { accessibilityButton("confirmCopyImage", in: host) == nil }
        try check(board.changeCount == stamp && model.historyEntries.map(\.id) == [source] && model.selectionText == "keep on cancel",
                  "At limit one, Copy Image on #1 offers confirmation and Cancel preserves its edits and the clipboard")
        try await requestCopy()
        guard let escape = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
                                            context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
                                            isARepeat: false, keyCode: 53) else { throw CheckFailure("Missing Escape key event.") }
        if !panel.performKeyEquivalent(with: escape) { panel.sendEvent(escape) }
        try await waitUntil("Escape closes confirmation", timeout: .seconds(3)) { accessibilityButton("confirmCopyImage", in: host) == nil }
        try check(board.changeCount == stamp && model.historyEntries.map(\.id) == [source] && model.selectionText == "keep on cancel",
                  "Escape cancels Copy Image and preserves the source edit")
        try await requestCopy()
        try await pressButton("confirmCopyImage", in: host)
        try await waitUntil("replacement is open") { model.activeHistoryID != source && model.activeHistoryID != nil && model.canCopyAll }
        try check(model.historyEntries.count == 1 && model.historyEntries[0].id == model.activeHistoryID &&
                  !model.hasSelection && model.selectionText.isEmpty && board.data(forType: .png) != nil,
                  "Confirming the only image replaces just that source with a fresh duplicate")
        await model.finishHistory()
    }
}
