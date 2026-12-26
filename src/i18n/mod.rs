//! Interface language: English, Portuguese or Spanish, following the system.
//!
//! Texts are written in English in the code and act as keys to the catalog
//! (`catalog.rs`), embedded in the binary. New interface text: `t("…")`, or
//! `tr!("… {name}", name)` when there are values, plus its translations in the
//! catalog. The tests fail if any is missing.

mod catalog;

use std::collections::HashMap;
use std::fmt::Display;
use std::sync::OnceLock;

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Lang {
    Pt,
    En,
    Es,
}

/// Interface language, decided once per run.
pub fn lang() -> Lang {
    // Tests compare texts in English, on any machine.
    if cfg!(test) {
        return Lang::En;
    }
    static LANG: OnceLock<Lang> = OnceLock::new();
    // Follows LANGUAGE, LC_ALL, LC_MESSAGES and LANG, in that order, like gettext.
    *LANG.get_or_init(|| pick(gtk::glib::language_names().iter().map(|n| n.as_str())))
}

/// First supported language among the preferred ones; if there is none, English.
fn pick<'a>(names: impl IntoIterator<Item = &'a str>) -> Lang {
    names
        .into_iter()
        .find_map(|name| match name.split(['_', '-', '.', '@']).next()? {
            "pt" => Some(Lang::Pt),
            "en" => Some(Lang::En),
            "es" => Some(Lang::Es),
            _ => None,
        })
        .unwrap_or(Lang::En)
}

/// Text in the interface language. Without a translation, returns the text itself.
pub fn t(text: &'static str) -> &'static str {
    translate(text, lang())
}

fn translate(text: &'static str, lang: Lang) -> &'static str {
    static INDEX: OnceLock<HashMap<&str, (&str, &str)>> = OnceLock::new();
    if lang == Lang::En {
        return text;
    }
    let index = INDEX.get_or_init(|| {
        catalog::CATALOG
            .iter()
            .map(|&(en, pt, es)| (en, (pt, es)))
            .collect()
    });
    match (index.get(text), lang) {
        (Some((pt, _)), Lang::Pt) => pt,
        (Some((_, es)), Lang::Es) => es,
        _ => text,
    }
}

/// Marks the text of a constant, translated with `t` only when displayed.
pub const fn mark(text: &'static str) -> &'static str {
    text
}

/// Replaces each `{name}` with its value. Single pass: braces inside the values
/// (a manga title, for example) are not interpreted.
pub fn fill(template: &str, args: &[(&str, &dyn Display)]) -> String {
    let mut out = String::with_capacity(template.len() + 16);
    let mut rest = template;
    while let Some((before, after)) = rest.split_once('{') {
        let Some((name, tail)) = after.split_once('}') else {
            break;
        };
        out.push_str(before);
        match args.iter().find(|(n, _)| *n == name) {
            Some((_, value)) => out.push_str(&value.to_string()),
            None => out.push_str(&format!("{{{name}}}")),
        }
        rest = tail;
    }
    out.push_str(rest);
    out
}

/// `t` with values: `tr!("Error: {e}", e)` or `tr!("Page {n}", n = page + 1)`.
macro_rules! tr {
    (@value $name:ident) => { &$name };
    (@value $name:ident $value:expr) => { &$value };
    ($text:literal $(, $name:ident $(= $value:expr)?)+ $(,)?) => {
        $crate::i18n::fill(
            $crate::i18n::t($text),
            &[$((stringify!($name), $crate::i18n::tr!(@value $name $($value)?))),+],
        )
    };
}
pub(crate) use tr;

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::BTreeSet;
    use std::path::Path;

    #[test]
    fn picks_interface_language() {
        assert_eq!(pick(["pt_BR.UTF-8", "pt_BR", "pt", "C"]), Lang::Pt);
        assert_eq!(pick(["pt_PT", "C"]), Lang::Pt);
        assert_eq!(pick(["es_AR.UTF-8", "es_AR", "es", "C"]), Lang::Es);
        assert_eq!(pick(["en_US", "en", "C"]), Lang::En);
        // Neither Portuguese nor Spanish: English.
        assert_eq!(pick(["fr_FR.UTF-8", "fr", "C"]), Lang::En);
        assert_eq!(pick(["C"]), Lang::En);
        // The user's order of preference (LANGUAGE) applies.
        assert_eq!(pick(["en_GB", "en", "pt", "C"]), Lang::En);
    }

    #[test]
    fn fills_values_once() {
        assert_eq!(fill("{a} of {b}", &[("a", &1), ("b", &"{a}")]), "1 of {a}");
        let n = 3;
        assert_eq!(tr!("{n} days ago", n), "3 days ago");
        assert_eq!(tr!("{n} days ago", n = n + 1), "4 days ago");
    }

    #[test]
    fn translates() {
        assert_eq!(translate("Library", Lang::En), "Library");
        assert_eq!(translate("Library", Lang::Pt), "Biblioteca");
        assert_eq!(translate("Settings", Lang::Es), "Ajustes");
        assert_eq!(translate("Catppuccin", Lang::Pt), "Catppuccin");
    }

    fn placeholders(text: &str) -> BTreeSet<&str> {
        text.split('{')
            .skip(1)
            .filter_map(|p| p.split_once('}'))
            .map(|(name, _)| name)
            .collect()
    }

    #[test]
    fn catalog_is_consistent() {
        let mut seen = BTreeSet::new();
        for (en, pt, es) in catalog::CATALOG {
            assert!(seen.insert(en), "duplicate: {en}");
            for text in [pt, es] {
                assert!(!text.is_empty(), "missing translation: {en}");
                assert_eq!(
                    placeholders(en),
                    placeholders(text),
                    "different values: {en}"
                );
                assert_eq!(
                    en.matches('<').count(),
                    text.matches('<').count(),
                    "different markup: {en}"
                );
            }
        }
    }

    /// Texts passed to `t`, `tr!` and `mark` in the code.
    fn used_texts(source: &str, out: &mut BTreeSet<String>) {
        for call in ["t(", "tr!(", "mark("] {
            for (at, _) in source.match_indices(call) {
                if source[..at].ends_with(|c: char| c.is_alphanumeric() || c == '_') {
                    continue;
                }
                let arg = source[at + call.len()..].trim_start();
                if let Some((text, _)) = arg.strip_prefix('"').and_then(|a| a.split_once('"')) {
                    out.insert(text.to_owned());
                }
            }
        }
    }

    #[test]
    fn catalog_matches_the_code() {
        let mut used = BTreeSet::new();
        for entry in std::fs::read_dir(Path::new(env!("CARGO_MANIFEST_DIR")).join("src")).unwrap() {
            let path = entry.unwrap().path();
            if path.extension().is_some_and(|e| e == "rs") {
                used_texts(&std::fs::read_to_string(path).unwrap(), &mut used);
            }
        }
        let known: BTreeSet<String> = catalog::CATALOG
            .iter()
            .map(|(en, _, _)| (*en).to_owned())
            .collect();
        let missing: Vec<_> = used.difference(&known).collect();
        assert!(missing.is_empty(), "missing from catalog.rs: {missing:#?}");
        let unused: Vec<_> = known.difference(&used).collect();
        assert!(unused.is_empty(), "unused in catalog.rs: {unused:#?}");
    }
}
