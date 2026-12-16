import AppKit
import SwiftUI

/// The Changelogs window reads CHANGELOG.md, the single source of every release's notes.
@MainActor
enum ChangelogChecks {
    static func run() async throws {
        try checkBlocks()
        try checkRepositoryFile()
        try await checkWindow()
        try await checkAccessibility()
        try await checkUpdatedNotice()
    }

    private final class Presses { var close = 0, changelogs = 0 }

    private static func checkUpdatedNotice() async throws {
        let presses = Presses()
        let window = PanelWindow(UpdatedNotice(close: { presses.close += 1 }, openChangelogs: { presses.changelogs += 1 }), width: 700)
        defer { window.close() }
        try await ReadingChecks.settle(0.1)
        func press(_ label: String) -> Bool {
            window.host.layoutSubtreeIfNeeded()
            func search(_ element: AnyObject) -> AnyObject? {
                if element.accessibilityLabel?() == label { return element }
                for child in element.accessibilityChildren?() ?? [] { if let found = search(child as AnyObject) { return found } }
                return nil
            }
            return search(window.host)?.accessibilityPerformPress?() ?? false
        }
        try check(window.hasElement(labelled: "Close") && window.hasElement(labelled: "See Changelogs"),
                  "After an update, the line offers See Changelogs and a Close button")
        try check(press("See Changelogs") && presses.changelogs == 1 && presses.close == 0, "See Changelogs opens the Changelogs")
        try check(press("Close") && presses.close == 1, "The circled cross closes the line")

        func textWidth(in width: CGFloat) async throws -> CGFloat? {
            let line = UpdatedNotice(version: "1.10.0", close: {}, openChangelogs: {}).lineLimit(1).minimumScaleFactor(0.8)
            let window = PanelWindow(line, width: width)
            defer { window.close() }
            try await ReadingChecks.settle(0.1)
            window.host.layoutSubtreeIfNeeded()
            return window.host.accessibilityChildren()?.map { $0 as AnyObject }.first { $0.accessibilityRole?() == .staticText }?
                .accessibilityFrame?().width
        }
        let own = try await textWidth(in: 700), inList = try await textWidth(in: PanelMetrics.listWidth)
        try check(own != nil && own == inList, "It fits in the list without shrinking, also with a long version number")
    }

    private static func checkBlocks() throws {
        let markdown = """
        <!--
        ## 9.9.9
        - Only for whoever writes the file.
        -->
        # What’s New
        Every Inkpluck release, newest first.

        ## 1.0.1 · Build 31 · 18 December 2026

        - Large screenshots open **faster**.
        * See [the release](https://example.com/notes).
        First line of a paragraph
        second line keeps its own line.

        ---


        ## 1.0.0
        ### Fixed
        - First release.
        """
        let blocks = Changelog.blocks(from: markdown)
        try check(blocks == [
            .header(title: "What’s New", subtitle: "Every Inkpluck release, newest first."), .gap,
            .version("1.0.1", note: "Build 31 · 18 December 2026"), .gap,
            .bullet("Large screenshots open **faster**."), .bullet("See [the release](https://example.com/notes)."),
            .line("First line of a paragraph"), .line("second line keeps its own line."),
            .divider,
            .version("1.0.0", note: ""), .heading("Fixed"), .bullet("First release."),
        ], "Changelogs read the title and subtitle, version notes, bullets, lines and dividers, and skip comments")
        try check(Changelog.blocks(from: "## 1.0.0\n- First release.") == [.version("1.0.0", note: ""), .bullet("First release.")],
                  "A file without a # heading has no header")
        try check(Changelog.blocks(from: "# What’s New\n- Not a subtitle\n# Later\nA line") ==
                  [.header(title: "What’s New", subtitle: ""), .bullet("Not a subtitle"), .heading("Later"), .line("A line")],
                  "Only a plain line right under the first # heading is its subtitle, and a later # heading is a heading")
        try check(Changelog.blocks(from: "# What’s New\n\nA paragraph") ==
                  [.header(title: "What’s New", subtitle: ""), .gap, .line("A paragraph")],
                  "A line after a blank line is not the subtitle")
        try check(Changelog.blocks(from: "## 2.0.0 — Build 40\n-not a bullet\n***\n\n\n") ==
                  [.version("2.0.0", note: "Build 40"), .line("-not a bullet"), .divider],
                  "A dash without a space stays text, and blank lines after the last divider are dropped")
        try check(Changelog.blocks(from: "<!-- an unfinished comment\n## 1.0.0") == [],
                  "An unfinished comment hides the rest of the file rather than showing it")
    }

    private static func checkRepositoryFile() throws {
        let text = try String(contentsOfFile: "CHANGELOG.md", encoding: .utf8)
        let blocks = Changelog.blocks(from: text)
        guard case .header(let title, let subtitle)? = blocks.first else {
            throw CheckFailure("CHANGELOG.md does not start with a # heading.")
        }
        try check(!title.isEmpty && !subtitle.isEmpty, "CHANGELOG.md starts with a title and a subtitle")
        guard let newest = blocks.first(where: { if case .version = $0 { true } else { false } }),
              case .version(let version, _) = newest else { throw CheckFailure("CHANGELOG.md has no version heading.") }
        let bullets = blocks.drop(while: { $0 != newest }).dropFirst().prefix { if case .version = $0 { false } else { true } }
            .filter { if case .bullet = $0 { true } else { false } }
        try check(!version.isEmpty && !bullets.isEmpty, "CHANGELOG.md starts with a version that has bullet points")
        try check(!text.contains("<!--") || text.contains("-->"), "Every comment in CHANGELOG.md is closed")
    }

