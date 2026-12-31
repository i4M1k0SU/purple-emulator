// Part of core/src/bridge/objc_bridge.mm: stand-ins for the stores the launcher carries no usage string for -- the photo library, the contacts, the calendars and reminders, the motion coprocessor, speech recognition, Siri, Apple Music and the homes -- each answered as an iPhone 5 of iOS 9 whose owner said no.
// The stores a guest may reach that the launcher carries no usage string for.
//
// Since iOS 10 a process that touches one of the system's protected stores
// without the NS...UsageDescription naming it is not given an error: TCC ends
// it, in __TCC_CRASHING_DUE_TO_PRIVACY_VIOLATION__. A guest's request is the
// launcher's, so a guest that asks for the calendars takes the launcher with
// it -- which is what Bluetooth did, every launch, until its string was added
// (fcc791cf). The launcher carries six strings: the camera, the microphone,
// the location while in use and adding to the photo library as build
// settings, Bluetooth and the local network in ios32/Info.plist.
//
// For the rest the owner's decision (2026-12-20) is to answer rather than to
// carry the string, the way the address book, ALAssetsLibrary and the music
// library are already answered: a string is a question put to every person
// for every app this runs, so that a few apps can read what has nothing to do
// with running them. Each class is substituted where the guest names it --
// a bind, objc_getClass, NSClassFromString, dlsym of its OBJC_CLASS_$_ -- by
// substitutedClassName, so a guest that links the framework weakly, or looks
// the class up by name, gets the same stand-in, and the framework itself is
// never asked anything. (A standalone app is the app to the system, which asks
// in the app's name: there the guest has the framework's own, stores_of_the_system.mm.)
//
// What a stand-in answers is what an iPhone 5 of iOS 9.0.2 answered, where
// that is known, and otherwise what the framework's header says a refused app
// is given. Nothing here was measured on the phone: devprobe has never asked
// any of these frameworks. Where the phone would have asked its owner, the
// answer is the one it gave after the owner said no, since "the owner said
// yes" is not an answer this can give.
//
// The status is Denied from the start, and not NotDetermined until the guest
// asks. That is what the address book, ALAssetsLibrary and the music library
// already answer, and the three should not disagree with the rest. It is also
// the state an app of the era met on every launch after the first refusal,
// and wrote its branch for: NotDetermined would have to be remembered per
// guest, or the guest would see it again on every launch, put up its own
// explanation of the question it is about to ask -- many did -- and then be
// refused without the question ever being put.
//
// A completion is never called in the caller's frame. Each comes later, on
// the queue the framework's header names: the main queue, the operation queue
// the guest passed, or, where the header says only "an arbitrary queue" or "a
// serial queue", one serial queue of ours (ios32RefusalQueue) -- never the
// main one, so a guest that touched its interface from such a completion
// without going to the main queue meets the off-main path it would have met on
// the phone. A captured block or object is kept by the block that captures it:
// dispatch_async and -addOperationWithBlock: copy that block, and a copy
// retains what it captured, under manual reference counting as well. That copy
// is made before the method returns, which is what keeps the guest's
// completion callable: a literal in the guest's frame is the guest's only
// while the send is under way, and a copy made then takes a reference to it
// (scopedBlockFor).
//
// The motion stand-ins are a different kind of answer. iOS 9 asked nobody for
// the motion activity or the steps; an iPhone 5 had no M7 coprocessor to
// count them (the iPhone 5s brought it) and no barometer (the iPhone 6), so
// every "is it available" is NO, a query is answered with
// CMErrorMotionActivityNotAvailable, and updates never come. CMMotionManager --
// the accelerometer and the gyroscope -- needs no permission and is not
// touched.
//
// Each refusal says so once, for each question, with the class the guest named.
// A refusal nobody can see reads as a gap; this one is a decision.
static void ios32SayRefused(const char* framework_class, bool class_method, const char* selector,
                            const char* what, bool absent = false) {
    static std::mutex said_lock;
    static std::set<std::string> said;
    std::string key = std::string(framework_class) + (class_method ? " +" : " -") + selector;
    {
        std::lock_guard<std::mutex> hold(said_lock);
        if (!said.insert(key).second) return;
    }
    if (absent) {
        NSLog(@"ios32: the guest asked for %s (%c[%s %s]); an iPhone 5 has none, and Purple Emulator "
              @"answers as one",
              what, class_method ? '+' : '-', framework_class, selector);
    } else {
        NSLog(@"ios32: the guest asked for %s (%c[%s %s]); Purple Emulator does not open it, and answers "
              @"as a phone whose owner has said no",
              what, class_method ? '+' : '-', framework_class, selector);
    }
}

// Where a refusal is delivered when the framework's header names no queue.
static dispatch_queue_t ios32RefusalQueue() {
    static dispatch_queue_t queue = dispatch_queue_create("ios32.refused-stores", DISPATCH_QUEUE_SERIAL);
    return queue;
}

// An operation queue the guest passed, or the main one where it passed none:
// the phone raised on a nil queue, and a raise here is a launcher's.
static NSOperationQueue* ios32QueueOr(NSOperationQueue* queue) {
    return [queue isKindOfClass:[NSOperationQueue class]] ? queue : [NSOperationQueue mainQueue];
}

static NSError* ios32Refusal(NSString* domain, NSInteger code, NSDictionary* info = nil) {
    return [NSError errorWithDomain:domain code:code userInfo:info];
}

