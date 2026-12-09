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
