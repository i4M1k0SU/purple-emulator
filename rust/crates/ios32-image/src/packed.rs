//! The packed form of an image, which is what a device keeps: the `.i32` in blocks, each compressed on
//! its own, behind a header with a copy of the image's. docs/image-format.md has the layout.
//!
//! An image is mapped and read in place, so a packed one is expanded into a file before it is opened;
//! the blocks are expanded on every core at once. What compresses a block is asked behind [`Codec`]:
//! the system's library in `ios32-core`, and a small one of their own in the tests.

use std::fs::File;
use std::io;
use std::num::NonZero;
use std::os::unix::fs::FileExt;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::thread;

use crate::check::{Word, check, header_word, le32};
use crate::{BIND_SIZE, HEADER_SIZE};

pub const PACKED_MAGIC: &[u8; 8] = b"IOS32PAK";
/// `kPackedVersion`: which layout a packed file has, and what compressed its blocks.
pub const PACKED_VERSION: u32 = 1;
/// `PackedImageHeader`: the magic, six words, and the image's own header.
pub const PACKED_HEADER_SIZE: usize = 32 + HEADER_SIZE;
/// How much of an image a block holds. A block four times this long is 1% smaller, and one a quarter
/// as long 3% larger.
const BLOCK: u32 = 256 << 10;
/// The longest block a file may say it has: what each thread that expands one holds twice.
const LONGEST_BLOCK: u32 = 16 << 20;

/// What makes a block smaller and whole again.
pub trait Codec: Sync {
    /// Compresses `whole` into `packed` and says how much of it that took, or None where it does not
    /// fit.
    fn pack(&self, whole: &[u8], packed: &mut [u8]) -> Option<usize>;
    /// Fills `whole` from what `pack` made of it. False where `packed` does not come to that.
    fn unpack(&self, packed: &[u8], whole: &mut [u8]) -> bool;
}