// What a framework's own classes send a store they are handed, answered as
// nothing. A guest makes an event with +[EKEvent eventWithEventStore:] and a
// calendar with +[EKCalendar calendarForEntityType:eventStore:], both on the
// stand-in, and the framework then asks the store things of its own --
// -_registerObject: and -timeZone, on the Mac's EventKit -- which no header
// names. Answered as nil would answer them, the event is made: on the Mac its
// title, dates, alarms and recurrence rules all hold. A message of the
// guest's that the stand-in has no method for is answered the same way --
// the bridge asks -methodSignatureForSelector: of a receiver with no method,
// for the proxies -- where the phone raised. An app that ran on the phone
// never sent its store such a message, and one of a later iOS that asks
// -respondsToSelector: first is still told NO.
#define IOS32_ANSWERS_UNKNOWN_AS_NIL(framework_class)                                         \
    -(NSMethodSignature*)methodSignatureForSelector : (SEL)sel {                              \
        NSMethodSignature* known = [super methodSignatureForSelector:sel];                    \
        return known ? known : [NSMethodSignature signatureWithObjCTypes:"@@:"];              \
    }                                                                                         \
    -(void)forwardInvocation : (NSInvocation*)invocation {                                    \
        static std::atomic<int> told{0};                                                      \
        if (told.fetch_add(1, std::memory_order_relaxed) < 8) {                               \
            NSLog(@"ios32: the framework asked the stand-in %s for -%s, which it answers as " \
                  @"nothing",                                                                 \
                  framework_class, sel_getName(invocation.selector));                         \
        }                                                                                     \
        char none[16] = {};                                                                   \
        [invocation setReturnValue:none];                                                     \
    }

// ---- the photo library ----------------------------------------------------
//
// PHPhotoLibrary and the classes whose class methods read it, refused the way
// ALAssetsLibrary is: +authorizationStatus is PHAuthorizationStatusDenied, and
// +requestAuthorization: calls its handler with it "on an arbitrary serial
// queue", as Photos' documentation of the day put it. A fetch reads nothing
// and answers an empty fetch result, which is what a refused app was given --
// no error and no raise, a library with nothing in it. A change is refused
// and its block is never run: outside a real -performChanges: a change
// request raises, and none of the guest's could be committed anyway. The
// error is the one developers reported for a refused app from iOS 9 to 11
// (NSCocoaErrorDomain 2047, "Photos Access not allowed (authorization status
// 2)"); not measured.
//
// The image managers are substituted too, and answer every request with
// PHInvalidImageRequestID and nothing else: no asset can reach them from a
// library that holds none.
@interface Ios32PhotoFetchResult : NSObject <NSCopying, NSFastEnumeration>
@end

@implementation Ios32PhotoFetchResult
+ (instancetype)ios32Empty {
    static Ios32PhotoFetchResult* none = [[Ios32PhotoFetchResult alloc] init];
    return none;
}
- (id)copyWithZone:(NSZone*)zone { return [self retain]; }
- (NSUInteger)count { return 0; }
- (id)firstObject { return nil; }
- (id)lastObject { return nil; }
// As an empty NSArray raises, which is what PHFetchResult does past its end.
- (id)objectAtIndex:(NSUInteger)index {
    [NSException raise:NSRangeException
                format:@"*** -[PHFetchResult objectAtIndex:]: index %lu beyond bounds for empty fetch result",
                       (unsigned long)index];
    return nil;
}
- (id)objectAtIndexedSubscript:(NSUInteger)index { return [self objectAtIndex:index]; }
- (NSArray*)objectsAtIndexes:(NSIndexSet*)indexes {
    if (indexes.count) [self objectAtIndex:indexes.firstIndex];
    return @[];
}
- (BOOL)containsObject:(id)object { return NO; }
- (NSUInteger)indexOfObject:(id)object { return NSNotFound; }
- (NSUInteger)indexOfObject:(id)object inRange:(NSRange)range { return NSNotFound; }
- (void)enumerateObjectsUsingBlock:(void (^)(id, NSUInteger, BOOL*))block { }
- (void)enumerateObjectsWithOptions:(NSEnumerationOptions)options
                         usingBlock:(void (^)(id, NSUInteger, BOOL*))block { }
- (void)enumerateObjectsAtIndexes:(NSIndexSet*)indexes
                          options:(NSEnumerationOptions)options
                       usingBlock:(void (^)(id, NSUInteger, BOOL*))block {
    if (indexes.count) [self objectAtIndex:indexes.firstIndex];
}
- (NSUInteger)countOfAssetsWithMediaType:(NSInteger)mediaType { return 0; }
- (NSUInteger)countByEnumeratingWithState:(NSFastEnumerationState*)state
                                  objects:(id*)buffer
                                    count:(NSUInteger)len {
    return 0;
}
@end

static Ios32PhotoFetchResult* ios32FetchedNothing(const char* framework_class, const char* selector) {
    ios32SayRefused(framework_class, true, selector, "the photo library");
    return [Ios32PhotoFetchResult ios32Empty];
}

@interface Ios32PhotoLibrary : NSObject
@end

@implementation Ios32PhotoLibrary
+ (instancetype)sharedPhotoLibrary {
    static Ios32PhotoLibrary* one = [[Ios32PhotoLibrary alloc] init];
    return one;
}
// PHAuthorizationStatusDenied.
+ (NSInteger)authorizationStatus {
    ios32SayRefused("PHPhotoLibrary", true, "authorizationStatus", "the photo library");
    return 2;
}
+ (void)requestAuthorization:(void (^)(NSInteger))handler {
    ios32SayRefused("PHPhotoLibrary", true, "requestAuthorization:", "the photo library");
    if (!handler) return;
    dispatch_async(ios32RefusalQueue(), ^{ handler(2); });
}
- (void)registerChangeObserver:(id)observer { }
- (void)unregisterChangeObserver:(id)observer { }
+ (NSError*)ios32Refusal {
    return ios32Refusal(NSCocoaErrorDomain, 2047,
                        @{NSLocalizedDescriptionKey : @"Photos Access not allowed (authorization status 2)"});
}
- (void)performChanges:(dispatch_block_t)changes completionHandler:(void (^)(BOOL, NSError*))completion {
    ios32SayRefused("PHPhotoLibrary", false, "performChanges:completionHandler:", "the photo library");
    if (!completion) return;
    NSError* refused = [Ios32PhotoLibrary ios32Refusal];
    dispatch_async(ios32RefusalQueue(), ^{ completion(NO, refused); });
}
- (BOOL)performChangesAndWait:(dispatch_block_t)changes error:(NSError**)error {
    ios32SayRefused("PHPhotoLibrary", false, "performChangesAndWait:error:", "the photo library");
    if (error) *error = [Ios32PhotoLibrary ios32Refusal];
    return NO;
}
@end

