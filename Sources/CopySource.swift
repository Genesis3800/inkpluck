import AppKit
import SwiftUI

/// Where something was copied: in an app, by its bundle identifier, or on another device.
struct CopySource: RawRepresentable, Codable, Hashable, Sendable {
    let rawValue: String

    /// Copied in Inkpluck's own window, such as words from a picture.
    static let inkpluck = CopySource(rawValue: Bundle.main.bundleIdentifier ?? "local.inkpluck.Inkpluck")
    /// The mark macOS puts on what Universal Clipboard brings from another Mac, iPhone or iPad. It doesn't tell the app.
    static let otherDevice = CopySource(rawValue: "com.apple.is-remote-clipboard")

    /// The source of something that is copied again. Copying it from Inkpluck's list doesn't change where it came from.
    static func updated(_ known: CopySource?, by new: CopySource?) -> CopySource? { new == .inkpluck ? known : new ?? known }
}

/// An app's name and icon, as Finder shows them.
@MainActor
struct AppIdentity: Identifiable {
    /// The bundle identifier.
    let id: String
    let name: String
    let icon: Image
    let isInstalled: Bool

    /// Drawing an icon for the first time can take macOS 25 ms, and the list shows the same few apps over and over.
    private static var known: [String: AppIdentity] = [:]
    private static let iconSize = 20.0

    static func of(_ id: String) -> AppIdentity {
        if let app = known[id] { return app }
        let app = AppIdentity(id)
        // One that is missing may be installed later.
        if app.isInstalled { known[id] = app }
        return app
    }

    /// An app that isn't installed goes by the last part of its identifier.
    private init(_ id: String) {
        self.id = id
        if let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) {
            let name = FileManager.default.displayName(atPath: app.path)
            self.name = name.hasSuffix(".app") ? String(name.dropLast(4)) : name
            icon = Self.drawn(NSWorkspace.shared.icon(forFile: app.path))
            isInstalled = true
        } else {
            name = (id.split(separator: ".").last.map(String.init) ?? id).capitalized
            icon = Image(systemName: "app.dashed")
            isInstalled = false
        }
    }

    /// The icon as the list shows it, for a Retina screen. macOS's own is larger and HDR, which would turn the card under the
    /// pointer, during a drag, into an HDR picture too.
    private static func drawn(_ icon: NSImage) -> Image {
        let pixels = 2 * Int(iconSize)
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return Image(nsImage: icon) }
        context.interpolationQuality = .high
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        icon.draw(in: CGRect(x: 0, y: 0, width: pixels, height: pixels))
        NSGraphicsContext.restoreGraphicsState()
        return context.makeImage().map { Image(decorative: $0, scale: 2) } ?? Image(nsImage: icon)
    }
}

extension CopySource {
    /// As the side pane and VoiceOver say it: "from Safari". The marks around the name keep what follows a Hebrew or Arabic one
    /// in its place.
    @MainActor var phrase: String {
        self == .otherDevice ? "from another device" : "from \u{2068}\(AppIdentity.of(rawValue).name)\u{2069}"
    }
}

/// The app in front, by its bundle identifier. Asking macOS for it takes a message and an answer, and the clipboard is checked
/// five times a second. So between copies this goes by what macOS announces when an app comes to the front.
@MainActor
final class FrontApp {
    private let pasteboard: NSPasteboard
    private let ask: () -> String?
    private var current: String?
    private var seenCopy: Int?
    /// Until the first announcement, nothing shows that they arrive. So until then every check asks macOS.
    private var isInformed = false
    /// The apps announced since the last check. By the next one the user may have copied something there and left again.
    private var announced: [String] = []

    init(pasteboard: NSPasteboard = .general, announcements: NotificationCenter = NSWorkspace.shared.notificationCenter,
         ask: @escaping () -> String? = { NSWorkspace.shared.frontmostApplication?.bundleIdentifier }) {
        self.pasteboard = pasteboard
        self.ask = ask
        announcements.addObserver(self, selector: #selector(cameToFront(_:)),
                                  name: NSWorkspace.didActivateApplicationNotification, object: nil)
    }

    @objc private func cameToFront(_ note: Notification) {
        isInformed = true
        current = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier
        if let current { announced.append(current) }
    }

    /// An announcement can come a moment late, so the check that finds a new copy always asks.
    var identifier: String? {
        let copy = pasteboard.changeCount
        if copy != seenCopy || !isInformed { (seenCopy, current) = (copy, ask()) }
        return current
    }

    /// Whether one of these apps is in front, or was announced since this was last asked. Every check asks it once.
    /// An app's helpers count as the app: com.apple.Passwords.MenuBarExtra, the key in the menu bar, as com.apple.Passwords.
    func isOne(of apps: [String]) -> Bool {
        defer { announced = [] }
        func isListed(_ app: String) -> Bool { apps.contains { app == $0 || app.hasPrefix($0 + ".") } }
        return identifier.map(isListed) == true || announced.contains(where: isListed)
    }
}
