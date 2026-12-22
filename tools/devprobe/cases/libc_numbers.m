// Strings read as numbers, at their edges (O7): strtod, strtof, strtold and
// atof of denormals, overflow, hexadecimal, infinities and NaNs, and where
// each stops; strtol and its kin of overflow, bases and prefixes, and what
// errno says; and NSString's and NSScanner's numbers and
// CFStringGetDoubleValue of the same kind of string.
//
// libc's locale is "C" (DPWithFixedConditions). A floating-point result is
// said by its bits, with how far the parse went ("end", in bytes) and errno;
// strtod and strtof are asked under FPSCR as the process has it and with FZ
// and DN clear, since a parser that computes in floating point answers a
// denormal differently under flush-to-zero. A line is libc.<function>:<input>,
// or libc.numbers.<class>:<input> for Foundation's.

#import <Foundation/Foundation.h>
#include <errno.h>
#include <stdlib.h>
#include <string.h>

#import "devprobe.h"

#define DP_FZ (1u << 24)
#define DP_DN (1u << 25)

static NSString *jinput(const char *p) {
    NSMutableString *s = [NSMutableString string];
    for (const unsigned char *b = (const unsigned char *)p; *b; b++) {
        if (*b >= 0x20 && *b < 0x7F) [s appendFormat:@"%c", *b];
        else [s appendFormat:@"\\x%02x", *b];
    }
    return s;
}

// One floating-point parse under a mode: [bits, end, errno].
static NSString *parseDouble(const char *input, int single, uint32_t mode, BOOL fixMode) {
    const uint32_t saved = dp_fp_control();
    if (fixMode) dp_set_fp_control((saved & ~(DP_FZ | DP_DN | DP_FPSCR_FLAGS)) | mode);
    char *end = NULL;
    errno = 0;
    uint64_t bits = 0;
    if (single) {
        const float f = strtof(input, &end);
        uint32_t b;
        memcpy(&b, &f, sizeof b);
        bits = b;
    } else {
        const double d = strtod(input, &end);
        memcpy(&bits, &d, sizeof bits);
    }
    const int e = errno;
    dp_set_fp_control(saved);
    return DPJArray(@[ single ? DPJHex32((uint32_t)bits) : DPJHex64(bits), DPJInt(end ? end - input : -1), DPJInt(e) ]);
}

static void doubles(DPCase *c) {
    static const char *const inputs[] = {
        "0.1", "1e-310", "4.9e-324", "2.4703282292062327e-324", "2.4703282292062328e-324", "1e-400",
        "1e309", "1.7976931348623157e308", "1.7976931348623158e308", "1.7976931348623159e308",
        "2.2250738585072011e-308", "2.2250738585072014e-308", "0x1.8p1", "0x1p-1074", "0x1p-1075",
        "0X1P+3", "0x.8", "0x", "0xg", "inf", "-INFINITY", "infinity", "infx", "nan", "-nan", "nan(0x7)",
        "nan(123)", "nan(", "  +1.5x", ".5", "5.", "1,5", "1e", "1e+", "-", "", "   ", "+.e1",
        "9007199254740993", "9007199254740993.0000000001", "123456789012345678901234567890", "1e22", "1e23",
        "-0", "-0.0e0", "1.00000005960464478", "\xd9\xa3", "0.0000000000000000000000000000001e31",
    };
    for (size_t i = 0; i < sizeof inputs / sizeof inputs[0]; i++) {
        char name[160];
        snprintf(name, sizeof name, "libc.strtod:%s", jinput(inputs[i]).UTF8String);
        DPReport(c, name, YES, nil,
                 DPJObject(@"launch", parseDouble(inputs[i], 0, 0, NO), @"FZ0DN0", parseDouble(inputs[i], 0, 0, YES),
                           nil));
    }
    static const char *const singles[] = {
        "0.1", "1e-40", "1.4e-45", "1e-46", "7e-46", "7.1e-46", "1e39", "3.4028235e38", "3.40282356e38",
        "3.4028236e38", "1.00000005960464478", "1.17549435e-38", "1.1754942e-38", "0x1.fffffep127",
        "0x1.ffffffp127", "0x1p-149", "0x1p-150", "nan", "nan(0x7)", "-inf", "16777217", "16777219",
    };
    for (size_t i = 0; i < sizeof singles / sizeof singles[0]; i++) {
        char name[160];
        snprintf(name, sizeof name, "libc.strtof:%s", jinput(singles[i]).UTF8String);
        DPReport(c, name, YES, nil,
                 DPJObject(@"launch", parseDouble(singles[i], 1, 0, NO), @"FZ0DN0", parseDouble(singles[i], 1, 0, YES),
                           nil));
    }
    static const char *const others[] = {"0.1", "1e-310", "1e309", "nan(0x7)", "  12abc"};
    for (size_t i = 0; i < sizeof others / sizeof others[0]; i++) {
        char *end = NULL;
        errno = 0;
        const long double ld = strtold(others[i], &end);
        const int e = errno;
        const double d = (double)ld;
        uint64_t bits;
        memcpy(&bits, &d, sizeof bits);
        errno = 0;
        const double a = atof(others[i]);
        const int ea = errno;
        uint64_t abits;
        memcpy(&abits, &a, sizeof abits);
        char name[96];
        snprintf(name, sizeof name, "libc.strtold,atof:%s", others[i]);
        DPReport(c, name, YES, nil,
                 DPJObject(@"sizeofLongDouble", DPJUInt(sizeof ld), @"strtold",
                           DPJArray(@[ DPJHex64(bits), DPJInt(end ? end - others[i] : -1), DPJInt(e) ]), @"atof",
                           DPJArray(@[ DPJHex64(abits), DPJInt(ea) ]), nil));
    }
}

