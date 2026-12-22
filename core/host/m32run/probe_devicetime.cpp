// Part of core/host/m32run.cpp: `m32run IMAGE --device-time`, libc's time
// conversions asked as tools/devprobe/cases/libc_locale.m asked an iPhone 5 on
// iOS 9.0.2, for tests/checks/devprobe_memory.py to hold to its answers.
//
// Everything is called through the bridge as a guest calls it, with the
// guest's own setenv and tzset (the process's TZ is never set), under the
// case's fixed conditions -- TZ GMT, 2010-06-07 12:34:56 UTC -- and a line a
// question, `<question><TAB><its JSON>`, in the case's own shapes:
//
//   strftime:C,<zone>         localtime_r in the zone, and strftime of it by
//                             each conversion (libc_locale_time)
//   strptime:<text>|<format>  strptime and timegm of what it read
//   tzname:<zone>             tzset's tzname, timezone and daylight
//   localtime:<zone>          localtime by pointer, and whether the cell and
//                             the name are the same each call
//   mktime:<zone>,<label>     mktime of each of the case's questions, and the
//   timegm:<label>            tm as it wrote it back (libc_locale_mktime)
//   gmtime                    gmtime by pointer
//
// and two the case does not ask, of the names tzset leaves:
//
//   strftime:%Z,<zone>        strftime's %Z of a tm with no tm_zone, its
//                             tm_isdst 0, 1 and -1
//   tzname:(unset)            tzname, timezone and daylight once the guest
//   strftime:%Z,(unset)       has unset TZ and called tzset -- the process's
//                             zone, the host's libc's answer -- and %Z then
//
// tzname, timezone and daylight are cells of the probe's own, registered as a
// bind registers the guest's (LibcBridge::zone_cells_).
namespace devicetime {

constexpr uint32_t kBase = 0xB3500000u, kSpan = 0x10000u;
constexpr uint32_t kStack = kBase + 0xF000u;
constexpr int32_t kFixedTime = 1275914096;

inline std::string jbytes(const char* p, size_t n) {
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
            printf("  %s\tdeclined: %s\n", sym, serr.c_str());
            return 0xDEADBEEFu;
        }
        return probe.cpu().r[0];
    };
    // Strings of the probe's, each where it was first put.
    uint32_t text_at = kBase + 0x8000;
    std::map<std::string, uint32_t> texts;
    auto cstr = [&](const std::string& s) {
        auto it = texts.find(s);
        if (it != texts.end()) return it->second;
        const uint32_t at = text_at;
        memory.writeBytes(at, s.c_str(), s.size() + 1);
        text_at += (static_cast<uint32_t>(s.size()) + 16) & ~15u;
        texts[s] = at;
        return at;
    };
    auto guestString = [&](uint32_t at) -> std::string {
        if (!at || at == 0xDEADBEEFu) return "null";
        const char* p = reinterpret_cast<const char*>(memory.host(at));
        return jbytes(p, strnlen(p, 256));
    };
    auto num = [](int64_t v) { return std::to_string(v); };
    auto word = [&](uint32_t at) { return static_cast<int32_t>(memory.read<uint32_t>(at)); };
    auto say = [](const std::string& what, const std::string& v) { printf("  %s\t%s\n", what.c_str(), v.c_str()); };

    const uint32_t when = kBase + 0x100, tm = kBase + 0x200, buf = kBase + 0x400, small = kBase + 0x500;
    const uint32_t cells = kBase + 0x600;  // tzname (8), timezone (4), daylight (4)
    memory.write<uint32_t>(when, static_cast<uint32_t>(kFixedTime));
    LibcBridge& libc = bridge.libc();
    libc.zone_cells_.tzname.push_back(cells);
    libc.zone_cells_.timezone.push_back(cells + 8);
    libc.zone_cells_.daylight.push_back(cells + 12);
    auto setTz = [&](const char* zone) {
        call("_setenv", {cstr("TZ"), cstr(zone), 1});
        call("_tzset", {});
    };
    setTz("GMT");

    // ---- libc_locale_time: localtime_r in each zone, and strftime of it.
    static const char* const kFormats[] = {
        "%c", "%x", "%X", "%a", "%A", "%b", "%B", "%p", "%Z", "%z", "%e", "%G", "%g", "%V", "%u", "%w",
        "%U", "%W", "%j", "%s", "%D", "%F", "%T", "%R", "%r", "%h", "%C", "%y", "%Y", "%k", "%l", "%+",
        "%Ec", "%EY", "%Od", "%Ey", "%n%t", "%Q", "%%", "%-d", "%_d", "%0e", "%v",
    };
    static const char* const kZones[] = {"GMT", "Asia/Tokyo", "America/New_York", "EST5EDT", "JST-9", "bogus/zone"};
    for (const char* zone : kZones) {
        setTz(zone);
        memset(memory.host(tm), 0, 44);
        call("_localtime_r", {when, tm});
        const std::string tmSaid = "[" + num(word(tm + 20)) + ", " + num(word(tm + 16)) + ", " + num(word(tm + 12)) +
                                   ", " + num(word(tm + 8)) + ", " + num(word(tm + 32)) + ", " + num(word(tm + 36)) +
                                   ", " + guestString(memory.read<uint32_t>(tm + 40)) + "]";
        std::string formats = "{";
        for (const char* f : kFormats) {
            memset(memory.host(buf), 0xA5, 128);
            const uint32_t n = call("_strftime", {buf, 128, cstr(f), tm});
            formats += jbytes(f, strlen(f)) + ": " +
                       (n ? jbytes(reinterpret_cast<const char*>(memory.host(buf)), n) : std::string("0")) + ", ";
        }
        memset(memory.host(small), 0xA5, 4);
        const uint32_t s = call("_strftime", {small, 4, cstr("%Y-%m"), tm});
        char hex[9];
        const uint8_t* b = memory.host(small);
        snprintf(hex, sizeof hex, "%02x%02x%02x%02x", b[0], b[1], b[2], b[3]);
        formats += "\"size4:%Y-%m\": [" + num(static_cast<int32_t>(s)) + ", \"" + hex + "\"]}";
        say(std::string("strftime:C,") + zone, "{\"tm\": " + tmSaid + ", \"formats\": " + formats + "}");
    }
    setTz("GMT");

    // ---- strptime of a few forms, and timegm of what it read.
    static const struct {
        const char *input, *format;
    } kParses[] = {
        {"2010-06-07 12:34:56", "%Y-%m-%d %H:%M:%S"},
        {"Mon Jun  7 12:34:56 2010", "%c"},
        {"07/06/10", "%d/%m/%y"},
        {"1275914096", "%s"},
        {"2010-06-07T12:34:56+0900", "%Y-%m-%dT%H:%M:%S%z"},
        {"Jun 31 2010", "%b %d %Y"},
        {"12:34 PM", "%I:%M %p"},
    };
    for (const auto& p : kParses) {
        memset(memory.host(tm), 0, 44);
        memory.write<uint32_t>(tm + 32, static_cast<uint32_t>(-1));
        const uint32_t text = cstr(p.input);
        const uint32_t end = call("_strptime", {text, cstr(p.format), tm});
        const uint32_t copy = kBase + 0x300;
        memcpy(memory.host(copy), memory.host(tm), 44);
        const int32_t made = static_cast<int32_t>(call("_timegm", {copy}));
        std::string tmSaid = "[";
        for (int off : {20, 16, 12, 8, 4, 0, 24, 28, 36}) tmSaid += num(word(tm + off)) + (off == 36 ? "]" : ", ");
        say(std::string("strptime:") + p.input + "|" + p.format,
            "{\"end\": " + num(end ? static_cast<int64_t>(end) - text : -1) + ", \"tm\": " + tmSaid +
                ", \"timegm\": " + num(made) + "}");
    }

    // ---- libc_locale_mktime
    const uint32_t kept = cstr("kept");
    auto whole = [&](uint32_t at) {
        std::string out = "[";
        for (int off : {20, 16, 12, 8, 4, 0, 24, 28, 32, 36}) out += num(word(at + off)) + ", ";
        const uint32_t zone = memory.read<uint32_t>(at + 40);
        return out + (zone == kept ? std::string("\"kept\"") : guestString(zone)) + "]";
    };
    static const struct {
        const char* label;
        int32_t year, mon, mday, hour, min, sec, isdst;
    } kAsks[] = {
        {"plain", 110, 5, 7, 8, 34, 56, -1},
        {"month13", 110, 12, 7, 8, 34, 56, -1},
        {"day0", 110, 5, 0, 8, 34, 56, -1},
        {"sec61", 110, 5, 7, 8, 34, 61, -1},
        {"month13,day0,sec61", 110, 12, 0, 23, 59, 61, -1},
        {"all-1", 110, -1, -1, -1, -1, -1, -1},
        {"isdst0", 110, 5, 7, 8, 34, 56, 0},
        {"isdst1", 110, 5, 7, 8, 34, 56, 1},
        {"winter,isdst1", 110, 0, 15, 12, 0, 0, 1},
        {"skipped", 110, 2, 14, 2, 30, 0, -1},
        {"skipped,isdst0", 110, 2, 14, 2, 30, 0, 0},
        {"skipped,isdst1", 110, 2, 14, 2, 30, 0, 1},
        {"twice", 110, 10, 7, 1, 30, 0, -1},
        {"twice,isdst0", 110, 10, 7, 1, 30, 0, 0},
        {"twice,isdst1", 110, 10, 7, 1, 30, 0, 1},
        {"2040", 140, 0, 1, 0, 0, 0, -1},
        {"1901-12-13T20:45:52", 1, 11, 13, 20, 45, 52, -1},
        {"1900", 0, 0, 1, 0, 0, 0, -1},
    };
    auto ask = [&](size_t i) {
        const int32_t f[11] = {kAsks[i].sec, kAsks[i].min, kAsks[i].hour, kAsks[i].mday, kAsks[i].mon, kAsks[i].year,
                               -7,           -7,           kAsks[i].isdst, 12345,       static_cast<int32_t>(kept)};
        for (int k = 0; k < 11; ++k) memory.write<uint32_t>(tm + 4 * k, static_cast<uint32_t>(f[k]));
    };
    auto names = [&](const std::string& zone) {
        say("tzname:" + zone,
            "{\"tzname\": [" + guestString(memory.read<uint32_t>(cells)) + ", " +
                guestString(memory.read<uint32_t>(cells + 4)) + "], \"timezone\": " + num(word(cells + 8)) +
                ", \"daylight\": " + num(word(cells + 12)) + "}");
    };
    // %Z of a tm whose tm_zone is NULL: tzname[tm_isdst != 0], or nothing
    // for a tm_isdst below 0.
    auto zoneFormat = [&](const std::string& zone) {
        std::string out = "[";
        for (int32_t isdst : {0, 1, -1}) {
            memset(memory.host(tm), 0, 44);
            memory.write<uint32_t>(tm + 12, 7);
            memory.write<uint32_t>(tm + 16, 5);
            memory.write<uint32_t>(tm + 20, 110);
            memory.write<uint32_t>(tm + 32, static_cast<uint32_t>(isdst));
            memset(memory.host(buf), 0xA5, 128);
            const uint32_t n = call("_strftime", {buf, 128, cstr("%Z"), tm});
            out += (n < 128 ? jbytes(reinterpret_cast<const char*>(memory.host(buf)), n) : std::string("null")) +
                   (isdst < 0 ? "]" : ", ");
        }
        say("strftime:%Z," + zone, out);
    };
    for (const char* zone : {"GMT", "America/New_York", "JST-9"}) {
        setTz(zone);
        names(zone);
        zoneFormat(zone);
        const uint32_t first = call("_localtime", {when});
        const std::string said = whole(first);
        const uint32_t first_zone = memory.read<uint32_t>(first + 40);
        memset(memory.host(tm), 0, 44);
        call("_localtime_r", {when, tm});
        const uint32_t mine_zone = memory.read<uint32_t>(tm + 40);
        const uint32_t again = call("_localtime", {when});
        say(std::string("localtime:") + zone,
            "{\"tm\": " + said + ", \"sameCell\": " + (first == again ? "true" : "false") +
                ", \"sameName\": " + (first_zone == memory.read<uint32_t>(again + 40) ? "true" : "false") +
                ", \"rSameName\": " + (mine_zone == first_zone ? "true" : "false") + "}");
        for (size_t i = 0; i < sizeof kAsks / sizeof kAsks[0]; ++i) {
            ask(i);
            const int32_t made = static_cast<int32_t>(call("_mktime", {tm}));
            say(std::string("mktime:") + zone + "," + kAsks[i].label,
                "{\"t\": " + num(made) + ", \"tm\": " + whole(tm) + "}");
        }
    }
    setTz("GMT");
    say("gmtime", "{\"tm\": " + whole(call("_gmtime", {when})) + "}");
    for (size_t i = 0; i < sizeof kAsks / sizeof kAsks[0]; ++i) {
        ask(i);
        const int32_t made = static_cast<int32_t>(call("_timegm", {tm}));
        say(std::string("timegm:") + kAsks[i].label, "{\"t\": " + num(made) + ", \"tm\": " + whole(tm) + "}");
    }
    call("_unsetenv", {cstr("TZ")});
    call("_tzset", {});
    names("(unset)");
    zoneFormat("(unset)");
    return 0;
}

}  // namespace devicetime
