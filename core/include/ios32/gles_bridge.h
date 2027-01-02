// OpenGL ES entry points. Kept apart from the Objective-C bridge because the
// translation problem is different: no objects, just pointers that have to be
// moved between the guest window and the driver.
#pragma once

#include <cstdint>
#include <memory>
#include <new>
#include <string>
#include <unordered_map>

#include "ios32/cpu.h"
#include "ios32/guest_memory.h"
#include "ios32/libc_bridge.h"

// What a GLsync points at, which only GL knows.
struct __GLsync;

namespace ios32 {

class GlesBridge;
// The one live GL bridge, and a way to make it forget the fixed-function
// state it is holding. Called when a second guest surface appears in one
// process; see GlesBridge::ffForget.
void ios32NoteGlesBridge(GlesBridge* b);
// The fixed-function state of one context, which has gone: a context made
// later at the same address starts from GL's defaults. See
// GlesBridge::ffForget.
void ios32ForgetFixedFunction(const void* context);
// A CoreVideo texture cache's texture on the Metal backend: an ordinary
// texture filled from the pixel buffer, and the release that deletes it later.
// iOS only; see the definitions in gles_bridge.mm.
uint32_t cacheTextureFromPixelBuffer(void* pixel_buffer, uint32_t target, int32_t internal,
                                     int32_t width, int32_t height, uint32_t format,
                                     uint32_t type, uint32_t plane);
void cacheTextureReleased(uint32_t name);
// A pixel buffer the guest is about to read, which may be one of the above's:
// a texture made from it on the Metal backend draws straight into its
// IOSurface, and what has been drawn so far is committed so that the buffer
// holds it. Nothing for any other buffer, or off-device.
void cachePixelBufferWillBeRead(void* pixel_buffer);

// What ES 1.1's state queries are answered from: the switches and the client
// arrays as the guest left them, copied out of the bridge's own state so that
// the answering is a function of nothing else and m32run --ffenable can ask it
// without a GL context. See es1Enabled and es1ArrayQuery in gles_bridge.mm.
struct Es1Switches {
    // In the bridge's attribute slots: vertex, unit zero's texture
    // coordinates, colour, matrix index, weight, normal, unit one's texture
    // coordinates, point size.
    bool array_on[8] = {};
    // glClientActiveTexture's and glActiveTexture's units, as the bridge
    // clamps them: 0, 1, and 2 for every unit it does not model.
    int client_unit = 0, active_unit = 0;
    bool texture_2d[3] = {};
    bool alpha_test = false, fog = false, lighting = false, color_material = false;
    bool normalize = false, rescale_normal = false, palette = false, point_sprite = false;
    bool light[8] = {};
    bool clip[6] = {};
};
// One client array as its gl*Pointer call described it. `given` is the last
// argument as the guest passed it -- an address of its own, or an offset into
// the buffer named by `buffer` -- and `set` says the call was ever made.
struct Es1Array {
    uint32_t given = 0;
    int32_t stride = 0;
    int size = 0;
    unsigned type = 0;
    unsigned buffer = 0;
    bool set = false;
};
// Whether an ES 1.1 switch is on: 1 or 0, and -1 for a name that is not one
// of ES 1.1's own switches (an ES 2.0 capability, or no capability at all),
// which the caller asks of whoever holds it.
int es1Enabled(const Es1Switches& s, unsigned cap);
// A client array's size, type, stride, buffer binding or pointer, by the name
// glGetIntegerv or glGetPointerv is asked with. False for any other name.
bool es1ArrayQuery(const Es1Array arrays[8], int client_unit, unsigned pname, uint32_t* out);
// Whether `pname` is one of the array pointers, which glGetPointerv answers
// and the integer queries do not.
bool es1PointerName(unsigned pname);
// The two shaders of one fixed-function variant, as GLSL ES 1.00 text, and
// what a texture's base format is to the fragment shader's texture
// environment. Functions of their arguments alone; see
// core/src/bridge/gles_bridge/ff_shaders.mm and m32run --ffshader.
std::string ffVertexSource(int units, bool per_vertex_color, int palette, bool clipped,
                           bool fogged, bool lit, bool color_material, bool size_array, bool flat);
std::string ffFragmentSource(bool textured, bool per_vertex_color, int units, bool alpha_test,
                             bool clipped, bool fogged, bool lit, bool sprite0, bool flat);
int ffTextureBaseClass(unsigned base_format);
// How many variant words there are and how many matrices a skinned variant's
// palette has, for whoever writes every variant out (m32run --ffshaders).
// GlesBridge::FixedFunction has the same two numbers and is held to these.
constexpr int kFfVariantCount = 8192;
constexpr int kFfPaletteSize = 9;

class GlesBridge {
public:
    // Where in call's switch a name enters: the case of the first arm that
    // names it, kEntryPrelude for the names the prelude's tables answer (the
    // EXT and APPLE spellings, ES 1.1's fixed-point forms), and 0 -- the
    // prelude and the whole chain, as every name went before there was a
    // switch -- for any other, or for every name under IOS32_SECTIONS=0.
    // From a table bisected by name (gles_bridge/entry_table.mm, written by
    // tools/gl_entries.py), built on the macOS harness too, so that the
    // bridge works it out once per import at load and m32run --gl-entries can
    // ask it. kEntryLookUp, call's default, has call ask it.
    static constexpr uint16_t kEntryLookUp = 0xFFFF;
    static constexpr uint16_t kEntryPrelude = 0xFFFE;
    static uint16_t entrySection(const std::string& sym);

