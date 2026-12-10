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
