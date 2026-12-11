import AppKit
import SwiftUI

@MainActor
enum StorageCleanupChecks {
    static func run(fixture: URL, directory: URL) async throws {
        let png = try Data(contentsOf: fixture)
        let pixels = try await ImageImport.decode(.bytes(png))
        let ids = try await HistoryChecks.seedArchive(pixels, directory: directory, count: 5, limit: 20)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let model = PanelModel(pasteboard: board, historyStore: HistoryStore(directory: directory))
        let navigation = SettingsNavigation()
        navigation.pane = .storage
        let host = NSHostingView(rootView: InkpluckSettingsView(model: model, loginItem: LoginItem(), navigation: navigation)
            .environment(\.accessibilityEnabled, true))
        let panel = NSPanel(contentRect: NSRect(x: -16000, y: -16000, width: 520, height: 385),
                            styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.contentView = host
        panel.isReleasedWhenClosed = false
        panel.setFrameOrigin(NSPoint(x: -16000, y: -16000))
        panel.orderBack(nil)
        defer { panel.orderOut(nil) }
        func button(_ id: String) async throws -> AnyObject {
            try await waitUntil(id, timeout: .seconds(4)) { findButton(id) != nil }
            guard let found = findButton(id) else { throw CheckFailure("Missing button \(id)") }
            return found
        }
        func press(_ id: String) async throws {
            let element = try await button(id)
            guard element.accessibilityPerformPress?() == true else { throw CheckFailure("Could not press \(id)") }
        }
        func enabled(_ expected: Bool) async throws {
            try await waitUntil("Clear Custom enabled = \(expected)", timeout: .seconds(4)) {
                findButton("clearCustomImages")?.isAccessibilityEnabled?() == expected
            }
        }
        func field(_ placeholder: String) async throws -> NSTextField {
            func find() -> NSTextField? {
                host.layoutSubtreeIfNeeded()
                return descendant(of: host) { $0.isEditable && $0.placeholderString == placeholder && !$0.isHiddenOrHasHiddenAncestor }
            }
            try await waitUntil(placeholder, timeout: .seconds(4)) { find() != nil }
            guard let field = find() else { throw CheckFailure("Missing \(placeholder) input") }
            return field
        }
        func enter(_ text: String, in placeholder: String) async throws {
            let field = try await field(placeholder)
            guard panel.makeFirstResponder(field), let editor = panel.firstResponder as? NSTextView else {
                throw CheckFailure("Could not focus \(placeholder)")
            }
            editor.insertText(text, replacementRange: NSRange(location: 0, length: (editor.string as NSString).length))
        }
        func checkLayout(_ fields: [String], singleRow: Bool) async throws {
            let mode = try await button("clearCustomMode")
            let clear = try await button("clearCustomImages")
            guard let modeRect = mode.accessibilityFrame?(), let clearRect = clear.accessibilityFrame?() else {
                throw CheckFailure("Could not measure cleanup controls")
            }
            var rects: [NSRect] = []
            for placeholder in fields {
                let text = try await field(placeholder)
                rects.append(panel.convertToScreen(text.convert(text.bounds, to: nil)))
            }
            let rowFits = singleRow ? abs(modeRect.midY - clearRect.midY) < 4 : modeRect.minY >= clearRect.maxY
            let bounds = panel.convertToScreen(host.convert(host.bounds, to: nil))
            try check(rowFits && ([modeRect, clearRect] + rects).allSatisfy(bounds.contains) &&
                      rects.allSatisfy { $0.width >= 32 && abs($0.midY - clearRect.midY) < 4 },
                      "\(fields.joined(separator: " to ")) and Clear fit the \(Int(host.bounds.width))-point layout")
        }
        try await waitUntil("isolated Settings history") { model.historyEntries.count == 5 && model.historySettingsReady }
        let original = model.historyEntries.map(\.id)
        try await enabled(false)
        try await checkLayout(["Enter number"], singleRow: true)
        // Start each invalid edit from an enabled state so this also catches stale validation.
        for invalid in ["0", "-1", "1.5", "1e2", " 2", "6", String(repeating: "9", count: 50)] {
            try await enter("5", in: "Enter number")
            try await enabled(true)
            try await enter(invalid, in: "Enter number")
            try await enabled(false)
        }
        try await enter("2", in: "Enter number")
        try await enabled(true)
        try await press("clearCustomImages")
        try await waitUntil("single-image confirmation") { model.storageConfirmation != nil }
        try check(model.storageConfirmation?.plan.affectedIDs == [original[1]], "Typing 2 proposes exactly the second image")
        try await press("cancelStorageChange")
        try await waitUntil("cancel dismissed") { model.storageConfirmation == nil }
        try check(model.historyEntries.map(\.id) == original, "Cancel keeps every entry")

        try await press("clearCustomMode")
        _ = try await button("clearCustomRangeMode")
        guard let picker = NSApp.windows.first(where: { window in
            window.isVisible && window.contentView.map { accessibilityButton("clearCustomRangeMode", in: $0) != nil } == true
        }), let escape = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                          timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: picker.windowNumber,
                                          context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
                                          isARepeat: false, keyCode: 53) else { throw CheckFailure("Missing open mode picker") }
        if !picker.performKeyEquivalent(with: escape) { picker.sendEvent(escape) }
        try await waitUntil("Escape closes picker", timeout: .seconds(4)) { findButton("clearCustomRangeMode") == nil }
        try check(try await field("Enter number").stringValue == "2", "Escape preserves the selected mode and typed number")
        try await press("clearCustomMode")
        try await press("clearCustomRangeMode")
        try await enabled(false)
        try await checkLayout(["Start", "End"], singleRow: true)
        try await enter("2", in: "Start")
        try await enabled(false)
        // Recapturing the oldest fixture on the private clipboard shifts every visible position.
        board.clearContents()
        try check(board.setData(png, forType: .png), "Prepared an isolated screenshot re-copy")
        model.opened()
        try await waitUntil("history reordered while entering range") { model.historyEntries.first?.id == ids.first }
        try await enter("2", in: "End")
        try await enabled(false)
        try await enter("3", in: "End")
        try await enabled(true)
        panel.setContentSize(NSSize(width: 365, height: 385))
        host.layoutSubtreeIfNeeded()
        try await checkLayout(["Start", "End"], singleRow: false)
        try await press("clearCustomImages")
        try await waitUntil("range confirmation") { model.storageConfirmation != nil }
        let chosen = Set(original[1...2])
        try check(model.storageConfirmation?.plan.affectedIDs == chosen, "A new clipboard order cannot move the typed range")
        try await press("confirmStorageChange")
        try await waitUntil("range deletion completed") { !model.isChangingHistory && model.historyEntries.count == 3 }
        let disk = try await HistoryStore(directory: directory).snapshot()
        try check(Set(disk.entries.map(\.id)) == Set(original).subtracting(chosen), "Confirm removes only the two reviewed screenshots on disk")
        await model.finishHistory()

        let files = FileManager.default
        let store = HistoryStore(directory: directory)
        let clearPlan = HistoryChange.clear.plan(for: disk.entries.map(\.id))
        let stamp = HistoryClipboardVersion(board: "fixture", boot: "fixture", version: 1)
        // With search permission, individual indexed files can be read, even if the directory can't be listed.
        try files.setAttributes([.posixPermissions: 0o300], ofItemAtPath: directory.path)
        defer { try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path) }
        let restricted = try await store.snapshot()
        var clearFailed = false
        do { _ = try store.apply(clearPlan, clipboard: stamp, requestedAt: .now) } catch { clearFailed = true }
        try check(restricted.entries.map(\.id) == disk.entries.map(\.id) && restricted.cleanupPending && clearFailed,
                  "A readable index stays usable when directory listing fails, and Clear refuses to claim completion")
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        let restored = try await store.snapshot()
        try check(!restored.cleanupPending && restored.entries.map(\.id) == disk.entries.map(\.id),
                  "Restoring directory access clears the pending notice and retains every indexed image")
        _ = try store.apply(clearPlan, clipboard: stamp, requestedAt: .now)

