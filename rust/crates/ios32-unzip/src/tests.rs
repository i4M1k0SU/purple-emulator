//! The extractor against archives built here, a record at a time, with a host that knows no Unicode.
//!
//! What the reader makes of an archive against what the C++ reader made of it is `m32run
//! --unzip-frozen`'s to say, and the suite's checks of `m32run --unzip` hold it to their own
//! expectations. These hold the crate to itself where no C++ is linked.

use std::fs;
use std::path::PathBuf;
use std::sync::atomic::{AtomicU32, Ordering};

use super::destination::Destination;
use super::error::{Errno, Refusal, Status, Step};
use super::names::{bundle_of, essential_by_place, safe_relative_path, starts_with_ignoring_case};
use super::zip::{Entries, Method};
use super::{Extracted, Host, extract};
use std::os::unix::ffi::OsStrExt;

/// A host for names that are ASCII: composed is the name, folded is its lower case, and the plist is
/// the executable's name and nothing else.
#[derive(Default)]
struct Plain {
    bar: Vec<f32>,
}

impl Host for Plain {
    fn progress(&mut self, fraction: f32) {
        self.bar.push(fraction);
    }
    fn normalize(&mut self, name: &[u8], fold: bool) -> Vec<u8> {
        if fold { name.to_ascii_lowercase() } else { name.to_vec() }
    }
    fn plist_executable(&mut self, plist: &[u8]) -> Option<Vec<u8>> {
        (!plist.is_empty()).then(|| plist.to_vec())
    }
}

/// One member as an archive holds it: `data` is what lies in the file, whatever the rest claims.
struct Member {
    name: Vec<u8>,
    data: Vec<u8>,
    method: u16,
    crc: u32,
    size: u32,
    flags: u16,
    external: u32,
    made_by: u16,
    extra: Vec<u8>,
}

fn stored(name: &str, data: &[u8]) -> Member {
    Member {
        name: name.as_bytes().to_vec(),
        data: data.to_vec(),
        method: 0,
        crc: crc32fast::hash(data),
        size: data.len() as u32,
        flags: 0,
        external: 0,
        made_by: 0,
        extra: Vec::new(),
    }
}

fn deflated(name: &str, data: &[u8]) -> Member {
    Member { data: miniz_oxide::deflate::compress_to_vec(data, 6), method: 8, ..stored(name, data) }
}

fn link(name: &str, target: &str) -> Member {
    Member { external: 0o120777 << 16, made_by: 3 << 8, ..stored(name, target.as_bytes()) }
}

fn archive(members: &[Member]) -> Vec<u8> {
    let mut out = Vec::new();
    let mut central = Vec::new();
    for m in members {
        let at = out.len() as u32;
        let csize = if m.extra.is_empty() { m.data.len() as u32 } else { 0xFFFF_FFFF };
        let size = if m.extra.is_empty() { m.size } else { 0xFFFF_FFFF };
        out.extend_from_slice(&0x0403_4b50u32.to_le_bytes());
        out.extend_from_slice(&[20, 0]);
        for field in [m.flags, m.method, 0, 0] {
            out.extend_from_slice(&field.to_le_bytes());
        }
        for field in [m.crc, m.data.len() as u32, m.size] {
            out.extend_from_slice(&field.to_le_bytes());
        }
        out.extend_from_slice(&(m.name.len() as u16).to_le_bytes());
        out.extend_from_slice(&[0, 0]);
        out.extend_from_slice(&m.name);
        out.extend_from_slice(&m.data);

        central.extend_from_slice(&0x0201_4b50u32.to_le_bytes());
        for field in [m.made_by, 20, m.flags, m.method, 0, 0] {
            central.extend_from_slice(&field.to_le_bytes());
        }
        for field in [m.crc, csize, size] {
            central.extend_from_slice(&field.to_le_bytes());
        }
        for field in [m.name.len() as u16, m.extra.len() as u16, 0, 0, 0] {
            central.extend_from_slice(&field.to_le_bytes());
        }
        central.extend_from_slice(&m.external.to_le_bytes());
        central.extend_from_slice(&at.to_le_bytes());
        central.extend_from_slice(&m.name);
        central.extend_from_slice(&m.extra);
    }
    let at = out.len() as u32;
    out.extend_from_slice(&central);
    out.extend_from_slice(&0x0605_4b50u32.to_le_bytes());
    out.extend_from_slice(&[0; 4]);
    out.extend_from_slice(&(members.len() as u16).to_le_bytes());
    out.extend_from_slice(&(members.len() as u16).to_le_bytes());
    out.extend_from_slice(&(central.len() as u32).to_le_bytes());
    out.extend_from_slice(&at.to_le_bytes());
    out.extend_from_slice(&[0, 0]);
    out
}

