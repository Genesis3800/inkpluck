import AppKit
import SwiftUI

struct CheckFailure: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}

func check(_ condition: Bool, _ message: String) throws {
    guard condition else { throw CheckFailure(message) }
    print("PASS \(message)")
}

@MainActor
func waitUntil(_ label: String, timeout: Duration = .seconds(30), _ predicate: () -> Bool) async throws {
    let deadline = ContinuousClock.now + timeout
    while !predicate() {
        guard ContinuousClock.now < deadline else { throw CheckFailure("Timed out waiting for \(label).") }
        try await Task.sleep(for: .milliseconds(20))
    }
}

/// Settings kept in memory. macOS leaves a file in the user's Preferences folder for every other kind, also after a removal.
final class MemoryDefaults: UserDefaults, @unchecked Sendable {
    private var values: [String: Any] = [:]
    override func object(forKey key: String) -> Any? { values[key] }
    override func data(forKey key: String) -> Data? { values[key] as? Data }
    override func stringArray(forKey key: String) -> [String]? { values[key] as? [String] }
    override func set(_ value: Any?, forKey key: String) { values[key] = value }
    override func set(_ value: Bool, forKey key: String) { values[key] = value }
    override func set(_ value: Int, forKey key: String) { values[key] = value }
}

/// So that checks can name an app by its identifier alone.
extension CopySource: ExpressibleByStringLiteral {
    init(stringLiteral value: String) { self.init(rawValue: value) }
}

extension NSPasteboard {
    /// The system's unique names come from the clock, so checks that run side by side could share one.
    static func forChecks() -> NSPasteboard { NSPasteboard(name: .init("inkpluck-checks-\(UUID().uuidString)")) }
}

/// Opens the history and one of its images, as a click on its row does.
@MainActor
func openImage(_ id: UUID, in model: PanelModel) async throws {
    model.opened()
    try await waitUntil("history ready") { model.historySettingsReady }
    model.selectHistory(id)
}

extension PanelModel {
    /// What the search found, newest first.
    var foundImages: [UUID] { historyEntries.map(\.id).filter { historySearch?.matches.contains($0) == true } }
}

extension ReaderView {
    /// The reader without the list and its texts.
    init(reader: PanelModel) {
        let heard = reader.historyChanged
        let nowhere = ClipStore(directory: FileManager.default.temporaryDirectory.appending(path: "no-clips"))
        let model = ClipboardModel(reader: reader, clips: ClipHistory(store: nowhere), preferences: Preferences(defaults: MemoryDefaults()),
                                   pasteboard: .forChecks())
        reader.historyChanged = heard
        self.init(model: model, isPage: false)
    }
}

/// The reader on its own, as large as it is in the clipboard window.
@MainActor
func readerAlone(_ model: PanelModel) -> some View {
    ReaderView(reader: model).environment(\.accessibilityEnabled, true)
        .frame(width: PanelMetrics.readerPaneWidth, height: PanelMetrics.height - PanelMetrics.headerHeight)
}

/// Exercise the same private-pasteboard capture and row selection that the app uses.
@MainActor
func collectAndOpen(_ png: Data, in model: PanelModel, on board: NSPasteboard) async throws {
    model.opened()
    try await waitUntil("private history ready") { model.historySettingsReady }
    let existing = Set(model.historyEntries.map(\.id))
    board.clearContents()
    guard board.setData(png, forType: .png) else { throw CheckFailure("Could not copy fixture image.") }
    model.opened()
    try await waitUntil("new history image") { model.historyEntries.first.map { !existing.contains($0.id) } == true }
    guard let id = model.historyEntries.first?.id else { throw CheckFailure("Missing captured fixture.") }
    model.selectHistory(id)
    try await waitUntil("fixture opened") { model.activeHistoryID == id && model.result != nil }
}

@MainActor
func descendant<T: NSView>(of view: NSView, matching predicate: (T) -> Bool) -> T? {
    if let match = view as? T, predicate(match) { return match }
    for child in view.subviews {
        if let match = descendant(of: child, matching: predicate) { return match }
    }
    return nil
}

