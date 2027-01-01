// Part of core/src/metal_gl.mm: the public API: what the rest of the core asks of the Metal backend.
// ------------------------------------------------------------ public API

// Whether this device applies a texture descriptor's swizzle, which is what
// lets GL_LUMINANCE, GL_ALPHA and GL_LUMINANCE_ALPHA stay one and two bytes a
// texel (see pixelLayout).
//
// Not every device does, and asking one that does not is not an error but an
// assertion: the iOS 16.4 simulator's Metal stopped the whole process with
// "Texture Swizzle is not supported on this device" at the first GL_ALPHA
// texture a guest made -- the launcher went with it, which is "every game
// fails" from where a person is sitting.
//
// Metal's feature tables give it to Apple2 and Mac2 and later, and every
// device iOS 16 runs on is Apple3 at least. The simulator is the exception
// the tables do not cover: the 16.4 and the 27.0 runtimes both describe their
// GPU as Apple2 and nothing newer, word for word, and only the second applies
// a swizzle. So a simulator is believed from the one release measured to work
// and widens before it. IOS32_NOSWIZZLE takes the widening path anyway, on
// any device, which is the way to see it working on one that would not need
// it.
static bool textureSwizzleWorks(id<MTLDevice> dev) {
    if (getenv("IOS32_NOSWIZZLE")) return false;
#if TARGET_OS_SIMULATOR
    if (@available(iOS 26.0, *)) {
    } else {
        return false;
    }
#endif
    return [dev supportsFamily:MTLGPUFamilyApple2] ||
           [dev supportsFamily:MTLGPUFamilyMac2];
}

// Whether the GPU hands a fragment function the colour already in its
// attachment, [[color(0)]] -- Metal's programmable blending, which
// GL_EXT_shader_framebuffer_fetch's gl_LastFragData is translated to. Every
// Apple GPU family has it and no Mac family does by itself; and the simulator,
// which describes its GPU as an Apple2 (see textureSwizzleWorks), is the device
// the tables do not cover. So there such a function is compiled and made into a
// pipeline once, with the device, and the extension is named only where both
// were made: a guest that reads the name writes its blending in the shader and
// has no other way to draw it. A phone's own GPU is not asked: compiling for
// the answer the table gives was up to 0.4 s of an iPad's launch.
static bool readsItsColourAttachment(id<MTLDevice> dev) {
    if (![dev supportsFamily:MTLGPUFamilyApple1]) return false;
#if TARGET_OS_IOS && !TARGET_OS_SIMULATOR && !TARGET_OS_MACCATALYST
    return true;
#endif
    @autoreleasepool {
        NSError* err = nil;
        id<MTLLibrary> lib = [dev newLibraryWithSource:
                                      @"#include <metal_stdlib>\n"
                                      @"using namespace metal;\n"
                                      @"struct V { float4 p [[position]]; };\n"
                                      @"vertex V ios32_vs(uint i [[vertex_id]]) {\n"
                                      @"    V v; v.p = float4(float(i), 0.0, 0.0, 1.0); return v; }\n"
                                      @"fragment float4 ios32_fs(V v [[stage_in]],\n"
                                      @"    float4 last [[color(0)]]) { return last * 0.5; }\n"
                                                 options:nil
                                                   error:&err];
        if (!lib) return false;
        MTLRenderPipelineDescriptor* d = [[[MTLRenderPipelineDescriptor alloc] init] autorelease];
        d.vertexFunction = [[lib newFunctionWithName:@"ios32_vs"] autorelease];
        d.fragmentFunction = [[lib newFunctionWithName:@"ios32_fs"] autorelease];
        d.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
        [lib release];
        id<MTLRenderPipelineState> made = [dev newRenderPipelineStateWithDescriptor:d error:&err];
        if (!made) return false;
        [made release];
        return true;
    }
}

// The extensions an iPhone 5 named, an SGX543 under iOS 9.0.2 (devprobe's
// fw.gles.strings.ES1 and .ES2), each list in the device's order. The lists
// this backend gives are these less what it does not answer -- see
// kNotAnswered -- and the order is kept: an engine reads the list to choose
// its paths and fill its table of entry points, and was tested against these.
constexpr const char* kDeviceES1Extensions[] = {
    "GL_OES_blend_equation_separate", "GL_OES_blend_func_separate", "GL_OES_blend_subtract",
    "GL_OES_compressed_paletted_texture", "GL_OES_depth24", "GL_OES_draw_texture",
    "GL_OES_element_index_uint", "GL_OES_fbo_render_mipmap", "GL_OES_framebuffer_object",
    "GL_OES_mapbuffer", "GL_OES_matrix_palette", "GL_OES_packed_depth_stencil",
    "GL_OES_point_size_array", "GL_OES_point_sprite", "GL_OES_read_format",
    "GL_OES_rgb8_rgba8", "GL_OES_stencil_wrap", "GL_OES_stencil8",
    "GL_OES_texture_mirrored_repeat", "GL_OES_vertex_array_object", "GL_EXT_blend_minmax",
    "GL_EXT_debug_label", "GL_EXT_debug_marker", "GL_EXT_discard_framebuffer",
    "GL_EXT_map_buffer_range", "GL_EXT_read_format_bgra", "GL_EXT_texture_filter_anisotropic",
    "GL_EXT_texture_lod_bias", "GL_EXT_texture_storage", "GL_APPLE_copy_texture_levels",
    "GL_APPLE_framebuffer_multisample", "GL_APPLE_texture_2D_limited_npot",
    "GL_APPLE_texture_format_BGRA8888", "GL_APPLE_texture_max_level", "GL_IMG_read_format",
    "GL_IMG_texture_compression_pvrtc",
};
constexpr const char* kDeviceES2Extensions[] = {
    "GL_OES_depth_texture", "GL_OES_depth24", "GL_OES_element_index_uint",
    "GL_OES_fbo_render_mipmap", "GL_OES_mapbuffer", "GL_OES_packed_depth_stencil",
    "GL_OES_rgb8_rgba8", "GL_OES_standard_derivatives", "GL_OES_texture_float",
    "GL_OES_texture_half_float", "GL_OES_texture_half_float_linear",
    "GL_OES_vertex_array_object", "GL_EXT_blend_minmax", "GL_EXT_color_buffer_half_float",
    "GL_EXT_debug_label", "GL_EXT_debug_marker", "GL_EXT_discard_framebuffer",
    "GL_EXT_draw_instanced", "GL_EXT_instanced_arrays", "GL_EXT_map_buffer_range",
    "GL_EXT_occlusion_query_boolean", "GL_EXT_pvrtc_sRGB", "GL_EXT_read_format_bgra",
    "GL_EXT_separate_shader_objects", "GL_EXT_shader_framebuffer_fetch",
    "GL_EXT_shader_texture_lod", "GL_EXT_shadow_samplers", "GL_EXT_sRGB",
    "GL_EXT_texture_filter_anisotropic", "GL_EXT_texture_rg", "GL_EXT_texture_storage",
    "GL_APPLE_clip_distance", "GL_APPLE_color_buffer_packed_float",
    "GL_APPLE_copy_texture_levels", "GL_APPLE_framebuffer_multisample", "GL_APPLE_rgb_422",
    "GL_APPLE_sync", "GL_APPLE_texture_format_BGRA8888", "GL_APPLE_texture_max_level",
    "GL_APPLE_texture_packed_float", "GL_IMG_read_format", "GL_IMG_texture_compression_pvrtc",
};
// What the device named and this backend does not answer, and so does not
// name: a name in the list is a promise that its entry points are there and
// do what it says, and an engine that believes one that is not kept fills its
// table with nulls or picks a format it cannot draw. Why each is left out is
// in docs/graphics.md ("The extension lists").
constexpr const char* kNotAnswered[] = {
    "GL_EXT_texture_lod_bias",
    "GL_APPLE_copy_texture_levels",
    "GL_OES_fbo_render_mipmap",
    "GL_EXT_color_buffer_half_float",
    "GL_EXT_pvrtc_sRGB",
    "GL_EXT_separate_shader_objects",
    "GL_APPLE_clip_distance",
    "GL_APPLE_color_buffer_packed_float",
    "GL_APPLE_rgb_422",
    "GL_APPLE_texture_packed_float",
};

// One of the lists as a string: the names this backend answers, each followed
// by a space, the last one too -- see the note on the lists in metalGlEnable.
template <size_t N, typename Answered>
static std::string answeredExtensions(const char* const (&device)[N], Answered answered) {
    std::string out;
    for (const char* name : device) {
        if (!answered(name)) continue;
        out += name;
        out += ' ';
    }
    return out;
}

// See below the GLKView stand-in; GLKit's own views become one from here on.
void standInForGLKitsOwnViews();
void watchForAChosenScale();

