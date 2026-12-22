// Widths across the boundary, Foundation's: a pointer to a value eight bytes
// wide on both sides, a pointer to one four bytes wide in the guest and eight
// on the host, and a 64-bit enumeration on both sides, returned and passed.
//
// Each out parameter is written into a fence (devprobe.h): the bytes are the
// word before it, the value and the word after, so a callee that writes four
// bytes where eight were meant, or eight where four were, is seen in them.

#import <UIKit/UIKit.h>
#import <objc/message.h>

#import "devprobe.h"

DP_CASE(scanner_double, abi) {
    DPFence f;
    double *d = DPFenceArm(&f);
    NSScanner *s = [NSScanner scannerWithString:@"150.5"];
    BOOL ok = [s scanDouble:d];
    DPReport(c, "NSScanner.scanDouble:150.5", ok, DPFenceHex(&f, 8),
             DPJObject(@"returned", DPJBool(ok), @"double", DPJDouble(*d),
                       @"scanLocation", DPJUInt(s.scanLocation), nil));
}

static void scanLongLong(DPCase *c, const char *name, NSString *text) {
    DPFence f;
    long long *v = DPFenceArm(&f);
    NSScanner *s = [NSScanner scannerWithString:text];
    BOOL ok = [s scanLongLong:v];
    DPReport(c, name, ok, DPFenceHex(&f, 8),
             DPJObject(@"returned", DPJBool(ok), @"longLong", DPJInt(*v),
                       @"scanLocation", DPJUInt(s.scanLocation), nil));
}

DP_CASE(scanner_long_long, abi) {
    scanLongLong(c, "NSScanner.scanLongLong:4294967297", @"4294967297");
    scanLongLong(c, "NSScanner.scanLongLong:-2", @"-2");
}

// NSInteger and float: four bytes in the guest, where the host's NSInteger
// is eight and its CGFloat a double.
DP_CASE(scanner_integer_and_float, abi) {
    DPFence f;
    NSInteger *i = DPFenceArm(&f);
    BOOL ok = [[NSScanner scannerWithString:@"-2"] scanInteger:i];
    DPReport(c, "NSScanner.scanInteger:-2", ok, DPFenceHex(&f, sizeof(NSInteger)),
             DPJObject(@"returned", DPJBool(ok), @"integer", DPJInt(*i), nil));

    float *x = DPFenceArm(&f);
    ok = [[NSScanner scannerWithString:@"150.5"] scanFloat:x];
    DPReport(c, "NSScanner.scanFloat:150.5", ok, DPFenceHex(&f, sizeof(float)),
             DPJObject(@"returned", DPJBool(ok), @"float", DPJDouble(*x), nil));
}

// NSTextCheckingType is a uint64_t on every architecture, so -resultType
// returns it in r0 and r1 on armv7. The raw pair is read through a call typed
// to return 64 bits; a bridge that took the encoding's Q for an NSUInteger
// would leave r1 as whatever it was.
DP_CASE(text_checking_result_type, abi) {
    NSTextCheckingResult *r = [NSTextCheckingResult spellCheckingResultWithRange:NSMakeRange(1, 2)];
    uint64_t raw = ((uint64_t (*)(id, SEL))objc_msgSend)(r, @selector(resultType));
    NSTextCheckingType typed = r.resultType;
    NSRange range = r.range;
    DPReport(c, "NSTextCheckingResult.spellCheckingResultWithRange:.resultType",
             typed == NSTextCheckingTypeSpelling, DPHex(&raw, 8),
             DPJObject(@"r0r1", DPJHex64(raw), @"resultType", DPJUInt(typed),
                       @"range", DPJArray(@[ DPJUInt(range.location), DPJUInt(range.length) ]), nil));
}