    // Returns false if `sym` is not a GL entry point.
    bool call(const std::string& sym, Interpreter& interpreter, GuestMemory& memory,
              GuestHeap& heap, std::string* err, uint16_t entry = kEntryLookUp);

    // The same entry point, handed the guest's registers rather than the
    // interpreter that holds them.
    //
    // `interpreter.cpu()` is the only thing the call above ever wanted the
    // interpreter for, and the differential GL harness (core/src/gl_diff.mm)
    // has no image and therefore no interpreter to build one from -- it writes
    // the register frame itself, which is the whole of what an ES 1.1 call is
    // on the way in. So the shim is entered here and the guest's version is a
    // forward, rather than the harness reaching the ES 1.1 pipeline by some
    // other door that could drift from the one the guests use.
    bool call(const std::string& sym, CpuState& cpu, GuestMemory& memory, GuestHeap& heap,
              std::string* err, uint16_t entry = kEntryLookUp);

    uint64_t calls() const { return calls_; }

private:
    uint64_t calls_ = 0;
    uint32_t samples_ = 0;
    std::string last_gl_;
    // The error the trace's attribution read, kept for the guest's next
    // glGetError: reading it cleared it, and it was the guest's.
    uint32_t held_gl_error_ = 0;
    bool renderer_reported_ = false;
    uint64_t draws_ = 0;

public:
    // Dump the framebuffer after this many draw calls -- or clears, which
    // separates "the clear never landed" from "the draws contributed nothing".
    void dumpAfter(uint64_t n, bool on_clear) {
        dump_after_ = n;
        dump_on_clear_ = on_clear;
    }
    void dumpFrame();
    void readTextureBack(unsigned name);

private:
    uint64_t dump_after_ = 0;
    bool dump_on_clear_ = false;
    bool read_back_ = false;
    // Attribute 2's client array, so the bytes GL will read can be re-read at
    // draw time rather than when the pointer was set.
    uint32_t tc_ptr_ = 0, tc_stride_ = 0;
    int tc_size_ = 0;
    unsigned tc_type_ = 0;
    // Whether a vertex buffer is bound decides how glVertexAttribPointer's
    // last argument is interpreted.
    // How many client-side indexed draws have reached past the end of what the
    // guest has mapped. Budgeted rather than said every time: a draw call that
    // is wrong is wrong sixty times a second.
    uint32_t index_overruns_ = 0;

    // The six ES 1.1 arrays as the guest last described them, so a trace can
    // decode the bytes GL is about to read rather than the ones that were there
    // when the pointer was set. An app of this era sets the pointer once and
    // then rewrites the array in place before every draw -- a guest can draw
    // three hundred quads a frame and call glVertexPointer for none of
    // them -- so the pointer call is the one moment the numbers mean nothing.
    struct ClientArray {
        uint32_t ptr = 0;
        int32_t stride = 0;
        int size = 0;
        unsigned type = 0;
        // And what a state query reads back: the pointer argument as it was
        // passed (an offset when a buffer was bound, which `ptr` above does
        // not keep), the buffer bound at the call, and that there was a call.
        uint32_t given = 0;
        unsigned buffer = 0;
        bool set = false;
    };
    // Six and not five: the normal array is one of them now that there is a
    // pipeline to read it. It was five when normals had nowhere to go, and
    // writing array_[5] into it put four words straight through the end of
    // this member and into the matrix stacks below -- the projection's first
    // column came out zero and every vertex collapsed onto one line. The
    // differential harness caught it as a case whose two arms agreed on a
    // picture with nothing in it.
    // Seven now: the second texture unit's coordinate array is the seventh, in
    // attribute slot six. Growing this is the member the note above is about --
    // the array and the array_on beside it have to grow together, and a write
    // past either goes straight into the matrix stacks.
    // Eight with the point size array (GL_POINT_SIZE_ARRAY_OES), slot seven.
    ClientArray array_[8];
    void traceArrays(GuestMemory& memory, int count);
    // Puts back the client arrays of the vertex array object `bound`, keeping
    // those of the one bound before; see FixedFunction::vaos.
    void ffSwapVertexArrays(uint32_t bound);

