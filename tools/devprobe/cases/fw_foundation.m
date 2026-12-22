// Foundation's text of values (behaviour): what -description, -stringValue,
// NSJSONSerialization and NSPropertyListSerialization write for a number, a
// data, a collection and the other values an app turned into text -- a score
// shown, a device token made hex from -[NSData description], a save file, a
// signature over JSON -- and what the readers make of text. The class a
// value says it is, which an app asking isKindOfClass: by name sees, is
// among them.
//
// Lines fw.foundation.<what>.<value>; each value is said as the system wrote
// it, with any address in it taken out (FWMask). An empty collection is made
// by +array and +dictionary, never by @[] or @{}: today's clang compiles
// those to __NSArray0__ and __NSDictionary0__, which iOS 9's Foundation does
// not export, and the launch would end at dyld.

#import <UIKit/UIKit.h>
#include <float.h>
#include <limits.h>
#include <math.h>

#import "fw_common.h"

// Named numbers: the name a line is said under, and the number.
static NSArray *numbers(void) {
    return @[
        @"0.1", @(0.1), @"0.1f", @(0.1f), @"0.1+0.2", @(0.1 + 0.2), @"1/3", @(1.0 / 3), @"1/3f", @(1.0f / 3),
        @"1e21", @(1e21), @"1e16", @(1e16), @"1e15", @(1e15), @"1e-7", @(1e-7), @"100.0", @(100.0),
        @"100.0f", @(100.0f), @"-0.0", @(-0.0), @"nan", @(NAN), @"inf", @(INFINITY), @"-inf", @(-INFINITY),
        @"FLT_MAX", @(FLT_MAX), @"DBL_MAX", @(DBL_MAX), @"DBL_MIN", @(DBL_MIN), @"12345.678f", @(12345.678f),
        @"16777217.0", @(16777217.0), @"0.5", @(0.5), @"LLONG_MAX", @(LLONG_MAX), @"LLONG_MIN", @(LLONG_MIN),
        @"ULLONG_MAX", @(ULLONG_MAX), @"UINT_MAX", @(UINT_MAX), @"INT_MIN", @(INT_MIN), @"-1", @(-1),
        @"YES", @YES, @"NO", @NO, @"char65", @((char)65), @"uchar200", @((unsigned char)200),
        @"short-5", @((short)-5)
    ];
}

DP_CASE(fw_number_descriptions, behaviour) {
    NSArray *list = numbers();
    NSLocale *fr = [[NSLocale alloc] initWithLocaleIdentifier:@"fr_FR"];
    for (NSUInteger i = 0; i + 1 < list.count; i += 2) {
        NSString *label = list[i];
        NSNumber *n = list[i + 1];
        NSString *name = [NSString stringWithFormat:@"fw.foundation.NSNumber.description:%@", label];
        FWTry(c, name.UTF8String, ^{
            DPReport(c, name.UTF8String, YES, nil,
                     DPJObject(@"description", DPJStr(n.description), @"stringValue", DPJStr(n.stringValue),
                               @"format", DPJStr([NSString stringWithFormat:@"%@", n]),
                               @"inArray", DPJStr(@[ n ].description),
                               @"fr_FR", DPJStr([n descriptionWithLocale:fr]),
                               @"objCType", DPJCStr(n.objCType), @"class", FWJClass(n), nil));
        });
    }
}

