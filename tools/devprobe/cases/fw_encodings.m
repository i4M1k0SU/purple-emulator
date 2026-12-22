// Japanese text encodings (behaviour): what CoreFoundation decodes each
// double-byte code of Shift_JIS (Apple's, CP932's and JIS X 0213's), EUC-JP
// and ISO-2022-JP to, and whether the character encodes back to the same
// bytes; the characters whose tables are known to differ, both ways; and
// libiconv's names and conversions. A game of the era kept its lines and its
// data in Shift_JIS, and a table that differs is a character garbled or lost.
//
// A sweep says, for each lead byte, the decoding of every trail byte in
// order: the UTF-16 units in hex ("3000", "d840+dc0b"), "-" where the code
// does not decode, and "~" with the bytes it encodes back to where they are
// not the code's own. A sweep is cut into turns of the main queue, a lead
// byte a turn, and its line is DPReportLarge's. Lines fw.encodings.<what>.

#include <errno.h>

#import "fw_common.h"

// The decoding of `n` bytes, as a token.
static void token(char *out, size_t size, const uint8_t *bytes, CFIndex n, CFStringEncoding enc,
                  const uint8_t *own, CFIndex ownLength, unsigned *undecodable, unsigned *changed) {
    CFStringRef s = CFStringCreateWithBytes(NULL, bytes, n, enc, false);
    if (!s) {
        snprintf(out, size, "-");
        (*undecodable)++;
        return;
    }
    size_t at = 0;
    const CFIndex len = CFStringGetLength(s);
    for (CFIndex i = 0; i < len && at + 6 < size; i++)
        at += (size_t)snprintf(out + at, size - at, "%s%04x", i ? "+" : "", CFStringGetCharacterAtIndex(s, i));
    if (len == 0) at += (size_t)snprintf(out + at, size - at, "empty");
    CFDataRef back = CFStringCreateExternalRepresentation(NULL, s, enc, 0);
    const BOOL same = back && CFDataGetLength(back) == ownLength && memcmp(CFDataGetBytePtr(back), own, (size_t)ownLength) == 0;
    if (!same) {
        (*changed)++;
        at += (size_t)snprintf(out + at, size - at, "~");
        if (back)
            for (CFIndex i = 0; i < CFDataGetLength(back) && at + 3 < size; i++)
                at += (size_t)snprintf(out + at, size - at, "%02x", CFDataGetBytePtr(back)[i]);
        else at += (size_t)snprintf(out + at, size - at, "none");
    }
    if (back) CFRelease(back);
    CFRelease(s);
}

typedef enum { DPSweepShiftJIS, DPSweepEUC, DPSweepEUC3, DPSweepISO2022 } DPSweepKind;

