//! Struct uniforms and sampler arrays, spread into what the uniform buffer and the bindings can hold.

use std::mem;

use crate::ast::{Expr, ExprKind, ForInit, Global, SamplerElement, Shader, Stmt, Storage};
use crate::fold::{Subscript, fold};
use crate::stage::Stage;
use crate::text::{Map, R, cat, fail};
use crate::types::Type;

/// The most elements an array may have where each of them is written out as a line or a
/// declaration of its own: a sampler array, an array varying at the stage boundary, the zeros of a
/// file-scope array. A size past it is no shader's, and written out it is all the memory there is.
pub(crate) const SPREAD_LIMIT: i32 = 65536;

/// Refuses an array too large to be written out an element at a time.
pub(crate) fn check_spread(name: &[u8], elements: i32) -> R<()> {
    if elements > SPREAD_LIMIT {
        return fail(cat!("'", name, "' has ", elements, " elements, more than can be written out one at a time"));
    }
    Ok(())
}

/// Runs `fix` over every expression of the stage that can name a global: the functions' bodies and
/// the globals' initialisers.
///
/// In the order the C++ walked a statement's parts, which is the order a source wrong in two places
/// is refused in: what the statement holds itself -- a loop's condition, then the expression it
/// starts with, then its step -- before the variables a loop declares, and those before the
/// statements under it. So a `do`'s condition is read before its body, and a `for`'s condition
/// before its first variable.
fn fix_all(st: &mut Shader, fix: &mut dyn FnMut(&mut Expr) -> R<()>) -> R<()> {
    fn walk(t: &mut Stmt, fix: &mut dyn FnMut(&mut Expr) -> R<()>) -> R<()> {
        match t {
            Stmt::Expr(e) => fix(e),
            Stmt::Return(value) => value.as_mut().map_or(Ok(()), fix),
            Stmt::Decl(decls) => decls.iter_mut().filter_map(|d| d.init.as_mut()).try_for_each(fix),
            Stmt::If { cond, then, otherwise } => {
                fix(cond)?;
                walk(then, fix)?;
                otherwise.as_deref_mut().map_or(Ok(()), |s| walk(s, fix))
            }
            Stmt::For(l) => {
                let (init_expr, init_decls) = match &mut l.init {
                    Some(ForInit::Expr(e)) => (Some(e), &mut [][..]),
                    Some(ForInit::Declare(decls)) => (None, &mut decls[..]),
                    None => (None, &mut [][..]),
                };
                for e in [l.cond.as_mut(), init_expr, l.step.as_mut()].into_iter().flatten() {
                    fix(e)?;
                }
                init_decls.iter_mut().filter_map(|d| d.init.as_mut()).try_for_each(&mut *fix)?;
                walk(&mut l.body, fix)
            }
            Stmt::While { cond, body } | Stmt::DoWhile { body, cond } => {
                fix(cond)?;
                walk(body, fix)
            }
            Stmt::Block(body) => body.iter_mut().try_for_each(|k| walk(k, fix)),
            Stmt::Discard | Stmt::Break | Stmt::Continue => Ok(()),
        }
    }
    for t in st.funcs.iter_mut().flat_map(|f| &mut f.body) {
        walk(t, fix)?;
    }
    st.globals.iter_mut().filter_map(|g| g.init.as_mut()).try_for_each(fix)
}

