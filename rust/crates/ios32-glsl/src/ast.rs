//! What a parsed shader is made of.

use crate::text::{Map, Names, cat};
use crate::types::Type;

/// An expression: what it is, the line it was read on, and how deep it goes.
#[derive(Clone, Debug)]
pub(crate) struct Expr {
    pub(crate) kind: ExprKind,
    pub(crate) line: i32,
    /// How many nodes stand one inside another at the deepest place under this one, itself
    /// counted. The parser holds it to `NEST_LIMIT`, and so does what writes a read another way
    /// (`flatten`), which is what lets everything that walks a tree afterwards -- and what drops
    /// one -- call itself for the kids.
    pub(crate) depth: u32,
}

#[derive(Clone, Debug)]
pub(crate) enum ExprKind {
    /// A number, as it was written: it is written out the same.
    Num(Vec<u8>),
    /// A name: a variable, a built-in, a constructor used as a value.
    Id(Vec<u8>),
    /// In parentheses, which stay: dropping them would re-associate the expression around it.
    Paren(Box<Expr>),
    Unary(UnOp, Box<Expr>),
    Post(IncDec, Box<Expr>),
    Binary(BinOp, Box<Expr>, Box<Expr>),
    Assign(AssignOp, Box<Expr>, Box<Expr>),
    /// `condition ? yes : no`.
    Cond(Box<Expr>, Box<Expr>, Box<Expr>),
    /// A call of a function or a constructor, which of the two being known only once every struct
    /// of the stage is: a function may call a struct's constructor before the struct is declared.
    Call {
        callee: Vec<u8>,
        args: Vec<Expr>,
    },
    /// `base.name`: a swizzle, or a member of one of the shader's structs.
    Member(Box<Expr>, Vec<u8>),
    Index(Box<Expr>, Box<Expr>),
    Comma(Box<Expr>, Box<Expr>),
    /// The elements of an array one after another, which no source can say: an array inside a
    /// struct uniform that is read whole. See `flatten_struct_uniforms`.
    List(Vec<Expr>),
}

impl Expr {
    /// A node with nothing under it.
    pub(crate) fn leaf(kind: ExprKind, line: i32) -> Expr {
        Expr { kind, line, depth: 1 }
    }

    /// A node over what `kind` holds: one deeper than the deepest of it.
    pub(crate) fn over(kind: ExprKind, line: i32) -> Expr {
        let mut e = Expr::leaf(kind, line);
        e.settle();
        e
    }

    /// Counts the depth again, for a node whose kids were changed.
    pub(crate) fn settle(&mut self) {
        self.depth = self.kids().map(|k| k.depth).max().unwrap_or(0).saturating_add(1);
    }

    pub(crate) fn kids(&self) -> impl Iterator<Item = &Expr> {
        self.kind.kids()
    }

    /// The name, where it is one.
    pub(crate) fn name(&self) -> Option<&[u8]> {
        if let ExprKind::Id(name) = &self.kind { Some(name) } else { None }
    }

    /// What is inside the parentheses around it, where there are any.
    pub(crate) fn unwrapped(&self) -> &Expr {
        let mut e = self;
        while let ExprKind::Paren(x) = &e.kind {
            e = x;
        }
        e
    }

    /// The number as written, where it is one.
    pub(crate) fn number(&self) -> Option<&[u8]> {
        if let ExprKind::Num(text) = &self.kind { Some(text) } else { None }
    }
}

impl ExprKind {
    /// What stands directly under it, left to right. Everything that walks a tree goes down it
    /// through here.
    pub(crate) fn kids(&self) -> impl Iterator<Item = &Expr> {
        let (fixed, list): ([Option<&Expr>; 3], &[Expr]) = match self {
            ExprKind::Num(_) | ExprKind::Id(_) => ([None, None, None], &[]),
            ExprKind::Paren(x) | ExprKind::Unary(_, x) | ExprKind::Post(_, x) | ExprKind::Member(x, _) => {
                ([Some(x), None, None], &[])
            }
            ExprKind::Binary(_, a, b) | ExprKind::Assign(_, a, b) | ExprKind::Index(a, b) | ExprKind::Comma(a, b) => {
                ([Some(a), Some(b), None], &[])
            }
            ExprKind::Cond(c, yes, no) => ([Some(c), Some(yes), Some(no)], &[]),
            ExprKind::Call { args, .. } | ExprKind::List(args) => ([None, None, None], args),
        };
        fixed.into_iter().flatten().chain(list)
    }