@interface Ios32PhotoAsset : NSObject
@end

@implementation Ios32PhotoAsset
+ (id)fetchAssetsInAssetCollection:(id)collection options:(id)options {
    return ios32FetchedNothing("PHAsset", "fetchAssetsInAssetCollection:options:");
}
+ (id)fetchAssetsWithLocalIdentifiers:(NSArray*)identifiers options:(id)options {
    return ios32FetchedNothing("PHAsset", "fetchAssetsWithLocalIdentifiers:options:");
}
+ (id)fetchKeyAssetsInAssetCollection:(id)collection options:(id)options {
    return ios32FetchedNothing("PHAsset", "fetchKeyAssetsInAssetCollection:options:");
}
+ (id)fetchAssetsWithBurstIdentifier:(NSString*)identifier options:(id)options {
    return ios32FetchedNothing("PHAsset", "fetchAssetsWithBurstIdentifier:options:");
}
+ (id)fetchAssetsWithOptions:(id)options {
    return ios32FetchedNothing("PHAsset", "fetchAssetsWithOptions:");
}
+ (id)fetchAssetsWithMediaType:(NSInteger)mediaType options:(id)options {
    return ios32FetchedNothing("PHAsset", "fetchAssetsWithMediaType:options:");
}
+ (id)fetchAssetsWithALAssetURLs:(NSArray*)urls options:(id)options {
    return ios32FetchedNothing("PHAsset", "fetchAssetsWithALAssetURLs:options:");
}
@end

// None is ever fetched. One an app makes of pictures it has, a transient one, is there with
// its title, and with nothing in it: there are none.
@interface Ios32PhotoCollection : NSObject {
    NSString* _title;
}
@end

@implementation Ios32PhotoCollection
+ (id)ios32Titled:(NSString*)title {
    Ios32PhotoCollection* const made = [[self new] autorelease];
    made->_title = [title copy];
    return made;
}
- (void)dealloc {
    [_title release];
    [super dealloc];
}
- (NSString*)localizedTitle { return _title; }
- (NSString*)localIdentifier { return @""; }
- (BOOL)canContainAssets { return NO; }
- (BOOL)canContainCollections { return NO; }
- (BOOL)canPerformEditOperation:(NSInteger)operation { return NO; }
- (NSDate*)startDate { return nil; }
- (NSDate*)endDate { return nil; }
- (NSArray*)localizedLocationNames { return @[]; }
+ (id)fetchCollectionsInCollectionList:(id)list options:(id)options {
    return ios32FetchedNothing("PHCollection", "fetchCollectionsInCollectionList:options:");
}
+ (id)fetchTopLevelUserCollectionsWithOptions:(id)options {
    return ios32FetchedNothing("PHCollection", "fetchTopLevelUserCollectionsWithOptions:");
}
@end

@interface Ios32PhotoAssetCollection : Ios32PhotoCollection
@end

@implementation Ios32PhotoAssetCollection
+ (id)transientAssetCollectionWithAssets:(NSArray*)assets title:(NSString*)title { return [self ios32Titled:title]; }
+ (id)transientAssetCollectionWithAssetFetchResult:(id)result title:(NSString*)title { return [self ios32Titled:title]; }
- (BOOL)canContainAssets { return YES; }
- (NSInteger)assetCollectionType { return 1; }     // an album
- (NSInteger)assetCollectionSubtype { return 2; }  // and a regular one
- (NSUInteger)estimatedAssetCount { return 0; }
- (id)approximateLocation { return nil; }
+ (id)fetchAssetCollectionsWithLocalIdentifiers:(NSArray*)identifiers options:(id)options {
    return ios32FetchedNothing("PHAssetCollection", "fetchAssetCollectionsWithLocalIdentifiers:options:");
}
+ (id)fetchAssetCollectionsWithType:(NSInteger)type subtype:(NSInteger)subtype options:(id)options {
    return ios32FetchedNothing("PHAssetCollection", "fetchAssetCollectionsWithType:subtype:options:");
}
+ (id)fetchAssetCollectionsContainingAsset:(id)asset withType:(NSInteger)type options:(id)options {
    return ios32FetchedNothing("PHAssetCollection", "fetchAssetCollectionsContainingAsset:withType:options:");
}
+ (id)fetchAssetCollectionsWithALAssetGroupURLs:(NSArray*)urls options:(id)options {
    return ios32FetchedNothing("PHAssetCollection", "fetchAssetCollectionsWithALAssetGroupURLs:options:");
}
+ (id)fetchMomentsInMomentList:(id)list options:(id)options {
    return ios32FetchedNothing("PHAssetCollection", "fetchMomentsInMomentList:options:");
}
+ (id)fetchMomentsWithOptions:(id)options {
    return ios32FetchedNothing("PHAssetCollection", "fetchMomentsWithOptions:");
}
@end

@interface Ios32PhotoCollectionList : Ios32PhotoCollection
@end

@implementation Ios32PhotoCollectionList
+ (id)transientCollectionListWithCollections:(NSArray*)collections title:(NSString*)title { return [self ios32Titled:title]; }
+ (id)transientCollectionListWithCollectionsFetchResult:(id)result title:(NSString*)title { return [self ios32Titled:title]; }
- (BOOL)canContainCollections { return YES; }
- (NSInteger)collectionListType { return 2; }       // a folder
- (NSInteger)collectionListSubtype { return 100; }  // and a regular one
+ (id)fetchCollectionListsContainingCollection:(id)collection options:(id)options {
    return ios32FetchedNothing("PHCollectionList", "fetchCollectionListsContainingCollection:options:");
}
+ (id)fetchCollectionListsWithLocalIdentifiers:(NSArray*)identifiers options:(id)options {
    return ios32FetchedNothing("PHCollectionList", "fetchCollectionListsWithLocalIdentifiers:options:");
}
+ (id)fetchCollectionListsWithType:(NSInteger)type subtype:(NSInteger)subtype options:(id)options {
    return ios32FetchedNothing("PHCollectionList", "fetchCollectionListsWithType:subtype:options:");
}
+ (id)fetchMomentListsWithSubtype:(NSInteger)subtype containingMoment:(id)moment options:(id)options {
    return ios32FetchedNothing("PHCollectionList", "fetchMomentListsWithSubtype:containingMoment:options:");
}
+ (id)fetchMomentListsWithSubtype:(NSInteger)subtype options:(id)options {
    return ios32FetchedNothing("PHCollectionList", "fetchMomentListsWithSubtype:options:");
}
@end

