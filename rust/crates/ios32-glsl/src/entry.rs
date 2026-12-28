//! The entry points, ios32_vs and ios32_fs: what Metal calls, around what the shaders wrote.
//!
//! Everything the shaders share is bound at the same index in both stages, which is what lets one
//! uniform buffer serve both.

use crate::declare::{Arrays, Boundary};
use crate::emit::Found;
use crate::link::Linked;
use crate::reflect::Layout;
use crate::stage::Stage;
use crate::text::{R, cat};
use crate::types::msl_safe;

pub(crate) fn entry_points(
    linked: &Linked,
    layout: &Layout,
    arrays: &Arrays,
    boundary: &Boundary,
    found: &Found,
    out: &mut Vec<u8>,
) -> R<()> {
    let structs = linked.structs(Stage::Vertex);
    let mut sampler_params = Vec::new();
    let mut sampler_args = Vec::new();
    for &(g, slot) in &layout.sampler_slots {
        let name = msl_safe(&g.name);
        sampler_params.extend_from_slice(&cat!(
            ",\n    ",
            structs.msl_type(&g.ty)?,
            " ",
            name,
            " [[texture(",
            slot,
            ")]],\n    sampler ",
            name,
            "_smp [[sampler(",
            slot,
            ")]]"
        ));
        sampler_args.extend_from_slice(&cat!(", ", name, ", ", name, "_smp"));
    }

    let (arrays_name, from_arrays): (&str, &[u8]) = match arrays {
        Arrays::Whole => ("_in", &[]),
        Arrays::Split { from_arrays } => ("_arrays", from_arrays),
    };
    out.extend_from_slice(&cat!(
        "vertex ",
        boundary.struct_name(),
        " ios32_vs(\n    ",
        arrays.struct_name(),
        " ",
        arrays_name,
        " [[stage_in]],\n",
        "    constant Ios32Uniforms& _u [[buffer(0)]]",
        if found.uses_instance_id { ",\n    uint _instance [[instance_id]]" } else { "" },
        sampler_params,
        ") {\n",
        from_arrays,
        "    Ios32Varying _out;\n",
        "    _out.position = float4(0.0, 0.0, 0.0, 1.0);\n",
        "    _out.point_size = 1.0;\n",
        "    ios32_vs_main(_in, _out, _u",
        sampler_args,
        if found.uses_instance_id { ", int(_instance)" } else { "" },
        ");\n",
        // OpenGL's clip space runs z from -w to w; Metal's runs 0 to w. Without this every depth
        // test compares against the wrong half of the buffer.
        "    _out.position.z = (_out.position.z + _out.position.w) * 0.5;\n",
    ));
    let (handed, from_io): (&str, &[u8]) = match boundary {
        Boundary::Whole => {
            out.extend_from_slice(b"    return _out;\n}\n\n");
            (" _in", &[])
        }
        Boundary::Split { to_io, from_io } => {
            out.extend_from_slice(&cat!(to_io, "    return _io;\n}\n\n"));
            (" _io", from_io)
        }
    };

    // gl_PointCoord's t runs from the top of the point, where "top" is the larger window y; Metal's
    // [[point_coord]] runs from the smaller row index. On the drawable those are the same edge. Into
    // a texture they are not, because the backend mirrors the viewport there so that the texture
    // holds its rows the way GL's does. So a program that reads gl_PointCoord takes one float at
    // fragment buffer one, non-zero when the target is a texture, and t is turned over for it.
    //
    // dFdy is turned over on the drawable for the same reason (see `Emitter::call`), so a program
    // that takes it is handed the same float, and main() the sign it makes.
    //
    // And a program that reads gl_LastFragData (GL_EXT_shader_framebuffer_fetch) takes the colour
    // attachment's value as an argument, [[color(0)]], which is Metal's programmable blending. Only
    // such a program: a pipeline whose function reads the attachment is one only a GPU with that
    // can make.
    let reads_point_coord = found.uses_point_coord;
    let pc_flip = reads_point_coord || found.uses_dfdy;
    let mut extra_args = Vec::new();
    if found.uses_last_frag_data {
        extra_args.extend_from_slice(b", _lastFragData");
    }
    if found.uses_dfdy {
        extra_args.extend_from_slice(b", _dfdySign");
    }
    out.extend_from_slice(&cat!(
        "fragment float4 ios32_fs(\n    ",
        boundary.struct_name(),
        handed,
        " [[stage_in]],\n",
        "    constant Ios32Uniforms& _u [[buffer(0)]],\n",
        if pc_flip { "    constant float& _pointCoordFlip [[buffer(1)]],\n" } else { "" },
        "    float2 _pointCoord [[point_coord]],\n",
        "    bool _frontFacing [[front_facing]]",
        if found.uses_last_frag_data { ",\n    float4 _lastFragData [[color(0)]]" } else { "" },
        sampler_params,
        ") {\n",
        from_io,
        "    float4 _fragColor = float4(0.0, 0.0, 0.0, 1.0);\n",
        if reads_point_coord { "    if (_pointCoordFlip != 0.0) _pointCoord.y = 1.0 - _pointCoord.y;\n" } else { "" },
        if found.uses_dfdy { "    const float _dfdySign = _pointCoordFlip != 0.0 ? 1.0 : -1.0;\n" } else { "" },
        "    ios32_fs_main(_in, _fragColor, _pointCoord, _frontFacing, _u",
        sampler_args,
        extra_args,
        ");\n    return _fragColor;\n}\n",
    ));
    Ok(())
}
