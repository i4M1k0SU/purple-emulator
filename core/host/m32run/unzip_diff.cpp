// Part of core/host/m32run.cpp: --unzip-frozen, the .ipa reader held to its
// record.
//
// An archive is extracted and everything the reader left is written down: the
// result (status, detail, name, the damaged and the shadowed members), every
// call of the progress bar, and the tree -- each path by its bytes with its
// kind, its permission bits, and for a file its length and SHA-256, for a link
// its target. While the reader existed twice, the C++ of core/src/unzip.cpp (deleted)
// and the Rust of rust/crates/ios32-unzip, --unzip-diff did that with one and
// then the other and compared. There is the Rust one now, and what it writes
// down is held to a record made while both wrote the same
// (core/host/frozen.h, tests/frozen/unzip.txt):
//
//   m32run --unzip-frozen DIR record | FILE | list NAME
//       Every .ipa in DIR, whole, and then damaged as the suite damages its
//       archives, from a seed that is the archive's name: cut short, one bit
//       flipped anywhere and in the directory, the counts and lengths of the
//       directory's records set to what they are not, entries pointed at one
//       another's data, bytes after the end. A line is sixteen damaged
//       copies of one kind, or the archive whole: how many, a digest of the
//       archives' bytes and a digest of everything written down of each --
//       the result, every call of the bar bit for bit, and the tree.
//   m32run --unzip-frozen ARCHIVE record | FILE | list NAME
//       One archive, whole, named by the SHA-256 of its bytes: its line is
//       how many paths it left and the digest of what was written down.
//
// The archives of DIR are ones the two readers left the same of, to the bit:
// one on which they were known to part -- a member damaged where miniz_oxide
// decodes a block whose header zlib refused -- was not put there.
// `--tamper tree|bar|result` in front of the path spoils what is written down
// of every archive: a byte added to one file, one call of the bar, the
// result's detail.

#include <CommonCrypto/CommonDigest.h>

#include <dirent.h>

#include <algorithm>
#include <cmath>

