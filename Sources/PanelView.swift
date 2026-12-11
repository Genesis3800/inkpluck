import Accessibility
import AppKit
import SwiftUI

struct PanelView: View {
    let model: PanelModel
    var updates: (any UpdateChecking)?
    var openSettings: (SettingsPane) -> Void = { _ in }
    var openAbout: () -> Void = {}
    @Environment(\.dismiss) private var dismiss
    @State private var panelOpen = false
    @State private var zoom = CanvasZoom()
    @State private var screenSize = NSScreen.main?.visibleFrame.size ?? CGSize(width: 1024, height: 768)
    @FocusState private var searching: Bool
    @State private var previewFocused = false
    @State private var historyAction: HistorySidebarAction?

    var body: some View {
        let width = min(model.hasHistory ? 892 : 710, screenSize.width - 16)
        let height = min(582, screenSize.height - 24)
        let useStrip = model.hasHistory && width < 580
        let layout = useStrip ? AnyLayout(VStackLayout(spacing: 0)) : AnyLayout(HStackLayout(spacing: 0))
        layout {
            if model.hasHistory {
                HistorySidebar(model: model, horizontal: useStrip, searching: $searching, action: $historyAction,
                               manageHistory: { showSettings(.storage) })
                    .frame(width: useStrip ? nil : 166)
                Divider()
            }
            VStack(spacing: 0) {
                PanelToolbar(model: model, zoom: zoom, updates: updates,
                             openSettings: { showSettings(.general) }, openAbout: {
                                 dismiss()
                                 openAbout()
                             })
                Divider()
                if let updates, updates.didJustUpdate {
                    HStack {
                        Label("Inkpluck was updated.", systemImage: "checkmark.circle")
                        Spacer()
                        Button("Back to Editor", action: updates.acknowledgeUpdate)
                            .buttonStyle(.link)
                    }
                    .font(.callout)
                    .padding(.horizontal, 14).padding(.vertical, 6)
                }
                PanelContent(model: model, zoom: zoom)
                Divider()
                CopyFooter(model: model, previewFocused: $previewFocused, searching: searching)
            }
        }
        .frame(width: width, height: height, alignment: .topLeading)
        .background(PanelPalette.window)
        .background {
            PanelVisibility(changed: setOpen, openSettings: { showSettings(.general) }, copyTableAtCaret: {
                guard previewFocused, model.canCopyTable else { return false }
                model.copyTable()
                return true
            })
                .allowsHitTesting(false).accessibilityHidden(true)
        }
        .onDisappear { setOpen(false) }
    }

    private func showSettings(_ pane: SettingsPane) {
        dismiss()
        openSettings(pane)
    }

    private func setOpen(_ open: Bool) {
        guard open != panelOpen else { return }
        panelOpen = open
        if open {
            if let screen = NSApp.keyWindow?.screen ??
                NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) {
                screenSize = screen.visibleFrame.size
            }
            model.opened()
        } else {
            searching = false
            historyAction = nil
            model.dismissed()
        }
    }
}

private struct PanelToolbar: View {
    let model: PanelModel
    let zoom: CanvasZoom
    let updates: (any UpdateChecking)?
    @Environment(\.dismiss) private var dismiss
    let openSettings: () -> Void
    let openAbout: () -> Void
    @State private var presentedOffer: UpdateOffer?
    @State private var showingSourceNotice = false

    private var appIcon: some View {
        Image(nsImage: NSApplication.shared.applicationIconImage)
            .resizable().interpolation(.high)
            .frame(width: 26, height: 26)
    }

