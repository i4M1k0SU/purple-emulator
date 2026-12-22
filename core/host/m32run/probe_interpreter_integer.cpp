// Part of core/host/m32run.cpp: --interpreter-diff integer. After
// probe_interpreter_neon.cpp, whose namespace this goes on in.
//
// What the interpreter answers for the integer forms a block JIT has to make
// by hand, over operands chosen rather than drawn, as the vfp and neon modes
// do it for the floats and for the same reason -- the answer at an edge is
// arithmetic nobody would write twice the same way:
//
//   a shift by a register   the amount is the register's low byte, whole: by
//                           nought the value and the carry as they were, by
//                           thirty-two and over nought or the sign, where a
//                           host's variable shift takes the amount by
//                           thirty-two. As an instruction and as operand two
//                           of every data-processing instruction, with the
//                           flags and without.
//   a bit field             UBFX, SBFX, BFI and BFC at every least bit and
//                           width that ends within the register, and the
//                           fields no encoding names: nought for an extract,
//                           nothing written for an insert.
//   two words at once       LDRD and STRD by every way of addressing them,
//                           with the base or the index one of the pair, under
//                           a condition, across a page's edge, and of the
//                           registers ARM's encoding has no pair of.
//   a call under a          BL, BLX through a register and BX, under every
//   condition               condition and none: lr written where the call is
//                           made and nowhere else.
//   a long multiply         UMULL, SMULL, UMLAL and SMLAL, with the flags of
//                           all sixty-four bits and without, the operands the
//                           registers written, and both words to one register.
//   the shifter's carry     a shift with the flags by every constant the
//                           encoding has and by a register, ARM's, Thumb-2's
//                           and Thumb's two bytes, of its own register; a
//                           logical operation and a test with the flags, of a
//                           register shifted by a constant and of a constant
//                           rotated and not: C the last bit shifted out, or
//                           the constant's bit 31, or left; V left. With C
//                           clear and set, under every condition.
//   a rotated operand       a sum of a register rotated by a constant, which
//   of a sum                the host's sums cannot fold.
//   the table branches      TBB and TBH, of a table in memory by a register,
//                           of one after the instruction by the pc, and under
//                           every condition.
//
// Each instruction is assembled here in ARM, and in Thumb where Thumb has it,
// put through the lowering as an image's is, and stepped. The record,
// tests/integer_oracle.txt, is what the Rust interpreter answered when the
// mode was written -- there was no other interpreter to ask by then, and
// `record` prints it again -- and is what `--blocks integer` holds a block of
// the JIT's to, a record a block, as the two modes before it do.
namespace interpreter_diff {

namespace integerasm {

// `mov rd, rm, <shift> rs`, which the lowering makes the shift itself.
inline uint32_t shiftByRegister(uint32_t c, uint32_t type, bool s, uint32_t rd, uint32_t rm, uint32_t rs) {
    return (c << 28) | 0x01A00010u | (s ? 1u << 20 : 0u) | (rd << 12) | (rs << 8) | (type << 5) | rm;
}
// A data-processing instruction with its operand two shifted by a register.
// `opcode` is the four bits of the encoding: AND 0, EOR 1, SUB 2, RSB 3, ADD 4,
// ADC 5, SBC 6, RSC 7, TST 8, TEQ 9, CMP 10, CMN 11, ORR 12, BIC 14, MVN 15.
inline uint32_t dataByRegister(uint32_t c, uint32_t opcode, bool s, uint32_t rd, uint32_t rn, uint32_t rm,
                               uint32_t type, uint32_t rs) {
    return (c << 28) | (opcode << 21) | (s ? 1u << 20 : 0u) | (rn << 16) | (rd << 12) | (rs << 8) | (type << 5) |
           0x10u | rm;
}
// Thumb-2's `lsl.w rd, rm, rs` and its three sisters, the first halfword high.
inline uint32_t thumbShiftByRegister(uint32_t type, bool s, uint32_t rd, uint32_t rm, uint32_t rs) {
    return ((0xFA00u | (type << 5) | (s ? 0x10u : 0u) | rm) << 16) | 0xF000u | (rd << 8) | rs;
}

inline uint32_t extract(uint32_t c, bool sign, uint32_t rd, uint32_t rn, uint32_t lsb, uint32_t width) {
    return (c << 28) | (sign ? 0x07A00050u : 0x07E00050u) | ((width - 1) << 16) | (rd << 12) | (lsb << 7) | rn;
}
// BFI, and BFC where `rn` is 15.
inline uint32_t insert(uint32_t c, uint32_t rd, uint32_t rn, uint32_t lsb, uint32_t width) {
    return (c << 28) | 0x07C00010u | ((lsb + width - 1) << 16) | (rd << 12) | (lsb << 7) | rn;
}
inline uint32_t thumbExtract(bool sign, uint32_t rd, uint32_t rn, uint32_t lsb, uint32_t width) {
    return ((sign ? 0xF340u : 0xF3C0u) | rn) << 16 | ((lsb >> 2) << 12) | (rd << 8) | ((lsb & 3) << 6) | (width - 1);
}
inline uint32_t thumbInsert(uint32_t rd, uint32_t rn, uint32_t lsb, uint32_t width) {
    return (0xF360u | rn) << 16 | ((lsb >> 2) << 12) | (rd << 8) | ((lsb & 3) << 6) | (lsb + width - 1);
}

// LDRD and STRD with a constant from the base: `p` before the access, `u`
// added, `w` written back.
inline uint32_t pairImm(uint32_t c, bool load, bool p, bool u, bool w, uint32_t rt, uint32_t rn, uint32_t imm) {
    return (c << 28) | 0x004000D0u | (load ? 0u : 0x20u) | (p ? 1u << 24 : 0u) | (u ? 1u << 23 : 0u) |
           (w ? 1u << 21 : 0u) | (rn << 16) | (rt << 12) | ((imm >> 4) << 8) | (imm & 15);
}
inline uint32_t pairReg(uint32_t c, bool load, bool p, bool u, bool w, uint32_t rt, uint32_t rn, uint32_t rm) {
    return (c << 28) | 0x000000D0u | (load ? 0u : 0x20u) | (p ? 1u << 24 : 0u) | (u ? 1u << 23 : 0u) |
           (w ? 1u << 21 : 0u) | (rn << 16) | (rt << 12) | rm;
}
// Thumb-2's, whose two registers are any two and whose constant is words.
inline uint32_t thumbPair(bool load, bool p, bool u, bool w, uint32_t rt, uint32_t rt2, uint32_t rn, uint32_t imm) {
    return ((0xE840u | (p ? 0x100u : 0u) | (u ? 0x80u : 0u) | (w ? 0x20u : 0u) | (load ? 0x10u : 0u) | rn) << 16) |
           (rt << 12) | (rt2 << 8) | (imm >> 2);
}

inline uint32_t branch(uint32_t c, bool link, int32_t words) {
    return (c << 28) | (link ? 0x0B000000u : 0x0A000000u) | (uint32_t(words) & 0x00FFFFFFu);
}
// `bx rm`, and `blx rm`.
inline uint32_t exchange(uint32_t c, bool link, uint32_t rm) {
    return (c << 28) | (link ? 0x012FFF30u : 0x012FFF10u) | rm;
}

// `kind`: 0 UMULL, 1 UMLAL, 2 SMULL, 3 SMLAL.
inline uint32_t multiplyLong(uint32_t c, uint32_t kind, bool s, uint32_t lo, uint32_t hi, uint32_t rn, uint32_t rm) {
    return (c << 28) | 0x00800090u | (kind << 21) | (s ? 1u << 20 : 0u) | (hi << 16) | (lo << 12) | (rm << 8) | rn;
}
inline uint32_t thumbMultiplyLong(uint32_t kind, uint32_t lo, uint32_t hi, uint32_t rn, uint32_t rm) {
    static const uint32_t first[] = {0xFBA0u, 0xFBE0u, 0xFB80u, 0xFBC0u};
    return ((first[kind] | rn) << 16) | (lo << 12) | (hi << 8) | rm;
}

// `mov rd, rm, <shift> #amount`, which the lowering makes the shift itself. The
// five bits of the amount are the encoding's: nought is thirty-two to a shift
// right.
inline uint32_t shiftByConstant(uint32_t c, uint32_t type, bool s, uint32_t rd, uint32_t rm, uint32_t amount) {
    return (c << 28) | 0x01A00000u | (s ? 1u << 20 : 0u) | (rd << 12) | ((amount & 31) << 7) | (type << 5) | rm;
}
// A data-processing instruction with its operand two shifted by a constant;
// `opcode` as dataByRegister's.
inline uint32_t dataByConstant(uint32_t c, uint32_t opcode, bool s, uint32_t rd, uint32_t rn, uint32_t rm,
                               uint32_t type, uint32_t amount) {
    return (c << 28) | (opcode << 21) | (s ? 1u << 20 : 0u) | (rn << 16) | (rd << 12) | ((amount & 31) << 7) |
           (type << 5) | rm;
}
// ... and with a constant: eight bits rotated right by twice `rot`.
inline uint32_t dataConstant(uint32_t c, uint32_t opcode, bool s, uint32_t rd, uint32_t rn, uint32_t rot,
                             uint32_t imm8) {
    return (c << 28) | 0x02000000u | (opcode << 21) | (s ? 1u << 20 : 0u) | (rn << 16) | (rd << 12) | (rot << 8) |
           imm8;
}
// Thumb's two bytes of `lsls rd, rm, #amount`, `lsrs` and `asrs` (type 0 to 2),
// which set the flags wherever they are not in an IT block.
inline uint16_t thumbShift16(uint32_t type, uint32_t rd, uint32_t rm, uint32_t amount) {
    return uint16_t((type << 11) | ((amount & 31) << 6) | (rm << 3) | rd);
}
// Thumb-2's data processing of a register shifted by a constant: `op` is AND 0,
// BIC 1, ORR 2, ORN 3, EOR 4 -- MOV and MVN where `rn` is 15, TST and TEQ where
// `rd` is 15 and the flags are set.
inline uint32_t thumbDataShifted(uint32_t op, bool s, uint32_t rd, uint32_t rn, uint32_t rm, uint32_t type,
                                 uint32_t amount) {
    return ((0xEA00u | (op << 5) | (s ? 0x10u : 0u) | rn) << 16) | (((amount >> 2) & 7) << 12) | (rd << 8) |
           ((amount & 3) << 6) | (type << 4) | rm;
}
// ... and of a constant, `imm12` the twelve bits ThumbExpandImm reads: a byte
// in one of three patterns, or seven bits and a rotation.
inline uint32_t thumbDataConstant(uint32_t op, bool s, uint32_t rd, uint32_t rn, uint32_t imm12) {
    return ((0xF000u | (((imm12 >> 11) & 1) << 10) | (op << 5) | (s ? 0x10u : 0u) | rn) << 16) |
           (((imm12 >> 8) & 7) << 12) | (rd << 8) | (imm12 & 0xFF);
}
// Thumb-2's `add.w rd, rn, rm, <shift> #amount` and the other sums: `op` is ADD 8,
// ADC 10, SBC 11, SUB 13, RSB 14.
inline uint32_t thumbSumShifted(uint32_t op, bool s, uint32_t rd, uint32_t rn, uint32_t rm, uint32_t type,
                                uint32_t amount) {
    return thumbDataShifted(op, s, rd, rn, rm, type, amount);
}
// TBB and TBH: `tbb [rn, rm]`, `tbh [rn, rm, lsl #1]`.
inline uint32_t thumbTable(bool half, uint32_t rn, uint32_t rm) {
    return ((0xE8D0u | rn) << 16) | 0xF000u | (half ? 0x10u : 0u) | rm;
}

}  // namespace integerasm

namespace integercases {

using vfpcases::kAt;
using vfpcases::kWindow;

// Words: the ends of the range either way and what is next to them, and some
// with every byte its own.
constexpr uint32_t kWords[] = {
    0x00000000, 0x00000001, 0x00000002, 0x7FFFFFFF, 0x80000000, 0x80000001, 0xFFFFFFFF,
    0x12345678, 0xFEDCBA98, 0x0000FFFF, 0xFFFF0000, 0x55555555, 0xAAAAAAAA, 0x00010000,
};
// A smaller set, for where every pair with the amounts is run.
constexpr uint32_t kFew[] = {0x00000001, 0x80000000, 0xFFFFFFFF, 0x12345678, 0x80000001, 0x7FFFFFFE};
// What a register a shift goes by holds, in its low byte: nought, the ends of
// what the host's shift takes as it is, thirty-two and what is next to it,
// sixty-four, which a shift of sixty-four bits would take as nought, and the
// byte's own ends.
constexpr uint32_t kAmounts[] = {0, 1, 2, 5, 15, 16, 30, 31, 32, 33, 34, 63, 64, 65, 96, 127, 128, 129, 254, 255};

constexpr const char* kShiftNames[] = {"lsl", "lsr", "asr", "ror"};
constexpr const char* kConds[] = {"eq", "ne", "cs", "cc", "mi", "pl", "vs", "vc", "hi", "ls", "ge", "lt", "gt", "le"};

struct Run : vfpcases::Run {
    uint64_t thumb_cases = 0, made_here = 0;

