// Part of core/src/bridge/libc_bridge.mm: the guest's time zone, and struct tm
// as the guest lays it out -- what localtime, mktime, strftime, strptime,
// ctime, tzset and tzname answer out of. See ios32/guest_time_zone.h.
//
// The guest's TZ is the guest's: setenv, unsetenv and putenv keep it in the
// guest's own environment (env_), and the process's TZ, which is the
// launcher's, is never set. A guest that names a zone has its conversions
// made in that zone by the engine in guest_time_zone.h -- what an iPhone 5
// answered after setenv("TZ", ...) and tzset (tools/devprobe,
// libc.locale.strftime:C,<zone>). One that names none converts in the
// process's own zone, by the host's libc, as it always has: the launch
// environment has no TZ, as a device's has none, and the zone is then the
// person's -- the device's setting there, this host's here.

// What the guest's TZ said when its zone was last read, and the zone.
struct LibcBridge::GuestZone {
    bool set = false;   // the guest has named a zone
    std::string value;  // the name
    tz::Zone zone;      // read from it, where set
    tz::Names names;    // tzname, timezone, daylight
};

namespace {

// A C string of the guest's, bounded by what is mapped.
std::string timeText(GuestMemory& memory, uint32_t at, size_t cap = 4096) {
    if (!at) return {};
    const uint64_t end = memory.regionEnd(at);
    if (end <= at) return {};
    const size_t room = static_cast<size_t>(std::min<uint64_t>(end - at, cap));
    const char* p = reinterpret_cast<const char*>(memory.host(at));
    return std::string(p, strnlen(p, room));
}

void toHostTm(const tz::Tm& in, struct tm* out) {
    memset(out, 0, sizeof *out);
    out->tm_sec = in.sec;
    out->tm_min = in.min;
    out->tm_hour = in.hour;
    out->tm_mday = in.mday;
    out->tm_mon = in.mon;
    out->tm_year = in.year;
    out->tm_wday = in.wday;
    out->tm_yday = in.yday;
    out->tm_isdst = in.isdst;
    out->tm_gmtoff = in.gmtoff;
}

void fromHostTm(const struct tm& in, tz::Tm* out) {
    out->sec = in.tm_sec;
    out->min = in.tm_min;
    out->hour = in.tm_hour;
    out->mday = in.tm_mday;
    out->mon = in.tm_mon;
    out->year = in.tm_year;
    out->wday = in.tm_wday;
    out->yday = in.tm_yday;
    out->isdst = in.tm_isdst;
    out->gmtoff = static_cast<int32_t>(in.tm_gmtoff);
    out->zone = in.tm_zone ? in.tm_zone : "";
}

// The fields of struct tm a strptime conversion fills, as the guest's libc
// (FreeBSD's strptime of the era) filled them. It filled only what the format
// named: no tm_wday or tm_yday worked out from a date it read, which the
// host's does, and no month and day from a %j.
enum : uint32_t {
    kSec = 1, kMin = 2, kHour = 4, kMday = 8, kMon = 16, kYear = 32, kWday = 64, kYday = 128,
};

uint32_t fieldsNamed(const std::string& fmt, int depth = 0) {
    uint32_t mask = 0;
    for (size_t i = 0; i < fmt.size(); ++i) {
        if (fmt[i] != '%' || i + 1 >= fmt.size()) continue;
        char c = fmt[++i];
        if ((c == 'E' || c == 'O') && i + 1 < fmt.size()) c = fmt[++i];
        const char* inner = nullptr;
        switch (c) {
        case 'S': mask |= kSec; break;
        case 'M': mask |= kMin; break;
        case 'H': case 'I': case 'k': case 'l': case 'p': mask |= kHour; break;
        case 'd': case 'e': mask |= kMday; break;
        case 'b': case 'B': case 'h': case 'm': mask |= kMon; break;
        case 'y': case 'Y': case 'C': mask |= kYear; break;
        case 'a': case 'A': case 'u': case 'w': mask |= kWday; break;
        case 'j': mask |= kYday; break;
        case 'c': inner = "%a %b %e %H:%M:%S %Y"; break;
        case 'D': case 'x': inner = "%m/%d/%y"; break;
        case 'F': inner = "%Y-%m-%d"; break;
        case 'R': inner = "%H:%M"; break;
        case 'r': inner = "%I:%M:%S %p"; break;
        case 'T': case 'X': inner = "%H:%M:%S"; break;
        case '+': inner = "%a %b %e %H:%M:%S %Z %Y"; break;
        default: break;
        }
        if (inner && depth < 4) mask |= fieldsNamed(inner, depth + 1);
    }
    return mask;
}

}  // namespace

