import Accessibility
import SwiftUI

struct HistorySidebar: View {
    let model: PanelModel
    let horizontal: Bool
    var manageHistory: () -> Void = {}

    var body: some View {
        let entries = model.historyEntries
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 4) {
                Text("Image history").font(.headline)
                Spacer(minLength: 0)
                if !entries.isEmpty {
                    Text(entries.count, format: .number)
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        .accessibilityLabel("\(entries.count) images")
                }
            }
            if entries.isEmpty {
                Text("No images yet").font(.caption).foregroundStyle(.secondary)
            } else {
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
                        if let active = model.activeHistoryID { proxy.scrollTo(active) }
                    }
                    .onChange(of: model.activeHistoryID) { _, active in
                        if let active { proxy.scrollTo(active) }
                    }
                }
                .frame(height: horizontal ? 59 : nil)
            }
            if !horizontal { Spacer(minLength: 0) }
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
                    .foregroundStyle(.secondary)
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
        .background(.quaternary.opacity(0.28))
        .onChange(of: model.historyNotice) { _, notice in
            if let notice { AccessibilityNotification.Announcement(notice).post() }
        }
    }

    private func thumbnails(_ entries: [HistoryEntry]) -> some View {
        ForEach(entries.enumerated(), id: \.element.id) { index, entry in
            HistoryThumbnail(entry: entry, position: index + 1, horizontal: horizontal, selected: entry.id == model.activeHistoryID) {
                model.selectHistory(entry.id)
            }
        }
    }
}

private struct HistoryThumbnail: View {
    let entry: HistoryEntry
    let position: Int
    let horizontal: Bool
    let selected: Bool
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
                Text(entry.date, format: .dateTime.month(.abbreviated).day().hour().minute())
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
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
        .accessibilityLabel("Image \(position), copied \(entry.date.formatted(date: .abbreviated, time: .standard))")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help(entry.thumbnail == nil ? "Image preview unavailable" : entry.date.formatted(date: .complete, time: .standard))
    }
}