@MainActor
func drag(in imageView: NSImageView, image: NSImage, from start: CGPoint,
                  to end: CGPoint, modifiers: NSEvent.ModifierFlags = []) async throws {
    guard let window = imageView.window else { throw CheckFailure("Image has no window.") }
    let scale = min(imageView.bounds.width / image.size.width, imageView.bounds.height / image.size.height)
    let offsetX = imageView.bounds.midX - image.size.width * scale / 2
    let offsetY = imageView.bounds.midY - image.size.height * scale / 2
    let halfway = CGPoint(x: (start.x + end.x) / 2, y: (start.y + end.y) / 2)
    let events: [(NSEvent.EventType, CGPoint)] = [(.leftMouseDown, start), (.leftMouseDragged, halfway),
                                                   (.leftMouseDragged, end), (.leftMouseUp, end)]
    for (index, pair) in events.enumerated() {
        let (type, point) = pair
        let sourceY = imageView.isFlipped ? point.y : image.size.height - point.y
        let local = CGPoint(x: offsetX + point.x * scale, y: offsetY + sourceY * scale)
        guard let event = NSEvent.mouseEvent(
            with: type, location: imageView.convert(local, to: nil), modifierFlags: modifiers,
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            eventNumber: index, clickCount: 1, pressure: 1
        ) else { throw CheckFailure("Unable to construct a window-local mouse event.") }
        NSApp.postEvent(event, atStart: false)
        try await Task.sleep(for: .milliseconds(35))
    }
}

@MainActor
func copyShortcut(in window: NSWindow, clipboard: NSPasteboard, expected: String, label: String) throws {
    let version = clipboard.changeCount
    guard let key = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                                     timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                     context: nil, characters: "c", charactersIgnoringModifiers: "c",
                                     isARepeat: false, keyCode: 8) else { throw CheckFailure("No copy key event.") }
    if !window.performKeyEquivalent(with: key) { window.sendEvent(key) }
    let actual = clipboard.string(forType: .string)
    guard clipboard.changeCount != version && actual == expected else {
        throw CheckFailure("\(label) ⌘C expected \(expected.debugDescription), received \(String(describing: actual)).")
    }
    print("PASS \(label) ⌘C writes exactly \(expected) to the private clipboard")
}

@MainActor
func previewUndo(in window: NSWindow, redo: Bool = false) throws {
    let flags: NSEvent.ModifierFlags = redo ? [.command, .shift] : .command
    guard let key = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                                     timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                     context: nil, characters: redo ? "Z" : "z", charactersIgnoringModifiers: "z",
                                     isARepeat: false, keyCode: 6) else { throw CheckFailure("No undo key event.") }
    if !window.performKeyEquivalent(with: key) { window.sendEvent(key) }
}

@MainActor
func accessibilityButton(_ id: String, in element: AnyObject) -> AnyObject? {
    if element.accessibilityRole?() == .button, element.accessibilityIdentifier?() == id { return element }
    for child in element.accessibilityChildren?() ?? [] {
        if let match = accessibilityButton(id, in: child as AnyObject) { return match }
    }
    return nil
}

@MainActor
func pressButton(_ id: String, in host: NSView) async throws {
    try await waitUntil(id) {
        host.layoutSubtreeIfNeeded()
        return accessibilityButton(id, in: host) != nil
    }
    guard accessibilityButton(id, in: host)?.accessibilityPerformPress?() == true else {
        throw CheckFailure("Could not press \(id).")
    }
}

@MainActor
func copyPreview(in host: NSView) -> NSTextView? {
    descendant(of: host) { $0.accessibilityIdentifier() == "copyPreviewField" }
}

@MainActor
func focusPreview(in host: NSView, showing expected: String) async throws -> NSTextView {
    try await waitUntil("Copy Preview shows " + expected) {
        host.layoutSubtreeIfNeeded()
        return copyPreview(in: host)?.string == expected
    }
    guard let field = copyPreview(in: host), let window = host.window, field.isEditable,
          window.makeFirstResponder(field), window.firstResponder === field else {
        throw CheckFailure("Copy Preview could not take keyboard focus.")
    }
    return field
}

