import Accessibility
import SwiftUI

/// The list: the search bar, the rows, and the bottom bar with Pause.
struct ListPane: View {
    let model: ClipboardModel
    let actions: WindowActions
    /// The side of the list the pane opens on.
    let paneEdge: HorizontalEdge
    @State private var mouse: ListMouse
    @State private var hasDeleted = false

    init(model: ClipboardModel, actions: WindowActions = WindowActions(), paneEdge: HorizontalEdge = .trailing) {
        self.model = model
        self.actions = actions
        self.paneEdge = paneEdge
        _mouse = State(initialValue: ListMouse(model))
    }

    var body: some View {
        VStack(spacing: 0) {
            rows
                .overlay { page }
                .safeAreaPadding(.top, headerHeight)
                // The chosen row stays above the Undo line.
                .safeAreaPadding(.bottom, model.deleted == nil && !hasDeleted ? 6 : 52)
                .overlay(alignment: .top) { header }
                .overlay(alignment: .bottom) {
                    if model.deleted != nil { UndoLine(undo: model.undoDelete).padding(8) }
                }
            ListNotices(model: model, actions: actions)
            BottomBar(model: model, actions: actions)
        }
        .frame(width: PanelMetrics.listWidth)
        .font(.system(size: 13))
        .foregroundStyle(Glass.ink)
        .background(Glass.firm)
        .onChange(of: paneEdge, initial: true) { mouse.paneEdge = paneEdge }
        .onChange(of: model.isOpen) {
            hasDeleted = false
            mouse.reset()
        }
        .onChange(of: model.copied) { if model.copied != nil { announce("Copied") } }
        // After a choice in Pause's menu, which has closed by then.
        .onChange(of: model.isPaused) { if model.isPaused { announce(model.reader.pauseText) } }
        .onChange(of: model.deleted?.id) { if model.deleted != nil { hasDeleted = true; announce("Deleted") } }
        .onChange(of: model.missing) { if !model.missing.isEmpty { announce("File missing") } }
        // Only for files that have just stopped answering, not when others answer again.
        .onChange(of: model.notAnswering) { before, now in
            if !now.isSubset(of: before) { announce("This took too long. Try again.") }
        }
        .onChange(of: model.isLookingUp) {
            if !model.isLookingUp, model.isSearching, model.results.isEmpty { announce("No matches") }
        }
    }

    private func announce(_ text: String) { AccessibilityNotification.Announcement(text).post() }

    // MARK: The search bar

    /// Not when nothing at all was found. While the next results are on their way, the last ones count.
    private var showsTabs: Bool { model.isSearching && (!model.results.isEmpty || model.filter != .all) }

    private var headerHeight: CGFloat { PanelMetrics.headerHeight + (showsTabs ? 36 : 0) }

    private var header: some View {
        VStack(spacing: 8) {
            SearchBar(model: model, paneEdge: paneEdge)
            if showsTabs { SearchTabs(model: model).padding(.leading, 2) }
        }
        .padding([.horizontal, .top], 8)
        .frame(height: headerHeight, alignment: .top)
    }

    // MARK: The rows

    /// What the list says when it has no rows. It lies over the empty list instead of taking its place, because otherwise
    /// SwiftUI makes the search field anew and what is being typed is interrupted.
    @ViewBuilder private var page: some View {
        if model.isSearching {
            if model.results.isEmpty { NoMatches(model: model) }
        } else if model.isEmpty {
            EmptyList(model: model, actions: actions)
        }
    }

    private var entries: [ListEntry] {
        guard !model.isSearching else { return model.results.map(ListEntry.row) }
        let pins = model.pinnedItems.count, recent = model.recentItems
        var entries = model.visiblePins.map(ListEntry.row)
        if pins > ClipboardModel.pinnedRows { entries.append(.morePins(pins)) }
        if pins > 0, !recent.isEmpty { entries.append(.line) }
        return entries + recent.map(ListEntry.row)
    }

