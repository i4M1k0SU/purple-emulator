// The shader pairs a session links, kept as files: IOS32_GLSL_CORPUS=<dir>.
//
// The GLSL translator is checked against the shaders this repository has --
// tests/shaders, the ones the checks write, the fixed-function and GLKit
// generators -- and none of those is a game's. With the variable set, every
// pair that reaches the translator is written to <dir> first, with the
// attribute locations it was bound with, whether or not it then translates:
// the pairs that fail are the ones most worth keeping. What is gathered is
// data for the translator's arms (m32run --glsl-say, --glsl-frozen) and
// nothing reads it back at run time.
//
// One file a pair, named by the SHA-256 of its own bytes (the first sixteen,
// in hexadecimal) and made with O_EXCL, so that the same pair linked again --
// by this process, by another, by another app with the same engine -- is one
// file and no write. <dir>/index.tsv has a line for each pair a process
// records, the first time it does: the file's name and where the pair came
// from, which under a guest is its bundle identifier.
//
// A pair file is its three parts with their lengths in front, so that a
// source with any bytes in it is carried as it was:
//
//     ios32-glsl-pair 1\n
//     bound <count>\n
//     attrib <location> <name bytes>\n<name>\n        (count times, by name)
//     vertex <bytes>\n<source>\n
//     fragment <bytes>\n<source>\n
//
// Header-only, C++ and POSIX and CommonCrypto: the renderer includes it, and
// so do glslc and m32run.
#pragma once

#include <CommonCrypto/CommonDigest.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>

#include <cerrno>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <map>
#include <mutex>
#include <set>
#include <string>

