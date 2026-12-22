//! The reflection: where each attribute and uniform of the linked program is, and which stage
//! reads it.
//!
//! Each step here writes into the `Reflection` it is handed as it goes, and what it has written
//! stays when a later declaration is refused: what a refused pair had got to is part of what the
//! translator answers.

use std::collections::{BTreeMap, BTreeSet};

use crate::ast::{Decl, Expr, ExprKind, ForInit, Global, Shader, Stmt};
use crate::flatten::sampler_element_name;
use crate::link::Linked;
use crate::stage::{PerStage, Stage};
use crate::text::{Map, Names, R, cat, fail, find_byte, span, tail};
use crate::types::{Sampler, Type};
use crate::{Attribute, Reflection, Uniform, UniformKind};

pub(crate) fn align_up(v: u32, a: u32) -> u32 {
    (v.wrapping_add(a).wrapping_sub(1) / a).wrapping_mul(a)
}

/// Numbers the attributes: glBindAttribLocation wins, and the rest fill in around what it fixed,
/// in the order they were declared.
pub(crate) fn number_attributes(
    linked: &Linked,
    bound_attribs: &BTreeMap<Vec<u8>, i32>,
    reflection: &mut Reflection,
) -> R<()> {
    let mut taken: BTreeSet<i32> =
        linked.attributes.iter().filter_map(|g| bound_attribs.get(&g.name).copied()).collect();
    let mut next = 0i32;
    for g in &linked.attributes {
        let index = match bound_attribs.get(&g.name) {
            Some(&bound) => bound,
            None => {
                while taken.contains(&next) {
                    next = next.wrapping_add(1);
                }
                taken.insert(next);
                next
            }
        };
        let Some(ti) = g.ty.info() else {
            return fail(cat!("attribute '", g.name, "' has type ", g.ty));
        };
        reflection.attributes.push(Attribute { name: g.name.clone(), index, components: ti.components, active: false });
    }
    Ok(())
}

/// A sampler array as the layout keeps it: the slot of its first element, and how many it has.
#[derive(Clone, Copy)]
struct SamplerArray {
    slot: i32,
    count: i32,
}

/// Where the uniforms went, as far as the text of the program has to know it.
pub(crate) struct Layout<'a> {
    /// Every sampler the entry points declare, and the Metal slot it is bound at. One per uniform,
    /// but for a sampler array, which is one uniform and a slot per element: by its elements, which
    /// the shader body names. Each is the declaration the link kept for its name, whichever stage
    /// it was in, and so of the type both stages read it as.
    pub(crate) sampler_slots: Vec<(&'a Global, i32)>,
    /// The sampler arrays, by the name the shader declared: GL knows an array as one uniform.
    sampler_arrays: Map<SamplerArray>,
}

