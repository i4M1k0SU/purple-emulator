// The guest's time zone, apart from the process's.
//
// A guest that sets TZ -- setenv, putenv -- and calls tzset, localtime or
// mktime is converting in a zone of its own. The process's zone is the
// launcher's: setting TZ in the host's environment for the length of a call
// would move every other thread's localtime with it for that while, and the
// host's getenv is no safer against a setenv on another thread. So the zone
// the guest named is read here, from the same database the C library reads,
// and the conversions are made in it the way the C library makes them
// (tzcode, which iOS 9's libc and the Mac's both are):
//
//   - zoneFor: what tzset makes of a TZ. "" is UTC; a name (with or without
//     its leading ':') is a TZif file under the zoneinfo directory, or a path
//     to one there; failing that the value is read as a POSIX zone
//     ("JST-9", "EST5EDT,M3.2.0,M11.1.0", "<+09>-9"), and failing that it is
//     UTC -- which is how "bogus/zone" reads on an iPhone 5 (tools/devprobe,
//     libc.locale.strftime:C,bogus/zone).
//   - localsub / gmtsub: localtime and gmtime of an instant.
//   - mktime / timegm: the C library's search, in the time_t of the width
//     asked for (32 bits for a guest), and its answers at the edges: a wall
//     time a change of clocks skipped or repeats, and a tm_isdst the zone does
//     not agree with -- the Mac's answers, which an iPhone 5 gave too where
//     it was asked (libc.locale.mktime).
//   - namesOf: tzname, timezone and daylight, as tzset leaves them, with
//     iOS 9's WILDABBR for a kind of time the zone never has.
//
// Header-only and of the standard library alone, so that tests/checks/libc.py
// can compile it beside a driver and hold it to the host's own libc; what the
// device answered is held through the bridge (m32run --device-time,
// tests/checks/devprobe_memory.py).
#pragma once

#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>

#include <algorithm>
#include <cstdint>
#include <cstring>
#include <string>
#include <vector>

