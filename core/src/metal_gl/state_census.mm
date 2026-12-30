// Part of core/src/metal_gl.mm: the state a context keeps, and the per-frame census.
// ------------------------------------------------------------------ state

// An autorelease pool of this side's own, for the length of a scope.
//
// Metal answers most of what a frame is made of autoreleased: the layer's next
// drawable, a queue's command buffer, a pass descriptor, every encoder, a
// texture descriptor, and whatever a commit or a present leaves behind them.
// The pool those go into is the calling thread's innermost, and GL is called
// from whichever thread the guest draws on. On the main thread that is the run
// loop's, emptied every turn. On a thread of the guest's own it is the one
// pool the thread's whole life runs inside (see hostedThreadMain in the
// bridge), which is emptied when the thread ends: a guest that renders from a
// thread of its own kept every frame's command buffers, and all they
// reference, until it was closed -- tens of gigabytes in a few minutes.
//
// So nothing here is left to the caller's pool. Every Metal call that answers
// an autoreleased object is made inside `@autoreleasepool` or in a scope that
// declares one of these first, and what has to outlive the scope is retained
// explicitly, as it always was. tests/checks/graphics.py reads the file for
// exactly that. A struct and not only the statement, so that a function can
// be given one in a line: the functions that need it are long, several are
// read as text by the checks, and all of them leave by many returns.
extern "C" void* objc_autoreleasePoolPush(void);
extern "C" void objc_autoreleasePoolPop(void* mark);
struct LocalPool {
    void* const mark = objc_autoreleasePoolPush();
    LocalPool() = default;
    ~LocalPool() { objc_autoreleasePoolPop(mark); }
    LocalPool(const LocalPool&) = delete;
    LocalPool& operator=(const LocalPool&) = delete;
};

// How many of the command buffers and drawables this side took are still
// alive, whoever holds them: counted up where one is taken and down when it is
// deallocated (see Ios32MetalLiveTally). A handful when all is well -- the
// frames in flight and the one being encoded -- and a number that climbs with
// the frame count when something is keeping them. Said on the "metal:" line.
std::atomic<int64_t> g_live_command_buffers{0};
std::atomic<int64_t> g_live_drawables{0};
char g_live_tally_key;

void countLive(id obj, std::atomic<int64_t>& live) {
    if (!obj) return;
    Ios32MetalLiveTally* tally = [[Ios32MetalLiveTally alloc] init];
    tally->live_ = &live;
    live.fetch_add(1, std::memory_order_relaxed);
    // A drawable the layer hands out a second time has its old tally replaced,
    // which counts it down as this counts it up.
    objc_setAssociatedObject(obj, &g_live_tally_key, tally, OBJC_ASSOCIATION_RETAIN);
    [tally release];
}

// Has a command buffer say how long the GPU spent on it, when it has: called
// in front of every commit in this backend, so that what the launcher's
// system information calls the GPU is every buffer this process committed and
// nothing else (ios32/gpu_time.h).
//
// One relaxed load when the readout is off, and no handler at all: nothing is
// measured that nobody is reading. When it is on, a block is copied here and
// called on one of Metal's threads when the buffer has completed, where it
// reads the two times Metal kept and hands them on.
void noteGpuTimeOf(id<MTLCommandBuffer> cmd) {
    if (!g_gpu_time.wanted()) return;
    [cmd addCompletedHandler:^(id<MTLCommandBuffer> done) {
        g_gpu_time.note(done.GPUStartTime, done.GPUEndTime);
    }];
}

// The process's one count of its command buffers; see ios32/gpu_work.h. Never
// destroyed: Metal's threads call the handlers of buffers still in flight when
// the process ends.
GpuWork& gpuWork() {
    static GpuWork* const work = new GpuWork;
    return *work;
}

// A command buffer the GPU gave up on: it took too long, there was no memory for
// it, or the app was in the background. What it was to draw, copy or count is
// missing, and GL has no word for that, so the log has: a black picture or a query
// that saw nothing looks like the renderer's own mistake otherwise. Said as often as
// their number doubles, because an app can lose every frame it draws.
std::atomic<uint64_t> g_buffers_given_up{0};

void noteIfGivenUp(id<MTLCommandBuffer> ended) {
    if (ended.status != MTLCommandBufferStatusError) return;
    const uint64_t n = ++g_buffers_given_up;
    if (n & (n - 1)) return;
    NSLog(@"ios32: the GPU gave up on a command buffer (%llu so far): %@ %ld, %@", (unsigned long long)n,
          ended.error.domain, (long)ended.error.code, ended.error.localizedDescription);
}

// Counts a command buffer as begun and has it say when it has finished,
// whichever way it goes. Called where one is made, for every one with work of the
// guest's in it that may still be unfinished when a fence is asked: the mipmaps
// and the readback that have a buffer of their own are waited for where it is
// committed. Answers its number, 0 for no buffer.
uint64_t beganWork(id<MTLCommandBuffer> cmd) {
    if (!cmd) return 0;
    auto buffer = std::make_shared<const GpuWork::Buffer>(gpuWork());
    [cmd addCompletedHandler:^(id<MTLCommandBuffer> ended) {
        noteIfGivenUp(ended);
        buffer->finished();
    }];
    return buffer->number();
}

struct Tex {
    id<MTLTexture> tex = nil;
    int w = 0, h = 0;
    int max_level = 0;
    MTLPixelFormat fmt = MTLPixelFormatRGBA8Unorm;
    // The GL base format the image was given, which the pixel format alone no
    // longer says: GL_LUMINANCE and GL_ALPHA are both one byte a texel and both
    // R8Unorm, and they are read as (r,r,r,1) and (1,1,1,r). Kept so that a
    // sub-image can be refused when it names the other one -- GL requires the
    // format to match, and here a mismatch would not be a rejected upload but a
    // wrong picture -- and so that a texture re-made for any reason gets its
    // swizzle back. See pixelLayout.
    GLenum base = GL_RGBA;
    GLenum minf = GL_NEAREST_MIPMAP_LINEAR, magf = GL_LINEAR;
    GLenum wraps = GL_REPEAT, wrapt = GL_REPEAT;
    // GL_TEXTURE_MAX_LEVEL_APPLE as the guest set it, which is the last level
    // a mipmapped filter reads (APPLE_texture_max_level); GL's default is 1000.
    // And GL_TEXTURE_MAX_ANISOTROPY_EXT, up to the 2 GL_MAX_TEXTURE_MAX_
    // ANISOTROPY_EXT says. Both are the sampler's; see samplerFor.
    GLint max_level_param = 1000;
    GLfloat max_anisotropy = 1.0f;
    id<MTLSamplerState> smp = nil;
    bool smp_dirty = true;
    // Whether the guest has given this name an image, which is not the same
    // question as whether `tex` is here: `tex` only exists when Metal is the
    // backend, and the ES 1.1 shim has to ask this whichever backend is
    // answering. See the texture bookkeeping below metalGlReset's comment and
    // metalGlUnitTextureHasImage.
    bool has_image = false;
    // The base format the guest named when it gave level zero its image, for
    // ES 1.1's texture environment. Not `base` above, which says how the
    // pixels were stored and has GL_RGB down as GL_RGBA; and kept on both
    // backends, as has_image is. See metalGlUnitTextureBaseFormat.
    GLenum env_base = GL_RGBA;
    // Whether a bind has made the name a texture. glGenTextures only reserves
    // one, and until it is bound glIsTexture says it is not a texture; see
    // ios32_glIsTexture.
    bool bound = false;
    // A cube map, allocated as six slices and sampled through a texturecube.
    // Fixed by the bind that first names the target; see noteBindTexture.
    bool cube = false;
    // Which of the six faces have been given an image, one bit each in GL's
    // face order. A cube map is complete at 0x3f and not before.
    uint32_t faces = 0;
    // A depth texture (GL_OES_depth_texture), made by a glTexImage2D of
    // GL_DEPTH_COMPONENT: the depth-and-stencil format every pass here uses, so
    // that it can be a framebuffer's depth attachment, and read by a shader
    // as a sampler2DShadow or as a plain sampler2D. See ios32_glTexImage2D.
    bool depth = false;
    // What a plain sampler2D is handed when `tex` is a depth texture: a view
    // of it that answers (d, d, d, 1), and the texture it is a view of. See
    // depthAsLuminance.
    id<MTLTexture> depth_view = nil;
    id<MTLTexture> depth_view_of = nil;
    // The PVRTC format of a texture that was decoded on this side and holds
    // RGBA8, or zero: a shape Metal will not make as PVRTC. Its later levels
    // arrive compressed too, one call each, and have to go the same way. See
    // ios32_glCompressedTexImage2D.
    GLenum pvrtc_decoded = 0;
    // The levels glTexStorage2D gave it, all it will ever have, or zero for a
    // texture whose images may still be given anew.
    GLsizei storage_levels = 0;
    // The frame whose draws last sampled this texture, or zero. A frame is
    // only encoded when it is drawn and only runs once it has been committed
    // and the GPU has got to it, so an upload that writes the same memory in
    // the meantime changes what those draws read; see ios32_glTexImage2D.
    uint64_t sampled_frame = 0;
    // Levels above zero that came before the level zero they belong to. GL
    // takes a texture's levels in any order, and a Metal texture is made by
    // the size and the format of its level zero; see keepTheLevel.
    struct Kept {
        GLenum target;
        GLint level;
        GLsizei w, h;
        GLenum compressed;  // the compressed format it was given in, or zero
        MTLPixelFormat fmt;
        GLenum base;
        int bytes_per_row;
        std::vector<uint8_t> bytes;
    };
    std::vector<Kept> kept;
    // The frame in which a level above zero was last written to what `tex` is
    // now. A level zero given in that frame ends a chain given smallest
    // first, and is written beside those levels, not into a new texture.
    uint64_t levels_frame = ~0ull;
    // A view of a pixel buffer's IOSurface rather than storage of its own;
    // see metalGlTextureFromPixelBuffer. Never swapped for a fresh texture,
    // which would leave the buffer behind.
    bool external = false;
};

