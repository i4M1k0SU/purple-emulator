// The emulator as something a host UI can start and stop, rather than
// something a main() becomes.
//
// One process runs at most one guest at a time. Stopping a guest does not
// give its memory back: UIKit objects the guest created outlive it (a display
// link that has already been scheduled, a view still in a hierarchy), and any
// of them may call in afterwards. They must find a session that declines,
// which means the session has to still be there. A relaunch therefore builds
// a fresh world beside the old one; the address space is 64-bit and the
// reservations are reservations, so the cost is bookkeeping rather than
// memory.
#pragma once

// UIKit rather than Foundation: what a host UI needs from the emulator is
// partly expressed in UIKit's own vocabulary -- the guest's windows, and which
// way up the launcher should be while it runs. Its only two includers are the
// implementation and the Swift bridging header, both of which have it anyway.
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, Ios32Engine) {
    // The block JIT under the interpreter's run, in a build that has one
    // (IOS32_JIT) and a process whose JIT is ready (+jitState). Asked for
    // where it is not, the session is interpreted and the launch says why.
    Ios32EngineJIT = 0,
    // Everything interpreted. The reference implementation: when the two
    // disagree, this one is right.
    Ios32EngineInterpreter = 1,
};

// The app's one answer of its JIT: whether this process can run a guest's
// code in it. It is made once a process, and changes at most once after
// that, from waiting to ready or failed -- a debugger attached. See
// core/host/jit_probe.h. Closed: every reader says what it does for each.
typedef NS_CLOSED_ENUM(NSInteger, Ios32JitStateKind) {
    // This build has no JIT in it.
    Ios32JitStateKindNotBuilt = 0,
    // This copy cannot run generated code however long it waits.
    Ios32JitStateKindNever = 1,
    // A device's build with the JIT, waiting for a debugger to attach.
    Ios32JitStateKindWaitingForDebugger = 2,
    // The code buffer is mapped and a block was run from it.
    Ios32JitStateKindReady = 3,
    // A debugger was there, and the buffer could still not be made or run.
    Ios32JitStateKindFailed = 4,
};

// What a waiting JIT waits for, which is what a person can do about it; of
// every other state, nothing. Closed, like the kind.
typedef NS_CLOSED_ENUM(NSInteger, Ios32JitWants) {
    // Not waiting, or a debugger is attached and the code buffer is being
    // made through it.
    Ios32JitWantsNothing = 0,
    // A debugger to attach.
    Ios32JitWantsDebugger = 1,
    // A debugger that prepares the code buffer, where TXM guards code
    // signing.
    Ios32JitWantsDebuggerToPrepare = 2,
};

@interface Ios32JitState : NSObject
@property(nonatomic, readonly) Ios32JitStateKind kind;
@property(nonatomic, readonly) Ios32JitWants waitsFor;
// In the runtime's words, for a log and not for a person: of ready, how the
// code buffer is backed; of never and failed, why; of waiting, what for.
// Empty of not built.
@property(nonatomic, readonly) NSString *runtimeWords;
@end

// Posted on the main thread, with no object, after +jitState has come to
// answer something else.
extern NSNotificationName const Ios32JitStateDidChangeNotification;

// NSLogv, for the launcher's Swift in a build with the JIT, where a line said
// while a debugger is attached is written to the log's file as well as to the
// system's log. Defined in such a build and in no other
// (core/host/log_under_debugger.h), and called from one place,
// which is compiled in such a build and in no other (ios32/JitLog.swift).
FOUNDATION_EXPORT void Ios32LogV(NSString *format, va_list arguments) NS_FORMAT_FUNCTION(1, 0);

typedef NS_ENUM(NSInteger, Ios32Renderer) {
    Ios32RendererMetal = 0,
    Ios32RendererOpenGLES = 1,
};

// Which implementation answers the guest's OpenAL calls.
//
// Unlike the renderer, neither of these is broken: OpenAL still works, and is
// the default for that reason. The choice exists because the framework has
// been deprecated since iOS 9, and the only way to know whether a replacement
// is good enough is to run the same app both ways on the same phone. See
// core/src/al_engine.mm.
typedef NS_ENUM(NSInteger, Ios32AudioBackend) {
    Ios32AudioBackendOpenAL = 0,
    Ios32AudioBackendEngine = 1,
};

// What a guest's request to vibrate becomes. See audioSetTapticFeedback.
typedef NS_ENUM(NSInteger, Ios32Haptics) {
    Ios32HapticsVibration = 0,
    Ios32HapticsTaptic = 1,
};

// Whether an app can be run, and if not, why not -- as a state rather than a
// sentence, because the sentence is the launcher's to write and because the
// next thing to be built reads this: an app that has not been lowered yet is
// where an on-device lowering hangs its button.
typedef NS_ENUM(NSInteger, Ios32AppState) {
    // Its image in images/X_app is there, current, and built from this
    // bundle's executable; the app runs.
    Ios32AppStateReady = 0,
    // A .app a person added that has no such image: none yet, one from an
    // older host, or one built from a bundle that has since been replaced.
    // This is the state buildImageFor: takes an app out of, and the only one
    // it accepts.
    Ios32AppStateNotLowered = 1,
    // Another bundle here already carries this bundle identifier. The
    // identifier is what names this guest's own directories, so two apps
    // cannot share one: this is the copy that loses, listed so that the person
    // can see it and remove it rather than wonder why one of the two never
    // appeared. Reachable from the moment somebody adds the same app twice
    // under two names, which is what happens when a second .ipa of it is tried
    // because the first one did not work.
    Ios32AppStateShadowed = 2,
};

