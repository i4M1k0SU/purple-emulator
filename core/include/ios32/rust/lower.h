// The Rust core's C ABI: the lowering (rust/crates/ios32-lower).
//
// The lowering moved to Rust a slice at a time, and the door for each slice
// is declared here.
// What moved is the reading of capstone, the lowering of every
// instruction -- the integer set, the scalar floating point and NEON -- and
// a binary's code as an image holds it: the code map, the records and the pc
// map, of a binary the Rust Mach-O reader opened. The Rust
// does not decode ARM any more than the C++ did: it calls the capstone the executable already
// links, through a binding written by hand (src/capstone.rs), and reads
// capstone's structures at offsets it wrote down. What it wrote down is
// IOS32_CAPSTONE_LAYOUT in core/src/lower/capstone_abi.h, held there to
// capstone's headers; here are the calls that hold the library to that list.
//
// capstone itself is not in the library. libios32_core.a leaves cs_* undefined
// and whatever links it resolves them -- m32run and the app link the
// libcapstone.a the Makefile builds from third_party/capstone for their SDK
// (build/third_party/), as they did for the C++ lowering -- so a process has
// one decoder.
#pragma once

#include <stddef.h>
#include <stdint.h>

#include "macho.h"

#ifdef __cplusplus
extern "C" {
#endif

// How many entries IOS32_CAPSTONE_LAYOUT (core/src/lower/capstone_abi.h) has,
// as the library was built: the numbers of capstone's its binding relies on.
size_t ios32_lower_layout_count(void);
// The number at `at` as the library has it, and its name: as much of it as
// `cap` has room for goes to `name`, and its whole length to `*name_len`.
// Zero and no name past the end. Either pointer may be null.
uint32_t ios32_lower_layout(size_t at, uint8_t* name, size_t cap, size_t* name_len);

// cs_version() as the library's binding calls it: (major << 8) | minor. The
// patch level is not something capstone answers.
uint32_t ios32_lower_capstone_version(void);
// What the Rust says to a capstone of this version when a decoder is opened:
// zero if it would open one, or the length of its refusal, of which as much
// as fits is written to `why`.
size_t ios32_lower_capstone_refusal(int32_t major, int32_t minor, uint8_t* why, size_t cap);

// One operand as the binding read it, written out flat. The numbers are
// capstone's: `kind` is cs_arm_op::type, `word` the first word of the value
// (reg, imm and memory.base are one place), `shift_kind` and `shift_value` are
// shift.type and shift.value. index, scale and disp are a memory operand's and
// zero for any other; fp_bits is a floating-point operand's double and zero
// for any other.
typedef struct Ios32LowerOperand {
    uint32_t kind;
    int32_t word;
    int32_t index, scale, disp;
    uint32_t shift_kind, shift_value;
    uint32_t subtracted;
    uint64_t fp_bits;
} Ios32LowerOperand;

// One instruction as the binding read it. The two texts are the fields' bytes
// up to the terminator, with zeros after; `has_detail` is zero for capstone's
// filler at an encoding with no name, and everything after it then is zero.
typedef struct Ios32LowerDecoded {
    uint32_t id;
    uint32_t size;
    uint64_t address;
    uint32_t has_detail;
    uint32_t cc;
    uint32_t update_flags, writeback;
    uint32_t op_count;
    uint32_t mnemonic_len, op_str_len;
    uint32_t reserved;
    uint8_t mnemonic[32];
    uint8_t op_str[160];
    Ios32LowerOperand ops[36];
} Ios32LowerDecoded;

#define IOS32_LOWER_DECODE_REFUSED SIZE_MAX

// `len` bytes decoded as the code at `address` in one cs_disasm session by the
// Rust binding, and what it read of each instruction: up to `max` of them.
// `filler` turns CS_OPT_SKIPDATA on. How many were written, or
// IOS32_LOWER_DECODE_REFUSED if the binding would not open a decoder. This is
// for `m32run --lower-format` and `--lower-diff decode`, which fill the same
// structure from the cs_insn the C++ gets and compare.
size_t ios32_lower_decode(const uint8_t* bytes, size_t len, uint64_t address, uint32_t thumb,
                          uint32_t filler, Ios32LowerDecoded* out, size_t max);

// ---- the lowering itself ----

// One lowered record: ios32::Record of ios32/ir.h. Only ever pointed at here.
typedef struct Ios32Record Ios32Record;

// `len` bytes decoded as the code at `address` in one
// session, by a capstone handle the call opens and closes, and up to `max`
// instructions lowered into `out`, stopping at the first encoding capstone
// cannot name: every instruction is a record, of the form it names or of not
// being taken. How many records were written; zero if no decoder opens.
size_t ios32_lower_run(const uint8_t* bytes, size_t len, uint32_t address, uint32_t thumb,
                       Ios32Record* out, size_t max);
// The same with fault `mutate` committed (see ios32_lower_mutation): what
// `m32run --lower-diff --mutate` runs, to show the record catches it.
size_t ios32_lower_run_checked(const uint8_t* bytes, size_t len, uint32_t address, uint32_t thumb,
                               uint32_t mutate, Ios32Record* out, size_t max);

// ---- the code map ----

// Where a build has got to: `stage` is a stable short label ("disassembling"),
// not NUL-terminated and not to be kept, and `done` runs 0..1 within it. Must
// not throw.
typedef void (*Ios32LowerProgress)(void* ctx, const uint8_t* stage, size_t stage_len, float done);

// What became of a build of a binary's code.
enum {
    IOS32_LOWER_CODE_OK = 0,
    IOS32_LOWER_CODE_REFUSED = 1,       // `error` says why, in the C++ build's words
    IOS32_LOWER_CODE_OUT_OF_MEMORY = 2, // a table the binary asks for could not be had
};

// What the walk counted: lower::CodeStats, field for field.
typedef struct Ios32LowerStats {
    uint32_t instructions, verified, code_bytes, unverified, undefined, it_blocks, mode_conflicts,
        jump_tables, unresolved_tables, absent_tables, literal_words;
} Ios32LowerStats;

// A bitmap: a bit an address from the map's `lo`, sixty-four a word.
typedef struct Ios32LowerWords {
    const uint64_t* words;
    size_t count;
} Ios32LowerWords;

// What a build of a binary's code says. Everything after `error` is zero for
// code not made.
typedef struct Ios32LowerCodeView {
    uint32_t status;
    Ios32MachoBytes error;
    // The code map: the span the pc map covers, its four bitmaps and what the
    // walk counted.
    uint32_t lo, hi;
    Ios32LowerWords code, thumb, size4, unverified;
    Ios32LowerStats stats;
    // The record of every address the map recorded, in address order, and the
    // index of each halfword's record from `lo` (0xFFFFFFFF for none).
    const Ios32Record* records;
    size_t record_count;
    const uint32_t* pcmap;
    size_t pcmap_count;
} Ios32LowerCodeView;

typedef struct Ios32LowerCode Ios32LowerCode;

// The code of the binary behind `macho` (ios32_macho_open's) as an image holds
// it, made in Rust in one call: the code map -- the walk from every seed, the
// sweep of what it did not reach, what each counted -- the record of every
// address it recorded, and the pc map. `progress`, where it is not null, is
// told how far the build has got, with `ctx`. Never null.
Ios32LowerCode* ios32_lower_code(const Ios32Macho* macho, Ios32LowerProgress progress, void* ctx);
// The same with fault `mutate` committed (see ios32_lower_mutation).
Ios32LowerCode* ios32_lower_code_checked(const Ios32Macho* macho, uint32_t mutate,
                                         Ios32LowerProgress progress, void* ctx);
// What a build says; lives as long as the code.
const Ios32LowerCodeView* ios32_lower_code_view(const Ios32LowerCode* code);
void ios32_lower_code_free(Ios32LowerCode* code);

// Has every lowering of the process -- ios32_lower_run, ios32_lower_code,
// ios32_image_build -- commit fault `mutate`, or none with zero: what
// `m32run --lower-diff --mutate` asks.
void ios32_lower_set_mutation(uint32_t mutate);

// The name of fault `number`, from 1, as --mutate takes it: its length, and as
// much of it as fits in `name`. Zero past the last.
size_t ios32_lower_mutation(uint32_t number, uint8_t* name, size_t cap);

#ifdef __cplusplus
}  // extern "C"
#endif
