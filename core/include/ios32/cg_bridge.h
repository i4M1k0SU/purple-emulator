// CoreGraphics, UIKit's graphics-context functions, and the handful of
// CoreFoundation entry points guests reach for directly.
//
// The recurring hazard here is CGFloat. It is `float` in a 32-bit process and
// `double` in a 64-bit one, so every geometry argument arrives half the width
// the host function expects and has to be widened rather than copied.
#pragma once

#include <atomic>
#include <cstdint>
#include <list>
#include <map>
#include <string>
#include <unordered_map>
#include <vector>

#include "ios32/cpu.h"
#include "ios32/guest_info_hold.h"
#include "ios32/guest_memory.h"

namespace ios32 {

class ObjCBridge;
class Sym;

class CgBridge {
public:
    // Returns false if `sym` is not an entry point this handles.
    bool call(const std::string& sym, Interpreter& interpreter, GuestMemory& memory,
              ObjCBridge& objc, std::string* err);

    uint64_t calls() const { return calls_; }

    // What the C calls that make an image from pixels end in, by themselves:
    // the harness has CoreGraphics and guest memory but not the calls, which
    // are in the half of this bridge built for the phone. See SkipPad in
    // cg_bridge.mm for what they are asked about.
    //
    // A data provider over the guest's bytes (_CGDataProviderCreateWithData).
    static void* guestProvider(GuestMemory& memory, uint32_t data, uint32_t size);
    // The provider _CGImageCreate makes its image from where it is not the
    // one it was given, at +1, or null.
    static void* providerForImage(GuestMemory& memory, void* provider, size_t w, size_t h, size_t bpc,
                                  size_t bpp, size_t bpr, size_t comps, uint32_t info);
    // An image about to be drawn (_CGContextDrawImage): its provider reads
    // the guest's buffer again.
    static void refreshImage(GuestMemory& memory, void* image);
    // An image cut out of another (_CGImageCreateWithImageInRect), told where
    // in the guest's buffer its pixels are. `x` and `y` are the corner, in
    // pixels, of the part that CoreGraphics made.
    static void partOfImage(void* part, void* image, size_t x, size_t y);
    // An image -- a CGImage or a UIImage's -- a layer or an image view is
    // given: what it shows is what the guest's buffer holds as the turn's
    // changes are committed to the screen, so it is read now, and once more
    // then.
    static void imageIsShown(ObjCBridge& objc, void* image);
    // A bitmap context's image (_CGBitmapContextCreateImage), at +1.
    static void* bitmapContextImage(void* ctx);
    // A bitmap context over `bytes`, or over CoreGraphics' own when they are
    // null (_CGBitmapContextCreate), at +1: asked again with rows of whole
    // pixels where the guest's were not and were refused for it. See
    // wholePixelRow in cg_bridge.mm.
    static void* bitmapContext(void* bytes, size_t w, size_t h, size_t bpc, size_t bpr,
                               void* space, uint32_t info);
    // The row to ask again with, or 0 where the guest's row is not the reason
    // a context was refused.
    static size_t wholePixelRow(size_t w, size_t bpc, size_t bpr, void* space, uint32_t info);
    // What CoreGraphics on an iPhone of iOS 9 answers where today's answers
    // otherwise, each asked by the call it belongs to and by m32run
    // --cgdevice. Whether a bitmap context is made in that pixel format at
    // all (_CGBitmapContextCreate, ...WithData).
    static bool iosMakesBitmapContext(size_t bpc, void* space, uint32_t info);
    // A context's or an image's bitmap info as the guest is told it
    // (_CGBitmapContextGetBitmapInfo, _CGImageGetBitmapInfo).
    static uint32_t guestBitmapInfo(uint32_t info);
    // A colour space by name (_CGColorSpaceCreateWithName), at +1, or null.
    static void* namedColorSpace(const void* name);
    // An image decoded from a PNG or a JPEG (_CGImageCreateWith{PNG,JPEG}
    // DataProvider), at +1, in the device's space of its model; `image` is
    // released where another is answered.
    static void* deviceSpacedImage(void* image);
    // UIImagePNGRepresentation's bytes as the guest is handed them, at +1.
    static void* pngAsIOS9Wrote(void* data);
    // A CGFloat of CoreGraphics' geometry, as the NEON it was computed with
    // on the device reads one: a denormal is nought, with IDC raised in the
    // thread's cumulative flags; a result is nought, with UFC.
    static float neonInput(float v);
    static float neonResult(float v);
    // The three shows of glyphs CoreGraphics had before CoreText
    // (_CGContextShowGlyphsAtPoint, ...AtPositions, ...WithAdvances), drawn
    // with a CGFont at a size into a context, whose text matrix and text
    // position are its own: the drawing behind IOS32_OLD_GLYPHS=ours. Points
    // and sizes are pairs of doubles. See showGlyphsAtPoint in cg_bridge.mm.
    static void showGlyphsAtPoint(void* ctx, void* font, double size, double x, double y,
                                  const uint16_t* glyphs, size_t count);
    static void showGlyphsAtPositions(void* ctx, void* font, double size, const uint16_t* glyphs,
                                      const double* positions, size_t count);
    static void showGlyphsWithAdvances(void* ctx, void* font, double size, const uint16_t* glyphs,
                                       const double* advances, size_t count);
    // Whether those three are handed to the OS's own functions, and the
    // handing. They are, unless IOS32_OLD_GLYPHS=ours asks for the drawing
    // above or the system has not all three. The context has the font and
    // size the guest set, which are forwarded as they are set. See
    // oldGlyphsGoToTheOS in cg_bridge.mm.
    static bool oldGlyphsGoToTheOS();
    static void osShowGlyphsAtPoint(void* ctx, double x, double y, const uint16_t* glyphs,
                                    size_t count);
    static void osShowGlyphsAtPositions(void* ctx, const uint16_t* glyphs,
                                        const double* positions, size_t count);
    static void osShowGlyphsWithAdvances(void* ctx, const uint16_t* glyphs,
                                         const double* advances, size_t count);
    // How many providers over the guest's bytes are alive, each with a copy
    // of those bytes: what a probe counts to see that an image has gone.
    static size_t guestProvidersAlive();
    // What is kept by an object's address, forgotten with the guest's last
    // reference to it. See the definition.
    void forgetObject(const void* object);

