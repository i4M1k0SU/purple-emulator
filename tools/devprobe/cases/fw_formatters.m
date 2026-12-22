// Dates and numbers as ICU writes and reads them (behaviour): NSDateFormatter
// of every date and time style, of set patterns and of templates, and
// NSNumberFormatter of every style, each in en_US_POSIX, en_US and ja_JP at
// GMT -- the owner's own locale and zone are never used -- and which strings
// a formatter reads back. An ICU of today writes some of these otherwise (a
// narrow no-break space before AM and PM, among others), and an app that
// reads back what it wrote, or a fixed form it was given, gets nil where it
// did not.
//
// Two instants: DPFixedDate() (2010-06-07 12:34:56 UTC, a Monday afternoon)
// and 2010-01-02 03:04:05.678 UTC (a Saturday morning, in week 53 of 2009).
// Lines fw.formatters.<what>.

#import "fw_common.h"

static NSArray *locales(void) { return @[ @"en_US_POSIX", @"en_US", @"ja_JP" ]; }

static NSDate *secondDate(void) { return [NSDate dateWithTimeIntervalSince1970:1262401445.678]; }

static NSDateFormatter *formatter(NSString *locale) {
    NSDateFormatter *f = [NSDateFormatter new];
    f.locale = [[NSLocale alloc] initWithLocaleIdentifier:locale];
    f.timeZone = DPTimeZoneGMT();
    return f;
}

static const NSDateFormatterStyle styles[] = {NSDateFormatterNoStyle, NSDateFormatterShortStyle,
                                              NSDateFormatterMediumStyle, NSDateFormatterLongStyle,
                                              NSDateFormatterFullStyle};
static const char *const styleNames[] = {"none", "short", "medium", "long", "full"};

DP_CASE(fw_date_styles, behaviour) {
    DPWithFixedConditions(^{
        for (NSString *locale in locales()) {
            NSArray *dates = @[ @"2010-06-07T12:34:56Z", DPFixedDate(), @"2010-01-02T03:04:05.678Z", secondDate() ];
            for (NSUInteger di = 0; di + 1 < dates.count; di += 2) {
                NSString *name = [NSString stringWithFormat:@"fw.formatters.dateStyles.%@.%@", locale, dates[di]];
                FWTry(c, name.UTF8String, ^{
                    NSDateFormatter *f = formatter(locale);
                    NSMutableArray *out = [NSMutableArray array];
                    for (int d = 0; d < 5; d++)
                        for (int t = 0; t < 5; t++) {
                            if (!d && !t) continue;
                            f.dateStyle = styles[d];
                            f.timeStyle = styles[t];
                            [out addObject:[NSString stringWithFormat:@"%@:%@",
                                                                      DPJStr([NSString stringWithFormat:@"%s/%s", styleNames[d], styleNames[t]]),
                                                                      DPJStr([f stringFromDate:dates[di + 1]])]];
                        }
                    DPReport(c, name.UTF8String, YES, nil, [NSString stringWithFormat:@"{%@}", [out componentsJoinedByString:@","]]);
                });
            }
            NSString *name = [NSString stringWithFormat:@"fw.formatters.dateStylePatterns.%@", locale];
            FWTry(c, name.UTF8String, ^{
                NSDateFormatter *f = formatter(locale);
                NSMutableArray *out = [NSMutableArray array];
                for (int d = 0; d < 5; d++)
                    for (int t = 0; t < 5; t++) {
                        if (!d && !t) continue;
                        f.dateStyle = styles[d];
                        f.timeStyle = styles[t];
                        [out addObject:[NSString stringWithFormat:@"%@:%@",
                                                                  DPJStr([NSString stringWithFormat:@"%s/%s", styleNames[d], styleNames[t]]),
                                                                  DPJStr(f.dateFormat)]];
                    }
                DPReport(c, name.UTF8String, YES, nil,
                         DPJObject(@"patterns", [NSString stringWithFormat:@"{%@}", [out componentsJoinedByString:@","]],
                                   @"calendar", DPJStr(f.calendar.calendarIdentifier), @"AMSymbol", DPJStr(f.AMSymbol),
                                   @"PMSymbol", DPJStr(f.PMSymbol), @"firstWeekday", DPJUInt(f.calendar.firstWeekday),
                                   @"lenient", DPJBool(f.lenient), @"twoDigitStartDate", FWJMasked(f.twoDigitStartDate.description),
                                   nil));
            });
        }
    });
}