DP_CASE(fw_decimal_numbers, behaviour) {
    NSArray *strings = @[ @"0.1", @"123.4500", @"-0", @"1e-5", @"12345678901234567890123456789012345678",
                          @"abc", @"1,5", @"  7" ];
    for (NSString *s in strings) {
        NSString *name = [NSString stringWithFormat:@"fw.foundation.NSDecimalNumber.decimalNumberWithString:%@", s];
        FWTry(c, name.UTF8String, ^{
            NSDecimalNumber *d = [NSDecimalNumber decimalNumberWithString:s];
            DPReport(c, name.UTF8String, YES, nil,
                     DPJObject(@"stringValue", DPJStr(d.stringValue), @"description", DPJStr(d.description),
                               @"double", DPJDouble(d.doubleValue), @"objCType", DPJCStr(d.objCType), nil));
        });
    }
    NSArray *made = @[
        @"initWithDouble:0.1", ^{ return [[NSDecimalNumber alloc] initWithDouble:0.1]; },
        @"initWithFloat:0.1f", ^{ return [[NSDecimalNumber alloc] initWithFloat:0.1f]; },
        @"decimalNumberWithMantissa:12345exponent:-2", ^{
            return [NSDecimalNumber decimalNumberWithMantissa:12345 exponent:-2 isNegative:NO];
        },
        @"1/3", ^{ return [[NSDecimalNumber one] decimalNumberByDividingBy:
                                                     [NSDecimalNumber decimalNumberWithString:@"3"]]; },
        @"2/3.roundedTo2", ^{
            NSDecimalNumberHandler *h = [NSDecimalNumberHandler decimalNumberHandlerWithRoundingMode:NSRoundPlain
                                                                                               scale:2
                                                                                    raiseOnExactness:NO
                                                                                     raiseOnOverflow:NO
                                                                                    raiseOnUnderflow:NO
                                                                                 raiseOnDivideByZero:NO];
            return [[NSDecimalNumber decimalNumberWithString:@"2"]
                decimalNumberByDividingBy:[NSDecimalNumber decimalNumberWithString:@"3"]
                             withBehavior:h];
        },
    ];
    for (NSUInteger i = 0; i + 1 < made.count; i += 2) {
        NSString *name = [NSString stringWithFormat:@"fw.foundation.NSDecimalNumber.%@", made[i]];
        NSDecimalNumber * (^make)(void) = made[i + 1];
        FWTry(c, name.UTF8String, ^{
            NSDecimalNumber *d = make();
            DPReport(c, name.UTF8String, YES, nil,
                     DPJObject(@"stringValue", DPJStr(d.stringValue), @"double", DPJDouble(d.doubleValue), nil));
        });
    }
}

DP_CASE(fw_data_descriptions, behaviour) {
    const NSUInteger lengths[] = {0, 1, 4, 5, 32, 100};
    for (size_t i = 0; i < sizeof lengths / sizeof lengths[0]; i++) {
        NSMutableData *d = [NSMutableData dataWithLength:lengths[i]];
        uint8_t *p = d.mutableBytes;
        for (NSUInteger j = 0; j < lengths[i]; j++) p[j] = (uint8_t)(j * 7 + 1);
        const char *name = [NSString stringWithFormat:@"fw.foundation.NSData.description:%lu",
                                                      (unsigned long)lengths[i]].UTF8String;
        FWTry(c, name, ^{
            NSData *immutable = [NSData dataWithData:d];
            DPReport(c, name, YES, nil,
                     DPJObject(@"description", DPJStr(immutable.description), @"mutable", DPJStr(d.description),
                               @"class", FWJClass(immutable), nil));
        });
    }
    FWTry(c, "fw.foundation.NSData.base64:5", ^{
        NSData *d = [NSData dataWithBytes:"\x01\x08\x0f\xfe\xff" length:5];
        DPReport(c, "fw.foundation.NSData.base64:5", YES, nil,
                 DPJObject(@"base64", DPJStr([d base64EncodedStringWithOptions:0]),
                           @"lineLength64", DPJStr([[NSMutableData dataWithLength:60]
                                                base64EncodedStringWithOptions:NSDataBase64Encoding64CharacterLineLength]),
                           nil));
    });
}

static void collection(DPCase *c, NSString *what, id (^make)(void)) {
    NSString *name = [@"fw.foundation.description." stringByAppendingString:what];
    FWTry(c, name.UTF8String, ^{
        id o = make();
        NSString *indented = [o respondsToSelector:@selector(descriptionWithLocale:indent:)]
                                 ? [o descriptionWithLocale:nil indent:1]
                                 : nil;
        DPReport(c, name.UTF8String, YES, nil,
                 DPJObject(@"description", FWJMasked([o description]), @"indent1", FWJMasked(indented),
                           @"class", FWJClass(o), nil));
    });
}

