"""GLKit's effect and texture loader as stand-ins: what a guest says to them, and the programs the effect draws with."""

from __future__ import annotations

import re
import subprocess
import tempfile
from pathlib import Path

from tests.harness import M32RUN, PRIMARY_IMAGE, ROOT, check, read_source
from tests.harness import tier  # noqa: E402

GLSLC = ROOT / "build/glslc"


def _glkit() -> dict[str, str]:
    """What `m32run --glkit` said, by label."""
    r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--glkit", "--classes", "0"],
                       capture_output=True, text=True, timeout=120)
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
    out = out[out.find("GLKit's effect as the guest speaks to it"):]
    got = dict(re.findall(r"^  (\S.{0,32}?)\s\s+(\S.*)$", out, re.M))
    got["declined"] = str(len(re.findall(r"^  declined: ", out, re.M)))
    return got


@tier("local")
def check_a_guest_speaks_to_the_glkit_effect() -> None:
    """GLKBaseEffect is a stand-in, and takes and gives its matrices by value.

    A game makes a GLKBaseEffect in -viewDidLoad and sets its projection:
    -[GLKEffectPropertyTransform setProjectionMatrix:] with a GLKMatrix4 by
    value. GLKMatrix4 is a union, and a send with a union in it is refused
    before it leaves -- "NSInvocation cannot take the union in
    -setProjectionMatrix:" -- so the method stopped there and the screen stayed
    as it was. Past that, the framework's effect writes its shader for the
    host's OpenGL ES, where a guest's context is not: "No OpenGL context was
    made current when binding effect".

    So the effect and its properties are this side's, with structs of floats
    where GLKit has unions. A send is marshalled by the receiver's encoding, so
    the guest's sixteen floats -- two in registers, fourteen on its stack --
    arrive whole, and a getter's answer is written through the buffer the guest
    gave objc_msgSend_stret and no further. m32run --glkit asks for the class by
    its name, as a guest's binds and its objc_getClass do, and sends what three
    apps send.
    """
    print("\na guest speaks to GLKit's effect")
    got = _glkit()
    for label, want in (
            ("GLKBaseEffect", "Ios32GLKBaseEffect"),
            ("GLKTextureLoader", "Ios32GLKTextureLoader"),
            ("transform", "Ios32GLKEffectTransform"),
            ("projection at first", "1 0 0 0 0 1 0 0 0 0 1 0 0 0 0 1"),
            ("projection set and read", "1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16"),
            ("modelview set and read", "2 0 0 0 0 4 0 0 0 0 5 0 7 8 9 1"),
            # The inverse transpose of the rotation and scale, and nothing of
            # the translation.
            ("normal matrix", "0.5 0 0 0 0.25 0 0 0 0.2"),
            ("features at first", "0"),
            # Modulate, which is GLKit's default for a texture.
            ("texture name, enabled, mode", "7 1 1"),
            ("features with a texture", "5"),
            ("light diffuse at first", "1 1 1 1"),
            ("light diffuse set and read", "1 0.4 0.4 1"),
            ("light position", "0 0 1 0"),
            ("spot direction", "0 0 -1"),
            ("shininess set and read", "12.5"),
            ("features with a light", "69"),
            ("constant colour", "1 1 1 1"),
            ("constant colour set and read", "0.25 0.5 0.75 1"),
            ("use constant colour", "1"),
            ("prepareToDraw", "answered"),
            ("declined", "0")):
        check(label, got.get(label), want)

    src = read_source("core/src/bridge/objc_bridge.mm")
    names = src[src.index("static const char* substitutedClassName(const char* want, bool metal) {"):]
    names = names[:names.index("\n}\n")]
    check("the effect and the loader are substituted whichever renderer answers",
          ('if (strcmp(want, "GLKBaseEffect") == 0) want = "Ios32GLKBaseEffect";' in names,
           'else if (strcmp(want, "GLKTextureLoader") == 0) want = "Ios32GLKTextureLoader";' in names,
           names.index('"Ios32GLKBaseEffect"') > names.index("} else if (strcmp(want, \"EAGLContext\") == 0) {")),
          (True, True, True))
    glk = src[src.index("typedef struct Ios32GLKMatrix4 {"):src.index("@interface Ios32GLKEffectTransform")]
    check("its matrices and vectors are structs, with no union among them",
          ("union" in glk, glk.count("typedef struct")), (False, 4))


