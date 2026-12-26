//! PDF pages, rendered by hayro in a helper process.
//!
//! hayro 0.10 has no limit on the size of what it decodes and no way to stop a render: a
//! file of a few bytes can make it allocate gigabytes (and abort the process when that
//! fails), and a few kilobytes can keep it busy for minutes. So it never runs inside the
//! app. The app starts its own executable again with [`WORKER_ARG`]; that process limits
//! its own memory and answers one request at a time over its standard input and output.
//! When it dies, takes too long or the page is no longer wanted, it is killed, and the
//! next request starts another one. Only one runs at a time, so a PDF can never take more
//! memory than one helper's limit.

use std::io::{self, BufReader, BufWriter, Read, Write};
use std::os::unix::ffi::OsStrExt;
use std::os::unix::process::ExitStatusExt;
use std::path::{Path, PathBuf};
use std::process::{Child, ChildStdin, Command, Stdio};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Mutex, mpsc};
use std::time::{Duration, Instant};

use crate::i18n::t;

/// First argument that turns the executable into the helper.
pub const WORKER_ARG: &str = "--pdf-worker";
/// Address space the helper may take beyond what it has when it starts (its code and
/// libraries) and the file it reads. Well above what a real page needs: a 600 dpi A4
/// scan is about 100 MiB decoded, and the largest output page about 115 MiB.
const MEMORY_BUDGET: u64 = 1 << 30;
/// Above this resident size, the helper closes the document after the page, so memory
/// that hayro keeps for the pages already seen does not grow without bound.
const RESET_RSS: u64 = 384 << 20;
/// Longest a request may take. A real page takes milliseconds; JPEG 2000 scans, a few
/// hundred.
const TIMEOUT: Duration = Duration::from_secs(20);
/// How often a waiting request checks whether it was cancelled.
const POLL: Duration = Duration::from_millis(100);
/// How often a request waiting for the helper (busy with another page) checks whether
/// it was cancelled, and whether the helper is free.
const QUEUE_POLL: Duration = Duration::from_millis(10);
/// Largest file opened: hayro reads the whole file into memory, and the helper's limit
/// grows with it.
const MAX_FILE: u64 = 2 << 30;
/// Most pages a PDF may have: the reader keeps one entry per page.
const MAX_PAGES: u32 = 100_000;
/// Exit status of a helper that could not limit its own memory: it serves nothing.
pub const EXIT_NO_LIMIT: u8 = 3;

/// A rendered page: RGB, 3 bytes per pixel, rows without padding.
pub struct Page {
    pub width: u32,
    pub height: u32,
    pub rgb: Vec<u8>,
}

/// Why a request failed.
#[derive(Debug, PartialEq, Eq)]
pub enum Error {
    /// Not a PDF, or damaged beyond repair.
    Damaged,
    /// Needs a password.
    Password,
    /// The document has no page with that number, or the page has no size.
    NoPage,
    /// Needed more memory than the helper may use.
    TooLarge,
    /// Took longer than [`TIMEOUT`].
    TooSlow,
    /// The helper stopped for another reason (a bug in the renderer).
    Crashed,
    /// The caller no longer wanted it.
    Cancelled,
    /// The file is larger, or has more pages, than [`MAX_FILE`] and [`MAX_PAGES`].
    TooBig,
    /// The helper could not limit its own memory, so it renders nothing.
    Unprotected,
    /// The helper could not be started or reached.
    Unavailable(String),
}

impl Error {
    /// Text for the user, or `None` when there is nothing to tell (cancelled).
    pub fn message(&self) -> Option<String> {
        Some(match self {
            Self::Damaged => t("the file is damaged or is not a PDF").into(),
            Self::Password => t("the PDF is protected by a password").into(),
            Self::NoPage => t("the page does not exist or has no size").into(),
            Self::TooLarge => t("the page needs more memory than is allowed for a PDF page").into(),
            Self::TooSlow => t("the page took too long to render").into(),
            Self::Crashed => t("the PDF renderer stopped").into(),
            Self::Cancelled => return None,
            Self::TooBig => t("the PDF is larger than Traçô can open").into(),
            Self::Unprotected => t("the PDF renderer could not limit its memory").into(),
            Self::Unavailable(e) => e.clone(),
        })
    }

    /// Stable name, for the diagnostic line in the log (the tests read it).
    fn kind(&self) -> &'static str {
        match self {
            Self::Damaged => "damaged",
            Self::Password => "password",
            Self::NoPage => "no-page",
            Self::TooLarge => "too-large",
            Self::TooSlow => "too-slow",
            Self::Crashed => "crashed",
            Self::Cancelled => "cancelled",
            Self::TooBig => "too-big",
            Self::Unprotected => "unprotected",
            Self::Unavailable(_) => "unavailable",
        }
    }

    fn code(&self) -> u8 {
        match self {
            Self::Damaged => 1,
            Self::Password => 2,
            Self::NoPage => 3,
            Self::TooBig => 5,
            Self::Unprotected => 6,
            _ => 4,
        }
    }

    fn from_code(code: u8) -> Self {
        match code {
            1 => Self::Damaged,
            2 => Self::Password,
            3 => Self::NoPage,
            5 => Self::TooBig,
            6 => Self::Unprotected,
            _ => Self::Crashed,
        }
    }
}

// --- Protocol -------------------------------------------------------------------
//
// Request: kind (u8: 0 count pages, 1 render), page, max width, max height (u32 each),
// path length (u32) and path bytes. Reply: status (u8) followed by, for 0, the page count
// (u32); for 1, width and height (u32) and the RGB bytes; for 2, an error code (u8).
// Integers are little-endian.

