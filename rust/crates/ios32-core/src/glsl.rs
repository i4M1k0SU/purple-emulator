//! The C ABI of the GLSL translator: `core/include/ios32/rust/glsl.h`.

use std::collections::BTreeMap;
use std::ptr;
use std::slice;

use ios32_glsl::{Program, Texture, Uniform, UniformKind};

/// Bytes the program owns: a text, a name. Never NUL-terminated; null with a length of zero when
/// empty.
#[repr(C)]
pub struct Ios32GlslBytes {
    pub data: *const u8,
    pub len: usize,
}

/// One glBindAttribLocation: a name and the location it was bound to.
#[repr(C)]
pub struct Ios32GlslBound {
    pub name: *const u8,
    pub name_len: usize,
    pub location: i32,
}

#[repr(C)]
pub struct Ios32GlslAttribute {
    pub name: Ios32GlslBytes,
    pub index: i32,
    pub components: i32,
    pub locations: i32,
    pub active: bool,
}

#[repr(C)]
pub struct Ios32GlslUniform {
    pub name: Ios32GlslBytes,
    pub offset: u32,
    pub size: u32,
    pub components: i32,
    pub array_len: i32,
    pub listed: i32,
    pub is_array: bool,
    pub is_matrix: bool,
    pub is_int: bool,
    pub is_bool: bool,
    pub is_sampler: bool,
    pub is_cube: bool,
    pub is_shadow: bool,
    pub sampler_index: i32,
    pub sampler_elements: u32,
    pub in_vertex: bool,
    pub in_fragment: bool,
}

/// A translation as C reads it. Every pointer in it is the program's, good until
/// `ios32_glsl_program_free`.
#[repr(C)]
pub struct Ios32GlslProgram {
    pub ok: bool,
    pub error: Ios32GlslBytes,
    pub msl: Ios32GlslBytes,
    pub attributes: *const Ios32GlslAttribute,
    pub attribute_count: usize,
    pub uniforms: *const Ios32GlslUniform,
    pub uniform_count: usize,
    pub uniform_size: u32,
    pub sampler_count: i32,
    pub uses_discard: bool,
    pub uses_point_coord: bool,
    pub uses_flat: bool,
    pub unwritten_varyings: *const Ios32GlslBytes,
    pub unwritten_varying_count: usize,
}

/// What `ios32_glsl_translate` hands out: the view C reads, first, and behind it everything the
/// view points into.
#[repr(C)]
struct Owned {
    view: Ios32GlslProgram,
    program: Program,
    attributes: Vec<Ios32GlslAttribute>,
    uniforms: Vec<Ios32GlslUniform>,
    unwritten_varyings: Vec<Ios32GlslBytes>,
}

fn bytes_of(v: &[u8]) -> Ios32GlslBytes {
    if v.is_empty() {
        Ios32GlslBytes { data: ptr::null(), len: 0 }
    } else {
        Ios32GlslBytes { data: v.as_ptr(), len: v.len() }
    }
}

fn array_of<T>(v: &[T]) -> *const T {
    if v.is_empty() { ptr::null() } else { v.as_ptr() }
}

/// The bytes a caller named, or none for a null pointer or a length of zero.
///
/// # Safety
///
/// `data` is null, or names `len` bytes that can be read and that nothing writes for `'a`.
unsafe fn input<'a>(data: *const u8, len: usize) -> &'a [u8] {
    if data.is_null() || len == 0 {
        return &[];
    }
    // SAFETY: `data` is not null, so by this function's contract it names `len` readable bytes that
    // stay as they are for `'a`.
    unsafe { slice::from_raw_parts(data, len) }
}

/// A uniform as C reads one: every field there is, whichever kind it is. The fields its kind has
/// no use for are what the C++ translator left them at.
fn uniform_of(u: &Uniform) -> Ios32GlslUniform {
    let either = Ios32GlslUniform {
        name: bytes_of(&u.name),
        offset: 0,
        size: 0,
        components: 1,
        array_len: u.array_len,
        listed: u.listed,
        is_array: u.array,
        is_matrix: false,
        is_int: false,
        is_bool: false,
        is_sampler: false,
        is_cube: false,
        is_shadow: false,
        sampler_index: -1,
        sampler_elements: 0,
        in_vertex: u.read_by.vertex,
        in_fragment: u.read_by.fragment,
    };
    match u.kind {
        UniformKind::Value { offset, size, components, matrix, integer, boolean } => Ios32GlslUniform {
            offset,
            size,
            components,
            is_matrix: matrix,
            is_int: integer,
            is_bool: boolean,
            ..either
        },
        UniformKind::Sampler { texture, slot, elements } => Ios32GlslUniform {
            is_sampler: true,
            is_cube: texture == Texture::Cube,
            is_shadow: texture == Texture::Shadow,
            sampler_index: slot,
            sampler_elements: elements,
            ..either
        },
    }
}

