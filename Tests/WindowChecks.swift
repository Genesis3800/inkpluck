import AppKit
import Carbon.HIToolbox
import SwiftUI

/// Where the clipboard window sits, and how it opens, makes room for the side pane and closes. Its icon in the menu bar isn't
/// part of this, as it would show up in the user's menu bar.
@MainActor
enum WindowChecks {
    static func run(directory: URL) async throws {
        try checkPlaces()
        try checkScreens()
        try checkSmallScreens()
        try checkEveryIconPlace()
        try checkShortcut()
        try await checkPanel(directory)
    }

    // MARK: Where it sits

    /// A 14-inch MacBook's screen below its menu bar. The notch is between 584 and 768.
    private static let macBook = CGRect(x: 0, y: 0, width: 1352, height: 849)

    /// The icon around a point of the menu bar at the top of a screen.
    private static func icon(at x: CGFloat, over visible: CGRect) -> CGRect {
        CGRect(x: x - 21, y: visible.maxY, width: 42, height: 29)
    }

    /// The window's place far off the screen, with the pane on one side or the other.
    static func layout(_ side: PanelLayout.Side) -> PanelLayout {
        let visible = macBook.offsetBy(dx: -16000, dy: -16000)
        return PanelLayout(icon: icon(at: visible.minX + (side == .left ? 1167 : 200), over: visible), visible: visible)
    }

    private static func checkPlaces() throws {
        func layout(_ x: CGFloat) -> PanelLayout { PanelLayout(icon: icon(at: x, over: macBook), visible: macBook) }
        let usual = layout(1167)
        try check(usual.list == CGRect(x: 997, y: 181, width: 340, height: 660),
                  "The list hangs 8 points below the menu bar, centred under its icon")
        try check(usual.side == .left && usual.readerWidth == 831
                  && usual.window == CGRect(x: 165, y: 181, width: 1172, height: 660),
                  "With the icon right of the notch, the pane is on the left, as wide as the reader should be")
        try check(layout(1340).list.maxX == 1344 && layout(1340).side == .left,
                  "An icon at the right end leaves the list 8 points from the edge")
        try check(layout(12).list.minX == 8 && layout(12).side == .right && layout(12).window.maxX == 1180,
                  "An icon at the left end does too, with the pane on the right")
        try check(layout(342).side == .right && layout(342).readerWidth == 831 && layout(342).window.maxX == 1344,
                  "The pane is on the right as long as the whole reader fits there")
        try check(layout(540).side == .right && layout(540).readerWidth == 633,
                  "Left of the notch neither side fits it, so it takes the wider side and narrows")
        try check(layout(800).side == .left && layout(800).readerWidth == 621,
                  "So it does just right of the notch, on the other side")

        let left = CGRect(x: -1920, y: -231, width: 1920, height: 1055)
        let second = PanelLayout(icon: icon(at: -400, over: left), visible: left)
        try check(second.list == CGRect(x: -570, y: 156, width: 340, height: 660) && second.side == .left
                  && second.window.minX == -1402,
                  "On a second screen left of and below the first, it sits under that screen's icon")
        try check(PanelLayout(icon: nil, visible: macBook).list.maxX == 1344,
                  "Without an icon on any screen, it hangs from the right end of the menu bar")
        let hiding = CGRect(x: 0, y: 0, width: 1352, height: 878)
        try check(PanelLayout(icon: CGRect(x: 1146, y: 849, width: 42, height: 29), visible: hiding) == usual,
                  "It hangs below the icon also when the menu bar hides itself")

        try check(usual.paneWidth(.closed, keepsReaderWidth: false) == 0
                  && usual.paneWidth(.text, keepsReaderWidth: false) == 400
                  && usual.paneWidth(.reader, keepsReaderWidth: true) == 831, "A text gets 400 points and a picture 831")
        try check(usual.paneWidth(.text, keepsReaderWidth: true) == 831, "A text after a picture keeps the picture's width")
    }