struct Buf {
    id<MTLBuffer> buf = nil;
    uint32_t size = 0;
    // What glBufferData was told, kept only so glGetBufferParameteriv can say
    // it back. Nothing here acts on it: a Metal buffer of the default storage
    // mode is shared memory whatever the guest calls its usage.
    GLenum usage = 0x88E4;  // GL_STATIC_DRAW
    // glMapBufferRange's bookkeeping. A Metal buffer made with the default
    // storage mode on this platform is shared memory, so the mapping itself is
    // [buf contents] + offset and needs nothing kept; what has to be kept is
    // that the buffer *is* mapped, because GL says a second map and a draw that
    // reads a mapped buffer are both errors, and glUnmapBuffer on a buffer
    // nobody mapped is one too.
    bool mapped = false;
    GLintptr map_offset = 0;
    GLsizeiptr map_length = 0;
    GLbitfield map_access = 0;
};

// A renderbuffer's storage. GL keeps renderbuffers apart from textures because
// one can be sampled and the other cannot; Metal draws no such line, so both
// are textures here and the difference survives only as a name.
struct Rbo {
    id<MTLTexture> tex = nil;
    int w = 0, h = 0;
    bool depth = false;
    // The internal format glRenderbufferStorage was given, for GL_DEPTH_BITS
    // and GL_STENCIL_BITS: every depth renderbuffer here is the one
    // depth-and-stencil format, and what the guest asked for is what it is
    // told it has. Zero for the drawable's.
    GLenum internal = 0;
    // Set by -renderbufferStorage:fromDrawable:. Such a renderbuffer has no
    // texture of its own -- what it stands for is whichever drawable the layer
    // hands out this frame, and that is not known until the frame begins.
    bool drawable = false;
    // And which layer's: a process can have more than one GL view, each with
    // its own context and storage. See followTheBoundDrawable.
    const void* layer = nullptr;
    // APPLE multisample storage, whose rows are the drawable's way up so that
    // the resolve is a straight blit; see rt_top_down.
    bool top_down = false;
};

// What a framebuffer draws into, held by name rather than resolved on the spot:
// GL lets a texture be attached before it has storage and given new storage
// afterwards, and the attachment is meant to follow both times.
struct Fbo {
    GLuint color_tex = 0, color_rbo = 0;
    GLuint depth_tex = 0, depth_rbo = 0;
    // A renderbuffer attached at GL_STENCIL_ATTACHMENT alone. Nothing draws
    // through it -- the stencil is the depth texture's, which every pass has
    // -- and it is kept only so that GL_STENCIL_BITS says the guest gave one.
    GLuint stencil_rbo = 0;
    GLint color_level = 0;
    // Depth for a framebuffer the guest gave none. Metal insists a pass and
    // every pipeline drawn in it agree about the depth format, and each one
    // here is built for the one format there is; a private buffer nothing ever
    // reads is cheaper than a second set of pipelines that differ in nothing
    // else.
    id<MTLTexture> implicit_depth = nil;
    // And colour for one given only a depth texture, which is what a shadow
    // map's framebuffer is. GL calls that complete and draws nothing but depth
    // into it; a pipeline here always has a colour attachment, so the colour
    // goes into this and nobody reads it. See resolveTarget.
    id<MTLTexture> implicit_color = nil;
    // The guest attached a texture no pass can be opened against; see
    // glFramebufferTexture2D. Until it attaches something else, the
    // framebuffer answers incomplete.
    bool color_unrenderable = false;
};

struct Shader {
    GLenum type = 0;
    std::string src;
};

// One entry per element of each active uniform, laid out when the program
// links (see linkProgram). GL locations are opaque integers the guest keeps,
// so they are indices into this.
struct Loc {
    int uniform = 0;   // index into GlslProgram::uniforms
    int element = 0;   // array subscript, 0 when not an array
    int column = 0;    // of a matrix, which has a location for each
};

// One texture a draw has to bind: the sampler uniform, and the Metal slot of
// the element of it the program reads. A sampler that is not an array has one;
// an array has one for each element a shader reads and none for the rest,
// which the translator declares and nothing samples. Putting the unit's
// texture behind those would be a bind a draw for nothing, and a stand-in
// texture counted as missing wherever the guest never set the unit at all.
struct SamplerSlot {
    int uniform = 0;   // index into GlslProgram::uniforms
    int slot = 0;      // Metal texture/sampler index, and index into sampler_unit
};

// One attribute location a program's vertex stage is fed at, and how many floats
// it reads there. An attribute is one of these and a matrix one for each column
// -- a column has a pointer, a constant and a divisor of its own, and GL knows
// no matrix in any of them. Two attributes at one location, which the guest can
// bind, are one, as wide as the wider.
struct VertexInput {
    int location = 0;
    int components = 4;
};

struct Prog {
    GLuint vs = 0, fs = 0;
    std::map<std::string, int> bound_attribs;
    GlslProgram t;
    std::vector<VertexInput> inputs;  // what a draw gathers; settled at the link
    id<MTLFunction> vfn = nil, ffn = nil;
    std::vector<uint8_t> udata;
    std::vector<Loc> locs;
    std::vector<int> sampler_unit;  // Metal sampler slot -> GL texture unit
    std::vector<SamplerSlot> sampler_slots;  // what a draw binds; settled at the link
    bool linked = false;
    std::string log;
    // Whether any of the uniforms is a sampler, which every draw used to work
    // out for itself by walking the list. Settled at the link, where the list is
    // settled.
    bool has_sampler = false;
    // How many times the guest has written a uniform, and which upload of the
    // block the scratch ring is holding. GL keeps uniforms in the program and
    // lets them stand across draws, so a sprite batch is dozens of draws over
    // one unchanged block -- and each of them was copying it into a fresh slice
    // and telling the encoder about the new address. See drawCommon.
    //
    // `ubuf` is not retained and is only ever compared and rebound. It is a
    // slice of the frame's own scratch, which is alive until the frame has run,
    // and `ubuf_epoch` is what stops it outliving the frame: resetScratch bumps
    // the epoch, and the same bytes are then somebody else's.
    uint64_t udata_gen = 1;
    id<MTLBuffer> ubuf = nil;
    uint32_t uoff = 0;
    uint64_t ubuf_gen = 0, ubuf_epoch = 0;
};

struct Attrib {
    bool enabled = false;
    int size = 4;
    GLenum type = GL_FLOAT;
    bool normalized = false;
    int stride = 0;
    const uint8_t* ptr = nullptr;  // host pointer, or a buffer offset
    GLuint buffer = 0;
    // How many instances one element of the array is for (glVertexAttribDivisor),
    // and 0 for an array that has an element for each vertex. The array's own,
    // so a vertex array object keeps it with the rest.
    GLuint divisor = 0;
    // What every vertex reads while the array is switched off, which is a piece
    // of GL state in its own right and not a default. (0,0,0,1) is what GL
    // starts it at, and is what an attribute nobody has ever mentioned holds.
    float constant[4] = {0.0f, 0.0f, 0.0f, 1.0f};
};

// A vertex array object: the whole set of attribute pointers, plus the element
// array binding, so that one bind puts them all back.
//
// This is the piece of ES 3.0 that had a *wrong* answer here rather than none.
// gles_bridge.mm answered glGenVertexArraysOES with a counter and
// glBindVertexArrayOES with nothing at all, on the argument that a guest given
// zero names would conclude the extension was broken. That argument holds only
// for a guest that re-specifies its pointers after every bind; a guest that
// records them once and then relies on the bind -- which is the entire point of
// the object, and what Unity's GLES3 device does per draw -- gets whichever
// attribute set was last written, which is somebody else's geometry.
//
// GL says the array buffer binding is *not* part of this. It is read at
// glVertexAttribPointer and captured into the attribute; the element array
// binding is part of the object and is put back by a bind.
struct Vao {
    Attrib attribs[16];
    GLuint element_buffer = 0;
};

