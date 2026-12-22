// Frozen answers: what a part of the core answered on the day its record was
// made, as lines of text a later run is held to.
//
// A part that moved to Rust was held to the C++ it was written from by a
// differential that ran both. A record is what is left of that once only one
// side is there: the differential's inputs, in chunks, with a count and a
// digest of the answers a chunk, written while the two sides agreed. The
// files are under tests/frozen/, but for a part's lines over staged apps,
// which are the private overlay's (tools/frozen.py): a hold reads the one
// file it is given, and the lines of a run's prefix are all in one of the two.
// docs/architecture.md ("Frozen answers") says which mode makes and holds each
// and how one is recorded again.
//
// A line is
//
//     NAME COUNT ANSWER-DIGEST
//     NAME COUNT INPUT-DIGEST ANSWER-DIGEST
//
// the second where the mode makes its inputs itself: a generator that changed
// then reads as "the input moved", which is not what a wrong answer reads as.
// A name has no space in it and begins with its mode's own prefix, so several
// modes keep their lines in one file and each holds only its own. Lines that
// begin with # are for the reader: the commit, the compilers and the command
// are said there, and nothing here reads them.
//
// A mode makes a Lines of its run and then either prints it (`record`) or
// holds it to a file (`hold`), which names every line that differs, every
// line of its prefix the file has and the run did not make, and answers how
// many those were.
#pragma once

#include <CommonCrypto/CommonDigest.h>

#include <cstdint>
#include <cstdio>
#include <cstring>
#include <map>
#include <string>
#include <vector>

