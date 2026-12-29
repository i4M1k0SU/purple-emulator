// Part of core/src/metal_gl.mm: frame plumbing: targets, passes, pipelines and presenting.
// ---------------------------------------------------------- frame plumbing

void resetScratch() {
    S().scratch[S().frame].used = 0;
    // Everything anybody was holding a slice of has just become free space. See
    // Prog::ubuf_epoch.
    ++S().scratch_epoch;
}

// Bump-allocates from this frame's scratch buffer, growing it when a frame
// turns out to need more than the last one did.
bool scratchAlloc(uint32_t bytes, id<MTLBuffer>* buf, uint32_t* offset) {
    State& s = S();
    // IOS32_METAL_DIAG=freshvb gives every draw storage of its own instead of a
    // slice of the frame's. Nothing can then be written over while the GPU has
    // still to read it, so a picture that comes out right only with this set is
    // a picture spoiled by the reuse rather than by anything drawn.
    static bool fresh = [] {
        const char* v = getenv("IOS32_METAL_DIAG");
        return v && strstr(v, "freshvb");
    }();
    if (fresh) {
        id<MTLBuffer> nb = [s.device newBufferWithLength:bytes > 0 ? bytes : 4
                                                 options:MTLResourceStorageModeShared];
        if (!nb) { setError(GL_OUT_OF_MEMORY); return false; }
        if (s.cmd) {
            [s.cmd addCompletedHandler:^(id<MTLCommandBuffer>) { [nb release]; }];
        }
        *buf = nb;
        *offset = 0;
        return true;
    }
    Scratch& sc = s.scratch[s.frame];
    uint32_t aligned = (sc.used + 255u) & ~255u;  // Metal wants 256-byte offsets
    if ((uint64_t)aligned + bytes > sc.size) {
        // In 64 bits, and bounded: doubling a 32-bit size towards a want past
        // 2^31 wraps it to zero, and zero doubled is zero for ever.
        const uint64_t want = (uint64_t)aligned + bytes;
        if (want > (1ull << 30)) {
            once("a scratch allocation past a gigabyte was refused");
            setError(GL_OUT_OF_MEMORY);
            return false;
        }
        uint64_t grow = sc.size ? (uint64_t)sc.size * 2 : 1u << 20;
        while (grow < want) grow *= 2;
        id<MTLBuffer> nb = [s.device newBufferWithLength:grow
                                                 options:MTLResourceStorageModeShared];
        if (!nb) {
            setError(GL_OUT_OF_MEMORY);
            return false;
        }
        // The old buffer may still be in flight, so it is handed to the command
        // buffer to release rather than released here.
        //
        // And it may be in *this* draw. A draw takes two slices -- its vertices
        // and then its uniform block -- and the second can be the allocation
        // that grows the ring: releasing the old buffer there frees the one the
        // caller is still holding for its vertices, and the encoder is handed a
        // dead object a few lines later. That is a crash inside Metal's own
        // objc_retain with nothing of ours on the stack to name it, and a
        // camera filter chain is what hits it -- GPUImage draws from a thread
        // of its own, into its own framebuffer, so its draws are the ones that
        // grow the ring.
        //
        // So a retired buffer is never released here: it goes on a list the
        // frame's completion drains, and if there is no command buffer to
        // attach it to it waits for the next one. Nothing else in a frame can
        // free what a caller of this is holding.
        if (sc.buf) s.retired_scratch.push_back(sc.buf);
        sc.buf = nb;
        sc.size = (uint32_t)grow;
        sc.used = 0;
        aligned = 0;
        // And everything anybody cached a slice of is now in a buffer this
        // frame no longer writes into and this frame's completion will
        // release. That is the same statement resetScratch makes at the frame
        // boundary, and the epoch is how a cached slice finds out: without
        // this, a program whose uniform block had not changed went on handing
        // the encoder a slice of the retired buffer, and the day it was
        // released under one is the day Metal retained a dead object --
        // setVertexBuffer:offset:atIndex: at index 0, inside MTLSerializer,
        // with nothing of ours on the stack. See Prog::ubuf_epoch.
        ++s.scratch_epoch;
    }
    *buf = sc.buf;
    *offset = aligned;
    sc.used = aligned + bytes;
    return true;
}

// A texture for a unit the guest left pointing at nothing.
//
// ES 2.0 says sampling an incomplete texture gives opaque black, and until this
// existed the draw was simply left unbound -- which is not the same thing at
// all. ES 1.1 is not quite the same rule: there an incomplete texture means
// texturing is *disabled* for that unit, so the fragment keeps its untextured
// colour rather than going black. Every draw this currently catches is off the
// screen, so the difference has never been visible; if one ever is, the answer
// is to pick the untextured ff_ variant for that draw rather than to sample
// this. A render command encoder keeps the fragment texture the last draw set,
// so a quad naming an empty texture sampled *the previous quad's* picture,
// stretched across the whole of it. A guest that generates its terrain patches
// up front and uploads each only when the ground there changes has, at any
// moment, many with no image yet; every one of those took the binding of
// whatever was drawn before it.
Tex& incompleteTexture(bool cube = false) {
    State& s = S();
    Tex& inc = cube ? s.incomplete_cube : s.incomplete;
    if (!inc.tex) {
        LocalPool pool;
        MTLTextureDescriptor* d =
            cube ? [MTLTextureDescriptor
                       textureCubeDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                       size:1
                                                  mipmapped:NO]
                 : [MTLTextureDescriptor
                       texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                    width:1
                                                   height:1
                                                mipmapped:NO];
        d.usage = MTLTextureUsageShaderRead;
        inc.tex = [s.device newTextureWithDescriptor:d];
        const uint8_t black[4] = {0, 0, 0, 255};
        for (int face = 0; face < (cube ? 6 : 1); ++face) {
            [inc.tex replaceRegion:MTLRegionMake2D(0, 0, 1, 1)
                       mipmapLevel:0
                             slice:face
                         withBytes:black
                       bytesPerRow:4
                     bytesPerImage:0];
        }
        inc.w = inc.h = 1;
        inc.cube = cube;
        inc.fmt = MTLPixelFormatRGBA8Unorm;
        inc.minf = GL_NEAREST;
        inc.magf = GL_NEAREST;
        inc.wraps = GL_CLAMP_TO_EDGE;
        inc.wrapt = GL_CLAMP_TO_EDGE;
        inc.smp_dirty = true;
    }
    return inc;
}

// Depth and stencil in one texture, which is what the guests ask for --
// GL_DEPTH24_STENCIL8_OES attached to both points -- and what lets a pass have
// a stencil buffer at all. Separate textures would work and would need two
// attachments and two formats threaded through every pipeline key; one texture
// is the shape the era's hardware had and the shape the apps build.
id<MTLTexture> makeDepth(int w, int h) {
    LocalPool pool;
    MTLTextureDescriptor* d = [MTLTextureDescriptor
        texture2DDescriptorWithPixelFormat:kDepthStencilFormat
                                     width:std::max(w, 1)
                                    height:std::max(h, 1)
                                 mipmapped:NO];
    d.usage = MTLTextureUsageRenderTarget;
    d.storageMode = MTLStorageModePrivate;
    return [S().device newTextureWithDescriptor:d];
}

// A depth texture the guest both draws into and compares against
// (GL_OES_depth_texture with GL_EXT_shadow_samplers). The pass's own
// depth-and-stencil format, because a framebuffer's depth attachment has to
// agree with every pipeline drawn in it, and readable, because a
// sampler2DShadow reads it. Owned by the caller.
id<MTLTexture> makeDepthTexture(int w, int h) {
    LocalPool pool;
    MTLTextureDescriptor* d = [MTLTextureDescriptor
        texture2DDescriptorWithPixelFormat:kDepthStencilFormat
                                     width:std::max(w, 1)
                                    height:std::max(h, 1)
                                 mipmapped:NO];
    d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    d.storageMode = MTLStorageModePrivate;
    return [S().device newTextureWithDescriptor:d];
}

