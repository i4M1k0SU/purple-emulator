// What a build makes of a binary's code, as values and not as a file.
//
// buildImage walks a binary's code, lowers what the walk found and lays the
// result out in a file. The record of the lowering wants the first two
// without the third: the code map as the walk left it, the records, and the
// pc map that says where each sits, a part at a time. `m32run --lower-diff
// frozen-image` is what asks. The walk and the lowering are
// rust/crates/ios32-lower's.
#pragma once

#include <cstdint>
#include <string>
#include <utility>
#include <vector>

#include "ios32/ir.h"
#include "macho.h"

namespace ios32 {
namespace lower {

// Every span of __TEXT the lowering will accept as code, sorted. Not __text
// alone: a C++ static constructor of this era goes in __TEXT,__StaticInit.
// What the layout of an image asks, of the same sections the code map walks.
std::vector<std::pair<uint32_t, uint32_t>> codeRanges(const MachO& mo);

// What the walk found, as counts. Everything else it knows is a bitmap.
struct CodeStats {
    uint32_t instructions = 0;          // addresses recorded as code
    uint32_t verified = 0;       // of those, reached by following control flow
    uint32_t code_bytes = 0;     // bytes covered before the sweep
    uint32_t unverified = 0;     // reached only by the linear sweep
    uint32_t undefined = 0;      // reached, but no encoding
    uint32_t it_blocks = 0;
    uint32_t mode_conflicts = 0;
    uint32_t jump_tables = 0;
    uint32_t unresolved_tables = 0;
    uint32_t absent_tables = 0;
    uint32_t literal_words = 0;
};

struct LoweredCode {
    // False for a binary with no __TEXT,__text: nothing below is filled.
    bool has_text = false;
    // The code map: the span the pc map covers, a bit an address for "is an
    // instruction", "is Thumb", "is four bytes long" and "was found by the
    // sweep alone", as words of 64, and what the walk counted.
    uint32_t lo = 0, hi = 0;
    std::vector<uint64_t> code_bits, thumb_bits, size4_bits, unverified_bits;
    CodeStats stats;
    // The records in address order, and the index of each address's record.
    std::vector<Record> code;
    std::vector<uint32_t> pcmap;
};

}  // namespace lower

// The code map and the records ios32_image_build would make of `macho`, for
// m32run's lowering differential (core/src/lower/macho.cpp, which only m32run
// links). False with a reason in `err` for a binary it would refuse.
bool lowerCodeOf(const uint8_t* macho, size_t n, lower::LoweredCode* out, std::string* err);

}  // namespace ios32
