import AppKit
import PDFKit
import SwiftUI

/// Copied PDFs, page by page, and their pages in the reader.
@MainActor
enum PDFChecks {
    private typealias Shown = (pixels: CGImage, scale: CGFloat, id: UUID)

    static func run(directory: URL) async throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try await checkPictures(directory)
        try await checkPages(directory)
        try await checkStates(directory)
        try await checkTinyPages(directory)
        try await checkControls(directory)
        try await checkReader(directory)
        try await checkLeftPages(directory.appending(path: "left"))
        // Last, as its endless page keeps a thread busy until the checks end.
        try await checkSlowPages(directory.appending(path: "slow"))
    }

    // MARK: Sample files

    /// Pages of the given sizes, each with a red square at its top left and the page's number.
    private static func makePDF(_ sizes: [CGSize], at url: URL, password: String? = nil) throws {
        let options = password.map { [kCGPDFContextUserPassword: $0, kCGPDFContextOwnerPassword: $0] as CFDictionary }
        guard let context = CGContext(url as CFURL, mediaBox: nil, options) else { throw CheckFailure("Could not write a PDF.") }
        for (number, size) in sizes.enumerated() {
            var box = CGRect(origin: .zero, size: size)
            context.beginPage(mediaBox: &box)
            context.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
            context.fill(CGRect(x: 0, y: size.height - 40, width: 40, height: 40))
            context.textPosition = CGPoint(x: 60, y: size.height / 2)
            CTLineDraw(CTLineCreateWithAttributedString(NSAttributedString(string: "Studio lease, page \(number + 1)")), context)
            context.endPage()
        }
        context.closePDF()
    }

    /// A page of forms that each draw the next form ten times, `depth` deep. Seven deep it takes seconds to draw, and twelve
    /// deep it would take days.
    private static func makeSlowPDF(depth: Int, at url: URL) throws {
        var data = Data("%PDF-1.7\n".utf8)
        var offsets: [Int] = []
        func object(_ body: String) {
            offsets.append(data.count)
            data.append(Data("\(offsets.count) 0 obj\n\(body)\nendobj\n".utf8))
        }
        func stream(_ dictionary: String, _ content: String) -> String {
            "<< \(dictionary) /Length \(content.utf8.count) >>\nstream\n\(content)endstream"
        }
        object("<< /Type /Catalog /Pages 2 0 R >>")
        object("<< /Type /Pages /Kids [3 0 R] /Count 1 >>")
        object("<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 4 0 R /Resources << /XObject << /F0 5 0 R >> >> >>")
        object(stream("", "q 0.001 0 0 0.001 0 0 cm /F0 Do Q\n"))
        let form = "/Type /XObject /Subtype /Form /BBox [0 0 1000000 1000000]"
        for level in 0..<depth {
            if level == depth - 1 {
                object(stream(form, "0 0 0 rg 0 0 1 1 re f\n"))
            } else {
                // The form after this one is the next object.
                let next = "/Resources << /XObject << /F\(level + 1) \(offsets.count + 2) 0 R >> >>"
                object(stream("\(form) \(next)", (0..<10).map { "q 1 0 0 1 \($0 * 3) \(level * 5) cm /F\(level + 1) Do Q\n" }.joined()))
            }
        }
        let table = data.count
        data.append(Data("xref\n0 \(offsets.count + 1)\n0000000000 65535 f \n".utf8))
        for offset in offsets { data.append(Data(String(format: "%010d 00000 n \n", offset).utf8)) }
        data.append(Data("trailer\n<< /Size \(offsets.count + 1) /Root 1 0 R >>\nstartxref\n\(table)\n%%EOF\n".utf8))
        try data.write(to: url)
    }

    /// Whether the pixel at a place given in points from the top left is the red of the square.
    private static func isRed(_ shown: Shown, x: CGFloat, y: CGFloat) -> Bool {
        let color = NSBitmapImageRep(cgImage: shown.pixels).colorAt(x: Int(x * shown.scale), y: Int(y * shown.scale))
        return color.map { $0.redComponent > 0.9 && $0.greenComponent < 0.2 } ?? false
    }

    private static func isWhite(_ shown: Shown, x: CGFloat, y: CGFloat) -> Bool {
        let color = NSBitmapImageRep(cgImage: shown.pixels).colorAt(x: Int(x * shown.scale), y: Int(y * shown.scale))
        return color.map { min($0.redComponent, $0.greenComponent, $0.blueComponent) > 0.99 } ?? false
    }

    private static func open(_ url: URL, as clip: UUID = UUID(), in pages: PDFPages) {
        pages.open(clip) { .available(url) }
    }

    // MARK: Pages

    private static func checkPictures(_ directory: URL) async throws {
        let url = directory.appending(path: "Studio lease.pdf")
        try makePDF([CGSize(width: 595, height: 842), CGSize(width: 300, height: 200), CGSize(width: 3000, height: 2000), CGSize(width: 595, height: 842)], at: url)
        guard let document = PDFDocument(url: url), let turned = document.page(at: 1), let cropped = document.page(at: 3) else {
            throw CheckFailure("Could not read the sample PDF.")
        }
        turned.rotation = 90
        cropped.setBounds(CGRect(x: 20, y: 422, width: 300, height: 400), for: .cropBox)
        let edited = directory.appending(path: "Edited.pdf")
        guard document.write(to: edited) else { throw CheckFailure("Could not write the edited PDF.") }

        var shown: [Shown] = []
        let pages = PDFPages()
        pages.show = { shown.append(($0, $1, $2)) }
        open(edited, in: pages)
        try await waitUntil("page 1") { shown.count == 1 }
        try check(pages.state == .ready && pages.pageCount == 4 && pages.page == 0, "A copied PDF opens on its first page")
        try check(shown[0].pixels.height == 2400 && shown[0].pixels.width == 1696 && isRed(shown[0], x: 20, y: 20) && !isRed(shown[0], x: 20, y: 60) &&
                  isWhite(shown[0], x: 500, y: 20), "An A4 page is drawn upright on white, 2400 pixels high")
        pages.go(to: 1)
        try await waitUntil("page 2") { shown.count == 2 }
        try check(shown[1].pixels.width == 1600 && shown[1].pixels.height == 2400 && shown[1].scale == 8 &&
                  isRed(shown[1], x: 180, y: 20) && isWhite(shown[1], x: 20, y: 20), "A page turned to the right is drawn turned")
        pages.go(to: 2)
        try await waitUntil("page 3") { shown.count == 3 }
        try check(shown[2].pixels.width == 3600 && shown[2].pixels.height == 2400, "A very large page is 3600 pixels at most")
        pages.go(to: 3)
        try await waitUntil("page 4") { shown.count == 4 }
        try check(shown[3].pixels.width == 1800 && shown[3].pixels.height == 2400 && isRed(shown[3], x: 10, y: 10) && isWhite(shown[3], x: 30, y: 10),
                  "Only the part inside the page's crop is drawn")
        pages.close()
    }

    private static func checkPages(_ directory: URL) async throws {
        let url = directory.appending(path: "Glaze recipes.pdf")
        try makePDF(Array(repeating: CGSize(width: 400, height: 600), count: 12), at: url)
        let pages = PDFPages(), clip = UUID()
        var shown: [UUID] = [], hidden = 0
        pages.show = { _, _, id in shown.append(id) }
        pages.hide = { hidden += 1 }
        open(url, as: clip, in: pages)
        try await waitUntil("the first page") { shown.count == 1 }
        pages.go(to: -1)
        pages.go(to: 12)
        try check(pages.page == 0, "There is nothing before the first page and after the last")
        let first = shown[0]
        for page in 1...11 { pages.go(to: page) }
        try await ReadingChecks.settle(0.8)
        try check(pages.page == 11 && shown.count <= 3, "Going through the pages quickly draws only where it stops (\(shown.count - 1) drawn)")
        let last = shown.last
        pages.close()
        try check(pages.state == .closed && pages.pageCount == 0 && hidden == 1, "Closing it lets go of the reader's page")
        shown = []
        open(url, as: clip, in: pages)
        try await waitUntil("the page it was on") { shown.count == 1 }
        try check(pages.page == 11 && shown[0] == last && last != first, "Opened again it is on the page it was on, with the same identifier")
        pages.go(to: 0)
        try await waitUntil("the first page again") { shown.count == 2 }
        try check(shown[1] == first, "Each page keeps its own identifier")
        pages.close()
        shown = []
        open(url, in: pages)
        try await waitUntil("another copy") { shown.count == 1 }
        try check(pages.page == 0 && shown[0] != first, "Another copied file has its own pages")
        pages.close()
        try makePDF([CGSize(width: 400, height: 600)], at: url)
        shown = []
        open(url, as: clip, in: pages)
        try await waitUntil("the changed file") { shown.count == 1 }
        try check(pages.page == 0 && shown[0] != first, "A file that changed doesn't get the old pages' selections, and opens on a page it has")
        pages.close()
    }

    private static func checkStates(_ directory: URL) async throws {
        let pages = PDFPages()
        var shown = 0
        pages.show = { _, _, _ in shown += 1 }
        @MainActor func state(after open: () -> Void) async throws -> PDFPages.State {
            open()
            try await waitUntil("a state") { pages.state != .opening && pages.state != .downloading }
            return pages.state
        }
        let locked = directory.appending(path: "Locked.pdf"), damaged = directory.appending(path: "Damaged.pdf")
        try makePDF([CGSize(width: 400, height: 600)], at: locked, password: "kiln")
        try Data("%PDF-1.4 and nothing that follows".utf8).write(to: damaged)
        let needsPassword = try await state { open(locked, in: pages) }
        try check(needsPassword == .locked, "A PDF with a password says so")
        let unreadable = try await state { open(damaged, in: pages) }
        try check(unreadable == .unreadable, "A damaged PDF can't be opened")
        let gone = try await state { open(directory.appending(path: "Gone.pdf"), in: pages) }
        let missing = try await state { pages.open(UUID()) { .missing } }
        try check(gone == .missing && missing == .missing && shown == 0, "A PDF that is gone is missing, also when it goes just before it opens")

        let cloud = directory.appending(path: "Cloud.pdf")
        try makePDF([CGSize(width: 400, height: 600)], at: cloud)
        // Another coordinator holds the file, as macOS does while it downloads one.
        let events = EventList(), arrived = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            NSFileCoordinator().coordinate(writingItemAt: cloud, options: [], error: nil) { _ in
                events.add("held")
                arrived.wait()
            }
        }
        try await waitUntil("the file to be held") { events.all == ["held"] }
        pages.open(UUID()) { .inCloud(cloud) }
        try await waitUntil("the download to start") { pages.state == .downloading }
        pages.close()
        pages.open(UUID()) { .inCloud(cloud) }
        try await ReadingChecks.settle(0.4)
        try check(pages.state == .downloading && shown == 0, "A PDF in iCloud is downloading until macOS has it")
        arrived.signal()
        try await waitUntil("the downloaded file") { pages.state == .ready }
        try await ReadingChecks.settle()
        try check(shown == 1, "Then it opens once, and the download that was closed before doesn't")

        let (answers, finding) = AsyncStream<FileState>.makeStream()
        pages.open(UUID()) { for await answer in answers { return answer }; return .missing }
        try check(pages.state == .opening, "While the file is looked for, it is opening")
        pages.close()
        finding.yield(.available(cloud))
        try await ReadingChecks.settle(0.4)
        try check(pages.state == .closed && shown == 1, "A PDF closed while it opens shows nothing later")
    }

    /// A page shorter than a point would have more pixels per point than the zoom can take. A page of a point or two opens at
    /// its real size, as a tiny picture does.
    private static func checkTinyPages(_ directory: URL) async throws {
        let pages = PDFPages()
        var shown: [Shown] = []
        pages.show = { shown.append(($0, $1, $2)) }
        let window = PanelWindow(PDFStateView(pages: pages), width: 400)
        defer { window.close() }
        for side in [0.001, 0.1, 0.5, 0.999] {
            let url = directory.appending(path: "Tiny \(side).pdf")
            try makePDF([CGSize(width: side, height: side)], at: url)
            open(url, in: pages)
            try await waitUntil("the tiny page") { pages.state != .opening }
            try? await waitUntil("its message", timeout: .seconds(2)) { shows("This PDF can’t be opened", in: window) }
            try check(pages.state == .unreadable && shown.isEmpty && shows("This PDF can’t be opened", in: window),
                      "A page of \(side) points can’t be opened, and the pane says so")
        }

        let panel = GestureTestPanel(contentRect: CGRect(x: -16000, y: -16000, width: 400, height: 250),
                                     styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        let canvas = SelectionScrollView(frame: CGRect(x: 0, y: 0, width: 400, height: 250))
        canvas.autoresizingMask = [.width, .height]
        panel.contentView = canvas
        panel.orderBack(nil)
        defer { panel.orderOut(nil) }
        let zoom = CanvasZoom()
        func settle() async throws {
            canvas.layoutSubtreeIfNeeded()
            try await ReadingChecks.settle(0.05)
        }
        for side in [1, 1.5, 2] as [CGFloat] {
            let url = directory.appending(path: "Small \(side).pdf")
            try makePDF([CGSize(width: side, height: side)], at: url)
            shown = []
            open(url, in: pages)
            try await waitUntil("the small page") { shown.count == 1 }
            let page = shown[0]
            let image = NSImage(cgImage: page.pixels, size: NSSize(width: page.pixels.width, height: page.pixels.height))
            canvas.display(SelectionCanvas(image: image, tallestWhole: 1.2, pixelsPerPoint: page.scale, zoom: zoom))
            try await settle()
            let opened = zoom.percent == 100 && zoom.canZoomIn && !zoom.canZoomOut
            for _ in 0..<4 { zoom.zoomIn() }
            try await settle()
            let largest = zoom.percent == Int(CanvasZoom.maxZoomPercent) && !zoom.canZoomIn && zoom.canZoomOut
            zoom.actualSize()
            try await settle()
            try check(page.scale == 2400 / side && opened && largest && zoom.percent == 100 && zoom.isFitted,
                      "A page of \(side) points opens at its real size, zooms to \(Int(CanvasZoom.maxZoomPercent))% and back")
        }
        pages.close()
    }

    /// Whether the window shows this text. SwiftUI's texts give it as their value, and answer to the selector only.
    private static func shows(_ text: String, in window: PanelWindow) -> Bool {
        window.host.layoutSubtreeIfNeeded()
        func search(_ element: AnyObject) -> Bool {
            let value = element.perform?(NSSelectorFromString("accessibilityValue"))?.takeUnretainedValue() as? String
            return value == text || (element.accessibilityChildren?() ?? []).contains { search($0 as AnyObject) }
        }
        return search(window.host)
    }

    private static func checkControls(_ directory: URL) async throws {
        let url = directory.appending(path: "Controls.pdf"), pages = PDFPages()
        try makePDF(Array(repeating: CGSize(width: 400, height: 600), count: 2), at: url)
        let window = PanelWindow(VStack { PDFPageControls(pages: pages); PDFStateView(pages: pages) }, width: 400)
        defer { window.close() }
        open(url, in: pages)
        try await waitUntil("the controls") { window.hasElement(labelled: "Next Page") }
        func button(_ label: String) -> AnyObject? {
            func find(_ element: AnyObject) -> AnyObject? {
                if element.accessibilityRole?() == .button, element.accessibilityLabel?() == label { return element }
                return (element.accessibilityChildren?() ?? []).lazy.compactMap { find($0 as AnyObject) }.first
            }
            window.host.layoutSubtreeIfNeeded()
            return find(window.host)
        }
        try check(button("Previous Page")?.isAccessibilityEnabled?() == false && button("Next Page")?.isAccessibilityEnabled?() == true,
                  "On the first page only Next Page works")
        _ = button("Next Page")?.accessibilityPerformPress?()
        try await waitUntil("the last page") { button("Next Page")?.isAccessibilityEnabled?() == false }
        try check(pages.page == 1 && button("Previous Page")?.isAccessibilityEnabled?() == true, "Next Page goes on, and stops at the last page")
        pages.close()
    }

    // MARK: The reader

    private static func reading(_ text: String, size: CGSize) -> TextReading {
        let boxes = text.enumerated().map { $0.element == " " ? CGRect.null : CGRect(x: 10 + CGFloat($0.offset) * 10, y: 10, width: 10, height: 20) }
        let line = TextReading.Line(text: text, boxes: boxes, bounds: CGRect(x: 10, y: 10, width: CGFloat(text.count) * 10, height: 20),
                                    direction: CGVector(dx: 1, dy: 0), wraps: false, paragraph: 0, selectable: true, start: 0)
        return TextReading(size: size, text: text, lines: [line], tables: [], links: [])
    }

    /// Every file of the history with its contents, to see that pages leave nothing behind.
    private static func contents(of folder: URL) throws -> [String: Data] {
        var files: [String: Data] = [:]
        for case let file as URL in FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil) ?? .init() {
            if (try file.resourceValues(forKeys: [.isRegularFileKey])).isRegularFile == true { files[file.path] = try Data(contentsOf: file) }
        }
        return files
    }

    private static func checkReader(_ directory: URL) async throws {
        // Pages of different widths, so the stand-in reader can tell them apart.
        let url = directory.appending(path: "Reader.pdf"), clip = UUID()
        try makePDF([CGSize(width: 600, height: 1200), CGSize(width: 610, height: 1200), CGSize(width: 620, height: 1200)], at: url)
        let stage = try await ReadingStage(directory.appending(path: "history"), images: 1)
        let model = stage.model!, pages = PDFPages(), document = stage.document
        pages.show = { model.showPage($0, pixelsPerPoint: $1, id: $2) }
        pages.hide = model.closePages
        try await stage.open(0)
        document.answer(with: stage.reading(0), width: stage.width(0))
        try await waitUntil("the picture's reading") { model.result?.fragmentMap != nil && stage.hasSavedReading(0) }
        let before = try contents(of: stage.directory), picture = model.activeHistoryID

        open(url, as: clip, in: pages)
        try await waitUntil("page 1 in the reader") { model.isShowingPage && document.waiting == 1 }
        try check(model.isPreparingImage && model.result?.pixels.width == 1200 && model.result?.pixelsPerPoint == 2, "A page shows in the reader with its ring")
        document.answer(with: reading("DEPOSIT DUE", size: CGSize(width: 1200, height: 2400)), width: 1200)
        try await waitUntil("page 1's text") { model.result?.fragmentMap != nil }
        guard let span = model.result?.fragmentMap?.span(in: 0..<7) else { throw CheckFailure("No text on the page.") }
        model.commitFragment(span, additive: false)
        model.copy(all: false)
        try check(stage.board.string(forType: .string) == "DEPOSIT", "Words on a page can be selected and copied")
        model.editCopyPreview("DEPOSITS")
        do {
            try model.prepareForUpdateRelaunch()
            try check(true, "An update can be installed with words selected on a page")
        } catch { throw CheckFailure("The selection on a page stopped an update: \(error)") }

        // Page 2 is left before it was read.
        pages.go(to: 1)
        try await waitUntil("page 2 in the reader") { model.result?.pixels.width == 1220 && document.waiting == 1 }
        try check(!model.hasSelection, "Another page starts without a selection")
        pages.go(to: 2)
        try await waitUntil("page 3 in the reader") { model.result?.pixels.width == 1240 && document.waiting == 2 }
        document.answer(with: reading("KILN ROOM", size: CGSize(width: 1240, height: 2400)), width: 1240)
        try await waitUntil("page 3's text") { model.result?.analysis.transcript == "KILN ROOM" }
        document.answer(with: reading("LATE", size: CGSize(width: 1220, height: 2400)), width: 1220)
        try await ReadingChecks.settle()
        try check(model.result?.analysis.transcript == "KILN ROOM", "The text of a page that was left doesn't replace another page's")
        let calls = document.calls
        pages.go(to: 0)
        try await waitUntil("page 1 again") { model.result?.pixels.width == 1200 && model.result?.fragmentMap != nil }
        try check(document.calls == calls && model.selectionText == "DEPOSITS", "Back on a page its text is there at once, and so is the selection with its edit")

        try check(try contents(of: stage.directory) == before, "Nothing about a page is written to the image history or the search")
        try check(model.historySearch?.indexedCount == 1, "The search doesn't know the pages")
        pages.go(to: 2)
        try await waitUntil("page 3 again") { model.result?.analysis.transcript == "KILN ROOM" }
        await model.requestImageLimit(10)
        pages.go(to: 0)
        try await waitUntil("page 1 after a change") { model.result?.analysis.transcript == "DEPOSIT DUE" }
        try check(model.imageLimit == 10 && document.calls == calls, "A change to the image history leaves the pages' readings alone")

        pages.close()
        try check(model.result == nil && !model.isShowingPage && model.activeHistoryID == nil, "Closing the PDF takes its picture out of the reader")
        open(url, as: clip, in: pages)
        try await waitUntil("page 1 to be read again") { document.calls == calls + 1 && document.waiting == 1 }
        try check(model.selectionText == "DEPOSITS", "The readings were let go, and the selection wasn't")
        document.answer(with: reading("DEPOSIT DUE", size: CGSize(width: 1200, height: 2400)), width: 1200)
        try await waitUntil("page 1's text again") { model.result?.fragmentMap != nil }

        model.selectHistory(stage.ids[0])
        try await waitUntil("the picture again") { model.activeHistoryID == picture && model.result?.fragmentMap != nil }
        try check(!model.isShowingPage && !model.hasSelection, "A picture opened after a page is a picture from the history again")
        guard let letters = model.result?.fragmentMap?.span(in: 0..<5) else { throw CheckFailure("No text in the picture.") }
        model.commitFragment(letters, additive: false)
        try check(try stage.store.selection(for: stage.ids[0]).fragments.map(\.text) == ["ALPHA"], "Its selections are saved as before")

        open(url, as: clip, in: pages)
        try await waitUntil("the page once more") { model.isShowingPage }
        model.dismissed()
        try check(model.result == nil, "Closing the window lets go of a page too")
        pages.close()
        await stage.finish()
    }

    /// Pages are read one at a time, so a page that was left must make way.
    private static func checkLeftPages(_ directory: URL) async throws {
        let events = EventList(), board = NSPasteboard.forChecks()
        let preparation = PreparationStandIn(remembered: ReadingStage.build)
        defer {
            preparation.releaseAll()
            board.releaseGlobally()
        }
        let readers = TextReaders(document: { pixels in
            events.add("read \(pixels.width)")
            do { try await Task.sleep(for: .seconds(60)) } catch { events.add("stopped \(pixels.width)") }
            throw CancellationError()
        }, liveText: nil, clock: ManualReadingClock())
        let model = PanelModel(pasteboard: board, historyStore: HistoryStore(directory: directory), readers: readers,
                               preparation: preparation.steps)
        model.startHistory()
        let url = directory.appending(path: "Two pages.pdf"), pages = PDFPages()
        try await waitUntil("the history") { model.historySettingsReady }
        try makePDF([CGSize(width: 600, height: 1200), CGSize(width: 610, height: 1200)], at: url)
        pages.show = { model.showPage($0, pixelsPerPoint: $1, id: $2) }
        pages.hide = model.closePages
        open(url, in: pages)
        try await waitUntil("page 1 to be read") { events.all == ["read 1200"] }
        pages.go(to: 1)
        try await waitUntil("page 2 to be read") { events.all.contains("read 1220") }
        try await waitUntil("page 1 to make way") { events.all.contains("stopped 1200") }
        try check(!events.all.contains("stopped 1220"), "A page that is left stops being read, and the next one is read")
        pages.close()
        try await waitUntil("page 2 to stop") { events.all.contains("stopped 1220") }
        try check(model.result == nil, "Closing the PDF stops the reading of its page")
        await model.finishHistory()
    }

    /// Nothing can stop a page that is being drawn. So files are opened and pages drawn on one thread of their own, one at a
    /// time, and a page that takes too long holds that thread only.
    private static func checkSlowPages(_ directory: URL) async throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let slow = directory.appending(path: "Slow.pdf"), endless = directory.appending(path: "Endless.pdf")
        let other = directory.appending(path: "Other.pdf")
        try makeSlowPDF(depth: 7, at: slow)
        try makeSlowPDF(depth: 12, at: endless)
        try makePDF([CGSize(width: 400, height: 600)], at: other)
        // Drawn on the threads that Swift shares among all tasks, the pages of the visits below would take every one of them,
        // and nothing that waits on one could end. This ends the checks instead, from the main thread.
        let deadline = DispatchWorkItem { @Sendable in
            print("FAIL Visits to a PDF whose page takes long to draw stopped Inkpluck.")
            exit(1)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 120, execute: deadline)
        defer { deadline.cancel() }

        let pages = PDFPages(), slowClip = UUID(), otherClip = UUID()
        var shown: [Shown] = []
        pages.show = { shown.append(($0, $1, $2)) }
        // The pointer rests on the row and moves on, more often than the Mac has cores, and then stays.
        for _ in 0...ProcessInfo.processInfo.activeProcessorCount {
            open(slow, as: slowClip, in: pages)
            try await ReadingChecks.settle(0.05)
            pages.close()
        }
        open(slow, as: slowClip, in: pages)
        let start = ContinuousClock.now, before = processorSeconds()
        try await Task.sleep(for: .seconds(1))
        let slept = ContinuousClock.now - start, used = processorSeconds() - before
        try check(slept < .seconds(2) && used < 2.5, "Visits to a PDF whose page takes seconds to draw keep one core busy, and the rest of " +
                  "Inkpluck goes on (\(String(format: "%.1f", used)) seconds of work in a second)")
        open(other, as: otherClip, in: pages)
        try await waitUntil("the other PDF") { pages.state != .opening }
        try check(pages.state == .ready && shown.count == 1, "A PDF opened while another's page is still being drawn opens once that page is done")
        open(slow, as: slowClip, in: pages)
        try await waitUntil("the slow page") { pages.state != .opening }
        try check(pages.state == .ready && shown.count == 2, "The page that takes seconds shows once it is drawn")
        pages.close()
        open(slow, as: slowClip, in: pages)
        try await waitUntil("the slow page again") { shown.count == 3 }
        try check(shown[2].pixels === shown[1].pixels, "Back on that PDF, its page shows without being drawn again")
        pages.close()

        // With a time limit shorter than the slow page, the page is given up, and then drawn after all.
        let busy = "Inkpluck is still busy with another PDF, so this one can’t open yet. Try again in a moment. If it still can’t open, quit and reopen Inkpluck."
        let limited = PDFPages(timeLimit: .milliseconds(500))
        var limitedShown = 0
        limited.show = { _, _, _ in limitedShown += 1 }
        let window = PanelWindow(PDFStateView(pages: limited), width: 400)
        defer { window.close() }
        open(slow, as: slowClip, in: limited)
        try await waitUntil("the short time limit") { limited.state != .opening }
        try check(limited.state == .unreadable && limitedShown == 0, "A page that takes longer than the time limit is given up")
        open(other, as: otherClip, in: limited)
        try await waitUntil("the other PDF") { limited.state != .opening }
        try? await waitUntil("its message", timeout: .seconds(2)) { shows(busy, in: window) }
        try check(limitedShown == 0 && shows(busy, in: window),
                  "Meanwhile another PDF says that Inkpluck is still busy with one, not that it can’t be opened")
        var drawn = false
        let waiting = ContinuousClock.now
        while !drawn, ContinuousClock.now - waiting < .seconds(60) {
            try await ReadingChecks.settle(0.2)
            open(slow, as: slowClip, in: limited)
            try await waitUntil("the slow PDF again") { limited.state != .opening }
            drawn = limited.state == .ready
        }
        try check(drawn && limitedShown == 1, "Once that page has been drawn after all, its PDF opens at the next try, on that page")
        open(other, as: otherClip, in: limited)
        try await waitUntil("the other PDF again") { limited.state != .opening }
        try check(limited.state == .ready && limitedShown == 2, "And so does the other PDF")
        // Now that another PDF has been opened, the slow page is drawn again in full.
        open(slow, as: slowClip, in: limited)
        try await waitUntil("the slow PDF a second time") { limited.state != .opening }
        try check(limited.state == .unreadable && limitedShown == 2, "Back on the slow PDF after that, its page takes too long a second time")
        var free = false
        let drawing = ContinuousClock.now
        while !free, ContinuousClock.now - drawing < .seconds(60) {
            try await ReadingChecks.settle(0.2)
            open(other, as: otherClip, in: limited)
            try await waitUntil("the other PDF meanwhile") { limited.state != .opening }
            free = limited.state == .ready
        }
        try check(free && limitedShown == 3, "Once that page has been drawn, the other PDF opens again")
        let tried = ContinuousClock.now
        open(slow, as: slowClip, in: limited)
        try await waitUntil("the slow PDF a third time") { limited.state != .opening }
        let took = ContinuousClock.now - tried
        try check(limited.state == .unreadable && limitedShown == 3 && took < .milliseconds(250),
                  "After its page took too long twice, the slow PDF can't be opened until Inkpluck quits, and says so at once (\(took))")
        open(other, as: otherClip, in: limited)
        try await waitUntil("the other PDF after that") { limited.state != .opening }
        try check(limited.state == .ready && limitedShown == 4, "So it doesn't hold up another PDF again")
        limited.close()

        let endlessPages = PDFPages()
        var endlessShown = 0
        endlessPages.show = { _, _, _ in endlessShown += 1 }
        let endlessWindow = PanelWindow(PDFStateView(pages: endlessPages), width: 400)
        defer { endlessWindow.close() }
        open(endless, in: endlessPages)
        try await waitUntil("the time limit", timeout: .seconds(60)) { endlessPages.state != .opening }
        try check(endlessPages.state == .unreadable && endlessShown == 0, "A page that takes too long to draw is given up: the PDF can’t be opened")
        open(endless, in: endlessPages)
        try await waitUntil("the file again", timeout: .seconds(1)) { endlessPages.state != .opening }
        try check(endlessPages.state == .unreadable, "That file isn’t tried again while its page is still being drawn")
        open(other, in: endlessPages)
        try await waitUntil("another file", timeout: .seconds(1)) { endlessPages.state != .opening }
        try? await waitUntil("its message", timeout: .seconds(2)) { shows(busy, in: endlessWindow) }
        try check(endlessShown == 0 && shows(busy, in: endlessWindow), "While that page is still being drawn, no other PDF opens either, and the pane says why")
        endlessPages.close()
    }
}
