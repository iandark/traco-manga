//! Appearance: light/dark and color palettes, applied over libadwaita's color
//! variables. Each theme has a light and a dark variant; the one used follows
//! the effective style (including when it comes from the system).

use std::borrow::Cow;

use gtk::gdk;
use serde::{Deserialize, Serialize};

use crate::config;
use crate::i18n::mark;

#[derive(Serialize, Deserialize, Clone, Copy, PartialEq, Eq, Debug, Default)]
pub enum Scheme {
    System,
    Light,
    #[default]
    Dark,
}

impl Scheme {
    pub const ALL: [(Scheme, &str); 3] = [
        (Scheme::System, mark("Follow system")),
        (Scheme::Light, mark("Light")),
        (Scheme::Dark, mark("Dark")),
    ];
}

#[derive(Serialize, Deserialize, Clone, Copy, PartialEq, Eq, Debug, Default)]
pub enum Theme {
    #[default]
    System,
    Catppuccin,
    Gruvbox,
    Nord,
    TokyoNight,
    Dracula,
}

impl Theme {
    pub const ALL: [(Theme, &str); 6] = [
        (Theme::System, mark("System default")),
        (Theme::Catppuccin, "Catppuccin"),
        (Theme::Gruvbox, "Gruvbox"),
        (Theme::Nord, "Nord"),
        (Theme::TokyoNight, "Tokyo Night"),
        (Theme::Dracula, "Dracula"),
    ];

    /// `None` for the system default: libadwaita's colors and the system accent are kept.
    fn palette(self, dark: bool) -> Option<&'static Palette> {
        Some(match (self, dark) {
            (Theme::System, _) => return None,
            (Theme::Catppuccin, true) => &CATPPUCCIN_MOCHA,
            (Theme::Catppuccin, false) => &CATPPUCCIN_LATTE,
            (Theme::Gruvbox, true) => &GRUVBOX_DARK,
            (Theme::Gruvbox, false) => &GRUVBOX_LIGHT,
            (Theme::Nord, true) => &NORD_DARK,
            (Theme::Nord, false) => &NORD_LIGHT,
            (Theme::TokyoNight, true) => &TOKYO_NIGHT,
            (Theme::TokyoNight, false) => &TOKYO_NIGHT_DAY,
            (Theme::Dracula, true) => &DRACULA,
            (Theme::Dracula, false) => &ALUCARD,
        })
    }
}

struct Palette {
    window: &'static str,
    view: &'static str,
    header: &'static str,
    sidebar: &'static str,
    card: &'static str,
    popover: &'static str,
    fg: &'static str,
    /// Background of suggested buttons and selections.
    accent_bg: &'static str,
    accent_fg: &'static str,
    /// Accent used as a text color (links, brand titles).
    accent: &'static str,
    red: &'static str,
    green: &'static str,
    yellow: &'static str,
}

const CATPPUCCIN_MOCHA: Palette = Palette {
    window: "#1e1e2e",
    view: "#181825",
    header: "#181825",
    sidebar: "#181825",
    card: "#313244",
    popover: "#313244",
    fg: "#cdd6f4",
    accent_bg: "#cba6f7",
    accent_fg: "#11111b",
    accent: "#cba6f7",
    red: "#f38ba8",
    green: "#a6e3a1",
    yellow: "#f9e2af",
};

const CATPPUCCIN_LATTE: Palette = Palette {
    window: "#eff1f5",
    view: "#f5f6f9",
    header: "#e6e9ef",
    sidebar: "#e6e9ef",
    card: "#f8f9fb",
    popover: "#f8f9fb",
    fg: "#4c4f69",
    accent_bg: "#8839ef",
    accent_fg: "#eff1f5",
    accent: "#8839ef",
    red: "#d20f39",
    green: "#40a02b",
    yellow: "#df8e1d",
};

