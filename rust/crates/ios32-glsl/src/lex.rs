//! Tokens.

use crate::text::{R, at, cat, fail, id_cont, id_start, is_alnum, is_digit, is_space, span, stands_at};

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub(crate) enum Tk {
    End,
    Id,
    Num,
    Punct,
}

#[derive(Clone, Debug)]
pub(crate) struct Tok {
    pub(crate) k: Tk,
    pub(crate) s: Vec<u8>,
    pub(crate) line: i32,
}

/// Longest first, so `<=` is never read as `<` followed by `=`.
const PUNCT: [&[u8]; 21] = [
    b"<<=", b">>=", b"++", b"--", b"<=", b">=", b"==", b"!=", b"&&", b"||", b"^^", b"+=", b"-=", b"*=", b"/=", b"%=",
    b"&=", b"|=", b"^=", b"<<", b">>",
];

pub(crate) fn lex(src: &[u8]) -> R<Vec<Tok>> {
    let mut out = Vec::new();
    let mut i = 0;
    let mut line = 1i32;
    'next: while i < src.len() {
        let c = at(src, i);
        if c == b'\n' {
            line += 1;
            i += 1;
            continue;
        }
        if is_space(c) {
            i += 1;
            continue;
        }
        if c == b'/' && i + 1 < src.len() && at(src, i + 1) == b'/' {
            while i < src.len() && at(src, i) != b'\n' {
                i += 1;
            }
            continue;
        }
        if c == b'/' && i + 1 < src.len() && at(src, i + 1) == b'*' {
            i += 2;
            while i + 1 < src.len() && !(at(src, i) == b'*' && at(src, i + 1) == b'/') {
                if at(src, i) == b'\n' {
                    line += 1;
                }
                i += 1;
            }
            if i + 1 >= src.len() {
                return fail(cat!("unterminated comment"));
            }
            i += 2;
            continue;
        }
        if id_start(c) {
            let mut j = i;
            while j < src.len() && id_cont(at(src, j)) {
                j += 1;
            }
            out.push(Tok { k: Tk::Id, s: span(src, i, j).to_vec(), line });
            i = j;
            continue;
        }
        if is_digit(c) || (c == b'.' && i + 1 < src.len() && is_digit(at(src, i + 1))) {
            let mut j = i;
            let hex = c == b'0' && j + 1 < src.len() && matches!(at(src, j + 1), b'x' | b'X');
            if hex {
                j += 2;
            }
            while j < src.len()
                && (is_alnum(at(src, j))
                    || at(src, j) == b'.'
                    || (!hex && matches!(at(src, j), b'+' | b'-') && matches!(at(src, j.wrapping_sub(1)), b'e' | b'E')))
            {
                j += 1;
            }
            out.push(Tok { k: Tk::Num, s: span(src, i, j).to_vec(), line });
            i = j;
            continue;
        }
        for p in PUNCT {
            if stands_at(src, i, p) {
                out.push(Tok { k: Tk::Punct, s: p.to_vec(), line });
                i += p.len();
                continue 'next;
            }
        }
        out.push(Tok { k: Tk::Punct, s: vec![c], line });
        i += 1;
    }
    out.push(Tok { k: Tk::End, s: Vec::new(), line });
    Ok(out)
}
