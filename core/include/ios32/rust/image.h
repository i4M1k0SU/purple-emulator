// The Rust core's C ABI: the parts of writing an .i32 image and of opening one
// that only compute, and its packed form (rust/crates/ios32-image).
//
// The launcher and the session call the build (ios32_image_build) and the
// questions they ask of an app's binary (ios32_image_header_is_of,
// ios32_image_prebinding_fixes_for, ios32_image_substitution_count_for) here
// directly; core/src/image.cpp, which opens an image, asks the rest. The file
// of an opened image and its mapping stay in C++; what is asked here is asked
// of bytes, or of a binary the Mach-O reader has opened.
#pragma once

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#include "ios32/rust/macho.h"

#ifdef __cplusplus
extern "C" {
#endif

// The numbers of the format as the library was built with them: kImageVersion,
// kLoweringRevision, the sizes of ImageHeader, ImageSegment, ImageSection,
// ImageBind, ImageExport, StandinEntry and Record, kNoRecord, IF_THUMB and
// OP_COUNT, kPackedVersion and the size of PackedImageHeader.
// The library has its own copy of each, and a check holds them to the C++'s.
typedef struct Ios32ImageFormat {
    uint32_t version;
    uint32_t lowering;
    uint32_t header_size;
    uint32_t segment_size;
    uint32_t section_size;
    uint32_t bind_size;
    uint32_t export_size;
    uint32_t standin_entry_size;
    uint32_t record_size;
    uint32_t no_record;
    uint32_t if_thumb;
    uint32_t op_count;
    uint32_t packed_version;
    uint32_t packed_header_size;
} Ios32ImageFormat;

// Never null, and never freed.
const Ios32ImageFormat* ios32_image_format(void);

// Whether a file is an image this host can read, with every table inside it:
// zero, or the length of the refusal, of which as much as fits in `cap` bytes
// is written to `why`, with no NUL. The refusals are Image::open's -- too
// short for a header, the magic, the version, a table past the end -- and
// three it did not make: an export or rebase table past the end, a segment
// whose payload is not all in the file, a string table whose last string does
// not end.
size_t ios32_image_check(const uint8_t* data, size_t len, uint8_t* why, size_t cap);

// Sets, in `bits`, the bit of each IR record that the next record in the array
// follows in the guest's address space; see Image::open. `code` is `n_code`
// records of sixteen bytes and `pcmap` is `n_pcmap` little-endian words.
// `bits` is handed in zeroed, with room for a bit a record.
void ios32_image_linear_next(const uint8_t* code, size_t n_code, const uint8_t* pcmap,
                             size_t n_pcmap, uint32_t pcmap_base, uint8_t* bits,
                             size_t bits_len);

// An image's string table as it is built: every name once, NUL-terminated and
// end to end, the empty string at offset 0. The order strings are added in is
// part of the format.
typedef struct Ios32ImageStrings Ios32ImageStrings;

Ios32ImageStrings* ios32_image_strings_new(void);
// The offset of a string, added at the end if it is not there yet.
uint32_t ios32_image_strings_add(Ios32ImageStrings* strings, const uint8_t* s, size_t len);
// The table's bytes, good until the next add or the free.
Ios32MachoBytes ios32_image_strings_data(const Ios32ImageStrings* strings);
// Null is allowed.
void ios32_image_strings_free(Ios32ImageStrings* strings);

typedef struct Ios32ImageSlot {
    uint32_t address;
    uint32_t value;
} Ios32ImageSlot;

// Bind slots whose symbol the image defines itself and what belongs in each,
// by slot, each slot once. `status` and `error` are as a table of the Mach-O
// reader's has them: the binds may not be readable.
typedef struct Ios32ImageSlots {
    uint32_t status;
    Ios32MachoBytes error;
    const Ios32ImageSlot* items;
    size_t count;
} Ios32ImageSlots;

// The caller's, to give to ios32_image_slots_free.
Ios32ImageSlots* ios32_image_local_definitions(const Ios32Macho* macho);
// Null is allowed.
void ios32_image_slots_free(Ios32ImageSlots* slots);

// The name a bind's library has in an image, for a library ordinal: the last
// component of the path the binary was linked against, or `self`,
// `main-executable`, `flat-namespace`, `ordinalN`. Returns the whole length,
// of which as much as fits in `cap` bytes is written to `out`, with no NUL.
size_t ios32_image_library_name(const Ios32Macho* macho, int32_t ordinal, uint8_t* out,
                                size_t cap);

// One segment record as the build lays it out: ImageSegment, with data_off
// counted from the first payload byte.
typedef struct Ios32ImageSegment {
    uint32_t vmaddr, vmsize, data_off, data_size, prot, name_off;
} Ios32ImageSegment;

// Where a guest address falls in the concatenated segment payloads, for the
// word of four bytes there. False, with `out` untouched, when no segment has a
// payload behind it.
bool ios32_image_payload_offset(const Ios32ImageSegment* segments, size_t count, uint32_t addr,
                                uint32_t* out);

// A stand-in known by the name of the function it stands in for, and one known
// by the hash of the function's bytes and their length: kStandinNames and
// kStandinCodes of ios32/standins.h, which is where the lists are.
typedef struct Ios32ImageStandinName {
    Ios32MachoBytes symbol;
    uint32_t id;
} Ios32ImageStandinName;

typedef struct Ios32ImageStandinCode {
    uint64_t hash;
    uint32_t size;
    uint32_t id;
} Ios32ImageStandinCode;

// One entry of an image's substitution table: StandinEntry.
typedef struct Ios32ImageStandinEntry {
    uint32_t addr;
    uint32_t id;
} Ios32ImageStandinEntry;

// The stand-ins a binary is eligible for, sorted by address: how many there
// are, of which the first `cap` are written to `out`. Never more than
// n_names + n_codes.
size_t ios32_image_substitutions(const Ios32Macho* macho, const Ios32ImageStandinName* names,
                                 size_t n_names, const Ios32ImageStandinCode* codes,
                                 size_t n_codes, Ios32ImageStandinEntry* out, size_t cap);

// The span of guest addresses the binary's segments map, lowest start to
// highest end. False, with nothing written, when it has no loadable segment.
bool ios32_image_vm_span(const Ios32Macho* macho, uint32_t* base, uint32_t* end);

// Whether an image's header -- its slice, entry and span -- is of this
// executable. True of a file that does not parse.
bool ios32_image_header_is_of(uint32_t cpu_subtype, uint32_t entry, uint32_t vm_base,
                              uint32_t vm_size, const uint8_t* macho, size_t len);

// MachO::prebindingFixes of a file, looking at the headers first and parsing
// only a binary with a prebound slice. Zero for one that does not parse.
uint32_t ios32_image_prebinding_fixes_for(const uint8_t* macho, size_t len);

// What came of ios32_image_build: `status` nought for an image made and one
// for none, with `error` the sentence why -- the one the C++ builder said;
// `bytes` the image where it was not written to a file. Freed with
// ios32_image_build_free.
typedef struct Ios32ImageBuild {
    uint32_t status;
    Ios32MachoBytes error;
    Ios32MachoBytes bytes;
} Ios32ImageBuild;

// Where a build has got to: the stage's name, `stage_len` bytes with no NUL,
// and how far into it, 0..1. The stages are "parsing", "binds", the
// lowering's own, "writing", and "done" once a file is written.
typedef void (*Ios32ImageProgress)(void* ctx, const uint8_t* stage, size_t stage_len, float done);

// The .i32 image of the Mach-O in `macho`'s `len` bytes, built in one call:
// the binary read, the code mapped and lowered, the stand-ins found, and the
// tables laid out (docs/image-format.md). With `out_path` it is written there
// and no bytes come back; without, the bytes do. `progress` may be null; it is
// called on this thread before this returns and must not unwind. The lowering
// commits the fault ios32_lower_set_mutation asked for. Never null.
const Ios32ImageBuild* ios32_image_build(const uint8_t* macho, size_t len, const char* out_path,
                                         Ios32ImageProgress progress, void* ctx);
void ios32_image_build_free(const Ios32ImageBuild* build);

// The packed form of an image, which is what a device keeps
// (docs/image-format.md, "The packed form"): `image`'s `len` bytes compressed
// into a file at `path`. Zero, or the length of why not, of which as much as
// fits in `cap` bytes is written to `why`, with no NUL. A file that could not
// be written whole is left for the caller to take away.
size_t ios32_image_pack(const uint8_t* image, size_t len, const char* path, uint8_t* why,
                        size_t cap);

// The image a packed file holds, written to `to`, an empty file, on every core
// at once. Answers as ios32_image_pack does. `error` is the errno of a read or
// a write that failed -- ENOSPC before anything is written, where the volume
// has no room for the whole image -- and zero where the file is not a packed
// image, or is damaged.
size_t ios32_image_expand(int from, int to, int* error, uint8_t* why, size_t cap);

// Whether the image at `path`, packed or not, imports a symbol whose name
// starts with `prefix`; false for one that cannot be read. Only the tables
// before its code are read, and expanded.
bool ios32_image_file_imports(const char* path, const char* prefix);

// How many stand-ins the binary is eligible for, by the lists the build reads:
// what an image built of it now would carry, which the launcher holds against
// the count an image it has carries. UINT32_MAX for a file that does not parse.
uint32_t ios32_image_substitution_count_for(const uint8_t* macho, size_t len);

// FNV-1a over a function's bytes: standinCodeHash.
uint64_t ios32_image_code_hash(const uint8_t* code, size_t len);

#ifdef __cplusplus
}  // extern "C"
#endif