DP_CASE(fw_collection_descriptions, behaviour) {
    collection(c, @"array.mixed", ^id {
        return @[ @1, @"a", @"a b", @"", @"a\"b", @"日本", @"x\ny", @(0.5), FWNull(), @[ @1, @[ @2 ] ],
                  @{@"k" : @"v"}, [NSData dataWithBytes:"\x01\x02" length:2], @"a-b_c.d", @"$x", @"1abc" ];
    });
    collection(c, @"array.empty", ^id { return [NSArray array]; });
    collection(c, @"array.emptyMutable", ^id { return [NSMutableArray array]; });
    collection(c, @"dictionary.empty", ^id { return [NSDictionary dictionary]; });
    collection(c, @"dictionary.stringKeys", ^id {
        return @{@"b" : @1, @"a" : @2, @"10" : @3, @"9" : @4, @"aa" : @5, @"B" : @6, @"_" : @7, @"日本" : @8,
                 @"a b" : @9};
    });
    collection(c, @"dictionary.mixedKeys", ^id { return @{@1 : @"number", @"1" : @"string", @2.5 : @"real"}; });
    collection(c, @"dictionary.nested", ^id {
        return @{@"list" : @[ @{@"inner" : @[ @1, @"two" ]}, [NSArray array] ]};
    });
    collection(c, @"set", ^id { return [FWClass(@"NSSet") setWithArray:@[ @"c", @"a", @"b" ]]; });
    collection(c, @"orderedSet", ^id { return [NSOrderedSet orderedSetWithArray:@[ @"c", @"a", @"b" ]]; });
    collection(c, @"countedSet", ^id { return [NSCountedSet setWithArray:@[ @"x", @"x", @"y" ]]; });
    collection(c, @"indexSet", ^id {
        NSMutableIndexSet *s = [NSMutableIndexSet indexSetWithIndexesInRange:NSMakeRange(2, 3)];
        [s addIndex:9];
        return s;
    });
}

static void described(DPCase *c, NSString *what, id (^make)(void)) {
    NSString *name = [@"fw.foundation.description." stringByAppendingString:what];
    FWTry(c, name.UTF8String, ^{
        id o = make();
        DPReport(c, name.UTF8String, YES, nil,
                 DPJObject(@"description", FWJMasked([o description]), @"class", FWJClass(o), nil));
    });
}

DP_CASE(fw_value_descriptions, behaviour) {
    described(c, @"NSValue.CGRect", ^id { return [NSValue valueWithCGRect:CGRectMake(1.5, 2, 3, 4)]; });
    described(c, @"NSValue.CGPoint", ^id { return [NSValue valueWithCGPoint:CGPointMake(1.5, -2)]; });
    described(c, @"NSValue.CGSize", ^id { return [NSValue valueWithCGSize:CGSizeMake(0.1, 1e6)]; });
    described(c, @"NSValue.CGAffineTransform", ^id {
        return [NSValue valueWithCGAffineTransform:CGAffineTransformMake(1, 2, 3, 4, 5, 6)];
    });
    described(c, @"NSValue.UIEdgeInsets", ^id { return [NSValue valueWithUIEdgeInsets:UIEdgeInsetsMake(1, 2, 3, 4)]; });
    described(c, @"NSValue.NSRange", ^id { return [NSValue valueWithRange:NSMakeRange(3, 4)]; });
    described(c, @"NSValue.struct", ^id {
        struct {
            int a;
            float b;
        } s = {1, 1.5f};
        return [NSValue valueWithBytes:&s objCType:@encode(typeof(s))];
    });
    described(c, @"NSIndexPath.row1section2", ^id { return [NSIndexPath indexPathForRow:1 inSection:2]; });
    described(c, @"NSIndexPath.three", ^id {
        const NSUInteger idx[] = {4, 0, 7};
        return [NSIndexPath indexPathWithIndexes:idx length:3];
    });
    described(c, @"NSDate.fixed", ^id { return DPFixedDate(); });
    described(c, @"NSDate.distantPast", ^id { return [NSDate distantPast]; });
    described(c, @"NSDate.distantFuture", ^id { return [NSDate distantFuture]; });
    described(c, @"NSDate.fixed+0.25", ^id { return [DPFixedDate() dateByAddingTimeInterval:0.25]; });
    described(c, @"NSNull", ^id { return FWNull(); });
    described(c, @"NSObject", ^id { return [NSObject new]; });
    described(c, @"NSError.withDescription", ^id {
        return [NSError errorWithDomain:@"devprobe" code:42 userInfo:@{NSLocalizedDescriptionKey : @"desc"}];
    });
    described(c, @"NSError.plain", ^id { return [NSError errorWithDomain:@"devprobe" code:42 userInfo:nil]; });
    described(c, @"NSError.cocoa4", ^id { return [NSError errorWithDomain:NSCocoaErrorDomain code:4 userInfo:nil]; });
    described(c, @"NSAttributedString", ^id {
        return [[NSAttributedString alloc] initWithString:@"ab" attributes:@{@"k" : @1}];
    });
    described(c, @"NSException", ^id { return [FWClass(@"NSException") exceptionWithName:@"N" reason:@"r" userInfo:nil]; });

    FWTry(c, "fw.foundation.NSError.localizedDescription", ^{
        NSError *e = [NSError errorWithDomain:@"devprobe" code:42 userInfo:nil];
        NSError *cocoa = [NSError errorWithDomain:NSCocoaErrorDomain code:4 userInfo:nil];
        NSError *posix = [NSError errorWithDomain:NSPOSIXErrorDomain code:2 userInfo:nil];
        DPReport(c, "fw.foundation.NSError.localizedDescription", YES, nil,
                 DPJObject(@"devprobe42", DPJStr(e.localizedDescription), @"cocoa4", DPJStr(cocoa.localizedDescription),
                           @"posix2", DPJStr(posix.localizedDescription),
                           @"posix2.failureReason", DPJStr(posix.localizedFailureReason), nil));
    });
    FWTry(c, "fw.foundation.NSStringFrom", ^{
        DPReport(c, "fw.foundation.NSStringFrom", YES, nil,
                 DPJObject(@"CGRect", DPJStr(NSStringFromCGRect(CGRectMake(1.5, 2, 3, 4))),
                           @"CGPoint", DPJStr(NSStringFromCGPoint(CGPointMake(0.1, -2))),
                           @"CGSize", DPJStr(NSStringFromCGSize(CGSizeMake(1e6, 1e-6))),
                           @"CGAffineTransform", DPJStr(NSStringFromCGAffineTransform(CGAffineTransformMakeRotation(1))),
                           @"UIEdgeInsets", DPJStr(NSStringFromUIEdgeInsets(UIEdgeInsetsMake(1, 2, 3, 4))),
                           @"NSRange", DPJStr(NSStringFromRange(NSMakeRange(3, 4))),
                           @"CGRectFromString", DPJRect(CGRectFromString(@"{{1, 2}, {3, 4}}")),
                           @"CGRectFromString.loose", DPJRect(CGRectFromString(@"1 2 3 4")), nil));
    });
}