// The end of a depth texture's luminance view, wherever the texture it shows
// is let go. See depthAsLuminance.
void dropDepthView(Tex& t) {
    [t.depth_view release];
    t.depth_view = nil;
    t.depth_view_of = nil;
}

// A depth texture as a plain sampler2D reads it. GL_OES_depth_texture has a
// texture2D of one answer as a GL_LUMINANCE texture would -- the depth in
// red, green and blue, and one in alpha -- and a post effect reads it that
// way: a depth of field samples the scene's depth texture through an ordinary
// sampler2D and takes .r, or .x, or whichever it likes.
//
// Metal reads a depth format through a texture2d<float> as it stands, with the
// depth in red; what it would leave at zero is green and blue, and a swizzle
// puts red there. The swizzle cannot be the texture's own -- a descriptor with
// one is refused for a render target -- so it is a view's, made the first time
// a plain sampler reads the texture and kept until the texture under it is
// another one. A view holds its texture, which is why comparing against
// `depth_view_of` is safe: the address cannot have been given to anything else
// while the view stands. On a device whose swizzle does nothing (see
// textureSwizzleWorks) the texture is bound as it is and answers (d, 0, 0, 1).
id<MTLTexture> depthAsLuminance(Tex& t) {
    if (!t.tex || !S().swizzle) return t.tex;
    if (t.depth_view && t.depth_view_of == t.tex) return t.depth_view;
    dropDepthView(t);
    t.depth_view = [t.tex
        newTextureViewWithPixelFormat:t.tex.pixelFormat
                          textureType:MTLTextureType2D
                               levels:NSMakeRange(0, 1)
                               slices:NSMakeRange(0, 1)
                              swizzle:MTLTextureSwizzleChannelsMake(
                                          MTLTextureSwizzleRed, MTLTextureSwizzleRed,
                                          MTLTextureSwizzleRed, MTLTextureSwizzleOne)];
    if (!t.depth_view) return t.tex;
    t.depth_view_of = t.tex;
    return t.depth_view;
}

// The stand-in for a sampler2DShadow with no depth texture behind it; see
// State::incomplete_depth. Private memory cannot be written from here, so the
// far plane is put there by a pass of its own on a command buffer of its own --
// committed now, it is on the queue ahead of the frame being encoded, which is
// not committed until the present.
Tex& incompleteDepthTexture() {
    State& s = S();
    Tex& inc = s.incomplete_depth;
    if (!inc.tex) {
        LocalPool pool;
        inc.tex = makeDepthTexture(1, 1);
        MTLRenderPassDescriptor* rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.depthAttachment.texture = inc.tex;
        rp.depthAttachment.loadAction = MTLLoadActionClear;
        rp.depthAttachment.clearDepth = 1.0;
        rp.depthAttachment.storeAction = MTLStoreActionStore;
        rp.stencilAttachment.texture = inc.tex;
        rp.stencilAttachment.loadAction = MTLLoadActionClear;
        rp.stencilAttachment.storeAction = MTLStoreActionStore;
        if (id<MTLCommandBuffer> cmd = [s.queue commandBuffer]) {
            [[cmd renderCommandEncoderWithDescriptor:rp] endEncoding];
            noteGpuTimeOf(cmd);
            [cmd commit];
        }
        inc.w = inc.h = 1;
        inc.depth = true;
        inc.fmt = kDepthStencilFormat;
        inc.base = GL_DEPTH_COMPONENT;
        inc.minf = GL_NEAREST;
        inc.magf = GL_NEAREST;
        inc.wraps = GL_CLAMP_TO_EDGE;
        inc.wrapt = GL_CLAMP_TO_EDGE;
        inc.smp_dirty = true;
    }
    return inc;
}

void ensureDepth(int w, int h) {
    State& s = S();
    if (s.depth && (int)s.depth.width == w && (int)s.depth.height == h) return;
    [s.depth release];
    // Owned outright: makeDepth answers a texture that is the caller's, and
    // the release above is the only one.
    s.depth = makeDepth(w, h);
}

// Works out what the bound framebuffer draws into.
//
// The default framebuffer is not simply name zero. An app of this era makes a
// framebuffer of its own, attaches the renderbuffer that
// -renderbufferStorage:fromDrawable: gave the layer's storage to, and treats
// that as its screen -- so a nonzero binding is far more often the drawable
// than it is a texture. What makes a framebuffer offscreen is an attachment
// this side can point at; everything else falls back to the drawable, which is
// what every app that already draws through here was being given anyway.
//
// Allocates nothing, because it also runs from the queries.
void resolveTarget() {
    State& s = S();
    s.rt_color = nil;
    s.rt_depth = nil;
    s.rt_default = true;
    s.rt_top_down = true;
    s.rt_depthless = false;
    s.rt_w = s.fb_w;
    s.rt_h = s.fb_h;
    s.rt_fmt = s.layer ? s.layer.pixelFormat : MTLPixelFormatBGRA8Unorm;
    const GLuint fbo = C().bound_fbo;
    if (!fbo) return;
    auto it = s.framebuffers.find(fbo);
    if (it == s.framebuffers.end()) return;
    const Fbo& f = it->second;
    // Framebuffer 0 is left alone: it is a GLKView's, whose depth GLKit gives
    // it from drawableDepthFormat without the guest attaching anything.
    s.rt_depthless = !f.depth_rbo && !f.depth_tex;

    id<MTLTexture> color = nil;
    bool top_down = false;
    if (f.color_tex) {
        auto t = s.textures.find(f.color_tex);
        if (t != s.textures.end()) color = t->second.tex;
    } else if (f.color_rbo) {
        auto r = s.renderbuffers.find(f.color_rbo);
        if (r != s.renderbuffers.end() && !r->second.drawable) {
            color = r->second.tex;
            top_down = r->second.top_down;
        }
    }
    // A framebuffer with a depth texture and no colour at all: a shadow map.
    // It draws into the texture, never into the drawable, so it is offscreen
    // whatever colour it has -- and the colour it has is implicit_color, which
    // beginPass makes when it is missing or the wrong size. Nil here until
    // then, because this also runs from the queries and makes nothing.
    id<MTLTexture> depth_only = nil;
    if (!color && !f.color_rbo && f.depth_tex) {
        auto t = s.textures.find(f.depth_tex);
        if (t != s.textures.end() && t->second.depth && t->second.tex) {
            depth_only = t->second.tex;
            if (f.implicit_color && f.implicit_color.width == depth_only.width &&
                f.implicit_color.height == depth_only.height) {
                color = f.implicit_color;
            }
        }
    }
    if (!color && !depth_only) return;
    if (depth_only) {
        once("a framebuffer the guest bound draws depth alone, into a depth texture");
        s.rt_default = false;
        s.rt_top_down = false;
        s.rt_color = color;
        s.rt_depth = depth_only;
        s.rt_w = (int)depth_only.width;
        s.rt_h = (int)depth_only.height;
        s.rt_fmt = MTLPixelFormatRGBA8Unorm;
        return;
    }

    // Once a session -- s.said is emptied by metalGlReset -- because "the
    // guest is drawing into a texture" and "the guest is drawing on the
    // screen" are the two halves of a picture that never arrives, and the
    // frame counter climbs either way.
    once("a framebuffer the guest bound draws into a texture, not the drawable");
    s.rt_default = false;
    s.rt_top_down = top_down;
    s.rt_color = color;
    s.rt_w = (int)color.width;
    s.rt_h = (int)color.height;
    s.rt_fmt = color.pixelFormat;
    if (f.depth_rbo) {
        auto r = s.renderbuffers.find(f.depth_rbo);
        if (r != s.renderbuffers.end()) s.rt_depth = r->second.tex;
    } else if (f.depth_tex) {
        auto t = s.textures.find(f.depth_tex);
        if (t != s.textures.end()) s.rt_depth = t->second.tex;
    }
}

