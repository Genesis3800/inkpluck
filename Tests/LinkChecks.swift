import AppKit
import CoreImage.CIFilterBuiltins
import SwiftUI
import Synchronization

/// Link buttons: which addresses get one, where it goes, and what a click does. No check opens a browser.
@MainActor
enum LinkChecks {
    static func run(directory: URL) async throws {
        try await checkAddresses()
        try await checkReaderLinks()
        try await checkCrowdsAndTinyText()
        try await checkClicks()
        try await checkCodeMenu()
        try await checkUnreadLink()
        try await checkPanel(directory: directory.appending(path: "panel"))
        try await checkTable(directory: directory.appending(path: "table"))
    }

    // MARK: Addresses

    private static func checkAddresses() async throws {
        func addresses(_ text: String) async -> [String] { await ImageLinks.webAddresses(in: text).map(\.url.absoluteString) }
        try check(await addresses("our page is https://www.example.com/abcd or example.com/abcd")
                    == ["https://www.example.com/abcd", "https://example.com/abcd"], "An address without https gets it")
        try check(await addresses("http://example.com/a") == ["http://example.com/a"], "An http address keeps its own scheme")
        try check(await addresses("call log.info from example.com") == ["https://log.info", "https://example.com"],
                  "Apple alone decides which plain names are links")
        try check(await addresses("https://example.com/very/long-\npath/here") == ["https://example.com/very/long-"],
                  "A wrapped address stays as Apple reports it")
        try check(await addresses("https://user:secret@example.com/x and https://user@example.com").isEmpty,
                  "An address with a user name or password is ignored")
        try check(await addresses("sam@example.com mailto:sam@example.com ftp://example.com/file tel:+15550100").isEmpty,
                  "Addresses that are not web pages are ignored")
        func code(_ payload: String) async -> String? { await ImageLinks.webAddress(inCode: payload)?.absoluteString }
        try check(await code("https://example.com/menu?table=12\n") == "https://example.com/menu?table=12", "A QR code can hold a web address")
        try check(await code("HTTPS://EXAMPLE.COM/MENU")?.lowercased() == "https://example.com/menu", "So can one in capitals, which make a smaller code")
        for payload in ["WIFI:S:Cafe;T:WPA;P:secret;;", "Visit https://example.com", "https://user:secret@example.com", "tel:+15550100", ""] {
            try check(await code(payload) == nil, "A QR code with \(payload.debugDescription) gets no button")
        }

        // Every reading makes its links as ImageLinks, so a damaged saved reading can't bring back another kind of address.
        let letters = [CGRect(x: 0, y: 0, width: 10, height: 20)]
        func link(_ address: String) -> ImageLink? { URL(string: address).flatMap { ImageLink(url: $0, letters: letters) } }
        let others = ["file:///Applications", "smb://host/share", "x-apple.systempreferences:com.apple.Settings", "myapp://open",
                      "https://user:secret@example.com", "https://user@example.com", "https:///no-host"]
        try check(others.allSatisfy { link($0) == nil } && link("https://example.com") != nil && link("HTTP://EXAMPLE.COM/A") != nil,
                  "Only a web address without a name or password can become a link button")
        var saved = SavedReading(TextReading(size: CGSize(width: 100, height: 40), text: "", lines: [], tables: [],
                                             links: [try unwrap(link("https://example.com/a"))]))
        for address in ["smb://host/share", "file:///Applications", "https://user:secret@example.com"] {
            saved.links.append(SavedReading.Link(url: address, letters: saved.links[0].letters))
        }
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let file = try (encoder.encode(saved) as NSData).compressed(using: .lzfse) as Data
        guard case .reading(let restored) = SavedReading.decode(file) else { throw CheckFailure("A saved reading with other addresses was unusable.") }
        try check(restored.links.map(\.url.absoluteString) == ["https://example.com/a"], "A saved reading brings back only its web address links")
    }

    // MARK: Links read from the picture