// GL carries a second set of factors and a second equation for the alpha
// channel, and glBlendFunc is defined as setting both sets at once. Keeping
// them apart from the start costs three comparisons and is the only thing that
// lets the separate spellings mean anything later.
struct Blend {
    bool on = false;
    GLenum src = GL_ONE, dst = GL_ZERO, eq = GL_FUNC_ADD;
    GLenum src_a = GL_ONE, dst_a = GL_ZERO, eq_a = GL_FUNC_ADD;
    bool operator<(const Blend& o) const {
        return std::tie(on, src, dst, eq, src_a, dst_a, eq_a) <
               std::tie(o.on, o.src, o.dst, o.eq, o.src_a, o.dst_a, o.eq_a);
    }
};

// The one depth/stencil format this backend uses; see makeDepth.
constexpr MTLPixelFormat kDepthStencilFormat = MTLPixelFormatDepth32Float_Stencil8;

// One face's stencil state. GL keeps two of these and lets a guest set them
// together or apart; Metal keeps two as well, so the pair maps across without
// anything having to be decided here.
struct StencilFace {
    GLenum func = GL_ALWAYS;
    GLuint read_mask = 0xFFFFFFFFu;
    GLuint write_mask = 0xFFFFFFFFu;
    GLenum sfail = GL_KEEP, zfail = GL_KEEP, zpass = GL_KEEP;
    bool operator<(const StencilFace& o) const {
        return std::tie(func, read_mask, write_mask, sfail, zfail, zpass) <
               std::tie(o.func, o.read_mask, o.write_mask, o.sfail, o.zfail, o.zpass);
    }
};

// The depth and stencil state a draw runs under, which Metal bakes into one
// object and GL sets a piece at a time. The reference value is deliberately
// *not* here: Metal sets it on the encoder rather than in the state object, so
// a guest that changes only the reference between two draws would otherwise
// build a second state object for no reason -- and a guest's mask draws can do
// exactly that.
struct DepthKey {
    bool test = false;
    bool write = true;
    GLenum func = GL_LESS;
    bool stencil = false;
    StencilFace front, back;
    bool operator<(const DepthKey& o) const {
        return std::tie(test, write, func, stencil, front, back) <
               std::tie(o.test, o.write, o.func, o.stencil, o.front, o.back);
    }
};

struct PipeKey {
    GLuint program = 0;
    Blend blend;
    // One bit per channel, red lowest. GL treats the colour write mask as
    // another switch on the encoder; Metal bakes it into the pipeline, so it
    // has to be part of what a pipeline is looked up by.
    uint8_t color_mask = 0xF;
    // Metal will not let a pipeline draw into an attachment of a format it was
    // not built for, and the drawable stores blue first where a texture drawn
    // into stores red first -- so the same program rendering to the screen and
    // to a texture is two pipelines, and the format is what tells them apart.
    MTLPixelFormat color_format = MTLPixelFormatBGRA8Unorm;
    // One bit per attribute read an instance at a time rather than a vertex at
    // a time, which is the vertex descriptor's to say. See describeVertices.
    uint16_t instanced = 0;
    bool operator<(const PipeKey& o) const {
        if (program != o.program) return program < o.program;
        if (instanced != o.instanced) return instanced < o.instanced;
        if (color_mask != o.color_mask) return color_mask < o.color_mask;
        if (color_format != o.color_format) return color_format < o.color_format;
        return blend < o.blend;
    }
};

// The pipeline a clear is drawn through when a load action cannot express it.
// See clearWithQuad: no program of the guest's is involved, so the format and
// the write mask are the whole of what one is distinguished by.
struct ClearPipeKey {
    MTLPixelFormat color_format = MTLPixelFormatBGRA8Unorm;
    uint8_t color_mask = 0xF;
    bool operator<(const ClearPipeKey& o) const {
        if (color_format != o.color_format) return color_format < o.color_format;
        return color_mask < o.color_mask;
    }
};

// What the open render encoder has already been told.
//
// A Metal render command encoder keeps whatever the last draw set, exactly as a
// GL context does, and this file was setting all of it again on every draw:
// pipeline, depth state, winding, cull mode, depth bias, and a texture and a
// sampler at both stages for every sampler the program declares. Thirteen calls
// into the driver for a draw that differs from the one before it in a vertex
// buffer.
//
// Filtering that is most of what a GL driver's draw-time work *is*, and it is
// the thing this backend was doing that the driver it is measured against does
// not. A guest's busy frames can issue about two hundred draws, nearly all of
// them the same program with the same blend mode over the same atlas.
//
// Emptied whenever an encoder is made -- a new one has been told nothing -- and
// whenever clearWithQuad has been through, because a quad clear draws with state
// of its own and leaves it behind. The pointers are never dereferenced and are
// only ever compared: a resource bound on an encoder is retained by Metal until
// the command buffer has run, so an address that is still in this table is an
// address that has not been handed to anything else.
struct EncCache {
    id<MTLRenderPipelineState> pso = nil;
    id<MTLDepthStencilState> dss = nil;
    id<MTLTexture> ftex[16] = {nil};
    id<MTLSamplerState> fsmp[16] = {nil};
    id<MTLTexture> vtex[16] = {nil};
    id<MTLSamplerState> vsmp[16] = {nil};
    id<MTLBuffer> ubuf = nil;
    uint32_t uoff = 0;
    bool ubuf_set = false;
    MTLWinding wind = (MTLWinding)~0u;
    MTLCullMode cull = (MTLCullMode)~0u;
    float bias = 0.0f, slope = 0.0f;
    bool bias_set = false;
    float blend_color[4] = {0, 0, 0, 0};
    bool blend_color_set = false;
    uint32_t stencil_ref = 0, stencil_ref_back = 0;
    bool ref_set = false;
    // Which glBeginQuery's samples the encoder is counting, by State::Query's
    // number for it, and 0 for none. See countSamples.
    uint64_t counting = 0;
};

// Scratch memory for a frame's vertex and uniform data. Metal reads it after
// the call returns, so it cannot be reused until the GPU is finished with it;
// three sets in rotation, gated by a semaphore, is the usual answer and is
// enough for a renderer that presents once per frame.
constexpr int kFramesInFlight = 3;

struct Scratch {
    id<MTLBuffer> buf = nil;
    uint32_t used = 0;
    uint32_t size = 0;
};

// ------------------------------------------------------ the per-frame census
//
// A guest's picture can alternate between its scene and a nearly black screen
// that keeps a few overlay elements, and the explanations that come first all
// assume the frame was drawn and then lost, or shown at the wrong time.
//
// The half nobody has measured is the other one. Either the guest issues fewer
// draws on the black frames, or it issues the same draws and this side does not
// encode them. That is one number against another, per frame: how many draws
// the guest asked for, and how many reached the GPU. The two histograms this
// prints are that comparison, and they are printed one above the other so the
// answer is the shape of two lines rather than an argument about a total.
//
// Everything here is counted whether or not anybody is looking: an intermittent
// fault that needs an environment variable set is a fault that will be met
// again on a device where it was not. The cost is one increment per draw and
// about thirty per frame.
enum LossReason {
    kLostNoPass,    // ensureEncoder said no: the layer had no drawable to give
    kLostNoProg,    // no linked program was bound when the draw arrived
    kLostNoPipe,    // the pipeline state would not build
    kLostNoMemory,     // the frame's scratch buffer could not be grown
    kLostNoIndex,   // an indexed draw's element buffer was missing or unreadable
    kLostCount,
};
const char* const kLossName[kLostCount] = {"nopass", "noprog", "nopipe", "nomem", "noindex"};

// Doubling buckets. Two draw counts a guest can alternate between -- about
// 42 a frame and about 210 -- fall in different buckets, and there is room
// under both for a frame that drew nothing but its overlay, which is the frame
// the whole search is about.
constexpr int kProfileBuckets = 12;
const char* const kProfileBucketName[kProfileBuckets] = {
    "0", "1", "2-3", "4-7", "8-15", "16-31", "32-63", "64-127",
    "128-255", "256-511", "512-1023", "1024+"};
const int kProfileBucketLow[kProfileBuckets] = {0, 1, 2, 4, 8, 16, 32, 64, 128, 256, 512, 1024};
const int kProfileBucketSpan[kProfileBuckets] = {1, 1, 2, 4, 8, 16, 32, 64, 128, 256, 512, 1};

int profileBucket(int n) {
    if (n <= 0) return 0;
    int b = 1;
    while (b + 1 < kProfileBuckets && n >= kProfileBucketLow[b + 1]) ++b;
    return b;
}

