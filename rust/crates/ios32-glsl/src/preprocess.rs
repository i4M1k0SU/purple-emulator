//! The preprocessor: comments, directives, macros and `#if`.
//!
//! Deliberately small. Shaders of this era use it for two things -- guarding `precision` on desktop
//! GL, and naming constants -- and anything more elaborate is worth an error rather than a wrong
//! guess.

use std::rc::Rc;

use crate::text::{
    GlslError, Map, NEST_LIMIT, Names, R, at, cat, fail, find, find_byte, id_cont, id_start, is_alnum, is_digit,
    is_space, span, stands_at, strtoll_whole, tail, trim, words,
};

/// What the substitutions of a source may make in all before the translation is given up, with the
/// words a C++ translator out of memory gave: a macro that names two macros that each name two more
/// doubles with every one, and forty of them are a terabyte.
///
/// In all, and asked before each piece is put on: every byte a substitution puts on what it is
/// making is counted, at every level a macro is expanded inside another and in every pass of an
/// `#if`, so no buffer of the preprocessor -- nor all of them together -- grows past this. Asked of
/// a line once it was made, a line that named a macro of fifteen megabytes a thousand times was
/// fifteen gigabytes before it was asked, and a substitution inside another held its own as well as
/// what each of the ones it was inside had made so far, a hundred and twenty-eight deep.
pub(crate) const EXPANSION_LIMIT: usize = 16 << 20;

/// The source with every line ending in a line feed. The language ends a line at a carriage return,
/// at a line feed, or at the two together, and the two together are one line end. Everything below
/// -- the comment stripper, the line splitting of the preprocessor, the lexer's line count -- looks
/// for a line feed and nothing else, so a shader saved with carriage returns alone was one line to
/// all of them. Done once, before anything reads the source, and a carriage return with its line
/// feed becomes one line feed, so that the line an error names is the line the author's editor shows.
pub(crate) fn with_line_feeds(src: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(src.len());
    let mut i = 0;
    while i < src.len() {
        let c = at(src, i);
        if c != b'\r' {
            out.push(c);
            i += 1;
            continue;
        }
        out.push(b'\n');
        if at(src, i + 1) == b'\n' && i + 1 < src.len() {
            i += 1;
        }
        i += 1;
    }
    out
}

/// The source with its comments gone, as the language has them gone before any directive is read: a
/// block comment is one space and the newlines it spanned, so line numbers stay what they were, and
/// a line comment is nothing.
fn without_comments(src: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(src.len());
    let mut i = 0;
    while i < src.len() {
        if stands_at(src, i, b"//") {
            while i < src.len() && at(src, i) != b'\n' {
                i += 1;
            }
            continue;
        }
        if stands_at(src, i, b"/*") {
            let stop = find(src, b"*/", i + 2).map_or(src.len(), |end| end + 2);
            out.push(b' ');
            out.extend(span(src, i, stop).iter().filter(|&&c| c == b'\n'));
            i = stop;
            continue;
        }
        out.push(at(src, i));
        i += 1;
    }
    out
}

/// The lines of a text as `std::getline` hands them out: a last line with no line feed is a line,
/// and nothing after a last line feed is not.
struct Lines<'a> {
    text: &'a [u8],
    at: usize,
}

impl<'a> Iterator for Lines<'a> {
    type Item = &'a [u8];

    fn next(&mut self) -> Option<&'a [u8]> {
        if self.at >= self.text.len() {
            return None;
        }
        let end = find_byte(self.text, b'\n', self.at).unwrap_or(self.text.len());
        let line = span(self.text, self.at, end);
        self.at = end + 1;
        Some(line)
    }
}

/// A macro that takes arguments: `#define NAME(a, b) body`.
struct Function {
    params: Vec<Vec<u8>>,
    body: Vec<u8>,
}

pub(crate) struct Preprocessor<'a> {
    src: &'a [u8],
    /// An object-like macro's body, shared with each substitution that rescans it rather than
    /// copied for each.
    defines: Map<Rc<[u8]>>,
    functions: Map<Rc<Function>>,
    expanding: Names,
    /// How many substitutions are inside one another. See `NEST_LIMIT`.
    expand_depth: u32,
    /// How many bytes the substitutions of this source have made so far. See `EXPANSION_LIMIT`.
    made: usize,
}

