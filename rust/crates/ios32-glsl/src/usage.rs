//! What of a stage's globals its code reads, and how much of an array.
//!
//! OpenGL ES calls an attribute or a uniform active where the program reads it, and lists only
//! those. An iPhone 5 was asked what its compiler counts (devprobe's fw.gles.uniform cases): a read
//! in a function nothing calls is none, nor is one of a parameter or a local that has the
//! uniform's name, and a read into a variable nothing reads is one. Of an array it lists the
//! elements up to the highest constant index something reads it by, and all of them where an index
//! is not a constant.

use std::collections::VecDeque;

use crate::ast::{BinOp, Expr, ExprKind, Shader, Storage};
use crate::fold::{Subscript, fold};
use crate::text::{Map, Names, R};
use crate::types::Type;
use crate::walk::{Scopes, Visit, expressions, function};

/// Every element there is.
pub(crate) const WHOLE: i32 = i32::MAX;

/// The `const int`s of the file, which a constant index may name.
pub(crate) fn const_ints(st: &Shader) -> Map<i32> {
    let mut known: Map<i32> = Map::new();
    for g in &st.globals {
        if g.storage == Storage::Const
            && g.ty == Type::Int
            && g.array.is_none()
            && let Some(init) = &g.init
            && let Some(Subscript(v)) = fold(init, &known)
        {
            known.insert(g.name.clone(), v as i32);
        }
    }
    known
}

/// The globals some code names, each with how many of its elements, counted from the first, it
/// reads, and the functions the code calls.
#[derive(Default)]
struct Reads {
    globals: Map<i32>,
    calls: Names,
    /// Whether two things that could be structs are compared: neither is made by an operator.
    compares: bool,
}

impl Reads {
    fn global(&mut self, name: &[u8], elements: i32) {
        let known = self.globals.entry(name.to_vec()).or_insert(0);
        *known = (*known).max(elements);
    }

    fn expr(&mut self, e: &Expr, scopes: &Scopes, ints: &Map<i32>) {
        match &e.kind {
            ExprKind::Id(name) => {
                if !scopes.hides(name) {
                    self.global(name, WHOLE);
                }
                return;
            }
            ExprKind::Index(base, index) => {
                if let Some(name) = base.unwrapped().name() {
                    if !scopes.hides(name) {
                        let at = scopes.constant(index, ints).and_then(|at| i32::try_from(at).ok());
                        let elements = at.filter(|at| *at >= 0 && *at < WHOLE);
                        self.global(name, elements.map_or(WHOLE, |at| at + 1));
                    }
                    self.expr(index, scopes, ints);
                    return;
                }
            }
            ExprKind::Call { callee, .. } => {
                self.calls.insert(callee.clone());
            }
            ExprKind::Binary(BinOp::Eq | BinOp::Ne, a, b) => {
                self.compares |= [a, b].into_iter().all(|side| {
                    matches!(
                        side.unwrapped().kind,
                        ExprKind::Id(_)
                            | ExprKind::Index(..)
                            | ExprKind::Member(..)
                            | ExprKind::Call { .. }
                            | ExprKind::Cond(..)
                    )
                });
            }
            ExprKind::Num(_)
            | ExprKind::Paren(_)
            | ExprKind::Unary(..)
            | ExprKind::Post(..)
            | ExprKind::Binary(..)
            | ExprKind::Assign(..)
            | ExprKind::Cond(..)
            | ExprKind::Member(..)
            | ExprKind::List(_)
            | ExprKind::Comma(..) => {}
        }
        for k in e.kids() {
            self.expr(k, scopes, ints);
        }
    }

    /// Reads the expressions `walk` goes through.
    fn of(ints: &Map<i32>, walk: impl FnOnce(&mut Visit) -> R<()>) -> R<Reads> {
        let mut reads = Reads::default();
        walk(&mut |e, scopes| {
            reads.expr(e, scopes, ints);
            Ok(())
        })?;
        Ok(reads)
    }
}

/// The globals the stage reads, by the names the shader gave them, each with how many of its
/// elements: main()'s reads, those of the functions it comes to, and those of the globals'
/// initialisers, which are the stage's own code too -- `vec4 tint = COLOR * 0.5;` reads COLOR as
/// surely as main does.
///
/// Asked before anything is spread out, while a uniform still has the shader's name for it.
pub(crate) fn note_what_is_read(st: &mut Shader) -> R<()> {
    let ints = const_ints(st);
    let mut funcs = std::mem::take(&mut st.funcs);
    // With the functions away, what is left to walk is the initialisers.
    let mut read = Reads::of(&ints, |visit| expressions(st, visit))?;
    let mut bodies = Vec::new();
    for f in &mut funcs {
        bodies.push((f.name.clone(), Reads::of(&ints, |visit| function(f, visit))?));
    }
    st.funcs = funcs;
    st.compares = read.compares || bodies.iter().any(|(_, body)| body.compares);

    let mut waiting: VecDeque<Vec<u8>> = std::iter::once(b"main".to_vec()).chain(read.calls.iter().cloned()).collect();
    let mut reached = Names::new();
    while let Some(name) = waiting.pop_front() {
        if !reached.insert(name.clone()) {
            continue;
        }
        // Every overload of the name: which one a call means is not looked into.
        for (_, body) in bodies.iter().filter(|(of, _)| *of == name) {
            for (global, elements) in &body.globals {
                read.global(global, *elements);
            }
            waiting.extend(body.calls.iter().cloned());
        }
    }
    st.read = read.globals;
    Ok(())
}
