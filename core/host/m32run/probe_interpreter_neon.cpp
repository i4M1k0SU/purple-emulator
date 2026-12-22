// Part of core/host/m32run.cpp: --interpreter-diff neon, and the NEON half of gen's
// encoder. After probe_interpreter_diff.cpp, whose namespace this goes on in.
//
// What the interpreter answers for every NEON instruction the lowering takes,
// over lane values chosen rather than drawn, as the vfp mode does it for the
// scalar floating point and for the same reason: the float lanes answer a NaN
// by the host instruction the compiler chose and the order it gave the
// operands, and the integer lanes answer a saturation, a rounding and a shift
// past the lane's width by arithmetic nobody would write twice the same way.
// Each instruction is assembled here in ARM and in Thumb, put through the
// lowering as an image's is, and run; the record tests/neon_oracle.txt keeps is
// the C++ interpreter's digests, written down while it and the Rust agreed
// case by case, and the Rust is held to it.
namespace interpreter_diff {

// The encodings, as ARM words. Every vector register is named by its D number:
// a Q operand by the number of its low half, which is how a record names it.
namespace neonasm {

inline uint32_t vd(uint32_t r) { return ((r >> 4) << 22) | ((r & 15) << 12); }
inline uint32_t vn(uint32_t r) { return ((r >> 4) << 7) | ((r & 15) << 16); }
inline uint32_t vm(uint32_t r) { return ((r >> 4) << 5) | (r & 15); }
inline uint32_t qbit(bool quad) { return quad ? 0x40u : 0u; }

// Three registers of the same length.
inline uint32_t same3(uint32_t u, uint32_t size, uint32_t a, uint32_t b, bool quad, uint32_t d, uint32_t n,
                      uint32_t m) {
    return 0xF2000000u | (u << 24) | (size << 20) | vn(n) | vd(d) | (a << 8) | qbit(quad) | (b << 4) | vm(m);
}
// Three registers of different lengths: the widening, the half-widened and the narrowing forms.
inline uint32_t diff3(uint32_t u, uint32_t size, uint32_t a, uint32_t d, uint32_t n, uint32_t m) {
    return 0xF2800000u | (u << 24) | (size << 20) | vn(n) | vd(d) | (a << 8) | vm(m);
}
// Two registers and one lane of a third. `uq` is U for the widening forms and
// Q for the others; a 16-bit lane is of d0-d7 and a 32-bit one of d0-d15.
inline uint32_t scalar2(uint32_t uq, uint32_t size, uint32_t a, uint32_t d, uint32_t n, uint32_t m,
                        uint32_t index) {
    const uint32_t field = size == 1 ? ((index >> 1) << 5) | ((index & 1) << 3) | (m & 7) : (index << 5) | (m & 15);
    return 0xF2800040u | (uq << 24) | (size << 20) | vn(n) | vd(d) | (a << 8) | field;
}
// Two registers and a shift. `imm7` is L:imm6, which holds the lane's width
// and the amount together; `bit6` is Q, or what tells two narrowing forms apart.
inline uint32_t shift2(uint32_t u, uint32_t a, uint32_t imm7, uint32_t bit6, uint32_t d, uint32_t m) {
    return 0xF2800010u | (u << 24) | ((imm7 & 0x3F) << 16) | vd(d) | (a << 8) | ((imm7 >> 6) << 7) | (bit6 << 6) |
           vm(m);
}
// L:imm6 for a shift right by `shift` of lanes of 8 << size bits, and left.
inline uint32_t right7(uint32_t size, uint32_t shift) {
    return size == 3 ? 0x40u | ((64 - shift) & 0x3F) : (16u << size) - shift;
}
inline uint32_t left7(uint32_t size, uint32_t shift) { return size == 3 ? 0x40u | shift : (8u << size) + shift; }
// Two registers, miscellaneous: `b` is bits 10 to 6.
inline uint32_t misc2(uint32_t size, uint32_t a, uint32_t b, uint32_t d, uint32_t m) {
    return 0xF3B00000u | (size << 18) | (a << 16) | vd(d) | (b << 6) | vm(m);
}
// One register and a modified immediate.
inline uint32_t imm1(uint32_t cmode, uint32_t op, bool quad, uint32_t d, uint32_t imm8) {
    return 0xF2800010u | ((imm8 >> 7) << 24) | (((imm8 >> 4) & 7) << 16) | vd(d) | (cmode << 8) | qbit(quad) |
           (op << 5) | (imm8 & 15);
}
inline uint32_t ext(bool quad, uint32_t d, uint32_t n, uint32_t m, uint32_t imm4) {
    return 0xF2B00000u | vn(n) | vd(d) | (imm4 << 8) | qbit(quad) | vm(m);
}
inline uint32_t tbl(bool extend, uint32_t len, uint32_t d, uint32_t n, uint32_t m) {
    return 0xF3B00800u | vn(n) | vd(d) | ((len - 1) << 8) | (extend ? 0x40u : 0u) | vm(m);
}
inline uint32_t dupLane(uint32_t size, bool quad, uint32_t d, uint32_t m, uint32_t index) {
    const uint32_t imm4 = (index << (size + 1)) | (1u << size);
    return 0xF3B00C00u | (imm4 << 16) | vd(d) | qbit(quad) | vm(m);
}
// The three that are coprocessor instructions, with a condition of their own.
inline uint32_t dupCore(uint32_t c, uint32_t size, bool quad, uint32_t d, uint32_t rt) {
    const uint32_t b = size == 0, e = size == 1;
    return (c << 28) | 0x0E800B10u | (b << 22) | (quad ? 1u << 21 : 0u) | ((d & 15) << 16) | (rt << 12) |
           ((d >> 4) << 7) | (e << 5);
}
// opc1:opc2 for one lane of a D register.
inline uint32_t laneBits(uint32_t size, uint32_t index) {
    const uint32_t four = size == 0 ? 8 | index : size == 1 ? (index << 1) | 1 : index << 2;
    return ((four >> 2) << 21) | ((four & 3) << 5);
}
inline uint32_t coreToLane(uint32_t c, uint32_t size, uint32_t d, uint32_t index, uint32_t rt) {
    return (c << 28) | 0x0E000B10u | laneBits(size, index) | ((d & 15) << 16) | (rt << 12) | ((d >> 4) << 7);
}
inline uint32_t laneToCore(uint32_t c, uint32_t size, bool is_unsigned, uint32_t rt, uint32_t n, uint32_t index) {
    return (c << 28) | 0x0E100B10u | (is_unsigned ? 1u << 23 : 0u) | laneBits(size, index) | ((n & 15) << 16) |
           (rt << 12) | ((n >> 4) << 7);
}
// Whole registers to and from memory: `type` is how many and how interleaved.
// `rm` is 15 for no writeback, 13 for the base moved past what was
// transferred, and any other register for the base moved by it.
inline uint32_t memoryMulti(bool load, uint32_t type, uint32_t size, uint32_t align, uint32_t d, uint32_t rn,
                         uint32_t rm) {
    return 0xF4000000u | (load ? 1u << 21 : 0u) | (rn << 16) | vd(d) | (type << 8) | (size << 6) | (align << 4) | rm;
}
// One lane of each of `count` registers.
inline uint32_t memoryLane(bool load, uint32_t count, uint32_t size, uint32_t index_align, uint32_t d, uint32_t rn,
                        uint32_t rm) {
    return 0xF4800000u | (load ? 1u << 21 : 0u) | (rn << 16) | vd(d) | (size << 10) | ((count - 1) << 8) |
           (index_align << 4) | rm;
}
// One structure loaded and broadcast.
inline uint32_t memoryDup(uint32_t count, uint32_t size, uint32_t t, uint32_t a, uint32_t d, uint32_t rn,
                       uint32_t rm) {
    return 0xF4A00C00u | (rn << 16) | vd(d) | ((count - 1) << 8) | (size << 6) | (t << 5) | (a << 4) | rm;
}

// The Thumb encoding of an ARM word, as one word with the first halfword high:
// the data-processing forms move U down four bits under 0xEF, the memory forms
// are 0xF9 for 0xF4, and the coprocessor forms are the same word, unconditional.
inline uint32_t thumb(uint32_t arm) {
    if ((arm >> 25) == 0x79) return 0xEF000000u | (((arm >> 24) & 1) << 28) | (arm & 0x00FFFFFFu);
    if ((arm >> 24) == 0xF4) return 0xF9000000u | (arm & 0x00FFFFFFu);
    return 0xE0000000u | (arm & 0x0FFFFFFFu);
}

// Which of the whole-register memory forms are instructions: the alignment a
// form may claim depends on how many registers it moves.
inline bool memoryMultiValid(uint32_t type, uint32_t size, uint32_t align) {
    switch (type) {
        case 7: case 6: return align < 2;
        case 10: return align != 3;
        case 2: return true;
        case 8: case 9: return size != 3 && align != 3;
        case 3: return size != 3;
        case 4: case 5: return size != 3 && align < 2;
        case 0: case 1: return size != 3;
        default: return false;
    }
}
inline uint32_t memoryMultiRegs(uint32_t type) {
    switch (type) {
        case 7: return 1;
        case 10: case 8: return 2;
        case 6: case 4: return 3;
        case 9: return 3;  // two, every other register
        case 5: return 5;  // three, every other register
        case 1: return 7;  // four, every other register
        default: return 4;
    }
}
// The same for one lane: which index_align values are instructions, and
// whether the registers are every other one.
inline bool memoryLaneValid(uint32_t count, uint32_t size, uint32_t ia, bool* every_other) {
    *every_other = size == 1 ? (ia & 2) : size == 2 ? (ia & 4) : false;
    switch (count) {
        case 1:
            *every_other = false;
            return size == 0 ? !(ia & 1) : size == 1 ? !(ia & 2) : !(ia & 4) && ((ia & 3) == 0 || (ia & 3) == 3);
        case 2: return size == 2 ? !(ia & 2) : true;
        case 3: return size == 2 ? !(ia & 3) : !(ia & 1);
        default: return size == 2 ? (ia & 3) != 3 : true;
    }
}
inline bool memoryDupValid(uint32_t count, uint32_t size, uint32_t a) {
    switch (count) {
        case 1: return size != 3 && !(size == 0 && a);
        case 2: return size != 3;
        case 3: return size != 3 && !a;
        default: return !(size == 3 && !a);
    }
}

}  // namespace neonasm

namespace neoncases {

using vfpcases::kAt;
using vfpcases::kSingles;
using vfpcases::kSinglesThree;
using vfpcases::kWindow;

// Lanes, as bits: the two ends of each range signed and unsigned and what is
// next to them, the values a narrowing clamps and the ones it lets through,
// alternating bits, and a few that are nothing in particular.
constexpr uint64_t kBytes[] = {
    0x00, 0x01, 0x02, 0x7F, 0x80, 0x81, 0xFE, 0xFF, 0x55, 0xAA, 0x40, 0xC0, 0x08, 0xF8, 0x3C, 0x07,
};
constexpr uint64_t kHalves[] = {
    0x0000, 0x0001, 0x0002, 0x7FFF, 0x8000, 0x8001, 0xFFFE, 0xFFFF, 0x5555, 0xAAAA,
    0x007F, 0x0080, 0x00FF, 0x0100, 0xFF80, 0xFF7F,  // either side of a byte's ends
    0x4000, 0xC000, 0x1234, 0x0008,
};
constexpr uint64_t kWords[] = {
    0x00000000, 0x00000001, 0x00000002, 0x7FFFFFFF, 0x80000000, 0x80000001, 0xFFFFFFFE, 0xFFFFFFFF,
    0x55555555, 0xAAAAAAAA,
    0x00007FFF, 0x00008000, 0x0000FFFF, 0x00010000, 0xFFFF8000, 0xFFFF7FFF,  // either side of a halfword's ends
    0x40000000, 0xC0000000, 0x12345678, 0x00000020,
};
constexpr uint64_t kDoubleWords[] = {
    0x0000000000000000ull, 0x0000000000000001ull, 0x0000000000000002ull, 0x7FFFFFFFFFFFFFFFull,
    0x8000000000000000ull, 0x8000000000000001ull, 0xFFFFFFFFFFFFFFFEull, 0xFFFFFFFFFFFFFFFFull,
    0x5555555555555555ull, 0xAAAAAAAAAAAAAAAAull,
    0x000000007FFFFFFFull, 0x0000000080000000ull, 0x00000000FFFFFFFFull, 0x0000000100000000ull,
    0xFFFFFFFF80000000ull, 0xFFFFFFFF7FFFFFFFull,  // either side of a word's ends
    0x4000000000000000ull, 0xC000000000000000ull, 0x123456789ABCDEF0ull, 0x0000000000000040ull,
};
// What a shift by register reads of each lane, its low byte as a signed
// count: nought, either side of each lane's width in both directions, and the
// ends of the byte.
constexpr int8_t kCounts[] = {
    0, 1, 2, 7, 8, 9, 15, 16, 17, 31, 32, 33, 63, 64, 65, 127,
    -1, -2, -7, -8, -9, -15, -16, -17, -31, -32, -33, -63, -64, -65, -127, -128,
};
// Indices into a table of one to four registers: inside each length, at its
// end and past it.
constexpr uint64_t kIndices[] = {0, 1, 7, 8, 9, 15, 16, 17, 23, 24, 25, 31, 32, 33, 63, 64, 127, 128, 255};

enum Tab : uint8_t {
    T_NONE,
    T_INT,    // the lane's own table above
    T_FLT,    // vfpcases::kSingles, every pair of which is run
    T_FLT3,   // vfpcases::kSinglesThree, every triple
    T_CNT,    // shift counts, under noise
    T_CVT,    // vfpcases::kIntegers: what a conversion to a float rounds
    T_EST,    // singles for the estimates: every exponent's kind and a spread of mantissas
    T_IDX,    // table indices
    T_HALF,   // half-precision floats
    T_MODE,   // vfpcases::Run::kModeSingles: the groups of FPSCR's mode, every pair
    T_MODE3,  // vfpcases::Run::kModeSinglesThree, every triple
};

constexpr uint64_t kHalfFloats[] = {
    0x0000, 0x8000, 0x3C00, 0xBE00, 0x7C00, 0xFC00, 0x7BFF, 0x0001, 0x8001, 0x03FF, 0x0400,
    0x7E00, 0x7E01, 0xFE55, 0x7D00, 0x7C01, 0xFD55, 0x3555, 0x4248,
};

const std::vector<uint64_t>& estimates() {
    static const std::vector<uint64_t> table = [] {
        std::vector<uint64_t> t(std::begin(kSingles), std::end(kSingles));
        // An exponent of each parity next to each end and in the middle, and
        // mantissas across the nine bits the estimate reads and just under
        // each step of them.
        for (uint32_t exp : {1u, 2u, 3u, 125u, 126u, 127u, 128u, 129u, 251u, 252u, 253u, 254u})
            for (uint32_t frac : {0x000000u, 0x007FFFu, 0x008000u, 0x100000u, 0x3FFFFFu, 0x400000u, 0x5A5A5Au,
                                  0x7F8000u, 0x7FFFFFu})
                for (uint32_t sign : {0u, 0x80000000u}) t.push_back(sign | (exp << 23) | frac);
        return t;
    }();
    return table;
}

struct Values {
    const uint64_t* at;
    size_t n;
};

// One operand of a case: which register, the lanes it is filled as, how many
// bytes of it, and from which table.
struct Role {
    int reg = -1;
    uint8_t size = 0;
    uint8_t bytes = 8;
    uint8_t tab = T_NONE;
};

// One instruction and what its cases put where: `n` and `m` the sources, `d`
// the destination where the instruction reads it.
struct Form {
    uint32_t word = 0;
    std::string group;  // after the opcode's name
    Role n, m, d;
    // The destination, as its D number and its width, for what a case is called.
    uint8_t to = 0, to_bytes = 8;
    std::string note;
    bool diagonal = false;  // one case a value and not one a pair: the shared-register variants
};

// How the registers of a form are related, which is what it has variants in.
enum Shape : uint8_t {
    SAME,    // every operand the destination's width, D and then Q
    D_ONLY,  // the same, with no Q form
    Q_ONLY,
    LONG,    // a Q destination from D sources
    WIDE,    // a Q destination from a Q and a D
    NARROW,  // a D destination from Q sources
};

inline std::string dt(char kind, uint32_t size) {
    char b[16];
    if (kind) snprintf(b, sizeof b, ".%c%u", kind, 8u << size);
    else snprintf(b, sizeof b, ".%u", 8u << size);
    return b;
}

struct Builder {
    std::vector<Form> out;
    // While set, a form of two registers whose destination is a source too is
    // given one case a value: the shifts that accumulate have every pair at
    // the ends of their range of amounts and a value each in between.
    bool thin = false;
    // What a form's cases are called besides their operands: the amount, the offset.
    std::string note;

