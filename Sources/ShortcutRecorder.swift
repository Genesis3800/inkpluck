import AppKit
import Carbon.HIToolbox
import SwiftUI

/// The setting for the shortcut that opens Inkpluck. Its button shows the shortcut and, once clicked, takes the next key.
struct ShortcutRecorder: View {
    let preferences: Preferences
    @State private var problem: String?

    var body: some View {
        HStack(spacing: 16) {
            SettingsLabel("Open Inkpluck", note: note, isProblem: problem != nil)
            Button { setRecording(!preferences.isTypingShortcut) } label: {
                Text(verbatim: preferences.isTypingShortcut ? "Type a shortcut" : preferences.shortcut?.displayName ?? "None")
            }
            .buttonStyle(PanelButtonStyle(small: true))
            .accessibilityLabel("Shortcut that opens Inkpluck")
            .accessibilityValue(preferences.isTypingShortcut ? "Type a shortcut" : preferences.shortcut?.spokenName ?? "None")
            .accessibilityIdentifier("recordShortcut")
            .background { if preferences.isTypingShortcut { KeyCatcher(pressed: pressed).accessibilityHidden(true) } }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in setRecording(false) }
        .onDisappear { setRecording(false) }
    }

    private var note: Text? {
        if let problem { Text(verbatim: problem) }
        else if preferences.isTypingShortcut { Text("Press Delete for no shortcut.") }
        else { nil }
    }

    private func setRecording(_ starts: Bool) {
        // Every window that loses the keyboard gets here, also long after a reason was shown.
        guard starts != preferences.isTypingShortcut else { return }
        preferences.isTypingShortcut = starts
        problem = nil
    }

    private func pressed(_ key: Shortcut) {
        switch key.entry {
        case .accepted: preferences.shortcut = key
        case .removal: preferences.shortcut = nil
        case .cancellation: break
        case .refused(let reason):
            problem = reason
            AccessibilityNotification.Announcement(reason).post()
            return
        }
        setRecording(false)
    }
}

/// Takes the keyboard while a shortcut is typed. Keys with Command arrive as key equivalents, the others as ordinary keys.
private struct KeyCatcher: NSViewRepresentable {
    let pressed: (Shortcut) -> Void

    final class Catcher: NSView {
        var pressed: ((Shortcut) -> Void)?
        override var acceptsFirstResponder: Bool { true }
        override func viewDidMoveToWindow() { window?.makeFirstResponder(self) }
        override func keyDown(with event: NSEvent) {
            let modifiers = event.modifierFlags.intersection([.control, .option, .shift, .command])
            pressed?(Shortcut(keyCode: event.keyCode, modifiers: modifiers.rawValue))
        }
        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            guard event.type == .keyDown else { return false }
            keyDown(with: event)
            return true
        }
    }

    func makeNSView(context: Context) -> Catcher { Catcher() }
    func updateNSView(_ view: Catcher, context: Context) { view.pressed = pressed }
}

@MainActor
extension Shortcut {
    /// What typing this shortcut into Settings does.
    enum Entry: Equatable { case accepted, removal, cancellation, refused(String) }

    /// In the order menus show them.
    private static let modifierNames: [(flag: NSEvent.ModifierFlags, symbol: String, name: String)] =
        [(.control, "⌃", "Control"), (.option, "⌥", "Option"), (.shift, "⇧", "Shift"), (.command, "⌘", "Command")]
    private static let functionKeys = [
        kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4", kVK_F5: "F5", kVK_F6: "F6", kVK_F7: "F7", kVK_F8: "F8",
        kVK_F9: "F9", kVK_F10: "F10", kVK_F11: "F11", kVK_F12: "F12", kVK_F13: "F13", kVK_F14: "F14", kVK_F15: "F15",
        kVK_F16: "F16", kVK_F17: "F17", kVK_F18: "F18", kVK_F19: "F19", kVK_F20: "F20"
    ]
    /// Keys that move through text or change it, with the symbols menus use.
    private static let textKeys = [
        kVK_LeftArrow: "←", kVK_RightArrow: "→", kVK_UpArrow: "↑", kVK_DownArrow: "↓", kVK_Home: "↖", kVK_End: "↘",
        kVK_PageUp: "⇞", kVK_PageDown: "⇟", kVK_Return: "↩", kVK_ANSI_KeypadEnter: "⌤", kVK_Tab: "⇥",
        kVK_Delete: "⌫", kVK_ForwardDelete: "⌦"
    ]
    /// With only Command, these are copy, paste, undo, save, quit and the like in every app.
    private static let commandKeys = Set("ABCFHIMNOPQSTVWXZ,".map(String.init))

    /// Such as ⇧⌘C.
    var displayName: String { heldModifiers.map(\.symbol).joined() + keyName }
    /// The same in words, for VoiceOver.
    var spokenName: String { (heldModifiers.map(\.name) + [keyName]).joined(separator: " ") }

    var entry: Entry {
        let held = NSEvent.ModifierFlags(rawValue: modifiers)
        let key = Int(keyCode)
        if held.isEmpty, key == kVK_Escape { return .cancellation }
        if held.isEmpty, key == kVK_Delete || key == kVK_ForwardDelete { return .removal }
        if Self.functionKeys[key] != nil { return .accepted }
        let strong = held.subtracting(.shift)
        guard !strong.isEmpty else { return .refused("Hold ⌘, ⌥ or ⌃ as well.") }
        let editsText = Self.textKeys[key] != nil && [.command, .option, .control].contains(strong)
        let isCommand = (held == .command && Self.commandKeys.contains(keyName)) || (held == [.shift, .command] && keyName == "Z")
        return editsText || isCommand ? .refused("Other apps need \(displayName). Try another one.") : .accepted
    }

    private var heldModifiers: [(flag: NSEvent.ModifierFlags, symbol: String, name: String)] {
        Self.modifierNames.filter { NSEvent.ModifierFlags(rawValue: modifiers).contains($0.flag) }
    }

    /// The key as the current keyboard layout names it. A layout without Latin letters uses those of the last one that had
    /// them, as menus do.
    private var keyName: String {
        let key = Int(keyCode)
        if let name = Self.functionKeys[key] ?? Self.textKeys[key] { return name }
        if key == kVK_Space { return "Space" }
        if key == kVK_Escape { return "⎋" }
        return Self.keyName(keyCode, in: TISCopyCurrentASCIICapableKeyboardLayoutInputSource().takeRetainedValue())
    }

    static func keyName(_ keyCode: UInt16, in layout: TISInputSource) -> String {
        guard let property = TISGetInputSourceProperty(layout, kTISPropertyUnicodeKeyLayoutData) else { return "?" }
        let data = Unmanaged<CFData>.fromOpaque(property).takeUnretainedValue() as Data
        var characters = [UniChar](repeating: 0, count: 4)
        var length = 0
        var deadKeys: UInt32 = 0
        _ = data.withUnsafeBytes {
            UCKeyTranslate($0.bindMemory(to: UCKeyboardLayout.self).baseAddress, keyCode, UInt16(kUCKeyActionDisplay), 0,
                           UInt32(LMGetKbdType()), OptionBits(kUCKeyTranslateNoDeadKeysMask), &deadKeys, characters.count,
                           &length, &characters)
        }
        return String(utf16CodeUnits: characters, count: length).uppercased()
    }
}