namespace frozen {

constexpr uint64_t kSeed = 0xcbf29ce484222325ull;

inline uint64_t fnv(uint64_t h, const void* p, size_t n) {
    const uint8_t* b = static_cast<const uint8_t*>(p);
    for (size_t i = 0; i < n; ++i) h = (h ^ b[i]) * 0x100000001B3ull;
    return h;
}

// A value by its bytes, for the plain integers a digest is made of.
template <typename T>
inline uint64_t fnvOf(uint64_t h, const T& v) {
    return fnv(h, &v, sizeof v);
}

inline uint64_t fnvText(uint64_t h, const std::string& s) {
    const uint64_t n = s.size();
    return fnv(fnvOf(h, n), s.data(), s.size());
}

// The SHA-256 of a file's bytes in hexadecimal, which is how a line names an
// input that is not in the repository. Empty if the file cannot be read.
inline std::string sha256(const char* path) {
    FILE* f = fopen(path, "rb");
    if (!f) return {};
    CC_SHA256_CTX ctx;
    CC_SHA256_Init(&ctx);
    std::vector<uint8_t> buf(1 << 16);
    size_t n;
    while ((n = fread(buf.data(), 1, buf.size(), f)) > 0) CC_SHA256_Update(&ctx, buf.data(), CC_LONG(n));
    const bool ok = !ferror(f);
    fclose(f);
    if (!ok) return {};
    uint8_t md[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256_Final(md, &ctx);
    std::string hex;
    char two[3];
    for (uint8_t b : md) {
        snprintf(two, sizeof two, "%02x", b);
        hex += two;
    }
    return hex;
}

struct Line {
    std::string name;
    uint64_t count = 0;
    bool has_input = false;
    uint64_t input = 0, answer = 0;
};

struct Lines {
    std::vector<Line> lines;

    void add(const std::string& name, uint64_t count, uint64_t answer) {
        lines.push_back({name, count, false, 0, answer});
    }
    void add(const std::string& name, uint64_t count, uint64_t input, uint64_t answer) {
        lines.push_back({name, count, true, input, answer});
    }

    void record(FILE* out = stdout) const {
        for (const Line& l : lines) {
            if (l.has_input)
                fprintf(out, "%s %llu %016llx %016llx\n", l.name.c_str(), (unsigned long long)l.count,
                        (unsigned long long)l.input, (unsigned long long)l.answer);
            else
                fprintf(out, "%s %llu %016llx\n", l.name.c_str(), (unsigned long long)l.count,
                        (unsigned long long)l.answer);
        }
    }
};

// The lines of a file whose names begin with `prefix`, by name. False with
// `err` when the file cannot be read or a line of it is not one.
inline bool read(const char* path, const std::string& prefix, std::map<std::string, Line>* out,
                 std::string* err) {
    FILE* f = fopen(path, "r");
    if (!f) {
        *err = std::string("cannot open ") + path;
        return false;
    }
    char buf[1024];
    int number = 0;
    while (fgets(buf, sizeof buf, f)) {
        ++number;
        if (buf[0] == '#' || buf[0] == '\n') continue;
        char name[512], a[32], b[32], c[32];
        const int got = sscanf(buf, "%511s %31s %31s %31s", name, a, b, c);
        Line l;
        char* end = nullptr;
        bool good = got == 3 || got == 4;
        if (good) {
            l.name = name;
            l.count = strtoull(a, &end, 10);
            good = *end == 0;
        }
        if (good && got == 3) {
            l.answer = strtoull(b, &end, 16);
            good = *end == 0 && strlen(b) == 16;
        }
        if (good && got == 4) {
            l.has_input = true;
            l.input = strtoull(b, &end, 16);
            good = *end == 0 && strlen(b) == 16;
            l.answer = strtoull(c, &end, 16);
            good = good && *end == 0 && strlen(c) == 16;
        }
        if (!good) {
            fclose(f);
            *err = std::string(path) + ":" + std::to_string(number) + ": not a line of a record";
            return false;
        }
        if (l.name.compare(0, prefix.size(), prefix) != 0) continue;
        if (out->count(l.name)) {
            fclose(f);
            *err = std::string(path) + ":" + std::to_string(number) + ": " + l.name + " is there twice";
            return false;
        }
        (*out)[l.name] = l;
    }
    fclose(f);
    return true;
}

// Holds a run's lines to the file's lines of `prefix`. Every line that is not
// the record's is printed with what is wrong with it; the answer is how many
// there were, or -1 when the file could not be read (said on stderr).
inline int hold(const char* path, const std::string& prefix, const Lines& run) {
    std::map<std::string, Line> rec;
    std::string err;
    if (!read(path, prefix, &rec, &err)) {
        fprintf(stderr, "frozen: %s\n", err.c_str());
        return -1;
    }
    int wrong = 0;
    std::map<std::string, bool> made;
    for (const Line& l : run.lines) {
        made[l.name] = true;
        const auto it = rec.find(l.name);
        const char* said = nullptr;
        if (it == rec.end()) said = "NOT IN THE RECORD";
        else if (it->second.has_input != l.has_input) said = "NOT THE RECORD'S KIND OF LINE";
        else if (it->second.count != l.count) said = "NOT THE RECORD'S COUNT";
        else if (l.has_input && it->second.input != l.input) said = "THE INPUT MOVED";
        else if (it->second.answer != l.answer) said = "NOT THE RECORD'S ANSWER";
        if (!said) continue;
        ++wrong;
        printf("frozen %s: %s", l.name.c_str(), said);
        if (it != rec.end()) {
            printf(": the record has %llu", (unsigned long long)it->second.count);
            if (it->second.has_input) printf(" %016llx", (unsigned long long)it->second.input);
            printf(" %016llx, this run %llu", (unsigned long long)it->second.answer, (unsigned long long)l.count);
            if (l.has_input) printf(" %016llx", (unsigned long long)l.input);
            printf(" %016llx", (unsigned long long)l.answer);
        }
        printf("\n");
    }
    for (const auto& [name, l] : rec)
        if (!made.count(name)) {
            ++wrong;
            printf("frozen %s: IN THE RECORD AND NOT RUN\n", name.c_str());
        }
    if (wrong)
        printf("frozen: %d of the lines of %s are NOT what %s holds (%zu run, %zu in the record)\n", wrong,
               prefix.c_str(), path, run.lines.size(), rec.size());
    else
        printf("frozen: %zu lines of %s, all as %s holds\n", run.lines.size(), prefix.c_str(), path);
    return wrong;
}

// A line being made: a mode begins one, feeds it what it asked and what was
// answered a case at a time, and begins the next or ends.
struct Chunk {
    Lines lines;
    const char* list = nullptr;  // the line whose cases the mode prints
    std::string name;
    uint64_t count = 0, input = kSeed, answer = kSeed;
    bool open = false, has_input = false;

    void begin(const std::string& n, bool with_input) {
        end();
        name = n;
        has_input = with_input;
        count = 0;
        input = answer = kSeed;
        open = true;
    }
    void end() {
        if (!open) return;
        if (has_input) lines.add(name, count, input, answer);
        else lines.add(name, count, answer);
        open = false;
    }
    bool listed() const { return list && open && name == list; }
    // After the run: whether `list` named a line there was.
    bool found() const {
        for (const Line& l : lines.lines)
            if (list && l.name == list) return true;
        return false;
    }
};

// What follows a mode's own arguments: `record`, `list NAME`, or the path of
// the record to hold to. `given` is false when it is none of them.
struct Ask {
    bool given = false;
    bool record = false;
    const char* list = nullptr;
    const char* path = nullptr;
};

inline Ask ask(int argc, char** argv) {
    Ask a;
    if (argc == 1 && !strcmp(argv[0], "record")) a.record = a.given = true;
    else if (argc == 2 && !strcmp(argv[0], "list")) a.list = argv[1], a.given = true;
    else if (argc == 1 && strcmp(argv[0], "list") != 0) a.path = argv[0], a.given = true;
    return a;
}

// The end of a mode that made `run`: printed, or held with the status a
// shell reads -- 0 as the record holds, 1 a line differs, 2 no record read.
inline int finish(const Ask& a, const std::string& prefix, const Lines& run) {
    if (a.record) {
        run.record();
        return 0;
    }
    if (a.path) {
        const int wrong = hold(a.path, prefix, run);
        return wrong < 0 ? 2 : wrong ? 1 : 0;
    }
    return 0;
}

}  // namespace frozen