// One window of frames, and the same shape is used for the session.
struct FrameProfile {
    uint64_t frames = 0;
    uint64_t issued = 0, drawn = 0, lost = 0, voided = 0;
    uint32_t issued_hist[kProfileBuckets] = {0};
    uint32_t drawn_hist[kProfileBuckets] = {0};
    int issued_min = INT_MAX, issued_max = 0;
    int drawn_min = INT_MAX, drawn_max = 0;
    int max_passes = 0, max_clears = 0;
    uint64_t reopened_frames = 0, twice_cleared_frames = 0, quad_clears = 0;
    uint64_t flushed_frames = 0, no_drawable_frames = 0, blind_frames = 0;
    // Texture writes by the arm writeTexture took, and the full-screen copies
    // retained backing asked for against the ones a clear made unnecessary.
    // Both pairs are here to say whether a change made on this side is the
    // change the device is running: `tex_blit` standing where a stall used to
    // be, and `restores_skipped` standing where a whole-screen blit used to be.
    uint64_t tex_direct = 0, tex_blit = 0, tex_racy = 0, tex_renamed = 0;
    uint64_t restores = 0, restores_skipped = 0;
    uint64_t lossy_frames = 0;
    // Frames far below the running median, counted twice over: once on what the
    // guest asked for and once on what was encoded. The pair is the answer.
    // thin_issued alone means the guest drew less; thin_drawn running ahead of
    // it means the draws were made and lost.
    uint64_t thin_issued = 0, thin_drawn = 0;
    // The emptiest frame of the window and everything that decided it, because
    // a distribution says how often and never says which.
    int worst_drawn = INT_MAX, worst_issued = 0, worst_passes = 0, worst_clears = 0;
    uint64_t worst_present = 0;
};

struct State {
    id<MTLDevice> device = nil;
    // Whether `device` applies a texture descriptor's swizzle; see
    // textureSwizzleWorks. Decided once, with the device.
    bool swizzle = false;
    // Whether `device` hands a fragment function its colour attachment; see
    // readsItsColourAttachment. Decided once, with the device.
    bool reads_attachment = false;
    // The widest texture `device` takes; see maxTextureSize. Decided once,
    // with the device, and the smaller of the two until then.
    GLsizei max_texture_size = 8192;
    id<MTLCommandQueue> queue = nil;
    CAMetalLayer* layer = nil;
    // The other layers a renderbuffer of the guest's still stands for, and
    // what each was given, while `layer` is another one's. Each layer and
    // depth texture here is retained. See followTheBoundDrawable.
    struct KeptLayer {
        CGSize storage = CGSizeZero;
        CGFloat storage_scale = 0;
        int fb_w = 0, fb_h = 0;
        id<MTLTexture> depth = nil;
    };
    std::map<CAMetalLayer*, KeptLayer> kept_layers;

    id<CAMetalDrawable> drawable = nil;
    id<MTLCommandBuffer> cmd = nil;
    // The number `cmd` has in gpuWork(), and 0 before there was one. A fence or
    // a query whose own is no less than it is waiting for a buffer that nothing
    // has committed yet. See commitWhatIsWaitedFor.
    uint64_t cmd_work = 0;
    id<MTLRenderCommandEncoder> enc = nil;
    // The colour attachment the open pass was opened against, so that a
    // context whose own target is a different one can tell. Not retained: it
    // is compared and never used, and the pass holds its own reference for as
    // long as it is open. See ensureEncoder.
    id<MTLTexture> enc_color = nil;
    // What `enc` has already been told; see EncCache.
    EncCache encstate;
    id<MTLTexture> depth = nil;
    // What a draw samples when the texture it names has no image. Belongs to
    // the process rather than to a guest, like the device it is made from, so
    // metalGlReset leaves it alone.
    Tex incomplete;
    // And the cube-shaped one. A sampler's type is the pipeline's, so a
    // texturecube slot cannot be filled with the 1x1 texture2d above: Metal
    // refuses the mismatch rather than sampling something wrong, which would
    // lose the whole draw instead of one texture.
    Tex incomplete_cube;
    // And the depth-shaped one, for a sampler2DShadow with no depth texture
    // behind it: a depth2d slot takes nothing else. Cleared to the far plane,
    // so that a comparison against it says "lit".
    Tex incomplete_depth;
    dispatch_semaphore_t inflight = nullptr;
    Scratch scratch[kFramesInFlight];
    // Scratch buffers the ring has outgrown, waiting for the frame that may
    // still be reading them -- and for the draw that is still holding one. See
    // scratchAlloc, where releasing these inline freed a buffer the caller had
    // just been handed.
    std::vector<id<MTLBuffer>> retired_scratch;
    int frame = 0;
    // Counts presents. Never reused, unlike `frame`, so the distance between
    // two of them says how many frames ago something happened.
    uint64_t frame_seq = 1;
    // Draws so far in the frame being built, reset at each present. A draw's
    // position within its frame is the only stable way to name it across runs.
    int frame_draws = 0;
    // The same count over the untextured draws alone, which the terrain's
    // varying patch count does not disturb -- see drawCommon.
    int frame_flats = 0;

    // The census of the frame being built. See FrameProfile above: `issued` is
    // every glDrawArrays and glDrawElements the guest made, counted at the entry
    // point before anything here has had a chance to decline it; `drawn` is the
    // ones that reached the encoder. frame_draws above is neither -- it is the
    // index a diagnostic names a draw by, and it starts counting inside
    // drawCommon, past two of the ways a draw can end.
    int frame_issued = 0;
    int frame_drawn = 0;
    // Draws GL itself would have drawn nothing for -- an empty count, transform
    // feedback discard, a degenerate fan -- and the ones an IOS32_METAL_DIAG
    // switch removed on purpose. Held apart from the losses so that turning a
    // switch on does not make the instrument report a fault.
    int frame_void = 0;
    // Render passes opened this frame, and how many of them began by erasing the
    // colour attachment. A frame with two colour clears in it has drawn
    // something and then thrown it away, which is the one sequence that produces
    // a black screen with only the last few draws left on it.
    int frame_passes = 0;
    int frame_clears = 0;
    // See the draw counter: how many draws have gone into a texture rather
    // than onto the screen, over the whole session.
    uint64_t offscreen_draws = 0;
    // Colour clears drawn as a quad instead of loaded -- clearWithQuad, which is
    // the arm a scissored or masked clear takes.
    int frame_quad_clears = 0;
    // Commits made in the middle of a frame: glFinish, glFlush, and an upload
    // into a texture a draw already queued still has to read. The last of those
    // is the one the loader threads reach, so it is the one that moves under
    // load.
    int frame_flushes = 0;
    // Times the layer had no drawable to give this frame. ensureFrame gives the
    // semaphore count back and says no, the draw is dropped, and the next draw
    // asks again -- so a drawable that arrives late costs the front of the frame
    // and keeps the back of it.
    int frame_no_drawable = 0;
    // Texture writes this frame, by the arm writeTexture took. `direct` is a
    // plain replaceRegion into a texture nothing queued is reading, which is
    // what the real driver does and costs nothing extra. `blit` is one that had
    // to be ordered against draws already encoded and was, through a buffer.
    // `racy` is one that had to be and could not, for want of a command buffer
    // to put it in -- which is the arm the old flushCommands() also did nothing
    // in, so it is not new, but it had never been counted.
    //
    // These three are the evidence that the movie upload path stopped stalling.
    // Before this they would have read: blit 0, and one full GPU round trip for
    // every upload that blit now stands for.
    int frame_tex_direct = 0, frame_tex_blit = 0, frame_tex_racy = 0;
    // Staging for a texture write made between frames, and the command buffer
    // that last read it. Kept rather than allocated per upload: a movie is
    // three or four whole-plane uploads twenty times a second, and a buffer a
    // frame is churn of exactly the kind this pass exists to remove. Reused
    // only once Metal says the blit that read it has finished -- which for
    // uploads this small it always has by the next one.
    id<MTLBuffer> upload_stage = nil;
    id<MTLCommandBuffer> upload_stage_cmd = nil;
    // ...and one that covered the whole level, so the texture was renamed
    // instead and the write went in with nothing to order it against.
    int frame_tex_renamed = 0;
    // Full-drawable copies made for kEAGLDrawablePropertyRetainedBacking, and
    // the ones a colour clear made unnecessary. See ensureEncoder.
    int frame_restores = 0, frame_restores_skipped = 0;
    uint64_t lost[kLostCount] = {0};
    FrameProfile census_window, census_session;

    // Where in the guest the draw being issued returns to. Set by the bridge,
    // which is the only place the guest's registers exist.
    uint32_t draw_origin = 0;
    // Who answers how far a client-side array can be read; see
    // metalGlNoteClientExtent. Null leaves client arrays unbounded.
    MetalGlClientExtent client_extent = nullptr;
    const void* client_extent_ctx = nullptr;
    // Whether a render pass has been opened against the drawable since it was
    // taken. A drawable comes out of a pool of three and holds the picture
    // presented three frames ago, so a frame that draws only into a texture and
    // then presents puts that older picture back on the display -- which is not
    // what an EAGL colour renderbuffer would have done. Only reported, not
    // acted on: see metalGlPresent.
    bool drawable_touched = false;
    // This frame asked the layer for a drawable and was told no, so the whole
    // of it is given up rather than the half of it that arrives after the pool
    // refills. See ensureFrame.
    bool frame_lost = false;
    // A frame is open with no drawable in it: a pass into a texture or a
    // renderbuffer of the guest's own was asked for when there was no drawable
    // to be had. It holds a count of `inflight`, the scratch slot `frame` and
    // `cmd`, as a frame with a drawable does, and ends at the next commit of
    // `cmd` -- or a drawable joins it. See openOffscreenFrame.
    bool frame_offscreen = false;
    // What kEAGLDrawablePropertyRetainedBacking asks for: the colour
    // renderbuffer keeps what was in it after a present, so an app may draw
    // only what changed. A CAMetalLayer hands out a fresh drawable from a pool
    // of three instead, so the retention has to be built. See retained.
    bool retain_backing = false;
    // The last presented image, kept when the guest asked for retained
    // backing. Blitted into each new drawable before the frame's first pass
    // and back out of it at the present.
    id<MTLTexture> retained = nil;
    // ...where "before the frame's first pass" is where it is decided and not
    // where the drawable is taken. See ensureEncoder: a frame that opens with a
    // colour clear is a frame that throws the restored picture away, and the
    // copy is the size of the screen.
    bool restore_owed = false;

