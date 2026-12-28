//! The emitter: one stage's expressions and statements as MSL text.

use std::collections::BTreeMap;

use crate::ast::{BinOp, Decl, Expr, ExprKind, ForInit, Param, Stmt, StructDef, dimension};
use crate::link::{Symbol, SymbolKind};
use crate::stage::Stage;
use crate::text::{Map, Names, R, atoi, cat, fail, tail};
use crate::types::{Size, Structs, Type, is_texture_builtin, msl_safe, renamed_builtin, swizzle};

/// What a translation finds out about the program as it writes it.
#[derive(Default)]
pub(crate) struct Found {
    pub(crate) uses_discard: bool,
    pub(crate) uses_point_coord: bool,
    /// The fragment stage reads gl_LastFragData[0] (GL_EXT_shader_framebuffer_fetch), which is the
    /// entry point's [[color(0)]].
    pub(crate) uses_last_frag_data: bool,
    /// The fragment stage takes dFdy, whose sign is the render target's; see `Emitter::call`.
    pub(crate) uses_dfdy: bool,
    /// The vertex stage reads gl_InstanceIDEXT (GL_EXT_draw_instanced), which is the entry point's
    /// [[instance_id]].
    pub(crate) uses_instance_id: bool,
}

/// One of the shader's own functions, as a call to it is written.
#[derive(Clone)]
pub(crate) struct Helper {
    /// The name it is emitted under.
    pub(crate) name: Vec<u8>,
    /// The arguments after the call's own, carrying the globals it reaches.
    pub(crate) extra: Vec<u8>,
    pub(crate) returns: Type,
    /// What each of its own parameters takes, where that is not the argument as it is written.
    pub(crate) takes: Vec<Taken>,
}

/// What a parameter of a function takes of its argument.
#[derive(Clone)]
pub(crate) enum Taken {
    /// The argument.
    Plain,
    /// The texture, and the sampler beside it as an argument of its own.
    Sampler,
    /// A copy of the array, whose elements are of this type in MSL. See `declare::arrays_by_value`.
    Array { ty: Vec<u8>, size: i32 },
}

/// A stage's own functions, by name and under a name by how many parameters one takes: two
/// functions of one name may reach different globals. Under no count is the last one declared of
/// the name, which answers a call that matches none of them by its count.
#[derive(Default)]
pub(crate) struct UserFuncs(Map<BTreeMap<Option<usize>, Helper>>);

impl UserFuncs {
    pub(crate) fn declare(&mut self, name: &[u8], parameters: usize, helper: Helper) {
        let overloads = self.0.entry(name.to_vec()).or_default();
        overloads.insert(None, helper.clone());
        overloads.insert(Some(parameters), helper);
    }

    /// The overload a call with `arguments` arguments names.
    fn called(&self, name: &[u8], arguments: usize) -> Option<&Helper> {
        let overloads = self.0.get(name)?;
        overloads.get(&Some(arguments)).or_else(|| overloads.get(&None))
    }
}

/// What a helper function names: the globals, which have to be handed to it, and the functions it
/// calls, whose globals it has to be handed as well.
#[derive(Default)]
pub(crate) struct Reach {
    pub(crate) globals: Names,
    pub(crate) calls: Names,
}

/// What a piece of a shader is being written for, which decides what is kept of the names it uses
/// and how a call to one of the shader's own functions is spelled.
///
/// A helper is written twice. The call graph is not known until every helper has been read, and a
/// call site cannot be written before the callee's parameters are; so the first time is for what
/// the helper reaches and its text is thrown away, and the second is for the text.
pub(crate) enum Pass<'a> {
    /// A file-scope constant's initialiser, which is written before the stage's functions are and
    /// names none of them.
    Constant,
    /// A helper read for what it reaches.
    Discover(&'a mut Reach),
    /// A helper, or an initialiser inside main(), written with the stage's functions known.
    Write(&'a UserFuncs),
    /// The body of main(), written likewise, with the globals it names kept.
    Main { funcs: &'a UserFuncs, names: &'a mut Names },
}

pub(crate) struct Emitter<'a> {
    found: &'a mut Found,
    syms: &'a Map<Symbol>,
    stage: Stage,
    structs: Structs<'a>,
    pass: Pass<'a>,
    /// The parameters and locals in scope, and what each was declared as.
    scopes: Vec<Map<Type>>,
    /// See `local_spelling`.
    renames: Vec<Map<Vec<u8>>>,
}

