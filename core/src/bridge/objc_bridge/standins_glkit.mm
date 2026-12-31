// Part of core/src/bridge/objc_bridge.mm: the GLKit stand-ins: GLKBaseEffect and its properties, GLKTextureInfo and GLKTextureLoader.
//
// GLKBaseEffect still resolves and still answers, and what it does is write a
// shader for the host's OpenGL ES and bind it there. A guest's GL is this
// side's -- its context is a stand-in, its names are ours -- so the framework's
// effect finds no context ("No OpenGL context was made current when binding
// effect") and nothing the guest draws through it is drawn. It also cannot be
// spoken to: GLKMatrix4 and GLKVector4 are unions, and a send that takes or
// returns one is refused before it leaves (see encodingHasUnion), which stopped
// a guest's -viewDidLoad at its first -setProjectionMatrix:.
//
// So the effect is rebuilt: the same properties, held here, and a
// -prepareToDraw that makes a GLSL ES 2.0 program through the GL entry points
// the guest's own calls arrive at, binds it and sets its uniforms. The program
// itself is in ios32/glk_effect.h, where it can be checked without a context.
//
// The matrices and vectors are structs of floats here rather than GLKit's
// unions. A send is marshalled by the receiver's encoding, and the bytes are
// the same sixteen (or nine, four, three) floats on both sides, so the guest's
// union arrives whole and a getter's answer is written back into the buffer
// the guest gave objc_msgSend_stret.
#include <CoreGraphics/CoreGraphics.h>
#include <ImageIO/ImageIO.h>

#include "ios32/glk_effect.h"

typedef struct Ios32GLKMatrix4 {
    float m00, m01, m02, m03, m10, m11, m12, m13, m20, m21, m22, m23, m30, m31, m32, m33;
} Ios32GLKMatrix4;
typedef struct Ios32GLKMatrix3 {
    float m00, m01, m02, m10, m11, m12, m20, m21, m22;
} Ios32GLKMatrix3;
typedef struct Ios32GLKVector4 {
    float x, y, z, w;
} Ios32GLKVector4;
typedef struct Ios32GLKVector3 {
    float x, y, z;
} Ios32GLKVector3;

static const Ios32GLKMatrix4 kIos32GLKIdentity4 = {1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1};

// GLKit's enumerations, by value: GLKit's header is not read here, because on
// the harness it brings the desktop's OpenGL with it.
enum {
    kIos32GLKTextureTarget2D = 0x0DE1,       // GL_TEXTURE_2D
    kIos32GLKTextureTargetCubeMap = 0x8513,  // GL_TEXTURE_CUBE_MAP
    kIos32GLKTextureEnvModeReplace = 0,
    kIos32GLKTextureEnvModeModulate = 1,
    kIos32GLKTextureEnvModeDecal = 2,
    kIos32GLKFogModeExp = 0,
    kIos32GLKFogModeExp2 = 1,
    kIos32GLKFogModeLinear = 2,
    kIos32GLKLightingTypePerVertex = 0,
    kIos32GLKLightingTypePerPixel = 1,
    kIos32GLKTextureInfoAlphaStateNone = 0,
    kIos32GLKTextureInfoAlphaStateNonPremultiplied = 1,
    kIos32GLKTextureInfoAlphaStatePremultiplied = 2,
    kIos32GLKTextureInfoOriginUnknown = 0,
    kIos32GLKTextureInfoOriginTopLeft = 1,
    kIos32GLKTextureInfoOriginBottomLeft = 2,
};

// GLKEffectPropertyTransform: the two matrices, identity until set.
@interface Ios32GLKEffectTransform : NSObject
@property(nonatomic, assign) Ios32GLKMatrix4 modelviewMatrix;
@property(nonatomic, assign) Ios32GLKMatrix4 projectionMatrix;
@property(nonatomic, readonly) Ios32GLKMatrix3 normalMatrix;
@end

@implementation Ios32GLKEffectTransform
- (instancetype)init {
    if ((self = [super init])) {
        _modelviewMatrix = kIos32GLKIdentity4;
        _projectionMatrix = kIos32GLKIdentity4;
    }
    return self;
}
// The inverse transpose of the modelview's rotation, which GLKit works out as
// it is asked.
- (Ios32GLKMatrix3)normalMatrix {
    Ios32GLKMatrix3 n;
    ios32::glkNormalMatrix(&_modelviewMatrix.m00, &n.m00);
    return n;
}
@end

// GLKEffectPropertyTexture: a texture name and how it meets the colour under
// it. Off until the guest says otherwise.
@interface Ios32GLKEffectTexture : NSObject
@property(nonatomic, assign) unsigned char enabled;
@property(nonatomic, assign) unsigned int name;
@property(nonatomic, assign) int target;
@property(nonatomic, assign) int envMode;
@end

@implementation Ios32GLKEffectTexture
- (instancetype)init {
    if ((self = [super init])) {
        _target = kIos32GLKTextureTarget2D;
        _envMode = kIos32GLKTextureEnvModeModulate;
    }
    return self;
}
@end

// GLKEffectPropertyLight, with fixed-function GL's defaults: a white light
// from +z that is not a spot and does not fade.
@interface Ios32GLKEffectLight : NSObject
@property(nonatomic, assign) unsigned char enabled;
@property(nonatomic, assign) Ios32GLKVector4 position;
@property(nonatomic, assign) Ios32GLKVector4 ambientColor;
@property(nonatomic, assign) Ios32GLKVector4 diffuseColor;
@property(nonatomic, assign) Ios32GLKVector4 specularColor;
@property(nonatomic, assign) Ios32GLKVector3 spotDirection;
@property(nonatomic, assign) float spotExponent;
@property(nonatomic, assign) float spotCutoff;
@property(nonatomic, assign) float constantAttenuation;
@property(nonatomic, assign) float linearAttenuation;
@property(nonatomic, assign) float quadraticAttenuation;
// The modelview the position and the spot direction are in. Made when it is
// first asked for, so that light.transform.modelviewMatrix can be set.
@property(nonatomic, retain) Ios32GLKEffectTransform* transform;
@end