bool metalGlEnable(std::string* err) {
    State& s = S();
    if (s.active) return true;
    // The device, the queue and the semaphore belong to the process and
    // metalGlReset leaves them standing, so a second Metal session takes the
    // ones already made. A fresh semaphore in particular would be wrong: it
    // starts at kFramesInFlight whatever the last session left in flight, and
    // that count is the only thing keeping the GPU a frame or two behind.
    if (!s.device) {
        s.device = MTLCreateSystemDefaultDevice();
        if (!s.device) {
            if (err) *err = "no Metal device";
            return false;
        }
        [s.device retain];
        s.queue = [[s.device newCommandQueue] retain];
        s.inflight = dispatch_semaphore_create(kFramesInFlight);
        s.swizzle = textureSwizzleWorks(s.device);
        s.reads_attachment = readsItsColourAttachment(s.device);
        // What the GPU makes, and what a guest is told it may have, which is
        // the less of that and the 4096 an iPhone of the era said: see
        // maxTextureSize.
        const GLsizei gpu = [s.device supportsFamily:MTLGPUFamilyApple3] ||
                                    [s.device supportsFamily:MTLGPUFamilyMac2]
                                ? 16384
                                : 8192;
        s.max_texture_size = std::min<GLsizei>(gpu, kEraMaxTextureSize);
        NSLog(@"ios32: metal: %@ -- apple2 %d apple3 %d apple7 %d mac2 %d; "
              @"textures up to %d of the GPU's %d; texture swizzle %s",
              [s.device name], (int)[s.device supportsFamily:MTLGPUFamilyApple2],
              (int)[s.device supportsFamily:MTLGPUFamilyApple3],
              (int)[s.device supportsFamily:MTLGPUFamilyApple7],
              (int)[s.device supportsFamily:MTLGPUFamilyMac2],
              static_cast<int>(s.max_texture_size), static_cast<int>(gpu),
              s.swizzle ? "yes" : "no, luminance and alpha are widened");
        if (!s.reads_attachment)
            NSLog(@"ios32: metal: the GPU does not read its colour attachment; "
                  @"GL_EXT_shader_framebuffer_fetch is not named");
    }
    s.version_string = "OpenGL ES 2.0 ios32/Metal";
    s.vendor_string = "ios32";
    s.renderer_string = std::string("ios32 Metal (") + [[s.device name] UTF8String] + ")";
    // PVRTC is named because it is implemented -- see
    // ios32_glCompressedTexImage2D, which takes all four of its formats.
    //
    // Not naming it is not a small omission. Unity asks for this string, and an
    // engine that does not find the extension does not fail: it decompresses
    // every PVRTC texture *itself*, in the guest, which under an interpreter is
    // the whole of the machine. An engine that does says so out loud --
    // "compression format is not supported on the platform, decompressing
    // PVRTC" -- and a guest of it then spent 82% of every instruction it ran in
    // one software bilinear resampler, at one frame a second with no GL call at
    // all between frames.
    //
    // IOS32_NOPVRTC withholds the name, which is the oracle for this whole
    // path: an engine that does not find the extension decompresses every
    // PVRTC texture itself and uploads the result as RGBA, so the same run
    // says what the picture is when nothing here has touched the pixels. It is
    // the only way to ask whether a compressed texture came out right, because
    // there is no reading one back.
    //
    // The three storage formats every iOS device named are named too, because
    // glRenderbufferStorage takes them all -- any colour format is the one
    // colour format here, and depth 24 and depth-stencil are kDepthStencilFormat.
    // An engine that reads the list to decide what it may render into does
    // not render into what is missing: one engine's driver takes RGBA8 for
    // unrenderable without GL_OES_rgb8_rgba8, answers a null render target for
    // its RGBA8 texture, pushes it, and its next clear faults.
    //
    // GL_OES_depth_texture is the same question asked of a texture. The same
    // driver makes the depth target of its post effects -- a DEPTH_COMPONENT
    // texture of unsigned shorts -- only when the list names the extension;
    // without it the texture is null, the render target over it is never made,
    // and a later frame reads through it. Named because both of its halves are
    // answered: glTexImage2D makes one and a framebuffer takes it as its depth
    // (see ios32_glTexImage2D), and a plain sampler2D reads it back as a
    // luminance (see depthAsLuminance). An ES 1.1 context's list leaves it
    // out, as the device's did; see kDeviceES1Extensions.
    //
    // And a space after the last name, as the device's string has: the same
    // engine registers a name only when the space after it arrives, so
    // whatever came last was never seen at all.
    //
    // GL_EXT_discard_framebuffer, which an SGX listed from iOS 4 on.
    // PowerVR's SDK asserts that the name is there when it fills its table of
    // extension entry points, and an engine on it gave up its renderer's
    // set-up at the assertion and read a viewport it had never made. The call
    // is a hint and keeping what it names is one way to honour it; see
    // ios32_glDiscardFramebufferEXT. Engines choose a path by this name --
    // one that finds it discards at the end of every frame -- so
    // IOS32_DISCARD_EXT=0 leaves it out, for telling whether a picture that
    // changed changed because of it.
    const char* discard_ext = getenv("IOS32_DISCARD_EXT");
    const bool names_discard = !(discard_ext && discard_ext[0] == '0' && !discard_ext[1]);
    // GL_APPLE_framebuffer_multisample, which every device listed from iOS 4
    // on, for an ES 1.1 context and an ES 2.0 one alike. Both of its entry
    // points are answered -- the storage is one sample in the drawable's
    // format and the resolve is a copy, a blit into the drawable's
    // framebuffer and a draw into one whose colour is a texture of the
    // guest's; see ios32_glRenderbufferStorageMultisampleAPPLE and
    // ios32_glResolveMultisampleFramebufferAPPLE -- and GL_MAX_SAMPLES_APPLE
    // is answered 1, but the name was not in the list. An engine does not
    // always ask the same question twice: one makes its multisampled
    // framebuffer whenever anti-aliasing is asked for, draws every frame into
    // it, and resolves it into the drawable's only where the list named the
    // extension. Without the name nothing was ever copied, and it presented a
    // drawable nothing had been drawn into: thousands of draws of black. An
    // engine that reads the name first and makes no such framebuffer without
    // it now makes one, of one sample, and resolves it, which is a copy a
    // frame; so IOS32_MULTISAMPLE_EXT=0 leaves the name out, for telling
    // whether a picture that changed changed because of it. The name had to
    // wait for the resolve into a texture: an engine that renders at a size
    // of its own resolves into its own texture, only where the name is
    // listed, and while that resolve was refused the name turned such a
    // guest's picture black.
    const char* multisample_ext = getenv("IOS32_MULTISAMPLE_EXT");
    const bool names_multisample =
        !(multisample_ext && multisample_ext[0] == '0' && !multisample_ext[1]);
    //
    // The lists are the device's, in its order, less what is not answered here
    // (kNotAnswered) and what a switch above or below leaves out -- for an ES
    // 1.1 context and an ES 2.0 one each, as the device gave two
    // (fw.gles.strings.ES1 and .ES2). Until 2026-12 this was a list of its own,
    // ten names in an order of this backend's and one the device never named,
    // GL_OES_texture_npot: an iPhone has only GL_APPLE_texture_2D_limited_npot,
    // and an engine that finds the other takes full mipmapped repeating NPOT
    // textures for granted. The names that list left out and this backend
    // answered all along -- blending, buffers mapped, vertex array objects,
    // stencil wrapping, the debug markers, the read formats, three of the
    // shading language's -- are named now, and so are the ones answered since:
    // GL_EXT_shader_framebuffer_fetch where the GPU reads its attachment (see
    // readsItsColourAttachment), GL_EXT_blend_minmax, GL_EXT_texture_rg,
    // GL_EXT_sRGB and GL_APPLE_texture_max_level. See docs/graphics.md.
    const bool names_pvrtc = !getenv("IOS32_NOPVRTC");
    const bool names_fetch = s.reads_attachment;
    auto answered = [&](const char* name) {
        for (const char* not_here : kNotAnswered)
            if (!strcmp(name, not_here)) return false;
        if (!strcmp(name, "GL_IMG_texture_compression_pvrtc") ||
            !strcmp(name, "GL_EXT_pvrtc_sRGB"))
            return names_pvrtc;
        if (!strcmp(name, "GL_EXT_discard_framebuffer")) return names_discard;
        if (!strcmp(name, "GL_APPLE_framebuffer_multisample")) return names_multisample;
        if (!strcmp(name, "GL_EXT_shader_framebuffer_fetch")) return names_fetch;
        return true;
    };
    s.extensions_string = answeredExtensions(kDeviceES2Extensions, answered);
    s.es1_extensions_string = answeredExtensions(kDeviceES1Extensions, answered);
    s.active = true;
    standInForGLKitsOwnViews();
    watchForAChosenScale();
    NSLog(@"ios32: metal: %s", s.renderer_string.c_str());
    return true;
}