    // A form of three registers. `enc` assembles it from whether it is the Q
    // form and the three registers; the lane sizes are each operand's own.
    template <typename Enc>
    void three(const std::string& group, Shape shape, Enc enc, uint8_t lane_n, uint8_t lane_m, uint8_t lane_d,
               uint8_t tab_n, uint8_t tab_m, uint8_t tab_d) {
        struct Regs {
            uint8_t d, n, m;
        };
        // The first of each is the plain case; the rest share registers: the
        // destination one source or the other, the sources each other, all
        // one -- and for the forms whose destination is wider or narrower
        // than a source, the destination the pair a source lives in or one
        // half of a source.
        static const Regs kSameD[] = {{5, 3, 17}, {3, 3, 17}, {17, 3, 17}, {5, 3, 3}, {3, 3, 3}};
        static const Regs kSameQ[] = {{8, 2, 18}, {2, 2, 18}, {18, 2, 18}, {8, 2, 2}, {2, 2, 2}};
        static const Regs kLong[] = {{8, 3, 17}, {16, 16, 17}, {16, 17, 16}, {8, 3, 3}, {2, 3, 3}};
        static const Regs kWide[] = {{8, 2, 17}, {16, 16, 17}, {8, 8, 3}, {16, 2, 16}, {16, 16, 16}};
        static const Regs kNarrow[] = {{5, 2, 18}, {2, 2, 18}, {19, 2, 18}, {5, 2, 2}, {3, 2, 2}};
        for (int quad = 0; quad < 2; ++quad) {
            if (quad ? shape == D_ONLY : shape == Q_ONLY) continue;
            if (quad && shape != SAME && shape != Q_ONLY) continue;
            const Regs* regs = shape == LONG ? kLong : shape == WIDE ? kWide : shape == NARROW ? kNarrow
                               : quad ? kSameQ : kSameD;
            const uint8_t whole = (shape == SAME || shape == Q_ONLY) && quad ? 16 : 8;
            const uint8_t bn = shape == LONG ? 8 : shape == WIDE || shape == NARROW ? 16 : whole;
            const uint8_t bm = shape == LONG || shape == WIDE ? 8 : shape == NARROW ? 16 : whole;
            const uint8_t bd = shape == LONG || shape == WIDE ? 16 : shape == NARROW ? 8 : whole;
            for (int v = 0; v < 5; ++v) {
                const Regs& r = regs[v];
                Form f;
                f.word = enc(quad != 0, r.d, r.n, r.m);
                f.group = group;
                f.diagonal = v != 0;
                f.to = r.d;
                f.to_bytes = bd;
                f.note = note;
                f.n = {r.n, lane_n, bn, tab_n};
                f.m = {r.m, lane_m, bm, tab_m};
                if (tab_d) f.d = {r.d, lane_d, bd, tab_d};
                out.push_back(f);
            }
        }
    }

    // The same for an instruction of two registers.
    template <typename Enc>
    void two(const std::string& group, Shape shape, Enc enc, uint8_t lane_m, uint8_t lane_d, uint8_t tab_m,
             uint8_t tab_d) {
        struct Regs {
            uint8_t d, m;
        };
        static const Regs kSameD[] = {{5, 17}, {17, 17}};
        static const Regs kSameQ[] = {{8, 18}, {18, 18}};
        static const Regs kLong[] = {{8, 17}, {16, 16}, {16, 17}};
        static const Regs kNarrow[] = {{5, 18}, {18, 18}, {19, 18}};
        for (int quad = 0; quad < 2; ++quad) {
            if (quad ? shape == D_ONLY : shape == Q_ONLY) continue;
            if (quad && shape != SAME && shape != Q_ONLY) continue;
            const Regs* regs = shape == LONG ? kLong : shape == NARROW ? kNarrow : quad ? kSameQ : kSameD;
            const int variants = shape == LONG || shape == NARROW ? 3 : 2;
            const uint8_t whole = (shape == SAME || shape == Q_ONLY) && quad ? 16 : 8;
            const uint8_t bm = shape == LONG ? 8 : shape == NARROW ? 16 : whole;
            const uint8_t bd = shape == LONG ? 16 : shape == NARROW ? 8 : whole;
            for (int v = 0; v < variants; ++v) {
                const Regs& r = regs[v];
                Form f;
                f.word = enc(quad != 0, r.d, r.m);
                f.group = group;
                f.diagonal = v != 0 || (thin && tab_d);
                f.to = r.d;
                f.to_bytes = bd;
                f.note = note;
                f.m = {r.m, lane_m, bm, tab_m};
                if (tab_d) f.d = {r.d, lane_d, bd, tab_d};
                out.push_back(f);
            }
        }
    }

    // Two registers and one lane of a third, at each index: the third is
    // filled whole, so that the wrong lane of it is a different number.
    template <typename Enc>
    void scalar(const std::string& group, Shape shape, Enc enc, uint8_t size, uint8_t tab_n, uint8_t tab_m,
                uint8_t tab_d) {
        const uint8_t wide = size + 1;
        for (int quad = 0; quad < 2; ++quad) {
            if (quad && shape != SAME) continue;
            const uint8_t whole = quad ? 16 : 8;
            const uint8_t m = size == 1 ? 6 : 11;
            for (uint32_t index = 0; index < (size == 1 ? 4u : 2u); ++index) {
                // And once with the lane's register the destination's and the first source's own.
                for (int shared = 0; shared < 2; ++shared) {
                    const uint8_t d = shared ? (shape == LONG ? (m & ~1) : m & (quad ? ~1 : ~0)) : quad || shape == LONG ? 8 : 5;
                    const uint8_t n = shared ? (shape == LONG ? m : d) : quad ? 2 : 3;
                    Form f;
                    f.word = enc(quad != 0, d, n, m, index);
                    f.group = group + " by scalar";
                    f.diagonal = shared != 0;
                    f.to = d;
                    f.note = " lane " + std::to_string(index);
                    f.to_bytes = shape == LONG ? 16 : whole;
                    f.n = {n, size, shape == LONG ? uint8_t(8) : whole, tab_n};
                    f.m = {m, size, 8, tab_m};
                    if (tab_d) f.d = {d, shape == LONG ? wide : size, shape == LONG ? uint8_t(16) : whole, tab_d};
                    out.push_back(f);
                }
            }
        }
    }