/// A uniform of a struct type, spread into a uniform per member.
///
/// One engine's fixed-function emulation declares its lights the way ES 1.1 named them -- `struct
/// LightModelParameters { vec4 ambient; }; uniform LightModelParameters _glesLightModel;`, and an
/// array of LightSourceParameters beside it -- and a struct was not a shape the uniform buffer knew.
/// GL itself names each member as a uniform of its own (`_glesLightModel.ambient`,
/// `_glesLightSource[2].position`) and the app sets them by those names, so that is what this does:
/// `light.m` becomes a uniform `light__m`, reported to GL as `light.m`, and `light[i].m` an array
/// `light__m` indexed by i. A struct uniform read whole -- passed to a function or copied -- is
/// still refused, as is a struct inside it.
pub(crate) fn flatten_struct_uniforms(st: &mut Shader, stage: Stage) -> R<()> {
    let what = stage.name();
    let mut flat: Map<()> = Map::new();
    let mut kept: Vec<Global> = Vec::new();
    for g in mem::take(&mut st.globals) {
        let def = if g.storage == Storage::Uniform
            && let Type::Struct(name) = &g.ty
        {
            st.structs.iter().find(|d| d.name == *name)
        } else {
            None
        };
        let Some(def) = def else {
            kept.push(g);
            continue;
        };
        flat.insert(g.name.clone(), ());
        for m in &def.members {
            if matches!(m.ty, Type::Struct(_)) || (m.array.is_some() && g.array.is_some()) {
                return fail(cat!(
                    what,
                    " shader: the uniform '",
                    g.name,
                    "' holds '",
                    m.name,
                    "', a struct or an array inside an array of structs, which is not supported"
                ));
            }
            let mut f = Global::new(Storage::Uniform, m.ty.clone(), cat!(g.name, "__", m.name));
            f.gl_name = Some(cat!(g.name, ".", m.name));
            f.array = g.array.or(m.array);
            kept.push(f);
        }
    }
    st.globals = kept;
    if flat.is_empty() {
        return Ok(());
    }
    fn fix(e: &mut Expr, flat: &Map<()>, what: &str) -> R<()> {
        let flat_name = |x: &Expr| x.name().filter(|n| flat.contains_key(*n)).map(<[u8]>::to_vec);
        if let ExprKind::Member(base, member) = &mut e.kind {
            // `light.m`: the member's own uniform.
            if let Some(name) = flat_name(base) {
                *e = Expr::leaf(ExprKind::Id(cat!(name, "__", member.as_slice())), e.line);
                return Ok(());
            }
            // `light[i].m`: an element of the member's own array.
            if let ExprKind::Index(array, index) = &mut base.kind
                && let Some(name) = flat_name(array)
            {
                let mut index = mem::replace(index, Box::new(Expr::leaf(ExprKind::Num(Vec::new()), 0)));
                let id = Expr::leaf(ExprKind::Id(cat!(name, "__", member.as_slice())), e.line);
                fix(&mut index, flat, what)?;
                *e = Expr::over(ExprKind::Index(Box::new(id), index), e.line);
                return Ok(());
            }
        }
        if let Some(name) = flat_name(e) {
            return fail(cat!(
                what,
                " shader: the struct uniform '",
                name,
                "' is used whole; only its members can be read"
            ));
        }
        e.kind.kids_mut().try_for_each(|k| fix(k, flat, what))
    }
    fix_all(st, &mut |e| fix(e, &flat, what))
}

/// The spelling of one element of a sampler array. Two underscores, as a struct uniform's member
/// has, and for the same reason: GLSL keeps every name holding them for itself, so no shader has a
/// name of its own to collide.
pub(crate) fn sampler_element_name(array: &[u8], element: i32) -> Vec<u8> {
    cat!(array, "__", element)
}

/// A uniform array of samplers, spread into a sampler per element.
///
/// `uniform sampler2D g_colorSampler[kMaxColorSamplers];` and a read of
/// `texture2D(g_colorSampler[0], uv)` is how one engine declares every texture it might ever bind,
/// in every shader it has. Metal has arrays of textures, but an array is one binding of a fixed
/// shape, and GL lets each element be set to a unit of its own and left alone when nothing reads it.
/// So the element is the sampler: `g[1]` becomes the name `g__1` here, before anything downstream
/// has seen the array, and from then on it is passed, captured and bound like a sampler declared
/// alone. The reflection puts the elements back together as one uniform of N; see the layout loop
/// in `translate`.
///
/// GLSL ES 1.00 asks only that a sampler array can be indexed by a constant (appendix A, section
/// 5), which is what makes this possible at all: the subscript has to come out as a number now. A
/// literal, a `const int` of the file, and arithmetic over those do. Anything else -- a loop
/// counter, a uniform, a varying -- is refused by name rather than read as element zero.
pub(crate) fn flatten_sampler_arrays(st: &mut Shader, stage: Stage) -> R<()> {
    let what = stage.name();
    let mut arrays: Map<i32> = Map::new();
    let mut const_ints: Map<i32> = Map::new();
    let mut kept: Vec<Global> = Vec::new();
    for g in mem::take(&mut st.globals) {
        if g.storage == Storage::Const
            && g.ty == Type::Int
            && g.array.is_none()
            && let Some(init) = &g.init
            && let Some(Subscript(v)) = fold(init, &const_ints)
        {
            const_ints.insert(g.name.clone(), v as i32);
        }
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
    fn fix(e: &mut Expr, arrays: &Map<i32>, const_ints: &Map<i32>, what: &str) -> R<()> {
        if let ExprKind::Index(base, index) = &e.kind
            && let Some((name, &count)) = base.name().and_then(|n| arrays.get_key_value(n))
        {
            let Some(Subscript(idx)) = fold(index, const_ints) else {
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
            *e = Expr::leaf(ExprKind::Id(sampler_element_name(name, idx as i32)), e.line);
            return Ok(());
        }
        if let Some(name) = e.name().filter(|n| arrays.contains_key(*n)) {
            return fail(cat!(
                what,
                " shader: the sampler array '",
                name,
                "' is used whole (line ",
                e.line,
                "); only one element at a time can be sampled or passed on"
            ));
        }
        e.kind.kids_mut().try_for_each(|k| fix(k, arrays, const_ints, what))
    }
    fix_all(st, &mut |e| fix(e, &arrays, &const_ints, what))
}
