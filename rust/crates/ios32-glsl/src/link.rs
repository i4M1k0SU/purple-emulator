//! The link: what the two shaders declare, put together as one program's.
//!
//! OpenGL ES compiles the stages apart and matches them when it links; here the matching comes
//! first, because everything written afterwards is written against it. The varyings are one list
//! both stages agree on, the uniforms of both go into one buffer, and each stage is given the table
//! of names it resolves through.

use crate::ast::{Expr, Global, Member, Shader, Storage};
use crate::stage::{PerStage, Stage};
use crate::text::{Map, Names, R, cat, fail};
use crate::types::{Structs, Type};

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub(crate) enum SymbolKind {
    Attribute,
    Varying,
    Uniform,
    Sampler,
    /// A `const` global with an initialiser, which lives in MSL's `constant` address space.
    GlobalConst,
    /// Every other file-scope variable, which GLSL lets a shader assign to and which therefore
    /// cannot.
    GlobalVar,
}

#[derive(Clone, Debug)]
pub(crate) struct Symbol {
    pub(crate) kind: SymbolKind,
    pub(crate) ty: Type,
    /// Elements, for a varying or a uniform declared as an array. MSL has no arrays in a
    /// [[stage_in]] struct, so each element of a varying becomes a member of its own and the index
    /// picks it.
    pub(crate) array: Option<i32>,
    /// What MSL calls it, where that is not the shader's own name for it: a fragment shader's
    /// constant under a name the vertex shader also uses. See `Linker::fragment_own`.
    pub(crate) spelling: Option<Vec<u8>>,
}

impl Symbol {
    fn new(kind: SymbolKind, ty: &Type) -> Symbol {
        Symbol { kind, ty: ty.clone(), array: None, spelling: None }
    }
}

/// A stage's own mutable file-scope variables.
///
/// GLSL gives these no linkage: a `mediump vec2 tmpvar_1;` in the vertex shader and one in the
/// fragment shader are two variables, and each holds its own value for the length of one
/// invocation. So each stage declares its own inside that stage's main() -- which is also the only
/// place MSL will let them live, since `constant` must be initialised and may not be written.
#[derive(Default)]
pub(crate) struct Variables<'a> {
    /// As declared, because a later one may be initialised from an earlier one.
    pub(crate) in_order: Vec<&'a Global>,
    /// For the helper signatures.
    pub(crate) by_name: Map<&'a Global>,
}

/// What both stages of a program are written against, once the two have been read.
pub(crate) struct Linked<'a> {
    pub(crate) shaders: &'a PerStage<Shader>,
    /// The symbols as each stage sees them.
    pub(crate) symbols: PerStage<Map<Symbol>>,
    pub(crate) attributes: Vec<&'a Global>,
    /// The varyings of both stages, each once: the struct both entry points name.
    pub(crate) varyings: Vec<&'a Global>,
    /// The uniforms of both stages, each once: the one buffer, and the samplers.
    pub(crate) uniforms: Vec<&'a Global>,
    /// The initialised constants, each with the stage that declared it: its type and its
    /// initialiser are spelled for that stage, and a struct of one stage is not the other's even
    /// under the same name.
    pub(crate) constants: Vec<(&'a Global, Stage)>,
    pub(crate) variables: PerStage<Variables<'a>>,
    /// The varyings the vertex stage itself declares, kept apart from the list of both so that a
    /// varying the fragment shader reads and the vertex shader has never heard of can be told from
    /// one they share. GL refuses to link the first; see `Reflection::unwritten_varyings`.
    pub(crate) vertex_varyings: Names,
}