    Run(Engine& engine, const Options& o, const char* l) : vfpcases::Run(engine, o, l) { mode = "integer"; }

    // One Thumb instruction of four bytes, lowered: `word` has the first
    // halfword high.
    bool lowerThumb(uint32_t word, Record* rec) {
        const uint16_t h1 = word >> 16, h2 = word & 0xFFFF;
        uint8_t bytes[4];
        memcpy(bytes, &h1, 2);
        memcpy(bytes + 2, &h2, 2);
        memcpy(p.w.memory.host(kAt), bytes, 4);
        Record out[8];
        if (lowerRun(bytes, 4, kAt, true, out, 8) != 1 || out[0].size != 4 || out[0].op == OP_UNSUPPORTED) {
            ++not_lowered;
            if (getenv("IOS32_INTERPRETER_DIFF_OPS")) printf("  not lowered: thumb %08x\n", word);
            return false;
        }
        *rec = out[0];
        return true;
    }
    bool lowerArm(uint32_t word, Record* rec) {
        if (lower(word, rec)) return true;
        if (getenv("IOS32_INTERPRETER_DIFF_OPS")) printf("  not lowered: arm %08x\n", word);
        return false;
    }
    // One Thumb instruction of two bytes, lowered as one outside an IT block is.
    bool lowerThumb16(uint16_t half, Record* rec) {
        uint8_t bytes[2];
        memcpy(bytes, &half, 2);
        memcpy(p.w.memory.host(kAt), bytes, 2);
        Record out[8];
        if (lowerRun(bytes, 2, kAt, true, out, 8) != 1 || out[0].size != 2 || out[0].op == OP_UNSUPPORTED) {
            ++not_lowered;
            if (getenv("IOS32_INTERPRETER_DIFF_OPS")) printf("  not lowered: thumb %04x\n", half);
            return false;
        }
        *rec = out[0];
        return true;
    }

