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
        known[id] = app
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

    /// The icon as the list shows it, on a Retina screen. The whole one has more than a thousand pixels a side.
    private static func drawn(_ icon: NSImage) -> Image {
        var frame = CGRect(x: 0, y: 0, width: 2 * iconSize, height: 2 * iconSize)
        guard let small = icon.cgImage(forProposedRect: &frame, context: nil, hints: nil) else { return Image(nsImage: icon) }
        return Image(decorative: small, scale: 2)
    }
}

extension CopySource {
    /// As the side pane and VoiceOver say it: "from Safari".
    @MainActor var phrase: String { self == .otherDevice ? "from another device" : "from \(AppIdentity.of(rawValue).name)" }
}
