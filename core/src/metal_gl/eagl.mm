// Part of core/src/metal_gl.mm: the EAGL stand-ins: Ios32MetalContext, Ios32GLKView and CAMetalLayer as a drawable.
// -------------------------------------------------------- the EAGL stand-ins
//
// The guest reaches the renderer through two Foundation classes rather than
// through GL: it asks its view for a CAEAGLLayer and asks an EAGLContext to
// give that layer storage and to present it. Both names are bound to the
// classes below instead of the framework's, which is the whole of the
// substitution -- the guest's own code is untouched and does not know.

// What -sharegroup answers. Nothing hangs off it -- every Metal context here
// already sees every object, which is what a sharegroup means -- but it has to
// exist: a guest that makes a second context for a loader thread asks the
// first for its sharegroup and waits until it gets one.
//
// One engine's load thread sleeps a millisecond at a time until the sharegroup
// stops being nil, and the main context waits for the first asset that thread
// loads -- so a nil here was a launch that never ended, both sides asleep and
// polling.
@interface Ios32MetalSharegroup : NSObject
@end

@implementation Ios32MetalSharegroup
@end

@interface Ios32MetalContext : NSObject {
    int asked_;
    BOOL multi_threaded_;
    NSString* debug_label_;
    Ios32MetalSharegroup* sharegroup_;
}
- (int)API;
@end

static Ios32MetalContext* g_current_context = nil;

@implementation Ios32MetalContext

- (id)initWithAPI:(int)api {
    // ES 3.0 is refused, and this is the one message in the substitution that
    // says no to something.
    //
    // What is behind this class is an ES 2.0 implementation: metal_gl.mm keeps
    // ES 2.0 state and glsl_msl.cpp translates GLSL ES 1.00. An ES 3.0 context
    // here would take a guest all the way to its first `#version 300 es`
    // shader, refuse to link it, and leave it with a renderer it had already
    // committed to. A guest that has both -- Unity, whose GfxDeviceGLES30 is
    // chosen precisely by this call returning non-nil, and whose
    // GfxDeviceGLES20 is what it falls back to -- ends up drawing nothing on a
    // backend that could have drawn its ES 2.0 frames.
    //
    // Choosing OpenGL ES in the launcher's settings is what gets ES 3.0: there
    // the guest reaches Ios32GLContext, which makes a real one. See the ES 3.0
    // block at the end of this file for which of the thirty-two entry points
    // this arm answers anyway and which it declines.
    if (api == 3) {  // kEAGLRenderingAPIOpenGLES3
        ios32::once("the guest asked for an ES 3.0 context; Metal has ES 2.0 and said so");
        [self release];
        return nil;
    }
    self = [super init];
    if (self) {
        self->asked_ = api;
        self->sharegroup_ = [[Ios32MetalSharegroup alloc] init];
        NSLog(@"ios32: guest asked EAGLContext for ES %d%s", api,
              api == 1 ? " -- the fixed-function shim is ES 2.0 shaders" : "");
    }
    return self;
}

- (id)initWithAPI:(int)api sharegroup:(id)group {
    self = [self initWithAPI:api];
    // Joined by class rather than by asking: whatever the guest passed came
    // through a handle, and a sharegroup from the other backend is not ours.
    if (self && group && object_getClass(group) == [Ios32MetalSharegroup class]) {
        [sharegroup_ release];
        sharegroup_ = [group retain];
    }
    return self;
}

+ (BOOL)setCurrentContext:(id)ctx {
    // The pairing this reads and writes is read by every draw. See GlLock.
    ios32::GlLock gl_lock;
    // Held, because this outlives every session and the guest does not: the app
    // that made the context releases it when it stops, and the next one asks
    // for the current context before it has set its own.
    [ctx retain];
    [g_current_context release];
    g_current_context = ctx;
    // And the same choice recorded against the guest that made it, which is
    // what it means on the hardware and what the bindings and the pipeline
    // state hang off. See GlContext.
    ios32::noteCurrentContext((const void*)ctx);
    return YES;
}

