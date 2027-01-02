# The bridge

The bridge is thunk-based (winevdm-shaped), not HLE (touchHLE-shaped): a guest
call is marshalled into the real framework rather than into a reimplementation
of it, and only removed or behaviourally changed APIs get shims of their own.
Every import in a converted image is a trap address that names it, and
`core/src/bridge/objc_bridge.mm` is where a trap is dispatched: Objective-C
messages are handled there, and everything else goes to the bridge that
answers that name.

The two largest bridges are each one file to the compiler and many to a
reader: `objc_bridge.mm` and `libc_bridge.mm` include the parts in the
directories of their names. In `objc_bridge/`, the `dispatch_*.mm` parts are
`ObjCBridge::dispatchBody` -- the imports answered on that side, cut where the
names change subject -- and `msgsend_body_*.mm` are `ObjCBridge::msgSendBody` in
the order it runs; the rest are named for what they hold (`handles.mm`,
`turn.mm`, `trampoline_call.mm`). In `libc_bridge/`, the `call_*.mm` parts are
`LibcBridge::call`. Each part's first line says what it is.

## The Objective-C boundary

Guest objects are 32-bit; native ones are 64-bit with tagged pointers and
non-pointer isa, so nothing can be shared directly. Every native object the
guest sees is a token in a reserved, deliberately unmapped guest range — code
that dereferences one instead of messaging it faults visibly.

Marshalling is driven by the *native* method's type encoding rather than by
per-selector glue: the encoding states how many arguments there are and what
each one is, which is exactly the information needed to bridge the
pointer-width difference. Guest classes become real native classes via
`objc_allocateClassPair`, with the guest's ivars appended after the native
superclass's and the guest's `_OBJC_IVAR_$_*` offset globals rewritten with
whatever the native runtime decided. Non-fragile ivars are what make that legal.

A Swift class is the other way about: its instance is a block of the guest's with
the guest's metadata in its first word and a stand-in on this side
(`swiftProxyFor`), and its ivars stay where the image put them. That is where a
library's class above it has its own, when its header does not say so. The
guest's runtime moved a class past what its superclass turned out to hold, and so
is a Swift class here past the last ivar of the guest's Objective-C classes above
it, as they lie on this side (`ivarsAboveSwiftClass`,
`check_a_swift_class_begins_where_the_ivars_above_it_end`). One whose instances
Swift counts itself is left alone: its code has its offsets as constants.

Swift frees such an object into the guest's own heap and says nothing here, and
the next block of its size is the same one. So a stand-in is for what lies at the
address now: the class_t it was made for is kept with it, and one whose object
has made way for another class's is put away, to be taken up again when its own
class is back there (`standInIsForAnother`, `putStandInAway`,
`check_a_stand_in_is_for_what_lies_there_now`).

Who counts it is the class's affair. Swift's own roots bring a `-retain` and a
`-release` that move the count in the block, and the runtime's calls send them:
compiled Swift takes a reference with `objc_retain` and gives the same one back
with `swift_unknownRelease`, which counts down by itself. So every call that
takes or gives back a reference -- `objc_retain` and its kin, `objc_storeStrong`,
a retaining property, a weak load, `CFRetain`, a block's capture, a pool -- has
the guest's method do it and counts nothing beside it, and the ledger of what the
guest took turns no `-release` of one away
(`core/src/bridge/objc_bridge/swift_counts.mm`,
`check_an_object_swift_counts_is_counted_by_its_own_methods`). A Swift class
below one of Objective-C's has no such methods, and its stand-in is kept for the
session.

Guest methods become real IMPs through `ffi_closure`, so a framework calling a
guest method looks like ordinary Objective-C dispatch from its side. Instances
of guest classes are allocated inside the guest window by a `+allocWithZone:`
override, because guest code reaches its ivars by pointer arithmetic on `self`.

The first word of such an instance is libobjc's: the low half of the native
class's address, with flags in its low bits, where the guest's own compiler would
have found the address of a `class_t`. An app that reads it -- `obj->isa`, a public
ivar then -- and hands it on as a class is understood: the word is looked up among
the guest's classes by its low half (`classAnIsaWordNames`), for the runtime's
functions, as an argument and as the receiver of a message, whose method then has
the class for `self` that `[Foo class]` answers. A class libobjc made under the
guest's, as for an observed object, is found too. What the guest compares itself
is not: `obj->isa == [Foo class]` is false here. A game's scripts found their
methods with `class_getInstanceMethod(target->isa, ...)`, and no song of it began.

The other way round, that low half can be an address of the guest's: the host's
allocator puts a class where it likes, and four gigabytes of window lie under every
such word. An object the guest's Swift runtime made begins with the address of a
class nobody registered, and `objectFor` makes that class when it first meets one. So
the whole eight bytes are asked first: where they are a class of the host's, the object
is that class's, whatever lies at the low half. Without the question one launch in many
took a mapped address for a class of Swift's, and the guest's view had none of its own
methods until the process ended. `m32run --lookalike` puts such a class there.

A message from guest code to a guest method needs none of that. The arguments
are already in the guest's own layout, in the guest's own registers, and
`objc_msgSend_stret`'s hidden return pointer is in r0 on both sides -- so the
bridge branches straight to the guest implementation, exactly as `objc_msgSend`
would. That is both faster than a round trip out through a trampoline and
strictly more correct: struct arguments and struct returns work because nothing
is converted. Which implementation is `guest_imps_`' answer, recorded as each
class was registered; the guest's own method lists are read out of guest memory
only for a selector that has no record anywhere up the receiver's classes, which
is how a class whose methods the registration could not read is still answered.

A selector that nothing answers is asked about the runtime's way before it is
given up on: a method signature and `-forwardInvocation:` (how a framework's
proxy answers), the guest's own `+resolveInstanceMethod:`
(`+resolveClassMethod:` for a class) and its `-forwardingTargetForSelector:`,
and last the guest's own `-doesNotRecognizeSelector:` where its classes have
one. Past those a device raises
`NSInvalidArgumentException`, "-[X sel]: unrecognized selector sent to instance
0x...", and so does the bridge: the raise is offered to the guest's `@catch`
through the guest's own `_objc_exception_throw`, as a raise out of a framework
is, with X the class name the guest is answered for the receiver (a stand-in's
own, `Ios32WebView` for a `UIWebView`). A guest of this era sends without a
test inside `@try` and means its `@catch` to take what comes. Where no frame
catches, the send is refused -- `unknown selector -[X sel]` -- and the guest
call ends there, which is what it always did; the line is said in both cases,
so a gap on this side that a guest's `@catch` swallows is still in the log.

