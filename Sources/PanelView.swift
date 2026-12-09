import Accessibility
import AppKit
import SwiftUI

enum PanelInput: Hashable {
    case historySearch
    case fragment(UUID)
}

struct PanelView: View {
    let model: PanelModel
    var openSettings: (SettingsPane) -> Void = { _ in }
    var openFullView: () -> Void = {}
    @Environment(\.dismiss) private var dismiss
    @State private var panelOpen = false
    @State private var screenSize = NSScreen.main?.visibleFrame.size ?? CGSize(width: 1024, height: 768)
    @State private var historyStripHeight: CGFloat = 150
    @FocusState private var editing: PanelInput?

    var body: some View {
        let available = screenSize.width - 16
        let useStrip = model.hasHistory && available < 550
        let sidebarWidth = min(140, max(104, available - 455))
        let reviewWidth = min(454, available - (model.hasHistory && !useStrip ? sidebarWidth + 1 : 0))
        let layout = useStrip ? AnyLayout(VStackLayout(spacing: 0)) : AnyLayout(HStackLayout(spacing: 0))
        layout {
            if model.hasHistory {
                HistorySidebar(model: model, horizontal: useStrip, editing: $editing, manageHistory: { showSettings(.storage) })
                    .frame(width: useStrip ? reviewWidth : sidebarWidth)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                        if useStrip { historyStripHeight = height }
                    }
                Divider()
            }
            ReviewPane(model: model, width: reviewWidth, screenHeight: screenSize.height - (useStrip ? historyStripHeight : 0),
                       editing: $editing, openSettings: { showSettings(.general) },
                       openFullView: {
                           openFullView()
                           dismiss()
                       })
                .frame(width: reviewWidth)
        }
        .fixedSize(horizontal: false, vertical: true)
        .onPasteCommand(of: editing == nil ? ImageImport.acceptedTypes : [], perform: model.paste)
        .background {
            PanelVisibility(changed: setOpen, openSettings: { showSettings(.general) })
                .allowsHitTesting(false).accessibilityHidden(true)
        }
        .onChange(of: model.mode) { _, _ in if case .fragment = editing { editing = nil } }
        .onChange(of: model.activeHistoryID) { _, _ in if case .fragment = editing { editing = nil } }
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
            editing = nil
            model.dismissed()
        }
    }
}

private struct ReviewPane: View {
    let model: PanelModel
    let width: CGFloat
    let screenHeight: CGFloat
    let editing: FocusState<PanelInput?>.Binding
    let openSettings: () -> Void
    let openFullView: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 9) {
                Image(nsImage: NSApplication.shared.applicationIconImage)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 38, height: 38)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Inkpluck").font(.headline)
                    Text(model.result == nil ? "Clipboard image" : "Displayed image")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if model.hasTextOnlySelection {
                    Button("Clear selection", action: model.clearSelection)
                        .buttonStyle(.borderless)
                        .font(.caption)
                }
                PasteButton(supportedContentTypes: ImageImport.acceptedTypes, payloadAction: model.paste)
                    .labelStyle(.titleAndIcon)
                    .controlSize(.small)
                    .keyboardShortcut(editing.wrappedValue == nil ? KeyboardShortcut("v", modifiers: .command) : nil)
                    .help("Paste the current clipboard image (⌘V)")
                Menu {
                    if model.canCopyAll {
                        Button(model.mode == .transcript ? "Show Image" : "Show Transcript") {
                            model.changeMode(model.mode == .transcript ? .verify : .transcript)
                        }
                        Divider()
                    }
                    Button("Settings…", action: openSettings)
                        .keyboardShortcut(",", modifiers: .command)
                    Button("Quit Inkpluck") { NSApp.terminate(nil) }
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
            .padding(.horizontal, 16).padding(.vertical, 11)

            PanelContent(model: model, mode: model.mode, width: width - 32,
                         screenHeight: screenHeight, editing: editing, openFullView: openFullView)
            Divider()
            CopyFooter(model: model, editing: editing)
        }
    }
}

struct CopyFooter: View {
    let model: PanelModel
    let editing: FocusState<PanelInput?>.Binding

