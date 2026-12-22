// Part of core/host/m32run.cpp: an encoder of guest machine code, for the
// differentials that want real encodings and not records somebody made up.
//
// `m32run --interpreter-diff gen` runs what it assembles in two interpreters, and
// `m32run --lower-diff gen` puts it through two lowerings: one encoder, so
// that what the lowering is held on is what the engines are run on. A seed
// makes the same units in either. The scalar floating point's encodings are
// here (vfpasm), because the encoder draws from them and the vfp mode
// assembles its cases with them; NEON's are probe_interpreter_neon.cpp's, which
// defines the three NEON members below.
namespace guestasm {

uint64_t mix(uint64_t a, uint64_t b) {
    uint64_t x = a + 0x9E3779B97F4A7C15ull + (b << 6) + (b >> 2);
    x ^= b * 0xBF58476D1CE4E5B9ull;
    x ^= x >> 30;
    x *= 0xBF58476D1CE4E5B9ull;
    x ^= x >> 27;
    x *= 0x94D049BB133111EBull;
    x ^= x >> 31;
    return x;
}

struct Rng {
    uint64_t s;
    explicit Rng(uint64_t seed) : s(mix(seed, 0x1234567) | 1) {}
    uint64_t next() {
        s ^= s << 13;
        s ^= s >> 7;
        s ^= s << 17;
        return s;
    }
    uint32_t u32() { return static_cast<uint32_t>(next() >> 16); }
    uint32_t below(uint32_t n) { return n ? u32() % n : 0; }
    bool one_in(uint32_t n) { return below(n) == 0; }
};

// ---- the scalar floating point's encodings --------------------------------------
//
// The encodings, in ARM with the condition given; the same word with its
// halves in the other order is the Thumb encoding of the unconditional one.
namespace vfpasm {

// A VFP register in each of the three places an encoding has one: a single's
// number is split with its low bit apart, a double's with its high bit apart.
uint32_t d(uint32_t r, bool dbl) {
    return dbl ? ((r >> 4) << 22) | ((r & 15) << 12) : ((r & 1) << 22) | ((r >> 1) << 12);
}
uint32_t n(uint32_t r, bool dbl) {
    return dbl ? ((r >> 4) << 7) | ((r & 15) << 16) : ((r & 1) << 7) | ((r >> 1) << 16);
}
uint32_t m(uint32_t r, bool dbl) {
    return dbl ? ((r >> 4) << 5) | (r & 15) : ((r & 1) << 5) | (r >> 1);
}
uint32_t sz(bool dbl) { return dbl ? 0x100u : 0u; }

enum Arith { MLA, MLS, NMLS, NMLA, MUL, NMUL, ADD, SUB, DIV, FNMS, FNMA, FMA, FMS, ARITH_COUNT };
constexpr uint32_t kArith[ARITH_COUNT] = {
    0x0E000A00, 0x0E000A40, 0x0E100A00, 0x0E100A40, 0x0E200A00, 0x0E200A40, 0x0E300A00,
    0x0E300A40, 0x0E800A00, 0x0E900A00, 0x0E900A40, 0x0EA00A00, 0x0EA00A40,
};
inline bool accumulates(int k) { return k <= NMLA || k >= FNMS; }
uint32_t arith(uint32_t c, int k, bool dbl, uint32_t rd, uint32_t rn, uint32_t rm) {
    return (c << 28) | kArith[k] | sz(dbl) | d(rd, dbl) | n(rn, dbl) | m(rm, dbl);
}
enum Unary { MOV, ABS, NEG, SQRT, UNARY_COUNT };
constexpr uint32_t kUnary[UNARY_COUNT] = {0x0EB00A40, 0x0EB00AC0, 0x0EB10A40, 0x0EB10AC0};
uint32_t unary(uint32_t c, int k, bool dbl, uint32_t rd, uint32_t rm) {
    return (c << 28) | kUnary[k] | sz(dbl) | d(rd, dbl) | m(rm, dbl);
}
uint32_t cmp(uint32_t c, bool dbl, bool e, uint32_t rd, uint32_t rm) {
    return (c << 28) | 0x0EB40A40 | (e ? 0x80u : 0u) | sz(dbl) | d(rd, dbl) | m(rm, dbl);
}
uint32_t cmpZero(uint32_t c, bool dbl, bool e, uint32_t rd) {
    return (c << 28) | 0x0EB50A40 | (e ? 0x80u : 0u) | sz(dbl) | d(rd, dbl);
}
// Between the two precisions: `from_dbl` is the source's.
uint32_t cvtPrecision(uint32_t c, bool from_dbl, uint32_t rd, uint32_t rm) {
    return (c << 28) | 0x0EB70AC0 | sz(from_dbl) | d(rd, !from_dbl) | m(rm, from_dbl);
}
// An integer in a single register to a float.
uint32_t cvtFromInt(uint32_t c, bool dbl, bool is_signed, uint32_t rd, uint32_t rm) {
    return (c << 28) | 0x0EB80A40 | (is_signed ? 0x80u : 0u) | sz(dbl) | d(rd, dbl) | m(rm, false);
}
// A float to an integer in a single register: toward zero, or (VCVTR) by FPSCR.
uint32_t cvtToInt(uint32_t c, bool dbl, bool is_signed, bool by_fpscr, uint32_t rd, uint32_t rm) {
    return (c << 28) | 0x0EBC0A40 | (is_signed ? 0x10000u : 0u) | (by_fpscr ? 0u : 0x80u) | sz(dbl) |
           d(rd, false) | m(rm, dbl);
}
// To and from fixed point, on one register, with `frac` fraction bits of thirty-two.
uint32_t cvtFixed(uint32_t c, bool dbl, bool to_fixed, bool is_unsigned, uint32_t rd, uint32_t frac) {
    const uint32_t imm5 = 32 - frac;
    return (c << 28) | 0x0EBA0AC0 | (to_fixed ? 0x40000u : 0u) | (is_unsigned ? 0x10000u : 0u) | sz(dbl) |
           d(rd, dbl) | ((imm5 & 1) << 5) | (imm5 >> 1);
}
uint32_t movImm(uint32_t c, bool dbl, uint32_t rd, uint32_t imm8) {
    return (c << 28) | 0x0EB00A00 | sz(dbl) | d(rd, dbl) | ((imm8 >> 4) << 16) | (imm8 & 15);
}
uint32_t movCoreSingle(uint32_t c, bool to_core, uint32_t rt, uint32_t rs) {
    return (c << 28) | 0x0E000A10 | (to_core ? 0x100000u : 0u) | (rt << 12) | n(rs, false);
}
uint32_t movCoresDouble(uint32_t c, bool to_cores, uint32_t rt, uint32_t rt2, uint32_t rd) {
    return (c << 28) | 0x0C400B10 | (to_cores ? 0x100000u : 0u) | (rt2 << 16) | (rt << 12) | m(rd, true);
}
uint32_t movCoresSingles(uint32_t c, bool to_cores, uint32_t rt, uint32_t rt2, uint32_t rs) {
    return (c << 28) | 0x0C400A10 | (to_cores ? 0x100000u : 0u) | (rt2 << 16) | (rt << 12) | m(rs, false);
}
uint32_t mrs(uint32_t c, uint32_t rt) { return (c << 28) | 0x0EF10A10 | (rt << 12); }
uint32_t msr(uint32_t c, uint32_t rt) { return (c << 28) | 0x0EE10A10 | (rt << 12); }
uint32_t loadStore(uint32_t c, bool load, bool dbl, bool up, uint32_t rd, uint32_t rn, uint32_t imm8) {
    return (c << 28) | 0x0D000A00 | (up ? 0x800000u : 0u) | (load ? 0x100000u : 0u) | (rn << 16) | sz(dbl) |
           d(rd, dbl) | imm8;
}
// The block moves: increment-after or decrement-before, `count` registers
// from `first`, and the deprecated form that steps a word further.
uint32_t multi(uint32_t c, bool load, bool dbl, bool db, bool wb, uint32_t rn, uint32_t first, uint32_t count,
               bool extra_word) {
    const uint32_t imm8 = (dbl ? 2 * count : count) + (extra_word ? 1 : 0);
    return (c << 28) | 0x0C000A00 | (db ? 0x1000000u : 0x800000u) | (wb ? 0x200000u : 0u) |
           (load ? 0x100000u : 0u) | (rn << 16) | sz(dbl) | d(first, dbl) | imm8;
}

}  // namespace vfpasm

// ---- the encoder ---------------------------------------------------------------
//
// Real machine code, so that what is compared is what the lowering makes of an
// encoding and not what somebody thought a record looks like: a Thumb-2
// modified immediate is twelve bits here, and whether its constant was a byte
// pattern or a rotation is the lowering's to keep and the engines' to read
// back. Each unit is one instruction, or an IT instruction and the one to four
// it covers; a unit capstone will not name is dropped.

struct Unit {
    bool thumb = false;
    std::vector<uint8_t> bytes;
    void arm(uint32_t w) {
        for (int i = 0; i < 4; ++i) bytes.push_back(uint8_t(w >> (8 * i)));
    }
    void t16(uint32_t h) {
        bytes.push_back(uint8_t(h));
        bytes.push_back(uint8_t(h >> 8));
    }
    void t32(uint32_t h1, uint32_t h2) {
        t16(h1 & 0xFFFF);
        t16(h2 & 0xFFFF);
    }
};

struct Encoder {
    Rng& rng;
    explicit Encoder(Rng& r) : rng(r) {}
    // A register an instruction may name anywhere: not sp, not pc.
    uint32_t reg() {
        static const uint8_t k[] = {0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 14};
        return k[rng.below(sizeof k)];
    }
    uint32_t lo() { return rng.below(8); }
    // A base: now and then the stack pointer.
    uint32_t base() { return rng.one_in(8) ? 13 : reg(); }
    uint32_t cond() { return rng.one_in(3) ? rng.below(14) : 14; }
    uint32_t bit() { return rng.below(2); }