    // The flags a case starts with, by a number: N, Z, C and V its four bits.
    static void flags(CpuState* c, uint32_t nzcv) {
        c->n = (nzcv >> 3) & 1;
        c->z = (nzcv >> 2) & 1;
        c->c = (nzcv >> 1) & 1;
        c->v = nzcv & 1;
    }

    // ---- a shift by a register, as an instruction ----
    void shifts() {
        char what[160];
        struct Regs {
            uint32_t rd, rm, rs;
        };
        // Apart, and each way two of them can be one register.
        static const Regs kRegs[] = {{0, 1, 2}, {0, 1, 0}, {1, 1, 2}, {0, 1, 1}, {2, 2, 2}};
        uint64_t nth = 0;
        for (uint32_t type = 0; type < 4; ++type)
            for (int s = 0; s < 2; ++s)
                for (const Regs& r : kRegs) {
                    Record arm, thumb;
                    const bool has_arm = lowerArm(integerasm::shiftByRegister(14, type, s, r.rd, r.rm, r.rs), &arm);
                    const bool has_thumb =
                        lowerThumb(integerasm::thumbShiftByRegister(type, s, r.rd, r.rm, r.rs), &thumb);
                    const char* suffix = s ? " by a register, with the flags" : " by a register";
                    for (uint32_t amount : kAmounts)
                        for (uint32_t above : {0u, 0x5A5A5A00u})
                            for (uint32_t value : kWords) {
                                CpuState c = start();
                                c.r[r.rm] = value;
                                c.r[r.rs] = amount | above;
                                // Where the two are one register, the amount is what is shifted.
                                flags(&c, uint32_t(nth));
                                snprintf(what, sizeof what, "%s r%u, r%u, r%u: %08x by %08x, nzcv %x",
                                         kShiftNames[type], r.rd, r.rm, r.rs, c.r[r.rm], c.r[r.rs], unsigned(nth & 15));
                                if (has_arm) one(arm, suffix, c, false, what);
                                if (has_thumb && nth % 3 == 0) {
                                    ++thumb_cases;
                                    one(thumb, suffix, c, false, (std::string(what) + ", thumb").c_str());
                                }
                                ++nth;
                            }
                }
        // Under a condition: the shift is made where the condition holds, and the
        // register is as it was where it does not.
        for (uint32_t type = 0; type < 4; ++type)
            for (uint32_t cond : {0u, 1u, 10u, 8u}) {
                Record rec;
                if (!lowerArm(integerasm::shiftByRegister(cond, type, false, 0, 1, 2), &rec)) continue;
                for (uint32_t nzcv = 0; nzcv < 16; ++nzcv)
                    for (uint32_t amount : {0u, 4u, 31u, 32u, 200u}) {
                        CpuState c = start();
                        c.r[1] = 0x87654321u;
                        c.r[2] = amount;
                        flags(&c, nzcv);
                        snprintf(what, sizeof what, "%s%s r0, r1, r2: by %u, nzcv %x", kShiftNames[type], kConds[cond],
                                 amount, nzcv);
                        one(rec, " by a register, under a condition", c, false, what);
                    }
            }
    }

    // ---- a shift by a register, as operand two ----
    void shiftedOperands() {
        char what[160];
        struct Data {
            uint32_t opcode;
            bool writes;
        };
        static const Data kData[] = {{0, true},  {1, true},   {2, true},   {3, true},  {4, true},
                                     {5, true},  {6, true},   {7, true},   {8, false}, {9, false},
                                     {10, false}, {11, false}, {12, true}, {14, true}, {15, true}};
        uint64_t nth = 0;
        for (const Data& d : kData)
            for (uint32_t type = 0; type < 4; ++type)
                for (int s = d.writes ? 0 : 1; s < 2; ++s) {
                    Record rec;
                    // r0 = r1 op (r2 shifted by r3).
                    if (!lowerArm(integerasm::dataByRegister(14, d.opcode, s, 0, 1, 2, type, 3), &rec))
                        continue;
                    const std::string suffix = std::string(", ") + kShiftNames[type] + " by a register" +
                                               (s && d.writes ? ", with the flags" : "");
                    for (uint32_t amount : kAmounts)
                        for (uint32_t value : kFew)
                            for (uint32_t first : {0x0F0F0F0Fu, 0xFFFFFFFFu}) {
                                CpuState c = start();
                                c.r[1] = first;
                                c.r[2] = value;
                                c.r[3] = amount | (nth % 2 ? 0xC3C3C300u : 0u);
                                flags(&c, uint32_t(nth));
                                snprintf(what, sizeof what, "r1 %08x, r2 %08x %s by r3 %08x, nzcv %x", first, value,
                                         kShiftNames[type], c.r[3], unsigned(nth & 15));
                                one(rec, suffix.c_str(), c, false, what);
                                ++nth;
                            }
                }
        // The registers one another's: the amount's the destination's, the
        // value's the amount's, the first operand's the value's.
        struct Regs {
            uint32_t rd, rn, rm, rs;
        };
        static const Regs kRegs[] = {{3, 1, 2, 3}, {0, 1, 2, 2}, {0, 2, 2, 3}, {2, 1, 2, 3}, {1, 1, 1, 1}};
        for (const Regs& r : kRegs)
            for (uint32_t opcode : {0u, 4u, 12u})
                for (uint32_t type = 0; type < 4; ++type) {
                    Record rec;
                    if (!lowerArm(integerasm::dataByRegister(14, opcode, false, r.rd, r.rn, r.rm, type, r.rs), &rec))
                        continue;
                    for (uint32_t amount : {0u, 1u, 31u, 32u, 33u, 255u})
                        for (uint32_t value : kFew) {
                            CpuState c = start();
                            c.r[r.rn] = 0x00FF00FFu;
                            c.r[r.rm] = value;
                            c.r[r.rs] = (c.r[r.rs] & ~0xFFu) | amount;
                            snprintf(what, sizeof what, "r%u = r%u op r%u %s by r%u: %08x by %08x", r.rd, r.rn, r.rm,
                                     kShiftNames[type], r.rs, c.r[r.rm], c.r[r.rs]);
                            one(rec, ", by a register that is another operand's", c, false, what);
                        }
                }
        // Under a condition.
        for (uint32_t cond : {0u, 1u, 11u, 9u}) {
            Record rec;
            if (!lowerArm(integerasm::dataByRegister(cond, 0, false, 0, 1, 2, 0, 3), &rec)) continue;
            for (uint32_t nzcv = 0; nzcv < 16; ++nzcv)
                for (uint32_t amount : {0u, 7u, 32u}) {
                    CpuState c = start();
                    c.r[1] = 0xFFFF00FFu;
                    c.r[2] = 0x89ABCDEFu;
                    c.r[3] = amount;
                    flags(&c, nzcv);
                    snprintf(what, sizeof what, "and%s r0, r1, r2, lsl r3: by %u, nzcv %x", kConds[cond], amount, nzcv);
                    one(rec, ", by a register, under a condition", c, false, what);
                }
        }
    }

