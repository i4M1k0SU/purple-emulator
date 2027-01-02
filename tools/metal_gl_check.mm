// Runs the Metal arm of OpenGL ES on this machine's GPU, through the door a
// guest comes in by, and prints what each call said and what was drawn.
//
// m32run has no Metal: the renderer (core/src/metal_gl.mm) and the bridge that
// decodes a guest's GL call (core/src/bridge/gles_bridge.mm) are stubs outside
// iOS. The two are compiled here as they are for iOS, over the iOS SDK's own
// GL headers and the few UIKit declarations they name (tools/metal_gl_host),
// and linked against the rest of the core. Nothing in them is changed for it.
// What this has no part of is the drawable -- a layer on a screen -- so every
// case draws into a texture of its own; `ground` alone gives layers their
// storage, and draws nothing.
//
// A call is made as a guest makes it: by name, its arguments in r0 to r3 and
// then on the stack, its pointers into guest memory.
//
//     build/metal_gl_check sync|instancing|matrices|queries|storage|uniforms|lights|state|ground
//
// Each prints `name: value` lines, with a GL error as the hexadecimal glGetError
// gave after the call. tests/checks/graphics.py has what each should be. Exit 1
// when something could not be made, 2 with no GPU to ask.
#import <GLKit/GLKit.h>
#include <simd/simd.h>

#include <atomic>
#include <chrono>
#include <cstdarg>
#include <cstdio>
#include <cstring>
#include <initializer_list>
#include <string>
#include <thread>
#include <type_traits>
#include <vector>

#include "ios32/gles_bridge.h"
#include "ios32/gl_dispatch.h"
#include "ios32/metal_gl.h"

// The property the renderer gives the layer, which was CAEAGLLayer's.
@interface CAMetalLayer (Ios32MetalGlCheck)
@property(nonatomic, copy) NSDictionary* drawableProperties;
@end

// Its glUniform4fv and the rest are the renderer's, by gl_dispatch.h.
#import "devprobe/cases/fw_gles_uniforms.h"

// The classes the renderer names and never meets here: no layer, no view and
// no context is made.
@implementation UIView
- (void)drawRect:(CGRect)rect {
}
@end
@implementation UIImage
+ (UIImage*)imageWithCGImage:(CGImageRef)image scale:(CGFloat)scale orientation:(UIImageOrientation)orientation {
    return nil;
}
@end
@implementation UIWindow
@end
@implementation GLKView
- (void)bindDrawable {
}
- (void)display {
}
@end
@implementation NSValue (Ios32MetalGlHost)
- (CGSize)CGSizeValue {
    return self.sizeValue;
}
+ (NSValue*)valueWithCGSize:(CGSize)size {
    return [self valueWithSize:size];
}
@end
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wincomplete-implementation"
@implementation EAGLContext
+ (EAGLContext*)currentContext {
    return nil;
}
+ (BOOL)setCurrentContext:(EAGLContext*)context {
    return YES;
}
@end
#pragma clang diagnostic pop

namespace {

using namespace ios32;
using Clock = std::chrono::steady_clock;

constexpr uint32_t kHeap = 0x10000000, kHeapSize = 0x400000, kStackSize = 0x10000;
constexpr uint32_t kUnanswered = 0xDEADBEEF;
constexpr uint64_t kIgnored = ~0ull;

double msSince(Clock::time_point then) {
    return std::chrono::duration<double, std::milli>(Clock::now() - then).count();
}

struct Machine {
    GuestMemory memory;
    GuestHeap heap;
    GlesBridge gles;

    bool start(std::string* err) {
        if (!memory.reserve(err) ||
            !memory.mapRange(kHeap, kHeapSize + 2 * kStackSize, kProtRead | kProtWrite, err) ||
            !memory.commit(err))
            return false;
        heap.init(&memory, kHeap, kHeapSize);
        return true;
    }
};

// A guest thread: its registers, its stack -- there are two -- and the calls it
// makes.
class Thread {
public:
    explicit Thread(Machine& machine, uint32_t stack = 0) : m_(machine) {
        cpu_.sp() = kHeap + kHeapSize + (stack + 1) * kStackSize - 0x100;
    }

    uint32_t gl(const std::string& name, std::initializer_list<uint32_t> args) {
        size_t i = 0;
        for (uint32_t a : args) {
            if (i < 4) cpu_.r[i] = a;
            else m_.memory.write<uint32_t>(cpu_.sp() + 4 * uint32_t(i - 4), a);
            ++i;
        }
        std::string err;
        if (m_.gles.call("_gl" + name, cpu_, m_.memory, m_.heap, &err)) return cpu_.r[0];
        printf("unanswered: gl%s\n", name.c_str());
        return kUnanswered;
    }
    uint32_t error() { return gl("GetError", {}); }

    template <class T>
    uint32_t put(const std::vector<T>& values) {
        const uint32_t size = uint32_t(values.size() * sizeof(T));
        const uint32_t at = m_.heap.alloc(size);
        memcpy(m_.memory.host(at), values.data(), size);
        return at;
    }
    uint32_t text(const char* s) { return put(std::vector<char>(s, s + strlen(s) + 1)); }
    uint32_t room(uint32_t size) { return put(std::vector<char>(size)); }
    uint8_t* host(uint32_t at) { return m_.memory.host(at); }
    uint32_t word(uint32_t at) { return m_.memory.read<uint32_t>(at); }
    uint64_t wide(uint32_t at) { return word(at) | uint64_t(word(at + 4)) << 32; }

    uint32_t gen(const char* kind) {
        const uint32_t at = put<uint32_t>({0});
        gl(kind, {1, at});
        return word(at);
    }

    // A program as the guest links one, each name bound to its location first:
    // linked and in use, or not linked.
    using Bound = std::vector<std::pair<const char*, uint32_t>>;
    uint32_t build(const std::string& vertex, const char* fragment, const Bound& bound, bool* ok) {
        const uint32_t p = gl("CreateProgram", {});
        for (const auto& [type, source] :
             {std::pair{0x8B31u, vertex.c_str()}, std::pair{0x8B30u, fragment}}) {
            const uint32_t s = gl("CreateShader", {type});
            gl("ShaderSource", {s, 1, put<uint32_t>({text(source)}), 0});
            gl("CompileShader", {s});
            gl("AttachShader", {p, s});
        }
        for (const auto& [name, index] : bound) gl("BindAttribLocation", {p, index, text(name)});
        gl("LinkProgram", {p});
        *ok = programiv(p, 0x8B82);
        if (*ok) gl("UseProgram", {p});
        return p;
    }
    uint32_t program(const std::string& vertex, const char* fragment, const Bound& bound) {
        bool ok = false;
        const uint32_t p = build(vertex, fragment, bound, &ok);
        if (!ok) {
            printf("unlinked: %s\n", vertex.c_str());
            exit(1);
        }
        return p;
    }
    // One whose attributes are bound in a row from 0.
    uint32_t program(const char* vertex, const char* fragment,
                     std::initializer_list<const char*> attributes) {
        Bound bound;
        for (const char* name : attributes) bound.push_back({name, uint32_t(bound.size())});
        return program(vertex, fragment, bound);
    }
    uint32_t programiv(uint32_t p, uint32_t pname) {
        const uint32_t value = put<uint32_t>({0});
        gl("GetProgramiv", {p, pname, value});
        return word(value);
    }

    // A texture to draw into, with a depth buffer, bound, cleared to black and
    // the farthest depth.
    uint32_t target(uint32_t w, uint32_t h) {
        const uint32_t texture = gen("GenTextures");
        gl("BindTexture", {0x0DE1, texture});
        gl("TexImage2D", {0x0DE1, 0, 0x1908, w, h, 0, 0x1908, 0x1401, 0});
        const uint32_t depth = gen("GenRenderbuffers");
        gl("BindRenderbuffer", {0x8D41, depth});
        gl("RenderbufferStorage", {0x8D41, 0x81A5, w, h});
        const uint32_t framebuffer = gen("GenFramebuffers");
        gl("BindFramebuffer", {0x8D40, framebuffer});
        gl("FramebufferTexture2D", {0x8D40, 0x8CE0, 0x0DE1, texture, 0});
        gl("FramebufferRenderbuffer", {0x8D40, 0x8D00, 0x8D41, depth});
        if (gl("CheckFramebufferStatus", {0x8D40}) != 0x8CD5) {
            puts("no framebuffer");
            exit(1);
        }
        gl("Viewport", {0, 0, w, h});
        clear();
        return framebuffer;
    }
    void clear() {
        gl("ClearColor", {0, 0, 0, bits(1.0f)});
        gl("Clear", {0x4100});
    }

    static uint32_t bits(float f) {
        uint32_t v;
        memcpy(&v, &f, 4);
        return v;
    }

