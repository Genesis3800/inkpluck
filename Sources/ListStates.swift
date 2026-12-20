import Accessibility
import SwiftUI

/// Pause on the left, and the menu on the right. Pause asks how long every time, and while nothing is saved the whole bar
/// says so.
struct BottomBar: View {
    let model: ClipboardModel
    let actions: WindowActions

    var body: some View {
        HStack(spacing: 4) {
            if model.isPaused {
                Image(systemName: "pause.fill").font(.system(size: 11)).frame(width: 15).accessibilityHidden(true)
                // With an update waiting as well, the words have a little less room.
                Text(verbatim: model.reader.pauseText).fontWeight(.semibold).lineLimit(1).minimumScaleFactor(0.8)
                Spacer(minLength: 0)
                Button { model.setPaused(false) } label: {
                    Text("Resume").font(.system(size: 12, weight: .medium)).foregroundStyle(Glass.ink)
                        .padding(.horizontal, 11).frame(height: 26)
                        .background(Glass.segment, in: Capsule()).contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .disabled(model.reader.isChangingHistory)
            } else {
                // A menu without an action of its own, so that a click always asks first. The Mac draws and places it.
                Menu { PauseLengths(model: model) } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "pause.fill").font(.system(size: 11)).frame(width: 15)
                        Text("Pause")
                        Image(systemName: "chevron.down").font(.system(size: 8, weight: .bold)).foregroundStyle(.secondary)
                    }
                }
                .menuStyle(.button)
                .buttonStyle(PanelButtonStyle(kind: .quiet, small: true))
                .menuIndicator(.hidden)
                .fixedSize()
                .help("Pause saving copies")
                .disabled(!model.reader.historySettingsReady || model.reader.historyNeedsRepair || model.reader.isChangingHistory)
                Spacer(minLength: 0)
            }
            if let updates = actions.updates, let version = updates.availableUpdate {
                // Sparkle's window for the update it found, with its notes, Skip, Remind Me Later and Install.
                SymbolButton(symbol: "arrow.down.circle", name: "Inkpluck \(version) is available", symbolSize: 16) {
                    model.closeWindow()
                    updates.check()
                }
                .foregroundStyle(Glass.accentInk)
            }
            MoreMenu(model: model, actions: actions)
        }
        .foregroundStyle(model.isPaused ? Glass.paused : Glass.ink)
        .padding(.leading, 10).padding(.trailing, 8)
        .frame(height: PanelMetrics.barHeight)
        .background(model.isPaused ? AnyShapeStyle(Glass.pausedBack) : AnyShapeStyle(.clear))
        .overlay(alignment: .top) { if !model.isPaused { GlassLine() } }
    }
}

/// How long a pause lasts. Nothing is ticked, as nothing is remembered from the last pause. The one that never ends by
/// itself stands a little apart.
struct PauseLengths: View {
    let model: ClipboardModel

    var body: some View {
        Button("For 15 Minutes") { model.setPaused(true, for: 15) }
        Button("For 1 Hour") { model.setPaused(true, for: 60) }
        Divider()
        Button("Until I Resume") { model.setPaused(true) }
    }
}

struct MoreMenu: View {
    let model: ClipboardModel
    let actions: WindowActions
    @State private var showingSourceNotice = false

    var body: some View {
        SymbolMenu(symbol: "ellipsis", name: "Settings, updates and more") { commands }
            .alert("This build is updated from source", isPresented: $showingSourceNotice) {
                Button("OK") { }
            } message: {
                Text("To update this copy of Inkpluck, pull the latest code from GitHub and rebuild the app.")
            }
    }

    @ViewBuilder var commands: some View {
        Button("Check for Updates…") {
            if let updates = actions.updates {
                model.closeWindow()
                updates.check()
            } else {
                showingSourceNotice = true
            }
        }
        .disabled(actions.updates?.canCheck == false)
        Button("Settings…") { actions.openSettings(.general) }.keyboardShortcut(",", modifiers: .command)
        Button("Changelogs", action: actions.openChangelogs)
        Button("About", action: actions.openAbout)
        Divider()
        Button("Quit") { NSApp.terminate(nil) }.keyboardShortcut("q")
    }
}

/// Lines above the bottom bar: what keeps copies from being saved, and that Inkpluck was updated.
struct ListNotices: View {
    let model: ClipboardModel
    let actions: WindowActions

