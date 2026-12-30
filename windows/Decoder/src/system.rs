//! What the decoder asks of Windows: files read as memory, pixels shared with the app, and the
//! proof that its memory is limited.
use std::ffi::c_void;
use std::ptr::null;

use windows_sys::Win32::Foundation::{CloseHandle, HANDLE, INVALID_HANDLE_VALUE};
use windows_sys::Win32::Security::{GetTokenInformation, TokenIsAppContainer};
use windows_sys::Win32::Storage::FileSystem::{GetFileSizeEx, ReadFile, WriteFile};
use windows_sys::Win32::System::Diagnostics::Debug::{
    SEM_FAILCRITICALERRORS, SEM_NOGPFAULTERRORBOX, SetErrorMode,
};
use windows_sys::Win32::System::IO::{OVERLAPPED, OVERLAPPED_0, OVERLAPPED_0_0};
use windows_sys::Win32::System::JobObjects::{
    JOB_OBJECT_LIMIT_PROCESS_MEMORY, JOBOBJECT_EXTENDED_LIMIT_INFORMATION,
    JobObjectExtendedLimitInformation, QueryInformationJobObject,
};
use windows_sys::Win32::System::Memory::{
    CreateFileMappingW, FILE_MAP_READ, FILE_MAP_WRITE, MEMORY_MAPPED_VIEW_ADDRESS, MapViewOfFile,
    PAGE_READONLY, PAGE_READWRITE, UnmapViewOfFile,
};

use crate::protocol::Error;

/// A handle that the app put in this process, closed when dropped.
pub struct Handle(HANDLE);

impl Handle {
    /// The value comes from the app, which duplicated the handle into this process.
    pub fn from_app(value: u64) -> Self {
        Self(value as usize as HANDLE)
    }

    pub fn size(&self) -> Result<u64, Error> {
        let mut size = 0;
        // SAFETY: only writes `size`; an invalid handle is reported as an error.
        if unsafe { GetFileSizeEx(self.0, &mut size) } == 0 {
            return Err(Error::Damaged);
        }
        Ok(size as u64)
    }

    /// Writes everything at `offset`, whatever the position of the file, which the app shares.
    pub fn write_at(&self, mut data: &[u8], mut offset: u64) -> Result<(), Error> {
        while !data.is_empty() {
            let mut at = position(offset);
            let (length, mut written) = (data.len().min(1 << 30) as u32, 0);
            // SAFETY: the buffer is valid for `length`, and the handle is synchronous.
            let ok = unsafe { WriteFile(self.0, data.as_ptr(), length, &mut written, &mut at) };
            if ok == 0 || written == 0 {
                return Err(Error::CannotWrite);
            }
            data = &data[written as usize..];
            offset += u64::from(written);
        }
        Ok(())
    }

    /// A part of the file, copied to memory.
    pub fn read_at(&self, mut offset: u64, length: usize) -> Result<Vec<u8>, Error> {
        let mut data = vec![0; length];
        let mut rest = &mut data[..];
        while !rest.is_empty() {
            let mut at = position(offset);
            let (length, mut read) = (rest.len().min(1 << 30) as u32, 0);
            // SAFETY: the buffer is valid for `length`, and the handle is synchronous.
            let ok = unsafe { ReadFile(self.0, rest.as_mut_ptr(), length, &mut read, &mut at) };
            if ok == 0 || read == 0 {
                return Err(Error::Damaged);
            }
            rest = &mut rest[read as usize..];
            offset += u64::from(read);
        }
        Ok(data)
    }
}

impl Drop for Handle {
    fn drop(&mut self) {
        // SAFETY: owned by this value.
        unsafe { CloseHandle(self.0) };
    }
}

fn position(offset: u64) -> OVERLAPPED {
    OVERLAPPED {
        Anonymous: OVERLAPPED_0 {
            Anonymous: OVERLAPPED_0_0 {
                Offset: offset as u32,
                OffsetHigh: (offset >> 32) as u32,
            },
        },
        ..Default::default()
    }
}

/// A view of a file or of shared memory, unmapped when dropped.
struct View {
    address: MEMORY_MAPPED_VIEW_ADDRESS,
    size: usize,
}

impl View {
    fn new(mapping: HANDLE, access: u32, size: usize) -> Option<Self> {
        // SAFETY: maps new addresses; nothing else uses them.
        let address = unsafe { MapViewOfFile(mapping, access, 0, 0, size) };
        (!address.Value.is_null()).then_some(Self { address, size })
    }
}