@MainActor
func removeFromContextMenu(_ index: Int, in host: NSView, model: PanelModel, clickBadge: Bool) async throws {
    try await waitUntil("numbered highlights") {
        host.layoutSubtreeIfNeeded()
        return descendant(of: host) { (view: FragmentSelectionView) in
            view.highlights.count == model.fragments.count
        } != nil
    }
    guard let canvas: FragmentSelectionView = descendant(of: host, matching: { !$0.highlights.isEmpty }),
          let box = model.fragments[index].span.boxes.first, let window = canvas.window else {
        throw CheckFailure("Missing source highlight.")
    }
    let scale = min(canvas.bounds.width / canvas.sourceSize.width, canvas.bounds.height / canvas.sourceSize.height)
    let offset = CGPoint(x: canvas.bounds.midX - canvas.sourceSize.width * scale / 2,
                         y: canvas.bounds.midY - canvas.sourceSize.height * scale / 2)
    func menu(at location: CGPoint) throws -> NSMenu? {
        guard let event = NSEvent.mouseEvent(with: .rightMouseDown, location: location,
                                             modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                             windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                             clickCount: 1, pressure: 1) else { throw CheckFailure("Missing right-click.") }
        return canvas.menu(for: event)
    }
    let center = CGPoint(x: offset.x + box.midX * scale, y: offset.y + box.midY * scale)
    var location = canvas.convert(center, to: nil)
    if clickBadge {
        // The badge sits just left of the first outlined line, at a fixed size in window points.
        let leading = CGPoint(x: offset.x + box.minX * scale, y: center.y)
        let origin = canvas.convert(leading, to: nil)
        location = CGPoint(x: origin.x - 8, y: origin.y)
    }
    let id = model.fragments[index].id
    let count = model.fragments.count
    let empty = canvas.convert(CGPoint(x: canvas.bounds.maxX - 1, y: canvas.bounds.maxY - 1), to: nil)
    try check(try menu(at: empty)?.item(withTitle: "Remove This Piece") == nil,
              "Right-clicking outside a highlight cannot remove a fragment")
    guard let item = try menu(at: location)?.item(withTitle: "Remove This Piece"), let action = item.action,
          NSApp.sendAction(action, to: item.target, from: item) else {
        throw CheckFailure("The numbered highlight’s Remove This Piece menu action did not run.")
    }
    try check(model.fragments.count == count - 1 && !model.fragments.contains { $0.id == id },
              "Remove This Piece removes only the right-clicked " + (clickBadge ? "numbered badge" : "source highlight"))
}

@main
struct FragmentCopyChecks {
    @MainActor static func main() {
        // Each line reaches the mode's log at once, also when the output goes to a file and the mode then crashes.
        setvbuf(stdout, nil, _IOLBF, 0)
        NSApplication.shared.setActivationPolicy(.prohibited)
        KeyboardGuard.start()
        if CommandLine.arguments.count == 4 {
            PictureFile.folder = URL(fileURLWithPath: CommandLine.arguments[2]).appending(path: "Dragged Picture", directoryHint: .isDirectory)
        }
        Task { @MainActor in
            do {
                if CommandLine.arguments.count == 2, CommandLine.arguments[1] == "prepare-reader" {
                    // macOS prepares the document reader once per app and macOS build. Do it before any check waits on it.
                    let readiness = ReaderReadiness(steps: .system, clock: SystemReadingClock())
                    readiness.start()
                    try await waitUntil("document reader prepared", timeout: .seconds(600)) { readiness.isReady && !readiness.isPreparing }
                } else if CommandLine.arguments.count == 4, CommandLine.arguments[3] == "clips" {
                    try await ClipChecks.run(directory: URL(fileURLWithPath: CommandLine.arguments[2]))
                } else if CommandLine.arguments.count == 4, CommandLine.arguments[3] == "pins" {
                    try await PinChecks.run(directory: URL(fileURLWithPath: CommandLine.arguments[2]))
                } else if CommandLine.arguments.count == 4, CommandLine.arguments[3] == "window" {
                    try await WindowChecks.run(directory: URL(fileURLWithPath: CommandLine.arguments[2]))
                } else if CommandLine.arguments.count == 4, CommandLine.arguments[3] == "model" {
                    try await ClipboardModelChecks.run(directory: URL(fileURLWithPath: CommandLine.arguments[2]))
                } else if CommandLine.arguments.count == 4, CommandLine.arguments[3] == "whole" {
                    try await WholeWindowChecks.run(directory: URL(fileURLWithPath: CommandLine.arguments[2]))
                } else if CommandLine.arguments.count == 4, CommandLine.arguments[3] == "list" {
                    try await ListChecks.run(directory: URL(fileURLWithPath: CommandLine.arguments[2]))
                } else if CommandLine.arguments.count == 4, CommandLine.arguments[3] == "reader-pane" {
                    try await ReaderPaneChecks.run(directory: URL(fileURLWithPath: CommandLine.arguments[2]))
                } else if CommandLine.arguments.count == 4, CommandLine.arguments[3] == "text-pane" {
                    try await TextPaneChecks.run(directory: URL(fileURLWithPath: CommandLine.arguments[2]))
                } else if CommandLine.arguments.count == 4, CommandLine.arguments[3] == "pdf" {
                    try await PDFChecks.run(directory: URL(fileURLWithPath: CommandLine.arguments[2]))
                } else if CommandLine.arguments.count == 4, CommandLine.arguments[3] == "preferences" {
                    try await PreferenceChecks.run(directory: URL(fileURLWithPath: CommandLine.arguments[2]))
                } else if CommandLine.arguments.count == 4, CommandLine.arguments[3] == "reader" {
                    try await ReaderPipelineChecks.run(directory: URL(fileURLWithPath: CommandLine.arguments[2]))
                } else if CommandLine.arguments.count == 4, CommandLine.arguments[3] == "ring" {
                    try await RingChecks.run(directory: URL(fileURLWithPath: CommandLine.arguments[2]))
                } else if CommandLine.arguments.count == 4, CommandLine.arguments[3] == "readings" {
                    try await ReadingChecks.run(directory: URL(fileURLWithPath: CommandLine.arguments[2]))
                } else if CommandLine.arguments.count == 4, CommandLine.arguments[3] == "copy-image" {
                    try await CopyImageChecks.run(fixture: URL(fileURLWithPath: CommandLine.arguments[1]),
                                                  directory: URL(fileURLWithPath: CommandLine.arguments[2]))
                } else if CommandLine.arguments.count == 4, CommandLine.arguments[3] == "cleanup" {
                    try await StorageCleanupChecks.run(fixture: URL(fileURLWithPath: CommandLine.arguments[1]),
                                                       directory: URL(fileURLWithPath: CommandLine.arguments[2]))
                } else if CommandLine.arguments.count == 4, CommandLine.arguments[3] == "flow" {
                    try await HistoryFlowChecks.run(directory: URL(fileURLWithPath: CommandLine.arguments[2]))
                } else if CommandLine.arguments.count == 4, CommandLine.arguments[3] == "zoom" {
                    try await ZoomChecks.run(directory: URL(fileURLWithPath: CommandLine.arguments[2]))
                } else if CommandLine.arguments.count == 4, CommandLine.arguments[3] == "links" {
                    try await LinkChecks.run(directory: URL(fileURLWithPath: CommandLine.arguments[2]))
                } else if CommandLine.arguments.count == 4, CommandLine.arguments[3] == "document" {
                    try await TableChecks.run()
                    try await ParagraphChecks.run()
                    try await DocumentInteractionChecks.run()
                    try await DeleteSelectionChecks.run()
                } else if CommandLine.arguments.count == 4, CommandLine.arguments[3] == "appearance" {
                    try await AppearanceChecks.run(directory: URL(fileURLWithPath: CommandLine.arguments[2]))
                    try await ChangelogChecks.run()
                } else if CommandLine.arguments.count == 4, CommandLine.arguments[3] == "search" {
                    try await SearchChecks.run(fixture: URL(fileURLWithPath: CommandLine.arguments[1]),
                                               directory: URL(fileURLWithPath: CommandLine.arguments[2]))
                } else if CommandLine.arguments.count == 4, CommandLine.arguments[3] == "settings" {
                    try await HistoryChecks.settings(fixture: CommandLine.arguments[1],
                                                     directory: URL(fileURLWithPath: CommandLine.arguments[2]))
                } else if CommandLine.arguments.count == 4 {
                    try await HistoryChecks.run(fixture: CommandLine.arguments[1],
                                                directory: URL(fileURLWithPath: CommandLine.arguments[2]),
                                                relaunch: CommandLine.arguments[3] == "relaunch")
                } else {
                    try await run()
                }
                exit(0)
            } catch { print("FAIL", error); exit(1) }
        }
        NSApp.run()
    }

