//! Extraction of the images of a comic: the rules and limits of `linux/src/book.rs` of the Linux app.
//!
//! In a ZIP each page is read when it is needed. The others are extracted at once, because in solid
//! formats such as RAR and 7z a page needs the previous ones: the images go one after the other to a
//! single file, which the app opened and Windows deletes by itself. No name from an archive ever becomes a path.
use std::ffi::{CStr, c_char, c_int, c_void};

use crate::names;
use crate::protocol::{Error, Extent};
use crate::system::{Handle, MappedFile};

/// How much an archive may extract. A small file can expand to a huge one or hold millions of
/// entries; these bound the disk and time used, far above any real comic.
#[derive(Clone, Copy)]
pub struct Limits {
    images: usize,
    image_bytes: u64,
    total_bytes: u64,
    /// Entries examined, images or not: walking millions of empty entries takes time too.
    entries: usize,
}

pub const LIMITS: Limits =
    Limits { images: 20_000, image_bytes: 256 << 20, total_bytes: 8 << 30, entries: 100_000 };

/// The numbers of the pages of a ZIP, in reading order, or nothing when it is another format.
pub fn list_zip(file: &MappedFile, limits: Limits) -> Result<Vec<u32>, Error> {
    let archive = Archive::open(file.as_ref())?;
    let mut pages: Vec<(String, u32)> = Vec::new();
    let mut entries = 0;
    while let Some(entry) = archive.next(entries == 0)? {
        if !archive.is_zip() {
            return Ok(Vec::new());
        }
        entries += 1;
        if entries > limits.entries {
            return Err(Error::TooManyEntries);
        }
        if !entry.is_file || !names::is_page(&entry.name) {
            continue;
        }
        if entry.is_encrypted {
            return Err(Error::Password);
        }
        if pages.len() == limits.images {
            return Err(Error::TooManyImages);
        }
        pages.push((entry.name, entries as u32 - 1));
    }
    if pages.is_empty() {
        return Err(Error::Empty);
    }
    pages.sort_by(|a, b| names::natural_cmp(&a.0, &b.0));
    Ok(pages.into_iter().map(|(_, number)| number).collect())
}

/// One image of a ZIP, by its number in `list_zip`.
pub fn zip_page(file: &MappedFile, number: u32, limits: Limits) -> Result<Vec<u8>, Error> {
    let archive = Archive::open(file.as_ref())?;
    // Skipping an entry does not decompress it.
    for index in 0..=number {
        archive.next(index == 0)?.ok_or(Error::NoPage)?;
    }
    let mut image = Vec::new();
    let mut buffer = vec![0; 1 << 20];
    loop {
        let count = archive.read(&mut buffer)?;
        if count == 0 {
            return Ok(image);
        }
        if (image.len() + count) as u64 > limits.image_bytes {
            return Err(Error::TooLargeExtracted);
        }
        image.extend_from_slice(&buffer[..count]);
    }
}

/// Writes the images to `output` and returns where each one is, in reading order.
pub fn extract(file: &MappedFile, output: &Handle, limits: Limits) -> Result<Vec<Extent>, Error> {
    let archive = Archive::open(file.as_ref())?;
    let mut pages: Vec<(String, Extent)> = Vec::new();
    let mut buffer = vec![0; 1 << 20];
    let (mut entries, mut total) = (0, 0);
    while let Some(entry) = archive.next(entries == 0)? {
        entries += 1;
        if entries > limits.entries {
            return Err(Error::TooManyEntries);
        }
        if !entry.is_file || !names::is_page(&entry.name) {
            continue;
        }
        if entry.is_encrypted {
            return Err(Error::Password);
        }
        if pages.len() == limits.images {
            return Err(Error::TooManyImages);
        }
        let offset = total;
        loop {
            let count = archive.read(&mut buffer)?;
            if count == 0 {
                break;
            }
            if total + count as u64 - offset > limits.image_bytes
                || total + count as u64 > limits.total_bytes
            {
                return Err(Error::TooLargeExtracted);
            }
            output.write_at(&buffer[..count], total)?;
            total += count as u64;
        }
        pages.push((entry.name, Extent { offset, length: total - offset }));
    }
    if pages.is_empty() {
        return Err(Error::Empty);
    }
    pages.sort_by(|a, b| names::natural_cmp(&a.0, &b.0));
    Ok(pages.into_iter().map(|(_, extent)| extent).collect())
}

struct Entry {
    name: String,
    is_file: bool,
    is_encrypted: bool,
}

struct Archive<'a> {
    raw: *mut c_void,
    _data: std::marker::PhantomData<&'a [u8]>,
}