/// A directory of this test's own, with the archive in it and an empty destination beside it.
struct Bench {
    dir: PathBuf,
}

impl Bench {
    fn new(blob: &[u8]) -> Bench {
        static NEXT: AtomicU32 = AtomicU32::new(0);
        let n = NEXT.fetch_add(1, Ordering::Relaxed);
        let dir = std::env::temp_dir().join(format!("ios32-unzip-{}-{n}", std::process::id()));
        fs::create_dir_all(dir.join("out")).unwrap();
        fs::write(dir.join("a.ipa"), blob).unwrap();
        Bench { dir }
    }

    fn extract(&self) -> (Result<Extracted, Refusal>, Vec<f32>) {
        let mut host = Plain::default();
        let ipa = self.dir.join("a.ipa");
        let dest = self.dir.join("out");
        let out = extract(ipa.as_os_str().as_bytes(), dest.as_os_str().as_bytes(), &mut host);
        (out, host.bar)
    }

    fn read(&self, rel: &str) -> Option<Vec<u8>> {
        fs::read(self.dir.join("out").join(rel)).ok()
    }

    fn left(&self) -> usize {
        fs::read_dir(self.dir.join("out")).unwrap().count()
    }
}

impl Drop for Bench {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.dir);
    }
}

/// What refused `blob`, its detail, and how many things it left in the destination.
fn refused(blob: &[u8]) -> (Status, String, usize) {
    let bench = Bench::new(blob);
    let refusal = bench.extract().0.expect_err("an archive that is refused");
    assert_eq!(refusal.os_error(), None);
    (refusal.status(), String::from_utf8_lossy(&refusal.detail()).into_owned(), bench.left())
}

/// Bytes with no pattern a compressor can use, and the same ones every run.
fn noise(n: usize) -> Vec<u8> {
    let mut x = 0x2545_f491u32;
    (0..n)
        .map(|_| {
            x ^= x << 13;
            x ^= x >> 17;
            x ^= x << 5;
            (x >> 24) as u8
        })
        .collect()
}

#[test]
fn stored_and_deflated_members_come_out_and_the_bar_ends_at_one() {
    // Longer than the room inflate works in, every match a window back.
    let far = noise(30_000).repeat(30);
    let big = noise(70_000);
    let bench = Bench::new(&archive(&[
        stored("Payload/X.app/", b""),
        stored("Payload/X.app/Info.plist", b"X"),
        deflated("Payload/X.app/deep/a/far.bin", &far),
        stored("Payload/X.app/big.bin", &big),
        stored("Payload/X.app/empty/", b""),
        deflated("Payload/X.app/none", b""),
        stored("iTunesMetadata.plist", b"outside"),
    ]));
    let (out, bar) = bench.extract();
    assert_eq!(out, Ok(Extracted { name: b"X.app".to_vec(), damaged: vec![], shadowed: vec![] }));
    assert_eq!(bench.read("Info.plist").as_deref(), Some(&b"X"[..]));
    assert_eq!(bench.read("deep/a/far.bin"), Some(far));
    assert_eq!(bench.read("big.bin"), Some(big));
    assert_eq!(bench.read("none"), Some(Vec::new()));
    assert!(bench.dir.join("out/empty").is_dir());
    assert_eq!(bench.left(), 5);
    // Once from inside each member for a chunk read, twice for the one longer than a chunk, and once
    // at each member's end; never backwards; all of it at the end.
    assert_eq!(bar.len(), 4 * 2 + 1);
    assert!(bar.windows(2).all(|w| w[0] <= w[1]));
    assert_eq!(bar.last(), Some(&1.0));
}

#[test]
fn a_path_that_leaves_the_bundle_is_refused_before_anything_is_written() {
    for bad in ["Payload/X.app/../up", "Payload/X.app//abs", "Payload/X.app/a/./b", "Payload/X.app/a//b"] {
        let blob = archive(&[stored("Payload/X.app/Info.plist", b"X"), stored(bad, b"x")]);
        assert_eq!(refused(&blob), (Status::Unsafe, bad.to_string(), 0));
    }
}