    void all() {
        using namespace neonasm;
        // ---- add, subtract, multiply and the two that accumulate ----
        for (uint32_t s = 0; s < 4; ++s) {
            three("" + dt('i', s), SAME, [=](bool q, uint32_t d, uint32_t n, uint32_t m) { return same3(0, s, 8, 0, q, d, n, m); },
                  s, s, s, T_INT, T_INT, T_NONE);  // VADD
            three("" + dt('i', s), SAME, [=](bool q, uint32_t d, uint32_t n, uint32_t m) { return same3(1, s, 8, 0, q, d, n, m); },
                  s, s, s, T_INT, T_INT, T_NONE);  // VSUB
        }
        for (uint32_t s = 0; s < 3; ++s) {
            three(dt('i', s), SAME, [=](bool q, uint32_t d, uint32_t n, uint32_t m) { return same3(0, s, 9, 1, q, d, n, m); },
                  s, s, s, T_INT, T_INT, T_NONE);  // VMUL
            for (uint32_t u = 0; u < 2; ++u)  // VMLA, VMLS
                three(dt('i', s), SAME, [=](bool q, uint32_t d, uint32_t n, uint32_t m) { return same3(u, s, 9, 0, q, d, n, m); },
                      s, s, s, T_INT, T_INT, T_INT);
        }
        // The float forms: every pair of the singles, and for the four that
        // accumulate every triple of the nineteen.
        three(".f32", SAME, [](bool q, uint32_t d, uint32_t n, uint32_t m) { return same3(0, 0, 13, 0, q, d, n, m); },
              2, 2, 2, T_FLT, T_FLT, T_NONE);  // VADD
        three(".f32", SAME, [](bool q, uint32_t d, uint32_t n, uint32_t m) { return same3(0, 2, 13, 0, q, d, n, m); },
              2, 2, 2, T_FLT, T_FLT, T_NONE);  // VSUB
        three(".f32", SAME, [](bool q, uint32_t d, uint32_t n, uint32_t m) { return same3(1, 0, 13, 1, q, d, n, m); },
              2, 2, 2, T_FLT, T_FLT, T_NONE);  // VMUL
        for (uint32_t s : {0u, 2u}) {
            three(".f32", SAME, [=](bool q, uint32_t d, uint32_t n, uint32_t m) { return same3(0, s, 13, 1, q, d, n, m); },
                  2, 2, 2, T_FLT3, T_FLT3, T_FLT3);  // VMLA, VMLS
            three(".f32", SAME, [=](bool q, uint32_t d, uint32_t n, uint32_t m) { return same3(0, s, 12, 1, q, d, n, m); },
                  2, 2, 2, T_FLT3, T_FLT3, T_FLT3);  // VFMA, VFMS
        }
        // By one lane: 16- and 32-bit integers and singles.
        for (uint32_t a : {8u, 0u, 4u}) {  // VMUL, VMLA, VMLS
            for (uint32_t s : {1u, 2u})
                scalar(dt('i', s), SAME,
                       [=](bool q, uint32_t d, uint32_t n, uint32_t m, uint32_t i) { return scalar2(q, s, a, d, n, m, i); },
                       s, T_INT, T_INT, a == 8 ? T_NONE : T_INT);
            scalar(".f32", SAME,
                   [=](bool q, uint32_t d, uint32_t n, uint32_t m, uint32_t i) { return scalar2(q, 2, a | 1, d, n, m, i); },
                   2, a == 8 ? T_FLT : T_FLT3, a == 8 ? T_FLT : T_FLT3, a == 8 ? T_NONE : T_FLT3);
        }

        // ---- bits: no lanes, so the widest ones stand for all ----
        for (uint32_t s = 0; s < 4; ++s)  // VAND VBIC VORR VORN
            three("", SAME, [=](bool q, uint32_t d, uint32_t n, uint32_t m) { return same3(0, s, 1, 1, q, d, n, m); },
                  3, 3, 3, T_INT, T_INT, T_NONE);
        three("", SAME, [](bool q, uint32_t d, uint32_t n, uint32_t m) { return same3(1, 0, 1, 1, q, d, n, m); },
              3, 3, 3, T_INT, T_INT, T_NONE);  // VEOR
        for (uint32_t s = 1; s < 4; ++s)  // VBSL VBIT VBIF: the destination is a source
            three("", SAME, [=](bool q, uint32_t d, uint32_t n, uint32_t m) { return same3(1, s, 1, 1, q, d, n, m); },
                  3, 3, 3, T_INT, T_INT, T_INT);
        // VORR of a register with itself is the move, and VMVN.
        two("", SAME, [](bool q, uint32_t d, uint32_t m) { return same3(0, 2, 1, 1, q, d, m, m); }, 3, 3, T_INT, T_NONE);
        two("", SAME, [](bool q, uint32_t d, uint32_t m) { return misc2(0, 0, 0x16 | (q ? 1 : 0), d, m); }, 3, 3, T_INT, T_NONE);
        two("", SAME, [](bool q, uint32_t d, uint32_t m) { return misc2(0, 2, q ? 1 : 0, d, m); }, 3, 3, T_INT, T_INT);  // VSWP
        for (uint32_t s : {1u, 2u})  // VORR and VBIC with an immediate
            for (uint32_t op = 0; op < 2; ++op)
                for (uint32_t cmode : s == 1 ? std::initializer_list<uint32_t>{9, 11}
                                             : std::initializer_list<uint32_t>{1, 3, 5, 7})
                    for (uint32_t imm8 : {0x01u, 0x80u, 0xA5u, 0xFFu})
                        for (int quad = 0; quad < 2; ++quad) {
                            Form f;
                            f.word = imm1(cmode, op, quad, quad ? 8 : 5, imm8);
                            f.group = dt('i', s);
                            f.d = {quad ? 8 : 5, uint8_t(s), uint8_t(quad ? 16 : 8), T_INT};
                            f.to = quad ? 8 : 5;
                            f.to_bytes = quad ? 16 : 8;
                            out.push_back(f);
                        }

        // ---- the signed and unsigned families ----
        for (uint32_t u = 0; u < 2; ++u) {
            const char k = u ? 'u' : 's';
            for (uint32_t s = 0; s < 4; ++s) {
                for (uint32_t a : {0u, 2u})  // VQADD, VQSUB
                    three(dt(k, s), SAME, [=](bool q, uint32_t d, uint32_t n, uint32_t m) { return same3(u, s, a, 1, q, d, n, m); },
                          s, s, s, T_INT, T_INT, T_NONE);
                // The shifts by a register: the value is the second operand
                // as assembled and the counts the first. VSHL, VRSHL, VQSHL.
                for (uint32_t ab : {0x40u, 0x50u, 0x41u})
                    three(dt(k, s), SAME,
                          [=](bool q, uint32_t d, uint32_t n, uint32_t m) { return same3(u, s, ab >> 4, ab & 1, q, d, m, n); },
                          s, s, s, T_INT, T_CNT, T_NONE);
            }
            for (uint32_t s = 0; s < 3; ++s) {
                // VHADD VRHADD VHSUB, VMAX VMIN, VABD VABA, VCGT VCGE
                for (uint32_t ab : {0x00u, 0x10u, 0x20u, 0x60u, 0x61u, 0x70u, 0x30u, 0x31u})
                    three(dt(k, s), SAME,
                          [=](bool q, uint32_t d, uint32_t n, uint32_t m) { return same3(u, s, ab >> 4, ab & 1, q, d, n, m); },
                          s, s, s, T_INT, T_INT, T_NONE);
                three(dt(k, s), SAME, [=](bool q, uint32_t d, uint32_t n, uint32_t m) { return same3(u, s, 7, 1, q, d, n, m); },
                      s, s, s, T_INT, T_INT, T_INT);  // VABA
                for (uint32_t b = 0; b < 2; ++b)  // VPMAX, VPMIN
                    three(dt(k, s), D_ONLY, [=](bool q, uint32_t d, uint32_t n, uint32_t m) { return same3(u, s, 10, b, q, d, n, m); },
                          s, s, s, T_INT, T_INT, T_NONE);
                // The widening ones: VADDL VSUBL VABDL VMULL, and VABAL VMLAL VMLSL into the wide destination.
                for (uint32_t a : {0u, 2u, 7u, 12u})
                    three(dt(k, s), LONG, [=](bool, uint32_t d, uint32_t n, uint32_t m) { return diff3(u, s, a, d, n, m); },
                          s, s, s + 1, T_INT, T_INT, T_NONE);
                for (uint32_t a : {5u, 8u, 10u})
                    three(dt(k, s), LONG, [=](bool, uint32_t d, uint32_t n, uint32_t m) { return diff3(u, s, a, d, n, m); },
                          s, s, s + 1, T_INT, T_INT, T_INT);
                for (uint32_t a : {1u, 3u})  // VADDW, VSUBW
                    three(dt(k, s), WIDE, [=](bool, uint32_t d, uint32_t n, uint32_t m) { return diff3(u, s, a, d, n, m); },
                          s + 1, s, s + 1, T_INT, T_INT, T_NONE);
                // VPADDL, and VPADAL into the destination.
                two(dt(k, s), SAME, [=](bool q, uint32_t d, uint32_t m) { return misc2(s, 0, 0x08 | (u << 1) | (q ? 1 : 0), d, m); },
                    s, s + 1, T_INT, T_NONE);
                two(dt(k, s), SAME, [=](bool q, uint32_t d, uint32_t m) { return misc2(s, 0, 0x18 | (u << 1) | (q ? 1 : 0), d, m); },
                    s, s + 1, T_INT, T_INT);
                // VMOVL.
                two(dt(k, s), LONG, [=](bool, uint32_t d, uint32_t m) { return shift2(u, 10, 8u << s, 0, d, m); },
                    s, s + 1, T_INT, T_NONE);
                // VQMOVN, and for a signed source VQMOVUN: `s` is the destination's lane.
                two(dt(k, s + 1) + " to " + dt(k, s).substr(1), NARROW,
                    [=](bool, uint32_t d, uint32_t m) { return misc2(s, 2, 0x0A | u, d, m); }, s + 1, s, T_INT, T_NONE);
                if (!u)
                    two(dt('s', s + 1) + " to " + dt('u', s).substr(1), NARROW,
                        [=](bool, uint32_t d, uint32_t m) { return misc2(s, 2, 0x09, d, m); }, s + 1, s, T_INT, T_NONE);
            }
            for (uint32_t s : {1u, 2u})  // the widening multiplies by one lane
                for (uint32_t a : {10u, 2u, 6u})
                    scalar(dt(k, s), LONG,
                           [=](bool, uint32_t d, uint32_t n, uint32_t m, uint32_t i) { return scalar2(u, s, a, d, n, m, i); },
                           s, T_INT, T_INT, a == 10 ? T_NONE : T_INT);
        }
        for (uint32_t s = 0; s < 3; ++s) {
            // VTST, VCEQ, VPADD: no sign to read.
            three(dt(0, s), SAME, [=](bool q, uint32_t d, uint32_t n, uint32_t m) { return same3(0, s, 8, 1, q, d, n, m); },
                  s, s, s, T_INT, T_INT, T_NONE);
            three(dt('i', s), SAME, [=](bool q, uint32_t d, uint32_t n, uint32_t m) { return same3(1, s, 8, 1, q, d, n, m); },
                  s, s, s, T_INT, T_INT, T_NONE);
            three(dt('i', s), D_ONLY, [=](bool q, uint32_t d, uint32_t n, uint32_t m) { return same3(0, s, 11, 1, q, d, n, m); },
                  s, s, s, T_INT, T_INT, T_NONE);
            // The compares with nought: VCGT VCGE VCEQ VCLE VCLT; then VABS and VNEG.
            for (uint32_t op = 0; op < 5; ++op)
                two(dt(op == 2 ? 'i' : 's', s) + " with nought", SAME,
                    [=](bool q, uint32_t d, uint32_t m) { return misc2(s, 1, (op << 1) | (q ? 1 : 0), d, m); }, s, s, T_INT, T_NONE);
            for (uint32_t op : {6u, 7u})
                two(dt('s', s), SAME, [=](bool q, uint32_t d, uint32_t m) { return misc2(s, 1, (op << 1) | (q ? 1 : 0), d, m); },
                    s, s, T_INT, T_NONE);
            // VCLS VCLZ, VQABS VQNEG.
            for (uint32_t b : {0x10u, 0x12u, 0x1Cu, 0x1Eu})
                two(dt(b == 0x12 ? 'i' : 's', s), SAME, [=](bool q, uint32_t d, uint32_t m) { return misc2(s, 0, b | (q ? 1 : 0), d, m); },
                    s, s, T_INT, T_NONE);
            // VMOVN, and VSHLL by the lane's whole width.
            two(dt('i', s + 1), NARROW, [=](bool, uint32_t d, uint32_t m) { return misc2(s, 2, 0x08, d, m); }, s + 1, s, T_INT, T_NONE);
            two(dt('i', s) + " by the width", LONG, [=](bool, uint32_t d, uint32_t m) { return misc2(s, 2, 0x0C, d, m); },
                s, s + 1, T_INT, T_NONE);
            // VADDHN VRADDHN VSUBHN VRSUBHN: the high half of a wide sum.
            for (uint32_t ua : {0x04u, 0x14u, 0x06u, 0x16u})
                three(dt('i', s + 1), NARROW,
                      [=](bool, uint32_t d, uint32_t n, uint32_t m) { return diff3(ua >> 4, s, ua & 15, d, n, m); },
                      s + 1, s + 1, s, T_INT, T_INT, T_NONE);
            // VUZP VZIP VTRN: both registers written. A D register of two words has only the transpose.
            for (uint32_t b : {4u, 6u, 2u})
                two(dt(0, s), s == 2 && b != 2 ? Q_ONLY : SAME,
                    [=](bool q, uint32_t d, uint32_t m) { return misc2(s, 2, b | (q ? 1 : 0), d, m); }, s, s, T_INT, T_INT);
            // VREV64, VREV32, VREV16 over every lane narrower than the container.
            for (uint32_t c = s + 1; c <= 3; ++c)
                two(std::to_string(8u << c) + dt(0, s), SAME,
                    [=](bool q, uint32_t d, uint32_t m) { return misc2(s, 0, ((3 - c) << 1) | (q ? 1 : 0), d, m); }, s, s, T_INT, T_NONE);
        }
        two(".8", SAME, [](bool q, uint32_t d, uint32_t m) { return misc2(0, 0, 0x14 | (q ? 1 : 0), d, m); }, 0, 0, T_INT, T_NONE);  // VCNT
        // The saturating doubling multiplies, signed, 16 and 32 bits.
        for (uint32_t s : {1u, 2u}) {
            for (uint32_t u = 0; u < 2; ++u) {  // VQDMULH, VQRDMULH
                three(dt('s', s), SAME, [=](bool q, uint32_t d, uint32_t n, uint32_t m) { return same3(u, s, 11, 0, q, d, n, m); },
                      s, s, s, T_INT, T_INT, T_NONE);
                scalar(dt('s', s), SAME,
                       [=](bool q, uint32_t d, uint32_t n, uint32_t m, uint32_t i) { return scalar2(q, s, 12 | u, d, n, m, i); },
                       s, T_INT, T_INT, T_NONE);
            }
            three(dt('s', s), LONG, [=](bool, uint32_t d, uint32_t n, uint32_t m) { return diff3(0, s, 13, d, n, m); },
                  s, s, s + 1, T_INT, T_INT, T_NONE);  // VQDMULL
            scalar(dt('s', s), LONG, [=](bool, uint32_t d, uint32_t n, uint32_t m, uint32_t i) { return scalar2(0, s, 11, d, n, m, i); },
                   s, T_INT, T_INT, T_NONE);
            for (uint32_t a : {9u, 11u}) {  // VQDMLAL, VQDMLSL
                three(dt('s', s), LONG, [=](bool, uint32_t d, uint32_t n, uint32_t m) { return diff3(0, s, a, d, n, m); },
                      s, s, s + 1, T_INT, T_INT, T_INT);
                scalar(dt('s', s), LONG,
                       [=](bool, uint32_t d, uint32_t n, uint32_t m, uint32_t i) { return scalar2(0, s, a == 9 ? 3 : 7, d, n, m, i); },
                       s, T_INT, T_INT, T_INT);
            }
        }

        // ---- the float lanes that are not sums ----
        for (uint32_t s : {0u, 2u}) {
            // VMAX VMIN, VPMAX VPMIN, VRECPS VRSQRTS
            three(".f32", SAME, [=](bool q, uint32_t d, uint32_t n, uint32_t m) { return same3(0, s, 15, 0, q, d, n, m); },
                  2, 2, 2, T_FLT, T_FLT, T_NONE);
            three(".f32", D_ONLY, [=](bool q, uint32_t d, uint32_t n, uint32_t m) { return same3(1, s, 15, 0, q, d, n, m); },
                  2, 2, 2, T_FLT, T_FLT, T_NONE);
            three(".f32", SAME, [=](bool q, uint32_t d, uint32_t n, uint32_t m) { return same3(0, s, 15, 1, q, d, n, m); },
                  2, 2, 2, T_FLT, T_FLT, T_NONE);
        }
        three(".f32", D_ONLY, [](bool q, uint32_t d, uint32_t n, uint32_t m) { return same3(1, 0, 13, 0, q, d, n, m); },
              2, 2, 2, T_FLT, T_FLT, T_NONE);  // VPADD
        three(".f32", SAME, [](bool q, uint32_t d, uint32_t n, uint32_t m) { return same3(1, 2, 13, 0, q, d, n, m); },
              2, 2, 2, T_FLT, T_FLT, T_NONE);  // VABD
        // VCEQ VCGE VCGT, and each of the five with nought.
        for (uint32_t us : {0x00u, 0x10u, 0x12u})
            three(".f32", SAME, [=](bool q, uint32_t d, uint32_t n, uint32_t m) { return same3(us >> 4, us & 3, 14, 0, q, d, n, m); },
                  2, 2, 2, T_FLT, T_FLT, T_NONE);
        for (uint32_t op = 0; op < 5; ++op)
            two(".f32 with nought", SAME,
                [=](bool q, uint32_t d, uint32_t m) { return misc2(2, 1, 0x10 | (op << 1) | (q ? 1 : 0), d, m); }, 2, 2, T_FLT, T_NONE);
        for (uint32_t op : {6u, 7u})  // VABS, VNEG
            two(".f32", SAME, [=](bool q, uint32_t d, uint32_t m) { return misc2(2, 1, 0x10 | (op << 1) | (q ? 1 : 0), d, m); },
                2, 2, T_FLT, T_NONE);
        for (uint32_t r = 0; r < 2; ++r)  // VRECPE, VRSQRTE
            two(".f32", SAME, [=](bool q, uint32_t d, uint32_t m) { return misc2(2, 3, 0x14 | (r << 1) | (q ? 1 : 0), d, m); },
                2, 2, T_EST, T_NONE);
        // Between singles and integers, each way and each signedness; with a
        // number of fraction bits; and between halves and singles.
        static const char* const kCvt[] = {" s32 to f32", " u32 to f32", " f32 to s32", " f32 to u32"};
        for (uint32_t op = 0; op < 4; ++op)
            two(kCvt[op], SAME, [=](bool q, uint32_t d, uint32_t m) { return misc2(2, 3, 0x18 | (op << 1) | (q ? 1 : 0), d, m); },
                2, 2, op < 2 ? T_CVT : T_FLT, T_NONE);
        for (uint32_t to_fixed = 0; to_fixed < 2; ++to_fixed)
            for (uint32_t u = 0; u < 2; ++u)
                for (uint32_t frac : {1u, 2u, 8u, 15u, 16u, 24u, 31u, 32u}) {
                    note = " with " + std::to_string(frac) + " fraction bits";
                    two(std::string(to_fixed ? (u ? " f32 to u32" : " f32 to s32") : (u ? " u32 to f32" : " s32 to f32")),
                        SAME,
                        [=](bool q, uint32_t d, uint32_t m) { return shift2(u, 14 | to_fixed, 64 - frac, q, d, m); }, 2, 2,
                        to_fixed ? T_FLT : T_CVT, T_NONE);
                }
        note.clear();
        two(" f16 to f32", LONG, [](bool, uint32_t d, uint32_t m) { return misc2(1, 2, 0x1C, d, m); }, 1, 2, T_HALF, T_NONE);
        two(" f32 to f16", NARROW, [](bool, uint32_t d, uint32_t m) { return misc2(1, 2, 0x18, d, m); }, 2, 1, T_FLT, T_NONE);

        // ---- shifts by an immediate: every amount the encoding has ----
        for (uint32_t s = 0; s < 4; ++s) {
            const uint32_t width = 8u << s;
            for (uint32_t u = 0; u < 2; ++u) {
                const char k = u ? 'u' : 's';
                for (uint32_t shift = 1; shift <= width; ++shift) {
                    thin = shift != 1 && shift != width;
                    note = " by " + std::to_string(shift);
                    // VSHR VRSHR, VSRA VRSRA
                    for (uint32_t a : {0u, 2u, 1u, 3u})
                        two(dt(k, s), SAME, [=](bool q, uint32_t d, uint32_t m) { return shift2(u, a, right7(s, shift), q, d, m); },
                            s, s, T_INT, a & 1 ? T_INT : T_NONE);
                    if (s == 3) continue;
                    // The narrowing ones, whose amount is at most the destination's width:
                    // VQSHRN VQRSHRN, and from a signed source VQSHRUN VQRSHRUN.
                    for (uint32_t b = 0; b < 2; ++b) {
                        two(dt(k, s + 1) + " to " + dt(k, s).substr(1), NARROW,
                            [=](bool, uint32_t d, uint32_t m) { return shift2(u, 9, right7(s, shift), b, d, m); }, s + 1, s, T_INT, T_NONE);
                        if (!u)
                            two(dt('s', s + 1) + " to " + dt('u', s).substr(1), NARROW,
                                [=](bool, uint32_t d, uint32_t m) { return shift2(1, 8, right7(s, shift), b, d, m); }, s + 1, s, T_INT,
                                T_NONE);
                    }
                }
                for (uint32_t shift = 0; shift < width; ++shift) {
                    note = " by " + std::to_string(shift);
                    // VQSHL, and from a signed source VQSHLU.
                    two(dt(k, s), SAME, [=](bool q, uint32_t d, uint32_t m) { return shift2(u, 7, left7(s, shift), q, d, m); },
                        s, s, T_INT, T_NONE);
                    if (!u)
                        two(dt('s', s) + " to " + dt('u', s).substr(1), SAME,
                            [=](bool q, uint32_t d, uint32_t m) { return shift2(1, 6, left7(s, shift), q, d, m); }, s, s, T_INT, T_NONE);
                    // VSHLL by less than the width.
                    if (s < 3 && shift)
                        two(dt(k, s), LONG, [=](bool, uint32_t d, uint32_t m) { return shift2(u, 10, left7(s, shift), 0, d, m); },
                            s, s + 1, T_INT, T_NONE);
                }
            }
            for (uint32_t shift = 0; shift < width; ++shift) {
                thin = shift != 0 && shift != width - 1;
                note = " by " + std::to_string(shift);
                // VSHL, and VSLI into the destination.
                two(dt('i', s), SAME, [=](bool q, uint32_t d, uint32_t m) { return shift2(0, 5, left7(s, shift), q, d, m); },
                    s, s, T_INT, T_NONE);
                two(dt(0, s), SAME, [=](bool q, uint32_t d, uint32_t m) { return shift2(1, 5, left7(s, shift), q, d, m); },
                    s, s, T_INT, T_INT);
            }
            for (uint32_t shift = 1; shift <= width; ++shift) {
                thin = shift != 1 && shift != width;
                note = " by " + std::to_string(shift);
                two(dt(0, s), SAME, [=](bool q, uint32_t d, uint32_t m) { return shift2(1, 4, right7(s, shift), q, d, m); },
                    s, s, T_INT, T_INT);  // VSRI
                if (s == 3) continue;
                for (uint32_t b = 0; b < 2; ++b)  // VSHRN, VRSHRN
                    two(dt('i', s + 1), NARROW, [=](bool, uint32_t d, uint32_t m) { return shift2(0, 8, right7(s, shift), b, d, m); },
                        s + 1, s, T_INT, T_NONE);
            }
        }

        thin = false;
        note.clear();

        // ---- VEXT at every offset ----
        for (uint32_t imm = 0; imm < 16; ++imm) {
            note = " from byte " + std::to_string(imm);
            three(".8", imm < 8 ? SAME : Q_ONLY, [=](bool q, uint32_t d, uint32_t n, uint32_t m) { return ext(q, d, n, m, imm); },
                  0, 0, 0, T_INT, T_INT, T_NONE);
        }
        // ---- VDUP of one lane, each lane of each size ----
        for (uint32_t s = 0; s < 3; ++s)
            for (uint32_t index = 0; index < (8u >> s); ++index) {
                note = " lane " + std::to_string(index);
                two(dt(0, s), SAME, [=](bool q, uint32_t d, uint32_t m) { return dupLane(s, q, d, m, index); }, s, s, T_INT, T_NONE);
            }
        note.clear();
    }
};

const std::vector<Form>& forms() {
    static const std::vector<Form> all = [] {
        Builder b;
        b.all();
        return b.out;
    }();
    return all;
}

struct Run : vfpcases::Run {
    uint64_t thumb_cases = 0, thumb_unlike = 0;

