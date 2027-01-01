// CoreGraphics, UIGraphics and CoreFoundation.
//
// Two things make these more than plain forwards:
//
//   * CGFloat is `float` in the guest and `double` here, so geometry arguments
//     occupy one guest word each and must be widened. A CGSize is therefore
//     two guest words, not four.
//   * The objects returned are CF/UIKit pointers the guest cannot hold, so they
//     go through the Objective-C bridge's handle table -- the same table the
//     guest already uses for every other native object, which is what lets it
//     pass a UIImage from UIGraphicsGetImageFromCurrentImageContext straight
//     into a message send.
#include <Foundation/Foundation.h>
#include <TargetConditionals.h>
#include <Accelerate/Accelerate.h>
#include <CoreText/CoreText.h>
#include <Security/SecureTransport.h>
#include <dlfcn.h>

#include <algorithm>
#include <array>
#include <atomic>
#include <cmath>
#include <cstring>
#include <initializer_list>
#include <mutex>
#include <string>
#include <unordered_map>
#include <vector>

#include "ios32/bonjour_types.h"
#include "ios32/bridge_sym.h"
#include "ios32/cf_hash.h"
#include "ios32/cg_bridge.h"
#include "ios32/fp_mode.h"
#include "ios32/framework_object.h"
#include "ios32/host_defaults.h"
#include "ios32/libc_bridge.h"
#include "ios32/objc_bridge.h"

namespace ios32 {

// CFNetwork, refused at the first call.
//
// The guest is trying to fetch something over HTTP and nothing here can. There
// is no socket layer underneath -- the libc bridge turns _socket away for the
// same reason -- and the servers these apps were written against went off the
// air years ago. Standing up part of CFNetwork would be worse than none of it:
// a stream that opens and schedules itself on the run loop but never has an
// event to deliver leaves the app on whatever screen it was on, and an app
// that waits forever is worse to be handed than one that says it could not
// connect, because only the second kind takes a path it wrote for itself.
//
// So the answer is no, given where the guest is still looking at a return
// value it checks. ASIHTTPRequest, which guests of this era carry, compares
// the request object against zero on the instruction after the call and goes
// straight to -failWithError:; its -startRequest does the same with the stream.
//
// The rest of the group is here because refusing once does not end the
// conversation. The guest releases the request it did not get, sets a client
// on the stream it did not get, asks that stream for its status and closes it,
// all with the null it was handed -- and an import with no bridge kills the
// thread that called it, which is the same hang by another route.
//
// Ahead of the graphics half of this file, and so outside the guard on it,
// because none of this wants a graphics framework: the macOS harness compiles
// it, which is the only place these answers can be asked for without a device.
// One read or write SecureTransport asks of the guest's I/O functions, through
// a guest buffer: the function can only write into guest memory, and what it
// says it moved is read back from a cell beside it.
int32_t CgBridge::GuestSsl::io(GuestSsl* rec, void* data, size_t* len, bool reading) {
    GuestMemory& gm = rec->bridge->memory();
    LibcBridge& libc = rec->bridge->libc();
    const uint32_t n = static_cast<uint32_t>(std::min<size_t>(*len, 1u << 20));
    const uint32_t fn = reading ? rec->read_fn : rec->write_fn;
    const uint32_t buf = fn ? libc.heap().alloc(n + 8) : 0;
    if (!buf) {
        *len = 0;
        return errSSLClosedAbort;
    }
    const uint32_t cell = buf + n;
    gm.write<uint32_t>(cell, n);
    if (!reading && n) memcpy(gm.host(buf), data, n);
    uint64_t rv = 0;
    std::string why;
    const bool ok = rec->bridge->callGuestPointer(fn, {rec->conn, buf, cell}, {}, &rv, &why);
    const uint32_t moved = std::min(gm.read<uint32_t>(cell), n);
    if (reading && ok && moved) memcpy(data, gm.host(buf), moved);
    *len = ok ? moved : 0;
    libc.heap().free(buf);
    if (!ok) NSLog(@"ios32: an SSL %s function FAILED: %s", reading ? "read" : "write", why.c_str());
    return ok ? static_cast<int32_t>(rv) : errSSLClosedAbort;
}

// A stream's event, carried into the guest's own client callback with the
// stream as a handle and the info the guest gave.
void CgBridge::StreamClient::deliver(const void* stream, unsigned long type, void* info) {
    auto* c = static_cast<StreamClient*>(info);
    std::string why;
    if (!c->bridge->callGuestPointer(c->fn,
                              {c->bridge->handleFor(const_cast<void*>(stream)),
                               static_cast<uint32_t>(type), c->info},
                              {}, nullptr, &why))
        NSLog(@"ios32: a stream's client callback FAILED: %s", why.c_str());
}

// See the declaration.
void CgBridge::HostClient::deliver(const char* what, const void* error, std::vector<uint32_t> args) {
    if (error_cell) {
        GuestMemory& gm = bridge->memory();
        const auto* e = static_cast<const CFStreamError*>(error);
        gm.write<uint32_t>(error_cell, e ? static_cast<uint32_t>(e->domain) : 0);
        gm.write<uint32_t>(error_cell + 4, e ? static_cast<uint32_t>(e->error) : 0);
    }
    args.push_back(error_cell);
    args.push_back(info);
    std::string why;
    static std::atomic<uint32_t> said{0};
    if (!bridge->callGuestPointer(fn, args, {}, nullptr, &why) && !bridge->isShutDown() &&
        said.fetch_add(1, std::memory_order_relaxed) < 8)
        NSLog(@"ios32: a %s callback FAILED: %s", what, why.c_str());
}

// The answer an auto-configuration script gives when it says DIRECT, which is
// the only one this side can give without fetching and running the script:
// one entry, of type none. Made once; the source is signalled as it is
// scheduled, so the answer comes the first time the guest's loop runs.
void CgBridge::PacClient::deliver(void* info) {
    auto* c = static_cast<PacClient*>(info);
    if (c->delivered) return;
    c->delivered = true;
    NSArray* direct = @[@{(__bridge NSString*)kCFProxyTypeKey: (__bridge NSString*)kCFProxyTypeNone}];
    std::string why;
    if (!c->bridge->callGuestPointer(c->fn, {c->info, c->bridge->handleFor((void*)direct), 0}, {}, nullptr, &why))
        NSLog(@"ios32: a proxy auto-configuration callback FAILED: %s", why.c_str());
}

// The client's info let go of, once: when the request's source comes off its
// loop, or when the source goes without ever having been on one.
void CgBridge::PacClient::letGo(void* info) {
    auto* c = static_cast<PacClient*>(info);
    if (c->let_go) return;
    c->let_go = true;
    releaseGuestInfo<PacClient>(c);
}

bool CgBridge::network(const std::string& sym_name, Interpreter& interpreter, ObjCBridge& objc) {
    const Sym sym(sym_name);  // see bridge_sym.h
    CpuState& cpu = interpreter.cpu();
    auto answer = [&](uint32_t v) {
        cpu.r[0] = v;
        ++calls_;
        return true;
    };

#include "cg_bridge/network.mm"

    return false;
}

// A CFNumberType as the guest means it: how many of the guest's bytes it is,
// and the type this side is asked for in its place. A long, a CFIndex and an
// NSInteger are four bytes in the guest and eight here, and a CGFloat a float
// there and a double here; 32-bit CoreFoundation's own table makes those four
// kCFNumberSInt32Type and kCFNumberFloat32Type, and so they are made and read
// as those here. A number the guest makes of a long then answers
// CFNumberGetType 3 and a byte size of 4, and -objCType "i", as an iPhone 5 on
// iOS 9 does, and its value is read from and written to the guest's four bytes
// and never eight. Every other type is the same width on both sides and is
// asked for as itself. Zero for a word that is none of CoreFoundation's types:
// a device indexes its table with it unchecked, and here nothing is made,
// read or written.
static uint32_t guestNumberWidth(uint32_t type, CFNumberType* asked) {
    *asked = static_cast<CFNumberType>(type);
    switch (type) {
        case kCFNumberSInt8Type: case kCFNumberCharType: return 1;
        case kCFNumberSInt16Type: case kCFNumberShortType: return 2;
        case kCFNumberSInt32Type: case kCFNumberIntType:
        case kCFNumberFloat32Type: case kCFNumberFloatType: return 4;
        case kCFNumberSInt64Type: case kCFNumberLongLongType:
        case kCFNumberFloat64Type: case kCFNumberDoubleType: return 8;
        case kCFNumberLongType: case kCFNumberCFIndexType: case kCFNumberNSIntegerType:
            *asked = kCFNumberSInt32Type;
            return 4;
        case kCFNumberCGFloatType:
            *asked = kCFNumberFloat32Type;
            return 4;
        default:
            return 0;
    }
}

// What a paragraph style's specifier names the value of, by its width in the
// guest: 'b' a byte (an alignment, a line break mode, a writing direction),
// 'f' a CGFloat, four bytes there and eight here, 'h' a CFArray (the tab
// stops), a handle of four bytes there and a pointer of eight here, 'l' a
// CFOptionFlags (the line bounds options), an unsigned long, four and eight;
// zero for a specifier there is none of. Every specifier of the era, the
// deprecated line spacing (10) among them, which is a CGFloat.
static char paragraphSpecifierKind(uint32_t spec) {
    switch (spec) {
        case kCTParagraphStyleSpecifierAlignment:
        case kCTParagraphStyleSpecifierLineBreakMode:
        case kCTParagraphStyleSpecifierBaseWritingDirection:
            return 'b';
        case kCTParagraphStyleSpecifierTabStops:
            return 'h';
        case kCTParagraphStyleSpecifierLineBoundsOptions:
            return 'l';
        case kCTParagraphStyleSpecifierFirstLineHeadIndent:
        case kCTParagraphStyleSpecifierHeadIndent:
        case kCTParagraphStyleSpecifierTailIndent:
        case kCTParagraphStyleSpecifierDefaultTabInterval:
        case kCTParagraphStyleSpecifierLineHeightMultiple:
        case kCTParagraphStyleSpecifierMaximumLineHeight:
        case kCTParagraphStyleSpecifierMinimumLineHeight:
        case 10:  // kCTParagraphStyleSpecifierLineSpacing, deprecated by name
        case kCTParagraphStyleSpecifierParagraphSpacing:
        case kCTParagraphStyleSpecifierParagraphSpacingBefore:
        case kCTParagraphStyleSpecifierMaximumLineSpacing:
        case kCTParagraphStyleSpecifierMinimumLineSpacing:
        case kCTParagraphStyleSpecifierLineSpacingAdjustment:
            return 'f';
        default:
            return 0;
    }
}

// A PDF name, a C string inside the document, mirrored into a guest cell of
// its own and kept for the session, as the document keeps its own; one cell
// per name however often it is asked for.
uint32_t CgBridge::pdfNameCell(const char* name, ObjCBridge& objc, GuestMemory& memory) {
    if (!name) return 0;
    const std::string key(name);
    uint32_t& cell = pdf_names_[key];
    if (!cell && (cell = objc.allocGuest(key.size() + 1))) memcpy(memory.host(cell), key.c_str(), key.size() + 1);
    return cell;
}

// CoreFoundation's collections, the parts the generator cannot take because a
// value is `const void *` -- an object or a plain pointer depending on how the
// collection was made -- or because a callback is guest code; and the calls
// whose `void *` is a value of a type another argument names, which the
// generator refuses for that reason (foundation_typed_values.mm). Outside the
// graphics guard for network()'s reason: nothing here wants a graphics
// framework, and the macOS harness is where it can be asked.
bool CgBridge::foundation(const std::string& sym_name, Interpreter& interpreter,
                          GuestMemory& memory, ObjCBridge& objc) {
    const Sym sym(sym_name);  // see bridge_sym.h
    CpuState& cpu = interpreter.cpu();
    uint32_t core = 0, stack = 0;
    struct Words {
        CpuState& cpu;
        GuestMemory& memory;
        uint32_t& core;
        uint32_t& stack;
        uint32_t u() {
            if (core < 4) return cpu.r[core++];
            const uint32_t v = memory.read<uint32_t>(cpu.sp() + stack);
            stack += 4;
            return v;
        }
    } a{cpu, memory, core, stack};
    auto ret = [&](uint32_t v) { cpu.r[0] = v; };
    auto obj = [&](uint32_t g) -> void* { return g ? objc.objectFor(g) : nullptr; };
    auto give = [&](void* p) { cpu.r[0] = p ? objc.handleFor(p) : 0; };
    // What a collection's callbacks argument makes of one of its sides -- its
    // members, a dictionary's keys or its values: objects, which are handles
    // to the guest and are held as what they name, or whatever the guest
    // cares to put there, held as the guest's own words. And the callbacks
    // CoreFoundation is to be given for it.
    //
    // Null is words, with nothing to run. The standard ones the guest
    // imported are objects, and are told by address. A record of the guest's
    // own is read function by function. Its retain is the framework's: they
    // are objects. That is a guest that spells CFRetain into a record of its
    // own, or copies a standard one and changes its equal and its hash, so
    // that strings are found whatever their case. Its retain is the guest's
    // own code, or there is none: a container of whatever those functions
    // look after, which is not something this side can retain. A cache of
    // structures under string keys, kept by a retain of the guest's own, is
    // one, and the CFType callbacks given in their place retain a structure.
    // So is a list of delegates that is not to keep them alive, whose equal
    // is still CFEqual.
    //
    // And a record with no retain, a release, and a copyDescription or an
    // equal that is a framework function. That is ownership handed over
    // rather than taken: the caller made each value at +1 and the container's
    // release gives it back. CFEqual and CFCopyDescription are asked of
    // objects and nothing else, so the values are objects. RegexKitLite
    // builds its capture arrays that way -- {0, NULL, its own CFRelease,
    // CFCopyDescription, CFEqual} -- and, held as plain pointers, they kept
    // the guest's words: a host copy of one (+[NSMutableArray
    // arrayWithArray:]) retained a guest address and ended the launcher.
    //
    // The functions of the guest's own among them are run by
    // CoreFoundation itself: see container_callbacks.mm. The fields of the
    // four kinds of record are the same but for the hash, which an array's
    // and a dictionary's values have none of.
    struct Side {
        bool objects = false, standard = false, copies = false, called = false;
        CFDictionaryKeyCallBacks host = {0, nullptr, nullptr, nullptr, nullptr, nullptr};
        const CFDictionaryKeyCallBacks* keys() const {
            return !standard ? &host
                   : copies  ? &kCFCopyStringDictionaryKeyCallBacks
                             : &kCFTypeDictionaryKeyCallBacks;
        }
        const CFSetCallBacks* members() const {
            return !standard ? reinterpret_cast<const CFSetCallBacks*>(&host)
                   : copies  ? &kCFCopyStringSetCallBacks
                             : &kCFTypeSetCallBacks;
        }
        const CFBagCallBacks* bagged() const {
            return !standard ? reinterpret_cast<const CFBagCallBacks*>(&host)
                   : copies  ? &kCFCopyStringBagCallBacks
                             : &kCFTypeBagCallBacks;
        }
    };
    // An array's callbacks and a dictionary's values', which have no hash.
    struct UnhashedCallbacks {
        CFIndex version;
        CFArrayRetainCallBack retain;
        CFArrayReleaseCallBack release;
        CFArrayCopyDescriptionCallBack describe;
        CFArrayEqualCallBack equal;
    };
    auto unhashed = [](const Side& side) {
        return UnhashedCallbacks{0, side.host.retain, side.host.release, side.host.copyDescription,
                                 side.host.equal};
    };
    auto containerSide = [&](uint32_t cb, bool hashed, const char* standard,
                             const char* copying = nullptr) -> Side {
        Side side;
        if (!cb) return side;
        const auto known = [&](bool copies) {
            side.objects = side.standard = true;
            side.copies = copies;
            return side;
        };
        if (objc.boundDataSymbolAddress(standard) == cb) return known(false);
        if (copying && objc.boundDataSymbolAddress(copying) == cb) return known(true);
        const uint64_t end = memory.isMapped(cb) ? memory.regionEnd(cb) : 0;
        if (end < uint64_t(cb) + 8) return known(false);
        // {version, retain, release, copyDescription, equal, hash}
        const auto field = [&](uint32_t i) {
            return end >= uint64_t(cb) + i * 4 + 4 ? memory.read<uint32_t>(cb + i * 4) : 0;
        };
        ObjCBridge::GuestContainerCallbacks guest;
        guest.retain = field(1);
        guest.release = field(2);
        const uint32_t describe = field(3);
        guest.equal = field(4);
        if (hashed) guest.hash = field(5);
        const auto its_own = [](uint32_t fn) { return fn && !Loader::isTrap(fn); };
        side.objects = Loader::isTrap(guest.retain) ||
                       (!guest.retain && guest.release &&
                        (Loader::isTrap(describe) || Loader::isTrap(guest.equal)));
        ObjCBridge::HostContainerCallbacks host;
        if (!side.objects) {
            side.called = objc.hostContainerCallbacks(guest, false, &host);
            side.host = {0, host.retain, host.release, nullptr, host.equal, host.hash};
            return side;
        }
        side.copies = copying && Loader::isTrap(guest.retain) &&
                      objc.trapIsNamed(guest.retain, "_ios32_collection_copy");
        const CFDictionaryKeyCallBacks& type =
            side.copies ? kCFCopyStringDictionaryKeyCallBacks : kCFTypeDictionaryKeyCallBacks;
        side.standard = Loader::isTrap(guest.equal) && (!hashed || Loader::isTrap(guest.hash));
        if (side.standard) return side;
        ObjCBridge::GuestContainerCallbacks asked;
        if (its_own(guest.equal)) asked.equal = guest.equal;
        if (its_own(guest.hash)) asked.hash = guest.hash;
        side.called = objc.hostContainerCallbacks(asked, true, &host);
        side.host = {0, type.retain, type.release, type.copyDescription,
                     asked.equal && side.called ? host.equal : guest.equal ? type.equal : nullptr,
                     asked.hash && side.called ? host.hash : guest.hash ? type.hash : nullptr};
        return side;
    };

#include "cg_bridge/foundation_collections.mm"
#include "cg_bridge/foundation_typed_values.mm"
#include "cg_bridge/foundation_ssl_vimage_vdsp.mm"

    return false;
}

}  // namespace ios32

