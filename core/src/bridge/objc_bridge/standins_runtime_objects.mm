// Part of core/src/bridge/objc_bridge.mm: the bridge's own objects: the handle reapers, an opaque Swift object, a corpse, guest data and the file connection.
namespace ios32 {
// The bridge a reaper made in this session belongs to, or none. Declared ahead
// of the class below, which is a plain Objective-C object and so cannot live
// inside the namespace it needs.
uint64_t bridgeGeneration();
ObjCBridge* bridgeOfGeneration(uint64_t generation);
// The object whose associations this thread is taking off by hand, having
// emptied its entry already: a reaper that goes then has nothing to say. See
// ObjCBridge::sweepLastHeld.
static thread_local const void* t_entry_emptied_by_hand = nullptr;
}  // namespace ios32

// The handle table's notice that an object it names has deallocated. An
// associated object is released when its host is, which is the only hook the
// runtime offers -- and the table needs one, because the retain it takes is not
// the guarantee it looks like.
//
// Two ways it is not, both measured on one screen of a guest. The pool the
// guest opens on its request thread is the one object handleFor may not retain,
// so that entry dangles the moment the guest drains it. And nine
// __NSDictionaryM the table did retain deallocate anyway, once per request,
// inside the very pool pop -- __NSThreadPerformPerform, _CFAutoreleasePoolPop
// -- that both crash reports end in. Either way the table goes on handing out
// the address: the bridge gives it to a framework, which retains it,
// autoreleases it, and faults reading its isa when that pool drains, with
// nothing in the log because nothing went wrong anywhere the bridge can see.
//
// The generation is what makes a reaper outliving its session harmless: an
// object handed to a framework can be released long after the bridge that named
// it has gone, and the table it would reach then is a different one.
@interface Ios32HandleReaper : NSObject {
@public
    uint64_t reaper_generation;
    void* reaper_object;
    uint32_t reaper_handle;
}
@end

@implementation Ios32HandleReaper
- (void)dealloc {
    if (reaper_object == ios32::t_entry_emptied_by_hand) {
        [super dealloc];
        return;
    }
    if (ios32::ObjCBridge* b = ios32::bridgeOfGeneration(reaper_generation)) {
        b->forgetHandle(reaper_handle, reaper_object);
    }
    [super dealloc];
}
@end

// The same notice for a container made with null callbacks, whose entry in
// plain_pointer_containers_ is keyed by nothing but its address. See
// noteHoldsPlainPointers.
// A window on its way out, attached to it: what is attached goes once
// UIWindow's own -dealloc is over. See ObjCBridge::hearTheWindowsEnd.
@interface Ios32WindowEnd : NSObject {
@public
    uint64_t end_generation;
    const void* end_of;
}
@end

@implementation Ios32WindowEnd
- (void)dealloc {
    if (ios32::ObjCBridge* b = ios32::bridgeOfGeneration(end_generation)) b->windowHasEnded(end_of);
    [super dealloc];
}
@end

// Hung on a controller that others were said to have for their parent, by the key:
// as it goes, each of them is asked about. See aSaidParentHasEnded.
@interface Ios32SaidParentEnd : NSObject {
@public
    NSHashTable* end_pages;  // weakly
    const void* end_parent;
    void (*end_tell)(id page, const void* parent);
}
@end

@implementation Ios32SaidParentEnd
- (void)dealloc {
    @autoreleasepool {
        for (id page in end_pages.allObjects) end_tell(page, end_parent);
    }
    [end_pages release];
    [super dealloc];
}
@end

@interface Ios32PlainContainerReaper : NSObject {
@public
    uint64_t reaper_generation;
    const void* reaper_container;
}
@end

@implementation Ios32PlainContainerReaper
- (void)dealloc {
    if (ios32::ObjCBridge* b = ios32::bridgeOfGeneration(reaper_generation)) {
        b->forgetPlainPointers(reaper_container);
    }
    [super dealloc];
}
@end