    /// The same, to be changed.
    pub(crate) fn kids_mut(&mut self) -> impl Iterator<Item = &mut Expr> {
        let (fixed, list): ([Option<&mut Expr>; 3], &mut [Expr]) = match self {
            ExprKind::Num(_) | ExprKind::Id(_) => ([None, None, None], &mut []),
            ExprKind::Paren(x) | ExprKind::Unary(_, x) | ExprKind::Post(_, x) | ExprKind::Member(x, _) => {
                ([Some(x), None, None], &mut [])
            }
            ExprKind::Binary(_, a, b) | ExprKind::Assign(_, a, b) | ExprKind::Index(a, b) | ExprKind::Comma(a, b) => {
                ([Some(a), Some(b), None], &mut [])
            }
            ExprKind::Cond(c, yes, no) => ([Some(c), Some(yes), Some(no)], &mut []),
            ExprKind::Call { args, .. } | ExprKind::List(args) => ([None, None, None], args),
        };
        fixed.into_iter().flatten().chain(list)
    }

    /// The node without what stands under it: two nodes with the same head and the same kids are
    /// the same expression, token for token, wherever they were read.
    pub(crate) fn head(&self) -> Head<'_> {
        match self {
            ExprKind::Num(text) => Head::Num(text),
            ExprKind::Id(name) => Head::Id(name),
            ExprKind::Paren(_) => Head::Paren,
            ExprKind::Unary(op, _) => Head::Unary(*op),
            ExprKind::Post(op, _) => Head::Post(*op),
            ExprKind::Binary(op, ..) => Head::Binary(*op),
            ExprKind::Assign(op, ..) => Head::Assign(*op),
            ExprKind::Cond(..) => Head::Cond,
            ExprKind::Call { callee, args } => Head::Call(callee, args.len()),
            ExprKind::Member(_, name) => Head::Member(name),
            ExprKind::Index(..) => Head::Index,
            ExprKind::Comma(..) => Head::Comma,
            ExprKind::List(elements) => Head::List(elements.len()),
        }
    }
}

/// See `ExprKind::head`.
#[derive(PartialEq, Eq)]
pub(crate) enum Head<'a> {
    Num(&'a [u8]),
    Id(&'a [u8]),
    Paren,
    Unary(UnOp),
    Post(IncDec),
    Binary(BinOp),
    Assign(AssignOp),
    Cond,
    Call(&'a [u8], usize),
    Member(&'a [u8]),
    Index,
    Comma,
    List(usize),
}

/// A prefix operator.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub(crate) enum UnOp {
    Minus,
    Plus,
    Not,
    Complement,
    Increment,
    Decrement,
}

impl UnOp {
    pub(crate) fn read(token: &[u8]) -> Option<UnOp> {
        Some(match token {
            b"-" => UnOp::Minus,
            b"+" => UnOp::Plus,
            b"!" => UnOp::Not,
            b"~" => UnOp::Complement,
            b"++" => UnOp::Increment,
            b"--" => UnOp::Decrement,
            _ => return None,
        })
    }

    /// As GLSL and MSL both spell it.
    pub(crate) fn spelling(self) -> &'static str {
        match self {
            UnOp::Minus => "-",
            UnOp::Plus => "+",
            UnOp::Not => "!",
            UnOp::Complement => "~",
            UnOp::Increment => "++",
            UnOp::Decrement => "--",
        }
    }
}

/// A postfix operator.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub(crate) enum IncDec {
    Increment,
    Decrement,
}

impl IncDec {
    pub(crate) fn read(token: &[u8]) -> Option<IncDec> {
        Some(match token {
            b"++" => IncDec::Increment,
            b"--" => IncDec::Decrement,
            _ => return None,
        })
    }

    pub(crate) fn spelling(self) -> &'static str {
        match self {
            IncDec::Increment => "++",
            IncDec::Decrement => "--",
        }
    }
}

/// A binary operator of the ones ES 1.00 has.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub(crate) enum BinOp {
    Or,
    Xor,
    And,
    Eq,
    Ne,
    Less,
    Greater,
    LessEq,
    GreaterEq,
    Add,
    Sub,
    Mul,
    Div,
    Mod,
}

impl BinOp {
    pub(crate) fn read(token: &[u8]) -> Option<BinOp> {
        Some(match token {
            b"||" => BinOp::Or,
            b"^^" => BinOp::Xor,
            b"&&" => BinOp::And,
            b"==" => BinOp::Eq,
            b"!=" => BinOp::Ne,
            b"<" => BinOp::Less,
            b">" => BinOp::Greater,
            b"<=" => BinOp::LessEq,
            b">=" => BinOp::GreaterEq,
            b"+" => BinOp::Add,
            b"-" => BinOp::Sub,
            b"*" => BinOp::Mul,
            b"/" => BinOp::Div,
            b"%" => BinOp::Mod,
            _ => return None,
        })
    }