+ (id)currentContext {
    // The asking guest's own, and nil when it has not made one current here.
    //
    // This used to answer the last context set anywhere, which is what a
    // process-wide variable can say and not what GL means. On the hardware
    // "current" is per thread, and every library that manages a context of its
    // own guards on exactly that:
    //
    //     if ([EAGLContext currentContext] != imageProcessingContext)
    //         [EAGLContext setCurrentContext:imageProcessingContext];
    //
    // -- which is GPUImage's -useAsCurrentContext, and it is the reason a
    // camera filter never told this side which context it was drawing under.
    // One context was made current, once, by the main context; every thread
    // that asked after that was told that one, so every guard was satisfied and
    // setCurrentContext: was never called again.
    //
    // With the process-wide answer gone, a guest that has not made a context
    // current on this identity is told so and sets one, which is the only way
    // this side can know there are two. Nil is what a device answers there too.
    ios32::GlLock gl_lock;
    const void* mine = ios32::currentContextOf(ios32::guestKeyForCensus());
    return (Ios32MetalContext*)mine;
}

// What the guest asked for, not what is behind this. Ios32GLContext has
// answered this way since it was written and this class did not, which is a
// difference that only shows on the default backend: a guest branching on it
// is choosing between its own two pipelines, and for an ES 1.1 request the ES
// 1.1 one is the pipeline this project implements.
//
// An armv6 Unity 3.x build has no ES 2.0 renderer in it at all. It asks for ES
// 1.1, and told 2 it cannot find a device for it, prints "gfx device
// intialization failed" and exits -- with the framebuffer already built and the
// window already up.
- (int)API {
    return asked_ ? asked_ : 2;  // kEAGLRenderingAPIOpenGLES2
}

- (void)dealloc {
    ios32::GlLock gl_lock;
    // The bindings that were this context's go with it. See forgetContext:
    // a guest that makes one context per texture load leaves an entry behind
    // for each without this.
    ios32::forgetContext((const void*)self);
    // And its fixed-function state, which is the context's too: a context
    // made later at this address starts from GL's defaults.
    ios32::ios32ForgetFixedFunction((const void*)self);
    [debug_label_ release];
    [sharegroup_ release];
    [super dealloc];
}

- (id)sharegroup {
    return sharegroup_;
}

// EAGLContext's two plain properties, kept and answered. The multi-threaded
// engine is a driver optimisation the guest opts into and nothing here
// depends on, and a label is a name for a debugger. A guest may set the first
// from -applicationDidBecomeActive:, where an unknown selector fails the
// callback.
- (void)setMultiThreaded:(BOOL)on {
    multi_threaded_ = on;
}
- (BOOL)isMultiThreaded {
    return multi_threaded_;
}
- (void)setDebugLabel:(NSString*)label {
    NSString* was = debug_label_;
    debug_label_ = [label copy];
    [was release];
}
- (NSString*)debugLabel {
    return debug_label_;
}

- (BOOL)renderbufferStorage:(NSUInteger)target fromDrawable:(id)drawable {
    (void)target;
    ios32::GlLock gl_lock;
    // No drawable: the storage is taken away from the bound renderbuffer, and
    // that is a success. An engine detaches this way before it gives the
    // layer back at a new size, and one that is told NO leaves by its error
    // path -- past the unlock of the mutex its render thread then waits on
    // for good.
    if (!drawable) {
        ios32::once("-renderbufferStorage:fromDrawable: with no drawable detaches the "
                    "renderbuffer's storage and answers YES");
        ios32::metalGlDetachDrawable();
        return YES;
    }
    std::string err;
    if (!ios32::metalGlAttachLayer(drawable, &err)) {
        NSLog(@"ios32: metal: %s", err.c_str());
        return NO;
    }
    // A second guest surface in one process, said here as well as on the
    // OpenGL ES side: the fixed-function state is the same shim's under both
    // backends, and one session can host many guests. Without this one guest's
    // colour was left multiplying the guest after it -- the same under Metal as
    // under GL, and only the GL path had the hook.
    //
    // Said, and nothing more: the fixed-function state is each context's now
    // (see GlesBridge::ffFollowContext), so this context's own starts from
    // GL's defaults and the one before it keeps what its guest set. Forgetting
    // the shim's one copy here took a guest's GL_TEXTURE_2D when a second
    // context of its own took a surface, and every draw of the guest after it
    // was a flat quad.
    if (drawable && !ios32::g_contexts_with_a_drawable.count((__bridge const void*)self)) {
        if (!ios32::g_contexts_with_a_drawable.empty()) {
            NSLog(@"ios32: a second guest surface (metal), on a context that "
                  @"had none; it has a fixed-function state of its own");
        }
        ios32::g_contexts_with_a_drawable.insert((__bridge const void*)self);
    }
    return YES;
}