impl Drop for View {
    fn drop(&mut self) {
        // SAFETY: the address came from `MapViewOfFile`.
        unsafe { UnmapViewOfFile(self.address) };
    }
}

/// A whole file as memory, without reading it all: pages that are not used are never loaded, and
/// they do not count in the memory limit. If the file cannot be read halfway (a drive that was
/// removed), Windows ends this process, and the app reports the page.
pub struct MappedFile(View);

// SAFETY: the memory is only read, and valid until the value is dropped.
unsafe impl Send for MappedFile {}
unsafe impl Sync for MappedFile {}

impl MappedFile {
    pub fn new(file: &Handle) -> Result<Self, Error> {
        let size = usize::try_from(file.size()?).map_err(|_| Error::TooBig)?;
        if size == 0 {
            return Err(Error::Damaged);
        }
        // SAFETY: a mapping of its own over a valid handle, read-only.
        let mapping = unsafe { CreateFileMappingW(file.0, null(), PAGE_READONLY, 0, 0, null()) };
        if mapping.is_null() {
            return Err(Error::Damaged);
        }
        // The view keeps the mapping alive.
        let mapping = Handle(mapping);
        View::new(mapping.0, FILE_MAP_READ, size).map(Self).ok_or(Error::TooBig)
    }
}

impl AsRef<[u8]> for MappedFile {
    fn as_ref(&self) -> &[u8] {
        // SAFETY: mapped for reading, for the life of `self`.
        unsafe { std::slice::from_raw_parts(self.0.address.Value.cast::<u8>(), self.0.size) }
    }
}

/// Pixels that the app reads without a copy between the processes: BGRA, as the compositor of Windows, rows without padding.
pub struct SharedPixels {
    mapping: Handle,
    pub width: u32,
    pub height: u32,
}

impl SharedPixels {
    /// `fill` gets the memory, zeroed, to write the pixels.
    pub fn new(width: u32, height: u32, fill: impl FnOnce(&mut [u8])) -> Result<Self, Error> {
        let size = width as usize * height as usize * 4;
        // SAFETY: new memory, not connected to a file.
        let mapping = unsafe {
            CreateFileMappingW(
                INVALID_HANDLE_VALUE,
                null(),
                PAGE_READWRITE,
                (size as u64 >> 32) as u32,
                size as u32,
                null(),
            )
        };
        if mapping.is_null() {
            return Err(Error::TooLarge);
        }
        let mapping = Handle(mapping);
        let view = View::new(mapping.0, FILE_MAP_WRITE, size).ok_or(Error::TooLarge)?;
        // SAFETY: mapped for writing, and only seen here until the app gets the handle.
        fill(unsafe { std::slice::from_raw_parts_mut(view.address.Value.cast::<u8>(), size) });
        Ok(Self { mapping, width, height })
    }

    /// The value of the handle, for the app to take: it closes the one of this process.
    pub fn give(self) -> u64 {
        let value = self.mapping.0 as usize as u64;
        std::mem::forget(self.mapping);
        value
    }
}

/// Whether this process has the restrictions that the app starts it with. Without them, nothing is decoded.
pub fn is_confined() -> bool {
    is_in_container() && is_memory_limited()
}

fn is_in_container() -> bool {
    let (mut answer, mut size) = (0u32, 0);
    // SAFETY: writes the four bytes of the answer; -4 is the token of this process, and needs no closing.
    let ok = unsafe {
        GetTokenInformation(-4isize as HANDLE, TokenIsAppContainer, (&raw mut answer).cast(), 4, &mut size)
    };
    ok != 0 && answer != 0
}

fn is_memory_limited() -> bool {
    let mut limits = JOBOBJECT_EXTENDED_LIMIT_INFORMATION::default();
    // SAFETY: writes at most the size given; a null job is the one of this process.
    let ok = unsafe {
        QueryInformationJobObject(
            std::ptr::null_mut(),
            JobObjectExtendedLimitInformation,
            (&raw mut limits).cast::<c_void>(),
            size_of_val(&limits) as u32,
            std::ptr::null_mut(),
        )
    };
    ok != 0
        && limits.BasicLimitInformation.LimitFlags & JOB_OBJECT_LIMIT_PROCESS_MEMORY != 0
        && limits.ProcessMemoryLimit != 0
}

/// A broken file may end this process; that is expected, so without a window about it.
pub fn end_quietly_on_crash() {
    // SAFETY: only changes how this process reports errors.
    unsafe { SetErrorMode(SEM_FAILCRITICALERRORS | SEM_NOGPFAULTERRORBOX) };
}