    // ---- ARM ----
    void armDataProcessing(Unit* u) {
        const uint32_t c = cond() << 28;
        uint32_t op = rng.below(16);
        uint32_t s = bit();
        uint32_t rn = reg(), rd = reg();
        if (op >= 8 && op <= 11) {
            s = 1;
            rd = 0;
        }
        if (op == 13 || op == 15) rn = 0;
        const uint32_t form = rng.below(8);
        if (form == 0 && !(op >= 8 && op <= 11)) {
            // Now and then the pc: read as an operand, or written.
            if (bit()) rn = (op == 13 || op == 15) ? 0 : 15;
            else {
                rd = 15;
                s = 0;
            }
        }
        const uint32_t head = c | (op << 21) | (s << 20) | (rn << 16) | (rd << 12);
        if (form < 3) {
            u->arm(head | (1u << 25) | (rng.below(16) << 8) | rng.below(256));
        } else if (form < 6) {
            // Every shift, with the amounts that mean something else: LSL #0,
            // LSR #32, ASR #32 and RRX.
            const uint32_t amount = rng.one_in(3) ? 0 : rng.below(32);
            u->arm(head | (amount << 7) | (rng.below(4) << 5) | reg());
        } else {
            u->arm((head & ~(15u << 12) & ~(15u << 16)) | ((rn == 15 ? 1 : rn) << 16) |
                   ((rd == 15 ? 2 : rd) << 12) | (reg() << 8) | (rng.below(4) << 5) | 0x10 | reg());
        }
    }
    void armMisc(Unit* u) {
        const uint32_t c = cond() << 28;
        const uint32_t a = reg(), b = reg(), d = reg(), e = reg();
        switch (rng.below(34)) {
            case 0: u->arm(c | 0x03000000 | (rng.below(16) << 16) | (d << 12) | rng.below(4096)); break;
            case 1: u->arm(c | 0x03400000 | (rng.below(16) << 16) | (d << 12) | rng.below(4096)); break;
            case 2: u->arm(c | (bit() << 20) | (d << 16) | (b << 8) | 0x90 | a); break;              // MUL
            case 3: u->arm(c | 0x00200000 | (bit() << 20) | (d << 16) | (e << 12) | (b << 8) | 0x90 | a); break;
            case 4: u->arm(c | 0x00600000 | (d << 16) | (e << 12) | (b << 8) | 0x90 | a); break;    // MLS
            case 5: u->arm(c | 0x00400000 | (d << 16) | (e << 12) | (b << 8) | 0x90 | a); break;    // UMAAL
            case 6:  // UMULL UMLAL SMULL SMLAL
                u->arm(c | 0x00800000 | (rng.below(4) << 21) | (bit() << 20) | (d << 16) | (e << 12) |
                       (b << 8) | 0x90 | a);
                break;
            case 7: u->arm(c | 0x01000080 | (d << 16) | (e << 12) | (b << 8) | (rng.below(4) << 5) | a); break;
            case 8: u->arm(c | 0x01600080 | (d << 16) | (b << 8) | (rng.below(4) << 5) | a); break;  // SMULxy
            case 9: u->arm(c | 0x01200080 | (d << 16) | (e << 12) | (b << 8) | (bit() << 6) | a); break;
            case 10: u->arm(c | 0x012000A0 | (d << 16) | (b << 8) | (bit() << 6) | a); break;        // SMULWy
            case 11: u->arm(c | 0x01400080 | (d << 16) | (e << 12) | (b << 8) | (rng.below(4) << 5) | a); break;
            case 12: u->arm(c | 0x01000050 | (rng.below(4) << 21) | (a << 16) | (d << 12) | b); break;  // QADD..
            case 13: u->arm(c | 0x016F0F10 | (d << 12) | a); break;                                   // CLZ
            case 14:  // SMLAD SMUAD SMLSD SMUSD (+X)
                u->arm(c | 0x07000010 | (d << 16) | ((bit() ? 15 : e) << 12) | (b << 8) | (bit() << 6) |
                       (bit() << 5) | a);
                break;
            case 15:  // SMLALD SMLSLD
                u->arm(c | 0x07400010 | (d << 16) | (e << 12) | (b << 8) | (bit() << 6) | (bit() << 5) | a);
                break;
            case 16:  // SMMUL SMMLA (+R)
                u->arm(c | 0x07500010 | (d << 16) | ((bit() ? 15 : e) << 12) | (b << 8) | (bit() << 5) | a);
                break;
            case 17: u->arm(c | 0x075000D0 | (d << 16) | (e << 12) | (b << 8) | (bit() << 5) | a); break;
            case 18: u->arm(c | (bit() ? 0x07100010 : 0x07300010) | (d << 16) | 0xF000 | (b << 8) | a); break;
            case 19: u->arm(c | 0x07800010 | (d << 16) | ((bit() ? 15 : e) << 12) | (b << 8) | a); break;
            case 20:  // SSAT USAT
                u->arm(c | (bit() ? 0x06A00010 : 0x06E00010) | (rng.below(32) << 16) | (d << 12) |
                       (rng.below(32) << 7) | (bit() << 6) | a);
                break;
            case 21: {  // the parallel adds and subtracts
                static const uint8_t prefix[] = {1, 2, 3, 5, 6, 7}, op[] = {0, 1, 2, 3, 4, 7};
                u->arm(c | 0x06000F10 | (prefix[rng.below(6)] << 20) | (a << 16) | (d << 12) |
                       (op[rng.below(6)] << 5) | b);
                break;
            }
            case 22: u->arm(c | 0x06800FB0 | (a << 16) | (d << 12) | b); break;                       // SEL
            case 23: u->arm(c | 0x06800010 | (a << 16) | (d << 12) | (rng.below(32) << 7) | (bit() << 6) | b); break;
            case 24: {  // the extensions, with and without an addend, every rotation
                static const uint8_t op[] = {0, 2, 3, 4, 6, 7};
                u->arm(c | 0x06800070 | (op[rng.below(6)] << 20) | ((bit() ? 15 : a) << 16) | (d << 12) |
                       (rng.below(4) << 10) | b);
                break;
            }
            case 25: {
                static const uint32_t k[] = {0x06BF0F30, 0x06BF0FB0, 0x06FF0F30, 0x06FF0FB0};
                u->arm(c | k[rng.below(4)] | (d << 12) | a);
                break;
            }
            case 26: {  // UBFX SBFX
                const uint32_t lsb = rng.below(32), w = rng.below(32 - lsb);
                u->arm(c | (bit() ? 0x07E00050 : 0x07A00050) | (w << 16) | (d << 12) | (lsb << 7) | a);
                break;
            }
            case 27: {  // BFI BFC
                const uint32_t lsb = rng.below(32), msb = lsb + rng.below(32 - lsb);
                u->arm(c | 0x07C00010 | (msb << 16) | (d << 12) | (lsb << 7) | (bit() ? 15 : a));
                break;
            }
            case 28: u->arm(c | 0x010F0000 | (d << 12)); break;                                       // MRS
            case 29: u->arm(c | 0x0120F000 | ((1 + rng.below(3)) << 18) | a); break;                  // MSR
            case 30: u->arm(c | (bit() ? 0x012FFF10 : 0x012FFF30) | a); break;                        // BX BLX
            case 31: {  // B BL BLX
                const uint32_t off = rng.below(1 << 12) | (bit() ? 0xFFF000 : 0);
                if (rng.one_in(4)) u->arm(0xFA000000 | (bit() << 24) | off);
                else u->arm(c | (bit() ? 0x0A000000 : 0x0B000000) | off);
                break;
            }
            case 32: {  // the exclusives, CLREX and SWP
                static const uint32_t ld[] = {0x01900F9F, 0x01B00F9F, 0x01D00F9F, 0x01F00F9F};
                static const uint32_t st[] = {0x01800F90, 0x01A00F90, 0x01C00F90, 0x01E00F90};
                const uint32_t w = rng.below(4), even = rng.below(6) * 2;
                switch (rng.below(5)) {
                    case 0: case 1: u->arm(c | ld[w] | (a << 16) | ((w == 1 ? even : d) << 12)); break;
                    case 2: case 3: u->arm(c | st[w] | (a << 16) | (d << 12) | (w == 1 ? even : b)); break;
                    default:
                        if (bit()) u->arm(0xF57FF01F);
                        else u->arm(c | (bit() ? 0x01000090 : 0x01400090) | (a << 16) | (d << 12) | b);
                }
                break;
            }
            default: u->arm(c | 0x0320F000); break;  // NOP
        }
    }
    void armMemory(Unit* u) {
        const uint32_t c = cond() << 28;
        const uint32_t rt = rng.one_in(24) ? 15 : reg();
        uint32_t rn = base();
        const uint32_t p = bit(), up = bit();
        // Writeback into the register being moved is not an instruction.
        uint32_t w = p ? bit() : 0;
        if (rn == rt) w = 0;
        const bool post = !p;
        if (post && rn == rt) rn = rn == 0 ? 1 : 0;
        switch (rng.below(5)) {
            case 0: case 1: {  // LDR STR LDRB STRB, immediate
                const uint32_t load = bit(), byte = bit();
                const uint32_t t = (load || rt != 15) ? rt : 1;
                const uint32_t n = rng.one_in(10) ? 15 : rn;
                u->arm(c | 0x04000000 | (((n == 15) ? 1 : p) << 24) | (up << 23) | (byte << 22) |
                       ((n == 15 ? 0 : w) << 21) | ((n == 15 ? 1 : load) << 20) | (n << 16) |
                       ((byte && t == 15 ? 2 : t) << 12) | rng.below(rng.one_in(2) ? 64 : 4096));
                break;
            }
            case 2: {  // the same with a register offset, shifted
                const uint32_t load = bit(), byte = bit();
                const uint32_t t = (load && !byte) ? rt : (rt == 15 ? 3 : rt);
                u->arm(c | 0x06000000 | (p << 24) | (up << 23) | (byte << 22) | (w << 21) | (load << 20) |
                       (rn << 16) | (t << 12) | ((rng.one_in(2) ? 0 : rng.below(32)) << 7) |
                       (rng.below(4) << 5) | reg());
                break;
            }
            case 3: {  // LDRH STRH LDRSB LDRSH
                static const uint8_t kinds[][2] = {{1, 1}, {0, 1}, {1, 2}, {1, 3}};  // L, SH
                const auto& kd = kinds[rng.below(4)];
                const uint32_t t = rt == 15 ? 4 : rt;
                const uint32_t head = c | (p << 24) | (up << 23) | (w << 21) | (kd[0] << 20) | (rn << 16) |
                                      (t << 12) | 0x90 | (kd[1] << 5);
                if (bit()) {
                    const uint32_t imm = rng.below(256);
                    u->arm(head | (1u << 22) | ((imm >> 4) << 8) | (imm & 15));
                } else {
                    u->arm(head | reg());
                }
                break;
            }
            default: {  // LDRD STRD
                const uint32_t t = rng.below(6) * 2;
                uint32_t n = rn;
                if (n == t || n == t + 1) n = 12;
                const uint32_t head = c | (p << 24) | (up << 23) | (w << 21) | (n << 16) | (t << 12) |
                                      (bit() ? 0xD0 : 0xF0);
                if (bit()) {
                    const uint32_t imm = rng.below(256);
                    u->arm(head | (1u << 22) | ((imm >> 4) << 8) | (imm & 15));
                } else {
                    u->arm(head | (t == 10 ? 9 : 11));
                }
            }
        }
    }
    void armMulti(Unit* u) {
        const uint32_t c = cond() << 28;
        const uint32_t load = bit();
        const uint32_t rn = base();
        uint32_t list = rng.below(1 << 13) | (rng.one_in(3) ? 1u << 14 : 0);
        if (load && rng.one_in(4)) list |= 1u << 15;
        if (rng.one_in(3)) list = 1u << reg();
        uint32_t w = bit();
        // A base in the list with writeback is not an instruction.
        if (list & (1u << rn)) w = 0;
        if (!list) list = 0x10;
        u->arm(c | 0x08000000 | (bit() << 24) | (bit() << 23) | (w << 21) | (load << 20) | (rn << 16) | list);
    }