// Why a conversion produced no image -- a reason rather than a sentence, for
// the same cause as Ios32AppState above. These are the ones a person meets
// often enough to be owed words of their own; everything else arrives as the
// builder's own line, which is written to be read.
typedef NS_ENUM(NSInteger, Ios32BuildFailure) {
    // Nothing went wrong. Never passed with `ok` NO.
    Ios32BuildFailureNone = 0,
    // No 32-bit ARM code in the file. Every .ipa built since 2017 is
    // arm64-only, so on a phone this is the usual answer and not the odd one.
    Ios32BuildFailureNotThirtyTwoBit = 1,
    // __TEXT is still ciphertext. Decrypting an App Store binary is the
    // owner's to do, and a still-encrypted one parses perfectly and lowers to
    // noise -- so it is refused here rather than met as a broken app later.
    Ios32BuildFailureEncrypted = 2,
    // Nothing in the bundle to build from: no CFBundleExecutable, and no file
    // named after the bundle either.
    Ios32BuildFailureNoExecutable = 3,
    // Everything else the builder can say no to -- a truncated file, a full
    // disk, a load command it does not understand. The detail is all there is.
    Ios32BuildFailureOther = 4,
};

// Why an .ipa yielded no app. One case per sentence the launcher has to be
// able to write, which is why there are this many: the file was chosen in
// another app entirely, so "it did not work" is the one answer that leaves a
// person with nothing to do next.
//
// These mirror ios32::UnzipStatus one for one, plus the two refusals that
// belong to the host rather than to the archive. The mapping is a switch
// rather than the substring match buildImageFor: uses, because both sides of
// it are ours: a case added to the extractor is a compiler warning here.
typedef NS_ENUM(NSInteger, Ios32InstallFailure) {
    Ios32InstallFailureNone = 0,
    // A guest is running, or another app is being converted or added. All
    // three want the whole phone, and none of them is worth interrupting.
    Ios32InstallFailureBusy = 1,
    // The file could not be opened at all: permission not granted for a
    // document elsewhere on the system, or one in iCloud that will not come
    // down. Distinct from a file that opened and turned out not to be a zip.
    Ios32InstallFailureUnreadable = 2,
    Ios32InstallFailureNotAZip = 3,
    Ios32InstallFailureCorrupt = 4,
    Ios32InstallFailureEncrypted = 5,
    // A compression method the extractor does not implement; `detail` is its
    // number.
    Ios32InstallFailureUnsupported = 6,
    // An entry that would be written outside the bundle, or a symlink. Both
    // say the archive is not the plain .ipa it claims to be.
    Ios32InstallFailureUnsafe = 7,
    // No Payload/<Name>.app: a .zip renamed, or an .ipa of something else.
    Ios32InstallFailureNoPayload = 8,
    // More than one .app under Payload/; `detail` names them.
    Ios32InstallFailureManyApps = 9,
    Ios32InstallFailureOutOfSpace = 10,
    // Everything else the file system refused, with its own words.
    Ios32InstallFailureWriteFailed = 11,
};

// How a guest stopped by itself -- which, on this side of the line, is really
// the question of how much was left standing afterwards.
typedef NS_ENUM(NSInteger, Ios32CrashKind) {
    // The guest touched memory it does not have. This is the one the emulator
    // catches whole: the fault lands in a handler that knows the address is
    // the guest's, jumps out of the run it belongs to, and leaves nothing
    // native part way through anything. The session can be taken down in the
    // launcher's own time, exactly as the back button takes it down.
    Ios32CrashKindMemoryFault = 0,
    // The process itself went down, and this is what was found on the floor
    // afterwards. A fault inside a framework -- objc_release on an object the
    // guest already destroyed, reached from a pool drain with no Purple
    // Emulator frame anywhere on the stack -- cannot be recovered from: the
    // runtime is mid mutation and holding its own locks, and jumping out of
    // it would trade a crash for a process that is quietly wrong. So it is
    // written down on the way past and reported by whoever starts next.
    Ios32CrashKindFatalSignal = 1,
    // An Objective-C exception let out of a callback into the guest. Caught at
    // the boundary the callback came through -- see trampolineEntry -- which is
    // the last frame that is this emulator's, and recovered exactly as a fault
    // is: an ordinary raise unwinds C++ frames properly, so nothing native is
    // left part way through, and the session comes down in the launcher's time.
    Ios32CrashKindException = 2,
};

// One guest that stopped by itself, for the launcher to say so.
@interface Ios32Crash : NSObject
// Both recorded at the crash rather than looked up afterwards: the app can be
// deleted, replaced or reconverted between a process dying and the next one
// starting, and the sentence is about the run that ended.
@property(nonatomic, readonly) NSString *identifier;
@property(nonatomic, readonly) NSString *title;
@property(nonatomic, readonly) Ios32CrashKind kind;
// Where it happened, in the runtime's words: the address that faulted and the
// instruction that touched it, or the signal and the function it landed in.
// Not a sentence -- it goes at the end of one the launcher writes.
@property(nonatomic, readonly) NSString *detail;
@end

// One guest app out of the Documents/apps a person puts their own into, which
// is now the only place any of them come from.
@interface Ios32AppEntry : NSObject
@property(nonatomic, readonly) NSString *identifier;
@property(nonatomic, readonly) NSString *title;
@property(nonatomic, readonly, nullable) NSString *iconFilePath;
// The app's own bundle, Documents/apps/X.app: the guest's resources and
// nothing else. Its converted image is not in it; see convertedImagePath.
@property(nonatomic, readonly) NSString *directory;
// Where the app's converted image is, Documents/images/X_app/guest.i32, whether
// or not one has been built. Derived from `directory`, as bundleFileName is.
@property(nonatomic, readonly) NSString *convertedImagePath;
// What that directory is called -- "Name.app", extension and all.
//
// The third name an app has here, and the only one that says which of the
// things in Documents/apps a row is about. The title is whatever the bundle
// calls itself and two bundles can carry one identifier -- that is what the
// shadowed state is -- so neither of those answers somebody looking at this
// list and the Files app side by side. The file name does, because the file
// system makes it unique and because it is what they typed when they copied
// the bundle in.
//
// Derived from `directory` rather than stored beside it: two fields that are
// the same fact can disagree, and this one cannot.
@property(nonatomic, readonly) NSString *bundleFileName;
// What the app calls its own version, or nil when it does not say.
//
// CFBundleShortVersionString -- the one a person is shown on the App Store and
// the one an app of this era actually filled in. CFBundleVersion is the build
// number beside it: often the same string, often "1", occasionally missing,
// and not what somebody comparing two copies of a game means.
@property(nonatomic, readonly, nullable) NSString *version;
// Which slice of the app's binary the conversion took -- "armv7", "armv7s" or
// "armv6". Read out of the image's own header, so it is nil for an app that
// has not been converted: before that there is no answer, only a rule about
// what the answer would be.
@property(nonatomic, readonly, nullable) NSString *architectureName;
@property(nonatomic, readonly) Ios32AppState state;
// Whether the app runs as an iPad on this device -- an iPad app and nothing
// else, UIDeviceFamily naming the iPad and not the phone, or a universal one on
// an iPad -- and so is told an iPad's screen and reads its bundle's device
// modifiers as an iPad does. See guestRunsAsPad. Read off the Info.plist each
// time, for the same reason bundleFileName is derived: it cannot drift from the
// bundle.
@property(nonatomic, readonly) BOOL runsAsPad;
@end

