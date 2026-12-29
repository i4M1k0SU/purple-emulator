#!/usr/bin/env python3
"""Emit a C bridge for every SDK function whose signature is fully understood.

A C import has no runtime type information -- unlike an Objective-C method,
whose encoding says how its arguments are laid out -- so every one of them has
been hand-written, each because an app trapped on it. That does not converge:
the four staged apps between them still reach 596 imports with no bridge, and
every new app brings its own.

The signature is not missing, though. It is in the SDK headers, and clang will
hand it over. This reads three parses of the same headers:

  * iPhoneOS at arm64, which is the *host* -- the types the SDK function this
    host links against really takes;
  * iPhoneOS at armv7, which is the *guest* -- the types the app was compiled
    against, and so the widths its arguments actually occupy;
  * macOS at arm64, to say which of them the macOS harness can also call.

Nothing here classifies a type in order to marshal it. The tags it emits say
only how wide each value is on the guest's side; the host side is settled by
the host compiler from the declaration in the header, through `decltype` of the
function itself. See core/include/ios32/generated_marshal.h. A type the marshaller
cannot represent fails to compile rather than converting wrongly, and this
applies the same rules when deciding what to emit -- so the two can only
disagree by one of them being wrong, and then the build stops.

A pointer is the guest's own address wherever both sides agree what the bytes
behind it are. Where they do not -- a struct with a `long` or a pointer in it,
a `CFIndex *` -- the callee is handed a copy in this host's layout instead,
and what is emitted for it is the guest's half of that copy: each field's
offset and size as armv7 lays the struct out. See _mirror for how a struct is
read and _run_length for the one question a layout cannot answer, which is how
many of them the pointer points at.

The armv7 parse is what removes the guesswork the problem seems to demand.
Without it, `NSInteger` against `long long` and `CGFloat` against `double` have
to be told apart by a list of type names kept by hand, and a name missing from
that list is a silently mismarshalled argument. With it, both are simply read
off the guest's own declaration.

Usage:
    tools/generate_bridges.py --emit      rewrite the generated source and the list
    tools/generate_bridges.py --report    print the tallies and change nothing
    tools/generate_bridges.py --check     fail if a generated symbol is also claimed
                                     by a hand-written bridge (no clang needed)
"""

from __future__ import annotations

import argparse
import collections
import json
import re
import subprocess
import sys
import tempfile
from dataclasses import dataclass, field
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
GEN_SOURCE = ROOT / "core/src/bridge/generated_bridges.mm"
REFUSED = ROOT / "docs/generated_bridges_refused.txt"
BRIDGE_GLOB = "core/src/**/*.mm"
# The imports the interpreter's loop answers itself have their one body in the
# library, and their names in one table there (NAMES), not in any .mm.
LOOP_NAMES = ROOT / "rust/crates/ios32-interpreter/src/imports.rs"

# A bridge cut into parts is read as the one file it compiles as; see source_unit.
sys.path.insert(0, str(ROOT))
from tools.source_unit import read_unit, units  # noqa: E402

# ---------------------------------------------------------------- the headers
#
# Every framework here is one this host already links, in every one of its
# three configurations. That is not a detail: a generated call to a framework
# nobody links is a link error in a file of four thousand of them, and the
# frameworks these apps want that are *not* linked are all ones with a reason
# not to be -- see WHOLESALE below.
#
# `mac` says whether the macOS harness can call into it as well. The ones it
# cannot are still generated; they are compiled only where they exist.
@dataclass(frozen=True)
class Framework:
    name: str
    header: str
    mac: bool


# C libraries libSystem already exports, so nothing has to be linked to reach
# them and an app that never calls one pays nothing.
#
# libSystem is otherwise never read, and that is not an oversight: this
# project's C library is deliberately not the host's -- malloc comes out of the
# guest window, usleep parks a cooperative thread, the file shims keep their
# own descriptors -- so a generated bridge for one of those would not be
# coverage but a regression. What these two are is arithmetic. CommonCrypto
# hashes bytes into a context the caller owns and CommonCryptor encrypts them;
# uuid formats sixteen bytes. None of them has an opinion about the process.
#
# A whole header at a time, never a function at a time. That is the rule, and
# it is what keeps this from being a list somebody extends one crash at a time:
# a header is either arithmetic or it is not. stdlib.h and string.h are not --
# malloc, exit, getenv and strdup are in them -- so `div` and `strtok_r` stay
# hand-written even though they would be safe, because the only honest way to
# take them is to take their headers.
#
# Which functions a header declares is asked by parsing that header on its own.
# Reading it off each declaration's own location was tried and does not work:
# almost every libc prototype goes through __DARWIN_ALIAS, and a macro's
# location is where the macro was written -- so sinf, lrintf and __maskrune all
# reported as coming from cdefs.h.
@dataclass(frozen=True)
class Library:
    header: str
    mac: bool


LIBSYSTEM = (
    Library("<CommonCrypto/CommonDigest.h>", True),
    Library("<CommonCrypto/CommonHMAC.h>", True),
    Library("<CommonCrypto/CommonCryptor.h>", True),
    Library("<CommonCrypto/CommonRandom.h>", True),
    Library("<uuid/uuid.h>", True),
    Library("<math.h>", True),
    Library("<ctype.h>", True),
    Library("<compression.h>", True),
)

# What none of those may reach. A header is taken whole, so what it includes is
# taken whole too -- and this is not a hypothetical: CommonCrypto's umbrella
# pulls in a hundred and sixty-nine headers including stdlib.h, string.h and
# signal.h, and taking it put daemon, putenv, mkstemp, getrlimit and posix_openpt
# in the generated table. daemon() detaches the process. mkstemp answers a host
# descriptor the guest's file shims have never heard of.
#
# So the chain is checked rather than assumed, before anything is read: the
# generator stops with the offending header named. CommonKeyDerivation.h is the
# one left out for it, and it is left out here rather than remembered.
LIBSYSTEM_MUST_NOT_REACH = frozenset({
    "stdlib.h", "stdio.h", "unistd.h", "string.h", "strings.h", "signal.h",
    "time.h", "pthread.h", "fcntl.h", "locale.h", "setjmp.h", "dirent.h",
    "dlfcn.h", "sched.h", "errno.h", "wchar.h", "malloc.h", "sys/mman.h",
    "sys/socket.h", "sys/stat.h", "sys/time.h",
})

LIBSYSTEM_TBD = "usr/lib/libSystem.B.tbd"
# And the small libraries beside it whose headers are in LIBSYSTEM, which a
# guest links by their own install names: compression_decode_buffer is
# libcompression's, not libSystem's, and a guest can decode its data with
# it once its embedded frameworks load.
LIBSYSTEM_SIDE_TBDS = ("usr/lib/libcompression.tbd",)

# Defined for every parse here and at the top of the emitted file, which is
# what makes the two the same reading of the same headers.
#
# _REENTRANT is the whole list and math.h is the only header in either SDK that
# tests it -- checked, because a macro that changed a struct's fields would
# make this generator describe a layout the launcher does not have. What it
# gates is `lgammaf_r`, `lgamma_r` and `lgammal_r`, which libSystem exports and
# which nothing here could see: without it they were not refused for a reason,
# they were never candidates, and docs/generated_bridges_refused.txt had no entry to
# read. A guest's own libswiftCore imports lgamma_r and lgammaf_r, and it
# imports them for the same reason this now sees them -- Apple's math.h opens
# the same block for `__swift__`, so the Swift runtime is compiled against a
# math.h that has them and this was compiled against one that had not.
DEFINES = ("_REENTRANT",)

# Passed to clang wherever a header of the SDK is read or compiled below.
DEFINE_FLAGS = [f"-D{d}" for d in DEFINES]


FRAMEWORKS = (
    # Foundation drags CoreFoundation in with it, which is most of the value
    # here: CFString, CFNumber, CFURL and CFData are what a guest of this era
    # reaches for between Objective-C calls.
    Framework("Foundation", "<Foundation/Foundation.h>", True),
    Framework("CoreGraphics", "<CoreGraphics/CoreGraphics.h>", True),
    Framework("CoreVideo", "<CoreVideo/CoreVideo.h>", True),
    Framework("CoreMedia", "<CoreMedia/CoreMedia.h>", True),
    Framework("AudioToolbox", "<AudioToolbox/AudioToolbox.h>", True),
    Framework("zlib", "<zlib.h>", True),
    Framework("UIKit", "<UIKit/UIKit.h>", False),
    Framework("QuartzCore", "<QuartzCore/QuartzCore.h>", False),
    # Resolved on iOS through the frameworks above rather than by a
    # -framework flag of its own, which is why the graphics half of
    # cg_bridge.mm can already call CTFontCreateWithName. Not on macOS, where
    # that half is compiled out.
    Framework("CoreText", "<CoreText/CoreText.h>", False),
    # Linked for this, and the decision is worth stating: SecTrust, SecKey,
    # SecCertificate and SecRandom are what a guest of this era reaches for
    # when it checks a receipt or signs a score, and none of them needs an
    # entitlement or a usage string. The keychain half is not new coverage --
    # _SecItem* is answered by hand in objc_bridge.mm and the generator refuses
    # every name a hand-written bridge claims -- so what this adds is the
    # certificate and random half, which had no answer at all.
    Framework("Security", "<Security/Security.h>", True),
    # Reading and writing image files, which UIImage does not cover: a guest
    # that wants a JPEG's pixel size without decoding it, or that writes a PNG
    # of what it drew, goes through CGImageSource and CGImageDestination.
    # An app's unanswered imports can be these, and they are pure C
    # -- a source, a destination, an index and a properties dictionary -- so
    # there is nothing here for a hand-written bridge to know that the header
    # does not say.
    Framework("ImageIO", "<ImageIO/ImageIO.h>", True),
    # Uniform type identifiers: UTTypeConformsTo and the tag conversions,
    # which is how an app of this era turns a file extension into a MIME type
    # before it uploads something. Pure C over CFString, and the framework is
    # on the Mac under the same name.
    Framework("MobileCoreServices", "<MobileCoreServices/MobileCoreServices.h>",
              False),
    # vDSP, vImage, vForce and the BLAS underneath them. This is the argument
    # LIBSYSTEM makes above, and it is why the umbrella is taken whole rather
    # than the two sub-headers anybody would reach for first: every function in
    # it computes over buffers the caller owns and none of them has an opinion
    # about the process. An app may want three of them -- a conversion, say,
    # and two reflections, and nothing else -- but picking those three out is
    # exactly the one-crash-at-a-time list this generator exists to stop
    # being.
    #
    # It is by far the largest thing read here, and vImage is the part that
    # for a long time mostly did not come through: vImage_Buffer is a pointer,
    # two counts and a rowBytes, which is sixteen bytes in the guest and
    # thirty-two in this host, so it cannot be read where it lies. Five hundred
    # and thirty-six names were refused on it, each carrying `it has to be
    # copied, and nothing says how long` -- which was a thing a person could go
    # and answer, and the answer is _copied_tag below: the struct is copied
    # field by field, and it is one struct because it is a description of
    # pixels and not a run of them.
    Framework("Accelerate", "<Accelerate/Accelerate.h>", True),
    # The half of GLKit that is a symbol. Not the umbrella: GLKit.h is mostly
    # classes -- GLKView, GLKBaseEffect -- and it drags UIKit, OpenGLES and
    # ModelIO in behind them, none of which this wants to have read. GLKMath.h
    # is the maths on its own, over nothing but CoreFoundation.
    #
    # What that maths is worth is smaller than it looks, and the reason is in
    # GLKitBase.h: GLK_INLINE is `static __inline__`, so GLKMatrix4Multiply and
    # the whole GLKVector3/GLKQuaternion family have no symbol at all -- an app
    # that does not inline one emits its own private copy, the way MapKit's
    # MKCoordinateRegionMakeWithDistance is copied. An app of the era that
    # links GLKit can import not one of the sixty-three names the
    # framework's .tbd exports.
    #
    # So what this is for is the part Apple did not make inline, and of that
    # only the matrix stack marshals -- twelve calls over a CFType and floats.
    # The rest is refused for a reason worth knowing before anyone tries to
    # answer it: GLKMatrix4 and GLKVector3 are unions, sixteen floats or four
    # named ones over the same storage, and BY_VALUE below describes structs.
    # GLKQuaternionSlerp and GLKMatrix4Invert are in the refused list under
    # that, not under anything about GLKit.
    Framework("GLKit", "<GLKit/GLKMath.h>", True),
)

# Frameworks deliberately not read, and why. Each of these has a hand-written
# answer that is not the SDK's, so a generated bridge would not be an addition
# but a regression -- which is the same reason the claimed-symbol check below
# is a build failure rather than a warning.
WHOLESALE = {
    "OpenGLES": "every GL entry point is redirected to Metal; see metal_gl.mm",
    "OpenAL": "ALCdevice*/ALCcontext* are tokenised by al_bridge's own scheme",
    "CFNetwork": "refused on purpose -- a half-working download is worse than "
                 "none; see the top of cg_bridge.mm",
    "sqlite3": "opened with dlopen so an app that never uses it pays nothing; "
               "see sqliteEntry in libc_bridge.mm",
    "SystemConfiguration": "linking it would add SCDynamicStore, which is "
                           "entitled on iOS and answers NULL without it, and "
                           "SCNetworkReachability, which is hand-written. "
                           "Nothing measured reaches anything else",
    "objc/runtime.h": "libobjc is linked and the header is right there, and "
                      "this is still not a library this host forwards to. The "
                      "bridge *synthesises* the guest's classes into that "
                      "runtime -- see the class list in objc_bridge.mm -- so a "
                      "generated objc_registerClassPair would be the guest "
                      "reaching around the thing that makes it work. Whatever "
                      "of it is wanted belongs beside that bookkeeping",
    "libxml2": "answered by hand, in core/src/bridge/xml_bridge.mm: a guest "
               "reads and writes the trees at its own offsets, so what a "
               "function hands back is no token and what it is handed may have "
               "been changed since -- see docs/bridge.md, libxml2",
    "StoreKit": "an Objective-C framework: it declares no C entry point this "
                "could generate, and its classes are reached by name",
    "AddressBook": "refused on purpose rather than for a build reason. It "
                   "reads the host user's contacts, and reaching it without "
                   "NSContactsUsageDescription does not fail -- it has the "
                   "system kill the process. Adding that string would claim "
                   "contacts access for every app this runs so that the odd "
                   "game of 2009 can look for friends; a trap with a name in "
                   "the log is the better answer",
    "AddressBookUI": "an Objective-C framework -- the four contact view "
                     "controllers, reached by name -- and the one entry in "
                     "this list holding a C function a staged app imports and "
                     "nothing answers. ABCreateStringWithAddressDictionary "
                     "turns an address into a localised block of text. It "
                     "stays refused because an app reaches it with "
                     "ABPersonCreate, ABRecordSetValue and "
                     "ABRecordCopyCompositeName around it, and those three are "
                     "AddressBook's. Generating the formatter on its own would "
                     "move the trap one call along and put nothing new on "
                     "screen",
    "AssetsLibrary": "an Objective-C framework -- ALAssetsLibrary and ALAsset, "
                     "reached by name, and every one of the twenty-six names "
                     "in its .tbd is an NSString constant the data path "
                     "resolves. It is the AddressBook argument as well: "
                     "enumerating it reads the host user's photographs, which "
                     "wants NSPhotoLibraryUsageDescription, and the launcher "
                     "carries the add-only string and deliberately not that one",
    "CoreFoundation": "already read. Foundation's umbrella drags the CoreFoundation "
                      "headers in with it and Foundation's .tbd re-exports the "
                      "symbols, which is how CFStringGetLength and "
                      "CFArrayCreateMutableCopy come to be generated without "
                      "CoreFoundation appearing above",
    "CoreAudio": "already read, and there would be nothing to take anyway. On "
                 "iOS this framework ships one header, CoreAudioTypes.h, and "
                 "it declares no function at all -- AudioStreamBasicDescription, "
                 "AudioBufferList and AudioTimeStamp are types, and the only "
                 "code in it is a few inlines behind __cplusplus that take "
                 "references, which no C caller could reach either. "
                 "AudioToolbox includes that header, so those types are in the "
                 "parse already. The six "
                 "hundred names its .tbd carries are the shared cache's; no "
                 "SDK header on this platform declares one of them",
    "AVFoundation": "an Objective-C framework: its classes are reached by name "
                    "and the handful of C it declares -- "
                    "AVMakeRectWithAspectRatioInsideRect and its neighbours -- "
                    "is geometry no staged app imports. Named here rather than "
                    "left out so that the day one does, this says so",
    "MediaPlayer": "an Objective-C framework; MPMoviePlayerController and the "
                   "music player are classes, and the movie path is "
                   "hand-written where it is answered at all",
    "MessageUI": "an Objective-C framework -- MFMailComposeViewController and "
                 "its delegate, reached by name",
    "MapKit": "an Objective-C framework. The one C function of consequence, "
              "MKCoordinateRegionMakeWithDistance, is a static inline the "
              "guest's own compiler already copied into the app",
    "Accounts": "an Objective-C framework: ACAccountStore and ACAccount, "
                "reached by name. The account types it would federate to have "
                "not existed since iOS 11",
    "AdSupport": "an Objective-C framework -- ASIdentifierManager, one class "
                 "with two properties, reached by name",
    "CoreBluetooth": "an Objective-C framework: CBCentralManager and "
                     "CBPeripheral are classes, and the only C in the header "
                     "is the UUID helpers CBUUID already wraps",
    "CoreSpotlight": "an Objective-C framework -- CSSearchableItem and its "
                     "index, reached by name",
    "CoreTelephony": "an Objective-C framework: CTTelephonyNetworkInfo and "
                     "CTCarrier. Its C surface is the CTCall callbacks, which "
                     "are entitled and answer nothing without it",
    "GameKit": "an Objective-C framework, and the two view controllers it "
               "matters for are substituted at the bind site -- see "
               "Ios32GameCenterViewController",
    "SafariServices": "an Objective-C framework -- SFSafariViewController, a "
                      "class reached by name",
    "Social": "an Objective-C framework, and its compose sheet is substituted "
              "at the bind site -- see Ios32ShareViewController",
    "WatchConnectivity": "an Objective-C framework -- WCSession, and there is "
                         "no watch on the other end of it here",
    "CoreData": "an Objective-C framework: NSManagedObjectContext and the rest "
                "are classes, and nothing staged reaches it",
    "iAd": "an Objective-C framework, and a dead service besides -- ADBannerView "
           "is a class, and what it would fetch stopped answering in 2016",
    "CoreLocation": "an Objective-C framework like StoreKit -- CLLocationCoordinate2DMake "
                    "is a static inline the guest's own compiler already "
                    "copied into the app -- and it needs a usage string on the "
                    "same terms as AddressBook",
    "CoreImage": "an Objective-C framework: CIImage, CIFilter, CIContext and "
                 "CIColor are classes, and every name CORE_IMAGE_EXPORT puts "
                 "in the .tbd is an NSString constant rather than a function. "
                 "A guest that wants one of them, kCIInputImageKey say, has "
                 "the data path answer it by dlsym with nothing written down",
    "CoreMotion": "an Objective-C framework, and the one this corpus asks for "
                  "most: eight staged apps link it and six name CMMotionManager, "
                  "which the class binder dlopens the framework for. Its entire "
                  "C surface is CMErrorDomain, a string. Whatever those games "
                  "still want from it is methods on that class, not imports",
    "EventKit": "an Objective-C framework -- EKEventStore, EKEvent and the "
                "recurrence classes, reached by name. EKErrorDomain and "
                "EKEventStoreChangedNotification are all the C there is",
    "EventKitUI": "an Objective-C framework -- EKEventEditViewController and "
                  "the calendar chooser, the sheets EventKit's callers push. "
                  "Its headers declare one function, EventKitUIBundle(), which "
                  "hands back the framework's own NSBundle",
    "PassKit": "an Objective-C framework: PKPass and the payment sheet are "
               "classes, and its public C is the card-network and error "
               "constants. An app can link it and reach nothing in it at "
               "all, which is what a link left behind by a library looks like",
    "SpriteKit": "an Objective-C framework -- SKView and SKScene, reached by "
                 "name. Its .tbd does carry fifty-odd C symbols and they are "
                 "all private: the perf counters the framework times itself "
                 "with and SKGLPrintState. No public header declares one",
    "Twitter": "an Objective-C framework with no C whatever -- its .tbd "
               "exports two classes and not one function -- and answered "
               "already: TWTweetComposeViewController is substituted at the "
               "bind site for Ios32ShareViewController, the same as Social's. "
               "The comment above that class says what happened to the service "
               "behind it",
}

# Compiler-runtime symbols, which are not in any header and never will be.
# An app can reach a score of these and nothing else, so a report that did not
# name them would make the generator look like it had covered that app.
RUNTIME_NOTE = (
    "softfloat and other compiler-runtime helpers (___adddf3vfp, ___muldf3vfp, "
    "...). These are emitted by the guest's compiler, not declared by any SDK "
    "header, so no amount of reading headers will produce them. They need a "
    "hand-written table of their own."
)

# A plain `void *` is a guest address: that is what it means in libc, in zlib
# and in every framework call that takes a buffer. Two things are spelled that
# way and are not.
#
# The first is a typedef standing for a CoreFoundation object. `CFTypeRef` is
# `const void *`, and a guest holding one holds a handle, not memory. These are
# every typedef in the parsed headers that resolves to void* and names an
# object; the rest of the nineteen -- zlib's voidpf, LogicalAddress, SRefCon --
# really are addresses and are left alone.
TOKEN_TYPEDEFS = {
    "CFTypeRef", "CFPropertyListRef", "CMAttachmentBearerRef", "CMBufferRef",
    "CMClockOrTimebaseRef", "objc_objectptr_t",
}

# The second is CoreFoundation's own collections, where the `const void *` in
# CFArrayAppendValue or CFDictionarySetValue is an element -- so the rule is
# exactly backwards there. Nothing in the signature says which, so these are
# refused rather than decided: a wrong answer here is a native pointer handed
# to guest code or a token dereferenced by CoreFoundation.
VOID_IS_A_VALUE = (
    "CFArray", "CFBag", "CFBinaryHeap", "CFDictionary", "CFSet", "CFTree",
    "CFStorage", "CFNotificationCenter",
)

