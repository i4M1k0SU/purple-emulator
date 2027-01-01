// What a string, a list and a data answer for a place before their first.
//
//   fw.before.char.<kind>     -characterAtIndex: at -1, -2, the length and one past it
//   fw.before.range.<call>    a range that begins at -1, by kind of string
//   fw.before.c.<kind>        CFStringGetCharacterAtIndex at -1, CFStringGetCharacters from -1
//   fw.before.change.<call>   the same of a string that can be changed, and what it holds then
//   fw.before.list.<call>     the same of a list
//   fw.before.data.<call>     the same of a data
//
// A place is an NSUInteger, and -1 of it the largest there is. Whether that is refused is
// decided by whoever compares it with the length: as the signed number it is not, for it is
// less than the length, and a range of one from there ends at nought. An app whose loop looks
// at the character before the one it is at asks for it with its first.
#import <Foundation/Foundation.h>
#import "fw_common.h"
#import "runner.h"

// What BODY answered, or the name of what it raised.
static NSString *said(NSString *(^body)(void)) {
    @try {
        NSString *const s = body();
        return s ?: @"nil";
    } @catch (NSException *e) {
        return [@"raised " stringByAppendingString:e.name];
    }
}

static const NSUInteger kBefore = (NSUInteger)-1;

static void characters(DPCase *c, NSString *kind, NSString *s) {
    NSString *(^const at)(NSUInteger) = ^(NSUInteger i) {
        return said(^{ return [NSString stringWithFormat:@"%u", (unsigned)[s characterAtIndex:i]]; });
    };
    DPReport(c, [@"fw.before.char." stringByAppendingString:kind].UTF8String, YES, nil,
             FWJStrs(@[at(kBefore), at(kBefore - 1), at(s.length), at(s.length + 1)]));
}

DP_CASE(fw_string_before, device) {
    NSString *const utf = @"\u65e5\u672c\u8a9e";
    characters(c, @"literal", @"a literal of some length");
    characters(c, @"format", [NSString stringWithFormat:@"%@ %d", @"made by a format", 7]);
    characters(c, @"from", [[NSString stringWithFormat:@"%@ %d", @"made by a format", 7] substringFromIndex:5]);
    characters(c, @"to", [[NSString stringWithFormat:@"%@ %d", @"made by a format", 7] substringToIndex:5]);
    characters(c, @"bytes", [[NSString alloc] initWithBytes:"some bytes" length:10 encoding:NSUTF8StringEncoding]);
    characters(c, @"short", [NSString stringWithFormat:@"%d", 7]);
    characters(c, @"mutable", [NSMutableString stringWithString:@"one that can be changed"]);
    characters(c, @"empty", @"");
    characters(c, @"wide", [NSString stringWithFormat:@"%@%d", utf, 7]);
    characters(c, @"wide.mutable", [NSMutableString stringWithString:utf]);
    characters(c, @"255", [@"" stringByPaddingToLength:255 withString:@"long " startingAtIndex:0]);
    characters(c, @"256", [@"" stringByPaddingToLength:256 withString:@"long " startingAtIndex:0]);
    characters(c, @"accented", [NSString stringWithFormat:@"caf%C and more", (unichar)0xe9]);
}

// By itself: it has no characters at all to lie before, and the phone's process ends of it.
DP_CASE(fw_character_before_nothing, device) { characters(c, @"empty.mutable", [NSMutableString string]); }

static void ranges(DPCase *c, NSString *kind, NSString *s) {
    void (^const tell)(NSString *, NSString *(^)(NSRange)) = ^(NSString *call, NSString *(^body)(NSRange)) {
        NSMutableArray *const all = [NSMutableArray array];
        for (NSNumber *n in @[@0, @1, @2])
            [all addObject:said(^{ return body(NSMakeRange(kBefore, n.unsignedIntegerValue)); })];
        DPReport(c, [NSString stringWithFormat:@"fw.before.range.%@.%@", call, kind].UTF8String, YES, nil, FWJStrs(all));
    };
    tell(@"get", ^(NSRange r) {
        unichar b[4] = {7, 7, 7, 7};
        [s getCharacters:b range:r];
        return [NSString stringWithFormat:@"%u %u %u", b[0], b[1], b[2]];
    });
    tell(@"sub", ^(NSRange r) {
        NSString *const part = [s substringWithRange:r];
        NSMutableArray *const codes = [NSMutableArray array];
        for (NSUInteger i = 0; i < part.length; i++) [codes addObject:[NSString stringWithFormat:@"%u", [part characterAtIndex:i]]];
        return [codes componentsJoinedByString:@" "];
    });
    tell(@"find", ^(NSRange r) {
        const NSRange hit = [s rangeOfString:@"a" options:0 range:r];
        return [NSString stringWithFormat:@"%d %u", (int)hit.location, (unsigned)hit.length];
    });
    tell(@"replaced", ^(NSRange r) {
        return [NSString stringWithFormat:@"%u long", (unsigned)[s stringByReplacingCharactersInRange:r withString:@"-"].length];
    });
}