@interface Ios32Runtime : NSObject

// The state of this process's JIT, as it is now. The first call makes it --
// in a build with the JIT that maps the code buffer where it may be mapped,
// and on a device begins the wait for a debugger -- so the launcher asks as
// it starts, and not when a guest is first launched.
+ (Ios32JitState *)jitState;

// Every app the host can see, sorted by title -- all of them the person's own,
// out of Documents/apps. Cached, and the cache is dropped when that directory
// has changed since it was taken. Empty on a host nobody has added anything
// to yet, which is what a fresh install is.
+ (NSArray<Ios32AppEntry *> *)catalog;

/// Whether this process is a standalone app -- one app, beside the bundle the
/// system started, and started at once -- rather than the launcher. The catalog
/// then holds that app alone. See docs/standalone.md.
+ (BOOL)isStandalone;

/// Does off the main thread, as the host starts, what the first launch would
/// otherwise wait for. See ObjCBridge::readProtocolsAhead.
+ (void)readAhead;

/// This host's own settings, apart from any guest's: the process's standard
/// defaults in the launcher, and a domain of their own in a standalone app,
/// where the standard ones are the app's.
+ (NSUserDefaults *)hostDefaults;

// Deletes an app, bundle and all, and its images in images/X_app, and then
// whatever in images/lib no app links now. Refuses the app that is running; NO
// with `error` set.
//
// The guest's own directories are deliberately left where they are. They are
// in plain sight in Documents/data, a swipe is a poor way to be asked whether
// years of save data should go, and for a bundle shadowed by another they are
// not even this app's directories to delete.
+ (BOOL)removeApp:(Ios32AppEntry *)app error:(NSString *_Nullable *_Nullable)error;

// Turns a .app a person added into one that can be run: finds the Mach-O the
// bundle names, builds its image in images/X_app -- `guest.i32`, and one image
// per library in its Frameworks, kept in images/lib as NAME-DIGEST.i32 and
// linked from images/X_app/Frameworks -- and reports what happened.
//
// Both blocks are called on the main thread. `progress` gives the builder's
// stage -- "parsing", "disassembling", "binds", "lowering", "writing", "done"
// -- and how far through that stage it is; it is coalesced to whole percent,
// because that is all a bar can show and the builder reports far oftener.
//
// The work itself is on a background queue with an assertion held over it, so
// that leaving for the Files app mid-build does not suspend it. The image is
// written under a temporary name and moved into place at the end: a build that
// is killed part way has to leave nothing behind, or the app would list as
// runnable and fail on tap.
//
// One at a time, and never while a guest is running: the largest app staged
// needs a quarter of a gigabyte to build, which is not something to ask for on
// top of a live guest's heap. Both refusals come back through `completion`.
+ (void)buildImageFor:(Ios32AppEntry *)app
             progress:(void (^)(NSString *stage, float fraction))progress
           completion:(void (^)(BOOL ok, Ios32BuildFailure reason,
                                NSString *_Nullable detail))completion;

// Whether a conversion is in flight.
+ (BOOL)isBuildingImage;

// Unpacks the .app inside an .ipa into Documents/apps, which is where the
// catalog looks -- so what this leaves behind is an app the launcher lists on
// its next refresh, in the state a bundle copied in over USB arrives in: not
// yet converted, with the button that converts it.
//
// `url` is whatever iOS handed over -- a document opened in place somewhere
// else on the system, or a copy it made in Documents/Inbox. Both are handled
// here: the security-scoped access is taken for the length of the read, the
// read is coordinated so that a file still in iCloud is fetched rather than
// found empty, and a copy made in our own Inbox is deleted afterwards, because
// nobody asked for a second gigabyte of .ipa in a directory the Files app
// shows them.
//
// A bundle of that name already in Documents/apps is replaced, and
// `completion` says so. It is what the gesture means -- a person who picks an
// .ipa of an app they already have is replacing it, usually because the copy
// they have is broken -- and it costs them nothing that is not recoverable:
// the guest's save data is in Documents/data under its own identifier and is
// not touched, exactly as it is not touched when an app is deleted. The new
// bundle is extracted beside the old one and swapped in at the end, so a
// failure part way leaves the working copy where it was.
//
// Both blocks are called on the main thread; `progress` is coalesced to whole
// percent. The work is on a background queue under a background-task
// assertion, for the same reason the conversion is: a gigabyte of archive
// outlives the few seconds iOS gives an app that has just been left.
//
// One at a time, and never while a guest is running or a conversion is in
// flight. On success `installed` is the bundle's directory name; on failure
// `detail` is the part of the sentence only the extractor knows.
+ (void)installAppFromIpa:(NSURL *)url
                 progress:(void (^)(float fraction))progress
               completion:(void (^)(BOOL ok, Ios32InstallFailure reason,
                                    NSString *_Nullable detail,
                                    NSString *_Nullable installed,
                                    BOOL replaced))completion;

// Whether an .ipa is being unpacked.
+ (BOOL)isInstallingApp;

// Answers the camera question for `app`, then calls `start` on the main
// thread. Every launch of an app that captures goes through here first.
//
// An AR app of this era counts the cameras once, while its tracker is waking
// up, and takes the answer as the truth about the phone for the rest of the
// run. A permission request still in flight at that moment reads to it as a
// phone with no camera, and granting afterwards changes nothing, because
// nothing asks a second time. So the question has to be settled before the
// guest runs at all -- and it can only be settled out here, ahead of `launch:`
// rather than inside it: `launch:` runs the guest's initialisers and its entry
// point on the main thread, so it cannot pause on the main thread for an
// answer that the main thread has to present the dialog to collect.
//
// Nothing is blocked meanwhile. `start` runs exactly once, immediately when
// there is nothing to ask, and otherwise on the answer or on a deadline.
+ (void)settleCameraAccessFor:(Ios32AppEntry *)app then:(void (^)(void))start;