#include "cg_bridge/view_store.mm"
#include "cg_bridge/context_bytes.mm"

// What the C calls that make an image from pixels end in. Outside the guard
// on the graphics half of the file, as the view's store is: it is
// CoreGraphics and guest memory, which the macOS harness has, and m32run
// --skippad asks it there what the host is handed.
namespace ios32 {

namespace {

// The byte of a pixel that is no colour, in a copy the host draws from.
//
// Eight bits a component, thirty-two a pixel, and an alpha info that says
// the fourth byte is skipped: kCGImageAlphaNoneSkipFirst or NoneSkipLast. On
// iPhone OS the byte was skipped, whatever it held, and a guest that fills
// such a buffer itself -- a frame blitted through a table of {0, R, G, B} --
// leaves it zero. The simulator's CoreGraphics does not skip it everywhere:
// drawn scaled into an eight-bit destination without alpha, such an image is
// composited as if the byte were its alpha and the colours were already
// multiplied by it. With the byte zero that is the destination plus the
// source, each channel wrapping at 256, and a view that does not clear its
// context before drawing has every frame added onto the last. With the byte
// 0xFF it is the source, which is what CoreGraphics writes there itself when
// it draws into such a context.
//
// So where the host is given an image over such bytes it is given a copy in
// which the byte is 0xFF. The guest's buffer keeps what the guest wrote.
//
// Which byte: the alpha info names an end of the pixel read as one 32-bit
// word, and the byte order says how that word lies in memory. In the default
// order and kCGBitmapByteOrder32Big the first component is the first byte;
// in kCGBitmapByteOrder32Little it is the last.
//
//                  default, 32Big    32Little
//   NoneSkipFirst  byte 0 (XRGB)     byte 3 (BGRX)
//   NoneSkipLast   byte 3 (RGBX)     byte 0 (XBGR)
//
// The 16-bit orders are refused for these pixels by CGBitmapContextCreate and
// CGImageCreate alike, so there is nothing of theirs to copy. Sixteen-bit
// pixels of five bits a component are left as they are: CoreGraphics itself
// leaves the spare bit zero when it draws into such a context, so a zero
// there is what it already expects.
//
// IOS32_SKIP_PAD_OPAQUE=0 hands the host the guest's bytes as they are.
struct SkipPad {
    // The pad byte of every pixel, as the four bytes read as one word on this
    // little-endian host; zero where the format has none to fill.
    uint32_t mask = 0;
    // The row and how many pixels of it there are, for a row that is not a
    // whole number of words.
    uint32_t bpr = 0, width = 0;
};

bool skipPadOpaque() {
    static const bool on = [] {
        const char* v = getenv("IOS32_SKIP_PAD_OPAQUE");
        return !(v && v[0] == '0' && !v[1]);
    }();
    return on;
}

uint32_t skipPadMask(size_t bpc, size_t bpp, CGBitmapInfo info) {
    if (bpc != 8 || bpp != 32 || !skipPadOpaque()) return 0;
    const uint32_t alpha = info & kCGBitmapAlphaInfoMask;
    if (alpha != kCGImageAlphaNoneSkipFirst && alpha != kCGImageAlphaNoneSkipLast) return 0;
    const uint32_t order = info & kCGBitmapByteOrderMask;
    if (order != kCGBitmapByteOrderDefault && order != kCGBitmapByteOrder32Big &&
        order != kCGBitmapByteOrder32Little)
        return 0;
    const bool first_byte = (alpha == kCGImageAlphaNoneSkipFirst) !=
                            (order == kCGBitmapByteOrder32Little);
    return first_byte ? 0x000000FFu : 0xFF000000u;
}

SkipPad skipPadFor(size_t w, size_t bpc, size_t bpp, size_t bpr, CGBitmapInfo info) {
    SkipPad pad;
    if (bpr > UINT32_MAX || w > UINT32_MAX) return pad;
    pad.mask = skipPadMask(bpc, bpp, info);
    pad.bpr = static_cast<uint32_t>(bpr);
    pad.width = static_cast<uint32_t>(w);
    return pad;
}

// Rows that are whole words are one run of words, the bytes past a row's
// last pixel included: they are a copy's, and nothing reads them.
bool skipPadIsWords(const SkipPad& pad) { return pad.bpr && pad.bpr % 4 == 0; }

// The guest's bytes, copied with the pad byte filled: one pass where the rows
// are whole words, which is every buffer met so far.
void copySkipPadded(void* to, const void* from, size_t size, const SkipPad& pad) {
    if (!pad.mask) {
        memcpy(to, from, size);
        return;
    }
    auto* d = static_cast<uint8_t*>(to);
    auto* s = static_cast<const uint8_t*>(from);
    if (skipPadIsWords(pad)) {
        const size_t words = size / 4;
        for (size_t i = 0; i < words; ++i) {
            uint32_t v;
            memcpy(&v, s + i * 4, 4);
            v |= pad.mask;
            memcpy(d + i * 4, &v, 4);
        }
        memcpy(d + words * 4, s + words * 4, size - words * 4);
        return;
    }
    memcpy(to, from, size);
    const size_t at = pad.mask == 0x000000FFu ? 0 : 3;
    for (size_t row = 0; pad.bpr && row + at < size; row += pad.bpr)
        for (size_t x = 0, i = row + at; x < pad.width && i < size; ++x, i += 4) d[i] = 0xFF;
}

// Whether every pad byte there is 0xFF already, as it is in a context only
// CoreGraphics has drawn into: such bytes need no copy.
bool skipPadFilled(const void* bytes, size_t size, const SkipPad& pad) {
    if (!pad.mask) return true;
    auto* s = static_cast<const uint8_t*>(bytes);
    if (skipPadIsWords(pad)) {
        for (size_t i = 0; i + 4 <= size; i += 4) {
            uint32_t v;
            memcpy(&v, s + i, 4);
            if ((v & pad.mask) != pad.mask) return false;
        }
        return true;
    }
    const size_t at = pad.mask == 0x000000FFu ? 0 : 3;
    for (size_t row = 0; pad.bpr && row + at < size; row += pad.bpr)
        for (size_t x = 0, i = row + at; x < pad.width && i < size; ++x, i += 4)
            if (s[i] != 0xFF) return false;
    return true;
}

void freeSkipPadCopy(void*, const void* data, size_t) { free(const_cast<void*>(data)); }

// What a bitmap context drew, as an image: CGBitmapContextCreateImage, with
// the pad bytes filled where the context has them and they are not. The
// image is a picture of the context as it is now either way, so the copy
// stands for the one CoreGraphics would have made.
CGImageRef createBitmapContextImage(CGContextRef c) {
    if (!c) return nullptr;
    const void* bytes = CGBitmapContextGetData(c);
    if (!bytes) return CGBitmapContextCreateImage(c);
    const size_t w = CGBitmapContextGetWidth(c), h = CGBitmapContextGetHeight(c);
    const size_t bpr = CGBitmapContextGetBytesPerRow(c);
    const CGBitmapInfo info = CGBitmapContextGetBitmapInfo(c);
    const SkipPad pad = w && h && bpr >= w * 4
                            ? skipPadFor(w, CGBitmapContextGetBitsPerComponent(c),
                                         CGBitmapContextGetBitsPerPixel(c), bpr, info)
                            : SkipPad{};
    const size_t size = bpr * h;
    if (!pad.mask || skipPadFilled(bytes, size, pad)) return CGBitmapContextCreateImage(c);
    void* copy = malloc(size);
    if (!copy) return CGBitmapContextCreateImage(c);
    copySkipPadded(copy, bytes, size, pad);
    CGDataProviderRef provider = CGDataProviderCreateWithData(nullptr, copy, size, freeSkipPadCopy);
    if (!provider) {
        free(copy);
        return CGBitmapContextCreateImage(c);
    }
    // Interpolated, and of the default intent, as the image
    // CGBitmapContextCreateImage makes is.
    CGImageRef made = CGImageCreate(w, h, 8, 32, bpr, CGBitmapContextGetColorSpace(c), info,
                                    provider, nullptr, true, kCGRenderingIntentDefault);
    CGDataProviderRelease(provider);
    static std::atomic<int> said{0};
    if (made && said.fetch_add(1, std::memory_order_relaxed) < 2)
        NSLog(@"ios32: a %zux%zu bitmap context's image (bitmap info 0x%x) is made from a copy "
              @"with its skipped byte 0xFF", w, h, (unsigned)info);
    return made ? made : CGBitmapContextCreateImage(c);
}

// A data provider made over the guest's bytes, and the guest's bytes again.
//
// The provider holds a copy of its own -- see _CGDataProviderCreateWithData
// for why it cannot point at guest memory -- and a device's pointed at the
// guest's buffer. An app that keeps one provider over its frame buffer, draws
// into the buffer and makes an image from the provider each frame was shown
// the buffer as it was when the provider was made: the zeroes of a fresh
// malloc, every frame, four apps of one engine a black screen. So the copy is
// brought up to date from the guest's buffer wherever the guest is about to
// have an image made from it or drawn: an image then shows what the buffer
// holds then, which is what it showed on a device.
//
// Only while the guest's bytes are there to read. The release callback is the
// host's own, and the copy lives as long as the provider does.
struct GuestProviderBytes {
    uint32_t guest;
    uint32_t size;
    void* copy;
    CGDataProviderRef provider;
    SkipPad pad;
};
// By the provider itself, rather than by asking CGDataProviderGetInfo for the
// info a provider made by CGDataProviderCreateWithData was given: a refresh
// keyed on that never matched once in a run that made one such provider and
// drew from it every frame. The release callback, which is handed the info,
// takes the entry out by the provider written there.
std::mutex g_guest_providers_mutex;
std::unordered_map<const void*, GuestProviderBytes*> g_guest_providers;

void releaseGuestProviderBytes(void* info, const void*, size_t) {
    auto* p = static_cast<GuestProviderBytes*>(info);
    {
        std::lock_guard<std::mutex> held(g_guest_providers_mutex);
        auto it = g_guest_providers.find(p->provider);
        if (it != g_guest_providers.end() && it->second == p) g_guest_providers.erase(it);
    }
    free(p->copy);
    delete p;
}

// With a pad, the provider is one image's own: its copy has that image's
// skipped byte filled, here and at every refresh. See SkipPad.
CGDataProviderRef makeGuestProvider(GuestMemory& memory, uint32_t data, uint32_t size,
                                    const SkipPad& pad = {}) {
    if (!data || !size || memory.regionEnd(data) < static_cast<uint64_t>(data) + size) return nullptr;
    void* copy = malloc(size);
    if (!copy) return nullptr;
    copySkipPadded(copy, memory.host(data), size, pad);
    auto* info = new GuestProviderBytes{data, size, copy, nullptr, pad};
    CGDataProviderRef made =
        CGDataProviderCreateWithData(info, copy, size, releaseGuestProviderBytes);
    if (!made) {
        releaseGuestProviderBytes(info, copy, size);
        return nullptr;
    }
    {
        std::lock_guard<std::mutex> held(g_guest_providers_mutex);
        info->provider = made;
        g_guest_providers[made] = info;
    }
    static std::atomic<int> said{0};
    if (made && said.fetch_add(1, std::memory_order_relaxed) < 2)
        NSLog(@"ios32: a data provider over the guest's %u bytes at %#x", size, data);
    return made;
}

// A provider over the guest's bytes that is short of what an image made from
// it reads, made again at the length the image needs -- or null where it is
// not one of the guest's, is long enough, or the guest's memory does not run
// that far. A device's provider pointed at the guest's buffer and its image
// read from there whatever size it had been told; today's CGImageCreate
// measures the provider and answers null. One runtime makes its frame image
// over a width x height x 4 buffer from a provider it says is width x height
// bytes, and every frame it drew was an image that was never made: a black
// screen. The caller releases what this returns once the image holds it.
CGDataProviderRef guestProviderAtLeast(GuestMemory& memory, CGDataProviderRef provider,
                                       uint64_t needed) {
    uint32_t guest = 0, told = 0;
    {
        std::lock_guard<std::mutex> held(g_guest_providers_mutex);
        auto it = provider ? g_guest_providers.find(provider) : g_guest_providers.end();
        if (it == g_guest_providers.end() || it->second->size >= needed) return nullptr;
        guest = it->second->guest;
        told = it->second->size;
    }
    if (needed > (64u << 20) || memory.regionEnd(guest) < guest + needed) return nullptr;
    static std::atomic<int> said{0};
    if (said.fetch_add(1, std::memory_order_relaxed) < 4)
        NSLog(@"ios32: an image needs %llu bytes of a provider the guest made %u bytes long "
              @"at %#x; the guest's buffer runs that far, and it is read that far",
              (unsigned long long)needed, told, guest);
    return makeGuestProvider(memory, guest, static_cast<uint32_t>(needed));
}

// The provider an image with a skipped byte is made from: a copy of what
// `provider` holds with that byte 0xFF, or null where the provider's bytes
// have it so already or cannot be had. The caller releases it once the image
// holds it.
//
// Over one of the guest's buffers it is a provider of the same kind, read
// from the buffer now and again each time the image is drawn, at the length
// the image needs where the guest's buffer runs that far (see
// guestProviderAtLeast). The provider the guest made is left as it was: an
// image of another format may be made from it yet.
CGDataProviderRef skipPaddedProvider(GuestMemory& memory, CGDataProviderRef provider,
                                     uint64_t needed, const SkipPad& pad) {
    if (!provider || !pad.mask) return nullptr;
    uint32_t guest = 0, size = 0;
    {
        std::lock_guard<std::mutex> held(g_guest_providers_mutex);
        auto it = g_guest_providers.find(provider);
        if (it != g_guest_providers.end()) {
            guest = it->second->guest;
            size = it->second->size;
        }
    }
    if (guest) {
        if (needed > size && needed <= (64u << 20) && memory.regionEnd(guest) >= guest + needed)
            size = static_cast<uint32_t>(needed);
        if (CGDataProviderRef made = makeGuestProvider(memory, guest, size, pad)) return made;
    }
    CFDataRef held = CGDataProviderCopyData(provider);
    if (!held) return nullptr;
    const size_t length = static_cast<size_t>(CFDataGetLength(held));
    CGDataProviderRef made = nullptr;
    if (length && !skipPadFilled(CFDataGetBytePtr(held), length, pad)) {
        if (void* copy = malloc(length)) {
            copySkipPadded(copy, CFDataGetBytePtr(held), length, pad);
            made = CGDataProviderCreateWithData(nullptr, copy, length, freeSkipPadCopy);
            if (!made) free(copy);
        }
    }
    CFRelease(held);
    return made;
}

void refreshGuestProvider(GuestMemory& memory, CGDataProviderRef provider) {
    if (!provider) return;
    std::lock_guard<std::mutex> held(g_guest_providers_mutex);
    auto it = g_guest_providers.find(provider);
    if (it == g_guest_providers.end()) return;
    GuestProviderBytes* p = it->second;
    if (memory.regionEnd(p->guest) < static_cast<uint64_t>(p->guest) + p->size) return;
    copySkipPadded(p->copy, memory.host(p->guest), p->size, p->pad);
    // Said for the first few, with how much of the buffer is not zero: a black
    // picture is either a buffer the guest never drew into or a refresh that
    // never happened, and only this tells the two apart.
    static std::atomic<int> said{0};
    if (said.fetch_add(1, std::memory_order_relaxed) < 4) {
        size_t lit = 0;
        const uint8_t* b = static_cast<const uint8_t*>(p->copy);
        for (uint32_t i = 0; i < p->size; i += 64) lit += b[i] != 0;
        NSLog(@"ios32: an image's provider read the guest's %u bytes at %#x again (%zu of %u "
              @"samples not zero)", p->size, p->guest, lit, (p->size + 63) / 64);
    }
}

// The provider CGImageCreate is given for an image of this geometry over
// `provider`, where it is not `provider` itself: the copy with the skipped
// byte filled, or the longer one. Null means the guest's provider as it is,
// brought up to date. The caller releases what this returns.
//
// No alpha said and more bits a pixel than the components fill is a pixel
// with a byte skipped too: the image is made as skip last where the pair is
// refused -- see _CGImageCreate.
CGDataProviderRef imageProvider(GuestMemory& memory, CGDataProviderRef provider, size_t w, size_t h,
                                size_t bpc, size_t bpp, size_t bpr, size_t comps,
                                CGBitmapInfo info) {
    if (!provider) return nullptr;
    const bool padded = (info & kCGBitmapAlphaInfoMask) == kCGImageAlphaNone && comps &&
                        bpp > bpc * comps;
    const uint64_t needed = h && bpr ? uint64_t(bpr) * (h - 1) + (uint64_t(w) * bpp + 7) / 8 : 0;
    const SkipPad pad = skipPadFor(
        w, bpc, bpp, bpr,
        padded ? (info & ~kCGBitmapAlphaInfoMask) | kCGImageAlphaNoneSkipLast : info);
    // The copy is read from the guest's buffer as it is made, so the
    // provider the guest made is not read again for it.
    if (CGDataProviderRef own = skipPaddedProvider(memory, provider, needed, pad)) return own;
    refreshGuestProvider(memory, provider);
    // A provider the guest said was shorter than its image reads.
    return needed ? guestProviderAtLeast(memory, provider, needed) : nullptr;
}

// The bytes a guest wrote into its view's context, as the image they are
// drawn from. See _CGBitmapContextGetData and CgBridge::flushViewBytes.
//
// The buffer stands for a view's backing store on iPhone OS: eight bits a
// channel, BGRA. What the fourth byte was depended on the view. A view that
// is not opaque had a store with alpha, its colours multiplied by it, and the
// byte was that alpha. An opaque view's store had none: the byte was skipped,
// whatever it held, and a guest that wrote its frame into such a store was
// free to leave anything there. One does: its plain blits write 0xFF, and
// its blends -- a sprite with alpha, a fade -- shift the sum down a byte and
// leave zero.
//
// Read as alpha, a zero over colours that were never multiplied by it is the
// destination plus the source, and a view that does not clear its context
// before drawing has every frame added onto the last: the blended sprites,
// which were the text, came out as noise that changed from frame to frame
// while everything beside them was right. So an opaque view's bytes are an
// image without alpha, kCGImageAlphaNoneSkipFirst, made from a copy in which
// the skipped byte is 0xFF -- see SkipPad for why the byte is filled and not
// left to the format. The guest's buffer keeps what the guest wrote, as the
// store did. A view that is not opaque has its bytes read as they were:
// premultiplied.
//
// IOS32_VIEW_BYTES_OPAQUE=0 reads every view's bytes as premultiplied.
bool viewBytesOpaque() {
    static const bool on = [] {
        const char* v = getenv("IOS32_VIEW_BYTES_OPAQUE");
        return !(v && v[0] == '0' && !v[1]);
    }();
    return on;
}

CGImageRef makeViewBytesImage(const void* bytes, uint32_t w, uint32_t h, bool opaque) {
    if (!bytes || !w || !h) return nullptr;
    static CGColorSpaceRef const space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    if (!space) return nullptr;
    const size_t size = static_cast<size_t>(w) * h * 4;
    void* copy = malloc(size);
    if (!copy) return nullptr;
    // The pixel is B, G, R and the fourth byte in memory: the fourth is the
    // top byte of the word.
    SkipPad pad;
    if (opaque && viewBytesOpaque()) {
        pad.mask = 0xFF000000u;
        pad.bpr = w * 4;
        pad.width = w;
    }
    static std::atomic<int> said{0};
    if (pad.mask && said.load(std::memory_order_relaxed) < 1 &&
        !skipPadFilled(bytes, size, pad) && said.fetch_add(1, std::memory_order_relaxed) < 1)
        NSLog(@"ios32: an opaque view's %ux%u bytes are drawn without alpha, from a copy with "
              @"the skipped byte 0xFF: the guest left other values there", w, h);
    copySkipPadded(copy, bytes, size, pad);
    CGDataProviderRef provider = CGDataProviderCreateWithData(nullptr, copy, size, freeSkipPadCopy);
    if (!provider) {
        free(copy);
        return nullptr;
    }
    const CGBitmapInfo info =
        static_cast<CGBitmapInfo>(pad.mask ? kCGImageAlphaNoneSkipFirst
                                           : kCGImageAlphaPremultipliedFirst) |
        kCGBitmapByteOrder32Little;
    CGImageRef img = CGImageCreate(w, h, 8, 32, static_cast<size_t>(w) * 4, space, info, provider,
                                   nullptr, false, kCGRenderingIntentDefault);
    CGDataProviderRelease(provider);
    return img;
}

}  // namespace

void* CgBridge::viewBytesImage(const void* bytes, uint32_t w, uint32_t h, bool opaque) {
    return (void*)makeViewBytesImage(bytes, w, h, opaque);
}

void* CgBridge::guestProvider(GuestMemory& memory, uint32_t data, uint32_t size) {
    return (void*)makeGuestProvider(memory, data, size);
}

void* CgBridge::providerForImage(GuestMemory& memory, void* provider, size_t w, size_t h, size_t bpc,
                                 size_t bpp, size_t bpr, size_t comps, uint32_t info) {
    return (void*)imageProvider(memory, static_cast<CGDataProviderRef>(provider), w, h, bpc, bpp, bpr,
                                comps, info);
}

// Where in a provider over the guest's bytes the pixels of an image cut out
// of a larger one are: the part has a provider of CoreGraphics' own, which
// reads the bytes of the larger one's. Held by the part, with the provider.
struct PartOfAnImage {
    size_t at;      // the first byte of its first row
    size_t width;   // bytes
    size_t stride;  // of the larger image
    size_t rows;
};
static const char kPartOfAnImage = 0, kPartsProvider = 0;

static bool isGuestProvider(CGDataProviderRef provider) {
    std::lock_guard<std::mutex> held(g_guest_providers_mutex);
    return provider && g_guest_providers.count(provider);
}

void CgBridge::partOfImage(void* part, void* image, size_t x, size_t y) {
    auto of = static_cast<CGImageRef>(image);
    auto made = static_cast<CGImageRef>(part);
    if (!of || !made) return;
    CGDataProviderRef provider = CGImageGetDataProvider(of);
    PartOfAnImage p{};
    if (NSData* outer = objc_getAssociatedObject((id)of, &kPartOfAnImage)) {
        [outer getBytes:&p length:sizeof p];
        provider = (CGDataProviderRef)objc_getAssociatedObject((id)of, &kPartsProvider);
    } else if (!isGuestProvider(provider)) {
        return;
    }
    const size_t bits = CGImageGetBitsPerPixel(of);
    if (bits % 8) return;
    p.stride = CGImageGetBytesPerRow(of);
    p.at += y * p.stride + x * (bits / 8);
    p.width = CGImageGetWidth(made) * (bits / 8);
    p.rows = CGImageGetHeight(made);
    objc_setAssociatedObject((id)made, &kPartsProvider, (id)provider, OBJC_ASSOCIATION_RETAIN);
    objc_setAssociatedObject((id)made, &kPartOfAnImage, [NSData dataWithBytes:&p length:sizeof p],
                             OBJC_ASSOCIATION_RETAIN);
}

void CgBridge::refreshImage(GuestMemory& memory, void* image) {
    auto img = static_cast<CGImageRef>(image);
    if (!img) return;
    NSData* const part = objc_getAssociatedObject((id)img, &kPartOfAnImage);
    if (!part) return refreshGuestProvider(memory, CGImageGetDataProvider(img));
    // Its own pixels alone. A game draws a hundred of them a frame out of one
    // picture of all its sprites.
    PartOfAnImage p{};
    [part getBytes:&p length:sizeof p];
    std::lock_guard<std::mutex> held(g_guest_providers_mutex);
    auto it = g_guest_providers.find(objc_getAssociatedObject((id)img, &kPartsProvider));
    if (it == g_guest_providers.end() || !p.rows) return;
    const GuestProviderBytes* const from = it->second;
    if (p.at + p.stride * (p.rows - 1) + p.width > from->size ||
        memory.regionEnd(from->guest) < static_cast<uint64_t>(from->guest) + from->size)
        return;
    for (size_t row = 0, at = p.at; row < p.rows; ++row, at += p.stride)
        copySkipPadded(static_cast<uint8_t*>(from->copy) + at,
                       memory.host(from->guest + static_cast<uint32_t>(at)), p.width, from->pad);
}

// The images given to a layer in this turn, held until it is over, and the
// session they are of. Core Animation copies an image's bytes as it commits
// the turn's changes, once an image. Today's UIKit may commit them from an
// observer of the main run loop as soon as the loop has woken, not only
// before it sleeps, so these are read again by the first observer of
// whatever the loop does next.
static std::mutex g_shown_images_mutex;
static std::vector<CGImageRef> g_shown_images;
static uint64_t g_shown_images_session = 0;

static void readShownImages() {
    std::vector<CGImageRef> shown;
    uint64_t session = 0;
    {
        std::lock_guard<std::mutex> held(g_shown_images_mutex);
        if (g_shown_images.empty()) return;
        shown.swap(g_shown_images);
        session = g_shown_images_session;
    }
    ObjCBridge* const objc = ObjCBridge::live();
    const bool its = objc && objc->serial() == session && !objc->isShutDown();
    for (CGImageRef image : shown) {
        if (its) CgBridge::refreshImage(objc->memory(), image);
        CGImageRelease(image);
    }
}

void CgBridge::imageIsShown(ObjCBridge& objc, void* image) {
    auto img = static_cast<CGImageRef>(image);
    if (!img || (!isGuestProvider(CGImageGetDataProvider(img)) &&
                 !objc_getAssociatedObject((id)img, &kPartOfAnImage)))
        return;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        CFRunLoopObserverRef before = CFRunLoopObserverCreateWithHandler(
            kCFAllocatorDefault, kCFRunLoopAllActivities, true, INT32_MIN,
            ^(CFRunLoopObserverRef, CFRunLoopActivity) { readShownImages(); });
        CFRunLoopAddObserver(CFRunLoopGetMain(), before, kCFRunLoopCommonModes);
        CFRelease(before);
    });
    std::vector<CGImageRef> old;
    {
        std::lock_guard<std::mutex> held(g_shown_images_mutex);
        if (g_shown_images_session != objc.serial()) {
            old.swap(g_shown_images);
            g_shown_images_session = objc.serial();
        }
        if (std::find(g_shown_images.begin(), g_shown_images.end(), img) == g_shown_images.end())
            g_shown_images.push_back(CGImageRetain(img));
    }
    for (CGImageRef gone : old) CGImageRelease(gone);
    refreshImage(objc.memory(), img);
}