@implementation Ios32GLKEffectLight
- (instancetype)init {
    if ((self = [super init])) {
        _position = (Ios32GLKVector4){0, 0, 1, 0};
        _ambientColor = (Ios32GLKVector4){0, 0, 0, 1};
        _diffuseColor = (Ios32GLKVector4){1, 1, 1, 1};
        _specularColor = (Ios32GLKVector4){1, 1, 1, 1};
        _spotDirection = (Ios32GLKVector3){0, 0, -1};
        _spotCutoff = 180;
        _constantAttenuation = 1;
    }
    return self;
}
- (Ios32GLKEffectTransform*)transform {
    if (!_transform) _transform = [[Ios32GLKEffectTransform alloc] init];
    return _transform;
}
- (void)dealloc {
    [_transform release];
    [super dealloc];
}
@end

// GLKEffectPropertyMaterial, again with GL's defaults.
@interface Ios32GLKEffectMaterial : NSObject
@property(nonatomic, assign) Ios32GLKVector4 ambientColor;
@property(nonatomic, assign) Ios32GLKVector4 diffuseColor;
@property(nonatomic, assign) Ios32GLKVector4 specularColor;
@property(nonatomic, assign) Ios32GLKVector4 emissiveColor;
@property(nonatomic, assign) float shininess;
@end

@implementation Ios32GLKEffectMaterial
- (instancetype)init {
    if ((self = [super init])) {
        _ambientColor = (Ios32GLKVector4){0.2f, 0.2f, 0.2f, 1};
        _diffuseColor = (Ios32GLKVector4){0.8f, 0.8f, 0.8f, 1};
        _specularColor = (Ios32GLKVector4){0, 0, 0, 1};
        _emissiveColor = (Ios32GLKVector4){0, 0, 0, 1};
    }
    return self;
}
@end

// GLKEffectPropertyFog.
@interface Ios32GLKEffectFog : NSObject
@property(nonatomic, assign) unsigned char enabled;
@property(nonatomic, assign) int mode;
@property(nonatomic, assign) Ios32GLKVector4 color;
@property(nonatomic, assign) float density;
@property(nonatomic, assign) float start;
@property(nonatomic, assign) float end;
@end

@implementation Ios32GLKEffectFog
- (instancetype)init {
    if ((self = [super init])) {
        _density = 1;
        _end = 1;
    }
    return self;
}
@end

#if TARGET_OS_IPHONE
// The GL a guest's own calls arrive at, by the names gl_dispatch.h gives them.
// That header is not included: it renames every gl* after it, and this file
// has calls further down that mean the framework's.
extern "C" {
void ios32_glActiveTexture(GLenum texture);
void ios32_glAttachShader(GLuint program, GLuint shader);
void ios32_glBindAttribLocation(GLuint program, GLuint index, const GLchar* name);
void ios32_glBindTexture(GLenum target, GLuint texture);
void ios32_glCompileShader(GLuint shader);
GLuint ios32_glCreateProgram(void);
GLuint ios32_glCreateShader(GLenum type);
void ios32_glDeleteProgram(GLuint program);
void ios32_glDeleteShader(GLuint shader);
void ios32_glGenTextures(GLsizei n, GLuint* textures);
void ios32_glGenerateMipmap(GLenum target);
void ios32_glGetIntegerv(GLenum pname, GLint* params);
void ios32_glGetProgramInfoLog(GLuint program, GLsizei bufSize, GLsizei* length, GLchar* infoLog);
void ios32_glGetProgramiv(GLuint program, GLenum pname, GLint* params);
void ios32_glGetShaderInfoLog(GLuint shader, GLsizei bufSize, GLsizei* length, GLchar* infoLog);
void ios32_glGetShaderiv(GLuint shader, GLenum pname, GLint* params);
GLint ios32_glGetUniformLocation(GLuint program, const GLchar* name);
void ios32_glLinkProgram(GLuint program);
void ios32_glPixelStorei(GLenum pname, GLint param);
void ios32_glShaderSource(GLuint shader, GLsizei count, const GLchar* const* string,
                          const GLint* length);
void ios32_glTexImage2D(GLenum target, GLint level, GLint internalformat, GLsizei width,
                        GLsizei height, GLint border, GLenum format, GLenum type,
                        const GLvoid* pixels);
void ios32_glTexParameteri(GLenum target, GLenum pname, GLint param);
void ios32_glUniform1f(GLint location, GLfloat x);
void ios32_glUniform1i(GLint location, GLint x);
void ios32_glUniform3f(GLint location, GLfloat x, GLfloat y, GLfloat z);
void ios32_glUniform4fv(GLint location, GLsizei count, const GLfloat* v);
void ios32_glUniformMatrix3fv(GLint location, GLsizei count, GLboolean transpose,
                              const GLfloat* value);
void ios32_glUniformMatrix4fv(GLint location, GLsizei count, GLboolean transpose,
                              const GLfloat* value);
void ios32_glUseProgram(GLuint program);
void ios32_glVertexAttrib4f(GLuint index, GLfloat x, GLfloat y, GLfloat z, GLfloat w);
}