// Boots the app and hands it the run loop. Returns once the guest's delegate
// has been told the app launched -- from then on the guest lives on UIKit
// callbacks. NO with `error` set if the image could not be brought up.
//
// The last three are numbers rather than enums of named settings, because the
// runtime's business is the number and the names are the launcher's -- and
// because each of them has an environment variable on the same scale that a
// person calibrates with. Both are beaten by that variable, and both are read
// again at every launch rather than once per process:
//
//   audioMs       how much audio is kept ready ahead of the speaker, which is
//                 the same quantity as how late the sound arrives. Clamped
//                 rather than refused; see audioSetQueueDepthMs.
//   quarantineMB  how much freed guest memory is held back before it is handed
//                 out again, in whole megabytes. See setQuarantineBudget.
// `progress` is called on this thread as each stage of the boot begins, with
// the stage's own name and how far through the boot it is. It is called from
// inside the launch rather than after it because the launch is where the wait
// is: opening the image, binding the classes and registering them take 1.3 to
// 2.2 seconds on a phone, and that is the majority of what a person waits for.
// The run loop is turned over once beside each call so the bar can actually
// draw -- see the note at the call site for why that is safe here and is not
// safe inside a stage.
+ (BOOL)launch:(Ios32AppEntry *)app
        engine:(Ios32Engine)engine
      renderer:(Ios32Renderer)renderer
  audioBackend:(Ios32AudioBackend)audioBackend
       haptics:(Ios32Haptics)haptics
       audioMs:(NSInteger)audioMs
  quarantineMB:(NSInteger)quarantineMB
      progress:(nullable void (^)(NSString *stage, float fraction))progress
         error:(NSString *_Nullable *_Nullable)error;

// Stops the running guest and takes its windows off the screen.
+ (void)stop;

// Told, on the main thread, when the running guest has died on its own.
//
// The session is left exactly as a live one is, except that it now refuses
// every guest call: its objects are still there, because everything that
// reaches them -- UIKit taking the windows apart, a callback already in
// flight -- goes on reaching them for turns afterwards. What the handler is
// expected to do is what the back button does, +stop and all. There is one
// teardown deliberately, and this is not a second way into it.
//
// Called at most once per session, from inside whichever callback the guest
// died in, which is why it is worth saying that it arrives on a later turn
// than the death: tearing a window down from inside UIKit's own call into
// that window is the crash this exists to avoid.
+ (void)setCrashHandler:(nullable void (^)(Ios32Crash *crash))handler;

// The crash that took the whole process down last time, or nil.
//
// Consumed by reading -- the record is deleted -- because a person is owed
// this once. It is the only thing that can be said about the failures that
// cannot be caught: the process is already gone by the time anything is
// known, so the only place left to say it is the next launch.
+ (nullable Ios32Crash *)takeCrashFromLastRun;

+ (BOOL)isRunning;
// The app currently running, or nil.
+ (nullable Ios32AppEntry *)runningApp;

// The windows the running guest has put on screen. A guest is a whole UIKit
// app that made its own key window, so there is no view controller the host
// could push it onto -- a transition has to be applied to these directly.
+ (NSArray<UIWindow *> *)guestWindows;
/// The controllers the guest has in popovers now, which are in none of those.
+ (NSArray<UIViewController *> *)guestPopoverContents;

// Whether a presentation or a dismissal is under way in one of those windows,
// by UIKit's own account: a transition coordinator, -isBeingPresented or
// -isBeingDismissed on a window's root controller, on a controller one of its
// subviews belongs to, or on anything those have presented. A turn of the
// host made meanwhile leaves the guest's window behind.
+ (BOOL)guestModalChangeUnderWay;
// Whether a turn of the host that has waited that many milliseconds for such
// a change to end is made regardless: the bound a queued modal change of the
// guest's waits by.
+ (BOOL)hostTurnHasWaitedLongEnough:(uint64_t)waitedMs;

// Lays the running guest's visible windows out now, rather than when UIKit
// next comes to them. The launcher calls it once the launch is over and the
// windows have their place, so that a timer the guest scheduled while it
// launched cannot run before its views have had -layoutSubviews -- and then
// draws what they owe a first picture of, so that it cannot run before their
// first -drawRect: either. And then the device's orientation, for a guest that
// listens for it, which was waiting as the run loop first turned. See
// ObjCBridge::layOutGuestWindows, displayGuestWindows and
// tellTheOrientationTheLaunchAskedFor.
+ (void)layOutGuestWindows;

// Whether the guest's controllers are told of a disappearance while the
// launcher gives a guest window its root controller. See
// ObjCBridge::setQuietDisappearance.
+ (void)quietGuestDisappearance:(BOOL)on;
// The controllers whose views are in `window` are about to be moved by the
// launcher giving it a root. See ObjCBridge::controllersAreMoved.
+ (void)controllersAreMovedIn:(UIWindow*)window;
// Whether the guest has let go of this controller, which the launcher had made a
// root of and has just taken off its window for that: it is not made one again.
+ (BOOL)guestHasLetGoOf:(UIViewController*)controller;
// How early the guest put this controller's view into its window, the lowest
// first, or 0 where that is not known. See ObjCBridge::whenAControllerCame.
+ (uint64_t)whenTheGuestPutIn:(UIViewController*)controller NS_SWIFT_NAME(whenTheGuestPutIn(_:));

// Tells a controller the launcher has just given a guest window as its root
// which way up it is: the era's rotation callbacks, as a controller whose
// -view the guest asked for is sent them, and once only between the two. See
// ObjCBridge::tellControllerWhichWayUp and GuestChrome.adoptGuestRoots.
+ (void)tellAdoptedRootWhichWayUp:(UIViewController*)controller;