// An NSMutableData whose bytes are the guest's own, so that what the guest
// writes through -mutableBytes is what the object holds.
//
// It has to be a subclass, which is the part that is not obvious.
// -[NSMutableData initWithBytesNoCopy:length:freeWhenDone:] **copies** -- with
// freeWhenDone:NO and with YES alike, measured on this Foundation against a
// 1.7 MB buffer -- because a mutable data has to be able to grow and will not
// do that inside a buffer it was lent. Only the immutable NSData keeps the
// pointer it is handed. So the one way to have an NSMutableData over guest
// memory is to be the object that answers -bytes.
//
// (Which means -initWithLength:/-initWithCapacity: below, written before this
// was known, does not do what its comment says: what it builds is a Foundation
// data over a copy, and the guest gets a copy of the copy. No staged app has
// been seen taking that path, so it is left as it is rather than changed
// untested; see docs/ and the report this came from.)
//
// -length, -bytes, -mutableBytes and -setLength: are the whole of NSData's and
// NSMutableData's primitive set. -getBytes:, -subdataWithRange:,
// -appendBytes:length:, CFDataGetBytePtr and -[AVAudioPlayer initWithData:] are
// all built on them; each was checked against a real 1.7 MB M4A, and the player
// that came out had the same duration as one built from a plain NSData of the
// same bytes.
//
// The block is not freed with the object, as the one in -initWithLength: is
// not: the guest may still hold the address -mutableBytes gave it, and the
// arena goes when the session does.
// A stand-in for a guest object whose class this side cannot make.
//
// Swift builds classes the Objective-C runtime was never meant to read: the
// word where a class_ro_t belongs holds something else entirely, so
// materialiseClass has nothing to work from. The object is still a real object
// to the guest, and it still ends up in an NSMutableArray -- which retains it,
// and retaining raw guest bytes is where the host went down.
//
// This carries nothing but the guest address it stands for. Every message to
// it goes back through the trampoline the same way a synthesised class's does;
// what it cannot do is answer one the guest never declared, which is the same
// limit every stand-in here has.
@interface Ios32OpaqueSwiftObject : NSObject <NSCopying>
@end
@implementation Ios32OpaqueSwiftObject
// Immutable as far as anything here is concerned -- it carries nothing but
// the guest address it stands for -- so a copy is itself. Needed because a
// Swift object put into a dictionary is copied as its key, and an unrecognised
// copyWithZone: is what ended the launch once the objects stopped crashing.
- (id)copyWithZone:(NSZone*)zone {
    (void)zone;
    return [self retain];
}
// Not freed while the session that made it still names it. The map answers
// with this object for the guest address it stands for for as long as the
// session runs, so a count that comes up short -- a release the guest was
// never owed, which the ledger now declines, or one nothing here has met yet
// -- would leave every later mention of the address naming freed memory, and
// the host collections still holding it releasing it again. Left allocated
// instead, as a synthesised class's stand-in is; see guestDealloc. The
// session gives it back when it ends, out of the map first; see
// releaseHandles.
- (void)dealloc {
    if (ios32::ObjCBridge* b = ios32::ObjCBridge::live()) {
        if (b->swiftObjectOf(self)) {
            static std::atomic<uint32_t> kept{0};
            if (kept.fetch_add(1, std::memory_order_relaxed) < 5) {
                NSLog(@"ios32: a stand-in its session still names came to a count "
                      @"of zero; kept rather than freed");
            }
            return;
        }
    }
    [super dealloc];
}
@end