/// Past the C white space at `k`.
fn skip_space(s: &[u8], mut k: usize) -> usize {
    while k < s.len() && is_space(at(s, k)) {
        k += 1;
    }
    k
}

fn skip_blanks(s: &[u8], mut k: usize) -> usize {
    while k < s.len() && matches!(at(s, k), b' ' | b'\t') {
        k += 1;
    }
    k
}

/// Where the identifier that starts at `i` ends.
fn id_end(s: &[u8], mut j: usize) -> usize {
    while j < s.len() && id_cont(at(s, j)) {
        j += 1;
    }
    j
}

fn is_op_char(c: u8) -> bool {
    c != 0 && b"+-*/%<>=!&|^".contains(&c)
}

/// Whether `add` put after `out` needs a space between: see `Preprocessor::join`.
fn needs_space(out: &[u8], add: &[u8], seam: bool) -> bool {
    seam && matches!((out.last(), add.first()), (Some(&last), Some(&first)) if is_op_char(last) && is_op_char(first))
}

/// The arguments of a call whose '(' is at `open`, split at the commas that are not inside a nested
/// pair, and the position after its ')'; `None` when the line ends first.
fn call_arguments(s: &[u8], open: usize) -> Option<(Vec<Vec<u8>>, usize)> {
    let mut args = Vec::new();
    let mut depth = 0i32;
    let mut cur: Vec<u8> = Vec::new();
    for i in open..s.len() {
        let c = at(s, i);
        if c == b'(' {
            if depth > 0 {
                cur.push(c);
            }
            depth += 1;
            continue;
        }
        if c == b')' {
            depth -= 1;
            if depth == 0 {
                if !trim(&cur).is_empty() || !args.is_empty() {
                    args.push(trim(&cur).to_vec());
                }
                return Some((args, i + 1));
            }
            cur.push(c);
            continue;
        }
        if c == b',' && depth == 1 {
            args.push(trim(&cur).to_vec());
            cur.clear();
            continue;
        }
        cur.push(c);
    }
    None
}

