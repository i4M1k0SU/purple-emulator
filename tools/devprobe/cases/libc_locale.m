// libc's locales, and what is formatted under them (O10): which names
// setlocale takes and what it says back, localeconv's fields and
// nl_langinfo's answers under "C" and under the named locales it took,
// strftime and strptime of a fixed time, localtime and gmtime by pointer,
// mktime's normalising and what it writes back, tzset's tzname, timezone and
// daylight, the multibyte conversions and wcwidth, the ctype of the bytes
// 0x80 to 0xFF, and which names iconv_open takes and what it makes of a few
// Japanese characters.
//
// Everything runs under DPWithFixedConditions -- "C", TZ GMT -- and a case
// that sets a locale or TZ puts "C" or GMT back before the next row; the
// owner's own locale is never read, except setlocale's answer to "" (which
// takes it from the environment), said by its shape unless it is "C". The
// time is DP_FIXED_TIME, 2010-06-07 12:34:56 UTC. A line is
// libc.locale.<what>.

#import <Foundation/Foundation.h>
#include <ctype.h>
#include <errno.h>
#include <langinfo.h>
#include <locale.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <wchar.h>

#import "devprobe.h"

#pragma clang diagnostic ignored "-Wformat-nonliteral"

static NSString *jbytes(const char *p, size_t n) {
    if (!p) return @"null";
    NSMutableString *s = [NSMutableString stringWithString:@"\""];
    for (size_t i = 0; i < n; i++) {
        const unsigned char ch = (unsigned char)p[i];
        if (ch == '"' || ch == '\\') [s appendFormat:@"\\%c", ch];
        else if (ch >= 0x20 && ch < 0x7F) [s appendFormat:@"%c", ch];
        else [s appendFormat:@"\\u%04x", ch];
    }
    [s appendString:@"\""];
    return s;
}

static NSString *jcs(const char *p) { return p ? jbytes(p, strlen(p)) : @"null"; }

// The named locales asked for, after "C".
static const char *const kLocales[] = {"en_US.UTF-8", "ja_JP.UTF-8", "fr_FR.UTF-8", "de_DE.ISO8859-1", "ja_JP.SJIS",
                                       "ja_JP.eucJP"};

DP_CASE(libc_locale_names, behaviour) {
    const char *now = setlocale(LC_ALL, NULL);
    const BOOL plain = now && (strcmp(now, "C") == 0 || strcmp(now, "POSIX") == 0);
    DPReport(c, "libc.locale.setlocale:LC_ALL,NULL", now != NULL, nil,
             plain ? jcs(now) : DPJMasked(now ? [NSString stringWithUTF8String:now] : nil));
    DPWithFixedConditions(^{
        const char *fromEnvironment = setlocale(LC_ALL, "");
        const BOOL envPlain = fromEnvironment &&
                              (strcmp(fromEnvironment, "C") == 0 || strcmp(fromEnvironment, "POSIX") == 0);
        DPReport(c, "libc.locale.setlocale:LC_ALL,\"\"", fromEnvironment != NULL, nil,
                 envPlain || !fromEnvironment ? jcs(fromEnvironment)
                                              : DPJMasked([NSString stringWithUTF8String:fromEnvironment]));
        setlocale(LC_ALL, "C");
        static const char *const names[] = {"C",        "POSIX",       "en_US.UTF-8", "ja_JP.UTF-8", "ja_JP.SJIS",
                                            "ja_JP.eucJP", "fr_FR",    "fr_FR.UTF-8", "de_DE.ISO8859-1", "UTF-8",
                                            "en_US",    "ja",          "bogus",       "C.UTF-8",     "en_US.utf8"};
        for (size_t i = 0; i < sizeof names / sizeof names[0]; i++) {
            const char *all = setlocale(LC_ALL, names[i]);
            NSString *allSaid = jcs(all);
            setlocale(LC_ALL, "C");
            const char *numeric = setlocale(LC_NUMERIC, names[i]);
            NSString *numericSaid = jcs(numeric);
            const char *whole = setlocale(LC_ALL, NULL);
            NSString *wholeSaid = jcs(whole);
            setlocale(LC_ALL, "C");
            char name[96];
            snprintf(name, sizeof name, "libc.locale.setlocale:%s", names[i]);
            DPReport(c, name, all != NULL, nil,
                     DPJObject(@"LC_ALL", allSaid, @"LC_NUMERIC", numericSaid, @"thenLC_ALL", wholeSaid, nil));
        }
    });
}

