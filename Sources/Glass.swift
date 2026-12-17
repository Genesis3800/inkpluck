import SwiftUI

/// The clipboard window's colours, resolved for light and dark, for Increase Contrast, and for Reduce Transparency, when
/// every glass surface turns solid. Rows and buttons use the Mac's accent colour. Marks on pictures keep one fixed blue,
/// because a screenshot can be any colour.
struct Glass: ShapeStyle {
    static let ink = Self(light: .hex(0x1b1c20), dark: .hex(0xf3f4f7), lightContrast: .black, darkContrast: .white)
    static let quietInk = Self(light: .hex(0x3b3e48), dark: .hex(0xcfd2dc), lightContrast: .hex(0x24262e), darkContrast: .hex(0xe9ebf2))
    /// The numbers and pins in the list. They repeat on every row, so they stay behind the texts.
    static let faintInk = Self(light: .hex(0x565a65), dark: .hex(0xa1a5b1), lightContrast: .hex(0x3b3e48), darkContrast: .hex(0xcfd2dc))
    /// The symbol of a link, the same blue with every accent colour.
    static let link = Self(light: .hex(0x1a5fd6), dark: .hex(0x6cabff), lightContrast: .hex(0x0a3f9c), darkContrast: .hex(0xa5ccff))
    static let line = Self(light: .night(0.17), dark: .white.opacity(0.17), lightContrast: .night(0.6), darkContrast: .white.opacity(0.6))
    static let fieldLine = Self(light: .night(0.26), dark: .white.opacity(0.28), lightContrast: .night(0.7), darkContrast: .white.opacity(0.7))
    static let button = Self(light: .night(0.11), dark: .white.opacity(0.15))
    static let buttonHover = Self(light: .night(0.18), dark: .white.opacity(0.24))
    static let rowHover = Self(light: .night(0.11), dark: .white.opacity(0.10))
    static let field = Self(light: .white.opacity(0.62), dark: .black.opacity(0.34), lightSolid: .white, darkSolid: .hex(0x2a2c33))
    /// Around a picture.
    static let canvas = Self(light: .night(0.07), dark: .black.opacity(0.14), lightSolid: .hex(0xdfe2e9), darkSolid: .hex(0x121317))
    /// The window's own tint, over macOS's frosted glass. Around a picture only `canvas` is added.
    static let window = Self(light: .hex(0xf7f9fe, 0.45), dark: .hex(0x181a21, 0.40), lightSolid: .white, darkSolid: .hex(0x1d1e23))
    /// Laid behind the list, the pane for texts, and the reader's header and footer, so they read well over any app.
    static let firm = Self(light: .hex(0xfafbfe, 0.41), dark: .hex(0x181a21, 0.50), lightSolid: .clear, darkSolid: .clear)
    /// The card under the pointer during a drag. It is a picture, so nothing frosts what is behind it.
    static let card = Self(light: .hex(0xf7f8fb), dark: .hex(0x2a2c33))
    static let paused = Self(light: .hex(0x7a2c00), dark: .hex(0xffc79c))
    static let pausedBack = Self(light: .hex(0xffcea4, 0.82), dark: .hex(0x603616, 0.80), lightSolid: .hex(0xffeadb), darkSolid: .hex(0x47301f))
    /// A segmented control's chosen part.
    static let segment = Self(light: .white.opacity(0.8), dark: .white.opacity(0.12), lightSolid: .white, darkSolid: .hex(0x5a5d69))
    /// The words that matched a search, in a row.
    static let match = Self(light: .hex(0xa33100), dark: .hex(0xffa85c))
    static let danger = Self(light: .hex(0xc5221f), dark: .hex(0xff8a82))
    /// Text in the accent colour, darkened or lightened until it reads well on glass.
    static let accentInk = Self(light: .accentColor.mix(with: .black, by: 0.42), dark: .accentColor.mix(with: .white, by: 0.5))

    /// Marks on pictures, the same in light and dark.
    static let mark = Color.hex(0x2f6bff)
    static let markFill = Color.hex(0x2f6bff, 0.24)
    static let searchMark = Color.hex(0xd9480f)
    static let searchMarkFill = Color.hex(0xf97c10, 0.22)

    private let light: Color
    private let dark: Color
    private var lightContrast: Color?
    private var darkContrast: Color?
    private var lightSolid: Color?
    private var darkSolid: Color?

    private init(light: Color, dark: Color, lightContrast: Color? = nil, darkContrast: Color? = nil,
                 lightSolid: Color? = nil, darkSolid: Color? = nil) {
        self.light = light
        self.dark = dark
        self.lightContrast = lightContrast
        self.darkContrast = darkContrast
        self.lightSolid = lightSolid
        self.darkSolid = darkSolid
    }

    func resolve(in environment: EnvironmentValues) -> Color {
        let isDark = environment.colorScheme == .dark
        if environment.accessibilityReduceTransparency, let solid = isDark ? darkSolid : lightSolid { return solid }
        if environment.colorSchemeContrast == .increased, let strong = isDark ? darkContrast : lightContrast { return strong }
        return isDark ? dark : light
    }
}

/// The accent colour, darkened until white text has a contrast of at least 4.5 on it, or 7 with Increase Contrast.
struct AccentFill: ShapeStyle {
    var opacity = 1.0
    /// More black, under the pointer.
    var extra = 0.0