    // ES 1.1's fixed-function pipeline, standing on ES 2.0.
    //
    // An app of that vintage brings no shaders: it sets a matrix, a colour and
    // a handful of arrays and expects the driver to have a pipeline waiting.
    // Everything that pipeline would have remembered between calls lives here,
    // and is collapsed into a program and its uniforms when a draw arrives --
    // the first moment all of it is known at once.
    // A block of guest memory the fixed-point forms convert their arrays into
    // before the float forms read them.
    uint32_t fixed_scratch_ = 0;
    struct FixedFunction {
        // ES 1.1 promises 16 modelview matrices and two projection ones; one
        // depth of storage for all three stacks costs three kilobytes and
        // spares the reader the distinction.
        static constexpr int kDepth = 16;
        // How deep each stack goes before glPushMatrix raises
        // GL_STACK_OVERFLOW, as the iPhone 5 answered: sixteen modelview
        // matrices, two projection ones and four for each texture unit. All
        // three were sixteen here, and a push past the device's depth went
        // through with no error where the device left the stack alone and said
        // so. GL_MAX_*_STACK_DEPTH answers these.
        static constexpr int kModelviewDepth = 16, kProjectionDepth = 2, kTextureDepth = 4;
        static constexpr int depthOf(int stack) {
            return stack == 0 ? kModelviewDepth : stack == 1 ? kProjectionDepth : kTextureDepth;
        }
        static_assert(kModelviewDepth <= kDepth && kProjectionDepth <= kDepth &&
                          kTextureDepth <= kDepth,
                      "a stack's depth is within its storage");
        // The matrix palette, which is ES 1.1's vertex skinning: a bone gets a
        // matrix here, a vertex names three of them and says how much of each,
        // and the transform is the weighted sum. Nine matrices and three units
        // are the extension's own minimums and what a guest that skins its
        // meshes on it asks for exactly.
        static constexpr int kPalette = 9;
        static constexpr int kUnits = 3;
        // How many shaders the pipeline collapses to: one per combination of
        // textured, per-vertex colour, texture environment and skinned.
        // Doubled for the clip-plane bit, again for the fog bit and again for
        // the lighting one; see ffVertexSource. Nothing is built until a draw
        // asks for it, so the count is a ceiling on the table rather than on
        // the work.
        // Doubled when GL_COMBINE became the fifth environment mode: the mode
        // now needs three bits of the variant rather than two, and every flag
        // above it moved up one.
        // Quadrupled for the point sprite (512: unit zero samples at the
        // point's own coordinate) and the point size array (1024), doubled for
        // unit one alone (2048) and for GL_FLAT (4096).
        static constexpr int kVariants = 8192;
        static_assert(kVariants == kFfVariantCount && kPalette == kFfPaletteSize,
                      "the numbers m32run --ffshaders writes the variants by");
        // ES 1.1's eight lights, which is the minimum the specification
        // requires and what every implementation of the era provided exactly.
        static constexpr int kLights = 8;
        // Two, which is ES 1.1's own minimum and what the guests here use: the
        // five apps that combine pass GL_TEXTURE1 and no higher with an array
        // behind it. Declared here rather than beside the units it counts,
        // because the matrix stacks below are sized from it: there is one
        // texture stack per unit.
        static constexpr int kTexUnits = 2;
        // Indexed by glMatrixMode's argument less GL_MODELVIEW: modelview,
        // projection, texture. The third transforms the texture coordinate on
        // its way to the sampler, which is how a guest that sends coordinates
        // as GL_SHORT says what scale they are on -- see ffVertexSource.
        //
        // And there is one texture stack *per texture unit*, which is what ES
        // 1.1 says and what this had as a single stack at first. A guest may
        // point unit one's coordinate array at the vertex positions -- three
        // floats, the same stride as everything else in the vertex -- and hand
        // unit one a matrix that turns those positions into mask coordinates.
        // With one stack that matrix lands on unit zero and unit one samples
        // raw model-space positions, far outside [0,1], where a clamped mask is
        // transparent: everything drawn that way composites against nothing and
        // vanishes.
        //
        // So: 0 modelview, 1 projection, 2 + u the texture stack of unit u.
        // The bin unit past kTexUnits gets one too, so a guest walking
        // glActiveTexture past the units modelled writes somewhere harmless.
        static constexpr int kStacks = 2 + kTexUnits + 1;
        static constexpr int kTexStack0 = 2;
        float stack[kStacks][kDepth][16] = {};
        int top[kStacks] = {};
        int mode = 0;
        // The palette is a fourth destination for the transform calls rather
        // than a fourth stack: GL gives it no depth, so glPushMatrix has
        // nothing to do while it is selected, and glMatrixMode names it with an
        // enum far outside the run of three -- which is why the mode above is
        // left where it was rather than moved somewhere it cannot represent.
        float palette[kPalette][16] = {};
        int palette_at = 0;
        bool palette_mode = false;
        // Whether the palette actually replaces the modelview matrix. It is
        // the same enum as the matrix mode, arriving through glEnable.
        bool palette_on = false;
        float color[4] = {1.0f, 1.0f, 1.0f, 1.0f};
        // glPointSize and glPointParameter: the size every point is drawn at,
        // clamped to the parameters' range, and what the attenuation and fade
        // were set to -- kept for glGet; a point is drawn at its size.
        float point_size = 1.0f;
        // The largest a point is drawn at, as the device had it.
        float point_min = 0.0f, point_max = 511.0f, point_fade = 1.0f;
        float point_atten[3] = {1.0f, 0.0f, 0.0f};
        // glMultiTexCoord4f's current coordinate per unit, and glLogicOp's op,
        // which Metal has no logic ops to apply: kept and said.
        float texcoord[kTexUnits][4] = {{0.0f, 0.0f, 0.0f, 1.0f}, {0.0f, 0.0f, 0.0f, 1.0f}};
        int logic_op = 0x1503;  // GL_COPY
        int shade_model = 0x1D01;  // GL_SMOOTH
        // Said by the guest, read back by it, and nothing here is drawn by
        // them: a hint is advice. The hints are perspective correction's,
        // point's, line's and fog's, and the switches are ffUndrawn's.
        int hint[4] = {0x1100, 0x1100, 0x1100, 0x1100};  // GL_DONT_CARE
        bool light_two_side = false;
        bool point_smooth = false, line_smooth = false, logic_op_on = false;
        bool multisample = true, alpha_to_one = false;
        // One texture unit's whole environment. ES 1.1 has several and a guest
        // chooses between them with glActiveTexture; all of this used to be a
        // single copy, which is a pipeline that can only ever have one.
        //
        // `env` is what glTexEnv last chose for GL_TEXTURE_ENV_MODE, as an
        // index into the six ES 1.1 has: modulate, replace, decal, add,
        // combine, blend. Modulate is GL's own default and the one every variant
        // assumed until a guest asked for replace -- a movie whose frames carry
        // a black vertex colour, which under modulate erases the picture and
        // under replace is not consulted at all.
        //
        // GL_COMBINE is the fifth, and a guest may drive it for every sprite it
        // draws: GL_COMBINE_RGB is GL_REPLACE over GL_SRC0_RGB GL_TEXTURE --
        // "show the texture, do not consult the primary colour". Mapped to
        // plain modulate, as every unnamed value used to be, that became
        // texture x primary colour; and where the primary colour is a black
        // left from the frame before, every sprite comes out a black
        // silhouette. The same shape as replace's, one mode along.
        //
        // The combiner's defaults are the specification's: modulate over
        // texture and previous, the third argument the constant colour,
        // colours for the RGB operands and alphas for the alpha ones.
        struct TexUnit {
            bool enabled = false;
            int env = 0;
            int combine_rgb = 0x2100, combine_alpha = 0x2100;  // GL_MODULATE
            // GL_TEXTURE, GL_PREVIOUS, GL_CONSTANT -- ES 1.1's own defaults.
            // GL_PREVIOUS is 0x8578; 0x8577 is GL_PRIMARY_COLOR, and it was
            // here with the other one's name in the comment beside it. The two
            // are the same value on unit zero, which is why that stood.
            int src_rgb[3] = {0x1702, 0x8578, 0x8576};
            int src_alpha[3] = {0x1702, 0x8578, 0x8576};
            int op_rgb[3] = {0x0300, 0x0300, 0x0302};   // SRC_COLOR, ., SRC_ALPHA
            int op_alpha[3] = {0x0302, 0x0302, 0x0302};
            float env_color[4] = {0.0f, 0.0f, 0.0f, 0.0f};
            // GL_RGB_SCALE and GL_ALPHA_SCALE, which the environment applies to
            // what it produced and then clamps. One is the default and the
            // spec allows only one, two and four.
            float rgb_scale = 1.0f, alpha_scale = 1.0f;
            // GL_TEXTURE_LOD_BIAS_EXT, set through the separate
            // GL_TEXTURE_FILTER_CONTROL_EXT target. A filtering hint rather
            // than part of the environment, but it belongs to the unit, and
            // GLSL ES 1.00's fragment stage takes it as texture2D's third
            // argument.
            float lod_bias = 0.0f;
            // GL_COORD_REPLACE_OES, set through the GL_POINT_SPRITE_OES target:
            // under a point sprite this unit samples at the point's own (s, t),
            // 0 to 1 across it, instead of at the coordinate its vertex
            // carried.
            bool coord_replace = false;
        };
        // One past the units modelled, and the extra is deliberate: a guest
        // that walks glActiveTexture from GL_TEXTURE0 to GL_TEXTURE7 turning
        // arrays off -- which is the common idiom -- must not have unit one's
        // state clobbered by the units above it. Everything past the last one
        // this models lands in the bin, which no draw reads.
        TexUnit unit[kTexUnits + 1];
        // Which unit glTexEnv, glBindTexture and glEnable(GL_TEXTURE_2D) mean,
        // and which one glTexCoordPointer and GL_TEXTURE_COORD_ARRAY mean. GL
        // keeps these two selectors apart, and so must this.
        int active_unit = 0, client_unit = 0;  // clamped into [0, kTexUnits]
        // ES 1.1's user clip planes, which ES 2.0 removed.
        //
        // Six is the specification's minimum and what every guest that uses
        // them asks for. A plane is kept in eye coordinates -- glClipPlane
        // takes it in object coordinates and the specification transforms it by
        // the inverse-transpose of the modelview in effect at the call, so the
        // transform happens once, there, and not per draw. A guest can
        // set four of them around every single sprite it draws -- the screen's
        // own edges, restated in whatever space that sprite's modelview is in,
        // rotation included -- and die on the first frame without them.
        static constexpr int kClipPlanes = 6;
        float clip_plane[kClipPlanes][4] = {};
        bool clip_on[kClipPlanes] = {};
        // ES 1.1's alpha test, which ES 2.0 replaced with `discard` and which
        // an app of this age uses to cut a glyph out of the quad it is drawn
        // on. Without it the letters are there, and so is every texel around
        // them.
        //
        // The comparison is kept rather than folded into the variant, so eight
        // functions cost one uniform instead of eight shaders; only "on or
        // off" needs a variant of its own, because a shader with no test in it
        // must not pay for one.
        bool alpha_test = false;
        int alpha_func = 0x0207;  // GL_ALWAYS
        float alpha_ref = 0.0f;
        // ES 1.1's fog, which ES 2.0 removed along with everything else the
        // fixed pipeline did. Eight enables across six of the staged apps, and
        // every parameter set at least five times, counted out of their own
        // code by tools/gl_census.py --enums -- so it is a feature they use
        // and not one they only switch off.
        //
        // The mode carries GL's own enum for the same reason alpha_func does:
        // nothing has to be mapped on the way in, and the shader compares
        // against the number the guest passed.
        // ES 1.1's lighting, which is a pipeline rather than a blend: a normal
        // per vertex, a matrix to take it to eye space, a material, and up to
        // eight lights each with a position, three colours, three attenuation
        // terms and a spot cone. Seven of the staged apps enable GL_LIGHTING
        // and eleven set a light's diffuse colour, counted out of their own
        // code by tools/gl_census.py --enums.
        //
        // The defaults are the specification's own, and they matter more here
        // than anywhere else in this file: a guest that enables lighting and
        // sets only the pieces it cares about is relying on every other piece
        // being what GL says it is. Light zero's diffuse and specular are
        // white and every other light's are black -- which is why a guest can
        // enable GL_LIGHT0 alone and see something.
        bool lighting_on = false;
        bool light_on[kLights] = {};
        float light_ambient[kLights][4] = {};
        float light_diffuse[kLights][4] = {};
        float light_specular[kLights][4] = {};
        // In eye coordinates, which is where glLightfv(GL_POSITION) puts it:
        // the modelview standing at the call transforms it, once, and the
        // light stays there however the modelview moves afterwards. w = 0 is
        // a direction rather than a place.
        float light_position[kLights][4] = {};
        // Constant, linear and quadratic.
        float light_atten[kLights][3] = {};
        float light_spot_dir[kLights][3] = {};
        float light_spot_exp[kLights] = {};
        float light_spot_cutoff[kLights] = {};
        float mat_ambient[4] = {0.2f, 0.2f, 0.2f, 1.0f};
        float mat_diffuse[4] = {0.8f, 0.8f, 0.8f, 1.0f};
        float mat_specular[4] = {0.0f, 0.0f, 0.0f, 1.0f};
        float mat_emission[4] = {0.0f, 0.0f, 0.0f, 1.0f};
        float mat_shininess = 0.0f;
        float scene_ambient[4] = {0.2f, 0.2f, 0.2f, 1.0f};
        // GL_COLOR_MATERIAL, which takes the ambient and diffuse material from
        // the vertex colour instead of from glMaterial. Six apps enable it.
        bool color_material = false;
        // The current normal, which is what a vertex gets when GL_NORMAL_ARRAY
        // is off. GL's default is +z.
        float normal[3] = {0.0f, 0.0f, 1.0f};
        // GL_NORMALIZE and GL_RESCALE_NORMAL, which decide what happens to a
        // normal after the matrix has had it. Three apps enable the first and
        // eight the second; they are one bit in the shader because rescale is
        // normalize's cheap approximation and doing the full job for both is
        // right wherever rescale would have been.
        bool normalize = false;
        bool fog_on = false;
        // GL's own default, which a guest that switches the fog on and names
        // no mode is drawn with.
        int fog_mode = 0x0800;  // GL_EXP
        float fog_color[4] = {0.0f, 0.0f, 0.0f, 0.0f};
        float fog_start = 0.0f;
        float fog_end = 1.0f;
        float fog_density = 1.0f;
        // Vertex, texture coordinate, colour, matrix index and weight, in the
        // attribute slots the generated shaders bind those names to.
        // Vertex, texture coordinate, colour, matrix index, weight, normal, the
        // second unit's texture coordinates, and the point size array -- the
        // eighth, which a particle system fills with one size per point.
        bool array_on[8] = {false, false, false, false, false, false, false, false};
        // OES_vertex_array_object, which an ES 1.1 context's list names as
        // the device's did, where an object keeps the client arrays' switches
        // and pointers as well. The pointers are attribute pointers the
        // backend keeps per object; the switches decide the variant here, and
        // with what the bridge keeps of each array (array_) they are put back
        // by a bind: the bound object's are in array_on and array_, the
        // others' below, by name. See the glBindVertexArray arm.
        struct VertexArrayObject {
            bool array_on[8] = {false, false, false, false, false, false, false, false};
            ClientArray array[8];
        };
        uint32_t vao = 0;
        std::unordered_map<uint32_t, VertexArrayObject> vaos;
        // GL_POINT_SPRITE_OES, and whether the draw being bound is GL_POINTS:
        // a sprite's coordinates replace a unit's only for points, so a guest
        // that leaves the switch on draws its quads as it always did.
        bool point_sprite_on = false;
        bool drawing_points = false;
        // Set by the first fixed-function entry point, and what tells a draw
        // whether it belongs to this pipeline or to a guest with shaders of
        // its own.
        bool started = false;
        // One program per variant, built the first time a draw needs it.
        unsigned program[kVariants] = {};
        // And the variants that could not be built. ffBind asks for one on
        // every draw, and a shader that would not compile will not compile on
        // the next draw either; without this the report -- which prints the
        // whole shader source -- repeats per draw, and the run that found the
        // ES 1.1 context bug left 249,760 copies of it in a 77 MB log.
        bool refused[kVariants] = {};
        // The context both of the above belong to. A program name means nothing
        // in another context and neither does the verdict that it could not be
        // made, so an app that rebuilds its context gets a fresh attempt rather
        // than a name the new context has never heard of.
        void* context = nullptr;
        // Written out by hand rather than left to a brace list, which at this
        // many variants says nothing a reader can check: -1 is what GL answers
        // for a uniform a variant does not declare, and every one of these is
        // that until the variant is built.
        // GL_NORMALIZE and GL_RESCALE_NORMAL are two switches, and a guest
        // turns one on and the other off in the same breath. Held apart for
        // that reason alone -- what the shader does about either is the same
        // thing -- because one flag for both means the disable undoes the
        // enable. See renormalises().
        bool rescale_normal = false;
        int u_mvp[kVariants], u_rgb[kVariants], u_alpha[kVariants];
        int u_texture[kVariants], u_palette[kVariants], u_env_scale[kVariants];
        int u_alpha_func[kVariants], u_alpha_ref[kVariants];
        int u_texmtx[kVariants];
        int u_point_size[kVariants];
        int u_point_range[kVariants];
        FixedFunction() {
            // Light zero is white and the rest are black, which is GL's own
            // table and the reason enabling GL_LIGHT0 alone lights anything.
            light_diffuse[0][0] = light_diffuse[0][1] = light_diffuse[0][2] = 1.0f;
            light_specular[0][0] = light_specular[0][1] = light_specular[0][2] = 1.0f;
            for (int i = 0; i < kLights; ++i) {
                light_diffuse[i][3] = light_specular[i][3] = 1.0f;
                light_ambient[i][3] = 1.0f;
                // Straight down the eye's -z, which is where GL puts an
                // untouched light: position (0, 0, 1, 0) is a direction.
                light_position[i][2] = 1.0f;
                light_atten[i][0] = 1.0f;
                light_spot_dir[i][2] = -1.0f;
                light_spot_cutoff[i] = 180.0f;
            }
            for (int i = 0; i < kVariants; ++i) {
                u_mvp[i] = u_rgb[i] = u_alpha[i] = u_texture[i] = u_palette[i] = -1;
                u_env_scale[i] = -1;
                u_alpha_func[i] = u_alpha_ref[i] = u_texmtx[i] = -1;
                u_point_size[i] = u_point_range[i] = -1;
            }
        }
    };
    FixedFunction ff_;
    // ff_ back to a fresh context's state, made where it lies. Not
    // `ff_ = FixedFunction{}`: that builds the four hundred kilobytes on the
    // caller's stack first, and the caller can be a guest thread, whose host
    // stack is half a megabyte with the interpreter's frames already on it.
    // A guest that made its context current on such a thread, deep in a
    // call, wrote the temporary past the end of the stack.
    void ffReset() {
        ff_.~FixedFunction();
        ::new (static_cast<void*>(&ff_)) FixedFunction();
    }
    // Whether a normal is put back to unit length before it is lit. Rescale is
    // normalize's cheap approximation -- exact only for a uniform scale -- so
    // doing the exact thing for either is right wherever the approximation
    // was, and either switch alone is enough to ask for it.
    bool renormalises() const { return ff_.normalize || ff_.rescale_normal; }
    // The program the guest chose for itself, which an app that mixes the two
    // pipelines sets before each of its own draws and leaves at zero for the
    // rest.
    uint32_t guest_program_ = 0;
    // Which stack glMatrixMode's mode means. The first two are themselves; the
    // texture mode means the *active unit's* stack, which is what ES 1.1 says
    // and what a guest that gives two units two matrices depends on.
    int ffStack() const {
        return ff_.mode < FixedFunction::kTexStack0
                   ? ff_.mode
                   : FixedFunction::kTexStack0 + ff_.active_unit;
    }
    // The matrix glMatrixMode currently points at, which while the palette is
    // selected is one of its and not the top of any stack.
    float* ffTop() {
        const int s = ffStack();
        return ff_.palette_mode ? ff_.palette[ff_.palette_at]
                                : ff_.stack[s][ff_.top[s]];
    }
    void ffBegin();
    // Whether the calls that are ES 1.1's own have a context of it: any but one
    // the guest asked for at ES 2.0 and has made no such call in.
    bool ffHere() const;
    // The switch of ES 1.1 that nothing here is drawn by, or null.
    bool* ffUndrawn(unsigned cap);
    // A value of ES 1.1's own state, as every glGet gives it: how many numbers,
    // or 0 for a name that is none of it. `fraction` as in wholeOfGl.
    int ffState(unsigned pname, float out[16], bool* fraction);
    // The fixed-function switches and the client arrays, copied out for
    // es1Enabled and es1ArrayQuery.
    Es1Switches es1Switches() const;
    void es1Arrays(Es1Array out[8]) const;
public:
    // Forget everything the fixed-function shim is holding, so the next
    // ffBegin starts from GL's defaults.
    //
    // Of one context, now that the state is the context's: see
    // ffFollowContext. Called when a context goes (Metal) or takes its first
    // drawable while another already has one (the OpenGL ES backend). Every
    // field of FixedFunction is this side's copy of what a guest last said,
    // and one session can host many games: a colour one of them set was left
    // for the next to be drawn through, under both backends. Not done inside
    // ffBegin, which is reached from GL entry points with any context current
    // and once wiped a running guest's matrices mid-frame.
    void ffForget(const void* context);
    // Puts away the state of the context the last call ran under and takes out
    // the one the current context has, or GL's defaults for a context that has
    // none yet. ES 1.1's state -- the enables, the current colour, the matrix
    // stacks, the texture environment -- is a context's, as ES 2.0's bindings
    // are. It was one copy for the process, and a second context's surface
    // wiped it: a guest that makes a context for an editor of its own and goes
    // back to its first one drew every draw after that as a flat white quad
    // with GL_TEXTURE_2D forgotten.
    void ffFollowContext();
private:
    const void* ff_owner_ = nullptr;
    bool ff_owner_known_ = false;
    std::unordered_map<const void*, FixedFunction> ff_saved_;
    void ffPostMultiply(const float* m);
    bool ffProgram(int variant);
    // False when the variant this draw needs could not be built. The draw must
    // not go ahead then: nothing has bound a program, so it would run under
    // whichever one the last draw left in use, with that draw's uniforms. GL
    // itself drops a draw with no usable program and raises
    // GL_INVALID_OPERATION, and drawing the wrong thing is worse than drawing
    // nothing -- a clipped textured quad rendered by the untextured variant
    // comes out as a flat white rectangle over the picture it was meant to be.
    bool ffBind();
    // glGetString results copied into guest memory, so repeated calls return
    // the same guest address rather than leaking a new copy each time.
    std::unordered_map<std::string, uint32_t> strings_;