void* CgBridge::bitmapContextImage(void* ctx) {
    return (void*)createBitmapContextImage(static_cast<CGContextRef>(ctx));
}

// A row of a bitmap context that is not a whole number of pixels.
//
// A guest sizes a label's bitmap from the text's measured width, a float:
// the width is the float truncated and the row is the float times four,
// truncated -- 120 pixels and 483 bytes for a width of 120.77. The
// CoreGraphics of iPhone OS made a context of that; it walked each row from
// its start and the three bytes past the last pixel were nobody's. Today's
// refuses any row that is not a multiple of the pixel's bytes, for a context
// (an image may still have one), and the guest is handed NULL: the image of
// a NULL context is NULL, the UIImage made of it nil, and a nil put in a
// dictionary raises.
//
// So a context refused with such a row is asked for again with the row
// rounded down to whole pixels, which still holds the width (the test
// below) and is never more than the guest allocated for. The bytes are the
// guest's own, where it put them. What differs from the device is where a
// row starts: every 480 bytes here and every 483 there. Inside CoreGraphics
// nothing can tell -- what is drawn into the context is what its image
// shows -- and a guest that reads the bytes itself at its own stride reads
// rows that drift by the difference, which is the smaller harm beside no
// context at all. A context that is refused for any other reason is still
// refused.
size_t CgBridge::wholePixelRow(size_t w, size_t bpc, size_t bpr, void* space, uint32_t info) {
    if (!w || !bpr) return 0;
    const size_t colours =
        space ? CGColorSpaceGetNumberOfComponents(static_cast<CGColorSpaceRef>(space)) : 0;
    const bool alpha = (info & kCGBitmapAlphaInfoMask) != kCGImageAlphaNone;
    // The bytes of a pixel: a component each at eight bits and wider, and
    // three components of five bits packed in two bytes.
    size_t pixel = 0;
    if (bpc == 8 || bpc == 16 || bpc == 32) pixel = (colours + (alpha ? 1 : 0)) * (bpc / 8);
    else if (bpc == 5) pixel = 2;
    if (pixel < 2 || bpr % pixel == 0) return 0;
    const size_t whole = bpr / pixel * pixel;
    return whole / pixel >= w ? whole : 0;
}

