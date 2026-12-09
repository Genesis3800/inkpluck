import SwiftUI

/// Fully opaque workspace colors, resolved in the appearance of the presenting window.
struct PanelPalette: ShapeStyle {
    static let window = Self(light: .white, dark: Color(white: 0.15))
    static let sidebar = Self(light: Color(white: 0.95), dark: Color(white: 0.13))
    static let canvas = Self(light: Color(white: 0.90), dark: Color(white: 0.09))
    static let field = Self(light: .white, dark: Color(white: 0.20))
    static let fieldBorder = Self(light: Color(white: 0.50), dark: Color(white: 0.55))
    static let secondaryText = Self(light: Color(white: 0.32), dark: Color(white: 0.76))

    private let light: Color
    private let dark: Color

    func resolve(in environment: EnvironmentValues) -> Color {
        environment.colorScheme == .dark ? dark : light
    }
}