    std::map<GLuint, Tex> textures;
    std::map<GLuint, Buf> buffers;
    std::map<GLuint, Shader> shaders;
    std::map<GLuint, Prog> programs;
    std::map<GLuint, Rbo> renderbuffers;
    std::map<GLuint, Fbo> framebuffers;
    std::map<GLuint, Vao> vertex_arrays;
    // The names of each kind in use. GL keeps a namespace per kind of object
    // -- shaders and programs share one -- and a new sharegroup starts each
    // at 1, so an app's first texture is 1 whatever it generated before it.
    // Engines lean on that: one indexes a table of twenty rows by texture name.
    // One counter for every kind, carried across sessions, gave it textures 3
    // to 22 in its first session and 29 to 44 in its second; the rows past 20
    // are past the end of the object, and its writes landed on whatever was
    // next to it in the arena. See metalGlReset.
    //
    // And a deleted name is the next one handed out, the lowest first, as
    // the driver does it: asked on the simulator's OpenGL ES, framebuffer 1
    // and renderbuffers 1 and 2 deleted were framebuffer 1 and renderbuffers
    // 1 and 2 again, and a name bound without being generated was skipped.
    // A counter that only climbs gave a view that tears its framebuffer down in
    // -layoutSubviews and makes it again names its other code had never seen on
    // a device, and every one of its draws went into a colour target in a depth
    // format.
    // A name is in use from glGen* or a bind that made it an object until it
    // is deleted. Shaders and programs keep a counter: GL deletes one of
    // those only once nothing uses it, and a name freed early would answer
    // for a program still drawing.
    struct Names {
        std::set<GLuint> used;
        GLuint lowest_free = 1;  // nothing below this is free
        GLuint take() {
            GLuint n = lowest_free;
            while (used.count(n)) ++n;
            used.insert(n);
            lowest_free = n + 1;
            return n;
        }
        void note(GLuint n) { if (n) used.insert(n); }
        void give(GLuint n) {
            if (n && used.erase(n) && n < lowest_free) lowest_free = n;
        }
        void clear() { used.clear(); lowest_free = 1; }
    };
    Names texture_names, buffer_names, framebuffer_names, renderbuffer_names, vertex_array_names;
    GLuint next_program = 1;

    // The fences (glFenceSync), each the number gpuWork() has to have finished
    // up to for it to be signalled. By a counter that only climbs: the name the
    // guest holds is the bridge's to make, 32 bits wide, and this one is what
    // the bridge finds by it. See GlesBridge::syncs_.
    std::map<uintptr_t, uint64_t> syncs;
    uintptr_t next_sync = 1;

    // The occlusion queries. An object is here from its first glBeginQuery,
    // which is what makes a generated name one.
    struct Query {
        GLenum target = 0;
        // Of the glBeginQuery that last began it, counted across all of them
        // from 1: what an encoder is told it is counting for.
        uint64_t begun = 0;
        // Where Metal writes what passed: a word a render pass, because an
        // encoder counts for itself alone, each in a buffer it shares with
        // others and holds on to.
        struct Count {
            id<MTLBuffer> buffer = nil;
            uint32_t offset = 0;
        };
        std::vector<Count> counts;
        // The gpuWork() number of the buffer the last of them is written by.
        uint64_t work = 0;
    };
    std::map<GLuint, Query> queries;
    Names query_names;
    uint64_t queries_begun = 0;
    // The buffer the next words come out of, and how far into it they are. A
    // word is never handed out twice, so a query begun again cannot have what
    // the pass of its last time writes put into its new answer; the buffer goes
    // when the last query and pass that hold it do. None until a guest has begun
    // a query, and until then no pass is asked to count.
    id<MTLBuffer> query_counts = nil;
    uint32_t query_counts_used = 0;
    // The one the open pass writes into, compared and never used.
    id<MTLBuffer> enc_counts = nil;

    // What is left of GL's own state here is what a *sharegroup* shares.
    // Everything a context decides for itself -- the bindings, the pipeline
    // state, the viewport and the scissor -- is in GlContext; see the note
    // there for the guest that showed the difference.

    // The clear -- what was asked for, what it was asked with, and whether it
    // has happened yet -- is in GlContext. See the note there: it was here,
    // and with two contexts drawing, one of them took the other's clear.

    std::map<PipeKey, id<MTLRenderPipelineState>> pipelines;
    std::map<DepthKey, id<MTLDepthStencilState>> depth_states;

    // The quad a scissored or masked clear is drawn as -- clearWithQuad. These
    // belong to the process rather than to a session, like the device and the
    // incomplete texture above: the two functions name no guest program and the
    // pipelines hold no guest resource, so an app ending is not a reason to
    // compile the shader again for the next one.
    id<MTLFunction> clear_vfn = nil, clear_ffn = nil;
    bool clear_lib_tried = false;
    std::map<ClearPipeKey, id<MTLRenderPipelineState>> clear_pipelines;

    // The triangle a resolve is drawn as when its two framebuffers differ in
    // format or in row order -- copyByDraw. The process's for the same reason
    // the clear's are: no guest program and no guest resource. A pipeline is
    // one destination format and one of the two fragments (the rows kept, or
    // turned over).
    id<MTLFunction> resolve_copy_vfn = nil, resolve_copy_ffn[2] = {nil, nil};
    bool resolve_copy_lib_tried = false;
    std::map<std::pair<MTLPixelFormat, bool>, id<MTLRenderPipelineState>> resolve_copy_pipelines;

    GLenum error = GL_NO_ERROR;
    MetalGlStats stats;
    std::string version_string, renderer_string, vendor_string, extensions_string;
    // EXT_debug_label's labels, by the object's type and name, as the guest
    // set them; see ios32_glLabelObjectEXT. The objects' names start again
    // with a session, and so do these.
    std::map<std::pair<GLenum, GLuint>, std::string> labels;
    // The list an ES 1.1 context is given, which is the device's ES 1.1 list
    // as extensions_string is its ES 2.0 one; see metalGlEnable.
    std::string es1_extensions_string;

    int fb_w = 0, fb_h = 0;
    // The size -renderbufferStorage:fromDrawable: last gave the drawable, and
    // the layer's scale when it did, which are what the picture keeps until
    // the guest asks again. See ensureFrame.
    CGSize storage = CGSizeZero;
    CGFloat storage_scale = 0;
    // The viewport the last draw into the drawable used, and how many frames
    // in a row the guest has drawn portrait into a surface turned to its
    // window. See watchTheTurn.
    GLint drawn_vp_w = 0, drawn_vp_h = 0;
    // Of this frame's fixed-function draws into the drawable, how many were
    // made with a face-on projection that swaps the axes and how many with one
    // that does not.
    int ff_turned = 0, ff_flat = 0;
    const void* turn_layer = nullptr;
    int turn_frames = 0;
    bool turn_undone = false;
    // When the first of those frames was presented, and whether the main
    // queue has been asked to look again by itself: a guest that presents
    // only when its picture changes may not present again.
    double turn_since = 0;
    std::atomic<bool> turn_recheck{false};
    // The drawable's size when its view was given its old shape back. A guest
    // that sized its viewport from the renderbuffer it was told about keeps
    // asking for that size, and on the device it would have been told the
    // transpose; see applyViewportAndScissor.
    GLint turned_w = 0, turned_h = 0;
    // Set from the main thread when a view is given its old shape back: the
    // drawable follows the layer once, as storage given again would.
    std::atomic<bool> restorage_owed{false};
    // A put-back of the layer's scale and size is queued on the main thread.
    // See ensureFrame.
    std::atomic<bool> keep_pending{false};
    // Where the bound framebuffer draws, worked out from its attachments. The
    // drawable's size is fb_w/fb_h and stays that whatever is bound, because
    // that is what the guest is told when it asks the layer how big its screen
    // is; these are what the viewport is flipped around and what a pipeline is
    // built for, which after a bind may be something else entirely.
    id<MTLTexture> rt_color = nil;
    id<MTLTexture> rt_depth = nil;
    // A framebuffer the guest made and gave no depth: GL's depth test then
    // always passes and writes nothing, whatever GL_DEPTH_TEST says. The pass
    // has a depth attachment all the same -- see beginPass -- so the test is
    // taken out of the draw's state instead. See drawCommon.
    bool rt_depthless = false;
    int rt_w = 0, rt_h = 0;
    MTLPixelFormat rt_fmt = MTLPixelFormatBGRA8Unorm;
    bool rt_default = true;
    // Which way up the target's rows are: the drawable's top-down, a texture
    // attachment's GL order -- see the viewport in applyViewportAndScissor --
    // and an APPLE multisample renderbuffer's the drawable's, because what is
    // drawn into it is only ever copied into the drawable.
    bool rt_top_down = true;
    bool active = false;
    // What once() has already complained about. Here rather than inside it so
    // that metalGlReset can empty it: a message is worth one line per app, not
    // one per process. "the layer has no drawable" was said by the first
    // session that met it and by none of the others, which is exactly the
    // session anybody debugging a blank second app is reading.
    std::map<std::string, bool> said;
    // Bumped every time the frame's scratch ring is rewound, which is what
    // makes a slice of it something nobody may hold across a frame.
    uint64_t scratch_epoch = 1;
    std::vector<char> scratch_bytes;   // pixel conversion staging
    std::vector<float> vertex_staging;
    // And the attributes that step with the instance, a row for each.
    std::vector<float> instance_staging;
    // Where a triangle fan or a line loop is rewritten into the primitive Metal
    // has. Swapped with vertex_staging rather than copied back, so the two trade
    // buffers and neither ever allocates twice for the same size of draw.
    std::vector<float> fan_staging;
    std::vector<uint32_t> index_staging;
};