// The pixel formats a bitmap context of iOS is made in. An iPhone 5 on iOS
// 9.0.2 makes one of these and refuses everything else with NULL, as the
// Quartz 2D guide's table for iOS has said since iPhone OS 2: alpha alone at
// eight bits; grey at eight bits with no alpha, or with alpha alone; RGB at
// five bits a component with the first of sixteen skipped; and RGB at eight
// bits in thirty-two, premultiplied or skipping the alpha, first or last, in
// either byte order. Today's CoreGraphics also makes sixteen bits and floats
// a component, grey with alpha and CMYK, which no app of the era was made
// with, since none of them was there to be had
// (tools/devprobe/cases/fw_graphics.m, fw.graphics.CGBitmapContextCreate).
bool CgBridge::iosMakesBitmapContext(size_t bpc, void* space, uint32_t info) {
    if (info & kCGBitmapFloatComponents) return false;
    const uint32_t alpha = info & kCGBitmapAlphaInfoMask;
    if (!space) return bpc == 8 && alpha == kCGImageAlphaOnly;
    switch (CGColorSpaceGetModel(static_cast<CGColorSpaceRef>(space))) {
        case kCGColorSpaceModelMonochrome:
            return bpc == 8 && (alpha == kCGImageAlphaNone || alpha == kCGImageAlphaOnly);
        case kCGColorSpaceModelRGB:
            if (bpc == 5) return alpha == kCGImageAlphaNoneSkipFirst;
            return bpc == 8 && (alpha == kCGImageAlphaPremultipliedLast ||
                                alpha == kCGImageAlphaPremultipliedFirst ||
                                alpha == kCGImageAlphaNoneSkipLast ||
                                alpha == kCGImageAlphaNoneSkipFirst);
        default:
            return false;
    }
}