const LibcBridge::GuestZone& LibcBridge::guestZone() {
    GuestMemory& memory = *heap_.memory();
    bool set = false;
    std::string value;
    // The guest's environment alone. The launch environment the guest starts
    // with (ObjCBridge::guestEnvironment) names no TZ, and a TZ the guest has
    // not set is one it does not have.
    const auto it = env_.find("TZ");
    if (it != env_.end() && it->second) {
        set = true;
        value = timeText(memory, it->second);
    }
    if (guest_zone_ && guest_zone_->set == set && guest_zone_->value == value) return *guest_zone_;
    auto z = std::make_shared<GuestZone>();
    z->set = set;
    z->value = value;
    if (set) {
        z->zone = tz::zoneFor(value);
        z->names = tz::namesOf(z->zone);
    } else {
        // The host's libc says the process's zone's names, in its own words
        // but one: its WILDABBR, "   " -- tzname[1] of a zone with no summer
        // time -- is said as the guest's libc said it, "WILDABBR".
        ::tzset();
        z->names.std = tz::guestAbbr(tzname[0]);
        z->names.dst = tz::guestAbbr(tzname[1]);
        z->names.timezone = static_cast<int32_t>(::timezone);
        z->names.daylight = ::daylight;
    }
    guest_zone_ = z;
    // tzset's three variables follow the zone, as the C library's do: a
    // localtime after a setenv reads the new zone and leaves its names.
    for (uint32_t cell : zone_cells_.tzname) {
        memory.write<uint32_t>(cell, zoneName(z->names.std));
        memory.write<uint32_t>(cell + 4, zoneName(z->names.dst));
    }
    for (uint32_t cell : zone_cells_.timezone) memory.write<int32_t>(cell, z->names.timezone);
    for (uint32_t cell : zone_cells_.daylight) memory.write<int32_t>(cell, z->names.daylight);
    return *guest_zone_;
}

void LibcBridge::writeZoneCells() {
    guest_zone_.reset();
    guestZone();
}

uint32_t LibcBridge::zoneName(const std::string& abbr) {
    const auto it = zone_names_.find(abbr);
    if (it != zone_names_.end()) return it->second;
    const uint32_t at = heap_.alloc(static_cast<uint32_t>(abbr.size()) + 1);
    if (!at) return 0;
    GuestMemory& memory = *heap_.memory();
    if (!abbr.empty()) memory.writeBytes(at, abbr.data(), abbr.size());
    memory.write<uint8_t>(at + static_cast<uint32_t>(abbr.size()), 0);
    zone_names_[abbr] = at;
    return at;
}

bool LibcBridge::guestLocaltime(int64_t t, tz::Tm* out) {
    guestZone();
    const std::shared_ptr<GuestZone> z = guest_zone_;  // held: a tzset may read the zone anew
    if (z->set) return tz::localsub(z->zone, t, out);
    const time_t ht = static_cast<time_t>(t);
    struct tm h;
    if (!::localtime_r(&ht, &h)) return false;
    fromHostTm(h, out);
    return true;
}

bool LibcBridge::guestMktime(tz::Tm* tm, int64_t* t) {
    guestZone();
    const std::shared_ptr<GuestZone> z = guest_zone_;
    if (z->set) {
        bool ok = false;
        *t = tz::mktime(z->zone, tm, 32, &ok);
        return ok;
    }
    // The process's zone: the host's mktime, held to what a 32-bit time_t
    // holds. It writes the zone's name only where it found an answer.
    struct tm h;
    toHostTm(*tm, &h);
    h.tm_zone = nullptr;
    const time_t r = ::mktime(&h);
    if (!h.tm_zone || r < INT32_MIN || r > INT32_MAX) {
        tm->isdst = h.tm_isdst;
        *t = -1;
        return false;
    }
    fromHostTm(h, tm);
    *t = r;
    return true;
}

bool LibcBridge::readGuestTm(uint32_t at, tz::Tm* out, uint32_t* zone_at) {
    GuestMemory& memory = *heap_.memory();
    *out = tz::Tm();
    if (zone_at) *zone_at = 0;
    if (!at || memory.regionEnd(at) < static_cast<uint64_t>(at) + 36) return false;
    int32_t* f[9] = {&out->sec, &out->min, &out->hour, &out->mday, &out->mon,
                     &out->year, &out->wday, &out->yday, &out->isdst};
    for (int i = 0; i < 9; ++i) *f[i] = static_cast<int32_t>(memory.read<uint32_t>(at + 4 * i));
    if (memory.regionEnd(at) >= static_cast<uint64_t>(at) + 44) {
        out->gmtoff = static_cast<int32_t>(memory.read<uint32_t>(at + 36));
        const uint32_t name = memory.read<uint32_t>(at + 40);
        out->zone = timeText(memory, name, 64);
        if (zone_at) *zone_at = name;
    }
    return true;
}