fn owned(program: Program) -> Box<Owned> {
    // The vectors of `program` are not touched again once it is in the box, and a Vec's buffer
    // does not move when the Vec does, so what is pointed at here stays where it is until the box
    // is dropped.
    let reflection = &program.reflection;
    let attributes: Vec<Ios32GlslAttribute> = reflection
        .attributes
        .iter()
        .map(|a| Ios32GlslAttribute {
            name: bytes_of(&a.name),
            index: a.index,
            components: a.components,
            locations: a.locations,
            active: a.active,
        })
        .collect();
    let uniforms: Vec<Ios32GlslUniform> = reflection.uniforms.iter().map(uniform_of).collect();
    let unwritten_varyings: Vec<Ios32GlslBytes> = reflection.unwritten_varyings.iter().map(|v| bytes_of(v)).collect();
    // One of the two texts and never both: the translation, or why there is none.
    let (msl, error) = match &program.msl {
        Ok(msl) => (msl.as_slice(), &[][..]),
        Err(error) => (&[][..], error.as_slice()),
    };
    let view = Ios32GlslProgram {
        ok: program.msl.is_ok(),
        error: bytes_of(error),
        msl: bytes_of(msl),
        attributes: array_of(&attributes),
        attribute_count: attributes.len(),
        uniforms: array_of(&uniforms),
        uniform_count: uniforms.len(),
        uniform_size: reflection.uniform_size,
        sampler_count: reflection.sampler_count,
        uses_discard: reflection.uses_discard,
        uses_point_coord: reflection.uses_point_coord,
        uses_flat: reflection.uses_flat,
        unwritten_varyings: array_of(&unwritten_varyings),
        unwritten_varying_count: unwritten_varyings.len(),
    };
    Box::new(Owned { view, program, attributes, uniforms, unwritten_varyings })
}

/// Translates a vertex and a fragment shader as one program. Never null: a pair that is refused is
/// a program whose `ok` is false and whose `error` says why. The caller frees it with
/// `ios32_glsl_program_free`.
///
/// # Safety
///
/// `vertex_src` and `fragment_src` are each null or name as many readable bytes as the length
/// beside them; `bound` is null or names `bound_count` entries, each of whose `name` is null or
/// names `name_len` readable bytes. Nothing writes any of them while the call runs.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_glsl_translate(
    vertex_src: *const u8,
    vertex_len: usize,
    fragment_src: *const u8,
    fragment_len: usize,
    bound: *const Ios32GlslBound,
    bound_count: usize,
) -> *const Ios32GlslProgram {
    // SAFETY: by the contract above each of the two is null or names its length of readable bytes,
    // unchanged during the call.
    let (vertex, fragment) = unsafe { (input(vertex_src, vertex_len), input(fragment_src, fragment_len)) };
    let bound: &[Ios32GlslBound] = if bound.is_null() || bound_count == 0 {
        &[]
    } else {
        // SAFETY: `bound` is not null, so by the contract above it names `bound_count` entries that
        // nothing writes during the call.
        unsafe { slice::from_raw_parts(bound, bound_count) }
    };
    let mut bound_attribs: BTreeMap<Vec<u8>, i32> = BTreeMap::new();
    for b in bound {
        // SAFETY: by the contract above an entry's name is null or names `name_len` readable bytes.
        let name = unsafe { input(b.name, b.name_len) };
        bound_attribs.insert(name.to_vec(), b.location);
    }
    let program = owned(ios32_glsl::translate(vertex, fragment, &bound_attribs));
    Box::into_raw(program).cast::<Ios32GlslProgram>().cast_const()
}

/// Frees a program `ios32_glsl_translate` returned. Null is allowed and does nothing.
///
/// # Safety
///
/// `program` is null or a pointer `ios32_glsl_translate` returned that has not been freed; nothing
/// reads it or anything it points to afterwards.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_glsl_program_free(program: *const Ios32GlslProgram) {
    if program.is_null() {
        return;
    }
    // SAFETY: by the contract above the pointer is one `ios32_glsl_translate` made from
    // `Box::into_raw` of an `Owned`, whose first field in `repr(C)` order is the view it points to,
    // and it is freed once.
    drop(unsafe { Box::from_raw(program.cast_mut().cast::<Owned>()) });
}

#[cfg(test)]
mod tests {
    use super::*;

    /// # Safety
    ///
    /// `b` came out of a live program.
    unsafe fn text(b: &Ios32GlslBytes) -> &[u8] {
        // SAFETY: the caller's.
        unsafe { input(b.data, b.len) }
    }

