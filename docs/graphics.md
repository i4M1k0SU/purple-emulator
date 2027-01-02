# Graphics

The guest's OpenGL ES calls are decoded once, in
`core/src/bridge/gles_bridge.mm`, and answered by one of two backends:
`core/src/metal_gl.mm`, which implements the same entry points on Metal and is
the default, or the system's OpenGL ES framework, which Settings offers as the
other choice. An app that asks for an ES 1.1 context gets an ES 2.0 one, and
the fixed-function pipeline it draws with is reimplemented as ES 2.0 shaders in
`gles_bridge.mm` -- so on Metal, those shaders go through the same translator
as the app's own.

`core/src/gl_diff.mm` runs the same calls through both backends and compares
what they draw (`IOS32_GLDIFF`; see `core/include/ios32/gl_diff.h`), and
`make gl-census` says which GL entry points and constants the apps use.

## Why Metal

**It renders through Metal, at speed.** Metal is the default and answers the guest's
OpenGL ES with Metal instead of the framework: 33 frames a second with the CPU
96% idle, where the framework's renderer gave 17 and saturated it. The reason is
not subtle -- on an Apple Silicon Mac the iOS Simulator implements OpenGL ES in
software, and a profile of the title screen put 7348 of 8171 main-thread samples
inside `gldRenderFillPolygonPtr`. The emulation was never the bottleneck. See
[GLSL ES to Metal](#glsl-es-to-metal).

## GLSL ES to Metal

Metal has no link step, no loose uniforms and no globals a free function can
reach, so the translator translates a *linked pair* rather than a
shader: the varyings become one struct both entry points name, the uniforms of
both stages share one buffer whose byte offsets are what `glUniform4fv` writes
to, and the globals each helper function touches become parameters. It is a real
parser, because a textual rewrite that mangles one expression still compiles and
still draws -- and produces a picture that is subtly wrong with nothing to point
at.

The translator is Rust, `rust/crates/ios32-glsl`, written from the C++ that
was `core/src/glsl_msl.cpp` and held to it byte for byte while both stood;
that file is now the door a link calls it through, and what the two answered
is on record. See [The Rust core](architecture.md#the-rust-core).

### Uniforms

What GL lists as a program's uniforms, and what the `glUniform` calls set, are an
iPhone 5's answers (`tools/devprobe/cases/fw_gles_uniforms.h`, held to by
`tests/data/device_uniforms_iphone5_ios9.txt`). An engine reads them: it asks for
each active uniform's name, and finds its lights by `light[0].direction`.

- **A struct is its members.** Each is listed under a name of its own,
  `light[1].direction`, an array of structs element by element, and a struct or
  an array inside in the same way, `n[0].in_[1].k`. The buffer holds a member of
  an array of structs as one array, `light__direction[2]`, so that a shader's
  `light[i].direction` is one index into it (`flatten.rs`); a struct the shader
  reads whole -- copied, compared, passed to a function -- is made there of its
  members.
- **What is read is what is listed** (`usage.rs`). A read in a function nothing
  calls is none, nor is one of a parameter or a local that has the uniform's
  name. Of a struct anything reads, every member is listed; of an array of them,
  or a plain array, the elements up to the last that a constant index reads, and
  all where an index is not a constant. An array that is a struct's member is
  listed whole.
- **A name with `[0]` is an array's**, one of a single element too, and only an
  array answers to one.
- **Locations** are in a row in the order of the list, one for an array's
  element, and for a matrix one for each column. The order is the shader's here,
  and the device's driver had its own.
- **A `glUniform` call that is not for the uniform's type is refused**, with
  `GL_INVALID_OPERATION`, and the uniform keeps what it had: a float set by
  `glUniform1i`, a `vec3` by `glUniform4fv`. A `bool` takes the calls for a
  float and for an int, and holds nought or one. A count past the end of an
  array is cut without a word.
- **Several elements for what is no array** raise the same error, and here the
  first is set all the same, where iOS 9 sets nothing for an app of any SDK
  (`fw.gles.uniform.many-for-one`). A game sold before that gives
  `glUniformMatrix4fv` its one matrix with a count of sixteen, the floats in it,
  and with the matrix left at nought drew nothing at all.
  `IOS32_FIRST_UNIFORM_OF_MANY=0` sets nothing.

A sampler cannot be picked by an index in Metal as it is bound here, a slot to an
element, so a call that samples `s[i]` in a loop is written once for each element
and the index asked which. A struct or a function's parameter that holds a sampler
holds Metal's texture and its sampler state beside it. An array that a function
takes by value is a copy, as GLSL has it: in MSL a parameter of an array's type
would be a pointer.

### How deep a shader may nest

A source nested more than 128 deep is refused: `fragment shader: nested more
than 128 deep on line N`, `#if expression nested more than 128 deep (line N)`,
`macros nested more than 128 deep`. The number is `NEST_LIMIT` in the Rust;
it was `kNestLimit` in the C++ while that stood, and a check held the two to
each other.

The translator calls itself for whatever is nested -- the parser for a
statement in a statement and for what stands in brackets, the emitter and
everything else that walks the tree for a node's kids, the `#if` evaluator for
its parentheses, the macro expander for a body that names a macro -- so the
depth of a source is a depth of the stack, and a stack that runs out is not an
error anybody can report: the process ends. Fifty thousand `(` in a row, a
hundred kilobytes of source, ended it in either translator while there were
two, and so did as many
`{`, an `else if` ladder of as many arms, a sum of as many terms (no call
inside a call there, but a tree as deep as the sum is long), the parentheses
of an `#if`, and macros that each name the next.

Two things are counted, to the one number. The parsers count their own calls
of themselves: a statement, the right side of an assignment (and so whatever
is in brackets, a call's argument, an arm of `?:`), the operand of a prefix
operator, the parentheses of an array's size. And each node of an expression
is as deep as its deepest kid and one more, which is what holds a run of
operators -- `a + a + a`, `v.xy.yx`, `f(x)[0][1]`, a list of commas -- that a
loop reads and no call nests. The `#if` evaluator counts its conditional
expressions and the operands of its unary operators, the macro expander its
substitutions inside substitutions. What is not nested is not counted: a
thousand statements in a row, a thousand arguments of a call.

What a level costs was measured with the limit off, on the 8 MiB stack of
glslc's first thread, as the depth at which each translator died while both
stood (bytes a level, C++ and Rust): parentheses 944 and 1005, calls 776 and 601, blocks 438
and 1022, an `else if` ladder 438 and 876, a sum or a chain of members 438 and
730, prefix operators 219 and 365, the parentheses of an array's size 322 and
420, those of an `#if` 568 and 757, its unary operators 129 and 144, its
conditionals 64 and 112, macros that name macros 340 and 403. So 128 deep is
at most 131 KB in the Rust and 121 KB in the C++, a quarter of the half
megabyte a thread that is not the first has; a guest may link from any of its
threads. A check translates each way of nesting as deep as the limit takes
on a stack of 256 KB (it did so in both while there were two).

The limit was 64 while the Rust parser's frames were the widest by far. A
block was 3.5 KB a level when a statement was one struct of every field any
statement has, some three hundred bytes passed about by value, and 2.2 KB once
the statement an `if` or a loop governs was read out of line
(`Parser::governed`); a pair of parentheses was 2.3 KB, five of the parser's
functions a level, each with room in its frame for the nodes it made and
handed up by value. A statement is an enum of 72 bytes now, and what goes up
the parser's calls is a pointer to the node an expression is from the first
(`Node`, a `Box<Expr>`), which halved both and doubled the limit: 128 deep
costs what 64 did.

What shaders come to, by the translators' own count, found by lowering the
limit until one was refused: 15 for the deepest of the 2240 fixed-function
pairs, 11 for the deepest of the shader files of four archives, no more than
10 for GLKit's 3625 programs and for `tests/shaders`. By the text
(`tools/compat/glsl_corpus_scan.py --nesting`), the same four archives: seven
brackets inside one another, seven operators in a row, an `else if` ladder of
three; the fixed-function pairs six, eleven and six. The limit is eight times
the deepest of them. An `else if` ladder is nesting to both parsers, so one of
more than 126 arms is refused; that is the first thing a shader a tool wrote
could run into, and the number is one line in each translator.

`core/src/metal_gl.mm` is the state machine around it. GL settles the
combination of blend, shader and vertex layout when a draw arrives; Metal wants
it baked into a pipeline object well beforehand, so state is recorded as it is
set and collapsed at the draw, cached. Three conversions do the real work:

- **Clip space.** GL's z runs from `-w` to `w`, Metal's from `0` to `w`. The
  fixup is appended to every translated vertex shader.
- **Window origin.** GL measures viewport and scissor rectangles from the bottom
  of the framebuffer, Metal from the top.
- **Vertex formats.** Metal will not feed a `float4` attribute from an integer
  format; GL will, and a guest can do exactly that with its vertex colours. Every
  attribute is widened to float on the way in rather than generating a shader
  variant per layout.

Winding is *not* one of them, though it looks like it should be: both APIs decide
facing with +Y up, before the framebuffer's origin comes into it, so GL's
counter-clockwise front face is Metal's as well. Concluding otherwise culls
every triangle a guest draws and produces a black screen with a perfectly
healthy draw count behind it.

An attribute's *location* is numbered by the translator, at the link, by GL's
rules (`number_attributes`, `reflect.rs`). A `mat2`, `mat3` or `mat4` takes two,
three or four of the sixteen in a row, a column in each, and a column is an
array of its own to every call that takes a location: its pointer, its constant
while the array is off, its divisor. What `glBindAttribLocation` fixed stays
where it is, and the rest go around it in the order they were declared, read or
not. Where that does not place them all, what nothing reads is left without a
location -- it is not active, and GL asks room only for what is -- and every
other way of placing the rest is tried before the program is refused, since a
vector in the way of a matrix may do as well elsewhere. A matrix bound so high
that a column of it is past location 15 is refused too, with a link log.

Metal takes no matrix at a location ("not valid for attribute 'attribute'"),
nor two members at one, which GL allows two names the guest bound there as long
as no path through the shader reads both. A program with either is handed its
arrays as `Ios32VertexArrays`, a member a location, as wide as the widest thing
read there, and the vertex entry point makes the attributes of it
(`vertex_input`, `declare.rs`); any other is translated as it always was. The
backend gathers by location too (`VertexInput`), and knows of matrices only to
name their type in `glGetActiveAttrib`. A matrix nothing read stopped a program
as surely as one it used.

The tests translate the shaders under `tests/shaders` in every vertex/fragment
combination and hand each result to Apple's `metal` compiler. They were written
for the tests: nine of plain 2D drawing -- coloured and textured vertices,
packed vertex colours scaled in the shader, `gl_Position` adjusted component by
component after the matrix, a sampler named `texture`, which the translator
renames because Metal keeps the word, a light, a toned greyscale -- a vertex
shader whose matrices are made of vectors and scalars together, and a pair
covering what those do not use (loops, helper functions, `discard`, array
uniforms, projective sampling). That turns "does the shader still work" into a
question about exit codes rather than pixels.

## What the backend answers, and what the device answered

`tools/devprobe` asked an iPhone 5 (an SGX543 under iOS 9.0.2) what OpenGL ES
says (`fw.gles.*`), how it draws (`fw.gldraw.*`) and how it takes PVRTC
(`fw.pvrtc.*`), and asked Purple Emulator the same. Where the Metal backend
is free to answer as the device did, it does:

- **Limits.** Eight texture units for either stage and for both together,
  128 uniform vectors for a vertex shader and 64 for a fragment one, eight
  varyings, and textures, renderbuffers and viewports up to 4096 -- the less
  of that and what the GPU makes (`kEraMaxTextureSize`). Metal takes more of
  each; an engine sizes its skinning, its lights and its atlases by these, and
  the numbers it was tested against are the device's. Nothing enforces the
  shader limits: a shader that declares more is translated as it was. An
  image past 4096 is refused with `GL_INVALID_VALUE`, as there.
- **Precision.** `glGetShaderPrecisionFormat` gives the SGX's: lowp float
  {0,0} and 8 bits, mediump {15,15} and 10, highp {127,127} and 23, every
  integer {23,23}. The translation computes every float at single precision
  whatever it is declared, so the answer chooses an engine's shaders as the
  device's did and costs no picture.
- **Two words.** The point and line ranges asked with `glGetIntegerv` write
  both values. A point is 1 to 511, as the device said and as Metal's
  `[[point_size]]` draws; a line is 1 to 1, because Metal draws no line wider
  than a pixel, where the device said 1 to 16. A guest that asks first is
  told the truth and can draw quads.
- **Names nobody answered.** `GL_SUBPIXEL_BITS` is 4, `GL_PACK_ALIGNMENT`
  starts at 4 and keeps what `glPixelStorei` sets, the anisotropy limit the
  extension list promises is 2.
- **The framebuffer's.** `GL_DEPTH_BITS` and `GL_STENCIL_BITS` are what the
  guest attached -- 24 and 0 for `GL_DEPTH_COMPONENT24_OES` -- where every
  framebuffer said 32 and 8, which is the one depth texture this backend uses.
  A framebuffer with nothing attached is
  `GL_FRAMEBUFFER_INCOMPLETE_MISSING_ATTACHMENT`, and the read format of one
  that is not complete is `GL_INVALID_FRAMEBUFFER_OPERATION`.
- **A texture's levels, in any order.** GL asks only that a chain be whole
  when it is sampled. A Metal texture is made by the size and the format of its
  level zero, so a level that comes before it is kept and goes in with it
  (`keepTheLevel` in `frame.mm`); it was refused as out of memory, and a game
  that gives its pictures smallest first had them drawn from level zero at
  every size. A level zero that ends such a chain is written beside it and not
  into a new texture.
- **Refusals.** The calls the device refused are refused with its error and
  change nothing: a mipmap chain for a compressed texture or one whose sides
  are not powers of two, an image at a level below zero or of a packed type
  its format's pixels do not fit, a PVRTC level shorter than its size or with
  a side that is not a power of two, a texture parameter that is none or a
  filter that is not one, a cube map bound as a 2D texture, a program that is
  no program, an alignment that is not 1, 2, 4 or 8, a line width of zero, a
  negative viewport, a readback in anything but RGBA and `GL_UNSIGNED_BYTE`,
  and `glEnable` of a number that is no capability of any context (ES 1.1's
  switches stay quiet: see `isES2Capability`). And each call that sets GL's
  state takes the values it took there and no others: see "The state".
- **A framebuffer of the guest's own, with no layer.** An EAGL context needs
  no CAEAGLLayer to draw into a texture or a renderbuffer and read it back,
  and the device did so in every `fw.gldraw` and `fw.pvrtc` case. Here a
  render pass opened only inside a frame and a frame only with a drawable, so
  with no layer -- or with the layer's pool empty, a frame given up -- every
  clear and draw into a framebuffer object was dropped and the readback was
  zeroes. Such a pass now opens in a frame with no drawable
  (`openOffscreenFrame` in `metal_gl/frame.mm`): it takes a count of the
  frames-in-flight semaphore and the next slot of the scratch ring as any
  frame does, and ends at the next commit -- `glFlush`, `glFinish`, a
  readback, a present, the session's end -- or a drawable taken while it is
  open joins it. The log says so once ("a pass into a framebuffer of the
  guest's own opened a frame with no drawable"). The default framebuffer
  still needs the drawable. A clear owed to the drawable that could not be
  performed stays owed to it, and a pass into another framebuffer does not
  take it (`GlContext::pending_clear_fbo`).
- **ES 1.1's compressed formats and matrix stacks.** An ES 1.1 context lists
  fourteen compressed formats, the four PVRTC ones and then the ten of
  `GL_OES_compressed_paletted_texture` (0x8B90 to 0x8B99), which
  `glCompressedTexImage2D` expands; an ES 2.0 context lists the four, as
  on the device. That is the Metal backend's answer; on the system's OpenGL
  ES the driver's list is given as it is. The projection stack is two deep
  and each texture unit's four, the modelview sixteen; a push past that is
  `GL_STACK_OVERFLOW` and a pop of the last matrix `GL_STACK_UNDERFLOW`, the
  stack left as it was.
- **Uniforms**: what is listed, by what names, at which locations, and which
  calls set it. See [Uniforms](#uniforms).
- **`GL_EXT_shader_texture_lod`'s functions** -- `texture2DLodEXT` and its
  projective and cube forms, and the three `Grad` ones -- are translated to
  Metal's `level()` and `gradient2d()`/`gradientcube()`. A shader that uses
  them without asking links, as it did on the device.
- **The extension lists**, each the device's in its order, less what is not
  answered here; see [The extension lists](#the-extension-lists).

What is not answered as the device answered, on purpose:

- **The strings.** `GL_VENDOR`, `GL_RENDERER` and `GL_VERSION` say `ios32` and
  Metal. An engine that picks a quality tier by the renderer's name picks it
  here by a name it does not know. (The extension lists are the device's,
  less what is not answered: see below.)
- **Pictures an era driver may have drawn.** An RGB image into an RGBA
  texture, `GL_BGRA_EXT` as an internal format (`GL_IMG_texture_format_BGRA8888`
  had it), and a PVRTC texture that is square in neither direction (decoded on
  this side; see `ios32_glCompressedTexImage2D`) are taken, where iOS 9
  refused them.
- **What Metal does not have.** Lines wider than a pixel, multisampling
  (`GL_MAX_SAMPLES_APPLE` is 1), eight ES 1.1 texture units (two are drawn),
  and the ES 1.1 palette's eleven matrices (nine).
- **A shader the translator takes and the device's compiler did not.** No
  default precision in a fragment shader, an integer where a float is
  wanted, a `#version 300 es`, a missing semicolon, `dFdx` without its
  `#extension`: the device refused each, and the translator translates what it
  can read. Refusing them would make a shader that draws here stop drawing for
  a rule the program it came from was never held to on its own phone.

### The state

A game passed `glBlendFunc` two words of a record it had never filled. On a
device that is `GL_INVALID_ENUM` and the blend stays as it was; here the words
were kept and the picture whitened out. So an iPhone 5 was asked about the state
as a whole (`tools/devprobe/cases/fw_gles_state.h`), in a context of ES 1.1 and
in one of ES 2.0:

- **What each call takes.** A value it does not know is refused with the
  device's error and changes nothing, not even the half of the call that was
  good. The two APIs differ: ES 1.1 has a source's blend factors and a
  destination's, and none of a constant colour. A quantity out of its range --
  a fog's density below nought, a spot's cone of 120 degrees, a combiner's scale
  of three -- is `GL_INVALID_VALUE`.
- **What the gets tell.** `glGetFloatv`, `glGetIntegerv` and `glGetBooleanv` are
  one answer in three forms (`floatState` and `integerState` in
  `metal_gl/entry_d_to_g.mm`, `ffState` in `gles_bridge.mm` for what is ES 1.1's
  own): as many values as the name has, a float to the nearest integer, and a
  colour, a depth or a normal as that much of the largest integer. A colour is
  held to between nought and one as it is set in ES 1.1 and not in ES 2.0, and
  the clear colour's alpha is nought until the guest says otherwise. A name the
  context's API does not have is `GL_INVALID_ENUM`, with nothing written, where
  it used to be a nought.
- **What ES 1.1's texture environment draws.** Six modes and the combiner's eight
  functions, with a texture of each of five formats. `GL_BLEND` goes from the
  colour before to the environment's own by the texture's colour; a dot product
  is one number for the three colours, and `GL_DOT3_RGBA`'s for the alpha as
  well; and the combiner reads black for the colour of a `GL_ALPHA` texture.
- **What `GL_FLAT` draws.** Each triangle and each line in one colour, its last
  vertex's, whether the vertices have colours of their own or are lit; texture
  coordinates and fog run over it all the same. The shaders the fixed function
  is made of are variants of their own for it (4096 in the word), which say
  `ios32_flat varying`, a qualifier of the translator's for them, since GLSL ES
  1.00 has none. Metal takes the primitive's first vertex where ES 1.1 takes the
  last, so the draw writes each one out with its last vertex in front, a
  triangle the same way round. A line keeps its direction, by which the pixel
  at one of its ends is left out, and its first vertex is given the colour
  instead; a lit line, whose colour is made in the shader, is the exception and
  is drawn from its other end. The driver of the other backend speaks ES 2.0
  and is not asked: `GL_FLAT` is drawn smooth there, and said so.
- **What mapping a buffer says.** `glMapBufferOES` maps a whole buffer and only
  to be written. One with nothing in it -- just bound, or given no bytes -- is
  mapped as well: where it lies is a null, without an error, and the unmap after
  it is good. A game draws its particles so while it has none; the error raised
  here was still there when its next texture looked for one, and the page the
  game was making was left half made. Before ES 3.0 a mapped buffer takes no new
  contents, `GL_INVALID_OPERATION`, and stays mapped.

`build/metal_gl_check state` makes the same calls through the bridge on a Mac's
GPU, and the suite holds what it says to the phone's answers
(`tests/data/device_gles_state_iphone5_ios9.txt`). What stands apart on purpose
is what is not here: lines wider than a pixel, more than two texture units or
nine palette matrices in ES 1.1, more than one sample, and a matrix by the names
of the blended vertex's. Kept to be read back and not drawn by are flat shading,
two-sided lighting, the logic operation and the smoothing switches.

### The scale a view is drawn at

A `CAEAGLLayer` was drawn at a scale of 1 until the app chose another, whatever the screen's;
a `CAMetalLayer` view in a window is given the screen's. So a guest's view gets 1 as storage
is made for it, unless its class has a `-drawRect:` of its own (`IOS32_DRAWRECT_SCALE`,
docs/debugging.md) or the app chose. It chooses at the layer's `-setContentsScale:`, which the
bridge notes as it is sent, or at the view's `contentScaleFactor`, and that is noted at UIView's own
setter (`watchForAChosenScale`). A message is not the only way there: an app that also ran on
iPhone OS 3, whose views had no such property, can set it by its key with `-setValue:forKey:`
or through an invocation. A game that did was drawn at 1 with its picture laid out in the
960x640 of the screen's mode, and showed the first quarter of it.

UIKit sends that setter itself too: 0 as a view is made, and the screen's scale as a view whose
class has a `-drawRect:` goes into a window. What UIKit sends is known by the address it is
sent from, and is no choice of the app's; it ends one. On an iPhone 5 (`fw.gl.scale.*` in
tools/devprobe) such a view that was set to 1 is at 2 once it is in its window, each time it
goes into one, and a view without a `-drawRect:`, or a `GLKView`, keeps its 1. Taken for the
app's, the 3 of a host's screen stood where the app had been told 2: a game that had its view
made before the window got a 1440x960 surface for the 640x960 it had measured.

A scale chosen between two storages is the second's (`fw.gl.scale.chosen`): the first is drawn
into as it is until then, while view and layer answer the new one. Here the layer is held at
its storage's scale in the meantime, so the number chosen is kept beside it, is what the view
answers, and is given to the layer as the next storage is made. Without that a game that makes
its surface at 1, chooses 2 and makes the surface anew came out at 1 again, and showed a
quarter of its picture.

### What is seen through the picture

The picture a guest draws its screen into has an alpha here whatever format it
asked for. A layer that is not opaque is laid over its window by that alpha, so a
guest that asked for `kEAGLColorFormatRGB565` would be seen through wherever its
draws left less than one. On an iPhone 5 (`fw.gles.ground`) a picture without
alpha hides what is behind it, whatever the view says of itself, and one of RGBA8
does so only where the view is opaque, as a view is until it is told or its nib
says otherwise. So the layer of a guest that asked for RGB565, or of a `GLKView`
with that format, is made opaque as it gets its storage
(`metalGlAttachLayer`; `build/metal_gl_check ground`). It says so of itself then,
where the device's goes on saying no. The alpha itself is still there to blend by
and to read, where the device's is one for good and `GL_ALPHA_BITS` is nought.

### The extension lists

An ES 1.1 context is given the iPhone 5's ES 1.1 list and an ES 2.0 one its
ES 2.0 list (devprobe's `fw.gles.strings.ES1` and `.ES2`), each in the
device's order and each name followed by a space, the last one too, less the
names this backend does not answer (`kDeviceES1Extensions`,
`kDeviceES2Extensions` and `kNotAnswered` in `core/src/metal_gl/api.mm`).
Until 2026-12 the lists were ten and twelve names of this backend's choosing,
added one at a time as an engine needed one, and one of them,
`GL_OES_texture_npot`, the device never named: an iPhone has
`GL_APPLE_texture_2D_limited_npot` alone, and an engine that finds the other
takes mipmapped repeating NPOT textures for granted. The GL backend's lists
are its driver's.

A name is a promise. An engine reads the list to choose its paths and to fill
its table of extension entry points -- on iOS each entry is the plain symbol,
taken or left null by the name -- so a name given whose entry points are not
answered puts a null in the table or a format nobody can draw on the path,
which is worse than leaving the name out. So a name is given only where what
it promises is answered, and the rest are left out, each for the reason
below. Three switches leave a name out on request: `IOS32_NOPVRTC` (and
`GL_EXT_pvrtc_sRGB` with it), `IOS32_DISCARD_EXT=0` and
`IOS32_MULTISAMPLE_EXT=0` (see [debugging.md](debugging.md)); and
`GL_EXT_shader_framebuffer_fetch` is given only where the GPU hands a fragment
function its colour attachment: an iPhone's or an iPad's own does, and on a
simulator or a Mac it is asked once by making such a pipeline
(`readsItsColourAttachment`).

In the last column, *before* is a name given before the list was the
device's, *answered* one whose calls were answered and which was not given,
*now* one answered by the change that made the list, and *since* one answered
later.

| Extension | Named | Lists | How, or why not |
| --- | --- | --- | --- |
| `GL_OES_blend_equation_separate` | yes | ES 1.1 | answered: `glBlendEquationSeparateOES` is the core call (the OES suffix is taken off) |
| `GL_OES_blend_func_separate` | yes | ES 1.1 | answered: `glBlendFuncSeparateOES`, likewise |
| `GL_OES_blend_subtract` | yes | ES 1.1 | answered: `glBlendEquationOES` and the subtracting equations |
| `GL_OES_compressed_paletted_texture` | yes | ES 1.1 | answered: the ten formats are expanded to RGBA8 (`expandPalettedTexture`) |
| `GL_OES_depth24` | yes | both | before |
| `GL_OES_depth_texture` | yes | ES 2.0 | before |
| `GL_OES_draw_texture` | yes | ES 1.1 | answered: `glDrawTex*OES` |
| `GL_OES_element_index_uint` | yes | both | answered: `GL_UNSIGNED_INT` indices |
| `GL_OES_fbo_render_mipmap` | no | both | a level above zero is not drawn into: the pass is against level zero (see `ios32_glFramebufferTexture2D`), and the pass is made in `frame.mm`, which other work on offscreen framebuffers was changing. Metal can draw into a level |
| `GL_OES_framebuffer_object` | yes | ES 1.1 | before |
| `GL_OES_mapbuffer` | yes | both | answered: `glMapBufferOES`, `glUnmapBufferOES`, `glGetBufferPointervOES`; now also `GL_BUFFER_ACCESS_OES` |
| `GL_OES_matrix_palette` | yes | ES 1.1 | before |
| `GL_OES_packed_depth_stencil` | yes | both | before |
| `GL_OES_point_size_array` | yes | ES 1.1 | answered: `glPointSizePointerOES` |
| `GL_OES_point_sprite` | yes | ES 1.1 | answered: `GL_POINT_SPRITE_OES` and `GL_COORD_REPLACE_OES` |
| `GL_OES_read_format` | yes | ES 1.1 | answered: the read format is RGBA and `GL_UNSIGNED_BYTE`, as the device said |
| `GL_OES_rgb8_rgba8` | yes | both | before |
| `GL_OES_standard_derivatives` | yes | ES 2.0 | now: `dFdx`, `fwidth`, and `dFdy` with GL's sign on either target (Metal's rows run the other way on the drawable; see `Emitter::call`), and `GL_FRAGMENT_SHADER_DERIVATIVE_HINT_OES` kept and read back |
| `GL_OES_stencil_wrap` | yes | ES 1.1 | answered: `GL_INCR_WRAP` and `GL_DECR_WRAP` |
| `GL_OES_stencil8` | yes | ES 1.1 | answered: `GL_STENCIL_INDEX8` renderbuffers |
| `GL_OES_texture_float` | yes | ES 2.0 | answered, and now `GL_RGB` of floats too, widened to four channels where it was refused |
| `GL_OES_texture_half_float` | yes | ES 2.0 | answered, `GL_RGB` likewise |
| `GL_OES_texture_half_float_linear` | yes | ES 2.0 | answered: Metal filters RGBA16Float |
| `GL_OES_texture_mirrored_repeat` | yes | ES 1.1 | before |
| `GL_OES_vertex_array_object` | yes | both | answered for ES 2.0; now for ES 1.1 as well, where an object keeps the client arrays' switches with the pointers (`FixedFunction::vaos`) |
| `GL_EXT_blend_minmax` | yes | both | now: `GL_MIN_EXT` and `GL_MAX_EXT` are Metal's min and max |
| `GL_EXT_color_buffer_half_float` | no | ES 2.0 | half-float renderbuffers are not made (every colour renderbuffer is RGBA8), and `glReadPixels` reads RGBA8 alone where a half-float buffer's read format is RGBA and `GL_HALF_FLOAT_OES`. Metal can draw into RGBA16Float |
| `GL_EXT_debug_label` | yes | both | now: a label is kept and read back, where it was the empty one |
| `GL_EXT_debug_marker` | yes | both | answered: the markers go nowhere, as there is no capture tool to show them |
| `GL_EXT_discard_framebuffer` | yes | both | before |
| `GL_EXT_draw_instanced` | yes | ES 2.0 | since: see [Instances, fences and queries](#instances-fences-and-queries). `gl_InstanceIDEXT` is Metal's `[[instance_id]]`, and the macro `GL_EXT_draw_instanced` is defined |
| `GL_EXT_instanced_arrays` | yes | ES 2.0 | since: an array with a divisor is gathered a row an instance |
| `GL_EXT_map_buffer_range` | yes | both | answered |
| `GL_EXT_occlusion_query_boolean` | yes | ES 2.0 | since: Metal's visibility results |
| `GL_EXT_pvrtc_sRGB` | no | ES 2.0 | no compressed sRGB format is taken: `glCompressedTexImage2D` and the decoder it falls back on know the four plain PVRTC formats. Metal has the `_sRGB` PVRTC formats |
| `GL_EXT_read_format_bgra` | yes | both | answered as the device answered: the read format of a framebuffer is RGBA and `GL_UNSIGNED_BYTE`, and a `GL_BGRA_EXT` readback is `GL_INVALID_ENUM` there as on the device (`fw.gles.errors` `readPixels.bgra`) |
| `GL_EXT_separate_shader_objects` | no | ES 2.0 | the translator translates a linked pair; a pipeline of programs linked apart would have to be translated by the pipeline, which is the translator's design changed. Large |
| `GL_EXT_shader_framebuffer_fetch` | yes, where the GPU reads its attachment | ES 2.0 | now: `gl_LastFragData[0]` is Metal's `[[color(0)]]` (programmable blending), and only a program that reads it takes it |
| `GL_EXT_shader_texture_lod` | yes | ES 2.0 | answered: see above |
| `GL_EXT_shadow_samplers` | yes | ES 2.0 | answered: `sampler2DShadow` and `shadow2DEXT`/`shadow2DProjEXT` compare with `GL_LEQUAL`, the default; a `GL_TEXTURE_COMPARE_FUNC_EXT` other than that is accepted and not applied |
| `GL_EXT_sRGB` | yes | ES 2.0 | now: `GL_SRGB_EXT` and `GL_SRGB_ALPHA_EXT` textures, `GL_SRGB8_ALPHA8_EXT` renderbuffers and storage are RGBA8Unorm_sRGB, sampled decoded and drawn into encoded, and `GL_FRAMEBUFFER_ATTACHMENT_COLOR_ENCODING_EXT` says which; `glCopyTexSubImage2D` into one is still refused, as into any texture that is not RGBA8 |
| `GL_EXT_texture_filter_anisotropic` | yes | both | before; now the anisotropy is given to the sampler, up to the 2 the limit says, where it was dropped |
| `GL_EXT_texture_lod_bias` | no | ES 1.1 | the bias a unit's environment sets (`GL_TEXTURE_FILTER_CONTROL_EXT`) would have to reach the fixed-function shaders' samples, which have no such input. Metal samples with a bias |
| `GL_EXT_texture_rg` | yes | ES 2.0 | now: `GL_RED_EXT` and `GL_RG_EXT` textures of bytes, halves and floats, `GL_R8_EXT` and `GL_RG8_EXT` renderbuffers, drawn into and read back as (r, 0, 0, 1) and (r, g, 0, 1) |
| `GL_EXT_texture_storage` | yes | both | answered: `glTexStorage2DEXT`, with the float and two-channel sized formats and the four plain PVRTC ones, of a cube map all six faces, and no new image after it, as an iPhone 5 answered (`fw.gles.storage.*`) |
| `GL_APPLE_clip_distance` | no | ES 2.0 | the translator has no `gl_ClipDistance` and the backend no `GL_CLIP_DISTANCEi_APPLE` switches. Metal has `[[clip_distance]]` |
| `GL_APPLE_color_buffer_packed_float` | no | ES 2.0 | no R11F_G11F_B10F or RGB9_E5 renderbuffer is made, and which of the two a GPU draws into was not measured |
| `GL_APPLE_copy_texture_levels` | no | both | `glCopyTextureLevelsAPPLE` is declined on the Metal arm (`es3.mm`). A blit can copy levels; which level of the destination each source level goes to is the specification's, which was not at hand |
| `GL_APPLE_framebuffer_multisample` | yes | both | before |
| `GL_APPLE_rgb_422` | no | ES 2.0 | no 4:2:2 format is made. Metal's GBGR422 and BGRG422 might be it, which only a device could say |
| `GL_APPLE_sync` | yes | ES 2.0 | since: a fence is the command buffers begun before it |
| `GL_APPLE_texture_2D_limited_npot` | yes | ES 1.1 | before |
| `GL_APPLE_texture_format_BGRA8888` | yes | both | answered |
| `GL_APPLE_texture_max_level` | yes | both | now: `GL_TEXTURE_MAX_LEVEL_APPLE` is the sampler's last level, and read back |
| `GL_APPLE_texture_packed_float` | no | ES 2.0 | no R11F_G11F_B10F or RGB9_E5 texture is made |
| `GL_IMG_read_format` | yes | both | answered as `GL_EXT_read_format_bgra` is |
| `GL_IMG_texture_compression_pvrtc` | yes | both | before |

### Instances, fences and queries

Four of the names in that list were left out until they were answered, and a
guest that never looked at the list met them all the same: the entry points
are symbols of the framework, and a drawing thread that calls
`glFenceSyncAPPLE` without asking first stopped the program there. The bridge
sent the APPLE and EXT spellings on to ES 3.0's names (`kSameAs`), and twelve
of those had no arm. They have now, on both backends, and
`check_every_gl_function_of_the_sdk_is_answered` holds the bridge to the whole
of the SDK's `ES2/gl.h` and `ES3/gl.h`. An ES 3.0 *context* is still refused on
Metal, and what only one of those can reach is still declined there: transform
feedback, uniform blocks, samplers, integer attributes, 3D textures.

**Fences.** A fence is signalled when everything issued before it has run.
Every command buffer is numbered where it is begun, the open one included, and
says when it has finished (`GpuWork`, `core/include/ios32/gpu_work.h`); a fence
is the number of the last one begun, signalled when none up to it is
unfinished.

- `glClientWaitSync` with no time, and no `GL_SYNC_FLUSH_COMMANDS_BIT`, looks
  and changes nothing, so a fence in a frame nobody has handed over stays
  unsignalled. One that waits hands the frame over whether or not it was asked
  to, where GL would let it wait for ever.
- It waits with nothing held. Neither the renderer's lock nor the bridge's
  section nor the guest's turn is this thread's while it does
  (`OutsideTheRenderer`, `OutsideTheBridge`), so the other guest threads run
  and draw, and may delete the fence that is waited for. `glFinish` still
  waits with all of them, as it did.
- `glWaitSync` does nothing: there is one queue, and it runs what is committed
  in order. `GL_MAX_SERVER_WAIT_TIMEOUT` is 0.
- The guest's `GLsync` is the address of a word of its own heap
  (`GlesBridge::syncs_`), because neither backend's fits in 32 bits. The time
  is two words where they come, low then high, as every 64-bit argument of the
  guest's ABI is.

**Instances.** The vertex gather widens a draw's attributes to floats in one
buffer, a row a vertex. An array with a divisor goes into a second, a row an
instance, with the element each instance reads settled there, so a pipeline
depends on which attributes step with the instance and not on by how many. A
draw that is not instanced reads the first element of such an array.
A matrix an instance is an array and a divisor for each column, whether the
shader declares it as a matrix or as vectors. `gl_InstanceID` is not read,
because no ES 3.0 shader is.

**Queries.** Whether anything drawn between `glBeginQuery` and `glEndQuery` was
seen. Metal counts for an encoder at a time, into a buffer the render pass was
opened with, so each pass a query lasts through writes a word of its own and
the answer is yes if any did (`countSamples`, `core/src/metal_gl/draw.mm`). No
pass has such a buffer until the guest first begins a query; the pass that is
open then is ended and opened again with what it drew kept. A clear done as a
draw is not counted. The answer is exact for
`GL_ANY_SAMPLES_PASSED_CONSERVATIVE` too. Asking whether it is there hands the
frame over, since GL promises that asking ends; asking for the answer itself
waits as a fence does.

`tools/metal_gl_check.mm` runs all of it on a Mac's GPU. m32run has no Metal,
so the renderer and the bridge's GL half are compiled for the tool as they are
for iOS, over the iOS SDK's GL headers and the few UIKit declarations they name
(`tools/metal_gl_host`), and called by name with a guest's registers, stack and
memory. It has no layer to present to, and draws into textures. `metal_gl_check
lights` draws under ES 1.1's own lighting the same way: how bright a square is
for a normal, a modelview and a light.

The GPU can give up on a command buffer: it took too long, there was no memory for
it, or the app was in the background. What it was to draw or count is missing, and
GL has no word for that. A fence it was to signal is signalled all the same and a
query it was to answer saw nothing. The log says `the GPU gave up on a command
buffer`, with how many so far and Metal's reason, each time their number has
doubled (`noteIfGivenUp`, `core/src/metal_gl/state_census.mm`). The suite runs
`metal_gl_check` again where it said so, twice at the most, because such a run
says nothing about the renderer.

`glReadPixels` and `glCopyTexSubImage2D` read the framebuffer's texture
through `ios32::readTextureRegion` (`core/include/ios32/metal_texture_read.h`):
one `getBytes` for a texture the CPU shares, which is every one on a phone,
and a blit into a shared buffer for any other, which is every one on the iOS
simulator -- where `getBytes` had answered zeroes for each readback, a clear's
colour included. The blit's command buffer is the renderer's like any other,
and the launcher's GPU readout counts it (`noteGpuTimeOf`, handed to the
function for its commit).
