//! Local files opened in the reader: comic archives (CBZ, CBR, CB7, CBT and the
//! equivalent ZIP, RAR, 7z and TAR), PDF, image folders and single images — the
//! formats that YACReader and MComix read.
//!
//! Archives are extracted all at once to a temporary folder (only the images,
//! with sequential names): in solid formats such as RAR and 7z a page cannot be
//! read without decompressing the previous ones. The folder is deleted when the
//! `Book` is dropped.

use std::cmp::Ordering;
use std::fs::{self, File};
use std::io::{BufWriter, Write};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::atomic::{AtomicU32, AtomicUsize, Ordering as AtomicOrdering};

use compress_tools::{ArchiveContents, ArchiveIteratorBuilder};
use gtk::glib;

use crate::i18n::tr;
use crate::images::PageRef;

/// Extensions accepted in the file chooser and when opening from the command line.
pub const ARCHIVE_EXTENSIONS: &[&str] =
    &["cbz", "zip", "cbr", "rar", "cb7", "7z", "cbt", "tar", "pdf"];
pub const IMAGE_EXTENSIONS: &[&str] = &["jpg", "jpeg", "png", "webp", "gif", "bmp", "tif", "tiff"];

pub struct Book {
    pub title: String,
    pub pages: Vec<PageRef>,
    /// Initial page: the chosen image when a single image is opened.
    pub start: usize,
    /// Key of the saved progress: the path of the opened file or folder.
    pub key: String,
    temp: Option<PathBuf>,
}

impl Drop for Book {
    fn drop(&mut self) {
        if let Some(dir) = &self.temp {
            let _ = fs::remove_dir_all(dir);
        }
    }
}

fn extension(path: &str) -> String {
    Path::new(path)
        .extension()
        .and_then(|e| e.to_str())
        .unwrap_or_default()
        .to_lowercase()
}

pub fn is_image(path: &str) -> bool {
    IMAGE_EXTENSIONS.contains(&extension(path).as_str())
}

/// Common junk in archives: macOS metadata and hidden files.
fn is_hidden(path: &str) -> bool {
    // "." and ".." are just path (entries like "./p1.jpg" are common in TAR and 7z).
    path.split('/')
        .any(|c| (c.starts_with('.') && c != "." && c != "..") || c == "__MACOSX")
}

/// Natural order ("2.jpg" before "10.jpg"), case-insensitive.
fn natural_cmp(a: &str, b: &str) -> Ordering {
    let (mut a, mut b) = (a.chars().peekable(), b.chars().peekable());
    loop {
        match (a.peek().copied(), b.peek().copied()) {
            (None, None) => return Ordering::Equal,
            (None, Some(_)) => return Ordering::Less,
            (Some(_), None) => return Ordering::Greater,
            (Some(x), Some(y)) if x.is_ascii_digit() && y.is_ascii_digit() => {
                let take = |it: &mut std::iter::Peekable<std::str::Chars>| {
                    let mut n = String::new();
                    while let Some(c) = it.next_if(char::is_ascii_digit) {
                        n.push(c);
                    }
                    n
                };
                let (na, nb) = (take(&mut a), take(&mut b));
                let (ta, tb) = (na.trim_start_matches('0'), nb.trim_start_matches('0'));
                let ord = ta.len().cmp(&tb.len()).then_with(|| ta.cmp(tb));
                if ord != Ordering::Equal {
                    return ord;
                }
            }
            (Some(x), Some(y)) => {
                let ord = x.to_lowercase().cmp(y.to_lowercase());
                if ord != Ordering::Equal {
                    return ord;
                }
                a.next();
                b.next();
            }
        }
    }
}

fn temp_root() -> PathBuf {
    glib::user_cache_dir().join("traco").join("books")
}

/// Deletes extractions left over from a run that was killed.
pub fn clean_temp() {
    let _ = fs::remove_dir_all(temp_root());
}

