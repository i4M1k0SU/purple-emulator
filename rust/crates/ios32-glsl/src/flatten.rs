//! Struct uniforms and sampler arrays, spread into what the uniform buffer and the bindings can hold.

use std::mem;

use crate::ast::{BinOp, Expr, ExprKind, Global, Listed, Member, SamplerElement, Shader, Storage, StructDef, UnOp};
use crate::stage::Stage;
use crate::text::{Map, NEST_LIMIT, Names, R, cat, fail};
use crate::types::Type;
use crate::usage::const_ints;
use crate::walk::{Scopes, expressions};

/// The most elements an array may have where each of them is written out as a line or a
/// declaration of its own: a sampler array, an array varying at the stage boundary, the zeros of a
/// file-scope array. A size past it is no shader's, and written out it is all the memory there is.
/// As many members of one struct uniform are listed at the most, and as many nodes made of the
/// expressions of a stage that read one whole or pick a sampler as they run.
pub(crate) const SPREAD_LIMIT: i32 = 65536;

/// How many structs may stand one inside another in a uniform.
const STRUCTS_DEEP: u32 = 32;

/// Metal binds as many samplers to a stage.
pub(crate) const SAMPLERS: i32 = 16;

/// Refuses an array too large to be written out an element at a time.
pub(crate) fn check_spread(name: &[u8], elements: i32) -> R<()> {
    if elements > SPREAD_LIMIT {
        return fail(cat!("'", name, "' has ", elements, " elements, more than can be written out one at a time"));
    }
    Ok(())
}

/// The name a member of a struct uniform is held under: `light__ambient`.
///
/// GLSL keeps every name with two underscores in a row for itself, so no shader has one of its own
/// to collide. Two members could, where an underscore on either side of the two leaves it open
/// which is which -- `a_.b` and `a._b` -- so those are held apart by a word.
fn held(uniform: &[u8], member: &[u8]) -> Vec<u8> {
    let between = if uniform.ends_with(b"_") || member.starts_with(b"_") { "__ios32__" } else { "__" };
    cat!(uniform, between, member)
}

/// How many nodes the expressions of a stage may still be made longer by. One read inside the
/// index of another is written out with it, once for each thing it picks, so a source of a page
/// could ask for more than there is memory.
struct Room(i32);

impl Room {
    fn new() -> Room {
        Room(SPREAD_LIMIT)
    }

    fn take(&mut self, e: &Expr, copies: usize, name: &[u8]) -> R<()> {
        fn nodes(e: &Expr) -> usize {
            e.kids().map(nodes).sum::<usize>().saturating_add(1)
        }
        let made = i32::try_from(nodes(e).saturating_mul(copies)).unwrap_or(i32::MAX);
        match self.0.checked_sub(made).filter(|left| *left >= 0) {
            Some(left) => self.0 = left,
            None => return fail(cat!("the uniform '", name, "' is read in more places than can be written out")),
        }
        Ok(())
    }
}

/// Whether evaluating it changes a variable, so that written twice it would change it twice.
fn changes(e: &Expr) -> bool {
    matches!(e.kind, ExprKind::Assign(..) | ExprKind::Post(..) | ExprKind::Unary(UnOp::Increment | UnOp::Decrement, _))
        || e.kids().any(changes)
}

fn number(v: i32, line: i32) -> Expr {
    Expr::leaf(ExprKind::Num(cat!(v)), line)
}

/// Holds a node whose kids were made here to the depth the parser held the source to, which is what
/// lets whatever walks the tree call itself.
fn settled(e: &mut Expr, stage: Stage) -> R<()> {
    e.settle();
    if e.depth > NEST_LIMIT {
        return fail(cat!(stage.name(), " shader: nested more than ", NEST_LIMIT, " deep on line ", e.line));
    }
    Ok(())
}

/// The members of one struct uniform, as they are found.
struct Spread<'a> {
    structs: &'a [StructDef],
    uniform: &'a [u8],
    /// The members, each as the uniform it is held as, with what GL lists of it.
    held: Vec<(Global, Member)>,
    /// Where in `held` each is, by the name it is held under.
    places: Map<usize>,
    listed: i32,
}

/// Where in a struct uniform its members are being found.
#[derive(Clone)]
struct At {
    /// The name what is here is held under, and the one GL has for it.
    held: Vec<u8>,
    shown: Vec<u8>,
    /// How many of it there are over all the arrays it is in, where it is in any.
    arrays: Option<i32>,
    element: i32,
    deep: u32,
}