    var body: some View {
        HStack(spacing: 8) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    appIcon.accessibilityHidden(true)
                    Text("Inkpluck").font(.headline)
                }
                .fixedSize()
                appIcon.accessibilityLabel("Inkpluck")
            }
            .layoutPriority(-1)
            Spacer(minLength: 4)
            // These stay in place during every load, greyed out until they can be used, so nothing moves.
            if model.result != nil || model.loadProgress != nil {
                ZStack {
                    if let load = model.loadProgress { ProgressRing(load: load) }
                }
                .frame(width: ProgressRing.diameter, height: ProgressRing.diameter)
                if !model.showsTranscript {
                    CanvasZoomControls(zoom: zoom)
                        .disabled(model.result == nil)
                }
                Button(model.showsTranscript ? "Show Image" : "Show Transcript") {
                    model.changeMode(model.mode == .transcript ? .verify : .transcript)
                }
                .fixedSize()
                .disabled(!model.showsTranscript && !model.canCopyAll)
                .accessibilityIdentifier("toggleTranscript")
            }
            if let updates, let offer = presentedOffer ?? updates.availableUpdate {
                Button { presentedOffer = offer } label: {
                    Label("Update available", systemImage: "arrow.down.circle")
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.plain)
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(.tint)
                .help("Inkpluck \(offer.displayVersion) is available")
                .popover(item: $presentedOffer, arrowEdge: .bottom) { displayedOffer in
                    VStack(alignment: .leading, spacing: 12) {
                        HStack(spacing: 10) {
                            Image(nsImage: NSApplication.shared.applicationIconImage)
                                .resizable().frame(width: 36, height: 36).accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Inkpluck \(displayedOffer.displayVersion) is available").font(.headline)
                                if let current = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String {
                                    Text("You’re using \(current).").font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                        Text("Your current edit will be saved before Inkpluck relaunches.")
                            .fixedSize(horizontal: false, vertical: true)
                        HStack {
                            Spacer()
                            Button("Later") { presentedOffer = nil }
                                .keyboardShortcut(.cancelAction)
                            Button("Install and Relaunch") {
                                presentedOffer = nil
                                dismiss()
                                updates.installOfferedUpdate(build: displayedOffer.build)
                            }
                            .buttonStyle(.borderedProminent)
                        }
                    }
                    .controlSize(.regular)
                    .padding(16).frame(width: 300)
                    .background(PanelPalette.window)
                }
            }
            Menu {
                Button("Check for Updates…") {
                    if let updates {
                        dismiss()
                        updates.check()
                    } else {
                        showingSourceNotice = true
                    }
                }
                .disabled(updates?.canCheck == false && updates?.availableUpdate == nil)
                Button("Settings…", action: openSettings)
                    .keyboardShortcut(",", modifiers: .command)
                Button("About", action: openAbout)
                Divider()
                Button("Quit") { NSApp.terminate(nil) }
                    .keyboardShortcut("q")
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel("More options")
            .help("More options")
        }
        .controlSize(.small)
        .padding(.horizontal, 14)
        .frame(height: 46)
        .alert("This build is updated from source", isPresented: $showingSourceNotice) {
            Button("OK") { }
        } message: {
            Text("To update this copy of Inkpluck, pull the latest code from GitHub and rebuild the app.")
        }
    }
}

private struct CanvasZoomControls: View {
    let zoom: CanvasZoom

    var body: some View {
        ControlGroup {
            Button(action: zoom.zoomOut) { Image(systemName: "minus") }
                .accessibilityLabel("Zoom out").accessibilityIdentifier("zoomOut")
                .help("Zoom out").keyboardShortcut("-", modifiers: .command)
            Button(action: zoom.actualSize) {
                // A fixed width keeps the buttons in place when the number gains or loses a digit.
                Text(verbatim: "\(zoom.percent)%").monospacedDigit().frame(minWidth: 38)
            }
            .accessibilityLabel("Actual size, current zoom \(zoom.percent) percent").accessibilityIdentifier("actualSize")
            .help("Actual size (100%)")
            Button(action: zoom.zoomIn) { Image(systemName: "plus") }
                .accessibilityLabel("Zoom in").accessibilityIdentifier("zoomIn")
                .help("Zoom in").keyboardShortcut("=", modifiers: .command)
        }
        Button("Fit", action: zoom.fit)
            .accessibilityIdentifier("fitImage").help("Fit the whole image in the panel")
    }
}

// MenuBarExtra doesn't expose presentation state. A temporary focus change
// (such as opening More options) should not cancel recognition.
private struct PanelVisibility: NSViewRepresentable {
    let changed: (Bool) -> Void
    let openSettings: () -> Void
    let copyTableAtCaret: () -> Bool