// The class a recycled instance's isa is set to -- a corpse the runtime can
// still talk about.
//
// The free mark used to be a constant, and the constant was the crash: an
// autorelease pool that outlived the instance released the mark as an object,
// and libobjc read 0x1032F2EE as a class. The pools cannot be audited from
// here -- frameworks pool what they enumerate on their own threads -- and a
// count that comes up short somewhere in two runtimes' worth of mirrored
// retains is a fact of this bridge's life. What can be promised is that the
// corpse is inert: retain and release of it move nothing, a message to it
// fails the send instead of the process, and the recycler recognises its own
// mark by this class exactly as it recognised the constant.
// What a framework holds for a guest block whose shape nobody knows.
//
// An instance is not made by +alloc: it is the wrapper blockFor builds, laid
// out as a block literal -- isa, flags, reserved, invoke, descriptor -- with
// this class where a block's class would be. So it can be called as a block
// by anything that loads its invoke, and to everything else it is an object
// under NSObject: it answers -methodSignatureForSelector: and is sent the
// methods a guest's category put on NSObject, where an NSBlock handed to
// today's NSInvocation is called through its invoke instead and never sent
// the selector. See blockFor.
//
// It lives as long as the process, as every wrapper does, so its memory
// management is a global block's: nothing.
@interface Ios32HeldBlock : NSObject <NSCopying>
@end
@implementation Ios32HeldBlock
- (id)retain {
    return self;
}
- (oneway void)release {
}
- (id)autorelease {
    return self;
}
- (NSUInteger)retainCount {
    return NSUIntegerMax;
}
- (id)copyWithZone:(NSZone*)zone {
    (void)zone;
    return self;
}
- (void)dealloc {
    // Never reached, and never to free what +alloc did not make.
    return;
    [super dealloc];
}
@end

// An invocation holding a guest's word where its signature says an object: a
// pointer into the guest's own memory, or a number, cast to id. On a device
// -setArgument:atIndex: copies the word, -invoke hands it to the method and the
// method casts it back; cocos2d's CallFuncND does that with whatever `data` it
// is given. So it goes in as base + word, which handleFor gives back as the
// word, and nothing asks it anything on the way.
//
// Two things would. -retainArguments, which NSTimer and NSInvocationOperation
// send, retains it, and a method of a framework's messages it: either ends the
// launcher where a device ended the app. The word is taken out before both,
// and nil is what is left there.
//
// The guest is given one of these for every invocation it makes. It cannot be
// made one later: an invocation signs what it holds with its class, and one
// whose class is changed stops the process as it is sent ("Corrupt NSInvocation
// detected"). So one a framework made and handed the guest carries no word.
@interface Ios32WordInvocation : NSInvocation
@end

static char g_ios32_words_carried;

// Notes that `inv` holds `word` at `at`; false where it cannot, and nil belongs
// there: its arguments are retained already, or a framework made it.
static bool Ios32CarryAWord(NSInvocation* inv, NSUInteger at, uint32_t word) {
    if (at < 2 || object_getClass(inv) != [Ios32WordInvocation class] || inv.argumentsRetained) return false;
    NSMutableDictionary* words = objc_getAssociatedObject(inv, &g_ios32_words_carried);
    if (!words) {
        words = [NSMutableDictionary dictionary];
        objc_setAssociatedObject(inv, &g_ios32_words_carried, words, OBJC_ASSOCIATION_RETAIN);
    }
    words[@(at)] = @(word);
    return true;
}

// And that something else is there now.
static void Ios32CarryNoWord(NSInvocation* inv, NSUInteger at) {
    if (object_getClass(inv) == [Ios32WordInvocation class])
        [(NSMutableDictionary*)objc_getAssociatedObject(inv, &g_ios32_words_carried) removeObjectForKey:@(at)];
}

@implementation Ios32WordInvocation

- (Class)class {
    return [NSInvocation class];
}

- (void)ios32TakeOutTheWords {
    NSDictionary* words = [objc_getAssociatedObject(self, &g_ios32_words_carried) retain];
    objc_setAssociatedObject(self, &g_ios32_words_carried, nil, OBJC_ASSOCIATION_RETAIN);
    for (NSNumber* at in words) {
        id none = nil;
        [self setArgument:&none atIndex:at.unsignedIntegerValue];
        static std::atomic<int> said{0};
        if (said.fetch_add(1) < 20) {
            NSLog(@"ios32: invocation argument %@ is %#x, which cannot be an object; nil instead", at,
                  [words[at] unsignedIntValue]);
        }
    }
    [words release];
}

