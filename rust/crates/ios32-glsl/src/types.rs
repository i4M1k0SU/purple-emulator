//! Types and names: what GLSL's are in MSL.

use crate::Texture;
use crate::ast::StructDef;
use crate::stage::Stage;
use crate::text::{Piece, R, cat, fail};

/// A type a shader names: one the language has, or one of the stage's own structs.
#[derive(Clone, PartialEq, Eq, Debug)]
pub(crate) enum Type {
    Void,
    Float,
    Int,
    Bool,
    Vec(Size),
    IVec(Size),
    BVec(Size),
    Mat(Size),
    Sampler(Sampler),
    /// One of the structs the stage declared, by its name: a parser makes one only of a struct it
    /// has read, so the name is always the stage's.
    Struct(Vec<u8>),
}

/// How many components a vector has, or columns a matrix.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub(crate) enum Size {
    Two,
    Three,
    Four,
}

impl Size {
    pub(crate) fn count(self) -> u32 {
        match self {
            Size::Two => 2,
            Size::Three => 3,
            Size::Four => 4,
        }
    }
}

/// A sampler, by the type GLSL declares it with.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub(crate) enum Sampler {
    TwoD,
    Cube,
    /// GL_EXT_shadow_samplers: a depth texture, read only through a comparison; see ios32_shadow in
    /// the prelude.
    Shadow,
    /// GL_OES_EGL_image_external's sampler, which is a 2D texture to every shader that samples it:
    /// one engine's video and camera paths declare one in shaders a game compiles whether or not it
    /// plays a film, and every such program failed to link on the type name.
    External,
}

impl Sampler {
    /// What it samples.
    pub(crate) fn texture(self) -> Texture {
        match self {
            Sampler::TwoD | Sampler::External => Texture::Flat,
            Sampler::Cube => Texture::Cube,
            Sampler::Shadow => Texture::Shadow,
        }
    }

    fn msl(self) -> &'static str {
        match self {
            Sampler::TwoD | Sampler::External => "texture2d<float>",
            Sampler::Cube => "texturecube<float>",
            Sampler::Shadow => "depth2d<float>",
        }
    }
}

/// How a value of a type is laid out in a Metal struct, and what GL is told of it.
#[derive(Clone, Copy)]
pub(crate) struct TypeInfo {
    pub(crate) msl: &'static str,
    /// Scalars per element; 9 and 16 for mat3 and mat4.
    pub(crate) components: i32,
    /// Bytes in a Metal struct.
    pub(crate) size: u32,
    pub(crate) align: u32,
    pub(crate) matrix: bool,
    pub(crate) integer: bool,
}

const fn row(msl: &'static str, components: i32, size: u32, align: u32, matrix: bool, integer: bool) -> TypeInfo {
    TypeInfo { msl, components, size, align, matrix, integer }
}

impl Type {
    /// The type a word names, of the ones the language has.
    pub(crate) fn builtin(word: &[u8]) -> Option<Type> {
        use Size::{Four, Three, Two};
        Some(match word {
            b"void" => Type::Void,
            b"float" => Type::Float,
            b"int" => Type::Int,
            b"bool" => Type::Bool,
            b"vec2" => Type::Vec(Two),
            b"vec3" => Type::Vec(Three),
            b"vec4" => Type::Vec(Four),
            b"ivec2" => Type::IVec(Two),
            b"ivec3" => Type::IVec(Three),
            b"ivec4" => Type::IVec(Four),
            b"bvec2" => Type::BVec(Two),
            b"bvec3" => Type::BVec(Three),
            b"bvec4" => Type::BVec(Four),
            b"mat2" => Type::Mat(Two),
            b"mat3" => Type::Mat(Three),
            b"mat4" => Type::Mat(Four),
            b"sampler2D" => Type::Sampler(Sampler::TwoD),
            b"samplerCube" => Type::Sampler(Sampler::Cube),
            b"sampler2DShadow" => Type::Sampler(Sampler::Shadow),
            b"samplerExternalOES" => Type::Sampler(Sampler::External),
            _ => return None,
        })
    }

