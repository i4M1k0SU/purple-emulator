// Part of core/host/m32run.cpp: `m32run IMAGE --device-dirs`, a directory
// listed every way a guest lists one, for tests/checks/libc.py to hold to
// what an iPhone 5 on iOS 9.0.2 answered (tools/devprobe/cases/
// os_directories.m, os.dir.*).
//
// The same twenty names, a directory with a file in it and a symbolic link
// are made in a directory of this run's own under $TMPDIR, as the device's
// case made them -- composed and decomposed, capitals and small letters,
// Japanese and fullwidth -- and read back through the guest's own entry
// points (readdir, readdir_r, scandir, glob, fts, getdirentries), through
// NSFileManager's listings as the bridge retells them (inVolumeOrder), and
// as statfs and pathconf describe the volume. A name is said byte by byte,
// \u00NN for each byte past ASCII, as the device's case said it. A line a
// question, `<what>  <json>`; the directory is removed at the end.
#include <fts.h>
#include <glob.h>
#include <sys/mount.h>

namespace devicedirs {

constexpr uint32_t kBase = 0xB3400000u, kSpan = 0x20000u;
constexpr uint32_t kStack = kBase + 0x1F000u;

inline std::string jname(const char* p, size_t n) {
    std::string s = "\"";
    for (size_t i = 0; i < n; ++i) {
        const unsigned char b = static_cast<unsigned char>(p[i]);
        char one[8];
        if (b == '"' || b == '\\') snprintf(one, sizeof one, "\\%c", b);
        else if (b >= 0x20 && b < 0x7F) snprintf(one, sizeof one, "%c", b);
        else snprintf(one, sizeof one, "\\u%04x", b);
        s += one;
    }
    return s + "\"";
}
inline std::string jname(const std::string& s) { return jname(s.data(), s.size()); }
inline std::string list(const std::vector<std::string>& items) {
    std::string s = "[";
    for (size_t i = 0; i < items.size(); ++i) s += (i ? ", " : "") + items[i];
    return s + "]";
}

inline int run(const Image& img, GuestMemory& memory, Loader& loader, ObjCBridge& bridge) {
    std::string err;
    if (!memory.mapRange(kBase, kSpan, kProtRead | kProtWrite, &err) || !memory.commit(&err)) {
        fprintf(stderr, "error: %s\n", err.c_str());
        return 1;
    }
    memset(memory.host(kBase), 0, kSpan);
    Interpreter probe(img, memory, loader);
    auto call = [&](const char* sym, std::initializer_list<uint32_t> regs) {
        for (uint32_t& r : probe.cpu().r) r = 0xDEADBEEF;
        probe.cpu().sp() = kStack;
        uint32_t i = 0;
        for (uint32_t v : regs) probe.cpu().r[i++] = v;
        probe.cpu().lr() = 0;
        std::string serr;
        if (!bridge.libc().call(sym, probe, bridge, &serr)) {
            printf("  %-30s declined: %s\n", sym, serr.c_str());
            return 0xDEADBEEFu;
        }
        return probe.cpu().r[0];
    };
    uint32_t text_at = kBase + 0x10000;
    auto cstr = [&](const std::string& s) {
        const uint32_t at = text_at;
        memory.writeBytes(at, s.c_str(), s.size() + 1);
        text_at += (static_cast<uint32_t>(s.size()) + 16) & ~15u;
        return at;
    };
    auto guestString = [&](uint32_t at) {
        return at ? std::string(reinterpret_cast<const char*>(memory.host(at))) : std::string();
    };
    auto say = [](const char* what, const std::string& v) { printf("  %-46s  %s\n", what, v.c_str()); };

    const char* tmp = getenv("TMPDIR");
    std::string where = std::string(tmp && *tmp ? tmp : "/tmp") + "/ios32-devicedirs-XXXXXX";
    if (!mkdtemp(where.data())) {
        fprintf(stderr, "error: mkdtemp: %s\n", strerror(errno));
        return 1;
    }
    const std::string dir = where + "/o5";
    mkdir(dir.c_str(), 0755);
    static const char* const kNames[] = {
        "c",          "B",       "a",        "10",       "9",       "_x",     "-y",       ".hidden", "a b",
        "\xc3\xa9",   "e\xcc\x81x", "\xe6\x97\xa5\xe6\x9c\xac", "~t", "Z1",  "b2",      "a.png",  "a.PNG",
        "\xef\xbd\x81", "\xc3\x85", "A\xcc\x8a\x62",
    };
    std::vector<std::string> made;
    for (const char* n : kNames) {
        const std::string path = dir + "/" + n;
        const int fd = open(path.c_str(), O_CREAT | O_EXCL | O_WRONLY, 0644);
        made.push_back("[" + jname(n, strlen(n)) + ", " + (fd >= 0 ? "0" : "-1") + "]");
        if (fd >= 0) close(fd);
    }
    mkdir((dir + "/sub").c_str(), 0755);
    close(open((dir + "/sub/inner").c_str(), O_CREAT | O_EXCL | O_WRONLY, 0644));
    symlink("a", (dir + "/link").c_str());
    say("made", list(made));

    const uint32_t d_at = cstr(dir);
    auto typeName = [](uint8_t t) {
        return std::string(t == DT_REG ? "\"reg\"" : t == DT_DIR ? "\"dir\"" : t == DT_LNK ? "\"lnk\"" : "\"other\"");
    };
    {
        std::vector<std::string> out;
        const uint32_t h = call("_opendir", {d_at});
        for (uint32_t e; h && (e = call("_readdir", {h}));) {
            const std::string name = guestString(e + 21);
            out.push_back("[" + jname(name) + ", " + typeName(memory.read<uint8_t>(e + 20)) + ", " +
                          std::to_string(memory.read<uint16_t>(e + 18)) + ", " +
                          std::to_string(memory.read<uint16_t>(e + 16)) + ", " +
                          (memory.read<uint64_t>(e) ? "true" : "false") + "]");
        }
        if (h) call("_closedir", {h});
        say("readdir", list(out));
    }
    {
        std::vector<std::string> out;
        const uint32_t h = call("_opendir", {d_at});
        const uint32_t entry = kBase + 0x2000, result = kBase + 0x1F80;
        while (h && call("_readdir_r", {h, entry, result}) == 0 && memory.read<uint32_t>(result))
            out.push_back(jname(guestString(entry + 21)));
        if (h) call("_closedir", {h});
        say("readdir_r", list(out));
    }
    // And again after a rewinddir: the listing read afresh, in the same order.
    {
        std::vector<std::string> first, again;
        const uint32_t h = call("_opendir", {d_at});
        for (uint32_t e; h && first.size() < 5 && (e = call("_readdir", {h}));) first.push_back(jname(guestString(e + 21)));
        if (h) call("_rewinddir", {h});
        for (uint32_t e; h && again.size() < 5 && (e = call("_readdir", {h}));) again.push_back(jname(guestString(e + 21)));
        if (h) call("_closedir", {h});
        say("rewinddir starts again", first == again ? "true" : "false");
    }
    auto scanned = [&](uint32_t compar) {
        const uint32_t out = kBase + 0x1F84;
        const int32_t n = static_cast<int32_t>(call("_scandir", {d_at, out, 0, compar}));
        std::vector<std::string> names;
        const uint32_t vec = memory.read<uint32_t>(out);
        for (int32_t i = 0; i < n; ++i) {
            const uint32_t e = memory.read<uint32_t>(vec + 4 * static_cast<uint32_t>(i));
            names.push_back(jname(guestString(e + 21)));
            call("_free", {e});
        }
        if (n >= 0) call("_free", {vec});
        return list(names);
    };
    say("scandir:NULL", scanned(0));
    say("scandir:alphasort", scanned(loader.trapForSymbol("_alphasort")));
    auto globbed = [&](uint32_t flags) {
        const uint32_t g = kBase + 0x3000;
        memset(memory.host(g), 0, 64);
        const uint32_t pattern = cstr(dir + "/*");
        call("_glob", {pattern, flags, 0, g});
        std::vector<std::string> names;
        const uint32_t count = memory.read<uint32_t>(g), vec = memory.read<uint32_t>(g + 16);
        for (uint32_t i = 0; vec && i < count; ++i)
            names.push_back(jname(guestString(memory.read<uint32_t>(vec + 4 * i)).substr(dir.size() + 1)));
        call("_globfree", {g});
        return list(names);
    };
    say("glob", globbed(0));
    say("glob:NOSORT", globbed(GLOB_NOSORT));
    {
        const uint32_t argv = kBase + 0x3100;
        memory.write<uint32_t>(argv, d_at);
        memory.write<uint32_t>(argv + 4, 0);
        const uint32_t h = call("_fts_open", {argv, FTS_PHYSICAL | FTS_NOCHDIR, 0});
        std::vector<std::string> names;
        for (uint32_t e; h && (e = call("_fts_read", {h}));) {
            if (memory.read<int16_t>(e + 54) == 0 || memory.read<uint16_t>(e + 56) == FTS_DP) continue;
            names.push_back(jname(guestString(memory.read<uint32_t>(e + 24)).substr(dir.size() + 1)));
        }
        if (h) call("_fts_close", {h});
        say("fts", list(names));
    }
    {
        // The old system call's records: d_namlen at 7, the name at 8.
        const int fd = static_cast<int32_t>(call("_open", {d_at, O_RDONLY}));
        const uint32_t buf = kBase + 0x4000, base = kBase + 0x1F88;
        std::vector<std::string> names;
        for (int32_t n; (n = static_cast<int32_t>(call("_getdirentries", {static_cast<uint32_t>(fd), buf, 0x2000, base}))) > 0;) {
            for (int32_t at = 0; at < n;) {
                const uint16_t len = memory.read<uint16_t>(buf + at + 4);
                const uint8_t namlen = memory.read<uint8_t>(buf + at + 7);
                names.push_back(jname(reinterpret_cast<const char*>(memory.host(buf + at + 8)), namlen));
                if (!len) break;
                at += len;
            }
        }
        call("_close", {static_cast<uint32_t>(fd)});
        say("getdirentries", list(names));
    }
    // NSFileManager's, as the bridge retells them to the guest.
    {
        auto names = [&](int kind, bool* attributes = nullptr) {
            std::vector<std::string> out;
            for (const std::string& n : retoldDirectoryListing(dir.c_str(), kind, attributes)) out.push_back(jname(n));
            return list(out);
        };
        say("NSFileManager.contentsOfDirectoryAtPath", names(0));
        say("NSFileManager.contentsOfDirectoryAtURL", names(1));
        bool attributes = false;
        say("NSFileManager.enumeratorAtPath", names(2, &attributes));
        say("...each with its attributes", attributes ? "true" : "false");
        const std::string skipped = names(4);
        say("...and skipDescendants leaves sub/inner out",
            skipped.find("sub/inner") == std::string::npos && skipped.find("\"sub\"") != std::string::npos
                ? "true" : "false");
        say("NSFileManager.subpathsOfDirectoryAtPath", names(3));
    }
    // A name made composed, listed.
    {
        const std::string one = where + "/name";
        mkdir(one.c_str(), 0755);
        close(open((one + "/\xc3\xa9").c_str(), O_CREAT | O_EXCL | O_WRONLY, 0644));
        std::vector<std::string> out;
        const uint32_t h = call("_opendir", {cstr(one)});
        for (uint32_t e; h && (e = call("_readdir", {h}));) out.push_back(jname(guestString(e + 21)));
        if (h) call("_closedir", {h});
        say("name:composed listed", list(out));
    }
    {
        const uint32_t fs = kBase + 0x6000;
        call("_statfs", {d_at, fs});
        const uint32_t flags = memory.read<uint32_t>(fs + 64) &
                               (MNT_RDONLY | MNT_NOSUID | MNT_NODEV | MNT_LOCAL | MNT_JOURNALED | MNT_DOVOLFS |
                                MNT_ROOTFS | MNT_NOEXEC | MNT_UNION | MNT_ASYNC);
        char v[96];
        snprintf(v, sizeof v, "%d 0x%08x %u", static_cast<int32_t>(memory.read<uint32_t>(fs + 4)), flags,
                 memory.read<uint32_t>(fs + 68));
        say("statfs iosize flags fssubtype", v);
        snprintf(v, sizeof v, "%d %d", static_cast<int32_t>(call("_pathconf", {d_at, _PC_FILESIZEBITS})),
                 static_cast<int32_t>(call("_pathconf", {d_at, _PC_XATTR_SIZE_BITS})));
        say("pathconf FILESIZEBITS XATTR_SIZE_BITS", v);
    }
    std::string rm = "rm -rf '" + where + "'";
    if (system(rm.c_str()) != 0) fprintf(stderr, "warning: could not remove %s\n", where.c_str());
    return 0;
}

}  // namespace devicedirs
