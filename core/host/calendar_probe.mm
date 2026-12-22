// m32run --archivedcalendar: an NSCalendar as iPhone OS 2 archived one --
// NS.identifier and nothing else -- decoded by this Foundation, and by the
// class a nib's unarchiver is given in NSCalendar's place
// (Ios32ArchivedCalendar in the bridge).
//
// The archive is made here: an object whose -encodeWithCoder: writes what the
// old NSCalendar's wrote, archived under the name NSCalendar, between two
// strings so that what a refused object does to the decodes after it shows.
// Each is read under both of the unarchiver's failure policies, as it comes
// and with the stand-in named. A calendar this system archives itself has to
// come back through the stand-in as it went in. One line per answer,
// "label: value".
#include <Foundation/Foundation.h>
#include <objc/runtime.h>

#include <cstdio>

// What an old archive holds. `zone` is written only where there is one, and
// `identifier` only where it is not nil.
@interface Ios32ProbeOldCalendar : NSObject <NSCoding>
@property(nonatomic, copy) NSString* identifier;
@property(nonatomic, retain) NSTimeZone* zone;
@end

@implementation Ios32ProbeOldCalendar
- (id)initWithCoder:(NSCoder*)coder {
    return [super init];
}
- (void)encodeWithCoder:(NSCoder*)coder {
    if (self.identifier) [coder encodeObject:self.identifier forKey:@"NS.identifier"];
    if (self.zone) [coder encodeObject:self.zone forKey:@"NS.timezone"];
}
- (void)dealloc {
    [_identifier release];
    [_zone release];
    [super dealloc];
}
@end

namespace {

NSData* archived(id calendar) {
    NSKeyedArchiver* a = [[[NSKeyedArchiver alloc] initRequiringSecureCoding:NO] autorelease];
    [a setClassName:@"NSCalendar" forClass:[Ios32ProbeOldCalendar class]];
    [a encodeObject:@[@"before", calendar, @"after"] forKey:@"root"];
    [a finishEncoding];
    return a.encodedData;
}

// What came back, in words: the calendar's identifier and time zone, whether
// the string after it was still decoded, and the error or the raise.
void decoded(const char* label, NSData* data, bool stand_in, bool raises, id same_as = nil) {
    NSKeyedUnarchiver* u =
        [[[NSKeyedUnarchiver alloc] initForReadingFromData:data error:nil] autorelease];
    u.requiresSecureCoding = NO;
    u.decodingFailurePolicy = raises ? NSDecodingFailurePolicyRaiseException
                                     : NSDecodingFailurePolicySetErrorAndReturn;
    Class standing = objc_getClass("Ios32ArchivedCalendar");
    if (stand_in && !standing) {
        printf("%s: the stand-in class is not there\n", label);
        return;
    }
    if (stand_in) [u setClass:standing forClassName:@"NSCalendar"];
    NSArray* got = nil;
    NSString* raised = nil;
    @try {
        got = [u decodeObjectForKey:@"root"];
    } @catch (NSException* e) {
        raised = e.name;
    }
    NSMutableString* out = [NSMutableString string];
    id cal = got.count == 3 ? got[1] : nil;
    if ([cal isKindOfClass:[NSCalendar class]]) {
        NSCalendar* c = cal;
        [out appendFormat:@"a %@ calendar", c.calendarIdentifier];
        NSString* zone = c.timeZone.name;
        [out appendFormat:@" in %@", [zone isEqualToString:[NSTimeZone systemTimeZone].name]
                                         ? @"the system's time zone"
                                         : zone];
        if (same_as) [out appendString:[c isEqual:same_as] ? @", equal to the one archived"
                                                           : @", +not equal to the one archived"];
        [out appendString:[got[2] isEqual:@"after"] ? @"; what follows it decoded"
                                                    : @"; +what follows it did not"];
    } else if (cal) {
        [out appendFormat:@"a %s", object_getClassName(cal)];
    } else {
        [out appendString:@"nothing"];
    }
    if (raised) [out appendFormat:@"; raised %@", raised];
    else if (u.error) [out appendFormat:@"; error %@ %ld", u.error.domain, (long)u.error.code];
    else [out appendString:@"; no error"];
    printf("%s: %s\n", label, out.UTF8String);
}

}  // namespace

int ios32ArchivedCalendarProbe() {
    @autoreleasepool {
        Ios32ProbeOldCalendar* old = [[[Ios32ProbeOldCalendar alloc] init] autorelease];
        old.identifier = @"gregorian";
        NSData* plain = archived(old);
        decoded("an old archive, as it comes", plain, false, false);
        decoded("...where a failure raises", plain, false, true);
        decoded("an old archive, through the stand-in", plain, true, false);
        decoded("...where a failure raises, the same", plain, true, true);

        // A time zone nobody runs the suite in, so that it shows it was read.
        Ios32ProbeOldCalendar* zoned = [[[Ios32ProbeOldCalendar alloc] init] autorelease];
        zoned.identifier = @"buddhist";
        zoned.zone = [NSTimeZone timeZoneWithName:@"Pacific/Kiritimati"];
        decoded("one with a time zone", archived(zoned), true, false);

        Ios32ProbeOldCalendar* unnamed = [[[Ios32ProbeOldCalendar alloc] init] autorelease];
        decoded("one with no identifier", archived(unnamed), true, false);
        Ios32ProbeOldCalendar* unknown = [[[Ios32ProbeOldCalendar alloc] init] autorelease];
        unknown.identifier = @"no such calendar";
        decoded("one with an identifier nothing has", archived(unknown), true, false);

        // And one this system wrote, which is the framework's to read.
        NSCalendar* modern =
            [[[NSCalendar alloc] initWithCalendarIdentifier:NSCalendarIdentifierJapanese] autorelease];
        modern.timeZone = [NSTimeZone timeZoneWithName:@"Pacific/Kiritimati"];
        modern.firstWeekday = 3;
        NSKeyedArchiver* a = [[[NSKeyedArchiver alloc] initRequiringSecureCoding:NO] autorelease];
        [a encodeObject:@[@"before", modern, @"after"] forKey:@"root"];
        [a finishEncoding];
        decoded("a calendar of today's, as it comes", a.encodedData, false, false, modern);
        decoded("a calendar of today's, through the stand-in", a.encodedData, true, false, modern);
    }
    return 0;
}