// One encoding's double-byte codes, a lead byte a turn.
static void sweep(DPCase *c, const char *name, CFStringEncoding enc, DPSweepKind kind) {
    NSMutableArray *leads = [NSMutableArray array];
    if (kind == DPSweepShiftJIS) {
        for (int l = 0x81; l <= 0x9F; l++) [leads addObject:@(l)];
        for (int l = 0xE0; l <= 0xFC; l++) [leads addObject:@(l)];
    } else if (kind == DPSweepEUC) {
        [leads addObject:@0x8E];
        for (int l = 0xA1; l <= 0xFE; l++) [leads addObject:@(l)];
    } else if (kind == DPSweepEUC3) {
        // JIS X 0212 behind 0x8F: its row 2 (symbols) and row 16 (the first
        // of its kanji).
        [leads addObject:@0xA2];
        [leads addObject:@0xB0];
    } else {
        for (int l = 0x21; l <= 0x7E; l++) [leads addObject:@(l)];
    }
    NSMutableArray *rows = [NSMutableArray array];
    __block unsigned undecodable = 0, changed = 0;
    NSString *lineName = [NSString stringWithUTF8String:name];
    DPChunks(c, leads.count, 1, ^(NSUInteger i) {
        const int lead = [leads[i] intValue];
        int from, to;
        if (kind == DPSweepShiftJIS) from = 0x40, to = 0xFC;
        else if (kind == DPSweepEUC || kind == DPSweepEUC3) from = 0xA1, to = 0xFE;
        else from = 0x21, to = 0x7E;
        NSMutableString *row = [NSMutableString string];
        for (int t = from; t <= to; t++) {
            if (kind == DPSweepShiftJIS && t == 0x7F) continue;
            uint8_t b[8];
            CFIndex n;
            if (kind == DPSweepISO2022) {
                memcpy(b, "\x1b$B", 3);
                b[3] = (uint8_t)lead, b[4] = (uint8_t)t;
                memcpy(b + 5, "\x1b(B", 3);
                n = 8;
            } else if (kind == DPSweepEUC3) {
                b[0] = 0x8F, b[1] = (uint8_t)lead, b[2] = (uint8_t)t;
                n = 3;
            } else {
                b[0] = (uint8_t)lead, b[1] = (uint8_t)t;
                n = 2;
                if (lead == 0x8E && t > 0xDF) continue;
            }
            char tok[64];
            token(tok, sizeof tok, b, n, enc, b, n, &undecodable, &changed);
            [row appendFormat:@"%s%s", row.length ? " " : "", tok];
        }
        [rows addObject:[NSString stringWithFormat:@"\"%02x\":%@", lead, DPJStr(row)]];
        if (i + 1 == leads.count) {
            DPReportLarge(c, lineName.UTF8String, YES, nil,
                          DPJObject(@"encoding", DPJHex32(enc), @"undecodable", DPJUInt(undecodable),
                                    @"notRoundTrip", DPJUInt(changed),
                                    @"rows", [NSString stringWithFormat:@"{%@}", [rows componentsJoinedByString:@","]], nil));
        }
    });
}

DP_CASE(fw_encoding_sweep_shiftjis, behaviour) {
    sweep(c, "fw.encodings.sweep.ShiftJIS", kCFStringEncodingShiftJIS, DPSweepShiftJIS);
}
DP_CASE(fw_encoding_sweep_cp932, behaviour) {
    sweep(c, "fw.encodings.sweep.DOSJapanese", kCFStringEncodingDOSJapanese, DPSweepShiftJIS);
}
DP_CASE(fw_encoding_sweep_x0213, behaviour) {
    sweep(c, "fw.encodings.sweep.ShiftJIS_X0213", kCFStringEncodingShiftJIS_X0213, DPSweepShiftJIS);
}
DP_CASE(fw_encoding_sweep_eucjp, behaviour) {
    sweep(c, "fw.encodings.sweep.EUC_JP", kCFStringEncodingEUC_JP, DPSweepEUC);
}
DP_CASE(fw_encoding_sweep_eucjp_0212, behaviour) {
    sweep(c, "fw.encodings.sweep.EUC_JP.0x8F", kCFStringEncodingEUC_JP, DPSweepEUC3);
}
DP_CASE(fw_encoding_sweep_iso2022jp, behaviour) {
    sweep(c, "fw.encodings.sweep.ISO_2022_JP", kCFStringEncodingISO_2022_JP, DPSweepISO2022);
}

static const struct {
    const char *name;
    CFStringEncoding enc;
} encodings[] = {
    {"ShiftJIS", kCFStringEncodingShiftJIS},     {"DOSJapanese", kCFStringEncodingDOSJapanese},
    {"ShiftJIS_X0213", kCFStringEncodingShiftJIS_X0213}, {"MacJapanese", kCFStringEncodingMacJapanese},
    {"EUC_JP", kCFStringEncodingEUC_JP},         {"ISO_2022_JP", kCFStringEncodingISO_2022_JP},
};

// Each single byte, decoded alone.
DP_CASE(fw_encoding_single_bytes, behaviour) {
    for (size_t e = 0; e < sizeof encodings / sizeof encodings[0]; e++) {
        NSString *name = [NSString stringWithFormat:@"fw.encodings.singleBytes.%s", encodings[e].name];
        const CFStringEncoding enc = encodings[e].enc;
        FWTry(c, name.UTF8String, ^{
            NSMutableString *all = [NSMutableString string];
            unsigned undecodable = 0, changed = 0;
            for (int b = 0; b < 256; b++) {
                const uint8_t byte = (uint8_t)b;
                char tok[64];
                token(tok, sizeof tok, &byte, 1, enc, &byte, 1, &undecodable, &changed);
                [all appendFormat:@"%s%s", b ? " " : "", tok];
            }
            DPReport(c, name.UTF8String, YES, nil,
                     DPJObject(@"undecodable", DPJUInt(undecodable), @"notRoundTrip", DPJUInt(changed), @"bytes", DPJStr(all), nil));
        });
    }
}

