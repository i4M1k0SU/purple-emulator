//! Every expression of a stage, each with what is hidden where it stands.
//!
//! A parameter or a local of a global's name is another variable, from its declaration to the end
//! of the block: `vec4 lit(Light light) { return light.amb; }` reads its parameter whatever the
//! uniform `light` is. What looks for a global by its name asks here first.

use crate::ast::{Decl, Expr, ForInit, Func, Shader, Stmt};
use crate::fold::{Subscript, fold};
use crate::text::{Map, Names, R};

/// The names a function's parameters and locals have taken where an expression stands.
#[derive(Default)]
pub(crate) struct Scopes(Vec<Names>);

impl Scopes {
    /// Whether the name is a parameter's or a local's here, and no global's.
    pub(crate) fn hides(&self, name: &[u8]) -> bool {
        self.0.iter().any(|scope| scope.contains(name))
    }

    /// What an index comes to, where it is a constant: `ints` are the file's constants, and one a
    /// parameter or a local hides here is not read by its name.
    pub(crate) fn constant(&self, index: &Expr, ints: &Map<i32>) -> Option<i64> {
        fn any(e: &Expr, is: &dyn Fn(&[u8]) -> bool) -> bool {
            e.name().is_some_and(is) || e.kids().any(|kid| any(kid, is))
        }
        if any(index, &|name| self.hides(name)) {
            return None;
        }
        fold(index, ints).map(|Subscript(at)| at)
    }

    fn declare(&mut self, name: &[u8]) {
        if let Some(scope) = self.0.last_mut() {
            scope.insert(name.to_vec());
        }
    }
}

/// What is done with an expression, handed what is hidden where it is.
pub(crate) type Visit<'a> = dyn FnMut(&mut Expr, &Scopes) -> R<()> + 'a;

/// Every expression of the stage that can name a global: the functions' bodies, then the globals'
/// initialisers.
///
/// In the order the C++ walked a statement's parts, which is the order a source wrong in two places
/// is refused in: what the statement holds itself -- a loop's condition, then the expression it
/// starts with, then its step -- before the variables a loop declares, and those before the
/// statements under it. So a `do`'s condition is read before its body, and a `for`'s condition
/// before its first variable.
pub(crate) fn expressions(st: &mut Shader, visit: &mut Visit) -> R<()> {
    st.funcs.iter_mut().try_for_each(|f| function(f, visit))?;
    let none = Scopes::default();
    st.globals.iter_mut().filter_map(|g| g.init.as_mut()).try_for_each(|init| visit(init, &none))
}

/// The expressions of one function.
pub(crate) fn function(f: &mut Func, visit: &mut Visit) -> R<()> {
    let mut scopes = Scopes(vec![f.params.iter().map(|p| p.name.clone()).collect()]);
    f.body.iter_mut().try_for_each(|s| statement(s, &mut scopes, visit))
}

/// The statements of a block, whose declarations end with it.
fn within(scopes: &mut Scopes, walk: impl FnOnce(&mut Scopes) -> R<()>) -> R<()> {
    scopes.0.push(Names::new());
    let done = walk(scopes);
    scopes.0.pop();
    done
}

/// Declarations in a row. A variable is there from the end of its own initialiser on.
fn declarations(decls: &mut [Decl], scopes: &mut Scopes, visit: &mut Visit) -> R<()> {
    for d in decls {
        if let Some(init) = &mut d.init {
            visit(init, scopes)?;
        }
        scopes.declare(&d.name);
    }
    Ok(())
}

fn statement(s: &mut Stmt, scopes: &mut Scopes, visit: &mut Visit) -> R<()> {
    match s {
        Stmt::Expr(e) => visit(e, scopes),
        Stmt::Return(value) => value.as_mut().map_or(Ok(()), |e| visit(e, scopes)),
        Stmt::Decl(decls) => declarations(decls, scopes, visit),
        Stmt::If { cond, then, otherwise } => {
            visit(cond, scopes)?;
            within(scopes, |inner| statement(then, inner, visit))?;
            otherwise.as_deref_mut().map_or(Ok(()), |s| within(scopes, |inner| statement(s, inner, visit)))
        }
        Stmt::For(l) => within(scopes, |inner| {
            // The condition and the step see the loop's variables; what those start from does not
            // see its own.
            let names: Names = match &l.init {
                Some(ForInit::Declare(decls)) => decls.iter().map(|d| d.name.clone()).collect(),
                Some(ForInit::Expr(_)) | None => Names::new(),
            };
            inner.0.push(names);
            l.cond.as_mut().map_or(Ok(()), |e| visit(e, inner))?;
            if let Some(ForInit::Expr(e)) = &mut l.init {
                visit(e, inner)?;
            }
            l.step.as_mut().map_or(Ok(()), |e| visit(e, inner))?;
            inner.0.pop();
            if let Some(ForInit::Declare(decls)) = &mut l.init {
                declarations(decls, inner, visit)?;
            }
            within(inner, |body| statement(&mut l.body, body, visit))
        }),
        Stmt::While { cond, body } | Stmt::DoWhile { body, cond } => {
            visit(cond, scopes)?;
            within(scopes, |inner| statement(body, inner, visit))
        }
        Stmt::Block(body) => within(scopes, |inner| body.iter_mut().try_for_each(|k| statement(k, inner, visit))),
        Stmt::Discard | Stmt::Break | Stmt::Continue => Ok(()),
    }
}