- (BOOL)presentRenderbuffer:(NSUInteger)target {
    (void)target;
    // The one entry point that arrives with the bridge's section dropped --
    // the section covers the bridge and not the framework -- and therefore the
    // one that used to run beside a guest thread's draws with nothing between
    // them. See GlLock.
    ios32::GlLock gl_lock;
    ios32::metalGlPresent();
    return YES;
}

// From iOS 10.3: no sooner than a time, or not until the last one has been up for one.
// Shown as it comes, which is what the display makes of either for a game that keeps up.
- (BOOL)presentRenderbuffer:(NSUInteger)target atTime:(CFTimeInterval)time {
    return [self presentRenderbuffer:target];
}
- (BOOL)presentRenderbuffer:(NSUInteger)target afterMinimumDuration:(CFTimeInterval)duration {
    return [self presentRenderbuffer:target];
}

@end

// GLKView, whose drawable this side never got to choose.
//
// The CAEAGLLayer -> CAMetalLayer substitution is made where the guest names a
// class, and a GLKit guest never names one: its view's +layerClass is inside
// the host's own GLKit, and answers CAEAGLLayer. So the view comes up on a real
// CAEAGLLayer, and every -bindDrawable reaches metalGlAttachLayer's "the
// guest's drawable is not a CAMetalLayer" -- 1,579 times in one run of a Corona
// app, whose CoronaView is a GLKView subclass and which spent every frame of
// every session with no render target at all. Nothing drew, and glDrawArrays
// raised GL_INVALID_FRAMEBUFFER_OPERATION for the whole run.
//
// Still a GLKView, so GLKViewController's isKindOfClass: tests and its display
// link go on working; only the layer and the two entry points that name the
// drawable belong to this side. That is the whole of the surface a guest of
// this era touches -- bindDrawable, context, setContext:, display,
// initWithFrame:context:, setDrawableDepthFormat:, setPreferredFramesPerSecond:
// and isPaused -- and the last four are GLKit's own to answer.
@interface Ios32GLKView : GLKView
@end

// The entry points the view's own binding goes through, which are defined
// with the rest of the GL surface further down.
extern "C" void ios32_glBindFramebuffer(GLenum target, GLuint framebuffer);
extern "C" void ios32_glViewport(GLint x, GLint y, GLsizei width, GLsizei height);
extern "C" void ios32_glReadPixels(GLint x, GLint y, GLsizei width, GLsizei height, GLenum format,
                                   GLenum type, void* pixels);

@implementation Ios32GLKView

+ (Class)layerClass { return [CAMetalLayer class]; }

// What GLKit's -bindDrawable does besides having a drawable: the view's
// framebuffer bound and the viewport made the whole of it. A GLKit guest
// relies on both, frame after frame -- it never binds the view's framebuffer
// itself, because GLKit has no name to give it. A guest that renders into a
// texture of its own and leaves that framebuffer bound had its next
// -glkView:drawInRect: go into the texture as well, and presented black.
// Framebuffer 0 is the drawable here.
// The scale a GLKView takes when the guest names none: the screen's -- and
// the screen is the one the guest is shown, which says 2 where the host says
// 3. Left at the host's, the drawable was 1704x960 while the guest sized its
// viewport from the 2 it was told, and drew its whole interface into the
// lower-left two thirds. Set on the layer every time, because UIKit gives a
// view whose scale nobody set the screen's again when it moves to a window.
- (CGFloat)ios32GuestScale {
    if (const CGFloat chosen = ios32::scaleChosenFor(self.layer); chosen > 0) return chosen;
    const CGFloat scale = [self ios32ToldScale];
    if (scale <= 0) return self.layer.contentsScale > 0 ? self.layer.contentsScale : 1;
    if (self.layer.contentsScale != scale) self.layer.contentsScale = scale;
    if ([NSThread isMainThread] && [super contentScaleFactor] != scale) ios32::giveTheViewItsScale(self, scale);
    return scale;
}

