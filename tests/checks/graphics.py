"""OpenGL ES on Metal and on the system's GL: the bridge, the backend, the shader translator and the differential."""

from __future__ import annotations

from collections import Counter
import math
import os
from pathlib import Path
import re
import struct
import subprocess
import tempfile

from tests.harness import M32RUN, PRIMARY_IMAGE, ROOT, check, field, fixture, frozen_record_holds, read_source
from tests.harness import tier  # noqa: E402
from tests.checks.objc_standins import _catalyst_run  # noqa: E402

@tier("anywhere")
def check_an_es1_context_reports_es1() -> None:
    """glGetString(GL_VERSION) says ES-CM 1.1 for a context the guest asked for at ES 1.1.

    An engine can refuse to make its ES 1.1 driver unless the version is
    1.0 or 1.1. Told 2.0, it made no driver and its first frame faulted in a
    texture manager that did not exist.
    """
    print("\nan ES 1.1 context reports ES 1.1")
    src = read_source("core/src/metal_gl.mm")
    fn = src[src.index("const GLubyte* ios32_glGetString(GLenum name) {"):]
    fn = fn[:fn.index("\n}\n")]
    at_forward = fn.index("FORWARD_IF_GL_R(glGetString(name));")
    check("GL_VERSION is answered from the asked API, on both backends, before forwarding",
          (0 <= fn.find('"OpenGL ES-CM 1.1 ios32/Metal"') < at_forward,
           0 <= fn.find("const bool es1 = guestContextIsES1();") < at_forward,
           "static bool guestContextIsES1() { return contextAPI() == 1; }" in src,
           "currentContextOf(guestKey()) : [EAGLContext currentContext];" in src),
          (True, True, True, True))
    # A draw with GL_VERTEX_ARRAY off draws nothing in ES 1.1 and raises
    # nothing. A guest may draw its first frame before enabling it, and passed
    # to the backend with no program each draw raised GL_INVALID_OPERATION.
    gb = read_source("core/src/bridge/gles_bridge.mm")
    for name in ('"_glDrawArrays"', '"_glDrawElements"'):
        fn = gb[gb.index(f"if (sym == {name}"):]
        fn = fn[:fn.index("traceArrays(memory,")]
        quiet = fn.find("if (ff_.started && !ff_.array_on[0] && !guest_program_) return true;")
        check(f"an ES 1.1 {name[3:-1]} with no vertex array draws nothing, quietly",
              (quiet >= 0, quiet < fn.index("metalGlNoteDrawOrigin(")),
              (True, True))


@tier("anywhere")
def check_an_es1_context_names_the_matrix_palette() -> None:
    """An ES 1.1 context's GL_EXTENSIONS names GL_OES_matrix_palette, as the device's did.

    PowerVR's SDK fills its table of extension entry points only for the names
    the list gives. An engine on it enabled the palette and called the table's
    glMatrixIndexPointerOES, which was left null: each frame jumped to 0.
    """
    print("\nan ES 1.1 context names the matrix palette")
    src = read_source("core/src/metal_gl.mm")
    fn = src[src.index("const GLubyte* ios32_glGetString(GLenum name) {"):]
    fn = fn[:fn.index("\n}\n")]
    at_forward = fn.index("FORWARD_IF_GL_R(glGetString(name));")
    branch = fn[fn.index("if (es1 && name == GL_EXTENSIONS) {"):at_forward]
    # On Metal the ES 1.1 list is the device's (see
    # check_the_extension_lists_are_the_devices_less_what_is_not_answered),
    # which names the palette; the GL arm's is made from its driver's list.
    lists = _metal_extension_lists()
    check("the ES 1.1 list is answered before forwarding, on both backends: the device's on Metal, and "
          "the GL arm's made from the list under it",
          (0 <= fn.find("if (es1 && name == GL_EXTENSIONS) {") < at_forward,
           "return (const GLubyte*)S().es1_extensions_string.c_str();" in fn[:at_forward],
           "GL_OES_matrix_palette" in lists["es1"],
           "const char* base = (const char*)glGetString(GL_EXTENSIONS);" in branch,
           'want += "GL_OES_matrix_palette ";' in branch,
           "if (!want.empty() && want.back() != ' ') want += ' ';" in branch),
          (True, True, True, True, True, True))
    # And framebuffer objects, an extension in ES 1.1 and core in ES 2.0: an
    # engine that checks for the name before making a render target made none.
    check("...and names framebuffer objects, which only ES 1.1 had as an extension",
          ('want += "GL_OES_framebuffer_object ";' in branch, "GL_OES_framebuffer_object" in lists["es1"]),
          (True, True))
    # And the mirrored wrap, likewise core in ES 2.0 and an extension in
    # ES 1.1: an engine that requires the name of its video card refused to
    # start without it. The wrap itself is one the sampler takes.
    conv = src[src.index("MTLSamplerAddressMode wrapMode(GLenum w) {"):]
    conv = conv[:conv.index("\n}\n")]
    check("...and names the mirrored wrap, which the sampler takes",
          ('want += "GL_OES_texture_mirrored_repeat ";' in branch,
           "GL_OES_texture_mirrored_repeat" in lists["es1"],
           "case GL_MIRRORED_REPEAT: return MTLSamplerAddressModeMirrorRepeat;" in conv),
          (True, True, True))
    check("...kept in one place, so the pointer handed out stays put",
          ("static std::string es1_extensions;" in branch,
           "return (const GLubyte*)es1_extensions.c_str();" in branch),
          (True, True))
    # An ES 2.0 context has no palette, as the device's ES 2.0 list had none.
    check("...and the ES 2.0 list names neither it nor the mirrored wrap, which is core there",
          ("GL_OES_matrix_palette" in lists["es2"], "GL_OES_texture_mirrored_repeat" in lists["es2"]),
          (False, False))
    # What naming it promises: every entry point of the extension is answered
    # by the fixed-function bridge, and so is the question of how many
    # matrices there are.
    ff = read_source("core/src/bridge/gles_bridge/call_fixed_function.mm")
    gb = read_source("core/src/bridge/gles_bridge.mm")
    check("...whose entry points and limits the bridge answers",
          ('sym == "_glCurrentPaletteMatrixOES"' in ff,
           'sym == "_glLoadPaletteFromModelViewMatrixOES"' in ff,
           'sym == "_glMatrixIndexPointerOES"' in ff,
           'sym == "_glWeightPointerOES"' in ff,
           "kMaxPaletteMatrices = 0x8842" in gb),
          (True, True, True, True, True))


@tier("anywhere")
def check_the_context_keeps_its_plain_properties() -> None:
    """The EAGLContext stand-in answers multiThreaded and debugLabel.

    A guest can set the first from -applicationDidBecomeActive:, and the
    unknown selector failed the callback.
    """
    print("\nthe context's plain properties")
    src = read_source("core/src/metal_gl.mm")
    i = src.index("@implementation Ios32MetalContext")
    body = src[i:src.index("@end", i)]
    check("multiThreaded is kept and answered",
          "- (void)setMultiThreaded:(BOOL)on {" in body and "- (BOOL)isMultiThreaded {" in body,
          True)
    check("...and so is the debug label, released with the context",
          "- (void)setDebugLabel:(NSString*)label {" in body
          and "[debug_label_ release];" in body, True)


@tier("local")
def check_tex_parameter_vectors() -> None:
    """The vector spellings of glTexParameter, and why an app wants them.

    Only one texture parameter takes more than a single value --
    GL_TEXTURE_CROP_RECT_OES, which is four -- and that is the whole reason an
    app of this era reaches for the `v` spelling at all: it is how
    glDrawTexOES is told which part of the texture to draw.

    A render timer that calls glTexParameteriv on every tick and finds no
    bridge unwinds before anything is drawn: a black screen and one "no bridge
    for _glTexParameteriv" per frame in the log. Past it, the next thing such a
    timer wants is glDrawTexiOES.
    """
    src = read_source("core/src/bridge/gles_bridge.mm")
    arm = src[src.index('if (sym == "_glTexParameteriv"'):]
    arm = arm[:arm.index('if (sym == "_glTexParameterf")')]
    check("all three vector spellings are answered",
          '"_glTexParameteriv"' in arm and '"_glTexParameterxv"' in arm
          and '"_glTexParameterfv"' in arm, True)
    check("...the fixed-point one through the integer entry point",
          "glTexParameteriv(t, p, v);" in arm
          and arm.count("glTexParameterfv(t, p, v);") == 1, True)
    check("...the crop rect counted as four and everything else as one",
          "0x8B9D" in arm and "crop ? 4 : 1" in arm, True)
    check("...and a null pointer answered rather than followed",
          "if (!at) return true;" in arm, True)

    # A guest of the kind it is for: an ES 1.1 game that draws with the extension.
    app = fixture("draws_textures_with_the_extension")
    if app.exists():
        raw = app.read_bytes()
        check("a guest that draws with it imports the draw-texture extension",
              b"_glDrawTexiOES" in raw and b"_glTexParameteriv" in raw, True)


@tier("anywhere")
def check_draw_texture_says_where_it_went() -> None:
    """A blit engine's quads say where they landed, a few of them.

    GL_OES_draw_texture draws in window coordinates, so a quad the guest
    places outside the viewport is drawn, clipped and invisible -- and from a
    screenshot that is indistinguishable from a quad that was never drawn, a
    texture that never arrived, and a shim that dropped the call. The numbers
    are the only thing that separates them.

    The line answered it in one run of the guest it was written for: three
    quads landed inside a 320x480 viewport and every one after that at x 600,
    an app's own parking spot for a sprite it does not want seen. So the
    extension, the crop rectangles and the textures were all working and the
    guest was deliberately drawing nothing; that is a different question from
    the one it looked like.

    Outside the trace budget, for the reason the network and audio lines are:
    a blit engine draws for as long as the app is up and the budget is spent
    on the first second. The first few and then one in a hundred.
    """
    src = read_source("core/src/bridge/gles_bridge.mm")
    body = src[src.index("bool GlesBridge::drawTexOES("):]
    body = body[:body.index("\n}\n")]
    check("a few draw-texture quads say where they went",
          "draw-texture #%llu" in body, True)
    check("...the first few and then a sample",
          "draw_tex_count_ <= 6 || draw_tex_count_ % 100 == 0" in body, True)
    # The four things that decide whether the quad is visible, and none of
    # them can be read off a screenshot.
    for want in ("viewport %d,%d %dx%d", "crop %d,%d %dx%d", "tex %d %dx%d"):
        check(f"...with {want.split(' ')[0]}", want in body, True)
    check("...outside the trace budget, like the network lines",
          "if (trace())" not in body.split("draw-texture #%llu")[0][-400:], True)


@tier("anywhere")
def check_draw_texture_extension() -> None:
    """GL_OES_draw_texture, which is how a sprite engine of the era blits.

    It draws a screen-aligned quad straight in window coordinates, with no
    matrix in the way, and takes the part of the texture to draw from
    GL_TEXTURE_CROP_RECT_OES. ES 2.0 has neither, so both have to be kept on
    this side: the crop rectangle is not an ES 2.0 texture parameter -- the
    driver answers GL_INVALID_ENUM and stores nothing, and a sticky error is a
    bill the next glGetError caller pays for something it did not do -- and
    there is no glGetTexLevelParameter to ask a texture how big it is with.

    Without the bridge, a render timer that calls glDrawTexiOES on every tick
    unwinds before anything else in the frame runs: a black screen with one "no
    bridge for _glDrawTexiOES" per tick in the log. With the extension bridged
    the timer runs to the end of its frame and issues its draws.

    All ten spellings, because a guest picks one and only one: five scalar and
    five vector, and only the fixed-point pair is scaled by 65536 -- the quad
    is in window coordinates, so the integer forms are pixel counts.
    """
    src = read_source("core/src/bridge/gles_bridge.mm")
    for spelling in ("s", "i", "x", "f"):
        check(f"glDrawTex{spelling}OES is bridged",
              f'"_glDrawTex{spelling}OES"' in src, True)
        check(f"...and glDrawTex{spelling}vOES with it",
              f'"_glDrawTex{spelling}vOES"' in src, True)
    body = src[src.index("bool GlesBridge::drawTexOES("):]
    body = body[:body.index("\n}\n")]
    check("the quad is placed by the viewport, not by a matrix",
          "GL_VIEWPORT" in body and "matIdentity(ff_.stack[0]" in body, True)
    check("...with the depth range applied to a clamped z",
          "GL_DEPTH_RANGE" in body, True)
    check("...and its texture coordinates taken from the crop rectangle",
          "d.crop[0]" in body and "d.crop[2]" in body, True)
    # The guest's own arrays and program are not this draw's to keep. A guest
    # of this era sets its arrays once and draws many times.
    check("what the quad stands on is put back after it",
          all(s in body for s in ("prog = programInUse()", "vbo = boundArrayBuffer()",
                                  "glGetVertexAttribPointerv", "glUseProgram")),
          True)

    param = src[src.index('if (sym == "_glTexParameteriv"'):]
    param = param[:param.index("\n    }\n")]
    check("the crop rectangle is kept here and not forwarded",
          param.index("d.crop[i] = v[i]") < param.index("glTexParameteriv(t, p, v)"),
          True)
    upload = src[src.index('if (sym == "_glTexImage2D")'):]
    upload = upload[:upload.index("\n    }\n")]
    check("and a texture's size is noted where it is uploaded",
          "d.w = w" in upload and "level == 0" in upload, True)


@tier("anywhere")
def check_present_does_not_engage_framepacing() -> None:
    """The present is plain, never -presentDrawable:afterMinimumDuration:.

    That timed variant pace a guest's frames, but it engages CoreAnimation's
    FramePacing, which tracks each presented drawable on a dispatch queue of
    its own and retains it, in +[FPCAMetalLayerState drawableLifetimeEnd:...],
    a frame or more after this side has released it. On the device that is a
    use-after-free: a guest died in objc_retain under that block, on a
    libdispatch worker, every few plays. The drawable cannot be held to cover
    the window -- the pool must recycle it -- so the trigger is removed
    instead. The simulator never had the selector anyway.
    """
    src = read_source("core/src/metal_gl.mm")
    check("the timed present is gone",
          "afterMinimumDuration:1.0 / fps" not in src, True)
    # Read off the locals rather than off State: the buffer and the drawable
    # are taken out of the shared state before they are used here, so that a
    # committed buffer is never reachable from another thread. See
    # check_a_committed_buffer_is_out_of_reach. What this check is about is
    # unchanged -- which of the two presents runs.
    check("...and a plain present is what runs",
          "[cmd presentDrawable:drawable];" in src, True)
    check("with the reason recorded",
          "engages CoreAnimation's FramePacing" in src, True)


SHADERS = ROOT / "tests/shaders"


def rust_glsl(name: str) -> str:
    """A source file of the Rust translator, rust/crates/ios32-glsl/src/<name>.

    The translator is Rust, and the C++ it was written from is deleted: a
    check that held a property by a line of the C++ holds it by the line of
    the Rust that is the same rule.
    """
    return (ROOT / "rust/crates/ios32-glsl/src" / name).read_text()


GLSLC = ROOT / "build/glslc"


@tier("mac")
def check_a_constant_made_of_constants_links() -> None:
    """A global constant built from other constants links into a Metal library.

    `const vec4 k = vec4(vec3(c_zero), c_one);` is translated to a call of the
    prelude's own vector constructor, because its last argument is not a
    literal; that helper was not constexpr, so the initialiser became a global
    constructor, which Metal compiles and then refuses at the link step
    ("cannot have global constructors"). A game's car shaders failed to link
    that way and it asserted on the failure. Compiling with -c alone, as the
    pair check above does, never reaches the link, so this one builds a
    library.
    """
    print("\na constant made of constants links")
    if not GLSLC.exists():
        check("glslc is built", False, True)
        return
    prelude = rust_glsl("prelude.rs")
    check("the prelude's many-argument constructors are constexpr",
          ("template <typename A, typename B> constexpr inline float4 ios32_vec4(A a, B b) {" in prelude,
           "template <typename T> constexpr inline void ios32_put(" in prelude),
          (True, True))
    with tempfile.TemporaryDirectory() as tmp:
        t = Path(tmp)
        (t / "vs.glsl").write_text(
            "attribute vec3 a_Position;\n"
            "uniform highp mat4 u_mvp;\n"
            "const float c_zero = 0.0;\n"
            "const float c_one = 1.0;\n"
            "const vec2 c_v2 = vec2(0.5, 0.25);\n"
            "const highp vec4 k = vec4(vec3(c_zero), c_one);\n"
            "const vec4 k2 = vec4(c_v2, c_v2);\n"
            "const vec3 k3 = vec3(c_v2, c_one);\n"
            "void main() { gl_Position = u_mvp * vec4(a_Position, 1.0) + k + k2 + vec4(k3, 0.0); }\n")
        (t / "fs.glsl").write_text(
            "precision mediump float;\nvoid main() { gl_FragColor = vec4(1.0); }\n")
        r = subprocess.run([str(GLSLC), str(t / "vs.glsl"), str(t / "fs.glsl")],
                           capture_output=True, text=True)
        check("the shader translates, the constant through the vector helper",
              (r.returncode, "constant float4 k = ios32_vec4(" in r.stdout), (0, True))
        probe = subprocess.run(
            ["xcrun", "-sdk", "iphonesimulator", "metal", "-x", "metal", "-c", "-",
             "-o", "/dev/null"],
            input="kernel void nothing() {}\n", capture_output=True, text=True)
        if probe.returncode != 0:
            print("  note: the Metal compiler is not available here; not linked")
            return
        m = subprocess.run(
            ["xcrun", "-sdk", "iphonesimulator", "metal", "-x", "metal", "-",
             "-o", str(t / "out.metallib")],
            input=r.stdout, capture_output=True, text=True)
        check("...and links into a library with no global constructor",
              (m.returncode, "global_ctors" in m.stderr), (0, False))


@tier("mac")
def check_a_parameter_carries_more_than_one_qualifier() -> None:
    """A function parameter may be `const in`, with a precision after it, and
    `out` and `inout` are references whatever stands beside them.

    The translator read one qualifier in front of a parameter's type, so
    `vec3 light(const in mat4 params, const in mat3 colours)` failed with
    "'in' is not a type". An engine's one lighting shader is written that way;
    its programs did not link and it drew nothing with them.
    """
    print("\na parameter carries more than one qualifier")
    if not GLSLC.exists():
        check("glslc is built", False, True)
        return
    with tempfile.TemporaryDirectory() as tmp:
        t = Path(tmp)
        (t / "vs.glsl").write_text(
            "attribute vec4 a_pos;\n"
            "uniform mat4 u_params;\n"
            "uniform mat3 u_colours;\n"
            "varying vec3 v_light;\n"
            "vec3 light(const in mat4 params, const in mat3 colours) {\n"
            "  return colours * params[0].xyz;\n"
            "}\n"
            "void split(in const highp vec3 whole, out mediump vec3 half_of, inout lowp float sum,\n"
            "           const mediump float scale) {\n"
            "  half_of = whole * scale;\n"
            "  sum += whole.x;\n"
            "}\n"
            "void main() {\n"
            "  vec3 h;\n"
            "  float s = 0.0;\n"
            "  split(light(u_params, u_colours), h, s, 0.5);\n"
            "  v_light = h + vec3(s);\n"
            "  gl_Position = a_pos;\n"
            "}\n")
        (t / "fs.glsl").write_text(
            "precision mediump float;\nvarying vec3 v_light;\n"
            "void main() { gl_FragColor = vec4(v_light, 1.0); }\n")
        r = subprocess.run([str(GLSLC), str(t / "vs.glsl"), str(t / "fs.glsl")],
                           capture_output=True, text=True)
        check("the shader translates", (r.returncode, r.stderr.strip().splitlines()[-1:]
                                        if r.returncode else []), (0, []))
        sig = re.search(r"\bvoid \w*split\(([^)]*)\)\s*\{", r.stdout)
        params = [p.strip() for p in sig[1].split(",")] if sig else []
        refs = [("&" in p) for p in params if re.search(r"\b(whole|half_of|sum|scale)$", p)]
        check("...with out and inout as references and const and in by value",
              refs, [False, True, True, False])
        check("...and the const in parameters by value too",
              bool(re.search(r"\bfloat3 \w*light\(float4x4 params, float3x3 colours\) \{", r.stdout)),
              True)
        probe = subprocess.run(
            ["xcrun", "-sdk", "iphonesimulator", "metal", "-x", "metal", "-c", "-",
             "-o", "/dev/null"],
            input="kernel void nothing() {}\n", capture_output=True, text=True)
        if probe.returncode != 0:
            print("  note: the Metal compiler is not available here; not compiled")
            return
        m = subprocess.run(
            ["xcrun", "-sdk", "iphonesimulator", "metal", "-x", "metal", "-c", "-",
             "-o", "/dev/null"],
            input=r.stdout, capture_output=True, text=True)
        check("...and the Metal compiler takes it", (m.returncode, m.stderr.strip()[:200]), (0, ""))


@tier("mac")
def check_a_constant_of_a_struct_type_is_its_stages_own() -> None:
    """A file-scope `const` of a struct type translates, and each stage's constant is its own.

    `struct L {...}; const L l = L(vec3(...), ...);` in a fragment shader was
    refused -- "no Metal equivalent for type 'L'" -- because the constants were
    written out as the vertex stage's, which has no such struct, and ahead of
    every struct's definition. The program did not link, and a game that reads
    its lighting from such a constant went on to use the program it did not
    have. And a constant has no linkage in GLSL: one stage's `const float k`
    is not the other's, which shared the vertex shader's value before.
    """
    print("\na constant of a struct type is its stage's own")
    if not GLSLC.exists():
        check("glslc is built", False, True)
        return
    with tempfile.TemporaryDirectory() as tmp:
        t = Path(tmp)
        (t / "vs.glsl").write_text(
            "attribute vec3 a_Position;\n"
            "uniform highp mat4 u_mvp;\n"
            "struct L { vec4 tint; float gain; };\n"
            "const L l = L(vec4(0.5, 0.25, 0.125, 1.0), 2.0);\n"
            "const float k = 1.0;\n"
            "const float same = 0.5;\n"
            "const float twice = k * 2.0;\n"
            "varying vec4 v_c;\n"
            "vec4 lit(vec4 c) { return c * l.tint * l.gain * k * same * twice; }\n"
            "void main() { gl_Position = u_mvp * vec4(a_Position, 1.0); v_c = lit(vec4(1.0)); }\n")
        (t / "fs.glsl").write_text(
            "precision mediump float;\n"
            "struct L { vec3 ambient; vec3 diffuse; float power; };\n"
            "const L l = L(vec3(0.1), vec3(0.8, 0.7, 0.6), 4.0);\n"
            "const float k = 2.0;\n"
            "const float same = 0.5;\n"
            "const float twice = k * 2.0;\n"
            "const float shine = l.power * 0.5;\n"
            "varying vec4 v_c;\n"
            "vec3 shade(vec3 n) {\n"
            "    return l.ambient + l.diffuse * pow(n.z, l.power) * k * shine * same * twice;\n"
            "}\n"
            "void main() { gl_FragColor = v_c * vec4(shade(vec3(0.0, 0.0, 1.0)), 1.0); }\n")
        r = subprocess.run([str(GLSLC), str(t / "vs.glsl"), str(t / "fs.glsl")],
                           capture_output=True, text=True)
        out = r.stdout
        check("the pair translates, each stage's constant of its own struct",
              (r.returncode,
               "constant ios32_vs_L l = ios32_vs_L{float4(0.5, 0.25, 0.125, 1.0), 2.0};" in out,
               "constant ios32_fs_L ios32_fsk_l = ios32_fs_L{" in out),
              (0, True, True))
        structs = out.find("struct ios32_fs_L {")
        check("...written after the structs they are made of",
              (0 <= structs < out.find("constant ios32_vs_L l"),
               0 <= structs < out.find("constant ios32_fs_L ios32_fsk_l")),
              (True, True))
        helper = out[out.find("float3 fsf_shade("):]
        helper = helper[:helper.find("\n}\n")]
        check("...the fragment shader's helper reads the fragment shader's, with no parameter for it",
              ("float3 fsf_shade(float3 n) {" in helper,
               "ios32_fsk_l.ambient" in helper, "ios32_fsk_l.power" in helper,
               "ios32_fsk_k" in helper),
              (True, True, True, True))
        check("...a constant of the other value is the fragment shader's own, and one that "
              "says the same in both is written once",
              ("constant float k = 1.0;" in out, "constant float ios32_fsk_k = 2.0;" in out,
               out.count("constant float same = 0.5;"), "ios32_fsk_same" in out,
               "constant float shine = (ios32_fsk_l.power * 0.5);" in out),
              (True, True, 1, False, True))
        check("...nor is one that says the same words about a constant that differs",
              ("constant float twice = (k * 2.0);" in out,
               "constant float ios32_fsk_twice = (ios32_fsk_k * 2.0);" in out),
              (True, True))
        probe = subprocess.run(
            ["xcrun", "-sdk", "iphonesimulator", "metal", "-x", "metal", "-c", "-",
             "-o", "/dev/null"],
            input="kernel void nothing() {}\n", capture_output=True, text=True)
        if probe.returncode != 0:
            print("  note: the Metal compiler is not available here; not compiled")
            return
        m = subprocess.run(
            ["xcrun", "-sdk", "iphonesimulator", "metal", "-x", "metal", "-",
             "-o", str(t / "out.metallib")],
            input=out, capture_output=True, text=True)
        check("...and Metal compiles it and links it into a library, with no global constructor",
              (m.returncode, "global_ctors" in m.stderr, m.stderr.strip()[:300]),
              (0, False, ""))


@tier("mac")
def check_a_precision_statement_inside_a_function_is_read() -> None:
    """`precision highp float;` as a statement of a function translates.

    GLSL ES 1.00 has the precision statement as a declaration, and a
    declaration is a statement: it may open main() as well as the file, and
    holds for the block it is in. Only the file-scope one was read, so a
    fragment shader that sets its default precision on the first line of
    main() was refused -- "expected ';' but found 'highp'" -- and its program
    did not link.
    """
    print("\na precision statement inside a function is read")
    if not GLSLC.exists():
        check("glslc is built", False, True)
        return
    with tempfile.TemporaryDirectory() as tmp:
        t = Path(tmp)
        (t / "vs.glsl").write_text(
            "attribute vec3 a_Position;\n"
            "attribute vec2 a_uv;\n"
            "uniform highp mat4 u_mvp;\n"
            "varying highp vec2 v_uv;\n"
            "void main() {\n"
            "    precision highp float;\n"
            "    float w = 1.0;\n"
            "    v_uv = a_uv;\n"
            "    gl_Position = u_mvp * vec4(a_Position, w);\n"
            "}\n")
        (t / "fs.glsl").write_text(
            "uniform sampler2D u_tex;\n"
            "uniform highp vec3 u_tint;\n"
            "varying highp vec2 v_uv;\n"
            "highp float half_of(highp float x) {\n"
            "    precision mediump float;\n"
            "    return x * 0.5;\n"
            "}\n"
            "void main()\n"
            "{\n"
            " precision highp float;\n"
            " vec3 c = texture2D( u_tex, v_uv ).xyz * u_tint;\n"
            " {\n"
            "  precision lowp float;\n"
            "  precision mediump int;\n"
            "  c *= half_of( 2.0 );\n"
            " }\n"
            " gl_FragColor = vec4( c, 1.0 );\n"
            "}\n")
        r = subprocess.run([str(GLSLC), str(t / "vs.glsl"), str(t / "fs.glsl")],
                           capture_output=True, text=True)
        check("the pair translates, and the statement leaves nothing behind",
              (r.returncode, "precision" in r.stdout, "float3 c = " in r.stdout),
              (0, False, True))
        # Still a statement that has to be whole: a qualifier, a type, a
        # semicolon.
        (t / "bad.glsl").write_text(
            "void main() {\n    precision highp;\n    gl_FragColor = vec4(1.0);\n}\n")
        bad = subprocess.run([str(GLSLC), str(t / "vs.glsl"), str(t / "bad.glsl")],
                             capture_output=True, text=True)
        check("...and one with no type is refused, by its line",
              (bad.returncode, bad.stderr.strip()),
              (1, "glslc: fragment shader: ';' is not a type (line 2)"))
        probe = subprocess.run(
            ["xcrun", "-sdk", "iphonesimulator", "metal", "-x", "metal", "-c", "-",
             "-o", "/dev/null"],
            input="kernel void nothing() {}\n", capture_output=True, text=True)
        if probe.returncode != 0:
            print("  note: the Metal compiler is not available here; not compiled")
            return
        m = subprocess.run(
            ["xcrun", "-sdk", "iphonesimulator", "metal", "-x", "metal", "-c", "-",
             "-o", "/dev/null"],
            input=r.stdout, capture_output=True, text=True)
        check("...and Metal compiles it", (m.returncode, m.stderr.strip()[:300]), (0, ""))


@tier("mac")
def check_an_array_of_one_keeps_its_brackets() -> None:
    """`vec4 x[1]` is an array wherever it is declared, and `x[0]` is a vec4.

    A shader compiler that writes GLSL declares the one-element arrays its
    source had -- `struct FragmentOutput { vec4 _color[1]; };`, a local, a
    parameter -- and indexes them. A declaration kept its length and not
    whether it had brackets, with 1 for "not an array", so each of those came
    out as a plain float4 and `_TMP4._color[0] = vec4(...)` assigned a float4
    to a float: Metal refused the source and the program did not link. A
    global has said which since it was given is_array; a local, a parameter
    and a struct's member say it now, and a struct uniform's member of one is
    a uniform array of one.
    """
    print("\nan array of one keeps its brackets")
    ast_rs = rust_glsl("ast.rs")
    decl = ast_rs[ast_rs.index("pub(crate) struct Decl {"):]
    decl = decl[:decl.index("\n}\n")]
    check("a declaration says whether it had brackets, apart from its length",
          ("pub(crate) array: Option<i32>," in decl,
           rust_glsl("parse.rs").count("array = self.brackets()?;") >= 4,
           [n for n in ("parse.rs", "emit.rs", "flatten.rs", "lib.rs", "link.rs", "reflect.rs", "declare.rs",
                        "functions.rs", "entry.rs") if "array_len > 1" in rust_glsl(n)]),
          (True, True, []))
    if not GLSLC.exists():
        check("glslc is built", False, True)
        return
    with tempfile.TemporaryDirectory() as tmp:
        t = Path(tmp)
        (t / "vs.glsl").write_text(
            "attribute vec4 a_pos;\nattribute vec4 a_color;\n"
            "varying vec4 cg_FrontColor;\n"
            "void main() { cg_FrontColor = a_color; gl_Position = a_pos; }\n")
        (t / "fs.glsl").write_text(
            "precision mediump float;\n"
            "struct FragmentOutput {\n    vec4 _color[1];\n};\n"
            "struct Light {\n    vec4 tint[1];\n    float gain;\n};\n"
            "uniform Light u_light;\n"
            "varying vec4 cg_FrontColor;\n"
            "vec4 first(vec4 of[1]) { return of[0]; }\n"
            "void main()\n{\n"
            "    FragmentOutput _TMP4;\n"
            "    vec4 _local[1];\n"
            "    _local[0] = cg_FrontColor;\n"
            "    _TMP4._color[0] = vec4(cg_FrontColor.x, cg_FrontColor.y, cg_FrontColor.z,"
            " _local[0].w);\n"
            "    gl_FragColor = first(_TMP4._color) * u_light.tint[0] * u_light.gain;\n"
            "}\n")
        r = subprocess.run([str(GLSLC), str(t / "vs.glsl"), str(t / "fs.glsl")],
                           capture_output=True, text=True)
        check("a struct's member, a local and a parameter of one element stay arrays",
              (r.returncode, "    float4 _color[1];\n" in r.stdout,
               "    float4 _local[1];\n" in r.stdout,
               "float4 fsf_first(ios32_array<float4, 1> ios32a_of) {\n    thread float4 (&of)[1] = ios32a_of.v;\n" in r.stdout),
              (0, True, True, True))
        check("...and a struct uniform's member of one is a uniform array of one",
              ("    float4 u_light__tint[1];\n" in r.stdout,
               "_u.u_light__tint[0]" in r.stdout,
               "    float u_light__gain;\n" in r.stdout), (True, True, True))
        probe = subprocess.run(
            ["xcrun", "-sdk", "iphonesimulator", "metal", "-x", "metal", "-c", "-",
             "-o", "/dev/null"],
            input="kernel void nothing() {}\n", capture_output=True, text=True)
        if probe.returncode != 0:
            print("  note: the Metal compiler is not available here; not linked")
            return
        m = subprocess.run(
            ["xcrun", "-sdk", "iphonesimulator", "metal", "-x", "metal", "-",
             "-o", str(t / "out.metallib")],
            input=r.stdout, capture_output=True, text=True)
        check("...and Metal takes the source, an element assigned a float4",
              (m.returncode, "error" in m.stderr), (0, False))


@tier("mac")
def check_a_sampler_array_is_a_sampler_per_element() -> None:
    """A uniform array of samplers translates, each element a binding of its own.

    An engine can declare every texture a shader might read as three arrays --
    `uniform sampler2D g_colorSampler[kMaxColorSamplers];` and a cube and a
    shadow array beside it -- in all of its fragment shaders, and reads
    `texture2D(g_colorSampler[0], uv)`. A texture call took a name and nothing
    else as its sampler, so no program of that engine linked. GLSL ES 1.00 asks
    for a sampler array indexed by a constant, which lets the translator make
    the element the sampler: `g[1]` is a texture and a sampler state at the
    slot after `g[0]`'s, GL sees one uniform of N whose elements are set to
    units one at a time or in a run, and an element nothing reads is declared
    and never bound.
    """
    print("\na sampler array is a sampler per element")
    if not GLSLC.exists():
        check("glslc is built", False, True)
        return
    probe = subprocess.run(
        ["xcrun", "-sdk", "iphonesimulator", "metal", "-x", "metal", "-c", "-",
         "-o", "/dev/null"],
        input="kernel void nothing() {}\n", capture_output=True, text=True)
    if probe.returncode != 0:
        print("  note: the Metal compiler is not available here; translated but not linked")
    vertex = ("attribute vec4 v_Position;\nattribute vec2 v_UV0;\n"
              "uniform mat4 g_ProjectionMatrix;\n"
              "varying mediump vec2 f_UV0;\nvarying highp vec4 f_Shadow;\n"
              "void main() { f_UV0 = v_UV0; f_Shadow = v_Position;\n"
              "  gl_Position = g_ProjectionMatrix * v_Position; }\n")
    declared = ("#extension GL_EXT_shadow_samplers : require\n"
                "varying mediump vec2 f_UV0;\nvarying highp vec4 f_Shadow;\n"
                "const int kMaxColorSamplers = 4;\n"
                "const int kMaxCubeSamplers = 1;\n"
                "const int kMaxShadowSamplers = 2;\n"
                "uniform sampler2D g_colorSampler[kMaxColorSamplers];\n"
                "uniform samplerCube g_cubeSampler[kMaxCubeSamplers];\n"
                "uniform mediump sampler2DShadow g_shadowSampler[kMaxShadowSamplers];\n")

    def translate(t: Path, fragment: str, vs: str = vertex):
        (t / "vs.glsl").write_text(vs)
        (t / "fs.glsl").write_text(fragment)
        return subprocess.run([str(GLSLC), str(t / "vs.glsl"), str(t / "fs.glsl")],
                              capture_output=True, text=True)

    def links(t: Path, msl: str):
        if probe.returncode != 0:
            return None
        return subprocess.run(
            ["xcrun", "-sdk", "iphonesimulator", "metal", "-x", "metal", "-",
             "-o", str(t / "out.metallib")],
            input=msl, capture_output=True, text=True).returncode

    def sampler_lines(stderr: str) -> list[str]:
        return [" ".join(l.split()) for l in stderr.splitlines() if l.startswith("  sampler")]

    with tempfile.TemporaryDirectory() as tmp:
        t = Path(tmp)
        # The engine's own shape: three arrays sized by const ints, element
        # zero of the first one read and nothing else.
        r = translate(t, declared +
                      "void main() {\n"
                      " lowp vec4 texColor = texture2D(g_colorSampler[0], f_UV0);\n"
                      " gl_FragColor = texColor;\n}\n")
        check("element zero of an array sized by a const int translates and links",
              (r.returncode,
               "g_colorSampler__0.sample(g_colorSampler__0_smp, _in.f_UV0)" in r.stdout,
               links(t, r.stdout) in (None, 0)),
              (0, True, True))
        # One uniform an array, its slots in a row: four, then the cube's one,
        # then the shadow pair. Only the array something reads is active.
        check("each array is one uniform holding a run of slots, active when an element is read",
              ("7 samplers" in r.stderr, sampler_lines(r.stderr)),
              (True, ["sampler g_colorSampler slot 0 fs", "sampler g_cubeSampler slot 4",
                      "sampler g_shadowSampler slot 5"]))
        check("every element is a texture and a sampler state at its own index",
              [f"{ty} {name} [[texture({slot})]],\n    sampler {name}_smp [[sampler({slot})]]"
               in r.stdout
               for ty, name, slot in (("texture2d<float>", "g_colorSampler__0", 0),
                                      ("texture2d<float>", "g_colorSampler__3", 3),
                                      ("texturecube<float>", "g_cubeSampler__0", 4),
                                      ("depth2d<float>", "g_shadowSampler__0", 5),
                                      ("depth2d<float>", "g_shadowSampler__1", 6))],
              [True] * 5)

        # Later elements, a subscript that is arithmetic over a const int,
        # every texture built-in, an element handed to a function's sampler
        # parameter, and a helper that reaches an element by itself.
        r2 = translate(t, declared +
                       "const int kDetail = 1;\n"
                       "lowp vec4 pick(sampler2D s, mediump vec2 uv) { return texture2D(s, uv); }\n"
                       "lowp vec4 last(mediump vec2 uv) {\n"
                       "  return texture2D(g_colorSampler[kMaxColorSamplers - 1], uv); }\n"
                       "void main() {\n"
                       "  lowp vec4 c = texture2D(g_colorSampler[1], f_UV0);\n"
                       "  c += texture2D(g_colorSampler[kDetail + 1], f_UV0, -1.0);\n"
                       "  c += texture2DProj(g_colorSampler[(1)], f_Shadow);\n"
                       "  c += pick(g_colorSampler[kDetail], f_UV0) + last(f_UV0);\n"
                       "  c += textureCube(g_cubeSampler[0], f_Shadow.xyz);\n"
                       "  c *= shadow2DEXT(g_shadowSampler[1], f_Shadow.xyz);\n"
                       "  c *= shadow2DProjEXT(g_shadowSampler[kMaxShadowSamplers - 1], f_Shadow);\n"
                       "  gl_FragColor = c;\n}\n")
        check("a later element, a const-int subscript and each texture built-in translate and link",
              (r2.returncode,
               "g_colorSampler__1.sample(g_colorSampler__1_smp, _in.f_UV0)" in r2.stdout,
               "g_colorSampler__2.sample(g_colorSampler__2_smp, _in.f_UV0, bias(-1.0))" in r2.stdout,
               "g_colorSampler__1.sample(g_colorSampler__1_smp, ios32_proj(_in.f_Shadow))"
               in r2.stdout,
               "g_cubeSampler__0.sample(g_cubeSampler__0_smp, _in.f_Shadow.xyz)" in r2.stdout,
               "ios32_shadow(g_shadowSampler__1, _in.f_Shadow.xyz)" in r2.stdout,
               "ios32_shadow_proj(g_shadowSampler__1, _in.f_Shadow)" in r2.stdout,
               links(t, r2.stdout) in (None, 0)),
              (0, True, True, True, True, True, True, True))
        check("an element is passed to a sampler parameter, and reached by a helper, as a pair",
              ("pick(g_colorSampler__1, g_colorSampler__1_smp, _in.f_UV0)" in r2.stdout,
               "texture2d<float> g_colorSampler__3, sampler g_colorSampler__3_smp) {" in r2.stdout,
               "g_colorSampler__3, g_colorSampler__3_smp)" in r2.stdout,
               sampler_lines(r2.stderr)),
              (True, True, True,
               ["sampler g_colorSampler slot 0 fs", "sampler g_cubeSampler slot 4 fs",
                "sampler g_shadowSampler slot 5 fs"]))

        # A literal size, a plain sampler declared after the array -- which
        # takes the slot after the array's last -- and the vertex stage
        # declaring the same array and reading an element of its own.
        r3 = translate(
            t,
            "uniform sampler2D layers[3];\nuniform sampler2D mask;\n"
            "varying mediump vec2 f_UV0;\n"
            "void main() { gl_FragColor = texture2D(layers[2], f_UV0) * texture2D(mask, f_UV0); }\n",
            "attribute vec4 v_Position;\nuniform sampler2D layers[3];\n"
            "varying mediump vec2 f_UV0;\n"
            "void main() { f_UV0 = v_Position.xy;\n"
            "  gl_Position = v_Position + texture2DLod(layers[0], v_Position.xy, 0.0); }\n")
        check("an array both stages declare is one uniform, and a sampler after it follows its run",
              (r3.returncode, "4 samplers" in r3.stderr, sampler_lines(r3.stderr),
               "layers__0.sample(layers__0_smp, _in.v_Position.xy, level(0.0))" in r3.stdout,
               "layers__2.sample(layers__2_smp, _in.f_UV0)" in r3.stdout,
               "texture2d<float> mask [[texture(3)]]" in r3.stdout,
               links(t, r3.stdout) in (None, 0)),
              (0, True, ["sampler layers slot 0 vs fs", "sampler mask slot 3 fs"],
               True, True, True, True))

        # What is not a constant cannot pick a binding, so the call is written
        # once for each there is; a wrong element would be a texture of
        # another draw's.
        loop = translate(t, declared +
                         "void main() { lowp vec4 c = vec4(0.0);\n"
                         "  for (int i = 0; i < 2; i++) c += texture2D(g_colorSampler[i], f_UV0);\n"
                         "  gl_FragColor = c; }\n")
        past = translate(t, declared +
                         "void main() { gl_FragColor = texture2D(g_colorSampler[4], f_UV0); }\n")
        whole = translate(t, declared +
                          "lowp vec4 all(sampler2D s[4], mediump vec2 uv) { return texture2D(s[0], uv); }\n"
                          "void main() { gl_FragColor = all(g_colorSampler, f_UV0); }\n")
        many = translate(t, "uniform sampler2D a[9];\nuniform sampler2D b[8];\n"
                            "varying mediump vec2 f_UV0;\n"
                            "void main() { gl_FragColor = texture2D(a[0], f_UV0); }\n")
        check("a subscript that is not a constant asks which element it is, and one past the end is refused by name",
              (loop.returncode,
               "(ios32_eq(i, 0) ? g_colorSampler__0.sample(g_colorSampler__0_smp, _in.f_UV0) : "
               "(ios32_eq(i, 1) ? g_colorSampler__1.sample(" in loop.stdout,
               past.returncode != 0,
               "has 4 elements and is indexed at 4" in past.stderr),
              (0, True, True, True))
        check("...and so is the array used whole, and more elements than Metal has slots",
              (whole.returncode != 0, "is used whole" in whole.stderr,
               many.returncode != 0, "declares 17 samplers" in many.stderr),
              (True, True, True, True))

    hdr = read_source("core/include/ios32/glsl_msl.h")
    gl = read_source("core/src/metal_gl.mm")
    check("the reflection says which elements are read",
          "uint32_t sampler_elements = 0;" in hdr, True)
    check("...in Rust and across its ABI",
          ("        elements: u32,\n    },\n" in rust_glsl("lib.rs"),
           "*elements |= 1u32.wrapping_shl(i as u32);" in rust_glsl("reflect.rs"),
           "uint32_t sampler_elements;" in read_source("core/include/ios32/rust/glsl.h")),
          (True, True, True))
    # The GL side. There is no context to make a program in on this machine,
    # so these read the code: a link lists a slot for each element that is
    # read, a draw binds that list, and a unit is stored at the location's own
    # element whichever call sets it.
    link = gl[gl.index("    p.sampler_slots.clear();"):]
    link = link[:link.index("p.locs.clear();")]
    check("a link lists one binding for each element a shader reads",
          ("for (int e = 0; e < u.array_len; ++e)" in link,
           "if (u.sampler_elements >> e & 1) p.sampler_slots.push_back({(int)i, u.sampler_index + e});"
           in link),
          (True, True))
    draw = gl[gl.index("    for (const SamplerSlot& bound : p.sampler_slots) {"):]
    draw = draw[:draw.index("\n    }\n")]
    check("a draw binds each of them from its own unit at its own slot",
          ("int unit = p.sampler_unit[bound.slot];" in draw,
           "[s.enc setFragmentTexture:image atIndex:bound.slot];" in draw,
           "[s.enc setFragmentSamplerState:smp atIndex:bound.slot];" in draw,
           "u.sampler_index" in draw),
          (True, True, True, False))
    one = gl[gl.index("void ios32_glUniform1i(GLint location, GLint v0) {"):]
    one = one[:one.index("\n}\n")]
    many_src = gl[gl.index("void setUniform(GLint location, GLsizei count, UniformCall call,"):]
    many_src = many_src[:many_src.index("\n}\n")]
    read = gl[gl.index("static bool uniformValue(GLuint program, GLint location, float* out, int* n) {"):]
    read = read[:read.index("\n}\n")]
    check("glUniform1i on name[1] sets the second slot, glUniform1iv a run, and both read back",
          ("setUniformInts(location, 1, 1, &v0);" in one,
           "t.program->sampler_unit[slot] = (int)value[e];" in many_src,
           "const int slot = t.uniform->sampler_index + t.element + e;" in many_src,
           "const int slot = u.sampler_index + l.element;" in read,
           "(float)p.sampler_unit[slot]" in read),
          (True, True, True, True, True))
    loc = gl[gl.index("GLint ios32_glGetUniformLocation("):]
    loc = loc[:loc.index("\n}\n")]
    check("a location is one element of the array, by name[i] or by the bare name for the first",
          ("if (!u.is_array || !subscript(rest, &element)) continue;" in loc,
           "if (element >= u.listed) return -1;" in loc,
           "p.locs[l].uniform == (int)i && p.locs[l].element == element" in loc),
          (True, True, True))


@tier("mac")
def check_shaders() -> None:
    """Translate every shader pair and hand the result to Apple's compiler.

    All of them were written for the tests. 00-08 are plain 2D drawing --
    coloured and textured vertices, packed colours scaled in the shader,
    gl_Position adjusted a component at a time after the matrix, a sampler
    named `texture`, a light, a toned greyscale -- five vertex shaders and four
    fragment shaders, each put with each, the pairs whose fragment shader reads
    a coordinate the vertex shader does not write among them; 90/91 is a pair
    covering the constructs those do not use (loops, helper functions, discard,
    array uniforms, projective sampling) so that regressions there are caught
    by a test rather than by a black screen; 09 is a vertex shader whose
    matrices are made of vectors and scalars together. `metal` accepting the
    output is the check that matters -- it is the same front end the runtime
    will use.
    """
    print("\nshader translation")
    if not GLSLC.exists():
        check("glslc is built", False, True)
        return
    # Whether the Metal compiler can actually run, which is not the same
    # question as whether xcrun can find it. Xcode 26 moved the toolchain into
    # a downloadable component, so on a machine that has not fetched it `metal`
    # resolves, runs, and exits with "cannot execute tool 'metal' due to
    # missing Metal Toolchain" -- and every pair in the corpus then reads as a
    # translation this side got wrong. Asked by compiling the smallest possible
    # shader rather than by parsing that message.
    metal = subprocess.run(
        ["xcrun", "-sdk", "iphonesimulator", "metal", "-x", "metal", "-c", "-",
         "-o", "/dev/null"],
        input="kernel void nothing() {}\n", capture_output=True, text=True)
    if metal.returncode != 0:
        print("  note: the Metal compiler is not available here "
              "(xcodebuild -downloadComponent MetalToolchain); "
              "the translations are checked but not compiled")
    vs = sorted(SHADERS.glob("*_vs.glsl"))
    fs = sorted(SHADERS.glob("*_fs.glsl"))
    # 90/91 is a matched pair by construction; the others are interchangeable,
    # and every combination has to survive because a guest picks the pairing
    # at run time.
    pairs = [(v, f) for v in vs for f in fs
             if (v.name.startswith("90") == f.name.startswith("91"))]
    bad_translate: list[str] = []
    bad_metal: list[str] = []
    for v, f in pairs:
        r = subprocess.run([str(GLSLC), str(v), str(f)], capture_output=True, text=True)
        if r.returncode != 0:
            bad_translate.append(f"{v.stem}+{f.stem}: {r.stderr.strip().splitlines()[-1]}")
            continue
        if metal.returncode != 0:
            continue
        m = subprocess.run(
            ["xcrun", "-sdk", "iphonesimulator", "metal", "-x", "metal", "-c", "-",
             "-o", "/dev/null"],
            input=r.stdout, capture_output=True, text=True)
        if m.returncode != 0:
            bad_metal.append(f"{v.stem}+{f.stem}: {m.stderr.strip().splitlines()[0]}")
    check(f"all {len(pairs)} shader pairs translate", bad_translate, [])
    if metal.returncode == 0:
        check("Metal accepts every translation", bad_metal, [])

    # The uniform offsets are what glUniform4fv writes to, so a layout change is
    # a silently wrong picture rather than a compile error. Pin them.
    r = subprocess.run([str(GLSLC), str(SHADERS / "90_vs.glsl"), str(SHADERS / "91_fs.glsl")],
                       capture_output=True, text=True)
    offsets = dict(re.findall(r"uniform\s+(\w+)\s+\+(\d+)", r.stderr))
    check("mat3 uniform follows mat4 at its own alignment",
          (offsets.get("mvp"), offsets.get("normalMatrix"), offsets.get("lightPos")),
          ("0", "64", "112"))
    check("uniform buffer size is rounded to its widest member",
          field(r.stderr, r"uniform buffer: (\d+) bytes"), 192)

    # A macro whose body names other macros is rescanned, as C's is.
    # Marmalade's IwGx fragment shader writes `#define TERM0 VERT_COL *
    # texture2D(inSampler0, OUT_UV0)` with both inner names macros for its
    # varyings; without the rescan every program built on it fails to link.
    import tempfile as _tmp_nested
    with _tmp_nested.TemporaryDirectory() as d:
        vs = Path(d) / "nest_vs.glsl"
        vs.write_text("attribute vec4 inVert;\nattribute vec4 inCol;\n"
                      "varying lowp vec4 outCol;\n"
                      "void main() { gl_Position = inVert; outCol = inCol; }\n")
        fs = Path(d) / "nest_fs.glsl"
        fs.write_text("#define COL_STREAM \n"
                      "varying lowp vec4 outCol;\n"
                      "#if defined COL_STREAM || defined LIGHT_AMBIENT\n"
                      "\t#define VERT_COL outCol\n"
                      "#else\n"
                      "\t#define VERT_COL vec4(1.0)\n"
                      "#endif\n"
                      "#define TERM0 VERT_COL * 2.0\n"
                      "#define SELF SELF\n"
                      "void main() { gl_FragColor = TERM0; }\n")
        r = subprocess.run([str(GLSLC), str(vs), str(fs)], capture_output=True, text=True)
        check("a macro's body is rescanned for the macros it names",
              (r.returncode, "VERT_COL" in r.stdout, "TERM0" in r.stdout, "_in.outCol" in r.stdout),
              (0, False, False, True))
        # ...and with the rest of the line: an object-like macro whose body
        # names a function-like one calls it with the '(' after it, which is
        # how a fixed-function emulation picks its texture-combine operation.
        fs.write_text("varying lowp vec4 outCol;\n"
                      "#define RGB0_OPERAND MODULATE\n"
                      "#define A0_OPERAND REPLACE\n"
                      "#define REPLACE( aSrc0, aSrc1, aSrc2 ) aSrc0\n"
                      "#define MODULATE( aSrc0, aSrc1, aSrc2 ) aSrc0 * aSrc1\n"
                      "void main() {\n"
                      "  lowp vec4 p = outCol;\n"
                      "  p.rgb = RGB0_OPERAND(outCol.rgb, vec3(0.5), vec3(0.0));\n"
                      "  p.a = A0_OPERAND(outCol.a, 2.0, 3.0);\n"
                      "  gl_FragColor = p;\n"
                      "}\n")
        r = subprocess.run([str(GLSLC), str(vs), str(fs)], capture_output=True, text=True)
        check("...and with the rest of its line, so it can name a function-like macro",
              (r.returncode, "MODULATE" in r.stdout, "REPLACE" in r.stdout, "OPERAND" in r.stdout,
               "p.rgb = (_in.outCol.rgb * float3(0.5));" in r.stdout,
               "p.a = _in.outCol.a;" in r.stdout),
              (0, False, False, False, True, True))
        # Two functions of one name, one taking a sampler and one reaching the
        # uniform sampler itself. A call was handed the extra parameters of
        # whichever was defined last, so the one-argument overload's call to
        # the two-argument one passed the uniform twice and Metal found no
        # function to match: a game's colour grading failed to link and the
        # game threw on it.
        fs.write_text("varying lowp vec4 outCol;\n"
                      "uniform sampler2D LUT;\n"
                      "vec3 grade(sampler2D lut, vec3 c) { return texture2D(lut, c.xy).rgb; }\n"
                      "vec3 grade(vec3 c) { return grade(LUT, c); }\n"
                      "void main() { gl_FragColor = vec4(grade(outCol.rgb), 1.0); }\n")
        r = subprocess.run([str(GLSLC), str(vs), str(fs)], capture_output=True, text=True)
        check("an overload's call carries its own callee's extra parameters, not its namesake's",
              (r.returncode, "return fsf_grade(LUT, LUT_smp, c);" in r.stdout,
               "fsf_grade(_in.outCol.rgb, LUT, LUT_smp)" in r.stdout),
              (0, True, True))

        # A line ends at a carriage return, at a line feed, or at the pair,
        # which is one line end (GLSL ES 1.00, 3.1). A vertex shader saved
        # with carriage returns alone was a single line here: its opening `//`
        # rule took the whole file for a comment, the stage had no main(), and
        # a game that never asks whether its programs linked found none of
        # their uniforms and wrote through the null it was answered with.
        vs.write_bytes(b"//------------------------------\r"
                       b"// Draws a model.\r"
                       b"#define SCALE 2.0\r"
                       b"attribute vec4 inVert;\r"
                       b"uniform mat4 mvp;\r"
                       b"uniform float flash;\r"
                       b"#ifdef NOT_DEFINED\r"
                       b"uniform float skipped;\r"
                       b"#endif\r"
                       b"varying lowp vec4 outCol;\r"
                       b"void main() {\r"
                       b"  gl_Position = mvp * inVert * SCALE; // scaled\r"
                       b"#ifdef NOT_DEFINED\r"
                       b"  gl_Position.x += skipped;\r"
                       b"#endif\r"
                       b"  outCol = vec4(1.0);\r"
                       b"}\r")
        fs.write_bytes(b"// Lights it.\r\n"
                       b"precision mediump float;\r\n"
                       b"uniform float flash;\r\n"
                       b"varying lowp vec4 outCol;\r\n"
                       b"void main() { gl_FragColor = outCol * flash; }\r\n")
        r = subprocess.run([str(GLSLC), str(vs), str(fs)], capture_output=True, text=True)
        flash = re.search(r"uniform\s+flash\s.*", r.stderr)
        check("a shader whose lines end with carriage returns alone is read line by line",
              (r.returncode, flash is not None and flash.group(0).split()[-1],
               "skipped" in r.stderr + r.stdout,
               "_out.position = ((_u.mvp * _in.inVert) * 2.0);" in r.stdout),
              (0, "fs", False, True))
        if metal.returncode == 0 and r.returncode == 0:
            m = subprocess.run(
                ["xcrun", "-sdk", "iphonesimulator", "metal", "-x", "metal", "-c", "-",
                 "-o", "/dev/null"],
                input=r.stdout, capture_output=True, text=True)
            check("...and Metal accepts what it became", m.stderr.strip(), "")
        # ...and the pair counts once, so the line an error names is the line
        # an editor shows: here the fifth, after two lines ended each way.
        fs.write_bytes(b"// Lights it.\r"
                       b"precision mediump float;\r\n"
                       b"varying lowp vec4 outCol;\r"
                       b"\r\n"
                       b"#ifdef\r\n"
                       b"void main() { gl_FragColor = outCol; }\r")
        r = subprocess.run([str(GLSLC), str(vs), str(fs)], capture_output=True, text=True)
        check("...a carriage return with its line feed is one line end to an error's line number",
              (r.returncode, r.stderr.strip()), (1, "glslc: #ifdef needs a name (line 5)"))
        # The lexer keeps a line count of its own, for what the parser refuses.
        fs.write_bytes(b"// Lights it.\r"
                       b"precision mediump float;\r\n"
                       b"varying lowp vec4 outCol;\r"
                       b"\r\n"
                       b"\r"
                       b"void main() { nothing(outCol)(1.0); }\r")
        r = subprocess.run([str(GLSLC), str(vs), str(fs)], capture_output=True, text=True)
        check("...and to the line of what the parser refuses",
              (r.returncode, r.stderr.strip()),
              (1, "glslc: only a named function or constructor can be called (line 6)"))

        # A helper that hands its own sampler parameter to another helper. A
        # sampler is two parameters in the translation, the texture and the
        # sampler beside it, and only a uniform sampler was passed as the two:
        # the call matched no function, and since every helper is written out,
        # called or not, a program with such a pair in it did not compile.
        vs.write_text("attribute vec4 inVert;\nattribute vec4 inCol;\n"
                      "varying lowp vec4 outCol;\n"
                      "void main() { gl_Position = inVert; outCol = inCol; }\n")
        helpers = ("varying lowp vec4 outCol;\n"
                   "uniform sampler2D tex;\n"
                   "float inner(sampler2D s, vec2 c){return texture2D(s,c).r;}\n"
                   "float outer(sampler2D s, vec3 p){return inner(s,p.xy);}\n"
                   # A parameter that is no sampler hides the uniform that is.
                   "vec2 twice(vec2 c){return c*2.0;}\n"
                   "vec2 hidden(vec2 tex){return twice(tex);}\n")
        for how, body in (("called", "gl_FragColor = vec4(outer(tex, outCol.xyz));"),
                          ("not called", "gl_FragColor = outCol;")):
            fs.write_text(helpers + "void main() { " + body + " }\n")
            r = subprocess.run([str(GLSLC), str(vs), str(fs)], capture_output=True, text=True)
            check(f"a helper passes its sampler parameter on with its sampler ({how})",
                  (r.returncode, "return fsf_inner(s, s_smp, p.xy);" in r.stdout,
                   "return fsf_twice(tex);" in r.stdout,
                   ("fsf_outer(tex, tex_smp, " in r.stdout) == (how == "called")),
                  (0, True, True, True))
            if metal.returncode == 0 and r.returncode == 0:
                m = subprocess.run(
                    ["xcrun", "-sdk", "iphonesimulator", "metal", "-x", "metal", "-c", "-",
                     "-o", "/dev/null"],
                    input=r.stdout, capture_output=True, text=True)
                check(f"...and Metal finds the function it calls ({how})",
                      m.returncode, 0)

        # A directive's name is an identifier and ends where it does. Split on
        # white space alone, `#endif]` -- a stray bracket a shipped shader
        # carries -- was a directive named `endif]`: passed over in a group
        # being skipped, so the group never closed ("unterminated #if"),
        # refused in one being taken, and `#else]` dropped its arm silently.
        vs.write_text("attribute vec4 inVert;\nattribute vec4 inCol;\n"
                      "varying lowp vec4 outCol;\n"
                      "void main() { gl_Position = inVert; outCol = inCol; }\n")
        for how, decl, used in (
                ("#endif] closes a group being skipped",
                 "#if GL_ES && defined(NOT_DEFINED)\nuniform float skipped;\n#endif]\n"
                 "uniform float after;\n", "after"),
                ("#endif] closes a group being taken",
                 "#define ON 1\n#if ON\nuniform float taken;\n#endif]\n", "taken"),
                ("#else] opens the other arm",
                 "#ifdef NOT_DEFINED\nuniform float first;\n#else]\nuniform float second;\n#endif\n",
                 "second"),
                ("#    endif] closes a group nested in a skipped one",
                 "#if 0\n#    if 1\nuniform float inner;\n#    endif]\n#endif\n"
                 "uniform float after;\n", "after")):
            fs.write_text("varying lowp vec4 outCol;\n" + decl +
                          "void main() { gl_FragColor = outCol * " + used + "; }\n")
            r = subprocess.run([str(GLSLC), str(vs), str(fs)], capture_output=True, text=True)
            check(f"a character glued to a directive's name is not part of it: {how}",
                  (r.returncode, re.findall(r"uniform\s+(\w+)\s+\+", r.stderr)), (0, [used]))
            if metal.returncode == 0 and r.returncode == 0:
                m = subprocess.run(
                    ["xcrun", "-sdk", "iphonesimulator", "metal", "-x", "metal", "-c", "-",
                     "-o", "/dev/null"],
                    input=r.stdout, capture_output=True, text=True)
                check(f"...and Metal accepts what it became ({how})", m.returncode, 0)

    # GL_EXT_frag_depth's gl_FragDepthEXT, written and read back: twelve apps
    # of the corpus failed to link on the undeclared name. It compiles, and
    # Metal accepts it, as a variable of the fragment function's own.
    import tempfile as _tmp_depth
    with _tmp_depth.TemporaryDirectory() as d:
        vs = Path(d) / "depth_vs.glsl"
        vs.write_text("attribute vec4 pos;\nvoid main() { gl_Position = pos; }\n")
        fs = Path(d) / "depth_fs.glsl"
        fs.write_text("#extension GL_EXT_frag_depth : enable\n"
                      "precision mediump float;\n"
                      "void main() { gl_FragDepthEXT = 0.5; gl_FragColor = vec4(gl_FragDepthEXT); }\n")
        r = subprocess.run([str(GLSLC), str(vs), str(fs)], capture_output=True, text=True)
        compiled = None
        if metal.returncode == 0 and r.returncode == 0:
            compiled = subprocess.run(
                ["xcrun", "-sdk", "iphonesimulator", "metal", "-x", "metal", "-c", "-",
                 "-o", "/dev/null"], input=r.stdout, capture_output=True, text=True).returncode
        check("gl_FragDepthEXT translates to the fragment's own depth variable",
              (r.returncode, "gl_FragDepthEXT" in r.stdout, "_fragDepth = 0.5" in r.stdout,
               compiled if metal.returncode == 0 else 0),
              (0, False, True, 0))

    # A constructor that uses only part of its last argument: GLSL's
    # vec2(xs0, t) with t a vec2 is vec2(xs0, t.x), which MSL refuses.
    import tempfile as _tmp_ctor
    with _tmp_ctor.TemporaryDirectory() as d:
        vs = Path(d) / "ctor_vs.glsl"
        vs.write_text("attribute vec4 pos;\nvarying vec2 uv;\n"
                      "void main() { uv = pos.xy; gl_Position = vec4(pos.xyz, 1.0); }\n")
        fs = Path(d) / "ctor_fs.glsl"
        fs.write_text("precision mediump float;\nvarying vec2 uv;\nuniform sampler2D tex;\n"
                      "void main() { vec2 t = uv * 2.0; float xs0 = uv.x;\n"
                      "  vec3 c = vec3(t, uv); vec4 w = vec4(c, t);\n"
                      "  gl_FragColor = texture2D(tex, vec2(xs0, t)) * w; }\n")
        r = subprocess.run([str(GLSLC), str(vs), str(fs)], capture_output=True, text=True)
        compiled = None
        if metal.returncode == 0 and r.returncode == 0:
            compiled = subprocess.run(
                ["xcrun", "-sdk", "iphonesimulator", "metal", "-x", "metal", "-c", "-",
                 "-o", "/dev/null"], input=r.stdout, capture_output=True, text=True).returncode
        check("a constructor's last argument may be used only in part",
              (r.returncode, "ios32_vec2(xs0, t)" in r.stdout,
               "float4(_in.pos.xyz, 1.0)" in r.stdout or "float4(pos.xyz, 1.0)" in r.stdout
               or "1.0)" in r.stdout, compiled if metal.returncode == 0 else 0),
              (0, True, True, 0))

    # Unity's bvec4 uniform, stored as the ints glUniform4iv writes and read
    # back as bools, and GL_OES_EGL_image_external's sampler as a 2D texture.
    # Every program declaring either failed to link.
    import tempfile as _tmp_unity
    with _tmp_unity.TemporaryDirectory() as d:
        vs = Path(d) / "unity_vs.glsl"
        vs.write_text("attribute vec4 pos;\nuniform bvec4 unity_MetaVertexControl;\n"
                      "varying vec2 uv;\n"
                      "void main() { uv = pos.xy; vec4 p = pos;\n"
                      "  if (unity_MetaVertexControl.x) p.z = 0.0;\n"
                      "  if (any(unity_MetaVertexControl)) p.w = 1.0;\n"
                      "  gl_Position = p; }\n")
        fs = Path(d) / "unity_fs.glsl"
        fs.write_text("#extension GL_OES_EGL_image_external : require\n"
                      "precision mediump float;\nvarying vec2 uv;\n"
                      "uniform samplerExternalOES _MainTex;\n"
                      "void main() { gl_FragColor = texture2D(_MainTex, uv); }\n")
        r = subprocess.run([str(GLSLC), str(vs), str(fs)], capture_output=True, text=True)
        compiled = None
        if metal.returncode == 0 and r.returncode == 0:
            compiled = subprocess.run(
                ["xcrun", "-sdk", "iphonesimulator", "metal", "-x", "metal", "-c", "-",
                 "-o", "/dev/null"], input=r.stdout, capture_output=True, text=True).returncode
        check("a bvec4 uniform is kept as ints and an external sampler is a 2D texture",
              (r.returncode, "int4 unity_MetaVertexControl" in r.stdout,
               "bool4(_u.unity_MetaVertexControl)" in r.stdout,
               "texture2d<float> _MainTex" in r.stdout, compiled if metal.returncode == 0 else 0),
              (0, True, True, True, 0))

    # A line an engine's own preprocessor left behind. An engine may resolve its
    # includes itself and still hand the driver the #include line, which the
    # iPad's compiler let through; refusing it failed every program the game
    # built.
    import tempfile as _tmp
    with _tmp.TemporaryDirectory() as d:
        vs = Path(d) / "inc_vs.glsl"
        vs.write_text('#include "../commons/defines.sh"\n'
                      "attribute vec4 pos;\nvoid main() { gl_Position = pos; }\n")
        fs = Path(d) / "inc_fs.glsl"
        fs.write_text("precision mediump float;\nvoid main() { gl_FragColor = vec4(1.0); }\n")
        r = subprocess.run([str(GLSLC), str(vs), str(fs)], capture_output=True, text=True)
    check("a stray #include an engine left behind is passed over",
          (r.returncode, "unsupported preprocessor directive" in r.stderr), (0, False))

    # Comments go before any directive is read, as the language has them go.
    # A lightmap shader can comment out an #ifdef block with /* ... */, and
    # when the directives inside were obeyed its `#endif*/` failed the link of
    # every program the game's world was lit with. A line comment after a
    # #define is not part of the macro either.
    with _tmp.TemporaryDirectory() as d:
        vs = Path(d) / "cm_vs.glsl"
        vs.write_text("attribute vec4 pos;\nvoid main() { gl_Position = pos; }\n")
        fs = Path(d) / "cm_fs.glsl"
        fs.write_text("precision mediump float;\n"
                      "/*#ifdef SP\n#define TB\n#endif*/\n"
                      "#define GAIN 0.5 // halved\n"
                      "#ifdef TB\nthis line would not compile\n#endif\n"
                      "void main() { gl_FragColor = vec4(GAIN); }\n")
        r = subprocess.run([str(GLSLC), str(vs), str(fs)], capture_output=True, text=True)
    check("a commented-out directive is not obeyed, nor a comment kept in a macro",
          (r.returncode, "unsupported preprocessor directive" in r.stderr,
           "halved" in r.stdout, "would not compile" in r.stdout),
          (0, False, False, False))

    # A macro that takes arguments. A shader can pick its alpha test with
    # `#define NEEDS_DISCARD(C)\t(C.a < 0.5)`, and refusing the form failed
    # every program that included it.
    with _tmp.TemporaryDirectory() as d:
        vs = Path(d) / "fn_vs.glsl"
        vs.write_text("attribute vec4 pos;\nvoid main() { gl_Position = pos; }\n")
        fs = Path(d) / "fn_fs.glsl"
        fs.write_text("precision mediump float;\n#define HALF 0.5\n"
                      "#define NEEDS_DISCARD(C)\t(C.a < HALF)\n"
                      "#define SCALE(a, b) ((a) * (b))\n"
                      "void main() { vec4 c = vec4(SCALE(SCALE(0.25, 2.0), 1.0));\n"
                      "  if (NEEDS_DISCARD(c)) discard;\n  gl_FragColor = c; }\n")
        r = subprocess.run([str(GLSLC), str(vs), str(fs)], capture_output=True, text=True)
    check("a macro that takes arguments is expanded, nested and with its body's macros",
          (r.returncode, "((0.25) * (2.0))" in r.stdout and "(c.a < 0.5)" in r.stdout),
          (0, True))

    # ...with its arguments over several lines, as C allows. Skinned shaders
    # can spell STORE_MAT3_VARYING(tangentSpace, ...) over four, and refusing
    # it failed the link; a game that then reads the info log line by line
    # faulted where it found no newline.
    with _tmp.TemporaryDirectory() as d:
        vs = Path(d) / "ml_vs.glsl"
        vs.write_text("attribute vec4 pos;\nvarying vec3 m[3];\n"
                      "#define STORE3(N, a, b, c) N[0] = vec3(a); N[1] = vec3(b); N[2] = vec3(c);\n"
                      "void main() {\n  STORE3(m,\n         1.0,\n         2.0,\n         3.0)\n"
                      "  gl_Position = pos;\n}\n")
        fs = Path(d) / "ml_fs.glsl"
        fs.write_text("precision mediump float;\nvarying vec3 m[3];\n"
                      "void main() { gl_FragColor = vec4(m[0] + m[1] + m[2], 1.0); }\n")
        r = subprocess.run([str(GLSLC), str(vs), str(fs)], capture_output=True, text=True)
    check("a macro call whose arguments run over several lines is expanded",
          (r.returncode, "float3(3.0)" in r.stdout), (0, True))
    # Text spliced the way a preprocessor splices tokens, never so that two
    # run together. An argument of -5.0 into a body that says (END-START) is
    # `190.0--5.0` as characters, which the lexer read as a decrement. Operators
    # written together stay together.
    with _tmp.TemporaryDirectory() as d:
        vs = Path(d) / "tk_vs.glsl"
        vs.write_text("attribute vec4 pos;\nvarying float f;\n#define NEG -1.0\n"
                      "#define FOG(M, START, END) min(M, max(0.0, (pos.w - START)/(END-START)))\n"
                      "void main() {\n  f = FOG(1.0, -5.0, 190.0) + (2.0-NEG);\n"
                      "  bool b = f <= 1.0 && f >= 0.0;\n  gl_Position = pos * (b ? 1.0 : 0.5);\n}\n")
        fs = Path(d) / "tk_fs.glsl"
        fs.write_text("precision mediump float;\nvarying float f;\n"
                      "void main() { gl_FragColor = vec4(f); }\n")
        r = subprocess.run([str(GLSLC), str(vs), str(fs)], capture_output=True, text=True)
    check("a macro's argument never runs together with the operator beside it",
          (r.returncode, "(190.0 - -5.0)" in r.stdout, "(2.0 - -1.0)" in r.stdout),
          (0, True, True))
    # A file-scope name that namespace metal also has. A shader that declares
    # `const vec3 bias` is ambiguous against metal::bias.
    with _tmp.TemporaryDirectory() as d:
        vs = Path(d) / "bias_vs.glsl"
        vs.write_text("attribute vec4 pos;\nvoid main() { gl_Position = pos; }\n")
        fs = Path(d) / "bias_fs.glsl"
        fs.write_text("precision mediump float;\nconst vec3 bias = vec3(-0.0625, -0.5, -0.5);\n"
                      "uniform vec3 level;\nvoid main() { gl_FragColor = vec4(level + bias, 1.0); }\n")
        r = subprocess.run([str(GLSLC), str(vs), str(fs)], capture_output=True, text=True)
        compiled = None
        if r.returncode == 0 and metal.returncode == 0:
            compiled = subprocess.run(
                ["xcrun", "-sdk", "iphonesimulator", "metal", "-x", "metal", "-c", "-",
                 "-o", "/dev/null"], input=r.stdout, capture_output=True, text=True).returncode
    with _tmp.TemporaryDirectory() as d:
        vs = Path(d) / "kw_vs.glsl"
        vs.write_text("attribute vec4 vertex;\nvoid main() { gl_Position = vertex; }\n")
        fs = Path(d) / "kw_fs.glsl"
        fs.write_text("precision mediump float;\nvoid main() { gl_FragColor = vec4(1.0); }\n")
        r2 = subprocess.run([str(GLSLC), str(vs), str(fs)], capture_output=True, text=True)
        compiled2 = None
        if r2.returncode == 0 and metal.returncode == 0:
            compiled2 = subprocess.run(
                ["xcrun", "-sdk", "iphonesimulator", "metal", "-x", "metal", "-c", "-",
                 "-o", "/dev/null"], input=r2.stdout, capture_output=True, text=True).returncode
    # A shader can name a vertex attribute `vertex`, an MSL keyword.
    check("an attribute named for an MSL qualifier is renamed",
          (r2.returncode, "ios32r_vertex" in r2.stdout, compiled2 in (None, 0)), (0, True, True))
    # A struct member named for something of namespace metal is declared
    # under its renamed spelling and must be read under it. A screen pass can
    # have a struct with a `bool filter`; read as setup.filter, the pass
    # failed to link and nothing reached the display.
    with _tmp.TemporaryDirectory() as d:
        vs = Path(d) / "sm_vs.glsl"
        vs.write_text("attribute vec4 pos;\nvoid main() { gl_Position = pos; }\n")
        fs = Path(d) / "sm_fs.glsl"
        fs.write_text("precision mediump float;\nstruct SETUP { bool filter; vec4 colour; };\n"
                      "void main() {\n  SETUP setup;\n  setup.filter = false;\n"
                      "  setup.colour = vec4(1.0);\n  if (setup.filter) setup.colour.rgb *= 0.5;\n"
                      "  gl_FragColor = setup.colour.zyxw;\n}\n")
        r3 = subprocess.run([str(GLSLC), str(vs), str(fs)], capture_output=True, text=True)
        compiled3 = None
        if r3.returncode == 0 and metal.returncode == 0:
            compiled3 = subprocess.run(
                ["xcrun", "-sdk", "iphonesimulator", "metal", "-x", "metal", "-c", "-",
                 "-o", "/dev/null"], input=r3.stdout, capture_output=True, text=True).returncode
    # A helper that names a built-in is handed what main() holds it in. A
    # particle shader may read gl_Position.w in a fade helper; `_out` was
    # undeclared there and every such program failed to link.
    with _tmp.TemporaryDirectory() as d:
        vs = Path(d) / "bi_vs.glsl"
        vs.write_text("attribute vec4 inPos;\nuniform mat4 mvp;\nuniform vec2 dists;\nvarying float fade;\n"
                      "float computeFade() { return clamp((gl_Position.w - dists.x) / (dists.y - dists.x), 0.0, 1.0); }\n"
                      "float twice() { return computeFade() * 2.0; }\n"
                      "void main() { gl_Position = mvp * inPos; fade = twice(); }\n")
        fs = Path(d) / "bi_fs.glsl"
        fs.write_text("precision mediump float;\nvarying float fade;\n"
                      "void paint(vec4 c) { gl_FragColor = c * (gl_FrontFacing ? 1.0 : 0.5) + vec4(gl_FragCoord.x * 0.0); }\n"
                      "void main() { paint(vec4(fade)); }\n")
        r4 = subprocess.run([str(GLSLC), str(vs), str(fs)], capture_output=True, text=True)
        compiled4 = None
        if r4.returncode == 0 and metal.returncode == 0:
            compiled4 = subprocess.run(
                ["xcrun", "-sdk", "iphonesimulator", "metal", "-x", "metal", "-c", "-",
                 "-o", "/dev/null"], input=r4.stdout, capture_output=True, text=True).returncode
    check("a helper that names a built-in is handed it, through the helpers that call it",
          (r4.returncode, "vsf_computeFade(thread Ios32Varying& _out" in r4.stdout,
           "vsf_computeFade(_out, _u)" in r4.stdout,
           "thread float4& _fragColor, bool _frontFacing" in r4.stdout, compiled4 in (None, 0)),
          (0, True, True, True, True))
    # A struct uniform, spread into a uniform per member under GL's own names.
    # Unity's fixed-function emulation declares _glesLightModel and an array
    # of _glesLightSource the way ES 1.1 named them; four apps of pass 8 failed
    # to link every such program.
    with _tmp.TemporaryDirectory() as d:
        vs = Path(d) / "su_vs.glsl"
        vs.write_text("attribute vec4 v;\nattribute vec3 n;\nuniform mat4 mvp;\n"
                      "struct LM { vec4 ambient; };\nuniform LM _glesLightModel;\n"
                      "struct LS { vec4 diffuse; vec4 position; };\nuniform LS _glesLightSource[8];\n"
                      "varying vec4 col;\n"
                      "vec3 lit(int i) { return _glesLightSource[i].diffuse.rgb * max(dot(n, _glesLightSource[i].position.xyz), 0.0); }\n"
                      "void main() { vec3 c = _glesLightModel.ambient.rgb;\n"
                      "  for (int i = 0; i < 4; ++i) c += lit(i);\n"
                      "  col = vec4(c, 1.0); gl_Position = mvp * v; }\n")
        fs = Path(d) / "su_fs.glsl"
        fs.write_text("precision mediump float;\nvarying vec4 col;\nvoid main() { gl_FragColor = col; }\n")
        r5 = subprocess.run([str(GLSLC), str(vs), str(fs)], capture_output=True, text=True)
        compiled5 = None
        if r5.returncode == 0 and metal.returncode == 0:
            compiled5 = subprocess.run(
                ["xcrun", "-sdk", "iphonesimulator", "metal", "-x", "metal", "-c", "-",
                 "-o", "/dev/null"], input=r5.stdout, capture_output=True, text=True).returncode
    check("a struct uniform is a uniform per member, named as GL names it",
          (r5.returncode, "float4 _glesLightSource__position[8];" in r5.stdout,
           "_u._glesLightSource__diffuse[i].rgb" in r5.stdout,
           "_glesLightModel.ambient" in r5.stderr and "vs" in r5.stderr.split("_glesLightModel.ambient")[1].split("\n")[0],
           compiled5 in (None, 0)),
          (0, True, True, True, True))
    mgsrc = read_source("core/src/metal_gl.mm")
    check("...a name for each element of an array of them, which is the name glGetUniformLocation is asked by",
          ("_glesLightSource[0].position" in r5.stderr, "_glesLightSource[7].position" in r5.stderr,
           "if (want.substr(0, u.name.size()) != u.name) continue;" in mgsrc),
          (True, True, True))
    check("a struct member named for something of namespace metal is read as it was declared",
          (r3.returncode, "setup.ios32r_filter = false" in r3.stdout,
           "setup.filter" in r3.stdout, ".colour.zyxw" in r3.stdout, compiled3 in (None, 0)),
          (0, True, False, True, True))
    # A local hiding a sampler or a constant, read in its own initialiser as
    # the global, as GLSL scopes it:
    # `lowp vec4 decal = texture2D(decal, v_uv3);` redefines the sampler.
    with _tmp.TemporaryDirectory() as d:
        vs = Path(d) / "sh_vs.glsl"
        vs.write_text("attribute vec4 pos;\nvoid main() { gl_Position = pos; }\n")
        fs = Path(d) / "sh_fs.glsl"
        fs.write_text("precision mediump float;\nuniform sampler2D decal;\nconst float k = 0.5;\n"
                      "varying vec2 uv;\nvoid main() {\n  lowp vec4 decal = texture2D(decal, uv);\n"
                      "  float k = k * 2.0;\n  gl_FragColor = decal * k;\n}\n")
        r3 = subprocess.run([str(GLSLC), str(vs), str(fs)], capture_output=True, text=True)
        compiled3 = None
        if r3.returncode == 0 and metal.returncode == 0:
            compiled3 = subprocess.run(
                ["xcrun", "-sdk", "iphonesimulator", "metal", "-x", "metal", "-c", "-",
                 "-o", "/dev/null"], input=r3.stdout, capture_output=True, text=True).returncode
    check("a local hiding a sampler or a constant reads the global in its initialiser",
          (r3.returncode, "float4 ios32l_decal = decal.sample(decal_smp" in r3.stdout,
           "float ios32l_k = (k * 2.0);" in r3.stdout, compiled3 in (None, 0)),
          (0, True, True, True))
    # Scalar mod(), radians() and an array sized by a `const int` -- each
    # refused somewhere in the corpus: every scalar mod was an ambiguous call
    # in the prelude, Metal has no radians(), and GPUImage sizes its blur
    # varyings with `const lowp int GAUSSIAN_SAMPLES = 9;`.
    with _tmp.TemporaryDirectory() as d:
        vs = Path(d) / "m_vs.glsl"
        vs.write_text("attribute vec4 pos;\nconst lowp int N = 3;\nvarying vec2 c[N];\n"
                      "void main() { c[0] = pos.xy; c[1] = pos.yx; c[2] = pos.zw; gl_Position = pos; }\n")
        fs = Path(d) / "m_fs.glsl"
        fs.write_text("precision mediump float;\nconst int N = 3;\nvarying vec2 c[N];\n"
                      "void main() { float a = mod(c[0].x, 2.0); vec2 b = mod(c[1], 3.0);\n"
                      "  gl_FragColor = vec4(a, b.x, radians(c[2].x), degrees(c[2].y)); }\n")
        r4 = subprocess.run([str(GLSLC), str(vs), str(fs)], capture_output=True, text=True)
        compiled4 = None
        if r4.returncode == 0 and metal.returncode == 0:
            compiled4 = subprocess.run(
                ["xcrun", "-sdk", "iphonesimulator", "metal", "-x", "metal", "-c", "-",
                 "-o", "/dev/null"], input=r4.stdout, capture_output=True, text=True).returncode
    with _tmp.TemporaryDirectory() as d:
        vs = Path(d) / "pal_vs.glsl"
        vs.write_text("int JOINTS = 60;\nattribute vec4 pos;\nuniform vec4 pal[JOINTS * 3];\n"
                      "uniform vec4 extra[(2 + 1) * 2];\n"
                      "void main() { gl_Position = pos + pal[1] + extra[5]; }\n")
        fs = Path(d) / "pal_fs.glsl"
        fs.write_text("precision mediump float;\nvoid main() { gl_FragColor = vec4(1.0); }\n")
        r5 = subprocess.run([str(GLSLC), str(vs), str(fs)], capture_output=True, text=True)
    # cocos2d-x's skinning: `uniform vec4 u_matrixPalette[SKINNING_JOINT_COUNT * 3];`
    with _tmp.TemporaryDirectory() as d:
        vs = Path(d) / "nv_vs.glsl"
        vs.write_text("attribute vec4 pos;\nvarying vec4 v;\nvoid main() { v = pos; gl_Position = pos; }\n")
        fs = Path(d) / "nv_fs.glsl"
        fs.write_text("precision mediump float;\nvarying vec4 v;\n"
                      "void main() { vec2 a = vec2(v); vec3 b = vec3(v); vec2 c = vec2(1.0);\n"
                      "  ivec2 e = ivec2(v); gl_FragColor = vec4(a + c + vec2(e), b.z, 1.0); }\n")
        r6 = subprocess.run([str(GLSLC), str(vs), str(fs)], capture_output=True, text=True)
        compiled6 = None
        if r6.returncode == 0 and metal.returncode == 0:
            compiled6 = subprocess.run(
                ["xcrun", "-sdk", "iphonesimulator", "metal", "-x", "metal", "-c", "-",
                 "-o", "/dev/null"], input=r6.stdout, capture_output=True, text=True).returncode
    # A varying array indexed by a loop variable, which is how GPUImage's
    # Gaussian blur fills and reads `blurCoordinates[GAUSSIAN_SAMPLES]`.
    # Inside a stage it is an array; only the boundary spreads it.
    with _tmp.TemporaryDirectory() as d:
        vs = Path(d) / "dv_vs.glsl"
        vs.write_text("attribute vec4 pos;\nconst int N = 5;\nvarying vec2 bc[N];\n"
                      "void main() { for (int i = 0; i < N; i++) bc[i] = pos.xy * float(i);\n"
                      "  gl_Position = pos; }\n")
        fs = Path(d) / "dv_fs.glsl"
        fs.write_text("precision mediump float;\nconst int N = 5;\nvarying vec2 bc[N];\n"
                      "void main() { vec2 s = vec2(0.0);\n"
                      "  for (int i = 0; i < N; i++) s += bc[i];\n"
                      "  gl_FragColor = vec4(s, bc[4]); }\n")
        r7 = subprocess.run([str(GLSLC), str(vs), str(fs)], capture_output=True, text=True)
        compiled7 = None
        if r7.returncode == 0 and metal.returncode == 0:
            compiled7 = subprocess.run(
                ["xcrun", "-sdk", "iphonesimulator", "metal", "-x", "metal", "-c", "-",
                 "-o", "/dev/null"], input=r7.stdout, capture_output=True, text=True).returncode
    check("a varying array may be indexed by a loop variable",
          (r7.returncode, "_out.bc[i]" in r7.stdout, "_in.bc[i]" in r7.stdout,
           "_io.bc_4 = _out.bc[4]" in r7.stdout, compiled7 in (None, 0)),
          (0, True, True, True, True))
    # GLSL's vec2(aVec4) takes the first two; MSL refuses float2(float4).
    check("a one-argument vector constructor narrows, splats or copies",
          (r6.returncode, "ios32_vec2(_in.v)" in r6.stdout, compiled6 in (None, 0)), (0, True, True))
    check("an array size may be a little arithmetic over constants",
          (r5.returncode, "2880 bytes" in r5.stderr, "96 bytes" in r5.stderr), (0, True, True))
    check("scalar mod, radians and a const-int array size translate and compile",
          (r4.returncode, "ios32_radians(" in r4.stdout, "c_2" in r4.stdout, compiled4 in (None, 0)),
          (0, True, True, True))
    check("a file-scope name namespace metal also has is renamed",
          (r.returncode, "ios32r_bias" in r.stdout, compiled in (None, 0)), (0, True, True))
    # An attribute of the vertex stage and a uniform of the fragment stage
    # under one name, which the driver links as two things: a shader can have
    # `attribute vec4 color;` and `uniform lowp vec4 color;`.
    with _tmp.TemporaryDirectory() as d:
        vs = Path(d) / "same_vs.glsl"
        vs.write_text("attribute vec4 pos;\nattribute vec4 color;\nvarying float a;\n"
                      "void main() { a = color.w; gl_Position = pos; }\n")
        fs = Path(d) / "same_fs.glsl"
        fs.write_text("precision mediump float;\nvarying float a;\nuniform lowp vec4 color;\n"
                      "void main() { gl_FragColor = color * a; }\n")
        r = subprocess.run([str(GLSLC), str(vs), str(fs)], capture_output=True, text=True)
    check("a fragment uniform may share its name with a vertex attribute",
          (r.returncode, "_in.color.w" in r.stdout, "(_u.color * _in.a)" in r.stdout),
          (0, True, True))
    # A matrix varying, which MSL will not have in a vertex stage's return
    # struct. A guest can pass `varying lowp mat3 tangentSpace;` to every lit
    # shader; the stages now hand each other its columns.
    with _tmp.TemporaryDirectory() as d:
        vs = Path(d) / "mv_vs.glsl"
        vs.write_text("attribute vec4 pos;\nattribute vec3 n;\nvarying lowp mat3 ts;\n"
                      "void main() { ts = mat3(n, n.yzx, n.zxy); gl_Position = pos; }\n")
        fs = Path(d) / "mv_fs.glsl"
        fs.write_text("precision mediump float;\nvarying lowp mat3 ts;\n"
                      "void main() { gl_FragColor = vec4(ts * vec3(0.0, 0.0, 1.0), 1.0); }\n")
        r = subprocess.run([str(GLSLC), str(vs), str(fs)], capture_output=True, text=True)
        compiled = None
        if r.returncode == 0 and metal.returncode == 0:
            compiled = subprocess.run(
                ["xcrun", "-sdk", "iphonesimulator", "metal", "-x", "metal", "-c", "-",
                 "-o", "/dev/null"], input=r.stdout, capture_output=True, text=True).returncode
    check("a matrix varying crosses the stages as its columns",
          (r.returncode, "_io.ts_c2 = _out.ts[2];" in r.stdout,
           "_in.ts = float3x3(_io.ts_c0, _io.ts_c1, _io.ts_c2);" in r.stdout,
           compiled in (None, 0)), (0, True, True, True))
    mtl = read_source("core/src/metal_gl.mm")
    check("...and a program's log ends its lines as a driver's does",
          'return log.empty() || log.back() == \'\\n\' ? log : log + "\\n";' in mtl
          and "infoLogLines(it->second.log).size() + 1" in mtl, True)

    # Which uniforms the program reads, which is what makes one active. GL
    # enumerates only those; a guest that declares a uniform it never reads,
    # and looks every reported name up in its own table, dereferenced the
    # miss.
    with _tmp.TemporaryDirectory() as d:
        vs = Path(d) / "act_vs.glsl"
        vs.write_text("attribute vec4 pos;\nuniform vec2 UNREAD;\nuniform vec4 SCALE;\n"
                      "uniform vec4 TINT;\nvec4 tinted = TINT * 0.5;\n"
                      "void main() { gl_Position = pos * SCALE + tinted; }\n")
        fs = Path(d) / "act_fs.glsl"
        fs.write_text("precision mediump float;\nvoid main() { gl_FragColor = vec4(1.0); }\n")
        r = subprocess.run([str(GLSLC), str(vs), str(fs)], capture_output=True, text=True)
    lines = {l.split()[1]: l for l in r.stderr.splitlines() if l.strip().startswith("uniform ")}
    check("a uniform nothing reads is marked unread",
          [n for n in ("UNREAD", "SCALE", "TINT") if lines.get(n, "").endswith(" vs")],
          ["SCALE", "TINT"])

    # GL_EXT_shadow_samplers. A guest's floor compares against its shadow map
    # with shadow2DProjEXT, and refusing the sampler2DShadow type failed the
    # link and exited the app.
    with _tmp.TemporaryDirectory() as d:
        vs = Path(d) / "shadow_vs.glsl"
        vs.write_text("attribute vec4 position;\nuniform mat4 mvp;\nuniform mat4 light;\n"
                      "varying vec4 shadowCoord;\n"
                      "void main() { gl_Position = mvp * position;\n"
                      "  shadowCoord = light * position; }\n")
        fs = Path(d) / "shadow_fs.glsl"
        fs.write_text("#extension GL_EXT_shadow_samplers : require\n"
                      "uniform highp sampler2D tex;\nuniform highp sampler2DShadow shadowMap;\n"
                      "varying highp vec4 shadowCoord;\n"
                      "highp float lit(highp vec3 c) { return shadow2DEXT(shadowMap, c); }\n"
                      "void main() {\n"
                      "  highp float s = shadow2DProjEXT(shadowMap, shadowCoord);\n"
                      "  s *= lit(shadowCoord.xyz);\n"
                      "  gl_FragColor = texture2D(tex, shadowCoord.xy) * s; }\n")
        r = subprocess.run([str(GLSLC), str(vs), str(fs)], capture_output=True, text=True)
        compiled = None
        if r.returncode == 0 and metal.returncode == 0:
            compiled = subprocess.run(
                ["xcrun", "-sdk", "iphonesimulator", "metal", "-x", "metal", "-c", "-",
                 "-o", "/dev/null"],
                input=r.stdout, capture_output=True, text=True).returncode
    with _tmp.TemporaryDirectory() as d:
        vs = Path(d) / "prec_vs.glsl"
        vs.write_text("attribute vec4 position;\nvoid main() { gl_Position = position; }\n")
        fs = Path(d) / "prec_fs.glsl"
        fs.write_text("void main()\n{\n    gl_FragColor = mediump vec4(1);\n}\n")
        prec = subprocess.run([str(GLSLC), str(vs), str(fs)], capture_output=True, text=True)
    # GLSL's == and != compare the whole value and answer one bool; MSL's
    # answer a vector, which an `if` refuses. A colour key can be
    # `gl_FragColor.rgb == vec3(1.0, 0.0, 1.0)`.
    with _tmp.TemporaryDirectory() as d:
        vs = Path(d) / "eq_vs.glsl"
        vs.write_text("attribute vec4 p;\nvoid main() { gl_Position = p; }\n")
        fs = Path(d) / "eq_fs.glsl"
        fs.write_text("precision mediump float;\nvarying vec2 uv;\nuniform int mode;\n"
                      "void main() { gl_FragColor = vec4(uv, 0.0, 1.0);\n"
                      "  if (gl_FragColor.rgb == vec3(1.0, 0.0, 1.0)) discard;\n"
                      "  if (mode == 1 || uv.x != 0.5) gl_FragColor.a *= 0.5; }\n")
        eq = subprocess.run([str(GLSLC), str(vs), str(fs)], capture_output=True, text=True)
        eq_compiled = None
        if eq.returncode == 0 and metal.returncode == 0:
            eq_compiled = subprocess.run(
                ["xcrun", "-sdk", "iphonesimulator", "metal", "-x", "metal", "-c", "-",
                 "-o", "/dev/null"],
                input=eq.stdout, capture_output=True, text=True).returncode
    # A matrix made of one value: GLSL takes a scalar as the diagonal and a
    # matrix as its upper-left corner, and MSL takes neither form from a
    # matrix. A normal matrix can be mat3(modelView), a mat4.
    with _tmp.TemporaryDirectory() as d:
        vs = Path(d) / "mat_vs.glsl"
        vs.write_text("uniform mat4 mv;\nattribute vec3 n;\nvarying vec3 vn;\n"
                      "void main() { mat3 nm = mat3(mv);\n"
                      "  mat4 grown = mat4(nm) * mat4(1.0);\n"
                      "  mat2 small = mat2(mv) * mat2(vec4(1.0, 0.0, 0.0, 1.0));\n"
                      "  vn = nm * n + vec3(small[0], 0.0);\n"
                      "  gl_Position = grown * vec4(n, 1.0); }\n")
        fs = Path(d) / "mat_fs.glsl"
        fs.write_text("precision mediump float;\nvarying vec3 vn;\n"
                      "void main() { gl_FragColor = vec4(vn, 1.0); }\n")
        mat = subprocess.run([str(GLSLC), str(vs), str(fs)], capture_output=True, text=True)
        mat_compiled = None
        if mat.returncode == 0 and metal.returncode == 0:
            mat_compiled = subprocess.run(
                ["xcrun", "-sdk", "iphonesimulator", "metal", "-x", "metal", "-c", "-",
                 "-o", "/dev/null"],
                input=mat.stdout, capture_output=True, text=True).returncode
    check("a matrix of one matrix or one scalar is GLSL's, and Metal builds it",
          (mat.returncode, "ios32_mat3(_u.mv)" in mat.stdout,
           "ios32_mat4(1.0)" in mat.stdout, mat_compiled in (None, 0)),
          (0, True, True, True))
    check("vector == and != answer one bool, as GLSL's do",
          (eq.returncode, "ios32_eq(_fragColor.rgb, float3(1.0, 0.0, 1.0))" in eq.stdout,
           "(!ios32_eq(_in.uv.x, 0.5))" in eq.stdout, eq_compiled in (None, 0)),
          (0, True, True, True))
    # A variable may share a built-in's name. GLSL starts its scope after the
    # initialiser and C++ before it, so `float distance = distance(a, b);`
    # called the variable. The variable is renamed, the call is not, and the
    # guest still sees its uniforms by their own names.
    with _tmp.TemporaryDirectory() as d:
        vs = Path(d) / "bi_vs.glsl"
        vs.write_text("attribute vec4 p;\nvoid main() { gl_Position = p; }\n")
        fs = Path(d) / "bi_fs.glsl"
        fs.write_text("precision mediump float;\nvarying vec2 uv;\nuniform float step;\n"
                      "void main() { vec2 center = vec2(0.5);\n"
                      "  float distance = distance(uv, center);\n"
                      "  gl_FragColor = vec4(distance + step); }\n")
        bi = subprocess.run([str(GLSLC), str(vs), str(fs)], capture_output=True, text=True)
    check("a variable named like a built-in is renamed and the built-in still called",
          (bi.returncode, "float ios32r_distance = distance(_in.uv, center);" in bi.stdout,
           any(l.split()[:2] == ["uniform", "step"] for l in bi.stderr.splitlines())),
          (0, True, True))
    # A shader out of a guest, which PowerVR's compiler took.
    check("a precision qualifier in front of a constructor is passed over",
          (prec.returncode, "_fragColor = float4(1);" in prec.stdout), (0, True))
    check("a shadow sampler is a depth2d read through a comparison",
          (r.returncode, "depth2d<float> shadowMap" in r.stdout,
           "ios32_shadow_proj(shadowMap, " in r.stdout,
           "ios32_shadow(shadowMap, " in r.stdout, compiled in (None, 0)),
          (0, True, True, True, True))
    # Structs as HLSL2GLSL writes them: a guest passes its vertex inputs and
    # outputs between helpers in VS_IN and VS_OUT, and the fragment stage may
    # declare a struct of the same name with other members.
    with _tmp.TemporaryDirectory() as d:
        vs = Path(d) / "struct_vs.glsl"
        vs.write_text("struct VS_OUT {\n    vec4 Pos;\n    vec2 UV;\n};\n"
                      "struct VS_IN { vec3 Pos; vec2 UV; };\n"
                      "uniform mat4 m;\n"
                      "VS_OUT vs_main(in VS_IN In);\n"
                      "VS_OUT vs_main(in VS_IN In) { VS_OUT Out;\n"
                      "  Out.Pos = vec4(In.Pos, 1.0) * m; Out.UV = In.UV; return Out; }\n"
                      "attribute vec3 p;\nattribute vec2 t;\nvarying vec2 uv;\n"
                      "void main() { VS_IN i; i.Pos = p; i.UV = t;\n"
                      "  VS_OUT o = vs_main(i); VS_OUT z = VS_OUT(vec4(0.0), vec2(1.0));\n"
                      "  gl_Position = o.Pos + z.Pos; uv = o.UV; }\n")
        fs = Path(d) / "struct_fs.glsl"
        fs.write_text("precision mediump float;\nstruct VS_OUT { vec2 UV; };\n"
                      "uniform sampler2D tex;\nvarying vec2 uv;\n"
                      "void main() { VS_OUT o; o.UV = uv; gl_FragColor = texture2D(tex, o.UV); }\n")
        r = subprocess.run([str(GLSLC), str(vs), str(fs)], capture_output=True, text=True)
        compiled = None
        if r.returncode == 0 and metal.returncode == 0:
            compiled = subprocess.run(
                ["xcrun", "-sdk", "iphonesimulator", "metal", "-x", "metal", "-c", "-",
                 "-o", "/dev/null"],
                input=r.stdout, capture_output=True, text=True).returncode
    check("structs translate, each stage's spelled for it, and Metal compiles them",
          (r.returncode, "struct ios32_vs_VS_OUT {" in r.stdout,
           "struct ios32_fs_VS_OUT {" in r.stdout,
           "ios32_vs_VS_OUT{float4(0.0), float2(1.0)}" in r.stdout,
           compiled in (0, None)),
          (0, True, True, True, True))
    with _tmp.TemporaryDirectory() as d:
        vs = Path(d) / "sv_vs.glsl"
        vs.write_text("struct L { vec4 c; };\nvarying L light;\nattribute vec4 p;\n"
                      "void main() { light.c = p; gl_Position = p; }\n")
        fs = Path(d) / "sv_fs.glsl"
        fs.write_text("precision mediump float;\nstruct L { vec4 c; };\nvarying L light;\n"
                      "void main() { gl_FragColor = light.c; }\n")
        r = subprocess.run([str(GLSLC), str(vs), str(fs)], capture_output=True, text=True)
        vs2 = Path(d) / "sw_vs.glsl"
        vs2.write_text("struct L { vec4 c; };\nuniform L light;\nattribute vec4 p;\n"
                       "vec4 f(L x) { return x.c; }\nvoid main() { gl_Position = p * f(light); }\n")
        fs2 = Path(d) / "sw_fs.glsl"
        fs2.write_text("void main() { gl_FragColor = vec4(1.0); }\n")
        r2w = subprocess.run([str(GLSLC), str(vs2), str(fs2)],
                             capture_output=True, text=True)
    # A uniform's members are spread into uniforms of their own (see the
    # struct uniform check below), and one read whole is made again of them; a
    # varying of a struct type is refused by name.
    check("...a varying of a struct type is refused by name, and a struct uniform used whole is made of its members",
          (r.returncode != 0, "a uniform, attribute or varying of a struct type" in r.stderr + r.stdout,
           "vsf_f(ios32_vs_L{_u.light__c})" in r2w.stdout),
          (True, True, True))
    hdr = read_source("core/include/ios32/glsl_msl.h")
    gl = read_source("core/src/metal_gl.mm")
    bind = gl[gl.index("        bool empty = !t || !t->tex"):]
    bind = bind[:bind.index("if (empty)")]
    check("a shadow sampler is bound a depth texture or the depth stand-in",
          ("bool is_shadow" in hdr, "(u.is_shadow && !t->depth);" in bind,
           "incompleteDepthTexture()" in bind),
          (True, True, True))
    tex = gl[gl.index("void ios32_glTexImage2D(GLenum target,"):]
    tex = tex[:tex.index("\n}\n")]
    target = gl[gl.index("void resolveTarget() {"):]
    target = target[:target.index("\n}\n")]
    check("a depth texture is made by glTexImage2D and draws as a framebuffer's only attachment",
          ("format == GL_DEPTH_COMPONENT" in tex and "makeDepthTexture(width, height)" in tex,
           "depth_only" in target and "f.implicit_color" in target),
          (True, True))
    # A colour attachment no pass can be opened against is an incomplete
    # framebuffer, not an error at the attach: Ogre probes its render formats by
    # attaching one of each and asking glCheckFramebufferStatus, and its
    # renderer died of the INVALID_OPERATION it used to get.
    attach = gl[gl.index("void ios32_glFramebufferTexture2D("):]
    attach = attach[:attach.index("\n}\n")]
    status = gl[gl.index("GLenum ios32_glCheckFramebufferStatus("):]
    status = status[:status.index("\n}\n")]
    check("an unrenderable colour texture makes the framebuffer incomplete, with no error",
          ("setError(GL_INVALID_OPERATION)" in attach, "f.color_unrenderable = true;" in attach,
           "if (it->second.color_unrenderable) return GL_FRAMEBUFFER_INCOMPLETE_ATTACHMENT;"
           in status),
          (False, True, True))
    gl = read_source("core/src/metal_gl.mm")
    loc = gl[gl.index("GLint ios32_glGetUniformLocation("):]
    loc = loc[:loc.index("\n}\n")]
    check("...and the GL side reports and locates only the ones that are read",
          ["static bool uniformIsActive" in gl,
           "activeUniform(it->second.t, index)" in gl,
           "if (element >= u.listed) return -1;" in loc,
           "case GL_ACTIVE_UNIFORM_MAX_LENGTH:" in gl],
          [True, True, True, True])


# The few names of MSL the prelude's matrix helpers use, as host C++: a vector
# that is built from its components and indexed, and a matrix that is built
# from its columns. `thread` is an address space and `constexpr` is not needed
# to run them.
_MATRIX_SHIM = r"""
#include <cstdio>
#define thread
#define constexpr
template <typename T, int N> struct vec {
    T v[N];
    template <typename... U> vec(U... u) : v{T(u)...} {}
    T operator[](int i) const { return v[i]; }
};
typedef vec<float, 2> float2;
typedef vec<float, 3> float3;
typedef vec<float, 4> float4;
typedef vec<int, 2> int2;
template <int N> struct matrix {
    vec<float, N> col[N];
    template <typename... C> matrix(C... c) : col{c...} {}
    void say(const char* name) const {
        printf("%s", name);
        for (int c = 0; c < N; ++c) for (int r = 0; r < N; ++r) printf(" %g", col[c][r]);
        printf("\n");
    }
};
typedef matrix<2> float2x2;
typedef matrix<3> float3x3;
typedef matrix<4> float4x4;
"""

_MATRIX_MAIN = r"""
int main() {
    const float4 a(1, 2, 3, 4), b(5, 6, 7, 8);
    const float3 n(21, 22, 23);
    const float2 t(31, 32);
    ios32_mat4n(a, b, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0).say("two columns and eight");
    ios32_mat4n(9.0, n, a, b, t, 41, 42).say("across the columns");
    ios32_mat3n(n, 9.0, a, 1.0).say("a vector over two columns");
    ios32_mat3n(n, float3(1, 2, 3), float3(4, 5, 6)).say("three columns");
    ios32_mat2n(9.0, t, -9.0).say("a vector in the middle");
    ios32_mat2n(int2(1, 2), true, 4).say("integers and a bool");
    return 0;
}
"""


@tier("mac")
def check_a_matrix_of_vectors_and_scalars_is_filled_in_order() -> None:
    """A matrix constructor given vectors and scalars together is GLSL's matrix.

    GLSL builds a matrix from the components of its arguments in the order
    they come, column by column: mat4(a, b, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0,
    1.0) with two vec4s is two columns and then eight numbers. MSL takes the
    columns or every element and nothing between, and the constructor was
    written out as it came -- "no matching constructor for initialization of
    'metal::float4x4'" -- so every program with such a shader failed to link.

    Two or more arguments now go to ios32_matNn in the prelude, which lays the
    components end to end and cuts the columns from that. tests/shaders/09_vs
    has such constructors for all three sizes, and check_shaders hands its
    translation to Metal. Nothing here runs MSL, so what the helpers answer is
    read by compiling their text, as the prelude has it, for the host against
    stand-ins for MSL's vector and matrix, and comparing with the components
    in order.
    """
    print("\na matrix of vectors and scalars is filled in order")
    emit = rust_glsl("emit.rs")
    call = emit[emit.index("    fn call(&mut self, func: &[u8], args: &[Expr]) -> R<Vec<u8>> {"):]
    call = call[:call.index("\n    }\n")]
    one_arg = call.index('        if let (Some(Type::Mat(_)), [only]) = (&ty, args) {\n'
                         '            return Ok(cat!("ios32_", func, "(", self.expr(only)?, ")"));')
    check("one argument to a matrix goes to its helper, as it did, and after that two or more to the helper "
          "of its size",
          ('let ty = Type::builtin(func);' in call,
           one_arg < call.index("        if let Some(Type::Mat(_)) = ty\n            && args.len() >= 2\n"
                                "            && !args.iter().all(literal)\n"),
           'let literal = |k: &Expr| k.number().is_some();' in call,
           'return Ok(cat!("ios32_", func, "n(", self.arguments(args)?, ")"));' in call),
          (True, True, True, True))
    if GLSLC.exists():
        with tempfile.TemporaryDirectory() as d:
            vs = Path(d) / "m_vs.glsl"
            vs.write_text("attribute vec4 p;\nuniform vec4 a;\nuniform vec4 b;\nuniform mat4 mv;\n"
                          "void main() {\n"
                          "  mat4 rot = mat4(a, b, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0);\n"
                          "  mat3 three = mat3(a.xyz, 0.0, b, 1.0);\n"
                          "  mat2 two = mat2(a.x, b.yz, 1.0);\n"
                          "  mat2 unit = mat2(1.0, 0.0, 0.0, 1.0);\n"
                          "  mat3 one = mat3(mv);\n"
                          "  gl_Position = rot * p + vec4(three[0] + one[0], (two * unit)[0].x); }\n")
            fs = Path(d) / "m_fs.glsl"
            fs.write_text("precision mediump float;\n"
                          "void main() { gl_FragColor = vec4(1.0); }\n")
            r = subprocess.run([str(GLSLC), str(vs), str(fs)], capture_output=True, text=True)
        check("the translation calls them, a matrix of literals and of one value as before",
              (r.returncode,
               "ios32_mat4n(_u.a, _u.b, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0)" in r.stdout,
               "ios32_mat3n(_u.a.xyz, 0.0, _u.b, 1.0)" in r.stdout,
               "ios32_mat2n(_u.a.x, _u.b.yz, 1.0)" in r.stdout,
               "float2x2(1.0, 0.0, 0.0, 1.0)" in r.stdout,
               "ios32_mat3(_u.mv)" in r.stdout),
              (0, True, True, True, True, True))

    # The helpers' text as the translator's prelude has it, which is the
    # crate's raw string.
    src = rust_glsl("prelude.rs")
    put = src[src.index("template <typename T> constexpr inline void ios32_put("):]
    put = put[:put.index("template <typename A, typename B> constexpr inline float2 ios32_vec2(")]
    helpers = src[src.index("template <typename... A> constexpr inline float2x2 ios32_mat2n("):]
    helpers = helpers[:helpers.index("template <typename T> inline auto ios32_lessThan(")]
    with tempfile.TemporaryDirectory() as d:
        program = Path(d) / "matrix.cpp"
        program.write_text(_MATRIX_SHIM + put + helpers + _MATRIX_MAIN)
        exe = Path(d) / "matrix"
        built = subprocess.run(["xcrun", "clang++", "-std=c++17", "-o", str(exe), str(program)],
                               capture_output=True, text=True)
        if built.returncode != 0:
            check("the prelude's helpers build for the host", built.stderr.strip(), "")
            return
        out = subprocess.run([str(exe)], capture_output=True, text=True).stdout
    got = {name: [float(x) for x in rest.split()]
           for name, rest in re.findall(r"^(\D+?) (-?\d.*)$", out, re.M)}
    # Each matrix column by column, which is the order GLSL fills it in: the
    # arguments' components end to end.
    want = {
        "two columns and eight": [1, 2, 3, 4, 5, 6, 7, 8, 0, 0, 1, 0, 0, 0, 0, 1],
        "across the columns": [9, 21, 22, 23, 1, 2, 3, 4, 5, 6, 7, 8, 31, 32, 41, 42],
        "a vector over two columns": [21, 22, 23, 9, 1, 2, 3, 4, 1],
        "three columns": [21, 22, 23, 1, 2, 3, 4, 5, 6],
        "a vector in the middle": [9, 31, 32, -9],
        "integers and a bool": [1, 2, 1, 4],
    }
    check("the components fill the columns in the order they come", got, want)


DEPTH_VIEW_CHECK = ROOT / "build/depth_view_check"
RESOLVE_COPY_CHECK = ROOT / "build/resolve_copy_check"


@tier("anywhere")
def check_the_list_names_discard_framebuffer() -> None:
    """GL_EXTENSIONS names GL_EXT_discard_framebuffer, and the call is checked as the extension says.

    An SGX listed it from iOS 4 on. PowerVR's SDK asserts that the name
    is there when it fills its table of extension entry points; an engine on
    it gave up setting its renderer up at the assertion and later read a
    viewport that had never been made. The call is a hint, so keeping the
    attachments it names is an implementation of it -- but a list that names
    an extension owes the errors the extension specifies too.
    """
    print("\nthe list names discard_framebuffer")
    src = read_source("core/src/metal_gl.mm")
    lists = _metal_extension_lists()
    check("both lists name it, as the device's did, unless the switch leaves it out",
          ("GL_EXT_discard_framebuffer" in lists["es1"], "GL_EXT_discard_framebuffer" in lists["es2"],
           'if (!strcmp(name, "GL_EXT_discard_framebuffer")) return names_discard;' in src),
          (True, True, True))
    before = src[:src.index("s.extensions_string =")]
    check("...unless IOS32_DISCARD_EXT=0 leaves it out",
          ('const char* discard_ext = getenv("IOS32_DISCARD_EXT");' in before,
           "const bool names_discard = !(discard_ext && discard_ext[0] == '0' && !discard_ext[1]);"
           in before),
          (True, True))
    # The GL arm's ES 1.1 list is made from its driver's and takes nothing out
    # but the depth texture.
    fn = src[src.index("const GLubyte* ios32_glGetString(GLenum name) {"):]
    fn = fn[:fn.index("\n}\n")]
    branch = fn[fn.index("if (es1 && name == GL_EXTENSIONS) {"):
                fn.index("FORWARD_IF_GL_R(glGetString(name));")]
    check("...and the GL arm's ES 1.1 list, made from its driver's, erases only the depth texture",
          (branch.count("want.erase("), "discard" in branch), (1, False))
    fn = src[src.index("void ios32_glDiscardFramebufferEXT(GLenum target, GLsizei count, "
                       "const GLenum* attachments) {"):]
    fn = fn[:fn.index("\n}\n")]
    target = fn.find("if (target != GL_FRAMEBUFFER && target != GL_READ_FRAMEBUFFER &&\n"
                     "        target != GL_DRAW_FRAMEBUFFER) {\n"
                     "        setError(GL_INVALID_ENUM);")
    check("the call refuses a target that is no framebuffer binding, and a negative count",
          (target >= 0,
           "if (count < 0) { setError(GL_INVALID_VALUE); return; }" in fn),
          (True, True))
    names = fn[fn.index("switch (attachments[i]) {"):]
    taken, refused = names[:names.index("break;")], names[names.index("break;"):]
    check("...takes both spellings of an attachment, and refuses anything else",
          ([n in taken for n in ("case GL_COLOR_ATTACHMENT0:", "case GL_DEPTH_ATTACHMENT:",
                                 "case GL_STENCIL_ATTACHMENT:", "case 0x1800:", "case 0x1801:",
                                 "case 0x1802:")],
           "default:\n                setError(GL_INVALID_ENUM);" in refused),
          ([True] * 6, True))
    check("...and sets no error for what it takes, where Metal draws",
          (fn.count("setError("), "FORWARD_IF_GL((void)0);" in fn), (3, True))
    gl = read_source("core/src/bridge/gles_bridge.mm")
    arm = gl[gl.index('if (sym == "_glDiscardFramebufferEXT") {'):]
    arm = arm[:arm.index("return true;")]
    check("the bridge reads the guest's list and makes the call",
          ("memory.read<uint32_t>(list + 4 * static_cast<uint32_t>(i))" in arm,
           "ios32_glDiscardFramebufferEXT(target, " in arm),
          (True, True))
    check("...declared where the bridge sees it",
          "void ios32_glDiscardFramebufferEXT(GLenum target, GLsizei count, "
          "const GLenum* attachments);" in read_source("core/include/ios32/gl_dispatch.h"), True)
    check("...and the switch is written down",
          "`IOS32_DISCARD_EXT=0`" in read_source("docs/debugging.md"), True)


@tier("anywhere")
def check_the_list_names_framebuffer_multisample() -> None:
    """GL_EXTENSIONS names GL_APPLE_framebuffer_multisample, whose calls are answered.

    Every device listed it from iOS 4 on, for an ES 1.1 context and an ES 2.0
    one. Both of its entry points were answered here -- storage of one sample
    in the drawable's format, and a resolve that copies, by a blit into the
    drawable's framebuffer and by a draw into a texture's
    (check_a_resolve_into_a_texture_is_drawn; the name waited for that one)
    -- but the list did not name it. An engine that makes its multisampled
    framebuffer whenever anti-aliasing is asked for, draws every frame into
    it, and resolves it into the drawable's only where the list names the
    extension presented a drawable nothing had been copied into: thousands of
    frames and draws of black.

    The name is in the list both contexts are answered from, and what it
    promises is there: the two calls, and GL_MAX_SAMPLES_APPLE as 1.
    IOS32_MULTISAMPLE_EXT=0 leaves the name out. Metal's drawable cannot be
    made in m32run, so the source is read; the resolve's own copy is
    check_a_multisample_resolve_copies.
    """
    print("\nthe list names framebuffer_multisample")
    src = read_source("core/src/metal_gl.mm")
    lists = _metal_extension_lists()
    # Before: the name was nowhere in the list.
    check("both lists name it, as the device's did, unless the switch leaves it out",
          ("GL_APPLE_framebuffer_multisample" in lists["es1"],
           "GL_APPLE_framebuffer_multisample" in lists["es2"],
           'if (!strcmp(name, "GL_APPLE_framebuffer_multisample")) return names_multisample;' in src),
          (True, True, True))
    before = src[:src.index("s.extensions_string =")]
    check("...unless IOS32_MULTISAMPLE_EXT=0 leaves it out",
          ('const char* multisample_ext = getenv("IOS32_MULTISAMPLE_EXT");' in before,
           "!(multisample_ext && multisample_ext[0] == '0' && !multisample_ext[1]);" in before),
          (True, True))
    # An ES 1.1 context names it too, as the device's did: the engine above
    # is an ES 1.1 one. The GL arm's ES 1.1 list is its driver's, which takes
    # out the depth texture alone.
    fn = src[src.index("const GLubyte* ios32_glGetString(GLenum name) {"):]
    fn = fn[:fn.index("\n}\n")]
    branch = fn[fn.index("if (es1 && name == GL_EXTENSIONS) {"):
                fn.index("FORWARD_IF_GL_R(glGetString(name));")]
    check("...and the GL arm's ES 1.1 list, made from its driver's, erases only the depth texture",
          ("const char* base = (const char*)glGetString(GL_EXTENSIONS);" in branch,
           branch.count("want.erase("), "multisample" in branch), (True, 1, False))
    store = src[src.index("void ios32_glRenderbufferStorageMultisampleAPPLE(GLenum target, "
                          "GLsizei samples,"):]
    store = store[:store.index("\n}\n")]
    resolve = src[src.index("void ios32_glResolveMultisampleFramebufferAPPLE(void) {"):]
    resolve = resolve[:resolve.index("\n}\n")]
    check("what the name promises is answered: storage like the drawable's, and a resolve "
          "that copies, into a texture as into the drawable",
          ("g_storage_like_drawable = true;" in store,
           "ios32_glRenderbufferStorage(target, internalformat, width, height);" in store,
           "blitTexture(src, dst);" in resolve,
           "copyByDraw(src, dst, src_top_down != dst_top_down)" in resolve,
           "differ in size or format" in resolve),
          (True, True, True, True, False))
    gl = read_source("core/src/bridge/gles_bridge.mm")
    check("...both reached from the guest's imports",
          ('if (sym == "_glRenderbufferStorageMultisampleAPPLE") {' in gl,
           'if (sym == "_glResolveMultisampleFramebufferAPPLE") {' in gl), (True, True))
    # GL_MAX_SAMPLES_APPLE is 0x8D57, the number ES 3.0 calls GL_MAX_SAMPLES.
    limits = src[src.index("case GL_MAX_DRAW_BUFFERS:\n        case GL_MAX_COLOR_ATTACHMENTS:"):]
    limits = limits[:limits.index("break;")]
    check("...and the most samples there are is said as one, not left at nothing",
          "case GL_MAX_SAMPLES: *params = 1;" in limits, True)
    check("...and the switch is written down",
          "`IOS32_MULTISAMPLE_EXT=0`" in read_source("docs/debugging.md"), True)


@tier("anywhere")
def check_a_depth_texture_is_named_and_read_by_a_plain_sampler() -> None:
    """GL_OES_depth_texture is in the ES 2.0 list, and a sampler2D reads one as a luminance.

    An engine makes the depth texture of its post effects only when the list
    names the extension. Without the name its texture was null, the render
    target over it was never made, and a later frame read through it. Naming
    it promises both halves: a DEPTH_COMPONENT texture a framebuffer takes as
    its depth, which was there, and a texture2D of it through an ordinary
    sampler2D, which was bound as opaque black. A depth of field reads its
    scene's depth exactly that way.
    """
    print("\na depth texture is named, and a plain sampler reads it")
    src = read_source("core/src/metal_gl.mm")
    lists = _metal_extension_lists()
    check("the ES 2.0 list names GL_OES_depth_texture, first, as the device's did",
          lists["es2"][:1], ["GL_OES_depth_texture"])
    fn = src[src.index("const GLubyte* ios32_glGetString(GLenum name) {"):]
    fn = fn[:fn.index("\n}\n")]
    branch = fn[fn.index("if (es1 && name == GL_EXTENSIONS) {"):
                fn.index("FORWARD_IF_GL_R(glGetString(name));")]
    erase = branch.find("want.erase(at, sizeof kDepthTexture - 1);")
    check("...and an ES 1.1 context's list leaves it out: the device's on Metal, and the GL arm's before "
          "its own names go on",
          ("GL_OES_depth_texture" in lists["es1"],
           'static const char kDepthTexture[] = "GL_OES_depth_texture ";' in branch,
           "(at = want.find(kDepthTexture)) != std::string::npos" in branch,
           0 <= erase < branch.index('want += "GL_OES_matrix_palette ";')),
          (False, True, True, True))

    # The bind. A depth texture under a shadow sampler is itself; under a
    # plain one it is its luminance view; a colour texture under a shadow
    # sampler is still the depth stand-in.
    i = src.index("for (const SamplerSlot& bound : p.sampler_slots) {")
    loop = src[i:src.index("if (dump_this_flat) dumping = true;", i)]
    check("a depth texture is not empty under a plain sampler, and a colour one is under a shadow",
          ("t->cube != u.is_cube || (u.is_shadow && !t->depth);" in loop,
           "t->depth != u.is_shadow" in src),
          (True, False))
    check("...it is bound as its luminance view, at both stages, and the cache keys on what was bound",
          ("const bool depth_as_colour = tex.depth && !u.is_shadow;" in loop,
           "id<MTLTexture> image = depth_as_colour ? depthAsLuminance(tex) : tex.tex;" in loop,
           "[s.enc setFragmentTexture:image atIndex:bound.slot];" in loop,
           "[s.enc setVertexTexture:image atIndex:bound.slot];" in loop,
           "ec.ftex[slot] = image;" in loop, "ec.vtex[slot] = image;" in loop,
           loop.count("tex.tex")),
          (True, True, True, True, True, True, 1))
    i = src.index("id<MTLTexture> depthAsLuminance(Tex& t) {")
    view = src[i:src.index("\n}\n", i)]
    check("the view is of the depth texture, red in every colour and one in alpha",
          ("newTextureViewWithPixelFormat:t.tex.pixelFormat" in view,
           "MTLTextureSwizzleRed, MTLTextureSwizzleRed," in view,
           "MTLTextureSwizzleRed, MTLTextureSwizzleOne)" in view),
          (True, True, True))
    check("...kept while the texture under it is the same one, and the texture itself without a swizzle",
          ("if (!t.tex || !S().swizzle) return t.tex;" in view,
           "if (t.depth_view && t.depth_view_of == t.tex) return t.depth_view;" in view,
           "t.depth_view_of = t.tex;" in view),
          (True, True, True))
    # The view holds its texture, so everything that lets the texture go lets
    # the view go first: the two re-specifications in glTexImage2D, a
    # compressed image, a pixel buffer, the delete and both resets.
    check("...and let go wherever the texture is: seven places",
          src.count("dropDepthView(") - 1 - view.count("dropDepthView("), 7)
    i = src.index("id<MTLSamplerState> samplerFor(Tex& t) {")
    smp = src[i:src.index("\n}\n", i)]
    check("a depth texture is filtered only where the device filters 32-bit floats",
          ("if (t.depth && !floatDepthFilters()) {" in smp,
           "supports32BitFloatFiltering" in src),
          (True, True))
    diff = read_source("core/src/gl_diff.mm")
    i = diff.index('cs.push_back({"depth-texture-sampled",')
    case = diff[i:diff.index("}});", i)]
    check("gl_diff draws into a depth texture and reads it through a plain sampler, on both arms",
          ("GL_DEPTH_COMPONENT, GL_UNSIGNED_SHORT, nullptr);" in case,
           "glFramebufferTexture2D(GL_FRAMEBUFFER, GL_DEPTH_ATTACHMENT, GL_TEXTURE_2D," in case,
           "glBindTexture(GL_TEXTURE_2D, depth);" in case,
           "buildProgram(kVs, kFsTexture, &log)" in case),
          (True, True, True, True))


@tier("mac")
def check_a_depth_view_reads_as_a_luminance_on_the_gpu() -> None:
    """The view a plain sampler is handed, drawn and read back on this machine's GPU.

    m32run has no Metal device, so tools/depth_view_check.mm makes the same
    three things metal_gl.mm does -- the depth texture, the swizzled view of
    it, a texture2d<float> slot -- writes depth 0.25 and 0.75 into the texture
    and reads it both ways. Through the view the depth is in red, green and
    blue with one in alpha; the texture itself still compares as a depth2d,
    which is how a shadow sampler goes on reading it.
    """
    print("\na depth texture's view reads as a luminance, on the GPU")
    if not DEPTH_VIEW_CHECK.exists():
        check("depth_view_check is built", False, True)
        return
    r = subprocess.run([str(DEPTH_VIEW_CHECK)], capture_output=True, text=True)
    if r.returncode == 2:
        print(f"  skipped: {r.stdout.strip()}")
        return
    check("the draw and the two reads ran", (r.returncode, r.stderr.strip()), (0, ""))
    got = dict(line.split(": ") for line in r.stdout.splitlines() if ": " in line)

    def texel(name: str):
        return tuple(int(v) for v in got.get(name, "").split())

    check("a plain sampler reads depth 0.25 as (64, 64, 64, 255)",
          texel("a plain sampler, depth 0.25"), (64, 64, 64, 255))
    check("...and depth 0.75 as (191, 191, 191, 255)",
          texel("a plain sampler, depth 0.75"), (191, 191, 191, 255))
    check("a shadow sampler still compares against the texture itself: 0.5 is behind 0.25",
          texel("a shadow sampler at 0.5, depth 0.25"), (0, 0, 0, 255))
    check("...and in front of 0.75",
          texel("a shadow sampler at 0.5, depth 0.75"), (255, 0, 0, 255))


PVRTC_CHECK = ROOT / "build/pvrtc_check"


@tier("anywhere")
def check_a_pvrtc_texture_metal_cannot_make_is_decoded() -> None:
    """A PVRTC texture that is not square is decoded on this side and uploaded as RGBA8.

    Metal makes PVRTC only square and a power of two on a side, and asked for
    another shape it does not answer nil: its validation stops the process
    inside -newTextureWithDescriptor:. The iPhone OS driver took any power of
    two each way, and a guest's 64x16 strip was first the end of the launcher
    and then, refused with GL_INVALID_VALUE, a picture that was missing. It
    goes through ios32::decodePvrtc now, and so does every smaller level of
    it, which arrives in a call of its own after the texture is RGBA8. What
    the decoder cannot take is still refused before a descriptor is made.

    The decoder itself is Rust (rust/crates/ios32-pvrtc), and the header the
    upload includes is still all the upload needs: inline, it makes the checks
    before it allocates, and calls the library's two functions. The C++ the
    decoder was written from stood in the same header while the move lasted
    and is deleted: nothing there reads a block, and nothing chooses.
    """
    print("\na PVRTC texture Metal cannot make is decoded here")
    src = read_source("core/src/metal_gl.mm")
    i = src.index("void ios32_glCompressedTexImage2D(GLenum target, GLint level,")
    body = src[i:src.index("\n}\n", i)]
    guard = body.index("if (level == 0 ? (width != height || !pow2) : t->pvrtc_decoded != 0) {")
    made = body.index("texture2DDescriptorWithPixelFormat:fmt")
    arm = body[guard:body.index("\n    }\n", guard)]
    check("the shape is checked before a descriptor is asked for, and the arm never reaches one",
          (guard < made, "(width & (width - 1)) == 0" in body and "(height & (height - 1)) == 0" in body,
           arm.rstrip().endswith("return;")),
          (True, True, True))
    check("...it is decoded and handed to glTexImage2D as RGBA8, and the log says so",
          ("ios32::decodePvrtc(internalformat, width, height," in arm,
           "ios32_glTexImage2D(target, level, GL_RGBA, width, height, border, GL_RGBA," in arm,
           "decoded to RGBA8 on this side" in arm),
          (True, True, True))
    refuse = arm[:arm.index("setError(GL_INVALID_VALUE);")]
    check("...and what the decoder cannot take is refused as GL refuses a size",
          ("if (cube || (level > 0 && internalformat != t->pvrtc_decoded) ||" in refuse,
           "!ios32::decodePvrtc(" in refuse, arm.count("setError(GL_INVALID_VALUE);")),
          (True, True, 1))
    # A side that is not a power of two is refused before either, as the
    # iPhone 5 refused a 12x12 level: GL_INVALID_OPERATION (devprobe's
    # fw.gles.errors, compressed.pvrtc4.12x12).
    npot = body.find("    if (!pow2) {\n        setError(GL_INVALID_OPERATION);\n        return;\n    }")
    check("...a side that is not a power of two before it, GL_INVALID_OPERATION",
          -1 < npot < guard, True)
    # A later level: the flag is what sends it the same way, set by level zero
    # here and taken down wherever the texture is made again as something else.
    tex = src[src.index("struct Tex {"):]
    tex = tex[:tex.index("\n};\n")]
    teximage = src[src.index("void ios32_glTexImage2D(GLenum target, GLint level, GLint internalformat,"):]
    teximage = teximage[:teximage.index("\n}\n")]
    check("a later level of a decoded texture is decoded too, and only of one that still is",
          ("GLenum pvrtc_decoded = 0;" in tex,
           "if (level == 0) {\n            t->pvrtc_decoded = internalformat;" in arm,
           "(level > 0 && internalformat != t->pvrtc_decoded)" in refuse,
           "t->pvrtc_decoded = 0;" in body[guard + len(arm):made],
           "t->pvrtc_decoded = 0;" in teximage),
          (True, True, True, True, True))
    # Header-only, so that the launcher's build, which lists its sources one
    # by one, reaches it through metal_gl.mm's include and needs no new file
    # for the decoder: what the header adds to the build is the Rust library.
    includes = r"#(?:include|import) [<\"]([^>\"]+)"
    decoder = (ROOT / "core/include/ios32/pvrtc_decode.h").read_text()
    check("the decoder has no framework behind it, and what the upload calls is inline in its header",
          (re.findall(includes, decoder),
           re.findall(includes, (ROOT / "core/include/ios32/rust/pvrtc.h").read_text()),
           '#include "ios32/pvrtc_decode.h"' in src),
          (["cstddef", "cstdint", "vector", "ios32/rust/pvrtc.h"],
           ["stdbool.h", "stddef.h", "stdint.h"], True))
    # The two functions the upload calls and nothing else: the checks, the
    # room, and Rust. The header's code has no loop in it -- a decoder cannot
    # be written without one.
    door = decoder[decoder.index("// The definitions, inline:"):]
    code = re.sub(r"//[^\n]*", "", decoder)
    check("there is no C++ decoder in the header: no loop, and the header stays short",
          (re.findall(r"\b(?:for|while|do)\b", code), len(decoder.splitlines()) < 90),
          ([], True))
    refusals = door.index("!pvrtc_detail::pvrtcPowerOfTwo(width) || !pvrtc_detail::pvrtcPowerOfTwo(height))")
    short = door.index("if (size < ios32_pvrtc_level_bytes(internalformat, width, height)) return false;")
    room = door.index("std::vector<uint8_t> out(size_t(width) * height * 4);")
    call = door.index("if (!ios32_pvrtc_decode(internalformat, width, height, data, size, out.data(), out.size()))")
    check("what the upload calls is inline, and is the Rust's answer and no other",
          ("inline bool decodePvrtc(" in door, "inline size_t pvrtcLevelBytes(" in door,
           door.count("ios32_pvrtc_decode("),
           "    return ios32_pvrtc_level_bytes(internalformat, width, height);" in door),
          (True, True, 1, True))
    check("...and before Rust is asked, the format, the pointers, the sides and the length are "
          "checked, and only then is there room made",
          ("internalformat < 0x8C00 || internalformat > 0x8C03 || !data || !rgba ||" in door[:refusals],
           refusals < short < room < call,
           door.index("rgba->swap(out);") > call, door.count("rgba->swap(out);")),
          (True, True, True, 1))
    crate = ROOT / "rust/crates/ios32-pvrtc"
    manifest = (crate / "Cargo.toml").read_text()
    lib = (crate / "src/lib.rs").read_text()
    code = re.sub(r"//[^\n]*", "", lib)
    check("the Rust decoder depends on no crate, has no unsafe and calls nothing outside itself",
          (manifest[manifest.index("[dependencies]"):].strip(), "#![forbid(unsafe_code)]" in lib,
           re.findall(r"\bextern\b|\buse\s+(?!super)\w+|\bstd::\w+", code), sorted(p.name for p in (crate / "src").iterdir())),
          ("[dependencies]", True, [], ["lib.rs", "tests.rs"]))
    abi = (ROOT / "rust/crates/ios32-core/src/pvrtc.rs").read_text()
    check("...and the library's function refuses a null pointer and hands the rest to it",
          ("if data.is_null() || rgba.is_null() {\n        return false;" in abi,
           "ios32_pvrtc::decode(internalformat, width, height, data, rgba).is_ok()" in abi,
           "ios32_pvrtc::level_bytes(internalformat, width, height)" in abi),
          (True, True, True))


def pvrtc_check(mode: list[str], **more) -> subprocess.CompletedProcess:
    """build/pvrtc_check, whose decoder is the one an upload reaches."""
    return subprocess.run([str(PVRTC_CHECK), *mode], capture_output=True, **more)


# local: it holds the decoder to the Apple GPU's own PVRTC, which a CI runner's virtual GPU decodes otherwise.
@tier("local")
def check_the_pvrtc_decoder_is_the_gpus() -> None:
    """ios32::decodePvrtc makes of a square texture what Metal's own PVRTC makes of it, to the bit.

    The reference is the GPU: an Apple one has the four PVRTC1 formats, so the
    same bytes are made into a Metal texture, every mip level of it is drawn
    into an RGBA8 one with a texel fetch and read back. Any 64 bits are a
    valid block, so the bytes are a fixed pseudo-random stream and every
    modulation mode, punch-through and both kinds of colour are in it. Sides
    of 8 to 128 with all their levels, down to 1x1: the levels smaller than a
    block are where a decoder written from the data's length goes wrong, since
    the GPU reads one block there and wraps it onto itself.

    The decoder held to it is the Rust one, which is what an upload reaches
    and the only one there is: check_the_pvrtc_decoder_answers_as_on_record
    says this tool reaches it as an upload does.
    """
    print("\nthe PVRTC decoder against Metal's own")
    if not PVRTC_CHECK.exists():
        check("pvrtc_check is built", False, True)
        return
    r = pvrtc_check(["metal"], text=True)
    if r.returncode == 2:
        # No GPU with the format: nothing to compare with, and the shapes
        # check below still holds the decoder to its own rules.
        print(f"  skipped: {r.stdout.strip()}")
        return
    check("the comparison ran", r.returncode, 0)
    for name in ("RGB 4bpp", "RGB 2bpp", "RGBA 4bpp", "RGBA 2bpp"):
        m = re.search(name + r" against Metal: (\d+) levels, (\d+) texels, (\d+) differ, "
                      r"worst channel difference (\d+)", r.stdout)
        check(f"{name}: levels, texels, texels that differ, worst channel difference",
              tuple(int(g) for g in m.groups()) if m else None, (30, 29097, 0, 0))


@tier("mac")
def check_the_pvrtc_decoder_takes_oblong_levels() -> None:
    """A level that is not square: the block order, and the wrap at the edges.

    Metal cannot say what these should be, which is why they are decoded here
    at all, so they are held to what follows from the square case. The
    interpolation wraps, so a w-by-h level is exactly the top left corner of
    the square level made by repeating its blocks -- as long as the oblong
    level's blocks are found where the format puts them: Morton order over the
    bits the shorter side has, and the rest of the longer side's index above.
    The check places the blocks with its own statement of that order, a row
    of squares, and not the decoder's.

    Then by hand. One white block at the corner of a black 64x16 level reaches
    a quarter of the way to each neighbouring centre per texel: 255 at its own
    centre (2,2); across the right edge at (63,2) one part in four of 31,
    which is 124 of the 496 the sum carries, and (124>>1)+(124>>6) is 63; the
    same across the bottom at (2,15); a sixteenth across both, 31, is 15; and
    nothing at the middle. The seventeenth block of that level is the fifth of
    its first row -- sixteen is past the two bits the four rows have -- so its
    centre is texel (18,2).
    """
    print("\nthe PVRTC decoder on levels that are not square")
    if not PVRTC_CHECK.exists():
        check("pvrtc_check is built", False, True)
        return
    r = pvrtc_check(["shapes"], text=True)
    out = r.stdout
    check("the checks ran", r.returncode, 0)
    check("an oblong level is the corner of the square that repeats it, all four formats",
          re.findall(r"(\d+ of \d+) oblong levels are the corner", out), ["10 of 10"] * 4)
    check("a block's colour crosses the right edge, the bottom and both",
          field(out, r"white block at the corner of a black 64x16: ([^\n]+)", str),
          "its centre 255, across the right edge 63, across the bottom 63, "
          "across both 15, far away 0")
    check("the long side's index goes above the interleaved bits",
          field(out, r"seventeenth block of a 64x16 level is white at (\d+,\d+)", str), "18,2")
    check("a side that is no power of two, short data and another format are refused",
          field(out, r"a side of 24: ([^\n]+)", str),
          "refused; data cut short: refused; another format: refused")
    check("a level's bytes are never fewer than two blocks each way",
          field(out, r"level bytes: ([^\n]+)", str),
          "64x16 at 4bpp 512, 4x1 at 4bpp 32, 64x16 at 2bpp 256, 8x2 at 2bpp 32")


def _read_glsl_pair(data: bytes):
    """A pair file of ios32/glsl_corpus.h as (vertex, fragment, {name: location}), or None."""
    at = 0

    def line():
        nonlocal at
        end = data.find(b"\n", at)
        if end < 0:
            raise ValueError("no line")
        out, at = data[at:end], end + 1
        return out

    def take(n: int):
        nonlocal at
        if at + n >= len(data) or data[at + n:at + n + 1] != b"\n":
            raise ValueError("short")
        out, at = data[at:at + n], at + n + 1
        return out

    try:
        if line() != b"ios32-glsl-pair 1":
            return None
        word, count = line().split(b" ")
        if word != b"bound":
            return None
        bound = {}
        for _ in range(int(count)):
            word, location, length = line().split(b" ")
            if word != b"attrib":
                return None
            bound[take(int(length))] = int(location)
        word, length = line().split(b" ")
        if word != b"vertex":
            return None
        vertex = take(int(length))
        word, length = line().split(b" ")
        if word != b"fragment":
            return None
        fragment = take(int(length))
    except ValueError:
        return None
    return (vertex, fragment, bound) if at == len(data) else None


@tier("mac")
def check_a_linked_shader_pair_is_kept_when_asked() -> None:
    """IOS32_GLSL_CORPUS=<dir> keeps each pair that reaches the translator, as a file.

    The translator is checked against the shaders the repository has, and none
    of those is a game's. With the variable set, a link writes its pair first
    -- both sources and the bound attribute locations, a pair that will be
    refused as much as one that translates -- into one file named by the hash
    of its bytes, made with O_EXCL so that the same pair is one file however
    often and by whomever it is linked, and a line of index.tsv says which
    guest it came from. glslc keeps its pair the same way, which is what is
    run here; the renderer's call and the guest's name are read from the
    source, there being no context to link in on this machine.

    m32run --ffshaders writes the pair of every fixed-function variant word in
    the same form, with the locations the bridge binds, by reading the word as
    GlesBridge::ffProgram reads it: the lines that do are held to each other.
    """
    print("\na linked shader pair is kept when asked")
    link = read_source("core/src/metal_gl.mm")
    link = link[link.index("void linkProgram(Prog& p) {"):]
    link = link[:link.index("\n}\n")]
    keep = link.find("glslCorpusRecord(vs->second.src, fs->second.src, p.bound_attribs);")
    check("a link hands its pair to the corpus before it is translated",
          0 <= keep < link.index("p.t = glslTranslate(vs->second.src, fs->second.src, p.bound_attribs);"),
          True)
    home = read_source("core/src/bridge/objc_bridge.mm")
    home = home[home.index("std::string ObjCBridge::setGuestContainer(const std::string& bundle_id) {"):]
    check("the index names the guest by its bundle identifier",
          "glslCorpusSetOrigin(bundle_id);" in home[:home.index("\n}\n")], True)
    hdr = read_source("core/include/ios32/glsl_corpus.h")
    record = hdr[hdr.index("inline void glslCorpusRecord("):]
    record = record[:record.index("\n}\n")]
    write = hdr[hdr.index("inline bool glslCorpusWrite("):]
    write = write[:write.index("\n}\n")]
    check("nothing is kept unless the variable names a directory, and a process stops at its limit",
          ('const char* v = getenv("IOS32_GLSL_CORPUS");' in record,
           "if (c.dir.empty() || c.recorded.size() >= kGlslCorpusProcessLimit) return;" in record),
          (True, True))
    check("a file is made with O_EXCL and the index is appended to in one write",
          ("O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC" in write,
           "O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC" in write,
           "if (text.size() > kGlslCorpusPairLimit) return false;" in write),
          (True, True, True))
    if not GLSLC.exists():
        check("glslc is built", False, True)
        return
    with tempfile.TemporaryDirectory() as tmp:
        t = Path(tmp)
        kept = t / "kept"
        vs = b"attribute vec4 a_pos;\r\nattribute vec2 a_uv;\nvarying vec2 v_uv;\n" \
             b"void main() { v_uv = a_uv; gl_Position = a_pos; }\n"
        fs = b"precision mediump float;\nuniform sampler2D u_tex; // \xe7\xb5\xb5\n" \
             b"varying vec2 v_uv;\nvoid main() { gl_FragColor = texture2D(u_tex, v_uv); }"
        bad = b"precision mediump float;\nvoid main() { gl_FragColor = nothing(1.0) }\n"
        big = b"// " + b"x" * (1 << 20) + b"\nvoid main() { gl_FragColor = vec4(1.0); }\n"
        for name, text in (("vs", vs), ("fs", fs), ("bad", bad), ("big", big)):
            (t / f"{name}.glsl").write_bytes(text)
        env = dict(os.environ, IOS32_GLSL_CORPUS=str(kept))

        def glslc(frag: str, *slots: str, keep: bool = True):
            return subprocess.run([str(GLSLC), str(t / "vs.glsl"), str(t / f"{frag}.glsl"), *slots],
                                  capture_output=True, env=env if keep else
                                  {k: v for k, v in os.environ.items() if k != "IOS32_GLSL_CORPUS"})

        plain = glslc("fs", "a_uv=3", "a_pos=1", keep=False)
        check("without the variable nothing is written", (plain.returncode, kept.exists()), (0, False))
        good = glslc("fs", "a_uv=3", "a_pos=1")
        refused = glslc("bad")
        files = sorted(p for p in kept.glob("*.glslpair"))
        check("a pair that translates and one that is refused are both kept, in a directory made for them",
              (good.returncode, refused.returncode, len(files)), (0, 1, 2))
        check("...and the translation is what it is without the variable", good.stdout == plain.stdout, True)
        pairs = {p.name: _read_glsl_pair(p.read_bytes()) for p in files}
        check("a file is the two sources as they were, byte for byte, and the bound locations",
              sorted(pairs.values(), key=lambda p: len(p[2]) if p else -1),
              [(vs, bad, {}), (vs, fs, {b"a_pos": 1, b"a_uv": 3})])
        import hashlib
        check("a file is named by the hash of its bytes",
              [hashlib.sha256(p.read_bytes()).hexdigest()[:32] + ".glslpair" for p in files],
              [p.name for p in files])
        before = [(p.stat().st_ino, p.stat().st_mtime_ns) for p in files]
        glslc("fs", "a_pos=1", "a_uv=3")
        glslc("big")
        after = sorted(p for p in kept.glob("*.glslpair"))
        check("the same pair again is the same file, untouched, and a pair over the limit is left out",
              (after == files, [(p.stat().st_ino, p.stat().st_mtime_ns) for p in after] == before),
              (True, True))
        index = (kept / "index.tsv").read_text().splitlines()
        check("the index has a line for each pair a process kept, the file and where it came from",
              sorted(index),
              sorted([f"{files[0].name[:32]}\tglslc", f"{files[1].name[:32]}\tglslc",
                      [n for n, p in pairs.items() if p and p[2]][0][:32] + "\tglslc"]))

        # The fixed-function variants.
        ff = t / "ff"
        r = subprocess.run([str(M32RUN), "--ffshaders", str(ff)], capture_output=True, text=True,
                           timeout=120)
        rows = [line.split("\t") for line in (ff / "index.tsv").read_text().splitlines()] \
            if (ff / "index.tsv").exists() else []
        made = {p.name[:32] for p in ff.glob("*.glslpair")} if ff.exists() else set()
        check("m32run --ffshaders names a file for each of the 8192 words",
              (r.returncode, [w for _, w in rows] == [f"ff:{i}" for i in range(8192)],
               {h for h, _ in rows} == made, r.stdout.strip() == f"8192\t{len(made)}"),
              (0, True, True, True))
        by_word = {int(w[3:]): h for h, w in rows}

        def variant(word: int):
            return _read_glsl_pair((ff / f"{by_word[word]}.glslpair").read_bytes())

        plain_ff, two_units, alone = variant(0), variant(1 | 4), variant(1 | 2048)
        slots = {b"a_position": 0, b"a_texcoord": 1, b"a_texcoord1": 6, b"a_color": 2, b"a_index": 3,
                 b"a_weight": 4, b"a_normal": 5, b"a_point_size": 7}
        check("a variant's pair has the locations the bridge binds, unit one's coordinates at six "
              "when it draws alone",
              (plain_ff[2], alone[2], b"a_texcoord1" in two_units[0]),
              (slots, {**{k: v for k, v in slots.items() if k != b"a_texcoord1"}, b"a_texcoord": 6},
               True))
        (t / "ff_vs.glsl").write_bytes(two_units[0])
        (t / "ff_fs.glsl").write_bytes(two_units[1])
        g = subprocess.run([str(GLSLC), str(t / "ff_vs.glsl"), str(t / "ff_fs.glsl"),
                            *[f"{k.decode()}={v}" for k, v in two_units[2].items()]],
                           capture_output=True, text=True)
        check("...and translates with them",
              (g.returncode, bool(re.search(r"a_texcoord1\s+location 6", g.stderr))), (0, True))
        glk = t / "glk"
        r = subprocess.run([str(M32RUN), "--glkshaders", str(glk), "5"], capture_output=True, text=True,
                           timeout=120)
        check("m32run --glkshaders writes into a directory it makes",
              (r.returncode, (glk / "5_vs.glsl").exists(), (glk / "5_fs.glsl").exists()),
              (0, True, True))

    # The word is read in two places, and the files are only the variants a
    # draw links if both read it alike.
    bridge = read_source("core/src/bridge/gles_bridge.mm")
    prog = bridge[bridge.index("bool GlesBridge::ffProgram(int variant) {"):]
    prog = prog[:prog.index("\n}\n")]
    sets = read_source("core/host/m32run/glsl_sets.cpp")
    pair = sets[sets.index("static void ffVariantPair("):]
    pair = pair[:pair.index("\n}\n")]
    same = ("const int units = (variant & 1) ? ((variant & 4) ? 2 : 1) : 0;",
            "bool per_vertex_color = (variant & 2) != 0;",
            "bool skinned = (variant & 8) != 0;",
            "bool alpha_test = (variant & 16) != 0;",
            "bool clipped = (variant & 32) != 0;",
            "bool fogged = (variant & 64) != 0;",
            "bool lit = (variant & 128) != 0;",
            "const bool color_material = (variant & 256) != 0;",
            "const bool sprite0 = (variant & 512) != 0;",
            "const bool size_array = (variant & 1024) != 0;",
            "const bool flat = (variant & 4096) != 0;",
            "const bool unit1_alone = (variant & 2048) != 0;",
            "ffFragmentSource(units > 0, per_vertex_color, units, alpha_test,\n")
    check("the arm reads a variant word as ffProgram reads it",
          [(line in prog, line in pair) for line in same], [(True, True)] * len(same))
    binds = re.findall(r'glBindAttribLocation\(prog, ([^,]+), "(\w+)"\);', prog)
    wrote = re.findall(r'\(\*bound\)\["(\w+)"\] = ([^;]+);', pair)
    check("...and binds the names it binds, where it binds them",
          sorted((n, w) for w, n in binds), sorted(wrote))
    hdr = read_source("core/include/ios32/gles_bridge.h")
    check("...over as many words, with a palette of as many matrices",
          ("constexpr int kFfVariantCount = 8192;" in hdr, "constexpr int kFfPaletteSize = 9;" in hdr,
           "static_assert(kVariants == kFfVariantCount && kPalette == kFfPaletteSize," in hdr,
           "skinned ? kFfPaletteSize : 0" in pair, "variant < kFfVariantCount" in sets),
          (True, True, True, True, True))


@tier("mac")
def check_the_shader_translator_is_rust_and_there_is_no_other() -> None:
    """ios32::glslTranslate is the Rust translator, and the C++ it was written from is deleted.

    The GLSL ES to MSL translator moved to Rust: rust/crates/ios32-glsl, the
    C++ of core/src/glsl_msl.cpp written again by hand, the same translation
    and reflection and the same words for every refusal. A source is bytes
    there and never a str, since a shader is whatever the guest gave
    glShaderSource; the three thread-local variables the C++ kept its structs
    in are a value handed down; nothing is unsafe and nothing can panic on a
    source. The C++ stood beside it while the move lasted, as glsl_cxx::,
    behind IOS32_RUST_CORE, and is deleted: core/src/glsl_msl.cpp is
    ios32::glslTranslate, which calls the Rust through two functions of a C
    ABI, ios32_glsl_translate and ios32_glsl_program_free, whose structs are
    the C++ ones field for field, and copies what comes back.

    While there were two, every check in this file that runs build/glslc ran
    it both ways and held the two to each other; each runs it once now, and
    what it asserts of the run is written in it. What is run here is what
    the two had to be changed to agree on: a source that ends
    inside a `precision` statement, on which the C++ went round for good, an
    array too large to write out an element at a time, an array of fewer than
    one element, which GLSL ES 1.00 has no such thing as (4.1.9: a size is a
    constant integral expression greater than zero) and which wrapped the
    uniform layout, uniforms that come to more bytes than the layout's 32
    bits count, which wrapped it from the other side, and a source nested
    deeper than a hundred and twenty-eight -- statements, brackets, a run of
    operators, the parentheses of an #if, macros that name macros -- on which
    both ran out of stack and took the process with them: fifty thousand '('
    in a row is a hundred kilobytes of source. (It was sixty-four, and an
    `else if` ladder of more than sixty-two arms was refused, until a level of
    the Rust parser cost half what it had.)
    """
    print("\nthe shader translator is Rust, and there is no other")
    src = read_source("core/src/glsl_msl.cpp")
    hdr = read_source("core/include/ios32/glsl_msl.h")
    door = src[src.rindex("\nGlslProgram glslTranslate("):]
    door = door[:door.index("\n}\n")]
    check("glslTranslate calls the Rust, once",
          (src.count("glslTranslate("), door.count("ios32_glsl_translate(")), (1, 1))
    for binary in (GLSLC, M32RUN):
        nm = subprocess.run(["nm", str(binary)], capture_output=True, text=True).stdout
        check(f"{binary.name} has the library's translator",
              " T _ios32_glsl_translate\n" in nm, True)

    # The ABI: the C structs, the Rust structs and the C++ ones, field for field.
    abi = read_source("core/include/ios32/rust/glsl.h")
    core = (ROOT / "rust/crates/ios32-core/src/glsl.rs").read_text()

    def c_fields(text: str, name: str) -> list[str]:
        body = text[text.index(f"typedef struct {name} {{"):]
        body = body[:body.index("}")]
        return re.findall(r"(\w+);", body)

    def rust_fields(text: str, name: str) -> list[str]:
        body = text[text.index(f"pub struct {name} {{"):]
        body = body[:body.index("}")]
        return re.findall(r"pub (\w+):", body)

    def cxx_fields(name: str) -> list[str]:
        body = hdr[hdr.index(f"struct {name} {{"):]
        body = body[:body.index("\n};")]
        body = re.sub(r"//[^\n]*", "", body)
        return re.findall(r"(\w+)(?: = [^;]+)?;", body)

    for name in ("Ios32GlslBytes", "Ios32GlslBound", "Ios32GlslAttribute", "Ios32GlslUniform",
                 "Ios32GlslProgram"):
        check(f"{name} has the same fields in the header and in Rust, in one order",
              c_fields(abi, name) == rust_fields(core, name) and len(c_fields(abi, name)) > 1, True)
    check("...which are the C++ attribute's and uniform's",
          (c_fields(abi, "Ios32GlslAttribute"), c_fields(abi, "Ios32GlslUniform")),
          (cxx_fields("GlslAttribute"), cxx_fields("GlslUniform")))
    check("...and the program's, with a count beside each array",
          [f for f in c_fields(abi, "Ios32GlslProgram")
           if f not in ("attribute_count", "uniform_count", "unwritten_varying_count")],
          cxx_fields("GlslProgram"))
    bridge = door
    check("what Rust answers is copied field for field and freed",
          ([f for f in cxx_fields("GlslAttribute") if f"a.{f} = " not in bridge],
           [f for f in cxx_fields("GlslUniform") if f"u.{f} = " not in bridge],
           [f for f in cxx_fields("GlslProgram") if f"prog.{f}" not in bridge],
           bridge.count("ios32_glsl_program_free(r);"),
           bridge.index("ios32_glsl_program_free(r);") > bridge.index("prog.unwritten_varyings.push_back")),
          ([], [], [], 1, True))
    check("the library hands out a program it owns and takes it back",
          ('pub unsafe extern "C" fn ios32_glsl_translate(' in core,
           'pub unsafe extern "C" fn ios32_glsl_program_free(program: *const Ios32GlslProgram)' in core,
           "Box::into_raw(program).cast::<Ios32GlslProgram>().cast_const()" in core,
           "drop(unsafe { Box::from_raw(program.cast_mut().cast::<Owned>()) });" in core,
           "#[repr(C)]\nstruct Owned {\n    view: Ios32GlslProgram," in core),
          (True,) * 5)

    # The crate.
    crate = ROOT / "rust/crates/ios32-glsl"
    lib = (crate / "src/lib.rs").read_text()
    sources = {p.name: p.read_text() for p in sorted((crate / "src").glob("*.rs"))}
    code = "".join(text for name, text in sources.items() if name not in ("tests.rs", "prelude.rs"))
    manifest = (crate / "Cargo.toml").read_text()
    check("the crate depends on nothing, forbids unsafe, and denies what could panic on a source",
          (manifest[manifest.index("[dependencies]"):].strip(), "#![forbid(unsafe_code)]" in lib,
           "deny(clippy::indexing_slicing, clippy::unwrap_used, clippy::expect_used, clippy::panic, "
           "clippy::unreachable)" in lib),
          ("[dependencies]", True, True))
    check("a source and a name are bytes, and nothing is read as UTF-8",
          ("pub fn translate(vertex_src: &[u8], fragment_src: &[u8], "
           "bound_attribs: &BTreeMap<Vec<u8>, i32>) -> Program {" in lib,
           [w for w in ("from_utf8", "String", "to_str", "OsStr") if re.search(rf"\b{w}\b", code)]),
          (True, []))
    check("nothing is kept between two translations, and nothing is asked of the system",
          [w for w in ("thread_local!", "static mut", "LazyLock", "OnceLock", "Mutex", "std::env",
                       "std::fs", "std::io", "std::process", "std::thread", "println!", "eprintln!")
           if w in code], [])
    check("the structs of the stage being written are handed down, where the C++ had thread-locals",
          "pub(crate) struct Structs<'a> {\n    pub(crate) list: &'a [StructDef],\n"
          "    pub(crate) stage: Stage,\n}" in sources["types.rs"], True)

    if not GLSLC.exists():
        check("glslc is built", False, True)
        return

    with tempfile.TemporaryDirectory() as tmp:
        t = Path(tmp)
        (t / "vs.glsl").write_text("attribute vec4 a_pos;\nvoid main() { gl_Position = a_pos; }\n")
        (t / "fs.glsl").write_text("precision mediump float;\nvoid main() { gl_FragColor = vec4(1.0); }\n")
        cases = (
            ("a source that ends inside a precision statement is refused, where the C++ never returned",
             "precision mediump float", "fragment shader: expected ';' but found '' on line 2"),
            ("a sampler array too large to write out is refused before it is",
             "uniform sampler2D s[2000000000];\nvoid main() { gl_FragColor = texture2D(s[0], vec2(0.0)); }\n",
             "'s' has 2000000000 elements, more than can be written out one at a time"),
            ("...and so is an array varying",
             "varying vec2 v[70000];\nvoid main() { gl_FragColor = vec4(v[0], 0.0, 1.0); }\n",
             "'v' has 70000 elements, more than can be written out one at a time"),
            ("...and a file-scope array, which would be a zero an element",
             "float w[65537];\nvoid main() { gl_FragColor = vec4(w[0]); }\n",
             "'w' has 65537 elements, more than can be written out one at a time"),
            ("a byte that is not a character is quoted as it was",
             "void main() { gl_FragColor = \udcff; }\n", "unexpected '\udcff' on line 1"),
            ("an array of fewer than one element is refused, where the uniform after it was laid over the one before",
             "uniform vec4 a[2];\nuniform vec4 u[1-2];\nuniform vec4 b;\n"
             "void main() { gl_FragColor = a[1] + b; }\n",
             "fragment shader: an array of -1 elements (line 2); an array's size is a constant greater than zero"),
            ("...and so is one of none, a local as a uniform",
             "void main() {\n  float w[2 - 2];\n  gl_FragColor = vec4(1.0);\n}\n",
             "fragment shader: an array of 0 elements (line 2); an array's size is a constant greater than zero"),
            ("uniforms of four gigabytes are refused, where in 32 bits they were none and the next lay over them",
             "uniform vec4 a[268435456];\nuniform vec4 b;\nvoid main() { gl_FragColor = a[0] + b; }\n",
             "uniform 'a' ends past the 4294967295 bytes a uniform buffer's layout can count"),
            ("fifty thousand parentheses are refused in words, where the process ended",
             "void main() { gl_FragColor = vec4(" + "(" * 50000 + "1.0" + ")" * 50000 + "); }\n",
             "fragment shader: nested more than 128 deep on line 1"),
            ("...and as many blocks",
             "void main() " + "{" * 50000 + " gl_FragColor = vec4(1.0); " + "}" * 50000 + "\n",
             "fragment shader: nested more than 128 deep on line 1"),
            ("...as many terms of a sum, where nothing is in brackets and the tree is as deep as the sum is long",
             "uniform float u;\nvoid main() { gl_FragColor = vec4(u" + " + u" * 50000 + "); }\n",
             "fragment shader: nested more than 128 deep on line 2"),
            ("...the arms of an else-if ladder",
             "uniform int k;\nvoid main() {\n  if (k == 0) discard;\n" + "  else if (k == 1) discard;\n" * 50000
             + "  gl_FragColor = vec4(1.0);\n}\n",
             "fragment shader: nested more than 128 deep on line 130"),
            ("...the parentheses of an #if",
             "#if " + "(" * 50000 + "1" + ")" * 50000 + "\n#endif\nvoid main() { gl_FragColor = vec4(1.0); }\n",
             "#if expression nested more than 128 deep (line 1)"),
            ("...and macros that each name the next",
             "".join(f"#define M{i} M{i + 1}\n" for i in range(50000))
             + "#define M50000 1.0\nvoid main() { gl_FragColor = vec4(M0); }\n",
             "macros nested more than 128 deep"),
        )
        limits = (re.search(r"\npub\(crate\) const NEST_LIMIT: u32 = (\d+);", sources["text.rs"]),)
        check("the translator nests a hundred and twenty-eight deep, as the C++ did, and no deeper",
              [m and m.group(1) for m in limits], ["128"])
        for name, fs, want in cases:
            (t / "odd.glsl").write_bytes(fs.encode("utf-8", "surrogateescape"))
            try:
                r = subprocess.run([str(GLSLC), str(t / "vs.glsl"), str(t / "odd.glsl")],
                                   capture_output=True, timeout=30)
                got = (r.returncode, r.stderr.decode("utf-8", "surrogateescape").strip())
            except subprocess.TimeoutExpired:
                got = ("never returned", "")
            check(name, got, (1, "glslc: " + want))
        (t / "big.glsl").write_text("float w[65536];\nvoid main() { gl_FragColor = vec4(w[0]); }\n")
        r = subprocess.run([str(GLSLC), str(t / "vs.glsl"), str(t / "big.glsl")], capture_output=True,
                           text=True, timeout=60)
        check("an array at the limit is written out",
              (r.returncode, r.stdout.count("float(0)") >= 65536), (0, True))

        # As deep as the limit takes, each way, on half the stack a thread
        # that is not the first has: glslc's first thread has `ulimit -s`.
        # What a level costs is in docs/graphics.md; this is what holds it.
        limit = int(limits[0].group(1)) if limits[0] else 0
        head = "precision mediump float;\nuniform float u;\nuniform vec4 w;\nuniform int k;\n"
        deepest = {
            "parentheses": "void main() { gl_FragColor = vec4(" + "(" * (limit - 4) + "u" + ")" * (limit - 4) + "); }\n",
            "calls": "void main() { gl_FragColor = vec4(" + "abs(" * (limit - 4) + "u" + ")" * (limit - 4) + "); }\n",
            "blocks": "void main() " + "{" * (limit - 3) + " gl_FragColor = w; " + "}" * (limit - 3) + "\n",
            "an else-if ladder": "void main() { if (k == 0) discard; " + "else if (k == 1) discard; " * (limit - 2)
                                 + "gl_FragColor = w; }\n",
            "a sum": "void main() { gl_FragColor = vec4(u" + " + u" * (limit - 3) + "); }\n",
            "the parentheses of an #if": "#if " + "(" * (limit - 1) + "1" + ")" * (limit - 1) + "\n#endif\n"
                                         + "void main() { gl_FragColor = w; }\n",
            "macros that name macros": "".join(f"#define M{i} M{i + 1}\n" for i in range(limit - 2))
                                       + f"#define M{limit - 2} w\nvoid main() {{ gl_FragColor = M0; }}\n",
        }
        on_half = {}
        for name, body in deepest.items():
            (t / "deep.glsl").write_text(head + body if not body.startswith("#") else body.replace(
                "void main()", head + "void main()", 1))
            r = subprocess.run(["/bin/zsh", "-c", f"ulimit -s 256; exec {GLSLC} {t / 'vs.glsl'} {t / 'deep.glsl'}"],
                               capture_output=True, timeout=60)
            on_half[name] = r.returncode
        check("each way of nesting as deep as the limit takes translates on a stack of 256 KB",
              on_half, {name: 0 for name in deepest})


def _glsl_pair_file(vertex: bytes, fragment: bytes, bound: dict[bytes, int] | None = None) -> bytes:
    """A pair as ios32/glsl_corpus.h writes one; _read_glsl_pair reads it back."""
    bound = bound or {}
    out = b"ios32-glsl-pair 1\nbound %d\n" % len(bound)
    for name in sorted(bound):
        out += b"attrib %d %d\n%s\n" % (bound[name], len(name), name)
    return out + b"vertex %d\n%s\nfragment %d\n%s\n" % (len(vertex), vertex, len(fragment), fragment)


def _shaders_the_checks_write() -> list[tuple[bytes, bytes]]:
    """Every shader written out as a literal in tests/checks, paired as the checks pair them.

    A check that asks something of the translator writes its shaders itself,
    as string literals, and those are the shaders that were written to reach
    one thing each. A literal with a main() in it is a shader; one that sets
    gl_Position is a vertex shader. Two that follow each other in a file, one
    of each kind, are a pair, as the check that wrote them made them one, and
    each is paired with a plain shader of the other kind besides.
    """
    import ast
    plain_vs = b"attribute vec4 a_pos;\nvoid main() { gl_Position = a_pos; }\n"
    plain_fs = b"precision mediump float;\nvoid main() { gl_FragColor = vec4(1.0); }\n"
    pairs: list[tuple[bytes, bytes]] = []
    for py in sorted((ROOT / "tests/checks").glob("*.py")):
        found = []
        for node in ast.walk(ast.parse(py.read_text())):
            if not isinstance(node, ast.Constant) or not isinstance(node.value, (str, bytes)):
                continue
            text = node.value if isinstance(node.value, bytes) else \
                node.value.encode("utf-8", "surrogateescape")
            if len(text) > 20000 or not re.search(rb"\bmain\s*\(", text) or b";" not in text:
                continue
            found.append((node.lineno, node.col_offset, b"gl_Position" in text, text))
        found.sort()
        for i, (_, _, is_vertex, text) in enumerate(found):
            pairs.append((text, plain_fs) if is_vertex else (plain_vs, text))
            if i + 1 < len(found) and found[i + 1][2] != is_vertex:
                other = found[i + 1][3]
                pairs.append((text, other) if is_vertex else (other, text))
    return list(dict.fromkeys(pairs))


@tier("mac")
def check_the_shader_translator_answers_every_pair_there_is() -> None:
    """The GLSL translator answers every pair this repository has, the edge pairs as their table says.

    While the translator existed twice, `m32run --glsl-diff` put a pair
    through both and compared everything a caller can read: whether it
    translated, the words of the refusal, the MSL byte for byte -- the Metal
    library a link makes is cached by that text -- and every field of the
    reflection, which is where glUniform writes and which slot a texture is
    bound at. What both answered for the generated programs, for
    tests/shaders and for mutants of them is the record
    check_the_glsl_translator_answers_as_on_record holds the one translator
    to, and that check shows the digest to leave no field out.

    `m32run --glsl-say` is the same pairs through the one translator, each
    answer counted and on request printed. The pairs are everything this
    repository has: tests/shaders, each vertex shader with each fragment
    shader; tests/shaders/edge, pairs made to reach each thing the
    translator does and each of its refusals, with what was answered for
    each kept beside them, a row a pair -- which, for those there were then, is
    what both translators answered when the Rust was written from the C++; every shader the checks
    write out themselves; the pair behind each of the 8192 fixed-function
    variant words, with the locations the bridge binds; and the 3625
    programs of the GLKit effect. And mutants of them, from a generator that
    is the same every run: a token gone, doubled, moved or swapped, a
    directive or a group put in, a line gone, the source cut short, carriage
    returns for line feeds, a byte that is no part of the language. Most
    mutants are refused, which is the point: a refusal is a sentence and not
    a fault. A directory IOS32_GLSL_CORPUS filled goes through the same way,
    which is how the shaders of a crawl are read.
    """
    print("\nthe shader translator answers every pair there is")
    arm = read_source("core/host/m32run.cpp")
    one = arm[arm.index("    void one(const Pair& p, Tally* tally, bool base = false) {"):]
    one = one[:one.index("\n    }\n")]
    check("the arm asks the translator every caller asks",
          "const GlslProgram a = glslTranslate(p.vs, p.fs, p.bound);" in one, True)
    types_rs = rust_glsl("types.rs")
    # The tables the translator reads its words from, by how many each has:
    # the counts both translators had, word for word, while there were two.
    def words(text: str, first: str, last: str) -> list[str]:
        block = text[text.index(first):]
        block = re.sub(r"//[^\n]*", "", block[:block.index(last)])
        return sorted(re.findall(r'"([^"\n]*)"', block))

    tables = (
        ("the names Metal keeps", "fn is_taken(n: &[u8]) -> bool {", "\n}\n", 189),
        ("the types", "    pub(crate) fn builtin(word: &[u8]) -> Option<Type> {", "\n    }\n", 20),
        ("the texture built-ins", "pub(crate) fn is_texture_builtin(n: &[u8]) -> bool {", "\n}\n", 14),
        ("the built-ins spelled otherwise", "pub(crate) fn renamed_builtin(n: &[u8]) -> Option<&'static str> {",
         "\n}\n", 28),
    )
    for what, r_first, r_last, count in tables:
        check(f"{what} are as many words as they were", len(words(types_rs, r_first, r_last)), count)
    # The texture built-ins were eight while there were two translators, and GL_EXT_shader_texture_lod's six
    # came after: the level forms a fragment shader takes under the extension's name, and the gradient forms,
    # which an iPhone 5 linked in a fragment shader. A seventh word would be a name the table took on its own.
    check("...the eight the two translators had and the extension's six, by name",
          sorted(set(words(types_rs, tables[2][1], tables[2][2])) - {
              "texture2D", "texture2DProj", "texture2DLod", "texture2DProjLod", "textureCube", "textureCubeLod",
              "shadow2DEXT", "shadow2DProjEXT"}),
          ["texture2DGradEXT", "texture2DLodEXT", "texture2DProjGradEXT", "texture2DProjLodEXT",
           "textureCubeGradEXT", "textureCubeLodEXT"])
    prelude = rust_glsl("prelude.rs")
    kept = prelude[prelude.index('pub(crate) const PRELUDE: &[u8] = br##"') + len('pub(crate) const PRELUDE: &[u8] = br##"'):]
    kept = kept[:kept.index('"##;')]
    check("the prelude is one raw string, in the crate",
          len(kept) > 10000, True)
    arms = re.findall(r'(Type::[\w()]+) => row\("(\w+", \d+, \d+, \d+, \w+, \w+)\),', types_rs)
    check("a type's size, alignment and Metal name are a row each, sixteen of them", len(arms), 16)

    if not M32RUN.exists():
        check("m32run is built", False, True)
        return
    edge = SHADERS / "edge"
    expected = (edge / "expected.tsv").read_text().splitlines()
    with tempfile.TemporaryDirectory() as tmp:
        t = Path(tmp)
        inline = t / "inline"
        inline.mkdir()
        written = _shaders_the_checks_write()
        for i, (vs, fs) in enumerate(written):
            (inline / f"{i:04d}.glslpair").write_bytes(_glsl_pair_file(vs, fs))
        # A directory as a guest's links fill it: glslc keeps two pairs.
        corpus = t / "corpus"
        vs_files = sorted(SHADERS.glob("*_vs.glsl"))
        fs_files = sorted(SHADERS.glob("*_fs.glsl"))
        for k in (0, 1):
            subprocess.run([str(GLSLC), str(vs_files[k]), str(fs_files[k]), "position=3"],
                           capture_output=True, env=dict(os.environ, IOS32_GLSL_CORPUS=str(corpus)))
        import time
        began = time.monotonic()
        r = subprocess.run([str(M32RUN), "--glsl-say", "--fuzz", "24",
                            "ff", "glk", str(SHADERS), str(edge), str(inline), str(corpus)],
                           capture_output=True, text=True, timeout=600)
        took = time.monotonic() - began
        out = r.stdout
        print(f"  the run took {took:.1f} s")
        if r.returncode != 0:
            print(out[-3000:] + r.stderr[-2000:])
        check("the run ended, every pair and mutant answered", (r.returncode, r.stderr), (0, ""))
        check("every fixed-function variant word, and the pairs they come to",
              field(out, r"(?m)^ff: ([^\n]+)", str), "8192 words, 2240 pairs, 2240 translate")
        check("every program of the GLKit effect",
              field(out, r"(?m)^glk: ([^\n]+)", str), "3625 words, 3625 pairs, 3625 translate")
        vs_n, fs_n = len(vs_files), len(fs_files)
        check("tests/shaders, each vertex shader with each fragment shader",
              field(out, r"tests/shaders: ([^\n]+)", str),
              f"{vs_n * fs_n} pairs, {vs_n * fs_n} translate")
        m = re.search(r"tests/shaders/edge: (\d+) pairs, (\d+) translate$", out, re.M)
        check("the pairs made to reach each thing it does and refuses",
              tuple(int(g) for g in m.groups()) if m else None,
              (len(expected), sum("\tok " in row for row in expected)))
        m = re.search(r"/inline: (\d+) pairs, (\d+) translate$", out, re.M)
        got = tuple(int(g) for g in m.groups()) if m else (0, 0)
        check("the shaders the checks write out themselves",
              (got[0] == len(written), got[0] >= 150, got[1] >= 100), (True, True, True))
        check("a directory IOS32_GLSL_CORPUS filled",
              field(out, r"/corpus: ([^\n]+)", str), "2 pairs, 2 translate")
        m = re.search(r"fuzz: (\d+) mutants, (\d+) translate$", out, re.M)
        got = tuple(int(g) for g in m.groups()) if m else (0, 0)
        check("the mutants: thousands, some of which still translate, and most of which are refused",
              (got[0] >= 9000, got[1] >= 1500, got[0] - got[1] >= 5000), (True, True, True))
        check("...which between them are refused in many different words",
              field(out, r"refusals: (\d+) kinds") >= 100, True)

        # The same run is the same run: the mutants come from the pairs' own bytes.
        again = subprocess.run([str(M32RUN), "--glsl-say", "--fuzz", "5", "--kinds", str(edge)],
                               capture_output=True, text=True, timeout=300)
        twice = subprocess.run([str(M32RUN), "--glsl-say", "--fuzz", "5", "--kinds", str(edge)],
                               capture_output=True, text=True, timeout=300)
        check("the mutants are the same mutants every run, refused in the same words as often",
              (again.returncode, again.stdout == twice.stdout,
               f"fuzz: {5 * len(expected)} mutants" in again.stdout, len(again.stdout.splitlines()) > 40),
              (0, True, True, True))

        # What was answered for each of the edge pairs is what was answered
        # when the Rust was written from the C++, by both, and is kept.
        say = subprocess.run([str(M32RUN), "--glsl-say", "--lines", str(edge)],
                             capture_output=True, text=True, timeout=300)
        lines = [row for row in say.stdout.splitlines() if re.match(r"\d{3}-", row)]
        check("each edge pair is answered as tests/shaders/edge/expected.tsv has it",
              [a.split("\t")[0] for a, b in zip(lines, expected) if a != b] or len(lines) == len(expected),
              True)
        check("...the file names are the names in the table, in order",
              [p.stem for p in sorted(edge.glob("*.glslpair"))], [row.split("\t")[0] for row in expected])

    # Every refusal the translator has words for is one the edge pairs reach,
    # but for the one nothing reaches: the lexer's unterminated comment, which
    # the preprocessor has taken out before the lexer reads. (The C++ had two
    # more, after a switch over every kind of expression and of statement;
    # the Rust's tree is an enum, every match on one names every kind, and a
    # kind left out does not build.)
    said = [row.split("\t", 1)[1] for row in expected if "\trefused: " in row]
    rust_code = "".join(rust_glsl(n) for n in ("preprocess.rs", "lex.rs", "parse.rs", "types.rs",
                                               "emit.rs", "flatten.rs", "lib.rs", "link.rs", "reflect.rs",
                                               "declare.rs", "functions.rs", "entry.rs"))
    rust_code = re.sub(r"//[^\n]*", "", rust_code)
    unreached = []
    refusals = 0
    for m in re.finditer(r"\bfail\(cat!\(", rust_code):
        depth, end = 2, m.end()
        while depth and end < len(rust_code):
            lit = re.compile(r'"(?:[^"\\]|\\.)*"').match(rust_code, end)
            if lit:
                end = lit.end()
                continue
            depth += {"(": 1, ")": -1}.get(rust_code[end], 0)
            end += 1
        parts = [p for p in re.findall(r'"((?:[^"\\]|\\.)*)"', rust_code[m.end():end])
                 if len(p.strip(" '")) > 3]
        if not parts:
            continue
        refusals += 1
        words_of = max(parts, key=len).replace('\\"', '"')
        if not any(words_of in row for row in said):
            unreached.append(words_of)
    check("the edge pairs reach every refusal the translator has words for but the one nothing can",
          (refusals >= 60, sorted(set(unreached))), (True, ["unterminated comment"]))
    emit = rust_glsl("emit.rs")
    check("...where the emitter's two matches name every kind of expression and of statement",
          (re.search(r"(?m)^\s*_ =>", emit[emit.index("    pub(crate) fn expr(&mut self, e: &Expr)"):
                                              emit.index("    fn decl_text(&mut self")]),
           "fn kid(" in emit, "missing()" in emit),
          (None, False, False))

    # The shader files archives ship, gathered into a directory of pairs:
    # tools/compat/glsl_corpus_scan.py, on an archive made here.
    import sys
    import zipfile
    scan = ROOT / "tools/compat/glsl_corpus_scan.py"
    with tempfile.TemporaryDirectory() as tmp:
        t = Path(tmp)
        vs = b"attribute vec4 p;\r\nvoid main() { gl_Position = p; }\r\n"
        fs = b"void main() { gl_FragColor = vec4(1.0); } // \xff\n"
        with zipfile.ZipFile(t / "one.ipa", "w", zipfile.ZIP_DEFLATED) as z:
            z.writestr("Payload/A.app/shaders/Blur.vsh", vs)
            z.writestr("Payload/A.app/shaders/Blur.fsh", fs)
            z.writestr("Payload/A.app/shaders/glow_vs.glsl", vs + b"// two\n")
            z.writestr("Payload/A.app/shaders/glow_fs.glsl", fs + b"// two\n")
            z.writestr("Payload/A.app/shaders/lone.frag",
                       b"void main() {\n  if (true) { gl_FragColor = vec4(((1.0 + 2.0 + 3.0))); } // ((((\n"
                       b"  else if (false) { /* if (x) {{{ */ } else if (true) { }\n}\n")
            z.writestr("Payload/A.app/shaders/again.fsh", fs)                    # the same bytes: once
            z.writestr("Payload/A.app/sound.fs", b"\x00\x01 not a shader main( gl_")
            z.writestr("Payload/A.app/readme.txt", b"void main() { gl_Position; }")
            z.writestr("Payload/A.app/huge.vsh", b"// " + b"x" * (1 << 20) + b"\nvoid main() { gl_Position; }")
        (t / "invalid").mkdir()
        r = subprocess.run([sys.executable, "-I", str(scan), "--out", str(t / "out"), "--translate", "--nesting",
                            str(t / "one.ipa"), str(t / "missing.ipa")],
                           capture_output=True, text=True, timeout=300)
        total = {}
        for row in r.stdout.splitlines():
            if row.startswith("{"):
                import json
                total = json.loads(row)
        pairs = sorted(_read_glsl_pair(p.read_bytes()) for p in (t / "out").glob("*.glslpair"))
        check("the scan pairs an archive's shader files by their names, and one alone with a plain one",
              ({k: total.get(k) for k in ("archives", "unreadable", "shaders", "pairs", "alone", "written")},
               [(v, f) for v, f, _ in pairs if v.startswith(b"attribute vec4 p;")]),
              ({"archives": 1, "unreadable": 1, "shaders": 5, "pairs": 2, "alone": 1, "written": 3},
               [(vs, fs), (vs + b"// two\n", fs + b"// two\n")]))
        check("...with --nesting says how deep the deepest goes, by its text and with the comments out",
              re.findall(r"(?m)^nesting: (\w+) (\d+) \(one\.ipa: Payload/A\.app/shaders/lone\.frag\)$", r.stdout),
              [("brackets", "5"), ("operators", "2"), ("else_if", "2")])
        check("...and with --translate hands the directory to the translator",
              (r.returncode, re.search(r"(?m): 3 pairs, 3 translate$", r.stdout) is not None,
               "refusals: 0 kinds" in r.stdout), (0, True, True))
    text = scan.read_text()
    check("the scan imports the standard library only, and does not read what is not to be read",
          (sorted(set(re.findall(r"^(?:import|from) (\w+)", text, re.M))),
           'DENIED_UNDER, DENIED_KEYS, DENIED_IDENTIFIERS = denied_list().table()' in text,
           "if path.startswith(prefix) or real.startswith(prefix):" in text,
           "if key in DENIED_KEYS or identifier in DENIED_IDENTIFIERS:" in text,
           "if denied(path, key, identifier):" in text),
          (["__future__", "argparse", "hashlib", "json", "os", "pathlib", "re", "struct", "subprocess",
            "sys", "zipfile", "zlib"], True, True, True, True))


@tier("mac")
def check_metal_compiles_every_edge_pair_that_translates() -> None:
    """What the translator makes of tests/shaders/edge is MSL that Apple's compiler takes.

    A pair's line in expected.tsv says what was written for it and not that it
    is right: `x.t` of a struct with a member t was written `x.y`, `^^` as it
    stood, and vec4(cell, 0.0, 1.0) of an ivec2 as a constructor MSL has not
    got, each with a line that said ok.
    """
    print("\nMetal compiles every edge pair that translates")
    if subprocess.run(["xcrun", "-sdk", "iphonesimulator", "metal", "-x", "metal", "-c", "-", "-o", "/dev/null"],
                      input="kernel void nothing() {}\n", capture_output=True, text=True).returncode != 0:
        print("  note: the Metal compiler is not available here")
        return
    edge = SHADERS / "edge"
    names = [row.split("\t")[0] for row in (edge / "expected.tsv").read_text().splitlines() if "\tok " in row]
    from concurrent.futures import ThreadPoolExecutor
    with tempfile.TemporaryDirectory() as tmp:
        t = Path(tmp)

        def refused(name: str) -> str | None:
            vs, fs, bound = _read_glsl_pair((edge / f"{name}.glslpair").read_bytes())
            (t / f"{name}.vs").write_bytes(vs)
            (t / f"{name}.fs").write_bytes(fs)
            said = subprocess.run([str(GLSLC), str(t / f"{name}.vs"), str(t / f"{name}.fs"),
                                   *(f"{k.decode()}={v}" for k, v in bound.items())], capture_output=True)
            m = subprocess.run(["xcrun", "-sdk", "iphonesimulator", "metal", "-x", "metal", "-c", "-", "-o", "/dev/null"],
                               input=said.stdout, capture_output=True)
            return None if m.returncode == 0 else next(
                (line for line in m.stderr.decode(errors="replace").splitlines() if "error:" in line), "?")
        with ThreadPoolExecutor(4) as pool:
            got = {n: e for n, e in zip(names, pool.map(refused, names)) if e}
    # Two are no programs of GLSL ES 1.00's: % is a word it reserves, and a
    # constant is not made of a uniform.
    check(f"{len(names)} of them, but for the two that are not GLSL",
          (len(names) > 80, sorted(got)), (True, ["023-statements", "147-struct-uniform-member-in-twin-constants"]))


@tier("mac")
def check_the_glsl_translator_answers_as_on_record() -> None:
    """tests/frozen/glsl.txt: the translator's answers for the generated programs and for mutants, held to a record.

    --glsl-diff needed two translators. `m32run --glsl-frozen SET record` is
    the translator over one of its sets, with the line --glsl-say prints of
    each answer -- all a caller can read of it -- in a digest, 64 pairs a
    line, and `--fuzz 24` the same for the mutants of that set. The record
    was made while the C++ translator and the Rust one both answered it; the
    Rust one, which is the only one now, is held to it. The sets on record
    are the ones the repository holds or generates: the fixed-function
    variants, the GLKit effect and tests/shaders, and mutants of those and
    of the edge pairs. The edge pairs' own answers are expected.tsv's, a row
    each, as they were; the shaders the checks write out and a directory a
    guest's links fill are whatever a run makes them, and what the
    translator makes of those is held by the checks that wrote them.

    That the digest leaves no field out is shown as --glsl-diff showed it of
    its comparison: --tamper changes one field of each answer, a different
    one each pair, and the line printed of the answer has to change with it,
    for every field there is; held to the record, every line then fails.
    """
    print("\nthe GLSL translator against its record")
    if not M32RUN.exists():
        check("m32run is built", False, True)
        return
    from tools import frozen
    part = frozen.PARTS["glsl"]
    record = part.path
    r = subprocess.run([str(M32RUN), "--glsl-say", "--fuzz", "24", "ff", "glk", str(SHADERS), str(SHADERS / "edge")],
                       capture_output=True, text=True, timeout=600)
    live = re.search(r"fuzz: (\d+) mutants", r.stdout)
    frozen_record_holds("glsl", "the translator")
    lines = frozen.body(record.read_text())

    def count(prefix: str) -> int:
        return sum(int(l.split()[1]) for l in lines if l.startswith(prefix))
    vs_n, fs_n = len(list(SHADERS.glob("*_vs.glsl"))), len(list(SHADERS.glob("*_fs.glsl")))
    check("every pair --glsl-say reads of the three sets has its answer in a line",
          (count("glsl/ff:"), count("glsl/glk:"), count("glsl/tests/shaders:")), (2240, 3625, vs_n * fs_n))
    check("...and every mutant it makes of them and of the edge pairs",
          (count("glsl-fuzz/24/"), {len(l.split()) for l in lines}), (int(live[1]) if live else None, {4}))
    base = dict(os.environ)
    said = subprocess.run([str(M32RUN), "--glsl-frozen", "ff", str(record)], capture_output=True,
                          text=True, env=base).stdout.splitlines()[0]
    check("the hold says how many it answered", said, "glsl-frozen ff: 2240 answers of 2240 pairs, 2240 translate")
    glsl_h = read_source("core/include/ios32/glsl_msl.h")

    def fields(struct_name: str) -> list[str]:
        body = glsl_h[glsl_h.index(f"struct {struct_name} {{"):]
        return re.findall(r"(\w+)(?: = [^;]+)?;", re.sub(r"//[^\n]*", "", body[:body.index("\n};")]))
    every = (["ok", "error", "msl", "attributes", "uniforms", "uniform_size", "sampler_count", "uses_discard",
              "uses_point_coord", "uses_flat", "unwritten_varyings"]
             + ["attribute." + f for f in fields("GlslAttribute")] + ["uniform." + f for f in fields("GlslUniform")])
    for args, prefix in ((["tests/shaders"], "glsl/tests/shaders:"),
                         (["--fuzz", "24", "tests/shaders/edge"], "glsl-fuzz/24/tests/shaders/edge:")):
        r = subprocess.run([str(M32RUN), "--glsl-frozen", "--tamper", *args, str(record)],
                           capture_output=True, text=True, env=base, timeout=300)
        found = dict(re.findall(r"^tampered ([\w. ]+): (\d+) found", r.stdout, re.M))
        wrong = re.findall(r"(?m)^frozen (\S+): ([A-Z' ]+)", r.stdout)
        check(f"--tamper, {' '.join(args)}: a change to any one field changes the line of the answer, and the "
              "hold fails on every line, on the answers",
              (r.returncode, sorted(found) == sorted(every), [k for k in found if k.startswith("missed")],
               len(wrong) == sum(l.startswith(prefix) for l in lines), {w[1] for w in wrong}),
              (1, True, [], True, {"NOT THE RECORD'S ANSWER"}))
    r = subprocess.run([str(M32RUN), "--glsl-frozen", "glk", "list", "glsl/glk:003"], capture_output=True,
                       text=True, env=base)
    rows = r.stdout.splitlines()
    check("`list` prints a line's pairs, each with all that was answered for it",
          (r.returncode, len(rows), re.match(r"glsl/glk:003 glk:\d+\tok msl=[0-9a-f]{16}/\d+ A\[", rows[0]) is not None),
          (0, 64, True))
    notes = " ".join((ROOT / "docs/architecture.md").read_text().split())
    check("the notes say where the record is and what makes it",
          ("`tests/frozen/glsl.txt`" in notes, "`m32run --glsl-frozen SET record" in notes), (True, True))


@tier("local")
def check_the_msl_every_program_begins_with_names_no_app() -> None:
    """The prelude, which the MSL of every program a guest links begins with, names no app the private overlay has
    a note for.

    Its text is not the translator's alone: it is the head of every
    translated program, which Metal compiles and which a capture, a log of
    the source or a corpus of what a session linked shows. Two of its
    comments named the guests whose shaders needed what they explain, and say
    what such a shader does now. The names are those of the first heading of
    each note in docs/apps under the overlay (tools/fixtures.py), the way
    the heading writes them: a name is a proper noun and the prelude's words
    are not. A tree without the notes skips.
    """
    print("\nthe MSL every program begins with names no app")
    from tools import fixtures
    notes = fixtures.private_root() / "docs" / "apps"
    if not notes.is_dir():
        print(f"  \033[33mskip\033[0m no app notes at {notes}")
        return
    names = set()
    for md in sorted(notes.glob("*.md")):
        first = md.read_text(errors="replace").partition("\n")[0]
        if first.startswith("# "):
            names.update(p.strip(" )") for p in re.split(r" \(| / |, and |: ", first[2:].strip()))
    names.discard("")
    src = rust_glsl("prelude.rs")
    opening = 'pub(crate) const PRELUDE: &[u8] = br##"'
    prelude = src[src.index(opening) + len(opening):]
    prelude = prelude[:prelude.index('"##;')]
    check("the overlay's notes name hundreds of apps, and the prelude is read whole",
          (len(names) > 300, len(prelude) > 10000), (True, True))
    check("...and the prelude names none of them",
          sorted(n for n in names if re.search(rf"(?<![A-Za-z0-9]){re.escape(n)}(?![A-Za-z0-9])", prelude)), [])


@tier("mac")
def check_the_pvrtc_decoder_answers_as_on_record() -> None:
    """tests/frozen/pvrtc.txt: what `pvrtc_check diff` asked of two decoders, held to a record by the one.

    The one decoder is the Rust one, and the tool reaches it as an upload
    does, through ios32::decodePvrtc. `pvrtc_check frozen -` is what `diff -`
    was for levels read from stdin: how many it took and how many it refused,
    and a stream that ends inside a level said to be cut short.

    The comparison of the Rust decoder with the C++ one needed both. What it
    asked was written down with digests of the answers while the two agreed
    -- a line a shape and format, a fill, a format's refusals, a format's
    level lengths -- and `pvrtc_check frozen FILE` holds the decoder to it:
    it is as the record has it, and the record made again is the tree's.
    That the record notices is shown by spoiling the run: `--tamper answer`
    flips a bit of one decoded level in a hundred and adds one to one length
    in a hundred, and the hold fails on the lines they are in; `--tamper
    input` changes a byte of what is decoded instead, and those lines say
    the input moved, which is what a changed generator reads as and a wrong
    decoder never does.
    """
    print("\nthe PVRTC decoder against its record")
    if not PVRTC_CHECK.exists():
        check("pvrtc_check is built", False, True)
        return
    check("the tool reaches the decoder as an upload does",
          "ios32::decodePvrtc(" in (ROOT / "tools/pvrtc_check.mm").read_text(), True)
    from tools import frozen
    record = frozen.PARTS["pvrtc"].path
    frozen_record_holds("pvrtc", "the decoder")
    lines = frozen.body(record.read_text())
    check("a line a shape and format, a fill, a format's refusals and lengths, and the Rust function alone",
          {k: sum(l.startswith(f"pvrtc/{k}") for l in lines) for k in ("shape/", "fill/", "refused/", "bytes/", "abi ")},
          {"shape/": 4 * 121, "fill/": 4 * 6, "refused/": 8, "bytes/": 8, "abi ": 1})
    check("...which are the levels the comparison decoded, what it saw refused and the sizes it asked",
          (sum(int(l.split()[1]) for l in lines if l.startswith(("pvrtc/shape/", "pvrtc/fill/"))),
           sum(int(l.split()[1]) for l in lines if l.startswith(("pvrtc/refused/", "pvrtc/abi "))),
           sum(int(l.split()[1]) for l in lines if l.startswith("pvrtc/bytes/"))), (4 * 351, 475, 42752))
    for what, says in (("answer", "NOT THE RECORD'S ANSWER"), ("input", "THE INPUT MOVED")):
        r = pvrtc_check(["frozen", "--tamper", what, str(record)], text=True)
        wrong = re.findall(r"^frozen (\S+): ([A-Z' ]+)", r.stdout, re.M)
        check(f"--tamper {what}: the hold fails, and every line it names says {says.lower()}",
              (r.returncode, len(wrong) >= 14, {w[1] for w in wrong},
               field(r.stdout, r"frozen: (\d+) of the lines of pvrtc/ are NOT what") == len(wrong)),
              (1, True, {says}, True))
    r = pvrtc_check(["frozen", "list", "pvrtc/refused/8c00"], text=True)
    check("`list` prints a line's cases, one a line",
          (r.returncode, len(r.stdout.splitlines()), r.stdout.splitlines()[0].split(":")[0]),
          (0, 59, "pvrtc/refused/8c00 -8x8"))
    stream = struct.pack("<IIII", 0x8C00, 8, 8, 32) + bytes(range(32)) + struct.pack("<IIII", 0x8C00, 24, 8, 4) + b"abcd"
    said = pvrtc_check(["frozen", "-"], input=stream).stdout.decode().strip()
    check("levels from stdin are answered with a count and two digests",
          re.sub(r"[0-9a-f]{16}", "X", said), "levels 2, decoded 1, refused 1, texels 64, asked X, answered X")

    # Two levels decode, two are refused -- a side of 24 and data that stops short -- and the stream then
    # ends inside the fourth.
    def level(fmt: int, w: int, h: int, data: bytes) -> bytes:
        return struct.pack("<IIII", fmt, w, h, len(data)) + data

    noise = bytes((i * 197 + (i >> 3) * 31 + 5) & 0xFF for i in range(512))
    stream = (level(0x8C00, 8, 8, noise[:32]) + level(0x8C03, 64, 16, noise[:256]) +
              level(0x8C00, 24, 8, noise[:96]) + level(0x8C02, 16, 16, noise[:100]))
    r = pvrtc_check(["frozen", "-"], input=stream[:-40])
    check("...and a stream cut short is said to be",
          (r.returncode, r.stdout.decode().strip()), (2, "level 3: the stream is cut short"))
    notes = " ".join((ROOT / "docs/architecture.md").read_text().split())
    check("the notes say where the record is, how it is held and made again, and the rule for doing so",
          ("**Frozen answers.**" in notes, "`tests/frozen/pvrtc.txt`" in notes,
           "`python3 tools/frozen.py hold [PART]`" in notes, "`record PART` makes its file again" in notes,
           "the commit that records it again changes no source, and its diff of the frozen file is read "
           "line by line against the change that moved the answers" in notes), (True,) * 5)


@tier("anywhere")
def check_pvrtc_is_named() -> None:
    """A compression format that is implemented has to be advertised.

    ios32_glCompressedTexImage2D has taken all four PVRTC formats since the
    first guest whose every texture arrives that way -- and the extension
    string did not say so. That is not a small omission: an engine that asks
    for the string and does not find the extension does not fail, it
    decompresses the textures itself. One says so out loud -- "compression
    format is not supported on the platform, decompressing PVRTC" -- and then
    spent 82% of every instruction it ran in one software bilinear resampler,
    sitting on its splash at one frame a second with no GL call between frames.
    """
    print("\nPVRTC, named as well as implemented")
    src = read_source("core/src/metal_gl.mm")
    lists = _metal_extension_lists()
    check("the extension is advertised, in both lists, last as the device's had it",
          (lists["es1"][-1:], lists["es2"][-1:]),
          (["GL_IMG_texture_compression_pvrtc"], ["GL_IMG_texture_compression_pvrtc"]))
    # ...and withheld only when it is asked for, which is the oracle: an engine
    # that cannot find the name decompresses the textures itself, so the same
    # run says what the pixels are with nothing on this side having touched
    # them. There is no other way to read a compressed texture back.
    check("...and withheld only on request",
          'getenv("IOS32_NOPVRTC")' in src, True)
    # And it is advertised because it is answered, in both of the calls that
    # can carry a compressed level.
    for call in ("ios32_glCompressedTexImage2D", "ios32_glCompressedTexSubImage2D"):
        body = src[src.index("void " + call + "("):]
        body = body[:body.index("\n}\n")]
        check(f"...and {call} takes all four formats",
              all(f in body for f in (
                  "GL_COMPRESSED_RGB_PVRTC_4BPPV1_IMG",
                  "GL_COMPRESSED_RGB_PVRTC_2BPPV1_IMG",
                  "GL_COMPRESSED_RGBA_PVRTC_4BPPV1_IMG",
                  "GL_COMPRESSED_RGBA_PVRTC_2BPPV1_IMG")), True)


@tier("anywhere")
def check_the_backend_answers_its_own_state() -> None:
    """glGetIntegerv and glGetBooleanv answer from the backend, not with zero.

    ios32_glGetIntegerv ended in `default: *params = 0`, and a zero is not a
    neutral answer to most of what a guest asks. GL_DEPTH_BITS of zero says
    there is no depth buffer; GL_RED_BITS of zero says there is no red channel.
    A guest can ask for all six bit depths, the whole stencil block, the
    vertex-array block and GL_DEPTH_WRITEMASK, and was told zero for every one.

    glGetBooleanv was worse than incomplete: it was not routed to the backend at
    all, so a guest asking whether it may write depth was answered by the real
    driver rather than by the one its draws run under.
    """
    print("\nthe backend answers its own state")
    metal = read_source("core/src/metal_gl.mm")
    disp = read_source("core/include/ios32/gl_dispatch.h")
    check("the framebuffer's bit depths are answered",
          "case 0x0D52:" in metal and "case 0x0D56:    // GL_DEPTH_BITS" in metal
          and "depthAndStencilBits(&depth, &stencil);" in metal, True)
    check("...from the colour format rather than a guess",
          "MTLPixelFormatB5G6R5Unorm: r = 5; g = 6; b = 5; al = 0;" in metal, True)
    # Spelled C() and not s. because that state moved out of the process-wide
    # State and into the calling context's: a guest with two contexts drawing
    # at once has two sets of it, and what a get answers has to be the asking
    # context's. See GlContext, and check_gl_state_is_the_contexts.
    check("the depth and stencil state is read back from the draws' own",
          all(n in metal for n in ("case GL_DEPTH_FUNC: *params = (GLint)C().depth_key.func;",
                                   "case GL_STENCIL_FUNC:",
                                   "const GLint ref = pname == GL_STENCIL_REF ? C().stencil_ref : "
                                   "C().stencil_ref_back;")),
          True)
    check("...and so is the blend state",
          "case GL_BLEND_SRC_RGB: *params = (GLint)C().blend.src;" in metal, True)
    check("glGetBooleanv is answered by the backend",
          "void ios32_glGetBooleanv" in metal
          and "case GL_DEPTH_WRITEMASK:" in metal, True)
    check("...and is routed to it",
          "#define glGetBooleanv ios32_glGetBooleanv" in disp, True)
    # A width and a height. Left to the default it was one zero, and a runtime
    # that takes the smallest of this pair and the texture and renderbuffer
    # limits as its largest back buffer made no 3D context.
    check("GL_MAX_VIEWPORT_DIMS is two values, the limit a texture has",
          "case GL_MAX_VIEWPORT_DIMS:\n            params[0] = params[1] = maxTextureSize();" in metal, True)
    diff = read_source("core/src/gl_diff.mm")
    check("gl_diff asks the driver for the pair beside the two limits it is the least of",
          '"max-viewport-dims"' in diff
          and "glGetIntegerv(GL_MAX_VIEWPORT_DIMS, dims);" in diff
          and "glGetFloatv(GL_MAX_VIEWPORT_DIMS, fdims);" in diff, True)
    # A shader compiler is here, and a runtime that asks after glCreateShader
    # takes a no for "make no program".
    check("GL_SHADER_COMPILER is true, through either get",
          "case GL_SHADER_COMPILER: *params = GL_TRUE; break;" in metal, True)


@tier("anywhere")
def check_integer_state_asked_as_floats_is_the_integer() -> None:
    """glGetFloatv, and glGetFixedv through it, convert integer state.

    ios32_glGetFloatv ended in `default: *params = 0.0f`, and the bridge
    answers glGetFixedv from glGetFloatv. A texture loader asks
    GL_MAX_TEXTURE_SIZE with glGetFixedv and halves a picture while either
    side is larger than the answer: with a zero every picture was halved to
    0x0 and every texture was made with no image. GL's rule is that state of
    another type is converted, so an integer asked for as a float is the
    integer, and as many of them as the name has.

    The bridge has state of its own, ES 1.1's limits, modes and colours, which
    each of the three gets asks one function for before the backend.

    The Metal backend is not built on the host, so this reads the source; the
    gl_diff case asks both arms on a device, and what every name answers is
    check_gl_state_is_taken_and_told_as_a_device_does's, on a Mac's GPU.
    """
    print("\ninteger state asked for as floats is the integer")
    metal = read_source("core/src/metal_gl.mm")
    for get in ("Float", "Boolean"):
        body = metal[metal.index(f"void ios32_glGet{get}v("):]
        body = body[:body.index("\n}\n")]
        check(f"glGet{get}v asks after the floats, then the integers, into as many words as those are at most",
              (-1 < body.find("floatState(pname, ") < body.find("GLint v[kMostIntegerWords] = {};")
               < body.find("if (!integerState(pname, v)) return;")
               < body.find("for (GLint i = 0; i < valuesOf(pname); ++i) params[i] = ")), True)
    src = read_source("core/src/bridge/gles_bridge.mm")
    for get in ("Integer", "Float", "Boolean"):
        body = src[src.index(f'if (sym == "_glGet{get}v") {{'):]
        body = body[:body.index("\n    }\n")]
        check(f"...and the bridge's glGet{get}v asks the shim's own state before the backend",
              -1 < body.find("ffState(") < body.find(f"glGet{get}v(p, out);"), True)
    i = src.index('if (sym == "_glGetFixedv" ||')
    fixed = src[i:src.index("renderer_reported_", i)]
    check("glGetFixedv is the float answer in 16.16",
          ('sym == "_glGetFixedv"        ? "_glGetFloatv"' in fixed,
           "lrintf(fv * 65536.0f)" in fixed), (True, True))
    diff = read_source("core/src/gl_diff.mm")
    at = diff.find('cs.push_back({"ff-integer-state-as-float-and-fixed",')
    case = diff[at:diff.index("}});", at)] if at >= 0 else ""
    check("gl_diff asks a limit of the backend's and one of the shim's three ways, on both arms",
          ("for (GLenum name : {GLenum(GL_MAX_TEXTURE_SIZE), kGlMaxLights}) {" in case,
           -1 < case.find('cx.gl1("_glGetIntegerv", {name, got});')
           < case.find('cx.gl1("_glGetFloatv", {name, got + 4});')
           < case.find('cx.gl1("_glGetFixedv", {name, got + 8});')),
          (True, True))
    check("...and refuses a zero, a float that is not the integer, a fixed that is not it in 16.16",
          ("whole <= 0 || real != static_cast<float>(whole) ||" in case,
           "static_cast<int64_t>(fixed) != static_cast<int64_t>(whole) * 65536" in case,
           "cx.refuse(why);" in case),
          (True, True, True))


@tier("anywhere")
def check_a_sub_image_in_the_other_byte_order_is_written() -> None:
    """glTexSubImage2D takes GL_BGRA_EXT into a GL_RGBA texture, and the reverse.

    APPLE_texture_format_BGRA8888 gives the two one internal format, so the
    driver takes a sub-image in either into a texture made with the other.
    Here they are two Metal formats, and ios32_glTexSubImage2D refused any
    upload whose format was not the texture's: it logged once and returned
    with no error raised. A runtime that composes its stage on the processor
    makes a GL_RGBA texture with no pixels and uploads each frame of it as
    BGRA; its texture never held a pixel and its screen was black.

    The pair is now written in the texture's own order, red and blue changed
    over in a copy -- a tightly packed upload is the guest's own memory, which
    is not this side's to rewrite. Any other mismatch is refused as before.
    The Metal backend is not built on the host, so this reads the source; the
    gl_diff case puts both directions to the driver on a device.
    """
    print("\na sub-image in the other byte order is written")
    metal = read_source("core/src/metal_gl.mm")
    body = metal[metal.index("void ios32_glTexSubImage2D("):]
    body = body[:body.index("\n}\n")]
    pair = body.find("const bool red_and_blue_swapped =")
    refusal = body.find('once("glTexSubImage2D format differs from the texture");')
    check("the two byte orders of one base format are told from a real mismatch",
          pair >= 0 and "up.layout.base == t->base &&" in body
          and "up.layout.fmt == MTLPixelFormatBGRA8Unorm && t->fmt == MTLPixelFormatRGBA8Unorm"
          in body
          and "up.layout.fmt == MTLPixelFormatRGBA8Unorm && t->fmt == MTLPixelFormatBGRA8Unorm"
          in body, True)
    check("...and are not refused with it",
          0 <= pair < refusal
          and "if (!red_and_blue_swapped && (up.layout.fmt != t->fmt || "
              "up.layout.base != t->base)) {" in body
          and "if (up.layout.fmt != t->fmt || up.layout.base != t->base) {" not in body, True)
    swap = body.find("std::swap(px[i], px[i + 2]);")
    copy = body.find("s.scratch_bytes.assign(from, from + size);")
    write = body.rfind("writeTexture(*t, level, xoffset, yoffset, width, height, up.bytes,")
    check("the guest's rows are copied before red and blue change places",
          0 <= copy < swap and "if (up.bytes != s.scratch_bytes.data()) {" in body, True)
    check("...and what is written is the copy, in the texture's order",
          0 <= swap < body.find("up.bytes = s.scratch_bytes.data();", swap) < write, True)
    diff = read_source("core/src/gl_diff.mm")
    case = diff[diff.find('"texsubimage-bgra-into-rgba"'):]
    case = case[:case.find("cs.push_back(", 1)]
    check("gl_diff patches a GL_RGBA texture in GL_BGRA_EXT, and the reverse, on both arms",
          "const GLenum made = i == 0 ? GL_RGBA : GL_BGRA_EXT;" in case
          and "const GLenum patched = i == 0 ? GL_BGRA_EXT : GL_RGBA;" in case
          and 0 <= case.find("GL_UNSIGNED_BYTE, nullptr);")
          < case.find("glTexSubImage2D(GL_TEXTURE_2D, 0, 1, 1, 2, 2, patched,")
          < case.find("drawQuad("), True)


@tier("anywhere")
def check_every_gl_call_reaches_the_backend() -> None:
    """Every GL function the bridge calls is redirected to the backend.

    gl_dispatch.h turns each GL name gles_bridge.mm uses into the ios32_ one
    metal_gl.mm defines, and a name left off that list is not refused: it is
    compiled as a call to OpenGL ES itself. Under Metal there is no EAGL
    context current, so the call is dropped. glUniform4f was one of seven names
    lost this way. A guest that sets a colour uniform with it before every draw
    and multiplies its vertex colour by that value had every draw at alpha 0: a
    blank screen.
    """
    print("\nevery GL call reaches the backend")
    bridge = read_source("core/src/bridge/gles_bridge.mm")
    disp = read_source("core/include/ios32/gl_dispatch.h")
    metal = read_source("core/src/metal_gl.mm")
    routed = set(re.findall(r"#define (gl[A-Za-z0-9]+) ios32_", disp))
    called = set(re.findall(r"\b(gl[A-Z][A-Za-z0-9]*)\(", bridge)) - {"glNameTrace"}
    check("no GL name the bridge calls goes straight to OpenGL ES",
          sorted(called - routed), [])
    check("...and each redirect has a definition behind it",
          sorted(n for n in routed if f"ios32_{n}(" not in metal), [])
    check("the scalar uniform forms write the program's uniforms",
          all(f"void ios32_{n}(" in metal for n in
              ("glUniform2f", "glUniform4f", "glUniform2i", "glUniform3i", "glUniform4i")),
          True)


@tier("anywhere")
def check_the_compressed_formats_are_listed() -> None:
    """GL_COMPRESSED_TEXTURE_FORMATS lists what glCompressedTexImage2D takes.

    The extension string named PVRTC, and the list an engine can ask instead
    said there were no compressed formats at all. An engine that builds its
    table of uploadable formats from the list sent every PVRTC texture to a
    converter that answers null for most of them, and the next line called
    through the null: the game died loading its first texture. The list has to
    agree with the string, including when IOS32_NOPVRTC withholds both.
    """
    print("\nthe compressed formats are listed")
    metal = read_source("core/src/metal_gl.mm")
    n = metal.find("case GL_NUM_COMPRESSED_TEXTURE_FORMATS:")
    body = metal[n:metal.find("// The framebuffer's own shape.", n)]
    check("the count is the four PVRTC formats", n >= 0 and "? 4 : 0" in body, True)
    check("...and the list names each of them",
          all(f in body for f in ("GL_COMPRESSED_RGB_PVRTC_4BPPV1_IMG",
                                  "GL_COMPRESSED_RGB_PVRTC_2BPPV1_IMG",
                                  "GL_COMPRESSED_RGBA_PVRTC_4BPPV1_IMG",
                                  "GL_COMPRESSED_RGBA_PVRTC_2BPPV1_IMG")), True)
    check("...both agreeing with the extension string",
          body.count('s.extensions_string.find("pvrtc")') == 2, True)


@tier("anywhere")
def check_the_storage_formats_are_named() -> None:
    """The Metal arm names the storage formats it takes.

    An engine's driver can read the list to decide what it may render into:
    without GL_OES_rgb8_rgba8 RGBA8 was unrenderable, its RGBA8 render target
    came back null, and the next clear faulted on it. Such a driver may
    register a name only when the space after it arrives, so the last name
    was lost too.
    """
    print("\nthe storage formats are named")
    metal = read_source("core/src/metal_gl.mm")
    lists = _metal_extension_lists()
    check("rgb8_rgba8, depth24 and packed_depth_stencil are named, in both lists",
          all(n in lists[k] for k in ("es1", "es2") for n in ("GL_OES_rgb8_rgba8", "GL_OES_depth24",
                                                             "GL_OES_packed_depth_stencil")), True)
    # That the list ends in a space, as the device's does, is
    # check_the_extension_lists_are_the_devices_less_what_is_not_answered's.
    rbo = metal[metal.index("void ios32_glRenderbufferStorage(GLenum target"):]
    rbo = rbo[:rbo.index("\n}\n")]
    check("...and glRenderbufferStorage takes the depth formats they name",
          ("internalformat == GL_DEPTH_COMPONENT24_OES" in rbo,
           "internalformat == GL_DEPTH24_STENCIL8_OES" in rbo),
          (True, True))


@tier("anywhere")
def check_a_whole_buffer_can_be_mapped() -> None:
    """glMapBufferOES returns the guest a block, not a null, of a buffer that has something in it.

    The ES 1.1 spelling maps a whole buffer where glMapBufferRange maps part of
    one, and it used to be refused with a null on two grounds: that serving it
    needs the buffer's size, which nothing could ask for, and that no app called
    it. The GL census says otherwise -- glMapBufferOES(GL_ARRAY_BUFFER,
    GL_WRITE_ONLY_OES) appears in seven of the staged apps -- and the size is
    the backend's to give once glGetBufferParameteriv is routed to it rather
    than to the real driver, which has never seen the buffer.

    A null from a map is the quiet kind of wrong: the guest writes its geometry
    into nothing, draws the frame it had before, and no line anywhere says so.
    """
    print("\na whole buffer can be mapped")
    src = read_source("core/src/bridge/gles_bridge.mm")
    metal = read_source("core/src/metal_gl.mm")
    disp = read_source("core/include/ios32/gl_dispatch.h")
    check("the whole-buffer map is answered, not refused",
          'sym == "_glMapBufferOES" || sym == "_glMapBuffer"' in src
          and "buffer mapping is not implemented" not in src, True)
    check("...and it asks the backend how big the buffer is",
          "glGetBufferParameteriv(target, GL_BUFFER_SIZE, &size)" in src, True)
    check("...once it has mapped it, for a write alone",
          ("void* host = glMapBufferOES(target, a.u());" in src, "#define glMapBufferOES ios32_glMapBufferOES" in disp),
          (True, True))
    check("...and the mapping is recorded so the unmap copies it back",
          "mapped_[bufferBoundTo(target)] = {block, host, static_cast<uint32_t>(size), GL_MAP_WRITE_BIT}" in src,
          True)
    check("the backend answers buffer parameters itself",
          "void ios32_glGetBufferParameteriv" in metal
          and "case GL_BUFFER_SIZE: *params = (GLint)b->size;" in metal, True)
    check("...and it is routed there rather than to the real driver",
          "#define glGetBufferParameteriv ios32_glGetBufferParameteriv" in disp, True)
    check("...and a guest that asks is answered too",
          'sym == "_glGetBufferParameteriv"' in src, True)


@tier("anywhere")
def check_two_buffers_are_mapped_at_once() -> None:
    """A mapping is remembered by its buffer, not by the target it was made through.

    Unity 5 maps the vertices and the indices of a batch one after the other,
    both through one target, and binds each again to flush and unmap it. The
    record of what block the guest writes through was kept by target, so the
    second map took the first's place: what was written through the first was
    never copied, every vertex was zero and the game was a black screen that
    drew sixteen times a frame. It showed once the context named
    GL_EXT_map_buffer_range, which is what sends the engine that way.

    A deletion ends a mapping without an unmap, and so does new storage in
    ES 3.0, so both let the guest's block go.
    """
    print("\ntwo buffers are mapped at once")
    src = read_source("core/src/bridge/gles_bridge.mm")
    metal = read_source("core/src/metal_gl.mm")
    check("a mapping is recorded under the buffer bound, by both spellings",
          (src.count("mapped_[bufferBoundTo(target)] = {"), "mapped_[target]" in src),
          (2, False))
    check("...and found there by the unmap, the flush and the question where it is",
          (src.count("mapped_.find(bufferBoundTo(target))"), "mapped_.find(target)" in src),
          (3, False))
    check("a deleted buffer's mapping is forgotten, and one given new storage",
          ("forgetMapping(heap, names[i]);" in src,
           "forgetMapping(heap, bufferBoundTo(t));" in src,
           "heap.free(it->second.guest);" in src), (True, True, True))
    data = metal[metal.index("void ios32_glBufferData("):]
    check("...which the backend, before ES 3.0, refuses a mapped one",
          "if (b.mapped) { setError(GL_INVALID_OPERATION); return; }" in data[:data.index("\n}\n")], True)
    diff = read_source("core/src/gl_diff.mm")
    case = diff[diff.index('cs.push_back({"map-two-buffers-at-once"'):]
    case = case[:case.index("true});")]
    check("gl_diff maps two buffers before it unmaps either, on both arms",
          case.index('"_glMapBufferRange"') < case.index('"_glUnmapBuffer"')
          and case.count("for (int i = 0; i < 2; ++i) {") == 2, True)


@tier("anywhere")
def check_the_texture_combiner_is_not_modulate() -> None:
    """GL_COMBINE is its own mode, with its sources and operands, on each unit.

    A guest may drive the ES 1.1 combiner for every sprite it draws. One's own
    calls, read back with IOS32_FFWATCH: GL_TEXTURE_ENV_MODE GL_COMBINE,
    GL_COMBINE_RGB over GL_REPLACE / GL_MODULATE / GL_INTERPOLATE, sources
    GL_TEXTURE / GL_CONSTANT / GL_PREVIOUS / GL_PRIMARY_COLOR and operands
    GL_SRC_COLOR / GL_SRC_ALPHA.

    The mode switch had four named cases and a default, and GL_COMBINE fell
    through the default into plain modulate with every operand discarded. So a
    draw that asked for "show the texture, do not consult the primary colour"
    got texture x primary colour instead -- and the primary colour there is a
    black left from the frame before, so every sprite came out a black
    silhouette, on the device as much as the simulator. The same shape as an
    earlier black movie, one mode along: a colour the guest never meant to be
    consulted, consulted.

    The whole environment is uniforms rather than variant bits -- a mode, three
    sources and three operands for each of colour and alpha is eleven integers
    against the several hundred variants spelling them out would need, and a
    guest changes them between draws. That is also what made room for a second
    texture unit instead of doubling the table for it.
    """
    print("\nthe texture combiner is not plain modulate")
    src = read_source("core/src/bridge/gles_bridge.mm")
    hdr = read_source("core/include/ios32/gles_bridge.h")
    modes = src[src.index("constexpr GLenum kEnvModes[] = {"):]
    order = re.search(r"enum FfTexEnv \{ kFfModulate = 0, (.*?) \};", src)
    check("GL_COMBINE is a mode of its own, and the six are in the order the shader numbers them",
          (re.findall(r"/\* GL_(\w+) \*/", modes[:modes.index(";")]), order and order.group(1).split(", ")),
          (["MODULATE", "REPLACE", "DECAL", "ADD", "COMBINE", "BLEND"],
           ["kFfReplace", "kFfDecal", "kFfAdd", "kFfCombine", "kFfBlend"]))
    check("...and a mode that is none is refused rather than drawn as another",
          "if (mode != std::end(kEnvModes)) unit.env = static_cast<int>(mode - std::begin(kEnvModes));\n"
          "                else raise(GL_INVALID_ENUM);" in src, True)
    check("the combiner's sources and operands are kept, per unit",
          all(n in hdr for n in ("combine_rgb", "combine_alpha", "src_rgb[3]",
                                 "src_alpha[3]", "op_rgb[3]", "op_alpha[3]",
                                 "env_color[4]")), True)
    check("...and glTexEnv records each of the four runs",
          all(n in src for n in ("kCombineRgb", "kCombineAlpha", "kSrc0Rgb",
                                 "kSrc0Alpha", "kOperand0Rgb", "kOperand0Alpha")),
          True)
    check("GL_TEXTURE_ENV_COLOR is taken from glTexEnvfv",
          "kTextureEnvColour" in src and "env_color[i] = std::min(std::max(c[i], 0.0f), 1.0f);" in src, True)
    # The shader does the combining, and the guest's three functions are there.
    check("the fragment shader combines rather than multiplies",
          "vec4 combArg(int src, int op" in src
          and "m == 0x1E01" in src          # REPLACE
          and "m == 0x8575" in src, True)   # INTERPOLATE
    # The numbers, and which way round they go. GL_PRIMARY_COLOR is 0x8577 and
    # GL_PREVIOUS is 0x8578, and this check asserted them the other way round
    # -- so it did not catch the swap, it held it in place. What made that
    # survive review twice is that the two are the same value on unit zero:
    # the chain starts at the primary colour, so `previous` *is* primary there
    # and a swap cancels. On unit one it does not. A screen that asks unit one
    # for COMBINE_RGB=REPLACE with SRC0_RGB=GL_PREVIOUS -- hand unit zero's
    # result through untouched -- got the primary colour, whose alpha is zero on
    # those quads. Every panel, button and label vanished and the 3D model
    # stayed, because the model is a one-unit draw.
    #
    # Spelled as the pairing rather than as two substrings, because the failure
    # mode is exactly that the two lines are each individually plausible.
    check("...and GL_PRIMARY_COLOR is 0x8577, GL_PREVIOUS 0x8578, not the reverse",
          "vec4 cprev, vec4 cprim" in src
          and "if (src == 0x8577) v = cprim;" in src
          and "else if (src == 0x8578) v = cprev;" in src, True)
    check("...and the unit's own defaults name GL_PREVIOUS by its own number",
          "int src_rgb[3] = {0x1702, 0x8578, 0x8576};" in hdr
          and "int src_alpha[3] = {0x1702, 0x8578, 0x8576};" in hdr, True)
    check("...and the parameters reach it as uniforms, not as variants",
          'glGetUniformLocation(prog, "u_src_rgb"), 3 * kU' in src
          and 'glGetUniformLocation(prog, "u_env_mode"), kU' in src, True)


@tier("anywhere")
def check_a_second_texture_unit_is_sampled() -> None:
    """ES 1.1's second texture unit has its own coordinates and environment.

    The combiner and the second unit are used by the same five staged apps and
    never separately -- they share an engine -- and the census finds
    GL_TEXTURE1 passed to glActiveTexture by apps outside the five as well.
    glClientActiveTexture was a no-op with a note saying only unit zero had
    coordinates, so a second set never arrived and whatever the guest layered
    on top was simply missing.

    The environment moving into uniforms is what paid for this: the mode used to
    be three bits of the variant, which two units would have made six -- sixty
    four shaders spelling out what eleven integers say. Instead one bit says
    there is a second unit at all, and the table got smaller rather than larger.

    Two units and no more, with one past them as a bin: a guest that walks
    glActiveTexture from GL_TEXTURE0 to GL_TEXTURE7 turning arrays off is the
    common idiom, and clamping those onto unit one would have turned unit one's
    array off with them.
    """
    print("\na second texture unit is sampled")
    src = read_source("core/src/bridge/gles_bridge.mm")
    hdr = read_source("core/include/ios32/gles_bridge.h")
    check("there are two units, and a bin past them",
          "kTexUnits = 2" in hdr and "TexUnit unit[kTexUnits + 1];" in hdr, True)
    check("glActiveTexture and glClientActiveTexture choose one",
          "ff_.active_unit =" in src and "ff_.client_unit =" in src
          and "only texture unit 0 has coordinates" not in src, True)
    check("...and a unit past the last one lands in the bin",
          "? FixedFunction::kTexUnits" in src, True)
    check("the second unit's coordinates are their own array",
          "ClientArray array_[8];" in hdr and "array_on[8]" in hdr
          and 'glBindAttribLocation(prog, 6, "a_texcoord1");' in src, True)
    check("...chosen by the client unit rather than always attribute one",
          "ff_.client_unit == 0   ? 1" in src, True)
    check("the shader samples each unit and chains them",
          "for (int u = 0; u < units; ++u)" in src
          and "u_texture1" in src and "v_texcoord1" in src, True)
    check("...with the previous unit's result as the next one's GL_PREVIOUS",
          "vec4 cp = c;" in src, True)
    check("a second unit counts only with a texture and coordinates",
          "ff_.unit[1].enabled && ff_.array_on[6]" in src, True)
    check("the environment left the variant, so the unit fits in one bit",
          "(two_units ? 4 : 0) | (skinned ? 8 : 0)" in src
          and "(variant & 4) ? 2 : 1" in src, True)
    check("...and the count is what glGetIntegerv now says",
          "case kMaxTextureUnits: return one(FixedFunction::kTexUnits);" in src, True)
    # The level-of-detail bias arrives on its own target, not the environment's,
    # and is a filtering hint rather than a combiner -- but it belongs to the
    # unit, and GLSL ES 1.00's fragment stage takes it as texture2D's third
    # argument. Several of the staged apps set it.
    check("the texture LOD bias is taken and applied",
          "kFilterControl = 0x8500, kLodBias = 0x8501" in src
          and "lod_bias" in hdr
          and "u_lod_bias[" in src, True)
    # ES 1.1 gives each texture unit its own texture matrix stack, selected by
    # glActiveTexture, and this had one stack for both. A guest tells the two
    # apart when it points unit one's coordinate array at the vertex *positions*
    # -- three floats, same stride as the rest of the vertex -- and hands unit
    # one the matrix that turns a position into a mask coordinate. With one
    # stack that matrix landed on unit zero and unit one got none, so unit one
    # sampled model-space positions hundreds of units outside the [0,1] a
    # clamped mask has anything in. Its alpha is PREVIOUS.a * TEXTURE.a, so
    # every screen drawn that way composited against zero and vanished, leaving
    # only the 3D model -- a one-unit draw.
    check("each texture unit has a matrix stack of its own",
          "kStacks = 2 + kTexUnits + 1" in hdr
          and "kTexStack0 = 2" in hdr
          and "float stack[kStacks][kDepth][16]" in hdr, True)
    check("...chosen by the active unit, not by the mode alone",
          "int ffStack() const" in hdr
          and "FixedFunction::kTexStack0 + ff_.active_unit" in hdr, True)
    check("...and glPushMatrix and glPopMatrix move that one",
          "const int which = ffStack();" in src
          and "int& top = ff_.top[ffStack()];\n        if (top > 0) {\n            --top;" in src,
          True)
    check("...and the second unit's coordinate goes through it",
          '"  v_texcoord1 = (u_texmtx1 * vec4(a_texcoord1, 1.0)).xy;' in src
          and '"attribute vec3 a_texcoord1;' in src, True)


@tier("anywhere")
def check_a_cube_map_is_its_own_binding() -> None:
    """A texture unit holds a 2D texture and a cube map, and the sampler picks.

    The last of the GL surface the census named and the only one left a family
    rather than a line: six staged apps bind GL_TEXTURE_CUBE_MAP and two upload
    faces through it. glBindTexture answered `only GL_TEXTURE_2D is
    implemented` and returned, which is worse than refusing: the binding was
    dropped on the floor and the face uploads that followed went into whichever
    *2D* texture the unit happened to be holding. A cube map nobody drew cost
    an atlas somebody did.

    Three separate claims, and each is a way to get it wrong:

    * The binding. A unit has one texture per target, so a cube map does not
      displace the 2D texture, and a draw's sampler2D still reads the one that
      was there. Which means two arrays, not one.
    * The allocation. Six faces are six slices of one texture, so a face names
      a slice and only a change of shape makes a new allocation. Anything that
      re-makes the texture for one face -- the orphan, the rename, a sized-but-
      empty re-specification -- throws the other five away. A guest can
      declare all six with null pixels before filling any, so that is not a
      corner case.
    * The type. In Metal a texturecube and a texture2d are different types, and
      the stand-in bound where a sampler has nothing behind it has to match the
      one the pipeline declared -- otherwise the draw is not wrong, it is
      refused.
    """
    print("\na cube map is its own binding")
    src = read_source("core/src/metal_gl.mm")
    glsl = read_source("core/src/glsl_msl.cpp")
    hdr = read_source("core/include/ios32/glsl_msl.h")
    check("the unit holds a cube map beside its 2D texture",
          "GLuint unit_cube[16]" in src, True)
    check("...and glBindTexture no longer drops the target on the floor",
          "only GL_TEXTURE_2D is implemented" not in src, True)
    check("a face is a slice of one six-slice texture",
          "textureCubeDescriptorWithPixelFormat" in src
          and "destinationSlice:slice" in src, True)
    check("...so nothing that re-makes the texture runs for one face",
          "!t.cube && !t.external && level == 0" in src and "!cube && !ends_a_chain && level == 0 && t->tex" in src,
          True)
    check("the translator says which kind of sampler a uniform is",
          ("bool is_cube" in hdr, "u.is_cube = from.is_cube;" in glsl,
           "pub enum Texture {\n    Flat,\n    Cube," in rust_glsl("lib.rs"),
           'b"samplerCube" => Type::Sampler(Sampler::Cube),' in rust_glsl("types.rs")
           and 'Sampler::Cube => Texture::Cube,' in rust_glsl("types.rs"),
           "is_cube: texture == Texture::Cube," in (ROOT / "rust/crates/ios32-core/src/glsl.rs").read_text(),
           "bool is_cube;" in read_source("core/include/ios32/rust/glsl.h")), (True,) * 6)
    check("...and the draw resolves each sampler against its own target",
          "Tex* t = unitTexture(ctx, unit, u.is_cube);" in src, True)
    check("an empty cube sampler gets a cube-shaped stand-in",
          "incompleteTexture(u.is_cube)" in src
          and "t->cube != u.is_cube" in src, True)
    check("a cube map has an image only once all six faces do",
          "t->faces == 0x3f" in src or "it->second.faces == 0x3f" in src, True)


@tier("anywhere")
def check_an_array_uniform_is_reported_with_its_first_index() -> None:
    """glGetActiveUniform names an array uniform "name[0]", as iOS's drivers did.

    Unity's player asks each active uniform's name and size, and takes a
    uniform of more than one element whose name does not end in "[0]" for
    "GLSL: unsupported array parameter" -- it is never looked up and never set.
    The Metal path gave the bare name, so every light array a Unity shader
    declares (unity_LightColor, unity_LightPosition, unity_WorldToShadow, ...)
    went unset. An array of one element is named so as well.
    """
    print("\nan array uniform is reported with its first index")
    gl = read_source("core/src/metal_gl.mm")
    name = gl[gl.index("static std::string reportedUniformName(const GlslUniform& u) {"):]
    name = name[:name.index("\n}\n")]
    check("an array's name has [0] after it, anything else its own",
          'return u.is_array ? u.name + "[0]" : u.name;' in name, True)
    active = gl[gl.index("void ios32_glGetActiveUniform("):]
    active = active[:active.index("\n}\n")]
    check("glGetActiveUniform gives that name, and the size is how many elements are listed",
          ("copyString(reportedUniformName(u), bufSize, length, name);" in active,
           "if (size) *size = u.listed;" in active),
          (True, True))
    longest = gl[gl.index("case GL_ACTIVE_UNIFORM_MAX_LENGTH: {"):]
    longest = longest[:longest.index("break;")]
    check("...and the longest name an app sizes its buffer by counts the suffix",
          "reportedUniformName(u).size() + 1" in longest, True)
    loc = gl[gl.index("GLint ios32_glGetUniformLocation("):]
    loc = loc[:loc.index("\n}\n")]
    check("the location is found by the name with or without it",
          ("const std::string_view rest = want.substr(u.name.size());" in loc, "if (!rest.empty()) {" in loc),
          (True, True))

    # Unity's own test (its player's GLSL reflection): an array is a size above
    # one or a name ending in [0], and only the second kind is supported.
    def unity(name: str, size: int) -> str:
        bracket = len(name) >= 4 and name.endswith("[0]")
        if not (size > 1 or bracket):
            return name
        return name[:-3] if bracket else "unsupported"
    def reported(base: str, n: int) -> str:
        return base + "[0]" if n > 1 else base
    check("Unity reads the light arrays back by their names, and a plain uniform as it is",
          (unity(reported("unity_LightColor", 8), 8), unity(reported("_Color", 1), 1),
           unity("unity_LightColor", 8)),
          ("unity_LightColor", "_Color", "unsupported"))


@tier("mac")
def check_an_attribute_nothing_reads_has_no_location() -> None:
    """glGetAttribLocation answers -1 for an attribute the vertex stage never
    reads, and the active list leaves it out, as a device's driver did.

    An engine may work out which vertex streams a shader needs by asking the
    location of each name it knows, and refuse to draw a mesh that lacks one of
    them with that shader. Told a location for every attribute a shader
    declared, it took a shader that reads three of the six it declares to need
    all six, and drew every mesh with its error shader.
    """
    print("\nan attribute nothing reads has no location")
    if not GLSLC.exists():
        check("glslc is built", False, True)
        return
    with tempfile.TemporaryDirectory() as tmp:
        t = Path(tmp)
        (t / "vs.glsl").write_text(
            "attribute vec4 a_pos;\n"
            "attribute vec3 a_unused;\n"
            "attribute vec2 a_uv;\n"
            "varying vec2 v_uv;\n"
            "vec2 turned(vec2 uv) { return uv.yx; }\n"
            "void main() { v_uv = turned(a_uv); gl_Position = a_pos; }\n")
        (t / "fs.glsl").write_text(
            "precision mediump float;\nvarying vec2 v_uv;\n"
            "void main() { gl_FragColor = vec4(v_uv, 0.0, 1.0); }\n")
        r = subprocess.run([str(GLSLC), str(t / "vs.glsl"), str(t / "fs.glsl")],
                           capture_output=True, text=True)
        told = {m[1]: (int(m[2]), m[3] or "") for m in re.finditer(
            r"attribute (\S+)\s+location (\d+), \d+ components(, not read)?", r.stderr)}
        check("the translator says which attributes the vertex stage reads",
              (r.returncode, told),
              (0, {"a_pos": (0, ""), "a_unused": (1, ", not read"), "a_uv": (2, "")}))
        check("...and the vertex input still has all three, at the same indices",
              ("a_unused [[attribute(1)]];" in r.stdout, "a_uv [[attribute(2)]];" in r.stdout),
              (True, True))
    gl = read_source("core/src/metal_gl.mm")
    active = gl[gl.index("static bool attributeIsActive(const GlslAttribute& a) {"):]
    active = active[:active.index("\n}\n")]
    check("an attribute is active when the stage reads it, unless the switch is off",
          ('getenv("IOS32_ACTIVE_ATTRIBS")' in active, "return a.active || every;" in active),
          (True, True))
    loc = gl[gl.index("GLint ios32_glGetAttribLocation("):]
    loc = loc[:loc.index("\n}\n")]
    check("glGetAttribLocation answers -1 for one that is not",
          "if (a.name == name) return attributeIsActive(a) ? a.index : -1;" in loc, True)
    get = gl[gl.index("void ios32_glGetActiveAttrib("):]
    get = get[:get.index("\n}\n")]
    count = gl[gl.index("case GL_ACTIVE_ATTRIBUTES: {"):]
    count = count[:count.index("break;")]
    longest = gl[gl.index("case GL_ACTIVE_ATTRIBUTE_MAX_LENGTH: {"):]
    longest = longest[:longest.index("break;")]
    check("glGetActiveAttrib, the count and the longest name go by the active ones",
          ("activeAttribute(it->second.t, index)" in get,
           "n += attributeIsActive(a);" in count, "if (attributeIsActive(a))" in longest),
          (True, True, True))
    check("the switch is documented",
          "`IOS32_ACTIVE_ATTRIBS=0`" in (ROOT / "docs/debugging.md").read_text(), True)


@tier("anywhere")
def check_a_resolve_into_a_texture_is_drawn() -> None:
    """A resolve between framebuffers that differ in format or row order is drawn, not refused.

    The multisampled renderbuffer is made like the drawable: BGRA8, rows from
    the top. An engine that renders at a size of its own resolves it into a
    framebuffer whose colour is a texture -- RGBA8, rows in GL's order -- and
    draws that texture onto the screen. The two are the same size. The resolve
    was a blit or nothing, and refused the pair for its formats; a blit would
    have put the picture in upside down besides. Nothing reached the texture
    and the screen was black.

    Same size, same format and same row order is the blit it was. Anything
    else of the same size is copyByDraw: a pass of its own with the shader in
    ios32/metal_resolve_copy.h, turned over when the row orders differ. Two
    sizes are still refused. Metal's drawable cannot be made in m32run, so
    the source is read; what the shader writes is asked of a GPU in
    check_a_resolve_copy_converts_and_turns_over_on_the_gpu.
    """
    print("\na resolve into a texture is drawn")
    src = read_source("core/src/metal_gl.mm")
    fn = src[src.index("void ios32_glResolveMultisampleFramebufferAPPLE(void) {"):]
    fn = fn[:fn.index("\n}\n")]
    # Before: one refusal, "differ in size or format", with the format in it.
    check("only a difference in size is refused outright",
          ("if (!dst || dst.width != src.width || dst.height != src.height) {" in fn,
           'once("a multisample resolve between two framebuffers that differ in size");' in fn,
           "differ in size or format" in fn),
          (True, True, False))
    check("each side's row order is known: the read renderbuffer's own, the draw target's",
          ("src_top_down = r->second.top_down;" in fn,
           "const bool dst_top_down = s.rt_default || s.rt_top_down;" in fn),
          (True, True))
    blit = "if (dst.pixelFormat == src.pixelFormat && src_top_down == dst_top_down) {"
    draw = "} else if (!copyByDraw(src, dst, src_top_down != dst_top_down)) {"
    check("the same format and order is the blit, anything else is drawn, turned over "
          "where the orders differ",
          (blit in fn and fn.index(blit) < fn.index("blitTexture(src, dst);")
           < fn.index(draw) if draw in fn else False,
           fn.count("blitTexture(src, dst);")),
          (True, 1))
    # A copy into a texture goes on the frame's command buffer too. Before, a
    # frame was taken only for the drawable. Into a texture with no drawable
    # to be had, the frame is one with none: see
    # check_a_framebuffer_of_the_guests_draws_with_no_drawable.
    check("a frame is taken whichever the draw side is, after the open pass is ended",
          ("if (!ensureFrameForTarget()) return;" in fn,
           "if (s.rt_default && !ensureFrame()) return;" in fn,
           fn.index("endEncoder();") < fn.index("ensureFrameForTarget()")),
          (True, False, True))
    copy = src[src.index("bool copyByDraw(id<MTLTexture> from, id<MTLTexture> to, bool flip) {"):] \
        if "bool copyByDraw(" in src else ""
    copy = copy[:copy.index("\n}\n")] if copy else ""
    check("the copy is a pass of its own on the frame's command buffer, ended before it returns",
          ("if (!from || !to || !s.cmd || s.enc) return false;" in copy,
           "[s.cmd renderCommandEncoderWithDescriptor:rp];" in copy,
           copy.count("[enc endEncoding];"), "s.enc =" in copy,
           "rp.depthAttachment" in copy),
          (True, True, 1, False, False))
    check("...through a pipeline of the destination's format, and refused where there is none",
          ("resolveCopyPipelineFor(to.pixelFormat, flip);" in copy,
           "if (!ps) return false;" in copy,
           "s.resolve_copy_pipelines[key] = ps;" in src,
           "std::map<std::pair<MTLPixelFormat, bool>, id<MTLRenderPipelineState>> "
           "resolve_copy_pipelines;" in src),
          (True, True, True, True))
    header = ROOT / "core/include/ios32/metal_resolve_copy.h"
    tool = ROOT / "tools/resolve_copy_check.mm"
    check("...with the shader the GPU check is given",
          (header.exists(), '#include "ios32/metal_resolve_copy.h"' in src,
           "newLibraryWithSource:@(kResolveCopyMsl)" in src,
           tool.exists() and "newLibraryWithSource:@(ios32::kResolveCopyMsl)" in tool.read_text()),
          (True, True, True, True))


@tier("mac")
def check_a_resolve_copy_converts_and_turns_over_on_the_gpu() -> None:
    """The shader a resolve is drawn with, run on this machine's GPU and read back.

    m32run has no Metal device, so tools/resolve_copy_check.mm gives the
    shader in ios32/metal_resolve_copy.h the pass copyByDraw gives it: a BGRA8
    source whose first row is red and last row blue, with one texel of four
    different channels in between, drawn into an RGBA8 texture once with each
    fragment. The channels arrive where they were -- a copy of the bytes would
    exchange red and blue -- the plain fragment keeps the rows, and the other
    turns them over without moving a column.
    """
    print("\na resolve copy converts the format and turns the rows over, on the GPU")
    if not RESOLVE_COPY_CHECK.exists():
        check("resolve_copy_check is built", False, True)
        return
    r = subprocess.run([str(RESOLVE_COPY_CHECK)], capture_output=True, text=True)
    if r.returncode == 2:
        print(f"  skipped: {r.stdout.strip()}")
        return
    check("the two copies ran", (r.returncode, r.stderr.strip()), (0, ""))
    got = dict(line.split(": ") for line in r.stdout.splitlines() if ": " in line)

    def texel(name: str):
        return tuple(int(v) for v in got.get(name, "").split())

    red, blue, odd, none = (255, 0, 0, 255), (0, 0, 255, 255), (10, 20, 30, 40), (0, 0, 0, 0)
    check("rows kept: BGRA8 red in row 0 is RGBA8 red in row 0, and blue stays last",
          (texel("rows kept, row 0"), texel("rows kept, row 0, last column"),
           texel("rows kept, last row")), (red, red, blue))
    check("...and a texel keeps its row, its column and its four channels",
          (texel("rows kept, row 1, column 1"), texel("rows kept, row 2, column 1"),
           texel("rows kept, row 2, column 0")), (odd, none, none))
    check("rows turned over: the last row is first and the first last",
          (texel("rows turned over, row 0"), texel("rows turned over, row 0, last column"),
           texel("rows turned over, last row")), (blue, blue, red))
    check("...and row 1 is row 2, in the same column",
          (texel("rows turned over, row 1, column 1"), texel("rows turned over, row 2, column 1"),
           texel("rows turned over, row 2, column 0")), (none, odd, none))


@tier("anywhere")
def check_a_multisample_resolve_copies() -> None:
    """GL_APPLE_framebuffer_multisample's resolve copies into the draw framebuffer.

    The storage is one sample on Metal, and the resolve had been left as
    nothing on the grounds that one sample has nothing to resolve -- which
    forgot that the multisampled framebuffer and the drawable's are two.
    A guest that draws every frame into the first presented the second:
    hundreds of frames and thousands of draws of black. The read binding is kept apart from the
    draw one, the storage is in the drawable's format, and the resolve is a
    blit from one to the other; glReadPixels reads the read binding. Where
    the two differ in format or row order the copy is drawn instead:
    check_a_resolve_into_a_texture_is_drawn.
    """
    print("\na multisample resolve copies")
    src = read_source("core/src/metal_gl.mm")
    fn = src[src.index("void ios32_glResolveMultisampleFramebufferAPPLE(void) {"):]
    fn = fn[:fn.index("\n}\n")]
    check("the resolve blits the read framebuffer's colour into the draw target",
          ("const GLuint read = C().read_fbo;" in fn,
           "id<MTLTexture> dst = s.rt_default ? s.drawable.texture : s.rt_color;" in fn,
           "blitTexture(src, dst);" in fn,
           "s.drawable_touched = true;" in fn), (True, True, True, True))
    bind = src[src.index("void ios32_glBindFramebuffer(GLenum target, GLuint framebuffer) {"):][:900]
    check("...the read binding is set apart from the draw one",
          ("if (target != GL_DRAW_FRAMEBUFFER) C().read_fbo = framebuffer;" in bind,
           "if (target == GL_READ_FRAMEBUFFER) return;" in bind), (True, True))
    check("...and the multisample storage is in the drawable's format",
          "g_storage_like_drawable && s.layer ? s.layer.pixelFormat : MTLPixelFormatRGBA8Unorm" in src,
          True)
    # And the drawable's way up: drawn in GL's order -- every other texture
    # attachment's -- the copy reached the screen upside down.
    check("...and drawn the drawable's way up, so the copy lands right",
          ("S().renderbuffers[C().bound_rbo].top_down = true;" in src,
           "if (s.rt_top_down) {" in src,
           "GLint top = s.rt_top_down ? th - (y + h) : y;" in src,
           "if (!s.rt_top_down)\n        wind =" in src,
           src.count("const bool bottom_up = S().rt_top_down;")), (True, True, True, True, 2))
    gl = read_source("core/src/bridge/gles_bridge.mm")
    check("...and the bridge sends both there",
          ("ios32_glResolveMultisampleFramebufferAPPLE();" in gl,
           "ios32_glRenderbufferStorageMultisampleAPPLE(t, samples, f, w, h);" in gl), (True, True))


@tier("anywhere")
def check_two_switches_for_two_normals() -> None:
    """GL_NORMALIZE and GL_RESCALE_NORMAL are separate state.

    They ask for the same thing -- rescale is normalize's cheap approximation
    -- so the shader does one thing for either. What they are not is one
    switch: a guest turns one on and the other off in the same breath, and one
    flag for both meant the disable undid the enable. A guest that does
    exactly that, enabling GL_NORMALIZE and disabling GL_RESCALE_NORMAL in
    every frame, and whose normals arrive about an eighth of unit length,
    was lit by the scene ambient alone with renormalisation off and came out
    dark grey where a 32-bit phone draws it white.

    And it is a uniform rather than something compiled in. A guest that toggles
    it per draw flushes the whole program table each way: 3325 programs and
    9974 pipelines for a screen that needs three.
    """
    print("\nGL_NORMALIZE and GL_RESCALE_NORMAL are two switches")
    src = read_source("core/src/bridge/gles_bridge.mm")
    hdr = read_source("core/include/ios32/gles_bridge.h")
    check("each has its own flag",
          "ff_.normalize : ff_.rescale_normal" in src, True)
    check("...and either one asks for the same thing",
          "ff_.normalize || ff_.rescale_normal" in hdr, True)
    check("...answered apart, because glIsEnabled is asked about one of them",
          "case 0x0BA1 /* GL_NORMALIZE */: return s.normalize ? 1 : 0;" in src
          and "case 0x803A /* GL_RESCALE_NORMAL */: return s.rescale_normal ? 1 : 0;" in src
          and "s.normalize = ff_.normalize;" in src
          and "s.rescale_normal = ff_.rescale_normal;" in src, True)
    # A uniform, not a rebuild: nothing compares it against what the programs
    # were built under any more, and the shader reads it.
    check("...and it is a uniform, so a toggle does not rebuild the table",
          "built_normalize" not in src and "built_normalize" not in hdr
          and "u_normalise" in src, True)


_NORMAL_MATRIX_MAIN = r"""
#include <cstdio>
#include "ios32/glk_effect.h"

// How far the normal matrix of `m` is from keeping every normal's product with
// every direction of the model, which is what makes it that matrix.
static void say(const char* what, const float (&m)[16]) {
    float n[9], worst = 0;
    ios32::glkNormalMatrix(m, n);
    for (int normal = 0; normal < 3; ++normal)
        for (int along = 0; along < 3; ++along) {
            float dot = 0;
            for (int r = 0; r < 3; ++r) dot += n[3 * normal + r] * m[4 * along + r];
            worst = std::fmax(worst, std::fabs(dot - (normal == along ? 1.0f : 0.0f)));
        }
    printf("%s: %s\n", what, worst < 1e-5f ? "kept" : "not kept");
}

int main() {
    // Column by column, as GL has them.
    say("at rest", {1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, -25, 1});
    say("a quarter turn about x", {1, 0, 0, 0, 0, 0, 1, 0, 0, -1, 0, 0, 0, 0, -25, 1});
    say("a quarter turn, mirrored", {-1, 0, 0, 0, 0, 0, 1, 0, 0, -1, 0, 0, 0, 0, -25, 1});
    say("a turn, longer one way", {1.6f, 1.2f, 0, 0, -0.3f, 0.4f, 0, 0, 0, 0, 3, 0, 5, 6, 7, 1});
    say("sheared", {1, 0, 0, 0, 0.5f, 1, 0, 0, 0.25f, 2, 1, 0, 0, 0, 0, 1});
}
"""


@tier("mac")
def check_a_turned_models_normals_turn_with_it() -> None:
    """ES 1.1's lighting takes a normal to the eye by the inverse transpose of the modelview.

    It took it by the inverse, which is the same for a model that is not turned
    and turns the normals of one that is the other way. A game whose ground was
    turned a quarter to face the camera had its light behind it, and all of it
    was as dark as the scene's ambient alone. GLKit's effect had the right one,
    and there is one now.
    """
    print("\na turned model's normals turn with it")
    with tempfile.TemporaryDirectory() as d:
        program = Path(d) / "normal.cpp"
        program.write_text(_NORMAL_MATRIX_MAIN)
        exe = Path(d) / "normal"
        built = subprocess.run(["xcrun", "clang++", "-std=c++17", f"-I{ROOT / 'core/include'}", "-o", str(exe),
                                str(program)], capture_output=True, text=True)
        check("the matrix builds for the host", (built.returncode, built.stderr.strip()[-600:]), (0, ""))
        if built.returncode != 0:
            return
        out = subprocess.run([str(exe)], capture_output=True, text=True).stdout
    check("a normal's product with every direction of the model is kept", dict(re.findall(r"^(.+): (.+)$", out, re.M)),
          {"at rest": "kept", "a quarter turn about x": "kept", "a quarter turn, mirrored": "kept",
           "a turn, longer one way": "kept", "sheared": "kept"})
    src = read_source("core/src/bridge/gles_bridge.mm")
    send = src[src.index('if (lit) {\n        GLuint prog = ff_.program[variant];'):]
    send = send[:send.index('"u_mat_ambient"')]
    check("and it is the one ES 1.1's lighting sends",
          ("glkNormalMatrix(mv, nm);" in send, '"u_normal_matrix"), 1,' in send, "NormalMatrix(const float" in src),
          (True, True, False))


@tier("mac")
def check_es_1_1s_lights_light_what_faces_them() -> None:
    """A square drawn on the GPU under ES 1.1's own lighting is as bright as GL's equation makes it.

    The scene's light is 0.2, the material takes 0.2 of what is ambient and 0.8
    of what is not, and a light is white with half as much ambient: 36 of 255
    for a square a light is behind, 240 for one that faces it. A model turned a
    quarter to a light above it came out as one turned from it, and one turned
    from it as if it faced it, while its normals were taken to the eye by the
    inverse of the modelview and not by its transpose.
    """
    print("\nES 1.1's lights light what faces them, on the GPU")
    if not _metal_gl_check_is_fresh():
        return
    _hold_metal_gl_to("lights", {
        "no light": "10", "faced": "240", "faced, an array of normals": "240", "from behind": "36",
        "the second light alone": "240", "turned to the light above": "240", "turned from it": "36",
        "turned a third of the way": "212", "half faced": "180", "half faced, with a cone that looks away": "180",
        "in a cone": "234"}, "each GL's own equation")


@tier("anywhere")
def check_a_relinked_program_reuses_its_compile() -> None:
    """A program linked again from the same source is not compiled again.

    An engine may relink about twelve programs a second, and each link was a
    Metal compile: seven hundred in a minute, on the thread that draws its
    frames. A GL driver kept a cache for exactly this.
    """
    print("\na relinked program reuses its compile")
    src = read_source("core/src/metal_gl.mm")
    body = src[src.index("id<MTLLibrary> compileProgram(Prog& p, std::string* err) {"):]
    body = body[:body.index("\n}\n")]
    check("compiled libraries are kept by their translated source, bounded",
          ("compiled.find(p.t.msl)" in body, "compiled.emplace(p.t.msl, [lib retain]);" in body,
           "compiled.size() >= 512" in body), (True, True, True))


@tier("mac")
def check_the_shader_preprocessor_evaluates_expressions() -> None:
    """A #if the translator used to refuse, and a helper it used to forbid.

    Corona wraps every one of its shaders in one template, and that template
    gates its mask uniforms, varyings and sampling on `#if MASK_COUNT > 0` --
    with `#define MASK_COUNT 0` prepended by its runtime. The preprocessor here
    accepted only 0, 1, defined(X), !defined(X) and a bare macro name, so a
    relational operator was refused and **no Corona shader could translate at
    all**. Every program failed to link on it, every draw was dropped for
    `noprog`, and a Corona app was black under Metal while drawing perfectly
    under the GL backend one flag away.

    Behind it was a second refusal: a helper function that reads a varying or
    an attribute was rejected with "move that into main()". That is exactly
    Corona's architecture -- the template's main() calls FragmentKernel and
    VertexKernel in the app's own kernel, and the default FragmentKernel reads
    v_ColorScale. Fixing only the first gets you a different refusal and still
    no programs.

    The evaluator is a real recursive-descent one over the preprocessor's own
    grammar, and anything it still cannot parse is refused with the same
    message as before: guessing is worse than refusing, which is the position
    this file already took.

    Measured: 0 translation failures, 3 programs, 3 pipelines, 1415 draws,
    noprog 0 -- and the app draws its title screen.
    """
    print("\nthe shader preprocessor evaluates expressions")
    pre = rust_glsl("preprocess.rs")
    cursor = pre[pre.index("impl Cursor<'_> {"):]
    check("the #if evaluator is a grammar and not a table of special cases, a cursor's, with a relational "
          "and a conditional level; it refuses the one division that overflows, and a directive inside a "
          "skipped group is skipped, not evaluated",
          ([f for f in ("cond", "conditional", "or", "and", "bit_or", "bit_xor", "bit_and", "eq", "rel",
                        "shift", "add", "mul", "unary", "primary")
            if f"    fn {f}(&mut self) -> R<i64> {{" not in cursor],
           "if r == 0 || (v == i64::MIN && r == -1) {" in cursor,
           "let take = groups.taking() && self.eval_if(t, lineno)?;" in pre),
          ([], True, True))
    check("...a helper may read a varying or an attribute, being handed the same struct main() holds",
          ('Stage::Fragment => put(", thread Ios32Varying& _in", ", _in"),' in rust_glsl("functions.rs"),
           [n for n in ("emit.rs", "functions.rs", "lib.rs") if "move that into main()" in rust_glsl(n)]),
          (True, []))

    # The corpus this file is checked against must not move. Run here rather
    # than trusted: the whole claim is that a wider evaluator changes nothing
    # for the shaders that already translated.
    import subprocess, itertools
    glslc = ROOT / "build/glslc"
    shaders = sorted((ROOT / "tests/shaders").glob("*_vs.glsl"))
    frags = sorted((ROOT / "tests/shaders").glob("*_fs.glsl"))
    if glslc.exists() and shaders and frags:
        ok = 0
        for v, f in itertools.product(shaders, frags):
            r = subprocess.run([str(glslc), str(v), str(f)],
                               capture_output=True, text=True)
            if r.returncode == 0:
                ok += 1
        check("every shader pair in the corpus still translates",
              ok, len(shaders) * len(frags))

        # An #if or #elif whose expression begins with the letters "elif" is
        # read whole. Both translators took them off it, so that `#if
        # elifant` was `#if ant`, which nothing defines, and the group with
        # main() in it was dropped.
        import tempfile as _tmp_elif
        with _tmp_elif.TemporaryDirectory() as d:
            fs = Path(d) / "elif_fs.glsl"
            fs.write_text("#define elifant 1\n#define elifbat 2\nprecision mediump float;\nuniform vec4 w;\n"
                          "#if elifant\nvec4 tint() { return w; }\n#endif\n"
                          "#if 0\n#elif elifbat == 2\nvoid main() { gl_FragColor = tint(); }\n#endif\n")
            said = subprocess.run([str(glslc), str(shaders[0]), str(fs)], capture_output=True,
                                  text=True).returncode
        check("an #if and an #elif whose expressions begin with elif are read whole", said, 0)


@tier("anywhere")
def check_the_current_context_is_the_guests() -> None:
    """+[EAGLContext setCurrentContext:] is the guest thread's choice, not the
    host thread's.

    The two are not the same thing here. A guest thread is run by whatever host
    thread the pump or a queue hands it, and a guest queue's blocks are carried
    by a fresh host thread every time -- a camera filter that is one block per
    frame found the record cold on the first GL call of every frame. What
    answered then was the fallback: the last context made current anywhere,
    which in a frame GPUImage was drawing is Unity's.

    Keyed by the guest's own identity it survives the move. The fallback stays
    for the case it was written for -- a guest that sets its context on the
    main thread and uploads from another -- because a guest that never made one
    current draws nothing on the hardware either.
    """
    print("\nthe current context is the guest's")
    src = read_source("core/src/metal_gl.mm")
    hdr = read_source("core/include/ios32/objc_bridge.h")
    # The key is taken into a local first now, because the census line beside
    # the write names it too; what this asks is unchanged -- that the key is
    # the guest's identity and not the host thread's.
    check("the record is keyed by the guest context, not the host thread",
          "std::map<uint32_t, const void*> g_context_of_guest;" in src
          and "const uint32_t guest = guestKey();" in src
          and "g_context_of_guest[guest] = ctx;" in src
          and "thread_local const void* t_current_context" not in src, True)
    check("...which the bridge answers cheaply",
          "uint32_t guestContextId() const { return contextId(); }" in hdr, True)
    check("...and a guest that never made one current still falls back",
          "it != g_context_of_guest.end() ? it->second : g_last_context;" in src,
          True)
    # Both of the ways a context can stop being current have to reach every
    # host thread's cache, and a generation is the only way to do that.
    check("...and a context that goes takes every cache of it with it",
          "g_context_gen.fetch_add(1, std::memory_order_relaxed);" in src
          and "g_context_of_guest.clear();" in src, True)
    # And setCurrentContext:nil is an unbinding, not a binding to nothing.
    #
    # +currentContext answers nil for a guest that has not made one current,
    # which is what a device answers and what lets a library's `if (current !=
    # mine)` guard fire at all. The cost of that answer is that a guest which
    # saves and restores gets nil back and hands it here -- and a nil recorded
    # as this guest's context is g_contexts[nullptr]: an empty GlContext, no
    # program, no framebuffer, no bindings, every draw after it lost.
    note = src[src.index("void noteCurrentContext("):]
    note = note[:note.index("\n}\n")]
    check("...and setCurrentContext:nil forgets rather than records a nil",
          "if (!ctx) {" in note and "g_context_of_guest.erase(guest);" in note,
          True)
    check("...leaving the last real context as what a guest without one gets",
          note.index("g_context_of_guest.erase(guest);")
          < note.index("g_last_context = ctx;"), True)


@tier("anywhere")
def check_the_framebuffer_binding_is_the_contexts() -> None:
    """Which framebuffer is bound is a choice each context makes for itself.

    A sharegroup shares the framebuffer *objects*; the binding is not one of
    them, any more than the texture bindings beside it are. It was in the
    global state, so with two contexts drawing there was one binding for both:
    whichever bound last decided where both of them drew.

    A guest can have two. Unity's draws the game; GPUImage's draws each camera
    frame into a texture of its own and reads it back for an AR tracker. The
    readback came back empty about as often as not -- the filter's quad had
    gone into Unity's pass and the texture kept the clear it began with -- and
    the engine, reading that texture, reported every frame as a duplicate of
    the last.

    The encoder is the other half. A pass is one attachment from beginning to
    end, so a context whose target is not the open pass's gets a pass of its
    own; reusing the open one unasked is how the filter's draws reached the
    screen instead of the texture. glBindFramebuffer already ended the pass
    when the *binding* changed; this is the case where the binding did not
    change and the context did.

    Measured on the simulator: before, one hash for every readback in a run --
    all zeroes. After, a different hash every time, with the stand-in camera's
    pattern in the first pixel, and not one duplicate reported by the engine.
    """
    print("\nthe framebuffer binding is the context's")
    src = read_source("core/src/metal_gl.mm")
    context = src[src.index("struct GlContext {"):]
    context = context[:context.index("\n};\n")]
    check("the binding lives with the context, not with the sharegroup",
          "    GLuint bound_fbo = 0;\n" in context and "    GLuint read_fbo = 0;\n" in context
          and "    GLuint unit_texture[16] = {0};" in context
          and "s.bound_fbo" not in src and "s.read_fbo" not in src, True)
    check("...and the open pass knows what it is drawing into",
          "id<MTLTexture> enc_color = nil;" in src
          and "s.enc_color = color;" in src, True)
    check("...so a context that wants another target gets a pass of its own",
          "if (s.enc_color == want) return true;" in src, True)


@tier("anywhere")
def check_framebuffer_zero_is_no_drawable_in_an_eagl_context() -> None:
    """A draw or a clear with framebuffer 0 bound does nothing and raises no
    error, unless a GLKView's -bindDrawable put its drawable there.

    An EAGL context has no default framebuffer. Zero was the drawable here for
    every context, so a runtime that finishes its frame in its own framebuffer
    and then binds zero and draws one more quad -- which a device dropped --
    wiped the frame with it and presented black.

    The system's OpenGL ES, asked by the gl_diff case on a simulator, answered
    status 0x8219 for zero and raised nothing after glClear or glDrawArrays;
    this side raised GL_INVALID_FRAMEBUFFER_OPERATION for both at first.
    """
    print("\nframebuffer 0 is no drawable in an EAGL context")
    src = read_source("core/src/metal_gl.mm")
    none = src[src.index("bool noFramebufferBound() {"):]
    none = none[:none.index("\n}\n")]
    check("zero is nothing unless the context was given a drawable there, or the switch is off",
          ('getenv("IOS32_NO_DEFAULT_FB")' in none,
           "return !C().bound_fbo && !C().fb0_is_drawable && !zero_is_the_drawable;" in none),
          (True, True))
    draw = src[src.index("void drawCommon(GLenum mode, GLint first, GLsizei count"):]
    refused = draw[draw.index("if (noFramebufferBound()) {"):]
    refused = refused[:refused.index("\n    }\n")]
    check("a draw is dropped with no error, as the system's OpenGL ES dropped it, "
          "before a pass is asked for",
          ("setError(" in refused, "drawVoid();" in refused, "return;" in refused,
           draw.index("if (noFramebufferBound()) {") < draw.index("if (!ensureEncoder()")),
          (False, True, True, True))
    clear = src[src.index("void ios32_glClear(GLbitfield mask) {"):]
    clear = clear[:clear.index("\n}\n")]
    refused = clear[clear.index("if (noFramebufferBound()) {"):]
    refused = refused[:refused.index("\n    }\n")]
    check("a clear is dropped with no error, and is not held over for the next pass",
          ("setError(" in refused, "return;" in refused,
           clear.index("if (noFramebufferBound()) {") < clear.index("C().pending_clear_color = true;")),
          (False, True, True))
    status = src[src.index("GLenum ios32_glCheckFramebufferStatus(GLenum target) {"):]
    status = status[:status.index("\n}\n")]
    check("glCheckFramebufferStatus does not call it complete",
          ("if (noFramebufferBound()) return kFramebufferUndefined;" in status,
           "constexpr GLenum kFramebufferUndefined = 0x8219;" in src,
           status.index("noFramebufferBound()") < status.index("return GL_FRAMEBUFFER_COMPLETE;")),
          (True, True, True))
    enc = src[src.index("bool ensureEncoder() {"):]
    check("no pass opens on it, and that raises nothing",
          ("if (noFramebufferBound()) return false;" in enc[:enc.index("resolveTarget();")],
           "setError(" in enc[:enc.index("if (noFramebufferBound()) return false;")]),
          (True, False))
    bind = src[src.index("- (void)bindDrawable {", src.index("@implementation Ios32GLKView")):]
    bind = bind[:bind.index("\n}\n")]
    check("a GLKView's bindDrawable makes zero its context's drawable before it binds it",
          ("ios32::C().fb0_is_drawable = true;" in bind,
           bind.index("ios32::metalGlAttachLayer(self.layer, &err)")
           < bind.index("ios32::C().fb0_is_drawable = true;")
           < bind.index("ios32_glBindFramebuffer(GL_FRAMEBUFFER, 0);")),
          (True, True))
    check("...and nothing else does",
          src.count("fb0_is_drawable = true;"), 1)
    diff = read_source("core/src/gl_diff.mm")
    case = diff[diff.index('cs.push_back({"framebuffer-zero-is-nothing",'):]
    case = case[:case.index("}});")]
    check("gl_diff clears and draws with zero bound on both arms and reads the target back",
          ("glBindFramebuffer(GL_FRAMEBUFFER, 0);" in case,
           "glCheckFramebufferStatus(GL_FRAMEBUFFER);" in case,
           "drawQuad(p, q, false);" in case, "backToTarget(cx);" in case),
          (True, True, True, True))
    check("...and says what the system's OpenGL ES answered",
          ("(GL_FRAMEBUFFER_UNDEFINED), glClear raised 0 and glDrawArrays raised 0" in diff,
           "said[3] = {status == GL_FRAMEBUFFER_COMPLETE," in case,
           "after_clear == GL_NO_ERROR," in case, "after_draw == GL_NO_ERROR}" in case),
          (True, True, True, True))
    check("the switch is documented",
          "`IOS32_NO_DEFAULT_FB=0`" in (ROOT / "docs/debugging.md").read_text(), True)


@tier("anywhere")
def check_a_depth_format_never_becomes_a_colour_target() -> None:
    """Storage asked of the drawable's renderbuffer is refused, depth or
    colour, and a pipeline with a depth colour target is never asked for.

    A guest may give its colour renderbuffer the layer and then ask for
    GL_DEPTH_COMPONENT16 without binding its depth renderbuffer. Taken at its
    word, the colour attachment became a depth texture, and Metal's validator
    aborted the launcher on the first draw.

    Another asks for GL_RGB8 with that renderbuffer still bound, at every
    resize. Taken at its word the renderbuffer became a texture of its own, the
    frames were drawn into that and the screen was presented empty.
    """
    print("\na depth format never becomes a colour target")
    src = read_source("core/src/metal_gl.mm")
    store = src[src.index("void ios32_glRenderbufferStorage(GLenum target, GLenum internalformat"):]
    store = store[:store.index("\n}\n")]
    pipe = src[src.index("id<MTLRenderPipelineState> pipelineFor(const PipeKey& key, Prog& p) {"):]
    pipe = pipe[:pipe.index("newRenderPipelineStateWithDescriptor")]
    refused = store[store.index("if (r.drawable && (depth || !colour_replaces)) {"):]
    refused = refused[:refused.index("\n    }\n")]
    check("the drawable keeps its storage, and a depth colour format draws nothing",
          ("setError(GL_INVALID_OPERATION);" in refused, "return;" in refused,
           "key.color_format == MTLPixelFormatDepth32Float_Stencil8" in pipe,
           "return nil;" in pipe),
          (True, True, True, True))
    check("...whatever the format, unless the switch lets a colour one replace it",
          ("if (depth && r.drawable) {" in store,
           'getenv("IOS32_DRAWABLE_STORAGE")' in store,
           store.index("if (r.drawable && (depth || !colour_replaces)) {")
           < store.index("r.drawable = false;")),
          (False, True, True))
    diff = read_source("core/src/gl_diff.mm")
    case = diff[diff.index('cs.push_back({"drawable-storage-asked-again",'):]
    case = case[:case.index("}});")]
    check("gl_diff asks the driver the same of a renderbuffer a CAEAGLLayer filled",
          ("cx.storage_from_drawable()" in case,
           "glRenderbufferStorage(GL_RENDERBUFFER, GL_RGB8_OES, before + 8, before + 8);" in case,
           "[ctx renderbufferStorage:GL_RENDERBUFFER fromDrawable:eagl_layer]" in diff),
          (True, True, True))
    check("the switch is documented",
          "`IOS32_DRAWABLE_STORAGE=0`" in (ROOT / "docs/debugging.md").read_text(), True)


@tier("anywhere")
def check_storage_from_no_drawable_detaches_and_succeeds() -> None:
    """-renderbufferStorage:fromDrawable:nil takes the drawable's storage from
    the bound renderbuffer and answers YES.

    An engine detaches its colour renderbuffer this way on a rotation, under
    its own mutex, before it gives the layer back. Answered NO ("the guest's
    drawable is not a CAMetalLayer"), it returned by its error path without
    unlocking, and its render thread waited for that mutex from then on.
    """
    print("\nstorage from no drawable detaches and succeeds")
    src = read_source("core/src/metal_gl.mm")
    store = src[src.index("- (BOOL)renderbufferStorage:(NSUInteger)target fromDrawable:(id)drawable {"):]
    store = store[:store.index("\n}\n")]
    nil = store[store.index("if (!drawable) {"):]
    nil = nil[:nil.index("\n    }\n")]
    check("a nil drawable is answered YES after the detach, before a layer is asked for",
          ("ios32::metalGlDetachDrawable();" in nil, "return YES;" in nil, "return NO;" in nil,
           store.index("if (!drawable) {") < store.index("ios32::metalGlAttachLayer(drawable, &err)")),
          (True, True, False, True))
    detach = src[src.index("void metalGlDetachDrawable() {\n"):]
    detach = detach[:detach.index("\n}\n")]
    check("the bound renderbuffer stops standing for the drawable, and the layer is kept",
          ("it->second.drawable = false;" in detach, "it->second.layer = nullptr;" in detach,
           "retireLayer" in detach, "resolveTarget();" in detach),
          (True, True, False, True))
    check("...and one that held none is left alone",
          "if (it == s.renderbuffers.end() || !it->second.drawable) return;" in detach, True)


@tier("anywhere")
def check_a_float_texture_has_a_texture() -> None:
    """Half-float and float RGBA textures are made, not refused.

    OES_texture_half_float / OES_texture_float were on every iOS GPU from the
    SGX 543. A guest can make a 64x1 RGBA half-float lookup and fill it with
    glTexSubImage2D; with no texture behind it that raised GL_INVALID_OPERATION
    each frame.
    """
    print("\na float texture has a texture")
    src = read_source("core/src/metal_gl.mm")
    lay = src[src.index("bool pixelLayout(GLenum format, GLenum type, PixLayout* out) {"):]
    lay = lay[:lay.index("\n}\n")]
    check("RGBA half-float and float go up as RGBA16Float and RGBA32Float",
          ("type == 0x8D61 /* GL_HALF_FLOAT_OES */ || type == GL_FLOAT" in lay,
           "MTLPixelFormatRGBA16Float : MTLPixelFormatRGBA32Float" in lay),
          (True, True))


@tier("anywhere")
def check_color_material_is_a_variant_bit() -> None:
    """GL_COLOR_MATERIAL picks a program; it does not throw the table away.

    The fixed-function table was flushed whenever GL_COLOR_MATERIAL differed
    from what it was built under, on the reading that a guest sets it once.
    Unity's ES 1.1 renderer sets it per draw: toggled thirty times a frame, it
    cost two new programs and Metal pipelines every frame.
    """
    print("\nGL_COLOR_MATERIAL is a variant bit")
    src = read_source("core/src/bridge/gles_bridge.mm")
    check("a lit draw under colour material is its own variant",
          "(lit && ff_.color_material ? 256 : 0) |" in src
          and "const bool color_material = (variant & 256) != 0;" in src, True)
    check("...the program is built from the key, not the live state",
          "skinned ? FixedFunction::kPalette : 0, clipped, fogged, lit,\n"
          "                       color_material, size_array, flat);" in src, True)
    check("...and only a new context empties the table",
          "if (ctx != ff_.context) {" in src
          and "ff_.built_color_material" not in src, True)


@tier("anywhere")
def check_a_metal_context_has_a_sharegroup() -> None:
    """-sharegroup answers an object, and a context made with it joins it.

    It answered nil. One engine makes a second context for its load thread
    from the first one's sharegroup, and the load thread sleeps a millisecond
    at a time until -eaglShareGroup stops being nil -- while the
    main context waits for the first asset that thread loads. Both sides polled
    for the whole run; the launch never ended.
    """
    print("\na Metal context has a sharegroup")
    src = read_source("core/src/metal_gl.mm")
    check("-sharegroup answers the context's own",
          "- (id)sharegroup {\n    return sharegroup_;\n}" in src
          and "- (id)sharegroup {\n    return nil;" not in src, True)
    check("...made with the context",
          "self->sharegroup_ = [[Ios32MetalSharegroup alloc] init];" in src, True)
    check("...joined by class, without messaging what the guest passed",
          "object_getClass(group) == [Ios32MetalSharegroup class]" in src, True)
    check("...and let go with it", "[sharegroup_ release];\n    [super dealloc];" in src,
          True)


@tier("anywhere")
def check_a_framebuffer_without_depth_has_no_depth_test() -> None:
    """A framebuffer the guest gave no depth buffer draws with no depth test.

    GL: with no depth buffer the depth test always passes and nothing is
    written. A guest may draw with GL_DEPTH_TEST enabled into a framebuffer
    with only the drawable's colour; the Metal pass has a depth attachment of
    its own, the test ran against what an earlier screen had left at z -0.5,
    everything drawn at z 0 failed, and the screen was black.
    """
    print("\na framebuffer without depth has no depth test")
    src = read_source("core/src/metal_gl.mm")
    rt = src[src.index("void resolveTarget() {"):]
    rt = rt[:rt.index("\n}\n")]
    check("the bound framebuffer's want of depth is worked out with its target",
          ("s.rt_depthless = false;" in rt, "s.rt_depthless = !f.depth_rbo && !f.depth_tex;" in rt,
           rt.index("s.rt_depthless = !f.depth_rbo") > rt.index("const Fbo& f = it->second;")),
          (True, True, True))
    draw = src[src.index("void drawCommon(GLenum mode, GLint first, GLsizei count"):]
    draw = draw[:draw.index("depthStateFor(dk)")]
    check("...and a draw into one takes the test and the write out of its depth state",
          "if (s.rt_depthless) {\n        dk.test = false;\n        dk.write = false;" in draw, True)
    check("...where a depth-and-stencil attachment counts as depth",
          src.count("attachment == GL_DEPTH_ATTACHMENT || attachment == GL_DEPTH_STENCIL_ATTACHMENT"), 2)


@tier("anywhere")
def check_gl_state_is_the_contexts() -> None:
    """A sharegroup shares objects. It shares none of the state that uses them.

    GL ES says which of a context's things are shared and which are not, and
    the line is not subtle: textures, buffers, renderbuffers, shaders and
    programs are shared between the contexts of a sharegroup, and *everything
    else* -- which program is in use, whether blending is on and with what
    factors, which channels are written, the depth and stencil tests, the cull
    mode, the viewport, the scissor, which buffer is bound to which target --
    belongs to one context alone.

    All of it was in the process-wide State, so two contexts drawing at once
    had one copy between them and whichever set a thing last was what the other
    one drew with.

    It shows in a guest with two contexts doing different work at the same
    time: Unity's draws the game, and GPUImage's runs each camera frame through
    a filter into a texture whose bytes go to an AR tracker. The filter's draws
    were seen with a colour mask of 0x7 -- alpha writes off -- which GPUImage
    never sets and Unity does, and with Unity's scissor box on a 640x480
    target. Its readback is a real picture for the first hundred frames and
    then opaque black for thousands.

    The defaults in GlContext are GL's own, so a guest with one context -- which
    is nearly all of them -- draws with exactly what it drew with before.
    """
    print("\nGL state is the context's")
    src = read_source("core/src/metal_gl.mm")
    ctx = src[src.index("struct GlContext {"):]
    ctx = ctx[:ctx.index("\n};\n")]
    # The state itself, named one by one rather than by counting: what this is
    # about is that a *particular* thing stopped being shared, and a test that
    # only counted fields would pass with the wrong ones moved.
    for field in ("GLuint program = 0;", "Blend blend;", "uint8_t color_mask = 0xF;",
                  "DepthKey depth_key;", "GLint viewport[4]", "GLint scissor[4]",
                  "bool cull_on = false;", "GLuint array_buffer = 0;",
                  "GLuint element_buffer = 0;", "Attrib attribs[16];",
                  "int32_t stencil_ref = 0;"):
        check(f"...{field.split('=')[0].strip()} is the context's", field in ctx, True)
    # And nothing left behind: a field in both places is worse than a field in
    # the wrong one, because the two would disagree silently. Matched on a word
    # boundary, because `s.programs` -- the map of program *objects* -- is
    # shared and must stay where it is, and `s.program` is a prefix of it.
    for stale in ("program", "blend", "color_mask", "depth_key",
                  "viewport", "scissor", "cull_on", "attribs", "stencil_ref"):
        check(f"...and no s.{stale} is left in the shared state",
              re.search(rf"\bs\.{stale}\b", src) is None, True)


@tier("anywhere")
def check_a_draws_own_buffer_is_not_freed_under_it() -> None:
    """One draw takes two slices of the scratch ring, and the second can grow it.

    A draw allocates its vertices and then its uniform block out of the same
    ring. Growing the ring replaced the buffer and released the old one -- and
    the old one is what the caller is still holding for its vertices, so the
    encoder was handed a dead object a few lines later. Metal retains what it
    is given, so the fault is inside objc_retain in MTLSerializer with nothing
    of ours on the stack to name it.

    A camera filter chain is where it showed: GPUImage draws from a thread of
    its own into its own framebuffer, and those draws are big enough to be the
    ones that grow the ring. The same crash, in the same two frames, twice.

    A retired buffer now waits on a list the frame's completion drains, which
    is what the in-flight case already did -- the bug was only in the arm that
    had no command buffer to hand it to, and that arm released it immediately.
    """
    print("\na draw's own buffer is not freed under it")
    src = read_source("core/src/metal_gl.mm")
    check("a scratch buffer the ring outgrows is retired, not released",
          "if (sc.buf) s.retired_scratch.push_back(sc.buf);" in src
          and "std::vector<id<MTLBuffer>> retired_scratch;" in src, True)
    check("...and nothing releases one inline any more",
          "[sc.buf release];" not in src, True)
    check("...and the frame's completion is what drains them",
          "for (id<MTLBuffer> b : *going) [b release];" in src, True)
    # The other half, and the one that was actually fatal: a cached uniform
    # slice outlives the buffer it is a slice of. Growing the ring is the same
    # statement resetScratch makes at a frame boundary -- everything anybody
    # was holding a slice of has just become somebody else's memory -- so it
    # has to bump the same epoch. Without it a program whose uniform block had
    # not changed went on handing the encoder a slice of the retired buffer.
    grow = src[src.index("bool scratchAlloc("):]
    grow = grow[:grow.index("\n}\n")]
    check("...and growing the ring retires every cached slice of it",
          "++s.scratch_epoch;" in grow, True)


@tier("anywhere")
def check_a_committed_buffer_is_out_of_reach() -> None:
    """Two threads, one command buffer, and committing it twice is an abort.

    The present arrives as a host method -- -[EAGLContext presentRenderbuffer:]
    -- and the bridge reaches a host method with its section dropped, because
    the lock covers the bridge and not the framework (see HostCall). A GL trap
    from another guest context reaches this same file with the section held.
    Those two do not exclude each other, and a guest can do both at once:
    GPUImage reads its filter chain back with glReadPixels from a queue of the
    guest's own while Unity presents on the main context.

    The present committed the frame's buffer and then spent a hundred lines on
    census and diagnostics before clearing it out of State. For the whole of
    that window a committed buffer was reachable, and flushCommands on the
    other thread committed it again: `commit an already committed command
    buffer', an assertion inside Metal that aborts with nothing catchable. The
    log has the present's own census lines from the other thread in the same
    millisecond.

    So every commit takes the pointer out of State first, under a lock, and
    whoever wins the swap owns the buffer. Everybody else sees nil, which is
    the state they all already handle -- it is what holds between frames.

    This is not the whole of the concurrency question. The rest of State is
    shared on the same terms, and the answer to that is a command buffer per
    GlContext rather than one for the process. It is the whole of the crash.
    """
    print("\na committed buffer is out of reach")
    src = read_source("core/src/metal_gl.mm")
    check("the command buffer is taken out of the state under a lock",
          "id<MTLCommandBuffer> takeCommandBuffer(State& s)" in src
          and "std::lock_guard<std::mutex> lk(mu);" in src, True)
    # The claim itself, and it is a claim about the whole file rather than
    # about the two sites that were wrong: anything that commits s.cmd where
    # it stands can be the second committer, whichever function it is in.
    check("...and nothing commits the state's buffer where it stands",
          "[s.cmd commit]" not in src, True)
    # Both callers, named, because "no s.cmd commit" would also be satisfied by
    # a file that had stopped committing anything at all.
    flush = src[src.index("void flushCommands("):]
    flush = flush[:flush.index("\n}\n")]
    check("...the flush commits the one it took", "[cmd commit];" in flush, True)
    # The definition, not the forward stub at the top of the file, which is
    # `void metalGlPresent() {}` and would slice the wrong function entirely.
    present = src[src.index("void metalGlPresent() {\n"):]
    present = present[:present.index("\n}\n")]
    check("...and so does the present", "[cmd commit];" in present, True)
    # And the drawable goes with it: the diagnostics below the commit read
    # drawable.texture, and a drawable left in State is one the next frame's
    # ensureFrame would present again.
    check("...taking the drawable with it",
          "id<CAMetalDrawable> drawable = s.drawable;" in present
          and "s.drawable = nil;" in present, True)


@tier("anywhere")
def check_one_thread_at_a_time_in_the_renderer() -> None:
    """`A command encoder is already encoding to this command buffer'.

    The second half of a crash whose first half was fixed and whose note said
    so: taking the command buffer out of State before committing it stopped two
    threads committing the same buffer, and the comment left there said the rest
    of State was shared on the same terms. This is the rest arriving. Two
    threads both read s.enc as nil and both asked the same command buffer for an
    encoder; the second is an assertion inside Metal and aborts the process.

    They can be there at once because a GL call is a trap and arrives holding
    the bridge's section, while -presentRenderbuffer: is a host method and
    arrives with it dropped -- the section covers the bridge, not the framework.
    A guest can do both at once: GPUImage's camera chain draws a filter into a
    texture from a queue thread, Unity presents on the main one. The log has
    them in the same millisecond, the pass census from the main thread and the
    assertion from the other.

    So the renderer takes one lock, at its doors. GlesBridge::call is the one
    way a guest reaches either backend -- stating the rule there states it for
    every entry point, including ones not written yet -- and the handful of host
    methods on Ios32MetalContext are the other door.

    The one place it must not be held is across guest code: -[Ios32GLKView
    display] calls the guest's -drawRect: between two pieces of ours, and
    running guest code takes the section. Holding the renderer while wanting the
    section, against a thread holding the section and wanting the renderer, is a
    cycle.
    """
    print("\none thread at a time in the renderer")
    hdr = read_source("core/include/ios32/metal_gl.h")
    mtl = read_source("core/src/metal_gl.mm")
    gles = read_source("core/src/bridge/gles_bridge.mm")
    check("the renderer has a lock, and it is recursive",
          "class GlLock {" in hdr
          and "std::recursive_mutex g_gl_mutex;" in mtl
          and "GlLock::GlLock() { g_gl_mutex.lock(); ++t_gl_held; }" in mtl, True)
    # Outside the platform split: the door it is taken at is one door for both
    # backends, and a lock that exists on one platform only is a rule the tests
    # could not state.
    check("...and it exists whichever backend was built",
          mtl.index("GlLock::GlLock()") < mtl.index("#if !TARGET_OS_IPHONE"), True)
    # The door every guest GL call comes through, taken before anything the
    # call does.
    door = gles[gles.index("bool GlesBridge::call(const std::string& sym_name, CpuState&"):]
    door = door[:door.index("const Sym sym(sym_name);")]
    check("every GL call from a guest takes it", "GlLock gl_lock;" in door, True)
    # The host methods, which are the other door. present is the one that
    # arrives with the section dropped and so the one the crash needed.
    for method, why in (
        ("- (BOOL)presentRenderbuffer:(NSUInteger)target {", "the present"),
        ("+ (BOOL)setCurrentContext:(id)ctx {", "setting a context current"),
        ("+ (id)currentContext {", "asking which context is current"),
        ("- (BOOL)renderbufferStorage:(NSUInteger)target fromDrawable:(id)drawable {",
         "attaching the layer"),
        ("void metalGlReset() {\n", "the session's teardown"),
    ):
        body = mtl[mtl.index(method):]
        body = body[:body.index("\n}\n")]
        check(f"...and so does {why}", "GlLock gl_lock;" in body, True)
    # And the one place it must not be: the guest's own -drawRect: runs in the
    # half of -display, and of -snapshot, that comes first, and takes the section.
    def of(method: str) -> str:
        body = mtl[mtl.index(method):]
        return body[:body.index("\n}\n")]

    draw = of("- (void)ios32Draw {")
    check("the lock is not held across the guest's own drawRect:",
          ("[self drawRect:self.bounds];" in draw, "GlLock gl_lock;" in draw,
           [of(m).index("[self ios32Draw];") < of(m).index("GlLock gl_lock;")
            for m in ("- (void)display {", "- (UIImage*)snapshot {")]),
          (True, False, [True, True]))


@tier("anywhere")
def check_the_clear_belongs_to_the_context() -> None:
    """Unity cleared, GPUImage's pass took the clear, and the screen flickered.

    Metal clears where a render pass begins, so glClear is held until one does.
    The flags and the values were in State -- one copy for the process -- and
    with two contexts drawing, the pass that opens next need not belong to the
    context that asked.

    A guest can be both halves of that. Unity clears and then draws; between the
    two, GPUImage's camera thread opens a pass into its own 640x480 texture and
    that pass takes Unity's owed clear. The filter's texture is cleared to
    Unity's colour, and Unity's own pass then opens with MTLLoadActionLoad over
    whatever the drawable held from three presents ago -- so every few seconds
    the whole screen changes to something nobody drew. It reproduces on the
    simulator.

    glClearColor, glClearDepthf and glClearStencil are per-context state in GL
    for the same reason the blend mode and the viewport are (see
    check_gl_state_is_the_contexts, which moved those). The pending flags are
    this file's way of deferring the operation they ask for, so they belong to
    whichever context asked for it.
    """
    print("\nthe clear belongs to the context")
    src = read_source("core/src/metal_gl.mm")
    ctx = src[src.index("struct GlContext {"):]
    ctx = ctx[:ctx.index("\n};\n")]
    for field in ("bool pending_clear_color = false, pending_clear_depth = false;",
                  "bool pending_clear_stencil = false;",
                  "double clear_rgba[4] = {0, 0, 0, 0};",
                  "double clear_depth = 1.0;",
                  "int32_t clear_stencil = 0;",
                  "double pending_clear_rgba[4] = {0, 0, 0, 0};",
                  "double pending_clear_depth_value = 1.0;",
                  "uint32_t pending_clear_stencil_value = 0;"):
        check(f"...{field.split('=')[0].strip()} is the context's", field in ctx, True)
    # And gone from the shared state, by the same spelling test the other
    # migration used: `s.clear_rgba' left anywhere is a site still reading one
    # copy for the process.
    for stale in ("pending_clear_color", "pending_clear_depth", "pending_clear_stencil",
                  "pending_clear_rgba", "pending_clear_depth_value",
                  "pending_clear_stencil_value", "clear_rgba", "clear_depth",
                  "clear_stencil"):
        check(f"...and no s.{stale} is left in the shared state",
              re.search(rf"\bs\.{stale}\b", src) is None
              and re.search(rf"\bS\(\)\.{stale}\b", src) is None, True)
    # The teardown does not reset them by hand any more: g_contexts.clear()
    # takes every context with it, and a C() there would make a fresh entry
    # just to write false into it.
    reset = src[src.index("void metalGlReset() {\n"):]
    reset = reset[:reset.index("\n}\n")]
    check("...and the session teardown leaves them to g_contexts.clear()",
          "pending_clear" not in reset and "g_contexts.clear();" in reset, True)


@tier("anywhere")
def check_a_readback_is_one_call() -> None:
    """A 640x480 readback asked the driver for four hundred and eighty rows.

    -[MTLTexture getBytes:] crosses into the driver. glReadPixels asked for one
    row per call because that made the vertical flip fall out for free: GL hands
    back rows from the bottom, the drawable stores them from the top, so walking
    the source backwards and writing forwards is the flip.

    It is free only if the call is free. A guest that reads its camera frame
    out of GPUImage's framebuffer on every frame and hands the bytes to an AR
    engine does so twenty-nine times a second, at 640x480 -- which is fourteen
    thousand driver calls a second to move thirty-seven megabytes that one call
    each could have moved. The flip is a pass over memory either way, and the
    channel swap was already one.

    So the whole rectangle comes back in one getBytes and the rows are turned
    over in the copy out. The row loop stays for the case it was written for: a
    rectangle hanging off the edge of the texture, where the rows outside have
    to read as zero and the driver must not be asked for them.

    This is a host-side cost and not the reason the display runs at a fraction
    of a frame a second -- that is the interpreter, and an app added on the
    phone has no compiled path at all. It is the piece of the camera path that
    was ours to give back.
    """
    print("\na readback is one call")
    src = read_source("core/src/metal_gl.mm")
    body = src[src.index("\nvoid ios32_glReadPixels("):]
    body = body[:body.index("\n}\n")]
    # Two reads and no more: the whole-rect one and the row one it falls
    # back to. A third would be a path that had grown back. Each is
    # ios32::readTextureRegion, which is one getBytes for a texture the CPU
    # shares; see check_a_texture_the_cpu_does_not_share_is_read_through_a_blit.
    # Through readTargetRegion, which widens a one- or two-channel target
    # (EXT_texture_rg) and is the one call either way.
    target = src[src.index("void readTargetRegion(id<MTLTexture> src, MTLRegion region, uint8_t* out) {"):]
    target = target[:target.index("\n}\n")]
    check("the readback asks the driver for the rectangle twice over at most",
          (body.count("readTargetRegion(src, MTLRegionMake2D("), body.count("[src getBytes:"),
           target.count("ios32::readTextureRegion(src, S().queue, region,"), target.count("return;"),
           target.count("[src getBytes:")),
          (2, 0, 2, 1, 0))
    check("...once for the whole rectangle, when it is inside the texture",
          "const bool inside = x >= 0 && y >= 0 && x + width <= sw"
          " && y + height <= sh;" in body
          and "MTLRegionMake2D(x, top, width, height)" in body, True)
    # The flip is now the copy out's business, and it has to be there: without
    # it the drawable comes back upside down, which is a picture and so passes
    # every check that asks whether a picture arrived.
    check("...and the rows are turned over on the way out",
          "(size_t)(bottom_up ? height - 1 - r : r) * width * 4" in body, True)
    # Bottom-up reads the same block from a different place in the texture --
    # the last `height' rows, not the first -- and getting this wrong reads a
    # real picture from the wrong part of the frame.
    check("...reading the block the flipped rows are actually in",
          "const int top = bottom_up ? sh - (y + height) : y;" in body, True)
    # An RGBA texture needs no swap at all, and saying so is the difference
    # between a memcpy per row and four byte moves per pixel.
    check("...and a row that needs no swap is copied whole",
          "memcpy(o, in, (size_t)width * 4);" in body, True)
    # The fallback, named, because "one getBytes" would also be satisfied by a
    # file that had dropped the out-of-bounds case on the floor.
    check("the row-at-a-time path is still what an overhanging rectangle takes",
          "MTLRegionMake2D(x, sy, width, 1)" in body
          and "memset(o, 0, (size_t)width * 4);" in body, True)


@tier("local")
def check_a_glkit_guest_gets_a_metal_layer() -> None:
    """A GLKView guest, whose drawable this side never got to choose.

    The CAEAGLLayer -> CAMetalLayer substitution is made where the *guest*
    names a class, and a GLKit guest never names one: its view's +layerClass is
    inside the host's own GLKit and answers CAEAGLLayer. So the view came up on
    a real CAEAGLLayer and every -bindDrawable reached metalGlAttachLayer's
    refusal -- "the guest's drawable is not a CAMetalLayer", 1,579 times in one
    run of a guest whose view is a GLKView subclass, as Corona's CoronaView is.
    Nothing drew for the whole session and glDrawArrays raised
    GL_INVALID_FRAMEBUFFER_OPERATION because there was no render target at all.

    The view is substituted instead, and stays a GLKView, so
    GLKViewController's isKindOfClass: tests and its display link go on
    working; only the layer and the two entry points that name the drawable
    belong to this side.

    A GLKit guest is rarer than one that makes its own CAEAGLLayer view,
    which is why nothing had needed it before.
    """
    print("\na GLKit guest gets a Metal layer")
    metal = read_source("core/src/metal_gl.mm")
    objc = read_source("core/src/bridge/objc_bridge.mm")
    check("the view is substituted, not just the layer",
          'else if (strcmp(want, "GLKView") == 0) want = "Ios32GLKView";' in objc,
          True)
    check("...and the stand-in is still a GLKView",
          "@interface Ios32GLKView : GLKView" in metal, True)
    check("...whose layer is the one Metal can attach to",
          "+ (Class)layerClass { return [CAMetalLayer class]; }" in metal, True)
    check("...and which binds and presents the drawable itself",
          "ios32::metalGlAttachLayer(self.layer, &err)" in metal
          and "ios32::metalGlPresent();" in metal, True)
    # GLKView's own -drawRect: does not call the delegate; GLKit's private
    # -_display: does, and it presents through EAGL. A guest that calls
    # -display drew nothing however often it called it, and one whose
    # controller draws drew frames that were never presented.
    disp = metal[metal.index("@implementation Ios32GLKView"):]
    disp = disp[disp.index("- (void)ios32Draw {"):]
    disp = disp[:disp.index("\n}\n")]
    check("...whose display draws through the delegate unless a subclass draws itself",
          "[delegate glkView:self drawInRect:self.bounds];" in disp
          and "class_getMethodImplementation(object_getClass(self), @selector(drawRect:)) == glkit_draw" in disp,
          True)
    check("...with the view's context current first",
          disp.index("[Ios32MetalContext setCurrentContext:context];") < disp.index("[self bindDrawable];"),
          True)
    # A GLKViewController's own view, or one a nib names, is made inside
    # GLKit and UIKit where no guest spells the class, and is left on a plain
    # GLKView. GLKView's own allocation is the stand-in's while Metal is
    # the renderer; subclasses are left alone.
    stand = metal[metal.index("void standInForGLKitsOwnViews() {"):]
    stand = stand[:stand.index("\n}\n")]
    check("...and GLKit's own GLKViews are made as the stand-in under Metal",
          "self_ == [GLKView class] && S().active" in stand
          and "self_ = [Ios32GLKView class];" in stand
          and "class_addMethod(object_getClass(glk), sel, now" in stand
          and "standInForGLKitsOwnViews();" in metal[metal.index("s.active = true;"):][:200], True)
    # GLKit's -bindDrawable binds the view's framebuffer and makes the
    # viewport the whole of it, and -drawableWidth reads a renderbuffer that
    # never exists over a Metal layer. Without them a guest could leave its
    # own texture's framebuffer bound and draw once in seventy frames.
    bind = metal[metal.index("- (void)bindDrawable {", metal.index("@implementation Ios32GLKView")):]
    bind = bind[:bind.index("\n}\n")]
    check("...whose bindDrawable binds framebuffer 0 and sets the viewport to the drawable",
          "ios32_glBindFramebuffer(GL_FRAMEBUFFER, 0);" in bind
          and "ios32_glViewport(0, 0, (GLsizei)size.width, (GLsizei)size.height);" in bind
          and "- (NSInteger)drawableWidth {" in metal and "- (NSInteger)drawableHeight {" in metal,
          True)
    # The guest is shown a screen of scale 2 where the host's is 3; a GLKView
    # takes the screen's scale, and a guest then draws into two thirds of a 3x
    # drawable sized from the 2 it was told.
    check("...whose scale is the guest's screen's unless the guest chose one",
          "- (CGFloat)ios32GuestScale {" in metal
          and "ios32::screenOverride()" in metal[metal.index("- (CGFloat)ios32GuestScale {"):][:900]
          and "[self ios32GuestScale];" in bind, True)
    # And from the start: Corona's surface reads the view's contentScaleFactor
    # as it is made, before the first bindDrawable, and was told the host's 3
    # while its drawable was made at 2 -- a picture half as large again.
    told = metal[metal.index("- (CGFloat)ios32ToldScale {"):]
    told = told[:told.index("\n}\n")]
    getter = metal[metal.index("- (CGFloat)contentScaleFactor {", metal.index("@implementation Ios32GLKView")):]
    getter = getter[:getter.index("\n}\n")]
    check("...which -contentScaleFactor answers before the first bind too",
          ("ios32::screenOverride()" in told,
           "if (ios32::scaleChosenFor(self.layer) > 0) return 0;" in told,
           "return told > 0 ? told : [super contentScaleFactor];" in getter,
           "    if (const CGFloat chosen = ios32::scaleChosenFor(self.layer); chosen > 0) return chosen;\n" in metal,
           "[super contentScaleFactor] != scale" in metal[metal.index("- (CGFloat)ios32GuestScale {"):][:600]),
          (True, True, True, True, True))
    check("...and GLKit's own -_display: is answered with it",
          "- (void)_display:(BOOL)flag {" in metal
          and "[self display];" in metal[metal.index("- (void)_display:(BOOL)flag {"):][:400], True)
    # Only under Metal: the GL backend's own context is a real EAGLContext and
    # a real CAEAGLLayer is exactly what it wants.
    arm = objc.find('if (metal) {')
    sub = objc.find('want = "Ios32GLKView";')
    check("...only where the renderer is Metal",
          arm != -1 and sub != -1 and arm < sub, True)

    # A guest of the kind it is for. The superclass is an imported symbol
    # rather than a string in the image -- which is exactly why the guest never
    # names the layer class and the substitution above had nothing to catch.
    exe = fixture("glkit_view")
    if exe.exists():
        import subprocess
        out = subprocess.run(["nm", "-u", str(exe)], capture_output=True,
                             text=True).stdout
        check("a GLKit guest really imports GLKView as a superclass",
              "_OBJC_CLASS_$_GLKView" in out, True)


@tier("mac")
def check_a_gl_view_that_draws_itself_has_the_guest_screens_scale() -> None:
    """A GL view whose class has a -drawRect: of its own comes up at the screen's scale.

    A CAEAGLLayer view was drawn at 1 until the app set a scale, with one
    exception UIKit made from 4.0 and still makes: a view whose class overrides
    -drawRect: was given the screen's scale whatever its layer. A GL view can
    inherit a -drawRect: from its base class, and a game that multiplies its
    viewport by -[UIScreen scale] and never sets the view's, held at 1, set a
    640x960 viewport on a 320x480 drawable and showed the lower-left quarter
    of its screen at twice the size.

    Such a view gets the scale the guest is told (not the host's), in a guest
    built against 4.0 or later; every other GL view 1 as before.
    IOS32_DRAWRECT_SCALE=0 is 1 for all of them. The decision is pure and is
    asked through **m32run --eagl-scale**; the view is a device's, so the
    source is read for the rest.
    """
    print("\na GL view that draws itself has the guest screen's scale")
    asked = ["0/4.3@2", "1/4.3@2", "1/3.0@2", "1/4.3@1", "1/0@2", "1/4.0@2", "1/5.1@1", "0/6.1@2"]
    r = subprocess.run([str(M32RUN), "--eagl-scale", *asked],
                       capture_output=True, text=True, timeout=30)
    got = {line.split("\t")[0]: line.split("\t")[1]
           for line in r.stdout.strip().splitlines() if "\t" in line}
    # Before: there was no such question, and every one of them was 1.
    check("by whether it overrides -drawRect:, the SDK and the scale the guest is told",
          [got.get(a) for a in asked], ["1", "2", "1", "1", "1", "2", "1", "1"])
    gl = read_source("core/src/metal_gl.mm")
    of = gl[gl.index("static CGFloat eaglDefaultScaleOf(UIView* view) {"):]
    of = of[:of.index("\n}\n")]
    # Which views those are is check_a_scale_is_chosen_whichever_way_it_is_set's.
    check("the view is asked by its class's -drawRect:",
          "return drawsItself(view) ? guestDrawRectViewScale() : 1.0f;" in of, True)
    src = read_source("core/src/bridge/objc_bridge.mm")
    fn = src[src.index("float guestDrawRectViewScale() {"):]
    fn = fn[:fn.index("\n}\n")]
    told = src[src.index("static float toldScreenScale() {"):]
    told = told[:told.index("\n}\n")]
    check("...the scale is the one -[UIScreen scale] is answered with, never the host's, and the switch is 1",
          ('const char* v = getenv("IOS32_DRAWRECT_SCALE");' in fn,
           'if (v && strcmp(v, "0") == 0) return 1.0f;' in fn,
           "const char* spec = screenOverride();" in told and "if (!spec) return 0.0f;" in told,
           "if (const char* at = strchr(spec, '@')) return static_cast<float>(atof(at + 1));" in told,
           "return eaglDefaultScale(true, guestLinkedSdkTold(), toldScreenScale());" in fn),
          (True, True, True, True, True))
    launch = read_source("core/host/guest_runtime.mm")
    check("...and the launcher says which SDK, every launch",
          "setGuestLinkedSdk(guestLinkedSdk(app.directory));" in launch, True)
    check("...documented beside the other switches",
          "IOS32_DRAWRECT_SCALE=0" in read_source("docs/debugging.md"), True)


@tier("anywhere")
def check_a_gl_layer_is_drawn_at_one_until_the_guest_says() -> None:
    """A guest's GL layer gets CAEAGLLayer's default scale of 1.

    An OpenGL ES view was drawn at a scale of 1 unless the app set
    -contentScaleFactor: itself; a CAMetalLayer view comes up at the screen's.
    A guest that never sets one set a 1024-pixel viewport from its bounds into
    a 3072-pixel drawable, and drew its game into a corner of the picture.
    """
    print("\na GL layer is drawn at 1 until the guest says otherwise")
    gl = read_source("core/src/metal_gl.mm")
    fn = gl[gl.index("static void giveTheLayerItsScale(CAMetalLayer* layer) {"):]
    fn = fn[:fn.index("\n}\n")]
    attach = gl[gl.index("bool metalGlAttachLayer(void* layer_ptr, std::string* err) {"):]
    attach = attach[:attach.index("if (s.layer != layer) {")]
    of = gl[gl.index("static CGFloat eaglDefaultScaleOf(UIView* view) {"):]
    of = of[:of.index("\n}\n")]
    check("storage made for a layer whose scale nobody chose is made at 1",
          ("giveTheLayerItsScale(layer);" in attach,
           "if (const CGFloat chosen = scaleChosenFor(layer); chosen > 0) {" in fn,
           "const CGFloat scale = eaglDefaultScaleOf(view);" in fn,
           "layer.contentsScale = scale;" in fn,
           fn.count("giveTheViewItsScale(view, scale);") == 2,
           "return drawsItself(view) ? guestDrawRectViewScale() : 1.0f;" in of),
          (True, True, True, True, True, True))
    check("...but not GLKView's, whose own default is the screen's",
          "[delegate isKindOfClass:[GLKView class]]" in fn, True)
    src = read_source("core/src/bridge/objc_bridge.mm")
    check("...and a scale the guest chose itself is kept, a layer's here and a view's below",
          "        float scale = 0.0f;\n"
          "        memcpy(&scale, &cpu.r[2], 4);\n"
          "        if ([(id)receiver isKindOfClass:[CALayer class]]) metalGlNoteScaleChosen(receiver, scale);\n" in src, True)
    # Noted on the way into the send, ahead of the paths that leave it: a
    # CGFloat argument takes one of its own.
    body = src[src.index("BridgeResult ObjCBridge::msgSendBody("):]
    body = body[:body.index("\n}\n")]
    check("...noted before the send, not after it",
          body.index("metalGlNoteScaleChosen(") < body.index("noteRegistration(receiver, sel_name, storage);"),
          True)


_CHOSEN_SCALE_DRIVER = r"""
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#include <dlfcn.h>
#include <cstdio>
#include <initializer_list>
@interface GLKView : UIView
@end
@implementation GLKView
- (void)drawRect:(CGRect)rect {}
@end
static CGFloat guestDrawRectViewScale() { return 2; }
struct Backend { bool active = true; };
static Backend S() { return {}; }
//@@CUT@@
@interface Surface : UIView
@end
@implementation Surface
+ (Class)layerClass { return [CAMetalLayer class]; }
@end
// A guest's own setter, which does something of its own beside UIKit's.
@interface Told : Surface
@end
@implementation Told
- (void)setContentScaleFactor:(CGFloat)scale { [super setContentScaleFactor:scale]; }
@end
// Storage given, as metalGlAttachLayer has it.
static void store(UIView* v) {
    if (![v.layer isKindOfClass:[CAMetalLayer class]]) return;
    giveTheLayerItsScale((CAMetalLayer*)v.layer);
}
static void say(const char* how, UIView* v) {
    const bool chosen = objc_getAssociatedObject(v.layer, &kScaleChosen) != nil;
    store(v);
    printf("%s: %s, drawn at %g\n", how, chosen ? "chosen" : "not chosen", v.layer.contentsScale);
}
#ifdef UIKIT_SENDS
// This program for UIKit: its own implementation stands where UIKit's was, so
// what it sends is UIKit's, and what Foundation sends for a key is the guest's.
@interface Drawn : Surface
@end
@implementation Drawn
- (void)drawRect:(CGRect)rect {}
@end
@interface Kit : GLKView
@end
@implementation Kit
+ (Class)layerClass { return [CAMetalLayer class]; }
@end
@interface DrawnKit : Kit
@end
@implementation DrawnKit
- (void)drawRect:(CGRect)rect {}
@end
static void uikitsSetter(UIView* self, SEL, CGFloat scale) { self.layer.contentsScale = scale; }
static const char* what(Class kind, bool chosen) {
    UIView* const v = [[kind alloc] initWithFrame:CGRectMake(0, 0, 320, 480)];
    if (chosen) [v setValue:@1 forKey:@"contentScaleFactor"];
    v.contentScaleFactor = 3;
    const double was = scaleChosenFor(v.layer);
    store(v);
    return [NSString stringWithFormat:@"chosen %g, drawn at %g", was, v.layer.contentsScale].UTF8String;
}
int main() {
    @autoreleasepool {
        method_setImplementation(class_getInstanceMethod([UIView class], @selector(setContentScaleFactor:)), (IMP)uikitsSetter);
        watchForAChosenScale();
        for (Class kind : {[Surface class], [Drawn class]}) {
            printf("%s, none chosen: %s\n", class_getName(kind), what(kind, false));
            printf("%s, 1 chosen: %s\n", class_getName(kind), what(kind, true));
        }
        for (Class kind : {[Kit class], [DrawnKit class]}) printf("%s, 1 chosen: %s\n", class_getName(kind), what(kind, true));
    }
    return 0;
}
#else
int main() {
    @autoreleasepool {
        watchForAChosenScale();
        const CGRect box = CGRectMake(0, 0, 320, 480);
        UIView* const around = [[UIView alloc] initWithFrame:box];
        Surface* v = [[Surface alloc] initWithFrame:box];
        [around addSubview:v];
        v.layer.contentsScale = 3;  // as UIKit gives it the screen's in a window
        say("made and put into a view", v);
        say("...and once the backend gave it that", v);
        v = [[Surface alloc] initWithFrame:box];
        v.contentScaleFactor = 0;
        say("...and one UIKit sent 0, as it does while a view is made", v);
        v = [[Surface alloc] initWithFrame:box];
        v.contentScaleFactor = 2;
        say("sent the message", v);
        v = [[Told alloc] initWithFrame:box];
        v.contentScaleFactor = 2;
        say("by a setter of the guest's own", v);
        v = [[Surface alloc] initWithFrame:box];
        [v setValue:[NSNumber numberWithFloat:2] forKey:@"contentScaleFactor"];
        say("set by its key", v);
        UIViewController* const page = [[UIViewController alloc] init];
        page.view = v = [[Surface alloc] initWithFrame:box];
        [page setValue:@2 forKeyPath:@"view.contentScaleFactor"];
        say("...by a path to it", v);
        v = [[Surface alloc] initWithFrame:box];
        SEL const set = @selector(setContentScaleFactor:);
        NSInvocation* const call = [NSInvocation invocationWithMethodSignature:[v methodSignatureForSelector:set]];
        CGFloat two = 2;
        call.selector = set;
        [call setArgument:&two atIndex:2];
        [call invokeWithTarget:v];
        say("...by an invocation", v);
        around.contentScaleFactor = 2;
        say("a view of no GL", around);
        // A surface made at 1, 2 chosen, and the layer put back to the storage's 1.
        v = [[Surface alloc] initWithFrame:box];
        store(v);
        v.contentScaleFactor = 2;
        v.layer.contentsScale = 1;
        printf("what its view answers meanwhile: %g\n", metalGlViewEAGLDefaultScale((void*)v));
        say("chosen, and its layer held at the storage's", v);
        metalGlNoteScaleChosen(v.layer, 0);
        say("...and taken back", v);
    }
    return 0;
}
#endif
"""


@tier("mac")
def check_a_scale_is_chosen_whichever_way_it_is_set() -> None:
    """A guest's GL view is drawn at the scale the app set, by a message, by its key or by an invocation.

    An app that also ran on iPhone OS 3, whose views had no such property, can set
    it with -setValue:forKey:. The bridge looked for the message, so the view was
    drawn at 1, and a game that had laid its picture out in the pixels of the
    screen's mode showed the first quarter of it.
    """
    print("\na scale is chosen whichever way it is set")
    gl = read_source("core/src/metal_gl.mm")
    at = gl.index("static char kScaleChosen;")
    cut = gl[at:gl.index("\n}\n", gl.index("void watchForAChosenScale() {")) + 3]
    for head in ("static CGFloat eaglDefaultScaleOf(UIView* view) {", "float metalGlViewEAGLDefaultScale(void* view_ptr) {",
                 "static void giveTheLayerItsScale(CAMetalLayer* layer) {"):
        cut += gl[gl.index(head):gl.index("\n}\n", gl.index(head)) + 3]
    program = _CHOSEN_SCALE_DRIVER.replace("//@@CUT@@", cut)
    error, said = _catalyst_run(program, "chosen_scale")
    check("the rule builds and runs", error, "")
    check("one nobody chose is drawn at 1, and stays so once the backend has given it that", said[:3],
          (("made and put into a view", "not chosen, drawn at 1"),
           ("...and once the backend gave it that", "not chosen, drawn at 1"),
           ("...and one UIKit sent 0, as it does while a view is made", "not chosen, drawn at 1")))
    check("one the app set is kept, however it was set", said[3:8],
          (("sent the message", "chosen, drawn at 2"),
           ("by a setter of the guest's own", "chosen, drawn at 2"),
           ("set by its key", "chosen, drawn at 2"),
           ("...by a path to it", "chosen, drawn at 2"),
           ("...by an invocation", "chosen, drawn at 2")))
    check("...and only a layer of the backend's is noted", said[8:9], (("a view of no GL", "not chosen, drawn at 2"),))
    # Fight for the layer: ensureFrame holds it at the scale its storage was given.
    check("the number chosen outlives what the layer is held at, until it is taken back", said[9:],
          (("what its view answers meanwhile", "2"), ("chosen, and its layer held at the storage's", "chosen, drawn at 2"),
           ("...and taken back", "not chosen, drawn at 1")))
    attach = gl[gl.index("bool metalGlAttachLayer(void* layer_ptr, std::string* err) {"):]
    check("...and is the layer's as storage is made",
          "    giveTheLayerItsScale(layer);\n    if (s.layer != layer) {" in attach, True)
    # What an iPhone 5 answers (fw.gl.scale.*), for a host whose screen is at 3.
    error, said = _catalyst_run("#define UIKIT_SENDS\n" + program, "chosen_scale_uikit")
    check("...and with UIKit's own sends", error, "")
    check("what UIKit sends as a view goes into a window is no choice", (said[0], said[2]),
          (("Surface, none chosen", "chosen 0, drawn at 1"), ("Drawn, none chosen", "chosen 0, drawn at 2")))
    check("...and ends one for a view that draws itself, and for no other", (said[1], *said[3:]),
          (("Surface, 1 chosen", "chosen 1, drawn at 1"), ("Drawn, 1 chosen", "chosen 0, drawn at 2"),
           ("Kit, 1 chosen", "chosen 1, drawn at 1"), ("DrawnKit, 1 chosen", "chosen 0, drawn at 3")))
    check("it is watched from when the backend is there",
          "standInForGLKitsOwnViews();\n    watchForAChosenScale();\n" in gl, True)
    check("...whose own giving goes by it, a GLKView's too",
          (gl.count(".contentScaleFactor = scale;"), "ios32::giveTheViewItsScale(self, scale);" in gl), (1, True))


@tier("anywhere")
def check_a_surface_is_the_nearest_whole_pixels() -> None:
    """A layer whose size is a hair short of a whole number of points is given the whole number of pixels.

    A view's bounds that came back through a rotation are 479.99999999999994
    by 319.99999999999994. At a scale of 2 the surface was cut off to 959x639
    where a device gave 960x640, and a guest's viewport of 640x960 was no
    longer that surface's transpose -- the one comparison that tells a guest
    drawing portrait into a turned surface is made to the pixel.

    Read, because the layer is CoreAnimation's.
    """
    print("\na surface is the nearest whole pixels")
    # What the cut cost, in the arithmetic the backend does.
    points = (479.99999999999994, 319.99999999999994)
    check("a size a rotation left a hair short is a pixel short when it is cut off, and whole when it is rounded",
          ([int(p * 2.0) for p in points], [round(p * 2.0) for p in points]),
          ([959, 639], [960, 640]))
    gl = read_source("core/src/metal_gl.mm")
    whole = gl[gl.index("CGSize wholePixels(CGSize points, CGFloat scale) {"):]
    whole = whole[:whole.index("\n}\n")]
    check("the backend rounds each way",
          "return CGSizeMake(round(points.width * scale), round(points.height * scale));" in whole,
          True)
    attach = gl[gl.index("bool metalGlAttachLayer(void* layer_ptr, std::string* err) {"):]
    attach = attach[:attach.index("\n}\n")]
    # Before: CGSizeMake(b.width * scale, b.height * scale), and (int) of each.
    check("...where storage is given, for the layer and for the size the guest is told",
          ("CGSize want = wholePixels(b, scale);" in attach,
           "const int w = (int)lround(s.layer.drawableSize.width);\n"
           "    const int h = (int)lround(s.layer.drawableSize.height);" in attach,
           0 <= attach.find("CGSize want = wholePixels(b, scale);")
           < attach.find("s.layer.drawableSize = want;")
           < attach.find("s.storage = s.layer.drawableSize;")
           < attach.find("const int w = (int)lround(s.layer.drawableSize.width);")),
          (True, True, True))
    frame = gl[gl.index("bool ensureFrame() {"):]
    frame = frame[:frame.index("s.drawable = [[s.layer nextDrawable] retain];")]
    owed = frame[frame.index("if (s.restorage_owed.exchange(false)) {"):]
    owed = owed[:owed.index("\n    }\n")]
    check("...where a view given its shape back is given storage again",
          "s.storage = wholePixels(b, sc);" in owed, True)
    view = gl[gl.index("- (NSInteger)drawableWidth {"):]
    view = view[:view.index("// GLKit's own -display binds")]
    check("...and where a GLKit view says its size without binding",
          ("ios32::wholePixels(self.layer.bounds.size, [self ios32GuestScale]).width;" in view,
           "ios32::wholePixels(self.layer.bounds.size, [self ios32GuestScale]).height;" in view),
          (True, True))
    # Nothing in the backend is left multiplying a layer's points out by hand.
    check("...and nowhere is a layer's size in pixels cut off instead",
          [line.strip() for line in gl.splitlines()
           if re.search(r"\(\s*(int|NSInteger|GLsizei)\s*\)\s*\(?[^;]*bounds[^;]*\*", line)
           or re.search(r"CGSizeMake\(\s*b\.width\s*\*", line)],
          [])


@tier("anywhere")
def check_a_drawable_keeps_its_storage_size() -> None:
    """A drawable keeps the size and scale its storage was given.

    UIKit keeps a CAMetalLayer behind a view in step with the view; a
    CAEAGLLayer's renderbuffer kept what its storage was given until the
    guest asked again. A guest that draws top-left shows the scale: its layer's
    1 became the screen's 3 when its view went into a window, and its
    1024-pixel game came out 341 points wide.
    """
    print("\na drawable keeps its storage size and scale")
    gl = read_source("core/src/metal_gl.mm")
    attach = gl[gl.index("bool metalGlAttachLayer(void* layer_ptr, std::string* err) {"):]
    attach = attach[:attach.index("\n}\n")]
    frame = gl[gl.index("bool ensureFrame() {"):]
    frame = frame[:frame.index("s.drawable = [[s.layer nextDrawable] retain];")]
    check("the size storage gave is kept, and put back before a frame",
          ("s.storage = s.layer.drawableSize;" in attach,
           "!CGSizeEqualToSize(s.layer.drawableSize, s.storage);" in frame,
           "layer.drawableSize = size;" in frame,
           "s.storage = CGSizeZero;" in gl),
          (True, True, True, True))
    check("...and the scale it was shown at",
          ("s.storage_scale = scale;" in attach,
           "s.layer.contentsScale != s.storage_scale" in frame,
           "if (scale > 0 && layer.contentsScale != scale) layer.contentsScale = scale;" in frame,
           "s.storage_scale = 0;" in gl),
          (True, True, True, True))
    # On the main thread, once at a time: written from the renderer's thread
    # frame after frame, the layer was two threads' to fight over.
    check("...put back on the main thread, one request at a time",
          ("if ((scale_off || size_off) && !s.keep_pending.exchange(true)) {" in frame,
           "dispatch_async(dispatch_get_main_queue(), ^{" in frame,
           "s.layer.contentsScale = s.storage_scale;" in frame),
          (True, True, False))
    # ...to the storage there is when the main thread gets to it. The request
    # waits a turn of the main run loop, and the guest may give the
    # renderbuffer storage again meanwhile -- a view scale of 2 and then a
    # renderbuffer from the layer, 960x640 @2. A copy taken at the asking put
    # the layer back to the 320x480 @1 of before, under the storage the guest
    # had just been told about.
    block = frame[frame.index("dispatch_async(dispatch_get_main_queue(), ^{"):]
    block = block[:block.index("});")]
    asked = frame[frame.index("if ((scale_off || size_off) && !s.keep_pending.exchange(true)) {"):
                  frame.index("dispatch_async(dispatch_get_main_queue(), ^{")]
    check("...as the storage is when it runs, not as it was when it was asked for",
          ("scale = s.storage_scale;" in asked or "size = s.storage;" in asked,
           "const State& now = S();" in block,
           "scale = now.storage_scale;" in block,
           "size = now.storage;" in block),
          (False, True, True, True))
    at = [block.find(line) for line in ("ios32::GlLock gl_lock;",
                                        "if (now.layer == layer) {",
                                        "size = now.storage;",
                                        "            }\n            if (scale > 0",
                                        "layer.drawableSize = size;")]
    check("...read under the renderer's lock, for the layer still drawn into, and written outside it",
          -1 not in at and at == sorted(at), True)


@tier("anywhere")
def check_the_scratch_ring_cannot_spin() -> None:
    """A draw's scratch growth is bounded and computed in 64 bits.

    A guest issued a draw whose size doubled the ring past 2^32; the 32-bit
    size wrapped to zero and the main thread spun for good.
    """
    print("\nthe scratch ring cannot spin")
    gl = read_source("core/src/metal_gl.mm")
    alloc = gl[gl.index("bool scratchAlloc(uint32_t bytes, id<MTLBuffer>* buf, uint32_t* offset) {"):]
    alloc = alloc[:alloc.index("\n}\n")]
    check("the want and the doubling are 64-bit and bounded, and a huge draw is dropped first",
          ("const uint64_t want = (uint64_t)aligned + bytes;" in alloc,
           "if (want > (1ull << 30)) {" in alloc,
           "uint64_t grow = " in alloc,
           'once("a draw asked for more vertex data than any frame could hold; it was dropped");' in gl),
          (True, True, True, True))


@tier("anywhere")
def check_a_read_error_is_the_guests() -> None:
    """An error the bridges read to say who raised it is kept for the guest.

    The AL bridge reads alGetError on the way into each of the first 400
    calls, and the GL bridge does under its trace. Reading one clears it, so a
    guest that asked straight after the call that failed was told nothing was
    wrong.
    """
    print("\na read error is the guest's")
    al = read_source("core/src/bridge/al_bridge.mm")
    gl = read_source("core/src/bridge/gles_bridge.mm")
    check("the read error is held, answered once, and dropped at teardown",
          ("if (!held_error_) held_error_ = e;" in al,
           "const ALenum e = held_error_ ? static_cast<ALenum>(held_error_) : later;" in al,
           "AL_GetError();  // sticky, and nothing of this session's is left to report it to\n    held_error_ = 0;" in al,
           "if (!held_gl_error_) held_gl_error_ = e;" in gl,
           "ret(held_gl_error_ ? held_gl_error_ : later);" in gl),
          (True, True, True, True, True))


@tier("anywhere")
def check_a_gpu_without_swizzle_widens() -> None:
    """GL_LUMINANCE, GL_ALPHA and GL_LUMINANCE_ALPHA where there is no swizzle.

    The renderer keeps them one and two bytes a texel and has the texture
    descriptor's swizzle read them back as RGBA. The iOS 16.4 simulator's
    Metal does not apply a swizzle -- it stops the process with "Texture
    Swizzle is not supported on this device" at the first such texture, and
    every game that has one took the launcher with it -- though it describes
    its GPU as Apple2 exactly as the 27.0 simulator does, which does apply
    one. So a simulator is believed from 26 on and the device is asked the
    family question Metal's tables answer (Apple2 and later, Mac2); without a
    swizzle the three formats are widened to RGBA8 the way they all were
    before it, white under GL_ALPHA included.
    """
    print("\na GPU without a swizzle widens")
    src = read_source("core/src/metal_gl.mm")
    fn = src[src.index("static bool textureSwizzleWorks(id<MTLDevice> dev) {"):]
    fn = fn[:fn.index("\n}\n")]
    check("the simulator before 26 is not asked",
          ("#if TARGET_OS_SIMULATOR" in fn, "@available(iOS 26.0, *)" in fn), (True, True))
    check("...and a device is asked about Apple2 and Mac2",
          ("MTLGPUFamilyApple2" in fn, "MTLGPUFamilyMac2" in fn, "IOS32_NOSWIZZLE" in fn),
          (True, True, True))
    check("the answer is kept with the device", "s.swizzle = textureSwizzleWorks(s.device);" in src,
          True)
    check("no descriptor is given a swizzle the device cannot apply",
          (src.count("d.swizzle = swizzleFor("),
           src.count("&& s.swizzle) d.swizzle = swizzleFor(")), (2, 2))
    layout = src[src.index("bool pixelLayout(GLenum format, GLenum type, PixLayout* out) {"):]
    layout = layout[:layout.index("case GL_RGB:")]
    check("without one the three are RGBA8 and not direct",
          layout.count("PixLayout{MTLPixelFormatRGBA8Unorm, 4, GL_"), 3)
    widen = src[src.index("(format == GL_LUMINANCE || format == GL_ALPHA || format == GL_LUMINANCE_ALPHA)) {"):]
    widen = widen[:widen.index("return true;")]
    check("...widened with alpha's white and luminance's opaque alpha",
          ("o[0] = o[1] = o[2] = 255;" in widen, "o[3] = s[0];" in widen,
           "format == GL_LUMINANCE_ALPHA ? s[1] : 255" in widen), (True, True, True))


@tier("anywhere")
def check_a_second_surface_is_a_second_guest() -> None:
    """Forgetting the fixed-function state is a new *guest*, not a new layer.

    The shim keeps one copy of the fixed-function state, so a portal app that
    hosts several games in one session has to have it forgotten between them
    -- one game's colour was left multiplying the game after it. That was done
    on "the drawable changed", remembered in a function-local static.

    Both halves of that are wrong and each costs a screen. The static is the
    *process's*, so the first surface of every session after the first looked
    like a second one; and the drawable changes whenever an app's own view is
    laid out again, so an app rebuilding its own layer looked like one too.
    Either way the state went while the guest that set it was still running,
    and its matrices went with it: a title screen came out as two red
    triangles on black from its second launch onwards, with every GL call it
    made identical to the run that worked.

    So the signal is a context that has never had a drawable, kept per
    session. A new game in a portal makes a context; an app relaying out its
    own view does not.
    """
    print("\na second surface is a second guest")
    gl = read_source("core/src/bridge/objc_bridge.mm")
    mt = read_source("core/src/metal_gl.mm")
    # The state is each context's now (see check_fixed_function_state_is_the_contexts),
    # so a second surface forgets at most its own context's: the OpenGL ES path
    # its own, and the Metal path nothing -- its contexts forget theirs as they go.
    for name, src in (("the OpenGL ES path", gl), ("the Metal path", mt)):
        check(f"{name} asks whether this context has had a drawable",
              "contexts_with_a_drawable" in src
              and ("gles_.ffForget((const void*)self);" in src
                   or "it has a fixed-function state of its own" in src), True)
        # The declarations, not the prose: both files explain what they used
        # to do, and a comment saying so must not read as the code doing it.
        check(f"...and {name} declares no last-drawable of its own",
              "static id last = nil;" in src
              or "void* last_drawable_" in src
              or "static id last_drawable" in src, False)
    # Per session on both sides: a bridge member on one, emptied by
    # metalGlReset on the other.
    check("...the OpenGL ES side's is a bridge member",
          "std::set<void*> contexts_with_a_drawable_;" in
          read_source("core/include/ios32/objc_bridge.h"), True)
    check("...and the Metal side's is emptied when a session starts",
          "g_contexts_with_a_drawable.clear();" in mt, True)
    # And a session that has ended forgets its own state, not the running
    # guest's. ios32ForgetFixedFunction() resolves to whichever GlesBridge
    # last ran ffBegin -- the live one -- and UIKit goes on laying out a
    # stopped guest's views for the rest of the process, so a -layoutSubviews
    # on one of those rebuilt its surface, arrived here on the old bridge and
    # wiped the matrix stacks of the app that had replaced it. That is the
    # same red triangles on black, under OpenGL ES, from the same sentence
    # written twice.
    arm = gl[gl.index("            if (ok && drawable &&"):]
    arm = arm[:arm.index("\n            }\n")]
    check("...and a stopped session forgets its own context's state, not the live one's",
          "gles_.ffForget((const void*)self);" in arm
          and "ios32ForgetFixedFunction();" not in arm
          and "ios32ForgetFixedFunction((" not in arm, True)
    check("...saying which session said so",
          "session %u" in arm, True)


@tier("mac")
def check_point_sprites_draw_as_sprites() -> None:
    """ES 1.1's point sprites, and a point size per point, as cocos2d draws a particle.

    CCParticleSystemPoint draws each particle as one GL_POINTS vertex: it turns
    GL_TEXTURE_COORD_ARRAY off, enables GL_POINT_SPRITE_OES, sets
    GL_COORD_REPLACE_OES through glTexEnvi, and gives every point its own size
    with glPointSizePointerOES. The shim answered none of that. It dropped the
    size array, refused the environment parameter (nine apps of pass 12 said
    so), and drew a point with no coordinate array untextured. Every particle
    came out as a one-pixel dot in the current colour.

    Into a texture, Metal's [[point_coord]] runs from the other edge, because
    the viewport is mirrored there; a program that reads gl_PointCoord is
    told so at fragment buffer one and turns t over.
    """
    print("\nES 1.1 point sprites")
    src = read_source("core/src/bridge/gles_bridge.mm")
    hdr = read_source("core/include/ios32/gles_bridge.h")
    check("the three OES enums are named",
          "constexpr GLenum kPointSpriteOES = 0x8861, kCoordReplaceOES = 0x8862;" in src
          and "constexpr GLenum kPointSizeArrayOES = 0x8B9C;" in src, True)
    check("glEnable(GL_POINT_SPRITE_OES) is kept, and answered by glIsEnabled",
          ("if (c == kPointSpriteOES) {\n            ff_.point_sprite_on = on;" in src,
           "case 0x8861 /* GL_POINT_SPRITE_OES */: return s.point_sprite ? 1 : 0;" in src
           and "s.point_sprite = ff_.point_sprite_on;" in src), (True, True))
    check("GL_COORD_REPLACE_OES is the active unit's, set and read back",
          ("if (target == kPointSpriteOES && pname == kCoordReplaceOES) {\n"
           "            unit.coord_replace = value != 0;" in src,
           "put(0, ff_.unit[ff_.active_unit].coord_replace ? 1.0f : 0.0f);" in src),
          (True, True))
    check("the point size array is client array seven",
          (": array == kPointSizeArrayOES ? 7" in src,
           "bool array_on[8]" in hdr, "ClientArray array_[8];" in hdr), (True, True, True))
    body = src[src.index('if (sym == "_glPointSizePointerOES") {'):]
    body = body[:body.index("return true;\n    }")]
    check("glPointSizePointerOES points attribute seven at one unnormalised component",
          "glVertexAttribPointer(7, 1, type, GL_FALSE, stride, addr);" in body, True)
    check("...which every variant binds as a_point_size",
          'glBindAttribLocation(prog, 7, "a_point_size");' in src, True)
    vs = src[src.index("std::string ffVertexSource("):src.index("std::string ffFragmentSource(")]
    check("a per-point size is read and clamped to glPointParameter's range",
          ('if (size_array) s += "attribute float a_point_size;\\nuniform vec2 u_point_range;\\n";'
           in vs,
           "gl_PointSize = clamp(a_point_size, u_point_range.x, u_point_range.y);" in vs),
          (True, True))
    check("unit zero samples at gl_PointCoord under a sprite",
          'u == 0 ? (sprite0 ? "gl_PointCoord" : "v_texcoord")' in src, True)
    bind = src[src.index("bool GlesBridge::ffBind() {"):]
    bind = bind[:bind.index("glUseProgram(ff_.program[variant]);")]
    check("a sprite is textured without a coordinate array, and only for GL_POINTS",
          ("ff_.point_sprite_on && ff_.drawing_points && ff_.unit[0].coord_replace;" in bind,
           "bool textured = ff_.unit[0].enabled && (ff_.array_on[1] || sprite0);" in bind),
          (True, True))
    check("...and the sprite and the size are variant bits of their own",
          ("(textured && sprite0 ? 512 : 0)" in bind,
           "(ff_.drawing_points && ff_.array_on[7] ? 1024 : 0)" in bind,
           "static constexpr int kVariants = 8192;" in hdr), (True, True, True))
    check("both draw calls say whether they draw points",
          src.count("ff_.drawing_points = mode == GL_POINTS;"), 2)
    check("the draw-texture quad is not a point",
          "const bool was_points = ff_.drawing_points;\n    ff_.drawing_points = false;" in src,
          True)

    msl = read_source("core/src/glsl_msl.cpp")
    mgl = read_source("core/src/metal_gl.mm")
    check("a program reading gl_PointCoord is marked, which the door hands on",
          "prog.uses_point_coord = r->uses_point_coord;" in msl, True)
    check("...by the translator, and the entry point asks the mark",
          ("self.found.uses_point_coord = true;" in rust_glsl("emit.rs"),
           # And a program that takes dFdy, whose sign is the target's too.
           "reflection.uses_point_coord = found.uses_point_coord || found.uses_dfdy;" in rust_glsl("lib.rs"),
           "entry::entry_points(&linked, &layout, &arrays, &boundary, found, &mut out)?;" in rust_glsl("lib.rs")
           and "let pc_flip = reads_point_coord || found.uses_dfdy;" in rust_glsl("entry.rs")), (True, True, True))
    check("...and the backend tells it, at fragment buffer one, when the target is a texture",
          "const float flip = s.rt_default ? 0.0f : 1.0f;\n"
          "        [s.enc setFragmentBytes:&flip length:sizeof flip atIndex:1];" in mgl, True)
    if GLSLC.exists():
        with tempfile.TemporaryDirectory() as tmp:
            tmp = Path(tmp)
            (tmp / "vs.glsl").write_text(
                "attribute vec4 a_position;\nattribute float a_point_size;\n"
                "uniform vec2 u_point_range;\nvoid main() {\n"
                "  gl_PointSize = clamp(a_point_size, u_point_range.x, u_point_range.y);\n"
                "  gl_Position = a_position;\n}\n")
            (tmp / "fs.glsl").write_text(
                "precision mediump float;\nuniform sampler2D u_texture;\n"
                "void main() { gl_FragColor = texture2D(u_texture, gl_PointCoord); }\n")
            (tmp / "flat.glsl").write_text(
                "precision mediump float;\nvoid main() { gl_FragColor = vec4(1.0); }\n")
            r = subprocess.run([str(GLSLC), str(tmp / "vs.glsl"), str(tmp / "fs.glsl")],
                               capture_output=True, text=True)
            check("a sprite's fragment entry takes the flag and turns t over",
                  ("constant float& _pointCoordFlip [[buffer(1)]]" in r.stdout,
                   "if (_pointCoordFlip != 0.0) _pointCoord.y = 1.0 - _pointCoord.y;" in r.stdout),
                  (True, True))
            q = subprocess.run([str(GLSLC), str(tmp / "vs.glsl"), str(tmp / "flat.glsl")],
                               capture_output=True, text=True)
            check("...and a program that does not read gl_PointCoord takes nothing at one",
                  (q.returncode, "[[buffer(1)]]" in q.stdout), (0, False))
            m = subprocess.run(["xcrun", "-sdk", "iphonesimulator", "metal", "-x", "metal",
                                "-c", "-", "-o", "/dev/null"],
                               input=r.stdout, capture_output=True, text=True)
            if m.returncode == 0 or "not found" not in (m.stderr or ""):
                check("Metal accepts the sprite's translation", m.returncode, 0)
    gd = read_source("core/src/gl_diff.mm")
    check("gl_diff draws one cocos2d particle through both arms",
          ('cs.push_back({"ff-point-sprite",' in gd,
           'cx.gl1("_glPointSizePointerOES", {GL_FLOAT, 0, size});' in gd), (True, True))


@tier("anywhere")
def check_a_scissored_clear_writes_the_stencil() -> None:
    """glClear(GL_STENCIL_BUFFER_BIT) under a scissor box clears the stencil in it.

    A scissored or colour-masked clear is drawn as a quad (clearWithQuad),
    because a Metal load action covers the whole attachment. That quad drew
    the colour and the depth and left the stencil, which the log said as "a
    scissored stencil clear is not implemented" in twelve apps of pass 12. The
    quad now writes the stencil through a state of its own: always passes,
    replaces on every outcome, reference the clear value, write masks the
    guest's -- the guest's own test and ops being the mask that is cleared.
    """
    print("\na scissored clear writes the stencil")
    src = read_source("core/src/metal_gl.mm")
    body = src[src.index("void clearWithQuad(bool color, bool depth, bool stencil) {"):]
    body = body[:body.index("\n}\n")]
    check("the quad clear takes the stencil",
          ("f.func = GL_ALWAYS;" in body, "f.sfail = f.zfail = f.zpass = GL_REPLACE;" in body),
          (True, True))
    check("...through the guest's write masks, with the clear value as the reference",
          ("dk.front.write_mask = C().depth_key.front.write_mask;" in body,
           "dk.back.write_mask = C().depth_key.back.write_mask;" in body,
           "[s.enc setStencilReferenceValue:(uint32_t)C().clear_stencil & 0xFFu];" in body),
          (True, True, True))
    check("...and the encoder cache is emptied after it, so the next draw sets its own",
          "s.encstate = EncCache();" in body, True)
    check("glClear hands the stencil to it rather than saying it is not done",
          ("clearWithQuad(color, depth, sten);" in src,
           "a scissored stencil clear is not implemented" in src), (True, False))
    gd = read_source("core/src/gl_diff.mm")
    check("gl_diff clears a mask through a scissor with the test still keeping",
          'cs.push_back({"stencil-cleared-scissored",' in gd, True)


@tier("anywhere")
def check_fixed_function_state_is_the_contexts() -> None:
    """ES 1.1's state is kept per context, and switching contexts switches it.

    A guest may make a second context for an editor of its own and go back to
    the game's. The shim's one copy of the state was wiped when the second
    context took a surface, GL_TEXTURE_2D went with it, and every draw after
    that was a flat white quad.
    """
    print("\nfixed-function state is the context's")
    gb = read_source("core/src/bridge/gles_bridge.mm")
    gh = read_source("core/include/ios32/gles_bridge.h")
    mt = read_source("core/src/metal_gl.mm")
    follow = gb[gb.index("void GlesBridge::ffFollowContext() {"):]
    follow = follow[:follow.index("\n}\n")]
    check("a saved state per context, and the current one put away and the next taken out",
          ("std::unordered_map<const void*, FixedFunction> ff_saved_;" in gh,
           "if (ff_owner_known_) ff_saved_[ff_owner_] = ff_;" in follow,
           "ff_ = it->second;" in follow,
           "ffReset();" in follow),
          (True, True, True, True))
    check("...followed on every GL entry point, by the backend's own current context",
          ('if (sym.startsWith("_gl")) ffFollowContext();' in gb,
           "if (metalGlActive()) return metalGlCurrentContext();" in gb,
           "return currentContextOf(guestKey());" in mt),
          (True, True, True))
    dealloc = mt[mt.index("ios32::forgetContext((const void*)self);"):]
    dealloc = dealloc[:dealloc.index("[super dealloc];")]
    check("...and a Metal context's state goes with it, not at a second surface",
          ("ios32::ios32ForgetFixedFunction((const void*)self);" in dealloc,
           "ios32::ios32ForgetFixedFunction();" in mt),
          (True, False))


@tier("anywhere")
def check_each_gl_view_keeps_its_own_layer() -> None:
    """A second GL view's storage does not take the first view's frames.

    The Metal backend had one layer. A guest that gives a second, smaller view
    storage from a second context and then draws the game into its full-screen
    view had every frame presented into the smaller view's layer, and the
    game's view stayed white.
    """
    print("\neach GL view keeps its own layer")
    mg = read_source("core/src/metal_gl.mm")
    attach = mg[mg.index("bool metalGlAttachLayer(void* layer_ptr, std::string* err) {"):]
    attach = attach[:attach.index("\n}\n")]
    check("a renderbuffer remembers its layer, and a layer one still names is kept, not retired",
          ("r.layer = (const void*)s.layer;" in attach,
           "if (r.drawable && r.layer == (const void*)s.layer) named = true;" in attach,
           "k = State::KeptLayer{s.storage, s.storage_scale, s.fb_w, s.fb_h, s.depth};" in attach,
           "auto again = s.kept_layers.find(layer);" in attach),
          (True, True, True, True))
    follow = mg[mg.index("static void followTheBoundDrawable(GLuint rbo) {"):]
    follow = follow[:follow.index("\n}\n")]
    check("...a draw into another layer's renderbuffer moves the drawable there, presenting what was pending",
          ("CAMetalLayer* want = keptLayerOf(rbo);" in follow,
           "[cmd presentDrawable:drawable];" in follow,
           "s.layer = want;" in follow,
           "s.depth = to.depth;" in follow,
           "followTheBoundDrawable(boundColourRenderbuffer());\n    if (s.drawable) return true;" in mg,
           "if (!s.kept_layers.empty()) followTheBoundDrawable(boundColourRenderbuffer());" in mg),
          (True, True, True, True, True, True))
    present = mg[mg.index("void metalGlPresent() {"):]
    present = present[:present.index("watchTheTurn();")]
    check("...a present of a kept layer's renderbuffer presents nothing, and teardown retires every kept layer",
          ("if (keptLayerOf(C().bound_rbo)) return;" in present,
           "for (auto& [layer, kept] : s.kept_layers) {\n        retireLayer(layer);" in mg),
          (True, True))


@tier("anywhere")
def check_a_clear_only_frame_reaches_a_kept_layer() -> None:
    """A present of a kept layer's renderbuffer performs the clear owed to it
    before it decides there is nothing to present.

    A draw moves the drawable back to a layer another GL view displaced; a
    clear waits for a pass and moves nothing. A guest whose frames were a clear
    and a present, after a second view of its own had taken storage, had every
    one of them dropped at the present: its layer was still the kept one.
    """
    print("\na clear-only frame reaches a kept layer")
    src = read_source("core/src/metal_gl.mm")
    present = src[src.index("void metalGlPresent() {\n"):]
    present = present[:present.index("\n}\n")]
    kept = present[present.index("if (keptLayerOf(C().bound_rbo)) {"):]
    kept = kept[:kept.index("\n    }\n")]
    check("the owed clear is performed when the bound framebuffer draws into that renderbuffer",
          "if (boundColourRenderbuffer() == C().bound_rbo) performPendingClear();" in kept, True)
    check("...and the present is dropped only if the layer is still a kept one after it",
          (kept.index("performPendingClear();") < kept.index("if (keptLayerOf(C().bound_rbo)) return;"),
           "\n    if (keptLayerOf(C().bound_rbo)) return;\n" in present),
          (True, False))
    enc = src[src.index("bool ensureEncoder() {"):]
    enc = enc[:enc.index("\n}\n")]
    check("the pass a clear opens follows the bound framebuffer to its layer",
          "if (!s.kept_layers.empty()) followTheBoundDrawable(boundColourRenderbuffer());" in enc,
          True)


@tier("anywhere")
def check_a_projection_made_before_the_turn_back_is_exchanged() -> None:
    """A flat projection spanning the surface a view had before it was turned back is drawn with the spans exchanged.

    A cocos2d director set glOrthof 0 1024 0 768 once from its view's first,
    landscape frame. After watchTheTurn gave the view its portrait shape back,
    the scene went 1024 across into 768 and 768 up into 1024: the right-hand
    side cut and the bottom quarter of the window black. On a device the
    surface, and the projection made from it, were 768x1024.
    """
    print("\na projection made before the turn back is exchanged")
    mg = read_source("core/src/metal_gl.mm")
    back = mg[mg.index("bool metalGlTurnedBackFrom(int* w, int* h, float* scale) {"):]
    back = back[:back.index("\n}\n")]
    check("the renderer says the size before the turn while the drawable is bound",
          ("if (!s.active || !s.rt_default || s.turned_w <= 0 || s.turned_w == s.turned_h)" in back,
           "if (w) *w = s.turned_w;" in back,
           "bool metalGlTurnedBackFrom(int*, int*, float*) { return false; }" in mg),
          (True, True, True))
    gb = read_source("core/src/bridge/gles_bridge.mm")
    span = gb[gb.index("static bool orthoSpanning(const float* p, float w, float h) {"):]
    span = span[:span.index("\n}\n")]
    check("...a flat ortho only, either way up",
          ("for (int i : {1, 2, 3, 4, 6, 7, 8, 9, 11})" in span,
           "return close(fabsf(p[0]), 2.0f / w) && close(fabsf(p[5]), 2.0f / h);" in span),
          (True, True))
    draw = gb[gb.index("        const float* proj = ff_.stack[1][ff_.top[1]];"):]
    draw = draw[:draw.index("metalGlNoteFixedFunctionMvp(mvp);")]
    check("...its spans exchanged in the product, in pixels or points, the guest's matrix kept",
          ("orthoSpanning(proj, tw / sc, th / sc)" in draw,
           "exchanged[0] *= (float)tw / (float)th;" in draw,
           "exchanged[5] *= (float)th / (float)tw;" in draw,
           "matMul(proj, ff_.stack[0][ff_.top[0]], mvp);" in draw,
           "ff_.stack[1][ff_.top[1]][" not in draw),
          (True, True, True, True, True))

    def ortho(l, r, b, t, n, f):
        m = [0.0] * 16
        m[0], m[5], m[10] = 2 / (r - l), 2 / (t - b), -2 / (f - n)
        m[12], m[13], m[14], m[15] = -(r + l) / (r - l), -(t + b) / (t - b), -(f + n) / (f - n), 1.0
        return m

    def mul(a, b):
        return [sum(a[4 * k + i] * b[4 * c + k] for k in range(4)) for c in range(4) for i in range(4)]

    # cocos2d's landscape turn about the frame it reads: translate (w/2, h/2),
    # rotate +90, translate (-h/2, -w/2), with the frame a device had, 768x1024.
    w, h = 768.0, 1024.0
    turn = mul(mul([1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, w / 2, h / 2, 0, 1],
                   [0, 1, 0, 0, -1, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1]),
               [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, -h / 2, -w / 2, 0, 1])

    def corners(p):
        m = mul(p, turn)
        return [tuple(round(m[r] * x + m[4 + r] * y + m[12 + r], 3) for r in range(2))
                for x, y in ((0, 0), (1024, 0), (0, 768), (1024, 768))]

    made = ortho(0, 1024, 0, 768, -1000, 1000)
    fixed = list(made)
    fixed[0] *= 1024 / 768
    fixed[5] *= 768 / 1024
    check("...which puts the 1024x768 scene's corners on the drawable's",
          (corners(made) == corners(ortho(0, 768, 0, 1024, -1000, 1000)),
           sorted(corners(fixed)) == [(-1.0, -1.0), (-1.0, 1.0), (1.0, -1.0), (1.0, 1.0)]),
          (False, True))


@tier("anywhere")
def check_a_face_on_perspective_turned_a_quarter_reads_as_turned() -> None:
    """A perspective looking straight down z with a quarter turn on the modelview is read as a turn.

    A cocos2d 0.99 director projects with gluPerspective and gluLookAt from
    above the middle of its surface, and for a landscape device turns its
    scene a quarter on the modelview each frame. Its GL view, put straight
    into the window, was portrait on a device; here it was turned to the
    landscape window and its scene drawn on its side, because only a flat
    projection counted as evidence and the view was never given its portrait
    shape back.
    """
    print("\na face-on perspective turned a quarter reads as turned")
    gl = read_source("core/src/metal_gl.mm")
    note = gl[gl.index("void metalGlNoteFixedFunctionMvp(const float* m) {"):]
    note = note[:note.index("\n}\n")]
    check("the renderer skips a draw only for a divisor that takes x or y",
          ("if (fabsf(m[3]) > 1e-4f || fabsf(m[7]) > 1e-4f) return;" in note,
           "m[11]" not in note,
           "const float eps = 1e-5f;" in note),
          (True, True, True))

    def mul(a, b):
        return [sum(a[4 * k + i] * b[4 * c + k] for k in range(4)) for c in range(4) for i in range(4)]

    def ident():
        return [1.0 if i % 5 == 0 else 0.0 for i in range(16)]

    def move(x, y, z):
        m = ident()
        m[12], m[13], m[14] = x, y, z
        return m

    def roll(deg):
        c, s = math.cos(math.radians(deg)), math.sin(math.radians(deg))
        m = ident()
        m[0], m[1], m[4], m[5] = c, s, -s, c
        return m

    def perspective(aspect):  # gluPerspective(60, aspect, 0.5, 1500)
        ymax = 0.5 * math.tan(math.radians(30))
        m = [0.0] * 16
        m[0], m[5] = 0.5 / (ymax * aspect), 0.5 / ymax
        m[10], m[11], m[14] = -1501.5 / 1499.5, -1.0, -1500.0 / 1499.5
        return m

    def look(eye, centre, up):  # gluLookAt
        f = [c - e for c, e in zip(centre, eye)]
        n = math.sqrt(sum(v * v for v in f))
        f = [v / n for v in f]
        s = [f[1] * up[2] - f[2] * up[1], f[2] * up[0] - f[0] * up[2], f[0] * up[1] - f[1] * up[0]]
        n = math.sqrt(sum(v * v for v in s))
        s = [v / n for v in s]
        u = [s[1] * f[2] - s[2] * f[1], s[2] * f[0] - s[0] * f[2], s[0] * f[1] - s[1] * f[0]]
        m = ident()
        m[0], m[4], m[8] = s
        m[1], m[5], m[9] = u
        m[2], m[6], m[10] = (-v for v in f)
        return mul(m, move(*(-v for v in eye)))

    def director(w, h, quarter):  # setProjection: 3D, then applyOrientation
        mv = look((w / 2, h / 2, h / 1.1566), (w / 2, h / 2, 0), (0, 1, 0))
        if quarter:
            mv = mul(mul(mul(mv, move(w / 2, h / 2, 0)), roll(quarter)), move(-h / 2, -w / 2, 0))
        return mul(perspective(w / h), mv)

    def read(m):  # metalGlNoteFixedFunctionMvp, as the source says
        if abs(m[3]) > 1e-4 or abs(m[7]) > 1e-4:
            return "skipped"
        eps = 1e-5
        if abs(m[0]) < eps and abs(m[5]) < eps and abs(m[1]) > eps and abs(m[4]) > eps:
            return "turned"
        if abs(m[1]) < eps and abs(m[4]) < eps and abs(m[0]) > eps and abs(m[5]) > eps:
            return "flat"
        return "neither"

    check("...a director's quarter turn either way into a turned 960x640 or 1024x768 surface",
          (read(director(960, 640, -90)), read(director(960, 640, 90)), read(director(1024, 768, -90))),
          ("turned", "turned", "turned"))
    check("...a director that does not turn, and a sprite slanted on a turned one",
          (read(director(480, 320, 0)), read(mul(director(960, 640, -90), roll(37)))),
          ("flat", "neither"))
    oblique = look((0, -10, 10), (0, 0, 0), (0, 0, 1))
    check("...and a 3D camera looking down at a slant, rolled a quarter or not, is never read",
          (read(mul(perspective(1.5), oblique)), read(mul(perspective(1.5), mul(roll(90), oblique)))),
          ("skipped", "skipped"))


@tier("anywhere")
def check_a_reserved_texture_name_is_not_a_texture() -> None:
    """glIsTexture says no to a name glGenTextures reserved until something binds it.

    A loader thread may upload an image only into a name that glIsTexture says
    is not a texture yet; the Metal arm answered every reserved name as one, so
    nothing was ever uploaded and every draw sampled opaque black.
    """
    print("\na reserved texture name is not a texture")
    mg = read_source("core/src/metal_gl.mm")
    fn = mg[mg.index("GLboolean ios32_glIsTexture(GLuint texture) {"):]
    fn = fn[:fn.index("\n}\n")]
    bind = mg[mg.index("void noteBindTexture(GLenum target, GLuint texture) {"):]
    bind = bind[:bind.index("\n}\n")]
    check("a texture once bound, or given storage, and not before",
          ("it != S().textures.end() && (it->second.bound || it->second.tex)" in fn,
           "t.bound = true;" in bind,
           bind.index("if (!texture) return;") < bind.index("t.bound = true;"),
           "S().textures.count(texture) ? GL_TRUE" not in fn),
          (True, True, True, True))
    diff = read_source("core/src/gl_diff.mm")
    case = diff[diff.index('cs.push_back({"is-texture-before-bind",'):]
    case = case[:case.index("}});")]
    check("...and the differential harness asks both arms the same four questions",
          (case.count("expect(glIsTexture(t) == GL_FALSE") == 2,
           case.count("expect(glIsTexture(t) == GL_TRUE") == 2,
           "if (!bad.empty()) cx.refuse(bad);" in case),
          (True, True, True))


@tier("anywhere")
def check_a_draw_samples_unit_zero_whichever_unit_is_active() -> None:
    """The ES 1.1 shim asks whether unit 0 has an image, not the active unit.

    A fixed-function draw samples unit 0 (and unit 1 when it is on) whatever
    glActiveTexture last selected. A guest that keeps its texture units as a
    stack draws with the unit above its texture selected; the shim asked the
    backend about the active unit, heard "nothing bound", and switched
    texturing off for every draw -- white boxes where the pictures were, 300
    uploads and not one of them sampled.
    """
    print("\na draw samples unit 0 whichever unit is active")
    header = read_source("core/include/ios32/metal_gl.h")
    metal = read_source("core/src/metal_gl.mm")
    bridge = read_source("core/src/bridge/gles_bridge.mm")
    diff = read_source("core/src/gl_diff.mm")
    check("the backend is asked about a unit by number",
          ("bool metalGlUnitTextureHasImage(int unit);" in header,
           "metalGlBoundTextureHasImage" in header + metal + bridge),
          (True, False))
    impl = metal[metal.index("bool metalGlUnitTextureHasImage(int unit) {"):]
    impl = impl[:impl.index("\n}\n")]
    check("...and answers for that unit's binding, not the active one's",
          ("unitTexture(C(), unit, false)" in impl, "active_unit" in impl), (True, False))
    check("...which is unit 0 for the shim's textured draw",
          "if (textured && !metalGlUnitTextureHasImage(0)) textured = false;" in bridge, True)
    case = diff[diff.index('"ff-texture-other-unit-active"'):]
    case = case[:case.index("cs.push_back(", 10)]
    check("the differential harness draws unit 0's texture with unit 1 active and reads it back",
          (case.index('"_glActiveTexture", {GL_TEXTURE1}') < case.index('"_glDrawArrays"'),
           "if (seen.size() != 4)" in case, "cx.refuse(" in case),
          (True, True, True))


@tier("anywhere")
def check_texture_name_zero_is_the_contexts_default_texture() -> None:
    """Texture name zero takes an image and is sampled; it is each context's own.

    In ES 1.1 and 2.0 a binding of zero is not "no texture": it names the
    context's default texture object for the target, and that object is
    uploaded to, given parameters, copied into and sampled like any other. A
    guest with one picture never generates a name. Here zero found no texture,
    glTexImage2D raised GL_INVALID_OPERATION, and every draw after it came out
    untextured -- a whole screen of one flat colour.
    """
    print("\ntexture name zero is the context's default texture")
    src = read_source("core/src/metal_gl.mm")
    i = src.index("struct GlContext {")
    ctx = src[i:src.index("\n};\n", i)]
    i = src.index("struct State {")
    state = src[i:src.index("\n};\n", i)]
    check("a context holds a default texture per target, and the sharegroup does not",
          ("    Tex default_tex[2];\n" in ctx, "default_tex" in state), (True, False))
    i = src.index("Tex* unitTexture(GlContext& c, int unit, bool cube) {")
    fn = src[i:src.index("\n}\n", i)]
    check("a binding of zero resolves to it, for the 2D target and the cube map alike",
          ("const GLuint name = (cube ? c.unit_cube : c.unit_texture)[unit & 15];" in fn,
           "Tex& t = c.default_tex[cube ? 1 : 0];" in fn, "t.cube = cube;" in fn,
           fn.index("if (!name) {") < fn.index("s.textures.find(name)")),
          (True, True, True, True))
    i = src.index("Tex* boundTexture(GLenum target = GL_TEXTURE_2D) {")
    bound = src[i:src.index("\n}\n", i)]
    check("every upload, parameter and copy reaches it: the bound texture is never null for zero",
          ("return unitTexture(c, c.active_unit, isCubeTarget(target));" in bound,
           "return nullptr" in bound), (True, False))
    i = src.index("void noteTextureImage(GLenum target, GLint level, GLsizei width, GLsizei height) {")
    note = src[i:src.index("\n}\n", i)]
    check("...and an image given to it is an image, whichever backend is drawing",
          ("Tex* t = unitTexture(c, c.active_unit, isCubeTarget(target));" in note,
           "t->has_image = true;" in note), (True, True))
    i = src.index("bool metalGlUnitTextureHasImage(int unit) {")
    has = src[i:src.index("\n}\n", i)]
    check("...so the ES 1.1 shim's textured draw sees it on unit 0",
          "const Tex* t = unitTexture(C(), unit, false);" in has, True)
    i = src.index("for (const SamplerSlot& bound : p.sampler_slots) {")
    loop = src[i:src.index("if (dump_this_flat) dumping = true;", i)]
    check("a draw samples it through the same question",
          ("Tex* t = unitTexture(ctx, unit, u.is_cube);" in loop, "s.textures.find(" in loop),
          (True, False))
    # Its storage is the context's to let go: when the context is released,
    # and when the session ends.
    i = src.index("void releaseDefaultTextures(GlContext& c) {")
    rel = src[i:src.index("\n}\n", i)]
    forget = src[src.index("void forgetContext(const void* ctx) {"):]
    forget = forget[:forget.index("\n}\n")]
    reset = src[src.index("for (auto& [key, c] : g_contexts) releaseDefaultTextures(c);"):]
    check("its storage goes with the context, and with the session",
          ("[t.depth_view release];" in rel, "[t.tex release];" in rel,
           "[t.smp release];" in rel,
           forget.index("releaseDefaultTextures(gone->second);") < forget.index("g_contexts.erase(gone);"),
           reset.index("releaseDefaultTextures(c);") < reset.index("g_contexts.clear();")),
          (True, True, True, True, True))
    i = src.index("void noteBindTexture(GLenum target, GLuint texture) {")
    bind = src[i:src.index("\n}\n", i)]
    gen = src[src.index("void ios32_glGenTextures(GLsizei n, GLuint* textures) {"):]
    gen = gen[:gen.index("\n}\n")]
    check("zero is still no name: a bind of it makes no entry, and glGenTextures takes from one",
          (bind.index("if (!texture) return;") < bind.index("s.textures[texture]"),
           "textures[i] = S().texture_names.take();" in gen),
          (True, True))
    check("glGetIntegerv answers the cube map binding as it does the 2D one",
          "case GL_TEXTURE_BINDING_CUBE_MAP: *params = (GLint)C().unit_cube[C().active_unit]; break;"
          in src, True)
    diff = read_source("core/src/gl_diff.mm")
    case = diff[diff.index('cs.push_back({"default-texture-sampled",'):]
    case = case[:case.index("cs.push_back(", 10)]
    check("the differential harness uploads to zero, updates it, draws and reads four colours back",
          ("glBindTexture(GL_TEXTURE_2D, 0);" in case, "glGenTextures" in
           case[:case.index("glTexImage2D(")],
           case.index("glTexImage2D(") < case.index("glTexSubImage2D(") < case.index("drawQuad("),
           "if (seen.size() != 4 || !seen.count(0xffffffffu))" in case, "cx.refuse(" in case),
          (True, False, True, True, True))
    case = diff[diff.index('cs.push_back({"ff-default-texture",'):]
    case = case[:case.index("cs.push_back(", 10)]
    check("...and the same through the ES 1.1 shim",
          ("glBindTexture(GL_TEXTURE_2D, 0);" in case, "glGenTextures" in case,
           case.index("glTexImage2D(") < case.index('"_glDrawArrays"'),
           "if (seen.size() != 4)" in case),
          (True, False, True, True))


@tier("anywhere")
def check_the_es1_blend_factors_are_read_back() -> None:
    """GL_BLEND_SRC and GL_BLEND_DST answer the factors glBlendFunc set.

    ES 1.1 has one pair of blend factors and reads them back by these two
    names; ES 2.0 split the pair and dropped the names. A particle system of
    a 2008 engine saves the pair with glGetIntegerv, blends additively and
    restores what it read. Passed to the ES 2.0 side the query answered a
    zero (the stand-in) or GL_INVALID_ENUM (the driver), the restore was
    glBlendFunc(GL_ZERO, GL_ZERO), and everything drawn from the first
    particle on was black. The shim answers the two names with the colour
    pair, for the integer, float and boolean forms.
    """
    print("\nES 1.1's names for the blend factors are answered")
    src = read_source("core/src/bridge/gles_bridge.mm")
    check("the two names are ES 1.1's",
          "constexpr GLenum kBlendDstQuery = 0x0BE0, kBlendSrcQuery = 0x0BE1;" in src, True)
    check("...and stand for the colour pair by the names ES 2.0 kept, in each of the three gets",
          ("return pname == kBlendSrcQuery ? GL_BLEND_SRC_RGB : pname == kBlendDstQuery ? "
           "GL_BLEND_DST_RGB : pname;" in src,
           src.count("const GLenum p = blendFactorName(a.u());")), (True, 3))
    metal = read_source("core/src/metal_gl.mm")
    check("the stand-in answers the colour pair it was asked for",
          ("case GL_BLEND_SRC_RGB: *params = (GLint)C().blend.src; break;" in metal,
           "case GL_BLEND_DST_RGB: *params = (GLint)C().blend.dst; break;" in metal),
          (True, True))
    diff = read_source("core/src/gl_diff.mm")
    at = diff.find('cs.push_back({"ff-blend-factors-read-back",')
    case = diff[at:diff.index("}});", at)] if at >= 0 else ""
    check("the differential harness reads the pair, changes it, restores it and draws",
          ('cx.gl1("_glGetIntegerv", {kGlBlendDst, saved});' in case,
           "if (src != GL_SRC_ALPHA || dst != GL_ONE_MINUS_SRC_ALPHA) {" in case,
           -1 < case.find('cx.gl1("_glBlendFunc", {GL_SRC_ALPHA, GL_ONE});')
           < case.find('cx.gl1("_glBlendFunc", {src, dst});')
           < case.find('"_glDrawArrays"')),
          (True, True, True))


@tier("anywhere")
def check_the_client_active_texture_is_read_back_and_a_bad_one_refused() -> None:
    """GL_CLIENT_ACTIVE_TEXTURE answers the unit's name; a selector that is none is an error.

    An engine saves the client selector with glGetIntegerv and restores it
    with glClientActiveTexture. The query went to an ES 2.0 driver that has
    never heard of it and came back zero; zero put back selected the unit the
    shim does not model, and every glTexCoordPointer after it was dropped --
    each textured draw had no texture coordinate array. The shim answers the
    query from its own selector, and a selector that names no unit raises
    GL_INVALID_ENUM and changes nothing, as GL's does.
    """
    print("\nthe client active texture is read back, and a bad selector is refused")
    src = read_source("core/src/bridge/gles_bridge.mm")
    check("the query and the range of selectors have names",
          ("constexpr GLenum kClientActiveTexture = 0x84E1;" in src,
           "constexpr int kTextureEnums = 32;" in src), (True, True))
    check("the gets answer GL_TEXTURE0 plus the client unit, from the shim's own state",
          "case kClientActiveTexture: return one(GL_TEXTURE0 + ff_.client_unit);" in src, True)
    i = src.index('if (sym == "_glClientActiveTexture") {')
    fn = src[i:src.index('if (sym == "_glVertexPointer"', i)]
    bad = fn.index("if (u < 0 || u >= kTextureEnums) {")
    check("glClientActiveTexture refuses what is no unit's name and leaves the selector alone",
          ("if (!held_gl_error_) held_gl_error_ = GL_INVALID_ENUM;" in fn,
           bad < fn.index("return true;") < fn.index("ff_.client_unit =")),
          (True, True))
    check("...while a unit past the two this models still lands in the bin",
          "ff_.client_unit = u > FixedFunction::kTexUnits ? FixedFunction::kTexUnits : u;" in fn,
          True)
    i = src.index('if (sym == "_glActiveTexture") {')
    act = src[i:src.index('if (sym == "_glIsTexture")', i)]
    check("glActiveTexture keeps its unit too when the selector is no unit's name",
          ("if (u >= 0 && u < kTextureEnums)\n"
           "            ff_.active_unit = u > FixedFunction::kTexUnits ? FixedFunction::kTexUnits : u;"
           in act, "glActiveTexture(which);" in act), (True, True))
    metal = read_source("core/src/metal_gl.mm")
    check("the active unit is answered as its name",
          "case GL_ACTIVE_TEXTURE: *params = GL_TEXTURE0 + C().active_unit; break;" in metal, True)
    diff = read_source("core/src/gl_diff.mm")
    case = diff[diff.index('cs.push_back({"ff-client-active-texture-restored",'):]
    case = case[:case.index("}});")]
    check("the differential harness reads the selector, restores it, offers zero and draws textured",
          ('cx.gl1("_glGetIntegerv", {kGlClientActiveTexture, saved});' in case,
           "if (first != GL_TEXTURE0) {" in case,
           case.index('cx.gl1("_glClientActiveTexture", {first});')
           < case.index('cx.gl1("_glClientActiveTexture", {0});')
           < case.index("if (cx.cpu.r[0] != GL_INVALID_ENUM) {")
           < case.index('"_glTexCoordPointer"') < case.index('"_glDrawArrays"'),
           "if (seen.size() != 4)" in case),
          (True, True, True, True))


@tier("anywhere")
def check_gl_names_are_per_kind_and_start_at_one() -> None:
    """Each kind of GL object is named from 1, a deleted name is handed out again, lowest first.

    GL keeps a namespace per kind -- textures, buffers, framebuffers,
    renderbuffers, vertex arrays, and one shared by shaders and programs --
    and a new sharegroup starts each at 1. The Metal backend had one counter
    for every kind and never reset it. A guest that indexes a table of
    twenty rows by texture name had textures 3 to 22 in its first session and
    29 to 44 in its second, the rows past 20 lie beyond the object, and the writes
    landed on what was beside it.

    And the driver hands a deleted name out again, the lowest first, skipping
    one a bind made an object (asked of the simulator's OpenGL ES). A counter
    per kind that only climbed gave a guest whose view makes its framebuffer
    again in -layoutSubviews names it never had on a device, and every draw
    went into a colour target in a depth format.
    """
    print("\nGL names are per kind, start at one and are handed out again")
    src = read_source("core/src/metal_gl.mm")
    check("no single counter is left, nor a climbing one per kind",
          ("next_name" in src, "next_texture" in src, "next_renderbuffer" in src), (False, False, False))
    state = src[src.index("struct State {"):]
    state = state[:state.index("\n};\n")]
    names = state[state.index("struct Names {"):]
    names = names[:names.index("};")]
    check("...a set of names in use per kind, the lowest free one taken",
          ("Names texture_names, buffer_names, framebuffer_names, renderbuffer_names, vertex_array_names;" in state,
           "while (used.count(n)) ++n;" in names,
           "if (n && used.erase(n) && n < lowest_free) lowest_free = n;" in names,
           "GLuint next_program = 1;" in state),
          (True, True, True, True))
    def body(head):
        b = src[src.index(head):]
        return b[:b.index("\n}\n")]
    check("...each generator takes from its own",
          ("S().texture_names.take()" in body("void ios32_glGenTextures("),
           "S().buffer_names.take()" in body("void ios32_glGenBuffers("),
           "S().framebuffer_names.take()" in body("void ios32_glGenFramebuffers("),
           "S().renderbuffer_names.take()" in body("void ios32_glGenRenderbuffers("),
           "S().vertex_array_names.take()" in body("void ios32_glGenVertexArrays("),
           "S().next_program++" in body("GLuint ios32_glCreateShader("),
           "S().next_program++" in body("GLuint ios32_glCreateProgram(")),
          (True,) * 7)
    check("...a bind makes a name in use, and a delete gives it back",
          ("S().buffer_names.note(buffer);" in body("void ios32_glBindBuffer("),
           "s.framebuffer_names.note(framebuffer);" in body("void ios32_glBindFramebuffer(GLenum target, GLuint framebuffer) {"),
           "s.renderbuffer_names.note(renderbuffer);" in body("void ios32_glBindRenderbuffer("),
           "s.texture_names.note(texture);" in body("void noteBindTexture("),
           "S().buffer_names.give(buffers[i]);" in body("void ios32_glDeleteBuffers("),
           "s.framebuffer_names.give(framebuffers[i]);" in body("void ios32_glDeleteFramebuffers("),
           "s.renderbuffer_names.give(renderbuffers[i]);" in body("void ios32_glDeleteRenderbuffers("),
           "S().texture_names.give(textures[i]);" in body("void ios32_glDeleteTextures("),
           "if (s.vertex_arrays.erase(name)) s.vertex_array_names.give(name);"
           in body("void ios32_glDeleteVertexArrays(")),
          (True,) * 9)
    # A framebuffer keeps names; one handed out again must not bring the next
    # object into a framebuffer that never asked for it.
    check("...and a deleted renderbuffer or texture is off every framebuffer",
          ("if (renderbuffers[i] && f.color_rbo == renderbuffers[i]) f.color_rbo = 0;"
           in body("void ios32_glDeleteRenderbuffers("),
           "if (textures[i] && f.color_tex == textures[i]) { f.color_tex = 0; detached = true; }"
           in body("void ios32_glDeleteTextures("),
           "if (detached) resolveTarget();" in body("void ios32_glDeleteTextures(")),
          (True, True, True))
    reset = body("void metalGlReset() {\n    // A session ending")
    check("...and a session's reset starts every kind again, whichever backend",
          ("s.texture_names.clear();" in reset, "s.renderbuffer_names.clear();" in reset,
           "s.next_program = 1;" in reset,
           reset.index("s.texture_names.clear();") < reset.index("if (!s.active) {")),
          (True, True, True, True))
    diff = read_source("core/src/gl_diff.mm")
    check("...measured against the driver by gl_diff",
          'cs.push_back({"names-reused-after-delete",' in diff, True)


@tier("anywhere")
def check_a_client_array_is_bounded_by_its_region() -> None:
    """A client-side vertex array is read only as far as its guest region goes.

    A guest set a vertex pointer of 0xdead000c, a field read out of a null
    object on the poisoned null page, and the renderer's gather faulted in
    the launcher.
    """
    print("\na client array is bounded by its region")
    gl = read_source("core/src/metal_gl.mm")
    br = read_source("core/src/bridge/gles_bridge.mm")
    draw = gl[gl.index("void drawCommon(GLenum mode, GLint first, GLsizei count"):]
    draw = draw[:draw.index("// The two primitives Metal does not have")]
    client = draw[draw.index("src = at.ptr;"):draw.index("int csize = glTypeSize(at.type);")]
    check("the gather asks how far a client array's region goes and skips one that points at nothing",
          ("src_size = s.client_extent(src, s.client_extent_ctx);" in client,
           "if (src_size == SIZE_MAX) src_size = 0;" in client,
           'once("a client-side vertex array points at nothing readable");' in client),
          (True, True, True))
    ext = br[br.index("size_t clientExtent(const void* p, const void* ctx) {"):]
    ext = ext[:ext.index("\n}\n")]
    check("the bridge answers from the guest region and leaves host pointers unbounded",
          ("memory.regionEnd(g)" in ext, "return SIZE_MAX;" in ext,
           br.count("metalGlNoteClientExtent(&clientExtent, &memory);")),
          (True, True, 2))


@tier("anywhere")
def check_an_image_past_the_maximum_size_is_refused() -> None:
    """A texture or renderbuffer past GL_MAX_TEXTURE_SIZE is GL_INVALID_VALUE, not Metal's abort.

    A guest that measured a nil string sized a texture 1x67108864. Metal's
    descriptor validation aborted the launcher, where ES refuses the call and
    the game goes on.
    """
    print("\nan image past the maximum size is refused")
    src = read_source("core/src/metal_gl.mm")
    i = src.index("bool imageSizeAllowed(GLsizei width, GLsizei height) {")
    allowed = src[i:src.index("\n}\n", i)]
    check("imageSizeAllowed sets GL_INVALID_VALUE past the device's maximum",
          ("GLsizei maxTextureSize() { return S().max_texture_size; }" in src,
           "const GLsizei most = maxTextureSize();" in allowed,
           "if (width <= most && height <= most) return true;" in allowed,
           "setError(GL_INVALID_VALUE);" in allowed,
           "kMaxTextureSize" not in src),
          (True, True, True, True, True))
    check("...the same number GL_MAX_TEXTURE_SIZE and GL_MAX_RENDERBUFFER_SIZE answer",
          ("case GL_MAX_TEXTURE_SIZE: *params = maxTextureSize(); break;" in src,
           "case GL_MAX_RENDERBUFFER_SIZE: *params = maxTextureSize(); break;" in src),
          (True, True))
    # The simulator's GPU is below Apple3, and its Metal aborts a texture
    # 16384 across: a text library sized its atlas to exactly the old answer.
    # And never past what the iPhone 5 said, 4096 (devprobe's
    # fw.gles.limits.ES2).
    check("...and that number is the GPU's, 16384 from Apple3 or on a Mac and 8192 below, "
          "held to the device's 4096",
          ("GLsizei max_texture_size = 8192;" in src,
           "const GLsizei gpu = [s.device supportsFamily:MTLGPUFamilyApple3] ||" in src,
           "[s.device supportsFamily:MTLGPUFamilyMac2]\n                                ? 16384\n"
           "                                : 8192;" in src,
           "s.max_texture_size = std::min<GLsizei>(gpu, kEraMaxTextureSize);" in src,
           "constexpr GLsizei kEraMaxTextureSize = 4096;" in src),
          (True, True, True, True, True))

    def body(head: str) -> str:
        j = src.index(head)
        return src[j:src.index("\n}\n", j)]

    check("...asked by glTexImage2D, glCompressedTexImage2D and glRenderbufferStorage",
          ("if (!imageSizeAllowed(width, height)) return;" in body("void ios32_glTexImage2D(GLenum target,"),
           "if (S().active && !imageSizeAllowed(width, height)) return;"
           in body("void ios32_glCompressedTexImage2D(GLenum target,"),
           "if (!imageSizeAllowed(width, height)) return;" in body("void ios32_glRenderbufferStorage(GLenum target,")),
          (True, True, True))


@tier("anywhere")
def check_a_draw_with_the_depth_test_off_writes_no_depth() -> None:
    """With GL_DEPTH_TEST off a draw writes no depth, whatever glDepthMask says.

    ES 2.0 4.1.6 bypasses the comparison *and the update*. Metal writes
    through an Always compare when told to: a full-screen backdrop drawn
    with the test off and the mask on at depth 0 covered the screen in depth 0
    and every line drawn after it failed GL_LEQUAL.
    """
    print("\na draw with the depth test off writes no depth")
    src = read_source("core/src/metal_gl.mm")
    i = src.index("    DepthKey dk = C().depth_key;\n    if (off & 2)")
    draw = src[i:i + 1200]
    check("the draw path drops the write when the test is off",
          "if (!dk.test) dk.write = false;" in draw, True)
    # A clear drawn as a quad is not a guest draw and keeps its own key.
    j = src.index("    dk.test = false;   // always passes, which is what a clear does")
    check("...and a clear drawn as a quad still writes its depth",
          "dk.write = depth;" in src[j:j + 200], True)
    diff = read_source("core/src/gl_diff.mm")
    check("...measured against the driver, with the line and rail cases beside it",
          ('"ff-depth-off-writes-nothing"' in diff, '"ff-rails-fog"' in diff,
           '"ff-line-loop"' in diff),
          (True, True, True))


@tier("anywhere")
def check_an_image_made_from_a_guest_buffer_shows_it_as_it_is_then() -> None:
    """A provider over the guest's bytes is brought up to date before an image uses it.

    The provider keeps a copy, because a device's pointed at the guest's buffer
    and a provider outlives anything that says when the guest frees. An app
    that keeps one provider over its frame buffer and makes an image from it
    each frame was shown the zeroes the buffer held when the provider was made:
    a black screen with the game running behind it.
    """
    print("\nan image made from a guest buffer shows it as it is then")
    cg = read_source("core/src/bridge/cg_bridge.mm")
    make = cg[cg.index("CGDataProviderRef makeGuestProvider(GuestMemory& memory, uint32_t data, uint32_t size,"):]
    make = make[:make.index("\n}\n")]
    check("the provider is a copy of its own, released by the host and known as the guest's",
          ("CGDataProviderCreateWithData(info, copy, size, releaseGuestProviderBytes)" in make,
           "g_guest_providers[made] = info;" in make), (True, True))
    fresh = cg[cg.index("void refreshGuestProvider(GuestMemory& memory, CGDataProviderRef provider) {"):]
    fresh = fresh[:fresh.index("\n}\n")]
    check("...and refreshed from the guest's bytes, only for a provider of its own and only where they are",
          ("auto it = g_guest_providers.find(provider);" in fresh, "if (it == g_guest_providers.end()) return;" in fresh,
           "memory.regionEnd(p->guest)" in fresh,
           "copySkipPadded(p->copy, memory.host(p->guest), p->size, p->pad);" in fresh),
          (True, True, True, True))
    check("...where an image is made from it, a mask is, and an image is drawn",
          (cg.count("refreshGuestProvider(memory, provider);") >= 2,
           "refreshGuestProvider(memory, CGImageGetDataProvider(img));" in cg,
           "give((void*)makeGuestProvider(memory, data, size));" in cg), (True, True, True))


@tier("anywhere")
def check_a_views_context_hands_the_guest_bytes_of_its_own() -> None:
    """CGBitmapContextGetData on a view's -drawRect: context answers a guest buffer.

    On iPhone OS 2 that context was the view's backing store, and a game of
    the era wrote its frame into its bytes. Answered null, as it was for any
    context whose bytes the guest had not given, such a game drew nothing. The
    guest is given a buffer of its own the size of the view in points, one per
    size and kept from frame to frame, drawn into the context when its
    -drawRect: returns.
    """
    print("\na view's context hands the guest bytes of its own")
    pdf = read_source("core/src/bridge/cg_bridge/call_contexts_patterns_pdf.mm")
    get = pdf[pdf.index('if (sym == "_CGBitmapContextGetData") {'):]
    get = get[:get.index("\n    }\n    // What a bitmap context drew, as an image.")]
    check("a context of UIKit's with bytes of its own is answered with a guest buffer, in points",
          ("CGContextGetClipBoundingBox(c)" in get, "std::hypot(m.a, m.b)" in get,
           "ViewBytes& vb = view_bytes_[{w, h}];" in get,
           "vb.guest = objc.allocGuest(static_cast<size_t>(w) * h * 4);" in get), (True,) * 4)
    cg = read_source("core/src/bridge/cg_bridge.mm")
    flush = cg[cg.index("void CgBridge::flushViewBytes(void* ctx, void* drawn) {"):]
    flush = flush[:flush.index("\n}\n")]
    draw = cg[cg.index("void CgBridge::drawViewBytes(const ViewBytes& vb, void* ctx, bool opaque) {"):]
    draw = draw[:draw.index("\n}\n")]
    # The format is the image's, and what it is for an opaque view is asked
    # of the image itself: see the check of a view's fourth byte.
    check("...drawn back in the era's backing-store format, the right way up",
          ("makeViewBytesImage(memory.host(vb.guest), vb.w, vb.h, opaque);" in draw,
           "CGContextScaleCTM(c, 1, -1);" in draw,
           "if (vbi == view_bytes_.end() || !vbi->second.dirty) return;" in flush,
           "drawViewBytes(vbi->second, ctx, storeOpaque(drawn));" in flush),
          (True, True, True, True))
    geo = read_source("core/src/bridge/cg_bridge/call_geometry_uikit_cf.mm")
    cur = geo[geo.index('if (sym == "_UIGraphicsGetCurrentContext") {'):]
    cur = cur[:cur.index("give(c);")]
    check("...and a context kept past its -drawRect: is sized by what it was when it was handed out",
          ("view_ctx_size_[(const void*)c] = {" in cur, "if (view_ctx_size_.size() > 256) view_ctx_size_.clear();" in cur,
           "auto known = view_ctx_size_.find(ctx);" in get), (True, True, True))
    tramp = read_source("core/src/bridge/objc_bridge.mm")
    check("...when the guest's -drawRect: returns",
          'b->cg().flushViewBytes((void*)UIGraphicsGetCurrentContext(),\n'
          '                               (__bridge void*)self_obj);'
          in tramp[tramp.index('if (t->selector == "drawRect:") {'):], True)
    # And a layer delegate's, whose context is its second argument: a game
    # that draws through one was handed a buffer that never reached the glass.
    i = tramp.index('} else if (t->selector == "drawLayer:inContext:"')
    check("...or a layer delegate's -drawLayer:inContext:, into the context it was given",
          ("t->shape->args.size() >= 4" in tramp[i:i + 200],
           "b->cg().flushViewBytes(ctx, layer);" in tramp[i:i + 400]),
          (True, True))
    # And a game that kept its first -drawRect: context, writes each frame
    # into its bytes and asks a sublayer to display: the bytes are the view's,
    # so the view is noted before the guest's -drawRect: runs, the buffer is
    # filed under it when it is handed out, and a layer under that view draws
    # it whether or not the bytes were asked for again.
    check("...and a layer is given the bytes of the view it belongs to",
          ('b->cg().noteDrawRect((__bridge void*)self_obj, (void*)UIGraphicsGetCurrentContext());'
           in tramp[:tramp.index("A finished session's answers coming back")],
           "b->cg().flushLayerBytes(layer, ctx);" in tramp[i:i + 400],
           "view_buffer_[v->second] = {w, h};" in get),
          (True, True, True))
    layer = cg[cg.index("void CgBridge::flushLayerBytes(void* layer, void* ctx) {"):]
    layer = layer[:layer.index("\n}\n")]
    check("...found up the layer's superlayers by their delegates, and drawn every time",
          ("for (int depth = 0; l && depth < 16; ++depth, l = l.superlayer) {" in layer,
           "view_buffer_.find((__bridge const void*)l.delegate)" in layer,
           "dirty" not in layer.replace("// ", "").split("{", 1)[1].split("drawViewBytes")[0]),
          (True, True, True))


@tier("anywhere")
def check_a_vertex_trace_reads_only_what_is_there() -> None:
    """The GL trace's vertex dumps read guest memory only where it is mapped.

    A pointer given to glVertexAttribPointer is not read until a draw, and a
    guest may set one as an offset from nothing -- 0x10 -- and set the real
    base before it draws, which is legal. The trace, on for the first calls of
    every session, read four records at 0x10 and took the launcher down. The
    two other dumps read stored pointers the same way.
    """
    print("\na vertex trace reads only what is there")
    es3 = read_source("core/src/bridge/gles_bridge/call_queries_es3.mm")
    attrib = es3[es3.index("glVertexAttribPointer idx %u size %d"):]
    attrib = attrib[:attrib.index('NSLog(@"ios32:      verts:%s", line);')]
    check("the attribute pointer's dump asks the window first",
          ("if (!vbo && p && !memory.readable(p, span)) {" in attrib,
           attrib.index("memory.readable(p, span)") < attrib.index("memcpy(&f, rec + c * 4, 4);")),
          (True, True))
    tc = es3[es3.index("texcoords at draw time: (unreadable at %#x)"):]
    tc = tc[:tc.index("texcoords at draw time (size %d):%s")]
    check("...and so does the texture coordinates' dump at the draw",
          "memcpy(&sx, rec, 2);" in tc and "memory.readable(tc_ptr_," in es3, True)
    gl = read_source("core/src/bridge/gles_bridge.mm")
    arrays = gl[gl.index("void GlesBridge::traceArrays(GuestMemory& memory, int count) {"):]
    arrays = arrays[:arrays.index("\n}\n")]
    check("...and the client arrays' dump",
          ("if (records > 0 && !memory.readable(" in arrays,
           arrays.index("memory.readable(") < arrays.index("memcpy(&f, rec + c * 4, 4);")),
          (True, True))


@tier("anywhere")
def check_a_fresh_fixed_function_is_made_in_place() -> None:
    # The fixed-function state is some two hundred kilobytes: sixteen-deep
    # matrix stacks for every texture unit, the palette, the lights. A context
    # made current that the bridge had no saved state for was given a fresh one
    # with `ff_ = FixedFunction{}`, which builds the whole of it on the
    # caller's stack before copying it in. The caller can be a guest thread,
    # whose host stack is half a megabyte with the interpreter's frames already
    # on it, and a guest that made its context current there, deep in a
    # call, had the launcher die writing the temporary past the stack's end.
    hdr = read_source("core/include/ios32/gles_bridge.h")
    sources = [read_source("core/src/bridge/gles_bridge.mm")]
    sources += [read_source(str(p.relative_to(ROOT)))
                for p in sorted((ROOT / "core/src/bridge/gles_bridge").glob("*.mm"))]
    check("a fresh fixed-function state is made where it lies",
          "void ffReset() {" in hdr
          and "ff_.~FixedFunction();" in hdr
          and "::new (static_cast<void*>(&ff_)) FixedFunction();" in hdr, True)
    check("...and no GL source builds one as a temporary",
          [i for i, s in enumerate(sources)
           if re.search(r"FixedFunction\s*\{\s*\}|=\s*FixedFunction\s*\(\s*\)", s)], [])
    check("...the two places a context is given a fresh one ask for it",
          read_source("core/src/bridge/gles_bridge.mm").count("ffReset();"), 2)


def _code_only(src: str) -> str:
    """C++/Objective-C source with comments and literals blanked, positions kept."""
    out = list(src)
    i, n = 0, len(src)

    def blank(a: int, b: int) -> None:
        for k in range(a, b):
            if out[k] != "\n":
                out[k] = " "

    while i < n:
        two = src[i:i + 2]
        if two == "//":
            j = src.find("\n", i)
            j = n if j < 0 else j
            blank(i, j)
            i = j
        elif two == "/*":
            j = src.find("*/", i + 2)
            j = n if j < 0 else j + 2
            blank(i, j)
            i = j
        elif two == 'R"':
            open_end = src.index("(", i)
            close = ")" + src[i + 2:open_end] + '"'
            j = src.index(close, open_end) + len(close)
            blank(i, j)
            i = j
        elif src[i] in "\"'":
            q, j = src[i], i + 1
            while j < n and src[j] != q:
                j += 2 if src[j] == "\\" else 1
            blank(i + 1, j)
            i = j + 1
        else:
            i += 1
    return "".join(out)


# The Metal calls that answer an autoreleased object, and the two spellings of
# an autoreleased object of this side's own.
_AUTORELEASED_BY_METAL = (
    r"\bnextDrawable\]",
    r"\bcommandBuffer\]",
    r"\bcommandBufferWith\w+:",
    r"\brenderPassDescriptor\]",
    r"\b\w+CommandEncoderWithDescriptor:",
    r"\b(?:blit|compute)CommandEncoder\]",
    r"\btexture(?:2D|Cube)DescriptorWithPixelFormat:",
    r"\[MTLVertexDescriptor vertexDescriptor\]",
    r"\bautorelease\]",
    r"\[NSString stringWith\w+:",
)


def _outside_a_pool(code: str) -> list[str]:
    """Each such call that no enclosing scope has a pool for, as `line: text`."""
    found = []
    wanted = re.compile("|".join(_AUTORELEASED_BY_METAL))
    # One entry per open brace: whether the scope is a pool, from the brace
    # for `@autoreleasepool {` and from its declaration for a LocalPool.
    scopes: list[bool] = []
    pool_brace = {m.end() - 1 for m in re.finditer(r"@autoreleasepool\s*\{", code)}
    events = sorted(
        [(m.start(), "{") for m in re.finditer(r"\{", code)]
        + [(m.start(), "}") for m in re.finditer(r"\}", code)]
        + [(m.start(), "pool") for m in re.finditer(r"\bLocalPool\s+\w+;", code)]
        + [(m.start(), "call") for m in wanted.finditer(code)])
    lines = code.splitlines()
    for at, what in events:
        if what == "{":
            scopes.append(at in pool_brace)
        elif what == "}":
            scopes.pop()
        elif what == "pool":
            scopes[-1] = True
        elif not any(scopes):
            line = code.count("\n", 0, at) + 1
            found.append(f"{line}: {lines[line - 1].strip()}")
    return found


@tier("anywhere")
def check_metal_autoreleases_into_a_pool_of_its_own() -> None:
    """Nothing the Metal backend makes is left to the calling thread's autorelease pool.

    A guest that renders from a thread of its own has one host pool under that
    thread's whole life (hostedThreadMain), emptied when the thread ends. Metal
    answers a frame's drawable, command buffers, pass descriptor and encoders
    autoreleased, so on such a thread every frame's were kept, with all a
    completed command buffer references, until the game was closed: the host
    heap passed forty gigabytes in a few minutes of one racing game, while the
    same engine's frames drawn from the main thread -- whose pool the run loop
    empties every turn -- cost nothing.

    m32run has no Metal (metal_gl.mm's first half is the stubs), so the claim
    is read off the source: every call that answers an autoreleased object sits
    inside `@autoreleasepool { }` or in a scope that has declared a LocalPool
    before it. The reader is asked first whether it can tell the difference.
    """
    print("\nmetal autoreleases into a pool of its own")
    sample = _code_only(
        "void a() {\n"
        "    id x = [q commandBuffer];  // [q commandBuffer] in a comment\n"
        "    @autoreleasepool {\n"
        "        id y = [[q commandBuffer] retain];\n"
        "    }\n"
        "    if (z) {\n"
        "        LocalPool pool;\n"
        "        id d = [layer nextDrawable];\n"
        "    }\n"
        "    const char* s = \"[q commandBuffer] { in a string\";\n"
        "    id e = [cmd blitCommandEncoder];\n"
        "}\n"
        "void b() {\n"
        "    LocalPool pool;\n"
        "    while (1) { id e = [cmd renderCommandEncoderWithDescriptor:rp]; }\n"
        "}\n"
        "const char k[] = R\"MSL( [q commandBuffer] } )MSL\";\n"
        "void c() { id f = [[[X alloc] init] autorelease]; }\n")
    check("the reader finds the calls outside a pool, and only those",
          _outside_a_pool(sample),
          ["2: id x = [q commandBuffer];",
           "11: id e = [cmd blitCommandEncoder];",
           "18: void c() { id f = [[[X alloc] init] autorelease]; }"])
    src = read_source("core/src/metal_gl.mm")
    live = _code_only(src[src.index("#else\n\n#import <Foundation/Foundation.h>"):])
    calls = len(re.findall("|".join(_AUTORELEASED_BY_METAL), live))
    check("every Metal call that answers an autoreleased object is inside a pool",
          (_outside_a_pool(live), calls > 30), ([], True))
    check("...the pool is the runtime's own, pushed and popped with the scope",
          ("void* const mark = objc_autoreleasePoolPush();" in src,
           "~LocalPool() { objc_autoreleasePoolPop(mark); }" in src),
          (True, True))
    # What the frame keeps past the pool it keeps by a retain of its own. Three
    # command buffers: a frame's with a drawable, one put in place by a flush,
    # and a frame's with none (see openOffscreenFrame).
    check("...and what outlives the scope is retained there",
          ("s.drawable = [[s.layer nextDrawable] retain];" in src,
           src.count("s.cmd = [[s.queue commandBuffer] retain];"),
           "s.enc = [[s.cmd renderCommandEncoderWithDescriptor:rp] retain];" in src),
          (True, 3, True))
    # A texture made with -new... is the caller's already. Retained again and
    # released once, one was left behind each time its owner made another: the
    # depth buffer at every change of size, a renderbuffer at every storage.
    check("a texture made with new is not retained again",
          re.findall(r"\[\s*(?:\[[^\]\n]*newTextureWithDescriptor:[^\]\n]*\]|make\w+\([^)\n]*\))"
                     r"\s+retain\]", live),
          [])
    # And the count that says so on a device, where this cannot be run.
    threads = read_source("core/src/bridge/objc_bridge.mm")
    check("the metal line says how many command buffers and drawables are alive",
          ("countLive(s.drawable, g_live_drawables);" in src,
           src.count("countLive(s.cmd, g_live_command_buffers);") ==
           src.count("s.cmd = [[s.queue commandBuffer] retain];") == 3,
           "if (live_) live_->fetch_sub(1, std::memory_order_relaxed);" in src,
           "%lld command buffers and %lld drawables alive" in threads),
          (True, True, True, True))
    # The figure a stop reports is not read in the middle of a thread's ending
    # without saying so.
    rt = read_source("core/host/guest_runtime.mm")
    check("a footprint read while a stopped guest's thread is still finishing says so, "
          "and is read again",
          ('logFootprint("after stopping");\n      footprintOnceGuestThreadsFinish();' in rt,
           'logFootprint("after the stopped guest\'s threads finished");' in rt,
           "if (t.left_to_finish.exchange(1, std::memory_order_acq_rel) == 0)" in threads,
           "if (t->left_to_finish.exchange(2, std::memory_order_acq_rel) == 1)" in threads),
          (True, True, True, True))


def _m32run_table(arm: str, title: str, env_changes: dict[str, str] | None = None) -> dict[str, str]:
    """The rows an m32run arm prints under its title: what each says, and its value."""
    import os
    env = dict(os.environ)
    env.update(env_changes or {})
    r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", arm],
                       capture_output=True, text=True, env=env, timeout=120)
    if r.returncode != 0:
        raise SystemExit(f"m32run {arm} failed:\n{r.stdout}\n{r.stderr}")
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
    out = out[out.find(title):]
    return {k.strip(): v.strip() for k, v in re.findall(r"^  (\S.*?)\s\s+(\S.*)$", out, re.M)}


@tier("local")
def check_es1_state_queries_answer_the_client_arrays() -> None:
    """glIsEnabled and glGet* answer ES 1.1's client arrays from the bridge's state.

    glIsEnabled said GL_FALSE for GL_VERTEX_ARRAY, GL_NORMAL_ARRAY,
    GL_COLOR_ARRAY and GL_TEXTURE_COORD_ARRAY whatever the guest had enabled,
    glGetBooleanv, glGetIntegerv and glGetFloatv handed the names to a backend
    that answers zero for them, an array's size, type and stride read zero and
    glGetPointerv null. An engine that saves the state it disturbs and puts
    it back saved "off" and switched the arrays off: one did so around every
    texture upload and drew its menus as flat boxes from then on, another at
    the end of each frame, after which none of its draws was issued.

    One rule answers the switches (es1Enabled) and one the arrays'
    descriptions (es1ArrayQuery), as functions of the state alone, and
    **m32run --ffenable** asks them with the state a guest leaves.
    """
    print("\nES 1.1 state queries answer the client arrays")
    calls = read_source("core/src/bridge/gles_bridge.mm")

    def arm(first: str) -> str:
        fn = calls[calls.index(first):]
        return fn[:fn.index("\n    if (sym == ", 10)]

    enabled = arm('    if (sym == "_glIsEnabled") {')
    check("glIsEnabled asks the rule before it says an ES 1.1 switch is off",
          0 <= enabled.find("es1Enabled(es1Switches(), c)")
          < enabled.find("if (!isES2Capability(c)) { ret(0u); return true; }"), True)
    state = calls[calls.index("int GlesBridge::ffState("):]
    state = state[:state.index("\n}\n")]
    check("the three gets' state answers a switch and an array's description",
          -1 < state.find("es1Enabled(es1Switches(), pname)")
          < state.find("es1ArrayQuery(arrays, ff_.client_unit, pname, &v)"), True)
    pointer = arm('    if (sym == "_glGetPointerv") {')
    check("glGetPointerv answers the pointer the array was given",
          ("es1PointerName(p) && es1ArrayQuery(arrays, ff_.client_unit, p, &v) ? v : 0" in pointer,
           "*out = 0;" in pointer), (True, False))
    check("a gl*Pointer call records what it was given, and the buffer bound",
          calls.count("p, static_cast<unsigned>(vbo), true};"), 2)
    if not PRIMARY_IMAGE.exists():
        check("the probe's app is staged", False, True)
        return
    t = _m32run_table("--ffenable", "what ES 1.1's state queries say of the client arrays")
    check("the arrays a guest enabled read as on, and the one it did not as off",
          (t.get("GL_VERTEX_ARRAY (1)"), t.get("GL_NORMAL_ARRAY (1)"), t.get("GL_COLOR_ARRAY (0)"),
           t.get("GL_TEXTURE_COORD_ARRAY, client unit 0 (1)")), ("1", "1", "0", "1"))
    check("the texture coordinate array is the client active unit's",
          (t.get("GL_TEXTURE_COORD_ARRAY, client unit 1 (0)"), t.get("...and switched on (1)"),
           t.get("GL_VERTEX_ARRAY, client unit 1 (1)"),
           t.get("GL_TEXTURE_COORD_ARRAY, client unit 5 (0)")), ("0", "1", "1", "0"))
    check("the switches glEnable records are answered by the same rule",
          (t.get("GL_TEXTURE_2D, unit 0 (1)"), t.get("GL_TEXTURE_2D, unit 1 (0)"),
           t.get("GL_ALPHA_TEST (1)"), t.get("GL_LIGHTING (0)"), t.get("GL_LIGHT3 (1)"),
           t.get("GL_LIGHT2 (0)"), t.get("GL_CLIP_PLANE5 (1)"),
           t.get("GL_POINT_SIZE_ARRAY_OES (0)")),
          ("1", "0", "1", "0", "1", "0", "1", "0"))
    check("an ES 2.0 capability and a name that is no switch are left to the backend",
          (t.get("GL_BLEND (-1)"), t.get("GL_DEPTH_TEST (-1)"), t.get("GL_VIEWPORT (-1)"),
           t.get("GL_VIEWPORT")), ("-1", "-1", "-1", "not an array's"))
    check("an array reads back as it was described",
          (t.get("GL_VERTEX_ARRAY_SIZE (3)"), t.get("GL_VERTEX_ARRAY_TYPE (0x1406)"),
           t.get("GL_VERTEX_ARRAY_STRIDE (0x14)"), t.get("GL_VERTEX_ARRAY_POINTER (0x123450)"),
           t.get("GL_TEXTURE_COORD_ARRAY_SIZE, unit 0 (2)"),
           t.get("GL_TEXTURE_COORD_ARRAY_TYPE, unit 0 (0x1402)"),
           t.get("GL_TEXTURE_COORD_ARRAY_POINTER, unit 0")),
          ("0x3", "0x1406", "0x14", "0x123450", "0x2", "0x1402", "0x12345c"))
    check("...unit one's by its own description, an offset into its buffer",
          (t.get("GL_TEXTURE_COORD_ARRAY_TYPE, unit 1 (0x140c)"),
           t.get("GL_TEXTURE_COORD_ARRAY_STRIDE, unit 1 (0x10)"),
           t.get("GL_TEXTURE_COORD_ARRAY_BUFFER_BINDING, unit 1"),
           t.get("GL_TEXTURE_COORD_ARRAY_POINTER, unit 1 (0xc)")),
          ("0x140c", "0x10", "0x7", "0xc"))
    check("...and an array never described as ES 1.1 starts it",
          (t.get("GL_COLOR_ARRAY_SIZE, never set (4)"),
           t.get("GL_COLOR_ARRAY_TYPE, never set (0x1406)"),
           t.get("GL_COLOR_ARRAY_POINTER, never set (0)"),
           t.get("GL_NORMAL_ARRAY_TYPE, never set (0x1406)"),
           t.get("GL_TEXTURE_COORD_ARRAY_SIZE, unit 5 (4)")),
          ("0x4", "0x1406", "0", "0x1406", "0x4"))
    check("a save and a restore leave the arrays as they were",
          t.get("a save and a restore leave the arrays (1)"), "1")


@tier("anywhere")
def check_a_draw_textured_by_unit_one_alone_is_textured() -> None:
    """A fixed-function draw with unit zero off and unit one on samples unit one.

    ES 1.1 runs a fragment's colour through each enabled texture unit in turn,
    and a unit that is off hands it on untouched: GL_TEXTURE_2D off on unit
    zero and on on unit one is a draw textured by unit one. ffBind took unit
    zero for the whole of "textured" and required it before it looked at unit
    one, so an engine that keeps its icons' texture on the second unit -- unit
    zero disabled, unit one GL_REPLACE with its own coordinate array -- had
    them drawn by the untextured variant: flat white squares.

    Such a draw is the one-unit variant with unit one in unit zero's place:
    one more variant bit, under which the program binds a_texcoord to
    attribute six, and the sampler, the texture matrix, the environment and
    the bias are unit one's.
    """
    print("\na draw textured by unit one alone is textured")
    src = read_source("core/src/bridge/gles_bridge.mm")
    bind = src[src.index("bool GlesBridge::ffBind() {"):]
    bind = bind[:bind.index("\nGlesBridge::DrawTex& GlesBridge::drawTexBound() {")]
    alone = ("const bool unit1_alone = !no_unit1 && !textured && ff_.unit[1].enabled &&\n"
             "                             ff_.array_on[6] && metalGlUnitTextureHasImage(1);")
    check("unit one alone counts: on, with its own array and an image, where unit zero reads nothing",
          (alone in bind,
           bind.find("if (textured && !metalGlUnitTextureHasImage(0)) textured = false;")
           < bind.find(alone)), (True, True))
    check("...and is the textured variant with a bit of its own",
          ("const bool drawn_textured = textured || unit1_alone;" in bind,
           "int variant = (drawn_textured ? 1 : 0) | (unit1_alone ? 2048 : 0) |" in bind,
           "const int first = unit1_alone ? 1 : 0;" in bind), (True, True, True))
    check("the sampler, the environment, the bias and the texture matrix are that unit's",
          (bind.count('glUniform1i(glGetUniformLocation(prog, "u_texture"), first);'),
           "glUniform1i(ff_.u_texture[variant], first);" in bind,
           "const FixedFunction::TexUnit& tu = ff_.unit[u == 0 ? first : u];" in bind,
           "bias[u] = ff_.unit[u == 0 ? first : u].lod_bias;" in bind,
           "ff_.stack[t0 + first][ff_.top[t0 + first]]);" in bind,
           "    if (drawn_textured) {\n        constexpr int kU = FixedFunction::kTexUnits;" in bind),
          (1, True, True, True, True, True))
    prog = src[src.index("bool GlesBridge::ffProgram(int variant) {"):]
    prog = prog[:prog.index("bool GlesBridge::ffBind() {")]
    check("the variant's program reads its coordinates from unit one's array",
          ("const bool unit1_alone = (variant & 2048) != 0;" in prog,
           'glBindAttribLocation(prog, unit1_alone ? 6 : 1, "a_texcoord");' in prog,
           'if (!unit1_alone) glBindAttribLocation(prog, 6, "a_texcoord1");' in prog),
          (True, True, True))
    hdr = read_source("core/include/ios32/gles_bridge.h")
    check("...and the table has room for the bit",
          "static constexpr int kVariants = 8192;" in hdr, True)


@tier("local")
def check_the_texture_environment_follows_the_base_format() -> None:
    """The texture environments combine a texture by the components it has.

    ES 1.1's table 3.15 has a row for each base format. A GL_ALPHA texture
    has no colour: under GL_REPLACE the colour is the previous stage's and
    only the alpha is the texture's. A GL_RGB or GL_LUMINANCE texture has no
    alpha: its colour replaces and the previous alpha stands. The sampler
    answers four components whatever the texture has -- (1, 1, 1, A) for
    GL_ALPHA -- and the shader's GL_REPLACE was `r = ct`: a picture on unit
    zero with a GL_ALPHA mask on unit one, both GL_REPLACE, came out a white
    square, and an RGB texture drawn with GL_REPLACE took an alpha of one
    where the colour's alpha should have faded it.

    The fragment shader is told what each unit's texture is made of
    (u_tex_base, from the format the guest named to glTexImage2D, kept on both
    backends) and has the modes' rows for each kind, which
    check_gl_state_is_taken_and_told_as_a_device_does holds to the pixels an
    iPhone 5 drew. **m32run --ffshader** hands the pair for one unit and for
    two to the translator the Metal backend links with.
    """
    print("\nthe texture environment follows the texture's base format")
    src = read_source("core/src/bridge/gles_bridge.mm")
    metal = read_source("core/src/metal_gl.mm")
    bind = src[src.index("bool GlesBridge::ffBind() {"):]
    bind = bind[:bind.index("\nGlesBridge::DrawTex& GlesBridge::drawTexBound() {")]
    check("a textured draw sends what each unit's texture is made of",
          ("base[u] = ffTextureBaseClass(metalGlUnitTextureBaseFormat(u == 0 ? first : u));"
           in bind,
           'glUniform1iv(glGetUniformLocation(prog, "u_tex_base"), kU, base);' in bind),
          (True, True))
    tex = metal[metal.index("void ios32_glTexImage2D(GLenum target, GLint level, GLint internalformat,"):]
    tex = tex[:tex.index("\n}\n")]
    # An image refused for its level or its type -- as the device refused them -- is forwarded so the GL
    # backend says so, and nothing is noted of it: the unit's texture is what it was.
    refused = tex[:max(tex.find("noteTextureImage(target, level, width, height);"), 0)]
    check("the format an image was given is noted on both backends, before the call is forwarded; one refused "
          "is forwarded with nothing noted",
          (0 <= tex.find("noteTextureEnvFormat(target, level, format);\n    FORWARD_IF_GL(glTexImage2D("),
           tex.count("noteTextureEnvFormat("),
           "if (level < 0 || !typeFitsFormat(format, type)) {" in refused
           and refused.rstrip().endswith("return;\n    }") and "FORWARD_IF_GL(glTexImage2D(" in refused),
          (True, 1, True))
    comp = metal[metal.index("void ios32_glCompressedTexImage2D(GLenum target, GLint level, "
                             "GLenum internalformat,"):]
    comp = comp[:comp.index("\n}\n")]
    check("...a compressed image's too, and again after it is expanded to RGBA8 here",
          (comp.count("noteTextureEnvFormat(target, level, internalformat);"),
           0 <= comp.find("noteTextureEnvFormat(target, level, internalformat);\n"
                          "    FORWARD_IF_GL(glCompressedTexImage2D(")), (3, True))
    note = metal[metal.index("void noteTextureEnvFormat(GLenum target, GLint level, GLenum format) {"):]
    note = note[:note.index("\n}\n")]
    check("GL_RGB is kept as GL_RGB, and PVRTC without an alpha is one",
          ("case GL_RGB:" in note, "case GL_COMPRESSED_RGB_PVRTC_4BPPV1_IMG:" in note,
           "t->env_base = GL_RGB;" in note, "if (level != 0 || isCubeTarget(target)) return;" in note),
          (True, True, True, True))
    ask = metal[metal.index("unsigned metalGlUnitTextureBaseFormat(int unit) {"):]
    ask = ask[:ask.index("\n}\n")]
    check("the unit's texture is asked by number, as its image is",
          ("const Tex* t = unitTexture(C(), unit, false);" in ask,
           "return t && t->has_image ? t->env_base : GL_RGBA;" in ask), (True, True))
    if not PRIMARY_IMAGE.exists():
        check("the probe's app is staged", False, True)
        return
    r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", "--ffshader"],
                       capture_output=True, text=True, timeout=120)
    if r.returncode != 0:
        raise SystemExit(f"m32run --ffshader failed:\n{r.stdout}\n{r.stderr}")
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
    out = out[out.find("the texture environment, by what the texture is made of"):]
    kinds, one, two = out.partition("  -- 1 unit\n")[0], "", ""
    rest = out.partition("  -- 1 unit\n")[2]
    one, _, two = rest.partition("  -- 2 units\n")

    def table(text: str) -> dict[str, str]:
        return {k.strip(): v for k, v in re.findall(r"^  (\S.*?)\s\s+(-?\d+)$", text, re.M)}

    k = table(kinds)
    check("each base format is a kind of its own",
          (k.get("GL_RGBA is kind (0)"), k.get("GL_ALPHA is kind (1)"), k.get("GL_RGB is kind (2)"),
           k.get("GL_LUMINANCE is kind (3)"), k.get("GL_LUMINANCE_ALPHA is kind (4)")),
          ("0", "1", "2", "3", "4"))
    for units, text in ((1, one), (2, two)):
        t = table(text)
        check(f"{units} unit{'s' if units > 1 else ''}: the shader translates for Metal with the kinds as a uniform",
              (t.get("the kinds are declared (1)"), t.get("the pair translates for Metal (1)"),
               t.get("...with the kinds a uniform of two (1)")), ("1", "1", "1"))


GPU_TIME_CHECK = ROOT / "build/gpu_time_check"


@tier("mac")
def check_the_gpus_time_is_each_committed_buffer_once() -> None:
    """The GPU's time is the union of what Metal says each committed buffer took, noted only while it is asked for.

    The launcher's system information says how busy the GPU is with this
    process's drawing, from what Metal itself keeps: the times the GPU began
    and finished each command buffer (GPUStartTime, GPUEndTime), read in the
    buffer's completion handler. No counter of the system's is asked -- those
    are IOKit's, and the app goes to the App Store.

    The rule the intervals are added by is ios32/gpu_time.h's, and
    tools/gpu_time_check.cpp runs it with no GPU: two buffers in flight at
    once are the time they cover and not twice it; one that arrives behind
    time already counted adds nothing, so the sum never passes the union; a
    buffer that never ran has no interval; a take empties the sum, and what
    one window counted the next does not count again; and four threads
    noting at once lose nothing.

    The renderer notes every buffer it commits, in front of the commit, and
    only while the readout is on the screen: off, a commit pays one relaxed
    load and no completion handler is made for it. None of it is compiled
    for macOS, where the renderer is a set of stubs: m32run is as it was.
    """
    print("\nthe GPU's time is each committed buffer's, once")
    header_path = ROOT / "core/include/ios32/gpu_time.h"
    sources = [ROOT / "tools/gpu_time_check.cpp", header_path]
    fresh = GPU_TIME_CHECK.exists() and all(GPU_TIME_CHECK.stat().st_mtime >= p.stat().st_mtime for p in sources)
    check("build/gpu_time_check is there and no older than what it is built from", fresh, True)
    if not fresh:
        return
    r = subprocess.run([str(GPU_TIME_CHECK)], capture_output=True, text=True, timeout=120)
    got = {m[1].strip(): int(m[2]) for m in re.finditer(r"(?m)^(.{28}) (-?\d+)$", r.stdout)}
    # Microseconds, of intervals written in the tool in seconds from 10.000.
    check("one buffer is its own time, and two apart are their sum",
          (r.returncode, got.get("one"), got.get("apart"), got.get("touching")), (0, 4000, 7000, 6000))
    check("two in flight at once are counted once: 10.000-10.004 and 10.003-10.006 are six milliseconds, not seven",
          (got.get("overlapping"), got.get("inside"), got.get("the same twice"), got.get("a chain of three")),
          (6000, 10000, 4000, 8000))
    check("one that arrives behind time already counted adds nothing: the sum is short of the union, never over",
          got.get("late"), 3000)
    check("a buffer that never started, never completed, or took no time or less has no interval",
          [got.get(k) for k in ("never started", "never completed", "neither", "no time at all", "backwards",
                                "not a number")], [0] * 6)
    check("a take empties the sum, and the next window counts only what is later than the last counted",
          (got.get("a window"), got.get("taken again"), got.get("the next window")), (4000, 0, 2000))
    check("nothing is noted while it is off, nothing is carried over a turning off, and on again it notes",
          (got.get("wanted, off"), got.get("off from the start"), got.get("wanted, on"), got.get("turned off"),
           got.get("turned on again"), got.get("and noting")), (0, 0, 1, 0, 0, 3000))
    check("four threads noting the same intervals at once come to the one thread's sum exactly",
          got.get("four threads"), 1)

    # ---- as it is written
    header = header_path.read_text()
    note = header[header.index("    void note(double start, double end) {"):]
    note = note[:note.index("\n    }\n")]
    check("off is one relaxed load: wanted() is that, and note() asks it before anything else",
          ("    bool wanted() const { return wanted_.load(std::memory_order_relaxed); }\n" in header,
           note.split("\n")[1].strip(), "inline GpuTime g_gpu_time;\n" in header),
          (True, "if (!wanted()) return;", True))
    src = read_source("core/src/metal_gl.mm")
    helper = src[src.index("void noteGpuTimeOf(id<MTLCommandBuffer> cmd) {"):]
    helper = helper[:helper.index("\n}\n")]
    check("the renderer asks that before it gives a buffer a handler at all, and the handler reads Metal's two times",
          (helper.split("\n")[1].strip(),
           "    [cmd addCompletedHandler:^(id<MTLCommandBuffer> done) {\n"
           "        g_gpu_time.note(done.GPUStartTime, done.GPUEndTime);\n    }];" in helper,
           src.count("addCompletedHandler:^(id<MTLCommandBuffer> done)"), src.count("g_gpu_time.")),
          ("if (!g_gpu_time.wanted()) return;", True, 1, 2))
    lines = src.split("\n")
    commits = [(m[1], lines[i - 1].strip())
               for i, line in enumerate(lines) if (m := re.fullmatch(r" *\[(\w+) commit\];", line))]
    check(f"...in front of every commit of a command buffer in the backend ({len(commits)} of them), with the "
          "buffer that is committed",
          (len(commits) >= 7, [c for c in commits if c[1] != f"noteGpuTimeOf({c[0]});"],
           len(commits) == src.count("noteGpuTimeOf(") - 1, len(commits) == len(re.findall(r"\bcommit\];", src))),
          (True, [], True, True))
    # One file outside the backend makes a buffer: ios32/metal_texture_read.h, the read back glReadPixels and
    # glCopyTexSubImage2D make of a texture the CPU does not share, kept apart so the macOS GPU check runs the
    # same code. It is the renderer's work, and its commit has the note in front of it as the backend's do:
    # the buffer is handed to the function the caller gives, which every call in the backend gives as
    # noteGpuTimeOf. The backend calls it from readTargetRegion alone, which both of those read through: once
    # for a target of four bytes a texel and once for one EXT_texture_rg narrowed.
    reader = "core/include/ios32/metal_texture_read.h"
    check("...and nothing else in the app commits one: the readout's GPU is the guest's renderer and no more",
          [p.relative_to(ROOT).as_posix()
           for d in ("core/src", "core/host", "core/include", "ios32")
           for p in sorted((ROOT / d).rglob("*")) if p.suffix in (".mm", ".m", ".cpp", ".h", ".swift")
           and re.search(r"\bcommandBuffer\]|makeCommandBuffer\(", p.read_text(errors="replace"))
           and "metal_gl" not in p.as_posix() and p.relative_to(ROOT).as_posix() != reader], [])
    read_back = (ROOT / reader).read_text()
    read_lines = read_back.split("\n")
    read_commits = [(m[1], read_lines[i - 1].strip())
                    for i, line in enumerate(read_lines) if (m := re.fullmatch(r" *\[(\w+) commit\];", line))]
    readers = re.findall(r"ios32::readTextureRegion\(src, S\(\)\.queue,[^;]*;", src)
    check("...but the read back the renderer makes, whose one commit hands its buffer to the note first, and "
          "every call to it in the backend gives the note",
          (read_commits, len(re.findall(r"\bcommit\]", read_back)),
           "void (*before_commit)(id<MTLCommandBuffer>)) {" in read_back,
           len(readers), [r for r in readers if not r.endswith(", noteGpuTimeOf);")],
           src.count("ios32::readTextureRegion(")),
          ([("cmd", "if (before_commit) before_commit(cmd);")], 1, True, 2, [], 2))
    check("no counter of the system's is asked: the measure names no IOKit and no private call",
          [w for w in ("IOAccelerator", "IOServiceMatching", "IORegistry", "#include <IOKit", "#import <IOKit")
           if w in header or w in helper], [])
    mac, ios = src.split("#if !TARGET_OS_IPHONE\n", 1)[1].split("\n#else\n", 1)
    check("none of it is compiled for macOS, where the renderer is stubs: m32run's object is as it was",
          ("gpu_time" in mac or "noteGpuTimeOf" in mac, '#include "ios32/gpu_time.h"\n' in ios,
           "gpu_time" in src.split("#if !TARGET_OS_IPHONE\n", 1)[0]), (False, True, False))
    runtime = read_source("core/host/guest_runtime.mm")
    check("the launcher's three questions of it: turn it on or off, take the sum, and whether there is a Metal "
          "renderer to measure at all",
          ("+ (void)setGpuTimeWanted:(BOOL)on { g_gpu_time.setWanted(on); }\n" in runtime,
           "+ (double)takeGpuSeconds { return g_gpu_time.take(); }\n" in runtime,
           "+ (BOOL)gpuTimeIsMeasured { return [self isRunning] && metalGlActive(); }\n" in runtime),
          (True, True, True))
    mk = (ROOT / "Makefile").read_text()
    check("`make` builds the check from the header the app compiles",
          ("$(BUILD)/gpu_time_check: tools/gpu_time_check.cpp core/include/ios32/gpu_time.h\n" in mk,
           re.search(r"(?m)^all: (?:.*\\\n)*.*\$\(BUILD\)/gpu_time_check ", mk) is not None), (True, True))


def _closing(text: str, at: int, open_: str = "(", close: str = ")") -> int:
    """Where the bracket opened at `at` closes, string literals skipped."""
    depth, j, quoted = 0, at, False
    while j < len(text):
        c = text[j]
        if quoted:
            if c == "\\":
                j += 2
                continue
            quoted = c != '"'
        elif c == '"':
            quoted = True
        elif c == open_:
            depth += 1
        elif c == close:
            depth -= 1
            if depth == 0:
                return j
        j += 1
    return -1


@tier("mac")
def check_a_gl_name_enters_at_its_arm() -> None:
    """A GL call enters GlesBridge::call at the arm that answers it, not at the top.

    The chain is three hundred arms, each an `if` on the names it answers, and
    it was asked in order: ninety thousand GL calls a second spent a third
    of the main thread finding their arms -- the out-of-line Sym
    compares, a strlen for each row of two tables of names -- next to a
    twentieth doing what they asked for. So the chain is a switch with a case
    to every arm, and a name enters at the case of the first arm that names
    it, worked out once per import at load from a table.

    That is only the chain it was if every arm skipped is false for the name:
    each arm's condition is its names and nothing else, so the first arm
    naming a name is the first that can be true for it. Read here from the
    chain's own text, by a reading of this check's own and not the tool's
    that writes the table (tools/gl_entries.py): every arm has its own case,
    in order; every name an arm spells is in the table at its first arm's
    case; the prelude's names, and only those, open the prelude's tables; and
    m32run, which builds the table and its bisection though it has no GL,
    gives every one of those answers back.
    """
    print("\na GL name enters GlesBridge::call at its arm")
    unit = read_source("core/src/bridge/gles_bridge.mm")
    door = unit[unit.index("bool GlesBridge::call(const std::string& sym_name, CpuState&"):]
    door = door[:door.index("\n}\n")]
    check("the chain is one switch on the entry, closed after the last arm",
          (door.count("\n    switch (entry) {\n"), door.count("\n    }  // switch (entry)\n")), (1, 1))
    pre, chain = door.split("\n    switch (entry) {\n", 1)
    chain = chain[:chain.index("\n    }  // switch (entry)\n")] + "\n"
    names = re.compile(r'sym(?:\.str\(\))? == "([^"]+)"')

    # The arms, each with the labels right above it.
    arms, labels, strays, offset = [], [], [], 0
    for line in chain.splitlines(keepends=True):
        if re.fullmatch(r"    (case \d+|default):\n", line):
            labels.append(line.strip())
        elif line.startswith("    if ("):
            at = offset + line.index("(")
            arms.append((labels, chain[at + 1:_closing(chain, at)]))
            labels = []
        elif re.match(r"    [^ /\n]", line) and line != "    }\n":
            strays.append(line.strip()[:60])
        offset += len(line)
    check("everything at the switch's own level is an arm or its case: nothing the jump could pass over",
          (strays, labels), ([], []))
    check(f"...and each of the {len(arms)} arms has a case of its own, numbered in order from one, the "
          "first with default beside it",
          [k for k, (got, _) in enumerate(arms, 1)
           if got != (["default:", "case 1:"] if k == 1 else [f"case {k}:"])], [])
    rest = [re.sub(r"\s+", " ", names.sub("N", cond)).strip() for _, cond in arms]
    check("...and each arm's condition is the names it answers and nothing more, so every arm before a "
          "name's first is false for it",
          [(k, r[:80]) for k, r in enumerate(rest, 1) if not re.fullmatch(r"N( \|\| N)*", r)], [])
    want: dict[str, object] = {}
    for k, (_, cond) in enumerate(arms, 1):
        for n in names.findall(cond):
            want.setdefault(n, k)

    # The prelude: what it answers is behind the gate, and nothing else is.
    gate_at = pre.find("    if (entry == 0 || entry == kEntryPrelude) {\n")
    gate = pre[gate_at:_closing(pre, pre.index("{", gate_at), "{", "}") + 1] if gate_at >= 0 else ""
    outside = pre.replace(gate, "") if gate else pre
    check("the prelude's tables and fixed-point forms are behind the gate",
          (bool(gate), "kSameAs[] = {" in gate, "kFixedForms[] = {" in gate,
           names.findall(outside), "kSameAs" in outside, "kFixedForms" in outside),
          (True, True, True, [], False, False))
    prelude = set(names.findall(gate))
    for table in ("kSameAs[] = {", "kFixedForms[] = {"):
        rows = gate[gate.index(table):] if table in gate else ""
        rows = rows[:rows.index("};")] if rows else ""
        prelude |= set(re.findall(r'\{"(_[^"]+)", "', rows))
    for n in prelude:
        want[n] = "kPre"
    check("...with every way out of it a return: a name with the gate open never reaches the switch",
          ("return call(core, cpu, memory, heap, err);" in gate,
           "return call(f.floating, cpu, memory, heap, err);" in gate,
           gate.rstrip().endswith("return true;\n        }\n    }")), (True, True, True))

    table_src = unit[unit.index("constexpr GlEntry kGlEntry[] = {"):]
    table_src = table_src[:table_src.index("\n};")]
    rows = re.findall(r'\{"([^"]+)", (\w+)\},', table_src)
    table = {n: (int(v) if v.isdigit() else v) for n, v in rows}
    check(f"the table has every name the chain and the prelude spell ({len(want)}), each at its first arm "
          "or the prelude's",
          sorted(n for n in set(want) | set(table) if want.get(n) != table.get(n)), [])
    check("...once each, sorted byte by byte, so that the bisection finds every one",
          (len(rows) == len(table),
           [a for (a, _), (b, _) in zip(rows, rows[1:]) if a.encode() >= b.encode()]), (True, []))

    # The bridge asks it once an import, and hands it to the call.
    classify = read_source("core/src/bridge/objc_bridge.mm")
    check("...asked once per import at load, and handed to every call of a GL import",
          ("__atomic_store_n(&gles_entry_[i], GlesBridge::entrySection(s), __ATOMIC_RELAXED);" in classify,
           "gles_entry_.assign(room, GlesBridge::kEntryLookUp);" in classify,
           "ok = gles_.call(sym, interpreter, memory_, libc_.heap(), &err,\n"
           "                                glesEntry(import_index));" in classify,
           "if (entry == kEntryLookUp) entry = entrySection(sym_name);" in door),
          (True, True, True, True))

    if not M32RUN.exists():
        print("  \033[33mskip\033[0m no m32run")
        return
    ask = sorted(want) + ["_glNotAFunction", "_glEnableOES"]
    expect = {n: ("prelude" if want.get(n) == "kPre" else str(want.get(n, 0))) for n in ask}

    def answers(env=None) -> dict[str, str]:
        r = subprocess.run([str(M32RUN), "--gl-entries", *ask], capture_output=True, text=True,
                           env={**os.environ, **(env or {})}, timeout=60)
        return dict(line.split(" ", 1) for line in r.stdout.splitlines() if " " in line)

    got = answers()
    check("m32run's bisection of the table gives every one of them back, and 0 for a name it has not",
          [n for n in ask if got.get(n) != expect[n]], [])
    off = answers({"IOS32_SECTIONS": "0"})
    check("...and 0, the whole chain, for every name under IOS32_SECTIONS=0",
          sorted({v for v in off.values()}), ["0"])


TEXTURE_READ_CHECK = ROOT / "build/texture_read_check"


@tier("mac")
def check_a_texture_the_cpu_does_not_share_is_read_through_a_blit() -> None:
    """glReadPixels and glCopyTexSubImage2D read a private texture by a blit.

    A texture made with no storage mode is the device's default, shared on a
    phone and private on the iOS simulator, and -[MTLTexture getBytes:] does
    not hand a private one's picture back. A measuring app's every
    glReadPixels on the simulator came back as zeroes -- an 8x8 framebuffer
    cleared to 7f336699 read 00000000 -- where the iPhone 5 read its picture
    (devprobe's fw.gldraw.rounding, fw.pvrtc.control.rgba8.16x16).

    Both read through ios32::readTextureRegion (ios32/metal_texture_read.h):
    getBytes for a texture the CPU shares, and otherwise a blit into a buffer
    it shares, waited for. m32run has no Metal device, so
    tools/texture_read_check.mm gives the function a private texture cleared
    by a render pass to the probe's clear colour, two texels of it written by
    a blit, and a shared one written by the CPU, and reads each whole and as
    a region.
    """
    print("\na texture the CPU does not share is read through a blit")
    header = (ROOT / "core/include/ios32/metal_texture_read.h").read_text()
    fn = header[header.index("inline bool readTextureRegion("):]
    fn = fn[:fn.index("\n}\n")]
    shared = fn.find("if (src.storageMode == MTLStorageModeShared) {")
    check("a shared texture is read in the one getBytes, and any other by a blit into a shared buffer",
          (-1 < shared
           < fn.find("[src getBytes:out bytesPerRow:bytes_per_row fromRegion:region mipmapLevel:0];")
           < fn.find("return true;"),
           "options:MTLResourceStorageModeShared];" in fn,
           "[blit copyFromTexture:src" in fn and "toBuffer:staging" in fn,
           "[cmd waitUntilCompleted];" in fn,
           "if (read) memcpy(out, staging.contents, length);" in fn,
           "[staging release];" in fn),
          (True, True, True, True, True, True))
    src = read_source("core/src/metal_gl.mm")

    def body(head: str) -> str:
        i = src.index(head)
        return src[i:src.index("\n}\n", i)]

    read = body("\nvoid ios32_glReadPixels(")
    copy = body("void ios32_glCopyTexSubImage2D(")
    # Each by way of readTargetRegion, which widens a one- or two-channel
    # target (EXT_texture_rg) and reads through the function either way.
    target = body("void readTargetRegion(id<MTLTexture> src, MTLRegion region, uint8_t* out) {")
    check("glReadPixels and glCopyTexSubImage2D read through it, and never getBytes on their own",
          ('#include "ios32/metal_texture_read.h"' in src,
           read.count("readTargetRegion(src, MTLRegionMake2D("), read.count("[src getBytes:"),
           copy.count("readTargetRegion(src, MTLRegionMake2D("), copy.count("[src getBytes:"),
           target.count("ios32::readTextureRegion(src, S().queue, region,"), target.count("[src getBytes:")),
          (True, 2, 0, 1, 0, 2, 0))
    tool = (ROOT / "tools/texture_read_check.mm").read_text()
    check("...and the GPU check is given the same function",
          ('#include "ios32/metal_texture_read.h"' in tool,
           "ios32::readTextureRegion(t, queue," in tool), (True, True))
    if not TEXTURE_READ_CHECK.exists():
        check("texture_read_check is built", False, True)
        return
    r = subprocess.run([str(TEXTURE_READ_CHECK)], capture_output=True, text=True, timeout=60)
    if r.returncode == 2:
        print(f"  skipped: {r.stdout.strip()}")
        return
    check("the reads ran", (r.returncode, r.stderr.strip()), (0, ""))
    got = dict(line.split(": ", 1) for line in r.stdout.splitlines() if ": " in line)
    clear = "7f336699"
    rows = {f"row {n}": " ".join([clear] * 4) for n in (0, 2)}
    rows["row 1"] = f"{clear} 10203040 a0b0c0d0 {clear}"
    rows["region 1,1 2x1"] = "10203040 a0b0c0d0"
    check("the private texture is private, and is read back as it was drawn: the clear, and two texels",
          (got.get("private storage"),
           {k: got.get(f"private, {k}") for k in rows}), ("yes", rows))
    check("...and the shared one the same way",
          {k: got.get(f"shared, {k}") for k in rows}, rows)


def _cases_of(body: str) -> dict[str, str]:
    """What each `case X:` of a switch sets *params to, labels that fall through sharing it."""
    out: dict[str, str] = {}
    pending: list[str] = []
    for line in body.splitlines():
        for label in re.findall(r"case (\w+):", line):
            pending.append(label)
        m = re.search(r"\*params = ([^;]+);", line)
        if m and pending:
            for label in pending:
                out[label] = m.group(1).strip()
            pending = []
        elif "break;" in line or "{" in line and pending and "case" not in line:
            pass
    return out


@tier("anywhere")
def check_the_limits_are_the_devices() -> None:
    """GL ES's limits, precisions and bit depths are what the iPhone 5 answered.

    devprobe asked an iPhone 5 (SGX543, iOS 9.0.2) for every limit of an
    ES 2.0 context, with no framebuffer and with an RGBA8 one with 24 bits of
    depth, and for the precision of each shader type (fw.gles.limits.ES2,
    fw.gles.shaderPrecision). The answers here differed in four ways:

      * Metal's own numbers -- 16 texture units, 1024 uniform vectors a
        stage, 15 varyings, textures up to 8192 or 16384 -- where the device
        said 8, 128 and 64, 8 and 4096, and IEEE single precision for every
        float where the device said 8 bits for lowp and 10 for mediump;
      * two words where one was written: the point and line ranges asked as
        integers left the second word as the guest's buffer had it, and the
        point range was 1 to 1 where the device draws points up to 511;
      * names nobody answered and so zero: GL_SUBPIXEL_BITS, GL_PACK_ALIGNMENT,
        the anisotropy limit the extension list promises;
      * the framebuffer's: 32 bits of depth and 8 of stencil whatever was
        attached, and a read format for a framebuffer there is none of, where
        the device raised GL_INVALID_FRAMEBUFFER_OPERATION.

    The Metal backend is not built on the host, so this reads the source and
    holds each number to the device's.
    """
    print("\nthe limits are the device's")
    src = read_source("core/src/metal_gl.mm")
    i = src.index("static bool integerState(GLenum pname, GLint* params) {")
    geti = src[i:src.index("\n}\n", i)]
    cases = _cases_of(geti)
    # fw.gles.limits.ES2, noFramebuffer, on the device.
    device = {"GL_MAX_TEXTURE_IMAGE_UNITS": "8", "GL_MAX_COMBINED_TEXTURE_IMAGE_UNITS": "8",
              "0x8B4C": "8", "GL_MAX_VERTEX_UNIFORM_VECTORS": "128",
              "GL_MAX_FRAGMENT_UNIFORM_VECTORS": "64", "GL_MAX_VARYING_VECTORS": "8",
              "GL_MAX_VERTEX_ATTRIBS": "16", "GL_SUBPIXEL_BITS": "4",
              "GL_PACK_ALIGNMENT": "C().pack_alignment",
              "GL_MAX_TEXTURE_SIZE": "maxTextureSize()", "GL_MAX_RENDERBUFFER_SIZE": "maxTextureSize()",
              "0x851C": "maxTextureSize()"}
    check("each limit glGetIntegerv answers is the device's",
          {k: cases.get(k) for k in device}, device)
    check("...the texture size held to the device's 4096, and the pack alignment starting at 4",
          ("constexpr GLsizei kEraMaxTextureSize = 4096;" in src,
           "s.max_texture_size = std::min<GLsizei>(gpu, kEraMaxTextureSize);" in src,
           "int pack_alignment = 4;" in src), (True, True, True))
    rng = src[src.index("void pointAndLineRange(GLenum pname, GLfloat out[2]) {"):]
    rng = rng[:rng.index("\n}\n")]
    floats = src[src.index("static int floatState("):]
    floats = floats[:floats.index("\n}\n")]
    check("a point is 1 to 511 as the device said, a line 1 to 1 as Metal draws one, "
          "two values to every get, and the anisotropy limit is 2",
          ("out[0] = 1.0f;" in rng, "out[1] = point ? 511.0f : 1.0f;" in rng,
           "case GL_ALIASED_POINT_SIZE_RANGE:" in floats, "case kSmoothPointSizeRange:" in floats,
           "pointAndLineRange(pname, out); return 2;" in floats,
           "case kMaxTextureMaxAnisotropy: *out = 2.0f; return 1;" in floats),
          (True,) * 6)

    # fw.gles.shaderPrecision: {range, precision} by type, the same for both stages.
    prec = src[src.index("void ios32_glGetShaderPrecisionFormat("):]
    prec = prec[:prec.index("\n}\n")]
    told = {}
    default = re.search(r"GLint lo = (\d+), hi = (\d+), bits = (\d+);", prec)
    for t in ("GL_LOW_FLOAT", "GL_MEDIUM_FLOAT", "GL_HIGH_FLOAT", "GL_LOW_INT", "GL_MEDIUM_INT",
              "GL_HIGH_INT"):
        at = prec.find(f"case {t}:")
        if at < 0:
            told[t] = tuple(int(g) for g in default.groups()) if default else None
            continue
        m = re.search(r"lo = hi = (\d+);\s*bits = (\d+);", prec[at:])
        told[t] = (int(m.group(1)), int(m.group(1)), int(m.group(2))) if m else None
    check("each precision is the device's: lowp 0/8, mediump 15/10, highp 127/23, every int 23/0",
          told, {"GL_LOW_FLOAT": (0, 0, 8), "GL_MEDIUM_FLOAT": (15, 15, 10),
                 "GL_HIGH_FLOAT": (127, 127, 23), "GL_LOW_INT": (23, 23, 0),
                 "GL_MEDIUM_INT": (23, 23, 0), "GL_HIGH_INT": (23, 23, 0)})

    # The bound framebuffer's depth and stencil: 24 and 8 with none bound,
    # 24 and 0 for RGBA8 with GL_DEPTH_COMPONENT24_OES.
    bits = src[src.index("void depthAndStencilBits(int* depth, int* stencil) {"):]
    bits = bits[:bits.index("\n}\n")]
    check("the depth and stencil bits are the attachments', 24 and 8 with none bound",
          ("*depth = 24;\n    *stencil = 8;\n    if (!C().bound_fbo) return;\n    *depth = *stencil = 0;"
           in bits,
           "case GL_DEPTH_COMPONENT24_OES: *depth = 24; break;" in bits,
           "case GL_DEPTH24_STENCIL8_OES: *depth = 24; *stencil = 8; break;" in bits,
           "case GL_DEPTH_COMPONENT16: *depth = 16; break;" in bits,
           "r.internal = internalformat;" in src),
          (True, True, True, True, True))
    read = geti[geti.index("case 0x8B9B:    // IMPLEMENTATION_COLOR_READ_FORMAT"):]
    read = read[:read.index("break;\n        }")]
    check("the read format is GL_INVALID_FRAMEBUFFER_OPERATION, 0x506 as the device said, "
          "and nothing written with no framebuffer to read",
          ("if (ios32_glCheckFramebufferStatus(GL_FRAMEBUFFER) != GL_FRAMEBUFFER_COMPLETE) {\n"
           "                setError(GL_INVALID_FRAMEBUFFER_OPERATION);\n                return false;" in read,
           "*params = pname == 0x8B9B ? GL_RGBA : GL_UNSIGNED_BYTE;" in read), (True, True))

    # fw.gles.strings.ES1: no shading language, NULL and GL_INVALID_ENUM.
    s = src[src.index("const GLubyte* ios32_glGetString(GLenum name) {"):]
    s = s[:s.index("\n}\n")]
    check("an ES 1.1 context names no shading language: NULL and GL_INVALID_ENUM",
          ("if (es1 && name == GL_SHADING_LANGUAGE_VERSION) {\n"
           "            if (S().active) setError(GL_INVALID_ENUM);\n            return nullptr;" in s,
           s.index("name == GL_SHADING_LANGUAGE_VERSION) {") < s.index("FORWARD_IF_GL_R(glGetString(name));"),
           "default:\n            setError(GL_INVALID_ENUM);\n            return nullptr;" in s),
          (True, True, True))


_GL_ERRORS = {0x500: "GL_INVALID_ENUM", 0x501: "GL_INVALID_VALUE", 0x502: "GL_INVALID_OPERATION"}


@tier("anywhere")
def check_the_backend_refuses_what_the_device_refused() -> None:
    """Each call the iPhone 5 refused is refused here with the error it raised.

    devprobe's fw.gles.errors makes thirty-odd calls an ES 2.0 driver refuses
    and reads glGetError after each. The device raised an error for every one
    of the eighteen this answered GL_NO_ERROR to, and the call changed
    nothing; here most of them changed state. Each is refused now with the
    device's error, before anything is noted of it. Those whose refusal would
    take a picture away that the era's drivers may have drawn -- a BGRA
    internal format, an RGB image into an RGBA texture, a PVRTC texture that is
    not square -- are left as they were; see docs/graphics.md.

    The Metal backend is not built on the host, so this reads the source.
    """
    print("\nthe backend refuses what the device refused")
    src = read_source("core/src/metal_gl.mm")

    def body(head: str) -> str:
        i = src.index(head)
        return src[i:src.index("\n}\n", i)]

    # The device's error for each, from fw.gles.errors on the iPhone 5, and
    # the line that raises it here.
    device = {
        "generateMipmap.npot": (0x502, body("void ios32_glGenerateMipmap(GLenum target) {"),
                                "if (t->pvrtc_decoded || isPvrtcFormat(t->fmt) || !pow2) {\n"
                                "        setError(GL_INVALID_OPERATION);"),
        "texImage.level-1": (0x501, body("void ios32_glTexImage2D(GLenum target, GLint level,"),
                             "setError(level < 0 ? GL_INVALID_VALUE : GL_INVALID_OPERATION);"),
        "texImage.rgba.type565": (0x502, body("void ios32_glTexImage2D(GLenum target, GLint level,"),
                                  "setError(level < 0 ? GL_INVALID_VALUE : GL_INVALID_OPERATION);"),
        "compressed.pvrtc4.8x8.size31": (0x501, body("void ios32_glCompressedTexImage2D("),
                                         "size_t(imageSize) < ios32::pvrtcLevelBytes(internalformat, width, height))) {\n"
                                         "        setError(GL_INVALID_VALUE);"),
        "compressed.pvrtc4.12x12": (0x502, body("void ios32_glCompressedTexImage2D("),
                                    "if (!pow2) {\n        setError(GL_INVALID_OPERATION);"),
        "texParameter.pname0x1234": (0x500, body("void ios32_glTexParameteri(GLenum target, GLenum pname, GLint param) {"),
                                     "if (!textureParameterNamed(pname)) setError(GL_INVALID_ENUM);"),
        "texParameter.minFilterClamp": (0x500, body("void ios32_glTexParameteri(GLenum target, GLenum pname, GLint param) {"),
                                        "if (!min_ok) { setError(GL_INVALID_ENUM); return; }"),
        "bindTexture.cubeAs2D": (0x502, body("void ios32_glBindTexture("),
                                 "it->second.cube != (target == GL_TEXTURE_CUBE_MAP)) {\n"
                                 "            FORWARD_IF_GL(glBindTexture(target, texture));\n"
                                 "            setError(GL_INVALID_OPERATION);"),
        "useProgram.999": (0x501, body("void ios32_glUseProgram("),
                           "setError(S().shaders.count(program) ? GL_INVALID_OPERATION : GL_INVALID_VALUE);"),
        "pixelStore.alignment3": (0x501, body("void ios32_glPixelStorei("),
                                  "if (param != 1 && param != 2 && param != 4 && param != 8) {\n"
                                  "        setError(GL_INVALID_VALUE);"),
        "lineWidth.0": (0x501, body("void ios32_glLineWidth("),
                        "if (width > 0.0f) C().line_width = width;\n    else setError(GL_INVALID_VALUE);"),
        "viewport.width-1": (0x501, body("void ios32_glViewport(GLint x, GLint y, GLsizei width, GLsizei height) {"),
                             "if (width < 0 || height < 0) {\n        setError(GL_INVALID_VALUE);"),
        "readPixels.rgb": (0x500, body("\nvoid ios32_glReadPixels("),
                           "once(\"glReadPixels only reads RGBA8\");\n        setError(GL_INVALID_ENUM);"),
    }
    got = {}
    for what, (code, text, line) in device.items():
        got[what] = _GL_ERRORS[code] if line in text and _GL_ERRORS[code] in line else "no such line"
    check("each refusal raises the device's error",
          got, {what: _GL_ERRORS[code] for what, (code, _, _) in device.items()})
    tex = body("void ios32_glTexImage2D(GLenum target, GLint level,")
    fits = src[src.index("static bool typeFitsFormat(GLenum format, GLenum type) {"):]
    fits = fits[:fits.index("\n}\n")]
    check("...a 5-6-5 pixel only for RGB and a 4-4-4-4 or 5-5-5-1 one only for RGBA",
          ("case GL_UNSIGNED_SHORT_5_6_5: return format == GL_RGB;" in fits,
           "case GL_UNSIGNED_SHORT_5_5_5_1: return format == GL_RGBA;" in fits), (True, True))
    check("...and a refused image is noted as nothing: it is refused before noteTextureImage",
          tex.index("if (level < 0 || !typeFitsFormat(format, type)) {") < tex.index("noteTextureImage("),
          True)
    status = body("GLenum ios32_glCheckFramebufferStatus(GLenum target) {")
    check("a framebuffer with nothing attached is GL_FRAMEBUFFER_INCOMPLETE_MISSING_ATTACHMENT, "
          "0x8cd7 as the device said",
          ("return GL_FRAMEBUFFER_INCOMPLETE_MISSING_ATTACHMENT;" in status,
           "!it->second.depth_rbo && !it->second.stencil_rbo))" in status), (True, True))
    # glEnable of a number that is no capability is the bridge's: it keeps or
    # drops ES 1.1's switches, and refuses the rest, holding whatever error the
    # backend already had first. The device: glEnable(0x1234) then
    # glUseProgram(999) read back 0x500, 0, 0.
    bridge = read_source("core/src/bridge/gles_bridge.mm")
    known = bridge[bridge.index("bool isKnownCapability(GLenum c) {"):]
    known = known[:known.index("\n}\n")]
    enable = bridge[bridge.index('if (sym == "_glEnable" || sym == "_glDisable") {'):]
    enable = enable[:enable.index('if (sym == "_glIsEnabled") {')]
    check("glEnable(0x1234) is GL_INVALID_ENUM behind the backend's own, and an ES 1.1 switch is not",
          ("0x1234" in known, "case 0x0DE1:  // GL_TEXTURE_2D" in known,
           "case 0x0B50:  // GL_LIGHTING" in known,
           "else if (!isKnownCapability(c)) raise(GL_INVALID_ENUM);" in enable),
          (False, True, True, True))
    check("glLineWidth reaches the backend, which is where it is refused",
          ('if (sym == "_glLineWidth") { glLineWidth(a.f()); return true; }' in bridge,
           "#define glLineWidth ios32_glLineWidth" in read_source("core/include/ios32/gl_dispatch.h")),
          (True, True))
    # A compressed texture, and one decoded on this side, is refused a mipmap
    # chain as the device refused one for each PVRTC texture it was given
    # (fw.pvrtc.*, generateMipmap 0x502).
    mip = body("void ios32_glGenerateMipmap(GLenum target) {")
    check("glGenerateMipmap refuses a PVRTC texture, a decoded one included, before any level is made",
          (-1 < mip.find("if (t->pvrtc_decoded || isPvrtcFormat(t->fmt) || !pow2) {")
           < mip.find("[blit generateMipmapsForTexture:t->tex];"),
           "f == MTLPixelFormatPVRTC_RGBA_2BPP" in src), (True, True))


@tier("anywhere")
def check_uniform_locations_are_laid_out_at_link() -> None:
    """An array uniform's elements are locations in a row, laid out when the program links.

    devprobe's fw.gles.shader.arrayUniform links `uniform vec4 u[3]; uniform
    float f;` and asks the locations of u, u[0], u[2], u[3] and f. The iPhone
    5 answered 0, 0, 2, -1 and 3: the elements in a row and the next uniform
    after them. Here locations were handed out as they were asked for, and
    answered 0, 0, 1, -1 and 2 -- u[2] the second location asked, f the third
    -- so a guest that reached an element by adding to the array's location
    wrote another uniform. They are laid out at the link now, each element of
    each active uniform in the order the program lists them.
    """
    print("\nuniform locations are laid out at the link")
    src = read_source("core/src/metal_gl.mm")
    link = src[src.index("    p.locs.clear();"):]
    link = link[:link.index("p.linked = true;")]
    check("every element of every active uniform has its location at the link, in order, a matrix one a column",
          ("for (size_t i = 0; i < p.t.uniforms.size(); ++i) {" in link,
           "for (int e = 0; e < u.listed; ++e)" in link,
           "for (int c = 0; c < uniformColumns(u); ++c) p.locs.push_back({(int)i, e, c});" in link),
          (True, True, True))

    # What that layout answers for the probe's two uniforms, as the device did.
    def locations(uniforms: list[tuple[str, int]]) -> dict[str, int]:
        locs = [(name, e) for name, n in uniforms for e in range(max(n, 1))]
        out = {}
        for asked in ("u", "u[0]", "u[2]", "u[3]", "f"):
            name, _, rest = asked.partition("[")
            element = int(rest.rstrip("]")) if rest else 0
            out[asked] = locs.index((name, element)) if (name, element) in locs else -1
        return out
    check("...which for vec4 u[3] and float f is the device's 0, 0, 2, -1, 3",
          locations([("u", 3), ("f", 1)]), {"u": 0, "u[0]": 0, "u[2]": 2, "u[3]": -1, "f": 3})


@tier("anywhere")
def check_the_texture_lod_extension_is_translated() -> None:
    """GL_EXT_shader_texture_lod's functions sample at a level or a gradient.

    devprobe's fw.gles.shader.textureLod links a fragment shader that says
    `#extension GL_EXT_shader_texture_lod : enable` and samples with
    texture2DLodEXT. The iPhone 5 linked it; here the name went through the
    translator as a call to a function nobody defined, and Metal refused the
    program at the link. The three level forms are the vertex shader's
    spellings, and the three gradient forms give Metal a gradient2d or a
    gradientcube. The crate's test (the_texture_lod_extension_samples_at_a_
    level_or_a_gradient, run by `cargo test -p ios32-glsl`) holds the six
    translations; this holds the names to the table that decides a texture
    call and the test to the crate.
    """
    print("\nthe texture LOD extension is translated")
    types = rust_glsl("types.rs")
    emit = rust_glsl("emit.rs")
    table = types[types.index("pub(crate) fn is_texture_builtin(n: &[u8]) -> bool {"):]
    table = table[:table.index("\n}\n")]
    names = ("texture2DLodEXT", "texture2DProjLodEXT", "textureCubeLodEXT", "texture2DGradEXT",
             "texture2DProjGradEXT", "textureCubeGradEXT")
    check("the six are texture calls",
          [n for n in names if f'b"{n}"' not in table], [])
    call = emit[emit.index("fn texture_call(&mut self, func: &[u8], args: &[Expr]) -> R<Vec<u8>> {"):]
    call = call[:call.index("\n    }\n")]
    check("...a level form is its vertex spelling, and a gradient one samples with Metal's gradient",
          ('b"texture2DLodEXT" => b"texture2DLod",' in call,
           'b"textureCubeLodEXT" => b"textureCubeLod",' in call,
           'let kind = if func == b"textureCubeGradEXT" { "gradientcube(" } else { "gradient2d(" };' in call,
           'func == b"texture2DProjGradEXT"' in call[:call.index("ios32_proj(")]),
          (True, True, True, True))
    check("...and the crate's own test translates all six",
          "fn the_texture_lod_extension_samples_at_a_level_or_a_gradient() {" in rust_glsl("tests.rs"),
          True)


@tier("anywhere")
def check_a_framebuffer_of_the_guests_draws_with_no_drawable() -> None:
    """A clear and a draw into a framebuffer object land with no layer, and read back.

    devprobe makes an EAGL context with no CAEAGLLayer anywhere, binds a
    framebuffer with an RGBA8 renderbuffer of its own, clears it, draws and
    reads it back with glReadPixels. The iPhone 5 drew every one, under each
    of the five SDKs it was linked with (fw.gldraw, fw.pvrtc: a clear to
    7f336699 read back as 7f336699). Here all twenty lines read zeroes: a pass
    opened only inside a frame and a frame only with a drawable, ensureFrame
    said no without a layer, so the draw was dropped and the clear stayed owed
    to a pass that never opened. A frame given up for want of a drawable (an
    empty pool) dropped the passes into textures the same way.

    A pass into a framebuffer of the guest's own now opens, when there is no
    drawable to be had, in a frame with none: it takes a count of the
    semaphore and the next slot of the scratch ring as any frame does, and
    ends at the next commit -- glFlush, glFinish, the readback, a present, the
    session's end -- or a drawable joins it. The default framebuffer still
    needs the drawable.

    The Metal backend is not built on the host, so this reads the source.
    """
    print("\na framebuffer of the guest's draws with no drawable")
    src = read_source("core/src/metal_gl.mm")

    def body(head: str) -> str:
        i = src.index(head)
        return src[i:src.index("\n}\n", i)]

    enc = body("bool ensureEncoder() {")
    check("a pass asks for a frame for its target, not for the drawable's frame alone",
          ("if (!ensureFrameForTarget()) return false;" in enc,
           "if (!ensureFrame()) return false;" in enc),
          (True, False))
    target = body("bool ensureFrameForTarget() {") if "bool ensureFrameForTarget() {" in src else ""
    check("...which is the drawable's when there is one, and otherwise one with none for "
          "a framebuffer that is not the default",
          (-1 < target.find("if (ensureFrame()) return true;") < target.find("resolveTarget();")
           < target.find("return !s.rt_default && openOffscreenFrame();")),
          True)
    off = body("bool openOffscreenFrame() {") if "bool openOffscreenFrame() {" in src else ""
    check("a frame with no drawable takes a count of the semaphore and a command buffer, "
          "once, and the next slot of the scratch ring",
          (-1 < off.find("if (s.cmd) return true;")
           < off.find("dispatch_semaphore_wait(s.inflight, DISPATCH_TIME_FOREVER);")
           < off.find("s.cmd = [[s.queue commandBuffer] retain];")
           < off.find("s.frame_offscreen = true;") < off.find("resetScratch();"),
           "dispatch_semaphore_signal(s.inflight);\n        return false;" in off,
           "bool frame_offscreen = false;" in src),
          (True, True, True))
    flush = body("void flushCommands(")
    ends = flush[flush.find("if (ends_the_frame) {\n        s.frame_offscreen = false;"):]
    check("...and ends at its commit, the count given back when the GPU has run it, "
          "with no command buffer put in its place",
          ("const bool ends_the_frame = s.frame_offscreen;" in flush,
           -1 < flush.find("[cmd addCompletedHandler:^(id<MTLCommandBuffer>) "
                           "{ dispatch_semaphore_signal(sem); }];") < flush.find("[cmd commit];"),
           "s.frame = (s.frame + 1) % kFramesInFlight;" in ends[:ends.find("} else {")],
           "++s.frame_seq;" in ends[:ends.find("} else {")],
           "s.cmd = [[s.queue commandBuffer] retain];" in ends[ends.find("} else {"):]
           if "} else {" in ends else False),
          (True, True, True, True, True))
    frame = body("bool ensureFrame() {")
    check("a drawable taken while it is open joins it: no second count, command buffer or "
          "scratch slot, and the count stays the frame's when there is no drawable",
          ("const bool joining = s.frame_offscreen;" in frame,
           "if (!joining) dispatch_semaphore_wait(s.inflight, DISPATCH_TIME_FOREVER);" in frame,
           "if (!joining) dispatch_semaphore_signal(s.inflight);" in frame,
           "if (!joining) resetScratch();" in frame,
           frame.count("dispatch_semaphore_wait(") == frame.count("if (!joining) dispatch_semaphore_wait(")),
          (True, True, True, True, True))
    present = body("void metalGlPresent() {\n")
    lost = present[present.index("if (s.frame_lost) {"):]
    lost = lost[:lost.index("return;")]
    nothing = present[present.index("if (!s.drawable || !s.cmd) {"):]
    nothing = nothing[:nothing.index("return;")]
    reset = body("void metalGlReset() {\n")
    check("a present with nothing to present, a frame given up and a session's end each "
          "commit it",
          ("if (s.frame_offscreen) flushCommands(false);" in lost,
           "if (s.frame_offscreen) flushCommands(false);" in nothing,
           -1 < reset.find("if (s.frame_offscreen) flushCommands(false);")
           < reset.find("if (id<MTLCommandBuffer> cmd = takeCommandBuffer(s)) {")),
          (True, True, True))
    read = body("\nvoid ios32_glReadPixels(")
    check("a readback performs the owed clear, commits and waits, and then reads",
          -1 < read.find("performPendingClear();") < read.find("flushCommands();")
          < read.find("id<MTLTexture> src = readTarget();"), True)
    target_read = body("id<MTLTexture> readTarget() {")
    check("...what it reads being the framebuffer's own texture, with or without a drawable",
          "if (!s.rt_default) return s.rt_color;" in target_read, True)
    resolve = body("void ios32_glResolveMultisampleFramebufferAPPLE(void) {")
    check("a resolve into a texture takes the same frame",
          "if (!ensureFrameForTarget()) return;" in resolve, True)


@tier("anywhere")
def check_a_clear_owed_to_the_drawable_is_not_taken_by_a_texture() -> None:
    """A pass opens with the owed clear only on the framebuffer it was asked of.

    glBindFramebuffer performs a clear still owed before the binding moves,
    except when the old target is the drawable and there is none to be had --
    no layer, or a frame given up for want of one -- and then the clear stays
    owed. With passes into textures opening in a frame with no drawable (see
    check_a_framebuffer_of_the_guests_draws_with_no_drawable), the next such
    pass would have opened with the screen's clear: a render target the guest
    draws over without clearing would have come out in the screen's colour.
    The clear remembers the framebuffer it was asked of, a pass on another
    leaves it owed, and a clear asked of another framebuffer gives it up.
    """
    print("\na clear owed to the drawable is not taken by a texture")
    src = read_source("core/src/metal_gl.mm")

    def body(head: str) -> str:
        i = src.index(head)
        return src[i:src.index("\n}\n", i)]

    ctx = src[src.index("struct GlContext {"):]
    ctx = ctx[:ctx.index("\n};\n")]
    check("the owed clear names the framebuffer it was asked of, in the context",
          "GLuint pending_clear_fbo = 0;" in ctx, True)
    clear = body("void ios32_glClear(GLbitfield mask) {")
    check("glClear owes it to the framebuffer bound, giving up one owed to another",
          (-1 < clear.find("if (C().pending_clear_fbo != C().bound_fbo) {")
           < clear.find("C().pending_clear_fbo = C().bound_fbo;")
           < clear.find("C().pending_clear_color = true;")), True)
    enc = body("bool ensureEncoder() {")
    check("a pass takes it only on that framebuffer, and leaves it owed on another",
          ("const bool owed_here = C().pending_clear_fbo == C().bound_fbo;" in enc,
           "owed_here && C().pending_clear_color ? MTLLoadActionClear : MTLLoadActionLoad;" in enc,
           "owed_here && C().pending_clear_depth ? MTLLoadActionClear : MTLLoadActionLoad;" in enc,
           "owed_here && C().pending_clear_stencil ? MTLLoadActionClear : MTLLoadActionLoad;" in enc,
           "if (owed_here) {\n        C().pending_clear_color = C().pending_clear_depth = false;" in enc),
          (True, True, True, True, True))
    perform = body("void performPendingClear() {")
    check("...and nothing opens a pass for a clear owed elsewhere",
          -1 < perform.find("if (C().pending_clear_fbo != C().bound_fbo) return;")
          < perform.find("ensureEncoder()"), True)


@tier("anywhere")
def check_an_es1_context_lists_the_paletted_formats() -> None:
    """An ES 1.1 context lists fourteen compressed formats, as the device's did.

    devprobe's fw.gles.limits.ES1 asked an iPhone 5 for GL_NUM_COMPRESSED_
    TEXTURE_FORMATS and the list: 14, the four PVRTC formats and then the ten
    of GL_OES_compressed_paletted_texture, 0x8B90 to 0x8B99, which are part
    of ES 1.1. Here it was the four. glCompressedTexImage2D already takes the
    ten (expandPalettedTexture), so the list now says so in an ES 1.1 context.
    An ES 2.0 context's list was the four on the device too, and stays so.
    glGetFloatv and glGetBooleanv ask the integer form into a buffer as long as
    the longest answer.

    The Metal backend is not built on the host, so this reads the source.
    """
    print("\nan ES 1.1 context lists the paletted formats")
    src = read_source("core/src/metal_gl.mm")

    def body(head: str) -> str:
        i = src.index(head)
        return src[i:src.index("\n}\n", i)]

    geti = body("static bool integerState(GLenum pname, GLint* params) {")
    n = geti[geti.index("case GL_NUM_COMPRESSED_TEXTURE_FORMATS:"):]
    n = n[:n.index("break;")]
    lst = geti[geti.index("case GL_COMPRESSED_TEXTURE_FORMATS:"):]
    lst = lst[:lst.index("// The framebuffer's own shape.")]
    m = re.search(r"constexpr GLenum kFirstPalettedFormat = (0x[0-9A-F]+), "
                  r"kLastPalettedFormat = (0x[0-9A-F]+);", src)
    check("the paletted formats are 0x8B90 to 0x8B99",
          (m.group(1), m.group(2)) if m else None, ("0x8B90", "0x8B99"))
    check("...counted in an ES 1.1 context alone, after the PVRTC four",
          ("? 4 : 0) +" in n, "(guestContextIsES1()" in n,
           "? GLint(kLastPalettedFormat - kFirstPalettedFormat + 1)" in n),
          (True, True, True))
    check("...and listed after them, in order",
          (-1 < lst.find("params[n++] = GL_COMPRESSED_RGBA_PVRTC_2BPPV1_IMG;")
           < lst.find("if (guestContextIsES1()) {")
           < lst.find("for (GLenum f = kFirstPalettedFormat; f <= kLastPalettedFormat; ++f)")),
          True)
    compressed = body("void ios32_glCompressedTexImage2D(")
    check("...which are the formats glCompressedTexImage2D expands",
          "if (internalformat >= 0x8B90 && internalformat <= 0x8B99) {" in compressed, True)
    words = re.search(r"constexpr int kMostIntegerWords = (\d+);", src)
    check("...and the most words a get writes is room for fourteen",
          int(words.group(1)) >= 14 if words else False, True)


@tier("anywhere")
def check_the_es1_matrix_stacks_are_the_devices() -> None:
    """The projection stack is two deep and each texture stack four, and past that is an error.

    devprobe's fw.gles.limits.ES1 on an iPhone 5: 16 modelview matrices, 2
    projection and 4 texture ones. Here all three were 16, and a push past the
    end and a pop of the last matrix were quiet. ES 1.1 raises
    GL_STACK_OVERFLOW and GL_STACK_UNDERFLOW and leaves the stack alone, so a
    guest that pushed its projection twice on the device met the error and
    kept its matrix; here it went one deeper. The shim keeps sixteen of each
    and stops each at its own depth.

    The fixed-function shim is not built on the host, so this reads the source.
    """
    print("\nthe ES 1.1 matrix stacks are the device's")
    hdr = read_source("core/include/ios32/gles_bridge.h")
    src = read_source("core/src/bridge/gles_bridge.mm")
    m = re.search(r"static constexpr int kModelviewDepth = (\d+), kProjectionDepth = (\d+), "
                  r"kTextureDepth = (\d+);", hdr)
    check("the depths are the device's: 16 modelview, 2 projection, 4 texture",
          tuple(int(g) for g in m.groups()) if m else None, (16, 2, 4))
    check("...the stack after the modelview and the projection ones being a texture unit's",
          "return stack == 0 ? kModelviewDepth : stack == 1 ? kProjectionDepth : kTextureDepth;"
          in hdr, True)
    check("GL_MAX_*_STACK_DEPTH answer each",
          ("case kMaxModelviewStack: return one(FixedFunction::kModelviewDepth);" in src,
           "case kMaxProjectionStack: return one(FixedFunction::kProjectionDepth);" in src,
           "case kMaxTextureStack: return one(FixedFunction::kTextureDepth);" in src),
          (True, True, True))
    push = src[src.index('if (sym == "_glPushMatrix") {'):]
    push = push[:push.index('if (sym == "_glPopMatrix") {')]
    pop = src[src.index('if (sym == "_glPopMatrix") {'):]
    pop = pop[:pop.index("return true;\n    }")]
    check("a push past the stack's own depth is GL_STACK_OVERFLOW, a pop of its last matrix "
          "GL_STACK_UNDERFLOW, each held behind an error the backend already had",
          ("if (top + 1 < FixedFunction::depthOf(which)) {" in push,
           "held_gl_error_ = before ? before : kStackOverflow;" in push,
           "held_gl_error_ = before ? before : kStackUnderflow;" in pop,
           "constexpr GLenum kStackOverflow = 0x0503, kStackUnderflow = 0x0504;" in src),
          (True, True, True, True))


# The two lists an iPhone 5 gave, an SGX543 under iOS 9.0.2 (devprobe's
# fw.gles.strings.ES1 and .ES2), as the device spelled them: a space after
# every name, the last one too.
DEVICE_ES1_EXTENSIONS = (
    "GL_OES_blend_equation_separate GL_OES_blend_func_separate GL_OES_blend_subtract "
    "GL_OES_compressed_paletted_texture GL_OES_depth24 GL_OES_draw_texture GL_OES_element_index_uint "
    "GL_OES_fbo_render_mipmap GL_OES_framebuffer_object GL_OES_mapbuffer GL_OES_matrix_palette "
    "GL_OES_packed_depth_stencil GL_OES_point_size_array GL_OES_point_sprite GL_OES_read_format "
    "GL_OES_rgb8_rgba8 GL_OES_stencil_wrap GL_OES_stencil8 GL_OES_texture_mirrored_repeat "
    "GL_OES_vertex_array_object GL_EXT_blend_minmax GL_EXT_debug_label GL_EXT_debug_marker "
    "GL_EXT_discard_framebuffer GL_EXT_map_buffer_range GL_EXT_read_format_bgra "
    "GL_EXT_texture_filter_anisotropic GL_EXT_texture_lod_bias GL_EXT_texture_storage "
    "GL_APPLE_copy_texture_levels GL_APPLE_framebuffer_multisample GL_APPLE_texture_2D_limited_npot "
    "GL_APPLE_texture_format_BGRA8888 GL_APPLE_texture_max_level GL_IMG_read_format "
    "GL_IMG_texture_compression_pvrtc ")
DEVICE_ES2_EXTENSIONS = (
    "GL_OES_depth_texture GL_OES_depth24 GL_OES_element_index_uint GL_OES_fbo_render_mipmap "
    "GL_OES_mapbuffer GL_OES_packed_depth_stencil GL_OES_rgb8_rgba8 GL_OES_standard_derivatives "
    "GL_OES_texture_float GL_OES_texture_half_float GL_OES_texture_half_float_linear "
    "GL_OES_vertex_array_object GL_EXT_blend_minmax GL_EXT_color_buffer_half_float GL_EXT_debug_label "
    "GL_EXT_debug_marker GL_EXT_discard_framebuffer GL_EXT_draw_instanced GL_EXT_instanced_arrays "
    "GL_EXT_map_buffer_range GL_EXT_occlusion_query_boolean GL_EXT_pvrtc_sRGB GL_EXT_read_format_bgra "
    "GL_EXT_separate_shader_objects GL_EXT_shader_framebuffer_fetch GL_EXT_shader_texture_lod "
    "GL_EXT_shadow_samplers GL_EXT_sRGB GL_EXT_texture_filter_anisotropic GL_EXT_texture_rg "
    "GL_EXT_texture_storage GL_APPLE_clip_distance GL_APPLE_color_buffer_packed_float "
    "GL_APPLE_copy_texture_levels GL_APPLE_framebuffer_multisample GL_APPLE_rgb_422 GL_APPLE_sync "
    "GL_APPLE_texture_format_BGRA8888 GL_APPLE_texture_max_level GL_APPLE_texture_packed_float "
    "GL_IMG_read_format GL_IMG_texture_compression_pvrtc ")


def _metal_extension_lists() -> dict[str, list[str]]:
    """What metalGlEnable names (core/src/metal_gl/api.mm), read from its tables.

    The device's two lists in its order, kDeviceES1Extensions and
    kDeviceES2Extensions, less kNotAnswered: the Metal arm is not built on the
    host, so the lists it gives are worked out here from the same three
    tables, the way answeredExtensions walks them. Empty where a table is not
    there.
    """
    src = read_source("core/src/metal_gl.mm")

    def table(name: str) -> list[str]:
        at = src.find(f"constexpr const char* {name}[] = {{")
        return re.findall(r'"([^"]+)"', src[at:src.index("};", at)]) if at >= 0 else []
    device_es1, device_es2 = table("kDeviceES1Extensions"), table("kDeviceES2Extensions")
    gone = table("kNotAnswered")
    return {"device_es1": device_es1, "device_es2": device_es2, "not_answered": gone,
            "es1": [n for n in device_es1 if n not in gone], "es2": [n for n in device_es2 if n not in gone]}


# What each name the Metal arm gives promises, and where it is kept: for each,
# the GL names a guest imports for it (and the core name an OES or EXT
# spelling is answered as), and lines of the backend that answer it. The
# entry points are asked of m32run's --gl-entries, which builds the bridge's
# table of where each name enters; the lines are read, as the arm is not
# built here.
_OES_STRIP = ("call_state_buffers_textures.mm", 'sym.endsWith("OES") &&')
_ANSWERED_BY = {
    "GL_OES_blend_equation_separate": (["_glBlendEquationSeparateOES>_glBlendEquationSeparate"],
                                       [("entry_a_to_e.mm", "C().blend.eq_a = modeAlpha;"), _OES_STRIP]),
    "GL_OES_blend_func_separate": (["_glBlendFuncSeparateOES>_glBlendFuncSeparate"],
                                   [("entry_a_to_e.mm", "C().blend.dst_a = dstAlpha;"), _OES_STRIP]),
    "GL_OES_blend_subtract": (["_glBlendEquationOES>_glBlendEquation"],
                              [("record_conversions.mm",
                                "case GL_FUNC_REVERSE_SUBTRACT: return MTLBlendOperationReverseSubtract;")]),
    "GL_OES_compressed_paletted_texture": ([], [("entry_a_to_e.mm",
                                                 "if (internalformat >= 0x8B90 && internalformat <= 0x8B99) {")]),
    "GL_OES_depth24": ([], [("entry_g_to_t.mm", "internalformat == GL_DEPTH_COMPONENT24_OES ||")]),
    "GL_OES_depth_texture": ([], [("frame.mm", "id<MTLTexture> depthAsLuminance(Tex& t) {")]),
    "GL_OES_draw_texture": (["_glDrawTexfOES", "_glDrawTexivOES", "_glDrawTexxvOES"], []),
    "GL_OES_element_index_uint": ([], [("entry_d_to_g.mm", ": type == GL_UNSIGNED_INT   ? 4")]),
    "GL_OES_framebuffer_object": (["_glBindFramebufferOES>_glBindFramebuffer",
                                   "_glGenerateMipmapOES>_glGenerateMipmap"], [_OES_STRIP]),
    "GL_OES_mapbuffer": (["_glMapBufferOES", "_glUnmapBufferOES>_glUnmapBuffer",
                          "_glGetBufferPointervOES>_glGetBufferPointerv"],
                         [("es3.mm", "case 0x88BB: *params = 0x88B9; break;")]),
    "GL_OES_matrix_palette": (["_glCurrentPaletteMatrixOES", "_glLoadPaletteFromModelViewMatrixOES",
                               "_glMatrixIndexPointerOES", "_glWeightPointerOES"], []),
    "GL_OES_packed_depth_stencil": ([], [("entry_g_to_t.mm", "internalformat == GL_DEPTH24_STENCIL8_OES ||")]),
    "GL_OES_point_size_array": (["_glPointSizePointerOES"], []),
    "GL_OES_point_sprite": ([], [("call_state_buffers_textures.mm", "ff_.point_sprite_on = on;")]),
    "GL_OES_read_format": ([], [("entry_d_to_g.mm", "case 0x8B9B:    // IMPLEMENTATION_COLOR_READ_FORMAT")]),
    "GL_OES_rgb8_rgba8": ([], [("entry_u_to_z.mm", "case GL_RGBA8_OES: *format = GL_RGBA;")]),
    "GL_OES_stencil_wrap": ([], [("programs_clear_textures.mm",
                                  "case GL_INCR_WRAP: return MTLStencilOperationIncrementWrap;")]),
    "GL_OES_stencil8": ([], [("entry_g_to_t.mm", "internalformat == GL_STENCIL_INDEX8;")]),
    "GL_OES_texture_mirrored_repeat": ([], [("record_conversions.mm",
                                             "case GL_MIRRORED_REPEAT: return MTLSamplerAddressModeMirrorRepeat;")]),
    "GL_OES_vertex_array_object": (["_glGenVertexArraysOES>_glGenVertexArrays",
                                    "_glBindVertexArrayOES>_glBindVertexArray",
                                    "_glDeleteVertexArraysOES>_glDeleteVertexArrays",
                                    "_glIsVertexArrayOES>_glIsVertexArray"],
                                   [("es3.mm", "void ios32_glBindVertexArray(GLuint array) {"),
                                    ("call_fixed_function.mm", "ffSwapVertexArrays(static_cast<uint32_t>(bound));")]),
    "GL_OES_standard_derivatives": ([], [("emit.rs", 'if func == b"dFdy" && self.stage == Stage::Fragment {'),
                                         ("entry_g_to_t.mm", "case GL_FRAGMENT_SHADER_DERIVATIVE_HINT_OES:")]),
    "GL_OES_texture_float": ([], [("programs_clear_textures.mm", "half ? MTLPixelFormatRGBA16Float : "
                                   "MTLPixelFormatRGBA32Float")]),
    "GL_OES_texture_half_float": ([], [("programs_clear_textures.mm", "type == 0x8D61 /* GL_HALF_FLOAT_OES */")]),
    "GL_OES_texture_half_float_linear": ([], [("programs_clear_textures.mm", "MTLPixelFormatRGBA16Float")]),
    "GL_EXT_blend_minmax": ([], [("record_conversions.mm", "case GL_MIN_EXT: return MTLBlendOperationMin;"),
                                 ("record_conversions.mm", "case GL_MAX_EXT: return MTLBlendOperationMax;")]),
    "GL_EXT_debug_label": (["_glLabelObjectEXT", "_glGetObjectLabelEXT"],
                           [("entry_u_to_z.mm", "S().labels[key] = ")]),
    "GL_EXT_debug_marker": (["_glInsertEventMarkerEXT", "_glPushGroupMarkerEXT", "_glPopGroupMarkerEXT"], []),
    "GL_EXT_discard_framebuffer": (["_glDiscardFramebufferEXT"], []),
    # What these four do is run, on the GPU: see
    # check_the_metal_arms_fences_instances_and_queries_do_what_gl_says.
    "GL_EXT_draw_instanced": (["_glDrawArraysInstancedEXT>_glDrawArraysInstanced",
                               "_glDrawElementsInstancedEXT>_glDrawElementsInstanced"],
                              [("draw.mm", "instanceCount:instances];"), ("emit.rs", 'if n == b"gl_InstanceIDEXT" {'),
                               ("preprocess.rs", 'defines.insert(b"GL_EXT_draw_instanced".to_vec(), ')]),
    "GL_EXT_instanced_arrays": (["_glVertexAttribDivisorEXT>_glVertexAttribDivisor",
                                 "_glDrawArraysInstancedEXT>_glDrawArraysInstanced",
                                 "_glDrawElementsInstancedEXT>_glDrawElementsInstanced"],
                                [("programs_clear_textures.mm", "MTLVertexStepFunctionPerInstance;")]),
    "GL_EXT_occlusion_query_boolean": (["_glGenQueriesEXT>_glGenQueries", "_glDeleteQueriesEXT>_glDeleteQueries",
                                        "_glIsQueryEXT>_glIsQuery", "_glBeginQueryEXT>_glBeginQuery",
                                        "_glEndQueryEXT>_glEndQuery", "_glGetQueryivEXT>_glGetQueryiv",
                                        "_glGetQueryObjectuivEXT>_glGetQueryObjectuiv"],
                                       [("draw.mm", "setVisibilityResultMode:MTLVisibilityResultModeBoolean")]),
    "GL_APPLE_sync": (["_glFenceSyncAPPLE>_glFenceSync", "_glIsSyncAPPLE>_glIsSync",
                       "_glDeleteSyncAPPLE>_glDeleteSync", "_glClientWaitSyncAPPLE>_glClientWaitSync",
                       "_glWaitSyncAPPLE>_glWaitSync", "_glGetInteger64vAPPLE>_glGetInteger64v",
                       "_glGetSyncivAPPLE>_glGetSynciv"],
                      [("es3.mm", "s.syncs[name] = gpuWork().last();")]),
    "GL_EXT_map_buffer_range": (["_glMapBufferRangeEXT", "_glFlushMappedBufferRangeEXT"], []),
    "GL_EXT_read_format_bgra": ([], [("entry_g_to_t.mm", 'once("glReadPixels only reads RGBA8");')]),
    "GL_EXT_shader_framebuffer_fetch": ([], [("emit.rs", 'return Ok(cat!("_lastFragData"));'),
                                             ("entry.rs", "float4 _lastFragData [[color(0)]]")]),
    "GL_EXT_shader_texture_lod": ([], [("emit.rs", 'b"texture2DLodEXT" => b"texture2DLod",')]),
    "GL_EXT_shadow_samplers": ([], [("emit.rs", 'if func == b"shadow2DEXT" || func == b"shadow2DProjEXT" {')]),
    "GL_EXT_texture_filter_anisotropic": ([], [("programs_clear_textures.mm", "d.maxAnisotropy = ")]),
    "GL_EXT_texture_rg": ([], [("programs_clear_textures.mm",
                                "case GL_RED_EXT: l = {MTLPixelFormatR8Unorm, 1, GL_RED_EXT, true}; break;"),
                               ("programs_clear_textures.mm",
                                "case GL_RG_EXT: l = {MTLPixelFormatRG8Unorm, 2, GL_RG_EXT, true}; break;"),
                               ("entry_g_to_t.mm", "internalformat == GL_R8_EXT             ? MTLPixelFormatR8Unorm"),
                               ("programs_clear_textures.mm", "void readTargetRegion(id<MTLTexture> src,")]),
    "GL_EXT_texture_storage": (["_glTexStorage2DEXT"], [("entry_u_to_z.mm", "void ios32_glTexStorage2DEXT(")]),
    "GL_EXT_sRGB": ([], [("programs_clear_textures.mm",
                          "case GL_SRGB_ALPHA_EXT: l = {MTLPixelFormatRGBA8Unorm_sRGB, 4, GL_RGBA, true}; break;"),
                         ("programs_clear_textures.mm",
                          "case GL_SRGB_EXT: l = {MTLPixelFormatRGBA8Unorm_sRGB, 4, GL_RGBA, false}; break;"),
                         ("entry_g_to_t.mm",
                          ": internalformat == GL_SRGB8_ALPHA8_EXT ? MTLPixelFormatRGBA8Unorm_sRGB"),
                         ("entry_d_to_g.mm", "case GL_FRAMEBUFFER_ATTACHMENT_COLOR_ENCODING_EXT: {")]),
    "GL_APPLE_framebuffer_multisample": (["_glRenderbufferStorageMultisampleAPPLE",
                                          "_glResolveMultisampleFramebufferAPPLE"], []),
    "GL_APPLE_texture_2D_limited_npot": ([], [("record_conversions.mm", "MTLSamplerAddressModeClampToEdge")]),
    "GL_APPLE_texture_format_BGRA8888": ([], [("programs_clear_textures.mm",
                                               "l = {MTLPixelFormatBGRA8Unorm, 4, GL_RGBA, true};")]),
    "GL_APPLE_texture_max_level": ([], [("entry_g_to_t.mm", "t->max_level_param = param;"),
                                        ("programs_clear_textures.mm", "d.lodMaxClamp = (float)t.max_level_param;")]),
    "GL_IMG_read_format": ([], [("entry_g_to_t.mm", 'once("glReadPixels only reads RGBA8");')]),
    "GL_IMG_texture_compression_pvrtc": ([], [("entry_a_to_e.mm", "case GL_COMPRESSED_RGBA_PVRTC_2BPPV1_IMG: "
                                               "fmt = MTLPixelFormatPVRTC_RGBA_2BPP; break;")]),
}


def _gl_part(name: str) -> str:
    """A file of the Metal arm, the GLES bridge or the translator, by its name."""
    for d in ("core/src/metal_gl", "core/src/bridge/gles_bridge", "rust/crates/ios32-glsl/src"):
        p = ROOT / d / name
        if p.exists():
            return p.read_text()
    return ""


@tier("mac")
def check_the_extension_lists_are_the_devices_less_what_is_not_answered() -> None:
    """GL_EXTENSIONS is the iPhone 5's list in its order, less what the Metal arm does not answer.

    The device gave an ES 1.1 context 36 names and an ES 2.0 one 42
    (devprobe's fw.gles.strings.ES1 and .ES2). The Metal arm gave 12 and 10,
    in an order of its own, made of names it had added one at a time as an
    engine needed them -- and one the device never named,
    GL_OES_texture_npot, where an iPhone has only
    GL_APPLE_texture_2D_limited_npot. An engine reads the list to choose its
    paths and to fill its table of extension entry points, so a name it finds
    is a promise: its entry points are there and do what it says. The lists
    are now the device's two, in its order, less kNotAnswered, each name
    followed by a space; a name given has its entry points routed through the
    bridge (m32run --gl-entries) and the lines of the arm that answer it, and
    every name the device gave and this does not is in docs/graphics.md with
    its reason.
    """
    print("\nthe extension lists are the device's, less what is not answered")
    lists = _metal_extension_lists()
    check("the tables are the device's two lists, name for name and in its order",
          (lists["device_es1"], lists["device_es2"]),
          (DEVICE_ES1_EXTENSIONS.split(), DEVICE_ES2_EXTENSIONS.split()))
    gone = lists["not_answered"]
    device = set(DEVICE_ES1_EXTENSIONS.split()) | set(DEVICE_ES2_EXTENSIONS.split())
    check("...what is not answered is a name the device gave, each once",
          (sorted(n for n in gone if n not in device), len(gone) == len(set(gone))), ([], True))
    src = read_source("core/src/metal_gl.mm")
    check("GL_OES_texture_npot, which the device never named, is named nowhere",
          '"GL_OES_texture_npot' in src, False)
    def body(head: str) -> str:
        # The last of its name: metalGlEnable has a stand-in for the host
        # above the one the phone builds.
        at = src.rfind(head)
        return src[at:src.index("\n}\n", at)] if at >= 0 else ""
    make = body("static std::string answeredExtensions(")
    enable = body("bool metalGlEnable(std::string* err) {")
    check("each list is the device's walked in order, a space after every name the last one included",
          ("for (const char* name : device) {" in make, "if (!answered(name)) continue;" in make,
           "out += name;\n        out += ' ';" in make,
           "s.extensions_string = answeredExtensions(kDeviceES2Extensions, answered);" in enable,
           "s.es1_extensions_string = answeredExtensions(kDeviceES1Extensions, answered);" in enable,
           "for (const char* not_here : kNotAnswered)\n            if (!strcmp(name, not_here)) return false;"
           in enable),
          (True, True, True, True, True, True))
    fn = src[src.index("const GLubyte* ios32_glGetString(GLenum name) {"):]
    fn = fn[:fn.index("\n}\n")]
    es1 = "if (es1 && name == GL_EXTENSIONS && S().active)\n            return (const GLubyte*)S().es1_extensions_string.c_str();"
    check("...and an ES 1.1 context on Metal is given its own, before the GL arm's is made",
          0 <= fn.find(es1) < fn.index("FORWARD_IF_GL_R(glGetString(name));"), True)
    # The switches: each leaves a name out, and only where it is asked.
    check("...the switches that leave a name out are the ones written down, and the attachment's read",
          ('return names_pvrtc;' in enable, '!strcmp(name, "GL_EXT_pvrtc_sRGB"))' in enable,
           'if (!strcmp(name, "GL_EXT_discard_framebuffer")) return names_discard;' in enable,
           'if (!strcmp(name, "GL_APPLE_framebuffer_multisample")) return names_multisample;' in enable,
           'if (!strcmp(name, "GL_EXT_shader_framebuffer_fetch")) return names_fetch;' in enable,
           "s.reads_attachment = readsItsColourAttachment(s.device);" in src),
          (True, True, True, True, True, True))
    reads = src[src.index("static bool readsItsColourAttachment(id<MTLDevice> dev) {"):]
    reads = reads[:reads.index("newLibraryWithSource:")]
    check("...which a phone's own GPU is not compiled for: an iPad's launch waited up to 0.4 s for the table's answer",
          reads.index("if (![dev supportsFamily:MTLGPUFamilyApple1]) return false;")
          < reads.find("#if TARGET_OS_IOS && !TARGET_OS_SIMULATOR && !TARGET_OS_MACCATALYST\n    return true;\n#endif"), True)

    # What every name given promises: its entry points routed, and the lines
    # that answer it there.
    given = sorted(set(lists["es1"]) | set(lists["es2"]))
    check("every name given has what it promises written down here",
          [n for n in given if n not in _ANSWERED_BY], [])
    missing = []
    for name in given:
        for part, line in _ANSWERED_BY.get(name, ([], []))[1]:
            if line not in _gl_part(part):
                missing.append(f"{name}: {part}: {line[:50]}")
    check("...and each line that answers one is there", missing, [])
    entries = [e for n in given for e in _ANSWERED_BY.get(n, ([], []))[0]]
    if not M32RUN.exists():
        check("m32run is built", False, True)
    else:
        asked = sorted({e.split(">")[-1] for e in entries} | {e.split(">")[0] for e in entries})
        r = subprocess.run([str(M32RUN), "--gl-entries", *asked], capture_output=True, text=True, timeout=60)
        enters = dict(line.split(" ", 1) for line in r.stdout.splitlines() if " " in line)
        unrouted = []
        for e in entries:
            spelled, _, core = e.partition(">")
            # An OES spelling the table does not hold enters at the top, where
            # the suffix is taken off and the core name answered.
            ok = enters.get(core or spelled, "0") != "0" and (not core or spelled.endswith("OES")
                                                                 or enters.get(spelled) != "0")
            if not ok:
                unrouted.append(f"{spelled}: {enters.get(spelled)} {core}: {enters.get(core)}")
        check(f"...and each of the {len(entries)} entry points they name enters the bridge at an arm",
              (r.returncode, unrouted), (0, []))

    # And every name left out is said, with its reason, where the lists are
    # described.
    doc = " ".join((ROOT / "docs/graphics.md").read_text().split())
    table = doc[doc.find("### The extension lists"):]
    check("docs/graphics.md says of every name the device gave whether it is given, and why not",
          [n for n in sorted(device) if f"`{n}`" not in table], [])
    check("...and the ones left out are the ones it says are left out",
          sorted(n for n in gone if f"`{n}` | no" not in table), [])


@tier("mac")
def check_the_shader_extensions_the_device_linked_compile() -> None:
    """The four fragment shaders an iPhone 5 linked for the GLSL extensions its list names translate and compile.

    devprobe's fw.gles.shader.derivatives, textureLod, shadowSamplers and
    framebufferFetch, each against its vertex shader. The device linked all
    four; here the fourth was refused at the link ("linked 0") because
    gl_LastFragData went through as a name nobody declared. Each goes through
    glslc, which is the translator the app links, and the MSL through Apple's
    compiler. The crate's own tests hold the translations
    (the_four_extensions_the_device_linked_translate,
    the_last_fragment_data_is_the_attachments_colour,
    dfdy_takes_its_sign_from_the_target).
    """
    print("\nthe shader extensions the device linked compile")
    if not GLSLC.exists():
        check("glslc is built", False, True)
        return
    vs = "attribute vec4 p;\nattribute vec2 t;\nvarying vec2 v;\nvoid main() { v = t; gl_Position = p; }\n"
    shaders = {
        "derivatives": "#extension GL_OES_standard_derivatives : enable\nprecision mediump float;\n"
                       "varying vec2 v;\nvoid main() { gl_FragColor = vec4(dFdx(v), fwidth(v.x), 1.0); }\n",
        "textureLod": "#extension GL_EXT_shader_texture_lod : enable\nprecision mediump float;\n"
                      "uniform sampler2D s;\nvarying vec2 v;\n"
                      "void main() { gl_FragColor = texture2DLodEXT(s, v, 0.0); }\n",
        "shadowSamplers": "#extension GL_EXT_shadow_samplers : enable\nprecision mediump float;\n"
                          "uniform sampler2DShadow s;\nvarying vec2 v;\n"
                          "void main() { gl_FragColor = vec4(shadow2DEXT(s, vec3(v, 0.5))); }\n",
        "framebufferFetch": "#extension GL_EXT_shader_framebuffer_fetch : require\nprecision mediump float;\n"
                            "void main() { gl_FragColor = gl_LastFragData[0] * 0.5; }\n",
        "dFdy": "#extension GL_OES_standard_derivatives : enable\nprecision mediump float;\nvarying vec2 v;\n"
                "float f(float x) { return dFdy(x); }\nvoid main() { gl_FragColor = vec4(dFdy(v), f(v.x), 1.0); }\n",
    }
    got = {}
    with tempfile.TemporaryDirectory() as d:
        (Path(d) / "vs.glsl").write_text(vs)
        for name, fs in shaders.items():
            (Path(d) / "fs.glsl").write_text(fs)
            t = subprocess.run([str(GLSLC), str(Path(d) / "vs.glsl"), str(Path(d) / "fs.glsl")],
                               capture_output=True, text=True, timeout=60)
            if t.returncode != 0:
                got[name] = "refused: " + t.stderr.strip()[-80:]
                continue
            m = subprocess.run(["xcrun", "-sdk", "iphonesimulator", "metal", "-x", "metal", "-c", "-",
                                "-o", os.devnull], input=t.stdout, capture_output=True, text=True, timeout=120)
            got[name] = "compiled" if m.returncode == 0 else "metal: " + m.stderr.strip()[-120:]
            if name == "framebufferFetch":
                got["framebufferFetch reads color(0)"] = "float4 _lastFragData [[color(0)]]" in t.stdout
    check("each translates and Metal compiles it",
          got, {**{n: "compiled" for n in shaders}, "framebufferFetch reads color(0)": True})


METAL_GL_CHECK = ROOT / "build/metal_gl_check"

# What build/metal_gl_check says of each family, under either of its names. A
# number is hexadecimal; the last of a line is often what glGetError gave.
_METAL_GL_SAYS = {
    "sync": ("APPLE", {
        # 9116 is GL_SYNC_FENCE, 9117 GL_SYNC_GPU_COMMANDS_COMPLETE, 9118 and
        # 9119 unsignalled and signalled.
        "a fence is a name the guest can read": "1",
        "glIsSync of it, of another address and of zero": "1 0 0",
        "its type, condition, status and flags": "9116 9117 9118 0",
        "a length and a value": "1 9116",
        "with no room for a value": "0 9116",
        # 911a is already signalled, 911b the time ran out, 911c satisfied and
        # 911d failed.
        "three looks 300 ms apart, unflushed": "eee",
        "a look that flushes": "911b",
        "looked at until it is signalled": "911a 9119",
        "a wait for one that is": "911a",
        "a wait of a millisecond": "911b, soon",
        "a wait of four seconds": "911c, before then",
        "a wait nobody flushed for": "911c",
        "a wait whose fence was deleted under it": "911c",
        "another thread's calls beside a wait": "answered, glIsSync 0",
        "glWaitSync": "0",
        "glWaitSync of a flag, of a time, of no fence": "501 501 501",
        "glFenceSync of another condition, of a flag": "500 501, 0",
        "glClientWaitSync of another flag": "911d 501",
        "glClientWaitSync of no fence": "911d 501",
        "glGetSynciv of another name, of a size below zero, of no fence": "500 501 501",
        "glDeleteSync of zero, of a fence, of it again": "0 0 501",
        # The 77 and the 2 are what was in the word after the last written.
        "the viewport": "-3 2 40 50, 77",
        "the longest the GPU waits": "0, 2",
        "errors left": "0",
    }),
    "instancing": ("EXT", {
        # Eight columns of a pixel, by the colour of the instance over each.
        "a place each and a colour for two": "rbrbgwgw 0",
        "three of them": "r.r.g... 0",
        "none of them": "........ 0",
        "indexed": "rbrbgwgw 0",
        "indexed from a buffer": "rbr.g.g. 0",
        "fans": "rbrbgwgw 0",
        "places from a buffer": "....ggrr 0",
        "a plain draw": "r....... 0",
        "a plain draw with the divisors taken back": "...g.... 0",
        "divisors by vertex array object": "0 5 9",
        "placed by gl_InstanceIDEXT": "rrrggg.. 0",
        "which is zero in a plain draw": "r....... 0",
        "refused": "501 500 501 501 500 501",
        "and nothing drawn by them": "........ 0",
    }),
    "matrices": ("EXT", {
        # Locations, then the name, size and type of each active attribute: 8b50
        # and 8b52 are vec2 and vec4, 8b5a to 8b5c the matrices.
        "mat2, located": "0 1 3 0",
        "mat2, active": "p:1:8b50 m:1:8b5a c:1:8b52 0",
        "mat2, from arrays": "..r..... 0",
        "mat2, from constants": ".....r.. 0",
        "mat2, the last column a constant": ".....r.. 0",
        "mat2, one an instance": "rbrbgwgw 0",
        "mat2, one an instance, indexed": "r.r.g.g. 0",
        "mat2, the last column's divisor its own": "g.b.w... 0",
        "mat3, located": "0 1 4 0",
        "mat3, active": "p:1:8b50 m:1:8b5b c:1:8b52 0",
        "mat3, from arrays": "..r..... 0",
        "mat3, from constants": ".....r.. 0",
        "mat3, the last column a constant": ".....r.. 0",
        "mat3, one an instance": "rbrbgwgw 0",
        "mat3, one an instance, indexed": "r.r.g.g. 0",
        "mat3, the last column's divisor its own": "g.b.w... 0",
        "mat4, located": "0 1 5 0",
        "mat4, active": "p:1:8b50 m:1:8b5c c:1:8b52 0",
        "mat4, from arrays": "..r..... 0",
        "mat4, from constants": ".....r.. 0",
        "mat4, the last column a constant": ".....r.. 0",
        "mat4, one an instance": "rbrbgwgw 0",
        "mat4, one an instance, indexed": "r.r.g.g. 0",
        "mat4, the last column's divisor its own": "g.b.w... 0",
        "around a matrix bound to 1": "0 1 5 0",
        "a matrix bound to the last four": "1 12 0 0",
        "drawn from there": "...g.... 0",
        "room left for a matrix": "5 0 4 8 12 0",
        "drawn by three matrices": "......r. 0",
        "all sixteen": "0 4 8 12 -1 -1, 4 0",
        "drawn from all sixteen": "......r. 0",
        "a matrix and a vector at one location": "-1 0 2 5 0",
        "read as the matrix": "......b. 0",
        "read as the vector": "..b..... 0",
        "a matrix bound to 13": "refused, with a log 0",
        "a mat3 bound to 13": "linked 0",
        "a matrix bound where nothing reads it and another has to go": "linked 0",
        "sixteen vectors and seventeen": "linked, refused, with a log 0",
        "four matrices and five": "linked, refused, with a log 0",
        "eight of two columns and nine": "linked, refused, with a log 0",
        "sixteen as a location": "501 501 501 501 501 501, m still at 1 0",
    }),
    "queries": ("EXT", {
        "glIsQuery before it was begun and after, and of zero": "0 1 0",
        "the current query, the other target's, and after": "1 0 0",
        "something seen": "1",
        "and both draws there": "rrrrgggg",
        "everything hidden, by a query used again": "0",
        "nothing drawn": "0",
        "something seen before it was begun": "0",
        "a clear of a part, which is no draw": "0",
        "something seen after such a clear": "1",
        "in the first of two passes, the second, neither": "1 1 0",
        "asked until it is there": "1 1",
        "the conservative target": "1",
        "wrong of five thousand": "0",
        "a result waited for": "1",
        "another thread's call beside it": "answered",
        "glBeginQuery of another target, of zero, of no name, of the other target's": "500 502 502 502",
        "ended with none, begun with one, ended by the other target, asked while it runs": "502 502 502 502",
        "glGetQueryObjectuiv of another name, of no query, glGetQueryiv of another name": "500 502 500",
        "deleted while it runs": "0 0",
    }),
}


def _metal_gl_check_is_fresh() -> bool:
    sources = [ROOT / "tools/metal_gl_check.mm", ROOT / "core/src/metal_gl.mm", ROOT / "core/src/bridge/gles_bridge.mm",
               ROOT / "tools/devprobe/cases/fw_gles_uniforms.h",
               *(p for d in ("tools/metal_gl_host", "core/src/metal_gl", "core/src/bridge/gles_bridge")
                 for p in (ROOT / d).rglob("*") if p.is_file())]
    fresh = METAL_GL_CHECK.exists() and all(METAL_GL_CHECK.stat().st_mtime >= p.stat().st_mtime for p in sources)
    check("build/metal_gl_check is there and no older than what it is built from", fresh, True)
    return fresh


def _metal_gl_says(*families: str) -> None:
    """Holds what build/metal_gl_check says of each family to _METAL_GL_SAYS."""
    if not _metal_gl_check_is_fresh():
        return
    for family in families:
        suffix, says = _METAL_GL_SAYS[family]
        _hold_metal_gl_to(family, {f"{before}{name}": said for before in ("", f"{suffix} ")
                                   for name, said in says.items()}, "under either name")


def _metal_gl_run(family: str, env: dict[str, str] | None = None) -> subprocess.CompletedProcess[str]:
    """A run of the program for one family.

    One in which the GPU gave up on a command buffer says nothing about the
    renderer: the queries that buffer was to answer saw nothing, and a pixel it
    was to draw is still the one before it. Such a run is made again, twice at
    the most.
    """
    for _ in range(3):
        r = subprocess.run([str(METAL_GL_CHECK), family], capture_output=True, text=True, timeout=300, env=env)
        given_up = [line for line in r.stderr.splitlines() if "the GPU gave up on a command buffer" in line]
        if not given_up:
            break
        print(f"  not the renderer's to answer for: {given_up[0]}")
    return r


def _hold_metal_gl_to(family: str, want: dict[str, str], how: str) -> None:
    """Holds what the program says of one family to `want`."""
    r = _metal_gl_run(family)
    if r.returncode == 2:
        print(f"  skipped: {r.stdout.strip()}")
        return
    got = dict(line.split(": ", 1) for line in r.stdout.splitlines() if ": " in line)
    said = (r.returncode, {k: v for k, v in got.items() if want.get(k) != v}, [k for k in want if k not in got])
    check(f"{family}: {len(want)} answers, {how}", said, (0, {}, []))


_GIVEN_UP_DRIVER = r"""// Written by tests/checks/graphics.py,
// check_a_command_buffer_the_gpu_gave_up_on_is_said: beganWork, cut from
// core/src/metal_gl/state_census.mm, given command buffers that end as they are told.
#import <Metal/Metal.h>
#include <atomic>
#include <cstdio>
#include <memory>
#include "ios32/gpu_work.h"
using ios32::GpuWork;

static void said(NSString* format, ...) {
    va_list args;
    va_start(args, format);
    NSString* const line = [[[NSString alloc] initWithFormat:format arguments:args] autorelease];
    va_end(args);
    printf("said: %s\n", line.UTF8String);
}
#define NSLog said

static GpuWork& gpuWork() {
    static GpuWork work;
    return work;
}

@interface Ended : NSObject {
    MTLCommandBufferHandler handler_;
}
@property(nonatomic) MTLCommandBufferStatus status;
@property(nonatomic, retain) NSError* error;
@end
@implementation Ended
- (void)addCompletedHandler:(MTLCommandBufferHandler)handler { handler_ = [handler copy]; }
- (void)end {
    handler_((id<MTLCommandBuffer>)self);
    [handler_ release];
    handler_ = nil;
}
@end

//@@CUT@@
int main() {
    @autoreleasepool {
        int unfinished = 0;
        const auto end = [&](MTLCommandBufferStatus status) {
            Ended* const one = [[Ended new] autorelease];
            one.status = status;
            if (status == MTLCommandBufferStatusError)
                one.error = [NSError errorWithDomain:@"Domain" code:2
                                            userInfo:@{NSLocalizedDescriptionKey: @"too long"}];
            const uint64_t number = beganWork((id<MTLCommandBuffer>)one);
            unfinished += gpuWork().done(number);
            [one end];
            unfinished += !gpuWork().done(number);
        };
        for (int i = 0; i < 3; ++i) end(MTLCommandBufferStatusCompleted);
        printf("completed: 3\n");
        for (int i = 0; i < 5; ++i) end(MTLCommandBufferStatusError);
        printf("not finished as it ended: %d\n", unfinished);
    }
    return 0;
}
"""


@tier("mac")
def check_a_command_buffer_the_gpu_gave_up_on_is_said() -> None:
    """The log says when the GPU gave up on what it was handed, and a fence waiting for that is let go all the same.

    A query answered that nothing was seen, once, on a virtual machine's GPU, and
    nothing said whether the renderer or the GPU had lost it.
    """
    print("\na command buffer the GPU gave up on")
    src = read_source("core/src/metal_gl/state_census.mm")
    cut = src[src.index("std::atomic<uint64_t> g_buffers_given_up{0};"):]
    cut = cut[:cut.index("\n}\n", cut.index("uint64_t beganWork(")) + 3]
    with tempfile.TemporaryDirectory() as tmp:
        source, exe = Path(tmp) / "given_up.mm", Path(tmp) / "given_up"
        source.write_text(_GIVEN_UP_DRIVER.replace("//@@CUT@@", cut))
        built = subprocess.run(["xcrun", "clang++", "-std=c++17", "-fno-objc-arc", f"-I{ROOT / 'core/include'}",
                                "-framework", "Foundation", "-framework", "Metal", "-o", str(exe), str(source)],
                               capture_output=True, text=True)
        check("the renderer's part builds by itself", built.stderr[-600:] if built.returncode else "", "")
        if built.returncode:
            return
        lines = subprocess.run([str(exe)], capture_output=True, text=True, timeout=60).stdout.splitlines()
    check("one that was run is not mentioned, and one the GPU gave up on is, with the reason, as their number doubles",
          lines[:-1], ["completed: 3"] + [f"said: ios32: the GPU gave up on a command buffer ({n} so far): Domain 2, too long"
                                         for n in (1, 2, 4)])
    check("each counts as finished once it has ended, and not before", lines[-1:], ["not finished as it ended: 0"])


@tier("mac")
def check_the_metal_arms_fences_instances_and_queries_do_what_gl_says() -> None:
    """GL_APPLE_sync, the two instancing extensions and the boolean occlusion queries, run on the GPU as a guest calls them.

    A guest that calls glFenceSyncAPPLE from its drawing thread without looking
    for the extension's name died there: the APPLE and EXT spellings were
    answered as core names, and nobody answered the core names. They are symbols
    of the framework, and a program that links them finds them on any device.

    tools/metal_gl_check.mm is the renderer and the bridge's GL half compiled as
    the app compiles them, called by name with a guest's registers, stack and
    memory. A fence is signalled when what was drawn before it has run: looked
    at, it stays unsignalled for as long as nobody hands the frame over; a wait
    ends at its time or at the fence's; and while one thread waits another's
    calls are answered, and may delete the fence it waits for. An array with a
    divisor steps by the instance, in either draw, from either kind of memory
    and in a primitive Metal has not got, and gl_InstanceIDEXT counts them. And
    a query says whether anything of what was drawn while it was active was
    seen: not what was drawn before it in the same pass, not a clear, in
    whichever of several passes it was. Each under ES 3.0's names and the
    extension's, with the errors GL has for each.
    """
    print("\nfences, instances and occlusion queries do what GL says, on the GPU")
    _metal_gl_says("sync", "instancing", "queries")


@tier("mac")
def check_texture_storage_answers_as_a_device_does() -> None:
    """glTexStorage2DEXT takes, refuses and draws what an iPhone 5 did.

    An engine that finds GL_EXT_texture_storage in the list allocates every
    texture with it, its PVRTC ones too, and fills those with
    glCompressedTexSubImage2D. The compressed formats were refused, and a game
    drew its menu and its fighters black. A cube map is given all six faces at
    once, and what has storage takes no new images. The steps are those of
    tools/devprobe/cases/fw_gles_storage.m, and the phone's answers are in
    tests/data/device_texture_storage_iphone5_ios9.txt. Two differ: the sRGB
    PVRTC formats are GL_EXT_pvrtc_sRGB's, which Purple Emulator does not name.
    """
    print("\ntexture storage answers as a device's does, on the GPU")
    said = (ROOT / "tests/data/device_texture_storage_iphone5_ios9.txt").read_text().splitlines()
    want = dict(line.split(": ", 1) for line in said if not line.startswith("#"))
    # A driver of this phone's refuses PVRTC that is not square; those before
    # it did not, and the tool draws square ones alone.
    want = {k: v for k, v in want.items() if not k.startswith(("drawn 32x16", "drawn 8x32", "formats pvrtc4.srgb"))}
    want |= {f"formats pvrtc4.{f}{more}": e for f in ("srgb", "srgba") for more, e in (("", "500"), (".immutable=0", "0"))}
    want["glTexStorage2D rgba8.12x20.5levels"] = "0"
    if _metal_gl_check_is_fresh():
        _hold_metal_gl_to("storage", want, "as an iPhone 5 gave them")


def _uniform_line_whatever_the_order(line: str):
    """A line of fw_gles_uniforms' without the order the driver chose, or the line where it is of another kind.

    A program's uniforms as a set, and each name asked for as how far its
    location is from its uniform's own.
    """
    m = re.match(r"(\d+), longest (\d+): (.*?); asked ?(.*)$", line)
    if not m:
        return line
    base: dict[str, int] = {}
    shown = []
    for u in filter(None, m[3].split(", ")):
        name, rest, at = re.match(r"(.*?)( x\d+ \w+) @(-?\d+)$", u).groups()
        shown.append(name + rest)
        base[name.removesuffix("[0]")] = base[name] = int(at)
    asked = {}
    for a in filter(None, m[4].split(", ")):
        name, at = a.rsplit(" @", 1)
        of = name if name in base else re.sub(r"\[\d+\]$", "", name)
        asked[name] = int(at) - base[of]
    return m[1], m[2], sorted(shown), asked


@tier("mac")
def check_uniforms_are_listed_and_set_as_a_device_does() -> None:
    """glGetActiveUniform, glGetUniformLocation, the glUniform calls and glGetUniform answer as an iPhone 5 did.

    An engine that finds its lights by the names of the active uniforms asks
    for `light[0].direction` and `light[1].direction`. An array of structs was
    listed as arrays of its members, `light.direction[0]` of two elements; the
    game found none of its lights, kept no parameter for them and died of the
    first it set. Several forms the language has were refused at the link: a
    struct or an array inside an array of structs, a struct or an array read
    whole, an array of bvec2, a sampler array indexed by a loop's counter. And
    a glUniform call of the wrong type wrote the uniform's bytes, where GL
    refuses it and leaves the uniform as it was.

    The cases are tools/devprobe/cases/fw_gles_uniforms.h, which a device runs
    as devprobe and this machine's GPU as build/metal_gl_check; the phone's
    answers are in tests/data/device_uniforms_iphone5_ios9.txt.
    """
    print("\nuniforms are listed and set as a device's are, on the GPU")
    if not _metal_gl_check_is_fresh():
        return
    env = {k: v for k, v in os.environ.items() if k != "IOS32_FIRST_UNIFORM_OF_MANY"}
    r, plain = (_metal_gl_run("uniforms", e) for e in ({**env, "IOS32_FIRST_UNIFORM_OF_MANY": "0"}, env))
    if r.returncode == 2:
        print(f"  skipped: {r.stdout.strip()}")
        return
    said = (ROOT / "tests/data/device_uniforms_iphone5_ios9.txt").read_text().splitlines()
    want, got = ({k: _uniform_line_whatever_the_order(v) for k, v in
                  (line.split(": ", 1) for line in lines if ": " in line and not line.startswith("#"))}
                 for lines in (said, r.stdout.splitlines()))
    check("78 answers, as the phone gave them but for the order of the uniforms",
          (r.returncode, len(want), {k: got.get(k) for k in want if got.get(k) != want[k]}, sorted(set(got) - set(want))),
          (0, 78, {}, []))
    # Several for a uniform that is one: an error there and here, and the phone
    # set none of them. A game that gives sixteen for its one matrix stayed black.
    before, after = (dict(line.split(": ", 1) for line in x.stdout.splitlines() if ": " in line) for x in (r, plain))
    check("...except that of several for a uniform that is no array the first is set, with the error",
          (plain.returncode, [k for k in after if after[k] != before.get(k)], after.get("many-for-one", "")),
          (0, ["many-for-one"], "vec4 x2 502: 17 18; vec4 x16 502: 17 18; mat4 x2 502: 17 18; mat4 x16 502: 17 18; "
                                "float x2 502: 17 -9; float x16 502: 17 -9; int x2 502: 20 -9; int x16 502: 20 -9"))
    # The order is the shader's own here: a member's elements one after
    # another, where the struct is.
    ours = dict(line.split(": ", 1) for line in r.stdout.splitlines() if ": " in line)
    names = re.findall(r"([\w.\[\]]+) x\d+ \w+ @(\d+)", ours.get("structs", "").split("; asked")[0])
    lights = [n for n, _ in names if n.startswith("light[")]
    check("...where they stand as declared, a struct's members together and each at the location after the last",
          (lights, [int(at) for _, at in names] == list(range(len(names)))),
          (["light[0].dir", "light[0].amb", "light[0].k", "light[1].dir", "light[1].amb", "light[1].k"], True))


def _gl_names(line: str) -> dict[str, str]:
    """A names line of fw_gles_state's: each name glGet answered, and what it said of it."""
    return {re.match(r"\w+", said)[0]: said for said in line.split()}


@tier("mac")
def check_gl_state_is_taken_and_told_as_a_device_does() -> None:
    """The calls that set GL's state take what an iPhone 5 took, the glGets tell it, and ES 1.1's environments draw it.

    A game passed glBlendFunc two words of a record it had never filled. On a
    device that is GL_INVALID_ENUM and the blend stays as it was; here the
    words were kept, a factor that is none was drawn as one, and the picture
    whitened out. Few of the setters refused anything. glGet said nought, with
    no error, of a name it did not know, one value where there are four, and
    nothing of a colour or a depth asked for as an integer, so a library that
    saves the state it disturbs put back what never was. And GL_BLEND and the
    combiner's two dot products were drawn as a plain product. A game maps the
    buffer of its particles while it has none and nothing is in it: a null, and
    no error, there; the error raised here was taken for the next texture's,
    and the page it was making was left half made. Games that draw with GL_FLAT
    had each face shaded from corner to corner, where a phone gives it the
    colour of its last vertex.

    The cases are tools/devprobe/cases/fw_gles_state.h, which a device runs as
    devprobe and this machine's GPU as build/metal_gl_check, through the
    bridge; the phone's answers are in
    tests/data/device_gles_state_iphone5_ios9.txt.
    """
    print("\nGL's state is taken, told and drawn as a device's is, on the GPU")
    if not _metal_gl_check_is_fresh():
        return
    r = _metal_gl_run("state")
    if r.returncode == 2:
        print(f"  skipped: {r.stdout.strip()}")
        return
    said = (ROOT / "tests/data/device_gles_state_iphone5_ios9.txt").read_text().splitlines()
    want, got = (dict(line.split(": ", 1) for line in lines if ": " in line and not line.startswith("#"))
                 for lines in (said, r.stdout.splitlines()))
    kinds = Counter(k.split(".")[0] for k in want)
    check("every case has its answer", (r.returncode, dict(kinds), sorted(set(want) ^ set(got))),
          (0, {"enum": 72, "kept": 103, "names": 6, "environment": 65, "buffers": 32, "flat": 43}, []))
    for kind, what in (("enum", "each call takes the values the phone took and refuses the rest with its error"),
                       ("kept", "each state set is told as the phone told it, as floats, integers and booleans"),
                       ("buffers", "a buffer is mapped, filled and unmapped as on the phone, one with nothing in it too")):
        check(what, {k: (got.get(k), want[k]) for k in want if k.startswith(kind) and got.get(k) != want[k]}, {})

    def far(k: str) -> int:
        a, b = ([int(n) for n in x.get(k, "").split(",")[0].split()] for x in (got, want))
        return max((abs(x - y) for x, y in zip(a, b)), default=255) if len(a) == len(b) else 255
    check("each texture environment makes the phone's pixel of a texture of each format, to two in 255",
          {k: (got.get(k), want[k]) for k in want if k.startswith("environment") and far(k) > 2}, {})

    def alike(a: str, b: str) -> bool:
        """Whether two lines of `flat` say the same vertices, and mixed colours to two in 255."""
        x, y = (re.split(r"(\([^)]*\))", s) for s in (a, b))
        return len(x) == len(y) and all(
            p == q if i % 2 == 0 else all(abs(int(m) - int(n)) <= 2 for m, n in zip(p[1:-1].split(), q[1:-1].split()))
            for i, (p, q) in enumerate(zip(x, y)))
    check("with GL_FLAT a primitive of each kind is its last vertex's colour, lit or not, where GL_SMOOTH draws it",
          {k: (got.get(k), want[k]) for k in want if k.startswith("flat") and not alike(got.get(k, ""), want[k])},
          {})
    # Every name, and what stands apart by intent: a line is a pixel wide, two
    # texture units and nine matrices are drawn, a framebuffer has one sample,
    # nothing waits at a glWaitSync, and there are no clip distances. A matrix
    # of the blended vertex's own names is not told, nor is the bits' form of
    # one as floats; objects are numbered here in a row.
    apart = {"ES1": {"b22", "846e", "84e2", "86a4", "8840", "8842", "8844", "8d57", "8ca6", "8ca7", "8caa",
                     "1700", "850a", "86a8", "8722", "8723", "898d", "898e", "898f"},
             "ES2": {"846e", "8d57", "8ca6", "8ca7", "8caa", "9111", "d32"}}
    for k in (k for k in want if k.startswith("names")):
        a, b = _gl_names(got.get(k, "")), _gl_names(want[k])
        check(f"{k.removeprefix('names.')} answers the {len(b)} names the phone's did, as before anything is set",
              {n: (a.get(n), b.get(n)) for n in set(a) | set(b)
               if a.get(n) != b.get(n) and n not in apart[k.split(".")[1]]}, {})


@tier("mac")
def check_what_the_bridge_asks_gl_for_itself_leaves_no_error() -> None:
    """A context that knows fewer names raises nothing for the bridge's own questions.

    ES 1.1 has no name for the program in use. The bridge asked for it to put
    it back after a glDrawTexfOES, and to say it in the trace of a glDrawArrays,
    and once a name an API does not know was refused each of those left
    GL_INVALID_ENUM for the guest's next glGetError -- a game that reads its
    errors after a draw takes that for its own. The first draws of every run
    are traced, so every ES 1.1 game had them.
    """
    print("\nwhat the bridge asks GL for itself leaves the guest no error, on the GPU")
    if _metal_gl_check_is_fresh():
        _hold_metal_gl_to("quiet", {"quiet": "drew rr.., rr.r, no error"},
                          "the calls traced and a texture drawn between two of them")


@tier("mac")
def check_a_mapping_goes_on_where_new_contents_are_refused() -> None:
    """What is written through a mapping reaches the buffer, though the buffer was offered new contents meanwhile.

    An iPhone 5 refuses them, GL_INVALID_OPERATION, and the buffer stays mapped. They were taken here, and the block the
    guest still writes into was given back to its heap.
    """
    print("\na mapping goes on where new contents are refused")
    if _metal_gl_check_is_fresh():
        _hold_metal_gl_to("mapping", {"mapping": "offered 502, unmap 1 0, holds 33333333"}, "what the buffer holds then")


@tier("mac")
def check_a_picture_without_alpha_hides_what_is_behind_it() -> None:
    """A guest that asked for an RGB565 picture has one nothing is seen through, whatever its view says.

    The picture drawn into here has an alpha whatever the guest asked for, and
    a layer that is not opaque is laid over the window by it. A racing game asks
    for RGB565 for a view its nib says is not opaque, and draws its menu with
    whatever alpha its fades leave: the white window came through the whole of
    the background. An iPhone 5 on iOS 9.0.2 shows such a picture as it is drawn, and
    adds one of RGBA8 whose alpha is nought to what is behind it (fw.gles.ground).
    """
    print("\na picture without alpha hides what is behind it")
    if _metal_gl_check_is_fresh():
        _hold_metal_gl_to("ground", {
            "none": "hides", "none, not opaque": "shows",
            "EAGLColorFormatRGBA8": "hides", "EAGLColorFormatRGBA8, not opaque": "shows",
            "EAGLColorFormat565": "hides", "EAGLColorFormat565, not opaque": "hides"},
            "as an iPhone 5 has them")
    eagl = read_source("core/src/metal_gl.mm")
    asks = eagl[eagl.index("static bool asksForNoAlpha(CAMetalLayer* layer) {"):]
    check("...and a GLKView's own RGB565 is the same",
          "return ((GLKView*)view).drawableColorFormat == GLKViewDrawableColorFormatRGB565;" in asks[:asks.index("\n}\n")], True)


@tier("mac")
def check_a_textures_levels_come_in_any_order() -> None:
    """A level above zero that comes before level zero is the texture's when level zero has come.

    GL asks only that a chain be whole when it is sampled. A Metal texture is
    made by the size and the format of its level zero, so a level that came
    first was refused, GL_OUT_OF_MEMORY, and forgotten: a game that gives each
    picture smallest first had all of them drawn from level zero at every size.
    Each level here is a colour of its own, drawn over one pixel, two and four,
    and in the middle of a frame a chain is given anew between two draws, each
    of which samples what was there when it was asked for.
    """
    print("\na texture's levels come in any order, on the GPU")
    if _metal_gl_check_is_fresh():
        _hold_metal_gl_to("levels", {
            "smallest first": "b... gg.. rrrr", "of another size": "g... rr.. bbbb",
            "in the middle of a frame": "ggbb, then r... bb.. gggg",
            "compressed": "r... rr.. bbbb", "compressed, not square": "g... rr.. bbbb"},
            "the level each size samples")


@tier("mac")
def check_a_matrix_attribute_is_a_location_a_column_on_the_gpu() -> None:
    """A mat2, mat3 or mat4 attribute is that many locations in a row, each with an array, a constant and a divisor.

    A shader that declared one did not draw at all, whether or not it read it:
    Metal has no matrix at a location, and the program was refused at its link
    with the Metal compiler's words. A guest that draws its instances with a
    matrix each has one in every such shader. Run as a guest runs it, by
    tools/metal_gl_check.mm: the locations glGetAttribLocation gives and the
    types glGetActiveAttrib does; a column out of an array, out of a buffer, by
    glVertexAttrib4f and by the instance, each with its own; what is not bound
    placed around what is, in whatever room is long enough; two names the guest
    bound to one location; and what does not fit the sixteen refused at the
    link, but only for what the shader reads.
    """
    print("\na matrix attribute is a location a column, on the GPU")
    _metal_gl_says("matrices")


@tier("mac")
def check_metal_takes_every_shape_an_attribute_comes_in() -> None:
    """The edge pairs whose attributes Metal's [[attribute(n)]] cannot say as they are, compiled by Metal.

    A matrix ("not valid for attribute 'attribute'"), read or not, and two names
    bound to one location ("index '0' is used more than once") were translated
    member for member, and the record kept what came of it. What a table of
    answers cannot say is whether Metal takes them.
    """
    print("\nMetal takes every shape an attribute comes in")
    if not GLSLC.exists():
        check("glslc is built", False, True)
        return
    metal = ["xcrun", "-sdk", "iphonesimulator", "metal", "-x", "metal", "-c", "-", "-o", "/dev/null"]
    if subprocess.run(metal, input="kernel void nothing() {}\n", capture_output=True, text=True).returncode != 0:
        print("  note: the Metal compiler is not available here; not compiled")
        return
    names = ("002-bound-collision", "003-attribute-unread", "158-matrix-attributes", "159-two-names-at-one-location",
             "160-a-matrix-in-the-room-left", "161-attributes-nothing-reads-make-room")
    got = {}
    with tempfile.TemporaryDirectory() as tmp:
        vs, fs = Path(tmp) / "vs.glsl", Path(tmp) / "fs.glsl"
        for name in names:
            vertex, fragment, bound = _read_glsl_pair((SHADERS / "edge" / f"{name}.glslpair").read_bytes())
            vs.write_bytes(vertex)
            fs.write_bytes(fragment)
            r = subprocess.run([str(GLSLC), str(vs), str(fs), *(f"{n.decode()}={at}" for n, at in bound.items())],
                               capture_output=True, text=True)
            m = subprocess.run(metal, input=r.stdout, capture_output=True, text=True)
            got[name] = (r.returncode, m.returncode, re.findall(r"error: ([^\n]+)", m.stderr))
    check("each translates and Metal compiles it", got, {name: (0, 0, []) for name in names})


@tier("mac")
def check_every_gl_function_of_the_sdk_is_answered() -> None:
    """Every function of the SDK's ES 2.0 and ES 3.0 headers enters the bridge at an arm, and every alias at one that is there.

    Twelve of ES 3.0's were in no arm, and nineteen names of the APPLE and EXT
    extensions were sent on to core names of which those were most: the entry
    table held the alias, so nothing said it was missing until a guest called
    one. The names are read from the SDK's own headers and from the bridge's
    table of aliases, and asked of m32run's --gl-entries, where 0 is a name no
    arm has.
    """
    print("\nevery GL function of the SDK is answered")
    if not M32RUN.exists():
        check("m32run is built", False, True)
        return
    sdk = subprocess.run(["xcrun", "--sdk", "iphonesimulator", "--show-sdk-path"], capture_output=True, text=True)
    headers = Path(sdk.stdout.strip()) / "System/Library/Frameworks/OpenGLES.framework/Headers"
    declared = {f"_{name}" for header in ("ES2/gl.h", "ES3/gl.h") if (headers / header).exists()
                for name in re.findall(r"\b(gl[A-Z]\w*)\s*\(", (headers / header).read_text())}
    if not declared:
        print("  skipped: no iOS SDK's GL headers here")
    prelude = (ROOT / "core/src/bridge/gles_bridge/call_state_buffers_textures.mm").read_text()
    at = prelude.index("kSameAs[] = {")
    aliases = re.findall(r'\{"(_gl\w+)", "(_gl\w+)"\}', prelude[at:prelude.index("};", at)])
    asked = sorted(declared | {name for pair in aliases for name in pair})
    r = subprocess.run([str(M32RUN), "--gl-entries", *asked], capture_output=True, text=True, timeout=60)
    enters = dict(line.split(" ", 1) for line in r.stdout.splitlines() if " " in line)
    check(f"each of the {len(declared)} functions of ES2/gl.h and ES3/gl.h",
          sorted(n for n in declared if enters.get(n, "0") == "0"), [])
    check(f"each of the {len(aliases)} APPLE and EXT spellings, and the name it is answered as",
          (len(aliases) > 0, [f"{a} as {b}" for a, b in aliases if "0" in (enters.get(a, "0"), enters.get(b, "0"))]),
          (True, []))


FRAMEBUFFER_FETCH_CHECK = ROOT / "build/framebuffer_fetch_check"


@tier("mac")
def check_a_program_reads_its_attachment_and_dfdy_keeps_its_sign_on_the_gpu() -> None:
    """gl_LastFragData reads what is in the attachment, and dFdy has GL's sign on either target, on the GPU.

    m32run has no Metal device, so tools/framebuffer_fetch_check.mm draws the
    translator's own MSL on this machine's GPU the way metal_gl.mm draws a
    program. The attachment is cleared to (200, 100, 50, 254); devprobe's
    framebuffer-fetch shader halves what it reads, and a second draw in the
    same pass adds (50, 50, 50, 0) to what the first wrote, through a helper:
    (150, 100, 75, 127). And a varying that rises with GL's window y is red
    where dFdy says it rises: on the drawable, whose rows Metal counts from
    the top, the raw derivative fell and the draw was blue; into a texture,
    whose viewport is mirrored, it rose.
    """
    print("\na program reads its attachment, and dFdy keeps its sign, on the GPU")
    if not FRAMEBUFFER_FETCH_CHECK.exists():
        check("framebuffer_fetch_check is built", False, True)
        return
    r = subprocess.run([str(FRAMEBUFFER_FETCH_CHECK)], capture_output=True, text=True, timeout=120)
    if r.returncode == 2:
        print(f"  skipped: {r.stdout.strip()}")
        return
    check("the programs were made and drawn", (r.returncode, r.stderr.strip()), (0, ""))
    got = dict(line.split(": ", 1) for line in r.stdout.splitlines() if ": " in line)

    def texel(name: str):
        return tuple(int(v) for v in got.get(name, "").split())
    check("the fetch reads the attachment as [[color(0)]], and the dFdy program takes the target",
          (got.get("fetch reads color(0)"), got.get("slope takes the target")), ("1", "1"))
    check("cleared to (200, 100, 50, 254), halved, then (50, 50, 50, 0) added: (150, 100, 75, 127)",
          texel("fetch, halved then k added"), (150, 100, 75, 127))
    check("dFdy of a value rising with GL's y is positive on the drawable and into a texture",
          (texel("dFdy into the drawable"), texel("dFdy into a texture")),
          ((255, 0, 0, 255), (255, 0, 0, 255)))