#[test]
fn what_the_directory_alone_decides_is_decided_with_nothing_written() {
    let info = || stored("Payload/X.app/Info.plist", b"X");
    let secret = Member { flags: 1, ..stored("Payload/X.app/secret", b"s") };
    assert_eq!(refused(&archive(&[info(), secret])), (Status::Encrypted, "Payload/X.app/secret".into(), 0));
    let bzip = Member { method: 12, ..stored("Payload/X.app/b", b"s") };
    assert_eq!(refused(&archive(&[info(), bzip])), (Status::Unsupported, "12".into(), 0));
    let two = archive(&[info(), stored("payload/Y.APP/Info.plist", b"Y")]);
    assert_eq!(refused(&two), (Status::ManyApps, "X.app, Y.APP".into(), 0));
    assert_eq!(refused(&archive(&[stored("a.txt", b"a")])), (Status::NoPayload, String::new(), 0));
    let only_a_file = archive(&[stored("Payload/X.app", b"a")]);
    assert_eq!(refused(&only_a_file), (Status::NoPayload, "X.app".into(), 0));
}

#[test]
fn an_end_record_that_does_not_reach_the_end_of_the_file_is_no_zip() {
    let mut blob = archive(&[stored("Payload/X.app/Info.plist", b"X")]);
    assert!(Bench::new(&blob).extract().0.is_ok());
    blob.push(b'\n');
    assert_eq!(refused(&blob), (Status::NotAZip, String::new(), 0));
    assert_eq!(refused(b"PK"), (Status::NotAZip, String::new(), 0));
    // A directory that is not where the end record says is a zip, and a corrupt one.
    let mut blob = archive(&[stored("Payload/X.app/Info.plist", b"X")]);
    let at = blob.len() - 22 + 16;
    blob[at] -= 1;
    assert_eq!(refused(&blob), (Status::Corrupt, String::new(), 0));
}

#[test]
fn a_zip64_extra_widens_the_fields_that_were_saturated() {
    let data = b"sixty-four bits of length for nine bytes";
    let mut extra = vec![0x99, 0x99, 2, 0, 7, 7, 1, 0, 16, 0];
    extra.extend_from_slice(&(data.len() as u64).to_le_bytes());
    extra.extend_from_slice(&(data.len() as u64).to_le_bytes());
    let wide = Member { extra, ..stored("Payload/X.app/wide.bin", data) };
    let bench = Bench::new(&archive(&[stored("Payload/X.app/Info.plist", b"X"), wide]));
    let (out, _) = bench.extract();
    assert_eq!(out.map(|out| out.damaged), Ok(vec![]));
    assert_eq!(bench.read("wide.bin").as_deref(), Some(&data[..]));
}

#[test]
fn a_damaged_member_is_installed_and_named_unless_the_app_needs_it() {
    let hurt = |name: &str| Member { crc: 7, ..deflated(name, b"what the directory did not promise") };
    let bench = Bench::new(&archive(&[
        stored("Payload/X.app/Info.plist", b"Game"),
        hurt("Payload/X.app/sound.caf"),
        stored("Payload/X.app/Game", b"\xce\xfa\xed\xfe"),
    ]));
    let (out, _) = bench.extract();
    assert_eq!(out.map(|out| out.damaged), Ok(vec![b"sound.caf".to_vec()]));
    assert_eq!(bench.read("sound.caf").as_deref(), Some(&b"what the directory did not promise"[..]));

    // The executable by the name the Info.plist gives, by the bundle's own, the Info.plist itself,
    // and a library's binary.
    for (plist, needed) in [("Game", "Game"), ("Other", "X"), ("Game", "Frameworks/libz.dylib")] {
        let name = format!("Payload/X.app/{needed}");
        let blob = archive(&[stored("Payload/X.app/Info.plist", plist.as_bytes()), hurt(&name)]);
        // Written as far as it decoded before it was found to be needed: the caller's to remove.
        assert_eq!(refused(&blob), (Status::Corrupt, name, 2));
    }
    let blob = archive(&[hurt("Payload/X.app/Info.plist")]);
    assert_eq!(refused(&blob), (Status::Corrupt, "Payload/X.app/Info.plist".into(), 1));
}

