//! The declarations at the top of the program: the structs the entry points and the shaders' own
//! functions are written against, and the constants.

use crate::Attribute;
use crate::ast::dimension;
use crate::emit::{Emitter, Found, Pass};
use crate::flatten::check_spread;
use crate::link::Linked;
use crate::reflect::align_up;
use crate::stage::Stage;
use crate::text::{R, cat, fail};
use crate::types::msl_safe;

/// `Ios32Uniforms`: every uniform of both stages that is a value, in the one buffer.
pub(crate) fn uniform_buffer(linked: &Linked, out: &mut Vec<u8>) {
    out.extend_from_slice(b"\nstruct Ios32Uniforms {\n");
    let mut cursor = 0u32;
    let mut pad = 0i32;
    for g in &linked.uniforms {
        if g.ty.is_sampler() {
            continue;
        }
        let Some(ti) = g.ty.stored_info() else { continue };
        let want = align_up(cursor, ti.align);
        // Metal's own rules put the member here anyway; the explicit padding is what makes that
        // visible and testable rather than assumed.
        if want != cursor {
            out.extend_from_slice(&cat!("    char _pad", pad, "[", want.wrapping_sub(cursor), "];\n"));
            pad += 1;
            cursor = want;
        }
        out.extend_from_slice(&cat!("    ", ti.msl, " ", msl_safe(&g.name), dimension(g.array), ";\n"));
        cursor = cursor.wrapping_add(align_up(ti.size, ti.align).wrapping_mul(g.count() as u32));
    }
    if cursor == 0 {
        out.extend_from_slice(b"    float _unused;\n");
    }
    out.extend_from_slice(b"};\n");
}

/// `Ios32VertexIn`: the attributes, each at the location it was numbered.
///
/// The attributes are the link's, numbered: one of the reflection's for each, in the same order.
pub(crate) fn vertex_input(linked: &Linked, attributes: &[Attribute], out: &mut Vec<u8>) -> R<()> {
    let structs = linked.structs(Stage::Vertex);
    out.extend_from_slice(b"\nstruct Ios32VertexIn {\n");
    for (g, a) in linked.attributes.iter().zip(attributes) {
        let ty = structs.msl_type(&g.ty)?;
        out.extend_from_slice(&cat!("    ", ty, " ", msl_safe(&a.name), " [[attribute(", a.index, ")]];\n"));
    }
    if attributes.is_empty() {
        out.extend_from_slice(b"    float _unused [[attribute(0)]];\n");
    }
    out.extend_from_slice(b"};\n");
    Ok(())
}

/// `Ios32Varying`: what the vertex stage writes and the fragment stage reads, as the shaders see
/// it.
pub(crate) fn varyings(linked: &Linked, out: &mut Vec<u8>) -> R<()> {
    let structs = linked.structs(Stage::Vertex);
    out.extend_from_slice(b"\nstruct Ios32Varying {\n    float4 position [[position]];\n");
    // Declared whether or not the shader writes gl_PointSize. A vertex stage with no [[point_size]]
    // leaves the size of a GL_POINTS primitive undefined in Metal, where GL fixes it at 1: a
    // guest's one-pixel points came out as squares hundreds of pixels wide. The attribute is
    // ignored for every other primitive, so it costs nothing to carry.
    out.extend_from_slice(b"    float point_size [[point_size]];\n");
    for g in &linked.varyings {
        // An array varying is an array here, in the struct the shaders see -- one library's blur
        // writes `blurCoordinates[i]` in a loop, which no literal member name can answer -- and the
        // stages hand each other the IO struct below instead, where it is one member per element:
        // MSL will not have an array in the struct a vertex stage returns or a fragment stage takes
        // as [[stage_in]].
        let ty = structs.msl_type(&g.ty)?;
        out.extend_from_slice(&cat!("    ", ty, " ", msl_safe(&g.name), dimension(g.array), ";\n"));
    }
    out.extend_from_slice(b"};\n\n");
    Ok(())
}

/// What the vertex entry point returns and the fragment entry point is handed.
pub(crate) enum Boundary {
    /// `Ios32Varying` itself: nothing in it is a shape MSL refuses between stages.
    Whole,
    /// `Ios32VaryingIO`, with a matrix as a member per column and an array as a member per
    /// element, and the statements that copy the one struct into the other on each side.
    Split { to_io: Vec<u8>, from_io: Vec<u8> },
}

impl Boundary {
    pub(crate) fn struct_name(&self) -> &'static str {
        match self {
            Boundary::Whole => "Ios32Varying",
            Boundary::Split { .. } => "Ios32VaryingIO",
        }
    }
}