    // The bottom row of the target, a letter a pixel: r, g, b, w for one of
    // those at full, . for black, ? for anything else.
    std::string row(uint32_t w) {
        const uint32_t at = m_.heap.alloc(w * 4);
        gl("ReadPixels", {0, 0, w, 1, 0x1908, 0x1401, at});
        std::string s;
        for (uint32_t x = 0; x < w; ++x) {
            const uint32_t rgb = word(at + 4 * x) & 0xFFFFFF;
            s += rgb == 0 ? '.' : rgb == 0xFF ? 'r' : rgb == 0xFF00 ? 'g'
                 : rgb == 0xFF0000 ? 'b' : rgb == 0xFFFFFF ? 'w' : '?';
        }
        return s;
    }

private:
    Machine& m_;
    CpuState cpu_;
};

__attribute__((format(printf, 2, 3)))
void say(const std::string& name, const char* format, ...) {
    printf("%s: ", name.c_str());
    va_list args;
    va_start(args, format);
    vprintf(format, args);
    va_end(args);
    putchar('\n');
}

// ---------------------------------------------------------------- drawing

const char* const kFlat = "precision mediump float;\nvarying vec4 v;\nvoid main() { gl_FragColor = v; }\n";

// Work the GPU is at for a while: a square over the whole target, as many times
// as it takes, each a long loop. Blended, so that none of them hides another.
class Slow {
public:
    explicit Slow(Thread& t) : t_(t) {
        t_.target(256, 256);
        program_ = t_.program(
            "attribute vec4 p;\nvoid main() { gl_Position = p; }\n",
            "precision highp float;\nvoid main() {\n  float a = gl_FragCoord.x;\n"
            "  for (int i = 0; i < 2000; i++) a = fract(sin(a) * 43758.5453);\n"
            "  gl_FragColor = vec4(a * 0.001);\n}\n",
            {"p"});
        square_ = t_.put<float>({-1, -1, 1, -1, -1, 1, 1, 1});
        for (;; draws_ *= 2) {
            const auto from = Clock::now();
            draw();
            t_.gl("Finish", {});
            const double took = msSince(from);
            if (took > 400 || draws_ >= 1 << 14) break;
        }
    }
    // Draws for 400 ms and more, by the time it took the first time.
    void draw() {
        t_.gl("UseProgram", {program_});
        t_.gl("Disable", {0x0B71});
        t_.gl("Enable", {0x0BE2});
        t_.gl("BlendFunc", {1, 1});
        t_.gl("EnableVertexAttribArray", {0});
        t_.gl("VertexAttribPointer", {0, 2, 0x1406, 0, 0, square_});
        for (int i = 0; i < draws_; ++i) t_.gl("DrawArrays", {5, 0, 4});
        t_.gl("Disable", {0x0BE2});
    }

private:
    Thread& t_;
    uint32_t program_ = 0, square_ = 0;
    int draws_ = 1;
};

// ---------------------------------------------------------------- fences

struct Fences {
    Thread& t;
    std::string as;  // the spelling: "" for ES 3.0's names, "APPLE"