// A colour space by name. CoreGraphics on iOS 9.0 matched no colour from one
// space to another: a grey of 0.5 in the generic RGB, the generic grey, the
// generic linear RGB or ITU-R 709 fills a context of the device's RGB with
// 0x80, as sRGB and Adobe RGB do, where today's converts it -- 0x92, 0x92,
// 0xBC and 0x78. So a name of an RGB space makes the device's RGB, a name of
// a grey one the device's grey, and the generic CMYK the device's CMYK; and
// a name iOS 9.0 did not have -- Display P3 came in 9.3, and every extended,
// linear-sRGB and HDR space after -- makes nothing, as it made nothing there
// (an iPhone 5 on iOS 9.0.2, fw.graphics.colorSpace.<name>). The generic XYZ
// is the host's: no model of the era's had it to draw with.
void* CgBridge::namedColorSpace(const void* name) {
    if (!name || CFGetTypeID(static_cast<CFTypeRef>(name)) != CFStringGetTypeID()) return nullptr;
    const auto n = static_cast<CFStringRef>(name);
    enum Family { kRGB, kGray, kCMYK, kHost };
    static const struct {
        CFStringRef name;
        Family family;
    } kIOS90[] = {
        {kCGColorSpaceGenericRGB, kRGB},     {kCGColorSpaceGenericRGBLinear, kRGB},
        {kCGColorSpaceAdobeRGB1998, kRGB},   {kCGColorSpaceSRGB, kRGB},
        {kCGColorSpaceACESCGLinear, kRGB},   {kCGColorSpaceITUR_709, kRGB},
        {kCGColorSpaceITUR_2020, kRGB},      {kCGColorSpaceROMMRGB, kRGB},
        {kCGColorSpaceDCIP3, kRGB},          {kCGColorSpaceGenericGray, kGray},
        {kCGColorSpaceGenericGrayGamma2_2, kGray}, {kCGColorSpaceGenericCMYK, kCMYK},
        {kCGColorSpaceGenericXYZ, kHost},
    };
    for (const auto& k : kIOS90) {
        if (!CFEqual(n, k.name)) continue;
        switch (k.family) {
            case kRGB: return (void*)CGColorSpaceCreateDeviceRGB();
            case kGray: return (void*)CGColorSpaceCreateDeviceGray();
            case kCMYK: return (void*)CGColorSpaceCreateDeviceCMYK();
            case kHost: return (void*)CGColorSpaceCreateWithName(n);
        }
    }
    return nullptr;
}

// An image decoded from a PNG or a JPEG, in the device's space of its model:
// iOS 9 drew a decoded image's samples as they were, whatever its gAMA,
// sRGB or ICC chunk said -- a PNG of gamma 1.0 whose pixel is (200, 100, 50)
// draws as (200, 100, 50) there and as (229, 168, 122) through today's
// colour management. An image that cannot be given another space (an
// indexed one, a mask) is as it was. A sixteen-bit image still draws as this
// host draws it: the device made each channel eight bits before it
// premultiplied (0xFF12 under an alpha of 0x8034 drew 0x80 there, 0x7F here),
// and its bits and bytes are the guest's to read as sixteen.
void* CgBridge::deviceSpacedImage(void* image) {
    auto img = static_cast<CGImageRef>(image);
    if (!img) return nullptr;
    CGColorSpaceRef space = CGImageGetColorSpace(img);
    if (!space) return image;
    CGColorSpaceRef device = nullptr;
    switch (CGColorSpaceGetModel(space)) {
        case kCGColorSpaceModelRGB: device = CGColorSpaceCreateDeviceRGB(); break;
        case kCGColorSpaceModelMonochrome: device = CGColorSpaceCreateDeviceGray(); break;
        default: return image;
    }
    CGImageRef copy = CGImageCreateCopyWithColorSpace(img, device);
    CGColorSpaceRelease(device);
    if (!copy) return image;
    CGImageRelease(img);
    return (void*)copy;
}

// What UIImagePNGRepresentation hands the guest: the PNG today's ImageIO
// writes, without the two chunks iOS 9's did not. An eXIf of 120 bytes is
// written into every PNG now and was into none; and a pHYs is written now
// for an image of scale 1 too, at 72 dots an inch (2835 a metre), where
// iOS 9 wrote one only for another scale -- an image of scale 2 had its pHYs
// there, and keeps it here. A chunk is its own length, type, data and CRC,
// so one taken out whole leaves every other as it was: the 312 bytes of a
// 3x2 RGBA image are the device's 159, byte for byte
// (fw.graphics.encode.PNG.rgba). Bytes that do not read as a PNG to the
// end go as they came.
void* CgBridge::pngAsIOS9Wrote(void* data) {
    auto in = static_cast<CFDataRef>(data);
    if (!in) return nullptr;
    const uint8_t* p = CFDataGetBytePtr(in);
    const size_t n = static_cast<size_t>(CFDataGetLength(in));
    static const uint8_t kSignature[8] = {0x89, 'P', 'N', 'G', 0x0D, 0x0A, 0x1A, 0x0A};
    auto same = [&] { return (void*)CFRetain(in); };
    if (n < 8 || memcmp(p, kSignature, 8) != 0) return same();
    auto be32 = [&](size_t at) {
        return static_cast<uint32_t>(p[at]) << 24 | static_cast<uint32_t>(p[at + 1]) << 16 |
               static_cast<uint32_t>(p[at + 2]) << 8 | p[at + 3];
    };
    std::vector<std::pair<size_t, size_t>> kept;  // (start, length) of each chunk kept
    bool dropped = false;
    for (size_t at = 8; at < n;) {
        if (at + 12 > n) return same();
        const size_t len = be32(at);
        if (len > n - at - 12) return same();
        const uint8_t* type = p + at + 4;
        const bool exif = !memcmp(type, "eXIf", 4);
        const bool plain_phys = !memcmp(type, "pHYs", 4) && len == 9 && be32(at + 8) == be32(at + 12) &&
                                (be32(at + 8) == 2835 || be32(at + 8) == 2834) && p[at + 16] == 1;
        if (exif || plain_phys) dropped = true;
        else kept.emplace_back(at, len + 12);
        at += len + 12;
    }
    if (!dropped) return same();
    CFMutableDataRef out = CFDataCreateMutable(kCFAllocatorDefault, 0);
    CFDataAppendBytes(out, p, 8);
    for (const auto& k : kept) CFDataAppendBytes(out, p + k.first, static_cast<CFIndex>(k.second));
    return (void*)out;
}

namespace {
bool denormal(float v) {
    uint32_t bits;
    memcpy(&bits, &v, 4);
    return (bits & 0x7F800000u) == 0 && (bits & 0x007FFFFFu) != 0;
}
float noughtOf(float v) { return std::signbit(v) ? -0.0f : 0.0f; }
void raiseFlags(uint32_t flags) {
    if (fpMode()) fpsrWrite(fpsrRead() | flags);
}
}  // namespace

// CoreGraphics' geometry -- CGAffineTransformScale, CGRectInset, the rest --
// was NEON's on an armv7 iPhone, and NEON runs under ARMv7's standard value
// whatever FPSCR says: flush to zero. The identity scaled by the denormal
// 0x00000010 is nought there with IDC raised, under the FPSCR a thread
// starts with and under one with FZ and DN clear alike; here the host's
// arithmetic under the host's FPCR kept the denormal and raised nothing
// (fp.CGAffineTransformScale:identity,denormal,1.*). So the CGFloats the
// geometry calls read are read as NEON reads them, and their answers are
// written as NEON leaves them. IDC and UFC go into the thread's FPSR, where
// VMRS reads the guest's flags from; with FPSCR's mode off (IOS32_FP_MODE=0)
// nothing is raised, as nothing else is.
float CgBridge::neonInput(float v) {
    if (!denormal(v)) return v;
    raiseFlags(0x80u);  // IDC
    return noughtOf(v);
}