// The same type as an argument, in r2 and r3, and back.
DP_CASE(data_detector_checking_types, abi) {
    NSError *error = nil;
    NSTextCheckingTypes types = NSTextCheckingTypeLink | NSTextCheckingTypePhoneNumber;
    NSDataDetector *d = [NSDataDetector dataDetectorWithTypes:types error:&error];
    if (!d) {
        DPReport(c, "NSDataDetector.dataDetectorWithTypes:error:.checkingTypes", NO, nil,
                 DPJObject(@"error", DPJStr(error.domain), @"code", DPJInt(error.code), nil));
        return;
    }
    uint64_t raw = ((uint64_t (*)(id, SEL))objc_msgSend)(d, @selector(checkingTypes));
    NSString *text = @"call 555-0100 or read http://www.example.com/devprobe";
    NSUInteger matches = [d numberOfMatchesInString:text options:0 range:NSMakeRange(0, text.length)];
    DPReport(c, "NSDataDetector.dataDetectorWithTypes:error:.checkingTypes", d.checkingTypes == types,
             DPHex(&raw, 8),
             DPJObject(@"r0r1", DPJHex64(raw), @"checkingTypes", DPJUInt(d.checkingTypes),
                       @"matches", DPJUInt(matches), nil));
}

// A number, by what it says it is -- -objCType, CFNumberGetType,
// CFNumberGetByteSize -- and what -getValue: writes, into a fence shown eight
// bytes wide: a number of an NSInteger or a long is an int to the caller, and
// a -getValue: of eight bytes writes over the four after it.
static void reportNumber(DPCase *c, const char *name, NSNumber *n) {
    if (!n) {
        DPReport(c, name, NO, nil, nil);
        return;
    }
    DPFence f;
    void *slot = DPFenceArm(&f);
    [n getValue:slot];
    CFNumberRef cf = (__bridge CFNumberRef)n;
    DPReport(c, name, YES, DPFenceHex(&f, 8),
             DPJObject(@"objCType", DPJCStr(n.objCType), @"type", DPJInt(CFNumberGetType(cf)),
                       @"byteSize", DPJInt(CFNumberGetByteSize(cf)), @"longLongValue",
                       DPJInt(n.longLongValue), nil));
}

DP_CASE(nsnumber_constructors, abi) {
    reportNumber(c, "NSNumber.numberWithInteger:-7", [NSNumber numberWithInteger:-7]);
    reportNumber(c, "NSNumber.numberWithLong:-7", [NSNumber numberWithLong:-7]);
    reportNumber(c, "NSNumber.numberWithUnsignedInteger:7", [NSNumber numberWithUnsignedInteger:7]);
    reportNumber(c, "NSNumber.numberWithUnsignedLong:7", [NSNumber numberWithUnsignedLong:7]);
    reportNumber(c, "NSNumber.initWithInteger:-7", [[NSNumber alloc] initWithInteger:-7]);
    reportNumber(c, "NSNumber.initWithLong:-7", [[NSNumber alloc] initWithLong:-7]);
    reportNumber(c, "NSNumber.initWithUnsignedInteger:7", [[NSNumber alloc] initWithUnsignedInteger:7]);
    reportNumber(c, "NSNumber.initWithUnsignedLong:7", [[NSNumber alloc] initWithUnsignedLong:7]);
    reportNumber(c, "NSNumber.numberWithInt:-7", [NSNumber numberWithInt:-7]);
    reportNumber(c, "NSNumber.numberWithUnsignedInt:7", [NSNumber numberWithUnsignedInt:7]);
    reportNumber(c, "NSNumber.numberWithShort:-7", [NSNumber numberWithShort:-7]);
    reportNumber(c, "NSNumber.numberWithUnsignedShort:7", [NSNumber numberWithUnsignedShort:7]);
    reportNumber(c, "NSNumber.numberWithChar:-7", [NSNumber numberWithChar:-7]);
    reportNumber(c, "NSNumber.numberWithUnsignedChar:7", [NSNumber numberWithUnsignedChar:7]);
    reportNumber(c, "NSNumber.numberWithLongLong:-7", [NSNumber numberWithLongLong:-7]);
    reportNumber(c, "NSNumber.numberWithUnsignedLongLong:7", [NSNumber numberWithUnsignedLongLong:7]);
    reportNumber(c, "NSNumber.numberWithFloat:1.5", [NSNumber numberWithFloat:1.5f]);
    reportNumber(c, "NSNumber.numberWithDouble:1.5", [NSNumber numberWithDouble:1.5]);
    reportNumber(c, "NSNumber.numberWithBool:YES", [NSNumber numberWithBool:YES]);
    // A boxed expression: an NSInteger is boxed by +numberWithInteger:, a
    // long by +numberWithLong: and a CGFloat by +numberWithFloat: here.
    NSInteger i = -7;
    long l = -7;
    CGFloat g = 1.5;
    reportNumber(c, "NSNumber.@(NSInteger)-7", @(i));
    reportNumber(c, "NSNumber.@(long)-7", @(l));
    reportNumber(c, "NSNumber.@(CGFloat)1.5", @(g));
}

