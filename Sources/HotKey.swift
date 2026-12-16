import AppKit
import Carbon.HIToolbox
import OSLog

/// The shortcut that opens and closes Inkpluck from any app. macOS passes it on without asking for a permission, also to an
/// app in the sandbox. It lives as long as the app.
@MainActor
final class HotKey {
    private let pressed: () -> Void
    private var registration: EventHotKeyRef?

    init(pressed: @escaping () -> Void) {
        self.pressed = pressed
        var event = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, context in
            MainActor.assumeIsolated { Unmanaged<HotKey>.fromOpaque(context!).takeUnretainedValue().pressed() }
            return noErr
        }, 1, &event, Unmanaged.passRetained(self).toOpaque(), nil)
    }

    /// Replaces the shortcut, or removes it. Returns false if macOS refuses the new one.
    @discardableResult
    func register(_ shortcut: Shortcut?) -> Bool {
        if let registration { UnregisterEventHotKey(registration) }
        registration = nil
        guard let shortcut else { return true }
        let status = RegisterEventHotKey(UInt32(shortcut.keyCode), shortcut.carbonModifiers,
                                         EventHotKeyID(signature: OSType(0x494E_4B50), id: 1), // INKP
                                         GetApplicationEventTarget(), 0, &registration)
        if status != noErr {
            Logger(subsystem: "local.inkpluck.Inkpluck", category: "shortcut").error("macOS refused the shortcut: \(status)")
        }
        return status == noErr
    }
}

extension Shortcut {
    var carbonModifiers: UInt32 {
        let flags = NSEvent.ModifierFlags(rawValue: modifiers)
        let keys: [(flag: NSEvent.ModifierFlags, carbon: Int)] = [(.command, cmdKey), (.shift, shiftKey),
                                                                  (.option, optionKey), (.control, controlKey)]
        return keys.filter { flags.contains($0.flag) }.reduce(0) { $0 | UInt32($1.carbon) }
    }
}
