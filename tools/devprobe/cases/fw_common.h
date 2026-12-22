// What the framework cases (cases/fw_*.m) share: a line kept to itself when
// what it asks raises, statuses by their four characters, an address taken out
// of a description, and the JSON of a few structures.
//
// Each framework case asks many questions of one subject and says a line a
// question, named fw.<subject>.<question>. An exception raised by one is that
// line's answer ({"exception": name, "reason": ...}), and the case goes on to
// the next: FWTry.

#pragma once

#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>

#import "devprobe.h"

// Not isxdigit, whose inline form reads libc's _DefaultRuneLocale.
static inline BOOL FWIsHexDigit(unichar ch) {
    return (ch >= '0' && ch <= '9') || (ch >= 'a' && ch <= 'f') || (ch >= 'A' && ch <= 'F');
}

// A description with every address in it taken out: "0x" and five or more
// hex digits become "0x?", so that "<NSObject: 0x15d3a2b0>" reads the same
// on every run and on either side.
static inline NSString *FWMask(NSString *s) {
    if (!s) return nil;
    NSMutableString *out = [NSMutableString stringWithCapacity:s.length];
    const NSUInteger n = s.length;
    for (NSUInteger i = 0; i < n;) {
        const unichar ch = [s characterAtIndex:i];
        if (ch == '0' && i + 1 < n && ([s characterAtIndex:i + 1] == 'x' || [s characterAtIndex:i + 1] == 'X')) {
            NSUInteger j = i + 2;
            while (j < n && j - i - 2 < 16 && FWIsHexDigit([s characterAtIndex:j])) j++;
            if (j - i - 2 >= 5) {
                [out appendString:@"0x?"];
                i = j;
                continue;
            }
        }
        [out appendFormat:@"%C", ch];
        i++;
    }
    return out;
}

// A string as JSON, its addresses taken out.
static inline NSString *FWJMasked(NSString *s) { return DPJStr(FWMask(s)); }

// One question: body() says its line, and an exception it raises is said
// under `name` instead.
static inline void FWTry(DPCase *c, const char *name, void (^body)(void)) {
    @try {
        @autoreleasepool {
            body();
        }
    } @catch (NSException *e) {
        DPReport(c, name, NO, nil,
                 DPJObject(@"exception", DPJStr(e.name), @"reason", FWJMasked(e.reason), nil));
    }
}

// An OSStatus or a four-character code as JSON: 0, "wht?" where its four
// bytes are printable, else the number.
static inline NSString *FWJStatus(int32_t s) {
    if (s == 0) return @"0";
    const uint32_t u = (uint32_t)s;
    char b[5] = {(char)(u >> 24), (char)(u >> 16), (char)(u >> 8), (char)u, 0};
    for (int i = 0; i < 4; i++)
        if (b[i] < 0x20 || b[i] > 0x7e) return DPJInt(s);
    return DPJCStr(b);
}

static inline NSString *FWJSize(CGSize s) { return DPJArray(@[ DPJDouble(s.width), DPJDouble(s.height) ]); }
static inline NSString *FWJPoint(CGPoint p) { return DPJArray(@[ DPJDouble(p.x), DPJDouble(p.y) ]); }

// Strings as a JSON array.
static inline NSString *FWJStrs(NSArray *strings) {
    NSMutableArray *out = [NSMutableArray array];
    for (id s in strings) [out addObject:[s isKindOfClass:[NSString class]] ? DPJStr(s) : FWJMasked([s description])];
    return DPJArray(out);
}

// A class by its name, for one this app is not to name at link time. The
// SDK of today says which library each class is in, and the app binds it
// there: a class iOS 9 kept elsewhere would end the launch at dyld. NSArray,
// NSDictionary, NSData, NSDate, NSURL, NSLocale, NSTimeZone, NSTimer,
// NSRunLoop and NSUserDefaults are CoreFoundation's on iOS 7 already (an
// armv7 app linked against the iOS 7 SDK imports them from there); NSSet and
// NSException are asked by name, and NSNull is kCFNull.
static inline Class FWClass(NSString *name) { return NSClassFromString(name); }
static inline id FWNull(void) { return (__bridge id)kCFNull; }

// The class of an object, by name: what a guest asking -class sees.
static inline NSString *FWJClass(id o) { return o ? DPJStr(NSStringFromClass([o class])) : @"null"; }