    // The fences the guest holds (glFenceSync), by the GLsync it was given for
    // each. A GLsync is a pointer, and neither backend's fits a guest's 32
    // bits, so the guest's is the address of a word of its own heap: not zero,
    // which would say that there was no fence, no other fence's while this one
    // lives, and somewhere it can read.
    struct GuestSync {
        __GLsync* host = nullptr;
        // Threads inside a glClientWaitSync on it, and whether it was deleted
        // under them: the last of them out deletes the host's.
        int waiting = 0;
        bool deleted = false;
    };
    std::unordered_map<uint32_t, std::shared_ptr<GuestSync>> syncs_;

    // What GL_OES_draw_texture needs and an ES 2.0 context does not keep.
    //
    // The extension draws a screen-aligned quad in window coordinates and
    // takes the part of the texture to draw from GL_TEXTURE_CROP_RECT_OES --
    // a four-integer texture parameter ES 2.0 does not have, so forwarding it
    // to the driver would raise GL_INVALID_ENUM and store nothing. The
    // texture's own size is needed too, to turn those texels into
    // coordinates, and ES 2.0 has no glGetTexLevelParameter to ask with.
    //
    // Keyed by texture name, so a guest that sets a crop rect once per texture
    // and then binds them in turn -- which is what a sprite engine of the era
    // does -- gets each one back.
    struct DrawTex {
        // Plain ints: this header is read where the GL types are not declared.
        int32_t crop[4] = {0, 0, 0, 0};
        int32_t w = 0, h = 0;
    };
    std::unordered_map<unsigned, DrawTex> draw_tex_;
    // How many quads GL_OES_draw_texture has drawn, so a few of them can say
    // where they went. See drawTexOES.
    unsigned long long draw_tex_count_ = 0;
    // The record for the texture bound to the active unit, made if absent.
    DrawTex& drawTexBound();
    // The quad itself. False only when there is nothing to draw it with.
    bool drawTexOES(float x, float y, float z, float w, float h);

