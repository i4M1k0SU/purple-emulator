// Fonts and the size of text (behaviour): a font's metrics, the size UIKit
// and CoreText give a set string in it, and the fonts the system has. A
// label cut short with "...", a line that wraps sooner, a button's title
// set off its middle -- each is one of these numbers answered otherwise.
//
// The system font changed with the system (Helvetica to iOS 6, Helvetica
// Neue for 7 and 8, San Francisco from 9), so a font asked by name is the
// one to hold Purple Emulator to, the same face on either side; the
// system font's lines say what iOS 9 drew with. Lines fw.fonts.<what>.

#import <CoreText/CoreText.h>
#import <UIKit/UIKit.h>

#import "fw_common.h"

static NSString *fontJSON(UIFont *f) {
    if (!f) return @"null";
    return DPJObject(@"fontName", DPJStr(f.fontName), @"familyName", DPJStr(f.familyName),
                     @"pointSize", DPJDouble(f.pointSize), @"ascender", DPJDouble(f.ascender),
                     @"descender", DPJDouble(f.descender), @"capHeight", DPJDouble(f.capHeight),
                     @"xHeight", DPJDouble(f.xHeight), @"lineHeight", DPJDouble(f.lineHeight),
                     @"leading", DPJDouble(f.leading), nil);
}

static NSArray *namedFonts(void) {
    return @[ @"Helvetica", @"Helvetica-Bold", @"HelveticaNeue", @"HelveticaNeue-Bold", @"ArialMT", @"Arial-BoldMT",
              @"Courier", @"Courier-Bold", @"MarkerFelt-Thin", @"Georgia", @"Verdana", @"TimesNewRomanPSMT",
              @"HiraKakuProN-W3", @"HiraKakuProN-W6", @"HiraMinProN-W3", @"AmericanTypewriter", @"STHeitiJ-Light",
              @"Zapfino", @"NoSuchFont" ];
}

DP_CASE(fw_font_metrics_system, behaviour) {
    const CGFloat sizes[] = {10, 12, 14, 17, 20, 24};
    NSArray *kinds = @[ @"systemFont", @"boldSystemFont", @"italicSystemFont" ];
    for (NSString *kind in kinds) {
        for (size_t i = 0; i < sizeof sizes / sizeof sizes[0]; i++) {
            const CGFloat size = sizes[i];
            NSString *name = [NSString stringWithFormat:@"fw.fonts.metrics.%@:%g", kind, size];
            FWTry(c, name.UTF8String, ^{
                UIFont *f = [kind isEqualToString:@"systemFont"]       ? [UIFont systemFontOfSize:size]
                            : [kind isEqualToString:@"boldSystemFont"] ? [UIFont boldSystemFontOfSize:size]
                                                                       : [UIFont italicSystemFontOfSize:size];
                DPReport(c, name.UTF8String, f != nil, nil, fontJSON(f));
            });
        }
    }
    FWTry(c, "fw.fonts.metrics.systemFontSizes", ^{
        DPReport(c, "fw.fonts.metrics.systemFontSizes", YES, nil,
                 DPJObject(@"systemFontSize", DPJDouble([UIFont systemFontSize]),
                           @"smallSystemFontSize", DPJDouble([UIFont smallSystemFontSize]),
                           @"labelFontSize", DPJDouble([UIFont labelFontSize]),
                           @"buttonFontSize", DPJDouble([UIFont buttonFontSize]), nil));
    });
}

DP_CASE(fw_font_metrics_named, behaviour) {
    const CGFloat sizes[] = {12, 17};
    for (NSString *font in namedFonts()) {
        for (size_t i = 0; i < sizeof sizes / sizeof sizes[0]; i++) {
            const CGFloat size = sizes[i];
            NSString *name = [NSString stringWithFormat:@"fw.fonts.metrics.%@:%g", font, size];
            FWTry(c, name.UTF8String, ^{
                UIFont *f = [UIFont fontWithName:font size:size];
                DPReport(c, name.UTF8String, f != nil, nil, fontJSON(f));
            });
        }
    }
}