    private var rows: some View {
        // The rows mark the words of the search whose results they show. The list goes back to its top at once.
        let query = model.shownTerm, typed = TranscriptIndex.normalize(model.query)
        let numbers = model.numberedRows
        let entries = entries
        return ScrollViewReader { scroll in
            let look = RowLook(model, mouse)
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(entries) { entry in
                        switch entry {
                        case .row(let item):
                            ClipboardRow(item: item, model: model, mouse: mouse, query: query,
                                         number: numbers.firstIndex(of: item.id).map { $0 + 1 }, state: look.state(of: item))
                        case .morePins(let count): PinsButton(model: model, count: count)
                        case .line: GlassLine().padding(.horizontal, 10).padding(.vertical, 6)
                        }
                    }
                    if !entries.isEmpty, model.isSearching, let status = SearchStatus.text(of: model.reader.historySearch) {
                        SearchStatus(text: status).padding(.top, 8)
                    }
                }
                .padding(.horizontal, 8)
                .id("rows")
            }
            .mask { RowsMask(headerHeight: headerHeight).ignoresSafeArea() }
            // On Macs that always show scroll bars, one would take its width from the rows.
            .scrollIndicators(.never)
            // The rows never slide about, also when something else in the window is animated at the same time.
            .transaction { $0.animation = nil }
            .onScrollGeometryChange(for: CGFloat.self) { $0.contentOffset.y } action: { _, _ in mouse.scrolled() }
            .onChange(of: model.chosen) { _, chosen in
                guard let chosen else { return }
                mouse.reset()
                guard model.isChoosing else { return }
                if let item = model.item(chosen) { announce(item.spokenLabel) }
                scroll.scrollTo(chosen)
                // The lazy stack can miss a row that it hasn't made yet.
                Task { scroll.scrollTo(chosen) }
            }
            .onChange(of: model.isOpen) { scroll.scrollTo("rows", anchor: .top) }
            .onChange(of: typed) { scroll.scrollTo("rows", anchor: .top) }
        }
    }
}

/// The rows with what is between them. They all go into one ForEach, as SwiftUI doesn't redraw a row that moves to another one.
private enum ListEntry: Identifiable {
    case row(ClipboardItem), morePins(Int), line

    private static let morePinsID = UUID(), lineID = UUID()

    var id: UUID {
        switch self {
        case .row(let item): item.id
        case .morePins: Self.morePinsID
        case .line: Self.lineID
        }
    }
}

/// The rows fade out as they go under the search bar, which would be hard to read over them.
private struct RowsMask: View {
    let headerHeight: CGFloat

    var body: some View {
        VStack(spacing: 0) {
            Color.clear.frame(height: headerHeight - 12)
            LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom).frame(height: 12)
            Color.black
        }
    }
}

/// What the window's menu and notices open. The app sets these.
struct WindowActions {
    var updates: (any UpdateChecking)?
    var openSettings: (SettingsPane) -> Void = { _ in }
    var openAbout: () -> Void = {}
    var openChangelogs: () -> Void = {}
}

/// Shows the pins beyond the first three, and hides them again.
private struct PinsButton: View {
    let model: ClipboardModel
    let count: Int
    @State private var hovering = false

    var body: some View {
        Button { model.showsAllPins.toggle() } label: {
            HStack {
                Text(model.showsAllPins ? "Show fewer" : "Show all \(count) pinned").fontWeight(.medium)
                Spacer(minLength: 0)
                Image(systemName: model.showsAllPins ? "chevron.up" : "chevron.down").font(.system(size: 11, weight: .medium))
                    .frame(width: 26).accessibilityHidden(true)
            }
            .foregroundStyle(Glass.accentInk)
            .padding(.leading, 10).padding(.trailing, 6)
            .frame(height: PanelMetrics.rowHeight)
            .background(hovering ? AnyShapeStyle(Glass.rowHover) : AnyShapeStyle(.clear),
                        in: RoundedRectangle(cornerRadius: PanelMetrics.rowRadius))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}