// One texture the size of the drawable, private to the GPU, made once.
id<MTLTexture> ensureRetained(id<MTLTexture> like) {
    State& s = S();
    if (s.retained && s.retained.width == like.width &&
        s.retained.height == like.height &&
        s.retained.pixelFormat == like.pixelFormat) {
        return s.retained;
    }
    [s.retained release];
    s.retained = nil;
    LocalPool pool;
    MTLTextureDescriptor* d = [MTLTextureDescriptor
        texture2DDescriptorWithPixelFormat:like.pixelFormat
                                     width:like.width
                                    height:like.height
                                 mipmapped:NO];
    d.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
    d.storageMode = MTLStorageModePrivate;
    // Owned outright, as the depth texture above is.
    s.retained = [s.device newTextureWithDescriptor:d];
    return s.retained;
}

// The two halves of retained backing, one blit each and both on the frame's
// own command buffer -- so their order against the render passes between them
// is Metal's to keep rather than this side's to arrange.
void blitTexture(id<MTLTexture> from, id<MTLTexture> to) {
    State& s = S();
    if (!from || !to || !s.cmd) return;
    LocalPool pool;
    id<MTLBlitCommandEncoder> b = [s.cmd blitCommandEncoder];
    [b copyFromTexture:from
             sourceSlice:0
             sourceLevel:0
            sourceOrigin:MTLOriginMake(0, 0, 0)
              sourceSize:MTLSizeMake(from.width, from.height, 1)
               toTexture:to
        destinationSlice:0
        destinationLevel:0
       destinationOrigin:MTLOriginMake(0, 0, 0)];
    [b endEncoding];
}

// The layer a drawable renderbuffer stands for, when it is one of the kept
// ones; nil for the current layer, for a renderbuffer that is not a drawable's,
// and for no renderbuffer at all.
static CAMetalLayer* keptLayerOf(GLuint rbo) {
    State& s = S();
    if (!rbo || s.kept_layers.empty()) return nil;
    auto r = s.renderbuffers.find(rbo);
    if (r == s.renderbuffers.end() || !r->second.drawable || !r->second.layer) return nil;
    CAMetalLayer* layer = (CAMetalLayer*)r->second.layer;
    if (layer == s.layer || !s.kept_layers.count(layer)) return nil;
    return layer;
}

// The colour renderbuffer of the bound framebuffer.
static GLuint boundColourRenderbuffer() {
    State& s = S();
    const GLuint fbo = C().bound_fbo;
    if (!fbo) return 0;
    auto f = s.framebuffers.find(fbo);
    return f == s.framebuffers.end() || f->second.color_tex ? 0 : f->second.color_rbo;
}

id<MTLCommandBuffer> takeCommandBuffer(State& s);
void endEncoder();

// Makes the layer the bound framebuffer draws into the one being drawn into.
//
// One layer was all this backend had: -renderbufferStorage:fromDrawable: on
// a second GL view made that view's layer the drawable, and every frame after
// it went there, whichever context drew it. A guest that gives a second,
// smaller view storage at launch from a context of its own and then draws its
// scene into its first view for the rest of the session had every one of its
// frames presented into the second view's layer, which nobody could see. The
// guest's own view, never presented into, stayed white.
//
// So a renderbuffer remembers the layer it was given storage from, and a
// draw into a framebuffer whose colour is another layer's renderbuffer moves
// the drawable to that layer. A frame still pending on the one it leaves is
// presented first: the guest has moved on to another surface, and GL would
// have kept what was drawn there until its own present, which comes to the
// same picture a frame sooner. Nothing at all happens while there is only
// one layer.
static void followTheBoundDrawable(GLuint rbo) {
    State& s = S();
    CAMetalLayer* want = keptLayerOf(rbo);
    if (!want) return;
    LocalPool pool;
    if (s.drawable) {
        endEncoder();
        id<MTLCommandBuffer> cmd = takeCommandBuffer(s);
        id<CAMetalDrawable> drawable = s.drawable;
        s.drawable = nil;
        if (cmd) {
            [cmd presentDrawable:drawable];
            dispatch_semaphore_t sem = s.inflight;
            [cmd addCompletedHandler:^(id<MTLCommandBuffer>) { dispatch_semaphore_signal(sem); }];
            noteGpuTimeOf(cmd);
            [cmd commit];
            [cmd release];
            ++s.frame_seq;
            ++s.stats.presents;
        } else {
            dispatch_semaphore_signal(s.inflight);
        }
        [drawable release];
        s.frame = (s.frame + 1) % kFramesInFlight;
        s.restore_owed = false;
        s.frame_draws = 0;
        s.frame_flats = 0;
    }
    if (s.layer) {
        State::KeptLayer& k = s.kept_layers[s.layer];
        [k.depth release];
        k = State::KeptLayer{s.storage, s.storage_scale, s.fb_w, s.fb_h, s.depth};
    } else {
        [s.depth release];
    }
    auto it = s.kept_layers.find(want);
    const State::KeptLayer to = it->second;
    s.kept_layers.erase(it);
    s.layer = want;  // the retain kept_layers held is s.layer's now
    s.storage = to.storage;
    s.storage_scale = to.storage_scale;
    s.fb_w = to.fb_w;
    s.fb_h = to.fb_h;
    s.depth = to.depth;
    s.frame_lost = false;
    static int said = 0;
    if (said++ < 6) {
        NSLog(@"ios32: metal: drawing into the %dx%d layer of %s again (%zu other "
              @"layer%s kept)",
              s.fb_w, s.fb_h, object_getClassName(s.layer.delegate), s.kept_layers.size(),
              s.kept_layers.size() == 1 ? "" : "s");
    }
    resolveTarget();
}

// The pixels a layer of `points` at `scale` is given: the nearest whole
// number each way, not the one below.
//
// A view's bounds that came back through a rotation are 479.99999999999994 by
// 319.99999999999994, and twice that is a hair short of 960 by 640. Cut off,
// the surface was 959x639 where a device gave 960x640: a pixel short of the
// viewport the guest had set for it, so a viewport that was the drawable's
// transpose to the pixel no longer was, and the guest was told a size no
// device ever told it.
CGSize wholePixels(CGSize points, CGFloat scale) {
    return CGSizeMake(round(points.width * scale), round(points.height * scale));
}