    func resolve(in environment: EnvironmentValues) -> Color {
        func luminance(_ color: Color.Resolved) -> Float {
            0.2126 * color.linearRed + 0.7152 * color.linearGreen + 0.0722 * color.linearBlue
        }
        let most: Float = environment.colorSchemeContrast == .increased ? 0.1 : 0.178
        var share = 0.06
        while luminance(Color.accentColor.mix(with: .black, by: share).resolve(in: environment)) > most { share += 0.02 }
        return Color.accentColor.mix(with: .black, by: share + extra).opacity(opacity)
    }
}

/// The row whose item is in the side pane. Its text is dark in light mode and white in dark mode.
struct OpenRowFill: ShapeStyle {
    func resolve(in environment: EnvironmentValues) -> Color {
        environment.colorScheme == .dark ? AccentFill(opacity: 0.52).resolve(in: environment) : .accentColor.opacity(0.24)
    }
}

extension Color {
    static func hex(_ value: UInt32, _ opacity: Double = 1) -> Color {
        Color(.sRGB, red: Double(value >> 16 & 0xff) / 255, green: Double(value >> 8 & 0xff) / 255, blue: Double(value & 0xff) / 255,
              opacity: opacity)
    }

    /// A very dark blue at some opacity, for lines and buttons on light glass.
    fileprivate static func night(_ opacity: Double) -> Color { .hex(0x121a3c, opacity) }
}

enum PanelMetrics {
    static let listWidth: CGFloat = 340
    static let textPaneWidth: CGFloat = 400
    static let readerPaneWidth: CGFloat = 831
    static let height: CGFloat = 660
    static let windowRadius: CGFloat = 20
    static let rowRadius: CGFloat = 12
    static let rowHeight: CGFloat = 30
    static let pictureRowHeight: CGFloat = 68
    static let headerHeight: CGFloat = 52
    static let barHeight: CGFloat = 42
    static let readerFooterHeight: CGFloat = 142
}

/// The window's surface: macOS's frosted glass with a light tint, or solid with Reduce Transparency. The clear kind of glass
/// hardly blurs in an active window, so that the words behind it could be read.
struct GlassSurface: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var solid
    var radius = PanelMetrics.windowRadius

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        let tinted = content.background(Glass.window).clipShape(shape)
        if solid {
            tinted.overlay { shape.strokeBorder(Glass.line).allowsHitTesting(false) }
        } else {
            // This glass has a soft shadow of its own, which would give the window's outline square corners.
            tinted.glassEffect(.regular, in: shape).clipShape(shape)
        }
    }
}

/// Between two parts of the window.
struct GlassLine: View {
    var body: some View { Rectangle().fill(Glass.line).frame(height: 1) }
}

/// Search, the bars and the pane's buttons: 30 points high, or 26 when small, with round ends.
struct PanelButtonStyle: ButtonStyle {
    enum Kind { case main, second, quiet }
    var kind: Kind = .second
    var small = false
    var fills = false
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View { Face(style: self, configuration: configuration, isEnabled: isEnabled) }

    private struct Face: View {
        let style: PanelButtonStyle
        let configuration: Configuration
        let isEnabled: Bool
        @State private var hovering = false

        var body: some View {
            configuration.label
                .font(.system(size: style.small ? 12 : 13, weight: style.kind == .main ? .semibold : .medium))
                .lineLimit(1).fixedSize()
                .foregroundStyle(style.kind == .main ? AnyShapeStyle(.white) : AnyShapeStyle(isEnabled ? Glass.ink : Glass.quietInk))
                .padding(.horizontal, style.small ? 11 : 13)
                .frame(maxWidth: style.fills ? .infinity : nil)
                .frame(height: style.small ? 26 : 30)
                .background(back, in: Capsule())
                .contentShape(Capsule())
                .opacity(isEnabled ? 1 : 0.62)
                .brightness(configuration.isPressed ? -0.06 : 0)
                .onHover { hovering = $0 }
        }

        private var back: AnyShapeStyle {
            let active = hovering && isEnabled
            return switch style.kind {
            case .main: AnyShapeStyle(AccentFill(extra: active ? 0.12 : 0))
            case .second: AnyShapeStyle(active ? Glass.buttonHover : Glass.button)
            case .quiet: active ? AnyShapeStyle(Glass.rowHover) : AnyShapeStyle(.clear)
            }
        }
    }
}

/// A round button with only a symbol. `name` is its tooltip and what VoiceOver says.
struct SymbolButton: View {
    let symbol: String
    let name: LocalizedStringKey
    var size: CGFloat = 28
    var symbolSize: CGFloat = 14
    var isOn = false
    let action: () -> Void
    @State private var hovering = false
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: symbolSize, weight: .medium))
                .frame(width: size, height: size)
                .background(isOn || (hovering && isEnabled) ? AnyShapeStyle(Glass.buttonHover) : AnyShapeStyle(.clear), in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .opacity(isEnabled ? 1 : 0.5)
        .onHover { hovering = $0 }
        .help(name)
        .accessibilityLabel(name)
    }
}

/// Looks the same, but opens a menu.
struct SymbolMenu<Content: View>: View {
    let symbol: String
    let name: LocalizedStringKey
    var size: CGFloat = 28
    var symbolSize: CGFloat = 14
    @ViewBuilder let content: Content
    @State private var hovering = false

    var body: some View {
        Menu {
            content
        } label: {
            Image(systemName: symbol).font(.system(size: symbolSize, weight: .medium))
                .frame(width: size, height: size)
                .background(hovering ? AnyShapeStyle(Glass.buttonHover) : AnyShapeStyle(.clear), in: Circle())
                .contentShape(Circle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .onHover { hovering = $0 }
        .help(name)
        .accessibilityLabel(name)
    }
}
