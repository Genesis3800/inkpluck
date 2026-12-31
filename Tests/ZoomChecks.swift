import AppKit
import SwiftUI

/// The zoom's 100%: the size a picture had on screen. A Retina screenshot (144 DPI) has two pixels per point.
@MainActor
enum ZoomChecks {
    static func run(directory: URL) async throws {
        try await checkResolutions()
        try await checkLimits()
        try await checkManyPixelsPerPoint()
        try checkActivationRules(directory.appending(path: "window"))
        try await checkPanel(directory)
    }

    /// Fit leaves room around the picture. It is the smallest zoom and CanvasZoom.maxZoomPercent the largest, for pinches, the
    /// buttons and 100% alike.
    /// A pinch zooms only after a click on the screenshot gives it keyboard focus.
    private static func checkLimits() async throws {
        let panel = GestureTestPanel(contentRect: CGRect(x: -16000, y: -16000, width: 400, height: 250),
                                     styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        let canvas = SelectionScrollView(frame: CGRect(x: 0, y: 0, width: 400, height: 250))
        canvas.autoresizingMask = [.width, .height]
        panel.contentView = canvas
        panel.orderBack(nil)
        defer { panel.orderOut(nil) }
        let zoom = CanvasZoom()
        // Half size fits it, with 24 points left on either side and more above and below.
        let image = NSImage(size: CGSize(width: 704, height: 352))
        canvas.display(SelectionCanvas(image: image, zoom: zoom))
        canvas.layoutSubtreeIfNeeded()
        func isScale(_ scale: CGFloat) -> Bool { abs(canvas.magnification - scale) < 0.001 }
        func settle() async throws {
            canvas.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(50))
        }
        let cap = CanvasZoom.maxZoomPercent / 100
        try check(isScale(0.5) && abs(canvas.minMagnification - 0.5) < 0.0001 && abs(canvas.maxMagnification - cap) < 0.0001,
                  "A screenshot opens at Fit, the smallest zoom, and can zoom to \(Int(CanvasZoom.maxZoomPercent))%")
        let center = canvas.convert(CGPoint(x: 200, y: 125), to: nil)
        // A window holding only the canvas gives it keyboard focus when it appears. The panel's window doesn't.
        panel.makeFirstResponder(nil)
        try await PanelZoomChecks.pinch(Array(repeating: 0.1, count: 5), in: panel, at: center)
        try check(isScale(0.5) && !canvas.allowsMagnification, "A pinch does nothing before the screenshot has keyboard focus")
        try PanelZoomChecks.click(in: panel, at: try PanelZoomChecks.margin(of: canvas))
        try check(panel.firstResponder === canvas.fragments && canvas.allowsMagnification && isScale(0.5),
                  "A click in the margin gives the screenshot keyboard focus without zooming")
        try await settle()
        try check(zoom.percent == 50 && !zoom.canZoomOut && zoom.canZoomIn, "At Fit only Zoom in is available")
        zoom.zoomOut()
        try await PanelZoomChecks.pinch(Array(repeating: -0.1, count: 8), in: panel, at: center)
        try check(isScale(0.5) && !canvas.hasHorizontalScroller, "Neither Zoom out nor a pinch out goes below Fit")
        try await PanelZoomChecks.pinch(Array(repeating: 0.1, count: 40), in: panel, at: center)
        try await settle()
        try check(isScale(cap) && zoom.percent == Int(CanvasZoom.maxZoomPercent) && !zoom.canZoomIn && zoom.canZoomOut,
                  "A pinch in stops at \(Int(CanvasZoom.maxZoomPercent))%")
        zoom.zoomIn()
        try check(isScale(cap), "Zoom in doesn't go past \(Int(CanvasZoom.maxZoomPercent))%")
        // AppKit slows a pinch down near a limit, so a pinch can end just short of it.
        try await PanelZoomChecks.pinch([1 / 1.015 - 1], in: panel, at: center)
        try check(isScale(cap), "A pinch that ends within 2% of the largest zoom ends at it")
        zoom.actualSize()
        try check(isScale(1), "100% shows the real size when it is larger than Fit")
        try await PanelZoomChecks.pinch(Array(repeating: -0.1, count: 30), in: panel, at: center)
        try await settle()
        try check(isScale(0.5) && !canvas.hasHorizontalScroller && !zoom.canZoomOut, "A pinch out stops at Fit and goes back to fitting")
        try await PanelZoomChecks.pinch([0.015], in: panel, at: center)
        try check(isScale(0.5) && !canvas.hasHorizontalScroller, "A pinch that ends within 2% of Fit ends at Fit")
        panel.setContentSize(CGSize(width: 576, height: 312))
        canvas.layoutSubtreeIfNeeded()
        try check(isScale(0.75), "After a pinch back to Fit, the screenshot keeps fitting as the panel grows")
        zoom.zoomIn()
        panel.setContentSize(CGSize(width: 1000, height: 600))
        canvas.layoutSubtreeIfNeeded()
        try check(isScale(1) && !canvas.hasHorizontalScroller, "A zoom that the grown panel's Fit passes goes back to Fit, which is never larger than 100%")

        // A Retina screenshot's 100% is half its pixels, so its largest zoom is too.
        canvas.display(SelectionCanvas(image: image, pixelsPerPoint: 2, zoom: zoom))
        panel.setContentSize(CGSize(width: 400, height: 250))
        try await settle()
        try check(abs(canvas.maxMagnification - cap / 2) < 0.0001, "The largest zoom counts in the size a Retina screenshot had on screen")
        zoom.zoomIn()
        zoom.zoomIn()
        zoom.zoomIn()
        zoom.zoomIn()
        try await settle()
        try check(isScale(cap / 2) && zoom.percent == Int(CanvasZoom.maxZoomPercent), "Zoom in stops at \(Int(CanvasZoom.maxZoomPercent))% of a Retina screenshot")

        // A tiny picture isn't blown up to fill the pane.
        canvas.display(SelectionCanvas(image: NSImage(size: CGSize(width: 40, height: 20)), zoom: zoom))
        try await settle()
        try check(isScale(1) && canvas.minMagnification == 1 && canvas.maxMagnification == cap && zoom.percent == 100 && !zoom.canZoomOut,
                  "A tiny picture opens at its real size, which is its smallest zoom")
        zoom.actualSize()
        try await settle()
        try check(isScale(1) && !canvas.hasHorizontalScroller && zoom.isFitted, "100% is Fit for a tiny picture")
        try await PanelZoomChecks.pinch(Array(repeating: 0.1, count: 30), in: panel, at: center)
        try await settle()
        try check(isScale(cap) && !zoom.canZoomIn, "A pinch takes it as far as \(Int(CanvasZoom.maxZoomPercent))%")
        try await PanelZoomChecks.pinch(Array(repeating: -0.1, count: 30), in: panel, at: center)
        try await settle()
        try check(isScale(1) && !canvas.hasHorizontalScroller && zoom.canZoomIn && !zoom.canZoomOut, "A pinch out takes it back")

        // A pinch whose end never arrives, as when the panel closes during it, doesn't let the next pinch through.
        canvas.display(SelectionCanvas(image: image, zoom: zoom))
        try await settle()
        panel.makeFirstResponder(canvas.fragments)
        panel.sendEvent(PinchEvent(.began, in: panel, at: center, amount: 0))
        panel.sendEvent(PinchEvent(.changed, in: panel, at: center, amount: 0.2))
        try await waitUntil("a pinch step") { isScale(0.6) }
        try check(isScale(0.6), "A pinch zooms the focused screenshot as it goes")
        // AppKit posts this as the panel closes or Inkpluck stops being active.
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: panel)
        panel.makeFirstResponder(nil)
        try check(!canvas.allowsMagnification, "The interrupted pinch ends when the panel stops being the key window")
        try await PanelZoomChecks.pinch(Array(repeating: 0.1, count: 3), in: panel, at: center)
        try check(isScale(0.6), "A pinch after an interrupted one does nothing once the screenshot has lost focus")
    }

    /// AppKit holds no zoom below 0.0001. A picture with more pixels per point than that zoom can show at 200%, as a picture
    /// saved with a resolution of millions of DPI would have, stays at it instead of stopping the app.
    private static func checkManyPixelsPerPoint() async throws {
        let panel = GestureTestPanel(contentRect: CGRect(x: -16000, y: -16000, width: 400, height: 250),
                                     styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        let canvas = SelectionScrollView(frame: CGRect(x: 0, y: 0, width: 400, height: 250))
        canvas.autoresizingMask = [.width, .height]
        panel.contentView = canvas
        panel.orderBack(nil)
        defer { panel.orderOut(nil) }
        let zoom = CanvasZoom()
        func isScale(_ scale: CGFloat) -> Bool { abs(canvas.magnification - scale) < 1e-9 }
        func settle() async throws {
            canvas.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(50))
        }
        canvas.display(SelectionCanvas(image: NSImage(size: CGSize(width: 2400, height: 2400)), pixelsPerPoint: 24_000, zoom: zoom))
        try await settle()
        try check(isScale(0.0001) && abs(canvas.maxMagnification - 0.0001) < 1e-9 && zoom.percent == 240 && !zoom.canZoomIn,
                  "A picture with 24,000 pixels per point opens at the smallest zoom there is, and can't zoom in")
        canvas.display(SelectionCanvas(image: NSImage(size: CGSize(width: 2400, height: 2400)), pixelsPerPoint: 1e300, zoom: zoom))
        try await settle()
        zoom.zoomIn()
        try await settle()
        try check(isScale(0.0001) && !zoom.canZoomIn && !zoom.canZoomOut,
                  "A number of pixels per point too large to count doesn't stop the app either")
    }

    /// The clipboard window makes Inkpluck active and gives the focus back when it closes. The checks can't make their own
    /// process active, so they check the rules, and that only the window has an activator.
    private static func checkActivationRules(_ directory: URL) throws {
        let statusItem = (isVisible: true, isTitled: false)
        let closedWindow = (isVisible: false, isTitled: true)
        let settings = (isVisible: true, isTitled: true)
        try check(PanelActivation.givesFocusBack(isActive: true, previousQuit: false, windows: [statusItem, closedWindow]),
                  "Closing the panel gives the focus back to the app that had it")
        try check(!PanelActivation.givesFocusBack(isActive: false, previousQuit: false, windows: [statusItem]),
                  "Not after a click on another app, which has the focus already")
        try check(!PanelActivation.givesFocusBack(isActive: true, previousQuit: false, windows: [statusItem, settings]),
                  "Not while another Inkpluck window, such as Settings, shows")
        try check(!PanelActivation.givesFocusBack(isActive: true, previousQuit: true, windows: [statusItem]),
                  "Not to an app that has quit")
        try check(PanelActivation.remembers(frontmost: 12, own: 34) && !PanelActivation.remembers(frontmost: 34, own: 34)
                  && !PanelActivation.remembers(frontmost: nil, own: 34),
                  "The panel remembers the app in front when it opens, unless that is Inkpluck, as when it opens again quickly")
        try check(PanelActivation.waitBeforeFocusGoesBack(closedByKey: false) == .milliseconds(150)
                      && PanelActivation.waitBeforeFocusGoesBack(closedByKey: true) == .zero,
                  "The focus goes back a moment after the panel closes, and at once after Return or ⌘1 to ⌘9")
        let board = NSPasteboard.forChecks()
        defer { board.releaseGlobally() }
        let reader = PanelModel(pasteboard: board)
        let clips = ClipHistory(store: ClipStore(directory: directory))
        let model = ClipboardModel(reader: reader, clips: clips, preferences: Preferences(defaults: MemoryDefaults()), pasteboard: board)
        let layout = PanelLayout(icon: nil, visible: CGRect(x: -16000, y: -16000, width: 1352, height: 849))
        let window = NSHostingView(rootView: ClipboardView(model: model, layout: layout)), alone = NSHostingView(rootView: readerAlone(reader))
        for host in [window, alone] as [NSView] { host.layoutSubtreeIfNeeded() }
        func activator(in host: NSView) -> PanelActivator.Activator? { descendant(of: host) { _ in true } }
        try check(activator(in: window) != nil && activator(in: alone) == nil && !NSApp.isActive,
                  "Only the clipboard window activates the app")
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
        let board = NSPasteboard.forChecks()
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
        let host = NSHostingView(rootView: readerAlone(model))
        let panel = NSPanel(contentRect: CGRect(origin: CGPoint(x: -16000, y: -16000), size: host.fittingSize),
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
            try check(abs(fit - PanelZoomChecks.openingScale(of: NSImage(size: CGSize(width: 1600, height: 1000)), perPoint: perPoint, in: scroll)) < 0.0001,
                      "It opens whole, with room around it")
            try await waitUntil("Fit's number") { percent(in: host) == Int((fit * perPoint * 100).rounded()) }
            try await PanelZoomChecks.pressZoomNumber("Actual size", in: host)
            try await waitUntil("real size") { abs(scroll.magnification - 1 / perPoint) < 0.001 && percent(in: host) == 100 }
            try check(true, perPoint == 2 ? "Clicking the number shows a Retina screenshot at the size it had on screen, as 100%"
                                          : "An ordinary picture keeps today's 100%: one pixel per point")
        }
        try check(fits.count == 3 && fits.allSatisfy { abs($0 - fits[0]) < 0.0001 },
                  "Large pictures of the same size open in Fit alike, whatever their resolution")

        // A picture copied from history and back into it keeps its value.
        guard let retina = model.historyEntries.last?.id else { throw CheckFailure("No Retina image.") }
        guard await model.copyPicture(retina), let png = board.data(forType: .png) else { throw CheckFailure("No copy.") }
        let copied = try await ImageImport.decodeKeepingSize(.bytes(png))
        try check(abs(copied.pixelsPerPoint - 2) < 0.0001, "Copy Image keeps the original's on-screen size")

        // Pictures saved by earlier builds have no resolution and count as Retina screenshots.
        let old = directory.appending(path: "entry-\(retina.uuidString)/image.png")
        guard let pixels = NSBitmapImageRep(data: try Data(contentsOf: old))?.cgImage,
              let destination = CGImageDestinationCreateWithURL(old as CFURL, "public.png" as CFString, 1, nil) else {
            throw CheckFailure("Could not rewrite the picture.")
        }
        CGImageDestinationAddImage(destination, pixels, nil)
        guard CGImageDestinationFinalize(destination) else { throw CheckFailure("Could not save the picture.") }
        let unmarked = await store.pixelsPerPoint(for: retina)
        try check(abs(unmarked - 2) < 0.0001, "An image saved without a resolution counts as a Retina screenshot")

        try await collectAndOpen(try picture(width: 100, height: 50, dpi: 72, shade: 0.4), in: model, on: board)
        let tiny = try await canvas(in: host, showing: model)
        try await waitUntil("only Zoom out greyed out") {
            PanelZoomChecks.isEnabled("zoomIn", in: host) == true && PanelZoomChecks.isEnabled("zoomOut", in: host) == false
        }
        try check(tiny.magnification == 1 && percent(in: host) == 100, "A tiny picture opens at its real size, with Zoom out greyed out")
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
        let value: String? = accessibilityButton("actualSize", in: host)?.accessibilityValue?()
        return value.flatMap { Int($0.dropLast()) }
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
