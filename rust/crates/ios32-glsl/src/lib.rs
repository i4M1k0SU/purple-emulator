//! GLSL ES 1.00 to Metal Shading Language.
//!
//! This translates a *linked program*, not a shader, and that is the whole design. OpenGL ES lets
//! the two stages be compiled apart and only checks that they agree at link time; Metal has no link
//! step at all, so the varyings have to be a single struct that both entry points name, the uniforms
//! of both stages have to share one buffer at one set of offsets, and the attribute numbering has to
//! be decided before either function is written. None of that can be settled while looking at one
//! shader.
//!
//! Three differences between the languages do real work below:
//!
//!   * Metal has no link step. The varyings have to be one struct both entry points agree on, so
//!     they are collected from both stages before either is emitted.
//!   * Metal has no loose uniforms. Every uniform from both stages goes into one buffer, and the
//!     byte offsets computed here are what glUniform4fv writes to, so they have to match Metal's own
//!     struct layout exactly.
//!   * Metal has no global variables that a free function can reach. A helper function that reads
//!     a uniform has to be handed it, so the globals each function touches are collected
//!     transitively and turned into parameters.
//!
//! Written from the C++ translator that was `core/src/glsl_msl.cpp`, and held to it byte for byte --
//! the translation, the reflection and the words of every refusal -- while both stood; `m32run
//! --glsl-frozen` holds this one to what both answered. A source and a name are bytes here and never
//! `str`: a shader is whatever the guest
//! handed glShaderSource. The C library's classes of character are the "C" locale's.
//!
//! Nothing here is `unsafe`, and nothing is kept between two translations. The library is linked
//! with `panic = "abort"`, so nothing in it may panic on a source: no index and no slice is taken
//! that is not asked for with `get`, nothing is unwrapped, and arithmetic on what a source says
//! wraps as the C++'s did.
#![forbid(unsafe_code)]
#![cfg_attr(
    not(test),
    deny(clippy::indexing_slicing, clippy::unwrap_used, clippy::expect_used, clippy::panic, clippy::unreachable)
)]

mod ast;
mod declare;
mod emit;
mod entry;
mod flatten;
mod fold;
mod functions;
mod lex;
mod link;
mod parse;
mod prelude;
mod preprocess;
mod reflect;
mod stage;
#[cfg(test)]
mod tests;
mod text;
mod types;
mod usage;
mod walk;

use std::collections::BTreeMap;

use ast::{Shader, Storage};
use emit::Found;
use parse::Parser;
use preprocess::{Preprocessor, with_line_feeds};
pub use stage::{PerStage, Stage};
use text::{GlslError, R, cat, fail, find_byte, span};
use types::Type;

/// A vertex attribute, as the vertex descriptor and glVertexAttribPointer see it.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Attribute {
    pub name: Vec<u8>,
    /// The GL attribute location, a matrix's first -- honouring glBindAttribLocation when the guest
    /// called it, and assigned in declaration order otherwise. -1 for one the vertex stage does not
    /// read that was left out to make room for the ones it does.
    pub index: i32,
    /// Component count of the declared type, all of a matrix's.
    pub components: i32,
    /// How many locations in a row it takes: one for each column of a matrix, and otherwise one.
    pub locations: i32,
    /// Whether the vertex stage reads it.
    pub active: bool,
}

/// One uniform, resolved to a byte range in the single uniform buffer, or for a sampler to its slot.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Uniform {
    /// The name GL knows it by, without the "[0]" an array is listed with. A member of a struct
    /// uniform is one of these for each element of the arrays the struct is in.
    pub name: Vec<u8>,
    /// Whether it was declared as an array, of one or of more.
    pub array: bool,
    /// How many elements it was declared with, and is held as: one, for what is not an array.
    pub array_len: i32,
    /// How many of those GL lists it with: up to the last a constant index reads, and all of them
    /// where an index is not a constant. None, of a uniform nothing reads.
    pub listed: i32,
    pub kind: UniformKind,
    /// Whether each stage's code reads it -- or, of a struct, any member of it in that element --
    /// which is what makes GL list it.
    pub read_by: PerStage<bool>,
}

/// Where a uniform's value is kept: in the uniform buffer, or as a texture bound at a slot.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum UniformKind {
    Value {
        /// Byte offset into the uniform buffer.
        offset: u32,
        /// Bytes occupied, including array elements.
        size: u32,
        /// 1, 2, 3, 4, or 16 for mat4 / 9 for mat3.
        components: i32,
        matrix: bool,
        /// Whether glUniform*i sets it.
        integer: bool,
        /// Whether it is a bool or a vector of them, which is kept as integers and which
        /// glUniform*f sets as well.
        boolean: bool,
    },
    Sampler {
        texture: Texture,
        /// The Metal texture and sampler slot; an array's first, with the rest in a row after it.
        slot: i32,
        /// A bit for each element of a sampler array that something reads; bit 0 for a sampler that
        /// is not an array.
        elements: u32,
    },
}

/// What a sampler samples.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Texture {
    Flat,
    Cube,
    /// A depth texture read through a comparison.
    Shadow,
}

/// What the GL state machine needs to know of a program. Of a pair that was refused it is as far
/// as the translation got.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Reflection {
    pub attributes: Vec<Attribute>,
    pub uniforms: Vec<Uniform>,
    pub uniform_size: u32,
    pub sampler_count: i32,
    /// True when the fragment stage can kill a pixel.
    pub uses_discard: bool,
    /// True when the fragment stage takes, at fragment buffer one, a float that is non-zero when the
    /// target is a texture: it does when it reads gl_PointCoord or takes dFdy, both of which are
    /// turned over on the drawable. The name is the first of the two.
    pub uses_point_coord: bool,
    /// True when a varying has one value a primitive, its first vertex's.
    pub uses_flat: bool,
    /// Varyings the fragment shader reads that the vertex shader never declares, which is a program
    /// OpenGL ES refuses to link.
    pub unwritten_varyings: Vec<Vec<u8>>,
}

