import SwiftUI

/// Workspace colors, resolved in the appearance of the presenting window. All are opaque except the Changelogs divider.
struct PanelPalette: ShapeStyle {
    static let window = Self(light: .white, dark: Color(white: 0.15))
    static let sidebar = Self(light: Color(white: 0.95), dark: Color(white: 0.13))
    static let canvas = Self(light: Color(white: 0.90), dark: Color(white: 0.09))
    static let field = Self(light: .white, dark: Color(white: 0.20))
    static let fieldBorder = Self(light: Color(white: 0.50), dark: Color(white: 0.55))
    static let secondaryText = Self(light: Color(white: 0.32), dark: Color(white: 0.76))
    /// The green tick and the red close button of the "Inkpluck was updated" line: Apple's higher-contrast system
    /// shades, at least 4.4:1 on the light and the dark window.
    static let success = Self(light: Color(red: 36 / 255, green: 138 / 255, blue: 61 / 255),
                              dark: Color(red: 48 / 255, green: 219 / 255, blue: 91 / 255))
    static let dismiss = Self(light: Color(red: 215 / 255, green: 0, blue: 21 / 255),
                              dark: Color(red: 1, green: 105 / 255, blue: 97 / 255))
    /// The Changelogs window's colours: its text, the subtitle and version notes, and the line between versions.
    static let changelogText = Self(light: Color(red: 0x1d / 255, green: 0x1d / 255, blue: 0x1f / 255),
                                    dark: Color(red: 0xf2 / 255, green: 0xf2 / 255, blue: 0xf7 / 255))
    static let changelogSecondaryText = Self(light: Color(red: 0x51 / 255, green: 0x51 / 255, blue: 0x54 / 255),
                                             dark: Color(red: 0xc2 / 255, green: 0xc2 / 255, blue: 0xc7 / 255))
    static let changelogDivider = Self(light: Color(red: 0xe5 / 255, green: 0xe5 / 255, blue: 0xea / 255),
                                       dark: .white.opacity(0.14))

    private let light: Color
    private let dark: Color

    func resolve(in environment: EnvironmentValues) -> Color {
        environment.colorScheme == .dark ? dark : light
    }
}