@interface Ios32PhotoImageManager : NSObject
@end

@implementation Ios32PhotoImageManager
+ (instancetype)defaultManager {
    static Ios32PhotoImageManager* one = [[Ios32PhotoImageManager alloc] init];
    return one;
}
// PHInvalidImageRequestID, for every request: there is no asset to load.
- (int32_t)requestImageForAsset:(id)asset
                     targetSize:(CGSize)size
                    contentMode:(NSInteger)mode
                        options:(id)options
                  resultHandler:(void (^)(id, NSDictionary*))handler {
    ios32SayRefused("PHImageManager", false, "requestImageForAsset:targetSize:contentMode:options:resultHandler:",
                    "the photo library");
    return 0;
}
- (int32_t)requestImageDataForAsset:(id)asset
                            options:(id)options
                      resultHandler:(void (^)(NSData*, NSString*, NSInteger, NSDictionary*))handler {
    ios32SayRefused("PHImageManager", false, "requestImageDataForAsset:options:resultHandler:",
                    "the photo library");
    return 0;
}
- (int32_t)requestLivePhotoForAsset:(id)asset
                         targetSize:(CGSize)size
                        contentMode:(NSInteger)mode
                            options:(id)options
                      resultHandler:(void (^)(id, NSDictionary*))handler {
    return 0;
}
- (int32_t)requestPlayerItemForVideo:(id)asset
                             options:(id)options
                       resultHandler:(void (^)(id, NSDictionary*))handler {
    return 0;
}
- (int32_t)requestExportSessionForVideo:(id)asset
                                options:(id)options
                           exportPreset:(NSString*)preset
                          resultHandler:(void (^)(id, NSDictionary*))handler {
    return 0;
}
- (int32_t)requestAVAssetForVideo:(id)asset
                          options:(id)options
                    resultHandler:(void (^)(id, id, NSDictionary*))handler {
    return 0;
}
- (void)cancelImageRequest:(int32_t)request { }
@end

@interface Ios32PhotoCachingImageManager : Ios32PhotoImageManager {
    BOOL _ios32HighQuality;
}
@end

@implementation Ios32PhotoCachingImageManager
- (instancetype)init {
    if ((self = [super init])) _ios32HighQuality = YES;
    return self;
}
- (BOOL)allowsCachingHighQualityImages { return _ios32HighQuality; }
- (void)setAllowsCachingHighQualityImages:(BOOL)allows { _ios32HighQuality = allows; }
- (void)startCachingImagesForAssets:(NSArray*)assets
                         targetSize:(CGSize)size
                        contentMode:(NSInteger)mode
                            options:(id)options {
}
- (void)stopCachingImagesForAssets:(NSArray*)assets
                        targetSize:(CGSize)size
                       contentMode:(NSInteger)mode
                           options:(id)options {
}
- (void)stopCachingImagesForAllAssets { }
@end

// ---- the contacts -----------------------------------------------------------
//
// CNContactStore, iOS 9's replacement for the address book, refused the way
// the address book is. The header says what a refused app gets: the
// completion of a request is called "on an arbitrary queue" with NO and an
// error, and every read and save fails with an error and answers nil or NO --
// CNErrorDomain, CNErrorCodeAuthorizationDenied (100). The description and
// the reason are the framework's own words for it, as its errors read in
// English. The default container's identifier is nil "if the caller lacks
// Contacts authorization".
//
// The contact picker and the contact card are ContactsUI's and are left
// alone: the picker needs no permission, and a card handed this store asks it
// what the framework asks, which is answered as nothing (see
// IOS32_ANSWERS_UNKNOWN_AS_NIL).
@interface Ios32ContactStore : NSObject
@end

@implementation Ios32ContactStore
+ (NSError*)ios32Refusal {
    return ios32Refusal(@"CNErrorDomain", 100, @{
        NSLocalizedDescriptionKey : @"Access Denied",
        NSLocalizedFailureReasonErrorKey : @"This application has not been granted permission to access Contacts.",
    });
}
// CNAuthorizationStatusDenied.
+ (NSInteger)authorizationStatusForEntityType:(NSInteger)entityType {
    ios32SayRefused("CNContactStore", true, "authorizationStatusForEntityType:", "the contacts");
    return 2;
}
- (void)requestAccessForEntityType:(NSInteger)entityType
                 completionHandler:(void (^)(BOOL, NSError*))completion {
    ios32SayRefused("CNContactStore", false, "requestAccessForEntityType:completionHandler:", "the contacts");
    if (!completion) return;
    NSError* refused = [Ios32ContactStore ios32Refusal];
    dispatch_async(ios32RefusalQueue(), ^{ completion(NO, refused); });
}
- (NSArray*)unifiedContactsMatchingPredicate:(NSPredicate*)predicate
                                 keysToFetch:(NSArray*)keys
                                       error:(NSError**)error {
    ios32SayRefused("CNContactStore", false, "unifiedContactsMatchingPredicate:keysToFetch:error:", "the contacts");
    if (error) *error = [Ios32ContactStore ios32Refusal];
    return nil;
}
- (id)unifiedContactWithIdentifier:(NSString*)identifier keysToFetch:(NSArray*)keys error:(NSError**)error {
    ios32SayRefused("CNContactStore", false, "unifiedContactWithIdentifier:keysToFetch:error:", "the contacts");
    if (error) *error = [Ios32ContactStore ios32Refusal];
    return nil;
}
- (BOOL)enumerateContactsWithFetchRequest:(id)request
                                    error:(NSError**)error
                               usingBlock:(void (^)(id, BOOL*))block {
    ios32SayRefused("CNContactStore", false, "enumerateContactsWithFetchRequest:error:usingBlock:", "the contacts");
    if (error) *error = [Ios32ContactStore ios32Refusal];
    return NO;
}
- (NSArray*)groupsMatchingPredicate:(NSPredicate*)predicate error:(NSError**)error {
    ios32SayRefused("CNContactStore", false, "groupsMatchingPredicate:error:", "the contacts");
    if (error) *error = [Ios32ContactStore ios32Refusal];
    return nil;
}
- (NSArray*)containersMatchingPredicate:(NSPredicate*)predicate error:(NSError**)error {
    ios32SayRefused("CNContactStore", false, "containersMatchingPredicate:error:", "the contacts");
    if (error) *error = [Ios32ContactStore ios32Refusal];
    return nil;
}
- (BOOL)executeSaveRequest:(id)request error:(NSError**)error {
    ios32SayRefused("CNContactStore", false, "executeSaveRequest:error:", "the contacts");
    if (error) *error = [Ios32ContactStore ios32Refusal];
    return NO;
}
- (NSString*)defaultContainerIdentifier { return nil; }
IOS32_ANSWERS_UNKNOWN_AS_NIL("CNContactStore")
@end