static NSArray *patterns(void) {
    return @[ @"h:mm a", @"EEE, dd MMM yyyy HH:mm:ss Z", @"yyyy-MM-dd'T'HH:mm:ssZZZZZ", @"yyyy-MM-dd'T'HH:mm:ss.SSS'Z'",
              @"YYYY-ww", @"yyyy MMMM EEEE", @"G y", @"zzz", @"zzzz", @"Z", @"ZZZZ", @"x", @"a", @"MMMMM EEEEE", @"D",
              @"Q QQQ QQQQ", @"k K H h", @"SSSS", @"yyyy年M月d日(E)", @"''", @"'it''s' a" ];
}

DP_CASE(fw_date_patterns, behaviour) {
    DPWithFixedConditions(^{
        for (NSString *locale in locales()) {
            NSString *name = [NSString stringWithFormat:@"fw.formatters.datePatterns.%@", locale];
            FWTry(c, name.UTF8String, ^{
                NSDateFormatter *f = formatter(locale);
                NSMutableArray *out = [NSMutableArray array];
                for (NSString *p in patterns()) {
                    f.dateFormat = p;
                    [out addObject:[NSString stringWithFormat:@"%@:%@", DPJStr(p),
                                                              DPJArray(@[ DPJStr([f stringFromDate:DPFixedDate()]),
                                                                          DPJStr([f stringFromDate:secondDate()]) ])]];
                }
                DPReport(c, name.UTF8String, YES, nil, [NSString stringWithFormat:@"{%@}", [out componentsJoinedByString:@","]]);
            });
            NSString *tname = [NSString stringWithFormat:@"fw.formatters.dateFormatFromTemplate.%@", locale];
            FWTry(c, tname.UTF8String, ^{
                NSLocale *l = [[NSLocale alloc] initWithLocaleIdentifier:locale];
                NSMutableArray *out = [NSMutableArray array];
                for (NSString *t in @[ @"yMMMd", @"jm", @"Hm", @"hm", @"yMd", @"MMMMEEEEd", @"jms", @"yQQQ" ])
                    [out addObject:[NSString stringWithFormat:@"%@:%@", DPJStr(t),
                                                              DPJStr([NSDateFormatter dateFormatFromTemplate:t options:0 locale:l])]];
                DPReport(c, tname.UTF8String, YES, nil, [NSString stringWithFormat:@"{%@}", [out componentsJoinedByString:@","]]);
            });
        }
    });
}

// What a formatter reads: a time with a plain space and with U+202F before
// PM, RFC 822 with an offset and with GMT, ISO 8601 with Z and with an
// offset, a date out of range, and two-digit years.
DP_CASE(fw_date_parsing, behaviour) {
    DPWithFixedConditions(^{
        NSArray *cases = @[
            @"h:mm a", @"1:23 PM", @"h:mm a", @"1:23 PM", @"h:mm a", @"1:23 pm", @"h:mm a", @"13:23 PM",
            @"EEE, dd MMM yyyy HH:mm:ss Z", @"Mon, 07 Jun 2010 12:34:56 +0000",
            @"EEE, dd MMM yyyy HH:mm:ss Z", @"Mon, 07 Jun 2010 12:34:56 GMT",
            @"EEE, dd MMM yyyy HH:mm:ss zzz", @"Mon, 07 Jun 2010 12:34:56 GMT",
            @"EEE, dd MMM yyyy HH:mm:ss Z", @"Tue, 07 Jun 2010 12:34:56 +0000",
            @"yyyy-MM-dd'T'HH:mm:ssZZZZZ", @"2010-06-07T12:34:56Z",
            @"yyyy-MM-dd'T'HH:mm:ssZZZZZ", @"2010-06-07T21:34:56+09:00",
            @"yyyy-MM-dd'T'HH:mm:ssZ", @"2010-06-07T12:34:56Z",
            @"yyyy-MM-dd'T'HH:mm:ss.SSSZ", @"2010-06-07T12:34:56.789+0000",
            @"yyyy-MM-dd", @"2010-02-30", @"yyyy-MM-dd", @"2010-6-7", @"yyyy-MM-dd", @"2010-06-07 extra",
            @"yy-MM-dd", @"49-01-01", @"yy-MM-dd", @"50-01-01", @"yyyy/MM/dd HH:mm", @"2010/06/07 24:00",
        ];
        for (NSString *locale in locales()) {
            NSString *name = [NSString stringWithFormat:@"fw.formatters.dateFromString.%@", locale];
            FWTry(c, name.UTF8String, ^{
                NSDateFormatter *f = formatter(locale);
                NSMutableArray *out = [NSMutableArray array];
                for (NSUInteger i = 0; i + 1 < cases.count; i += 2) {
                    f.dateFormat = cases[i];
                    f.lenient = NO;
                    NSDate *d = [f dateFromString:cases[i + 1]];
                    f.lenient = YES;
                    NSDate *lenient = [f dateFromString:cases[i + 1]];
                    [out addObject:DPJObject(@"pattern", DPJStr(cases[i]), @"string", DPJStr(cases[i + 1]),
                                             @"strict", d ? DPJDouble(d.timeIntervalSince1970) : @"null",
                                             @"lenient", lenient ? DPJDouble(lenient.timeIntervalSince1970) : @"null", nil)];
                }
                DPReport(c, name.UTF8String, YES, nil, DPJArray(out));
            });
        }
    });
}

