//! One member's bytes, from the archive to where they go: stored as they are, or inflated.

use std::fs::File;
use std::io::{self, Write};
use std::os::fd::IntoRawFd;

use miniz_oxide::inflate::TINFLStatus;
use miniz_oxide::inflate::core::inflate_flags::{TINFL_FLAG_HAS_MORE_INPUT, TINFL_FLAG_USING_NON_WRAPPING_OUTPUT_BUF};
use miniz_oxide::inflate::core::{DecompressorOxide, decompress};

use crate::error::{Errno, Refusal, Step};
use crate::zip::{Archive, Entry, Method};

/// What comes off the disk per turn of the loop.
const CHUNK: usize = 64 * 1024;

/// How far back a deflate stream may reach.
const WINDOW: usize = 32 * 1024;

/// The room inflate writes into: the window, and what is decoded before it has to be moved down.
const ROOM: usize = WINDOW + 4 * CHUNK;

/// Where a member's bytes are put.
pub(crate) trait Target {
    fn put(&mut self, p: &[u8]) -> Result<(), Errno>;
}

/// A file of the bundle.
pub(crate) struct Written(File);

impl Target for Written {
    fn put(&mut self, p: &[u8]) -> Result<(), Errno> {
        self.0.write_all(p).map_err(|e| Errno::of(&e))
    }
}

/// Memory instead of a file, up to a limit: the Info.plist, read for the executable's name, and a
/// link's target.
pub(crate) struct Held {
    bytes: Vec<u8>,
    limit: u64,
}

impl Target for Held {
    fn put(&mut self, p: &[u8]) -> Result<(), Errno> {
        if self.bytes.len() as u64 + p.len() as u64 > self.limit {
            return Err(Errno::EFBIG);
        }
        // A length the archive gives is never allocated on its word.
        self.bytes.try_reserve(p.len()).map_err(|_| Errno::ENOMEM)?;
        self.bytes.extend_from_slice(p);
        Ok(())
    }
}

/// Where one member's bytes go, with the count and the checksum of what went.
pub(crate) struct Sink<T> {
    target: T,
    crc: crc32fast::Hasher,
    written: u64,
}

impl<T: Target> Sink<T> {
    fn to(target: T) -> Self {
        Sink { target, crc: crc32fast::Hasher::new(), written: 0 }
    }

    /// Counts and sums `p` and puts it; what the target said is the caller's from the moment it said
    /// it.
    fn write(&mut self, p: &[u8]) -> Result<(), Errno> {
        if p.is_empty() {
            return Ok(());
        }
        self.crc.update(p);
        self.written = self.written.wrapping_add(p.len() as u64);
        self.target.put(p)
    }

    fn checksum(&self) -> u32 {
        self.crc.clone().finalize()
    }
}

impl Sink<Written> {
    pub fn file(file: File) -> Self {
        Sink::to(Written(file))
    }

    /// Closes the file and says what close said, which dropping a `File` does not.
    pub fn close(self) -> io::Result<()> {
        let fd = self.target.0.into_raw_fd();
        // SAFETY: `fd` is an open descriptor that nothing else holds: `into_raw_fd` has just given up
        // the only owner of it, and it is closed here exactly once whatever close answers.
        if unsafe { close(fd) } == 0 { Ok(()) } else { Err(io::Error::last_os_error()) }
    }
}

impl Sink<Held> {
    pub fn held(limit: u64) -> Self {
        Sink::to(Held { bytes: Vec::new(), limit })
    }

    pub fn bytes(&self) -> &[u8] {
        &self.target.bytes
    }

    pub fn into_bytes(self) -> Vec<u8> {
        self.target.bytes
    }
}

unsafe extern "C" {
    /// close(2). std closes a `File` when it is dropped and throws away what close answered.
    fn close(fd: i32) -> i32;
}

/// Whether a member decoded to what the directory promised.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Copied {
    Whole,
    /// Read in full from where the directory puts it, and not what the directory promised: a CRC or a
    /// length that disagrees, or a deflate stream that fails part way.
    Damaged,
}

/// How far a member's stream has got.
#[derive(Clone, Copy, PartialEq, Eq)]
enum Stream {
    /// More may follow.
    Open,
    Ended,
    /// Bad from here on.
    Broken,
}

