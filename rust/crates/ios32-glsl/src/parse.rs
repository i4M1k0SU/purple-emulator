//! The parser: tokens to globals, functions and structs.
//!
//! A real parser rather than a set of regular expressions. A textual rewrite that mangles one
//! expression still produces a shader that compiles and draws, and the result is a picture that is
//! subtly wrong with nothing to point at; parsing means anything outside the subset is a named error
//! at translation time.

use crate::ast::{
    AssignOp, BinOp, Decl, Expr, ExprKind, For, ForInit, Func, Global, IncDec, Param, Passing, Shader, Stmt, Storage,
    StructDef, UnOp,
};
use crate::fold::{ArraySize, Count, arithmetic, fold};
use crate::lex::{Tk, Tok};
use crate::stage::Stage;
use crate::text::{Map, NEST_LIMIT, R, cat, fail};
use crate::types::{Structs, Type, is_precision};

/// An expression as the parser hands it up its calls: the node on the heap it will stay in, which is
/// a pointer to move. Handed up by value, each of the five calls a pair of parentheses takes kept
/// room in its frame for the nodes it made, and a level of them was 2.3 KB of the stack, measured;
/// it is 1 KB this way, which is what lets `NEST_LIMIT` be what it is. A node a statement, a
/// declaration or a call's argument holds is taken off the heap there.
type Node = Box<Expr>;

pub(crate) struct Parser {
    t: Vec<Tok>,
    i: usize,
    /// For the words of a refusal, and for the spelling of the stage's structs.
    stage: Stage,
    globals: Vec<Global>,
    funcs: Vec<Func>,
    /// The structs declared so far: a declaration after one can use its name.
    structs: Vec<StructDef>,
    const_ints: Map<i32>,
    /// How many of the parser's calls of itself are inside one another; see `nested`.
    depth: u32,
    end: Tok,
}

impl Parser {
    pub(crate) fn new(toks: Vec<Tok>, stage: Stage) -> Parser {
        Parser {
            t: toks,
            i: 0,
            stage,
            globals: Vec::new(),
            funcs: Vec::new(),
            structs: Vec::new(),
            const_ints: Map::new(),
            depth: 0,
            end: Tok { k: Tk::End, s: Vec::new(), line: 0 },
        }
    }

