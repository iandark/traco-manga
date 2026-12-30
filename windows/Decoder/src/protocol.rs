//! What the app and the decoder agree on. The app side is `Traco/Decoding/DecoderProtocol.cs`.
//!
//! Requests and replies go through the standard input and output, one at a time; integers are
//! little-endian. Files arrive as handles that the app opened and duplicated into this process, which
//! has no permission to open any. Pixels go back as a handle to shared memory, which the app takes.
//!
//! Request: kind (u8) and file (u64), followed by
//!   0 open PDF         nothing                          -> page count (u32)
//!   1 PDF page         index, max width, max height     -> image       (file is ignored)
//!   2 extract archive  output file (u64)                -> count (u32) and, for each page in reading
//!                                                          order, offset (u64) and length (u64)
//!   3 image            offset, length (u64), max width, max height, cover (u8)  -> image
//!   4 list ZIP         nothing                          -> count (u32) and, for each page in reading
//!                                                          order, its number (u32) in the file; no
//!                                                          pages when it is another format
//!   5 ZIP page         number, max width, max height    -> image
//! Reply: 0 and the answer, or the code of an `Error`. Image: handle (u64), width, height (u32).
use std::io::{self, Read, Write};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u8)]
pub enum Error {
    /// Not a file of its kind, or damaged beyond repair.
    Damaged = 1,
    Password = 2,
    /// The document has no page with that number, or the page has no size.
    NoPage = 3,
    /// The archive has no images.
    Empty = 4,
    UnrecognizedFormat = 5,
    TooManyImages = 6,
    TooManyEntries = 7,
    TooLargeExtracted = 8,
    /// The file is larger, or has more pages, than can be opened.
    TooBig = 9,
    CannotWrite = 10,
    /// The page needs more memory than is allowed.
    TooLarge = 11,
}

/// Exit code of a decoder that was started without its restrictions: it serves nothing.
pub const EXIT_UNPROTECTED: i32 = 3;

/// The size that an image must fit in, or that it must cover.
#[derive(Clone, Copy)]
pub struct Target {
    pub width: u32,
    pub height: u32,
    pub cover: bool,
}

pub enum Request {
    OpenPdf { file: u64 },
    PdfPage { index: u32, target: Target },
    Extract { file: u64, output: u64 },
    Image { file: u64, offset: u64, length: u64, target: Target },
    ListZip { file: u64 },
    ZipPage { file: u64, number: u32, target: Target },
}

pub struct Extent {
    pub offset: u64,
    pub length: u64,
}

pub enum Reply {
    Count(u32),
    Extents(Vec<Extent>),
    Numbers(Vec<u32>),
    Image { handle: u64, width: u32, height: u32 },
}

/// The next request, or `None` when the app closed the input.
pub fn read(input: &mut impl Read) -> io::Result<Option<Request>> {
    let mut kind = [0];
    if input.read(&mut kind)? == 0 {
        return Ok(None);
    }
    let file = u64(input)?;
    Ok(Some(match kind[0] {
        0 => Request::OpenPdf { file },
        1 => Request::PdfPage {
            index: u32(input)?,
            target: Target { width: u32(input)?, height: u32(input)?, cover: false },
        },
        2 => Request::Extract { file, output: u64(input)? },
        3 => Request::Image {
            file,
            offset: u64(input)?,
            length: u64(input)?,
            target: Target { width: u32(input)?, height: u32(input)?, cover: u8(input)? != 0 },
        },
        4 => Request::ListZip { file },
        5 => Request::ZipPage {
            file,
            number: u32(input)?,
            target: Target { width: u32(input)?, height: u32(input)?, cover: false },
        },
        _ => return Err(io::ErrorKind::InvalidData.into()),
    }))
}

pub fn write(output: &mut impl Write, reply: &Result<Reply, Error>) -> io::Result<()> {
    match reply {
        Ok(Reply::Count(count)) => {
            output.write_all(&[0])?;
            output.write_all(&count.to_le_bytes())?;
        }
        Ok(Reply::Extents(extents)) => {
            output.write_all(&[0])?;
            output.write_all(&(extents.len() as u32).to_le_bytes())?;
            for extent in extents {
                output.write_all(&extent.offset.to_le_bytes())?;
                output.write_all(&extent.length.to_le_bytes())?;
            }
        }
        Ok(Reply::Numbers(numbers)) => {
            output.write_all(&[0])?;
            output.write_all(&(numbers.len() as u32).to_le_bytes())?;
            for number in numbers {
                output.write_all(&number.to_le_bytes())?;
            }
        }
        Ok(Reply::Image { handle, width, height }) => {
            output.write_all(&[0])?;
            output.write_all(&handle.to_le_bytes())?;
            output.write_all(&width.to_le_bytes())?;
            output.write_all(&height.to_le_bytes())?;
        }
        Err(error) => output.write_all(&[*error as u8])?,
    }
    output.flush()
}

fn bytes<const N: usize>(input: &mut impl Read) -> io::Result<[u8; N]> {
    let mut bytes = [0; N];
    input.read_exact(&mut bytes)?;
    Ok(bytes)
}

fn u8(input: &mut impl Read) -> io::Result<u8> {
    Ok(bytes::<1>(input)?[0])
}

fn u32(input: &mut impl Read) -> io::Result<u32> {
    Ok(u32::from_le_bytes(bytes(input)?))
}

fn u64(input: &mut impl Read) -> io::Result<u64> {
    Ok(u64::from_le_bytes(bytes(input)?))
}
