// Part of core/src/metal_gl.mm: programs, a clear that is a draw, textures, and reading the census back out.
// --------------------------------------------------------------- programs

id<MTLLibrary> compileProgram(Prog& p, std::string* err) {
    LocalPool pool;
    // By the translated source, because a guest may link the same pair again
    // and again: one engine relinks about twelve programs a second, and each
    // link was a Metal compile -- seven hundred of them in a minute, on the
    // thread drawing its frames. A GL driver kept its own cache for exactly
    // this. Bounded, and emptied rather than aged when it fills: what a session
    // links over and over refills it at once. Under the renderer's lock like
    // every other piece of S() (see GlLock).
    static std::unordered_map<std::string, id<MTLLibrary>> compiled;
    static id<MTLDevice> compiled_for = nil;
    if (compiled_for != S().device) {
        for (auto& [k, v] : compiled) [v release];
        compiled.clear();
        compiled_for = S().device;
    }
    if (auto it = compiled.find(p.t.msl); it != compiled.end()) return [it->second retain];
    NSError* nserr = nil;
    NSString* src = [NSString stringWithUTF8String:p.t.msl.c_str()];
    MTLCompileOptions* opts = [[[MTLCompileOptions alloc] init] autorelease];
    // The guest's shaders were written for a fixed-function-adjacent pipeline
    // and none of them depend on strict IEEE behaviour; fast maths is what the
    // GL driver would have given them anyway.
    opts.fastMathEnabled = YES;
    id<MTLLibrary> lib = [S().device newLibraryWithSource:src options:opts error:&nserr];
    if (!lib) {
        *err = nserr ? [[nserr localizedDescription] UTF8String] : "unknown Metal compile error";
        return nil;
    }
    if (compiled.size() >= 512) {
        for (auto& [k, v] : compiled) [v release];
        compiled.clear();
    }
    compiled.emplace(p.t.msl, [lib retain]);
    return lib;
}

void linkProgram(Prog& p) {
    p.linked = false;
    p.log.clear();
    auto vs = S().shaders.find(p.vs);
    auto fs = S().shaders.find(p.fs);
    if (vs == S().shaders.end() || fs == S().shaders.end()) {
        p.log = "the program is missing a vertex or fragment shader";
        return;
    }

    // IOS32_GLSL_CORPUS=<dir> keeps the pair, translated or refused; see
    // ios32/glsl_corpus.h.
    glslCorpusRecord(vs->second.src, fs->second.src, p.bound_attribs);
    p.t = glslTranslate(vs->second.src, fs->second.src, p.bound_attribs);
    if (!p.t.ok) {
        p.log = p.t.error;
        NSLog(@"ios32: metal: shader translation failed: %s", p.log.c_str());
        return;
    }
    // A fragment shader that reads a varying the vertex shader never writes is
    // a program OpenGL ES will not link, and this had no varying-matching check
    // at all: it translated the pair, compiled the MSL, and told a guest asking
    // glGetProgramiv(GL_LINK_STATUS) that all was well. What the fragment then
    // sampled was whatever the translated vertex stage happened to leave in
    // that slot of the varying struct.
    //
    // Refused rather than papered over, and the choice is not obvious, so:
    // these apps ran on real ES 2.0 drivers. A program that would not link
    // there never worked on any device, so no shipping app depends on this
    // succeeding -- what an app does depend on is being *told*, because the
    // failure path it wrote is the one it took on the hardware. Making the
    // fragment read a defined value instead would produce a picture GL never
    // produced, on a program GL never ran, and would silence the guest's own
    // error handling to do it. The standing example of what that costs is a
    // white title screen that was an error the guest read and believed: getting
    // the answer right matters more than drawing something.
    //
    // The message is shaped like the driver's, because a guest that logs
    // glGetProgramInfoLog is logging that shape, and so is anybody reading this
    // log beside a device's.
    if (!p.t.unwritten_varyings.empty()) {
        for (const std::string& v : p.t.unwritten_varyings) {
            p.log += "ERROR: Input of fragment shader '" + v +
                     "' not written by vertex shader\n";
        }
        NSLog(@"ios32: metal: program %s", p.log.c_str());
        return;
    }

    std::string err;
    id<MTLLibrary> lib = compileProgram(p, &err);
    if (!lib) {
        p.log = err;
        NSLog(@"ios32: metal: MSL compile failed: %s\n%s", err.c_str(), p.t.msl.c_str());
        return;
    }
    [p.vfn release];
    [p.ffn release];
    p.vfn = [[lib newFunctionWithName:@"ios32_vs"] retain];
    p.ffn = [[lib newFunctionWithName:@"ios32_fs"] retain];
    [lib release];
    if (!p.vfn || !p.ffn) {
        p.log = "the translated program has no entry points";
        return;
    }

    p.inputs.clear();
    for (const GlslAttribute& a : p.t.attributes) {
        // One left without a location is one nothing reads.
        if (a.index < 0) continue;
        const int components = a.components / a.locations;
        for (int at = a.index; at < a.index + a.locations; ++at) {
            auto in = std::find_if(p.inputs.begin(), p.inputs.end(),
                                   [&](const VertexInput& i) { return i.location == at; });
            if (in == p.inputs.end()) p.inputs.push_back({at, components});
            else in->components = std::max(in->components, components);
        }
    }

    p.udata.assign(std::max<uint32_t>(p.t.uniform_size, 16), 0);
    ++p.udata_gen;
    p.ubuf = nil;
    p.ubuf_gen = 0;
    p.has_sampler = false;
    for (const GlslUniform& u : p.t.uniforms) p.has_sampler |= u.is_sampler;
    p.sampler_unit.assign(std::max(p.t.sampler_count, 1), 0);
    p.sampler_slots.clear();
    for (size_t i = 0; i < p.t.uniforms.size(); ++i) {
        const GlslUniform& u = p.t.uniforms[i];
        if (!u.is_sampler) continue;
        for (int e = 0; e < u.array_len; ++e)
            if (u.sampler_elements >> e & 1) p.sampler_slots.push_back({(int)i, u.sampler_index + e});
    }
    // Every element of every active uniform has its location from here, in
    // the order the program lists them and an array's elements one after
    // another: u[0], u[1] and u[2] of a vec4 u[3] are three locations in a
    // row, and the uniform after it is the next. A matrix has one for each
    // of its columns. The device numbered them so, though not every program's
    // uniforms in the order they are declared.
    // Handed out as glGetUniformLocation was asked instead, u[2] asked after
    // u was u's location plus one, and a guest that sets an element by adding
    // to the array's location -- which a driver that numbers them in a row
    // lets it -- wrote another uniform.
    p.locs.clear();
    for (size_t i = 0; i < p.t.uniforms.size(); ++i) {
        const GlslUniform& u = p.t.uniforms[i];
        for (int e = 0; e < u.listed; ++e)
            for (int c = 0; c < uniformColumns(u); ++c) p.locs.push_back({(int)i, e, c});
    }
    p.linked = true;
    ++S().stats.programs;
}

// Where drawCommon puts the rows an instance reads, beside its vertices at 1 and
// the uniforms at 0.
constexpr NSUInteger kInstanceBuffer = 2;

// Whether a location is one of a PipeKey's instanced ones.
bool stepsWithInstance(uint16_t instanced, const VertexInput& in) {
    return instanced >> in.location & 1;
}