// What the names are: Foundation's encodings as CoreFoundation's, and the
// IANA names.
DP_CASE(fw_encoding_names, behaviour) {
    FWTry(c, "fw.encodings.names", ^{
        NSMutableArray *out = [NSMutableArray array];
        const NSStringEncoding ns[] = {NSShiftJISStringEncoding, NSJapaneseEUCStringEncoding, NSISO2022JPStringEncoding};
        NSString *const nsNames[] = {@"NSShiftJISStringEncoding", @"NSJapaneseEUCStringEncoding", @"NSISO2022JPStringEncoding"};
        for (int i = 0; i < 3; i++) {
            const CFStringEncoding cf = CFStringConvertNSStringEncodingToEncoding(ns[i]);
            [out addObject:[NSString stringWithFormat:@"%@:%@", DPJStr(nsNames[i]),
                                                      DPJObject(@"cf", DPJHex32(cf), @"iana",
                                                                DPJStr((__bridge NSString *)CFStringConvertEncodingToIANACharSetName(cf)),
                                                                @"name", DPJStr([NSString localizedNameOfStringEncoding:ns[i]].length ? @"present" : @"none"),
                                                                nil)]];
        }
        for (size_t e = 0; e < sizeof encodings / sizeof encodings[0]; e++) {
            const CFStringEncoding cf = encodings[e].enc;
            [out addObject:[NSString stringWithFormat:@"%@:%@", DPJCStr(encodings[e].name),
                                                      DPJObject(@"available", DPJBool(CFStringIsEncodingAvailable(cf)),
                                                                @"ns", DPJUInt(CFStringConvertEncodingToNSStringEncoding(cf)),
                                                                @"iana", DPJStr((__bridge NSString *)CFStringConvertEncodingToIANACharSetName(cf)),
                                                                nil)]];
        }
        for (NSString *iana in @[ @"Shift_JIS", @"shift-jis", @"Windows-31J", @"CP932", @"x-sjis", @"EUC-JP", @"ISO-2022-JP",
                                  @"Shift_JIS_X0213" ]) {
            const CFStringEncoding cf = CFStringConvertIANACharSetNameToEncoding((__bridge CFStringRef)iana);
            [out addObject:[NSString stringWithFormat:@"%@:%@", DPJStr([@"iana." stringByAppendingString:iana]), DPJHex32(cf)]];
        }
        DPReport(c, "fw.encodings.names", YES, nil, [NSString stringWithFormat:@"{%@}", [out componentsJoinedByString:@","]]);
    });
}