static void integers(DPCase *c) {
    static const struct {
        const char *input;
        int base;
    } rows[] = {
        {"2147483647", 10}, {"2147483648", 10}, {"-2147483648", 10}, {"-2147483649", 10}, {"0x10", 0},
        {"010", 0},         {"08", 0},          {"0x", 16},          {"0x", 0},           {"  -0x1f", 16},
        {"zz", 36},         {"12", 1},          {"12", 37},          {"", 10},            {"  +", 10},
        {"9999999999999999999999", 10},        {"-1", 10},          {"4294967295", 10},  {"4294967296", 10},
        {"-4294967296", 10}, {"9223372036854775807", 10}, {"9223372036854775808", 10},
        {"-9223372036854775809", 10}, {"18446744073709551615", 10}, {"18446744073709551616", 10},
        {"0b101", 0},       {"1_000", 10},      {"\xef\xbc\x91", 10},
    };
    for (size_t i = 0; i < sizeof rows / sizeof rows[0]; i++) {
        const char *s = rows[i].input;
        const int base = rows[i].base;
        char *e1 = NULL, *e2 = NULL, *e3 = NULL, *e4 = NULL;
        errno = 0;
        const long l = strtol(s, &e1, base);
        const int x1 = errno;
        errno = 0;
        const unsigned long ul = strtoul(s, &e2, base);
        const int x2 = errno;
        errno = 0;
        const long long ll = strtoll(s, &e3, base);
        const int x3 = errno;
        errno = 0;
        const unsigned long long ull = strtoull(s, &e4, base);
        const int x4 = errno;
        char name[128];
        snprintf(name, sizeof name, "libc.strtol:%s,%d", jinput(s).UTF8String, base);
        DPReport(c, name, YES, nil,
                 DPJObject(@"strtol", DPJArray(@[ DPJInt(l), DPJInt(e1 ? e1 - s : -1), DPJInt(x1) ]),
                           @"strtoul", DPJArray(@[ DPJUInt(ul), DPJInt(e2 ? e2 - s : -1), DPJInt(x2) ]),
                           @"strtoll", DPJArray(@[ DPJInt(ll), DPJInt(e3 ? e3 - s : -1), DPJInt(x3) ]),
                           @"strtoull", DPJArray(@[ DPJUInt(ull), DPJInt(e4 ? e4 - s : -1), DPJInt(x4) ]), nil));
    }
    static const char *const atois[] = {"2147483648", "-2147483649", "99999999999", " 12abc", "-", "0x10", "+-1"};
    for (size_t i = 0; i < sizeof atois / sizeof atois[0]; i++) {
        char name[96];
        snprintf(name, sizeof name, "libc.atoi:%s", atois[i]);
        DPReport(c, name, YES, nil,
                 DPJObject(@"atoi", DPJInt(atoi(atois[i])), @"atol", DPJInt(atol(atois[i])), @"atoll",
                           DPJInt(atoll(atois[i])), nil));
    }
}

