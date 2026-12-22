// printf's and scanf's conversions as libc answers them (O2): the length
// modifiers that narrow (%hhd of 300 is 44), positional arguments (%2$s),
// %n and what width it writes, %a, %e and %g and their rounding, how an
// infinity and a NaN are spelt, flags, widths and precisions, the wide
// conversions (%ls, %lc, %C, %S), and what scanf stores, how wide, and
// what it returns.
//
// Everything runs under libc's "C" locale and GMT (DPWithFixedConditions);
// the wide conversions also under en_US.UTF-8, set for LC_CTYPE alone and
// put back. A double is given by its bits, so that nothing is computed to
// make it. A line is libc.printf:<format>|<arguments> or
// libc.scanf:<format>|<input>; its value has what the call returned and
// what it wrote, each byte past printable ASCII as \u00NN of the byte. A
// scanf line's bytes are the fence its one value was written into. Each
// group is a step, and a call that may fault in an emulator (%s of NULL,
// %n) a step of its own.

#import <Foundation/Foundation.h>
#include <float.h>
#include <locale.h>
#include <math.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <wchar.h>

#import "devprobe.h"

// What is measured is what the formats do, not whether they are well typed.
#pragma clang diagnostic ignored "-Wformat"
#pragma clang diagnostic ignored "-Wformat-extra-args"
#pragma clang diagnostic ignored "-Wformat-invalid-specifier"
#pragma clang diagnostic ignored "-Wformat-zero-length"
#pragma clang diagnostic ignored "-Wformat-security"

