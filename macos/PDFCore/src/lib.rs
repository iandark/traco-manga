//! hayro behind a C interface, for the decoder service.
use hayro::hayro_interpret::InterpreterSettings;
use hayro::hayro_syntax::{LoadPdfError, Pdf};
use hayro::vello_cpu::color::palette::css::WHITE;
use hayro::{PixmapSettings, RenderCache, RenderSettings};
use std::fs::File;
use std::mem::ManuallyDrop;
use std::os::fd::FromRawFd;
use std::os::unix::fs::FileExt;
use std::alloc::{GlobalAlloc, Layout, System};
use std::panic::{AssertUnwindSafe, catch_unwind};

/// Large blocks straight from the system, returned to it when freed. The malloc of macOS keeps
/// the ones left behind by a growing buffer: over 100 MiB for each large page, never reused.
/// On Linux, `mallopt(M_MMAP_THRESHOLD)` in main.rs has the same purpose.
struct ReturnLarge;

const LARGE: usize = 1 << 20;

// SAFETY: a block is large or not by the size in its layout, which is the same when it is
// allocated and freed; mmap returns zeroed pages, aligned to more than any layout used here
// (larger alignments go to System).
unsafe impl GlobalAlloc for ReturnLarge {
    unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
        if !is_large(layout) {
            return unsafe { System.alloc(layout) };
        }
        let (access, kind) = (libc::PROT_READ | libc::PROT_WRITE, libc::MAP_PRIVATE | libc::MAP_ANON);
        let block = unsafe { libc::mmap(std::ptr::null_mut(), layout.size(), access, kind, -1, 0) };
        if block == libc::MAP_FAILED { std::ptr::null_mut() } else { block.cast() }
    }

    unsafe fn alloc_zeroed(&self, layout: Layout) -> *mut u8 {
        if is_large(layout) { unsafe { self.alloc(layout) } } else { unsafe { System.alloc_zeroed(layout) } }
    }

    unsafe fn dealloc(&self, block: *mut u8, layout: Layout) {
        if is_large(layout) {
            unsafe { libc::munmap(block.cast(), layout.size()) };
        } else {
            unsafe { System.dealloc(block, layout) }
        }
    }
    // The default realloc allocates, copies and frees, which is right across the threshold.
}

fn is_large(layout: Layout) -> bool {
    layout.size() >= LARGE && layout.align() <= 4096
}

#[global_allocator]
static ALLOCATOR: ReturnLarge = ReturnLarge;

/// Reads and opens the first `size` bytes of a file; null when it cannot be read, is not a PDF, or
/// needs a password (`password` tells this last case).
///
/// # Safety
/// `file` must be an open descriptor, which stays open, and `password` must point to a bool.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pdf_open(file: i32, size: usize, password: *mut bool) -> *mut Pdf {
    let file = ManuallyDrop::new(unsafe { File::from_raw_fd(file) });
    let mut bytes = vec![0; size];
    unsafe { *password = false };
    if file.read_exact_at(&mut bytes, 0).is_err() {
        return std::ptr::null_mut();
    }
    let result = catch_unwind(|| Pdf::new(bytes));
    unsafe { *password = matches!(result, Ok(Err(LoadPdfError::Decryption(_)))) };
    match result {
        Ok(Ok(pdf)) => Box::into_raw(Box::new(pdf)),
        _ => std::ptr::null_mut(),
    }
}

/// # Safety
/// `pdf` must come from `pdf_open` and not have been closed.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pdf_pages(pdf: *const Pdf) -> usize {
    catch_unwind(AssertUnwindSafe(|| unsafe { &*pdf }.pages().len())).unwrap_or(0)
}

/// Gives the page to `done` as RGBA, whose pixels are only valid during the call. False when it fails.
///
/// # Safety
/// `pdf` must come from `pdf_open` and not have been closed; `context` is only passed on to `done`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pdf_render(
    pdf: *const Pdf,
    index: usize,
    max_width: f32,
    max_height: f32,
    context: *mut std::ffi::c_void,
    done: extern "C" fn(*mut std::ffi::c_void, *const u8, usize, usize),
) -> bool {
    catch_unwind(AssertUnwindSafe(|| {
        let pages = unsafe { &*pdf }.pages();
        let Some(page) = pages.get(index) else { return false };
        let (w, h) = page.render_dimensions();
        if !(w.is_finite() && h.is_finite() && w >= 1.0 && h >= 1.0) {
            return false;
        }
        let scale = (max_width / w).min(max_height / h);
        if w * scale < 1.0 || h * scale < 1.0 {
            return false;
        }
        let settings = RenderSettings { force_image_interpolation: true, ..RenderSettings::default() };
        let pixmap = hayro::render(
            page,
            &RenderCache::new(),
            &InterpreterSettings::default(),
            &settings,
            &PixmapSettings { x_scale: scale, y_scale: scale, bg_color: WHITE },
        );
        let (width, height) = (usize::from(pixmap.width()), usize::from(pixmap.height()));
        done(context, pixmap.data_as_u8_slice().as_ptr(), width, height);
        true
    }))
    .unwrap_or(false)
}

/// # Safety
/// `pdf` must come from `pdf_open`, and is not valid afterwards.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pdf_close(pdf: *mut Pdf) {
    drop(unsafe { Box::from_raw(pdf) });
}
