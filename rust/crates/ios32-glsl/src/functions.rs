//! A stage's functions: its helpers, each handed the globals it reaches, and its main().
//!
//! Metal has no global variables that a free function can reach. A helper function that reads a
//! uniform has to be handed it, so the globals each function touches are collected, following
//! calls, and turned into parameters.

use crate::ast::{Func, Param, Passing, dimension};
use crate::emit::{Emitter, Found, Helper, Pass, Reach, Taken, UserFuncs};
use crate::flatten::check_spread;
use crate::link::{Linked, SymbolKind};
use crate::stage::Stage;
use crate::text::{Names, R, cat, fail, tail};
use crate::types::msl_safe;

/// A stage's functions as MSL, and what its main() names.
pub(crate) struct Written {
    pub(crate) text: Vec<u8>,
    /// The globals main() itself names.
    pub(crate) main_names: Names,
}

/// Which side of a call the globals a helper reaches are being spelled for.
#[derive(Clone, Copy, PartialEq, Eq)]
enum Site {
    /// The helper's own parameter list, with types.
    Declaration,
    /// The arguments of a call to it.
    Call,
}

/// Everything each function touches, following calls. MSL free functions cannot see globals, so
/// this decides each one's extra parameters.
fn follow_calls(helpers: &mut [(&Func, Reach)]) {
    // Every overload of a name: a call is recorded by name alone, so a caller is given what any of
    // them reaches. A parameter more than it needs is harmless; one fewer than its callee takes
    // does not compile.
    //
    // Small call graphs; iterating to a fixed point is simpler than ordering them, and terminates
    // because the sets only grow.
    let mut changed = true;
    while changed {
        changed = false;
        for at in 0..helpers.len() {
            let Some((_, caller)) = helpers.get(at) else { continue };
            let reached: Vec<Vec<u8>> = helpers
                .iter()
                .filter(|(callee, _)| caller.calls.contains(&callee.name))
                .flat_map(|(_, callee)| callee.globals.difference(&caller.globals))
                .cloned()
                .collect();
            if let Some((_, caller)) = helpers.get_mut(at) {
                for g in reached {
                    changed |= caller.globals.insert(g);
                }
            }
        }
    }
}

/// What the copy of an array a helper is handed is called in its parameters.
fn copied(name: &[u8]) -> Vec<u8> {
    if name.is_empty() { Vec::new() } else { cat!("ios32a_", name) }
}