bool ensureFrame() {
    State& s = S();
    followTheBoundDrawable(boundColourRenderbuffer());
    if (s.drawable) return true;
    if (!s.layer) return false;
    // Already told no once this frame. Asking again is what turns a dropped
    // frame into half a frame: the pool refills partway through, the pass
    // opens with the frame's clear still pending, and what reaches the display
    // is the clear colour with only the draws that came after that moment on
    // top of it. A black screen keeping a few late overlay elements is exactly
    // that shape. Low Power Mode empties the pool, as does a screen recorder
    // holding surfaces.
    //
    // So the frame is given up whole. The display keeps the picture it already
    // has, which is a dropped frame; the guest's clear stays pending and the
    // next frame that gets a drawable performs it.
    if (s.frame_lost) return false;
    LocalPool pool;
    // A renderbuffer is what its storage was given -- a size, and the scale
    // its picture is shown at -- and stays so when its layer changes until
    // the guest gives it storage again. A CAMetalLayer behind a view is kept
    // in step with the view by UIKit instead. The scale is the one that
    // shows: under a view whose contentMode is top-left the picture is drawn at
    // its pixels over the layer's scale rather than stretched to the bounds,
    // and the 1 its storage was given becomes the screen's 3 when the view goes
    // into a window -- a 1024-pixel picture comes out 341 points wide, in the
    // corner.
    if (s.restorage_owed.exchange(false)) {
        const CGSize b = s.layer.bounds.size;
        const CGFloat sc = s.layer.contentsScale > 0 ? s.layer.contentsScale : 1;
        s.storage = wholePixels(b, sc);
        s.storage_scale = sc;
    }
    //
    // Put back on the main thread, where UIKit changed them, rather than from
    // here: a layer whose properties two threads write frame after frame is
    // one UIKit and this side are fighting over. Asked once at a time; until
    // the main thread has run it, a frame takes the drawable the layer has.
    const bool scale_off = s.storage_scale > 0 && s.layer.contentsScale != s.storage_scale;
    const bool size_off = s.storage.width > 0 && s.storage.height > 0 &&
                          !CGSizeEqualToSize(s.layer.drawableSize, s.storage);
    if ((scale_off || size_off) && !s.keep_pending.exchange(true)) {
        static int said = 0;
        if (said++ < 4) {
            NSLog(@"ios32: metal: the layer became %.0fx%.0f @%.0f behind the guest; "
                  @"kept at the %.0fx%.0f @%.0f its storage was given",
                  s.layer.drawableSize.width, s.layer.drawableSize.height,
                  s.layer.contentsScale, s.storage.width, s.storage.height,
                  s.storage_scale);
        }
        CAMetalLayer* layer = [s.layer retain];
        dispatch_async(dispatch_get_main_queue(), ^{
            // What the storage is when this runs, not what it was when this
            // was asked for. The main queue is a turn of the main thread's
            // run loop away, and a guest can give the renderbuffer storage
            // again in between: one sets its view's contentScaleFactor to 2,
            // which is seen here as a layer that moved behind 320x480 @1,
            // and then allocates its renderbuffer from the layer, 960x640
            // @2. Written from a copy taken at the asking, the layer went
            // back to 320x480 @1 under the storage the guest had just been
            // told about; the guest laid out again at that scale and drew a
            // 960x640 viewport into a 480x320 drawable, the lower-left
            // quarter of its picture at twice the size. Read under the
            // renderer's lock, which is what a storage call holds, and
            // written outside it: a layer's setters can reach a delegate of
            // the guest's. A layer that is no longer the one drawn into has
            // nothing to be put back to.
            CGFloat scale = 0;
            CGSize size = CGSizeZero;
            {
                ios32::GlLock gl_lock;
                const State& now = S();
                if (now.layer == layer) {
                    scale = now.storage_scale;
                    size = now.storage;
                }
            }
            if (scale > 0 && layer.contentsScale != scale) layer.contentsScale = scale;
            if (size.width > 0 && size.height > 0 && !CGSizeEqualToSize(layer.drawableSize, size))
                layer.drawableSize = size;
            S().keep_pending.store(false);
            [layer release];
        });
    }
    // A frame opened with no drawable for the passes into the guest's own
    // textures (see openOffscreenFrame) already holds a count of the
    // semaphore, its slot of the scratch ring and the command buffer. The
    // drawable joins that frame rather than starting another: what was drawn
    // into a texture belongs to the frame that shows it, which is why an
    // offscreen pass takes a frame at all (see ensureEncoder).
    const bool joining = s.frame_offscreen;
    if (!joining) dispatch_semaphore_wait(s.inflight, DISPATCH_TIME_FOREVER);
    s.drawable = [[s.layer nextDrawable] retain];
    countLive(s.drawable, g_live_drawables);
    if (!s.drawable) {
        s.frame_lost = true;
        // The layer has no drawable to give -- the app is off screen, or three
        // frames are already queued. Not an error, just nothing to draw into.
        //
        // Counted, and it had never been counted before. This is the one path
        // that drops the *front* of a frame and keeps the back of it: the draws
        // that arrive while the pool is empty are dropped one by one, the pool
        // refills partway through, and the pass that finally opens still has the
        // frame's clear pending -- so what reaches the display is the guest's
        // clear colour with whatever it drew after that moment on top of it.
        // A black screen keeping a few overlay elements is exactly that shape,
        // and everything that empties the drawable pool -- Low Power Mode, a
        // screen recorder holding presented frames -- is load.
        ++s.frame_no_drawable;
        // The open frame's count is that frame's to give back, when its
        // command buffer is committed.
        if (!joining) dispatch_semaphore_signal(s.inflight);
        return false;
    }
    if (joining) {
        s.frame_offscreen = false;
    } else {
        s.cmd = [[s.queue commandBuffer] retain];
        countLive(s.cmd, g_live_command_buffers);
        s.cmd_work = beganWork(s.cmd);
    }
    // What was on the screen last time, put back before anything is drawn.
    //
    // This is the whole of retained backing. A guest that asks for it, with
    // kEAGLDrawablePropertyRetainedBacking, may under load draw its scene on
    // some frames and only its overlay on others, which is what an app with a
    // retained renderbuffer is entitled to do. A drawable out of a pool of
    // three holds the picture from three presents ago or nothing at all, so the
    // overlay-only frames came up nearly black and the picture alternated with
    // the scene.
    // ...but only if the frame turns out to want it, which is not known here.
    // See ensureEncoder, and the note on State::restore_owed.
    s.restore_owed = s.retain_backing && s.retained != nil;
    // A frame joined is already writing its slot.
    if (!joining) resetScratch();
    s.drawable_touched = false;
    s.fb_w = (int)s.drawable.texture.width;
    s.fb_h = (int)s.drawable.texture.height;
    ensureDepth(s.fb_w, s.fb_h);
    return true;
}

// What the bound framebuffer has been drawing into, for the two calls that read
// a framebuffer back. Null when there is nothing there yet.
id<MTLTexture> readTarget() {
    State& s = S();
    // The drawable holds the texture its getter answers with.
    LocalPool pool;
    resolveTarget();
    if (!s.rt_default) return s.rt_color;
    return s.drawable ? s.drawable.texture : nil;
}

void endEncoder() {
    State& s = S();
    if (!s.enc) return;
    [s.enc endEncoding];
    [s.enc release];
    s.enc = nil;
    s.enc_color = nil;
}

// Whether a draw that has not run yet reads this texture. The semaphore lets
// at most kFramesInFlight frames be outstanding, so anything sampled longer ago
// than that has certainly been read.
bool sampledInFlight(const Tex& t) {
    const State& s = S();
    return t.sampled_frame && s.frame_seq - t.sampled_frame < (uint64_t)kFramesInFlight;
}

// Submits everything queued so far, and by default waits for the GPU to finish
// it -- which is what anything reading the drawable back has to do first. A
// replacement command buffer is put in place rather than leaving none: the
// frame this one belonged to still holds a drawable and a semaphore count, and
// only metalGlPresent may give those back.
//
// Except a frame with no drawable (see openOffscreenFrame), which ends here:
// there is nothing for a present to give back but the count, and a guest with
// no layer to present to may never present at all. The count goes back when
// the GPU has run the buffer, as a presented frame's does, and the next frame
// writes the next slot of the scratch ring.
//
// `wait` is the difference between glFinish and glFlush, and it is the whole
// difference: flushing promises only that what has been asked for will happen
// in finite time, and a guest that calls it once a frame -- which is what an
// EAGL app does, just before it presents -- would pay a full GPU round trip
// per frame for a promise it did not ask for. The sampled-texture bookkeeping
// stays put without the wait, because nothing has been proved to have run.
// The frame's command buffer, taken out of the shared state in one step.
//
// A committed command buffer must never be reachable from State, because
// committing one twice is an abort inside Metal that nothing can catch -- and
// two threads really are in here at once. The present arrives as a host
// method, -[EAGLContext presentRenderbuffer:], and the bridge reaches a host
// method with its section dropped (see HostCall); a GL trap from another guest
// context reaches this file with the section held. Those do not exclude each
// other. A guest can do both at once -- GPUImage reads its filter chain back
// with glReadPixels from a queue of the guest's own while Unity presents on the
// main context -- and the process died on `commit an already committed command
// buffer' inside flushCommands.
//
// So the pointer is swapped out under a lock and whoever wins it owns the
// buffer and is the only one who may commit it. Everybody else sees nil, which
// is a state they all already handle: it is what holds between frames.
//
// This is not the whole of the concurrency question -- the rest of State is
// shared the same way, and the answer to that is a command buffer per
// GlContext rather than one for the process. It is the whole of the crash.
id<MTLCommandBuffer> takeCommandBuffer(State& s) {
    static std::mutex mu;
    std::lock_guard<std::mutex> lk(mu);
    id<MTLCommandBuffer> cmd = s.cmd;
    s.cmd = nil;
    return cmd;
}