    uint32_t fence() { return t.gl("FenceSync" + as, {0x9117, 0}); }
    uint32_t wait(uint32_t sync, uint32_t flags, uint64_t ns) {
        return t.gl("ClientWaitSync" + as, {sync, flags, uint32_t(ns), uint32_t(ns >> 32)});
    }
    uint32_t get(uint32_t sync, uint32_t pname) {
        const uint32_t value = t.put<uint32_t>({0x55555555});
        t.gl("GetSynciv" + as, {sync, pname, 1, 0, value});
        return t.word(value);
    }
};

void sync(Machine& m, const std::string& as) {
    Thread t(m);
    Fences f{t, as};
    const auto name = [&](const char* what) { return as.empty() ? what : as + " " + what; };

    // One fence through its life, in a frame nobody has handed over.
    t.target(8, 8);
    t.gl("Clear", {0x4000});
    t.row(1);
    Slow slow(t);
    slow.draw();
    const uint32_t a = f.fence();
    say(name("a fence is a name the guest can read"), "%d", a && a != kUnanswered && m.memory.readable(a, 4));
    say(name("glIsSync of it, of another address and of zero"), "%x %x %x", t.gl("IsSync" + as, {a}) & 0xFF,
        t.gl("IsSync" + as, {a + 4}) & 0xFF, t.gl("IsSync" + as, {0}) & 0xFF);
    say(name("its type, condition, status and flags"), "%x %x %x %x", f.get(a, 0x9112), f.get(a, 0x9113),
        f.get(a, 0x9114), f.get(a, 0x9115));
    const uint32_t length = t.put<uint32_t>({7}), value = t.put<uint32_t>({7});
    t.gl("GetSynciv" + as, {a, 0x9112, 4, length, value});
    say(name("a length and a value"), "%x %x", t.word(length), t.word(value));
    t.gl("GetSynciv" + as, {a, 0x9113, 0, length, value});
    say(name("with no room for a value"), "%x %x", t.word(length), t.word(value));

    // Looked at without a flush it stays as it is, however long that is.
    std::string looks;
    for (int i = 0; i < 3; ++i) {
        looks += f.wait(a, 0, 0) == 0x911B ? 'e' : '?';
        std::this_thread::sleep_for(std::chrono::milliseconds(300));
    }
    say(name("three looks 300 ms apart, unflushed"), "%s", looks.c_str());
    // And with one it is signalled in the end.
    uint32_t said = f.wait(a, 1, 0);
    say(name("a look that flushes"), "%x", said);
    const auto from = Clock::now();
    while ((said = f.wait(a, 0, 0)) == 0x911B && msSince(from) < 20000) std::this_thread::yield();
    say(name("looked at until it is signalled"), "%x %x", said, f.get(a, 0x9114));
    say(name("a wait for one that is"), "%x", f.wait(a, 1, kIgnored));

    // Waits. The guest's time is two words, and a high one is four seconds.
    slow.draw();
    const uint32_t b = f.fence();
    auto at = Clock::now();
    said = f.wait(b, 1, 1000000);
    say(name("a wait of a millisecond"), "%x, %s", said, msSince(at) < 200 ? "soon" : "late");
    at = Clock::now();
    said = f.wait(b, 0, 1ull << 32);
    say(name("a wait of four seconds"), "%x, %s", said, msSince(at) < 4000 ? "before then" : "all of it");
    slow.draw();
    const uint32_t c = f.fence();
    say(name("a wait nobody flushed for"), "%x", f.wait(c, 0, kIgnored));

    // A wait holds nothing another thread needs, and outlives its fence's name. Calls it
    // held up would be answered as it ended, so what says otherwise is that they were
    // answered well before that. On a machine with other work the wait may be over before
    // they are made, or they may be long in the making: up to eight tries.
    bool beside = false;
    uint32_t got = 0, named = 0;
    for (int tries = 0; tries < 8 && !beside; ++tries) {
        slow.draw();
        const uint32_t d = f.fence();
        Clock::time_point ended;
        std::thread waiter([&] {
            Thread other(m, 1);
            Fences g{other, as};
            got = g.wait(d, 1, kIgnored);
            ended = Clock::now();
        });
        std::this_thread::sleep_for(std::chrono::milliseconds(50));
        t.gl("GetError", {});
        t.gl("DeleteSync" + as, {d});
        named = t.gl("IsSync" + as, {d}) & 0xFF;
        const auto answered = Clock::now();
        waiter.join();
        beside = ended - answered > std::chrono::milliseconds(50);
        if (got != 0x911C || named) break;
    }
    say(name("a wait whose fence was deleted under it"), "%x", got);
    say(name("another thread's calls beside a wait"), "%s, glIsSync %x", beside ? "answered" : "held up", named);

    // The waiting that is the GPU's to do, and what is refused.
    t.error();
    const uint32_t e = f.fence();
    t.gl("WaitSync" + as, {e, 0, ~0u, ~0u});
    say(name("glWaitSync"), "%x", t.error());
    t.gl("WaitSync" + as, {e, 1, ~0u, ~0u});
    const uint32_t flag = t.error();
    t.gl("WaitSync" + as, {e, 0, 5, 0});
    const uint32_t time = t.error();
    t.gl("WaitSync" + as, {e + 4, 0, ~0u, ~0u});
    say(name("glWaitSync of a flag, of a time, of no fence"), "%x %x %x", flag, time, t.error());
    uint32_t none = t.gl("FenceSync" + as, {0x9116, 0});
    const uint32_t condition = t.error();
    none |= t.gl("FenceSync" + as, {0x9117, 1});
    say(name("glFenceSync of another condition, of a flag"), "%x %x, %x", condition, t.error(), none);
    said = f.wait(e, 2, 0);
    const uint32_t bad_flag = t.error();
    say(name("glClientWaitSync of another flag"), "%x %x", said, bad_flag);
    said = f.wait(e + 4, 0, 0);
    say(name("glClientWaitSync of no fence"), "%x %x", said, t.error());
    f.get(e, 0x9111);
    const uint32_t pname = t.error();
    t.gl("GetSynciv" + as, {e, 0x9112, ~0u, 0, value});
    const uint32_t size = t.error();
    f.get(e + 4, 0x9112);
    say(name("glGetSynciv of another name, of a size below zero, of no fence"), "%x %x %x", pname, size,
        t.error());
    t.gl("DeleteSync" + as, {0});
    const uint32_t zero = t.error();
    t.gl("DeleteSync" + as, {e});
    const uint32_t once = t.error();
    t.gl("DeleteSync" + as, {e});
    say(name("glDeleteSync of zero, of a fence, of it again"), "%x %x %x", zero, once, t.error());

    // Integers as 64-bit ones: a sign kept, as many as the name has.
    t.gl("Viewport", {uint32_t(-3), 2, 40, 50});
    const uint32_t wide = t.put(std::vector<uint64_t>(5, 77));
    t.gl("GetInteger64v" + as, {0x0BA2, wide});
    say(name("the viewport"), "%lld %lld %lld %lld, %lld", (long long)t.wide(wide), (long long)t.wide(wide + 8),
        (long long)t.wide(wide + 16), (long long)t.wide(wide + 24), (long long)t.wide(wide + 32));
    t.gl("GetInteger64v" + as, {0x9111, wide});
    say(name("the longest the GPU waits"), "%lld, %lld", (long long)t.wide(wide), (long long)t.wide(wide + 8));
    say(name("errors left"), "%x", t.error());
}

// ------------------------------------------------------------- instancing

// Eight columns, a pixel each. An instance is a square over the first, moved
// along by its `at` and coloured by its `c`.
constexpr uint32_t kColumns = 8;
const char* const kMoved =
    "attribute vec2 p;\nattribute float at;\nattribute vec4 c;\nvarying vec4 v;\n"
    "void main() { v = c; gl_Position = vec4(p.x + at * 0.25, p.y, 0.0, 1.0); }\n";
const std::vector<float> kColumn = {-1, -1, -0.75, -1, -1, 1, -0.75, 1};
const std::vector<float> kColours = {1, 0, 0, 1, 0, 1, 0, 1, 0, 0, 1, 1, 1, 1, 1, 1};

void instancing(Machine& m, const std::string& as) {
    Thread t(m);
    const auto name = [&](const char* what) { return as.empty() ? what : as + " " + what; };
    const auto arrays = [&](uint32_t mode, uint32_t count, uint32_t n) {
        t.gl("DrawArraysInstanced" + as, {mode, 0, count, n});
    };
    const auto divisor = [&](uint32_t index, uint32_t n) { t.gl("VertexAttribDivisor" + as, {index, n}); };
    const auto array = [&](uint32_t index, uint32_t size, uint32_t at) {
        t.gl("EnableVertexAttribArray", {index});
        t.gl("VertexAttribPointer", {index, size, 0x1406, 0, 0, at});
    };
    // What a draw left, and the target black again for the next.
    const auto drawn = [&](const char* what) {
        say(name(what), "%s %x", t.row(kColumns).c_str(), t.error());
        t.clear();
    };

    t.target(kColumns, 1);
    t.program(kMoved, kFlat, {"p", "at", "c"});
    const uint32_t square = t.put(kColumn), colours = t.put(kColours);
    const uint32_t along = t.put<float>({0, 2, 4, 6, 1, 3, 5, 7});
    array(0, 2, square);
    array(1, 1, along);
    array(2, 4, colours);
    divisor(1, 1);
    divisor(2, 2);
    arrays(5, 4, 8);
    drawn("a place each and a colour for two");
    arrays(5, 4, 3);
    drawn("three of them");
    arrays(5, 4, 0);
    drawn("none of them");

    // The indexed draw, whose count of instances is on the stack.
    t.gl("DrawElementsInstanced" + as, {4, 6, 0x1401, t.put<uint8_t>({0, 1, 2, 2, 1, 3}), 8});
    drawn("indexed");
    const uint32_t indices = t.gen("GenBuffers");
    t.gl("BindBuffer", {0x8893, indices});
    t.gl("BufferData", {0x8893, 16, t.put<uint16_t>({9, 9, 0, 1, 2, 2, 1, 3}), 0x88E4});
    t.gl("DrawElementsInstanced" + as, {4, 6, 0x1403, 4, 5});
    drawn("indexed from a buffer");
    t.gl("BindBuffer", {0x8893, 0});

    // A fan, which Metal has not got.
    array(0, 2, t.put<float>({-1, -1, -0.75, -1, -0.75, 1, -1, 1}));
    arrays(6, 4, 8);
    drawn("fans");
    array(0, 2, square);

    // Out of a buffer, and short of what the last instances ask for.
    const uint32_t buffer = t.gen("GenBuffers");
    t.gl("BindBuffer", {0x8892, buffer});
    t.gl("BufferData", {0x8892, 16, t.put<float>({7, 6, 5, 4}), 0x88E4});
    t.gl("VertexAttribPointer", {1, 1, 0x1406, 0, 0, 0});
    t.gl("BindBuffer", {0x8892, 0});
    arrays(5, 4, 4);
    drawn("places from a buffer");
    array(1, 1, along);

    // A draw that is not instanced reads the first element of such an array for
    // all its vertices, and one that has stopped being such an array steps again.
    t.gl("DrawArrays", {5, 0, 4});
    drawn("a plain draw");
    divisor(1, 0);
    divisor(2, 0);
    array(1, 1, t.put<float>({3, 3, 3, 3}));
    array(2, 4, t.put<float>({0, 1, 0, 1, 0, 1, 0, 1, 0, 1, 0, 1, 0, 1, 0, 1}));
    t.gl("DrawArrays", {5, 0, 4});
    drawn("a plain draw with the divisors taken back");

    // A vertex array object has the divisors of its arrays.
    const uint32_t read = t.put<uint32_t>({0});
    const auto divisorOf = [&](uint32_t index) {
        t.gl("GetVertexAttribiv", {index, 0x88FE, read});
        return t.word(read);
    };
    divisor(1, 5);
    const uint32_t object = t.gen("GenVertexArraysOES");
    t.gl("BindVertexArrayOES", {object});
    const uint32_t fresh = divisorOf(1);
    divisor(1, 9);
    t.gl("BindVertexArrayOES", {0});
    const uint32_t back = divisorOf(1);
    t.gl("BindVertexArrayOES", {object});
    say(name("divisors by vertex array object"), "%u %u %u", fresh, back, divisorOf(1));
    t.gl("BindVertexArrayOES", {0});

    // gl_InstanceIDEXT, in main and in a function of the shader's own.
    t.program("#extension GL_EXT_draw_instanced : require\nattribute vec2 p;\nvarying vec4 v;\n"
              "float along() { return float(gl_InstanceIDEXT) * 0.25; }\n"
              "void main() { v = gl_InstanceIDEXT < 3 ? vec4(1.0, 0.0, 0.0, 1.0) : vec4(0.0, 1.0, 0.0, 1.0);\n"
              "  gl_Position = vec4(p.x + along(), p.y, 0.0, 1.0); }\n",
              kFlat, {"p"});
    arrays(5, 4, 6);
    drawn("placed by gl_InstanceIDEXT");
    t.gl("DrawArrays", {5, 0, 4});
    drawn("which is zero in a plain draw");

    // What is refused, and draws nothing.
    divisor(16, 1);
    const uint32_t index = t.error();
    arrays(7, 4, 1);
    const uint32_t mode = t.error();
    arrays(5, ~0u, 1);
    const uint32_t count = t.error();
    arrays(5, 4, ~0u);
    const uint32_t instances = t.error();
    t.gl("DrawElementsInstanced" + as, {7, 4, 0x1401, square, 1});
    const uint32_t indexed_mode = t.error();
    t.gl("DrawElementsInstanced" + as, {5, 4, 0x1401, square, ~0u});
    say(name("refused"), "%x %x %x %x %x %x", index, mode, count, instances, indexed_mode, t.error());
    drawn("and nothing drawn by them");
}

// --------------------------------------------------------------- matrices

// A square moved along by an n by n matrix of its own, whose last column is
// where to: read whole in a function of the shader's, and multiplied by.
std::string movedByMatrix(uint32_t n) {
    const std::string body = n == 2   ? "vec4((m * vec2(p.x, 1.0)).x, p.y * m[1].y, 0.0, 1.0)"
                             : n == 3 ? "vec4(m * vec3(p, 1.0), 1.0).xyww * vec4(1.0, 1.0, 0.0, 1.0)"
                                      : "m * vec4(p, 0.0, 1.0)";
    return "attribute vec2 p;\nattribute mat" + std::to_string(n) +
           " m;\nattribute vec4 c;\nvarying vec4 v;\nvec4 moved() { return " + body +
           "; }\nvoid main() { v = c; gl_Position = moved(); }\n";
}

// That matrix, a column after another, for each of the places.
std::vector<float> matrices(uint32_t n, std::initializer_list<float> places) {
    std::vector<float> all;
    for (float place : places)
        for (uint32_t column = 0; column < n; ++column)
            for (uint32_t row = 0; row < n; ++row)
                all.push_back(column == row ? 1.0f : column == n - 1 && row == 0 ? place * 0.25f : 0.0f);
    return all;
}

void matrices(Machine& m, const std::string& as) {
    Thread t(m);
    const auto drawn = [&](const std::string& what) {
        say(as.empty() ? what : as + " " + what, "%s %x", t.row(kColumns).c_str(), t.error());
        t.clear();
    };
    const auto told = [&](const std::string& what, const std::string& value) {
        say(as.empty() ? what : as + " " + what, "%s %x", value.c_str(), t.error());
    };
    const auto divisor = [&](uint32_t index, uint32_t n) { t.gl("VertexAttribDivisor" + as, {index, n}); };
    const auto array = [&](uint32_t index, uint32_t size, uint32_t stride, uint32_t at) {
        t.gl("EnableVertexAttribArray", {index});
        t.gl("VertexAttribPointer", {index, size, 0x1406, 0, stride, at});
    };
    const auto constant = [&](uint32_t index, float x, float y, float z, float w) {
        t.gl("DisableVertexAttribArray", {index});
        t.gl("VertexAttrib4f", {index, t.bits(x), t.bits(y), t.bits(z), t.bits(w)});
    };
    // A matrix with no arrays, a column a call, the rows it has not got as 9.
    const auto constants = [&](uint32_t index, uint32_t n, float place) {
        const std::vector<float> one = matrices(n, {place});
        for (uint32_t column = 0; column < n; ++column) {
            float f[4] = {9, 9, 9, 9};
            for (uint32_t row = 0; row < n; ++row) f[row] = one[column * n + row];
            constant(index + column, f[0], f[1], f[2], f[3]);
        }
    };
    const auto where = [&](uint32_t p, std::initializer_list<const char*> names) {
        std::string s;
        for (const char* name : names)
            s += (s.empty() ? "" : " ") + std::to_string(int32_t(t.gl("GetAttribLocation", {p, t.text(name)})));
        return s;
    };
    const auto reset = [&] {
        for (uint32_t i = 0; i < 16; ++i) {
            constant(i, 0, 0, 0, 1);
            divisor(i, 0);
        }
    };
    t.target(kColumns, 1);
    const uint32_t square = t.put(kColumn), colours = t.put(kColours);

    for (uint32_t n = 2; n <= 4; ++n) {
        const std::string mat = "mat" + std::to_string(n) + ", ";
        const uint32_t column = n * 4, whole = n * column;
        const uint32_t p = t.program(movedByMatrix(n), kFlat, Thread::Bound{});
        told(mat + "located", where(p, {"p", "m", "c"}));
        std::string active;
        for (uint32_t i = 0; i < t.programiv(p, 0x8B89); ++i) {
            const uint32_t size = t.put<uint32_t>({0}), type = t.put<uint32_t>({0}), name = t.room(16);
            t.gl("GetActiveAttrib", {p, i, 16, 0, size, type, name});
            char line[64];
            snprintf(line, sizeof line, "%s%s:%u:%x", i ? " " : "", (const char*)m.memory.host(name), t.word(size),
                     t.word(type));
            active += line;
        }
        told(mat + "active", active);

        reset();
        const uint32_t c = 1 + n, last = n;
        array(0, 2, 0, square);
        constant(c, 1, 0, 0, 1);
        // A matrix a vertex, out of one array of them, by a pointer a column.
        const uint32_t four = t.put(matrices(n, {2, 2, 2, 2}));
        for (uint32_t i = 0; i < n; ++i) array(1 + i, n, whole, four + i * column);
        t.gl("DrawArrays", {5, 0, 4});
        drawn(mat + "from arrays");
        constants(1, n, 5);
        t.gl("DrawArrays", {5, 0, 4});
        drawn(mat + "from constants");
        for (uint32_t i = 0; i + 1 < n; ++i) array(1 + i, n, whole, four + i * column);
        t.gl("DrawArrays", {5, 0, 4});
        drawn(mat + "the last column a constant");

        // One an instance, out of a buffer, and a colour for two.
        const uint32_t buffer = t.gen("GenBuffers");
        t.gl("BindBuffer", {0x8892, buffer});
        t.gl("BufferData", {0x8892, whole * 8, t.put(matrices(n, {0, 2, 4, 6, 1, 3, 5, 7})), 0x88E4});
        for (uint32_t i = 0; i < n; ++i) {
            array(1 + i, n, whole, i * column);
            divisor(1 + i, 1);
        }
        t.gl("BindBuffer", {0x8892, 0});
        array(c, 4, 0, colours);
        divisor(c, 2);
        t.gl("DrawArraysInstanced" + as, {5, 0, 4, 8});
        drawn(mat + "one an instance");
        t.gl("DrawElementsInstanced" + as, {4, 6, 0x1401, t.put<uint8_t>({0, 1, 2, 2, 1, 3}), 4});
        drawn(mat + "one an instance, indexed");
        divisor(last, 3);
        t.gl("DrawArraysInstanced" + as, {5, 0, 4, 8});
        drawn(mat + "the last column's divisor its own");
    }

    // Where the guest put it, and the others around it.
    const uint32_t bound = t.program(movedByMatrix(4), kFlat, Thread::Bound{{"m", 1}});
    told("around a matrix bound to 1", where(bound, {"p", "m", "c"}));
    const uint32_t high = t.program(movedByMatrix(4), kFlat, Thread::Bound{{"m", 12}, {"c", 0}});
    told("a matrix bound to the last four", where(high, {"p", "m", "c"}));
    reset();
    array(1, 2, 0, square);
    constant(0, 0, 1, 0, 1);
    constants(12, 4, 3);
    t.gl("DrawArrays", {5, 0, 4});
    drawn("drawn from there");

    // Room for a matrix only if what was declared before it stays out of it.
    const uint32_t tight = t.program(
        "attribute float f;\nattribute mat4 m;\nattribute vec2 p;\nattribute mat4 a;\nattribute mat4 b;\n"
        "varying vec4 v;\nvoid main() { v = vec4(f, 0.0, 0.0, 1.0); gl_Position = b * a * m * vec4(p, 0.0, 1.0); }\n",
        kFlat, Thread::Bound{{"p", 4}, {"a", 8}, {"b", 12}});
    told("room left for a matrix", where(tight, {"f", "m", "p", "a", "b"}));
    reset();
    array(4, 2, 0, square);
    constant(5, 1, 0, 0, 1);
    constants(0, 4, 1);
    constants(8, 4, 2);
    constants(12, 4, 3);
    t.gl("DrawArrays", {5, 0, 4});
    drawn("drawn by three matrices");

    // All sixteen, with more declared than there is room for and not read.
    const std::string full =
        "attribute vec4 unread;\nattribute mat4 a;\nattribute mat4 b;\nattribute mat3 spare;\nattribute mat4 d;\n"
        "attribute mat4 e;\nvarying vec4 v;\nvoid main() { v = vec4(1.0, 0.0, 0.0, 1.0);\n"
        "  gl_Position = a * b * d * (vec4(e[0].xy, 0.0, 1.0) + e[1] * e[2] * e[3]); }\n";
    const uint32_t sixteen = t.program(full, kFlat, Thread::Bound{{"spare", 14}});
    told("all sixteen", where(sixteen, {"a", "b", "d", "e", "unread", "spare"}) + ", " +
                            std::to_string(t.programiv(sixteen, 0x8B89)));
    reset();
    constants(0, 4, 1);
    constants(4, 4, 1);
    constants(8, 4, 4);
    array(12, 2, 0, square);
    constant(13, 0, 0, 0, 0);
    t.gl("DrawArrays", {5, 0, 4});
    drawn("drawn from all sixteen");

    // Two names at one location: one nothing reads, and one read when the
    // other is not.
    const uint32_t shared = t.program(
        "attribute vec3 unread;\nattribute vec2 p;\nattribute mat4 m;\nattribute vec2 to;\nuniform float which;\n"
        "varying vec4 v;\nvoid main() { v = vec4(0.0, 0.0, 1.0, 1.0);\n"
        "  if (which > 0.5) gl_Position = vec4(p + to, 0.0, 1.0);\n  else gl_Position = m * vec4(p, 0.0, 1.0); }\n",
        kFlat, Thread::Bound{{"unread", 3}, {"m", 2}, {"to", 5}});
    told("a matrix and a vector at one location", where(shared, {"unread", "p", "m", "to"}));
    reset();
    array(0, 2, 0, square);
    // Twice the matrix, so that its last w is not what a shorter array is
    // filled up with: the vector there reads two of the four.
    constant(2, 2, 0, 0, 0);
    constant(3, 0, 2, 0, 0);
    constant(4, 0, 0, 2, 0);
    constant(5, 3, 0, 0, 2);
    t.gl("DrawArrays", {5, 0, 4});
    drawn("read as the matrix");
    constant(5, 0.5f, 0, 9, 9);
    t.gl("Uniform1f", {t.gl("GetUniformLocation", {shared, t.text("which")}), t.bits(1)});
    t.gl("DrawArrays", {5, 0, 4});
    drawn("read as the vector");

    // What does not fit does not link, and says so.
    const auto linked = [&](const std::string& vertex, const Thread::Bound& to) {
        bool ok = false;
        const uint32_t p = t.build(vertex, kFlat, to, &ok);
        return std::string(ok ? "linked" : t.programiv(p, 0x8B84) > 1 ? "refused, with a log" : "refused");
    };
    told("a matrix bound to 13", linked(movedByMatrix(4), {{"m", 13}}));
    told("a mat3 bound to 13", linked(movedByMatrix(3), {{"m", 13}}));
    told("a matrix bound where nothing reads it and another has to go", linked(full, {{"spare", 0}, {"b", 12}}));
    const auto many = [](const std::string& type, int count, const std::string& read) {
        std::string s = "varying vec4 v;\n", sum = "vec4(0.0)";
        for (int i = 0; i < count; ++i) {
            s += "attribute " + type + " a" + std::to_string(i) + ";\n";
            sum += " + a" + std::to_string(i) + read;
        }
        return s + "void main() { v = vec4(1.0); gl_Position = " + sum + "; }\n";
    };
    told("sixteen vectors and seventeen", linked(many("vec4", 16, ""), {}) + ", " + linked(many("vec4", 17, ""), {}));
    told("four matrices and five", linked(many("mat4", 4, "[0]"), {}) + ", " + linked(many("mat4", 5, "[0]"), {}));
    told("eight of two columns and nine",
         linked(many("mat2", 8, "[0].xyxy"), {}) + ", " + linked(many("mat2", 9, "[0].xyxy"), {}));

    // No location 16, in any call that takes one.
    std::string sixteenth;
    const auto refused = [&](const std::string& call, std::initializer_list<uint32_t> args) {
        t.gl(call, args);
        char error[16];
        snprintf(error, sizeof error, "%s%x", sixteenth.empty() ? "" : " ", t.error());
        sixteenth += error;
    };
    refused("BindAttribLocation", {bound, 16, t.text("m")});
    refused("EnableVertexAttribArray", {16});
    refused("DisableVertexAttribArray", {16});
    refused("VertexAttribPointer", {16, 4, 0x1406, 0, 0, square});
    refused("VertexAttrib4f", {16, 0, 0, 0, 0});
    refused("VertexAttribDivisor" + as, {16, 1});
    t.gl("LinkProgram", {bound});
    told("sixteen as a location", sixteenth + ", m still at " + where(bound, {"m"}));
}

// ---------------------------------------------------------------- queries

struct Queries {
    Thread& t;
    std::string as;