/// Why a packed image could not be read.
#[derive(Debug)]
pub enum Failure {
    /// The file is not what `pack` writes: which part of it is not.
    Damaged(&'static str),
    Read(io::Error),
    Write(io::Error),
}

/// The blocks of an image, handed out one at a time to whichever thread asks next.
struct Turns {
    next: AtomicUsize,
    count: usize,
}

impl Turns {
    fn take(&self) -> Option<usize> {
        let turn = self.next.fetch_add(1, Ordering::Relaxed);
        (turn < self.count).then_some(turn)
    }
}

/// Runs `work` on every core, this thread among them, until the turns are used up; what each answered,
/// or the first failure. A thread the system will not give is done without.
fn on_every_core<T: Send, E: Send>(count: usize, work: impl Fn(&Turns) -> Result<T, E> + Sync) -> Result<Vec<T>, E> {
    let turns = Turns { next: AtomicUsize::new(0), count };
    let cores = thread::available_parallelism().map_or(1, NonZero::get).min(count.max(1));
    thread::scope(|scope| {
        let others: Vec<_> =
            (1..cores).map_while(|_| thread::Builder::new().spawn_scoped(scope, || work(&turns)).ok()).collect();
        let mut done = vec![work(&turns)?];
        for other in others {
            done.push(other.join().unwrap_or_else(|panic| std::panic::resume_unwind(panic))?);
        }
        Ok(done)
    })
}

/// The packed form of `image`, which is one this host can read.
pub fn pack(image: &[u8], codec: &impl Codec) -> Result<Vec<u8>, String> {
    check(image)?;
    let len = u32::try_from(image.len()).map_err(|_| "image too large")?;
    let blocks: Vec<&[u8]> = image.chunks(BLOCK as usize).collect();
    let mut packed: Vec<(usize, Vec<u8>)> = on_every_core(blocks.len(), |turns| {
        let mut done = Vec::new();
        let mut room = vec![0; BLOCK as usize];
        while let Some(turn) = turns.take() {
            let whole = blocks.get(turn).copied().unwrap_or_default();
            // Room for a byte less than the block has: one that does not get smaller is kept as it is,
            // and is known by its length.
            let room = room.get_mut(..whole.len().saturating_sub(1)).unwrap_or_default();
            let smaller = codec.pack(whole, room).and_then(|n| room.get(..n)).unwrap_or(whole);
            done.push((turn, smaller.to_vec()));
        }
        Ok::<_, String>(done)
    })?
    .into_iter()
    .flatten()
    .collect();
    packed.sort_unstable_by_key(|&(turn, _)| turn);

    // The count of the substitution table, which the launcher asks each time it reads the catalog.
    let standins = match header_word(image, Word::OffStandin) as usize {
        0 => 0,
        at => le32(image, at),
    };
    let mut out = PACKED_MAGIC.to_vec();
    for word in [PACKED_VERSION, BLOCK, len, packed.len() as u32, standins, 0] {
        out.extend(word.to_le_bytes());
    }
    out.extend(image.iter().take(HEADER_SIZE));
    out.extend(packed.iter().flat_map(|(_, block)| (block.len() as u32).to_le_bytes()));
    out.extend(packed.iter().flat_map(|(_, block)| block));
    Ok(out)
}

/// A packed file, its header read and every block known to be inside it.
#[derive(Debug)]
pub struct Packed {
    len: u32,
    block: u32,
    /// Where each block starts in the file, and where the last one ends.
    starts: Vec<u64>,
    /// The image's own header.
    header: Vec<u8>,
}

impl Packed {
    pub fn read(file: &File) -> Result<Self, Failure> {
        let size = file.metadata().map_err(Failure::Read)?.len();
        if size < PACKED_HEADER_SIZE as u64 {
            return Err(Failure::Damaged("packed image truncated"));
        }
        let mut head = vec![0; PACKED_HEADER_SIZE];
        file.read_exact_at(&mut head, 0).map_err(Failure::Read)?;
        if !head.starts_with(PACKED_MAGIC) {
            return Err(Failure::Damaged("bad magic (not a packed .i32 image)"));
        }
        let (version, block, len, count) = (le32(&head, 8), le32(&head, 12), le32(&head, 16), le32(&head, 20));
        if version != PACKED_VERSION {
            return Err(Failure::Damaged("packed by another version"));
        }
        let table = u64::from(count) * 4;
        if (len as usize) < HEADER_SIZE
            || !(1..=LONGEST_BLOCK).contains(&block)
            || count != len.div_ceil(block)
            || size - (PACKED_HEADER_SIZE as u64) < table
        {
            return Err(Failure::Damaged("packed image's blocks out of bounds"));
        }
        let mut lengths = vec![0; table as usize];
        file.read_exact_at(&mut lengths, PACKED_HEADER_SIZE as u64).map_err(Failure::Read)?;
        let mut at = PACKED_HEADER_SIZE as u64 + table;
        let mut starts = vec![at];
        for (turn, length) in lengths.as_chunks::<4>().0.iter().enumerate() {
            let length = u32::from_le_bytes(*length);
            if length == 0 || u64::from(length) > block_at(len, block, turn).1 {
                return Err(Failure::Damaged("packed image's blocks out of bounds"));
            }
            at += u64::from(length);
            starts.push(at);
        }
        if at != size {
            return Err(Failure::Damaged("packed image's blocks out of bounds"));
        }
        Ok(Self { len, block, starts, header: head.split_off(PACKED_HEADER_SIZE - HEADER_SIZE) })
    }

    /// How long the image is.
    pub fn image_len(&self) -> u64 {
        u64::from(self.len)
    }

    /// Block `turn`, whole, and where in the image it starts. `packed` and `whole` are the caller's to
    /// use again for the next one.
    fn block<'a>(
        &self,
        file: &File,
        codec: &impl Codec,
        turn: usize,
        packed: &mut Vec<u8>,
        whole: &'a mut Vec<u8>,
    ) -> Result<(u64, &'a [u8]), Failure> {
        let (at, len) = block_at(self.len, self.block, turn);
        let (Some(&from), Some(&to)) = (self.starts.get(turn), self.starts.get(turn + 1)) else {
            return Ok((at, &[]));
        };
        packed.resize((to - from) as usize, 0);
        whole.resize(len as usize, 0);
        file.read_exact_at(packed, from).map_err(Failure::Read)?;
        if packed.len() == whole.len() {
            whole.copy_from_slice(packed);
        } else if !codec.unpack(packed, whole) {
            return Err(Failure::Damaged("a block of the packed image is damaged"));
        }
        if at == 0 && !whole.starts_with(&self.header) {
            return Err(Failure::Damaged("the packed image's header is not its image's"));
        }
        Ok((at, whole))
    }

    /// Writes the image to `into`.
    pub fn expand(&self, file: &File, into: &File, codec: &impl Codec) -> Result<(), Failure> {
        on_every_core(self.starts.len().saturating_sub(1), |turns| {
            let (mut packed, mut whole) = (Vec::new(), Vec::new());
            while let Some(turn) = turns.take() {
                let (at, whole) = self.block(file, codec, turn, &mut packed, &mut whole)?;
                into.write_all_at(whole, at).map_err(Failure::Write)?;
            }
            Ok(())
        })?;
        Ok(())
    }