    /// As MSL spells it, which is as GLSL does but for `^^`: MSL has none, and of two bools it is
    /// whether they differ.
    pub(crate) fn spelling(self) -> &'static str {
        match self {
            BinOp::Or => "||",
            BinOp::Xor => "!=",
            BinOp::And => "&&",
            BinOp::Eq => "==",
            BinOp::Ne => "!=",
            BinOp::Less => "<",
            BinOp::Greater => ">",
            BinOp::LessEq => "<=",
            BinOp::GreaterEq => ">=",
            BinOp::Add => "+",
            BinOp::Sub => "-",
            BinOp::Mul => "*",
            BinOp::Div => "/",
            BinOp::Mod => "%",
        }
    }

    /// How tightly it binds: the higher, the tighter.
    pub(crate) fn precedence(self) -> u8 {
        match self {
            BinOp::Or => 1,
            BinOp::Xor => 2,
            BinOp::And => 3,
            BinOp::Eq | BinOp::Ne => 4,
            BinOp::Less | BinOp::Greater | BinOp::LessEq | BinOp::GreaterEq => 5,
            BinOp::Add | BinOp::Sub => 6,
            BinOp::Mul | BinOp::Div | BinOp::Mod => 7,
        }
    }
}

/// `=` and the compound assignments ES 1.00 has.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub(crate) enum AssignOp {
    Set,
    Add,
    Sub,
    Mul,
    Div,
    Mod,
}

impl AssignOp {
    pub(crate) fn read(token: &[u8]) -> Option<AssignOp> {
        Some(match token {
            b"=" => AssignOp::Set,
            b"+=" => AssignOp::Add,
            b"-=" => AssignOp::Sub,
            b"*=" => AssignOp::Mul,
            b"/=" => AssignOp::Div,
            b"%=" => AssignOp::Mod,
            _ => return None,
        })
    }

    pub(crate) fn spelling(self) -> &'static str {
        match self {
            AssignOp::Set => "=",
            AssignOp::Add => "+=",
            AssignOp::Sub => "-=",
            AssignOp::Mul => "*=",
            AssignOp::Div => "/=",
            AssignOp::Mod => "%=",
        }
    }
}

#[derive(Debug)]
pub(crate) struct Decl {
    pub(crate) ty: Type,
    pub(crate) name: Vec<u8>,
    /// The size between its brackets, at least one, where it was declared with brackets: `vec4
    /// x[1]` is an array of one, and `x[0]` on it is a vec4 where on a plain `vec4 x` it is a float.
    /// A shader compiler
    /// that writes GLSL declares the one-element array its source had, as a local, a parameter or a
    /// struct's member, and indexes it. See `Global::array`.
    pub(crate) array: Option<i32>,
    pub(crate) init: Option<Expr>,
}

impl Decl {
    pub(crate) fn new(ty: Type) -> Decl {
        Decl { ty, name: Vec::new(), array: None, init: None }
    }
}

/// A function's parameter.
#[derive(Debug)]
pub(crate) struct Param {
    pub(crate) ty: Type,
    /// Empty where the declaration gives it no name, and written so.
    pub(crate) name: Vec<u8>,
    pub(crate) array: Option<i32>,
    pub(crate) passing: Passing,
}

/// How an argument reaches a parameter: what its qualifiers come to in MSL.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub(crate) enum Passing {
    /// `in`, `const` or none.
    Value,
    /// `out` or `inout`: what the function assigns is the caller's, so MSL has a reference.
    Reference,
}

/// What follows a declared name in MSL: its size between brackets, where it is an array.
pub(crate) fn dimension(array: Option<i32>) -> Vec<u8> {
    array.map_or_else(Vec::new, |size| cat!("[", size, "]"))
}

#[derive(Debug)]
pub(crate) enum Stmt {
    Expr(Expr),
    /// One or more variables of a type; none, for `precision highp float;` inside a function.
    Decl(Vec<Decl>),
    If {
        cond: Expr,
        then: Box<Stmt>,
        otherwise: Option<Box<Stmt>>,
    },
    /// Boxed: the loop holds three expressions and is the rarest of statements.
    For(Box<For>),
    While {
        cond: Expr,
        body: Box<Stmt>,
    },
    DoWhile {
        body: Box<Stmt>,
        cond: Expr,
    },
    Return(Option<Expr>),
    Discard,
    Break,
    Continue,
    /// `{ ... }`, and `;` alone, which is an empty one.
    Block(Vec<Stmt>),
}

#[derive(Debug)]
pub(crate) struct For {
    pub(crate) init: Option<ForInit>,
    pub(crate) cond: Option<Expr>,
    pub(crate) step: Option<Expr>,
    pub(crate) body: Stmt,
}