/// Why a turn of inflate went no further.
enum Fault {
    /// Inflate answered what nothing it is asked for here can answer.
    Inflate,
    Write(Errno),
}

/// A deflate stream being decoded into the room: what has been decoded up to, and what has been
/// written out up to.
struct Inflater<'a> {
    state: &'a mut DecompressorOxide,
    room: &'a mut [u8],
    pos: usize,
    flushed: usize,
}

impl<'a> Inflater<'a> {
    // Raw deflate: a zip entry carries no zlib header or trailer. More input may always follow, as far
    // as inflate knows: running out of it is the caller's to notice. And the room is no ring, so a
    // distance further back than the stream has written is refused as zlib refuses it.
    const FLAGS: u32 = TINFL_FLAG_HAS_MORE_INPUT | TINFL_FLAG_USING_NON_WRAPPING_OUTPUT_BUF;

    fn new(state: &'a mut DecompressorOxide, room: &'a mut [u8]) -> Self {
        state.init();
        Inflater { state, room, pos: 0, flushed: 0 }
    }

    /// Decodes one chunk of the stream into the sink.
    fn feed<T: Target>(&mut self, mut next: &[u8], sink: &mut Sink<T>) -> Result<Stream, Fault> {
        loop {
            let (status, used, made) = decompress(self.state, next, self.room, self.pos, Self::FLAGS);
            next = next.get(used..).unwrap_or(&[]);
            self.pos += made;
            // Everything decoded so far is written before anything else is decided: on a fault that
            // is every byte before it.
            let wrote = sink.write(self.room.get(self.flushed..self.pos).unwrap_or(&[]));
            self.flushed = self.pos;
            let stream = match status {
                TINFLStatus::Done => Stream::Ended,
                TINFLStatus::Failed => Stream::Broken,
                // The chunk is used up. Nothing more comes out until more goes in, and if there is no
                // more the stream is truncated.
                TINFLStatus::NeedsMoreInput if next.is_empty() => Stream::Open,
                // Nowhere to put what is pending: the write's failure is what this turn says.
                TINFLStatus::HasMoreOutput if wrote.is_err() => Stream::Open,
                // The room is full: the window moves down to its start and decoding goes on above it.
                TINFLStatus::HasMoreOutput if self.pos == self.room.len() => {
                    self.room.copy_within(self.pos - WINDOW.., 0);
                    self.pos = WINDOW;
                    self.flushed = WINDOW;
                    continue;
                }
                // None is a state this loop can go on from, and nor is a status a later miniz_oxide
                // adds: the enum is non_exhaustive, so `_` stands for those alone.
                TINFLStatus::NeedsMoreInput
                | TINFLStatus::HasMoreOutput
                | TINFLStatus::BadParam
                | TINFLStatus::Adler32Mismatch
                | TINFLStatus::FailedCannotMakeProgress
                | _ => return Err(Fault::Inflate),
            };
            wrote.map_err(Fault::Write)?;
            return Ok(stream);
        }
    }
}

/// The buffers one extraction uses for every member, so that a bundle of thousands of small files
/// does not allocate them thousands of times. A few hundred kilobytes however large the member: a
/// 2 GB one is read and written a chunk at a time.
pub(crate) struct Scratch {
    input: Vec<u8>,
    room: Vec<u8>,
    inflate: Box<DecompressorOxide>,
}

impl Scratch {
    pub fn new() -> Self {
        Scratch { input: vec![0; CHUNK], room: vec![0; ROOM], inflate: Box::default() }
    }