    uint32_t make() {
        const uint32_t at = t.put<uint32_t>({0});
        t.gl("GenQueries" + as, {1, at});
        return t.word(at);
    }
    void begin(uint32_t id, uint32_t target = 0x8C2F) { t.gl("BeginQuery" + as, {target, id}); }
    void end(uint32_t target = 0x8C2F) { t.gl("EndQuery" + as, {target}); }
    uint32_t get(uint32_t id, uint32_t pname) {
        const uint32_t at = t.put<uint32_t>({0x55});
        t.gl("GetQueryObjectuiv" + as, {id, pname, at});
        return t.word(at);
    }
    uint32_t result(uint32_t id) { return get(id, 0x8866); }
    uint32_t current(uint32_t target = 0x8C2F) {
        const uint32_t at = t.put<uint32_t>({0x55});
        t.gl("GetQueryiv" + as, {target, 0x8865, at});
        return t.word(at);
    }
};

void queries(Machine& m, const std::string& as) {
    Thread t(m);
    Queries q{t, as};
    const auto name = [&](const char* what) { return as.empty() ? what : as + " " + what; };

    // Squares over the left half and the right, in front of each other or not.
    constexpr uint32_t kWidth = 8;
    const uint32_t first = t.target(kWidth, 1);
    const uint32_t program = t.program(
        "attribute vec3 p;\nattribute vec4 c;\nvarying vec4 v;\nvoid main() { v = c; gl_Position = vec4(p, 1.0); }\n",
        kFlat, {"p", "c"});
    const auto square = [&](float x, float z) {
        return t.put<float>({x, -1, z, x + 1, -1, z, x, 1, z, x + 1, 1, z});
    };
    const uint32_t near_left = square(-1, -0.5f), far_left = square(-1, 0.5f), near_right = square(0, -0.5f),
                   far_right = square(0, 0.5f);
    const auto draw = [&](uint32_t vertices, float r, float g) {
        t.gl("UseProgram", {program});
        t.gl("Enable", {0x0B71});
        t.gl("EnableVertexAttribArray", {0});
        t.gl("VertexAttribPointer", {0, 3, 0x1406, 0, 0, vertices});
        t.gl("DisableVertexAttribArray", {1});
        t.gl("VertexAttrib4f", {1, t.bits(r), t.bits(g), 0, t.bits(1)});
        t.gl("DrawArrays", {5, 0, 4});
    };

    // The object, and a draw into a pass that was open before there was one:
    // what the pass had drawn is still there.
    const uint32_t a = q.make();
    const uint32_t before = t.gl("IsQuery" + as, {a}) & 0xFF;
    draw(near_left, 1, 0);
    q.begin(a);
    draw(near_right, 0, 1);
    const uint32_t during = q.current(), other = q.current(0x8D6A);
    q.end();
    say(name("glIsQuery before it was begun and after, and of zero"), "%x %x %x", before,
        t.gl("IsQuery" + as, {a}) & 0xFF, t.gl("IsQuery" + as, {0}) & 0xFF);
    say(name("the current query, the other target's, and after"), "%d %x %x", during == a, other, q.current());
    const uint32_t seen = q.result(a);
    say(name("something seen"), "%x", seen);
    say(name("and both draws there"), "%s", t.row(kWidth).c_str());

    // Only what is between the two counts, and only what passed.
    q.begin(a);
    draw(far_left, 0, 1);
    q.end();
    draw(square(-1, -0.9f), 1, 0);
    say(name("everything hidden, by a query used again"), "%x", q.result(a));
    q.begin(a);
    q.end();
    say(name("nothing drawn"), "%x", q.result(a));
    draw(square(0, -0.9f), 1, 0);
    q.begin(a, 0x8C2F);
    draw(far_right, 0, 1);
    q.end();
    say(name("something seen before it was begun"), "%x", q.result(a));
    q.begin(a);
    draw(far_left, 0, 1);
    t.gl("Enable", {0x0C11});
    t.gl("Scissor", {0, 0, 4, 1});
    t.gl("Clear", {0x4100});
    t.gl("Disable", {0x0C11});
    q.end();
    say(name("a clear of a part, which is no draw"), "%x", q.result(a));
    q.begin(a);
    t.gl("Enable", {0x0C11});
    t.gl("Clear", {0x4100});
    t.gl("Disable", {0x0C11});
    draw(far_left, 0, 1);
    q.end();
    say(name("something seen after such a clear"), "%x", q.result(a));

    // Through several passes, either of which can be the one that sees.
    const uint32_t second = t.target(kWidth, 1);
    draw(near_left, 1, 0);
    t.gl("BindFramebuffer", {0x8D40, first});
    t.clear();
    const auto across = [&](uint32_t one, uint32_t two) {
        q.begin(a);
        t.gl("BindFramebuffer", {0x8D40, first});
        draw(one, 0, 1);
        t.gl("Flush", {});
        t.gl("BindFramebuffer", {0x8D40, second});
        draw(two, 0, 1);
        q.end();
        return q.result(a);
    };
    const uint32_t early = across(near_left, far_left), late = across(far_left, near_right),
                   neither = across(far_left, far_left);
    say(name("in the first of two passes, the second, neither"), "%x %x %x", early, late, neither);

    // Asked until it is there, with nothing flushed: GL promises it will be.
    t.clear();
    q.begin(a);
    draw(near_left, 0, 1);
    q.end();
    const auto from = Clock::now();
    uint32_t there = 0;
    while (!(there = q.get(a, 0x8867)) && msSince(from) < 20000) std::this_thread::yield();
    say(name("asked until it is there"), "%x %x", there, q.result(a));
    const uint32_t c = q.make();
    q.begin(c, 0x8D6A);
    draw(near_right, 0, 1);
    q.end(0x8D6A);
    say(name("the conservative target"), "%x", q.result(c));

    // More of them than one buffer of counts has room for, every other one of
    // something seen.
    constexpr int kMany = 5000;
    std::vector<uint32_t> many;
    t.clear();
    draw(near_left, 1, 0);
    for (int i = 0; i < kMany; ++i) {
        many.push_back(q.make());
        q.begin(many.back());
        if (i % 2) draw(near_right, 0, 1);
        else draw(far_left, 0, 1);
        q.end();
        if (i % 2) {
            // Seen by the next too: the depth is put back behind it.
            t.gl("Enable", {0x0C11});
            t.gl("Scissor", {4, 0, 4, 1});
            t.gl("Clear", {0x0100});
            t.gl("Disable", {0x0C11});
        }
    }
    int wrong = 0;
    for (int i = 0; i < kMany; ++i) wrong += q.result(many[size_t(i)]) != uint32_t(i % 2);
    say(name("wrong of five thousand"), "%d", wrong);

    // The answer is waited for with nothing held that another thread needs.
    Slow slow(t);
    q.begin(a);
    slow.draw();
    q.end();
    std::atomic<bool> answered{false};
    std::thread waiter([&] {
        Thread other_thread(m, 1);
        Queries o{other_thread, as};
        const uint32_t got = o.result(a);
        answered = true;
        say(name("a result waited for"), "%x", got);
    });
    std::this_thread::sleep_for(std::chrono::milliseconds(50));
    const auto at = Clock::now();
    t.gl("GetError", {});
    const bool beside = !answered && msSince(at) < 100;
    waiter.join();
    say(name("another thread's call beside it"), "%s", beside ? "answered" : "held up");

    // What is refused.
    t.error();
    q.begin(a, 0x8892);
    const uint32_t target = t.error();
    q.begin(0);
    const uint32_t zero = t.error();
    q.begin(0x7777);
    const uint32_t unmade = t.error();
    q.begin(a, 0x8D6A);
    const uint32_t mismatched = t.error();
    say(name("glBeginQuery of another target, of zero, of no name, of the other target's"), "%x %x %x %x", target,
        zero, unmade, mismatched);
    q.end();
    const uint32_t inactive = t.error();
    q.begin(a);
    q.begin(c, 0x8D6A);
    const uint32_t active = t.error();
    q.end(0x8D6A);
    const uint32_t wrong_target = t.error();
    q.result(a);
    const uint32_t running = t.error();
    q.end();
    say(name("ended with none, begun with one, ended by the other target, asked while it runs"), "%x %x %x %x",
        inactive, active, wrong_target, running);
    q.get(a, 0x8865);
    const uint32_t pname = t.error();
    q.get(0x7777, 0x8866);
    const uint32_t missing = t.error();
    t.gl("GetQueryiv" + as, {0x8C2F, 0x8866, t.put<uint32_t>({0})});
    say(name("glGetQueryObjectuiv of another name, of no query, glGetQueryiv of another name"), "%x %x %x", pname,
        missing, t.error());
    // One deleted while it is active is a query until its end and no name's.
    q.begin(a);
    t.gl("DeleteQueries" + as, {1, t.put<uint32_t>({a})});
    const uint32_t gone = t.gl("IsQuery" + as, {a}) & 0xFF;
    draw(near_left, 0, 1);
    q.end();
    say(name("deleted while it runs"), "%x %x", gone, t.error());
}

// ---------------------------------------------------------------- texture storage

// The steps of tools/devprobe/cases/fw_gles_storage.m, one for one and by the
// names they have there, so that the answers can be held to a device's.
void storage(Machine& m) {
    Thread t(m);
    constexpr uint32_t k2D = 0x0DE1, kCube = 0x8513, kPosX = 0x8515, kRgba8 = 0x8058, kRgba = 0x1908, kByte = 0x1401,
                       kPvrtc4 = 0x8C02, kPvrtc4Rgb = 0x8C00;
    const auto bound = [&](uint32_t target) {
        const uint32_t texture = t.gen("GenTextures");
        t.gl("BindTexture", {target, texture});
        return texture;
    };
    const auto gone = [&](uint32_t texture) { t.gl("DeleteTextures", {1, t.put<uint32_t>({texture})}); };
    const auto give = [&](uint32_t target, uint32_t levels, uint32_t format, uint32_t w, uint32_t h) {
        t.gl("TexStorage2DEXT", {target, levels, format, w, h});
    };
    const auto step = [&](const std::string& what) { say(what, "%x", t.error()); };
    t.error();

    for (const auto& [name, format] : {std::pair{"rgba8", kRgba8}, {"rgb565", 0x8D62u}, {"unsized.rgba", kRgba},
                                       {"pvrtc4.rgb", kPvrtc4Rgb}, {"pvrtc4.rgba", kPvrtc4}, {"pvrtc2.rgb", 0x8C01u},
                                       {"pvrtc2.rgba", 0x8C03u}, {"pvrtc4.srgb", 0x8A55u}, {"pvrtc4.srgba", 0x8A57u},
                                       {"0x1234", 0x1234u}}) {
        const uint32_t texture = bound(k2D);
        const std::string what = std::string("formats ") + name;
        give(k2D, 1, format, 32, 32);
        step(what);
        const uint32_t immutable = t.put<uint32_t>({0xFFFFFFFF});
        t.gl("GetTexParameteriv", {k2D, 0x912F, immutable});
        step(what + ".immutable=" + std::to_string(int32_t(t.word(immutable))));
        gone(texture);
    }

    struct Shape {
        const char* name;
        uint32_t format, levels, w, h;
    };
    for (const Shape& s : {Shape{"rgba8.32x32.6levels", kRgba8, 6, 32, 32}, {"rgba8.32x32.7levels", kRgba8, 7, 32, 32},
                           {"rgba8.32x8.6levels", kRgba8, 6, 32, 8}, {"rgba8.12x20.1level", kRgba8, 1, 12, 20},
                           {"rgba8.12x20.5levels", kRgba8, 5, 12, 20}, {"rgba8.0levels", kRgba8, 0, 32, 32},
                           {"rgba8.0x32", kRgba8, 1, 0, 32}, {"rgba8.8192x1", kRgba8, 1, 8192, 1},
                           {"pvrtc4.32x32.6levels", kPvrtc4, 6, 32, 32}, {"pvrtc4.32x32.7levels", kPvrtc4, 7, 32, 32},
                           {"pvrtc4.32x16.6levels", kPvrtc4, 6, 32, 16}, {"pvrtc4.12x12.1level", kPvrtc4, 1, 12, 12}}) {
        const uint32_t texture = bound(k2D);
        give(k2D, s.levels, s.format, s.w, s.h);
        step(std::string("shapes ") + s.name);
        gone(texture);
    }
    // ES 3.0's name takes smaller levels of any size.
    uint32_t texture = bound(k2D);
    t.gl("TexStorage2D", {k2D, 5, kRgba8, 12, 20});
    step("glTexStorage2D rgba8.12x20.5levels");
    gone(texture);

    const uint32_t bytes = t.room(32 * 32 * 4);
    const auto level = [&](uint32_t target, uint32_t l, uint32_t w, uint32_t h, uint32_t format, uint32_t size,
                           uint32_t from) {
        t.gl("CompressedTexSubImage2D", {target, l, 0, 0, w, h, format, size, from});
    };
    t.gl("BindTexture", {k2D, 0});
    give(k2D, 1, kRgba8, 8, 8);
    step("after texture0");
    texture = bound(k2D);
    give(k2D, 1, kRgba8, 32, 32);
    step("after rgba8");
    give(k2D, 1, kRgba8, 32, 32);
    step("after rgba8.again");
    t.gl("TexImage2D", {k2D, 0, kRgba, 32, 32, 0, kRgba, kByte, bytes});
    step("after rgba8.texImage");
    t.gl("TexSubImage2D", {k2D, 0, 0, 0, 32, 32, kRgba, kByte, bytes});
    step("after rgba8.texSubImage");
    t.gl("TexSubImage2D", {k2D, 1, 0, 0, 16, 16, kRgba, kByte, bytes});
    step("after rgba8.texSubImage.level1of1");
    gone(texture);
    texture = bound(k2D);
    give(k2D, 6, kPvrtc4, 32, 32);
    step("after pvrtc4");
    for (uint32_t l = 0; l < 6; ++l) {
        const uint32_t side = 32 >> l, block = std::max(side, 8u);
        level(k2D, l, side, side, kPvrtc4, block * block / 2, bytes);
        step("after pvrtc4.level" + std::to_string(l));
    }
    level(k2D, 0, 16, 16, kPvrtc4, 128, bytes);
    step("after pvrtc4.part");
    level(k2D, 0, 32, 32, kPvrtc4, 511, bytes);
    step("after pvrtc4.short");
    level(k2D, 0, 32, 32, kPvrtc4Rgb, 512, bytes);
    step("after pvrtc4.otherFormat");
    t.gl("CompressedTexImage2D", {k2D, 0, kPvrtc4, 32, 32, 0, 512, bytes});
    step("after pvrtc4.compressedTexImage");
    gone(texture);
    texture = bound(kCube);
    give(kCube, 4, kRgba8, 8, 8);
    step("after cube.rgba8");
    for (uint32_t face = 0; face < 6; ++face) {
        t.gl("TexSubImage2D", {kPosX + face, 0, 0, 0, 8, 8, kRgba, kByte, bytes});
        step("after cube.rgba8.face" + std::to_string(face));
    }
    gone(texture);
    texture = bound(kCube);
    give(kCube, 1, kRgba8, 8, 4);
    step("after cube.rgba8.8x4");
    give(kPosX, 1, kRgba8, 8, 8);
    step("after cube.face");
    give(kCube, 1, kPvrtc4, 8, 8);
    step("after cube.pvrtc4");
    level(kPosX + 2, 0, 8, 8, kPvrtc4, 32, bytes);
    step("after cube.pvrtc4.face");
    gone(texture);

    // Levels put into storage are drawn as the same ones uploaded outright.
    const uint32_t square = t.put<float>({-1, -1, 1, -1, -1, 1, 1, 1});
    std::vector<uint32_t> seen[2];
    for (const bool given : {false, true}) {
        const std::string what = std::string("drawn 16x16.") + (given ? "storage" : "image");
        texture = bound(k2D);
        for (const auto& [pname, value] : {std::pair{0x2801u, 0x2700u}, {0x2800u, 0x2600u}, {0x2802u, 0x812Fu},
                                           {0x2803u, 0x812Fu}})
            t.gl("TexParameteri", {k2D, pname, value});
        if (given) give(k2D, 5, kPvrtc4, 16, 16);
        uint32_t seed = 50;
        for (uint32_t l = 0; l < 5; ++l) {
            const uint32_t side = 16 >> l, block = std::max(side, 8u), size = block * block / 2;
            std::vector<uint8_t> data(size);
            for (uint8_t& b : data) b = uint8_t((seed = seed * 1103515245u + 12345u) >> 16);
            const uint32_t from = t.put(data);
            if (given) level(k2D, l, side, side, kPvrtc4, size, from);
            else t.gl("CompressedTexImage2D", {k2D, l, kPvrtc4, side, side, 0, size, from});
            step(what + ".level" + std::to_string(l));
        }
        for (const uint32_t side : {16u, 8u}) {
            t.target(side, side);
            t.gl("BindTexture", {k2D, texture});
            t.program("attribute vec4 p;\nvarying vec2 v;\nvoid main() { gl_Position = p; v = p.xy * 0.5 + 0.5; }\n",
                      "precision mediump float;\nuniform sampler2D s;\nvarying vec2 v;\n"
                      "void main() { gl_FragColor = texture2D(s, v); }\n",
                      {"p"});
            t.gl("EnableVertexAttribArray", {0});
            t.gl("VertexAttribPointer", {0, 2, 0x1406, 0, 0, square});
            t.gl("DrawArrays", {5, 0, 4});
            const uint32_t at = t.room(side * side * 4);
            t.gl("ReadPixels", {0, 0, side, side, kRgba, kByte, at});
            for (uint32_t i = 0; i < side * side; ++i) seen[given].push_back(t.word(at + 4 * i));
        }
        step(what + ".drawn");
        gone(texture);
    }
    for (const int l : {0, 1}) {
        const size_t from = l ? 256 : 0, to = l ? 320 : 256;
        const auto part = [&](int which) {
            return std::vector<uint32_t>(seen[which].begin() + long(from), seen[which].begin() + long(to));
        };
        const auto blank = [&](int which) { return part(which) == std::vector<uint32_t>(to - from, part(which)[0]); };
        step("drawn 16x16.level" + std::to_string(l) + ".same=" + std::to_string(part(0) == part(1)) +
             ".imageBlank=" + std::to_string(blank(0)) + ".storageBlank=" + std::to_string(blank(1)));
    }
}

// ---------------------------------------------------------------- ES 1.1's lights

// How bright a white square comes out under ES 1.1's own lighting, of 255, for
// a normal and a modelview: the material reflects 0.2 of what is ambient and
// 0.8 of what is not, the scene's own light is 0.2, and each light named is
// white with half as much ambient. The projection is the modelview's inverse,
// so the square covers the target wherever the modelview puts it.
struct Light {
    int index;
    simd_float4 position;  // set under the identity
    float cone = 180;
    simd_float3 along = {0, 0, -1};
};

void lights(Machine& m) {
    Thread t(m);
    t.target(8, 8);
    const auto b = Thread::bits;
    const auto four = [&](float x, float y, float z, float w) { return t.put<float>({x, y, z, w}); };
    const auto matrix = [&](uint32_t mode, simd_float4x4 value) {
        t.gl("MatrixMode", {mode});
        const float* f = reinterpret_cast<const float*>(&value);
        t.gl("LoadMatrixf", {t.put(std::vector<float>(f, f + 16))});
    };
    const uint32_t square = t.put<float>({-1, -1, 0, 1, -1, 0, -1, 1, 0, 1, 1, 0});
    const auto drawn = [&](const char* name, simd_float4x4 modelview, simd_float3 normal, bool array,
                           std::vector<Light> given) {
        t.clear();
        matrix(0x1700, matrix_identity_float4x4);
        for (uint32_t i = 0; i < 8; ++i) t.gl("Disable", {0x4000 + i});
        t.gl("LightModelfv", {0x0B53, four(0.2f, 0.2f, 0.2f, 1)});
        for (const Light& l : given) {
            const uint32_t light = 0x4000 + uint32_t(l.index);
            t.gl("Lightfv", {light, 0x1200, four(0.5f, 0.5f, 0.5f, 1)});
            t.gl("Lightfv", {light, 0x1201, four(1, 1, 1, 1)});
            t.gl("Lightfv", {light, 0x1202, four(0, 0, 0, 1)});
            t.gl("Lightfv", {light, 0x1203, four(l.position.x, l.position.y, l.position.z, l.position.w)});
            t.gl("Lightfv", {light, 0x1204, t.put<float>({l.along.x, l.along.y, l.along.z})});
            t.gl("Lightf", {light, 0x1206, b(l.cone)});
            t.gl("Enable", {light});
        }
        t.gl("Enable", {0x0B50});
        t.gl("Enable", {0x0BA1});
        matrix(0x1700, modelview);
        matrix(0x1701, simd_inverse(modelview));
        t.gl("EnableClientState", {0x8074});
        t.gl("VertexPointer", {3, 0x1406, 0, square});
        std::vector<float> all;
        for (int i = 0; i < 4; ++i) all.insert(all.end(), {normal.x, normal.y, normal.z});
        if (array) {
            t.gl("EnableClientState", {0x8075});
            t.gl("NormalPointer", {0x1406, 0, t.put(all)});
        } else {
            t.gl("DisableClientState", {0x8075});
            t.gl("Normal3f", {b(normal.x), b(normal.y), b(normal.z)});
        }
        t.gl("DrawArrays", {5, 0, 4});
        const uint32_t at = t.room(4);
        t.gl("ReadPixels", {4, 4, 1, 1, 0x1908, 0x1401, at});
        say(name, "%u", t.word(at) & 0xFF);
    };
    // Turned about x, or moved along z.
    const auto turned = [](float degrees) {
        return simd_matrix4x4(simd_quaternion(degrees * float(M_PI) / 180, simd_float3{1, 0, 0}));
    };
    const auto moved = [](float by) {
        simd_float4x4 m = matrix_identity_float4x4;
        m.columns[3].z = by;
        return m;
    };
    const simd_float3 z = {0, 0, 1}, down = {0, -1, 0};
    const simd_float4 ahead = {0, 0, 1, 0}, above = {0, 1, 0, 0}, below = {0, -5, 5, 0};
    const simd_float4x4 level = matrix_identity_float4x4;
    drawn("no light", level, z, false, {});
    drawn("faced", level, z, false, {{0, ahead}});
    drawn("faced, an array of normals", level, z, true, {{0, ahead}});
    drawn("from behind", level, -z, true, {{0, ahead}});
    drawn("the second light alone", level, z, true, {{1, ahead}});
    drawn("turned to the light above", turned(-90), z, true, {{0, above}});
    drawn("turned from it", turned(90), z, true, {{0, above}});
    drawn("turned a third of the way", turned(-60), z, true, {{0, above}});
    drawn("half faced", moved(13.5f), down, true, {{1, below}});
    drawn("half faced, with a cone that looks away", moved(13.5f), down, true,
          {{1, below}, {2, {0, 0, 1, 1}, 90}});
    drawn("in a cone", moved(-5), z, true, {{0, {0, 0, 1, 1}, 30}});
}

}  // namespace

