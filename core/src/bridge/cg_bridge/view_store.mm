// Part of core/src/bridge/cg_bridge.mm: a view's store. See CgBridge::keptContext.
//
// Outside the guard on the graphics half of the file, because all but two
// lines of it are CoreGraphics and the handle table, which the macOS harness
// has: m32run --viewstore asks it there, with a layer standing for the view
// and a bitmap context for the one UIKit makes.
#include <CoreGraphics/CoreGraphics.h>
#include <objc/runtime.h>
#include <pthread.h>

#if TARGET_OS_IPHONE
#include <UIKit/UIKit.h>
#endif

namespace ios32 {

namespace {

// What a view says of itself while its -drawRect: is running: its size in
// points and whether its context is cleared before each one. Asked of UIView's
// own methods and not of the object, so that a guest class which overrides
// either is not run from inside a call of its own. False for anything that is
// not a view, or has no size a bitmap can be made at.
bool viewFacts(void* view, uint32_t* w, uint32_t* h, bool* clears) {
    if (!view) return false;
    CGRect b = CGRectZero;
#if TARGET_OS_IPHONE
    static const Class ui_view = [UIView class];
    Class c = object_getClass((id)view);
    while (c && c != ui_view) c = class_getSuperclass(c);
    if (!c) return false;
    static const SEL bounds_sel = @selector(bounds);
    static const SEL clears_sel = @selector(clearsContextBeforeDrawing);
    static CGRect (*const bounds_imp)(id, SEL) =
        reinterpret_cast<CGRect (*)(id, SEL)>([UIView instanceMethodForSelector:bounds_sel]);
    static BOOL (*const clears_imp)(id, SEL) =
        reinterpret_cast<BOOL (*)(id, SEL)>([UIView instanceMethodForSelector:clears_sel]);
    b = bounds_imp((id)view, bounds_sel);
    *clears = clears_imp((id)view, clears_sel) != NO;
#else
    // The harness has no UIKit. Its view is a layer, which has bounds and
    // keeps a value for any key.
    static const Class layer = objc_getClass("CALayer");
    Class c = object_getClass((id)view);
    while (c && c != layer) c = class_getSuperclass(c);
    if (!c || !layer) return false;
    b = reinterpret_cast<CGRect (*)(id, SEL)>([(id)view methodForSelector:@selector(bounds)])(
        (id)view, @selector(bounds));
    *clears = [[(id)view valueForKey:@"clearsContextBeforeDrawing"] boolValue] != NO;
#endif
    if (!(b.size.width >= 1) || !(b.size.height >= 1) || b.size.width > 4096 ||
        b.size.height > 4096)
        return false;
    *w = static_cast<uint32_t>(std::lround(b.size.width));
    *h = static_cast<uint32_t>(std::lround(b.size.height));
    return true;
}

// IOS32_KEPT_VIEW_CONTEXT=0: no view is given a store, and a kept context is
// the dead one it was.
bool viewStoresOff() {
    static const bool off = [] {
        const char* v = getenv("IOS32_KEPT_VIEW_CONTEXT");
        return v && *v == '0';
    }();
    return off;
}

}  // namespace

CgBridge::~CgBridge() {
    for (auto& s : view_store_)
        if (s.second.ctx) CGContextRelease(static_cast<CGContextRef>(s.second.ctx));
}

// A store: a bitmap of the view's size in points, one pixel a point as the
// era's screen was, in the format iPhone OS gave a view's backing store, with
// the origin at the top left as UIKit's context for a view has it.
void* CgBridge::makeViewStore(uint32_t w, uint32_t h) {
    static CGColorSpaceRef const space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef c = space ? CGBitmapContextCreate(nullptr, w, h, 8, static_cast<size_t>(w) * 4,
                                                   space,
                                                   static_cast<uint32_t>(
                                                       kCGImageAlphaPremultipliedFirst) |
                                                       kCGBitmapByteOrder32Little)
                           : nullptr;
    if (!c) return nullptr;
    CGContextClearRect(c, CGRectMake(0, 0, w, h));
    CGContextTranslateCTM(c, 0, h);
    CGContextScaleCTM(c, 1, -1);
    return c;
}

// The view changed size: a store of the new size with the old picture in its
// top left corner, and every word the guest has for the old one naming it.
// What the guest had set on the old context -- a clip, a colour -- is not
// carried over.
void CgBridge::resizeViewStore(ViewStore& vs, uint32_t w, uint32_t h) {
    void* fresh = makeViewStore(w, h);
    if (!fresh) return;
    auto to = static_cast<CGContextRef>(fresh);
    auto from = static_cast<CGContextRef>(vs.ctx);
    if (CGImageRef img = CGBitmapContextCreateImage(from)) {
        CGContextSaveGState(to);
        CGContextTranslateCTM(to, 0, vs.h);
        CGContextScaleCTM(to, 1, -1);
        CGContextDrawImage(to, CGRectMake(0, 0, vs.w, vs.h), img);
        CGContextRestoreGState(to);
        CGImageRelease(img);
    }
    if (view_store_objc_)
        for (uint32_t handle : vs.handles)
            view_store_objc_->handleBecame(handle, vs.ctx, fresh, false);
    CGContextRelease(from);
    vs.ctx = fresh;
    vs.w = w;
    vs.h = h;
}

// A store drawn into the context UIKit made for this display of its view,
// replacing what is there as a backing store's pixels are the layer's. The
// context is flipped, so the image is drawn the right way up by flipping
// back, as drawViewBytes does.
void CgBridge::drawViewStore(const ViewStore& vs, void* ctx) {
    auto c = static_cast<CGContextRef>(ctx);
    CGImageRef img = CGBitmapContextCreateImage(static_cast<CGContextRef>(vs.ctx));
    if (!img) return;
    CGContextSaveGState(c);
    CGContextSetBlendMode(c, kCGBlendModeCopy);
    CGContextTranslateCTM(c, 0, vs.h);
    CGContextScaleCTM(c, 1, -1);
    CGContextDrawImage(c, CGRectMake(0, 0, vs.w, vs.h), img);
    CGContextRestoreGState(c);
    CGImageRelease(img);
}

// UIGraphicsGetCurrentContext answered `handle` for `ctx`. Kept account of
// only where it is the context UIKit made for the -drawRect: that is running:
// that is the one a guest may keep. The view is alive -- it is drawing -- so
// its size is asked now and not when the context is used.
void CgBridge::noteContextHanded(void* ctx, uint32_t handle) {
    if (!ctx || !handle || view_drawing_.empty() || !pthread_main_np() || viewStoresOff())
        return;
    const ViewDrawing d = view_drawing_.back();
    if (d.ctx != ctx || d.pushed) return;
    uint32_t w = 0, h = 0;
    bool clears = false;
    if (!viewFacts(const_cast<void*>(d.view), &w, &h, &clears)) return;
    // A view's context may be a new one every frame, and a guest that asks
    // for it every frame keeps none of them. The oldest are let go; the first
    // of each view is the one a guest keeps, and stays.
    if (kept_.size() >= 256) {
        for (auto it = kept_.begin(); it != kept_.end();) {
            auto first = kept_first_.find(it->second.view);
            if (first != kept_first_.end() && first->second == it->first) ++it;
            else it = kept_.erase(it);
        }
        if (kept_.size() >= 256) {
            kept_.clear();
            kept_first_.clear();
        }
    }
    if (kept_first_.size() >= 1024) kept_first_.clear();
    kept_first_.emplace(d.view, ctx);
    KeptContext& k = kept_[ctx];
    k.view = d.view;
    k.handle = handle;
    k.w = w;
    k.h = h;
    k.returned = false;
}

// Before a guest's -drawRect:. A view that has a store draws into it: the
// store is made the current context, at the view's size, cleared where the
// view is to be redrawn if the view clears its context before drawing -- a
// view that does not is the one whose picture a game builds up between
// displays.
void CgBridge::beginDrawRect(void* view, void* ctx) {
    if (!view || !ctx || !pthread_main_np()) return;
    // UIKit using a context again makes it a live one again.
    if (auto k = kept_.find(ctx); k != kept_.end()) k->second.returned = false;
    void* pushed = nullptr;
    auto s = view_store_.empty() ? view_store_.end() : view_store_.find(view);
    if (s != view_store_.end()) {
        ViewStore& vs = s->second;
        uint32_t w = 0, h = 0;
        bool clears = false;
        if (!viewFacts(view, &w, &h, &clears)) {
            // No view, or one with no size: another object where the view
            // was. The guest's words for the store keep it alive in the
            // handle table; it is no longer shown.
            CGContextRelease(static_cast<CGContextRef>(vs.ctx));
            view_store_.erase(s);
        } else {
            if (w != vs.w || h != vs.h) {
                resizeViewStore(vs, w, h);
                ctx_view_[vs.ctx] = view;
            }
            auto store = static_cast<CGContextRef>(vs.ctx);
            if (clears) {
                // In the store's own space, whatever transform and clip the
                // guest left on it: the rows of the rect UIKit is redrawing.
                CGRect dirty = CGContextGetClipBoundingBox(static_cast<CGContextRef>(ctx));
                if (CGRectIsNull(dirty) || CGRectIsInfinite(dirty))
                    dirty = CGRectMake(0, 0, vs.w, vs.h);
                CGContextSaveGState(store);
                CGContextConcatCTM(store, CGAffineTransformInvert(CGContextGetCTM(store)));
                CGContextResetClip(store);
                CGContextClearRect(store,
                                   CGRectMake(dirty.origin.x,
                                              vs.h - dirty.origin.y - dirty.size.height,
                                              dirty.size.width, dirty.size.height));
                CGContextRestoreGState(store);
            }
#if TARGET_OS_IPHONE
            UIGraphicsPushContext(store);
#endif
            pushed = store;
        }
    }
    // A -drawRect: that left by a jump never reached endDrawRect.
    if (view_drawing_.size() >= 64) view_drawing_.clear();
    ViewDrawing d;
    d.view = view;
    d.ctx = ctx;
    d.pushed = pushed;
    view_drawing_.push_back(d);
}

// After a guest's -drawRect:, while UIKit's context for it is still there.
// The context it was handed is from here on one it can only have kept; and a
// view with a store has the store drawn, whether the guest drew into it during
// this -drawRect: or at any time before.
void CgBridge::endDrawRect(void* view, void* ctx) {
    if (!view || !ctx || !pthread_main_np()) return;
    size_t i = view_drawing_.size();
    while (i > 0 && !(view_drawing_[i - 1].view == view && view_drawing_[i - 1].ctx == ctx)) --i;
    if (i == 0) return;
    const ViewDrawing d = view_drawing_[i - 1];
    view_drawing_.resize(i - 1);
    if (auto k = kept_.find(ctx); k != kept_.end() && k->second.view == view) {
        k->second.returned = true;
        kept_returned_.store(true, std::memory_order_relaxed);
    }
#if TARGET_OS_IPHONE
    if (d.pushed && UIGraphicsGetCurrentContext() == d.pushed) UIGraphicsPopContext();
#else
    (void)d;
#endif
    if (auto s = view_store_.find(view); s != view_store_.end()) drawViewStore(s->second, ctx);
}

// A context a guest's call named, where some -drawRect: context has been
// handed out and its -drawRect: has returned. If this is such a one, the guest
// kept it: its view is given a store, and the guest's word for the context
// names the store from here on -- in the handle table, so that every call and
// every message the word is passed to reaches the store, not only the ones
// that ask here.
void* CgBridge::keptContextUsed(void* ctx, ObjCBridge& objc) {
    if (!ctx || !pthread_main_np()) return ctx;
    auto it = kept_.find(ctx);
    if (it == kept_.end() || !it->second.returned) return ctx;
    const KeptContext k = it->second;
    kept_.erase(it);
    // The word must still be this context's: a context the guest released
    // may have given its address to another.
    if (objc.existingHandleFor(ctx) != k.handle) return ctx;
    auto s = view_store_.find(k.view);
    const bool made = s == view_store_.end();
    if (made) {
        void* store = makeViewStore(k.w, k.h);
        if (!store) return ctx;
        ViewStore vs;
        vs.ctx = store;
        vs.w = k.w;
        vs.h = k.h;
        s = view_store_.emplace(k.view, vs).first;
    }
    ViewStore& vs = s->second;
    if (objc.handleBecame(k.handle, ctx, vs.ctx, false) != k.handle) {
        if (made) {
            CGContextRelease(static_cast<CGContextRef>(vs.ctx));
            view_store_.erase(s);
        }
        return ctx;
    }
    vs.handles.push_back(k.handle);
    view_store_objc_ = &objc;
    ctx_view_[vs.ctx] = k.view;
    if (made) {
        NSLog(@"ios32: a view's drawRect: context was used after that drawRect: returned; "
              @"the view has a %ux%u store of its own, which the guest's context %#x now "
              @"names and each drawRect: of the view draws",
              vs.w, vs.h, k.handle);
    }
    return vs.ctx;
}

}  // namespace ios32