#[test]
fn a_stream_that_is_wrong_is_written_up_to_the_fault() {
    // A fixed block: the literal `x`, then a match of three from four back, where one byte is.
    let mut bits = Vec::new();
    let mut code = |value: u32, n: u32| bits.extend((0..n).rev().map(|i| (value >> i) & 1));
    code(1, 1); // the last block
    code(2, 2); // 01 read from its low bit: the fixed codes
    code(0x30 + u32::from(b'x'), 8);
    code(1, 7); // a length of three
    code(3, 5); // a distance of four
    let stream: Vec<u8> =
        bits.chunks(8).map(|c| c.iter().enumerate().fold(0, |b, (i, &v)| b | (v as u8) << i)).collect();
    let hurt = Member { method: 8, size: 4, ..stored("Payload/X.app/hurt.bin", &stream) };
    let bench = Bench::new(&archive(&[stored("Payload/X.app/Info.plist", b"X"), hurt]));
    let (out, _) = bench.extract();
    assert_eq!(out.map(|out| out.damaged), Ok(vec![b"hurt.bin".to_vec()]));
    assert_eq!(bench.read("hurt.bin").as_deref(), Some(&b"x"[..]));

    // Cut short: every byte the input decides, and no refusal.
    let whole = noise(900).repeat(3);
    let mut short = deflated("Payload/X.app/short.bin", &whole);
    short.data.truncate(short.data.len() / 2);
    let bench = Bench::new(&archive(&[stored("Payload/X.app/Info.plist", b"X"), short]));
    let (out, _) = bench.extract();
    assert_eq!(out.map(|out| out.damaged), Ok(vec![b"short.bin".to_vec()]));
    let got = bench.read("short.bin").unwrap();
    assert!(!got.is_empty() && got.len() < whole.len() && whole.starts_with(&got));
}

#[test]
fn of_two_spellings_the_first_is_kept_unless_the_second_is_the_executable() {
    let bench = Bench::new(&archive(&[
        stored("Payload/X.app/Info.plist", b"GAME"),
        stored("Payload/X.app/Data/a.bin", b"first"),
        stored("Payload/X.app/data/A.bin", b"second"),
        stored("Payload/X.app/Game", b"sixteen bytes"),
        stored("Payload/X.app/GAME", b"the executable"),
    ]));
    let folds = fs::metadata(bench.dir.join("A.IPA")).is_ok();
    let (out, bar) = bench.extract();
    let out = out.expect("a bundle");
    assert_eq!(bench.read("GAME").as_deref(), Some(&b"the executable"[..]));
    if folds {
        assert_eq!(out.shadowed, vec![b"data/A.bin".to_vec(), b"Game".to_vec()]);
        assert_eq!(bench.read("Data/a.bin").as_deref(), Some(&b"first"[..]));
    } else {
        assert!(out.shadowed.is_empty());
        assert_eq!(bench.read("data/A.bin").as_deref(), Some(&b"second"[..]));
    }
    assert_eq!(bar.last(), Some(&1.0));
}

#[test]
fn a_link_that_stays_inside_is_made_last_and_no_other() {
    let bench = Bench::new(&archive(&[
        link("Payload/X.app/second", "first"),
        link("Payload/X.app/first", "fonts"),
        link("Payload/X.app/out", "../../etc"),
        link("Payload/X.app/abs", "/etc"),
        link("Payload/X.app/fonts/self", ".."),
        link("Payload/X.app/nowhere", "missing"),
        stored("Payload/X.app/Info.plist", b"X"),
        stored("Payload/X.app/fonts/a.txt", b"ascent"),
    ]));
    assert!(bench.extract().0.is_ok());
    assert_eq!(bench.read("second/a.txt").as_deref(), Some(&b"ascent"[..]));
    assert_eq!(fs::read_link(bench.dir.join("out/first")).unwrap(), PathBuf::from("fonts"));
    for gone in ["out", "abs", "fonts/self", "nowhere"] {
        assert!(fs::symlink_metadata(bench.dir.join("out").join(gone)).is_err(), "{gone}");
    }
}