void flushCommands(bool wait = true) {
    State& s = S();
    endEncoder();
    id<MTLCommandBuffer> cmd = takeCommandBuffer(s);
    if (!cmd) return;
    LocalPool pool;
    // Counted only inside a frame, which is what a drawable in hand means. A
    // flush between frames costs nothing; one in the middle of a frame ends the
    // pass and reopens it, and the census is here to say how often that happens
    // under load -- a guest's texture loaders reach this through
    // sampledInFlight on every upload into a texture the frame is still using.
    if (s.drawable) ++s.frame_flushes;
    // Scratch buffers the ring outgrew, released when this command buffer has
    // run: the draws that are holding them are in it. See scratchAlloc.
    if (!s.retired_scratch.empty()) {
        auto* going = new std::vector<id<MTLBuffer>>(std::move(s.retired_scratch));
        s.retired_scratch.clear();
        [cmd addCompletedHandler:^(id<MTLCommandBuffer>) {
            for (id<MTLBuffer> b : *going) [b release];
            delete going;
        }];
    }
    const bool ends_the_frame = s.frame_offscreen;
    if (ends_the_frame) {
        dispatch_semaphore_t sem = s.inflight;
        [cmd addCompletedHandler:^(id<MTLCommandBuffer>) { dispatch_semaphore_signal(sem); }];
    }
    noteGpuTimeOf(cmd);
    [cmd commit];
    if (wait) [cmd waitUntilCompleted];
    [cmd release];
    if (ends_the_frame) {
        s.frame_offscreen = false;
        ++s.frame_seq;
        s.frame = (s.frame + 1) % kFramesInFlight;
    } else {
        s.cmd = [[s.queue commandBuffer] retain];
        countLive(s.cmd, g_live_command_buffers);
        s.cmd_work = beganWork(s.cmd);
    }
    // Waited for, so every draw encoded up to here has read what it was going
    // to read.
    if (wait) {
        for (auto& t : s.textures) t.second.sampled_frame = 0;
        for (auto& [key, c] : g_contexts)
            for (Tex& t : c.default_tex) t.sampled_frame = 0;
    }
}

// Hands the GPU the open command buffer if gpuWork() has to finish it before
// `work` is done, for whoever is about to wait for that or to ask after it until
// it is: nothing else may be going to commit it. Once it has gone there is
// nothing to do, so a guest that polls ends its render pass once.
void commitWhatIsWaitedFor(uint64_t work) {
    const State& s = S();
    if (s.cmd && s.cmd_work <= work) flushCommands(false);
}

// How a texture of that base format is read back; defined with the rest of the
// pixel-format decisions, and needed here by the rename below.
MTLTextureSwizzleChannels swizzleFor(GLenum base);