// The vertex descriptor follows from the program and from which of its
// locations step with the instance: every one is fed as float from one of two
// interleaved buffers this code writes itself.
void describeVertices(const Prog& p, uint16_t instanced, MTLVertexDescriptor* vd,
                      uint32_t* stride_out) {
    uint32_t off = 0, instance_off = 0;
    for (const VertexInput& in : p.inputs) {
        MTLVertexFormat fmt;
        switch (in.components) {
            case 1: fmt = MTLVertexFormatFloat; break;
            case 2: fmt = MTLVertexFormatFloat2; break;
            case 3: fmt = MTLVertexFormatFloat3; break;
            default: fmt = MTLVertexFormatFloat4; break;
        }
        const bool by_instance = stepsWithInstance(instanced, in);
        uint32_t& at = by_instance ? instance_off : off;
        vd.attributes[in.location].format = fmt;
        vd.attributes[in.location].offset = at;
        vd.attributes[in.location].bufferIndex = by_instance ? kInstanceBuffer : 1;
        at += 4 * in.components;
    }
    if (instance_off) {
        vd.layouts[kInstanceBuffer].stride = instance_off;
        vd.layouts[kInstanceBuffer].stepFunction = MTLVertexStepFunctionPerInstance;
    }
    if (off == 0) off = 4;  // a program with no attributes still needs a stride
    vd.layouts[1].stride = off;
    vd.layouts[1].stepFunction = MTLVertexStepFunctionPerVertex;
    *stride_out = off;
}

id<MTLRenderPipelineState> pipelineFor(const PipeKey& key, Prog& p) {
    State& s = S();
    auto it = s.pipelines.find(key);
    if (it != s.pipelines.end()) return it->second;
    // Never a depth or stencil format as the colour target. Metal does not
    // refuse that pipeline, it aborts the process from inside the validator,
    // and the process is the launcher; a draw dropped here is one frame's
    // worth of one call. See ios32_glRenderbufferStorage for how a guest gets
    // there.
    if (key.color_format == MTLPixelFormatDepth32Float_Stencil8 ||
        key.color_format == MTLPixelFormatDepth32Float ||
        key.color_format == MTLPixelFormatDepth16Unorm ||
        key.color_format == MTLPixelFormatStencil8 ||
        key.color_format == MTLPixelFormatX32_Stencil8) {
        once("a draw whose colour target is a depth format is dropped");
        return nil;
    }

    LocalPool pool;
    uint32_t stride = 0;
    MTLRenderPipelineDescriptor* d = [[[MTLRenderPipelineDescriptor alloc] init] autorelease];
    d.vertexFunction = p.vfn;
    d.fragmentFunction = p.ffn;
    MTLVertexDescriptor* vd = [MTLVertexDescriptor vertexDescriptor];
    describeVertices(p, key.instanced, vd, &stride);
    d.vertexDescriptor = vd;
    d.colorAttachments[0].pixelFormat = key.color_format;
    d.depthAttachmentPixelFormat = kDepthStencilFormat;
    d.stencilAttachmentPixelFormat = kDepthStencilFormat;
    if (key.blend.on) {
        d.colorAttachments[0].blendingEnabled = YES;
        d.colorAttachments[0].sourceRGBBlendFactor = blendFactor(key.blend.src);
        d.colorAttachments[0].sourceAlphaBlendFactor = blendFactor(key.blend.src_a);
        d.colorAttachments[0].destinationRGBBlendFactor = blendFactor(key.blend.dst);
        d.colorAttachments[0].destinationAlphaBlendFactor = blendFactor(key.blend.dst_a);
        d.colorAttachments[0].rgbBlendOperation = blendOp(key.blend.eq);
        d.colorAttachments[0].alphaBlendOperation = blendOp(key.blend.eq_a);
    }
    d.colorAttachments[0].writeMask = colorWriteMask(key.color_mask);

    NSError* err = nil;
    id<MTLRenderPipelineState> ps = [s.device newRenderPipelineStateWithDescriptor:d error:&err];
    if (!ps) {
        NSLog(@"ios32: metal: pipeline failed: %s",
              err ? [[err localizedDescription] UTF8String] : "?");
        setError(GL_INVALID_OPERATION);
        return nil;
    }
    ++s.stats.pipelines;
    s.pipelines[key] = ps;
    return ps;
}

// GL's stencil operations, in Metal's spelling. INCR and DECR saturate at the
// buffer's range and the WRAP forms do not, which is the whole difference
// between the two pairs -- and the reason a guest drawing overlapping shadow
// volumes cares which it asked for.
MTLStencilOperation stencilOp(GLenum op) {
    switch (op) {
        case GL_ZERO: return MTLStencilOperationZero;
        case GL_REPLACE: return MTLStencilOperationReplace;
        case GL_INCR: return MTLStencilOperationIncrementClamp;
        case GL_DECR: return MTLStencilOperationDecrementClamp;
        case GL_INVERT: return MTLStencilOperationInvert;
        case GL_INCR_WRAP: return MTLStencilOperationIncrementWrap;
        case GL_DECR_WRAP: return MTLStencilOperationDecrementWrap;
        default: return MTLStencilOperationKeep;
    }
}

// Owned by the caller, which releases it once the state's descriptor has its
// copy.
MTLStencilDescriptor* newStencilDescriptor(const StencilFace& f) {
    MTLStencilDescriptor* d = [[MTLStencilDescriptor alloc] init];
    d.stencilCompareFunction = compareFunc(f.func);
    d.readMask = f.read_mask;
    d.writeMask = f.write_mask;
    d.stencilFailureOperation = stencilOp(f.sfail);
    d.depthFailureOperation = stencilOp(f.zfail);
    d.depthStencilPassOperation = stencilOp(f.zpass);
    return d;
}

id<MTLDepthStencilState> depthStateFor(const DepthKey& k) {
    State& s = S();
    auto it = s.depth_states.find(k);
    if (it != s.depth_states.end()) return it->second;
    LocalPool pool;
    MTLDepthStencilDescriptor* d = [[[MTLDepthStencilDescriptor alloc] init] autorelease];
    d.depthCompareFunction = k.test ? compareFunc(k.func) : MTLCompareFunctionAlways;
    d.depthWriteEnabled = k.write;
    // With the test off, GL still writes nothing and compares nothing --
    // which is Metal's default descriptor and not what a guest's leftover
    // stencil state would build, so the state is only assembled when the
    // guest has actually enabled the test.
    if (k.stencil) {
        MTLStencilDescriptor* front = newStencilDescriptor(k.front);
        MTLStencilDescriptor* back = newStencilDescriptor(k.back);
        d.frontFaceStencil = front;
        d.backFaceStencil = back;
        [front release];
        [back release];
    }
    id<MTLDepthStencilState> ds = [s.device newDepthStencilStateWithDescriptor:d];
    s.depth_states[k] = ds;
    return ds;
}

// ------------------------------------------------- a clear that is a draw

// GL's glClear is not a whole-attachment operation. The scissor test and the
// write masks apply to it exactly as they apply to a draw, and an app of this
// era leans on both: GL_SCISSOR_TEST is passed to glEnable at 15 call sites
// across seven apps by the GL census, usually to clear or redraw one panel of
// the screen.
//
// A Metal load action has neither. It is a property of the attachment, it
// covers all of it, and it is issued through no pipeline -- so there is nowhere
// to put a scissor rectangle and nowhere to put a write mask. The differential
// harness measured both: `clear-scissored-then-draw` clears a 32x32 box and
// Metal cleared all 4096 pixels (3008 differ, which is 4096 less the box less
// the quad drawn afterwards, exactly), and `clear-masked-then-draw` masks green
// off and clears to white, where the driver writes ff00ffff and Metal wrote
// ffffffff.
//
// So a clear the load action cannot express is drawn instead: one triangle
// covering the attachment, in the clear colour, through a pipeline carrying the
// colour mask and a depth state that always passes and writes the clear depth.
// That is what GL does -- its clear is specified in terms of the same
// per-fragment operations a draw goes through -- and it puts the scissor
// rectangle back where it can be honoured, because the encoder has one.
//
// The unrestricted case keeps the load action. On a tile-based GPU that is the
// difference between the attachment never being read into tile memory at all
// and a full-screen quad being rasterised over it, and it is what nearly every
// frame of nearly every guest asks for.
const char kClearMsl[] = R"MSL(
#include <metal_stdlib>
using namespace metal;
struct ios32_clear_args { float4 rgba; float depth; };
struct ios32_clear_out { float4 pos [[position]]; };
// One oversized triangle rather than two: three vertices from the vertex id
// alone, so there is no vertex buffer and no vertex descriptor to agree about.
vertex ios32_clear_out ios32_clear_vs(uint vid [[vertex_id]],
                                      constant ios32_clear_args& a [[buffer(0)]]) {
    ios32_clear_out o;
    o.pos = float4(vid == 1 ? 3.0 : -1.0, vid == 2 ? 3.0 : -1.0, a.depth, 1.0);
    return o;
}
fragment float4 ios32_clear_fs(constant ios32_clear_args& a [[buffer(0)]]) {
    return a.rgba;
}
)MSL";

