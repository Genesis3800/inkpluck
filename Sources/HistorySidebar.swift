import Accessibility
import SwiftUI

enum HistorySidebarAction: Equatable {
    case copying(UUID), confirmCopy(UUID), confirmDelete(UUID)
}

struct HistorySidebar: View {
    let model: PanelModel
    let horizontal: Bool
    let searching: FocusState<Bool>.Binding
    @Binding var action: HistorySidebarAction?
    var manageHistory: () -> Void = {}

    var body: some View {
        let entries = model.filteredHistoryEntries
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 4) {
                Text("Image history").font(.headline)
                Spacer(minLength: 0)
                if !entries.isEmpty {
                    Text(entries.count, format: .number)
                        .font(.caption.monospacedDigit()).foregroundStyle(PanelPalette.secondaryText)
                        .accessibilityLabel("\(entries.count) images")
                }
            }
            if let search = model.historySearch {
                HistorySearchField(search: search, searching: searching)
                if search.isFiltering && !model.historyEntries.isEmpty {
                    HistorySearchStatus(search: search, hasMatches: !entries.isEmpty)
                }
            }
            if model.historyEntries.isEmpty {
                Text(model.historyNeedsRepair ? "History unavailable" : "No images yet").font(.caption).foregroundStyle(PanelPalette.secondaryText)
            } else if !entries.isEmpty {
                ScrollViewReader { proxy in
                    ScrollView(horizontal ? .horizontal : .vertical) {
                        if horizontal {
                            LazyHStack(spacing: 6) { thumbnails(entries) }
                        } else {
                            LazyVStack(spacing: 6) { thumbnails(entries) }
                        }
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .onAppear {
                        if model.historySearch?.isFiltering != true, let active = model.activeHistoryID {
                            proxy.scrollTo(active)
                        }
                    }
                    .onChange(of: model.activeHistoryID) { _, active in
                        if let active { proxy.scrollTo(active) }
                    }
                }
                .id(model.historySearch?.query)
                .frame(height: horizontal ? 59 : nil)
            }
            if !horizontal { Spacer(minLength: 0) }
            confirmation
            if model.automaticCollection && !model.backgroundAccessAllowed {
                Button("Open Clipboard Settings", action: model.requestHistoryAccess)
                    .buttonStyle(.link)
                    .font(.caption)
                    .help("In Paste from Other Apps, choose Allow for Inkpluck to collect copied images automatically.")
                    .accessibilityHint("In Paste from Other Apps, choose Allow for Inkpluck.")
            }
            if let notice = model.historyNotice {
                Text(verbatim: notice)
                    .font(.caption)
                    .foregroundStyle(PanelPalette.secondaryText)
                    .lineLimit(horizontal ? 2 : 4)
                    .help(notice)
            }
            Divider()
            Button(action: manageHistory) {
                Label("Manage History…", systemImage: "archivebox")
            }
            .buttonStyle(.link)
            .font(.caption)
            .help("Open storage settings")
        }
        .padding(horizontal ? 8 : 10)
        .frame(maxWidth: .infinity, maxHeight: horizontal ? nil : .infinity, alignment: .topLeading)
        .background(PanelPalette.sidebar)
        .onChange(of: model.historyNotice) { _, notice in
            if let notice { AccessibilityNotification.Announcement(notice).post() }
        }
    }

    // Ask in place: a separate alert can take focus and close a menu-bar panel.
    @ViewBuilder private var confirmation: some View {
        switch action {
        case .confirmDelete(let id):
            if let index = model.historyEntries.firstIndex(where: { $0.id == id }) {
                HistoryConfirmation(message: "Delete #\(index + 1) and its edits?", button: "Delete", actionID: "DeleteImage",
                                    horizontal: horizontal, cancel: { action = nil }) {
                    action = nil
                    Task { await model.deleteImage(id) }
                }
            }
        case .confirmCopy(let id):
            if let index = model.historyEntries.firstIndex(where: { $0.id == id }) {
                HistoryConfirmation(message: "History is full. Replace #\(index + 1) and discard its edits?", button: "Copy Image",
                                    actionID: "CopyImage", horizontal: horizontal, cancel: { action = nil }) {
                    copy(id, allowingSourceRemoval: true)
                }
            }
        default:
            EmptyView()
        }
    }

    private func copy(_ id: UUID, allowingSourceRemoval: Bool = false) {
        guard !model.isChangingHistory else { return }
        action = .copying(id)
        searching.wrappedValue = false
        Task {
            let needsConfirmation = await model.copyImage(id, allowingSourceRemoval: allowingSourceRemoval)
            guard action == .copying(id) else { return }
            action = needsConfirmation ? .confirmCopy(id) : nil
        }
    }

    private func thumbnails(_ entries: [NumberedHistoryEntry]) -> some View {
        ForEach(entries) { item in
            HistoryThumbnail(entry: item.entry, position: item.number, horizontal: horizontal, selected: item.id == model.activeHistoryID,
                             copy: { copy(item.id) }, delete: { action = .confirmDelete(item.id) }) {
                searching.wrappedValue = false
                model.selectHistory(item.id)
            }
        }
    }
}