// The families, and the faces of those the cases ask by name.
DP_CASE(fw_font_families, behaviour) {
    FWTry(c, "fw.fonts.familyNames", ^{
        NSArray *families = [[UIFont familyNames] sortedArrayUsingSelector:@selector(compare:)];
        DPReport(c, "fw.fonts.familyNames", families.count > 0, nil,
                 DPJObject(@"count", DPJUInt(families.count), @"names", FWJStrs(families), nil));
    });
    for (NSString *family in @[ @"Helvetica", @"Helvetica Neue", @"Hiragino Kaku Gothic ProN", @"Hiragino Mincho ProN",
                                @"Courier", @"Marker Felt", @"Heiti J", @"Arial" ]) {
        NSString *name = [@"fw.fonts.fontNamesForFamilyName:" stringByAppendingString:family];
        FWTry(c, name.UTF8String, ^{
            NSArray *faces = [[UIFont fontNamesForFamilyName:family] sortedArrayUsingSelector:@selector(compare:)];
            DPReport(c, name.UTF8String, faces.count > 0, nil, FWJStrs(faces));
        });
    }
}

static NSArray *texts(void) {
    return @[ @"Hello, World!", @"The quick brown fox jumps over the lazy dog", @"0123456789", @"日本語のテキストです。",
              @"Score: 12345 点", @"iiiiiiiiii", @"WWWWWWWWWW", @"line one\nline two" ];
}

// Each string in each font by every way UIKit sized it: the forms of
// -sizeWithFont: of iPhone OS 2 to iOS 6, and -boundingRectWithSize: and
// -sizeWithAttributes: of iOS 7, at its own width and at 100 points.
DP_CASE(fw_string_sizes, behaviour) {
    NSArray *fonts = @[ @"Helvetica", @17, @"HelveticaNeue", @14, @"HiraKakuProN-W3", @14, @"", @17 ];
    NSArray *strings = texts();
    for (NSUInteger fi = 0; fi + 1 < fonts.count; fi += 2) {
        NSString *fontName = fonts[fi];
        const CGFloat size = [fonts[fi + 1] doubleValue];
        UIFont *font = fontName.length ? [UIFont fontWithName:fontName size:size] : [UIFont systemFontOfSize:size];
        for (NSUInteger si = 0; si < strings.count; si++) {
            NSString *s = strings[si];
            NSString *name = [NSString stringWithFormat:@"fw.fonts.size.%@:%g.text%lu", fontName.length ? fontName : @"systemFont",
                                                        size, (unsigned long)si];
            FWTry(c, name.UTF8String, ^{
                if (!font) {
                    DPSkip(c, name.UTF8String, "no such font");
                    return;
                }
                CGFloat actual = 0;
                const CGSize plain = [s sizeWithFont:font];
                const CGSize forWidth = [s sizeWithFont:font forWidth:100 lineBreakMode:NSLineBreakByTruncatingTail];
                const CGSize wrapped = [s sizeWithFont:font constrainedToSize:CGSizeMake(100, 1000)
                                         lineBreakMode:NSLineBreakByWordWrapping];
                const CGSize chars = [s sizeWithFont:font constrainedToSize:CGSizeMake(100, 1000)
                                       lineBreakMode:NSLineBreakByCharWrapping];
                const CGSize shrunk = [s sizeWithFont:font minFontSize:8 actualFontSize:&actual forWidth:100
                                        lineBreakMode:NSLineBreakByTruncatingTail];
                NSDictionary *attrs = @{NSFontAttributeName : font};
                const CGRect bounded = [s boundingRectWithSize:CGSizeMake(100, CGFLOAT_MAX)
                                                       options:NSStringDrawingUsesLineFragmentOrigin
                                                    attributes:attrs
                                                       context:nil];
                const CGRect line = [s boundingRectWithSize:CGSizeMake(CGFLOAT_MAX, CGFLOAT_MAX) options:0
                                                 attributes:attrs
                                                    context:nil];
                const CGSize attributed = [s sizeWithAttributes:attrs];
                DPReport(c, name.UTF8String, YES, nil,
                         DPJObject(@"sizeWithFont", FWJSize(plain), @"forWidth100", FWJSize(forWidth),
                                   @"wordWrap100", FWJSize(wrapped), @"charWrap100", FWJSize(chars),
                                   @"minFontSize8", FWJSize(shrunk), @"actualFontSize", DPJDouble(actual),
                                   @"boundingRect100", DPJRect(bounded), @"boundingRectOneLine", DPJRect(line),
                                   @"sizeWithAttributes", FWJSize(attributed), nil));
            });
        }
    }
}