@tier("anywhere")
def check_the_glkit_effect_binds_a_program_of_the_guests_gl() -> None:
    """-prepareToDraw makes its program through the guest's GL, and binds it.

    The harness has no GL, so this half is read. The program is made by the
    entry points the guest's own calls arrive at -- ios32_gl*, which is Metal's
    renderer or the framework's, whichever the session chose -- in the context
    the asking guest made current, once for a context and a set of features
    whichever effect asks, and thrown away with the session's names. Its
    attributes are GLKVertexAttrib's five slots. The constant colour is given
    as the colour attribute's constant, so a guest that switches its colour
    array on after -prepareToDraw is drawn with its own colours; and a texture
    that is on is bound to its unit, because the guest only names it.
    """
    print("\nGLKit's effect binds a program of the guest's GL")
    src = read_source("core/src/bridge/objc_bridge.mm")
    made = src[src.index("GlkProgram* glkProgramFor(const void* ctx, uint32_t features) {"):]
    made = made[:made.index("\n}\n")]
    check("a program is kept by context and features, for a session",
          ("static std::map<std::pair<const void*, uint32_t>, GlkProgram> programs;" in made,
           "const uint64_t now = metalGlSession();" in made,
           "programs.clear();" in made,
           "features = glkEffectCanonical(features);" in made),
          (True, True, True, True))
    check("...made through the guest's GL, its attributes in GLKit's slots",
          ("glkEffectShaderSource(features, &vs, &fs);" in made,
           'ios32_glBindAttribLocation(prog, kGlkAttribPosition, "a_position");' in made,
           'ios32_glBindAttribLocation(prog, kGlkAttribNormal, "a_normal");' in made,
           'ios32_glBindAttribLocation(prog, kGlkAttribColor, "a_color");' in made,
           'ios32_glBindAttribLocation(prog, kGlkAttribTexCoord0, "a_texCoord0");' in made,
           'ios32_glBindAttribLocation(prog, kGlkAttribTexCoord1, "a_texCoord1");' in made,
           made.index("ios32_glBindAttribLocation(") < made.index("ios32_glLinkProgram(prog);")),
          (True,) * 7)
    check("...and one that will not compile or link is said and not tried again",
          ("made.refused = true;" in made,
           "return have->second.refused ? nullptr : &have->second;" in made,
           "will not compile" in made, "will not link" in made),
          (True, True, True, True))
    hdr = (ROOT / "core/include/ios32/glk_effect.h").read_text()
    check("the slots are GLKVertexAttrib's",
          tuple(f"    {n} = {v}," in hdr for n, v in (
              ("kGlkAttribPosition", 0), ("kGlkAttribNormal", 1), ("kGlkAttribColor", 2),
              ("kGlkAttribTexCoord0", 3), ("kGlkAttribTexCoord1", 4))),
          (True,) * 5)

    draw = src[src.index("@implementation Ios32GLKBaseEffect"):]
    draw = draw[draw.index("- (void)prepareToDraw {"):]
    draw = draw[:draw.index("\n}\n")]
    check("prepareToDraw holds the renderer and asks for the guest's context",
          ("ios32::GlLock gl_lock;" in draw,
           "const void* ctx = ios32::glkCurrentContext();" in draw,
           draw.index("ios32::GlLock gl_lock;") < draw.index("ios32::glkCurrentContext()")),
          (True, True, True))
    check("...binds the program and leaves it bound",
          ("ios32_glUseProgram(prog->name);" in draw, draw.count("ios32_glUseProgram(")),
          (True, 1))
    check("...sets projection times modelview, and the normal matrix for a light",
          ("ios32::glkMultiply4(&projection.m00, mv, mvp);" in draw,
           "ios32_glUniformMatrix4fv(prog->mvp, 1, GL_FALSE, mvp);" in draw,
           "ios32::glkNormalMatrix(mv, normal);" in draw),
          (True, True, True))
    check("...gives the constant colour as the colour attribute's constant",
          ("if (_useConstantColor) {" in draw,
           "ios32_glVertexAttrib4f(ios32::kGlkAttribColor, _constantColor.x, _constantColor.y," in draw),
          (True, True))
    check("...and binds each texture that is on to its unit, unit 0 left active",
          ("ios32_glActiveTexture(GL_TEXTURE0 + i);" in draw,
           "ios32_glBindTexture(GL_TEXTURE_2D, tex[i].name);" in draw,
           "ios32_glUniform1i(prog->tex[i], i);" in draw,
           "if (bound) ios32_glActiveTexture(GL_TEXTURE0);" in draw),
          (True, True, True, True))
    ctx = src[src.index("const void* glkCurrentContext() {"):]
    ctx = ctx[:ctx.index("\n}\n")]
    check("the context is this side's under Metal and the framework's otherwise",
          ("if (metalGlActive()) return metalGlCurrentContext();" in ctx,
           "return (const void*)[EAGLContext currentContext];" in ctx),
          (True, True))
    metal = read_source("core/src/metal_gl.mm")
    check("the session's count is the one metalGlReset moves on",
          ("uint64_t metalGlSession() { return g_gl_session.load(std::memory_order_relaxed); }" in metal,
           "uint64_t metalGlSession() { return 0; }" in metal),
          (True, True))