private struct HistoryConfirmation: View {
    let message: LocalizedStringKey
    let button: LocalizedStringKey
    let actionID: String
    let horizontal: Bool
    let cancel: () -> Void
    let confirm: () -> Void

    var body: some View {
        let layout = horizontal ? AnyLayout(HStackLayout(spacing: 8)) : AnyLayout(VStackLayout(alignment: .leading, spacing: 6))
        layout {
            Text(message)
                .font(.caption).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 6) {
                Button("Cancel", action: cancel)
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("cancel" + actionID)
                Button(button, role: .destructive, action: confirm)
                    .buttonStyle(.borderedProminent).tint(.red)
                    .accessibilityIdentifier("confirm" + actionID)
            }
            .controlSize(.small)
        }
        .padding(7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(PanelPalette.field, in: RoundedRectangle(cornerRadius: 6))
        .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(PanelPalette.fieldBorder).allowsHitTesting(false) }
    }
}

private struct HistorySearchField: View {
    @Bindable var search: HistorySearch
    let searching: FocusState<Bool>.Binding

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "magnifyingglass").accessibilityHidden(true)
            TextField("Search", text: $search.query)
                .textFieldStyle(.plain)
                .autocorrectionDisabled()
                .focused(searching)
                .accessibilityLabel("Search screenshots")
                .accessibilityIdentifier("historySearchField")
            if !search.query.isEmpty {
                Button {
                    search.query = ""
                    searching.wrappedValue = true
                } label: {
                    Image(systemName: "xmark.circle.fill")
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Clear search")
                .accessibilityIdentifier("clearHistorySearch")
                .help("Clear search")
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
        .background(PanelPalette.field, in: RoundedRectangle(cornerRadius: 6))
        .overlay {
            RoundedRectangle(cornerRadius: 6)
                .strokeBorder(searching.wrappedValue ? AnyShapeStyle(.tint) : AnyShapeStyle(PanelPalette.fieldBorder),
                              lineWidth: searching.wrappedValue ? 2 : 1)
                .allowsHitTesting(false)
        }
    }
}

private struct HistorySearchStatus: View {
    let search: HistorySearch
    let hasMatches: Bool

    var body: some View {
        Group {
            if let issue = search.errorMessage {
                Text(verbatim: issue)
            } else if search.indexedCount + search.failedCount < search.totalCount {
                Text("Indexing \(search.indexedCount) of \(search.totalCount)…")
            } else if search.isSearching {
                Text("Searching…")
            } else if search.failedCount > 0 {
                Text("Search incomplete (\(search.failedCount) unavailable)")
            } else if !hasMatches {
                Text("No matches")
            }
        }
        .font(.caption)
        .foregroundStyle(PanelPalette.secondaryText)
    }
}

private struct HistoryThumbnail: View {
    let entry: HistoryEntry
    let position: Int
    let horizontal: Bool
    let selected: Bool
    let copy: () -> Void
    let delete: () -> Void
    let select: () -> Void

    private var preview: Image {
        if let thumbnail = entry.thumbnail { return Image(decorative: thumbnail, scale: 1) }
        return Image(systemName: "photo")
    }

    var body: some View {
        Button(action: select) {
            VStack(alignment: .leading, spacing: 3) {
                ZStack(alignment: .topTrailing) {
                    preview
                        .resizable()
                        .interpolation(.medium)
                        .scaledToFit()
                        .frame(maxWidth: .infinity)
                        .frame(height: horizontal ? 35 : 52)
                        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 4))
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                    if selected {
                        Image(systemName: "checkmark.circle.fill")
                            .symbolRenderingMode(.palette)
                            .foregroundStyle(.white, Color.accentColor)
                            .font(.caption)
                            .padding(2)
                    }
                }
                HStack(spacing: 4) {
                    Text("#\(position)").fixedSize()
                    Text(entry.date, format: .dateTime.month(.abbreviated).day().hour().minute())
                        .lineLimit(1)
                }
                .font(.caption2.monospacedDigit())
                .foregroundStyle(PanelPalette.secondaryText)
            }
            .padding(4)
            .frame(width: horizontal ? 112 : nil)
            .background { if selected { RoundedRectangle(cornerRadius: 7).fill(.tint.opacity(0.13)) } }
            .overlay {
                if selected { RoundedRectangle(cornerRadius: 7).strokeBorder(.tint, lineWidth: 1.5) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button("Copy Image", action: copy)
            Button("Delete Image…", role: .destructive, action: delete)
        }
        .accessibilityAction(named: "Copy Image", copy)
        .accessibilityAction(named: "Delete Image…", delete)
        .accessibilityLabel("Image \(position), copied \(entry.date.formatted(date: .abbreviated, time: .standard))")
        .accessibilityIdentifier("historyImage-\(entry.id.uuidString)")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help(entry.thumbnail == nil ? "Image preview unavailable" : entry.date.formatted(date: .complete, time: .standard))
    }
}