// The scale of the screen the guest is shown, where it chose none of its own;
// 0 where there is no such screen or it did choose.
- (CGFloat)ios32ToldScale {
    if (ios32::scaleChosenFor(self.layer) > 0) return 0;
    const char* spec = ios32::screenOverride();
    if (!spec) return 0;
    CGFloat scale = 2;
    if (const char* at = strchr(spec, '@')) scale = atof(at + 1);
    return scale > 0 ? scale : 2;
}

// And that scale is what the view answers from the start, not only once the
// first -bindDrawable has set it. UIKit gives the view the host screen's 3
// until then, and a guest may read it before it ever draws: Corona's screen
// surface takes the view's -contentScaleFactor as it is made, sized every
// viewport from bounds times 3, and drew into a drawable made at the 2 it was
// told -- its whole picture half as large again, the right and bottom off
// the screen.
- (CGFloat)contentScaleFactor {
    const CGFloat told = [self ios32ToldScale];
    return told > 0 ? told : [super contentScaleFactor];
}

- (void)bindDrawable {
    [self ios32GuestScale];
    ios32::GlLock gl_lock;
    std::string err;
    if (!ios32::metalGlAttachLayer(self.layer, &err)) {
        ios32::once(err.c_str());
        return;
    }
    // Zero is this context's drawable from here on, which it is for no
    // context that was not told so; see noFramebufferBound.
    ios32::C().fb0_is_drawable = true;
    ios32_glBindFramebuffer(GL_FRAMEBUFFER, 0);
    const CGSize size = ((CAMetalLayer*)self.layer).drawableSize;
    ios32_glViewport(0, 0, (GLsizei)size.width, (GLsizei)size.height);
}

// And its size, which GLKit reads off a renderbuffer of its own -- one that
// never exists over a Metal layer, so a guest that sizes its viewport or its
// projection from these asked GLKit and was told zero. The size the drawable
// is given when it is bound, worked out the same way and without binding: a
// guest asks in the middle of drawing into a framebuffer of its own.
- (NSInteger)drawableWidth {
    return (NSInteger)ios32::wholePixels(self.layer.bounds.size, [self ios32GuestScale]).width;
}

- (NSInteger)drawableHeight {
    return (NSInteger)ios32::wholePixels(self.layer.bounds.size, [self ios32GuestScale]).height;
}

// GLKit's own -display binds, calls -drawRect: and then presents through the
// context it was given. The present is the part that cannot be left to it:
// what it would send is -presentRenderbuffer:, and it sends it to the context
// only on the path that believes in EAGL. Doing all three here is the same
// order for a caller that reaches -display, and a caller that drives
// -bindDrawable and -drawRect: itself still gets its frame from
// -presentRenderbuffer: on Ios32MetalContext.
- (void)display {
    [self ios32Draw];
    ios32::GlLock gl_lock;
    ios32::metalGlPresent();
    // The frame the guest just finished, counted where a guest that presents
    // for itself has it counted at -presentRenderbuffer:. See presented_.
    if (ios32::ObjCBridge* bridge = ios32::ObjCBridge::live()) bridge->notePresentedFrame();
}

- (void)ios32Draw {
    // No GlLock around the whole of this, deliberately. -drawRect: is the
    // guest's own method and running it takes the bridge's section, so holding
    // the renderer's lock across it would be one thread holding the renderer
    // and wanting the section while another holds the section and wants the
    // renderer. The two halves that are this side's take the lock themselves.
    //
    // The view's context first, as GLKit's own display makes it current
    // before it draws: a GLKViewController's guest never says which context
    // its frame is for, the view does.
    id context = self.context;
    if ([context isKindOfClass:[Ios32MetalContext class]] &&
        [Ios32MetalContext currentContext] != context) {
        [Ios32MetalContext setCurrentContext:context];
    }
    [self bindDrawable];
    // A subclass's -drawRect: if it has one, and otherwise the delegate's
    // -glkView:drawInRect:. GLKView's own -drawRect: is not what calls the
    // delegate -- GLKit does that from its private -_display:, below -- so
    // sending -drawRect: to a plain GLKView drew nothing at all. A guest may
    // keep a GLKView with its controller as the delegate and call -display from
    // a display link of its own, and none of those displays then made a GL
    // call.
    static IMP glkit_draw = class_getMethodImplementation([GLKView class], @selector(drawRect:));
    id<GLKViewDelegate> delegate = self.delegate;
    if (class_getMethodImplementation(object_getClass(self), @selector(drawRect:)) == glkit_draw &&
        [delegate respondsToSelector:@selector(glkView:drawInRect:)]) {
        ios32::once("a GLKView's frame is drawn by its delegate's -glkView:drawInRect:");
        [delegate glkView:self drawInRect:self.bounds];
    } else {
        [self drawRect:self.bounds];
    }
}

