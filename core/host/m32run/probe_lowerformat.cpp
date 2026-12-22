// Part of core/host/m32run.cpp: --lower-format.
//
// The Rust lowering reads capstone's structures through a binding written by
// hand, and this is that binding held to the capstone this binary links, as
// --interpreter-format holds the interpreter's state. Three things, a line each:
//
//   every size, offset and enumerator of IOS32_CAPSTONE_LAYOUT -- the number
//   the library was built with, the number the header has, and the same thing
//   asked of capstone's own headers here;
//
//   the version of capstone as each side's cs_version() says it, and what the
//   Rust says to another version;
//
//   a handful of encodings chosen for what their operands hold -- a shift by a
//   constant and by a register, a subtracted index, a post-index that is
//   subtracted, coprocessor and system registers, a float constant, a lane, an
//   IT block, an encoding with no name -- each decoded by the Rust binding and
//   by cs_disasm here, and compared field by field.
//
// The status says whether all of it agrees.
namespace lowerformat {

// What the C++ reads of a cs_insn, written to the structure the Rust writes
// what it read to: capstone's numbers, by capstone's own names for the fields.
void flatten(const cs_insn& in, Ios32LowerDecoded* out) {
    memset(out, 0, sizeof *out);
    out->id = in.id;
    out->size = in.size;
    out->address = in.address;
    const size_t mn = strnlen(in.mnemonic, sizeof in.mnemonic);
    const size_t on = strnlen(in.op_str, sizeof in.op_str);
    out->mnemonic_len = uint32_t(mn);
    out->op_str_len = uint32_t(on);
    memcpy(out->mnemonic, in.mnemonic, mn);
    memcpy(out->op_str, in.op_str, on);
    if (!in.detail) return;
    const cs_arm& a = in.detail->arm;
    out->has_detail = 1;
    out->cc = uint32_t(a.cc);
    out->update_flags = a.update_flags;
    out->writeback = a.writeback;
    out->op_count = a.op_count;
    for (size_t i = 0; i < a.op_count && i < sizeof a.operands / sizeof a.operands[0]; ++i) {
        const cs_arm_op& op = a.operands[i];
        Ios32LowerOperand& o = out->ops[i];
        o.kind = uint32_t(op.type);
        o.word = op.imm;
        o.shift_kind = uint32_t(op.shift.type);
        o.shift_value = op.shift.value;
        o.subtracted = op.subtracted;
        if (op.type == ARM_OP_MEM) {
            o.index = int32_t(op.mem.index);
            o.scale = op.mem.scale;
            o.disp = op.mem.disp;
        } else if (op.type == ARM_OP_FP) {
            memcpy(&o.fp_bits, &op.fp, sizeof o.fp_bits);
        }
    }
}

// The first field the two readings differ in, with both values; empty when
// they are the same reading.
std::string decodedDiff(const Ios32LowerDecoded& cxx, const Ios32LowerDecoded& rust) {
    char b[160];
#define IOS32_FIELD(F)                                                                        \
    if (cxx.F != rust.F) {                                                                    \
        snprintf(b, sizeof b, #F " c++ %lld rust %lld", (long long)cxx.F, (long long)rust.F); \
        return b;                                                                             \
    }
    IOS32_FIELD(id) IOS32_FIELD(size) IOS32_FIELD(address) IOS32_FIELD(has_detail) IOS32_FIELD(cc)
    IOS32_FIELD(update_flags) IOS32_FIELD(writeback) IOS32_FIELD(op_count) IOS32_FIELD(mnemonic_len)
    IOS32_FIELD(op_str_len) IOS32_FIELD(reserved)
#undef IOS32_FIELD
    if (memcmp(cxx.mnemonic, rust.mnemonic, sizeof cxx.mnemonic)) return "mnemonic";
    if (memcmp(cxx.op_str, rust.op_str, sizeof cxx.op_str)) return "op_str";
    for (size_t i = 0; i < sizeof cxx.ops / sizeof cxx.ops[0]; ++i) {
        const Ios32LowerOperand &x = cxx.ops[i], &r = rust.ops[i];
#define IOS32_FIELD(F)                                                                    \
    if (x.F != r.F) {                                                                     \
        snprintf(b, sizeof b, "operand %zu " #F " c++ %lld rust %lld", i, (long long)x.F, \
                 (long long)r.F);                                                         \
        return b;                                                                         \
    }
        IOS32_FIELD(kind) IOS32_FIELD(word) IOS32_FIELD(index) IOS32_FIELD(scale) IOS32_FIELD(disp)
        IOS32_FIELD(shift_kind) IOS32_FIELD(shift_value) IOS32_FIELD(subtracted) IOS32_FIELD(fp_bits)
#undef IOS32_FIELD
    }
    // Nothing named differs; the structure has no padding, so nothing does.
    return memcmp(&cxx, &rust, sizeof cxx) ? "bytes no field names" : "";
}

// One session of cs_disasm as the C++ lowering opens one, flattened.
size_t decodeCxx(const uint8_t* bytes, size_t n, uint64_t addr, bool thumb, bool filler,
                 Ios32LowerDecoded* out, size_t max) {
    csh h;
    if (cs_open(CS_ARCH_ARM, thumb ? CS_MODE_THUMB : CS_MODE_ARM, &h) != CS_ERR_OK) return 0;
    cs_option(h, CS_OPT_DETAIL, CS_OPT_ON);
    if (filler) cs_option(h, CS_OPT_SKIPDATA, CS_OPT_ON);
    cs_insn* instruction = nullptr;
    const size_t got = cs_disasm(h, bytes, n, addr, max, &instruction);
    for (size_t i = 0; i < got; ++i) flatten(instruction[i], &out[i]);
    if (instruction) cs_free(instruction, got);
    cs_close(&h);
    return got;
}

struct Sample {
    bool thumb, filler;
    std::vector<uint8_t> bytes;
};

Sample armWords(std::initializer_list<uint32_t> words, bool filler = false) {
    Sample s{false, filler, {}};
    for (uint32_t w : words)
        for (int i = 0; i < 4; ++i) s.bytes.push_back(uint8_t(w >> (8 * i)));
    return s;
}

Sample thumbHalves(std::initializer_list<uint16_t> halves, bool filler = false) {
    Sample s{true, filler, {}};
    for (uint16_t h : halves) {
        s.bytes.push_back(uint8_t(h));
        s.bytes.push_back(uint8_t(h >> 8));
    }
    return s;
}

}  // namespace lowerformat

int lowerFormatMain() {
    using namespace lowerformat;
    bool same = true;

    struct Row {
        const char* name;
        long long header, cxx;
    };
    const Row rows[] = {
#define IOS32_ROW(name, number, expression) {#name, number, static_cast<long long>(expression)},
        IOS32_CAPSTONE_LAYOUT(IOS32_ROW)
#undef IOS32_ROW
    };
    const size_t n_rows = sizeof rows / sizeof rows[0];
    same = same && ios32_lower_layout_count() == n_rows;
    for (size_t k = 0; k < n_rows || k < ios32_lower_layout_count(); ++k) {
        uint8_t name[64] = {};
        size_t name_len = 0;
        const uint32_t rust = ios32_lower_layout(k, name, sizeof name - 1, &name_len);
        if (k >= n_rows) {
            printf("%s\trust %u\theader -\tc++ -\n", name, rust);
            continue;
        }
        const Row& r = rows[k];
        printf("%s\trust %u\theader %lld\tc++ %lld\n", r.name, rust, r.header, r.cxx);
        same = same && rust == r.header && r.header == r.cxx && !strcmp(r.name, (const char*)name);
    }

    int major = 0, minor = 0;
    cs_version(&major, &minor);
    const uint32_t rust_version = ios32_lower_capstone_version();
    printf("capstone\trust %u.%u\tc++ %d.%d\theaders %d.%d.%d\n", rust_version >> 8, rust_version & 0xFF,
           major, minor, CS_VERSION_MAJOR, CS_VERSION_MINOR, CS_VERSION_EXTRA);
    same = same && rust_version == uint32_t((major << 8) | minor) && major == CS_VERSION_MAJOR &&
           minor == CS_VERSION_MINOR;
    uint8_t why[200] = {};
    const size_t opens = ios32_lower_capstone_refusal(major, minor, why, sizeof why - 1);
    printf("a capstone %d.%d\t%s\n", major, minor, opens ? (const char*)why : "opens");
    same = same && opens == 0;
    for (const auto& [ma, mi] : {std::pair<int, int>{4, 0}, {5, 1}, {6, 0}}) {
        memset(why, 0, sizeof why);
        const size_t refused = ios32_lower_capstone_refusal(ma, mi, why, sizeof why - 1);
        printf("a capstone %d.%d\t%s\n", ma, mi, refused ? (const char*)why : "opens");
        same = same && refused != 0 && refused < sizeof why;
    }

    const Sample samples[] = {
        armWords({0xE0810182}),              // add r0, r1, r2, lsl #3
        armWords({0xE1B00251}),              // a shift by a register
        armWords({0xE7542001}),              // ldrb r2, [r4, -r1]
        armWords({0xE4161008}),              // ldr r1, [r6], #-8
        armWords({0xE6902181}),              // ldr r2, [r0], r1, lsl #3
        armWords({0xE59F1008}),              // ldr r1, [pc, #8]
        armWords({0xE3E00102}),              // mvn r0, #0x80000000: two immediates
        armWords({0xEE1D0F70}),              // mrc p15, #0, r0, c13, c0, #3
        armWords({0xE128F000}),              // msr apsr_nzcvq, r0
        armWords({0xE10F0000}),              // mrs r0, apsr
        armWords({0xEEB70A00}),              // vmov.f32 s0, #1.0
        armWords({0xEEB70B00}),              // vmov.f64 d0, #1.0
        armWords({0xEE204B10}),              // vmov.32 d0[1], r4
        armWords({0xF2800E50}),              // a NEON modified immediate
        armWords({0xF4A0080F}),              // vst1 of one lane
        armWords({0xE92D4FF0, 0xE8BD8FF0}),  // push and pop of nine registers
        armWords({0xF7FFFFFF, 0xE320F000}),  // no name, then a NOP: the run stops
        armWords({0xF7FFFFFF, 0xE320F000}, true),  // ...or goes on past a filler
        thumbHalves({0xBF0C, 0x2001, 0x2000}),      // ite eq; moveq; movne
        thumbHalves({0x2001, 0x2000}),              // the same two with no IT before them
        thumbHalves({0x4801}),                      // ldr r0, [pc, #4]
        thumbHalves({0xE8DF, 0xF000}),              // tbb [pc, r0]
        thumbHalves({0xF85D, 0xFB04}),              // ldr pc, [sp], #4
        thumbHalves({0xEF60, 0x0842, 0xDE00}),      // a NEON add, then udf
        thumbHalves({0xFFFF, 0xFFFF, 0xBF00}, true),
    };
    std::vector<Ios32LowerDecoded> cxx(8), rust(8);
    for (const Sample& s : samples) {
        const size_t a = decodeCxx(s.bytes.data(), s.bytes.size(), 0x4000, s.thumb, s.filler, cxx.data(), 8);
        const size_t b = ios32_lower_decode(s.bytes.data(), s.bytes.size(), 0x4000, s.thumb, s.filler, rust.data(), 8);
        std::string text, diff;
        if (a != b) diff = "c++ decodes " + std::to_string(a) + " and rust " + std::to_string(b);
        for (size_t i = 0; i < a && i < b; ++i) {
            if (i) text += "; ";
            text += std::string((const char*)cxx[i].mnemonic) + " " + (const char*)cxx[i].op_str;
            if (diff.empty()) diff = decodedDiff(cxx[i], rust[i]);
        }
        std::string hexed;
        for (uint8_t byte : s.bytes) {
            char two[3];
            snprintf(two, sizeof two, "%02x", byte);
            hexed += two;
        }
        printf("decode\t%s%s %s\t%zu: %s\t%s\n", s.thumb ? "thumb" : "arm", s.filler ? " filler" : "",
               hexed.c_str(), a, text.c_str(), diff.empty() ? "same" : diff.c_str());
        same = same && diff.empty();
    }
    return same ? 0 : 1;
}