    /// One entry's bytes, from `data_at` in the archive into the sink. `told` hears how many have
    /// gone into the sink after each chunk read.
    ///
    /// [`Copied::Damaged`] is a fact about this one entry, so it is not a refusal here -- what decoded
    /// is in the sink by then, up to the fault, and the caller decides whether the bundle can do
    /// without the rest. What still refuses is the archive itself failing to be read: data that is
    /// not where the directory says.
    ///
    /// # Where this and zlib part
    ///
    /// The C++ inflates with zlib and this with miniz_oxide. A stream that is whole decodes to the
    /// same bytes in both, and one that is cut short yields in both every byte its input decides. For
    /// a stream that is wrong, both stop at the same byte for a reserved block type, a stored block
    /// whose length and its complement disagree, more than 286 literal/length or 30 distance codes, a
    /// code-length code that is over-subscribed or incomplete, a repeat with nothing before it or past
    /// the end, a literal/length or distance code that is over-subscribed or incomplete with more than
    /// one code, a length symbol above 285 or a distance symbol above 29, and a code no symbol has. A
    /// distance further back than the stream has written is refused here as zlib refuses it because
    /// the room is not a ring: `TINFL_FLAG_USING_NON_WRAPPING_OUTPUT_BUF` makes miniz_oxide check it
    /// against the position, which is the whole of the output until the room first fills and at least
    /// a window after.
    ///
    /// They part in one place: a dynamic block's header that zlib refuses and miniz_oxide takes. That
    /// is a literal/length code with no end-of-block symbol in it, one that has a single code which is
    /// not the end-of-block symbol at one bit, and a distance code that has a single code longer than
    /// one bit. zlib stops before the block and this goes on into it, so the file here begins with
    /// every byte the C++ wrote and may hold more after them. The member is damaged either way unless
    /// what the block decodes to has the length and the CRC-32 the directory promised, which no
    /// accident arranges.
    ///
    /// And where a stream is both wrong and cut short inside the few bits that say so, one of the two
    /// may have seen enough to call it wrong while the other still waits for input: zlib reads the two
    /// bits after a repeat code before it minds that nothing came before, and a bit for each length
    /// where the code-length code is empty, and miniz_oxide does not; miniz_oxide refuses an unused
    /// code of a one-code table on its first bit, and zlib on its last. A stream that is cut short is
    /// damaged by its length or its checksum and not by being cut, so the answer differs only for a
    /// member whose bytes were all there and right before those bits, and the bytes written are the
    /// same.
    pub fn copy<T: Target>(
        &mut self,
        archive: &Archive,
        e: &Entry<'_>,
        data_at: u64,
        sink: &mut Sink<T>,
        mut told: impl FnMut(u64),
    ) -> Result<Copied, Refusal> {
        let corrupt = || Refusal::corrupt(e.name);
        let unwritten = |errno| Refusal::Disk { step: Step::Write, path: e.name.to_vec(), errno };
        // An offset a seek would refuse.
        if i64::try_from(data_at).is_err() {
            return Err(corrupt());
        }
        let mut inflater = match e.method {
            Method::Stored => None,
            Method::Deflated => Some(Inflater::new(&mut self.inflate, &mut self.room)),
            // Every caller has refused or passed over the entry before it comes here.
            Method::Other(_) => return Err(corrupt()),
        };
        let mut at = data_at;
        let mut left = e.compressed;
        let mut stream = Stream::Open;
        while stream == Stream::Open {
            let want = usize::try_from(left).map_or(CHUNK, |n| n.min(CHUNK));
            let chunk = self.input.get_mut(..want).ok_or_else(corrupt)?;
            archive.read_at(at, chunk).map_err(|error| {
                Refusal::unread(&error, corrupt, |errno| Refusal::Disk {
                    step: Step::Read,
                    path: e.name.to_vec(),
                    errno,
                })
            })?;
            at = at.wrapping_add(want as u64);
            left -= want as u64;
            stream = match &mut inflater {
                Some(inflater) => inflater.feed(chunk, sink).map_err(|fault| match fault {
                    Fault::Inflate => corrupt(),
                    Fault::Write(errno) => unwritten(errno),
                })?,
                None => {
                    sink.write(chunk).map_err(unwritten)?;
                    if left == 0 { Stream::Ended } else { Stream::Open }
                }
            };
            // Reported from inside the entry rather than after it: one file is routinely half the
            // bundle, and a bar that does not move for the length of it looks stopped.
            told(sink.written);
            if want == 0 && left == 0 {
                break;
            }
        }
        let whole = stream != Stream::Broken && sink.written == e.size && sink.checksum() == e.crc;
        Ok(if whole { Copied::Whole } else { Copied::Damaged })
    }
}
