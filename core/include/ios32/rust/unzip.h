// Take the .app out of an .ipa, on the phone.
//
// The third way an app gets in, after a bundle copied over USB and one staged
// into the host at build time: iOS hands this file over from the Files app,
// AirDrop or a share sheet, and what a person has is almost always an .ipa
// rather than the .app inside it.
//
// The container is read by hand, and that was decided when this was C++
// written against zlib, with both alternatives checked rather than assumed.
// iOS ships no unzip: AppleArchive reads .aar, and Compression does raw
// streams with no container. libarchive is in the SDK -- libarchive.2.tbd
// links for arm64 device and simulator alike -- but the SDK ships no
// archive.h, and a dylib with a linker stub and no header is not an API Apple
// has published for this platform. What is left is the container, which is a
// directory record and a few structs, inflate, and a CRC-32, so that "this
// archive is corrupt" is a fact this can check rather than a guess.
//
// Nothing here is host-specific: it reads a file and writes files, so it
// builds for macOS as well, and `m32run --unzip` is what makes it testable
// against Python's zipfile without a simulator.
//
// The reader is Rust: rust/crates/ios32-unzip, with inflate from miniz_oxide
// and the CRC from crc32fast, and everything below is promised of it. It asks
// CoreFoundation itself for the two things CoreFoundation knows (whether two
// names are one name in another Unicode form or case, and the executable an
// Info.plist names), and the callers call it here, once an archive: the C++
// door that answered those through callbacks and made the result into
// std::strings (core/src/unzip.cpp, ios32/unzip.h) is deleted. The C++ reader
// this was written from stood behind that door while the part moved and is
// deleted too; what the two left of an archive, whole and damaged, is on
// record (tests/frozen/unzip.txt), and `m32run --unzip-frozen` holds the
// reader to it.
#pragma once

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// Why an .ipa yielded no bundle -- a reason rather than a sentence, so that
// the launcher can write the words and this can stay free of them. Anything a
// person can act on is its own case; `detail` carries the part that names it.
typedef enum Ios32UnzipStatus {
    IOS32_UNZIP_OK = 0,
    // Could not be read at all, or has no end-of-central-directory record: a
    // file that is not a zip, or one that arrived truncated.
    IOS32_UNZIP_NOT_A_ZIP = 1,
    // Zip enough to have a directory, and the directory does not describe what
    // is there: a bad signature, a length past the end. And a member the app
    // cannot start without that did not decode to what the directory promised
    // -- any other member is installed anyway; see Ios32UnzipResult::damaged.
    IOS32_UNZIP_CORRUPT = 2,
    // Entries are password-protected. Nothing here can open them and the
    // person is the only one who knows the password.
    IOS32_UNZIP_ENCRYPTED = 3,
    // A compression method other than stored or deflate. `detail` is the
    // method number, because that is the only thing that identifies it.
    IOS32_UNZIP_UNSUPPORTED = 4,
    // An entry that would be written outside the destination -- `..`, an
    // absolute path. Refused whole rather than skipped: see
    // ios32_unzip_extract.
    IOS32_UNZIP_UNSAFE = 5,
    // A zip with no Payload/<Name>.app in it: a .zip renamed, or an .ipa of
    // something that is not an app.
    IOS32_UNZIP_NO_PAYLOAD = 6,
    // More than one .app directly under Payload/. `detail` names them.
    IOS32_UNZIP_MANY_APPS = 7,
    // The disk filled up part way. `detail` is how much the bundle needs.
    IOS32_UNZIP_OUT_OF_SPACE = 8,
    // Everything else the file system refused, with its own errno text.
    IOS32_UNZIP_WRITE_FAILED = 9,
} Ios32UnzipStatus;

// Bytes a result owns, with a NUL after them that `len` does not count, so
// that `text` is a C string too.
typedef struct Ios32UnzipText {
    const char* text;
    size_t len;
} Ios32UnzipText;

// What came of one extraction. Every pointer is the result's own and good
// until ios32_unzip_result_free; a list is null when its count is zero.
typedef struct Ios32UnzipResult {
    // An Ios32UnzipStatus, IOS32_UNZIP_*.
    int32_t status;
    // The part of the sentence only this side knows: the offending entry, the
    // method number, the two bundles that were both there -- and, where the
    // file system refused, its own words for why (strerror's), after the
    // detail and ": ", or alone where there is no detail. Empty when there is
    // nothing to add.
    Ios32UnzipText detail;
    // The bundle's own directory name, "Something.app", on success. The caller
    // cannot know it in advance -- it is inside the archive -- and it is what
    // the extracted directory has to end up called.
    Ios32UnzipText name;
    // On success, the members that did not decode to what the directory
    // promised and were installed anyway, by their path inside the bundle, in
    // archive order. None for an archive that came out whole.
    const Ios32UnzipText* damaged;
    size_t damaged_count;
    // On success, the members that were not written because the destination
    // already held a member whose path differs from theirs only in the case
    // of its letters, in archive order. Always none on a volume that tells
    // the two paths apart. See ios32_unzip_extract.
    const Ios32UnzipText* shadowed;
    size_t shadowed_count;
} Ios32UnzipResult;