// What -drawAtPoint:withFont: and -drawInRect:withFont: return, drawn into
// an image context of the app's own that is never shown.
DP_CASE(fw_string_drawing_returns, behaviour) {
    UIFont *font = [UIFont fontWithName:@"Helvetica" size:17];
    if (!font) {
        DPSkip(c, "fw.fonts.draw", "no Helvetica");
        return;
    }
    UIGraphicsBeginImageContextWithOptions(CGSizeMake(200, 100), NO, 1);
    FWTry(c, "fw.fonts.draw", ^{
        const CGSize at = [@"Hello, World!" drawAtPoint:CGPointMake(0, 0) withFont:font];
        const CGSize atWidth = [@"Hello, World!" drawAtPoint:CGPointMake(0, 20) forWidth:60 withFont:font
                                               lineBreakMode:NSLineBreakByTruncatingTail];
        const CGSize inRect = [@"The quick brown fox jumps over the lazy dog" drawInRect:CGRectMake(0, 40, 100, 60)
                                                                               withFont:font];
        const CGSize centered = [@"日本語" drawInRect:CGRectMake(0, 0, 100, 30) withFont:font
                                      lineBreakMode:NSLineBreakByWordWrapping
                                          alignment:NSTextAlignmentCenter];
        DPReport(c, "fw.fonts.draw", YES, nil,
                 DPJObject(@"drawAtPoint", FWJSize(at), @"drawAtPointForWidth60", FWJSize(atWidth),
                           @"drawInRect100x60", FWJSize(inRect), @"drawInRectCentered", FWJSize(centered), nil));
    });
    UIGraphicsEndImageContext();
}

DP_CASE(fw_label_fits, behaviour) {
    UIFont *font = [UIFont fontWithName:@"Helvetica" size:17];
    NSArray *strings = texts();
    for (NSUInteger si = 0; si < strings.count; si++) {
        NSString *name = [NSString stringWithFormat:@"fw.fonts.UILabel.Helvetica:17.text%lu", (unsigned long)si];
        FWTry(c, name.UTF8String, ^{
            UILabel *one = [[UILabel alloc] initWithFrame:CGRectMake(0, 0, 100, 21)];
            one.font = font;
            one.text = strings[si];
            UILabel *many = [[UILabel alloc] initWithFrame:CGRectMake(0, 0, 100, 21)];
            many.font = font;
            many.numberOfLines = 0;
            many.text = strings[si];
            UILabel *sized = [[UILabel alloc] initWithFrame:CGRectZero];
            sized.font = font;
            sized.text = strings[si];
            [sized sizeToFit];
            DPReport(c, name.UTF8String, YES, nil,
                     DPJObject(@"oneLine.sizeThatFits100", FWJSize([one sizeThatFits:CGSizeMake(100, 1000)]),
                               @"oneLine.textRect", DPJRect([one textRectForBounds:CGRectMake(0, 0, 100, 1000)
                                                           limitedToNumberOfLines:1]),
                               @"lines.sizeThatFits100", FWJSize([many sizeThatFits:CGSizeMake(100, 1000)]),
                               @"lines.textRect", DPJRect([many textRectForBounds:CGRectMake(0, 0, 100, 1000)
                                                         limitedToNumberOfLines:0]),
                               @"lines.textRect2", DPJRect([many textRectForBounds:CGRectMake(0, 0, 100, 1000)
                                                          limitedToNumberOfLines:2]),
                               @"sizeToFit", DPJRect(sized.frame), nil));
        });
    }
}

