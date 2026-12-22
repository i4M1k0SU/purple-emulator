// Host stand-ins for guest functions that are expensive only because they are
// interpreted.
//
// The emulator's usual answer to "this is slow" is to make the interpreter
// faster, and that is the right answer for the guest's own code. It is the
// wrong answer for a library the guest merely happens to carry a copy of.
//
// A guest that carries stb_image v1 and decodes its PNGs in guest code is the
// case that made this. Its launch can spend about fifty seconds inside one
// guest call, and the self-armed profile names where: _do_zlib -- seven
// records at 2.9% each, which is stb_image's output loop copying a byte at a
// time -- then _paeth at 1.7% x 10, then _create_png_image_raw. Forty-three
// per cent of that call is in those three, and the whole huffman family
// behind them is not even in the top ten.
//
// Making an interpreter run stb_image's inflate faster is worth a few per
// cent. Not running it is worth all of it: this host links zlib, the format
// is RFC 1950 and RFC 1951, and the bytes that come out are the same bytes by
// definition rather than by hope.
//
// What makes that safe is being narrow about *which* functions may be
// replaced. A substitution is a claim about what a name means, so the only
// names here are library entry points specific enough that a function
// answering to one cannot be anything else --
// stbi_zlib_decode_malloc_guesssize is stb_image's and nobody else's. _paeth
// is not on this list and will not be, even though it is 17% of that call: it
// is a name any PNG reader might use for a function this side would then be
// guessing the signature of. A gap left open on purpose beats a wrong answer
// nobody can see.
//
// The addresses are resolved where the names are: at conversion, out of the
// app's own symbol table, by whichever builder made the image. The runtime
// never looks a name up -- see ImageHeader::off_standin.
#pragma once

#include <cstddef>
#include <cstdint>
#include <vector>