A pointer argument, `^v` and its kin, is the guest's word as an address in
its window, the window's base plus the word, so that the callee can read
through it; a token goes as its object instead. Whatever comes back to the
guest of one -- a pointer returned on either send path, `-pointerValue` and
`-getValue:` of what `+valueWithPointer:` made, a struct's pointer field, a
`void **` the callee filled, an invocation's argument read back, a
callback's pointer argument -- is the token again, or, for an address in the
window, the word, its distance from the base and not its low 32 bits; a host
pointer outside the window comes back as its low half, which the guest can
only pass on (`narrowPointer`; see "A window's base is not on a boundary" in
[architecture.md](architecture.md#guest-memory)).

`NSFastEnumerationState` needs explicit translation rather than marshalling:
it is 32 bytes in the guest and 64 here, so handing Foundation the guest's stack
slot overwrites the frame around it. The state is kept host-side and only the
three fields the guest reads are written back, with the object buffer translated
into handles.

A log line never sends a message to an object that may be the guest's. A
diagnostic is the bridge's own question, and an object of the guest's class
answers it with the guest's code, at a moment the guest did not choose -- or
raises: a guest's connection delegate can be a class of its own below NSData
without `-length`, and the `net:` line that asked one for its length killed
its app at its first download. So a line that would ask an object anything
asks `core/include/ios32/framework_object.h` first. `frameworkObjectToAsk` is
true only of an object whose classes all come from an image -- every class the
bridge makes for the guest is made at run time, and `class_getImageName`
answers null for those -- and whose methods for the line's selectors lie in an
image and are not `_objc_msgForward`, which a guest category's or exchange's
trampoline does not; that is the rule for Foundation's abstract clusters,
NSData, NSString, NSArray and NSDictionary, whose methods a class below them
implements for itself. `frameworkMethodsOfKind` is for a concrete class whose
getters only read the object's own storage -- NSException, NSError,
NSURLRequest, NSHTTPURLResponse -- and also takes a guest's subclass where the
method that answers is still a framework class's. What is refused is named by
`object_getClassName`, which sends nothing; a class is never asked its name with
`-class`, nor an object its kind with `-isKindOfClass:`. A message UIKit itself
sends every view or controller -- its frame, its tab bar item -- is not this
rule's concern, and nor is a send that is the bridge's real work, such as the
guest's own format string asking for `%@`. The bridge's log lines
(`core/src/bridge`) were audited for this on 2026-12-13, and the host side's
-- the view and window dumps, the orientation lines and the report of an
uncaught exception in `core/host/guest_runtime` -- on 2026-12-14. A dump
still reads a view's and a layer's own geometry and state, as
UIKit does of every view; what only some views have, a text, an image, a
scroll view's content, a recogniser's switch, it asks only where the
framework's own method answers. A caught exception is told of through
`exceptionForTheLog` or `exceptionNameAndReasonForTheLog`, and a kind found
with `objectOfKind`, which walks the class chain. A test that decides by a
raise's text what to do with it -- a managed tab bar's refusal, a view
initialised twice, UIKit refusing a thread -- is written for one raise of
UIKit's, and asks through `frameworkExceptionSays` and `frameworkExceptionIs`:
an exception the rule will not let be asked is not the raise, and is treated
as every raise the test does not recognise. The rule refuses a framework's
raise too where the string would be asked through a method a guest's category
displaced, and the bridge installs a guest's category on the framework class
it names; an app of before iOS 8 often brings its own `-containsString:` or
`-hasPrefix:` on NSString. So the string is asked `-rangeOfString:options:`
alone (and `-length` for equality, after comparing the pointer), whatever the
test is. An error string made of a caught exception is UTF-8 that is never
null (`exceptionForTheLogUTF8`, `utf8ForTheLog`).

## What is held of a guest's object

Where the bridge holds an object of the guest's, it holds it exactly as the
framework it stands in for did. No longer: an app of this era stops its
music, invalidates its timers and takes its observers off in its own
`-dealloc`, and that has to run when it would have on a device. And no
shorter: a callback must never reach an object that has been freed, or
whatever the guest's allocator put at its address next. The dialogues'
delegates are in [uikit.md](uikit.md#a-dialogues-delegate), and so is the
era's text view; these are the others.

What the guest was handed (`handleFor`, `heldForATurn` in
`core/src/bridge/objc_bridge/handles.mm`). The guest names a host object by a
word, and the table behind the words holds the object with two references of
its own. It held them for the session, and what the guest let go of was a
leak and no more -- unless it held something of the guest's. An array, a
dictionary, a notification, an invocation, a view and a navigation controller
do: `tools/devprobe/cases/fw_holders_end.m` puts an object of the probe's into
each of twenty-four holders and lets go of the holder, and on an iPhone 5 the
object has its `-dealloc` by the time the pool is drained, and under Purple
Emulator twenty-one of them never had it. An app whose screens each own a web
view had every one of their pages still running, because a copy of the list of
a navigation controller's screens it had once asked for was in the table.

So the table's two are a turn's. They are given back at the end of the main
run loop turn the object was handed over in, or crossed again in
(`sweepTransientHandles`); where the guest has taken a reference of its own,
which the ledger says, at the end of the turn it gives the last one back in.
What else holds the object still holds it, its handle stays the same while it
lives, and once it has gone the word reads as nil. A turn and not nothing,
because a guest of the era that uses what it has just released found the
freed block's bytes as they had been, and got away with it.

That is for what can hold nothing of the guest's: a string, a number, a date,
a picture (`holdsNothingOfTheGuests`). Of anything else the table's two go with
the guest's own last release, or are left to the pool with it
(`tableLetsGoWithTheGuest`), because there the end is something. A score
library closes its pages with a release of the window, a release of the tab bar
controller and a `delete` of the engine behind them, and each page takes itself
off that engine in its `-dealloc`: kept to the end of the turn, the pages went
after the engine, and the game with them.

A notification is held for no longer than its poster has it. One posted from
an object's own `-dealloc` retained that object to no effect and releases it
at its own end all the same, which has to come before the object's block is
freed; a guest that listens to every notification there is was handed one of
those by UIKit, and the end of the turn released a freed block.

Off the main thread the table holds nothing. The turn is the main thread's and
ends when that thread's work does: held by it, an object another thread was
working with stayed or went by chance, and what it held was taken apart on the
main thread beside the thread that had let go of it. An object handed over
there lives by what it lives by on a device -- a pool, the guest's references,
whatever has it -- and the guest's last release there takes the table's two
with it where the table has any. It follows that an object this side makes for
a guest is left to the pool, `handleFor([made autorelease])`, never released
once it has a handle: with the table holding nothing, `[made release]` is its
end. `IOS32_HANDLES_HELD=never` has the main thread hold nothing either, which
finds such code wherever it is.

A pool the guest makes is popped by its `-release`, as by its `-drain`, where
its boundary is sure to be there still: on the host thread it was made on and in
the same call into the guest (`guestPoolReleasePopsHere`). Any other is taken
apart without the pop, and what is in it goes with the host's next one. That was
every pool of the main thread's once, on the ground that the next one is the end
of the turn. A game that turns the run loop itself, from a loop of its own inside
its launch, never comes to that end: its pool a frame gave nothing back, and a
page that lets go of itself as it has faded out was kept by the fade's own notice
for as long as the game ran.

A `CFRelease` of an object the guest never retained is declined where it is
known that it owns none: of CoreGraphics' own types, whose every reference is
written down (`ledgerIsWholeFor`), and of any object the guest has only as the
answer of a send whose name hands nothing over (`noteShownResult`), as `-release`
of one always was. Games of iPhone OS 2 open each of their sounds by a file's URL
out of `+[NSURL fileURLWithPath:]` and end with a `CFRelease` of it, the retain of
the sample they were copied from left out. Let through, that release was the
pool's, the pool's was the table's, and the table's went to a freed object: the
launcher ended as the game came up. iOS 9 ends such an app too, as the pool of
its launch is emptied (`tools/devprobe/cases/fw_lent_released.m`), and that is
not followed: the games were sold, and ran. An object that came any other way,
through a pointer handed to a function for one, may be the guest's without a
word of it here, and a `CFRelease` of it goes through.

An atomic property's getter gives the caller a reference of the getter's own,
taken where no setter can come in between, and only then the choice of whether
a pool has it or the caller takes it over (`_objc_getProperty`). Answered with
`objc_retainAutoreleaseReturnValue` it was neither, to a caller about to retain
the answer, and a setter on another thread took the object away before that
(`tools/devprobe/cases/objc_synchronized.m`, `objc_atomic_property`).

What is handed over before `UIApplicationMain` is the session's. No turn has
ended yet, the pool `main()` opened is never drained on a device, and what an
app keeps there in a plain variable it keeps for good.

What else the bridge knows of an object, it knows by its address: the copy of a
data's bytes the guest reads, a surface's pixels, a context's renderbuffer,
which controllers were told of a turn. An address is an object's only while the
object lives, and now that objects go the next one is given it, so that a data
was read as the bytes of the one before. A host object that goes is noted
(`noteGone`), and every such record of it is dropped before a new object gets a
handle (`dropRecordsOfTheGone`). A new table with an object's address for its
key is emptied there too.

Some answers a framework keeps, and an app relies on it without knowing: it
asks for a name, stores the pointer and never retains it. The iPhone 5 gives
the same object at every ask for `-[UIDevice name]`, the main bundle's URL and
the languages of the user defaults, today's system makes one each time, and one
is kept here (`theSameAgain`). It is kept for the bundle's paths as well, and
the pictures of `+imageNamed:` until the memory warning that emptied the cache
(`letGoOfNamedImages`): iOS 9 lets go of both with the pool, and the systems
the older apps were made on did not (`fw.kept.*`,
`tools/devprobe/cases/fw_kept.m`). A failed payment's transaction is the
queue's until the app finishes it, as StoreKit has it (`unfinishedTransactions`
in `purchases.mm`).

A variable the runtime clears is one here too. `objc_loadWeak` of an object
that has gone, or is going, is nil, and of one that has not is an object the
caller can use until its pool is drained; a capture's output and session and the
delegate of a camera are named the same way (`nameWeakly`).

At the end of the session, what the guest still owns is given back: the
references the ledger has of it, on whichever thread they were taken.

Two kinds are not a turn's. A class, which nothing takes apart; and an object
of CoreFoundation's own class -- a context, a layer, an address book -- since
tables of this side's know those by their address: they are held for the
session, but for the pictures, colours, paths and fonts the guest made and let
go of (`givenBackOnceLetGo`).

NSURLConnection for a file: URL (`Ios32FileConnection`,
`core/src/bridge/objc_bridge/standins_runtime_objects.mm`). NSURLConnection.h
says the connection keeps a strong reference to its delegate until it has
finished loading, failed or been cancelled, and measured on Mac Catalyst's
Foundation with a file: URL, a delegate's count goes from one to two in the
initialiser, started or not, and the delegate is freed once
`connectionDidFinishLoading:` or `connection:didFailWithError:` has
returned; a cancelled connection lets go of it a turn after the cancel. An
object that fetches something is made the delegate of its own connection,
released by whoever asked for the fetch, and freed by the connection when it
is done. The stand-in did not retain its delegate, so such an object was
freed at once and its callbacks went to the freed block a turn later. It
holds it now from the initialiser until the last callback has returned, or
until `-cancel`, and gives it back on the pump's next turn, as the
framework gives back a cancelled one's a turn later -- not with
`-autorelease`, since a `-cancel` may come from a guest's thread inside a
pool it opened once and never drains, which would hold the delegate for
good. A connection never started and never cancelled keeps it, as the
framework's does. A file that cannot be read is NSURLErrorDomain's -1100, -1101
for a directory, to the delegate and to a synchronous request alike, which
writes nil for the response (`Ios32FileLoadingError`); both had been given what
reading the file says, NSCocoaErrorDomain 260.
`check_a_file_connection_holds_its_delegate_until_it_is_done` runs the
framework's NSURLConnection and the stand-in, cut from the bridge, side by
side on Mac Catalyst.

Observations (`noteRegistration`, `Registration`). The bridge records each
observer the guest gives the notification centre or an object it observes by
key path, so that the session's end, or the observer's own recycling, can
take it off what it was registered with: those outlive the session, and an
entry left in one names an object whose window has been emptied. Key-value
observing keeps neither the observer nor the observed object -- measured on
this Mac's Foundation, both counts stay at one, an object observing itself
included -- but the record retained the observed object until the observer
went, and was not taken out when the guest took the observation off. An
object observed by another lived as long as its observer, and one that
observed itself lived for the session, its `-dealloc` with it. The record
names the observed object, or the centre, by a weak reference now, in a slot
of its own because the list moves its entries, which reads nil once the
object has gone and is then sent nothing. A registrar of a class that
refuses weak references (`-allowsWeakReference` answering NO, which
key-value observing and the centre take) is retained instead, as every one
was before, so that its registration is still taken off when the observer
goes; one being deallocated is not recorded, its observations going with
it.
`-removeObserver:forKeyPath:` and `-removeObserver:forKeyPath:context:`,
once Foundation has answered them, take out the last record of that
observer, key path and object, as Foundation takes off the last observation
of them. A notification observer's record still goes only with the observer
or the session.

The camera's delegate (`camera_delegate_`). AVCaptureVideoDataOutput does
not retain its sample-buffer delegate, and measured on this Mac, one freed
by its owner reads back as nil. The bridge puts a shim of its own in front of
the guest's delegate and calls the guest from the pump; it named the guest's
as a bare pointer it never cleared, so a delegate the guest freed without
taking it off was still the one the next frame went to. It is a weak
reference now (`nameCameraDelegate`, `cameraDelegateRetained`), read once a
frame and held across the call, as AVFoundation holds a delegate it is
calling. `m32run --observations` asks Foundation and AVFoundation first, then
the bridge's record and the camera's delegate with instances of a class made
the guest's way, and `check_an_observation_holds_neither_object` and
`check_a_camera_delegate_is_named_weakly` read it.

An instance laid out the guest's way (`standInForFixedLayout`). A guest built
by Xcode 11 or later -- its Info.plist's `DTXcode` is 1100 or more, or failing
that the SDK it names is iOS 13's or later -- had today's clang write the
offsets of the ivars of a class whose chain up to NSObject is its own into
the code as constants, from a four-byte isa (`guestIvarsAtFixedOffsets`,
`guestLayoutIsFixed`). Such an instance is the guest's block with its own
class_t in the first word, and the host is handed a stand-in of the class
for it (`guestAllocWithZone`, and `class_createInstance`). The stand-in was
made as a Swift object's is: on the host's heap, its only reference the
map's, kept by `guestDealloc` if its count ever reached zero, and the
guest's `objc_retain` and `objc_release` skipped the word, because its first
bytes are no host class. An Objective-C object's count is the runtime's, and
nothing an ARC app made of its own NSObject subclasses was ever freed or
told its `-dealloc`: `tools/devprobe/` saw an alert's delegate, an object
observing itself, a connection's delegate and an object a block captured
die at their last release on a 32-bit iPhone and never under Purple Emulator.
An MRC app's last `-release` did reach the stand-in, the ledger having written
the `+alloc` down as the guest's, and ran the guest's `-dealloc` -- whose
`[super dealloc]`, the stand-in being outside the window, went on to
NSObject's and freed the stand-in while the maps still named it. Now the map's
reference is the guest's `+alloc`, and the stand-in is counted as an instance
of the guest's own: `ledgered` says no for its word, so every retain and
release the guest makes -- the messages, the ARC calls, `objc_storeStrong`,
`objc_loadWeakRetained`, `CFRetain` and `CFRelease` -- reaches its count and
none is declined, and `-retainCount` is that count. The release that takes it
to nothing, the guest's or a framework's, on whichever thread, is the class's
`-dealloc`: the guest's chain, with the guest's own word for self, then
`objc_destructInstance` and `recycleInstance`, which gives back the guest's
block with the stand-in's, its `__weak` slots read nil. The stand-in is made
in the guest window rather than on the host's heap, as an ordinary instance
is, so that once it has gone it is a corpse in a block that waits behind the
others before it is handed out again, and a framework still naming it
unretained -- as a dialogue of the era names its delegate -- hands back an
object whose class answers rather than freed memory; and it is noted as a
guest instance, so the session's end takes apart what is still alive of them
with the rest (`tearDownGuestInstances`). A guest Swift object, and a box the
bridge made for a word a host collection keeps, keep the old rule. `m32run
--fixedlayout` lays out two such classes under a bundle that says Xcode 15,
one with a `-dealloc` that counts itself and sends `[super dealloc]` and one
without, and lets an instance of each go by every road a guest has;
`check_an_instance_laid_out_the_guests_way_is_freed_at_its_last_release` reads
it, and reads it again with `IOS32_FIXED_LAYOUT_COUNTED=0`, which is the
stand-in as it was.

A framework retains neither a send's receiver nor its arguments, which the
sender holds until the send is back. For the guest that is the handle table and
the ledger, and the end of a session gives back what both hold while a thread
of the guest's may still be waiting in a framework: a synchronous request waits
a minute for a server that does not answer. So what a send uses is written down
for as long as it is out (`SendOutside`: off the main thread, and for a send
that waits), and the stop takes a reference to each before it lets go of
anything, which goes when the send is back. `m32run --sendoutside` ends a
session so.

## A weak table is read in a pool of its own

What this side has to tell or take down later without keeping it, it names
in a weak `NSHashTable`: the era's text views, web views and dialogues, for
the session's end; the guest's StoreKit transaction observers; a film's
holders, the view a fullscreen film came from and the views its window held
when it was presented; the tables the guest adds while UIKit would load
them, and the collection views given a blank cell. The launcher keeps the
guest's windows and the furniture it turned the same way
(`ios32/GuestChrome.swift`).

Foundation reads a weak entry as a retain and an autorelease, and reads more
of them than it is asked for. Measured on this Mac's Foundation:
`-addObject:` reads the entries whose hash lands where it looks, and every
entry each time the table grows, as it passes two, four, eight entries and
so on; `-containsObject:`, `-member:`, `-anyObject` and `-removeObject:` read
the one they find; `-allObjects`, an enumeration and `-removeAllObjects` read
every one; `-count` reads none. A weak-keyed `NSMapTable`'s `-objectForKey:`
reads the key it finds the same way. The guest's pools are the host's, and
those reads were made inside the guest's sends -- a dialogue's `-show`, a web
view's initialiser, `-addTransactionObserver:`, a present, an
`-addSubview:` -- inside its last release, or at the session's end, so what
they read went into the pool the guest had open. There it stayed until the
guest drained the pool, and for good in a pool the guest never drains: a
text view past its owners and its superview, a dialogue the guest had let
go of, an observer and its `-dealloc`.

So every read or write of such a table that a guest can reach is made in an
`@autoreleasepool` of its own, drained before the guest is answered; what is
read and used after it is retained inside the pool and released after the
use. A read on a turn of the main queue -- StoreKit's deliveries, the reload
of a table the guest added -- is in the run loop's pool, drained at the end
of that turn, and left as it is. `check_an_eras_text_view_is_freed_with_its_owners`,
`check_a_dialogue_named_for_the_sessions_end_holds_no_other`,
`check_a_web_view_named_for_the_sessions_end_holds_no_other` and
`check_a_store_observer_is_named_without_holding_another` run the tables, cut
from the bridge, on Mac Catalyst, with objects of a class whose instances all
hash alike so that a table reads the ones it names every time; the film's,
the trampolines' and the launcher's pools are read in their source.

## A block is counted as the runtime counts it

A guest's blocks are guest memory, and so is the count of them: libclosure
keeps a heap block's references in the block's own flags word -- the count
two to a reference under `BLOCK_REFCOUNT_MASK`, the deallocating bit below
it, `BLOCK_NEEDS_FREE` saying the block is the heap's -- and a `__block`
variable's the same way in its byref's flags. `_Block_copy` of a heap block
adds one and `_Block_release` takes one off, and the release that takes it to
nought runs the block's dispose helper, which gives back what its copy helper
took of each capture through `_Block_object_dispose`, and frees it. This
side copied every literal it had to keep (`blockCopyForGuest`) and marked the
copy global, which is what the runtime does with a block that never dies, and
`_Block_release` and `_Block_object_dispose` did nothing; so nothing a copy
captured was ever let go of. `tools/devprobe/` saw the object a
`dispatch_async` block captured freed right after the block had run on a
32-bit iPhone, and never under Purple Emulator.

The copies are counted now as the runtime counts its own
(`core/src/bridge/objc_bridge/block_counts.mm`): a copy starts at one, the
caller's, and is listed in `counted_blocks_`, which is what says a word is
ours to count; `_Block_copy`, `objc_retainBlock`, `objc_retain`, `-retain`,
`-copy`, `objc_storeStrong`, a copy property's store and a `__weak` variable's
load (`objc_loadWeakRetained` at +1, `objc_loadWeak` with the pool's release;
one on its way out loads nil) count it up, and
`_Block_release`, `objc_release`, `-release` and the slot's old value count
it down; an autorelease is a host object in the guest's pool whose end is the
release. A `__block` variable `_Block_object_assign` moves to the heap is
counted from two -- the copy that moved it and the frame that declared it,
which gives its own back with `_Block_object_dispose` at the end of the
variable's scope, as the compilers of the era emit -- and one more for each
copy that captures it after that. A copy that captured a block copied or
counted it, and a copy that captured an object retained it; the dispose
helper's `_Block_object_dispose` gives each back, an object as the guest's
`objc_release` would. A literal, in a frame or in `__DATA`, is never counted
and its release is nothing; a release of a word that is not a live copy of
ours, or of one already at nought, is said and is nothing.

The last release runs guest code -- the dispose helper, the byref's
`byref_destroy`, and whatever `-dealloc` they reach -- so it is made where the
guest may be entered: in the trap the release arrived by, which is where the
guest's own come, or in the pump. One that arrives anywhere else is kept, in
order, and made at the pump's next safe point, once (`runDeferredBlockReleases`):
a framework's release on a thread of its own, a host block's, a pool drained
outside the guest, or a trap where the door into the guest refused, for want
of a call slice or a session. blockFor's marshalling, which enters the guest
only to run a literal's copy helper, defers any last release made inside it.
A release once the guest has exited or the session has ended does nothing.

Whoever on this side keeps a guest block holds a reference to it, and gives
it back where libdispatch or the framework would. `dispatch_async`,
`dispatch_barrier_async`, `dispatch_group_async`, a group's notify,
`dispatch_after`, `dispatch_block_notify` and a data's destructor hold the
block until it has run -- on the FIFO, out on a thread, or behind a group --
and `dispatch_after` for never lets it go at once. One that ran on a queue's
thread is let go of when the pump finds the thread done, on the thread that
pumps -- the main thread, mostly -- so what only the block held is freed a
pump later than libdispatch would free it, and not on the queue's thread.
`CFRunLoopPerformBlock`
and a system sound's completion let theirs go once they have run. A source's
handlers, a channel's, a timer's and a run loop observer's are held for the
session, since nothing here hears when those go. A wrapper blockFor makes is
never taken back out of `blocks_` and holds its copy as long, which is what a
block handed over as an object -- into a collection, as a perform's argument,
as a receiver -- still gets. A block handed to a framework method that takes
one (`@?`) gets a wrapper of its own (`scopedBlockFor`): a stack block, as
the literal was on a device, which a framework that keeps it copies. The
runtime runs the wrapper's copy helper over that copy, which takes a
reference to the guest's copy, and its dispose helper when the framework lets
go, which gives it back; the send's own reference goes as the send ends
(`WrapperScope`, which `msgSend` holds). So a completion handler, an
operation's block, a notification observer's or an animation's lets go of
what it captured when its holder does, and a block a framework only calls,
when the call has returned. The wrapper is one for each literal and shape,
and counts the sends under way that handed it over: a framework that held it
without copying it holds a stack block whose send is over, as it would on a
device, and its guest copy has gone with the send. A copy made of it then
takes nothing, and a call through it, or through such a copy, is declined
(`scopedWrapperCallable`) rather than run on whatever the cell holds now.
None of Apple's frameworks keeps a block argument that way, and the
stand-ins here copy theirs.

What is still kept for the session, as everything was: a source's, a
channel's, a CF timer's and a run loop observer's handler; a block handed
over as an object, in blockFor's wrapper or in the box a collection guard
puts in its place; a block handed to a C function this side marshals by
hand, and one marshalled where no send is under way (blockFor); the
captures and `__block` references a copy past blockFor's thirty-second
wrapper of one call site takes again over the ones it had; the global
copies of the literals of a blocks runtime the guest carries, and the
`__block` variables they captured, which their copy counts from two and
never gives back; what a copy whose dispose helper failed had captured (the
copy itself is given back); a block a `dispatch_sync` stopped waiting for,
which is erased from `queue_out_` without its release; a group's notify that
never runs; and a copy autoreleased on a thread with no pool open.

`m32run --blockcounts` lays blocks out as clang does for armv7, with copy and
dispose helpers of guest code, `__block` variables with and without helpers,
a block that captured a block, and captured objects whose `-dealloc` counts
itself, and lets them go by each road -- a `__weak` variable's load, a guest
thread of a global and of a serial queue, a wrapper a framework kept without
copying among them;
`check_a_guest_heap_block_is_counted_and_given_back_at_its_last_release` reads
it, and reads it again with `IOS32_BLOCKS_COUNTED=0`, which is the side as it
was, and with `IOS32_BLOCK_WRAPPERS_COUNTED=0`, which is blockFor's wrapper
for a framework's block argument too. `IOS32_BLOCKDEBUG=1` says each copy made,
counted and given back.

## The guest's widths

Two width traps are worth naming, because both produce plausible wrong answers
rather than errors. `CGFloat` is `float` in the guest and `double` natively, and
`NSInteger` is four bytes there and eight here -- so a type encoding of `d` or
`q` usually means the *narrow* thing, and the encoding this side's runtime
gives cannot say which. A `^d` is a `CGFloat *` or a `double *`, a `^q` an
`NSInteger *` or a `long long *`, and a struct's `d` and `q` fields are the
same question again: `{?=qqqd}` is MKTileOverlayPath, three NSIntegers and a
CGFloat, sixteen bytes in the guest, and `{AudioTimeStamp=dQdQ...}` has
UInt64s that are eight bytes on both sides. Read the wrong way, a
CGFloat taken as a double takes the next argument's word as its high half,
and every argument after it comes a word late; an NSInteger answered as a
long long leaves the guest r1 as it was.

The answer is in the SDK's headers, and only there, and it is not the
selector's: `-[NSLayoutConstraint constant]` is a CGFloat and
`-[NSUnitConverterLinear constant]` a double, and `+[UIView
animateWithDuration:delay:usingSpringWithDamping:initialSpringVelocity:options:
animations:completion:]` takes two NSTimeIntervals and two CGFloats in one
call. So `tools/generate_guest_widths.py` reads the headers twice, as the guest
(armv7-apple-ios10.0) and as this side (arm64-apple-ios13.0), and has clang
give the `@encode` of every parameter and every return of every Objective-C
method on both: a method's guest encoding is then the one a guest compiled
against those headers has in its own binary -- `f` for a CGFloat however it is
spelled (`UIWindowLevel` is one; see
[cgfloat-under-another-name.md](cgfloat-under-another-name.md)), `d` for an
NSTimeInterval, `i` for an NSInteger, `q` for an `int64_t` or an NS_OPTIONS
of `uint64_t`, `^q` for a `long long *`, `{?=iiif}` where this side has
`{?=qqqd}`. Into `core/include/ios32/guest_widths.h` (`kGuestWidths`) go the
declarations of every selector that has any declaration the reading without
a table gets wrong -- every `d` a CGFloat, every `q` an NSInteger, a pointer
to either the same, a struct's fields by its name -- each with the class
that declares it, a category's class for a category's method and every
adopting class for a protocol's; and one more for each selector with no
class, its own answer, for a receiver none of whose classes declares the
selector: position by position the declarations' answer where they agree;
where they do not, the protocols' where the protocols that declare it agree,
and else the narrow one, the CGFloat or the NSInteger. A receiver no header
names is most often a framework's private class behind a protocol -- UIKit's
transition context answers `-percentComplete` as its protocol says, a
CGFloat, where GKAchievement's is a double -- or a private class of the same
kind as the one the header names, and those found so far are the narrow
one. The wide one, which the lists answered for every argument at once,
reads a float's word and the next as a double. The header says, at its top,
every selector declared at one width in one class and another in another.
From the iPhoneOS 27.3 SDK that is 920 selectors with 1545 declarations
by class, 46 of the selectors declared at two widths; read against the
reading without a table, 896 positions are a real double, 208 a real long
long, 22 a pointer to a real double, 7 a pointer to a real long long and 83
a struct laid out otherwise. 712 methods have a parameter or a return clang
encodes on neither or only one of the two targets, or a vector, and are not
in it.

A send asks the table by the class it looks the method up in -- the
receiver's, a metaclass for a class method, the superclass for a super send
-- walking up the chain by name to the first class that declares the
selector, and takes the selector's own entry where none does. SpriteKit's
physics is PhysicsKit's: `-[SKScene physicsWorld]` answers a PKPhysicsWorld
and a spring joint is a PKPhysicsJointDistance, which descend from none of
the SK classes, so each such class is asked by the SK name it stands in for
as well as its own (`standsInFor`). The answer is kept for each class,
selector and exchanged name the session sends (`guestWidthsFor`); a selector
the table does not have is not looked up at all (`CachedSel::kNamedWidths`),
and a Method's send to the class it was last sent to reuses its shape
without asking (`SentShape::cls`). The entry's guest encoding is paired with the
encoding the send is made by, position by position, and each position is
read from it (`takeGuestWidth`, `takeGuestLayout`): a `d` is eight bytes
where the guest has a `d` and four, a float, where it has an `f`; a `q` or
`Q` eight where the guest has one and four where it has an `i` or an `l`; a
pointer to a real double or a real long long goes over as the guest's own
address, its eight bytes laid out alike on both sides -- or as nil where
fewer than eight bytes are mapped at it, since a write from this side through
an address the guest does not have lands in memory that is not the guest's --
and to a CGFloat or an NSInteger through a cell of this side's width narrowed
back after the call, as an `NSError **` is (read the first way, a tempo of
150 that `-[NSScanner scanDouble:]` wrote came back as a float's four bytes in
the low word of the guest's eight: 5.56e-315); a struct, passed, pointed at or returned, has
its fields at the guest's widths (a struct the table does not have is read
by its name: `{_NSRange=QQ}` is two guest words, a struct of kCGFloatStructs
is CGFloats). Both ways of sending do this, NSInvocation
and libffi, the return included, and so does `msgSendPlainStruct`, which
answers a struct returned with no arguments by its fields' names and gives a
struct the table lays out otherwise -- UIFloatRange's two CGFloats are a
struct with no name -- to the paths that read the table, while a
`-[CALayer position]` the table has, a CGPoint either way, stays its. An entry that does not pair with the encoding the
send is made by -- another count, or a `d` the guest has as something that is
neither of its two readings -- is not used for it.

A selector the table does not have is read as it was before the table, by
five lists of selectors in `core/include/ios32/double_selectors.h`, which
`tools/generate_double_selectors.py` still writes from the same headers: the
selectors that take or answer a real double or a real long long, and those
with a pointer to a real double and which argument it is. Each is one yes or
no for every argument of the selector in every class, which is what the
table replaced. `IOS32_WIDTHS_BY_SELECTOR=1` reads every send by the lists
alone, as before (docs/debugging.md).

A guest method a framework calls, through its trampoline, is read by the
guest's own encoding of it, which is the same answer for the method the
guest wrote: each position of the encoding the trampoline is called by is
paired with the guest's, so a `d` the guest wrote as `f` is a CGFloat and one
it wrote as `d` a double, argument by argument, where the selector lists had
one answer for all of them. A block the host calls has no encoding of the
guest's to pair with, and is read as before.

`m32run --guestwidths FILE` holds every row of the table to this.
`tests/checks/guest_widths.py` writes the table's rows into the file; the
probe makes, for each, a class below one of the declaring class's name (the
framework's own where the host has it) whose method stands in for the
framework's and records what it was handed, writes known bits through each
pointer to a number or a struct and answers known bits, and sends it as a
guest compiled against the headers sends it, each argument the guest's own
value at the guest's own width and each pointer to a slot with eight bytes
of 0xA5 either side. A method is right when what arrived is the guest's
values at this side's types, what the slots hold afterwards is the written
values at the guest's types with the fences whole, and what came back is the
answer at the guest's type. Before the rows it calls a guest method of its own
code, spelled `v36@0:4^?8d12f20q24i32`, from this side through its
trampoline and holds what the guest found in r2, r3 and on its stack to the
five arguments, and sends one Method that a CGFloat's class of the table and a
double's class both inherit to an object of each in turn. Each PhysicsKit
class is sent the rows of the SK class it stands in for, and the rows no
class declares, the selector's own, are sent to a class below NSObject.

A number has a width of its own, and it is the guest's too. 32-bit
CoreFoundation makes a number of a long, a CFIndex or an NSInteger as an
SInt32 and one of a CGFloat as a Float32 -- CFNumberGetType 3 or 5,
CFNumberGetByteSize 4, -objCType `i` or `f` -- where this side's makes an
SInt64 and a Float64. So the guest's CFNumberCreate, CFNumberGetValue and
CFNumberFormatterCreateStringWithValue are answered by one table
(`guestNumberWidth` in `cg_bridge.mm`): the value read from and written to
the guest's width of the type it names, and this side's framework asked for
the type of that width. Where the two CoreFoundations answer otherwise the
bridge gives the device's answer: an integer read as a narrower integer is
exact only where it fits (this side's says every narrowing is), and the
formatter makes nothing of kCFNumberNSIntegerType and kCFNumberCGFloatType.

Foundation of the era makes the integers it makes 32-bit wherever the value
allows, and an iPhone 5 on iOS 9 answers `i`, 3 and 4 for each of these
holding 7: `+numberWithInteger:`, `+numberWithLong:` and every unsigned
constructor -- an unsigned char's, short's, int's, NSUInteger's, long's and
long long's -- a property list's and JSON's integer, a formatter's, and
key-value coding's `@count`, a string's `length` and a view's `tag`; but
`+numberWithLongLong:` and CFNumberCreate of kCFNumberSInt64Type of -7 are
`q`, 4 and 8, as a property list's and JSON's real 1.5 is `d`, 6 and 8, and a
view's `alpha` by key `f`, 5 and 4. This side makes all those integers SInt64
(`q`), an unsigned char an SInt16 and the alpha a Float64. So handleFor hands
the guest every tagged number of an SInt64 an int holds as the SInt32 of it
(`narrowedHostNumber` in `handles.mm`) -- every number this side's
frameworks make of such a value is tagged -- and the long longs the guest
asks for itself, by `+numberWithLongLong:` or CFNumberCreate, are made with
an allocator of their own, which makes no tagged number, and stay long
longs. `+numberWithInteger:`, `+numberWithLong:`, `+numberWithUnsignedChar:`
and their initialisers, sent to NSNumber or to what `+[NSNumber alloc]`
answers, are made as `+numberWithInt:` makes them (`msgsend_body_7.mm`). A
guest's `-valueForKey:` of a framework object's property whose getter
answers a `d` the guest reads as a CGFloat -- the table by class, or the
lists -- is answered as a Float32; a real double's stays a Float64. A real is
otherwise left as it was made, the device's reals being doubles too.
`-getValue:` of a scalar writes its letter's width, which is the same on
both sides -- `l` and `L` too, a 32-bit quantity in an encoding on a 64-bit
host, where clang spells a long `q` -- so once a number is of the guest's
type what it writes is the guest's width; the bridge writes it, no more than
is mapped at the guest's pointer. The measurement app's cases ask the
device each of these (`tools/devprobe/`).

Which answer is right is a device's to say, not the SDK's headers': the
measurement app in `tools/devprobe/` asks such questions -- `-scanDouble:`,
`CFNumberGetValue` of a CGFloat, a 64-bit enumeration returned in r0 and r1,
a frame returned in memory -- each into memory fenced with 0xA5, on a 32-bit
iPhone and under Purple Emulator alike, and `tools/devprobe/compare.py` says
where the two differ.

### The types a guest asks for

A guest that puts a function of its own in a framework method's place asks the
runtime how the method is declared, and hands the answer back with the function:
`class_replaceMethod(c, sel, f, method_getTypeEncoding(m))`. It was told this
side's types, `v24@0:8d16` for `-setAlpha:`, and registered with those its
function was called with a double where it reads a float. So whatever tells a
guest a type tells it the guest's (`typesTheGuestReads` in `guest_types.mm`):
`v12@0:4f8`, with the frame offsets of an armv7 call, as an iPhone 5 answers. The
widths are the table's above, by the class the method is found on. It holds for
a method's encoding, description, return and arguments, a protocol's methods, a
framework's instance variables and properties, and a method signature, whose
lengths are the guest's as well.

A method signature is this side's object, and both a CGFloat's and a double's is
a `d` in it. Which one a type is stays written in the signature: a real double, a
real `long long` and a real `unsigned long long` carry an `R` in front
(`kWholeMark`), a qualifier Foundation accepts, keeps and passes over. The guest is
never shown it. A signature the guest makes of its own types has a double for
each `f` and a marked double for each `d` (`signatureTypesFrom`), and `parseType`
reads four or eight bytes by the mark when an argument or an answer crosses.

The signature then need not be the method's as this side's runtime declares it: a
guest may write `i` where the framework has a `q`. An invocation of a framework's
method is made again with the types the method has, and its values converted,
before it is invoked (`invokeAsDeclared`), and the answer converted back.

An exchange moves two bodies under each other's names, and each name keeps the
types it was declared with. A category's method is declared with `f` and the
framework's with `d`, so after `method_exchangeImplementations` the framework
called the guest's function with doubles, and the guest called the framework's body
with floats. Both are put right by name. The guest's function stands under the
framework's name behind a trampoline of that name's own types (`standAsDeclared`),
and a send to the framework's body under the guest's name goes to an alias of it
that has the framework's types (`nameTheBody`, `exchangedBody`). An alias stands for
the selector it was made of wherever widths are looked up
(`selectorAnAliasStandsFor`). When the session ends each such trampoline is taken
out before the exchange it was put there after is undone, so that the method the
framework gets back is its own.

Not reached: a framework that itself sends a guest's exchanged name, which is
declared with the guest's types; and a forwarding object of the guest's that
answers a framework's call with a signature it spelled by hand.
`IOS32_HOST_TYPES=1` hands out this side's types as before. The measurement app's
cases `fw_swizzled_widths` and `fw_invocation_widths` ask a device all of it, and
`tests/checks/guest_widths.py` holds the bridge to the answers.

### The class a method is changed on

A guest that replaces a framework's method asks for it by a class
(`class_getInstanceMethod`), and what it gets is the method of the first class up the
chain that has one. A class of UIKit's that had a method of its own in the guest's day
can have none now. On an iPhone 5 `UINavigationBar`, `UIToolbar` and `UITabBar` each
have a `-drawRect:` and a `-layoutSubviews`; today they take `UIView`'s. Libraries of the
time put a drawing of their own into a navigation bar that way, and it went into
`UIView`: every view drew through the guest, the launcher's among them.

So a change is made on the class the guest named. `method_setImplementation` and
`method_exchangeImplementations` first give that class a method of its own with the body it
takes from above, and change that one (`methodOfTheClassAsked`). The classes around it
keep theirs. The Method the guest has in hand stands for the new one from then on, so
that it reads back what it set, calls the original through what it was answered, and can
put it back. Two are left alone: a class of the guest's own, whose inherited method is the
framework class's on a phone too, and a class the guest has itself added the method to
since, which is not the one it asked for.

An original is called through an alias, a selector of its own for that one body, which
the class it is sent to has to have. An exchange can put a framework's body on a class
that has nothing to do with the one the body is for. A library of analytics exchanged
`-[UIViewController viewDidAppear:]` with a method of a class of its own, took the body
from there and added it to `UIViewController` under that method's name, and every
controller was sent an alias only the library's class had. What a body was before the
guest's exchanges, its class, its name and its types, is kept with the Method that has
it now (`body_before_`), not with the body, which can be one empty function shared by many
methods. The alias is put on that class as well (`aliasWhereTheBodyWas`) and stands for that
name, by which the widths of its arguments are looked up.

`fw_own_methods` asks a device which classes have which methods of their own.

### A slot the callee may answer through

An `NSError **`, an `id *` or an `NSUInteger *` points at a word of the guest's
and is written with eight bytes here, so the call is given a cell of this
side's width instead (`wideArgSlot`, `lendOutCell`), and what the callee wrote
there goes into the guest's word at the guest's width (`takeOutCellBack`).
**What it did not write is not copied back.** An iPhone 5's calls leave the slot
alone when they succeed; of the 97 measured (`fw.out`,
[tools/devprobe/README.md](../tools/devprobe/README.md)) only a handful write nil.
The bridge copied the cell back after every call, and a word that names no
object came back from it as nil. A game passes the value of an error variable
it never set for its address, and gets away with it on a phone: the word there
was the count of references an object of its own kept, a file saved without
fault wrote nil over it, and the object was freed under what drew it.

So a cell still as it was filled is left, and for the callee that writes nil
to be told from the one that writes nothing, a word that names nothing is lent
as an object that is nobody's (`slotObject`). NSInvocation's path and the
generated C functions (`Frame::slot`) go by the same rule, and `_SecItemCopyMatching`
and `_CFPropertyListCreateWithData`, written by hand, leave the slot where
there is nothing to say. A slot the guest cannot write, or that is not mapped,
goes over as nil on both paths (`outSlotUnusable`).

The callee may be the guest again, behind a class key-value observing made or
through an invocation it forwards. A cell is no slot in its terms: it read the
low half of a host pointer there, and wrote four bytes of the eight. It is
handed the slot the cell stands for (`guestWordFor`). `m32run --outslots` asks
all of these.

One answer today's Foundation gives otherwise is made iOS 9's:
`+dataDetectorWithTypes:error:` writes nil when it succeeds.

### An accessor that only shares its name

A guest's override of a framework's method is registered under the framework's
encoding, which is how its callers call it. An outlet of a guest's view named
`center` is an override by its name and another thing by its kind: an object
where the framework has a point. Nothing but the guest's own code and key-value
coding used it on a device of the time. `keyed_accessors.mm` tells the two apart by
their encodings (`accessorOfAnotherKind`: an object against a struct or a floating
number, and no other pair, since a word declared as another word is meant). The
framework's method then stays on the class for the framework; the guest's sends go
to the guest's as they do; and `-setValue:forKey:` and `-valueForKey:`, which a
nib's connections are made with, are overridden on that class to reach it. On a
category of the guest's on a framework's class the method is not attached at all.
`m32run --keyed` drives it.

### A name the framework took since

Apple adds names to its old classes every year, and an app of 2010 may have one of them
for something of its own: a control's `-role`, a view's `-anchorPoint` or `-menu`. Nobody
but the app called it on a device of its day. Today's UIKit does, on its own account, and
takes the answer for what it means by the name; `-updateProperties`, iOS 26's, it calls in
every layout.

Which names came when is written in the SDK's headers and nowhere at run time. So the
build asks clang for every declaration of the frameworks an app derives from, with its
availability (`clang -extract-api`; `tools/generate_taken_names.py`, some four seconds,
once for an SDK), and keeps the instance methods and accessors that came with iOS 10 or
later to a class older than that. The table is in `build/gen` and not in the tree, and
`versionThatTook` looks a name up in it. As the guest's methods are registered, one whose
name a class of the framework's above it took after the SDK the guest was linked with is
another method for all its name (`versionThatTookTheName`), and the log says so once:

- an accessor is kept off the class, as one of another kind is, and key-value coding is
  led to it (see above). One that is a number is on the class under a name of ours too,
  for Foundation boxes it by what the method says it answers;
- a method of a category on a framework's class is not attached;
- any other method of the guest's own class stays on it, for it can be a control's action
  or a timer's, which only the class is asked for. Where UIKit calls it itself, which is
  read off the stack (`calledByUIKitItself`), it is given its own.

The guest's own sends go to the guest's in all three. An app linked with an SDK that had
the name means an override, and has it. Names of iOS 7 to 9 are left overrides for every
app: one could be written for the system after its SDK's, and an iPhone 5 asked it too. But
for one, a view's own `-maskView`, which iOS 8 took: UIKit asks for it since iOS 26 each
time a view is put into another, and raises where the answer is that view. Of some 2,150
apps walked, ten had such a name in a category on a framework's class.

A real mask raises there as well. On an iPhone 5 a view that was the mask of the one it was
put into went in, by each of the three sends that were asked, and was the mask no more
(`fw.mask.*`, `tools/devprobe/cases/fw_mask_subview.m`). So at that raise the mask is taken
off and the view put in (`ios32TakesItsMaskIn`). The phone's `-maskView` goes on naming it
and ours answers nil, or UIKit would refuse the next view that is put in.

### The properties a class is asked for

A model layer asks the runtime what its class declares (`class_copyPropertyList`,
`class_getProperty`), walks the classes above it and reads or sets each name it was given.
Two answers of today's runtime are not those of the app's day.

`-hash`, `-superclass`, `-description` and `-debugDescription` became properties of the
NSObject protocol in iOS 8, and with them of NSObject and of the framework's classes that
adopt a protocol below it. On an iPhone 5 of iOS 9 NSObject lists 25, and key-value coding
refuses one of them (`fw.proplist.*`, `tools/devprobe/cases/fw_property_list.m`); today it
refuses others. An advertising library of 2011 reads all the names up to NSObject with
`-dictionaryWithValuesForKeys:`, so there was none such on the systems it was written for,
and here the exception ended the game's `-application:didFinishLaunchingWithOptions:`. So
an app linked before iOS 8 is told of no property of NSObject's or of its protocol's, and
of none by those four names on a framework's class (`aPropertySince8`). Where a model is
given the key "description", it finds no property and passes over it, as it did.

A class may declare a property again that a class above it has, and a model that has a
`description` of its own always does. `class_addProperty` refuses that, though a class
out of an image lists it, each with its own type. The bridge keeps those aside
(`properties_aside_`) and puts them in the list and before the other by name.

### A class of the system's that a nib names

A nib can name a class of the system's as a view's custom one, and UIKit then
reads it by its class swapper: the object it allocates is registered with the
coder, and an `-initWithCoder:` that answers another raises ("This coder is
expecting the replaced object"). The stand-ins for the web view and for
`UISearchDisplayController` come of just that where a nib holds the class
itself, and a page of one that named its web view so never came up. So the name
is changed where the swapper reads it (`registeredGuestClassName`, by
`standInDecodedInPlaceOf`), and the stand-in is what it allocates.

### An instance variable set by its key

Key-value coding sets an instance variable itself where a class has no setter
for the key. A guest's instance variables are registered as opaque blobs of the
guest's own size, so Foundation finds no type in them and calls the key
undefined, and the bridge answers there (`guestSetUndefinedKey`,
`guestUndefinedKey`): an object as its handle, a number at the width its letter
has in the guest, and a struct from an `NSValue` and as one. Any struct, as in
Foundation, and no union. A game can keep its menus in a file that names
cocos2d's own variables, the `endPosition` of a `CCMoveTo` among them, and never
got past its loading screen.

A value the guest makes with its own `@encode` is made of today's struct where
the frameworks have one, for their `-CGPointValue` reads sixteen bytes and a
value of type `{CGPoint=ff}` held eight. In a struct of the guest's own a `long`
is four bytes on both sides and a `long long` eight (`valueFields`).

### A word an invocation carries

`-[NSInvocation setArgument:atIndex:]` copies whatever word it is pointed at,
and a method that declares an argument an object may be handed one that is
none: a pointer into the app's own memory, or a number, which the method casts
back. cocos2d's CallFuncND sends its `data` so. The bridge had put nil there,
since an address of the guest's that is no object ends the launcher when it is
retained or messaged, and the method read through nil.

The word goes in as it is and comes back as it is, to the guest's method and to
`-getArgument:atIndex:`. It is taken out, and nil left, before the two things
that would treat it as an object: `-retainArguments`, which a timer and an
NSInvocationOperation send, and the invocation of a method that is not the
guest's. So the invocations a guest makes are of a class of ours,
`Ios32WordInvocation`, which says it is NSInvocation. An invocation cannot be
made one later: it signs what it holds with its class, and stops the process
if that has changed. One a framework made and handed to the guest therefore
still has nil put in it. `m32run --invocation-words` fills in, sends and
retains one of each.

## Foundation's text, as iOS 9 wrote it

A guest's strings, numbers and dates are the host's Foundation's objects, and
what they say of themselves is today's: some of it is spelt as no 32-bit app
was ever answered. The measurement app (`tools/devprobe/`, the `fw.foundation`,
`fw.formatters`, `fw.defaults` and `fw.encodings` lines) asked an iPhone 5 on
iOS 9.0.2 the same questions, and where the answer is a fixed rewrite of
today's it is put back -- `core/src/bridge/objc_bridge/era_foundation_text.mm`
and `ios32/era_text.h` hold the rewrites, and `m32run --eratext` asks each
through the guest's own imports (`check_foundation_text_is_ios9s`):

- **A data's description** is `<01080f16 1d>`, every byte, not
  `{length = 5, bytes = 0x01080f161d}` with the middle of a long one left out.
  Apps of the era made their push token's hex from this text. On NSData's own
  `-description`, once for the process (`installEraDescriptions`), so that a
  data inside an array, a dictionary or an OpenStep property list is written
  the same way when the collection describes itself inside Foundation; and a
  value of a struct Foundation does not name, which today's NSConcreteValue
  writes in the same form, is its bytes in the old one.
  `IOS32_ERA_DATA_TEXT=0` leaves both as they are.
- **A real in JSON** is the number's description -- 0.1, 0.3333333333333333,
  1e-07, and 0.1 for 0.1f -- where today's writer writes seventeen digits of
  the double. The host writes the text, and the reals are found in it in the
  order it wrote them, each checked to be the number in that place, and
  written again (`eraJSONData`, the arm for
  `+[NSJSONSerialization dataWithJSONObject:options:error:]`). A write the
  host refuses or raises for goes the ordinary way. `IOS32_ERA_JSON_REALS=0`
  keeps the host's digits. The walk that finds the reals keeps each one's
  description as the bytes of its text, copied where the description is
  made, and no object: a dictionary is walked by
  `-enumerateKeysAndObjectsUsingBlock:`, which runs each call of its block
  inside a pool of its own, so a description kept as the string it was made
  as is freed before the text is written again. Until 2026-12-20 it was kept
  so, and a real in a dictionary whose description was too long to be a
  tagged pointer -- a time in seconds, a third -- took the host down in
  `-length` (0.1 and 0.5 are tagged, and lived).
- **A URL of a string iOS 9's parser refused** is nil: a space, a character
  outside ASCII, a `%` with no hex after it. Since iOS 17 Foundation encodes
  such a string into a URL for an app linked on it, which this launcher is.
  `CFURLCreateWithString`, the parser NSURL was built on, still refuses them,
  so it is asked first; a string it takes is made by the same call as ever
  (the arm for the four string forms of NSURL).
- **A geometry value's text** is each CGFloat at eight digits, `%.8g`,
  because a guest's CGFloat is a float: `{0.1, -2}`, `NSSize: {0.1, 1000000}`
  (`NSStringFromCGPoint` and its kin in `cg_bridge`, and `-description` of an
  NSValue of a point, a size, a rectangle, a transform or insets through
  `retoldResult`).
- **A date formatter's time** has a plain space before AM and PM, and its
  pattern before the `a`, where CLDR 42 put U+202F; **a number in a locale**
  -- a number formatter's, `-descriptionWithLocale:`, a `%d` or `%@` of
  `-initWithFormat:locale:` -- groups with U+00A0 where CLDR 34 put U+202F for
  French and others (`eraRetoldText`, for what a guest is answered only; the
  launcher's own text is today's). The rest of ICU's data is the host's and
  stays: " at " in a medium date and time, "Greenwich Mean Time" for `zzzz`,
  the formats a number formatter says it has, "not a number" spelt out.
- **A class's name** a guest reads (`NSStringFromClass`, `class_getName`,
  `object_getClassName`, a `%@` of a class) is the name iOS 9 gave the object
  where today's class has one no 32-bit app could have written:
  NSTaggedPointerString is `__NSCFString`, `__NSSingleObjectArrayI`
  `__NSArrayI`, `__NSTaggedDate` `__NSDate`, and this side's stand-ins for
  the preferences and a guest-memory data `NSUserDefaults` and
  `NSConcreteMutableData`, the screen's fixed coordinate space
  `_UIScreenFixedCoordinateSpace`, and each class a guest is handed for one it
  asked for (`substitutedClassName`) the one it stands for: a `UITextView` says
  so and not `Ios32TextView` (`ios32::eraClassName`, asked by
  `guestVisibleClassName`), and the launcher's own application, a SwiftUI
  subclass, `UIApplication` (`namesTheHostsApplication`). The class itself is
  the host's; only its name is told. `IOS32_ERA_CLASS_NAMES=0` tells today's
  names.
- **A class's name in a framework's text** is the guest's as well: the
  description of a class of its own, by itself, as an item of a collection,
  joined in a list or through `-valueForKey:`, and that of an instance, which
  begins with it. An app looks things up by `[[self class] description]`: a
  game's picture of what it fires was asked for under the name the class is
  registered by here, and each shot ended in an assertion. A class is asked
  inside Foundation too, so NSObject's own two methods tell the name, once for
  the process (`installGuestNamesInDescriptions`); a text of UIKit's or of an
  exception is told the guest's names on its way out
  (`textWithGuestNames`, from `retoldResult` and a `%@` of the guest's), with
  each stand-in's by the class it stands for. The address in such a text is
  the host's, not the one `%p` gives the guest. `fw_own_name` of
  `tools/devprobe` asks, and `IOS32_NAMES_IN_TEXT=0` leaves the registered
  names.
- **An unsigned char's number** is an SInt16, `s`, except a value of 12 or
  less, which CoreFoundation's cache of small numbers answered as an SInt32.
  And `-descriptionWithLocale:` of an unsigned long long above LLONG_MAX is
  the signed number of its bits, `-1` for ULLONG_MAX, as iOS 9 wrote it.
- **A preference read as another type**: a string is an integer only where the
  whole of it is one after any white space (`" 1"` is 1, `"12abc"` and `"1.9"`
  are 0), and a boolean only where it is `YES` or `true` in any case or such
  an integer with nothing before it and not 0 (`" 1"`, `"y"` and `"T"` are NO),
  whatever the SDK. A file URL is stored as its path. What comes back of a
  stored value follows the link SDK (`guestLinkedSdkTold`): the same build
  linked against 3.1, 6.1 and 7.1 read back the float it set and the path
  object itself (an NSPathStore2), and against 9.0 a double and a string of
  its own, as from the preferences' serialisation; so a float is stored as a
  double, and a path as a string of its own, for an app linked on 9.0 or
  later only (8.x was not measured and is taken as the older).
- **`-initWithFormat:locale:`** is built from the guest's words like the other
  printf-style methods, each number and `%@` written by the host in the locale
  given, one conversion at a time (`formatWithWords`). It was refused as a
  variadic method the bridge could not build, and that ended the session. `%a`
  is a conversion as well, two words wide.
- **The kind an initialiser makes** is its allocation's to say. Where the bridge
  reads a format or a list out of the guest's words, it gives what it read to the
  object `+alloc` answered (`textMadeByItsAllocation`, `listMadeByItsAllocation`),
  which knows whether it was asked of a class or of its mutable twin;
  `-stringByAppendingFormat:` answers a string that is not to be written to,
  whatever the string it is asked of. All of them were answered with the mutable
  kind, as if nobody could tell, and a mutable object's `-copy` is another
  object. An app of the era stored a string it had only been lent, asked for
  another out of it with `-initWithString:` and never let go of that: on an
  iPhone 5 the other is the same string with a reference more, which the stored
  one lived by, and here it was gone at the end of the turn. A publisher's page of
  its other games came up empty so. An `NSCountedSet` lost its counts the same way,
  and an `NSOrderedSet` of `-initWithObjects:count:` was an array. `fw_same_string` of `tools/devprobe` asks for
  the kind of each and for what gives the same object back;
  `m32run --nillist` sends the initialisers.
- **A list of objects that ends at nil** is handed over whole. The encoding of a
  method declared with `...` stops before its list, and the send was made with
  the arguments it names: `+[CIFilter filterWithName:keysAndValues:]` read the
  rest from the host's stack, retained a word that was no object and took the
  launcher with it. The names that take one are listed (`nilTerminatedName`:
  the appearance proxies' `whenContainedIn:`, CoreImage's `keysAndValues:` and
  `-[CIFilter apply:]`), and the words up to the nil go as real variadic
  arguments. So do a dialogue's titles and a collection's members in a send to
  super, from an initialiser of the guest's own; any other send of those is
  built from the guest's words before it gets here. A format sent to super is
  written here and goes as `%@` and the text. `+[NSExpression expressionWithFormat:]` is built from its format
  as `+[NSPredicate predicateWithFormat:]` is. `m32run --nillist` sends them.
- **iconv** answers as iOS 9's libiconv (GNU's, 1.11) where the host's answers
  otherwise: WINDOWS-31J and CP51932 are no names it has; CP932 reads the six
  codes of row 1 where Shift_JIS and Microsoft's table part as JIS X 0208 has
  them (0x8160 is U+301C WAVE DASH, not U+FF5E) and writes those characters,
  which the host refuses; EUC-JP writes U+FF5E as JIS X 0212's 0x8FA2B7.

What iOS 9 answered differently and no rewrite reaches is the host's: a
date's text before 1582 (`+distantPast` is `0001-01-01` today and was
`0000-12-30`), what the JSON reader makes of a number too large for a long
long (today a `Q` number, then an NSDecimalNumber) and how its errors are
worded, the order of a binary property list's keys, the significant digits of
a real in `-descriptionWithLocale:` (fifteen then, sixteen now), and the
classes JSON, property lists and the preferences hand back (`__NSCFArray`,
`__NSCFString`, `__NSCFData` then).

### A place before a string's first character

A loop that looks at the character before the one it is at asks, with its first,
for the character at -1. A place is an NSUInteger, and -1 the largest there is; but
CoreFoundation compared it with the length as the signed number CFIndex is, let it
by, and answered what lay there. On an iPhone 5 with iOS 9
(`tests/data/device_string_before_iphone5_ios9.txt`,
`tools/devprobe/cases/fw_string_before.m`):

| the string | the character at -1 |
| --- | --- |
| made at run time, of 8-bit characters, 255 or fewer | its length, as the byte it is kept in: a character of MacRoman |
| longer than that, or of 16-bit characters | U+0000 |
| a literal | what the image has before it, as a rule the end of another |

`-getCharacters:range:` and `-substringWithRange:` answer the same for a range that
begins there and ends inside the string, and so do `CFStringGetCharacterAtIndex`
and `CFStringGetCharacters`. Every other send refuses such a place there as it does
today: a search, a replacement, a deletion, a list's and a data's.

Here the place is a number of 32 bits in one of 64, and a short string is one the
runtime keeps in its pointer: both are refused, with an exception. A game wraps its
dialogue by such a loop, and the raise left its frame half done; at the next touch
the page was asked for again, inside itself, until the stack ran out. So a raise out
of one of the three sends is looked at once more before it is the guest's
(`answeredBeforeTheFirst`), and for a place before the first it is answered as above
(`unitBeforeTheFirst`). Nothing is asked of a send that did not raise. What lies
further back than the length is the object's own header there, and U+0000 here; a
place more than 4,096 back, and a class of the guest's own, are refused as before.

## C functions

A C import has no type encoding to marshal by, so its bridge has to know the
signature. The hand-written ones are `libc_bridge.mm` (libSystem: heap, files,
strings, math, pthreads), `gles_bridge.mm`, `al_bridge.mm`, `audio_bridge.mm`
and `cg_bridge.mm` (CoreGraphics, UIGraphics, CoreFoundation), all under
`core/src/bridge/`. Beside them is `generated_bridges.mm`, generated by
`tools/generate_bridges.py` from three clang parses of the SDK headers: iOS at arm64
for the host's types, iOS at armv7 for the widths the guest actually passes,
and macOS for what the harness can also call. It is checked in rather than
built, because generating it is slow (`make generate-bridges`). What the generator
would not take is listed with a reason in
[generated_bridges_refused.txt](generated_bridges_refused.txt). The launcher's build, and
`make apps`, check that no generated bridge answers a symbol a hand-written
one already claims.

A function's first argument is the object it is about, and a null there is
refused: the call is not made, the guest is answered nought, and the log says
"_X was handed 0 for argument 1" once. CoreFoundation's headers mostly do not
say whether they take one, and CFDataGetLength of nothing ends the process. Two
things are not refused: a null allocator, which is the default one, and a null
where the header itself names the first argument nullable (the tag `'o'`), for
there it is a word with a meaning. CGColorSpaceCreatePattern of nothing is the
space of a pattern that brings its own colours, and
CGImageSourceCreateIncremental of nothing a source without options. All 297 such
functions were called with one: CGColorGetConstantColor alone is stopped by it
and stays refused.

Where CoreGraphics on iOS 9 answered otherwise than today's, `cg_bridge.mm`
answers as an iPhone 5 on iOS 9.0.2 did (`tools/devprobe/cases/fw_graphics.m`;
`m32run --cgdevice` asks each rule by itself, `check_coregraphics_answers_as_an_iphone_of_ios_9`
holds it to the device's lines). A bitmap context is made only in the
pixel formats iOS made one in -- alpha alone, grey without alpha, RGB at
five bits skipping the first, RGB at eight in thirty-two premultiplied or
skipping -- where today's makes sixteen bits and floats a component, grey
with alpha and CMYK too (`iosMakesBitmapContext`; the row that is not whole
pixels is still made, as iPhone OS 4 to 6 made it, `wholePixelRow`). A
context's and an image's bitmap info is told without the pixel format
today's puts in a five-bit one (`guestBitmapInfo`). A colour space by name is
the device's of its model, because iOS 9 matched no colour between spaces --
a grey of 0.5 in the generic RGB filled the device's RGB with 0x80, not
0x92 -- and a name iOS 9.0 did not have is no space (`namedColorSpace`). An
image `CGImageCreateWithPNGDataProvider` or `...JPEGDataProvider` decodes is
in the device's space, so its samples draw as they are, whatever its gAMA
says (`deviceSpacedImage`). `UIImagePNGRepresentation`'s bytes lose the eXIf
today's encoder writes and the pHYs it writes for 72 dots an inch, which
iOS 9 wrote neither of (`pngAsIOS9Wrote`). An image context of scale 0 is
made at the scale of the screen the guest is told it has, not the host's.
And the geometry -- the CGRect and CGAffineTransform calls -- reads and
writes its CGFloats as the NEON they were on the device: a denormal is
nought, with IDC or UFC raised (`neonInput`, `neonResult`). What is not
answered so: the device's naive CMYK and its luma for grey, which are
today's colour management's here; a sixteen-bit image, whose channels the
device made eight bits before it premultiplied them; the eXIf of a JPEG; the last step of an
edge's coverage and of a scaled image's interpolation; and a UIImage decoded
by UIKit, whose image is UIKit's own.

`CGBitmapContextGetData` answers for every bitmap context, whoever allocated
the bytes: a guest draws into one with calls and reads and writes it through
the pointer, by turns, to blur a picture in place or to measure its colours.
So the bytes are not copied. The pages CoreGraphics gave the context are put
into the guest's space as well (`CgBridge::contextBytes`,
`GuestMemory::shareHostPages`), and the guest is told where in them the bytes
start; the width, the height and the row are the context's own. Told there
were none, as before, a guest that did not ask for nil wrote its picture to
address nought. The pages are taken out of the guest's space once the context
has gone and the guest asks for another's. A view's context is the exception:
a guest reads that one's bytes in points, from a buffer of its own
(`aViewDrawsWith`). `m32run --contextbytes` draws, writes and reads both ways.

An image over the guest's own buffer (`CGDataProviderCreateWithData`) is made
from a copy of it, since the guest may give the buffer up before the image
goes. A device's had no copy, and a program that draws its own frames writes
the next one into the buffer and draws the image again, or hands its layer
the image or a copy of it. So the copy is read again from the guest's buffer
wherever an image over it is made or drawn or its provider copied, and where
one is given to a layer, an image view or a UIImage: there as it is given,
and once more by the first observer of whatever the main run loop does next,
because an iPhone 5 on iOS 9 shows what the buffer holds as the turn's
changes are committed (`fw_layer_bytes`; `CgBridge::imageIsShown`). Core
Animation reads an image once, there and here, so an image given to a layer
a second time shows what it showed. A part cut out of an image
(`CGImageCreateWithImageInRect`) has only its own pixels read, by where they
are in the buffer (`CgBridge::partOfImage`). `m32run --shown-images` asks
when each is read.

A plain `void *` is handed over as the guest's address, which is right for a
buffer and wrong for one value of a type another argument names: the
CFNumberType of CFNumberGetValue, the CGPDFObjectType of
CGPDFObjectGetValue, a paragraph style's specifier, a property's ID, an
event's type, or the address of a reference (CFURLCopyResourcePropertyForKey).
Handed the guest's address, the framework read and wrote this side's width
of the type -- eight bytes of a long, of a CGFloat, of a pointer -- and laid
a struct out as this side does: an AudioFramePacketTranslation is twenty
bytes to the guest, whose long long is aligned to four, and twenty-four here,
an AudioFormatListItem forty-four and forty-eight, a MusicTrackLoopInfo
twelve and sixteen. Each such call is named in the generator's
TYPED_BY_ANOTHER_ARGUMENT and is never generated: it is answered by hand
(`cg_bridge/foundation_typed_values.mm` for CoreFoundation, CoreGraphics and
CoreText -- a paragraph style is made and asked by one table of what each
specifier names, `paragraphSpecifierKind`, so that CTParagraphStyleCreate
takes the line bounds options and the tab stops at the guest's width as
well -- `audio_bridge/call_units_files.mm` for AudioToolbox's properties,
by one rule of which properties are items laid out otherwise,
`audioPropertyItemWidths`), or refused. A `void *` beside a parameter whose
type or name says it is a code -- a ...Type, a ...PropertyID, a specifier --
that is in neither that list nor PLAIN_BESIDE_A_CODE, the ones read and found
to be the same bytes whatever the code says, is refused as not yet read, so
that one the SDK adds cannot be generated before it is read; and
`generate_bridges.py --check`, which the build runs, fails a table that
generates a name of the list.

A camera's frame reaches the guest as two tokens the ObjC bridge keeps for
the frame in flight -- the sample buffer's, which the delegate is handed, and
the pixel buffer's, which `CMSampleBufferGetImageBuffer` answers -- guest
cells and not handles, so that thirty frames a second neither grow the
handle table nor keep the capture pool's buffers from coming back
(`cameraSampleBuffer`, `cameraPixelBuffer`). The generated table resolves
its arguments through the handle table, where neither is a token, and
refuses the call with nought; so the calls a delegate of iOS 4 to 6 makes of
its frame are answered by hand, in
`libc_bridge/call_corevideo_coremedia.mm`: the pixel buffer's format, size,
planes, rows, data size and extended pixels; its lock, base addresses and
unlock; its retain and release, by CVPixelBuffer's names and CVBuffer's,
counted on the frame as CFRetain and CFRelease of a token are
(`cameraTokenRef`); an attachment; and the sample buffer's image buffer,
format description and times. A buffer the guest holds a handle of is
answered by the same arms as the generated table answered it. Still refused
for a frame's token: CVImageBuffer's sizes, clean rect, colour space and
flip, CVBuffer's other attachment calls, CMGetAttachment, the sample
buffer's other getters, and the CoreFoundation calls that take any object
(`CFGetTypeID`, `CFEqual`). Where the camera is this side's -- the
simulator has none -- its frames are 640x480, drawn or read from the movie
`IOS32_FAKECAMERA` names, in the pixel format the guest's
`-setVideoSettings:` asked for where an iPhone's video data output makes
that format (32BGRA, and bi-planar 4:2:0 in video range and in full range),
and in video-range 4:2:0, the camera's own for a video preset, for settings
that name none or one an iPhone does not make (`cameraFormatFor`,
`fakeCameraFormat`, `drawFakeCameraFrame`). The frames of one format share
one format description, so the guest's handle for it is one handle. `m32run
--camera-frames` asks a frame of each format what a delegate asks, and
`check_a_camera_frame_answers_what_its_delegate_asks` holds the answers.

Which framework methods really take a `double` or a `long long`, a pointer to
one or a struct of either -- the questions above -- is answered the same way, by
`tools/generate_guest_widths.py` into `core/include/ios32/guest_widths.h`, from
the guest's parse and this side's of the same headers; the selector lists it
replaced, which still answer a selector the table does not have, by
`tools/generate_double_selectors.py` into `core/include/ios32/double_selectors.h`.

dyld's questions of an image's LC_VERSION_MIN_IPHONEOS --
`dyld_get_program_sdk_version`, `dyld_get_program_min_os_version`,
`dyld_get_sdk_version` and `dyld_get_min_os_version`, libdyld's since iOS 6
and in no public header -- are what UIKit asks to choose between an old
behaviour and a new one, and a guest's own code, or a library it links, asks
them the same way. They had no bridge: the import was refused and the guest
call that made it ended there. They are answered in
`libc_bridge/call_mach_dyld_osatomic.mm` from the header in guest memory,
the executable's or the one the guest hands over, packed 0xXXXXYYZZ: the
command's `version` for the minimum and its `sdk` for the SDK, and 0 for a
header that is not a 32-bit Mach-O one. An image with no such command --
linked before the linker wrote one -- or whose `sdk` is nought has a
minimum of 0, as dyld answered; for its SDK dyld derived one from the
versions of the libraries it links, and here the executable's is the one
the rest of the bridge goes by, the one its Info.plist names as the launcher
read it (`guestLinkedSdkTold`; see "The SDK a guest was linked against"), and
another image's 0. Every build Xcode makes writes the two with the same
SDK; where an executable's differ, the command is answered, as dyld
answered it, and the difference is said once a session. A name dlsym is
asked for comes back as its trap, as for every name `kLibcEntry` lists.
`check_dyld_answers_an_images_version_min` runs the arm, cut from the
bridge, against headers made in a guest memory of its own, and
`check_dyld_answers_through_its_traps` reads `m32run --dyld-versions`, which
asks all four through their traps, of headers made in guest memory and of
the executable, and dlsym of each.

Two families of C functions a guest imports by name, whose headers the SDK
does not have, are answered by the bridge itself rather than handed to the
library of Apple's they name. CommonCrypto's Diffie-Hellman -- `CCDHCreate`,
`CCDHGenerateKey`, `CCDHComputeKey`, `CCDHRelease`, with the group the data
symbol `kCCDHRFC3526Group5` -- was CommonCrypto's, opened and looked up;
today's exports the four functions and no group, so the guest's group read
as nought and no key was ever made. The guest's group is now a token of the
bridge's (`LibcBridge::dhGroupToken`), a key the bridge's, and the arithmetic
in RFC 3526's 1536-bit group the Rust core's (`rust/crates/ios32-dh`), with
private keys from `SecRandomCopyBytes`; what each call returns and writes is
CommonCrypto's (`libc_bridge/call_later_javascriptcore_midi.mm`), and
`m32run --dh` holds it to CommonCrypto's own, keys exchanged both ways and
every argument it refuses or measures
(`check_commoncryptos_diffie_hellman_is_answered_here`). Only the private key
is secret, and how long the arithmetic takes and what memory it reads do not
follow it: every exponent is 1536 bits read four at a time, every window
multiplied in, the table read whole under a mask, and Montgomery's last
subtraction chosen by a mask. What this does not promise: the processor's
data-independent timing mode (DIT) is not set, the compiler is trusted to
keep the masks as masks, and the values the arithmetic leaves on the stack
are not cleared (the key itself is, when it is released). ICU's
normalisation to NFC -- `unorm2_getNFCInstance`, `unorm2_normalize`,
`unorm2_hasBoundaryBefore`, `unorm2_spanQuickCheckYes` -- was ICU's, looked
up in libicucore; it is answered with `CFStringTransform`'s "Any-NFC", which
is ICU's normaliser behind Core Foundation's public call
(`CFStringNormalize` is not: it leaves a precomposed Hangul syllable and a
following jamo apart and does not know Unicode 16's compositions), and with
the properties `uchar.h` publishes, from which the boundary before a
character and ICU's quick-check scan are worked out as ICU works them out of
its own data (`icunfc`, beside `icuEntry`). `m32run --nfc` holds the four to
ICU's own for every code point alone and for strings of what normalisation
acts on (`check_icus_nfc_is_answered_with_published_calls`). The result is
made apart and copied in: nothing is written past its terminator, where ICU,
working in the destination itself, may leave what it made on the way, and
nothing past an overflow, where ICU may leave part of its result.
ICU's break iterators (`ubrk_*`) and its bidi (`ubidi_*`) are still ICU's,
looked up by name: `CFStringTokenizer` breaks words, lines and sentences
otherwise than ICU does, `rangeOfComposedCharacterSequenceAtIndex:` groups
characters otherwise than ICU's grapheme clusters (a CR LF, a prepended or
spacing mark, a joiner), the warning `ubrk_open` writes follows ICU's own
reading of the locale's name and its data, and Core Text's runs carry a
direction and no level.

The four `_SecItem*` calls are answered in the launcher out of a store of the
guest's own (`data/<bundle id>/Keychain`; a standalone app's go to the system,
[standalone.md](standalone.md)), and a search of it hands out what a search of
a device's keychain does:

- the reference of a key is a `SecKeyRef` and a certificate's a
  `SecCertificateRef`, made of the item's bytes as they are asked for. That is
  how an app of the era came by a server's public key: add its bytes, ask for
  the reference, encrypt with it. A key that does not say which half it is is
  a public one, and one that names no algorithm RSA; bytes that are no key
  answer noErr and nil, as a device did. A password has no reference, and is
  answered with its attributes;
- a persistent reference is twelve bytes, the item's class and its number in
  the store, and it, or a reference (`kSecValueRef`), in a query names that
  item and no other;
- more than one kind of answer is a dictionary of them;
- a key or a certificate is also added as itself, by `kSecValueRef`. An
  identity is not (-50): nothing public makes one again of its two halves.

`SecKeyGeneratePair` puts the halves the guest wants permanent in that store
too. The system is asked for a pair that is not permanent, since what it keeps
is in the launcher's own keychain, where the guest's next search does not look.
`SecKeyEncrypt`, `SecKeyDecrypt` and `SecKeyRawSign` answer -50 of what is no
key, which Security would read as one. `m32run --keychain-refs` asks all of it
of a store in a directory of its own
(`check_a_guests_keychain_hands_out_keys`).

## A path into the bundle

A guest's bundle is where the launcher keeps it, behind a container's path of
two hundred bytes; the guest is shown a short link to it
(`setGuestBundlePath`), and every answer that leads inside begins with that
link, because a guest compares and concatenates them. `guestShortPath` says a
path so and `guestShortURL` a URL, for the C calls of CFBundle where they are
answered and for NSBundle's on the answer's way back (`retoldResult`): the
lookups and the lists, where a bundle is and the directories it keeps, asked of
the guest's own bundle or of one inside it.

A URL keeps its shape. What CFBundle and NSBundle list, and the directories
beside the resources, are a name and a base -- `a.wav` in the bundle's URL, or
in its `en.lproj` -- on iOS 9 as today, and a guest can keep the unresolved
path of one as the file's name (`tools/devprobe/cases/fw_bundle_urls.m`, on an
iPhone 5). So it is the base that is said the short way. A single resource is a
whole path. `m32run --guestpaths` asks each
(`check_a_bundles_url_keeps_its_base`).

The bundle is loaded, too: `-load`, `-isLoaded`, `-loadAndReturnError:` and
`-preflightAndReturnError:` of the app's own bundle, and of a framework it
embeds, answer YES (`bundleIsLoadedHere`). The host's NSBundle finds an armv7
executable there and says it cannot be loaded.

## A path out of the bundle

A device kept an app's bundle beside its `Documents` and `Library`, in the
app's own home. So an app of these years changes to its bundle once and opens
`../Documents/settings.dat` from then on, or puts `/../Documents/save.plist`
after `-bundlePath` and hands it to Foundation. A guest's home here is a
directory of links (`setGuestContainer`), its bundle one of them, and the
kernel takes `..` from where a link leads: `Documents/apps` in the launcher,
where every app's `settings.dat` was one file, and in an app of its own the
system's directory, where nothing can be written.

`guestHomeFoldedPath` answers for that: a path whose `..` climb out of the
bundle, or of another link, is taken as text and is the path in the home. It
is asked by its name in the home, by the directory the link leads to, and
relative to where the guest has changed to. One whose `..` stay inside is left
to the kernel.

- **The C calls** that name a file ask it, each for itself: those that read
  through `guestSystemPath`, those that make, move or remove directly.
- **Foundation** has the kernel's answer, so what a guest sends it is folded
  first (`foldPathArguments`, before any other arm of `msgSendBody`). A
  selector says which of its arguments is a path by the keyword's last word --
  `Path`, `File` or `URL`, and not `IndexPath` or `KeyPath` -- which is read
  once a selector (`CachedSel::kTakesPath`). The destination of a symbolic
  link is stored as written. A path asked to standardise itself is folded
  before it is asked. A method of the guest's own is sent what was sent.

Not folded: `readlink`, `glob`, `mkstemp` and its kin, `mknod`, and the names
`+imageNamed:` and `-pathForResource:ofType:` are given.
`m32run --homelinks` writes each way and looks where the file went
(`check_a_path_out_of_the_bundle_is_in_the_guests_home`).

## Darwin notifications

`notify(3)` is the system's own (`call_poll_notify_asl.mm`), so an app hears what it
posts itself, what its `CFNotificationCenter` posts to the Darwin centre, which is
the same broker, and what the system posts. Until 2026-12-30 every call was answered
as working and nothing was ever told. A token is the host's, and one the app was not
given is refused. A block is run on the queue the app named, once for each post, with
the token for its argument (`pumpNotifications`), and a signal goes to the app's own
handler, not to the host's process. A descriptor is written the token. A Mach port
is given and hears nothing, as no port of a guest's carries a message. The session's
end gives every token back. `tools/devprobe/cases/os_notify.m` asked the device.

## A variable asked for by its name

A variable of the system's exists here only where an app imports it: its import is
given a piece of guest memory that holds what an armv7 process finds there
(`bindDataSymbols`). `dlsym` and `CFBundleGetDataPointerForName` are asked for ones
the app does not import, and answer in this order: the variable of an import of the
app's, a constant known to hold an object, the app's own exports, and any other
variable an import of that name would have been bound to, made as it is asked for
(`variableNamed`): a type of dispatch source, `CGRectZero`, `environ`, the page size.
A name has one address for the session. A function's name is answered with a trap,
as before, and a name nothing answers with null.

## An app's own libraries

An app of the era was one executable, but some bring libraries: a Swift app its
runtime, an app of iOS 8 on its frameworks, a game its modules, an emulator its
cores. Every one is converted with the app (`docs/image-format.md`), and every
one is mapped and bound as the app starts (`Loader::load`), each above the last.
Two kinds are told apart there:

- **The linked ones**: those of `Frameworks`, and one elsewhere in the bundle
  that the executable, or a linked one, binds a name to. They are the app's from
  its first instruction, as dyld had them, and begin before it: each image's
  `+load` methods and then its initialisers, a library's before those of what
  links it, the executable's last (`Loader::beginnings`). Swift's runtime does
  not: what it is asked for here is the bridge's to answer.
- **The ones the app opens itself**, with `dlopen`, as it runs. They are last in
  the loader's list, and what they export is bound to nothing.

They are mapped early because every guest thread reads the list of images
without a lock. What the app can tell is when it opens one
(`LibcBridge::openOwnLibrary`, `own_libraries.mm`), and that is as an iPhone 5 of
iOS 9 answered (`cases/libc_own_library.m` of `tools/devprobe`):

- The path is the file's, or one with `@executable_path/`, `@loader_path/` or
  `@rpath/`. A bare name, or a path from the current directory, is no library of
  the app's.
- The first `dlopen` runs its `+load` methods and then its initialisers, after
  those of a library it links that has not begun. Another answers with the same
  handle and runs nothing.
- `dlsym` on the handle finds what the library exports, what it links, and what the
  system has, and nothing else of the app's: the modules of a game all call their
  entry point the same. By `RTLD_DEFAULT` a name is found only in a library opened
  `RTLD_GLOBAL`, which is also what no word said means.
- As many `dlclose`s as there were `dlopen`s end it: what it gave `atexit` and its
  destructors run, the last first, and then what it links is let go of. The next
  `dlopen` begins it afresh, its variables as the file has them. A game lets its
  menu's module go and loads it again for the next one, and the module counts on
  its variables being zero.
- One with Objective-C in it, or opened `RTLD_NODELETE`, stays whatever is let go
  of.

A bind looks where it names, in a library of either kind and in the executable: in
the library it was linked against, in itself, or in the executable, which a plug-in
calls back into. Two libraries that define one name each answer for their own. A
name left to be looked up flat, as `libtool` had them, is the executable's if it has
one, then a linked library's, then the library's own.

What differs: the classes and categories of a library the app opens itself are
registered at the launch with the others', so `NSClassFromString` finds one before
the library is opened. And a flat name is settled at the launch
(`cases/libc_own_library.m`, `own.flat.*`): where two libraries opened `RTLD_GLOBAL`
at once have the same one, the device gives the second the first's, and here each
has its own; and one that only another library has is found whether or not that one
is open to all.

## libxml2

An app of the era that links `/usr/lib/libxml2.2.dylib` reads libxml2's trees
as memory: `node->children`, `node->ns->prefix`, `nodesetval->nodeTab`, at the
32-bit offsets its headers gave it. Some write them as well -- an Objective-C
wrapper moves a namespace from one element to another by relinking `nsDef`,
keeps its own object in `_private`, renames a node by its `name`. The host's
libxml2 is a 64-bit library whose every struct is laid out otherwise, so there
are two ways to answer such an app, and the launcher has both:

- **Automatic**, the default: the host's libxml2, with a copy of every tree kept
  in guest memory in the 32-bit layout (`core/src/bridge/xml_bridge.mm`).
- **Bundled**: libxml2 2.9.14 itself, built for armv7 by
  `tools/guestlibs/build_libxml2.sh`, shipped gzipped in the bundle and run
  beside the app as guest code.

The first answers every name the iOS SDK's libxml2 exports: 1,636 functions
and 47 variables, the 237 that apps of the era were found to use
(`tests/data/libxml2-functions.txt`) among them. A name some older version had
and neither library has now is all that is left without an answer. An app
cannot be moved from one library to the other once it holds a tree, so the
launch asks first: if the app, or a library it brought, binds a libxml2 name
the bridge has nothing for (`LibcBridge::unansweredLibxml2`), it gets the
second with Automatic too, and the log names the function that decided it.
`m32run IMAGE` prints the same answer under "imports".

What the host's library is built without, the places and ranges of XPointer, is
done by the bridge. The functions that make and take apart a range, a point or
a set of them (`xmlXPtrNewRange` and its fellows) work on the guest's own
memory. In the text of an expression the host's evaluator still takes a set of
places, filters it and lets it be the answer, and has only forgotten how to make
one. So `here()`, `range()`, `range-inside()`, `string-range()`, `start-point()`
and `end-point()` are functions of the bridge's own put in place of the host's,
and a `range-to()`, which is a step of a path and no function, is spelt for the
host as one: `P/range-to(E)` is read as a call of `count()` with `P`, a mark and
the number of `E`. That one because libxml2 leaves its argument in the order it
was found in. An error in such a text is told of the text the program wrote, at
the place in it (`core/src/bridge/xml_bridge/call_places.mm`).

One thing is left that the bundled library knows and the host's does not: an
XInclude whose `xpointer` attribute uses one of these, which libxml2 evaluates
inside itself, where it is an error. The bundled one in its turn is built
without the clients for HTTP and FTP and without modules, which the host's has.

**The mirror.** After a call, a struct of the host's that it reached for the
first time is given a place in guest memory and written there, with all it
links to, and one the call may have changed is written again. Before a call,
what the guest wrote is found by comparing the structs the call reads with a
copy of what was last written to them; a word that differs is carried over as
the field it is, a link to the host's struct behind the address, a string into
the host's heap. A call that reads a node looks at that node, its attributes
and its ancestors, and one that walks a document at all of it, so a child
added to ten thousand costs no more than one added to ten, and writing the
document out costs what writing it out does. A struct the guest made itself --
`malloc`ed, or on its stack -- is taken into a tree the first time a link
names it. A string kept in the document's dictionary is one string for all
that use it, on both sides: a letter the guest writes into it is written for
all of them, as it was on the device.

What the guest took out of a document by hand no walk of the document comes
to, and the document's own struct is freed with nothing left to say where it
was: the Objective-C wrappers of the era make an element of a string this way,
parsing a document for it, cutting its links and freeing the rest. So before a
document goes, what still names it and was not read by the same call is read
too (`XmlState::pullStrays`).

**What is the guest's.** Everything libxml2 hands over to be freed with
`xmlFree` is of the guest's heap, whose `free` that is. An `xmlBuffer`, an
XPath result and a node set are the guest's own memory outright, so a program
that builds or takes apart one by hand finds what it left there. The parser's,
the reader's, the writer's and the XPath contexts are the host's objects behind
an address, with the fields a program reads -- `myDoc`, `node`, `wellFormed`,
the open elements' stack -- written at theirs. A validation, a parser of XPath
with the values on its stack, an address taken apart (`xmlURI`), a facet of a
schema and the shell of the debugger are structs a program declares or fills by
itself: the host's stands beside each for a call, and for longer where
something is under way in it. A list, a hash table and a dictionary are the
host's, and hold the guest's words. libxml2's variables
(`xmlIndentTreeOutput`, `xmlGenericError`, `xmlLastError`, one set to a thread
as libxml2 keeps them) are cells an image binds as data, put in place of the
host's for the length of a call and read back after it, so nothing the guest
sets reaches a framework's own use of the library. The functions a program has
libxml2 allocate by (`xmlMemSetup`, or `xmlFree` and its fellows written
directly) are the guest's code, and the host's own blocks stay the host's: what
is handed over to be freed is moved, when the call is over, into a block the
program's own function made.

**Callbacks.** A SAX handler, an error function, an input or output function
and an XPath lookup are entered as the guest's; the trees are brought up to
date before, and the host has its own variables back while the function runs. A
table of handlers is the guest's memory and is read again at each call, because
a program changes it in mid-document. What an app had not freed when it was
closed is freed with the session, each struct by itself and not by the links a
guest may have crossed, and none of its functions is entered for it.

**A server.** A call that opens an address on the network, or reads on in what
it opened, lends the guest's turn while it waits, so the app's other threads
run. libxml2 goes on making and freeing nodes meanwhile. That is its own
affair until one of them has a mirror -- a handler was shown the tree so far,
the app asked a reader for its node -- and from there on the call keeps its
turn to the end, because another thread's call may read the same struct
(`Op::away`). `check_the_other_threads_run_while_a_server_is_waited_for` reads
from a slow server under a thread that never stops making trees.

`tests/libxml2` is a program built for armv7 against the iOS SDK's headers
that uses every one of these names, writes trees by hand, and changes one
at random by calls and by hand in turns. `check_the_two_libxml2s_tell_a_program_the_same`
runs it with each of the two libraries and compares what it wrote down, line
for line. Two differences are known and kept, both listed there: how an error
begins that libxml2 prints through a program's `xmlGenericError`, where the
host does as a device did and the shipped build does not, and a copy of two
text nodes side by side, which 2.9.13 joins into one. The clients for HTTP and
FTP are asked of two servers of the check's own, and held against the same
source built for the Mac
(`check_the_clients_for_servers_say_what_they_were_told`). The 32-bit layouts are
one table (`xml_bridge/state.mm`), and `tests/libxml2/layout.c` has the
compiler check every row of it. `IOS32_XMLCHECK=1` compares the two copies of
every tree after every call; see [debugging.md](debugging.md).

## The SDK a guest was linked against

UIKit and the C library answer an app as the system it was linked for did, in
dozens of places, and so does the bridge. What it goes by is the SDK the app's
Info.plist names (`linkedSdkNamed`): `DTSDKName` ("iphoneos3.2"), and
`DTPlatformVersion` ("4.2 Seed 2") only where that names none. An app that names
neither is older than both keys, and counts as older than any version.

The two are not one fact. The second is the version of the developer tools'
platform, and until Xcode 4 one platform held several SDKs. An iPad app of 2010
was built by the tools of iOS 4 against the SDK of 3.2, the only one an iPad had,
and says "iphoneos3.2" and "4.0 GM". The tools of iPhone OS 2 and the first of 3
wrote the name alone. Read by the second, the first kind was taken for an app of
iOS 4, and the other for one older than iPhone OS 2. Of 4,600 apps of those years 354
name two versions and 1,229 the name alone.

Nothing else reads the two keys: a rule asks `guestLinkedSdkTold` for the running
guest, and the launcher `guestLinkedSdk` for one it has not started
(`check_the_sdk_a_guest_was_linked_against_is_read_in_one_place`).

## The machine and the system a guest is told

What the machine and the system are reaches a guest by a dozen routes --
sysctl by name and by number, sysctlnametomib, uname, gethostname,
host_info, NXGetLocalArchInfo, sysconf, getrlimit, NSProcessInfo -- and all
of them answer one device, out of `objc_bridge.h` and the tables beside
`guestMachineFor` in `objc_bridge/selectors_slots_settings.mm`:

- **The hardware is an iPhone 5's**, whatever machine is named: the A6 is the
  processor this emulates (armv7s, two cores), so `hw.cputype` 12,
  `hw.cpusubtype` 11, `hw.cpufamily` 0x1e2d6381, NXGetLocalArchInfo's
  "armv7s", 1,064,304,640 bytes of memory, 32 KB L1 caches, a 1 MB L2 and no
  L3, a 24 MHz timebase. Each is what an iPhone 5 on iOS 9.0.2 answered.
  What an A7 answers a 32-bit process was never measured, and an iPhone 4's
  one core would change how an app of 2010 threads its loading.
- **The names follow the machine told** (`guestMachine`): `hw.machine` is the
  identifier, and `hw.model` and `hw.targettype` are its board, "N51AP" and
  "N51" for iPhone6,1 (`guestBoardFor`) -- not the identifier again, as they
  were here: on a phone `hw.model` is the board, and an app matching it
  against a table of identifiers matched nothing on a device either.
- **The kernel and the build follow the version told**
  (`systemVersionOverride`, `guestReleaseFor`): `kern.osrelease`,
  `kern.version`, `kern.osversion`, uname's release and version, and
  NSProcessInfo's "Version 9.3.5 (Build 13G36)". There are two rows. 9.0.2's
  is the iPhone 5's, read off it; 9.3.5's -- what an app built before iOS 10
  is told -- has the release's build and Darwin, 13G36 and 15.6.0, and a
  kernel string whose date and xnu tag were not read off a device. A version
  with no row, and the host's own, keep the host's kernel.

sysctl is a table of leaves (`call_sysctl_sockets.mm`), each with its name,
its numbers and the shape the kernel hands it out in. The numbers
`<sys/sysctl.h>` fixes are those; a leaf the kernel numbers as it registers
it has the device's number where one was read (`hw.cputype` {6, 106},
`hw.optional.neon` {6, 121, 104}) and one of the table's own otherwise, so
that sysctlnametomib and sysctl agree and nothing is asked of the host. Some
leaves are one thing by name and another by number, as on a device:
`hw.pagesize` and the cache sizes are eight bytes by name and ints by number,
and `hw.availcpu` has no name. The shapes are XNU's: a 64-bit number by
`sysctl_io_number` goes into exactly four bytes as the int when it fits and
is ERANGE when it does not; the host name is cut to the buffer; and any other
value into a buffer too small is the kernel's ENOMEM, which its `sysctl()`
passes over when it has a length to write back -- success, a length of
nothing, nothing written, as the device answered every string asked into
four bytes. A failure leaves the caller's length as it was. One leaf is
answered where the device does not: `hw.cpufrequency`, by name, which iOS 9
dropped and the devices these apps were written for gave.

The process's own `kinfo_proc` is its 492 bytes with its pid, its
executable's name, SRUN, launchd for its parent, its own process group and
mobile's ids, and the size asked for is room for five more, as the kernel
says it; another pid is no process. host_info takes the old five-word count
as the kernel does, getrlimit and sysconf give a phone's limits (a 1008 KB
main stack, 950 processes of 1000, 256 files), sigaction will not say what
SIGKILL and SIGSTOP are set to, a thread has no alternate stack
(SS_DISABLE), its parent is pid 1, and getpgrp, getsid, getgroups,
mach_approximate_time, `__udivmoddi4` and `vm_kernel_page_size` are there by
name, as on the device.

A fault handed to a guest's own SIGSEGV handler (`deliverGuestSignal`,
`objc_bridge/turn.mm`) says what the device's kernel says to one: si_code
SEGV_ACCERR, which an iPhone 5 gave every SIGSEGV a read raised, and an
exception state with the exception number nought and ARMv7's fault status --
a translation fault on a page (7) for what nothing maps, the null page
among it, a permission fault (0xf) for a mapped page that refused the access
and for the kernel's half, and WnR for a store (0x80f writing to code). A
load from the null page faults at the load for every guest, as on the
device, whatever the host maps there (`setNullPageFaults`). Which other
accesses fault, and with which signal, is unchanged: there the device
differs (it raises SIGBUS writing to code or a read-only page, faults
reading 0xfff0, and on some accesses -- 0xfffffff0, a
PROT_NONE page -- the device's process ended where a handler here is
entered), and what decides whether an app dies is left as it was.

An instruction the processor refuses is the signal the device raises
(`guestSignalOf`, of the record and the instruction's word, through
rust/crates/ios32-interpreter/src/signal.rs): SIGILL with si_code
ILL_ILLTRP (2) at UDF, at CP15, at VMRS and VMSR of a register but FPSCR,
at what ARMv8 added and at an encoding nothing names; SIGTRAP with nought
at BKPT and at the UDF a compiler makes of `__builtin_trap`; si_addr the
instruction, as an iPhone 5 said of each. The exception state is nought
but BKPT's fault status, a debug event (2): of the others the device's is
what the thread's last abort left, which nothing here keeps. An
instruction the A6 runs and the interpreter does not raises nothing: it
is the stop it was. The context carries the register file, the CPSR (the
flags, Q, GE, user mode and the T bit) and the floating point's registers
and FPSCR; a handler that returns to the sigreturn trap is resumed from
it -- its pc, registers, flags and floating-point registers, FPSCR apart --
and one that returns without moving the pc is refused, as the same signal
again would be. `check_guest_signals` holds the fields;
`check_an_instruction_the_processor_refuses_goes_to_the_guests_handler`
the delivery of each.

A fault inside a handler is handed to nobody, as on a device, where the
signal is blocked while its handler runs and a fault of a blocked signal is
where the process stops: the call stops on it. Any signal inside a handler,
not only the one being handled -- a thread has one siginfo and one context
here, and sa_mask and SA_NODEFER are not read. What says a handler is
running is a mark of the host thread's (`in_signal_handler_`), as a
device's signal mask is the thread's, and it comes off at the sigreturn
trap, at a longjmp, and where the call into the guest the handler was
entered in ends, however it ends (`SignalHandlerMark`, in `makeGuestCall`):
a handler that raises its signal again, raises an exception nothing in the
guest catches, or faults itself ends that call, and the next fault on the
thread goes to the handler again; on a guest thread's own host thread it
ends the thread. A handler left by an exception the guest does catch is
still running until its call ends, where a device would keep the signal
blocked on that thread until something unblocked it. A raise of the
signal inside its handler ends the call at the raise, and the session goes
on, as after abort(); a device holds the raised signal until the handler
returns and then delivers it, which is the process's end where a reporter
has put SIG_DFL back first. The mark,
the siginfo and the context are the session's (put down at a session's
first call on the thread, by `serial()`): the main thread is every
session's, and a mark one session left there used to refuse the next
session's faults.
`check_a_signal_handler_ends_with_its_call_and_its_session` holds this
(`m32run IMAGE --sigleave`).

`check_the_machine_answers_as_an_iphone_5` holds all of it to the device:
`m32run --device-facts` asks what tools/devprobe's cases ask, call for call
through the traps, first as iPhone5,2 on 9.0.2 -- every answer has to be the
device's own line (`tests/data/devprobe-iphone5-ios9.0.2-os.jsonl`) field for
field -- and then as a guest is told by default, where the names and the
version's values follow and nothing else moves.

### The network interfaces

A guest is told of an iPhone 5's network interfaces, whatever the host has
(`core/include/ios32/guest_network.h`): the nine an iPhone 5 on iOS 9.0.2
answered tools/devprobe's `cases/net_ifname.m` with, in a build linked
against SDK 9.0 and in one linked against 4.3 alike
(`tests/data/device_net_iphone5_ios9.txt`).

| number | name | sdl_type / ifi_type | address | ifi_hdrlen | MTU | flags at rest |
|---|---|---|---|---|---|---|
| 1 | lo0 | 24 (IFT_LOOP) | none | 4 | 16384 | 0x8049 UP LOOPBACK RUNNING MULTICAST |
| 2-5 | pdp_ip0-pdp_ip3 | 255 (IFT_CELLULAR) | none | 0 | 1500 | 0x8010 POINTOPOINT MULTICAST |
| 6 | ap1 | 6 (IFT_ETHER) | 6 bytes | 14 | 1500 | 0x8802 BROADCAST SIMPLEX MULTICAST |
| 7 | en0 | 6 | 6 bytes | 14 | 1500 | 0x8863 UP BROADCAST SMART RUNNING SIMPLEX MULTICAST |
| 8 | en1 | 6 | 6 bytes | 14 | 1500 | 0x8822 BROADCAST SMART SIMPLEX MULTICAST |
| 9 | awdl0 | 6 | 6 bytes | 14 | 1484 | 0x8843 UP BROADCAST RUNNING SIMPLEX MULTICAST |

- **Names and numbers are the table's on every host** -- a Mac, an iOS
  device, the simulator, x86Sim -- and nothing is asked of the host's:
  if_nametoindex, if_indextoname and if_nameindex answer from it. A name the
  device has not, the empty one among them, is 0 and ENXIO; a number it has
  not (0, 10 and on) is NULL and ENXIO, the buffer untouched; a name is
  written with zeros to IF_NAMESIZE. The host's answered before: en0 was 11
  on a Mac and 0 on x86Sim's Linux, which has none -- the number the
  advertising and analytics components that make an identifier of the
  Wi-Fi address ask first, giving up with nil.
- **Each link entry is the table's**: getifaddrs's AF_LINK, the route table's
  RTM_IFINFO (CTL_NET, AF_ROUTE, 0, AF_LINK, NET_RT_IFLIST) and SIOCGIFCONF's
  record are a sockaddr_dl of twenty bytes (never shorter, and the whole
  name: a name of seven letters was cut to six) with the interface's own
  number and type, and getifaddrs's ifa_data an if_data with its type,
  address and header lengths and MTU, its counters zero. The route table is
  one 132-byte message for the number asked, one for each of the nine for 0,
  and none, successfully, for a number the device has not.
- **The hardware address is 02:00:00:00:00:00**, which every iOS since 7
  gives an app. The device answered its own to its own process, which is
  not the host's to hand on.
- **A socket asked of one interface** by `ioctl` -- SIOCGIFADDR, -DSTADDR,
  -BRDADDR, -NETMASK, -FLAGS, -METRIC, -MTU, -PHYS, each with the name in a
  struct ifreq -- is answered out of the same list (`tellOfOne`), as the device
  answered `cases/net_ifreq.m`. An interface that carries no address is
  EADDRNOTAVAIL, the far end of one that is not point to point EINVAL, a name
  the device has not ENXIO, an address asked of an IPv6 socket EOPNOTSUPP, and
  a mask's length ends at its last byte that is not zero. Any other request of
  the kind is ENOTTY, as all of these were: a game that serves a match to its
  network had no address to give.
- **What an address is, is the host's**: a guest's sockets are the host's,
  and an address it is told is one it can bind to and be found at. The
  host's loopback's IPv4 addresses are listed under lo0, an iOS device's
  pdp_ip0-3's under its own, and en0 carries the host's en0's -- or, where
  that has none, those of the first interface the host lists that is up and
  running, neither loopback nor point to point (a Mac on another network
  than its en0, x86Sim's eth0). Nothing else carries one: a VPN's tunnel or a
  virtual machine's bridge are not a phone's interfaces. Each interface
  lists its link entry and then its addresses, in the table's order, and an
  interface that carries one is up and running: its flags are the device's
  with IFF_UP and IFF_RUNNING. No IPv6 address is listed, as none was before:
  one can be made of the hardware address, and a link-local one carries the
  host's interface number.
- **A guest's number going back to the host** -- IP_BOUND_IF,
  IP_MULTICAST_IFINDEX, IPV6_BOUND_IF, IPV6_MULTICAST_IF, an ipv6_mreq's
  interface -- crosses as the number of the host interface that carries the
  guest's (or the host's of its name), and getsockopt's comes back as the
  guest's; one the host has nothing for is ENXIO (EADDRNOTAVAIL for a
  group). A scope in a sockaddr_in6, and an interface number in
  IP_PKTINFO's, IPV6_PKTINFO's or IP_RECVIF's control messages, is not
  translated.

`m32run --netnames` makes the calls of the device's case, through the traps
and the bridge, and prints each answer as the case's own line, a run that
compare.py lays beside the device's (`devprobe://?only=net.ifname`); then it
binds a socket by the guest's numbers. Three checks hold it.
`check_the_network_interfaces_answer_as_the_device_did` holds every line to
the device's record, but for what is the host's: how many IPv4 addresses
each interface carries (held to be lo0's, en0's and pdp_ip's alone), and so
getifaddrs's count of entries, each interface's flags (the device's, up and
running where it carries an address), SIOCGIFCONF's records and length; and
inet6, which is 0 where the device had addresses on lo0, en0 and awdl0.
`check_which_guest_interface_carries_a_host_address` compiles the header
beside a driver and gives it hosts made by hand -- Macs, x86Sim's Linux, an
iOS device on cellular data and on Wi-Fi -- and holds the table to the
record. `check_the_network_interfaces_are_asked_through_the_bridge_as_the_device_probe_asks`
holds that the probe asks what the case asks and that no hardware or IP
address of the host reaches a guest.

The audio session a guest is told is the device's in the same way, out of
the audio bridge's own session rather than the host's: its C API answers
once the guest's `+[AVAudioSession sharedInstance]` has answered, as after
AudioSessionInitialize (`msgsend_body_9.mm` sees the send answered, and the
`-setActive:` sends), and the current rate follows the one preferred and the
category as an iPhone 5's hardware does, through the C API and through
AVAudioSession alike (`msgsend_body_7.mm` answers `-sampleRate` and the
preferences, in both spellings, ahead of the send; a preference goes no
further than the guest's session). `m32run --audiosession` puts the steps of
tools/devprobe's `cases/fw_audiosession.m` to that session, and
`check_avaudiosession_makes_the_session_the_c_api_answers` and
`check_the_current_rate_is_the_one_ios_9_runs_at` hold every line to the
device's (`tests/data/device_audiosession_iphone5_ios9.txt`). See
[audio.md](audio.md#what-an-iphone-5-on-ios-9-answers).

### What select and poll call ready

A guest's select is the host's select and its poll the host's poll, each in
slices of 50 ms that give up the guest's turn (`waitAsking`). The two are not
one question: to select a device, a directory and a file are always ready,
and Darwin's poll has POLLNVAL for the first two. An iPhone 5 answered both
so (`cases/libc_ready.m`, `tests/data/device_libc_ready_iphone5_ios9.txt`).
select was asked of poll before, and said that /dev/urandom could not be
read: OpenSSL gathers its seed there, reads only what select calls ready, and
so could make no key in the apps that carry it. What differs is today's
kernel's: poll does not call the reading end of a pipe ready to be written
to, as the phone's did. `check_a_device_is_ready_to_select_and_not_to_poll`
holds the rest.

### printf, scanf, the numbers and the locale

The printf family is formatted on this side, by `formatGuest`
(`libc_bridge/personality_format_scan.mm`), for every door that has one: the
sprintf and printf families, their `_chk` and `_l` forms, dprintf, syslog,
err and warn, and the wide family through UTF-8. It reads a format twice:
once to say which argument each conversion, star width and star precision
takes -- in order, or at the position `%2$d` names, as FreeBSD's
`__find_arguments` counts them -- and how many guest words each is, and
once to write each conversion, the host's snprintf given the spec at the
guest's widths where the two libraries agree. Where they do not, it writes
what iOS 9's libc wrote on a device (tools/devprobe, `cases/libc_format.m`):
`%hhd` and `%hd` cut the int they were passed (300 is "44"), `%n` writes
the count at its length's width, `%s` and `%ls` of NULL are "(null)", `%p`
takes its width and flags, `%5%` and a letter that is no conversion are
that character in its field. A wide character, `%lc %C %ls %S`, is a byte of
the C locale, and one past 0xFF fails the call: -1 and EILSEQ, nothing in
the buffer but its terminator, asprintf's string NULL. scanf (`scanGuest`)
reads a float as a float rather than a double narrowed, stores `%ls`, `%lc`
and `%l[` a wchar_t a byte, and `%n` at its length's width.

strtod, strtof, strtold and atof are the host's parses with the errno they
set -- ERANGE for an overflow and for an underflow to zero or to a
subnormal -- written to the guest's; strtof is the host's strtof, and not a
double narrowed, which rounded twice. strtol, strtoul, atoi and atol stop at
the guest's 32-bit long, LONG_MAX, LONG_MIN or ULONG_MAX past it with ERANGE,
where the host's 64-bit answer cut to four bytes was the wrong number;
EINVAL for a base out of range or nothing to convert is the host's.
`-[NSString integerValue]` and `-[NSScanner scanInteger:]` stop there too: a
32-bit Foundation answered them as `-intValue` and `-scanInt:`, and a host
string or scanner is sent those (`CachedSel::kGuestNSInteger`, before the
send's method is looked up); `-[NSNumber integerValue]` cut, and is left. With FZ
in the caller's FPSCR, as every thread of the phone starts, printf writes a
subnormal double as the zero of its sign, and strtod, atof and scanf's `%lf`
read a decimal number whose value is subnormal as that zero, as libc's gdtoa
did under FZ, scaling it into place with a multiply; a hexadecimal one
("0x1p-1074"), and strtof's floats, which gdtoa builds from the bits, keep it
(see [architecture.md](architecture.md#fpscrs-mode)). Foundation's numbers
do the same: `-[NSString floatValue]` of "1.5e-45", and `-doubleValue` and
`CFStringGetDoubleValue` of "1e-310", are nought under FZ as the device's
were, which is the rule for every float, double and CGFloat a send or a
generated bridge hands back (`frameworkAnswer`; the same section).

setlocale takes "C" and "POSIX" and no other name, which is what iOS 9 did:
the device refused en_US.UTF-8, ja_JP.UTF-8, ja_JP.SJIS, fr_FR, "UTF-8",
"C.UTF-8" and every other name it was asked, with NULL and the locale left as
it was, having no locale files to load one from. Each category keeps the
name it was set by, and LC_ALL is that name where the six agree and
FreeBSD's composite where they do not ("C/C/C/POSIX/C/C"); "" is the
environment's LC_ALL, the category's variable or LANG, and "C" where none is
set, which is the guest's environment here as on the phone. nl_langinfo
answers the C locale's strings (CODESET "US-ASCII", D_T_FMT
"%a %b %e %H:%M:%S %Y", "" for an item it has none for), and localeconv the
C locale's conventions, as before. `m32run --libcformat` makes each of these
calls through the bridge, and `check_libc_formats_answer_as_ios_9_did` holds
the answers to the device's lines.

A guest's time zone is the guest's (`libc_bridge/guest_time.mm`,
`ios32/guest_time_zone.h`). setenv, unsetenv and putenv keep TZ in the guest's
environment, and the process's TZ -- the launcher's, which every other thread
converts in -- is never set. While the guest names no zone it converts in the
process's own, by the host's localtime and mktime: the launch environment has
no TZ, as a device's has none, and the zone is the person's. Once it names one,
localtime, localtime_r, mktime, ctime, strftime and strptime convert in that
zone, read by an engine of this side's from the database the C library reads
(/usr/share/zoneinfo): a TZif file by name or by its path there, else a POSIX
value ("JST-9", "EST5EDT,M3.2.0,M11.1.0", "<+09>-9"), else UTC, which is how an
iPhone 5 read "bogus/zone". The guest's TZ is looked at on every call, as
libc's localtime looks at it, and tzset reads it again; tzname, timezone and
daylight, where the guest imports them, are written whenever it changes. A
struct tm written has all eleven fields: tm_gmtoff, and tm_zone pointing at
the zone's abbreviation, put in guest memory once a session as libc's point
into its own zone; gmtime's is "UTC". mktime and timegm write the tm back
normalised -- a 13th month, a day 0, a 61st second carried, tm_wday, tm_yday,
tm_isdst, the offset and the name filled -- and answer -1 for an instant a
32-bit time_t does not hold. strftime writes %Z, %z, %s and %+ from the
guest's tm and zone as FreeBSD's did (%z from tm_gmtoff, %s by the guest's
mktime), the host's own answering in the process's zone whatever the tm says,
and leaves in the buffer what fitted when it runs out of room. strptime writes
only the fields its format names, as the device's did -- tm_wday and tm_yday
stay as they were after a date -- and converts a time read with %s, %z or a
%Z of GMT to local time in the guest's zone; another %Z is matched against the
guest's tzname. `m32run --device-time` asks the device's questions and
`check_the_time_conversions_answer_as_the_device_did` holds every answer to
the device's line (tests/data/device_time_iphone5_ios9.txt: strftime,
strptime, tzname, localtime, mktime, gmtime and timegm, 92 lines).

At the edges the engine answers as the host's libc does, which
`check_the_guest_time_zone_is_read_as_this_hosts_libc_reads_it` holds it to
over every zone in the database, and an iPhone 5 on iOS 9.0.2 answered the
same where it was asked (tools/devprobe, `libc.locale.mktime`,
`libc.locale.timegm`): a zone of one fixed offset does not hold tm_isdst
against the time, a zone with transitions and no summer time answers -1 to a
tm_isdst of 1, a wall time the clocks skipped asked with tm_isdst -1 is
standard time, and one they read twice is whichever the search halving
time_t's range meets first -- over a 32-bit time_t for the guest. One name is
the device's and not the host's: tzcode's WILDABBR, the name of a kind of time
a zone never has -- tzname[1] of "GMT" or "JST-9", both names of TZ="" --
which iOS 9's libc spells "WILDABBR" (`libc.locale.tzname`) and the Mac's
"   ". The guest is given "WILDABBR" wherever it would meet one: tzname after
tzset, in a zone it named (the engine's `wildAbbr`) and in the process's own,
where the host's "   " is said as the device's (`guestAbbr`); strftime's %Z of
a tm with no tm_zone, which reads tzname; and strptime's %Z, which matches the
name it reads against tzname as the guest's did. What is not the device's: the
database is this host's and not iOS 9's of 2015, leap seconds (the "right/"
zones) are not counted, and a path outside the zoneinfo directory (or a name
that climbs out of it with "..") is not read, where libc would have read any
TZif file the guest named.

The guest's heap is libSystem's malloc as 32-bit iOS 9's answered it, held to
an iPhone 5's answers (`tools/devprobe/cases/libc_malloc.m`,
`check_the_heap_answers_as_the_device_did`). `GuestHeap`
(`libc_bridge/heap_mmap.mm`) rounds a request as the device's zones did -- to
sixteen bytes up to 496, to 512 up to 15 KB, to pages past that -- and puts a
block where they would have: a tiny one on sixteen bytes, a small one on 512, a
large one on a page, with nothing in front of it, its size kept in a table of
the heap's own, so that blocks asked one after another lie end to end as the
device's did. malloc_good_size(0) is sixteen. realloc keeps a block that is
cut by less than half, cuts one down where it is when the new size is half or
less and of the same class (tiny, small, large), and moves one cut to half or
less into another class; it grows a block in place where the space is there,
whatever its class. posix_memalign, memalign, valloc and the zone's
memalign and valloc make a block of their own, of the size and alignment
szone_memalign chose (`GuestHeap::memalignBlock`), which malloc_size knows and
free takes back. The default zone is named "DefaultMallocZone".

A block freed is handed back to the guest that freed it when it asks for its
size at once, as the device's malloc did at every size (`GuestHeap::again`,
`libc.malloc.again`, `check_a_block_just_freed_is_handed_back`): the one freed
last before the ones before it, and the one freed first among blocks of 496
bytes and those past 15 KB. A guest that frees an object, makes another in its
place and goes on using the first one's address was right there. At once means
with nothing called in between but the C library and what makes nothing, up to eight
blocks back and by malloc, calloc, operator new and the zone's own; realloc neither
gives nor takes. What makes nothing is a method of the guest's own, a send that answers
no object the guest had not seen, a retain or a release, and OpenGL's functions but for
those that make a name, a picture or a buffer (`libc.malloc.sends`: 30 to 32 times of 32
for each of twenty such calls). A guest whose method answers a list by value writes
`for (i = [a list].begin(); i != [a list].end(); ++i)`: two copies, each freed before the
next is made, which end where they began only while they lie in one place.
What is not the device's is the rest: past any other call, where the device's
frameworks might have had the block, a block freed is held back from reuse
(`IOS32_QUARANTINE`), so that what a guest writes through a pointer it has given
up lands in memory that is nobody's.

Past the last block the device had more of its heap, the frameworks' blocks
among the app's, and here the heap is the guest's alone. A page of every byte
value lies at the end of a megabyte ahead, cleared and laid further on as
blocks come near it (`GuestHeap::moveUsedAhead`), so that a guest whose search
runs off its last block -- for the newline a text does not end in -- comes to
one, as it did there, and not to the end of the arena. The 64 KB after the
last block read as zeros, and so does every block handed out.

On the device a block nobody had asked for yet did not: the system's frameworks had used
and freed blocks of every tiny size before the app ran. Before main nearly every word of 32
blocks of a size held something, and once the launch had ended one in four to one in two,
with six to twelve of the 32 zeros all through (`libc.malloc.left`,
`tools/devprobe/cases/libc_malloc_left.m`). An app that reads a member it never set went one
way or the other by what was there. `IOS32_MALLOC_LEFT=1` fills such a block with what a run
of freed sixteen-byte blocks held (`mallocLeft`), to see whether that is what a run goes
wrong by; [debugging.md](debugging.md).

A file mapped shared is the file (`GuestMappings::mapFile`,
`GuestMemory::filePages`, `check_a_file_mapped_shared_is_the_file`): the host
maps its pages into the guest's window, so that a store through one mapping is
there for every other and for read(2), at once and on every thread. A host's
page is four of the guest's, and the file's place in one is the guest's too: a
mapping from the file's second page on begins at a second guest page, and what
is over at its ends is nobody's. A host page given back in parts goes when the
last of it does, with fresh memory in its place, so that nothing the guest puts
there next is written into the file; and one the guest maps something of its own
over, with MAP_FIXED, keeps what it showed and is a copy from there on. What was
opened to be read alone cannot be mapped to be written, nor made so by mprotect.
What is not the device's: a shared mapping put at an address of the guest's own
with MAP_FIXED is a copy of the file still, written back by msync, by munmap and
before the next mapping of that file; mprotect takes nobody's access to a file's
pages away; and past the end of a file a mapping faults from the next 16 KB on, not
from the next 4. A private mapping is a copy too, read in whole.

A directory is listed as the device's volume, HFSX, listed it (`hfsListing` in
`libc_bridge/heap_mmap.mm`, `check_a_directory_lists_as_the_devices_did`):
"." and ".." first, then every name decomposed as HFS+ kept it and in the
order of its UTF-16 code units, which is HFSX's catalog's -- capitals before
small letters, "10" before "9", é after every ASCII name. readdir, readdir_r,
getdirentries and scandir read the host's listing whole and hand it out so;
scandir sorts only with a comparison, as libc's did; glob reads it through
GLOB_ALTDIRFUNC streams of this side's, and fts is given the comparison. A
record's d_reclen is the one HFS wrote: 24 for the two it made up, and for
every other the name's length and 32, rounded down to eight. NSFileManager's
and NSBundle's listings are retold the same way (`inVolumeOrder`):
contentsOfDirectoryAtPath:, contentsOfDirectoryAtURL:..., subpathsAtPath:,
subpathsOfDirectoryAtPath:, and enumeratorAtPath:, whose walk is taken whole,
sorted name by name with a directory before what is in it, and handed out by
an enumerator of this side's. statfs says the data volume's I/O size, flags
and subtype as the device did, and pathconf a file's size and an extended
attribute's in 64 and 31 bits. What is not the device's: on a host volume that
does not tell names apart by case (a Mac's), two names that differ in case
alone are one file, and pathconf says so.

The files of a type in a bundle are, for a guest linked before iOS 5, those
whose name ends in the type, with or without a dot before it: up to iOS 4
CoreFoundation compared the end of the name (`_CFContentsOfDirectory` of its
published CF-476 and CF-550), and since iOS 5 it looks for the type after a
dot. A game of iPhone OS 3 asks for the type "Image.def" and has one such file
named with an underscore where the 35 others have the dot; without it a page of
its help had no picture, and an assertion of the game's own ended the step. So
NSBundle's lists (`pathsForResourcesOfType:...`, `URLsForResourcesWithExtension:...`)
and CFBundle's (`CFBundleCopyResourceURLsOfType...`) are asked once more with no
type, and what ends in it is added (`resourcesTheEraFound`,
`check_a_type_was_the_end_of_a_name`). An iPhone 5 on iOS 9 leaves the file out,
whatever the app was linked against.

## A stream may be an object of the guest's own

CoreFoundation takes any object for a stream: one that is not its own is sent
NSInputStream's or NSOutputStream's messages. An HTTP library of the era hands
`CFReadStreamCreateForStreamedHTTPRequest` its request's body in a plain
NSObject around an input stream, so as to count what is read, and forwards the
rest. So what a guest passes where a stream belongs is one if
CoreFoundation says so or if it answers `-read:maxLength:`, or
`-write:maxLength:` for a write stream; anything else is the null a refused
create left behind. `m32run --ownstream` posts such a body to a server of its
own on the loopback.

## A class is initialised before its first message

The runtime sends a class `+initialize` before the first message it receives,
its superclass's first. A guest's sends do not reach the runtime, so the
bridge does it for them (`initialiseGuestClass`), and whichever of the two is
first runs the method. It is a message found by the ordinary lookup: a class
with none of its own is sent its superclass's, as itself, which is how a
library's root class has each class below it set itself up. A message of the
guest's to a class, or to an instance of one, that finds the method running on
another thread waits until it is out, at a gate of the kind `dispatch_once`
has.

## A buffer a framework hands a guest's method is lent

A framework reads any NSString or NSData by the methods a subclass may
override, and hands them a buffer of its own to fill, on its stack most often.
A guest cannot write there. So a guest's `-getCharacters:range:`,
`-getBytes:maxLength:usedLength:encoding:options:range:remainingRange:`,
`-getCString:maxLength:encoding:`, `-getBytes:range:` and the others of
`kCallersBuffers` are given a block of the guest's heap as long as the
arguments say, or the receiver's `-length` where they do not, and what the
guest leaves in it is copied to the caller's as it returns. An `NSUInteger *`
among the arguments is a word of the guest's, widened on the way back. The
lists `-getObjects:range:` and `-getObjects:andKeys:count:` fill, the state
and items of a fast enumeration, and a stream's `-read:maxLength:` are lent
theirs the same way. Every one goes back as the call ends. `m32run
--lentbuffers` sends them to a string and a data of the guest's, and
`IOS32_STRWATCH=1` logs what each string answered.

## A context's retain and release are the guest's

A CFRunLoopTimer, a CFRunLoopObserver, a CFFileDescriptor and a
CFRunLoopSource are made with a context, and a CFReadStream or CFWriteStream,
a CFHost and a CFNetService are given a client with one (as are a net service
browser and monitor when they are made, and a proxy configuration request,
whose stand-in answers DIRECT): version, info, retain, release,
copyDescription. The callbacks are guest code, so CoreFoundation is handed a
record of the bridge's as the info, which finds the bridge and the guest's
function again. The guest's info is not a word CoreFoundation merely carries.
It calls retain on it when it makes the object or sets the client, keeps what
retain answers and hands that to every callback, takes a hold of its own
around each callout of a timer, a descriptor and a stream, and calls release
when it lets go: a timer, an observer, a descriptor, a browser and a monitor
at their invalidation (a one-shot timer has one as soon as it has fired), a
run loop source only when it is deallocated, a client when it is replaced or
taken away or the object goes, a proxy configuration request when its source
comes off its loop. That was measured on the Mac's CoreFoundation
and CFNetwork, which are the device's code.

So the guest's two are called where CoreFoundation calls them
(`core/include/ios32/guest_info_hold.h`), each entered the way the callouts of
these objects are entered, through `callGuestPointer`. None is entered while
CoreFoundation holds a lock of its own: entering the guest needs the bridge's
section, a run of guest code gives the section up until its next trap, and
CFRunLoop and CFFileDescriptor calls are made inside the section, so a guest
thread asking the object something while another thread is in such a callback
waits for it, and it for the section. Measured by trying the lock from another
thread while the callback runs, CoreFoundation takes the hold around a timer's
callout holding the run loop's lock and the timer's, and around a descriptor's
holding the descriptor's, and makes a timer's and an observer's release at
their invalidation -- a one-shot timer's too, on the run loop's thread after
the callout -- holding the object's own. So a timer, an observer and a
descriptor are given functions of the bridge's that enter nothing: they count
CoreFoundation's holds on the record, the object's own and one around each
callout, and the guest's release is entered from the main queue once the last
has gone -- after the invalidation, and after any callout in flight. The
guest's retain is entered by the bridge, the first before it asks for the
object and the hold around a callout inside the callout, once CoreFoundation
has let go of its locks; CoreFoundation's own hold, taken under its lock
before the callout, keeps an invalidation on another thread from releasing the
info before then. A source is given the guest's release itself, made at its
deallocation, and a stream's, a host's and a net service's client both, whose
calls are made outside the bridge's section anyway (see
`callOutsideTheBridge`). The first retain's answer becomes the record's info; a
client's later hold that answers another info gets a record of its own, which
its release frees, and a client with no release gets one only for another
info. A null function is not called. copyDescription is kept only to be read
back (`CFRunLoopTimerGetContext`, which answers the guest's three functions
and, once the invalidation has released it, no info, and nothing of a record
for a timer whose functions are not the record's): nothing on this side asks
these objects for their description. Without this a guest that passed
CFRetain and CFRelease and let go of its own reference had its callbacks with
an info that was gone, and one whose release frees the info leaked it.

A source's release comes only with its deallocation, and the handle table
holds an object of CoreFoundation's own class for the session. So a source made by the
guest's own CFRunLoopSourceCreate -- told by its perform, which is
`GuestRunLoopSource::performGuest` -- is one the ledger is whole for: the
Create is written down, as a CFRetain and a `-retain` are, and the table gives
its references back at the end of the turn in which the guest let go of its
last one (`ledgerIsWholeFor`, `givenBackOnceLetGo`). A loop it is still on
still holds it, its handle still names it, and its release comes when the
loop lets go. `IOS32_CF_CONTEXT_HOLD=0` gives CoreFoundation neither function
and keeps every source for the session, as before; `m32run --cfcontext`
drives every one of these objects through its trap.

## A container's callbacks are the guest's

A CFDictionary, a CFSet, a CFBag and a CFArray are made with a record of
functions -- retain, release, copyDescription, equal and, for what is hashed,
hash -- which CoreFoundation calls for the container's members. With null
callbacks the members are words the container keeps and nothing more; with the
`kCFType…` ones they are objects; and with functions of the guest's own they
are whatever the guest says: C strings compared by what they spell and looked
up with a key on the stack, structures counted by the guest.

What the host's CoreFoundation calls for each operation, in which order and
with what, is what iOS 9 called: an iPhone 5 and macOS 26 gave the same line
for each of 101 calls (`tools/devprobe/cases/fw_containers.m`,
`tests/data/device_containers_iphone5_ios9.txt`). So such a container is a
CoreFoundation container made with host functions that call the guest's
(`objc_bridge/container_callbacks.mm`), and nothing here decides when. There is
a host function for each of sixty-four sets of callbacks a session may make,
since CoreFoundation gives a retain and a release no more than the value. A
record that is the framework's by some of its functions and the guest's by
others -- `CFRetain` and an equal of its own -- holds objects, and only the
guest's functions are entered.

A member is given to the guest's functions as the guest's word. In the
container it is that word too, or the object where the word names one: members
of a toll-free bridged container are sent messages by Foundation,
`-allKeysForObject:` for one. Sends that look a member up
(`-objectForKey:`, `-member:`, `-removeObject:`) ask CoreFoundation with the
guest's word (`plainContainerSend`), and those that put one in go through the
marshalling. When the guest lets go of its last reference to such a container
the handle table gives up its own first, so that the members' releases are
made inside that `CFRelease`, as on a device, and not at the end of a turn.

The records a guest reads itself -- it may copy
`kCFTypeDictionaryKeyCallBacks` and change one function -- hold the functions
they hold on a device, each a trap the guest can call. `m32run --containers`
makes the device's calls and prints its lines.

## Finding an import's arm

Every trap comes through `ObjCBridge::dispatchBody`, and an import a C bridge
answers is sent to that bridge by `route_`, which remembers which one answered
its first call. Inside a bridge the answer is an arm of a chain -- an `if` on
the names it answers -- and three chains are long enough that where an arm
sits was what a call cost: libSystem's (`LibcBridge::call`), dispatch's own,
and OpenGL ES's (`GlesBridge::call`, three hundred arms). Each is a switch
whose cases fall through into each other, and an import enters at the case of
the first arm that could claim its name, worked out once per import at load
(`ObjCBridge::classifyImports`, and at a late trap's first call) from a table
sorted by name: `kLibcEntry` (`core/src/bridge/libc_bridge/entry_table.mm`),
`kObjCEntry` (`objc_bridge/dispatch_fast.mm`) and `kGlEntry`
(`gles_bridge/entry_table.mm`). A name a table does not list enters at 0, the
whole chain, so a table can only make a call cheaper; `IOS32_SECTIONS=0` sends
every name there.

The GL chain has a case to every arm, numbered in the order the compiler reads
them, and its table is written by `tools/gl_entries.py --write` from the
chain's own text: adding an arm is writing it and running the tool. What makes
entering past the arms in front exact is that every arm's condition is its
names and nothing else, so an arm that does not name a name is false for it;
`check_a_gl_name_enters_at_its_arm` reads the chain again, by a reading of its
own, holds the table to it, and asks `m32run --gl-entries` for every name. In
front of the chain, the EXT and APPLE spellings ES 3.0 folded into the core and
ES 1.1's fixed-point forms are answered from tables of names; those names
enter at `kEntryPrelude`, and every other name passes the tables by. And the
questions `dispatchBody` asks of every trap before any bridge -- is this one of
the five sleeps, or a Mach message -- are read off the name at load too
(`import_waits_`).

Before this a guest making 90,000 GL calls a second spent 34% of its busy
main thread in `GlesBridge::call` (`sample`, simulator), and nearly all of it
finding the arm: the out-of-line `Sym` compares, a `strlen` for each
row of the two tables, the suffix and prefix tests through
`std::string::compare` -- against 13% for the GL work itself. A call now finds
its arm with an index into the import's entry and one indirect jump.

## A font's table of characters

Before CoreText had a public call for it, an app that wanted the glyph of a
character read the font's own 'cmap' with `CGFontCopyTableForTag`, and what it
knew to read there was a format 4 subtable, the one for the characters of the
basic plane. Every font of the system had one. Hiragino and PingFang and some
more hold a format 12 one alone today. A board game that takes the first
subtable for a format 4 one without looking reads out of it, for every
character, the glyph of the character's own number, and draws other words than
it has.

A 'cmap' without a format 4 subtable for Unicode is therefore handed out with
one more, by `CGFontCopyTableForTag` and by `CTFontCopyTable`
(`cg_bridge/character_table.mm`). It is made out of the font's format 12 one
and entered as platform 0, encoding 3, where the directory's order has it:
first in the fonts an app of the time names. The other subtables stay as they
are, and so does every glyph's number, so what is read is right for the font
the glyphs are drawn with. A table that has a format 4 one, has neither, is not
in order, or would not fit in the 65,535 bytes a format 4 one can say of itself
is the font's own.

This is no answer of iOS 9's: an iPhone 5 with iOS 9.0.2 already has Hiragino
without a format 4 one (`fw_character_table` in `tools/devprobe`), so the game
would draw the same wrong words there. It is the answer of the systems such an
app was made for, and an app that looks for the format it can read loses
nothing by it.

## Two traps for one question

Every message a guest sends asks what class the receiver is, and the answer has
to be read out of the object's first word without being able to fault: an
address that satisfies every check this side can make is still not a promise.
`vm_read_overwrite` is what does that -- a mach trap, and the right instrument.

It was being called twice. `nativeClassOf` asked `isNativeObject`, which read
the isa, validated it against the registered classes and threw it away, and
then read the same word again. A sample of the host running a guest's title
screen had `vm_read_overwrite` under `nativeClassOf` as the largest single
thing on the main thread -- larger than the interpreter it is there to serve.

One read, and the sweep of every staged app says what that is worth. Guest
instructions in a thirty-second window: eleven of the apps ran 1.2 to 2.6
times as many, five of them twice as many or more. The apps that do not move
are the ones whose time is their own arithmetic rather than messages -- and
nothing regressed: the two apps whose ratio read as one were measured again
on their own and came back where they were, which is what a thirty-second
window with a network timeout in it does.

The half that is left is the receiver inside the guest's own window. A memcpy
there would need no trap, and a version of this that did one dropped the
remaining samples by a further third -- but that window is four gibibytes
reserved `PROT_NONE` with pieces made readable as the guest asks for them, so
an address inside it is not necessarily one that can be read, and "can this be
read" is the whole question. It was withdrawn. Making it safe needs a mapped
test that is O(1), and `GuestMemory::isMapped` is a linear walk of the regions.

*`isMapped` has since become a binary search over a published table of spans;
see `core/src/guest_memory.cpp`. The table, and the ones `regionEnd`,
`readable` and `isWritable` are answered from, are now kept by
`rust/crates/ios32-guest-memory`, with no lock on the reader's side as before: see
[The Rust core](architecture.md#the-rust-core).*

## GameKit's GKSession and the local network

A game of iOS 4 to 6 finds the phones near it that run the same game with
GameKit's `GKSession`: `-initWithSessionID:displayName:sessionMode:`, then
`available`, and the session advertises itself and browses for the others by
Bonjour. The guest's send goes to today's GameKit, which still has GKSession,
and the session advertises and browses as it did -- under a service type it
makes of the session ID. Read in the iOS 27.3 simulator's GameKitServices
(`-[GKSessionInternal initWithSessionID:displayName:session:sessionMode:]`) and
measured there with `dns-sd` on the Mac (2026-12-20):

- A nil or empty session ID is `[[NSBundle mainBundle] bundleIdentifier]`
  first.
- An ID of 1 to 14 UTF-8 bytes, each of them `0-9`, `a-z` or `-` (a small
  letter is asked of `_DefaultRuneLocale`'s `_CTYPE_L`, which in the C
  locale is `a-z` and no other byte), and neither the first nor the last `-`,
  is the type as it stands: `probe` is `_probe._udp.`, `a-b-c` is
  `_a-b-c._udp.`.
- Any other is `_<14 characters>._udp.`: the ID's HMAC-SHA1 under an empty
  key (`CCHmac(kCCHmacAlgSHA1, "", 0, ...)`), read five bits at a time from
  the low bits of each byte up -- a window that runs past a byte's top takes
  the rest from the next byte's bottom -- and written `0-9` and then `a-v`.
  `com.example.game-1.0` is `_dimm7ctnbf0qjc._udp.`, `Abc` is
  `_k4jk3a8gtjbcu5._udp.` and `fifteen-chars15` is `_873dun26c6ber4._udp.`:
  a capital, a `-` at either end, a space or a fifteenth byte each take the
  hash.

`ios32::gkSessionServiceType` (`core/include/ios32/bonjour_types.h`) is the
rule, and `tools/gksession_type.py SESSIONID...` is the same rule for a
person: `--plist` writes the type as the plist lists it.

**No session ID is the guest's.** GameKit's main bundle is the launcher's, so
a guest that passes nil or an empty string -- GameKit's default, which a
device answered with the app's own identifier -- would advertise and browse
under a type made of Purple Emulator's identifier, and find only another
ios32: never a phone running the app itself. The bridge's arm for
`initWithSessionID:displayName:sessionMode:` in msgSend's special cases
(`msgsend_body_2.mm`) puts the guest's bundle identifier, the
`-bundleIdentifier` of the guest's own `NSBundle`, in r2 instead, and the send
goes on as it came: the session, its peer ID and everything else the guest is
answered with are GameKit's. Only where the send reaches GameKit's own method:
a class of the guest's below GKSession with an init of its own is handed what
the guest passed, and its `[super initWithSessionID:...]` is the send that is
looked at. The display name is left as it came. The SDK's `GKSession.h` says
"If name = nil then GKSession will use the device name" (and "If sessionID =
nil then the GKSession will use the app bundle identifier"): the device's name
is not the bundle's, and is the same whichever bundle asks, so there is no
guest's value to put in its place. That has not been read in GameKitServices.

**The launcher has to list the type.** Since iOS 14 an app may use Bonjour on
the local network only for the types its Info.plist lists under
`NSBonjourServices`, and asks the person first with its
`NSLocalNetworkUsageDescription`; a type the list does not have is refused.
The simulator does not ask. A guest's Bonjour is the launcher's, so every type a guest may
use is written in `ios32/Info.plist` and `ios32/Info-JIT.plist` by hand, the
same in both. Each entry is the type alone, as NSBonjourServices spells it --
`_name._udp` or `_name._tcp`, with no dot at the end -- and nothing else: not
the app it is for, not its session ID. The entries are in the order Python's
`sorted()` puts them, none twice; to add one, find the session ID the app
passes (or its bundle identifier, where it passes none), run
`tools/gksession_type.py --plist ID`, and put the type where it sorts in both
plists, if it is one the list may have (below: a hash, not a session ID
GameKit took as it stood). The usage string's Japanese is in
`ios32/InfoPlist.xcstrings` with the others.
`check_the_launcher_may_use_the_local_network` holds both plists to that.
(A standalone app needs no list: its signature lets it use any type. See
[standalone.md](standalone.md).)

**A search for a type that is not listed begins, and finds nobody.** The
system refuses it as it is asked for (-72008 of Foundation and CFNetwork,
-65555 of DNS-SD), which no iOS a guest was written for did: a logging
library that browses for its viewer as an app starts was told no, and made
another browser at the next turn of its loop, for as long as the app ran. So
`-[NSNetServiceBrowser searchForServicesOfType:inDomain:]`,
`CFNetServiceBrowserSearchForServices` and `DNSServiceBrowse` do not put such
a search to the system. The guest is told what an iPhone 5 on iOS 9 says of a
type nobody offers (`fw_bonjour_search`): the search has begun, another of the
same browser is refused as in progress, and a stop is told at a later turn of
the run loop. The log still names the type. A service a guest offers under
such a type is still refused, and a standalone app asks the system for any.

**The list is a census of the apps.** It cannot be added to while a guest
runs, so the types in it are the ones the apps would use, read from the apps
without running them: `tools/gksession_census.py` read the apps of the corpus
on 2026-12-20. In each app's executable it looks for what says the app may
use GKSession -- the selector of `-initWithSessionID:displayName:sessionMode:`
or the peer picker, `GKPeerPickerController` -- and, where the app sends the
init, reads the session ID it passes from its code: each function is
disassembled from its start to the next, straight through, with the
constants followed through the registers (movw/movt and an add of pc, a
pc-relative ldr, ARM's `ldr rX, [pc, rY]`, adr, a load from an address
already known, a global `NSString *` read once more), and at each call made
with a reference to the init's selector in r1, r2 is a CFString of the
image, nil, or not known. The types listed are, for each app:

- the type of each session ID read, as GameKit makes it;
- and the type of its `CFBundleIdentifier`, where it passes nil or an empty
  ID (GameKit's own default, and what the bridge passes for a guest), where
  an ID was not read or no send was found, where its executable is
  encrypted or cannot be read, and where it uses the peer picker alone,
  whose session GameKit makes with no ID.

Of the 511 apps that use GKSession or the peer picker, the session ID was
read in the code of 270; the types are 339, the one the list began with among
them. The plists list 314 of them, the ones that are a hash: fourteen of 0-9
and a-v, which name nothing. The other 25 are a session ID GameKit took as it
stood (fourteen or fewer of 0-9, a-z and '-'), which read as the names of
apps, and they are not listed (decided on 2026-12-20): this repository does
not name apps, and GameKit advertises such an ID as it is, so there is no
other way to write its type. The census lists
no other API's type: it writes NSNetService, DNS-SD, CFNetService and any
`_name._tcp` or `_name._udp` it finds in the app's line, and leaves them out
of `--plist`, since what such an app asks for is as often made at run time.
`check_the_census_reads_the_session_id_from_the_code` holds the reading to
fragments of Thumb and ARM, and `check_the_census_lists_what_each_app_needs`
runs the tool on apps made of objects clang compiles for armv7.

**The list is GKSession's hashed types and the protocols' types.** Besides
the hashed GKSession types, the plists list the types of protocols a guest may
find on the local network or offer there -- `_http._tcp`, `_ipp._tcp`,
`_ssh._tcp`, `_sip._udp` and the like, 40 on 2026-12-20 -- so that an app that
browses for a printer, a file server or a peer of a protocol that is not its
own is let do so on a device. They are the ones that name a protocol among the
`_name._tcp` and `_name._udp` strings found in the executables of the corpus's
apps that use NSNetService, DNS-SD or CFNetService (2026-12-20), and they are
kept as a table, `_PROTOCOL_TYPES` in `tests/checks/local_network.py`, which
the plists are held to. What is not listed, whatever an app asks for:

- a type whose name is that of a company, a product, an app or a library --
  one an app or a library made up for a service of its own rather than a
  protocol's; the launcher's line names it when a guest asks for it;
- a GKSession type that is a session ID GameKit took as it stood, which reads
  as the name of an app.

To add a type: a hashed GKSession type (`_[0-9a-v]{14}._udp`) goes where it
sorts in both plists; a protocol's type goes in `_PROTOCOL_TYPES` and where
it sorts in both plists, written as NSBonjourServices spells a type
(`_name._tcp` or `_name._udp`, a name of 1 to 15 letters, digits and '-', no
dot at the end), and only if its name is a protocol's and does not read as a
hash; any other type is not added. A name that may be an app's as well as a
protocol's is left out until it is decided which it is, and which apps asked
for a type is not written in this repository.
`check_the_launcher_lists_the_census_types_and_the_protocol_types`
holds both plists to exactly the two: at least the 314 hashed types, the
first type among them, every type of the table and no type that is neither;
and the table's types to the way NSBonjourServices spells one, sorted, none
twice.

To make the GKSession half again:

    tools/gksession_census.py -j 4 --skip NAME -o apps.jsonl --plist CORPUS... > types.txt

and keep, of what it lists, the hashed types (`grep -E '^_[0-9a-v]{14}\._udp$'`)
while the others are left out; the protocol types are not the census's, and
stay as the table has them.

A CORPUS is an `.ipa`, an `.app` or a folder searched for both, `--skip`
passes over every folder of that name, and `-j 4` reads four apps at once.
`types.txt` is the types, one a line, as the plists spell them, in sorted()
order; put each hashed one the plists do not list where it sorts, in both,
and keep the ones they list -- a type added by hand from the launcher's line
is not in any census. `apps.jsonl` is a line for each app that uses Bonjour: its path,
bundle identifier and name, what it uses, the sends read
(`{"at", "session"}`, the session null for nil, or `{"at", "unread": true}`),
its types, and why its bundle identifier's type is one of them. It names the
apps, and is not kept in the tree.

**What the census cannot see.** A session ID made at run time -- formatted
from a version, read from a file or a server -- or kept on the stack or in an
instance variable, or passed in by a caller, is not read, and the bundle
identifier's type is listed for it, which is right only where the ID was nil;
nor is a branch followed, so a value one arm of an `if` set can reach the
other. A GKSession made in an embedded framework, or by an app not in the
corpus, is not seen at all. The peer picker's own session is made inside the
host's GameKit, not by a send of the guest's, so the bridge does not give it
the guest's identifier; which type it then uses on a device, and whether
today's GameKit still has the picker, has not been seen. For all of these the
launcher's line is the record: every GKSession a guest makes says its type,
and one the list does not have is said `NSBonjourServices does not list
_x._udp, and the system refuses it on a device: add _x._udp to
NSBonjourServices`. Put the type that line names where it sorts in both
plists, if it is one the list may have (below).

**The line.** Every GKSession a guest makes says, once each time:

    ios32: GKSession "<session ID>", mode client, browses for Bonjour type _x._udp.: NSBonjourServices lists _x._udp

or, for a type the launcher does not list, `NSBonjourServices does not list
_x._udp, and the system refuses it on a device: add _x._udp to
NSBonjourServices`. A server advertises, a client browses for and a peer does
both. Where the session ID was the guest's bundle identifier the line says so
after it: `(the guest's bundle identifier, for the nil session ID it passed)`
(or `the empty session ID`). The list is read from the launcher's own bundle
(`[[NSBundle mainBundle] objectForInfoDictionaryKey:@"NSBonjourServices"]`)
the first time it is asked for.

The other ways a guest asks Bonjour for a type say the same of a type that is
not listed, once for each entry point and type, and send on as they came:
`-[NSNetService initWithDomain:type:name:port:]` (the publishing init),
`-[NSNetServiceBrowser searchForServicesOfType:inDomain:]`,
`DNSServiceRegister` and `DNSServiceBrowse` in the libc bridge, and
`CFNetServiceRegisterWithOptions` and `CFNetServiceBrowserSearchForServices`
in CoreGraphics' -- `ios32: DNSServiceBrowse browses for Bonjour type
_x._tcp: NSBonjourServices does not list _x._tcp, ...`. Resolving says
nothing: what a device asks of a resolve has not been measured.

`m32run IMAGE --classes 0 --gksession` asks the rule of the eight IDs the
simulator was measured with, and sends the init the way a guest does, to a
class of its own below GKSession whose init writes down what it was handed
and makes no session -- a real session would go on the network; the Mac's
GameKit is loaded into m32run, and where it is not the probe makes a
`GKSession` of its own to stand above it -- and NSNetService's init and a
quiet browser's search, with `_probe._udp` read as the one type listed;
`tests/checks/local_network.py` holds what it says. None of it has been seen
on a device.

**The prompt.** The first of these calls a launcher makes puts up the
system's local network prompt, and the resign it makes is not told the guest:
see the next section.

## System prompts the guest's iOS never showed

Today's iOS asks the person before an app may do some things an app of 2010
did without asking, and the question is the system's, put up over the
launcher: the launcher resigns active while it is up and becomes active again
when it is answered. The bridge tells the guest both (observeAppLifecycle),
and a guest takes a resign for what it was on its own phone -- a call coming
in, the person going away -- and acts on it. Four kinds are wired: the local
network, Bluetooth, paste and Face ID (see "The kinds" below). The first was
the local network: since iOS 14 the first Bonjour advertisement or browse of
a listed type, or the first packet to an address on the local network, puts up the
system's local network prompt (NSLocalNetworkUsageDescription; see the section
above). On an iPhone 18 Pro on iOS 27, a guest that had just opened a room as a
GKSession server resigned 2.3 s after it made the session, took the resign for
a lost connection and closed the room -- disconnected, made the session
unavailable and let it go -- while the system was still waiting to be told it
might advertise at all; iOS 27's GameKit then left that advertisement on the
other phones until the launcher ended. The second time there is no prompt and
nothing happens: the system asks once.

So a resign that such a prompt may have made is not the guest's to hear.
`ios32::SystemPromptHold` (`core/include/ios32/system_prompt_hold.h`) is the
rule, a small machine with no Objective-C in it, so that the host's tests run
it; the bridge keeps one for the process and does what it says
(`core/src/bridge/objc_bridge/system_prompts.mm`). Each kind of prompt
(`ios32::SystemPrompt`, a bit each: `LocalNetwork`, `Bluetooth`, `Paste`,
`FaceID`) has a window, and a memory of its own (`PromptMemory`) for knowing
that it will not be asked again:

- **The window opens at a call that may put the prompt up**, and lasts 30 s
  (`kWindowSeconds`) -- ten times the 2.3 s the one case measured, which is
  the time from the guest's call to the resign. A call is *sure* where the
  system asks at the first such call (a browse or an advertisement of a type
  the launcher's NSBonjourServices lists, a packet to the local network) and
  only *may* otherwise (a GKSession made and not yet available, a resolve, a
  browser's controller not yet shown, a type the list does not have). The
  window runs from the call that opened it, or from the first sure one in it;
  later calls do not move it, or a game sending to the local network thirty
  times a second would keep it open as long as it plays.
- **A resign inside a window is held.** The guest is told nothing: not its
  delegate's `-applicationWillResignActive:`, not
  `UIApplicationWillResignActiveNotification` to its own observers, and
  `-[UIApplication applicationState]` answers it `UIApplicationStateActive`
  where UIKit would say Inactive. A second resign inside the first is held with
  it. There is no time limit: an inactive launcher with the system's prompt up
  ends with an answer (active) or with the person leaving or the screen
  locking (background), and a resign told late would close the room behind a
  prompt the person is still reading, which is the failure this is here for.
  Nothing runs out while a resign is held, and a window of another kind that
  is open then runs for a window's length from the hold's end, since the
  system puts up a prompt it has queued after the one that is up.
- **The active that ends it is dropped**, and a kind the system asks once
  remembered as answered: neither half reaches the guest, which never knew.
- **A background instead tells the held resign first** -- to the delegate,
  then to each of the guest's observers the hold kept, in the order the
  centre called them -- and then the background, which is what the guest is
  owed for the person leaving. The prompt was not answered and is not
  remembered; the next call opens another window.
- **A window that runs out with no resign in it** after a sure call is
  remembered too, for a kind the system asks once: the system did not ask
  where it asks the first time, so it had been asked before -- a phone that
  played locally before this was here. A window only calls that may ask
  opened runs out and is forgotten, and so does any window of a kind that
  is not kept.
- **Remembered** is the launcher's own defaults (the host's
  `NSUserDefaults`, not the guest's), `ios32.systemPromptsAnswered`, an array
  of kind names (`localNetwork`, `faceID`), read the first time a window
  could open. Only the kinds the system asks once are written there or read
  back (`keptSystemPrompts`). A remembered kind opens nothing again.

**The kinds.** Each is asked by the system at its own calls, and known not to
be asked again its own way:

| kind | since | asked when | memory |
|---|---|---|---|
| `LocalNetwork` | iOS 14 | the first Bonjour browse or advertisement of a listed type, the first packet to the local network | `Kept`: once, remembered |
| `Bluetooth` | iOS 13 | a `CBCentralManager` or `CBPeripheralManager` made while `+[CBManager authorization]` is NotDetermined | `System`: the bridge asks `+[CBManager authorization]` at each manager made and opens a window only while it is NotDetermined; nothing kept |
| `Paste` | iOS 16 | a read of what another app put on the general pasteboard, each time, unless the person chose Allow or Deny in Settings ("Paste from Other Apps", iOS 16.1) | `None`: may be asked at every read, so each read of another app's content opens a window; nothing kept |
| `FaceID` | iOS 11 | the first evaluation that would use Face ID | `Kept`: once, remembered |

A Bluetooth manager may also put up the power alert where Bluetooth is off
(`CBCentralManagerOptionShowPowerAlertKey`), which iOS 5 put up as well: it
comes once the system has its answer, when no window opens, and its resign is
told. Face ID's prompt is the permission, not the evaluation: the evaluation's
own dialogue -- Touch ID's sheet, Face ID's HUD -- resigns the launcher too,
and a phone of the guest's day with Touch ID resigned the app for it, so
nothing holds it once the permission is remembered, and a host with Touch ID,
which asks no permission, opens no window at all.

What this costs where no prompt comes up -- the phone that met it, which had
answered before the key existed -- is one window, once: a real resign in the
first 30 s after the guest's first such call (Control Center, a notification
pulled down, Siri) ending in an active is not told the guest, so a game goes
on behind it instead of pausing. That drop remembers the kind as a real answer
would, and one that ends in the background is told whole. After that, as after
any quiet window, every resign is told as it comes.

**What is held, and where.** Three ways the lifecycle reaches a guest:

- the delegate, which the bridge sends the four itself from its observers of
  UIKit's notifications (`observeAppLifecycle`, `tellGuestDelegate`): each
  asks `appEventToldToTheGuest` first;
- the guest's own observers, which `-addObserver:selector:name:object:` and
  `-addObserverForName:object:queue:usingBlock:` register with the host's
  notification centre as they came: the centre calls them through a
  trampoline, and `trampolineCall` asks `withholdAppEventCall` before the
  guest runs -- of a method handed the notification, of a block handed it,
  and of a method that takes nothing, matched to what its object registered
  for (the registration record keeps the selector and the name now). They
  stay registered as the guest left them, so its `-removeObserver:` still
  works; a held call keeps its observer and the notification until it is made
  again or let go;
- `-[UIApplication applicationState]`, answered in msgSend while a resign is
  held, where the send reaches UIKit's own method.

Each notification is decided once, by whichever of these asks first, and the
rest are answered from that decision: the bridge's observer is registered
before the guest's launch callback and the centre calls its observers in the
order they were registered (measured on macOS's Foundation), so it is nearly
always first; a guest observer registered before it decides itself. A
notification the guest posts itself -- a game of the era posts the resign to
pause itself -- is its own to hear, and is told: the decision is not asked
while the thread is inside the guest's own `postNotification...` send.

**Where Bluetooth's, paste's and Face ID's windows open.** Where the
framework is asked, not where the guest names a class:

- A framework class the guest is handed -- bound to an import
  (`bindClasses`), or answered to `objc_getClass`, `objc_lookUpClass`,
  `objc_getRequiredClass` or `NSClassFromString` -- goes to
  `watchClassForSystemPrompts`, which, once a process, puts a method in
  front of `CBCentralManager`'s and `CBPeripheralManager`'s `-init`,
  `-initWithDelegate:queue:` and `-initWithDelegate:queue:options:`, and of
  `LAContext`'s `-canEvaluatePolicy:error:`,
  `-evaluatePolicy:localizedReason:reply:` and
  `-evaluateAccessControl:operation:localizedReason:reply:`. Each is put on
  the class itself (`putInFront`): over the class's own method, or added
  over one it inherits, so that `NSObject`'s `-init` is not touched.
- A manager made asks `+[CBManager authorization]` (iOS 13.1, which the
  launcher's deployment target has) and opens the Bluetooth window, sure,
  only where it is NotDetermined; once the system has an answer, it says so
  once and opens nothing.
- A send to `UIPasteboard`'s general pasteboard whose selector
  `pasteboardSend` lists is told `noteGuestPasteboardSend` by msgSend, past
  every guest implementation and before the framework's method is looked
  up, behind a bit of the selector's cache (`CachedSel::kPasteboardSend`),
  so that `-string` or `-image` sent to anything else costs one bit test. A
  read -- `string`, `strings`, `URL`, `URLs`, `image`, `images`, `color`,
  `colors`, `items`, `dataForPasteboardType:`, `valueForPasteboardType:` and
  their `inItemSet:` forms -- opens the paste window, sure, where the
  pasteboard's `changeCount` is not the one the guest's own last write
  left; a write (`setString:` and its kind, `addItems:`,
  `setData:forPasteboardType:`, `setValue:forPasteboardType:`) makes what
  is there the guest's own, taken at the next read. What asks only what is
  there (`numberOfItems`, `pasteboardTypes`, `containsPasteboardTypes:`,
  `changeCount`) asks the system nothing, and nor does a named pasteboard.
- An evaluation of the biometric or the owner policy, with a reason and a
  reply, that goes on to the framework (not one `IOS32_BIOMETRY=0` answers
  here; see the next section) opens the Face ID window, sure, where the host
  may use Face ID for the launcher:
  asked of a context of this side's own, with LocalAuthentication's own
  `-canEvaluatePolicy:error:` of the biometric policy, which puts nothing
  up, then `-biometryType`. None, none enrolled, Touch ID, or the person
  having said no to Face ID for the launcher: no window, said once. An
  access control's evaluation opens one that only may ask, since what it
  asks for cannot be read back out of it.
- `GKSession` opens no Bluetooth window: it opens the local network's, and
  nothing says that today's GameKit asks about Bluetooth for it (its
  headers name Bluetooth only for the peer picker's Nearby connection).
- The keychain's biometric read (`kSecAccessControlTouchIDAny`, `UserPresence`
  and `TouchIDCurrentSet` in `kSecAttrAccessControl`) asks the system
  nothing in the launcher: the guest's keychain is a store of its own in its
  container (the `_SecItem` trap), which keeps what it can of an item and
  reads it back without asking anyone, so no Face ID prompt and no window come
  of it. A standalone app's keychain is the system's (`setGuestKeychain`,
  [standalone.md](standalone.md)), which asks as it does any app: which item is
  so protected only the system knows, so no window is opened for it either.

**Where the local network's window opens.** Every call that goes on the
local network for the guest: `-[GKSession initWithSessionID:displayName:
sessionMode:]` (may; GKSession.h puts the session on the network at
`available`) and `-setAvailable:` with YES (sure, for a listed type);
`-[NSNetService publish]`, `-publishWithOptions:`, `-resolve` and
`-resolveWithTimeout:`; `-[NSNetServiceBrowser searchForServicesOfType:inDomain:]`;
MultipeerConnectivity's `-[MCNearbyServiceAdvertiser startAdvertisingPeer]`,
`-[MCNearbyServiceBrowser startBrowsingForPeers]` and `-[MCAdvertiserAssistant
start]` (sure where `_<service type>._tcp` is listed) and
`MCBrowserViewController`'s two inits (may: it browses once shown);
`DNSServiceRegister`, `DNSServiceBrowse` and `DNSServiceResolve`;
`CFNetServiceRegisterWithOptions`, `CFNetServiceBrowserSearchForServices` and
`CFNetServiceResolveWithTimeout` (each through `noteGuestBonjourUse`); and a
socket's `connect`, `sendto` and `sendmsg` to, or `setsockopt`'s
`IP_ADD_MEMBERSHIP` or `IPV6_JOIN_GROUP` of, an address on the local network
-- private, link-local, multicast or the broadcast address, IPv4 or IPv6
(`isLocalNetworkAddress`; not the loopback). Once a kind is remembered, or a
sure call has been made in its open window, a call costs two loads and no
lock: a socket's every packet asks.

**The lines.** Each window, hold and end says what it did:

    ios32: DNSServiceBrowse may put up the system's local network prompt, which the guest's iOS never showed: for 30 s from here a resign of the launcher is taken for it, and not told the guest unless the launcher goes to the background
    ios32: the guest is not told applicationWillResignActive:: the launcher resigned active 2.3 s after DNSServiceBrowse, which is taken for the system's local network prompt, a prompt the guest's iOS never showed
    ios32: the guest is not told applicationDidBecomeActive: either: the system's local network prompt was answered after 4.1 s, and is remembered (3 calls of the guest's observers held with the resign let go)
    ios32: the launcher went to the background 12.0 s into the system's local network prompt: the guest is told the resign it was not told, and then the background
    ios32: telling the guest applicationWillResignActive: (held 12.0 s for the system's local network prompt)
    ios32: no resign came within 30 s of the guest's last call that may put up the system's local network prompt: it is taken as answered before, and remembered; a resign is told as it comes from now on

A call that only may ask says `might put up`; a call of a remembered kind says
once a process that it `was answered before (the launcher's
ios32.systemPromptsAnswered)`; `applicationState` answered Active says so once;
and a session that ends with a resign held says what it let go.

The other kinds' lines are the same with their names -- `the system's
Bluetooth prompt`, `paste`, `Face ID` -- and say how the kind is known
after an answer: `and is remembered`, `and the system says whether it asks
again`, `and may be asked again at the next such call`. And:

    ios32: -[CBCentralManager initWithDelegate:queue:]: the system has asked about Bluetooth for the launcher before (CBManager.authorization 3), and asks nothing now: a resign is told the guest as it comes
    ios32: -[LAContext evaluatePolicy:localizedReason:reply:]: no window for the system's Face ID prompt: the host uses Touch ID or another, which asks nothing (biometry type 1, error 0)

**Not covered, and not seen.** A guest's CFNotificationCenter observer of
these names (a C function, which `trampolineCall` passes); a guest observer
whose method takes nothing and which registered before the bridge's own, which
the centre reaches before anything has decided; the peer picker's own session,
which the host's GameKit makes and makes available; a guest's write to the
pasteboard that UIKit makes for it (the edit menu's Copy in a guest's text
field), and a write of the launcher's in an earlier process, after which a
read of that content opens a window no prompt comes in. None of it has been
seen on a device: the order of UIKit's posts around the prompt, whether a
type the launcher does not list is asked about, whether a resolve or a
GKSession's init asks, whether the paste prompt resigns the launcher at all,
and whether the Face ID permission and the HUD after it are one inactive or
two, are read from documentation and inferred, not measured.

## LocalAuthentication and Face ID

`LAContext` (iOS 8) is the host's: the guest's class binds to it, which
brings LocalAuthentication into the launcher (`loadImportLibrary`), and its
sends go through the marshalled path. `-canEvaluatePolicy:error:`'s
`NSError **` is a wide cell copied back as a handle; the reply block of
`-evaluatePolicy:localizedReason:reply:` and
`-evaluateAccessControl:operation:localizedReason:reply:` (iOS 9) is the
guest's block wrapped, which LocalAuthentication calls on its private queue,
and the call reaches the guest as a framework's call on a thread of its own:
it waits two seconds for the turn (docs/threads.md) and runs the guest's
block there, off the main thread, as iOS 9 called it. `-invalidate` and
`touchIDAuthenticationAllowableReuseDuration` (iOS 9) are the host's own.
LAError's numbers are iOS 8's and 9's: `LAErrorTouchIDNotAvailable` -6,
`NotEnrolled` -7 and `Lockout` -8 are `LAErrorBiometry...` today, in
`com.apple.LocalAuthentication`.

**What the guest may use** is `guestBiometryAvailable`
(`core/include/ios32/system_prompt_hold.h`): `kGuestBiometryByDefault`, the
one place the default is said, is `true`, the host's biometry -- Face ID, or
Touch ID -- with its permission held from the guest as a kind (above).
`IOS32_BIOMETRY=0` answers as an iPhone 5, which had no Touch ID: for
`LAPolicyDeviceOwnerAuthenticationWithBiometrics`, `-canEvaluatePolicy:error:`
is NO with `LAErrorTouchIDNotAvailable` and no userInfo, and
`-evaluatePolicy:localizedReason:reply:` replies NO with the same error from
a global queue -- off the main thread, after the call has returned -- and
asks the framework nothing, so nothing is put up. An evaluation with no
reason still goes to the framework, which raises
`NSInvalidArgumentException`. `LAPolicyDeviceOwnerAuthentication` (iOS 9)
and an access control's evaluation go to the host either way: an iPhone 5
answered the owner policy with its passcode, which the host's policy offers
after its biometry, and nothing reads back what an access control asks for.
The launcher's own -- there is none -- would be answered the same, since the
methods are put in front of on the class.

**The launcher's Info.plist** carries `NSFaceIDUsageDescription` (both
`ios32/Info.plist` and `ios32/Info-JIT.plist`, Japanese in
`ios32/InfoPlist.xcstrings`). Without it, LAContext.h says only that an app
"should" supply it and that a use of Face ID the person has denied fails
with `LAErrorBiometryNotAvailable`; what iOS 27 does with an app that has
none -- a failure, the compatibility question for an app built before Face
ID, or the end of the process as for the other usage strings -- is not in
the headers, and was not looked up here.

**The device probe** asks the same of an iPhone 5 (`tools/devprobe/cases/
fw_localauth.m`): `fw.localauth.canevaluate` in every run -- the class and
what it responds to, both policies' `-canEvaluatePolicy:error:` with the
error's domain, code, description and userInfo keys, a context's iOS 9
properties, and an invalidated context -- and, each in a launch of its own,
`?only=fw.localauth.evaluate` (the same, an empty reason, the biometric
evaluation's reply, its thread and whether it came before the call
returned, and an invalidated context's evaluation) and
`?only=fw.localauth.owner`. A build that says an SDK before iOS 8's says it
has none to call. What the device's error says is what
`IOS32_BIOMETRY=0`'s is to say; it has no userInfo until that run is read.

## Stores the launcher carries no usage string for

(In a standalone app the system answers for the photos, the music, the contacts
and the calendars: see [standalone.md](standalone.md).)

Since iOS 10 an app that touches one of the system's protected stores without
the `NS...UsageDescription` naming it is not given an error: TCC ends the
process (`__TCC_CRASHING_DUE_TO_PRIVACY_VIOLATION__`). A guest's request is the
launcher's, so a guest that asks for the calendars takes the launcher with it;
Bluetooth did, at every launch of a guest that used it, until its string was
added (fcc791cf). The launcher carries six strings -- the camera, the
microphone, the location while in use and adding to the photo library as
build settings, Bluetooth and the local network in `ios32/Info.plist` -- and
for the rest the owner's decision (2026-12-20) is to answer rather than to
carry the string, as
the address book (`_AB...` in `cg_bridge/call_geometry_uikit_cf.mm`, which
tells the block of an `ABAddressBookRequestAccessWithCompletion` no inside the
call, as the framework tells an app already refused),
ALAssetsLibrary and the music library already were: a string is a question put
to every person for every app this runs.

So each class below is substituted where the guest names it, by
`substitutedClassName` -- a class bind, `objc_getClass` and its kin,
`NSClassFromString`, `dlsym` of `OBJC_CLASS_$_<name>` -- and a guest that links
the framework weakly, or builds the name, is given the same stand-in; the
framework itself is never asked anything. The stand-ins are in
`core/src/bridge/objc_bridge/standins_privacy.mm`, need nothing of UIKit and
are built on every host, the harness included.

**What is answered.** What an iPhone 5 of iOS 9.0.2 whose owner said no
answered, where that is known, and otherwise what the framework's header says a
refused app is given; nothing was measured on the phone, which devprobe has
never asked about these. "The owner said yes" is not an answer this can give.

| The guest's class | Status | Asked | Read | Written |
|---|---|---|---|---|
| `PHPhotoLibrary`, `PHAsset`, `PHAssetCollection`, `PHCollectionList`, `PHCollection`, `PHFetchResult` | `PHAuthorizationStatusDenied` (2) | the same, on a serial queue of ours | an empty fetch result | `-performChanges:` fails, its block not run: `NSCocoaErrorDomain` 2047, "Photos Access not allowed (authorization status 2)" |
| `PHImageManager`, `PHCachingImageManager` | | | `PHInvalidImageRequestID`, no handler: no asset can reach them | |
| `CNContactStore` | `CNAuthorizationStatusDenied` (2) | NO and `CNErrorCodeAuthorizationDenied` (100), on our queue | nil or NO and the same error; no default container | NO and the same error |
| `EKEventStore` | `EKAuthorizationStatusDenied` (2), events and reminders | NO and no error, on our queue | no sources, no calendars, no events; reminders an empty array, later | `EKErrorNoCalendar` (1) for an event or a reminder, `EKErrorCalendarHasNoSource` (14) for a calendar, `EKErrorEventStoreNotAuthorized` (29) for a removal |
| `SFSpeechRecognizer` | `SFSpeechRecognizerAuthorizationStatusDenied` (1) | the same, on our queue | not available, no locales; a task completes at once with `kAFAssistantErrorDomain` 1700 on the recognizer's queue | |
| `INPreferences` | `INSiriAuthorizationStatusDenied` (2) | the same, on our queue | | |
| `SKCloudServiceController` | `SKCloudServiceAuthorizationStatusDenied` (1) | the same, on our queue | `SKErrorCloudServicePermissionDenied` (6) | |
| `HMHomeManager` | | | no homes; the delegate told so once, on the main queue | `HMErrorCodeHomeAccessNotAuthorized` (47), on the main queue |
| `MPMediaLibrary` (`Ios32MediaLibrary`, already there) | `MPMediaLibraryAuthorizationStatusDenied` (2) | the same, on our queue | an empty library | |

The photo library's error is the one developers reported for a refused app
from iOS 9 to 11, and speech's code the one they saw for a refusal; neither is
measured. Speech's status is 1 where the others' Denied is 2: its enumeration
has no Restricted before Denied.

**Denied from the start**, not NotDetermined until asked. The three stores
answered before already said Denied from the start and should not disagree
with the rest; it is the state an app of the era met at every launch after the
first refusal, and wrote its branch for; and NotDetermined would have to be
remembered per guest, or the guest would meet it at every launch, put up its
own explanation of the question it was about to ask -- many did -- and be
refused without the question ever being put.

**When a completion comes.** Never in the caller's frame, and on the queue the
framework's header names: the main queue, the operation queue the guest passed
(a nil one is taken for the main queue, where the phone raised), the
recognizer's `-queue` (the main queue unless the guest set another), or, where
the header says only "an arbitrary queue" or "a serial queue" -- the photo
library's, the contacts', the calendars' request, speech's and Siri's
authorization, the pedometer's query, Apple Music -- one serial queue of ours
(`ios32RefusalQueue`), never the main one. A guest that touched its interface
from there without going to the main queue meets the off-main path it met on
the phone.

**The motion coprocessor** is answered as absent rather than refused. iOS 9
asked nobody for the motion activity or the steps; an iPhone 5 had no M7 to
count them (the iPhone 5s brought it) and no barometer (the iPhone 6), and the
device the devprobe records are of is an iPhone5,2. So
`+[CMMotionActivityManager isActivityAvailable]`,
`+[CMStepCounter isStepCountingAvailable]`, every `+[CMPedometer is...Available]`
and `+[CMAltimeter isRelativeAltitudeAvailable]` are NO; a query is answered
with `CMErrorMotionActivityNotAvailable` (104) on the queue the guest passed,
or for `CMPedometer`, whose header says "a serial queue", on ours; a start of
updates delivers nothing. `CMMotionManager` -- the accelerometer and the
gyroscope -- needs no permission and is left to the host.

**What a framework asks the store.** A guest makes its events and calendars
with EventKit's own classes on the stand-in store --
`+[EKEvent eventWithEventStore:]`, `+[EKCalendar
calendarForEntityType:eventStore:]` -- and EventKit then asks the store things
no header names (`-_registerObject:` and `-timeZone`, on the Mac's EventKit).
The contact and event stores answer any message they have no method for as nil
would, and say the first few; with that, on the Mac, an event's title, dates,
alarms and recurrence rules all hold. The bridge asks
`-methodSignatureForSelector:` of a receiver with no method, so a guest's own
such message is answered the same way, where the phone raised: an app that ran
there never sent its store one.

**A block with no signature** is given the shape of its store's completion by
the selector (`blockSignatureFor`), as the era's other completions are:
`requestAuthorization:` is `v@?q` in every framework that has it.

**The lines.** Each question is said once a process, with the class the guest
named:

    ios32: the guest asked for the contacts (-[CNContactStore requestAccessForEntityType:completionHandler:]); Purple Emulator does not open it, and answers as a phone whose owner has said no
    ios32: the guest asked for the motion coprocessor (+[CMMotionActivityManager isActivityAvailable]); an iPhone 5 has none, and Purple Emulator answers as one
    ios32: the framework asked the stand-in EKEventStore for -_registerObject:, which it answers as nothing

**Checks.** `m32run IMAGE --classes 0 --privacy-standins`
(`core/host/m32run/probe_privacystandins.cpp`) makes the guest's sends as the
guest makes them: each class looked up the three ways, then the status, the
request with a block of guest code that writes down its arguments and asks
`_pthread_main_np` from inside, a fetch and a write. The block is a literal
laid out in a frame, as the guest's compiler lays one, which is the guest's
only while the send that hands it over is under way (`scopedBlockFor`): a
stand-in that calls it later has to copy it before it returns, as a framework
does -- `dispatch_async` and `-addOperationWithBlock:` do -- or the call never
reaches the guest. Before anything is asked
it makes a class of its own under each framework name the process does not
have, whose methods count what reaches them, and where the framework's own
class is there -- the Mac's frameworks m32run links load most of them -- makes
that class's own methods of the names it sends count instead; and where the
process has EventKit it makes an event of EventKit's own class on the stand-in
store. `tests/checks/privacy_standins.py` runs it where nothing under
`~/Library` can be written and the preferences and privacy daemons cannot be
reached (`sandbox-exec`), and holds the lines: the stand-in every way, nothing
at the decoys or the frameworks' own classes, each store's answers and each
completion's thread, and the event.

**Not covered.** HealthKit (`HKHealthStore`, iOS 8) needs an entitlement the
launcher does not have as well as a string, and raises an Objective-C
exception (NSInvalidArgumentException, naming the key) when the string is
missing rather than being ended by TCC; a
refused read there looks like an empty store, which would need its query
classes stood in too, since a query's handler is the query's and not the
store's. Left, and not seen. So are EventKitUI's editor and ContactsUI's card
when they are handed a stand-in store, which ask it what they ask and are
answered as nothing. The location always is not here because a request
without its string is ignored, not ended; Face ID's missing string is
documented to bring up the system's own question for an app made for Touch
ID; NFC, Focus, Nearby Interaction and the health records are iOS 11 and later,
which no 32-bit phone ran and a guest told it is on iOS 9 does not ask for.
