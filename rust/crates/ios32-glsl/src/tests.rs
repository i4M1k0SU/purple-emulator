//! The crate's own tests: the pieces that answer as the C library did, and translations and refusals
//! whose words are the C++ translator's.

use std::collections::BTreeMap;

use crate::ast::{BinOp, Expr, ExprKind};
use crate::fold::{ArraySize, Subscript, arithmetic, fold};
use crate::lex::{Tk, lex};
use crate::preprocess::{EXPANSION_LIMIT, Preprocessor, with_line_feeds};
use crate::text::{NEST_LIMIT, atoi, atoll, find, is_space, strtoll_whole, trim, words};
use crate::types::Type;
use crate::{Program, Texture, Uniform, UniformKind, translate};

const FS: &[u8] = b"precision mediump float;\nvoid main() { gl_FragColor = vec4(1.0); }\n";
const VS: &[u8] = b"attribute vec4 a_pos;\nvoid main() { gl_Position = a_pos; }\n";

fn run(vs: &[u8], fs: &[u8]) -> Program {
    translate(vs, fs, &BTreeMap::new())
}

fn refusal(vs: &[u8], fs: &[u8]) -> String {
    match run(vs, fs).msl {
        Ok(msl) => panic!("translated: {}", String::from_utf8_lossy(&msl)),
        Err(error) => String::from_utf8_lossy(&error).into_owned(),
    }
}

fn msl(vs: &[u8], fs: &[u8]) -> String {
    match run(vs, fs).msl {
        Ok(msl) => String::from_utf8_lossy(&msl).into_owned(),
        Err(error) => panic!("refused: {}", String::from_utf8_lossy(&error)),
    }
}

/// A uniform's fields as the C ABI has them, the ones its kind has no use for at rest: offset,
/// size, components, flags, slot, elements.
fn flat(u: &Uniform) -> (u32, u32, i32, String, i32, u32) {
    let read: String =
        [(u.read_by.vertex, 'v'), (u.read_by.fragment, 'f')].iter().filter(|r| r.0).map(|r| r.1).collect();
    let array = if u.array { "a" } else { "" };
    match u.kind {
        UniformKind::Value { offset, size, components, matrix, integer, boolean } => {
            let kinds = [(matrix, "m"), (integer, "i"), (boolean, "b")];
            let kind = kinds.iter().filter(|k| k.0).map(|k| k.1).collect::<String>();
            (offset, size, components, array.to_owned() + &kind + &read, -1, 0)
        }
        UniformKind::Sampler { texture, slot, elements } => {
            let kind = match texture {
                Texture::Flat => "s",
                Texture::Cube => "sc",
                Texture::Shadow => "sh",
            };
            (0, 0, 1, array.to_owned() + kind + &read, slot, elements)
        }
    }
}

fn preprocessed(src: &[u8]) -> Result<String, String> {
    let lines = with_line_feeds(src);
    match Preprocessor::new(&lines).run() {
        Ok(text) => Ok(String::from_utf8_lossy(&text).into_owned()),
        Err(e) => Err(String::from_utf8_lossy(&e.0).into_owned()),
    }
}

#[test]
fn numbers_are_read_as_the_c_library_read_them() {
    assert_eq!(atoi(b"42"), 42);
    assert_eq!(atoi(b"  -17abc"), -17);
    assert_eq!(atoi(b"+9"), 9);
    assert_eq!(atoi(b"0x10"), 0);
    assert_eq!(atoi(b".5"), 0);
    assert_eq!(atoi(b"1e5"), 1);
    assert_eq!(atoi(b""), 0);
    // A number past the long's end is the long's end, and atoi answers the low half of it.
    assert_eq!(atoi(b"99999999999999999999"), -1);
    assert_eq!(atoi(b"-99999999999999999999"), 0);
    assert_eq!(atoi(b"4294967298"), 2);
    assert_eq!(atoll(b"9223372036854775807"), i64::MAX);
    assert_eq!(atoll(b"9223372036854775808"), i64::MAX);
    assert_eq!(atoll(b"-9223372036854775808"), i64::MIN);
    assert_eq!(atoll(b"-9223372036854775809"), i64::MIN);

    assert_eq!(strtoll_whole(b"17", 10), Some(17));
    assert_eq!(strtoll_whole(b"017", 8), Some(15));
    assert_eq!(strtoll_whole(b"08", 8), None);
    assert_eq!(strtoll_whole(b"1F", 16), Some(31));
    assert_eq!(strtoll_whole(b"0x1F", 16), Some(31));
    assert_eq!(strtoll_whole(b"0x", 16), None);
    assert_eq!(strtoll_whole(b"0xg", 16), None);
    assert_eq!(strtoll_whole(b"12ab", 10), None);
    assert_eq!(strtoll_whole(b"", 10), None);
    assert_eq!(strtoll_whole(b"99999999999999999999", 10), Some(i64::MAX));
}

#[test]
fn white_space_is_cs() {
    assert!(is_space(0x0b) && is_space(0x0c) && is_space(b'\r') && !is_space(0xa0) && !is_space(0));
    assert_eq!(trim(b" \t\r x y\x0b \r"), b"x y\x0b");
    assert_eq!(trim(b" \t "), b"");
    assert_eq!(words(b" a\x0bb\tc\n\rd\x0c").collect::<Vec<_>>(), [b"a", b"b", b"c", b"d"]);
    assert_eq!(find(b"abcabc", b"ca", 0), Some(2));
    assert_eq!(find(b"abc", b"", 3), Some(3));
    assert_eq!(find(b"abc", b"c", 9), None);
}

#[test]
fn a_line_ends_at_a_carriage_return_a_line_feed_or_both() {
    assert_eq!(with_line_feeds(b"a\rb\r\nc\n\rd\r"), b"a\nb\nc\n\nd\n");
    let unix = msl(VS, FS);
    assert_eq!(msl(&VS.replace(b"\n", b"\r"), &FS.replace(b"\n", b"\r\n")), unix);
}

trait Replace {
    fn replace(&self, from: &[u8], to: &[u8]) -> Vec<u8>;
}

impl Replace for [u8] {
    fn replace(&self, from: &[u8], to: &[u8]) -> Vec<u8> {
        let mut out = Vec::new();
        let mut i = 0;
        while i < self.len() {
            if self[i..].starts_with(from) {
                out.extend_from_slice(to);
                i += from.len();
            } else {
                out.push(self[i]);
                i += 1;
            }
        }
        out
    }
}

#[test]
fn the_preprocessor_keeps_the_lines_where_they_were() {
    assert_eq!(preprocessed(b"").unwrap(), "");
    assert_eq!(preprocessed(b"a").unwrap(), "a\n");
    assert_eq!(preprocessed(b"a\n\n").unwrap(), "a\n\n");
    assert_eq!(preprocessed(b"a /* x\ny */ b // c\nd").unwrap(), "a  \n b \nd\n");
    assert_eq!(preprocessed(b"#if 0\nx\n#else\ny\n#endif\nz").unwrap(), "\n\n\ny\n\nz\n");
    assert_eq!(preprocessed(b"/*#ifdef A\n#endif*/\nx").unwrap(), " \n\nx\n");
    assert_eq!(preprocessed(b"#define F(a, b) (a-b)\nF(1,\n -2)\nx").unwrap(), "\n(1- -2)\n\nx\n");
    assert_eq!(preprocessed(b"#define A B\n#define B(x) [x]\nA(3) A").unwrap(), "\n\n[3] B\n");
    assert_eq!(preprocessed(b"#define A A + 1\nA").unwrap(), "\nA + 1\n");
    assert_eq!(preprocessed(b"#endif]").unwrap_err(), "#endif without #if");
    assert_eq!(preprocessed(b"#\n# \t\nx").unwrap(), "\n\nx\n");
}