static NSString *conv(void) {
    const struct lconv *l = localeconv();
    if (!l) return @"null";
    return DPJObject(@"decimal_point", jcs(l->decimal_point), @"thousands_sep", jcs(l->thousands_sep),
                     @"grouping", jcs(l->grouping), @"int_curr_symbol", jcs(l->int_curr_symbol),
                     @"currency_symbol", jcs(l->currency_symbol), @"mon_decimal_point", jcs(l->mon_decimal_point),
                     @"mon_thousands_sep", jcs(l->mon_thousands_sep), @"mon_grouping", jcs(l->mon_grouping),
                     @"positive_sign", jcs(l->positive_sign), @"negative_sign", jcs(l->negative_sign),
                     @"frac_digits", DPJInt(l->frac_digits), @"int_frac_digits", DPJInt(l->int_frac_digits),
                     @"p_cs_precedes", DPJInt(l->p_cs_precedes), @"p_sep_by_space", DPJInt(l->p_sep_by_space),
                     @"n_cs_precedes", DPJInt(l->n_cs_precedes), @"n_sep_by_space", DPJInt(l->n_sep_by_space),
                     @"p_sign_posn", DPJInt(l->p_sign_posn), @"n_sign_posn", DPJInt(l->n_sign_posn), nil);
}

static NSString *langinfo(void) {
    static const struct {
        const char *name;
        nl_item item;
    } items[] = {
        {"CODESET", CODESET},   {"D_T_FMT", D_T_FMT},   {"D_FMT", D_FMT},       {"T_FMT", T_FMT},
        {"T_FMT_AMPM", T_FMT_AMPM}, {"AM_STR", AM_STR}, {"PM_STR", PM_STR},     {"DAY_1", DAY_1},
        {"ABDAY_1", ABDAY_1},   {"MON_1", MON_1},       {"ABMON_1", ABMON_1},   {"MON_12", MON_12},
        {"RADIXCHAR", RADIXCHAR}, {"THOUSEP", THOUSEP}, {"YESEXPR", YESEXPR},   {"NOEXPR", NOEXPR},
        {"CRNCYSTR", CRNCYSTR}, {"ERA", ERA},           {"ALT_DIGITS", ALT_DIGITS}, {"unknown:9999", 9999},
    };
    NSMutableArray *out = [NSMutableArray array];
    for (size_t i = 0; i < sizeof items / sizeof items[0]; i++)
        [out addObject:[NSString stringWithFormat:@"%@:%@", DPJCStr(items[i].name), jcs(nl_langinfo(items[i].item))]];
    return [NSString stringWithFormat:@"{%@}", [out componentsJoinedByString:@","]];
}

// The formats of numbers that a locale changes: a radix, a grouping, a
// number read back.
static NSString *numbers(void) {
    char buf[64];
    snprintf(buf, sizeof buf, "%'.2f|%.1f|%'d", 1234567.891, 2.5, 1234567);
    static const char comma[] = "1,5";
    char *end = NULL;
    const double d = strtod(comma, &end);
    uint64_t bits;
    memcpy(&bits, &d, sizeof bits);
    return DPJObject(@"printf", jcs(buf), @"strtod:1,5", DPJArray(@[ DPJHex64(bits), DPJInt(end - comma) ]),
                     @"MB_CUR_MAX", DPJInt((long long)MB_CUR_MAX), nil);
}