const GRUVBOX_DARK: Palette = Palette {
    window: "#282828",
    view: "#1d2021",
    header: "#1d2021",
    sidebar: "#1d2021",
    card: "#3c3836",
    popover: "#3c3836",
    fg: "#ebdbb2",
    accent_bg: "#d65d0e",
    accent_fg: "#fbf1c7",
    accent: "#fe8019",
    red: "#fb4934",
    green: "#b8bb26",
    yellow: "#fabd2f",
};

const GRUVBOX_LIGHT: Palette = Palette {
    window: "#fbf1c7",
    view: "#f9f5d7",
    header: "#ebdbb2",
    sidebar: "#ebdbb2",
    card: "#f9f5d7",
    popover: "#f9f5d7",
    fg: "#3c3836",
    accent_bg: "#d65d0e",
    accent_fg: "#fbf1c7",
    accent: "#af3a03",
    red: "#9d0006",
    green: "#79740e",
    yellow: "#b57614",
};

const NORD_DARK: Palette = Palette {
    window: "#2e3440",
    view: "#292e39",
    header: "#3b4252",
    sidebar: "#3b4252",
    card: "#3b4252",
    popover: "#434c5e",
    fg: "#eceff4",
    accent_bg: "#5e81ac",
    accent_fg: "#eceff4",
    accent: "#88c0d0",
    red: "#bf616a",
    green: "#a3be8c",
    yellow: "#ebcb8b",
};

const NORD_LIGHT: Palette = Palette {
    window: "#eceff4",
    view: "#f8f9fb",
    header: "#e5e9f0",
    sidebar: "#e5e9f0",
    card: "#f8f9fb",
    popover: "#f8f9fb",
    fg: "#2e3440",
    accent_bg: "#5e81ac",
    accent_fg: "#eceff4",
    accent: "#5e81ac",
    red: "#bf616a",
    green: "#6a8a52",
    yellow: "#b4862c",
};

const TOKYO_NIGHT: Palette = Palette {
    window: "#1a1b26",
    view: "#16161e",
    header: "#16161e",
    sidebar: "#16161e",
    card: "#24283b",
    popover: "#24283b",
    fg: "#c0caf5",
    accent_bg: "#7aa2f7",
    accent_fg: "#1a1b26",
    accent: "#7aa2f7",
    red: "#f7768e",
    green: "#9ece6a",
    yellow: "#e0af68",
};

const TOKYO_NIGHT_DAY: Palette = Palette {
    window: "#e1e2e7",
    view: "#e9e9ed",
    header: "#d0d5e3",
    sidebar: "#d0d5e3",
    card: "#eeeef1",
    popover: "#eeeef1",
    fg: "#3760bf",
    accent_bg: "#2e7de9",
    accent_fg: "#ffffff",
    accent: "#2e7de9",
    red: "#f52a65",
    green: "#587539",
    yellow: "#8c6c3e",
};

const DRACULA: Palette = Palette {
    window: "#282a36",
    view: "#21222c",
    header: "#21222c",
    sidebar: "#21222c",
    card: "#343746",
    popover: "#44475a",
    fg: "#f8f8f2",
    accent_bg: "#bd93f9",
    accent_fg: "#282a36",
    accent: "#bd93f9",
    red: "#ff5555",
    green: "#50fa7b",
    yellow: "#f1fa8c",
};

/// Dracula's official light variant.
const ALUCARD: Palette = Palette {
    window: "#fffbeb",
    view: "#fffdf5",
    header: "#f5f0dc",
    sidebar: "#f5f0dc",
    card: "#fffdf5",
    popover: "#fffdf5",
    fg: "#1f1f1f",
    accent_bg: "#644ac9",
    accent_fg: "#fffbeb",
    accent: "#644ac9",
    red: "#cb3a2a",
    green: "#14710a",
    yellow: "#846e15",
};