impl Linked<'_> {
    /// What a helper is handed in order to reach the globals it names, as parameters or as the
    /// arguments of a call.
    ///
    /// The stage's mutable globals come last and by reference, because they are locals of that
    /// stage's main() and a helper that assigns one has to assign the caller's copy. Walked out of
    /// `globals`, which is a sorted set, so the declaration and the call site agree on the order
    /// without either of them being told what it is.
    fn carried(&self, globals: &Names, site: Site, stage: Stage) -> R<Vec<u8>> {
        let structs = self.structs(stage);
        let symbols = &self.symbols[stage];
        let has = |n: &[u8]| globals.contains(n);
        let named = |kind: SymbolKind| globals.iter().any(|g| symbols.get(g).is_some_and(|sym| sym.kind == kind));
        let mut s = Vec::new();
        let mut put = |declared: &str, passed: &str| {
            s.extend_from_slice(match site {
                Site::Declaration => declared.as_bytes(),
                Site::Call => passed.as_bytes(),
            });
        };
        // A varying is a member of the entry point's stage_in struct in the fragment stage and of
        // its return struct in the vertex one, and an attribute is a member of stage_in. main()
        // already holds all three by reference, so a helper that names one is handed the same
        // reference and the emitter's `_in.x` / `_out.x` spelling needs no change at all.
        let (needs_in, needs_out) = match stage {
            Stage::Vertex => (
                named(SymbolKind::Attribute),
                has(b"gl_Position") || has(b"gl_PointSize") || named(SymbolKind::Varying),
            ),
            Stage::Fragment => {
                (has(b"gl_FragCoord") || named(SymbolKind::Attribute) || named(SymbolKind::Varying), false)
            }
        };
        if needs_in {
            match stage {
                Stage::Vertex => put(", thread Ios32VertexIn& _in", ", _in"),
                Stage::Fragment => put(", thread Ios32Varying& _in", ", _in"),
            }
        }
        if needs_out {
            put(", thread Ios32Varying& _out", ", _out");
        }
        if named(SymbolKind::Uniform) {
            put(", constant Ios32Uniforms& _u", ", _u");
        }
        // The built-ins main() holds, by the names the emitter gives them.
        if stage == Stage::Vertex && has(b"gl_InstanceIDEXT") {
            put(", int _instanceID", ", _instanceID");
        }
        if stage == Stage::Fragment {
            if has(b"gl_FragColor") {
                put(", thread float4& _fragColor", ", _fragColor");
            }
            if has(b"gl_FragDepthEXT") || has(b"gl_FragDepth") {
                put(", thread float& _fragDepth", ", _fragDepth");
            }
            if has(b"gl_PointCoord") {
                put(", float2 _pointCoord", ", _pointCoord");
            }
            if has(b"gl_FrontFacing") {
                put(", bool _frontFacing", ", _frontFacing");
            }
            // And the two main() is handed only when something of the stage reads them; see
            // `functions`.
            if has(b"gl_LastFragData") {
                put(", float4 _lastFragData", ", _lastFragData");
            }
            if has(b"gl_ios32_dFdySign") {
                put(", float _dfdySign", ", _dfdySign");
            }
        }
        for g in &self.uniforms {
            if !g.ty.is_sampler() || !globals.contains(&g.name) {
                continue;
            }
            let name = msl_safe(&g.name);
            s.extend_from_slice(&match site {
                Site::Declaration => cat!(", ", structs.msl_type(&g.ty)?, " ", name, ", sampler ", name, "_smp"),
                Site::Call => cat!(", ", name, ", ", name, "_smp"),
            });
        }
        for g in globals {
            let Some(v) = self.variables[stage].by_name.get(g) else { continue };
            let name = msl_safe(&v.name);
            s.extend_from_slice(&match (site, v.array) {
                (Site::Call, _) => cat!(", ", name),
                (Site::Declaration, Some(size)) => {
                    cat!(", thread ", structs.msl_type(&v.ty)?, " (&", name, ")[", size, "]")
                }
                (Site::Declaration, None) => cat!(", thread ", structs.msl_type(&v.ty)?, "& ", name),
            });
        }
        Ok(s)
    }

    /// Parameters of a helper: its own, then the globals it reaches.
    fn helper_params(&self, f: &Func, reached: &Names, stage: Stage) -> R<Vec<u8>> {
        let structs = self.structs(stage);
        let mut p = Vec::new();
        for d in &f.params {
            if !p.is_empty() {
                p.extend_from_slice(b", ");
            }
            let (ty, name) = (structs.msl_type(&d.ty)?, msl_safe(&d.name));
            p.extend_from_slice(&match (d.passing, d.array) {
                (_, Some(_)) if d.ty.is_sampler() => {
                    return fail(cat!("function '", f.name, "' takes an array of samplers, '", d.name, "'"));
                }
                (Passing::Value, None) => cat!(ty, " ", name),
                (Passing::Reference, None) => cat!(ty, " thread& ", name),
                // The copy, which the body has by the parameter's own name: see `copies`.
                (Passing::Value, Some(size)) => cat!("ios32_array<", ty, ", ", size, "> ", copied(&d.name)),
                (Passing::Reference, Some(size)) => cat!("thread ", ty, " (&", name, ")[", size, "]"),
            });
            if d.ty.is_sampler() {
                p.extend_from_slice(&cat!(", sampler ", name, "_smp"));
            }
        }
        let ex = self.carried(reached, Site::Declaration, stage)?;
        let ex = if p.is_empty() && ex.starts_with(b", ") { tail(&ex, 2) } else { &ex };
        p.extend_from_slice(ex);
        Ok(p)
    }

    /// The arrays a helper was handed copies of, under the names its body has for them.
    fn copies(&self, f: &Func, stage: Stage) -> R<Vec<u8>> {
        let structs = self.structs(stage);
        let mut s = Vec::new();
        for d in f.params.iter().filter(|d| d.passing == Passing::Value && !d.name.is_empty()) {
            let Some(size) = d.array else { continue };
            let (ty, name) = (structs.msl_type(&d.ty)?, msl_safe(&d.name));
            s.extend_from_slice(&cat!("    thread ", ty, " (&", name, ")[", size, "] = ", copied(&d.name), ".v;\n"));
        }
        Ok(s)
    }

    /// What each parameter of a helper takes of its argument.
    fn takes(&self, f: &Func, stage: Stage) -> R<Vec<Taken>> {
        let structs = self.structs(stage);
        let taken = |d: &Param| match d.array {
            Some(size) if d.passing == Passing::Value => Ok(Taken::Array { ty: structs.msl_type(&d.ty)?, size }),
            _ if d.ty.is_sampler() => Ok(Taken::Sampler),
            _ => Ok(Taken::Plain),
        };
        f.params.iter().map(taken).collect()
    }

    /// Helper functions of a stage, then its main, wrapped so that an early return still gets the
    /// clip-space fixup.
    pub(crate) fn functions(&self, found: &mut Found, stage: Stage) -> R<Written> {
        let structs = self.structs(stage);
        let symbols = &self.symbols[stage];
        let variables = &self.variables[stage];
        let funcs = &self.shaders[stage].funcs;

        // First pass: discover what each helper names, with the output thrown away.
        let mut helpers: Vec<(&Func, Reach)> = Vec::new();
        for f in funcs.iter().filter(|f| !f.is_main()) {
            let mut reach = Reach::default();
            Emitter::new(found, symbols, structs, Pass::Discover(&mut reach)).function(
                &f.params,
                &f.body,
                &mut Vec::new(),
            )?;
            helpers.push((f, reach));
        }
        follow_calls(&mut helpers);

        let mut table = UserFuncs::default();
        for (f, reach) in &helpers {
            for g in &reach.globals {
                let Some(sym) = symbols.get(g) else { continue };
                // A file-scope variable of the *other* stage. GLSL gives these no linkage, so this
                // is a shader that names one it never declared -- which the driver refuses too,
                // and which is worth a sentence rather than a Metal compiler message about an
                // identifier the guest never wrote.
                if sym.kind == SymbolKind::GlobalVar && !variables.by_name.contains_key(g) {
                    return fail(cat!("function '", f.name, "' names '", g, "', which this stage does not declare"));
                }
            }
            // By its name and by how many parameters it takes, which is how a call finds the
            // overload it names; see the call site.
            let name = cat!(stage.helper_prefix(), f.name);
            let extra = self.carried(&reach.globals, Site::Call, stage)?;
            let helper = Helper { name, extra, returns: f.ret.clone(), takes: self.takes(f, stage)? };
            table.declare(&f.name, f.params.len(), helper);
        }

        let mut text = Vec::new();
        for (f, reach) in &helpers {
            let ret = structs.msl_type(&f.ret)?;
            let params = self.helper_params(f, &reach.globals, stage)?;
            text.extend_from_slice(&cat!(ret, " ", stage.helper_prefix(), f.name, "(", params, ") {\n"));
            text.extend_from_slice(&self.copies(f, stage)?);
            Emitter::new(found, symbols, structs, Pass::Write(&table)).function(&f.params, &f.body, &mut text)?;
            text.extend_from_slice(b"}\n\n");
        }

        // main becomes a plain function taking the stage's structs by reference, so that an early
        // return from it still runs the clip-space fixup the entry point appends.
        let mut sig = cat!("static void ", stage.main_name(), "(");
        sig.extend_from_slice(match stage {
            Stage::Vertex => b"thread Ios32VertexIn& _in, thread Ios32Varying& _out".as_slice(),
            Stage::Fragment => {
                b"thread Ios32Varying& _in, thread float4& _fragColor, float2 _pointCoord, bool _frontFacing"
            }
        });
        sig.extend_from_slice(b", constant Ios32Uniforms& _u");
        for g in &self.uniforms {
            if !g.ty.is_sampler() {
                continue;
            }
            let name = msl_safe(&g.name);
            sig.extend_from_slice(&cat!(", ", structs.msl_type(&g.ty)?, " ", name, ", sampler ", name, "_smp"));
        }
        // The rest is written before the signature is finished, because three of the parameters are
        // there only when something in the stage reads them -- the fragment's colour already in the
        // attachment and sign of dFdy, and the vertex's instance -- and that is known once main()
        // has been written. A program that reads none is translated as it always was.
        let mut inner = Vec::new();
        // See gl_FragDepthEXT in `Emitter::name`.
        if stage == Stage::Fragment {
            inner.extend_from_slice(b"    float _fragDepth = _in.position.z;\n    (void)_fragDepth;\n");
        }
        // The stage's own file-scope variables, declared here because this is the invocation they
        // belong to. GLSL zero-initialises them and MSL does not, so the ones with no initialiser
        // of their own get a zero -- a shader that reads before it writes then reads what it would
        // have read on the driver rather than whatever was on the stack.
        for g in &variables.in_order {
            inner.extend_from_slice(&cat!(
                "    ",
                structs.msl_type(&g.ty)?,
                " ",
                msl_safe(&g.name),
                dimension(g.array)
            ));
            match (g.array, &g.init) {
                (None, Some(init)) => {
                    let value = Emitter::new(found, symbols, structs, Pass::Write(&table)).expr(init)?;
                    inner.extend_from_slice(&cat!(" = ", value));
                }
                (None, None) => inner.extend_from_slice(&cat!(" = ", structs.zero_of(&g.ty)?)),
                // An array: one zero per element, which is the only form MSL takes and the only one
                // GLSL ES 1.00 can have needed, since it has no array initialisers.
                (Some(elements), _) => {
                    check_spread(&g.name, elements)?;
                    inner.extend_from_slice(b" = {");
                    for i in 0..elements {
                        inner.extend_from_slice(&cat!(if i != 0 { ", " } else { "" }, structs.zero_of(&g.ty)?));
                    }
                    inner.push(b'}');
                }
            }
            inner.extend_from_slice(b";\n");
        }
        let Some(main) = self.shaders[stage].main() else {
            return fail(cat!("the ", stage.name(), " shader has no main()"));
        };
        // What main() itself names is kept: the globals an initialiser above names are not part of
        // it.
        let mut main_names = Names::new();
        let mut body = Emitter::new(found, symbols, structs, Pass::Main { funcs: &table, names: &mut main_names });
        body.function(&[], &main.body, &mut inner)?;
        inner.extend_from_slice(b"}\n\n");
        if stage == Stage::Fragment {
            if found.uses_last_frag_data {
                sig.extend_from_slice(b", float4 _lastFragData");
            }
            if found.uses_dfdy {
                sig.extend_from_slice(b", float _dfdySign");
            }
        }
        if stage == Stage::Vertex && found.uses_instance_id {
            sig.extend_from_slice(b", int _instanceID");
        }
        text.extend_from_slice(&cat!(sig, ") {\n"));
        text.extend_from_slice(&inner);
        Ok(Written { text, main_names })
    }
}