    /// Which screen gets the list, with the icon where macOS puts it.
    private static func checkScreens() throws {
        typealias Screen = (frame: CGRect, visible: CGRect)
        let laptop: Screen = (CGRect(x: 0, y: 0, width: 1352, height: 882), macBook)
        let end = PanelLayout(icon: nil, visible: macBook)
        func place(_ icon: CGRect?, _ screens: [Screen]) -> PanelLayout? {
            ClipboardPanel.layout(below: icon, screens: screens, main: macBook)
        }
        let shown = icon(at: 1167, over: macBook)
        let monitor: Screen = (CGRect(x: -284, y: 882, width: 1920, height: 1080), CGRect(x: -284, y: 882, width: 1920, height: 1047))
        try check(place(shown, [laptop]) == PanelLayout(icon: shown, visible: macBook) && place(shown, [monitor, laptop]) == place(shown, [laptop]),
                  "The list hangs below the icon, also with a monitor above the laptop")

        // A menu bar that hides itself, as it does beside an app in full screen, puts the icon just above its own screen.
        let hiding: Screen = (laptop.frame, laptop.frame)
        let hidden = CGRect(x: 1146, y: 882, width: 42, height: 33)
        let below = PanelLayout(icon: hidden, visible: hiding.visible)
        try check(below.list.height == 660 && place(hidden, [hiding, monitor]) == below && place(hidden, [monitor, hiding]) == below,
                  "With the menu bar hidden, the list hangs below the icon on the laptop, not in the monitor above it")
        let lower: Screen = (CGRect(x: 0, y: -1080, width: 1920, height: 1080), CGRect(x: 0, y: -1080, width: 1920, height: 1080))
        let onLower = CGRect(x: 1500, y: 0, width: 42, height: 33)
        try check(place(onLower, [laptop, lower]) == PanelLayout(icon: onLower, visible: lower.visible),
                  "So it does on a monitor below the laptop, whose icon is then inside the laptop's screen")

        // Where public reports from macOS 26 and 27 saw icons that the user had switched off or macOS hadn't placed yet.
        for parked in [CGRect(x: 0, y: 0, width: 24, height: 22), CGRect(x: 0, y: 16, width: 42, height: 29),
                       CGRect(x: -1, y: -18, width: 37, height: 24)] {
            try check(place(parked, [laptop]) == end,
                      "An icon without a place in the menu bar, at \(parked.origin), leaves the list at the right end of the menu bar")
        }
        try check(place(nil, [laptop]) == end && ClipboardPanel.layout(below: nil, screens: [], main: nil) == nil,
                  "So does no icon at all, and without any screen there is no window")
    }

    private static func checkSmallScreens() throws {
        let small = CGRect(x: 0, y: 0, width: 1024, height: 616)
        func layout(_ x: CGFloat) -> PanelLayout { PanelLayout(icon: icon(at: x, over: small), visible: small) }
        try check(layout(900).list == CGRect(x: 676, y: 8, width: 340, height: 600),
                  "On a 1024 x 640 screen the list is as high as fits")
        try check(layout(900).side == .left && layout(900).readerWidth == 667 && layout(900).window.minX == 8,
                  "The reader takes all the room beside it")
        try check(layout(512).list.minX == 255 && layout(512).side == .right && layout(512).readerWidth == 420,
                  "An icon in the middle moves the list aside until the reader has 420 points")
        let tiny = CGRect(x: 0, y: 0, width: 700, height: 460)
        let forced = PanelLayout(icon: icon(at: 350, over: tiny), visible: tiny)
        try check(forced.window == CGRect(x: 8, y: 8, width: 684, height: 444) && forced.readerWidth == 343
                  && forced.paneWidth(.text, keepsReaderWidth: false) == 343,
                  "Only a screen too small for that makes it narrower")
    }

    /// What has to hold wherever the icon is, on screens of many sizes.
    private static func checkEveryIconPlace() throws {
        let screens = [macBook, CGRect(x: 0, y: 70, width: 1352, height: 779), CGRect(x: 64, y: 0, width: 1216, height: 776),
                       CGRect(x: 0, y: 0, width: 1024, height: 616), CGRect(x: -2560, y: 300, width: 2560, height: 1415),
                       CGRect(x: 1352, y: -1080, width: 1920, height: 1055)]
        for visible in screens {
            let area = visible.insetBy(dx: 8, dy: 8)
            for x in stride(from: visible.minX - 30, through: visible.maxX + 30, by: 0.5) {
                let layout = PanelLayout(icon: icon(at: x, over: visible), visible: visible)
                let roomRight = area.maxX - layout.list.maxX - 1, roomLeft = layout.list.minX - area.minX - 1
                let fits = area.contains(layout.window) && layout.window.contains(layout.list) && layout.readerWidth >= 420
                    && layout.list.minX == layout.list.minX.rounded()
                let goesRight = roomRight >= 831 || (roomLeft < 831 && roomRight >= roomLeft)
                let isUnder = abs(layout.list.midX - x) <= 0.5 || layout.list.minX == area.minX || layout.list.maxX == area.maxX
                    || layout.readerWidth == 420
                guard fits, layout.side == (goesRight ? .right : .left), isUnder else {
                    throw CheckFailure("An icon at \(x) on \(visible) gives \(layout)")
                }
            }
        }
        print("PASS Wherever the icon is, the window is on the screen and under it, with the pane on the better side")
    }

    // MARK: The shortcut