    // The image a view's bytes are drawn from (flushViewBytes), at +1: the
    // guest's `w` by `h` pixels of four bytes, for a view that is opaque or
    // is not. See makeViewBytesImage in cg_bridge.mm.
    static void* viewBytesImage(const void* bytes, uint32_t w, uint32_t h, bool opaque);

    // After a guest's -drawRect: or -drawLayer:inContext:, the bytes it wrote
    // into that context through CGBitmapContextGetData, drawn into it. See
    // _CGBitmapContextGetData. A no-op for a context nothing was handed out
    // for. `drawn` is the view or the layer the context is the store of,
    // asked whether it is opaque. Compiled where the graphics frameworks are.
    void flushViewBytes(void* ctx, void* drawn);
    // Before a guest's -drawRect: runs: which view the current context is
    // drawing, so that bytes handed out for it later -- a game keeps the
    // context of its first -drawRect: and asks for them outside any -- are
    // known to be that view's.
    void noteDrawRect(void* view, void* ctx);
    // After a guest layer delegate's -drawLayer:inContext:, the bytes handed
    // out for the view that layer belongs to -- its own delegate, or the first
    // view up its superlayers -- drawn into the layer's context. A game of the
    // era wrote each frame into the backing store of a view it had kept the
    // context of and asked a sublayer to display, which iPhone OS showed
    // because the bytes were the view's; here they are only the guest's until
    // they are drawn. Compiled where the graphics frameworks are.
    void flushLayerBytes(void* layer, void* ctx);