// URLs: what is made of a string with characters a URL may not hold, and how
// a made one describes itself.
DP_CASE(fw_url_descriptions, behaviour) {
    NSArray *strings = @[ @"http://example.com/a b", @"http://例え.jp/パス", @"http://user@host:8080/p/a.txt?q=1&r=a%20b#f",
                          @"", @"not a url", @"file:///tmp/x", @"http://host/%zz", @"mailto:a@b.c", @"//host/p",
                          @"http://[::1]:80/" ];
    for (NSString *s in strings) {
        NSString *name = [NSString stringWithFormat:@"fw.foundation.NSURL.URLWithString:%@", s];
        FWTry(c, name.UTF8String, ^{
            NSURL *u = [NSURL URLWithString:s];
            DPReport(c, name.UTF8String, u != nil, nil,
                     u ? DPJObject(@"description", DPJStr(u.description), @"absoluteString", DPJStr(u.absoluteString),
                                   @"scheme", DPJStr(u.scheme), @"host", DPJStr(u.host), @"port", DPJStr(u.port.stringValue),
                                   @"path", DPJStr(u.path), @"query", DPJStr(u.query), @"fragment", DPJStr(u.fragment),
                                   @"user", DPJStr(u.user), @"lastPathComponent", DPJStr(u.lastPathComponent), nil)
                       : @"null");
        });
    }
    FWTry(c, "fw.foundation.NSURL.relative", ^{
        NSURL *base = [NSURL URLWithString:@"http://x/a/b"];
        NSURL *u = [NSURL URLWithString:@"../c?d" relativeToURL:base];
        DPReport(c, "fw.foundation.NSURL.relative", YES, nil,
                 DPJObject(@"description", DPJStr(u.description), @"absoluteString", DPJStr(u.absoluteString),
                           @"relativeString", DPJStr(u.relativeString), nil));
    });
    FWTry(c, "fw.foundation.NSURL.fileURLWithPath", ^{
        NSURL *u = [NSURL fileURLWithPath:@"/tmp/a b/日本.txt"];
        NSURL *dir = [NSURL fileURLWithPath:@"/tmp/d" isDirectory:YES];
        DPReport(c, "fw.foundation.NSURL.fileURLWithPath", YES, nil,
                 DPJObject(@"description", DPJStr(u.description), @"path", DPJStr(u.path), @"directory",
                           DPJStr(dir.absoluteString), nil));
    });
    FWTry(c, "fw.foundation.NSString.percentEscapes", ^{
        NSString *s = @"a b&c/日=?";
        DPReport(c, "fw.foundation.NSString.percentEscapes", YES, nil,
                 DPJObject(@"stringByAddingPercentEscapesUsingEncoding",
                           DPJStr([s stringByAddingPercentEscapesUsingEncoding:NSUTF8StringEncoding]),
                           @"URLQueryAllowed",
                           DPJStr([s stringByAddingPercentEncodingWithAllowedCharacters:
                                         [NSCharacterSet URLQueryAllowedCharacterSet]]),
                           @"removing", DPJStr([@"a%20b%zz" stringByRemovingPercentEncoding]),
                           @"replacing", DPJStr([@"a%20b%E6%97%A5" stringByReplacingPercentEscapesUsingEncoding:
                                                                         NSUTF8StringEncoding]),
                           nil));
    });
}

