// A font's table of characters, read by the app itself: the directory of it, and what an app
// gets that takes its first subtable for a format 4 one, as every font's was when CoreGraphics
// had no call for the glyph of a character.
#import <CoreText/CoreText.h>
#import <UIKit/UIKit.h>

#import "fw_common.h"

static unsigned half(NSData *d, NSUInteger at) {
    const uint8_t *b = d.bytes;
    return at + 2 <= d.length ? b[at] << 8 | b[at + 1] : 0;
}

static unsigned word(NSData *d, NSUInteger at) { return half(d, at) << 16 | half(d, at + 2); }

// As the format says it, of whatever lies there.
static unsigned glyphByFormat4(NSData *d, NSUInteger t, unsigned c) {
    unsigned n = half(d, t + 6) / 2;
    for (unsigned s = 0; s < n; s++) {
        if (half(d, t + 14 + 2 * s) < c) continue;
        NSUInteger starts = t + 16 + 2 * n, place = starts + 4 * n + 2 * s;
        unsigned first = half(d, starts + 2 * s), distance = half(d, starts + 2 * n + 2 * s);
        if (c < first) return 0;
        if (!half(d, place)) return (c + distance) & 0xffff;
        unsigned g = half(d, place + half(d, place) + 2 * (c - first));
        return g ? (g + distance) & 0xffff : 0;
    }
    return 0;
}

DP_CASE(fw_character_table, behaviour) {
    const UniChar look[] = {'W', 0x3042, 0x30D7, 0x4E00};
    for (NSString *name in @[@"HiraKakuProN-W3", @"HiraKakuProN-W6", @"HiraMinProN-W3", @"STHeitiSC-Light", @"Helvetica", @"ArialMT"]) {
        CGFontRef f = CGFontCreateWithFontName((__bridge CFStringRef)name);
        NSData *t = f ? CFBridgingRelease(CGFontCopyTableForTag(f, 'cmap')) : nil;
        CTFontRef ct = f ? CTFontCreateWithGraphicsFont(f, 12, NULL, NULL) : NULL;
        NSData *by_text = ct ? CFBridgingRelease(CTFontCopyTable(ct, 'cmap', kCTFontTableOptionNoOptions)) : nil;
        if (!t) {
            DPReport(c, [@"cmap." stringByAppendingString:name].UTF8String, YES, nil, DPJStr(f ? @"no table" : @"no font"));
            if (f) CGFontRelease(f);
            continue;
        }
        NSMutableArray *parts = [NSMutableArray array], *read = [NSMutableArray array];
        for (unsigned i = 0; i < half(t, 2); i++) {
            NSUInteger r = 4 + 8 * i;
            [parts addObject:[NSString stringWithFormat:@"%u,%u format %u", half(t, r), half(t, r + 2), half(t, word(t, r + 4))]];
        }
        for (unsigned i = 0; i < sizeof look / sizeof *look; i++) {
            CGGlyph g = 0;
            CTFontGetGlyphsForCharacters(ct, &look[i], &g, 1);
            unsigned got = glyphByFormat4(t, word(t, 8), look[i]);
            [read addObject:[NSString stringWithFormat:@"U+%04X %@", look[i],
                             got == g ? @"its glyph" : got == look[i] ? @"the glyph of its own number" : @"another"]];
        }
        DPReport(c, [@"cmap." stringByAppendingString:name].UTF8String, YES, nil,
                 DPJObject(@"subtables", FWJStrs(parts), @"the first read as format 4", FWJStrs(read),
                           @"CoreText's is the same", [t isEqualToData:by_text] ? @"true" : @"false", nil));
        CFRelease(ct);
        CGFontRelease(f);
    }
}
