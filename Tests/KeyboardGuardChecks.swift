import AppKit

/// Keeps the windows of the checks from taking the keyboard from whoever uses the Mac. Without this, a click that a check sends to
/// the clipboard window would take it, and the window would close as soon as that person goes on working.
@MainActor
enum KeyboardGuard {
    private typealias Answer = @convention(c) (AnyObject, Selector) -> Bool
    private static let question = #selector(getter: NSWindow.canBecomeKey)
    private static var panelAnswer: Answer?
    /// How often AppKit has asked a window whether it can take the keyboard, as it does before giving it.
    private(set) static var questions = 0

    static func start() {
        panelAnswer = class_getMethodImplementation(ClipboardPanel.self, question).map { unsafeBitCast($0, to: Answer.self) }
        let never: @convention(block) (AnyObject) -> Bool = { _ in
            MainActor.assumeIsolated { questions += 1 }
            return false
        }
        let refusal = imp_implementationWithBlock(never)
        for type in [NSWindow.self, NSPanel.self, ClipboardPanel.self] {
            if let method = class_getInstanceMethod(type, question) { method_setImplementation(method, refusal) }
        }
        // For any other kind of window that answers for itself.
        NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: nil) { _ in
            print("FAIL A window of the checks took the keyboard.")
            exit(1)
        }
    }

    /// What the app itself answers.
    static func takesKeyboard(_ panel: ClipboardPanel) -> Bool { panelAnswer?(panel, question) == true }
}