// The class each kind of value is made as.
DP_CASE(fw_value_classes, behaviour) {
    NSArray *values = @[
        @"literalString", ^id { return @"a"; },
        @"formattedString", ^id { return [NSString stringWithFormat:@"%d", 1]; },
        @"shortString", ^id { return [NSString stringWithUTF8String:"abc"]; },
        @"mutableString", ^id { return [@"abc" mutableCopy]; },
        @"copiedMutableString", ^id { return [[@"abc" mutableCopy] copy]; },
        @"emptyArray", ^id { return [NSArray array]; },
        @"oneArray", ^id { return @[ @1 ]; },
        @"twoArray", ^id { return @[ @1, @2 ]; },
        @"mutableArray", ^id { return [NSMutableArray array]; },
        @"emptyDictionary", ^id { return [NSDictionary dictionary]; },
        @"oneDictionary", ^id { return @{@"a" : @1}; },
        @"mutableDictionary", ^id { return [NSMutableDictionary dictionary]; },
        @"number", ^id { return @1; },
        @"bigNumber", ^id { return @(LLONG_MAX); },
        @"realNumber", ^id { return @0.5; },
        @"boolean", ^id { return @YES; },
        @"emptyData", ^id { return [NSData data]; },
        @"data", ^id { return [NSData dataWithBytes:"a" length:1]; },
        @"mutableData", ^id { return [NSMutableData dataWithLength:4]; },
        @"emptySet", ^id { return [FWClass(@"NSSet") set]; },
        @"set", ^id { return [FWClass(@"NSSet") setWithObject:@1]; },
        @"date", ^id { return DPFixedDate(); },
        @"null", ^id { return FWNull(); },
        @"value", ^id { return [NSValue valueWithCGRect:CGRectZero]; },
        @"url", ^id { return [NSURL URLWithString:@"http://x/"]; },
        @"uuid", ^id { return [[NSUUID alloc] initWithUUIDString:@"00000000-0000-0000-0000-000000000001"]; },
    ];
    NSMutableArray *pairs = [NSMutableArray array];
    for (NSUInteger i = 0; i + 1 < values.count; i += 2) {
        id (^make)(void) = values[i + 1];
        NSString *cls = @"null";
        @try {
            cls = FWJClass(make());
        } @catch (NSException *e) {
            cls = DPJStr([@"raised " stringByAppendingString:e.name]);
        }
        [pairs addObject:[NSString stringWithFormat:@"%@:%@", DPJStr(values[i]), cls]];
    }
    DPReport(c, "fw.foundation.classes", YES, nil, [NSString stringWithFormat:@"{%@}", [pairs componentsJoinedByString:@","]]);
}

DP_CASE(fw_string_format, behaviour) {
    FWTry(c, "fw.foundation.NSString.stringWithFormat", ^{
        volatile int wide = 300;
        const char narrowed = (char)wide;
        NSString *s = [NSString stringWithFormat:@"%f|%g|%e|%.0f|%.2f|%5.1f|%-5d|%05d|%x|%X|%o|%c|%%|%lld|%qu|%.3s|%@|%hhd|%C|%g|%g|%.17g|%a",
                                                 1.5, 1e21, 0.000123, 2.5, 2.675, 3.14159, 42, -42, 255u, 255u, 8u, 'A',
                                                 LLONG_MIN, ULLONG_MAX, "abcdef", nil, narrowed, (unichar)0x65E5, 0.1,
                                                 100000.0, 0.1, 1.0];
        DPReport(c, "fw.foundation.NSString.stringWithFormat", YES, nil, DPJStr(s));
    });
    FWTry(c, "fw.foundation.NSString.initWithFormat:locale", ^{
        NSLocale *ja = [[NSLocale alloc] initWithLocaleIdentifier:@"ja_JP"];
        NSLocale *fr = [[NSLocale alloc] initWithLocaleIdentifier:@"fr_FR"];
        DPReport(c, "fw.foundation.NSString.initWithFormat:locale", YES, nil,
                 DPJObject(@"ja_JP", DPJStr([[NSString alloc] initWithFormat:@"%d %.2f %@" locale:ja, 1234567, 1.5, @(2.5)]),
                           @"fr_FR", DPJStr([[NSString alloc] initWithFormat:@"%d %.2f %@" locale:fr, 1234567, 1.5, @(2.5)]), nil));
    });
}

