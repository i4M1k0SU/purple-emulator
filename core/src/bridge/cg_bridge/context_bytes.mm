// Part of core/src/bridge/cg_bridge.mm: the bytes of a bitmap context that
// CoreGraphics allocated, for a guest that asks where they are. See
// CgBridge::contextBytes.
//
// Outside the guard on the graphics half of the file, as view_store.mm is: it
// is CoreGraphics and guest memory, and m32run --contextbytes asks it.
#include <CoreGraphics/CoreGraphics.h>
#include <objc/runtime.h>

namespace {

// Contexts that have gone since contextBytes was last asked, whose pages are
// still in the guest's space: which session's, and where. A context can go on
// any thread, and the arena is the bridge's.
struct ShownPages {
    uint64_t session;
    uint32_t at;
    uint32_t bytes;
};
std::mutex g_shown_gone_mutex;
std::vector<ShownPages> g_shown_gone;
const char kShownBytes = 0;

}  // namespace

// Held by the context it is about, so that it goes with it.
@interface Ios32ShownBytes : NSObject {
   @public
    ShownPages pages;
}
@end

@implementation Ios32ShownBytes
- (void)dealloc {
    {
        std::lock_guard<std::mutex> held(g_shown_gone_mutex);
        g_shown_gone.push_back(pages);
    }
    [super dealloc];
}
@end

namespace ios32 {

// A bitmap context's bytes are one block the guest draws into through calls
// and reads and writes through the pointer, by turns: a picture blurred in
// place, one measured for its colours, one written by hand and then made an
// image. So there can be no copy of them. The context's own pages are put
// into the guest's space as well, and the guest is told where in them the
// bytes start. Its width, height and row are the context's own, and so they
// are the ones that go with the bytes.
//
// They stay until the context has gone and the guest asks for another's.
uint32_t CgBridge::contextBytes(void* ctx, ObjCBridge& objc) {
    if (!ctx || CFGetTypeID(ctx) != CGContextGetTypeID()) return 0;
    auto c = static_cast<CGContextRef>(ctx);
    void* const data = CGBitmapContextGetData(c);
    if (!data) return 0;
    GuestMemory& memory = objc.memory();
    // Over a buffer the guest gave.
    if (memory.holds(data)) return memory.guestAddressOf(data);
    auto* shown = (Ios32ShownBytes*)objc_getAssociatedObject((id)c, &kShownBytes);
    if (shown && shown->pages.session == objc.serial()) return shown->pages.at;

    std::vector<ShownPages> gone;
    {
        std::lock_guard<std::mutex> held(g_shown_gone_mutex);
        gone.swap(g_shown_gone);
    }
    for (const ShownPages& p : gone)
        if (p.session == objc.serial()) objc.libc().hideHostBytes(p.at, p.bytes);

    const uint64_t bytes = static_cast<uint64_t>(CGBitmapContextGetBytesPerRow(c)) * CGBitmapContextGetHeight(c);
    const uint32_t at = bytes <= UINT32_MAX ? objc.libc().showHostBytes(data, static_cast<uint32_t>(bytes)) : 0;
    if (!at) {
        NSLog(@"ios32: a bitmap context's %llu bytes could not be put in the guest's space; it is told there are none",
              bytes);
        return 0;
    }
    shown = [[Ios32ShownBytes alloc] init];
    shown->pages = {objc.serial(), at, static_cast<uint32_t>(bytes)};
    // Not atomic, whose every reading leaves a reference in the pool.
    objc_setAssociatedObject((id)c, &kShownBytes, shown, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [shown release];
    return at;
}

// Whether a context is one a view draws with: UIKit's for a -drawRect: that is
// running, or the view's store.
bool CgBridge::aViewDrawsWith(const void* ctx) const {
    for (const ViewDrawing& d : view_drawing_)
        if (d.ctx == ctx || d.pushed == ctx) return true;
    for (const auto& s : view_store_)
        if (s.second.ctx == ctx) return true;
    return false;
}

}  // namespace ios32