// Whether the guest asked for a picture without alpha; in eagl.mm, beside what
// it asked with.
static bool asksForNoAlpha(CAMetalLayer* layer);

// See metal_gl.h. Kept beside the reset that clears it.
void metalGlSetRetainedBacking(bool on) {
    State& s = S();
    if (s.retain_backing == on) return;
    s.retain_backing = on;
    if (!on) {
        [s.retained release];
        s.retained = nil;
    }
    NSLog(@"ios32: metal: the guest asked for %s backing",
          on ? "retained" : "discarded");
}

// A layer this process has drawn into is not given up while anything could
// still reach it.
//
// Two frameworks keep a reference to a CAMetalLayer that this side cannot see
// the end of. FramePacing holds one per layer in FPCAMetalLayerState and
// retains it from a block on its own queue when a drawable's life ends; UIKit's
// event queue asks a layer's view for -_identifierOfCAContext as it routes a
// touch. Releasing the layer at the end of a session, or when a guest puts a
// second view up, leaves both of those reaching into memory that has been
// handed to somebody else: objc_retain under +[FPCAMetalLayerState
// drawableLifetimeEnd:], and -_identifierOfCAContext arriving at an NSArray
// holding an FPInFlightCommandBuffer, which is what that memory had become.
// Both arrived with a finger on the screen and frames in flight.
//
// So a layer this side stops drawing into is retired rather than released, and
// it used to be retired for the life of the process. That held its pictures
// for good: the frames in its image queue and the drawables behind them,
// IOSurfaces the size of the screen -- the phone's address space log counted
// IOSurface growing by 11 MB at every stop of a guest, and on the simulator
// leaks --trace from one of them ends in a retired layer's CAImageQueue.
// Shrinking the layer, clearing its device and showing it blank frames all left
// the queue's last picture where it was.
//
// Neither framework's reference outlives what it is for, though. A drawable's
// life ends when the GPU is done with the frame, and a touch's when the finger
// lifts. Both had ended long before the next app is started -- which is begun
// from the launcher's own list, by a finger on the launcher -- so that is when
// a retired layer is let go of. One still hanging in a layer tree is kept for
// the next time; and should a reference arrive anyway, the
// -_identifierOfCAContext swizzle answers it rather than raising.
static std::vector<CAMetalLayer*>& retiredLayers() {
    static std::vector<CAMetalLayer*>* retired = new std::vector<CAMetalLayer*>();
    return *retired;
}

static void retireLayer(CAMetalLayer* layer) {
    if (!layer) return;
    for (CAMetalLayer* one : retiredLayers()) {
        // Already retired once, and attached again since -- which took a
        // reference of its own. The list's is the one kept.
        if (one == layer) {
            [layer release];
            return;
        }
    }
    retiredLayers().push_back(layer);  // the retain it already carries is the one kept
}

// What a retired layer shows, taken from it as its session ends -- because a
// layer can outlive the release above. A guest's own view is an instance in
// the guest's window whose -dealloc never runs (see guestDealloc), and it holds
// its layer for as long as it is there: on the simulator, five sessions of the
// same guest with the layers let go of and not emptied left more IOSurface than
// before, not less. A pixel of drawable, no contents and no device is what is
// left for one of those to hold; metalGlAttachLayer puts back all three for a
// layer drawn into again.
static void emptyRetiredLayers() {
    for (CAMetalLayer* layer : retiredLayers()) {
        if (!layer.device) continue;
        layer.contents = nil;
        layer.drawableSize = CGSizeMake(1, 1);
        layer.device = nil;
    }
}

void metalGlLetGoOfRetiredLayers() {
    GlLock gl_lock;
    State& s = S();
    size_t let_go = 0, kept = 0;
    std::vector<CAMetalLayer*> still;
    for (CAMetalLayer* layer : retiredLayers()) {
        // The one being drawn into is not retired, whatever the list says: a
        // guest that went back to an earlier view attached it again.
        if (layer == s.layer || layer.superlayer) {
            still.push_back(layer);
            ++kept;
            continue;
        }
        [layer release];
        ++let_go;
    }
    retiredLayers().swap(still);
    if (let_go || kept) {
        NSLog(@"ios32: metal: let go of %zu layer%s earlier sessions drew into, "
              @"%zu kept for now because %s still in a layer tree",
              let_go, let_go == 1 ? "" : "s", kept, kept == 1 ? "it is" : "they are");
    }
}

void metalGlReset() {
    // A session ending takes apart everything a draw on another thread reads.
    // See GlLock.
    GlLock gl_lock;
    State& s = S();
    // The rate is the guest's, and the guest is going. A frame interval left
    // behind would hold the next app's frames to the last one's cadence.
    ios32SetGuestFrameRate(0);
    s.frame_lost = false;
    // And the retained image, which is the last app's picture.
    [s.retained release];
    s.retained = nil;
    // The between-frames staging buffer and the command buffer that last read
    // it, both of which belong to the session that made them.
    [s.upload_stage release];
    s.upload_stage = nil;
    [s.upload_stage_cmd release];
    s.upload_stage_cmd = nil;
    s.retain_backing = false;
    s.restore_owed = false;
    // Every context the app before made, in one line. A guest's contexts end
    // with its session, and the generation is what tells the per-thread caches
    // that the entries they were pointing at are gone. See GlContext.
    for (auto& [key, c] : g_contexts) releaseDefaultTextures(c);
    g_contexts.clear();
    g_last_context = nullptr;
    // And which surface the session before was drawing into: see
    // g_last_guest_drawable.
    g_contexts_with_a_drawable.clear();
    // And what each guest context had made current: the identities are the
    // last session's and the next one's will be its own. See C().
    g_context_of_guest.clear();
    g_context_gen.fetch_add(1, std::memory_order_relaxed);
    g_gl_session.fetch_add(1, std::memory_order_relaxed);
    // Called at the start of every session whichever renderer it chose, which
    // makes it the one place the bookkeeping both backends keep can be thrown
    // away. A session that never turned Metal on still leaves texture names
    // here, and the next one's names start again from where the driver decides
    // -- so a name held over would answer for whatever comes to be called that.
    //
    // And each kind of name starts again from 1, as a new sharegroup's do on
    // a device; see texture_names. Every table those names key is emptied in
    // this function, and the per-thread caches are told by the generation
    // above, so a name from the session before reaches nothing here.
    s.texture_names.clear();
    s.buffer_names.clear();
    s.framebuffer_names.clear();
    s.renderbuffer_names.clear();
    s.vertex_array_names.clear();
    s.query_names.clear();
    s.labels.clear();
    s.next_program = 1;
    if (!s.active) {
        for (auto& [name, t] : s.textures) { dropDepthView(t); [t.tex release]; [t.smp release]; }
        s.textures.clear();
        return;
    }
    // The frame the app was in the middle of, first, because everything it was
    // drawing with is released below. Nothing says a session ends between two
    // presents: it ends when the person presses back, and a frame is open from
    // whichever draw or clear first reached ensureEncoder -- an offscreen pass
    // included -- until the guest's next presentRenderbuffer, which for a guest
    // that stopped is never. What is left is a drawable, a command buffer and
    // a count taken from the semaphore, none of which this side gives back
    // anywhere but metalGlPresent. The next app inherits all three: ensureFrame
    // returns the same drawable straight away, so its first frames are encoded
    // into the app before's command buffer and presented to a layer that is off
    // the screen; and after kFramesInFlight sessions ended this way there is
    // nothing left to take, so ensureFrame's DISPATCH_TIME_FOREVER wait is the
    // last thing the guest's frame ever does.
    //
    // A frame with no drawable is ended the way it always ends, which gives
    // its count back when the GPU has run it. See openOffscreenFrame.
    if (s.frame_offscreen) flushCommands(false);
    endEncoder();
    if (id<MTLCommandBuffer> cmd = takeCommandBuffer(s)) {
        // Committed rather than dropped: what is already encoded in it reads
        // from textures and buffers released a few lines down, and a commit is
        // what makes Metal hold them until the GPU has finished with them.
        noteGpuTimeOf(cmd);
        [cmd commit];
        [cmd release];
    }
    if (s.drawable) {
        [s.drawable release];
        s.drawable = nil;
        // Signalled here because only metalGlPresent arms a handler that would
        // do it, and it clears the drawable in the same breath -- so a drawable
        // still standing means the count is this call's to return.
        dispatch_semaphore_signal(s.inflight);
    }
    // The census of the app that has just stopped, before it is thrown away.
    // A session ends when the person presses back, which is almost never on a
    // window boundary, so the last few hundred frames -- which for a guest that
    // was misbehaving are the interesting ones -- would otherwise be the frames
    // nobody ever sees counted.
    reportFrameCensus("session end");
    s.census_window = FrameProfile();
    s.census_session = FrameProfile();
    for (int i = 0; i < kLostCount; ++i) s.lost[i] = 0;
    s.frame_issued = s.frame_drawn = s.frame_void = 0;
    s.frame_passes = s.frame_clears = s.frame_quad_clears = 0;
    s.frame_flushes = s.frame_no_drawable = 0;
    s.frame_tex_direct = s.frame_tex_blit = s.frame_tex_racy = 0;
    s.frame_tex_renamed = 0;
    s.frame_restores = s.frame_restores_skipped = 0;
    s.frame_draws = 0;
    s.frame_flats = 0;
    // The device, the queue and the semaphore are the process's; everything
    // else belongs to the app that made it, and goes here.
    for (auto& [name, t] : s.textures) { dropDepthView(t); [t.tex release]; [t.smp release]; }
    for (auto& [name, b] : s.buffers) [b.buf release];
    for (auto& [name, r] : s.renderbuffers) [r.tex release];
    for (auto& [name, f] : s.framebuffers) {
        [f.implicit_depth release];
        [f.implicit_color release];
    }
    for (auto& [name, p] : s.programs) { [p.vfn release]; [p.ffn release]; }
    // A pass that is still writing its counts holds the buffer they go into.
    for (auto& [name, q] : s.queries)
        for (const State::Query::Count& c : q.counts) [c.buffer release];
    s.queries.clear();
    [s.query_counts release];
    s.query_counts = nil;
    s.query_counts_used = 0;
    s.enc_counts = nil;
    // The names of the fences go on climbing: one kept from the session before
    // is nobody's in the next.
    s.syncs.clear();
    s.textures.clear();
    s.buffers.clear();
    s.renderbuffers.clear();
    s.framebuffers.clear();
    s.programs.clear();
    s.shaders.clear();
    for (auto& [key, pipe] : s.pipelines) [pipe release];
    for (auto& [key, ds] : s.depth_states) [ds release];
    s.pipelines.clear();
    s.depth_states.clear();
    retireLayer(s.layer);
    s.layer = nil;
    for (auto& [layer, kept] : s.kept_layers) {
        retireLayer(layer);
        [kept.depth release];
    }
    s.kept_layers.clear();
    emptyRetiredLayers();
    [s.depth release];
    s.depth = nil;

    // And the state machine itself, because GL's defaults are what an app that
    // sets only what it cares about is entitled to find. A vertex array left
    // enabled by the app before, still pointing into a buffer that has just
    // been released, is drawn from on the new app's very first frame -- which
    // is a scene smeared down the screen rather than a blank one, and says
    // nothing about where it came from.
    //
    // Most of it is already gone: the bindings, the pipeline state, the
    // viewport and the scissor live in GlContext now, and g_contexts.clear()
    // above took every one of them with it. A context made after this one is
    // default-constructed, and GlContext's defaults are GL's. What is left
    // here is the part that really is the sharegroup's.
    s.vertex_arrays.clear();
    s.error = GL_NO_ERROR;
    s.stats = MetalGlStats{};
    s.said.clear();
    s.fb_w = s.fb_h = 0;
    s.storage = CGSizeZero;
    s.storage_scale = 0;
    s.rt_color = s.rt_depth = nil;
    s.rt_w = s.rt_h = 0;
    s.rt_fmt = State().rt_fmt;
    s.rt_default = true;
    s.rt_top_down = true;
    s.drawable_touched = false;

    // And the backend stands down, because being enabled is a property of one
    // session and not of the process. Left true, metalGlEnable's "already
    // active" early return became the answer for a session that never asked
    // for Metal: bindClasses goes on handing the guest CAMetalLayer and
    // Ios32MetalContext, and every FORWARD_IF_GL still stops here -- so
    // choosing OpenGL ES in the launcher did nothing at all once any Metal
    // session had run.
    s.active = false;
}