namespace {

struct UnzipDiffRow {
    std::string path;
    char kind = '?';
    unsigned mode = 0;
    uint64_t size = 0;
    std::string digest;  // a file's SHA-256, or a link's target
};

struct UnzipDiffBar {
    std::vector<float> seen;
    static void told(void* ctx, float fraction) noexcept {
        static_cast<UnzipDiffBar*>(ctx)->seen.push_back(fraction);
    }
};

// What ios32_unzip_extract answered, copied out of the result it frees.
struct UnzipDiffResult {
    int32_t status = IOS32_UNZIP_OK;
    std::string detail, name;
    std::vector<std::string> damaged, shadowed;
};

UnzipDiffResult unzipDiffExtract(const char* ipa, const char* dest, UnzipDiffBar* bar) {
    const Ios32UnzipResult* r = ios32_unzip_extract(ipa, dest, &UnzipDiffBar::told, bar);
    UnzipDiffResult out;
    out.status = r->status;
    out.detail.assign(r->detail.text, r->detail.len);
    out.name.assign(r->name.text, r->name.len);
    for (size_t i = 0; i < r->damaged_count; ++i) out.damaged.emplace_back(r->damaged[i].text, r->damaged[i].len);
    for (size_t i = 0; i < r->shadowed_count; ++i) out.shadowed.emplace_back(r->shadowed[i].text, r->shadowed[i].len);
    ios32_unzip_result_free(r);
    return out;
}

struct UnzipDiffSide {
    UnzipDiffResult result;
    std::vector<float> bar;
    std::vector<UnzipDiffRow> rows;
    uint64_t bytes = 0;
    bool walked = true;
};

std::string unzipDiffSha(const std::string& path, bool* ok) {
    CC_SHA256_CTX ctx;
    CC_SHA256_Init(&ctx);
    FILE* fh = fopen(path.c_str(), "rb");
    if (!fh) {
        *ok = false;
        return {};
    }
    std::vector<uint8_t> buf(1 << 16);
    size_t n;
    while ((n = fread(buf.data(), 1, buf.size(), fh)) > 0) CC_SHA256_Update(&ctx, buf.data(), CC_LONG(n));
    if (ferror(fh)) *ok = false;
    fclose(fh);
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

// Everything under `dir`, nothing followed, `rel` being where it is in the
// tree. False if something there could not be read.
bool unzipDiffWalk(const std::string& dir, const std::string& rel, UnzipDiffSide* side) {
    DIR* d = opendir(dir.c_str());
    if (!d) return false;
    std::vector<std::string> names;
    while (dirent* ent = readdir(d)) {
        const std::string name(ent->d_name, ent->d_namlen);
        if (name != "." && name != "..") names.push_back(name);
    }
    closedir(d);
    bool ok = true;
    for (const std::string& name : names) {
        const std::string path = dir + "/" + name;
        UnzipDiffRow row;
        row.path = rel.empty() ? name : rel + "/" + name;
        struct stat st;
        if (lstat(path.c_str(), &st) != 0) {
            ok = false;
            continue;
        }
        row.mode = st.st_mode & 07777;
        if (S_ISDIR(st.st_mode)) {
            row.kind = 'd';
            side->rows.push_back(row);
            ok = unzipDiffWalk(path, row.path, side) && ok;
            continue;
        }
        if (S_ISLNK(st.st_mode)) {
            row.kind = 'l';
            char target[PATH_MAX];
            const ssize_t n = readlink(path.c_str(), target, sizeof target);
            if (n < 0) ok = false;
            else row.digest.assign(target, size_t(n));
        } else if (S_ISREG(st.st_mode)) {
            row.kind = 'f';
            row.size = uint64_t(st.st_size);
            side->bytes += row.size;
            row.digest = unzipDiffSha(path, &ok);
        }
        side->rows.push_back(row);
    }
    return ok;
}

// Removes a tree this made, following nothing.
void unzipDiffRemove(const std::string& path) {
    struct stat st;
    if (lstat(path.c_str(), &st) != 0) return;
    if (!S_ISDIR(st.st_mode)) {
        unlink(path.c_str());
        return;
    }
    // A directory an archive's own mode bits could not have closed -- no
    // permissions are restored -- but one cut short by a refusal is still ours.
    std::vector<std::string> names;
    if (DIR* d = opendir(path.c_str())) {
        while (dirent* ent = readdir(d)) {
            const std::string name(ent->d_name, ent->d_namlen);
            if (name != "." && name != "..") names.push_back(name);
        }
        closedir(d);
    }
    for (const std::string& name : names) unzipDiffRemove(path + "/" + name);
    rmdir(path.c_str());
}

std::string unzipDiffQuoted(const std::string& s) {
    std::string out = "\"";
    char hex[5];
    for (unsigned char c : s) {
        if (c == '"' || c == '\\') {
            out += '\\';
            out += char(c);
        } else if (c < 0x20 || c >= 0x7f) {
            snprintf(hex, sizeof hex, "\\x%02x", c);
            out += hex;
        } else {
            out += char(c);
        }
    }
    return out + "\"";
}

// ---- one reader against its record

enum class UnzipTamper { None, Tree, Bar, Result };

// How the archives of a run came out, by status, and how many had a member
// the reader called damaged.
struct UnzipFrozenTally {
    std::map<std::string, size_t> status;
    size_t archives = 0, damaged = 0;
};

// What one reader left of `ipa`, as a digest, with the line --unzip-diff
// would print of it in `said`. The tree is made and removed under `work`.
uint64_t unzipFrozenOne(const char* ipa, const std::string& work, UnzipTamper tamper, size_t* rows,
                        std::string* said, UnzipFrozenTally* tally) {
    const std::string dest = work + "/tree";
    UnzipDiffSide side;
    mkdir(dest.c_str(), 0755);
    UnzipDiffBar bar;
    side.result = unzipDiffExtract(ipa, dest.c_str(), &bar);
    side.bar = std::move(bar.seen);
    side.walked = unzipDiffWalk(dest, "", &side);
    std::sort(side.rows.begin(), side.rows.end(),
              [](const UnzipDiffRow& a, const UnzipDiffRow& b) { return a.path < b.path; });
    unzipDiffRemove(dest);
    ++tally->archives;
    ++tally->status[ios32_unzip_status_name(side.result.status)];
    if (!side.result.damaged.empty()) ++tally->damaged;
    // A refusal names the member by where it was being written: the place is
    // this run's own and is taken out of the sentence.
    std::string detail = side.result.detail;
    for (size_t at; (at = detail.find(dest)) != std::string::npos;) detail.erase(at, dest.size());
    if (tamper == UnzipTamper::Result) detail += "?";
    if (tamper == UnzipTamper::Bar) {
        if (side.bar.empty()) side.bar.push_back(0.5f);
        else side.bar[side.bar.size() / 2] += 0.001f;
    }
    if (tamper == UnzipTamper::Tree) {
        UnzipDiffRow* file = nullptr;
        for (UnzipDiffRow& row : side.rows)
            if (row.kind == 'f' && !file) file = &row;
        if (file) ++file->size;
        else side.rows.push_back({"a file nobody extracted", 'f', 0644, 1, ""});
    }
    uint64_t h = frozen::kSeed;
    h = frozen::fnvText(h, ios32_unzip_status_name(side.result.status));
    h = frozen::fnvText(h, detail);
    h = frozen::fnvText(h, side.result.name);
    for (const std::vector<std::string>* list : {&side.result.damaged, &side.result.shadowed}) {
        h = frozen::fnvOf(h, uint64_t(list->size()));
        for (const std::string& name : *list) h = frozen::fnvText(h, name);
    }
    h = frozen::fnvOf(h, uint8_t(side.walked));
    h = frozen::fnvOf(h, uint64_t(side.bar.size()));
    if (!side.bar.empty()) h = frozen::fnv(h, side.bar.data(), side.bar.size() * sizeof(float));
    h = frozen::fnvOf(h, uint64_t(side.rows.size()));
    for (const UnzipDiffRow& row : side.rows) {
        h = frozen::fnvText(h, row.path);
        h = frozen::fnvOf(h, row.kind);
        h = frozen::fnvOf(h, row.mode);
        h = frozen::fnvOf(h, row.size);
        h = frozen::fnvText(h, row.digest);
    }
    if (rows) *rows = side.rows.size();
    if (said) {
        char buf[160];
        snprintf(buf, sizeof buf, " rows=%zu bytes=%llu damaged=%zu shadowed=%zu progress=%zu answered=%016llx",
                 side.rows.size(), static_cast<unsigned long long>(side.bytes), side.result.damaged.size(),
                 side.result.shadowed.size(), side.bar.size(), static_cast<unsigned long long>(h));
        *said = std::string("status=") + ios32_unzip_status_name(side.result.status) + " detail=" + unzipDiffQuoted(detail) +
                " name=" + unzipDiffQuoted(side.result.name) + buf;
    }
    return h;
}

bool unzipFrozenRead(const std::string& path, std::vector<uint8_t>* out) {
    FILE* f = fopen(path.c_str(), "rb");
    if (!f) return false;
    uint8_t buf[1 << 16];
    size_t n;
    while ((n = fread(buf, 1, sizeof buf, f)) > 0) out->insert(out->end(), buf, buf + n);
    const bool ok = !ferror(f);
    fclose(f);
    return ok;
}

struct UnzipFrozenRng {
    uint64_t s;
    uint64_t next() {
        s ^= s << 13;
        s ^= s >> 7;
        s ^= s << 17;
        return s;
    }
    uint64_t below(uint64_t n) { return n ? next() % n : 0; }
};

// The damaged copies of one archive, a kind at a time: its name and the
// copies. The damage is what tests/checks/image.py does to the archives it
// builds for --unzip-diff, drawn here from a seed.
std::vector<std::pair<std::string, std::vector<std::vector<uint8_t>>>> unzipFrozenDamaged(
    const std::vector<uint8_t>& base, uint64_t seed) {
    UnzipFrozenRng rng{seed | 1};
    std::vector<std::pair<std::string, std::vector<std::vector<uint8_t>>>> out;
    auto kind = [&](const char* name) -> std::vector<std::vector<uint8_t>>& {
        out.push_back({name, {}});
        return out.back().second;
    };
    auto put = [](std::vector<uint8_t>& b, size_t off, size_t width, uint64_t value) {
        for (size_t i = 0; i < width && off + i < b.size(); ++i) b[off + i] = uint8_t(value >> (8 * i));
    };
    auto get = [&](size_t off, size_t width) {
        uint64_t v = 0;
        for (size_t i = 0; i < width && off + i < base.size(); ++i) v |= uint64_t(base[off + i]) << (8 * i);
        return v;
    };
    const size_t len = base.size();
    if (len < 22) return out;
    // Where the end record is, and where each central record starts.
    const size_t end = len - 22;
    std::vector<size_t> starts;
    for (size_t at = size_t(get(end + 16, 4)); at + 46 <= end && get(at, 4) == 0x02014b50u;) {
        starts.push_back(at);
        at += 46 + size_t(get(at + 28, 2)) + size_t(get(at + 30, 2)) + size_t(get(at + 32, 2));
    }
    {
        auto& cut = kind("cut");
        for (int i = 0; i < 24; ++i) cut.emplace_back(base.begin(), base.begin() + rng.below(len));
        for (size_t at = len - 24; at < len; ++at) cut.emplace_back(base.begin(), base.begin() + at);
    }
    {
        auto& bit = kind("bit");
        const size_t dir = starts.empty() ? end : starts[0];
        for (int i = 0; i < 120; ++i) {
            bit.push_back(base);
            const size_t at = i < 70 ? rng.below(len) : dir + rng.below(len - dir);
            bit.back()[at] ^= uint8_t(1u << rng.below(8));
        }
    }
    {
        auto& count = kind("count");
        static const size_t fields[][2] = {{8, 2}, {10, 2}, {12, 4}, {16, 4}, {20, 2}};
        for (const auto& f : fields) {
            const uint64_t was = get(end + f[0], f[1]);
            for (uint64_t value : {uint64_t(0), uint64_t(1), was + 1, was - 1, ~uint64_t(0), rng.next()}) {
                count.push_back(base);
                put(count.back(), end + f[0], f[1], value);
            }
        }
    }
    if (!starts.empty()) {
        auto& length = kind("length");
        static const size_t fields[][2] = {{4, 2}, {8, 2}, {10, 2}, {16, 4}, {20, 4}, {24, 4},
                                           {28, 2}, {30, 2}, {32, 2}, {38, 4}, {42, 4}};
        for (int i = 0; i < 60; ++i) {
            const size_t at = starts[rng.below(starts.size())];
            const auto& f = fields[rng.below(sizeof fields / sizeof *fields)];
            const uint64_t was = get(at + f[0], f[1]);
            const uint64_t values[] = {0, 1, was + 1, was - 1, ~uint64_t(0), rng.next(), rng.below(len)};
            length.push_back(base);
            put(length.back(), at + f[0], f[1], values[rng.below(7)]);
        }
        // Entries that overlap: one's data given to another, to every other,
        // and an entry that starts inside another's data.
        auto& overlap = kind("overlap");
        static const uint64_t inside[] = {0, 0, 7, 31};
        for (int i = 0; i < 12; ++i) {
            const size_t at = starts[rng.below(starts.size())];
            const uint64_t to = get(starts[rng.below(starts.size())] + 42, 4) + inside[rng.below(4)];
            overlap.push_back(base);
            put(overlap.back(), at + 42, 4, to);
        }
        overlap.push_back(base);
        for (size_t at : starts) put(overlap.back(), at + 42, 4, get(starts[starts.size() > 1 ? 1 : 0] + 42, 4));
    }
    {
        // Bytes after the end, which make it no zip at all.
        auto& after = kind("after");
        after.push_back(base);
        after.back().push_back(0);
        after.push_back(base);
        after.back().insert(after.back().end(), 22, uint8_t('\n'));
        after.push_back(base);
        after.back().insert(after.back().end(), base.begin() + end, base.end());
    }
    return out;
}

int unzipFrozenMain(int argc, char** argv) {
    UnzipTamper tamper = UnzipTamper::None;
    if (argc >= 2 && !strcmp(argv[0], "--tamper")) {
        const std::string what = argv[1];
        tamper = what == "tree" ? UnzipTamper::Tree : what == "bar" ? UnzipTamper::Bar
                 : what == "result" ? UnzipTamper::Result : UnzipTamper::None;
        if (tamper == UnzipTamper::None) argc = 0;
        argc -= 2;
        argv += 2;
    }
    const frozen::Ask ask = argc >= 2 ? frozen::ask(argc - 1, argv + 1) : frozen::Ask();
    if (!ask.given) {
        fprintf(stderr, "usage: m32run --unzip-frozen [--tamper tree|bar|result] <directory of .ipa | app.ipa> "
                        "record | <record> | list <line>\n");
        return 2;
    }
    const char* tmp = getenv("TMPDIR");
    std::string work = std::string(tmp && *tmp ? tmp : "/tmp");
    while (work.size() > 1 && work.back() == '/') work.pop_back();
    work += "/unzip-frozen.XXXXXX";
    if (!mkdtemp(work.data())) {
        fprintf(stderr, "unzip-frozen: %s: %s\n", work.c_str(), strerror(errno));
        return 2;
    }
    frozen::Lines lines;
    UnzipFrozenTally tally;
    std::string prefix = "unzip/";
    const std::string path = argv[0];
    struct stat st;
    if (stat(path.c_str(), &st) != 0) {
        fprintf(stderr, "unzip-frozen: %s: %s\n", path.c_str(), strerror(errno));
        unzipDiffRemove(work);
        return 2;
    }
    if (!S_ISDIR(st.st_mode)) {
        // One archive, by the SHA-256 of its bytes.
        bool ok = true;
        const std::string name = "unzip/" + unzipDiffSha(path, &ok);
        prefix = name;
        size_t rows = 0;
        std::string said;
        const uint64_t h = unzipFrozenOne(path.c_str(), work, tamper, &rows, &said, &tally);
        if (ask.list) printf("%s %s\n", name.c_str(), said.c_str());
        lines.add(name, rows, h);
    } else {
        std::vector<std::string> names;
        if (DIR* d = opendir(path.c_str())) {
            while (dirent* ent = readdir(d)) {
                const std::string name(ent->d_name, ent->d_namlen);
                if (name.size() > 4 && name.compare(name.size() - 4, 4, ".ipa") == 0) names.push_back(name);
            }
            closedir(d);
        }
        std::sort(names.begin(), names.end());
        const std::string copy = work + "/damaged.ipa";
        for (const std::string& file : names) {
            const std::string stem = file.substr(0, file.size() - 4);
            std::vector<uint8_t> base;
            if (!unzipFrozenRead(path + "/" + file, &base)) {
                fprintf(stderr, "unzip-frozen: %s/%s cannot be read\n", path.c_str(), file.c_str());
                unzipDiffRemove(work);
                return 2;
            }
            auto chunk = [&](const std::string& name, const std::vector<uint8_t>* copies, size_t n, const char* what) {
                uint64_t input = frozen::kSeed, answer = frozen::kSeed;
                for (size_t i = 0; i < n; ++i) {
                    FILE* f = fopen(copy.c_str(), "wb");
                    if (f) {
                        fwrite(copies[i].data(), 1, copies[i].size(), f);
                        fclose(f);
                    }
                    input = frozen::fnv(frozen::fnvOf(input, uint64_t(copies[i].size())), copies[i].data(),
                                        copies[i].size());
                    std::string said;
                    const uint64_t h = unzipFrozenOne(copy.c_str(), work, tamper, nullptr, &said, &tally);
                    answer = frozen::fnvOf(answer, h);
                    if (ask.list && name == ask.list) printf("%s %s %zu: %s\n", name.c_str(), what, i, said.c_str());
                }
                lines.add(name, n, input, answer);
            };
            chunk("unzip/" + stem + "/whole", &base, 1, "whole");
            for (const auto& [what, copies] : unzipFrozenDamaged(base, frozen::fnvText(frozen::kSeed, stem))) {
                for (size_t at = 0; at < copies.size(); at += 16) {
                    char nth[16];
                    snprintf(nth, sizeof nth, "/%02zu", at / 16);
                    chunk("unzip/" + stem + "/" + what + nth, &copies[at], std::min<size_t>(16, copies.size() - at),
                          what.c_str());
                }
            }
        }
    }
    unzipDiffRemove(work);
    if (ask.list) {
        for (const frozen::Line& l : lines.lines)
            if (l.name == ask.list) return 0;
        fprintf(stderr, "unzip-frozen: no line %s\n", ask.list);
        return 2;
    }
    if (ask.path) {
        printf("unzip-frozen: %zu archives:", tally.archives);
        for (const auto& [status, n] : tally.status) printf(" %s %zu,", status.c_str(), n);
        printf(" %zu with a member damaged\n", tally.damaged);
    }
    return frozen::finish(ask, prefix, lines);
}

}  // namespace