    /// The document reader's own lines supply each address and its letters.
    private static func checkReaderLinks() async throws {
        // Expected positions come from the fixture's font, independently of Vision.
        let sentence = "the link to our page is https://example.com/abcd"
        let read = try await DocumentReader.read(ImageImport.decode(.bytes(page([sentence]))))
        let bounds = read.links.first?.bounds ?? .null
        try check(read.links.map(\.url.absoluteString) == ["https://example.com/abcd"]
                    && abs(bounds.minX - point(after: "the link to our page is ", row: 0).x) < 6 && abs(bounds.maxX - point(after: sentence, row: 0).x) < 6
                    && bounds.contains(CGPoint(x: bounds.midX, y: point(after: "", row: 0).y)), "A real link is placed on its letters")
        let repeated = try await DocumentReader.read(ImageImport.decode(.bytes(page(["1 example.com/a", "2 example.com/a"]))))
        try check(repeated.links.map(\.url.absoluteString) == ["https://example.com/a", "https://example.com/a"]
                    && repeated.links[0].bounds.maxY < repeated.links[1].bounds.minY, "A repeated address gets a button each time")
        // Copy All may join a word that continues on the next line and drop its hyphen. The button keeps the printed address.
        let wrapped = try await DocumentReader.read(ImageImport.decode(.bytes(page(["Read https://example.com/release-", "notes before you install."]))))
        try check(wrapped.links.map(\.url.absoluteString) == ["https://example.com/release-"] && (wrapped.links.first?.bounds.maxY ?? 99) < 70,
                  "An address that wraps after a hyphen keeps the hyphen as printed, on its own line")
        let caption = "Scan this code."
        let qrOnly = try await DocumentReader.read(ImageImport.decode(.bytes(page([caption], code: "https://example.com/map"))))
        try check(qrOnly.links.map(\.url.absoluteString) == ["https://example.com/map"], "A QR code gets a button when the text has no links")
        // It gives one box for a whole run of letters, except in Chinese and Japanese.
        for (text, address, limit) in [("fetch('https://example.net/news').then(read)", "https://example.net/news", 30.0),
                                       ("会議の議事録（status.example.org/pricing）を確認してください。", "status.example.org/pricing", 12.0)] {
            let reading = try await DocumentReader.read(ImageImport.decode(.bytes(page([text]))))
            let before = text.prefix(upTo: try unwrap(text.range(of: address)).lowerBound)
            let (start, end) = (point(after: String(before), row: 0).x, point(after: before + address, row: 0).x)
            let bounds = reading.links.first?.bounds ?? .null
            try check(abs(bounds.minX - start) < limit && abs(bounds.maxX - end) < limit, "It locates \(address) inside a longer run of text")
        }
        // Sixteen letters of 10 by 20 pixels, from the left edge.
        let fall = try unwrap(URL(string: "https://example.com/fall").flatMap {
            ImageLink(url: $0, letters: (0..<16).map { CGRect(x: $0 * 10, y: 0, width: 10, height: 20) })
        })
        try check(!fall.isTouched(by: CGRect(x: -50, y: 0, width: 52, height: 20)) && fall.isTouched(by: CGRect(x: -50, y: 0, width: 58, height: 20))
                    && fall.isTouched(by: CGRect(x: 152, y: 0, width: 60, height: 20)) && !fall.isTouched(by: CGRect(x: 0, y: 40, width: 160, height: 20)),
                  "Selecting either end of an address touches it, and selecting beside it does not")
        try check(fall.isTouched(by: CGRect(x: 61, y: 2, width: 3, height: 16)), "So does selecting a letter narrower than its box")
    }

    /// Removes the letter positions of `word` from a reading, as on a line whose letters the reader couldn't place.
    nonisolated private static func unlocate(_ word: String, onLineContaining marker: String? = nil, in reading: inout TextReading) {
        for index in reading.lines.indices {
            let text = reading.lines[index].text
            if let marker, !text.contains(marker) { continue }
            guard let range = text.range(of: word, options: .backwards) else { continue }
            let lower = text.distance(from: text.startIndex, to: range.lowerBound), upper = text.distance(from: text.startIndex, to: range.upperBound)
            for offset in lower..<upper where offset < reading.lines[index].boxes.count { reading.lines[index].boxes[offset] = .null }
        }
    }

    // MARK: Buttons

    /// Addresses of 16 letters, one below the other.
    private static func links(_ count: Int, letter: CGFloat, pitch: CGFloat, top: CGFloat = 60) throws -> [ImageLink] {
        try (0..<count).map { row in
            let letters = (0..<16).map { CGRect(x: 100 + CGFloat($0) * letter / 2, y: top + CGFloat(row) * pitch, width: letter / 2, height: letter) }
            return try unwrap(URL(string: "https://example.com/\(row)").flatMap { ImageLink(url: $0, letters: letters) })
        }
    }

    private static func stage(_ size: CGSize, _ links: [ImageLink], zoom: CanvasZoom = CanvasZoom(), copy: @escaping (ImageLink) -> Bool = { _ in false }) async throws -> Stage {
        let image = NSImage(size: size, flipped: false) { NSColor.white.setFill(); $0.fill(); return true }
        // With the room that Fit leaves around a picture, one of 600 by 400 points has its real size.
        let stage = Stage(SelectionCanvas(image: image, links: links, copyLink: copy, zoom: zoom), size: CGSize(width: 648, height: 448))
        try await waitUntil("canvas") { stage.hasCanvas }
        return stage
    }