impl<'a> Linked<'a> {
    /// The structs a stage declared, for whoever spells a type of that stage.
    pub(crate) fn structs(&self, stage: Stage) -> Structs<'a> {
        Structs { list: &self.shaders[stage].structs, stage }
    }

    /// What GL lists for a uniform that is a member of a struct uniform, by the name it is held
    /// under. The vertex stage's where both declare it, as the uniform itself is.
    pub(crate) fn member(&self, held: &[u8]) -> Option<&'a Member> {
        let shaders = self.shaders;
        Stage::BOTH.into_iter().find_map(|stage| shaders[stage].members.get(held))
    }

    /// How much the stage reads of a uniform, by the name the shader declared it under: how many of
    /// its elements, counted from the first. None where it does not read it, which it does not
    /// where the name is something else's there -- an attribute's, say, beside the other stage's
    /// uniform.
    pub(crate) fn reads(&self, stage: Stage, uniform: &[u8]) -> Option<i32> {
        let another = self.symbols[stage]
            .get(uniform)
            .is_some_and(|sym| !matches!(sym.kind, SymbolKind::Uniform | SymbolKind::Sampler));
        self.shaders[stage].read.get(uniform).copied().filter(|_| !another)
    }
}

/// Whether two expressions are the same expression, token for token -- whatever line each was on.
fn same_expr(a: &Expr, b: &Expr) -> bool {
    a.kind.head() == b.kind.head() && a.kids().zip(b.kids()).all(|(x, y)| same_expr(x, y))
}

/// Whether an expression names any of `names`.
fn names_one_of(e: &Expr, names: &Map<Symbol>) -> bool {
    e.name().is_some_and(|n| names.contains_key(n)) || e.kids().any(|k| names_one_of(k, names))
}

/// The link as it is being made: the vertex shader's globals first, then the fragment shader's.
struct Linker<'a> {
    linked: Linked<'a>,
    /// The names declared so far and what each is: the vertex stage's table when both shaders have
    /// been read, and what the fragment stage's falls back on.
    shared: Map<Symbol>,
    /// A fragment shader's own global under a name the vertex shader gave an attribute. The two
    /// never meet -- an attribute is the vertex stage's alone -- and the driver links them as two
    /// things. A program may have `attribute vec4 color;` in one stage and `uniform lowp vec4
    /// color;` in the other, and with one table for both the fragment shader's read of its uniform
    /// was refused as a read of the attribute. The fragment stage resolves through this first.
    fragment_own: Map<Symbol>,
    vertex_constants: Map<&'a Global>,
}

/// Reads what the two shaders declare into one program's symbols, shared by both stages so that
/// the varyings and the uniforms line up.
pub(crate) fn link(shaders: &PerStage<Shader>) -> R<Linked<'_>> {
    let mut linker = Linker {
        linked: Linked {
            shaders,
            symbols: PerStage::default(),
            attributes: Vec::new(),
            varyings: Vec::new(),
            uniforms: Vec::new(),
            constants: Vec::new(),
            variables: PerStage::default(),
            vertex_varyings: Names::new(),
        },
        shared: Map::new(),
        fragment_own: Map::new(),
        vertex_constants: Map::new(),
    };
    for stage in Stage::BOTH {
        for g in &shaders[stage].globals {
            linker.declare(stage, g)?;
        }
    }
    let Linker { mut linked, shared, fragment_own, .. } = linker;
    let mut fragment = shared.clone();
    fragment.extend(fragment_own);
    linked.symbols = PerStage { vertex: shared, fragment };
    Ok(linked)
}