    // ---- VFP, in either set ----
    // One scalar floating-point instruction as an ARM word under `c`; the
    // Thumb encoding is the same word, unconditional, a halfword at a time.
    // Defined after the encodings, below.
    uint32_t vfpWord(uint32_t c);
    void armVfp(Unit* u) { u->arm(vfpWord(cond())); }
    // ---- NEON, in either set: probe_interpreter_neon.cpp ----
    uint32_t neonWord(uint32_t c, bool* has_cond);
    void armNeon(Unit* u);
    void thumbNeon(Unit* u);
    void thumbVfp(Unit* u) {
        const uint32_t w = vfpWord(14);
        u->t32(w >> 16, w);
    }

    // ---- Thumb ----
    uint32_t thumbImm12() {
        // i:imm3:imm8. Half of them one of the byte patterns, which are the
        // constants a rotation cannot be told from by looking at the value.
        if (bit()) return (rng.below(4) << 8) | (rng.one_in(8) ? 0 : rng.below(256));
        return rng.below(4096);
    }
    static void modImm(uint32_t imm12, uint32_t* h1, uint32_t* h2) {
        *h1 |= ((imm12 >> 11) & 1) << 10;
        *h2 |= (((imm12 >> 8) & 7) << 12) | (imm12 & 0xFF);
    }
    // One instruction that sets or leaves flags by its own S bit, usable
    // inside an IT block as well as outside one.
    void thumbWide(Unit* u) {
        static const uint8_t ops[] = {0, 1, 2, 3, 4, 8, 10, 11, 13, 14};
        const uint32_t op = ops[rng.below(sizeof ops)];
        const uint32_t s = bit();
        uint32_t rn = reg(), rd = reg();
        const uint32_t kind = rng.below(4);
        // The forms with no destination, and the two with no first operand.
        if (kind == 0 && (op == 0 || op == 4 || op == 8 || op == 13)) {
            const uint32_t h1 = (op << 5) | (1u << 4) | rn;
            if (bit()) {
                uint32_t a = 0xF000 | h1, b = 0x0F00;
                modImm(thumbImm12(), &a, &b);
                u->t32(a, b);
            } else {
                u->t32(0xEA00 | h1, 0x0F00 | shiftBits() | reg());
            }
            return;
        }
        if (kind == 1 && (op == 2 || op == 3)) rn = 15;
        const uint32_t h1 = (op << 5) | (s << 4) | rn;
        if (bit()) {
            uint32_t a = 0xF000 | h1, b = rd << 8;
            modImm(thumbImm12(), &a, &b);
            u->t32(a, b);
        } else {
            u->t32(0xEA00 | h1, (rd << 8) | shiftBits() | reg());
        }
    }
    // imm3:imm2:type for a shifted register, with the special amounts.
    uint32_t shiftBits() {
        const uint32_t amount = rng.one_in(3) ? 0 : rng.below(32);
        return ((amount >> 2) << 12) | ((amount & 3) << 6) | (rng.below(4) << 4);
    }
    void thumbNarrowAlu(Unit* u, bool in_it) {
        (void)in_it;
        switch (rng.below(9)) {
            case 0: u->t16((rng.below(3) << 11) | (rng.below(32) << 6) | (lo() << 3) | lo()); break;
            case 1: u->t16(0x1800 | (bit() << 9) | (lo() << 6) | (lo() << 3) | lo()); break;
            case 2: u->t16(0x1C00 | (bit() << 9) | (rng.below(8) << 6) | (lo() << 3) | lo()); break;
            case 3: u->t16(0x2000 | (rng.below(4) << 11) | (lo() << 8) | rng.below(256)); break;
            case 4: case 5: u->t16(0x4000 | (rng.below(16) << 6) | (lo() << 3) | lo()); break;
            case 6: {  // ADD CMP MOV with the high registers
                const uint32_t op = rng.below(3), rm = rng.one_in(12) ? 15 : reg(), rdn = reg();
                u->t16(0x4400 | (op << 8) | ((rdn >> 3) << 7) | (rm << 3) | (rdn & 7));
                break;
            }
            case 7: u->t16(0xB200 | (rng.below(4) << 6) | (lo() << 3) | lo()); break;
            default: {
                static const uint16_t k[] = {0xBA00, 0xBA40, 0xBAC0};
                u->t16(k[rng.below(3)] | (lo() << 3) | lo());
            }
        }
    }
    void thumbMisc(Unit* u) {
        const uint32_t a = reg(), b = reg(), d = reg(), e = reg();
        switch (rng.below(30)) {
            case 0: {  // MOVW MOVT ADDW SUBW
                static const uint16_t k[] = {0xF240, 0xF2C0, 0xF200, 0xF2A0};
                const uint32_t which = rng.below(4);
                uint32_t h1 = k[which] | (which < 2 ? rng.below(16) : (rng.one_in(8) ? 15 : a)), h2 = d << 8;
                modImm(rng.below(4096), &h1, &h2);
                u->t32(h1, h2);
                break;
            }
            case 1:  // LSL LSR ASR ROR by a register
                u->t32(0xFA00 | (rng.below(4) << 5) | (bit() << 4) | a, 0xF000 | (d << 8) | b);
                break;
            case 2:  // the extensions
                u->t32(0xFA00 | (rng.below(6) << 4) | (bit() ? 15 : a), 0xF080 | (d << 8) | (rng.below(4) << 4) | b);
                break;
            case 3: {  // the parallel adds and subtracts
                static const uint8_t op[] = {1, 2, 6, 5, 0, 4}, kind[] = {0, 1, 2, 4, 5, 6};
                u->t32(0xFA80 | (op[rng.below(6)] << 4) | a, 0xF000 | (d << 8) | (kind[rng.below(6)] << 4) | b);
                break;
            }
            case 4: u->t32(0xFA80 | a, 0xF080 | (d << 8) | (rng.below(4) << 4) | b); break;   // QADD..
            case 5: u->t32(0xFA90 | a, 0xF080 | (d << 8) | (rng.below(4) << 4) | a); break;   // REV..
            case 6: u->t32(0xFAA0 | a, 0xF080 | (d << 8) | b); break;                          // SEL
            case 7: u->t32(0xFAB0 | a, 0xF080 | (d << 8) | a); break;                          // CLZ
            case 8: u->t32(0xFB00 | a, ((bit() ? 15 : e) << 12) | (d << 8) | b); break;        // MUL MLA
            case 9: u->t32(0xFB00 | a, (e << 12) | (d << 8) | 0x10 | b); break;                // MLS
            case 10: u->t32(0xFB10 | a, ((bit() ? 15 : e) << 12) | (d << 8) | (rng.below(4) << 4) | b); break;
            case 11: u->t32(0xFB20 | a, ((bit() ? 15 : e) << 12) | (d << 8) | (bit() << 4) | b); break;
            case 12: u->t32(0xFB30 | a, ((bit() ? 15 : e) << 12) | (d << 8) | (bit() << 4) | b); break;
            case 13: u->t32(0xFB40 | a, ((bit() ? 15 : e) << 12) | (d << 8) | (bit() << 4) | b); break;
            case 14: u->t32(0xFB50 | a, ((bit() ? 15 : e) << 12) | (d << 8) | (bit() << 4) | b); break;
            case 15: u->t32(0xFB60 | a, (e << 12) | (d << 8) | (bit() << 4) | b); break;
            case 16: u->t32(0xFB70 | a, ((bit() ? 15 : e) << 12) | (d << 8) | b); break;       // USAD8
            case 17: {  // the long multiplies
                static const uint16_t k[][2] = {{0xFB80, 0x00}, {0xFBA0, 0x00}, {0xFBC0, 0x00}, {0xFBE0, 0x00},
                                                {0xFBE0, 0x60}, {0xFBC0, 0x80}, {0xFBC0, 0x90}, {0xFBC0, 0xA0},
                                                {0xFBC0, 0xB0}, {0xFBC0, 0xC0}, {0xFBC0, 0xD0}, {0xFBD0, 0xC0},
                                                {0xFBD0, 0xD0}};
                const auto& kd = k[rng.below(13)];
                u->t32(kd[0] | a, (e << 12) | (d << 8) | kd[1] | b);
                break;
            }
            case 18: u->t32((bit() ? 0xFB90 : 0xFBB0) | a, 0xF0F0 | (d << 8) | b); break;      // SDIV UDIV
            case 19: {  // SSAT USAT
                const uint32_t sh = rng.below(32);
                u->t32((bit() ? 0xF300 : 0xF380) | (bit() << 5) | a,
                       ((sh >> 2) << 12) | (d << 8) | ((sh & 3) << 6) | rng.below(32));
                break;
            }
            case 20: {  // SBFX UBFX
                const uint32_t lsb = rng.below(32), w = rng.below(32 - lsb);
                u->t32((bit() ? 0xF340 : 0xF3C0) | a, ((lsb >> 2) << 12) | (d << 8) | ((lsb & 3) << 6) | w);
                break;
            }
            case 21: {  // BFI BFC
                const uint32_t lsb = rng.below(32), msb = lsb + rng.below(32 - lsb);
                u->t32(0xF360 | (bit() ? 15 : a), ((lsb >> 2) << 12) | (d << 8) | ((lsb & 3) << 6) | msb);
                break;
            }
            case 22: u->t32(0xF3EF, 0x8000 | (d << 8)); break;                                  // MRS
            case 23: u->t32(0xF380 | a, 0x8000 | ((1 + rng.below(3)) << 10)); break;            // MSR
            case 24: u->t16(0x4700 | (bit() << 7) | (a << 3)); break;                           // BX BLX
            case 25: {  // B BL BLX, wide
                const uint32_t imm11 = rng.below(2048), imm10 = rng.below(64), s = bit();
                const uint32_t j = s ? 1 : bit();
                const uint32_t kind = rng.below(3);
                const uint32_t h2 = kind == 0 ? 0x9000 : kind == 1 ? 0xD000 : 0xC000;
                u->t32(0xF000 | (s << 10) | (s ? 0x3C0 | imm10 : imm10),
                       h2 | (j << 13) | (j << 11) | (kind == 2 ? imm11 & ~1u : imm11));
                break;
            }
            case 26: {  // a conditional branch, wide and narrow
                if (bit()) u->t32(0xF000 | (bit() << 10) | (rng.below(14) << 6) | rng.below(64), 0x8000 | rng.below(2048));
                else if (bit()) u->t16(0xD000 | (rng.below(14) << 8) | rng.below(256));
                else u->t16(0xE000 | rng.below(2048));
                break;
            }
            case 27: u->t16(0xB100 | (bit() << 11) | (bit() << 9) | (rng.below(32) << 3) | lo()); break;  // CBZ CBNZ
            case 28: u->t32(0xE8D0 | base(), 0xF000 | (bit() << 4) | b); break;                 // TBB TBH
            default: {  // the exclusives
                const uint32_t n = base();
                switch (rng.below(8)) {
                    case 0: u->t32(0xE850 | n, (d << 12) | 0x0F00 | rng.below(rng.one_in(2) ? 1 : 64)); break;
                    case 1: u->t32(0xE840 | n, (a << 12) | (d << 8) | rng.below(rng.one_in(2) ? 1 : 64)); break;
                    case 2: u->t32(0xE8D0 | n, (d << 12) | 0x0F4F); break;
                    case 3: u->t32(0xE8D0 | n, (d << 12) | 0x0F5F); break;
                    case 4: u->t32(0xE8D0 | n, (d << 12) | (e << 8) | 0x7F); break;
                    case 5: u->t32(0xE8C0 | n, (a << 12) | 0x0F40 | d); break;
                    case 6: u->t32(0xE8C0 | n, (a << 12) | 0x0F50 | d); break;
                    default: u->t32(0xE8C0 | n, (a << 12) | (e << 8) | 0x70 | d);
                }
            }
        }
    }
    void thumbMemory(Unit* u) {
        const uint32_t rt = rng.one_in(24) ? 15 : reg();
        const uint32_t rn = base();
        switch (rng.below(11)) {
            case 0: u->t16(0x5000 | (rng.below(8) << 9) | (lo() << 6) | (lo() << 3) | lo()); break;
            case 1: u->t16(0x6000 | (bit() << 12) | (bit() << 11) | (rng.below(32) << 6) | (lo() << 3) | lo()); break;
            case 2: u->t16(0x8000 | (bit() << 11) | (rng.below(32) << 6) | (lo() << 3) | lo()); break;
            case 3: u->t16(0x9000 | (bit() << 11) | (lo() << 8) | rng.below(64)); break;
            case 4: {  // literal loads, ADR and the stack pointer's adds
                switch (rng.below(4)) {
                    case 0: u->t16(0x4800 | (lo() << 8) | rng.below(256)); break;
                    case 1: u->t16(0xA000 | (bit() << 11) | (lo() << 8) | rng.below(256)); break;
                    case 2: u->t16(0xB000 | (bit() << 7) | rng.below(128)); break;
                    default: u->t32(0xF85F | (bit() << 7), ((rt == 15 ? 1 : rt) << 12) | rng.below(4096));
                }
                break;
            }
            case 5: case 6: {  // the wide loads and stores: imm12, imm8 with P, U and W, register
                static const uint16_t k[] = {0xF850, 0xF840, 0xF810, 0xF800, 0xF830, 0xF820, 0xF910, 0xF930};
                const uint32_t which = rng.below(8);
                const uint32_t t = (which == 0) ? rt : (rt == 15 ? 5 : rt);
                const uint32_t n = rn == t ? (t == 0 ? 1 : 0) : rn;
                switch (rng.below(3)) {
                    case 0: u->t32(k[which] | 0x80 | n, (t << 12) | rng.below(rng.one_in(2) ? 64 : 4096)); break;
                    case 1: {
                        uint32_t puw = rng.below(8);
                        if (!(puw & 5)) puw |= 4;
                        u->t32(k[which] | n, (t << 12) | 0x800 | (puw << 8) | rng.below(256));
                        break;
                    }
                    default: u->t32(k[which] | n, (t << 12) | (rng.below(4) << 4) | reg());
                }
                break;
            }
            case 7: {  // LDRD STRD
                const uint32_t t = reg(), t2 = reg();
                uint32_t puw = rng.below(8);
                if (!(puw & 5)) puw |= 4;
                uint32_t n = rn;
                if (n == t || n == t2) puw &= ~1u, puw |= 4;
                if (t == t2) break;
                u->t32(0xE840 | ((puw >> 2) << 8) | (((puw >> 1) & 1) << 7) | ((puw & 1) << 5) | (bit() << 4) | n,
                       (t << 12) | (t2 << 8) | rng.below(256));
                break;
            }
            case 8: {  // PUSH POP and the narrow block moves
                if (bit()) u->t16(0xB400 | (bit() << 11) | (bit() << 8) | (1 + rng.below(255)));
                else u->t16(0xC000 | (bit() << 11) | (lo() << 8) | (1 + rng.below(255)));
                break;
            }
            default: {  // LDM STM, wide
                const uint32_t load = bit(), db = bit();
                uint32_t list = rng.below(1 << 13) & ~(1u << 13);
                if (rng.one_in(3)) list |= 1u << 14;
                else if (load && rng.one_in(4)) list |= 1u << 15;
                uint32_t n = rn == 13 && bit() ? 13 : reg();
                uint32_t w = bit();
                if (list & (1u << n)) w = 0;
                // Fewer than two registers is not this encoding.
                if (__builtin_popcount(list) < 2) list |= 0x30;
                if (list & (1u << n)) w = 0;
                u->t32((db ? 0xE900 : 0xE880) | (w << 5) | (load << 4) | n, list);
            }
        }
    }
    void thumbIt(Unit* u) {
        // IT with one to four instructions, each on the condition or its
        // opposite; what it covers may not branch or set flags by encoding,
        // and the narrow arithmetic inside leaves them alone.
        const uint32_t first = rng.below(14), n = 1 + rng.below(4);
        uint32_t mask = 0x8;
        for (uint32_t i = 1; i < n; ++i) {
            const uint32_t then = bit();
            mask = (mask >> 1) | ((then ? first & 1 : (~first) & 1) << 3);
        }
        // The loop above builds the mask from the last instruction back; put
        // the terminating one where the count says.
        uint32_t m = 0;
        uint32_t bits = rng.below(8);
        for (uint32_t i = 1; i < n; ++i) m |= (((bits >> i) & 1) ? (first & 1) : ((~first) & 1)) << (4 - i);
        m |= 1u << (4 - n);
        (void)mask;
        u->t16(0xBF00 | (first << 4) | m);
        for (uint32_t i = 0; i < n; ++i) {
            switch (rng.below(6)) {
                case 0: thumbNarrowAlu(u, true); break;
                case 1: thumbWide(u); break;
                case 4: {
                    Unit one;
                    thumbVfp(&one);
                    u->bytes.insert(u->bytes.end(), one.bytes.begin(), one.bytes.end());
                    break;
                }
                case 5: {
                    Unit one;
                    thumbNeon(&one);
                    u->bytes.insert(u->bytes.end(), one.bytes.begin(), one.bytes.end());
                    break;
                }
                case 2: {
                    Unit one;
                    one.thumb = true;
                    thumbMemory(&one);
                    // Nothing that loads the pc but in the last place.
                    if (one.bytes.empty()) thumbNarrowAlu(u, true);
                    else u->bytes.insert(u->bytes.end(), one.bytes.begin(), one.bytes.end());
                    break;
                }
                default: {
                    Unit one;
                    thumbMiscNoBranch(&one);
                    u->bytes.insert(u->bytes.end(), one.bytes.begin(), one.bytes.end());
                }
            }
        }
    }
    void thumbMiscNoBranch(Unit* u) {
        for (;;) {
            Unit one;
            const uint64_t was = rng.s;
            Rng probe(was);
            (void)probe;
            thumbMisc(&one);
            // The cases 24 to 28 are the branches; anything of two halfwords
            // whose first is not one of theirs is kept.
            if (one.bytes.size() == 4) {
                const uint32_t h1 = one.bytes[0] | (one.bytes[1] << 8);
                if ((h1 & 0xF800) == 0xF000 && (one.bytes[3] & 0x80)) continue;  // B, BL, BLX, MRS, MSR
                if ((h1 & 0xFFF0) == 0xE8D0 && (one.bytes[3] & 0xF0) == 0xF0 && !(one.bytes[2] & 0xE0))
                    continue;  // TBB, TBH
                *u = one;
                return;
            }
        }
    }