DP_CASE(fw_range_before, device) {
    ranges(c, @"narrow", [NSString stringWithFormat:@"%@ %d", @"made by a format", 7]);
    ranges(c, @"wide", [NSString stringWithFormat:@"%@%d", @"\u65e5\u672c\u8a9e", 7]);
    NSString *const s = [NSString stringWithFormat:@"%@ %d", @"made by a format", 7];
    DPReport(c, "fw.before.range.from", YES, nil, DPJStr(said(^{ return [s substringFromIndex:kBefore]; })));
    DPReport(c, "fw.before.range.to", YES, nil,
             DPJStr(said(^{ return [NSString stringWithFormat:@"%u long", (unsigned)[s substringToIndex:kBefore].length]; })));
}

// CoreFoundation's own two, which checked no place at all.
static void functions(DPCase *c, NSString *kind, NSString *s) {
    DPReport(c, [@"fw.before.c." stringByAppendingString:kind].UTF8String, YES, nil, FWJStrs(@[
                 said(^{ return [NSString stringWithFormat:@"%u", CFStringGetCharacterAtIndex((__bridge CFStringRef)s, -1)]; }),
                 said(^{
                     UniChar b[4] = {7, 7, 7, 7};
                     CFStringGetCharacters((__bridge CFStringRef)s, CFRangeMake(-1, 2), b);
                     return [NSString stringWithFormat:@"%u %u %u", b[0], b[1], b[2]];
                 }),
             ]));
}
DP_CASE(fw_function_before, device) {
    functions(c, @"narrow", [NSString stringWithFormat:@"%@ %d", @"made by a format", 7]);
    functions(c, @"mutable", [NSMutableString stringWithString:@"one that can be changed"]);
    functions(c, @"wide", [NSString stringWithFormat:@"%@%d", @"\u65e5\u672c\u8a9e", 7]);
    functions(c, @"long", [@"" stringByPaddingToLength:300 withString:@"long " startingAtIndex:0]);
}

// Each of these in a case of its own: one that is not refused writes before the characters.
static void change(DPCase *c, const char *name, NSString *from, void (^body)(NSMutableString *)) {
    NSMutableString *const m = [NSMutableString stringWithString:from];
    DPReport(c, name, YES, nil, DPJStr(said(^{
                 body(m);
                 return [NSString stringWithFormat:@"%u: %@", (unsigned)m.length, m];
             })));
}
DP_CASE(fw_delete_before_empty, device) {
    change(c, "fw.before.change.delete.empty", @"", ^(NSMutableString *m) { [m deleteCharactersInRange:NSMakeRange(kBefore, 1)]; });
}
DP_CASE(fw_delete_before_some, device) {
    change(c, "fw.before.change.delete.some", @"abcdef", ^(NSMutableString *m) { [m deleteCharactersInRange:NSMakeRange(kBefore, 1)]; });
}
DP_CASE(fw_replace_before, device) {
    change(c, "fw.before.change.replace", @"abcdef", ^(NSMutableString *m) {
        [m replaceCharactersInRange:NSMakeRange(kBefore, 1) withString:@"-"];
    });
}
DP_CASE(fw_insert_before, device) {
    change(c, "fw.before.change.insert", @"abcdef", ^(NSMutableString *m) { [m insertString:@"-" atIndex:kBefore]; });
}

DP_CASE(fw_list_before, device) {
    NSArray *const a = @[@"one", @"two", @"three"];
    NSMutableArray *const m = [NSMutableArray arrayWithArray:a];
    const NSRange r = NSMakeRange(kBefore, 1);
    DPReport(c, "fw.before.list.at", YES, nil, DPJStr(said(^{ return [[a objectAtIndex:kBefore] description]; })));
    DPReport(c, "fw.before.list.at.mutable", YES, nil, DPJStr(said(^{ return [[m objectAtIndex:kBefore] description]; })));
    DPReport(c, "fw.before.list.sub", YES, nil,
             DPJStr(said(^{ return [NSString stringWithFormat:@"%u", (unsigned)[a subarrayWithRange:r].count]; })));
    DPReport(c, "fw.before.list.remove", YES, nil, DPJStr(said(^{
                 [m removeObjectsInRange:r];
                 return [NSString stringWithFormat:@"%u", (unsigned)m.count];
             })));
}

DP_CASE(fw_data_before, device) {
    NSData *const d = [NSData dataWithBytes:"abcdef" length:6];
    const NSRange r = NSMakeRange(kBefore, 1);
    DPReport(c, "fw.before.data.sub", YES, nil,
             DPJStr(said(^{ return [NSString stringWithFormat:@"%u", (unsigned)[d subdataWithRange:r].length]; })));
    DPReport(c, "fw.before.data.get", YES, nil, DPJStr(said(^{
                 unsigned char b[2] = {7, 7};
                 [d getBytes:b range:r];
                 return [NSString stringWithFormat:@"%u %u", b[0], b[1]];
             })));
}
