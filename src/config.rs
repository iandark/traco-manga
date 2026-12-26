//! Local app preferences, in `~/.config/traco/config.json`.

use std::cell::RefCell;
use std::collections::HashMap;
use std::path::PathBuf;

use serde::{Deserialize, Serialize};

use crate::i18n::{Lang, lang, t, tr};
use crate::theme::{Scheme, Theme};

#[derive(Serialize, Deserialize, Clone, Copy, PartialEq, Eq, Debug)]
pub enum Mode {
    Single,
    Double,
    Webtoon,
}

#[derive(Serialize, Deserialize, Clone, Copy, PartialEq, Eq, Debug)]
pub enum Direction {
    Ltr,
    Rtl,
}

/// Page fit in the paged modes, as in YACReader and MComix.
#[derive(Serialize, Deserialize, Clone, Copy, PartialEq, Eq, Debug, Default)]
pub enum Fit {
    /// Whole page visible.
    #[default]
    Page,
    Width,
    Height,
    /// One image pixel per screen pixel.
    Original,
}

#[derive(Serialize, Deserialize, Clone, Copy, Debug)]
pub struct ReaderPrefs {
    pub mode: Mode,
    pub direction: Direction,
}

pub const WEBTOON_WIDTH_MIN: i32 = 360;
pub const WEBTOON_WIDTH_MAX: i32 = 2400;

fn default_webtoon_width() -> i32 {
    760
}

#[derive(Serialize, Deserialize, Default)]
struct Config {
    #[serde(default = "default_webtoon_width")]
    webtoon_width: i32,
    #[serde(default)]
    reader: HashMap<i32, ReaderPrefs>,
    /// Languages of the sources and extensions shown. `None` = infer from the system.
    #[serde(default)]
    languages: Option<Vec<String>>,
    #[serde(default)]
    show_nsfw: bool,
    /// Manga removed from the history: entries read up to this instant (s) stay hidden.
    #[serde(default)]
    history_hidden: HashMap<i32, i64>,
    /// "Clear history": everything read up to this instant (s) stays hidden.
    #[serde(default)]
    history_cleared_at: i64,
    /// Mode and direction for local files (apply to all of them).
    #[serde(default)]
    file_reader: Option<ReaderPrefs>,
    /// Last page read in each local file, by path.
    #[serde(default)]
    file_progress: HashMap<String, usize>,
    #[serde(default)]
    fit: Fit,
    #[serde(default)]
    scheme: Scheme,
    #[serde(default)]
    theme: Theme,
}

thread_local! {
    static CONFIG: RefCell<Config> = RefCell::new(load());
    /// Off when the file exists but could not be read nor kept aside: saving would
    /// replace what may still be recovered.
    static WRITABLE: std::cell::Cell<bool> = const { std::cell::Cell::new(true) };
    /// Problems the user should know about, kept until the window can show them.
    static PROBLEMS: RefCell<Problems> = RefCell::default();
}

type Show = Box<dyn Fn(&str)>;

#[derive(Default)]
struct Problems {
    pending: Vec<String>,
    show: Option<Show>,
    /// A failed save was already shown: not again until one succeeds.
    save_failed: bool,
}

fn report(message: String) {
    eprintln!("traco: {message}");
    PROBLEMS.with_borrow_mut(|p| match &p.show {
        Some(show) => show(&message),
        None => p.pending.push(message),
    });
}

/// Shows the problems with the preferences file through `show`: those found so far,
/// and the ones to come.
pub fn on_problem(show: impl Fn(&str) + 'static) {
    let pending = PROBLEMS.with_borrow_mut(|p| {
        p.show = Some(Box::new(show));
        std::mem::take(&mut p.pending)
    });
    PROBLEMS.with_borrow(|p| {
        pending
            .iter()
            .for_each(|m| p.show.as_ref().expect("just set")(m))
    });
}