// An NSValue of a long and of an unsigned long, by -objCType and -getValue:,
// and made of a long in a fence: a value made at the host's width reads the
// four bytes after it.
DP_CASE(nsvalue_long_scalar, abi) {
    const char *names[] = {"NSValue.valueWithBytes:objCType:long:-7",
                           "NSValue.valueWithBytes:objCType:unsignedLong:7"};
    const char *types[] = {@encode(long), @encode(unsigned long)};
    const long values[] = {-7, 7};
    for (int k = 0; k < 2; k++) {
        DPFence in;
        long *from = DPFenceArm(&in);
        *from = values[k];
        NSValue *v = [NSValue valueWithBytes:from objCType:types[k]];
        DPFence f;
        void *slot = DPFenceArm(&f);
        [v getValue:slot];
        DPReport(c, names[k], v != nil, DPFenceHex(&f, 8),
                 DPJObject(@"objCType", DPJCStr(v.objCType), @"class", DPJStr(NSStringFromClass([v class])),
                           nil));
    }
}

// What a number the system made says it is, by -objCType, CFNumberGetType and
// CFNumberGetByteSize: a property list's integer and real, a JSON integer and
// real, a number formatter's, and key-value coding's of an NSInteger and a
// CGFloat property of a view, and of an array's count and a string's
// length. Which one a framework made is the framework's choice, so this is
// behaviour, one system's answer.
static void reportMade(DPCase *c, const char *name, id n) {
    if (![n isKindOfClass:[NSNumber class]]) {
        DPReport(c, name, NO, nil, DPJObject(@"class", DPJStr(NSStringFromClass([n class])), nil));
        return;
    }
    CFNumberRef cf = (__bridge CFNumberRef)n;
    DPReport(c, name, YES, nil,
             DPJObject(@"objCType", DPJCStr([n objCType]), @"type", DPJInt(CFNumberGetType(cf)),
                       @"byteSize", DPJInt(CFNumberGetByteSize(cf)), nil));
}

DP_CASE(numbers_the_system_made, behaviour) {
    NSData *xml = [@"<?xml version=\"1.0\" encoding=\"UTF-8\"?><plist version=\"1.0\"><array>"
                   @"<integer>7</integer><real>1.5</real></array></plist>"
        dataUsingEncoding:NSUTF8StringEncoding];
    NSArray *plist = [NSPropertyListSerialization propertyListWithData:xml options:0 format:NULL error:NULL];
    reportMade(c, "made.plist.integer:7", plist.count > 0 ? plist[0] : nil);
    reportMade(c, "made.plist.real:1.5", plist.count > 1 ? plist[1] : nil);
    NSArray *json = [NSJSONSerialization JSONObjectWithData:[@"[7, 1.5]" dataUsingEncoding:NSUTF8StringEncoding]
                                                    options:0 error:NULL];
    reportMade(c, "made.JSON.integer:7", json.count > 0 ? json[0] : nil);
    reportMade(c, "made.JSON.real:1.5", json.count > 1 ? json[1] : nil);
    NSNumberFormatter *f = [[NSNumberFormatter alloc] init];
    reportMade(c, "made.NSNumberFormatter.numberFromString:7", [f numberFromString:@"7"]);
    reportMade(c, "made.KVC.NSArray.@count", [@[ @1, @2 ] valueForKey:@"@count"]);
    reportMade(c, "made.KVC.NSString.length", [@"abc" valueForKey:@"length"]);
    UIView *v = [[UIView alloc] initWithFrame:CGRectZero];
    v.tag = 7;
    v.alpha = 0.5;
    reportMade(c, "made.KVC.UIView.tag", [v valueForKey:@"tag"]);
    reportMade(c, "made.KVC.UIView.alpha", [v valueForKey:@"alpha"]);
}