#[test]
fn an_if_is_evaluated_as_the_preprocessor_evaluates_it() {
    let taken =
        |e: &str| preprocessed(format!("#if {e}\nyes\n#else\nno\n#endif").as_bytes()).map(|t| t.contains("yes"));
    for (e, want) in [
        ("1", true),
        ("0", false),
        ("N", false),
        ("defined GL_ES", true),
        ("defined(GL_ES) && !defined ( X )", true),
        ("GL_ES == 1 // said", true),
        ("(3 << 2) % 5 == 2", true),
        ("0x1F > 30 && 017 == 15 && 10u == 10UL", true),
        ("1 ? 0 : 1", false),
        ("-1 < 0 && ~0 == -1 && !0", true),
        ("1 << 63 < 0", true),
        ("7 / 2 == 3 && -7 / 2 == -3 && -7 % 2 == -1", true),
        ("2 > 1 > 0", true),
        ("1 ^ 3 | 4 & 5", true),
        ("9223372036854775807 + 1 < 0", true),
        ("99999999999999999999 == 9223372036854775807", true),
    ] {
        assert_eq!(taken(e), Ok(want), "#if {e}");
    }
    // What is not the answer is still read: a division by zero behind a true || is one.
    for e in
        ["", "1 +", "08", "1/0", "1 || 1/0", "1 % 0", "(1", "1 2", "0x", "'a'", "1.0", "defined", "defined(X", "1 ? 2"]
    {
        assert_eq!(taken(e), Err(format!("unsupported #if expression '{e}' (line 1)")), "#if {e}");
    }
    assert_eq!(
        preprocessed(b"#if 0\n#if 1/0\n#endif\n#elif 1/0\n#endif").unwrap_err(),
        "unsupported #if expression '1/0' (line 4)"
    );
    assert_eq!(preprocessed(b"#if 1\n#elif 1/0\n#endif\nx").unwrap(), "\n\n\nx\n");
}

/// A type is read from the word GLSL has for it and written back as that word, and a bool vector is
/// kept as the int vector of its size.
#[test]
fn a_type_is_one_word_both_ways() {
    let words: [&[u8]; 20] = [
        b"void",
        b"float",
        b"int",
        b"bool",
        b"vec2",
        b"vec3",
        b"vec4",
        b"ivec2",
        b"ivec3",
        b"ivec4",
        b"bvec2",
        b"bvec3",
        b"bvec4",
        b"mat2",
        b"mat3",
        b"mat4",
        b"sampler2D",
        b"samplerCube",
        b"sampler2DShadow",
        b"samplerExternalOES",
    ];
    for word in words {
        let ty = Type::builtin(word).unwrap_or_else(|| panic!("{}", String::from_utf8_lossy(word)));
        assert_eq!(ty.glsl(), word);
        // Every type but a sampler has a row of the layout table, and only a sampler samples.
        assert_eq!(ty.info().is_none(), ty.is_sampler(), "{}", String::from_utf8_lossy(word));
    }
    for (bool_vector, int_vector) in [(&b"bvec2"[..], &b"ivec2"[..]), (b"bvec3", b"ivec3"), (b"bvec4", b"ivec4")] {
        let stored = Type::builtin(bool_vector).and_then(|t| t.stored_info()).map(|ti| ti.msl);
        assert_eq!(stored, Type::builtin(int_vector).and_then(|t| t.info()).map(|ti| ti.msl));
    }
    assert_eq!(Type::builtin(b"vec5"), None);
    assert_eq!(Type::builtin(b"sampler3D"), None);
}

/// One arithmetic in the two counts the C++'s two folders kept: an array's size in 32 bits with a
/// number as atoi reads it, a sampler array's subscript in 64 with a number only where it is
/// digits.
#[test]
fn a_constant_is_counted_as_the_folder_it_stands_in_counted_it() {
    let n = |text: &[u8]| Expr::leaf(ExprKind::Num(text.to_vec()), 1);
    let id = |name: &[u8]| Expr::leaf(ExprKind::Id(name.to_vec()), 1);
    let bin = |op, a, b| Expr::over(ExprKind::Binary(op, Box::new(a), Box::new(b)), 1);
    let names = BTreeMap::from([(b"K".to_vec(), 3)]);
    for (text, size, subscript) in [
        (&b"12"[..], Some(12), Some(12)),
        (b"0x10", Some(0), None),
        (b"2.5", Some(2), None),
        (b"1e3", Some(1), None),
        (b"99999999999", Some(1_215_752_191), Some(99_999_999_999)),
    ] {
        assert_eq!(fold::<ArraySize>(&n(text), &names), size.map(ArraySize), "{text:?}");
        assert_eq!(fold::<Subscript>(&n(text), &names), subscript.map(Subscript), "{text:?}");
    }
    let sum = bin(BinOp::Mul, id(b"K"), bin(BinOp::Sub, n(b"7"), n(b"2")));
    assert_eq!(fold::<ArraySize>(&sum, &names), Some(ArraySize(15)));
    assert_eq!(fold::<Subscript>(&sum, &names), Some(Subscript(15)));
    assert_eq!(fold::<Subscript>(&bin(BinOp::Div, n(b"1"), n(b"0")), &names), None);
    assert_eq!(fold::<Subscript>(&bin(BinOp::Mod, n(b"7"), n(b"2")), &names), None);
    assert_eq!(fold::<Subscript>(&id(b"L"), &names), None);
    // Wrapped in the count's own width, as the C++'s arithmetic wrapped.
    assert_eq!(arithmetic(BinOp::Add, ArraySize(i32::MAX), ArraySize(1)), Some(ArraySize(i32::MIN)));
    assert_eq!(arithmetic(BinOp::Mul, ArraySize(65536), ArraySize(65537)), Some(ArraySize(65536)));
    assert_eq!(arithmetic(BinOp::Div, ArraySize(i32::MIN), ArraySize(-1)), Some(ArraySize(i32::MIN)));
    assert_eq!(arithmetic(BinOp::Div, ArraySize(-7), ArraySize(2)), Some(ArraySize(-3)));
    assert_eq!(arithmetic(BinOp::Div, ArraySize(1), ArraySize(0)), None);
    assert_eq!(arithmetic(BinOp::Add, Subscript(i64::MAX), Subscript(1)), Some(Subscript(i64::MIN)));
    assert_eq!(arithmetic(BinOp::Div, Subscript(i64::MIN), Subscript(-1)), Some(Subscript(i64::MIN)));
}

/// An #if's or an #elif's expression is what follows the directive, whatever letters it begins
/// with. Both translators took `elif` off the front of one, so that `#if elifant` was `#if ant`,
/// `#if elif` was an empty expression and a refusal quoted what was left.
#[test]
fn an_expression_may_begin_with_elif() {
    let src = b"#define elifant 1\n#define elifbat 2\n#if elifant\na\n#endif\n#if 0\n#elif elifbat == 2\nb\n#endif\n\
                #if elif\nc\n#endif";
    assert_eq!(preprocessed(src).unwrap(), "\n\n\na\n\n\n\nb\n\n\n\n\n");
    assert_eq!(preprocessed(b"#if elif +\n#endif").unwrap_err(), "unsupported #if expression 'elif +' (line 1)");
    // The directive's own word is not the expression's: an #elif reads what follows it.
    assert_eq!(preprocessed(b"#if 0\n#elif 1\nx\n#endif").unwrap(), "\n\nx\n\n");
}

#[test]
fn tokens_are_cut_longest_first() {
    let toks = lex(b"a<<=b ++ 1.5e-3 0x1F-2 .5 x.y @\n\x00 <= ^^").unwrap();
    let texts: Vec<&[u8]> = toks.iter().map(|t| t.s.as_slice()).collect();
    let want: [&[u8]; 17] = [
        b"a", b"<<=", b"b", b"++", b"1.5e-3", b"0x1F", b"-", b"2", b".5", b"x", b".", b"y", b"@", b"\0", b"<=", b"^^",
        b"",
    ];
    assert_eq!(texts, want);
    assert_eq!(toks.last().map(|t| (t.k, t.line)), Some((Tk::End, 2)));
    assert_eq!(toks.iter().filter(|t| t.k == Tk::Num).count(), 4);
}