    // A view's store: the context of a view's -drawRect: that the guest went
    // on using after that -drawRect: had returned.
    //
    // On iPhone OS a view's backing store was one bitmap and its context one
    // context from display to display, so a game could keep the context of
    // its first -drawRect:, draw every later frame into it from a timer, and
    // have -setNeedsDisplay put what it had drawn on the glass. Here UIKit
    // makes a context for each display and the kept one draws nowhere. So the
    // first use of such a context after its -drawRect: returned gives the view
    // a bitmap context of its own, the size of the view in points, and the
    // guest's handle comes to name it; the guest draws into it whenever it
    // likes, every later -drawRect: of the view runs with it as the current
    // context, and what it holds is drawn into UIKit's context when that
    // -drawRect: returns. A view whose context is not used after its
    // -drawRect: has no store and is drawn as it always was.
    //
    // keptContext is asked of every context a guest's C call names: the
    // context, or the store its view has come to have. noteContextHanded is
    // told the word UIGraphicsGetCurrentContext answered. endDrawRect is the
    // other end of noteDrawRect. All of it on the main thread; a context
    // named on another thread is answered as itself.
    void* keptContext(void* ctx, ObjCBridge& objc) {
        return kept_returned_.load(std::memory_order_relaxed) ? keptContextUsed(ctx, objc) : ctx;
    }
    void noteContextHanded(void* ctx, uint32_t handle);
    void endDrawRect(void* view, void* ctx);
    // Where a bitmap context's bytes are in the guest's space, or 0 for a
    // context that has none: the buffer the guest gave it, or CoreGraphics'
    // own, whose pages the guest is shown for as long as the context lives.
    // See core/src/bridge/cg_bridge/context_bytes.mm.
    static uint32_t contextBytes(void* ctx, ObjCBridge& objc);

    // How many views have a store, for a harness to ask.
    size_t viewStores() const { return view_store_.size(); }

    CgBridge() = default;
    ~CgBridge();

private:
    // A -drawRect: context the guest was handed: whose it is, the word the
    // guest has for it, the view's size in points while it was drawing, and
    // whether that -drawRect: has returned. Only a returned one can be kept.
    struct KeptContext {
        const void* view = nullptr;
        uint32_t handle = 0;
        uint32_t w = 0, h = 0;
        bool returned = false;
    };
    std::unordered_map<const void*, KeptContext> kept_;
    // The first context handed out for each view, which is the one a guest
    // keeps and the one that is not let go when kept_ is thinned.
    std::unordered_map<const void*, const void*> kept_first_;
    std::atomic<bool> kept_returned_{false};
    // A view's store, by the view: the bitmap context, held; its size in
    // points; and the guest's words for it. The view is not held: a view made
    // later at a dead one's address inherits the store, and is drawn through
    // it as any view of the era was through its own.
    struct ViewStore {
        void* ctx = nullptr;
        uint32_t w = 0, h = 0;
        std::vector<uint32_t> handles;
    };
    std::unordered_map<const void*, ViewStore> view_store_;
    ObjCBridge* view_store_objc_ = nullptr;
    // The -drawRect:s of the guest's that are running, innermost last, and
    // the store each was given as its current context.
    struct ViewDrawing {
        const void* view = nullptr;
        const void* ctx = nullptr;
        void* pushed = nullptr;
    };
    std::vector<ViewDrawing> view_drawing_;
    bool aViewDrawsWith(const void* ctx) const;
    void* keptContextUsed(void* ctx, ObjCBridge& objc);
    void beginDrawRect(void* view, void* ctx);
    void* makeViewStore(uint32_t w, uint32_t h);
    void resizeViewStore(ViewStore& vs, uint32_t w, uint32_t h);
    void drawViewStore(const ViewStore& vs, void* ctx);

