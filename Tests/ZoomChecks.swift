import AppKit
import SwiftUI

/// The zoom's 100%: the size a picture had on screen. A Retina screenshot (144 DPI) has two pixels per point.
@MainActor
enum ZoomChecks {
    static func run(directory: URL) async throws {
        try await checkResolutions()
        try await checkPanel(directory)
    }

    /// Only 144 DPI counts as a Retina screenshot. A picture shrunk on import keeps its on-screen size.
    private static func checkResolutions() async throws {
        for (dpi, expected) in [(144.0, 2.0), (72, 1), (nil, 1), (96, 1), (300, 1)] as [(Double?, Double)] {
            let decoded = try await ImageImport.decodeKeepingSize(.bytes(try picture(width: 400, height: 200, dpi: dpi, shade: 0)))
            try check(abs(decoded.pixelsPerPoint - expected) < 0.0001,
                      "A picture at \(dpi.map { "\(Int($0)) DPI" } ?? "no stored resolution") has \(Int(expected)) pixels per point")
        }
        let large = try await ImageImport.decodeKeepingSize(.bytes(try picture(width: 6016, height: 3384, dpi: 144, shade: 0)))
        try check(large.image.width == 5120 && abs(large.pixelsPerPoint - 2 * 5120 / 6016) < 0.001,
                  "A large Retina screenshot shrunk on import keeps the size it had on screen")
    }

    private static func checkPanel(_ directory: URL) async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let store = HistoryStore(directory: directory)
        // Fit and 100% depend only on a picture's size and resolution, so a stand-in reader gives each picture one line at once.
        // The default mode checks Fit after a real reading.
        // The reader's preparation steps refer to this stand-in weakly, so it is kept until the end.
        let preparation = PreparationStandIn(remembered: ReadingStage.build)
        defer { preparation.releaseAll() }
        let readers = TextReaders(document: { pixels in
            let text = "Invoice 4821 for the March order"
            let width = CGFloat(pixels.width) / 2 / CGFloat(text.count)
            let boxes = text.enumerated().map { letter in
                letter.element == " " ? CGRect.null : CGRect(x: 40 + CGFloat(letter.offset) * width, y: CGFloat(pixels.height) / 2 - 48,
                                                             width: width, height: 48)
            }
            let line = TextReading.Line(text: text, boxes: boxes,
                                        bounds: CGRect(x: 40, y: CGFloat(pixels.height) / 2 - 48, width: CGFloat(text.count) * width, height: 48),
                                        direction: CGVector(dx: 1, dy: 0), wraps: false, paragraph: 0, selectable: true, start: 0)
            return TextReading(size: CGSize(width: pixels.width, height: pixels.height), text: text, lines: [line], tables: [], links: [])
        }, liveText: nil, clock: SystemReadingClock())
        let model = PanelModel(pasteboard: board, historyStore: store, readers: readers, preparation: preparation.steps)
        let host = NSHostingView(rootView: PanelView(model: model).environment(\.accessibilityEnabled, true))
        let panel = NSPanel(contentRect: CGRect(x: -16000, y: -16000, width: 998, height: 660),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.contentView = host
        panel.orderBack(nil)
        defer { panel.orderOut(nil) }
        model.opened()
        try await waitUntil("history") { model.historySettingsReady }

        var fits: [CGFloat] = []
        for (dpi, shade, perPoint) in [(144.0, 0.1, 2.0), (72, 0.2, 1), (nil, 0.3, 1)] as [(Double?, CGFloat, CGFloat)] {
            try await collectAndOpen(try picture(width: 1600, height: 1000, dpi: dpi, shade: shade), in: model, on: board)
            guard let id = model.activeHistoryID else { throw CheckFailure("No image.") }
            let stored = await store.pixelsPerPoint(for: id)
            try check(abs(stored - perPoint) < 0.0001 && model.result?.pixelsPerPoint == perPoint,
                      "History saves the on-screen size with each new picture (\(dpi.map { "\(Int($0)) DPI" } ?? "none"))")
            let scroll = try await canvas(in: host, showing: model)
            let fit = scroll.magnification
            fits.append(fit)
            try await waitUntil("Fit's number") { percent(in: host) == Int((fit * perPoint * 100).rounded()) }
            try await PanelZoomChecks.pressZoomSegment("actualSize", in: host)
            try await waitUntil("real size") { abs(scroll.magnification - 1 / perPoint) < 0.001 && percent(in: host) == 100 }
            try check(true, perPoint == 2 ? "Clicking the number shows a Retina screenshot at the size it had on screen, as 100%"
                                          : "An ordinary picture keeps today's 100%: one pixel per point")
            try await pressButton("fitImage", in: host)
        }
        try check(fits.count == 3 && fits.allSatisfy { abs($0 - fits[0]) < 0.0001 },
                  "Pictures of the same size open in Fit exactly as before, whatever their resolution")

        // A copy within history keeps the original's value.
        guard let retina = model.historyEntries.last?.id else { throw CheckFailure("No Retina image.") }
        _ = await model.copyImage(retina)
        guard let copy = model.historyEntries.first?.id, copy != retina else { throw CheckFailure("No copy.") }
        let copied = await store.pixelsPerPoint(for: copy)
        try check(abs(copied - 2) < 0.0001, "Copy Image keeps the original's on-screen size")

        // Pictures saved by earlier builds have no resolution and count as Retina screenshots.
        let old = directory.appending(path: "entry-\(copy.uuidString)/image.png")
        guard let pixels = NSBitmapImageRep(data: try Data(contentsOf: old))?.cgImage,
              let destination = CGImageDestinationCreateWithURL(old as CFURL, "public.png" as CFString, 1, nil) else {
            throw CheckFailure("Could not rewrite the picture.")
        }
        CGImageDestinationAddImage(destination, pixels, nil)
        guard CGImageDestinationFinalize(destination) else { throw CheckFailure("Could not save the picture.") }
        let unmarked = await store.pixelsPerPoint(for: copy)
        try check(abs(unmarked - 2) < 0.0001, "An image saved without a resolution counts as a Retina screenshot")
        await model.finishHistory()
    }