- (void)retainArguments {
    [self ios32TakeOutTheWords];
    [super retainArguments];
}

- (void)ios32TakeOutTheWordsUnlessGuest:(id)target {
    ios32::ObjCBridge* const bridge = ios32::ObjCBridge::live();
    if (!bridge || !self.selector || !bridge->guestImplements((void*)target, sel_getName(self.selector)))
        [self ios32TakeOutTheWords];
}

// The device's own setter, which a guest that asks first whether the device has it sends
// this way more often than any other.
- (BOOL)ios32SetsTheDevice:(id)target {
    if (!self.selector || strcmp(sel_getName(self.selector), "setOrientation:") != 0 ||
        self.methodSignature.numberOfArguments != 3)
        return NO;
    long to = 0;
    NSUInteger wide = 0;
    NSGetSizeAndAlignment([self.methodSignature getArgumentTypeAtIndex:2], &wide, nullptr);
    if (wide > sizeof to) return NO;
    [self getArgument:&to atIndex:2];
    return ios32::setsTheDevice((void*)target, sel_getName(self.selector), to);
}

- (void)invoke {
    if ([self ios32SetsTheDevice:self.target]) return;
    [self ios32TakeOutTheWordsUnlessGuest:self.target];
    if (!ios32::ObjCBridge::invokeAsDeclared((void*)self, (void*)self.target)) [super invoke];
}

- (void)invokeWithTarget:(id)target {
    if ([self ios32SetsTheDevice:target]) return;
    [self ios32TakeOutTheWordsUnlessGuest:target];
    if (!ios32::ObjCBridge::invokeAsDeclared((void*)self, (void*)target)) [super invokeWithTarget:target];
}

@end