    @MainActor static func run() async throws {
        let clipboard = NSPasteboard.forChecks()
        defer { clipboard.releaseGlobally() }
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = PanelModel(pasteboard: clipboard, historyStore: HistoryStore(directory: directory))
        let host = NSHostingView(rootView: readerAlone(model))
        let panel = GestureTestPanel(contentRect: CGRect(origin: CGPoint(x: -16000, y: -16000), size: host.fittingSize),
                                     styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.contentView = host
        panel.isReleasedWhenClosed = false
        panel.orderBack(nil)
        defer { panel.orderOut(nil) }
        let bytes = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))
        try await collectAndOpen(bytes, in: model, on: clipboard)
        try await waitUntil("fixture recognition") { model.result?.fragmentMap != nil && model.canCopyAll }
        guard let result = model.result, let map = result.fragmentMap else { throw CheckFailure("No geometry.") }
        try check(clipboard.data(forType: .png) == bytes, "Opening and recognizing preserve clipboard contents")
        func imageView() -> NSImageView? { descendant(of: host) { $0.image === result.image } }
        try await waitUntil("panel image") { imageView() != nil }
        guard let surface = imageView() else { throw CheckFailure("No image.") }

        // Coordinates come from the fixture, independently of Vision's character boxes.
        try await drag(in: surface, image: result.image, from: CGPoint(x: 181, y: 269), to: CGPoint(x: 319, y: 269))
        try await waitUntil("ordinary drag of WAY") { model.selectionText == "WAY" }
        model.copy(all: false)
        try check(clipboard.string(forType: .string) == "WAY", "Ordinary selection copies one partial word")
        try await drag(in: surface, image: result.image, from: CGPoint(x: 197, y: 69), to: CGPoint(x: 82, y: 69),
                 modifiers: .command)
        try await waitUntil("Command-drag of KEY") { model.fragments.count == 2 }
        try check(model.fragments.map(\.span.text) == ["WAY", "KEY"], "Command-drag appends in gesture order")
        try copyShortcut(in: panel, clipboard: clipboard, expected: "WAYKEY", label: "Picture")

