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

    /// Items last copied before this have been kept long enough. Forever has none, whatever date a file gives an item.
    private var start: Date? {
        let day = 86_400.0
        return switch self {
        case .day: .now - day
        case .week: .now - 7 * day
        case .month: .now - 30 * day
        case .forever: nil
        }
    }

    @MainActor
    func oldItems(in reader: PanelModel, _ clips: ClipHistory) -> [ClipboardItem] {
        guard let start else { return [] }
        return (reader.historyEntries.map(ClipboardItem.image) + clips.clips.map(ClipboardItem.clip))
            .filter { $0.pin == nil && $0.date < start }
    }

    /// Each store decides under its lock which of its items are old, as another running copy may have pinned one, or the user
    /// copied one again, since the lists were read. The pictures in `pinned` stay.
    @MainActor
    func removeOldItems(from reader: PanelModel, _ clips: ClipHistory, keeping pinned: Set<UUID> = []) async {
        guard let start else { return }
        clips.removeOld(before: start)
        await reader.removeOldImages(before: start, keeping: pinned)
    }
}

/// What the Mac's clock showed at one moment, beside a clock that nobody can set and that goes on while the Mac sleeps. Two of
/// them tell whether the Mac's clock was put ahead in between, which would make every item look older than it is.
struct ClockReading: Codable, Equatable {
    /// Ahead by more than this, the date was set wrong rather than corrected.
    static let leeway: TimeInterval = 3_600

    let boot: String
    let date: Date
    /// Seconds since the Mac started, also those it slept.
    let sinceStart: Double

    static var now: Self {
        let clock = ContinuousClock()
        let passed = clock.systemEpoch.duration(to: clock.now).components
        return Self(boot: HistoryMoment.bootSession, date: .now, sinceStart: Double(passed.seconds) + Double(passed.attoseconds) / 1e18)
    }

    /// How much further the Mac's clock has moved since `earlier` than the time that really passed. Nil across a restart, when
    /// nothing can tell.
    func drift(since earlier: Self) -> TimeInterval? {
        boot == earlier.boot ? date.timeIntervalSince(earlier.date) - (sinceStart - earlier.sinceStart) : nil
    }
}
