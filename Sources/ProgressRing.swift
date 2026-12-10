import SwiftUI

/// One image load, as the progress ring shows it. The panel model keeps it, so closing and reopening the panel doesn't
/// start the ring again.
struct LoadProgress: Equatable, Sendable {
    let id = UUID()
    /// When the image was chosen, in seconds since the reference date.
    let started: Double
    /// The expected wait. It sets how fast the ring fills in its first three seconds.
    let estimate: Double
    /// When the image became ready, or nothing more was coming.
    var finished: Double?

    /// How long the ring is shown at least, so a quick load looks like one smooth ring and not a flicker.
    static let shortest: Double = 0.35
    static let spinsAfter: Double = 3
    static let closing: Double = 0.16
    static let fading: Double = 0.2

    /// When the ring has faded out completely.
    var ends: Double? {
        finished.map { max($0 + Self.closing, started + Self.shortest) + Self.fading }
    }
}

/// Where the ring's coloured arc is at a moment: it starts at the top and grows clockwise.
struct RingShape: Equatable {
    /// The share of the circle that is filled.
    var length: Double
    /// How far the arc's start has turned clockwise from the top, as a share of the circle.
    var turn: Double
    var opacity: Double

    private static let spinSpeed = 1.1 // turns per second
    private static let easing = 0.6 // seconds to change into spinning
    private static let spinLength = 0.28

    /// The shape `seconds` after the load started.
    static func at(_ seconds: Double, of load: LoadProgress, reduceMotion: Bool) -> RingShape {
        guard let finished = load.finished else { return running(seconds, estimate: load.estimate, reduceMotion: reduceMotion) }
        let readyAt = max(0, finished - load.started)
        let shown = running(readyAt, estimate: load.estimate, reduceMotion: reduceMotion)
        // Close the arc into a full ring, then fade it out.
        let closing = min(1, max(0, (seconds - readyAt) / LoadProgress.closing))
        let eased = 1 - (1 - closing) * (1 - closing)
        let fadeStart = max(readyAt + LoadProgress.closing, LoadProgress.shortest)
        let fade = min(1, max(0, (seconds - fadeStart) / LoadProgress.fading))
        return RingShape(length: shown.length + (1 - shown.length) * eased, turn: shown.turn,
                         opacity: (shown.opacity + (1 - shown.opacity) * eased) * (1 - fade))
    }

    private static func running(_ seconds: Double, estimate: Double, reduceMotion: Bool) -> RingShape {
        let t = max(0, seconds)
        // Fill at the estimated pace, slowing down towards the end so it never reaches the top before the image is ready.
        func fill(_ t: Double) -> Double { 0.92 * (1 - exp(-2.4 * t / max(0.05, estimate * 1.1))) }
        let spinsAfter = LoadProgress.spinsAfter
        guard t > spinsAfter else { return RingShape(length: fill(t), turn: 0, opacity: 1) }
        let reached = fill(spinsAfter), since = t - spinsAfter
        if reduceMotion {
            // Stay still and slowly dim and brighten instead of spinning.
            return RingShape(length: reached, turn: 0, opacity: 0.6 + 0.4 * (0.5 + 0.5 * cos(2 * .pi * since / 1.8)))
        }
        // Change smoothly into a spinning arc: the head speeds up while the arc shortens.
        let progress = min(1, since / easing)
        let smooth = progress * progress * (3 - 2 * progress)
        let length = reached + (spinLength - reached) * smooth
        let head = since < easing
            ? reached + spinSpeed * since * since / (2 * easing)
            : reached + spinSpeed * (easing / 2 + since - easing)
        return RingShape(length: length, turn: head - length, opacity: 1)
    }
}

extension EnvironmentValues {
    /// Draws the ring as with Reduce Motion on or off whatever the Mac's setting, so a check can see both looks without
    /// changing the Mac.
    @Entry var ringReducesMotion: Bool? = nil
}

/// A thin, wordless ring left of the zoom buttons. It fills while an image is prepared and closes once it is ready.
struct ProgressRing: View {
    let load: LoadProgress
    @Environment(\.accessibilityReduceMotion) private var systemReducesMotion
    @Environment(\.ringReducesMotion) private var reducesMotion

    static let diameter: CGFloat = 16
    static let lineWidth: CGFloat = 2.25

    var body: some View {
        TimelineView(.animation) { context in
            let shape = RingShape.at(context.date.timeIntervalSinceReferenceDate - load.started, of: load,
                                     reduceMotion: reducesMotion ?? systemReducesMotion)
            ZStack {
                Circle()
                    .stroke(Color.secondary.opacity(0.28), lineWidth: Self.lineWidth)
                Circle()
                    .trim(from: 0, to: shape.length)
                    .stroke(Color.accentColor, style: StrokeStyle(lineWidth: Self.lineWidth, lineCap: .round))
                    .rotationEffect(.degrees(-90 + shape.turn * 360))
            }
            .padding(Self.lineWidth / 2)
            .opacity(shape.opacity)
        }
        .frame(width: Self.diameter, height: Self.diameter)
        .accessibilityElement()
        .accessibilityLabel("Preparing image")
    }
}