// The characters the tables are known to differ in, each way, through
// NSString: a code decoded by each Shift_JIS, and a character encoded by
// each encoding, without loss and with.
DP_CASE(fw_encoding_spots, behaviour) {
    const uint16_t codes[] = {0x8160, 0x815F, 0x817C, 0x8191, 0x8192, 0x81CA, 0x8150, 0x8740, 0x8754, 0x8782,
                              0x8790, 0xED40, 0xFA40, 0xFA55, 0xFA5B, 0xEEF9, 0x005C, 0x007E, 0x00A5, 0x00B1, 0x00DF};
    NSMutableArray *decodings = [NSMutableArray array];
    const NSStringEncoding sjisLike[] = {NSShiftJISStringEncoding,
                                         CFStringConvertEncodingToNSStringEncoding(kCFStringEncodingShiftJIS),
                                         CFStringConvertEncodingToNSStringEncoding(kCFStringEncodingShiftJIS_X0213)};
    for (size_t i = 0; i < sizeof codes / sizeof codes[0]; i++) {
        uint8_t b[2];
        const NSUInteger n = codes[i] > 0xFF ? 2 : 1;
        if (n == 2) b[0] = (uint8_t)(codes[i] >> 8), b[1] = (uint8_t)codes[i];
        else b[0] = (uint8_t)codes[i];
        NSMutableArray *per = [NSMutableArray array];
        for (int e = 0; e < 3; e++) {
            NSString *s = [[NSString alloc] initWithBytes:b length:n encoding:sjisLike[e]];
            NSMutableString *hex = [NSMutableString string];
            for (NSUInteger k = 0; k < s.length; k++) [hex appendFormat:@"%s%04x", k ? "+" : "", [s characterAtIndex:k]];
            [per addObject:s ? DPJStr(hex) : @"null"];
        }
        [decodings addObject:[NSString stringWithFormat:@"\"%04x\":%@", codes[i], DPJArray(per)]];
    }
    DPReport(c, "fw.encodings.spots.decode.NSShiftJIS,ShiftJIS,ShiftJIS_X0213", YES, nil,
             [NSString stringWithFormat:@"{%@}", [decodings componentsJoinedByString:@","]]);

    static const UTF32Char chars[] = {0x301C, 0xFF5E, 0x2016, 0x2225, 0x2212, 0xFF0D, 0x00A2, 0xFFE0, 0x00A3, 0xFFE1, 0x00AC,
                               0xFFE2, 0x00A5, 0x005C, 0x203E, 0x2460, 0x9AD9, 0xFA11, 0x1F600, 0x00E9, 0x3094, 0x82A6,
                               0x2014, 0x2015, 0x00A6, 0xFFE4};
    const struct {
        const char *name;
        NSStringEncoding enc;
    } targets[] = {{"NSShiftJIS", NSShiftJISStringEncoding},
                   {"ShiftJIS", CFStringConvertEncodingToNSStringEncoding(kCFStringEncodingShiftJIS)},
                   {"ShiftJIS_X0213", CFStringConvertEncodingToNSStringEncoding(kCFStringEncodingShiftJIS_X0213)},
                   {"NSJapaneseEUC", NSJapaneseEUCStringEncoding},
                   {"NSISO2022JP", NSISO2022JPStringEncoding}};
    for (size_t t = 0; t < sizeof targets / sizeof targets[0]; t++) {
        NSString *name = [NSString stringWithFormat:@"fw.encodings.spots.encode.%s", targets[t].name];
        const NSStringEncoding enc = targets[t].enc;
        FWTry(c, name.UTF8String, ^{
            NSMutableArray *out = [NSMutableArray array];
            for (size_t i = 0; i < sizeof chars / sizeof chars[0]; i++) {
                const UTF32Char u = chars[i];
                NSString *s = [[NSString alloc] initWithBytes:&u length:4 encoding:NSUTF32LittleEndianStringEncoding];
                NSData *strict = [s dataUsingEncoding:enc allowLossyConversion:NO];
                NSData *lossy = [s dataUsingEncoding:enc allowLossyConversion:YES];
                [out addObject:[NSString stringWithFormat:@"\"%04x\":%@", (unsigned)u,
                                                          DPJObject(@"can", DPJBool([s canBeConvertedToEncoding:enc]),
                                                                    @"strict", strict ? DPJStr(DPHex(strict.bytes, strict.length)) : @"null",
                                                                    @"lossy", lossy ? DPJStr(DPHex(lossy.bytes, lossy.length)) : @"null",
                                                                    nil)]];
            }
            NSString *mixed = @"日本語ｶﾅ～①";
            const char *cstr = [mixed cStringUsingEncoding:enc];
            DPReport(c, name.UTF8String, YES, nil,
                     DPJObject(@"chars", [NSString stringWithFormat:@"{%@}", [out componentsJoinedByString:@","]],
                               @"cString", cstr ? DPJStr(DPHex(cstr, strlen(cstr))) : @"null",
                               @"lengthOfBytes", DPJUInt([mixed lengthOfBytesUsingEncoding:enc]),
                               @"maximumLengthOfBytes", DPJUInt([mixed maximumLengthOfBytesUsingEncoding:enc]), nil));
        });
    }
}