# And a third: a `void *` that is one value of a type another argument names
# -- a CFNumberType, a CGPDFObjectType, a paragraph style's specifier, a
# property's ID, an event's type -- or that is the address of a reference.
# The type's width is the guest's: a long, a CFIndex, an NSInteger and a
# CGFloat are four bytes there and eight here, a pointer a handle of four
# bytes there and an address of eight here, and a struct of them laid out
# otherwise. Handed the guest's own address as a buffer, the callee read
# eight bytes where the guest had put four and wrote eight where it had room
# for four: CFNumberCreate of a long 7 stored 0x3fc0000000000007, and
# CFNumberGetValue into a long's four bytes wrote the word after them. Nothing
# in the signature says which width, so each of these is named here, with what
# decides its type, and none is generated: one a hand-written bridge answers
# is answered at the guest's widths (the claim keeps it out of the table
# before this is asked), and one none answers is refused with this as its
# reason. --check holds the generated table to the list as well.
TYPED_BY_ANOTHER_ARGUMENT = {
    "CFNumberCreate": "the value is of the CFNumberType argument's type",
    "CFNumberGetValue": "the value is of the CFNumberType argument's type",
    "CFNumberFormatterCreateStringWithValue": "the value is of the CFNumberType argument's type",
    "CGPDFObjectGetValue": "the value is of the CGPDFObjectType argument's type",
    "CTParagraphStyleGetValueForSpecifier": "the value is of the specifier's type",
    "CFURLCopyResourcePropertyForKey": "the `void *` is the address of a reference",
    "AudioFileSetProperty": "the data is laid out by the property",
    "AudioFileStreamGetProperty": "the data is laid out by the property",
    "AudioFileStreamSetProperty": "the data is laid out by the property",
    "AudioConverterGetProperty": "the data is laid out by the property",
    "AudioConverterSetProperty": "the data is laid out by the property",
    "MusicTrackGetProperty": "the data is laid out by the property",
    "MusicTrackSetProperty": "the data is laid out by the property",
    "MusicEventIteratorSetEventInfo": "the data is laid out by the event's type",
    # The codec component's own interface, which an app hosts a codec
    # through and no app of the era called: refused rather than read.
    "AudioCodecGetProperty": "the data is laid out by the property",
    "AudioCodecSetProperty": "the data is laid out by the property",
}
TYPED = "void* typed by another argument"

# And a `void *` that is one of the library's own objects, whichever it is: a
# token, though neither its spelling nor another argument says so, and not one
# to be null. AudioToolbox's CAShow prints an AUGraph, a queue or a converter
# it is given, and one given the guest's word for the graph as an address read
# a graph out of the guest's memory and faulted.
AN_OBJECT = {"CAShow"}

# The `void *` beside a code that was read and is the same bytes on both
# sides whatever the code says, with why. A candidate that is in neither list
# is refused as not yet read (see _typed_elsewhere), so that a function the
# SDK adds with a type code beside a `void *` is never handed the guest's
# address before somebody has looked.
PLAIN_BESIDE_A_CODE = {
    "AudioServicesGetProperty": "the specifier is a SystemSoundID and every property a UInt32",
    "AudioServicesSetProperty": "the specifier is a SystemSoundID and every property a UInt32",
    "AudioServicesGetPropertyInfo": "the specifier is a SystemSoundID",
    "AudioFileGetUserData": "a chunk's own bytes, as the file holds them",
    "AudioFileSetUserData": "a chunk's own bytes, as the file holds them",
}

# What makes a parameter a type code: its type's name or its own.
TYPE_CODE_TYPE = re.compile(r"(?:PropertyID|Specifier|(?<!CF)(?<!CG)Type)$")
TYPE_CODE_NAME = re.compile(r"(?i)(?:propertyid|userdataid|eventtype|spec|type)$")
# And a `void *` named as the address of a reference.
REFERENCE_ADDRESS = re.compile(r"Ref(?:Ptr)?$")


def _typed_elsewhere(hd, tags: list) -> str | None:
    """The parameter that names the type of a plain `void *` of `hd`, or None.

    A plain `void *` is one the tags hand over as the guest's address ('p')
    and the header spells `void *` or `const void *`; what names its type is
    another parameter whose type or name says it is a code -- a ...Type, a
    ...PropertyID, a specifier -- or the pointer's own name, where it says it
    holds a reference. Asked of every function planned, so that the lists
    above are complete for the SDK read.
    """
    plain = []
    for i, (tag, p) in enumerate(zip(tags[1:], hd.params)):
        spell = p[0] if isinstance(p, tuple) else p
        if tag == "p" and canon(spell) in ("void *", "const void *"):
            plain.append(i)
    if not plain:
        return None
    for i in plain:
        if i < len(hd.names) and REFERENCE_ADDRESS.search(hd.names[i] or ""):
            return hd.names[i]
    for i, p in enumerate(hd.params):
        if i in plain:
            continue
        spell = canon(p[0] if isinstance(p, tuple) else p)
        name = hd.names[i] if i < len(hd.names) else ""
        if "*" in spell:
            continue
        if TYPE_CODE_TYPE.search(spell) or (name and TYPE_CODE_NAME.search(name)):
            return name or spell
    return None

# Structs passed and returned by value, which generated_marshal.h describes one by
# one because neither side can supply the shape alone -- the host type knows
# its fields but not their guest widths, and the guest's declaration is not the
# type being called.
#
# What is written here is what the C++ specialisation reads, flattened: 'c' for
# a CGFloat, 'n' for a CFIndex, 'q' for an int64. Nothing is taken on trust --
# each shape is checked field by field against *both* parses before a single
# function using it is emitted, so a struct that gains a field or changes a
# width stops the build instead of shifting every argument after it.
#
# These eleven are two hundred and thirty of the blocked functions. That is the
# shape of the whole tier: a few structs, not two hundred separate problems.
# Keyed by the tag clang prints, which for a typedef of an anonymous struct is
# the typedef's own name (`CFRange`) and otherwise the real tag -- NSRange is
# `struct _NSRange`, and keying it by the name the SDK uses everywhere else
# matched nothing.
BY_VALUE = {
    "CGPoint": "cc", "CGSize": "cc", "CGVector": "cc",
    "CGRect": "cccc", "CGAffineTransform": "cccccc",
    "CFRange": "nn", "_NSRange": "nn",
    "CMTime": "qwwq",
    "CMTimeRange": "qwwqqwwq",
    "UIOffset": "cc", "UIEdgeInsets": "cccc",
}

# Entry points that are marshallable and still must not be generated, because
# what they do is take the host over rather than answer a question. A missing
# bridge kills the guest thread that called it and says so in the log; one of
# these would stop the whole emulator with nothing to say why, which is worse.
BLOCKS = {
    "CFRunLoopRun": "blocks for ever on the host's run loop; the guest's turns "
                    "come from the pump, not from here",
    "CFRunLoopRunInMode": "same, with a deadline the guest's scheduler knows "
                          "nothing about",
}

# Families whose calls are made outside the bridge's section, by the start of
# the name. A generated forward makes its SDK call inside the section; these
# share locks with threads the framework runs for itself -- the socket
# manager, CFNetwork's connection queue, a resolver -- and those threads call
# framework methods a guest may have replaced, so they have to get into the
# bridge while they hold the lock. A call made holding the section that then
# asks for that lock is a deadlock, and which of a family's calls take which
# lock is the framework's business and changes with it: the family is the
# rule, so that a name the SDK adds is covered without being listed. See
# detail::callOutside in generated_marshal.h, and there for why it is not every
# call.
#
# cg_bridge/network.mm, which answers the read side of a stream, the hosts and
# the net services by hand, makes its calls by the same rule.
OUTSIDE = ("CFReadStream", "CFWriteStream", "CFStream", "CFSocket", "CFHost",
           "CFNetService", "CFNetServiceBrowser", "CFNetServiceMonitor")

# Entry points outside those families that do not return until another thread
# has done something for them. One of these, and every call of a family above
# that may wait -- see waits_for_another_thread -- is made outside the section
# with the turn lent for the length of it, as a send that waits does
# (sendBlocksOutsideTheGuest), because what it waits for may be a thread that
# has to run guest code first.
WAITS = {
    "CFMessagePortSendRequest": "waits up to its timeouts for the reply",
}

# The calls of a family that wait for nothing: they read a word of the object
# or of the process and take no lock to do it. Listed because a guest may ask
# one of these every frame, and a turn lent is a turn another thread may take.
# A name that is not here lends the turn, which is the safe way to be wrong.
AT_ONCE = {
    "CFSocketGetNative", "CFSocketIsValid", "CFSocketGetSocketFlags",
    "CFSocketGetDefaultNameRegistryPortNumber",
    "CFSocketSetDefaultNameRegistryPortNumber",
    "CFReadStreamGetError", "CFWriteStreamGetError",
}


def made_outside(name: str) -> bool:
    """Whether a generated call is made outside the bridge's section."""
    return name in WAITS or name.startswith(OUTSIDE)


def waits_for_another_thread(name: str) -> bool:
    """Whether a generated call is made with the turn lent as well.

    Of a family in OUTSIDE, every call handed an object that already exists:
    it may wait for that object's lock or for the socket manager's, and a
    write, a connect, a send or a registration waits for the network besides.
    What makes an object -- the family's name and then Create -- or names its
    type has nothing yet to wait for, and neither has what AT_ONCE lists.
    """
    if name in WAITS:
        return True
    if not name.startswith(OUTSIDE) or name in AT_ONCE or name.endswith("GetTypeID"):
        return False
    # The longest family that fits: CFNetServiceBrowserCreate makes a browser,
    # and is not a net service's call whose name goes on with Browser.
    rest = name[max(len(p) for p in OUTSIDE if name.startswith(p)):]
    return not rest.startswith("Create")

# How many token out-parameters one call can have. The same number is written
# into Frame::kSlots, and generated_marshal.h asserts it again from the tags -- the
# widest of these in the whole SDK is CFURLCreateDataAndPropertiesFromResource,
# which has three.
SLOTS = 4

SDK_IOS = "iphoneos"
SDK_MAC = "macosx"
TARGET_HOST = "arm64-apple-ios16.0"
TARGET_GUEST = "armv7-apple-ios10.0"
TARGET_MAC = "arm64-apple-macos13.0"

# ------------------------------------------------------------------ the sizes
#
# Two data models, which is all that separates the guest's view of a type from
# this host's. Nothing is measured: these are the definitions of ILP32 and
# LP64, and clang is being asked for the type, not for its size.
#
# `long double` is not part of either data model and is here because it is the
# one type whose size the model would get wrong: LP64 says sixteen bytes and
# Apple's ARM64 makes it a double, eight, exactly as armv7 does. Asked of clang
# on all three targets rather than reasoned about. It cost fifty-nine functions
# -- the whole `l` half of libm -- refused for "type not understood".
ILP32 = {"long": 4, "unsigned long": 4, "pointer": 4, "long double": 8}
LP64 = {"long": 8, "unsigned long": 8, "pointer": 8, "long double": 8}

FIXED = {
    "char": 1, "signed char": 1, "unsigned char": 1, "_Bool": 1, "bool": 1,
    "short": 2, "unsigned short": 2, "short int": 2, "short unsigned int": 2,
    "int": 4, "unsigned int": 4, "signed int": 4, "unsigned": 4,
    "long long": 8, "unsigned long long": 8,
    "long long int": 8, "long long unsigned int": 8,
    "float": 4, "double": 8,
    "char16_t": 2, "char32_t": 4, "wchar_t": 4,
}
# clang spells some of these more than one way depending on how they were
# written; fold them so the two parses can be compared at all.
CANON = {
    "signed int": "int", "unsigned": "unsigned int", "signed": "int",
    "short int": "short", "short unsigned int": "unsigned short",
    "long int": "long", "long unsigned int": "unsigned long",
    "long long int": "long long", "long long unsigned int": "unsigned long long",
    "signed long": "long", "signed long long": "long long",
    "signed char": "signed char", "bool": "_Bool",
}
SIGNED = {"char", "signed char", "short", "int", "long", "long long"}

# Pointee types whose bytes mean the same thing on both sides. The same set
# generated_marshal.h enforces, and deliberately without `long` (four bytes there,
# eight here) or any pointer (likewise).
#
# `long double` is here for the reason it is in ILP32 and LP64 above: on both
# of these it is a double. And C's complex types, which are two of their real
# type end to end on every ABI there is -- BLAS takes runs of them.
SAME_BYTES = {
    "char", "signed char", "unsigned char", "short", "unsigned short",
    "int", "unsigned int", "long long", "unsigned long long",
    "float", "double", "_Bool", "void", "long double",
    "_Complex float", "_Complex double",
}

# Nullability, ownership and the rest of the annotation clang prints as part
# of a type spelling. CF_RETURNS_RETAINED is the surprising one: it really does
# come back inside qualType, so a return type is spelled
# "CF_RETURNS_RETAINED CFTypeRef" and matches nothing without this.
QUALIFIERS = re.compile(
    r"\b(?:_Nullable|_Nonnull|_Null_unspecified|_Nullable_result|__nullable|"
    r"__nonnull|__null_unspecified|restrict|__restrict|volatile|__kindof|"
    r"__strong|__weak|__unsafe_unretained|__autoreleasing|_Atomic|"
    r"CF_RETURNS_RETAINED|CF_RETURNS_NOT_RETAINED|CF_CONSUMED|"
    r"NS_RETURNS_RETAINED|NS_RETURNS_NOT_RETAINED|NS_CONSUMED|"
    r"CF_BRIDGED_TYPE|CM_RETURNS_RETAINED_PARAMETER|CF_NOESCAPE|"
    r"API_UNAVAILABLE|NS_SWIFT_UI_ACTOR|OS_WORKGROUP_RETURNS_RETAINED|"
    r"SEC_RETURNS_RETAINED)\b")


def canon(spelling: str) -> str:
    """A type spelling with the noise dropped, so two parses can be compared."""
    t = QUALIFIERS.sub(" ", spelling)
    # Lightweight generics are annotation, not type: NSArray<NSString *> * and
    # NSArray * are the same pointer, and id<NSCopying> is an id.
    while True:
        stripped = re.sub(r"<[^<>]*>", "", t)
        if stripped == t:
            break
        t = stripped
    t = re.sub(r"\bconst\b", " ", t)
    t = re.sub(r"\s*\*\s*", " *", t)
    t = re.sub(r"\s+", " ", t).strip()
    # A dropped qualifier leaves its space behind, and a block spelled
    # `void (^ _Nullable)(void)` then canonicalises to `void (^ )(void)` while
    # its own desugaring gives `void (^)(void)`. The two are the same type; the
    # space made sixteen blocks report as "type not understood -- resolves two
    # ways" instead of as the callbacks they are.
    t = re.sub(r"\s+([,)\]])", r"\1", t)
    t = re.sub(r"([(\[])\s+", r"\1", t)
    return CANON.get(t, t)


# ------------------------------------------------------------------ the parse
def sdk_path(sdk: str) -> str:
    return subprocess.run(["xcrun", "--sdk", sdk, "--show-sdk-path"],
                          capture_output=True, text=True, check=True).stdout.strip()


def sdk_version(sdk: str) -> str:
    return subprocess.run(["xcrun", "--sdk", sdk, "--show-sdk-version"],
                          capture_output=True, text=True, check=True).stdout.strip()


def exported_symbols(sdk: str, frameworks, libs: tuple = ()) -> set[str]:
    """Every symbol the libraries this host links actually export.

    The frameworks' umbrella headers drag in the whole C library with them, so
    the parse alone cannot tell CGContextSetLineWidth from fma -- and the
    difference matters twice over. libc has a hand-written bridge whose
    behaviour is deliberately not the host's (usleep parks a cooperative
    thread, malloc comes out of the guest window), and a `&fma` in C++ is an
    overload set rather than a function, so it does not even compile.

    Which library exports a symbol is not something the headers say, but the
    SDK does: every framework carries a .tbd listing exactly what it offers,
    and following its re-exports is how CFStringGetLength turns out to be
    reachable through -framework Foundation. So this is both the filter and the
    proof that the generated file will link.
    """
    root = Path(sdk_path(sdk))
    seeds = []
    for f in frameworks:
        for base in (root / "System/Library/Frameworks" / f"{f.name}.framework",):
            for cand in (base / f"{f.name}.tbd",
                         base / "Versions/A" / f"{f.name}.tbd"):
                if cand.exists():
                    seeds.append(cand)
                    break
    seeds += [p for p in (root / "usr/lib/libz.tbd",) if p.exists()]
    # A library named outright rather than through a framework. libSystem is
    # the one, and it is asked for separately from the frameworks precisely so
    # that its answer cannot be mistaken for one: see LIBSYSTEM, where what may
    # come out of it is a set of headers and not the whole C library.
    seeds += [p for p in (root / lib for lib in libs) if p.exists()]

    out: set[str] = set()
    seen: set[Path] = set()
    sym = re.compile(r"(?<![A-Za-z0-9_$])_[A-Za-z_][A-Za-z0-9_]*")
    reexport = re.compile(r"'(/[^']+)'")
    while seeds:
        path = seeds.pop()
        if path in seen or not path.exists():
            continue
        seen.add(path)
        text = path.read_text(errors="replace")
        out.update(m.group(0) for m in sym.finditer(text))
        # The block runs to the next top-level key, to the YAML document end
        # marker, or to the end of the file -- and the last two of those are
        # not decoration.
        #
        # This used to require a following key, and a .tbd whose re-exports are
        # the last thing in it therefore had none followed at all.
        # MobileCoreServices is exactly that shape: it exports nothing of its
        # own, its whole content is one re-export of CoreServices, and the
        # document ends on `...` immediately after it. So its export set came
        # out empty, and every declaration its umbrella header reaches was
        # dropped before the refusal accounting -- which is why
        # docs/generated_bridges_refused.txt records no reason for
        # UTTypeCreatePreferredIdentifierForTag or
        # UTTypeCopyPreferredTagWithClass. They were never considered. Five
        # apps import each of the two.
        block = re.search(r"reexported-libraries:(.*?)(?=\n[a-z-]+:|\n\.\.\.|\Z)",
                          text, re.S)
        if block:
            for name in reexport.findall(block.group(1)):
                cand = root / name.lstrip("/")
                seeds.append(cand.with_suffix(".tbd") if cand.suffix
                             else Path(str(cand) + ".tbd"))
    return out


def top_level_nodes(stream):
    """The translation unit's children, one at a time.

    A single framework dump is a third of a gigabyte of JSON and there are
    three of them, so nothing here holds the whole document: the first
    `"inner": [` is the translation unit's own, and after it the top-level
    objects are split on brace depth and parsed one by one.
    """
    buf = ""
    pos = 0
    opened = False
    depth = 0
    start = -1
    in_str = False
    esc = False
    while True:
        chunk = stream.read(1 << 20)
        if chunk:
            buf += chunk
        elif pos >= len(buf):
            return
        while pos < len(buf):
            if not opened:
                at = buf.find('"inner": [', pos)
                if at < 0:
                    # Keep enough tail to catch a marker split across reads.
                    if len(buf) > 32:
                        drop = len(buf) - 32
                        buf, pos = buf[drop:], 0
                    else:
                        pos = len(buf)
                    break
                pos = at + len('"inner": [')
                opened = True
                continue
            c = buf[pos]
            if in_str:
                if esc:
                    esc = False
                elif c == "\\":
                    esc = True
                elif c == '"':
                    in_str = False
                pos += 1
                continue
            if c == '"':
                in_str = True
            elif c == "{":
                if depth == 0:
                    start = pos
                depth += 1
            elif c == "}":
                depth -= 1
                if depth == 0:
                    yield json.loads(buf[start:pos + 1])
                    buf, pos, start = buf[pos + 1:], 0, -1
                    continue
            elif c == "]" and depth == 0:
                return
            pos += 1
        if not chunk:
            return


def callable_symbols(sdk: str, target: str, headers: list[str],
                     names: list[str], quiet: bool,
                     cast: dict | None = None) -> set[str]:
    """Which of these the compiler will let this target call at all.

    A function can be declared and still not be callable: CFAllocatorCreateWithZone
    is in the macOS headers and marked unavailable there, AudioSessionSetActiveWithFlags
    likewise. The JSON AST is no help -- it carries an AvailabilityAttr with no
    platform, no version and no unavailable flag, which is to say nothing at
    all -- so the question is put to the compiler instead, once, over a file
    that does nothing but name every candidate.

    Deterministic for the same SDK and toolchain, which is what the generated
    file's reproducibility rests on, and it asks exactly the question that
    matters: not "is this declared" but "will this build".

    `cast` names the one function meant, for the second pass over the names the
    first pass answered "overloaded" for. See overload_casts.
    """
    lines = [f"#import {h}\n" for h in headers]
    lines.append("#pragma clang diagnostic ignored \"-Wdeprecated-declarations\"\n")
    for i, n in enumerate(names):
        spelling = (cast or {}).get(n)
        lines.append(f"void* p{i} = (void*)static_cast<{spelling}>({n});\n"
                     if spelling else f"void* p{i} = (void*)&{n};\n")
    with tempfile.NamedTemporaryFile("w", suffix=".mm", delete=False) as fh:
        fh.writelines(lines)
        source = fh.name
    if not quiet:
        print(f"  {sdk} {target}: asking about {len(names)} candidates",
              file=sys.stderr)
    r = subprocess.run(
        ["xcrun", "--sdk", sdk, "clang++", "-std=c++17", "-fsyntax-only",
         "-fno-objc-arc", "-ferror-limit=0", "-target", target,
         # A function newer than the deployment target is a crash on the
         # oldest device this host claims to run on, not a warning.
         # Which catches only what the header annotates, and that is not the
         # same set. CGPDFContextSetIDTree carries no availability attribute
         # whatever, so it reads here as callable at any deployment target and
         # is generated -- and it is in the iOS 26 CoreGraphics and not in the
         # iOS 16 one. This probe cannot be made to answer that question: the
         # only record of when a function arrived is the annotation, and the
         # annotation is missing. So the generated file does not depend on the
         # answer being complete. Every reference it makes is weak and a null
         # one is answered rather than called -- see IOS32_GEN in
         # core/include/ios32/generated_marshal.h.
         "-Werror=unguarded-availability-new", "-Werror=unguarded-availability",
         *DEFINE_FLAGS, "-isysroot", sdk_path(sdk), "-c", "-o", "/dev/null", source],
        capture_output=True, text=True)
    Path(source).unlink(missing_ok=True)
    bad, unexplained = {}, []
    # Two ways a candidate fails here, and they are different answers.
    # Availability is the target's; an overload set is C++'s -- `&fma` names
    # three functions once <math.h> has been read as a C++ header, and the
    # whole design rests on the host side coming from decltype of the function
    # itself, which an overload set does not have.
    # Every quoted identifier on the line that this asked about, rather than
    # the one in a fixed position: the compiler has several ways to say no and
    # they do not put the name in the same place. "'x' is unavailable",
    # "address of overloaded function 'x'", "use of undeclared identifier 'x'"
    # -- the last being how C++ answers for imaxabs, which <inttypes.h>
    # declares only for C.
    named = re.compile(r"'([A-Za-z_][A-Za-z0-9_]*)'")
    known = set(names)
    for line in r.stderr.splitlines():
        if ": error: " not in line:
            continue
        hit = [m.group(1) for m in named.finditer(line) if m.group(1) in known]
        if hit:
            for n in hit:
                bad[n] = ("overloaded" if "overloaded function" in line
                          else "unavailable")
        else:
            unexplained.append(line)
    if unexplained:
        raise SystemExit("generate_bridges: the candidate probe failed for a reason "
                         "that is not availability:\n  " +
                         "\n  ".join(unexplained[:10]))
    return known - set(bad), bad