#[test]
fn a_pair_is_one_program() {
    let vs = b"attribute vec4 a_pos;\nattribute vec2 a_uv;\nattribute vec3 a_unused;\nuniform mat4 u_mvp;\n\
               uniform vec3 u_tint;\nvarying vec2 v_uv;\n\
               void main() { v_uv = a_uv.st; gl_Position = u_mvp * a_pos; }\n";
    let fs = b"precision mediump float;\nuniform sampler2D sampler;\nuniform vec3 u_tint;\nuniform bool u_on;\n\
               varying vec2 v_uv;\nvarying float v_lost;\n\
               void main() {\n  if (!u_on) discard;\n\
               gl_FragColor = vec4(texture2D(sampler, v_uv).rgb * u_tint, mod(v_lost, 2.0));\n}\n";
    let Program { msl, reflection: p } = translate(vs, fs, &BTreeMap::from([(b"a_uv".to_vec(), 0)]));
    let msl = msl.unwrap_or_else(|error| panic!("{}", String::from_utf8_lossy(&error)));
    let text = String::from_utf8_lossy(&msl);
    assert!(text.starts_with("#include <metal_stdlib>\nusing namespace metal;\n"));
    for want in [
        "struct Ios32Uniforms {\n    float4x4 u_mvp;\n    float3 u_tint;\n    int u_on;\n};\n",
        "    float2 a_uv [[attribute(0)]];\n",
        "    float4 a_pos [[attribute(1)]];\n",
        "    _out.v_uv = _in.a_uv.xy;\n",
        "    if (!_u.u_on)\n        discard_fragment();\n",
        "ios32r_sampler.sample(ios32r_sampler_smp, _in.v_uv).rgb * _u.u_tint), ios32_mod(_in.v_lost, 2.0));\n",
        "    texture2d<float> ios32r_sampler [[texture(0)]],\n    sampler ios32r_sampler_smp [[sampler(0)]]) {\n",
        "    _out.position.z = (_out.position.z + _out.position.w) * 0.5;\n    return _out;\n}\n",
    ] {
        assert!(text.contains(want), "no {want:?} in\n{text}");
    }
    let attributes: Vec<_> = p.attributes.iter().map(|a| (&a.name[..], a.index, a.components, a.active)).collect();
    assert_eq!(attributes, [(&b"a_pos"[..], 1, 4, true), (b"a_uv", 0, 2, true), (b"a_unused", 2, 3, false)]);
    let uniforms: Vec<_> = p.uniforms.iter().map(|u| (&u.name[..], u.array_len, u.kind, u.read_by)).collect();
    let value = |offset, size, components, matrix, integer| {
        // The one integer of these is the bool.
        UniformKind::Value { offset, size, components, matrix, integer, boolean: integer }
    };
    let read_by = |vertex, fragment| crate::PerStage { vertex, fragment };
    assert_eq!(
        uniforms,
        [
            (&b"u_mvp"[..], 1, value(0, 64, 16, true, false), read_by(true, false)),
            (b"u_tint", 1, value(64, 16, 3, false, false), read_by(false, true)),
            (
                b"sampler",
                1,
                UniformKind::Sampler { texture: Texture::Flat, slot: 0, elements: 1 },
                read_by(false, true)
            ),
            (b"u_on", 1, value(80, 4, 1, false, true), read_by(false, true)),
        ]
    );
    assert_eq!((p.uniform_size, p.sampler_count, p.uses_discard, p.uses_point_coord), (96, 1, true, false));
    assert_eq!(p.unwritten_varyings, [b"v_lost".to_vec()]);
}

#[test]
fn a_refusal_says_what_the_cxx_translator_said() {
    for (vs, fs, want) in [
        (&b""[..], FS, "the vertex shader has no main()"),
        (VS, b"", "the fragment shader has no main()"),
        (b"void main() { gl_Position = vec4(0.0) }", FS, "vertex shader: expected ';' but found '}' on line 1"),
        (VS, b"\n\nvoid main() { gl_FragColor = nothing; ", "unterminated block"),
        (VS, b"precision mediump float", "fragment shader: expected ';' but found '' on line 2"),
        (b"#if 1\nvoid main() {}", FS, "unterminated #if in shader"),
        (b"#import <x>\nvoid main() {}", FS, "unsupported preprocessor directive #import"),
        (b"#define F(a) a\nvoid main() { F(1, 2); }", FS, "macro F takes 1 arguments and was given 2"),
        (b"#define F(a) a\nvoid main() { F(1; }", FS, "macro F( is not closed on its line"),
        (b"vec5 x;\nvoid main() {}", FS, "vertex shader: 'vec5' is not a type (line 1)"),
        (b"void main() { gl_FragColor = vec4(1.0); }", FS, "gl_FragColor is not available to a vertex shader"),
        (VS, b"void main() { gl_FragColor = gl_Position; }", "gl_Position is not available to a fragment shader"),
        (VS, b"void main() {\n gl_FragColor = a_pos; }", "attribute 'a_pos' read by the fragment shader (line 2)"),
        (VS, b"attribute vec4 a;\nvoid main() {}", "attribute 'a' in a fragment shader"),
        (VS, b"void main() { gl_FragColor = texture2D(x, vec2(0.0)); }", "'x' is not a sampler"),
        (VS, b"void main() { gl_FragData[1] = vec4(0.0); }", "only gl_FragData[0] has a colour attachment behind it"),
        (
            VS,
            b"uniform sampler2D s[4];\nvoid main() { gl_FragColor = texture2D(s[4], vec2(0.0)); }",
            "fragment shader: the sampler array 's' has 4 elements and is indexed at 4",
        ),
        (
            VS,
            b"uniform sampler2D s[17];\nvoid main() { gl_FragColor = texture2D(s[0], vec2(0.0)); }",
            "the program declares 17 samplers, counting each element of an array, and Metal binds sixteen",
        ),
        (
            VS,
            b"uniform sampler2D s[70000];\nvoid main() {}",
            "'s' has 70000 elements, more than can be written out one at a time",
        ),
        (
            b"struct L { vec4 c; };\nuniform L l[2];\nvoid main() { gl_Position = l.c; }",
            FS,
            "vertex shader: 'c' is asked of the array 'l' and not of an element of it (line 3)",
        ),
        (b"varying mat3 m[2];\nvoid main() {}", FS, "varying 'm' is an array of matrices"),
        (b"sampler2D s;\nvoid main() {}", FS, "no Metal equivalent for type 'sampler2D'"),
        (b"float f[2/0];\nvoid main() {}", FS, "an array size divides by zero"),
        (b"void main() { (1.0)(2.0); }", FS, "only a named function or constructor can be called (line 1)"),
    ] {
        assert_eq!(refusal(vs, fs), want);
    }
    // A refusal that quotes a NUL ends at it, as the C string that carried it did.
    assert_eq!(refusal(b"void main() { \0 }", FS), "unexpected '");
}

#[test]
fn a_refusal_keeps_what_the_translation_had_got_to() {
    let p = run(
        b"attribute vec2 a;\nuniform vec4 u;\nvoid main() { gl_Position = u; }",
        b"uniform vec4 b[268435456];\nvoid main() { discard; }",
    );
    assert_eq!(p.msl, Err(b"uniform 'b' ends past the 4294967295 bytes a uniform buffer's layout can count".to_vec()));
    let p = p.reflection;
    assert_eq!((p.attributes.len(), p.uniforms.len(), p.uniform_size, p.sampler_count), (1, 1, 0, 0));
    assert!(!p.uses_discard);
}

/// GLSL ES 1.00, 4.1.9: an array's size is a constant integral expression greater than zero. A size
/// below one was taken, and wrapped the uniform layout: `u[1-2]` was 4294967280 bytes, and the
/// uniform after it was laid over the one before.
#[test]
fn an_array_has_at_least_one_element() {
    let sized = |size: &str| format!("uniform vec4 a[2];\nuniform vec4 u[{size}];\nuniform vec4 b;\nvoid main() {{}}");
    let said = |n: i64| {
        format!("vertex shader: an array of {n} elements (line 2); an array's size is a constant greater than zero")
    };
    for (size, elements) in [("1-2", -1), ("0", 0), ("(2 - 2) * 3", 0), ("-1", 0), ("1 - 2147483647 - 2", -2147483648)]
    {
        // A sign is no part of a size as this reads one: `-1` is refused at the '-', as it was.
        let want = if size == "-1" { "expected an array size".to_owned() } else { said(elements) };
        assert_eq!(refusal(sized(size).as_bytes(), FS), want, "u[{size}]");
    }
    for (fs, want) in [
        (&b"void main() {\n  float w[0];\n}"[..], "fragment shader: an array of 0 elements (line 2); "),
        (
            b"const int N = 3;\nvec4 f(vec4 x[N - 4]) { return x[0]; }\nvoid main() {}",
            "fragment shader: an array of -1 elements (line 2); ",
        ),
        (b"struct L { float k[0]; };\nvoid main() {}", "fragment shader: an array of 0 elements (line 1); "),
        (b"varying vec2 v[2 / 3];\nvoid main() {}", "fragment shader: an array of 0 elements (line 1); "),
        (b"uniform sampler2D s[0];\nvoid main() {}", "fragment shader: an array of 0 elements (line 1); "),
    ] {
        assert_eq!(refusal(VS, fs), format!("{want}an array's size is a constant greater than zero"));
    }
    // One is an array, and so is what the layout was not asked to hold before.
    let one = msl(sized("3 - 2").as_bytes(), FS);
    assert!(one.contains("    float4 a[2];\n    float4 u[1];\n    float4 b;\n"), "{one}");
}