namespace ios32 {
namespace {

// One linked variant and where its uniforms are. -1 for a uniform the variant
// does not declare, which glUniform* takes and ignores.
struct GlkProgram {
    GLuint name = 0;
    bool refused = false;
    GLint mvp = -1, mv = -1, normal = -1;
    GLint tex[2] = {-1, -1};
    struct Light {
        GLint pos = -1, ambient = -1, diffuse = -1, specular = -1, spot = -1, att = -1;
    } light[3];
    GLint mat_ambient = -1, mat_diffuse = -1, mat_specular = -1, mat_emissive = -1;
    GLint mat_shininess = -1, model_ambient = -1;
    GLint fog_color = -1, fog_params = -1;
};

// The context the asking guest has made current: this side's under Metal, the
// framework's otherwise. Null when there is none, and then nothing is drawn --
// which is what GLKit's own effect says of that.
const void* glkCurrentContext() {
    if (metalGlActive()) return metalGlCurrentContext();
    return (const void*)[EAGLContext currentContext];
}

// The programs made so far: one for a context and a set of features, whichever
// effect asks. A guest may keep an effect a sprite, and they all draw alike.
//
// The names are a session's, and a context's: metalGlSession moves on when
// either goes, and everything here goes with it. Reached with the renderer's
// lock held.
GlkProgram* glkProgramFor(const void* ctx, uint32_t features) {
    static std::map<std::pair<const void*, uint32_t>, GlkProgram> programs;
    static uint64_t session = 0;
    const uint64_t now = metalGlSession();
    if (now != session) {
        programs.clear();
        session = now;
    }
    features = glkEffectCanonical(features);
    auto key = std::make_pair(ctx, features);
    auto have = programs.find(key);
    if (have != programs.end()) return have->second.refused ? nullptr : &have->second;
    GlkProgram& made = programs[key];
    made.refused = true;

    std::string vs, fs;
    glkEffectShaderSource(features, &vs, &fs);
    GLuint stage[2] = {ios32_glCreateShader(GL_VERTEX_SHADER),
                       ios32_glCreateShader(GL_FRAGMENT_SHADER)};
    const std::string* src[2] = {&vs, &fs};
    for (int i = 0; i < 2; ++i) {
        const GLchar* text = src[i]->c_str();
        ios32_glShaderSource(stage[i], 1, &text, nullptr);
        ios32_glCompileShader(stage[i]);
        GLint ok = GL_FALSE;
        ios32_glGetShaderiv(stage[i], GL_COMPILE_STATUS, &ok);
        if (ok) continue;
        GLint len = 0;
        ios32_glGetShaderiv(stage[i], GL_INFO_LOG_LENGTH, &len);
        std::string log(len > 0 ? len : 1, '\0');
        if (len > 0) ios32_glGetShaderInfoLog(stage[i], len, nullptr, &log[0]);
        NSLog(@"ios32: a GLKBaseEffect's %s shader (features %#x) will not compile: %s\n%s",
              i ? "fragment" : "vertex", features, log.c_str(), src[i]->c_str());
        ios32_glDeleteShader(stage[0]);
        ios32_glDeleteShader(stage[1]);
        return nullptr;
    }
    GLuint prog = ios32_glCreateProgram();
    ios32_glAttachShader(prog, stage[0]);
    ios32_glAttachShader(prog, stage[1]);
    // GLKVertexAttrib's slots, in every variant: the guest names its arrays by
    // them without knowing what the effect will read. A name the variant does
    // not declare is bound and ignored.
    ios32_glBindAttribLocation(prog, kGlkAttribPosition, "a_position");
    ios32_glBindAttribLocation(prog, kGlkAttribNormal, "a_normal");
    ios32_glBindAttribLocation(prog, kGlkAttribColor, "a_color");
    ios32_glBindAttribLocation(prog, kGlkAttribTexCoord0, "a_texCoord0");
    ios32_glBindAttribLocation(prog, kGlkAttribTexCoord1, "a_texCoord1");
    ios32_glLinkProgram(prog);
    // The program holds its shaders from here.
    ios32_glDeleteShader(stage[0]);
    ios32_glDeleteShader(stage[1]);
    GLint ok = GL_FALSE;
    ios32_glGetProgramiv(prog, GL_LINK_STATUS, &ok);
    if (!ok) {
        GLint len = 0;
        ios32_glGetProgramiv(prog, GL_INFO_LOG_LENGTH, &len);
        std::string log(len > 0 ? len : 1, '\0');
        if (len > 0) ios32_glGetProgramInfoLog(prog, len, nullptr, &log[0]);
        NSLog(@"ios32: a GLKBaseEffect's program (features %#x) will not link: %s", features,
              log.c_str());
        ios32_glDeleteProgram(prog);
        return nullptr;
    }
    made.name = prog;
    made.refused = false;
    made.mvp = ios32_glGetUniformLocation(prog, "u_mvp");
    made.mv = ios32_glGetUniformLocation(prog, "u_mv");
    made.normal = ios32_glGetUniformLocation(prog, "u_normal");
    made.tex[0] = ios32_glGetUniformLocation(prog, "u_tex0");
    made.tex[1] = ios32_glGetUniformLocation(prog, "u_tex1");
    for (int i = 0; i < 3; ++i) {
        const std::string n = "u_l" + std::to_string(i);
        made.light[i].pos = ios32_glGetUniformLocation(prog, (n + "_pos").c_str());
        made.light[i].ambient = ios32_glGetUniformLocation(prog, (n + "_ambient").c_str());
        made.light[i].diffuse = ios32_glGetUniformLocation(prog, (n + "_diffuse").c_str());
        made.light[i].specular = ios32_glGetUniformLocation(prog, (n + "_specular").c_str());
        made.light[i].spot = ios32_glGetUniformLocation(prog, (n + "_spot").c_str());
        made.light[i].att = ios32_glGetUniformLocation(prog, (n + "_att").c_str());
    }
    made.mat_ambient = ios32_glGetUniformLocation(prog, "u_mat_ambient");
    made.mat_diffuse = ios32_glGetUniformLocation(prog, "u_mat_diffuse");
    made.mat_specular = ios32_glGetUniformLocation(prog, "u_mat_specular");
    made.mat_emissive = ios32_glGetUniformLocation(prog, "u_mat_emissive");
    made.mat_shininess = ios32_glGetUniformLocation(prog, "u_mat_shininess");
    made.model_ambient = ios32_glGetUniformLocation(prog, "u_model_ambient");
    made.fog_color = ios32_glGetUniformLocation(prog, "u_fog_color");
    made.fog_params = ios32_glGetUniformLocation(prog, "u_fog_params");
    NSLog(@"ios32: a GLKBaseEffect draws with program %u (features %#x)", prog, features);
    return &made;
}

}  // namespace
}  // namespace ios32
#endif  // TARGET_OS_IPHONE