enum Request {
    Count {
        path: PathBuf,
    },
    Render {
        path: PathBuf,
        index: u32,
        max_width: u32,
        max_height: u32,
    },
}

enum Reply {
    Count(u32),
    Page(Page),
    Error(Error),
}

/// Largest path accepted, and largest page: the reader asks for at most 1800×16000.
const MAX_PATH: u32 = 64 * 1024;
const MAX_PIXELS: u64 = 1 << 25;

fn read_u8(r: &mut impl Read) -> io::Result<u8> {
    let mut b = [0; 1];
    r.read_exact(&mut b)?;
    Ok(b[0])
}

fn read_u32(r: &mut impl Read) -> io::Result<u32> {
    let mut b = [0; 4];
    r.read_exact(&mut b)?;
    Ok(u32::from_le_bytes(b))
}

fn invalid(what: &str) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, what.to_owned())
}

fn write_request(w: &mut impl Write, request: &Request) -> io::Result<()> {
    let (kind, path, index, max_width, max_height) = match request {
        Request::Count { path } => (0, path, 0, 0, 0),
        Request::Render {
            path,
            index,
            max_width,
            max_height,
        } => (1, path, *index, *max_width, *max_height),
    };
    let bytes = path.as_os_str().as_bytes();
    let len = u32::try_from(bytes.len())
        .ok()
        .filter(|&n| n <= MAX_PATH)
        .ok_or_else(|| invalid("path too long"))?;
    w.write_all(&[kind])?;
    for n in [index, max_width, max_height, len] {
        w.write_all(&n.to_le_bytes())?;
    }
    w.write_all(bytes)?;
    w.flush()
}

fn read_request(r: &mut impl Read) -> io::Result<Request> {
    let kind = read_u8(r)?;
    let (index, max_width, max_height, len) =
        (read_u32(r)?, read_u32(r)?, read_u32(r)?, read_u32(r)?);
    if len > MAX_PATH {
        return Err(invalid("path too long"));
    }
    let mut bytes = vec![0; len as usize];
    r.read_exact(&mut bytes)?;
    let path = PathBuf::from(std::ffi::OsStr::from_bytes(&bytes));
    match kind {
        0 => Ok(Request::Count { path }),
        1 => Ok(Request::Render {
            path,
            index,
            max_width,
            max_height,
        }),
        _ => Err(invalid("unknown request")),
    }
}

fn write_reply(w: &mut impl Write, reply: &Reply) -> io::Result<()> {
    match reply {
        Reply::Count(n) => {
            w.write_all(&[0])?;
            w.write_all(&n.to_le_bytes())?;
        }
        Reply::Page(page) => {
            w.write_all(&[1])?;
            w.write_all(&page.width.to_le_bytes())?;
            w.write_all(&page.height.to_le_bytes())?;
            w.write_all(&page.rgb)?;
        }
        Reply::Error(e) => w.write_all(&[2, e.code()])?,
    }
    w.flush()
}

fn read_reply(r: &mut impl Read) -> io::Result<Reply> {
    match read_u8(r)? {
        0 => Ok(Reply::Count(read_u32(r)?)),
        1 => {
            let (width, height) = (read_u32(r)?, read_u32(r)?);
            // Checked before allocating: the size comes from another process.
            let pixels = u64::from(width) * u64::from(height);
            if pixels == 0 || pixels > MAX_PIXELS {
                return Err(invalid("page size out of range"));
            }
            let mut rgb = vec![0; pixels as usize * 3];
            r.read_exact(&mut rgb)?;
            Ok(Reply::Page(Page { width, height, rgb }))
        }
        2 => Ok(Reply::Error(Error::from_code(read_u8(r)?))),
        _ => Err(invalid("unknown reply")),
    }
}

// --- App side ---------------------------------------------------------------------

struct Helper {
    child: Child,
    input: BufWriter<ChildStdin>,
    replies: mpsc::Receiver<io::Result<Reply>>,
    /// The file of the last request, which the helper may keep open.
    document: Option<PathBuf>,
    /// The number of the last request (see [`release_after`]).
    serial: u64,
}