static char kScaleChosen;

// The number is kept, and not read off the layer when it is wanted: a layer is
// held at the scale its storage was given until it is given storage again (see
// ensureFrame), and a guest may choose another in between. One makes its surface
// at 1 as its view is made, sets the view's scale to 2, and makes the surface
// anew at its first -layoutSubviews, 960x640 on its device. The holding wrote the
// 1 over the 2, so the surface came out 480x320 again, with a 960x640 viewport in
// it: a quarter of the picture at twice its size.
void metalGlNoteScaleChosen(void* layer, double scale) {
    if (!layer) return;
    objc_setAssociatedObject((id)layer, &kScaleChosen, scale > 0 ? @(scale) : nil, OBJC_ASSOCIATION_RETAIN);
}

static CGFloat scaleChosenFor(CALayer* layer) {
    return [objc_getAssociatedObject(layer, &kScaleChosen) doubleValue];
}

// A view given its default scale by the backend, which is no choice of the guest's.
static thread_local int t_gives_scale = 0;

static void giveTheViewItsScale(UIView* view, CGFloat scale) {
    ++t_gives_scale;
    view.contentScaleFactor = scale;
    --t_gives_scale;
}

// A view whose class has a -drawRect: of its own, to which UIKit gives the
// screen's scale whatever its layer is. GLKit's own is none.
static bool drawsItself(UIView* view) {
    const SEL draw = @selector(drawRect:);
    Class const base = [view isKindOfClass:[GLKView class]] ? [GLKView class] : [UIView class];
    return class_getMethodImplementation(object_getClass(view), draw) != class_getMethodImplementation(base, draw);
}

// The guest chooses its view's scale at UIView's own setter, whichever way it comes there:
// a message; the key, which an app that also ran on iPhone OS 3 has -setValue:forKey: set
// instead of a property that system did not have; an invocation. UIKit sends the setter
// itself too: 0 as a view is made, and the screen's scale as one that draws itself goes into
// a window. That is known by where it is called from, and is no choice. It ends one: on an
// iPhone 5 such a view that was set to 1 first is at 2 in its window, each time it goes into
// one, where a view without a -drawRect: keeps its 1 (fw.gl.scale.* in tools/devprobe).
void watchForAChosenScale() {
    static dispatch_once_t installed;
    dispatch_once(&installed, ^{
        SEL const set = @selector(setContentScaleFactor:);
        Method const m = class_getInstanceMethod([UIView class], set);
        if (!m) return;
        IMP const uikits = method_getImplementation(m);
        Dl_info uikit = {};
        dladdr(reinterpret_cast<const void*>(uikits), &uikit);
        const void* const its_image = uikit.dli_fbase;
        method_setImplementation(m, imp_implementationWithBlock(^(UIView* self, CGFloat scale) {
            const void* const from = __builtin_return_address(0);
            if (scale > 0 && t_gives_scale == 0 && [self.layer isKindOfClass:[CAMetalLayer class]]) {
                Dl_info caller = {};
                const bool uikit_sends = dladdr(from, &caller) && caller.dli_fbase == its_image;
                if (!uikit_sends)
                    metalGlNoteScaleChosen(self.layer, scale);
                else if (drawsItself(self))
                    metalGlNoteScaleChosen(self.layer, 0);
            }
            ((void (*)(id, SEL, CGFloat))uikits)(self, set, scale);
        }));
    });
}

// A guest's GL layer is a CAEAGLLayer in everything but name, and a CAEAGLLayer
// is drawn at a scale of 1 until the guest says otherwise: the documented
// default for an OpenGL ES view, on every retina device there ever was, is
// that its drawable is its size in points. An app that wanted more set
// -contentScaleFactor: itself, and the ones that did not sized their viewport
// from their bounds. A CAMetalLayer view comes up at the screen's scale
// instead -- 3 here -- so a guest that never sets one got a 3072-pixel
// drawable, set a 1024-pixel viewport from its bounds, and drew its whole game
// into the corner of the picture. Only for a guest's own view, and not GLKView,
// whose own default is the screen's.
//
// With one exception, which is UIKit's own and as old as the scale: a view
// whose class has a -drawRect: of its own was given the screen's scale,
// whatever its layer, and still is. A GL view that inherits one from a base
// class of the guest's came up at 2 on a phone of its day, and a guest can
// multiply the viewport by -[UIScreen scale] without ever setting the
// view's. That view gets the scale the guest is told its screen has -- not
// this display's -- and only in a guest built since there was a scale to
// give; see eaglDefaultScale.
static CGFloat eaglDefaultScaleOf(UIView* view) {
    return drawsItself(view) ? guestDrawRectViewScale() : 1.0f;
}

float metalGlViewEAGLDefaultScale(void* view_ptr) {
    if (!S().active || !view_ptr) return 0.0f;
    id v = (id)view_ptr;
    if (![v isKindOfClass:[UIView class]] || [v isKindOfClass:[GLKView class]]) return 0.0f;
    CALayer* layer = ((UIView*)v).layer;
    if (![layer isKindOfClass:[CAMetalLayer class]] || layer.delegate != v) return 0.0f;
    const CGFloat chosen = scaleChosenFor(layer);
    return static_cast<float>(chosen > 0 ? chosen : eaglDefaultScaleOf((UIView*)v));
}