DP_CASE(libc_locale_conventions, behaviour) {
    DPWithFixedConditions(^{
        DPReport(c, "libc.locale.localeconv:C", YES, nil, conv());
        DPReport(c, "libc.locale.nl_langinfo:C", YES, nil, langinfo());
        DPReport(c, "libc.locale.numbers:C", YES, nil, numbers());
        for (size_t i = 0; i < sizeof kLocales / sizeof kLocales[0]; i++) {
            char name[96];
            if (!setlocale(LC_ALL, kLocales[i])) {
                snprintf(name, sizeof name, "libc.locale.localeconv:%s", kLocales[i]);
                DPSkip(c, name, "setlocale refused it");
                continue;
            }
            snprintf(name, sizeof name, "libc.locale.localeconv:%s", kLocales[i]);
            DPReport(c, name, YES, nil, conv());
            snprintf(name, sizeof name, "libc.locale.nl_langinfo:%s", kLocales[i]);
            DPReport(c, name, YES, nil, langinfo());
            snprintf(name, sizeof name, "libc.locale.numbers:%s", kLocales[i]);
            DPReport(c, name, YES, nil, numbers());
            setlocale(LC_ALL, "C");
        }
    });
}

// strftime of the fixed time, by each conversion, in GMT and in two zones,
// under "C" and under ja_JP.UTF-8.
static NSString *formatted(const struct tm *t) {
    static const char *const formats[] = {
        "%c", "%x", "%X", "%a", "%A", "%b", "%B", "%p", "%Z", "%z", "%e", "%G", "%g", "%V", "%u", "%w",
        "%U", "%W", "%j", "%s", "%D", "%F", "%T", "%R", "%r", "%h", "%C", "%y", "%Y", "%k", "%l", "%+",
        "%Ec", "%EY", "%Od", "%Ey", "%n%t", "%Q", "%%", "%-d", "%_d", "%0e", "%v",
    };
    NSMutableArray *out = [NSMutableArray array];
    for (size_t i = 0; i < sizeof formats / sizeof formats[0]; i++) {
        char buf[128];
        memset(buf, 0xA5, sizeof buf);
        const size_t n = strftime(buf, sizeof buf, formats[i], t);
        [out addObject:[NSString stringWithFormat:@"%@:%@", DPJCStr(formats[i]), n ? jbytes(buf, n) : DPJInt(0)]];
    }
    // Too small a buffer: 0, and what is in it.
    char small[4];
    memset(small, 0xA5, sizeof small);
    const size_t s = strftime(small, sizeof small, "%Y-%m", t);
    [out addObject:[NSString stringWithFormat:@"\"size4:%%Y-%%m\":%@", DPJArray(@[ DPJUInt(s), DPJStr(DPHex(small, 4)) ])]];
    return [NSString stringWithFormat:@"{%@}", [out componentsJoinedByString:@","]];
}