    /// What GLSL calls it: the word `builtin` reads, or the struct's name.
    pub(crate) fn glsl(&self) -> &[u8] {
        use Size::{Four, Three, Two};
        match self {
            Type::Void => b"void",
            Type::Float => b"float",
            Type::Int => b"int",
            Type::Bool => b"bool",
            Type::Vec(Two) => b"vec2",
            Type::Vec(Three) => b"vec3",
            Type::Vec(Four) => b"vec4",
            Type::IVec(Two) => b"ivec2",
            Type::IVec(Three) => b"ivec3",
            Type::IVec(Four) => b"ivec4",
            Type::BVec(Two) => b"bvec2",
            Type::BVec(Three) => b"bvec3",
            Type::BVec(Four) => b"bvec4",
            Type::Mat(Two) => b"mat2",
            Type::Mat(Three) => b"mat3",
            Type::Mat(Four) => b"mat4",
            Type::Sampler(Sampler::TwoD) => b"sampler2D",
            Type::Sampler(Sampler::Cube) => b"samplerCube",
            Type::Sampler(Sampler::Shadow) => b"sampler2DShadow",
            Type::Sampler(Sampler::External) => b"samplerExternalOES",
            Type::Struct(name) => name,
        }
    }

    /// How a value of it is laid out in a Metal struct: the C++'s table, row for row, with no row
    /// for a sampler or a struct. A `void` has one, as it had there.
    pub(crate) fn info(&self) -> Option<TypeInfo> {
        use Size::{Four, Three, Two};
        Some(match self {
            Type::Float => row("float", 1, 4, 4, false, false),
            Type::Int => row("int", 1, 4, 4, false, true),
            Type::Bool => row("int", 1, 4, 4, false, true),
            Type::Vec(Two) => row("float2", 2, 8, 8, false, false),
            Type::Vec(Three) => row("float3", 3, 16, 16, false, false),
            Type::Vec(Four) => row("float4", 4, 16, 16, false, false),
            Type::IVec(Two) => row("int2", 2, 8, 8, false, true),
            Type::IVec(Three) => row("int3", 3, 16, 16, false, true),
            Type::IVec(Four) => row("int4", 4, 16, 16, false, true),
            Type::BVec(Two) => row("bool2", 2, 2, 1, false, true),
            Type::BVec(Three) => row("bool3", 3, 3, 1, false, true),
            Type::BVec(Four) => row("bool4", 4, 4, 1, false, true),
            Type::Mat(Two) => row("float2x2", 4, 16, 8, true, false),
            Type::Mat(Three) => row("float3x3", 9, 48, 16, true, false),
            Type::Mat(Four) => row("float4x4", 16, 64, 16, true, false),
            Type::Void => row("void", 0, 0, 1, false, false),
            Type::Sampler(_) | Type::Struct(_) => return None,
        })
    }

    /// How a uniform of it is kept, which is as its own type but for a bool vector: glUniform{2,3,4}iv
    /// sets one, so it is kept as the int vector those calls write and read back as bools (see the
    /// Uniform case in `Emitter::name`).
    pub(crate) fn stored_info(&self) -> Option<TypeInfo> {
        match self {
            Type::BVec(size) => Type::IVec(*size).info(),
            Type::Void
            | Type::Float
            | Type::Int
            | Type::Bool
            | Type::Vec(_)
            | Type::IVec(_)
            | Type::Mat(_)
            | Type::Sampler(_)
            | Type::Struct(_) => self.info(),
        }
    }

    /// What it samples, where it is a sampler.
    pub(crate) fn sampler(&self) -> Option<Sampler> {
        if let Type::Sampler(sampler) = self { Some(*sampler) } else { None }
    }

    pub(crate) fn is_sampler(&self) -> bool {
        self.sampler().is_some()
    }