// A frame drawn for the asking and read back, not shown: GLKit's own draws one
// in the host's OpenGL ES. As an iPhone answered it (tools/devprobe,
// fw_glk_snapshot): in the view's points at its scale, as opaque as it was
// drawn, and with the view's context current from then on.
- (UIImage*)snapshot {
    [self ios32Draw];
    const NSInteger w = self.drawableWidth, h = self.drawableHeight;
    if (w <= 0 || h <= 0) return nil;
    NSMutableData* const read = [NSMutableData dataWithLength:w * h * 4];
    {
        ios32::GlLock gl_lock;
        ios32_glBindFramebuffer(GL_FRAMEBUFFER, 0);
        ios32_glReadPixels(0, 0, (GLsizei)w, (GLsizei)h, GL_RGBA, GL_UNSIGNED_BYTE, read.mutableBytes);
    }
    // GL's first row is the picture's last.
    NSMutableData* const upright = [NSMutableData dataWithLength:w * h * 4];
    const auto* const from = static_cast<const uint32_t*>(read.bytes);
    auto* const to = static_cast<uint32_t*>(upright.mutableBytes);
    for (NSInteger y = 0; y < h; ++y)
        for (NSInteger x = 0; x < w; ++x) {
            const uint32_t p = from[(h - 1 - y) * w + x];
            to[y * w + x] = (p & 0xff00ff00u) | (p & 0xffu) << 16 | (p >> 16 & 0xffu);
        }
    CGColorSpaceRef const space = CGColorSpaceCreateDeviceRGB();
    CGDataProviderRef const held = CGDataProviderCreateWithCFData((__bridge CFDataRef)upright);
    CGImageRef const image = CGImageCreate(w, h, 8, 32, w * 4, space,
                                           (CGBitmapInfo)((uint32_t)kCGImageAlphaPremultipliedFirst | (uint32_t)kCGBitmapByteOrder32Little),
                                           held, nullptr, false, kCGRenderingIntentDefault);
    UIImage* const made = [UIImage imageWithCGImage:image scale:[self ios32GuestScale] orientation:UIImageOrientationUp];
    CGImageRelease(image);
    CGDataProviderRelease(held);
    CGColorSpaceRelease(space);
    return made;
}

// GLKit's would take apart a framebuffer it never made, in the host's OpenGL
// ES. This view's is taken anew by the next -bindDrawable.
- (void)deleteDrawable {
}

// GLKit's own way to a frame, which a GLKViewController's display link and
// a layer asking for display both take. It believes in EAGL all the way down:
// it makes the view's context current through +[EAGLContext
// setCurrentContext:] -- which this side declines for an Ios32MetalContext --
// binds a framebuffer of its own, calls the delegate and presents through
// that context. So the delegate ran and its frame went nowhere: a run that
// called -glkView:drawInRect: throughout presented no frame at all. The frame
// is this side's.
- (void)_display:(BOOL)flag {
    (void)flag;
    ios32::once("GLKit's -_display: is answered with this side's -display");
    [self display];
}

// The other way in, which is not the guest's and is not -display.
//
// A layer displays by asking its delegate, and a GLKView's layer's delegate is
// the view: CA::Layer::layout_and_display_if_needed sends -displayLayer:,
// GLKit answers it with its own -_display:, and that one believes in EAGL all
// the way down -- -_setFramebuffer:, -_deleteFramebuffer, and
// +[EAGLContext setCurrentContext:] with whatever is in the view's `context`.
// Here that is an Ios32MetalContext, which is an NSObject and not an
// EAGLContext, and OpenGLES dereferences it as one.
//
// A rotation is how it comes: it changes the bounds, the layer needs
// display for that reason rather than because anything asked it to draw, and
// the emulator went down inside OpenGLES with no guest frame anywhere on the
// stack. The same guest survives the same rotation on iOS 16.
//
// -display is what this side means by displaying, so that is what a layer
// asking for one gets. Answered rather than suppressed: the layer really does
// need a frame after a bounds change, and this is the frame it needs.
- (void)displayLayer:(CALayer*)layer {
    (void)layer;
    [self display];
}