// Notes that `controller` is `window`'s root because the launcher made it so,
// for a window the guest gave none: the device's window had no root, and
// from iOS 6 UIKit turned nothing in it. Forgotten when the guest sets the
// window's root itself. See ios32::whoseTurnAControllersViewIs and
// GuestChrome.adoptGuestRoots.
+ (void)noteAdoptedRoot:(UIViewController*)controller inWindow:(UIWindow*)window;

// Whether the running guest has been told it is on an iPad: an iPad-only app,
// or a universal one on an iPad. See guestRunsAsPad; the launcher's own trait
// overrides read this so that what UIKit is told agrees with what the guest is.
+ (BOOL)guestIsPad;

// The screen the running guest was told it has, which is not the device's and
// need not even be the same way round: an app of this era declared one
// orientation and was simply given it. CGSizeZero when nothing is running.
+ (CGSize)guestScreenSize;

// Which way up the host should be while this app runs. An app of this era
// declared its orientation and the system simply obliged, so a landscape guest
// asks the launcher around it to turn as well -- the alternative is a game
// drawn sideways with its own chrome the right way up.
+ (UIInterfaceOrientationMask)orientationsFor:(nullable Ios32AppEntry *)app;
/// What the app's own Info.plist allows, with no preference of ours applied:
/// portrait, one landscape, or both. The two halves of +orientationsFor: taken
/// apart, so that the launcher can put its own rule between them -- which way
/// up the phone is being held.
+ (UIInterfaceOrientationMask)declaredOrientationsFor:(nullable Ios32AppEntry *)app;
/// The UIInterfaceOrientation the app's Info.plist starts it in -- its
/// UIInterfaceOrientation, or the entry of its supported array a device
/// launched it in (guestOrientationName) -- as a number, read from the file:
/// what iOS turned the status bar to before the app's first line, and so the
/// landscape its launch image was drawn for. Never the guest's own word since,
/// nor the scene's. Portrait for nil. See ios32::interfaceOrientationNamed
/// and Landscape.ofTheAppsArtwork.
+ (NSInteger)launchOrientationFor:(nullable Ios32AppEntry *)app;
/// What the running guest has said with -setStatusBarOrientation:, or 0 if it
/// has not said anything. A guest's own word wins over every rule below,
/// upside-down included: nothing else in the process knows which way its scene
/// is drawn.
+ (UIInterfaceOrientationMask)guestStatedOrientation;

/// Called when the running guest declares which way up it is drawing, which it
/// does by setting the status bar's orientation. The launcher turns to suit;
/// an app that never says anything keeps whatever its Info.plist asked for.
+ (void)setOrientationHandler:(nullable void (^)(UIInterfaceOrientationMask))handler;

/// Called after the running guest has turned itself by setting its device's
/// orientation, or by asking to be turned to it, with where it was turned: the
/// host is turned there too, and stays until the device is next turned.
+ (void)setDeviceSetHandler:(nullable void (^)(NSInteger))handler;

/// Whether a running guest is turned with the device after its launch, and
/// turned at once to the way the device is held where it starts upright and
/// names that one: NO under IOS32_ROTATE_AFTER_LAUNCH=0, where every guest is
/// held to the orientation it starts in, as before. See
/// ios32::rotatesAfterLaunch.
+ (BOOL)rotatesAfterLaunch;

/// The way the device is held as the next app is tapped: the orientation the
/// launcher's scene is in, a UIInterfaceOrientation. Said before the launch:
/// an app whose plist starts it upright and names this one too is turned to
/// it at once after its launch. See ios32::turnAtTheLaunchFor.
+ (void)setHeldOrientation:(NSInteger)orientation;

/// The orientations the running guest is turned to with the device, as a
/// mask: the one it is told now, and the others its rule allows -- its plist
/// and its controllers, asked as its UIKit asked them, by the SDK it was built
/// against. On the main thread, with the guest turn held a quarter of a second
/// for the questions; asked again when the top controller or the orientation
/// changes and every three seconds, a controller before iOS 6 each orientation
/// once. 0 when nothing is running. See ios32::orientationsTheGuestTurnsTo.
+ (UIInterfaceOrientationMask)orientationsToFollow;

/// The turn an app that starts upright is given at once after its launch, to
/// the way the device is held, where its plist names that one (see
/// ios32::turnAtTheLaunchFor): a turn like any other, its rule deciding. On
/// the main thread, from the launch's last settle; once a session.
+ (void)turnWithTheDeviceAtTheLaunch;

/// The host's scene has turned from `from` to `to` under a running guest,
/// with the device: the guest is told what its UIKit told it, in that order,
/// where its rule allows `to`, and told nothing where it does not -- what it
/// was told before stays its answer. Each turn is said in the log with its
/// reason. On the main thread. See ios32::stepsOfATurn.
+ (void)theDeviceTurnedTo:(NSInteger)to from:(NSInteger)from;

/// The device is held in `way` now, one of UIDeviceOrientation's four, whether the host's scene
/// turns for it or not. True where the guest would be turned there now and has said otherwise
/// before: what +orientationsToFollow answers is another then. On the main thread.
+ (BOOL)theDeviceIsHeldIn:(NSInteger)way;

/// Run when the guest brings up a navigation or tab bar controller of its own,
/// so the launcher can settle its bars again. The launch-time sweeps cannot
/// reach one the guest builds later; see ObjCBridge::settleGuestChrome.
+ (void)setChromeHandler:(nullable void (^)(void))handler;

/// Run on the main queue when the running guest's word about its own status
/// bar changes, with whether it shows the bar now (see
/// +guestShowsTheStatusBarNow): a -setStatusBarHidden: in any of its three
/// spellings that says otherwise than its last one, or than its Info.plist
/// where it had said none -- or, for a guest whose controllers decide its bar,
/// their answer changing when they are asked. Only while the launcher's own bar
/// follows the guest's (see +setHostBarFollowsTheGuest:); see
/// HostStatusBar.swift.
+ (void)setStatusBarHandler:(nullable void (^)(BOOL shows))handler;