// What a framework is handed when the guest it was talking to has stopped.
//
// After a death the trampolines all answer nil, and nil is where the process
// actually dies: UIKit is part way through a layout or a nib and goes on
// driving the guest's own views for the rest of that turn -- the phone's log
// shows sizeThatFits:, respondsToSelector:, observeValueForKeyPath: and
// initWithCoder: all failing in a row -- and then hands one of those nils to
// objc_setAssociatedObject, which dereferences it. `fault at 0x0, outside the
// guest`, twice in one session, and the whole launcher goes with it.
//
// A shared object that swallows everything is the answer that lets UIKit wind
// down instead. It answers no to every question, zero to every value, and
// itself to anything that wants an object back, and it is never freed. That is
// not a good object; it is a very much better one than nil for the two turns
// between a guest's death and its teardown.
//
// Not used while the guest is alive: a live guest returning nil means nil.
@interface Ios32Corpse : NSObject
@end
@implementation Ios32Corpse
+ (instancetype)shared {
    static Ios32Corpse* one;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ one = [[Ios32Corpse alloc] init]; });
    return one;
}
// Everything, rather than a list of what UIKit happened to send last time.
// The signature says "returns an object, takes objects", which is wrong for a
// method that returns a struct and right for the ones that matter; a wrong
// return here is read as zero, which is what the caller would have got from
// nil anyway.
- (NSMethodSignature*)methodSignatureForSelector:(SEL)sel {
    NSMethodSignature* real = [super methodSignatureForSelector:sel];
    if (real) return real;
    return [NSMethodSignature signatureWithObjCTypes:"@@:@@@@"];
}
- (void)forwardInvocation:(NSInvocation*)invocation {
    // Zero, whatever width the caller is expecting. An object return is left
    // at zero rather than made self: a framework that walks what it is given
    // would walk this one for ever.
    NSUInteger len = invocation.methodSignature.methodReturnLength;
    if (!len) return;
#if TARGET_OS_IPHONE
    // Any of UIKit's ways of asking for traits, not only -traitCollection
    // below: the fallback-environment walk asks through selectors of its own
    // and words the refusal as -traitCollection whichever it used.
    if (len == sizeof(id) && *invocation.methodSignature.methodReturnType == '@' &&
        strstr(sel_getName(invocation.selector), "raitCollection")) {
        UITraitCollection* traits = [self traitCollection];
        [invocation setReturnValue:&traits];
        return;
    }
#endif
    std::vector<uint8_t> zero(len, 0);
    [invocation setReturnValue:zero.data()];
}
- (BOOL)respondsToSelector:(SEL)sel {
    return YES;
}
- (BOOL)isKindOfClass:(Class)cls {
    return NO;
}
- (BOOL)conformsToProtocol:(Protocol*)p {
    return NO;
}
- (instancetype)retain {
    return self;
}
- (oneway void)release {
}
- (instancetype)autorelease {
    return self;
}
- (NSUInteger)retainCount {
    return NSUIntegerMax;
}
// Nor freed, whoever asks. A corpse is the shared one, which nothing releases,
// or a guest instance the session took apart at teardown -- and those bytes are
// the guest's window, which malloc never handed out. Retain and release are
// inert above, but -dealloc can still arrive directly: UIKit has libobjc run a
// view's -dealloc on the main thread, as a function on the main queue, and
// a view can begin its dealloc on a worker just before the app calls exit(0).
// The session ends, the view becomes a corpse, and the deferred -dealloc
// reaches NSObject's, which frees window memory and takes the launcher down
// after the app has closed.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wobjc-missing-super-calls"
- (void)dealloc {
}
#pragma clang diagnostic pop
// And key-value observing, which NSObject implements for real and so never
// reaches the forwarding above. A framework that observed a guest object
// unregisters when it is itself torn down, which can be after the session
// made that object a corpse: where a map view held a guest annotation,
// MKAnnotationManager's removeObserver:forKeyPath: on the corpse raised "not
// registered as an observer" out of an autorelease pool and ended the
// launcher just after the app was closed. Nothing is registered on a corpse,
// so there is nothing to add or remove.
- (void)addObserver:(NSObject*)observer
         forKeyPath:(NSString*)keyPath
            options:(NSKeyValueObservingOptions)options
            context:(void*)context {
}
- (void)removeObserver:(NSObject*)observer forKeyPath:(NSString*)keyPath {
}
#if TARGET_OS_IPHONE
// And a trait collection, which UIKit will not take nil for. A guest view
// controller a framework still held as its fallback trait environment became a
// corpse at teardown, and the launcher's own SwiftUI tab bar, resolving a
// symbol image a moment later, asked it: "<Ios32Corpse> returned nil from
// -traitCollection, which is not allowed", raised out of the hosting view's
// transaction, and the launcher was gone after the guest closed. The screen's
// is the one answer with nothing of the dead guest in it.
- (UITraitCollection*)traitCollection {
    UITraitCollection* screen = [UIScreen mainScreen].traitCollection;
    return screen ? screen : [[[UITraitCollection alloc] init] autorelease];
}
#endif
- (void)removeObserver:(NSObject*)observer
            forKeyPath:(NSString*)keyPath
               context:(void*)context {
}
- (void*)observationInfo {
    return nullptr;
}
- (void)setObservationInfo:(void*)observationInfo {
}
@end

@interface Ios32GuestData : NSMutableData {
    ios32::GuestHeap* _heap;
    ios32::GuestMemory* _memory;
    uint32_t _addr;
    uint32_t _len;
    // The bytes the block at _addr was asked for, which a capacity makes more
    // than the length: see -ios32SetRoom: and guestData().
    uint32_t _room;
    BOOL _said_short;
}
- (instancetype)initWithGuestBlock:(uint32_t)addr
                            length:(uint32_t)len
                              heap:(ios32::GuestHeap*)heap
                            memory:(ios32::GuestMemory*)memory;