void LibcBridge::writeGuestTm(uint32_t at, const tz::Tm& tm) {
    GuestMemory& memory = *heap_.memory();
    if (!at || memory.regionEnd(at) < static_cast<uint64_t>(at) + 36) return;
    const int32_t f[9] = {tm.sec, tm.min, tm.hour, tm.mday, tm.mon, tm.year, tm.wday, tm.yday, tm.isdst};
    for (int i = 0; i < 9; ++i) memory.write<uint32_t>(at + 4 * i, static_cast<uint32_t>(f[i]));
    if (memory.regionEnd(at) < static_cast<uint64_t>(at) + 44) return;
    memory.write<uint32_t>(at + 36, static_cast<uint32_t>(tm.gmtoff));
    memory.write<uint32_t>(at + 40, tm.zone.empty() ? 0 : zoneName(tm.zone));
}

// The conversions of FreeBSD's strftime (the guest's) that read a zone, said
// here from the guest's tm and the guest's zone:
//
//   %Z  tm_zone where it points somewhere, else tzname[tm_isdst != 0], else
//       (tm_isdst < 0) nothing;
//   %z  tm_gmtoff as +hhmm, nothing for a tm_isdst < 0, padded as the flag
//       before it says;
//   %s  mktime of a copy of the tm, in the guest's zone;
//   %+  the C locale's date format, "%a %b %e %H:%M:%S %Z %Y".
//
// The host's own %z and %s answer in the process's zone whatever the tm says
// (and its %Z read tzname in its own), which put every one of them in the
// Mac's zone. The rest are the host's: they read the fields and nothing else.
std::string LibcBridge::guestTimeFormat(const std::string& fmt, const tz::Tm& tm, uint32_t zone_at) {
    auto literal = [](const std::string& text) {
        std::string out;
        for (char c : text) {
            out += c;
            if (c == '%') out += '%';
        }
        return out;
    };
    std::string out;
    for (size_t i = 0; i < fmt.size(); ++i) {
        if (fmt[i] != '%') {
            out += fmt[i];
            continue;
        }
        size_t j = i + 1;
        char pad = 0;
        while (j < fmt.size() && strchr("EO_-0", fmt[j])) {
            if (fmt[j] != 'E' && fmt[j] != 'O') pad = fmt[j];
            ++j;
        }
        if (j >= fmt.size()) {
            out.append(fmt, i, std::string::npos);
            break;
        }
        const char c = fmt[j];
        if (c == 'Z') {
            std::string name;
            if (zone_at) {
                name = tm.zone;
            } else if (tm.isdst >= 0) {
                guestZone();
                name = tm.isdst ? guest_zone_->names.dst : guest_zone_->names.std;
            }
            out += literal(name);
        } else if (c == 'z') {
            if (tm.isdst >= 0) {
                int32_t diff = tm.gmtoff;
                const char sign = diff < 0 ? '-' : '+';
                if (diff < 0) diff = -diff;
                diff /= 60;
                diff = diff / 60 * 100 + diff % 60;
                char buf[32];
                snprintf(buf, sizeof buf, pad == '-' ? "%c%d" : pad == '_' ? "%c%4d" : "%c%04d", sign, diff);
                out += buf;
            }
        } else if (c == 's') {
            tz::Tm copy = tm;
            int64_t t = -1;
            guestMktime(&copy, &t);
            out += std::to_string(static_cast<int32_t>(t));
        } else if (c == '+') {
            out += guestTimeFormat("%a %b %e %H:%M:%S %Z %Y", tm, zone_at);
        } else {
            out.append(fmt, i, j - i + 1);
        }
        i = j;
    }
    return out;
}

