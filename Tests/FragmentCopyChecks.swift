import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct CheckFailure: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}

func check(_ condition: Bool, _ message: String) throws {
    guard condition else { throw CheckFailure(message) }
    print("PASS \(message)")
}

@MainActor
func waitUntil(_ label: String, _ predicate: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(30)
    while !predicate() {
        guard ContinuousClock.now < deadline else { throw CheckFailure("Timed out waiting for \(label).") }
        try await Task.sleep(for: .milliseconds(20))
    }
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
    try check(clipboard.changeCount != version && clipboard.string(forType: .string) == expected,
              "\(label) ⌘C writes exactly \(expected) to the private clipboard")
}

@MainActor
func pressButton(_ id: String, in host: NSView) async throws {
    func find(in element: AnyObject) -> AnyObject? {
        if element.accessibilityRole?() == .button, element.accessibilityIdentifier?() == id { return element }
        for child in element.accessibilityChildren?() ?? [] {
            if let match = find(in: child as AnyObject) { return match }
        }
        return nil
    }
    try await waitUntil(id) {
        host.layoutSubtreeIfNeeded()
        return find(in: host) != nil
    }
    guard find(in: host)?.accessibilityPerformPress?() == true else {
        throw CheckFailure("Could not press \(id).")
    }
}