impl<'a> Emitter<'a> {
    pub(crate) fn new(
        found: &'a mut Found,
        syms: &'a Map<Symbol>,
        structs: Structs<'a>,
        pass: Pass<'a>,
    ) -> Emitter<'a> {
        Emitter { found, syms, stage: structs.stage, structs, pass, scopes: Vec::new(), renames: Vec::new() }
    }

    /// A function's body, in a scope that holds its parameters.
    pub(crate) fn function(&mut self, params: &[Param], body: &[Stmt], out: &mut Vec<u8>) -> R<()> {
        self.push_scope();
        for p in params {
            self.declare(&p.name, &p.ty);
        }
        for s in body {
            self.stmt(s, out, 1)?;
        }
        self.pop_scope();
        Ok(())
    }

    /// Names a function's own parameters and locals so they shadow globals, the way they do in GLSL.
    pub(crate) fn push_scope(&mut self) {
        self.scopes.push(Map::new());
        self.renames.push(Map::new());
    }

    fn pop_scope(&mut self) {
        self.scopes.pop();
        self.renames.pop();
    }

    fn declare(&mut self, n: &[u8], ty: &Type) {
        if let Some(scope) = self.scopes.last_mut() {
            scope.insert(n.to_vec(), ty.clone());
        }
    }

    /// A local that hides a global MSL spells the same way: a sampler, which is a parameter of the
    /// very function the local lives in, or a file-scope constant or variable. GLSL starts the
    /// local's scope after its initialiser and C++ before it, so `lowp vec4 decal =
    /// texture2D(decal, v_uv3);` was a redefinition of the sampler parameter `decal` -- and a
    /// constant's would have been a read of the uninitialised local. Such a local gets a spelling of
    /// its own, and every use of it inside its scope follows.
    fn local_spelling(&self, n: &[u8]) -> Vec<u8> {
        if let Some(s) = self.syms.get(n)
            && matches!(s.kind, SymbolKind::Sampler | SymbolKind::GlobalConst | SymbolKind::GlobalVar)
        {
            return cat!("ios32l_", msl_safe(n));
        }
        msl_safe(n)
    }

    fn declare_local(&mut self, d: &Decl) {
        let n = &d.name;
        self.declare(n, &d.ty);
        let sp = self.local_spelling(n);
        if sp != msl_safe(n)
            && let Some(renames) = self.renames.last_mut()
        {
            renames.insert(n.to_vec(), sp);
        }
    }

    fn spelled(&self, n: &[u8]) -> Vec<u8> {
        for (scope, renames) in self.scopes.iter().zip(&self.renames).rev() {
            if !scope.contains_key(n) {
                continue;
            }
            return renames.get(n).cloned().unwrap_or_else(|| msl_safe(n));
        }
        msl_safe(n)
    }

    fn shadowed(&self, n: &[u8]) -> bool {
        self.scopes.iter().any(|scope| scope.contains_key(n))
    }

    /// The type an expression is of, or an array of, where it is known without working one out: a
    /// variable's, a member's and a function's are declared, and an operator's is not looked into.
    ///
    /// Asked where the text turns on it. `x.t` is the second of a vector's components, and of a
    /// struct that has one the member `t`.
    fn type_of(&self, e: &Expr) -> Option<&Type> {
        match &e.kind {
            ExprKind::Paren(x) | ExprKind::Index(x, _) | ExprKind::Cond(_, x, _) | ExprKind::Comma(_, x) => {
                self.type_of(x)
            }
            ExprKind::Assign(_, x, _) => self.type_of(x),
            ExprKind::Id(name) => match self.scopes.iter().rev().find_map(|scope| scope.get(name)) {
                Some(ty) => Some(ty),
                None => Some(&self.syms.get(name)?.ty),
            },
            ExprKind::Member(base, name) => {
                self.struct_of(base)?.members.iter().find(|m| m.name == *name).map(|m| &m.ty)
            }
            ExprKind::Call { callee, args } => Some(&self.user_funcs()?.called(callee, args.len())?.returns),
            _ => None,
        }
    }

    fn struct_of(&self, e: &Expr) -> Option<&'a StructDef> {
        if let ExprKind::Call { callee, .. } = &e.unwrapped().kind
            && let Some(def) = self.structs.find(callee)
        {
            return Some(def);
        }
        match self.type_of(e)? {
            Type::Struct(name) => self.structs.find(name),
            _ => None,
        }
    }

    pub(crate) fn expr(&mut self, e: &Expr) -> R<Vec<u8>> {
        match &e.kind {
            ExprKind::Num(text) => Ok(text.clone()),
            ExprKind::Id(name) => self.name(name, e.line),
            ExprKind::Paren(x) => Ok(cat!("(", self.expr(x)?, ")")),
            ExprKind::Unary(op, x) => Ok(cat!(op.spelling(), self.expr(x)?)),
            ExprKind::Post(op, x) => Ok(cat!(self.expr(x)?, op.spelling())),
            // GLSL's == and != compare the whole value; see ios32_eq.
            ExprKind::Binary(op, a, b) => match op {
                BinOp::Eq => Ok(cat!("ios32_eq(", self.expr(a)?, ", ", self.expr(b)?, ")")),
                BinOp::Ne => Ok(cat!("(!ios32_eq(", self.expr(a)?, ", ", self.expr(b)?, "))")),
                BinOp::Or
                | BinOp::Xor
                | BinOp::And
                | BinOp::Less
                | BinOp::Greater
                | BinOp::LessEq
                | BinOp::GreaterEq
                | BinOp::Add
                | BinOp::Sub
                | BinOp::Mul
                | BinOp::Div
                | BinOp::Mod => Ok(cat!("(", self.expr(a)?, " ", op.spelling(), " ", self.expr(b)?, ")")),
            },
            ExprKind::Assign(op, a, b) => Ok(cat!(self.expr(a)?, " ", op.spelling(), " ", self.expr(b)?)),
            ExprKind::Cond(c, yes, no) => {
                Ok(cat!("(", self.expr(c)?, " ? ", self.expr(yes)?, " : ", self.expr(no)?, ")"))
            }
            ExprKind::Member(base, name) => {
                // A swizzle, or a member of one of the shader's structs -- which was declared under
                // msl_safe's spelling, so it is read under it too. A struct's `bool filter` is
                // declared ios32r_filter, and read as setup.filter it was "no member named
                // 'filter'" and the program failed to link.
                let swz = !name.is_empty() && name.len() <= 4 && name.iter().all(|c| b"xyzwrgbastpq".contains(c));
                let components = swz.then(|| swizzle(name)).filter(|components| components != name);
                let components = components.filter(|_| self.struct_of(base).is_none());
                let member = components.unwrap_or_else(|| msl_safe(name));
                Ok(cat!(self.expr(base)?, ".", member))
            }
            ExprKind::Index(base, index) => self.index(base, index),
            ExprKind::Comma(a, b) => Ok(cat!("(", self.expr(a)?, ", ", self.expr(b)?, ")")),
            ExprKind::Call { callee, args } => self.call(callee, args),
            ExprKind::List(elements) => Ok(cat!("{", self.arguments(elements)?, "}")),
        }
    }

    fn index(&mut self, base: &Expr, index: &Expr) -> R<Vec<u8>> {
        // ES 2.0 without a draw-buffers extension has exactly one colour output, so gl_FragData[0]
        // names the same value as gl_FragColor and any other index names nothing at all. One
        // engine's fixed-function shader generator emits the array form, which arrives here as an
        // index of an identifier the rest of the translator has never heard of.
        if base.name() == Some(b"gl_FragData") && !self.shadowed(b"gl_FragData") {
            if self.stage == Stage::Vertex {
                return fail(cat!("gl_FragData is not available to a vertex shader"));
            }
            if index.number() != Some(b"0") {
                return fail(cat!("only gl_FragData[0] has a colour attachment behind it"));
            }
            return Ok(cat!("_fragColor"));
        }
        // GL_EXT_shader_framebuffer_fetch: what the colour attachment holds where the fragment is,
        // before the fragment writes it. Metal hands a fragment function that value as an argument
        // of its own, [[color(0)]] -- the programmable blending of Apple's GPUs -- and an ES 2.0
        // framebuffer has the one colour attachment, so element 0 is the only one there is. A
        // helper that reads it is handed it like the other built-ins main() holds.
        if base.name() == Some(b"gl_LastFragData") && !self.shadowed(b"gl_LastFragData") {
            if self.stage == Stage::Vertex {
                return fail(cat!("gl_LastFragData is not available to a vertex shader"));
            }
            if index.number() != Some(b"0") {
                return fail(cat!("only gl_LastFragData[0] has a colour attachment behind it"));
            }
            self.capture(b"gl_LastFragData");
            self.found.uses_last_frag_data = true;
            return Ok(cat!("_lastFragData"));
        }
        // An array of bool vectors is held as the integers glUniform sets, like one alone; see
        // `name`.
        if let Some(name) = base.name()
            && !self.shadowed(name)
            && let Some(Symbol { kind: SymbolKind::Uniform, ty: Type::BVec(size), .. }) = self.syms.get(name)
        {
            self.capture(name);
            return Ok(cat!("bool", size.count(), "(_u.", msl_safe(name), "[", self.expr(index)?, "])"));
        }
        // A varying declared as an array is an array of the struct the shader sees, indexed like
        // any other; the entry points spread it into members for the stage boundary. A literal
        // index past its end is still the shader's mistake and is said so.
        if let Some(name) = base.name()
            && !self.shadowed(name)
            && let Some(literal) = index.number()
            && let Some(sym) = self.syms.get(name)
            && sym.kind == SymbolKind::Varying
            && let Some(elements) = sym.array
        {
            let idx = atoi(literal);
            if idx < 0 || idx >= elements {
                return fail(cat!("varying '", name, "' has ", elements, " elements and is indexed at ", idx));
            }
        }
        Ok(cat!(self.expr(base)?, "[", self.expr(index)?, "]"))
    }

    pub(crate) fn stmt(&mut self, s: &Stmt, out: &mut Vec<u8>, depth: usize) -> R<()> {
        let pad = vec![b' '; depth * 4];
        match s {
            Stmt::Block(body) => {
                out.extend_from_slice(&cat!(pad, "{\n"));
                self.push_scope();
                for k in body {
                    self.stmt(k, out, depth + 1)?;
                }
                self.pop_scope();
                out.extend_from_slice(&cat!(pad, "}\n"));
            }
            Stmt::Expr(e) => out.extend_from_slice(&cat!(pad, self.expr(e)?, ";\n")),
            Stmt::Decl(decls) => {
                for d in decls {
                    out.extend_from_slice(&cat!(pad, self.decl_text(d)?));
                    out.extend_from_slice(b";\n");
                    self.declare_local(d);
                }
            }
            Stmt::If { cond, then, otherwise } => {
                out.extend_from_slice(&cat!(pad, "if (", self.expr(cond)?, ")\n"));
                self.stmt(then, out, depth + 1)?;
                if let Some(otherwise) = otherwise {
                    out.extend_from_slice(&cat!(pad, "else\n"));
                    self.stmt(otherwise, out, depth + 1)?;
                }
            }
            Stmt::For(l) => {
                self.push_scope();
                let mut init = Vec::new();
                match &l.init {
                    Some(ForInit::Declare(decls)) => {
                        // The first is written before a second is refused, as the C++ did.
                        let mut decls = decls.iter();
                        if let Some(d) = decls.next() {
                            init = self.decl_text(d)?;
                            self.declare_local(d);
                        }
                        if decls.next().is_some() {
                            return fail(cat!("only one loop variable is supported"));
                        }
                    }
                    Some(ForInit::Expr(e)) => init = self.expr(e)?,
                    None => {}
                }
                let cond = match &l.cond {
                    Some(c) => self.expr(c)?,
                    None => Vec::new(),
                };
                let step = match &l.step {
                    Some(c) => self.expr(c)?,
                    None => Vec::new(),
                };
                out.extend_from_slice(&cat!(pad, "for (", init, "; ", cond, "; ", step, ")\n"));
                self.stmt(&l.body, out, depth + 1)?;
                self.pop_scope();
            }
            Stmt::While { cond, body } => {
                out.extend_from_slice(&cat!(pad, "while (", self.expr(cond)?, ")\n"));
                self.stmt(body, out, depth + 1)?;
            }
            Stmt::DoWhile { body, cond } => {
                out.extend_from_slice(&cat!(pad, "do\n"));
                self.stmt(body, out, depth + 1)?;
                out.extend_from_slice(&cat!(pad, "while (", self.expr(cond)?, ");\n"));
            }
            Stmt::Return(value) => {
                let value = match value {
                    Some(v) => cat!(" ", self.expr(v)?),
                    None => Vec::new(),
                };
                out.extend_from_slice(&cat!(pad, "return", value, ";\n"));
            }
            Stmt::Discard => {
                self.found.uses_discard = true;
                out.extend_from_slice(&cat!(pad, "discard_fragment();\n"));
            }
            Stmt::Break => out.extend_from_slice(&cat!(pad, "break;\n")),
            Stmt::Continue => out.extend_from_slice(&cat!(pad, "continue;\n")),
        }
        Ok(())
    }

    fn decl_text(&mut self, d: &Decl) -> R<Vec<u8>> {
        let mut s = cat!(self.structs.msl_type(&d.ty)?, " ", self.local_spelling(&d.name), dimension(d.array));
        if let Some(init) = &d.init {
            s.extend_from_slice(&cat!(" = ", self.expr(init)?));
        }
        Ok(s)
    }

    /// Keeps a global the text names, where the pass is one that keeps them.
    fn capture(&mut self, n: &[u8]) {
        match &mut self.pass {
            Pass::Discover(reach) => reach.globals.insert(n.to_vec()),
            Pass::Main { names, .. } => names.insert(n.to_vec()),
            Pass::Constant | Pass::Write(_) => return,
        };
    }

    /// Keeps a call to what may be one of the shader's own functions, likewise.
    fn note_call(&mut self, func: &[u8]) {
        match &mut self.pass {
            Pass::Discover(reach) => reach.calls.insert(func.to_vec()),
            Pass::Constant | Pass::Write(_) | Pass::Main { .. } => return,
        };
    }

    /// The stage's own functions, once they are known.
    fn user_funcs(&self) -> Option<&'a UserFuncs> {
        match self.pass {
            Pass::Write(funcs) | Pass::Main { funcs, .. } => Some(funcs),
            Pass::Constant | Pass::Discover(_) => None,
        }
    }

    fn name(&mut self, n: &[u8], line: i32) -> R<Vec<u8>> {
        if self.shadowed(n) {
            return Ok(self.spelled(n));
        }
        // A built-in is a global as far as a helper is concerned: what it is spelled as below is a
        // member or a parameter of main(), and a helper that names one is handed it the way it is
        // handed a uniform. See `extra_params`. A shader may read gl_Position.w in a helper of its
        // own, where `_out` was undeclared.
        if n.starts_with(b"gl_") {
            self.capture(n);
        }
        let stage = self.stage;
        if n == b"gl_Position" {
            return match stage {
                Stage::Vertex => Ok(cat!("_out.position")),
                Stage::Fragment => fail(cat!("gl_Position is not available to a fragment shader")),
            };
        }
        if n == b"gl_PointSize" {
            return match stage {
                Stage::Vertex => Ok(cat!("_out.point_size")),
                Stage::Fragment => fail(cat!("gl_PointSize is not available to a fragment shader")),
            };
        }
        // GL_EXT_draw_instanced: which instance of the draw the vertex is in, counted from zero, and
        // zero for a draw that is not instanced. ES 3's gl_InstanceID is the same value, in a
        // language this does not read.
        if n == b"gl_InstanceIDEXT" {
            return match stage {
                Stage::Vertex => {
                    self.found.uses_instance_id = true;
                    Ok(cat!("_instanceID"))
                }
                Stage::Fragment => fail(cat!("gl_InstanceIDEXT is not available to a fragment shader")),
            };
        }
        if n == b"gl_FragColor" {
            return match stage {
                Stage::Vertex => fail(cat!("gl_FragColor is not available to a vertex shader")),
                Stage::Fragment => Ok(cat!("_fragColor")),
            };
        }
        if n == b"gl_FragCoord" {
            return match stage {
                Stage::Vertex => fail(cat!("gl_FragCoord is not available to a vertex shader")),
                Stage::Fragment => Ok(cat!("_in.position")),
            };
        }
        // The fragment's depth as the shader sets it: GL_EXT_frag_depth's spelling, and ES 3's. A
        // variable of the fragment function's own, starting at the depth the fragment already has,
        // so that a shader which writes it compiles and one which reads it back reads what it
        // wrote. It is not yet an output: Metal refuses a pipeline whose function writes depth into
        // a pass that has no depth attachment, and which passes have one is the runtime's to know.
        if n == b"gl_FragDepthEXT" || n == b"gl_FragDepth" {
            return match stage {
                Stage::Vertex => fail(cat!(n, " is not available to a vertex shader")),
                Stage::Fragment => Ok(cat!("_fragDepth")),
            };
        }
        // Read whole rather than an element at a time: see `index`.
        if n == b"gl_LastFragData" {
            return fail(cat!("gl_LastFragData is read an element at a time, as gl_LastFragData[0]"));
        }
        if n == b"gl_PointCoord" {
            self.found.uses_point_coord = true;
            return Ok(cat!("_pointCoord"));
        }
        if n == b"gl_FrontFacing" {
            return Ok(cat!("_frontFacing"));
        }
        if n == b"true" || n == b"false" {
            return Ok(n.to_vec());
        }
        if let Some(ty) = self.structs.type_named(n) {
            return self.structs.msl_type(&ty); // a constructor used as a value
        }

        let syms = self.syms;
        let Some(sym) = syms.get(n) else {
            return Ok(n.to_vec()); // a user function name, resolved at the call
        };
        self.capture(n);
        match sym.kind {
            // An attribute is the vertex stage's [[stage_in]]; a varying is a member of what the
            // vertex stage returns and of what the fragment stage is handed.
            SymbolKind::Attribute => match stage {
                Stage::Vertex => Ok(cat!("_in.", msl_safe(n))),
                Stage::Fragment => fail(cat!("attribute '", n, "' read by the fragment shader (line ", line, ")")),
            },
            SymbolKind::Varying => match stage {
                Stage::Vertex => Ok(cat!("_out.", msl_safe(n))),
                Stage::Fragment => Ok(cat!("_in.", msl_safe(n))),
            },
            SymbolKind::Uniform => match &sym.ty {
                Type::BVec(size) => Ok(cat!("bool", size.count(), "(_u.", msl_safe(n), ")")),
                Type::Void
                | Type::Float
                | Type::Int
                | Type::Bool
                | Type::Vec(_)
                | Type::IVec(_)
                | Type::Mat(_)
                | Type::Sampler(_)
                | Type::Struct(_) => Ok(cat!("_u.", msl_safe(n))),
            },
            SymbolKind::GlobalConst => Ok(sym.spelling.clone().unwrap_or_else(|| msl_safe(n))),
            SymbolKind::Sampler | SymbolKind::GlobalVar => Ok(msl_safe(n)),
        }
    }

    /// The arguments of a call, each as it is spelled, with a comma and a space between.
    fn arguments(&mut self, args: &[Expr]) -> R<Vec<u8>> {
        let mut s = Vec::new();
        for (i, k) in args.iter().enumerate() {
            if i != 0 {
                s.extend_from_slice(b", ");
            }
            s.extend_from_slice(&self.expr(k)?);
        }
        Ok(s)
    }

    /// The sampler that travels beside a texture: `s_smp` beside a uniform or a parameter `s`, and
    /// `x.t_smp` beside a struct's member `x.t`.
    fn sampler(&mut self, texture: &Expr) -> R<Vec<u8>> {
        match &texture.kind {
            ExprKind::Paren(x) => self.sampler(x),
            ExprKind::Index(base, index) => Ok(cat!(self.sampler(base)?, "[", self.expr(index)?, "]")),
            ExprKind::List(elements) => {
                let samplers = elements.iter().map(|e| self.sampler(e)).collect::<R<Vec<_>>>()?;
                Ok(cat!("{", samplers.join(&b", "[..]), "}"))
            }
            _ => Ok(cat!(self.expr(texture)?, "_smp")),
        }
    }

    /// What a struct's constructor takes: its members in order, and beside a texture its sampler.
    fn members(&mut self, def: &StructDef, args: &[Expr]) -> R<Vec<u8>> {
        let mut s = Vec::new();
        for (i, arg) in args.iter().enumerate() {
            s.extend_from_slice(&cat!(if i != 0 { ", " } else { "" }, self.expr(arg)?));
            if def.members.get(i).is_some_and(|m| m.ty.is_sampler()) {
                s.extend_from_slice(&cat!(", ", self.sampler(arg)?));
            }
        }
        Ok(s)
    }

    fn call(&mut self, func: &[u8], args: &[Expr]) -> R<Vec<u8>> {
        if is_texture_builtin(func) {
            return self.texture_call(func, args);
        }
        // A struct's constructor takes its members in order, which in MSL is aggregate
        // initialisation and not a call.
        let structs = self.structs;
        if let Some(def) = structs.find(func) {
            return Ok(cat!(structs.struct_spelling(&def.name), "{", self.members(def, args)?, "}"));
        }
        let ty = Type::builtin(func);
        let literal = |k: &Expr| k.number().is_some();
        // One argument to a matrix: see ios32_mat3. The overloads answer for every type it can be,
        // which this translator does not track.
        if let (Some(Type::Mat(_)), [only]) = (&ty, args) {
            return Ok(cat!("ios32_", func, "(", self.expr(only)?, ")"));
        }
        // Several arguments to a matrix: see ios32_mat4n. Whether they are its columns, its
        // elements or some of each is again nothing this translator tracks, so every such
        // constructor goes the one way -- but one written out in literals, which are its elements
        // and which MSL takes as they are.
        if let Some(Type::Mat(_)) = ty
            && args.len() >= 2
            && !args.iter().all(literal)
        {
            return Ok(cat!("ios32_", func, "n(", self.arguments(args)?, ")"));
        }
        // And one argument to a narrower vector, which GLSL answers with the first components --
        // `vec2(lightScreen)` of a vec4 -- and MSL refuses ("from vector 'float4' to vector
        // 'float2' of different size"). The same overloads splat a scalar and copy a vector of the
        // same size. A literal is a scalar and needs none of it.
        if let (
            Some(
                Type::Vec(Size::Two | Size::Three)
                | Type::IVec(Size::Two | Size::Three)
                | Type::BVec(Size::Two | Size::Three),
            ),
            [only],
        ) = (&ty, args)
            && !literal(only)
        {
            return Ok(cat!("ios32_", func, "(", self.expr(only)?, ")"));
        }
        // And several, the last of which GLSL may use only part of: `vec2(xs0, t)` with t a vec2 is
        // vec2(xs0, t.x). MSL takes every component of every argument and refuses the extra, and a
        // noise shader that samples `vec2(xs0, t)` does not link. Only where the last argument
        // could be a vector, and there are no more arguments than components -- a literal is a
        // scalar, and an exact constructor is written as is.
        //
        // Nor does MSL make one of a vector of another kind and what is left over, as
        // `vec4(cell, 0.0, 1.0)` with cell an ivec2 is.
        let of_another_kind = |k: &Expr| matches!(self.type_of(k), Some(Type::IVec(_) | Type::BVec(_)));
        if let Some(Type::Vec(size)) = ty
            && (2..=size.count() as usize).contains(&args.len())
            && (args.last().is_some_and(|k| !literal(k)) || args.iter().any(of_another_kind))
        {
            return Ok(cat!("ios32_", func, "(", self.arguments(args)?, ")"));
        }
        if let Some(ty) = self.structs.type_named(func) {
            return Ok(cat!(self.structs.msl_type(&ty)?, "(", self.arguments(args)?, ")"));
        }
        self.note_call(func);

        // The overload with as many parameters as the call has arguments first: two functions of
        // one name may reach different globals, and the one with the extra sampler is not the one
        // being called.
        let helper = self.user_funcs().and_then(|funcs| funcs.called(func, args.len()));
        let mut written = Vec::new();
        for (i, k) in args.iter().enumerate() {
            if i != 0 {
                written.extend_from_slice(b", ");
            }
            match helper.and_then(|helper| helper.takes.get(i)).unwrap_or(&Taken::Plain) {
                // An array read out of a uniform an element at a time is made here, where its type
                // is known; any other is copied as it stands.
                Taken::Array { ty, size } => written.extend_from_slice(&match &k.unwrapped().kind {
                    ExprKind::List(_) => cat!("ios32_array<", ty, ", ", size, ">{", self.expr(k.unwrapped())?, "}"),
                    _ => cat!("ios32_copied(", self.expr(k)?, ")"),
                }),
                // A sampler argument travels as a pair, exactly as it does in the parameter list
                // it is being passed to -- a uniform sampler, and a sampler parameter of the
                // function this call is written in, which was passed on alone: a helper handing
                // its sampler to another helper then matched no function, and a program with such a
                // pair of helpers failed to compile whether or not anything called them.
                Taken::Sampler => written.extend_from_slice(&cat!(self.expr(k)?, ", ", self.sampler(k)?)),
                Taken::Plain => written.extend_from_slice(&self.expr(k)?),
            }
        }

        // A call to one of the shader's own functions carries the globals that function reaches,
        // because an MSL free function cannot reach them.
        if let Some(helper) = helper {
            let extra = &helper.extra;
            let extra = if written.is_empty() && extra.starts_with(b", ") { tail(extra, 2) } else { extra };
            return Ok(cat!(helper.name, "(", written, extra, ")"));
        }

        // GL_OES_standard_derivatives' dFdy is the change from one window row to the one above it,
        // and Metal's dfdy the change to the next row of the target's memory. GL counts the rows
        // of a window from the bottom and Metal from the top, and only a texture's viewport is
        // mirrored to make them agree (see applyViewportAndScissor), so the two are the same on a
        // texture and opposite on the drawable: a normal made from dFdx and dFdy pointed into the
        // screen there. The entry point is handed which target it is drawing into, as it is for
        // gl_PointCoord, and gives the sign; a helper that takes the derivative is handed the sign
        // like a built-in. dFdx and fwidth are the same on either target.
        if func == b"dFdy" && self.stage == Stage::Fragment {
            self.capture(b"gl_ios32_dFdySign");
            self.found.uses_dfdy = true;
            return Ok(cat!("(_dfdySign * dfdy(", written, "))"));
        }

        let mut out = func;
        if let Some(renamed) = renamed_builtin(func) {
            out = renamed.as_bytes();
        }
        // atan(y, x) is atan2 in Metal; atan(x) keeps its name.
        if func == b"atan" && args.len() == 2 {
            out = b"atan2";
        }
        Ok(cat!(out, "(", written, ")"))
    }

    fn texture_call(&mut self, func: &[u8], args: &[Expr]) -> R<Vec<u8>> {
        // GL_EXT_shader_texture_lod's: the vertex shader's three with a level, which a fragment
        // shader takes under the extension's name, and three with a gradient. Its directive is
        // read and dropped like any other; an iPhone linked such a shader, and here the names went
        // through as calls to functions nobody defined, which Metal refused at the link.
        let func: &[u8] = match func {
            b"texture2DLodEXT" => b"texture2DLod",
            b"texture2DProjLodEXT" => b"texture2DProjLod",
            b"textureCubeLodEXT" => b"textureCubeLod",
            other => other,
        };
        let (texture, sampler) = match args.first().map(|arg| (arg, &arg.unwrapped().kind)) {
            Some((_, ExprKind::Id(name))) => {
                let shadowed = self.shadowed(name);
                if !shadowed && !self.syms.get(name).is_some_and(|s| s.kind == SymbolKind::Sampler) {
                    return fail(cat!("'", name, "' is not a sampler"));
                }
                if !shadowed {
                    self.capture(name);
                }
                (msl_safe(name), cat!(msl_safe(name), "_smp"))
            }
            // A struct a function was handed, with a sampler in it.
            Some((arg, ExprKind::Member(..) | ExprKind::Index(..))) => (self.expr(arg)?, self.sampler(arg)?),
            _ => return fail(cat!(func, " needs a named sampler as its first argument")),
        };
        let mut coord = match args.get(1) {
            Some(k) => self.expr(k)?,
            None => Vec::new(),
        };
        // A float, where every other texture built-in is a vec4: GLSL ES says so for these two and
        // the extension's shaders are written that way.
        if func == b"shadow2DEXT" || func == b"shadow2DProjEXT" {
            let helper = if func == b"shadow2DEXT" { "ios32_shadow(" } else { "ios32_shadow_proj(" };
            return Ok(cat!(helper, texture, ", ", coord, ")"));
        }
        let mut extra = Vec::new();
        if func == b"texture2DProj" || func == b"texture2DProjLod" || func == b"texture2DProjGradEXT" {
            coord = cat!("ios32_proj(", coord, ")");
        }
        if func == b"texture2DGradEXT" || func == b"texture2DProjGradEXT" || func == b"textureCubeGradEXT" {
            let (Some(dx), Some(dy)) = (args.get(2), args.get(3)) else {
                return fail(cat!(func, " needs two gradients"));
            };
            let kind = if func == b"textureCubeGradEXT" { "gradientcube(" } else { "gradient2d(" };
            extra = cat!(", ", kind, self.expr(dx)?, ", ", self.expr(dy)?, ")");
        } else if func == b"texture2DLod" || func == b"texture2DProjLod" || func == b"textureCubeLod" {
            let Some(level) = args.get(2) else {
                return fail(cat!(func, " needs a level-of-detail argument"));
            };
            extra = cat!(", level(", self.expr(level)?, ")");
        } else if let Some(bias) = args.get(2) {
            extra = cat!(", bias(", self.expr(bias)?, ")");
        }
        Ok(cat!(texture, ".sample(", sampler, ", ", coord, extra, ")"))
    }
}