    var body: some View {
        VStack(spacing: 0) {
            if let notice = model.reader.historyNotice, !(model.isEmpty && model.reader.historyNeedsRepair) {
                line(notice, opensStorage: model.reader.historyNeedsRepair || model.reader.needsHistoryTrim)
            }
            if let notice = model.clips.notice { line(notice) }
            // The first launch after 1.0.0 makes the rows' small pictures. With hundreds of pictures that takes seconds, in
            // which the list would look as if everything were gone.
            if !model.reader.historySettingsReady, model.reader.historyNotice == nil, !model.isBlocked {
                line("Getting your pictures ready…")
            }
            if model.isBlocked, !model.isEmpty {
                NoticeLine(text: "Inkpluck can’t see what you copy", button: "Open Clipboard Settings",
                           open: model.reader.requestHistoryAccess)
            }
            if let updates = actions.updates, updates.didJustUpdate {
                UpdatedNotice(close: updates.acknowledgeUpdate, openChangelogs: actions.openChangelogs)
                    .lineLimit(1).minimumScaleFactor(0.8)
                    .overlay(alignment: .top) { GlassLine() }
            }
        }
        .onChange(of: model.reader.historyNotice) { _, notice in
            if let notice { AccessibilityNotification.Announcement(notice).post() }
        }
    }

    private func line(_ notice: String, opensStorage: Bool = false) -> some View {
        NoticeLine(text: notice, open: opensStorage ? { actions.openSettings(.storage) } : nil)
    }
}

/// After an update: one line with a link to the Changelogs and a button that closes it.
struct UpdatedNotice: View {
    var version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
    let close: () -> Void
    let openChangelogs: () -> Void

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "checkmark.circle")
                .foregroundStyle(PanelPalette.success)
                .accessibilityHidden(true)
            Text(version.map { "Inkpluck was updated to \($0)." } ?? "Inkpluck was updated.")
                .layoutPriority(1)
            Button("See Changelogs", action: openChangelogs)
                .buttonStyle(.plain)
                .foregroundStyle(Glass.accentInk)
                .fixedSize()
                .frame(maxWidth: .infinity, alignment: .leading)
            Button(action: close) {
                Image(systemName: "xmark.circle")
                    .foregroundStyle(PanelPalette.dismiss)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Close")
            .accessibilityLabel("Close")
        }
        .font(.callout)
        .padding(.leading, 14).padding(.trailing, 8).padding(.vertical, 4)
    }
}

private struct NoticeLine: View {
    let text: String
    var button = "Open Settings"
    let open: (() -> Void)?

    var body: some View {
        HStack(spacing: 8) {
            Text(verbatim: text).font(.system(size: 12)).lineLimit(3).fixedSize(horizontal: false, vertical: true).help(text)
            Spacer(minLength: 0)
            if let open { Button(button, action: open).buttonStyle(PanelButtonStyle(small: true)) }
        }
        .padding(.leading, 18).padding(.trailing, 8).padding(.vertical, 8)
        .overlay(alignment: .top) { GlassLine() }
    }
}

/// Offers the deleted item back, in the list's opposite colours.
struct UndoLine: View {
    let undo: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack {
            Text("Deleted")
            Spacer(minLength: 0)
            Button("Undo", action: undo).buttonStyle(PanelButtonStyle(kind: .quiet, small: true))
        }
        .foregroundStyle(Glass.ink)
        .environment(\.colorScheme, colorScheme == .dark ? .light : .dark)
        .padding(.leading, 16).padding(.trailing, 6)
        .frame(height: 38)
        .background(Glass.ink, in: Capsule())
    }
}

/// The list without anything in it: the first time, or when something keeps Inkpluck from saving copies.
struct EmptyList: View {
    let model: ClipboardModel
    let actions: WindowActions

    var body: some View {
        if model.reader.historyNeedsRepair {
            ListPage(title: "History unavailable", text: model.reader.historyNotice ?? "", symbol: "lock") {
                Button("Open Settings") { actions.openSettings(.storage) }.buttonStyle(PanelButtonStyle(kind: .main))
            }
        } else if model.isBlocked {
            ListPage(title: "Inkpluck can’t see what you copy",
                     text: "Find Paste from Other Apps, and choose Allow for Inkpluck.", symbol: "lock") {
                Button("Open Clipboard Settings", action: model.reader.requestHistoryAccess)
                    .buttonStyle(PanelButtonStyle(kind: .main))
            }
        } else if model.reader.historySettingsReady, model.clips.isReady {
            ListPage(title: "Nothing copied yet",
                     text: model.isPaused ? "Choose Resume below to save what you copy." : "Copy anything and it shows up here. "
                         + "To copy part of your screen, hold Control, Shift and Command, then press 4.", showsBird: true)
        } else {
            // The saved copies are still being read.
            Color.clear
        }
    }
}

struct NoMatches: View {
    let model: ClipboardModel

