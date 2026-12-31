// OpenGL ES 2.0 on Metal, for the subset a 32-bit iOS app can ask for.
//
// The reason this exists is measurable rather than architectural. On an Apple
// Silicon Mac the iOS Simulator answers OpenGL ES out of "Apple Software
// Renderer" -- every triangle is filled by the CPU -- and a profile of a
// guest at its title screen put 7348 of 8171 main-thread samples inside
// gldRenderFillPolygonPtr. Metal in the same simulator runs on the real GPU.
// The emulation was never the bottleneck; the renderer under it was.
//
// It replaces the framework's entry points rather than wrapping them. Every
// function here has the signature GL gives it, so the argument decoding in
// gles_bridge.mm is shared between the two backends and only the implementation
// differs -- the same arrangement as the interpreter and the recompiler, where
// the slower path stays present and stays correct so the faster one has
// something to be checked against.
//
// GL ES 2.0 is a large specification and this is not all of it. The subset is
// what the guests met so far reach for, which is most of what a game of that
// era reaches for; anything outside it raises GL_INVALID_OPERATION and says so
// once, rather than drawing something almost right.
#pragma once

#include <cstddef>
#include <cstdint>
#include <string>
#include <vector>

namespace ios32 {

// OES_compressed_paletted_texture, which every ES 1.1 implementation took and
// Metal has no format for: the ten internal formats 0x8B90..0x8B99, a palette
// of 16 or 256 entries followed by the indices of |level|+1 mip levels, the
// largest first. Expands them to RGBA8, one buffer per level, and says false
// for a format that is not one of the ten or data too short to hold them.
// A pure function so that m32run can check it against hand-made textures.
bool expandPalettedTexture(uint32_t internalformat, int32_t level, int32_t width,
                           int32_t height, const uint8_t* data, size_t size,
                           std::vector<std::vector<uint8_t>>* levels);

// Brings up the device and the command queue, and takes over the GL entry
// points from this moment on. Returns false with a reason if Metal is
// unavailable, which is the cue to stay on GL.
//
// This runs before the guest has a drawable, deliberately. The alternative --
// waiting for -renderbufferStorage:fromDrawable: -- leaves any texture or
// buffer the guest created beforehand living in the other backend, and half a
// renderer in each is worse than either.
bool metalGlEnable(std::string* err);

// Drops everything the app that has just stopped left here, and puts GL's own
// state back to its defaults. The renderer is one per process where a session
// is not, so without this the next app inherits the last one's bound buffers,
// enabled arrays and blend mode -- and draws its first frame through them.
void metalGlReset();

// Lets go of the layers sessions before this one drew into. Called as a
// session starts, ahead of metalGlReset, and nowhere else: see
// retiredLayers in metal_gl.mm for why a layer is not let go of any sooner.
void metalGlLetGoOfRetiredLayers();
// What kEAGLDrawablePropertyRetainedBacking asks for. An EAGL colour
// renderbuffer keeps what was in it across a present, so an app that has asked
// for that may draw only what changed; a CAMetalLayer hands out a fresh
// drawable from a pool instead. Set from -setDrawableProperties:.
void metalGlSetRetainedBacking(bool on);

// Attaches the CAMetalLayer the guest was handed in place of its CAEAGLLayer.
// Until this arrives there is nothing to draw into and draws are dropped, which
// is the same thing GL does before its renderbuffer has storage.
bool metalGlAttachLayer(void* layer, std::string* err);
// -renderbufferStorage:fromDrawable: with no drawable, which takes the
// drawable's storage away from the bound renderbuffer. The layer and what it
// shows are left as they are.
void metalGlDetachDrawable();
// The guest chose its layer's scale itself -- -setContentsScale: on the layer, or
// the view's contentScaleFactor, which the backend sees set (watchForAChosenScale).
// A layer it never chose one for gets CAEAGLLayer's default of 1 when storage is
// made for it; see metalGlAttachLayer. A `scale` of 0 takes the choice back.
void metalGlNoteScaleChosen(void* layer, double scale);
// The scale a guest view drawn with GL was never given and is drawn at, or 0
// for a view that is not one of those: a guest's own view (not GLKView's)
// whose layer is the backend's and whose scale nobody chose. That is
// CAEAGLLayer's default of 1, or the guest screen's for a view whose class
// has a -drawRect: of its own (see eaglDefaultScale). -contentScaleFactor
// answers it, as the layer is drawn; see the bridge. And the scale a guest did
// choose, which its layer has not while it is held at its storage's.
float metalGlViewEAGLDefaultScale(void* view);

// True once metalGlEnable has succeeded. Every entry point forwards to the
// framework until then, so an app that never reaches the Metal path behaves
// exactly as it did.
bool metalGlActive();

// The context the asking guest has made current, or null: what +currentContext
// answers it. The fixed-function shim keeps its state by this; see
// GlesBridge::ffFollowContext.
const void* metalGlCurrentContext();

// The API that context was asked for at -- 1, 2 or 3 -- or 0 for none.
int metalGlContextAPI();

// The program in use there. ES 1.1 has no name for it, and one of its contexts
// asked through glGetIntegerv leaves GL_INVALID_ENUM where the guest reads its
// own errors.
unsigned metalGlProgramInUse();

// A float of GL's state as glGetIntegerv gives it: the nearest integer, a half
// away from zero, and for a `fraction` -- a colour, a depth, a normal, which
// run to one -- that much of the largest integer.
inline int wholeOfGl(float value, bool fraction) {
    if (!fraction) return static_cast<int>(value < 0.0f ? value - 0.5f : value + 0.5f);
    const double v = value < -1.0f ? -1.0 : value > 1.0f ? 1.0 : static_cast<double>(value);
    return static_cast<int>(v * 2147483647.0);
}

// Which session's names GL is handing out: a count that moves on at
// metalGlReset, and when a context goes. A program or a texture named in one
// session is nothing in the next -- the names start again from one -- and a
// context's address may be the next context's, so whatever keeps a name or a
// context across calls keeps this beside it. See the GLKBaseEffect stand-in's
// programs.
uint64_t metalGlSession();

// Whether the texture bound to a unit has an image yet -- the unit asked
// about, not the active one. A fixed-function draw samples unit 0 (and unit 1
// when it is on) whichever unit glActiveTexture last selected: a guest can keep
// a stack of units and draw with the one above its texture selected, so asking
// the active unit said unit 1, with nothing bound, and every one of its draws
// went untextured.
//
// ES 1.1 and ES 2.0 disagree about what sampling an incomplete texture means,
// and only the caller knows which set of rules the guest is playing by -- so
// the question is answered here and decided there. See incompleteTexture.
//
// Answered whichever backend is running, and not only under Metal. Both are ES
// 2.0 underneath, so both sample an incomplete texture as opaque black, and the
// ES 1.1 guest needs the other rule from both. gl_dispatch.h routes every GL
// entry point through this file, so the uploads and the bindings are recorded
// on the way past even when the call is being forwarded to the real driver.
bool metalGlUnitTextureHasImage(int unit);
// The base format of the image the texture bound to `unit` was last given:
// GL_ALPHA, GL_RGB, GL_LUMINANCE, GL_LUMINANCE_ALPHA or GL_RGBA, as the guest
// named it to glTexImage2D, and a compressed image's as its format has or
// has not an alpha. ES 1.1's texture environment combines a texture by the
// components it has -- see ffFragmentSource -- and the sampler answers four
// whatever they are. Kept on both backends, like the answer above; GL_RGBA
// for a unit with nothing bound or no image.
unsigned metalGlUnitTextureBaseFormat(int unit);

// Makes the texture `name` of the current context a view of a CVPixelBuffer's
// IOSurface, so that what is drawn into it is in the buffer and what is in the
// buffer is what it samples -- what CVOpenGLESTextureCache's textures are. For
// a buffer of one plane of 32BGRA or 32RGBA with an IOSurface, under Metal;
// false for anything else, which the caller answers with a copy.
bool metalGlTextureFromPixelBuffer(uint32_t name, void* pixel_buffer);
// Commits what has been drawn so far without waiting for it, the way glFlush
// does: a buffer drawn into through such a texture is read by the guest next.
void metalGlCommitDrawn();

// Ends the frame: closes the encoder, commits, and presents the drawable.
// Called from the guest's -presentRenderbuffer:.
void metalGlPresent();

// One thread at a time inside the renderer.
//
// The state this file keeps is one per process -- a command buffer, the encoder
// open on it, the target that encoder is drawing into -- and two guest threads
// reach it. A GL call is a trap and arrives with the bridge's section held; a
// present is a host method and arrives with it dropped, because the section
// covers the bridge and not the framework. Those two do not exclude each other,
// and a guest can do both at once: GPUImage's camera chain draws its filter into
// a texture from a queue thread while Unity presents on the main one.
//
// The first half of that cost a crash already -- `commit an already committed
// command buffer', fixed by taking the buffer out of the state before
// committing it -- and the note left there said the rest of State was shared on
// the same terms. This is the rest of it arriving: `A command encoder is
// already encoding to this command buffer', an assertion inside Metal, after
// two threads both read s.enc as nil and both asked the same buffer for an
// encoder.
//
// Recursive, because a GL entry point may call another (the OES spelling
// retries under its core name) and because the bridge takes it around a whole
// call whose body takes it again.
//
// It must be held only across this side's own code. A path that runs guest
// instructions takes the bridge's section, and one thread holding the renderer
// while it wants the section, against another holding the section while it
// wants the renderer, is a cycle. -[Ios32GLKView display] is where that is
// visible: it calls the guest's -drawRect: between two pieces of ours, and
// only the two pieces take this.
//
// A per-context command buffer is the other answer, and the better one, but it
// is a change to how every frame is put together rather than a rule about who
// may be inside one at a time.
class GlLock {
public:
    GlLock();
    ~GlLock();
    GlLock(const GlLock&) = delete;
    GlLock& operator=(const GlLock&) = delete;
};

// The inverse, for a guest that waits for the GPU: inside this scope the
// calling thread holds none of the renderer, however many times it had taken
// it -- a call under its APPLE or EXT name has it twice.
//
// A wait can be as long as the guest likes, and what it waits for may be
// another thread's to hand over: held, the renderer stops every other guest
// thread's drawing for all of it, and a fence in a buffer only that thread
// would commit is a wait for itself. Made before the bridge's section and turn
// are let go of and ended after they are back (see OutsideTheBridge), which is
// the order a GL call takes the two in.
class OutsideTheRenderer {
public:
    OutsideTheRenderer();
    ~OutsideTheRenderer();
    OutsideTheRenderer(const OutsideTheRenderer&) = delete;
    OutsideTheRenderer& operator=(const OutsideTheRenderer&) = delete;

private:
    const int held_;
};

// The drawable's size in pixels, which is what the guest asks for through
// glGetRenderbufferParameteriv when it sizes its projection.
void metalGlDrawableSize(int* w, int* h);

// The guest address the draw about to be issued returns to, for the draw
// diagnostics. Only the bridge holds the guest's registers and only the
// backend knows which draw is which, so the two are joined here rather than by
// matching two logs against each other after the fact.
void metalGlNoteDrawOrigin(uint32_t guest_lr);

// How many bytes can be read from a client-side array pointer, asked of the
// side that owns the memory it points into. A client array is a bare address
// with nothing behind it to say where it ends, and a guest that hands over a
// pointer read out of a null object puts the gather on an unmapped page of the
// launcher. Answering SIZE_MAX means the pointer is not the guest's and is not
// bounded here.
using MetalGlClientExtent = size_t (*)(const void* p, const void* ctx);
void metalGlNoteClientExtent(MetalGlClientExtent fn, const void* ctx);

// The matrix a fixed-function draw is about to be made with, for the renderer
// to tell whether the guest is drawing its picture a quarter turn round into the
// drawable: flat or perspective, as long as it sees the picture face-on. See
// watchTheTurn.
void metalGlNoteFixedFunctionMvp(const float* mvp);

// Whether a guest that draws portrait into a surface turned to its window has
// done so for long enough to have its view given the old shape back: the
// frames it has presented that way in a row, the seconds since the first of
// them, and what says so -- a viewport that is the drawable's transpose, a
// drawable that is the transpose of its layer, a face-on projection that
// swaps the axes.
//
// Thirty presents in a row, since a guest between a resize and the storage it
// gives in answer draws a frame or two the old way. But a count of presents
// is a wait only for a guest that draws every frame. A guest that presents
// when its picture changes and at no other time can present four to six
// frames in a whole session, and its picture stayed squeezed into the turned
// view for all of it. Where the evidence is the surface itself --
// `note_is_the_storage`: the shape noted on the layer times the layer's scale
// is the surface to the pixel, so the surface was given once in the shape the
// view had and has not been made again since the view was turned -- nothing a
// later frame draws can add to it, and what is waited for is the time a guest
// might take to answer the resize: half a second from the first such present.
// The renderer looks again by itself then, for a guest that has stopped
// drawing. Evidence of the viewport or the projection alone is one frame's
// drawing and keeps its thirty presents. See watchTheTurn and m32run
// --given-back.
bool aTurnedDrawingIsGivenBack(int presents, double seconds, bool viewport_turned,
                               bool storage_turned, bool projection_turned,
                               bool note_is_the_storage);
// The seconds waited where the note is the storage; see above.
constexpr double kTurnedStorageWait = 0.5;

// The drawable's size before its view was given its old shape back, and the
// scale it was drawn at, while the bound framebuffer is that drawable; false
// otherwise. A guest that built its fixed-function projection from the
// surface it was given at first, and never again, is drawn with the one the
// device would have had it build. See watchTheTurn.
bool metalGlTurnedBackFrom(int* w, int* h, float* scale);

// Counts for the heartbeat: draws issued and pipeline states compiled. A
// pipeline count that keeps climbing means the cache key is too specific.
struct MetalGlStats {
    // Frames actually handed to the display. The callback count in the
    // heartbeat is every guest callback, not every frame, so this is the only
    // number that is a frame rate.
    uint64_t presents = 0;
    uint64_t draws = 0;
    uint64_t pipelines = 0;
    uint64_t programs = 0;
    uint64_t vertex_bytes = 0;
    // Full-image uploads into an existing texture. The movie is drawn by
    // uploading each decoded picture into the same texture, so during
    // playback this counter *is* the movie's frame rate -- presents only say
    // how often the display link ran, not whether the picture moved.
    uint64_t tex_uploads = 0;
    // Render passes opened against something other than the drawable. A guest
    // that composites its scene from an offscreen buffer draws nothing anybody
    // can see until this moves, and a framebuffer of its whose attachment was
    // never recognised leaves it at zero -- which is the difference between a
    // scene rendered somewhere else and a scene never rendered at all.
    uint64_t offscreen_passes = 0;
    // Draws that named a texture with no image and were given opaque black.
    // GL's own answer for an incomplete texture, and the count matters because
    // the alternative -- binding nothing -- silently hands the draw whichever
    // texture the previous one left at that sampler.
    uint64_t incomplete_binds = 0;
    // Command buffers and drawables the renderer took that are still alive,
    // whoever holds them. A few: the frames in flight and the one being
    // encoded. A count that climbs with `presents` is a holder -- an
    // autorelease pool that is never emptied was one. See LocalPool in
    // metal_gl/state_census.mm.
    int64_t live_command_buffers = 0;
    int64_t live_drawables = 0;
};
MetalGlStats metalGlStats();

}  // namespace ios32