    private static func canvas(in host: NSView, showing model: PanelModel) async throws -> NSScrollView {
        var scroll: NSScrollView?
        try await waitUntil("canvas") {
            host.layoutSubtreeIfNeeded()
            guard let image = model.result?.image, let view: NSImageView = descendant(of: host, matching: { $0.image === image }) else { return false }
            scroll = view.enclosingScrollView
            return scroll != nil && model.canCopyAll
        }
        guard let scroll else { throw CheckFailure("No canvas.") }
        try await Task.sleep(for: .milliseconds(150))
        return scroll
    }

    private static func percent(in host: NSView) -> Int? {
        host.layoutSubtreeIfNeeded()
        guard let label = accessibilityButton("actualSize", in: host)?.accessibilityLabel?(),
              let number = label.split(separator: " ").compactMap({ Int($0) }).first else { return nil }
        return number
    }

    /// A picture with some text and, if given, a stored resolution.
    static func picture(width: Int, height: Int, dpi: Double?, shade: CGFloat) throws -> Data {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { throw CheckFailure("No context.") }
        context.setFillColor(CGColor(gray: 1 - shade * 0.2, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        ("Invoice 4821 for the March order" as NSString).draw(at: NSPoint(x: 40, y: height / 2),
                                                               withAttributes: [.font: NSFont.systemFont(ofSize: 48), .foregroundColor: NSColor.black])
        NSGraphicsContext.restoreGraphicsState()
        guard let image = context.makeImage() else { throw CheckFailure("No picture.") }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil) else { throw CheckFailure("No PNG.") }
        let properties = dpi.map { [kCGImagePropertyDPIWidth: $0, kCGImagePropertyDPIHeight: $0] as CFDictionary }
        CGImageDestinationAddImage(destination, image, properties)
        guard CGImageDestinationFinalize(destination) else { throw CheckFailure("No PNG.") }
        return data as Data
    }
}