/// Whether the launcher's own bar follows the running guest's: the guest is
/// the display's shape, fitted to the display, and the bar is not kept. The
/// shape alone and never the bar's state, so it cannot follow from itself.
/// Said before the boot and again whenever it changes; false at the end of a
/// session. Where it is false nothing asks the guest about its bar. See
/// ios32::setHostBarFollowsTheGuest.
+ (void)setHostBarFollowsTheGuest:(BOOL)follows;

/// Whether the running guest shows its status bar now, as its device would
/// have read it: for an app built against iOS 7 or later whose controllers
/// decide its bar, their last answer to -prefersStatusBarHidden (see
/// +askTheGuestAboutItsStatusBar); for any other, its last
/// -setStatusBarHidden:; and its Info.plist's UIStatusBarHidden where neither
/// has said anything. YES when nothing is running. See
/// ObjCBridge::guestShowsItsBarToTheHost, which this reads.
+ (BOOL)guestShowsTheStatusBarNow;

/// Puts the question to the running guest's view controllers, where they are
/// what decides its bar and the launcher's bar follows the guest's: the
/// controller UIKit would have asked, from the root of the guest's key window,
/// through what is presented over it and what a container names as the child
/// that decides. On the main thread; the turn is waited for a quarter of a
/// second, and a guest too busy to take it is asked at the next settle. The
/// status bar handler hears a changed answer. See
/// ObjCBridge::askTheControllersAboutTheBar.
+ (void)askTheGuestAboutItsStatusBar;

/// The running guest's status bar style, as a UIStatusBarStyle number: its
/// last -setStatusBarStyle:, or its Info.plist's UIStatusBarStyle. 0 when
/// nothing is running.
+ (NSInteger)guestStatusBarStyleNow;

/// Whether the running guest was built against iOS 7 or later, which is
/// whether its content went under its bar. NO when nothing is running.
+ (BOOL)guestDrawsBehindItsBars;

/// Whether a navigation bar, a toolbar or a tab bar of the running guest's is one
/// its page begins behind: the app's own word, or UIKit's of the SDK it was built
/// against. See ObjCBridge::barIsSeenThrough. Main thread only.
+ (BOOL)barIsSeenThrough:(UIView *)bar;

/// The view a guest's bar has its ground painted on, which the guest finds first among the
/// bar's subviews: nil where it has taken it out. See ObjCBridge::groundOfABar.
/// Main thread only.
+ (nullable UIView *)groundOfABar:(UIView *)bar;

/// Whether an item of a bar is a space that does not grow. Main thread only.
+ (BOOL)isAFixedSpace:(UIBarButtonItem *)item;

/// Whether an app's Info.plist hides its status bar, read before the app is
/// launched: UIStatusBarHidden in the spelling that applies to the device the
/// app is told it is, as the other keys read before a launch are. Once the
/// app runs, +guestShowsTheStatusBarNow is the answer.
+ (BOOL)guestHidesTheStatusBarFor:(nullable Ios32AppEntry *)app;

/// The same two questions before a launch: the status bar style its
/// Info.plist names, and whether its plist says it was built against iOS 7
/// or later.
+ (NSInteger)guestStatusBarStyleFor:(nullable Ios32AppEntry *)app;
+ (BOOL)guestDrawsBehindItsBarsFor:(nullable Ios32AppEntry *)app;

/// Called when the guest turns the main run loop from inside its own launch,
/// which is the moment the app is in use though `launch:` has not returned --
/// and for some it never returns: an engine of the iPhone OS 2 years runs its
/// whole game loop inside -applicationDidFinishLaunching:. Once per launch, on
/// the main thread and from inside `launch:` itself, so whatever the launcher
/// put up to say an app is starting can come down there rather than at a
/// return that may be the end of the session. See setGuestRunsInLaunchHook.
+ (void)setRunsInLaunchHandler:(nullable void (^)(void))handler;

/// Run on the main thread when the guest's windows have to be settled again
/// outside a transition: the rotation question was put to a guest too busy to
/// take it, and is put again by a settle of its own. See
/// +reconsiderGuestRotationWithTurnedFurniture:.
+ (void)setSettleHandler:(nullable void (^)(void))handler;

/// Run when the guest calls exit() with a non-zero status, which on a device
/// ends the process. The launcher stops the session; see
/// ObjCBridge::noteGuestExited for why exit(0) is left alone. Called on
/// whatever thread the guest was running on, so the handler has to get itself
/// to the main queue before touching anything of the launcher's.
+ (void)setGuestExitedHandler:(nullable void (^)(int status))handler;

/// Whether the running guest turns its own scene. Such an app is given the
/// upright screen it was written for, and its window is turned back here --
/// see GuestChrome.resting.
+ (BOOL)guestTurnsItself;

/// Whether the running guest has set the status bar to a landscape: its own
/// statement that it draws its world turned, whatever screen it was given.
+ (BOOL)guestSaidLandscape;

/// Said by the launcher as it keeps, on a view's layer, the shape the view
/// had before it was given its upright window's: from here on the bridge
/// looks at a guest's own turn of a view. See GuestChrome.turnToTheWindow.
+ (void)aViewWasShapedForItsWindow;

/// The quarter turn the launcher gave a view its window kept, -1 or 1, and
/// nought for one that has none: what the guest says of the view after that is
/// of the upright window of its day. See ios32::aViewHasATurnOfOurs.
+ (void)setTurnOfOurs:(NSInteger)quarter on:(UIView*)view;
+ (NSInteger)turnOfOursOn:(UIView*)view;

/// Runs `resize`, which makes `view` `size`, and leaves as it is what the guest
/// has given that shape inside it. See ios32::resizeKeepingWhatFits.
+ (void)resize:(UIView *)view
            to:(CGSize)size
    keepingWhatFits:(NS_NOESCAPE void (^)(void))resize NS_SWIFT_NAME(resize(_:to:keepingWhatFits:));

/// The UIInterfaceOrientation the running guest is told it is in -- its own
/// statement, then its plist's. Which landscape it is decides which way its
/// window is turned back; see GuestChrome.resting.
+ (NSInteger)guestInterfaceOrientation;
/// Whether the running guest has been turned with its device since its launch.
+ (BOOL)guestWasTurned;