fn new_temp_dir() -> Result<PathBuf, String> {
    static NEXT: AtomicU32 = AtomicU32::new(0);
    let dir = temp_root().join(format!(
        "{}-{}",
        std::process::id(),
        NEXT.fetch_add(1, AtomicOrdering::Relaxed)
    ));
    fs::create_dir_all(&dir).map_err(|e| tr!("Could not create the temporary folder: {e}", e))?;
    Ok(dir)
}

/// Says whether the caller stopped wanting the result (the reader closed or moved on).
pub type Cancelled = Arc<dyn Fn() -> bool + Send + Sync>;

/// Opens a file or folder. Blocks: call it off the UI thread. Stops early, with an
/// error nobody will see, once `cancelled` says so.
pub fn open(path: &Path, cancelled: &Cancelled) -> Result<Book, String> {
    let title = path
        .file_stem()
        .or(path.file_name())
        .map(|n| n.to_string_lossy().into_owned())
        .unwrap_or_default();
    let key = path.to_string_lossy().into_owned();
    let book = |pages: Vec<PageRef>, start, temp| Book {
        title: title.clone(),
        pages,
        start,
        key: key.clone(),
        temp,
    };

    if path.is_dir() {
        return Ok(book(
            images_in(path)?.into_iter().map(PageRef::File).collect(),
            0,
            None,
        ));
    }
    let name = path.to_string_lossy();
    if is_image(&name) {
        // Single image: opens its folder starting at that image. Without access to
        // the folder (Flatpak portal), only the image is used.
        let images = path
            .parent()
            .and_then(|dir| images_in(dir).ok())
            .unwrap_or_default();
        let start = images.iter().position(|p| p == path);
        return Ok(match start {
            Some(start) => book(images.into_iter().map(PageRef::File).collect(), start, None),
            None => book(vec![PageRef::File(path.to_owned())], 0, None),
        });
    }
    if extension(&name) == "pdf" {
        let count = crate::pdf::page_count(path, &**cancelled).map_err(|e| {
            tr!(
                "Could not open the PDF: {e}",
                e = e.message().unwrap_or_default()
            )
        })?;
        let shared: Arc<Path> = Arc::from(path);
        let pages = (0..count)
            .map(|i| PageRef::Pdf(shared.clone(), i))
            .collect();
        return Ok(book(pages, 0, None));
    }
    // Any other file goes to libarchive, which detects the format from the
    // contents: a .cbr that is really a ZIP (common) opens normally.
    let temp = new_temp_dir()?;
    match extract_within(path, &temp, LIMITS, cancelled) {
        Ok(images) => Ok(book(
            images.into_iter().map(PageRef::File).collect(),
            0,
            Some(temp),
        )),
        Err(e) => {
            let _ = fs::remove_dir_all(&temp);
            Err(e)
        }
    }
}

fn images_in(dir: &Path) -> Result<Vec<PathBuf>, String> {
    let mut images: Vec<PathBuf> = fs::read_dir(dir)
        .map_err(|e| e.to_string())?
        .filter_map(|e| e.ok().map(|e| e.path()))
        .filter(|p| {
            p.is_file()
                && p.file_name().is_some_and(|n| {
                    is_image(&n.to_string_lossy()) && !is_hidden(&n.to_string_lossy())
                })
        })
        .collect();
    images.sort_by(|a, b| natural_cmp(&a.to_string_lossy(), &b.to_string_lossy()));
    Ok(images)
}

/// How much an archive may extract. A small file can expand to a huge one (a
/// "zip bomb") or hold millions of entries; these bound the disk and time used,
/// far above any real comic.
#[derive(Clone, Copy)]
struct Limits {
    images: usize,
    image_bytes: u64,
    total_bytes: u64,
    /// Entries examined, images or not: walking millions of empty entries takes time too.
    entries: usize,
}

