//! Opens the files that come from outside: comics, images and PDFs. The app starts it without
//! permission to open files or use the network, and with limited memory; when a file makes it crash,
//! use too much memory or take too long, only that page fails, and the app starts another one.
mod archive;
mod names;
mod pdf;
mod pictures;
mod protocol;
mod system;

use std::io::{self, BufWriter};
use std::panic::{AssertUnwindSafe, catch_unwind};

use hayro::hayro_syntax::Pdf;

use protocol::{EXIT_UNPROTECTED, Error, Reply, Request};
use system::{Handle, MappedFile, SharedPixels};

fn main() -> io::Result<()> {
    system::end_quietly_on_crash();
    if !system::is_confined() {
        std::process::exit(EXIT_UNPROTECTED);
    }
    let (mut input, mut output) = (io::stdin().lock(), BufWriter::new(io::stdout().lock()));
    let mut open = None;
    while let Some(request) = protocol::read(&mut input)? {
        // A bug that a broken file finds in a decoder is an error of that file.
        let reply = catch_unwind(AssertUnwindSafe(|| answer(request, &mut open)));
        protocol::write(&mut output, &reply.unwrap_or(Err(Error::Damaged)))?;
    }
    Ok(())
}

fn answer(request: Request, open: &mut Option<Pdf>) -> Result<Reply, Error> {
    match request {
        Request::OpenPdf { file } => {
            *open = None;
            let (pdf, count) = pdf::open(MappedFile::new(&Handle::from_app(file))?)?;
            *open = Some(pdf);
            Ok(Reply::Count(count))
        }
        Request::PdfPage { index, target } => {
            pdf::page(open.as_ref().ok_or(Error::NoPage)?, index, target).map(image)
        }
        Request::Extract { file, output } => {
            let (file, output) = (Handle::from_app(file), Handle::from_app(output));
            archive::extract(&MappedFile::new(&file)?, &output, archive::LIMITS).map(Reply::Extents)
        }
        Request::ListZip { file } => {
            let file = Handle::from_app(file);
            archive::list_zip(&MappedFile::new(&file)?, archive::LIMITS).map(Reply::Numbers)
        }
        Request::ZipPage { file, number, target } => {
            let file = Handle::from_app(file);
            let data = archive::zip_page(&MappedFile::new(&file)?, number, archive::LIMITS)?;
            pictures::decode(&data, target).map(image)
        }
        Request::Image { file, offset, length, target } => {
            let file = Handle::from_app(file);
            // Checked before allocating: the file may have changed since the app looked at it.
            if offset.checked_add(length).is_none_or(|end| file.size().map_or(true, |size| end > size)) {
                return Err(Error::Damaged);
            }
            let length = usize::try_from(length).map_err(|_| Error::TooBig)?;
            pictures::decode(&file.read_at(offset, length)?, target).map(image)
        }
    }
}

fn image(pixels: SharedPixels) -> Reply {
    let (width, height) = (pixels.width, pixels.height);
    Reply::Image { handle: pixels.give(), width, height }
}