    Unit make() {
        Unit u;
        u.thumb = bit();
        if (!u.thumb) {
            switch (rng.below(15)) {
                case 0: case 1: case 2: case 3: armDataProcessing(&u); break;
                case 4: case 5: armMisc(&u); break;
                case 6: case 7: case 8: armMemory(&u); break;
                case 9: armMulti(&u); break;
                case 10: case 11: armVfp(&u); break;
                default: armNeon(&u);
            }
        } else {
            switch (rng.below(17)) {
                case 0: case 1: case 2: case 3: thumbWide(&u); break;
                case 4: thumbNarrowAlu(&u, false); break;
                case 5: case 6: thumbMisc(&u); break;
                case 7: case 8: case 9: thumbMemory(&u); break;
                case 10: case 11: thumbIt(&u); break;
                case 12: case 13: thumbVfp(&u); break;
                default: thumbNeon(&u);
            }
        }
        return u;
    }
};

uint32_t Encoder::vfpWord(uint32_t c) {
    using namespace vfpasm;
    const bool dbl = bit();
    const uint32_t d = rng.below(32), n = rng.below(32), m = rng.below(32);
    switch (rng.below(18)) {
        case 0: case 1: case 2: case 3: case 4: case 5:
            return arith(c, rng.below(ARITH_COUNT), dbl, d, n, m);
        case 6: return unary(c, rng.below(UNARY_COUNT), dbl, d, m);
        case 7: return bit() ? cmp(c, dbl, bit(), d, m) : cmpZero(c, dbl, bit(), d);
        case 8: {
            const uint32_t which = rng.below(4);
            if (which == 0) return cvtPrecision(c, dbl, d, m);
            if (which == 1) return cvtFromInt(c, dbl, bit(), d, m);
            return cvtToInt(c, dbl, bit(), which == 2, d, m);
        }
        case 9: return cvtFixed(c, dbl, bit(), bit(), d, 1 + rng.below(32));
        case 10: return movImm(c, dbl, d, rng.below(256));
        case 11: {
            const uint32_t rt = reg();
            uint32_t rt2 = reg();
            if (rt2 == rt) rt2 = rt == 0 ? 1 : 0;
            switch (rng.below(3)) {
                case 0: return movCoreSingle(c, bit(), rt, d);
                case 1: return movCoresDouble(c, bit(), rt, rt2, d);
                default: return movCoresSingles(c, bit(), rt, rt2, rng.below(31));
            }
        }
        case 12: return bit() ? mrs(c, rng.one_in(3) ? reg() : 15) : msr(c, reg());
        case 13: case 14: {
            // Off a register, or for a load the pc: a literal.
            const bool load = bit();
            const uint32_t rn = load && rng.one_in(6) ? 15 : base();
            return loadStore(c, load, dbl, bit(), d, rn, rng.below(rng.one_in(2) ? 16 : 256));
        }
        default: {
            const uint32_t count = 1 + rng.below(rng.one_in(4) ? 16 : 4);
            const uint32_t first = rng.below(33 - count);
            const bool db = bit();
            return multi(c, bit(), dbl, db, db || bit(), base(), first, count, dbl && rng.one_in(4));
        }
    }
}

}  // namespace guestasm