// Which of the guest's contexts have taken a drawable, so that a *new* guest
// surface can be told from the same one being rebuilt.
//
// It was a function-local `static id last` holding the last drawable, which
// is wrong twice over. Process-wide, so the first surface of every session
// after the first looked like a second one; and keyed on the drawable, so one
// app rebuilding its own layer -- which an app does whenever its view is laid
// out again -- looked like a second one too. Either way the fixed-function
// state was forgotten while the guest that set it was still running, and its
// matrices went with it, under both backends, with every GL call the guest made
// identical to a run that worked.
//
// Emptied by metalGlReset, which runs at the start of every session whichever
// renderer it chose.
std::set<const void*> g_contexts_with_a_drawable;

State& S() {
    static State s;
    return s;
}

// The half of GL's state a sharegroup does not share.
//
// An EAGL sharegroup shares *objects* -- textures, buffers, programs -- and
// nothing else. Which texture is bound to which unit, which unit is active and
// how the client's pixel rows are packed all live in the context, and a second
// context made with -initWithAPI:sharegroup: starts with its own copies. That
// is the entire point of the arrangement, and the documented way to upload a
// texture from a worker thread without disturbing the one that is drawing.
//
// All of it used to be in State, which is one struct for the process, and
// a guest that loads its textures on threads of its own makes that visible. Its
// loaders make a context in the sharegroup and then call glGenTextures,
// glBindTexture, glPixelStorei, glTexImage2D and glTexParameteri on it. With
// one shared copy that glBindTexture lands on the *render* thread's binding,
// and the render thread's next draw resolves its sampler through it, finds a
// texture the loader has not uploaded into yet, and is given opaque black --
// correctly for what it was told. One frame of the picture goes black and the
// next is right again: the picture flickers.
//
// Which is why the flicker is a Low Power Mode symptom rather than a slow-phone
// one. The two never run at once -- the turn sees to that -- so the only
// question is how often the loader is let *into* the middle of a frame, and
// that is decided by kGuestTurnOfferInterval, which is wall clock. Halve the
// clock and a frame takes twice as long in wall time and therefore yields the
// turn about twice as often, so twice as many loader cut-ins land between the
// render thread's glBindTexture and the draw that reads it.
//
// Keyed by context rather than by thread, because that is what GL says and
// because it is the conservative choice: an app with one context has one entry
// and behaves exactly as it did before this existed. The pointer is a name,
// never dereferenced, so nothing here holds a context alive.
struct GlContext {
    // Which framebuffer this context has bound. Per context and not per
    // sharegroup: a sharegroup shares the framebuffer *objects*, and which one
    // is bound is a choice each context makes for itself -- exactly like the
    // texture bindings below it.
    //
    // It was in State, and with two contexts drawing that is one binding for
    // both of them. A guest can have two: Unity's, which draws the game, and
    // GPUImage's, which draws each camera frame into a texture of its own and
    // reads it back. Whichever bound last decided where both of them drew, so
    // the readback came back empty about as often as not.
    GLuint bound_fbo = 0;
    // Whether framebuffer 0 is a drawable in this context. An EAGL context
    // has no default framebuffer: the screen is a renderbuffer the guest
    // attaches to a framebuffer it names. Zero stands for a drawable only
    // where this side put one there, which is a GLKView's -bindDrawable (see
    // Ios32GLKView), and it stays so for the context from then on, because a
    // guest reads GL_FRAMEBUFFER_BINDING after it and binds what it read.
    // See noFramebufferBound.
    bool fb0_is_drawable = false;
    // The read binding, which GL_READ_FRAMEBUFFER sets apart from the draw
    // one above: what a multisample resolve copies out of. See
    // ios32_glResolveMultisampleFramebufferAPPLE.
    GLuint read_fbo = 0;
    // The two hints an ES 2.0 context has, GL_GENERATE_MIPMAP_HINT and
    // OES_standard_derivatives' GL_FRAGMENT_SHADER_DERIVATIVE_HINT_OES, as the
    // guest set them: kept to be read back, and nothing else. See ios32_glHint.
    GLenum hint_mipmap = GL_DONT_CARE, hint_derivative = GL_DONT_CARE;
    GLuint unit_texture[16] = {0};
    // The cube map bound at each unit, which is a separate binding from the 2D
    // one: GL gives a unit one texture per target and the shader's sampler type
    // picks between them. A guest that binds a cube map has not unbound its 2D
    // texture, and the draw after it still samples the 2D one through every
    // sampler2D it declares.
    GLuint unit_cube[16] = {0};
    // The texture a unit holds while its binding is zero. Zero is not "no
    // texture" in ES: it names the context's default texture object for the
    // target, one for GL_TEXTURE_2D and one for GL_TEXTURE_CUBE_MAP, and that
    // object takes images and parameters and is sampled like any other. A
    // guest can upload its one picture with nothing bound and draw with it.
    // It is the context's and not the sharegroup's, which is why it is here
    // and not in State::textures, and it is one object whichever unit has zero
    // bound. Index 0 is the 2D one and index 1 the cube map; see unitTexture,
    // and releaseDefaultTextures for where their storage goes.
    Tex default_tex[2];
    int active_unit = 0;
    int unpack_alignment = 4;
    // GL_PACK_ALIGNMENT, which only glPixelStorei and glGetIntegerv read: the
    // one readback here writes four-byte pixels, whose rows are whole under
    // every alignment. Kept so that what the guest set is what it reads back,
    // and so that the four GL starts with is not the zero of a name nobody
    // answered.
    int pack_alignment = 4;

    // And the rest of what a context decides for itself, which used to be one
    // copy for the process.
    //
    // GL ES shares *objects* between the contexts of a sharegroup -- textures,
    // buffers, shaders, programs -- and shares none of the state that says
    // what to do with them. Which program is in use, whether blending is on
    // and with what factors, which channels are written, the depth and stencil
    // tests, the cull mode, the viewport, the scissor: every one of those is
    // per context, and every one of them was in State.
    //
    // A guest with two contexts drawing at once shows what that costs --
    // Unity's, which draws the game, and GPUImage's, which runs each camera
    // frame through a filter into a texture and reads the bytes back -- because
    // whichever of them set a piece of state last was the state the other one
    // drew with. The filter's draws were seen running with a colour mask of
    // 0x7, which GPUImage never sets and Unity does: alpha writes off, on a
    // draw whose whole output is a picture with an alpha channel, and the
    // readback came back opaque black.
    //
    // The defaults are GL's own, so a guest with one context -- which is
    // nearly all of them -- sees exactly what it saw before.
    Attrib attribs[16];
    GLuint array_buffer = 0;
    GLuint element_buffer = 0;
    GLuint bound_rbo = 0;
    // The occlusion query being counted, and its glBeginQuery's target: 0 for
    // none. One for the two targets there are, which GL lets be active only one
    // at a time.
    GLuint active_query = 0;
    GLenum active_query_target = 0;
    // Which vertex array object is bound. Zero is the default one, whose state
    // is `attribs` and `element_buffer` above -- so a bind to zero is not a
    // bind to nothing, it is a bind back to the state every ES 2.0 guest has
    // always used.
    GLuint bound_vao = 0;
    GLuint program = 0;
    Blend blend;
    uint8_t color_mask = 0xF;
    DepthKey depth_key;
    bool scissor_on = false;
    // ES 3.0's GL_RASTERIZER_DISCARD: everything up to and including the
    // transform feedback stage runs and nothing after it does, so no
    // fragment is produced. Kept here rather than ignored because
    // ios32_glEnable drops the capabilities it does not know silently, and
    // silently drawing what a guest asked not to be drawn is the exact
    // shape of the disagreement this file's differential harness exists to
    // catch. A guest may enable and disable it just once each.
    bool rasterizer_discard = false;
    bool cull_on = false;
    GLenum cull_face = GL_BACK;
    GLenum front_face = GL_CCW;
    bool polygon_offset_on = false;
    GLfloat polygon_offset_factor = 0.0f, polygon_offset_units = 0.0f;
    GLint viewport[4] = {0, 0, 0, 0};
    GLint scissor[4] = {0, 0, 0, 0};
    // glDepthRangef's near and far, applied through the viewport; glBlendColor's
    // constant, set on the encoder at each draw; and the sample coverage, kept
    // for glGet because there is no multisampling here to apply it to.
    GLfloat depth_range[2] = {0.0f, 1.0f};
    GLfloat blend_color[4] = {0.0f, 0.0f, 0.0f, 0.0f};
    GLfloat sample_coverage = 1.0f;
    bool sample_coverage_invert = false;
    // The stencil reference, which Metal sets on the encoder rather than
    // baking into a state object. Per context for the same reason the depth
    // key is.
    int32_t stencil_ref = 0;
    int32_t stencil_ref_back = 0;
    // What the guest was told it had set, though nothing is drawn by it: the
    // width of a line, which Metal draws one pixel wide, and three switches.
    GLfloat line_width = 1.0f;
    bool dither = true;
    bool alpha_to_coverage = false;
    bool coverage_on = false;