    var body: some View {
        HStack(spacing: 10) {
            if model.hasSelection {
                CopyPreview(text: model.selectionText)
            }
            Spacer(minLength: 0)
            Button("Copy All") { model.copy(all: true) }
                .disabled(!model.canCopyAll)
                .help("Copy the entire original transcript")
            Button { model.copy(all: false) } label: {
                Label("Copy Selection", systemImage: "doc.on.doc")
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(editing.wrappedValue == nil ? KeyboardShortcut("c", modifiers: .command) : nil)
            .disabled(!model.canCopySelection)
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
    }
}

// MenuBarExtra doesn't expose presentation state. A temporary focus change
// (such as opening More options) should not cancel recognition.
private struct PanelVisibility: NSViewRepresentable {
    let changed: (Bool) -> Void
    let openSettings: () -> Void

    final class Probe: NSView {
        var changed: ((Bool) -> Void)?
        var openSettings: (() -> Void)?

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
            case "c": editor.copy(nil)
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
        return probe
    }

    func updateNSView(_ probe: Probe, context: Context) {
        probe.changed = changed
        probe.openSettings = openSettings
    }

    static func dismantleNSView(_ probe: Probe, coordinator: ()) {
        probe.changed = nil
        probe.openSettings = nil
        probe.removeWindowObservers()
    }
}

struct PanelContent: View {
    let model: PanelModel
    let mode: ResultViewMode
    let width: CGFloat
    let screenHeight: CGFloat
    let editing: FocusState<PanelInput?>.Binding
    var openFullView: (() -> Void)?
    var zoom: CanvasZoom?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            switch model.phase {
            case .reading:
                ProgressView("Reading image…").frame(maxWidth: .infinity, minHeight: 92)
            case .recognizing(let image):
                SelectionCanvas(image: image, zoom: zoom)
                    .modifier(ImageSurface(height: zoom == nil ? sourceHeight(for: image) : nil))
                ProgressView("Recognizing text…").controlSize(.small)
            case .idle:
                if let result = model.result {
                    if mode == .transcript && model.canCopyAll {
                        ReadableTranscript(text: result.analysis.transcript, restoredRanges: model.nativeRanges,
                                           copySelection: { model.copy(all: false) }) { text, ranges in
                            model.selectNative(text, ranges: ranges, image: result.image, mode: mode)
                        }
                            .id(ObjectIdentifier(result.image))
                            .frame(height: zoom == nil ? min(220, screenHeight * 0.35) : nil)
                            .frame(maxHeight: zoom == nil ? nil : .infinity)
                        if let openFullView { FullViewButton(action: openFullView) }
                    } else {
                        let height = sourceHeight(for: result.image)
                        SelectionCanvas(image: result.image, fragmentMap: result.fragmentMap,
                                        fragmentSpans: model.fragments.map(\.span),
                                        commitFragment: { model.commitFragment($0, additive: $1) },
                                        copyFragments: { model.copy(all: false) },
                                        unmappedAddition: model.reportUnmappedAddition, zoom: zoom)
                            .modifier(ImageSurface(height: zoom == nil ? height : nil))
                        ViewThatFits(in: .horizontal) {
                            HStack {
                                ImageSelectionHint(model: model, result: result)
                                Spacer(minLength: 8)
                                if let openFullView { FullViewButton(action: openFullView) }
                            }
                            VStack(alignment: .leading, spacing: 4) {
                                ImageSelectionHint(model: model, result: result)
                                if let openFullView { FullViewButton(action: openFullView) }
                            }
                        }
                        if !model.fragments.isEmpty || model.canUndoClearFragments {
                            Divider()
                            let sourceScale = zoom.map { CGFloat($0.percent) / 100 }
                                ?? min(width / CGFloat(result.pixels.width), height / CGFloat(result.pixels.height))
                            FragmentReview(model: model, sourceScale: sourceScale,
                                           maxHeight: zoom == nil ? max(105, min(250, screenHeight - height - 227))
                                               : min(210, max(100, screenHeight * 0.36)), editing: editing)
                        }
                    }
                } else {
                    VStack(spacing: 6) {
                        Image(systemName: "photo.on.rectangle").font(.title).foregroundStyle(.secondary)
                        Text("Paste a screenshot").font(.headline)
                        Text("Press ⌃⇧⌘4 and drag to copy part of your screen.\nThen choose Paste or press ⌘V here.")
                            .multilineTextAlignment(.center)
                            .accessibilityLabel("Press Control Shift Command 4 and drag to copy part of your screen. Then choose Paste or press Command V here.")
                    }
                    .padding(.vertical, 18)
                    .frame(maxWidth: .infinity)
                    .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 9))
                }
            }
            if let notice = model.notice {
                Text(verbatim: notice)
            }
        }
        .font(.callout)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 16).padding(.bottom, 11)
        .onChange(of: model.notice) { _, notice in
            if let notice { AccessibilityNotification.Announcement(notice).post() }
        }
    }

    private func sourceHeight(for image: NSImage) -> CGFloat {
        // Keep room for the source, both verification cards and the copy controls on smaller screens.
        let cap = min(288, max(100, screenHeight - 380))
        return min(cap, max(105, width * image.size.height / max(1, image.size.width)))
    }
}

private struct FullViewButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label("Open Full View", systemImage: "arrow.up.left.and.arrow.down.right")
        }
        .buttonStyle(.link)
        .fixedSize()
        .help("Open this image in a resizable Inkpluck window")
    }
}

private struct ImageSelectionHint: View {
    let model: PanelModel
    let result: PanelModel.Result

    var body: some View {
        if result.preparingFragments {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("Preparing character selection…")
            }
            .accessibilityElement(children: .combine)
        } else if !model.canCopyAll {
            Label("No text found. Try another image.", systemImage: "text.magnifyingglass")
        } else if result.fragmentMap == nil || (model.fragments.isEmpty && !model.selection.isEmpty) {
            HStack {
                Text(model.selection.isEmpty ? "Precise selection unavailable." : "Saved text has no image highlight.")
                Button("Show Transcript") { model.changeMode(.transcript) }.buttonStyle(.link)
            }
        } else if model.notice == nil {
            Label("⌘-drag to select succesively", systemImage: "cursorarrow")
                .accessibilityLabel("Drag to select letters. Command-drag to add to your selection.")
        }
    }
}

private struct ImageSurface: ViewModifier {
    let height: CGFloat?

    func body(content: Content) -> some View {
        content
            .frame(maxWidth: .infinity)
            .frame(height: height)
            .frame(maxHeight: height == nil ? .infinity : nil)
            .background(.quaternary.opacity(0.4))
            .clipShape(RoundedRectangle(cornerRadius: 7))
            .overlay { RoundedRectangle(cornerRadius: 7).strokeBorder(.separator).allowsHitTesting(false) }
    }
}

private struct CopyPreview: View {
    let text: String

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Copy preview").font(.caption).foregroundStyle(.secondary)
            ScrollView([.horizontal, .vertical]) {
                Text(verbatim: text.isEmpty ? "—" : text)
                    .font(.system(.body, design: .monospaced).weight(.medium))
                    .fixedSize()
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollIndicators(.hidden)
            .scrollBounceBehavior(.basedOnSize)
            .frame(height: text.contains(where: \.isNewline) ? 36 : 19)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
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
        // Compact and Full View share a selection. Avoid reporting programmatic restores as user edits.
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
