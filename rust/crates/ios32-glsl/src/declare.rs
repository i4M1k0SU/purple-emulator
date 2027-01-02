//! The declarations at the top of the program: the structs the entry points and the shaders' own
//! functions are written against, and the constants.

use std::collections::BTreeMap;

use crate::Attribute;
use crate::ast::{Global, Passing, StructDef, dimension};
use crate::emit::{Emitter, Found, Pass};
use crate::flatten::check_spread;
use crate::link::Linked;
use crate::reflect::align_up;
use crate::stage::Stage;
use crate::text::{Names, R, cat, fail};
use crate::types::{Structs, Type, msl_safe};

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

/// What the vertex entry point is handed of the vertex arrays.
pub(crate) enum Arrays {
    /// `Ios32VertexIn` itself: every attribute is at a location of its own.
    Whole,
    /// `Ios32VertexArrays`, with a member for each location, and the statements that make
    /// `Ios32VertexIn` of it.
    Split { from_arrays: Vec<u8> },
}

impl Arrays {
    pub(crate) fn struct_name(&self) -> &'static str {
        match self {
            Arrays::Whole => "Ios32VertexIn",
            Arrays::Split { .. } => "Ios32VertexArrays",
        }
    }
}

/// `Ios32VertexIn`: the attributes as the shader reads them, each at the location it was numbered.
///
/// A matrix is what MSL will not have at a location ("not valid for attribute 'attribute'"), where
/// GL gives it one for each column; nor will it have two members at one, which GL allows two names
/// the guest bound there. With either the arrays come in a location at a time, in a struct of their
/// own, as wide as the widest thing read there, and the attributes are made of them.
///
/// The attributes are the link's, numbered: one of the reflection's for each, in the same order.
pub(crate) fn vertex_input(linked: &Linked, attributes: &[Attribute], out: &mut Vec<u8>) -> R<Arrays> {
    let structs = linked.structs(Stage::Vertex);
    // One with no location is not in it: nothing reads it. See `reflect::number_attributes`.
    let placed: Vec<_> = linked.attributes.iter().zip(attributes).filter(|(_, a)| a.index >= 0).collect();
    let mut widths: BTreeMap<i32, i32> = BTreeMap::new();
    for (_, a) in &placed {
        for at in a.index..a.index.wrapping_add(a.locations) {
            let width = widths.entry(at).or_default();
            *width = (*width).max(a.components / a.locations.max(1));
        }
    }
    let split = widths.len() < placed.len() || placed.iter().any(|(_, a)| a.locations > 1);
    out.extend_from_slice(b"\nstruct Ios32VertexIn {\n");
    for (g, a) in &placed {
        out.extend_from_slice(&cat!("    ", structs.msl_type(&g.ty)?, " ", msl_safe(&a.name)));
        if !split {
            out.extend_from_slice(&cat!(" [[attribute(", a.index, ")]]"));
        }
        out.extend_from_slice(b";\n");
    }
    if placed.is_empty() {
        out.extend_from_slice(b"    float _unused [[attribute(0)]];\n");
    }
    out.extend_from_slice(b"};\n");
    if !split {
        return Ok(Arrays::Whole);
    }
    out.extend_from_slice(b"\nstruct Ios32VertexArrays {\n");
    for (at, &width) in &widths {
        let ty = if width == 1 { cat!("float") } else { cat!("float", width) };
        out.extend_from_slice(&cat!("    ", ty, " a", at, " [[attribute(", at, ")]];\n"));
    }
    out.extend_from_slice(b"};\n");
    let mut from_arrays = b"    Ios32VertexIn _in;\n".to_vec();
    for (g, a) in &placed {
        let width = a.components / a.locations.max(1);
        let mut columns = Vec::new();
        for at in a.index..a.index.wrapping_add(a.locations) {
            // As much of the location as this attribute reads.
            let part = match width {
                _ if widths.get(&at) == Some(&width) => "",
                1 => ".x",
                2 => ".xy",
                _ => ".xyz",
            };
            columns.extend_from_slice(&cat!(if at == a.index { "" } else { ", " }, "_arrays.a", at, part));
        }
        let made = cat!(structs.msl_type(&g.ty)?, "(", columns, ")");
        from_arrays.extend_from_slice(&cat!("    _in.", msl_safe(&a.name), " = ", made, ";\n"));
    }
    Ok(Arrays::Split { from_arrays })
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
        out.extend_from_slice(&cat!("    ", ty, " ", msl_safe(&g.name), dimension(g.array), interpolated(g), ";\n"));
    }
    out.extend_from_slice(b"};\n\n");
    Ok(())
}

