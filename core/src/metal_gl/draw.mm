// Part of core/src/metal_gl.mm: drawCommon(), which every draw call ends in.
namespace {

// How much of State::query_counts is made at a time: room for 4096 words, half
// of the furthest an older GPU's encoder may be told to write one.
constexpr uint32_t kQueryCountBytes = 4096 * sizeof(uint64_t);

// Has the open encoder count the samples of the draw about to be made for the
// query this context has active, or for nobody. False when there is no pass to
// draw in after it.
//
// Metal's count is the encoder's: it goes where the encoder was last told, and
// that is a word of the buffer its pass was opened with. So each pass a query
// lasts through writes a word of its own, taken when the first draw that counts
// arrives, and the query passed if any of them did. A pass that was opened with
// no buffer, which is what every pass is until a guest first begins a query, or
// with one that has since been filled, is ended and opened again: GL has a query
// begin anywhere, and the attachments keep what is in them across it.
//
// Asked at the draw and not at glBeginQuery and glEndQuery, because the query is
// the context's and the encoder is whichever's drew last.
bool countSamples() {
    State& s = S();
    auto it = C().active_query ? s.queries.find(C().active_query) : s.queries.end();
    if (it == s.queries.end()) {
        if (s.encstate.counting) {
            [s.enc setVisibilityResultMode:MTLVisibilityResultModeDisabled offset:0];
            s.encstate.counting = 0;
        }
        return true;
    }
    State::Query& q = it->second;
    if (s.encstate.counting == q.begun) return true;
    if (!s.query_counts || s.query_counts_used + sizeof(uint64_t) > kQueryCountBytes) {
        // Metal gives a new buffer as zeroes, which is a word nothing passed.
        id<MTLBuffer> fresh = [s.device newBufferWithLength:kQueryCountBytes
                                                    options:MTLResourceStorageModeShared];
        if (!fresh) { setError(GL_OUT_OF_MEMORY); return true; }
        [s.query_counts release];
        s.query_counts = fresh;
        s.query_counts_used = 0;
    }
    if (s.enc_counts != s.query_counts) {
        endEncoder();
        if (!ensureEncoder()) return false;
    }
    q.counts.push_back({[s.query_counts retain], s.query_counts_used});
    q.work = s.cmd_work;
    [s.enc setVisibilityResultMode:MTLVisibilityResultModeBoolean offset:s.query_counts_used];
    s.query_counts_used += sizeof(uint64_t);
    s.encstate.counting = q.begun;
    return true;
}

// The whole of a draw, shared by the two entry points that can ask for one.
// `indices` is null when the vertices are wanted in order and otherwise names
// the one each position of the primitive is built from. An indexed draw is
// answered by reading the selected vertex during the gather rather than by
// handing Metal an index buffer, which costs nothing the widening to float was
// not going to cost anyway and keeps a single path through the pipeline
// lookup, the uniform upload and the sampler binding.
//
// `instances` is how many times over the whole of it is drawn, and 1 for the
// calls that do not say: GL has those read an array with a divisor at its first
// element, which is what the first instance of one reads.
void drawCommon(GLenum mode, GLint first, GLsizei count, const uint32_t* indices,
                GLsizei instances = 1) {
    State& s = S();
    if (count <= 0 || instances <= 0) { drawVoid(); return; }
    // Whatever a draw leaves autoreleased -- a pipeline's descriptors the
    // first time, what the encoder makes of a call -- goes with the draw and
    // not with the thread the guest draws from. See LocalPool.
    LocalPool pool;
    // Under GL_RASTERIZER_DISCARD nothing reaches a fragment, and this backend
    // has no transform feedback for the front of the pipeline to feed -- so the
    // whole draw is dropped rather than half of it performed.
    if (C().rasterizer_discard) { drawVoid(); return; }
    // A draw with framebuffer 0 bound in a context that has no drawable
    // there: the system's OpenGL ES drew nothing and raised no error, so
    // none is raised here. Void and not lost -- the hardware would not have
    // drawn it either. See noFramebufferBound.
    if (noFramebufferBound()) {
        once("a draw with framebuffer 0 bound, which is no drawable in an EAGL context: "
             "nothing drawn, no error");
        drawVoid();
        return;
    }
    // IOS32_METAL_DIAG=skipdraw=A[-B] drops the draws at those positions within
    // every frame. Counting from the frame rather than from the process is what
    // makes it a bisection: a draw's index from the start of the run slides
    // about with startup timing, its index within the frame does not. Asking
    // whether the picture changes when a range is removed answers "which draw"
    // in log2 runs and with a yes or no, rather than with an image to interpret.
    const int frame_draw = s.frame_draws++;
    static long skip_lo = -1, skip_hi = -1;
    static bool parsed = false;
    if (!parsed) {
        parsed = true;
        const char* v = getenv("IOS32_METAL_DIAG");
        const char* p = v ? strstr(v, "skipdraw=") : nullptr;
        if (p) {
            skip_lo = skip_hi = atol(p + 9);
            if (const char* dash = strchr(p + 9, '-')) skip_hi = atol(dash + 1);
        }
    }
    if (skip_lo >= 0 && frame_draw >= skip_lo && frame_draw <= skip_hi) { drawVoid(); return; }
    // IOS32_METAL_DIAG=dumpdraw=A[-B] reports everything that decides what the
    // draws at those frame positions put on the screen. Once the bisection
    // above has named a draw, this says what it is.
    //
    // `dumpdraw=A-B@P` waits for the Pth present first. Without that the three
    // frames it reports are the three the renderer drew before anything the
    // guest has to be navigated to -- a splash, and never the screen under
    // investigation.
    static long dump_lo = -1, dump_hi = -1, dump_from = 0;
    static int dump_frames = 0;
    static bool dparsed = false;
    if (!dparsed) {
        dparsed = true;
        const char* v = getenv("IOS32_METAL_DIAG");
        const char* q = v ? strstr(v, "dumpdraw=") : nullptr;
        if (q) {
            dump_lo = dump_hi = atol(q + 9);
            // Bounded to this option: the next ',' ends it, and a '-' or '@'
            // belonging to a later one is not this one's.
            const char* end = strchr(q + 9, ',');
            const char* dash = strchr(q + 9, '-');
            const char* at = strchr(q + 9, '@');
            if (dash && (!end || dash < end)) dump_hi = atol(dash + 1);
            if (at && (!end || at < end)) dump_from = atol(at + 1);
        }
    }
    bool dumping = dump_lo >= 0 && frame_draw >= dump_lo &&
                   frame_draw <= dump_hi && dump_frames < 3 &&
                   (long)s.stats.presents >= dump_from;
    if (dumping && frame_draw == dump_lo) ++dump_frames;
    // And a sample of the draws that go into a texture rather than onto the
    // screen, always, because those are the ones nobody can look at.
    //
    // A guest that reads its pixels back instead of presenting them has no
    // picture anyone can see: one runs its camera frame through GPUImage into a
    // framebuffer and hands the bytes to an AR engine, and the engine going
    // quiet is the only symptom. The readback census says what came out and the
    // upload census says what went in; when those two disagree -- a live
    // picture in, black out, into the same texture, under the same context --
    // what is left is the draw, and this is the line that says what the draw
    // was. Early ones and late ones, so the two can be diffed: the first four,
    // and then rarely enough to cost nothing.
    //
    // dumpdraw above is the same report aimed by hand at a screen frame. This
    // needs no aiming because the position is not the question -- the question
    // is what changed between the frame that worked and the frame that did
    // not, and both have to be in the log for that to be answerable.
    if (!s.rt_default &&
        (s.offscreen_draws < 4 || s.offscreen_draws % 960 == 0)) {
        dumping = true;
    }
    auto pit = s.programs.find(C().program);
    if (pit == s.programs.end() || !pit->second.linked) {
        once("draw with no linked program");
        drawLost(kLostNoProg);
        setError(GL_INVALID_OPERATION);
        return;
    }
    Prog& p = pit->second;
    // Settled at the link rather than walked here; see Prog::has_sampler.
    const bool textured_prog = p.has_sampler;
    // Untextured draws are numbered within the frame separately from the rest,
    // which a terrain's varying patch count does not disturb. It is still not a
    // name: where flying debris is one flat draw per clod, the index of
    // everything after it moves with the number of clods in the air. Two
    // consecutive frames agreeing about an index proves nothing about the next
    // run -- skipping the index the dump had just named removed a different
    // draw. What does hold still is which program a draw uses, below.
    const int flat_draw = textured_prog ? -1 : s.frame_flats++;
    // IOS32_METAL_DIAG=skipflat[=A[-B]] drops untextured draws: all of them
    // bare, or the ones at those positions in the frame's flat list. Bare
    // skipflat made the artifact vanish, which named the set and not the draw;
    // the range is what bisects inside it.
    static long skip_flat_lo = -2, skip_flat_hi = -2;
    static bool fparsed = false;
    if (!fparsed) {
        fparsed = true;
        const char* v = getenv("IOS32_METAL_DIAG");
        if (const char* f = v ? strstr(v, "skipflat") : nullptr) {
            skip_flat_lo = 0;
            skip_flat_hi = INT_MAX;
            if (f[8] == '=') {
                skip_flat_lo = skip_flat_hi = atol(f + 9);
                if (const char* dash = strchr(f + 9, '-')) skip_flat_hi = atol(dash + 1);
            }
        }
    }
    if (flat_draw >= skip_flat_lo && flat_draw <= skip_flat_hi) { drawVoid(); return; }
    // IOS32_METAL_DIAG=skipprog=P drops every draw of one program. The
    // fixed-function emulation compiles four programs and nothing else, so for
    // a guest of that era this names a whole class of draw -- untextured with
    // per-vertex colour, say -- and keeps naming it however the scene changes.
    static long skip_prog = [] {
        const char* v = getenv("IOS32_METAL_DIAG");
        const char* q = v ? strstr(v, "skipprog=") : nullptr;
        return q ? atol(q + 9) : -1;
    }();
    if ((long)C().program == skip_prog) { drawVoid(); return; }
    // IOS32_METAL_DIAG=dumpflat[=N] reports *every* untextured draw of the two
    // frames from the Nth present -- not the first few of the session, which is
    // what the earlier cap did and what sent the last search after whichever
    // draw happened to come out of the printer first.
    static long dump_flat_at = [] {
        const char* v = getenv("IOS32_METAL_DIAG");
        const char* f = v ? strstr(v, "dumpflat") : nullptr;
        return !f ? -1 : f[8] == '=' ? atol(f + 9) : 0;
    }();
    const bool dump_this_flat = flat_draw >= 0 && dump_flat_at >= 0 &&
                                (long)s.stats.presents >= dump_flat_at &&
                                (long)s.stats.presents < dump_flat_at + 2;
    if (!ensureEncoder() || !countSamples()) {
        once("draw with no render pass -- the layer has no drawable");
        drawLost(kLostNoPass);
        return;
    }

    PipeKey key;
    key.program = C().program;
    key.blend = C().blend;
    key.color_mask = C().color_mask;
    key.color_format = s.rt_fmt;
    // The locations the program reads that step with the instance and not the
    // vertex. One whose array is switched off reads its constant either way.
    for (const VertexInput& in : p.inputs) {
        const Attrib& at = C().attribs[in.location];
        if (at.enabled && at.divisor) key.instanced |= 1u << in.location;
    }
    id<MTLRenderPipelineState> ps = pipelineFor(key, p);
    if (!ps) { drawLost(kLostNoPipe); return; }

    // A gather turns a vertex number straight into a host address, so the
    // largest one is settled first and an attribute whose buffer cannot reach
    // it is left at its default. GL calls reading past the end of a bound
    // buffer undefined, which is a licence the guest has and this process does
    // not: an index the guest got wrong would be a fault here.
    uint32_t max_vertex = 0;
    if (indices) {
        for (GLsizei v = 0; v < count; ++v)
            if (indices[v] > max_vertex) max_vertex = indices[v];
    } else {
        max_vertex = (uint32_t)std::max(0, first + count - 1);
    }

    // ---- vertex data, widened to float and interleaved into one buffer
    //
    // And a second one, a row for each instance, of the attributes that step
    // with those: the same widening, and the element an instance reads settled
    // here, so that the pipeline need not know the divisors.
    uint32_t stride_floats = 0, instance_floats = 0;
    for (const VertexInput& in : p.inputs)
        (stepsWithInstance(key.instanced, in) ? instance_floats : stride_floats) += in.components;
    if (stride_floats == 0) stride_floats = 1;
    size_t total = (size_t)stride_floats * count;
    const size_t instance_total = (size_t)instance_floats * instances;
    // A frame's worth of vertices is megabytes; a count that asks for more
    // than a quarter of a gigabyte of them is a word the guest did not mean.
    // A guest that issued one ran the scratch ring's doubling past 2^32, where
    // it wrapped to zero, and the main thread spun there for good.
    if (((uint64_t)total + instance_total) * sizeof(float) > (256ull << 20)) {
        once("a draw asked for more vertex data than any frame could hold; it was dropped");
        drawLost(kLostNoMemory);
        return;
    }
    s.vertex_staging.assign(total, 0.0f);
    s.instance_staging.assign(instance_total, 0.0f);
    uint32_t vertex_base = 0, instance_base = 0;
    for (const VertexInput& in : p.inputs) {
        const Attrib& at = C().attribs[in.location];
        const bool by_instance = stepsWithInstance(key.instanced, in);
        uint32_t& base = by_instance ? instance_base : vertex_base;
        // An attribute with its array switched off reads the constant the guest
        // set with glVertexAttrib4f, which is (0,0,0,1) until it sets one. This
        // used to write only the w and take the rest from the zeroed staging,
        // which is the same thing for exactly as long as nothing calls
        // glVertexAttrib4f -- and then silently ignores it.
        if (!at.enabled) {
            for (int c = 0; c < in.components && c < 4; ++c) {
                if (at.constant[c] == 0.0f) continue;
                for (GLsizei v = 0; v < count; ++v)
                    s.vertex_staging[(size_t)v * stride_floats + base + c] =
                        at.constant[c];
            }
            base += in.components;
            continue;
        }
        const uint8_t* src = nullptr;
        // Zero for a client-side array nothing bounds.
        size_t src_size = 0;
        if (at.buffer) {
            auto b = s.buffers.find(at.buffer);
            if (b == s.buffers.end() || !b->second.buf) { base += in.components; continue; }
            uint32_t attr_off = (uint32_t)(uintptr_t)at.ptr;
            if (attr_off > b->second.size) { base += in.components; continue; }
            src = (const uint8_t*)[b->second.buf contents] + attr_off;
            src_size = b->second.size - attr_off;
        } else {
            src = at.ptr;
            // A client array is bounded by the guest region it points into.
            // A guest can set one at 0xdead000c, a field of a null object read
            // off the poisoned null page, and the gather faulted in the
            // launcher; on a device the guest would have died on the load
            // instead.
            if (src && s.client_extent) {
                src_size = s.client_extent(src, s.client_extent_ctx);
                if (src_size == SIZE_MAX) src_size = 0;
                else if (src_size == 0) {
                    once("a client-side vertex array points at nothing readable");
                    base += in.components;
                    continue;
                }
            }
        }
        if (!src) { base += in.components; continue; }
        int csize = glTypeSize(at.type);
        int stride = at.stride ? at.stride : csize * at.size;
        const uint32_t last = by_instance ? (uint32_t)(instances - 1) / at.divisor : max_vertex;
        if (src_size && (size_t)last * stride + (size_t)csize * at.size > src_size) {
            once(at.buffer ? "a vertex attribute reaches past the buffer holding it"
                           : "a client-side vertex array reaches past its region");
            base += in.components;
            continue;
        }
        int have = std::min(at.size, in.components);
        const GLsizei rows = by_instance ? instances : count;
        float* const out = by_instance ? s.instance_staging.data() : s.vertex_staging.data();
        const uint32_t out_stride = by_instance ? instance_floats : stride_floats;
        for (GLsizei v = 0; v < rows; ++v) {
            uint32_t sv = by_instance ? (uint32_t)v / at.divisor
                          : indices   ? indices[v]
                                      : (uint32_t)(first + v);
            const uint8_t* row = src + (size_t)sv * stride;
            float* dst = out + (size_t)v * out_stride + base;
            for (int c = 0; c < have; ++c)
                dst[c] = readComponent(row + c * csize, at.type, at.normalized);
            // GL pads a short attribute with (_, _, 0, 1).
            for (int c = have; c < in.components; ++c) dst[c] = (c == 3) ? 1.0f : 0.0f;
        }
        base += in.components;
    }

    // The two primitives Metal does not have, rewritten into the two next to
    // them. Both are pure re-orderings of vertices that have already been
    // gathered and widened, so they cost a second pass over the staging buffer
    // and nothing else. Left undone, a fan was handed to Metal as a triangle
    // list and came out as unrelated triangles -- an explosion drawn with one
    // was a scattering of wedges rather than a disc.
    //
    // And under GL_FLAT every one of them, into a list: a primitive's colour is
    // its last vertex's in ES 1.1 and its first's in Metal, so each is written
    // out from its last on, a triangle the same way round. A line from its
    // other end leaves out the pixel of the other end, so its first vertex is
    // given the colour instead (attribute two; GlesBridge::ffProgram), but for
    // a lit one, whose colour is made in the shader.
    const bool flat = p.t.uses_flat && mode != GL_POINTS;
    const bool lines = mode == GL_LINES || mode == GL_LINE_STRIP || mode == GL_LINE_LOOP;
    if (flat || mode == GL_TRIANGLE_FAN || mode == GL_LINE_LOOP) {
        const GLsizei primitives = mode == GL_TRIANGLES    ? count / 3
                                   : mode == GL_LINES      ? count / 2
                                   : mode == GL_LINE_STRIP ? count - 1
                                   : mode == GL_LINE_LOOP  ? (count > 1 ? count : 0)
                                                           : count - 2;
        const GLsizei out_count = flat || !lines ? primitives * (lines ? 2 : 3) : count + 1;
        if (out_count <= 0) { drawVoid(); return; }
        std::vector<float>& in = s.vertex_staging;
        // Kept between draws rather than made here. A quad drawn as a fan is
        // what half the apps of this era draw a sprite with, and a heap
        // allocation and a free per sprite is a cost the real driver has no
        // equivalent of.
        std::vector<float>& out = s.fan_staging;
        out.resize((size_t)out_count * stride_floats);
        auto emit = [&](GLsizei dst, GLsizei src) {
            memcpy(&out[(size_t)dst * stride_floats], &in[(size_t)src * stride_floats],
                   stride_floats * sizeof(float));
        };
        if (flat) {
            uint32_t colour_at = 0, colour_floats = 0, at = 0;
            bool lit = false;
            for (const VertexInput& input : p.inputs) {
                if (input.location == 2) colour_at = at, colour_floats = input.components;
                lit |= input.location == 5;
                at += input.components;
            }
            for (GLsizei i = 0; i < primitives; ++i) {
                if (lines) {
                    const GLsizei from = mode == GL_LINES ? 2 * i : i, to = (from + 1) % count;
                    emit(2 * i, lit ? to : from);
                    emit(2 * i + 1, lit ? from : to);
                    if (!lit)
                        memcpy(&out[(size_t)2 * i * stride_floats + colour_at],
                               &in[(size_t)to * stride_floats + colour_at], colour_floats * sizeof(float));
                    continue;
                }
                const GLsizei from = mode == GL_TRIANGLES ? 3 * i : i;
                const bool turned = mode == GL_TRIANGLE_STRIP && (i & 1);
                emit(3 * i, from + 2);
                emit(3 * i + 1, mode == GL_TRIANGLE_FAN ? 0 : turned ? from + 1 : from);
                emit(3 * i + 2, turned ? from : from + 1);
            }
            mode = lines ? GL_LINES : GL_TRIANGLES;
        } else if (mode == GL_TRIANGLE_FAN) {
            for (GLsizei i = 1; i + 1 < count; ++i) {
                emit((i - 1) * 3 + 0, 0);
                emit((i - 1) * 3 + 1, i);
                emit((i - 1) * 3 + 2, i + 1);
            }
        } else {
            for (GLsizei i = 0; i < count; ++i) emit(i, i);
            emit(count, 0);  // back to where it started, which is what closes it
        }
        s.vertex_staging.swap(out);
        count = out_count;
        total = (size_t)stride_floats * count;
    }

    id<MTLBuffer> vbuf = nil;
    uint32_t voff = 0;
    if (!scratchAlloc((uint32_t)(total * sizeof(float)), &vbuf, &voff)) {
        drawLost(kLostNoMemory);
        return;
    }
    memcpy((uint8_t*)[vbuf contents] + voff, s.vertex_staging.data(), total * sizeof(float));
    s.stats.vertex_bytes += total * sizeof(float);
    id<MTLBuffer> ibuf = nil;
    uint32_t ioff = 0;
    if (instance_total) {
        const size_t bytes = instance_total * sizeof(float);
        if (!scratchAlloc((uint32_t)bytes, &ibuf, &ioff)) {
            drawLost(kLostNoMemory);
            return;
        }
        memcpy((uint8_t*)[ibuf contents] + ioff, s.instance_staging.data(), bytes);
        s.stats.vertex_bytes += bytes;
    }

    // The uniform block, uploaded once per change rather than once per draw.
    // See Prog::udata_gen: a run of draws through one program over one unchanged
    // block -- which is what a sprite batch is -- reuses the slice the first of
    // them made, and the encoder is not told about it again either.
    id<MTLBuffer> ubuf = p.ubuf;
    uint32_t uoff = p.uoff;
    if (!ubuf || p.ubuf_gen != p.udata_gen || p.ubuf_epoch != s.scratch_epoch) {
        if (!scratchAlloc((uint32_t)p.udata.size(), &ubuf, &uoff)) {
            drawLost(kLostNoMemory);
            return;
        }
        memcpy((uint8_t*)[ubuf contents] + uoff, p.udata.data(), p.udata.size());
        p.ubuf = ubuf;
        p.uoff = uoff;
        p.ubuf_gen = p.udata_gen;
        p.ubuf_epoch = s.scratch_epoch;
    }

    // IOS32_METAL_OFF=cull,depth,blend drops one piece of state at a time. A
    // frame that comes out black has several independent ways of getting there
    // and they are indistinguishable from the outside; turning them off one at
    // a time is the only way to name which one it is.
    static uint32_t off = [] {
        const char* v = getenv("IOS32_METAL_OFF");
        uint32_t f = 0;
        if (v) {
            if (strstr(v, "cull")) f |= 1;
            if (strstr(v, "depth")) f |= 2;
            if (strstr(v, "wind")) f |= 4;
        }
        return f;
    }();

    // Every setter below is guarded by what the encoder was last told, which is
    // the one thing a GL driver does at draw time that this file did not. See
    // EncCache; `ec` is emptied with the encoder, so the first draw of a pass
    // still sets all of it.
    EncCache& ec = s.encstate;
    if (ec.pso != ps) {
        [s.enc setRenderPipelineState:ps];
        ec.pso = ps;
    }
    DepthKey dk = C().depth_key;
    if (off & 2) { dk.test = false; dk.write = false; }
    // And no depth write with the test off, whatever glDepthMask says: GL
    // bypasses "the depth comparison and subsequent possible updates to the
    // depth buffer value" when GL_DEPTH_TEST is disabled (ES 2.0, 4.1.6).
    // Metal writes through an Always compare if it is told to, and the key
    // said write. A guest that draws its full-screen backdrop first, test
    // off and mask on, at depth 0 had Metal write that 0 over the whole screen,
    // and everything drawn after it failed GL_LEQUAL against it.
    // (A clear drawn as a quad builds its own key and keeps its write.)
    if (!dk.test) dk.write = false;
    // No depth buffer in the guest's framebuffer, so no depth test. A
    // guest can draw with GL_DEPTH_TEST enabled into a framebuffer that has only
    // the drawable's colour -- harmless on a phone -- and here the test ran
    // against the pass's own depth, left by an earlier draw nearer the eye:
    // everything behind it failed and the picture was black.
    if (s.rt_depthless) {
        dk.test = false;
        dk.write = false;
    }
    if (id<MTLDepthStencilState> dss = depthStateFor(dk); dss != ec.dss) {
        [s.enc setDepthStencilState:dss];
        ec.dss = dss;
    }
    // On the encoder rather than in the state object, which is why it is not
    // part of the key. Clamped because Metal takes an unsigned reference and
    // GL takes a signed one; the spec says a reference is clamped to the
    // buffer's range, and eight bits is what that range is here. A face's is
    // its own in both.
    if (dk.stencil) {
        const uint32_t ref = (uint32_t)std::min(std::max(C().stencil_ref, 0), 255);
        const uint32_t back = (uint32_t)std::min(std::max(C().stencil_ref_back, 0), 255);
        if (!ec.ref_set || ec.stencil_ref != ref || ec.stencil_ref_back != back) {
            [s.enc setStencilFrontReferenceValue:ref backReferenceValue:back];
            ec.stencil_ref = ref;
            ec.stencil_ref_back = back;
            ec.ref_set = true;
        }
    }
    // Both APIs decide facing with +Y up, before the framebuffer's origin comes
    // into it, so GL's counter-clockwise front face is Metal's as well. The
    // opposite is a very natural thing to conclude from the fact that one
    // framebuffer is numbered from the bottom and the other from the top, and
    // it is wrong: setting Clockwise here culled every triangle a guest drew and
    // produced a black screen with a perfectly healthy draw count behind it.
    MTLWinding wind = (C().front_face == GL_CW) ? MTLWindingClockwise
                                              : MTLWindingCounterClockwise;
    // ...unless the viewport is mirrored, which is what a texture attachment
    // gets so that its rows come out in GL's order. Mirroring reverses the
    // sign of a triangle's area, so the winding this side calls front has to
    // reverse with it or every front face is culled instead of every back one.
    if (!s.rt_top_down)
        wind = (wind == MTLWindingClockwise) ? MTLWindingCounterClockwise
                                             : MTLWindingClockwise;
    if (off & 4)
        wind = (wind == MTLWindingClockwise) ? MTLWindingCounterClockwise
                                             : MTLWindingClockwise;
    if (ec.wind != wind) {
        [s.enc setFrontFacingWinding:wind];
        ec.wind = wind;
    }
    const MTLCullMode cull =
        (C().cull_on && !(off & 1)) ? cullMode(C().cull_face) : MTLCullModeNone;
    if (ec.cull != cull) {
        [s.enc setCullMode:cull];
        ec.cull = cull;
    }
    // Metal keeps the depth bias on the encoder rather than the pipeline, so it
    // outlives the draw that set it; passing zero when the guest has the offset
    // switched off is what stops one shadow-fighting draw skewing the rest of
    // the pass. The two factors mean the same as GL's, so they go through
    // unscaled.
    const float bias = C().polygon_offset_on ? C().polygon_offset_units : 0.0f;
    const float slope = C().polygon_offset_on ? C().polygon_offset_factor : 0.0f;
    if (!ec.bias_set || ec.bias != bias || ec.slope != slope) {
        [s.enc setDepthBias:bias slopeScale:slope clamp:0.0f];
        ec.bias = bias;
        ec.slope = slope;
        ec.bias_set = true;
    }
    // The constant a GL_CONSTANT_COLOR blend factor reads, which Metal keeps
    // on the encoder too.
    if (!ec.blend_color_set || memcmp(ec.blend_color, C().blend_color, sizeof ec.blend_color)) {
        const GLfloat* bc = C().blend_color;
        [s.enc setBlendColorRed:bc[0] green:bc[1] blue:bc[2] alpha:bc[3]];
        memcpy(ec.blend_color, bc, sizeof ec.blend_color);
        ec.blend_color_set = true;
    }
    // Slot 1 is this draw's own vertices and is a new slice of the scratch ring
    // every time, so there is nothing to compare it against.
    [s.enc setVertexBuffer:vbuf offset:voff atIndex:1];
    if (ibuf) [s.enc setVertexBuffer:ibuf offset:ioff atIndex:kInstanceBuffer];
    if (!ec.ubuf_set || ec.ubuf != ubuf || ec.uoff != uoff) {
        [s.enc setVertexBuffer:ubuf offset:uoff atIndex:0];
        [s.enc setFragmentBuffer:ubuf offset:uoff atIndex:0];
        ec.ubuf = ubuf;
        ec.uoff = uoff;
        ec.ubuf_set = true;
    }
    // A program that reads gl_PointCoord takes, at fragment buffer one, whether
    // its point's t has to be turned over: into a texture the viewport is
    // mirrored (see applyViewportAndScissor) and Metal's point coordinate runs
    // from the other edge. See the entry point glsl_msl writes.
    if (p.t.uses_point_coord) {
        const float flip = s.rt_default ? 0.0f : 1.0f;
        [s.enc setFragmentBytes:&flip length:sizeof flip atIndex:1];
    }

    GlContext& ctx = C();
    for (const SamplerSlot& bound : p.sampler_slots) {
        // An element of a sampler array is a sampler like any other here: its
        // own slot, its own unit, the array's type. See SamplerSlot.
        const GlslUniform& u = p.t.uniforms[bound.uniform];
        int unit = p.sampler_unit[bound.slot];
        if (unit < 0 || unit >= 16) unit = 0;
        // Which of the unit's two bindings, decided by the sampler's own type
        // rather than by anything the guest last bound: a unit holds a 2D
        // texture and a cube map at once, and a sampler2D reads the first
        // whatever the most recent glBindTexture named. A binding of zero is
        // the context's default texture for that target.
        Tex* t = unitTexture(ctx, unit, u.is_cube);
        // Every sampler is bound on every draw, including the ones with nothing
        // behind them. Leaving one alone does not leave it empty -- it leaves it
        // holding the last texture bound at that index, which is another draw's.
        // The stand-in has to be the shape the pipeline declared, or Metal
        // refuses the draw outright rather than drawing it wrongly.
        //
        // A depth texture is the one shape that goes two ways. A shadow sampler
        // takes nothing else; a plain sampler2D takes one as well, and reads
        // the depth out of it as a luminance (GL_OES_depth_texture) -- through
        // a view of the texture, see depthAsLuminance, which is a texture2d
        // slot's kind of texture. A colour texture under a shadow sampler is
        // still nothing a depth2d can hold.
        bool empty = !t || !t->tex || t->cube != u.is_cube || (u.is_shadow && !t->depth);
        Tex& tex = !empty ? *t
                   : u.is_shadow ? incompleteDepthTexture()
                                 : incompleteTexture(u.is_cube);
        if (empty) {
            once("a draw sampled a texture with no image; bound opaque black");
            ++s.stats.incomplete_binds;
        } else {
            tex.sampled_frame = s.frame_seq;
        }
        const bool depth_as_colour = tex.depth && !u.is_shadow;
        if (depth_as_colour) once("a plain sampler read a depth texture, as a luminance");
        id<MTLTexture> image = depth_as_colour ? depthAsLuminance(tex) : tex.tex;
        id<MTLSamplerState> smp = samplerFor(tex);
        const int slot = bound.slot & 15;
        // Bound at both stages because glsl_msl.cpp declares every sampler in
        // both entry points, and skipped at both when it is already there. A
        // draw that follows one over the same atlas -- which is most of them --
        // costs nothing here at all.
        if (ec.ftex[slot] != image) {
            [s.enc setFragmentTexture:image atIndex:bound.slot];
            ec.ftex[slot] = image;
        }
        if (ec.fsmp[slot] != smp) {
            [s.enc setFragmentSamplerState:smp atIndex:bound.slot];
            ec.fsmp[slot] = smp;
        }
        if (ec.vtex[slot] != image) {
            [s.enc setVertexTexture:image atIndex:bound.slot];
            ec.vtex[slot] = image;
        }
        if (ec.vsmp[slot] != smp) {
            [s.enc setVertexSamplerState:smp atIndex:bound.slot];
            ec.vsmp[slot] = smp;
        }
    }


    if (dump_this_flat) dumping = true;
    if (dumping) {
        GLuint name = 0;
        int tw = 0, th = 0;
        for (const GlslUniform& u : p.t.uniforms) {
            if (!u.is_sampler) continue;
            int unit = p.sampler_unit[u.sampler_index];
            if (unit < 0 || unit >= 16) unit = 0;
            name = C().unit_texture[unit];
            const Tex* it = unitTexture(C(), unit, false);
            if (it && it->tex) { tw = it->w; th = it->h; }
            break;
        }
        char geom[512];
        int at = 0;
        for (GLsizei v = 0; v < count && v < 6 && at < 480; ++v) {
            at += snprintf(geom + at, sizeof geom - at, " (");
            for (uint32_t c = 0; c < stride_floats && at < 480; ++c) {
                at += snprintf(geom + at, sizeof geom - at, "%s%.3f", c ? "," : "",
                               s.vertex_staging[(size_t)v * stride_floats + c]);
            }
            at += snprintf(geom + at, sizeof geom - at, ")");
        }
        // The uniform block as the shader will read it, not as the guest set it:
        // a layout that disagrees with the generated MSL is one of the ways a
        // draw can put a colour on the screen that is in nobody's command
        // stream, and the bytes are the only place both stories meet.
        std::string unis;
        for (const GlslUniform& u : p.t.uniforms) {
            if (u.is_sampler) continue;
            unis += " " + u.name + "=";
            for (uint32_t o = 0; o + 4 <= u.size && o < 64; o += 4) {
                float f;
                memcpy(&f, p.udata.data() + u.offset + o, 4);
                char b[24];
                snprintf(b, sizeof b, "%s%.4f", o ? "," : "", f);
                unis += b;
            }
        }
        NSLog(@"ios32: metal: DRAWSTATE frame_draw %d flat %d present %llu mode %#x "
               "count %d prog %u from %#x tex %u %dx%d blend %d %#x->%#x (a %#x->%#x "
               "eq %#x/%#x) mask %#x depth %d/%d cull %d fmt %d vp %d %d %d %d "
               "scissor %d [%d %d %d %d] |%s | verts%s",
              frame_draw, flat_draw, (unsigned long long)s.stats.presents, mode, count,
              C().program, s.draw_origin, name, tw, th, C().blend.on, C().blend.src, C().blend.dst,
              C().blend.src_a, C().blend.dst_a, C().blend.eq, C().blend.eq_a, C().color_mask,
              C().depth_key.test, C().depth_key.write, C().cull_on, (int)s.rt_fmt, C().viewport[0],
              C().viewport[1], C().viewport[2], C().viewport[3], C().scissor_on, C().scissor[0],
              C().scissor[1], C().scissor[2], C().scissor[3], unis.c_str(), geom);
    }
    // IOS32_METAL_DIAG=nodraw issues no geometry at all.
    //
    // With clearprobe it separates the last two possibilities a black screen
    // leaves: if the frame comes out the clear colour, the guest's own draws are
    // what paint it black; if it stays black, nothing that reaches the display
    // comes from this pass.
    static const bool nodraw = [] {
        const char* v = getenv("IOS32_METAL_DIAG");
        return v && strstr(v, "nodraw");
    }();
    if (nodraw) { drawVoid(); return; }
    [s.enc drawPrimitives:primitive(mode)
              vertexStart:0
              vertexCount:count
            instanceCount:instances];
    ++s.stats.draws;
    ++s.frame_drawn;
    // Draws that went into a texture rather than onto the screen, counted so
    // that a readback which comes back empty can say whether anything was ever
    // drawn into what it read. See ios32_glReadPixels.
    if (!s.rt_default) ++s.offscreen_draws;

    // IOS32_METAL_DIAG=split closes the render pass after every draw, so the
    // frame arrives as a run of one-draw passes loading each other's results
    // instead of as one. It queues exactly the same work in the same order and
    // waits for nothing, so a picture that is only right with this set is a
    // picture spoiled by something the pass carries rather than by the drawing.
    static bool split = [] {
        const char* v = getenv("IOS32_METAL_DIAG");
        return v && strstr(v, "split");
    }();
    if (split) endEncoder();

    // IOS32_METAL_TRACE=n dumps the first n draws down to the transformed
    // position of the first vertex. A black screen has too many possible
    // causes to reason about -- geometry off screen, a killed fragment, a
    // culled face all look identical -- and this distinguishes them in one run.
    static int trace_left = [] {
        const char* v = getenv("IOS32_METAL_TRACE");
        return v ? atoi(v) : 0;
    }();
    if (trace_left > 0) {
        --trace_left;
        std::string attrs;
        uint32_t vertex_at = 0, instance_at = 0;
        for (const VertexInput& in : p.inputs) {
            const bool by_instance = stepsWithInstance(key.instanced, in);
            const std::vector<float>& from = by_instance ? s.instance_staging : s.vertex_staging;
            uint32_t& b = by_instance ? instance_at : vertex_at;
            char buf[160];
            const Attrib& at = C().attribs[in.location];
            const auto named = std::find_if(
                p.t.attributes.begin(), p.t.attributes.end(), [&](const GlslAttribute& a) {
                    return a.index >= 0 && a.index <= in.location &&
                           in.location < a.index + a.locations;
                });
            snprintf(buf, sizeof buf, " %s[%d]%s=(", named->name.c_str(), in.location,
                     at.enabled ? "" : " OFF");
            attrs += buf;
            for (int c = 0; c < in.components; ++c) {
                snprintf(buf, sizeof buf, "%s%.3f", c ? "," : "", from[b + c]);
                attrs += buf;
            }
            attrs += ")";
            b += in.components;
        }
        std::string unis;
        for (const GlslUniform& u : p.t.uniforms) {
            char buf[96];
            if (u.is_sampler) {
                snprintf(buf, sizeof buf, " %s=unit%d/tex%u", u.name.c_str(),
                         p.sampler_unit[u.sampler_index],
                         C().unit_texture[p.sampler_unit[u.sampler_index] & 15]);
            } else {
                float f[4] = {0, 0, 0, 0};
                memcpy(f, p.udata.data() + u.offset, std::min<uint32_t>(u.size, 16));
                snprintf(buf, sizeof buf, " %s=(%.3f,%.3f,%.3f,%.3f)", u.name.c_str(), f[0],
                         f[1], f[2], f[3]);
            }
            unis += buf;
        }
        NSLog(@"ios32: metal: draw prog %u mode %#x count %d | blend %d %#x/%#x | depth "
              @"test %d write %d | cull %d | vp %d %d %d %d |%s |%s",
              C().program, mode, count, C().blend.on, C().blend.src, C().blend.dst, C().depth_key.test,
              C().depth_key.write, C().cull_on, C().viewport[0], C().viewport[1], C().viewport[2],
              C().viewport[3], attrs.c_str(), unis.c_str());
    }
}

}  // namespace