    final class Probe: NSView {
        var changed: ((Bool) -> Void)?
        var openSettings: (() -> Void)?
        var copyTableAtCaret: (() -> Bool)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            removeWindowObservers()
            guard changed != nil else { return }
            if let window {
                let center = NotificationCenter.default
                center.addObserver(self, selector: #selector(visibilityChanged(_:)), name: NSWindow.didChangeOcclusionStateNotification, object: window)
                center.addObserver(self, selector: #selector(closing(_:)), name: NSWindow.willCloseNotification, object: window)
            }
            Task { @MainActor [weak self] in self?.refresh() }
        }

        func removeWindowObservers() {
            let center = NotificationCenter.default
            center.removeObserver(self, name: NSWindow.didChangeOcclusionStateNotification, object: nil)
            center.removeObserver(self, name: NSWindow.willCloseNotification, object: nil)
        }

        private func refresh() { changed?(window?.isVisible == true) }
        @objc private func visibilityChanged(_ note: Notification) { refresh() }
        @objc private func closing(_ note: Notification) { changed?(false) }

        // A menu-bar-only app can have no Edit menu to route a focused field's shortcuts.
        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            guard event.modifierFlags.intersection([.command, .option, .shift, .control]) == .command else {
                return super.performKeyEquivalent(with: event)
            }
            if event.charactersIgnoringModifiers == ",", let openSettings {
                openSettings()
                return true
            }
            guard let editor = window?.firstResponder as? NSTextView, editor.isEditable else {
                return super.performKeyEquivalent(with: event)
            }
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "c":
                if editor.selectedRange().length == 0 && copyTableAtCaret?() == true { return true }
                editor.copy(nil)
            case "v": editor.paste(nil)
            case "x": editor.cut(nil)
            case "a": editor.selectAll(nil)
            default: return super.performKeyEquivalent(with: event)
            }
            return true
        }
    }

    func makeNSView(context: Context) -> Probe {
        let probe = Probe()
        probe.changed = changed
        probe.openSettings = openSettings
        probe.copyTableAtCaret = copyTableAtCaret
        return probe
    }

    func updateNSView(_ probe: Probe, context: Context) {
        probe.changed = changed
        probe.openSettings = openSettings
        probe.copyTableAtCaret = copyTableAtCaret
    }

    static func dismantleNSView(_ probe: Probe, coordinator: ()) {
        probe.changed = nil
        probe.openSettings = nil
        probe.copyTableAtCaret = nil
        probe.removeWindowObservers()
    }
}

private struct PanelContent: View {
    let model: PanelModel
    let zoom: CanvasZoom

