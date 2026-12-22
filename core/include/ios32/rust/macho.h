// The Rust core's C ABI: the Mach-O reader (rust/crates/ios32-macho).
//
// Not what the image build includes: core/src/lower/macho.h is, and
// lower::MachO comes here for every binary it reads.
//
// A binary is opened once and asked afterwards. The handle borrows the bytes
// it was opened on, and the view and every table it gives back are its own
// until it is freed: none is freed by itself, and none outlives the handle or
// the bytes. A view or a table is made the first time it is asked for, and
// asking again gives the same one. A handle may be asked from several threads
// at once; it is freed by one, after the others are done with it.
#pragma once

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// Bytes that are not NUL-terminated and need not be text: a name out of the
// file, or a sentence. `ptr` may be null where `len` is zero.
typedef struct Ios32MachoBytes {
    const uint8_t* ptr;
    size_t len;
} Ios32MachoBytes;

// What a view or a table says of itself in `status`. A refusal has its
// sentence in `error`, the same bytes the C++ reader threw in a LowerError.
// A guarded refusal is one the C++ reader did not make: an input it answered
// by running out of memory or of stack -- a universal binary inside its own
// slice, a repeat count of 2^63, an export trie with a loop in it -- which no
// linker wrote.
enum {
    IOS32_MACHO_OK = 0,
    IOS32_MACHO_REFUSED = 1,
    IOS32_MACHO_GUARDED = 2,
};

typedef struct Ios32MachoSegment {
    Ios32MachoBytes segname;
    uint32_t vmaddr, vmsize, fileoff, filesize;
    uint32_t maxprot, initprot, flags;
} Ios32MachoSegment;

typedef struct Ios32MachoSection {
    Ios32MachoBytes sectname;
    Ios32MachoBytes segname;
    uint32_t addr, size, offset, align;
    uint32_t flags, reserved1, reserved2;
} Ios32MachoSection;

typedef struct Ios32MachoSymbol {
    Ios32MachoBytes name;
    uint32_t value;
    uint16_t n_desc;
    uint8_t n_type, n_sect;
} Ios32MachoSymbol;

typedef struct Ios32MachoDice {
    uint32_t offset;  // file offset
    uint16_t length;
    uint16_t kind;
} Ios32MachoDice;

// Where the function starts came from, in `function_starts_source`:
// IOS32_MACHO_STARTS_FUNCTION_STARTS alone, or any of the other three added
// together, or none of them.
enum {
    IOS32_MACHO_STARTS_SYMTAB = 1,
    IOS32_MACHO_STARTS_OBJC = 2,
    IOS32_MACHO_STARTS_LOCAL_POINTERS = 4,
    IOS32_MACHO_STARTS_FUNCTION_STARTS = 8,
};

// Every field of lower::MachO, by its name there. Where `status` is not
// IOS32_MACHO_OK the binary was refused, `error` says why, and every list is
// empty.
typedef struct Ios32MachoView {
    uint32_t status;
    Ios32MachoBytes error;
    // The thin slice, inside the bytes the handle was opened on.
    Ios32MachoBytes data;
    const Ios32MachoBytes* fat_archs;
    size_t fat_arch_count;
    Ios32MachoBytes slice_note;
    uint32_t cputype, cpusubtype, filetype;
    uint32_t ncmds, sizeofcmds, flags;
    const Ios32MachoSegment* segments;
    size_t segment_count;
    const Ios32MachoSection* sections;
    size_t section_count;
    const Ios32MachoBytes* dylibs;
    size_t dylib_count;
    Ios32MachoBytes install_name;
    const Ios32MachoSymbol* symbols;
    size_t symbol_count;
    const uint32_t* indirect_symbols;
    size_t indirect_symbol_count;
    const uint32_t* function_starts;
    size_t function_start_count;
    // In the order they were found; an address may be there twice.
    const uint32_t* thumb_functions;
    size_t thumb_function_count;
    uint32_t function_starts_source;
    Ios32MachoBytes objc_seed_note;
    const Ios32MachoBytes* objc_unreadable_classes;
    size_t objc_unreadable_class_count;
    const Ios32MachoDice* dice;
    size_t dice_count;
    uint8_t uuid[16];
    bool has_uuid;
    uint32_t entry;
    Ios32MachoBytes min_os;
    Ios32MachoBytes sdk;
    bool has_symtab;
    uint32_t symtab[4];
    bool has_dysymtab;
    uint32_t dysymtab[18];
    bool has_dyld_info;
    uint32_t dyld_info[10];
    uint32_t func_starts_cmd[2];
    uint32_t dice_cmd[2];
    bool has_dice_cmd;
    bool has_encryption;
    uint32_t cryptid;
} Ios32MachoView;