impl Spread<'_> {
    fn count(&mut self) -> R<()> {
        self.listed += 1;
        if self.listed > SPREAD_LIMIT {
            return fail(cat!("'", self.uniform, "' has more members than can be written out one at a time"));
        }
        Ok(())
    }

    /// Every member of a struct, or of an array of them, in the order GL lists them: an iPhone 5
    /// listed `light[0].dir`, `light[0].amb`, `light[1].dir`, `light[1].amb`, and went into a
    /// struct inside in the same way.
    fn members(&mut self, def: &StructDef, array: Option<i32>, at: &At) -> R<()> {
        if at.deep > STRUCTS_DEEP {
            return fail(cat!("the uniform '", self.uniform, "' is structs nested more than ", STRUCTS_DEEP, " deep"));
        }
        let size = array.unwrap_or(1);
        let arrays = match array {
            // More than are counted below, where it does not fit.
            Some(size) => Some(at.arrays.unwrap_or(1).saturating_mul(size)),
            None => at.arrays,
        };
        for e in 0..size {
            self.count()?;
            let shown = if array.is_some() { cat!(at.shown, "[", e, "]") } else { at.shown.clone() };
            for m in &def.members {
                let here = At {
                    held: held(&at.held, &m.name),
                    shown: cat!(shown, ".", m.name),
                    arrays,
                    element: if at.deep == 0 { e } else { at.element },
                    deep: at.deep + 1,
                };
                let structs = self.structs;
                match &m.ty {
                    Type::Struct(name) => {
                        let Some(inner) = structs.iter().find(|d| d.name == *name) else { continue };
                        self.members(inner, m.array, &here)?;
                    }
                    ty => self.member(ty, m.array, here)?,
                }
            }
        }
        Ok(())
    }

    fn member(&mut self, ty: &Type, array: Option<i32>, at: At) -> R<()> {
        self.count()?;
        let listed = Listed { name: at.shown, element: at.element, rank: self.listed as u32 };
        if let Some((_, member)) = self.places.get(&at.held).and_then(|place| self.held.get_mut(*place)) {
            member.listed.push(listed);
            return Ok(());
        }
        let mut g = Global::new(Storage::Uniform, ty.clone(), at.held.clone());
        g.array = match (at.arrays, array) {
            (None, own) => own,
            (Some(structs), None) => Some(structs),
            (Some(structs), Some(own)) => match structs.checked_mul(own) {
                Some(all) => Some(all),
                None => return fail(cat!("'", self.uniform, "' is larger than can be counted")),
            },
        };
        self.places.insert(at.held, self.held.len());
        self.held.push((g, Member { uniform: self.uniform.to_vec(), listed: vec![listed], array }));
        Ok(())
    }
}

/// A uniform whose reads are written another way than the shader has them: a struct, or an array
/// of them; and an array of bool vectors, which is held as the integers glUniform sets.
struct Rewritten {
    ty: Type,
    array: Option<i32>,
}

/// What an expression that names one of those comes to: `light[i].spots[1]`, say.
struct Place<'a> {
    /// The uniform, and the name what is here is held under.
    uniform: &'a [u8],
    held: Vec<u8>,
    ty: &'a Type,
    /// Its size, where it is an array still.
    array: Option<i32>,
    /// The indices on the way here, outermost first, each with the size of the array it is into.
    indices: Vec<(&'a Expr, i32)>,
}

/// The reads of a stage's rewritten uniforms, being written.
struct Reads<'a> {
    structs: &'a [StructDef],
    uniforms: &'a Map<Rewritten>,
    stage: Stage,
    room: Room,
}

