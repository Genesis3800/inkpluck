import AppKit
import SwiftUI

/// The Changelogs window: every release's notes, newest first, drawn from the CHANGELOG.md built into the app.
struct ChangelogView: View {
    let blocks: [ChangelogBlock]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                if blocks.isEmpty {
                    Text("No changelogs in this build.")
                        .foregroundStyle(PanelPalette.changelogSecondaryText)
                }
                ForEach(Array(Self.spaced(blocks).enumerated()), id: \.offset) { _, row in
                    self.row(row.block).padding(.top, row.space)
                }
            }
            .font(.system(size: 13))
            .foregroundStyle(PanelPalette.changelogText)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 28)
            .padding(.top, 4)
            .padding(.bottom, 26)
        }
        .environment(\.openURL, OpenURLAction { url in
            ["http", "https", "mailto"].contains(url.scheme?.lowercased() ?? "") ? .systemAction : .discarded
        })
        .frame(minWidth: 420, idealWidth: 560, minHeight: 320, idealHeight: 620)
        .background(PanelPalette.window)
    }

    /// The blocks to show, each with the space above it, as in the design: 16 points around the header and the lines
    /// between versions, and 7 under a version, which puts the first bullet where the design's 6-point gap does.
    /// Blank lines only part paragraphs and lists.
    private static func spaced(_ blocks: [ChangelogBlock]) -> [(block: ChangelogBlock, space: CGFloat)] {
        var rows: [(block: ChangelogBlock, space: CGFloat)] = []
        var blank = false
        for block in blocks {
            if block == .gap {
                blank = true
                continue
            }
            let space: CGFloat
            switch (rows.last?.block, block) {
            case (nil, _): space = 0
            case (.header?, _), (.divider?, _), (_, .divider), (_, .header), (_, .version): space = 16
            case (.version?, _): space = 7
            case (_, .heading): space = 10
            case (.heading?, _): space = 4
            default: space = blank ? 8 : 0
            }
            rows.append((block, space))
            blank = false
        }
        return rows
    }

    @ViewBuilder
    private func row(_ block: ChangelogBlock) -> some View {
        switch block {
        case .header(let title, let subtitle):
            HStack(spacing: 14) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable().interpolation(.high)
                    .frame(width: 46, height: 46)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(inline(title))
                        .font(.system(size: 22, weight: .bold))
                        .frame(minHeight: 28)
                        .accessibilityAddTraits(.isHeader)
                    if !subtitle.isEmpty {
                        Text(inline(subtitle))
                            .font(.system(size: 12))
                            .foregroundStyle(PanelPalette.changelogSecondaryText)
                            .frame(minHeight: 16)
                    }
                }
            }
        case .version(let version, let note):
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text(inline(version)).font(.system(size: 15, weight: .bold))
                if !note.isEmpty {
                    Text(inline(note)).font(.system(size: 12)).foregroundStyle(PanelPalette.changelogSecondaryText)
                }
            }
            .frame(minHeight: 20)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
        case .heading(let text):
            Text(inline(text))
                .font(.system(size: 14, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
        case .bullet(let text):
            HStack(alignment: .firstTextBaseline, spacing: 0) {
                // The design's round bullet, 4.5 points wide, centred 4 points above the line's baseline.
                Circle()
                    .frame(width: 4.5, height: 4.5)
                    .alignmentGuide(.firstTextBaseline) { $0[.bottom] + 1.75 }
                    .frame(width: 20)
                    .accessibilityHidden(true)
                paragraph(text)
            }
        case .line(let text):
            paragraph(text)
        case .divider:
            Rectangle().fill(PanelPalette.changelogDivider).frame(height: 1)
        case .gap:
            EmptyView()
        }
    }

    /// 13-point text on 19-point lines.
    private func paragraph(_ text: String) -> some View {
        Text(inline(text))
            .lineSpacing(3)
            .padding(.vertical, 1.5)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// Links, bold, italics and code inside a line. Anything that isn't valid Markdown shows as written.
    private func inline(_ text: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        return (try? AttributedString(markdown: text, options: options)) ?? AttributedString(text)
    }
}

@MainActor
final class ChangelogWindowController {
    private var window: NSWindow?

    func show() {
        let window = window ?? makeWindow()
        self.window = window
        // Built again each time, so the window always shows the notes this build carries.
        window.contentView = NSHostingView(rootView: ChangelogView(blocks: Changelog.blocks(from: Changelog.bundled() ?? "")))
        if window.isMiniaturized { window.deminiaturize(nil) }
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }

    private func makeWindow() -> NSWindow {
        let window = InkpluckWindow(contentRect: CGRect(x: 0, y: 0, width: 560, height: 620),
                                    styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = "Changelogs"
        window.backgroundColor = NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? NSColor(white: 0.15, alpha: 1) : .white
        }
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.center()
        return window
    }
}