/// Lays the uniforms out: a byte range of the one buffer for a value, by Metal's own struct rules
/// so that the offsets computed here are the offsets the GPU reads, and a slot for a sampler.
pub(crate) fn lay_out<'a>(linked: &Linked<'a>, reflection: &mut Reflection) -> R<Layout<'a>> {
    let (mut off, mut maxalign) = (0u32, 4u32);
    let mut next_slot = 0i32;
    let mut layout = Layout { sampler_slots: Vec::new(), sampler_arrays: Map::new() };
    for g in &linked.uniforms {
        let name = || g.gl_name.clone().unwrap_or_else(|| g.name.clone());
        if let Some(texture) = g.ty.sampler().map(Sampler::texture) {
            let Some(element) = &g.element else {
                let slot = next_slot;
                next_slot = next_slot.wrapping_add(1);
                layout.sampler_slots.push((g, slot));
                reflection.uniforms.push(Uniform {
                    name: name(),
                    array_len: g.count(),
                    kind: UniformKind::Sampler { texture, slot, elements: 1 },
                    read_by: PerStage::default(),
                });
                continue;
            };
            // An element of an array (see `flatten_sampler_arrays`). GL knows the array as one
            // uniform of N, whose elements glUniform1iv sets in a run, so the first element met
            // reserves N slots in a row and the rest find them there.
            let array = match layout.sampler_arrays.get(&element.array) {
                Some(&array) => array,
                None => {
                    let array = SamplerArray { slot: next_slot, count: element.count };
                    next_slot = next_slot.wrapping_add(element.count);
                    layout.sampler_arrays.insert(element.array.clone(), array);
                    reflection.uniforms.push(Uniform {
                        name: element.array.clone(),
                        array_len: element.count,
                        kind: UniformKind::Sampler { texture, slot: array.slot, elements: 0 },
                        read_by: PerStage::default(),
                    });
                    array
                }
            };
            if element.index >= array.count {
                return fail(cat!(
                    "the sampler array '",
                    element.array,
                    "' is declared with a different size in each shader"
                ));
            }
            layout.sampler_slots.push((g, array.slot.wrapping_add(element.index)));
            continue;
        }
        let Some(ti) = g.ty.stored_info() else {
            return fail(cat!("uniform '", g.name, "' has type ", g.ty));
        };
        // A bvec uniform is set with glUniform{2,3,4}iv, so it is stored as the ints those write
        // and read back as bools. An array of them has no single read to convert.
        if let Type::BVec(_) = g.ty
            && g.array.is_some()
        {
            return fail(cat!("uniform '", g.name, "' is an array of ", g.ty, ", which has no layout here"));
        }
        let stride = align_up(ti.size, ti.align);
        off = align_up(off, ti.align);
        // Counted in 64 bits and held to 32, which is what an offset and a size are to everybody
        // who reads them. A size is at least one (see `Parser::array_size`) and may be anything up
        // to the largest int, and 268435456 vec4s are four gigabytes: in 32 bits that came to no
        // bytes at all, the uniform after it was laid over it, and the buffer the backend made was
        // as long as the rest. A size below one did the same from the other side -- minus one vec4
        // was 4294967280 bytes, and the next uniform was laid sixteen bytes back, over the one
        // before. The rounding of the whole buffer to its widest member, sixteen bytes at most, is
        // counted here too.
        let size = u64::from(stride) * u64::from(g.count().unsigned_abs());
        let fits = u32::try_from(size)
            .ok()
            .filter(|size| off.checked_add(*size).and_then(|end| end.checked_next_multiple_of(16)).is_some());
        let Some(size) = fits else {
            return fail(cat!(
                "uniform '",
                g.name,
                "' ends past the 4294967295 bytes a uniform buffer's layout can count"
            ));
        };
        reflection.uniforms.push(Uniform {
            name: name(),
            array_len: g.count(),
            kind: UniformKind::Value {
                offset: off,
                size,
                components: ti.components,
                matrix: ti.matrix,
                integer: ti.integer,
            },
            read_by: PerStage::default(),
        });
        off += size;
        maxalign = maxalign.max(ti.align);
    }
    // Metal has sixteen sampler states to a stage, and the backend keeps its record of what is
    // bound in as many. An array is counted whole, read or not, because its elements' slots have to
    // be in a row.
    if next_slot > 16 {
        return fail(cat!(
            "the program declares ",
            next_slot,
            " samplers, counting each element of an array, and Metal binds sixteen"
        ));
    }
    reflection.sampler_count = next_slot;
    reflection.uniform_size = align_up(off, maxalign);
    Ok(layout)
}