    private static func checkShortcut() throws {
        try check(Shortcut.standard.carbonModifiers == UInt32(cmdKey | shiftKey), "⇧⌘C registers with Shift and Command")
        // Nobody uses this one. Registering it for a moment doesn't get in anybody's way.
        let all = NSEvent.ModifierFlags([.command, .option, .control, .shift])
        let shortcut = Shortcut(keyCode: UInt16(kVK_F20), modifiers: all.rawValue)
        try check(shortcut.carbonModifiers == UInt32(cmdKey | optionKey | controlKey | shiftKey), "Every modifier counts")
        let first = HotKey {}, second = HotKey {}
        try check(first.register(shortcut) && !second.register(shortcut), "A shortcut that is taken is reported")
        try check(first.register(nil) && second.register(shortcut), "Removing a shortcut frees it at once")
        try check(second.register(Shortcut(keyCode: UInt16(kVK_F19), modifiers: all.rawValue)) && first.register(shortcut),
                  "So does changing it")
        first.register(nil)
        second.register(nil)
    }

    // MARK: The window

    private static func checkPanel(_ directory: URL) async throws {
        let board = NSPasteboard.forChecks()
        defer { board.releaseGlobally() }
        let defaults = MemoryDefaults()
        let preparation = PreparationStandIn(remembered: ReadingStage.build)
        defer { preparation.releaseAll() }
        let readers = TextReaders(document: { pixels in
            TextReading(size: CGSize(width: pixels.width, height: pixels.height), text: "", lines: [], tables: [], links: [])
        }, liveText: nil, clock: SystemReadingClock())
        let reader = PanelModel(pasteboard: board, historyStore: HistoryStore(directory: directory), readers: readers,
                                preparation: preparation.steps)
        let preferences = Preferences(defaults: defaults)
        let clips = ClipHistory(store: ClipStore(directory: directory.appending(path: "Clips")))
        let model = ClipboardModel(reader: reader, clips: clips, preferences: preferences, pasteboard: board)
        let panel = ClipboardPanel(model: model)
        defer { panel.close() }
        model.closeWindow = { [weak panel] in panel?.close() }
        try check(panel.styleMask.contains(.nonactivatingPanel) && KeyboardGuard.takesKeyboard(panel) && !panel.isOpaque
                  && panel.collectionBehavior.isSuperset(of: [.canJoinAllSpaces, .fullScreenAuxiliary]),
                  "The window takes the keyboard without activating Inkpluck, on every space and over full-screen apps")

        let layouts = [layout(.left), layout(.right)]
        panel.open(layouts[0])
        try check(model.isOpen && panel.isVisible && panel.frame == layouts[0].window,
                  "Opening tells the model and gives the window its place")
        panel.close()
        try check(!model.isOpen && !panel.isVisible, "So does closing")

        board.clearContents()
        board.setData(try picture(), forType: .png)
        reader.opened()
        reader.dismissed()
        try await waitUntil("a picture in history") { reader.historyEntries.first?.thumbnail != nil }
        guard let picture = reader.historyEntries.first?.id else { throw CheckFailure("No picture") }

        for layout in layouts {
            let side = layout.side == .left ? "left" : "right"
            preferences.startsWithNewestPicture = false
            // Checks that run at the same time take the keyboard now and then, which closes the window, as it should.
            func keepOpen() { if !panel.isVisible { panel.open(layout) } }
            func isPlaced(_ shown: CGRect, width: CGFloat) -> Bool {
                let expected = CGRect(x: layout.side == .left ? layout.list.maxX - width : layout.list.minX, y: layout.list.minY,
                                      width: width, height: layout.list.height)
                return expected.insetBy(dx: -2, dy: -2).contains(shown) && shown.insetBy(dx: -2, dy: -2).contains(expected)
            }
            keepOpen()
            try await waitUntil("the list on its own") { isPlaced(glass(of: panel), width: 340) }
            keepOpen()
            model.show(picture, hold: true)
            var shown = CGRect.null, widths: [CGFloat] = []
            try await waitUntil("the whole pane") {
                if !panel.isVisible { keepOpen(); model.show(picture, hold: true) }
                shown = glass(of: panel)
                widths.append(shown.width)
                return !shown.isNull && (shown.width > 1170 || !isPlaced(shown, width: shown.width))
            }
            try check(isPlaced(shown, width: 1172) && panel.frame == layout.window,
                      "The pane opens on the \(side) without moving the list or the window")
            if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                try check(widths.contains { $0 > 344 && $0 < 1168 }, "It grows out of the list there")
            }

            // A pane that closes while it still grows takes the rest of that movement with it.
            for delay in [20, 60, 120] {
                keepOpen()
                model.closePane()
                model.show(picture, hold: true)
                try await Task.sleep(for: .milliseconds(delay))
                keepOpen()
                model.closePane()
                try await waitUntil("the pane gone") { glass(of: panel).width < 345 }
                for _ in 0..<12 where panel.isVisible {
                    let shown = glass(of: panel)
                    guard isPlaced(shown, width: 340) else {
                        throw CheckFailure("The list changed to \(shown) when the pane closed after \(delay) ms")
                    }
                    try await Task.sleep(for: .milliseconds(15))
                }
            }
            print("PASS Closing the pane on the \(side) while it still grows leaves the list as it was")
            panel.close()

            preferences.startsWithNewestPicture = true
            panel.open(layout)
            try await waitUntil("the window") { glass(of: panel).width > 0 }
            let first = glass(of: panel)
            try check(isPlaced(first, width: 1172), "It opens with the newest picture already in the pane on the \(side)")
            panel.close()
        }