    Run(Engine& engine, const Options& o, const char* l) : vfpcases::Run(engine, o, l) { mode = "neon"; }

    static Values values(const Role& r) {
        switch (r.tab) {
            case T_FLT: return {nullptr, std::size(kSingles)};
            case T_FLT3: return {nullptr, std::size(kSinglesThree)};
            case T_CNT: return {nullptr, std::size(kCounts)};
            case T_CVT: return {nullptr, std::size(vfpcases::kIntegers)};
            case T_EST: return {estimates().data(), estimates().size()};
            case T_IDX: return {kIndices, std::size(kIndices)};
            case T_HALF: return {kHalfFloats, std::size(kHalfFloats)};
            case T_MODE: return {nullptr, std::size(vfpcases::Run::kModeSingles)};
            case T_MODE3: return {nullptr, std::size(vfpcases::Run::kModeSinglesThree)};
            default:
                switch (r.size) {
                    case 0: return {kBytes, std::size(kBytes)};
                    case 1: return {kHalves, std::size(kHalves)};
                    case 2: return {kWords, std::size(kWords)};
                    default: return {kDoubleWords, std::size(kDoubleWords)};
                }
        }
    }
    static uint64_t value(const Role& r, size_t i) {
        const Values v = values(r);
        i %= v.n;
        switch (r.tab) {
            case T_FLT: return kSingles[i];
            case T_FLT3: return kSinglesThree[i];
            case T_CVT: return vfpcases::kIntegers[i];
            case T_MODE: return vfpcases::Run::kModeSingles[i];
            case T_MODE3: return vfpcases::Run::kModeSinglesThree[i];
            // A count is the lane's low byte, and what is above it is not nought.
            case T_CNT: return (mix(0xC0, i) << 8) | static_cast<uint8_t>(kCounts[i]);
            default: return v.at[i];
        }
    }
    // Fills a role's register: lane 0 holds the table's `index`th value and
    // each lane after it the one `stride` further on.
    static void put(CpuState* c, const Role& r, size_t index, size_t stride) {
        if (r.reg < 0) return;
        const uint32_t esize = 1u << r.size;
        uint8_t* base = reinterpret_cast<uint8_t*>(&c->d[r.reg]);
        for (uint32_t lane = 0; lane < r.bytes / esize; ++lane) {
            const uint64_t v = value(r, index + lane * stride);
            memcpy(base + lane * esize, &v, esize);
        }
    }