// Puts texels into a texture without ever waiting for the GPU.
//
// GL lets a guest upload into a texture at any moment, including one that draws
// already queued this frame are going to sample. Those draws are encoded and
// not run -- the command buffer is committed at the present -- so a plain
// replaceRegion is a processor write that lands before every one of them reads,
// and they all end up sampling the newest upload instead of the one that was
// there when they were issued.
//
// There were two answers here and both were wrong for a guest that needs one.
// flushCommands() commits and waits, which is a full GPU round trip on the main
// thread. Renaming the texture is free but only works when the write covers the
// whole level, and a guest's movie planes sit in power-of-two textures larger
// than the pictures put into them, so a write never covers one.
//
// This is what the driver does instead: the texels go into a buffer and a blit
// copies them in, so the write takes its place in the queue *between* the draws
// that came before it and the draws that come after. Nothing is waited for, the
// pixels outside the region are untouched, and the only new cost is one memcpy
// into memory the frame had already allocated.
//
// The render pass is closed for the blit and reopens on the next draw with its
// load action set to preserve -- which the deferred-clear bookkeeping already
// arranges, and which flushCommands did as well, so that half is not new.
void writeTexture(Tex& t, GLint level, int x, int y, int w, int h, const void* bytes,
                  int bytes_per_row, int slice = 0) {
    State& s = S();
    if (!t.tex || !bytes || w <= 0 || h <= 0) return;
    LocalPool pool;
    auto direct = [&] {
        // The slice-taking form, which the two-dimensional one is the slice-zero
        // case of. Metal wants bytesPerImage with it, and zero means "one image"
        // -- which is what every call here writes, a face or a level at a time.
        [t.tex replaceRegion:MTLRegionMake2D(x, y, w, h)
                 mipmapLevel:level
                       slice:slice
                   withBytes:bytes
                 bytesPerRow:bytes_per_row
               bytesPerImage:0];
    };
    if (!sampledInFlight(t)) {
        ++s.frame_tex_direct;
        direct();
        return;
    }
    if (!s.cmd) {
        // Between frames, and the write still has to wait for the frames
        // already committed: the semaphore lets kFramesInFlight of them be
        // outstanding, so a draw from one or two frames ago may still be
        // reading these texels.
        //
        // "Nothing queued this side to order the write against" was the old
        // reading of this, and the device disagreed: a guest can take this arm
        // hundreds of times in a session, when its movie planes are uploaded
        // outside the frame that draws them. The stall this file used to make
        // here never happened either -- flushCommands returns immediately with
        // no command buffer -- so this was never the slow path anyone thought
        // it was, and it was the unsafe one.
        //
        // A command buffer of its own, committed and not waited for. The queue
        // is serial, so a blit on it runs after everything already committed
        // and before anything committed later, which is the whole of the
        // ordering GL asks for -- and the processor does not stop.
        if (id<MTLCommandBuffer> one = [s.queue commandBuffer]) {
            beganWork(one);
            const uint32_t row = ((uint32_t)bytes_per_row + 3u) & ~3u;
            const NSUInteger want = (NSUInteger)row * h;
            const bool free_again =
                !s.upload_stage_cmd ||
                s.upload_stage_cmd.status == MTLCommandBufferStatusCompleted ||
                s.upload_stage_cmd.status == MTLCommandBufferStatusError;
            if (s.upload_stage && (!free_again || s.upload_stage.length < want)) {
                [s.upload_stage release];
                s.upload_stage = nil;
            }
            if (!s.upload_stage) {
                s.upload_stage =
                    [s.device newBufferWithLength:want
                                          options:MTLResourceStorageModeShared];
            }
            if (id<MTLBuffer> stage = s.upload_stage) {
                uint8_t* dst = (uint8_t*)[stage contents];
                if (row == (uint32_t)bytes_per_row) {
                    memcpy(dst, bytes, (size_t)row * h);
                } else {
                    for (int r = 0; r < h; ++r)
                        memcpy(dst + (size_t)r * row,
                               (const uint8_t*)bytes + (size_t)r * bytes_per_row,
                               (size_t)bytes_per_row);
                }
                id<MTLBlitCommandEncoder> b = [one blitCommandEncoder];
                [b copyFromBuffer:stage
                           sourceOffset:0
                      sourceBytesPerRow:row
                    sourceBytesPerImage:(NSUInteger)row * h
                             sourceSize:MTLSizeMake(w, h, 1)
                              toTexture:t.tex
                       destinationSlice:slice
                       destinationLevel:level
                      destinationOrigin:MTLOriginMake(x, y, 0)];
                [b endEncoding];
                [s.upload_stage_cmd release];
                s.upload_stage_cmd = [one retain];
                noteGpuTimeOf(one);
                [one commit];
                ++s.frame_tex_blit;
                return;
            }
        }
        // Only if Metal would give neither, which is the memory-pressure case
        // and is where a wrong pixel is better than no frame at all.
        ++s.frame_tex_racy;
        direct();
        return;
    }
    // A write that covers the whole of level zero of a texture with no other
    // levels needs none of the pixels that are there, so the cheapest answer is
    // a different texture: the encoder holds its own reference to the old one
    // until the frame it belongs to has run, and this one is written in place
    // with nothing to order it against.
    //
    // Taken only while a render pass is open, because that is the only time it
    // is cheaper than the blit below. Ending a pass to encode a blit makes a
    // tiled renderer write the whole attachment out to memory and read it back
    // -- eleven megabytes on a modern screen -- where a fresh texture the size
    // of the picture is a fraction of that. With no pass open the blit costs
    // neither, and it costs no allocation either, so it wins.
    // Not for a cube map: the fresh texture below carries level zero of this
    // face and nothing of the other five, which are in the allocation it
    // replaces. A whole-face write is not a whole-texture write.
    if (s.enc && !t.cube && !t.external && level == 0 && x == 0 && y == 0 && w == t.w &&
        h == t.h && t.max_level == 0) {
        MTLTextureDescriptor* d =
            [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:t.fmt
                                                               width:t.w
                                                              height:t.h
                                                           mipmapped:NO];
        // The chain the old texture had, kept: there is no content above level
        // zero to carry over -- max_level says so -- but a guest that supplies
        // its own mip levels later would find the levels gone.
        d.mipmapLevelCount = t.tex.mipmapLevelCount;
        d.usage = t.tex.usage;
        d.storageMode = t.tex.storageMode;
        if (t.base != GL_RGBA && s.swizzle) d.swizzle = swizzleFor(t.base);  // as in glTexImage2D
        // Owned outright rather than retained twice: newTextureWithDescriptor:
        // hands over a reference, and the release is the one this record held.
        // A texture renamed every frame would otherwise leak its whole image
        // each time.
        if (id<MTLTexture> fresh = [s.device newTextureWithDescriptor:d]) {
            [t.tex release];
            t.tex = fresh;
            // Not smp_dirty: a sampler is built from the filter and wrap modes
            // and the level count, and none of those moved.
            t.sampled_frame = 0;
            ++s.frame_tex_renamed;
            direct();
            return;
        }
    }
    // Metal reads the staged rows at their own stride, so a row that is not a
    // whole number of words is padded here rather than left for the driver to
    // decide about. The offset is already 256-aligned by scratchAlloc.
    const uint32_t row = ((uint32_t)bytes_per_row + 3u) & ~3u;
    id<MTLBuffer> buf = nil;
    uint32_t off = 0;
    if (!scratchAlloc(row * (uint32_t)h, &buf, &off) || !buf) {
        ++s.frame_tex_racy;
        direct();
        return;
    }
    uint8_t* dst = (uint8_t*)[buf contents] + off;
    if (row == (uint32_t)bytes_per_row) {
        memcpy(dst, bytes, (size_t)row * h);
    } else {
        for (int r = 0; r < h; ++r)
            memcpy(dst + (size_t)r * row, (const uint8_t*)bytes + (size_t)r * bytes_per_row,
                   (size_t)bytes_per_row);
    }
    endEncoder();
    id<MTLBlitCommandEncoder> b = [s.cmd blitCommandEncoder];
    [b copyFromBuffer:buf
               sourceOffset:off
          sourceBytesPerRow:row
        sourceBytesPerImage:(NSUInteger)row * h
                 sourceSize:MTLSizeMake(w, h, 1)
                  toTexture:t.tex
           destinationSlice:slice
           destinationLevel:level
          destinationOrigin:MTLOriginMake(x, y, 0)];
    [b endEncoding];
    ++s.frame_tex_blit;
}

// Whether an image is the size and the format of one of the levels a texture
// was made with, and can be written there.
bool isALevelOf(const Tex& t, GLint level, GLsizei w, GLsizei h, MTLPixelFormat fmt, GLenum base) {
    return t.tex && !t.depth && !t.external && t.fmt == fmt && t.base == base &&
           level < (GLint)t.tex.mipmapLevelCount && w == std::max(t.w >> level, 1) &&
           h == std::max(t.h >> level, 1);
}

void dropTheKeptLevel(Tex& t, GLenum target, GLint level) {
    t.kept.erase(std::remove_if(t.kept.begin(), t.kept.end(),
                                [&](const Tex::Kept& k) { return k.target == target && k.level == level; }),
                 t.kept.end());
}

// Puts a level above zero by until its level zero comes. A level like any
// other to GL, which only asks that the chain be whole when it is sampled; it
// was refused here as out of memory, and a guest that gives its pictures
// smallest first had each of them drawn from level zero at every size.
void keepTheLevel(Tex& t, Tex::Kept level) {
    dropTheKeptLevel(t, level.target, level.level);
    t.kept.push_back(std::move(level));
}

// A level above zero was written to the texture: one kept for it is older.
void noteALevel(Tex& t, GLenum target, GLint level) {
    dropTheKeptLevel(t, target, level);
    t.levels_frame = S().frame_seq;
    if (level > t.max_level) {
        t.max_level = level;
        t.smp_dirty = true;
    }
}

void applyViewportAndScissor();

// A frame with no drawable in it, for a pass into a texture or a renderbuffer
// of the guest's own when there is no drawable to be had: no layer has been
// given storage yet, or the layer's pool was empty this frame (see
// State::frame_lost).
//
// A device draws into a framebuffer object whether or not a CAEAGLLayer
// exists anywhere: an EAGL context needs no layer at all to render into a
// texture and read it back. Here a pass opened only inside a frame and a frame
// only with a drawable, so every clear and every draw into a framebuffer of
// the guest's own made while there was none was dropped, and a readback of it
// was zeroes. A guest that renders into a texture before its view exists -- an
// atlas, a glyph cache, a probe of what the GPU does -- lost all of it.
//
// It is a frame in every other way, so that nothing that counts on frames
// changes: it takes a count of the semaphore and the next slot of the scratch
// ring, as ensureFrame does, and s.cmd is its command buffer. It ends at the
// next commit -- glFlush, glFinish, a readback, a present, a session's end;
// see flushCommands -- or a drawable joins it, when one is taken while it is
// open (see ensureFrame). Default framebuffers never come here: what they draw
// into is the drawable.
bool openOffscreenFrame() {
    State& s = S();
    // Already open: a frame with neither a drawable nor this would have no
    // command buffer.
    if (s.cmd) return true;
    dispatch_semaphore_wait(s.inflight, DISPATCH_TIME_FOREVER);
    LocalPool pool;
    s.cmd = [[s.queue commandBuffer] retain];
    countLive(s.cmd, g_live_command_buffers);
    s.cmd_work = beganWork(s.cmd);
    if (!s.cmd) {
        dispatch_semaphore_signal(s.inflight);
        return false;
    }
    s.frame_offscreen = true;
    resetScratch();
    once("a pass into a framebuffer of the guest's own opened a frame with no drawable: "
         "there is none to be had");
    return true;
}