    // A buffer range the guest has mapped, one per buffer target.
    //
    // Mapping is the one ES 3.0 call whose answer cannot come from the backend
    // alone. Both backends can produce a host address -- the driver maps its
    // own storage, and a Metal buffer's contents pointer *is* the storage --
    // and neither of those has a 32-bit name the guest could write through.
    // So the guest is given a block of its own window instead, the backend's
    // range is copied into it at the map and out of it at the unmap, and this
    // is what remembers which block belongs to which mapping.
    //
    // Keyed by the buffer's name, because a mapping is the buffer's: the
    // unmap and the flush name a target and mean whatever is bound to it then,
    // and a guest maps its vertices and its indices together, one after the
    // other through one target. Kept by target, the second map took the
    // first's place, and what the guest wrote through the first went nowhere
    // -- every vertex of every frame of a game read back as zero.
    struct Mapping {
        uint32_t guest = 0;    // the block inside the guest's window
        void* host = nullptr;  // what the backend handed back
        uint32_t length = 0;
        uint32_t access = 0;
    };
    std::unordered_map<uint32_t, Mapping> mapped_;

    // The mapping of a buffer whose storage is replaced or which is deleted
    // is over without an unmap, as GL says, and so is the guest's block.
    void forgetMapping(GuestHeap& heap, uint32_t buffer);
};

}  // namespace ios32
