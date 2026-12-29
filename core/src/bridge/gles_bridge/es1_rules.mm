// Part of core/src/bridge/gles_bridge.mm: the rules ES 1.1 state queries are answered by, as functions of the state alone.
namespace ios32 {

// ES 1.1's switches, answered from the state the bridge keeps.
//
// glIsEnabled answered the ones glEnable records and said GL_FALSE for every
// other ES 1.1 name, the four client arrays among them; glGetBooleanv,
// glGetIntegerv and glGetFloatv passed the same names to a backend that has
// never heard of them and came back with zero. So an engine that saves the
// state it is about to disturb and puts it back afterwards saved "the arrays
// are off" whatever they were, and put that back: one that brackets every
// texture upload this way switched its texture coordinate array off at the
// first upload and drew its menus untextured from then on, and one that
// brackets its interface this way switched the vertex array off at the end of
// each frame, after which no draw of its scene was issued at all. A switch is
// one fact whichever of the four calls asks, so the four ask here.
//
// GL_TEXTURE_COORD_ARRAY is the client active unit's and GL_TEXTURE_2D the
// active unit's, as their enables are. -1 is "not one of these": the nine
// capabilities ES 2.0 kept are the backend's to answer, and a name that is no
// switch at all is the query's own business.
int es1Enabled(const Es1Switches& s, unsigned cap) {
    switch (cap) {
        case 0x8074 /* GL_VERTEX_ARRAY */: return s.array_on[0] ? 1 : 0;
        case 0x8075 /* GL_NORMAL_ARRAY */: return s.array_on[5] ? 1 : 0;
        case 0x8076 /* GL_COLOR_ARRAY */: return s.array_on[2] ? 1 : 0;
        case 0x8078 /* GL_TEXTURE_COORD_ARRAY */:
            return s.client_unit == 0 ? (s.array_on[1] ? 1 : 0)
                   : s.client_unit == 1 ? (s.array_on[6] ? 1 : 0)
                                        : 0;
        case 0x8844 /* GL_MATRIX_INDEX_ARRAY_OES */: return s.array_on[3] ? 1 : 0;
        case 0x86AD /* GL_WEIGHT_ARRAY_OES */: return s.array_on[4] ? 1 : 0;
        case 0x8B9C /* GL_POINT_SIZE_ARRAY_OES */: return s.array_on[7] ? 1 : 0;
        case 0x0DE1 /* GL_TEXTURE_2D */:
            return s.active_unit >= 0 && s.active_unit < 3 && s.texture_2d[s.active_unit] ? 1 : 0;
        case 0x8840 /* GL_MATRIX_PALETTE_OES */: return s.palette ? 1 : 0;
        case 0x8861 /* GL_POINT_SPRITE_OES */: return s.point_sprite ? 1 : 0;
        case 0x0BC0 /* GL_ALPHA_TEST */: return s.alpha_test ? 1 : 0;
        case 0x0B60 /* GL_FOG */: return s.fog ? 1 : 0;
        case 0x0B50 /* GL_LIGHTING */: return s.lighting ? 1 : 0;
        case 0x0B57 /* GL_COLOR_MATERIAL */: return s.color_material ? 1 : 0;
        case 0x0BA1 /* GL_NORMALIZE */: return s.normalize ? 1 : 0;
        case 0x803A /* GL_RESCALE_NORMAL */: return s.rescale_normal ? 1 : 0;
        default: break;
    }
    // GL_LIGHT0 to GL_LIGHT7 and GL_CLIP_PLANE0 to GL_CLIP_PLANE5.
    if (cap >= 0x4000 && cap < 0x4000 + 8) return s.light[cap - 0x4000] ? 1 : 0;
    if (cap >= 0x3000 && cap < 0x3000 + 6) return s.clip[cap - 0x3000] ? 1 : 0;
    return -1;
}

// And what each array was described as: GL_VERTEX_ARRAY_SIZE and its
// neighbours, the buffer each was pointed into, and the pointers
// glGetPointerv reads. The same engines read these beside the switches and
// hand them back to gl*Pointer when they restore, so a zero size or a null
// pointer here is an array re-described as nothing. An array no call has
// described answers ES 1.1's initial values: four floats a vertex, a colour
// or a coordinate, one index or weight, a float normal or point size, stride
// zero, no pointer.
bool es1ArrayQuery(const Es1Array arrays[8], int client_unit, unsigned pname, uint32_t* out) {
    enum What { kSize, kType, kStride, kBuffer, kPointer };
    int slot = -1;
    What what = kSize;
    const int tc = client_unit == 0 ? 1 : client_unit == 1 ? 6 : -1;
    switch (pname) {
        case 0x807A: slot = 0; what = kSize; break;     // GL_VERTEX_ARRAY_SIZE
        case 0x807B: slot = 0; what = kType; break;
        case 0x807C: slot = 0; what = kStride; break;
        case 0x8896: slot = 0; what = kBuffer; break;   // ..._BUFFER_BINDING
        case 0x808E: slot = 0; what = kPointer; break;  // ..._POINTER
        case 0x807E: slot = 5; what = kType; break;     // GL_NORMAL_ARRAY_TYPE
        case 0x807F: slot = 5; what = kStride; break;
        case 0x8897: slot = 5; what = kBuffer; break;
        case 0x808F: slot = 5; what = kPointer; break;
        case 0x8081: slot = 2; what = kSize; break;     // GL_COLOR_ARRAY_SIZE
        case 0x8082: slot = 2; what = kType; break;
        case 0x8083: slot = 2; what = kStride; break;
        case 0x8898: slot = 2; what = kBuffer; break;
        case 0x8090: slot = 2; what = kPointer; break;
        case 0x8088: slot = tc; what = kSize; break;    // GL_TEXTURE_COORD_ARRAY_SIZE
        case 0x8089: slot = tc; what = kType; break;
        case 0x808A: slot = tc; what = kStride; break;
        case 0x889A: slot = tc; what = kBuffer; break;
        case 0x8092: slot = tc; what = kPointer; break;
        case 0x8846: slot = 3; what = kSize; break;     // GL_MATRIX_INDEX_ARRAY_SIZE_OES
        case 0x8847: slot = 3; what = kType; break;
        case 0x8848: slot = 3; what = kStride; break;
        case 0x8B9E: slot = 3; what = kBuffer; break;
        case 0x8849: slot = 3; what = kPointer; break;
        case 0x86AB: slot = 4; what = kSize; break;     // GL_WEIGHT_ARRAY_SIZE_OES
        case 0x86A9: slot = 4; what = kType; break;
        case 0x86AA: slot = 4; what = kStride; break;
        case 0x889E: slot = 4; what = kBuffer; break;
        case 0x86AC: slot = 4; what = kPointer; break;
        case 0x898A: slot = 7; what = kType; break;     // GL_POINT_SIZE_ARRAY_TYPE_OES
        case 0x898B: slot = 7; what = kStride; break;
        case 0x8B9F: slot = 7; what = kBuffer; break;
        case 0x898C: slot = 7; what = kPointer; break;
        default: return false;
    }
    if (!out) return true;
    // A unit past the ones modelled has no array here: its initial values.
    static const Es1Array kNever;
    const Es1Array& a = slot < 0 ? kNever : arrays[slot];
    const bool indexed = slot == 3 || slot == 4;
    switch (what) {
        case kSize: *out = a.set ? static_cast<uint32_t>(a.size) : indexed ? 1u : 4u; break;
        case kType:
            *out = a.set ? a.type : slot == 3 ? 0x1401u /* GL_UNSIGNED_BYTE */ : 0x1406u /* GL_FLOAT */;
            break;
        case kStride: *out = a.set ? static_cast<uint32_t>(a.stride) : 0u; break;
        case kBuffer: *out = a.set ? a.buffer : 0u; break;
        case kPointer: *out = a.set ? a.given : 0u; break;
    }
    return true;
}

bool es1PointerName(unsigned pname) {
    return pname == 0x808E || pname == 0x808F || pname == 0x8090 || pname == 0x8092 ||
           pname == 0x8849 || pname == 0x86AC || pname == 0x898C;
}

}  // namespace ios32