fn path() -> PathBuf {
    dirs::config_dir()
        .unwrap_or_else(|| PathBuf::from("."))
        .join("traco")
        .join("config.json")
}

fn load() -> Config {
    let (config, loaded) = load_from(&path());
    WRITABLE.set(loaded.writable);
    if let Some(problem) = loaded.problem {
        report(problem);
    }
    config
}

struct Loaded {
    /// Whether saving may replace the file.
    writable: bool,
    problem: Option<String>,
}

/// Reads the preferences at `path`. A missing file gives the defaults; an invalid one
/// is renamed to a name of its own, so that saving does not destroy it; one that cannot
/// be read, or renamed, makes the preferences read-only for this run.
fn load_from(path: &std::path::Path) -> (Config, Loaded) {
    let defaults = || Config {
        webtoon_width: default_webtoon_width(),
        ..Default::default()
    };
    let fine = Loaded {
        writable: true,
        problem: None,
    };
    let text = match std::fs::read_to_string(path) {
        Ok(text) => text,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return (defaults(), fine),
        Err(e) => {
            let problem = tr!(
                "Could not read the preferences ({e}); changes will not be saved until Traçô restarts",
                e
            );
            return (
                defaults(),
                Loaded {
                    writable: false,
                    problem: Some(problem),
                },
            );
        }
    };
    let e = match serde_json::from_str(&text) {
        Ok(config) => return (config, fine),
        Err(e) => e,
    };
    let kept = (0..100)
        .map(|n| unique_name(path, "broken", n))
        .find(|p| !p.exists());
    match kept.map(|kept| std::fs::rename(path, &kept).map(|()| kept)) {
        Some(Ok(kept)) => {
            let problem = tr!(
                "The preferences were invalid ({e}) and were reset; the old file was kept as {kept}",
                e,
                kept = kept.display()
            );
            (
                defaults(),
                Loaded {
                    writable: true,
                    problem: Some(problem),
                },
            )
        }
        Some(Err(rename)) => {
            let problem = tr!(
                "The preferences are invalid ({e}) and could not be kept aside ({rename}); changes will not be saved until Traçô restarts",
                e,
                rename
            );
            (
                defaults(),
                Loaded {
                    writable: false,
                    problem: Some(problem),
                },
            )
        }
        None => {
            let problem = tr!(
                "The preferences are invalid ({e}); changes will not be saved until Traçô restarts",
                e
            );
            (
                defaults(),
                Loaded {
                    writable: false,
                    problem: Some(problem),
                },
            )
        }
    }
}

/// `config.json.broken-<seconds>[-n]`: a name no earlier copy has.
fn unique_name(path: &std::path::Path, what: &str, n: u32) -> PathBuf {
    let name = path.file_name().unwrap_or_default().to_string_lossy();
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0, |d| d.as_secs());
    let suffix = if n == 0 {
        String::new()
    } else {
        format!("-{n}")
    };
    path.with_file_name(format!("{name}.{what}-{now}{suffix}"))
}

fn save(config: &Config) {
    if !WRITABLE.get() {
        return;
    }
    let path = path();
    let result = serde_json::to_vec_pretty(config)
        .map_err(std::io::Error::other)
        .and_then(|json| write_atomic(&path, &json));
    match result {
        Ok(()) => PROBLEMS.with_borrow_mut(|p| p.save_failed = false),
        Err(e) => {
            // Saved again at every page turned: shown once, until a save works again.
            if !PROBLEMS.with_borrow_mut(|p| std::mem::replace(&mut p.save_failed, true)) {
                report(tr!("Could not save the preferences: {e}", e));
            }
        }
    }
}