/// What a `for` starts with: variables of a type, or an expression.
#[derive(Debug)]
pub(crate) enum ForInit {
    Declare(Vec<Decl>),
    Expr(Expr),
}

#[derive(Debug)]
pub(crate) struct Func {
    pub(crate) ret: Type,
    pub(crate) name: Vec<u8>,
    pub(crate) params: Vec<Param>,
    pub(crate) body: Vec<Stmt>,
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub(crate) enum Storage {
    Attribute,
    Varying,
    Uniform,
    Const,
    Plain,
}

#[derive(Debug)]
pub(crate) struct Global {
    pub(crate) storage: Storage,
    pub(crate) ty: Type,
    pub(crate) name: Vec<u8>,
    /// The size between its brackets, where the declaration had brackets at all: a `vec4 x[1]` and
    /// a plain `vec4 x` hold as much, and they are not the same type -- `x[0]` on the second one is
    /// a float.
    pub(crate) array: Option<i32>,
    pub(crate) init: Option<Expr>,
    /// For a varying, whether a primitive has one value of it, its first vertex's: `ios32_flat`.
    pub(crate) flat: bool,
    /// For one element of a sampler array, which is a sampler of its own from the parser on, where
    /// it came from. See `flatten_sampler_arrays`.
    pub(crate) element: Option<SamplerElement>,
}

impl Global {
    pub(crate) fn new(storage: Storage, ty: Type, name: Vec<u8>) -> Global {
        Global { storage, ty, name, array: None, init: None, flat: false, element: None }
    }

    /// How many of its type it holds: one, where it is not an array.
    pub(crate) fn count(&self) -> i32 {
        self.array.unwrap_or(1)
    }
}

/// Which element of which sampler array a sampler is.
#[derive(Debug)]
pub(crate) struct SamplerElement {
    /// The array it came out of, by the name the shader declared.
    pub(crate) array: Vec<u8>,
    pub(crate) index: i32,
    /// How many elements the array has.
    pub(crate) count: i32,
}

/// A member of a struct uniform, which is held as a uniform of its own -- an array where the struct
/// is in one. See `flatten_struct_uniforms`.
#[derive(Debug)]
pub(crate) struct Member {
    /// The struct uniform it came out of, by the name the shader declared.
    pub(crate) uniform: Vec<u8>,
    /// What GL lists: the member in each element of the arrays the struct is in, in the order they
    /// are held; one, where it is in none.
    pub(crate) listed: Vec<Listed>,
    /// The size between the member's own brackets, where it has any.
    pub(crate) array: Option<i32>,
}

/// One name GL lists for a member of a struct uniform.
#[derive(Debug)]
pub(crate) struct Listed {
    /// `light[1].ambient`, without the "[0]" an array is listed with.
    pub(crate) name: Vec<u8>,
    /// Which element of the uniform it is in; the first, where the uniform is no array.
    pub(crate) element: i32,
    /// Its place among all the uniform's: element by element, and in each member by member.
    pub(crate) rank: u32,
}

/// A structure the shader declares itself.
///
/// One shader compiler's output passes its vertex inputs and outputs in structs between helper
/// functions: `struct VS_OUT { vec4 Pos; vec2 UV; };`, a `VS_OUT vs_main(in VS_IN In)` that fills
/// one, and a main() that copies the members into the varyings. Only as values inside the shader: a
/// uniform's members are spread into uniforms of their own, and an attribute or varying of a struct
/// type is refused.
///
/// Each stage has its own, and the two can share a name with different members, so in Metal they
/// are spelled with the stage in front; see `Stage::struct_prefix`.
#[derive(Debug)]
pub(crate) struct StructDef {
    pub(crate) name: Vec<u8>,
    pub(crate) members: Vec<Decl>,
}

/// One stage's shader, read.
#[derive(Default, Debug)]
pub(crate) struct Shader {
    pub(crate) globals: Vec<Global>,
    pub(crate) funcs: Vec<Func>,
    pub(crate) structs: Vec<StructDef>,
    /// The globals the stage reads: see `usage::note_what_is_read`.
    pub(crate) read: Map<i32>,
    /// The uniforms that are a member of a struct uniform, by the name each is held under.
    pub(crate) members: Map<Member>,
    /// The elements of sampler arrays something samples, by the name each is held under.
    pub(crate) sampled: Names,
    /// Whether anything it compares with `==` or `!=` could be a struct.
    pub(crate) compares: bool,
}

impl Shader {
    /// The function a stage begins at: the first of the name, where a source has more than one.
    pub(crate) fn main(&self) -> Option<&Func> {
        self.funcs.iter().find(|f| f.is_main())
    }
}

impl Func {
    pub(crate) fn is_main(&self) -> bool {
        self.name == b"main"
    }
}