impl<'a> Reads<'a> {
    fn def(&self, ty: &Type) -> Option<&'a StructDef> {
        let Type::Struct(name) = ty else { return None };
        self.structs.iter().find(|d| d.name == *name)
    }

    /// Where in a uniform the expression is, or None where it names none of them.
    fn place<'e>(&self, e: &'e Expr, scopes: &Scopes) -> R<Option<Place<'e>>>
    where
        'a: 'e,
    {
        match &e.kind {
            ExprKind::Paren(x) => self.place(x, scopes),
            ExprKind::Id(name) if !scopes.hides(name) => Ok(self.uniforms.get(name).map(|u| Place {
                uniform: name,
                held: name.clone(),
                ty: &u.ty,
                array: u.array,
                indices: Vec::new(),
            })),
            ExprKind::Index(base, index) => {
                let Some(mut place) = self.place(base, scopes)? else { return Ok(None) };
                // A component of a vector or a column of a matrix is what is read of the place,
                // and no place of its own.
                let Some(size) = place.array.take() else { return Ok(None) };
                place.indices.push((index, size));
                Ok(Some(place))
            }
            ExprKind::Member(base, name) => {
                let Some(place) = self.place(base, scopes)? else { return Ok(None) };
                let Some(def) = self.def(place.ty) else { return Ok(None) };
                if place.array.is_some() {
                    return fail(cat!(
                        self.stage.name(),
                        " shader: '",
                        name,
                        "' is asked of the array '",
                        place.uniform,
                        "' and not of an element of it (line ",
                        e.line,
                        ")"
                    ));
                }
                let Some(m) = def.members.iter().find(|m| m.name == *name) else {
                    return fail(cat!(
                        self.stage.name(),
                        " shader: the struct '",
                        def.name,
                        "' has no member '",
                        name,
                        "' (line ",
                        e.line,
                        ")"
                    ));
                };
                Ok(Some(Place { held: held(&place.held, name), ty: &m.ty, array: m.array, ..place }))
            }
            ExprKind::Num(_)
            | ExprKind::Id(_)
            | ExprKind::Unary(..)
            | ExprKind::Post(..)
            | ExprKind::Binary(..)
            | ExprKind::Assign(..)
            | ExprKind::Cond(..)
            | ExprKind::Call { .. }
            | ExprKind::List(_)
            | ExprKind::Comma(..) => Ok(None),
        }
    }

    /// The index of an element of an array inside the element `outer` is of.
    fn within(outer: Option<Expr>, size: i32, index: Expr) -> Expr {
        let line = index.line;
        let Some(outer) = outer else { return index };
        let before = Expr::over(ExprKind::Binary(BinOp::Mul, Box::new(outer), Box::new(number(size, line))), line);
        Expr::over(ExprKind::Binary(BinOp::Add, Box::new(before), Box::new(index)), line)
    }

    /// What is held under the name, read whole: a struct is made again of its members, and an
    /// array of its elements.
    fn whole(&mut self, held_as: Vec<u8>, ty: &Type, array: Option<i32>, index: Option<Expr>, line: i32) -> R<Expr> {
        if let Some(size) = array {
            let mut elements = Vec::new();
            for e in 0..size {
                let at = Self::within(index.clone(), size, number(e, line));
                self.room.take(&at, 1, &held_as)?;
                elements.push(self.whole(held_as.clone(), ty, None, Some(at), line)?);
            }
            return Ok(Expr::over(ExprKind::List(elements), line));
        }
        if let Some(def) = self.def(ty) {
            let mut args = Vec::new();
            for m in &def.members {
                if let Some(index) = &index {
                    self.room.take(index, 1, &held_as)?;
                }
                args.push(self.whole(held(&held_as, &m.name), &m.ty, m.array, index.clone(), line)?);
            }
            return Ok(Expr::over(ExprKind::Call { callee: def.name.clone(), args }, line));
        }
        let name = Expr::leaf(ExprKind::Id(held_as), line);
        Ok(match index {
            Some(index) => Expr::over(ExprKind::Index(Box::new(name), Box::new(index)), line),
            None => name,
        })
    }

    fn fix(&mut self, e: &mut Expr, scopes: &Scopes) -> R<()> {
        let Some(place) = self.place(e, scopes)? else {
            e.kind.kids_mut().try_for_each(|k| self.fix(k, scopes))?;
            return settled(e, self.stage);
        };
        let line = e.line;
        let Place { uniform, held, ty, array, indices } = place;
        let whole = array.is_some() || self.def(ty).is_some();
        let (uniform, ty) = (uniform.to_vec(), ty.clone());
        let mut index = None;
        for (of, size) in indices {
            if whole && changes(of) {
                return fail(cat!(
                    self.stage.name(),
                    " shader: the uniform '",
                    uniform,
                    "' is read whole at an index that changes a variable (line ",
                    line,
                    ")"
                ));
            }
            let mut of = of.clone();
            self.fix(&mut of, scopes)?;
            index = Some(Self::within(index, size, of));
        }
        *e = self.whole(held, &ty, array, index, line)?;
        settled(e, self.stage)
    }
}