DP_CASE(libc_locale_time, behaviour) {
    DPWithFixedConditions(^{
        const time_t at = DP_FIXED_TIME;
        static const char *const zones[] = {"GMT", "Asia/Tokyo", "America/New_York", "EST5EDT", "JST-9", "bogus/zone"};
        for (size_t z = 0; z < sizeof zones / sizeof zones[0]; z++) {
            setenv("TZ", zones[z], 1);
            tzset();
            struct tm t;
            memset(&t, 0, sizeof t);
            localtime_r(&at, &t);
            char name[96];
            snprintf(name, sizeof name, "libc.locale.strftime:C,%s", zones[z]);
            DPReport(c, name, YES, nil,
                     DPJObject(@"tm", DPJArray(@[ DPJInt(t.tm_year), DPJInt(t.tm_mon), DPJInt(t.tm_mday),
                                                   DPJInt(t.tm_hour), DPJInt(t.tm_isdst), DPJInt(t.tm_gmtoff),
                                                   jcs(t.tm_zone) ]),
                               @"formats", formatted(&t), nil));
        }
        setenv("TZ", "GMT", 1);
        tzset();
        struct tm t;
        gmtime_r(&at, &t);
        for (size_t i = 0; i < 2; i++) {
            const char *loc = i == 0 ? "ja_JP.UTF-8" : "fr_FR.UTF-8";
            char name[96];
            snprintf(name, sizeof name, "libc.locale.strftime:%s,GMT", loc);
            if (!setlocale(LC_ALL, loc)) {
                DPSkip(c, name, "setlocale refused it");
                continue;
            }
            DPReport(c, name, YES, nil, formatted(&t));
            setlocale(LC_ALL, "C");
        }
        // strptime of a few forms, and mktime and timegm of what it read.
        static const struct {
            const char *input, *format;
        } parses[] = {
            {"2010-06-07 12:34:56", "%Y-%m-%d %H:%M:%S"},
            {"Mon Jun  7 12:34:56 2010", "%c"},
            {"07/06/10", "%d/%m/%y"},
            {"1275914096", "%s"},
            {"2010-06-07T12:34:56+0900", "%Y-%m-%dT%H:%M:%S%z"},
            {"Jun 31 2010", "%b %d %Y"},
            {"12:34 PM", "%I:%M %p"},
        };
        for (size_t i = 0; i < sizeof parses / sizeof parses[0]; i++) {
            struct tm p;
            memset(&p, 0, sizeof p);
            p.tm_isdst = -1;
            const char *end = strptime(parses[i].input, parses[i].format, &p);
            struct tm copy = p;
            const time_t made = timegm(&copy);
            char name[96];
            snprintf(name, sizeof name, "libc.locale.strptime:%s|%s", parses[i].input, parses[i].format);
            DPReport(c, name, end != NULL, nil,
                     DPJObject(@"end", DPJInt(end ? end - parses[i].input : -1),
                               @"tm", DPJArray(@[ DPJInt(p.tm_year), DPJInt(p.tm_mon), DPJInt(p.tm_mday),
                                                   DPJInt(p.tm_hour), DPJInt(p.tm_min), DPJInt(p.tm_sec),
                                                   DPJInt(p.tm_wday), DPJInt(p.tm_yday), DPJInt(p.tm_gmtoff) ]),
                               @"timegm", DPJInt(made), nil));
        }
    });
}

// A struct tm whole: the nine fields, tm_gmtoff and tm_zone -- "kept" where
// tm_zone is still the pointer the case put there.
static const char kKeptZone[] = "kept";
static NSString *tmWhole(const struct tm *t) {
    return DPJArray(@[ DPJInt(t->tm_year), DPJInt(t->tm_mon), DPJInt(t->tm_mday), DPJInt(t->tm_hour), DPJInt(t->tm_min),
                       DPJInt(t->tm_sec), DPJInt(t->tm_wday), DPJInt(t->tm_yday), DPJInt(t->tm_isdst),
                       DPJInt(t->tm_gmtoff), t->tm_zone == kKeptZone ? @"\"kept\"" : jcs(t->tm_zone) ]);
}