    // A context UIKit made -- a view's -drawRect: context -- handed to the
    // guest as bytes of its own: one buffer per size, kept like a backing
    // store, and which contexts it is standing for.
    struct ViewBytes {
        uint32_t guest = 0;
        uint32_t w = 0, h = 0;
        bool dirty = false;
    };
    std::map<std::pair<uint32_t, uint32_t>, ViewBytes> view_bytes_;
    std::unordered_map<const void*, std::pair<uint32_t, uint32_t>> view_bytes_ctx_;
    GuestMemory* view_bytes_memory_ = nullptr;
    // A context's size in points when UIGraphicsGetCurrentContext handed it out.
    std::unordered_map<const void*, std::pair<uint32_t, uint32_t>> view_ctx_size_;
    // Which view a -drawRect: context was drawing (noteDrawRect), and which
    // buffer was handed out for each such view. Pointers compared, never
    // followed: a view is not held by being named here.
    std::unordered_map<const void*, const void*> ctx_view_;
    std::unordered_map<const void*, std::pair<uint32_t, uint32_t>> view_buffer_;
    // One buffer drawn into a context, the right way up. See flushViewBytes.
    void drawViewBytes(const ViewBytes& vb, void* ctx, bool opaque);

    // CFNetwork, which is refused rather than implemented -- see the
    // definition. Split out because none of it wants the graphics frameworks,
    // so it is compiled on the macOS harness too, where the rest of this file
    // is not: the answers are what keep a failed download from becoming a
    // hang, and the harness is where that can be asked without a device.
    bool network(const std::string& sym, Interpreter& interpreter, ObjCBridge& objc);
    // CoreFoundation's collections where a value may be a plain pointer or a
    // callback is guest code; compiled on the harness for the same reason.
    bool foundation(const std::string& sym, Interpreter& interpreter, GuestMemory& memory,
                    ObjCBridge& objc);
    // CGContextSetFont, CGContextSetFontSize and the three shows of glyphs
    // that draw with them, as a guest calls them; compiled on the harness so
    // that it can make those calls. False for any other name. See oldGlyphs
    // in cg_bridge.mm.
    bool oldGlyphs(const Sym& sym, Interpreter& interpreter, GuestMemory& memory, ObjCBridge& objc);
    // A PDF name's guest cell, made the first time the name is asked for and
    // kept in pdf_names_. Outside the graphics guard: CGPDFObjectGetValue is
    // answered in foundation() and the rest of CGPDF beside the graphics.
    uint32_t pdfNameCell(const char* name, ObjCBridge& objc, GuestMemory& memory);
    // CFStringGetListOfAvailableEncodings's array, made once per session.
    uint32_t encodings_ = 0;
    // A real stream's client callback, which is guest code: the record is what
    // CoreFoundation is given as the info. Never freed, like the bridge that
    // owns it -- CoreFoundation may be holding one. The context's retain and
    // release are the guest's, called when CoreFoundation calls them; see
    // guest_info_hold.h.
    struct StreamClient {
        ObjCBridge* bridge;
        uint32_t fn;
        uint32_t info;
        GuestInfoHold hold;
        static void deliver(const void* stream, unsigned long type, void* info);
    };
    std::list<StreamClient> stream_clients_;
    // A CFHost's client callback, the same arrangement, with a cell of guest
    // memory the CFStreamError is handed over in; and a net service's, a
    // browser's and a monitor's.
    struct HostClient {
        ObjCBridge* bridge;
        uint32_t fn;
        uint32_t info;
        uint32_t error_cell;
        GuestInfoHold hold;
        // A CFNetServiceBrowser's: the browser, and whether it searches for
        // a type the system would refuse (bonjourSearchFindsNobody).
        const void* browser = nullptr;
        bool finds_nobody = false;
        // Enters the callback with `args`, the error in its cell and the
        // info, which every one of the four takes last. `error` is a
        // CFStreamError or null; `what` names the callback where it fails.
        void deliver(const char* what, const void* error, std::vector<uint32_t> args);
    };
    std::list<HostClient> host_clients_;
    // A proxy auto-configuration request: the run-loop source the guest
    // schedules, and the callback it is answered through once, when it runs.
    // The client context's retain is entered when the request is made, and
    // its release when the source comes off its loop or goes, whichever is
    // first, as CFNetwork lets go of it; see guest_info_hold.h.
    struct PacClient {
        ObjCBridge* bridge;
        uint32_t fn;
        uint32_t info;
        void* source;  // CFRunLoopSourceRef
        bool delivered;
        GuestInfoHold hold;
        bool let_go = false;
        static void deliver(void* info);
        static void letGo(void* info);
    };
    std::list<PacClient> pac_clients_;
    // A CGFunction whose evaluator is guest code, with a buffer of guest
    // memory the inputs and outputs are handed over in.
    struct GuestCGFunction {
        ObjCBridge* bridge;
        uint32_t evaluate, release, info, dd, rd, scratch;
    };
    std::list<GuestCGFunction> cg_functions_;
    // A SecureTransport context's guest I/O functions and the connection word
    // they are called with; the record is what SecureTransport holds as the
    // connection.
    struct GuestSsl {
        ObjCBridge* bridge;
        uint32_t read_fn, write_fn, conn;
        static int32_t io(GuestSsl* rec, void* data, size_t* len, bool reading);
    };
    std::map<const void*, GuestSsl> ssl_records_;