    private static func checkCrowdsAndTinyText() async throws {
        let eight = try await stage(CGSize(width: 600, height: 400), links(8, letter: 14, pitch: 30))
        defer { eight.close() }
        try check(eight.buttons.visibleButtons.count == 8, "Eight links keep their buttons on screen")
        // SwiftUI may give the same view another screenshot.
        func actions() -> Int { (descendant(of: eight.host) { (_: NSImageView) in true }?.accessibilityCustomActions() ?? []).count }
        let offered = actions()
        (eight.host as? NSHostingView<SelectionCanvas>)?.rootView = SelectionCanvas(image: NSImage(size: CGSize(width: 300, height: 200)), zoom: CanvasZoom())
        try await waitUntil("another screenshot") { eight.hasCanvas && eight.canvas.sourceSize.width == 300 }
        try check(offered == 16 && actions() == 0 && eight.buttons.visibleButtons.isEmpty, "Another screenshot in the same view starts without buttons or link actions")

        let corners = try [CGPoint(x: 0, y: 0), CGPoint(x: 488, y: 0), CGPoint(x: 488, y: 386), CGPoint(x: 0, y: 386)].map { corner in
            try unwrap(URL(string: "https://example.com/corner").flatMap { ImageLink(url: $0, letters: (0..<16).map {
                CGRect(x: corner.x + CGFloat($0) * 7, y: corner.y, width: 7, height: 14)
            }) })
        }
        let edges = try await stage(CGSize(width: 600, height: 400), corners)
        defer { edges.close() }
        try check(edges.buttons.visibleButtons.count == 4 && edges.buttons.visibleButtons.allSatisfy { edges.canvas.imageRect.contains($0.frame) },
                  "Buttons at the edges stay inside the image")

        let nine = try await stage(CGSize(width: 600, height: 400), links(9, letter: 14, pitch: 30))
        defer { nine.close() }
        try check(nine.buttons.visibleButtons.isEmpty, "With more than eight links, no button shows until the pointer is over an address")
        nine.move(to: CGPoint(x: 120, y: 127))
        try check(nine.buttons.visibleButtons.map(\.link.url.lastPathComponent) == ["2"], "The pointer brings up only the button of the address under it")
        nine.move(to: CGPoint(x: 500, y: 390))
        try check(nine.buttons.visibleButtons.isEmpty, "The button goes away with the pointer")

        // A full-screen Retina capture shows 13-point text about 5 points tall in the panel.
        let zoom = CanvasZoom()
        let tinyLinks = try links(3, letter: 26, pitch: 40)
        let tiny = try await stage(CGSize(width: 3456, height: 2234), tinyLinks)
        defer { tiny.close() }
        try check(tiny.buttons.visibleButtons.isEmpty, "Tiny text shows no buttons at rest")
        tiny.move(to: CGPoint(x: 150, y: 153))
        guard let shown = tiny.buttons.visibleButtons.first, tiny.buttons.visibleButtons.count == 1 else { throw CheckFailure("No button under the pointer.") }
        try check(shown.link == tinyLinks[2], "Tiny text shows the button of the link under the pointer")
        tiny.buttons.mouseMoved(with: try tiny.event(.mouseMoved, at: CGPoint(x: shown.frame.midX, y: shown.frame.minY + 1)))
        try check(tiny.buttons.visibleButtons.map(\.link) == [tinyLinks[2]] && tiny.buttons.visibleLabel?.hasPrefix("https://example.com/2") == true,
                  "The pointer can move from tiny text onto its button")
        let lastLetter = tiny.canvas.region(for: tinyLinks[2].letters[15], image: tiny.canvas.imageRect)
        func view(at point: CGPoint) -> NSView? { tiny.buttons.hitTest(tiny.buttons.convert(point, to: tiny.buttons.superview)) }
        try check(view(at: CGPoint(x: shown.frame.midX, y: shown.frame.midY)) === tiny.buttons && view(at: CGPoint(x: lastLetter.midX, y: lastLetter.maxY - 0.5)) == nil,
                  "The end of a tiny address can still be clicked below its button")

        let full = try await stage(CGSize(width: 3456, height: 2234), tinyLinks, zoom: zoom)
        defer { full.close() }
        for (magnification, count) in [(0.25, 0), (0.5, 3), (1, 3), (CanvasZoom.maxZoomPercent / 100, 3)] {
            full.scroll.setMagnification(magnification, centeredAt: CGPoint(x: 200, y: 2100))
            let sizes = full.buttons.visibleButtons.map { full.buttons.convert($0.frame, to: nil).width }
            try check(sizes.count == count && sizes.allSatisfy { abs($0 - 15) < 0.01 },
                      "At \(Int(magnification * 100))% zoom, \(count) buttons are 15 points wide on screen")
        }
        // A button can arrive under a pointer that isn't moving.
        full.scroll.setMagnification(1, centeredAt: CGPoint(x: 200, y: 2100))
        full.scroll.contentView.scroll(to: CGPoint(x: 0, y: 2234 - full.scroll.contentView.bounds.height))
        full.scroll.reflectScrolledClipView(full.scroll.contentView)
        guard let frame = full.buttons.visibleButtons.first?.frame else { throw CheckFailure("No button in the zoomed image.") }
        let resting = full.buttons.convert(CGPoint(x: frame.midX, y: frame.midY), to: nil)
        let clip = full.scroll.contentView
        let origin = clip.bounds.origin
        func point() -> CGPoint { full.buttons.convert(resting, from: nil) }
        clip.scroll(to: CGPoint(x: origin.x + 60, y: origin.y))
        full.scroll.reflectScrolledClipView(clip)
        full.buttons.mouseMoved(with: try full.event(.mouseMoved, at: point()))
        let before = full.buttons.visibleLabel
        clip.scroll(to: origin)
        full.scroll.reflectScrolledClipView(clip)
        full.buttons.mouseMoved(with: try full.event(.mouseMoved, at: point()))
        try check(before == nil && full.buttons.visibleLabel?.hasPrefix("https://example.com/0") == true, "The label shows on a button that scrolled under the pointer")
    }

    private static func checkClicks() async throws {
        var copied: [String] = []
        let stage = try await stage(CGSize(width: 600, height: 400), links(2, letter: 14, pitch: 16)) { copied.append($0.url.lastPathComponent); return true }
        defer { stage.close() }
        func send(_ type: NSEvent.EventType, _ point: CGPoint) throws { stage.window.sendEvent(try stage.event(type, at: point)) }
        func click(_ point: CGPoint) throws { for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] { try send(type, point) } }
        let frames = stage.buttons.visibleButtons.map(\.frame)
        guard frames.count == 2 else { throw CheckFailure("No buttons on neighboring lines.") }
        try click(CGPoint(x: frames[0].midX, y: frames[0].maxY - 0.5))
        try click(CGPoint(x: frames[1].midX, y: frames[1].minY + 0.5))
        try check(copied == ["0", "1"], "Buttons on neighboring lines each take their own clicks")