    // One instruction in ARM and in Thumb. Answers how many of the two the
    // lowering took.
    int lowerBoth(uint32_t word, Record* arm, Record* thumb) {
        int got = 0;
        for (int t = 0; t < 2; ++t) {
            const uint32_t w = t ? neonasm::thumb(word) : word;
            uint8_t bytes[4];
            if (t) {
                const uint16_t h1 = w >> 16, h2 = w & 0xFFFF;
                memcpy(bytes, &h1, 2);
                memcpy(bytes + 2, &h2, 2);
            } else {
                memcpy(bytes, &w, 4);
            }
            memcpy(p.w.memory.host(kAt), bytes, 4);
            Record out[8];
            if (lowerRun(bytes, 4, kAt, t != 0, out, 8) != 1 || out[0].size != 4 || out[0].op == OP_UNSUPPORTED ||
                out[0].op == OP_VFP_TODO || out[0].op == OP_NEON_TODO) {
                ++not_lowered;
                if (getenv("IOS32_INTERPRETER_DIFF_OPS"))
                    printf("  not lowered: %s %08x\n", t ? "thumb" : "arm", w);
                (t ? thumb : arm)->op = OP_UNSUPPORTED;
                continue;
            }
            *(t ? thumb : arm) = out[0];
            ++got;
        }
        // The two are one record but for the flag that says which set it came from.
        if (arm->op != OP_UNSUPPORTED && thumb->op != OP_UNSUPPORTED) {
            Record same = *thumb;
            same.flags &= ~IF_THUMB;
            if (memcmp(&same, arm, sizeof same) != 0 || !(thumb->flags & IF_THUMB)) ++thumb_unlike;
        }
        return got;
    }

    // A record's cases through `one`, the Thumb record on every fifth.
    void both(const Record& arm, const Record& thumb, const std::string& group, const CpuState& from, bool window,
              const char* what, uint64_t nth) {
        if (arm.op != OP_UNSUPPORTED) oneNamed(std::string(irOpName(arm.op)) + group, arm, from, window, what);
        if (thumb.op != OP_UNSUPPORTED && nth % 5 == 0) {
            ++thumb_cases;
            const std::string w = std::string(what) + ", thumb";
            oneNamed(std::string(irOpName(thumb.op)) + group, thumb, from, window, w.c_str());
        }
    }

    static const char* regName(const Role& r, char* b, size_t n) {
        if (r.bytes == 16) snprintf(b, n, "q%d", r.reg / 2);
        else snprintf(b, n, "d%d", r.reg);
        return b;
    }

    // Whether a form's lanes are floats: what NEON makes of them under ARMv7's
    // standard value of FPSCR's mode.
    static bool floats(const Form& f) {
        for (const Role* r : {&f.n, &f.m, &f.d})
            if (r->reg >= 0 && (r->tab == T_FLT || r->tab == T_FLT3 || r->tab == T_EST || r->tab == T_HALF ||
                                r->tab == T_CVT || r->tab == T_MODE || r->tab == T_MODE3))
                return true;
        return false;
    }

    // The FPSCR a float form's cases start from: what an iPhone starts a
    // thread with, which is what a block of the JIT's with NEON's float
    // arithmetic in it is entered under; 0, as every other case, with
    // IOS32_FP_MODE=0. The groups of FPSCR's mode (modes()) say their own.
    uint32_t form_fpscr = UINT32_MAX;

    void form(const Form& f) {
        Record arm, thumb;
        if (!lowerBoth(f.word, &arm, &thumb)) return;
        const uint32_t fpscr = form_fpscr != UINT32_MAX ? form_fpscr : fpMode() && floats(f) ? kFpscrStandard : 0u;
        const Role* roles[3];
        int count = 0;
        // The destination first, so that a source in the same register is what it holds.
        if (f.d.reg >= 0) roles[count++] = &f.d;
        if (f.n.reg >= 0) roles[count++] = &f.n;
        if (f.m.reg >= 0) roles[count++] = &f.m;
        const Role* src[3];
        int sources = 0;
        if (f.n.reg >= 0) src[sources++] = &f.n;
        if (f.m.reg >= 0) src[sources++] = &f.m;
        if (f.d.reg >= 0) src[sources++] = &f.d;
        if (!sources) {
            both(arm, thumb, f.group, start(), false, "no operand", 0);
            return;
        }
        const size_t na = values(*src[0]).n, nb = sources > 1 ? values(*src[1]).n : 1;
        const bool triples = sources == 3 && (src[2]->tab == T_FLT3 || src[2]->tab == T_MODE3);
        const size_t nc = triples ? values(*src[2]).n : 1;
        char what[320], ra[8], rb[8], rc[8];
        uint64_t nth = 0;
        for (size_t a = 0; a < na; ++a)
            for (size_t b = 0; b < nb; ++b)
                for (size_t c3 = 0; c3 < nc; ++c3) {
                    size_t ib = b, ic = c3;
                    if (f.diagonal) {
                        // One case a value: the others follow it round their own tables.
                        if (b || c3) continue;
                        ib = (a * 3 + 1) % nb;
                        ic = (a * 5 + 2) % nc;
                    }
                    size_t idx[3] = {a, ib, triples ? ic : (a * 5 + ib * 3 + 1)};
                    CpuState c = start();
                    c.fpscr = fpscr;
                    for (int k = 0; k < count; ++k) {
                        const Role* r = roles[k];
                        const int which = r == src[0] ? 0 : r == src[1] && sources > 1 ? 1 : 2;
                        // Each operand steps through its table at its own pace
                        // after lane 0, so no two lanes meet the same pairing.
                        put(&c, *r, idx[which], which == 0 ? 1 : which == 1 ? 3 : 5);
                    }
                    int at = snprintf(what, sizeof what, f.to_bytes == 16 ? "q%u: " : "d%u: ",
                                      f.to_bytes == 16 ? f.to / 2u : f.to);
                    static const char* const kNames[] = {"n", "m", "d"};
                    for (int k = 0; k < sources; ++k) {
                        const Role* r = src[k];
                        const char* name = r == &f.n ? kNames[0] : r == &f.m ? kNames[1] : kNames[2];
                        at += snprintf(what + at, sizeof what - at, "%s%s=%s:%llx", k ? " " : "", name,
                                       regName(*r, k == 0 ? ra : k == 1 ? rb : rc, 8),
                                       (unsigned long long)(value(*r, idx[k]) &
                                                            (r->size == 3 ? ~0ull : (1ull << (8u << r->size)) - 1)));
                    }
                    snprintf(what + at, sizeof what - at, "%s", f.note.c_str());
                    both(arm, thumb, f.group, c, false, what, nth++);
                }
    }

    // ---- what has a core register in it, or an immediate and nothing else ----
    void movesAndImmediates() {
        using namespace neonasm;
        char what[96];
        Record arm, thumb;
        uint64_t nth = 0;
        // The move between registers is a record no encoding makes today:
        // capstone spells it VORR of a register with itself and the lowering
        // takes it as that. An image converted when it was spelled VMOV still
        // holds the record, so it is made by hand from the VORR and run.
        for (int quad = 0; quad < 2; ++quad)
            for (uint32_t d : {quad ? 8u : 5u, quad ? 18u : 17u}) {
                const uint32_t m = quad ? 18 : 17;
                if (!lowerBoth(same3(0, 2, 1, 1, quad, d, m, m), &arm, &thumb)) continue;
                for (Record* rec : {&arm, &thumb}) {
                    rec->op = OP_VN_MOV;
                    rec->rn = kNoReg;
                    rec->extra = neonExtra(quad, 3, NK_INT);
                }
                for (size_t a = 0; a < std::size(kDoubleWords); ++a) {
                    CpuState c = start();
                    Role r{static_cast<int>(m), 3, uint8_t(quad ? 16 : 8), T_INT};
                    put(&c, r, a, 7);
                    snprintf(what, sizeof what, "%s%u from %s%u=%llx", quad ? "q" : "d", quad ? d / 2 : d,
                             quad ? "q" : "d", quad ? m / 2 : m, (unsigned long long)c.d[m]);
                    both(arm, thumb, " made by hand", c, false, what, nth++);
                }
            }
        // VMOV and VMVN of an immediate: every way of spreading eight bits
        // the encoding has, over a few bytes.
        for (uint32_t op = 0; op < 2; ++op)
            for (uint32_t cmode = 0; cmode < 16; ++cmode) {
                // An odd cmode below twelve is VORR or VBIC, and the float and
                // 64-bit forms have no VMVN.
                if (cmode < 12 && (cmode & 1)) continue;
                if (op && cmode == 15) continue;
                for (uint32_t imm8 : {0x00u, 0x01u, 0x70u, 0x80u, 0xA5u, 0xFFu})
                    for (int quad = 0; quad < 2; ++quad) {
                        if (!lowerBoth(imm1(cmode, op, quad, quad ? 8 : 5, imm8), &arm, &thumb)) continue;
                        snprintf(what, sizeof what, "%s cmode %u%s imm8=%02x", quad ? "q4" : "d5", cmode,
                                 op ? " inverted" : "", imm8);
                        const std::string group = cmode < 8 ? ".i32" : cmode < 12 ? ".i16" : cmode < 14 ? ".i32 ones"
                                                  : cmode == 14 ? (op ? ".i64" : ".i8") : ".f32";
                        both(arm, thumb, group, start(), false, what, nth++);
                    }
            }
        // VDUP from a core register.
        for (uint32_t s = 0; s < 3; ++s)
            for (int quad = 0; quad < 2; ++quad) {
                if (!lowerBoth(dupCore(14, s, quad, quad ? 18 : 17, 3), &arm, &thumb)) continue;
                for (uint64_t v : kWords) {
                    CpuState c = start();
                    c.r[3] = static_cast<uint32_t>(v);
                    snprintf(what, sizeof what, "%s r3=%08x", quad ? "q9" : "d17", c.r[3]);
                    both(arm, thumb, dt(0, s), c, false, what, nth++);
                }
            }
        // One lane to a core register, extended either way, and a core
        // register into one lane: every lane.
        for (uint32_t s = 0; s < 3; ++s)
            for (uint32_t index = 0; index < (8u >> s); ++index) {
                for (uint32_t u = 0; u < (s == 2 ? 1u : 2u); ++u) {
                    if (!lowerBoth(laneToCore(14, s, u != 0, 3, 17, index), &arm, &thumb)) continue;
                    for (size_t a = 0; a < 6; ++a) {
                        CpuState c = start();
                        Role r{17, uint8_t(s), 8, T_INT};
                        put(&c, r, a * 3, 1);
                        snprintf(what, sizeof what, "d17[%u] of %016llx", index, (unsigned long long)c.d[17]);
                        both(arm, thumb, s == 2 ? std::string(".32") : dt(u ? 'u' : 's', s), c, false, what, nth++);
                    }
                }
                if (!lowerBoth(coreToLane(14, s, 17, index, 3), &arm, &thumb)) continue;
                for (uint64_t v : {0x00000000u, 0xFFFFFFFFu, 0x12345678u, 0x80007F81u}) {
                    CpuState c = start();
                    c.r[3] = static_cast<uint32_t>(v);
                    snprintf(what, sizeof what, "d17[%u] r3=%08x", index, c.r[3]);
                    both(arm, thumb, dt(0, s), c, false, what, nth++);
                }
            }
    }