// Writes the contents of Payload/<Name>.app into `dest`, which must exist
// and should be empty: `dest` becomes the bundle rather than holding it,
// so that the caller can extract to a staging directory and decide for itself
// what to do about a bundle of that name already being installed. The name it
// found comes back in the result.
//
// Everything outside that one directory is ignored, including a nested
// Payload/<Name>.app/Watch/<Watch>.app, which is a resource of the app and not
// a second app.
//
// Refusals are whole. An .ipa is a file a person got from somewhere else, so a
// path that leaves the destination is met by giving up rather than by skipping
// the entry: an archive holding one is not the thing it claims to be, and a
// bundle quietly missing files converts and then fails for no visible reason.
//
// A symlink is neither refused nor followed. Bundles carry them -- codesign's
// CodeResources, a directory given a second name -- and a device's installer
// kept them, so one that stays inside the bundle is made, after every other
// member is written: a relative target that names something in the bundle
// other than the link's own directory or one above it. Any other link is
// left out, so the bundle never holds one that the conversion that follows,
// or the app, could write through to somewhere else.
//
// Everything that can be judged from the archive's directory is judged before
// a single byte is written, so every refusal above leaves `dest` exactly
// as it was found. Only the disk itself can fail part way, and what it leaves
// is the caller's to remove -- as is the directory it made.
//
// A member that is there but damaged -- a CRC-32 that disagrees, a deflate
// stream that fails part way -- is not a refusal, unless the app cannot start
// without it. That is a fact about one file rather than about the archive: a
// game may well survive a sound that stops early or a picture that is half
// there, and archives of this era carry such files, down to a stray Thumbs.db.
// So the member is written as far as it decoded -- every byte when only the
// checksum disagrees, the bytes before the fault when the stream broke -- and
// named in `damaged`, and the install goes on. What is still refused as
// Corrupt is a damaged Info.plist, a damaged executable (the name its
// Info.plist gives, or the bundle's own as the loader falls back to, compared
// in Unicode's composed form because an archive packed on a Mac holds names
// decomposed), and a damaged binary of a library the app ships in Frameworks/.
// The Info.plist is read for that name only when some member has turned out
// damaged, so an archive that is whole costs nothing more than before.
//
// Two members whose paths differ only in the case of their letters are two
// files on a device, whose volume tells them apart, and one file on a volume
// that does not -- a Mac's, and so a simulator's. Written in archive order
// the later one replaced the earlier there, and an archive that holds
// `Payload/X.app/GAME`, the executable, and after it `Payload/X.app/Game`,
// sixteen bytes somebody left as a signature, installed those sixteen bytes
// as the app's executable. Where the destination already holds a member
// under the other spelling, the first one written is kept and the later one
// is named in `shadowed` -- unless the later one is spelt exactly as the
// Info.plist spells CFBundleExecutable, which is the file the loader asks
// for by that name and replaces whatever took its place. On a volume that
// tells the paths apart both are written, as before.
//
//
// What comes back is never null and is the caller's to free with
// ios32_unzip_result_free. `progress`, which may be null, is told how far the
// extraction has got, by written bytes rather than by entry -- one .app in
// these bundles is routinely half the archive -- from the extracting thread,
// with `ctx`, before this returns; it must not unwind. A null `ipa` or `dest`
// is IOS32_UNZIP_NOT_A_ZIP, with EINVAL's words as the detail.
const Ios32UnzipResult* ios32_unzip_extract(const char* ipa, const char* dest,
                                            void (*progress)(void* ctx, float fraction),
                                            void* ctx);

// Frees what ios32_unzip_extract answered, once. Null does nothing.
void ios32_unzip_result_free(const Ios32UnzipResult* result);

// A status as a stable short name -- for a log that has to say what happened
// on someone else's phone, and for tests to ask by. Never a sentence: the words
// a person reads are the launcher's to write. "?" for a number that is none.
const char* ios32_unzip_status_name(int32_t status);

#ifdef __cplusplus
}  // extern "C"
#endif