static void giveTheLayerItsScale(CAMetalLayer* layer) {
    if (const CGFloat chosen = scaleChosenFor(layer); chosen > 0) {
        if (layer.contentsScale != chosen) layer.contentsScale = chosen;
        return;
    }
    id delegate = layer.delegate;
    if (![delegate isKindOfClass:[UIView class]] || [delegate isKindOfClass:[GLKView class]])
        return;
    UIView* view = (UIView*)delegate;
    const CGFloat scale = eaglDefaultScaleOf(view);
    if (view.contentScaleFactor == scale && layer.contentsScale == scale) return;
    static int said = 0;
    if (said++ < 4) {
        NSLog(@"ios32: metal: %s never chose a scale; drawn at %g, %s, rather than the "
              @"screen's %.0f",
              object_getClassName(view), scale,
              scale == 1.0 ? "as a CAEAGLLayer was"
                           : "the guest screen's, as a view with a -drawRect: of its own was",
              view.contentScaleFactor);
    }
    // The layer now, for the size computed below; the view on the main
    // thread, because a view whose contentScaleFactor was never set is given
    // the screen's again when it moves to a window.
    layer.contentsScale = scale;
    if ([NSThread isMainThread]) {
        giveTheViewItsScale(view, scale);
    } else {
        [view retain];
        dispatch_async(dispatch_get_main_queue(), ^{
            giveTheViewItsScale(view, scale);
            [view release];
        });
    }
}

bool metalGlAttachLayer(void* layer_ptr, std::string* err) {
    State& s = S();
    if (!s.active) {
        if (err) *err = "Metal was never enabled";
        return false;
    }
    CAMetalLayer* layer = (CAMetalLayer*)layer_ptr;
    if (![layer isKindOfClass:[CAMetalLayer class]]) {
        if (err) *err = "the guest's drawable is not a CAMetalLayer";
        return false;
    }
    giveTheLayerItsScale(layer);
    if (s.layer != layer) {
        // A layer some renderbuffer still stands for is another GL view's, not
        // an old one: a guest may give a second view storage from a context of
        // its own, and then go on drawing the game into the first. It is kept,
        // with what it was given, for the draws that come back to it. One no
        // renderbuffer names is retired, as before.
        bool named = false;
        for (const auto& [name, r] : s.renderbuffers)
            if (r.drawable && r.layer == (const void*)s.layer) named = true;
        if (s.layer && named) {
            State::KeptLayer& k = s.kept_layers[s.layer];
            [k.depth release];
            k = State::KeptLayer{s.storage, s.storage_scale, s.fb_w, s.fb_h, s.depth};
            s.depth = nil;
        } else {
            retireLayer(s.layer);
        }
        auto again = s.kept_layers.find(layer);
        if (again != s.kept_layers.end()) {
            // Its own retain moves back to s.layer; what it was given is
            // recomputed below, as for any layer.
            [s.depth release];
            s.depth = again->second.depth;
            s.kept_layers.erase(again);
            s.layer = layer;
        } else {
            s.layer = [layer retain];
        }
    }
    // Assigned only where the value would change. Writing a CALayer property
    // marks the layer dirty even when the value is identical, and this runs
    // from inside the guest's -layoutSubviews.
    if (s.layer.device != s.device) s.layer.device = s.device;
    if (s.layer.pixelFormat != MTLPixelFormatBGRA8Unorm)
        s.layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
    // A picture without alpha hides what is behind it, whatever its layer says
    // of itself: on an iPhone 5 a cleared RGB565 one is its own colour over a
    // white window, and an RGBA8 one is white (fw.gles.ground). The one drawn
    // into here has an alpha all the same, which a guest that asked for none
    // leaves at anything.
    if (asksForNoAlpha(s.layer) && !s.layer.opaque) s.layer.opaque = YES;
    // glReadPixels and the frame dumper read the drawable back.
    if (s.layer.framebufferOnly) s.layer.framebufferOnly = NO;

    // The drawable is sized in pixels and the layer's bounds are in points, and
    // the two differ by the screen scale on every device made since 2010.
    //
    // Recomputed on every call rather than only the first, because that is what
    // -renderbufferStorage:fromDrawable: means: give the renderbuffer the
    // layer's current size. The guest asks for the result immediately afterwards
    // with glGetRenderbufferParameteriv and rebuilds its projection from it, so
    // following the layer here is what keeps the two agreeing -- and is why no
    // contentsGravity is needed to hold the aspect ratio.
    CGSize b = s.layer.bounds.size;
    CGFloat scale = s.layer.contentsScale > 0 ? s.layer.contentsScale : 1;
    //
    // In whole pixels, the nearest; see wholePixels.
    CGSize want = wholePixels(b, scale);
    if (b.width > 0 && b.height > 0 && !CGSizeEqualToSize(s.layer.drawableSize, want))
        s.layer.drawableSize = want;
    s.storage = s.layer.drawableSize;
    s.storage_scale = scale;
    const int w = (int)lround(s.layer.drawableSize.width);
    const int h = (int)lround(s.layer.drawableSize.height);
    if (w != s.fb_w || h != s.fb_h) {
        s.fb_w = w;
        s.fb_h = h;
        // The layer and where it hangs, because "the guest is drawing" and
        // "the guest is on the screen" are two questions and only the second
        // one is what a person sees. A layer with no superlayer is a frame
        // being painted into something nobody is looking at.
        NSLog(@"ios32: metal: drawable %dx%d, layer bounds %.0fx%.0f @%.0fx "
              @"(layer %p, super %p, delegate %s, hidden %d, opacity %.2f)",
              s.fb_w, s.fb_h, b.width, b.height, scale, (void*)s.layer,
              (void*)s.layer.superlayer, object_getClassName(s.layer.delegate),
              (int)s.layer.hidden, s.layer.opacity);
        // And whether anything is looking at it. A view with no window, or a
        // window behind the one on screen, draws every frame it is asked for
        // and shows none of them -- which from outside is a frozen picture
        // over a frame counter that keeps climbing.
        if (UIView* v = [s.layer.delegate isKindOfClass:[UIView class]]
                            ? (UIView*)s.layer.delegate : nil) {
            UIWindow* w = v.window;
            NSLog(@"ios32: metal:   the view is %s, in window %p (%s, hidden %d, "
                  @"level %.0f, screen %p, frame %@)",
                  v.superview ? "in a hierarchy" : "loose", (void*)w,
                  w ? object_getClassName(w) : "none", (int)w.hidden,
                  (double)w.windowLevel, (void*)w.screen,
                  NSStringFromCGRect(w.frame));
        }
    }
    // The renderbuffer this storage went to stands for the screen from here on.
    // It is the one thing that tells a framebuffer built for the drawable from
    // one built for a texture, and the guest says which by having it bound.
    if (C().bound_rbo) {
        Rbo& r = s.renderbuffers[C().bound_rbo];
        r.drawable = true;
        r.layer = (const void*)s.layer;
    }
    resolveTarget();
    return true;
}

// The bound renderbuffer stops standing for a layer's drawable.
//
// What the layer was given stays: the guest that does this gives the storage
// back a moment later, to the same layer at its new size, and a layer shows
// its last frame until then on a device too. A layer no renderbuffer names
// any more is retired by the next attach of another one, as before.
void metalGlDetachDrawable() {
    State& s = S();
    if (!s.active || !C().bound_rbo) return;
    auto it = s.renderbuffers.find(C().bound_rbo);
    if (it == s.renderbuffers.end() || !it->second.drawable) return;
    // A pass open on the drawable through this renderbuffer ends here; what it
    // drew is the frame's.
    endEncoder();
    it->second.drawable = false;
    it->second.layer = nullptr;
    resolveTarget();
}

bool metalGlActive() { return S().active; }

const void* metalGlCurrentContext() {
    GlLock gl_lock;
    return currentContextOf(guestKey());
}

int metalGlContextAPI() {
    GlLock gl_lock;
    return contextAPI();
}

unsigned metalGlProgramInUse() {
    GlLock gl_lock;
    return C().program;
}

uint64_t metalGlSession() { return g_gl_session.load(std::memory_order_relaxed); }

// Whether the texture bound to the active unit has an image. Answered from the
// bookkeeping both backends keep rather than from the Metal texture, because
// the caller -- the ES 1.1 shim -- needs the same answer whichever one is
// running. See noteBindTexture and the comment above it.
bool metalGlUnitTextureHasImage(int unit) {
    if (unit < 0 || unit >= 16) return false;
    // The default texture when the unit's binding is zero, which has an image
    // as soon as the guest gives it one.
    const Tex* t = unitTexture(C(), unit, false);
    return t && t->has_image;
}

unsigned metalGlUnitTextureBaseFormat(int unit) {
    if (unit < 0 || unit >= 16) return GL_RGBA;
    const Tex* t = unitTexture(C(), unit, false);
    return t && t->has_image ? t->env_base : GL_RGBA;
}