// ---- the calendars and the reminders ---------------------------------------
//
// EKEventStore, which an app of iOS 4 and 5 used without asking and one of
// iOS 6 on asked first. +authorizationStatusForEntityType: is
// EKAuthorizationStatusDenied, and -requestAccessToEntityType:completion: calls
// its completion with NO and no error -- a refusal is not an error to
// EventKit -- later, and not on the main queue. What a refused store is, the
// header says for the deprecated initialiser: "this event store will not
// contain any calendars for that entity type, and any attempt to save entities
// of that entity type will fail". So there are no sources and no calendars,
// the default calendars are nil, every fetch is empty, and a save fails
// because what it saves can have no calendar: EKErrorNoCalendar for an event
// or a reminder, EKErrorCalendarHasNoSource for a calendar. A removal fails
// with EKErrorEventStoreNotAuthorized, the code EventKit has for this, since
// nothing that store could name was ever in it. A reminders fetch answers an
// empty array, later, unless it was cancelled first.
//
// The guest makes its events and calendars with EventKit's own classes, on
// this store; what they ask of it is answered as nothing (see
// IOS32_ANSWERS_UNKNOWN_AS_NIL).
@interface Ios32ReminderFetch : NSObject {
@public
    std::atomic<bool> cancelled;
}
@end

@implementation Ios32ReminderFetch
@end

@interface Ios32EventStore : NSObject
@end

@implementation Ios32EventStore
// EKAuthorizationStatusDenied, for events and reminders alike.
+ (NSInteger)authorizationStatusForEntityType:(NSUInteger)entityType {
    ios32SayRefused("EKEventStore", true, "authorizationStatusForEntityType:", "the calendars and reminders");
    return 2;
}
+ (NSError*)ios32Refusal:(NSInteger)code {
    return ios32Refusal(@"EKErrorDomain", code);
}
- (void)requestAccessToEntityType:(NSUInteger)entityType completion:(void (^)(BOOL, NSError*))completion {
    ios32SayRefused("EKEventStore", false, "requestAccessToEntityType:completion:", "the calendars and reminders");
    if (!completion) return;
    dispatch_async(ios32RefusalQueue(), ^{ completion(NO, nil); });
}
- (NSString*)eventStoreIdentifier {
    static NSString* one = [[[NSUUID UUID] UUIDString] copy];
    return one;
}
- (NSArray*)sources { return @[]; }
- (id)sourceWithIdentifier:(NSString*)identifier { return nil; }
- (NSArray*)calendars {
    ios32SayRefused("EKEventStore", false, "calendars", "the calendars and reminders");
    return @[];
}
- (NSArray*)calendarsForEntityType:(NSUInteger)entityType {
    ios32SayRefused("EKEventStore", false, "calendarsForEntityType:", "the calendars and reminders");
    return @[];
}
- (id)defaultCalendarForNewEvents { return nil; }
- (id)defaultCalendarForNewReminders { return nil; }
- (id)calendarWithIdentifier:(NSString*)identifier { return nil; }
- (BOOL)saveCalendar:(id)calendar commit:(BOOL)commit error:(NSError**)error {
    ios32SayRefused("EKEventStore", false, "saveCalendar:commit:error:", "the calendars and reminders");
    if (error) *error = [Ios32EventStore ios32Refusal:14];  // EKErrorCalendarHasNoSource
    return NO;
}
- (BOOL)removeCalendar:(id)calendar commit:(BOOL)commit error:(NSError**)error {
    if (error) *error = [Ios32EventStore ios32Refusal:29];  // EKErrorEventStoreNotAuthorized
    return NO;
}
- (id)calendarItemWithIdentifier:(NSString*)identifier { return nil; }
- (NSArray*)calendarItemsWithExternalIdentifier:(NSString*)identifier { return @[]; }
- (BOOL)saveEvent:(id)event span:(NSInteger)span error:(NSError**)error {
    return [self saveEvent:event span:span commit:YES error:error];
}
- (BOOL)saveEvent:(id)event span:(NSInteger)span commit:(BOOL)commit error:(NSError**)error {
    ios32SayRefused("EKEventStore", false, "saveEvent:span:error:", "the calendars and reminders");
    if (error) *error = [Ios32EventStore ios32Refusal:1];  // EKErrorNoCalendar
    return NO;
}
- (BOOL)removeEvent:(id)event span:(NSInteger)span error:(NSError**)error {
    return [self removeEvent:event span:span commit:YES error:error];
}
- (BOOL)removeEvent:(id)event span:(NSInteger)span commit:(BOOL)commit error:(NSError**)error {
    if (error) *error = [Ios32EventStore ios32Refusal:29];
    return NO;
}
- (id)eventWithIdentifier:(NSString*)identifier { return nil; }
- (NSArray*)eventsMatchingPredicate:(NSPredicate*)predicate {
    ios32SayRefused("EKEventStore", false, "eventsMatchingPredicate:", "the calendars and reminders");
    return @[];
}
- (void)enumerateEventsMatchingPredicate:(NSPredicate*)predicate usingBlock:(void (^)(id, BOOL*))block {
    ios32SayRefused("EKEventStore", false, "enumerateEventsMatchingPredicate:usingBlock:",
                    "the calendars and reminders");
}
// A predicate the guest only hands back, matching nothing.
- (NSPredicate*)predicateForEventsWithStartDate:(NSDate*)start endDate:(NSDate*)end calendars:(NSArray*)calendars {
    return [NSPredicate predicateWithValue:NO];
}
- (BOOL)saveReminder:(id)reminder commit:(BOOL)commit error:(NSError**)error {
    ios32SayRefused("EKEventStore", false, "saveReminder:commit:error:", "the calendars and reminders");
    if (error) *error = [Ios32EventStore ios32Refusal:1];  // EKErrorNoCalendar
    return NO;
}
- (BOOL)removeReminder:(id)reminder commit:(BOOL)commit error:(NSError**)error {
    if (error) *error = [Ios32EventStore ios32Refusal:29];
    return NO;
}
- (id)fetchRemindersMatchingPredicate:(NSPredicate*)predicate completion:(void (^)(NSArray*))completion {
    ios32SayRefused("EKEventStore", false, "fetchRemindersMatchingPredicate:completion:",
                    "the calendars and reminders");
    Ios32ReminderFetch* fetch = [[[Ios32ReminderFetch alloc] init] autorelease];
    if (completion) {
        dispatch_async(ios32RefusalQueue(), ^{
            if (!fetch->cancelled.load()) completion(@[]);
        });
    }
    return fetch;
}
- (void)cancelFetchRequest:(id)fetch {
    if ([fetch isKindOfClass:[Ios32ReminderFetch class]]) ((Ios32ReminderFetch*)fetch)->cancelled.store(true);
}
- (NSPredicate*)predicateForRemindersInCalendars:(NSArray*)calendars {
    return [NSPredicate predicateWithValue:NO];
}
- (NSPredicate*)predicateForIncompleteRemindersWithDueDateStarting:(NSDate*)start
                                                            ending:(NSDate*)end
                                                         calendars:(NSArray*)calendars {
    return [NSPredicate predicateWithValue:NO];
}
- (NSPredicate*)predicateForCompletedRemindersWithCompletionDateStarting:(NSDate*)start
                                                                  ending:(NSDate*)end
                                                               calendars:(NSArray*)calendars {
    return [NSPredicate predicateWithValue:NO];
}
// Nothing was saved, so there is nothing to commit.
- (BOOL)commit:(NSError**)error { return YES; }
- (void)reset { }
- (void)refreshSourcesIfNecessary { }
IOS32_ANSWERS_UNKNOWN_AS_NIL("EKEventStore")
@end