namespace ios32 {

// A pair larger than this is not a shader anybody wrote, and is left out.
constexpr size_t kGlslCorpusPairLimit = 1u << 20;
// ...and a process stops recording after this many pairs of its own: an
// engine that writes a new shader every frame is not to fill the disk.
constexpr size_t kGlslCorpusProcessLimit = 16384;

// The bytes of a pair's file.
inline std::string glslPairText(const std::string& vertex_src, const std::string& fragment_src,
                                const std::map<std::string, int>& bound_attribs) {
    std::string out = "ios32-glsl-pair 1\n";
    out += "bound " + std::to_string(bound_attribs.size()) + "\n";
    for (const auto& [name, location] : bound_attribs) {
        out += "attrib " + std::to_string(location) + " " + std::to_string(name.size()) + "\n";
        out += name;
        out += "\n";
    }
    out += "vertex " + std::to_string(vertex_src.size()) + "\n";
    out += vertex_src;
    out += "\nfragment " + std::to_string(fragment_src.size()) + "\n";
    out += fragment_src;
    out += "\n";
    return out;
}

// A pair's file read back. False for bytes that are not one.
inline bool glslPairParse(const std::string& text, std::string* vertex_src,
                          std::string* fragment_src, std::map<std::string, int>* bound_attribs) {
    size_t at = 0;
    auto line = [&](std::string* out) {
        const size_t end = text.find('\n', at);
        if (end == std::string::npos) return false;
        *out = text.substr(at, end - at);
        at = end + 1;
        return true;
    };
    auto bytes = [&](size_t n, std::string* out) {
        if (n > text.size() - at || at + n >= text.size() || text[at + n] != '\n') return false;
        *out = text.substr(at, n);
        at += n + 1;
        return true;
    };
    auto number = [](const std::string& s, long long* out) {
        if (s.empty()) return false;
        char* stop = nullptr;
        *out = strtoll(s.c_str(), &stop, 10);
        return stop && !*stop;
    };
    std::string l;
    if (!line(&l) || l != "ios32-glsl-pair 1") return false;
    long long count = 0;
    if (!line(&l) || l.compare(0, 6, "bound ") != 0 || !number(l.substr(6), &count) || count < 0)
        return false;
    bound_attribs->clear();
    for (long long i = 0; i < count; ++i) {
        if (!line(&l) || l.compare(0, 7, "attrib ") != 0) return false;
        const size_t space = l.find(' ', 7);
        long long location = 0, length = 0;
        if (space == std::string::npos || !number(l.substr(7, space - 7), &location) ||
            !number(l.substr(space + 1), &length) || length < 0)
            return false;
        std::string name;
        if (!bytes(static_cast<size_t>(length), &name)) return false;
        (*bound_attribs)[name] = static_cast<int>(location);
    }
    long long length = 0;
    if (!line(&l) || l.compare(0, 7, "vertex ") != 0 || !number(l.substr(7), &length) ||
        length < 0 || !bytes(static_cast<size_t>(length), vertex_src))
        return false;
    if (!line(&l) || l.compare(0, 9, "fragment ") != 0 || !number(l.substr(9), &length) ||
        length < 0 || !bytes(static_cast<size_t>(length), fragment_src))
        return false;
    return at == text.size();
}

// The name a pair's file has, less its directory: 32 hexadecimal digits and
// ".glslpair".
inline std::string glslPairFileName(const std::string& text) {
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(text.data(), static_cast<CC_LONG>(text.size()), digest);
    static const char* kHex = "0123456789abcdef";
    std::string name;
    for (int i = 0; i < 16; ++i) {
        name += kHex[digest[i] >> 4];
        name += kHex[digest[i] & 15];
    }
    return name + ".glslpair";
}

// Writes one pair into `dir` and a line of its index. `origin` is where the
// pair came from, as the index is to say it. False when the pair is over the
// size limit or a file could not be made; a pair already there is true.
inline bool glslCorpusWrite(const std::string& dir, const std::string& vertex_src,
                            const std::string& fragment_src,
                            const std::map<std::string, int>& bound_attribs,
                            const std::string& origin) {
    const std::string text = glslPairText(vertex_src, fragment_src, bound_attribs);
    if (text.size() > kGlslCorpusPairLimit) return false;
    const std::string name = glslPairFileName(text);
    auto writeAll = [](int fd, const std::string& s) {
        size_t done = 0;
        while (done < s.size()) {
            const ssize_t n = write(fd, s.data() + done, s.size() - done);
            if (n <= 0) return false;
            done += static_cast<size_t>(n);
        }
        return true;
    };
    const std::string path = dir + "/" + name;
    const int fd = open(path.c_str(), O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0644);
    if (fd >= 0) {
        const bool whole = writeAll(fd, text);
        close(fd);
        if (!whole) {
            unlink(path.c_str());
            return false;
        }
    } else if (errno != EEXIST) {
        return false;
    }
    // One write to a descriptor opened for appending, so that lines of two
    // processes recording at once do not run into each other.
    std::string where = origin.empty() ? "-" : origin;
    for (char& c : where)
        if (static_cast<unsigned char>(c) < 0x21 || c == 0x7f) c = '_';
    const std::string row = name.substr(0, 32) + "\t" + where + "\n";
    const int index = open((dir + "/index.tsv").c_str(), O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0644);
    if (index < 0) return false;
    const bool said = writeAll(index, row);
    close(index);
    return said;
}

struct GlslCorpusState {
    std::mutex mutex;
    bool read = false;
    std::string dir;     // empty: not recording
    std::string origin;  // see glslCorpusSetOrigin
    std::set<std::string> recorded;
};

inline GlslCorpusState& glslCorpusState() {
    static GlslCorpusState* state = new GlslCorpusState;
    return *state;
}

// Where the pairs recorded from here on come from: the guest's bundle
// identifier, said when a session starts.
inline void glslCorpusSetOrigin(const std::string& origin) {
    GlslCorpusState& c = glslCorpusState();
    std::lock_guard<std::mutex> lock(c.mutex);
    c.origin = origin;
}

// Called with every pair on its way to the translator. Does nothing unless
// IOS32_GLSL_CORPUS names a directory, which is made if it is not there.
inline void glslCorpusRecord(const std::string& vertex_src, const std::string& fragment_src,
                             const std::map<std::string, int>& bound_attribs) {
    GlslCorpusState& c = glslCorpusState();
    std::lock_guard<std::mutex> lock(c.mutex);
    if (!c.read) {
        c.read = true;
        const char* v = getenv("IOS32_GLSL_CORPUS");
        if (v && *v) {
            c.dir = v;
            mkdir(v, 0755);
        }
    }
    if (c.dir.empty() || c.recorded.size() >= kGlslCorpusProcessLimit) return;
    const std::string text = glslPairText(vertex_src, fragment_src, bound_attribs);
    if (text.size() > kGlslCorpusPairLimit) return;
    // By the pair and where it came from: a second guest in one process that
    // links what the first did is a line of its own in the index.
    if (!c.recorded.insert(glslPairFileName(text) + c.origin).second) return;
    glslCorpusWrite(c.dir, vertex_src, fragment_src, bound_attribs, c.origin);
}

}  // namespace ios32