    /// The shader the tokens are, or the first thing about them that is not one.
    pub(crate) fn parse(mut self) -> R<Shader> {
        while self.peek().k != Tk::End {
            if self.at(b"precision") {
                // `precision mediump float;` -- nothing to carry over. A source that ends inside
                // one has no ';' to find, and is told so.
                while !self.at(b";") && self.peek().k != Tk::End {
                    self.next();
                }
                self.expect(b";")?;
                continue;
            }
            if self.at(b"invariant") {
                self.next();
            }

            // The fixed function's own word, for GL_FLAT: GLSL ES 1.00 has none, and `flat` is
            // reserved in it.
            let flat = self.at(b"ios32_flat");
            if flat {
                self.next();
                if !self.at(b"varying") {
                    return fail(cat!("ios32_flat is a varying's"));
                }
            }

            let mut st = Storage::Plain;
            if self.at(b"attribute") {
                self.next();
                st = Storage::Attribute;
            } else if self.at(b"varying") {
                self.next();
                st = Storage::Varying;
            } else if self.at(b"uniform") {
                self.next();
                st = Storage::Uniform;
            } else if self.at(b"const") {
                self.next();
                st = Storage::Const;
            }
            if is_precision(&self.peek().s) {
                self.next();
            }

            let ty = self.type_name()?;
            if self.declares_a_type_alone(&ty) {
                continue;
            }
            let mut name = self.identifier()?;

            if self.at(b"(") {
                // function prototype or definition
                if st != Storage::Plain {
                    return fail(cat!("qualifier on function ", name));
                }
                let mut f = Func { ret: ty, name, params: Vec::new(), body: Vec::new() };
                self.expect(b"(")?;
                if !self.at(b")") {
                    loop {
                        // Parameter qualifiers: `out` and `inout` become references in MSL, `in` is
                        // the default and `const` changes nothing here. GLSL ES 1.00 lets a
                        // parameter carry a `const`, a direction and a precision, in that order --
                        // `const in mat4 m` -- so they are read until there are no more, in any
                        // order.
                        let mut passing = Passing::Value;
                        loop {
                            if self.at(b"const") || self.at(b"in") {
                                self.next();
                                continue;
                            }
                            if self.at(b"out") || self.at(b"inout") {
                                self.next();
                                passing = Passing::Reference;
                                continue;
                            }
                            if is_precision(&self.peek().s) {
                                self.next();
                                continue;
                            }
                            break;
                        }
                        let ty = self.type_name()?;
                        let name = if self.peek().k == Tk::Id { self.identifier()? } else { Vec::new() };
                        let array = self.brackets()?;
                        f.params.push(Param { ty, name, array, passing });
                        if self.at(b",") {
                            self.next();
                            continue;
                        }
                        break;
                    }
                }
                self.expect(b")")?;
                if self.at(b";") {
                    self.next();
                    continue; // prototype: MSL needs none
                }
                f.body = self.block()?;
                self.funcs.push(f);
                continue;
            }

            // One or more variable declarators sharing a type.
            loop {
                let mut g = Global::new(st, ty.clone(), name.clone());
                g.flat = flat;
                g.array = self.brackets()?;
                if self.at(b"=") {
                    self.next();
                    // `const int N = 9;`, remembered so that a size after it may name it. See
                    // array_size. One engine declares its count without `const`, as a plain
                    // file-scope int with a literal, and sizes by it all the same.
                    let init = *self.assignment()?;
                    if st == Storage::Const || (st == Storage::Plain && init.number().is_some()) {
                        self.keep_const(&ty, &name, &init);
                    }
                    g.init = Some(init);
                }
                self.globals.push(g);
                if self.at(b",") {
                    self.next();
                    name = self.identifier()?;
                    continue;
                }
                break;
            }
            self.expect(b";")?;
        }
        Ok(Shader { globals: self.globals, funcs: self.funcs, structs: self.structs, ..Shader::default() })
    }