// strptime: the host's parser reads the text, and what the guest's would
// have done differently is done here.
//
// The host's works out tm_wday and tm_yday (and from %j the month and day)
// from what it read; the guest's left every field the format did not name as
// the caller had it. So only the fields the format names are written back.
//
// %s, %z, and a %Z of "GMT" or "UTC" make the guest's convert the time it read
// to local time when it is done -- timegm, then localtime -- and local is the
// guest's zone. The host's converts to its own, so its answer is taken back to
// the instant it stands for (its fields less the tm_gmtoff it set) and that
// instant is converted in the guest's zone. A %Z of any other name is matched
// against the guest's tzname, which sets tm_isdst; it is read here, between
// the pieces of the format the host reads, because the host would match it
// against its own.
const char* LibcBridge::guestStrptime(const char* text, const std::string& fmt_in, uint32_t tp) {
    tz::Tm in;
    uint32_t zone_at = 0;
    if (!readGuestTm(tp, &in, &zone_at)) return nullptr;
    // %+ spelled out, so that its %Z is one of the pieces below.
    std::string fmt;
    for (size_t i = 0; i < fmt_in.size(); ++i) {
        if (fmt_in[i] == '%' && i + 1 < fmt_in.size()) {
            if (fmt_in[i + 1] == '+') {
                fmt += "%a %b %e %H:%M:%S %Z %Y";
                ++i;
                continue;
            }
            fmt += fmt_in[i];
            fmt += fmt_in[++i];
            continue;
        }
        fmt += fmt_in[i];
    }
    // The pieces between the %Z conversions.
    std::vector<std::string> pieces(1);
    for (size_t i = 0; i < fmt.size(); ++i) {
        if (fmt[i] == '%' && i + 1 < fmt.size()) {
            size_t j = i + 1;
            if ((fmt[j] == 'E' || fmt[j] == 'O') && j + 1 < fmt.size()) ++j;
            if (fmt[j] == 'Z') {
                pieces.emplace_back();
                i = j;
                continue;
            }
            pieces.back().append(fmt, i, j - i + 1);
            i = j;
            continue;
        }
        pieces.back() += fmt[i];
    }
    struct tm h;
    toHostTm(in, &h);
    h.tm_gmtoff = 0;
    h.tm_zone = nullptr;
    const char* at = text;
    bool gmt = false;
    bool dst_named = false;
    for (size_t p = 0; p < pieces.size(); ++p) {
        if (p > 0) {
            // %Z: a run of capitals, as the guest's read one.
            const char* end = at;
            while (*end >= 'A' && *end <= 'Z') ++end;
            if (end > at) {
                const std::string name(at, static_cast<size_t>(end - at));
                guestZone();
                const tz::Names names = guest_zone_->names;
                if (name == "GMT" || name == "UTC") {
                    gmt = true;
                } else if (name == names.std) {
                    h.tm_isdst = 0;
                    dst_named = true;
                } else if (name == names.dst) {
                    h.tm_isdst = 1;
                    dst_named = true;
                } else {
                    return nullptr;
                }
                at = end;
            }
        }
        if (pieces[p].empty()) continue;
        const char* stopped = ::strptime(at, pieces[p].c_str(), &h);
        if (!stopped) return nullptr;
        if (h.tm_zone) {
            // The host converted to its own zone: back to the instant.
            struct tm copy = h;
            const time_t instant = ::timegm(&copy) - h.tm_gmtoff;
            ::gmtime_r(&instant, &h);
            h.tm_gmtoff = 0;
            h.tm_zone = nullptr;
            gmt = true;
        }
        at = stopped;
    }
    tz::Tm parsed;
    fromHostTm(h, &parsed);
    if (gmt) {
        // timegm at the guest's width, which is -1 where 32 bits do not
        // reach, and localtime of that, as the guest's did it.
        tz::Tm copy = parsed;
        const int64_t instant = tz::timegm(&copy, 32);
        tz::Tm local;
        if (guestLocaltime(instant, &local)) {
            writeGuestTm(tp, local);
            return at;
        }
    }
    const uint32_t named = fieldsNamed(fmt);
    tz::Tm out = in;
    if (named & kSec) out.sec = parsed.sec;
    if (named & kMin) out.min = parsed.min;
    if (named & kHour) out.hour = parsed.hour;
    if (named & kMday) out.mday = parsed.mday;
    if (named & kMon) out.mon = parsed.mon;
    if (named & kYear) out.year = parsed.year;
    if (named & kWday) out.wday = parsed.wday;
    if (named & kYday) out.yday = parsed.yday;
    if (dst_named) out.isdst = parsed.isdst;
    GuestMemory& memory = *heap_.memory();
    const int32_t f[9] = {out.sec, out.min, out.hour, out.mday, out.mon, out.year, out.wday, out.yday, out.isdst};
    for (int i = 0; i < 9; ++i) memory.write<uint32_t>(tp + 4 * i, static_cast<uint32_t>(f[i]));
    return at;
}