impl Helper {
    fn start(mut command: Command) -> Result<Self, Error> {
        let mut child = command
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::inherit())
            .spawn()
            .map_err(|e| Error::Unavailable(e.to_string()))?;
        let (Some(input), Some(output)) = (child.stdin.take(), child.stdout.take()) else {
            let _ = child.kill();
            let _ = child.wait();
            return Err(Error::Unavailable("no pipe to the PDF helper".into()));
        };
        let (tx, replies) = mpsc::channel();
        // Blocking reads, so that the requester can wait with a timeout. Ends when the
        // helper exits or is killed.
        std::thread::spawn(move || {
            let mut output = BufReader::with_capacity(1 << 20, output);
            loop {
                let reply = read_reply(&mut output);
                let failed = reply.is_err();
                if tx.send(reply).is_err() || failed {
                    break;
                }
            }
        });
        Ok(Self {
            child,
            input: BufWriter::new(input),
            replies,
            document: None,
            serial: 0,
        })
    }

    /// Kills the helper and tells why it stopped.
    fn stop(mut self) -> Error {
        let _ = self.child.kill();
        match self.child.wait() {
            // Rust aborts when an allocation fails: with the memory limit, that is the
            // usual way for a page that is too large to end.
            Ok(status) if status.signal() == Some(libc::SIGABRT) => Error::TooLarge,
            Ok(status) if status.code() == Some(EXIT_NO_LIMIT.into()) => Error::Unprotected,
            _ => Error::Crashed,
        }
    }

    fn kill(mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

static HELPER: Mutex<Option<Helper>> = Mutex::new(None);

fn helper_command() -> Result<Command, Error> {
    let exe = std::env::current_exe().map_err(|e| Error::Unavailable(e.to_string()))?;
    let mut command = Command::new(exe);
    command.arg(WORKER_ARG);
    Ok(command)
}

fn ask(request: &Request, cancelled: &dyn Fn() -> bool) -> Result<Reply, Error> {
    ask_with(&HELPER, helper_command, TIMEOUT, request, cancelled)
}

fn ask_with(
    slot: &Mutex<Option<Helper>>,
    command: fn() -> Result<Command, Error>,
    timeout: Duration,
    request: &Request,
    cancelled: &dyn Fn() -> bool,
) -> Result<Reply, Error> {
    let mut serial = None;
    let result = ask_locked(slot, command, timeout, request, cancelled, &mut serial);
    // Closed after the last check made with the lock held, while `release` found the
    // helper busy and left it: freed now that the lock is free, unless used since.
    if let Some(serial) = serial
        && cancelled()
    {
        release_after(slot, serial);
    }
    result
}

/// The request itself, with the helper's lock held; `serial` gets the request's number
/// once it was sent.
fn ask_locked(
    slot: &Mutex<Option<Helper>>,
    command: fn() -> Result<Command, Error>,
    timeout: Duration,
    request: &Request,
    cancelled: &dyn Fn() -> bool,
    serial: &mut Option<u64>,
) -> Result<Reply, Error> {
    static REQUESTS: AtomicU64 = AtomicU64::new(0);
    // The helper serves one request at a time; while it is busy with another page, this
    // one waits, and leaves as soon as it is no longer wanted.
    let mut slot = loop {
        match slot.try_lock() {
            Ok(guard) => break guard,
            Err(std::sync::TryLockError::Poisoned(e)) => break e.into_inner(),
            Err(std::sync::TryLockError::WouldBlock) => {
                if cancelled() {
                    return Err(Error::Cancelled);
                }
                std::thread::sleep(QUEUE_POLL);
            }
        }
    };
    if cancelled() {
        return Err(Error::Cancelled);
    }
    // A helper that exited since its last reply fails on the write; one new attempt.
    let mut fresh = false;
    loop {
        let helper = match slot.take() {
            Some(helper) => helper,
            None => {
                fresh = true;
                Helper::start(command()?)?
            }
        };
        let mut helper = helper;
        if write_request(&mut helper.input, request).is_ok() {
            helper.document = Some(request.path().to_owned());
            helper.serial = REQUESTS.fetch_add(1, Ordering::Relaxed) + 1;
            *serial = Some(helper.serial);
            *slot = Some(helper);
            break;
        }
        let error = helper.stop();
        if fresh {
            return Err(error);
        }
    }
    let deadline = Instant::now() + timeout;
    loop {
        let helper = slot.as_mut().expect("helper started above");
        match helper.replies.recv_timeout(POLL) {
            // The document was closed while the reply was on its way: `release` found the
            // helper busy and left it, so it is stopped here, with the memory it holds for
            // that document. The lock is held: no other request is using it.
            Ok(Ok(_)) if cancelled() => {
                slot.take().expect("helper started above").kill();
                return Err(Error::Cancelled);
            }
            Ok(Ok(Reply::Error(e))) => return Err(e),
            Ok(Ok(reply)) => return Ok(reply),
            Ok(Err(_)) | Err(mpsc::RecvTimeoutError::Disconnected) => {
                return Err(slot.take().expect("helper started above").stop());
            }
            Err(mpsc::RecvTimeoutError::Timeout) => {
                if cancelled() {
                    slot.take().expect("helper started above").kill();
                    return Err(Error::Cancelled);
                }
                if Instant::now() >= deadline {
                    slot.take().expect("helper started above").kill();
                    return Err(Error::TooSlow);
                }
            }
        }
    }
}

impl Request {
    fn path(&self) -> &Path {
        match self {
            Self::Count { path } | Self::Render { path, .. } => path,
        }
    }
}

/// One line in the log for each failure, with a stable name: the release tests read it
/// to tell which way a page failed.
fn logged<T>(result: Result<T, Error>, what: &str) -> Result<T, Error> {
    if let Err(e) = &result
        && *e != Error::Cancelled
    {
        eprintln!("traco: PDF {what}: {}", e.kind());
    }
    result
}

/// Number of pages of the PDF at `path`. Gives up as soon as `cancelled` returns true.
pub fn page_count(path: &Path, cancelled: &dyn Fn() -> bool) -> Result<usize, Error> {
    let result = match ask(
        &Request::Count {
            path: path.to_owned(),
        },
        cancelled,
    ) {
        Ok(Reply::Count(n)) => Ok(n as usize),
        Ok(_) => Err(Error::Crashed),
        Err(e) => Err(e),
    };
    logged(result, "open")
}

/// Renders page `index` (from 0) fitted in `max_width`×`max_height`, on white. Gives up
/// as soon as `cancelled` returns true.
pub fn render(
    path: &Path,
    index: usize,
    max_width: u32,
    max_height: u32,
    cancelled: &dyn Fn() -> bool,
) -> Result<Page, Error> {
    let result = u32::try_from(index)
        .map_err(|_| Error::NoPage)
        .and_then(|page| {
            match ask(
                &Request::Render {
                    path: path.to_owned(),
                    index: page,
                    max_width,
                    max_height,
                },
                cancelled,
            )? {
                Reply::Page(page) => Ok(page),
                _ => Err(Error::Crashed),
            }
        });
    logged(result, &format!("page {}", index + 1))
}

/// Stops the helper if it holds `path` and is idle: the reader closed that document,
/// and the memory hayro keeps for it is freed. A helper holding another document is left
/// alone; a busy one too: the request it serves stops it when its answer arrives, if it
/// was for a closed document (see `ask_with`).
pub fn release(path: &Path) {
    release_in(&HELPER, path);
}

/// Stops the helper if no request used it since the one numbered `serial`; a busy one is
/// serving a newer request (another document, or the same file opened again).
fn release_after(slot: &Mutex<Option<Helper>>, serial: u64) {
    if let Ok(mut slot) = slot.try_lock()
        && slot.as_ref().is_some_and(|helper| helper.serial == serial)
    {
        slot.take().expect("checked above").kill();
    }
}

fn release_in(slot: &Mutex<Option<Helper>>, path: &Path) {
    if let Ok(mut slot) = slot.try_lock()
        && slot
            .as_ref()
            .is_some_and(|helper| helper.document.as_deref() == Some(path))
    {
        slot.take().expect("checked above").kill();
    }
}

// --- Helper side ------------------------------------------------------------------

/// Which file a path holds: replacing the file at the same path changes it.
#[derive(PartialEq, Eq, Clone, Copy, Debug)]
struct FileIdentity {
    device: u64,
    inode: u64,
    size: u64,
    modified_ns: i128,
}

impl FileIdentity {
    fn of(path: &Path) -> Option<Self> {
        use std::os::unix::fs::MetadataExt;
        let m = std::fs::metadata(path).ok()?;
        Some(Self {
            device: m.dev(),
            inode: m.ino(),
            size: m.size(),
            modified_ns: i128::from(m.mtime()) * 1_000_000_000 + i128::from(m.mtime_nsec()),
        })
    }
}

/// The document kept open between requests: reopening it for every page would be
/// expensive for large files.
#[derive(Default)]
struct Worker {
    open: Option<(PathBuf, FileIdentity, hayro::hayro_syntax::Pdf)>,
    /// Address space the helper had when it started; `None` outside the helper (tests),
    /// where no limit is set.
    base: Option<u64>,
}

impl Worker {
    fn document(&mut self, path: &Path) -> Result<&hayro::hayro_syntax::Pdf, Error> {
        use hayro::hayro_syntax::{LoadPdfError, Pdf};
        let identity = FileIdentity::of(path).ok_or(Error::Damaged)?;
        if self
            .open
            .as_ref()
            .is_none_or(|(p, id, _)| p != path || *id != identity)
        {
            self.open = None;
            if identity.size > MAX_FILE {
                return Err(Error::TooBig);
            }
            if let Some(base) = self.base {
                // Within MAX_FILE, the sum cannot overflow.
                limit_memory(base + identity.size + MEMORY_BUDGET)
                    .map_err(|_| Error::Unprotected)?;
            }
            let data = std::fs::read(path).map_err(|_| Error::Damaged)?;
            let pdf = Pdf::new(data).map_err(|e| match e {
                LoadPdfError::Decryption(_) => Error::Password,
                _ => Error::Damaged,
            })?;
            self.open = Some((path.to_owned(), identity, pdf));
        }
        Ok(&self.open.as_ref().expect("opened above").2)
    }

    fn handle(&mut self, request: Request) -> Reply {
        let result = match request {
            // hayro repairs what it can; a "PDF" without a single page is not one.
            Request::Count { path } => {
                self.document(&path)
                    .and_then(|pdf| match u32::try_from(pdf.pages().len()) {
                        Ok(0) => Err(Error::Damaged),
                        Ok(n) if n <= MAX_PAGES => Ok(Reply::Count(n)),
                        _ => Err(Error::TooBig),
                    })
            }
            Request::Render {
                path,
                index,
                max_width,
                max_height,
            } => self
                .document(&path)
                .and_then(|pdf| render_page(pdf, index as usize, max_width, max_height))
                .map(Reply::Page),
        };
        if resident_size().is_some_and(|rss| rss > RESET_RSS) {
            self.open = None;
        }
        result.unwrap_or_else(Reply::Error)
    }
}

fn render_page(
    pdf: &hayro::hayro_syntax::Pdf,
    index: usize,
    max_width: u32,
    max_height: u32,
) -> Result<Page, Error> {
    use hayro::hayro_interpret::InterpreterSettings;
    use hayro::vello_cpu::color::palette::css::WHITE;
    use hayro::{PixmapSettings, RenderCache, RenderSettings};

    let pages = pdf.pages();
    let page = pages.get(index).ok_or(Error::NoPage)?;
    let (w, h) = page.render_dimensions();
    if !(w.is_finite() && h.is_finite() && w >= 1.0 && h >= 1.0) {
        return Err(Error::NoPage);
    }
    let scale = (max_width as f32 / w).min(max_height as f32 / h);
    // hayro truncates the size to whole pixels; a page that becomes thinner than a pixel
    // has nothing to show.
    if w * scale < 1.0 || h * scale < 1.0 {
        return Err(Error::NoPage);
    }
    let settings = RenderSettings {
        // Without it, images are scaled up by repeating pixels, and comic pages show bands.
        force_image_interpolation: true,
        ..RenderSettings::default()
    };
    let pixmap = hayro::render(
        page,
        &RenderCache::new(),
        &InterpreterSettings::default(),
        &settings,
        &PixmapSettings {
            x_scale: scale,
            y_scale: scale,
            bg_color: WHITE,
        },
    );
    let (width, height) = (u32::from(pixmap.width()), u32::from(pixmap.height()));
    // Opaque white background: the alpha channel is always 255.
    let rgb = pixmap
        .data_as_u8_slice()
        .as_chunks::<4>()
        .0
        .iter()
        .flat_map(|px| [px[0], px[1], px[2]])
        .collect();
    Ok(Page { width, height, rgb })
}

/// Field of /proc/self/status, in bytes.
fn proc_status(field: &str) -> Option<u64> {
    let status = std::fs::read_to_string("/proc/self/status").ok()?;
    let line = status.lines().find(|l| l.starts_with(field))?;
    let kb: u64 = line[field.len()..]
        .trim()
        .trim_end_matches("kB")
        .trim()
        .parse()
        .ok()?;
    Some(kb * 1024)
}

fn resident_size() -> Option<u64> {
    proc_status("VmRSS:")
}

fn get_limit(resource: libc::__rlimit_resource_t) -> io::Result<libc::rlimit> {
    let mut limit = libc::rlimit {
        rlim_cur: 0,
        rlim_max: 0,
    };
    // SAFETY: getrlimit only writes the struct it is given.
    if unsafe { libc::getrlimit(resource, &mut limit) } != 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(limit)
}

/// Sets the soft limit of `resource` to `wanted`, or to the hard limit when that is lower
/// (an unprivileged process cannot raise it); the hard limit is kept. Returns the limit
/// in force afterwards, read back.
fn set_soft_limit(resource: libc::__rlimit_resource_t, wanted: u64) -> io::Result<u64> {
    let current = get_limit(resource)?;
    let soft = if current.rlim_max == libc::RLIM_INFINITY {
        wanted
    } else {
        wanted.min(current.rlim_max)
    };
    let limit = libc::rlimit {
        rlim_cur: soft,
        rlim_max: current.rlim_max,
    };
    // SAFETY: setrlimit only reads the struct.
    if unsafe { libc::setrlimit(resource, &limit) } != 0 {
        return Err(io::Error::last_os_error());
    }
    let applied = get_limit(resource)?.rlim_cur;
    if applied != soft {
        return Err(io::Error::other(format!("limit is {applied}, not {soft}")));
    }
    Ok(applied)
}

/// Allocations past `bytes` of address space fail, and Rust then aborts the helper.
fn limit_memory(bytes: u64) -> io::Result<u64> {
    set_soft_limit(libc::RLIMIT_AS, bytes)
}

/// Runs the helper until the app closes its input; returns the exit code (0, 1 if the
/// app went away, [`EXIT_NO_LIMIT`] without its limits), which main must keep as it is:
/// the app reads it. Called before anything else in main.
pub fn worker_main() -> u8 {
    // Without its limits the helper must not render: a malicious file could take all the
    // memory of the system. It says why and exits; the app shows the error.
    let refuse = |what: &str, e: io::Error| {
        eprintln!("traco: the PDF helper could not limit its {what}: {e}");
        EXIT_NO_LIMIT
    };
    // A crash of the helper is expected with malicious files: no core dumps.
    if let Err(e) = set_soft_limit(libc::RLIMIT_CORE, 0) {
        return refuse("core dumps", e);
    }
    let Some(base) = proc_status("VmSize:") else {
        return refuse("memory", io::Error::other("no VmSize in /proc/self/status"));
    };
    match limit_memory(base + MEMORY_BUDGET) {
        // The line the release tests look for, as evidence that the limit is in force.
        Ok(limit) => eprintln!(
            "traco: PDF helper started, address space limited to {} MiB",
            limit >> 20
        ),
        Err(e) => return refuse("memory", e),
    }
    let mut worker = Worker {
        open: None,
        base: Some(base),
    };
    // A panic is caught and answered as an error; one line in the log is enough, and it
    // does not look like a crash of the app.
    std::panic::set_hook(Box::new(|info| {
        eprintln!("traco: the PDF renderer failed on a page: {info}")
    }));
    let mut input = BufReader::new(io::stdin().lock());
    let mut output = BufWriter::with_capacity(1 << 20, io::stdout().lock());
    loop {
        // End of input: the app closed or no longer needs the helper.
        let Ok(request) = read_request(&mut input) else {
            return 0;
        };
        // hayro has bugs that panic on odd files; the helper survives them.
        let reply =
            std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| worker.handle(request)))
                .unwrap_or_else(|_| {
                    worker.open = None;
                    Reply::Error(Error::Crashed)
                });
        if write_reply(&mut output, &reply).is_err() {
            return 1;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A PDF whose objects are given in order; the cross-reference table is computed.
    pub fn pdf(objects: &[Vec<u8>]) -> Vec<u8> {
        let mut out = b"%PDF-1.4\n".to_vec();
        let mut offsets = Vec::new();
        for (i, object) in objects.iter().enumerate() {
            offsets.push(out.len());
            out.extend_from_slice(format!("{} 0 obj\n", i + 1).as_bytes());
            out.extend_from_slice(object);
            out.extend_from_slice(b"\nendobj\n");
        }
        let xref = out.len();
        out.extend_from_slice(
            format!("xref\n0 {}\n0000000000 65535 f \n", objects.len() + 1).as_bytes(),
        );
        for offset in offsets {
            out.extend_from_slice(format!("{offset:010} 00000 n \n").as_bytes());
        }
        out.extend_from_slice(
            format!(
                "trailer\n<< /Size {} /Root 1 0 R >>\nstartxref\n{xref}\n%%EOF\n",
                objects.len() + 1
            )
            .as_bytes(),
        );
        out
    }

    fn stream(dict: &str, data: &[u8]) -> Vec<u8> {
        let mut out = format!("<< {dict} /Length {} >>\nstream\n", data.len()).into_bytes();
        out.extend_from_slice(data);
        out.extend_from_slice(b"\nendstream");
        out
    }

    /// One 300 x 400 pt page: a magenta rectangle on the left half, a 2 x 1 image
    /// (blue, then green) in the top right corner, and nothing else.
    fn sample_pdf() -> Vec<u8> {
        let content = b"1 0 1 rg 0 0 150 400 re f q 150 0 0 100 150 300 cm /Im0 Do Q";
        pdf(&[
            b"<< /Type /Catalog /Pages 2 0 R >>".to_vec(),
            b"<< /Type /Pages /Kids [3 0 R] /Count 1 >>".to_vec(),
            b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 300 400] /Resources << /XObject << /Im0 5 0 R >> >> /Contents 4 0 R >>".to_vec(),
            stream("", content),
            stream("/Type /XObject /Subtype /Image /Width 2 /Height 1 /ColorSpace /DeviceRGB /BitsPerComponent 8", &[0, 0, 255, 0, 255, 0]),
        ])
    }

    fn temp_file(name: &str, bytes: &[u8]) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("traco-pdf-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let file = dir.join(name);
        std::fs::write(&file, bytes).unwrap();
        file
    }

    fn rendered(worker: &mut Worker, path: &Path, index: u32) -> Result<Page, Error> {
        match worker.handle(Request::Render {
            path: path.to_owned(),
            index,
            max_width: 1800,
            max_height: 16000,
        }) {
            Reply::Page(page) => Ok(page),
            Reply::Error(e) => Err(e),
            Reply::Count(_) => panic!("count for a render"),
        }
    }

    #[test]
    fn page_is_drawn_at_the_reader_size_on_white() {
        let file = temp_file("sample.pdf", &sample_pdf());
        let mut worker = Worker::default();
        assert!(matches!(
            worker.handle(Request::Count { path: file.clone() }),
            Reply::Count(1)
        ));
        let page = rendered(&mut worker, &file, 0).expect("the page renders");
        // 300 x 400 pt fitted to the maximum width keeps the proportions.
        assert_eq!((page.width, page.height), (1800, 2400));
        let at = |x: f64, y: f64| {
            let i = ((y * page.height as f64) as usize * page.width as usize
                + (x * page.width as f64) as usize)
                * 3;
            [page.rgb[i], page.rgb[i + 1], page.rgb[i + 2]]
        };
        assert_eq!(at(0.25, 0.5), [255, 0, 255], "vector fill");
        assert_eq!(at(0.75, 0.5), [255, 255, 255], "background");
        assert_eq!(at(0.6, 0.1), [0, 0, 255], "left pixel of the image");
        assert_eq!(at(0.9, 0.1), [0, 255, 0], "right pixel of the image");
        assert_eq!(rendered(&mut worker, &file, 1).err(), Some(Error::NoPage));
    }

    #[test]
    fn damaged_files_are_errors() {
        let mut worker = Worker::default();
        let mut bytes = sample_pdf();
        bytes.truncate(40);
        assert_eq!(
            rendered(&mut worker, &temp_file("damaged.pdf", &bytes), 0).err(),
            Some(Error::Damaged)
        );
        assert_eq!(
            rendered(&mut worker, &temp_file("noise.pdf", &[0x5a; 4096]), 0).err(),
            Some(Error::Damaged)
        );
        assert_eq!(
            rendered(&mut worker, Path::new("/nonexistent/file.pdf"), 0).err(),
            Some(Error::Damaged)
        );
    }

    #[test]
    fn replaced_file_is_reopened() {
        let dir = std::env::temp_dir().join(format!("traco-pdf-id-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let file = dir.join("book.pdf");
        std::fs::write(&file, b"first").unwrap();
        let before = FileIdentity::of(&file).unwrap();
        assert_eq!(FileIdentity::of(&file), Some(before));
        // Replaced the usual way: a new file renamed over the old one.
        let new = dir.join("new.pdf");
        std::fs::write(&new, sample_pdf()).unwrap();
        std::fs::rename(&new, &file).unwrap();
        assert_ne!(FileIdentity::of(&file), Some(before));
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn protocol_round_trip() {
        let mut bytes = Vec::new();
        let path = PathBuf::from(std::ffi::OsStr::from_bytes(b"/tmp/odd \xff name.pdf"));
        write_request(
            &mut bytes,
            &Request::Render {
                path: path.clone(),
                index: 7,
                max_width: 10,
                max_height: 20,
            },
        )
        .unwrap();
        let Request::Render {
            path: p,
            index,
            max_width,
            max_height,
        } = read_request(&mut bytes.as_slice()).unwrap()
        else {
            panic!("wrong request");
        };
        assert_eq!((p, index, max_width, max_height), (path, 7, 10, 20));

        let mut bytes = Vec::new();
        write_reply(
            &mut bytes,
            &Reply::Page(Page {
                width: 2,
                height: 1,
                rgb: vec![1, 2, 3, 4, 5, 6],
            }),
        )
        .unwrap();
        let Reply::Page(page) = read_reply(&mut bytes.as_slice()).unwrap() else {
            panic!("wrong reply")
        };
        assert_eq!(
            (page.width, page.height, page.rgb),
            (2, 1, vec![1, 2, 3, 4, 5, 6])
        );

        // A size that does not fit is refused before allocating anything.
        let mut huge = vec![1];
        huge.extend_from_slice(&u32::MAX.to_le_bytes());
        huge.extend_from_slice(&u32::MAX.to_le_bytes());
        assert!(read_reply(&mut huge.as_slice()).is_err());
    }

    // The helper's supervision, with shell scripts standing in for it.

    fn script(body: &'static str) -> fn() -> Result<Command, Error> {
        // A fn pointer cannot capture; each test passes its own body through a static.
        thread_local!(static BODY: std::cell::Cell<&'static str> = const { std::cell::Cell::new("") });
        BODY.with(|b| b.set(body));
        fn command() -> Result<Command, Error> {
            let mut c = Command::new("sh");
            c.arg("-c").arg(BODY.with(|b| b.get()));
            Ok(c)
        }
        command
    }

    fn count_request() -> Request {
        Request::Count {
            path: "/x.pdf".into(),
        }
    }

    #[test]
    fn a_helper_that_aborts_means_too_large() {
        let slot = Mutex::new(None);
        let result = ask_with(
            &slot,
            script("head -c 1 > /dev/null; kill -ABRT $$"),
            TIMEOUT,
            &count_request(),
            &|| false,
        );
        assert_eq!(result.err(), Some(Error::TooLarge));
        assert!(
            slot.lock().unwrap().is_none(),
            "the dead helper is not reused"
        );
    }

    #[test]
    fn a_slow_helper_is_killed() {
        let slot = Mutex::new(None);
        let started = Instant::now();
        let result = ask_with(
            &slot,
            script("exec sleep 30"),
            Duration::from_millis(300),
            &count_request(),
            &|| false,
        );
        assert_eq!(result.err(), Some(Error::TooSlow));
        assert!(started.elapsed() < Duration::from_secs(5));
    }

    #[test]
    fn cancelling_kills_the_helper() {
        let slot = Mutex::new(None);
        let started = Instant::now();
        let result = ask_with(
            &slot,
            script("exec sleep 30"),
            TIMEOUT,
            &count_request(),
            &|| started.elapsed() > Duration::from_millis(200),
        );
        assert_eq!(result.err(), Some(Error::Cancelled));
        assert!(started.elapsed() < Duration::from_secs(5));
    }

    #[test]
    fn replies_are_read_and_the_helper_is_kept() {
        let slot = Mutex::new(None);
        // Answers "3 pages" to every request.
        let command =
            script("while head -c 23 > /dev/null; do printf '\\000\\003\\000\\000\\000'; done");
        let request = Request::Count {
            path: "/abcde".into(),
        };
        assert!(matches!(
            ask_with(&slot, command, TIMEOUT, &request, &|| false),
            Ok(Reply::Count(3))
        ));
        assert!(slot.lock().unwrap().is_some());
        assert!(matches!(
            ask_with(&slot, command, TIMEOUT, &request, &|| false),
            Ok(Reply::Count(3))
        ));
    }

    /// The reader closed the document while the helper was answering. The first
    /// check, before the request is sent, still finds it wanted; every later one does not.
    #[test]
    fn a_reply_to_a_closed_document_frees_the_helper() {
        let slot = Mutex::new(None);
        let command =
            script("while head -c 23 > /dev/null; do printf '\\000\\003\\000\\000\\000'; done");
        let checks = std::cell::Cell::new(0);
        let closed = || {
            checks.set(checks.get() + 1);
            checks.get() > 1
        };
        let result = ask_with(&slot, command, TIMEOUT, &count_request(), &closed);
        assert_eq!(result.err(), Some(Error::Cancelled));
        assert!(
            slot.lock().unwrap().is_none(),
            "the helper and the document it holds are gone"
        );
        // The next document starts a helper of its own.
        assert!(matches!(
            ask_with(&slot, command, TIMEOUT, &count_request(), &|| false),
            Ok(Reply::Count(3))
        ));
    }

    /// The document is closed right after the last check made with the lock
    /// held, while `release` finds the helper busy and leaves it: the request that is
    /// ending frees it.
    #[test]
    fn a_document_closed_as_its_reply_returns_frees_the_helper() {
        let slot = Mutex::new(None);
        let command =
            script("while head -c 23 > /dev/null; do printf '\\000\\003\\000\\000\\000'; done");
        let checks = std::cell::Cell::new(0);
        let closed = || {
            checks.set(checks.get() + 1);
            checks.get() > 2
        };
        let _ = ask_with(&slot, command, TIMEOUT, &count_request(), &closed);
        assert!(
            slot.lock().unwrap().is_none(),
            "the helper and the document it holds are gone"
        );
    }

    /// A document opened again (the same file, another session) uses the helper
    /// after the request of the closed one: that request's late release leaves it alone.
    #[test]
    fn a_late_release_spares_a_later_session() {
        let slot = Mutex::new(None);
        let command =
            script("while head -c 23 > /dev/null; do printf '\\000\\003\\000\\000\\000'; done");
        assert!(ask_with(&slot, command, TIMEOUT, &count_request(), &|| false).is_ok());
        let first = slot.lock().unwrap().as_ref().unwrap().serial;
        assert!(ask_with(&slot, command, TIMEOUT, &count_request(), &|| false).is_ok());
        release_after(&slot, first);
        assert!(slot.lock().unwrap().is_some(), "used since: kept");
        let second = slot.lock().unwrap().as_ref().unwrap().serial;
        release_after(&slot, second);
        assert!(slot.lock().unwrap().is_none(), "unused since: freed");
    }

    /// What the helper answers reaches the app as it was. Only the errors the
    /// helper itself finds travel this way; the others come from how it stopped.
    #[test]
    fn errors_keep_their_kind_through_the_protocol() {
        for error in [
            Error::Damaged,
            Error::Password,
            Error::NoPage,
            Error::TooBig,
            Error::Unprotected,
        ] {
            assert_eq!(Error::from_code(error.code()), error);
        }
        for error in [
            Error::TooLarge,
            Error::TooSlow,
            Error::Crashed,
            Error::Cancelled,
            Error::Unavailable("x".into()),
        ] {
            assert_eq!(Error::from_code(error.code()), Error::Crashed, "{error:?}");
        }
        // A reply as written by the helper and read by the app.
        let mut bytes = Vec::new();
        write_reply(&mut bytes, &Reply::Error(Error::Unprotected)).unwrap();
        assert!(matches!(
            read_reply(&mut &bytes[..]),
            Ok(Reply::Error(Error::Unprotected))
        ));
    }

    #[test]
    fn a_helper_without_its_limit_is_unprotected() {
        let slot = Mutex::new(None);
        let result = ask_with(&slot, script("exit 3"), TIMEOUT, &count_request(), &|| {
            false
        });
        assert_eq!(result.err(), Some(Error::Unprotected));
    }

    #[test]
    fn a_waiting_request_leaves_when_cancelled() {
        let slot = Mutex::new(None);
        let busy = slot.lock().unwrap();
        let started = Instant::now();
        std::thread::scope(|s| {
            let waiting = s.spawn(|| {
                ask_with(
                    &slot,
                    script("exec sleep 30"),
                    TIMEOUT,
                    &count_request(),
                    &|| started.elapsed() > Duration::from_millis(200),
                )
            });
            assert_eq!(waiting.join().unwrap().err(), Some(Error::Cancelled));
        });
        assert!(started.elapsed() < Duration::from_secs(2));
        drop(busy);
    }

    #[test]
    fn closing_a_document_stops_only_its_helper() {
        let slot = Mutex::new(None);
        let command =
            script("while head -c 23 > /dev/null; do printf '\\000\\003\\000\\000\\000'; done");
        let request = Request::Count {
            path: "/abcde".into(),
        };
        assert!(ask_with(&slot, command, TIMEOUT, &request, &|| false).is_ok());
        release_in(&slot, Path::new("/other"));
        assert!(
            slot.lock().unwrap().is_some(),
            "another document keeps the helper"
        );
        release_in(&slot, Path::new("/abcde"));
        assert!(slot.lock().unwrap().is_none());
    }

    #[test]
    fn files_too_large_are_refused_before_reading() {
        let path = std::env::temp_dir().join(format!("traco-huge-{}.pdf", std::process::id()));
        // Sparse: takes no disk space.
        std::fs::File::create(&path)
            .unwrap()
            .set_len(MAX_FILE + 1)
            .unwrap();
        let mut worker = Worker::default();
        assert!(matches!(
            worker.handle(Request::Count { path: path.clone() }),
            Reply::Error(Error::TooBig)
        ));
        std::fs::remove_file(&path).unwrap();
    }

    /// Run in a child process by the next test, under a finite hard limit.
    #[test]
    #[ignore = "run by limits_respect_an_inherited_hard_limit"]
    fn limits_child() {
        let hard = get_limit(libc::RLIMIT_AS).unwrap().rlim_max;
        assert_ne!(hard, libc::RLIM_INFINITY, "run under ulimit -H -v");
        // Asking for more than the hard limit gets the hard limit, which stays.
        assert_eq!(limit_memory(u64::MAX / 2).unwrap(), hard);
        assert_eq!(get_limit(libc::RLIMIT_AS).unwrap().rlim_max, hard);
        // Asking for less gets exactly that.
        let lower = hard - (1 << 20);
        assert_eq!(limit_memory(lower).unwrap(), lower);
        assert_eq!(set_soft_limit(libc::RLIMIT_CORE, 0).unwrap(), 0);
    }

    #[test]
    fn limits_respect_an_inherited_hard_limit() {
        let exe = std::env::current_exe().unwrap();
        // 64 GiB of address space: finite, and enough for the test binary.
        let output = Command::new("sh")
            .arg("-c")
            .arg("ulimit -v 67108864 && exec \"$0\" --ignored --exact pdf::tests::limits_child --test-threads=1")
            .arg(&exe)
            .output()
            .unwrap();
        let stdout = String::from_utf8_lossy(&output.stdout);
        assert!(
            output.status.success() && stdout.contains("1 passed"),
            "{stdout}"
        );
    }

    #[test]
    fn messages_for_the_user() {
        assert_eq!(Error::Cancelled.message(), None);
        assert!(Error::TooLarge.message().is_some());
        for e in [
            Error::Damaged,
            Error::Password,
            Error::NoPage,
            Error::TooBig,
        ] {
            assert_eq!(Error::from_code(e.code()), e);
        }
    }
}
