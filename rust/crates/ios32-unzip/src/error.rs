//! Why an .ipa yielded no bundle: the refusals, and what the file system said where it was the one
//! that refused.

use std::fmt;
use std::io;
use std::num::NonZeroI32;

use crate::zip::Malformed;

/// The kind of a refusal. The values are `ios32::UnzipStatus`'s, in its order; its `Ok`, nought, is
/// not a refusal and is the C ABI's to write.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(i32)]
pub enum Status {
    NotAZip = 1,
    Corrupt = 2,
    Encrypted = 3,
    Unsupported = 4,
    Unsafe = 5,
    NoPayload = 6,
    ManyApps = 7,
    OutOfSpace = 8,
    WriteFailed = 9,
}

/// What a failed call of the system said: an errno, which is never nought.
///
/// The numbers are Darwin's; the crate is built for Apple targets only. They cross the C ABI as they
/// are, for strerror to put into words.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Errno(NonZeroI32);

impl Errno {
    pub(crate) const EIO: Errno = Errno(NonZeroI32::new(5).unwrap());
    pub(crate) const ENOMEM: Errno = Errno(NonZeroI32::new(12).unwrap());
    pub(crate) const EFBIG: Errno = Errno(NonZeroI32::new(27).unwrap());
    const ENOSPC: Errno = Errno(NonZeroI32::new(28).unwrap());
    const EDQUOT: Errno = Errno(NonZeroI32::new(69).unwrap());

    pub const fn get(self) -> i32 {
        self.0.get()
    }

    /// The errno of a failed call. One that std made up itself has none, and reads as a failed write.
    pub(crate) fn of(e: &io::Error) -> Errno {
        e.raw_os_error().and_then(NonZeroI32::new).map_or(Errno::EIO, Errno)
    }

    /// Whether this is the file system saying there is no room, which is the only thing that tells a
    /// full disk apart from a path that cannot be made.
    fn is_no_room(self) -> bool {
        self == Errno::ENOSPC || self == Errno::EDQUOT
    }
}

/// What the extractor was doing to a path when the file system refused.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Step {
    Make,
    Create,
    Write,
    /// Reading a member's bytes out of the archive.
    Read,
}

/// Why an .ipa yielded no bundle.
///
/// [`Refusal::status`], [`Refusal::detail`] and [`Refusal::os_error`] are `ios32::UnzipResult`'s
/// status and detail, with the errno apart from the detail: the C++ side writes the text of that
/// error after the detail and ": ", or alone where there is no detail.
#[derive(Debug, PartialEq, Eq)]
pub enum Refusal {
    /// The file could not be opened, measured or its central directory read, which is the errno; or
    /// holds no central directory that can be found and believed.
    NotAZip(Option<Errno>),
    /// The central directory is not one, or the member named is not where or what it says.
    Corrupt(Option<Vec<u8>>),
    /// The member named is encrypted.
    Encrypted(Vec<u8>),
    /// A member is compressed by this method, which is neither stored nor deflated.
    Unsupported(u16),
    /// The member named would be written outside the destination.
    Unsafe(Vec<u8>),
    /// No bundle under Payload/, or the one named has nothing in it.
    NoPayload(Option<Vec<u8>>),
    /// More bundles than one, in the order the archive first names them.
    ManyApps(Vec<Vec<u8>>),
    /// The file system refused a step. A full disk if that is what it said, and a failed write
    /// otherwise -- which is everything else the file system refused, a read of the archive
    /// included.
    Disk { step: Step, path: Vec<u8>, errno: Errno },
    /// The disk filled while a member was written: how much the whole bundle wanted, in megabytes
    /// rounded up.
    Full { megabytes: u64 },
}

impl Refusal {
    pub(crate) fn corrupt(member: &[u8]) -> Refusal {
        Refusal::Corrupt(Some(member.to_vec()))
    }

    pub(crate) fn disk(step: Step, path: &[u8], e: &io::Error) -> Refusal {
        Refusal::Disk { step, path: path.to_vec(), errno: Errno::of(e) }
    }

    /// A read of the archive that failed. One that ran past the end found the archive shorter than
    /// its directory says, which is `short`: the archive's fault. Any other is the file system's,
    /// which `refused` makes a refusal of with its errno, where it was `short` too and the errno was
    /// dropped -- an input/output error on a failing disk read as a damaged download.
    pub(crate) fn unread(
        e: &io::Error,
        short: impl FnOnce() -> Refusal,
        refused: impl FnOnce(Errno) -> Refusal,
    ) -> Refusal {
        if e.kind() == io::ErrorKind::UnexpectedEof { short() } else { refused(Errno::of(e)) }
    }