/// Writes through a temporary file in the same folder and then renames it, so a crash
/// or a full disk leaves either the old contents or the new ones, never half a file.
pub fn write_atomic(path: &std::path::Path, bytes: &[u8]) -> std::io::Result<()> {
    use std::io::Write;
    let dir = path
        .parent()
        .filter(|d| !d.as_os_str().is_empty())
        .unwrap_or(std::path::Path::new("."));
    std::fs::create_dir_all(dir)?;
    let name = path
        .file_name()
        .ok_or_else(|| std::io::Error::other("not a file path"))?;
    // Each write its own temporary file, also within the same process.
    static WRITES: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
    let write = WRITES.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
    let temp = dir.join(format!(
        ".{}.{}.{write}.tmp",
        name.to_string_lossy(),
        std::process::id()
    ));
    let written = (|| {
        let mut file = std::fs::File::create(&temp)?;
        file.write_all(bytes)?;
        file.sync_all()?;
        std::fs::rename(&temp, path)
    })();
    if written.is_err() {
        let _ = std::fs::remove_file(&temp);
    }
    written?;
    // The rename itself survives a crash only once the folder is on disk.
    if let Ok(dir) = std::fs::File::open(dir) {
        let _ = dir.sync_all();
    }
    Ok(())
}

/// Preference saved for the manga or, failing that, a guess from its genres:
/// manhwa/manhua/webtoon in continuous scrolling, manga right to left.
pub fn reader_prefs(manga_id: i32, genres: &[String]) -> ReaderPrefs {
    if let Some(p) = CONFIG.with_borrow(|c| c.reader.get(&manga_id).copied()) {
        return p;
    }
    let vertical = genres.iter().any(|g| {
        let g = g.to_lowercase();
        ["manhwa", "manhua", "webtoon", "long strip", "full color"]
            .iter()
            .any(|k| g.contains(k))
    });
    if vertical {
        ReaderPrefs {
            mode: Mode::Webtoon,
            direction: Direction::Ltr,
        }
    } else {
        ReaderPrefs {
            mode: Mode::Single,
            direction: Direction::Rtl,
        }
    }
}

pub fn set_reader_prefs(manga_id: i32, prefs: ReaderPrefs) {
    CONFIG.with_borrow_mut(|c| {
        c.reader.insert(manga_id, prefs);
        save(c);
    });
}

/// Local comics: single page, left to right, until the user changes it.
pub fn file_reader_prefs() -> ReaderPrefs {
    CONFIG
        .with_borrow(|c| c.file_reader)
        .unwrap_or(ReaderPrefs {
            mode: Mode::Single,
            direction: Direction::Ltr,
        })
}

pub fn set_file_reader_prefs(prefs: ReaderPrefs) {
    CONFIG.with_borrow_mut(|c| {
        c.file_reader = Some(prefs);
        save(c);
    });
}

pub fn file_progress(key: &str) -> Option<usize> {
    CONFIG.with_borrow(|c| c.file_progress.get(key).copied())
}

pub fn set_file_progress(key: &str, page: usize) {
    CONFIG.with_borrow_mut(|c| {
        c.file_progress.insert(key.to_owned(), page);
        save(c);
    });
}

pub fn fit() -> Fit {
    CONFIG.with_borrow(|c| c.fit)
}

pub fn set_fit(fit: Fit) {
    CONFIG.with_borrow_mut(|c| {
        c.fit = fit;
        save(c);
    });
}

pub fn webtoon_width() -> i32 {
    CONFIG.with_borrow(|c| c.webtoon_width.clamp(WEBTOON_WIDTH_MIN, WEBTOON_WIDTH_MAX))
}

pub fn set_webtoon_width(width: i32) {
    CONFIG.with_borrow_mut(|c| {
        c.webtoon_width = width.clamp(WEBTOON_WIDTH_MIN, WEBTOON_WIDTH_MAX);
        save(c);
    });
}

/// Languages that always show: multilingual extensions and the local source.
pub const ALWAYS_SHOWN_LANGS: &[&str] = &["all", "other", "localsourcelang"];

