// What a call writes where it was told to put an error, or another object it
// answers by the way: nothing, nil or an object, when it succeeds and when it
// fails.
//
// A program of these years could pass the slot of a variable it never set, or
// the value of one -- `error:err` for `error:&err` -- and get away with it as
// long as nothing was written there. Each slot holds the word 1 before the
// call, which is no object: "left" is that word still. Lines
// fw.out.<call>.<ok or fails>. Files are made in a directory of the case's own
// under the app's temporary one, and removed with it.

#import <AVFoundation/AVFoundation.h>
#import <CoreData/CoreData.h>
#import <Foundation/Foundation.h>
#import <Security/Security.h>
#import <UIKit/UIKit.h>
#import <dlfcn.h>

#import "devprobe.h"
#import "fw_common.h"

typedef NSError *__autoreleasing *FWErrors;
typedef id __autoreleasing *FWObjects;

static uintptr_t s_slot, s_other;
#define E ((FWErrors)(void *)&s_slot)
#define O ((FWObjects)(void *)&s_slot)
#define O2 ((FWObjects)(void *)&s_other)

static NSString *FWHeld(uintptr_t word) {
    if (word == 1) return @"left";
    if (!word) return @"nil";
    id o = (__bridge id)(void *)word;
    if ([o isKindOfClass:[NSError class]])
        return [NSString stringWithFormat:@"%@ %ld", [o domain], (long)[o code]];
    if ([o isKindOfClass:[NSString class]]) return @"a string";
    if ([o isKindOfClass:[NSNumber class]]) return @"a number";
    if ([o isKindOfClass:[NSDate class]]) return @"a date";
    if ([o isKindOfClass:[NSURLResponse class]]) return @"a response";
    if ([o isKindOfClass:[NSDictionary class]]) return @"a dictionary";
    if ([o isKindOfClass:[NSURL class]]) return @"a URL";
    return NSStringFromClass([o class]);
}

static void FWOut(DPCase *c, NSString *name, BOOL two, BOOL (^call)(void)) {
    NSString *line = [@"fw.out." stringByAppendingString:name];
    FWTry(c, line.UTF8String, ^{
        @autoreleasepool {
            s_slot = s_other = 1;
            const BOOL answered = call();
            NSString *said = [NSString stringWithFormat:@"%@, %@", answered ? @"answered" : @"refused", FWHeld(s_slot)];
            if (two) said = [said stringByAppendingFormat:@", %@", FWHeld(s_other)];
            DPReport(c, line.UTF8String, YES, nil, DPJStr(said));
        }
    });
}

// A class of a framework the app does not link: AVFoundation, Core Data.
#define THE(name) ((Class)NSClassFromString(@ #name))

#define ONE(name, expression) FWOut(c, @name, NO, ^BOOL { return (expression) ? YES : NO; })
#define TWO(name, expression) FWOut(c, @name, YES, ^BOOL { return (expression) ? YES : NO; })