float CgBridge::neonResult(float v) {
    if (!denormal(v)) return v;
    raiseFlags(0x08u);  // UFC
    return noughtOf(v);
}

// The bitmap info a context or an image is answered with: without the pixel
// format today's CoreGraphics puts in bits 16 to 19 of a packed sixteen-bit
// pixel (kCGImagePixelFormatRGB555, 0x10000), which iOS 9 had no word for --
// a five-bit context skipping its first bit is 0x6 there, 0x10006 here.
uint32_t CgBridge::guestBitmapInfo(uint32_t info) {
    return info & ~static_cast<uint32_t>(kCGImagePixelFormatMask);
}

void* CgBridge::bitmapContext(void* bytes, size_t w, size_t h, size_t bpc, size_t bpr,
                              void* space, uint32_t info) {
    if (!iosMakesBitmapContext(bpc, space, info)) return nullptr;
    CGColorSpaceRef cs = static_cast<CGColorSpaceRef>(space);
    CGContextRef made = CGBitmapContextCreate(bytes, w, h, bpc, bpr, cs, info);
    if (made) return (void*)made;
    const size_t whole = wholePixelRow(w, bpc, bpr, space, info);
    if (!whole) return nullptr;
    made = CGBitmapContextCreate(bytes, w, h, bpc, whole, cs, info);
    static std::atomic<int> said{0};
    if (made && said.fetch_add(1, std::memory_order_relaxed) < 1)
        NSLog(@"ios32: a %zux%zu bitmap context with rows of %zu bytes, which is not a whole "
              @"number of pixels, is made with rows of %zu", w, h, bpr, whole);
    return (void*)made;
}

// The three shows of glyphs CoreGraphics had before CoreText.
//
// CGContextShowGlyphsAtPoint, CGContextShowGlyphsAtPositions and
// CGContextShowGlyphsWithAdvances drew with the font, the size and the text
// matrix a context had been given. The OS still has the names and still
// draws them, and a guest's call goes to the OS's own (see oldGlyphs below).
// What follows is the drawing that stood in for them while they were taken
// to draw nothing, kept behind IOS32_OLD_GLYPHS=ours and for a system that
// has lost one of the names: CTFontDrawGlyphs, which takes a position for
// each glyph and reads the context's text matrix itself: it maps each
// position through that matrix, translation and all, and draws the glyph's
// outline through the matrix's linear part.
//
// So the font made for the drawing has no matrix of its own. It used to be
// made with the text matrix as its font matrix, and the positions were
// worked out in user space: every outline was transformed twice and every
// position once too often. With the identity nothing shows of that, which is
// what a game drawing its labels into a texture has. The usual text matrix
// under UIKit is (1, 0, 0, -1): the context is flipped and the text is
// flipped back. Twice is not at all, and the positions' y changed sign: the
// label was drawn upside down above its bitmap, which is to say nowhere.
//
// What each of the three does, as measured against CoreGraphics on a Mac,
// which still draws them (m32run --showglyphs repeats the measurement):
//
//   AtPoint       the text position becomes (x, y); each glyph is drawn there
//                 and the position moves on by the glyph's own advance along
//                 the text matrix's x axis: (adv * a, adv * b). It is left
//                 past the last glyph.
//   AtPositions   the positions are in text space, mapped through the whole
//                 text matrix. The text position is left as it was.
//   WithAdvances  from the text position; the advances are in user space,
//                 unlike everything else here, so they are taken back into
//                 text space through the inverse of the matrix's linear
//                 part. The position is left the sum of them further on.
//
// A glyph's advance is in the font's units: size / unitsPerEm of a point.
namespace {

void drawGlyphs(CGContextRef c, CGFontRef font, CGFloat size, const CGGlyph* glyphs,
                const CGPoint* positions, size_t count) {
    CTFontRef made = CTFontCreateWithGraphicsFont(font, size, nullptr, nullptr);
    if (!made) return;
    CTFontDrawGlyphs(made, glyphs, positions, count, c);
    CFRelease(made);
}

}  // namespace

void CgBridge::showGlyphsAtPoint(void* ctx, void* font_, double size, double x, double y,
                                 const uint16_t* glyphs, size_t count) {
    auto c = static_cast<CGContextRef>(ctx);
    auto font = static_cast<CGFontRef>(font_);
    const int em = font ? CGFontGetUnitsPerEm(font) : 0;
    if (!c || em <= 0 || !glyphs || !count) return;
    std::vector<int> adv(count, 0);
    CGFontGetGlyphAdvances(font, glyphs, count, adv.data());
    std::vector<CGPoint> pos(count);
    CGFloat pen = 0;
    for (size_t i = 0; i < count; ++i) {
        pos[i] = CGPointMake(pen, 0);
        pen += adv[i] * size / em;
    }
    CGContextSetTextPosition(c, x, y);
    const CGAffineTransform tm = CGContextGetTextMatrix(c);
    drawGlyphs(c, font, size, glyphs, pos.data(), count);
    CGContextSetTextPosition(c, x + pen * tm.a, y + pen * tm.b);
}

void CgBridge::showGlyphsAtPositions(void* ctx, void* font, double size, const uint16_t* glyphs,
                                     const double* positions, size_t count) {
    auto c = static_cast<CGContextRef>(ctx);
    if (!c || !font || !glyphs || !positions || !count) return;
    std::vector<CGPoint> pos(count);
    for (size_t i = 0; i < count; ++i) pos[i] = CGPointMake(positions[2 * i], positions[2 * i + 1]);
    const CGPoint was = CGContextGetTextPosition(c);
    drawGlyphs(c, static_cast<CGFontRef>(font), size, glyphs, pos.data(), count);
    CGContextSetTextPosition(c, was.x, was.y);
}

void CgBridge::showGlyphsWithAdvances(void* ctx, void* font, double size, const uint16_t* glyphs,
                                      const double* advances, size_t count) {
    auto c = static_cast<CGContextRef>(ctx);
    if (!c || !glyphs || !advances || !count) return;
    const CGPoint start = CGContextGetTextPosition(c);
    const CGAffineTransform tm = CGContextGetTextMatrix(c);
    const CGFloat det = tm.a * tm.d - tm.b * tm.c;
    // A matrix that flattens text to a line has no way back and nothing to
    // draw; the position still moves.
    const bool drawn = font && det != 0;
    std::vector<CGPoint> pos(drawn ? count : 0);
    CGFloat ux = 0, uy = 0;
    for (size_t i = 0; i < count; ++i) {
        if (drawn)
            pos[i] = CGPointMake((ux * tm.d - uy * tm.c) / det, (uy * tm.a - ux * tm.b) / det);
        ux += advances[2 * i];
        uy += advances[2 * i + 1];
    }
    if (drawn) drawGlyphs(c, static_cast<CGFontRef>(font), size, glyphs, pos.data(), count);
    CGContextSetTextPosition(c, start.x + ux, start.y + uy);
}

// The three shows handed to the OS's own functions, which is what a guest's
// call does unless it is asked otherwise.
//
// The drawing above was written on the belief that the OS draws nothing for
// them since iOS 7. The same was believed of CGContextShowText,
// CGContextShowTextAtPoint, CGContextSelectFont and CGContextShowGlyphs,
// which no arm here answers and today's OS draws. For these three it was
// measured on a simulator: screens whose labels are drawn with AtPoint and
// with AtPositions are the same picture drawn here and drawn by the OS, and
// m32run --oldglyphs draws all three both ways through oldGlyphs and counts
// the ink. So the OS draws them, and with that it does what the drawing
// above does not: the character spacing AtPoint adds, a font that comes back
// with the graphics state, a font chosen by CGContextSelectFont.
//
// Each of the three is forwarded with the guest's own arguments: the glyphs
// as they are, the positions and the advances at this side's widths, to the
// function of the same name, the way the generated pass-through forwards
// CGContextShowGlyphs (IOS32_GEN in generated_marshal.h) -- through a weak name of
// the symbol, so one a system no longer has is not called. The font and the
// size reach the context as the guest set them, and the text position is the
// context's own: nothing is recorded here and nothing is read back.
//
// IOS32_OLD_GLYPHS=ours is the way back to the CoreText drawing, and a
// system without all three of the names takes it too: then the font and the
// size are recorded as they are set (text_), since a context does not give
// them back. Read once. Any other value, `os` among them, and unset, is the
// OS.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
extern "C" __attribute__((weak_import)) decltype(CGContextShowGlyphsAtPoint)
    ios32_os_CGContextShowGlyphsAtPoint __asm("_CGContextShowGlyphsAtPoint");
extern "C" __attribute__((weak_import)) decltype(CGContextShowGlyphsAtPositions)
    ios32_os_CGContextShowGlyphsAtPositions __asm("_CGContextShowGlyphsAtPositions");
extern "C" __attribute__((weak_import)) decltype(CGContextShowGlyphsWithAdvances)
    ios32_os_CGContextShowGlyphsWithAdvances __asm("_CGContextShowGlyphsWithAdvances");
#pragma clang diagnostic pop

bool CgBridge::oldGlyphsGoToTheOS() {
    static const bool os = [] {
        const char* v = getenv("IOS32_OLD_GLYPHS");
        if (v && strcmp(v, "ours") == 0) {
            NSLog(@"ios32: IOS32_OLD_GLYPHS=ours: CGContextShowGlyphsAtPoint, AtPositions and "
                  @"WithAdvances are drawn with CoreText, not forwarded to the OS's own");
            return false;
        }
        if (!&ios32_os_CGContextShowGlyphsAtPoint || !&ios32_os_CGContextShowGlyphsAtPositions ||
            !&ios32_os_CGContextShowGlyphsWithAdvances) {
            NSLog(@"ios32: the system has not all of CGContextShowGlyphsAtPoint, AtPositions "
                  @"and WithAdvances; they are drawn with CoreText");
            return false;
        }
        return true;
    }();
    return os;
}

void CgBridge::osShowGlyphsAtPoint(void* ctx, double x, double y, const uint16_t* glyphs,
                                   size_t count) {
    if (!ctx || !glyphs || !count || !&ios32_os_CGContextShowGlyphsAtPoint) return;
    ios32_os_CGContextShowGlyphsAtPoint(static_cast<CGContextRef>(ctx), x, y, glyphs, count);
}

void CgBridge::osShowGlyphsAtPositions(void* ctx, const uint16_t* glyphs, const double* positions,
                                       size_t count) {
    static_assert(sizeof(CGPoint) == 2 * sizeof(double), "a CGPoint is two doubles here");
    if (!ctx || !glyphs || !positions || !count || !&ios32_os_CGContextShowGlyphsAtPositions)
        return;
    ios32_os_CGContextShowGlyphsAtPositions(static_cast<CGContextRef>(ctx), glyphs,
                                            reinterpret_cast<const CGPoint*>(positions), count);
}

void CgBridge::osShowGlyphsWithAdvances(void* ctx, const uint16_t* glyphs, const double* advances,
                                        size_t count) {
    static_assert(sizeof(CGSize) == 2 * sizeof(double), "a CGSize is two doubles here");
    if (!ctx || !glyphs || !advances || !count || !&ios32_os_CGContextShowGlyphsWithAdvances)
        return;
    ios32_os_CGContextShowGlyphsWithAdvances(static_cast<CGContextRef>(ctx), glyphs,
                                             reinterpret_cast<const CGSize*>(advances), count);
}