/// A uniform of a struct type, spread into a uniform per member.
///
/// One engine's fixed-function emulation declares its lights the way ES 1.1 named them -- `struct
/// LightModelParameters { vec4 ambient; }; uniform LightModelParameters _glesLightModel;`, and an
/// array of LightSourceParameters beside it -- and a struct was not a shape the uniform buffer knew.
/// GL itself names each member as a uniform of its own (`_glesLightModel.ambient`,
/// `_glesLightSource[2].position`) and the app sets them by those names, so that is what this does:
/// `light.m` becomes a uniform `light__m`, and `light[i].m` an element of an array of them, which
/// GL is told of an element at a time; see `Member`. A struct inside a struct goes the same way,
/// and an array inside an array of structs is one array of both: `light[i].spots[j].m` is
/// `light__spots__m[i * 2 + j]`.
///
/// A struct read whole -- copied, compared, or passed to a function -- is made again of its members
/// where it is read.
pub(crate) fn flatten_struct_uniforms(st: &mut Shader, stage: Stage) -> R<()> {
    let structs = mem::take(&mut st.structs);
    let mut uniforms: Map<Rewritten> = Map::new();
    let mut kept: Vec<Global> = Vec::new();
    for g in mem::take(&mut st.globals) {
        if g.storage != Storage::Uniform {
            kept.push(g);
            continue;
        }
        let def = match &g.ty {
            Type::Struct(name) => structs.iter().find(|d| d.name == *name),
            _ => None,
        };
        let rewritten = Rewritten { ty: g.ty.clone(), array: g.array };
        let Some(def) = def else {
            if matches!(g.ty, Type::BVec(_)) && g.array.is_some() {
                uniforms.insert(g.name.clone(), rewritten);
            }
            kept.push(g);
            continue;
        };
        let mut spread =
            Spread { structs: &structs, uniform: &g.name, held: Vec::new(), places: Map::new(), listed: 0 };
        let root = At { held: g.name.clone(), shown: g.name.clone(), arrays: None, element: 0, deep: 0 };
        spread.members(def, g.array, &root)?;
        for (held, member) in spread.held {
            st.members.insert(held.name.clone(), member);
            kept.push(held);
        }
        uniforms.insert(g.name, rewritten);
    }
    st.globals = kept;
    if !uniforms.is_empty() {
        let mut reads = Reads { structs: &structs, uniforms: &uniforms, stage, room: Room::new() };
        expressions(st, &mut |e, scopes| reads.fix(e, scopes))?;
    }
    st.structs = structs;
    Ok(())
}

/// The spelling of one element of a sampler array. Two underscores, as a struct uniform's member
/// has, and for the same reason: GLSL keeps every name holding them for itself, so no shader has a
/// name of its own to collide.
pub(crate) fn sampler_element_name(array: &[u8], element: i32) -> Vec<u8> {
    cat!(array, "__", element)
}

/// The reads of a stage's sampler arrays, being written.
struct Picks<'a> {
    arrays: &'a Map<i32>,
    const_ints: &'a Map<i32>,
    /// The elements something samples.
    sampled: &'a mut Names,
    stage: Stage,
    room: Room,
}