// ------------------------------------------------------------------ JSON

static NSString *dataText(NSData *d) {
    if (!d) return @"null";
    NSString *s = [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding];
    return s ? DPJStr(s) : DPJStr(DPHex(d.bytes, d.length));
}

static NSString *errorJSON(NSError *e) {
    if (!e) return @"null";
    return DPJObject(@"domain", DPJStr(e.domain), @"code", DPJInt(e.code),
                     @"keys", FWJStrs([e.userInfo.allKeys sortedArrayUsingSelector:@selector(compare:)]),
                     @"debug", FWJMasked(e.userInfo[@"NSDebugDescription"]), nil);
}

static void jsonWrite(DPCase *c, NSString *what, id object, NSJSONWritingOptions options) {
    NSString *name = [@"fw.foundation.JSON.write." stringByAppendingString:what];
    FWTry(c, name.UTF8String, ^{
        NSError *e = nil;
        BOOL valid = [NSJSONSerialization isValidJSONObject:object];
        NSData *d = [NSJSONSerialization dataWithJSONObject:object options:options error:&e];
        DPReport(c, name.UTF8String, d != nil, nil,
                 DPJObject(@"valid", DPJBool(valid), @"text", dataText(d), @"error", errorJSON(e), nil));
    });
}

DP_CASE(fw_json_write, behaviour) {
    NSArray *list = @[
        @"0.1", @(0.1), @"0.1f", @(0.1f), @"1e21", @(1e21), @"1/3", @(1.0 / 3), @"LLONG_MAX", @(LLONG_MAX),
        @"ULLONG_MAX", @(ULLONG_MAX), @"YES", @YES, @"NO", @NO, @"-0.0", @(-0.0), @"100.0", @(100.0),
        @"1e-7", @(1e-7), @"12345.678f", @(12345.678f), @"char65", @((char)65), @"slash", @"a/b",
        @"japanese", @"日本", @"control", @"\x01\t\"\\", @"null", FWNull(), @"nan", @(NAN), @"inf", @(INFINITY),
        @"u2028", @"a\u2028b", @"decimal", [NSDecimalNumber decimalNumberWithString:@"0.1"]
    ];
    for (NSUInteger i = 0; i + 1 < list.count; i += 2) jsonWrite(c, list[i], @[ list[i + 1] ], 0);
    jsonWrite(c, @"keyOrder", @{@"b" : @1, @"a" : @2, @"10" : @3, @"9" : @4, @"aa" : @5, @"B" : @6}, 0);
    jsonWrite(c, @"pretty", @{@"a" : @[ @1, @{@"b" : @NO}, [NSArray array], [NSDictionary dictionary] ]}, NSJSONWritingPrettyPrinted);
    jsonWrite(c, @"topLevelString", @"s", 0);
    jsonWrite(c, @"numberKey", @{@1 : @1}, 0);
    jsonWrite(c, @"date", @[ DPFixedDate() ], 0);
}

static void jsonRead(DPCase *c, NSString *what, NSData *data, NSJSONReadingOptions options) {
    NSString *name = [@"fw.foundation.JSON.read." stringByAppendingString:what];
    FWTry(c, name.UTF8String, ^{
        NSError *e = nil;
        id o = [NSJSONSerialization JSONObjectWithData:data options:options error:&e];
        NSString *value = @"null";
        if (o) {
            id first = [o isKindOfClass:[NSArray class]] && [o count] ? [o objectAtIndex:0] : o;
            NSMutableArray *more = [NSMutableArray arrayWithObjects:@"class", FWJClass(o), @"first", FWJClass(first),
                                                                    @"description", FWJMasked([first description]), nil];
            if ([first isKindOfClass:[NSNumber class]]) {
                [more addObjectsFromArray:@[ @"objCType", DPJCStr([first objCType]), @"double", DPJDouble([first doubleValue]),
                                             @"longLong", DPJInt([first longLongValue]) ]];
            }
            NSMutableString *json = [NSMutableString stringWithString:@"{"];
            for (NSUInteger i = 0; i + 1 < more.count; i += 2)
                [json appendFormat:@"%@%@:%@", i ? @"," : @"", DPJStr(more[i]), more[i + 1]];
            [json appendString:@"}"];
            value = json;
        }
        DPReport(c, name.UTF8String, o != nil, nil, DPJObject(@"object", value, @"error", errorJSON(e), nil));
    });
}