    // A record no lowering makes, of one it does: `rec` with something of it
    // changed here.
    void made(const Record& rec, const char* suffix, const CpuState& from, bool window, const char* what) {
        ++made_here;
        one(rec, suffix, from, window, what);
    }

    // ---- a bit field ----
    void bitFields() {
        char what[160];
        uint64_t nth = 0;
        // UBFX and SBFX, at every least bit and every width that ends within the
        // register: the one that ends at bit 31 among them, and the whole register.
        for (int sign = 0; sign < 2; ++sign)
            for (uint32_t lsb = 0; lsb < 32; ++lsb)
                for (uint32_t width = 1; lsb + width <= 32; ++width) {
                    Record arm, thumb;
                    const bool has_arm = lowerArm(integerasm::extract(14, sign, 0, 1, lsb, width), &arm);
                    const bool has_thumb = lowerThumb(integerasm::thumbExtract(sign, 0, 1, lsb, width), &thumb);
                    for (uint32_t value : kWords) {
                        CpuState c = start();
                        c.r[1] = value;
                        flags(&c, uint32_t(nth));
                        snprintf(what, sizeof what, "r0 = r1 %08x from bit %u, %u bits", value, lsb, width);
                        if (has_arm) one(arm, "", c, false, what);
                        if (has_thumb && nth % 4 == 0) {
                            ++thumb_cases;
                            one(thumb, "", c, false, (std::string(what) + ", thumb").c_str());
                        }
                        ++nth;
                    }
                }
        // BFI and BFC likewise, over what the register held and what goes in.
        for (int clear = 0; clear < 2; ++clear)
            for (uint32_t lsb = 0; lsb < 32; ++lsb)
                for (uint32_t width = 1; lsb + width <= 32; ++width) {
                    Record arm, thumb;
                    const uint32_t rn = clear ? 15 : 1;
                    const bool has_arm = lowerArm(integerasm::insert(14, 0, rn, lsb, width), &arm);
                    const bool has_thumb = lowerThumb(integerasm::thumbInsert(0, rn, lsb, width), &thumb);
                    for (uint32_t held : {0x00000000u, 0xFFFFFFFFu, 0x12345678u, 0xA5A5A5A5u})
                        for (uint32_t value : kFew) {
                            if (clear && value != kFew[0]) continue;
                            CpuState c = start();
                            c.r[0] = held;
                            c.r[1] = value;
                            flags(&c, uint32_t(nth));
                            snprintf(what, sizeof what, "r0 %08x, r1 %08x at bit %u, %u bits", held, value, lsb, width);
                            if (has_arm) one(arm, "", c, false, what);
                            if (has_thumb && nth % 4 == 0) {
                                ++thumb_cases;
                                one(thumb, "", c, false, (std::string(what) + ", thumb").c_str());
                            }
                            ++nth;
                        }
                }
        // The source the destination, and under a condition.
        for (uint32_t lsb : {0u, 7u, 31u})
            for (uint32_t width : {1u, 9u, 25u, 32u}) {
                if (lsb + width > 32) continue;
                Record own[3], under[4];
                const bool has_own[3] = {lowerArm(integerasm::extract(14, false, 1, 1, lsb, width), &own[0]),
                                         lowerArm(integerasm::extract(14, true, 1, 1, lsb, width), &own[1]),
                                         lowerArm(integerasm::insert(14, 1, 1, lsb, width), &own[2])};
                const bool has_under[4] = {lowerArm(integerasm::extract(1, false, 0, 1, lsb, width), &under[0]),
                                           lowerArm(integerasm::extract(1, true, 0, 1, lsb, width), &under[1]),
                                           lowerArm(integerasm::insert(1, 0, 1, lsb, width), &under[2]),
                                           lowerArm(integerasm::insert(1, 0, 15, lsb, width), &under[3])};
                for (uint32_t value : kWords) {
                    CpuState c = start();
                    c.r[1] = value;
                    snprintf(what, sizeof what, "r1 = r1 %08x at bit %u, %u bits", value, lsb, width);
                    for (int k = 0; k < 3; ++k)
                        if (has_own[k]) one(own[k], " of its own register", c, false, what);
                    for (uint32_t nzcv : {0u, 4u}) {
                        flags(&c, nzcv);
                        snprintf(what, sizeof what, "ne, r0 of r1 %08x at bit %u, %u bits, nzcv %x", value, lsb, width,
                                 nzcv);
                        for (int k = 0; k < 4; ++k)
                            if (has_under[k]) one(under[k], " under a condition", c, false, what);
                    }
                }
            }
        // The fields no encoding names: no bits at all, and bits past the
        // register's last. The interpreter answers nought for an extract of one
        // and writes nothing for an insert.
        struct Field {
            uint32_t lsb, width;
        };
        static const Field kNoField[] = {{0, 0}, {5, 0}, {31, 2}, {16, 17}, {1, 32}, {0, 33},
                                         {32, 1}, {40, 1}, {255, 255}, {0, 255}, {31, 1}, {0, 32}};
        Record base[4];
        const bool has_base[4] = {lowerArm(integerasm::extract(14, false, 0, 1, 0, 1), &base[0]),
                                  lowerArm(integerasm::extract(14, true, 0, 1, 0, 1), &base[1]),
                                  lowerArm(integerasm::insert(14, 0, 1, 0, 1), &base[2]),
                                  lowerArm(integerasm::insert(14, 0, 15, 0, 1), &base[3])};
        for (int k = 0; k < 4; ++k)
            for (const Field& f : kNoField)
                for (uint32_t value : kFew) {
                    if (!has_base[k]) continue;
                    Record rec = base[k];
                    rec.imm = f.lsb | (f.width << 8);
                    CpuState c = start();
                    c.r[1] = value;
                    snprintf(what, sizeof what, "r0 of r1 %08x at bit %u, %u bits", value, f.lsb, f.width);
                    made(rec, " of a field no encoding names", c, false, what);
                }
    }