namespace ios32::tz {

// A local time type: the offset east of UTC, whether it is summer time, and
// its abbreviation. isstd and isut are the TZif indicators, which only the
// "posixrules" adaptation reads.
struct Type {
    int32_t gmtoff = 0;
    bool isdst = false;
    bool isstd = false;
    bool isut = false;
    std::string abbr;
};

// One edge of a POSIX rule: Jn (a day of 1..365 that never counts 29
// February), n (0..365, counting it) or Mm.w.d (day d of week w of month m,
// w 5 the last), and the local time of day it happens at.
struct RuleDay {
    enum Kind : uint8_t { kJulian, kDayOfYear, kMonthWeekDay };
    Kind kind = kMonthWeekDay;
    int day = 0, week = 0, mon = 0;
    int32_t secs = 2 * 3600;
};

// A POSIX TZ value read: the standard type, and the summer type and the two
// edges between them where there is one.
struct Posix {
    Type std, dst;
    bool has_dst = false;
    bool has_rule = false;
    RuleDay start, end;
};

struct Zone {
    std::vector<int64_t> ats;   // transition instants, ascending
    std::vector<uint8_t> idx;   // the type each one starts
    std::vector<Type> types;    // never empty
    // What follows the last transition: a TZif's footer. A file of the
    // slimmer kind stops listing transitions where the footer's rule can say
    // them.
    bool has_footer = false;
    Posix footer;
    // False for TZ="", which tzcode makes UTC "fast rather than right": a
    // zone that lists no types at all, so tzname has nothing to say and a
    // tm_isdst of 0 or 1 has nothing to be matched against.
    bool listed = true;
};

// struct tm, the guest's nine fields and the two after them; zone is the
// abbreviation tm_zone points at, empty for none.
struct Tm {
    int32_t sec = 0, min = 0, hour = 0, mday = 0, mon = 0, year = 0, wday = 0, yday = 0, isdst = 0;
    int32_t gmtoff = 0;
    std::string zone;
};

// tzcode's WILDABBR: tzname for a kind of time the zone never has --
// tzname[1] of a zone without summer time, both of TZ="" -- and so what
// strftime's %Z says of a tm with no tm_zone and a tm_isdst of that kind.
// iOS 9's libc spells it "WILDABBR" (an iPhone 5 on iOS 9.0.2, tools/devprobe
// libc.locale.tzname:GMT and :JST-9); the tzcode of today, the Mac's libc
// among them, spells it "   ".
inline const char* wildAbbr() { return "WILDABBR"; }

// A name of the host's tzname, in the guest's libc's words: the host's
// WILDABBR is the guest's. No zone's own abbreviation is three spaces --
// tzcode takes three or more letters, digits, '+' or '-' for one -- so "   "
// is never anything else.
inline std::string guestAbbr(const char* host) {
    if (!host) return {};
    return std::strcmp(host, "   ") == 0 ? std::string(wildAbbr()) : std::string(host);
}

// tzname, timezone and daylight.
struct Names {
    std::string std = wildAbbr(), dst = wildAbbr();
    int32_t timezone = 0;
    int32_t daylight = 0;
};

constexpr int64_t kSecsPerDay = 86400;
constexpr int64_t kWrong = -1;

// ---------------------------------------------------------------- calendar

inline int64_t floorDiv(int64_t a, int64_t b) {
    const int64_t q = a / b;
    return (a % b != 0 && ((a < 0) != (b < 0))) ? q - 1 : q;
}

inline bool isLeap(int64_t y) { return (y % 4 == 0 && y % 100 != 0) || y % 400 == 0; }

inline int monthLength(int64_t y, int mon /* 1..12 */) {
    static const int kDays[12] = {31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31};
    return mon == 2 && isLeap(y) ? 29 : kDays[mon - 1];
}

// Days from 1970-01-01 to a proleptic Gregorian date, and back.
inline int64_t daysFromCivil(int64_t y, int m /* 1..12 */, int d) {
    y -= m <= 2;
    const int64_t era = floorDiv(y, 400);
    const int64_t yoe = y - era * 400;
    const int64_t doy = (153 * (m + (m > 2 ? -3 : 9)) + 2) / 5 + d - 1;
    const int64_t doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    return era * 146097 + doe - 719468;
}

inline void civilFromDays(int64_t z, int64_t* y, int* m, int* d) {
    z += 719468;
    const int64_t era = floorDiv(z, 146097);
    const int64_t doe = z - era * 146097;
    const int64_t yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
    const int64_t doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    const int64_t mp = (5 * doy + 2) / 153;
    *d = static_cast<int>(doy - (153 * mp + 2) / 5 + 1);
    *m = static_cast<int>(mp < 10 ? mp + 3 : mp - 9);
    *y = yoe + era * 400 + (*m <= 2);
}

// The fields of an instant seen at an offset: tzcode's timesub, without leap
// seconds (no zone a device or this host uses has them). False where the
// year does not fit tm_year.
inline bool fieldsOf(int64_t t, int32_t gmtoff, Tm* out) {
    const int64_t s = t + gmtoff;
    const int64_t days = floorDiv(s, kSecsPerDay);
    const int64_t rem = s - days * kSecsPerDay;
    int64_t y;
    int m, d;
    civilFromDays(days, &y, &m, &d);
    const int64_t year = y - 1900;
    if (year < INT32_MIN || year > INT32_MAX) return false;
    out->hour = static_cast<int32_t>(rem / 3600);
    out->min = static_cast<int32_t>(rem % 3600 / 60);
    out->sec = static_cast<int32_t>(rem % 60);
    out->year = static_cast<int32_t>(year);
    out->mon = m - 1;
    out->mday = d;
    out->wday = static_cast<int32_t>(((days + 4) % 7 + 7) % 7);
    out->yday = static_cast<int32_t>(days - daysFromCivil(y, 1, 1));
    return true;
}

// ---------------------------------------------------------------- POSIX TZ

// tzcode's getzname, getqzname, getnum, getsecs, getoffset and getrule.
inline const char* zname(const char* s) {
    while (*s && !(*s >= '0' && *s <= '9') && *s != ',' && *s != '-' && *s != '+') ++s;
    return s;
}

inline const char* qzname(const char* s) {
    while (*s && *s != '>') ++s;
    return s;
}

inline const char* number(const char* s, int* out, int lo, int hi) {
    if (!s || !(*s >= '0' && *s <= '9')) return nullptr;
    int n = 0;
    do {
        n = n * 10 + (*s - '0');
        if (n > hi) return nullptr;
        ++s;
    } while (*s >= '0' && *s <= '9');
    if (n < lo) return nullptr;
    *out = n;
    return s;
}

// hh[:mm[:ss]], hours to a week's worth (the footer of a TZif may say a
// rule's time as 25 or as -1).
inline const char* secsOf(const char* s, int32_t* out) {
    int n;
    s = number(s, &n, 0, 24 * 7 - 1);
    if (!s) return nullptr;
    int32_t secs = n * 3600;
    if (*s == ':') {
        s = number(s + 1, &n, 0, 59);
        if (!s) return nullptr;
        secs += n * 60;
        if (*s == ':') {
            s = number(s + 1, &n, 0, 60);
            if (!s) return nullptr;
            secs += n;
        }
    }
    *out = secs;
    return s;
}

// An offset as POSIX writes it: seconds west, "+" optional.
inline const char* offsetOf(const char* s, int32_t* west) {
    bool neg = false;
    if (*s == '-') {
        neg = true;
        ++s;
    } else if (*s == '+') {
        ++s;
    }
    s = secsOf(s, west);
    if (s && neg) *west = -*west;
    return s;
}

inline const char* ruleOf(const char* s, RuleDay* r) {
    if (*s == 'J') {
        r->kind = RuleDay::kJulian;
        s = number(s + 1, &r->day, 1, 365);
    } else if (*s == 'M') {
        r->kind = RuleDay::kMonthWeekDay;
        s = number(s + 1, &r->mon, 1, 12);
        if (!s || *s++ != '.') return nullptr;
        s = number(s, &r->week, 1, 5);
        if (!s || *s++ != '.') return nullptr;
        s = number(s, &r->day, 0, 6);
    } else if (*s >= '0' && *s <= '9') {
        r->kind = RuleDay::kDayOfYear;
        s = number(s, &r->day, 0, 365);
    } else {
        return nullptr;
    }
    if (!s) return nullptr;
    r->secs = 2 * 3600;
    if (*s == '/') {
        int32_t west;
        s = offsetOf(s + 1, &west);  // a time of day, signed for the footers that need it
        if (!s) return nullptr;
        r->secs = west;
    }
    return s;
}

// A name, quoted in <> or not. Empty on failure.
inline const char* nameOf(const char* s, std::string* name) {
    if (*s == '<') {
        const char* from = s + 1;
        s = qzname(from);
        if (*s != '>') return nullptr;
        name->assign(from, static_cast<size_t>(s - from));
        return s + 1;
    }
    const char* from = s;
    s = zname(s);
    name->assign(from, static_cast<size_t>(s - from));
    return s;
}

// tzparse's reading of the value, without making the zone of it.
inline bool parsePosix(const char* s, Posix* out) {
    Posix p;
    s = nameOf(s, &p.std.abbr);
    if (!s || p.std.abbr.empty() || !*s) return false;
    int32_t std_west;
    s = offsetOf(s, &std_west);
    if (!s) return false;
    p.std.gmtoff = -std_west;
    if (*s) {
        s = nameOf(s, &p.dst.abbr);
        if (!s || p.dst.abbr.empty()) return false;
        int32_t dst_west = std_west - 3600;
        if (*s && *s != ',' && *s != ';') {
            s = offsetOf(s, &dst_west);
            if (!s) return false;
        }
        p.has_dst = true;
        p.dst.gmtoff = -dst_west;
        p.dst.isdst = true;
        if (*s == ',' || *s == ';') {
            s = ruleOf(s + 1, &p.start);
            if (!s || *s++ != ',') return false;
            s = ruleOf(s, &p.end);
            if (!s || *s) return false;
            p.has_rule = true;
        } else if (*s) {
            return false;
        }
    }
    *out = p;
    return true;
}

// tzcode's transtime: seconds from the start of a year, in the local time
// the edge is written in, to the edge.
inline int64_t transTime(int64_t year, const RuleDay& r) {
    int64_t value = 0;
    switch (r.kind) {
    case RuleDay::kJulian:
        value = (r.day - 1) * kSecsPerDay;
        if (isLeap(year) && r.day >= 60) value += kSecsPerDay;
        break;
    case RuleDay::kDayOfYear:
        value = r.day * kSecsPerDay;
        break;
    case RuleDay::kMonthWeekDay: {
        const int64_t first = daysFromCivil(year, r.mon, 1);
        const int dow = static_cast<int>(((first + 4) % 7 + 7) % 7);
        int d = r.day - dow;
        if (d < 0) d += 7;
        const int len = monthLength(year, r.mon);
        for (int i = 1; i < r.week; ++i) {
            if (d + 7 >= len) break;
            d += 7;
        }
        value = (first - daysFromCivil(year, 1, 1) + d) * kSecsPerDay;
        break;
    }
    }
    return value + r.secs;
}

// The rule POSIX gives no rules for: the United States' since 2007, which is
// what tzcode falls back on where the "posixrules" file is not there.
inline Posix withDefaultRule(Posix p) {
    p.has_rule = true;
    p.start = RuleDay{RuleDay::kMonthWeekDay, 0, 2, 3, 2 * 3600};
    p.end = RuleDay{RuleDay::kMonthWeekDay, 0, 1, 11, 2 * 3600};
    return p;
}

// The type a POSIX rule gives an instant (a footer's: after the last
// transition a file lists).
inline const Type& posixAt(const Posix& p, int64_t t) {
    if (!p.has_dst) return p.std;
    const Posix q = p.has_rule ? p : withDefaultRule(p);
    Tm f;
    if (!fieldsOf(t, q.std.gmtoff, &f)) return p.std;
    const int64_t year = static_cast<int64_t>(f.year) + 1900;
    const int64_t jan1 = daysFromCivil(year, 1, 1) * kSecsPerDay;
    const int64_t start = jan1 + transTime(year, q.start) - q.std.gmtoff;
    const int64_t end = jan1 + transTime(year, q.end) - q.dst.gmtoff;
    const bool dst = start < end ? (t >= start && t < end) : !(t >= end && t < start);
    return dst ? p.dst : p.std;
}

// tzparse's zone of a POSIX value with rules: the summer type first and the
// standard one second, and two transitions a year from 1970 to 2037. Before
// 1970 such a zone is on standard time, after 2037 on whichever the last
// transition left -- as tzcode made it.
inline Zone zoneOfRule(const Posix& p) {
    Zone z;
    Type dst = p.dst, std = p.std;
    z.types = {dst, std};
    for (int64_t year = 1970; year <= 2037; ++year) {
        const int64_t jan1 = daysFromCivil(year, 1, 1) * kSecsPerDay;
        const int64_t start = jan1 + transTime(year, p.start) - p.std.gmtoff;
        const int64_t end = jan1 + transTime(year, p.end) - p.dst.gmtoff;
        if (start > end) {
            z.ats.push_back(end);
            z.idx.push_back(1);
            z.ats.push_back(start);
            z.idx.push_back(0);
        } else {
            z.ats.push_back(start);
            z.idx.push_back(0);
            z.ats.push_back(end);
            z.idx.push_back(1);
        }
    }
    return z;
}

// ---------------------------------------------------------------- TZif

inline uint32_t be32(const uint8_t* p) {
    return static_cast<uint32_t>(p[0]) << 24 | static_cast<uint32_t>(p[1]) << 16 |
           static_cast<uint32_t>(p[2]) << 8 | p[3];
}

// RFC 8536: the version 2+ data where the file has it, else the version 1
// data; leap second records are stepped over.
inline bool parseTZif(const uint8_t* p, size_t n, Zone* out) {
    auto header = [&](size_t at, uint32_t c[6]) {
        if (at + 44 > n || memcmp(p + at, "TZif", 4) != 0) return false;
        for (int i = 0; i < 6; ++i) c[i] = be32(p + at + 20 + 4 * i);
        return true;
    };
    uint32_t c[6];
    if (!header(0, c)) return false;
    const char version = static_cast<char>(p[4]);
    auto blockSize = [](const uint32_t k[6], size_t tsize) {
        // isutcnt, isstdcnt, leapcnt, timecnt, typecnt, charcnt
        return static_cast<uint64_t>(k[3]) * tsize + k[3] + static_cast<uint64_t>(k[4]) * 6 + k[5] +
               static_cast<uint64_t>(k[2]) * (tsize + 4) + k[1] + k[0];
    };
    size_t at = 44;
    size_t tsize = 4;
    const uint64_t first = blockSize(c, 4);
    if (at + first > n) return false;
    if (version >= '2') {
        at += static_cast<size_t>(first);
        if (!header(at, c)) return false;
        at += 44;
        tsize = 8;
        if (at + blockSize(c, 8) > n) return false;
    }
    const uint32_t isutcnt = c[0], isstdcnt = c[1], leapcnt = c[2], timecnt = c[3], typecnt = c[4],
                   charcnt = c[5];
    if (typecnt == 0 || typecnt > 256 || (isstdcnt && isstdcnt != typecnt) ||
        (isutcnt && isutcnt != typecnt))
        return false;
    Zone z;
    const uint8_t* q = p + at;
    for (uint32_t i = 0; i < timecnt; ++i) {
        int64_t t;
        if (tsize == 8) {
            t = static_cast<int64_t>(static_cast<uint64_t>(be32(q)) << 32 | be32(q + 4));
        } else {
            t = static_cast<int32_t>(be32(q));
        }
        if (!z.ats.empty() && t <= z.ats.back()) return false;
        z.ats.push_back(t);
        q += tsize;
    }
    for (uint32_t i = 0; i < timecnt; ++i) {
        if (q[i] >= typecnt) return false;
        z.idx.push_back(q[i]);
    }
    q += timecnt;
    const uint8_t* ttis = q;
    q += typecnt * 6;
    const char* chars = reinterpret_cast<const char*>(q);
    q += charcnt;
    q += leapcnt * (tsize + 4);
    for (uint32_t i = 0; i < typecnt; ++i) {
        Type t;
        t.gmtoff = static_cast<int32_t>(be32(ttis + 6 * i));
        t.isdst = ttis[6 * i + 4] != 0;
        const uint32_t ai = ttis[6 * i + 5];
        if (ai >= charcnt && !(ai == 0 && charcnt == 0)) return false;
        if (charcnt) t.abbr.assign(chars + ai, strnlen(chars + ai, charcnt - ai));
        t.isstd = isstdcnt ? q[i] != 0 : false;
        t.isut = isutcnt ? q[isstdcnt + i] != 0 : false;
        z.types.push_back(t);
    }
    q += isstdcnt + isutcnt;
    if (tsize == 8) {
        const uint8_t* end = p + n;
        if (q < end && *q == '\n') {
            const uint8_t* nl = static_cast<const uint8_t*>(memchr(q + 1, '\n', static_cast<size_t>(end - q - 1)));
            if (nl && nl > q + 1) {
                const std::string footer(reinterpret_cast<const char*>(q + 1), static_cast<size_t>(nl - q - 1));
                Posix f;
                if (parsePosix(footer.c_str(), &f)) {
                    z.has_footer = true;
                    z.footer = f;
                }
            }
        }
    }
    *out = std::move(z);
    return true;
}

// The zoneinfo directories, the device's and this host's name for it first.
inline const std::vector<std::string>& zoneDirs() {
    static const std::vector<std::string> dirs = {"/usr/share/zoneinfo", "/var/db/timezone/zoneinfo"};
    return dirs;
}

inline bool readZoneFile(const std::string& path, std::string* out) {
    const int fd = ::open(path.c_str(), O_RDONLY | O_NONBLOCK | O_CLOEXEC);
    if (fd < 0) return false;
    struct stat st;
    bool ok = ::fstat(fd, &st) == 0 && S_ISREG(st.st_mode) && st.st_size > 0 && st.st_size <= (1 << 20);
    if (ok) {
        out->resize(static_cast<size_t>(st.st_size));
        size_t got = 0;
        while (got < out->size()) {
            const ssize_t r = ::read(fd, &(*out)[got], out->size() - got);
            if (r <= 0) break;
            got += static_cast<size_t>(r);
        }
        ok = got == out->size();
    }
    ::close(fd);
    return ok;
}

// tzload: a name under the zoneinfo directory, or an absolute path to a file
// in it (or /etc/localtime). A path that climbs out with ".." is not read:
// the value is the guest's, and what it opens is this host's.
inline bool loadZoneFile(std::string name, Zone* out) {
    if (!name.empty() && name[0] == ':') name.erase(0, 1);
    if (name.empty() || name.find("..") != std::string::npos) return false;
    std::vector<std::string> paths;
    if (name[0] == '/') {
        bool inside = name == "/etc/localtime";
        for (const std::string& dir : zoneDirs())
            if (name.compare(0, dir.size() + 1, dir + "/") == 0) inside = true;
        if (!inside) return false;
        paths.push_back(name);
    } else {
        for (const std::string& dir : zoneDirs()) paths.push_back(dir + "/" + name);
    }
    for (const std::string& path : paths) {
        std::string bytes;
        if (!readZoneFile(path, &bytes)) continue;
        if (parseTZif(reinterpret_cast<const uint8_t*>(bytes.data()), bytes.size(), out)) return true;
    }
    return false;
}

// The UTC tzcode falls back on.
inline Zone utcZone() {
    Zone z;
    Type t;
    t.abbr = "UTC";
    z.types.push_back(t);
    return z;
}

// tzparse's zone for a POSIX value with summer time and no rules: the
// "posixrules" file's transitions, moved to this zone's offsets, and the two
// types the value names. tzcode moves a transition by the summer offsets
// only once it is in summer time, and it never notes that it is (its `isdst`
// stays false), so every transition is moved by the difference of the
// standard offsets -- the file's as of the transition before -- which is what
// the C library answers and so what is done here.
inline bool zoneOfPosixRules(const Posix& p, Zone* out) {
    Zone rules;
    if (!loadZoneFile("posixrules", &rules) || rules.ats.empty()) return false;
    const int32_t std_west = -p.std.gmtoff;
    int32_t their_std = 0;
    for (size_t i = 0; i < rules.ats.size(); ++i) {
        const Type& t = rules.types[rules.idx[i]];
        if (!t.isdst) {
            their_std = -t.gmtoff;
            break;
        }
    }
    Zone z;
    for (size_t i = 0; i < rules.ats.size(); ++i) {
        const Type& t = rules.types[rules.idx[i]];
        int64_t at = rules.ats[i];
        if (!t.isut) at += std_west - their_std;
        if (!t.isdst) their_std = -t.gmtoff;
        if (!z.ats.empty() && at <= z.ats.back()) continue;
        z.ats.push_back(at);
        z.idx.push_back(t.isdst ? 1 : 0);
    }
    z.types = {p.std, p.dst};
    *out = std::move(z);
    return true;
}

// What tzset makes of a TZ value. (Unset is not this function's question: it
// is the process's own zone.)
inline Zone zoneFor(const std::string& value) {
    if (value.empty()) {
        Zone z = utcZone();
        z.listed = false;
        return z;
    }
    Zone z;
    if (loadZoneFile(value, &z)) return z;
    Posix p;
    if (parsePosix(value.c_str(), &p)) {
        if (!p.has_dst) {
            z = Zone();
            z.types.push_back(p.std);
            return z;
        }
        if (p.has_rule) return zoneOfRule(p);
        if (zoneOfPosixRules(p, &z)) return z;
        return zoneOfRule(withDefaultRule(p));
    }
    return utcZone();
}

// ---------------------------------------------------------------- converting

// The type for instants before the first transition: the first standard
// type, as tzcode chose it.
inline size_t defaultType(const Zone& z) {
    for (size_t i = 0; i < z.types.size(); ++i)
        if (!z.types[i].isdst) return i;
    return 0;
}

inline const Type& typeAt(const Zone& z, int64_t t) {
    if (z.ats.empty()) return z.has_footer ? posixAt(z.footer, t) : z.types[defaultType(z)];
    if (t < z.ats.front()) return z.types[defaultType(z)];
    if (t > z.ats.back() && z.has_footer) return posixAt(z.footer, t);
    const size_t i = static_cast<size_t>(std::upper_bound(z.ats.begin(), z.ats.end(), t) - z.ats.begin());
    return z.types[z.idx[i - 1]];
}

inline bool localsub(const Zone& z, int64_t t, Tm* out) {
    const Type& type = typeAt(z, t);
    if (!fieldsOf(t, type.gmtoff, out)) return false;
    out->isdst = type.isdst ? 1 : 0;
    out->gmtoff = type.gmtoff;
    out->zone = type.abbr;
    return true;
}

inline bool gmtsub(int64_t t, Tm* out) {
    if (!fieldsOf(t, 0, out)) return false;
    out->isdst = 0;
    out->gmtoff = 0;
    out->zone = "UTC";
    return true;
}

// tzset's names: tzname, timezone and daylight from the most recent
// transitions backwards -- the zone's current standard and summer names
// rather than the first it ever had, and timezone the current standard
// time's offset west. A kind of time the zone never has is named
// WILDABBR: tzname[1] of "GMT" and "JST-9" was "WILDABBR" on the device.
inline Names namesOf(const Zone& z) {
    Names n;
    n.std = n.dst = wildAbbr();
    if (!z.listed) return n;
    std::vector<uint8_t> order = z.idx;
    if (order.empty() && z.types.size() == 1) order.push_back(0);
    enum { kStd = 1, kDst = 2, kDaylight = 4 };
    int need = kStd | kDst | kDaylight;
    for (int i = static_cast<int>(order.size()) - 1; i >= 0 && need; --i) {
        const Type& t = z.types[order[i]];
        if ((need & kDaylight) && t.isdst) {
            need &= ~kDaylight;
            n.daylight = 1;
        }
        if (t.isdst) {
            if (need & kDst) {
                need &= ~kDst;
                n.dst = t.abbr;
            }
        } else if (need & kStd) {
            need &= ~kStd;
            n.std = t.abbr;
            n.timezone = -t.gmtoff;
        }
    }
    return n;
}

// ---------------------------------------------------------------- mktime

namespace detail {

inline bool addOverflows(int32_t* v, int64_t delta) {
    const int64_t r = static_cast<int64_t>(*v) + delta;
    if (r < INT32_MIN || r > INT32_MAX) return true;
    *v = static_cast<int32_t>(r);
    return false;
}

// tzcode's normalize_overflow: units into [0, base), the carry into tens.
inline bool normalize(int32_t* tens, int32_t* units, int32_t base) {
    const int32_t delta = *units >= 0 ? *units / base : -1 - (-1 - *units) / base;
    *units -= delta * base;
    return addOverflows(tens, delta);
}

inline int tmcomp(const Tm& a, const Tm& b) {
    if (a.year != b.year) return a.year < b.year ? -1 : 1;
    if (a.mon != b.mon) return a.mon < b.mon ? -1 : 1;
    if (a.mday != b.mday) return a.mday < b.mday ? -1 : 1;
    if (a.hour != b.hour) return a.hour < b.hour ? -1 : 1;
    if (a.min != b.min) return a.min < b.min ? -1 : 1;
    if (a.sec != b.sec) return a.sec < b.sec ? -1 : 1;
    return 0;
}

struct Search {
    const Zone* zone;  // null: UTC, gmtime's
    bool narrow;       // a 32-bit time_t, the guest's
    int64_t lowest() const { return narrow ? INT32_MIN : INT64_MIN; }
    int64_t highest() const { return narrow ? INT32_MAX : INT64_MAX; }
    // An instant a time_t of this width holds.
    bool fits(int64_t t) const { return t >= lowest() && t <= highest(); }
    bool sub(int64_t t, Tm* out) const {
        return fits(t) && (zone ? localsub(*zone, t, out) : gmtsub(t, out));
    }
    const std::vector<Type>& types() const {
        static const std::vector<Type> utc = utcZone().types;
        static const std::vector<Type> none;
        return zone ? (zone->listed ? zone->types : none) : utc;
    }
    // One type and no transitions: a fixed offset, UTC's own among them.
    bool fixed() const { return !zone || (zone->listed && zone->ats.empty() && zone->types.size() == 1); }
    const std::vector<uint8_t>& order() const {
        static const std::vector<uint8_t> none;
        return zone ? zone->idx : none;
    }
};

// time2sub: the fields normalised, then the instant whose local fields are
// those, found by halving the range of time_t as tzcode searches; a wall time
// that is there twice is the one the search meets first, which depends on
// time_t's width, and tm_isdst decides between the two where it is given.
inline int64_t time2sub(const Search& s, Tm* tmp, bool* okay, bool norm_secs) {
    *okay = false;
    Tm your = *tmp;
    if (norm_secs && normalize(&your.min, &your.sec, 60)) return kWrong;
    if (normalize(&your.hour, &your.min, 60)) return kWrong;
    if (normalize(&your.mday, &your.hour, 24)) return kWrong;
    int64_t y = your.year;
    {
        const int32_t delta = your.mon >= 0 ? your.mon / 12 : -1 - (-1 - your.mon) / 12;
        your.mon -= delta * 12;
        y += delta;
    }
    y += 1900;
    while (your.mday <= 0) {
        --y;
        const int64_t li = y + (1 < your.mon);
        your.mday += isLeap(li) ? 366 : 365;
    }
    while (your.mday > 366) {
        const int64_t li = y + (1 < your.mon);
        your.mday -= isLeap(li) ? 366 : 365;
        ++y;
    }
    for (;;) {
        const int i = monthLength(y, your.mon + 1);
        if (your.mday <= i) break;
        your.mday -= i;
        if (++your.mon >= 12) {
            your.mon = 0;
            ++y;
        }
    }
    y -= 1900;
    if (y < INT32_MIN || y > INT32_MAX) return kWrong;
    your.year = static_cast<int32_t>(y);
    int32_t saved_seconds;
    if (your.sec >= 0 && your.sec < 60) {
        saved_seconds = 0;
    } else if (y + 1900 < 1970) {
        if (addOverflows(&your.sec, 1 - 60)) return kWrong;
        saved_seconds = your.sec;
        your.sec = 59;
    } else {
        saved_seconds = your.sec;
        your.sec = 0;
    }
    int64_t lo = s.lowest(), hi = s.highest();
    int64_t t;
    Tm mine;
    for (;;) {
        t = lo / 2 + hi / 2;
        if (t < lo) t = lo;
        else if (t > hi) t = hi;
        int dir;
        if (!s.sub(t, &mine)) dir = t > 0 ? 1 : -1;  // too far out for a struct tm
        else dir = tmcomp(mine, your);
        if (dir != 0) {
            if (t == lo) {
                if (t == s.highest()) return kWrong;
                ++t;
                ++lo;
            } else if (t == hi) {
                if (t == s.lowest()) return kWrong;
                --t;
                --hi;
            }
            if (lo > hi) return kWrong;
            if (dir > 0) hi = t;
            else lo = t;
            continue;
        }
        if (your.isdst < 0 || mine.isdst == your.isdst) break;
        // The right time of the wrong kind: the same wall time of the kind
        // asked for, if the zone has it.
        const std::vector<Type>& types = s.types();
        bool found = false;
        for (int i = static_cast<int>(types.size()) - 1; i >= 0 && !found; --i) {
            if (types[i].isdst != (your.isdst != 0)) continue;
            for (int j = static_cast<int>(types.size()) - 1; j >= 0; --j) {
                if (types[j].isdst == (your.isdst != 0)) continue;
                const int64_t newt = t + types[j].gmtoff - types[i].gmtoff;
                if (!s.sub(newt, &mine)) continue;
                if (tmcomp(mine, your) != 0) continue;
                if (mine.isdst != your.isdst) continue;
                t = newt;
                found = true;
                break;
            }
        }
        if (!found) return kWrong;
        break;
    }
    t += saved_seconds;
    if (!s.sub(t, tmp)) return kWrong;
    *okay = true;
    return t;
}

inline int64_t time2(const Search& s, Tm* tmp, bool* okay) {
    const int64_t t = time2sub(s, tmp, okay, false);
    return *okay ? t : time2sub(s, tmp, okay, true);
}

// time1, with the two answers the Mac's libc gives at the edges where
// tzcode's own would be -1: in a zone of one fixed offset a tm_isdst is not
// held against the wall time, and a wall time a change of clocks skipped,
// asked for with tm_isdst -1, is read as standard time (the hour after it,
// in summer time). A zone that has transitions and never summer time still
// answers -1 to a tm_isdst of 1, as both do. The iPhone 5 gave the Mac's
// answers where it was asked (libc.locale.mktime:GMT,isdst1, :JST-9,isdst1,
// :America/New_York,skipped).
inline int64_t time1(const Search& s, Tm* tmp) {
    if (tmp->isdst > 1) tmp->isdst = 1;
    if (tmp->isdst >= 0 && s.fixed()) {
        Tm asked = *tmp;
        asked.isdst = -1;
        bool ok;
        const int64_t t = time2(s, &asked, &ok);
        if (ok) {
            *tmp = asked;
            return t;
        }
    }
    bool okay;
    int64_t t = time2(s, tmp, &okay);
    if (okay) return t;
    if (tmp->isdst < 0) tmp->isdst = 0;
    // Somebody took a time of one kind and did arithmetic on it: try it as
    // each kind the zone has had, the most recent first.
    const std::vector<Type>& types = s.types();
    std::vector<uint8_t> seen_order;
    std::vector<bool> seen(types.size(), false);
    const std::vector<uint8_t>& order = s.order();
    for (int i = static_cast<int>(order.size()) - 1; i >= 0; --i) {
        if (!seen[order[i]]) {
            seen[order[i]] = true;
            seen_order.push_back(order[i]);
        }
    }
    for (uint8_t same : seen_order) {
        if (types[same].isdst != (tmp->isdst != 0)) continue;
        for (uint8_t other : seen_order) {
            if (types[other].isdst == (tmp->isdst != 0)) continue;
            const int32_t shift = types[other].gmtoff - types[same].gmtoff;
            Tm moved = *tmp;
            if (addOverflows(&moved.sec, shift)) continue;
            moved.isdst = moved.isdst ? 0 : 1;
            t = time2(s, &moved, &okay);
            if (okay) {
                *tmp = moved;
                return t;
            }
        }
    }
    return kWrong;
}

}  // namespace detail

// mktime in a zone, at a time_t of `width` bits (32 for a guest). The fields
// are written back normalised, with the offset and the abbreviation, where
// there is an answer; where there is none the answer is -1, *ok is false and
// only tm_isdst may have changed. (-1 is also an answer: the second before
// 1970 began, in UTC.)
inline int64_t mktime(const Zone& z, Tm* tm, int width = 32, bool* ok = nullptr) {
    detail::Search s{&z, width < 64};
    const std::string before = tm->zone;
    tm->zone.clear();
    const int64_t t = detail::time1(s, tm);
    const bool answered = !(t == kWrong && tm->zone.empty());
    if (!answered) tm->zone = before;
    if (ok) *ok = answered;
    return t;
}

inline int64_t timegm(Tm* tm, int width = 32, bool* ok = nullptr) {
    tm->isdst = 0;
    detail::Search s{nullptr, width < 64};
    const std::string before = tm->zone;
    tm->zone.clear();
    const int64_t t = detail::time1(s, tm);
    const bool answered = !(t == kWrong && tm->zone.empty());
    if (!answered) tm->zone = before;
    if (ok) *ok = answered;
    return t;
}

}  // namespace ios32::tz