    /// How many columns it has, where it is a matrix.
    pub(crate) fn columns(&self) -> Option<Size> {
        if let Type::Mat(size) = self { Some(*size) } else { None }
    }
}

/// A type in a refusal is the word the shader wrote.
impl Piece for Type {
    fn put(&self, out: &mut Vec<u8>) {
        out.extend_from_slice(self.glsl());
    }
}

pub(crate) fn is_precision(s: &[u8]) -> bool {
    matches!(s, b"lowp" | b"mediump" | b"highp")
}

/// The structs of the stage whose text is being read or written, and which stage that is.
///
/// The C++ this was written from kept these in three thread-local variables set by its entry point
/// for its own duration; here they are a value handed to whoever spells a type.
///
/// Only the current stage's: a fragment shader naming a struct only the vertex shader declared is as
/// undeclared as it would be on a device.
#[derive(Clone, Copy)]
pub(crate) struct Structs<'a> {
    pub(crate) list: &'a [StructDef],
    pub(crate) stage: Stage,
}

impl<'a> Structs<'a> {
    pub(crate) fn find(&self, s: &[u8]) -> Option<&'a StructDef> {
        self.list.iter().find(|d| d.name == s)
    }

    /// The type a word names in this stage: one of the language's, or one of the stage's structs.
    pub(crate) fn type_named(&self, s: &[u8]) -> Option<Type> {
        Type::builtin(s).or_else(|| self.find(s).map(|d| Type::Struct(d.name.clone())))
    }

    pub(crate) fn is_type_name(&self, s: &[u8]) -> bool {
        Type::builtin(s).is_some() || self.find(s).is_some()
    }

    /// What the stage's struct of the name is called in MSL.
    pub(crate) fn struct_spelling(&self, name: &[u8]) -> Vec<u8> {
        cat!(self.stage.struct_prefix(), name)
    }

    pub(crate) fn msl_type(&self, t: &Type) -> R<Vec<u8>> {
        if let Type::Struct(name) = t
            && self.find(name).is_some()
        {
            return Ok(self.struct_spelling(name));
        }
        if let Some(sampler) = t.sampler() {
            return Ok(cat!(sampler.msl()));
        }
        match t.info() {
            Some(ti) => Ok(cat!(ti.msl)),
            None => fail(cat!("no Metal equivalent for type '", t, "'")),
        }
    }

    /// The value GLSL gives a file-scope variable that nothing initialises. It says zero for every
    /// type; MSL says nothing at all, so this is written out.
    ///
    /// A matrix is spelled column by column rather than as `float4x4(0.0)`, which means a *diagonal*
    /// of zeros in both languages and happens to come to the same thing -- happens to, which is not
    /// a reason to write it that way.
    pub(crate) fn zero_of(&self, t: &Type) -> R<Vec<u8>> {
        if let Type::Struct(name) = t
            && self.find(name).is_some()
        {
            return Ok(cat!(self.msl_type(t)?, "{}"));
        }
        let Some(ti) = t.info() else {
            return fail(cat!("no Metal equivalent for type '", t, "'"));
        };
        let Some(cols) = t.columns() else {
            return Ok(cat!(ti.msl, "(0)"));
        };
        let cols = cols.count();
        let mut s = cat!(ti.msl, "(");
        for i in 0..cols {
            s.extend_from_slice(&cat!(if i != 0 { ", " } else { "" }, "float", cols, "(0)"));
        }
        s.push(b')');
        Ok(s)
    }
}