// The frame a pass into the bound draw framebuffer is encoded in: the
// drawable's, or when there is no drawable to be had and the framebuffer is
// the guest's own, one with none. See openOffscreenFrame.
bool ensureFrameForTarget() {
    State& s = S();
    if (ensureFrame()) return true;
    resolveTarget();
    return !s.rt_default && openOffscreenFrame();
}

// Opens a render pass if one is not already open, honouring whatever clear was
// asked for since the last one closed.
bool ensureEncoder() {
    State& s = S();
    // Framebuffer 0 with no drawable behind it: there is nothing to open a
    // pass on, and no error in that. The draw and the clear return before
    // they get here; this is for whatever else asks.
    if (noFramebufferBound()) return false;
    // A pool of this side's own for the whole of it: the drawable's texture,
    // the pass descriptor and the encoder are all answered autoreleased. See
    // LocalPool.
    LocalPool pool;
    // Before the open pass is looked at: it may be another layer's drawable.
    if (!s.kept_layers.empty()) followTheBoundDrawable(boundColourRenderbuffer());
    // What *this* context is drawing into, which is not necessarily what the
    // open pass is drawing into: the framebuffer binding is per context and
    // the encoder is one. A pass is one attachment from beginning to end, so a
    // context whose target is not the open pass's gets a pass of its own.
    //
    // Reusing it unasked is what put GPUImage's camera filter into Unity's
    // pass: the filter's quad went to the screen, its own texture kept the
    // clear it began with, and the AR engine reading that texture back was
    // handed a frame of nothing -- which it correctly called a duplicate of
    // the last frame of nothing.
    resolveTarget();
    id<MTLTexture> want = s.rt_default ? s.drawable.texture : s.rt_color;
    if (s.enc) {
        if (s.enc_color == want) return true;
        // Ended and not flushed: a clear still owed was asked for by whoever is
        // current now, so it belongs to the pass about to open rather than to
        // the one closing. glBindFramebuffer, which is how a context normally
        // changes target, performs the owed clear against the old target
        // before it gets here; this arm is the one where the binding did not
        // change and the *context* did.
        endEncoder();
    }
    // A frame is taken even for an offscreen pass. The work belongs to the
    // frame that will show its result, so it goes in the same command buffer,
    // and a guest that draws its scene into a texture presents it in the same
    // breath -- there is nothing to be gained by letting the two run apart.
    // When there is no drawable to be had, a pass into a framebuffer of the
    // guest's own still opens, in a frame with none: see openOffscreenFrame.
    if (!ensureFrameForTarget()) return false;
    resolveTarget();

    id<MTLTexture> color = s.rt_default ? s.drawable.texture : s.rt_color;
    id<MTLTexture> depth = s.rt_default ? s.depth : s.rt_depth;
    if (!color && !s.rt_default && depth) {
        // A depth-only framebuffer; see resolveTarget. Made here, the one place
        // that draws, at the depth texture's size, and kept on the framebuffer
        // so that the next pass over it finds the same one.
        Fbo& f = s.framebuffers[C().bound_fbo];
        [f.implicit_color release];
        MTLTextureDescriptor* d = [MTLTextureDescriptor
            texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                         width:std::max(s.rt_w, 1)
                                        height:std::max(s.rt_h, 1)
                                     mipmapped:NO];
        d.usage = MTLTextureUsageRenderTarget;
        d.storageMode = MTLStorageModePrivate;
        f.implicit_color = [s.device newTextureWithDescriptor:d];
        color = f.implicit_color;
        s.rt_color = color;
    }
    if (!color) return false;
    if (!depth && !s.rt_default) {
        // A framebuffer the guest gave no depth to still needs one, or the
        // pipelines -- every one of which is built with a depth format -- have
        // nothing to write through. Kept on the framebuffer so that a second
        // pass over the same target finds what the first one left.
        Fbo& f = s.framebuffers[C().bound_fbo];
        if (!f.implicit_depth || (int)f.implicit_depth.width != s.rt_w ||
            (int)f.implicit_depth.height != s.rt_h) {
            [f.implicit_depth release];
            f.implicit_depth = makeDepth(s.rt_w, s.rt_h);  // owned outright
        }
        depth = f.implicit_depth;
        s.rt_depth = depth;
    }

    // A clear owed to another framebuffer than this one stays owed to it: see
    // GlContext::pending_clear_fbo.
    const bool owed_here = C().pending_clear_fbo == C().bound_fbo;
    MTLRenderPassDescriptor* rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = color;
    rp.colorAttachments[0].loadAction =
        owed_here && C().pending_clear_color ? MTLLoadActionClear : MTLLoadActionLoad;
    // IOS32_METAL_DIAG=clearprobe paints the clear a colour the guest never
    // asks for.
    //
    // A screen that measures right in every part and is black anyway leaves two
    // possibilities that no counter separates: the GPU produced black, or what
    // it produced is not what reaches the display. This settles it in one run
    // and costs nothing to be sure of -- if the screen turns this blue, the
    // drawable is on the display and the guest's draws are the ones producing
    // nothing; if it stays black, the drawable is not what is being shown.
    static const bool clear_probe = [] {
        const char* v = getenv("IOS32_METAL_DIAG");
        return v && strstr(v, "clearprobe");
    }();
    // The colour glClear was called with, not the one that is current now --
    // see State::pending_clear_rgba.
    rp.colorAttachments[0].clearColor =
        clear_probe ? MTLClearColorMake(0.0, 0.1, 0.6, 1.0)
                    : MTLClearColorMake(C().pending_clear_rgba[0], C().pending_clear_rgba[1],
                                        C().pending_clear_rgba[2], C().pending_clear_rgba[3]);
    if (clear_probe) rp.colorAttachments[0].loadAction = MTLLoadActionClear;
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    rp.depthAttachment.texture = depth;
    rp.depthAttachment.loadAction =
        owed_here && C().pending_clear_depth ? MTLLoadActionClear : MTLLoadActionLoad;
    rp.depthAttachment.clearDepth = C().pending_clear_depth_value;
    rp.depthAttachment.storeAction = MTLStoreActionStore;
    // The stencil half of the same texture. Cleared and stored on the same
    // terms as the depth half, and from its own pending flag: GL clears the
    // two independently and an app that clears only the colour must not lose
    // a stencil mask it built two draws ago.
    rp.stencilAttachment.texture = depth;
    rp.stencilAttachment.loadAction =
        owed_here && C().pending_clear_stencil ? MTLLoadActionClear : MTLLoadActionLoad;
    rp.stencilAttachment.clearStencil = C().pending_clear_stencil_value;
    rp.stencilAttachment.storeAction = MTLStoreActionStore;
    if (owed_here) {
        C().pending_clear_color = C().pending_clear_depth = false;
        C().pending_clear_stencil = false;
    }
    // Where the pass writes how many samples its draws passed, which Metal asks
    // here and not at the draw. None until the guest has begun a query, after
    // which every pass has somewhere to put it: see countSamples.
    rp.visibilityResultBuffer = s.query_counts;
    s.enc_counts = s.query_counts;

    // Counted before the encoder is asked for, because the load action is read
    // off the descriptor and the descriptor is what has just been decided. A
    // second colour clear in one frame is a frame that drew and then erased.
    const bool cleared_colour =
        rp.colorAttachments[0].loadAction == MTLLoadActionClear;

    // Retained backing, put back only if this frame is going to read it.
    //
    // A drawable comes out of a pool of three and holds the picture from three
    // presents ago, so an app that has asked for a retained renderbuffer and
    // draws only what changed has to be given the last picture first. That is a
    // copy of the whole screen, and metalGlPresent makes a second one to keep it
    // -- two full-screen blits a frame that the real GL driver makes none of,
    // because an EAGL colour renderbuffer is one surface that simply is not
    // discarded.
    //
    // The first of the two is free whenever the frame begins by clearing the
    // colour attachment, because MTLLoadActionClear covers the whole of it and
    // the restored picture would be erased before a fragment reached it. That is
    // most frames of most apps -- a guest can ask for retained backing *and*
    // clear -- so the copy is made where the answer is known rather than where
    // the drawable is taken. A scissored or masked clear does not come through
    // here at all (it is a quad, see clearWithQuad) and leaves the load action
    // at Load, which is exactly when the restore is still owed.
    if (s.restore_owed && s.rt_default) {
        s.restore_owed = false;
        if (cleared_colour) {
            ++s.frame_restores_skipped;
        } else {
            blitTexture(s.retained, color);
            ++s.frame_restores;
        }
    }
    s.enc = [[s.cmd renderCommandEncoderWithDescriptor:rp] retain];
    // What it is drawing into, so the next context to ask can tell whether the
    // pass is its own. See the top of this function.
    s.enc_color = color;
    // A fresh encoder has been told nothing at all.
    s.encstate = EncCache();
    if (s.enc) {
        ++s.frame_passes;
        if (cleared_colour) ++s.frame_clears;
    }
    if (s.rt_default) s.drawable_touched = true;
    if (!s.rt_default) {
        if (!s.stats.offscreen_passes) {
            NSLog(@"ios32: metal: framebuffer %u draws into a %dx%d texture",
                  C().bound_fbo,
                  s.rt_w, s.rt_h);
        }
        // And *which* texture, by address, for the first few and then a
        // sample. This is here to be read beside the same address printed by
        // glReadPixels: a guest that draws its camera frame into a framebuffer
        // and reads it back out is asking one question -- "is the thing I read
        // the thing I drew into" -- and two numbers that can be compared is
        // the whole of the answer. From outside this line "the draws are
        // landing somewhere else" and "the draws are landing here and are
        // black" look identical.
        if (s.stats.offscreen_passes < 4 || s.stats.offscreen_passes % 240 == 0) {
            NSLog(@"ios32: metal: pass #%llu into fbo %u tex %p (%dx%d) on "
                  @"guest %#x, context %p",
                  (unsigned long long)s.stats.offscreen_passes, C().bound_fbo,
                  (void*)color, s.rt_w, s.rt_h, guestKey(), contextKey());
        }
        ++s.stats.offscreen_passes;
    }
    applyViewportAndScissor();
    return s.enc != nil;
}

