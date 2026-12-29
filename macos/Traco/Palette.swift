import SwiftUI

/// The colors of a theme, light and dark, which are those of src/theme.rs. Without one, they are those of the system.
struct Palette {
    enum Name: String, CaseIterable { case system, catppuccin, gruvbox, nord, tokyoNight, dracula }

    static let key = "palette"

    let window, sidebar, text, accent, onAccent: Color

    private init(window: (Int, Int), sidebar: (Int, Int), text: (Int, Int), accent: (Int, Int), onAccent: (Int, Int)) {
        self.window = Self.color(window)
        self.sidebar = Self.color(sidebar)
        self.text = Self.color(text)
        self.accent = Self.color(accent)
        self.onAccent = Self.color(onAccent)
    }

    private static func color(_ values: (light: Int, dark: Int)) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let value = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? values.dark : values.light
            return NSColor(srgbRed: Double(value >> 16) / 255, green: Double(value >> 8 & 0xff) / 255, blue: Double(value & 0xff) / 255, alpha: 1)
        })
    }
}

extension Palette.Name {
    var title: LocalizedStringKey {
        switch self {
        case .system: "System default"
        case .catppuccin: "Catppuccin"
        case .gruvbox: "Gruvbox"
        case .nord: "Nord"
        case .tokyoNight: "Tokyo Night"
        case .dracula: "Dracula"
        }
    }

    var colors: Palette? {
        switch self {
        case .system: nil
        case .catppuccin:
            Palette(window: (0xeff1f5, 0x1e1e2e), sidebar: (0xe6e9ef, 0x181825), text: (0x4c4f69, 0xcdd6f4), accent: (0x8839ef, 0xcba6f7), onAccent: (0xeff1f5, 0x11111b))
        case .gruvbox:
            Palette(window: (0xfbf1c7, 0x282828), sidebar: (0xebdbb2, 0x1d2021), text: (0x3c3836, 0xebdbb2), accent: (0xd65d0e, 0xd65d0e), onAccent: (0xfbf1c7, 0xfbf1c7))
        case .nord:
            Palette(window: (0xeceff4, 0x2e3440), sidebar: (0xe5e9f0, 0x3b4252), text: (0x2e3440, 0xeceff4), accent: (0x5e81ac, 0x5e81ac), onAccent: (0xeceff4, 0xeceff4))
        case .tokyoNight:
            Palette(window: (0xe1e2e7, 0x1a1b26), sidebar: (0xd0d5e3, 0x16161e), text: (0x3760bf, 0xc0caf5), accent: (0x2e7de9, 0x7aa2f7), onAccent: (0xffffff, 0x1a1b26))
        case .dracula:
            Palette(window: (0xfffbeb, 0x282a36), sidebar: (0xf5f0dc, 0x21222c), text: (0x1f1f1f, 0xf8f8f2), accent: (0x644ac9, 0xbd93f9), onAccent: (0xfffbeb, 0x282a36))
        }
    }
}

extension EnvironmentValues {
    @Entry var palette: Palette?
}

extension View {
    /// The colors of the theme behind a screen, and in its text.
    @ViewBuilder func themed(_ palette: Palette?, isSidebar: Bool = false) -> some View {
        if let palette {
            scrollContentBackground(.hidden).background((isSidebar ? palette.sidebar : palette.window).ignoresSafeArea()).foregroundStyle(palette.text)
                // The window shows behind the toolbar.
                .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        } else { self }
    }

    /// What stays over a list as it scrolls.
    func bar() -> some View { modifier(Bar()) }

    /// The main button of a screen.
    func prominent() -> some View { modifier(Prominent()) }
}

private struct Prominent: ViewModifier {
    @Environment(\.palette) private var palette

    func body(content: Content) -> some View { content.buttonStyle(.borderedProminent).foregroundStyle(palette?.onAccent ?? .white) }
}

private struct Bar: ViewModifier {
    @Environment(\.palette) private var palette

    func body(content: Content) -> some View {
        content.padding(.horizontal).padding(.vertical, 8).background(palette.map { AnyShapeStyle($0.window) } ?? AnyShapeStyle(.bar))
    }
}
