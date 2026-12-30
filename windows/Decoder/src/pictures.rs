//! Images, decoded and reduced to what the screen needs: `src/images.rs` of the Linux app.
use std::io::Cursor;

use image::imageops::FilterType;
use image::{DynamicImage, ImageError, ImageReader};

use crate::protocol::{Error, Target};
use crate::system::SharedPixels;

pub fn decode(data: &[u8], target: Target) -> Result<SharedPixels, Error> {
    // By content, not by extension: comic files sometimes lie.
    let image = ImageReader::new(Cursor::new(data))
        .with_guessed_format()
        .map_err(|_| Error::Damaged)?
        .decode()
        .map_err(|e| match e {
            ImageError::Limits(_) => Error::TooLarge,
            _ => Error::Damaged,
        })?;
    share(&reduce(image, target))
}

/// Never enlarges: the screen does it better, and with less memory.
fn reduce(image: DynamicImage, target: Target) -> DynamicImage {
    let (width, height) = (f64::from(image.width()), f64::from(image.height()));
    let (x, y) = (f64::from(target.width) / width, f64::from(target.height) / height);
    let scale = if target.cover { x.max(y) } else { x.min(y) };
    if scale >= 1.0 {
        return image;
    }
    let size = |side: f64| ((side * scale).round() as u32).max(1);
    if target.cover {
        image.thumbnail_exact(size(width), size(height))
    } else {
        image.resize_exact(size(width), size(height), FilterType::Triangle)
    }
}

fn share(image: &DynamicImage) -> Result<SharedPixels, Error> {
    let converted;
    let rgb = match image {
        DynamicImage::ImageRgb8(rgb) => rgb,
        other => {
            converted = other.to_rgb8();
            &converted
        }
    };
    SharedPixels::new(rgb.width(), rgb.height(), |pixels| {
        for (to, from) in pixels.as_chunks_mut::<4>().0.iter_mut().zip(rgb.as_raw().as_chunks::<3>().0) {
            *to = [from[2], from[1], from[0], 255];
        }
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reduces_to_fit_or_to_cover_and_never_enlarges() {
        let size = |width, height, cover| {
            let image = reduce(DynamicImage::new_rgb8(400, 200), Target { width, height, cover });
            (image.width(), image.height())
        };
        assert_eq!(size(100, 100, false), (100, 50));
        assert_eq!(size(100, 100, true), (200, 100));
        assert_eq!(size(1000, 1000, false), (400, 200));
        assert_eq!(size(1, 1, false), (1, 1));
    }
}