    private static let sample = """
    # What’s New
    Every Inkpluck release, newest first.

    ## 1.0.1 · Build 31 · 18 Dec 2026

    - Large screenshots open faster.
    - A drag across a table no longer misses its last cell.
    - The update window shows what's new before you install.

    ---

    ## 1.0.0 · Build 30 · 12 Dec 2026 · First release

    - Keeps every image you copy, up to your history limit.
    - Select, drag and copy text right on the image.
    - Copy tables as cells, and open links with a click.
    - Search the text of every saved image.
    """

    /// Draws the window from CHANGELOG.md and from a sample with two versions. With CHANGELOG_RENDERS set to a folder,
    /// saves each drawing there as a PNG, to compare with the design.
    private static func checkWindow() async throws {
        let folder = ProcessInfo.processInfo.environment["CHANGELOG_RENDERS"].map { URL(fileURLWithPath: $0) }
        if let folder { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        // The app's own icon, as the app shows it beside the title.
        let icon = NSApp.applicationIconImage
        defer { NSApp.applicationIconImage = icon }
        NSApp.applicationIconImage = NSImage(contentsOfFile: "Assets.xcassets/AppIcon.appiconset/Inkpluck-512@2x.png")
        let file = try String(contentsOfFile: "CHANGELOG.md", encoding: .utf8)
        for dark in [false, true] {
            let mode = dark ? "dark" : "light"
            let rep = try await render(file, dark: dark, height: 620)
            try folder.map { try save(rep, to: $0.appendingPathComponent("changelogs-\(mode).png")) }
            // The title's dark or light letters must show on the window colour, beside the icon.
            var inked = 0
            for x in stride(from: 90, to: 300, by: 3) {
                for y in stride(from: 6, to: 34, by: 2) {
                    guard let color = rep.colorAt(x: x * 2, y: y * 2)?.usingColorSpace(.deviceGray) else { continue }
                    if dark ? color.whiteComponent > 0.6 : color.whiteComponent < 0.4 { inked += 1 }
                }
            }
            try check(inked > 20, "Changelogs draw their title in \(mode) mode")

            let sampleRep = try await render(sample, dark: dark, height: 320)
            try folder.map { try save(sampleRep, to: $0.appendingPathComponent("changelogs-sample-\(mode).png")) }
            // The bitmap's own sRGB values. Its colours come back tagged as generic RGB, which a conversion would shift.
            func pixel(_ x: Int, _ y: Int) -> [Int] {
                var value = [Int](repeating: 0, count: 4)
                sampleRep.getPixel(&value, atX: x, y: y)
                return Array(value.prefix(3))
            }
            func matches(_ color: [Int], _ expected: [Int]) -> Bool {
                color.count == 3 && zip(color, expected).allSatisfy { abs($0 - $1) <= 1 }
            }
            // White in light mode and #262626 in dark; the line between versions #e5e5ea, or white at 14% on #262626.
            try check(matches(pixel(sampleRep.pixelsWide - 4, sampleRep.pixelsHigh - 4), dark ? [38, 38, 38] : [255, 255, 255]),
                      "The Changelogs background is the design's in \(mode) mode")
            let divider = dark ? [69, 69, 69] : [229, 229, 234]
            try check((0..<sampleRep.pixelsHigh).contains { matches(pixel(sampleRep.pixelsWide / 2, $0), divider) },
                      "The line between versions is the design's colour in \(mode) mode")
        }
    }

    private static func checkAccessibility() async throws {
        let window = PanelWindow(ChangelogView(blocks: Changelog.blocks(from: sample)), width: 560)
        defer { window.close() }
        try await ReadingChecks.settle(0.1)
        window.host.layoutSubtreeIfNeeded()
        func elements(in parent: AnyObject) -> [AnyObject] {
            [parent] + (parent.accessibilityChildren?() ?? []).flatMap { elements(in: $0 as AnyObject) }
        }
        let texts = elements(in: window.host).compactMap { element -> String? in
            let value: String? = element.accessibilityValue?()
            return value
        }
        try check(texts.contains("What’s New") && texts.contains("Every Inkpluck release, newest first."),
                  "The window shows the title and subtitle, also to VoiceOver")
    }

    /// The window's contents at twice their size, as on a Retina screen, in sRGB.
    private static func render(_ markdown: String, dark: Bool, height: CGFloat) async throws -> NSBitmapImageRep {
        let host = NSHostingView(rootView: ChangelogView(blocks: Changelog.blocks(from: markdown)))
        let window = NSPanel(contentRect: CGRect(x: -20000, y: -20000, width: 560, height: height),
                             styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = host
        window.orderBack(nil)
        defer { window.orderOut(nil) }
        try await Task.sleep(for: .milliseconds(150))
        host.layoutSubtreeIfNeeded()
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(host.bounds.width) * 2,
                                         pixelsHigh: Int(host.bounds.height) * 2, bitsPerSample: 8, samplesPerPixel: 4,
                                         hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0,
                                         bitsPerPixel: 0)?.retagging(with: .sRGB) else {
            throw CheckFailure("No bitmap for Changelogs.")
        }
        rep.size = host.bounds.size
        host.cacheDisplay(in: host.bounds, to: rep)
        return rep
    }

    private static func save(_ rep: NSBitmapImageRep, to url: URL) throws {
        guard let png = rep.representation(using: .png, properties: [:]) else { throw CheckFailure("No PNG for Changelogs.") }
        try png.write(to: url)
    }
}
