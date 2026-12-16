import AppKit
import SwiftUI

@MainActor
enum AppearanceChecks {
    static func run(directory: URL) async throws {
        // A picture with its words, beside the list.
        let stage = try await ReadingStage(directory, images: 1)
        _ = try stage.store.saveReading(stage.reading(0), for: stage.ids[0])
        let reader = stage.model!
        let model = ClipboardModel(reader: reader, clips: ClipHistory(store: ClipStore(directory: directory.appending(path: "clips"))),
                                   preferences: Preferences(defaults: MemoryDefaults()), pasteboard: stage.board)
        try await waitUntil("history") { reader.historySettingsReady }
        model.opened()
        model.click(stage.ids[0])
        try await waitUntil("the picture and its words") { reader.canCopyAll && reader.loadProgress == nil }
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            let green = try await snapshot(model, appearance: appearance, backdrop: .green)
            let pink = try await snapshot(model, appearance: appearance, backdrop: .magenta)
            func pixel(_ bitmap: NSBitmapImageRep, x: CGFloat, y: CGFloat) throws -> NSColor {
                guard let color = bitmap.colorAt(x: Int(x * CGFloat(bitmap.pixelsWide)),
                                                 y: Int(y * CGFloat(bitmap.pixelsHigh)))?.usingColorSpace(.sRGB)
                else { throw CheckFailure("Could not sample the window's background") }
                return color
            }
            // The test's outer margin must expose the backing. An opaque test host
            // would otherwise let a completely transparent window pass.
            let edgeA = try pixel(green, x: 0.002, y: 0.5)
            let edgeB = try pixel(pink, x: 0.002, y: 0.5)
            try check(abs(edgeA.greenComponent - edgeB.greenComponent) > 0.5,
                      "The two backdrop colors are visible outside the window")
            let samples = [("the reader's header", 0.35, 0.045), ("canvas", 0.10, 0.35), ("text box", 0.45, 0.90), ("footer", 0.35, 0.987),
                           ("list", 0.85, 0.55), ("search bar", 0.85, 0.045), ("bottom bar", 0.85, 0.965)]
            for (surface, x, y) in samples {
                let a = try pixel(green, x: x, y: y)
                let b = try pixel(pink, x: x, y: y)
                try check(a.isEqual(b) && (appearance == .aqua ? a.greenComponent > 0.75 : a.greenComponent < 0.35),
                          "With Reduce Transparency, \(surface) follows \(appearance.rawValue) and hides both backdrops")
            }
        }
        model.closed()
        await stage.finish()
        try await checkAbout()
    }

    private static func checkAbout() async throws {
        var opened: URL?
        let view = AboutView(version: "1.0.0")
            .environment(\.accessibilityEnabled, true)
            .environment(\.openURL, OpenURLAction { url in
                opened = url
                return .handled
            })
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
                            ("Support", "mailto:support@inkpluck.app"), ("Priyank Gupta on X", "https://x.com/PriyankGupta03")]
        let visibleBounds = panel.convertToScreen(host.convert(host.bounds, to: nil))
        for (label, destination) in destinations {
            let action = contents.first { element in
                [.link, .button].contains(element.accessibilityRole?()) && element.accessibilityLabel?() == label
            }
            opened = nil
            guard let action, let frame = action.accessibilityFrame?(), !frame.isEmpty, visibleBounds.contains(frame),
                  action.accessibilityPerformPress?() == true else { throw CheckFailure("Could not activate visible \(label) in About") }
            try await waitUntil("About \(label) link", timeout: .seconds(2)) { opened != nil }
            try check(opened?.absoluteString == destination, "About \(label) opens the expected destination")
        }
    }

    /// The clipboard window's surfaces, which are solid with Reduce Transparency.
    private static func snapshot(_ model: ClipboardModel, appearance: NSAppearance.Name,
                                 backdrop: NSColor) async throws -> NSBitmapImageRep {
        let layout = PanelLayout(icon: nil, visible: CGRect(x: -16000, y: -16000, width: 1352, height: 849))
        let window = ClipboardView(model: model, layout: layout).frame(width: layout.window.width, height: layout.window.height)
            .environment(\._accessibilityReduceTransparency, true)
        let host = NSHostingView(rootView: window.padding(4).background(Color(nsColor: backdrop)))
        let panel = NSPanel(contentRect: CGRect(origin: CGPoint(x: -16000, y: -16000), size: host.fittingSize),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.appearance = NSAppearance(named: appearance)
        panel.contentView = host
        panel.orderBack(nil)
        defer { panel.orderOut(nil) }
        try await Task.sleep(for: .milliseconds(300))
        host.layoutSubtreeIfNeeded()
        guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else {
            throw CheckFailure("Could not render the window")
        }
        host.cacheDisplay(in: host.bounds, to: bitmap)
        return bitmap
    }
}