// The guest's calls that end in the three shows, and the two that give a
// context the font and the size they draw with: _CGContextSetFont,
// _CGContextSetFontSize, _CGContextShowGlyphsAtPoint, ...AtPositions and
// ...WithAdvances. Outside the guard on the graphics half of the file, so
// that the macOS harness can make the calls as a guest makes them (m32run
// --oldglyphs).
//
// A CGFloat is one word over there, a CGPoint and a CGSize two floats.
//
// By default all five are the OS's: the setters are forwarded and nothing
// else, the shows are forwarded with the arguments widened. With the CoreText
// drawing (see oldGlyphsGoToTheOS) the setters are forwarded and recorded,
// and the shows are drawn with what was recorded: a context whose font was
// never set through CGContextSetFont has none here and nothing is drawn.
bool CgBridge::oldGlyphs(const Sym& sym, Interpreter& interpreter, GuestMemory& memory,
                         ObjCBridge& objc) {
    const bool set_font = sym == "_CGContextSetFont";
    const bool set_size = sym == "_CGContextSetFontSize";
    const bool at_point = sym == "_CGContextShowGlyphsAtPoint";
    const bool at_positions = sym == "_CGContextShowGlyphsAtPositions";
    const bool with_advances = sym == "_CGContextShowGlyphsWithAdvances";
    if (!set_font && !set_size && !at_point && !at_positions && !with_advances) return false;
    ++calls_;
    CpuState& cpu = interpreter.cpu();
    uint32_t core = 0, stack = 0;
    auto u = [&]() -> uint32_t {
        if (core < 4) return cpu.r[core++];
        const uint32_t v = memory.read<uint32_t>(cpu.sp() + stack);
        stack += 4;
        return v;
    };
    auto cgf = [&]() -> CGFloat {
        const uint32_t bits = u();
        float v;
        memcpy(&v, &bits, 4);
        return static_cast<CGFloat>(v);
    };
    // A context a view's -drawRect: was handed and the guest kept is its
    // view's store; see keptContext.
    auto obj = [&](uint32_t g) -> void* {
        return g ? keptContext(objc.objectFor(g), objc) : nullptr;
    };
    auto c = static_cast<CGContextRef>(obj(u()));
    const bool os = oldGlyphsGoToTheOS();
    if (set_font) {
        auto f = static_cast<CGFontRef>(obj(u()));
        if (!c) return true;
        if (!os) {
            TextState& t = text_[c];
            if (t.font != f) {
                if (t.font) CGFontRelease(static_cast<CGFontRef>(t.font));
                t.font = f ? (void*)CGFontRetain(f) : nullptr;
            }
        }
        if (f) CGContextSetFont(c, f);
        return true;
    }
    if (set_size) {
        const CGFloat v = cgf();
        if (!c) return true;
        CGContextSetFontSize(c, v);
        if (!os) text_[c].size = static_cast<float>(v);  // no getter; see CGFont
        return true;
    }
    // The three shows: the glyphs, and for two of them a pair of floats for
    // each glyph.
    const CGFloat x = at_point ? cgf() : 0, y = at_point ? cgf() : 0;
    const uint32_t glyphs_at = u();
    const uint32_t pairs_at = at_point ? 0 : u();
    const size_t count = u();
    if (!c || !glyphs_at || !count || count > (1 << 20) ||
        memory.regionEnd(glyphs_at) < glyphs_at + 2ull * count ||
        (!at_point && memory.regionEnd(pairs_at) < pairs_at + 8ull * count))
        return true;
    std::vector<CGGlyph> g(count);
    memcpy(g.data(), memory.host(glyphs_at), 2 * count);
    std::vector<double> pairs(at_point ? 0 : 2 * count);
    for (size_t i = 0; i < pairs.size(); ++i)
        pairs[i] = memory.read<float>(pairs_at + 4 * static_cast<uint32_t>(i));
    if (os) {
        if (at_point) osShowGlyphsAtPoint(c, x, y, g.data(), count);
        else if (at_positions) osShowGlyphsAtPositions(c, g.data(), pairs.data(), count);
        else osShowGlyphsWithAdvances(c, g.data(), pairs.data(), count);
        return true;
    }
    auto it = text_.find(c);
    void* font = it != text_.end() ? it->second.font : nullptr;
    const double size = it != text_.end() ? it->second.size : 0;
    if (at_point) {
        if (font) showGlyphsAtPoint(c, font, size, x, y, g.data(), count);
    } else if (at_positions) {
        if (font) showGlyphsAtPositions(c, font, size, g.data(), pairs.data(), count);
    } else {
        // Drawn or not, the text position moves on.
        showGlyphsWithAdvances(c, font, size, g.data(), pairs.data(), count);
    }
    return true;
}

size_t CgBridge::guestProvidersAlive() {
    std::lock_guard<std::mutex> held(g_guest_providers_mutex);
    return g_guest_providers.size();
}

// What is kept here by an object's address, let go of with the guest's last
// reference to the object. These were kept for the session while every object
// the guest was handed lived that long. One that can go (see
// ObjCBridge::guestGaveBackWhatItMade) leaves its address to the next object
// malloc puts there, and a colour of four components would have been
// mirrored into the two-component mirror of the grey that had the address
// before it. A mirror asked for again is made again; the old one stays in
// the guest's heap, as it did.
void CgBridge::forgetObject(const void* object) {
    if (!object) return;
    color_components_.erase(object);
    image_decodes_.erase(object);
}

}  // namespace ios32

#if !TARGET_OS_IPHONE

namespace ios32 {
bool CgBridge::call(const std::string& sym, Interpreter& interpreter, GuestMemory& memory,
                    ObjCBridge& objc, std::string*) {
    // The old shows of glyphs are answered here too, so that m32run
    // --oldglyphs can make the calls a guest makes; see oldGlyphs.
    if (oldGlyphs(Sym(sym), interpreter, memory, objc)) return true;
    return network(sym, interpreter, objc) || foundation(sym, interpreter, memory, objc);
}
void CgBridge::flushViewBytes(void*, void*) {}
void CgBridge::noteDrawRect(void* view, void* ctx) { beginDrawRect(view, ctx); }
void CgBridge::flushLayerBytes(void*, void*) {}
}  // namespace ios32

#else

#include <mach-o/dyld.h>  // NSVersionOf{Link,Run}TimeLibrary

#include <mutex>
#include <unordered_map>

#include <Accelerate/Accelerate.h>  // vImage, whose buffer is the guest's
#include <AVFoundation/AVFoundation.h>  // AVMakeRectWithAspectRatioInsideRect
#include <CoreGraphics/CoreGraphics.h>
#include <CoreText/CoreText.h>
#include <UIKit/UIKit.h>

#include "ios32/era_text.h"
#include "cg_bridge/character_table.mm"