    var body: some View {
        Group {
            // The previous image stays until the new picture is decoded, and then everything switches at once. So what the
            // panel shows is the same in both phases.
            switch model.phase {
            case .idle, .reading:
                if let result = model.result {
                    if model.showsTranscript {
                        ReadableTranscript(text: result.analysis.transcript, restoredRanges: model.nativeRanges,
                                           copySelection: { model.copy(all: false) }) { text, ranges in
                            model.selectNative(text, ranges: ranges, image: result.image, mode: .transcript)
                        }
                        .id(ObjectIdentifier(result.image))
                    } else {
                        SelectionCanvas(image: result.image, fragmentMap: result.fragmentMap,
                                        fragments: model.fragments,
                                        beginTextInteraction: {
                                            guard model.result?.image === result.image else { return }
                                            model.beginTextInteraction()
                                        },
                                        commitFragment: { span, additive in
                                            guard model.result?.image === result.image else { return }
                                            model.commitFragment(span, additive: additive)
                                        },
                                        removeFragment: model.removeFragment,
                                        copyFragments: { model.copy(all: false) },
                                        unmappedAddition: model.reportUnmappedAddition,
                                        unlocatedText: model.reportUnlocatedText,
                                        cellSelection: model.isSelectingCells ? CanvasCellSelection(tables: model.tables,
                                            tableID: model.tableSelection?.tableID, rows: model.tableSelection?.rows ?? [],
                                            columns: model.selectedColumnRange,
                                            commit: { table, rows, columns, additive in
                                                guard model.result?.image === result.image else { return }
                                                model.commitCells(tableID: table, rows: rows, columns: columns, additive: additive)
                                            },
                                            resize: { table, original, rows, columns in
                                                guard model.result?.image === result.image else { return }
                                                model.resizeCells(tableID: table, replacingRows: original, rows: rows, columns: columns)
                                            }) : nil,
                                        links: model.links,
                                        copyLink: { model.result?.image === result.image && model.copyLink($0) },
                                        openLink: { model.result?.image === result.image && model.openLink($0) },
                                        pixelsPerPoint: result.pixelsPerPoint, zoom: zoom)
                    }
                } else if model.loadProgress != nil {
                    // The first image is still being decoded. Leave the area empty meanwhile.
                    Color.clear
                } else {
                    VStack(spacing: 7) {
                        Image(systemName: "photo.on.rectangle").font(.title).foregroundStyle(PanelPalette.secondaryText)
                        Text("No image selected").font(.headline)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(PanelPalette.canvas)
        .clipShape(RoundedRectangle(cornerRadius: 7))
        .overlay { RoundedRectangle(cornerRadius: 7).strokeBorder(.separator).allowsHitTesting(false) }
        .padding(10)
    }
}

struct CopyFooter: View {
    let model: PanelModel
    @Binding var previewFocused: Bool
    var searching = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Copy Preview").font(.headline)
                Spacer()
                if model.isSelectingCells, model.canCopyTable {
                    Toggle("Include headers", isOn: Binding(get: { model.includesTableHeaders },
                                                           set: model.setIncludesTableHeaders))
                        .toggleStyle(.checkbox)
                        .accessibilityIdentifier("includeTableHeaders")
                }
                if model.mode == .verify && !model.tables.isEmpty {
                    TableModeControl(model: model)
                }
                if !model.isSelectingCells, model.canUndoClearFragments && !model.hasSelection {
                    Button("Undo", action: model.undoClearFragments)
                        .accessibilityIdentifier("undoClearFragments")
                        .help("Restore the cleared selections and your edited preview (⌘Z)")
                } else if !model.isSelectingCells {
                    Button("Clear All", action: model.clearAllFragments)
                        .disabled(!model.hasSelection)
                        .accessibilityIdentifier("clearAllFragments")
                        .help("Clear the selections on this image")
                }
            }
            .buttonStyle(.borderless)
            if model.isSelectingCells {
                TableCopyPreview(model: model, focused: $previewFocused)
            } else {
                CopyPreviewField(model: model, focused: $previewFocused)
            }
            HStack(spacing: 8) {
                HStack(spacing: 8) {
                    if model.isSelectingCells {
                        TableRangeButton(model: model)
                    } else if model.canUndoJoinedLines {
                        Button("Undo", action: model.undoJoinedLines)
                            .accessibilityIdentifier("undoJoinWrappedLines")
                            .help("Restore the original line breaks (⌘Z)")
                    } else if model.canJoinWrappedLines {
                        Button("Join Wrapped Lines", action: model.joinWrappedLines)
                            .accessibilityIdentifier("joinWrappedLines")
                            .help("Join wrapped text and preserve separate paragraphs")
                    } else if model.footerNotice == nil {
                        SelectionStatus(model: model)
                            .font(.caption).foregroundStyle(PanelPalette.secondaryText)
                    }
                    if let notice = model.footerNotice {
                        Text(verbatim: notice)
                            .font(.caption).foregroundStyle(PanelPalette.secondaryText)
                            .lineLimit(2).help(notice)
                            .accessibilityIdentifier("copyFooterNotice")
                    }
                    Spacer(minLength: 0)
                }
                if model.isSelectingCells {
                    Button(action: model.copyTable) {
                        Label("Copy Table", systemImage: "doc.on.doc")
                    }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("copyTable")
                    .disabled(!model.canCopyTable)
                    .keyboardShortcut(searching || previewFocused ? nil : KeyboardShortcut("c", modifiers: .command))
                } else {
                    Button("Copy All") { model.copy(all: true) }
                        .disabled(!model.canCopyAll)
                        .help("Copy the entire original transcript")
                    Button { model.copy(all: false) } label: {
                        Label("Copy Selection", systemImage: "doc.on.doc")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!model.canCopySelection)
                }
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 9)
        .onChange(of: model.isSelectingCells) { previewFocused = false }
        .onChange(of: model.footerNotice) { _, notice in
            if let notice { AccessibilityNotification.Announcement(notice).post() }
        }
    }
}

private struct SelectionStatus: View {
    let model: PanelModel

    var body: some View {
        // While the ring runs, no status takes the place of the old loading messages.
        if let result = model.result, model.mode == .verify, case .idle = model.phase, !model.isPreparingImage {
            if !model.canCopyAll {
                // Only an image that was really read has no text.
                if !result.awaitingText && !result.readFailed { Text("No text found") }
            } else if result.fragmentMap == nil || (model.fragments.isEmpty && model.hasSelection) {
                Text("Use Show Transcript to select text")
            } else {
                Text("⌘-drag to add")
                    .accessibilityLabel("Drag to select letters. Command-drag to add to your selection.")
            }
        }
    }
}

private struct ReadableTranscript: NSViewRepresentable {
    let text: String
    let restoredRanges: [NSRange]
    let copySelection: () -> Void
    let selectionChanged: (String, [NSRange]) -> Void

    final class Coordinator: NSObject, NSTextViewDelegate {
        var changed: (String, [NSRange]) -> Void
        init(_ changed: @escaping (String, [NSRange]) -> Void) { self.changed = changed }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard let view = notification.object as? NSTextView else { return }
            let string = view.string as NSString
            let ranges = view.selectedRanges.map(\.rangeValue).filter { $0.length > 0 }
            changed(ranges.map(string.substring(with:)).joined(), ranges)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(selectionChanged) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = TranscriptTextView.scrollableTextView()
        if let view = scroll.documentView as? TranscriptTextView {
            view.copySelection = copySelection
            view.isEditable = false
            view.isRichText = false
            // Writing Tools can send text off the Mac. Everything here stays on it.
            view.writingToolsBehavior = .none
            view.font = .preferredFont(forTextStyle: .body)
            view.textContainerInset = NSSize(width: 6, height: 6)
            view.setAccessibilityLabel("Extracted text")
            setTextAndSelection(in: view)
            view.delegate = context.coordinator
        }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.changed = selectionChanged
        guard let view = scroll.documentView as? TranscriptTextView else { return }
        view.copySelection = copySelection
        let ranges = view.selectedRanges.map(\.rangeValue).filter { $0.length > 0 }
        guard view.string != text || ranges != restoredRanges else { return }
        // A restored selection must not be reported as a new edit.
        view.delegate = nil
        setTextAndSelection(in: view)
        view.delegate = context.coordinator
    }

    private func setTextAndSelection(in view: NSTextView) {
        if view.string != text { view.string = text }
        let ranges = validSelectionRanges(restoredRanges, in: text)
        if let first = ranges.first {
            view.selectedRanges = ranges.map(NSValue.init(range:))
            view.scrollRangeToVisible(first)
        } else {
            view.setSelectedRange(NSRange(location: 0, length: 0))
        }
    }

    static func dismantleNSView(_ scroll: NSScrollView, coordinator: Coordinator) {
        guard let view = scroll.documentView as? TranscriptTextView else { return }
        view.delegate = nil
        view.copySelection = nil
    }
}

private final class TranscriptTextView: NSTextView {
    var copySelection: (() -> Void)?

    override func copy(_ sender: Any?) { copySelection?() }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self,
              event.modifierFlags.intersection([.command, .option, .shift, .control]) == .command,
              event.charactersIgnoringModifiers?.lowercased() == "c" else {
            return super.performKeyEquivalent(with: event)
        }
        copy(nil)
        return true
    }
}