@main
struct FragmentCopyChecks {
    @MainActor static func main() {
        NSApplication.shared.setActivationPolicy(.prohibited)
        Task { @MainActor in
            do {
                if CommandLine.arguments.count == 4, CommandLine.arguments[3] == "search" {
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
        let clipboard = NSPasteboard.withUniqueName()
        defer { clipboard.releaseGlobally() }
        clipboard.clearContents()
        clipboard.setString("existing clipboard", forType: .string)
        let model = PanelModel(pasteboard: clipboard)
        let panel = NSPanel(contentRect: NSRect(x: -16000, y: -16000, width: 428, height: 240),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        let host = NSHostingView(rootView: PanelView(model: model).environment(\.accessibilityEnabled, true))
        panel.contentView = host
        panel.isReleasedWhenClosed = false
        panel.orderBack(nil)
        defer { panel.orderOut(nil) }
        func fitPanel() {
            panel.setContentSize(host.fittingSize)
            panel.setFrameOrigin(CGPoint(x: -16000, y: -16000))
            host.layoutSubtreeIfNeeded()
        }
        fitPanel()
        // Allow the panel's on-open clipboard check to run before the explicit paste.
        try await Task.sleep(for: .milliseconds(200))
        let bytes = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))
        model.paste([NSItemProvider(item: bytes as NSData, typeIdentifier: UTType.png.identifier)])
        try await waitUntil("fixture recognition") { model.result?.fragmentMap != nil && model.canCopyAll }
        guard let result = model.result, let map = result.fragmentMap else { throw CheckFailure("No geometry.") }
        try check(clipboard.string(forType: .string) == "existing clipboard", "Opening and recognizing preserve clipboard contents")
        fitPanel()
        func imageView() -> NSImageView? { descendant(of: host) { $0.image === result.image } }
        try await waitUntil("panel image") { imageView() != nil }
        guard let surface = imageView() else { throw CheckFailure("No image.") }

        // Coordinates come from the fixture, independently of Vision's character boxes.
        try await drag(in: surface, image: result.image, from: CGPoint(x: 181, y: 269), to: CGPoint(x: 319, y: 269))
        try await waitUntil("ordinary drag of WAY") { model.selectionText == "WAY" }
        model.copy(all: false)
        try check(clipboard.string(forType: .string) == "WAY", "Ordinary selection copies one partial word")
        fitPanel()
        try await drag(in: surface, image: result.image, from: CGPoint(x: 197, y: 69), to: CGPoint(x: 82, y: 69),
                 modifiers: .command)
        try await waitUntil("Command-drag of KEY") { model.fragments.count == 2 }
        try check(model.fragments.map(\.span.text) == ["WAY", "KEY"], "Command-drag appends in gesture order")
        try copyShortcut(in: panel, clipboard: clipboard, expected: "WAYKEY", label: "Compact view")

        let second = model.fragments[1]
        fitPanel()
        func secondField() -> NSTextField? { descendant(of: host) { $0.isEditable && $0.stringValue == "KEY" } }
        try await waitUntil("editable KEY field") { secondField() != nil }
        guard let field = secondField(), panel.makeFirstResponder(field), let editor = panel.firstResponder as? NSTextView else {
            throw CheckFailure("Fragment field could not take focus.")
        }
        editor.insertText("Key", replacementRange: NSRange(location: 0, length: (editor.string as NSString).length))
        try await waitUntil("edited preview") { model.selectionText == "WAYKey" }
        try check(model.fragments[1].crop === second.crop && model.fragments[1].span == second.span,
                  "Editing a fragment keeps its original source crop and range")
        model.copy(all: false)
        try check(clipboard.string(forType: .string) == "WAYKey", "Edited text is copied in selection order")
        model.copy(all: true)
        try check(clipboard.string(forType: .string) == result.analysis.transcript,
                  "Copy All keeps the complete original transcript")
        try await FullViewChecks.run(model: model, clipboard: clipboard, result: result, compactHost: host)
        let editedKeyID = model.fragments[1].id
        model.dismissed()
        model.opened()
        try check(model.selectionText == "WAYKey", "Reopening keeps edits for the displayed screenshot")
        model.paste([NSItemProvider(item: Data([0, 1, 2]) as NSData, typeIdentifier: UTType.png.identifier)])
        try await waitUntil("failed paste") { model.canCopySelection && model.notice != nil }
        try check(model.selectionText == "WAYKey", "An invalid paste preserves edited fragments")
        fitPanel()
        try await waitUntil("restored image") { imageView() != nil }
        guard let restoredSurface = imageView() else { throw CheckFailure("No restored image.") }
        try await drag(in: restoredSurface, image: result.image, from: CGPoint(x: 610, y: 70),
                       to: CGPoint(x: 700, y: 70), modifiers: .command)
        try check(model.selectionText == "WAYKey" && model.notice?.contains("locate letters") == true,
                  "Command-drag outside recognized text preserves earlier edits")

        guard let keypad = map.word(at: CGPoint(x: 110, y: 69)) else { throw CheckFailure("No KEYPAD word.") }
        model.commitFragment(keypad, additive: true)
        try check(model.selectionText == "WAYKeyPAD", "An overlapping drag keeps edits and adds only new characters")
        model.removeFragment(editedKeyID)
        try check(model.selectionText == "WAYPAD", "Removing a fragment preserves the remaining order")
        for fragment in model.fragments { model.editFragment(fragment.id, text: "") }
        let clipboardVersion = clipboard.changeCount
        model.copy(all: false)
        try check(model.hasSelection && !model.canCopySelection && clipboard.changeCount == clipboardVersion,
                  "Empty fragment edits remain clearable and leave the clipboard untouched")
        model.copy(all: true)
        try check(clipboard.string(forType: .string) == result.analysis.transcript,
                  "Copy All preserves the original transcript when every edited fragment is empty")
        fitPanel()
        try await drag(in: restoredSurface, image: result.image, from: CGPoint(x: 197, y: 69), to: CGPoint(x: 82, y: 69))
        try await waitUntil("replacement drag") { model.fragments.map(\.text) == ["KEY"] }
        model.clearAllFragments()
        try check(!model.canCopySelection && model.canCopyAll, "Clearing selection still allows Copy All")
        model.commitFragment(keypad, additive: false)
        model.undoClearFragments()
        try check(!model.canUndoClearFragments && model.selectionText == "KEYPAD",
                  "A new selection supersedes Undo for the previous Clear All")
        try await FullViewChecks.transcript(model: model, clipboard: clipboard, panel: panel, host: host)
    }
}