typedef struct Ios32MachoRebase {
    uint32_t address;
    uint32_t type;
} Ios32MachoRebase;

typedef struct Ios32MachoRebases {
    uint32_t status;
    Ios32MachoBytes error;
    const Ios32MachoRebase* items;
    size_t count;
} Ios32MachoRebases;

typedef struct Ios32MachoExport {
    Ios32MachoBytes name;
    uint32_t address;
} Ios32MachoExport;

typedef struct Ios32MachoExports {
    uint32_t status;
    Ios32MachoBytes error;
    const Ios32MachoExport* items;
    size_t count;
} Ios32MachoExports;

typedef struct Ios32MachoBind {
    Ios32MachoBytes symbol;
    int64_t addend;
    uint32_t address;
    int32_t library_ordinal;
    uint32_t type;
    uint32_t flags;
    uint32_t definition;
    bool lazy, weak, defined_here;
} Ios32MachoBind;

typedef struct Ios32MachoBinds {
    uint32_t status;
    Ios32MachoBytes error;
    const Ios32MachoBind* items;
    size_t count;
} Ios32MachoBinds;

typedef struct Ios32MachoCount {
    uint32_t status;
    Ios32MachoBytes error;
    uint32_t count;
} Ios32MachoCount;

// An opened binary.
typedef struct Ios32Macho Ios32Macho;

// Reads a thin Mach-O, or the best usable slice of a universal one: armv7s
// before armv7 before armv6, passing over a slice that cannot be read or is
// still encrypted. Never null: a binary that is refused gives a handle whose
// view says why. `data` stays mapped and unwritten until the handle is freed.
Ios32Macho* ios32_macho_open(const uint8_t* data, size_t len);

// Whether the binary was read: its status, and in `error`, where that is not
// null, the refusal. What the view says in its first two fields, without the
// view being made: for a caller that wants one of the tables and no field.
uint32_t ios32_macho_refusal(const Ios32Macho* macho, Ios32MachoBytes* error);

// Every field the reader read.
const Ios32MachoView* ios32_macho_view(const Ios32Macho* macho);

// [(address, type)] from the rebase opcode stream.
const Ios32MachoRebases* ios32_macho_rebases(const Ios32Macho* macho);

// [(symbol, address)] the image publishes -- its export trie, or its symbol
// table where it predates the trie -- sorted by name and then address.
const Ios32MachoExports* ios32_macho_exports(const Ios32Macho* macho);

// All binds: regular, weak, then lazy; or the indirect symbols and then the
// external relocations of an image that predates the opcode streams.
const Ios32MachoBinds* ios32_macho_binds(const Ios32Macho* macho);

// How many external relocations of a prebound image point at a symbol it
// defines itself and read differently as dyld reads them than as the slot
// whole. Zero for an image that is not prebound.
const Ios32MachoCount* ios32_macho_prebinding_fixes(const Ios32Macho* macho);

// Ends a handle and everything it gave back. Null is allowed.
void ios32_macho_free(Ios32Macho* macho);

#ifdef __cplusplus
}  // extern "C"
#endif