@end

namespace ios32 {
// A GLKView the guest never names. The substitution above is made where a
// guest spells a class, and the commonest GLKit guest spells none: a
// GLKViewController's -loadView makes its GLKView inside GLKit, and a nib or
// storyboard names it to UIKit. Such a guest came up on a plain GLKView, so
// -display, -_display: and the Metal layer above were never its own: frames
// drawn by the delegate, none presented, black.
//
// So GLKView's own allocation is answered with the stand-in while Metal is
// the session's renderer -- GLKView itself only; a subclass, the guest's
// included, is allocated as what it is. Added to GLKView's metaclass rather
// than swapped in NSObject's, so nothing else is touched, and a class with
// its own +allocWithZone: is what +alloc and objc_alloc both go through.
void standInForGLKitsOwnViews() {
    static dispatch_once_t installed;
    dispatch_once(&installed, ^{
        Class glk = [GLKView class];
        SEL sel = @selector(allocWithZone:);
        Method m = class_getClassMethod(glk, sel);
        if (!m) return;
        IMP was = method_getImplementation(m);
        IMP now = imp_implementationWithBlock(^id(Class self_, NSZone* zone) {
            if (self_ == [GLKView class] && S().active) {
                once("GLKit's own GLKView is made as the stand-in");
                self_ = [Ios32GLKView class];
            }
            return ((id (*)(Class, SEL, NSZone*))was)(self_, sel, zone);
        });
        if (!class_addMethod(object_getClass(glk), sel, now, method_getTypeEncoding(m)))
            method_setImplementation(class_getClassMethod(glk, sel), now);
    });
}
}  // namespace ios32

// CAEAGLLayer has one property CAMetalLayer does not, and the guest sets it
// before it has drawn anything.
static char kDrawableProperties;

@interface CAMetalLayer (Ios32EAGLDrawable)
@property(nonatomic, copy) NSDictionary* drawableProperties;
@end

@implementation CAMetalLayer (Ios32EAGLDrawable)

- (NSDictionary*)drawableProperties {
    return objc_getAssociatedObject(self, &kDrawableProperties) ?: @{};
}

- (void)setDrawableProperties:(NSDictionary*)props {
    objc_setAssociatedObject(self, &kDrawableProperties, props, OBJC_ASSOCIATION_COPY);
    // The picture is of the Metal layer's own format whatever is asked for;
    // what a format without alpha means for the screen is metalGlAttachLayer's.
    // Retained backing is a promise about what is in the buffer when the next
    // frame starts, and an app that has it draws only what changed.
    //
    // A guest that asks for retained backing may, under load, draw its scene on
    // some frames and only its overlay on others. With a fresh drawable each
    // frame the overlay-only ones came up black, so the picture alternated
    // between the scene and a nearly empty screen.
    id want = props[@"kEAGLDrawablePropertyRetainedBacking"];
    if (!want) {
        // The guest passes the framework's own constant as the key, and this
        // side binds that to the real one -- so the dictionary is keyed by
        // whatever string EAGL uses, not by a name written here.
        for (id k in props) {
            if ([k isKindOfClass:NSString.class] &&
                [(NSString*)k rangeOfString:@"Retained"].location != NSNotFound) {
                want = props[k];
            }
        }
    }
    ios32::metalGlSetRetainedBacking(want != nil && [want boolValue]);
}

@end

namespace ios32 {
// kEAGLColorFormatRGB565, or a GLKView's format of that name, which GLKit asks
// its layer for.
static bool asksForNoAlpha(CAMetalLayer* layer) {
    id const view = layer.delegate;
    if ([view isKindOfClass:[GLKView class]])
        return ((GLKView*)view).drawableColorFormat == GLKViewDrawableColorFormatRGB565;
    for (id format in [layer.drawableProperties allValues])
        if ([format isKindOfClass:NSString.class] && [format containsString:@"565"]) return true;
    return false;
}
}  // namespace ios32
