//! Image loading off the UI thread.
//!
//! Covers and pages are downloaded (or read from disk, or rendered from a PDF)
//! and decoded by small thread pools; the UI only receives finished pixels. Each
//! request carries a generation counter: if its owner changed (card recycled by the
//! GridView, chapter switched in the reader), it is dropped before the download.

use std::cell::RefCell;
use std::collections::{HashMap, VecDeque};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Condvar, Mutex};

use gtk::{gdk, glib, prelude::*};
use image::DynamicImage;
use image::imageops::FilterType;

use crate::api::Api;

const COVER_CACHE_CAP: usize = 400;
const COVER_WORKERS: usize = 8;
const PAGE_WORKERS: usize = 3;
/// Decoding limits for pages, in physical pixels. Larger pages are scaled
/// down: it saves memory and stays below the GPU's maximum texture size.
const PAGE_MAX_WIDTH: u32 = 1800;
const PAGE_MAX_HEIGHT: u32 = 16000;
/// Scale factor of the thumbnail that takes the place of an unloaded page.
const PAGE_MINI_DIVISOR: u32 = 10;
const RETRY_DELAY: std::time::Duration = std::time::Duration::from_secs(2);

/// Where a reader page comes from.
#[derive(Clone)]
pub enum PageRef {
    /// Path in the server API.
    Server(Api, String),
    /// Image on disk (opened folder or extracted from an archive).
    File(PathBuf),
    /// Page (from 0) of a PDF.
    Pdf(Arc<Path>, usize),
}

pub struct Pixels {
    data: Vec<u8>,
    width: u32,
    height: u32,
}

impl Pixels {
    fn from_image(img: DynamicImage) -> Self {
        let rgb = img.into_rgb8();
        let (width, height) = rgb.dimensions();
        Self {
            data: rgb.into_raw(),
            width,
            height,
        }
    }

    fn texture(self) -> gdk::Texture {
        gdk::MemoryTexture::new(
            self.width as i32,
            self.height as i32,
            gdk::MemoryFormat::R8g8b8,
            &glib::Bytes::from_owned(self.data),
            self.width as usize * 3,
        )
        .upcast()
    }
}

#[derive(Clone, Copy)]
enum Fit {
    /// Covers `w`×`h` (like object-fit: cover), without enlarging.
    Cover { w: u32, h: u32 },
    /// Whole page, plus a placeholder thumbnail.
    Page,
}

enum Decoded {
    Cover(Pixels),
    Page(Pixels, Pixels),
}

struct Job {
    page: PageRef,
    fit: Fit,
    generation: Arc<AtomicU64>,
    expected: u64,
    reply: async_channel::Sender<Result<Decoded, Failure>>,
}

#[derive(Default)]
struct Cache {
    map: HashMap<String, gdk::Texture>,
    order: VecDeque<String>,
}

impl Cache {
    fn insert(&mut self, key: String, tex: gdk::Texture) {
        if self.map.insert(key.clone(), tex).is_none() {
            self.order.push_back(key);
            if self.order.len() > COVER_CACHE_CAP
                && let Some(old) = self.order.pop_front()
            {
                self.map.remove(&old);
            }
        }
    }
}

/// Request queue shared by the workers of a pool.
struct Queue {
    jobs: Mutex<VecDeque<Job>>,
    ready: Condvar,
    /// Serves the most recent request first. Good for covers: what has just
    /// appeared on screen goes ahead of cards that have already left it or of slow
    /// sources. Reader pages already arrive in order, so they are FIFO.
    lifo: bool,
}

impl Queue {
    fn push(&self, job: Job) {
        self.jobs.lock().unwrap().push_back(job);
        self.ready.notify_one();
    }

    fn pop(&self) -> Job {
        let mut jobs = self.jobs.lock().unwrap();
        loop {
            let job = if self.lifo {
                jobs.pop_back()
            } else {
                jobs.pop_front()
            };
            if let Some(job) = job {
                return job;
            }
            jobs = self.ready.wait(jobs).unwrap();
        }
    }
}

thread_local! {
    static COVER_CACHE: RefCell<Cache> = RefCell::default();
    static COVER_QUEUE: Arc<Queue> = start_workers(COVER_WORKERS, true);
    static PAGE_QUEUE: Arc<Queue> = start_workers(PAGE_WORKERS, false);
}

fn start_workers(count: usize, lifo: bool) -> Arc<Queue> {
    let queue = Arc::new(Queue {
        jobs: Mutex::default(),
        ready: Condvar::new(),
        lifo,
    });
    for _ in 0..count {
        let queue = queue.clone();
        std::thread::spawn(move || {
            loop {
                let job = queue.pop();
                let result = if job.generation.load(Ordering::Relaxed) == job.expected {
                    decode(&job)
                } else {
                    Err(None)
                };
                let _ = job.reply.send_blocking(result);
            }
        });
    }
    queue
}

/// Why a page did not load: `None` when there is nothing to tell (request no longer
/// wanted, or an error without details).
type Failure = Option<String>;

