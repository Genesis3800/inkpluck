import Foundation

/// How long items stay after they were last copied. Pinned ones always stay.
enum KeepTime: String, CaseIterable, Codable {
    case day, week, month, forever

    /// A later version may know other choices. This one then keeps everything.
    init(from decoder: any Decoder) throws {
        self = try Self(rawValue: decoder.singleValueContainer().decode(String.self)) ?? .forever
    }

    var name: String {
        switch self {
        case .day: "A Day"
        case .week: "A Week"
        case .month: "A Month"
        case .forever: "Forever"
        }
    }

    /// Items last copied before this have been kept long enough.
    private var start: Date {
        let day = 86_400.0
        return switch self {
        case .day: .now - day
        case .week: .now - 7 * day
        case .month: .now - 30 * day
        case .forever: .distantPast
        }
    }

    @MainActor
    func oldItems(in reader: PanelModel, _ clips: ClipHistory) -> [ClipboardItem] {
        let start = start
        return (reader.historyEntries.map(ClipboardItem.image) + clips.clips.map(ClipboardItem.clip))
            .filter { $0.pin == nil && $0.date < start }
    }

    @MainActor
    func removeOldItems(from reader: PanelModel, _ clips: ClipHistory) async {
        let old = oldItems(in: reader, clips)
        let pictures = Set(old.filter(\.isImage).map(\.id)), others = Set(old.map(\.id)).subtracting(pictures)
        if !others.isEmpty { clips.remove(others) }
        await reader.removeImages(pictures)
    }
}