/// An offset and a size are 32 bits to all who read them, and the layout wrapped in as many: four
/// gigabytes of uniform came to none, and the next was laid over it.
#[test]
fn a_uniform_buffer_is_counted_to_the_last_byte_and_no_further() {
    let vs = |before: &str, n: u32| {
        format!(
            "attribute vec4 p;\n{before}uniform vec4 a[{n}];\nuniform vec4 b;\nvoid main() {{ gl_Position = p + a[0] + b; }}"
        )
    };
    let p = run(vs("", 268435454).as_bytes(), FS);
    assert!(p.msl.is_ok());
    let uniforms: Vec<_> = p.reflection.uniforms.iter().map(|u| (&u.name[..], flat(u).0, flat(u).1)).collect();
    assert_eq!(uniforms, [(&b"a"[..], 0, 0xFFFF_FFE0), (b"b", 0xFFFF_FFE0, 16)]);
    assert_eq!(p.reflection.uniform_size, 0xFFFF_FFF0);
    let past =
        |name: &str| format!("uniform '{name}' ends past the 4294967295 bytes a uniform buffer's layout can count");
    assert_eq!(refusal(vs("", 268435455).as_bytes(), FS), past("b"));
    assert_eq!(refusal(vs("", 268435456).as_bytes(), FS), past("a"));
    assert_eq!(refusal(vs("", 2147483647).as_bytes(), FS), past("a"));
    assert_eq!(refusal(vs("uniform float f;\n", 268435454).as_bytes(), FS), past("b"));
    // What it had got to stays: the uniforms before the one that does not fit.
    let p = run(vs("uniform float f;\n", 268435455).as_bytes(), FS);
    assert_eq!(p.msl, Err(past("a").into_bytes()));
    assert_eq!((p.reflection.uniforms.len(), p.reflection.uniform_size), (1, 0));
}

#[test]
fn a_refusal_is_an_error_with_its_words() {
    let refused: Box<dyn std::error::Error> = Box::new(crate::text::GlslError(b"#endif without #if".to_vec()));
    assert_eq!(refused.to_string(), "#endif without #if");
    let not_utf8: Box<dyn std::error::Error> = Box::new(crate::text::GlslError(b"bad \xff".to_vec()));
    assert_eq!(not_utf8.to_string(), "bad \u{FFFD}");
}

/// What the macros of a source make is counted as it is made, and refused in the words of a C++
/// translator out of memory before it passes `EXPANSION_LIMIT`: no buffer of the preprocessor, nor
/// all of them together, is ever longer than the count, which never passes the limit.
#[test]
fn an_expansion_is_refused_before_it_passes_the_limit() {
    let refused = |src: &[u8]| {
        let lines = with_line_feeds(src);
        let mut p = Preprocessor::new(&lines);
        let said = p.run().map(|_| ()).map_err(|e| String::from_utf8_lossy(&e.0).into_owned());
        (said, p.made())
    };
    // A macro of a megabyte named forty times on a line: forty megabytes made before the line was
    // asked how long it had come to, and a thousand times as many names were a thousand times that.
    let mut wide = b"#define M ".to_vec();
    wide.resize(wide.len() + (1 << 20), b'x');
    wide.extend_from_slice(b"\nfloat f = M");
    wide.extend_from_slice(&b" M".repeat(40));
    wide.extend_from_slice(b";\n");
    // Forty macros, each naming the one before twice: a terabyte at the top.
    let mut doubling = b"#define A0 x\n".to_vec();
    for n in 1..=40 {
        doubling.extend_from_slice(format!("#define A{n} A{m} A{m}\n", m = n - 1).as_bytes());
    }
    let mut called = doubling.clone();
    called.extend_from_slice(b"float f = A40;\n");
    // Through the arguments of a call, and through the passes of an `#if`.
    let mut through_a_call = doubling.clone();
    through_a_call.extend_from_slice(b"#define F(a, b) a b a b\nfloat f = F(A30, A30);\n");
    let mut in_an_if = doubling.clone();
    in_an_if.extend_from_slice(b"#if A40 > 0\n#endif\n");
    for src in [&wide, &called, &through_a_call, &in_an_if] {
        let (said, made) = refused(src);
        assert_eq!(said, Err("std::bad_alloc".to_owned()));
        assert!(made <= EXPANSION_LIMIT && made > EXPANSION_LIMIT / 2, "{made} bytes made");
    }
    let mut vs = called.clone();
    vs.extend_from_slice(VS);
    assert_eq!(refusal(&vs, FS), "std::bad_alloc");
    // Short of the limit it is the expansion it always was.
    let mut short = doubling.clone();
    short.extend_from_slice(b"float f = A10;\n");
    let text = preprocessed(&short).unwrap();
    assert_eq!(text.matches('x').count(), 1024);
}

/// How deep a source nests is held to `NEST_LIMIT`, each way it can nest: the deepest that
/// translates is one inside the limit, one more is refused in words, and so are fifty thousand,
/// which ended the process when nothing counted -- a stack that runs out is no panic and no error.
#[test]
fn a_source_nests_as_deep_as_the_limit_and_no_deeper() {
    let nest = |n: usize, open: &str, inner: &str, close: &str| open.repeat(n) + inner + &close.repeat(n);
    let fragment = |head: &str, body: String| {
        let fs = format!(
            "{head}precision mediump float;\nuniform float u;\nuniform vec4 w;\nuniform int k;\nvoid main() {{ {body} }}\n"
        );
        (VS.to_vec(), fs.into_bytes())
    };
    let limit = NEST_LIMIT as usize;
    let deep = |line: usize| format!("fragment shader: nested more than {limit} deep on line {line}");
    type Source<'a> = &'a dyn Fn(usize) -> (Vec<u8>, Vec<u8>);
    let cases: [(&str, usize, String, Source); 14] = [
        // A statement, the two sides of its assignment and the constructor's argument are four.
        ("parentheses", limit - 4, deep(5), &|n| {
            fragment("", format!("gl_FragColor = vec4({});", nest(n, "(", "u", ")")))
        }),
        ("calls", limit - 4, deep(5), &|n| {
            fragment("", format!("gl_FragColor = vec4({});", nest(n, "abs(", "u", ")")))
        }),
        ("prefix operators", limit - 4, deep(5), &|n| {
            fragment("", format!("gl_FragColor = vec4({}u);", "- ".repeat(n)))
        }),
        ("blocks", limit - 4, deep(5), &|n| fragment("", nest(n, "{", "gl_FragColor = vec4(u);", "}"))),
        ("an else-if ladder", limit - 2, deep(5), &|n| {
            fragment(
                "",
                "if (k == 0) discard; ".to_owned() + &"else if (k == 1) discard; ".repeat(n) + "gl_FragColor = w;",
            )
        }),
        ("conditionals", limit - 4, deep(5), &|n| {
            fragment("", format!("gl_FragColor = vec4({}u);", "k == 0 ? u : ".repeat(n)))
        }),
        ("assignments", limit - 2, deep(5), &|n| {
            fragment("", format!("float a; {}u; gl_FragColor = vec4(a);", "a = ".repeat(n)))
        }),
        // No call inside a call: a tree as deep as the run is long, under the nodes above it.
        ("a sum", limit - 3, deep(5), &|n| fragment("", format!("gl_FragColor = vec4(u{});", " + u".repeat(n)))),
        ("members", limit - 2, deep(5), &|n| fragment("", format!("gl_FragColor = w{};", ".wzyx".repeat(n)))),
        ("commas", limit - 1, deep(5), &|n| {
            fragment("", format!("float a = 0.0; a{}; gl_FragColor = vec4(a);", ", a".repeat(n)))
        }),
        ("an array's size", limit, deep(1), &|n| {
            fragment(&format!("uniform vec4 z[{}];\n", nest(n, "(", "2", ")")), "gl_FragColor = z[1];".into())
        }),
        ("an #if's parentheses", limit - 1, format!("#if expression nested more than {limit} deep (line 2)"), &|n| {
            fragment(
                &format!("\n#if {} || {}0\n#endif\n", nest(n, "(", "0", ")"), "! ".repeat(n)),
                "gl_FragColor = w;".into(),
            )
        }),
        ("an #if's conditionals", limit - 1, format!("#if expression nested more than {limit} deep (line 1)"), &|n| {
            fragment(&format!("#if {}1\n#endif\n", "0 ? 0 : ".repeat(n)), "gl_FragColor = w;".into())
        }),
        ("macros that name macros", limit - 2, format!("macros nested more than {limit} deep"), &|n| {
            let chain: String = (0..n).map(|i| format!("#define M{i} M{}\n", i + 1)).collect();
            fragment(&format!("{chain}#define M{n} w\n"), "gl_FragColor = M0;".into())
        }),
    ];
    for (what, at_most, refused, source) in cases {
        let translates = |n: usize| {
            let (vs, fs) = source(n);
            run(&vs, &fs).msl.is_ok()
        };
        assert_eq!((1..=2 * limit).rev().find(|&n| translates(n)), Some(at_most), "{what}");
        // The line is the source's, whichever it is; these are all on one.
        let (vs, fs) = source(at_most + 1);
        assert_eq!(refusal(&vs, &fs), refused, "{what}, one past");
        let (vs, fs) = source(50_000);
        assert_eq!(refusal(&vs, &fs), refused, "{what}, fifty thousand deep");
    }
    // An argument of a macro's call is read from inside the call, and a call in it from inside that.
    let calls = |n: usize| fragment("#define F(x) x\n", format!("gl_FragColor = vec4({});", nest(n, "F(", "u", ")")));
    let (vs, fs) = calls(limit - 1);
    assert!(run(&vs, &fs).msl.is_ok());
    let (vs, fs) = calls(limit);
    assert_eq!(refusal(&vs, &fs), format!("macros nested more than {limit} deep"));
    // What is not nested is not counted: a thousand statements, a thousand arguments.
    let (vs, fs) = fragment(
        "",
        "gl_FragColor = w; ".repeat(1000) + &format!("float a = max({}u);", "u + (u * 2.0), ".repeat(1000)),
    );
    assert!(run(&vs, &fs).msl.is_ok());
}