        // Reopen actual Settings on zero entries and an abandoned screenshot that macOS still holds.
        let leftover = directory.appending(path: "removing-\(UUID())")
        try files.createDirectory(at: leftover, withIntermediateDirectories: false)
        let blocked = leftover.appending(path: "image.png")
        try png.write(to: blocked)
        try files.setAttributes([.immutable: true], ofItemAtPath: blocked.path)
        defer { try? files.setAttributes([.immutable: false], ofItemAtPath: blocked.path) }
        let retryBoard = NSPasteboard.withUniqueName()
        defer { retryBoard.releaseGlobally() }
        let retryModel = PanelModel(pasteboard: retryBoard, historyStore: store)
        let retryHost = NSHostingView(rootView: InkpluckSettingsView(model: retryModel, loginItem: LoginItem(), navigation: navigation)
            .environment(\.accessibilityEnabled, true))
        panel.contentView = retryHost
        try await waitUntil("pending cleanup in Settings") { retryModel.historySettingsReady && retryModel.historyCleanupPending }
        let clearButton = try await button("clearEntireHistory")
        try check(retryModel.historyEntries.isEmpty && clearButton.isAccessibilityEnabled?() == true,
                  "Storage enables Clear History with zero saved images when cleanup needs a retry")
        try await press("clearEntireHistory")
        try await waitUntil("cleanup-only confirmation") { retryModel.storageConfirmation != nil }
        try files.setAttributes([.immutable: false], ofItemAtPath: blocked.path)
        try await press("confirmStorageChange")
        try await waitUntil("cleanup-only confirmation finishes") {
            !retryModel.isChangingHistory && !retryModel.historyCleanupPending && !files.fileExists(atPath: leftover.path)
        }
        try await waitUntil("Clear is disabled after retry") {
            findButton("clearEntireHistory")?.isAccessibilityEnabled?() == false
        }
        try check(retryModel.settingsError == nil && retryModel.historyEntries.isEmpty,
                  "Confirming the retry removes the abandoned screenshot and returns Storage to its normal empty state")
        await retryModel.finishHistory()

