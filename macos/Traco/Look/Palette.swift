import SwiftUI

/// The colors of a theme, light and dark, which are those of linux/src/theme.rs. The default one has those of libadwaita.
///
/// They follow the appearance of the window by themselves: changing the style redraws, and builds no view again.
struct Palette {
    enum Name: String, CaseIterable { case system, catppuccin, gruvbox, nord, tokyoNight, dracula }

    static let key = "palette"

    private(set) var window: NSColor, text: Color, popover: Color, card: Color
    let sidebar: Color
    /// Behind the main buttons and what is chosen, and over it.
    let accent, onAccent: Color
    /// The accent as the color of a text.
    let accentText: Color
    let red: Color

    /// What a button without a color, or a field, has behind.
    var fill: Color { text.opacity(0.1) }
    var line: Color { text.opacity(0.12) }

    /// Over the pages, always dark. The colors are those of `.reader`, in linux/src/style.css.
    var forReader: Palette {
        var palette = self
        palette.window = Self.readerWindow
        palette.text = Color(nsColor: Self.color(0xe8eaf0))
        palette.popover = Color(nsColor: Self.color(0x36363a))
        palette.card = .white.opacity(0.08)
        return palette
    }

    static let readerWindow = color(0x0b0c10)

    fileprivate typealias Pair = (light: Int, dark: Int)

    fileprivate init(window: Pair, sidebar: Pair, card: Pair, popover: Pair, text: Pair, accent: Pair, onAccent: Pair, accentText: Pair, red: Pair) {
        self.window = Self.color(window)
        self.sidebar = Color(nsColor: Self.color(sidebar))
        self.card = Color(nsColor: Self.color(card))
        self.popover = Color(nsColor: Self.color(popover))
        self.text = Color(nsColor: Self.color(text))
        self.accent = Color(nsColor: Self.color(accent))
        self.onAccent = Color(nsColor: Self.color(onAccent))
        self.accentText = Color(nsColor: Self.color(accentText))
        self.red = Color(nsColor: Self.color(red))
    }

    private static func color(_ value: Int) -> NSColor {
        NSColor(srgbRed: Double(value >> 16) / 255, green: Double(value >> 8 & 0xff) / 255, blue: Double(value & 0xff) / 255, alpha: 1)
    }

    private static func color(_ values: Pair) -> NSColor {
        let light = color(values.light), dark = color(values.dark)
        return NSColor(name: nil) { $0.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light }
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

    var colors: Palette { Self.palettes[self]! }

    private static let palettes: [Palette.Name: Palette] = [
        .system: Palette(window: (0xfafafb, 0x222226), sidebar: (0xebebed, 0x2e2e32), card: (0xffffff, 0x343437), popover: (0xffffff, 0x36363a),
                         text: (0x323237, 0xffffff), accent: (0x3584e4, 0x3584e4), onAccent: (0xffffff, 0xffffff), accentText: (0x0461be, 0x81d0ff),
                         red: (0xc30000, 0xff938c)),
        .catppuccin: Palette(window: (0xeff1f5, 0x1e1e2e), sidebar: (0xe6e9ef, 0x181825), card: (0xf8f9fb, 0x313244), popover: (0xf8f9fb, 0x313244),
                             text: (0x4c4f69, 0xcdd6f4), accent: (0x8839ef, 0xcba6f7), onAccent: (0xeff1f5, 0x11111b), accentText: (0x8839ef, 0xcba6f7),
                             red: (0xd20f39, 0xf38ba8)),
        .gruvbox: Palette(window: (0xfbf1c7, 0x282828), sidebar: (0xebdbb2, 0x1d2021), card: (0xf9f5d7, 0x3c3836), popover: (0xf9f5d7, 0x3c3836),
                          text: (0x3c3836, 0xebdbb2), accent: (0xd65d0e, 0xd65d0e), onAccent: (0xfbf1c7, 0xfbf1c7), accentText: (0xaf3a03, 0xfe8019),
                          red: (0x9d0006, 0xfb4934)),
        .nord: Palette(window: (0xeceff4, 0x2e3440), sidebar: (0xe5e9f0, 0x3b4252), card: (0xf8f9fb, 0x3b4252), popover: (0xf8f9fb, 0x434c5e),
                       text: (0x2e3440, 0xeceff4), accent: (0x5e81ac, 0x5e81ac), onAccent: (0xeceff4, 0xeceff4), accentText: (0x5e81ac, 0x88c0d0),
                       red: (0xbf616a, 0xbf616a)),
        .tokyoNight: Palette(window: (0xe1e2e7, 0x1a1b26), sidebar: (0xd0d5e3, 0x16161e), card: (0xeeeef1, 0x24283b), popover: (0xeeeef1, 0x24283b),
                             text: (0x3760bf, 0xc0caf5), accent: (0x2e7de9, 0x7aa2f7), onAccent: (0xffffff, 0x1a1b26), accentText: (0x2e7de9, 0x7aa2f7),
                             red: (0xf52a65, 0xf7768e)),
        .dracula: Palette(window: (0xfffbeb, 0x282a36), sidebar: (0xf5f0dc, 0x21222c), card: (0xfffdf5, 0x343746), popover: (0xfffdf5, 0x44475a),
                          text: (0x1f1f1f, 0xf8f8f2), accent: (0x644ac9, 0xbd93f9), onAccent: (0xfffbeb, 0x282a36), accentText: (0x644ac9, 0xbd93f9),
                          red: (0xcb3a2a, 0xff5555)),
    ]
}

extension EnvironmentValues {
    @Entry var palette = Palette.Name.system.colors
}

extension View {
    /// What the window, and each sheet and popover, starts from.
    func themed(_ palette: Palette) -> some View {
        environment(\.palette, palette).tint(palette.accent).foregroundStyle(palette.text).font(.base)
    }
}

/// The sizes of text of the Linux app.
extension Font {
    static let base = system(size: 14)
    static let small = system(size: 12)
    static let strong = system(size: 14, weight: .bold)
    static let subtitle = system(size: 17, weight: .bold)
    static let heading = system(size: 20, weight: .heavy)
    static let icon = system(size: 15, weight: .semibold)
}