// What mktime is asked in each zone, and timegm of the same: the fixed time
// as New York's clock read it; a 13th month, a day 0 and a 61st second, alone
// and together, and every field -1; tm_isdst 0 and 1 against summer time and
// 1 in winter; 02:30 on 14 March 2010, which New York's clocks skipped, and
// 01:30 on 7 November 2010, which they read twice, each with tm_isdst -1, 0
// and 1; and three years a 32-bit time_t reaches or does not (2040, the
// first second it holds in UTC, 1900).
static const struct {
    const char *label;
    int year, mon, mday, hour, min, sec, isdst;
} kMktimeAsks[] = {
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

static struct tm asked(size_t i) {
    struct tm t;
    memset(&t, 0, sizeof t);
    t.tm_year = kMktimeAsks[i].year;
    t.tm_mon = kMktimeAsks[i].mon;
    t.tm_mday = kMktimeAsks[i].mday;
    t.tm_hour = kMktimeAsks[i].hour;
    t.tm_min = kMktimeAsks[i].min;
    t.tm_sec = kMktimeAsks[i].sec;
    t.tm_isdst = kMktimeAsks[i].isdst;
    // What mktime does not read, set to what it would never write.
    t.tm_wday = -7;
    t.tm_yday = -7;
    t.tm_gmtoff = 12345;
    t.tm_zone = (char *)kKeptZone;
    return t;
}

// localtime and gmtime that answer by pointer (and whether tm_zone is one
// name the library keeps or one made each call), mktime's normalising and
// what it writes back, and tzset's three variables, in GMT, a zone with
// summer time and a POSIX zone without.
DP_CASE(libc_locale_mktime, behaviour) {
    DPWithFixedConditions(^{
        const time_t at = DP_FIXED_TIME;
        static const char *const zones[] = {"GMT", "America/New_York", "JST-9"};
        for (size_t z = 0; z < sizeof zones / sizeof zones[0]; z++) {
            setenv("TZ", zones[z], 1);
            tzset();
            char name[128];
            snprintf(name, sizeof name, "libc.locale.tzname:%s", zones[z]);
            DPReport(c, name, YES, nil,
                     DPJObject(@"tzname", DPJArray(@[ jcs(tzname[0]), jcs(tzname[1]) ]), @"timezone",
                               DPJInt(timezone), @"daylight", DPJInt(daylight), nil));
            struct tm *first = localtime(&at);
            NSString *said = tmWhole(first);
            const char *firstZone = first->tm_zone;
            struct tm mine;
            memset(&mine, 0, sizeof mine);
            localtime_r(&at, &mine);
            struct tm *again = localtime(&at);
            snprintf(name, sizeof name, "libc.locale.localtime:%s", zones[z]);
            DPReport(c, name, YES, nil,
                     DPJObject(@"tm", said, @"sameCell", DPJBool(first == again), @"sameName",
                               DPJBool(firstZone == again->tm_zone), @"rSameName", DPJBool(mine.tm_zone == firstZone),
                               nil));
            for (size_t i = 0; i < sizeof kMktimeAsks / sizeof kMktimeAsks[0]; i++) {
                struct tm t = asked(i);
                const time_t made = mktime(&t);
                snprintf(name, sizeof name, "libc.locale.mktime:%s,%s", zones[z], kMktimeAsks[i].label);
                DPReport(c, name, YES, nil, DPJObject(@"t", DPJInt(made), @"tm", tmWhole(&t), nil));
            }
        }
        setenv("TZ", "GMT", 1);
        tzset();
        DPReport(c, "libc.locale.gmtime", YES, nil, DPJObject(@"tm", tmWhole(gmtime(&at)), nil));
        for (size_t i = 0; i < sizeof kMktimeAsks / sizeof kMktimeAsks[0]; i++) {
            struct tm t = asked(i);
            const time_t made = timegm(&t);
            char name[128];
            snprintf(name, sizeof name, "libc.locale.timegm:%s", kMktimeAsks[i].label);
            DPReport(c, name, YES, nil, DPJObject(@"t", DPJInt(made), @"tm", tmWhole(&t), nil));
        }
    });
}

// The multibyte and wide conversions, and wcwidth, under "C" and UTF-8.
static NSString *wideConversions(void) {
    static const char text[] = "a\xc3\xa9\xe6\x97\xa5\xf0\x9f\x98\x80";
    wchar_t w[16];
    memset(w, 0xA5, sizeof w);
    errno = 0;
    const size_t n = mbstowcs(w, text, 16);
    const int e = errno;
    NSMutableArray *chars = [NSMutableArray array];
    for (size_t i = 0; n != (size_t)-1 && i < n && i < 16; i++) [chars addObject:DPJHex32((uint32_t)w[i])];
    static const wchar_t codes[] = {L'a', 0xe9, 0xff, 0x100, 0x65e5, 0x300, 0x1f600, 0x7f, 0xff5e};
    NSMutableArray *encoded = [NSMutableArray array], *widths = [NSMutableArray array];
    for (size_t i = 0; i < sizeof codes / sizeof codes[0]; i++) {
        char out[8];
        mbstate_t st;
        memset(&st, 0, sizeof st);
        errno = 0;
        const size_t k = wcrtomb(out, codes[i], &st);
        [encoded addObject:k == (size_t)-1 ? DPJArray(@[ DPJInt(-1), DPJInt(errno) ]) : jbytes(out, k)];
        [widths addObject:DPJInt(wcwidth(codes[i]))];
    }
    mbstate_t st;
    memset(&st, 0, sizeof st);
    wchar_t one = 0;
    const size_t partial = mbrtowc(&one, "\xe6\x97", 2, &st);
    return DPJObject(@"MB_CUR_MAX", DPJInt((long long)MB_CUR_MAX), @"mbstowcs", DPJArray(@[ DPJInt((long long)n), DPJInt(e) ]),
                     @"chars", DPJArray(chars), @"wcrtomb", DPJArray(encoded), @"wcwidth", DPJArray(widths),
                     @"mbrtowcPartial", DPJInt((long long)partial), nil);
}

// Each ctype function over 0x80 to 0xFF, a character a byte: 1 where it
// says yes. And toupper and tolower of the bytes they change.
static NSString *ctypes(void) {
    static const struct {
        const char *name;
        int (*fn)(int);
    } fns[] = {{"isalpha", isalpha}, {"isupper", isupper}, {"islower", islower}, {"isdigit", isdigit},
               {"isspace", isspace}, {"ispunct", ispunct}, {"isprint", isprint}, {"iscntrl", iscntrl},
               {"isgraph", isgraph}, {"isxdigit", isxdigit}, {"isalnum", isalnum}, {"isblank", isblank}};
    NSMutableArray *out = [NSMutableArray array];
    for (size_t f = 0; f < sizeof fns / sizeof fns[0]; f++) {
        char bits[129];
        for (int ch = 0x80; ch < 0x100; ch++) bits[ch - 0x80] = fns[f].fn(ch) ? '1' : '0';
        bits[128] = 0;
        [out addObject:[NSString stringWithFormat:@"%@:%@", DPJCStr(fns[f].name), DPJCStr(bits)]];
    }
    NSMutableArray *changed = [NSMutableArray array];
    for (int ch = 0x80; ch < 0x100; ch++) {
        if (toupper(ch) != ch) [changed addObject:DPJArray(@[ DPJInt(ch), @"\"upper\"", DPJInt(toupper(ch)) ])];
        if (tolower(ch) != ch) [changed addObject:DPJArray(@[ DPJInt(ch), @"\"lower\"", DPJInt(tolower(ch)) ])];
    }
    [out addObject:[NSString stringWithFormat:@"\"changedByCase\":%@", DPJArray(changed)]];
    [out addObject:[NSString stringWithFormat:@"\"EOF\":%@", DPJArray(@[ DPJInt(isalpha(EOF)), DPJInt(toupper(EOF)) ])]];
    return [NSString stringWithFormat:@"{%@}", [out componentsJoinedByString:@","]];
}

DP_CASE(libc_locale_characters, behaviour) {
    DPWithFixedConditions(^{
        DPReport(c, "libc.locale.wide:C", YES, nil, wideConversions());
        DPReport(c, "libc.locale.ctype:C", YES, nil, ctypes());
        static const char *const others[] = {"en_US.UTF-8", "de_DE.ISO8859-1"};
        for (size_t i = 0; i < sizeof others / sizeof others[0]; i++) {
            char wname[96], cname[96];
            snprintf(wname, sizeof wname, "libc.locale.wide:%s", others[i]);
            snprintf(cname, sizeof cname, "libc.locale.ctype:%s", others[i]);
            if (!setlocale(LC_ALL, others[i])) {
                DPSkip(c, wname, "setlocale refused it");
                DPSkip(c, cname, "setlocale refused it");
                continue;
            }
            DPReport(c, wname, YES, nil, wideConversions());
            DPReport(c, cname, YES, nil, ctypes());
            setlocale(LC_ALL, "C");
        }
    });
}

// iconv, which is libiconv's and not linked: loaded by its path and asked
// for by name. Which names iconv_open takes to and from UTF-8, and what a
// few characters whose mappings differ between Shift_JIS, CP932 and EUC-JP
// become in each.
typedef void *DPIconv;
DP_CASE(libc_locale_iconv, behaviour) {
    DPLoad("/usr/lib/libiconv.2.dylib");
    DPIconv (*iconvOpen)(const char *, const char *) = (DPIconv (*)(const char *, const char *))DPSym("iconv_open");
    size_t (*iconvConvert)(DPIconv, char **, size_t *, char **, size_t *) =
        (size_t (*)(DPIconv, char **, size_t *, char **, size_t *))DPSym("iconv");
    int (*iconvClose)(DPIconv) = (int (*)(DPIconv))DPSym("iconv_close");
    if (!iconvOpen || !iconvConvert || !iconvClose) {
        DPSkip(c, "libc.locale.iconv", "no iconv_open, iconv or iconv_close");
        return;
    }
    DPWithFixedConditions(^{
        static const char *const names[] = {"UTF-8",  "SHIFT_JIS", "SJIS",      "CP932",   "EUC-JP",     "ISO-2022-JP",
                                            "UTF-16", "UTF-16LE",  "UCS-2",     "UCS-4",   "WCHAR_T",    "ISO-8859-1",
                                            "LATIN1", "ASCII",     "MACINTOSH", "CP1252",  "GB2312",     "GBK",
                                            "BIG5",   "EUC-KR",    "UTF-7",     "char",    "",           "bogus",
                                            "SHIFT_JIS//TRANSLIT", "ASCII//IGNORE"};
        NSMutableArray *out = [NSMutableArray array];
        for (size_t i = 0; i < sizeof names / sizeof names[0]; i++) {
            errno = 0;
            DPIconv to = iconvOpen(names[i], "UTF-8");
            const int e = to == (DPIconv)-1 ? errno : 0;
            if (to != (DPIconv)-1) iconvClose(to);
            [out addObject:[NSString stringWithFormat:@"%@:%@", DPJCStr(names[i]),
                                                      DPJArray(@[ DPJBool(to != (DPIconv)-1), DPJInt(e) ])]];
        }
        DPReport(c, "libc.locale.iconv_open", YES, nil, [NSString stringWithFormat:@"{%@}", [out componentsJoinedByString:@","]]);

        // 日本, a wave dash, a fullwidth tilde, a circled one, a yen sign.
        static const char sample[] = "\xe6\x97\xa5\xe6\x9c\xac\xe3\x80\x9c\xef\xbd\x9e\xe2\x91\xa0\xc2\xa5";
        static const char *const targets[] = {"SHIFT_JIS", "CP932", "EUC-JP", "ISO-2022-JP", "UTF-16BE"};
        for (size_t i = 0; i < sizeof targets / sizeof targets[0]; i++) {
            char name[96];
            snprintf(name, sizeof name, "libc.locale.iconv:UTF-8,%s", targets[i]);
            DPIconv cd = iconvOpen(targets[i], "UTF-8");
            if (cd == (DPIconv)-1) {
                DPSkip(c, name, "iconv_open refused it");
                continue;
            }
            char in[sizeof sample];
            memcpy(in, sample, sizeof sample);
            char outBuf[64];
            memset(outBuf, 0xA5, sizeof outBuf);
            char *ip = in, *op = outBuf;
            size_t il = sizeof sample - 1, ol = sizeof outBuf;
            errno = 0;
            const size_t r = iconvConvert(cd, &ip, &il, &op, &ol);
            const int e = r == (size_t)-1 ? errno : 0;
            iconvClose(cd);
            DPReport(c, name, r != (size_t)-1, nil,
                     DPJObject(@"returned", DPJInt((long long)r), @"errno", DPJInt(e), @"inLeft", DPJUInt(il),
                               @"out", DPJStr(DPHex(outBuf, sizeof outBuf - ol)), nil));
        }
    });
}