/// A line that begins with '#', read once for what it is.
enum Directive<'a> {
    /// A '#' and nothing after it, which is legal and does nothing.
    Nothing,
    /// `#ifdef`, a group taken where the name is defined, and `#ifndef`, one taken where it is not.
    /// A name is needed whether or not the group the line is in is taken.
    IfDefined {
        name: Option<&'a [u8]>,
        defined: bool,
    },
    If,
    Elif,
    Else,
    Endif,
    /// Whether anything follows the word, which is all a group nobody takes asks of it.
    Define {
        named: bool,
    },
    Undef(Option<&'a [u8]>),
    /// What nothing here needs.
    Ignored,
    Unsupported(&'a [u8]),
}

impl<'a> Directive<'a> {
    /// The directive's name is an identifier, and it ends where the identifier does: a character
    /// glued to it is a token after the name, not part of it. Split on white space alone, `#endif]`
    /// was a directive named `endif]`; inside a group being skipped an unknown directive is passed
    /// over, so the group never closed and the shader failed as an unterminated #if, and `#else]`
    /// dropped its arm without a word. What follows the name of an #endif or #else is not read, as
    /// the compilers of the time did not read it.
    fn read(line: &'a [u8]) -> Directive<'a> {
        let p = skip_blanks(line, 1);
        let q = id_end(line, p);
        let mut words = words(tail(line, q));
        let name = if q > p { span(line, p, q) } else { words.next().unwrap_or_default() };
        if name.is_empty() {
            return Directive::Nothing;
        }
        let operand = words.next();
        match name {
            b"ifdef" => Directive::IfDefined { name: operand, defined: true },
            b"ifndef" => Directive::IfDefined { name: operand, defined: false },
            b"if" => Directive::If,
            b"elif" => Directive::Elif,
            b"else" => Directive::Else,
            b"endif" => Directive::Endif,
            b"define" => Directive::Define { named: operand.is_some() },
            b"undef" => Directive::Undef(operand),
            // ES 1.00 is the only version this can be, and the extensions that matter (derivatives,
            // in particular) are always available in MSL.
            b"version" | b"extension" | b"pragma" | b"line" => Directive::Ignored,
            // #include, which GLSL ES never had and the iPad's own compiler let through. An engine
            // with a preprocessor of its own resolves the files itself before its glShaderSource,
            // and what reaches the driver can still carry the line. A source that really needed
            // the file fails further on, on the name that is missing, which is no worse than
            // refusing it here.
            b"include" => Directive::Ignored,
            _ => Directive::Unsupported(name),
        }
    }
}

/// One `#if`, `#ifdef` or `#ifndef` and what follows it to its `#endif`.
#[derive(Clone, Copy)]
struct Group {
    /// Whether the lines of the arm the group is in are taken.
    taking: bool,
    /// Whether an arm of it has been, so that a later `#elif` or `#else` does not take one again.
    done: bool,
}

/// The groups a line is inside, the outermost first: the file itself, which is taken and closes at
/// its end.
struct Groups(Vec<Group>);

impl Groups {
    fn new() -> Groups {
        Groups(vec![Group { taking: true, done: true }])
    }

    /// Whether the line is taken.
    fn taking(&self) -> bool {
        self.0.last().is_none_or(|g| g.taking)
    }

    fn open(&mut self, take: bool) {
        self.0.push(Group { taking: take, done: take });
    }

    /// The group an `#elif` or an `#else` is an arm of, and whether the one around it is taken; none
    /// in the file itself.
    fn innermost(&mut self) -> Option<(&mut Group, bool)> {
        let [.., outer, inner] = self.0.as_mut_slice() else { return None };
        Some((inner, outer.taking))
    }

    /// Ends the innermost group, where there is one but the file.
    fn close(&mut self) -> bool {
        self.0.len() > 1 && self.0.pop().is_some()
    }

    fn all_closed(&self) -> bool {
        self.0.len() == 1
    }
}

impl<'a> Preprocessor<'a> {
    pub(crate) fn new(src: &'a [u8]) -> Self {
        let mut defines = Map::new();
        defines.insert(b"GL_ES".to_vec(), Rc::from(&b"1"[..]));
        defines.insert(b"GL_FRAGMENT_PRECISION_HIGH".to_vec(), Rc::from(&b"1"[..]));
        // The macro GL_EXT_draw_instanced says a compiler that has it defines, which is how a shader
        // asks whether there is a gl_InstanceIDEXT to read.
        defines.insert(b"GL_EXT_draw_instanced".to_vec(), Rc::from(&b"1"[..]));
        Preprocessor { src, defines, functions: Map::new(), expanding: Names::new(), expand_depth: 0, made: 0 }
    }

    /// How many bytes the substitutions have made so far, which every buffer of them is within.
    #[cfg(test)]
    pub(crate) fn made(&self) -> usize {
        self.made
    }

    /// Text put next to text the way a preprocessor puts tokens: never so that two of them run
    /// together into a third. This one works on characters, and an argument of -5.0 into a body that
    /// says (END-START) is, spliced as characters, `190.0--5.0`, which the lexer reads as a decrement
    /// and the link fails on. A space between two operator characters that came from different places
    /// keeps them two.
    ///
    /// Only at a seam: a replacement and what it lands beside. Operators written together in one
    /// source -- `<=`, `&&` -- stay together.
    ///
    /// Counted against `EXPANSION_LIMIT` before anything is put on, and refused, with nothing put on,
    /// where it would pass it.
    fn join(&mut self, out: &mut Vec<u8>, add: &[u8], seam: bool) -> R<()> {
        let space = needs_space(out, add, seam);
        let made = self.made.saturating_add(add.len()).saturating_add(usize::from(space));
        if made > EXPANSION_LIMIT {
            return Err(GlslError(b"std::bad_alloc".to_vec()));
        }
        self.made = made;
        if space {
            out.push(b' ');
        }
        out.extend_from_slice(add);
        Ok(())
    }

    pub(crate) fn run(&mut self) -> R<Vec<u8>> {
        let text = without_comments(self.src);
        let mut lines = Lines { text: &text, at: 0 };
        let mut groups = Groups::new();
        let mut out = Vec::new();
        let mut lineno = 0i32;
        while let Some(first) = lines.next() {
            lineno += 1;
            let t = trim(first);
            if t.first() == Some(&b'#') {
                self.directive(t, &mut groups, lineno)?;
                out.push(b'\n'); // keep line numbers honest
                continue;
            }
            // A call of a function-like macro takes its arguments over as many lines as it likes,
            // as C's does: a guest's shaders can spell a single call over four. The lines are joined
            // until the call closes, and the newlines they had are kept after it, so that line
            // numbers stay honest.
            let mut joined = 0usize;
            if groups.taking() {
                let mut line = first.to_vec();
                while self.call_left_open(&line) {
                    let Some(more) = lines.next() else { break };
                    line.push(b' ');
                    line.extend_from_slice(more);
                    joined += 1;
                    lineno += 1;
                }
                let text = self.substitute(&line)?;
                out.extend_from_slice(&text);
            }
            out.resize(out.len() + joined + 1, b'\n');
        }
        if !groups.all_closed() {
            return fail(cat!("unterminated #if in shader"));
        }
        Ok(out)
    }

    fn defined(&self, name: &[u8]) -> bool {
        self.defines.contains_key(name) || self.functions.contains_key(name)
    }

    fn directive(&mut self, t: &[u8], groups: &mut Groups, lineno: i32) -> R<()> {
        match Directive::read(t) {
            Directive::Nothing => Ok(()),
            Directive::IfDefined { name, defined } => {
                let Some(name) = name else {
                    let word = if defined { "ifdef" } else { "ifndef" };
                    return fail(cat!("#", word, " needs a name (line ", lineno, ")"));
                };
                groups.open(groups.taking() && self.defined(name) == defined);
                Ok(())
            }
            Directive::If => {
                let take = groups.taking() && self.eval_if(t, lineno)?;
                groups.open(take);
                Ok(())
            }
            Directive::Elif => {
                let Some((group, outer)) = groups.innermost() else { return fail(cat!("#elif without #if")) };
                let take = !group.done && outer && self.eval_if(t, lineno)?;
                group.taking = take;
                group.done |= take;
                Ok(())
            }
            Directive::Else => {
                let Some((group, outer)) = groups.innermost() else { return fail(cat!("#else without #if")) };
                let take = !group.done && outer;
                group.taking = take;
                group.done |= take;
                Ok(())
            }
            Directive::Endif => {
                if !groups.close() {
                    return fail(cat!("#endif without #if"));
                }
                Ok(())
            }
            // What is not about a group is not read in one nobody takes.
            Directive::Define { .. } | Directive::Undef(_) | Directive::Ignored | Directive::Unsupported(_)
                if !groups.taking() =>
            {
                Ok(())
            }
            Directive::Define { named } => self.define(t, named),
            Directive::Undef(name) => {
                if let Some(name) = name {
                    self.defines.remove(name);
                    self.functions.remove(name);
                }
                Ok(())
            }
            Directive::Ignored => Ok(()),
            Directive::Unsupported(name) => fail(cat!("unsupported preprocessor directive #", name)),
        }
    }

    fn define(&mut self, t: &[u8], named: bool) -> R<()> {
        if !named {
            return fail(cat!("#define needs a name"));
        }
        // The name, read as an identifier: what follows it decides the kind. A '(' straight after
        // it, with nothing between, is a macro that takes arguments; anything else is the body.
        let p = skip_blanks(t, find(t, b"define", 0).map_or(5, |at| at + 6));
        let q = id_end(t, p);
        if q == p || !id_start(at(t, p)) {
            return fail(cat!("#define needs a name"));
        }
        let name = span(t, p, q).to_vec();
        self.defines.remove(&name);
        self.functions.remove(&name);
        if at(t, q) == b'(' && q < t.len() {
            // A shader may choose its alpha test this way -- `#define NEEDS_DISCARD(C) (C.a <
            // 0.5)` -- and refusing it failed every program that included the file.
            let Some(close) = find_byte(t, b')', q) else {
                return fail(cat!("#define ", name, "( has no ')'"));
            };
            let list = span(t, q + 1, close);
            let params = list.split(|&c| c == b',').map(trim).filter(|p| !p.is_empty()).map(<[u8]>::to_vec).collect();
            let body = trim(tail(t, close + 1)).to_vec();
            self.functions.insert(name, Rc::new(Function { params, body }));
            return Ok(());
        }
        self.defines.insert(name, Rc::from(trim(tail(t, q))));
        Ok(())
    }

    /// Whether a group is being taken decides whether its expression is even read: a `#if` inside a
    /// skipped block is skipped whole, operators and all, which is what the C preprocessor does and
    /// what keeps an arm nobody takes from refusing the file. The callers' && is doing that.
    fn eval_if(&mut self, t: &[u8], lineno: i32) -> R<bool> {
        // After the first "if" of the line, which is the directive's name or the end of an #elif's:
        // what follows is the expression, whatever it begins with. It is not asked whether it
        // begins with "elif" -- it was, and `#if elifant` was read as `#if ant`.
        let mut e = trim(tail(t, find(t, b"if", 0).map_or(1, |at| at + 2)));
        // A trailing comment is not part of the expression. One engine's effect library writes
        // `#if 0 // For debugging ONLY.` sixteen times, and a `/` that reaches the evaluator is a
        // division.
        e = trim(span(e, 0, find(e, b"//", 0).unwrap_or(e.len())));
        // `defined X` is answered before anything is expanded: its operand is a name, not
        // something to substitute.
        let resolved = self.resolve_defined(e, lineno)?;
        let expanded = self.expand_fully(resolved)?;
        let mut cursor = Cursor { text: &expanded, at: 0, depth: 0, said: e, line: lineno };
        let v = cursor.cond()?;
        cursor.skip_ws();
        if !cursor.at_end() {
            return cursor.fail();
        }
        Ok(v != 0)
    }

    /// Replaces every `defined X` / `defined(X)` with 1 or 0.
    fn resolve_defined(&self, e: &[u8], lineno: i32) -> R<Vec<u8>> {
        let mut out = Vec::new();
        let mut i = 0;
        while i < e.len() {
            if !id_start(at(e, i)) {
                out.push(at(e, i));
                i += 1;
                continue;
            }
            let j = id_end(e, i);
            let w = span(e, i, j);
            if w != b"defined" {
                out.extend_from_slice(w);
                i = j;
                continue;
            }
            let mut k = skip_space(e, j);
            let paren = k < e.len() && at(e, k) == b'(';
            if paren {
                k = skip_space(e, k + 1);
            }
            let a = k;
            k = id_end(e, k);
            if a == k {
                return unsupported(e, lineno);
            }
            let name = span(e, a, k);
            if paren {
                k = skip_space(e, k);
                if k >= e.len() || at(e, k) != b')' {
                    return unsupported(e, lineno);
                }
                k += 1;
            }
            out.push(if self.defined(name) { b'1' } else { b'0' });
            i = k;
        }
        Ok(out)
    }

    /// `#define A B` and `#define B 1` has to reach 1, and substitute() is one pass. A macro that
    /// names itself reaches a fixed point on the first pass and stops there; the cap is for anything
    /// that does not.
    fn expand_fully(&mut self, mut e: Vec<u8>) -> R<Vec<u8>> {
        for _ in 0..32 {
            let next = self.substitute(&e)?;
            if next == e {
                break;
            }
            e = next;
        }
        Ok(e)
    }

    /// A line with its macros replaced. A macro whose body names a macro, or whose argument calls
    /// one, is read by this again from inside itself; see `NEST_LIMIT`.
    fn substitute(&mut self, line: &[u8]) -> R<Vec<u8>> {
        self.expand_depth += 1;
        if self.expand_depth > NEST_LIMIT {
            return fail(cat!("macros nested more than ", NEST_LIMIT, " deep"));
        }
        let out = self.substituted(line);
        self.expand_depth -= 1;
        out
    }

    fn substituted(&mut self, line: &[u8]) -> R<Vec<u8>> {
        let mut out = Vec::new();
        let mut i = 0;
        let mut after_macro = false; // see join
        while i < line.len() {
            if !id_start(at(line, i)) {
                self.join(&mut out, span(line, i, i + 1), after_macro)?;
                i += 1;
                after_macro = false;
                continue;
            }
            let j = id_end(line, i);
            let w = span(line, i, j);
            if !self.expanding.contains(w)
                && let Some(function) = self.functions.get(w).map(Rc::clone)
            {
                // Only when it is called: a function-like macro's name with no '(' after it is an
                // ordinary word.
                let k = skip_blanks(line, j);
                if k < line.len() && at(line, k) == b'(' {
                    let Some((args, end)) = call_arguments(line, k) else {
                        return fail(cat!("macro ", w, "( is not closed on its line"));
                    };
                    let called = self.expand_call(w, &function, &args)?;
                    self.join(&mut out, &called, true)?;
                    after_macro = true;
                    i = end;
                    continue;
                }
            }
            if !self.expanding.contains(w)
                && let Some(defined) = self.defines.get(w).map(Rc::clone)
            {
                // Rescanned, as C's preprocessor rescans: a body may name other macros. One
                // engine's fragment shader defines `TERM0` as `VERT_COL * texture2D(inSampler0,
                // OUT_UV0)` and both of those as varyings; inserted as it stood, the translation
                // read two undeclared identifiers and every such program failed to link. A macro is
                // not expanded inside its own body, which is what the guard is.
                self.expanding.insert(w.to_vec());
                let body = self.substitute(&defined);
                self.expanding.remove(w);
                let body = body?;
                // And rescanned with the rest of the line, as C's is: a body that ends in the name
                // of a function-like macro calls it with the '(' that follows the object-like one in
                // the source. A fixed-function emulation's fragment shader writes `#define
                // RGB0_OPERAND REPLACE` beside `#define REPLACE( aSrc0, aSrc1, aSrc2 ) aSrc0` and
                // calls `RGB0_OPERAND(rgb0, rgb1, rgb2)`; the call was left as it stood and every
                // program built that way failed to link.
                let mut end_of_word = body.len();
                while end_of_word > 0 && matches!(at(&body, end_of_word - 1), b' ' | b'\t') {
                    end_of_word -= 1;
                }
                let mut head = end_of_word;
                while head > 0 && id_cont(at(&body, head - 1)) {
                    head -= 1;
                }
                if head < end_of_word && id_start(at(&body, head)) {
                    let last = span(&body, head, end_of_word);
                    let k = skip_blanks(line, j);
                    if let Some(callee) = self.functions.get(last).cloned()
                        && !self.expanding.contains(last)
                        && k < line.len()
                        && at(line, k) == b'('
                    {
                        let Some((args, end)) = call_arguments(line, k) else {
                            return fail(cat!("macro ", last, "( is not closed on its line"));
                        };
                        self.join(&mut out, span(&body, 0, head), true)?;
                        let called = self.expand_call(last, &callee, &args)?;
                        self.join(&mut out, &called, true)?;
                        after_macro = true;
                        i = end;
                        continue;
                    }
                }
                self.join(&mut out, &body, true)?;
                after_macro = true;
            } else {
                self.join(&mut out, w, false)?;
                after_macro = false;
            }
            i = j;
        }
        Ok(out)
    }

    /// Whether the line calls a function-like macro whose ')' it does not reach -- the case run()
    /// joins the next line on for.
    fn call_left_open(&self, line: &[u8]) -> bool {
        let mut i = 0;
        while i < line.len() {
            if !id_start(at(line, i)) {
                i += 1;
                continue;
            }
            let j = id_end(line, i);
            if self.functions.contains_key(span(line, i, j)) {
                let k = skip_blanks(line, j);
                if k < line.len() && at(line, k) == b'(' && call_arguments(line, k).is_none() {
                    return true;
                }
            }
            i = j;
        }
        false
    }

    /// The body with each parameter replaced by its argument -- the argument expanded first, as C
    /// does -- and the result read again for the macros it now contains. The macro being expanded is
    /// not expanded again inside itself, which is what keeps a body that names its own macro finite.
    fn expand_call(&mut self, name: &[u8], f: &Function, args: &[Vec<u8>]) -> R<Vec<u8>> {
        if args.len() != f.params.len() {
            return fail(cat!("macro ", name, " takes ", f.params.len(), " arguments and was given ", args.len()));
        }
        let mut bound: Map<Vec<u8>> = Map::new();
        for (param, arg) in f.params.iter().zip(args) {
            let value = self.substitute(arg)?;
            bound.insert(param.clone(), value);
        }
        let mut body = Vec::new();
        let b = f.body.as_slice();
        let mut i = 0;
        let mut after_arg = false;
        while i < b.len() {
            if !id_start(at(b, i)) {
                self.join(&mut body, span(b, i, i + 1), after_arg)?;
                i += 1;
                after_arg = false;
                continue;
            }
            let j = id_end(b, i);
            let id = span(b, i, j);
            if let Some(value) = bound.get(id) {
                self.join(&mut body, value, true)?;
                after_arg = true;
            } else {
                self.join(&mut body, id, false)?;
                after_arg = false;
            }
            i = j;
        }
        self.expanding.insert(name.to_vec());
        let out = self.substitute(&body);
        self.expanding.remove(name);
        out
    }
}

// ------------------------------------------------ #if constant expressions
//
// The grammar is the preprocessor's, less the parts a shader cannot reach: no character constants,
// no floating point (the ES preprocessor has no floats either), no comma operator. An identifier
// still standing after expansion is an undefined macro, which the standard makes 0. Anything that
// still will not parse is refused, because a wrong guess about which arm a shader takes is a shader
// that compiles and draws the wrong picture: one engine's every shader is a template that switches
// its mask uniforms on `#if MASK_COUNT > 0`.

/// The refusal of an `#if` expression, which quotes it as the shader wrote it.
fn unsupported<T>(said: &[u8], line: i32) -> R<T> {
    fail(cat!("unsupported #if expression '", said, "' (line ", line, ")"))
}

/// An `#if` expression being read: the text its macros came to, how far in, and how many
/// conditionals and operands of a unary operator stand one inside another there (see `NEST_LIMIT`).
struct Cursor<'a> {
    text: &'a [u8],
    at: usize,
    depth: u32,
    /// The expression as the shader wrote it, and its line, for the refusal.
    said: &'a [u8],
    line: i32,
}

impl Cursor<'_> {
    fn fail<T>(&self) -> R<T> {
        unsupported(self.said, self.line)
    }

    fn byte(&self) -> u8 {
        at(self.text, self.at)
    }

    fn at_end(&self) -> bool {
        self.at >= self.text.len()
    }

    fn skip_ws(&mut self) {
        self.at = skip_space(self.text, self.at);
    }

    /// Matches one operator, and refuses to match a prefix of a longer one: `<` must not eat the
    /// first half of `<<` or `<=`.
    fn eat(&mut self, op: &[u8]) -> bool {
        self.skip_ws();
        if !stands_at(self.text, self.at, op) {
            return false;
        }
        if op.len() == 1 && self.at + 1 < self.text.len() {
            let (a, b) = (self.byte(), at(self.text, self.at + 1));
            if (a == b'<' && (b == b'<' || b == b'='))
                || (a == b'>' && (b == b'>' || b == b'='))
                || (a == b'&' && b == b'&')
                || (a == b'|' && b == b'|')
                || (a == b'!' && b == b'=')
                || (a == b'=' && b == b'=')
            {
                return false;
            }
        }
        self.at += op.len();
        true
    }

    /// Evaluates what `inner` reads one level further in: the operand of a unary operator, or a
    /// conditional expression, which is what stands in parentheses.
    fn deeper(&mut self, inner: impl FnOnce(&mut Self) -> R<i64>) -> R<i64> {
        self.depth += 1;
        if self.depth > NEST_LIMIT {
            return fail(cat!("#if expression nested more than ", NEST_LIMIT, " deep (line ", self.line, ")"));
        }
        let value = inner(self);
        self.depth -= 1;
        value
    }

    fn cond(&mut self) -> R<i64> {
        self.deeper(Cursor::conditional)
    }

    fn conditional(&mut self) -> R<i64> {
        let c = self.or()?;
        if !self.eat(b"?") {
            return Ok(c);
        }
        let a = self.cond()?;
        self.skip_ws();
        if self.at_end() || self.byte() != b':' {
            return self.fail();
        }
        self.at += 1;
        let b = self.cond()?;
        Ok(if c != 0 { a } else { b })
    }

    // The right-hand side of a && that is already false is still read, so that the cursor ends
    // where the expression ends -- but it is not the answer. Same for ||.
    fn or(&mut self) -> R<i64> {
        let mut v = self.and()?;
        while self.eat(b"||") {
            let r = self.and()?;
            v = i64::from(v != 0 || r != 0);
        }
        Ok(v)
    }

    fn and(&mut self) -> R<i64> {
        let mut v = self.bit_or()?;
        while self.eat(b"&&") {
            let r = self.bit_or()?;
            v = i64::from(v != 0 && r != 0);
        }
        Ok(v)
    }

    fn bit_or(&mut self) -> R<i64> {
        let mut v = self.bit_xor()?;
        while self.eat(b"|") {
            v |= self.bit_xor()?;
        }
        Ok(v)
    }

    fn bit_xor(&mut self) -> R<i64> {
        let mut v = self.bit_and()?;
        while self.eat(b"^") {
            v ^= self.bit_and()?;
        }
        Ok(v)
    }

    fn bit_and(&mut self) -> R<i64> {
        let mut v = self.eq()?;
        while self.eat(b"&") {
            v &= self.eq()?;
        }
        Ok(v)
    }

    fn eq(&mut self) -> R<i64> {
        let mut v = self.rel()?;
        loop {
            if self.eat(b"==") {
                v = i64::from(v == self.rel()?);
            } else if self.eat(b"!=") {
                v = i64::from(v != self.rel()?);
            } else {
                return Ok(v);
            }
        }
    }

    fn rel(&mut self) -> R<i64> {
        let mut v = self.shift()?;
        loop {
            if self.eat(b"<=") {
                v = i64::from(v <= self.shift()?);
            } else if self.eat(b">=") {
                v = i64::from(v >= self.shift()?);
            } else if self.eat(b"<") {
                v = i64::from(v < self.shift()?);
            } else if self.eat(b">") {
                v = i64::from(v > self.shift()?);
            } else {
                return Ok(v);
            }
        }
    }

    fn shift(&mut self) -> R<i64> {
        let mut v = self.add()?;
        loop {
            if self.eat(b"<<") {
                v = v.wrapping_shl((self.add()? & 63) as u32);
            } else if self.eat(b">>") {
                v = v.wrapping_shr((self.add()? & 63) as u32);
            } else {
                return Ok(v);
            }
        }
    }

    fn add(&mut self) -> R<i64> {
        let mut v = self.mul()?;
        loop {
            if self.eat(b"+") {
                v = v.wrapping_add(self.mul()?);
            } else if self.eat(b"-") {
                v = v.wrapping_sub(self.mul()?);
            } else {
                return Ok(v);
            }
        }
    }

    fn mul(&mut self) -> R<i64> {
        let mut v = self.unary()?;
        loop {
            if self.eat(b"*") {
                v = v.wrapping_mul(self.unary()?);
            } else if self.eat(b"/") {
                v = self.divided(v, i64::wrapping_div)?;
            } else if self.eat(b"%") {
                v = self.divided(v, i64::wrapping_rem)?;
            } else {
                return Ok(v);
            }
        }
    }

    /// `v` by the operand after a `/` or a `%`.
    fn divided(&mut self, v: i64, by: fn(i64, i64) -> i64) -> R<i64> {
        let r = self.unary()?;
        // Division by zero has no answer to guess at, and neither does the one overflowing case.
        if r == 0 || (v == i64::MIN && r == -1) {
            return self.fail();
        }
        Ok(by(v, r))
    }

    fn unary(&mut self) -> R<i64> {
        if self.eat(b"!") {
            return Ok(i64::from(self.deeper(Cursor::unary)? == 0));
        }
        if self.eat(b"~") {
            return Ok(!self.deeper(Cursor::unary)?);
        }
        if self.eat(b"-") {
            return Ok(self.deeper(Cursor::unary)?.wrapping_neg());
        }
        if self.eat(b"+") {
            return self.deeper(Cursor::unary);
        }
        self.primary()
    }

    fn primary(&mut self) -> R<i64> {
        self.skip_ws();
        if self.at_end() {
            return self.fail();
        }
        if self.byte() == b'(' {
            self.at += 1;
            let v = self.cond()?;
            self.skip_ws();
            if self.at_end() || self.byte() != b')' {
                return self.fail();
            }
            self.at += 1;
            return Ok(v);
        }
        if is_digit(self.byte()) {
            let s = self.text;
            let mut j = self.at;
            let mut base = 10;
            if at(s, j) == b'0' && j + 1 < s.len() && matches!(at(s, j + 1), b'x' | b'X') {
                base = 16;
                j += 2;
            } else if at(s, j) == b'0' {
                base = 8;
            }
            let start = j;
            while j < s.len() && is_alnum(at(s, j)) {
                j += 1;
            }
            let mut end = j;
            while end > start && matches!(at(s, end - 1), b'u' | b'U' | b'l' | b'L') {
                end -= 1;
            }
            let Some(v) = strtoll_whole(span(s, start, end), base) else { return self.fail() };
            self.at = j;
            return Ok(v);
        }
        if id_start(self.byte()) {
            self.at = id_end(self.text, self.at);
            return Ok(0); // an undefined macro is 0
        }
        self.fail()
    }
}