/// Whether a guest that has the landscape screen has set its status bar upright,
/// in an app linked before iOS 6. That turned nothing on a device: the game stayed
/// as it was in the upright window, under what it put there. See
/// GuestTransition.isUnderAPage.
+ (BOOL)guestSaysUprightOverItsLandscape;

/// Such a guest is told `landscape`, 3 or 4, again: what it had set its bar
/// upright for has gone. Its controllers stood there all along and hear nothing.
+ (void)guestIsBackInItsLandscape:(NSInteger)landscape NS_SWIFT_NAME(guestIs(backInItsLandscape:));

/// The bounds a window of the guest's day would have given `view`, a view the
/// guest turned a quarter itself and left the upright size of `window`: the
/// window's size transposed. CGSizeZero where the view is to be left as the
/// guest made it, which is every other case; the conditions are
/// ios32::boundsOfAViewTurnedInItsWindow's. IOS32_TURNED_BOUNDS=0 answers
/// CGSizeZero for every view. See GuestChrome.passOverItsOwnTurn.
+ (CGSize)turnedBoundsOfView:(UIView*)view inWindow:(UIWindow*)window;

/// The inset a guest's navigation controller has at the top so that its page begins
/// where its bar ends, among its additionalSafeAreaInsets: whoever takes the scene's
/// inset back there leaves it (insetForABar in run_loop_chrome.mm). 0 for any other.
+ (CGFloat)insetForTheBarOf:(UIViewController*)controller NS_SWIFT_NAME(insetForTheBar(of:));

/// Stands a guest's navigation controller's toolbar at the foot of its page again, once the
/// bar has been given its look: whether the page goes on under it is the bar's `translucent`
/// (foot_bars.mm). Main thread only.
+ (void)settleTheFootOf:(UINavigationController*)controller NS_SWIFT_NAME(settleTheFoot(of:));

/// Asks again, of each of the running guest's windows, whether it is kept
/// upright and turned as a whole by the launcher, and keeps the answer on the
/// window's layer under "ios32UprightWindow", which GuestChrome.staysUpright
/// reads. YES where any answer changed. The conditions are
/// ios32::aWindowStaysUpright's; IOS32_UPRIGHT_WINDOWS=0 keeps none. On the
/// main thread. See ios32::reconsiderUprightWindow.
+ (BOOL)reconsiderUprightWindows;

/// Whether the running guest's windows lie in the upright screen though it was
/// handed the landscape one: it was linked before iOS 8, when UIKit turned
/// the views in a window and never the window. Where such a guest puts a window
/// smaller than the screen is a place in the upright one. See
/// GuestChrome.fromTheMiddleOfItsScreen.
+ (BOOL)guestWindowsLieUpright;

/// Run on the main thread when the guest has changed one of its windows so
/// that whether it is kept upright has changed, with the window, which the
/// launcher places again. See +reconsiderUprightWindows and
/// setGuestUprightWindowHook.
+ (void)setUprightWindowHandler:(nullable void (^)(UIWindow *window))handler;

/// Whether the quarter turn the guest put on `view` is one too many in
/// `window`: a view the guest gave the window's size transposed and turned
/// itself, in a window that has since been laid the long side across and is
/// that size already. The conditions are ios32::isAQuarterTurnOneTooMany's;
/// IOS32_TURN_TOO_MANY=0 answers NO for every view. See
/// GuestChrome.undoEraTurns.
+ (BOOL)turnOneTooManyOfView:(UIView*)view inWindow:(UIWindow*)window;

/// Puts each view of `window` that UIKit of the guest's day left upright where
/// it lies on the glass, once the host has turned to the other landscape. See
/// ObjCBridge::leaveUprightInItsWindow.
+ (void)settleViewsLeftUprightInWindow:(UIWindow*)window;

/// Has every film of the guest's that is in a window laid out again, by the
/// turn its window and the views between them have now. A film is laid out
/// upright on the display (see Ios32MovieHolderView in the bridge), and a
/// settle may have turned a view the film is in, or taken a turn off one.
/// Called at the end of GuestChrome.settleGuestWindows.
+ (void)layFilmsOutAgain;

/// Whether UIKit of the guest's day turned `controller`'s view to the landscape
/// its interface is in. YES for the root controller the guest set on `window`,
/// short of one that answers -shouldAutorotate with a no on iOS 6 or 7;
/// from iOS 6 for a controller another presented, and before iOS 6 for a
/// controller of no class of the guest's; and wherever the question went
/// unanswered. NO from iOS 6 for every other controller, the root the launcher
/// adopted for a window the guest gave none among them, and before iOS 6 for a
/// controller that has no -shouldAutorotateToInterfaceOrientation: or refuses
/// that landscape: UIKit left those views upright. YES throughout for a guest
/// linked from iOS 8, whose window is the landscape's own shape.
/// IOS32_TURN_OWNER=0 answers YES for every controller. See
/// GuestChrome.aTurnedControllerOwns.
+ (BOOL)controllerTurnsItsView:(UIViewController*)controller inWindow:(UIWindow*)window;

/// Puts the rotation question to the guest's own view controller, once a
/// session, and moves the app to the landscape screen if the answer says UIKit
/// would have turned its view. Nothing happens for an app that is already on
/// that screen, for one that is not being turned, or before a controller
/// exists. Called from GuestChrome.settleGuestWindows before it places
/// anything, because what it may change is what the placing reads.
///
/// `furnitureTurned` says the launcher has already put a quarter turn on a
/// view that filled the guest's window (see GuestChrome.turnWhatTheWindowKept).
+ (void)reconsiderGuestRotationWithTurnedFurniture:(BOOL)furnitureTurned;

/// Frames the running guest has finished, counted at -presentRenderbuffer:.
///
/// A running total rather than a rate, because a rate is a question about a
/// window and only the asker knows which window it means. Zero when nothing is
/// running. See ObjCBridge's presented_.
+ (uint64_t)framesPresented;

/// Whether the GPU's time is being measured, which it is only while the
/// launcher's system information is on the screen.
///
/// The Metal renderer notes how long the GPU spent on each command buffer it
/// committed -- the times Metal itself keeps -- and notes nothing while this
/// is off, where a commit pays one load to find that out. See
/// ios32/gpu_time.h.
+ (void)setGpuTimeWanted:(BOOL)on;