# Feature words (see GlkEffectFeature) and what each program is: the vertex
# attributes it reads by slot, and how many samplers.
_VARIANTS = (
    (0, "0:4 2:4", 0),            # a colour
    (1, "0:4 2:4 3:2", 1),        # a texture, replace
    (5, "0:4 2:4 3:2", 1),        # ...modulate
    (9, "0:4 2:4 3:2", 1),        # ...decal
    (2, "0:4 2:4 4:2", 1),        # the second unit alone
    (23, "0:4 2:4 3:2 4:2", 2),   # both, modulate
    (64, "0:4 1:3", 0),           # one light: the colour is the material's
    (576, "0:4 1:3 2:4", 0),      # ...and the vertex colour as the material
    (453, "0:4 1:3 3:2", 1),      # three lights and a texture
    (8256, "0:4 1:3", 0),         # one light, per pixel
    (9175, "0:4 1:3 2:4 3:2 4:2", 2),  # everything lit, per pixel
    (1024, "0:4 2:4", 0),         # fog, exp
    (3072, "0:4 2:4", 0),         # ...exp2
    (5125, "0:4 2:4 3:2", 1),     # ...linear, over a texture
    (3145, "0:4 1:3 3:2", 1),     # a light, exp2 fog and a decal
    (13376, "0:4 1:3", 0),        # a light per pixel in linear fog
)


@tier("mac")
def check_every_glkit_effect_program_translates() -> None:
    """Each program a GLKBaseEffect draws with is GLSL the translator takes.

    The effect's shaders are written by this side (ios32/glk_effect.h), one
    pair for each combination of what is switched on: a colour, two textures
    each replacing, modulating or laid over as a decal, three lights against
    one material summed at the vertex or at the pixel, and fog of three kinds.
    Under Metal they go through the same GLSL translator a guest's own do, so
    each is put through it here, with GLKVertexAttrib's slots bound, and the
    result through the Metal compiler where there is one. A word that differs
    only in what is switched off is the same program.
    """
    print("\nevery program of GLKit's effect translates")
    if not GLSLC.exists():
        check("glslc is built", False, True)
        return
    slots = ("a_position=0", "a_normal=1", "a_color=2", "a_texCoord0=3", "a_texCoord1=4")
    with tempfile.TemporaryDirectory() as tmp:
        t = Path(tmp)
        r = subprocess.run([str(M32RUN), "--glkshaders", str(t),
                            *[str(f) for f, _, _ in _VARIANTS], "8192", "512", "2048", "28"],
                           capture_output=True, text=True, timeout=120)
        keyed = dict(line.split("\t") for line in r.stdout.splitlines() if "\t" in line)
        check("m32run writes the shaders", (r.returncode, len(keyed)), (0, len(_VARIANTS) + 4))
        # Per-pixel lighting and a colour material with no light on, a fog mode
        # with no fog, and the modes of two textures that are off: nothing.
        check("a word that only names what is off is the plain program",
              (keyed.get("8192"), keyed.get("512"), keyed.get("2048"), keyed.get("28")),
              ("0", "0", "0", "0"))
        probe = subprocess.run(
            ["xcrun", "-sdk", "iphonesimulator", "metal", "-x", "metal", "-c", "-",
             "-o", "/dev/null"],
            input="kernel void nothing() {}\n", capture_output=True, text=True)
        have_metal = probe.returncode == 0
        if not have_metal:
            print("  note: the Metal compiler is not available here; translated only")
        for features, want_attribs, want_samplers in _VARIANTS:
            g = subprocess.run([str(GLSLC), str(t / f"{features}_vs.glsl"),
                                str(t / f"{features}_fs.glsl"), *slots],
                               capture_output=True, text=True)
            attribs = " ".join(sorted(
                f"{m[1]}:{m[2]}" for m in re.finditer(
                    r"attribute \S+\s+location (\d+), (\d+) components", g.stderr)))
            samplers = re.search(r"(\d+) samplers", g.stderr)
            check(f"features {features} translates, its attributes in their slots",
                  (g.returncode, attribs, int(samplers[1]) if samplers else None),
                  (0, want_attribs, want_samplers))
            if not have_metal or g.returncode != 0:
                continue
            m = subprocess.run(
                ["xcrun", "-sdk", "iphonesimulator", "metal", "-x", "metal", "-c", "-",
                 "-o", "/dev/null"],
                input=g.stdout, capture_output=True, text=True)
            check(f"...and features {features} compiles as Metal",
                  (m.returncode, "error" in m.stderr), (0, False))
        lit = (t / "64_vs.glsl").read_text()
        plain = (t / "0_vs.glsl").read_text()
        check("a lit program reads the normal and no colour; a plain one the colour alone",
              ("attribute vec3 a_normal;" in lit, "attribute vec4 a_color;" in lit,
               "attribute vec3 a_normal;" in plain, "v_color = a_color;" in plain),
              (True, False, False, True))
        per_pixel = (t / "8256_fs.glsl").read_text()
        check("per-pixel lighting sums the lights in the fragment shader",
              ("lit += ios32Light(N, P, u_l0_pos," in per_pixel,
               "ios32Light" in (t / "8256_vs.glsl").read_text(),
               "lit += ios32Light(N, P, u_l0_pos," in lit),
              (True, False, True))
        decal = (t / "9_fs.glsl").read_text()
        replace = (t / "1_fs.glsl").read_text()
        modulate = (t / "5_fs.glsl").read_text()
        check("a texture replaces, modulates or is laid over by its alpha",
              ("    c = t0;\n" in replace, "    c *= t0;\n" in modulate,
               "    c.rgb = mix(c.rgb, t0.rgb, t0.a);\n" in decal),
              (True, True, True))