impl<'a> Archive<'a> {
    fn open(data: &'a [u8]) -> Result<Self, Error> {
        // SAFETY: `raw` is a new reader, checked for null, and `data` outlives it.
        unsafe {
            let raw = archive_read_new();
            if raw.is_null() {
                return Err(Error::TooLarge);
            }
            let archive = Self { raw, _data: std::marker::PhantomData };
            // Only the formats of comics: each reader is code exposed to files from outside.
            for support in [
                archive_read_support_format_zip,
                archive_read_support_format_rar,
                archive_read_support_format_rar5,
                archive_read_support_format_7zip,
                archive_read_support_format_tar,
                archive_read_support_filter_gzip,
                archive_read_support_filter_bzip2,
                archive_read_support_filter_xz,
            ] {
                support(raw);
            }
            if archive_read_open_memory(raw, data.as_ptr().cast(), data.len()) != OK {
                return Err(Error::UnrecognizedFormat);
            }
            Ok(archive)
        }
    }

    fn next(&self, is_first: bool) -> Result<Option<Entry>, Error> {
        let mut entry = std::ptr::null_mut();
        // SAFETY: the reader is valid, and the entry is until the next call.
        unsafe {
            match archive_read_next_header(self.raw, &mut entry) {
                END => return Ok(None),
                OK | WARN => {}
                _ if is_first => return Err(Error::UnrecognizedFormat),
                _ => return Err(Error::Damaged),
            }
            Ok(Some(Entry {
                name: name(entry),
                is_file: archive_entry_filetype(entry) & TYPE_MASK == REGULAR_FILE,
                is_encrypted: archive_entry_is_encrypted(entry) != 0,
            }))
        }
    }

    /// Known after the first entry.
    fn is_zip(&self) -> bool {
        // SAFETY: the reader is valid.
        unsafe { archive_format(self.raw) & FORMAT_MASK == FORMAT_ZIP }
    }

    fn read(&self, buffer: &mut [u8]) -> Result<usize, Error> {
        // SAFETY: writes at most the length of the buffer.
        let count = unsafe { archive_read_data(self.raw, buffer.as_mut_ptr().cast(), buffer.len()) };
        usize::try_from(count).map_err(|_| Error::Damaged)
    }
}

impl Drop for Archive<'_> {
    fn drop(&mut self) {
        // SAFETY: owned by this value.
        unsafe { archive_read_free(self.raw) };
    }
}

/// # Safety
/// `entry` must be the current entry of a reader.
unsafe fn name(entry: *mut c_void) -> String {
    unsafe {
        let wide = archive_entry_pathname_w(entry);
        if !wide.is_null() {
            let length = (0..).take_while(|&i| *wide.add(i) != 0).count();
            return String::from_utf16_lossy(std::slice::from_raw_parts(wide, length));
        }
        // For names in an encoding that the archive does not tell.
        let name = archive_entry_pathname(entry);
        if name.is_null() { String::new() } else { CStr::from_ptr(name).to_string_lossy().into_owned() }
    }
}

const OK: c_int = 0;
const END: c_int = 1;
const WARN: c_int = -20;
const FORMAT_MASK: c_int = 0xff0000;
const FORMAT_ZIP: c_int = 0x50000;
const TYPE_MASK: u16 = 0o170000;
const REGULAR_FILE: u16 = 0o100000;

// The part of archive.h and archive_entry.h of libarchive 3.8 that is used here.
unsafe extern "C" {
    fn archive_read_new() -> *mut c_void;
    fn archive_read_support_format_zip(archive: *mut c_void) -> c_int;
    fn archive_read_support_format_rar(archive: *mut c_void) -> c_int;
    fn archive_read_support_format_rar5(archive: *mut c_void) -> c_int;
    fn archive_read_support_format_7zip(archive: *mut c_void) -> c_int;
    fn archive_read_support_format_tar(archive: *mut c_void) -> c_int;
    fn archive_read_support_filter_gzip(archive: *mut c_void) -> c_int;
    fn archive_read_support_filter_bzip2(archive: *mut c_void) -> c_int;
    fn archive_read_support_filter_xz(archive: *mut c_void) -> c_int;
    fn archive_read_open_memory(archive: *mut c_void, data: *const c_void, size: usize) -> c_int;
    fn archive_read_next_header(archive: *mut c_void, entry: *mut *mut c_void) -> c_int;
    fn archive_read_data(archive: *mut c_void, buffer: *mut c_void, size: usize) -> isize;
    fn archive_format(archive: *mut c_void) -> c_int;
    fn archive_read_free(archive: *mut c_void) -> c_int;
    fn archive_entry_pathname(entry: *mut c_void) -> *const c_char;
    fn archive_entry_pathname_w(entry: *mut c_void) -> *const u16;
    fn archive_entry_filetype(entry: *mut c_void) -> u16;
    fn archive_entry_is_encrypted(entry: *mut c_void) -> c_int;
}