// ---- the motion coprocessor --------------------------------------------------
//
// CMMotionActivityManager (iOS 7), CMStepCounter (iOS 7, replaced in 8),
// CMPedometer (iOS 8) and CMAltimeter (iOS 8): an iPhone 5 has the M7's work
// done by nothing and has no barometer, so it answers each "is it available"
// with NO. A query is answered with CMErrorMotionActivityNotAvailable, on the
// operation queue the guest passed or, for CMPedometer, whose header says "a
// serial queue", on ours; a start of updates delivers nothing, there being
// nothing to count.
static NSError* ios32NoCoprocessor() {
    return ios32Refusal(@"CMErrorDomain", 104);  // CMErrorMotionActivityNotAvailable
}

@interface Ios32MotionActivityManager : NSObject
@end

@implementation Ios32MotionActivityManager
+ (BOOL)isActivityAvailable {
    ios32SayRefused("CMMotionActivityManager", true, "isActivityAvailable", "the motion coprocessor", true);
    return NO;
}
- (void)queryActivityStartingFromDate:(NSDate*)start
                               toDate:(NSDate*)end
                              toQueue:(NSOperationQueue*)queue
                          withHandler:(void (^)(NSArray*, NSError*))handler {
    ios32SayRefused("CMMotionActivityManager", false, "queryActivityStartingFromDate:toDate:toQueue:withHandler:",
                    "the motion coprocessor", true);
    if (!handler) return;
    NSError* absent = ios32NoCoprocessor();
    [ios32QueueOr(queue) addOperationWithBlock:^{ handler(nil, absent); }];
}
- (void)startActivityUpdatesToQueue:(NSOperationQueue*)queue withHandler:(void (^)(id))handler {
    ios32SayRefused("CMMotionActivityManager", false, "startActivityUpdatesToQueue:withHandler:",
                    "the motion coprocessor", true);
}
- (void)stopActivityUpdates { }
@end

@interface Ios32StepCounter : NSObject
@end

@implementation Ios32StepCounter
+ (BOOL)isStepCountingAvailable {
    ios32SayRefused("CMStepCounter", true, "isStepCountingAvailable", "the motion coprocessor", true);
    return NO;
}
- (void)queryStepCountStartingFrom:(NSDate*)start
                                to:(NSDate*)end
                           toQueue:(NSOperationQueue*)queue
                       withHandler:(void (^)(NSInteger, NSError*))handler {
    ios32SayRefused("CMStepCounter", false, "queryStepCountStartingFrom:to:toQueue:withHandler:",
                    "the motion coprocessor", true);
    if (!handler) return;
    NSError* absent = ios32NoCoprocessor();
    [ios32QueueOr(queue) addOperationWithBlock:^{ handler(0, absent); }];
}
- (void)startStepCountingUpdatesToQueue:(NSOperationQueue*)queue
                               updateOn:(NSInteger)steps
                            withHandler:(void (^)(NSInteger, NSDate*, NSError*))handler {
    ios32SayRefused("CMStepCounter", false, "startStepCountingUpdatesToQueue:updateOn:withHandler:",
                    "the motion coprocessor", true);
}
- (void)stopStepCountingUpdates { }
@end

@interface Ios32Pedometer : NSObject
@end