    // ---- two words at once ----
    void pairs() {
        char what[200];
        constexpr uint32_t kMid = kWindow + 96;
        // Where two words lie across the edge of a guest page, in the scratch
        // block and outside the window a group's digest takes: a store there is
        // read back by the load that follows it.
        constexpr uint32_t kEdge = kScratch + 0x9000 - 4;
        struct Way {
            bool p, u, w;
            const char* text;
        };
        static const Way kWays[] = {{true, true, false, "[rn, #imm]"},   {true, false, false, "[rn, #-imm]"},
                                    {true, true, true, "[rn, #imm]!"},   {true, false, true, "[rn, #-imm]!"},
                                    {false, true, false, "[rn], #imm"},  {false, false, false, "[rn], #-imm"}};
        uint64_t nth = 0;
        auto begin = [&](uint32_t rn, uint32_t base) {
            CpuState c = start();
            c.r[rn] = base;
            flags(&c, uint32_t(nth));
            return c;
        };
        for (int load = 1; load >= 0; --load) {
            // A constant from the base, each way; the base apart from the pair,
            // and the first and the second of it.
            for (const Way& w : kWays)
                for (uint32_t imm : {0u, 8u, 64u})
                    for (uint32_t rt : {0u, 4u, 10u, 6u})
                        for (uint32_t rn : {6u, 7u, 13u}) {
                            Record rec;
                            if (!lowerArm(integerasm::pairImm(14, load, w.p, w.u, w.w, rt, rn, imm), &rec)) continue;
                            const CpuState c = begin(rn, kMid);
                            snprintf(what, sizeof what, "r%u, r%u, %s: rn r%u, imm %u", rt, rt + 1, w.text, rn, imm);
                            one(rec, "", c, true, what);
                            ++nth;
                        }
            // An index from it: apart, and the first of the pair.
            for (const Way& w : kWays)
                for (uint32_t rt : {0u, 8u})
                    for (uint32_t index : {0u, 16u, 0xFFFFFFF0u}) {
                        Record rec;
                        if (!lowerArm(integerasm::pairReg(14, load, w.p, w.u, w.w, rt, 6, 8), &rec)) continue;
                        CpuState c = begin(6, kMid);
                        c.r[8] = index;
                        snprintf(what, sizeof what, "r%u, r%u, %s by r8 %08x", rt, rt + 1, w.text, index);
                        one(rec, ", an index", c, true, what);
                        ++nth;
                    }
            // Thumb's, whose two registers are any two.
            struct Two {
                uint32_t rt, rt2;
            };
            static const Two kTwos[] = {{0, 1}, {1, 4}, {3, 2}, {6, 0}, {0, 6}, {5, 5}};
            for (const Way& w : kWays)
                for (const Two& t : kTwos)
                    for (uint32_t imm : {0u, 12u}) {
                        Record rec;
                        // Thumb's encoding writes back wherever the constant comes after.
                        if (!lowerThumb(integerasm::thumbPair(load, w.p, w.u, w.w || !w.p, t.rt, t.rt2, 6, imm), &rec))
                            continue;
                        const CpuState c = begin(6, kMid);
                        ++thumb_cases;
                        snprintf(what, sizeof what, "r%u, r%u, %s: imm %u, thumb", t.rt, t.rt2, w.text, imm);
                        one(rec, "", c, true, what);
                        ++nth;
                    }
            // Under a condition.
            for (uint32_t cond : {0u, 1u, 12u})
                for (uint32_t nzcv = 0; nzcv < 16; ++nzcv)
                    for (const Way& w : {kWays[0], kWays[2], kWays[4]}) {
                        Record rec;
                        if (!lowerArm(integerasm::pairImm(cond, load, w.p, w.u, w.w, 4, 6, 8), &rec)) continue;
                        CpuState c = begin(6, kMid);
                        flags(&c, nzcv);
                        snprintf(what, sizeof what, "%s r4, r5, %s: nzcv %x", kConds[cond], w.text, nzcv);
                        one(rec, " under a condition", c, true, what);
                    }
            // The pairs ARM's encoding has no word for, in records made here: an
            // odd first register, and a second that is not the one after it.
            Record even;
            if (lowerArm(integerasm::pairImm(14, load, true, true, false, 4, 6, 8), &even))
                for (const Two& t : {Two{1, 2}, Two{3, 4}, Two{4, 7}, Two{2, 2}, Two{0, 1}}) {
                    Record rec = even;
                    rec.rd = uint8_t(t.rt);
                    rec.rs = uint8_t(t.rt2);
                    const CpuState c = begin(6, kMid);
                    snprintf(what, sizeof what, "r%u, r%u, [r6, #8]", t.rt, t.rt2);
                    made(rec, " of registers ARM has no pair of", c, true, what);
                }
        }
        // Across the edge of a page: stored, and loaded back by the next case.
        for (uint32_t back : {0u, 4u, 8u}) {
            Record store, loads;
            if (!lowerArm(integerasm::pairImm(14, false, true, true, false, 4, 6, 0), &store) ||
                !lowerArm(integerasm::pairImm(14, true, true, true, false, 8, 6, 0), &loads))
                continue;
            CpuState c = start();
            c.r[6] = kEdge - back + 4;
            c.r[4] = 0xC0FFEE00u + back;
            c.r[5] = 0x0DDBA110u + back;
            snprintf(what, sizeof what, "the first word %u bytes before a page's edge", 8 - back);
            one(store, " across a page", c, false, what);
            one(loads, " across a page", c, false, what);
        }
    }