DP_CASE(fw_out_slots, behaviour) {
    NSFileManager *files = [NSFileManager defaultManager];
    NSString *dir = [NSTemporaryDirectory() stringByAppendingPathComponent:@"devprobe-out"];
    [files removeItemAtPath:dir error:NULL];
    [files createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:NULL];
    NSString *(^in)(NSString *) = ^(NSString *name) { return [dir stringByAppendingPathComponent:name]; };
    NSString *text = in(@"text"), *none = in(@"none/none");
    [@"words" writeToFile:text atomically:NO encoding:NSUTF8StringEncoding error:NULL];
    NSData *bytes = [@"words" dataUsingEncoding:NSUTF8StringEncoding];

    ONE("string-write-atomically.ok", [@"x" writeToFile:in(@"a") atomically:YES encoding:NSUTF8StringEncoding error:E]);
    ONE("string-write-atomically.fails", [@"x" writeToFile:none atomically:YES encoding:NSUTF8StringEncoding error:E]);
    ONE("string-write.ok", [@"x" writeToFile:in(@"b") atomically:NO encoding:NSUTF8StringEncoding error:E]);
    ONE("string-write.fails", [@"x" writeToFile:none atomically:NO encoding:NSUTF8StringEncoding error:E]);
    ONE("string-write-encoding.fails", [@"\u3042" writeToFile:in(@"c") atomically:YES encoding:NSASCIIStringEncoding error:E]);
    ONE("string-write-url.ok", [@"x" writeToURL:[NSURL fileURLWithPath:in(@"d")] atomically:YES encoding:NSUTF8StringEncoding error:E]);
    ONE("string-read.ok", [NSString stringWithContentsOfFile:text encoding:NSUTF8StringEncoding error:E]);
    ONE("string-read.fails", [NSString stringWithContentsOfFile:none encoding:NSUTF8StringEncoding error:E]);
    ONE("string-read-used.ok", [NSString stringWithContentsOfFile:text usedEncoding:NULL error:E]);
    ONE("string-read-used.fails", [NSString stringWithContentsOfFile:none usedEncoding:NULL error:E]);
    ONE("string-read-url.ok", [NSString stringWithContentsOfURL:[NSURL fileURLWithPath:text] encoding:NSUTF8StringEncoding error:E]);
    ONE("string-read-url.fails", [NSString stringWithContentsOfURL:[NSURL fileURLWithPath:none] encoding:NSUTF8StringEncoding error:E]);

    ONE("data-write.ok", [bytes writeToFile:in(@"e") options:NSDataWritingAtomic error:E]);
    ONE("data-write.fails", [bytes writeToFile:none options:NSDataWritingAtomic error:E]);
    ONE("data-read.ok", [NSData dataWithContentsOfFile:text options:0 error:E]);
    ONE("data-read.fails", [NSData dataWithContentsOfFile:none options:0 error:E]);
    ONE("data-read-url.ok", [NSData dataWithContentsOfURL:[NSURL fileURLWithPath:text] options:0 error:E]);
    ONE("data-read-url.fails", [NSData dataWithContentsOfURL:[NSURL fileURLWithPath:none] options:0 error:E]);

    ONE("files-make-directory.ok", [files createDirectoryAtPath:in(@"m") withIntermediateDirectories:NO attributes:nil error:E]);
    ONE("files-make-directory.fails", [files createDirectoryAtPath:in(@"m") withIntermediateDirectories:NO attributes:nil error:E]);
    ONE("files-make-directories.ok", [files createDirectoryAtPath:in(@"m") withIntermediateDirectories:YES attributes:nil error:E]);
    ONE("files-list.ok", [files contentsOfDirectoryAtPath:dir error:E]);
    ONE("files-list.fails", [files contentsOfDirectoryAtPath:none error:E]);
    ONE("files-list-url.ok", [files contentsOfDirectoryAtURL:[NSURL fileURLWithPath:dir] includingPropertiesForKeys:nil options:0 error:E]);
    ONE("files-subpaths.ok", [files subpathsOfDirectoryAtPath:dir error:E]);
    ONE("files-subpaths.fails", [files subpathsOfDirectoryAtPath:none error:E]);
    ONE("files-attributes.ok", [files attributesOfItemAtPath:text error:E]);
    ONE("files-attributes.fails", [files attributesOfItemAtPath:none error:E]);
    ONE("files-system.ok", [files attributesOfFileSystemForPath:dir error:E]);
    ONE("files-set-attributes.ok", [files setAttributes:@{NSFilePosixPermissions : @0644} ofItemAtPath:text error:E]);
    ONE("files-set-attributes.fails", [files setAttributes:@{NSFilePosixPermissions : @0644} ofItemAtPath:none error:E]);
    ONE("files-copy.ok", [files copyItemAtPath:text toPath:in(@"copy") error:E]);
    ONE("files-copy.fails", [files copyItemAtPath:none toPath:in(@"copy2") error:E]);
    ONE("files-move.ok", [files moveItemAtPath:in(@"copy") toPath:in(@"moved") error:E]);
    ONE("files-move.fails", [files moveItemAtPath:none toPath:in(@"moved2") error:E]);
    ONE("files-remove.ok", [files removeItemAtPath:in(@"moved") error:E]);
    ONE("files-remove.fails", [files removeItemAtPath:none error:E]);
    ONE("files-link.ok", [files createSymbolicLinkAtPath:in(@"l") withDestinationPath:text error:E]);
    ONE("files-link-to.ok", [files destinationOfSymbolicLinkAtPath:in(@"l") error:E]);
    ONE("files-link-to.fails", [files destinationOfSymbolicLinkAtPath:text error:E]);
    ONE("files-url-for.ok", [files URLForDirectory:NSCachesDirectory inDomain:NSUserDomainMask appropriateForURL:nil create:YES error:E]);
    ONE("handle-reading.ok", [NSFileHandle fileHandleForReadingFromURL:[NSURL fileURLWithPath:text] error:E]);
    ONE("handle-reading.fails", [NSFileHandle fileHandleForReadingFromURL:[NSURL fileURLWithPath:none] error:E]);

    NSURL *url = [NSURL fileURLWithPath:text];
    TWO("url-resource.ok", [url getResourceValue:O2 forKey:NSURLNameKey error:E]);
    TWO("url-resource.fails", [[NSURL fileURLWithPath:none] getResourceValue:O2 forKey:NSURLNameKey error:E]);
    TWO("url-resource-unknown.ok", [url getResourceValue:O2 forKey:@"devprobe" error:E]);
    ONE("url-set-resource.ok", [url setResourceValue:@YES forKey:NSURLIsExcludedFromBackupKey error:E]);
    ONE("url-reachable.ok", [url checkResourceIsReachableAndReturnError:E]);
    ONE("url-reachable.fails", [[NSURL fileURLWithPath:none] checkResourceIsReachableAndReturnError:E]);

    NSData *json = [@"{\"a\":1}" dataUsingEncoding:NSUTF8StringEncoding];
    ONE("json-read.ok", [NSJSONSerialization JSONObjectWithData:json options:0 error:E]);
    ONE("json-read.fails", [NSJSONSerialization JSONObjectWithData:bytes options:0 error:E]);
    ONE("json-write.ok", [NSJSONSerialization dataWithJSONObject:@{@"a" : @1} options:0 error:E]);
    NSData *plist = [NSPropertyListSerialization dataWithPropertyList:@{@"a" : @1} format:NSPropertyListXMLFormat_v1_0 options:0 error:NULL];
    NSData *broken = [@"<plist><dict>" dataUsingEncoding:NSUTF8StringEncoding];
    ONE("plist-write.ok", [NSPropertyListSerialization dataWithPropertyList:@{@"a" : @1} format:NSPropertyListBinaryFormat_v1_0 options:0 error:E]);
    ONE("plist-write.fails", [NSPropertyListSerialization dataWithPropertyList:@{@"a" : [NSNull null]} format:NSPropertyListXMLFormat_v1_0 options:0 error:E]);
    ONE("plist-read.ok", [NSPropertyListSerialization propertyListWithData:plist options:0 format:NULL error:E]);
    ONE("plist-read.fails", [NSPropertyListSerialization propertyListWithData:broken options:0 format:NULL error:E]);
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    ONE("plist-from-data.ok", [NSPropertyListSerialization propertyListFromData:plist mutabilityOption:0 format:NULL errorDescription:(NSString * __strong *)(void *)&s_slot]);
    ONE("plist-from-data.fails", [NSPropertyListSerialization propertyListFromData:broken mutabilityOption:0 format:NULL errorDescription:(NSString * __strong *)(void *)&s_slot]);
    ONE("plist-data-from.ok", [NSPropertyListSerialization dataFromPropertyList:@{@"a" : @1} format:NSPropertyListXMLFormat_v1_0 errorDescription:(NSString * __strong *)(void *)&s_slot]);
    TWO("connection-file.ok", [NSURLConnection sendSynchronousRequest:[NSURLRequest requestWithURL:url] returningResponse:(NSURLResponse * __autoreleasing *)(void *)&s_other error:E]);
    TWO("connection-file.fails", [NSURLConnection sendSynchronousRequest:[NSURLRequest requestWithURL:[NSURL fileURLWithPath:none]] returningResponse:(NSURLResponse * __autoreleasing *)(void *)&s_other error:E]);
#pragma clang diagnostic pop
    ONE("expression.ok", [NSRegularExpression regularExpressionWithPattern:@"a+" options:0 error:E]);
    ONE("expression.fails", [NSRegularExpression regularExpressionWithPattern:@"(" options:0 error:E]);
    ONE("detector.ok", [NSDataDetector dataDetectorWithTypes:NSTextCheckingTypeLink error:E]);

    ONE("scan-string.ok", [[NSScanner scannerWithString:@"ab"] scanString:@"a" intoString:(NSString * __autoreleasing *)(void *)&s_slot]);
    ONE("scan-string.fails", [[NSScanner scannerWithString:@"ab"] scanString:@"b" intoString:(NSString * __autoreleasing *)(void *)&s_slot]);
    ONE("scan-up-to.ok", [[NSScanner scannerWithString:@"ab"] scanUpToString:@"b" intoString:(NSString * __autoreleasing *)(void *)&s_slot]);
    ONE("scan-up-to.fails", [[NSScanner scannerWithString:@"ab"] scanUpToString:@"a" intoString:(NSString * __autoreleasing *)(void *)&s_slot]);
    ONE("scan-set.fails", [[NSScanner scannerWithString:@"ab"] scanCharactersFromSet:[NSCharacterSet decimalDigitCharacterSet] intoString:(NSString * __autoreleasing *)(void *)&s_slot]);
    NSNumberFormatter *numbers = [[NSNumberFormatter alloc] init];
    TWO("number-value.ok", [numbers getObjectValue:O2 forString:@"12" errorDescription:(NSString * __autoreleasing *)(void *)&s_slot]);
    TWO("number-value.fails", [numbers getObjectValue:O2 forString:@"x" errorDescription:(NSString * __autoreleasing *)(void *)&s_slot]);
    TWO("number-range.ok", [numbers getObjectValue:O2 forString:@"12" range:NULL error:E]);
    TWO("number-range.fails", [numbers getObjectValue:O2 forString:@"x" range:NULL error:E]);
    NSTimeInterval length = 0;
    NSTimeInterval *lengths = &length;
    ONE("calendar-range.ok", [[NSCalendar currentCalendar] rangeOfUnit:NSCalendarUnitDay startDate:(NSDate * __autoreleasing *)(void *)&s_slot interval:lengths forDate:[NSDate date]]);
    ONE("bundle-preflight.ok", [[NSBundle mainBundle] preflightAndReturnError:E]);
    ONE("bundle-load.ok", [[NSBundle mainBundle] loadAndReturnError:E]);
    ONE("attributed-read.ok", [[NSAttributedString alloc] initWithData:bytes options:@{NSDocumentTypeDocumentAttribute : NSPlainTextDocumentType} documentAttributes:NULL error:E]);

    DPLoad("/System/Library/Frameworks/AVFoundation.framework/AVFoundation");
    DPLoad("/System/Library/Frameworks/CoreData.framework/CoreData");
    AVAudioSession *session = [THE(AVAudioSession) sharedInstance];
    ONE("session-category.ok", [session setCategory:@"AVAudioSessionCategoryAmbient" error:E]);
    ONE("session-category.fails", [session setCategory:@"devprobe" error:E]);
    ONE("session-active.ok", [session setActive:YES error:E]);
    ONE("session-rate.ok", [session setPreferredSampleRate:44100 error:E]);
    ONE("player-data.fails", [[THE(AVAudioPlayer) alloc] initWithData:bytes error:E]);
    ONE("player-url.fails", [[THE(AVAudioPlayer) alloc] initWithContentsOfURL:[NSURL fileURLWithPath:none] error:E]);

    NSEntityDescription *thing = [[THE(NSEntityDescription) alloc] init];
    thing.name = @"Thing";
    NSAttributeDescription *word = [[THE(NSAttributeDescription) alloc] init];
    word.name = @"word";
    word.attributeType = NSStringAttributeType;
    word.optional = NO;
    thing.properties = @[ word ];
    NSManagedObjectModel *model = [[THE(NSManagedObjectModel) alloc] init];
    model.entities = @[ thing ];
    NSPersistentStoreCoordinator *stores = [[THE(NSPersistentStoreCoordinator) alloc] initWithManagedObjectModel:model];
    ONE("store-add.ok", [stores addPersistentStoreWithType:@"InMemory" configuration:nil URL:nil options:nil error:E]);
    ONE("store-add-file.ok", [stores addPersistentStoreWithType:@"SQLite" configuration:nil URL:[NSURL fileURLWithPath:in(@"store")] options:nil error:E]);
    ONE("store-add-file.fails", [stores addPersistentStoreWithType:@"SQLite" configuration:nil URL:[NSURL fileURLWithPath:none] options:nil error:E]);
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    NSManagedObjectContext *context = [[THE(NSManagedObjectContext) alloc] initWithConcurrencyType:NSConfinementConcurrencyType];
#pragma clang diagnostic pop
    context.persistentStoreCoordinator = stores;
    NSManagedObject *made = [THE(NSEntityDescription) insertNewObjectForEntityForName:@"Thing" inManagedObjectContext:context];
    ONE("context-save.fails", [context save:E]);
    [made setValue:@"word" forKey:@"word"];
    ONE("context-save.ok", [context save:E]);
    ONE("context-save-nothing.ok", [context save:E]);
    ONE("context-fetch.ok", [context executeFetchRequest:[THE(NSFetchRequest) fetchRequestWithEntityName:@"Thing"] error:E]);

    ONE("cf-plist.ok", CFBridgingRelease(CFPropertyListCreateWithData(NULL, (__bridge CFDataRef)plist, 0, NULL, (CFErrorRef *)(void *)&s_slot)));
    ONE("cf-plist.fails", CFBridgingRelease(CFPropertyListCreateWithData(NULL, (__bridge CFDataRef)broken, 0, NULL, (CFErrorRef *)(void *)&s_slot)));
    ONE("cf-plist-data.ok", CFBridgingRelease(CFPropertyListCreateData(NULL, (__bridge CFDictionaryRef) @{@"a" : @1}, kCFPropertyListXMLFormat_v1_0, 0, (CFErrorRef *)(void *)&s_slot)));
    TWO("cf-url-resource.ok", CFURLCopyResourcePropertyForKey((__bridge CFURLRef)url, kCFURLNameKey, &s_other, (CFErrorRef *)(void *)&s_slot));
    TWO("cf-url-resource.fails", CFURLCopyResourcePropertyForKey((__bridge CFURLRef)[NSURL fileURLWithPath:none], kCFURLIsRegularFileKey, &s_other, (CFErrorRef *)(void *)&s_slot));
    ONE("cf-url-reachable.fails", CFURLResourceIsReachable((__bridge CFURLRef)[NSURL fileURLWithPath:none], (CFErrorRef *)(void *)&s_slot));
    void *security = dlopen("/System/Library/Frameworks/Security.framework/Security", RTLD_NOW);
    OSStatus (*copy)(CFDictionaryRef, CFTypeRef *) = security ? dlsym(security, "SecItemCopyMatching") : NULL;
    if (copy) {
        NSDictionary *query = @{@"class" : @"genp", @"svce" : @"devprobe-nothing-of-this-name", @"r_Data" : @YES};
        ONE("keychain-copy.fails", copy((__bridge CFDictionaryRef)query, (CFTypeRef *)(void *)&s_slot) == errSecSuccess);
    }

    [files removeItemAtPath:dir error:NULL];
}