def overload_casts(parse: Parse, names) -> dict:
    """The one function meant, for a name that is an overload set in C++.

    `&frexp` does not compile in this file. libc++ adds a `float` and a
    `long double` overload of it beside the C declaration, so the address names
    three functions and `decltype` of it names none -- which is what the
    "overloaded once the header is read as C++" group in the refusal list is,
    and it is twenty-two names, `nearbyint`, `remquo` and `scalbn` among them.
    Every one of them is a plain arithmetic call this could otherwise marshal,
    and every one of them was left out for a property of the *reading* rather
    than of the function.

    `static_cast<double (*)(double, int *)>(frexp)` names it. The spelling is
    the SDK's own -- the return type and the parameters exactly as clang read
    them out of the header this file includes -- so nothing is written down
    twice and a declaration that changes changes this with it. static_cast
    rather than a C cast on purpose: it resolves the overload set and refuses
    to compile if no candidate matches, where a C cast would silently accept a
    mismatch and call the wrong one through the wrong signature.

    A name this cannot build a cast for, or whose cast the compiler then
    refuses, simply stays refused with the reason it already had.
    """
    out = {}
    for name in names:
        d = parse.decls.get(name)
        if not d or d.varargs:
            continue
        args = ", ".join(spelling for spelling, _ in d.params) or "void"
        out[name] = f"{d.ret} (*)({args})"
    return out


def check_library_chain(sdk: str, target: str, header: str) -> None:
    """That a LIBSYSTEM header really is only arithmetic, chain and all.

    `clang -H` prints every file the preprocessor opened, which is the only
    honest statement of what "this header" means -- reading it off each
    declaration's own location does not work, because a prototype behind
    __DARWIN_ALIAS reports the location of the macro.

    A guard rather than a note, because the failure is silent and serious: the
    generated table would answer _daemon, and what a guest calling daemon()
    gets is the host detaching itself.
    """
    with tempfile.NamedTemporaryFile("w", suffix=".m", delete=False) as fh:
        fh.write(f"#include {header}\n")
        source = fh.name
    r = subprocess.run(
        ["xcrun", "--sdk", sdk, "clang", "-H", "-fsyntax-only", "-w",
         "-target", target, *DEFINE_FLAGS, "-isysroot", sdk_path(sdk), source],
        capture_output=True, text=True)
    Path(source).unlink(missing_ok=True)
    opened = set()
    for line in r.stderr.splitlines():
        if line.startswith("."):
            path = line.lstrip(". ").strip()
            opened.add(Path(path).name)
            opened.add("/".join(Path(path).parts[-2:]))
    bad = sorted(opened & LIBSYSTEM_MUST_NOT_REACH)
    if bad:
        raise SystemExit(
            f"generate_bridges: {header} reaches {', '.join(bad)}. Everything those "
            f"declare would be generated, and they are the half of the C "
            f"library this project answers itself. Name a narrower header.")