const LIMITS: Limits = Limits {
    images: 20_000,
    image_bytes: 256 << 20,
    total_bytes: 8 << 30,
    entries: 100_000,
};

/// Counts what was extracted so far against the limits.
struct Budget {
    limits: Limits,
    images: usize,
    image_bytes: u64,
    total_bytes: u64,
}

impl Budget {
    fn new(limits: Limits) -> Self {
        Self {
            limits,
            images: 0,
            image_bytes: 0,
            total_bytes: 0,
        }
    }

    fn start_image(&mut self) -> Result<(), String> {
        self.images += 1;
        self.image_bytes = 0;
        if self.images > self.limits.images {
            return Err(tr!(
                "The file has more than {n} images",
                n = self.limits.images
            ));
        }
        Ok(())
    }

    fn add(&mut self, bytes: usize) -> Result<(), String> {
        self.image_bytes += bytes as u64;
        self.total_bytes += bytes as u64;
        if self.image_bytes > self.limits.image_bytes || self.total_bytes > self.limits.total_bytes
        {
            return Err(tr!(
                "The file is too large once extracted (over {gb} GB)",
                gb = self.limits.total_bytes >> 30
            ));
        }
        Ok(())
    }
}

/// Extracts the images in `path` to `dir` with sequential names (the original
/// name never becomes a path on disk) and returns them in natural order. On error
/// the caller deletes `dir`.
fn extract_within(
    path: &Path,
    dir: &Path,
    limits: Limits,
    cancelled: &Cancelled,
) -> Result<Vec<PathBuf>, String> {
    let mut budget = Budget::new(limits);
    let file = File::open(path).map_err(|e| e.to_string())?;
    // libarchive skips the entries the filter rejects without returning. Once cancelled,
    // or past the limit of entries, the filter takes the next entry, so that the loop
    // below sees it and stops, instead of walking the rest of the archive.
    let examined = Arc::new(AtomicUsize::new(0));
    let stop = {
        let (examined, cancelled) = (examined.clone(), cancelled.clone());
        move || cancelled() || examined.load(AtomicOrdering::Relaxed) > limits.entries
    };
    let entries = ArchiveIteratorBuilder::new(file)
        .filter({
            let (examined, stop) = (examined.clone(), stop.clone());
            move |name, _| {
                examined.fetch_add(1, AtomicOrdering::Relaxed);
                stop() || (is_image(name) && !is_hidden(name))
            }
        })
        .build()
        .map_err(|e| tr!("Unrecognized format: {e}", e))?;
    let mut images: Vec<(String, PathBuf)> = Vec::new();
    let mut out: Option<BufWriter<File>> = None;
    for content in entries {
        if cancelled() {
            return Err("cancelled".into());
        }
        match content {
            ArchiveContents::StartOfEntry(name, _) => {
                if stop() {
                    return Err(tr!(
                        "The file has more than {n} entries",
                        n = limits.entries
                    ));
                }
                budget.start_image()?;
                let target = dir.join(format!("{:05}.{}", images.len(), extension(&name)));
                out = Some(BufWriter::new(
                    File::create(&target).map_err(|e| e.to_string())?,
                ));
                images.push((name, target));
            }
            ArchiveContents::DataChunk(data) => {
                if let Some(out) = out.as_mut() {
                    budget.add(data.len())?;
                    out.write_all(&data).map_err(|e| e.to_string())?;
                }
            }
            ArchiveContents::EndOfEntry => {
                if let Some(mut out) = out.take() {
                    out.flush().map_err(|e| e.to_string())?;
                }
            }
            ArchiveContents::Err(e) => {
                return Err(tr!("Corrupted or password-protected file: {e}", e));
            }
        }
    }
    images.sort_by(|a, b| natural_cmp(&a.0, &b.0));
    Ok(images.into_iter().map(|(_, p)| p).collect())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn natural_order() {
        let mut names = vec![
            "p10.jpg",
            "p2.jpg",
            "P1.jpg",
            "p02b.jpg",
            "cap 3/01.png",
            "cap 10/01.png",
        ];
        names.sort_by(|a, b| natural_cmp(a, b));
        assert_eq!(
            names,
            [
                "cap 3/01.png",
                "cap 10/01.png",
                "P1.jpg",
                "p2.jpg",
                "p02b.jpg",
                "p10.jpg"
            ]
        );
    }

    /// A TAR file with these entries, enough for libarchive.
    fn tar(entries: &[(&str, usize)]) -> Vec<u8> {
        let mut out = Vec::new();
        for (name, size) in entries {
            let mut header = [0u8; 512];
            header[..name.len()].copy_from_slice(name.as_bytes());
            header[100..107].copy_from_slice(b"0000644");
            header[124..135].copy_from_slice(format!("{size:011o}").as_bytes());
            header[136..147].copy_from_slice(b"00000000000");
            header[156] = b'0';
            header[257..263].copy_from_slice(b"ustar\0");
            header[263..265].copy_from_slice(b"00");
            header[148..156].copy_from_slice(b"        ");
            let sum: u32 = header.iter().map(|&b| u32::from(b)).sum();
            header[148..155].copy_from_slice(format!("{sum:06o}\0").as_bytes());
            out.extend_from_slice(&header);
            out.extend(std::iter::repeat_n(b'x', *size));
            out.extend(std::iter::repeat_n(0, (512 - size % 512) % 512));
        }
        out.extend([0; 1024]);
        out
    }

    #[test]
    fn extraction_limits() {
        let dir = std::env::temp_dir().join(format!("traco-book-{}", std::process::id()));
        fs::create_dir_all(&dir).unwrap();
        let file = dir.join("book.cbt");
        let limits = Limits {
            images: 2,
            image_bytes: 1000,
            total_bytes: 1500,
            entries: 4,
        };
        let never: Cancelled = Arc::new(|| false);
        let try_with = |entries: &[(&str, usize)], cancelled: &Cancelled| {
            fs::write(&file, tar(entries)).unwrap();
            let out = dir.join("out");
            let _ = fs::remove_dir_all(&out);
            fs::create_dir_all(&out).unwrap();
            extract_within(&file, &out, limits, cancelled).map(|pages| pages.len())
        };
        assert_eq!(
            try_with(
                &[("2.jpg", 700), ("1.jpg", 700), ("notes.txt", 5000)],
                &never
            ),
            Ok(2)
        );
        assert!(try_with(&[("1.jpg", 10), ("2.jpg", 10), ("3.jpg", 10)], &never).is_err());
        assert!(try_with(&[("1.jpg", 1001)], &never).is_err());
        assert!(try_with(&[("1.jpg", 800), ("2.jpg", 800)], &never).is_err());
        // Entries that are not images count too, and stop the walk.
        let many: Vec<(String, usize)> = (0..10).map(|i| (format!("{i}.txt"), 1)).collect();
        let many: Vec<(&str, usize)> = many.iter().map(|(n, s)| (n.as_str(), *s)).collect();
        assert_eq!(
            try_with(&many, &never),
            Err("The file has more than 4 entries".into())
        );
        // Cancelled after the first image: stops there.
        let seen = Arc::new(AtomicUsize::new(0));
        let after_one: Cancelled = {
            let seen = seen.clone();
            Arc::new(move || seen.fetch_add(1, AtomicOrdering::Relaxed) > 2)
        };
        assert!(try_with(&[("1.jpg", 10), ("2.jpg", 10)], &after_one).is_err());
        fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn hidden_entries() {
        assert!(is_hidden("__MACOSX/p1.jpg"));
        assert!(is_hidden("cap/._p1.jpg"));
        assert!(!is_hidden("cap/p1.jpg"));
        assert!(!is_hidden("./cap/p1.jpg"));
    }
}