// Bytes as a JSON string, each one past printable ASCII as \u00NN of the
// byte itself: a NUL inside the output, or UTF-8, said exactly.
static NSString *jbytes(const char *p, size_t n) {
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

static double bitsDouble(uint64_t b) {
    double d;
    memcpy(&d, &b, sizeof d);
    return d;
}

static float bitsFloat(uint32_t b) {
    float f;
    memcpy(&f, &b, sizeof f);
    return f;
}

// One snprintf: what it returned, and the buffer up to what it says it
// wrote (or the end of the buffer).
static void printfLine(DPCase *c, const char *format, const char *args, int ret, const char *buf, size_t size) {
    char name[160];
    snprintf(name, sizeof name, "libc.printf:%s|%s", format, args);
    const size_t shown = ret < 0 ? 0 : (size_t)ret < size ? (size_t)ret : size - 1;
    DPReport(c, name, ret >= 0, nil,
             DPJObject(@"returned", DPJInt(ret), @"out", jbytes(buf, shown),
                       @"terminated", DPJBool(buf[shown] == 0), nil));
}

#define P(format_, ...)                                                                         \
    do {                                                                                        \
        char buf_[128];                                                                         \
        memset(buf_, 0xA5, sizeof buf_);                                                        \
        const int r_ = snprintf(buf_, sizeof buf_, format_, __VA_ARGS__);                       \
        printfLine(c, format_, #__VA_ARGS__, r_, buf_, sizeof buf_);                            \
    } while (0)

// The same into a buffer of `size_` bytes: what a truncated call returns
// and leaves.
#define PN(size_, format_, ...)                                                                 \
    do {                                                                                        \
        char buf_[64];                                                                          \
        memset(buf_, 0xA5, sizeof buf_);                                                        \
        const int r_ = snprintf(buf_, size_, format_, __VA_ARGS__);                             \
        char name_[160];                                                                        \
        snprintf(name_, sizeof name_, "libc.printf.size%d:%s|%s", (int)(size_), format_, #__VA_ARGS__); \
        DPReport(c, name_, YES, nil,                                                            \
                 DPJObject(@"returned", DPJInt(r_), @"buffer", jbytes(buf_, 12), nil));         \
    } while (0)

static void printfIntegers(DPCase *c) {
    P("%hhd", 300);
    P("%hhd", -1);
    P("%hhd", 128);
    P("%hhu", 300);
    P("%hhu", -1);
    P("%hhx", 0x1ff);
    P("%hd", 70000);
    P("%hd", 32768);
    P("%hu", -1);
    P("%hx", 0x12345);
    P("%d", -2147483647 - 1);
    P("%u", -1);
    P("%x", -1);
    P("%o", 8);
    P("%ld", 2147483647L);
    P("%lu", 4294967295UL);
    P("%lld", -9223372036854775807LL - 1);
    P("%llu", 18446744073709551615ULL);
    P("%llx", 0x123456789abcdefULL);
    P("%qd", 5000000000LL);
    P("%jd", (intmax_t)-5000000000LL);
    P("%ju", (uintmax_t)5000000000ULL);
    P("%zd", (ssize_t)-5);
    P("%zu", (size_t)4294967295U);
    P("%td", (ptrdiff_t)-7);
    // A 64-bit argument after a 32-bit one: where the second word is taken
    // from (armv7 aligns it to 8 in registers and on the stack).
    P("%d %lld %d", 1, 0x200000003LL, 4);
    P("%d %d %d %d %lld", 1, 2, 3, 4, 0x500000006LL);
}

static void printfFlags(DPCase *c) {
    P("%#x", 0);
    P("%#x", 255);
    P("%#X", 255);
    P("%#o", 8);
    P("%#o", 0);
    P("%+d", 5);
    P("%+d", -5);
    P("% d", 5);
    P("% +d", 5);
    P("[%-5d]", 42);
    P("[%05d]", -42);
    P("[%-05d]", 42);
    P("[%5.3d]", 7);
    P("[%.0d]", 0);
    P("[%+.0d]", 0);
    P("[%#.0x]", 0);
    P("[%'d]", 1234567);
    P("[%*d]", 6, 42);
    P("[%*d]", -6, 42);
    P("[%.*d]", 4, 42);
    P("[%.*d]", -4, 42);
    P("[%*.*f]", 9, 3, bitsDouble(0x400921fb54442d18ULL));
    P("[%5s]", "ab");
    P("[%-5s]", "ab");
    P("[%.3s]", "abcdef");
    P("[%5.2s]", "abcdef");
    P("[%.0s]", "abc");
    P("[%c]", 'A');
    P("[%5c]", 'A');
    P("[%c]", 0);
    P("[%c]", 0x1e9);
    P("[%%]", 0);
    P("[%5%]", 0);
    P("[%p]", (void *)0);
    P("[%p]", (void *)0x1234);
    P("[%20p]", (void *)0x1234);
    P("[%y]", 1);
    P("[%k]", 1);
    P("[%", 1);
    P("[%hhs]", "ab");
    P("[%lls]", "ab");
}

static void printfPositional(DPCase *c) {
    P("%2$s %1$d", 42, "x");
    P("%1$d %1$d %2$d", 7, 8);
    P("%3$d %1$d %2$d", 1, 2, 3);
    P("%2$*1$d|", 6, 42);
    P("%1$.*2$f|", bitsDouble(0x3ff8000000000000ULL), 3);
    P("%2$lld %1$d", 1, 0x200000003LL);
    P("%2$f %1$d", 1, bitsDouble(0x3ff8000000000000ULL));
}

static void printfFloats(DPCase *c) {
    static const struct {
        const char *what;
        uint64_t bits;
    } values[] = {
        {"1", 0x3ff0000000000000ULL},          {"0.1", 0x3fb999999999999aULL},
        {"-0", 0x8000000000000000ULL},         {"0.5", 0x3fe0000000000000ULL},
        {"1.5", 0x3ff8000000000000ULL},        {"2.5", 0x4004000000000000ULL},
        {"0.125", 0x3fc0000000000000ULL},      {"1e22", 0x444b1ae4d6e2ef50ULL},
        {"123456789", 0x419d6f3454000000ULL},  {"1e-5", 0x3ee4f8b588e368f1ULL},
        {"DBL_MAX", 0x7fefffffffffffffULL},    {"DBL_MIN", 0x0010000000000000ULL},
        {"denormMax", 0x000fffffffffffffULL},  {"denormMin", 0x0000000000000001ULL},
        {"inf", 0x7ff0000000000000ULL},        {"-inf", 0xfff0000000000000ULL},
        {"nan", 0x7ff8000000000000ULL},        {"-nan", 0xfff8000000000000ULL},
        {"nan:payload", 0x7ff8000000000123ULL}, {"snan", 0x7ff0000000000001ULL},
        {"pi", 0x400921fb54442d18ULL},         {"1/3", 0x3fd5555555555555ULL},
        {"0.3", 0x3fd3333333333333ULL},        {"999999.5", 0x412e847f00000000ULL},
    };
    static const char *const formats[] = {
        "%f", "%F", "%e", "%E", "%g", "%G", "%a", "%A", "%.0f", "%.0e", "%.2f", "%.17g", "%.3a",
        "%#.0f", "%#g", "%+.3e", "%010.2f", "%-+12.4g|", "%.40f", "%Lf",
    };
    // A line a value, libc.printf.double:<value>: each format's output, or
    // [returned, output] where it returned something else than the
    // output's length.
    for (size_t v = 0; v < sizeof values / sizeof values[0]; v++) {
        const double d = bitsDouble(values[v].bits);
        NSMutableArray *pairs = [NSMutableArray array];
        BOOL ok = YES;
        for (size_t f = 0; f < sizeof formats / sizeof formats[0]; f++) {
            char buf[128];
            memset(buf, 0xA5, sizeof buf);
            int r;
            if (strcmp(formats[f], "%Lf") == 0) r = snprintf(buf, sizeof buf, "%Lf", (long double)d);
            else r = snprintf(buf, sizeof buf, formats[f], d);
            const size_t shown = r < 0 ? 0 : (size_t)r < sizeof buf ? (size_t)r : sizeof buf - 1;
            NSString *out = jbytes(buf, shown);
            if (r < 0 || (size_t)r != strlen(buf)) {
                out = DPJArray(@[ DPJInt(r), out ]);
                ok = NO;
            }
            [pairs addObject:[NSString stringWithFormat:@"%@:%@", DPJCStr(formats[f]), out]];
        }
        char name[96];
        snprintf(name, sizeof name, "libc.printf.double:%s", values[v].what);
        DPReport(c, name, ok, DPHex(&values[v].bits, 8),
                 [NSString stringWithFormat:@"{%@}", [pairs componentsJoinedByString:@","]]);
    }
    // A float, which a variadic call widens to a double.
    P("%.9g", bitsFloat(0x3dcccccd));
    P("%a", bitsFloat(0x00000001));
    // The edges of %g: where it turns to an exponent.
    P("%g", bitsDouble(0x3f1a36e2eb1c432dULL));
    P("%g", bitsDouble(0x412e848000000000ULL));
    P("%g", bitsDouble(0x40f86a0000000000ULL));
    P("%.3g", bitsDouble(0x408f3c0000000000ULL));
    P("%.3g", bitsDouble(0x408f400000000000ULL));
    P("%.1f", bitsDouble(0x3fa999999999999aULL));
    P("%.1f", bitsDouble(0x3fb999999999999aULL));
    P("%.2f", bitsDouble(0x3f847ae147ae147bULL));
    P("%.2e", bitsDouble(0x40c81c8000000000ULL));
}

// The wide conversions, under "C" and then with LC_CTYPE en_US.UTF-8.
static void printfWide(DPCase *c, const char *ctype) {
    const char *before = setlocale(LC_CTYPE, NULL);
    char *saved = strdup(before ? before : "C");
    const char *set = setlocale(LC_CTYPE, ctype);
    char tag[32];
    snprintf(tag, sizeof tag, "%s", set ? ctype : "unset");
    static const wchar_t ascii[] = L"abc";
    static const wchar_t beyond[] = {0xe9, 0x65e5, 0x1f600, 0};
    struct {
        const char *format;
        const char *args;
        int kind;  // 0 a wide string, 1 a wide character
        const void *arg;
        wint_t ch;
    } rows[] = {
        {"[%ls]", "L\"abc\"", 0, ascii, 0},
        {"[%S]", "L\"abc\"", 0, ascii, 0},
        {"[%ls]", "{0xe9,0x65e5,0x1f600}", 0, beyond, 0},
        {"[%S]", "{0xe9,0x65e5,0x1f600}", 0, beyond, 0},
        {"[%.2ls]", "{0xe9,0x65e5,0x1f600}", 0, beyond, 0},
        {"[%5ls]", "L\"abc\"", 0, ascii, 0},
        {"[%lc]", "'x'", 1, NULL, 'x'},
        {"[%C]", "'x'", 1, NULL, 'x'},
        {"[%lc]", "0xe9", 1, NULL, 0xe9},
        {"[%C]", "0x65e5", 1, NULL, 0x65e5},
        {"[%lc]", "0", 1, NULL, 0},
    };
    for (size_t i = 0; i < sizeof rows / sizeof rows[0]; i++) {
        char args[96];
        snprintf(args, sizeof args, "%s;LC_CTYPE=%s", rows[i].args, tag);
        char step[160];
        snprintf(step, sizeof step, "libc.printf:%s|%s", rows[i].format, args);
        if (!DPStep(c, step)) continue;
        char buf[64];
        memset(buf, 0xA5, sizeof buf);
        const int r = rows[i].kind == 0 ? snprintf(buf, sizeof buf, rows[i].format, rows[i].arg)
                                        : snprintf(buf, sizeof buf, rows[i].format, rows[i].ch);
        printfLine(c, rows[i].format, args, r, buf, sizeof buf);
    }
    setlocale(LC_CTYPE, saved);
    free(saved);
}

// What %n writes, by its length modifier, into a fence; and %s of NULL.
static void printfCount(DPCase *c) {
    static const struct {
        const char *format;
        size_t width;
    } rows[] = {{"abc%hhn", 1}, {"abc%hn", 2}, {"abc%n", 4}, {"abc%ln", 4}, {"abc%lln", 8}, {"abc%jn", 8},
                {"abc%zn", 4}, {"abc%qn", 8}};
    for (size_t i = 0; i < sizeof rows / sizeof rows[0]; i++) {
        char name[64];
        snprintf(name, sizeof name, "libc.printf:%s|&fence", rows[i].format);
        if (!DPStep(c, name)) continue;
        DPFence f;
        void *slot = DPFenceArm(&f);
        char buf[32];
        const int r = snprintf(buf, sizeof buf, rows[i].format, slot);
        DPReport(c, name, r == 3, DPFenceHex(&f, rows[i].width),
                 DPJObject(@"returned", DPJInt(r), @"out", jbytes(buf, r > 0 && r < 32 ? (size_t)r : 0), nil));
    }
    if (DPStep(c, "libc.printf:[%s]|NULL")) P("[%s]", (char *)NULL);
    if (DPStep(c, "libc.printf:[%.3s]|NULL")) P("[%.3s]", (char *)NULL);
    if (DPStep(c, "libc.printf:[%ls]|NULL")) P("[%ls]", (wchar_t *)NULL);
}

// The others of the family: snprintf with no buffer and with one too
// small, vsnprintf, asprintf and sprintf.
static int viaV(char *buf, size_t size, const char *format, ...) {
    va_list ap;
    va_start(ap, format);
    const int r = vsnprintf(buf, size, format, ap);
    va_end(ap);
    return r;
}

static void printfFamily(DPCase *c) {
    const int none = snprintf(NULL, 0, "%d-%s", 12345, "abc");
    DPReport(c, "libc.printf.snprintf:NULL,0|%d-%s", none == 9, nil, DPJObject(@"returned", DPJInt(none), nil));
    PN(1, "%d", 123456789);
    PN(5, "%d", 123456789);
    PN(9, "%d", 123456789);
    PN(10, "%d", 123456789);
    PN(4, "%s", "\xc3\xa9\xc3\xa9");
    PN(0, "%d", 5);
    char vbuf[32];
    memset(vbuf, 0xA5, sizeof vbuf);
    const int v = viaV(vbuf, sizeof vbuf, "%d %s %.2f %lld", -3, "x", bitsDouble(0x3ff8000000000000ULL), 1LL << 40);
    DPReport(c, "libc.printf.vsnprintf:%d %s %.2f %lld", v >= 0, nil,
             DPJObject(@"returned", DPJInt(v), @"out", jbytes(vbuf, v > 0 && v < 32 ? (size_t)v : 0), nil));
    char *a = NULL;
    const int ar = asprintf(&a, "%s-%05d-%x", "abc", 42, 0xbeef);
    DPReport(c, "libc.printf.asprintf:%s-%05d-%x", ar >= 0 && a, nil,
             DPJObject(@"returned", DPJInt(ar), @"out", a ? jbytes(a, strlen(a)) : @"null", nil));
    free(a);
    char sbuf[32];
    memset(sbuf, 0xA5, sizeof sbuf);
    // In parentheses: sprintf itself, not the __sprintf_chk the fortified
    // header makes of it.
    const int sr = (sprintf)(sbuf, "%3d|%-3d|", 1, 2);
    DPReport(c, "libc.printf.sprintf:%3d|%-3d|", sr >= 0, nil,
             DPJObject(@"returned", DPJInt(sr), @"out", jbytes(sbuf, sr > 0 && sr < 32 ? (size_t)sr : 0),
                       @"after", jbytes(sbuf + (sr > 0 && sr < 31 ? sr : 0), 2), nil));
}

DP_CASE(libc_printf, behaviour) {
    DPWithFixedConditions(^{
        if (DPStep(c, "libc.printf.integers")) printfIntegers(c);
        if (DPStep(c, "libc.printf.flags")) printfFlags(c);
        if (DPStep(c, "libc.printf.positional")) printfPositional(c);
        if (DPStep(c, "libc.printf.floats")) printfFloats(c);
        printfWide(c, "C");
        printfWide(c, "en_US.UTF-8");
        printfCount(c);
        if (DPStep(c, "libc.printf.family")) printfFamily(c);
    });
}

// ------------------------------------------------------------------ scanf

// One sscanf of one value into a fence `width` bytes wide, with %n after
// it into a second slot: what it returned, what it stored and where the
// scan stopped.
static void scanLine(DPCase *c, const char *format, const char *input, size_t width) {
    char name[160];
    snprintf(name, sizeof name, "libc.scanf:%s|%s", format, input);
    DPFence f;
    void *slot = DPFenceArm(&f);
    int consumed = -1;
    char withCount[64];
    snprintf(withCount, sizeof withCount, "%s%%n", format);
    const int r = sscanf(input, withCount, slot, &consumed);
    DPReport(c, name, r == 1, DPFenceHex(&f, width),
             DPJObject(@"returned", DPJInt(r), @"consumed", DPJInt(consumed), nil));
}

static void scanNumbers(DPCase *c) {
    static const struct {
        const char *format;
        const char *input;
        size_t width;
    } rows[] = {
        {"%hhd", "300", 1},
        {"%hhd", "-1", 1},
        {"%hhu", "256", 1},
        {"%hd", "70000", 2},
        {"%hd", "-32769", 2},
        {"%hu", "-1", 2},
        {"%d", "2147483648", 4},
        {"%d", "-2147483649", 4},
        {"%d", "99999999999", 4},
        {"%u", "-1", 4},
        {"%u", "4294967296", 4},
        {"%ld", "2147483648", 4},
        {"%lld", "9223372036854775808", 8},
        {"%lld", "-9223372036854775809", 8},
        {"%llu", "18446744073709551616", 8},
        {"%qd", "5000000000", 8},
        {"%jd", "-5000000000", 8},
        {"%zd", "-5", 4},
        {"%i", "0x10", 4},
        {"%i", "010", 4},
        {"%i", "08", 4},
        {"%i", "-0x8000000", 4},
        {"%x", "0xff", 4},
        {"%x", "ffffffff1", 4},
        {"%o", "777", 4},
        {"%o", "8", 4},
        {"%d", "  +12abc", 4},
        {"%d", "- 1", 4},
        {"%3d", "12345", 4},
        {"%p", "0x1234", 4},
        {"%p", "1234", 4},
        {"%f", "0.1", 4},
        {"%f", "1.00000005960464478", 4},
        {"%f", "3.4028236e38", 4},
        {"%f", "1e39", 4},
        {"%f", "1e-40", 4},
        {"%f", "1e-46", 4},
        {"%lf", "0.1", 8},
        {"%lf", "1e-310", 8},
        {"%lf", "1e309", 8},
        {"%lf", "inf", 8},
        {"%lf", "-INFINITY", 8},
        {"%lf", "nan", 8},
        {"%lf", "nan(0x7)", 8},
        {"%lf", "0x1p3", 8},
        {"%lf", "0x1.8p1", 8},
        {"%lf", ".5", 8},
        {"%lf", "5.", 8},
        {"%lf", "1,5", 8},
        {"%lf", "1e", 8},
        {"%lf", "1e+", 8},
        {"%lf", "-", 8},
        {"%Lf", "0.1", 8},
        {"%e", "2.5e-1", 4},
        {"%g", "1E2", 4},
        {"%a", "0x1p-2", 4},
        {"%4lf", "1.2345", 8},
    };
    for (size_t i = 0; i < sizeof rows / sizeof rows[0]; i++) scanLine(c, rows[i].format, rows[i].input, rows[i].width);
}

static void scanStrings(DPCase *c) {
    static const struct {
        const char *format;
        const char *input;
        size_t width;
    } rows[] = {
        {"%[^,]", "abc,def", 8},
        {"%[a-c]", "abcdef", 8},
        {"%[]a]", "]a]b", 8},
        {"%[^]]", "ab]c", 8},
        {"%5s", "abcdefgh", 8},
        {"%s", "  ab cd", 8},
        {"%3c", "abcdef", 8},
        {"%c", " x", 4},
        {" %c", " x", 4},
        {"%ls", "abc", 16},
        {"%lc", "x", 4},
        {"%*d %d", "1 2", 4},
        {"%d%%", "5%", 4},
        {"%d,", "5 ,", 4},
        {"%d ,", "5 ,", 4},
    };
    for (size_t i = 0; i < sizeof rows / sizeof rows[0]; i++) scanLine(c, rows[i].format, rows[i].input, rows[i].width);

    // Nothing to read: EOF, and a mismatch before the first conversion.
    int x = 0x5a5a5a5a;
    const int empty = sscanf("", "%d", &x);
    const int spaces = sscanf("   ", "%d", &x);
    const int letters = sscanf("abc", "%d", &x);
    const int literal = sscanf("abc", "abd%d", &x);
    DPReport(c, "libc.scanf.returns:%d|\"\",\"   \",\"abc\";abd%d|abc", YES, nil,
             DPJObject(@"empty", DPJInt(empty), @"spaces", DPJInt(spaces), @"letters", DPJInt(letters),
                       @"literal", DPJInt(literal), @"untouched", DPJBool(x == 0x5a5a5a5a), nil));

    // Two values and %n, with the counts' own widths.
    DPFence f;
    unsigned char *slot = DPFenceArm(&f);
    int a = 0, b = 0;
    const int two = sscanf("12 34 tail", "%d %d%hhn", &a, &b, slot);
    DPReport(c, "libc.scanf:%d %d%hhn|12 34 tail", two == 2, DPFenceHex(&f, 1),
             DPJObject(@"returned", DPJInt(two), @"a", DPJInt(a), @"b", DPJInt(b), nil));
    slot = DPFenceArm(&f);
    const int big = sscanf("12 34", "%d %*d%lln", &a, slot);
    DPReport(c, "libc.scanf:%d %*d%lln|12 34", big == 1, DPFenceHex(&f, 8),
             DPJObject(@"returned", DPJInt(big), @"a", DPJInt(a), nil));
}

DP_CASE(libc_scanf, behaviour) {
    DPWithFixedConditions(^{
        if (DPStep(c, "libc.scanf.numbers")) scanNumbers(c);
        if (DPStep(c, "libc.scanf.strings")) scanStrings(c);
    });
}