    // ---- a call under a condition ----
    void calls() {
        char what[160];
        struct Form {
            uint32_t word;
            const char* text;
            const char* suffix;
        };
        for (uint32_t cond = 0; cond <= 14; ++cond) {
            const char* name = cond == 14 ? "" : kConds[cond];
            const char* suffix = cond == 14 ? "" : " under a condition";
            const Form forms[] = {
                {integerasm::branch(cond, true, 0x40), "bl", suffix},
                {integerasm::branch(cond, true, -0x80), "bl back", suffix},
                {integerasm::exchange(cond, true, 3), "blx r3", suffix},
                {integerasm::exchange(cond, true, 14), "blx lr", suffix},
                {integerasm::exchange(cond, false, 14), "bx lr", suffix},
                {integerasm::exchange(cond, false, 15), "bx pc", suffix},
            };
            for (const Form& f : forms) {
                Record rec;
                if (!lowerArm(f.word, &rec)) continue;
                for (uint32_t nzcv = 0; nzcv < 16; ++nzcv)
                    for (uint32_t to : {0x00301000u, 0x00301001u}) {
                        CpuState c = start();
                        c.r[3] = to;
                        c.r[14] = to ^ 0x00A00000u;
                        flags(&c, nzcv);
                        snprintf(what, sizeof what, "%s%s: r3 %08x, lr %08x, nzcv %x", f.text, name, c.r[3], c.r[14], nzcv);
                        one(rec, f.suffix, c, false, what);
                    }
            }
        }
        // Thumb's, which is under a condition inside an IT block: the record of
        // the call alone, with the condition put in here as the lowering puts it.
        Record bl;
        const bool has_bl = lowerThumb(0xF000F840u, &bl);
        for (uint32_t cond = 0; cond < 14 && has_bl; ++cond)
            for (uint32_t nzcv = 0; nzcv < 16; ++nzcv) {
                Record rec = bl;
                rec.cond = uint8_t(cond);
                CpuState c = start();
                flags(&c, nzcv);
                ++thumb_cases;
                snprintf(what, sizeof what, "bl%s: nzcv %x, thumb", kConds[cond], nzcv);
                made(rec, " under a condition", c, false, what);
            }
    }

    // ---- a long multiply ----
    void longs() {
        char what[200];
        static const char* const kNames[] = {"umull", "umlal", "smull", "smlal"};
        struct Regs {
            uint32_t lo, hi, rn, rm;
        };
        // Apart; the operands the registers written; one operand twice; and the
        // operands the registers written, the other way about.
        static const Regs kRegs[] = {{0, 1, 2, 3}, {2, 3, 2, 3}, {0, 1, 2, 2}, {3, 2, 2, 3}};
        struct Held {
            uint32_t lo, hi;
        };
        static const Held kHeld[] = {{0, 0}, {0xFFFFFFFFu, 0xFFFFFFFFu}, {0x80000000u, 1}, {1, 0x7FFFFFFFu}};
        uint64_t nth = 0;
        for (uint32_t kind = 0; kind < 4; ++kind) {
            const bool accumulates = kind & 1;
            for (int s = 0; s < 2; ++s)
                for (const Regs& r : kRegs) {
                    Record arm, thumb;
                    const bool has_arm = lowerArm(integerasm::multiplyLong(14, kind, s, r.lo, r.hi, r.rn, r.rm), &arm);
                    const bool has_thumb =
                        !s && lowerThumb(integerasm::thumbMultiplyLong(kind, r.lo, r.hi, r.rn, r.rm), &thumb);
                    const char* suffix = s ? ", with the flags" : "";
                    for (uint32_t a : kWords)
                        for (uint32_t b : kWords)
                            for (const Held& h : kHeld) {
                                if (!accumulates && &h != &kHeld[0]) continue;
                                CpuState c = start();
                                c.r[r.lo] = h.lo;
                                c.r[r.hi] = h.hi;
                                c.r[r.rn] = a;
                                c.r[r.rm] = b;
                                flags(&c, uint32_t(nth));
                                snprintf(what, sizeof what, "%s r%u, r%u, r%u, r%u: %08x by %08x onto %08x:%08x, nzcv %x",
                                         kNames[kind], r.lo, r.hi, r.rn, r.rm, c.r[r.rn], c.r[r.rm], c.r[r.hi],
                                         c.r[r.lo], unsigned(nth & 15));
                                if (has_arm) one(arm, suffix, c, false, what);
                                if (has_thumb && nth % 3 == 0) {
                                    ++thumb_cases;
                                    one(thumb, suffix, c, false, (std::string(what) + ", thumb").c_str());
                                }
                                ++nth;
                            }
                }
            // Under a condition, and both words to one register, which is a
            // record made here.
            Record under, apart;
            if (lowerArm(integerasm::multiplyLong(1, kind, false, 0, 1, 2, 3), &under))
                for (uint32_t nzcv = 0; nzcv < 16; ++nzcv) {
                    CpuState c = start();
                    c.r[2] = 0x89ABCDEFu;
                    c.r[3] = 0xFFFF0003u;
                    flags(&c, nzcv);
                    snprintf(what, sizeof what, "%sne r0, r1, r2, r3: nzcv %x", kNames[kind], nzcv);
                    one(under, " under a condition", c, false, what);
                }
            if (lowerArm(integerasm::multiplyLong(14, kind, false, 0, 1, 2, 3), &apart))
                for (uint32_t a : kFew) {
                    Record rec = apart;
                    rec.rs = rec.rd;
                    CpuState c = start();
                    c.r[2] = a;
                    c.r[3] = 0x80000001u;
                    snprintf(what, sizeof what, "%s r0, r0, r2, r3: %08x", kNames[kind], a);
                    made(rec, " into one register", c, false, what);
                }
        }
    }

    // ---- the shifter's carry: a shift with the flags ----
    // The flags a case of the shifter's carry starts with: C clear and set, and
    // V, which nothing here may change, set with either.
    static constexpr uint32_t kCarries[] = {0x0u, 0x2u, 0x9u, 0xFu};