// GLKBaseEffect.
@interface Ios32GLKBaseEffect : NSObject
@property(nonatomic, assign) unsigned char colorMaterialEnabled;
@property(nonatomic, assign) unsigned char lightModelTwoSided;
@property(nonatomic, assign) unsigned char useConstantColor;
@property(nonatomic, readonly) Ios32GLKEffectTransform* transform;
@property(nonatomic, readonly) Ios32GLKEffectLight* light0;
@property(nonatomic, readonly) Ios32GLKEffectLight* light1;
@property(nonatomic, readonly) Ios32GLKEffectLight* light2;
@property(nonatomic, assign) int lightingType;
@property(nonatomic, assign) Ios32GLKVector4 lightModelAmbientColor;
@property(nonatomic, readonly) Ios32GLKEffectMaterial* material;
@property(nonatomic, readonly) Ios32GLKEffectTexture* texture2d0;
@property(nonatomic, readonly) Ios32GLKEffectTexture* texture2d1;
@property(nonatomic, copy) NSArray* textureOrder;
@property(nonatomic, assign) Ios32GLKVector4 constantColor;
@property(nonatomic, readonly) Ios32GLKEffectFog* fog;
@property(nonatomic, copy) NSString* label;
- (void)prepareToDraw;
// The features of the program this effect would draw with now; see
// ios32::GlkEffectFeature.
- (uint32_t)ios32Features;
@end

@implementation Ios32GLKBaseEffect
- (instancetype)init {
    if ((self = [super init])) {
        _transform = [[Ios32GLKEffectTransform alloc] init];
        _light0 = [[Ios32GLKEffectLight alloc] init];
        _light1 = [[Ios32GLKEffectLight alloc] init];
        _light2 = [[Ios32GLKEffectLight alloc] init];
        _material = [[Ios32GLKEffectMaterial alloc] init];
        _texture2d0 = [[Ios32GLKEffectTexture alloc] init];
        _texture2d1 = [[Ios32GLKEffectTexture alloc] init];
        _fog = [[Ios32GLKEffectFog alloc] init];
        _useConstantColor = 1;
        _constantColor = (Ios32GLKVector4){1, 1, 1, 1};
        _lightModelAmbientColor = (Ios32GLKVector4){0.2f, 0.2f, 0.2f, 1};
        _label = [@"GLKBaseEffect" copy];
    }
    return self;
}

- (void)dealloc {
    [_transform release];
    [_light0 release];
    [_light1 release];
    [_light2 release];
    [_material release];
    [_texture2d0 release];
    [_texture2d1 release];
    [_fog release];
    [_textureOrder release];
    [_label release];
    [super dealloc];
}

- (uint32_t)ios32Features {
    uint32_t f = 0;
    Ios32GLKEffectTexture* tex[2] = {_texture2d0, _texture2d1};
    for (int i = 0; i < 2; ++i) {
        // A cube map is not drawn: the program samples a plane. Left off
        // rather than sampled as one, which would be a picture of nothing.
        if (!tex[i].enabled || tex[i].target != kIos32GLKTextureTarget2D) continue;
        f |= ios32::kGlkTexture0 << i;
        int mode = tex[i].envMode;
        if (mode < 0 || mode > 2) mode = kIos32GLKTextureEnvModeModulate;
        f |= static_cast<uint32_t>(mode) << (i ? ios32::kGlkEnvShift1 : ios32::kGlkEnvShift0);
    }
    Ios32GLKEffectLight* light[3] = {_light0, _light1, _light2};
    for (int i = 0; i < 3; ++i) {
        if (light[i].enabled) f |= ios32::kGlkLight0 << i;
    }
    if (_colorMaterialEnabled) f |= ios32::kGlkColorMaterial;
    if (_lightingType == kIos32GLKLightingTypePerPixel) f |= ios32::kGlkPerPixel;
    if (_fog.enabled) {
        int mode = _fog.mode;
        if (mode < 0 || mode > 2) mode = kIos32GLKFogModeExp;
        f |= ios32::kGlkFog | (static_cast<uint32_t>(mode) << ios32::kGlkFogShift);
    }
    return ios32::glkEffectCanonical(f);
}