fn css(p: &Palette) -> String {
    let vars = [
        ("window-bg-color", p.window),
        ("window-fg-color", p.fg),
        ("view-bg-color", p.view),
        ("view-fg-color", p.fg),
        ("headerbar-bg-color", p.header),
        ("headerbar-fg-color", p.fg),
        ("headerbar-backdrop-color", p.header),
        ("sidebar-bg-color", p.sidebar),
        ("sidebar-fg-color", p.fg),
        ("sidebar-backdrop-color", p.sidebar),
        ("secondary-sidebar-bg-color", p.sidebar),
        ("secondary-sidebar-fg-color", p.fg),
        ("secondary-sidebar-backdrop-color", p.sidebar),
        ("card-bg-color", p.card),
        ("card-fg-color", p.fg),
        ("thumbnail-bg-color", p.card),
        ("thumbnail-fg-color", p.fg),
        ("popover-bg-color", p.popover),
        ("popover-fg-color", p.fg),
        ("dialog-bg-color", p.popover),
        ("dialog-fg-color", p.fg),
        ("accent-bg-color", p.accent_bg),
        ("accent-fg-color", p.accent_fg),
        ("accent-color", p.accent),
        ("destructive-bg-color", p.red),
        ("destructive-fg-color", p.window),
        ("destructive-color", p.red),
        ("error-bg-color", p.red),
        ("error-fg-color", p.window),
        ("error-color", p.red),
        ("success-bg-color", p.green),
        ("success-fg-color", p.window),
        ("success-color", p.green),
        ("warning-bg-color", p.yellow),
        ("warning-fg-color", p.window),
        ("warning-color", p.yellow),
    ];
    if has_css_variables() {
        let body: String = vars
            .iter()
            .map(|(k, v)| format!("  --{k}: {v};\n"))
            .collect();
        format!(":root {{\n{body}}}\n")
    } else {
        vars.iter()
            .map(|(k, v)| format!("@define-color {} {v};\n", k.replace('-', "_")))
            .collect()
    }
}

/// libadwaita 1.6 replaced its named colors (`@accent_color`) with CSS variables
/// (`var(--accent-color)`), with the same names.
fn has_css_variables() -> bool {
    (adw::major_version(), adw::minor_version()) >= (1, 6)
}

/// Adapts a stylesheet that uses libadwaita's variables to the version in use.
pub fn supported_css(css: &str) -> Cow<'_, str> {
    if has_css_variables() {
        Cow::Borrowed(css)
    } else {
        Cow::Owned(named_colors(css))
    }
}

fn named_colors(css: &str) -> String {
    let mut parts = css.split("var(--");
    let mut out = parts.next().unwrap_or_default().to_owned();
    for part in parts {
        let (name, rest) = part.split_once(')').unwrap_or((part, ""));
        out.push('@');
        out.push_str(&name.replace('-', "_"));
        out.push_str(rest);
    }
    out
}

thread_local! {
    static PROVIDER: gtk::CssProvider = gtk::CssProvider::new();
}

/// Registers the color provider and applies the saved appearance. Call at startup.
pub fn init() {
    let display = gdk::Display::default().expect("no display");
    PROVIDER.with(|p| {
        gtk::style_context_add_provider_for_display(
            &display,
            p,
            gtk::STYLE_PROVIDER_PRIORITY_APPLICATION,
        )
    });
    // The palette follows the effective style, which the system can change.
    adw::StyleManager::default().connect_dark_notify(|_| reload());
    apply();
}

/// Reapplies style and theme after a change in the preferences.
pub fn apply() {
    let scheme = match config::scheme() {
        Scheme::System => adw::ColorScheme::Default,
        Scheme::Light => adw::ColorScheme::ForceLight,
        Scheme::Dark => adw::ColorScheme::ForceDark,
    };
    adw::StyleManager::default().set_color_scheme(scheme);
    reload();
}

fn reload() {
    let dark = adw::StyleManager::default().is_dark();
    let css = config::theme().palette(dark).map(css).unwrap_or_default();
    PROVIDER.with(|p| p.load_from_string(&css));
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn variables_become_named_colors() {
        assert_eq!(
            named_colors(
                "a { color: var(--accent-color); background: alpha(var(--accent-bg-color), 0.2); }"
            ),
            "a { color: @accent_color; background: alpha(@accent_bg_color, 0.2); }"
        );
        assert!(!named_colors(include_str!("style.css")).contains("var("));
    }
}