def record_layouts(sdk: str, target: str, headers: list[str], parse: Parse,
                   quiet: bool) -> dict:
    """Where every field of every record really sits, on this target.

    Asked of clang rather than worked out here, and that is not caution about
    arithmetic. The two targets do not lay a struct out by one rule that could
    be written down: armv7 gives a `double` field four-byte alignment where
    arm64 gives it eight, `__attribute__((packed))` appears in the CoreAudio
    headers, and a bit-field, a union or a nested array each has its own rule
    again. A model of all that is a second implementation of the ABI, and the
    failure it would hide -- two structs that this believes match and the
    compilers lay out differently -- is the guest reading a field from the
    wrong offset with nothing to say so.

    Only the records whose fields were read, which is what keeps `struct X`
    off a union -- that is an error, and twenty of them used to end the probe
    with two thirds of the records never laid out. A union has no one layout to
    compare anyway, and neither has a record of bit-fields; both are already
    the empty answer everywhere else. The name is `struct AudioBuffer`, or for
    `typedef struct { ... } CFRange;` the typedef's own name, which is the only
    name that struct has.

    Sizes and offsets are in bits, as clang prints them.
    """
    names = sorted(t for t in parse.fields
                   if re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*", t))
    unions = sorted(t for t in parse.unions
                    if re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*", t))
    lines = [f"#import {h}\n" for h in headers]
    # Through sizeof, because a record is only dumped once something has made
    # the compiler lay it out and `-fsyntax-only` over a declaration alone
    # never does: declaring a variable of each type produced a hundred and
    # sixty layouts out of a thousand, and every record that was missing read
    # as one whose shape could not be worked out.
    for i, t in enumerate(names):
        spelling = t if t in parse.anon else f"struct {t}"
        lines.append(f"unsigned long ios32_layout_probe_{i} = sizeof({spelling});\n")
    # A union's size and alignment, which is all of its layout there is: every
    # member is at nought. Asked the same way, under the keyword that is its
    # own -- see the note above on what `struct X` does to one.
    for i, t in enumerate(unions):
        spelling = t if t in parse.anon else f"union {t}"
        lines.append(f"unsigned long ios32_union_probe_{i} = sizeof({spelling});\n")
    with tempfile.NamedTemporaryFile("w", suffix=".m", delete=False) as fh:
        fh.writelines(lines)
        source = fh.name
    if not quiet:
        print(f"  {sdk} {target}: laying out {len(names)} records", file=sys.stderr)
    r = subprocess.run(
        ["xcrun", "--sdk", sdk, "clang", "-fsyntax-only", "-w", "-target", target,
         # Nothing here is fatal: a record this cannot name is one with no
         # layout, and one with no layout is one nothing is emitted for. What
         # the default error limit did instead was stop the dump after twenty
         # of them, leaving two thirds of the records looking like structs
         # whose shape could not be worked out.
         "-ferror-limit=0",
         "-Xclang", "-fdump-record-layouts-simple", *DEFINE_FLAGS,
         "-isysroot", sdk_path(sdk),
         source],
        capture_output=True, text=True)
    Path(source).unlink(missing_ok=True)
    out: dict = {}
    tag = None
    size = align = None
    for line in r.stdout.splitlines():
        line = line.strip()
        if line.startswith("Type: "):
            what = line[len("Type: "):].strip()
            base = what.split(None, 1)[1] if what.startswith(("struct ", "union ",
                                                              "class ")) else what
            tag = base if re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*", base) else None
            size = align = None
        elif tag and line.startswith("Size:"):
            size = int(line[len("Size:"):])
        elif tag and line.startswith("Alignment:"):
            align = int(line[len("Alignment:"):])
        elif tag and line.startswith("FieldOffsets:"):
            body = line[line.find("[") + 1:line.rfind("]")].strip()
            offs = tuple(int(x) for x in body.split(",")) if body else ()
            if size is not None and align is not None:
                out.setdefault(tag, (size, align, offs))
            tag = None
    return out


@dataclass
class Decl:
    name: str
    symbol: str
    header: str
    ret: str            # return type spelling, as written
    params: list        # (as written, as clang desugared it), in order
    varargs: bool
    unavailable: bool
    # What the header calls each parameter, or "" where it calls it nothing.
    # Not part of the type and never used to marshal a value: it is read for
    # the one thing a type cannot say, which is whether the integer beside a
    # pointer is that pointer's element count. See _run_length.
    names: list = field(default_factory=list)


@dataclass
class Parse:
    decls: dict = field(default_factory=dict)      # name -> Decl
    typedefs: dict = field(default_factory=dict)   # name -> underlying spelling
    enums: dict = field(default_factory=dict)      # name -> fixed underlying or None
    declared: set = field(default_factory=set)     # record tags that were named
    defined: set = field(default_factory=set)      # record tags with a definition
    fields: dict = field(default_factory=dict)     # tag -> [(name, written, desugared)]
    anon: set = field(default_factory=set)         # tags that are a typedef's own name
    by_id: dict = field(default_factory=dict)      # untagged record id -> fields
    interfaces: set = field(default_factory=set)   # Objective-C class names
    layout: dict = field(default_factory=dict)     # tag -> (bits, align, offsets)
    # union tag -> [(written, desugared)] for every member down to the ones
    # that have a type of their own, or None where one is a bit-field
    unions: dict = field(default_factory=dict)
    union_by_id: dict = field(default_factory=dict)  # as by_id, for a union
    unreadable: dict = field(default_factory=dict)  # name -> the signature



# A type attribute clang prints after the parameter list. `CA_REALTIME_API`
# expands to one of these on a current SDK, and it ends in a ')' of its own --
# so matching the final ')' back lands inside the attribute rather than around
# the parameters, and the return type comes out unreadable. Every real-time
# audio entry point carried one: AudioUnitRender and AudioUnitProcess were
# dropped by it, and dropped *silently*, since a signature nothing could read
# never became a candidate and so never reached the refusal list either. A
# guest could lose the whole of an audio unit to that.
TRAILING_ATTRIBUTE = re.compile(r"\s*__attribute__\(\(.*\)\)\s*$")


def _return_spelling(sig: str) -> str | None:
    """`Ret (a, b)` -> `Ret`, matching the final ')' back to its own '('."""
    while True:
        stripped = TRAILING_ATTRIBUTE.sub("", sig)
        if stripped == sig:
            break
        sig = stripped
    if not sig.endswith(")"):
        return None
    depth = 0
    for i in range(len(sig) - 1, -1, -1):
        if sig[i] == ")":
            depth += 1
        elif sig[i] == "(":
            depth -= 1
            if depth == 0:
                head = sig[:i].strip()
                # A function returning a function pointer is spelled with the
                # return's own parens inside; nothing here can marshal one.
                return None if "(" in head or "^" in head else head
    return None


def parse_sdk(sdk: str, target: str, headers: list[str], quiet: bool) -> Parse:
    """One clang parse of the umbrella headers, reduced to what is needed."""
    out = Parse()
    with tempfile.NamedTemporaryFile("w", suffix=".m", delete=False) as fh:
        for h in headers:
            fh.write(f"#import {h}\n")
        source = fh.name
    cmd = ["xcrun", "--sdk", sdk, "clang", "-fsyntax-only",
           "-Xclang", "-ast-dump=json", "-target", target, *DEFINE_FLAGS,
           "-isysroot", sdk_path(sdk), "-w", source]
    if not quiet:
        print(f"  {sdk} {target}: parsing", file=sys.stderr)
    proc = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                            text=True)
    try:
        for n in top_level_nodes(proc.stdout):
            _collect(n, out)
    finally:
        proc.stdout.close()
        proc.wait()
        Path(source).unlink(missing_ok=True)
    return out


def _collect(n: dict, out: Parse) -> None:
    """One node and everything under it.

    Recursive, and it has to be: `typedef struct { ... } CFSocketContext;`
    puts the definition *inside* the typedef, and a scan of the top level
    alone concludes that CFSocketContext is opaque -- which turns a struct the
    guest holds its own bytes for into a handle. Twenty-three of those got as
    far as the compiler, which refused every one; this is what stops them
    being emitted in the first place.
    """
    kind = n.get("kind")
    name = n.get("name")
    if kind == "TypedefDecl" and name:
        spelling = n["type"].get("qualType", "")
        out.typedefs.setdefault(name, spelling)
        # `typedef struct { ... } CFRange;` declares a struct with no tag, and
        # the typedef's name is the only name it has -- clang prints the type
        # as `struct CFRange` everywhere it is used and there is no
        # `struct CFRange` anywhere to look up. The definition is a *sibling*
        # node, not a child, so nothing here saw it and CFRange, CMTime,
        # CMTimeRange, CATransform3D and NSDecimal all read as structs whose
        # fields could not be found: a hundred and ninety functions refused for
        # "the declarations say something that cannot be flattened" when what
        # the declarations say had simply never been read.
        if spelling in (f"struct {name}", f"union {name}"):
            rid = _owned_tag(n)
            if rid is not None:
                out.declared.add(name)
                out.defined.add(name)
                out.anon.add(name)
                got = out.by_id.get(rid)
                if got is not None:
                    out.fields.setdefault(name, got)
                if rid in out.union_by_id:
                    out.unions.setdefault(name, out.union_by_id[rid])
    elif kind == "EnumDecl" and name:
        fixed = n.get("fixedUnderlyingType")
        out.enums.setdefault(name, fixed.get("qualType") if fixed else None)
    elif kind in ("RecordDecl", "CXXRecordDecl"):
        if name:
            out.declared.add(name)
            if n.get("completeDefinition"):
                out.defined.add(name)
                got = _record_fields(n)
                if got is not None:
                    out.fields.setdefault(name, got)
                if n.get("tagUsed") == "union":
                    out.unions.setdefault(name, _union_members(n))
        elif n.get("completeDefinition") and n.get("id"):
            # Held by id until the typedef that owns it says what it is called.
            got = _record_fields(n)
            if got is not None:
                out.by_id[n["id"]] = got
            if n.get("tagUsed") == "union":
                out.union_by_id[n["id"]] = _union_members(n)
    elif kind == "ObjCInterfaceDecl" and name:
        out.interfaces.add(name)
    elif kind == "FunctionDecl" and name:
        d = _function(n)
        if d and d.name not in out.decls:
            out.decls[d.name] = d
        elif d is None and name and n.get("storageClass") != "static" \
                and not n.get("isImplicit"):
            # A declaration this parse could not read. Remembered rather than
            # dropped: the whole accounting below works from `decls`, so a
            # signature that never became a candidate never reached the refusal
            # list either, and the symbol simply was not there -- which is
            # indistinguishable from a decision nobody took. AudioUnitRender
            # went missing that way for as long as this file has existed, and
            # cost a guest an audio unit before anybody noticed it was absent
            # from *both* lists.
            out.unreadable.setdefault(name, n.get("type", {}).get("qualType", ""))
        return  # its children are parameters and attributes
    for c in n.get("inner", []) or []:
        if isinstance(c, dict):
            _collect(c, out)


def _owned_tag(n: dict, depth: int = 0):
    """The id of the untagged record a typedef declares, if it declares one.

    `ownedTagDecl` is clang's own statement that this typedef is where that
    struct came into existence, which is what tells `typedef struct {...} CFRange;`
    apart from a typedef of a struct declared elsewhere. Reached through the
    type nodes rather than at a fixed depth: an ElaboratedType is what carries
    it, and what wraps the ElaboratedType is not the same in every case.
    """
    if depth > 4:
        return None
    owned = n.get("ownedTagDecl")
    if isinstance(owned, dict) and owned.get("kind") == "RecordDecl" \
            and not owned.get("name"):
        return owned.get("id")
    for c in n.get("inner", []) or []:
        if isinstance(c, dict):
            got = _owned_tag(c, depth + 1)
            if got is not None:
                return got
    return None


def _record_fields(n: dict):
    """One record's fields as (name, as written, as desugared), or None.

    None for a union or a bit-field: a union has no one layout to compare and
    a bit-field's width is not in the field's type, so neither can be checked
    field by field. They are left with no entry at all rather than a partial
    one, which is what makes every caller of this treat them as unknown.
    """
    got = []
    for c in n.get("inner", []) or []:
        if c.get("kind") != "FieldDecl":
            continue
        if c.get("isBitfield") or n.get("tagUsed") == "union":
            return None
        ft = c.get("type", {})
        sp = ft.get("qualType", "")
        got.append((c.get("name") or "", sp, ft.get("desugaredQualType") or sp))
    return got


def _union_members(n: dict):
    """Every member of a union as (as written, as desugared), or None.

    A union cannot be compared field by field, which is why _record_fields
    answers nothing for one. What can still be asked of it is narrower: are
    all the things it may hold the same bytes on both sides? If they are, the
    union is its bytes whichever member is live, and that is a question about
    the members' types alone -- so the types are all that is kept.

    A member that is a struct or a union with no name of its own -- GLKit's
    `struct { float x, y, z; };` beside `float v[3];` -- has no type that
    could be looked up afterwards, so it is walked here and its own members
    are listed in its place. The field that stands for it is skipped: clang
    spells its type by where it was written, which names nothing. None for a
    bit-field anywhere inside, whose width is not in its type.
    """
    got = []
    for c in n.get("inner", []) or []:
        kind = c.get("kind")
        if kind in ("RecordDecl", "CXXRecordDecl") and not c.get("name"):
            inner = _union_members(c)
            if inner is None:
                return None
            got += inner
        elif kind == "FieldDecl":
            if c.get("isBitfield"):
                return None
            ft = c.get("type", {})
            sp = ft.get("qualType", "")
            if "(anonymous" in sp or "(unnamed" in sp:
                continue
            got.append((sp, ft.get("desugaredQualType") or sp))
    return got


def _function(n: dict) -> Decl | None:
    # Only what the guest can actually import. A `static inline` in a header
    # -- NSMakeRange, CGRectMake -- has no symbol at all; the guest's own
    # compiler emitted a copy of it into the app.
    if n.get("storageClass") == "static" or n.get("isImplicit"):
        return None
    symbol = n.get("mangledName") or ("_" + n["name"])
    sig = n.get("type", {}).get("qualType", "")
    ret = _return_spelling(sig)
    if ret is None:
        return None
    params = []
    names = []
    unavailable = False
    for c in n.get("inner", []) or []:
        kind = c.get("kind")
        if kind == "ParmVarDecl":
            t = c.get("type", {})
            spelling = t.get("qualType", "")
            params.append((spelling, t.get("desugaredQualType") or spelling))
            names.append(c.get("name") or "")
        elif kind == "UnavailableAttr":
            unavailable = True
    # `(void)` and `()` both come through with no ParmVarDecl; `(...)` alone
    # cannot be called at all from here.
    varargs = bool(re.search(r",\s*\.\.\.\s*\)$|\(\s*\.\.\.\s*\)$", sig))
    header = ""
    begin = n.get("range", {}).get("begin", {})
    loc = begin.get("expansionLoc") or begin
    if "file" in loc:
        header = Path(loc["file"]).name
    elif "file" in n.get("loc", {}):
        header = Path(n["loc"]["file"]).name
    return Decl(n["name"], symbol, header, ret, params, varargs, unavailable,
                names)


# ------------------------------------------------------------- classification
class Model:
    """One side's view of a type: how wide it is and what kind of thing it is."""

    def __init__(self, parse: Parse, sizes: dict):
        self.p = parse
        self.sizes = sizes

    def resolve(self, spelling: str, depth: int = 0) -> str:
        """A spelling walked down to something with a size.

        Through the pointee as well, which clang's own desugaring stops short
        of: `UInt8 *` comes back as `UInt8 *`, and a rule that only looks at
        the outer type cannot tell that from `AudioUnitEvent *` -- one is the
        guest's own bytes and the other is a struct laid out differently on
        each side.
        """
        t = canon(spelling)
        if depth > 16:
            return t
        if t.endswith("*"):
            return (self.resolve(t[:-1], depth + 1) + " *").strip()
        if t in FIXED or t in ("long", "unsigned long", "void"):
            return t
        if t.startswith(("struct ", "union ", "enum ")):
            return t
        base = self.p.typedefs.get(t)
        return self.resolve(base, depth + 1) if base is not None else t

    def size(self, t: str) -> int | None:
        if t.endswith("*"):
            return self.sizes["pointer"]
        if t in self.sizes:
            return self.sizes[t]
        if t in FIXED:
            return FIXED[t]
        if t.startswith("enum "):
            fixed = self.p.enums.get(t[len("enum "):])
            return self.size(self.resolve(fixed)) if fixed else 4
        return None

    def kind(self, t: str) -> str:
        """int / float / ptr / other, before any width is considered."""
        if t.endswith("*"):
            return "ptr"
        if t in ("float", "double", "long double"):
            return "float"
        if t.startswith("enum "):
            fixed = self.p.enums.get(t[len("enum "):])
            return "int" if not fixed else self.kind(self.resolve(fixed))
        if t in FIXED or t in ("long", "unsigned long"):
            return "int"
        return "other"

    def pointee(self, t: str) -> str:
        return canon(t[:-1])


class Refusal(Exception):
    def __init__(self, group: str, detail: str = ""):
        super().__init__(group)
        self.group = group
        self.detail = detail


# What classification worked out about the structs it met, for emit() to write
# down. Filled as the functions are planned rather than by a pass of its own,
# because the question "is this shape readable" is asked in exactly one place
# and its answer must not be worked out twice by two pieces of code that could
# come to differ.
#
#   SHAPES     tag -> (C++ spelling, flattened tags, [(member path, tag)])
#              a struct passed by value; becomes a ByValue specialisation
#   PLAIN      tag -> (C++ spelling, size in bytes)
#              a struct *pointee* both sides lay out identically; becomes a
#              SameBytes specialisation, so a pointer to one is handed over as
#              the guest's own address with nothing copied
#   SHAPE_USE  function name -> the tags it needs, so the generated file can
#              put a UIKit-only shape behind the same #if its callers are
#
# RECORD is off while the macOS declaration of an already-planned function is
# being checked. That pass exists only to answer "does the other SDK say the
# same thing", and a struct reached only through it would be written into a
# file that iOS has to compile.
SHAPES: dict = {}
# The macOS side's declarations, for the one question _typeid_for asks of them.
# Set by main() once both SDKs are read; None until then, which is what the
# analysis-only paths see.
MAC_PARSE = None
# And what the macOS SDK's own libraries export, which is a different question
# from what its headers declare: IOSurfaceGetTypeID is declared on both and
# linked into neither host tool, and the difference is a link error rather than
# a compile one.
MAC_EXPORTS: set = set()
# And the iOS side's, for the same reason one step earlier: a header may
# declare a function the platform does not have --
# CFUserNotificationGetTypeID is declared on iOS and unavailable there -- and
# what settles it is the .tbd, not the header.
IOS_EXPORTS: set = set()
PLAIN: dict = {}
SHAPE_USE: dict = collections.defaultdict(set)
RECORD = True


# Nullability, kept rather than stripped, for the one question it answers.
NONNULL = re.compile(r"\b(?:_Nonnull|__nonnull)\b")
NULLABLE = re.compile(r"\b(?:_Nullable|__nullable)\b")
# Called nullable there and stopped by a null all the same: each of the others
# that has a token first was called with one, on the simulator of iOS 27.3.
NULL_STOPS_IT = {"CGColorGetConstantColor"}

# Token type -> the SDK's own function saying what CoreFoundation calls it.
# Written into the emitted file as one IOS32_GEN_TYPEID per entry; see
# TokenKind in generated_marshal.h for what it is for.
TYPEIDS: dict = {}
# Which of them the macOS SDK declares too. The rest go behind
# TARGET_OS_IPHONE, and there is exactly one -- CVOpenGLESTextureCache.
TYPEIDS_MAC: set = set()


def _typeid_for(host: Model, h_spell: str) -> tuple[str, str] | None:
    """(the pointee C++ writes, the GetTypeID beside it), or nothing.

    CoreFoundation's naming is the whole of this: a token spelled `XRef` has
    its type answered by `XGetTypeID`, declared in the same header, taking
    nothing and returning CFTypeID. A hundred and thirty-odd of them across the
    SDK -- CFStringGetTypeID, CGImageGetTypeID, SecKeyGetTypeID.

    Asked of the parse rather than assumed, so a name that follows the pattern
    without the function existing -- CFTypeRef, which is any of them -- gets
    nothing and makes no claim.
    """
    written = canon(h_spell).replace("const", " ").strip()
    if not written.endswith("Ref"):
        return None
    fn = written[:-3] + "GetTypeID"
    d = host.p.decls.get(fn)
    if d is None or d.params or d.varargs or d.unavailable:
        return None
    if canon(d.ret).strip() != "CFTypeID":
        return None
    if IOS_EXPORTS and ("_" + fn) not in IOS_EXPORTS:
        return None
    # Whether the platform really has it is asked of the compiler in main(),
    # the same way the entries are: CFUserNotificationGetTypeID is declared in
    # the iOS headers and exported by CoreFoundation's own .tbd and is
    # API_UNAVAILABLE(ios), and clang's JSON dump does not carry the flag.
    resolved = host.resolve(h_spell)
    if not resolved.endswith("*"):
        return None
    pointee = host.pointee(resolved)
    # Only a record. An Objective-C interface is a class, not a struct, and
    # specialising a template on one is not something this file may write.
    if not pointee.startswith(("struct ", "union ")):
        return None
    return pointee, fn


@dataclass
class Around:
    """Where one parameter stands in its function, for the questions a type
    cannot answer by itself: what the header calls it, what stands beside it,
    and whether what it points at is const. See _copied_tag."""
    at: int
    names: list
    g_params: list
    h_params: list
    const: bool = False


def tag_for(guest: Model, host: Model, g_type, h_type,
            *, is_return: bool, name: str, around: Around | None = None) -> str:
    """One argument's tag, from the guest's width and the host's type.

    Each side arrives as (as written, as clang desugared it). The written
    spelling is what settles a CFTypeRef -- desugared it is `const void *`,
    which is the one spelling everything else here reads as a buffer, so
    tagging from the desugaring alone marshalled CFHash, CFEqual and
    CFGetTypeID's token as a guest address.
    """
    g_spell, g_sugar = g_type if isinstance(g_type, tuple) else (g_type, g_type)
    h_spell, h_sugar = h_type if isinstance(h_type, tuple) else (h_type, h_type)
    g = guest.resolve(g_spell)
    h = host.resolve(h_spell)
    # A token the SDK says is never null gets a tag of its own, and the tag is
    # decided here because this is the last place the spelling still carries
    # the annotation -- canon() strips it, deliberately, so that two parses can
    # be compared.
    #
    # What it buys: `'N'` refuses a null as well as a word this side never
    # minted, and refusing means not making the call at all. A guest holding
    # nil where a _Nonnull token belongs has already lost -- whatever was
    # supposed to produce the token is not bridged, and the trap it got instead
    # left a zero. Handing that on is a fault inside the framework, above this
    # bridge's boundary, and it takes the launcher with the app: a guest can end
    # in SecKeyGetBlockSize that way, and SecKeyGetBlockSize is inside
    # CF_ASSUME_NONNULL_BEGIN. Nothing here decides which functions tolerate a
    # null token; the headers already did.
    nonnull = not is_return and bool(NONNULL.search(h_spell))

    def token_tag() -> str:
        # Recorded here rather than in a pass of its own, for the reason SHAPES
        # is: this is the one place that knows a parameter is a token and still
        # has the spelling it was written with.
        if RECORD and not is_return:
            pair = _typeid_for(host, h_spell)
            if pair:
                TYPEIDS[pair[0]] = pair[1]
                # Asked of the macOS parse rather than assumed: the one that
                # is not there breaks the host build by name, which is a
                # better failure than a guard that quietly does nothing --
                # but only if it is the *right* one that is guarded.
                if (MAC_PARSE is not None and pair[1] in MAC_PARSE.decls
                        and ("_" + pair[1]) in MAC_EXPORTS):
                    TYPEIDS_MAC.add(pair[0])
        return "N" if nonnull else "h"

    # The typedef table and clang's own desugaring have to agree, or the table
    # has a gap and the walk above stopped somewhere arbitrary.
    if g != guest.resolve(g_sugar) or h != host.resolve(h_sugar):
        raise Refusal("type not understood",
                      f"{h_spell} resolves two ways: {h} and {host.resolve(h_sugar)}")

    # A va_list is the guest's own argument area, walked by code the guest
    # compiled -- `void *` on armv7 and `char *` here, which is the only reason
    # these read as a width disagreement. Nothing this host does to the pointer
    # makes the words behind it into an arm64 argument list.
    if "va_list" in (canon(g_spell), canon(h_spell)):
        raise Refusal("a va_list built by the guest",
                      "the words behind it are the guest's own argument area")

    # An Objective-C object is a token in the guest exactly as a CF object is,
    # and so is a CFTypeRef, whose desugaring says nothing about either.
    if _is_token_spelling(host, h_spell) or _is_token_spelling(guest, g_spell):
        if not (_is_token_spelling(host, h_spell) and _is_token_spelling(guest, g_spell)):
            raise Refusal("the two parses disagree", f"guest {g_spell}, host {h_spell}")
        return token_tag()

    gk, hk = guest.kind(g), host.kind(h)
    if gk == "ptr" and hk == "ptr":
        if around is not None:
            # Asked of the spelling as written, for the reason nullability is:
            # canon() drops `const` so that two parses can be compared.
            around.const = _pointee_const(host, h_spell)
        t = _pointer_tag(guest, host, g, h, is_return=is_return, name=name,
                         around=around)
        return token_tag() if t == "h" else t
    if gk == "other" or hk == "other":
        # Three things used to end here under the one name, because all three
        # are spelled with a parenthesis: a vector, whose attribute has one; a
        # pointer to an array; and a callback, which is the only one of them
        # the name was true of.
        if "__vector_size__" in g or "__vector_size__" in h:
            return _vector_tag(guest, host, g, h, g_spell)
        if ARRAY_POINTER.match(g) and ARRAY_POINTER.match(h):
            return _array_pointer_tag(guest, host, g, h, is_return=is_return)
        if "(" in g or "(" in h or "^" in g or "^" in h:
            if is_return:
                raise Refusal(CALLBACK,
                              f"{h_spell} -- a callback handed *to* the guest, "
                              f"which would have to be host code the guest can "
                              f"branch to")
            return _callback_tag(guest, host, (g_spell, g_sugar),
                                 (h_spell, h_sugar), name=name, around=around)
        if g.startswith(("struct ", "union ")) or h.startswith(("struct ", "union ")):
            return _struct_tag(guest, host, g, h, is_return=is_return, name=name)
        raise Refusal("type not understood", f"{g_spell} / host {h_spell}")

    return _scalar_tag(guest, host, g, h)


# ------------------------------------------------------------ vectors by value
#
# vForce's single-precision entry points take and return `vFloat`, `vUInt32`
# and `vSInt32`: four 32-bit elements as one sixteen-byte vector. This host
# passes one in a vector register, and that is the compiler's business -- the
# call is made through the SDK's own declaration. What has to be known is
# where the *guest* put it, and Apple's armv7 convention answers that the way
# it answers for a float: in the core registers. A sixteen-byte vector
# argument is its memory image in four consecutive words of the argument
# list -- r0 to r3 for the first, the stack for a second, split between them
# if a word came first -- with nothing skipped for alignment, and a vector
# answer comes back in r0 to r3. Read off the code clang emits for
# armv7-apple-ios and armv6-apple-ios, with NEON and without:
#
#     vmov  r0, r1, d16        @ vatan2f(x, y): x in r0-r3 ...
#     vmov  r2, r3, d17
#     vst1.32 {d16, d17}, [sp] @ ... y whole at the stack pointer
#     bl    _vatan2f
#     vmov  d17, r2, r3        @ and the answer back out of r0-r3
#     vmov  d16, r0, r1
#
# So the tag is 'V', and it is given only to what that was established for:
# sixteen bytes of float, int or unsigned int, declared alike on both sides.
# A vector of any other size or element is refused by name -- an eight-byte
# one, or the three-element simd types, would each need the same reading done
# for them, and generated_marshal.h holds a statement for these three and no more.
VECTOR = re.compile(r"^__attribute__\(\(__vector_size__\((\d+) ?\* ?"
                    r"sizeof\(([\w ]+)\)\)\)\) ([\w ]+)$")
VECTOR_ELEMENTS = {"float", "int", "unsigned int"}


def _vector(m: Model, t: str):
    """(element, how many) for a vector type clang printed, or None."""
    got = VECTOR.match(t)
    if not got or canon(got[2]) != canon(got[3]):
        return None
    return m.resolve(got[3]), int(got[1])


def _vector_same(guest: Model, host: Model, g: str, h: str) -> str | None:
    """None if both sides declare the same sixteen-byte vector this reads,
    and otherwise what is wrong with it."""
    gv, hv = _vector(guest, g), _vector(host, h)
    if gv is None or hv is None:
        return "a vector type this cannot read the element of"
    if gv != hv:
        return f"a different vector in each parse: guest {gv}, host {hv}"
    element, count = gv
    if element not in VECTOR_ELEMENTS or count * FIXED[element] != 16:
        return (f"{count} of {element}: only sixteen bytes of float, int or "
                f"unsigned int has had its place in the guest's argument "
                f"list established")
    return None


def _vector_tag(guest: Model, host: Model, g: str, h: str, written: str) -> str:
    why = _vector_same(guest, host, g, h)
    if why:
        raise Refusal("vector by value", f"{written} -- {why}")
    return "V"


def _scalar_tag(guest: Model, host: Model, g: str, h: str) -> str:
    """The one place a width becomes a tag, for arguments and struct fields
    alike -- the two must not be able to drift apart."""
    gk, hk = guest.kind(g), host.kind(h)
    gs, hs = guest.size(g), host.size(h)
    if gs is None or hs is None:
        raise Refusal("type not understood", f"{g} / host {h}")
    if gk == "int" and hk == "int":
        if gs <= 4 and hs <= 4:
            return "w"
        if gs <= 4 and hs == 8:
            return "n"
        if gs == 8 and hs == 8:
            return "q"
        raise Refusal("width has no tag", f"{g}: guest {gs}, host {hs}")
    if gk == "float" and hk == "float":
        if gs == 4 and hs == 4:
            return "f"
        if gs == 4 and hs == 8:
            return "c"   # CGFloat, and only CGFloat gets here
        if gs == 8 and hs == 8:
            return "q"
        raise Refusal("width has no tag", f"{g}: guest {gs}, host {hs}")
    # A value that is an integer on one side and floating point on the other is
    # not a width question, it is a different declaration.
    raise Refusal("the two parses disagree", f"guest {g}, host {h}")


def _struct_tag(guest: Model, host: Model, g: str, h: str,
                *, is_return: bool, name: str) -> str:
    """A struct passed by value, if its shape is one that can be read in words.

    Eleven shapes are written out in generated_marshal.h by hand, and for those
    "describes" is checked rather than assumed: the shape written down over
    there is flattened here from *both* declarations, field by field, and the
    three have to agree -- what the C++ reads, what the guest lays out, and
    what this host takes. A CGRect that grew a field, or a CFRange whose
    CFIndex stopped being a `long`, would otherwise shift every argument after
    it, silently and in two hundred functions at once.

    Every other shape is derived here and emitted into the generated file. That
    is the same statement, made from the same two declarations; what it is not
    is a decision. A clean run of four- and eight-byte fields with no hole and
    no tail padding -- see _shape -- is read one field to a word, because that
    is the case where "one field, one or two words" is what the guest's
    argument list actually holds. A struct with a `short` in it packs two
    fields into one word, a union has no fields to speak of, and a hole is a
    word no field names: those are read as what the argument list really
    holds, the struct's memory image, and converted from that. See _image_tag.
    """
    if g != h:
        raise Refusal("the two parses disagree", f"guest {g}, host {h}")
    tag = h.split(None, 1)[1] if h.startswith(("struct ", "union ")) else h
    want = BY_VALUE.get(tag)
    if want is not None:
        got = _flatten(guest, host, tag)
        if got != want:
            raise Refusal("struct by value",
                          f"{tag}: generated_marshal.h reads {want}, the declarations say "
                          f"{got or 'something that cannot be flattened'}")
        return "s"

    shape = _shape(guest, host, tag)
    if shape is None:
        return _image_tag(guest, host, tag, is_return=is_return, name=name)
    if is_return and _words(shape[0]) < 2:
        # Four bytes or fewer comes back in r0 like any other scalar, with no
        # room allocated by the caller and no address passed ahead of the
        # arguments. Nothing here writes that, so it is refused rather than
        # answered into a pointer the guest never passed.
        raise Refusal("struct by value",
                      f"{tag} -- returned in r0, not through a caller's buffer")
    if RECORD:
        SHAPES[tag] = (_cxx_type(host, tag), shape[0], shape[1])
        SHAPE_USE[name].add(tag)
    return "s"


# ---- a struct by value that is not a run of whole words
#
# What the guest's argument list holds for a struct is its memory image, cut
# into words. The shapes above are the special case where each word is a
# field; this is the rest. Established from the code clang emits for
# armv7-apple-ios (and armv6), which is the convention every guest was built
# to:
#
#   * the image goes into r0-r3 and then the stack, a word at a time, from
#     wherever the argument list stands -- a struct after one token starts in
#     r1, and one that does not fit in what is left of the registers is split
#     between r3 and the stack;
#   * nothing is skipped for alignment. iOS aligns an argument to four
#     whatever the type asks for: a GLKVector2 declared aligned to eight goes
#     in r1 and r2 after an int in r0, and a GLKMatrix4 aligned to sixteen
#     starts in r1 with thirteen of its words on the stack;
#   * a size that is not a multiple of four is rounded up to a word, and the
#     bytes past the end are nobody's -- `struct { short; char; char; short; }`
#     is `ldr r1` and `ldrh r2`;
#   * a struct of more than sixty-four bytes is passed the same way, copied
#     into the argument list and not pointed at;
#   * a struct or union answer goes through a buffer of the caller's, its
#     address ahead of the arguments in r0 -- whatever its size, with the one
#     exception APCS calls integer-like: four bytes or fewer holding a single
#     integer or pointer, which comes back in r0. `struct { float x; }` and
#     `struct { short a, b; }` are four bytes each and are both answered into
#     the buffer.
#
# So the words are read into a buffer, and the buffer is converted into this
# host's struct by the Mirror a pointer to the same struct would have had --
# see ByImage in generated_marshal.h. That decides what can be read: whatever
# _mirror can describe field by field, or a record that is the same bytes on
# both sides and is copied whole, which is the only way a union is ever read.
#
# What is refused, and each refusal says which:
#
#   * a bit-field, a function pointer field, or a union whose members are not
#     all the same bytes on both sides;
#   * a struct with a pointer field handed *back*: what the callee put there
#     is a host address;
#   * the same struct as an argument, where some function in the SDK returns
#     it by value. A pointer field in an argument is read as the guest's own
#     address, which is right for a struct the guest filled in and wrong for
#     one only the library can make -- a bnns_graph_t is a pointer to the
#     library's graph and its size -- and a struct the library hands out by
#     value is taken to be the second kind. The guest cannot hold a real one
#     anyway: the function that makes it is refused by the rule before this;
#   * an integer-like answer in r0, which nothing in the SDK needs and so
#     nothing here writes.
IMAGES: dict = {}       # tag -> C++ spelling; becomes a ByValue from ByImage
_UNION_NAMES: dict = {}
_MINTED_MEMO: dict = {}


def _minted(host: Model) -> set:
    """The record tags some declared function returns by value."""
    got = _MINTED_MEMO.get(id(host))
    if got is None:
        got = set()
        for d in host.p.decls.values():
            ret = d.ret[0] if isinstance(d.ret, tuple) else d.ret
            r = host.resolve(ret)
            if r.startswith(("struct ", "union ")) and not r.endswith("*"):
                got.add(r.split(None, 1)[1])
        _MINTED_MEMO[id(host)] = got
    return got


def _union_differs(guest: Model, host: Model, tag: str, depth: int = 0) -> str | None:
    """None if a union is the same bytes on both sides whichever member is
    live, and otherwise why it is not known to be.

    A union has no one layout to compare, so what is compared is everything
    it could hold. Each member, down through the structs with no name that
    group them, has to be a scalar of four bytes or fewer that both sides
    store alike, an array of those, or a named record that is itself the same
    bytes with the same alignment. Four bytes and not eight because of where
    a member sits inside one of those nameless structs: a `double` after a
    `char` is at four in the guest and at eight here, and the members' types
    alone would not show it. With nothing wider than four in it, every member
    has one size and one alignment on both sides, and the two compilers lay
    the same declaration out the same way -- which the union's own size and
    alignment, asked of each, then have to bear out.
    """
    gu, hu = guest.p.unions.get(tag), host.p.unions.get(tag)
    if tag not in guest.p.unions or tag not in host.p.unions:
        return "not a union both parses read"
    if gu is None or hu is None:
        return "a union with a bit-field in it"
    gl, hl = guest.p.layout.get(tag), host.p.layout.get(tag)
    if gl is None or hl is None or depth > 4:
        return "a union no layout was read for"
    if not gu or len(gu) != len(hu):
        return "a union the two parses list differently"
    if gl[0] != hl[0] or gl[1] != hl[1] or gl[0] % 8:
        return "a union the two sides give a different size or alignment"
    for (gw, gs), (hw, hs) in zip(gu, hu):
        g, h = _resolve_field(guest, gw), _resolve_field(host, hw)
        if g != _resolve_field(guest, gs) or h != _resolve_field(host, hs):
            return f"a union with a member ({hw}) this cannot walk down to its bytes"
        (ge, gcount), (he, hcount) = _dims(g), _dims(h)
        if gcount is None or gcount != hcount:
            return f"a union with an array member ({hw}) of no bound, or of two"
        if ge.endswith("*") or he.endswith("*") or "(" in ge or "(" in he \
                or "^" in ge or "^" in he:
            return (f"a union with a pointer or a vector in it ({hw}), which "
                    f"is not the same bytes on both sides")
        if ge.startswith(("struct ", "union ")) or he.startswith(("struct ", "union ")):
            if ge != he:
                return f"a union with a member ({hw}) that differs between the parses"
            inner = he.split(None, 1)[1]
            il_g, il_h = guest.p.layout.get(inner), host.p.layout.get(inner)
            if il_g is None or il_h is None or il_g[1] != il_h[1]:
                return (f"a union holding {inner}, which the two sides align "
                        f"differently")
            if he.startswith("union "):
                why = _union_differs(guest, host, inner, depth + 1)
                if why:
                    return f"a union holding {inner}: {why}"
            elif not _same_layout(guest, host, inner):
                return (f"a union holding {inner}, which the two sides lay "
                        f"out differently")
            continue
        if not _same_scalar_bytes(guest, host, ge, he) or guest.size(ge) not in (1, 2, 4):
            return (f"a union with a member ({hw}) that is not four bytes or "
                    f"fewer stored alike on both sides")
    return None


def _whole(guest: Model, host: Model, tag: str) -> dict | None:
    """A record that is the same bytes on both sides, as a Mirror of one
    line: copied whole. None where it is not such a record."""
    if tag in host.p.unions or tag in guest.p.unions:
        if _union_differs(guest, host, tag) is not None:
            return None
    elif not _same_layout(guest, host, tag):
        return None
    size = guest.p.layout[tag][0] // 8
    return {"spelling": _cxx_type(host, tag), "size": size,
            "fields": [("whole", 0, size, "")], "deps": set(), "plain": set(),
            "writable": True, "tokens": False, "addr": False}


def _integer_like(guest: Model, tag: str, depth: int = 0) -> bool | None:
    """Whether a record of four bytes or fewer is answered in r0.

    APCS's rule, which is the one iOS kept for armv7: a struct whose only
    member is an integer or a pointer, or another such struct. Anything with a
    float in it, a second member or an array is answered into the caller's
    buffer like a larger one. None where this does not decide -- a union, or
    a record whose fields were not read.
    """
    fields = guest.p.fields.get(tag)
    if fields is None or tag in guest.p.unions or depth > 4:
        return None
    if len(fields) != 1:
        return False
    t = _resolve_field(guest, fields[0][1])
    if "[" in t:
        return False
    if t.startswith("struct "):
        return _integer_like(guest, t.split(None, 1)[1], depth + 1)
    if t.startswith("union ") or "(" in t or "^" in t:
        return None
    return guest.kind(t) in ("int", "ptr")


def _image_tag(guest: Model, host: Model, tag: str, *, is_return: bool,
               name: str) -> str:
    """'s' for a struct or union read as its image, or a Refusal saying
    exactly what about it cannot be."""
    def no(why: str):
        return Refusal("struct by value", f"{tag} -- {why}")

    is_union = tag in host.p.unions or tag in guest.p.unions
    desc = _whole(guest, host, tag)
    if desc is None:
        if is_union:
            raise no(_union_differs(guest, host, tag))
        try:
            desc = _mirror(guest, host, tag)
        except Refusal as r:
            # The reason as _mirror gave it, without the name it leads with:
            # the line already starts with one.
            detail = r.detail
            if detail.startswith(tag + ": "):
                detail = detail[len(tag) + 2:]
            raise no(detail) from None
    held = {tag} | desc["deps"]
    if is_return:
        if desc["addr"]:
            raise no("handed back with a pointer field, which would be a host "
                     "address no guest word holds")
        if desc["size"] <= 4:
            like = _integer_like(guest, tag)
            if like is None:
                raise no("four bytes or fewer, and nothing here decides "
                         "whether that is answered in r0 or through a buffer")
            if like:
                raise no("an integer-like answer, which comes back in r0 and "
                         "not through a caller's buffer")
    elif desc["addr"] and held & _minted(host):
        made = sorted(held & _minted(host))[0]
        raise no(f"a pointer field in {made}, which the library hands out by "
                 f"value: the pointer is the library's own and not a guest "
                 f"address")
    if RECORD:
        if desc["fields"][0][0] == "whole":
            MIRRORS[tag] = desc
            MIRROR_USE[name].add(tag)
        else:
            _record_mirror(guest, host, tag, name)
        IMAGES[tag] = desc["spelling"]
        SHAPE_USE[name].add(tag)
    else:
        # The macOS pass, for the reason _copied_tag gives: the Mirror that is
        # emitted is the one read against the iOS host.
        have = MIRRORS.get(tag)
        if tag not in IMAGES or have is None or \
                (have["size"], have["fields"]) != (desc["size"], desc["fields"]):
            raise no("the macOS SDK lays it out its own way")
    return "s"


def _cxx_type(m: Model, tag: str) -> str:
    """How the generated file has to write this struct's name.

    A typedef of an anonymous struct has no tag to elaborate -- `struct CMTime`
    is clang's way of printing it and not something that can be compiled.
    """
    if tag in m.p.anon:
        return tag
    if tag not in m.p.unions:
        return f"struct {tag}"
    # A union goes by its typedef where it has one, and not for looks. GLKit
    # declares each of its types twice -- a union of named members and an
    # array, or under __STRICT_ANSI__ a struct of the array alone -- and the
    # generated file is built as strict C++17 while the headers were read here
    # as Objective-C. `union _GLKMatrix4` names nothing in that build;
    # `GLKMatrix4` names the same sixty-four bytes in both, and the sizeof
    # beside every use is what holds the strict one to it.
    names = _UNION_NAMES.get(id(m.p))
    if names is None:
        names = {}
        for name in sorted(m.p.typedefs):
            t = canon(m.p.typedefs[name])
            if t.startswith("union "):
                names.setdefault(t[len("union "):], name)
        _UNION_NAMES[id(m.p)] = names
    return names.get(tag, f"union {tag}")


def _words(tags: str) -> int:
    return sum(2 if c == "q" else 1 for c in tags)


def _shape(guest: Model, host: Model, tag: str, depth: int = 0):
    """(the flattened tags, the members they name) for one struct, or None.

    The tags come from both declarations at once, exactly as an argument's
    would. The member paths come from the field names, which is what lets the
    generated ByValue read into `v.origin.x` without anything here knowing what
    a CGRect is.

    The guest's own record layout is what says this is readable at all: every
    field has to begin on the word after the last one ended, and the struct has
    to end where its last field does. A hole means the guest's argument list
    has a word in it that no field names, and tail padding means the next
    argument does not start where this walk thinks it does.
    """
    gf, hf = guest.p.fields.get(tag), host.p.fields.get(tag)
    gl = guest.p.layout.get(tag)
    if gf is None or hf is None or gl is None or len(gf) != len(hf) or depth > 3:
        return None
    if len(gl[2]) != len(gf) or not gf:
        return None
    tags, members, at = [], [], 0
    for i, ((gn, gw, gs), (hn, hw, hs)) in enumerate(zip(gf, hf)):
        if not gn or gn != hn:
            return None
        if gl[2][i] != at * 32:
            return None
        g, h = guest.resolve(gw), host.resolve(hw)
        if g != guest.resolve(gs) or h != host.resolve(hs):
            return None
        if g.startswith(("struct ", "union ")) or h.startswith(("struct ", "union ")):
            if g != h:
                return None
            inner = _shape(guest, host, g.split(None, 1)[1], depth + 1)
            if inner is None:
                return None
            tags.append(inner[0])
            members += [(f"{gn}.{p}", t) for p, t in inner[1]]
            at += _words(inner[0])
            continue
        try:
            t = _scalar_tag(guest, host, g, h)
        except Refusal:
            return None
        if guest.size(g) != (8 if t == "q" else 4):
            return None
        tags.append(t)
        members.append((gn, t))
        at += 2 if t == "q" else 1
    if gl[0] != at * 32:
        return None
    return "".join(tags), members


def _flatten(guest: Model, host: Model, tag: str, depth: int = 0) -> str | None:
    """A struct's fields as the tags they would each have had on their own.

    Both sides at once, because a tag is a statement about the pair: a CFIndex
    field is `long` in both declarations and is 'n' -- four bytes there, eight
    here -- which neither side spells differently and neither can say alone.
    """
    gf, hf = guest.p.fields.get(tag), host.p.fields.get(tag)
    if gf is None or hf is None or len(gf) != len(hf) or depth > 4:
        return None
    out = []
    for (_, gw, gs), (_, hw, hs) in zip(gf, hf):
        g, h = guest.resolve(gw), host.resolve(hw)
        if g != guest.resolve(gs) or h != host.resolve(hs):
            return None
        if g.startswith(("struct ", "union ")) or h.startswith(("struct ", "union ")):
            if g != h:
                return None
            inner = _flatten(guest, host, g.split(None, 1)[1], depth + 1)
            if inner is None:
                return None
            out.append(inner)
            continue
        try:
            out.append(_scalar_tag(guest, host, g, h))
        except Refusal:
            return None
    return "".join(out)


def _pointer_tag(guest: Model, host: Model, g: str, h: str,
                 *, is_return: bool, name: str,
                 around: Around | None = None) -> str:
    gp, hp = guest.pointee(g), host.pointee(h)
    if gp.endswith("*") or hp.endswith("*"):
        return _slot_tag(guest, host, gp, hp, is_return=is_return, name=name)
    if "__vector_size__" in gp or "__vector_size__" in hp:
        # Before the test for a callback, which reads any parenthesis as one
        # and a vector's attribute has several. The guest's own sixteen
        # bytes, read and written where they lie: vsincosf's second answer,
        # vremquof's quotients. The same test a vector by value passes,
        # because it is the same claim about the same bytes -- only without
        # the question of where the argument list put them.
        why = _vector_same(guest, host, gp, hp)
        if why:
            raise Refusal("vector by value", f"{h} -- {why}")
        if is_return:
            raise Refusal("pointer return that is not a token", h)
        return "p"

    if "(" in hp or "^" in hp:
        raise Refusal(CALLBACK, f"{h} -- a pointer to a callback, which is a "
                                f"slot the callee fills with host code or reads "
                                f"guest code out of")

    # A pointer to a struct that is declared and never defined is the CF/CG
    # idiom for an opaque object: `typedef struct CGContext *CGContextRef;`
    # with no CGContext anywhere. That is a token, and the same sizeof question
    # decides it again on the C++ side -- see generated_marshal.h.
    if hp.startswith(("struct ", "union ")) and _is_opaque(host, hp.split(None, 1)[1]):
        return "h"
    if _is_objc_interface(host, hp):
        return "h"

    if hp == "void":
        if name.startswith(VOID_IS_A_VALUE):
            raise Refusal(
                "void* that is an element, not a buffer",
                "a CoreFoundation collection holds tokens; nothing in the "
                "signature says so")
        if is_return:
            raise Refusal("pointer return that is not a token", h)
        return "p"
    if is_return:
        # A host address does not fit in a guest word and would mean nothing
        # over there if it did.
        raise Refusal("pointer return that is not a token", h)

    if gp.startswith(("struct ", "union ")) or hp.startswith(("struct ", "union ")):
        if gp != hp:
            raise Refusal("the two parses disagree", f"guest {gp}, host {hp}")
        tag = hp.split(None, 1)[1]
        # A union every member of which is the same bytes on both sides is
        # the guest's own bytes too, whichever member the callee reads.
        same_union = (hp.startswith("union ")
                      and _union_differs(guest, host, tag) is None)
        if not same_union and not _same_layout(guest, host, tag):
            return _copied_tag(guest, host, h, tag, around, name)
        # Nothing is copied and so nothing needs a length: the callee reads the
        # guest's own bytes, and reads as many of them as it likes.
        if RECORD:
            PLAIN[tag] = (_cxx_type(host, tag), host.p.layout[tag][0] // 8)
            SHAPE_USE[name].add(tag)
        return "p"

    if not _same_scalar_bytes(guest, host, gp, hp):
        # The one difference that is only a width: `long` and what is stored
        # as one, four bytes there and eight here, and CGFloat, a single there
        # and a double here. Those are copied, as a struct made of them is.
        if _widened(guest, host, gp, hp) is not None:
            return _copied_tag(guest, host, h, None, around, name)
        if gp != hp:
            raise Refusal("pointee differs between the two parses",
                          f"guest {gp}, host {hp}")
        raise Refusal(COPIED, f"{h} -- neither a struct nor a scalar that is "
                              f"only wider here")
    return "p"


# ------------------------------------------------------------- callbacks
#
# A function pointer or a block the guest hands over is guest code, and the
# host cannot branch to it: translated into this address space it is ARM32
# instructions. What the callee is given instead is a thunk of this host's --
# one per generated function, written by generated_marshal.h from the SDK's own
# type for the parameter -- which turns the arguments it is called with back
# into guest words and enters the guest through ObjCBridge::callGuestPointer.
#
# That is only sound where the thunk runs on the thread that made the call
# and while the call is still in progress. Guest code has one register file
# per guest thread and is entered from the thread that owns it; a thunk
# reached from a framework's own queue, or after the call that passed it has
# returned, has no guest to enter. So two questions decide a callback, and
# both are asked of the declaration:
#
# *Is it finished with when the call returns?* The header says so in one of
# two ways, and a callback it says neither about is refused:
#
#   * the parameter is CF_NOESCAPE or NS_NOESCAPE, which is the SDK's own
#     statement that the callee does not keep it;
#   * the function's name says the callback is what the call *does*: Apply,
#     Enumerate, Sort or Sorted, ForEach -- or `access`, in the lower-case
#     families (sec_, nw_) whose accessors run a block over what they hold
#     and answer whether there was anything. And not when the name also has
#     a word for keeping: Set, Add, Register, Install, Schedule and the rest
#     of KEEP_WORDS. A name with both is refused.
#
# *Can each argument be turned round?* The thunk converts host values to
# guest words, the opposite direction from everything else in this file, and
# that direction has fewer answers:
#
#   * a number is the same number, at the guest's width;
#   * a token becomes the handle it would be as a return value;
#   * a `void *` is turned round only as the context the guest passed in
#     beside the callback -- exactly one `void *` in the callback's own
#     parameters, exactly one in the function's after the callback, and that
#     one named as a context (CONTEXT_NAMES). The thunk hands the guest back
#     its own word and declines if the callee passed anything else;
#   * a `bool *` is one flag, which is copied to a cell the guest can reach
#     and copied back -- the `stop` of every enumeration;
#   * any other pointer is the callee's memory, at an address no guest word
#     holds, of a length nothing states: a `const char *key`, a
#     `const CGPathElement *`, a `const void *value` that is a token in one
#     collection and an address in the next. Refused, with the parameter
#     named.
#
# What the guest's function answers is a number or nothing. A struct either
# way, a second callback, or an unprototyped `()` is refused.
CALLBACK = "function pointer"

NOESCAPE = re.compile(r"\b(?:CF_NOESCAPE|NS_NOESCAPE)\b|\bnoescape\b")
SYNC_WORDS = {"apply", "enumerate", "sort", "sorted"}
KEEP_WORDS = {"set", "add", "register", "unregister", "install", "schedule",
              "async", "asynchronously", "animate", "request", "new",
              "instantiate", "prepare", "observe", "notify"}
# What a context is called, as one lower-case word with AudioToolbox's
# direction prefix off: `refCon`, `inClientData`, `info`.
CONTEXT_NAMES = {"context", "info", "refcon", "userdata", "userinfo",
                 "clientdata"}

# `const float (*)[2]`: a pointer to rows of a fixed length, which is the
# guest's own bytes read where they lie if the element is.
ARRAY_POINTER = re.compile(r"^(?P<elem>[A-Za-z_][\w ]*?) ?\(\*\)(?P<dims>(?:\[\d+\])+)$")

#   CALLBACKS      function name -> (which argument is the context or -1,
#                  whether a null callback is refused -- every one the SDK
#                  does not call _Nullable -- and the callback's own tags:
#                  its return and then its parameters)
#   CALLBACKS_MAC  the same as the macOS SDK declares it, which has to agree
#                  before the harness may have the entry
CALLBACKS: dict = {}
CALLBACKS_MAC: dict = {}


def _array_pointer_tag(guest: Model, host: Model, g: str, h: str,
                       *, is_return: bool) -> str:
    gm, hm = ARRAY_POINTER.match(g), ARRAY_POINTER.match(h)
    ge, he = guest.resolve(gm["elem"]), host.resolve(hm["elem"])
    if is_return:
        raise Refusal("pointer return that is not a token", h)
    if gm["dims"] != hm["dims"]:
        raise Refusal("the two parses disagree", f"guest {g}, host {h}")
    if not _same_scalar_bytes(guest, host, ge, he):
        raise Refusal(COPIED, f"{h} -- rows of a scalar the two sides do not "
                              f"store alike")
    return "p"


def _callback_parts(spelling: str):
    """`Ret (^)(A, B)` -> ('^', 'Ret', ['A', 'B']), or None if it is not that.

    The parameters are left as written, qualifiers and all: whether one is a
    token is asked of its spelling, exactly as it is for an argument.
    """
    t = NOESCAPE.sub(" ", spelling).strip()
    m = re.search(r"\(\s*([*^])\s*(?:_Nonnull|_Nullable|_Null_unspecified)?\s*\)\s*\(", t)
    if m is None or not t.endswith(")"):
        return None
    ret, inner = t[:m.start()].strip(), t[m.end():-1]
    if "(" in ret or "^" in ret or not ret:
        return None
    params, depth, cur = [], 0, ""
    for ch in inner:
        if ch in "(<[":
            depth += 1
        elif ch in ")>]":
            depth -= 1
            if depth < 0:
                return None
        if ch == "," and depth == 0:
            params.append(cur.strip())
            cur = ""
        else:
            cur += ch
    if depth != 0:
        return None
    if cur.strip():
        params.append(cur.strip())
    return m.group(1), ret, params


def _callback_nullable(written: str) -> bool:
    """Whether the SDK says the callback itself may be null.

    Asked of the callback's own declarator -- `(^ _Nullable)`, or the word
    after a typedef's name -- and not of the spelling at large, which carries
    the nullability of every parameter the callback takes. Only an outright
    `_Nullable` counts: a null callback the header says nothing about is one
    the callee calls through, as it is for one the header calls `_Nonnull`.
    """
    nullable = r"(?:_Nullable|__nullable)"
    if re.search(rf"\(\s*[*^]\s*{nullable}\s*\)", written):
        return True
    return "(" not in written and bool(re.search(rf"\b{nullable}\b", written))


def _synchronous(name: str, written: str) -> bool:
    """Whether the declaration says the callback is done with when the call
    returns. See the note above CALLBACK for what counts as saying."""
    if NOESCAPE.search(written):
        return True
    words = _name_words(name)
    if any(w in KEEP_WORDS for w in words):
        return False
    if any(w in SYNC_WORDS for w in words):
        return True
    if any(a == "for" and b == "each" for a, b in zip(words, words[1:])):
        return True
    return name == name.lower() and "access" in words


def _plain_void_pointer(m: Model, param) -> bool:
    spelling = param[0] if isinstance(param, tuple) else param
    return (not _is_token_spelling(m, spelling)
            and m.resolve(spelling) == "void *"
            and not _pointee_const(m, spelling))


def _callback_word(guest: Model, host: Model, gs: str, hs: str,
                   *, is_return: bool, what: str) -> str:
    """One parameter of the callback, or its return, in the direction a thunk
    converts it: a host value into guest words for a parameter, the guest's
    answer into a host value for the return."""
    def no(why: str) -> Refusal:
        return Refusal(CALLBACK, f"{what} -- {why}")

    g, h = guest.resolve(gs), host.resolve(hs)
    tg, th = _is_token_spelling(guest, gs), _is_token_spelling(host, hs)
    if tg or th:
        if not (tg and th):
            raise Refusal("the two parses disagree", f"guest {gs}, host {hs}")
        if is_return:
            raise no("the guest's function answers with an object, and "
                     "nothing says who owns it")
        return "h"
    if "__vector_size__" in g or "__vector_size__" in h:
        raise no(f"`{hs}` is a vector")
    if "(" in g or "(" in h or "^" in g or "^" in h:
        raise no(f"`{hs}` is a callback of its own")
    gk, hk = guest.kind(g), host.kind(h)
    if gk == "ptr" and hk == "ptr":
        gp, hp = guest.pointee(g), host.pointee(h)
        if gp.endswith("*") or hp.endswith("*"):
            raise no(f"`{hs}` is a pointer to a pointer")
        opaque = ((hp.startswith(("struct ", "union "))
                   and _is_opaque(host, hp.split(None, 1)[1]))
                  or _is_objc_interface(host, hp))
        if is_return:
            raise no(f"the guest's function answers with `{hs}`, which is its "
                     f"own address or a token and the type does not say which")
        if opaque:
            return "h"
        if gp == "void" and hp == "void":
            if _pointee_const(host, hs):
                raise no("it is handed a `const void *`, which is a token in "
                         "one collection and an address in the next")
            return "x"
        if gp == "_Bool" and hp == "_Bool" and not _pointee_const(host, hs):
            return "o"
        raise no(f"it is handed `{hs}`, memory of the callee's at an address "
                 f"no guest word holds and of a length nothing states")
    if gk == "other" or hk == "other":
        if g.startswith(("struct ", "union ")) or h.startswith(("struct ", "union ")):
            raise no(f"`{hs}` is a struct by value, and a thunk has no shape "
                     f"to turn one round with")
        raise no(f"`{hs}` is a type this does not understand")
    return _scalar_tag(guest, host, g, h)


def _callback_tag(guest: Model, host: Model, g_type: tuple, h_type: tuple,
                  *, name: str, around: Around | None) -> str:
    """'k' for a function pointer and 'K' for a block, with what the thunk
    needs to know recorded beside the function's name -- or a Refusal."""
    (g_spell, g_sugar), (h_spell, h_sugar) = g_type, h_type
    shown = re.sub(r"\s+", " ", h_spell).strip()
    gparts, hparts = _callback_parts(g_sugar), _callback_parts(h_sugar)
    kept = Refusal(CALLBACK,
                   f"{shown} -- kept: the callee may call it later, from a "
                   f"thread of its own, and nothing in the name or the "
                   f"declaration says otherwise")
    if around is None or gparts is None or hparts is None:
        # A type with an attribute of its own on the end (AURenderCallback is
        # CA_REALTIME_API) is not taken apart here. None of them is a callback
        # the header calls finished, so that is still the reason.
        if around is not None and not _synchronous(name, h_spell):
            raise kept
        raise Refusal(CALLBACK, f"{shown} -- a function type this cannot read")
    (g_kind, g_ret, g_params), (kind, h_ret, h_params) = gparts, hparts
    if not h_params or any("..." in p for p in h_params):
        raise Refusal(CALLBACK, f"{shown} -- declared without a prototype, so "
                                f"nothing says what it is called with")
    if not _synchronous(name, h_spell):
        raise kept
    if g_kind != kind or len(g_params) != len(h_params):
        raise Refusal("the two parses disagree", f"guest {g_sugar}, host {h_sugar}")
    if h_params == ["void"]:
        g_params, h_params = [], []
    tags = ["v" if canon(h_ret) == "void" else
            _callback_word(guest, host, g_ret, h_ret, is_return=True, what=shown)]
    for gp, hp in zip(g_params, h_params):
        tags.append(_callback_word(guest, host, gp, hp, is_return=False, what=shown))
    context = -1
    handed = [i for i, t in enumerate(tags[1:]) if t == "x"]
    if handed:
        mine = [j for j, (gp, hp) in enumerate(zip(around.g_params, around.h_params))
                if j != around.at and _plain_void_pointer(guest, gp)
                and _plain_void_pointer(host, hp)]
        named = (around.names[mine[0]] if len(mine) == 1
                 and mine[0] < len(around.names) else "")
        if (len(handed) != 1 or len(mine) != 1 or mine[0] < around.at
                or "".join(_name_words(named)) not in CONTEXT_NAMES):
            raise Refusal(CALLBACK,
                          f"{shown} -- it is handed a `void *`, and the call has "
                          f"no one argument after the callback that is plainly "
                          f"the context it would be")
        context = mine[0]
    rec = (context, not _callback_nullable(h_spell), "".join(tags))
    (CALLBACKS if RECORD else CALLBACKS_MAC)[name] = rec
    return "K" if kind == "^" else "k"


# ------------------------------------------------- pointees that are copied
#
# What used to end in "it has to be copied, and nothing says how long". Two
# questions were folded into that sentence and they have different answers.
#
# *How to copy* is in the declarations. Clang's record layout for the guest
# says where every field lies over there; the member's name is all this host's
# compiler needs to find it here; and the pair of declarations says what each
# field is -- the same bytes, a `long` that is four and eight, a pointer into
# the guest's memory, a token. _mirror reads a struct into exactly that, and
# the emitted Mirror<T> in the generated file is nothing but that list. A
# struct it cannot say this about -- a union, a bit-field, a function pointer,
# a trailing `[1]` that stands for as many as some other field says -- is
# refused with the field named.
#
# *How long* is the question the signature often does not answer, and it is
# the one a wrong answer to is silent: a copy of one element handed to a
# callee that writes two hundred and fifty-six is this host's heap written
# past its end. So the length is taken from the signature where the signature
# says it and nowhere else. See _run_length for exactly what counts as saying.
COPIED = "pointee is not laid out the same"

# How many copied pointees one call can have; Frame::kMirrors in generated_marshal.h
# is the same number and invoke() asserts it from the tags.
MIRRORS_MAX = 8

#   MIRRORS     tag -> what _mirror read, for every struct an emitted entry
#               needs a Mirror specialisation for
#   MIRROR_USE  function name -> the tags it needs, as SHAPE_USE is for shapes
MIRRORS: dict = {}
MIRROR_USE: dict = collections.defaultdict(set)
_MIRROR_MEMO: dict = {}


def _copied_tag(guest: Model, host: Model, h: str, tag: str | None,
                around: Around | None, name: str) -> str:
    """The tag for a pointer whose pointee is copied: `tag` names the struct,
    or is None for a widened scalar.

    Lower case for a pointer to const, which is copied in; upper case for one
    the callee may write through, which is copied in and copied back. The
    letter is the length -- see _run_length.
    """
    if around is None:
        raise Refusal(COPIED, f"{h} -- only a parameter is copied")
    if tag is None:
        desc, kind = None, "scalar"
    else:
        desc = _mirror(guest, host, tag)
        # A struct that holds pointers describes memory rather than being it:
        # a vImage_Buffer, a DSPSplitComplex. That matters to the length, and
        # it decides the direction outright.
        kind = "holder" if desc["addr"] else "value"
        if desc["addr"] and not around.const:
            # The callee may store a pointer of its own in the field, and what
            # it stores is a host address: vImageBuffer_Init allocates `data`.
            # No guest word holds one. Nothing in the signature says which
            # functions do this, so every pointer to non-const is taken to.
            raise Refusal(COPIED,
                          f"{h} -- a pointer field the callee may set to host "
                          f"memory, behind a pointer that is not to const")
    length = _run_length(guest, host, around, kind, h)
    if desc is not None:
        if RECORD:
            _record_mirror(guest, host, tag, name)
        else:
            # The macOS pass: the emitted Mirror is the one read against the
            # iOS host, so this SDK has to describe the struct the same way or
            # the harness cannot have the entry.
            have = MIRRORS.get(tag)
            if have is None or (have["size"], have["fields"]) != (desc["size"],
                                                                  desc["fields"]):
                raise Refusal(COPIED, f"{h} -- the macOS SDK lays it out its own way")
    letter = {"one": "m", "after": "a", "before": "b"}[length]
    return letter if around.const else letter.upper()


def _record_mirror(guest: Model, host: Model, tag: str, name: str) -> None:
    desc = _mirror(guest, host, tag)
    for t in {tag} | desc["deps"]:
        MIRRORS[t] = _mirror(guest, host, t)
        MIRROR_USE[name].add(t)
    # What an addr field points at is read where it lies, so it needs the
    # SameBytes statement a pointer argument to it would have needed.
    for t in desc["plain"]:
        PLAIN[t] = (_cxx_type(host, t), host.p.layout[t][0] // 8)
        SHAPE_USE[name].add(t)


# ---- how long
#
# One element, unless the signature says how many. That is the rule the
# Objective-C path already keeps for a struct behind a pointer, and for a C
# function it is right far more often than not: an out-parameter, an optional
# transform, a buffer description. But "more often than not" is not what this
# file is allowed to act on, because the two mistakes are not alike. A run
# taken for one element is a callee writing past a one-element copy -- this
# host's heap, silently. So one element is assumed only where the declaration
# gives no sign of a run, and every sign of one that the SDK's own naming
# carries is read:
#
#   * a count beside it. The integer parameter immediately after the pointer
#     (or immediately before it) whose name says it counts *this* pointer's
#     elements: `count` alone after it, or a counting word -- count, num,
#     number, max, entries -- around the pointer's own name: `tags, tagCount`;
#     `numSampleTimingEntries, sampleTimingArray`; `positions, maxPositions`.
#     Then the run is that long, and that is the only way a run is ever
#     copied. A name that counts something else does not match --
#     `inNumberFrames, ioTimeStamp` is one timestamp -- and neither does a
#     size in bytes, which has no counting word in it.
#   * a plural or a collective name with no such count: `srcs`, `ranges`,
#     `advancesBuffer`, `histogram`. Refused: it is a run and nothing says how
#     long.
#   * a name the header reserved for itself, or none: `__I`, `__C`. vDSP names
#     every parameter this way, vectors and scalars alike, so the name says
#     nothing and the pointee is as likely a vector as not. Refused for a
#     scalar or a plain struct.
#   * a scalar behind a pointer to const. Nobody passes one `long` by address
#     to have it read; `const CGFloat *decode` is a run whose length is in the
#     colour space. Refused.
#
# A struct that holds pointers is the exception to the last two, and only to
# those: a `const vImage_Buffer *` or a `const DSPSplitComplex *__A` is not a
# run of pixels or samples, it is the one description of where they are, and
# the stride after a split-complex walks what it points at. A plural name
# still refuses it -- vImageConvert_AnyToAny takes `srcs` and `dests`, and how
# many is in the converter.
COUNT_WORDS = {"count", "num", "number", "max", "entries"}
# Trailing words that say what a parameter is for rather than what it is.
NAME_SUFFIXES = {"out", "ptr", "array", "buffer", "list"}
RUN_WORDS = {"array", "buffer", "buf", "list", "table"}
# And the words that mean a run when what is pointed at is a bare number.
SCALAR_RUN_WORDS = RUN_WORDS | {
    "histogram", "vector", "matrix", "values", "lut", "map", "kernel", "data",
    "coefficients", "temporary", "temp", "tmp", "workspace", "scratch",
}
# Words that end in `s` and are one thing.
SINGULAR = ("ss", "us", "is", "options", "params", "parameters", "flags",
            "bounds", "insets", "settings")


def _name_words(name: str) -> list[str]:
    """`inNumParamEvents` -> [num, param, events]: the name in its words, with
    the direction prefix AudioToolbox puts on everything taken off."""
    parts = re.findall(r"[A-Z]+(?![a-z])|[A-Z]?[a-z]+|\d+", name.replace("_", " "))
    words = [w.lower() for w in parts]
    if len(words) > 1 and words[0] in ("in", "out", "io"):
        words = words[1:]
    return words


def _stem(words: list[str]) -> list[str]:
    """What a name is *of*: its words without the trailing ones that only say
    how it is passed, and without the plural."""
    w = list(words)
    while len(w) > 1 and w[-1] in NAME_SUFFIXES:
        w.pop()
    if w and w[-1].endswith("s") and not w[-1].endswith(SINGULAR[:3]):
        w[-1] = w[-1][:-1]
    return w


def _counts(count_name: str, pointer_name: str, *, bare: bool) -> bool:
    """Whether an integer's name says it is how many `pointer_name` holds."""
    cw = _name_words(count_name)
    if not any(w in COUNT_WORDS for w in cw):
        return False
    core = _stem([w for w in cw if w not in COUNT_WORDS and w != "of"])
    if not core:
        # `count` and nothing else, which can only mean the thing beside it.
        return bare and cw == ["count"]
    return bool(pointer_name) and core == _stem(_name_words(pointer_name))


def _says_run(name: str, kind: str) -> bool:
    words = _name_words(name)
    while len(words) > 1 and words[-1] in ("out", "ptr"):
        words.pop()
    if not words:
        return False
    last = words[-1]
    if last.endswith("s") and not last.endswith(SINGULAR):
        # A count is plural and is one number: `numCiphers`, `tagCount`.
        return not any(w in COUNT_WORDS for w in words)
    if kind == "holder":
        return False
    return last in (SCALAR_RUN_WORDS if kind == "scalar" else RUN_WORDS)


def _run_length(guest: Model, host: Model, around: Around, kind: str,
                h: str) -> str:
    """'one', 'after' or 'before' -- or a Refusal saying what was missing."""
    at, names = around.at, around.names
    mine = names[at] if at < len(names) else ""

    def count_at(j: int) -> bool:
        if not 0 <= j < len(around.g_params):
            return False
        g = guest.resolve(around.g_params[j][0])
        hh = host.resolve(around.h_params[j][0])
        return (guest.kind(g) == "int" and host.kind(hh) == "int"
                and guest.size(g) == 4)

    if count_at(at + 1) and _counts(names[at + 1], mine, bare=True):
        return "after"
    if count_at(at - 1) and _counts(names[at - 1], mine, bare=False):
        return "before"
    if _says_run(mine, kind):
        raise Refusal(COPIED, f"{h} `{mine}` -- the name says a run, and no "
                              f"count beside it says how long")
    if kind == "holder":
        return "one"
    if not mine or mine.startswith("__"):
        raise Refusal(COPIED, f"{h} `{mine}` -- one or a run, and a name the "
                              f"header keeps to itself does not say which")
    if kind == "scalar" and around.const:
        raise Refusal(COPIED, f"{h} `{mine}` -- a number read through a pointer "
                              f"is a run, and nothing says how long")
    return "one"


def _pointee_const(m: Model, spelling: str, depth: int = 0) -> bool:
    """Whether a pointer type, as written, points at something const.

    `const vImage_Buffer *` says the callee only reads, and that is the whole
    of what decides whether a copy is written back. Followed through typedefs
    on both levels, because `typedef const struct X *XRef` hides it in one
    place and `typedef const X CX; CX *` in another.
    """
    t = QUALIFIERS.sub(" ", spelling)
    t = re.sub(r"\s+", " ", t).strip()
    # The pointer's own qualifier, which says nothing about the pointee.
    t = re.sub(r"\*\s*const$", "*", t).strip()
    if depth > 16:
        return False
    if t.endswith("*"):
        return _is_const(m, t[:-1].strip(), depth + 1)
    base = m.p.typedefs.get(canon(t))
    return _pointee_const(m, base, depth + 1) if base is not None else False


def _is_const(m: Model, t: str, depth: int = 0) -> bool:
    if depth > 16:
        return False
    if "*" in t:
        return t.rstrip().endswith("const")
    if re.search(r"\bconst\b", t):
        return True
    base = m.p.typedefs.get(canon(t))
    return _is_const(m, base, depth + 1) if base is not None else False


def _widened(guest: Model, host: Model, g: str, h: str) -> str | None:
    """'n' or 'c' for a scalar that differs only by the width this host gives
    it, and None for everything else.

    The host side is checked by name as well as by size, because the C++ that
    converts it is chosen by the host type: Mirror is written for `long`,
    `unsigned long`, an enumeration stored as one of them, and `double`.
    """
    try:
        t = _scalar_tag(guest, host, g, h)
    except Refusal:
        return None
    if t == "c":
        return "c" if h == "double" and g == "float" else None
    if t != "n" or guest.size(g) != 4:
        return None
    stored = h
    if h.startswith("enum "):
        fixed = host.p.enums.get(h[len("enum "):])
        stored = host.resolve(fixed) if fixed else "int"
    if stored not in ("long", "unsigned long"):
        return None
    # Widening by sign or by zero is decided by the host type, so the guest's
    # has to agree about which.
    return "n" if _is_signed(guest, g) == _is_signed(host, h) else None


def _dims(t: str) -> tuple[str, int | None]:
    """`float[4][4]` -> (`float`, 16); a missing bound answers None."""
    at = t.find("[")
    if at <= 0:
        return t, 1
    n = 1
    for d in re.findall(r"\[(\d*)\]", t[at:]):
        if not d:
            return t[:at].strip(), None
        n *= int(d)
    return t[:at].strip(), n


def _ends_in_run(m: Model, t: str, depth: int = 0) -> bool:
    """Whether a field's type is, or ends in, `x[1]` standing for many.

    Through nested structs, because ExtendedNoteOnEvent ends in a
    MusicDeviceNoteParams and it is that struct's last field which is the run.
    """
    element, count = _dims(t)
    if "[" in t:
        return count is None or count <= 1
    if depth > 4 or not element.startswith("struct "):
        return False
    fields = m.p.fields.get(element.split(None, 1)[1])
    if not fields:
        return False
    return _ends_in_run(m, _resolve_field(m, fields[-1][1]), depth + 1)


def _mirror(guest: Model, host: Model, tag: str, depth: int = 0) -> dict:
    """One struct as the list of fields a copy is made from, or a Refusal.

    Each field is (how, guest offset, guest size, member name), and `how` is
    one of the four things MirrorIn and MirrorOut in generated_marshal.h can do:

      same   the bytes mean the same on both sides
      conv   a widened scalar, a nested struct with a mirror of its own, or an
             array of either
      addr   a pointer into guest memory
      token  a CoreFoundation or Objective-C object

    Offsets and sizes are the guest's, in bytes, and are the only numbers
    written down; where the member is on this host is its compiler's business.
    """
    key = (id(host), tag)
    got = _MIRROR_MEMO.get(key)
    if got is None:
        try:
            got = _mirror_read(guest, host, tag, depth)
        except Refusal as r:
            got = r
        _MIRROR_MEMO[key] = got
    if isinstance(got, Refusal):
        raise got
    return got


def _mirror_read(guest: Model, host: Model, tag: str, depth: int) -> dict:
    def no(why: str):
        return Refusal(COPIED, f"{tag}: {why}")

    gf, hf = guest.p.fields.get(tag), host.p.fields.get(tag)
    gl = guest.p.layout.get(tag)
    if gf is None or hf is None:
        if tag in host.p.unions or tag in guest.p.unions:
            raise no(_union_differs(guest, host, tag)
                     or "a union, which is copied whole or not at all")
        if tag in guest.p.defined and tag in host.p.defined:
            raise no("a bit-field, which the two sides do not pack alike and "
                     "whose place in its word is not in its type")
        raise no("a record with no definition this read, and so no layout to "
                 "copy from")
    if gl is None or host.p.layout.get(tag) is None or depth > 4:
        raise no("no record layout was read for it")
    if not gf or len(gf) != len(hf) or len(gl[2]) != len(gf):
        raise no("the two parses do not list the same fields")

    fields, deps, plain = [], set(), set()
    writable, tokens, addr = True, False, False
    end = 0
    for i, ((gn, gw, gs), (hn, hw, hs)) in enumerate(zip(gf, hf)):
        if not gn or gn != hn:
            raise no("a member with no name, which nothing here can reach")
        if gl[2][i] % 8:
            raise no(f"`{gn}` does not start on a byte")
        off = gl[2][i] // 8
        g, h = _resolve_field(guest, gw), _resolve_field(host, hw)
        if "unnamed" in g or "anonymous" in g:
            raise no(f"`{gn}` is a union or a struct with no name, which has "
                     f"no layout of its own to read")
        if g != _resolve_field(guest, gs) or h != _resolve_field(host, hs):
            raise no(f"`{gn}` is a type this cannot walk down to its bytes")
        (ge, gcount), (he, hcount) = _dims(g), _dims(h)
        if gcount is None or gcount != hcount:
            raise no(f"`{gn}` is an array with no bound, or with two")
        # The idiom for a struct that is really a header and a run: a last
        # field declared as one element (or none) that stands for as many as
        # another field counts. A copy of the declared struct would be a copy
        # of the header and the first element only.
        if i == len(gf) - 1 and _ends_in_run(guest, g):
            raise no(f"`{gn}` ends in a run whose length the struct itself "
                     f"carries, so one struct is not one size")
        if "(" in he or "^" in he or "(" in ge or "^" in ge:
            raise no(f"a function pointer field (`{gn}`), which needs a way "
                     f"back into the guest")
        if ge.endswith("*") or he.endswith("*"):
            if not (ge.endswith("*") and he.endswith("*")):
                raise no(f"`{gn}` is a pointer in one parse only")
            if "[" in g:
                raise no(f"`{gn}` is an array of pointers")
            size = 4
            gp, hp = guest.pointee(ge), host.pointee(he)
            if (_is_token_spelling(host, hw)
                    or (hp.startswith(("struct ", "union "))
                        and _is_opaque(host, hp.split(None, 1)[1]))
                    or _is_objc_interface(host, hp)):
                fields.append(("token", off, size, gn))
                tokens = True
            elif hp.endswith("*") or gp.endswith("*"):
                raise no(f"`{gn}` points at a pointer, and nothing says how many")
            else:
                # What it points at is read by the callee where it lies, so it
                # has to pass the test a pointer argument passes: bytes, or
                # something both sides lay out alike.
                if hp.startswith(("struct ", "union ")):
                    inner = hp.split(None, 1)[1]
                    if gp != hp or not _same_layout(guest, host, inner):
                        raise no(f"`{gn}` points at a struct the two sides lay "
                                 f"out differently")
                    plain.add(inner)
                elif not _same_scalar_bytes(guest, host, gp, hp):
                    raise no(f"`{gn}` points at a scalar of a different width")
                fields.append(("addr", off, size, gn))
                writable, addr = False, True
        elif ge.startswith(("struct ", "union ")) or he.startswith(("struct ", "union ")):
            if ge != he:
                raise no(f"`{gn}` is a different struct in each parse")
            inner = he.split(None, 1)[1]
            if _same_layout(guest, host, inner) or (
                    he.startswith("union ")
                    and _union_differs(guest, host, inner) is None):
                size = guest.p.layout[inner][0] // 8 * gcount
                fields.append(("same", off, size, gn))
            else:
                try:
                    sub = _mirror(guest, host, inner, depth + 1)
                except Refusal as r:
                    raise no(f"`{gn}` -- {r.detail}") from None
                size = sub["size"] * gcount
                fields.append(("conv", off, size, gn))
                deps.add(inner)
                deps |= sub["deps"]
                plain |= sub["plain"]
                writable = writable and sub["writable"]
                tokens = tokens or sub["tokens"]
                addr = addr or sub["addr"]
        else:
            if _same_scalar_bytes(guest, host, ge, he):
                size = guest.size(ge) * gcount
                fields.append(("same", off, size, gn))
            elif _widened(guest, host, ge, he) is not None:
                size = 4 * gcount
                fields.append(("conv", off, size, gn))
            else:
                raise no(f"`{gn}` is a scalar no rule here converts")
        # Each field has to begin where the last one ended, give or take
        # padding, and padding is never as much as the struct's own alignment.
        # A wider gap is bytes no field named -- which is this reading of the
        # struct being wrong, and is not something to copy around.
        if off < end or off - end >= max(gl[1] // 8, 1):
            raise no(f"`{gn}` is not where the field before it ends")
        end = off + size
    if gl[0] % 8 or end > gl[0] // 8 or gl[0] // 8 - end >= max(gl[1] // 8, 1):
        raise no("its fields do not account for its size")
    return {"spelling": _cxx_type(host, tag), "size": gl[0] // 8,
            "fields": fields, "deps": deps, "plain": plain,
            "writable": writable, "tokens": tokens, "addr": addr}


def _same_scalar_bytes(guest: Model, host: Model, gp: str, hp: str) -> bool:
    """Whether the two declarations of a pointee mean the same bytes.

    Not the same spelling. `UInt32` is `unsigned long` in the guest's headers
    and `unsigned int` here -- MacTypes has said so since the SDK had a 64-bit
    half -- and the bytes behind the pointer are the same four either way. That
    difference alone accounted for forty-five refusals whose reason read
    "pointee differs between the two parses", which was true and beside the
    point.

    What is not the same is CGFloat, four bytes there and eight here. That one
    has to be copied -- see _widened and _copied_tag -- and it is the reason
    this asks the question at all rather than letting the C++ side decide,
    because over there a `double *` looks exactly like any other pointer to a
    type it knows the size of.
    """
    if hp in SAME_BYTES and gp == hp:
        return True
    # The same spelling is not yet the same bytes: `long` is spelled alike and
    # is four bytes there and eight here, and so is an enumeration stored as
    # one. An enumeration over `int` or UInt32 falls through to the comparison
    # below and passes it, which is what it should always have done -- forty
    # `SSLProtocol *` and `AudioUnitRenderActionFlags *` parameters were
    # refused as "not laid out the same" for being four bytes on both sides.
    gk, hk = guest.kind(gp), host.kind(hp)
    if gk != "int" or hk != "int":
        return False
    gs, hs = guest.size(gp), host.size(hp)
    if gs is None or gs != hs:
        return False
    return _is_signed(guest, gp) == _is_signed(host, hp)


def _is_signed(m: Model, t: str) -> bool:
    if t.startswith("enum "):
        fixed = m.p.enums.get(t[len("enum "):])
        return _is_signed(m, m.resolve(fixed)) if fixed else True
    return t in SIGNED


def _same_layout(guest: Model, host: Model, tag: str, depth: int = 0) -> bool:
    """Whether a struct occupies the same bytes in the same order on both sides.

    Two questions, and both have to be asked. Clang's own record layout says
    where the fields sit, which is what catches `struct { UInt32 a; Float64 b; }`
    -- twelve bytes in the guest and sixteen here, because armv7 aligns a
    64-bit field to four. The field types say what those bytes mean, which is
    what catches a pointer field of the same width as an integer one, and it is
    asked of every field rather than inferred from the sizes matching.

    A union or a bit-field has no entry in `fields` at all, so it answers no
    here without a special case: neither can be compared field by field, and
    "cannot be compared" is the same answer as "does not match".
    """
    gl, hl = guest.p.layout.get(tag), host.p.layout.get(tag)
    # Size and offsets, not alignment. armv7 gives a struct holding a double
    # four-byte alignment where arm64 gives it eight, and that is a statement
    # about where the *guest* chose to put it -- which is the guest's business,
    # and which this host reads at whatever address it was given exactly as it
    # already does for every `double *` argument.
    if gl is None or hl is None or depth > 4:
        return False
    if gl[0] != hl[0] or gl[2] != hl[2]:
        return False
    gf, hf = guest.p.fields.get(tag), host.p.fields.get(tag)
    if gf is None or hf is None or len(gf) != len(hf) or len(gf) != len(gl[2]):
        return False
    for (gn, gw, gs), (hn, hw, hs) in zip(gf, hf):
        if gn != hn:
            return False
        g, h = _resolve_field(guest, gw), _resolve_field(host, hw)
        if g != _resolve_field(guest, gs) or h != _resolve_field(host, hs):
            return False
        g, h = _element(g), _element(h)
        if g.startswith(("struct ", "union ")) or h.startswith(("struct ", "union ")):
            if g != h or not _same_layout(guest, host, g.split(None, 1)[1], depth + 1):
                return False
            continue
        if g.endswith("*") or h.endswith("*") or "(" in h or "^" in h:
            return False
        if not _same_scalar_bytes(guest, host, g, h):
            return False
    return True


def _resolve_field(m: Model, spelling: str) -> str:
    """A field's type walked down like any other, through an array bound.

    `size_t[8]` is not a typedef and so resolve() leaves it alone, while
    clang's own desugaring of the same field says `unsigned long[8]` -- and a
    field whose two spellings resolve differently reads everywhere as one that
    was not understood. vImage_YpCbCrToARGB is `uint8_t opaque[128]` and was
    refused as "not laid out the same" for that alone.
    """
    t = canon(spelling)
    at = t.find("[")
    if at <= 0 or "(" in t:
        return m.resolve(spelling)
    return m.resolve(t[:at]) + t[at:].replace(" ", "")


def _element(t: str) -> str:
    """`unsigned char[16]` -> `unsigned char`. The count is already accounted
    for by the layout comparison; what is left to check is what one element
    is."""
    at = t.find("[")
    return t[:at].strip() if at > 0 else t


def _slot_tag(guest: Model, host: Model, gp: str, hp: str,
              *, is_return: bool, name: str) -> str:
    """A pointer to a pointer, which is only ever bridged when it holds a token.

    The guest's slot is four bytes and this host's is eight, so the two cannot
    be the same memory: something has to be copied in and copied back, and the
    only thing that can be is a handle. That is what most of this group is --
    `CFErrorRef *`, `CMFormatDescriptionRef *`, the second answer a hundred
    Create and Copy functions give -- and what it is not is an array, because
    one slot is all that is copied.

    So the length question is still the question, and it is answered the same
    way it is for `const void *`: by refusing the CoreFoundation collections,
    where a pointer to a pointer is a run of them and the caller's own count
    argument says how many. CFTreeGetChildren is the one that matters, and it
    is a CFTree.

    A pointee that is not a token stays refused, and that is not a formality:
    `char **`, `void **` and `AudioStreamPacketDescription **` each hand back
    something whose length is somewhere else in the call, and one of them is a
    host address the guest could not use if it had it.
    """
    if is_return:
        raise Refusal("pointer return that is not a token", f"{hp} *")
    if gp != hp:
        raise Refusal("the two parses disagree", f"guest {gp} *, host {hp} *")
    gi, hi = guest.pointee(gp), host.pointee(hp)
    if gi.endswith("*") or hi.endswith("*"):
        raise Refusal("pointer to pointer", f"{hp} *")
    token = ((hi.startswith(("struct ", "union "))
              and _is_opaque(host, hi.split(None, 1)[1]))
             or _is_objc_interface(host, hi))
    if not token:
        raise Refusal("pointer to pointer", f"{hp} *")
    if name.startswith(VOID_IS_A_VALUE):
        raise Refusal(
            "void* that is an element, not a buffer",
            "a CoreFoundation collection is handed a run of these and its own "
            "count argument says how many")
    return "H"


def _is_opaque(host: Model, tag: str) -> bool:
    """A struct tag that is named somewhere and defined nowhere.

    Both halves matter. `struct CGContext` is declared by the typedef that
    makes CGContextRef and never defined, which is the CF/CG idiom for an
    object -- a token. But `typedef struct { ... } NSDecimal;` is an *anonymous*
    struct, and clang prints its type as `struct NSDecimal` all the same: the
    tag was never declared, so asking only whether it was defined says opaque
    about a struct whose bytes the guest holds. Twenty-three of those reached
    the compiler, which refused every one.
    """
    return tag in host.p.declared and tag not in host.p.defined


def _is_objc_interface(host: Model, pointee: str) -> bool:
    """`NSString`, as against `struct CGContext` or `int`.

    An Objective-C object pointer is a token exactly as a CF one is, and the
    C++ side reaches the same conclusion by the same route: sizeof an interface
    type is not a thing this ABI has.
    """
    return pointee in host.p.interfaces


def _is_token_spelling(m: Model, spelling: str, depth: int = 0) -> bool:
    """Whether a spelling is a name for something native rather than memory.

    `id` and `Class` are pointers the desugaring hides completely, and
    CFTypeRef's desugaring says `const void *`, which is the one spelling this
    file otherwise treats as a buffer. Walked down the typedef chain because
    CFPropertyListRef is spelled in terms of CFTypeRef and CMBufferRef in terms
    of that.
    """
    t = canon(spelling)
    if t in ("id", "Class"):
        return True
    if t in TOKEN_TYPEDEFS:
        return True
    if depth > 16:
        return False
    base = m.p.typedefs.get(t)
    return _is_token_spelling(m, base, depth + 1) if base is not None else False


def _has_callback(tags: str) -> bool:
    return "k" in tags or "K" in tags


def plan(guest: Model, host: Model, name: str) -> str:
    """The tag string for one function, or a Refusal saying why not."""
    gd, hd = guest.p.decls.get(name), host.p.decls[name]
    if gd is None:
        raise Refusal("not declared for the guest's architecture", name)
    if hd.unavailable or gd.unavailable:
        raise Refusal("unavailable on this target", name)
    if hd.varargs or gd.varargs:
        raise Refusal("varargs", hd.name)
    if len(gd.params) != len(hd.params):
        raise Refusal("the two parses disagree", "different argument counts")

    tags = []
    if canon(hd.ret) == "void":
        tags.append("v")
    else:
        tags.append(tag_for(guest, host, gd.ret, hd.ret, is_return=True, name=name))
    for i, (g_spell, h_spell) in enumerate(zip(gd.params, hd.params)):
        tags.append(tag_for(guest, host, g_spell, h_spell,
                            is_return=False, name=name,
                            around=Around(i, hd.names, gd.params, hd.params)))
    if name in AN_OBJECT:
        tags = ["N" if t == "p" else t for t in tags]
    # A copy of nothing. generated_marshal.h refuses a null token in the first
    # position because that is the object a function is about -- but a
    # creation function's first position is its allocator, and a null one is
    # how every CF creation is called, so the source of CFArrayCreateMutableCopy
    # is argument three and passed straight through. A guest that hands it the
    # null array the address book's refusal answers has __CF_IS_OBJC take the
    # launcher down. The name says which token is the one being copied, and
    # none of these copies NULL: the first token after the allocator.
    first = hd.params[0] if hd.params else ""
    first = first[0] if isinstance(first, tuple) else first
    if re.search(r"Create(?:Mutable)?Copy", name) and canon(first) == "CFAllocatorRef":
        for i in range(2, len(tags)):
            if tags[i] == "h":
                tags[i] = "N"
                break
    # And the other way about: a null the SDK itself says may stand first. A
    # pattern's colour space is made of no base for a pattern that brings its
    # own colours, and a source of images that is still arriving of no options.
    # A tag of its own, as 'h' is also a header that says nothing.
    if len(tags) > 1 and tags[1] == "h" and NULLABLE.search(first) and name.lstrip("_") not in NULL_STOPS_IT:
        tags[1] = "o"
    out = "".join(tags)
    # A `void *` whose type another argument names. See
    # TYPED_BY_ANOTHER_ARGUMENT: a name there is refused for that reason, a
    # name in PLAIN_BESIDE_A_CODE was read and is generated, and any other a
    # code stands beside is refused until it is one or the other.
    if name in TYPED_BY_ANOTHER_ARGUMENT:
        raise Refusal(TYPED, TYPED_BY_ANOTHER_ARGUMENT[name])
    code = _typed_elsewhere(hd, tags)
    if code and name not in PLAIN_BESIDE_A_CODE:
        raise Refusal(TYPED, f"a `void *` beside {code}, which nobody has read: name it "
                             f"in TYPED_BY_ANOTHER_ARGUMENT or PLAIN_BESIDE_A_CODE")
    if out.count("k") + out.count("K") > 1:
        raise Refusal(CALLBACK, "two callbacks in one call, and a frame keeps "
                                "one")
    if ("k" in out or "K" in out) and out[0] == "s":
        raise Refusal(CALLBACK, "a callback beside a struct returned by value, "
                                "which no function here has needed yet")
    if sum(out.count(c) for c in "mMaAbB") > MIRRORS_MAX:
        raise Refusal(COPIED, f"{sum(out.count(c) for c in 'mMaAbB')} copied "
                              f"pointees, and a frame keeps {MIRRORS_MAX}")
    if out.count("H") > SLOTS:
        # The frame carries the token slots and it carries a fixed number of
        # them. generated_marshal.h asserts the same bound, so this is what keeps a
        # sixth out-parameter from being a build failure instead of a refusal.
        raise Refusal("pointer to pointer",
                      f"{out.count('H')} token out-parameters, and a frame "
                      f"holds {SLOTS}")
    return out


# ------------------------------------------------- what is already answered
def _guard_answers(text: str, at: int) -> bool:
    """Whether the `if` this prefix compare guards goes on to answer anything.

    The compare is two different things in these sources and only one of them
    is a claim. `if (sym.compare(0, 8, "_SecItem") == 0) { ... r.handled = true;
    return r; }` answers whatever arrives under that prefix. But libc_bridge's
    printf chain writes `if (sym.compare(0, 3, "___") == 0) a.next();` in the
    middle of a call it is already handling -- that asks whether the name is
    the _chk form, so that two extra arguments are stepped over -- and reading
    it as a claim on the whole `___` family is how ___fpclassifyd and
    ___fpclassifyf came to sit in the refusal list under `claimed by ___*`
    while a guest's libswiftCore imported both and nothing answered
    either. The GL tracer's `if (trace() && sym.compare(0, 3, "_gl") == 0)`
    is the same mistake from the other end: it logs and falls through.

    So the test is whether the guarded statement answers -- which is the
    difference itself and not a proxy for it. Only asked of a compare that
    really is an `if` condition; anywhere else -- `const bool from_time =
    sym.compare(0, 6, "_ctime") == 0;`, which picks one behaviour inside a
    block that answers by name -- the generous reading stands, because
    over-claiming costs a name in this list and under-claiming would let a
    generated bridge shadow a hand-written one.
    """
    head = text.rfind("if", 0, at)
    if head < 0 or any(c in text[head:at] for c in ";{}"):
        return True
    brace, semi = text.find("{", at), text.find(";", at)
    if brace >= 0 and (semi < 0 or brace < semi):
        depth, j = 0, brace
        while j < len(text):
            depth += (text[j] == "{") - (text[j] == "}")
            if depth == 0:
                break
            j += 1
        body = text[brace + 1:j]
    else:
        body = text[at:semi if semi >= 0 else len(text)]
    return "handled" in body or "return" in body


def claimed(root: Path) -> tuple[set, list]:
    """Every import name a hand-written bridge answers, and the prefixes.

    Several of these are deliberately not the SDK's behaviour -- CFSocketCreate
    answers NULL on purpose, the GL entry points go to Metal, usleep on a
    worker parks the cooperative thread -- so a generated bridge shadowing one
    would not be a duplicate but a silent regression. Read off the source
    rather than kept in a list here, because a list here would go stale on the
    first hand-written bridge somebody adds.
    """
    exact: set[str] = set()
    lit = re.compile(r'"(_[A-Za-z_][A-Za-z0-9_]*)"')
    # `sym.compare(0, N, "_prefix") == 0`: a whole family answered at once, and
    # invisible to the literal scan above as a claim on anything but itself --
    # but only where the compare guards something that answers, which is what
    # _guard_answers is for.
    pre = re.compile(r'sym\.compare\(\s*0\s*,\s*\d+\s*,\s*"(_[A-Za-z0-9_]*)"')
    prefixes: set[str] = set()
    for path in units(root, BRIDGE_GLOB):
        # Not the generated file, which names every symbol it answers and
        # would otherwise read as a hand-written claim on all of them --
        # leaving a second run with nothing left to generate.
        if path.resolve() == GEN_SOURCE.resolve():
            continue
        text = read_unit(path)
        exact.update(m.group(1) for m in lit.finditer(text))
        prefixes.update(m.group(1) for m in pre.finditer(text)
                        if _guard_answers(text, m.start()))
    exact.update(loop_names(root))
    return exact, sorted(prefixes)


def loop_names(root: Path) -> set[str]:
    """The names in imports.rs's NAMES: answered by the loop and the bridge alike.

    They were string literals in the libc bridge's .mm until their bodies moved
    into the library, and a scan of the .mm alone stopped seeing them -- sixty
    libm names would then have been generated, and --check would have let them
    through. Read from the table itself, not the whole file, so a literal in a
    comment or a test there claims nothing.
    """
    path = root / LOOP_NAMES.relative_to(ROOT)
    text = path.read_text()
    at = text.index("pub const NAMES")
    table = text[at:text.index("\n];", at)]
    return set(re.findall(r'\(\s*"(_[A-Za-z0-9_]*)"\s*,', table))


def is_claimed(sym: str, exact: set, prefixes: list) -> str | None:
    if sym in exact:
        return "exact"
    for p in prefixes:
        if sym.startswith(p):
            return p
    return None


# ------------------------------------------------------------------ emission
def sym_key(sym: str) -> tuple[int, int]:
    """The pair bridge_sym.h computes: length, then the first eight bytes."""
    word = 0
    for i, ch in enumerate(sym.encode()[:8]):
        word |= ch << (8 * i)
    return len(sym), word


HEAD = """\
// Generated by tools/generate_bridges.py. Do not edit.
//
// One bridge per SDK function whose signature this host can marshal without a
// human deciding anything. What each entry says is how wide its arguments are
// *in the guest*; the host side comes from the declaration in the header, so
// no signature is written down twice and none can drift from the SDK. See
// core/include/ios32/generated_marshal.h for what the tags mean and for what happens
// to a type it cannot represent (it fails to compile).
//
// Regenerate with `make generate-bridges`. The symbols left out, and why, are in
// docs/generated_bridges_refused.txt -- that list is the work queue.
//
//   read from : iPhoneOS {ios_ver}.sdk, host arm64 / guest armv7
//               MacOSX {mac_ver}.sdk for what the macOS harness can call
//   generated : {n_total} entries, {n_mac} of them callable on macOS too
//   refused   : {n_refused}
"""


SHAPES_HEAD = """
// ---- the shapes, which are statements about both sides at once
//
// Neither declaration can supply one of these alone. The host type knows its
// own fields but not their widths in the guest; the guest's declaration knows
// the widths but is not the type being called. So each was read from clang's
// record layout for *both* targets, field offset by field offset, and what is
// written here is what the two agree on. A struct that gains a field or moves
// one stops the build on the next regeneration rather than shifting every
// argument after it.
//
// Two kinds, and the difference is whether anything has to be copied:
//
//   SameBytes   the guest's bytes are the host's bytes, so a pointer to one is
//               handed over as the guest's own address and the callee reads as
//               many of them as it likes -- which is why no length is needed
//               and why the question was worth asking. The sizeof beside each
//               is this host's half of the comparison, checked again here by
//               the compiler that will actually make the call.
//   ByValue     the struct arrives as its fields, one to a word, in the same
//               argument list everything else comes out of. generated_marshal.h
//               writes eleven of these by hand and explains why; these are the
//               rest, and they are the same statement made the same way.
//               One that is not a run of whole words -- a union, a struct
//               with a short or a token in it -- is derived from ByImage
//               instead: its words are taken as the guest's memory image of
//               it, and the Mirror beside it says what the image holds.
//   Mirror      the two sides lay the struct out differently, so a pointer to
//               one is a pointer to a copy: filled from the guest's bytes
//               before the call and, behind a pointer to non-const, written
//               back after it. Every offset and size is the guest's, read from
//               clang's record layout for armv7; where a member is on this
//               host is this compiler's business, which is why each line names
//               the member and not a second offset. See Mirror in
//               generated_marshal.h for what `same`, `conv`, `addr` and `token` do.
"""


def _mirror_text(tag: str) -> str:
    """One Mirror specialisation, as _mirror read it."""
    d = MIRRORS[tag]
    sp = d["spelling"]
    out = [f"\n// {tag}: {d['size']} bytes in the guest\n",
           f"template <> struct Mirror<{sp}> {{\n",
           f"    static constexpr uint32_t kGuestSize = {d['size']};\n",
           f"    static constexpr bool kWritable = "
           f"{'true' if d['writable'] else 'false'};\n",
           f"    template <class V> static void each(V& io, uint32_t g, {sp}& v) {{\n"]
    for how, off, size, member in d["fields"]:
        if how == "whole":
            out.append(f"        io.template same<{size}>(g, v);\n")
        elif how in ("same", "conv"):
            out.append(f"        io.template {how}<{size}>(g + {off}, v.{member});\n")
        else:
            out.append(f"        io.{how}(g + {off}, v.{member});\n")
    out.append("    }\n};\n")
    return "".join(out)


def _mirror_order(tags: set) -> list:
    """Each struct after the ones it holds, so a nested Mirror is complete
    where the outer one names it."""
    done, order = set(), []

    def visit(t: str) -> None:
        if t in done:
            return
        done.add(t)
        for dep in sorted(MIRRORS[t]["deps"]):
            visit(dep)
        order.append(t)

    for t in sorted(tags):
        visit(t)
    return order


def _shapes(entries: list) -> str:
    """The SameBytes and ByValue specialisations the emitted entries need.

    Only the ones an emitted entry actually uses. A shape reached while
    planning a function that was then refused would otherwise be written into
    the file for nobody, and a UIKit shape has to sit behind the same #if as
    the calls that want it.
    """
    used, mac_used = set(), set()
    mirrors, mac_mirrors = set(), set()
    for e in entries:
        tags = SHAPE_USE.get(e["name"], set())
        used |= tags
        copied = MIRROR_USE.get(e["name"], set())
        mirrors |= copied
        if e["mac"]:
            mac_used |= tags
            mac_mirrors |= copied
    if not used and not mirrors:
        return ""

    def block(tags: set, copied: set, guard: bool) -> str:
        plain = sorted(t for t in tags if t in PLAIN)
        shapes = sorted(t for t in tags if t in SHAPES)
        images = sorted(t for t in tags if t in IMAGES)
        if not plain and not shapes and not copied:
            return ""
        body = []
        if guard:
            body.append("\n#if TARGET_OS_IPHONE\n")
        if plain:
            body.append("\nnamespace detail {\n")
            for t in plain:
                body.append(f"template <> struct SameBytes<{PLAIN[t][0]}> "
                            f": std::true_type {{}};\n")
            body.append("}  // namespace detail\n")
            for t in plain:
                spelling, size = PLAIN[t]
                body.append(f'static_assert(sizeof({spelling}) == {size}, '
                            f'"{t} is not the size the generator read");\n')
        for t in shapes:
            spelling, tagstr, members = SHAPES[t]
            body.append(f"\n// {t}: {tagstr}\n")
            body.append(f"template <> struct ByValue<{spelling}> {{\n")
            body.append(f"    static {spelling} read(Frame& f) {{\n"
                        f"        {spelling} v;\n")
            for path, tag in members:
                body.append(f"        v.{path} = argIn<'{tag}', "
                            f"decltype(v.{path})>(f);\n")
            body.append("        return v;\n    }\n")
            body.append(f"    static void write(detail::Writer& w, "
                        f"const {spelling}& v) {{\n")
            for path, tag in members:
                body.append(f"        w.put<'{tag}'>(v.{path});\n")
            body.append("    }\n};\n")
        for t in _mirror_order(copied):
            body.append(_mirror_text(t))
        # After the Mirrors, which are what each of these is read through.
        for t in images:
            body.append(f"\n// {t}: by value as its image, "
                        f"{MIRRORS[t]['size']} bytes in the guest\n"
                        f"template <> struct ByValue<{IMAGES[t]}> "
                        f": detail::ByImage<{IMAGES[t]}> {{}};\n")
        if guard:
            body.append("#endif\n")
        return "".join(body)

    return (SHAPES_HEAD + block(mac_used, mac_mirrors, False)
            + block(used - mac_used, mirrors - mac_mirrors, True)
            + _typeid_block())


def _typeid_block() -> str:
    """One specialisation per token type CoreFoundation names a type for.

    Behind TARGET_OS_IPHONE for the reason the shapes above are: the analysis
    pass reads both SDKs, and a type only the iOS one has would be a name the
    macOS build could not compile.
    """
    if not TYPEIDS:
        return ""
    out = ["\n// What CoreFoundation calls each kind of token, so that a handle\n"
           "// for the wrong sort of object is refused rather than dereferenced\n"
           "// by the framework. See TokenKind in generated_marshal.h.\n"
           "//\n"
           "// The ones both SDKs declare are not behind TARGET_OS_IPHONE, and\n"
           "// that is the whole point: a guard over all of them would make the\n"
           "// check quietly do nothing in every host tool, and a host tool --\n"
           "// m32run --tokens -- is the only place it is tested.\n"]
    both = sorted(t for t in TYPEIDS if t in TYPEIDS_MAC)
    ios_only = sorted(t for t in TYPEIDS if t not in TYPEIDS_MAC)
    for pointee in both:
        out.append(f"IOS32_GEN_TYPEID({pointee}, {TYPEIDS[pointee]});\n")
    if ios_only:
        out.append("\n#if TARGET_OS_IPHONE\n")
        for pointee in ios_only:
            out.append(f"IOS32_GEN_TYPEID({pointee}, {TYPEIDS[pointee]});\n")
        out.append("#endif  // TARGET_OS_IPHONE\n")
    return "".join(out)


def emit(entries: list, ios_ver: str, mac_ver: str, n_refused: int) -> str:
    n_mac = sum(1 for e in entries if e["mac"])
    out = [HEAD.format(ios_ver=ios_ver, mac_ver=mac_ver, n_total=len(entries),
                       n_mac=n_mac, n_refused=n_refused)]
    # The libSystem headers are written from LIBSYSTEM rather than listed
    # again: CommonCrypto.h is not CommonRandom.h -- the umbrella does not
    # include it -- and a list here that had drifted from the one up there
    # meant a table entry for a function the file could not name.
    #
    # Not every framework in FRAMEWORKS is named here, and the two that are
    # are the two nothing else brings in. The rest arrive behind another:
    # CoreVideo and CoreMedia both bring ImageIO, which is why forty
    # CGImageSource thunks compile in a file that never mentions it, and it
    # links without a flag anywhere because LauncherView.swift imports ImageIO
    # and Swift links what it imports.
    #
    # Accelerate and GLKit arrive behind nothing at either end. Without these
    # two lines their thunks are undeclared identifiers; with them and nothing
    # else they were two thousand two hundred and eighty-eight undefined
    # symbols at the link, because neither header autolinks. So both are named
    # again in ios32.xcodeproj's OTHER_LDFLAGS and in the Makefile's LDLIBS --
    # which is what the note at the top of FRAMEWORKS means by every one of
    # this host's three configurations.
    out.append("""
// Before every include, because it decides what one of them declares. math.h
// puts lgammaf_r, lgamma_r and lgammal_r behind it -- and behind `__swift__`,
// which is how an app's own libswiftCore came to import two of them --
// and it is the only header in either SDK that tests it, so this adds those
// three declarations and changes nothing else. The generator reads the headers
// with the same define; see DEFINES in tools/generate_bridges.py.
""" + "".join(f"#define {d} 1\n" for d in DEFINES) + """
#include <TargetConditionals.h>

#include <Foundation/Foundation.h>
#include <CoreGraphics/CoreGraphics.h>
#include <CoreVideo/CoreVideo.h>
#include <CoreMedia/CoreMedia.h>
#include <AudioToolbox/AudioToolbox.h>
#include <Security/Security.h>
#include <Accelerate/Accelerate.h>
#include <GLKit/GLKMath.h>
""" + "".join(f"#include {l.header}\n" for l in LIBSYSTEM) + """#include <zlib.h>
#if TARGET_OS_IPHONE
#include <UIKit/UIKit.h>
#include <QuartzCore/QuartzCore.h>
#include <CoreText/CoreText.h>
// Named here and only here. On macOS the UTType declarations arrive through
// Foundation's own chain, so this file compiled for the harness with nothing
// asking for them -- and then would not compile for a phone at all, which is
// the build that matters. Adding a framework to FRAMEWORKS is not enough on
// its own; its header has to be in this list too.
#include <MobileCoreServices/MobileCoreServices.h>
#endif

#include <algorithm>
#include <mutex>
#include <set>

#include "ios32/bridge_sym.h"
#include "ios32/generated_marshal.h"

// A generated call site is the SDK's own declaration, deprecations and all.
// Four thousand of them would otherwise bury every warning worth reading.
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

namespace ios32 {
namespace gen {
""")

    out.append(_shapes(entries))
    out.append("\nnamespace {\n")

    # The thunks. Grouped so the ones only iOS has are compiled only there --
    # the macOS harness has no UIKit, and a table entry for a function that
    # does not exist is a link error rather than a missing bridge.
    # A name libc++ overloads gets the SDK's own declaration written out above
    # it, because `frexp` alone names three functions in this file and none of
    # them is what the guest called. See overload_casts.
    def thunk(e: dict) -> str:
        if e.get("callback"):
            # The callback's own tags travel beside the function's: which
            # argument is the context, whether a null callback is refused,
            # what the guest's function answers and what it is called with.
            # See CallbackShape in generated_marshal.h.
            if e.get("cast"):
                raise SystemExit(f"{e['name']}: an overload cast and a callback")
            if made_outside(e["name"]):
                raise SystemExit(f"{e['name']}: a callback and a call made outside")
            context, nonnull, cb = e["callback"]
            shape = ", ".join([str(context), "true" if nonnull else "false"]
                              + [f"'{c}'" for c in cb])
            return f"IOS32_GEN_CB({e['name']}, IOS32_CB({shape}), {e['tags']})\n"
        if made_outside(e["name"]):
            # Outside the section, and with the turn lent where it may wait;
            # see OUTSIDE and WAITS.
            if e.get("cast"):
                raise SystemExit(f"{e['name']}: an overload cast and a call made outside")
            how = "WAITS" if waits_for_another_thread(e["name"]) else "OUTSIDE"
            return f"IOS32_GEN_{how}({e['name']}, {e['tags']})\n"
        if not e.get("cast"):
            return f"IOS32_GEN({e['name']}, {e['tags']})\n"
        return (f"using gen_sig_{e['name']} = {e['cast']};\n"
                f"IOS32_GEN_AS({e['name']}, {e['tags']})\n")

    out.append("\n// ---- callable wherever this host builds\n")
    for e in entries:
        if e["mac"]:
            out.append(thunk(e))
    out.append("\n#if TARGET_OS_IPHONE\n// ---- iOS only\n")
    for e in entries:
        if not e["mac"]:
            out.append(thunk(e))
    out.append("#endif\n")

    out.append("""
// A symbol whose framework this build does not have. The entry stays in the
// table so that the ordering below is the same everywhere and can be checked
// once; what changes is that it answers with nothing and the call falls
// through to the trap, which names it in the log.
#if TARGET_OS_IPHONE
#define IOS32_GEN_IOS(f) &f
#else
#define IOS32_GEN_IOS(f) nullptr
#endif

struct Entry {
    uint32_t len;
    uint64_t word;
    const char* name;
    Handler fn;
};

// Sorted on the pair bridge_sym.h already computes for every symbol on
// arrival, so the search is over two integers and reaches memcmp only for the
// few names that share both -- and only once per import, because dispatch
// keeps the answer. Four thousand entries is not a chain anybody can walk.
constexpr Entry kTable[] = {
""")
    for e in entries:
        ln, word = sym_key(e["symbol"])
        fn = f"&gen_{e['name']}" if e["mac"] else f"IOS32_GEN_IOS(gen_{e['name']})"
        out.append(f'    {{{ln}, 0x{word:016X}ull, "{e["symbol"]}", {fn}}},\n')
    out.append("""};

constexpr size_t kCount = sizeof(kTable) / sizeof(*kTable);

// Ordered the way lookup() assumes. Asked of the compiler rather than of a
// test, because a table that is out of order does not fail loudly: it answers
// "no bridge" for a symbol that has one, and the app dies somewhere else.
constexpr bool ordered() {
    for (size_t i = 1; i < kCount; ++i) {
        if (kTable[i - 1].len > kTable[i].len) return false;
        if (kTable[i - 1].len == kTable[i].len &&
            kTable[i - 1].word > kTable[i].word) {
            return false;
        }
    }
    return true;
}
static_assert(ordered(), "the generated table is not sorted");

}  // namespace

Handler lookup(const std::string& name) {
    const uint32_t len = static_cast<uint32_t>(name.size());
    const uint64_t word = symWord(name.data(), name.size());
    const Entry* lo = std::lower_bound(
        kTable, kTable + kCount, std::make_pair(len, word),
        [](const Entry& e, const std::pair<uint32_t, uint64_t>& k) {
            return e.len < k.first || (e.len == k.first && e.word < k.second);
        });
    // Eight bytes is a filter and not an answer -- one app can import a
    // score of pairs of names that share theirs -- so the run that survives both
    // compares is walked to the end.
    for (const Entry* e = lo; e != kTable + kCount && e->len == len && e->word == word;
         ++e) {
        if (__builtin_memcmp(e->name, name.data(), len) == 0) return e->fn;
    }
    return nullptr;
}

size_t count() { return kCount; }

void noteAbsentSymbol(const char* symbol) {
    // One line per symbol, for ever -- the rule ObjCBridge::noteRefusedToken
    // keeps and for the same reason: a guest that calls a function this system
    // does not have calls it in a loop, and the name is the whole of what the
    // line has to say.
    static std::set<std::string> said;
    if (said.size() >= 64 || !said.insert(symbol ? symbol : "?").second) return;
    NSLog(@"ios32: %s was generated from a newer SDK than this system has and "
          @"is not in its frameworks, so the call is answered with zero rather "
          @"than made -- which is what this symbol left the guest before it was "
          @"generated at all.",
          symbol ? symbol : "?");
}

void noteShortRun(const char* symbol, unsigned arg, uint32_t at, uint64_t bytes) {
    // Once per symbol, as above and for the same reason.
    static std::set<std::string> said;
    if (said.size() >= 64 || !said.insert(symbol ? symbol : "?").second) return;
    NSLog(@"ios32: %s was not called: argument word %u points at 0x%08x, where "
          @"%llu bytes have to be copied into this host's layout and the guest "
          @"does not have that much mapped (or may not write it). The guest "
          @"goes on with nothing done.",
          symbol ? symbol : "?", arg, at, static_cast<unsigned long long>(bytes));
}

void noteCallback(const char* symbol, const char* what) {
    // Once per symbol, as above: a callback that cannot be delivered is asked
    // for again for every element of whatever is being walked.
    //
    // Under a lock of its own, which the two above do not need: this is the
    // one that can be reached from a thread the bridge does not own, since a
    // thunk called there is exactly what it reports.
    static std::mutex lock;
    static std::set<std::string> said;
    {
        std::lock_guard<std::mutex> held(lock);
        if (said.size() >= 64 || !said.insert(symbol ? symbol : "?").second) return;
    }
    NSLog(@"ios32: a callback the guest passed to %s was not run: %s. Whoever "
          @"was waiting for its answer got zero.",
          symbol ? symbol : "?", what ? what : "?");
}

std::string selfTest() {
    for (size_t i = 1; i < kCount; ++i) {
        const Entry& a = kTable[i - 1];
        const Entry& b = kTable[i];
        if (a.len > b.len || (a.len == b.len && a.word > b.word)) return b.name;
        if (a.len == b.len && a.word == b.word &&
            __builtin_memcmp(a.name, b.name, a.len) == 0) {
            return b.name;  // named twice
        }
    }
    return {};
}

}  // namespace gen
}  // namespace ios32
""")
    return "".join(out)


def write_refusals(path: Path, groups: dict, ios_ver: str, generated: int) -> None:
    total = sum(len(v) for v in groups.values())
    lines = [
        "Every SDK function tools/generate_bridges.py did not generate, and why.",
        "",
        "Generated by tools/generate_bridges.py --emit. Do not edit.",
        "",
        "This is the work queue. The list of C entry points this emulator",
        "cannot answer used to exist one crash at a time; a name here is one",
        "somebody could decide to hand-write, or one whose whole group could",
        "be lifted at once -- the struct-by-value tier was two hundred and",
        "nineteen names before its shapes were read, because it was never two",
        "hundred problems but a few shapes nothing had read.",
        "",
        "What is left divides in two, and the division is the point.",
        "",
        "Some of it is work. `function pointer` is the callbacks. One the",
        "callee is finished with when the call returns is generated: the",
        "callee is handed a thunk that turns its arguments back into guest",
        "words and enters the guest on the thread that made the call. The",
        "header has to say so -- CF_NOESCAPE, or a name that is Apply,",
        "Enumerate, Sort or ForEach and has no word for keeping in it -- and",
        "what the callback is handed has to be something a guest word can",
        "hold: a number, a token, the context the guest passed in, a `bool *`",
        "to stop with. What is listed is listed for one of three reasons, and",
        "each line says which:",
        "",
        "  * the callee may keep the callback and call it later, from a thread",
        "    of its own (a run loop source, a completion handler, a render",
        "    callback). Guest code is entered from the thread that owns it, so",
        "    these wait for a way to deliver a call on the guest's side, as",
        "    the audio pump does for the ones written by hand;",
        "  * the callback is handed memory of the callee's -- a",
        "    `const char *key`, a `const CGPathElement *`, a `const void *`",
        "    that is a token in one collection and an address in the next;",
        "  * it is not a parameter at all: a callback returned to the guest,",
        "    or one behind a pointer.",
        "",
        "`struct by value` is what is left of a group that is no longer",
        "refused as one. What the guest puts in its argument list for a struct",
        "is the struct's memory image, a word at a time through r0-r3 and on",
        "to the stack, and that is how one is now read: the words into a",
        "buffer, and the buffer into this host's struct field by field, the",
        "way a pointee is copied. A union is read whole where everything it",
        "can hold is the same bytes on both sides, which is every GLKit",
        "vector and matrix. What is listed is listed for one of three",
        "reasons, and each line says which:",
        "",
        "  * the struct holds something no copy can carry -- a function",
        "    pointer, a bit-field, a pointer to memory the two sides lay out",
        "    differently;",
        "  * it is handed back with a pointer in it, which would be a host",
        "    address;",
        "  * it is an argument with a pointer in it and the library hands the",
        "    same struct out by value. A pointer field in an argument is read",
        "    as a guest address, and one the library made is not: a",
        "    bnns_graph_t is the library's own graph and its size.",
        "",
        "A vector by value is generated where it is sixteen bytes of float,",
        "int or unsigned int, which is every one vForce takes: it arrives in",
        "four words of the argument list and is answered in r0-r3, which is",
        "where the guest's compiler puts it. A vector of any other width or",
        "element would be listed under `vector by value`, because nothing",
        "has read where the guest puts that one.",
        "",
        "A struct with a callback in it -- every CF ...Context -- is under",
        "`pointee is not laid out the same` and stays there: its retain and",
        "release are called whenever CoreFoundation lets go of the object,",
        "from whatever thread that happens on.",
        "",
        "`pointee is not laid out the same` used to be the largest group --",
        "nine hundred and forty names, more than half of them one struct, the",
        "vImage_Buffer. It is no longer refused as a group: a pointer to a",
        "struct the two sides lay out differently is handed a copy in this",
        "host's layout, made field by field from clang's record layout for the",
        "guest, and written back afterwards if the pointer is not to const.",
        "What is still listed under it is listed for one of four reasons, and",
        "each line says which:",
        "",
        "  * the struct cannot be copied field by field -- it holds a function",
        "    pointer (every CF ...Context, a z_stream's allocator), a union or",
        "    a bit-field, or it ends in a `[1]` that stands for as many as",
        "    another field counts (AudioBufferList);",
        "  * it holds a pointer and is passed to be written. What a callee",
        "    stores in a pointer field is a host address, which no guest word",
        "    can hold, and nothing says which callees store one -- so a struct",
        "    with a pointer field is copied in behind a pointer to const and",
        "    refused behind any other (vImageBuffer_InitWithCVPixelBuffer,",
        "    compression_stream, gzFile);",
        "  * it is a run and nothing says how long. One element is copied",
        "    unless the integer beside the pointer is named as its count",
        "    (`tags, tagCount`), and a pointer whose name is plural or",
        "    collective with no such count is refused rather than cut to one;",
        "  * nothing says whether it is one or a run at all: a number behind a",
        "    pointer to const, or a parameter vDSP names `__I`.",
        "",
        "The rule for lengths is written out above _run_length in",
        "tools/generate_bridges.py. z_stream is in the first of those and is still",
        "a hand-written bridge waiting to be written: zlib.h says exactly how",
        "to mirror it, which is more than a signature can.",
        "",
        "The rest is refused because the signature does not say, and no",
        "amount of reading the SDK will make it say. `const CGFloat *decode`",
        "is a run whose length is in the colour space; a `vDSP_Length *__I`",
        "is one index in one function and a vector of them in the next;",
        "`CFArraySetValueAtIndex` takes a `const void *` that is a token in",
        "one collection and an address in the next; a returned `char *`",
        "belongs to the callee or to the caller. Each of those could be",
        "answered by looking at what an app happens to pass, and that is",
        "exactly the answer that must not be given: a wrong bridge corrupts",
        "memory quietly, and a missing one traps with a name in this file.",
        "",
        "`void* typed by another argument` is the same silence in another",
        "place: a `void *` that is one value of a type another argument names",
        "-- a CFNumberType, a property's ID, a specifier -- whose width is the",
        "guest's. Every such call is named in TYPED_BY_ANOTHER_ARGUMENT and is",
        "answered by hand at the guest's widths or not at all; one the SDK",
        "adds is listed here until it is named there or in",
        "PLAIN_BESIDE_A_CODE.",
        "",
        f"  read from : iPhoneOS {ios_ver}.sdk",
        f"  generated : {generated}",
        f"  refused   : {total}",
        "",
    ]
    for group, names in sorted(groups.items(), key=lambda kv: (-len(kv[1]), kv[0])):
        lines.append(f"{'-' * 72}")
        lines.append(f"{group}  ({len(names)})")
        lines.append("")
        for sym, detail in sorted(names):
            lines.append(f"    {sym}" + (f"    {detail}" if detail else ""))
        lines.append("")
    lines.append("-" * 72)
    lines.append("not in any header  (0 found by this tool, by construction)")
    lines.append("")
    for line in RUNTIME_NOTE.split(". "):
        lines.append(f"    {line.strip()}")
    lines.append("")
    for name, why in sorted(WHOLESALE.items()):
        lines.append("-" * 72)
        lines.append(f"{name}  (not read)")
        lines.append("")
        lines.append(f"    {why}")
        lines.append("")
    path.write_text("\n".join(lines) + "\n")


# ---------------------------------------------------------------------- main
def build(quiet: bool):
    headers = [f.header for f in FRAMEWORKS] + [l.header for l in LIBSYSTEM]
    mac_headers = ([f.header for f in FRAMEWORKS if f.mac]
                   + [l.header for l in LIBSYSTEM if l.mac])
    from_libsystem: set[str] = set()
    for lib in LIBSYSTEM:
        check_library_chain(SDK_IOS, TARGET_HOST, lib.header)
        from_libsystem |= set(parse_sdk(SDK_IOS, TARGET_HOST, [lib.header], quiet).decls)
    host = parse_sdk(SDK_IOS, TARGET_HOST, headers, quiet)
    guest = parse_sdk(SDK_IOS, TARGET_GUEST, headers, quiet)
    mac = parse_sdk(SDK_MAC, TARGET_MAC, mac_headers, quiet)
    host.layout = record_layouts(SDK_IOS, TARGET_HOST, headers, host, quiet)
    guest.layout = record_layouts(SDK_IOS, TARGET_GUEST, headers, guest, quiet)
    mac.layout = record_layouts(SDK_MAC, TARGET_MAC, mac_headers, mac, quiet)
    SHAPES.clear()
    IMAGES.clear()
    _MINTED_MEMO.clear()
    _UNION_NAMES.clear()
    PLAIN.clear()
    SHAPE_USE.clear()
    MIRRORS.clear()
    MIRROR_USE.clear()
    _MIRROR_MEMO.clear()
    CALLBACKS.clear()
    CALLBACKS_MAC.clear()
    TYPEIDS.clear()
    TYPEIDS_MAC.clear()

    gm = Model(guest, ILP32)
    hm = Model(host, LP64)
    mm = Model(mac, LP64)
    global MAC_PARSE
    MAC_PARSE = mac

    ios_exports = exported_symbols(SDK_IOS, FRAMEWORKS)
    mac_exports = exported_symbols(SDK_MAC, [f for f in FRAMEWORKS if f.mac])
    global MAC_EXPORTS, IOS_EXPORTS
    MAC_EXPORTS = mac_exports
    IOS_EXPORTS = ios_exports
    ios_libc = exported_symbols(SDK_IOS, (), libs=(LIBSYSTEM_TBD, *LIBSYSTEM_SIDE_TBDS))
    mac_libc = exported_symbols(SDK_MAC, (), libs=(LIBSYSTEM_TBD, *LIBSYSTEM_SIDE_TBDS))
    exact, prefixes = claimed(ROOT)
    entries, groups = [], collections.defaultdict(list)

    # What the parse itself could not read, said before anything else: these
    # never became candidates, so nothing below would ever mention them.
    for name in sorted(host.unreadable):
        symbol = "_" + name
        if symbol not in ios_exports:
            continue
        if is_claimed(symbol, exact, prefixes):
            continue
        groups["the signature could not be read"].append(
            (symbol, host.unreadable[name][:90]))

    for name in sorted(host.decls):
        d = host.decls[name]
        libsystem = name in from_libsystem
        if d.symbol not in ios_exports and not (libsystem and d.symbol in ios_libc):
            # Almost all of these are the C library, which every umbrella
            # header drags in and which has a hand-written bridge that
            # deliberately does not behave like the host's. Not reported one by
            # one: the list would be longer than the generated table and none
            # of it is a decision anybody has to make. The exception is
            # LIBSYSTEM, whose headers are named there one by one.
            continue
        why = is_claimed(d.symbol, exact, prefixes)
        if why:
            groups["already answered by a hand-written bridge"].append(
                (d.symbol, "" if why == "exact" else f"claimed by {why}*"))
            continue
        if name in BLOCKS:
            groups["would not come back"].append((d.symbol, BLOCKS[name]))
            continue
        try:
            tags = plan(gm, hm, name)
        except Refusal as r:
            groups[r.group].append((d.symbol, r.detail))
            continue
        # Callable on macOS too only if that SDK declares it the same way and
        # exports it. The harness the tests run is a macOS binary, so this is
        # what decides whether a generated bridge can be exercised at all
        # without a device.
        on_mac = (d.symbol in mac_exports
                  or (libsystem and d.symbol in mac_libc)) and name in mac.decls
        if on_mac:
            global RECORD
            RECORD = False
            try:
                on_mac = (plan(gm, mm, name) == tags
                          and (not _has_callback(tags)
                               or CALLBACKS_MAC.get(name) == CALLBACKS.get(name)))
            except Refusal:
                on_mac = False
            finally:
                RECORD = True
        entries.append({"name": name, "symbol": d.symbol, "tags": tags,
                        "mac": on_mac, "header": d.header,
                        "callback": CALLBACKS[name] if _has_callback(tags) else None})

    # Now ask the compiler which of them it will let each target call, which
    # nothing read so far can answer.
    ios_ok, ios_why = callable_symbols(SDK_IOS, TARGET_HOST, headers,
                                       [e["name"] for e in entries], quiet)
    # And ask a second time about the ones whose name was an overload set,
    # naming the declaration this read rather than the name alone. See
    # overload_casts: what these were refused for was C++ having three
    # functions where the header declares one, not anything about the call.
    ios_cast = overload_casts(
        host, [n for n, why in ios_why.items() if why == "overloaded"])
    if ios_cast:
        cast_ok, _ = callable_symbols(SDK_IOS, TARGET_HOST, headers,
                                      sorted(ios_cast), quiet, ios_cast)
        ios_ok |= cast_ok
        ios_cast = {n: s for n, s in ios_cast.items() if n in cast_ok}
    for e in entries:
        if e["name"] in ios_ok:
            e["cast"] = ios_cast.get(e["name"])
            continue
        if ios_why.get(e["name"]) == "overloaded":
            groups["overloaded once the header is read as C++"].append(
                (e["symbol"], "its address names three functions, and the cast "
                              "that would name one of them does not compile"))
        else:
            groups["not callable on this target"].append(
                (e["symbol"], "declared, and the compiler refuses it"))
    entries = [e for e in entries if e["name"] in ios_ok]
    # The macOS half is asked with the *iOS* spelling, because that is the one
    # cast the emitted file will carry and this is the build that has to
    # compile it. A macOS declaration that differs would fail here and the
    # entry drops to iOS-only, which is what the `mac` flag is for.
    mac_cast = {e["name"]: e["cast"] for e in entries
                if e["mac"] and e.get("cast")}
    mac_ok, _ = callable_symbols(SDK_MAC, TARGET_MAC, mac_headers,
                                 [e["name"] for e in entries if e["mac"]], quiet,
                                 mac_cast)

    # The same question, for the GetTypeID functions the token check calls.
    # Nothing read so far can answer it: CFUserNotificationGetTypeID is
    # declared in the iOS headers, exported by CoreFoundation's own .tbd, and
    # API_UNAVAILABLE(ios) -- and clang's JSON dump does not carry the flag,
    # so the compiler is the only thing that knows.
    if TYPEIDS:
        tid_ok, _ = callable_symbols(SDK_IOS, TARGET_HOST, headers,
                                     sorted(set(TYPEIDS.values())), quiet)
        for pointee in [p for p, fn in TYPEIDS.items() if fn not in tid_ok]:
            del TYPEIDS[pointee]
            TYPEIDS_MAC.discard(pointee)
        # And again for macOS, because the ones this side emits unguarded have
        # to compile and link there too.
        if TYPEIDS_MAC:
            tid_mac_ok, _ = callable_symbols(
                SDK_MAC, TARGET_MAC, mac_headers,
                sorted({TYPEIDS[p] for p in TYPEIDS_MAC}), quiet)
            TYPEIDS_MAC.intersection_update(
                {p for p in TYPEIDS_MAC if TYPEIDS[p] in tid_mac_ok})
    for e in entries:
        if e["mac"] and e["name"] not in mac_ok:
            e["mac"] = False

    entries.sort(key=lambda e: (sym_key(e["symbol"]), e["symbol"]))
    tag_str = {e["name"]: e["tags"] for e in entries}
    for e in entries:
        e["tags"] = ", ".join(f"'{c}'" for c in tag_str[e["name"]])
    return entries, groups, host, guest, mac


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--emit", action="store_true", help="rewrite the generated files")
    ap.add_argument("--report", action="store_true", help="print the tallies only")
    ap.add_argument("--check", action="store_true",
                    help="fail if a generated symbol is also hand-written")
    ap.add_argument("--quiet", action="store_true")
    args = ap.parse_args(argv)

    if args.check:
        return check_overlap()
    if not (args.emit or args.report):
        ap.error("one of --emit, --report, --check")

    entries, groups, host, guest, mac = build(args.quiet)
    ios_ver, mac_ver = sdk_version(SDK_IOS), sdk_version(SDK_MAC)
    n_refused = sum(len(v) for v in groups.values())

    print(f"{len(host.decls)} functions declared, {len(entries)} generated "
          f"({100 * len(entries) // max(1, len(host.decls))}%), "
          f"{sum(1 for e in entries if e['mac'])} of them callable on macOS")
    for group, names in sorted(groups.items(), key=lambda kv: -len(kv[1])):
        print(f"  {len(names):5d}  {group}")

    if args.emit:
        GEN_SOURCE.write_text(emit(entries, ios_ver, mac_ver, n_refused))
        write_refusals(REFUSED, groups, ios_ver, len(entries))
        print(f"wrote {GEN_SOURCE.relative_to(ROOT)} and "
              f"{REFUSED.relative_to(ROOT)}")
    return 0


def check_overlap() -> int:
    """The build's guard: a generated symbol a hand-written bridge also claims.

    Cheap enough to run on every build because it reads the two checked-in
    files and never asks clang anything. It is a build failure and not a
    warning because the failure it prevents is silent: the hand-written bridge
    would go on winning the race in dispatch, and the generated one would sit
    there looking like coverage.
    """
    if not GEN_SOURCE.exists():
        print(f"generate_bridges: {GEN_SOURCE} has not been generated", file=sys.stderr)
        return 1
    exact, prefixes = claimed(ROOT)
    text = GEN_SOURCE.read_text()
    # The table's own entries, which are the only names that can be reached.
    syms = re.findall(r'^\s*\{\d+, 0x[0-9A-F]+ull, "(_[A-Za-z0-9_]*)"', text, re.M)
    bad = []
    for s in syms:
        why = is_claimed(s, exact, prefixes)
        if why:
            bad.append((s, why))
    # And none whose `void *` another argument types: a table generated before
    # the name was listed would hand the guest's address over as a buffer.
    typed = sorted(s for s in syms if s[1:] in TYPED_BY_ANOTHER_ARGUMENT)
    if typed:
        print(f"generate_bridges: {len(typed)} generated symbols take a `void *` another "
              f"argument types (TYPED_BY_ANOTHER_ARGUMENT):", file=sys.stderr)
        for s in typed[:40]:
            print(f"    {s}  ({TYPED_BY_ANOTHER_ARGUMENT[s[1:]]})", file=sys.stderr)
        print("Regenerate with `make generate-bridges`; such a call is answered by hand or not "
              "at all.", file=sys.stderr)
        return 1
    if bad:
        print(f"generate_bridges: {len(bad)} generated symbols are also hand-written:",
              file=sys.stderr)
        for s, why in bad[:40]:
            print(f"    {s}  ({why})", file=sys.stderr)
        print("Regenerate with `make generate-bridges`; a hand-written bridge must win.",
              file=sys.stderr)
        return 1
    print(f"generate_bridges: {len(syms)} generated symbols, none hand-written")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