/// Mutants of a few sources, made by a generator that is the same every run: each has to come back
/// as a program or a refusal. The tests are built with overflow checks, which the library as it is
/// linked is not, so an addition that could wrap is found here.
#[test]
fn no_source_is_more_than_a_refusal() {
    let sources: [&[u8]; 6] = [
        VS,
        FS,
        b"#define N 3\n#if N > 2 && defined(GL_ES)\nstruct L { vec4 c[1]; float k; };\nuniform L l[N * 2];\n#endif\n\
          uniform sampler2D s[N];\nvarying vec2 v[2];\nvarying mat3 m;\nconst int K = N - 1;\nfloat g[4];\n\
          vec4 f(sampler2D t, in vec2 uv, out float o) { o = g[0]; return texture2D(t, uv, 0.5) * l[1].k; }\n\
          void main() { float o; for (int i = 0; i < 2; ++i) { v[i] = vec2(float(i)); }\n\
          gl_Position = f(s[K], v[1], o) + vec4(m[0], l[0].c[0].x); }\n",
        b"precision highp float;\n#define MIX(a, b) mix(a, \\\n b, 0.5)\nuniform samplerCube c;\nuniform bvec3 on;\n\
          varying vec2 v[2];\nvarying mat3 m;\nconst vec3 k = vec3(1.0, 2.0, 3.0);\nvec2 tmp;\n\
          float h(float x) { return x > 0.0 ? atan(x, 2.0) : -x; }\n\
          void main() {\n  tmp = v[0].ts;\n  int n = 0;\n  do { n++; } while (n < 3);\n\
          if (on.x && gl_FrontFacing) discard;\n\
          gl_FragData[0] = textureCube(c, m * k) * h(gl_PointCoord.x) + vec4(tmp, gl_FragCoord.zw);\n}\n",
        b"attribute vec4 vertex;\nattribute vec4 color;\nuniform mat4 mvp;\nvarying vec4 c;\n\
          void main() { c = color; gl_PointSize = 2.0; gl_Position = mvp * vertex; }\r\n",
        b"uniform vec4 color;\nvarying vec4 c;\nuniform sampler2DShadow sh;\n\
          void main() { vec4 color2 = color * c; gl_FragColor = color2 * shadow2DEXT(sh, c.xyz); }",
    ];
    let mut state = 0x9E37_79B9_7F4A_7C15u64;
    let mut below = |n: usize| {
        state ^= state << 13;
        state ^= state >> 7;
        state ^= state << 17;
        if n == 0 { 0 } else { ((state >> 11) % n as u64) as usize }
    };
    let inserts: [&[u8]; 12] = [
        b"#if 1\n",
        b"#else\n",
        b"#endif\n",
        b"\0",
        b"\xff",
        b"[",
        b"99999999999",
        b"(",
        b"/*",
        b"\r",
        b"#define ",
        b"- -",
    ];
    let (mut translated, mut refused) = (0, 0);
    for round in 0..1500 {
        let mut pair = [sources[round % 3 * 2].to_vec(), sources[round % 3 * 2 + 1].to_vec()];
        for _ in 0..1 + below(3) {
            let s = &mut pair[below(2)];
            let at = below(s.len() + 1);
            match below(5) {
                0 => s.truncate(at),
                1 if at < s.len() => {
                    let end = (at + 1 + below(6)).min(s.len());
                    s.drain(at..end);
                }
                2 if at < s.len() => {
                    let end = (at + 1 + below(8)).min(s.len());
                    let piece = s[at..end].to_vec();
                    s.splice(at..at, piece);
                }
                3 => {
                    let piece = inserts[below(inserts.len())];
                    s.splice(at..at, piece.iter().copied());
                }
                _ if at < s.len() => s[at] = s[below(s.len())],
                _ => {}
            }
        }
        match run(&pair[0], &pair[1]).msl {
            Ok(msl) => {
                assert!(!msl.is_empty());
                translated += 1;
            }
            Err(error) => {
                assert!(!error.is_empty());
                refused += 1;
            }
        }
    }
    assert!(translated > 50 && refused > 500, "{translated} translated, {refused} refused");
}

struct Pair {
    vertex: Vec<u8>,
    fragment: Vec<u8>,
    bound: BTreeMap<Vec<u8>, i32>,
}

/// A pair file as `core/include/ios32/glsl_corpus.h` writes one.
fn read_pair(data: &[u8]) -> Option<Pair> {
    fn line<'a>(data: &'a [u8], at: &mut usize) -> Option<&'a [u8]> {
        let end = *at + data[*at..].iter().position(|&c| c == b'\n')?;
        let out = &data[*at..end];
        *at = end + 1;
        Some(out)
    }
    fn take<'a>(data: &'a [u8], at: &mut usize, n: usize) -> Option<&'a [u8]> {
        if data.get(*at + n) != Some(&b'\n') {
            return None;
        }
        let out = &data[*at..*at + n];
        *at += n + 1;
        Some(out)
    }
    fn number(text: &[u8]) -> Option<i64> {
        std::str::from_utf8(text).ok()?.parse().ok()
    }
    let mut at = 0;
    if line(data, &mut at)? != b"ios32-glsl-pair 1" {
        return None;
    }
    let count = number(line(data, &mut at)?.strip_prefix(b"bound ")?)?;
    let mut bound = BTreeMap::new();
    for _ in 0..count {
        let head = line(data, &mut at)?.strip_prefix(b"attrib ")?;
        let space = head.iter().position(|&c| c == b' ')?;
        let (location, length) = (number(&head[..space])?, number(&head[space + 1..])?);
        bound.insert(take(data, &mut at, length as usize)?.to_vec(), location as i32);
    }
    let length = number(line(data, &mut at)?.strip_prefix(b"vertex ")?)?;
    let vertex = take(data, &mut at, length as usize)?.to_vec();
    let length = number(line(data, &mut at)?.strip_prefix(b"fragment ")?)?;
    let fragment = take(data, &mut at, length as usize)?.to_vec();
    (at == data.len()).then_some(Pair { vertex, fragment, bound })
}