    /// What the image begins with, up to its code.
    fn tables(&self, file: &File, codec: &impl Codec) -> Result<Vec<u8>, Failure> {
        let until = header_word(&self.header, Word::OffCode).min(self.len);
        let (mut packed, mut whole, mut tables) = (Vec::new(), Vec::new(), Vec::new());
        for turn in 0..until.div_ceil(self.block) as usize {
            tables.extend_from_slice(self.block(file, codec, turn, &mut packed, &mut whole)?.1);
        }
        Ok(tables)
    }
}

/// Where block `turn` of an image `len` long starts, and how long it is.
fn block_at(len: u32, block: u32, turn: usize) -> (u64, u64) {
    let at = turn as u64 * u64::from(block);
    (at, u64::from(len).saturating_sub(at).min(u64::from(block)))
}

/// Whether an image, packed or not, has an import whose name starts with `prefix`. Of a packed one only
/// the blocks before its code are expanded, which the names are in.
pub fn imports(file: &File, prefix: &[u8], codec: &impl Codec) -> Result<bool, Failure> {
    let mut head = [0; HEADER_SIZE];
    file.read_exact_at(&mut head, 0).map_err(Failure::Read)?;
    let tables = if head.starts_with(PACKED_MAGIC) {
        Packed::read(file)?.tables(file, codec)?
    } else {
        let size = file.metadata().map_err(Failure::Read)?.len();
        let mut tables = vec![0; u64::from(header_word(&head, Word::OffCode)).min(size) as usize];
        file.read_exact_at(&mut tables, 0).map_err(Failure::Read)?;
        tables
    };
    let (first, count) = (header_word(&tables, Word::OffBind) as usize, header_word(&tables, Word::NBind) as usize);
    let names = tables.get(header_word(&tables, Word::OffStr) as usize..).unwrap_or_default();
    let binds = tables.get(first..).unwrap_or_default().as_chunks::<BIND_SIZE>().0;
    // The second word of an ImageBind is its symbol.
    Ok(binds
        .iter()
        .take(count)
        .any(|bind| names.get(le32(bind, 4) as usize..).is_some_and(|name| name.starts_with(prefix))))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::path::PathBuf;

    /// Runs of one byte: a block is pairs of a count and a byte.
    struct Runs;

    impl Codec for Runs {
        fn pack(&self, whole: &[u8], packed: &mut [u8]) -> Option<usize> {
            let mut at = 0;
            for run in whole.chunk_by(|a, b| a == b).flat_map(|run| run.chunks(255)) {
                packed.get_mut(at..at + 2)?.copy_from_slice(&[run.len() as u8, run[0]]);
                at += 2;
            }
            Some(at)
        }

        fn unpack(&self, packed: &[u8], whole: &mut [u8]) -> bool {
            let bytes: Vec<u8> = packed.chunks(2).flat_map(|p| vec![p[1]; p[0] as usize]).collect();
            let fits = bytes.len() == whole.len();
            if fits {
                whole.copy_from_slice(&bytes);
            }
            fits
        }
    }

    /// Files of one test's own, gone with it.
    struct Files(PathBuf);

    impl Files {
        fn new(test: &str) -> Self {
            let dir = std::env::temp_dir().join(format!("ios32-packed-{}-{test}", std::process::id()));
            std::fs::create_dir_all(&dir).unwrap();
            Self(dir)
        }

        fn holding(&self, bytes: &[u8]) -> File {
            let at = self.0.join("file");
            std::fs::write(&at, bytes).unwrap();
            File::open(at).unwrap()
        }

        fn expanded(&self, packed: &[u8]) -> Result<Vec<u8>, String> {
            let at = self.0.join("expanded");
            let into = File::create(&at).unwrap();
            let from = self.holding(packed);
            Packed::read(&from)
                .and_then(|p| p.expand(&from, &into, &Runs))
                .map(|()| std::fs::read(&at).unwrap())
                .map_err(|why| match why {
                    Failure::Damaged(what) => what.to_string(),
                    Failure::Read(e) | Failure::Write(e) => e.to_string(),
                })
        }
    }

    impl Drop for Files {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }

    /// An image of three blocks and some: the header, two binds, their names and a substitution table of
    /// three, then code from `code` on, of which the second block does not get smaller.
    fn image(code: u32) -> Vec<u8> {
        let names = b"\0_OBJC_CLASS_$_One\0_two\0";
        let mut words = [0u32; 30];
        for (word, value) in [
            (Word::Version, crate::IMAGE_VERSION),
            (Word::NBind, 2),
            (Word::OffBind, 128),
            (Word::OffStr, 160),
            (Word::SzStr, names.len() as u32),
            (Word::OffCode, code),
            (Word::OffStandin, code + 16),
        ] {
            words[word as usize] = value;
        }
        let mut out = crate::MAGIC.to_vec();
        out.extend(words.iter().flat_map(|w| w.to_le_bytes()));
        for symbol in [1u32, 19] {
            out.extend([0, symbol, 0, 0].iter().flat_map(|w| w.to_le_bytes()));
        }
        out.extend(names);
        out.resize(code as usize + 16, 0);
        out.extend(3u32.to_le_bytes());
        out.resize(3 * BLOCK as usize + 1000, 7);
        let noise = out[BLOCK as usize..].iter_mut().take(BLOCK as usize);
        noise.enumerate().skip(1000).for_each(|(i, b)| *b = (i % 251) as u8);
        out
    }

    #[test]
    fn an_image_comes_back_as_it_was() {
        let files = Files::new("back");
        for code in [512, BLOCK + 512] {
            let image = image(code);
            let packed = pack(&image, &Runs).unwrap();
            assert_eq!(files.expanded(&packed).as_ref(), Ok(&image));
            // The second block is as long as it was, and the others are not.
            let lengths: Vec<u32> = (0..4).map(|i| le32(&packed, PACKED_HEADER_SIZE + i * 4)).collect();
            assert_eq!((lengths[1], lengths.iter().filter(|&&n| n < BLOCK / 10).count()), (BLOCK, 3));
        }
    }

    #[test]
    fn the_header_says_what_the_launcher_asks() {
        let image = image(512);
        let packed = pack(&image, &Runs).unwrap();
        let words: Vec<u32> = (0..6).map(|i| le32(&packed, 8 + i * 4)).collect();
        assert_eq!(words, [PACKED_VERSION, BLOCK, image.len() as u32, 4, 3, 0]);
        assert_eq!(packed[32..PACKED_HEADER_SIZE], image[..HEADER_SIZE]);
    }

    #[test]
    fn only_an_image_is_packed() {
        assert_eq!(pack(&[0; 200], &Runs).unwrap_err(), "bad magic (not an .i32 image)");
    }

    #[test]
    fn a_file_that_was_cut_or_damaged_is_refused() {
        let files = Files::new("damaged");
        let packed = pack(&image(512), &Runs).unwrap();
        let changed = |at: usize, to: u32| {
            let mut bytes = packed.clone();
            bytes[at..at + 4].copy_from_slice(&to.to_le_bytes());
            bytes
        };
        let bounds = "packed image's blocks out of bounds";
        for (bytes, why) in [
            (packed[..PACKED_HEADER_SIZE - 1].to_vec(), "packed image truncated"),
            (packed[..packed.len() - 1].to_vec(), bounds),
            (packed[..PACKED_HEADER_SIZE + 8].to_vec(), bounds),
            (image(512), "bad magic (not a packed .i32 image)"),
            (changed(8, 2), "packed by another version"),
            (changed(12, 0), bounds),
            (changed(12, u32::MAX), bounds),
            (changed(16, u32::MAX), bounds),
            (changed(16, 5), bounds),
            (changed(20, 3), bounds),
            (changed(PACKED_HEADER_SIZE, 0), bounds),
            (changed(PACKED_HEADER_SIZE, BLOCK + 1), bounds),
            (changed(40, 9), "the packed image's header is not its image's"),
            // A count of one of the first block's runs.
            (changed(PACKED_HEADER_SIZE + 16, 0), "a block of the packed image is damaged"),
        ] {
            assert_eq!(files.expanded(&bytes).unwrap_err(), why);
        }
    }

    #[test]
    fn an_import_is_found_by_how_its_name_starts() {
        let files = Files::new("imports");
        for code in [512, BLOCK + 512] {
            let image = image(code);
            for file in [image.clone(), pack(&image, &Runs).unwrap()] {
                let asked = |prefix: &[u8]| imports(&files.holding(&file), prefix, &Runs).unwrap();
                assert_eq!(
                    (asked(b"_OBJC_CLASS_$_O"), asked(b"_two"), asked(b"_wo"), asked(b"O")),
                    (true, true, false, false)
                );
            }
        }
    }

    #[test]
    fn the_first_failure_is_what_is_answered() {
        let turns = |bad: usize| {
            on_every_core(100, |turns| {
                let mut taken = 0;
                while let Some(turn) = turns.take() {
                    if turn == bad {
                        return Err(turn);
                    }
                    taken += 1;
                }
                Ok(taken)
            })
        };
        assert_eq!(turns(100).map(|taken| taken.iter().sum::<usize>()), Ok(100));
        assert_eq!(turns(57), Err(57));
    }
}