struct ClearArgs {
    float rgba[4];
    float depth;
    float pad[3];  // MSL rounds the struct up to the float4 alignment
};

bool ensureClearFunctions() {
    State& s = S();
    if (s.clear_vfn && s.clear_ffn) return true;
    if (s.clear_lib_tried) return false;
    s.clear_lib_tried = true;
    LocalPool pool;
    NSError* err = nil;
    id<MTLLibrary> lib = [s.device newLibraryWithSource:@(kClearMsl) options:nil error:&err];
    if (!lib) {
        NSLog(@"ios32: metal: the clear shader would not compile: %s",
              err ? [[err localizedDescription] UTF8String] : "?");
        return false;
    }
    s.clear_vfn = [[lib newFunctionWithName:@"ios32_clear_vs"] retain];
    s.clear_ffn = [[lib newFunctionWithName:@"ios32_clear_fs"] retain];
    [lib release];
    return s.clear_vfn && s.clear_ffn;
}

id<MTLRenderPipelineState> clearPipelineFor(const ClearPipeKey& key) {
    State& s = S();
    auto it = s.clear_pipelines.find(key);
    if (it != s.clear_pipelines.end()) return it->second;
    if (!ensureClearFunctions()) return nil;
    LocalPool pool;
    MTLRenderPipelineDescriptor* d = [[[MTLRenderPipelineDescriptor alloc] init] autorelease];
    d.vertexFunction = s.clear_vfn;
    d.fragmentFunction = s.clear_ffn;
    d.colorAttachments[0].pixelFormat = key.color_format;
    d.colorAttachments[0].writeMask = colorWriteMask(key.color_mask);
    d.depthAttachmentPixelFormat = kDepthStencilFormat;
    d.stencilAttachmentPixelFormat = kDepthStencilFormat;
    NSError* err = nil;
    id<MTLRenderPipelineState> ps = [s.device newRenderPipelineStateWithDescriptor:d error:&err];
    if (!ps) {
        NSLog(@"ios32: metal: the clear pipeline failed: %s",
              err ? [[err localizedDescription] UTF8String] : "?");
        return nil;
    }
    ++s.stats.pipelines;
    s.clear_pipelines[key] = ps;
    return ps;
}