/// Everything a caller can read of a program, on one line: the line `m32run --glsl-say --lines`
/// prints, which tests/shaders/edge/expected.tsv keeps.
fn said(p: &Program) -> String {
    fn one_line(s: &[u8]) -> String {
        s.iter()
            .map(|&c| {
                if !(0x20..0x7f).contains(&c) || c == b'\\' { format!("\\x{c:02x}") } else { char::from(c).to_string() }
            })
            .collect()
    }
    let fnv =
        |msl: &[u8]| msl.iter().fold(1469598103934665603u64, |h, &c| (h ^ u64::from(c)).wrapping_mul(1099511628211));
    let mut s = match &p.msl {
        Ok(msl) => format!("ok msl={:016x}/{}", fnv(msl), msl.len()),
        Err(error) => format!("refused: {} |", one_line(error)),
    };
    let p = &p.reflection;
    let attributes: Vec<String> = p
        .attributes
        .iter()
        .map(|a| {
            // Of a matrix, how many locations it is spread over too.
            let spread = if a.locations == 1 { String::new() } else { format!("/{}", a.locations) };
            let read = if a.active { "read" } else { "unread" };
            format!("{}:{}:{}{spread}:{read}", one_line(&a.name), a.index, a.components)
        })
        .collect();
    let uniforms: Vec<String> = p
        .uniforms
        .iter()
        .map(|u| {
            let (offset, size, components, flags, slot, elements) = flat(u);
            // Of an array listed in part, how many of its elements are.
            let listed = if u.listed == u.array_len { String::new() } else { format!("/{}", u.listed) };
            let name = one_line(&u.name);
            format!("{name}:{offset}:{size}:{components}:{}{listed}:{flags}:{slot}:{elements}", u.array_len)
        })
        .collect();
    let unwritten: Vec<String> = p.unwritten_varyings.iter().map(|v| one_line(v)).collect();
    s += &format!(
        " A[{}] U[{}] size={} samplers={} discard={} pointcoord={}{} unwritten=[{}]",
        attributes.join(","),
        uniforms.join(","),
        p.uniform_size,
        p.sampler_count,
        u8::from(p.uses_discard),
        u8::from(p.uses_point_coord),
        if p.uses_flat { " flat" } else { "" },
        unwritten.join(",")
    );
    s
}

/// tests/shaders/edge: pairs made to reach each thing the translator does and each thing it
/// refuses, and beside them what the C++ translator answered for each when this one was written
/// from it. Here with overflow checks on, which the arms of m32run that run the linked library have
/// not.
#[test]
fn the_pairs_of_the_edge_directory_are_answered_as_they_were() {
    let dir = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../../../tests/shaders/edge");
    let expected = std::fs::read_to_string(dir.join("expected.tsv")).unwrap();
    let (mut pairs, mut translated) = (0, 0);
    for row in expected.lines() {
        let (name, want) = row.split_once('\t').unwrap();
        let data = std::fs::read(dir.join(format!("{name}.glslpair"))).unwrap();
        let pair = read_pair(&data).unwrap_or_else(|| panic!("{name} is not a pair file"));
        let p = translate(&pair.vertex, &pair.fragment, &pair.bound);
        assert_eq!(said(&p), want, "{name}");
        pairs += 1;
        translated += usize::from(p.msl.is_ok());
    }
    let files = std::fs::read_dir(&dir).unwrap().filter_map(Result::ok);
    assert_eq!(
        pairs,
        files.filter(|e| e.path().extension().is_some_and(|x| x == "glslpair")).count(),
        "a pair file has no line in expected.tsv"
    );
    assert!(pairs >= 120 && translated >= 40 && pairs - translated >= 75, "{pairs} pairs, {translated} translated");
}

/// GL_EXT_shader_texture_lod's six, which an iPhone 5 linked in a fragment shader (devprobe's
/// fw.gles.shader.textureLod): the level ones are the vertex shader's spellings with a level, and the
/// gradient ones give Metal a gradient. They went through as calls to functions nobody defined.
#[test]
fn the_texture_lod_extension_samples_at_a_level_or_a_gradient() {
    let vs = b"attribute vec4 p;\nattribute vec2 t;\nvarying vec2 v;\nvoid main() { v = t; gl_Position = p; }\n";
    let fs = b"#extension GL_EXT_shader_texture_lod : enable\nprecision mediump float;\nuniform sampler2D s;\n\
               uniform samplerCube c;\nvarying vec2 v;\nvoid main() { gl_FragColor = texture2DLodEXT(s, v, 0.0)\n\
               + texture2DProjLodEXT(s, vec3(v, 2.0), 1.0) + textureCubeLodEXT(c, vec3(v, 1.0), 2.0)\n\
               + texture2DGradEXT(s, v, vec2(0.5), vec2(0.25)) + texture2DProjGradEXT(s, vec4(v, 0.0, 2.0), \
               vec2(1.0), vec2(1.0))\n + textureCubeGradEXT(c, vec3(v, 1.0), vec3(0.5), vec3(0.5)); }\n";
    let out = msl(vs, fs);
    for want in [
        "s.sample(s_smp, _in.v, level(0.0))",
        "s.sample(s_smp, ios32_proj(float3(_in.v, 2.0)), level(1.0))",
        "c.sample(c_smp, float3(_in.v, 1.0), level(2.0))",
        "s.sample(s_smp, _in.v, gradient2d(float2(0.5), float2(0.25)))",
        "s.sample(s_smp, ios32_proj(float4(_in.v, 0.0, 2.0)), gradient2d(float2(1.0), float2(1.0)))",
        "c.sample(c_smp, float3(_in.v, 1.0), gradientcube(float3(0.5), float3(0.5)))",
    ] {
        assert!(out.contains(want), "no {want} in:\n{out}");
    }
    assert!(!out.contains("EXT("), "an extension's name left as a call:\n{out}");
    let two = b"precision mediump float;\nuniform sampler2D s;\nvarying vec2 v;\n\
                void main() { gl_FragColor = texture2DGradEXT(s, v, v); }\n";
    assert_eq!(refusal(vs, two), "texture2DGradEXT needs two gradients");
}

/// The fragment shaders devprobe linked on an iPhone 5 for the four GLSL extensions its list names
/// (fw.gles.shader.derivatives, textureLod, shadowSamplers, framebufferFetch), against its vertex
/// shader: each translates. The fourth was refused here, at the link, while the device linked it.
#[test]
fn the_four_extensions_the_device_linked_translate() {
    let vs = b"attribute vec4 p;\nattribute vec2 t;\nvarying vec2 v;\nvoid main() { v = t; gl_Position = p; }\n";
    for fs in [
        &b"#extension GL_OES_standard_derivatives : enable\nprecision mediump float;\nvarying vec2 v;\n\
           void main() { gl_FragColor = vec4(dFdx(v), fwidth(v.x), 1.0); }\n"[..],
        b"#extension GL_EXT_shader_texture_lod : enable\nprecision mediump float;\nuniform sampler2D s;\n\
           varying vec2 v;\nvoid main() { gl_FragColor = texture2DLodEXT(s, v, 0.0); }\n",
        b"#extension GL_EXT_shadow_samplers : enable\nprecision mediump float;\nuniform sampler2DShadow s;\n\
           varying vec2 v;\nvoid main() { gl_FragColor = vec4(shadow2DEXT(s, vec3(v, 0.5))); }\n",
        b"#extension GL_EXT_shader_framebuffer_fetch : require\nprecision mediump float;\n\
           void main() { gl_FragColor = gl_LastFragData[0] * 0.5; }\n",
    ] {
        msl(vs, fs);
    }
}

/// GL_EXT_shader_framebuffer_fetch: gl_LastFragData[0] is the colour attachment's value where the
/// fragment is, which Metal hands a fragment function as [[color(0)]]. Only a program that reads it
/// takes it -- a pipeline whose function reads the attachment needs a GPU with programmable
/// blending -- and a helper that reads it is handed it like gl_FragColor.
#[test]
fn the_last_fragment_data_is_the_attachments_colour() {
    let fs = b"#extension GL_EXT_shader_framebuffer_fetch : require\nprecision mediump float;\n\
               uniform vec4 k;\nvec4 under() { return gl_LastFragData[0]; }\n\
               void main() { gl_FragColor = gl_LastFragData[0] * 0.5 + under() * k; }\n";
    let out = msl(VS, fs);
    for want in [
        "    float4 _lastFragData [[color(0)]]",
        "_fragColor = ((_lastFragData * 0.5) + (fsf_under(_lastFragData) * _u.k));",
        "float4 fsf_under(float4 _lastFragData) {\n    return _lastFragData;\n}",
        "bool _frontFacing, constant Ios32Uniforms& _u, float4 _lastFragData) {",
        "ios32_fs_main(_in, _fragColor, _pointCoord, _frontFacing, _u, _lastFragData);",
    ] {
        assert!(out.contains(want), "no {want} in:\n{out}");
    }
    // A program that reads nothing of it is as it was: no attachment read, no parameter.
    assert!(!msl(VS, FS).contains("_lastFragData"));
    for (fs, why) in [
        (
            &b"precision mediump float;\nvoid main() { gl_FragColor = gl_LastFragData[1]; }\n"[..],
            "only gl_LastFragData[0] has a colour attachment behind it",
        ),
        (
            b"precision mediump float;\nvoid main() { vec4 a = vec4(0.0); a = gl_LastFragData; gl_FragColor = a; }\n",
            "gl_LastFragData is read an element at a time, as gl_LastFragData[0]",
        ),
    ] {
        assert_eq!(refusal(VS, fs), why);
    }
    let vs = b"attribute vec4 a_pos;\nvoid main() { gl_Position = a_pos + gl_LastFragData[0]; }\n";
    assert_eq!(refusal(vs, FS), "gl_LastFragData is not available to a vertex shader");
}