// Binds the effect: its program made current in the guest's context, every
// uniform set from the properties as they stand, and each texture that is on
// bound to its unit. The program is left bound, as GLKit leaves its own -- the
// guest's draw comes next and is drawn with it.
- (void)prepareToDraw {
#if TARGET_OS_IPHONE
    // Every call below is the renderer's, and a draw on another thread reads
    // what they write. See GlLock.
    ios32::GlLock gl_lock;
    const void* ctx = ios32::glkCurrentContext();
    if (!ctx) {
        static bool said = false;
        if (!said) {
            said = true;
            NSLog(@"ios32: a GLKBaseEffect was bound with no context current; nothing is bound");
        }
        return;
    }
    const uint32_t features = [self ios32Features];
    ios32::GlkProgram* prog = ios32::glkProgramFor(ctx, features);
    if (!prog) return;
    ios32_glUseProgram(prog->name);

    const Ios32GLKMatrix4 modelview = _transform.modelviewMatrix;
    const Ios32GLKMatrix4 projection = _transform.projectionMatrix;
    const float* mv = &modelview.m00;
    float mvp[16];
    ios32::glkMultiply4(&projection.m00, mv, mvp);
    ios32_glUniformMatrix4fv(prog->mvp, 1, GL_FALSE, mvp);
    ios32_glUniformMatrix4fv(prog->mv, 1, GL_FALSE, mv);
    if (features & ios32::kGlkLights) {
        float normal[9];
        ios32::glkNormalMatrix(mv, normal);
        ios32_glUniformMatrix3fv(prog->normal, 1, GL_FALSE, normal);
        Ios32GLKEffectLight* light[3] = {_light0, _light1, _light2};
        for (int i = 0; i < 3; ++i) {
            Ios32GLKEffectLight* l = light[i];
            if (!l.enabled) continue;
            // Where the light is, in eye space: through its own modelview,
            // which is the identity for a light never given one. A place is
            // brought to w 1, which is what the program takes it to be.
            const Ios32GLKMatrix4 lm = l.transform.modelviewMatrix;
            const Ios32GLKVector4 position = l.position;
            float pos[4];
            ios32::glkTransform4(&lm.m00, &position.x, pos);
            if (pos[3] != 0.0f) {
                pos[0] /= pos[3];
                pos[1] /= pos[3];
                pos[2] /= pos[3];
                pos[3] = 1.0f;
            } else {
                const float len = sqrtf(pos[0] * pos[0] + pos[1] * pos[1] + pos[2] * pos[2]);
                if (len > 0.0f) {
                    pos[0] /= len;
                    pos[1] /= len;
                    pos[2] /= len;
                }
            }
            // The spot's direction turns with that modelview and does not
            // move with it. A cutoff of 180 is no spot at all, which the
            // program is told with a cosine no angle has.
            const Ios32GLKVector3 direction = l.spotDirection;
            const float dir_in[4] = {direction.x, direction.y, direction.z, 0.0f};
            float spot[4];
            ios32::glkTransform4(&lm.m00, dir_in, spot);
            const float dlen =
                sqrtf(spot[0] * spot[0] + spot[1] * spot[1] + spot[2] * spot[2]);
            if (dlen > 0.0f) {
                spot[0] /= dlen;
                spot[1] /= dlen;
                spot[2] /= dlen;
            }
            const float cutoff = l.spotCutoff;
            const bool is_spot = cutoff >= 0.0f && cutoff <= 90.0f;
            spot[3] = is_spot ? cosf(cutoff * 3.14159265358979f / 180.0f) : -2.0f;
            const float att[4] = {l.constantAttenuation, l.linearAttenuation,
                                  l.quadraticAttenuation, l.spotExponent};
            const Ios32GLKVector4 la = l.ambientColor, ld = l.diffuseColor,
                                  ls = l.specularColor;
            ios32_glUniform4fv(prog->light[i].pos, 1, pos);
            ios32_glUniform4fv(prog->light[i].ambient, 1, &la.x);
            ios32_glUniform4fv(prog->light[i].diffuse, 1, &ld.x);
            ios32_glUniform4fv(prog->light[i].specular, 1, &ls.x);
            ios32_glUniform4fv(prog->light[i].spot, 1, spot);
            ios32_glUniform4fv(prog->light[i].att, 1, att);
        }
        const Ios32GLKVector4 ma = _material.ambientColor, md = _material.diffuseColor,
                              ms = _material.specularColor, me = _material.emissiveColor;
        ios32_glUniform4fv(prog->mat_ambient, 1, &ma.x);
        ios32_glUniform4fv(prog->mat_diffuse, 1, &md.x);
        ios32_glUniform4fv(prog->mat_specular, 1, &ms.x);
        ios32_glUniform4fv(prog->mat_emissive, 1, &me.x);
        ios32_glUniform1f(prog->mat_shininess, _material.shininess);
        ios32_glUniform4fv(prog->model_ambient, 1, &_lightModelAmbientColor.x);
    }
    if (features & ios32::kGlkFog) {
        const Ios32GLKVector4 fog_color = _fog.color;
        ios32_glUniform4fv(prog->fog_color, 1, &fog_color.x);
        ios32_glUniform3f(prog->fog_params, _fog.density, _fog.start, _fog.end);
    }
    // The constant colour, as the constant of the colour attribute: what an
    // array that is switched off reads. The program reads that attribute
    // whether or not the guest has an array on it, so a guest that switches
    // its colour array on after this -- or has it in a vertex array object it
    // binds after this -- is drawn with its own colours, and one that gives
    // none is drawn with the constant. Left alone when the effect is told not
    // to use a constant: the attribute's constant is then the guest's own.
    if (_useConstantColor) {
        ios32_glVertexAttrib4f(ios32::kGlkAttribColor, _constantColor.x, _constantColor.y,
                               _constantColor.z, _constantColor.w);
    }
    // The textures, each bound to its unit as GLKit binds them: a guest sets
    // the name on the property and binds nothing itself. The second first, so
    // that unit 0 is the one left active.
    Ios32GLKEffectTexture* tex[2] = {_texture2d0, _texture2d1};
    bool bound = false;
    for (int i = 1; i >= 0; --i) {
        if (!(features & (ios32::kGlkTexture0 << i))) continue;
        ios32_glActiveTexture(GL_TEXTURE0 + i);
        ios32_glBindTexture(GL_TEXTURE_2D, tex[i].name);
        ios32_glUniform1i(prog->tex[i], i);
        bound = true;
    }
    if (bound) ios32_glActiveTexture(GL_TEXTURE0);
#endif
}
@end