/// Default: the interface language, English and the system language, if different.
fn default_languages() -> Vec<String> {
    let interface: &[&str] = match lang() {
        Lang::Pt => &["pt-BR", "pt", "en"],
        Lang::Es => &["es", "es-419", "en"],
        Lang::En => &["en"],
    };
    let mut langs: Vec<String> = interface.iter().map(|&l| l.to_owned()).collect();
    let system = std::env::var("LANG").unwrap_or_default().to_lowercase();
    if let Some(code) = system
        .split(['_', '.'])
        .next()
        .filter(|c| c.len() == 2 && !interface.contains(c))
    {
        langs.push(code.to_owned());
    }
    langs
}

pub fn languages() -> Vec<String> {
    CONFIG
        .with_borrow(|c| c.languages.clone())
        .unwrap_or_else(default_languages)
}

pub fn set_languages(langs: Vec<String>) {
    CONFIG.with_borrow_mut(|c| {
        c.languages = Some(langs);
        save(c);
    });
}

pub fn language_enabled(lang: &str) -> bool {
    ALWAYS_SHOWN_LANGS.contains(&lang) || languages().iter().any(|l| l == lang)
}

pub fn show_nsfw() -> bool {
    CONFIG.with_borrow(|c| c.show_nsfw)
}

pub fn set_show_nsfw(show: bool) {
    CONFIG.with_borrow_mut(|c| {
        c.show_nsfw = show;
        save(c);
    });
}

/// Language name, in the interface language, for common codes; others stay as the code.
pub fn language_name(code: &str) -> String {
    let name = match code {
        "all" => t("Multilingual"),
        "other" => t("Other"),
        "localsourcelang" => t("Local"),
        "en" => t("English"),
        "pt-BR" => t("Portuguese (Brazil)"),
        "pt" => t("Portuguese"),
        "es" => t("Spanish"),
        "es-419" => t("Spanish (Latin America)"),
        "ja" => t("Japanese"),
        "ko" => t("Korean"),
        "zh" => t("Chinese"),
        "zh-Hans" => t("Chinese (Simplified)"),
        "zh-Hant" => t("Chinese (Traditional)"),
        "fr" => t("French"),
        "de" => t("German"),
        "it" => t("Italian"),
        "ru" => t("Russian"),
        "id" => t("Indonesian"),
        "tr" => t("Turkish"),
        "vi" => t("Vietnamese"),
        "ar" => t("Arabic"),
        "th" => t("Thai"),
        "uk" => t("Ukrainian"),
        "pl" => t("Polish"),
        "ca" => t("Catalan"),
        "bg" => t("Bulgarian"),
        "cs" => t("Czech"),
        "hi" => t("Hindi"),
        "fil" => t("Filipino"),
        _ => return code.to_owned(),
    };
    name.to_owned()
}

/// The server does not delete history; "remove" only hides the reads made so far.
pub fn history_visible(manga_id: i32, last_read_at: i64) -> bool {
    history_filter()(manga_id, last_read_at)
}

/// `history_visible` as it is now, for use off the UI thread.
pub fn history_filter() -> impl Fn(i32, i64) -> bool + Send + 'static {
    let (cleared_at, hidden) =
        CONFIG.with_borrow(|c| (c.history_cleared_at, c.history_hidden.clone()));
    move |manga_id, last_read_at| {
        last_read_at > cleared_at && hidden.get(&manga_id).is_none_or(|&t| last_read_at > t)
    }
}

pub fn hide_history(manga_id: i32, until: i64) {
    CONFIG.with_borrow_mut(|c| {
        c.history_hidden.insert(manga_id, until);
        save(c);
    });
}

pub fn clear_history(until: i64) {
    CONFIG.with_borrow_mut(|c| {
        c.history_cleared_at = until;
        c.history_hidden.clear();
        save(c);
    });
}

pub fn scheme() -> Scheme {
    CONFIG.with_borrow(|c| c.scheme)
}

pub fn set_scheme(scheme: Scheme) {
    CONFIG.with_borrow_mut(|c| {
        c.scheme = scheme;
        save(c);
    });
}

