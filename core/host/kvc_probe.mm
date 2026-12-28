// m32run --kvcscalars: the key-value coding sends a framework makes of a
// guest's object, made from here.
//
// The arm in core/host/m32run/probe_kvcscalars.cpp builds the class and reads
// the guest's bytes; these are the three sends, each inside a @try so that a
// raise is an answer and not the end of the probe. A value is made the way a
// caller of -setValue:forKey: makes one: an NSNumber of the type asked for,
// or a string.
#include <Foundation/Foundation.h>

#include <cstdio>
#include <cstring>

namespace {

char g_raised[128];

void noteRaised(NSException* e) {
    snprintf(g_raised, sizeof g_raised, "%s", e.name.UTF8String ?: "?");
}

NSNumber* numberOf(char type, double v) {
    switch (type) {
        case 'c': return [NSNumber numberWithChar:static_cast<char>(v)];
        case 'C': return [NSNumber numberWithUnsignedChar:static_cast<unsigned char>(v)];
        case 's': return [NSNumber numberWithShort:static_cast<short>(v)];
        case 'S': return [NSNumber numberWithUnsignedShort:static_cast<unsigned short>(v)];
        case 'i': case 'l': return [NSNumber numberWithInt:static_cast<int>(v)];
        case 'I': case 'L': return [NSNumber numberWithUnsignedInt:static_cast<unsigned>(v)];
        case 'q': return [NSNumber numberWithLongLong:static_cast<long long>(v)];
        case 'Q': return [NSNumber numberWithUnsignedLongLong:static_cast<unsigned long long>(v)];
        case 'f': return [NSNumber numberWithFloat:static_cast<float>(v)];
        case 'B': return [NSNumber numberWithBool:v != 0];
        default: return [NSNumber numberWithDouble:v];
    }
}

}  // namespace

// The name of what the last of these raised, or "" where it raised nothing.
const char* ios32KvcProbeRaised() { return g_raised; }

// -setValue:forKey: with a number of `type`, a string where `text` is given,
// or nil where `type` is 0 and there is no text. False if it raised.
bool ios32KvcProbeSet(void* object, const char* key, char type, double value, const char* text) {
    g_raised[0] = 0;
    @autoreleasepool {
        @try {
            id v = text ? (id)[NSString stringWithUTF8String:text]
                        : type ? (id)numberOf(type, value) : nil;
            [(id)object setValue:v forKey:[NSString stringWithUTF8String:key]];
            return true;
        } @catch (NSException* e) {
            noteRaised(e);
            return false;
        }
    }
}

// -valueForKey:, as a double and with the Objective-C type the number says it
// holds. False if it raised or answered something that is not a number.
bool ios32KvcProbeGet(void* object, const char* key, double* value, char* type) {
    g_raised[0] = 0;
    @autoreleasepool {
        @try {
            id v = [(id)object valueForKey:[NSString stringWithUTF8String:key]];
            if (![v isKindOfClass:[NSNumber class]]) return false;
            *value = [v doubleValue];
            *type = [v objCType][0];
            return true;
        } @catch (NSException* e) {
            noteRaised(e);
            return false;
        }
    }
}

// -setValue:forKey: with the NSValue of `bytes` as `type`, and -valueForKey:
// into `bytes`, `size` of them, with the type it says it is.
bool ios32KvcProbeSetValue(void* object, const char* key, const void* bytes, const char* type) {
    g_raised[0] = 0;
    @autoreleasepool {
        @try {
            [(id)object setValue:[NSValue valueWithBytes:bytes objCType:type]
                          forKey:[NSString stringWithUTF8String:key]];
            return true;
        } @catch (NSException* e) {
            noteRaised(e);
            return false;
        }
    }
}

bool ios32KvcProbeGetValue(void* object, const char* key, void* bytes, size_t size, char (&type)[64]) {
    g_raised[0] = 0;
    @autoreleasepool {
        @try {
            NSValue* v = [(id)object valueForKey:[NSString stringWithUTF8String:key]];
            snprintf(type, sizeof type, "%s", v.objCType ?: "?");
            NSUInteger held = 0;
            NSGetSizeAndAlignment(v.objCType, &held, nullptr);
            if (held != size) return false;
            [v getValue:bytes size:size];
            return true;
        } @catch (NSException* e) {
            noteRaised(e);
            return false;
        }
    }
}

// What a framework reads out of a value: -pointValue.
void ios32KvcProbePoint(void* value, double (&point)[2]) {
    const NSPoint p = [(NSValue*)value pointValue];
    point[0] = p.x;
    point[1] = p.y;
}