@tier("local")
def check_the_glkit_loader_makes_a_texture_of_the_guests_gl() -> None:
    """GLKTextureLoader reads a picture and makes a texture the guest can draw.

    GLKit's loader makes its texture in the host's OpenGL ES; the name it
    answers is nothing in the guest's GL, and a game that gives that name to
    its effect draws with no texture. The stand-in reads the file with
    ImageIO, hands the colours over as the file has them unless multiplying is
    asked for (CoreGraphics draws premultiplied, and a guest blending with
    GL_SRC_ALPHA counts on the file's own), turns the rows over for
    GLKTextureLoaderOriginBottomLeft, and uploads through the guest's GL with
    the guest's binding put back. On the harness there is no GL, so the name is
    0 and the rest of the answer is asked for.
    """
    print("\nGLKit's loader makes a texture of the guest's GL")
    got = _glkit()
    for label, want in (
            ("a texture's info", "Ios32GLKTextureInfo"),
            # GL_TEXTURE_2D.
            ("...width, height, target", "3 2 3553"),
            # Not premultiplied, and the first row the top.
            ("...alpha state, origin", "1 1"),
            ("...and no error", "nil"),
            ("a missing file", "nil"),
            ("...and its error", "set")):
        check(label, got.get(label), want)
    src = read_source("core/src/bridge/objc_bridge.mm")
    up = src[src.index("Ios32GLKTextureInfo* glkTextureFromImage(CGImageRef image, NSDictionary* options,"):]
    up = up[:up.index("\n}\n")]
    check("the texture is made through the guest's GL, under the renderer's lock",
          ("GlLock gl_lock;" in up, "ios32_glGenTextures(1, &made);" in up,
           "ios32_glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA, w, h, 0, GL_RGBA, GL_UNSIGNED_BYTE," in up,
           "if (mipmaps && !(w & (w - 1)) && !(h & (h - 1))) ios32_glGenerateMipmap(GL_TEXTURE_2D);"
           in up),
          (True, True, True, True))
    check("...and the guest's binding and unpack alignment are put back",
          ("ios32_glGetIntegerv(GL_TEXTURE_BINDING_2D, &was);" in up,
           "ios32_glBindTexture(GL_TEXTURE_2D, static_cast<GLuint>(was));" in up,
           "if (align == 8) ios32_glPixelStorei(GL_UNPACK_ALIGNMENT, align);" in up,
           up.index("ios32_glTexImage2D(") < up.index("static_cast<GLuint>(was)")),
          (True, True, True, True))
    dec = src[src.index("bool glkDecodeImage(CGImageRef image, bool bottom_left, bool premultiplied,"):]
    dec = dec[:dec.index("\n}\n")]
    check("a file's colours are divided back out of their alpha unless asked not to be",
          ("if (*has_alpha && !premultiplied) {" in dec,
           "const unsigned v = (px[c] * 255u + a / 2) / a;" in dec,
           "if (bottom_left) {" in dec),
          (True, True, True))