    // The font a context is set to draw with, which the context itself will
    // not answer for, kept only where the old shows of glyphs are drawn here
    // with CoreText (IOS32_OLD_GLYPHS=ours, or a system without them; see
    // oldGlyphsGoToTheOS): CGContextSetFont and SetFontSize are setters with
    // no getters, and that drawing needs the two values back. Empty
    // otherwise, where the OS draws with what the context was given. (The
    // text matrix is the context's to answer and to apply: see
    // showGlyphsAtPoint.) Keyed by context because a guest that renders
    // labels has one per label; see the CGFont section of cg_bridge.mm.
    struct TextState {
        void* font = nullptr;  // CGFontRef, retained
        float size = 0;
    };
    std::unordered_map<const void*, TextState> text_;
    // A CGColor's components, mirrored into guest memory. The array belongs to
    // the colour and the guest may read it for as long as the colour lives, so
    // there is one mirror per colour and it is refreshed on every call -- the
    // same arrangement as CFDataGetBytePtr, and for the same reason.
    std::unordered_map<const void*, uint32_t> color_components_;
    // An image's decode array, mirrored the same way; and the PDF names a
    // guest has been handed, by their text.
    std::unordered_map<const void*, uint32_t> image_decodes_;
    std::unordered_map<std::string, uint32_t> pdf_names_;
    // A pattern's draw and release callbacks and the guest's info for them.
    struct PatternCallbacks {
        ObjCBridge* bridge;
        uint32_t draw;
        uint32_t release;
        uint32_t info;
    };
    // The release callback a guest gave CGBitmapContextCreateWithData, which
    // CoreGraphics calls with the bytes once the context is let go.
    struct BitmapRelease {
        ObjCBridge* bridge;
        uint32_t fn;
        uint32_t info;
        uint32_t data;
    };
    // A Core Text run's own arrays, mirrored the same way and keyed by the run
    // and the width of what it holds -- glyphs, positions and string indices
    // are three different arrays of the same run.
    struct RunArrayKey {
        const void* run;
        uint32_t width;
        bool operator==(const RunArrayKey& o) const {
            return run == o.run && width == o.width;
        }
    };
    struct RunArrayHash {
        size_t operator()(const RunArrayKey& k) const {
            return std::hash<const void*>()(k.run) ^ (k.width * 2654435761u);
        }
    };
    std::unordered_map<RunArrayKey, uint32_t, RunArrayHash> run_arrays_;
    // Drops one context's entry, releasing the font it held. Called from
    // CGContextRelease, which is the only moment this side is told a context
    // is finished with -- a label renderer makes one per string, and without
    // this the map and its fonts would grow for the life of the session.
    void forgetText(const void* context);

    uint64_t calls_ = 0;
    // Whether a refused CGImageCreate has been said this session; see there.
    bool image_refusal_said_ = false;
};

}  // namespace ios32