/// Decides what crosses between the stages, and declares `Ios32VaryingIO` where it is not the
/// varyings as they stand.
///
/// A matrix varying is what MSL will not have in the struct a vertex stage returns: "invalid
/// return type for vertex function", because a matrix is an array of columns. Nor will it have an
/// array there. The shaders go on using `Ios32Varying`, matrices and arrays whole; the stages hand
/// each other the IO struct instead, and the entry points convert.
pub(crate) fn boundary(linked: &Linked, out: &mut Vec<u8>) -> R<Boundary> {
    let structs = linked.structs(Stage::Vertex);
    let mut split = false;
    for g in &linked.varyings {
        match (g.ty.columns(), g.array) {
            (None, None) => {}
            (None, Some(_)) | (Some(_), None) => split = true,
            (Some(_), Some(_)) => return fail(cat!("varying '", g.name, "' is an array of matrices")),
        }
    }
    if !split {
        return Ok(Boundary::Whole);
    }
    out.extend_from_slice(
        b"struct Ios32VaryingIO {\n    float4 position [[position]];\n    float point_size [[point_size]];\n",
    );
    let mut to_io =
        b"    Ios32VaryingIO _io;\n    _io.position = _out.position;\n    _io.point_size = _out.point_size;\n".to_vec();
    let mut from_io =
        b"    Ios32Varying _in;\n    _in.position = _io.position;\n    _in.point_size = _io.point_size;\n".to_vec();
    for g in &linked.varyings {
        let nm = msl_safe(&g.name);
        if let Some(cols) = g.ty.columns() {
            let cols = cols.count();
            let col = cat!("float", cols);
            let mut whole = cat!(structs.msl_type(&g.ty)?, "(");
            for c in 0..cols {
                let m = cat!(nm, "_c", c);
                out.extend_from_slice(&cat!("    ", col, " ", m, ";\n"));
                to_io.extend_from_slice(&cat!("    _io.", m, " = _out.", nm, "[", c, "];\n"));
                whole.extend_from_slice(&cat!(if c != 0 { ", " } else { "" }, "_io.", m));
            }
            from_io.extend_from_slice(&cat!("    _in.", nm, " = ", whole, ");\n"));
        } else if let Some(elements) = g.array {
            check_spread(&g.name, elements)?;
            for i in 0..elements {
                let m = cat!(nm, "_", i);
                let el = cat!(nm, "[", i, "]");
                out.extend_from_slice(&cat!("    ", structs.msl_type(&g.ty)?, " ", m, ";\n"));
                to_io.extend_from_slice(&cat!("    _io.", m, " = _out.", el, ";\n"));
                from_io.extend_from_slice(&cat!("    _in.", el, " = _io.", m, ";\n"));
            }
        } else {
            out.extend_from_slice(&cat!("    ", structs.msl_type(&g.ty)?, " ", nm, ";\n"));
            to_io.extend_from_slice(&cat!("    _io.", nm, " = _out.", nm, ";\n"));
            from_io.extend_from_slice(&cat!("    _in.", nm, " = _io.", nm, ";\n"));
        }
    }
    out.extend_from_slice(b"};\n\n");
    Ok(Boundary::Split { to_io, from_io })
}

/// The structs each stage declared, in the order it declared them -- a member can be of a struct
/// declared above it -- and spelled for that stage.
pub(crate) fn structs(linked: &Linked, out: &mut Vec<u8>) -> R<()> {
    for stage in Stage::BOTH {
        let structs = linked.structs(stage);
        for d in structs.list {
            out.extend_from_slice(&cat!("\nstruct ", structs.struct_spelling(&d.name), " {\n"));
            for m in &d.members {
                let ty = structs.msl_type(&m.ty)?;
                out.extend_from_slice(&cat!("    ", ty, " ", msl_safe(&m.name), dimension(m.array), ";\n"));
            }
            out.extend_from_slice(b"};\n");
        }
    }
    Ok(())
}

/// The constants, after the structs because one may be of a struct type, and each spelled for the
/// stage that declared it. A `constant` global is the one address space an MSL free function can
/// reach without being handed a reference.
pub(crate) fn constants(linked: &Linked, found: &mut Found, out: &mut Vec<u8>) -> R<()> {
    if linked.constants.is_empty() {
        return Ok(());
    }
    out.push(b'\n');
    for &(g, stage) in &linked.constants {
        let Some(init) = &g.init else { continue };
        let structs = linked.structs(stage);
        let symbols = &linked.symbols[stage];
        let spelling = symbols.get(&g.name).and_then(|sym| sym.spelling.clone()).unwrap_or_else(|| msl_safe(&g.name));
        let ty = structs.msl_type(&g.ty)?;
        let value = Emitter::new(found, symbols, structs, Pass::Constant).expr(init)?;
        out.extend_from_slice(&cat!("constant ", ty, " ", spelling, dimension(g.array), " = ", value, ";\n"));
    }
    out.push(b'\n');
    Ok(())
}