// Where the bytes are, for a guest that asks for the pointer itself.
- (uint32_t)ios32GuestAddress;
// A data made with a capacity has that many bytes behind -mutableBytes while
// its length is still nought, as Foundation's of the era had.
- (void)ios32SetRoom:(uint32_t)room;
- (uint32_t)ios32Room;
@end

@implementation Ios32GuestData
- (instancetype)initWithGuestBlock:(uint32_t)addr
                            length:(uint32_t)len
                              heap:(ios32::GuestHeap*)heap
                            memory:(ios32::GuestMemory*)memory {
    // [super init], not [super initWithLength:]: the latter would allocate the
    // host storage this exists to do without.
    if ((self = [super init])) {
        _addr = addr;
        _len = len;
        _room = len;
        _heap = heap;
        _memory = memory;
    }
    return self;
}
- (void)ios32SetRoom:(uint32_t)room { _room = room; }
- (uint32_t)ios32Room { return _room; }
- (NSUInteger)length { return _len; }
- (const void*)bytes { return _memory->host(_addr); }
- (void*)mutableBytes { return _memory->host(_addr); }
- (uint32_t)ios32GuestAddress { return _addr; }
- (void)setLength:(NSUInteger)length {
    // Through the guest's own heap, so that growing does not move the storage
    // out of guest memory and undo the point of this class. A guest still
    // holding the address -mutableBytes gave it has a stale pointer afterwards,
    // exactly as it would have had with a host-side data -- guestData() already
    // says there is nothing to be done for that pointer.
    if (length == _len) return;
    uint32_t want = static_cast<uint32_t>(length);
    uint32_t addr = _heap->realloc(_addr, want ? want : 1);
    if (!addr) {
        // Out of arena. The length used to simply stand, which is quiet and
        // is its own kind of lie: a guest that appended a megabyte and reads
        // back a length of nought has been told the download was empty rather
        // than that it did not fit. Said once per data, because a delegate
        // that fails one append fails every one after it.
        if (!_said_short) {
            _said_short = YES;
            NSLog(@"ios32: a guest NSMutableData could not grow from %u to %u "
                  @"bytes; the guest will read the shorter length",
                  _len, want);
        }
        return;
    }
    if (want > _len) memset(_memory->host(addr) + _len, 0, want - _len);
    _addr = addr;
    _len = want;
    _room = want;
}
@end

// A file: URL served from disk, because NSURLConnection has stopped doing it.
//
// An app of this era loads its own content through the same class it loads a
// web page with: Unity's WWW takes a URL whatever the scheme, and a game's
// asset bundles are file: URLs into its own Data/Raw. NSURLConnection answered
// those once. It does not any more -- it is a shim over NSURLSession now, and
// a data task refuses a file: URL -- and what the guest sees is not a refusal
// but silence: a guest that asks for a file of its own waited six hundred
// milliseconds without one didReceiveData: or one didFailWithError:, then read
// the empty NSMutableData its delegate had accumulated and dereferenced the
// null its byte pointer had to be.
//
// A local file is not a network request, so it is read here rather than asked
// for. The three callbacks a delegate is written against arrive in the order
// and on the thread they always did -- the main queue, one turn later, which
// is what "asynchronous" means to code expecting a run loop -- and the whole
// file arrives as one didReceiveData:, which is a shape every such delegate
// already handles because a fast connection produced it.
//
// The delegate is held as NSURLConnection holds it: NSURLConnection.h says the
// connection keeps a strong reference to its delegate until it has finished
// loading, failed or been cancelled. Measured on macOS's and Mac Catalyst's
// Foundation with a file: URL, a delegate's count goes from one to two in the
// initialiser, started or not, and the delegate is freed once the last
// callback has returned -- after didFinishLoading:, after didFailWithError: --
// or a turn after a -cancel. A connection never started and never cancelled
// keeps it. A guest of the era is written against that: an object that
// fetches something makes the connection with itself as the delegate, is
// released by whoever asked it to fetch, and is freed by the connection when
// it is done. Not held, it was freed at once and the callbacks one turn later
// went to its block. The hold goes back on the pump's next turn, as the
// framework's goes back a turn after a -cancel.
@interface Ios32FileConnection : NSObject {
    NSURLRequest* _request;
    // Named until the delegate has heard the last of it; held while
    // _delegateHeld says so. See -ios32LetGoOfDelegate.
    id _delegate;
    BOOL _delegateHeld;
    // The bridge that made this, so the delivery can be put on its pump. Held
    // as a plain pointer and given at construction rather than looked up: the
    // one this connection belongs to is the one that was running when the
    // guest asked for it, and it does not outlive the session that made it.
    ios32::ObjCBridge* _bridge;
    BOOL _started;
    BOOL _cancelled;
}
- (instancetype)initWithRequest:(NSURLRequest*)request
                       delegate:(id)delegate
                         bridge:(ios32::ObjCBridge*)bridge;