namespace ios32 {

namespace {

// A system font an app of this era asked for by name and today's iOS does not
// have. The East Asian faces were replaced wholesale -- STHeiti by Hiragino,
// PingFang and Apple SD Gothic Neo -- and CGFontCreateWithFontName answers
// NULL for the old names. A guest that picks "STHeitiJ-Light" for Japanese
// followed the NULL into its font manager at launch. Answered with the
// system face for the same language, which is what the old name was.
CGFontRef retiredSystemFont(CFStringRef name) {
    if (!name) return nullptr;
    NSString* n = (__bridge NSString*)name;
    struct Era { const char* prefix; const char* language; };
    static const Era kEra[] = {
        {"STHeitiJ", "ja"},      {"HiraKaku", "ja"},      {"HiraMin", "ja"},
        {"STHeitiK", "ko"},      {"AppleGothic", "ko"},   {"STHeitiSC", "zh-Hans"},
        {"STHeitiTC", "zh-Hant"}, {"STHeiti", "zh-Hans"}, {"STXihei", "zh-Hans"},
    };
    const char* language = nullptr;
    for (const Era& e : kEra) {
        if ([n hasPrefix:@(e.prefix)]) {
            language = e.language;
            break;
        }
    }
    if (!language) return nullptr;
    const bool heavy = [n rangeOfString:@"Medium"].location != NSNotFound ||
                       [n rangeOfString:@"Bold"].location != NSNotFound ||
                       [n hasSuffix:@"W6"];
    CTFontRef ui = CTFontCreateUIFontForLanguage(
        heavy ? kCTFontUIFontEmphasizedSystem : kCTFontUIFontSystem, 0,
        (__bridge CFStringRef)@(language));
    if (!ui) return nullptr;
    CGFontRef g = CTFontCopyGraphicsFont(ui, nullptr);
    CFRelease(ui);
    static std::atomic<int> said{0};
    if (g && said.fetch_add(1, std::memory_order_relaxed) < 4)
        NSLog(@"ios32: font %@ is no longer on the system; the %s system face "
              @"answers for it", n, language);
    return g;
}

class Args {
public:
    Args(CpuState& cpu, GuestMemory& memory) : cpu_(cpu), memory_(memory) {}
    uint32_t u() {
        if (core_ < 4) return cpu_.r[core_++];
        uint32_t v = memory_.read<uint32_t>(cpu_.sp() + stack_);
        stack_ += 4;
        return v;
    }
    int32_t i() { return static_cast<int32_t>(u()); }
    // Two words, low first: a 64-bit argument takes the next two on this
    // ABI, with no even-register alignment.
    uint64_t u64() {
        const uint64_t lo = u();
        return lo | (static_cast<uint64_t>(u()) << 32);
    }
    // One guest word widened: CGFloat is float over there.
    CGFloat cgf() {
        uint32_t bits = u();
        float v;
        memcpy(&v, &bits, 4);
        return static_cast<CGFloat>(v);
    }

private:
    CpuState& cpu_;
    GuestMemory& memory_;
    uint32_t core_ = 0, stack_ = 0;
};

// A PDF operator's callback is (scanner, info) and says nothing about which
// operator it is, so each guest callback a table is given needs a host
// function of its own: a fixed pool of them, each a slot that names the guest
// function and the bridge -- the info CoreGraphics hands back is a pointer
// into guest memory, which is how it becomes the guest's word again.
struct PdfOperatorSlot {
    ObjCBridge* bridge = nullptr;
    uint32_t fn = 0;
};
constexpr int kPdfOperatorSlots = 192;
PdfOperatorSlot g_pdf_operator_slots[kPdfOperatorSlots];
int g_pdf_operator_next = 0;
template <int N>
void pdfOperatorTrampoline(CGPDFScannerRef scanner, void* info) {
    PdfOperatorSlot& s = g_pdf_operator_slots[N];
    if (!s.bridge || !s.fn) return;
    const uint8_t* base = s.bridge->memory().base();
    const uint32_t guest_info = info ? static_cast<uint32_t>(static_cast<const uint8_t*>(info) - base) : 0;
    std::string why;
    if (!s.bridge->callGuestPointer(s.fn, {s.bridge->handleFor((void*)scanner), guest_info}, {}, nullptr, &why))
        NSLog(@"ios32: a PDF operator callback did not run: %s", why.c_str());
}
template <int... N>
constexpr std::array<CGPDFOperatorCallback, sizeof...(N)> pdfOperatorPool(std::integer_sequence<int, N...>) {
    return {&pdfOperatorTrampoline<N>...};
}
const auto kPdfOperatorPool = pdfOperatorPool(std::make_integer_sequence<int, kPdfOperatorSlots>{});

// The four functions a guest hands Core Text, and the two things that are not
// the same on the two sides.
//
// kCTRunDelegateAttributeName over a range of an attributed string tells Core
// Text to ask rather than measure: it leaves the room the delegate asks for
// and draws nothing there, which is how an app of 2011 puts an image inline in
// text.
//
// The callbacks struct is five words wide in the guest and five *double* words
// here, so it cannot be handed over -- it is read field by field at the guest's
// offsets and a host one is built beside it. And CGFloat is `float` in a 32-bit
// process, so each of the three measuring callbacks answers with a float's bits
// in r0; this ABI keeps floating point in the core registers, which is the same
// reason CgBridge::call reads every argument as a word.
//
// The record belongs to the delegate: Core Text calls dealloc when the last
// reference to it goes, and that is the only moment either side is told. Which
// is also why the guest's own dealloc is called from there and not before --
// the guest is entitled to keep its refCon alive exactly that long.
struct GuestRunDelegate {
    ObjCBridge* objc = nullptr;
    uint32_t dealloc_fn = 0, ascent_fn = 0, descent_fn = 0, width_fn = 0;
    uint32_t refcon = 0;
};

CGFloat runDelegateAsk(void* refcon, uint32_t GuestRunDelegate::*which,
                       const char* what) {
    auto* d = static_cast<GuestRunDelegate*>(refcon);
    if (!d || !d->objc) return 0;
    const uint32_t fn = d->*which;
    if (!fn) return 0;
    uint64_t rv = 0;
    std::string why;
    if (!d->objc->callGuestPointer(fn, {d->refcon}, {}, &rv, &why)) {
        NSLog(@"ios32: guest CTRunDelegate %s callback failed: %s", what,
              why.c_str());
        return 0;
    }
    float f;
    const uint32_t bits = static_cast<uint32_t>(rv);
    memcpy(&f, &bits, 4);
    // A run that measures NaN or infinity lays out as nothing at all and takes
    // the rest of the line with it, and a guest that never ran answers zero
    // above. Neither is worth passing on.
    if (!std::isfinite(f)) return 0;
    return static_cast<CGFloat>(f);
}

CGFloat runDelegateAscent(void* r) {
    return runDelegateAsk(r, &GuestRunDelegate::ascent_fn, "ascent");
}
CGFloat runDelegateDescent(void* r) {
    return runDelegateAsk(r, &GuestRunDelegate::descent_fn, "descent");
}
CGFloat runDelegateWidth(void* r) {
    return runDelegateAsk(r, &GuestRunDelegate::width_fn, "width");
}

void runDelegateDealloc(void* refcon) {
    auto* d = static_cast<GuestRunDelegate*>(refcon);
    if (!d) return;
    if (d->objc && d->dealloc_fn) {
        uint64_t rv = 0;
        std::string why;
        if (!d->objc->callGuestPointer(d->dealloc_fn, {d->refcon}, {}, &rv, &why)) {
            NSLog(@"ios32: guest CTRunDelegate dealloc callback failed: %s",
                  why.c_str());
        }
    }
    delete d;
}

}  // namespace

void CgBridge::forgetText(const void* context) {
    auto it = text_.find(context);
    if (it == text_.end()) return;
    if (it->second.font) CGFontRelease(static_cast<CGFontRef>(it->second.font));
    text_.erase(it);
}

namespace {

// Whether what was drawn -- a view, after its -drawRect:, or a layer, after
// its delegate's -drawLayer:inContext: -- is opaque: whether its backing
// store on iPhone OS had no alpha. Asked of UIView's and CALayer's own
// methods and not of the object, so that a guest class which overrides the
// getter is not run from here. False for anything else, and for nothing.
bool storeOpaque(void* drawn) {
    if (!drawn) return false;
    static const Class ui_view = [UIView class];
    static const Class ca_layer = [CALayer class];
    static const SEL opaque_sel = @selector(isOpaque);
    static BOOL (*const view_imp)(id, SEL) =
        reinterpret_cast<BOOL (*)(id, SEL)>([UIView instanceMethodForSelector:opaque_sel]);
    static BOOL (*const layer_imp)(id, SEL) =
        reinterpret_cast<BOOL (*)(id, SEL)>([CALayer instanceMethodForSelector:opaque_sel]);
    for (Class c = object_getClass((__bridge id)drawn); c; c = class_getSuperclass(c)) {
        if (c == ui_view) return view_imp((__bridge id)drawn, opaque_sel) != NO;
        if (c == ca_layer) return layer_imp((__bridge id)drawn, opaque_sel) != NO;
    }
    return false;
}

}  // namespace

// The bytes a guest wrote into its view's context, drawn into it. The buffer
// is the guest's picture of the view in points, top row first, in the format
// iPhone OS gave a view's backing store -- eight bits a channel, BGRA, with
// the fourth byte skipped where what was drawn is opaque and a premultiplied
// alpha where it is not (see makeViewBytesImage) -- rather than the
// context's own, which today may be sixteen bits a channel. `drawn` is the
// view whose -drawRect: returned, or the layer whose delegate drew. The
// context is UIKit's, flipped, so the image is drawn the right way up by
// flipping back.
void CgBridge::flushViewBytes(void* ctx, void* drawn) {
    auto at = view_bytes_ctx_.find(ctx);
    if (at == view_bytes_ctx_.end() || !view_bytes_memory_) return;
    auto vbi = view_bytes_.find(at->second);
    if (vbi == view_bytes_.end() || !vbi->second.dirty) return;
    vbi->second.dirty = false;
    drawViewBytes(vbi->second, ctx, storeOpaque(drawn));
}

void CgBridge::noteDrawRect(void* view, void* ctx) {
    if (!view || !ctx) return;
    // A view's context may be a new one every frame, as above. A store is
    // not: it stays its view's.
    if (ctx_view_.size() > 256) {
        ctx_view_.clear();
        for (const auto& s : view_store_) ctx_view_[s.second.ctx] = s.first;
    }
    ctx_view_[ctx] = view;
    beginDrawRect(view, ctx);
}

void CgBridge::flushLayerBytes(void* layer, void* ctx) {
    if (!layer || !ctx || view_buffer_.empty() || !view_bytes_memory_) return;
    // Up from the layer to the first one whose delegate a buffer was handed
    // out for: a sublayer the guest added over its view, or the view's own.
    // Bounded, as a layer tree is not deep and a cycle is not this side's to
    // find out about the hard way.
    CALayer* l = (__bridge CALayer*)layer;
    for (int depth = 0; l && depth < 16; ++depth, l = l.superlayer) {
        auto vb = view_buffer_.find((__bridge const void*)l.delegate);
        if (vb == view_buffer_.end()) continue;
        auto vbi = view_bytes_.find(vb->second);
        // Drawn whether or not the guest asked for the bytes again: it keeps
        // the pointer and writes each frame through it, and the layer's
        // context starts empty every time it is displayed.
        // The context is the store of the layer being displayed, so it is
        // that layer's opacity that says what the fourth byte is.
        if (vbi != view_bytes_.end()) drawViewBytes(vbi->second, ctx, storeOpaque(layer));
        return;
    }
}

namespace {
#include "cg_bridge/address_book.mm"
}  // namespace

void CgBridge::drawViewBytes(const ViewBytes& vb, void* ctx, bool opaque) {
    auto c = static_cast<CGContextRef>(ctx);
    GuestMemory& memory = *view_bytes_memory_;
    const size_t bytes = static_cast<size_t>(vb.w) * vb.h * 4;
    if (memory.regionEnd(vb.guest) < static_cast<uint64_t>(vb.guest) + bytes) return;
    CGImageRef img = makeViewBytesImage(memory.host(vb.guest), vb.w, vb.h, opaque);
    if (!img) return;
    CGContextSaveGState(c);
    CGContextTranslateCTM(c, 0, vb.h);
    CGContextScaleCTM(c, 1, -1);
    CGContextDrawImage(c, CGRectMake(0, 0, vb.w, vb.h), img);
    CGContextRestoreGState(c);
    CGImageRelease(img);
}

bool CgBridge::call(const std::string& sym_name, Interpreter& interpreter, GuestMemory& memory,
                    ObjCBridge& objc, std::string* err) {
    const Sym sym(sym_name);  // see bridge_sym.h
    CpuState& cpu = interpreter.cpu();
    Args a(cpu, memory);
    auto ret = [&](uint32_t v) { cpu.r[0] = v; };
    // A context a view's -drawRect: was handed and the guest kept is its
    // view's store from its first use after that; see keptContext.
    auto obj = [&](uint32_t g) -> void* {
        return g ? keptContext(objc.objectFor(g), objc) : nullptr;
    };
    // The word's own object, for the calls that are not a use of a context:
    // holding it, letting it go, asking where its bytes are.
    auto own = [&](uint32_t g) -> void* { return g ? objc.objectFor(g) : nullptr; };
    auto give = [&](void* p) { cpu.r[0] = p ? objc.handleFor(p) : 0; };
    // A CGFloat answer narrows the way it widened and rides home in r0: this
    // ABI keeps floating point in the core registers, which is also why the
    // argument reader can walk everything as words.
    //
    // A geometry answer is written as NEON left it on the device: see
    // neonResult. So is every field of a struct answered below.
    auto retf = [&](CGFloat v) {
        float f = neonResult(static_cast<float>(v));
        uint32_t bits;
        memcpy(&bits, &f, 4);
        cpu.r[0] = bits;
    };
    // A struct wider than a word does not come back in registers at all. The
    // caller allocates room for it and passes that address ahead of every
    // declared argument, so the reader has to take it first and the function's
    // own arguments all shift along by one; what it answers with is the same
    // address. The address is the guest's, and the span is checked before it
    // is touched because bridge code runs with the guest fault handler
    // disarmed -- dropping a write is survivable in a way that faulting is not.
    //
    // Six fields is the widest of them, a CGAffineTransform.
    auto stret = [&](uint32_t out, std::initializer_list<CGFloat> fields) {
        float f[6];
        size_t n = 0;
        for (CGFloat v : fields) f[n++] = neonResult(static_cast<float>(v));
        if (out && memory.regionEnd(out) >= static_cast<uint64_t>(out) + n * 4) {
            memory.writeBytes(out, f, n * 4);
        }
        cpu.r[0] = out;
    };
    // Geometry arriving the other way. A CGRect is four consecutive guest
    // words and a CGAffineTransform six, in declaration order -- which is the
    // order the reader walks anyway, registers first and then the stack.
    // Each CGFloat of them read as NEON read it on the device, a denormal as
    // nought (see neonInput); and the geometry calls' other CGFloats too.
    auto cgfIn = [&]() -> CGFloat { return neonInput(static_cast<float>(a.cgf())); };
    auto rect = [&]() -> CGRect {
        CGFloat x = cgfIn(), y = cgfIn(), w = cgfIn(), h = cgfIn();
        return CGRectMake(x, y, w, h);
    };
    auto xform = [&]() -> CGAffineTransform {
        CGAffineTransform t;
        t.a = cgfIn();
        t.b = cgfIn();
        t.c = cgfIn();
        t.d = cgfIn();
        t.tx = cgfIn();
        t.ty = cgfIn();
        return t;
    };

#include "cg_bridge/call_contexts_patterns_pdf.mm"
#include "cg_bridge/call_paths_gradients_images.mm"
#include "cg_bridge/call_geometry_uikit_cf.mm"

#include "cg_bridge/call_text_and_the_rest.mm"

    if (network(sym, interpreter, objc)) return true;
    if (foundation(sym, interpreter, memory, objc)) return true;

    (void)err;
    return false;
}

}  // namespace ios32

#endif