    // ---- the table lookups: one to four registers of table ----
    void tables() {
        using namespace neonasm;
        char what[128];
        Record arm, thumb;
        uint64_t nth = 0;
        struct Regs {
            uint8_t d, n, m;
        };
        // Apart; the destination the index; the destination inside the table;
        // the index inside the table; and a table that ends at d31.
        static const Regs kRegs[] = {{5, 8, 17}, {17, 8, 17}, {9, 8, 17}, {5, 8, 9}, {5, 28, 3}};
        for (int extend = 0; extend < 2; ++extend)
            for (uint32_t len = 1; len <= 4; ++len)
                for (const Regs& r : kRegs) {
                    if (r.n + len > 32) continue;
                    if (!lowerBoth(tbl(extend, len, r.d, r.n, r.m), &arm, &thumb)) continue;
                    for (size_t a = 0; a < std::size(kIndices); ++a) {
                        CpuState c = start();
                        Role d{r.d, 0, 8, T_INT}, m{r.m, 0, 8, T_IDX};
                        put(&c, d, a, 1);
                        for (uint32_t k = 0; k < len; ++k) c.d[r.n + k] = 0x0706050403020100ull + 0x1010101010101010ull * (k + 1);
                        put(&c, m, a, 5);
                        snprintf(what, sizeof what, "d%u from %u at d%u by d%u=%016llx", r.d, len, r.n, r.m,
                                 (unsigned long long)c.d[r.m]);
                        both(arm, thumb, "", c, false, what, nth++);
                    }
                }
    }

    // ---- loads and stores ----
    // The registers a case starts with: each its own pattern, so that the
    // wrong register stored or the wrong lane is a different byte.
    static CpuState memoryStart(uint32_t rn, uint32_t base) {
        CpuState c = start();
        for (int i = 0; i < 32; ++i)
            c.d[i] = (0x1716151413121110ull + 0x2020202020202020ull * (i & 7)) ^ (static_cast<uint64_t>(i >> 3) << 56);
        c.r[rn] = base;
        c.r[3] = 0x00000024;
        return c;
    }

    void memory() {
        using namespace neonasm;
        char what[160];
        Record arm, thumb;
        uint64_t nth = 0;
        static const uint32_t kBases[] = {kWindow + 96, kWindow + 97, kWindow + 102};
        static const uint32_t kPost[] = {15, 13, 3};
        static const char* const kPostName[] = {"", ", written back", ", moved by r3"};
        // Whole registers, one to four of them, de-interleaved or not, at
        // every size, every alignment the form may claim, and each of the
        // three things the base can do afterwards.
        for (int load = 0; load < 2; ++load)
            for (uint32_t type : {7u, 10u, 6u, 2u, 8u, 9u, 3u, 4u, 5u, 0u, 1u})
                for (uint32_t size = 0; size < 4; ++size)
                    for (uint32_t align = 0; align < 4; ++align) {
                        if (!memoryMultiValid(type, size, align)) continue;
                        for (int post = 0; post < 3; ++post)
                            for (uint32_t first : {0u, 5u, 32 - memoryMultiRegs(type)}) {
                                if (!lowerBoth(memoryMulti(load, type, size, align, first, 6, kPost[post]), &arm, &thumb))
                                    continue;
                                for (uint32_t base : kBases) {
                                    snprintf(what, sizeof what, "type %u%s align %u from d%u at %x%s", type,
                                             dt(0, size).c_str(), align, first, base - kWindow, kPostName[post]);
                                    both(arm, thumb, dt(0, size), memoryStart(6, base), true, what, nth++);
                                }
                            }
                    }
        // One lane of one to four registers.
        for (int load = 0; load < 2; ++load)
            for (uint32_t count = 1; count <= 4; ++count)
                for (uint32_t size = 0; size < 3; ++size)
                    for (uint32_t ia = 0; ia < 16; ++ia) {
                        bool every_other;
                        if (!memoryLaneValid(count, size, ia, &every_other)) continue;
                        for (int post = 0; post < 3; ++post)
                            for (uint32_t first : {0u, 5u, 32 - (every_other ? 2 * count - 1 : count)}) {
                                if (!lowerBoth(memoryLane(load, count, size, ia, first, 6, kPost[post]), &arm, &thumb))
                                    continue;
                                snprintf(what, sizeof what, "%u%s index_align %x from d%u%s", count, dt(0, size).c_str(),
                                         ia, first, kPostName[post]);
                                both(arm, thumb, dt(0, size), memoryStart(6, kBases[ia % 3]), true, what, nth++);
                            }
                    }
        // One structure loaded and broadcast.
        for (uint32_t count = 1; count <= 4; ++count)
            for (uint32_t size = 0; size < 4; ++size)
                for (uint32_t t = 0; t < 2; ++t)
                    for (uint32_t a = 0; a < 2; ++a) {
                        if (!memoryDupValid(count, size, a)) continue;
                        const uint32_t regs = count == 1 ? 1 + t : t ? 2 * count - 1 : count;
                        for (int post = 0; post < 3; ++post)
                            for (uint32_t first : {0u, 5u, 32 - regs}) {
                                if (!lowerBoth(memoryDup(count, size, t, a, first, 6, kPost[post]), &arm, &thumb)) continue;
                                snprintf(what, sizeof what, "%u%s t %u a %u from d%u%s", count, dt(0, size & 2 ? 2 : size).c_str(),
                                         t, a, first, kPostName[post]);
                                both(arm, thumb, dt(0, size == 3 ? 2 : size), memoryStart(6, kBases[(t + a) % 3]), true,
                                     what, nth++);
                            }
                    }
    }

    // ---- FPSCR's mode ----
    //
    // Every float form but the variants that share registers, again from
    // each of the sixteen values of FPSCR's mode -- FZ and DN each set or
    // clear, and the four roundings, in the order vfp's groups of the mode
    // have them -- over the operands those groups have, which include what
    // tools/devprobe/cases/floating_point.m asked an iPhone 5's NEON of: NEON
    // answers under ARMv7's standard value whatever FPSCR says, so each lane is
    // what it is in the group under FPSCR 03000000, and what the device
    // answered. A group is named for its FPSCR, "VN_ADD.f32 under FPSCR
    // 00c00000", and its digest has the flags each case raised. Through blocks
    // the fifteen that are not 03000000 are walked: a block with NEON's float
    // arithmetic in it is not entered under them.
    void modes() {
        flags_digested = true;
        for (uint32_t m = 0; m < 16; ++m) {
            const uint32_t fpscr = ((m & 1) << 24) | (((m >> 1) & 1) << 25) | ((m >> 2) << 22);
            char under[32];
            snprintf(under, sizeof under, " under FPSCR %08x", fpscr);
            form_fpscr = fpscr;
            for (const Form& g : forms()) {
                if (g.diagonal || !floats(g)) continue;
                Form f = g;
                f.group += under;
                for (Role* r : {&f.n, &f.m, &f.d}) {
                    if (r->tab == T_FLT || r->tab == T_EST) r->tab = T_MODE;
                    else if (r->tab == T_FLT3) r->tab = T_MODE3;
                }
                form(f);
            }
        }
        form_fpscr = UINT32_MAX;
        flags_digested = false;
    }

    void all() {
        for (const Form& f : forms()) form(f);
        movesAndImmediates();
        tables();
        memory();
        if (fpMode()) modes();
    }
};

}  // namespace neoncases

// --interpreter-diff neon-edges: the edges of the NEON forms the interpreter
// answers with the host's own instructions and a block takes since unit 7j of
// the plan for the JIT's speed -- the permutes, the rounding halving add, the
// widening and narrowing forms, the rounding and saturating shifts, the
// widening multiplies by a register and by one lane, and two registers' worth
// of structures and one element to and from memory -- over lane values chosen
// for each form's amount: a rounding's half and the numbers either side of
// it, a saturation's two ends either side of where the shift puts them, the
// lane at the top of a register, and a transfer that crosses the page the
// window begins. tests/neon_oracle.txt has these forms over its own tables;
// it is the deleted C++'s record and is not made again, so these cases have
// a record of their own, tests/neon_edges_oracle.txt, which is the Rust
// interpreter's answers as it was before any of those forms was a host
// instruction (b82843b2's, a lane at a time), and made again only where the
// cases change.
namespace neonedges {

using neoncases::dt;
using vfpcases::kWindow;

// A lane's bits at the ends of its range, signed and unsigned, and next to them.
std::vector<uint64_t> ends(uint32_t size) {
    const uint32_t w = 8u << size;
    const uint64_t mask = w == 64 ? ~0ull : (1ull << w) - 1;
    const uint64_t top = 1ull << (w - 1);
    return {0, 1, top - 1, top, top + 1, mask - 1, mask, 0x5555555555555555ull & mask, 0xAAAAAAAAAAAAAAAAull & mask};
}

// A rounding right shift by `k` of lanes of `size`: half a unit and either
// side of it, at nought and at each end, and the ends.
std::vector<uint64_t> halves(uint32_t size, uint32_t k) {
    const uint32_t w = 8u << size;
    const uint64_t mask = w == 64 ? ~0ull : (1ull << w) - 1;
    const uint64_t h = 1ull << (k - 1), top = 1ull << (w - 1);
    std::vector<uint64_t> v = {h, h - 1, h + 1, 3 * h, (0 - h) & mask, (0 - h - 1) & mask, (0 - 3 * h) & mask,
                               (top - h) & mask, (top - 1) & mask, top, (top + h) & mask, mask, (mask - h + 1) & mask};
    return v;
}

// A saturating narrow by `k` of lanes of `size` (the wide lane's): where the
// rounded shift puts each end of the narrow lane, signed and unsigned, and
// the numbers either side of it.
std::vector<uint64_t> clamps(uint32_t size, uint32_t k) {
    const uint32_t w = 8u << size, n = w / 2;
    const uint64_t mask = w == 64 ? ~0ull : (1ull << w) - 1;
    const uint64_t h = k ? 1ull << (k - 1) : 0;
    std::vector<uint64_t> v = halves(size, k ? k : 1);
    const int64_t smax = (int64_t(1) << (n - 1)) - 1, smin = -(int64_t(1) << (n - 1));
    const uint64_t umax = (1ull << n) - 1;
    for (int64_t end : {smax, smin, int64_t(umax), int64_t(0)}) {
        const uint64_t at = uint64_t(end) << k;
        for (uint64_t x : {at - h - 1, at - h, at + h - 1, at + h, at}) v.push_back(x & mask);
    }
    return v;
}

struct Run : neoncases::Run {
    Run(Engine& engine, const Options& o, const char* l) : neoncases::Run(engine, o, l) { mode = "neon-edges"; }