impl Picks<'_> {
    /// The array and the index, where the expression is an element of a sampler array.
    fn element<'e>(&self, e: &'e Expr, scopes: &Scopes) -> Option<(&'e [u8], i32, &'e Expr)> {
        let ExprKind::Index(base, index) = &e.unwrapped().kind else { return None };
        let name = base.unwrapped().name().filter(|n| !scopes.hides(n))?;
        self.arrays.get(name).map(|&count| (name, count, &**index))
    }

    /// Which argument of a call is an element only the running shader knows: `s[i]` in a loop
    /// over i.
    fn running(&self, args: &[Expr], scopes: &Scopes) -> Option<usize> {
        args.iter().position(|arg| {
            self.element(arg, scopes).is_some_and(|(_, count, index)| {
                (1..=SAMPLERS).contains(&count) && scopes.constant(index, self.const_ints).is_none()
            })
        })
    }

    fn fix(&mut self, e: &mut Expr, scopes: &Scopes) -> R<()> {
        if let ExprKind::Call { args, .. } = &e.kind
            && let Some(at) = self.running(args, scopes)
        {
            *e = self.a_call_for_each(e, at, scopes)?;
            settled(e, self.stage)?;
        }
        if let Some((name, count, index)) = self.element(e, scopes) {
            let what = self.stage.name();
            let Some(idx) = scopes.constant(index, self.const_ints) else {
                return fail(cat!(
                    what,
                    " shader: the sampler array '",
                    name,
                    "' is indexed by something other than a constant expression (line ",
                    e.line,
                    "); an element of a sampler array is chosen when the shader is ",
                    "translated, so only a literal or a const int can pick it"
                ));
            };
            if idx < 0 || idx >= i64::from(count) {
                return fail(cat!(
                    what,
                    " shader: the sampler array '",
                    name,
                    "' has ",
                    count,
                    " elements and is indexed at ",
                    idx
                ));
            }
            let element = sampler_element_name(name, idx as i32);
            self.sampled.insert(element.clone());
            *e = Expr::leaf(ExprKind::Id(element), e.line);
            return Ok(());
        }
        if let Some(name) = e.name().filter(|n| self.arrays.contains_key(*n) && !scopes.hides(n)) {
            return fail(cat!(
                self.stage.name(),
                " shader: the sampler array '",
                name,
                "' is used whole (line ",
                e.line,
                "); only one element at a time can be sampled or passed on"
            ));
        }
        e.kind.kids_mut().try_for_each(|k| self.fix(k, scopes))?;
        settled(e, self.stage)
    }

    /// The call written once for each element its argument may be, and the index asked which:
    /// `i == 0 ? texture2D(s[0], uv) : texture2D(s[1], uv)`. The last answers for every index past
    /// it, which GLSL leaves undefined.
    fn a_call_for_each(&mut self, call: &Expr, at: usize, scopes: &Scopes) -> R<Expr> {
        let line = call.line;
        let ExprKind::Call { callee, args } = &call.kind else { return Ok(call.clone()) };
        let Some((name, count, index)) = args.get(at).and_then(|arg| self.element(arg, scopes)) else {
            return Ok(call.clone());
        };
        if changes(index) {
            return fail(cat!(
                self.stage.name(),
                " shader: the sampler array '",
                name,
                "' is indexed by something that changes a variable (line ",
                line,
                ")"
            ));
        }
        self.room.take(call, 2 * count as usize, name)?;
        let with = |element: i32| {
            let array = Box::new(Expr::leaf(ExprKind::Id(name.to_vec()), line));
            let mut args = args.clone();
            if let Some(arg) = args.get_mut(at) {
                *arg = Expr::over(ExprKind::Index(array, Box::new(number(element, line))), line);
            }
            Expr::over(ExprKind::Call { callee: callee.clone(), args }, line)
        };
        let is = |element: i32| {
            let equal = ExprKind::Binary(BinOp::Eq, Box::new(index.clone()), Box::new(number(element, line)));
            Box::new(Expr::over(equal, line))
        };
        Ok((0..count - 1).rev().fold(with(count - 1), |others, element| {
            Expr::over(ExprKind::Cond(is(element), Box::new(with(element)), Box::new(others)), line)
        }))
    }
}

/// A uniform array of samplers, spread into a sampler per element.
///
/// `uniform sampler2D g_colorSampler[kMaxColorSamplers];` and a read of
/// `texture2D(g_colorSampler[0], uv)` is how one engine declares every texture it might ever bind,
/// in every shader it has. Metal has arrays of textures, but an array is one binding of a fixed
/// shape, and GL lets each element be set to a unit of its own and left alone when nothing reads it.
/// So the element is the sampler: `g[1]` becomes the name `g__1` here, before anything downstream
/// has seen the array, and from then on it is passed, captured and bound like a sampler declared
/// alone. The reflection puts the elements back together as one uniform of N; see `lay_out`.
///
/// GLSL ES 1.00 asks only that a sampler array can be indexed by a constant or by the counter of a
/// loop with constant bounds (appendix A, section 5), which is what makes this possible at all. A
/// literal, a `const int` of the file, and arithmetic over those pick the element here; for an
/// index only the running shader knows, the call that takes the element is written once for each.
pub(crate) fn flatten_sampler_arrays(st: &mut Shader, stage: Stage) -> R<()> {
    let const_ints = const_ints(st);
    let mut arrays: Map<i32> = Map::new();
    let mut kept: Vec<Global> = Vec::new();
    for g in mem::take(&mut st.globals) {
        let Some(count) = g.array.filter(|_| g.storage == Storage::Uniform && g.ty.is_sampler()) else {
            kept.push(g);
            continue;
        };
        check_spread(&g.name, count)?;
        arrays.insert(g.name.clone(), count);
        for index in 0..count {
            let mut f = Global::new(Storage::Uniform, g.ty.clone(), sampler_element_name(&g.name, index));
            f.element = Some(SamplerElement { array: g.name.clone(), index, count });
            kept.push(f);
        }
    }
    st.globals = kept;
    if arrays.is_empty() {
        return Ok(());
    }
    let mut sampled = mem::take(&mut st.sampled);
    let mut picks = Picks { arrays: &arrays, const_ints: &const_ints, sampled: &mut sampled, stage, room: Room::new() };
    expressions(st, &mut |e, scopes| picks.fix(e, scopes))?;
    st.sampled = sampled;
    Ok(())
}