    var body: some View {
        let status = SearchStatus.text(of: model.reader.historySearch)
        let query = model.query.trimmingCharacters(in: .whitespacesAndNewlines)
        if model.filter != .all {
            ListPage(title: model.filter == .images ? "No images match “\(query)”" : "No text matches “\(query)”",
                     status: status) {
                Button("Search Everything") { model.filter = .all }.buttonStyle(PanelButtonStyle())
            }
        } else {
            ListPage(title: "No matches for “\(query)”",
                     text: "Search looks through your text, file names and the words in your pictures.", status: status)
        }
    }
}

/// Says quietly when pictures are missing from the results because their text hasn't been read yet, or couldn't be.
struct SearchStatus: View {
    let text: String

    var body: some View {
        Text(verbatim: text).font(.system(size: 12)).foregroundStyle(Glass.quietInk).frame(maxWidth: .infinity)
    }

    @MainActor
    static func text(of search: HistorySearch?) -> String? {
        guard let search else { return nil }
        if let issue = search.errorMessage { return issue }
        if search.indexedCount + search.failedCount < search.totalCount {
            return "Reading your pictures, \(search.indexedCount) of \(search.totalCount) done…"
        }
        switch search.failedCount {
        case 0: return nil
        case 1: return "1 picture couldn’t be read"
        default: return "\(search.failedCount) pictures couldn’t be read"
        }
    }
}

/// A title with a sentence under it, in the middle of the empty list.
private struct ListPage<Actions: View>: View {
    let title: String
    var text: String?
    var symbol: String?
    var showsBird = false
    var status: String?
    @ViewBuilder var actions: Actions

    var body: some View {
        VStack(spacing: 6) {
            if showsBird { PaperBird() }
            if let symbol { Image(systemName: symbol).font(.system(size: 28)).foregroundStyle(Glass.paused) }
            Text(verbatim: title).font(.system(size: 17, weight: .semibold)).lineLimit(3)
                .padding(.top, 6).accessibilityAddTraits(.isHeader)
            if let text { Text(verbatim: text).foregroundStyle(Glass.quietInk) }
            if let status { SearchStatus(text: status) }
            actions.padding(.top, 10)
        }
        .multilineTextAlignment(.center)
        .padding(.horizontal, 28).padding(.bottom, 20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

extension ListPage where Actions == EmptyView {
    init(title: String, text: String? = nil, showsBird: Bool = false, status: String? = nil) {
        self.init(title: title, text: text, showsBird: showsBird, status: status) { EmptyView() }
    }
}

/// The folded bird from the app's icon, without its card. Each fold is a piece of paper that gets darker along a line.
private struct PaperBird: View {
    var body: some View {
        Canvas { context, size in
            context.scaleBy(x: size.width / 1020, y: size.width / 1020)
            func fold(_ path: Path, from light: CGPoint, to dark: CGPoint, _ shades: (UInt32, UInt32)) {
                let gradient = Gradient(colors: [.hex(shades.0), .hex(shades.1)])
                context.fill(path, with: .linearGradient(gradient, startPoint: light, endPoint: dark))
            }
            func paper(_ corners: CGPoint...) -> Path {
                Path { $0.addLines(corners); $0.closeSubpath() }
            }
            func at(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x, y: y) }

            var body = paper(at(315, 972), at(792, 753), at(736, 572))
            body.move(to: at(736, 572))
            body.addCurve(to: at(945, 622), control1: at(810, 520), control2: at(905, 535))
            body.addLine(to: at(1017, 676))
            body.addCurve(to: at(905, 712), control1: at(960, 690), control2: at(935, 692))
            body.addCurve(to: at(680, 905), control1: at(845, 800), control2: at(800, 885))
            body.addLine(to: at(315, 972))
            fold(body, from: at(800, 600), to: at(540, 930), (0xfdeedb, 0xdcb488))
            fold(paper(at(0, 727), at(452, 734), at(315, 972), at(0, 1072), at(232, 852)),
                 from: at(60, 900), to: at(450, 900), (0xfbead3, 0xe6c49a))
            fold(paper(at(452, 734), at(792, 753), at(315, 972)), from: at(470, 750), to: at(560, 900), (0xfcebd4, 0xefd3b0))
            fold(paper(at(362, 512), at(792, 753), at(452, 734)), from: at(440, 740), to: at(550, 610), (0xfae5ca, 0xd3a677))
            fold(paper(at(200, 0), at(667, 367), at(736, 572), at(792, 753), at(362, 512)),
                 from: at(260, 80), to: at(640, 660), (0xfdf0de, 0xf5dcbf))
            context.fill(Path(ellipseIn: CGRect(x: 844, y: 613, width: 46, height: 46)), with: .color(.hex(0x14161d)))
        }
        .frame(width: 88, height: 93)
        .shadow(color: .black.opacity(0.16), radius: 2, y: 2)
        .accessibilityHidden(true)
    }
}