void applyViewportAndScissor() {
    State& s = S();
    if (!s.enc) return;
    // Around the attachment being drawn into rather than around the screen: the
    // two are the same until a framebuffer with a texture behind it is bound,
    // and then they are not.
    const int tw = s.rt_w, th = s.rt_h;
    // GL counts rows from the bottom of the framebuffer and Metal from the top.
    GLint vx = C().viewport[0], vy = C().viewport[1], vw = C().viewport[2], vh = C().viewport[3];
    // A whole-surface viewport sized for the surface a view had before it was
    // given its old shape back, which the guest would have been told the
    // other way round. A guest may set its viewport from the renderbuffer it
    // was given at first and never ask again.
    const bool turned_back = s.rt_default && s.turned_w > 0 && s.turned_w != s.turned_h;
    if (turned_back && vx == 0 && vy == 0 && vw == s.turned_w && vh == s.turned_h)
        std::swap(vw, vh);
    if (vw <= 0 || vh <= 0) {
        vx = vy = 0;
        vw = tw;
        vh = th;
    }
    MTLViewport vp;
    vp.originX = vx;
    vp.znear = C().depth_range[0];
    vp.zfar = C().depth_range[1];
    vp.width = vw;
    if (s.rt_default) {
        s.drawn_vp_w = vw;
        s.drawn_vp_h = vh;
    }
    if (s.rt_top_down) {
        // The drawable is presented and never sampled, so the only thing that
        // has to line up is where the picture appears. Metal numbers its rows
        // from the top and GL's viewport origin is measured from the bottom,
        // which is the whole of this line.
        vp.originY = th - (vy + vh);
        vp.height = vh;
    } else {
        // A texture is different, because the guest reads it back *as a
        // texture*. GL says a colour attachment's first row is the bottom of
        // the picture, and that is the row a sampler finds at t=0; Metal's
        // first row is the top. The same triangles therefore ended up mirrored
        // in memory, which nothing noticed for as long as every way of getting
        // at the result went through glReadPixels -- and glReadPixels walks
        // the rows from the far end, so it cancelled out. An engine that
        // samples instead -- Unity draws its scene into a texture and puts that
        // on the screen -- came out upside down.
        //
        // A negative height mirrors the mapping: NDC -1 lands on row vy and
        // +1 on row vy + vh, which is GL's order. It is one line where
        // negating the position in every vertex shader would have been a
        // change to every pipeline, and it leaves the clip space the guest
        // computes exactly as the guest computed it.
        //
        // Two things follow from it and are done where they belong: the
        // triangle's orientation is mirrored too (see setFrontFacingWinding),
        // and the scissor rectangle is now in GL's rows rather than Metal's.
        vp.originY = vy + vh;
        vp.height = -(double)vh;
    }
    [s.enc setViewport:vp];

    MTLScissorRect sr;
    if (C().scissor_on) {
        GLint x = C().scissor[0], y = C().scissor[1], w = C().scissor[2], h = C().scissor[3];
        if (turned_back && x == 0 && y == 0 && w == s.turned_w && h == s.turned_h)
            std::swap(w, h);
        // Metal rejects a scissor that leaves the attachment, where GL simply
        // clips it, so it is clamped here rather than passed through.
        // Metal's rows, which are GL's own on a texture: see the viewport
        // above, where a negative height put the picture the right way up in
        // memory and left the rows numbered from the bottom.
        GLint top = s.rt_top_down ? th - (y + h) : y;
        if (x < 0) { w += x; x = 0; }
        if (top < 0) { h += top; top = 0; }
        if (w < 0) w = 0;
        if (h < 0) h = 0;
        if (x + w > tw) w = std::max(0, tw - x);
        if (top + h > th) h = std::max(0, th - top);
        sr = {(NSUInteger)x, (NSUInteger)top, (NSUInteger)w, (NSUInteger)h};
    } else {
        sr = {0, 0, (NSUInteger)std::max(tw, 0), (NSUInteger)std::max(th, 0)};
    }
    [s.enc setScissorRect:sr];
}

// Makes a clear that is still owed actually happen, for the paths that would
// otherwise let it evaporate.
//
// ios32_glClear does not clear: Metal performs one only where a render pass
// begins, so the call records what is wanted and ensureEncoder turns it into
// MTLLoadActionClear on the attachment. That works for everything that draws
// afterwards, and for the screen, because metalGlPresent opens a pass for a
// clear nothing else consumed. It does not work for anything that *reads* the
// framebuffer without presenting it -- glReadPixels and glCopyTexSubImage2D
// both call flushCommands() and readTarget() and neither opens a pass -- so
// the read came back with whatever the attachment held before, which for a
// texture nobody has drawn into is undefined and in practice zero.
//
// The differential harness measures this as `clear` (glClear then read back:
// the driver hands over the clear colour for all 4096 pixels, Metal hands over
// 00000000 and reports zero render passes) and as `clear-after-draw` (the
// clear that should have erased the draw is still pending when the read
// happens, so the read shows the draw). glCopyTexSubImage2D is 17 call sites
// across six apps by the GL census, and "clear, then copy the framebuffer into
// a texture" is exactly how an app of this era takes its own screenshot.
void performPendingClear() {
    State& s = S();
    if (!C().pending_clear_color && !C().pending_clear_depth) return;
    // Owed to a framebuffer that is not the one bound: nothing to do here, and
    // a pass opened for it would not take it. See GlContext::pending_clear_fbo.
    if (C().pending_clear_fbo != C().bound_fbo) return;
    if (!ensureEncoder()) once("a clear was lost -- the layer has no drawable");
}
