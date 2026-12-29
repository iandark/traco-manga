//! render-hayro FILE PAGE OUT.ppm LIMIT(0|1): renders one page as src/pdf.rs does on Linux.
use hayro::hayro_interpret::InterpreterSettings;
use hayro::hayro_syntax::Pdf;
use hayro::vello_cpu::color::palette::css::WHITE;
use hayro::{PixmapSettings, RenderCache, RenderSettings};

/// Same limit as Linux: what the process has when it starts, the file and 1 GiB.
fn limit_memory(file: u64) {
    #[allow(deprecated)]
    unsafe {
        let mut info: libc::mach_task_basic_info = std::mem::zeroed();
        let mut count = (size_of::<libc::mach_task_basic_info>() / 4) as u32;
        let port = libc::mach_task_self();
        assert_eq!(libc::task_info(port, libc::MACH_TASK_BASIC_INFO, (&raw mut info).cast(), &mut count), 0);
        let size = info.virtual_size + file + (1 << 30);
        let limit = libc::rlimit { rlim_cur: size, rlim_max: libc::RLIM_INFINITY };
        if libc::setrlimit(libc::RLIMIT_AS, &limit) != 0 {
            std::process::exit(3);
        }
    }
}

fn main() {
    let started = std::time::Instant::now();
    let args: Vec<String> = std::env::args().collect();
    let size = std::fs::metadata(&args[1]).expect("file").len();
    if args[4] == "1" {
        limit_memory(size);
    }
    let Ok(pdf) = Pdf::new(std::fs::read(&args[1]).expect("read")) else { std::process::exit(4) };
    let index: usize = args[2].parse().expect("page");
    let pages = pdf.pages();
    let Some(page) = pages.get(index) else { std::process::exit(4) };
    let (w, h) = page.render_dimensions();
    let scale = (1800.0 / w).min(16000.0 / h);
    let settings = RenderSettings { force_image_interpolation: true, ..RenderSettings::default() };
    let pixmap = hayro::render(
        page,
        &RenderCache::new(),
        &InterpreterSettings::default(),
        &settings,
        &PixmapSettings { x_scale: scale, y_scale: scale, bg_color: WHITE },
    );
    eprintln!("render_ms {}", started.elapsed().as_secs_f64() * 1000.0);
    let mut out = format!("P6 {} {} 255\n", pixmap.width(), pixmap.height()).into_bytes();
    out.extend(pixmap.data_as_u8_slice().as_chunks::<4>().0.iter().flat_map(|p| [p[0], p[1], p[2]]));
    std::fs::write(&args[3], out).expect("write");
}