@end

// The error of a file: URL that could not be read, as the loading system says
// it: a missing file is NSURLErrorDomain -1100 on an iPhone 5, where reading
// the file says NSCocoaErrorDomain 260.
static NSError* Ios32FileLoadingError(NSURL* url) {
    BOOL is_directory = NO;
    const BOOL exists = [NSFileManager.defaultManager fileExistsAtPath:url.path isDirectory:&is_directory];
    const NSInteger code = !exists ? NSURLErrorFileDoesNotExist
                           : is_directory ? NSURLErrorFileIsDirectory
                                          : NSURLErrorNoPermissionsToReadFile;
    NSString* why = !exists ? @"The requested URL was not found on this server."
                    : is_directory ? @"file is directory"
                                   : @"You do not have permission to access the requested resource.";
    return [NSError errorWithDomain:NSURLErrorDomain
                               code:code
                           userInfo:@{
                               NSLocalizedDescriptionKey : why,
                               NSURLErrorFailingURLErrorKey : url,
                               NSURLErrorFailingURLStringErrorKey : url.absoluteString,
                           }];
}

@implementation Ios32FileConnection
- (instancetype)initWithRequest:(NSURLRequest*)request
                       delegate:(id)delegate
                         bridge:(ios32::ObjCBridge*)bridge {
    if ((self = [super init])) {
        _bridge = bridge;
        _request = [request retain];
        // Held from here, started or not, as NSURLConnection's initialiser
        // holds it; see the class.
        _delegate = delegate;
        _delegateHeld = delegate != nil;
        [_delegate retain];
    }
    return self;
}
// The delegate has heard the last of this connection: the connection names it
// no longer, and the hold goes back on the pump's next turn, so that a
// delegate whose own callback cancelled the connection is not freed under
// that callback. Not with -autorelease: a -cancel may come from a guest's
// thread inside a pool it opened once and never drains, and a delegate put
// in that pool would be held for good.
- (void)ios32LetGoOfDelegate {
    id delegate = _delegate;
    const BOOL held = _delegateHeld;
    _delegate = nil;
    _delegateHeld = NO;
    if (!held) return;
    if (_bridge) {
        _bridge->queueHostWork(^{ [delegate release]; });
    } else {
        [delegate autorelease];
    }
}
- (void)dealloc {
    // A connection that goes before it is done -- never started, or kept
    // until the session's end -- still holds its delegate.
    if (_delegateHeld) [_delegate release];
    [_request release];
    [super dealloc];
}
- (void)start {
    if (_started) return;
    _started = YES;
    // Not on the main queue, and not here.
    //
    // The main queue was the first try and the bytes arrived nowhere: a guest
    // inside a frame does not go back to its run loop, and the whole of one
    // request, a ninety-millisecond collection and the fault that followed
    // fitted between two display ticks.
    //
    // Delivering inline was the second, and it is worse in a way that took a
    // decompiler to see. Unity does not keep the delegate in the ObjC object
    // it hands over; it keeps it in its own WWW record, at +0x30, and it puts
    // it there when +newDelegateWithURL:udata: *returns*. Delivered inline the
    // callbacks run while that call is still on the stack, so the record is
    // empty and Unity's own `[[delegate data] bytes]` reads a delegate pointer
    // of 0x18, or 0x21, or whatever was in the field. Every delivery failed
    // that way -- including the two that looked like they had worked, because
    // what the app did with those it did through a different path.
    //
    // The pump is the answer, and it already exists for exactly this: it is
    // where queued blocks and camera frames are given to the guest, and it is
    // the one place that has decided the moment is safe. One turn later, after
    // the guest's own call stack has unwound.
    if (!_bridge) return;
    [self retain];
    _bridge->queueHostWork(^{
        [self ios32Deliver];
        [self release];
    });
}