#[test]
fn names_compare_byte_for_byte_but_for_the_case_of_ascii() {
    assert!(starts_with_ignoring_case(b"PAYLOAD/x", b"Payload/"));
    assert!(!starts_with_ignoring_case(b"Payloads", b"Payload/"));
    assert!(!starts_with_ignoring_case(b"Payload", b"Payload/"));
    // A NUL is a byte like any other, and what follows one is compared.
    assert!(!starts_with_ignoring_case(b"a\0one", b"A\0two"));
    assert!(starts_with_ignoring_case(b"a\0ONE/x", b"A\0one"));
    assert!(!starts_with_ignoring_case(b"a\0one", b"ab\0wo"));
    assert!(!starts_with_ignoring_case(b"\xc4", b"\xe4"));
    assert!(safe_relative_path(b"a/b") && safe_relative_path(b"a/"));
    assert!(!safe_relative_path(b"") && !safe_relative_path(b"/a") && !safe_relative_path(b"a\0b"));
    assert!(!safe_relative_path(b"/") && !safe_relative_path(b"a//") && !safe_relative_path(b"a/../b"));
    assert!(essential_by_place(b"Frameworks/A.framework/A") && essential_by_place(b"Frameworks/liba.dylib"));
    assert!(!essential_by_place(b"Frameworks/A.framework/B") && !essential_by_place(b"Frameworks/.dylib"));
    assert!(!essential_by_place(b"Frameworks/.framework/") && !essential_by_place(b"PlugIns/a.dylib"));
    assert!(!essential_by_place(b"Frameworks/A.framework/A/b") && !essential_by_place(b"Frameworks/"));
}

#[test]
fn a_nul_in_the_bundles_name_gathers_no_member_of_another_directory() {
    let bench = Bench::new(&archive(&[
        stored("Payload/A\0B.app/Info.plist", b"the bundle's own"),
        stored("Payload/A\0ZZZZZ/elsewhere.txt", b"a member of another directory"),
        stored("Payload/A\0ZZZZZ/Info.plist", b"and one that would be written over it"),
    ]));
    let (out, _) = bench.extract();
    assert_eq!(out, Ok(Extracted { name: b"A\0B.app".to_vec(), damaged: vec![], shadowed: vec![] }));
    assert_eq!(bench.read("Info.plist").as_deref(), Some(&b"the bundle's own"[..]));
    assert_eq!(bench.left(), 1);
}

#[test]
fn a_bundle_is_named_directly_under_payload_and_nowhere_else() {
    assert_eq!(bundle_of(b"Payload/X.app/Info.plist"), Some(&b"X.app"[..]));
    assert_eq!(bundle_of(b"payload/y.APP"), Some(&b"y.APP"[..]));
    assert_eq!(bundle_of(b"Payload/.app/"), Some(&b".app"[..]));
    for none in [&b"Payload/"[..], b"Payload/app", b"Payload/X.app.zip/x", b"Payloads/X.app/x", b"X.app/x", b"Payload"]
    {
        assert_eq!(bundle_of(none), None, "{}", String::from_utf8_lossy(none));
    }
    // The one above it is the candidate, not the one inside it.
    assert_eq!(bundle_of(b"Payload/X.app/Watch/W.app/x"), Some(&b"X.app"[..]));
}