/// GL_EXT_draw_instanced: gl_InstanceIDEXT is which instance the vertex is in, which Metal hands a
/// vertex function as [[instance_id]]. Only a program that reads it takes it, a helper that reads
/// it is handed it, and the macro the extension names is there for the shader that asks first.
#[test]
fn the_instance_is_the_vertex_functions_argument() {
    let vs = b"#extension GL_EXT_draw_instanced : enable\nattribute vec4 a_pos;\n\
               #ifdef GL_EXT_draw_instanced\n#define WHICH gl_InstanceIDEXT\n#else\n#define WHICH 0\n#endif\n\
               float along() { return float(gl_InstanceIDEXT); }\n\
               void main() { gl_Position = a_pos + vec4(float(WHICH), along(), 0.0, 0.0); }\n";
    let out = msl(vs, FS);
    for want in [
        ",\n    uint _instance [[instance_id]]",
        "float vsf_along(int _instanceID) {\n    return float(_instanceID);\n}",
        "float4(float(_instanceID), vsf_along(_instanceID), 0.0, 0.0)",
        "constant Ios32Uniforms& _u, int _instanceID) {",
        "ios32_vs_main(_in, _out, _u, int(_instance));",
    ] {
        assert!(out.contains(want), "no {want} in:\n{out}");
    }
    // A program that does not read it is as it was, and a fragment has no instance.
    assert!(!msl(VS, FS).contains("_instance"));
    let fs = b"precision mediump float;\nvoid main() { gl_FragColor = vec4(float(gl_InstanceIDEXT)); }\n";
    assert_eq!(refusal(VS, fs), "gl_InstanceIDEXT is not available to a fragment shader");
}

/// A matrix attribute is a location for each column, which Metal takes a member each: no matrix is
/// "valid for attribute 'attribute'". The arrays come in as they are, a location at a time, and the
/// attributes the shader reads are made of them. A program with no matrix is as it was.
#[test]
fn a_matrix_attribute_is_a_location_for_each_column() {
    let vs = b"attribute vec2 p;\nattribute mat3 m;\nattribute float w;\n\
               void main() { gl_Position = vec4(m * vec3(p, w), 1.0); }\n";
    let program = run(vs, FS);
    let at: Vec<_> =
        program.reflection.attributes.iter().map(|a| (a.name.as_slice(), a.index, a.components, a.locations)).collect();
    assert_eq!(at, [(b"p".as_slice(), 0, 2, 1), (b"m", 1, 9, 3), (b"w", 4, 1, 1)]);
    let out = msl(vs, FS);
    for want in [
        "struct Ios32VertexIn {\n    float2 p;\n    float3x3 m;\n    float w;\n};\n",
        "struct Ios32VertexArrays {\n    float2 a0 [[attribute(0)]];\n    float3 a1 [[attribute(1)]];\n    \
         float3 a2 [[attribute(2)]];\n    float3 a3 [[attribute(3)]];\n    float a4 [[attribute(4)]];\n};\n",
        "ios32_vs(\n    Ios32VertexArrays _arrays [[stage_in]],\n",
        "    _in.p = float2(_arrays.a0);\n    _in.m = float3x3(_arrays.a1, _arrays.a2, _arrays.a3);\n    \
         _in.w = float(_arrays.a4);\n",
    ] {
        assert!(out.contains(want), "no {want} in:\n{out}");
    }
    assert!(msl(VS, FS).contains("Ios32VertexIn _in [[stage_in]]") && !msl(VS, FS).contains("_arrays"));

    // Two names at a location are one member, as wide as the wider, and each takes its part.
    let vs = b"attribute vec4 a;\nattribute vec2 b;\nuniform bool u;\n\
               void main() { gl_Position = u ? a : vec4(b, 0.0, 1.0); }\n";
    let bound = BTreeMap::from([(b"a".to_vec(), 7), (b"b".to_vec(), 7)]);
    let out = translate(vs, FS, &bound).msl.map(|m| String::from_utf8_lossy(&m).into_owned()).expect("translated");
    for want in ["    float4 a7 [[attribute(7)]];\n", "_in.a = float4(_arrays.a7);", "_in.b = float2(_arrays.a7.xy);"] {
        assert!(out.contains(want), "no {want} in:\n{out}");
    }
    assert_eq!(out.matches("[[attribute(").count(), 1);
}

/// Attributes of every width, some bound and some read, against the rule: what is read has
/// locations of its own among the sixteen, what is bound is where it was bound, and the program is
/// refused only where there is no such way of placing what is read.
#[test]
fn attributes_are_refused_only_when_they_cannot_fit() {
    /// Whether attributes, `wanted` of them one, two, three and four wide, fit what `taken` leaves
    /// from `at` on, every way of filling it tried in turn.
    fn fits(at: u32, taken: u32, wanted: [u32; 4]) -> bool {
        if wanted == [0; 4] {
            return true;
        }
        at < 16
            && (fits(at + 1, taken, wanted)
                || (1..=4).any(|width| {
                    let mut left = wanted;
                    let run = ((1 << width) - 1) << at;
                    at + width <= 16 && taken & run == 0 && left[width as usize - 1] > 0 && {
                        left[width as usize - 1] -= 1;
                        fits(at + width, taken, left)
                    }
                }))
    }
    let mut seed = 1u32;
    let mut random = |below: u32| {
        seed = seed.wrapping_mul(1664525).wrapping_add(1013904223);
        (seed >> 16) % below
    };
    let (mut linked, mut refused, mut squeezed) = (0, 0, 0);
    for _ in 0..3000 {
        let mut bound = BTreeMap::new();
        let (mut declared, mut sum) = (Vec::new(), String::from("0.0"));
        let mut vs = String::new();
        for i in 0..1 + random(8) {
            let width = 1 + random(4);
            let read = random(5) > 0;
            let (ty, column) =
                [("float", ""), ("mat2", "[0].x"), ("mat3", "[0].x"), ("mat4", "[0].x")][width as usize - 1];
            vs += &format!("attribute {ty} a{i};\n");
            if read {
                sum += &format!(" + a{i}{column}");
            }
            if random(3) == 0 {
                bound.insert(format!("a{i}").into_bytes(), random(16) as i32);
            }
            declared.push((width, read));
        }
        vs += &format!("void main() {{ gl_Position = vec4({sum}); }}\n");
        let run = |at: i32, width: u32| if at + width as i32 <= 16 { Some(((1u32 << width) - 1) << at) } else { None };
        let (mut taken, mut wanted, mut bound_past) = (0u32, [0u32; 4], false);
        for (i, &(width, _)) in declared.iter().enumerate().filter(|(_, d)| d.1) {
            match bound.get(format!("a{i}").as_bytes()) {
                Some(&at) => match run(at, width) {
                    Some(run) => taken |= run,
                    None => bound_past = true,
                },
                None => wanted[width as usize - 1] += 1,
            }
        }
        let p = translate(vs.as_bytes(), FS, &bound);
        assert_eq!(p.msl.is_ok(), !bound_past && fits(0, taken, wanted), "{vs}{bound:?}");
        if p.msl.is_err() {
            refused += 1;
            continue;
        }
        linked += 1;
        let mut used = taken;
        for (a, &(width, read)) in p.reflection.attributes.iter().zip(&declared) {
            assert_eq!((a.locations, a.active), (width as i32, read), "{vs}{bound:?}");
            match bound.get(&a.name) {
                Some(&at) if read => assert_eq!(a.index, at, "{vs}{bound:?}"),
                None if read => {
                    let run = run(a.index, width).expect("a location");
                    assert_eq!(used & run, 0, "{vs}{bound:?} {:?}", p.reflection.attributes);
                    used |= run;
                }
                _ => squeezed += u32::from(a.index < 0),
            }
        }
    }
    assert!(linked > 500 && refused > 500 && squeezed > 100, "{linked} linked, {refused} refused, {squeezed} left out");
}