- (void)cancel {
    _cancelled = YES;
    [self ios32LetGoOfDelegate];
}
// Answered so that a guest which schedules its connection by hand -- which is
// what an app does when it wants the loading modes as well -- is not sending
// to something that does not know the selector. There is nothing to schedule:
// the delivery is already on the main queue.
- (void)scheduleInRunLoop:(NSRunLoop*)loop forMode:(NSString*)mode {}
- (void)unscheduleFromRunLoop:(NSRunLoop*)loop forMode:(NSString*)mode {}
- (void)setDelegateQueue:(NSOperationQueue*)queue {}
- (NSURLRequest*)originalRequest { return _request; }
- (NSURLRequest*)currentRequest { return _request; }

- (void)ios32Deliver {
    if (_cancelled) return;
    id d = _delegate;
    if (!d) {
        NSLog(@"ios32: net: %@ has no delegate to give the bytes to",
              _request.URL.path);
        return;
    }
    NSError* err = nil;
    NSData* data = [NSData dataWithContentsOfURL:_request.URL
                                         options:NSDataReadingMappedIfSafe
                                           error:&err];
    if (!data) {
        NSLog(@"ios32: net: %@ could not be read: %@", _request.URL.path,
              err.localizedDescription);
        if ([d respondsToSelector:@selector(connection:didFailWithError:)]) {
            [d connection:(NSURLConnection*)self didFailWithError:Ios32FileLoadingError(_request.URL)];
        }
        [self ios32LetGoOfDelegate];
        return;
    }
    // The length matters as much as the bytes: Unity's WWW reports progress
    // out of it, and a delegate that was told nothing divides by zero or
    // reports a download that never advances.
    NSURLResponse* resp = [[[NSURLResponse alloc]
        initWithURL:_request.URL
           MIMEType:@"application/octet-stream"
        expectedContentLength:(NSInteger)data.length
       textEncodingName:nil] autorelease];
    // Outside any trace budget. Twice now the question "did the callbacks
    // happen at all" has cost a device round trip, and the trace that would
    // have answered it was spent on the launch.
    NSLog(@"ios32: net: %lu bytes of %@ going to %s",
          (unsigned long)data.length, _request.URL.lastPathComponent,
          class_getName(object_getClass(d)));
    if ([d respondsToSelector:@selector(connection:didReceiveResponse:)]) {
        [d connection:(NSURLConnection*)self didReceiveResponse:resp];
    }
    if (_cancelled || !(d = _delegate)) return;
    if ([d respondsToSelector:@selector(connection:didReceiveData:)]) {
        [d connection:(NSURLConnection*)self didReceiveData:data];
    }
    if (_cancelled || !(d = _delegate)) return;
    if ([d respondsToSelector:@selector(connectionDidFinishLoading:)]) {
        [d connectionDidFinishLoading:(NSURLConnection*)self];
    }
    [self ios32LetGoOfDelegate];
    NSLog(@"ios32: net: %@ delivered", _request.URL.lastPathComponent);
}
@end