DP_CASE(fw_number_styles, behaviour) {
    const NSNumberFormatterStyle numberStyles[] = {NSNumberFormatterNoStyle, NSNumberFormatterDecimalStyle,
                                             NSNumberFormatterCurrencyStyle, NSNumberFormatterPercentStyle,
                                             NSNumberFormatterScientificStyle, NSNumberFormatterSpellOutStyle};
    NSString *const numberStyleNames[] = {@"none", @"decimal", @"currency", @"percent", @"scientific", @"spellOut"};
    NSArray *numbers = @[ @1234567.891, @(-0.5), @0, @0.125, @2.5, @3.5, @1e21, @(-1234), @(NAN), @(INFINITY) ];
    for (NSString *locale in locales()) {
        for (int s = 0; s < 6; s++) {
            NSString *name = [NSString stringWithFormat:@"fw.formatters.numberStyle.%@.%@", locale, numberStyleNames[s]];
            const NSNumberFormatterStyle style = numberStyles[s];
            FWTry(c, name.UTF8String, ^{
                NSNumberFormatter *f = [NSNumberFormatter new];
                f.locale = [[NSLocale alloc] initWithLocaleIdentifier:locale];
                f.numberStyle = style;
                NSMutableArray *out = [NSMutableArray array];
                for (NSNumber *n in numbers) [out addObject:DPJStr([f stringFromNumber:n])];
                DPReport(c, name.UTF8String, YES, nil,
                         DPJObject(@"strings", DPJArray(out), @"positiveFormat", DPJStr(f.positiveFormat),
                                   @"negativeFormat", DPJStr(f.negativeFormat), @"minimumFractionDigits",
                                   DPJUInt(f.minimumFractionDigits), @"maximumFractionDigits", DPJUInt(f.maximumFractionDigits),
                                   @"roundingMode", DPJInt(f.roundingMode), @"usesGroupingSeparator",
                                   DPJBool(f.usesGroupingSeparator), @"groupingSeparator", DPJStr(f.groupingSeparator),
                                   @"decimalSeparator", DPJStr(f.decimalSeparator), @"currencyCode", DPJStr(f.currencyCode),
                                   @"currencySymbol", DPJStr(f.currencySymbol), @"percentSymbol", DPJStr(f.percentSymbol),
                                   @"notANumberSymbol", DPJStr(f.notANumberSymbol),
                                   @"positiveInfinitySymbol", DPJStr(f.positiveInfinitySymbol), nil));
            });
        }
        NSString *name = [NSString stringWithFormat:@"fw.formatters.numberFromString.%@", locale];
        FWTry(c, name.UTF8String, ^{
            NSNumberFormatter *decimal = [NSNumberFormatter new];
            decimal.locale = [[NSLocale alloc] initWithLocaleIdentifier:locale];
            decimal.numberStyle = NSNumberFormatterDecimalStyle;
            NSNumberFormatter *currency = [NSNumberFormatter new];
            currency.locale = decimal.locale;
            currency.numberStyle = NSNumberFormatterCurrencyStyle;
            NSMutableArray *out = [NSMutableArray array];
            for (NSString *s in @[ @"1,234.5", @"1234.5", @"1.234,5", @" 12", @"12 ", @"1e3", @"-0", @"¥1,235", @"￥1,235",
                                   @"$1,234.50", @"12%", @"", @"abc", @"0x10" ]) {
                NSNumber *d = [decimal numberFromString:s], *cur = [currency numberFromString:s];
                [out addObject:[NSString stringWithFormat:@"%@:%@", DPJStr(s),
                                                          DPJObject(@"decimal", d ? DPJDouble(d.doubleValue) : @"null",
                                                                    @"currency", cur ? DPJDouble(cur.doubleValue) : @"null", nil)]];
            }
            DPReport(c, name.UTF8String, YES, nil, [NSString stringWithFormat:@"{%@}", [out componentsJoinedByString:@","]]);
        });
    }
    FWTry(c, "fw.formatters.localizedStringFromNumber", ^{
        // +localizedStringFromNumber: uses the owner's locale; its form alone
        // is said.
        DPReport(c, "fw.formatters.localizedStringFromNumber", YES, nil,
                 DPJMasked([NSNumberFormatter localizedStringFromNumber:@1234.5 numberStyle:NSNumberFormatterDecimalStyle]));
    });
}