        let spans = model.fragments.map(\.span)
        let editor = try await focusPreview(in: host, showing: "WAYKEY")
        guard let viewport = editor.enclosingScrollView, let picture = imageView()?.enclosingScrollView else {
            throw CheckFailure("Copy Preview needs a scroll viewport.")
        }
        func frames() -> [CGRect] { [viewport, picture].map { $0.convert($0.bounds, to: host) } }
        let framesBefore = frames()
        editor.insertText("Key", replacementRange: NSRange(location: 3, length: 3))
        try await waitUntil("edited preview") { model.selectionText == "WAYKey" }
        try check(model.fragments.map(\.span) == spans, "Editing Copy Preview keeps both source ranges")
        try copyShortcut(in: panel, clipboard: clipboard, expected: "WAYKey", label: "Focused Copy Preview caret")
        editor.setSelectedRange(NSRange(location: 2, length: 3))
        try copyShortcut(in: panel, clipboard: clipboard, expected: "YKe", label: "Selected substring in Copy Preview")
        editor.setSelectedRange(NSRange(location: 3, length: 0))
        editor.insertText(" · ", replacementRange: NSRange(location: 3, length: 0))
        try await waitUntil("separator across fragments") { model.selectionText == "WAY · Key" }
        try copyShortcut(in: panel, clipboard: clipboard, expected: "WAY · Key", label: "Edited separator")
        model.editCopyPreview(String(repeating: "Many lines of editable text\n", count: 30))
        try await waitUntil("long preview") { editor.string.hasPrefix("Many lines") }
        host.layoutSubtreeIfNeeded()
        try check(frames() == framesBefore, "Long multiline text keeps the picture and preview frame fixed")
        model.editCopyPreview("WAY · Key")
        model.copy(all: true)
        try check(clipboard.string(forType: .string) == result.analysis.transcript,
                  "Copy All keeps the complete original transcript")
        try await PanelZoomChecks.run(model: model, clipboard: clipboard, result: result, panel: panel, host: host)
        let editedKeyID = model.fragments[1].id
        model.dismissed()
        model.opened()
        try check(model.selectionText == "WAYKey", "Reopening keeps edits for the displayed screenshot")
        let savedIDs = model.historyEntries.map(\.id)
        clipboard.clearContents()
        try check(clipboard.setData(Data([0, 1, 2]), forType: .png), "The private board accepts a malformed image fixture")
        model.opened()
        // Pausing drains the capture already accepted by the monitor.
        await model.setAutomaticCollection(false)
        try check(model.historyEntries.map(\.id) == savedIDs && model.canCopySelection && model.selectionText == "WAYKey",
                  "An invalid clipboard image preserves the open image and edited fragments")
        await model.setAutomaticCollection(true)
        try await waitUntil("restored image") { imageView() != nil }
        guard let restoredSurface = imageView() else { throw CheckFailure("No restored image.") }
        try await drag(in: restoredSurface, image: result.image, from: CGPoint(x: 610, y: 70),
                       to: CGPoint(x: 700, y: 70), modifiers: .command)
        try check(model.selectionText == "WAYKey" && model.notice?.contains("locate letters") == true,
                  "Command-drag outside recognized text preserves earlier edits")