    /// The structs read so far, which are the types a declaration after them can name.
    fn structs(&self) -> Structs<'_> {
        Structs { list: &self.structs, stage: self.stage }
    }

    fn is_type_name(&self, s: &[u8]) -> bool {
        self.structs().is_type_name(s)
    }

    /// Remembers an int constant's value, so that an array's size after it may name it.
    fn keep_const(&mut self, ty: &Type, name: &[u8], init: &Expr) {
        if *ty == Type::Int
            && let Some(ArraySize(v)) = fold(init, &self.const_ints)
        {
            self.const_ints.insert(name.to_vec(), v);
        }
    }

    /// Whether a declaration ends where its type does, `struct L { ... };`, and is read past if so.
    fn declares_a_type_alone(&mut self, ty: &Type) -> bool {
        let alone = matches!(ty, Type::Struct(_)) && self.at(b";");
        if alone {
            self.next();
        }
        alone
    }

    /// `struct Name { type member; ... }`, which stands wherever a type's name does: alone, or in
    /// front of what is declared of it, as in `uniform struct Light { ... } light[2];`. Registered
    /// as it is read so that the declarations after it can use the name, where it has one. One that
    /// has none gets a name no shader can write.
    fn struct_type(&mut self) -> R<Type> {
        self.expect(b"struct")?;
        let name = if self.at(b"{") { cat!(self.structs.len()) } else { self.identifier()? };
        let mut def = StructDef { name, members: Vec::new() };
        if self.is_type_name(&def.name) {
            return fail(cat!("struct '", def.name, "' is declared twice"));
        }
        self.expect(b"{")?;
        while !self.at(b"}") {
            if is_precision(&self.peek().s) {
                self.next();
            }
            let ty = self.type_name()?;
            loop {
                let mut m = Decl::new(ty.clone());
                m.name = self.identifier()?;
                m.array = self.brackets()?;
                def.members.push(m);
                if self.at(b",") {
                    self.next();
                    continue;
                }
                break;
            }
            self.expect(b";")?;
        }
        self.expect(b"}")?;
        if def.members.is_empty() {
            return fail(cat!("struct '", def.name, "' has no members"));
        }
        let ty = Type::Struct(def.name.clone());
        self.structs.push(def);
        Ok(ty)
    }

    // ------------------------------------------------------------- nesting
    //
    // Two things hold a source to `NEST_LIMIT`. The parser calls itself for a statement in a
    // statement, for the right of an assignment and so for whatever stands in brackets, and for the
    // operand of a prefix operator, and counts those as it goes down: `nested`. And a run of
    // operators makes a tree as deep as it is long with no call inside a call at all -- `a + a +
    // a`, `v.xy.yx.xy`, `f(x)[0][1]` -- which everything that walks the tree afterwards then goes
    // down: `over`, where each node is made.

    fn too_deep<T>(&self, line: i32) -> R<T> {
        fail(cat!(self.stage.name(), " shader: nested more than ", NEST_LIMIT, " deep on line ", line))
    }

    /// Reads what `inner` reads one level further in, where `line` is.
    fn nested<T>(&mut self, line: i32, inner: impl FnOnce(&mut Parser) -> R<T>) -> R<T> {
        self.depth += 1;
        if self.depth > NEST_LIMIT {
            return self.too_deep(line);
        }
        let read = inner(self);
        self.depth -= 1;
        read
    }

    /// A node whose kids are all read: one deeper than the deepest of them.
    fn over(&self, kind: ExprKind, line: i32) -> R<Node> {
        let e = Expr::over(kind, line);
        if e.depth > NEST_LIMIT {
            return self.too_deep(e.line);
        }
        Ok(Box::new(e))
    }

    // -------------------------------------------------------- token helpers

    /// The token `n` ahead; the last one, which is the end, for anything past it.
    fn peek_at(&self, n: usize) -> &Tok {
        let last = self.t.len().saturating_sub(1);
        self.t.get(self.i.saturating_add(n).min(last)).unwrap_or(&self.end)
    }

    fn peek(&self) -> &Tok {
        self.peek_at(0)
    }

    /// Steps over the current token and answers where it was. The end is never stepped over.
    fn next(&mut self) -> usize {
        let was = self.i;
        if self.i + 1 < self.t.len() {
            self.i += 1;
        }
        was
    }

    fn tok(&self, i: usize) -> &Tok {
        self.t.get(i).unwrap_or(&self.end)
    }

    /// Steps over the current token and answers its text.
    fn next_text(&mut self) -> Vec<u8> {
        let was = self.next();
        self.tok(was).s.clone()
    }

    fn next_line(&mut self) -> i32 {
        let was = self.next();
        self.tok(was).line
    }

    fn at(&self, s: &[u8]) -> bool {
        let t = self.peek();
        t.s == s && t.k != Tk::Num
    }

    fn expect(&mut self, s: &[u8]) -> R<()> {
        if !self.at(s) {
            let t = self.peek();
            return fail(cat!(self.stage.name(), " shader: expected '", s, "' but found '", t.s, "' on line ", t.line));
        }
        self.next();
        Ok(())
    }

    fn identifier(&mut self) -> R<Vec<u8>> {
        let t = self.peek();
        if t.k != Tk::Id {
            return fail(cat!(self.stage.name(), " shader: expected a name, found '", t.s, "' on line ", t.line));
        }
        Ok(self.next_text())
    }

    fn type_name(&mut self) -> R<Type> {
        if is_precision(&self.peek().s) {
            self.next();
        }
        if self.at(b"struct") {
            return self.nested(self.peek().line, Parser::struct_type);
        }
        let t = self.peek();
        let Some(ty) = self.structs().type_named(&t.s) else {
            return fail(cat!(self.stage.name(), " shader: '", t.s, "' is not a type (line ", t.line, ")"));
        };
        self.next();
        Ok(ty)
    }

    /// The brackets after a declared name and the size between them, where the name has them.
    fn brackets(&mut self) -> R<Option<i32>> {
        if !self.at(b"[") {
            return Ok(None);
        }
        self.next();
        let size = self.array_size()?;
        self.expect(b"]")?;
        Ok(Some(size))
    }

    /// An array's size: a number, or a `const int` declared before it with a number -- which GLSL
    /// ES allows wherever a constant expression goes. One library's blur filters size their varyings
    /// that way, `varying highp vec2 blurCoordinates[GAUSSIAN_SAMPLES];`.
    ///
    /// And a little arithmetic over those, because a size is a constant expression and engines write
    /// one: `uniform vec4 u_matrixPalette[SKINNING_JOINT_COUNT * 3];`. Counted as it is read; see
    /// `fold` for why, and for what it is counted in.
    ///
    /// At least one: GLSL ES 1.00 has an array's size be "an integral constant expression ...
    /// greater than zero" (4.1.9), and a compiler of the time refused `[0]` and `[1-2]`. This took
    /// both, and each went wrong further on in a way of its own -- see `reflect::lay_out`.
    fn array_size(&mut self) -> R<i32> {
        let line = self.peek().line;
        let ArraySize(size) = self.const_sum()?;
        if size < 1 {
            return fail(cat!(
                self.stage.name(),
                " shader: an array of ",
                size,
                " elements (line ",
                line,
                "); an array's size is a constant greater than zero"
            ));
        }
        Ok(size)
    }

    fn const_atom(&mut self) -> R<ArraySize> {
        if self.at(b"(") {
            self.next();
            let v = self.nested(self.peek().line, Parser::const_sum)?;
            self.expect(b")")?;
            return Ok(v);
        }
        if self.peek().k == Tk::Id
            && let Some(&v) = self.const_ints.get(&self.peek().s)
        {
            self.next();
            return Ok(ArraySize::int(v));
        }
        if self.peek().k != Tk::Num {
            return fail(cat!("expected an array size"));
        }
        let text = self.next_text();
        ArraySize::literal(&text).map_or_else(|| fail(cat!("expected an array size")), Ok)
    }

    /// The operands of `+` and `-`, or of `*` and `/`, each read by `operand`, counted as they come.
    fn const_terms(&mut self, ops: [BinOp; 2], operand: fn(&mut Parser) -> R<ArraySize>) -> R<ArraySize> {
        let mut v = operand(self)?;
        while let Some(op) = self.operator(BinOp::read).filter(|op| ops.contains(op)) {
            self.next();
            let r = operand(self)?;
            let Some(next) = arithmetic(op, v, r) else {
                return fail(cat!("an array size divides by zero"));
            };
            v = next;
        }
        Ok(v)
    }

    fn const_product(&mut self) -> R<ArraySize> {
        self.const_terms([BinOp::Mul, BinOp::Div], Parser::const_atom)
    }

    fn const_sum(&mut self) -> R<ArraySize> {
        self.const_terms([BinOp::Add, BinOp::Sub], Parser::const_product)
    }

    // ---------------------------------------------------------- statements

    #[inline(never)]
    fn block(&mut self) -> R<Vec<Stmt>> {
        self.expect(b"{")?;
        let mut out = Vec::new();
        while !self.at(b"}") {
            if self.peek().k == Tk::End {
                return fail(cat!("unterminated block"));
            }
            out.push(self.statement()?);
        }
        self.expect(b"}")?;
        Ok(out)
    }

    fn starts_declaration(&self) -> bool {
        let s = &self.peek().s;
        s == b"const" || s == b"struct" || is_precision(s) || self.is_type_name(s)
    }

    fn statement(&mut self) -> R<Stmt> {
        self.nested(self.peek().line, Parser::statement_here)
    }

    /// The one statement an `if` or a loop governs.
    ///
    /// Out of line for the stack's sake, as `block` is: each place a statement was read into was
    /// room of its own in `statement_here`'s frame, which came to 3.5 KB for every level a source
    /// nested when a statement was a struct of every field any statement has -- measured with the
    /// limit off, against a few hundred bytes in the C++.
    #[inline(never)]
    fn governed(&mut self) -> R<Box<Stmt>> {
        Ok(Box::new(self.statement()?))
    }

    /// `( expression )`, as an `if` and a loop have their condition.
    fn condition(&mut self) -> R<Expr> {
        self.expect(b"(")?;
        let cond = *self.expression()?;
        self.expect(b")")?;
        Ok(cond)
    }

    fn statement_here(&mut self) -> R<Stmt> {
        if self.at(b"{") {
            return Ok(Stmt::Block(self.block()?));
        }
        if self.at(b"if") {
            self.next();
            let cond = self.condition()?;
            let then = self.governed()?;
            let otherwise = if self.at(b"else") {
                self.next();
                Some(self.governed()?)
            } else {
                None
            };
            return Ok(Stmt::If { cond, then, otherwise });
        }
        if self.at(b"for") {
            self.next();
            return Ok(Stmt::For(self.for_loop()?));
        }
        if self.at(b"while") {
            self.next();
            let cond = self.condition()?;
            return Ok(Stmt::While { cond, body: self.governed()? });
        }
        if self.at(b"do") {
            self.next();
            let body = self.governed()?;
            self.expect(b"while")?;
            let cond = self.condition()?;
            self.expect(b";")?;
            return Ok(Stmt::DoWhile { body, cond });
        }
        if self.at(b"return") {
            self.next();
            let value = if self.at(b";") { None } else { Some(*self.expression()?) };
            self.expect(b";")?;
            return Ok(Stmt::Return(value));
        }
        for (word, jump) in
            [(b"discard".as_slice(), Stmt::Discard), (b"break", Stmt::Break), (b"continue", Stmt::Continue)]
        {
            if self.at(word) {
                self.next();
                self.expect(b";")?;
                return Ok(jump);
            }
        }
        if self.at(b";") {
            self.next();
            return Ok(Stmt::Block(Vec::new()));
        }
        // `precision highp float;` inside a function. The grammar has it as a declaration, which a
        // statement may be, and it holds for the block it is in; a shader may say it as the first
        // line of main() rather than at the top of the file. Nothing to carry over here either: a
        // declaration that declares nothing.
        if self.at(b"precision") && is_precision(&self.peek_at(1).s) {
            self.next();
            self.next();
            self.type_name()?;
            self.expect(b";")?;
            return Ok(Stmt::Decl(Vec::new()));
        }
        if self.starts_declaration() {
            let decls = self.declarators()?;
            self.expect(b";")?;
            return Ok(Stmt::Decl(decls));
        }
        let e = *self.expression()?;
        self.expect(b";")?;
        Ok(Stmt::Expr(e))
    }

    /// What follows `for`.
    #[inline(never)]
    fn for_loop(&mut self) -> R<Box<For>> {
        self.expect(b"(")?;
        let mut init = None;
        if !self.at(b";") {
            init = Some(if self.starts_declaration() {
                ForInit::Declare(self.declarators()?)
            } else {
                ForInit::Expr(*self.expression()?)
            });
        }
        self.expect(b";")?;
        let cond = if self.at(b";") { None } else { Some(*self.expression()?) };
        self.expect(b";")?;
        let step = if self.at(b")") { None } else { Some(*self.expression()?) };
        self.expect(b")")?;
        let body = self.statement()?;
        Ok(Box::new(For { init, cond, step, body }))
    }

    fn declarators(&mut self) -> R<Vec<Decl>> {
        let constant = self.at(b"const");
        if constant {
            self.next();
        }
        let ty = self.type_name()?;
        let mut out = Vec::new();
        if matches!(ty, Type::Struct(_)) && self.at(b";") {
            return Ok(out);
        }
        loop {
            let mut d = Decl::new(ty.clone());
            d.name = self.identifier()?;
            d.array = self.brackets()?;
            if self.at(b"=") {
                self.next();
                let init = *self.assignment()?;
                if constant {
                    self.keep_const(&ty, &d.name, &init);
                }
                d.init = Some(init);
            }
            out.push(d);
            if self.at(b",") {
                self.next();
                continue;
            }
            break;
        }
        Ok(out)
    }

    // --------------------------------------------------------- expressions

    /// The operator the current token is, of those `read` knows. A number is never one.
    fn operator<T>(&self, read: fn(&[u8]) -> Option<T>) -> Option<T> {
        let t = self.peek();
        if t.k == Tk::Num { None } else { read(&t.s) }
    }

    fn expression(&mut self) -> R<Node> {
        let mut e = self.assignment()?;
        while self.at(b",") {
            let ln = self.next_line();
            let right = self.assignment()?;
            e = self.over(ExprKind::Comma(e, right), ln)?;
        }
        Ok(e)
    }

    fn assignment(&mut self) -> R<Node> {
        self.nested(self.peek().line, Parser::assignment_here)
    }

    fn assignment_here(&mut self) -> R<Node> {
        let lhs = self.conditional()?;
        let Some(op) = self.operator(AssignOp::read) else { return Ok(lhs) };
        self.next();
        let line = lhs.line;
        let right = self.assignment()?;
        self.over(ExprKind::Assign(op, lhs, right), line)
    }

    fn conditional(&mut self) -> R<Node> {
        let c = self.binary(0)?;
        if self.at(b"?") {
            let ln = self.next_line();
            let yes = self.expression()?;
            self.expect(b":")?;
            let no = self.assignment()?;
            return self.over(ExprKind::Cond(c, yes, no), ln);
        }
        Ok(c)
    }

    /// Precedence climbing over the binary operators ES 1.00 actually has.
    fn binary(&mut self, min_prec: u8) -> R<Node> {
        let mut lhs = self.unary()?;
        while self.peek().k == Tk::Punct
            && let Some(op) = BinOp::read(&self.peek().s)
            && op.precedence() >= min_prec
        {
            self.next();
            let rhs = self.binary(op.precedence() + 1)?;
            let line = lhs.line;
            lhs = self.over(ExprKind::Binary(op, lhs, rhs), line)?;
        }
        Ok(lhs)
    }

    fn unary(&mut self) -> R<Node> {
        if let Some(op) = self.operator(UnOp::read) {
            let ln = self.next_line();
            let operand = self.nested(ln, Parser::unary)?;
            return self.over(ExprKind::Unary(op, operand), ln);
        }
        self.postfix()
    }

    fn postfix(&mut self) -> R<Node> {
        let mut e = self.primary()?;
        loop {
            let line = e.line;
            if self.at(b"(") {
                let ExprKind::Id(callee) = e.kind else {
                    return fail(cat!("only a named function or constructor can be called (line ", line, ")"));
                };
                self.next();
                let mut args = Vec::new();
                if !self.at(b")") {
                    loop {
                        args.push(*self.assignment()?);
                        if self.at(b",") {
                            self.next();
                            continue;
                        }
                        break;
                    }
                }
                self.expect(b")")?;
                e = self.over(ExprKind::Call { callee, args }, line)?;
                continue;
            }
            if self.at(b"[") {
                self.next();
                let index = self.expression()?;
                self.expect(b"]")?;
                e = self.over(ExprKind::Index(e, index), line)?;
                continue;
            }
            if self.at(b".") {
                self.next();
                let member = self.identifier()?;
                e = self.over(ExprKind::Member(e, member), line)?;
                continue;
            }
            if let Some(op) = self.operator(IncDec::read) {
                self.next();
                e = self.over(ExprKind::Post(op, e), line)?;
                continue;
            }
            break;
        }
        Ok(e)
    }

    fn primary(&mut self) -> R<Node> {
        let (k, line) = (self.peek().k, self.peek().line);
        // A precision qualifier in front of a constructor, `mediump vec4(1)`. GLSL ES has no such
        // expression and one vendor's compiler took it anyway, so a shader of this era can carry
        // one, and refusing it fails the link. Precision changes nothing on this side, so the word
        // is simply passed over.
        if k == Tk::Id && is_precision(&self.peek().s) && self.is_type_name(&self.peek_at(1).s) {
            self.next();
            return self.primary();
        }
        if k == Tk::Num {
            return Ok(Box::new(Expr::leaf(ExprKind::Num(self.next_text()), line)));
        }
        if k == Tk::Id {
            return Ok(Box::new(Expr::leaf(ExprKind::Id(self.next_text()), line)));
        }
        if self.at(b"(") {
            self.next();
            let e = self.expression()?;
            self.expect(b")")?;
            let line = e.line;
            return self.over(ExprKind::Paren(e), line);
        }
        fail(cat!("unexpected '", self.peek().s, "' on line ", line))
    }
}