    // A register's lanes from `vals`, lane `i` the value `first + i * step` round them.
    static void fill(CpuState* c, int reg, uint32_t bytes, uint32_t size, const std::vector<uint64_t>& vals,
                     size_t first, size_t step) {
        const uint32_t esize = 1u << size;
        uint8_t* base = reinterpret_cast<uint8_t*>(&c->d[reg]);
        for (uint32_t lane = 0; lane < bytes / esize; ++lane) {
            const uint64_t v = vals[(first + lane * step) % vals.size()];
            memcpy(base + lane * esize, &v, esize);
        }
    }

    // One register in, one out: every value of `vals` in lane 0 of `m`, and
    // the rest of its lanes round the table from there.
    void oneSource(uint32_t word, const std::string& group, int d, int m, uint32_t mbytes, uint32_t msize,
                   const std::vector<uint64_t>& vals, const char* note) {
        Record arm, thumb;
        if (!lowerBoth(word, &arm, &thumb)) return;
        char what[160];
        uint64_t nth = 0;
        for (size_t a = 0; a < vals.size(); ++a) {
            CpuState c = start();
            fill(&c, m, mbytes, msize, vals, a, 3);
            snprintf(what, sizeof what, "d%d from d%d lane 0 %llx%s", d, m, (unsigned long long)vals[a], note);
            both(arm, thumb, group, c, false, what, nth++);
        }
    }

    // Two registers in (and the destination where it is read): every pair of
    // `vals` in lane 0 of `n` and `m`, the destination its own pattern.
    void twoSources(uint32_t word, const std::string& group, int d, int n, int m, uint32_t nbytes, uint32_t nsize,
                    uint32_t mbytes, uint32_t msize, const std::vector<uint64_t>& vals, const char* note) {
        Record arm, thumb;
        if (!lowerBoth(word, &arm, &thumb)) return;
        char what[160];
        uint64_t nth = 0;
        for (size_t a = 0; a < vals.size(); ++a)
            for (size_t b = 0; b < vals.size(); ++b) {
                CpuState c = start();
                fill(&c, n, nbytes, nsize, vals, a, 1);
                fill(&c, m, mbytes, msize, vals, b, 5);
                snprintf(what, sizeof what, "d%d from d%d %llx, d%d %llx%s", d, n, (unsigned long long)vals[a], m,
                         (unsigned long long)vals[b], note);
                both(arm, thumb, group, c, false, what, nth++);
            }
    }

    void arithmetic() {
        using namespace neonasm;
        struct Regs {
            int d, n, m;
        };
        // Apart; the destination the first source and the second; the sources one; all one.
        static const Regs kD[] = {{5, 3, 17}, {3, 3, 17}, {17, 3, 17}, {5, 3, 3}, {3, 3, 3}};
        static const Regs kQ[] = {{8, 2, 18}, {2, 2, 18}, {18, 2, 18}, {8, 2, 2}, {2, 2, 2}};
        for (uint32_t u = 0; u < 2; ++u) {
            const char k = u ? 'u' : 's';
            for (uint32_t s = 0; s < 3; ++s) {
                // VRHADD.
                for (int q = 0; q < 2; ++q)
                    for (const Regs& r : q ? kQ : kD)
                        twoSources(same3(u, s, 1, 0, q, r.d, r.n, r.m), dt(k, s) + (q ? " q" : " d"), r.d, r.n, r.m,
                                   q ? 16 : 8, s, q ? 16 : 8, s, ends(s), "");
                // VADDL into a Q from two D, and the destination the pair a source is in.
                for (const Regs& r : {Regs{8, 3, 17}, Regs{16, 16, 17}, Regs{16, 17, 16}, Regs{2, 3, 3}})
                    twoSources(diff3(u, s, 0, r.d, r.n, r.m), dt(k, s), r.d, r.n, r.m, 8, s, 8, s, ends(s), "");
                // VADDW: a Q and a D into a Q.
                for (const Regs& r : {Regs{8, 2, 17}, Regs{16, 16, 17}, Regs{8, 8, 9}, Regs{16, 2, 16}})
                    twoSources(diff3(u, s, 1, r.d, r.n, r.m), dt(k, s + 1), r.d, r.n, r.m, 16, s + 1, 8, s, ends(s),
                               "");
                // VMULL, VMLAL, VMLSL by a register: into a Q from two D.
                for (uint32_t a : {12u, 8u, 10u})
                    for (const Regs& r : {Regs{8, 3, 17}, Regs{16, 16, 17}, Regs{2, 3, 3}})
                        twoSources(diff3(u, s, a, r.d, r.n, r.m), dt(k, s), r.d, r.n, r.m, 8, s, 8, s, ends(s), "");
            }
            // The same by one lane of a D register, each lane to the top.
            for (uint32_t s : {1u, 2u})
                for (uint32_t a : {10u, 2u, 6u})
                    for (uint32_t index = 0; index < (s == 1 ? 4u : 2u); ++index) {
                        const int m = s == 1 ? 7 : 15;
                        char note[32];
                        snprintf(note, sizeof note, " lane %u", index);
                        twoSources(scalar2(u, s, a, 8, 3, m, index), dt(k, s) + " by scalar", 8, 3, m, 8, s, 8, s,
                                   ends(s), note);
                    }
        }
    }

    void shifts() {
        using namespace neonasm;
        char note[40];
        for (uint32_t s = 0; s < 4; ++s) {
            const uint32_t w = 8u << s;
            for (uint32_t u = 0; u < 2; ++u)
                for (uint32_t shift : {1u, 2u, 6u, w / 2, w - 1, w}) {
                    snprintf(note, sizeof note, " by %u", shift);
                    // VRSHR, D and Q.
                    for (int q = 0; q < 2; ++q)
                        oneSource(shift2(u, 2, right7(s, shift), q, q ? 8 : 5, q ? 18 : 17), dt(u ? 'u' : 's', s) + note,
                                  q ? 8 : 5, q ? 18 : 17, q ? 16 : 8, s, halves(s, shift), note);
                }
            if (s == 3) continue;
            // The narrowing ones: `s` is the destination's lane, and an amount is at most its width.
            for (uint32_t shift : {1u, 2u, 6u, 13u, w / 2, w}) {
                if (shift > w) continue;
                snprintf(note, sizeof note, " by %u", shift);
                // VRSHRN.
                for (int same = 0; same < 2; ++same)
                    oneSource(shift2(0, 8, right7(s, shift), 1, same ? 18 : 5, 18), dt('i', s + 1) + note,
                              same ? 18 : 5, 18, 16, s + 1, halves(s + 1, shift), note);
                // VQRSHRN signed and unsigned, and VQRSHRUN.
                for (uint32_t u = 0; u < 2; ++u)
                    oneSource(shift2(u, 9, right7(s, shift), 1, 5, 18),
                              dt(u ? 'u' : 's', s + 1) + " to " + dt(u ? 'u' : 's', s).substr(1) + note, 5, 18, 16, s + 1,
                              clamps(s + 1, shift), note);
                oneSource(shift2(1, 8, right7(s, shift), 1, 5, 18), dt('s', s + 1) + " to " + dt('u', s).substr(1) + note,
                          5, 18, 16, s + 1, clamps(s + 1, shift), note);
            }
            // VQMOVN and VQMOVUN: the narrow lane's ends.
            for (uint32_t u = 0; u < 2; ++u)
                oneSource(misc2(s, 2, 0x0A | u, 5, 18), dt(u ? 'u' : 's', s + 1) + " to " + dt(u ? 'u' : 's', s).substr(1),
                          5, 18, 16, s + 1, clamps(s + 1, 0), "");
            oneSource(misc2(s, 2, 0x09, 5, 18), dt('s', s + 1) + " to " + dt('u', s).substr(1), 5, 18, 16, s + 1,
                      clamps(s + 1, 0), "");
        }
    }

    // A permute: every byte of both registers says which register and which
    // byte it was, a few ways round.
    void moved(uint32_t word, const std::string& group, int d, int m, uint32_t bytes) {
        Record arm, thumb;
        if (!lowerBoth(word, &arm, &thumb)) return;
        char what[96];
        uint64_t nth = 0;
        for (uint32_t a = 0; a < 4; ++a) {
            CpuState c = start();
            uint8_t* dd = reinterpret_cast<uint8_t*>(&c.d[d]);
            uint8_t* mm = reinterpret_cast<uint8_t*>(&c.d[m]);
            for (uint32_t i = 0; i < bytes; ++i) dd[i] = uint8_t(a * 0x20 + i);
            for (uint32_t i = 0; i < bytes; ++i) mm[i] = uint8_t(0x80 + a * 0x20 + ((i * 5) & 15));
            snprintf(what, sizeof what, "d%d and d%d, way %u", d, m, a);
            both(arm, thumb, group, c, false, what, nth++);
        }
    }

    void permutes() {
        using namespace neonasm;
        struct Regs {
            int d, m;
        };
        for (uint32_t s = 0; s < 3; ++s)
            for (int q = 0; q < 2; ++q) {
                // VUZP, VZIP, VTRN: apart, one register, and the two halves of a pair of D registers.
                for (uint32_t b : {4u, 6u, 2u}) {
                    if (s == 2 && b != 2 && !q) continue;
                    for (const Regs& r : q ? std::initializer_list<Regs>{{8, 18}, {18, 18}}
                                           : std::initializer_list<Regs>{{5, 17}, {17, 17}, {16, 17}})
                        moved(misc2(s, 2, b | (q ? 1 : 0), r.d, r.m), dt(0, s) + (q ? " q" : " d"), r.d, r.m,
                              q ? 16 : 8);
                }
                // VREV64, VREV32, VREV16 over every lane narrower than the container.
                for (uint32_t c = s + 1; c <= 3; ++c)
                    moved(misc2(s, 0, ((3 - c) << 1) | (q ? 1 : 0), q ? 8 : 5, q ? 18 : 17),
                          std::to_string(8u << c) + dt(0, s) + (q ? " q" : " d"), q ? 8 : 5, q ? 18 : 17, q ? 16 : 8);
            }
        // VSWP: apart and one register.
        for (int q = 0; q < 2; ++q)
            for (const Regs& r : q ? std::initializer_list<Regs>{{8, 18}, {18, 18}}
                                   : std::initializer_list<Regs>{{5, 17}, {17, 17}})
                moved(misc2(0, 2, q ? 1 : 0, r.d, r.m), q ? " q" : " d", r.d, r.m, q ? 16 : 8);
    }

    // Structures of two, whole registers, and one element: from inside the
    // window and across the page it begins, the base alone, moved past what
    // was transferred and moved by a register.
    void memory() {
        using namespace neonasm;
        below = 32;
        char what[160];
        Record arm, thumb;
        uint64_t nth = 0;
        static const uint32_t kBases[] = {kWindow + 96, kWindow - 8, kWindow - 3, kWindow - 16};
        static const uint32_t kPost[] = {15, 13, 3};
        static const char* const kPostName[] = {"", ", written back", ", moved by r3"};
        for (int load = 0; load < 2; ++load)
            for (uint32_t type : {8u, 9u, 3u})
                for (uint32_t size = 0; size < 3; ++size)
                    for (int post = 0; post < 3; ++post)
                        for (uint32_t first : {0u, 5u, 28u}) {
                            if (!lowerBoth(memoryMulti(load, type, size, 0, first, 6, kPost[post]), &arm, &thumb)) continue;
                            for (uint32_t base : kBases) {
                                snprintf(what, sizeof what, "type %u%s from d%u at window%+d%s", type, dt(0, size).c_str(),
                                         first, int(base - kWindow), kPostName[post]);
                                both(arm, thumb, dt(0, size) + " type " + std::to_string(type), memoryStart(6, base), true,
                                     what, nth++);
                            }
                        }
        // One element loaded to every lane of one or two registers, and one lane stored, each lane to the top.
        for (uint32_t size = 0; size < 3; ++size) {
            for (uint32_t t = 0; t < 2; ++t)
                for (int post = 0; post < 3; ++post) {
                    if (!lowerBoth(memoryDup(1, size, t, 0, 30, 6, kPost[post]), &arm, &thumb)) continue;
                    for (uint32_t base : kBases) {
                        snprintf(what, sizeof what, "1%s t %u to d30 at window%+d%s", dt(0, size).c_str(), t,
                                 int(base - kWindow), kPostName[post]);
                        both(arm, thumb, dt(0, size), memoryStart(6, base), true, what, nth++);
                    }
                }
            for (uint32_t index = 0; index < (8u >> size); ++index)
                for (int post = 0; post < 3; ++post) {
                    if (!lowerBoth(memoryLane(false, 1, size, index << (size + 1), 31, 6, kPost[post]), &arm, &thumb))
                        continue;
                    for (uint32_t base : kBases) {
                        snprintf(what, sizeof what, "d31[%u]%s at window%+d%s", index, dt(0, size).c_str(),
                                 int(base - kWindow), kPostName[post]);
                        both(arm, thumb, dt(0, size), memoryStart(6, base), true, what, nth++);
                    }
                }
        }
        below = 0;
    }

