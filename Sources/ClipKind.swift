import Foundation

/// Tells links and colours from other text.
enum ClipKind {
    typealias Components = (red: Double, green: Double, blue: Double, opacity: Double)

    static func kind(of text: String) -> Clip.Kind { webAddress(text) != nil ? .link : color(text) != nil ? .color : .text }

    private static let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
    /// Endings that make a website of a name without a path, such as inkpluck.app. Those that are also file extensions, such as
    /// rs, md, sh, py, ai and zip, are left out, as README.md is a file. A copied name ending in app is usually a website.
    private static let websiteEndings: Set<Substring> = [
        "com", "org", "net", "edu", "gov", "io", "app", "dev", "co", "me", "tv", "eu", "uk", "ie", "de", "fr", "nl", "be", "ch",
        "at", "es", "it", "se", "no", "dk", "fi", "us", "ca", "au", "nz", "jp", "kr", "cn"
    ]

    /// The web address a text consists of, or nil. Bare addresses get https.
    static func webAddress(_ text: String) -> URL? {
        var address = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // Addresses are shorter than this, and a long text would keep the detector busy.
        guard address.utf8.count <= 8192 else { return nil }
        let start = address.prefix(8).lowercased()
        if !start.hasPrefix("http://"), !start.hasPrefix("https://") {
            let host = address.prefix { !"/:?#".contains($0) }.lowercased()
            let labels = host.split(separator: ".")
            guard labels.count > 1, host.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" }) else { return nil }
            if websiteEndings.contains(labels[labels.count - 1]) {
                // On its own the detector doesn't know newer endings such as .app.
                address = "https://" + address
            } else if !address.contains("/"), labels[0] != "www" {
                return nil
            }
        }
        let whole = NSRange(address.startIndex..., in: address)
        guard let match = detector?.firstMatch(in: address, range: whole), match.range == whole, let url = match.url,
              ImageLinks.isWebAddress(url) else { return nil }
        return url
    }

    /// The colour a text such as #0A2EC4 names, as red, green, blue and opacity from 0 to 1.
    static func color(_ text: String) -> Components? {
        let name = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard name.utf8.count <= 100 else { return nil }
        return name.hasPrefix("#") ? hexColor(name.dropFirst()) : functionColor(name)
    }

    /// RGB, RGBA, RRGGBB or RRGGBBAA.
    private static func hexColor(_ digits: Substring) -> Components? {
        let values = digits.compactMap { $0.isASCII ? $0.hexDigitValue : nil }
        guard values.count == digits.count else { return nil }
        let parts: [Int]
        switch values.count {
        case 3, 4: parts = values.map { $0 * 17 }
        case 6, 8: parts = stride(from: 0, to: values.count, by: 2).map { values[$0] * 16 + values[$0 + 1] }
        default: return nil
        }
        let shares = parts.map { Double($0) / 255 }
        return (shares[0], shares[1], shares[2], shares.count == 4 ? shares[3] : 1)
    }

    /// rgb(), rgba(), hsl() or hsla(), with commas or spaces as CSS allows.
    private static func functionColor(_ text: String) -> Components? {
        let pattern = #/
            (rgb|hsl)a?\(\s* ([-+.\d]+)(%|deg)? (?:\s*,\s*|\s+) ([-+.\d]+)(%?) (?:\s*,\s*|\s+) ([-+.\d]+)(%?) \s*
            (?:[,/]\s* ([-+.\d]+)(%?) \s*)?\)
            /#
        guard let match = text.wholeMatch(of: pattern.ignoresCase())?.output,
              let first = Double(match.2), let second = Double(match.4), let third = Double(match.6),
              let opacity = match.8.map({ Double($0) }) ?? 1 else { return nil }
        func share(_ value: Double) -> Double { min(max(value, 0), 1) }
        let alpha = share(match.9 == "%" ? opacity / 100 : opacity)
        if match.1.lowercased() == "rgb" {
            guard match.3?.lowercased() != "deg" else { return nil }
            func part(_ value: Double, _ unit: Substring?) -> Double { share(value / (unit == "%" ? 100 : 255)) }
            return (part(first, match.3), part(second, match.5), part(third, match.7), alpha)
        }
        guard match.3 != "%" else { return nil }
        let saturation = share(second / 100), lightness = share(third / 100)
        // The formula from the CSS specification.
        func part(_ offset: Double) -> Double {
            let turn = (offset + first / 30).truncatingRemainder(dividingBy: 12)
            let k = turn < 0 ? turn + 12 : turn
            return lightness - saturation * min(lightness, 1 - lightness) * max(-1, min(k - 3, 9 - k, 1))
        }
        return (part(0), part(8), part(4), alpha)
    }
}
