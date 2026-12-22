//! The three passes over the central directory: which bundle, whether it may be written at all, and
//! the writing. `extractAppFromIpa` of the deleted `core/src/unzip.cpp`, in its order: a refusal is found at the
//! member that one finds it at, with as much written before it.

use std::collections::{BTreeMap, BTreeSet};
use std::fs::{self, File};
use std::io::{Seek, SeekFrom};

use crate::destination::Destination;
use crate::error::{Errno, Refusal, Step};
use crate::links::PendingLink;
use crate::member::{Copied, Scratch, Sink};
use crate::names::{bundle_of, essential_by_place, path_of, safe_relative_path};
use crate::zip::{Archive, Entries, Entry, Method, find_central_directory};
use crate::{Extracted, Host, MAX_INFO_PLIST, MAX_LINK_TARGET, MAX_LINKS};

/// Writes the contents of Payload/<Name>.app of the archive at `ipa` into the directory `dest`, which
/// exists. See `ios32_unzip_extract` in `core/include/ios32/rust/unzip.h` for everything this promises.
pub fn extract(ipa: &[u8], dest: &[u8], host: &mut dyn Host) -> Result<Extracted, Refusal> {
    let (archive, central) = open(ipa)?;
    let bundle = only_bundle(&central)?;
    let prefix = [b"Payload/", bundle, b"/"].concat();
    let total = measure(&central, bundle, &prefix)?;
    Install {
        archive,
        central: &central,
        bundle,
        prefix: &prefix,
        to: Destination::new(dest),
        host,
        scratch: Scratch::new(),
        bar: Bar { total, done: 0 },
        executables: None,
        written: BTreeMap::new(),
        links: Vec::new(),
        damaged: Vec::new(),
        shadowed: Vec::new(),
    }
    .run()
}

/// The archive, its length, and its central directory read whole.
fn open(ipa: &[u8]) -> Result<(Archive, Vec<u8>), Refusal> {
    let not_a_zip = |e| Refusal::NotAZip(Some(Errno::of(&e)));
    let mut file = File::open(path_of(ipa)).map_err(not_a_zip)?;
    let size = file.seek(SeekFrom::End(0)).map_err(not_a_zip)?;
    let archive = Archive { file, size };
    let dir = find_central_directory(&archive).ok_or(Refusal::NotAZip(None))?;
    let mut central = Vec::new();
    let len = usize::try_from(dir.size).map_err(|_| Refusal::Corrupt(None))?;
    // The directory is inside the file and no larger than MAX_CENTRAL_DIRECTORY, so a buffer for it
    // that cannot be had is the system's to answer for.
    central.try_reserve_exact(len).map_err(|_| Refusal::NotAZip(Some(Errno::ENOMEM)))?;
    central.resize(len, 0);
    archive
        .read_at(dir.offset, &mut central)
        .map_err(|error| Refusal::unread(&error, || Refusal::Corrupt(None), |errno| Refusal::NotAZip(Some(errno))))?;
    Ok((archive, central))
}

/// Pass one: which bundle is in here. One, or the archive is refused.
fn only_bundle(central: &[u8]) -> Result<&[u8], Refusal> {
    let mut bundles: Vec<&[u8]> = Vec::new();
    let mut seen: BTreeSet<&[u8]> = BTreeSet::new();
    for e in Entries::new(central) {
        if let Some(bundle) = bundle_of(e?.name)
            && seen.insert(bundle)
        {
            bundles.push(bundle);
        }
    }
    match bundles.as_slice() {
        [] => Err(Refusal::NoPayload(None)),
        [bundle] => Ok(bundle),
        many => Err(Refusal::ManyApps(many.iter().map(|bundle| bundle.to_vec()).collect())),
    }
}

/// Pass two, over the same buffer: everything that can be judged from the directory alone, before a
/// single byte is written, and how many bytes the bundle's files come to.
///
/// That order is the point -- a hostile or truncated archive is refused with nothing created, so the
/// only failures that can leave a half-extracted directory behind are the ones about the disk itself.
/// It also gives the bar a denominator and lets a full disk say how much the bundle wanted.
fn measure(central: &[u8], bundle: &[u8], prefix: &[u8]) -> Result<u64, Refusal> {
    let mut total: u64 = 0;
    let mut inside = 0usize;
    for e in Entries::new(central) {
        let e = e?;
        let Some(rel) = e.inside(prefix).filter(|rel| !rel.is_empty()) else { continue };
        inside += 1;
        if !safe_relative_path(rel) {
            return Err(Refusal::Unsafe(e.name.to_vec()));
        }
        // A symlink is never a refusal and never followed while members are written: it is put aside
        // here and in the pass below, and made at the end if it stays inside the bundle -- see
        // `Destination::make_links`.
        if e.is_symlink() {
            continue;
        }
        if e.is_encrypted() {
            return Err(Refusal::Encrypted(e.name.to_vec()));
        }
        if e.is_directory() {
            continue;
        }
        if let Method::Other(number) = e.method {
            return Err(Refusal::Unsupported(number));
        }
        total = total.wrapping_add(e.size);
    }
    // Nothing in it, which is not a bundle: a plain file happening to be named Payload/Something.app
    // reaches here, and an empty directory would install as an app that lists and then cannot
    // convert.
    if inside == 0 {
        return Err(Refusal::NoPayload(Some(bundle.to_vec())));
    }
    Ok(total)
}