/// GL_OES_standard_derivatives: dFdx and fwidth are Metal's own, and dFdy is turned over on the
/// drawable, whose rows Metal counts from the top where GL counts a window's from the bottom; into
/// a texture the viewport is mirrored and the two agree. The program takes which target it is at
/// fragment buffer one, as one that reads gl_PointCoord does, and says so in its reflection.
#[test]
fn dfdy_takes_its_sign_from_the_target() {
    let vs = b"attribute vec4 p;\nattribute vec2 t;\nvarying vec2 v;\nvoid main() { v = t; gl_Position = p; }\n";
    let fs = b"#extension GL_OES_standard_derivatives : enable\nprecision mediump float;\nvarying vec2 v;\n\
               float slope(float x) { return dFdy(x); }\n\
               void main() { gl_FragColor = vec4(dFdx(v), dFdy(v.y) + slope(v.x), fwidth(v.x)); }\n";
    let p = run(vs, fs);
    let out = String::from_utf8_lossy(p.msl.as_ref().expect("translated")).into_owned();
    for want in [
        "dfdx(_in.v)",
        "(_dfdySign * dfdy(_in.v.y))",
        "float fsf_slope(float x, float _dfdySign) {\n    return (_dfdySign * dfdy(x));\n}",
        "fsf_slope(_in.v.x, _dfdySign)",
        "fwidth(_in.v.x)",
        "    constant float& _pointCoordFlip [[buffer(1)]],\n",
        "    const float _dfdySign = _pointCoordFlip != 0.0 ? 1.0 : -1.0;\n",
        "ios32_fs_main(_in, _fragColor, _pointCoord, _frontFacing, _u, _dfdySign);",
    ] {
        assert!(out.contains(want), "no {want} in:\n{out}");
    }
    // The point coordinate is not turned over for a program that only takes the sign.
    assert!(!out.contains("_pointCoord.y = 1.0 - _pointCoord.y"), "{out}");
    assert!(p.reflection.uses_point_coord, "the backend binds the target's orientation");
    // And one that takes neither is as it was.
    let plain = run(
        vs,
        b"precision mediump float;\nvarying vec2 v;\nvoid main() { gl_FragColor = vec4(dFdx(v), 0.0, 1.0); }\n",
    );
    assert!(!plain.reflection.uses_point_coord);
    assert!(!String::from_utf8_lossy(plain.msl.as_ref().expect("translated")).contains("_pointCoordFlip"));
}

/// The fixed function's own qualifier, for GL_FLAT: the varying is one a primitive in the struct
/// that crosses, whether or not that is the one the shaders see, and the backend is told. `flat`,
/// which GLSL ES 1.00 keeps for later, is no more a qualifier than it was.
#[test]
fn a_flat_varying_is_one_a_primitive() {
    for (and, crosses) in [("", "struct Ios32Varying {"), ("varying mat2 m;\n", "struct Ios32VaryingIO {")] {
        let vs =
            format!("attribute vec4 a;\nios32_flat varying vec4 v;\n{and}void main() {{ v = a; gl_Position = a; }}\n");
        let fs = format!("ios32_flat varying vec4 v;\n{and}void main() {{ gl_FragColor = v; }}\n");
        let p = run(vs.as_bytes(), fs.as_bytes());
        let msl = String::from_utf8_lossy(p.msl.as_ref().expect("translated")).into_owned();
        let shape = msl.split(crosses).nth(1).and_then(|rest| rest.split('}').next()).expect("the struct");
        assert!(shape.contains("    float4 v [[flat]];\n"), "{shape}");
        assert!(p.reflection.uses_flat);
        let smooth = run(vs.replace("ios32_flat ", "").as_bytes(), fs.replace("ios32_flat ", "").as_bytes());
        assert!(!smooth.reflection.uses_flat);
        assert_eq!(String::from_utf8_lossy(smooth.msl.as_ref().expect("translated")), msl.replace(" [[flat]]", ""));
    }
    for refused in ["ios32_flat attribute vec4 a;\n", "flat varying vec4 v;\n"] {
        let vs = format!("{refused}void main() {{ gl_Position = vec4(0.0); }}\n");
        assert!(run(vs.as_bytes(), b"void main() { gl_FragColor = vec4(1.0); }\n").msl.is_err(), "{refused}");
    }
}

/// The uniforms a program is listed with: name, whether an array, elements listed.
fn listed(fs: &[u8]) -> Vec<(String, bool, i32)> {
    let p = run(VS, fs);
    assert_eq!(p.msl.as_ref().err().map(|e| String::from_utf8_lossy(e)), None);
    let active = p.reflection.uniforms.iter().filter(|u| u.listed > 0);
    active.map(|u| (String::from_utf8_lossy(&u.name).into_owned(), u.array, u.listed)).collect()
}

/// What an iPhone 5 answered glGetActiveUniform with, whatever the order: devprobe's
/// fw.gles.uniform cases.
#[test]
fn a_struct_uniform_is_listed_as_the_device_listed_it() {
    let of = |names: &[(&str, bool, i32)]| -> Vec<(String, bool, i32)> {
        names.iter().map(|&(name, array, elements)| (name.to_owned(), array, elements)).collect()
    };
    let light = "struct L { vec3 dir; vec4 amb; };\n";
    for (fs, want) in [
        // Every member of the elements up to the last a constant index reads.
        (
            "uniform L l[3];\nvoid main() { gl_FragColor = l[1].amb; }",
            &[("l[0].dir", false, 1), ("l[0].amb", false, 1), ("l[1].dir", false, 1), ("l[1].amb", false, 1)][..],
        ),
        ("uniform L l;\nvoid main() { gl_FragColor = l.amb; }", &[("l.dir", false, 1), ("l.amb", false, 1)]),
        // An index that is no constant reads them all, and so does the struct read whole.
        (
            "uniform L l[2];\nvoid main() { int i = 0; gl_FragColor = l[i].amb; }",
            &[("l[0].dir", false, 1), ("l[0].amb", false, 1), ("l[1].dir", false, 1), ("l[1].amb", false, 1)],
        ),
        // A member's own array is listed whole, whatever is read of it, and by its one name.
        (
            "struct M { vec4 a[3]; float f; };\nuniform M m;\nvoid main() { gl_FragColor = m.a[0]; }",
            &[("m.a", true, 3), ("m.f", false, 1)],
        ),
        // Of the arrays inside an array only the outermost is cut.
        (
            "struct N { L in_[2]; float z; };\nuniform N n[2];\nvoid main() { gl_FragColor = n[0].in_[0].amb; }",
            &[
                ("n[0].in_[0].dir", false, 1),
                ("n[0].in_[0].amb", false, 1),
                ("n[0].in_[1].dir", false, 1),
                ("n[0].in_[1].amb", false, 1),
                ("n[0].z", false, 1),
            ],
        ),
        // A plain array up to the last element read, and one of a single element is an array.
        (
            "const int K = 1;\nuniform vec4 u[4];\nuniform vec4 o[1];\nvoid main() { gl_FragColor = u[K + 1] + o[0]; }",
            &[("u", true, 3), ("o", true, 1)],
        ),
        // What a function nothing calls reads is not read, nor what a parameter or a local hides.
        (
            "uniform vec4 a;\nuniform vec4 b;\nuniform vec4 c;\nvec4 never() { return c; }\n\
             vec4 f(vec4 b) { return b; }\nvoid main() { vec4 c = f(a); gl_FragColor = c; }",
            &[("a", false, 1)],
        ),
        // What is read for nothing is.
        (
            "uniform vec4 a;\nuniform vec4 b;\nvoid main() { vec4 x = b; gl_FragColor = a; }",
            &[("a", false, 1), ("b", false, 1)],
        ),
    ] {
        assert_eq!(listed(format!("precision mediump float;\n{light}{fs}").as_bytes()), of(want), "{fs}");
    }
}

/// A member's name may be spelt like a vector's components, `s`, `t` or `st`. `x.t` was written
/// `x.y` whatever x was, and a shader with such a struct did not compile.
#[test]
fn a_member_spelt_like_components_is_the_member() {
    let text = msl(
        VS,
        b"struct T { vec2 t; float s; };\nstruct N { T st[2]; };\nT make() { T r; r.t = vec2(1.0).ts; return r; }\n\
          void main() { N n; n.st[1] = make(); gl_FragColor = vec4(n.st[1].t.t, make().s, (n.st[0] = make()).t); }",
    );
    for want in [
        "r.t = float2(1.0).yx;",
        "n.st[1] = fsf_make();",
        "ios32_vec4(n.st[1].t.y, fsf_make().s, (n.st[0] = fsf_make()).t)",
    ] {
        assert!(text.contains(want), "no {want:?} in\n{text}");
    }
}