// Performs the clear now, in the pass that is open or in one opened for it.
// `color`, `depth` and `stencil` say which buffers it names; the colour, the
// depth and stencil values, the masks and the scissor box are read live,
// because this runs where glClear was called rather than being held over to
// some later pass.
void clearWithQuad(bool color, bool depth, bool stencil) {
    State& s = S();
    // ensureEncoder first, and deliberately: an unrestricted clear still
    // pending becomes this pass's load action, so the two happen in the order
    // the guest asked for them.
    if (!ensureEncoder()) {
        once("a scissored or masked clear was lost -- the layer has no drawable");
        return;
    }
    ClearPipeKey key;
    key.color_format = s.rt_fmt;
    key.color_mask = color ? C().color_mask : (uint8_t)0;
    id<MTLRenderPipelineState> ps = clearPipelineFor(key);
    if (!ps) return;

    ClearArgs args = {};
    for (int i = 0; i < 4; ++i) args.rgba[i] = (float)C().clear_rgba[i];
    args.depth = (float)C().clear_depth;
    id<MTLBuffer> ubuf = nil;
    uint32_t uoff = 0;
    if (!scratchAlloc((uint32_t)sizeof args, &ubuf, &uoff)) return;
    memcpy((uint8_t*)[ubuf contents] + uoff, &args, sizeof args);

    // A clear is no draw of the guest's, so what it covers is nothing an
    // occlusion query has asked about. The next draw that counts says so again,
    // because the cache is emptied below. See countSamples.
    if (s.encstate.counting)
        [s.enc setVisibilityResultMode:MTLVisibilityResultModeDisabled offset:0];
    [s.enc setRenderPipelineState:ps];
    DepthKey dk;
    dk.test = false;   // always passes, which is what a clear does
    dk.write = depth;
    // And no stencil test either: a clear is not a primitive the guest
    // submitted, so the mask it is building has no say in whether the clear
    // happens. dk.stencil is false by default, which is the state with no
    // stencil in it at all.
    //
    // A stencil clear is a stencil *write* under that same "always": the
    // reference is the clear value and every outcome replaces, through the
    // guest's own stencil write masks -- which ES 2.0 lists beside the colour
    // and depth masks as operations a clear goes through. It is this quad's
    // own state, not the guest's, so the guest's test and ops (the mask being
    // cleared) have no say in it. Said as not implemented until now; twelve
    // apps of pass 12 clear the stencil with a scissor on, which left their
    // masks from the frame before in place.
    if (stencil) {
        StencilFace f;
        f.func = GL_ALWAYS;
        f.read_mask = 0xFFu;
        f.sfail = f.zfail = f.zpass = GL_REPLACE;
        dk.stencil = true;
        dk.front = f;
        dk.back = f;
        dk.front.write_mask = C().depth_key.front.write_mask;
        dk.back.write_mask = C().depth_key.back.write_mask;
    }
    [s.enc setDepthStencilState:depthStateFor(dk)];
    // The reference is on the encoder; the cache emptied below makes the next
    // draw set its own.
    if (stencil) [s.enc setStencilReferenceValue:(uint32_t)C().clear_stencil & 0xFFu];
    // Nothing of the guest's raster state applies to a clear: it is not a
    // primitive the guest submitted, so it is not culled and carries no depth
    // bias. Both are on the encoder rather than the pipeline, so both would
    // otherwise still be whatever the last draw left.
    [s.enc setCullMode:MTLCullModeNone];
    [s.enc setDepthBias:0.0f slopeScale:0.0f clamp:0.0f];
    // And the viewport does not apply either -- GL's clear covers the whole
    // framebuffer whatever the viewport is, and the scissor box is the only
    // thing that narrows it. The scissor already on the encoder is the guest's
    // live one, which is the one in force at this glClear.
    MTLViewport vp = {0.0, 0.0, (double)s.rt_w, (double)s.rt_h, 0.0, 1.0};
    [s.enc setViewport:vp];
    [s.enc setVertexBuffer:ubuf offset:uoff atIndex:0];
    [s.enc setFragmentBuffer:ubuf offset:uoff atIndex:0];
    [s.enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    // Erasing the colour buffer is erasing the colour buffer however it is done,
    // so the census counts this beside the load actions -- and separately as
    // well, because the two arms fail differently and a count that merged them
    // could not say which arm a frame took.
    if (color) {
        ++s.frame_clears;
        ++s.frame_quad_clears;
    }
    // The guest's viewport back, because the next draw will not set one:
    // drawCommon sets the pipeline and the depth state when they change and the
    // viewport never, which is ensureEncoder's and glViewport's job.
    applyViewportAndScissor();
    // And everything above is state the next draw would otherwise believe it
    // had already set. A quad clear is a draw of its own with a pipeline, a
    // depth state, a cull mode, a depth bias and a uniform buffer that are
    // nobody's but its own.
    s.encstate = EncCache();
}

// The pipeline copyByDraw draws through: the shared shader, compiled once a
// process, and one pipeline for each destination format and row order. No
// depth attachment and no blending -- the pass it is used in has neither.
// Nil when the shader or the pipeline cannot be made, said in the log.
id<MTLRenderPipelineState> resolveCopyPipelineFor(MTLPixelFormat format, bool flip) {
    State& s = S();
    const auto key = std::make_pair(format, flip);
    auto it = s.resolve_copy_pipelines.find(key);
    if (it != s.resolve_copy_pipelines.end()) return it->second;
    LocalPool pool;
    if (!s.resolve_copy_lib_tried) {
        s.resolve_copy_lib_tried = true;
        NSError* err = nil;
        id<MTLLibrary> lib = [s.device newLibraryWithSource:@(kResolveCopyMsl)
                                                    options:nil
                                                      error:&err];
        if (!lib) {
            NSLog(@"ios32: metal: the resolve copy shader would not compile: %s",
                  err ? [[err localizedDescription] UTF8String] : "?");
            return nil;
        }
        s.resolve_copy_vfn = [[lib newFunctionWithName:@(kResolveCopyVertex)] retain];
        s.resolve_copy_ffn[0] = [[lib newFunctionWithName:@(kResolveCopyFragment)] retain];
        s.resolve_copy_ffn[1] = [[lib newFunctionWithName:@(kResolveCopyFlipFragment)] retain];
        [lib release];
    }
    if (!s.resolve_copy_vfn || !s.resolve_copy_ffn[flip]) return nil;
    MTLRenderPipelineDescriptor* d = [[[MTLRenderPipelineDescriptor alloc] init] autorelease];
    d.vertexFunction = s.resolve_copy_vfn;
    d.fragmentFunction = s.resolve_copy_ffn[flip];
    d.colorAttachments[0].pixelFormat = format;
    NSError* err = nil;
    id<MTLRenderPipelineState> ps = [s.device newRenderPipelineStateWithDescriptor:d error:&err];
    if (!ps) {
        // Not kept as a failure: asked again at the next resolve, which says
        // it once a session and refuses as before.
        NSLog(@"ios32: metal: the resolve copy pipeline failed for format %lu: %s",
              (unsigned long)format, err ? [[err localizedDescription] UTF8String] : "?");
        return nil;
    }
    ++s.stats.pipelines;
    s.resolve_copy_pipelines[key] = ps;
    return ps;
}

// Copies the whole of `from` over the whole of `to`, which is the same size,
// by drawing: the format is converted on the way, and with `flip` row y of
// one is row h-1-y of the other. This is what a resolve needs where a blit
// will not do; see ios32/metal_resolve_copy.h.
//
// A pass of its own on the frame's command buffer, opened and closed here:
// one colour attachment, no depth, nothing loaded because every pixel is
// written. The caller has ended the pass that was open and has a frame, as
// blitTexture's callers have. Nothing of the guest's state is in it -- no
// scissor, no viewport but the whole, no cull, no blend -- and nothing of it
// is left behind, because the encoder does not outlive this function and the
// next pass begins with an encoder that has been told nothing. False, with
// nothing drawn, when the textures cannot be used so or the pipeline cannot
// be made.
bool copyByDraw(id<MTLTexture> from, id<MTLTexture> to, bool flip) {
    State& s = S();
    if (!from || !to || !s.cmd || s.enc) return false;
    if (!(from.usage & MTLTextureUsageShaderRead) || !(to.usage & MTLTextureUsageRenderTarget))
        return false;
    id<MTLRenderPipelineState> ps = resolveCopyPipelineFor(to.pixelFormat, flip);
    if (!ps) return false;
    LocalPool pool;
    MTLRenderPassDescriptor* rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = to;
    rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> enc = [s.cmd renderCommandEncoderWithDescriptor:rp];
    if (!enc) return false;
    [enc setRenderPipelineState:ps];
    [enc setCullMode:MTLCullModeNone];
    [enc setFragmentTexture:from atIndex:0];
    [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [enc endEncoding];
    return true;
}

// Whether the device filters a 32-bit float format, which is what the depth
// in kDepthStencilFormat is. Asked once.
static bool floatDepthFilters() {
    static const bool yes = [] {
        if (@available(iOS 14.0, macOS 11.0, *)) return (bool)[S().device supports32BitFloatFiltering];
        return false;
    }();
    return yes;
}

id<MTLSamplerState> samplerFor(Tex& t) {
    if (t.smp && !t.smp_dirty) return t.smp;
    [t.smp release];
    LocalPool pool;
    MTLSamplerDescriptor* d = [[[MTLSamplerDescriptor alloc] init] autorelease];
    d.sAddressMode = wrapMode(t.wraps);
    d.tAddressMode = wrapMode(t.wrapt);
    d.magFilter = (t.magf == GL_NEAREST) ? MTLSamplerMinMagFilterNearest
                                         : MTLSamplerMinMagFilterLinear;
    bool min_linear = (t.minf == GL_LINEAR || t.minf == GL_LINEAR_MIPMAP_NEAREST ||
                       t.minf == GL_LINEAR_MIPMAP_LINEAR);
    d.minFilter = min_linear ? MTLSamplerMinMagFilterLinear : MTLSamplerMinMagFilterNearest;
    // A depth texture under a plain sampler2D (see depthAsLuminance) is 32-bit
    // float texels, and a GPU that does not filter those is not asked to: the
    // nearest texel is what it answers. A sampler2DShadow never comes this
    // way -- its comparison sampler is the shader's own.
    if (t.depth && !floatDepthFilters()) {
        d.magFilter = MTLSamplerMinMagFilterNearest;
        d.minFilter = MTLSamplerMinMagFilterNearest;
    }
    bool wants_mips = (t.minf == GL_NEAREST_MIPMAP_NEAREST || t.minf == GL_NEAREST_MIPMAP_LINEAR ||
                       t.minf == GL_LINEAR_MIPMAP_NEAREST || t.minf == GL_LINEAR_MIPMAP_LINEAR);
    // GL's default minification filter asks for mipmaps whether or not any were
    // supplied; sampling levels that were never written returns whatever the
    // allocation happened to contain, which is how a texture ends up flickering
    // black at distance.
    if (wants_mips && t.max_level > 0) {
        d.mipFilter = (t.minf == GL_NEAREST_MIPMAP_LINEAR || t.minf == GL_LINEAR_MIPMAP_LINEAR)
                          ? MTLSamplerMipFilterLinear
                          : MTLSamplerMipFilterNearest;
    } else {
        d.mipFilter = MTLSamplerMipFilterNotMipmapped;
    }
    // The last level the filter reads, as APPLE_texture_max_level has it set,
    // and the anisotropy the guest asked for; see Tex::max_level_param.
    d.lodMaxClamp = (float)t.max_level_param;
    d.maxAnisotropy = (NSUInteger)std::clamp((int)t.max_anisotropy, 1, 2);
    t.smp = [S().device newSamplerStateWithDescriptor:d];
    t.smp_dirty = false;
    return t.smp;
}

// --------------------------------------------------------------- textures

// What a GL (format, type) pair is on this side, before a byte has moved.
//
// Most of GL's formats become RGBA8 because Metal has no RGB8 and because the
// packed 16-bit types would need their component order checked against Metal's
// on a device before anything could be trusted. Three of them do not, and they
// are the three that matter most: GL_LUMINANCE, GL_ALPHA and
// GL_LUMINANCE_ALPHA are one and two bytes a texel, Metal has R8Unorm and
// RG8Unorm, and a texture swizzle reads them back out in exactly the arrangement
// the widening loop below used to write by hand.
//
// A guest that plays a film is what makes this worth having. A CRI Sofdec movie
// is decoded into Y, U and V planes and uploaded plane by plane as
// GL_LUMINANCE/GL_UNSIGNED_BYTE, three or four whole-plane glTexSubImage2D
// calls every movie frame. Widened to RGBA8 a 320x480 movie is 900 KB written
// and 900 KB handed to Metal per frame in place of 225 KB, twenty times a
// second, for a picture the guest already had in the layout the hardware wants.
// The real GL driver takes GL_LUMINANCE natively and copies it once.
struct PixLayout {
    MTLPixelFormat fmt = MTLPixelFormatRGBA8Unorm;
    int bpp = 4;
    // The GL base format, which decides the swizzle. See Tex::base.
    GLenum base = GL_RGBA;
    // The guest's bytes are already this layout, so a tightly packed upload can
    // go straight to Metal with no staging copy at all.
    bool direct = false;
};

bool pixelLayout(GLenum format, GLenum type, PixLayout* out) {
    PixLayout l;
    // Without a swizzle the one- and two-byte formats are widened to RGBA8 on
    // the way in, which is what they all were before the swizzle; the base
    // format is kept either way, because it is what an upload into an
    // existing texture is compared against.
    const bool swizzle = S().swizzle;
    if (type == GL_UNSIGNED_BYTE) {
        switch (format) {
            case GL_RGBA: l = {MTLPixelFormatRGBA8Unorm, 4, GL_RGBA, true}; break;
            case GL_LUMINANCE:
                l = swizzle ? PixLayout{MTLPixelFormatR8Unorm, 1, GL_LUMINANCE, true}
                            : PixLayout{MTLPixelFormatRGBA8Unorm, 4, GL_LUMINANCE, false};
                break;
            case GL_ALPHA:
                l = swizzle ? PixLayout{MTLPixelFormatR8Unorm, 1, GL_ALPHA, true}
                            : PixLayout{MTLPixelFormatRGBA8Unorm, 4, GL_ALPHA, false};
                break;
            case GL_LUMINANCE_ALPHA:
                l = swizzle
                        ? PixLayout{MTLPixelFormatRG8Unorm, 2, GL_LUMINANCE_ALPHA, true}
                        : PixLayout{MTLPixelFormatRGBA8Unorm, 4, GL_LUMINANCE_ALPHA, false};
                break;
            // No RGB8 in Metal, so this one really is widened.
            case GL_RGB: l = {MTLPixelFormatRGBA8Unorm, 4, GL_RGBA, false}; break;
            // The camera's own layout, and the one every capture frame on this
            // platform arrives in: APPLE_texture_format_BGRA8888 is why an iOS
            // app uploads kCVPixelFormatType_32BGRA without touching a byte of
            // it. Metal has the format natively, so this is a direct upload
            // like RGBA and the swizzle is the same -- BGRA8Unorm describes the
            // bytes in memory, and what a shader samples out of it is already
            // in RGBA order.
            //
            // Refused before this, which costs a guest its camera: GPUImage
            // uploads the frame as (GL_RGBA, GL_BGRA, GL_UNSIGNED_BYTE), the
            // texture is left with no image, the framebuffer built on it is
            // incomplete, and every draw that samples it gets opaque black.
            case GL_BGRA_EXT:
                l = {MTLPixelFormatBGRA8Unorm, 4, GL_RGBA, true};
                break;
            // EXT_texture_rg, which an iPhone's ES 2.0 list names: one and two
            // channels, read as (r, 0, 0, 1) and (r, g, 0, 1) -- which is what
            // Metal reads R8Unorm and RG8Unorm as, with no swizzle -- and
            // colour-renderable, as the extension makes them. See usageFor.
            case GL_RED_EXT: l = {MTLPixelFormatR8Unorm, 1, GL_RED_EXT, true}; break;
            case GL_RG_EXT: l = {MTLPixelFormatRG8Unorm, 2, GL_RG_EXT, true}; break;
            // EXT_sRGB, which an iPhone's ES 2.0 list names: the bytes are
            // sRGB-encoded, a sampler reads them decoded, and what is drawn
            // into one is encoded on the way in -- which is what Metal's
            // _sRGB format does. Without an alpha it is widened as GL_RGB is.
            case GL_SRGB_ALPHA_EXT: l = {MTLPixelFormatRGBA8Unorm_sRGB, 4, GL_RGBA, true}; break;
            case GL_SRGB_EXT: l = {MTLPixelFormatRGBA8Unorm_sRGB, 4, GL_RGBA, false}; break;
            default: once("unsupported texture format"); return false;
        }
    } else if (type == 0x8D61 /* GL_HALF_FLOAT_OES */ || type == GL_FLOAT) {
        // OES_texture_half_float and OES_texture_float, which iOS had from the
        // SGX 543 on. Metal has every one of these natively, so they go up
        // as they are -- except GL_RGB, which has no three-channel float in
        // Metal and is widened to four channels with an alpha of one, as
        // GL_RGB of bytes is; it was refused, which the device did not do
        // and both of its lists name the two extensions. A guest may make a
        // 64x1 RGBA half-float lookup and fill it with glTexSubImage2D; with
        // no texture behind it, that raised GL_INVALID_OPERATION every frame.
        const bool half = type != GL_FLOAT;
        switch (format) {
            case GL_RGB:
                l = {half ? MTLPixelFormatRGBA16Float : MTLPixelFormatRGBA32Float,
                     half ? 8 : 16, GL_RGBA, false};
                break;
            case GL_RGBA:
                l = {half ? MTLPixelFormatRGBA16Float : MTLPixelFormatRGBA32Float,
                     half ? 8 : 16, GL_RGBA, true};
                break;
            case GL_LUMINANCE:
            case GL_ALPHA:
                if (!swizzle) { once("an unswizzled float luminance/alpha texture"); return false; }
                l = {half ? MTLPixelFormatR16Float : MTLPixelFormatR32Float, half ? 2 : 4,
                     format, true};
                break;
            case GL_LUMINANCE_ALPHA:
                if (!swizzle) { once("an unswizzled float luminance/alpha texture"); return false; }
                l = {half ? MTLPixelFormatRG16Float : MTLPixelFormatRG32Float, half ? 4 : 8,
                     GL_LUMINANCE_ALPHA, true};
                break;
            // EXT_texture_rg's with the float types, which need no swizzle.
            case GL_RED_EXT:
                l = {half ? MTLPixelFormatR16Float : MTLPixelFormatR32Float, half ? 2 : 4,
                     GL_RED_EXT, true};
                break;
            case GL_RG_EXT:
                l = {half ? MTLPixelFormatRG16Float : MTLPixelFormatRG32Float, half ? 4 : 8,
                     GL_RG_EXT, true};
                break;
            default: once("unsupported float texture format"); return false;
        }
    } else if (type == GL_UNSIGNED_SHORT_4_4_4_4 || type == GL_UNSIGNED_SHORT_5_5_5_1 ||
               type == GL_UNSIGNED_SHORT_5_6_5) {
        // Metal has ABGR4Unorm, A1BGR5Unorm and B5G6R5Unorm, which are very
        // probably these three byte for byte -- and "very probably" is not a
        // thing to decide about colour without a device to look at. They stay
        // widened until IOS32_GLDIFF has said so on one.
        l = {MTLPixelFormatRGBA8Unorm, 4, GL_RGBA, false};
    } else {
        once("unsupported texture pixel type");
        return false;
    }
    *out = l;
    return true;
}

// How the shader is to read a texture of that base format. These are the same
// four rows the widening loop used to write out a texel at a time, and the
// hardware now applies them for nothing.
//
// White and not black for GL_ALPHA, which is the one that is not obvious and is
// the whole of a bug that made a guest's menus unreadable. Everything here is
// read as RGBA and then combined by the RGBA rules, which is right for every
// base format but this one. ES 1.1 gives ALPHA its own row: under MODULATE the
// colour passes through untouched -- Cv = Cf, Av = Af x At -- because an alpha
// texture is a mask over the colour the guest already chose, not a colour of
// its own. Read with a black RGB and then multiplied, that mask painted the
// colour out instead of shaping it, so a guest that draws every menu label by
// rendering text into an 8-bit buffer and uploading it as GL_ALPHA got black
// lettering on black rows.
//
// A white RGB reproduces that row exactly for MODULATE, which is GL's default
// and what such a guest uses. REPLACE and ADD have their own rows for ALPHA --
// both keep Cf as well -- which a white RGB would turn into white and
// saturated white, and DECAL with an alpha texture the spec leaves undefined.
// Those three are not left to the swizzle: the fixed-function fragment shader
// is told what each unit's texture is made of and writes the rows itself. See
// ffFragmentSource and metalGlUnitTextureBaseFormat.
MTLTextureSwizzleChannels swizzleFor(GLenum base) {
    switch (base) {
        case GL_LUMINANCE:
            return MTLTextureSwizzleChannelsMake(MTLTextureSwizzleRed, MTLTextureSwizzleRed,
                                                 MTLTextureSwizzleRed, MTLTextureSwizzleOne);
        case GL_ALPHA:
            return MTLTextureSwizzleChannelsMake(MTLTextureSwizzleOne, MTLTextureSwizzleOne,
                                                 MTLTextureSwizzleOne, MTLTextureSwizzleRed);
        case GL_LUMINANCE_ALPHA:
            return MTLTextureSwizzleChannelsMake(MTLTextureSwizzleRed, MTLTextureSwizzleRed,
                                                 MTLTextureSwizzleRed, MTLTextureSwizzleGreen);
        default:
            return MTLTextureSwizzleChannelsMake(MTLTextureSwizzleRed, MTLTextureSwizzleGreen,
                                                 MTLTextureSwizzleBlue, MTLTextureSwizzleAlpha);
    }
}

// `region` of a colour target into `out` as four bytes a texel, rows
// `region.size.width * 4` apart, in the target's own channel order -- what
// glReadPixels and glCopyTexSubImage2D read. Four-byte targets are read as they
// are; EXT_texture_rg's one- and two-channel ones (see usageFor) are widened to
// (r, 0, 0, 255) and (r, g, 0, 255), which is what reading one as RGBA gives.
void readTargetRegion(id<MTLTexture> src, MTLRegion region, uint8_t* out) {
    const NSUInteger w = region.size.width, h = region.size.height;
    const NSUInteger bpp = src.pixelFormat == MTLPixelFormatR8Unorm    ? 1
                           : src.pixelFormat == MTLPixelFormatRG8Unorm ? 2
                                                                       : 4;
    if (bpp == 4) {
        ios32::readTextureRegion(src, S().queue, region, out, w * 4, noteGpuTimeOf);
        return;
    }
    std::vector<uint8_t> narrow((size_t)(w * h * bpp));
    ios32::readTextureRegion(src, S().queue, region, narrow.data(), w * bpp, noteGpuTimeOf);
    for (size_t i = 0; i < (size_t)(w * h); ++i) {
        out[i * 4 + 0] = narrow[i * bpp];
        out[i * 4 + 1] = bpp > 1 ? narrow[i * bpp + 1] : 0;
        out[i * 4 + 2] = 0;
        out[i * 4 + 3] = 255;
    }
}

// A swizzled texture is asked for as a sampled texture and nothing else.
//
// Everything here would rather have MTLTextureUsageRenderTarget as well, because
// glGenerateMipmap downsamples through the blit encoder and that needs it. A
// swizzle and a render target together is a combination nothing on this side can
// try before a device runs it, and a texture descriptor Metal refuses is a
// launch that dies rather than a picture that is wrong -- so the two are kept
// apart. ES 2.0 says a GL_LUMINANCE or GL_ALPHA texture is not colour-renderable
// anyway, so the only thing given up is generating mipmaps for one, which
// glGenerateMipmap declines in as many words.
//
// EXT_texture_rg's one- and two-channel formats are not swizzled -- Metal reads
// them as the extension says -- and are colour-renderable, so they are render
// targets as RGBA is.
MTLTextureUsage usageFor(GLenum base) {
    return base == GL_RGBA || base == GL_RED_EXT || base == GL_RG_EXT
               ? (MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget)
               : MTLTextureUsageShaderRead;
}

// Where the bytes an upload is to hand to Metal are, and how they are laid out.
//
// `bytes` points into the guest's own pixels when nothing has to be rearranged
// and into `staging` when something has. The direct arm is taken only for rows
// that are already tightly packed, which is what makes the length Metal reads --
// height x bytes_per_row -- exactly the length GL says the guest supplied. A
// padded row would let it reach past the end of the last one, and the end of
// the last row can be the end of a page.
struct Upload {
    PixLayout layout;
    const void* bytes = nullptr;
    int bytes_per_row = 0;
};

bool preparePixels(GLenum format, GLenum type, int w, int h, int alignment,
                   const uint8_t* src, std::vector<char>& out, Upload* up) {
    PixLayout layout;
    if (!pixelLayout(format, type, &layout)) return false;
    up->layout = layout;
    up->bytes_per_row = w * layout.bpp;
    auto rowBytes = [&](int bpp) {
        int n = w * bpp;
        return (n + alignment - 1) / alignment * alignment;
    };
    // The stride of the guest's own rows, which GL_UNPACK_ALIGNMENT decides.
    // Only the two arms that copy the guest's bytes verbatim use it; the arms
    // that widen work it out again from the source's own texel size.
    const int src_row = rowBytes(layout.bpp);
    if (!src) {
        // No pixels: the level is being sized and left undefined. Nothing is
        // uploaded at all rather than a zero-filled image being invented for it,
        // which is a whole texture's worth of writes the guest did not ask for.
        up->bytes = nullptr;
        return true;
    }
    if (layout.direct && src_row == up->bytes_per_row) {
        up->bytes = src;
        return true;
    }
    if (layout.direct) {
        // Right format, padded rows: one memcpy a row and no per-texel work.
        out.resize((size_t)up->bytes_per_row * h);
        for (int y = 0; y < h; ++y)
            memcpy(out.data() + (size_t)y * up->bytes_per_row, src + (size_t)y * src_row,
                   (size_t)up->bytes_per_row);
        up->bytes = out.data();
        return true;
    }

    out.assign((size_t)w * h * 4, 0);
    up->bytes = out.data();
    uint8_t* d = reinterpret_cast<uint8_t*>(out.data());

    if (type == GL_UNSIGNED_BYTE &&
        (format == GL_LUMINANCE || format == GL_ALPHA || format == GL_LUMINANCE_ALPHA)) {
        // Only on a GPU with no swizzle; see pixelLayout. The same four rows
        // swizzleFor gives the hardware, written out a texel at a time --
        // white under GL_ALPHA included, for the reason given there.
        const int in = format == GL_LUMINANCE_ALPHA ? 2 : 1;
        const int rb = rowBytes(in);
        for (int y = 0; y < h; ++y) {
            const uint8_t* s = src + (size_t)y * rb;
            uint8_t* o = d + (size_t)y * w * 4;
            for (int x = 0; x < w; ++x, s += in, o += 4) {
                if (format == GL_ALPHA) {
                    o[0] = o[1] = o[2] = 255;
                    o[3] = s[0];
                } else {
                    o[0] = o[1] = o[2] = s[0];
                    o[3] = format == GL_LUMINANCE_ALPHA ? s[1] : 255;
                }
            }
        }
        return true;
    }

    if (type == GL_UNSIGNED_BYTE) {
        // GL_RGB is the only byte format always widened; the other three have
        // a Metal format of their own wherever there is a swizzle to read them
        // back. See pixelLayout.
        const int rb = rowBytes(3);
        for (int y = 0; y < h; ++y) {
            const uint8_t* s = src + (size_t)y * rb;
            uint8_t* o = d + (size_t)y * w * 4;
            for (int x = 0; x < w; ++x, s += 3, o += 4) {
                o[0] = s[0];
                o[1] = s[1];
                o[2] = s[2];
                o[3] = 255;
            }
        }
        return true;
    }

    if (type == GL_UNSIGNED_SHORT_4_4_4_4 || type == GL_UNSIGNED_SHORT_5_5_5_1 ||
        type == GL_UNSIGNED_SHORT_5_6_5) {
        int rb = rowBytes(2);
        for (int y = 0; y < h; ++y) {
            const uint8_t* s = src + (size_t)y * rb;
            uint8_t* o = d + (size_t)y * w * 4;
            for (int x = 0; x < w; ++x, s += 2, o += 4) {
                uint16_t v = (uint16_t)(s[0] | (s[1] << 8));
                if (type == GL_UNSIGNED_SHORT_4_4_4_4) {
                    o[0] = ((v >> 12) & 15) * 17;
                    o[1] = ((v >> 8) & 15) * 17;
                    o[2] = ((v >> 4) & 15) * 17;
                    o[3] = (v & 15) * 17;
                } else if (type == GL_UNSIGNED_SHORT_5_5_5_1) {
                    o[0] = (uint8_t)(((v >> 11) & 31) * 255 / 31);
                    o[1] = (uint8_t)(((v >> 6) & 31) * 255 / 31);
                    o[2] = (uint8_t)(((v >> 1) & 31) * 255 / 31);
                    o[3] = (v & 1) ? 255 : 0;
                } else {
                    o[0] = (uint8_t)(((v >> 11) & 31) * 255 / 31);
                    o[1] = (uint8_t)(((v >> 5) & 63) * 255 / 63);
                    o[2] = (uint8_t)((v & 31) * 255 / 31);
                    o[3] = 255;
                }
            }
        }
        return true;
    }

    // GL_RGB of floats or halves: the three components as they are and an
    // alpha of one after them. See pixelLayout.
    if ((type == GL_FLOAT || type == 0x8D61 /* GL_HALF_FLOAT_OES */) && format == GL_RGB) {
        const int comp = type == GL_FLOAT ? 4 : 2;
        const int rb = rowBytes(3 * comp);
        out.assign((size_t)w * h * 4 * comp, 0);
        up->bytes = out.data();
        uint8_t* o = reinterpret_cast<uint8_t*>(out.data());
        const float one_f = 1.0f;
        const uint16_t one_h = 0x3C00;  // 1.0 as a half
        const void* one = comp == 4 ? static_cast<const void*>(&one_f) : &one_h;
        for (int y = 0; y < h; ++y) {
            const uint8_t* s = src + (size_t)y * rb;
            for (int x = 0; x < w; ++x, s += 3 * comp, o += 4 * comp) {
                memcpy(o, s, (size_t)(3 * comp));
                memcpy(o + 3 * comp, one, (size_t)comp);
            }
        }
        return true;
    }

    once("unsupported texture pixel type");
    return false;
}

Tex* boundTexture(GLenum target = GL_TEXTURE_2D) {
    // Never null for a binding of zero: that is the context's default texture,
    // which is uploaded to, given parameters and copied into like any other.
    GlContext& c = C();
    return unitTexture(c, c.active_unit, isCubeTarget(target));
}

GLuint boundBufferName(GLenum target) {
    switch (target) {
        case GL_ARRAY_BUFFER: return C().array_buffer;
        case GL_ELEMENT_ARRAY_BUFFER: return C().element_buffer;
        default: return 0;
    }
}

// Whether the binding holds storage that glTexStorage2D made, whose images are
// the guest's no more to give: GL_INVALID_OPERATION, raised here.
bool refusedByItsStorage(GLenum target) {
    const Tex* const t = S().active ? boundTexture(target) : nullptr;
    if (!t || !t->storage_levels) return false;
    setError(GL_INVALID_OPERATION);
    return true;
}

int mipLevels(int w, int h) {
    int n = 1;
    while (w > 1 || h > 1) {
        w = std::max(1, w / 2);
        h = std::max(1, h / 2);
        ++n;
    }
    return n;
}

// ------------------------------------------ reading the census back out

// The count the middle frame of a window had, read out of the histogram. The
// buckets double in width, so the frames inside one are spread across it evenly
// to get a number rather than a range -- which is honest enough for what it is
// used for: a threshold for "far below", and a headline somebody can read at a
// glance and say "half the frames had eight draws". Printed as med~ rather
// than med for that reason -- the mean, the minimum and the maximum beside it
// are exact, and between them and the histogram the estimate is never the only
// thing a reader has.
double profileMedian(const uint32_t* hist, uint64_t frames) {
    if (!frames) return 0.0;
    const uint64_t half = frames / 2;
    uint64_t seen = 0;
    for (int b = 0; b < kProfileBuckets; ++b) {
        if (seen + hist[b] > half) {
            const double into = hist[b] ? (double)(half - seen) / (double)hist[b] : 0.0;
            return kProfileBucketLow[b] + into * (kProfileBucketSpan[b] - 1);
        }
        seen += hist[b];
    }
    return kProfileBucketLow[kProfileBuckets - 1];
}

// Only the buckets that have anything in them, which is what makes this fit on
// a line. An empty bucket between two full ones says nothing a reader cannot
// see from the two names either side of the gap.
std::string profileHistogram(const uint32_t* hist, uint64_t frames) {
    if (!frames) return " -";
    std::string out;
    for (int b = 0; b < kProfileBuckets; ++b) {
        if (!hist[b]) continue;
        char buf[64];
        snprintf(buf, sizeof buf, " %s:%.1f%%", kProfileBucketName[b],
                 100.0 * (double)hist[b] / (double)frames);
        out += buf;
    }
    return out;
}

struct FrameExtras {
    int tex_direct = 0, tex_blit = 0, tex_racy = 0, tex_renamed = 0;
    int restores = 0, restores_skipped = 0;
};

void profileAdd(FrameProfile& f, int issued, int drawn, int voided, int passes, int clears,
                int quad_clears, int flushes, int no_drawable, bool blind, uint64_t present,
                double thin, const FrameExtras& x) {
    f.tex_direct += x.tex_direct;
    f.tex_blit += x.tex_blit;
    f.tex_racy += x.tex_racy;
    f.tex_renamed += x.tex_renamed;
    f.restores += x.restores;
    f.restores_skipped += x.restores_skipped;
    ++f.frames;
    f.issued += issued;
    f.drawn += drawn;
    f.voided += voided;
    const int lost = issued - drawn - voided;
    if (lost > 0) {
        f.lost += lost;
        ++f.lossy_frames;
    }
    ++f.issued_hist[profileBucket(issued)];
    ++f.drawn_hist[profileBucket(drawn)];
    f.issued_min = std::min(f.issued_min, issued);
    f.issued_max = std::max(f.issued_max, issued);
    f.drawn_min = std::min(f.drawn_min, drawn);
    f.drawn_max = std::max(f.drawn_max, drawn);
    f.max_passes = std::max(f.max_passes, passes);
    f.max_clears = std::max(f.max_clears, clears);
    f.quad_clears += quad_clears;
    if (passes > 1) ++f.reopened_frames;
    if (clears > 1) ++f.twice_cleared_frames;
    if (flushes > 0) ++f.flushed_frames;
    if (no_drawable > 0) ++f.no_drawable_frames;
    if (blind) ++f.blind_frames;
    // "Far below" is a quarter of the running median, which separates the two
    // counts one measured guest alternates between (about 42 and about 210 --
    // neither is thin against the other) from a frame that drew only its
    // overlay. The threshold is worked out once in censusFrame and passed in,
    // because the window's own frame count resets every time it is reported and
    // a threshold derived from it would go quiet for the first frames of each
    // window -- which, for a fault that comes and goes, is exactly the wrong
    // time.
    if (thin >= 1.0) {
        if (issued < thin) ++f.thin_issued;
        if (drawn < thin) ++f.thin_drawn;
    }
    if (drawn < f.worst_drawn) {
        f.worst_drawn = drawn;
        f.worst_issued = issued;
        f.worst_passes = passes;
        f.worst_clears = clears;
        f.worst_present = present;
    }
}

// Four lines, of which the middle two are the whole instrument: the same
// window of frames counted by what the guest asked for and by what reached the
// GPU. If those two lines are the same, nothing here lost anything and a black
// frame is a frame the guest drew less into; if the second has a lump at the
// bottom the first has not, the draws were made and this file dropped them, and
// the fourth line names where.
void reportFrameCensus(const char* when) {
    State& s = S();
    const FrameProfile& w = s.census_window;
    const FrameProfile& t = s.census_session;
    if (!w.frames) return;
    const double wf = (double)w.frames;
    std::string losses;
    uint64_t named = 0;
    for (int i = 0; i < kLostCount; ++i) {
        char buf[48];
        snprintf(buf, sizeof buf, " %s %llu", kLossName[i], (unsigned long long)s.lost[i]);
        losses += buf;
        named += s.lost[i];
    }
    NSLog(@"ios32: metal: census (%s) over %llu frames, %llu in the session: "
          @"issued/frame med~ %.0f mean %.1f min %d max %d; reached the GPU med~ %.0f "
          @"mean %.1f min %d max %d",
          when, (unsigned long long)w.frames, (unsigned long long)t.frames,
          profileMedian(w.issued_hist, w.frames), w.issued / wf, w.issued_min, w.issued_max,
          profileMedian(w.drawn_hist, w.frames), w.drawn / wf, w.drawn_min, w.drawn_max);
    NSLog(@"ios32: metal: census issued/frame%s", profileHistogram(w.issued_hist, w.frames).c_str());
    NSLog(@"ios32: metal: census drawn /frame%s", profileHistogram(w.drawn_hist, w.frames).c_str());
    NSLog(@"ios32: metal: census lost %llu draws in %llu frames (session %llu, by reason%s); "
          @"passes/frame max %d, %llu frames reopened one; colour cleared max %d a frame, "
          @"%llu frames twice, %llu by quad; %llu frames flushed mid-frame; %llu frames the "
          @"layer had no drawable; %llu presents had nothing to present; thin frames "
          @"(under a quarter of the median): %llu the guest issued, %llu that reached the "
          @"GPU; emptiest was present %llu -- issued %d, drew %d, passes %d, clears %d",
          (unsigned long long)w.lost, (unsigned long long)w.lossy_frames,
          (unsigned long long)named, losses.c_str(), w.max_passes,
          (unsigned long long)w.reopened_frames, w.max_clears,
          (unsigned long long)w.twice_cleared_frames, (unsigned long long)w.quad_clears,
          (unsigned long long)w.flushed_frames, (unsigned long long)w.no_drawable_frames,
          (unsigned long long)w.blind_frames, (unsigned long long)w.thin_issued,
          (unsigned long long)w.thin_drawn, (unsigned long long)w.worst_present,
          w.worst_issued, w.worst_drawn == INT_MAX ? 0 : w.worst_drawn, w.worst_passes,
          w.worst_clears);
    // The line the upload path is read off. `ordered` is a write into a texture
    // draws already encoded were going to sample, put on the GPU's timeline
    // through a buffer instead of waited for -- every one of these was a commit
    // and a waitUntilCompleted on the main thread before writeTexture existed,
    // so for a guest playing a film it is three or four full GPU round trips a
    // movie frame that are no longer being made. `unordered` is one that had no
    // command buffer to be placed in, which the stall did nothing about either.
    NSLog(@"ios32: metal: census texture writes: %llu in place, %llu into a renamed "
          @"texture, %llu ordered through a buffer, %llu unordered; retained backing: "
          @"%llu screen copies made, %llu a clear made unnecessary",
          (unsigned long long)w.tex_direct, (unsigned long long)w.tex_renamed,
          (unsigned long long)w.tex_blit, (unsigned long long)w.tex_racy,
          (unsigned long long)w.restores, (unsigned long long)w.restores_skipped);
    s.census_window = FrameProfile();
}

// Rolls the frame just finished into both windows, and prints when the short
// one is full. Per frame rather than per draw, and a whole window apart rather
// than a line each, because a device log with a line a frame in it is a log
// nobody reads -- and because a window is what catches an episode: two seconds
// of flicker is sixty frames, which moves a 512-frame window and does not move
// a session total.
//
// `blind` is a present the guest made with no drawable in hand: nothing went to
// the display at all, and stats.presents does not move for it either, so
// without this the frame would simply not exist in any count.
void censusFrame(bool blind) {
    State& s = S();
    // The median of every frame before this one, which is what makes the
    // threshold a running one -- and held back until there are enough frames
    // behind it to mean anything, so that the first frames of a session, which
    // are a title screen and not gameplay, do not decide what counts as thin.
    const double median = profileMedian(s.census_session.issued_hist, s.census_session.frames);
    const double thin = s.census_session.frames > 64 ? median / 4.0 : 0.0;
    const FrameExtras x = {s.frame_tex_direct, s.frame_tex_blit, s.frame_tex_racy,
                          s.frame_tex_renamed, s.frame_restores, s.frame_restores_skipped};
    profileAdd(s.census_session, s.frame_issued, s.frame_drawn, s.frame_void, s.frame_passes,
               s.frame_clears, s.frame_quad_clears, s.frame_flushes, s.frame_no_drawable,
               blind, s.stats.presents, thin, x);
    profileAdd(s.census_window, s.frame_issued, s.frame_drawn, s.frame_void, s.frame_passes,
               s.frame_clears, s.frame_quad_clears, s.frame_flushes, s.frame_no_drawable,
               blind, s.stats.presents, thin, x);
    s.frame_issued = s.frame_drawn = s.frame_void = 0;
    s.frame_passes = s.frame_clears = s.frame_quad_clears = 0;
    s.frame_flushes = s.frame_no_drawable = 0;
    s.frame_tex_direct = s.frame_tex_blit = s.frame_tex_racy = 0;
    s.frame_tex_renamed = 0;
    s.frame_restores = s.frame_restores_skipped = 0;
    // IOS32_METAL_DIAG=census=N reports every N frames instead of every 512. A
    // window of 512 is about seventeen seconds at thirty frames a second, which
    // is the cadence the rest of the heartbeat already prints at; a shorter one
    // is for standing over the device watching for the flicker to start.
    static const long every = [] {
        const char* v = getenv("IOS32_METAL_DIAG");
        const char* q = v ? strstr(v, "census=") : nullptr;
        const long n = q ? atol(q + 7) : 0;
        return n > 0 ? n : 512;
    }();
    if ((long)s.census_window.frames >= every) reportFrameCensus("last window");
}
