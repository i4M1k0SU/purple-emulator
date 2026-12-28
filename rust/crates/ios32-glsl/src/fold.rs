//! Constant integer expressions: an array's size, which the parser counts as it reads it, and a
//! sampler array's subscript, which is folded from the tree.
//!
//! One arithmetic, counted in either of two ways. The C++ this was written from had a folder for
//! each, and they did not count alike: a size was GLSL's int, a number in it read as C's atoi reads
//! one, and a subscript was a long long, a number in it only where it was digits and nothing else.
//! Which sizes and subscripts a source is refused for, and what they come to, is part of what the
//! differential compares while the C++ is there to compare with, so both are kept, as the two
//! `Count`s below; the arithmetic between them is one, done in the wider and wrapped back.
//!
//! The parser does not make a tree of a size to fold: it counts as it reads, because a division by
//! zero is refused where it is read, before a name further on that is no constant, and because a
//! sum of a thousand terms is read by a loop and would be a tree a thousand deep.

use crate::ast::{BinOp, Expr, ExprKind, UnOp};
use crate::text::{Map, atoi, atoll};

/// What a constant expression is counted in.
pub(crate) trait Count: Copy {
    /// A number as written, where this count takes it for one.
    fn literal(text: &[u8]) -> Option<Self>;
    /// A `const int` of the file.
    fn int(v: i32) -> Self;
    fn wide(self) -> i64;
    /// `v` in this count's width, wrapped as the C++'s arithmetic wrapped.
    fn narrow(v: i64) -> Self;
}

/// An array's size, as the parser counts it: GLSL's int, with a number read as C's atoi reads one
/// -- `0x10` is 0 and `2.5` is 2 -- which is how the C++'s intLiteral read it.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub(crate) struct ArraySize(pub(crate) i32);

impl Count for ArraySize {
    fn literal(text: &[u8]) -> Option<Self> {
        Some(ArraySize(atoi(text)))
    }

    fn int(v: i32) -> Self {
        ArraySize(v)
    }

    fn wide(self) -> i64 {
        i64::from(self.0)
    }

    fn narrow(v: i64) -> Self {
        ArraySize(v as i32)
    }
}

/// A sampler array's subscript, as its flattening counts it: C's long long, with a number only
/// where it is decimal digits -- `0x1` and `1.0` are no constant -- which is how the C++'s
/// flattenSamplerArrays read it.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub(crate) struct Subscript(pub(crate) i64);

impl Count for Subscript {
    fn literal(text: &[u8]) -> Option<Self> {
        (!text.is_empty() && text.iter().all(u8::is_ascii_digit)).then(|| Subscript(atoll(text)))
    }

    fn int(v: i32) -> Self {
        Subscript(i64::from(v))
    }

    fn wide(self) -> i64 {
        self.0
    }

    fn narrow(v: i64) -> Self {
        Subscript(v)
    }
}

/// What `op` makes of two constants: the four operations a constant expression has here, wrapping.
/// None for a division by zero, and for every other operator.
///
/// Done in 64 bits and wrapped back, which for an int is what 32-bit arithmetic that wraps comes to:
/// a product of two ints fits in 64 bits, and the one quotient that does not fit in 32, the most
/// negative int by minus one, wraps back to itself as it does there.
pub(crate) fn arithmetic<C: Count>(op: BinOp, a: C, b: C) -> Option<C> {
    let (a, b) = (a.wide(), b.wide());
    let v = match op {
        BinOp::Add => a.wrapping_add(b),
        BinOp::Sub => a.wrapping_sub(b),
        BinOp::Mul => a.wrapping_mul(b),
        BinOp::Div if b == 0 => return None,
        BinOp::Div => a.wrapping_div(b),
        BinOp::Mod
        | BinOp::Or
        | BinOp::Xor
        | BinOp::And
        | BinOp::Eq
        | BinOp::Ne
        | BinOp::Less
        | BinOp::Greater
        | BinOp::LessEq
        | BinOp::GreaterEq => return None,
    };
    Some(C::narrow(v))
}

/// What an expression comes to, where it is a constant one: a literal, a `const int` of the file in
/// `names`, and the four operations over those, with a sign or in parentheses.
pub(crate) fn fold<C: Count>(e: &Expr, names: &Map<i32>) -> Option<C> {
    match &e.kind {
        ExprKind::Num(text) => C::literal(text),
        ExprKind::Id(name) => names.get(name).map(|&v| C::int(v)),
        ExprKind::Paren(x) => fold(x, names),
        ExprKind::Unary(op, x) => match op {
            UnOp::Minus => Some(C::narrow(fold::<C>(x, names)?.wide().wrapping_neg())),
            UnOp::Plus => fold(x, names),
            UnOp::Not | UnOp::Complement | UnOp::Increment | UnOp::Decrement => None,
        },
        // Both sides are folded before the operator is asked, as the C++ did; nothing here has a
        // side to take.
        ExprKind::Binary(op, a, b) => arithmetic(*op, fold(a, names)?, fold(b, names)?),
        ExprKind::Post(..)
        | ExprKind::Assign(..)
        | ExprKind::Cond(..)
        | ExprKind::Call { .. }
        | ExprKind::Member(..)
        | ExprKind::Index(..)
        | ExprKind::List(_)
        | ExprKind::Comma(..) => None,
    }
}