bool metalGlTextureFromPixelBuffer(uint32_t name, void* pixel_buffer) {
    State& s = S();
    if (!s.active || !s.device || !name || !pixel_buffer) return false;
    auto pb = static_cast<CVPixelBufferRef>(pixel_buffer);
    if (CVPixelBufferIsPlanar(pb)) return false;
    MTLPixelFormat fmt;
    switch (CVPixelBufferGetPixelFormatType(pb)) {
        case kCVPixelFormatType_32BGRA: fmt = MTLPixelFormatBGRA8Unorm; break;
        case kCVPixelFormatType_32RGBA: fmt = MTLPixelFormatRGBA8Unorm; break;
        default: return false;
    }
    IOSurfaceRef surface = CVPixelBufferGetIOSurface(pb);
    if (!surface) return false;
    auto it = s.textures.find(name);
    if (it == s.textures.end()) return false;
    const int w = static_cast<int>(CVPixelBufferGetWidth(pb));
    const int h = static_cast<int>(CVPixelBufferGetHeight(pb));
    LocalPool pool;
    MTLTextureDescriptor* d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt
                                                                                 width:w
                                                                                height:h
                                                                             mipmapped:NO];
    d.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
    d.storageMode = MTLStorageModeShared;
    id<MTLTexture> view = [s.device newTextureWithDescriptor:d iosurface:surface plane:0];
    if (!view) return false;
    Tex& t = it->second;
    dropDepthView(t);
    t.depth = false;
    [t.tex release];
    t.tex = view;  // owned: newTextureWithDescriptor: hands over a reference
    t.w = w;
    t.h = h;
    t.fmt = fmt;
    t.base = GL_RGBA;
    t.env_base = GL_RGBA;
    t.max_level = 0;
    t.kept.clear();
    t.has_image = true;
    t.bound = true;
    t.smp_dirty = true;
    t.sampled_frame = 0;
    t.external = true;
    once("a CoreVideo texture cache's texture is a view of its pixel buffer");
    return true;
}

void metalGlCommitDrawn() {
    if (!S().active) return;
    flushCommands(false);
}

void metalGlDrawableSize(int* w, int* h) {
    if (w) *w = S().fb_w;
    if (h) *h = S().fb_h;
}

MetalGlStats metalGlStats() {
    MetalGlStats stats = S().stats;
    stats.live_command_buffers = g_live_command_buffers.load(std::memory_order_relaxed);
    stats.live_drawables = g_live_drawables.load(std::memory_order_relaxed);
    return stats;
}

void metalGlNoteDrawOrigin(uint32_t guest_lr) { S().draw_origin = guest_lr; }

void metalGlNoteClientExtent(MetalGlClientExtent fn, const void* ctx) {
    S().client_extent = fn;
    S().client_extent_ctx = ctx;
}

// A guest whose drawing view was turned to its window's shape, drawing as if
// it had not been.
//
// UIKit only ever turned a controller's view. An app whose GL view sat straight
// in its window kept a portrait surface on the device and, if it wanted its
// picture the long way across, drew it turned: one asks for a 768x1024 surface
// and turns its camera a quarter, and another sets glViewport 0 0 768 1024
// whatever it is given. GuestChrome turns such a view to the window like any
// other, because most apps of the kind follow the shape of their surface, and
// notes the shape it had. This is the other half: a guest that goes on drawing
// portrait into the turned surface, frame after frame, has its view given its
// old shape back and the quarter turn it sat at relative to the turned
// interface, and the drawable follows. Three ways a guest says so: a viewport
// that is the drawable's transpose, a drawable whose storage was never given
// again and is the transpose of its layer, and fixed-function draws whose
// projection sees the picture face-on and swaps the axes.
void metalGlNoteFixedFunctionMvp(const float* m) {
    State& s = S();
    if (!s.rt_default || !m) return;
    // Face-on only: the divisor takes nothing from x or y, so the plane the
    // guest draws on is laid on the screen without a slant. A flat projection
    // is face-on, and so is a perspective looking straight down its z axis --
    // cocos2d 0.99's and 1.x's own, gluPerspective with gluLookAt from above
    // the middle of the surface, under the quarter turn its director puts on
    // the modelview for a landscape device. A 3D camera looking along any
    // other direction mixes x or y into w and is never read as a turn. Of the
    // face-on ones, one whose x lands on the screen's y and y on its x.
    if (fabsf(m[3]) > 1e-4f || fabsf(m[7]) > 1e-4f) return;
    const float eps = 1e-5f;
    if (fabsf(m[0]) < eps && fabsf(m[5]) < eps && fabsf(m[1]) > eps && fabsf(m[4]) > eps)
        ++s.ff_turned;
    else if (fabsf(m[1]) < eps && fabsf(m[4]) < eps && fabsf(m[0]) > eps && fabsf(m[5]) > eps)
        ++s.ff_flat;
}

// The other half of applyViewportAndScissor's answer to a viewport sized for
// the surface before the turn: the projection made from the same surface,
// which the ES 1.1 shim exchanges. See metal_gl.h.
bool metalGlTurnedBackFrom(int* w, int* h, float* scale) {
    State& s = S();
    if (!s.active || !s.rt_default || s.turned_w <= 0 || s.turned_w == s.turned_h)
        return false;
    if (w) *w = s.turned_w;
    if (h) *h = s.turned_h;
    if (scale) *scale = s.storage_scale > 0 ? (float)s.storage_scale : 1.0f;
    return true;
}

// What the launcher or the bridge noted of the shape the layer's view had
// before its turn; nil where there was none, or the view was given it back.
static NSValue* owedItsShape(CAMetalLayer* layer) {
    return [layer valueForKey:@"ios32TurnedFrom"] ?: [layer valueForKey:@"ios32EraTurnedFrom"];
}

// The give-back itself, on the main thread, for the present that has seen
// enough and for the look the main queue takes by itself: one place, so that
// the two cannot come to differ. A layer whose note is gone has been given
// its shape back already, or was never owed it, and nothing is done; true
// where the view was given it.
static bool giveAViewItsShapeBack(CAMetalLayer* layer) {
    UIView* v = [layer.delegate isKindOfClass:[UIView class]] ? (UIView*)layer.delegate : nil;
    NSValue* from = owedItsShape(layer);
    if (!v || !v.superview || !from) return false;
    const CGSize was = from.CGSizeValue;
    [layer setValue:nil forKey:@"ios32TurnedFrom"];
    [layer setValue:nil forKey:@"ios32EraTurnedFrom"];
    // Which landscape the guest draws for: its own word first, then the
    // scene's -- hostInterfaceOrientation's order. A cocos2d director
    // can say LandscapeLeft on a host turned to the LandscapeRight the
    // guest's menus accept, and turned the scene's way its picture came
    // up upside down.
    const BOOL left = ios32::hostInterfaceOrientation() ==
                      (int)UIInterfaceOrientationLandscapeLeft;
    const CGRect around = v.superview.bounds;
    v.transform = CGAffineTransformIdentity;
    v.bounds = CGRectMake(0, 0, was.width, was.height);
    v.transform = CGAffineTransformMakeRotation(left ? M_PI_2 : -M_PI_2);
    v.center = CGPointMake(CGRectGetMidX(around), CGRectGetMidY(around));
    // A turn of this side's, which the device never made: the guest's
    // -frame is answered as the view was before it. See the bridge.
    [layer setValue:@YES forKey:@"ios32TurnedByLauncher"];
    ios32::aViewHasATurnOfOurs(v, left ? 1 : -1);
    S().restorage_owed.store(true);
    NSLog(@"ios32: metal: %s draws portrait into the surface turned to its "
          @"window; given its %.0fx%.0f back, a quarter turn round",
          object_getClassName(v), was.width, was.height);
    return true;
}

// The same for the present that has seen enough. A view the guest has taken out
// of its window by then has nothing to be turned in, and its note stays: it is
// looked at again from the next present on, for when it is put back. A game
// presents one frame, goes to its map and comes back to play in that view.
static void undoTheTurn(CAMetalLayer* layer) {
    if (giveAViewItsShapeBack(layer) || !owedItsShape(layer)) return;
    ios32::GlLock gl_lock;
    State& now = S();
    if (now.turn_layer != (const void*)layer) return;
    now.turn_undone = false;
    now.turned_w = now.turned_h = 0;
}