        guard let crop = pixels.cropping(to: CGRect(x: 0, y: 0, width: pixels.width - 1, height: pixels.height)),
              let newPNG = NSBitmapImageRep(cgImage: crop).representation(using: .png, properties: [:]) else {
            throw CheckFailure("Could not prepare a distinct screenshot")
        }
        for capturePending in [false, true] {
            try await checkEvictedEditor(pixels, newPNG: newPNG, directory: directory.appending(path: capturePending ? "queued" : "evicted"),
                                         capturePending: capturePending)
        }
        try await checkOverlappingChanges(pixels, originalPNG: png, newPNG: newPNG, directory: directory.appending(path: "batch"))
        try await checkExternalCapacity(pixels, newPNG: newPNG, directory: directory.appending(path: "freed-slot"))
    }

    private static func checkEvictedEditor(_ pixels: CGImage, newPNG: Data, directory: URL, capturePending: Bool) async throws {
        let ids = try await HistoryChecks.seedArchive(pixels, directory: directory, count: 3, limit: 3)
        let oldest = ids[0]
        let other = HistoryStore(directory: directory)
        try other.setActive(oldest)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let model = PanelModel(pasteboard: board, historyStore: HistoryStore(directory: directory))
        model.opened()
        try await waitUntil("oldest image open") { model.activeHistoryID == oldest && model.result?.fragmentMap != nil }
        guard let word = model.result?.fragmentMap?.word(at: CGPoint(x: 230, y: 269)), word.text == "AIRWAY" else {
            throw CheckFailure("Could not prepare the edited history fixture")
        }
        model.commitFragment(word, additive: false)
        model.editCopyPreview("Before eviction")
        if capturePending { model.requestClearCustom(1...1, in: model.historyEntries) }
        board.clearContents()
        try check(board.setData(newPNG, forType: .png), "A distinct screenshot is ready on the private pasteboard")
        if !capturePending {
            try await waitUntil("limit evicts the open image") { !model.historyEntries.contains { $0.id == oldest } }
            model.requestClearCustom(1...1, in: model.historyEntries)
        }
        // In the pending case there's no suspension between writing the board and confirmation:
        // apply's synchronous poll queues the fourth image ahead of the custom deletion.
        guard let targets = model.storageConfirmation?.plan.affectedIDs, targets.count == 1 else {
            throw CheckFailure("Expected a single reviewed image for Clear Custom")
        }
        await model.confirmStorageChange()
        try check(model.historyEntries.count == 2 &&
                  Set(model.historyEntries.map(\.id)).isDisjoint(with: targets) &&
                  model.activeHistoryID == oldest && model.selectionText == "Before eviction",
                  "An unrelated Clear Custom keeps the edited image evicted \(capturePending ? "during confirmation" : "before the request")")
        model.editCopyPreview("Only copy of this edit")
        guard let warning = model.evictedDraftNotice, !warning.isEmpty, model.footerNotice == warning else {
            throw CheckFailure("An unsaved edit to an evicted image needs a visible warning")
        }
        model.copy(all: false)
        try check(board.string(forType: .string) == "Only copy of this edit", "The evicted preview can still be copied")
        try await waitUntil("persistent warning after copy confirmation") { model.footerNotice == warning }

        if capturePending {
            model.requestClearCustom(1...2, in: model.historyEntries)
            await model.confirmStorageChange()
            try check(model.historyEntries.isEmpty && model.activeHistoryID == oldest && model.selectionText == "Only copy of this edit",
                      "Deleting every numbered entry leaves an already evicted editor open")
            board.clearContents()
            guard board.setData(newPNG, forType: .png) else { throw CheckFailure("Could not recopy the new screenshot") }
            try await waitUntil("one new screenshot available") { model.historyEntries.count == 1 }
            let nextID = model.historyEntries[0].id
            model.selectHistory(nextID)
            try await waitUntil("switch to a saved image and its text") { model.activeHistoryID == nextID && model.canCopyAll }
            try check(model.evictedDraftNotice == nil, "The eviction warning belongs only to its open image")
            model.changeMode(.transcript)
            let transcript = model.result?.analysis.transcript ?? ""
            guard let range = transcript.range(of: "AIRWAY") else { throw CheckFailure("Reopened fixture lacks AIRWAY") }
            model.selectNative("AIRWAY", ranges: [NSRange(range, in: transcript)])
            let removal = HistoryChange.clearCustom(1...1).plan(for: [nextID])
            _ = try other.apply(removal, clipboard: HistoryClipboardVersion(board), requestedAt: .now)
            model.editCopyPreview("Unsaved after external removal")
            try check(model.historyEntries.first?.id == nextID && model.footerNotice == warning &&
                      model.selectionText == "Unsaved after external removal",
                      "A failed draft save warns even before the sidebar learns about the removal")
        } else {
            let before = model.historyEntries
            model.requestClearCustom(1...1, in: before)
            let sameTarget = HistoryChange.clearCustom(1...1).plan(for: before.map(\.id))
            _ = try other.apply(sameTarget, clipboard: HistoryClipboardVersion(board), requestedAt: .now)
            await model.confirmStorageChange()
            try check(model.settingsError != nil && model.historyEntries.count == 1 &&
                      model.activeHistoryID == oldest && model.selectionText == "Only copy of this edit",
                      "A custom target removed elsewhere leaves the unrelated editor intact")

            await model.requestClearHistory()
            guard let inserted = try await other.insert(pixels) else { throw CheckFailure("Could not change the clear plan") }
            await model.confirmStorageChange()
            try check(model.storageConfirmation?.plan.affectedIDs.contains(inserted.id) == true &&
                      model.activeHistoryID == oldest && model.selectionText == "Only copy of this edit",
                      "A stale Clear History plan keeps the editor until the replacement plan is confirmed")
            await model.confirmStorageChange()
            try check(model.historyEntries.isEmpty && model.result == nil && model.evictedDraftNotice == nil,
                      "Explicit Clear History closes even an evicted editor and clears its warning")
        }
        await model.finishHistory()
    }

    private static func checkOverlappingChanges(_ pixels: CGImage, originalPNG: Data, newPNG: Data, directory: URL) async throws {
        // Initially C, B, A by recency. B is open and A is the reviewed deletion.
        let ids = try await HistoryChecks.seedArchive(pixels, directory: directory, count: 3, limit: 3)
        let other = HistoryStore(directory: directory)
        try other.setActive(ids[1])
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let model = PanelModel(pasteboard: board, historyStore: HistoryStore(directory: directory))
        model.opened()
        try await waitUntil("edited middle image") { model.activeHistoryID == ids[1] && model.result?.fragmentMap != nil }
        guard let word = model.result?.fragmentMap?.word(at: CGPoint(x: 230, y: 269)) else {
            throw CheckFailure("Could not prepare the two-image batch")
        }
        model.commitFragment(word, additive: false)
        model.editCopyPreview("Edit to B")
        model.requestClearCustom(3...3, in: model.historyEntries)
        let newItem = NSPasteboardItem(), recopy = NSPasteboardItem()
        board.clearContents()
        // Capture reads the batch in reverse to keep the first copied item most recent.
        guard newItem.setData(newPNG, forType: .png), recopy.setData(originalPNG, forType: .png),
              board.writeObjects([newItem, recopy]) else { throw CheckFailure("Could not copy the image batch") }
        let target = directory.appending(path: "entry-\(ids[0])")
        let confirmation = Task.immediate { await model.confirmStorageChange() }
        // Simulate a busy main thread. The writer must finish before its promotion and
        // quota eviction are delivered to the UI, or the race depends on scheduling.
        let deadline = ContinuousClock.now + .seconds(5)
        while FileManager.default.fileExists(atPath: target.path), ContinuousClock.now < deadline { usleep(1_000) }
        let writerFinished = !FileManager.default.fileExists(atPath: target.path)
        await confirmation.value
        try check(writerFinished && model.settingsError == nil && model.historyEntries.count == 2 &&
                  model.historyEntries.last?.id == ids[2] && model.activeHistoryID == ids[1] &&
                  model.selectionText == "Edit to B" && model.evictedDraftNotice != nil,
                  "A queued promotion and quota eviction preserve the edited image while the promoted target is removed")

        // C is now open, D is the locked target, and a second copy removes C after confirmation opens.
        model.selectHistory(ids[2])
        try await waitUntil("opening the surviving image") { model.activeHistoryID == ids[2] && model.canCopyAll }
        let entries = model.historyEntries
        model.requestClearCustom(1...1, in: entries)
        let locked = directory.appending(path: "entry-\(entries[0].id)")
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: locked.path)
        defer { try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: locked.path) }
        let external = HistoryChange.clearCustom(2...2).plan(for: entries.map(\.id))
        _ = try other.apply(external, clipboard: HistoryClipboardVersion(board), requestedAt: .now)
        await model.confirmStorageChange()
        try check(model.settingsError != nil && model.historyEntries.map(\.id) == [entries[0].id] &&
                  model.activeHistoryID == nil && model.result == nil,
                  "A failed clear reports its error and closes the open image actually removed by another copy")
        await model.finishHistory()
    }

    private static func checkExternalCapacity(_ pixels: CGImage, newPNG: Data, directory: URL) async throws {
        let ids = try await HistoryChecks.seedArchive(pixels, directory: directory, count: 3, limit: 3)
        let other = HistoryStore(directory: directory)
        try other.setActive(ids[0])
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let model = PanelModel(pasteboard: board, historyStore: HistoryStore(directory: directory))
        model.opened()
        try await waitUntil("open oldest before a slot is freed") { model.activeHistoryID == ids[0] && model.result?.fragmentMap != nil }
        guard let word = model.result?.fragmentMap?.word(at: CGPoint(x: 230, y: 269)) else { throw CheckFailure("Missing word") }
        model.commitFragment(word, additive: false)
        model.editCopyPreview("Saved before capture")
        // Another copy deletes C, freeing space for D without evicting open A.
        let newest = HistoryChange.clearCustom(1...1).plan(for: model.historyEntries.map(\.id))
        _ = try other.apply(newest, clipboard: HistoryClipboardVersion(board), requestedAt: .now)
        board.clearContents()
        guard board.setData(newPNG, forType: .png) else { throw CheckFailure("Could not copy the new screenshot") }
        try await waitUntil("new screenshot captured") { model.historyEntries.first.map { !ids.contains($0.id) } == true }
        let disk = try await other.snapshot()
        model.editCopyPreview("Saved after capture")
        try check(disk.entries.map(\.id).suffix(2) == [ids[1], ids[0]] && model.historyEntries.map(\.id) == disk.entries.map(\.id) &&
                  model.activeHistoryID == ids[0] && model.evictedDraftNotice == nil &&
                  (try other.selection(for: ids[0])).fragments.map(\.text).joined() == "Saved after capture",
                  "A slot freed by another copy keeps the oldest editor, sidebar row, and saved draft without an eviction warning")
        await model.finishHistory()
    }

    private static func findButton(_ id: String) -> AnyObject? {
        // The picker and confirmation can each be hosted in a separate window.
        for window in NSApp.windows where window.isVisible {
            if let view = window.contentView {
                view.layoutSubtreeIfNeeded()
                if let found = accessibilityButton(id, in: view) { return found }
                // SwiftUI scroll areas expose some controls by location rather than as AX children.
                func hitButton(in child: NSView) -> AnyObject? {
                    let rect = window.convertToScreen(child.convert(child.bounds, to: nil))
                    let hit = view.accessibilityHitTest(NSPoint(x: rect.midX, y: rect.midY)) as AnyObject
                    if hit.accessibilityIdentifier?() == id, hit.accessibilityRole?() == .button { return hit }
                    for subview in child.subviews {
                        if let found = hitButton(in: subview) { return found }
                    }
                    return nil
                }
                if let found = hitButton(in: view) { return found }
            }
        }
        return nil
    }
}
