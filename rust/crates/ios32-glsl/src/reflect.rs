//! The reflection: where each attribute and uniform of the linked program is, and which stage
//! reads it.
//!
//! Each step here writes into the `Reflection` it is handed as it goes, and what it has written
//! stays when a later declaration is refused: what a refused pair had got to is part of what the
//! translator answers.

use std::collections::BTreeMap;

use crate::ast::Global;
use crate::flatten::{SAMPLERS, sampler_element_name};
use crate::link::Linked;
use crate::stage::{PerStage, Stage};
use crate::text::{Map, R, cat, fail};
use crate::types::{Sampler, Size, Type};
use crate::{Attribute, Reflection, Uniform, UniformKind};

pub(crate) fn align_up(v: u32, a: u32) -> u32 {
    (v.wrapping_add(a).wrapping_sub(1) / a).wrapping_mul(a)
}

/// GL_MAX_VERTEX_ATTRIBS: how many attribute locations there are.
const LOCATIONS: u32 = 16;

/// Locations as a set, a bit for each.
type Locations = u32;

/// `width` locations in a row from `at` on, or None where one of them is not a location.
fn run(at: i32, width: u32) -> Option<Locations> {
    let at = u32::try_from(at).ok().filter(|at| at.checked_add(width).is_some_and(|end| end <= LOCATIONS))?;
    Some(((1 << width) - 1) << at)
}

/// The first `width` locations in a row that `taken` leaves, from `from` on.
fn first_room(taken: Locations, from: i32, width: u32) -> Option<(i32, Locations)> {
    (from..LOCATIONS as i32).find_map(|at| run(at, width).filter(|run| run & taken == 0).map(|run| (at, run)))
}

/// Somewhere for each of `widths`, the widest first, in what `taken` leaves, if there is any way of
/// placing them all. Two of one width are the same to it, so the second goes after the first and
/// not before as well.
fn pack(taken: Locations, from: i32, widths: &[u32]) -> Option<Vec<i32>> {
    let Some((&width, rest)) = widths.split_first() else { return Some(Vec::new()) };
    let mut from = from;
    loop {
        let (at, run) = first_room(taken, from, width)?;
        let next = if rest.first() == Some(&width) { at } else { 0 };
        if let Some(others) = pack(taken | run, next, rest) {
            return Some(std::iter::once(at).chain(others).collect());
        }
        from = at.wrapping_add(1);
    }
}

/// An attribute to be numbered.
struct Declared<'a> {
    global: &'a Global,
    components: i32,
    /// How many locations it takes: a matrix's columns, or one.
    width: u32,
    /// Where glBindAttribLocation put it.
    bound: Option<i32>,
}

/// The attributes in the order they were declared, each in the first room wide enough for it that
/// the bound ones leave, whether or not anything reads it. None where that does not place them all.
fn in_order(declared: &[Declared]) -> Option<Vec<i32>> {
    let mut taken = 0;
    for d in declared {
        if let Some(bound) = d.bound {
            // Two names may be bound to one location: GL lets a shader that reads one of them at a
            // time have both.
            taken |= run(bound, d.width)?;
        }
    }
    let place = |d: &Declared| match d.bound {
        Some(bound) => Some(bound),
        None => {
            let (at, run) = first_room(taken, 0, d.width)?;
            taken |= run;
            Some(at)
        }
    };
    declared.iter().map(place).collect()
}

/// The attributes the stage reads, and -1 for the others, which are not active and take no
/// location. GL refuses the program only where these have no room, so a matrix that finds every
/// hole too short in the order they were declared is given its place before a vector that would
/// have fitted anywhere.
fn active_alone(declared: &[Declared], read: &Map<i32>) -> R<Vec<i32>> {
    let active = |d: &Declared| read.contains_key(&d.global.name);
    let mut taken = 0;
    for d in declared.iter().filter(|d| active(d)) {
        let Some(bound) = d.bound else { continue };
        let Some(run) = run(bound, d.width) else {
            return fail(cat!(
                "attribute '",
                d.global.name,
                "' is bound to location ",
                bound,
                " and takes ",
                d.width,
                ", which is past the last of them, ",
                LOCATIONS - 1
            ));
        };
        taken |= run;
    }
    let mut unbound: Vec<(usize, u32)> = declared
        .iter()
        .enumerate()
        .filter(|(_, d)| active(d) && d.bound.is_none())
        .map(|(i, d)| (i, d.width))
        .collect();
    // One that fits anywhere is then never what a wide one is placed again for.
    unbound.sort_by_key(|&(_, width)| std::cmp::Reverse(width));
    let widths: Vec<u32> = unbound.iter().map(|&(_, width)| width).collect();
    let wanted = widths.iter().sum::<u32>();
    // Counted before it is tried: with too few left, every way of placing the wide ones would be
    // gone through to find that out.
    let packed = if wanted > LOCATIONS - taken.count_ones() { None } else { pack(taken, 0, &widths) };
    let Some(packed) = packed else {
        return fail(cat!(
            "the attributes the vertex shader reads do not fit the ",
            LOCATIONS,
            " locations there are: a matrix takes one for each column, in a row"
        ));
    };
    let places: BTreeMap<usize, i32> = unbound.iter().map(|&(i, _)| i).zip(packed).collect();
    let place = |(i, d): (usize, &Declared)| match d.bound {
        Some(bound) if active(d) => bound,
        Some(_) | None => places.get(&i).copied().unwrap_or(-1),
    };
    Ok(declared.iter().enumerate().map(place).collect())
}