// CoreText's own: the same font by CTFontCreateWithName, a line's
// typographic bounds and a framesetter's suggestion.
DP_CASE(fw_coretext_metrics, behaviour) {
    for (NSString *fontName in @[ @"Helvetica", @"HiraKakuProN-W3", @"Courier" ]) {
        NSString *name = [@"fw.fonts.CTFont." stringByAppendingString:fontName];
        FWTry(c, name.UTF8String, ^{
            CTFontRef f = CTFontCreateWithName((__bridge CFStringRef)fontName, 17, NULL);
            if (!f) {
                DPReport(c, name.UTF8String, NO, nil, @"null");
                return;
            }
            NSString *postScript = CFBridgingRelease(CTFontCopyPostScriptName(f));
            NSMutableArray *lines = [NSMutableArray array];
            for (NSString *s in @[ @"Hello", @"日本語", @"" ]) {
                NSAttributedString *a = [[NSAttributedString alloc]
                    initWithString:s
                        attributes:@{(__bridge NSString *)kCTFontAttributeName : (__bridge id)f}];
                CTLineRef line = CTLineCreateWithAttributedString((__bridge CFAttributedStringRef)a);
                CGFloat ascent = 0, descent = 0, leading = 0;
                const double width = CTLineGetTypographicBounds(line, &ascent, &descent, &leading);
                const CGRect image = CTLineGetImageBounds(line, NULL);
                [lines addObject:DPJObject(@"width", DPJDouble(width), @"ascent", DPJDouble(ascent),
                                           @"descent", DPJDouble(descent), @"leading", DPJDouble(leading),
                                           @"glyphs", DPJInt(CTLineGetGlyphCount(line)),
                                           @"imageBoundsNoContext", DPJRect(image), nil)];
                CFRelease(line);
            }
            NSAttributedString *para = [[NSAttributedString alloc]
                initWithString:@"The quick brown fox jumps over the lazy dog. 日本語のテキストです。"
                    attributes:@{(__bridge NSString *)kCTFontAttributeName : (__bridge id)f}];
            CTFramesetterRef fs = CTFramesetterCreateWithAttributedString((__bridge CFAttributedStringRef)para);
            CFRange fit = {0, 0};
            const CGSize suggested =
                CTFramesetterSuggestFrameSizeWithConstraints(fs, CFRangeMake(0, 0), NULL, CGSizeMake(100, CGFLOAT_MAX), &fit);
            CFRelease(fs);
            DPReport(c, name.UTF8String, YES, nil,
                     DPJObject(@"postScriptName", DPJStr(postScript), @"ascent", DPJDouble(CTFontGetAscent(f)),
                               @"descent", DPJDouble(CTFontGetDescent(f)), @"leading", DPJDouble(CTFontGetLeading(f)),
                               @"unitsPerEm", DPJUInt(CTFontGetUnitsPerEm(f)), @"capHeight", DPJDouble(CTFontGetCapHeight(f)),
                               @"xHeight", DPJDouble(CTFontGetXHeight(f)), @"underlinePosition",
                               DPJDouble(CTFontGetUnderlinePosition(f)), @"glyphs", DPJInt(CTFontGetGlyphCount(f)),
                               @"lines", DPJArray(lines), @"suggest100", FWJSize(suggested),
                               @"suggestFit", DPJInt(fit.length), nil));
            CFRelease(f);
        });
    }
}