namespace ios32 {

class GuestMemory;
class GuestHeap;
struct CpuState;

// Which stand-in an entry in an image's table asks for. Numbers are written
// into images and must not be reused for anything else: an image converted by
// an older host is read by a newer one, and a number that changed meaning
// would substitute the wrong function rather than none.
enum class StandinId : uint32_t {
    None = 0,
    // char* stbi_zlib_decode_malloc_guesssize(const char* buf, int len,
    //                                         int initial_size, int* outlen)
    // Inflates a zlib stream into a buffer from the guest's own malloc, which
    // is what the caller will free. stb_image v1; the v2 spelling of the same
    // function is stbi_zlib_decode_malloc_guesssize as well.
    StbiZlibDecodeMallocGuesssize = 1,
    // float OldFaceDetectorOpenCV::icvEvalHidHaarClassifier(
    //           CvHidHaarClassifier*, float variance_norm_factor,
    //           size_t p_offset)
    //
    // One node walk of one Haar classifier: OpenCV's Viola-Jones cascade, the
    // innermost function of the whole detector. A camera-tracking engine can
    // carry a copy of it, and in a guest that carries one it can
    // be thirty-five per cent of every instruction the guest runs on the
    // phone -- a thread of its own doing nothing else while the display sits
    // at two thirds of a frame a second.
    //
    // A stand-in for it is a claim about a *struct layout* and not only about
    // a name, which is further than anything else on this list goes, so it is
    // held to the function's own machine code: see kHaarEvalBytes. The name
    // chooses the candidate and the code proves it is the one whose offsets
    // were read.
    IcvEvalHidHaarClassifier = 2,
    // void resample_row(const Format* fmt, Params* p)
    //
    // One scanline of a bilinear image resample, in 16.16 fixed point, over a
    // packed-pixel format described by four (shift, shift, mask) triples. It
    // was measured at forty-seven per cent of a guest's displayed frame, on
    // the thread that sets the frame rate.
    //
    // Matched by the hash of its own machine code and by nothing else: the
    // function is a local symbol and the app is stripped, so there is no name
    // to match. See kStandinCode.
    BilinearRowResample = 3,
    // bool IntersectAABBPlaneBounds(const AABB& box, const Plane* planes,
    //                               int count)
    //
    // Whether a box -- a centre and its half extents, six singles -- lies
    // inside every one of `count` planes, each a normal and a distance, four
    // singles: dot(n, centre) + d + dot(|n|, extents) below nought for any one
    // of them is no. A culling test of a game engine's, and fifteen to
    // seventeen per cent of every instruction a guest's main thread can run in
    // a frame of play.
    //
    // Matched by the hash of its own machine code, as the row resample is: a
    // local function in a stripped app. What it promises is the code's
    // answer to the bit, and of everything a caller could read after it: the
    // registers, the flags of both kinds, the lanes of the D registers its
    // NEON arithmetic left behind, the link register it borrowed and the two
    // words it pushed -- so it is the arithmetic of the one build it was read
    // from, which the hash makes sure of.
    IntersectAabbPlaneBounds = 4,
    // iterator google::dense_hash_map<int, V>::find(const int& key)
    //
    // A lookup in a hash table of int keys: Jenkins' 32-bit mix of the key,
    // then quadratic probing over eight-byte buckets until the key or the
    // empty key, deleted buckets passed over; the iterator it answers is
    // written through r0. A game engine can keep its objects by instance ID in
    // such a table and ask it some thousands of times a frame: five to six
    // per cent of every instruction a guest's main thread runs in a frame of
    // play, with the two functions it calls.
    //
    // Matched by the hash of its own machine code, as the plane test is. It
    // calls find_position and the iterator's advance with a relative BL, so
    // its hash says where they are and not what they are: the first call at
    // an address hashes those two as well (standin.rs, hash_code_is_ours). It
    // promises what the three leave between them: the iterator, find's stack
    // words -- find_position's pair and every word the three push -- and r0-r3,
    // r9, r12, lr and the flags; so it is the one build it was read from, and
    // a call it could not answer to the word (a read that faults, one inside
    // those stack words, a walk that does not end) is declined, with nothing
    // written.
    DenseHashFindInt = 5,
};

// The names a builder looks for, and what each asks for. One table, read by
// both builders and by the test that holds tools/m32/image.py to it.
struct StandinName {
    const char* symbol;
    StandinId id;
};
inline constexpr StandinName kStandinNames[] = {
    {"_stbi_zlib_decode_malloc_guesssize", StandinId::StbiZlibDecodeMallocGuesssize},
    // Mangled, and the mangling is the point: the namespace and both argument
    // types are in it, so this names one vendored copy of OpenCV's cascade
    // evaluator and cannot match a function that merely shares a short name.
    {"__ZN21OldFaceDetectorOpenCV24icvEvalHidHaarClassifierEPNS_19CvHidHaarClassifierEfm",
     StandinId::IcvEvalHidHaarClassifier},
};
inline constexpr unsigned kStandinNameCount =
    sizeof(kStandinNames) / sizeof(kStandinNames[0]);

// And the ones with no name to match.
//
// A name is the cheap selector and it is the only one the first two stand-ins
// needed. It does not reach the code that actually costs a frame: an app is
// stripped, its hot loops are local symbols, and `nm` answers
// __mh_execute_header for every one of them. A guest's frame can be
// forty-seven per cent one such function.
//
// So a function may also be named by the hash of its own bytes. That is a
// stronger claim than a name, not a weaker one -- a name can be shared by two
// implementations of the same idea and a six-hundred-byte hash cannot be
// anything but the code it was taken from -- and it is the same check the
// cascade stand-in already makes *after* matching by name. Here it is the
// match.
//
// Position-independent code only, which is what makes the hash stable: every
// branch relative, no literal pool read, no absolute address in the bytes. A
// function that fails that would hash differently wherever it was linked, and
// the entry would simply never match -- a gap, not a wrong answer.
//
// The builders find these by walking the image's own function starts, hashing
// each function, and looking the hash up here. See tools/m32/image.py and
// rust/crates/ios32-core/src/build.rs, which must agree byte for byte.
struct StandinCode {
    uint64_t hash;
    uint32_t size;
    StandinId id;
};
inline constexpr StandinCode kStandinCodes[] = {
    {0xe0fd1b377e7cdf61ull, 0x298, StandinId::BilinearRowResample},
    {0x6a907d436f09bf9eull, 0xd0, StandinId::IntersectAabbPlaneBounds},
    {0xe8a52d005b94f00eull, 0x8c, StandinId::DenseHashFindInt},
};
inline constexpr unsigned kStandinCodeCount =
    sizeof(kStandinCodes) / sizeof(kStandinCodes[0]);

// One entry of an image's substitution table, which the header points at
// through off_standin. The table is a uint32 count followed by this, and an
// image built before any of this existed has off_standin zero and no table --
// which is why none of it needed a version bump.
#pragma pack(push, 1)
struct StandinEntry {
    uint32_t addr;  // the guest function's entry, thumb bit included
    uint32_t id;    // a StandinId
};
#pragma pack(pop)

// Where each is run.
//
// The cascade, the row resample, the plane test and the hash lookup need
// nothing but the guest's registers and memory, and are Rust:
// rust/crates/ios32-interpreter/src/standin.rs. The Rust
// loop answers one where it arrives at its entry and goes on, with no call
// into the C++; the C++ that arrives at one otherwise -- a slice with a probe
// or a gate, a call into the guest the host makes -- asks the same code
// through ios32_standin_run (ios32/rust/interpreter.h). One answered leaves
// the pc at the address its function returns to -- lr as the call found it --
// and whoever asked makes the return from there, because lr itself is what
// the function left in it: the plane test borrows it as a pointer into the
// planes and does not put it back. The inflating one
// hands back a block of the guest's own heap, which is the bridge's and C++,
// so an arrival at it is the host's: Interpreter::runStandin runs the one
// below. Whether stand-ins are on, the heap the session published, how many
// were registered and how many calls each answered are Rust's too
// (ios32_standins_enabled, ios32_standins_set_heap, ios32_standin_calls ...),
// one copy the loop and the C++ both read.

// The inflate the stb_image stand-in is built on, on host buffers and with
// no guest anywhere near it. Exposed because this is the half that can be
// wrong, and the only oracle for it that shares nothing with it is another
// implementation of RFC 1951 -- which the test has, in Python. See the note
// at the bottom of this file about why there is no differential mode.
bool standinInflate(const uint8_t* in, size_t n, std::vector<uint8_t>& out,
                  const char** why);

// stbi_zlib_decode_malloc_guesssize, answered: the arguments in cpu.r[0..3]
// and the answer in cpu.r[0], a block of `heap` -- the session's, the one the
// guest's malloc uses, because the caller frees it -- or null for a stream it
// could not read, exactly as the guest's own copy would have answered. The
// caller puts the pc back from lr. Counted (ios32_standin_counted).
void stbiZlibDecodeStandin(CpuState& cpu, GuestMemory& memory, GuestHeap& heap);

// The machine code IcvEvalHidHaarClassifier stands in for, and how much of it.
//
// The other stand-in on this list replaces a function by name alone, and may:
// what it promises is RFC 1951, and a different build of stb_image inflating
// the same stream produces the same bytes. This one promises the *offsets
// inside somebody's struct* -- where the four corner pointers of each of three
// rectangles live in a CvHidHaarTreeNode, where each weight is, where the
// threshold and the two child indices are, and that a node is seventy-six
// bytes. None of that is in the name. It was read out of one build's
// instructions, and another build of the same source -- a different
// CV_HAAR_FEATURE_MAX, a different compiler -- would lay it out elsewhere and
// this side would read the wrong words and answer confidently.
//
// So the name chooses the candidate and the code proves it. The first call at
// an address hashes the function's own bytes; a mismatch declines for good and
// the guest's own copy runs, exactly as it did before any of this existed.
// The function is position-independent -- every branch in it is relative and it
// loads no literal -- so the hash is the same wherever the image lands.
//
// FNV-1a over the whole function, which is 0x14c bytes ending in its own
// `pop {r4, r5, r6, r7, pc}`.
inline constexpr uint32_t kHaarEvalBytes = 0x14c;
inline constexpr uint64_t kHaarEvalHash = 0x61af2d6d679a3080ull;
// (The same two numbers are HAAR_EVAL_BYTES and HAAR_EVAL_HASH in standin.rs,
// whose test holds them to these; the hash is ios32_image_code_hash.)

// There is no differential mode here, and the reason is worth writing down.
// gl_diff.h can run both renderers because both are host code and either can
// be asked the same question twice. The oracle for a stand-in is the guest's
// own function, and running that means re-entering the interpreter from
// inside the stand-in and catching its return -- machinery whose failure
// modes are worse than the thing it would check.
//
// What the risk actually is, is this side's code being wrong, and that is
// checked where it can be: tests/run_tests.py inflates real IDAT data out of
// a staged app with this implementation and with Python's zlib, which is an
// oracle that shares nothing with it. What IOS32_NO_STANDINS buys on a device is
// the other half -- the same binary, one flag apart, so a difference anyone
// can see has somewhere to be attributed.

}  // namespace ios32