/// Numbers the attributes: glBindAttribLocation wins, and the rest fill in around what it fixed,
/// in the order they were declared.
pub(crate) fn number_attributes(
    linked: &Linked,
    bound_attribs: &BTreeMap<Vec<u8>, i32>,
    reflection: &mut Reflection,
) -> R<()> {
    let mut declared = Vec::new();
    let mut refusal = None;
    for g in &linked.attributes {
        let Some(ti) = g.ty.info() else {
            refusal = Some(cat!("attribute '", g.name, "' has type ", g.ty));
            break;
        };
        declared.push(Declared {
            global: g,
            components: ti.components,
            width: g.ty.columns().map_or(1, Size::count),
            bound: bound_attribs.get(&g.name).copied(),
        });
    }
    let places = match in_order(&declared) {
        Some(places) => places,
        None => active_alone(&declared, &linked.shaders[Stage::Vertex].read)?,
    };
    for (d, index) in declared.iter().zip(places) {
        reflection.attributes.push(Attribute {
            name: d.global.name.clone(),
            index,
            components: d.components,
            locations: d.width as i32,
            active: false,
        });
    }
    refusal.map_or(Ok(()), fail)
}

/// Where a uniform GL lists came from, which is what tells whether anything reads it.
struct Origin<'a> {
    /// The uniform as the shader declared it, the struct where it is a member of one.
    uniform: &'a [u8],
    /// Which element of that it is in, where it is a member of a struct in an array of them.
    element: i32,
    /// Whether it is a member of a struct uniform.
    member: bool,
    /// Where it is an element or more of a sampler array: the name that is held under, and which
    /// element is its first.
    samplers: Option<(&'a [u8], i32)>,
}

/// Where the uniforms went, as far as the text of the program has to know it.
pub(crate) struct Layout<'a> {
    /// Every sampler the entry points declare, and the Metal slot it is bound at. One per uniform,
    /// but for a sampler array, which is one uniform and a slot per element: by its elements, which
    /// the shader body names. Each is the declaration the link kept for its name, whichever stage
    /// it was in, and so of the type both stages read it as.
    pub(crate) sampler_slots: Vec<(&'a Global, i32)>,
    /// One for each of the reflection's uniforms, in the same order.
    origins: Vec<Origin<'a>>,
}

/// What GL lists for a uniform as it is held: itself, or a name for each element of the arrays of
/// structs it is a member in. Handed each with how many of its own elements it has and which of the
/// ones held is its first.
fn list<'a>(
    linked: &Linked<'a>,
    held: &'a [u8],
    count: i32,
    array: bool,
    mut each: impl FnMut(Vec<u8>, Origin<'a>, bool, i32, i32),
) {
    let Some(member) = linked.member(held) else {
        let from = Origin { uniform: held, element: 0, member: false, samplers: None };
        each(held.to_vec(), from, array, count, 0);
        return;
    };
    let own = member.array.unwrap_or(1);
    let mut first = 0i32;
    for l in &member.listed {
        let from = Origin { uniform: &member.uniform, element: l.element, member: true, samplers: None };
        each(l.name.clone(), from, member.array.is_some(), own, first);
        first = first.wrapping_add(own);
    }
}