// The look the main queue takes by itself, kTurnedStorageWait after the first
// present into a surface that is its layer's note to the pixel. A guest that
// draws only when its picture changes may have presented once and be waiting
// for a touch, and no later present would come to be counted. Everything
// watchTheTurn read is read again here: the note still there, the layer still
// the note's transpose, and the surface still the one given in the note's
// shape -- a guest that answered the resize with new storage has a surface
// that follows its layer, and is left alone. Then the same give-back.
static void lookAgainAtATurnedStorage(CAMetalLayer* layer) {
    S().turn_recheck.store(false);
    UIView* v = [layer.delegate isKindOfClass:[UIView class]] ? (UIView*)layer.delegate : nil;
    NSValue* from = [layer valueForKey:@"ios32TurnedFrom"];
    if (!v || !v.superview || !from) return;
    const CGSize was = from.CGSizeValue;
    const CGSize b = layer.bounds.size;
    const CGSize d = layer.drawableSize;
    const CGFloat sc = layer.contentsScale > 0 ? layer.contentsScale : 1;
    if (fabs(was.width - was.height) < 0.5 || fabs(b.width - was.height) >= 1.0 ||
        fabs(b.height - was.width) >= 1.0 || fabs(d.width - was.width * sc) >= 1.0 ||
        fabs(d.height - was.height * sc) >= 1.0)
        return;
    {
        // The renderer's own record, under its lock: the layer still the one
        // drawn into, and not given back by a present in the meantime. The
        // view is written outside it, since a view's setters can reach a
        // delegate of the guest's.
        ios32::GlLock gl_lock;
        State& now = S();
        if (now.layer != layer || now.turn_layer != (const void*)layer || now.turn_undone)
            return;
        now.turn_undone = true;
        now.turn_frames = 0;
    }
    giveAViewItsShapeBack(layer);
}

static void watchTheTurn() {
    State& s = S();
    const bool ff_turned = s.ff_turned > s.ff_flat;
    s.ff_turned = s.ff_flat = 0;
    if (!s.layer) return;
    if (s.turn_layer != (const void*)s.layer) {
        s.turn_layer = (const void*)s.layer;
        s.turn_frames = 0;
        s.turn_since = 0;
        s.turn_undone = false;
        s.turned_w = s.turned_h = 0;
    }
    if (s.turn_undone) return;
    const int fw = s.fb_w, fh = s.fb_h;
    const CGSize b = s.layer.bounds.size;
    const CGFloat sc = s.layer.contentsScale > 0 ? s.layer.contentsScale : 1;
    const bool viewport_turned = fw != fh && s.drawn_vp_w == fh && s.drawn_vp_h == fw;
    const bool storage_turned = fw != fh && fabs(fw - b.height * sc) < 1.0 &&
                                fabs(fh - b.width * sc) < 1.0;
    // And a guest whose viewport follows its surface but whose picture is drawn
    // turned all the same: one that projects glOrthof 0 768 0 1024 with a
    // quarter turn on it into whatever it is given, and a cocos2d director
    // that builds its perspective from the turned surface and turns its
    // landscape scene a quarter into it each frame.
    const bool projection_turned = fw != fh && ff_turned;
    if (!viewport_turned && !storage_turned && !projection_turned) {
        s.turn_frames = 0;
        s.turn_since = 0;
        return;
    }
    // The surface itself as the evidence: the shape noted on the layer, at
    // the layer's scale, is the surface to the pixel. It was given once in
    // the shape the view had before the turn and has not been made again
    // since, and no frame drawn later says more than that. See
    // aTurnedDrawingIsGivenBack.
    NSValue* from = storage_turned ? [s.layer valueForKey:@"ios32TurnedFrom"] : nil;
    const CGSize noted = from ? from.CGSizeValue : CGSizeZero;
    const bool note_is_the_storage = from && fabs(noted.width * sc - fw) < 1.0 &&
                                     fabs(noted.height * sc - fh) < 1.0;
    const double now = CACurrentMediaTime();
    if (++s.turn_frames == 1) s.turn_since = now;
    // Looked at again from the main queue once the wait is over, whether or
    // not the guest presents again. Asked once at a time.
    if (note_is_the_storage && !s.turn_recheck.exchange(true)) {
        CAMetalLayer* again = [s.layer retain];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                     (int64_t)(ios32::kTurnedStorageWait * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            lookAgainAtATurnedStorage(again);
            [again release];
        });
    }
    // A run of frames rather than one: a guest between a resize and the
    // storage it gives in answer draws a frame or two the old way. Or, where
    // the note is the storage, a time.
    if (!ios32::aTurnedDrawingIsGivenBack(s.turn_frames, now - s.turn_since, viewport_turned,
                                          storage_turned, projection_turned,
                                          note_is_the_storage))
        return;
    s.turn_frames = 0;
    s.turn_since = 0;
    if (!from) from = [s.layer valueForKey:@"ios32TurnedFrom"];
    // A view the bridge turned with its controller, as UIKit did (see
    // tellControllerWhichWayUp), is the landscape the app asked for, and is given
    // its shape back for one thing alone: a viewport that is the upright surface
    // to the pixel. An app drawing so into the turned surface lies on its side
    // whatever the system, so none is made worse by it. One whose controller
    // takes LandscapeRight alone sets its viewport and a quarter-turned
    // projection once, by the 640x960 its surface was made with, before it draws.
    if (!from && viewport_turned) from = [s.layer valueForKey:@"ios32EraTurnedFrom"];
    if (!from) return;
    s.turn_undone = true;
    // What the guest was told its surface was, for a viewport and a
    // projection made from that: see metalGlTurnedBackFrom. Where the note is
    // the storage the surface is the same one after the give-back as before
    // it -- the layer goes back to the shape the storage was given in -- and
    // the guest was told nothing a device would not have told it: there is
    // no size to turn back from, and its whole-surface viewport and the
    // projection it made for that surface are drawn as they are.
    if (!note_is_the_storage) {
        s.turned_w = fw;
        s.turned_h = fh;
    }
    CAMetalLayer* layer = [s.layer retain];
    dispatch_async(dispatch_get_main_queue(), ^{
        undoTheTurn(layer);
        [layer release];
    });
}