    // What glClear was asked for and has not happened yet, and the values it
    // was asked with. Metal only clears where a render pass begins, so a clear
    // is held until one does -- and *whose* clear it is matters as soon as
    // there are two contexts, because the pass that opens next may belong to
    // the other one.
    //
    // This was in State, one copy for the process, and a guest with two
    // contexts flickered for it. Unity clears and then draws; between the two,
    // GPUImage's camera thread opens a pass into its own 640x480 texture and
    // that pass took Unity's owed clear -- so the filter's texture was cleared
    // to Unity's colour and Unity's own pass opened with MTLLoadActionLoad over
    // whatever the drawable held from three presents ago. Every few seconds the
    // whole screen changed to something that was never drawn.
    //
    // glClearColor, glClearDepthf and glClearStencil are per-context state in
    // GL for the same reason everything else here is; the pending flags are
    // this file's way of deferring the operation they ask for, so they belong
    // to the context that asked.
    bool pending_clear_color = false, pending_clear_depth = false;
    bool pending_clear_stencil = false;
    double clear_rgba[4] = {0, 0, 0, 0};
    double clear_depth = 1.0;
    int32_t clear_stencil = 0;
    // And what the clear colour and depth were *when glClear was called*, which
    // is not the same thing. A clear held over used to read the live values at
    // pass-open time, so a guest that cleared to one colour and then set
    // another before its first draw was cleared to the second. The differential
    // harness runs into it head on: the target every case starts from is
    // cleared to black, and the case that follows sets its own clear colour
    // before drawing anything -- so the black clear came out in that colour,
    // over the whole attachment, and `clear-scissored` looked like a scissor
    // that had been ignored when the scissor was not the trouble.
    double pending_clear_rgba[4] = {0, 0, 0, 0};
    double pending_clear_depth_value = 1.0;
    uint32_t pending_clear_stencil_value = 0;
    // And the draw framebuffer it was asked of. glBindFramebuffer performs a
    // clear still owed before the binding moves, but not when the old target is
    // the drawable and there is none to be had -- no layer, or a frame given up
    // for want of one -- and then the clear stays owed. A pass into a texture
    // opens in the meantime (see openOffscreenFrame), and it must not take a
    // clear the guest asked of the screen: a render target the guest draws over
    // without clearing would come out in the screen's clear colour. So a pass
    // opens with the owed clear only on the framebuffer it was asked of. See
    // ensureEncoder.
    GLuint pending_clear_fbo = 0;
};

// The context each guest context has made current.
//
// +[EAGLContext setCurrentContext:] is a per-thread choice on the hardware --
// two threads hold two different contexts at once, which is the whole of what
// a loader thread is doing -- and the thread that makes it here is the
// *guest's*, not the host thread carrying it. Those are not the same: a guest
// thread is run by whatever host thread the pump or a queue hands it, and a
// guest queue's blocks are carried by a fresh host thread every time. A camera
// filter can be one block per frame, so keyed by host thread the record was
// cold on the first GL call of every frame and the fallback below answered with
// whichever context was made current last anywhere -- Unity's, in a frame
// GPUImage was drawing into its own framebuffer.
std::map<uint32_t, const void*> g_context_of_guest;
// Bumped whenever the map changes, so the per-host-thread cache in C() can
// tell that another context moved without looking the answer up again.
std::atomic<uint64_t> g_context_gen{1};

// The last context made current on any thread, and what a thread that has
// never made one of its own is answered with. Such a thread draws nothing at
// all on the hardware, so no app can depend on the distinction; falling back
// rather than giving it an empty context of its own is what keeps a guest that
// sets its context on the main thread and then uploads from another behaving
// exactly as it did here before.
const void* g_last_context = nullptr;

std::map<const void*, GlContext> g_contexts;

// Bumped by metalGlReset, which empties the map: a cached pointer into it does
// not survive that, and the count is how a cache finds out.
std::atomic<uint64_t> g_gl_session{1};

// Which guest is asking. Null between guests, and 0 is then as good a key as
// any: what it names is "whoever is running", and between guests nobody is.
uint32_t guestKey() {
    ios32::ObjCBridge* b = ios32::ObjCBridge::live();
    return b ? b->guestContextId() : 0;
}

void noteCurrentContext(const void* ctx) {
    const uint32_t guest = guestKey();
    // Said when the pairing changes, which is rare and is the whole of what
    // anybody needs from here: how many contexts this guest has, and which of
    // its threads is standing on which.
    //
    // Everything downstream of this -- the bindings, the pipeline state, the
    // framebuffer a draw lands in -- is keyed on the answer, and a census that
    // prints the answer without ever saying where it came from leaves one
    // reading unavailable: that a guest with two contexts is being treated as
    // a guest with one, because only one of them was ever made current on a
    // thread this side could see. Pass and readback lines that carry a single
    // context pointer for several guest identities cannot, alone, tell "it has
    // one context" from "the second one was never recorded and everybody is
    // getting the fallback".
    static std::map<uint32_t, const void*> said;
    auto it = said.find(guest);
    if (it == said.end() || it->second != ctx) {
        said[guest] = ctx;
        NSLog(@"ios32: metal: guest %#x makes context %p current (%zu guest%s "
              @"with a context of their own so far)",
              guest, ctx, said.size(), said.size() == 1 ? "" : "s");
    }
    // Unbinding is not binding, and it must not be recorded as one.
    //
    // A guest that means to leave the context it found writes
    //
    //     EAGLContext *was = [EAGLContext currentContext];
    //     [EAGLContext setCurrentContext:mine];
    //     ...
    //     [EAGLContext setCurrentContext:was];
    //
    // and `was` is now nil whenever that thread had not made one current --
    // which is the answer +currentContext gives since it stopped answering
    // process-wide. Stored, a nil is this guest's context, and C() then hands
    // it g_contexts[nullptr]: a GlContext with nothing in it, no program, no
    // framebuffer, no texture bindings, and every draw that follows lost. The
    // entry goes instead, which puts the guest back where it was before it
    // ever set one -- the fallback -- and leaves g_last_context holding the
    // last context that really was made current.
    if (!ctx) {
        g_context_of_guest.erase(guest);
        g_context_gen.fetch_add(1, std::memory_order_relaxed);
        return;
    }
    g_context_of_guest[guest] = ctx;
    g_context_gen.fetch_add(1, std::memory_order_relaxed);
    g_last_context = ctx;
}

// A context the guest has finished with. Cloud3D::BeginSubContext makes a new
// one for every texture it loads and EndSubContext releases it again, so
// without this the map gains an entry per load and a later context allocated
// at the same address inherits a dead one's bindings.
//
// The generation goes up because the entry just erased is one another thread's
// cache may be pointing at; a bump is the one way to invalidate every cache
// without reaching into threads that are not this one.
// What this guest has made current, or null. The `+currentContext` answer; see
// there for why it is not the last one set anywhere.
const void* currentContextOf(uint32_t guest) {
    auto it = g_context_of_guest.find(guest);
    return it != g_context_of_guest.end() ? it->second : nullptr;
}

// guestKey() under a name the ObjC side can reach: everything in this
// namespace above is file-local and the categories below are not in it.
uint32_t guestKeyForCensus() { return guestKey(); }