static NSData *utf8(NSString *s) { return [s dataUsingEncoding:NSUTF8StringEncoding]; }

DP_CASE(fw_json_read, behaviour) {
    NSArray *docs = @[ @"0.1", @"1e400", @"-0", @"12345678901234567890", @"1.0", @"1E2", @"true", @"4294967296",
                       @"9007199254740993", @"1e-400", @"-9223372036854775809", @"18446744073709551616",
                       @"0.10000000000000001", @"-1", @"\"\\u65e5\"", @"\"\\u0000\"", @"\"\\ud800\"", @"null" ];
    for (NSString *d in docs) jsonRead(c, d, utf8([NSString stringWithFormat:@"[%@]", d]), 0);
    jsonRead(c, @"trailingComma", utf8(@"[1,]"), 0);
    jsonRead(c, @"singleQuotes", utf8(@"{'a':1}"), 0);
    jsonRead(c, @"empty", [NSData data], 0);
    jsonRead(c, @"fragment", utf8(@"1"), 0);
    jsonRead(c, @"fragment.allowed", utf8(@"1"), NSJSONReadingAllowFragments);
    jsonRead(c, @"duplicateKey", utf8(@"{\"a\":1,\"a\":2}"), 0);
    jsonRead(c, @"mutableContainers", utf8(@"[[1],{\"a\":\"b\"}]"), NSJSONReadingMutableContainers);
    jsonRead(c, @"mutableLeaves", utf8(@"[\"s\"]"), NSJSONReadingMutableLeaves);
    jsonRead(c, @"utf16le", [@"[1]" dataUsingEncoding:NSUTF16LittleEndianStringEncoding], 0);
    jsonRead(c, @"utf8bom", [NSData dataWithBytes:"\xef\xbb\xbf[2]" length:6], 0);
    jsonRead(c, @"comment", utf8(@"[1 /* c */]"), 0);
    jsonRead(c, @"nan", utf8(@"[NaN]"), 0);
}

// ------------------------------------------------------------------ property lists

static void plistWrite(DPCase *c, NSString *what, id plist, NSPropertyListFormat format) {
    NSString *name = [@"fw.foundation.plist.write." stringByAppendingString:what];
    FWTry(c, name.UTF8String, ^{
        NSError *e = nil;
        NSData *d = [NSPropertyListSerialization dataWithPropertyList:plist format:format options:0 error:&e];
        BOOL valid = [NSPropertyListSerialization propertyList:plist isValidForFormat:format];
        NSString *text = d && format == NSPropertyListXMLFormat_v1_0 ? dataText(d) : d ? DPJStr(DPHex(d.bytes, d.length)) : @"null";
        DPReport(c, name.UTF8String, d != nil, nil,
                 DPJObject(@"valid", DPJBool(valid), @"data", text, @"error", errorJSON(e), nil));
    });
}

static NSDictionary *plistValues(void) {
    return @{@"r" : @0.1, @"f" : @(0.1f), @"third" : @(1.0 / 3), @"big" : @(1e21), @"i" : @42, @"neg" : @(-1),
             @"ll" : @(LLONG_MAX), @"ull" : @(ULLONG_MAX), @"b" : @YES, @"d" : [NSData dataWithBytes:"\x01\x02\x03" length:3],
             @"date" : DPFixedDate(), @"s" : @"a<&>日本", @"nz" : @(-0.0), @"e" : @"", @"half" : @(0.5f),
             @"array" : @[ @1, @"x" ]};
}