    #[test]
    fn a_program_crosses_the_abi_as_the_crate_made_it() {
        let vs = b"attribute vec4 a_pos;\nattribute vec2 a_uv;\nvarying vec2 v_uv;\nuniform mat4 u_mvp;\n\
                   void main() { v_uv = a_uv; gl_Position = u_mvp * a_pos; }\n";
        let fs = b"precision mediump float;\nuniform sampler2D u_tex;\nvarying vec2 v_uv;\nvarying vec2 v_lost;\n\
                   void main() { if (v_uv.x < 0.0) discard; gl_FragColor = texture2D(u_tex, v_uv + v_lost); }\n";
        let name = b"a_uv";
        let bound = [Ios32GlslBound { name: name.as_ptr(), name_len: name.len(), location: 5 }];
        let direct = ios32_glsl::translate(vs, fs, &BTreeMap::from([(name.to_vec(), 5)]));
        // SAFETY: every pointer names a live array with its own length beside it.
        let through = unsafe { ios32_glsl_translate(vs.as_ptr(), vs.len(), fs.as_ptr(), fs.len(), bound.as_ptr(), 1) };
        assert!(!through.is_null());
        // SAFETY: the pointer was just returned and is freed at the end of the test; the arrays and
        // texts inside it are the program's own, with their lengths beside them.
        unsafe {
            let p = &*through;
            let translated = direct.msl.as_deref().expect("the pair translates");
            assert!(p.ok);
            assert_eq!(text(&p.msl), translated);
            assert_eq!(text(&p.error), b"");
            let direct = &direct.reflection;
            let attributes = slice::from_raw_parts(p.attributes, p.attribute_count);
            assert_eq!(attributes.len(), 2);
            for (a, d) in attributes.iter().zip(&direct.attributes) {
                assert_eq!(
                    (text(&a.name), a.index, a.components, a.active),
                    (&d.name[..], d.index, d.components, d.active)
                );
            }
            assert_eq!(attributes[1].index, 5);
            let uniforms = slice::from_raw_parts(p.uniforms, p.uniform_count);
            assert_eq!(uniforms.len(), direct.uniforms.len());
            for (u, d) in uniforms.iter().zip(&direct.uniforms) {
                assert_eq!(text(&u.name), d.name);
                assert_eq!(
                    (u.is_array, u.array_len, u.listed, u.in_vertex, u.in_fragment),
                    (d.array, d.array_len, d.listed, d.read_by.vertex, d.read_by.fragment)
                );
                // Each kind in the fields C has for it, and the other kind's fields at rest.
                match d.kind {
                    UniformKind::Value { offset, size, components, matrix, integer, boolean } => {
                        assert_eq!((u.offset, u.size, u.components), (offset, size, components));
                        assert_eq!((u.is_matrix, u.is_int, u.is_bool), (matrix, integer, boolean));
                        assert_eq!((u.is_sampler, u.is_cube, u.is_shadow), (false, false, false));
                        assert_eq!((u.sampler_index, u.sampler_elements), (-1, 0));
                    }
                    UniformKind::Sampler { texture, slot, elements } => {
                        assert_eq!((u.offset, u.size, u.components), (0, 0, 1));
                        assert_eq!((u.is_matrix, u.is_int, u.is_bool), (false, false, false));
                        assert_eq!((u.is_sampler, u.is_cube, u.is_shadow), (true, false, false));
                        assert_eq!((texture, u.sampler_index, u.sampler_elements), (Texture::Flat, slot, elements));
                    }
                }
            }
            assert_eq!(uniforms.iter().filter(|u| u.is_sampler).count(), 1);
            assert_eq!((p.uniform_size, p.sampler_count, p.uses_discard, p.uses_point_coord), (64, 1, true, false));
            let unwritten = slice::from_raw_parts(p.unwritten_varyings, p.unwritten_varying_count);
            assert_eq!(unwritten.len(), 1);
            assert_eq!(text(&unwritten[0]), b"v_lost");
            ios32_glsl_program_free(through);
        }
    }

    #[test]
    fn a_refusal_and_null_inputs_are_a_program_that_says_so() {
        // SAFETY: null pointers are allowed for all three, and null is allowed to the free.
        unsafe {
            let p = ios32_glsl_translate(ptr::null(), 0, ptr::null(), 0, ptr::null(), 0);
            assert!(!p.is_null());
            assert!(!(*p).ok);
            assert_eq!(text(&(*p).error), b"the vertex shader has no main()");
            assert!((*p).msl.data.is_null() && (*p).attributes.is_null() && (*p).uniforms.is_null());
            ios32_glsl_program_free(p);
            ios32_glsl_program_free(ptr::null());
        }
    }
}
