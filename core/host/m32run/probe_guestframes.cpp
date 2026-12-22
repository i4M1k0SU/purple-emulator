// Part of core/host/m32run.cpp: `--guest-frames JOB OUT [IMAGE]`, guest
// functions run on what a file hands them, and what each left written to
// another.
//
// A check that wants the engines' answer to a guest function it brings --
// machine code assembled for the purpose, called on inputs it chose -- writes
// a job: the code, then a stream of steps. A step writes bytes into the
// window, copies a span of the window to another place in it, or calls a
// function and reads spans of the window back afterwards. The code is put at
// the address the job names and is lowered where the engine arrives in it, as
// a guest's copy of its own text is (noteCodeCopiedOutOfAnImage); the window
// is an empty image's (interpreter_diff::emptyImage) and one span of memory,
// `kAt` for `kSpan` bytes, that the job's addresses are to fall inside. The
// stack is the top of that span.
//
// Or the code is an app's: IMAGE is what --build-image made of a binary that
// holds the job's code at the address the job names, as an app's executable
// holds its functions -- walked from its function starts, lowered and laid
// out as the launcher converts an app, and run from the image's records, not
// lowered where the engine arrives. The job's code is held to the image's
// bytes there and not written anywhere; the span is mapped beside the image.
// tools/devprobe/cpu_replay.py builds such a binary of the devprobe's tables,
// laid out as build.py lays out the app's.
//
// Each call starts from an interpreter as one is made (readyForAnotherCall:
// no reservation, no flag, FPSCR at iOS's 0x03000000) and is run by
// callPointer, whose bit 0 is the instruction set. The interpreter runs every
// call, and then, in build/m32run-jit, the JIT runs every call again, in a JIT
// that is that interpreter's own (the probe --loadbase does the same). What
// each engine answered goes to OUT.interpreter and OUT.jit: for every call
// the stop as a word (StopReason) and the bytes of each span it asked for.
// A call that stopped anywhere but its return reads its spans all the same.
//
// A call is run whole, or, after a step `4 n` with n not nought, in slices of
// n steps, as the bridge runs a callback in slices of kGuestSlice: each slice
// a run() of its own, the next one begun where the last stopped. Between two
// slices the host's code runs on the thread -- the bridge's stall watch, its
// turn offered, its clock read as a double -- and here it raises every
// cumulative flag in the thread's FPSR, the worst that work may do. A guest
// sees no slice's end: on the device nothing runs between two of its
// instructions, so what it answers sliced is to be what it answers whole.
//
// The job, every number a little-endian word and every run of bytes padded
// to a word:
//
//   "IOS32JOB"  code_at  code_size  <code>
//   1 addr len <bytes>                      write
//   2 dst src len                           copy
//   3 entry r0 r1 r2 r3 n {addr len}*n      call, and read n spans after
//   4 n                                     the calls after it run in slices of n steps (0: whole)
//   0                                       the end
//
// tests/checks/interpreter.py (check_the_processor_answers_as_the_iphone_did)
// writes one of the functions tools/devprobe asked an iPhone 5 about and holds
// the answers to the iPhone's.
namespace guestframes {

constexpr uint32_t kAt = 0x60000000u, kSpan = 0x00400000u;
constexpr uint64_t kBudget = 4000000;

struct Reader {
    std::vector<uint8_t> bytes;
    size_t at = 0;
    bool word(uint32_t* v) {
        if (at + 4 > bytes.size()) return false;
        memcpy(v, bytes.data() + at, 4);
        at += 4;
        return true;
    }
    const uint8_t* take(uint32_t n) {
        const size_t padded = (size_t(n) + 3) & ~size_t(3);
        if (at + padded > bytes.size()) return nullptr;
        const uint8_t* p = bytes.data() + at;
        at += padded;
        return p;
    }
};

bool inside(uint32_t addr, uint32_t len) {
    return addr >= kAt && len <= kSpan && addr - kAt <= kSpan - len;
}

int run(int argc, char** argv) {
    if (argc < 4) {
        fprintf(stderr, "usage: m32run --guest-frames JOB OUT [IMAGE]\n");
        return 2;
    }
    const char* image_path = argc >= 5 ? argv[4] : nullptr;
    Reader job;
    {
        FILE* f = fopen(argv[2], "rb");
        if (!f) {
            fprintf(stderr, "guest-frames: cannot read %s\n", argv[2]);
            return 2;
        }
        uint8_t buf[1 << 16];
        size_t n;
        while ((n = fread(buf, 1, sizeof buf, f)) > 0) job.bytes.insert(job.bytes.end(), buf, buf + n);
        fclose(f);
    }
    if (job.bytes.size() < 8 || memcmp(job.bytes.data(), "IOS32JOB", 8)) {
        fprintf(stderr, "guest-frames: %s is no job\n", argv[2]);
        return 2;
    }
    job.at = 8;
    uint32_t code_at = 0, code_size = 0;
    const uint8_t* code = nullptr;
    if (!job.word(&code_at) || !job.word(&code_size) || !(code = job.take(code_size)) ||
        (!image_path && !inside(code_at, code_size))) {
        fprintf(stderr, "guest-frames: the job's code is not inside [%#x, %#x)\n", kAt, kAt + kSpan);
        return 2;
    }
    const size_t steps_at = job.at;

    std::string err;
    Image image;
    GuestMemory memory;
    Loader loader;
    const bool opened = image_path ? image.open(image_path, &err) : interpreter_diff::emptyImage(&image, &err);
    if (!opened || !memory.reserve(&err) || !loader.load(image, memory, &err) ||
        !memory.mapRange(kAt, kSpan, kProtRead | kProtWrite, &err) || !memory.commit(&err)) {
        fprintf(stderr, "guest-frames: %s\n", err.c_str());
        return 1;
    }
    installFaultHandler(memory);
    if (!image_path) {
        noteCodeCopiedOutOfAnImage(code_at, code_size);
    } else if (inside(code_at, code_size) || !memory.isMapped(code_at) ||
               memory.regionEnd(code_at) - uint64_t(code_at) < code_size ||
               memcmp(memory.host(code_at), code, code_size) != 0) {
        // The image is to be the binary the job's code came from, at the
        // address the job says.
        fprintf(stderr, "guest-frames: %s does not hold the job's code at %#x\n", image_path, code_at);
        return 2;
    }
    const uint32_t stack_top = kAt + kSpan - 256;

    const int kEngines = IOS32_JIT ? 2 : 1;
    for (int engine = 0; engine < kEngines; ++engine) {
        memset(memory.host(kAt), 0, kSpan);
        if (!image_path) memcpy(memory.host(code_at), code, code_size);
        Interpreter probe(image, memory, loader);
        probe.setUseRecompiler(false);
        probe.setRecompilerInner(false);
#if IOS32_JIT
        probe.setJit(0);
        std::unique_ptr<Jit> jit;
        if (engine == 1) {
            jit.reset(new Jit(probe));
            if (!jit->available()) {
                printf("guest-frames: jit unavailable: %s\n", jit->whyNot());
                break;
            }
        }
#endif
        const std::string out_path = std::string(argv[3]) + (engine ? ".jit" : ".interpreter");
        FILE* out = fopen(out_path.c_str(), "wb");
        if (!out) {
            fprintf(stderr, "guest-frames: cannot write %s\n", out_path.c_str());
            return 1;
        }
        job.at = steps_at;
        uint64_t calls = 0, returned = 0, slices = 0;
        uint32_t slice = 0;
        for (;;) {
            uint32_t op = 0;
            if (!job.word(&op)) {
                fprintf(stderr, "guest-frames: the job ends with no end\n");
                return 2;
            }
            if (op == 0) break;
            if (op == 1) {
                uint32_t addr = 0, len = 0;
                const uint8_t* p = nullptr;
                if (!job.word(&addr) || !job.word(&len) || !(p = job.take(len)) || !inside(addr, len)) {
                    fprintf(stderr, "guest-frames: a write outside the span\n");
                    return 2;
                }
                memcpy(memory.host(addr), p, len);
            } else if (op == 2) {
                uint32_t dst = 0, src = 0, len = 0;
                if (!job.word(&dst) || !job.word(&src) || !job.word(&len) || !inside(dst, len) ||
                    !inside(src, len)) {
                    fprintf(stderr, "guest-frames: a copy outside the span\n");
                    return 2;
                }
                memmove(memory.host(dst), memory.host(src), len);
            } else if (op == 3) {
                uint32_t entry = 0, n = 0;
                std::vector<uint32_t> args(4);
                bool ok = job.word(&entry);
                for (uint32_t& a : args) ok = ok && job.word(&a);
                ok = ok && job.word(&n);
                std::vector<std::pair<uint32_t, uint32_t>> reads(ok ? n : 0);
                for (auto& r : reads) ok = ok && job.word(&r.first) && job.word(&r.second) && inside(r.first, r.second);
                if (!ok) {
                    fprintf(stderr, "guest-frames: a call that is not whole, or reads outside the span\n");
                    return 2;
                }
                probe.readyForAnotherCall();
                probe.cpu().sp() = stack_top;
                const uint64_t began = probe.steps();
                StopReason stop = probe.callPointer(entry, args, slice ? slice : kBudget);
                while (slice && stop == StopReason::StepLimit && probe.steps() - began < kBudget) {
                    // The host's own work at a slice's end, which may raise
                    // any flag in the thread's FPSR.
                    if (fpMode()) fpsrWrite(fpsrRead() | kFpscrFlags);
                    ++slices;
                    stop = probe.run(slice);
                }
                ++calls;
                if (stop == StopReason::Returned) ++returned;
                const uint32_t said = static_cast<uint32_t>(stop);
                fwrite(&said, 4, 1, out);
                for (const auto& r : reads) fwrite(memory.host(r.first), 1, r.second, out);
            } else if (op == 4) {
                if (!job.word(&slice)) {
                    fprintf(stderr, "guest-frames: a slice step with no length\n");
                    return 2;
                }
            } else {
                fprintf(stderr, "guest-frames: a step %u nobody knows\n", op);
                return 2;
            }
        }
        fclose(out);
        printf("guest-frames: %s ran %llu calls, %llu returned, %llu slice ends\n",
               engine ? "the jit" : "the interpreter", (unsigned long long)calls, (unsigned long long)returned,
               (unsigned long long)slices);
#if IOS32_JIT
        if (jit) {
            const Jit::Stats st = jit->stats();
            printf("guest-frames: the jit compiled %llu instruction(s) and left %llu to the interpreter\n",
                   (unsigned long long)st.run_records, (unsigned long long)st.interpreted);
        }
#endif
    }
    return 0;
}

}  // namespace guestframes