    void shiftsWithTheFlags() {
        char what[160];
        struct Regs {
            uint32_t rd, rm;
        };
        static const Regs kRegs[] = {{0, 1}, {1, 1}};
        uint64_t nth = 0;
        // Every amount the encoding has, its five bits: a shift left by nought
        // moves the word and leaves C, a shift right by nought is by thirty-two.
        // A rotation by nought is RRX, no shift by a constant.
        for (uint32_t type = 0; type < 4; ++type)
            for (const Regs& r : kRegs)
                for (uint32_t amount = type == 3 ? 1 : 0; amount < 32; ++amount) {
                    Record arm, wide, narrow;
                    const bool has_arm = lowerArm(integerasm::shiftByConstant(14, type, true, r.rd, r.rm, amount), &arm);
                    const bool has_wide =
                        lowerThumb(integerasm::thumbDataShifted(2, true, r.rd, 15, r.rm, type, amount), &wide);
                    const bool has_narrow =
                        type < 3 && lowerThumb16(integerasm::thumbShift16(type, r.rd, r.rm, amount), &narrow);
                    const uint32_t said = amount == 0 && (type == 1 || type == 2) ? 32 : amount;
                    for (uint32_t value : kWords)
                        for (uint32_t nzcv : kCarries) {
                            CpuState c = start();
                            c.r[r.rm] = value;
                            flags(&c, nzcv);
                            snprintf(what, sizeof what, "%ss r%u, r%u, #%u: %08x, nzcv %x", kShiftNames[type], r.rd,
                                     r.rm, said, value, nzcv);
                            if (has_arm) one(arm, " by a constant, with the flags", c, false, what);
                            if (has_wide && nth % 3 == 0) {
                                ++thumb_cases;
                                one(wide, " by a constant, with the flags", c, false,
                                    (std::string(what) + ", thumb").c_str());
                            }
                            if (has_narrow && nth % 3 == 1) {
                                ++thumb_cases;
                                one(narrow, " by a constant, with the flags", c, false,
                                    (std::string(what) + ", thumb's two bytes").c_str());
                            }
                            ++nth;
                        }
                }
        // Under every condition: the shift and its flags where it holds, and
        // nothing at all where it does not.
        for (uint32_t type = 0; type < 4; ++type)
            for (uint32_t cond = 0; cond < 14; ++cond)
                for (uint32_t amount : {1u, 31u, 0u}) {
                    if (type == 3 && amount == 0) continue;
                    Record rec;
                    if (!lowerArm(integerasm::shiftByConstant(cond, type, true, 0, 1, amount), &rec)) continue;
                    for (uint32_t nzcv = 0; nzcv < 16; ++nzcv) {
                        CpuState c = start();
                        c.r[1] = 0x87654321u;
                        flags(&c, nzcv);
                        snprintf(what, sizeof what, "%ss%s r0, r1, #%u: nzcv %x", kShiftNames[type], kConds[cond],
                                 amount, nzcv);
                        one(rec, " by a constant, with the flags, under a condition", c, false, what);
                    }
                }
        // And by a register, with the flags, under every condition.
        for (uint32_t type = 0; type < 4; ++type)
            for (uint32_t cond = 0; cond < 14; ++cond) {
                Record rec;
                if (!lowerArm(integerasm::shiftByRegister(cond, type, true, 0, 1, 2), &rec)) continue;
                for (uint32_t nzcv = 0; nzcv < 16; ++nzcv)
                    for (uint32_t amount : {0u, 1u, 32u, 33u, 200u}) {
                        CpuState c = start();
                        c.r[1] = 0x87654321u;
                        c.r[2] = amount;
                        flags(&c, nzcv);
                        snprintf(what, sizeof what, "%ss%s r0, r1, r2: by %u, nzcv %x", kShiftNames[type],
                                 kConds[cond], amount, nzcv);
                        one(rec, " by a register, with the flags, under a condition", c, false, what);
                    }
            }
    }

    // ---- the shifter's carry: a logical operation and a test with the flags ----
    void logicalWithTheFlags() {
        char what[160];
        // ARM's: AND, EOR, TST, TEQ, ORR, BIC and MVN, by `opcode`; MOV is the
        // shift above. Thumb's: AND, BIC, ORR, ORN and EOR by `op`, and MVN, TST
        // and TEQ as Thumb has them.
        struct Data {
            uint32_t opcode;
            int thumb_op;
            uint32_t thumb_rd, thumb_rn;
        };
        static const Data kData[] = {{0, 0, 0, 1},  {1, 4, 0, 1},   {8, 0, 15, 1}, {9, 4, 15, 1},
                                     {12, 2, 0, 1}, {14, 1, 0, 1},  {15, 3, 0, 15}};
        uint64_t nth = 0;
        for (const Data& d : kData)
            for (uint32_t type = 0; type < 4; ++type)
                for (uint32_t amount : {0u, 1u, 2u, 8u, 16u, 31u}) {
                    if (type == 3 && amount == 0) continue;
                    Record arm, thumb;
                    // r0 = r1 op (r2 shifted).
                    const uint32_t rn = d.opcode == 15 ? 0 : 1;
                    const bool has_arm =
                        lowerArm(integerasm::dataByConstant(14, d.opcode, true, 0, rn, 2, type, amount), &arm);
                    const bool has_thumb = lowerThumb(
                        integerasm::thumbDataShifted(d.thumb_op, true, d.thumb_rd, d.thumb_rn, 2, type, amount), &thumb);
                    const std::string suffix = std::string(", ") + kShiftNames[type] + " by a constant, with the flags";
                    for (uint32_t value : kFew)
                        for (uint32_t first : {0x0F0F0F0Fu, 0xFFFFFFFFu}) {
                            CpuState c = start();
                            c.r[1] = first;
                            c.r[2] = value;
                            const uint32_t nzcv = kCarries[nth % 4];
                            flags(&c, nzcv);
                            snprintf(what, sizeof what, "r1 %08x, r2 %08x %s #%u, nzcv %x", first, value,
                                     kShiftNames[type], amount, nzcv);
                            if (has_arm) one(arm, suffix.c_str(), c, false, what);
                            if (has_thumb && nth % 3 == 0) {
                                ++thumb_cases;
                                one(thumb, suffix.c_str(), c, false, (std::string(what) + ", thumb").c_str());
                            }
                            ++nth;
                        }
                }
        // A constant: rotated, whose bit 31 is the carry, and not, which leaves
        // it. ARM's eight bits and their rotation; Thumb's twelve, a byte in one
        // of three patterns or seven bits rotated.
        struct Rotated {
            uint32_t rot, imm8;
        };
        static const Rotated kArm[] = {{0, 0xFF}, {1, 0xFF}, {4, 0xFF}, {1, 0x02}, {15, 0x3F}, {8, 0x01}, {12, 0x0F}};
        static const uint32_t kThumb[] = {0x0FF, 0x1AB, 0x2CD, 0x3EF, 0x400, 0x4FF, 0x580, 0x67F, 0xF00};
        static const uint32_t kMoves[][3] = {{13, 2, 15}, {15, 3, 15}};  // MOV, MVN: ARM's opcode, Thumb's op and rn
        for (int k = 0; k < 9; ++k) {
            const bool move = k >= 7;
            const uint32_t opcode = move ? kMoves[k - 7][0] : kData[k].opcode;
            const int thumb_op = move ? int(kMoves[k - 7][1]) : kData[k].thumb_op;
            const uint32_t thumb_rd = move ? 0 : kData[k].thumb_rd;
            const uint32_t thumb_rn = move ? kMoves[k - 7][2] : kData[k].thumb_rn;
            for (const Rotated& r : kArm) {
                Record rec;
                const uint32_t rn = opcode == 13 || opcode == 15 ? 0 : 1;
                if (!lowerArm(integerasm::dataConstant(14, opcode, true, 0, rn, r.rot, r.imm8), &rec)) continue;
                const uint32_t imm = (r.imm8 >> (2 * r.rot)) | (r.rot ? r.imm8 << (32 - 2 * r.rot) : 0);
                for (uint32_t first : kFew)
                    for (uint32_t nzcv : kCarries) {
                        CpuState c = start();
                        c.r[1] = first;
                        flags(&c, nzcv);
                        snprintf(what, sizeof what, "r1 %08x, #%08x, nzcv %x", first, imm, nzcv);
                        one(rec, ", a constant, with the flags", c, false, what);
                    }
            }
            for (uint32_t imm12 : kThumb) {
                Record rec;
                if (!lowerThumb(integerasm::thumbDataConstant(thumb_op, true, thumb_rd, thumb_rn, imm12), &rec))
                    continue;
                for (uint32_t first : kFew)
                    for (uint32_t nzcv : kCarries) {
                        CpuState c = start();
                        c.r[1] = first;
                        flags(&c, nzcv);
                        ++thumb_cases;
                        snprintf(what, sizeof what, "r1 %08x, #%08x, nzcv %x, thumb", first, rec.imm, nzcv);
                        one(rec, ", a constant, with the flags", c, false, what);
                    }
            }
        }
        // Under every condition: a shifted register and a rotated constant.
        struct Under {
            uint32_t word;
            const char* text;
        };
        for (uint32_t cond = 0; cond < 14; ++cond) {
            const Under forms[] = {
                {integerasm::dataByConstant(cond, 0, true, 0, 1, 2, 0, 4), "ands%s r0, r1, r2, lsl #4"},
                {integerasm::dataByConstant(cond, 8, true, 0, 1, 2, 1, 1), "tst%s r1, r2, lsr #1"},
                {integerasm::dataConstant(cond, 1, true, 0, 1, 1, 0x02), "eors%s r0, r1, #0x80000000"},
            };
            for (const Under& f : forms) {
                Record rec;
                if (!lowerArm(f.word, &rec)) continue;
                char text[64];
                snprintf(text, sizeof text, f.text, kConds[cond]);
                for (uint32_t nzcv = 0; nzcv < 16; ++nzcv) {
                    CpuState c = start();
                    c.r[1] = 0xF0F0F0F1u;
                    c.r[2] = 0x80000001u;
                    flags(&c, nzcv);
                    snprintf(what, sizeof what, "%s: nzcv %x", text, nzcv);
                    one(rec, ", with the flags, under a condition", c, false, what);
                }
            }
        }
    }