        stage.window.makeFirstResponder(nil)
        try send(.leftMouseDown, CGPoint(x: frames[1].midX, y: frames[1].midY))
        try send(.leftMouseDragged, CGPoint(x: frames[1].midX + 100, y: frames[1].midY))
        try check(stage.window.firstResponder === stage.canvas && copied.count == 2, "A drag from a button gives the screenshot keyboard focus and copies nothing")
        // The panel can close under a drag, and then the mouse button's release never arrives.
        try click(CGPoint(x: frames[0].midX, y: frames[0].midY))
        try check(copied == ["0", "1", "0"], "The next click works after a drag that never ended")

        // A selection hides the lower of two buttons that overlap. Clear All brings it back under a pointer that isn't moving.
        let close = try links(2, letter: 14, pitch: 14)
        let overlapping = try await Self.stage(CGSize(width: 600, height: 400), close)
        defer { overlapping.close() }
        overlapping.canvas.highlights = [FragmentHighlight(id: UUID(), span: FragmentSpan(range: 0..<1, text: "e", boxes: [close[1].letters[0]], firstLine: 0))]
        let upper = try unwrap(overlapping.buttons.visibleButtons.first?.frame)
        overlapping.buttons.mouseMoved(with: try overlapping.event(.mouseMoved, at: CGPoint(x: upper.midX, y: upper.maxY - 0.5)))
        let label = overlapping.buttons.visibleLabel
        overlapping.canvas.highlights = []
        try check(label?.hasPrefix("https://example.com/0") == true && overlapping.buttons.visibleLabel?.hasPrefix("https://example.com/1") == true,
                  "The label belongs to the button that a click would use")