/// The GLSL name a Metal compiler would read as something else.
///
/// GLSL ES 1.00 reserves very little, and a shader compiler happily emits `lowp vec4
/// impl_texture2DLodEXT(sampler2D sampler, ...)` -- a parameter literally named `sampler`, which is
/// a *type* in MSL. The emitted signature then reads `texture2d<float> sampler, sampler
/// sampler_smp`, and Metal's compiler refuses it. The program is the app's own and the shader is
/// fine; only the spelling collides.
///
/// So every identifier that leaves this translator goes through here, and the ones that would mean
/// something in MSL get a prefix. What the *guest* sees is untouched -- glGetUniformLocation,
/// glBindAttribLocation and the varying match are all done against the GLSL name, which is what the
/// program's reflection carries.
///
/// Three families are caught: MSL's own type and address-space names, C++ keywords GLSL does not
/// have, and this translator's own emitted names (`_in`, `_u`, the `ios32_` prelude). The last is
/// the one a set cannot cover, so it is a prefix test rather than a lookup.
pub(crate) fn msl_safe(n: &[u8]) -> Vec<u8> {
    if is_taken(n) || n.starts_with(b"ios32_") || n.starts_with(b"_pad") {
        return cat!("ios32r_", n);
    }
    n.to_vec()
}

fn is_taken(n: &[u8]) -> bool {
    matches!(
        n,
        // MSL types and address spaces
        b"sampler" | b"texture" | b"texture1d" | b"texture2d" | b"texture3d" | b"texturecube"
            | b"texture2d_array" | b"texturecube_array" | b"depth2d" | b"depth2d_array" | b"depthcube"
            | b"device" | b"constant" | b"thread" | b"threadgroup" | b"threadgroup_imageblock" | b"ray_data"
            | b"object_data" | b"half" | b"half2" | b"half3" | b"half4" | b"uchar" | b"ushort" | b"ulong" | b"uint"
            | b"uint2" | b"uint3" | b"uint4" | b"float2" | b"float3" | b"float4" | b"float2x2" | b"float3x3"
            | b"float4x4" | b"int2" | b"int3" | b"int4" | b"bool2" | b"bool3" | b"bool4" | b"size_t" | b"ptrdiff_t"
            | b"array" | b"atomic" | b"atomic_int" | b"atomic_uint" | b"metal" | b"packed_float2"
            | b"packed_float3" | b"packed_float4" | b"vec"
            // MSL's function qualifiers, which are keywords. More than one guest names a vertex
            // attribute `vertex`, and `float4 vertex [[attribute(4)]]` reads to Metal as an
            // attribute applied to a type.
            | b"vertex" | b"fragment" | b"kernel" | b"visible" | b"intersection" | b"mesh" | b"object" | b"patch"
            // C++ keywords GLSL ES 1.00 does not reserve
            | b"class" | b"template" | b"typename" | b"namespace" | b"using" | b"public" | b"private"
            | b"protected" | b"new" | b"delete" | b"this" | b"operator" | b"virtual" | b"friend" | b"explicit"
            | b"mutable" | b"static" | b"extern" | b"inline" | b"volatile" | b"register" | b"typedef" | b"sizeof"
            | b"nullptr" | b"auto" | b"char" | b"short" | b"long" | b"unsigned" | b"signed" | b"double" | b"enum"
            | b"union" | b"try" | b"catch" | b"throw" | b"and" | b"or" | b"not" | b"xor" | b"goto" | b"switch" | b"case"
            | b"default" | b"alignas" | b"alignof" | b"decltype" | b"constexpr" | b"noexcept" | b"static_cast"
            | b"reinterpret_cast" | b"const_cast" | b"dynamic_cast" | b"export" | b"concept" | b"requires"
            // what this translator emits around the shader
            | b"_in" | b"_out" | b"_u" | b"_fragColor" | b"_fragDepth" | b"_pointCoord" | b"_frontFacing" | b"_unused"
            // The built-in functions, which a variable may share a name with in GLSL and not in
            // C++. GLSL starts a variable's scope after its initialiser and C++ before it, so
            // `float distance = distance(a, b);` calls the built-in on a device and calls the
            // variable here. A variable of any of these names is renamed; the calls keep theirs.
            | b"radians" | b"degrees" | b"sin" | b"cos" | b"tan" | b"asin" | b"acos" | b"atan" | b"pow" | b"exp"
            | b"log" | b"exp2" | b"log2" | b"sqrt" | b"inversesqrt" | b"rsqrt" | b"abs" | b"sign" | b"floor"
            | b"ceil" | b"fract" | b"mod" | b"fmod" | b"min" | b"max" | b"clamp" | b"saturate" | b"mix" | b"step"
            | b"smoothstep" | b"length" | b"distance" | b"dot" | b"cross" | b"normalize" | b"faceforward"
            | b"reflect" | b"refract" | b"all" | b"any" | b"select" | b"dfdx" | b"dfdy" | b"fwidth"
            // The sampling vocabulary of namespace metal, which the prelude's `using namespace
            // metal;` puts beside a shader's own file-scope names. A shader that has `const vec3
            // bias = ...;` had its `yuva.rgb + bias` read as "reference to 'bias' is ambiguous"
            // against the struct metal::bias, and the link failed.
            | b"bias" | b"level" | b"gradient2d" | b"gradient3d" | b"gradientcube" | b"min_lod_clamp"
            | b"lod_options" | b"access" | b"address" | b"filter" | b"coord" | b"compare_func"
            | b"mag_filter" | b"min_filter" | b"mip_filter" | b"s_address" | b"t_address" | b"r_address"
            | b"border_color" | b"max_anisotropy" | b"lod_clamp"
    )
}