    // ---- a rotated operand of a sum ----
    void rotatedSums() {
        char what[160];
        // ADD 4, SUB 2, RSB 3, ADC 5, SBC 6, RSC 7, CMP 10, CMN 11; Thumb's ADD 8,
        // SUB 13, ADC 10, SBC 11, RSB 14.
        struct Sum {
            uint32_t opcode;
            int thumb_op;
        };
        static const Sum kSums[] = {{4, 8}, {2, 13}, {3, 14}, {5, 10}, {6, 11}, {7, -1}, {10, -1}, {11, -1}};
        uint64_t nth = 0;
        for (const Sum& sum : kSums)
            for (int s = sum.opcode >= 10 ? 1 : 0; s < 2; ++s)
                for (uint32_t amount : {1u, 2u, 8u, 27u, 31u}) {
                    Record arm, thumb;
                    const bool has_arm =
                        lowerArm(integerasm::dataByConstant(14, sum.opcode, s, 0, 1, 2, 3, amount), &arm);
                    const bool has_thumb =
                        sum.thumb_op >= 0 &&
                        lowerThumb(integerasm::thumbSumShifted(uint32_t(sum.thumb_op), s, 0, 1, 2, 3, amount), &thumb);
                    const char* suffix =
                        s && sum.opcode < 10 ? ", ror by a constant, with the flags" : ", ror by a constant";
                    for (uint32_t value : kFew)
                        for (uint32_t first : {0x00000001u, 0x7FFFFFFFu, 0xFFFFFFFFu}) {
                            CpuState c = start();
                            c.r[1] = first;
                            c.r[2] = value;
                            const uint32_t nzcv = kCarries[nth % 4];
                            flags(&c, nzcv);
                            snprintf(what, sizeof what, "r1 %08x, r2 %08x ror #%u, nzcv %x", first, value, amount,
                                     nzcv);
                            if (has_arm) one(arm, suffix, c, false, what);
                            if (has_thumb && nth % 3 == 0) {
                                ++thumb_cases;
                                one(thumb, suffix, c, false, (std::string(what) + ", thumb").c_str());
                            }
                            ++nth;
                        }
                }
    }

    // ---- the table branches ----
    void tables() {
        char what[160];
        // A table in the window, which the digest takes, by a register: an
        // index from nought, the top of a byte, and back from the table.
        for (int half = 0; half < 2; ++half) {
            Record rec;
            if (!lowerThumb(integerasm::thumbTable(half, 1, 2), &rec)) continue;
            for (uint32_t index : {0u, 1u, 2u, 3u, 7u, 31u, 63u, 0xFFFFFFF8u}) {
                CpuState c = start();
                c.r[1] = kWindow + 96;
                c.r[2] = index;
                ++thumb_cases;
                snprintf(what, sizeof what, "%s [r1, r2%s]: r2 %08x, thumb", half ? "tbh" : "tbb",
                         half ? ", lsl #1" : "", index);
                one(rec, " by a register", c, true, what);
            }
        }
        // The table after the instruction, as a compiler lays a switch out: the
        // base is the pc. Its entries are written in front of each case.
        uint8_t table[128];
        for (uint32_t i = 0; i < sizeof table; ++i) table[i] = uint8_t(i * 37 + 5);
        for (int half = 0; half < 2; ++half) {
            Record rec;
            if (!lowerThumb(integerasm::thumbTable(half, 15, 2), &rec)) continue;
            for (uint32_t index : {0u, 1u, 5u, 17u, 40u, 63u}) {
                memcpy(p.w.memory.host(kAt + 4), table, sizeof table);
                CpuState c = start();
                c.r[2] = index;
                ++thumb_cases;
                snprintf(what, sizeof what, "%s [pc, r2%s]: r2 %u, thumb", half ? "tbh" : "tbb", half ? ", lsl #1" : "",
                         index);
                one(rec, " of the pc", c, false, what);
            }
            // Under a condition, which is the last of an IT block: the record with
            // the condition put in here as the lowering puts it.
            for (uint32_t cond = 0; cond < 14; ++cond)
                for (uint32_t nzcv = 0; nzcv < 16; ++nzcv) {
                    memcpy(p.w.memory.host(kAt + 4), table, sizeof table);
                    Record under = rec;
                    under.cond = uint8_t(cond);
                    CpuState c = start();
                    c.r[2] = 9;
                    flags(&c, nzcv);
                    ++thumb_cases;
                    snprintf(what, sizeof what, "%s%s [pc, r2%s]: nzcv %x, thumb", half ? "tbh" : "tbb", kConds[cond],
                             half ? ", lsl #1" : "", nzcv);
                    made(under, " under a condition", c, false, what);
                }
        }
    }

    // What is put through every group's cases.
    void all() {
        shifts();
        shiftedOperands();
        bitFields();
        pairs();
        calls();
        longs();
        shiftsWithTheFlags();
        logicalWithTheFlags();
        rotatedSums();
        tables();
    }
};

}  // namespace integercases

int integer(int argc, char** argv, const Options& opt) {
    return oracle<integercases::Run>(
        "integer", argc, argv, opt,
        [](const integercases::Run& run) {
            char b[160];
            snprintf(b, sizeof b, ", %llu of the cases from the Thumb encoding, %llu of records made here",
                     (unsigned long long)run.thumb_cases, (unsigned long long)run.made_here);
            return std::string(b) + run.blocksSaid();
        },
        true);
}

}  // namespace interpreter_diff