DP_CASE(libc_numbers, behaviour) {
    DPWithFixedConditions(^{
        if (DPStep(c, "libc.numbers.floating")) doubles(c);
        if (DPStep(c, "libc.numbers.integers")) integers(c);
    });
}

// ------------------------------------------------------------------ Foundation's numbers

static NSString *floatBits(float f) {
    uint32_t b;
    memcpy(&b, &f, sizeof b);
    return DPJHex32(b);
}

static NSString *doubleBits(double d) {
    uint64_t b;
    memcpy(&b, &d, sizeof b);
    return DPJHex64(b);
}

DP_CASE(libc_numbers_foundation, behaviour) {
    NSArray *inputs = @[
        @"2147483648", @"-2147483649", @" 12abc", @"1e500", @"-1e500", @"0x10", @"YES", @"y", @"T", @"true", @"  -0",
        @"1.5e-45", @"9223372036854775808", @"abc", @"", @"+5", @"٣", @"１２", @"1,5", @"nan", @"inf",
        @"0.1", @"1e-310", @" \t\n7", @"--1", @"N", @"Yes", @"1e39",
    ];
    for (NSString *s in inputs) {
        char name[128];
        snprintf(name, sizeof name, "libc.numbers.NSString:%s", jinput(s.UTF8String).UTF8String);
        DPReport(c, name, YES, nil,
                 DPJObject(@"intValue", DPJInt(s.intValue), @"integerValue", DPJInt(s.integerValue),
                           @"longLongValue", DPJInt(s.longLongValue), @"floatValue", floatBits(s.floatValue),
                           @"doubleValue", doubleBits(s.doubleValue), @"boolValue", DPJBool(s.boolValue),
                           @"CFStringGetIntValue", DPJInt(CFStringGetIntValue((__bridge CFStringRef)s)),
                           @"CFStringGetDoubleValue", doubleBits(CFStringGetDoubleValue((__bridge CFStringRef)s)),
                           nil));
    }
    // NSScanner past the edge of each type: what it says it found, what it
    // stored and where it stopped.
    static NSString *const scans[] = {@"2147483648", @"-2147483649", @"9223372036854775808", @"0xFFFFFFFFF",
                                      @"1e500", @"1e39", @"-0", @"0x1p3", @" 12abc"};
    for (size_t i = 0; i < sizeof scans / sizeof scans[0]; i++) {
        NSString *s = scans[i];
        int iv = 0x5a5a5a5a;
        NSInteger nv = 0x5a5a5a5a;
        long long llv = 0x5a5a5a5a5a5a5a5aLL;
        unsigned hv = 0x5a5a5a5a;
        float fv = 0;
        double dv = 0;
        NSScanner *a = [NSScanner scannerWithString:s], *b = [NSScanner scannerWithString:s],
                  *d = [NSScanner scannerWithString:s], *h = [NSScanner scannerWithString:s],
                  *f = [NSScanner scannerWithString:s], *g = [NSScanner scannerWithString:s];
        const BOOL ai = [a scanInt:&iv], bi = [b scanInteger:&nv], di = [d scanLongLong:&llv],
                   hi = [h scanHexInt:&hv], fi = [f scanFloat:&fv], gi = [g scanDouble:&dv];
        char name[96];
        snprintf(name, sizeof name, "libc.numbers.NSScanner:%s", s.UTF8String);
        DPReport(c, name, YES, nil,
                 DPJObject(@"scanInt", DPJArray(@[ DPJBool(ai), DPJInt(iv), DPJUInt(a.scanLocation) ]),
                           @"scanInteger", DPJArray(@[ DPJBool(bi), DPJInt(nv), DPJUInt(b.scanLocation) ]),
                           @"scanLongLong", DPJArray(@[ DPJBool(di), DPJInt(llv), DPJUInt(d.scanLocation) ]),
                           @"scanHexInt", DPJArray(@[ DPJBool(hi), DPJUInt(hv), DPJUInt(h.scanLocation) ]),
                           @"scanFloat", DPJArray(@[ DPJBool(fi), floatBits(fv), DPJUInt(f.scanLocation) ]),
                           @"scanDouble", DPJArray(@[ DPJBool(gi), doubleBits(dv), DPJUInt(g.scanLocation) ]), nil));
    }
}