impl<'a> Linker<'a> {
    fn declare(&mut self, stage: Stage, g: &'a Global) -> R<()> {
        let sampler_or_uniform = if g.ty.is_sampler() { SymbolKind::Sampler } else { SymbolKind::Uniform };
        match (g.storage, stage, &g.init) {
            (Storage::Attribute, Stage::Fragment, _) => {
                return fail(cat!("attribute '", g.name, "' in a fragment shader"));
            }
            (Storage::Attribute, Stage::Vertex, _) => {
                if self.declares(g, Symbol::new(SymbolKind::Attribute, &g.ty)) {
                    self.linked.attributes.push(g);
                }
            }
            (Storage::Varying, stage, _) => {
                if stage == Stage::Vertex {
                    self.linked.vertex_varyings.insert(g.name.clone());
                }
                // Declared in both stages, as it must be, and listed once.
                let mut sym = Symbol::new(SymbolKind::Varying, &g.ty);
                sym.array = g.array;
                if self.declares(g, sym) {
                    self.linked.varyings.push(g);
                }
            }
            (Storage::Uniform, stage, _) => {
                let mut sym = Symbol::new(sampler_or_uniform, &g.ty);
                sym.array = g.array;
                if self.shared.contains_key(&g.name) {
                    if self.fragment_takes(stage, g, sym) {
                        self.linked.uniforms.push(g);
                    }
                } else {
                    self.shared.insert(g.name.clone(), sym);
                    self.linked.uniforms.push(g);
                }
            }
            // `const vec4 k = vec4(1.0);` can stay in the constant address space, which is the one
            // place an MSL free function can reach without being handed anything.
            (Storage::Const, stage, Some(init)) => self.constant(stage, g, init),
            // Everything else -- a plain global, or a `const` with no initialiser, which is not
            // legal GLSL but is what a generator may emit -- becomes this stage's own local.
            (Storage::Const, stage, None) | (Storage::Plain, stage, _) => {
                let variables = &mut self.linked.variables[stage];
                variables.in_order.push(g);
                variables.by_name.insert(g.name.clone(), g);
                let sym = Symbol::new(SymbolKind::GlobalVar, &g.ty);
                if self.shared.contains_key(&g.name) {
                    self.fragment_takes(stage, g, sym);
                } else {
                    self.shared.insert(g.name.clone(), sym);
                }
            }
        }
        Ok(())
    }

    /// Gives a name to the first declaration of it, and says whether this was the first.
    fn declares(&mut self, g: &Global, sym: Symbol) -> bool {
        if self.shared.contains_key(&g.name) {
            return false;
        }
        self.shared.insert(g.name.clone(), sym);
        true
    }

    /// Makes a fragment shader's global its own where the name is the vertex shader's attribute,
    /// and says whether it did. See `fragment_own`.
    fn fragment_takes(&mut self, stage: Stage, g: &Global, sym: Symbol) -> bool {
        let over_an_attribute = self.shared.get(&g.name).is_some_and(|s| s.kind == SymbolKind::Attribute);
        if stage == Stage::Vertex || self.fragment_own.contains_key(&g.name) || !over_an_attribute {
            return false;
        }
        self.fragment_own.insert(g.name.clone(), sym);
        true
    }

    fn constant(&mut self, stage: Stage, g: &'a Global, init: &Expr) {
        let sym = Symbol::new(SymbolKind::GlobalConst, &g.ty);
        match stage {
            Stage::Vertex => {
                if self.declares(g, sym) {
                    self.vertex_constants.insert(g.name.clone(), g);
                    self.linked.constants.push((g, stage));
                }
            }
            Stage::Fragment => {
                if self.fragment_own.contains_key(&g.name) {
                    return;
                }
                if !self.shared.contains_key(&g.name) {
                    self.shared.insert(g.name.clone(), sym);
                    self.linked.constants.push((g, stage));
                    return;
                }
                // A name the vertex shader has as well. GLSL gives a constant no linkage, so the
                // two are two things: `const float k = 1.0;` in one stage and `= 2.0` in the other,
                // or a struct under one name with a different shape in each. Only a constant that
                // says the very same thing in both -- the header a generator puts on every shader
                // -- is emitted once; any other is the fragment stage's own, under a spelling of
                // its own. A struct's is always its own, since each stage's struct is a type of its
                // own in MSL, and so is one made from a constant that is: the same words, another
                // value.
                if let Some(twin) = self.vertex_constants.get(&g.name)
                    && !matches!(g.ty, Type::Struct(_))
                    && twin.ty == g.ty
                    && twin.array == g.array
                    && twin.init.as_ref().is_some_and(|t| same_expr(t, init))
                    && !names_one_of(init, &self.fragment_own)
                {
                    return;
                }
                let own = Symbol { spelling: Some(cat!("ios32_fsk_", g.name)), ..sym };
                self.fragment_own.insert(g.name.clone(), own);
                self.linked.constants.push((g, stage));
            }
        }
    }
}
