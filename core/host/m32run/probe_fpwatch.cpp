// Part of core/host/m32run.cpp: --fpwatch-births.
//
// IOS32_FPWATCH names the pc of each float that leaves any sane range from
// operands that were in it: the first forty a scalar instruction makes and
// the first forty NEON makes in lane 0, a line each on stderr. This runs the
// records that decide what those lines are, each a step of the Rust
// interpreter's (Interpreter::stepRecordRust), and says nothing of its own
// on stderr: with the variable set, what is there is the interpreter's
// report, and a check holds it to the lines it has always been.
//
// On stdout, a line a record, so that a reader can put the two side by
// side: what was run and what it left in the destination's first single.
namespace fpwatchprobe {

struct Probe {
    Interpreter& in;
    uint32_t pc = 0x00200000u;

    static uint32_t bits(float f) {
        uint32_t b;
        memcpy(&b, &f, 4);
        return b;
    }

    void say(const char* what, const Record& rec, bool ran) {
        printf("%-34s %-8s %s s0=%08x\n", what, irOpName(rec.op), ran ? "ran" : "stopped",
               static_cast<uint32_t>(in.cpu().d[0]));
    }

    bool step(const Record& rec) {
        uint32_t next = 0;
        return in.stepRecordRust(rec, pc, &next) == IOS32_STEP_DONE;
    }

    // The instruction the report names is the one the loop last began: a
    // stop at `pc` is how a record run by itself says which that is.
    void at(uint32_t where) {
        Record stop{};
        stop.op = OP_UNSUPPORTED;
        stop.cond = 14;
        stop.size = 4;
        pc = where;
        step(stop);
    }

    // rd = s0 (the accumulator), rn = s2, rm = s4; or d0, d1, d2 for doubles.
    void scalar(const char* what, uint16_t op, float a, float b, float acc, bool dbl = false) {
        Record rec{};
        rec.op = op;
        rec.cond = 14;
        rec.size = 4;
        rec.extra = dbl ? FP_DOUBLE : 0;
        rec.rd = 0;
        rec.rn = dbl ? 1 : 2;
        rec.rm = dbl ? 2 : 4;
        rec.rs = 0xFF;
        if (dbl) {
            in.cpu().setDbl(0, acc);
            in.cpu().setDbl(1, a);
            in.cpu().setDbl(2, b);
        } else {
            in.cpu().setS(0, acc);
            in.cpu().setS(2, a);
            in.cpu().setS(4, b);
        }
        say(what, rec, step(rec));
    }