/// Lays the uniforms out: a byte range of the one buffer for a value, by Metal's own struct rules
/// so that the offsets computed here are the offsets the GPU reads, and a slot for a sampler.
pub(crate) fn lay_out<'a>(linked: &Linked<'a>, reflection: &mut Reflection) -> R<Layout<'a>> {
    let (mut off, mut maxalign) = (0u32, 4u32);
    let mut next_slot = 0i32;
    let mut layout = Layout { sampler_slots: Vec::new(), origins: Vec::new() };
    // The sampler arrays, by the name each is held under: the slot of its first element, and how
    // many it has.
    let mut arrays: Map<(i32, i32)> = Map::new();
    for &g in &linked.uniforms {
        let Reflection { uniforms, .. } = &mut *reflection;
        let origins = &mut layout.origins;
        if let Some(texture) = g.ty.sampler().map(Sampler::texture) {
            // An element of an array (see `flatten_sampler_arrays`). GL knows the array as one
            // uniform of N, whose elements glUniform1iv sets in a run, so the first element met
            // reserves N slots in a row and the rest find them there.
            let (held, index, count) = match &g.element {
                Some(element) => (&element.array[..], Some(element.index), element.count),
                None => (&g.name[..], None, 1),
            };
            let (first, size) = match arrays.get(held).filter(|_| index.is_some()) {
                Some(&array) => array,
                None => {
                    let slot = next_slot;
                    next_slot = next_slot.wrapping_add(count);
                    if index.is_some() {
                        arrays.insert(held.to_vec(), (slot, count));
                    }
                    list(linked, held, count, index.is_some(), |name, mut from, array, array_len, at| {
                        from.samplers = index.map(|_| (held, at));
                        let elements = u32::from(index.is_none());
                        uniforms.push(Uniform {
                            name,
                            array,
                            array_len,
                            listed: 0,
                            kind: UniformKind::Sampler { texture, slot: slot.wrapping_add(at), elements },
                            read_by: PerStage::default(),
                        });
                        origins.push(from);
                    });
                    (slot, count)
                }
            };
            let index = index.unwrap_or(0);
            if index >= size {
                return fail(cat!("the sampler array '", held, "' is declared with a different size in each shader"));
            }
            layout.sampler_slots.push((g, first.wrapping_add(index)));
            continue;
        }
        let Some(ti) = g.ty.stored_info() else {
            return fail(cat!("uniform '", g.name, "' has type ", g.ty));
        };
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
        list(linked, &g.name, g.count(), g.array.is_some(), |name, from, array, array_len, at| {
            uniforms.push(Uniform {
                name,
                array,
                array_len,
                listed: 0,
                kind: UniformKind::Value {
                    offset: off.wrapping_add(stride.wrapping_mul(at as u32)),
                    size: stride.wrapping_mul(array_len as u32),
                    components: ti.components,
                    matrix: ti.matrix,
                    integer: ti.integer,
                    boolean: matches!(g.ty, Type::Bool | Type::BVec(_)),
                },
                read_by: PerStage::default(),
            });
            origins.push(from);
        });
        off += size;
        maxalign = maxalign.max(ti.align);
    }
    // Metal has sixteen sampler states to a stage, and the backend keeps its record of what is
    // bound in as many. An array is counted whole, read or not, because its elements' slots have to
    // be in a row.
    if next_slot > SAMPLERS {
        return fail(cat!(
            "the program declares ",
            next_slot,
            " samplers, counting each element of an array, and Metal binds sixteen"
        ));
    }
    reflection.sampler_count = next_slot;
    reflection.uniform_size = align_up(off, maxalign);
    in_the_order_listed(linked, &mut layout, reflection);
    Ok(layout)
}

/// Puts the members of a struct uniform in the order GL lists them, element by element, where they
/// were laid out member by member. Everything else stays where it was declared.
fn in_the_order_listed(linked: &Linked, layout: &mut Layout, reflection: &mut Reflection) {
    let ranks: Map<u32> = Stage::BOTH
        .into_iter()
        .flat_map(|stage| linked.shaders[stage].members.values())
        .flat_map(|m| m.listed.iter().map(|l| (l.name.clone(), l.rank)))
        .collect();
    if ranks.is_empty() {
        return;
    }
    // A struct's members stand where its first one does.
    let mut first: Map<usize> = Map::new();
    let uniforms = std::mem::take(&mut reflection.uniforms).into_iter();
    let origins = std::mem::take(&mut layout.origins).into_iter();
    let mut all: Vec<_> = uniforms
        .zip(origins)
        .enumerate()
        .map(|(at, (u, from))| {
            let key = if from.member {
                let rank = ranks.get(&u.name).copied().unwrap_or(0);
                (*first.entry(from.uniform.to_vec()).or_insert(at), rank)
            } else {
                (at, 0)
            };
            (key, u, from)
        })
        .collect();
    all.sort_by_key(|(key, ..)| *key);
    for (_, u, from) in all {
        reflection.uniforms.push(u);
        layout.origins.push(from);
    }
}

/// Marks which stage reads what: the backend can skip a binding, and GL lists what is read and
/// nothing else.
///
/// Of a struct uniform something reads, every member is listed, whichever is read, and of an array
/// of structs every member of the elements up to the last one read; a member's own array is listed
/// whole. An iPhone 5 answered so for each (devprobe's fw.gles.uniform cases).
pub(crate) fn mark_read(linked: &Linked, layout: &Layout, reflection: &mut Reflection) {
    for stage in Stage::BOTH {
        for (u, from) in reflection.uniforms.iter_mut().zip(&layout.origins) {
            let Some(elements) = linked.reads(stage, from.uniform) else { continue };
            if from.element >= elements {
                continue;
            }
            u.read_by[stage] = true;
            u.listed = u.listed.max(if from.member { u.array_len } else { elements.min(u.array_len) });
            // Which elements of a sampler array are sampled is kept: only those are worth a
            // texture at a draw.
            if let (UniformKind::Sampler { elements, .. }, Some((held, first))) = (&mut u.kind, from.samplers) {
                let sampled = &linked.shaders[stage].sampled;
                for i in 0..u.array_len {
                    if sampled.contains(&sampler_element_name(held, first.wrapping_add(i))) {
                        *elements |= 1u32.wrapping_shl(i as u32);
                    }
                }
            }
        }
        // An attribute is the vertex stage's alone, and is active on the same terms: something in
        // the stage reads it.
        if stage == Stage::Vertex {
            let read = &linked.shaders[stage].read;
            for a in &mut reflection.attributes {
                a.active = read.contains_key(&a.name);
            }
        }
    }
}