/// `s`, `t`, `p`, `q` are legal swizzle letters in GLSL and are not accepted by Metal, so they are
/// rewritten. The other two sets are spelled the same.
pub(crate) fn swizzle(m: &[u8]) -> Vec<u8> {
    let all_stpq = !m.is_empty() && m.iter().all(|c| matches!(c, b's' | b't' | b'p' | b'q'));
    if !all_stpq {
        return m.to_vec();
    }
    m.iter()
        .map(|c| match c {
            b's' => b'x',
            b't' => b'y',
            b'p' => b'z',
            _ => b'w',
        })
        .collect()
}

/// GLSL built-ins whose Metal spelling differs, or which need a helper because the semantics
/// differ. Everything absent is passed through, which covers the large majority: Metal took its
/// library from GLSL.
pub(crate) fn renamed_builtin(n: &[u8]) -> Option<&'static str> {
    Some(match n {
        b"inversesqrt" => "rsqrt",
        // A vector by a scalar is the second overload in the prelude, which takes a vector only:
        // written as `(T x, float y)`, it was the same function as the first for a float, and
        // every scalar mod() -- a wrapping coordinate, a scanline's parity -- was an ambiguous call.
        b"mod" => "ios32_mod",
        // Which Metal's library does not have.
        b"radians" => "ios32_radians",
        b"degrees" => "ios32_degrees",
        b"matrixCompMult" => "ios32_matrixCompMult",
        b"lessThan" => "ios32_lessThan",
        b"lessThanEqual" => "ios32_lessThanEqual",
        b"greaterThan" => "ios32_greaterThan",
        b"greaterThanEqual" => "ios32_greaterThanEqual",
        b"equal" => "ios32_equal",
        b"notEqual" => "ios32_notEqual",
        b"not" => "ios32_not",
        b"dFdx" => "dfdx",
        b"dFdy" => "dfdy",
        _ => return None,
    })
}

pub(crate) fn is_texture_builtin(n: &[u8]) -> bool {
    matches!(
        n,
        b"texture2D"
            | b"texture2DProj"
            | b"texture2DLod"
            | b"texture2DProjLod"
            | b"textureCube"
            | b"textureCubeLod"
            | b"texture2DLodEXT"
            | b"texture2DProjLodEXT"
            | b"textureCubeLodEXT"
            | b"texture2DGradEXT"
            | b"texture2DProjGradEXT"
            | b"textureCubeGradEXT"
            | b"shadow2DEXT"
            | b"shadow2DProjEXT"
    )
}