        guard let keypad = map.word(at: CGPoint(x: 110, y: 69)) else { throw CheckFailure("No KEYPAD word.") }
        model.commitFragment(keypad, additive: true)
        try check(model.selectionText == "WAYKeyPAD", "An overlapping drag keeps edits and adds only new characters")
        try await removeFromContextMenu(1, in: host, model: model, clickBadge: true)
        try check(!model.fragments.contains { $0.id == editedKeyID }, "The correct selection was removed")
        try check(model.selectionText == "WAYPAD", "Removing a fragment preserves the remaining order")
        model.editCopyPreview("")
        let clipboardVersion = clipboard.changeCount
        model.copy(all: false)
        try check(model.hasSelection && !model.canCopySelection && clipboard.changeCount == clipboardVersion,
                  "An empty edited preview remains clearable and leaves the clipboard untouched")
        model.copy(all: true)
        try check(clipboard.string(forType: .string) == result.analysis.transcript,
                  "Copy All preserves the original transcript when the edited preview is empty")
        try await drag(in: restoredSurface, image: result.image, from: CGPoint(x: 197, y: 69), to: CGPoint(x: 82, y: 69))
        try await waitUntil("replacement drag") { model.fragments.map(\.text) == ["KEY"] }
        model.clearAllFragments()
        try check(!model.canCopySelection && model.canCopyAll, "Clearing selection still allows Copy All")
        model.commitFragment(keypad, additive: false)
        model.undoClearFragments()
        try check(!model.canUndoClearFragments && model.selectionText == "KEYPAD",
                  "A new selection supersedes Undo for the previous Clear All")
        guard let middle = map.span(in: (keypad.range.lowerBound + 3)..<(keypad.range.lowerBound + 5)) else {
            throw CheckFailure("No PA inside KEYPAD.")
        }
        model.commitFragment(middle, additive: false)
        model.commitFragment(spans[0], additive: true)
        model.commitFragment(keypad, additive: true)
        try check(model.fragments.map(\.text) == ["KEY", "PA", "D", "WAY"] && model.selectionText == "KEYPADWAY",
                  "Command-dragging across a selected piece adds the letters before and after it in reading order")
        host.layoutSubtreeIfNeeded()
        guard let canvas: FragmentSelectionView = descendant(of: host, matching: { _ in true }) else {
            throw CheckFailure("Missing selection canvas.")
        }
        let cancelRequests = panel.cancelRequests
        canvas.cancelOperation(nil)
        try check(panel.cancelRequests == cancelRequests + 1 && model.selectionText == "KEYPADWAY",
                  "Cancelling on the image without a drag passes the request on to the panel")
        func keypadPart(_ offsets: Range<Int>) throws -> FragmentSpan {
            let start = keypad.range.lowerBound
            guard let part = map.span(in: (start + offsets.lowerBound)..<(start + offsets.upperBound)) else {
                throw CheckFailure("Missing KEYPAD subrange.")
            }
            return part
        }
        // Reverse gesture order within the bridge, with two unrelated gestures in between and after it.
        model.commitFragment(try keypadPart(3..<4), additive: false) // P
        let editedID = model.fragments[0].id
        model.editCopyPreview("p")
        model.commitFragment(spans[0], additive: true) // WAY
        model.commitFragment(try keypadPart(1..<2), additive: true) // E
        model.commitFragment(try keypadPart(0..<1), additive: true) // K
        let beforeBridge = model.fragments.map(\.id)
        model.commitFragment(try keypadPart(1..<4), additive: true) // EYP
        try check(model.fragments.map(\.text) == ["E", "Y", "p", "WAY", "K"] &&
                  model.fragments[2].id == editedID && model.fragments.suffix(2).map(\.id) == [beforeBridge[1], beforeBridge[3]],
                  "Bridging reverse-ordered fragments preserves their edits and the order of unrelated gestures")
        panel.makeFirstResponder(canvas)
        try copyShortcut(in: panel, clipboard: clipboard, expected: "EYpWAYK", label: "Joined disjoint fragments")
        model.commitFragment(try keypadPart(2..<3), additive: false) // Y
        model.commitFragment(try keypadPart(1..<2), additive: true) // E
        let previousIDs = model.fragments.map(\.id)
        model.commitFragment(try keypadPart(1..<3), additive: true) // EY was already fully selected
        try check(model.selectionText == "EY" && model.fragments.map(\.id) == Array(previousIDs.reversed()),
                  "A connecting drag reorders already-selected letters without duplicating them")
        let orderedIDs = model.fragments.map(\.id)
        model.commitFragment(try keypadPart(1..<3), additive: true)
        try check(model.fragments.map(\.id) == orderedIDs, "Repeating the same connecting drag leaves the fragments intact")
        model.commitFragment(spans[0], additive: false)
        model.commitFragment(spans[1], additive: true)
        let repeatEditor = try await focusPreview(in: host, showing: "WAYKEY")
        repeatEditor.insertText("AA", replacementRange: NSRange(location: 0, length: 3))
        repeatEditor.insertText("AA", replacementRange: NSRange(location: 2, length: 3))
        try check(model.fragments.map(\.text) == ["AA", "AA"], "Each preview edit stays attached to its original highlight")
        repeatEditor.breakUndoCoalescing()
        try await Task.sleep(for: .milliseconds(50))
        repeatEditor.insertText("", replacementRange: NSRange(location: 0, length: 2))
        try check(model.fragments.map(\.text) == ["", "AA"], "Deleting repeated characters changes the fragment under the edit")
        try await Task.sleep(for: .milliseconds(50))
        let undoClipboard = clipboard.changeCount
        try previewUndo(in: panel)
        try check(model.fragments.map(\.text) == ["AA", "AA"] && clipboard.changeCount == undoClipboard,
                  "Preview ⌘Z restores each identical fragment to its source without changing the clipboard")
        repeatEditor.setSelectedRange(NSRange(location: repeatEditor.string.utf16.count, length: 0))
        try copyShortcut(in: panel, clipboard: clipboard, expected: "AAAA", label: "Preview caret after native Undo")
        let redoClipboard = clipboard.changeCount
        try previewUndo(in: panel, redo: true)
        try check(model.fragments.map(\.text) == ["", "AA"] && clipboard.changeCount == redoClipboard,
                  "Preview ⇧⌘Z preserves repeated-fragment ownership and the clipboard")
        repeatEditor.setSelectedRange(NSRange(location: repeatEditor.string.utf16.count, length: 0))
        try copyShortcut(in: panel, clipboard: clipboard, expected: "AA", label: "Preview caret after native Redo")
        try await removeFromContextMenu(0, in: host, model: model, clickBadge: true)
        try check(model.selectionText == "AA" && model.fragments.first?.span == spans[1],
                  "Removing the emptied highlight retains the later fragment with identical text")
        let oldEditor = try await focusPreview(in: host, showing: "AA")
        oldEditor.setSelectedRange(NSRange(location: 0, length: 1))
        model.commitFragment(spans[0], additive: false)
        let beforeStaleCopy = clipboard.changeCount
        oldEditor.copy(nil)
        try check(clipboard.changeCount == beforeStaleCopy || clipboard.string(forType: .string) == "WAY",
                  "A stale preview cannot copy a substring from the previous highlight")
        _ = try await focusPreview(in: host, showing: "WAY")
        model.commitFragment(spans[1], additive: false)
        oldEditor.insertText("stale", replacementRange: NSRange(location: 0, length: 1))
        try check(model.selectionText == "KEY", "A stale editor cannot overwrite a replacement selection")
        let sharedEditor = try await focusPreview(in: host, showing: "KEY")
        model.editCopyPreview("a newer preview edit")
        sharedEditor.insertText("old", replacementRange: NSRange(location: 0, length: 1))
        try check(model.selectionText == "a newer preview edit",
                  "A stale editor cannot overwrite a newer edit to the same fragments")
        try await PanelZoomChecks.transcript(model: model, clipboard: clipboard, panel: panel, host: host)
        try await checkBridgedWhitespace(directory.appending(path: "bridge-whitespace"))
    }

    @MainActor private static func checkBridgedWhitespace(_ directory: URL) async throws {
        let stage = try await ReadingStage(directory, images: 1)
        try await stage.open(0)
        var reading = stage.reading(0) // ALPHA BETA, with no box for its space
        var second = reading.lines[0]
        second.start = reading.text.count + 1
        second.boxes = second.boxes.map { $0.isNull ? $0 : $0.offsetBy(dx: 0, dy: 30) }
        second.bounds = second.bounds.offsetBy(dx: 0, dy: 30)
        reading.lines.append(second)
        reading.text += "\n" + second.text
        try await waitUntil("stand-in reader requested") { stage.document.waiting == 1 }
        stage.document.answer(with: reading)
        try await waitUntil("stand-in lines") { stage.model.result?.fragmentMap != nil && stage.hasSavedReading(0) }
        guard let map = stage.model.result?.fragmentMap, let alpha = map.span(in: 0..<5), let beta = map.span(in: 6..<10),
              let line = map.span(in: 0..<10), let secondAlpha = map.span(in: 11..<16),
              let secondBeta = map.span(in: 17..<21), let bridge = map.span(in: 0..<16) else {
            throw CheckFailure("Missing stand-in line ranges.")
        }
        let model = stage.model!
        guard let be = map.span(in: 6..<8) else { throw CheckFailure("Missing BE in BETA.") }
        model.commitFragment(alpha, additive: false)
        model.commitFragment(be, additive: true)
        model.commitFragment(line, additive: true)
        try check(model.removeNewestSelection() && model.selectionText == "ALPHABE",
                  "Deleting a bridge removes its unboxed space along with its visible letters")
        try check(model.restoreRemovedSelection() && model.selectionText == "ALPHA BETA",
                  "Undo restores both the space and letters of the bridge")
        let savedPreview = model.previewSnapshot
        model.editCopyPreview("XBETA", replacing: NSRange(location: 0, length: 6))
        model.restorePreview(savedPreview)
        try check(model.removeNewestSelection() && model.selectionText == "ALPHABE" && model.restoreRemovedSelection(),
                  "Undo of a preview edit restores which drag owns the unboxed space")
        model.editCopyPreview("Alpha•BETA", replacing: NSRange(location: 0, length: 6))
        try check(model.removeNewestSelection() && model.selectionText == "AlphaBE",
                  "Deleting an edited bridge retains the edited word and removes the edited separator")
        try check(model.restoreRemovedSelection() && model.selectionText == "Alpha•BETA",
                  "Undo restores the user's edit to the joined separator")

        model.commitFragment(beta, additive: false)
        model.commitFragment(alpha, additive: true)
        model.commitFragment(line, additive: true)
        model.commitFragment(line, additive: true)
        try check(model.fragments.count == 2 && model.selectionText == "ALPHA BETA",
                  "Joining words keeps their unboxed space exactly once without an extra highlight")
        try check(model.removeNewestSelection() && model.selectionText == "BETAALPHA",
                  "Deleting a whitespace-only drag restores both words in the original gesture order")
        try check(model.restoreRemovedSelection() && model.selectionText == "ALPHA BETA",
                  "Undo restores the whitespace-only drag and its joined order")

        guard let t = map.span(in: 8..<9) else { throw CheckFailure("Missing T.") }
        model.commitFragment(t, additive: false)
        model.commitFragment(be, additive: true)
        model.commitFragment(alpha, additive: true)
        let alphaID = model.fragments[2].id
        model.commitFragment(line, additive: true)
        model.removeFragment(alphaID)
        try check(model.removeNewestSelection() && model.selectionText == "TBE",
                  "Deleting a bridge with visible letters restores order after its whitespace-bearing highlight was removed")
        try check(model.restoreRemovedSelection() && model.selectionText == "BETA" &&
                  model.restoreRemovedSelection() && model.selectionText == "ALPHA BETA",
                  "Undo restores the surviving bridge and then its independently removed highlight")

        guard let spacedB = map.span(in: 5..<7) else { throw CheckFailure("Missing space and B.") }
        model.commitFragment(alpha, additive: false)
        model.commitFragment(beta, additive: true)
        model.commitFragment(line, additive: true)
        try check(model.removeNewestSelection(), "Delete removes the space between two words in reading order")
        model.commitFragment(spacedB, additive: true)
        try check(!model.restoreRemovedSelection() && model.selectionText == "ALPHA BETA",
                  "Undo can't duplicate a removed separator that a new drag reclaimed from the opposite word")

        // B, D, C, A: both members of the lower line lie between the upper line's words.
        guard let lowerLine = map.span(in: 11..<21) else { throw CheckFailure("Missing lower line.") }
        model.commitFragment(beta, additive: false)
        model.commitFragment(secondBeta, additive: true)
        model.commitFragment(secondAlpha, additive: true)
        model.commitFragment(alpha, additive: true)
        let interleaved = model.fragments.map(\.id)
        model.commitFragment(line, additive: true)
        try check(model.removeNewestSelection() && model.fragments.map(\.id) == interleaved,
                  "Deleting the upper bridge restores its words on either side of the lower ones")
        model.commitFragment(lowerLine, additive: true)
        try check(model.restoreRemovedSelection() && model.fragments.map(\.id) == [interleaved[3], interleaved[0], interleaved[2], interleaved[1]],
                  "Undo rejoins the upper line without reversing a new, independently joined lower line")

        model.commitFragment(secondAlpha, additive: false)
        model.editCopyPreview("Edited")
        model.commitFragment(secondBeta, additive: true)
        model.commitFragment(line, additive: true)
        let ids = model.fragments.map(\.id)
        model.commitFragment(bridge, additive: true)
        model.copy(all: false)
        let expectedIDs = [ids[2], ids[0], ids[1]]
        try check(model.fragments.map(\.id) == expectedIDs && model.fragments.map(\.text) == ["ALPHA BETA\n", "Edited", "BETA"] &&
                  stage.board.string(forType: .string) == "ALPHA BETA\nEditedBETA",
                  "A connecting drag across two lines copies their newline and preserves edits and unrelated fragments")
        await stage.finish()

        let reopened = try await ReadingStage(directory, images: 0)
        try await reopened.open(0, waitForText: true)
        try await waitUntil("restored lines") { reopened.model.result?.fragmentMap != nil }
        reopened.model.commitFragment(bridge, additive: true)
        try check(reopened.model.fragments.map(\.id) == expectedIDs && reopened.model.selectionText == "ALPHA BETA\nEditedBETA",
                  "The joined newline and its neighbouring edits survive relaunch and a repeated connecting drag")
        try check(reopened.model.removeNewestSelection() && reopened.model.fragments.map(\.id) == ids &&
                  reopened.model.selectionText == "EditedBETAALPHA BETA",
                  "Deleting a saved cross-line bridge restores original order and preserves earlier edits")
        try check(reopened.model.restoreRemovedSelection() && reopened.model.fragments.map(\.id) == expectedIDs &&
                  reopened.model.selectionText == "ALPHA BETA\nEditedBETA",
                  "Undo after relaunch restores the newline and preserves both the joined order and earlier edits")
        await reopened.finish()
    }
}