namespace {

// The thread that makes devprobe's calls, which name none.
Thread* g_caller = nullptr;

// One call of devprobe's, taken apart into a guest's registers and memory. What
// it reads is there for good, as a vertex array has to be; what it writes comes
// back an element at a time, and only where something was written, so that a
// case may count what a glGet wrote.
template <class F>
struct Called;
template <class R, class... A>
struct Called<R (*)(A...)> {
    const char* name;

    // Below everything the other of the machine's two stacks holds.
    static constexpr uint32_t kRoomAt = kHeap + kHeapSize + kStackSize, kRoom = 256;
    static constexpr uint8_t kUnwritten = 0xA5;

    template <class T>
    static uint32_t in(T value, uint32_t* room) {
        if constexpr (!std::is_pointer_v<T>) {
            if constexpr (std::is_floating_point_v<T>) return Thread::bits(value);
            else return uint32_t(value);
        } else if (!value) {
            return 0;
        } else if constexpr (std::is_const_v<std::remove_pointer_t<T>>) {
            const auto* from = reinterpret_cast<const uint8_t*>(value);
            return g_caller->put(std::vector<uint8_t>(from, from + 32));
        } else {
            memset(g_caller->host(kRoomAt), kUnwritten, kRoom);
            return *room = kRoomAt;
        }
    }
    template <class T>
    static void out(T value, uint32_t room) {
        if constexpr (std::is_pointer_v<T> && !std::is_const_v<std::remove_pointer_t<T>>) {
            if (!value) return;
            constexpr size_t size = std::is_same_v<T, GLboolean*> ? 1 : 4;
            uint8_t unwritten[size];
            memset(unwritten, kUnwritten, size);
            const uint8_t* from = g_caller->host(room);
            for (size_t i = 0; i < kRoom; i += size)
                if (memcmp(from + i, unwritten, size)) memcpy(reinterpret_cast<uint8_t*>(value) + i, from + i, size);
        }
    }
    R operator()(A... args) const {
        uint32_t room = 0;
        const uint32_t said = g_caller->gl(name, {in(args, &room)...});
        (out(args, room), ...);
        if constexpr (!std::is_void_v<R>) return R(said);
    }
};

#define GL(name) Called<decltype(&gl##name)>{#name}
#import "devprobe/cases/fw_gles_state.h"

// Runs with a new context of the API current, and a guest's thread to call from.
void inContext(int api, void (^run)(Thread&)) {
    Machine machine;
    std::string err;
    if (!machine.start(&err)) {
        puts(err.c_str());
        exit(1);
    }
    Thread caller(machine);
    g_caller = &caller;
    // The renderer's own class of context, which a guest's EAGLContext is.
    Class contexts = NSClassFromString(@"Ios32MetalContext");
    EAGLContext* context = [[contexts alloc] initWithAPI:EAGLRenderingAPI(api)];
    [contexts setCurrentContext:context];
    run(caller);
    [contexts setCurrentContext:nil];
    [context release];
    g_caller = nullptr;
}

// Devprobe's lines of GL's own state.
void state(int api, GLsizei side, const char* lines, void (^run)(FWGLSay)) {
    inContext(api, ^(Thread&) {
        FWGLStateTarget(side);
        run(^(NSString* name, NSString* line) {
            say([NSString stringWithFormat:@"%s.%@", lines, name].UTF8String, "%s", line.UTF8String);
        });
    });
}

// The calls around which the bridge asks GL something for itself -- to put it
// back, to trace it -- in an ES 1.1 context, which knows fewer names: each with
// the error it leaves the guest, and what the two kinds of draw drew.
void quiet() {
    inContext(1, ^(Thread& t) {
        std::string raised;
        const auto call = [&](const char* name, std::initializer_list<uint32_t> args) {
            t.gl(name, args);
            if (const uint32_t e = t.error()) raised += std::string(raised.empty() ? "" : ", ") + name + " " + std::to_string(e);
        };
        t.target(4, 4);
        const auto one = [&] { return Thread::bits(1.0f); };
        call("BindTexture", {0x0DE1, t.gen("GenTextures")});
        call("TexParameteri", {0x0DE1, 0x2801, 0x2600});
        call("TexParameteri", {0x0DE1, 0x2800, 0x2600});
        call("TexImage2D", {0x0DE1, 0, 0x1908, 2, 2, 0, 0x1908, 0x1401, t.put<uint32_t>({~0u, ~0u, ~0u, ~0u})});
        call("TexSubImage2D", {0x0DE1, 0, 0, 0, 1, 1, 0x1908, 0x1401, t.put<uint32_t>({~0u})});
        call("TexParameteriv", {0x0DE1, 0x8B9D, t.put<uint32_t>({0, 0, 2, 2})});
        call("Enable", {0x0DE1});
        call("EnableClientState", {0x8074});
        call("EnableClientState", {0x8078});
        const uint32_t at = t.put<float>({-1, -1, 0, -1, -1, 1, 0, 1});
        call("VertexPointer", {2, 0x1406, 0, at});
        call("TexCoordPointer", {2, 0x1406, 0, at});
        call("Color4f", {one(), 0, 0, one()});
        call("DrawArrays", {5, 0, 4});
        const std::string half = t.row(4);
        call("DrawTexfOES", {Thread::bits(3.0f), 0, 0, one(), one()});
        const std::string corner = t.row(4);
        call("Color4f", {0, one(), 0, one()});
        call("DrawElements", {5, 4, 0x1403, t.put<uint16_t>({0, 1, 2, 3})});
        call("DrawArrays", {5, 0, 4});
        call("BindVertexArrayOES", {t.gen("GenVertexArraysOES")});
        call("BindVertexArrayOES", {0});
        call("CopyTexSubImage2D", {0x0DE1, 0, 0, 0, 0, 0, 1, 1});
        call("GenerateMipmapOES", {0x0DE1});
        call("Clear", {0x4100});
        say("quiet", "drew %s, %s, %s", half.c_str(), corner.c_str(), raised.empty() ? "no error" : raised.c_str());
    });
}

// What a guest writes through a mapping, where the buffer was offered new
// contents before the unmap: they are refused, and the mapping goes on.
void mapping() {
    inContext(1, ^(Thread& t) {
        constexpr uint32_t kArray = 0x8892;
        t.gl("BindBuffer", {kArray, t.gen("GenBuffers")});
        t.gl("BufferData", {kArray, 4, t.put<uint32_t>({0x11111111}), 0x88E8});
        const uint32_t at = t.gl("MapBufferOES", {kArray, 0x88B9});
        t.gl("BufferData", {kArray, 4, t.put<uint32_t>({0x22222222}), 0x88E8});
        const uint32_t offered = t.error(), written = 0x33333333;
        if (at) memcpy(t.host(at), &written, 4);
        const uint32_t good = t.gl("UnmapBufferOES", {kArray}), after = t.error();
        const uint32_t again = t.gl("MapBufferRangeEXT", {kArray, 0, 4, 1});
        uint32_t holds = 0;
        if (again) memcpy(&holds, t.host(again), 4);
        say("mapping", "offered %x, unmap %u %x, holds %x", offered, good, after, holds);
    });
}

// A texture whose levels are given smallest first, each a colour of its own,
// drawn over one pixel, two and four of the target: what is seen says which
// level was sampled, and that it is the guest's.
void levels() {
    inContext(1, ^(Thread& t) {
        constexpr uint32_t kRed = 0xFF0000FF, kGreen = 0xFF00FF00, kBlue = 0xFFFF0000, kRgba = 0x1908;
        t.target(4, 4);
        t.gl("Enable", {0x0DE1});
        t.gl("EnableClientState", {0x8074});
        t.gl("EnableClientState", {0x8078});
        t.gl("VertexPointer", {2, 0x1406, 0, t.put<float>({-1, -1, 1, -1, -1, 1, 1, 1})});
        t.gl("TexCoordPointer", {2, 0x1406, 0, t.put<float>({0, 0, 1, 0, 0, 1, 1, 1})});
        const auto name = [&] {
            t.gl("BindTexture", {0x0DE1, t.gen("GenTextures")});
            t.gl("TexParameteri", {0x0DE1, 0x2801, 0x2700});  // GL_NEAREST_MIPMAP_NEAREST
            t.gl("TexParameteri", {0x0DE1, 0x2800, 0x2600});
        };
        const auto give = [&](uint32_t level, uint32_t w, uint32_t h, uint32_t colour) {
            t.gl("TexImage2D", {0x0DE1, level, kRgba, w, h, 0, kRgba, 0x1401,
                                t.put(std::vector<uint32_t>(w * h, colour))});
        };
        // PVRTC of one colour: every texel its block's first, which is opaque.
        const auto squeeze = [&](uint32_t level, uint32_t w, uint32_t h, uint32_t colour) {
            const uint32_t both = colour == kRed ? 0xFC00FC00 : colour == kGreen ? 0x83E083E0 : 0x801F801E;
            std::vector<uint32_t> blocks;
            for (uint32_t i = 0; i < std::max(w, 8u) * std::max(h, 8u) / 16; ++i) blocks.insert(blocks.end(), {0, both});
            t.gl("CompressedTexImage2D", {0x0DE1, level, 0x8C02, w, h, 0, uint32_t(blocks.size() * 4), t.put(blocks)});
        };
        const auto over = [&](uint32_t x, uint32_t side) {
            t.gl("Viewport", {x, 0, side, side});
            t.gl("DrawArrays", {5, 0, 4});
        };
        const auto drawn = [&] {
            std::string all;
            for (uint32_t side : {1u, 2u, 4u}) {
                t.clear();
                over(0, side);
                all += (all.empty() ? "" : " ") + t.row(4);
            }
            const uint32_t e = t.error();
            return all + (e ? ", error " + std::to_string(e) : "");
        };
        name();
        give(1, 2, 2, kGreen), give(2, 1, 1, kBlue), give(0, 4, 4, kRed);
        say("smallest first", "%s", drawn().c_str());
        give(1, 4, 4, kBlue), give(2, 2, 2, kRed), give(3, 1, 1, kGreen), give(0, 8, 8, kGreen);
        say("of another size", "%s", drawn().c_str());
        name();
        give(0, 4, 4, kRed), give(1, 2, 2, kGreen), give(2, 1, 1, kBlue);
        t.clear();
        over(0, 2);
        give(1, 2, 2, kBlue), give(2, 1, 1, kRed), give(0, 4, 4, kGreen);
        over(2, 2);
        const std::string both = t.row(4);
        say("in the middle of a frame", "%s, then %s", both.c_str(), drawn().c_str());
        name();
        squeeze(1, 8, 8, kGreen), squeeze(2, 4, 4, kBlue), squeeze(3, 2, 2, kRed), squeeze(4, 1, 1, kRed);
        squeeze(0, 16, 16, kRed);
        say("compressed", "%s", drawn().c_str());
        name();
        squeeze(1, 8, 4, kGreen), squeeze(2, 4, 2, kBlue), squeeze(3, 2, 1, kRed), squeeze(4, 1, 1, kGreen);
        squeeze(0, 16, 8, kRed);
        say("compressed, not square", "%s", drawn().c_str());
    });
}

// Whether a layer hides what is behind it once it has its storage, for each
// format a guest can ask its picture to be in and for a layer said to be opaque
// and one said not to be; and whether it answers what it was asked with.
void ground() {
    for (NSString* format in @[ @"", @"EAGLColorFormatRGBA8", @"EAGLColorFormat565" ]) {
        for (int opaque = 1; opaque >= 0; --opaque) {
            CAMetalLayer* layer = [CAMetalLayer layer];
            layer.bounds = CGRectMake(0, 0, 4, 4);
            layer.opaque = opaque;
            NSMutableDictionary* asks = [NSMutableDictionary dictionaryWithObject:@NO forKey:@"RetainedBacking"];
            if (format.length) asks[@"ColorFormat"] = format;
            layer.drawableProperties = asks;
            std::string err;
            const bool ok = metalGlAttachLayer(layer, &err);
            const std::string name = std::string(format.length ? format.UTF8String : "none") + (opaque ? "" : ", not opaque");
            say(name.c_str(), "%s%s", !ok ? err.c_str() : layer.opaque ? "hides" : "shows",
                [layer.drawableProperties isEqual:asks] ? "" : ", asked otherwise");
        }
    }
}

}  // namespace