        let zoom = CanvasZoom()
        let full = try await Self.stage(CGSize(width: 3456, height: 2234), links(1, letter: 26, pitch: 40, top: 1000), zoom: zoom)
        defer { full.close() }
        zoom.actualSize()
        let clip = full.scroll.contentView
        clip.scroll(to: CGPoint(x: 0, y: 2234 - 1026 - 40))
        full.scroll.reflectScrolledClipView(clip)
        let frame = try unwrap(full.buttons.visibleButtons.first?.frame)
        full.buttons.mouseMoved(with: try full.event(.mouseMoved, at: CGPoint(x: frame.midX, y: frame.midY)))
        func isLabelInside() -> Bool {
            guard full.buttons.visibleLabel != nil, let label = full.buttons.subviews.last else { return false }
            return full.buttons.convert(clip.bounds, from: clip).contains(label.frame)
        }
        let before = isLabelInside()
        full.window.setContentSize(CGSize(width: 600, height: 110))
        full.host.layoutSubtreeIfNeeded()
        let smaller = isLabelInside()
        full.window.setContentSize(CGSize(width: 600, height: 60))
        full.host.layoutSubtreeIfNeeded()
        try check(before && smaller && full.buttons.visibleLabel == nil, "The label stays in view when the window gets smaller, and goes when the pointer is outside")
    }

    /// A QR code doesn't show its address, so right-clicking it names the address first, as the browser will open it.
    private static func checkCodeMenu() async throws {
        let address = "https://sign-in.example.net/session?next=https%3A%2F%2Fbank.example%2F"
        let host = "account-security-check.sign-in.example.net.verify-session.example.org"
        let codes = try [(address, CGFloat(60)), ("https://\(host)/login?step=2", 380)].map { link, x in
            try unwrap(URL(string: link).flatMap { ImageLink(url: $0, letters: [CGRect(x: x, y: 120, width: 160, height: 160)]) })
        }
        var opened: [URL] = []
        let image = NSImage(size: CGSize(width: 600, height: 400), flipped: false) { NSColor.white.setFill(); $0.fill(); return true }
        let stage = Stage(SelectionCanvas(image: image, links: codes, openLink: { opened.append($0.url); return true }, zoom: CanvasZoom()),
                          size: CGSize(width: 648, height: 448))
        defer { stage.close() }
        try await waitUntil("canvas") { stage.hasCanvas }
        func menu(on code: ImageLink) throws -> NSMenu {
            let middle = stage.canvas.region(for: code.bounds, image: stage.canvas.imageRect)
            guard let menu = stage.canvas.menu(for: try stage.event(.rightMouseDown, at: CGPoint(x: middle.midX, y: middle.midY))) else {
                throw CheckFailure("No menu on the QR code.")
            }
            menu.update()
            return menu
        }
        let first = try menu(on: codes[0])
        let titles = first.items.map(\.title)
        try check(titles == ["https://sign-in.example.net/s…=https%3A%2F%2Fbank.example%2F", "Copy Link", "Open Link"] && !first.items[0].isEnabled,
                  "Right-clicking a QR code first names its address, shortened in the middle with the site whole, in a line that can't be chosen" +
                    (titles.count == 3 ? "" : ", not \(titles)"))
        if let open = first.items.last, let action = open.action { NSApp.sendAction(action, to: open.target, from: open) }
        try check(opened.map(\.absoluteString) == [address], "Open Link then opens that address")
        try check(try menu(on: codes[1]).items.first?.title == "https://\(host)…", "A site too long for the menu is still shown whole")
    }

    /// A link can have a button where its letters have no position to select.
    private static func checkUnreadLink() async throws {
        let pixels = try await ImageImport.decode(.bytes(page(["HARBOR LANTERN MEADOW"])))
        var reading = try await DocumentReader.read(pixels)
        unlocate("LANTERN", in: &reading)
        let map = FragmentMap(reading)
        let (from, to) = (point(after: "HARBOR ", row: 0), point(after: "HARBOR LANTERN", row: 0))
        let letters = (0..<7).map { CGRect(x: from.x + CGFloat($0) * (to.x - from.x) / 7, y: from.y - 12, width: (to.x - from.x) / 7, height: 24) }
        let link = try unwrap(URL(string: "https://example.com").flatMap { ImageLink(url: $0, letters: letters) })
        var warnings = 0
        let stage = Stage(SelectionCanvas(image: NSImage(cgImage: pixels, size: NSSize(width: pixels.width, height: pixels.height)), fragmentMap: map,
                                          unlocatedText: { warnings += 1 }, links: [link], zoom: CanvasZoom()), size: CGSize(width: 1008, height: 308))
        defer { stage.close() }
        try await waitUntil("canvas") { stage.hasCanvas }
        func gesture(_ type: NSEvent.EventType, _ text: String) throws -> Bool {
            stage.window.sendEvent(try stage.event(type, at: stage.place(of: point(after: text, row: 0))))
            return !stage.buttons.visibleButtons.isEmpty
        }
        _ = try gesture(.leftMouseDown, "H")
        let shown = try ["HARBO", "HARBOR LAN", "HARBOR LANTERN MEA"].map { try gesture(.leftMouseDragged, $0) }
        let after = try gesture(.leftMouseUp, "HARBOR LANTERN MEA")
        try check(shown == [true, false, false] && after && warnings == 1, "A drag past a link that can't be selected hides its button until it ends")
    }

    // MARK: The panel

    private static func checkPanel(directory: URL) async throws {
        let board = NSPasteboard.forChecks()
        defer { board.releaseGlobally() }
        let sentence = "the link to our page is https://example.com/abcd"
        let bare = "Sign up at example.org/workshop before Friday"
        let coded = "Slides: https://example.com/d/8fQx2Lm/edit"
        let gate = Gate()
        var opened: [URL] = []
        var opens = true
        // The reading rules' time is moved on by hand, so Live Text stands in without waiting three real seconds.
        let clock = ManualReadingClock()
        var readers = TextReaders.system
        readers.clock = clock
        readers.document = { pixels in
            // One document reading at a time, as in the app.
            try await ReadingTurns.shared.run {
                gate.arrive()
                while !gate.isOpen { try await Task.sleep(for: .milliseconds(10)) }
                var reading = try await DocumentReader.read(pixels)
                // The middle of the first address has no letter positions, as when the reader gives a word no box.
                unlocate("example.com", onLineContaining: "example.com/abcd", in: &reading)
                return reading
            }
        }
        let model = PanelModel(pasteboard: board, historyStore: HistoryStore(directory: directory), readers: readers,
                               openAddress: { opened.append($0); return opens })
        let stage = Stage(readerAlone(model))
        defer { stage.close() }
        try await collectAndOpen(page([sentence, bare, coded], code: "https://example.com/map"), in: model, on: board)
        try await waitUntil("document reader") { gate.arrivals == 1 }
        try await waitUntil("Live Text timers") {
            clock.sleepers(until: ImageReadings.backupStart) == 1 && clock.sleepers(until: ImageReadings.backupShown) == 1
        }
        try await clock.pass(ImageReadings.backupShown)
        try await waitUntil("Live Text standing in") { model.canCopyAll }
        try check(model.links.isEmpty && model.result?.document == nil && model.result?.fragmentMap == nil,
                  "While the document reader is held, Live Text's text stands in and buttons wait for the document reader")
        gate.open()
        try await waitUntil("buttons", timeout: .seconds(120)) { model.result?.document != nil && model.links.count == 4 }
        try check(model.links.map(\.url.absoluteString).filter { !$0.contains("/d/") }
                    == ["https://example.com/abcd", "https://example.org/workshop", "https://example.com/map"],
                  "The buttons, and the QR code's after them, arrive with the document reader")
        guard let result = model.result else { throw CheckFailure("No image.") }
        var surface: NSImageView?
        try await waitUntil("four buttons") {
            surface = stage.hasCanvas ? descendant(of: stage.host) { $0.image === result.image } : nil
            return surface != nil && stage.buttons.visibleButtons.count == 4
        }
        guard let surface else { throw CheckFailure("No screenshot.") }
        let (page, workshop, slides) = (model.links[0], model.links[1], model.links[2])
        func shows(_ link: ImageLink) -> Bool { stage.buttons.visibleButtons.contains { $0.link == link } }

        // A click copies. ⌘-click opens.
        board.clearContents()
        board.setString("earlier", forType: .string)
        try await stage.click(workshop)
        try check(board.string(forType: .string) == "https://example.org/workshop" && model.notice == "Copied link." && opened.isEmpty,
                  "Clicking a button copies the full address and opens nothing")
        let version = board.changeCount
        try await stage.click(page, modifiers: .command)
        try await stage.click(slides, modifiers: .command)
        try check(opened.map(\.absoluteString).first == "https://example.com/abcd" && opened.count == 2 && opened[1] == slides.url,
                  "⌘-click opens the address straight away, including one with a random code")
        try check(board.changeCount == version && model.fragments.isEmpty, "⌘-click on a button leaves the clipboard and the selection alone")
        opens = false
        try await stage.click(page, modifiers: .command)
        try check(model.notice?.hasPrefix("Couldn’t open") == true, "An address that can't be opened says so")
        opens = true

        // Positions come from the fixture's font, independently of Vision.
        func select(_ from: String, _ to: String, modifiers: NSEvent.ModifierFlags = []) async throws {
            try await drag(in: surface, image: result.image, from: point(after: from, row: 0), to: point(after: to, row: 0), modifiers: modifiers)
        }
        try await select("the ", "the link to")
        try await waitUntil("ordinary selection") { model.selectionText == "link to" }
        try check(stage.buttons.visibleButtons.count == 4, "Selecting “link to” keeps every button")
        try await select("the link to our p", "the link to our page is htt")
        try await waitUntil("selection into the link") { model.selectionText == "age is htt" }
        try check(!shows(page) && stage.buttons.visibleButtons.count == 3, "Selecting “age is htt” hides that link's button and no other")

        // The address itself still belongs to text selection.
        let copied = board.changeCount
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            stage.window.sendEvent(try stage.event(type, at: stage.place(of: point(after: "the link to our page is htt", row: 0))))
        }
        try await waitUntil("word in the link") { model.selectionText == "https" }
        try await select("the link to our page is h", "the link to our page is https")
        try await waitUntil("drag inside the link") { model.selectionText == "ttps" }
        try check(board.changeCount == copied && opened.count == 3, "Clicking or dragging on an address selects it, and neither copies nor opens")
        try await select("the link to our p", "the link to our page is htt")
        try await waitUntil("selection into the link again") { model.selectionText == "age is htt" }

        // A hidden button's link is still there on right-click.
        func menu(at point: CGPoint) throws -> NSMenu? { stage.canvas.menu(for: try stage.event(.rightMouseDown, at: point)) }
        let onLink = stage.canvas.region(for: page.letters[page.letters.count / 2], image: stage.canvas.imageRect)
        guard let items = try menu(at: CGPoint(x: onLink.midX, y: onLink.midY))?.items else { throw CheckFailure("No menu on the link.") }
        try check(items.map(\.title) == ["https://example.com/abcd", "Copy Link", "Open Link", "", "Copy Selection"],
                  "Right-clicking a link names its address and offers Copy Link and Open Link")
        for item in items.dropFirst().prefix(2) { if let action = item.action { NSApp.sendAction(action, to: item.target, from: item) } }
        try check(board.string(forType: .string) == "https://example.com/abcd" && opened.last == page.url && model.selectionText == "age is htt",
                  "Both work while a selection hides the button")

        model.clearAllFragments()
        try await waitUntil("button returns") { shows(page) }
        try check(try menu(at: CGPoint(x: onLink.midX, y: onLink.midY))?.items.map(\.title) == ["https://example.com/abcd", "Copy Link", "Open Link"]
                    && menu(at: CGPoint(x: 2, y: 2)) == nil, "Without a selection, only links have a menu")

        // A drag hides the button on its way, not only when it ends.
        func gesture(_ type: NSEvent.EventType, _ text: String, modifiers: NSEvent.ModifierFlags = []) throws {
            stage.window.sendEvent(try stage.event(type, at: stage.place(of: point(after: text, row: 0)), modifiers: modifiers))
        }
        try gesture(.leftMouseDown, "the link to our ")
        try gesture(.leftMouseDragged, "the link to our page")
        let before = shows(page)
        try gesture(.leftMouseDragged, "the link to our page is https")
        let during = shows(page)
        try gesture(.leftMouseDragged, "the link to our page")
        let after = shows(page)
        try gesture(.leftMouseUp, "the link to our page")
        try check(before && !during && after && model.selectionText == "page", "The button hides as soon as a drag reaches the link, and returns if it leaves")
        // The middle of this address has no letter positions, so it can't be selected. A fast drag can jump straight past it.
        for path in [["the link to our page is https://example.com/abc"], ["the link to our page is https://example.", "the link to our page is https://example.com/abc"]] {
            try gesture(.leftMouseDown, "the link to our ")
            for stop in path { try gesture(.leftMouseDragged, stop) }
            let hidden = !shows(page)
            try gesture(.leftMouseUp, path[path.count - 1])
            try check(hidden && shows(page) && model.selectionText == "page" && (path.count == 1 || model.notice?.hasPrefix("Part of that text") == true),
                      "A \(path.count == 1 ? "fast" : "slow") drag over letters that can't be selected hides the button only while it lasts")
        }

        // A new drag replaces the selection that hides a button. With ⌘ it adds to it.
        for modifiers in [NSEvent.ModifierFlags.command, []] {
            try await select("the link to our p", "the link to our page is htt")
            try await waitUntil("selection into the link for a new drag") { model.selectionText == "age is htt" && !shows(page) }
            try gesture(.leftMouseDown, "the ", modifiers: modifiers)
            try gesture(.leftMouseDragged, "the link", modifiers: modifiers)
            let returned = shows(page)
            try gesture(.leftMouseUp, "the link", modifiers: modifiers)
            try await waitUntil("new selection") { model.selectionText.contains("link") && shows(page) == modifiers.isEmpty }
            try check(returned == modifiers.isEmpty,
                      modifiers.isEmpty ? "A drag that replaces a selection brings back its link's button" : "⌘-drag keeps the button hidden")
            model.clearAllFragments()
        }

        // A button must not get in the way of selecting the text it sits on.
        model.clearAllFragments()
        try await waitUntil("cleared") { stage.buttons.visibleButtons.count == 4 }
        guard let frame = stage.buttons.visibleButtons.first(where: { $0.link == workshop })?.frame else { throw CheckFailure("No button.") }
        let copies = board.changeCount
        let opensBefore = opened.count
        // This corner of the button lies on the next word.
        let start = CGPoint(x: frame.maxX - 1, y: frame.maxY - 0.5)
        let end = stage.place(of: point(after: bare.replacing(" Friday", with: ""), row: 1))
        stage.buttons.mouseMoved(with: try stage.event(.mouseMoved, at: start))
        let labelled = stage.buttons.visibleLabel != nil
        stage.window.sendEvent(try stage.event(.leftMouseDown, at: start))
        stage.window.sendEvent(try stage.event(.leftMouseDragged, at: end))
        try check(labelled && stage.buttons.visibleLabel == nil, "The label gets out of the way of a drag that starts on its button")
        stage.window.sendEvent(try stage.event(.leftMouseUp, at: end))
        try check(model.selectionText.count > 3 && "before".hasSuffix(model.selectionText) && board.changeCount == copies && opened.count == opensBefore,
                  "Dragging from a button selects the text under it, and neither copies nor opens")
        model.clearAllFragments()
        try await drag(in: surface, image: result.image, from: point(after: "Sign ", row: 1), to: point(after: "Sign up at", row: 1))
        try await waitUntil("text beside a link") { model.selectionText == "up at" }
        try check(shows(workshop), "Text on a line with a link can still be selected")

        // Hovering, VoiceOver and the other places a button must not appear.
        func actions() -> [NSAccessibilityCustomAction] { surface.accessibilityCustomActions() ?? [] }
        try await waitUntil("action for the selection") { actions().count == 9 }
        try check(actions()[0].name.hasPrefix("Remove piece 1"), "VoiceOver can still remove a selection")
        model.clearAllFragments()
        try await waitUntil("cleared selection") { stage.canvas.highlights.isEmpty && actions().count == 8 }
        try check(actions().prefix(2).map(\.name) == ["Copy link example.com/abcd", "Open link example.com/abcd"]
                    && actions()[0].handler?() == true && board.string(forType: .string) == "https://example.com/abcd"
                    && actions()[3].handler?() == true && opened.last == workshop.url, "VoiceOver can copy and open each link")
        guard let button = stage.buttons.visibleButtons.first(where: { $0.link == page })?.frame else { throw CheckFailure("No button.") }
        stage.buttons.mouseMoved(with: try stage.event(.mouseMoved, at: CGPoint(x: button.midX, y: button.midY)))
        try check(stage.buttons.visibleLabel == "https://example.com/abcd\nClick to copy · ⌘-click to open", "Hovering shows the exact address")
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: stage.window)
        try check(stage.buttons.visibleLabel == nil, "Closing the panel under the pointer clears the label")
        model.changeMode(.transcript)
        try await waitUntil("transcript without buttons") { !stage.hasCanvas }
        model.changeMode(.verify)

        // Going back to a recent image needs neither reader again.
        guard let first = model.activeHistoryID else { throw CheckFailure("The image was not saved.") }
        try await collectAndOpen(Self.page(["Nothing to open here"]), in: model, on: board)
        try await waitUntil("second image", timeout: .seconds(120)) { model.activeHistoryID != first && model.result?.document != nil }
        func shownActions() -> Int? {
            guard stage.hasCanvas, let image = model.result?.image else { return nil }
            let view: NSImageView? = descendant(of: stage.host) { $0.image === image }
            return view.map { ($0.accessibilityCustomActions() ?? []).count }
        }
        try await waitUntil("no actions from the previous screenshot") { shownActions() == 0 }
        try check(model.links.isEmpty && stage.buttons.visibleButtons.isEmpty && gate.arrivals == 2, "A screenshot without links has no buttons and no link actions")
        guard let second = model.activeHistoryID else { throw CheckFailure("The second image was not saved.") }
        model.selectHistory(first)
        try await waitUntil("first image again") { model.activeHistoryID == first && model.canCopyAll }
        try check(model.links.count == 4 && gate.arrivals == 2, "Going back to a screenshot reuses its saved links and QR code")
        model.commitFragment(try unwrap(result.fragmentMap?.word(at: point(after: "the link to our page is ht", row: 0))), additive: false)
        model.selectHistory(second)
        try await waitUntil("second image again") { model.activeHistoryID == second && model.canCopyAll }
        model.selectHistory(first)
        try await waitUntil("restored selection") { model.activeHistoryID == first && stage.hasCanvas && stage.buttons.visibleButtons.count == 3 }
        try check(!shows(page), "A saved selection keeps its link's button hidden")
        await model.finishHistory()
    }

    private static func checkTable(directory: URL) async throws {
        let board = NSPasteboard.forChecks()
        defer { board.releaseGlobally() }
        let model = PanelModel(pasteboard: board, historyStore: HistoryStore(directory: directory), openAddress: { _ in false })
        model.opened()
        try await collectAndOpen(table(), in: model, on: board)
        try await waitUntil("table", timeout: .seconds(120)) { model.result?.document != nil && model.canCopyAll }
        try check(!model.tables.isEmpty && model.links.map(\.url.absoluteString) == ["https://example.com/garden"], "A link in a table cell has a button")
        model.toggleCellSelection()
        try check(model.isSelectingCells && model.links.isEmpty, "Buttons stay out of the way while cells are being selected")
        model.toggleCellSelection()
        try check(model.links.count == 1, "They return with text selection")
    }

    // MARK: Fixtures

    private static let font = NSFont.systemFont(ofSize: 28)

    /// The middle of a line, just after some of its text, in image pixels from the top left.
    private static func point(after text: String, row: Int) -> CGPoint {
        CGPoint(x: 30 + (text as NSString).size(withAttributes: [.font: font]).width, y: 47 + CGFloat(row) * 60)
    }

    private static func page(_ lines: [String], code: String? = nil) throws -> Data {
        try bitmap(width: 960, height: 260) {
            for (row, line) in lines.enumerated() {
                (line as NSString).draw(at: NSPoint(x: 30, y: 260 - 64 - row * 60), withAttributes: [.font: font, .foregroundColor: NSColor.black])
            }
            guard let code else { return }
            let filter = CIFilter.qrCodeGenerator()
            filter.message = Data(code.utf8)
            if let image = filter.outputImage, let rendered = CIContext().createCGImage(image, from: image.extent) {
                NSGraphicsContext.current?.imageInterpolation = .none
                NSGraphicsContext.current?.cgContext.draw(rendered, in: CGRect(x: 760, y: 50, width: 170, height: 170))
            }
        }
    }

    private static func table() throws -> Data {
        let cells = [["Room", "Floor", "Plan"], ["Garden", "First", "example.com/garden"], ["Library", "Second", "ask at the desk"], ["Studio", "Third", "ask at the desk"]]
        return try bitmap(width: 960, height: 320) {
            NSColor.darkGray.setStroke()
            for (row, values) in cells.enumerated() {
                for (column, value) in values.enumerated() {
                    let cell = NSRect(x: 30 + column * 300, y: 320 - 30 - (row + 1) * 65, width: 300, height: 65)
                    NSBezierPath(rect: cell).stroke()
                    (value as NSString).draw(at: NSPoint(x: cell.minX + 14, y: cell.minY + 16), withAttributes: [
                        .font: row == 0 ? NSFont.boldSystemFont(ofSize: 26) : NSFont.systemFont(ofSize: 26), .foregroundColor: NSColor.black
                    ])
                }
            }
        }
    }

    private static func bitmap(width: Int, height: Int, draw: () -> Void) throws -> Data {
        guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8,
                                            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                            bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: bitmap) else { throw CheckFailure("Could not draw a screenshot.") }
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = context
        NSColor.white.setFill()
        NSRect(x: 0, y: 0, width: width, height: height).fill()
        draw()
        guard let png = bitmap.representation(using: .png, properties: [:]) else { throw CheckFailure("Could not encode a screenshot.") }
        return png
    }

    private static func unwrap<T>(_ value: T?) throws -> T {
        guard let value else { throw CheckFailure("A fixture is missing a value.") }
        return value
    }

    /// A view in a window far off screen.
    @MainActor
    private final class Stage {
        let host: NSView
        let window: NSPanel
        private let empty = SelectionScrollView(frame: .zero)

        init(_ view: some View, size: CGSize? = nil) {
            let host = NSHostingView(rootView: view)
            self.host = host
            window = NSPanel(contentRect: CGRect(origin: CGPoint(x: -16000, y: -16000), size: size ?? host.fittingSize),
                             styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            window.contentView = host
            window.orderBack(nil)
        }

        /// SwiftUI replaces the canvas when it switches between images and modes.
        var scroll: SelectionScrollView { descendant(of: host) { _ in true } ?? empty }
        var buttons: LinkButtonsView { scroll.linkButtons }
        var canvas: FragmentSelectionView { scroll.fragments }
        var hasCanvas: Bool {
            host.layoutSubtreeIfNeeded()
            return scroll !== empty && !canvas.imageRect.isEmpty
        }

        func close() { window.orderOut(nil) }

        func event(_ type: NSEvent.EventType, at point: CGPoint, modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent {
            guard let event = NSEvent.mouseEvent(with: type, location: buttons.convert(point, to: nil), modifierFlags: modifiers,
                                                 timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                                                 eventNumber: 0, clickCount: 1, pressure: 1) else { throw CheckFailure("No mouse event.") }
            return event
        }

        func place(of pixel: CGPoint) -> CGPoint { canvas.region(for: CGRect(origin: pixel, size: .zero), image: canvas.imageRect).origin }

        func move(to pixel: CGPoint) {
            if let event = try? event(.mouseMoved, at: place(of: pixel)) { buttons.mouseMoved(with: event) }
        }

        func click(_ link: ImageLink, modifiers: NSEvent.ModifierFlags = []) async throws {
            guard let frame = buttons.visibleButtons.first(where: { $0.link == link })?.frame else { throw CheckFailure("No button for \(link.url).") }
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                window.sendEvent(try event(type, at: CGPoint(x: frame.midX, y: frame.midY), modifiers: modifiers))
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private final class Gate: Sendable {
        private let state = Mutex((arrivals: 0, isOpen: false))
        var arrivals: Int { state.withLock { $0.arrivals } }
        var isOpen: Bool { state.withLock { $0.isOpen } }
        func arrive() { state.withLock { $0.arrivals += 1 } }
        func open() { state.withLock { $0.isOpen = true } }
    }
}