/// The progress bar: the bundle's size, and the bytes of the members that are finished.
struct Bar {
    total: u64,
    done: u64,
}

impl Bar {
    /// Says how far it has got, `within` bytes into the member being written. A bundle of no bytes
    /// has no bar.
    fn tell(&self, host: &mut dyn Host, within: u64) {
        if self.total != 0 {
            host.progress(self.done.wrapping_add(within) as f32 / self.total as f32);
        }
    }

    /// A member is finished. Counted by what the directory promised rather than by what was written,
    /// which is the same for every whole entry and keeps a damaged one from carrying the bar past its
    /// end or leaving it short.
    fn finish(&mut self, host: &mut dyn Host, size: u64) {
        self.done = self.done.wrapping_add(size);
        self.tell(host, 0);
    }
}

/// The names the bundle's executable may go by, composed: the bundle's own, which is the file the
/// launcher falls back to, and the one its Info.plist gives when it gives one. Both, rather than
/// whichever the launcher would pick, because a damaged file under either may be the one it runs.
struct Executables {
    bundles_own: Vec<u8>,
    named: Option<Vec<u8>>,
}

impl Executables {
    fn any_is(&self, name: &[u8]) -> bool {
        self.bundles_own == name || self.named.as_deref() == Some(name)
    }

    /// The name that keeps its file against another spelling: the Info.plist's when it gives one.
    fn chosen(&self) -> &[u8] {
        self.named.as_deref().unwrap_or(&self.bundles_own)
    }
}

/// Pass three: the writing, and what it has come to so far.
struct Install<'a> {
    archive: Archive,
    central: &'a [u8],
    bundle: &'a [u8],
    prefix: &'a [u8],
    to: Destination<'a>,
    host: &'a mut dyn Host,
    scratch: Scratch,
    bar: Bar,
    /// Learnt the first time a member turns out damaged or shadowed, and only then.
    executables: Option<Executables>,
    /// The paths written so far, folded, each with the spelling it was written under: see `shadowed`
    /// in unzip.h.
    written: BTreeMap<Vec<u8>, Vec<u8>>,
    links: Vec<PendingLink>,
    damaged: Vec<Vec<u8>>,
    shadowed: Vec<Vec<u8>>,
}

