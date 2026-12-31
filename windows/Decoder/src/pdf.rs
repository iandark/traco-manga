//! PDF pages, drawn by hayro: `linux/src/pdf.rs` of the Linux app, without its helper process, which here
//! is the whole program.
use std::sync::Arc;

use hayro::hayro_interpret::InterpreterSettings;
use hayro::hayro_syntax::{LoadPdfError, Pdf};
use hayro::vello_cpu::color::palette::css::WHITE;
use hayro::{PixmapSettings, RenderCache, RenderSettings};

use crate::protocol::{Error, Target};
use crate::system::{MappedFile, SharedPixels};

/// Most pages a PDF may have: the reader keeps one entry per page.
const MAX_PAGES: usize = 100_000;

pub fn open(file: MappedFile) -> Result<(Pdf, u32), Error> {
    let pdf = Pdf::new(Arc::new(file)).map_err(|e| match e {
        LoadPdfError::Decryption(_) => Error::Password,
        _ => Error::Damaged,
    })?;
    // hayro repairs what it can; a "PDF" without a single page is not one.
    match pdf.pages().len() {
        0 => Err(Error::Damaged),
        count if count <= MAX_PAGES => Ok((pdf, count as u32)),
        _ => Err(Error::TooBig),
    }
}

pub fn page(pdf: &Pdf, index: u32, target: Target) -> Result<SharedPixels, Error> {
    let pages = pdf.pages();
    let page = pages.get(index as usize).ok_or(Error::NoPage)?;
    let (width, height) = page.render_dimensions();
    if !(width.is_finite() && height.is_finite() && width >= 1.0 && height >= 1.0) {
        return Err(Error::NoPage);
    }
    let scale = (target.width as f32 / width).min(target.height as f32 / height);
    // hayro truncates the size to whole pixels; a page that becomes thinner than a pixel has
    // nothing to show.
    if width * scale < 1.0 || height * scale < 1.0 {
        return Err(Error::NoPage);
    }
    // Without interpolation, images are scaled up by repeating pixels, and comic pages show bands.
    let settings = RenderSettings { force_image_interpolation: true, ..RenderSettings::default() };
    let pixmap = hayro::render(
        page,
        &RenderCache::new(),
        &InterpreterSettings::default(),
        &settings,
        &PixmapSettings { x_scale: scale, y_scale: scale, bg_color: WHITE },
    );
    SharedPixels::new(u32::from(pixmap.width()), u32::from(pixmap.height()), |pixels| {
        let rows = pixmap.data_as_u8_slice().as_chunks::<4>().0;
        for (to, from) in pixels.as_chunks_mut::<4>().0.iter_mut().zip(rows) {
            *to = [from[2], from[1], from[0], 255];
        }
    })
}