// GLKTextureInfo: what a loaded texture is. GLKit's own cannot be made from
// outside it.
@interface Ios32GLKTextureInfo : NSObject <NSCopying> {
@public
    unsigned int name_;
    int width_, height_;
    int alpha_state_, origin_;
    BOOL mipmapped_;
}
@end

@implementation Ios32GLKTextureInfo
- (unsigned int)name { return name_; }
- (unsigned int)target { return kIos32GLKTextureTarget2D; }
- (unsigned int)width { return static_cast<unsigned int>(width_); }
- (unsigned int)height { return static_cast<unsigned int>(height_); }
- (unsigned int)depth { return 1; }
- (int)alphaState { return alpha_state_; }
- (int)textureOrigin { return origin_; }
- (BOOL)containsMipmaps { return mipmapped_; }
- (unsigned int)mimapLevelCount { return 1; }
- (unsigned int)arrayLength { return 1; }
- (id)copyWithZone:(NSZone*)zone {
    return [self retain];
}
@end

namespace ios32 {
namespace {

// A picture as GL takes it: eight bits each of red, green, blue and alpha, the
// first row the picture's top unless `bottom_left` asks for its bottom, and
// the colour multiplied by the alpha only if `premultiplied` says to leave it
// so. CoreGraphics draws into a bitmap premultiplied whatever the file held,
// and a file's own colours are what GLKit hands over unless it is asked to
// multiply them -- a guest that blends with GL_SRC_ALPHA is counting on that.
bool glkDecodeImage(CGImageRef image, bool bottom_left, bool premultiplied,
                    std::vector<uint8_t>* rgba, int* width, int* height, bool* has_alpha) {
    if (!image) return false;
    const size_t w = CGImageGetWidth(image), h = CGImageGetHeight(image);
    if (!w || !h || w > 16384 || h > 16384) return false;
    const CGImageAlphaInfo alpha = CGImageGetAlphaInfo(image);
    *has_alpha = !(alpha == kCGImageAlphaNone || alpha == kCGImageAlphaNoneSkipFirst ||
                   alpha == kCGImageAlphaNoneSkipLast);
    rgba->assign(w * h * 4, 0);
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    CGContextRef bitmap = CGBitmapContextCreate(
        rgba->data(), w, h, 8, w * 4, space,
        (CGBitmapInfo)((uint32_t)kCGImageAlphaPremultipliedLast |
                       (uint32_t)kCGBitmapByteOrder32Big));
    CGColorSpaceRelease(space);
    if (!bitmap) return false;
    CGContextSetBlendMode(bitmap, kCGBlendModeCopy);
    CGContextDrawImage(bitmap, CGRectMake(0, 0, w, h), image);
    CGContextRelease(bitmap);
    uint8_t* px = rgba->data();
    if (*has_alpha && !premultiplied) {
        for (size_t i = 0; i < w * h; ++i, px += 4) {
            const unsigned a = px[3];
            if (a == 0 || a == 255) continue;
            for (int c = 0; c < 3; ++c) {
                const unsigned v = (px[c] * 255u + a / 2) / a;
                px[c] = static_cast<uint8_t>(v > 255 ? 255 : v);
            }
        }
    }
    if (bottom_left) {
        std::vector<uint8_t> row(w * 4);
        uint8_t* base = rgba->data();
        for (size_t y = 0; y < h / 2; ++y) {
            uint8_t* a = base + y * w * 4;
            uint8_t* b = base + (h - 1 - y) * w * 4;
            memcpy(row.data(), a, w * 4);
            memcpy(a, b, w * 4);
            memcpy(b, row.data(), w * 4);
        }
    }
    *width = static_cast<int>(w);
    *height = static_cast<int>(h);
    return true;
}

// Whether a loader option is on. The keys are GLKit's strings, which spell
// their own names, and the values NSNumbers.
bool glkOption(NSDictionary* options, NSString* key) {
    if (![options isKindOfClass:[NSDictionary class]]) return false;
    id v = [options objectForKey:key];
    return [v respondsToSelector:@selector(boolValue)] && [v boolValue];
}

NSError* glkLoaderError(NSInteger code, NSString* why) {
    return [NSError errorWithDomain:@"GLKTextureLoaderErrorDomain"
                               code:code
                           userInfo:@{NSLocalizedDescriptionKey : why}];
}

// A texture made from a picture, in the guest's GL, and what it is. Null with
// the reason when there is no picture or no texture.
Ios32GLKTextureInfo* glkTextureFromImage(CGImageRef image, NSDictionary* options,
                                         bool from_file, NSError** error) {
    // GLKTextureLoaderErrorDataPreprocessingFailure and ...InvalidEAGLContext.
    enum { kPreprocessingFailure = 12, kNoContext = 17 };
    const bool bottom_left = glkOption(options, @"GLKTextureLoaderOriginBottomLeft");
    const bool mipmaps = glkOption(options, @"GLKTextureLoaderGenerateMipmaps");
    // A file's colours are its own unless multiplying is asked for; a CGImage
    // is handed over as CoreGraphics holds it.
    bool premultiplied = glkOption(options, @"GLKTextureLoaderApplyPremultiplication");
    if (!from_file && image) {
        const CGImageAlphaInfo alpha = CGImageGetAlphaInfo(image);
        if (alpha == kCGImageAlphaPremultipliedFirst || alpha == kCGImageAlphaPremultipliedLast)
            premultiplied = true;
    }
    std::vector<uint8_t> rgba;
    int w = 0, h = 0;
    bool has_alpha = false;
    if (!glkDecodeImage(image, bottom_left, premultiplied, &rgba, &w, &h, &has_alpha)) {
        if (error) *error = glkLoaderError(kPreprocessingFailure, @"The image could not be read");
        return nil;
    }
    unsigned int name = 0;
#if TARGET_OS_IPHONE
    {
        GlLock gl_lock;
        if (!metalGlActive() && ![EAGLContext currentContext]) {
            if (error) *error = glkLoaderError(kNoContext, @"No EAGLContext is current");
            return nil;
        }
        // The guest's binding and its unpack alignment are its own, and are
        // put back: it did not ask for either to move. Rows of four-byte
        // pixels are whole under every alignment but eight, so that is the
        // only one moved.
        GLint was = 0, align = 4;
        ios32_glGetIntegerv(GL_TEXTURE_BINDING_2D, &was);
        ios32_glGetIntegerv(GL_UNPACK_ALIGNMENT, &align);
        GLuint made = 0;
        ios32_glGenTextures(1, &made);
        ios32_glBindTexture(GL_TEXTURE_2D, made);
        ios32_glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER,
                              mipmaps ? GL_LINEAR_MIPMAP_LINEAR : GL_LINEAR);
        ios32_glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
        ios32_glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
        ios32_glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
        if (align == 8) ios32_glPixelStorei(GL_UNPACK_ALIGNMENT, 4);
        ios32_glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA, w, h, 0, GL_RGBA, GL_UNSIGNED_BYTE,
                           rgba.data());
        // Only for sides that are powers of two: glGenerateMipmap refuses any
        // other with GL_INVALID_OPERATION, as ES 2.0 does, and the error would
        // be left for the guest's next glGetError, which it did not cause.
        if (mipmaps && !(w & (w - 1)) && !(h & (h - 1))) ios32_glGenerateMipmap(GL_TEXTURE_2D);
        if (align == 8) ios32_glPixelStorei(GL_UNPACK_ALIGNMENT, align);
        ios32_glBindTexture(GL_TEXTURE_2D, static_cast<GLuint>(was));
        name = made;
    }
#endif
    Ios32GLKTextureInfo* info = [[[Ios32GLKTextureInfo alloc] init] autorelease];
    info->name_ = name;
    info->width_ = w;
    info->height_ = h;
    info->alpha_state_ = !has_alpha ? kIos32GLKTextureInfoAlphaStateNone
                         : premultiplied ? kIos32GLKTextureInfoAlphaStatePremultiplied
                                         : kIos32GLKTextureInfoAlphaStateNonPremultiplied;
    info->origin_ = bottom_left ? kIos32GLKTextureInfoOriginBottomLeft
                                : kIos32GLKTextureInfoOriginTopLeft;
    info->mipmapped_ = mipmaps;
    return info;
}

