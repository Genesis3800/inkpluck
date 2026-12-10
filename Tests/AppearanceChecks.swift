import AppKit
import SwiftUI

@MainActor
enum AppearanceChecks {
    static func run(directory: URL) async throws {
        let clipboard = NSPasteboard.withUniqueName()
        defer { clipboard.releaseGlobally() }
        let model = PanelModel(pasteboard: clipboard, historyStore: HistoryStore(directory: directory))
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            let green = try await snapshot(model, appearance: appearance, backdrop: .green)
            let pink = try await snapshot(model, appearance: appearance, backdrop: .magenta)
            func pixel(_ bitmap: NSBitmapImageRep, x: CGFloat, y: CGFloat) throws -> NSColor {
                guard let color = bitmap.colorAt(x: Int(x * CGFloat(bitmap.pixelsWide)),
                                                 y: Int(y * CGFloat(bitmap.pixelsHigh)))?.usingColorSpace(.sRGB)
                else { throw CheckFailure("Could not sample the popup background") }
                return color
            }
            // The test's outer margin must expose the backing. An opaque test host
            // would otherwise let a completely transparent popup pass.
            let edgeA = try pixel(green, x: 0.002, y: 0.5)
            let edgeB = try pixel(pink, x: 0.002, y: 0.5)
            try check(abs(edgeA.greenComponent - edgeB.greenComponent) > 0.5,
                      "The two backdrop colors are visible outside the popup")
            let samples = [("sidebar", 0.08, 0.55), ("toolbar", 0.48, 0.04),
                           ("canvas", 0.38, 0.35), ("preview field", 0.72, 0.88),
                           ("footer", 0.23, 0.98)]
            for (surface, x, y) in samples {
                let a = try pixel(green, x: x, y: y)
                let b = try pixel(pink, x: x, y: y)
                try check(a.isEqual(b) && (appearance == .aqua ? a.greenComponent > 0.75 : a.greenComponent < 0.35),
                          "\(surface) follows \(appearance.rawValue) and hides both backdrops")
            }
        }
        await model.finishHistory()
        try await checkAbout()
    }

    private static func checkAbout() async throws {
        var opened: URL?
        let view = AboutView(version: "1.0.0")
            .environment(\.accessibilityEnabled, true)
            .environment(\.openURL, OpenURLAction { url in opened = url; return .handled })
        let host = NSHostingView(rootView: view)
        let panel = NSPanel(contentRect: CGRect(origin: CGPoint(x: -16000, y: -16000), size: host.fittingSize),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.contentView = host
        panel.orderBack(nil)
        defer { panel.orderOut(nil) }
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            panel.appearance = NSAppearance(named: appearance)
            try await Task.sleep(for: .milliseconds(150))
            host.layoutSubtreeIfNeeded()
            guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { throw CheckFailure("About did not render") }
            host.cacheDisplay(in: host.bounds, to: bitmap)
            guard let background = bitmap.colorAt(x: bitmap.pixelsWide / 2, y: 4)?.usingColorSpace(.sRGB) else {
                throw CheckFailure("Could not sample the About window")
            }
            try check(background.alphaComponent > 0.99 && (appearance == .aqua ? background.greenComponent > 0.75 : background.greenComponent < 0.35),
                      "The same About box follows \(appearance.rawValue) with an opaque background")
        }

        func elements(in parent: AnyObject) -> [AnyObject] {
            [parent] + (parent.accessibilityChildren?() ?? []).flatMap { elements(in: $0 as AnyObject) }
        }
        let contents = elements(in: host)
        let text = contents.filter { $0.accessibilityRole?() == .staticText }.compactMap { element -> String? in
            let value: String? = element.accessibilityValue?()
            return value ?? element.accessibilityLabel?()
        }
        try check(text.filter { $0.hasPrefix("Version") } == ["Version 1.0.0"],
                  "About shows only the marketing version")
        let destinations = [("Website", "https://inkpluck.app"), ("GitHub", "https://github.com/Genesis3800/inkpluck"),
                            ("Support", "mailto:support@inkpluck.app"), ("X", "https://x.com/PriyankGupta03")]
        let visibleBounds = panel.convertToScreen(host.convert(host.bounds, to: nil))
        for (label, destination) in destinations {
            let action = contents.first { element in
                let title = element.accessibilityLabel?() ?? ""
                return [.link, .button].contains(element.accessibilityRole?()) &&
                    (label == "X" ? title.split(separator: " ").contains("X") : title == label)
            }
            opened = nil
            guard let action, let frame = action.accessibilityFrame?(), !frame.isEmpty, visibleBounds.contains(frame),
                  action.accessibilityPerformPress?() == true else { throw CheckFailure("Could not activate visible \(label) in About") }
            try await waitUntil("About \(label) link", timeout: .seconds(2)) { opened != nil }
            try check(opened?.absoluteString == destination, "About \(label) opens the expected destination")
        }
    }

    private static func snapshot(_ model: PanelModel, appearance: NSAppearance.Name,
                                 backdrop: NSColor) async throws -> NSBitmapImageRep {
        let host = NSHostingView(rootView: PanelView(model: model).padding(4).background(Color(nsColor: backdrop)))
        let panel = NSPanel(contentRect: CGRect(origin: CGPoint(x: -16000, y: -16000), size: host.fittingSize),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.appearance = NSAppearance(named: appearance)
        panel.contentView = host
        panel.orderBack(nil)
        defer { panel.orderOut(nil) }
        try await Task.sleep(for: .milliseconds(100))
        host.layoutSubtreeIfNeeded()
        guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else {
            throw CheckFailure("Could not render the popup")
        }
        host.cacheDisplay(in: host.bounds, to: bitmap)
        return bitmap
    }
}
