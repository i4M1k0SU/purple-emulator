// Part of core/src/bridge/objc_bridge.mm: the size of a text as it was answered before iOS 7.
#if TARGET_OS_IPHONE
namespace {

// Before iOS 7 a text was as many lines as it took, each eraTextLine high, and as many whole points
// across as held it. Today's UIKit answers -sizeWithFont:constrainedToSize: and a label's size in
// fractions, which a guest that keeps whole numbers cuts off: a title given the 181 of its 181.26
// points across had its end drawn as dots. An iPhone of iOS 9 answers an app linked before 7.0 as
// before, and one linked before 8.0 a label in whole points (tools/devprobe, fw_fonts.m).

// One question of the guest's. What UIKit asks itself in answering it is UIKit's.
struct TextAsked {
    TextAsked() : outermost(depth++ == 0) {}
    ~TextAsked() { --depth; }
    const bool outermost;

private:
    static thread_local int depth;
};
thread_local int TextAsked::depth = 0;

static EraFont eraFontOf(UIFont* font) {
    return eraFont(font.fontName.UTF8String, font.pointSize, {font.ascender, font.descender, font.leading});
}

// The size of `text`, for which UIKit answers `fits`, in the font its lines are in.
static CGSize eraTextSize(NSString* text, CGSize fits, UIFont* font) {
    const double line = font.lineHeight;
    if (line <= 0 || fits.height <= 0) return fits;
    double lines = std::round(fits.height / line);
    // The size of nothing within a size is that of the font UIKit takes where it is given none.
    if (!text.length && std::fabs(fits.height - line) >= 1)
        return CGSizeMake(0, eraTextLine(eraFontOf([UIFont fontWithName:@"Helvetica" size:12])));
    fits.width = std::ceil(fits.width);
    // Lines of more than one font.
    if (lines < 1 || std::fabs(fits.height - lines * line) >= 1) return CGSizeMake(fits.width, std::ceil(fits.height));
    if ([text isEqualToString:@"\n"]) lines = 1;
    return CGSizeMake(fits.width, lines * eraTextLine(eraFontOf(font)));
}

// A height in which UIKit lays the lines that were laid in `height`.
static CGFloat heightForTheErasLines(CGFloat height, UIFont* font) {
    if (!font || height > 1e5) return height;
    return (eraLinesWithin(eraFontOf(font), height) + 0.5) * font.lineHeight;
}

static bool textIsSizedAsThen(const TextAsked& asked) {
    return asked.outermost && g_bridge && guestLinkedSdkTold() < 7.0;
}

static void installTheErasStringSizes(void) {
    Class const string = [NSString class];
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    SEL const plain = @selector(sizeWithFont:), one = @selector(sizeWithFont:forWidth:lineBreakMode:),
              within = @selector(sizeWithFont:constrainedToSize:),
              broken = @selector(sizeWithFont:constrainedToSize:lineBreakMode:),
              less = @selector(sizeWithFont:minFontSize:actualFontSize:forWidth:lineBreakMode:),
              at = @selector(drawAtPoint:withFont:), at_one = @selector(drawAtPoint:forWidth:withFont:lineBreakMode:),
              at_sized = @selector(drawAtPoint:forWidth:withFont:fontSize:lineBreakMode:baselineAdjustment:),
              at_less = @selector(drawAtPoint:forWidth:withFont:minFontSize:actualFontSize:lineBreakMode:baselineAdjustment:),
              in = @selector(drawInRect:withFont:), in_broken = @selector(drawInRect:withFont:lineBreakMode:),
              in_aligned = @selector(drawInRect:withFont:lineBreakMode:alignment:);
#pragma clang diagnostic pop
    if (IMP const was = uikitsOwn(string, plain)) {
        putInPlace(string, plain, imp_implementationWithBlock(^CGSize(NSString* self, UIFont* font) {
            const TextAsked asked;
            const CGSize fits = ((CGSize (*)(id, SEL, UIFont*))was)(self, plain, font);
            return textIsSizedAsThen(asked) ? eraTextSize(self, fits, font) : fits;
        }));
    }
    if (IMP const was = uikitsOwn(string, one)) {
        putInPlace(string, one, imp_implementationWithBlock(^CGSize(NSString* self, UIFont* font, CGFloat width, NSInteger mode) {
            const TextAsked asked;
            const CGSize fits = ((CGSize (*)(id, SEL, UIFont*, CGFloat, NSInteger))was)(self, one, font, width, mode);
            return textIsSizedAsThen(asked) ? eraTextSize(self, fits, font) : fits;
        }));
    }
    if (IMP const was = uikitsOwn(string, within)) {
        putInPlace(string, within, imp_implementationWithBlock(^CGSize(NSString* self, UIFont* font, CGSize size) {
            const TextAsked asked;
            const bool then = textIsSizedAsThen(asked);
            if (then) size.height = heightForTheErasLines(size.height, font);
            const CGSize fits = ((CGSize (*)(id, SEL, UIFont*, CGSize))was)(self, within, font, size);
            return then ? eraTextSize(self, fits, font) : fits;
        }));
    }
    if (IMP const was = uikitsOwn(string, broken)) {
        putInPlace(string, broken, imp_implementationWithBlock(^CGSize(NSString* self, UIFont* font, CGSize size, NSInteger mode) {
            const TextAsked asked;
            const bool then = textIsSizedAsThen(asked);
            if (then) size.height = heightForTheErasLines(size.height, font);
            const CGSize fits = ((CGSize (*)(id, SEL, UIFont*, CGSize, NSInteger))was)(self, broken, font, size, mode);
            return then ? eraTextSize(self, fits, font) : fits;
        }));
    }
    if (IMP const was = uikitsOwn(string, less)) {
        putInPlace(string, less, imp_implementationWithBlock(^CGSize(NSString* self, UIFont* font, CGFloat least,
                                                                     CGFloat* actual, CGFloat width, NSInteger mode) {
            const TextAsked asked;
            CGFloat is = font.pointSize;
            const CGSize fits = ((CGSize (*)(id, SEL, UIFont*, CGFloat, CGFloat*, CGFloat, NSInteger))was)(
                self, less, font, least, &is, width, mode);
            if (actual) *actual = is;
            if (!textIsSizedAsThen(asked)) return fits;
            const CGSize then = eraTextSize(self, fits, font);
            // One that is cut at the least size was answered as wide as what is left of it.
            return is <= least && is < font.pointSize ? CGSizeMake(fits.width, then.height) : then;
        }));
    }
    if (IMP const was = uikitsOwn(string, at)) {
        putInPlace(string, at, imp_implementationWithBlock(^CGSize(NSString* self, CGPoint point, UIFont* font) {
            const TextAsked asked;
            const CGSize took = ((CGSize (*)(id, SEL, CGPoint, UIFont*))was)(self, at, point, font);
            return textIsSizedAsThen(asked) ? eraTextSize(self, took, font) : took;
        }));
    }
    if (IMP const was = uikitsOwn(string, at_one)) {
        putInPlace(string, at_one, imp_implementationWithBlock(^CGSize(NSString* self, CGPoint point, CGFloat width,
                                                                       UIFont* font, NSInteger mode) {
            const TextAsked asked;
            const CGSize took = ((CGSize (*)(id, SEL, CGPoint, CGFloat, UIFont*, NSInteger))was)(self, at_one, point, width,
                                                                                                 font, mode);
            return textIsSizedAsThen(asked) ? eraTextSize(self, took, font) : took;
        }));
    }
    if (IMP const was = uikitsOwn(string, at_sized)) {
        putInPlace(string, at_sized, imp_implementationWithBlock(^CGSize(NSString* self, CGPoint point, CGFloat width, UIFont* font,
                                                                         CGFloat size, NSInteger mode, NSInteger baseline) {
            const TextAsked asked;
            const CGSize took = ((CGSize (*)(id, SEL, CGPoint, CGFloat, UIFont*, CGFloat, NSInteger, NSInteger))was)(
                self, at_sized, point, width, font, size, mode, baseline);
            return textIsSizedAsThen(asked) ? eraTextSize(self, took, [font fontWithSize:size]) : took;
        }));
    }
    if (IMP const was = uikitsOwn(string, at_less)) {
        putInPlace(string, at_less, imp_implementationWithBlock(^CGSize(NSString* self, CGPoint point, CGFloat width, UIFont* font,
                                                                        CGFloat least, CGFloat* actual, NSInteger mode,
                                                                        NSInteger baseline) {
            const TextAsked asked;
            CGFloat is = font.pointSize;
            const CGSize took = ((CGSize (*)(id, SEL, CGPoint, CGFloat, UIFont*, CGFloat, CGFloat*, NSInteger, NSInteger))was)(
                self, at_less, point, width, font, least, &is, mode, baseline);
            if (actual) *actual = is;
            return textIsSizedAsThen(asked) ? eraTextSize(self, took, [font fontWithSize:is]) : took;
        }));
    }
    if (IMP const was = uikitsOwn(string, in)) {
        putInPlace(string, in, imp_implementationWithBlock(^CGSize(NSString* self, CGRect rect, UIFont* font) {
            const TextAsked asked;
            const bool then = textIsSizedAsThen(asked);
            if (then) rect.size.height = heightForTheErasLines(rect.size.height, font);
            const CGSize took = ((CGSize (*)(id, SEL, CGRect, UIFont*))was)(self, in, rect, font);
            return then ? eraTextSize(self, took, font) : took;
        }));
    }
    if (IMP const was = uikitsOwn(string, in_broken)) {
        putInPlace(string, in_broken, imp_implementationWithBlock(^CGSize(NSString* self, CGRect rect, UIFont* font, NSInteger mode) {
            const TextAsked asked;
            const bool then = textIsSizedAsThen(asked);
            if (then) rect.size.height = heightForTheErasLines(rect.size.height, font);
            const CGSize took = ((CGSize (*)(id, SEL, CGRect, UIFont*, NSInteger))was)(self, in_broken, rect, font, mode);
            return then ? eraTextSize(self, took, font) : took;
        }));
    }
    if (IMP const was = uikitsOwn(string, in_aligned)) {
        putInPlace(string, in_aligned, imp_implementationWithBlock(^CGSize(NSString* self, CGRect rect, UIFont* font, NSInteger mode,
                                                                           NSInteger aligned) {
            const TextAsked asked;
            const bool then = textIsSizedAsThen(asked);
            if (then) rect.size.height = heightForTheErasLines(rect.size.height, font);
            const CGSize took = ((CGSize (*)(id, SEL, CGRect, UIFont*, NSInteger, NSInteger))was)(self, in_aligned, rect, font,
                                                                                                  mode, aligned);
            return then ? eraTextSize(self, took, font) : took;
        }));
    }
}

// Whether a label's size is told in whole points: one of the guest's, and none that UIKit made for a
// bar or a button.
static bool isALabelOfWholePoints(UILabel* label, const TextAsked& asked) {
    return asked.outermost && g_bridge && guestLinkedSdkTold() < 8.0 && ofTheClassOrTheGuests(label, [UILabel class]) &&
           madeForTheGuest(label);
}

static CGSize labelSizeOfThen(UILabel* label, CGSize fits) {
    // A text made smaller to fit across is as high as before it was. UIKit of iOS 16 says the smaller.
    if (label.adjustsFontSizeToFitWidth && fits.height > 0) fits.height = std::max(fits.height, label.font.lineHeight);
    if (guestLinkedSdkTold() < 7.0) return eraTextSize(label.text, fits, label.font);
    return CGSizeMake(std::ceil(fits.width), std::ceil(fits.height));
}

static void installTheErasLabelSizes(void) {
    Class const label = [UILabel class];
    SEL const fit = @selector(sizeThatFits:), part = @selector(textRectForBounds:limitedToNumberOfLines:);
    if (IMP const was = uikitsOwn(label, fit)) {
        putInPlace(label, fit, imp_implementationWithBlock(^CGSize(UILabel* self, CGSize size) {
            const TextAsked asked;
            const CGSize fits = ((CGSize (*)(id, SEL, CGSize))was)(self, fit, size);
            return isALabelOfWholePoints(self, asked) ? labelSizeOfThen(self, fits) : fits;
        }));
    }
    if (IMP const was = uikitsOwn(label, part)) {
        putInPlace(label, part, imp_implementationWithBlock(^CGRect(UILabel* self, CGRect bounds, NSInteger lines) {
            const TextAsked asked;
            CGRect rect = ((CGRect (*)(id, SEL, CGRect, NSInteger))was)(self, part, bounds, lines);
            if (!isALabelOfWholePoints(self, asked) || CGRectIsEmpty(rect)) return rect;
            CGRect all = bounds;
            all.size.height = 1e5;
            all = ((CGRect (*)(id, SEL, CGRect, NSInteger))was)(self, part, all, lines);
            const CGSize whole = labelSizeOfThen(self, CGSizeMake(rect.size.width, all.size.height));
            rect.size.width = whole.width;
            rect.size.height = std::min(whole.height, bounds.size.height);
            // What the bounds do not hold is as far above them as below.
            if (whole.height > bounds.size.height && guestLinkedSdkTold() < 7.0)
                rect.origin.y = std::max(0.0, bounds.origin.y + (bounds.size.height - whole.height) / 2);
            return rect;
        }));
    }
}

static void installTheErasTextSizes(void) {
    installTheErasStringSizes();
    installTheErasLabelSizes();
}

}  // namespace
#endif