fn load(job: &Job) -> Result<DynamicImage, Failure> {
    match &job.page {
        PageRef::Server(api, path) => {
            // The first time, the server still fetches the image from the source, and slow
            // sources time out; a second attempt usually finds the image already cached.
            let bytes = api.get_bytes(path).or_else(|_| {
                std::thread::sleep(RETRY_DELAY);
                api.get_bytes(path)
            });
            image::load_from_memory(&bytes.map_err(|_| None)?).map_err(|_| None)
        }
        // By content, not by extension: comic files sometimes lie.
        PageRef::File(path) => image::ImageReader::open(path)
            .ok()
            .and_then(|r| r.with_guessed_format().ok())
            .and_then(|r| r.decode().ok())
            .ok_or(None),
        PageRef::Pdf(path, index) => {
            let cancelled = || job.generation.load(Ordering::Relaxed) != job.expected;
            let page =
                crate::pdf::render(path, *index, PAGE_MAX_WIDTH, PAGE_MAX_HEIGHT, &cancelled)
                    .map_err(|e| e.message())?;
            image::RgbImage::from_raw(page.width, page.height, page.rgb)
                .map(DynamicImage::ImageRgb8)
                .ok_or(None)
        }
    }
}

fn decode(job: &Job) -> Result<Decoded, Failure> {
    let img = load(job)?;
    let (w, h) = (img.width() as f64, img.height() as f64);
    match job.fit {
        Fit::Cover { w: tw, h: th } => {
            let scale = (tw as f64 / w).max(th as f64 / h).min(1.0);
            let nw = ((w * scale).round() as u32).max(1);
            let nh = ((h * scale).round() as u32).max(1);
            Ok(Decoded::Cover(Pixels::from_image(img.thumbnail(nw, nh))))
        }
        Fit::Page => {
            let scale = (PAGE_MAX_WIDTH as f64 / w)
                .min(PAGE_MAX_HEIGHT as f64 / h)
                .min(1.0);
            let full = if scale < 1.0 {
                let nw = ((w * scale).round() as u32).max(1);
                let nh = ((h * scale).round() as u32).max(1);
                img.resize_exact(nw, nh, FilterType::Triangle)
            } else {
                img
            };
            let mini = full.thumbnail(
                (full.width() / PAGE_MINI_DIVISOR).max(1),
                (full.height() / PAGE_MINI_DIVISOR).max(1),
            );
            Ok(Decoded::Page(
                Pixels::from_image(full),
                Pixels::from_image(mini),
            ))
        }
    }
}

async fn submit(
    queue: &'static std::thread::LocalKey<Arc<Queue>>,
    page: PageRef,
    fit: Fit,
    generation: &Arc<AtomicU64>,
    expected: u64,
) -> Result<Decoded, Failure> {
    let (reply, rx) = async_channel::bounded(1);
    let job = Job {
        page,
        fit,
        generation: generation.clone(),
        expected,
        reply,
    };
    queue.with(|q| q.push(job));
    rx.recv().await.unwrap_or(Err(None))
}

fn cover_key(path: &str, width: u32, height: u32) -> String {
    format!("{path}@{width}x{height}")
}

pub fn cached_cover(path: &str, width: u32, height: u32) -> Option<gdk::Texture> {
    COVER_CACHE.with_borrow(|c| c.map.get(&cover_key(path, width, height)).cloned())
}

/// Loads the cover at `path` scaled down to cover `width`×`height` physical pixels.
/// Returns `None` if the request became stale (`generation` changed) or failed.
pub async fn cover(
    api: &Api,
    path: &str,
    width: u32,
    height: u32,
    generation: &Arc<AtomicU64>,
    expected: u64,
) -> Option<gdk::Texture> {
    if let Some(tex) = cached_cover(path, width, height) {
        return Some(tex);
    }
    let fit = Fit::Cover {
        w: width,
        h: height,
    };
    let Ok(Decoded::Cover(px)) = submit(
        &COVER_QUEUE,
        PageRef::Server(api.clone(), path.to_owned()),
        fit,
        generation,
        expected,
    )
    .await
    else {
        return None;
    };
    let tex = px.texture();
    COVER_CACHE.with_borrow_mut(|c| c.insert(cover_key(path, width, height), tex.clone()));
    Some(tex)
}

/// Loads a reader page. Returns the full texture and a thumbnail (same aspect
/// ratio) to take the page's place when it is unloaded, or why it failed, if known.
pub async fn page(
    page: &PageRef,
    generation: &Arc<AtomicU64>,
    expected: u64,
) -> Result<(gdk::Texture, gdk::Texture), Failure> {
    match submit(&PAGE_QUEUE, page.clone(), Fit::Page, generation, expected).await? {
        Decoded::Page(full, mini) => Ok((full.texture(), mini.texture())),
        Decoded::Cover(_) => Err(None),
    }
}

#[cfg(test)]
mod tests {
    use super::{Job, PageRef, load};
    use std::sync::Arc;
    use std::sync::atomic::AtomicU64;

    #[test]
    fn tiff_pages_do_not_need_the_system_libtiff() {
        // Comic pages are decoded by the image crate; the AppImage's libtiff (built
        // without JBIG) is only GTK's.
        let mut bytes = std::io::Cursor::new(Vec::new());
        image::RgbImage::from_pixel(4, 3, image::Rgb([10, 200, 30]))
            .write_to(&mut bytes, image::ImageFormat::Tiff)
            .unwrap();
        // Named .jpg on purpose: the format comes from the content.
        let dir = std::env::temp_dir().join(format!("traco-images-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let file = dir.join("page.jpg");
        std::fs::write(&file, bytes.get_ref()).unwrap();
        let (reply, _rx) = async_channel::bounded(1);
        let job = Job {
            page: PageRef::File(file),
            fit: super::Fit::Page,
            generation: Arc::new(AtomicU64::new(0)),
            expected: 0,
            reply,
        };
        let page = load(&job).expect("the TIFF decodes").to_rgb8();
        assert_eq!(page.dimensions(), (4, 3));
        assert_eq!(page.get_pixel(2, 1).0, [10, 200, 30]);
    }
}