    pub fn status(&self) -> Status {
        match self {
            Refusal::NotAZip(_) => Status::NotAZip,
            Refusal::Corrupt(_) => Status::Corrupt,
            Refusal::Encrypted(_) => Status::Encrypted,
            Refusal::Unsupported(_) => Status::Unsupported,
            Refusal::Unsafe(_) => Status::Unsafe,
            Refusal::NoPayload(_) => Status::NoPayload,
            Refusal::ManyApps(_) => Status::ManyApps,
            Refusal::Disk { errno, .. } if errno.is_no_room() => Status::OutOfSpace,
            Refusal::Disk { .. } => Status::WriteFailed,
            Refusal::Full { .. } => Status::OutOfSpace,
        }
    }

    /// The part of the sentence only this side knows; empty where the status says it all.
    pub fn detail(&self) -> Vec<u8> {
        match self {
            Refusal::NotAZip(_) | Refusal::Corrupt(None) | Refusal::NoPayload(None) => Vec::new(),
            Refusal::Corrupt(Some(name))
            | Refusal::Encrypted(name)
            | Refusal::Unsafe(name)
            | Refusal::NoPayload(Some(name)) => name.clone(),
            Refusal::Unsupported(method) => method.to_string().into_bytes(),
            // Named rather than chosen between: picking one would be a guess at which app the person
            // meant, and the cost of a wrong guess is a conversion that takes minutes before it can
            // look wrong.
            Refusal::ManyApps(bundles) => bundles.join(&b", "[..]),
            Refusal::Disk { step, path, .. } => {
                let did: &[u8] = match step {
                    Step::Make => b"could not make ",
                    Step::Create => b"could not create ",
                    Step::Write => b"could not write ",
                    Step::Read => b"could not read ",
                };
                [did, path].concat()
            }
            Refusal::Full { megabytes } => format!("{megabytes} MB").into_bytes(),
        }
    }

    /// The errno whose text belongs after the detail.
    pub fn os_error(&self) -> Option<Errno> {
        match self {
            Refusal::NotAZip(errno) => *errno,
            Refusal::Disk { errno, .. } => Some(*errno),
            Refusal::Corrupt(_)
            | Refusal::Encrypted(_)
            | Refusal::Unsupported(_)
            | Refusal::Unsafe(_)
            | Refusal::NoPayload(_)
            | Refusal::ManyApps(_)
            | Refusal::Full { .. } => None,
        }
    }

    /// A disk that filled under a member says how much the bundle wanted instead of which member it
    /// filled under, and leaves the errno's words out: the status says them.
    pub(crate) fn or_how_much(self, total: u64) -> Refusal {
        if self.status() == Status::OutOfSpace {
            Refusal::Full { megabytes: total.wrapping_add((1 << 20) - 1) >> 20 }
        } else {
            self
        }
    }
}

/// A line for a log of the Rust side's: the kind of refusal, the detail and the errno's words, each
/// after ": " where there is one. The C ABI makes its own of the status, the detail and strerror's
/// words, in `ios32-core`.
impl fmt::Display for Refusal {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(match self.status() {
            Status::NotAZip => "not a zip",
            Status::Corrupt => "corrupt",
            Status::Encrypted => "encrypted",
            Status::Unsupported => "unsupported compression method",
            Status::Unsafe => "a path outside the bundle",
            Status::NoPayload => "no app under Payload",
            Status::ManyApps => "more than one app under Payload",
            Status::OutOfSpace => "out of space",
            Status::WriteFailed => "the file system refused",
        })?;
        let detail = self.detail();
        if !detail.is_empty() {
            write!(f, ": {}", String::from_utf8_lossy(&detail))?;
        }
        if let Some(errno) = self.os_error() {
            write!(f, ": {}", io::Error::from_raw_os_error(errno.get()))?;
        }
        Ok(())
    }
}

impl std::error::Error for Refusal {}

/// A central directory that stops being one is a corrupt archive, with no member to name.
impl From<Malformed> for Refusal {
    fn from(_: Malformed) -> Refusal {
        Refusal::Corrupt(None)
    }
}