int main(int argc, char** argv) {
    @autoreleasepool {
        setvbuf(stdout, nullptr, _IOLBF, 0);
        std::string err;
        if (!metalGlEnable(&err)) {
            puts(err.c_str());
            return 2;
        }
        Machine machine;
        if (!machine.start(&err)) {
            puts(err.c_str());
            return 1;
        }
        const std::string which = argc > 1 ? argv[1] : "";
        // Each under ES 3.0's names and under the extension's.
        if (which == "sync") {
            sync(machine, "");
            sync(machine, "APPLE");
        } else if (which == "instancing") {
            instancing(machine, "");
            instancing(machine, "EXT");
        } else if (which == "matrices") {
            matrices(machine, "");
            matrices(machine, "EXT");
        } else if (which == "queries") {
            queries(machine, "");
            queries(machine, "EXT");
        } else if (which == "storage") {
            storage(machine);
        } else if (which == "lights") {
            lights(machine);
        } else if (which == "state") {
            for (int api = 1; api <= 2; ++api) {
                state(api, 16, "enum", ^(FWGLSay said) { FWGLSettings(api, said); });
                state(api, 16, "kept", ^(FWGLSay said) { FWGLKept(api, said); });
                state(api, 16, "names", ^(FWGLSay said) { FWGLNames(api, said); });
                state(api, 16, "buffers", ^(FWGLSay said) { FWGLBuffers(api, said); });
            }
            state(1, 4, "environment", ^(FWGLSay said) { FWGLEnvironment(said); });
            state(1, 32, "flat", ^(FWGLSay said) { FWGLFlat(said); });
        } else if (which == "quiet") {
            quiet();
        } else if (which == "mapping") {
            mapping();
        } else if (which == "levels") {
            levels();
        } else if (which == "ground") {
            ground();
        } else if (which == "uniforms") {
            // Devprobe's own lines, called as the bridge calls the renderer.
            for (size_t i = 0;; ++i) {
                NSString *name = nil, *line = nil;
                if (!FWUniformLine(i, &name, &line)) break;
                say(name.UTF8String, "%s", line.UTF8String);
            }
        } else {
            fputs("usage: metal_gl_check sync|instancing|matrices|queries|storage|uniforms|lights|state|quiet|levels|ground\n",
                  stderr);
            return 1;
        }
    }
    return 0;
}