/// The names a stage's code uses: every identifier and every callee, in its functions and in its
/// globals' initialisers.
fn names_used(shader: &Shader) -> Names {
    fn walk_e(e: &Expr, seen: &mut Names) {
        match &e.kind {
            ExprKind::Id(name) | ExprKind::Call { callee: name, .. } => {
                seen.insert(name.clone());
            }
            ExprKind::Num(_)
            | ExprKind::Paren(_)
            | ExprKind::Unary(..)
            | ExprKind::Post(..)
            | ExprKind::Binary(..)
            | ExprKind::Assign(..)
            | ExprKind::Cond(..)
            | ExprKind::Member(..)
            | ExprKind::Index(..)
            | ExprKind::Comma(..) => {}
        }
        for k in e.kids() {
            walk_e(k, seen);
        }
    }
    fn walk_decls(decls: &[Decl], seen: &mut Names) {
        for init in decls.iter().filter_map(|d| d.init.as_ref()) {
            walk_e(init, seen);
        }
    }
    fn walk_s(s: &Stmt, seen: &mut Names) {
        match s {
            Stmt::Expr(e) | Stmt::Return(Some(e)) => walk_e(e, seen),
            Stmt::Decl(decls) => walk_decls(decls, seen),
            Stmt::If { cond, then, otherwise } => {
                walk_e(cond, seen);
                walk_s(then, seen);
                if let Some(otherwise) = otherwise {
                    walk_s(otherwise, seen);
                }
            }
            Stmt::For(l) => {
                for e in [l.cond.as_ref(), l.step.as_ref()].into_iter().flatten() {
                    walk_e(e, seen);
                }
                match &l.init {
                    Some(ForInit::Expr(e)) => walk_e(e, seen),
                    Some(ForInit::Declare(decls)) => walk_decls(decls, seen),
                    None => {}
                }
                walk_s(&l.body, seen);
            }
            Stmt::While { cond, body } | Stmt::DoWhile { body, cond } => {
                walk_e(cond, seen);
                walk_s(body, seen);
            }
            Stmt::Block(body) => {
                for k in body {
                    walk_s(k, seen);
                }
            }
            Stmt::Return(None) | Stmt::Discard | Stmt::Break | Stmt::Continue => {}
        }
    }
    let mut seen = Names::new();
    for s in shader.funcs.iter().flat_map(|f| &f.body) {
        walk_s(s, &mut seen);
    }
    // And a global's initialiser, which is the stage's own code too: `vec4 tint = COLOR * 0.5;`
    // reads COLOR as surely as main does. A use is what makes a uniform active, and an inactive one
    // has no location.
    for init in shader.globals.iter().filter_map(|g| g.init.as_ref()) {
        walk_e(init, &mut seen);
    }
    seen
}

/// Marks which stage reads what, so the backend can skip a binding.
pub(crate) fn mark_read(linked: &Linked, layout: &Layout, reflection: &mut Reflection) {
    for stage in Stage::BOTH {
        let seen = names_used(&linked.shaders[stage]);
        for u in &mut reflection.uniforms {
            match &mut u.kind {
                // A sampler array is read an element at a time, and which ones is kept: an array
                // is active when any element is, and only the elements something reads are worth a
                // texture at a draw.
                UniformKind::Sampler { elements, .. } if layout.sampler_arrays.contains_key(&u.name) => {
                    for i in 0..u.array_len {
                        if !seen.contains(&sampler_element_name(&u.name, i)) {
                            continue;
                        }
                        *elements |= 1u32.wrapping_shl(i as u32);
                        u.read_by[stage] = true;
                    }
                }
                UniformKind::Sampler { .. } | UniformKind::Value { .. } => {
                    // A struct uniform's member is used by its own spelling, not by the
                    // `light.ambient` GL knows it as; see `flatten_struct_uniforms`.
                    let id = match find_byte(&u.name, b'.', 0) {
                        Some(dot) => cat!(span(&u.name, 0, dot), "__", tail(&u.name, dot + 1)),
                        None => u.name.clone(),
                    };
                    if seen.contains(&id) {
                        u.read_by[stage] = true;
                    }
                }
            }
        }
        // An attribute is the vertex stage's alone, and is active on the same terms: something in
        // the stage names it.
        if stage == Stage::Vertex {
            for a in &mut reflection.attributes {
                if seen.contains(&a.name) {
                    a.active = true;
                }
            }
        }
    }
}