        let layout = layouts[0]
        panel.open(layout)
        model.show(picture, hold: true)
        panel.cancelOperation(nil)
        try check(model.pane == .closed && panel.isVisible, "Esc that nothing else uses closes the pane first")
        panel.cancelOperation(nil)
        try check(!panel.isVisible, "and then the window")

        panel.open(layout)
        model.dragStarted()
        try await waitUntil("the window out of the way") { panel.frame == layout.list && abs(panel.alphaValue - 0.34) < 0.01 }
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: panel)
        try await Task.sleep(for: .milliseconds(100))
        try check(panel.isVisible,
                  "While an item is dragged out, the window is only its list, faded, and stays open without the keyboard")
        model.dragEnded(dropped: false)
        try await waitUntil("the window back") { panel.frame == layout.window && panel.alphaValue == 1 || !panel.isVisible }
        if !panel.isVisible { panel.open(layout) }
        model.dragStarted()
        model.dragEnded(dropped: true)
        try check(!panel.isVisible, "A drop that was taken closes it")

        panel.open(layout)
        try check(panel.alphaValue == 1 && panel.frame == layout.window, "It opens again as before the drag")
        let sheet = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 200, height: 80), styleMask: .titled, backing: .buffered,
                             defer: false)
        sheet.isReleasedWhenClosed = false
        panel.beginSheet(sheet) { _ in }
        try await Task.sleep(for: .milliseconds(200))
        try check(panel.isVisible && panel.attachedSheet === sheet, "The window stays open under its own sheet")
        panel.toggle(below: nil)
        try check(panel.isVisible, "and the shortcut doesn't close it then")
        panel.endSheet(sheet)

        let other = GestureTestPanel(contentRect: CGRect(x: -16000, y: -17000, width: 100, height: 100),
                                     styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        defer { other.orderOut(nil) }
        if !panel.isVisible { panel.open(layout) }
        other.makeKeyAndOrderFront(nil)
        try await waitUntil("the window closed") {
            // Among several running checks the window may not have had the keyboard to begin with, and then macOS says nothing.
            NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: panel)
            return !panel.isVisible
        }
        try check(!model.isOpen, "The window closes once the keyboard is elsewhere")
        await reader.finishHistory()
    }

    private static func picture() throws -> Data {
        let context = CGContext(data: nil, width: 400, height: 260, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        context?.setFillColor(gray: 0.8, alpha: 1)
        context?.fill(CGRect(x: 0, y: 0, width: 400, height: 260))
        guard let image = context?.makeImage(),
              let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
        else { throw CheckFailure("No picture") }
        return png
    }

    /// The part of the window that shows, without its shadow, as the window server draws it.
    private static func glass(of panel: NSPanel) -> CGRect {
        typealias Capture = @convention(c) (CGRect, CFArray, UInt32) -> Unmanaged<CGImage>?
        var windows: [UnsafeRawPointer?] = [UnsafeRawPointer(bitPattern: panel.windowNumber)]
        guard panel.isVisible, let function = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImageFromArray"),
              let list = CFArrayCreate(nil, &windows, 1, nil),
              let image = unsafeBitCast(function, to: Capture.self)(
                  .null, list, CGWindowImageOption.boundsIgnoreFraming.rawValue)?.takeRetainedValue()
        else { return .null }
        let width = image.width, height = image.height, scale = CGFloat(width) / panel.frame.width
        var alpha = [UInt8](repeating: 0, count: width * height)
        alpha.withUnsafeMutableBytes { bytes in
            CGContext(data: bytes.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue)?
                .draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        // The middle row and the middle column are enough, as the glass is a rectangle with round corners.
        let row = height / 2 * width
        let columns = (0..<width).filter { alpha[row + $0] > 100 }
        guard let left = columns.first, let right = columns.last else { return .null }
        let column = (left + right) / 2
        let rows = (0..<height).filter { alpha[$0 * width + column] > 100 }
        guard let top = rows.first, let bottom = rows.last else { return .null }
        return CGRect(x: panel.frame.minX + CGFloat(left) / scale, y: panel.frame.maxY - CGFloat(bottom + 1) / scale,
                      width: CGFloat(right + 1 - left) / scale, height: CGFloat(bottom + 1 - top) / scale)
    }
}
