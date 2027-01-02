// Part of core/src/bridge/gles_bridge.mm: the shaders ES 1.1's fixed function collapses to, generated as text; built on the macOS harness too.
namespace ios32 {

// The shaders the fixed pipeline collapses to, for the subset a sprite renderer
// asks of it: a transform, a colour that is either per-vertex or whatever
// glColor4* last set, and a texture modulated over that when one is bound --
// and, for a guest that skins, the transform blended from a palette
// instead. They are generated rather than written out once per combination
// because a variant that declares a varying or an attribute it never reads
// still asks the guest to fill it, and the guest has not enabled that array.
// `palette` is how many matrices the skinned transform blends between, and zero
// when the draw is not skinned at all.
// The lit vertex colour, which is ES 1.1's whole lighting equation and is
// where that pipeline lives: the light is applied per vertex, the fragment
// stage sees only the colour that came out, and the texture is combined with
// that colour exactly as it is with an unlit one.
//
// From the specification's own statement of it (2.13.1), with the terms named
// as it names them:
//
//   c = e_cm
//     + a_cm * a_cs
//     + sum over enabled lights i of
//         att_i * spot_i * ( a_cm * a_cli
//                          + max(n . VP_pli, 0) * d_cm * d_cli
//                          + f_i * (n . h_i)^srm * s_cm * s_cli )
//
// where f_i is 1 when n . VP_pli is positive and 0 otherwise, and h_i is the
// half vector. The alpha is d_cm's alone -- no light contributes to it, which
// is the part that is easy to lose and shows up as geometry that will not
// blend.
//
// Eight lights always, with an on/off multiplier rather than a variant per
// count. GLSL ES 1.00 unrolls a constant loop, so eight lights of arithmetic
// is what every lit vertex pays whether one is on or eight are -- about a
// hundred and sixty operations, which is nothing on hardware two decades
// newer than the guests. The alternative is a variant for every subset and a
// table sixteen times the size.
std::string ffLightingSource(bool color_material) {
    // u_mv is not declared here: the caller emits it once for whichever of
    // clipping, fog and lighting asked for eye space, and a shader that
    // declares a uniform twice does not compile -- "Regular non-array variable
    // 'u_mv' may not be redeclared", which is what the differential harness
    // said the first time this ran.
    std::string s;
    s += "uniform mat3 u_normal_matrix;\n";
    s += "attribute vec3 a_normal;\n";
    s += "uniform vec4 u_mat_ambient;\nuniform vec4 u_mat_diffuse;\n"
         "uniform vec4 u_mat_specular;\nuniform vec4 u_mat_emission;\n"
         "uniform float u_mat_shininess;\nuniform vec4 u_scene_ambient;\n";
    s += "uniform vec4 u_light_ambient[8];\nuniform vec4 u_light_diffuse[8];\n"
         "uniform vec4 u_light_specular[8];\nuniform vec4 u_light_position[8];\n"
         "uniform vec3 u_light_atten[8];\nuniform vec4 u_light_spot[8];\n"
         "uniform float u_light_spot_exp[8];\nuniform float u_light_on[8];\n"
         "uniform float u_normalise;\n";
    return s;
}

// The body, emitted inside main() once the eye position is in hand. `base` is
// the expression the ambient and diffuse material come from -- the material
// uniforms, or the vertex colour when GL_COLOR_MATERIAL is on.
std::string ffLightingBody(bool color_material) {
    const std::string amb = color_material ? "a_color" : "u_mat_ambient";
    const std::string dif = color_material ? "a_color" : "u_mat_diffuse";
    std::string s;
    // The normal to eye space. GL_NORMALIZE and GL_RESCALE_NORMAL are the same
    // bit here: rescale is the cheap approximation of normalize that is exact
    // only for a uniform scale, and doing the exact thing wherever the guest
    // asked for the approximation is right everywhere the approximation was.
    // A uniform and not a build-time choice, and not a variant bit either. A
    // guest may turn this on and off *per draw* -- 94 times in one measured
    // title screen -- and built into the shader that is a flush of the whole
    // program table each way: 3325 programs and 9974 pipelines for a screen
    // that needs three, with the app stalled behind the compiler. The branch is
    // on a uniform, so a vertex pays nothing that matters.
    s += "  vec3 n = u_normal_matrix * a_normal;\n";
    s += "  if (u_normalise > 0.5) n = length(n) > 0.0 ? normalize(n) : n;\n";
    s += "  vec3 eyev = normalize(-eye.xyz);\n";
    s += "  vec4 lit = u_mat_emission + " + amb + " * u_scene_ambient;\n";
    s += "  for (int i = 0; i < 8; ++i) {\n";
    // A directional light's w is zero and its position *is* the direction to
    // it; a positional one needs the vector from the vertex. The mix is
    // branchless because a branch on a uniform is still a branch in GLSL ES
    // 1.00 and this one is inside an unrolled loop.
    s += "    vec3 toL = u_light_position[i].xyz - eye.xyz * u_light_position[i].w;\n";
    s += "    float dist = length(toL);\n";
    s += "    vec3 L = dist > 0.0 ? toL / dist : vec3(0.0, 0.0, 1.0);\n";
    // Attenuation applies to a positional light only; a directional one is
    // unattenuated however the terms are set, which is what w == 0 selects.
    s += "    float att = u_light_position[i].w == 0.0 ? 1.0 :\n"
         "        1.0 / max(u_light_atten[i].x + u_light_atten[i].y * dist +\n"
         "                  u_light_atten[i].z * dist * dist, 0.0001);\n";
    // The spot factor. u_light_spot.w carries cos(cutoff), and a cutoff of 180
    // degrees -- the default, meaning no cone at all -- arrives as -1, which
    // no dot product is below, so the cone never cuts.
    // The cone. u_light_spot carries the direction in xyz and the cosine of
    // the cutoff in w; the exponent is its own array, because the direction
    // already wants all three of the other components. A cutoff of 180
    // degrees means no cone at all and arrives as -1, which no dot product is
    // below -- so the test below is what switches the whole cone off rather
    // than an extra flag.
    s += "    float spot = 1.0;\n"
         "    if (u_light_spot[i].w > -1.0) {\n"
         "      float cd = dot(-L, normalize(u_light_spot[i].xyz));\n"
         "      spot = cd < u_light_spot[i].w\n"
         "               ? 0.0\n"
         "               : pow(max(cd, 0.0), u_light_spot_exp[i]);\n"
         "    }\n";
    s += "    float ndotl = max(dot(n, L), 0.0);\n";
    s += "    vec3 h = normalize(L + eyev);\n";
    s += "    float ndoth = ndotl > 0.0 ? max(dot(n, h), 0.0) : 0.0;\n";
    s += "    float sf = ndoth > 0.0 ? pow(ndoth, max(u_mat_shininess, 0.0)) : 0.0;\n";
    s += "    vec4 c = " + amb + " * u_light_ambient[i]\n"
         "           + ndotl * " + dif + " * u_light_diffuse[i]\n"
         "           + sf * u_mat_specular * u_light_specular[i];\n";
    s += "    lit += u_light_on[i] * att * spot * c;\n";
    s += "  }\n";
    // Only the three colour channels are lit; the alpha is the diffuse
    // material's, which is what the specification says and what a guest that
    // blends its geometry depends on.
    s += "  v_color = vec4(clamp(lit.rgb, 0.0, 1.0), " + dif + ".a);\n";
    return s;
}

std::string ffVertexSource(int units, bool per_vertex_color, int palette,
                           bool clipped, bool fogged, bool lit,
                           bool color_material, bool size_array, bool flat) {
    const bool textured = units > 0;
    // GL_FLAT's colour, one a primitive; the renderer's draw puts its vertex first.
    const std::string color = flat ? "ios32_flat varying vec4 v_color;\n" : "varying vec4 v_color;\n";
    // Every variant writes the point size, which only GL_POINTS reads: ES 1.1
    // gives each point glPointSize's size, and a shader that never says so
    // leaves it at whatever the driver defaults to, which is one pixel.
    std::string s = "attribute vec4 a_position;\nuniform float u_point_size;\n";
    // Or each point's own size, from GL_POINT_SIZE_ARRAY_OES, clamped to
    // glPointParameter's range the way glPointSize's is on the way in.
    if (size_array) s += "attribute float a_point_size;\nuniform vec2 u_point_range;\n";
    // The distance to each plane, worked out where the eye-space position is
    // and handed to the fragment stage. ES 2.0 has no gl_ClipDistance, so the
    // fragment shader throws the pixel away instead; see ffFragmentSource.
    //
    // The modelview matrix is declared once for both of the things that need
    // eye space: the clip distances and the fog coordinate. A shader that
    // declared it twice does not compile.
    // Eye space is wanted by three independent features, and the matrix that
    // gets there is declared once for all of them: a shader that declares a
    // uniform twice does not compile.
    if (clipped || fogged || lit) s += "uniform mat4 u_mv;\n";
    if (lit) {
        s += ffLightingSource(color_material);
        // The lit colour leaves as a varying whether or not the guest sent one
        // per vertex, because lighting *replaces* the vertex colour rather
        // than joining it. When GL_COLOR_MATERIAL is on the vertex colour is
        // the material, so the attribute is still read -- ffBind is what makes
        // sure the guest is filling it.
        s += color;
        if (color_material) s += "attribute vec4 a_color;\n";
    }
    if (clipped) {
        s += "uniform vec4 u_clip[6];\n"
             "varying vec4 v_clipA;\nvarying vec2 v_clipB;\n";
    }
    // The fog coordinate, which ES 1.1 defines as the eye-coordinate distance
    // from the eye to the fragment and permits an implementation to
    // approximate with |z_eye|. Every desktop and mobile implementation of the
    // era took the approximation, and the guests were tuned against it -- fog
    // that starts at a different distance across the width of the screen is
    // the visible difference, and it is the approximation they were drawn to
    // look right under.
    if (fogged) s += "varying float v_fogz;\n";
    if (palette) {
        s += "uniform mat4 u_palette[" + std::to_string(palette) + "];\n";
        s += "attribute vec3 a_index;\nattribute vec3 a_weight;\n";
    } else {
        s += "uniform mat4 u_mvp;\n";
    }
    if (textured) {
        s += "attribute vec2 a_texcoord;\nuniform mat4 u_texmtx;\n"
             "varying vec2 v_texcoord;\n";
        // The second unit has coordinates of its own. The texture matrix
        // is unit zero's: ES 1.1 gives each unit a stack, and no guest
        // here sets the second one.
        //
        // Braced, though the indentation said so before the braces did: two
        // bare ifs in a row read as one, and this one was right only because
        // a second unit implies a textured draw. The next edit would not be.
        if (units > 1)
            s += "attribute vec3 a_texcoord1;\nuniform mat4 u_texmtx1;\n"
                 "varying vec2 v_texcoord1;\n";
    }
    if (per_vertex_color && !lit)
        s += "attribute vec4 a_color;\n" + color;
    s += "void main() {\n";
    if (clipped || fogged || lit) s += "  vec4 eye = u_mv * a_position;\n";
    if (clipped) {
        s += "  v_clipA = vec4(dot(eye, u_clip[0]), dot(eye, u_clip[1]),\n"
             "                 dot(eye, u_clip[2]), dot(eye, u_clip[3]));\n"
             "  v_clipB = vec2(dot(eye, u_clip[4]), dot(eye, u_clip[5]));\n";
    }
    if (fogged) s += "  v_fogz = abs(eye.z);\n";
    // Through the texture matrix, which ES 1.1 puts between the coordinate the
    // guest supplies and the one the sampler reads, and which ES 2.0 has
    // nowhere to put -- so it has to be spelled out here or it is lost.
    //
    // Losing it is not a subtlety: a guest may send its texture coordinates as
    // GL_SHORT and set a texture matrix of 1/32767 once, at context creation,
    // to say that they are sixteen-bit fractions. Without the multiply every
    // coordinate reaches the sampler thirty-two thousand times too large, and
    // where sprites are drawn at their texel size the coordinate advances by
    // exactly 32.0 per pixel -- so under GL_REPEAT the fractional part is
    // exactly zero at every sample point and the whole quad takes one texel's
    // colour.
    //
    // The coordinate is completed to (s, t, 0, 1), which is what ES 1.1's
    // defaults make of a two-component array; r and q are not carried past the
    // multiply, which is what a vec2 varying has always meant here.
    if (textured) {
        s += "  v_texcoord = (u_texmtx * vec4(a_texcoord, 0.0, 1.0)).xy;\n";
        // Through unit one's own matrix, and from three components rather
        // than two. A guest may point this array at the vertex positions --
        // three floats -- and supply the matrix that turns a position into a
        // mask coordinate; a vec2 attribute would drop the z the matrix needs,
        // and no matrix at all leaves the coordinate in model space, hundreds
        // of units outside the [0,1] a clamped mask has anything in.
        if (units > 1)
            s += "  v_texcoord1 = (u_texmtx1 * vec4(a_texcoord1, 1.0)).xy;\n";
    }
    if (lit) s += ffLightingBody(color_material);
    else if (per_vertex_color) s += "  v_color = a_color;\n";
    s += size_array ? "  gl_PointSize = clamp(a_point_size, u_point_range.x, u_point_range.y);\n"
                    : "  gl_PointSize = u_point_size;\n";
    if (!palette) return s + "  gl_Position = u_mvp * a_position;\n}\n";
    // Three terms because three is what FixedFunction::kUnits promises the
    // guest and what the two arrays are declared to carry; a guest that fills
    // fewer gets zero weights for the rest, which drop out of the sum on their
    // own. The projection is already multiplied into every palette matrix, so
    // the sum is the clip-space position rather than something still to
    // project -- the projection is linear, and inside the sum is the same
    // arithmetic as outside it.
    //
    // The indices are clamped because a vertex naming a matrix beyond the end
    // would have the GPU read past the uniform block: undefined is a licence
    // the guest has and this process does not, the same bargain the vertex
    // gather makes of an attribute that cannot reach the vertex it is asked
    // for.
    return s + "  vec3 ix = clamp(a_index, 0.0, " + std::to_string(palette - 1) +
           ".0);\n"
           "  gl_Position = u_palette[int(ix.x)] * a_position * a_weight.x\n"
           "              + u_palette[int(ix.y)] * a_position * a_weight.y\n"
           "              + u_palette[int(ix.z)] * a_position * a_weight.z;\n}\n";
}

// How the sampled texel and the fragment's own colour are combined: ES 1.1's
// six environments, spelled out from the spec's table, a row for each kind of
// texture (see ffTextureBaseClass), and held to the pixels an iPhone 5 drew
// (check_the_texture_environment_draws_as_the_device_did).
enum FfTexEnv { kFfModulate = 0, kFfReplace, kFfDecal, kFfAdd, kFfCombine, kFfBlend };

// What a texture's base format gives the texture environment: 1 for GL_ALPHA,
// which has an alpha and no colour; 2 for GL_RGB and 3 for GL_LUMINANCE, which
// have a colour and no alpha; 4 for GL_LUMINANCE_ALPHA and 0 for GL_RGBA, which
// have both, and for anything else. The value the fragment shader's u_tex_base
// takes. The two luminances are apart for GL_DECAL alone.
int ffTextureBaseClass(unsigned base_format) {
    switch (base_format) {
        case 0x1906: return 1;  // GL_ALPHA
        case 0x1907: return 2;  // GL_RGB
        case 0x1909: return 3;  // GL_LUMINANCE
        case 0x190A: return 4;  // GL_LUMINANCE_ALPHA
        default: return 0;
    }
}

std::string ffFragmentSource(bool textured, bool per_vertex_color, int units,
                             bool alpha_test, bool clipped, bool fogged,
                             bool lit, bool sprite0, bool flat) {
    std::string s = "precision mediump float;\n";
    if (clipped) s += "varying vec4 v_clipA;\nvarying vec2 v_clipB;\n";
    // The three parameters arrive together because two of the three modes use
    // only one of them and a uniform nobody reads costs a lookup either way:
    // start and end for GL_LINEAR, density for the two exponentials. The mode
    // is GL's own enum, as the alpha comparison is.
    if (fogged)
        s += "varying float v_fogz;\nuniform int u_fog_mode;\n"
             "uniform vec3 u_fog_color;\nuniform vec3 u_fog_params;\n";
    if (textured) {
        s += "uniform sampler2D u_texture;\nvarying vec2 v_texcoord;\n";
        if (units > 1)
            s += "uniform sampler2D u_texture1;\nvarying vec2 v_texcoord1;\n";
        // The environment, every mode of it, as uniforms. It used to be
        // three bits of the variant, which two units would have made six --
        // sixty-four shaders spelling out what eleven integers say, and a
        // guest changes them between draws anyway. One bit says how many
        // units there are; the rest is read.
        s += "uniform float u_lod_bias[2];\n";
        // What each unit's texture is made of, as ffTextureBaseClass puts
        // it.
        s += "uniform int u_tex_base[2];\n";
        s += "uniform int u_env_mode[2];\n"
             "uniform vec2 u_env_scale[2];\n"
             "uniform int u_comb_rgb[2];\nuniform int u_comb_a[2];\n"
             "uniform int u_src_rgb[6];\nuniform int u_src_a[6];\n"
             "uniform int u_op_rgb[6];\nuniform int u_op_a[6];\n"
             "uniform vec4 u_env_colour[2];\n";
    }
    // The comparison arrives as a uniform rather than as eight more variants;
    // see FixedFunction::alpha_func. GL's own enums are used as the values so
    // that nothing has to be mapped on the way in.
    if (alpha_test) s += "uniform int u_alpha_func;\nuniform float u_alpha_ref;\n";
    // A vec4 uniform would be one call to set; the bridge only carries
    // glUniform3f and glUniform1f, so the colour arrives in two pieces.
    // A lit draw's colour is a varying whatever the guest's arrays say: the
    // lighting equation produced it and glColor4f had no part in the answer.
    if (per_vertex_color || lit) s += flat ? "ios32_flat varying vec4 v_color;\n" : "varying vec4 v_color;\n";
    else s += "uniform vec3 u_rgb;\nuniform float u_alpha;\n";
    const std::string cf =
        (per_vertex_color || lit) ? "v_color" : "vec4(u_rgb, u_alpha)";
    // GL_COMBINE arrives as uniforms rather than as variants. A mode, three
    // sources and three operands, for each of colour and alpha, is far past
    // what a variant table can hold -- and a guest changes them between draws,
    // so one program serves them all and branches on what it is given.
    if (textured) {
        // One argument: the source chosen, then the operand applied to it.
        // GL_PREVIOUS and GL_PRIMARY_COLOR are the same thing on unit zero
        // -- the specification says previous *is* the primary colour there
        // -- and different things on every unit after it, so both are
        // passed rather than one standing in for the other.
        // GL_PRIMARY_COLOR is 0x8577 and GL_PREVIOUS is 0x8578, and these two
        // were the other way round. On unit zero that is not an error anybody
        // can see: the chain starts at the primary colour, so previous *is*
        // primary there and the swap cancels. On unit one it is the whole
        // draw. A guest that asks unit one for COMBINE_RGB=REPLACE,
        // SRC0_RGB=GL_PREVIOUS -- "hand unit zero's result through untouched"
        // -- gets the primary colour instead, and where that colour's alpha is
        // zero every quad drawn that way is composited with nothing.
        //
        // This file already warned about it in the file it writes its gaps
        // into -- "GL_PREVIOUS and GL_PRIMARY_COLOR are the same thing on unit
        // zero and different on every unit after it. One unit hid that; two do
        // not" -- and the swap went in anyway, because the only app that could
        // have shown it was not run again afterwards.
        s += "vec4 combArg(int src, int op, vec4 ct, vec4 cprev, vec4 cprim,\n"
             "             vec4 kc) {\n"
             "  vec4 v = ct;\n"
             "  if (src == 0x8576) v = kc;\n"
             "  else if (src == 0x8577) v = cprim;\n"
             "  else if (src == 0x8578) v = cprev;\n"
             "  if (op == 0x0301) return vec4(1.0 - v.rgb, 1.0 - v.a);\n"
             "  if (op == 0x0302) return vec4(v.a);\n"
             "  if (op == 0x0303) return vec4(1.0 - v.a);\n"
             "  return v;\n"
             "}\n";
    }
    s += "void main() {\n";
    // Thrown away before anything is worked out. Which planes the guest
    // switched on does not appear here: ffBind zeroes the ones that are off,
    // and the distance to an all-zero plane is exactly zero, which is not
    // outside. Written out as six comparisons rather than a mask because
    // GLSL ES 1.00 reserves `&` and `|` and does not have them -- the first
    // version of this shader used `(u_clip_on & 1) != 0` and would not
    // translate, which cost every textured draw a guest clips.
    if (clipped) {
        s += "  if (v_clipA.x < 0.0 || v_clipA.y < 0.0 ||\n"
             "      v_clipA.z < 0.0 || v_clipA.w < 0.0 ||\n"
             "      v_clipB.x < 0.0 || v_clipB.y < 0.0) discard;\n";
    }
    // Built into a local and assigned at the end, because the test is on the
    // fragment's finished alpha and gl_FragColor cannot be read back.
    if (!textured) {
        s += "  vec4 c = " + cf + ";\n";
    } else {
        s += "  vec4 cf = " + cf + ";\n";
        // The primary colour starts the chain, and each unit's result becomes
        // the next one's GL_PREVIOUS -- which is the whole of what a second
        // texture unit is. The mode is read from a uniform rather than compiled
        // in: two units spelling five modes each would be sixty-four shaders
        // saying what eleven integers say, and a guest changes them anyway.
        s += "  vec4 c = cf;\n";
        for (int u = 0; u < units; ++u) {
            const std::string k = std::to_string(u);
            const std::string i0 = std::to_string(u * 3);
            const std::string i1 = std::to_string(u * 3 + 1);
            const std::string i2 = std::to_string(u * 3 + 2);
            const std::string tex = u == 0 ? "u_texture" : "u_texture1";
            // Under a point sprite with GL_COORD_REPLACE_OES, unit zero samples
            // at the point's own coordinate -- (0, 0) at its top left, as ES
            // 1.1 and ES 2.0's gl_PointCoord both put it -- and the texture
            // matrix does not apply, because the coordinate is made at
            // rasterisation and never was a vertex's.
            const std::string tc = u == 0 ? (sprite0 ? "gl_PointCoord" : "v_texcoord")
                                          : "v_texcoord1";
            s += "  {\n";
            s += "    vec4 ct = texture2D(" + tex + ", " + tc + ",\n"
                 "                        u_lod_bias[" + k + "]);\n";
            s += "    vec4 cp = c;\n";
            s += "    vec4 kc = u_env_colour[" + k + "];\n";
            s += "    vec4 r;\n";
            // The environments by what the texture is made
            // of: ES 1.1's table 3.15. A texture has only the components its
            // base format names, and the environment takes the others from
            // the previous stage -- a GL_ALPHA texture has no colour, so
            // under GL_REPLACE the colour is the previous one and only the
            // alpha is replaced; a GL_RGB or GL_LUMINANCE texture has no
            // alpha, so the previous alpha stands.
            //
            // The sampler cannot say so. It answers four components whatever
            // the texture has -- (1, 1, 1, A) for GL_ALPHA, see swizzleFor,
            // and an alpha of one for GL_RGB -- and "r = ct" took all four:
            // a GL_ALPHA mask laid over a picture with GL_REPLACE on the
            // second unit painted the picture white, and an RGB texture
            // drawn with GL_REPLACE could not be faded by the colour's
            // alpha. GL_ADD with a GL_ALPHA texture added that white too.
            // GL_MODULATE needs none of this: multiplying by the ones the
            // sampler fills in is already its row of the table. GL_DECAL is
            // undefined for GL_ALPHA and the luminances, and the device drew
            // the texel itself, black where it has no colour. That black is
            // also what the combiner reads of a GL_ALPHA texture.
            const std::string base = "u_tex_base[" + k + "]";
            s += "    if (u_env_mode[" + k + "] == 1) {\n"
                 "      if (" + base + " == 1) r = vec4(cp.rgb, ct.a);\n"
                 "      else if (" + base + " == 2 || " + base + " == 3) r = vec4(ct.rgb, cp.a);\n"
                 "      else r = ct;\n"
                 "    }\n";
            s += "    else if (u_env_mode[" + k + "] == 2) {\n"
                 "      if (" + base + " == 0) r = vec4(mix(cp.rgb, ct.rgb, ct.a), cp.a);\n"
                 "      else if (" + base + " == 2) r = vec4(ct.rgb, cp.a);\n"
                 "      else if (" + base + " == 1) r = vec4(0.0, 0.0, 0.0, ct.a);\n"
                 "      else r = ct;\n"
                 "    }\n";
            s += "    else if (u_env_mode[" + k + "] == 3) {\n"
                 "      if (" + base + " == 1) r = vec4(cp.rgb, cp.a * ct.a);\n"
                 "      else if (" + base + " == 2 || " + base + " == 3) r = vec4(cp.rgb + ct.rgb, cp.a);\n"
                 "      else r = vec4(cp.rgb + ct.rgb, cp.a * ct.a);\n"
                 "    }\n";
            // GL_BLEND: from the colour before to the environment's own by the
            // texture's colour, and the product of the alphas. A GL_ALPHA
            // texture has no colour to blend by.
            s += "    else if (u_env_mode[" + k + "] == 5) {\n"
                 "      if (" + base + " == 1) r = vec4(cp.rgb, cp.a * ct.a);\n"
                 "      else r = vec4(mix(cp.rgb, kc.rgb, ct.rgb), cp.a * ct.a);\n"
                 "    }\n";
            // The combiner proper: three arguments either side, then the
            // function the guest named over them. A dot product is one number
            // for the three colours, and GL_DOT3_RGBA's for the alpha too,
            // whatever function the alpha has.
            s += "    else if (u_env_mode[" + k + "] == 4) {\n"
                 "      if (" + base + " == 1) ct.rgb = vec3(0.0);\n"
                 "      vec4 a0 = combArg(u_src_rgb[" + i0 + "], u_op_rgb[" + i0 + "], ct, cp, cf, kc);\n"
                 "      vec4 a1 = combArg(u_src_rgb[" + i1 + "], u_op_rgb[" + i1 + "], ct, cp, cf, kc);\n"
                 "      vec4 a2 = combArg(u_src_rgb[" + i2 + "], u_op_rgb[" + i2 + "], ct, cp, cf, kc);\n"
                 "      int m = u_comb_rgb[" + k + "];\n"
                 "      vec3 rgb;\n"
                 "      if (m == 0x1E01) rgb = a0.rgb;\n"
                 "      else if (m == 0x0104) rgb = a0.rgb + a1.rgb;\n"
                 "      else if (m == 0x8574) rgb = a0.rgb + a1.rgb - 0.5;\n"
                 "      else if (m == 0x84E7) rgb = a0.rgb - a1.rgb;\n"
                 "      else if (m == 0x8575)\n"
                 "        rgb = a0.rgb * a2.rgb + a1.rgb * (1.0 - a2.rgb);\n"
                 "      else if (m == 0x86AE || m == 0x86AF)\n"
                 "        rgb = vec3(4.0 * dot(a0.rgb - 0.5, a1.rgb - 0.5));\n"
                 "      else rgb = a0.rgb * a1.rgb;\n"
                 "      vec4 b0 = combArg(u_src_a[" + i0 + "], u_op_a[" + i0 + "], ct, cp, cf, kc);\n"
                 "      vec4 b1 = combArg(u_src_a[" + i1 + "], u_op_a[" + i1 + "], ct, cp, cf, kc);\n"
                 "      vec4 b2 = combArg(u_src_a[" + i2 + "], u_op_a[" + i2 + "], ct, cp, cf, kc);\n"
                 "      int na = u_comb_a[" + k + "];\n"
                 "      float al;\n"
                 "      if (m == 0x86AF) al = rgb.r;\n"
                 "      else if (na == 0x1E01) al = b0.a;\n"
                 "      else if (na == 0x0104) al = b0.a + b1.a;\n"
                 "      else if (na == 0x8574) al = b0.a + b1.a - 0.5;\n"
                 "      else if (na == 0x84E7) al = b0.a - b1.a;\n"
                 "      else if (na == 0x8575)\n"
                 "        al = b0.a * b2.a + b1.a * (1.0 - b2.a);\n"
                 "      else al = b0.a * b1.a;\n"
                 "      r = vec4(rgb, al);\n"
                 "    }\n";
            s += "    else r = cp * ct;\n";
            // GL_RGB_SCALE and GL_ALPHA_SCALE, which the pipeline applies to
            // what the environment produced and then clamps. One, two or four,
            // and the spec allows nothing else. Unity's fixed-function path
            // asks for two -- modulate 2x, which is how that pipeline is made
            // to brighten -- and getting one instead is a picture at exactly
            // half the brightness it should have.
            s += "    c = clamp(vec4(r.rgb * u_env_scale[" + k + "].x,\n"
                 "                   r.a * u_env_scale[" + k + "].y), 0.0, 1.0);\n";
            s += "  }\n";
        }
    }
    if (alpha_test) {
        // GL keeps the fragment when the comparison holds, so what is written
        // here is its negation. GL_ALWAYS never reaches this shader -- ffBind
        // does not ask for the variant -- and GL_NEVER discards outright.
        s += "  bool keep = true;\n";
        s += "  if (u_alpha_func == 0x0200) keep = false;\n";
        s += "  else if (u_alpha_func == 0x0201) keep = c.a <  u_alpha_ref;\n";
        s += "  else if (u_alpha_func == 0x0202) keep = c.a == u_alpha_ref;\n";
        s += "  else if (u_alpha_func == 0x0203) keep = c.a <= u_alpha_ref;\n";
        s += "  else if (u_alpha_func == 0x0204) keep = c.a >  u_alpha_ref;\n";
        s += "  else if (u_alpha_func == 0x0205) keep = c.a != u_alpha_ref;\n";
        s += "  else if (u_alpha_func == 0x0206) keep = c.a >= u_alpha_ref;\n";
        s += "  if (!keep) discard;\n";
    }
    // The blend, last, on the finished colour and after the alpha test -- a
    // fragment fog has faded to nothing is still discarded by the test if its
    // alpha says so, because fog does not touch alpha at all. That is the
    // whole of what ES 1.1 says about it: C = f * C_in + (1 - f) * C_fog on
    // the three colour channels, with alpha left as it was.
    //
    // The three factors, from the spec's own table:
    //     GL_LINEAR  f = (end - z) / (end - start)
    //     GL_EXP     f = exp(-density * z)
    //     GL_EXP2    f = exp(-(density * z)^2)
    // each clamped to [0, 1]. GL_LINEAR is written with a guard on its
    // denominator: end == start is a range of no width, which the guest is
    // entitled to set and which would otherwise divide by zero -- and a
    // division by zero in a fragment shader is not an error anywhere, it is a
    // screen of whatever infinity times a colour comes out as.
    if (fogged) {
        s += "  float fz = v_fogz;\n"
             "  float f;\n"
             "  if (u_fog_mode == 0x2601) {\n"
             "    float d = u_fog_params.y - u_fog_params.x;\n"
             "    f = d != 0.0 ? (u_fog_params.y - fz) / d : 1.0;\n"
             "  } else if (u_fog_mode == 0x0800) {\n"
             "    f = exp(-u_fog_params.z * fz);\n"
             "  } else {\n"
             "    float e = u_fog_params.z * fz;\n"
             "    f = exp(-(e * e));\n"
             "  }\n"
             "  c = vec4(mix(u_fog_color, c.rgb, clamp(f, 0.0, 1.0)), c.a);\n";
    }
    return s + "  gl_FragColor = c;\n}\n";
}

}  // namespace ios32