void metalGlPresent() {
    State& s = S();
    if (!s.active) return;
    // The present is this side's work from end to end, on whichever thread
    // the guest presents from; what Metal autoreleases inside it -- the
    // drawable's texture, a blit encoder, whatever a commit leaves -- goes
    // with the frame. See LocalPool.
    LocalPool pool;
    // A present of a renderbuffer that is another layer's than the one being
    // drawn into: nothing has been drawn into that one since it was left, and
    // the pending frame belongs to the layer it was drawn for. See
    // followTheBoundDrawable.
    //
    // Unless a clear is owed to it. A draw is what moves the drawable back to
    // a kept layer, and a clear is not a draw: it waits for a pass. A frame
    // that only cleared its own view, after a second view had taken storage,
    // came here with its layer still the kept one and was dropped, clear and
    // all -- and so was every such frame after it. The clear is performed
    // first, which opens the pass on the layer the bound framebuffer draws
    // into, and the frame is then that layer's to present.
    if (keptLayerOf(C().bound_rbo)) {
        if (boundColourRenderbuffer() == C().bound_rbo) performPendingClear();
        if (keptLayerOf(C().bound_rbo)) return;
    }
    watchTheTurn();
    // A frame given up for want of a drawable presents nothing at all.
    //
    // performPendingClear below would otherwise take a *fresh* drawable, clear
    // it and present that -- so a frame whose draws were all dropped comes out
    // as a flash of the guest's clear colour, which is the same fault as the
    // half-frame above by the other route. Keeping the last picture is what an
    // EAGL renderbuffer would have done.
    if (s.frame_lost) {
        s.frame_lost = false;
        s.restore_owed = false;
        // What it drew into the guest's own textures is not lost with it: that
        // went into a frame with no drawable, which is committed here. See
        // openOffscreenFrame.
        if (s.frame_offscreen) flushCommands(false);
        censusFrame(true);
        s.frame_draws = 0;
        s.frame_flats = 0;
        return;
    }
    // A frame that drew nothing still has to clear and present, or the display
    // keeps whatever was there before.
    performPendingClear();
    endEncoder();
    if (!s.drawable || !s.cmd) {
        // The guest presented and there was nothing to present: every draw of
        // this frame was dropped for want of a drawable. stats.presents does not
        // move for it, so without the census the frame leaves no trace at all --
        // and the counters have to be rolled over here as well, or the next
        // frame is credited with this one's draws and the distribution has a
        // double-sized frame in it that never happened.
        //
        // Every draw into the drawable, that is. Those into the guest's own
        // textures went into a frame with no drawable, and the present is
        // where that frame ends. See openOffscreenFrame.
        if (s.frame_offscreen) flushCommands(false);
        censusFrame(true);
        s.frame_draws = 0;
        s.frame_flats = 0;
        s.restore_owed = false;
        return;
    }
    // Said, not fixed, because fixing it means deciding what the display should
    // show instead and that is a change to every app's frame. A drawable comes
    // from a pool of three: presenting one that this frame opened no pass
    // against puts the picture from three presents ago back on the screen,
    // where an EAGL colour renderbuffer would have held the last one. If this
    // line appears while a guest is flickering, that is the cause, and the fix
    // is to keep the last presented image and blit it into each new drawable --
    // which is what kEAGLDrawablePropertyRetainedBacking asks for and what
    // -setDrawableProperties: currently answers with a shrug.
    if (!s.drawable_touched)
        once("a frame presented a drawable it never drew into; the display is "
             "being shown a recycled one");
    // And kept, for the next frame to start from. After every pass and before
    // the present, on the same command buffer, so what is kept is exactly what
    // goes to the display.
    if (s.retain_backing) {
        if (s.restore_owed) {
            // No pass was ever opened against the drawable, so the restore
            // ensureEncoder would have made never happened and what is in it is
            // the recycled picture from three presents ago. It still has to go
            // to the display, so the kept image is put into it here -- and not
            // copied back out again, because nothing drew and the kept image is
            // already what the screen is meant to show.
            blitTexture(s.retained, s.drawable.texture);
        } else {
            blitTexture(s.drawable.texture, ensureRetained(s.drawable.texture));
        }
    }
    s.restore_owed = false;
    // Held for the length of a frame rather than shown the moment it is ready.
    //
    // A bare -presentDrawable: hands the compositor an image with no intended
    // duration: it goes up at the next refresh and stays up until the one
    // after the *next* present, so an uneven frame time becomes an uneven
    // number of refreshes. On a 120 Hz panel that granularity is 8.3 ms; under
    // Low Power Mode the panel is 60 Hz and the same jitter is a whole
    // refresh. -presentDrawable:afterMinimumDuration: is the API for saying
    // how long a frame is meant to last, and a guest that has set a frame
    // interval has said. One that has not gets what it always had.
    //
    // Asked for rather than assumed, because the simulator's Metal does not
    // have it: MTLSimCommandBuffer answers the selector with an exception, so
    // every frame of every guest raised out of presentRenderbuffer: and the
    // screen stayed black. The device's does, and this is the one difference
    // between the two that a black screen and no other symptom would have
    // taken a long time to find. Asked once.
    // Plain present, and never -presentDrawable:afterMinimumDuration:.
    //
    // That call was added to pace a guest's frames on a ProMotion panel, and
    // it works -- but it engages CoreAnimation's FramePacing, which tracks
    // each presented drawable asynchronously on a dispatch queue of its own
    // and, in +[FPCAMetalLayerState drawableLifetimeEnd:...], retains the
    // drawable a whole frame or more after this method has released it. On the
    // device that is a use-after-free the emulator cannot see coming: a crash
    // in objc_retain under that block, on a libdispatch worker, every few plays
    // -- and keeping the *layer* alive did nothing, because what the block
    // retains is the *drawable*, which the pool must be free to recycle and so
    // cannot be held. The simulator never has the selector at all, so it was
    // always on this path; the device is now on it too.
    //
    // What is lost is the pacing hint. A 60 fps guest on a 120 Hz panel may
    // show a frame for one refresh or two unevenly rather than paced to its
    // intended interval -- mild judder against a crash, which is no contest.
    // Out of the shared state before it is committed, not after: everything
    // below this line is diagnostics and bookkeeping, and for as long as that
    // ran with a committed buffer still sitting in State, a GL trap on another
    // guest context could reach flushCommands and commit it a second time.
    // That is an abort inside Metal. See takeCommandBuffer.
    id<MTLCommandBuffer> cmd = takeCommandBuffer(s);
    id<CAMetalDrawable> drawable = s.drawable;
    s.drawable = nil;
    [cmd presentDrawable:drawable];
    dispatch_semaphore_t sem = s.inflight;
    [cmd addCompletedHandler:^(id<MTLCommandBuffer>) { dispatch_semaphore_signal(sem); }];
    noteGpuTimeOf(cmd);
    [cmd commit];
    // IOS32_METAL_DIAG=sync makes the frame finish before the next one is built.
    // Every hazard between the processor writing and the GPU reading disappears
    // with it and nothing else does, so it says in one run whether what is on
    // the screen is a race at all.
    static bool sync = [] {
        const char* v = getenv("IOS32_METAL_DIAG");
        return v && strstr(v, "sync");
    }();
    if (sync) [cmd waitUntilCompleted];
    censusFrame(false);
    s.frame_draws = 0;
    s.frame_flats = 0;
    // IOS32_METAL_DIAG=presentdump=N writes the Nth presented frame to
    // Documents/present.ppm. The frame dumper on the GL side reads whatever is
    // in the drawable when the guest happens to be between draws; this is the
    // image the display is handed, which is the only one that can be compared
    // against a screenshot without an argument about timing. The wait is not
    // optional here -- read before it and the texture is whatever the GPU has
    // got through so far, which is how the first attempt at this produced a
    // half-drawn frame and nearly sent the search after a phantom.
    static long dump_at = [] {
        const char* v = getenv("IOS32_METAL_DIAG");
        const char* p = v ? strstr(v, "presentdump=") : nullptr;
        return p ? atol(p + 12) : 0;
    }();
    if (dump_at && (long)s.stats.presents + 1 == dump_at) {
        [cmd waitUntilCompleted];
        id<MTLTexture> t = drawable.texture;
        int w = (int)t.width, h = (int)t.height;
        std::vector<uint8_t> px((size_t)w * h * 4);
        [t getBytes:px.data()
             bytesPerRow:(size_t)w * 4
              fromRegion:MTLRegionMake2D(0, 0, w, h)
             mipmapLevel:0];
        NSString* path = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory,
                                                             NSUserDomainMask, YES)[0]
                             stringByAppendingPathComponent:@"present.ppm"];
        if (FILE* f = fopen(path.UTF8String, "wb")) {
            fprintf(f, "P6\n%d %d\n255\n", w, h);
            for (int i = 0; i < w * h; ++i) {
                // The drawable stores blue first.
                uint8_t rgb[3] = {px[i * 4 + 2], px[i * 4 + 1], px[i * 4]};
                fwrite(rgb, 1, 3, f);
            }
            fclose(f);
            NSLog(@"ios32: metal: presented frame %ld (%dx%d) written to present.ppm",
                  dump_at, w, h);
        }
    }
    // IOS32_METAL_DIAG=fbprobe[=N] reports what the GPU actually produced,
    // every Nth present, as a picture small enough to read in a log line.
    //
    // presentdump above answers the same question once and in full; this
    // answers it over and over, which is the difference that matters when the
    // question is "when did it stop being right" rather than "what is it".
    //
    // A screenshot is the same evidence and is not a substitute, because it
    // has no present number on it. A guest that has stopped drawing leaves the
    // display holding a frame from minutes ago, and that looks exactly like a
    // frame that came out black -- a trap that can cost a whole investigation
    // into a renderer that is working. Every line here is stamped with the
    // present it belongs to, so a black picture is a black frame and a missing
    // picture is a frame that was never drawn.
    {
        static const long fb_every = [] {
            const char* v = getenv("IOS32_METAL_DIAG");
            const char* q = v ? strstr(v, "fbprobe") : nullptr;
            return !q ? -1 : q[7] == '=' ? atol(q + 8) : 120;
        }();
        if (fb_every > 0 && (long)(s.stats.presents % (uint64_t)fb_every) == 0) {
            [cmd waitUntilCompleted];
            id<MTLTexture> t = drawable.texture;
            const int w = (int)t.width, h = (int)t.height;
            std::vector<uint8_t> px((size_t)w * h * 4);
            [t getBytes:px.data()
                 bytesPerRow:(size_t)w * 4
                  fromRegion:MTLRegionMake2D(0, 0, w, h)
                 mipmapLevel:0];
            long lit = 0;
            double sr = 0, sg = 0, sb = 0;
            for (size_t i = 0; i < (size_t)w * h; ++i) {
                sb += px[i * 4 + 0]; sg += px[i * 4 + 1]; sr += px[i * 4 + 2];
                if (px[i * 4 + 0] > 8 || px[i * 4 + 1] > 8 || px[i * 4 + 2] > 8) ++lit;
            }
            const double n = (double)w * h;
            std::string pic;
            const char* ramp = " .:-=+*#%@";
            for (int r = 0; r < 24; ++r) {
                pic += "\n      ";
                for (int c = 0; c < 32; ++c) {
                    const int x = (int)((c + 0.5) * w / 32), y = (int)((r + 0.5) * h / 24);
                    const uint8_t* q = &px[((size_t)y * w + x) * 4];
                    const int lum = (q[2] * 30 + q[1] * 59 + q[0] * 11) / 100;
                    pic += ramp[std::min(9, lum * 10 / 256)];
                }
            }
            NSLog(@"ios32: metal: FBPROBE present %llu %dx%d lit %.1f%% mean rgb "
                  @"%.0f %.0f %.0f%s",
                  (unsigned long long)s.stats.presents, w, h, 100.0 * lit / n, sr / n,
                  sg / n, sb / n, pic.c_str());
        }
    }
    ++s.frame_seq;
    ++s.stats.presents;
    [cmd release];
    [drawable release];
    s.frame = (s.frame + 1) % kFramesInFlight;
}
