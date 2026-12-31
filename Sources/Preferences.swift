import AppKit
import Carbon.HIToolbox
import Observation

/// A key with its modifiers that opens and closes Inkpluck from any app.
struct Shortcut: Codable, Equatable, Sendable {
    var keyCode: UInt16
    /// NSEvent.ModifierFlags, limited to Command, Option, Control and Shift.
    var modifiers: UInt

    static let standard = Shortcut(keyCode: UInt16(kVK_ANSI_C), modifiers: NSEvent.ModifierFlags([.command, .shift]).rawValue)
}

/// What the user chose in Settings, other than the image history's own settings, which live beside the images.
@MainActor
@Observable
final class Preferences {
    /// Apps whose copies are never saved, until the user changes the list.
    static let usualExcludedApps = ["com.apple.Passwords", "com.apple.keychainaccess", "com.1password.1password"]
    static let textLimits = 1...1000
    static let usualTextLimit = 200

    @ObservationIgnored private let defaults: UserDefaults

    /// Nil when the user removed the shortcut.
    var shortcut: Shortcut? { didSet { defaults.set(shortcut.flatMap { try? JSONEncoder().encode($0) } ?? Data(), forKey: "shortcut") } }
    /// A new shortcut is being typed, so the current one must not open Inkpluck. Not saved.
    var isTypingShortcut = false
    /// Resting the pointer on a row opens the side pane.
    var opensPaneOnHover: Bool { didSet { defaults.set(opensPaneOnHover, forKey: "opensPaneOnHover") } }
    /// The window opens with the newest copy in the side pane when that copy is a picture. Off at first, so that the window
    /// opens the same way whatever was copied last.
    var startsWithNewestPicture: Bool { didSet { defaults.set(startsWithNewestPicture, forKey: "startsWithNewestPicture") } }
    /// How many texts, links, colours and files to keep. Pinned ones are kept on top of these. Read at each use, so that every
    /// running copy of Inkpluck goes by the last choice.
    var textLimit: Int {
        get {
            access(keyPath: \.textLimit)
            let limit = defaults.object(forKey: "textLimit") as? Int ?? Self.usualTextLimit
            return min(max(limit, Self.textLimits.lowerBound), Self.textLimits.upperBound)
        }
        set { withMutation(keyPath: \.textLimit) { defaults.set(newValue, forKey: "textLimit") } }
    }
    /// How long the user last chose to keep items, also in another running copy of Inkpluck. The choice beside the images
    /// counts. When 1.0.0 or a repair has dropped it there, Settings says so.
    var chosenKeepTime: KeepTime? {
        get { (defaults.object(forKey: "chosenKeepTime") as? String).flatMap(KeepTime.init(rawValue:)) }
        set { defaults.set(newValue?.rawValue, forKey: "chosenKeepTime") }
    }
    /// How many pictures the user last chose to keep, also in another running copy of Inkpluck. The limit beside the images
    /// counts. 2.0.0 and 1.0.0 know at most 499 and write that back over a larger one, which is then set again.
    var chosenImageLimit: Int? {
        get { defaults.object(forKey: "chosenImageLimit") as? Int }
        set { defaults.set(newValue, forKey: "chosenImageLimit") }
    }
    /// The clocks at the last look for old items, so that the next launch can tell whether the date was put ahead since.
    var clocksAtLastLook: ClockReading? {
        get { defaults.data(forKey: "clocksAtLastLook").flatMap { try? JSONDecoder().decode(ClockReading.self, from: $0) } }
        set { defaults.set(newValue.flatMap { try? JSONEncoder().encode($0) }, forKey: "clocksAtLastLook") }
    }
    /// Bundle identifiers. Read at each use, as the limit is.
    var excludedApps: [String] {
        get {
            access(keyPath: \.excludedApps)
            return defaults.stringArray(forKey: "excludedApps") ?? Self.usualExcludedApps
        }
        set { withMutation(keyPath: \.excludedApps) { defaults.set(newValue, forKey: "excludedApps") } }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let saved = defaults.data(forKey: "shortcut") {
            shortcut = try? JSONDecoder().decode(Shortcut.self, from: saved)
        } else {
            shortcut = .standard
        }
        opensPaneOnHover = defaults.object(forKey: "opensPaneOnHover") as? Bool ?? true
        startsWithNewestPicture = defaults.object(forKey: "startsWithNewestPicture") as? Bool ?? false
    }
}