/// A translated pair.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Program {
    /// One MSL source holding both entry points, ios32_vs and ios32_fs -- or, for a pair that is
    /// refused, why: the words a guest reads as its link log.
    pub msl: Result<Vec<u8>, Vec<u8>>,
    pub reflection: Reflection,
}

/// Translates a vertex and a fragment shader as one program. `bound_attribs` carries the
/// glBindAttribLocation calls the guest made before linking; names not in it are numbered around
/// whatever it fixes, and a program whose attributes do not fit GL's sixteen locations is refused.
pub fn translate(vertex_src: &[u8], fragment_src: &[u8], bound_attribs: &BTreeMap<Vec<u8>, i32>) -> Program {
    // Filled as the translation goes and kept when it stops: what a refused pair had got to is
    // part of what it answers, and is in the record `m32run --glsl-frozen` holds it to.
    let mut reflection = Reflection::default();
    let mut found = Found::default();
    let sources = PerStage { vertex: vertex_src, fragment: fragment_src };
    let msl = translate_into(&mut reflection, &mut found, sources, bound_attribs);
    reflection.uses_discard = found.uses_discard;
    // Whether the program takes the target's orientation at fragment buffer one, which it does to
    // turn gl_PointCoord over and to give dFdy its sign. See the entry point.
    reflection.uses_point_coord = found.uses_point_coord || found.uses_dfdy;
    // The C++ carried its refusal as a C string, which ends at the first NUL of a source that has
    // one in what is quoted.
    let msl = msl
        .map_err(|GlslError(message)| span(&message, 0, find_byte(&message, 0, 0).unwrap_or(message.len())).to_vec());
    Program { msl, reflection }
}

/// One stage's source as the shader it declares: preprocessed, parsed, and with what the uniform
/// buffer and the bindings cannot hold whole spread into what they can.
fn read_shader(src: &[u8], stage: Stage) -> R<Shader> {
    let lines = with_line_feeds(src);
    let text = Preprocessor::new(&lines).run()?;
    let mut shader = Parser::new(lex::lex(&text)?, stage).parse()?;
    usage::note_what_is_read(&mut shader)?;
    flatten::flatten_struct_uniforms(&mut shader, stage)?;
    flatten::flatten_sampler_arrays(&mut shader, stage)?;
    // A struct is a value inside the shader and nothing more: what crosses into or out of it is
    // laid out by this translator, member by member, and a struct is not one of the shapes it
    // knows. A uniform's members are spread into uniforms of their own just above.
    for g in &shader.globals {
        if g.storage != Storage::Plain && g.storage != Storage::Const && matches!(g.ty, Type::Struct(_)) {
            return fail(cat!(
                stage.name(),
                " shader: '",
                g.name,
                "' is a ",
                g.ty,
                "; a uniform, attribute or varying of a struct type is not supported"
            ));
        }
    }
    Ok(shader)
}

/// The translation, a step at a time. Each step can refuse the pair, and the order they are taken
/// in is the order a pair wrong in two ways is refused in.
fn translate_into(
    reflection: &mut Reflection,
    found: &mut Found,
    sources: PerStage<&[u8]>,
    bound_attribs: &BTreeMap<Vec<u8>, i32>,
) -> R<Vec<u8>> {
    // Each stage's structs go with it: the parser reads its own, and every spelling of a type from
    // here on is handed the stage's. See `Structs`.
    let shaders = PerStage {
        vertex: read_shader(sources.vertex, Stage::Vertex)?,
        fragment: read_shader(sources.fragment, Stage::Fragment)?,
    };
    for stage in Stage::BOTH {
        if shaders[stage].main().is_none() {
            return fail(match stage {
                Stage::Vertex => cat!("the vertex shader has no main()"),
                Stage::Fragment => cat!("the fragment shader has no main()"),
            });
        }
    }

    let linked = link::link(&shaders)?;
    reflection.uses_flat = linked.varyings.iter().any(|g| g.flat);
    reflect::number_attributes(&linked, bound_attribs, reflection)?;
    let layout = reflect::lay_out(&linked, reflection)?;
    reflect::mark_read(&linked, &layout, reflection);

    let mut out = prelude::PRELUDE.to_vec();
    declare::uniform_buffer(&linked, &mut out);
    let arrays = declare::vertex_input(&linked, &reflection.attributes, &mut out)?;
    declare::varyings(&linked, &mut out)?;
    let boundary = declare::boundary(&linked, &mut out)?;
    declare::structs(&linked, &mut out)?;
    declare::arrays_by_value(&linked, &mut out);
    declare::constants(&linked, found, &mut out)?;
    out.extend_from_slice(&linked.functions(found, Stage::Vertex)?.text);
    let fragment = linked.functions(found, Stage::Fragment)?;
    out.extend_from_slice(&fragment.text);

    // What the fragment shader's main() reads and the vertex shader never declares. Walked in
    // declaration order rather than the set's, so the message reads the way the shader does.
    let unwritten = |name: &Vec<u8>| !linked.vertex_varyings.contains(name) && fragment.main_names.contains(name);
    reflection
        .unwritten_varyings
        .extend(linked.varyings.iter().map(|g| &g.name).filter(|name| unwritten(name)).cloned());

    entry::entry_points(&linked, &layout, &arrays, &boundary, found, &mut out)?;
    Ok(out)
}