#[test]
fn a_refusal_says_its_status_its_detail_and_its_errno() {
    let said =
        |r: Refusal| (r.status(), String::from_utf8_lossy(&r.detail()).into_owned(), r.os_error().map(Errno::get));
    assert_eq!(said(Refusal::NotAZip(None)), (Status::NotAZip, String::new(), None));
    assert_eq!(said(Refusal::Corrupt(None)), (Status::Corrupt, String::new(), None));
    assert_eq!(said(Refusal::corrupt(b"a/b")), (Status::Corrupt, "a/b".into(), None));
    assert_eq!(said(Refusal::Unsupported(99)), (Status::Unsupported, "99".into(), None));
    assert_eq!(
        said(Refusal::ManyApps(vec![b"A.app".to_vec(), b"B.app".to_vec()])),
        (Status::ManyApps, "A.app, B.app".into(), None)
    );
    let no_room = std::io::Error::from_raw_os_error(28);
    let denied = std::io::Error::from_raw_os_error(13);
    let made_up = std::io::Error::other("no errno of its own");
    assert_eq!(
        said(Refusal::disk(Step::Make, b"d", &no_room)),
        (Status::OutOfSpace, "could not make d".into(), Some(28))
    );
    assert_eq!(
        said(Refusal::disk(Step::Create, b"f", &denied)),
        (Status::WriteFailed, "could not create f".into(), Some(13))
    );
    assert_eq!(
        said(Refusal::disk(Step::Write, b"f", &made_up)),
        (Status::WriteFailed, "could not write f".into(), Some(5))
    );
    // A disk that fills under a member says how much the bundle wanted, and nothing else does.
    let megabyte = 1u64 << 20;
    assert_eq!(
        said(Refusal::disk(Step::Write, b"f", &no_room).or_how_much(megabyte + 1)),
        (Status::OutOfSpace, "2 MB".into(), None)
    );
    assert_eq!(
        said(Refusal::disk(Step::Write, b"f", &denied).or_how_much(megabyte)),
        (Status::WriteFailed, "could not write f".into(), Some(13))
    );
    // A read of the archive that runs past its end is the archive's fault, and keeps the refusal it
    // was; one the file system refuses keeps its errno, where it was dropped and read as damage.
    let failing = std::io::Error::from_raw_os_error(5);
    let short = std::io::Error::from(std::io::ErrorKind::UnexpectedEof);
    let member = |e| {
        Refusal::unread(
            e,
            || Refusal::corrupt(b"m"),
            |errno| Refusal::Disk { step: Step::Read, path: b"m".to_vec(), errno },
        )
    };
    assert_eq!(said(member(&failing)), (Status::WriteFailed, "could not read m".into(), Some(5)));
    assert_eq!(said(member(&short)), (Status::Corrupt, "m".into(), None));
    let directory = |e| Refusal::unread(e, || Refusal::Corrupt(None), |errno| Refusal::NotAZip(Some(errno)));
    assert_eq!(said(directory(&failing)), (Status::NotAZip, String::new(), Some(5)));
    assert_eq!(said(directory(&short)), (Status::Corrupt, String::new(), None));
    assert_eq!(said(directory(&made_up)), (Status::NotAZip, String::new(), Some(5)));
    // As a line of the Rust side's: the kind, the detail and the errno, each where there is one.
    let line: Box<dyn std::error::Error> = Box::new(member(&failing));
    assert_eq!(line.to_string(), "the file system refused: could not read m: Input/output error (os error 5)");
    assert_eq!(Refusal::NotAZip(None).to_string(), "not a zip");
    assert_eq!(Refusal::corrupt(b"a/b").to_string(), "corrupt: a/b");
}

#[test]
fn the_directory_is_walked_to_its_end_or_to_the_first_record_that_is_not_one() {
    let blob = archive(&[stored("a", b"1"), Member { method: 12, ..stored("bb", b"2") }, deflated("ccc", b"3")]);
    let at = u32::from_le_bytes(blob[blob.len() - 6..][..4].try_into().unwrap()) as usize;
    let central = &blob[at..blob.len() - 22];
    let walk = |central: &[u8]| -> Vec<Result<(Vec<u8>, Method), ()>> {
        Entries::new(central).map(|e| e.map(|e| (e.name.to_vec(), e.method)).map_err(|_| ())).collect()
    };
    let whole = vec![
        Ok((b"a".to_vec(), Method::Stored)),
        Ok((b"bb".to_vec(), Method::Other(12))),
        Ok((b"ccc".to_vec(), Method::Deflated)),
    ];
    assert_eq!(walk(central), whole);
    // Less than a record's header after the last record is the end, whatever it is.
    let mut padded = central.to_vec();
    padded.extend_from_slice(&[0x50; 45]);
    assert_eq!(walk(&padded), whole);
    // A record cut short, and one that does not begin as a record, end the walk and say so once.
    assert_eq!(walk(&central[..central.len() - 1]), [&whole[..2], &[Err(())]].concat());
    let mut spoiled = central.to_vec();
    spoiled[46 + 1] ^= 1;
    assert_eq!(walk(&spoiled), [&whole[..1], &[Err(())]].concat());
}

#[test]
fn the_directories_on_the_way_to_a_member_are_its_parents_and_not_itself() {
    let to = Destination::new(b"/root//");
    assert_eq!(to.root, b"/root");
    assert_eq!(Destination::new(b"/").root, b"/");
    assert_eq!(to.path(b"a/b"), b"/root/a/b");
    assert_eq!(to.parents(b"a/b/c").collect::<Vec<_>>(), [&b"/root/a"[..], b"/root/a/b"]);
    assert_eq!(to.parents(b"file").count(), 0);
    assert_eq!(to.parents(b"dir/").collect::<Vec<_>>(), [b"/root/dir"]);
}