    // rd = d0 or q0, rn = d2 or q1, rm = d4 or q2; `x` and `y` are lane 0 and
    // `rest` every other lane of both. With `lane` set the second operand is
    // that lane of d4, broadcast.
    void vector(const char* what, uint16_t op, float x, float y, float acc, float rest, bool quad = false,
                int lane = -1, uint8_t kind = NK_FLOAT) {
        Record rec{};
        rec.op = op;
        rec.cond = 14;
        rec.size = 4;
        rec.extra = neonExtra(quad, 2, kind) | (lane >= 0 ? NEON_BYLANE : 0);
        rec.rd = 0;
        rec.rn = 2;
        rec.rm = 4;
        rec.rs = 0xFF;
        rec.imm = lane >= 0 ? static_cast<uint32_t>(lane) : 0;
        auto fill = [&](int d, float first, float others) {
            for (int half = 0; half < 2; ++half) {
                const uint64_t lo = bits(half == 0 ? first : others), hi = bits(others);
                in.cpu().d[d + half] = lo | (hi << 32);
            }
        };
        fill(0, acc, acc);
        fill(2, x, rest);
        fill(4, lane > 0 ? rest : y, lane > 0 ? y : rest);
        say(what, rec, step(rec));
    }
};

int run() {
    using namespace interpreter_diff;
    std::string err;
    Image empty;
    World w;
    if (!emptyImage(&empty, &err) || !w.open(empty, true, &err)) {
        fprintf(stderr, "fpwatch-births: %s\n", err.c_str());
        return 2;
    }
    installFaultHandler(w.memory);
    Interpreter in(empty, w.memory, w.loader);
    in.setUseRecompiler(false);
    in.setRecompilerInner(false);
    Probe p{in};
    const float inf = __builtin_inff(), nan = __builtin_nanf("");

    // ---- scalar: every instruction that can make one, and what is none.
    p.at(0x00201000u);
    p.scalar("a product out of range", OP_VMUL, 50000.0f, 40000.0f, 7.0f);
    p.scalar("a sum", OP_VADD, 9.0e8f, 9.0e8f, 7.0f);
    p.scalar("a difference, negative", OP_VSUB, -1.0e9f, 1.0e9f, 7.0f);
    p.at(0x00201abcu);
    p.scalar("a quotient by nought", OP_VDIV, 1.0f, 0.0f, 7.0f);
    p.scalar("a quotient, minus infinity", OP_VDIV, -1.0f, 0.0f, 7.0f);
    p.scalar("a negated product", OP_VNMUL, 1.0e5f, 1.0e5f, 7.0f);
    p.scalar("an accumulator named", OP_VMLA, 1.0e9f, 3.0f, 1.5f);
    p.scalar("an accumulator out of range", OP_VMLA, 2.0f, 3.0f, 3.0e9f);
    p.scalar("the product taken from it", OP_VMLS, 1.0e9f, 3.0f, -0.25f);
    p.scalar("negated, and the sum", OP_VNMLA, 1.0e9f, 3.0f, 123456.7f);
    p.scalar("negated accumulator", OP_VNMLS, 1.0e9f, 3.0f, 1.0e-5f);
    p.scalar("fused", OP_VFMA, 1.0e9f, 3.0f, 0.0001f);
    p.scalar("fused, subtracted", OP_VFMS, 1.0e9f, 3.0f, 1234567.0f);
    p.scalar("fused, negated", OP_VFNMA, 1.0e9f, 3.0f, -0.0f);
    p.scalar("fused, negated accumulator", OP_VFNMS, 1.0e9f, 3.0f, 3.4028235e38f);
    p.scalar("an overflow", OP_VMUL, 1.0e9f, 1.0e9f, 7.0f);
    p.scalar("just past the edge", OP_VMUL, 2.0f, 5.0e8f + 64.0f, 7.0f);
    p.at(0);
    p.scalar("at no address", OP_VADD, 1.0e9f, 9.0e8f, 7.0f);
    p.at(0x00202000u);
    p.scalar("an operand already out", OP_VMUL, 2.0e9f, 2.0f, 7.0f);
    p.scalar("the other operand already out", OP_VMUL, 2.0f, -2.0e9f, 7.0f);
    p.scalar("in range", OP_VMUL, 30000.0f, 30000.0f, 7.0f);
    p.scalar("exactly the edge", OP_VADD, 1.0e9f, 0.0f, 7.0f);
    p.scalar("a NaN made", OP_VDIV, 0.0f, 0.0f, 7.0f);
    p.scalar("a NaN consumed", OP_VMUL, nan, 2.0f, 7.0f);
    p.scalar("an infinity consumed", OP_VMUL, inf, 2.0f, 7.0f);
    p.scalar("doubles are not looked at", OP_VMUL, 50000.0f, 40000.0f, 7.0f, true);
    p.scalar("not arithmetic", OP_VSQRT, 4.0e18f, 4.0e18f, 7.0f);

    // ---- NEON: lane 0 of a float arithmetic instruction.
    p.at(0x00203000u);
    p.vector("a product in lane 0", OP_VN_MUL, 50000.0f, 40000.0f, 7.0f, 1.0f);
    p.vector("a product in lane 1 alone", OP_VN_MUL, 1.0f, 1.0f, 7.0f, 60000.0f);
    p.vector("a sum, on a Q register", OP_VN_ADD, 9.0e8f, 9.0e8f, 7.0f, 1.0f, true);
    p.vector("a difference", OP_VN_SUB, -1.0e9f, 1.0e9f, 7.0f, 1.0f);
    p.vector("a product accumulated", OP_VN_MLA, 1.0e9f, 3.0f, 1.5f, 1.0f);
    p.vector("a product taken away", OP_VN_MLS, 1.0e9f, 3.0f, 1.5f, 1.0f, true);
    p.vector("fused", OP_VN_FMA, 1.0e9f, 3.0f, 0.5f, 1.0f);
    p.vector("fused, taken away", OP_VN_FMS, 1.0e9f, 3.0f, 0.5f, 1.0f);
    p.vector("by a lane, the first", OP_VN_MUL, 1.0e5f, 1.0e5f, 7.0f, 1.0f, false, 0);
    p.vector("by a lane, the second", OP_VN_MUL, 1.0e5f, 1.0e5f, 7.0f, 1.0f, true, 1);
    p.vector("an overflow", OP_VN_MUL, 1.0e9f, 1.0e9f, 7.0f, 1.0f);
    p.vector("the larger of two in range", OP_VN_MAX, 1.0e9f, 2.0f, 7.0f, 1.0f);
    p.vector("the smaller", OP_VN_MIN, -1.0e9f, 2.0f, 7.0f, 1.0f);
    p.vector("an operand already out", OP_VN_MUL, 2.0e9f, 2.0f, 7.0f, 1.0f);
    p.vector("a NaN made", OP_VN_MUL, inf, 0.0f, 7.0f, 1.0f);
    p.vector("integer lanes", OP_VN_MUL, 50000.0f, 40000.0f, 7.0f, 1.0f, false, -1, NK_SIGNED);

    // ---- forty of each are said, and the kinds are counted apart.
    p.at(0x00204000u);
    for (int i = 0; i < 44; ++i) p.scalar("one more", OP_VMUL, 50000.0f + i, 40000.0f, 7.0f);
    for (int i = 0; i < 44; ++i) p.vector("one more", OP_VN_MUL, 50000.0f + i, 40000.0f, 7.0f, 1.0f);
    return 0;
}

}  // namespace fpwatchprobe