@implementation Ios32Pedometer
+ (BOOL)isStepCountingAvailable {
    ios32SayRefused("CMPedometer", true, "isStepCountingAvailable", "the motion coprocessor", true);
    return NO;
}
+ (BOOL)isDistanceAvailable { return NO; }
+ (BOOL)isFloorCountingAvailable { return NO; }
+ (BOOL)isPaceAvailable { return NO; }
+ (BOOL)isCadenceAvailable { return NO; }
+ (BOOL)isPedometerEventTrackingAvailable { return NO; }
- (void)queryPedometerDataFromDate:(NSDate*)start
                            toDate:(NSDate*)end
                       withHandler:(void (^)(id, NSError*))handler {
    ios32SayRefused("CMPedometer", false, "queryPedometerDataFromDate:toDate:withHandler:",
                    "the motion coprocessor", true);
    if (!handler) return;
    NSError* absent = ios32NoCoprocessor();
    dispatch_async(ios32RefusalQueue(), ^{ handler(nil, absent); });
}
- (void)startPedometerUpdatesFromDate:(NSDate*)start withHandler:(void (^)(id, NSError*))handler {
    ios32SayRefused("CMPedometer", false, "startPedometerUpdatesFromDate:withHandler:", "the motion coprocessor",
                    true);
}
- (void)stopPedometerUpdates { }
- (void)startPedometerEventUpdatesWithHandler:(void (^)(id, NSError*))handler {
    ios32SayRefused("CMPedometer", false, "startPedometerEventUpdatesWithHandler:", "the motion coprocessor", true);
}
- (void)stopPedometerEventUpdates { }
@end

@interface Ios32Altimeter : NSObject
@end

@implementation Ios32Altimeter
+ (BOOL)isRelativeAltitudeAvailable {
    ios32SayRefused("CMAltimeter", true, "isRelativeAltitudeAvailable", "a barometer", true);
    return NO;
}
- (void)startRelativeAltitudeUpdatesToQueue:(NSOperationQueue*)queue withHandler:(void (^)(id, NSError*))handler {
    ios32SayRefused("CMAltimeter", false, "startRelativeAltitudeUpdatesToQueue:withHandler:", "a barometer", true);
}
- (void)stopRelativeAltitudeUpdates { }
@end

// ---- speech recognition --------------------------------------------------------
//
// SFSpeechRecognizer, iOS 10, which a guest built against the last SDK that
// made 32-bit code may reach. +authorizationStatus is
// SFSpeechRecognizerAuthorizationStatusDenied, which is 1 here and not 2, and
// +requestAuthorization: answers it on a queue that is not the main one ("The
// system does not guarantee the execution of this block on your app's main
// dispatch queue"). A recognizer is made, says it is not available and
// supports no locale; a task started on it anyway completes at once with an
// error, delivered on the recognizer's -queue, the main queue unless the
// guest set another, as the header says. The error is in the domain the
// framework's errors had then, kAFAssistantErrorDomain, with 1700, the code
// developers saw for a refused app; not measured.
@interface Ios32SpeechRecognitionTask : NSObject {
    NSError* _ios32Error;
}
@end

@implementation Ios32SpeechRecognitionTask
- (instancetype)ios32InitWithError:(NSError*)error {
    if ((self = [super init])) _ios32Error = [error retain];
    return self;
}
- (void)dealloc {
    [_ios32Error release];
    [super dealloc];
}
// SFSpeechRecognitionTaskStateCompleted.
- (NSInteger)state { return 4; }
- (BOOL)isFinishing { return NO; }
- (BOOL)isCancelled { return NO; }
- (NSError*)error { return _ios32Error; }
- (void)finish { }
- (void)cancel { }
@end

@interface Ios32SpeechRecognizer : NSObject {
    NSLocale* _ios32Locale;
    NSOperationQueue* _ios32Queue;
    id _ios32Delegate;  // not retained, as SFSpeechRecognizer's is weak
    NSInteger _ios32Hint;
}
@end

@implementation Ios32SpeechRecognizer
+ (NSSet*)supportedLocales { return [NSSet set]; }
// SFSpeechRecognizerAuthorizationStatusDenied.
+ (NSInteger)authorizationStatus {
    ios32SayRefused("SFSpeechRecognizer", true, "authorizationStatus", "speech recognition");
    return 1;
}
+ (void)requestAuthorization:(void (^)(NSInteger))handler {
    ios32SayRefused("SFSpeechRecognizer", true, "requestAuthorization:", "speech recognition");
    if (!handler) return;
    dispatch_async(ios32RefusalQueue(), ^{ handler(1); });
}
- (instancetype)init { return [self initWithLocale:[NSLocale currentLocale]]; }
- (instancetype)initWithLocale:(NSLocale*)locale {
    if ((self = [super init])) {
        _ios32Locale = [(locale ?: [NSLocale currentLocale]) copy];
        _ios32Queue = [[NSOperationQueue mainQueue] retain];
    }
    return self;
}
- (void)dealloc {
    [_ios32Locale release];
    [_ios32Queue release];
    [super dealloc];
}
- (BOOL)isAvailable { return NO; }
- (NSLocale*)locale { return _ios32Locale; }
- (id)delegate { return _ios32Delegate; }
- (void)setDelegate:(id)delegate { _ios32Delegate = delegate; }
- (NSInteger)defaultTaskHint { return _ios32Hint; }
- (void)setDefaultTaskHint:(NSInteger)hint { _ios32Hint = hint; }
- (NSOperationQueue*)queue { return _ios32Queue; }
- (void)setQueue:(NSOperationQueue*)queue {
    [_ios32Queue autorelease];
    _ios32Queue = [ios32QueueOr(queue) retain];
}
- (Ios32SpeechRecognitionTask*)ios32RefusedTask {
    return [[[Ios32SpeechRecognitionTask alloc]
        ios32InitWithError:ios32Refusal(@"kAFAssistantErrorDomain", 1700)] autorelease];
}
- (id)recognitionTaskWithRequest:(id)request resultHandler:(void (^)(id, NSError*))handler {
    ios32SayRefused("SFSpeechRecognizer", false, "recognitionTaskWithRequest:resultHandler:", "speech recognition");
    Ios32SpeechRecognitionTask* task = [self ios32RefusedTask];
    if (handler) {
        NSError* refused = [task error];
        [_ios32Queue addOperationWithBlock:^{ handler(nil, refused); }];
    }
    return task;
}
- (id)recognitionTaskWithRequest:(id)request delegate:(id)delegate {
    ios32SayRefused("SFSpeechRecognizer", false, "recognitionTaskWithRequest:delegate:", "speech recognition");
    Ios32SpeechRecognitionTask* task = [self ios32RefusedTask];
    SEL finished = @selector(speechRecognitionTask:didFinishSuccessfully:);
    if ([delegate respondsToSelector:finished]) {
        [_ios32Queue addOperationWithBlock:^{
            ((void (*)(id, SEL, id, BOOL))objc_msgSend)(delegate, finished, task, NO);
        }];
    }
    return task;
}
@end