// The same from a file's bytes: whatever ImageIO reads. A PVR or a KTX file,
// which GLKit also takes, is not read here and is said to be no picture.
Ios32GLKTextureInfo* glkTextureFromData(NSData* data, NSDictionary* options, NSError** error) {
    // GLKTextureLoaderErrorFileOrURLNotFound and ...InvalidCGImage.
    enum { kFileNotFound = 0, kInvalidCGImage = 2 };
    if (![data isKindOfClass:[NSData class]] || !data.length) {
        if (error) *error = glkLoaderError(kFileNotFound, @"The file could not be read");
        return nil;
    }
    CGImageRef image = nullptr;
    if (CGImageSourceRef source = CGImageSourceCreateWithData((CFDataRef)data, nullptr)) {
        if (CGImageSourceGetCount(source) > 0)
            image = CGImageSourceCreateImageAtIndex(source, 0, nullptr);
        CFRelease(source);
    }
    if (!image) {
        static bool said = false;
        if (!said) {
            said = true;
            NSLog(@"ios32: GLKTextureLoader was given %lu bytes that are no picture ImageIO "
                  @"reads; a compressed texture file is not loaded here",
                  (unsigned long)data.length);
        }
        if (error) *error = glkLoaderError(kInvalidCGImage, @"The data is not an image");
        return nil;
    }
    Ios32GLKTextureInfo* info = glkTextureFromImage(image, options, true, error);
    CGImageRelease(image);
    return info;
}

}  // namespace
}  // namespace ios32

// GLKTextureLoader: a picture read, decoded and made a texture of the guest's
// GL. The framework's own makes its texture in the host's OpenGL ES, where the
// guest's draws never go.
//
// The loads that answer later are done at once and answered on the main
// queue: the texture is made in the calling thread's context, and the guest's
// names are one table whichever context asks.
@interface Ios32GLKTextureLoader : NSObject
@end

@implementation Ios32GLKTextureLoader
+ (id)textureWithContentsOfFile:(NSString*)path options:(NSDictionary*)options error:(NSError**)error {
    if (error) *error = nil;
    NSData* data = [path isKindOfClass:[NSString class]]
                       ? [NSData dataWithContentsOfFile:path]
                       : nil;
    return ios32::glkTextureFromData(data, options, error);
}

+ (id)textureWithContentsOfURL:(NSURL*)url options:(NSDictionary*)options error:(NSError**)error {
    if (error) *error = nil;
    // A file's, and nothing fetched: a guest's texture is in its bundle.
    NSData* data = [url isKindOfClass:[NSURL class]] && url.isFileURL
                       ? [NSData dataWithContentsOfURL:url]
                       : nil;
    return ios32::glkTextureFromData(data, options, error);
}