impl Install<'_> {
    fn run(mut self) -> Result<Extracted, Refusal> {
        for e in Entries::new(self.central) {
            let e = e?;
            let Some(rel) = e.inside(self.prefix).filter(|rel| !rel.is_empty()) else { continue };
            if e.is_symlink() {
                self.keep_link(&e, rel);
            } else if e.is_directory() {
                self.to.make_directory(rel).map_err(|err| Refusal::disk(Step::Make, rel, &err))?;
            } else {
                self.write_file(&e, rel)?;
            }
        }
        // Links last, and only those that stay inside the bundle.
        self.to.make_links(self.links);
        Ok(Extracted { name: self.bundle.to_vec(), damaged: self.damaged, shadowed: self.shadowed })
    }

    /// A link is kept for the end, with the path it names: see `Destination::make_links`. One whose
    /// target cannot be read, or is not a path's length, is dropped.
    fn keep_link(&mut self, e: &Entry<'_>, rel: &[u8]) {
        if self.links.len() >= MAX_LINKS
            || e.size == 0
            || e.size > MAX_LINK_TARGET
            || e.is_encrypted()
            || !e.is_supported()
        {
            return;
        }
        let Some(at) = self.archive.data_start(e) else { return };
        let mut held = Sink::held(MAX_LINK_TARGET);
        if let Ok(Copied::Whole) = self.scratch.copy(&self.archive, e, at, &mut held, |_| {}) {
            self.links.push(PendingLink { rel: rel.to_vec(), target: held.into_bytes() });
        }
    }

    fn write_file(&mut self, e: &Entry<'_>, rel: &[u8]) -> Result<(), Refusal> {
        let data_at = self.archive.data_start(e).ok_or_else(|| Refusal::corrupt(e.name))?;
        self.to.make_parents(rel).map_err(|err| Refusal::disk(Step::Make, rel, &err))?;
        let path = self.to.path(rel);
        if self.yields_to_another_spelling(rel, &path)? {
            self.bar.finish(self.host, e.size);
            return Ok(());
        }
        let file = File::create(path_of(&path)).map_err(|err| Refusal::disk(Step::Create, rel, &err))?;
        let mut sink = Sink::file(file);
        let (bar, host) = (&self.bar, &mut *self.host);
        let copied = self.scratch.copy(&self.archive, e, data_at, &mut sink, |within| bar.tell(host, within));
        // A failed close is a failed write the system had not yet owned up to, which on a full disk
        // is one way it presents.
        let copied = match (copied, sink.close()) {
            (Ok(_), Err(err)) => Err(Refusal::disk(Step::Write, rel, &err)),
            (copied, _) => copied,
        };
        let copied = copied.map_err(|refusal| refusal.or_how_much(self.bar.total))?;
        self.bar.finish(self.host, e.size);
        // Written as far as it decoded; whether the bundle can do without the rest is decided here.
        // See extractAppFromIpa in unzip.h.
        match copied {
            Copied::Whole => Ok(()),
            Copied::Damaged => self.note_damaged(e, rel),
        }
    }

    /// Whether the member at `rel` is left out for one already written.
    ///
    /// A member under another spelling of this path, already written, on a volume where the two
    /// spellings are one file: it is there to be found under this one. The first is kept, unless this
    /// is the executable under the exact name its Info.plist gives it -- then the first is the one
    /// noted as shadowed, and its file is taken away for this one to be written.
    fn yields_to_another_spelling(&mut self, rel: &[u8], path: &[u8]) -> Result<bool, Refusal> {
        let folded = self.host.normalize(rel, true);
        let earlier = self.written.get(&folded).filter(|spelling| spelling.as_slice() != rel).cloned();
        self.written.entry(folded.clone()).or_insert_with(|| rel.to_vec());
        // The volume is asked: a device's keeps both, and there nothing is in the way.
        let Some(earlier) = earlier.filter(|_| fs::symlink_metadata(path_of(path)).is_ok()) else { return Ok(false) };
        let chosen = self.executables()?.chosen().to_vec();
        if self.host.normalize(rel, false) != chosen {
            self.shadowed.push(rel.to_vec());
            return Ok(true);
        }
        self.shadowed.push(earlier);
        self.written.insert(folded, rel.to_vec());
        // Taken away first, so that the file is listed under the name it is now written by and not
        // the one it had.
        let _ = fs::remove_file(path_of(path));
        Ok(false)
    }

    /// A damaged member is noted and stays, unless the app cannot start without it.
    fn note_damaged(&mut self, e: &Entry<'_>, rel: &[u8]) -> Result<(), Refusal> {
        if essential_by_place(rel) {
            return Err(Refusal::corrupt(e.name));
        }
        self.executables()?;
        let mine = self.host.normalize(rel, false);
        if self.executables.as_ref().is_some_and(|names| names.any_is(&mine)) {
            return Err(Refusal::corrupt(e.name));
        }
        self.damaged.push(rel.to_vec());
        Ok(())
    }

    fn executables(&mut self) -> Result<&Executables, Refusal> {
        let known = match self.executables.take() {
            Some(known) => known,
            None => self.read_executables()?,
        };
        Ok(self.executables.insert(known))
    }

    /// Read out of the archive rather than out of the destination, so that it does not matter whether
    /// the Info.plist comes before the damaged member or after it. An Info.plist that is itself
    /// damaged or cannot be read refuses the bundle on its own account, which is what extracting it
    /// would do anyway.
    fn read_executables(&mut self) -> Result<Executables, Refusal> {
        let stem = self.bundle.split_last_chunk::<4>().map_or(self.bundle, |(stem, _)| stem); // less ".app"
        let bundles_own = self.host.normalize(stem, false);
        let is_the_plist = |e: &Entry<'_>| {
            e.inside(self.prefix).is_some_and(|rel| rel == b"Info.plist") && !e.is_directory() && !e.is_symlink()
        };
        let Some(e) = Entries::new(self.central).map_while(Result::ok).find(is_the_plist) else {
            return Ok(Executables { bundles_own, named: None });
        };
        let corrupt = || Refusal::corrupt(e.name);
        let at = self.archive.data_start(&e).filter(|_| e.size <= MAX_INFO_PLIST).ok_or_else(corrupt)?;
        let mut sink = Sink::held(MAX_INFO_PLIST);
        match self.scratch.copy(&self.archive, &e, at, &mut sink, |_| {}) {
            Ok(Copied::Whole) => {}
            // A read the file system refused is that, and not a damaged Info.plist.
            Err(read @ Refusal::Disk { step: Step::Read, .. }) => return Err(read),
            Ok(Copied::Damaged) | Err(_) => return Err(corrupt()),
        }
        let named = self.host.plist_executable(sink.bytes()).map(|named| self.host.normalize(&named, false));
        Ok(Executables { bundles_own, named })
    }
}