// ---- Siri, Apple Music and the homes ------------------------------------------
//
// INPreferences (iOS 10), SKCloudServiceController (iOS 9.3) and HMHomeManager
// (iOS 8), each of which TCC ends the process for without its string:
// NSSiriUsageDescription, NSAppleMusicUsageDescription and
// NSHomeKitUsageDescription. Siri answers INSiriAuthorizationStatusDenied (2)
// and Apple Music SKCloudServiceAuthorizationStatusDenied (1), on our queue;
// what Apple Music is asked after that fails with
// SKErrorCloudServicePermissionDenied (6). A home manager has no homes, says so
// to its delegate once, on the main queue, as a refused one did, and every
// change fails with HMErrorCodeHomeAccessNotAuthorized (47) on the main queue.
@interface Ios32SiriPreferences : NSObject
@end

@implementation Ios32SiriPreferences
+ (NSInteger)siriAuthorizationStatus {
    ios32SayRefused("INPreferences", true, "siriAuthorizationStatus", "Siri");
    return 2;
}
+ (void)requestSiriAuthorization:(void (^)(NSInteger))handler {
    ios32SayRefused("INPreferences", true, "requestSiriAuthorization:", "Siri");
    if (!handler) return;
    dispatch_async(ios32RefusalQueue(), ^{ handler(2); });
}
// The language the guest reads its own strings in, which needs no permission.
+ (NSString*)siriLanguageCode {
    NSString* first = [[NSLocale preferredLanguages] firstObject];
    return first ?: @"en-US";
}
@end

@interface Ios32CloudServiceController : NSObject
@end

@implementation Ios32CloudServiceController
+ (NSError*)ios32Refusal { return ios32Refusal(@"SKErrorDomain", 6); }
+ (NSInteger)authorizationStatus {
    ios32SayRefused("SKCloudServiceController", true, "authorizationStatus", "Apple Music");
    return 1;
}
+ (void)requestAuthorization:(void (^)(NSInteger))handler {
    ios32SayRefused("SKCloudServiceController", true, "requestAuthorization:", "Apple Music");
    if (!handler) return;
    dispatch_async(ios32RefusalQueue(), ^{ handler(1); });
}
- (void)requestCapabilitiesWithCompletionHandler:(void (^)(NSUInteger, NSError*))completion {
    if (!completion) return;
    NSError* refused = [Ios32CloudServiceController ios32Refusal];
    dispatch_async(ios32RefusalQueue(), ^{ completion(0, refused); });
}
- (void)requestStorefrontIdentifierWithCompletionHandler:(void (^)(NSString*, NSError*))completion {
    if (!completion) return;
    NSError* refused = [Ios32CloudServiceController ios32Refusal];
    dispatch_async(ios32RefusalQueue(), ^{ completion(nil, refused); });
}
- (void)requestPersonalizationTokenForClientToken:(NSString*)token
                            withCompletionHandler:(void (^)(NSString*, NSError*))completion {
    if (!completion) return;
    NSError* refused = [Ios32CloudServiceController ios32Refusal];
    dispatch_async(ios32RefusalQueue(), ^{ completion(nil, refused); });
}
@end

@interface Ios32HomeManager : NSObject {
    id _ios32Delegate;  // not retained, as HMHomeManager's is weak
}
@end

@implementation Ios32HomeManager
+ (NSError*)ios32Refusal { return ios32Refusal(@"HMErrorDomain", 47); }
- (instancetype)init {
    ios32SayRefused("HMHomeManager", false, "init", "the homes");
    return [super init];
}
- (id)delegate { return _ios32Delegate; }
// The delegate is told the homes are loaded once it is there to be told, on
// the next turn of the main queue, and only if it is still the delegate then.
- (void)setDelegate:(id)delegate {
    _ios32Delegate = delegate;
    SEL updated = @selector(homeManagerDidUpdateHomes:);
    if (![delegate respondsToSelector:updated]) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (_ios32Delegate == delegate) ((void (*)(id, SEL, id))objc_msgSend)(delegate, updated, self);
    });
}
- (NSArray*)homes { return @[]; }
- (id)primaryHome { return nil; }
- (void)addHomeWithName:(NSString*)name completionHandler:(void (^)(id, NSError*))completion {
    ios32SayRefused("HMHomeManager", false, "addHomeWithName:completionHandler:", "the homes");
    if (!completion) return;
    NSError* refused = [Ios32HomeManager ios32Refusal];
    dispatch_async(dispatch_get_main_queue(), ^{ completion(nil, refused); });
}
- (void)removeHome:(id)home completionHandler:(void (^)(NSError*))completion {
    if (!completion) return;
    NSError* refused = [Ios32HomeManager ios32Refusal];
    dispatch_async(dispatch_get_main_queue(), ^{ completion(refused); });
}
- (void)updatePrimaryHome:(id)home completionHandler:(void (^)(NSError*))completion {
    if (!completion) return;
    NSError* refused = [Ios32HomeManager ios32Refusal];
    dispatch_async(dispatch_get_main_queue(), ^{ completion(refused); });
}
@end

#undef IOS32_ANSWERS_UNKNOWN_AS_NIL
