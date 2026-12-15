import Foundation

/// Tells links and colours from other text.
enum ClipKind {
    /// The web address a text consists of, or nil. Bare addresses get https.
    static func webAddress(_ text: String) -> URL? { nil }
    /// The colour a text such as #0A2EC4 names, as red, green, blue and opacity from 0 to 1.
    static func color(_ text: String) -> (red: Double, green: Double, blue: Double, opacity: Double)? { nil }
    static func kind(of text: String) -> Clip.Kind { webAddress(text) != nil ? .link : color(text) != nil ? .color : .text }
}