/// The seconds the GPU was busy with this process's command buffers since
/// the last time this was asked, two in flight at once counted once.
///
/// A sum for the asker to divide by its own window, for the reason
/// framesPresented is a total.
+ (double)takeGpuSeconds;

/// Whether there is anything for takeGpuSeconds to count: the running guest's
/// OpenGL ES is drawn through Metal. Under the framework's OpenGL ES the
/// drawing is in command buffers that are not this process's, and nothing an
/// app may ask says what they cost.
+ (BOOL)gpuTimeIsMeasured;

/// The screen size an app is told it has, when the launcher is offering it the
/// room inside the display's safe area instead of the one it was drawn for.
///
/// CGSizeZero -- the default -- leaves every app told the size its own launch
/// images claim, which is the rule iOS itself applies. Set immediately before
/// the launch it is for, with the other per-session settings.
+ (void)setExpandedScreen:(CGSize)size;
+ (CGSize)expandedScreen;

/// Whether an app that links libxml2 is answered by the host's libxml2 through
/// the bridge, instead of the launcher's own copy of the library.
///
/// YES -- the default -- leaves the copy out for an app every one of whose
/// libxml2 names the bridge answers; any other app still gets it, and the log
/// says which name decided it. NO loads it for every app that links libxml2.
/// IOS32_LIBXML2=host or =shipped in the environment overrides this, which is
/// how a crawl runs both ways without touching the setting. Set immediately
/// before the launch it is for, like the expanded screen.
+ (void)setHostLibxml2:(BOOL)host;

/// Whether a guest's StoreKit says In-App Purchases are allowed.
///
/// NO -- the default -- answers as a device with them turned off, which most
/// shops of the era hide themselves for. YES is for the apps that never asked
/// and stop when the store is not there; a purchase still fails, as one
/// through a store that cannot be reached. IOS32_PAYMENTS=1 or =0 in the
/// environment overrides this. Set immediately before the launch it is for,
/// like the expanded screen.
+ (void)setPaymentsAllowed:(BOOL)allowed;

// The log of the current session and the runs kept behind it, newest first,
// for sharing off the device. The history is what makes this worth having:
// the run that went wrong is usually not the one running now, and by the time
// a cable is found it has been pushed back several generations. See
// redirectLogToFile.
+ (NSArray<NSString *> *)logPaths;

// Where a person's apps live: `apps` inside Documents.
//
// Asked of the runtime rather than worked out twice. The launcher writes into
// this directory and the runtime lists it, so the two agreeing is not a
// nicety -- and they agreed by both spelling it out, which is an agreement
// that lasts exactly until somebody changes one of them. The whole layout is
// one scheme (`Documents/apps` for bundles, `Documents/images` -- `X_app`,
// `lib`, `mods/<id>` and `system` -- for what this host converts them and
// their libraries into, never backed up, `Documents/mods/<id>`
// for what a person puts in front of one, `Documents/data/<id>` with
// `Documents`, `Library` and `Keychain` for what a guest keeps, `tmp/<id>` for
// what it throws away), and the harder half of it is set up deep inside the
// bridge where Swift cannot reach -- so the scheme belongs on this side and is
// answered here.
+ (NSString *)userAppsRoot;

// Whether `Documents/mods/<id>` is there for this app.
+ (BOOL)hasModDirectoryFor:(Ios32AppEntry *)app;

// Makes `Documents/mods/<id>` with its `app`, `Documents`, `Library` and
// `dylib` halves, which a person asks for from the launcher's long-press menu.
// Nothing else makes it: a launch only reads what is there. NO with `error`
// set when a directory could not be made.
+ (BOOL)makeModDirectoryFor:(Ios32AppEntry *)app
                      error:(NSString *_Nullable *_Nullable)error;

// Runs the differential GL harness if IOS32_GLDIFF is set, and answers where
// the report went; nil when the variable is not set, which is every ordinary
// launch. See core/include/ios32/gl_diff.h.
//
// It lives out here beside the two verbs because it is the third thing this
// process can be asked to do, and because both backends have to be reachable
// from a running iOS app -- `make test` is a macOS harness and Metal and
// OpenGL ES are both iOS frameworks, so there is nowhere else it could run.
// Called from the launcher's onAppear, where the autolaunch sequence is
// started, and for the same reason: it is the one moment per process when the
// list is up and nothing else is happening.
+ (nullable NSString *)runGlDiffIfRequested;

@end

/// What the system hands a standalone app, which is its guest's. Called on the
/// main thread. See core/host/guest_runtime/from_outside.mm.
@interface Ios32Runtime (FromOutside)

/// A URL or a document another app opened with this one; `app` is that app's
/// identifier, where the system says. The guest is told, or is launched with it.
+ (void)openForTheGuest:(NSURL *)url from:(nullable NSString *)app NS_SWIFT_NAME(openForTheGuest(_:from:));

/// An item of the menu the app's icon has on the home screen, one of the app's own,
/// which the person chose. The guest is told, or is launched with it.
+ (void)chooseForTheGuest:(UIApplicationShortcutItem *)item NS_SWIFT_NAME(chooseForTheGuest(_:));

/// Has the guest told of the notifications it scheduled, from here on. Before the
/// launch is over, or the one that started the process is not heard of.
+ (void)hearOfNotifications;

@end

// m32run's --aldiff inside the app: the same OpenAL script, asked of iOS's own
// OpenAL and of the AVAudioEngine backend on iOS, in a simulator or on a
// phone. See core/host/guest_runtime/aldiff_in_app.mm.
@interface Ios32Runtime (AlDiff)

// Whether the app was launched with IOS32_ALDIFF set to anything but "" or
// "0". The app is then the script and nothing else: Ios32App shows a line
// saying where the answers go in place of the launcher, which is never made.
+ (BOOL)alDiffRequested;

// Starts the script on a thread of its own once the app is active, writing
// every line to Documents/aldiff.txt as it goes, and ends the process when it
// is done. Called on the main thread; a second call does nothing, and so does
// a call without IOS32_ALDIFF.
+ (void)startAlDiff;

@end

NS_ASSUME_NONNULL_END