    void all() {
        arithmetic();
        shifts();
        permutes();
        memory();
    }
};

}  // namespace neonedges

}  // namespace interpreter_diff

// The NEON members of gen's encoder (guest_encoder.cpp), which draw from the
// encodings above.
namespace guestasm {

namespace neonasm = interpreter_diff::neonasm;

// One NEON instruction for gen, as an ARM word: any form the neon mode
// assembles, with registers and amounts drawn. `*cond_ok` says the word is a
// coprocessor form, which has a condition field in ARM.
uint32_t Encoder::neonWord(uint32_t c, bool* has_cond) {
    using namespace neonasm;
    *has_cond = false;
    const bool quad = bit();
    // A Q operand is an even D number.
    auto v = [&](bool q) { return q ? rng.below(16) * 2 : rng.below(32); };
    const uint32_t d = v(quad), n = v(quad), m = v(quad);
    const uint32_t u = bit();
    switch (rng.below(24)) {
        case 0: case 1: case 2: {  // three registers of one length, integer
            static const uint8_t kAB[] = {0x00, 0x01, 0x10, 0x20, 0x21, 0x30, 0x31, 0x40, 0x41, 0x50, 0x60, 0x61,
                                          0x70, 0x71, 0x80, 0x81, 0x90, 0x91, 0xA0, 0xA1, 0xB0, 0xB1};
            const uint32_t ab = kAB[rng.below(sizeof kAB)];
            // Which of them have 64-bit lanes, a Q form and both readings of
            // U: what is left out here is no instruction.
            const bool any_size = ab == 0x01 || ab == 0x21 || ab == 0x40 || ab == 0x41 || ab == 0x50 || ab == 0x80;
            const bool pairwise = ab == 0xA0 || ab == 0xA1 || ab == 0xB1;
            const uint32_t size = ab == 0xB0 ? 1 + rng.below(2) : rng.below(any_size ? 4 : 3);
            const uint32_t signedness = ab == 0x91 || ab == 0xB1 ? 0 : u;
            if (pairwise) return same3(signedness, size, ab >> 4, ab & 1, false, v(false), v(false), v(false));
            return same3(signedness, size, ab >> 4, ab & 1, quad, d, n, m);
        }
        case 3: return same3(u, rng.below(4), 1, 1, quad, d, n, rng.one_in(4) ? n : m);  // the bitwise ones
        case 4: case 5: case 6: {  // three registers of one length, float: U, size, A and B
            static const uint16_t kForms[] = {0x00D0, 0x02D0, 0x10D0, 0x12D0, 0x00D1, 0x02D1, 0x10D1, 0x00E0, 0x10E0,
                                              0x12E0, 0x00F0, 0x02F0, 0x10F0, 0x12F0, 0x00F1, 0x02F1, 0x00C1, 0x02C1};
            const uint32_t f = kForms[rng.below(std::size(kForms))];
            // The three pairwise ones have no Q form.
            const bool pairwise = f == 0x10D0 || f == 0x10F0 || f == 0x12F0;
            if (pairwise) return same3(1, (f >> 8) & 3, (f >> 4) & 15, 0, false, v(false), v(false), v(false));
            return same3(f >> 12, (f >> 8) & 3, (f >> 4) & 15, f & 1, quad, d, n, m);
        }
        case 7: {  // three registers of different lengths
            static const uint8_t kA[] = {0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13};
            const uint32_t a = kA[rng.below(sizeof kA)];
            const bool wide_n = a == 1 || a == 3, narrow = a == 4 || a == 6;
            // The saturating doubling ones are signed, 16 and 32 bits.
            const bool doubling = a == 9 || a == 11 || a == 13;
            return diff3(doubling ? 0 : u, doubling ? 1 + rng.below(2) : rng.below(3), a, v(!narrow),
                         v(wide_n || narrow), v(narrow));
        }
        case 8: {  // by one lane
            static const uint8_t kA[] = {0, 1, 4, 5, 8, 9, 12, 13, 2, 6, 3, 7, 10, 11};
            const uint32_t which = rng.below(sizeof kA), a = kA[which];
            const uint32_t s = (a & 1) && which < 6 ? 2 : 1 + rng.below(2);
            const bool is_long = which >= 8;
            const bool q = is_long ? false : bit();
            return scalar2(is_long ? u : q, s, a, v(is_long || q), v(q), rng.below(s == 1 ? 8 : 16),
                           rng.below(s == 1 ? 4 : 2));
        }
        case 9: case 10: {  // a shift by an immediate
            const uint32_t s = rng.below(4), width = 8u << s;
            switch (rng.below(8)) {
                case 0: return shift2(u, rng.below(4), right7(s, 1 + rng.below(width)), quad, d, m);
                case 1: return shift2(1, 4, right7(s, 1 + rng.below(width)), quad, d, m);
                case 2: return shift2(u, 5, left7(s, rng.below(width)), quad, d, m);
                case 3: return shift2(u ? 1 : bit(), u ? 6 : 7, left7(s, rng.below(width)), quad, d, m);
                case 4: {
                    const uint32_t ns = rng.below(3);
                    return shift2(u, 8 | bit(), right7(ns, 1 + rng.below(8u << ns)), bit(), v(false), v(true));
                }
                case 5: {
                    const uint32_t ns = rng.below(3);
                    return shift2(u, 10, left7(ns, rng.below(8u << ns)), 0, v(true), v(false));
                }
                default: return shift2(u, 14 | bit(), 32 + rng.below(32), quad, d, m);
            }
        }
        case 11: case 12: case 13: {  // two registers
            const uint32_t s = rng.below(3);
            switch (rng.below(8)) {
                case 0: {
                    // VREV64 VREV32 VREV16, VPADDL, VCLS VCLZ VCNT VMVN, VPADAL, VQABS VQNEG: the
                    // reversals of lanes narrower than their container, and the two of bytes.
                    static const uint8_t kB[] = {0, 1, 2, 4, 5, 8, 9, 10, 11, 12, 13, 14, 15};
                    const uint32_t b = kB[rng.below(sizeof kB)];
                    const uint32_t size = b == 10 || b == 11 || b == 2 ? 0 : b == 1 ? rng.below(2) : s;
                    return misc2(size, 0, (b << 1) | quad, d, m);
                }
                case 1: {
                    // The compares with nought, VABS and VNEG, on integers or on singles.
                    static const uint8_t kB[] = {0, 1, 2, 3, 4, 6, 7};
                    const uint32_t b = kB[rng.below(sizeof kB)];
                    if (rng.one_in(3)) return misc2(2, 1, ((8 | b) << 1) | quad, d, m);
                    return misc2(s, 1, (b << 1) | quad, d, m);
                }
                case 2: {
                    const uint32_t b = rng.below(4);
                    return misc2(b ? s : 0, 2, (b << 1) | quad, d, m);
                }
                case 3: return misc2(s, 2, 8 + rng.below(4), v(false), v(true));
                case 4: return misc2(s, 2, 0x0C, v(true), v(false));
                case 5: return bit() ? misc2(1, 2, 0x1C, v(true), v(false)) : misc2(1, 2, 0x18, v(false), v(true));
                default: return misc2(2, 3, ((8 + rng.below(8)) << 1) | quad, d, m);
            }
        }
        case 14: return imm1(rng.below(16), bit(), quad, d, rng.below(256));
        case 15: return ext(quad, d, n, m, rng.below(quad ? 16 : 8));
        case 16: {
            const uint32_t len = 1 + rng.below(4);
            return tbl(bit(), len, rng.below(32), rng.below(33 - len), rng.below(32));
        }
        case 17: {
            const uint32_t s = rng.below(3);
            return dupLane(s, quad, d, rng.below(32), rng.below(8u >> s));
        }
        case 18: {
            *has_cond = true;
            const uint32_t s = rng.below(3), index = rng.below(8u >> s);
            switch (rng.below(3)) {
                case 0: return dupCore(c, s, quad, d, reg());
                case 1: return coreToLane(c, s, rng.below(32), index, reg());
                default: return laneToCore(c, s, s < 2 && bit(), reg(), rng.below(32), index);
            }
        }
        default: {  // memory
            const uint32_t rn = base();
            const uint32_t post = rng.below(3);
            uint32_t rm = post == 0 ? 15 : post == 1 ? 13 : reg();
            if (rm == rn) rm = 15;
            switch (rng.below(5)) {
                // Each is drawn again until it is an instruction: the alignment
                // a form may claim, and where its lane index sits, depend on
                // how many registers it moves and how wide the lanes are.
                case 0: case 1: case 2: {
                    static const uint8_t kType[] = {7, 7, 10, 10, 6, 2, 2, 8, 9, 3, 4, 5, 0, 1};
                    const uint32_t type = kType[rng.below(sizeof kType)];
                    uint32_t size, align;
                    do {
                        size = rng.below(4);
                        align = rng.below(4);
                    } while (!memoryMultiValid(type, size, align));
                    return memoryMulti(bit(), type, size, align, rng.below(33 - memoryMultiRegs(type)), rn, rm);
                }
                case 3: {
                    const uint32_t count = 1 + rng.below(4);
                    uint32_t size, index_align;
                    bool every_other;
                    do {
                        size = rng.below(3);
                        index_align = rng.below(16);
                    } while (!memoryLaneValid(count, size, index_align, &every_other));
                    return memoryLane(bit(), count, size, index_align, rng.below(33 - 2 * count), rn, rm);
                }
                default: {
                    const uint32_t count = 1 + rng.below(4);
                    uint32_t size, a;
                    do {
                        size = rng.below(4);
                        a = bit();
                    } while (!memoryDupValid(count, size, a));
                    return memoryDup(count, size, bit(), a, rng.below(33 - 2 * count), rn, rm);
                }
            }
        }
    }
}

void Encoder::armNeon(Unit* u) {
    bool has_cond;
    const uint32_t c = cond();
    u->arm(neonWord(c, &has_cond));
}
void Encoder::thumbNeon(Unit* u) {
    bool has_cond;
    const uint32_t w = neonasm::thumb(neonWord(14, &has_cond));
    u->t32(w >> 16, w);
}

}  // namespace guestasm

namespace interpreter_diff {

int neon(int argc, char** argv, const Options& opt) {
    return oracle<neoncases::Run>("neon", argc, argv, opt, [](const neoncases::Run& run) {
        char b[128];
        snprintf(b, sizeof b, ", %llu of the cases from the Thumb encoding, %llu of whose records are not the ARM one's",
                 (unsigned long long)run.thumb_cases, (unsigned long long)run.thumb_unlike);
        return std::string(b) + run.blocksSaid();
    });
}

int neonEdges(int argc, char** argv, const Options& opt) {
    return oracle<neonedges::Run>(
        "neon-edges", argc, argv, opt,
        [](const neonedges::Run& run) {
            char b[128];
            snprintf(b, sizeof b, ", %llu of the cases from the Thumb encoding, %llu of whose records are not the ARM one's",
                     (unsigned long long)run.thumb_cases, (unsigned long long)run.thumb_unlike);
            return std::string(b) + run.blocksSaid();
        },
        true);
}

}  // namespace interpreter_diff