// A context's default textures go with it: nothing else names them. A frame
// already encoded holds what it sampled until the GPU has run it.
void releaseDefaultTextures(GlContext& c) {
    for (Tex& t : c.default_tex) {
        [t.depth_view release];
        [t.tex release];
        [t.smp release];
        t = Tex();
    }
}

void forgetContext(const void* ctx) {
    if (!ctx) return;
    auto gone = g_contexts.find(ctx);
    if (gone == g_contexts.end()) return;
    releaseDefaultTextures(gone->second);
    g_contexts.erase(gone);
    if (g_last_context == ctx) g_last_context = nullptr;
    for (auto it = g_context_of_guest.begin(); it != g_context_of_guest.end();) {
        it = it->second == ctx ? g_context_of_guest.erase(it) : std::next(it);
    }
    g_context_gen.fetch_add(1, std::memory_order_relaxed);
    g_gl_session.fetch_add(1, std::memory_order_relaxed);
}

// No lock, on the same terms as State itself: every path here is reached from
// a guest trap inside the bridge's section, and the guest's threads never run
// guest code at the same time.
GlContext& C() {
    static thread_local GlContext* cached = nullptr;
    static thread_local const void* cached_key = nullptr;
    static thread_local uint64_t cached_session = 0;
    static thread_local uint64_t cached_ctx_gen = 0;
    static thread_local uint32_t cached_guest = ~0u;
    const uint64_t now = g_gl_session.load(std::memory_order_relaxed);
    const uint64_t gen = g_context_gen.load(std::memory_order_relaxed);
    const uint32_t guest = guestKey();
    if (cached && guest == cached_guest && now == cached_session &&
        gen == cached_ctx_gen) {
        return *cached;
    }
    auto it = g_context_of_guest.find(guest);
    // A guest that has never made a context current draws nothing at all on
    // the hardware, so no app can depend on the distinction; falling back to
    // the last one made current anywhere rather than giving it an empty
    // context of its own is what keeps a guest that sets its context on the
    // main thread and then uploads from another behaving as it did before.
    const void* key =
        it != g_context_of_guest.end() ? it->second : g_last_context;
    cached = &g_contexts[key];
    cached_key = key;
    cached_session = now;
    cached_ctx_gen = gen;
    cached_guest = guest;
    return *cached;
}

// Which EAGLContext the calling thread's GL state belongs to, for a census
// line to print beside the guest identity it was looked up by.
//
// The two are not the same question and the difference is the one worth
// printing: a guest that made one context current on the thread its queue
// started on, and then has a block of that queue run on another, is a thread
// with no context of its own -- and what it gets is the fallback, which is the
// last context made current *anywhere*. Two threads doing the same app's work
// under two different sets of bindings looks, from a picture, exactly like a
// shader that stopped working.
const void* contextKey() {
    State& s = S();
    auto it = g_context_of_guest.find(guestKey());
    return it != g_context_of_guest.end() ? it->second : g_last_context;
    (void)s;
}

void setError(GLenum e) {
    if (S().error == GL_NO_ERROR) S().error = e;
}

// The API of the context the calling guest draws in, as the guest asked for it
// -- ES 2.0 is underneath whichever it was -- or 0 where there is none.
static int contextAPI() {
    id ctx = S().active ? (id)currentContextOf(guestKey()) : [EAGLContext currentContext];
    if (!ctx && S().active) ctx = (id)g_last_context;  // as C() has it
    return [ctx respondsToSelector:@selector(API)] ? (int)[(EAGLContext*)ctx API] : 0;
}

// What each of GL's settings takes, which an iPhone 5 was asked value by value
// (tools/devprobe/cases/fw_gles_state.h). Anything else is GL_INVALID_ENUM and
// the setting stays as it was, both halves of it where one was good: a guest
// may pass a word it never filled, and on the device that call did nothing.
static bool isBlendFactor(GLenum f, bool source) {
    if (f == GL_ZERO || f == GL_ONE || f == GL_SRC_ALPHA_SATURATE) return true;
    if (source ? f >= GL_SRC_ALPHA && f <= GL_ONE_MINUS_DST_COLOR
               : f >= GL_SRC_COLOR && f <= GL_ONE_MINUS_DST_ALPHA)
        return true;
    // The rest came with ES 2.0: a source's colour as the source's factor, the
    // destination's as its own, and the constant ones.
    return ((f >= GL_SRC_COLOR && f <= GL_ONE_MINUS_DST_COLOR) ||
            (f >= GL_CONSTANT_COLOR && f <= GL_ONE_MINUS_CONSTANT_ALPHA)) &&
           contextAPI() != 1;
}

static bool isBlendEquation(GLenum e) {
    return e == GL_FUNC_ADD || e == GL_MIN_EXT || e == GL_MAX_EXT || e == GL_FUNC_SUBTRACT ||
           e == GL_FUNC_REVERSE_SUBTRACT;
}

static bool isComparison(GLenum f) { return f >= GL_NEVER && f <= GL_ALWAYS; }

static bool isFace(GLenum f) { return f == GL_FRONT || f == GL_BACK || f == GL_FRONT_AND_BACK; }

static bool isStencilOp(GLenum op) {
    return op == GL_ZERO || op == GL_INVERT || (op >= GL_KEEP && op <= GL_DECR) ||
           op == GL_INCR_WRAP || op == GL_DECR_WRAP;
}

// Raises GL_INVALID_ENUM for a setting not taken; true where it is.
static bool taken(bool known) {
    if (!known) setError(GL_INVALID_ENUM);
    return known;
}

// Whether the context has framebuffer 0 bound and nothing behind it.
//
// On a device that is every EAGL context that binds zero: there is no
// window-system framebuffer, glCheckFramebufferStatus says so, and a draw or
// a clear does nothing. It raises nothing either: the system's OpenGL ES,
// asked by the gl_diff case framebuffer-zero-is-nothing on a simulator,
// answered status 0x8219 and GL_NO_ERROR after glClear and after
// glDrawArrays -- not the GL_INVALID_FRAMEBUFFER_OPERATION the ES text gives
// a draw into a framebuffer that is not complete, which this side raised at
// first and which a guest that reads glGetError after its frame would have
// seen every frame. Zero was the drawable here for every context, because
// that is how the GLKView stand-in hands its drawable over. A runtime that
// draws its frame into its own framebuffer and then binds zero and draws once
// more -- a draw the device dropped -- had that last quad land on the
// finished picture and presented a black screen every frame.
//
// IOS32_NO_DEFAULT_FB=0 makes zero the drawable for every context again.
bool noFramebufferBound() {
    static const bool zero_is_the_drawable = [] {
        const char* v = getenv("IOS32_NO_DEFAULT_FB");
        return v && v[0] == '0' && !v[1];
    }();
    return !C().bound_fbo && !C().fb0_is_drawable && !zero_is_the_drawable;
}

// What glCheckFramebufferStatus answers then, as the system's OpenGL ES did:
// GL_FRAMEBUFFER_UNDEFINED, which ES 2.0's header does not name.
constexpr GLenum kFramebufferUndefined = 0x8219;

// What GL_MAX_TEXTURE_SIZE and GL_MAX_RENDERBUFFER_SIZE answer, and the size
// past which an image is refused with GL_INVALID_VALUE as ES specifies --
// before Metal is asked for it. Metal's validation does not refuse; it aborts
// the process. A guest that measured a nil string sized a texture 1x67108864
// and ended the launcher in MTLTextureDescriptor's validation, where on a
// device of its day the upload failed and the guest went on.
//
// Never more than the device's own limit: 16384 from the Apple3 family on
// (and on a Mac), 8192 below it -- which is the simulator's GPU. A text
// library sized its glyph atlas to exactly the answer, 16384 across, and the
// simulator's Metal aborted at that width as it would at any other.
//
// And never more than 4096, which is what the SGX543 of an iPhone 5 under
// iOS 9 said: an app of the era sized its atlases and its render targets
// against a number like it, and one that finds more may pick a texture the
// phones it was tested on would not have taken. An image past it is refused
// as the device refused it, GL_INVALID_VALUE.
constexpr GLsizei kEraMaxTextureSize = 4096;
GLsizei maxTextureSize() { return S().max_texture_size; }

void once(const char* what);  // below, with the census's other reporting

bool imageSizeAllowed(GLsizei width, GLsizei height) {
    const GLsizei most = maxTextureSize();
    if (width <= most && height <= most) return true;
    once("an image larger than GL_MAX_TEXTURE_SIZE is refused with GL_INVALID_VALUE");
    setError(GL_INVALID_VALUE);
    return false;
}

// A draw the guest issued that will not be encoded, and which of the two kinds
// it is. `void` is a draw the hardware would not have drawn either, so it is
// not content going missing; `lost` is. Kept apart because the whole value of
// the census is that a gap between issued and drawn means something.
void drawVoid() { ++S().frame_void; }
void drawLost(LossReason why) { ++S().lost[why]; }

// Complains once per distinct message. A renderer that logs on every draw
// costs more than the thing it is reporting on.
void once(const char* what) {
    if (S().said.count(what)) return;
    S().said[what] = true;
    NSLog(@"ios32: metal: %s", what);
}