/// How a varying crosses a primitive, where it is not by interpolation.
fn interpolated(g: &Global) -> &'static str {
    if g.flat { " [[flat]]" } else { "" }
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
                out.extend_from_slice(&cat!("    ", col, " ", m, interpolated(g), ";\n"));
                to_io.extend_from_slice(&cat!("    _io.", m, " = _out.", nm, "[", c, "];\n"));
                whole.extend_from_slice(&cat!(if c != 0 { ", " } else { "" }, "_io.", m));
            }
            from_io.extend_from_slice(&cat!("    _in.", nm, " = ", whole, ");\n"));
        } else if let Some(elements) = g.array {
            check_spread(&g.name, elements)?;
            for i in 0..elements {
                let m = cat!(nm, "_", i);
                let el = cat!(nm, "[", i, "]");
                out.extend_from_slice(&cat!("    ", structs.msl_type(&g.ty)?, " ", m, interpolated(g), ";\n"));
                to_io.extend_from_slice(&cat!("    _io.", m, " = _out.", el, ";\n"));
                from_io.extend_from_slice(&cat!("    _in.", el, " = _io.", m, ";\n"));
            }
        } else {
            out.extend_from_slice(&cat!("    ", structs.msl_type(&g.ty)?, " ", nm, interpolated(g), ";\n"));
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
                if m.ty.is_sampler() {
                    // A sampler travels as a pair; see `Emitter::sampler`.
                    out.extend_from_slice(&cat!("    sampler ", msl_safe(&m.name), "_smp", dimension(m.array), ";\n"));
                }
            }
            out.extend_from_slice(b"};\n");
            if linked.shaders[stage].compares {
                equality(&structs, d, out)?;
            }
        }
    }
    Ok(())
}

/// What `==` and `!=` come to for a struct: GLSL compares every member of the two, and MSL has no
/// `==` for one. The prelude's `ios32_eq` answers for the members. A struct with a sampler in it
/// is one GLSL does not compare.
fn equality(structs: &Structs, d: &StructDef, out: &mut Vec<u8>) -> R<()> {
    let mut seen = Names::new();
    let mut waiting = vec![d];
    while let Some(d) = waiting.pop() {
        for m in &d.members {
            match &m.ty {
                Type::Sampler(_) => return Ok(()),
                Type::Struct(name) if seen.insert(name.clone()) => waiting.extend(structs.find(name)),
                _ => {}
            }
        }
    }
    let name = structs.struct_spelling(&d.name);
    let mut each = Vec::new();
    for m in &d.members {
        let member = msl_safe(&m.name);
        check_spread(&m.name, m.array.unwrap_or(1))?;
        for i in 0..m.array.unwrap_or(1) {
            let at = if m.array.is_some() { cat!("[", i, "]") } else { Vec::new() };
            let and = if each.is_empty() { "" } else { " && " };
            each.extend_from_slice(&cat!(and, "ios32_eq(a.", member, at, ", b.", member, at, ")"));
        }
    }
    out.extend_from_slice(&cat!("inline bool ios32_eq(", name, " a, ", name, " b) { return ", each, "; }\n"));
    Ok(())
}

/// What an array is passed by value as, for a program with a function that takes one. GLSL hands a
/// function a copy of it, and in MSL a parameter of an array's type is a pointer into an address
/// space it does not name, which is refused.
pub(crate) fn arrays_by_value(linked: &Linked, out: &mut Vec<u8>) {
    let taken = Stage::BOTH
        .into_iter()
        .flat_map(|stage| &linked.shaders[stage].funcs)
        .flat_map(|f| &f.params)
        .any(|p| p.array.is_some() && p.passing == Passing::Value);
    if taken {
        out.extend_from_slice(ARRAYS);
    }
}

const ARRAYS: &[u8] = b"
template <typename T, int N> struct ios32_array { T v[N]; };
template <typename T, int N> inline ios32_array<T, N> ios32_copied(constant T (&a)[N]) {
    ios32_array<T, N> r;
    for (int i = 0; i < N; ++i) r.v[i] = a[i];
    return r;
}
template <typename T, int N> inline ios32_array<T, N> ios32_copied(thread T (&a)[N]) {
    ios32_array<T, N> r;
    for (int i = 0; i < N; ++i) r.v[i] = a[i];
    return r;
}
";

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