// libiconv: which names it opens, and what it makes of a string with a
// wave dash, a minus, a circled one and 髙 in it, and of Shift_JIS bytes
// back. Loaded by its path and asked by name; a system without it says so.
typedef void *iconv_handle;
DP_CASE(fw_encoding_iconv, behaviour) {
    DPLoad("/usr/lib/libiconv.2.dylib");
    iconv_handle (*open_)(const char *, const char *) = (iconv_handle(*)(const char *, const char *))DPSym("iconv_open");
    size_t (*conv)(iconv_handle, char **, size_t *, char **, size_t *) =
        (size_t(*)(iconv_handle, char **, size_t *, char **, size_t *))DPSym("iconv");
    int (*close_)(iconv_handle) = (int (*)(iconv_handle))DPSym("iconv_close");
    if (!open_ || !conv || !close_) {
        DPSkip(c, "fw.encodings.iconv", "no iconv_open, iconv or iconv_close");
        return;
    }
    NSArray *names = @[ @"SHIFT_JIS", @"SJIS", @"CP932", @"WINDOWS-31J", @"EUC-JP", @"ISO-2022-JP", @"SHIFT_JISX0213",
                        @"EUC-JISX0213", @"CP51932", @"MACJAPANESE", @"UTF-8" ];
    const char *text = "\xe6\x97\xa5\xe6\x9c\xac\xe3\x80\x9c\xef\xbd\x9e\xe2\x88\x92\xe2\x91\xa0\xe9\xab\x99" "A";
    for (NSString *n in names) {
        NSString *name = [@"fw.encodings.iconv.fromUTF-8:" stringByAppendingString:n];
        FWTry(c, name.UTF8String, ^{
            errno = 0;
            iconv_handle h = open_(n.UTF8String, "UTF-8");
            if (h == (iconv_handle)-1) {
                DPReport(c, name.UTF8String, NO, nil, DPJObject(@"opened", DPJBool(NO), @"errno", DPJInt(errno), nil));
                return;
            }
            char in[64], out[128];
            strcpy(in, text);
            char *ip = in, *op = out;
            size_t il = strlen(in), ol = sizeof out;
            errno = 0;
            const size_t r = conv(h, &ip, &il, &op, &ol);
            const int err = errno;
            close_(h);
            DPReport(c, name.UTF8String, r != (size_t)-1, nil,
                     DPJObject(@"opened", DPJBool(YES), @"returned", r == (size_t)-1 ? @"-1" : DPJUInt(r),
                               @"errno", DPJInt(r == (size_t)-1 ? err : 0), @"inLeft", DPJUInt(il),
                               @"out", DPJStr(DPHex(out, sizeof out - ol)), nil));
        });
    }
    for (NSString *n in @[ @"SHIFT_JIS", @"CP932" ]) {
        NSString *name = [NSString stringWithFormat:@"fw.encodings.iconv.%@:toUTF-8", n];
        FWTry(c, name.UTF8String, ^{
            iconv_handle h = open_("UTF-8", n.UTF8String);
            if (h == (iconv_handle)-1) {
                DPReport(c, name.UTF8String, NO, nil, DPJObject(@"opened", DPJBool(NO), nil));
                return;
            }
            NSMutableArray *each = [NSMutableArray array];
            const uint16_t codes[] = {0x8160, 0x817C, 0x815F, 0x8740, 0xFA40, 0xED40, 0x8191, 0x00A5, 0x005C};
            for (size_t i = 0; i < sizeof codes / sizeof codes[0]; i++) {
                char in[2], out[16];
                size_t il = codes[i] > 0xFF ? 2 : 1, ol = sizeof out;
                if (il == 2) in[0] = (char)(codes[i] >> 8), in[1] = (char)codes[i];
                else in[0] = (char)codes[i];
                char *ip = in, *op = out;
                errno = 0;
                const size_t r = conv(h, &ip, &il, &op, &ol);
                [each addObject:[NSString stringWithFormat:@"\"%04x\":%@", codes[i],
                                                           r == (size_t)-1 ? DPJObject(@"errno", DPJInt(errno), nil)
                                                                           : DPJStr(DPHex(out, sizeof out - ol))]];
                conv(h, NULL, NULL, NULL, NULL);
            }
            close_(h);
            DPReport(c, name.UTF8String, YES, nil, [NSString stringWithFormat:@"{%@}", [each componentsJoinedByString:@","]]);
        });
    }
}