+ (id)textureWithContentsOfData:(NSData*)data options:(NSDictionary*)options error:(NSError**)error {
    if (error) *error = nil;
    return ios32::glkTextureFromData(data, options, error);
}

+ (id)textureWithCGImage:(CGImageRef)image options:(NSDictionary*)options error:(NSError**)error {
    if (error) *error = nil;
    return ios32::glkTextureFromImage(image, options, false, error);
}

#if TARGET_OS_IPHONE
// From iOS 10, by its name in the bundle or in the bundle's asset catalogue.
+ (id)textureWithName:(NSString*)name
          scaleFactor:(CGFloat)scale
               bundle:(NSBundle*)bundle
              options:(NSDictionary*)options
                error:(NSError**)error {
    if (error) *error = nil;
    UIImage* const image = [name isKindOfClass:[NSString class]]
        ? [UIImage imageNamed:name inBundle:bundle
              compatibleWithTraitCollection:[UITraitCollection traitCollectionWithDisplayScale:scale]]
        : nil;
    // GLKTextureLoaderErrorFileOrURLNotFound.
    if (!image.CGImage && error) *error = ios32::glkLoaderError(0, @"There is no such texture");
    return image.CGImage ? ios32::glkTextureFromImage(image.CGImage, options, false, error) : nil;
}
#endif

// The six faces of a cube are not loaded: the effect here draws no cube map,
// and a guest that samples one in a shader of its own is told there is none
// rather than handed a plane under a cube's name.
+ (id)cubeMapWithContentsOfFile:(NSString*)path options:(NSDictionary*)options error:(NSError**)error {
    return [self ios32NoCubeMap:error];
}
+ (id)cubeMapWithContentsOfFiles:(NSArray*)paths options:(NSDictionary*)options error:(NSError**)error {
    return [self ios32NoCubeMap:error];
}
+ (id)cubeMapWithContentsOfURL:(NSURL*)url options:(NSDictionary*)options error:(NSError**)error {
    return [self ios32NoCubeMap:error];
}
+ (id)ios32NoCubeMap:(NSError**)error {
    static bool said = false;
    if (!said) {
        said = true;
        NSLog(@"ios32: GLKTextureLoader was asked for a cube map, which is not loaded here");
    }
    // GLKTextureLoaderErrorUnsupportedTextureTarget.
    if (error) *error = ios32::glkLoaderError(19, @"Cube maps are not loaded");
    return nil;
}

// A loader of its own sharegroup, for the loads that answer later.
- (id)initWithSharegroup:(id)sharegroup {
    return [super init];
}
- (id)initWithShareContext:(id)context {
    return [super init];
}

- (void)ios32Answer:(id)info error:(NSError*)error to:(void (^)(id, NSError*))block {
    if (!block) return;
    void (^held)(id, NSError*) = [block copy];
    dispatch_async(dispatch_get_main_queue(), ^{
        held(info, error);
        [held release];
    });
}

- (void)textureWithContentsOfFile:(NSString*)path
                          options:(NSDictionary*)options
                            queue:(id)queue
                completionHandler:(void (^)(id, NSError*))block {
    NSError* error = nil;
    id info = [Ios32GLKTextureLoader textureWithContentsOfFile:path options:options error:&error];
    [self ios32Answer:info error:error to:block];
}

- (void)textureWithContentsOfURL:(NSURL*)url
                         options:(NSDictionary*)options
                           queue:(id)queue
               completionHandler:(void (^)(id, NSError*))block {
    NSError* error = nil;
    id info = [Ios32GLKTextureLoader textureWithContentsOfURL:url options:options error:&error];
    [self ios32Answer:info error:error to:block];
}

- (void)textureWithContentsOfData:(NSData*)data
                          options:(NSDictionary*)options
                            queue:(id)queue
                completionHandler:(void (^)(id, NSError*))block {
    NSError* error = nil;
    id info = [Ios32GLKTextureLoader textureWithContentsOfData:data options:options error:&error];
    [self ios32Answer:info error:error to:block];
}

- (void)textureWithCGImage:(CGImageRef)image
                   options:(NSDictionary*)options
                     queue:(id)queue
         completionHandler:(void (^)(id, NSError*))block {
    NSError* error = nil;
    id info = [Ios32GLKTextureLoader textureWithCGImage:image options:options error:&error];
    [self ios32Answer:info error:error to:block];
}

- (void)cubeMapWithContentsOfFile:(NSString*)path
                          options:(NSDictionary*)options
                            queue:(id)queue
                completionHandler:(void (^)(id, NSError*))block {
    NSError* error = nil;
    [Ios32GLKTextureLoader ios32NoCubeMap:&error];
    [self ios32Answer:nil error:error to:block];
}

- (void)cubeMapWithContentsOfFiles:(NSArray*)paths
                           options:(NSDictionary*)options
                             queue:(id)queue
                 completionHandler:(void (^)(id, NSError*))block {
    [self cubeMapWithContentsOfFile:nil options:options queue:queue completionHandler:block];
}

- (void)cubeMapWithContentsOfURL:(NSURL*)url
                         options:(NSDictionary*)options
                           queue:(id)queue
               completionHandler:(void (^)(id, NSError*))block {
    [self cubeMapWithContentsOfFile:nil options:options queue:queue completionHandler:block];
}

#if TARGET_OS_IPHONE
- (void)textureWithName:(NSString*)name
            scaleFactor:(CGFloat)scale
                 bundle:(NSBundle*)bundle
                options:(NSDictionary*)options
                  queue:(id)queue
      completionHandler:(void (^)(id, NSError*))block {
    NSError* error = nil;
    id info = [Ios32GLKTextureLoader textureWithName:name scaleFactor:scale bundle:bundle options:options error:&error];
    [self ios32Answer:info error:error to:block];
}
#endif
@end