DP_CASE(fw_plist_write, behaviour) {
    plistWrite(c, @"xml", plistValues(), NSPropertyListXMLFormat_v1_0);
    plistWrite(c, @"binary", plistValues(), NSPropertyListBinaryFormat_v1_0);
    plistWrite(c, @"xml.nonFinite", @[ @(NAN), @(INFINITY), @(-INFINITY) ], NSPropertyListXMLFormat_v1_0);
    plistWrite(c, @"binary.nonFinite", @[ @(NAN), @(INFINITY) ], NSPropertyListBinaryFormat_v1_0);
    plistWrite(c, @"openStep", @{@"a" : @"b"}, NSPropertyListOpenStepFormat);
    plistWrite(c, @"xml.null", @[ FWNull() ], NSPropertyListXMLFormat_v1_0);
    plistWrite(c, @"xml.numberKey", @{@1 : @"x"}, NSPropertyListXMLFormat_v1_0);
    plistWrite(c, @"xml.date.fraction", @[ [DPFixedDate() dateByAddingTimeInterval:0.75] ], NSPropertyListXMLFormat_v1_0);
    // What -writeToFile:atomically: writes, in the app's own temporary
    // directory and removed at once.
    FWTry(c, "fw.foundation.plist.writeToFile", ^{
        NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:@"devprobe-fw.plist"];
        BOOL wrote = [@{@"r" : @0.1, @"s" : @"x"} writeToFile:path atomically:YES];
        NSData *d = [NSData dataWithContentsOfFile:path];
        [[NSFileManager defaultManager] removeItemAtPath:path error:NULL];
        DPReport(c, "fw.foundation.plist.writeToFile", wrote, nil, dataText(d));
    });
}

static void plistRead(DPCase *c, NSString *what, NSString *element) {
    NSString *name = [@"fw.foundation.plist.read." stringByAppendingString:what];
    FWTry(c, name.UTF8String, ^{
        NSString *doc = [NSString stringWithFormat:@"<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<plist version=\"1.0\"><array>%@</array></plist>",
                                                   element];
        NSError *e = nil;
        NSPropertyListFormat format = 0;
        id o = [NSPropertyListSerialization propertyListWithData:utf8(doc) options:NSPropertyListImmutable format:&format error:&e];
        id first = [o isKindOfClass:[NSArray class]] && [o count] ? [o objectAtIndex:0] : nil;
        DPReport(c, name.UTF8String, o != nil, nil,
                 DPJObject(@"class", FWJClass(first), @"description", FWJMasked([first description]),
                           @"objCType", [first isKindOfClass:[NSNumber class]] ? DPJCStr([first objCType]) : @"null",
                           @"double", [first isKindOfClass:[NSNumber class]] ? DPJDouble([first doubleValue]) : @"null",
                           @"error", errorJSON(e), nil));
    });
}

DP_CASE(fw_plist_read, behaviour) {
    plistRead(c, @"real:0.1", @"<real>0.1</real>");
    plistRead(c, @"real:.5", @"<real>.5</real>");
    plistRead(c, @"real:1e400", @"<real>1e400</real>");
    plistRead(c, @"real:nan", @"<real>nan</real>");
    plistRead(c, @"real:empty", @"<real></real>");
    plistRead(c, @"integer:12abc", @"<integer>12abc</integer>");
    plistRead(c, @"integer:spaces", @"<integer> 12 </integer>");
    plistRead(c, @"integer:2^64-1", @"<integer>18446744073709551615</integer>");
    plistRead(c, @"integer:-2^63-1", @"<integer>-9223372036854775809</integer>");
    plistRead(c, @"integer:0x10", @"<integer>0x10</integer>");
    plistRead(c, @"integer:empty", @"<integer></integer>");
    plistRead(c, @"date", @"<date>2010-06-07T12:34:56Z</date>");
    plistRead(c, @"date:noZ", @"<date>2010-06-07T12:34:56</date>");
    plistRead(c, @"data", @"<data>AQID</data>");
    plistRead(c, @"data:bad", @"<data>A*Q</data>");
    plistRead(c, @"string:entity", @"<string>&#x65E5;&amp;&lt;</string>");
    plistRead(c, @"true", @"<true/>");
    plistRead(c, @"unknown", @"<float>1</float>");
    FWTry(c, "fw.foundation.plist.read.openStep", ^{
        NSError *e = nil;
        NSPropertyListFormat format = 0;
        id o = [NSPropertyListSerialization propertyListWithData:utf8(@"{ a = 1; b = (x, \"y z\"); c = <0102>; }")
                                                         options:NSPropertyListImmutable
                                                          format:&format
                                                           error:&e];
        DPReport(c, "fw.foundation.plist.read.openStep", o != nil, nil,
                 DPJObject(@"description", FWJMasked([o description]), @"format", DPJInt(format), @"error", errorJSON(e), nil));
    });
}