pub fn theme() -> Theme {
    CONFIG.with_borrow(|c| c.theme)
}

pub fn set_theme(theme: Theme) {
    CONFIG.with_borrow_mut(|c| {
        c.theme = theme;
        save(c);
    });
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn preferences_that_cannot_be_used_are_not_overwritten() {
        use std::os::unix::fs::PermissionsExt;
        let dir = std::env::temp_dir().join(format!("traco-config-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let file = dir.join("config.json");

        let (_, loaded) = load_from(&file);
        assert!(
            loaded.writable && loaded.problem.is_none(),
            "missing: defaults"
        );

        // Invalid: kept under a name of its own, twice without losing the first copy.
        for _ in 0..2 {
            std::fs::write(&file, b"{ not json").unwrap();
            let (_, loaded) = load_from(&file);
            assert!(loaded.writable && loaded.problem.is_some());
            assert!(!file.exists());
        }
        let kept: Vec<_> = std::fs::read_dir(&dir)
            .unwrap()
            .map(|e| e.unwrap().path())
            .collect();
        assert_eq!(kept.len(), 2, "{kept:?}");
        assert!(
            kept.iter()
                .all(|p| std::fs::read(p).unwrap() == b"{ not json")
        );

        // Unreadable (a folder in its place): read-only.
        std::fs::create_dir(&file).unwrap();
        let (_, loaded) = load_from(&file);
        assert!(!loaded.writable && loaded.problem.is_some());
        std::fs::remove_dir(&file).unwrap();

        // Invalid, in a folder where it cannot be renamed: read-only, and left as it was.
        std::fs::write(&file, b"{ not json").unwrap();
        std::fs::set_permissions(&dir, std::fs::Permissions::from_mode(0o500)).unwrap();
        let renamed = std::fs::rename(&file, dir.join("probe")).is_ok();
        if !renamed {
            let (_, loaded) = load_from(&file);
            assert!(!loaded.writable && loaded.problem.is_some());
            assert_eq!(std::fs::read(&file).unwrap(), b"{ not json");
        }
        std::fs::set_permissions(&dir, std::fs::Permissions::from_mode(0o700)).unwrap();
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn concurrent_writes_use_their_own_temporary_files() {
        let dir = std::env::temp_dir().join(format!("traco-concurrent-{}", std::process::id()));
        let file = dir.join("config.json");
        std::thread::scope(|s| {
            for i in 0..8 {
                let file = &file;
                s.spawn(move || {
                    for _ in 0..50 {
                        write_atomic(file, format!("{i}").repeat(1000).as_bytes()).unwrap();
                    }
                });
            }
        });
        let text = std::fs::read_to_string(&file).unwrap();
        assert!(text.len() == 1000 && text.chars().all(|c| c == text.chars().next().unwrap()));
        assert_eq!(
            std::fs::read_dir(&dir).unwrap().count(),
            1,
            "no temporary file left"
        );
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn atomic_write_replaces_and_leaves_no_temporary_file() {
        let dir = std::env::temp_dir().join(format!("traco-atomic-{}", std::process::id()));
        let file = dir.join("config.json");
        write_atomic(&file, b"old").unwrap();
        write_atomic(&file, b"new").unwrap();
        assert_eq!(std::fs::read(&file).unwrap(), b"new");
        assert_eq!(std::fs::read_dir(&dir).unwrap().count(), 1);
        // A failed rename (onto a folder) keeps the old contents and cleans up.
        let target = dir.join("folder");
        std::fs::create_dir(&target).unwrap();
        std::fs::write(target.join("inside"), b"kept").unwrap();
        assert!(write_atomic(&target, b"x").is_err());
        assert_eq!(std::fs::read(target.join("inside")).unwrap(), b"kept");
        assert_eq!(std::fs::read_dir(&dir).unwrap().count(), 2);
        std::fs::remove_dir_all(&dir).unwrap();
    }
}
