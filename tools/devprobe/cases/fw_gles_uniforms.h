// What a program's uniforms are listed as, and what the glUniform calls set:
// the lines of fw_gles_uniforms.m, in OpenGL ES's own calls and Foundation.
//
// A file of its own because two things run it: devprobe, against a device's
// driver or the emulator's, and tools/metal_gl_check.mm, against the renderer
// on a Mac's GPU, whose answers tests/checks/graphics.py holds to the ones an
// iPhone 5 gave (tests/data/device_uniforms_iphone5_ios9.txt). It asks for no
// context; one is current, or none is needed.

#pragma once

#import <Foundation/Foundation.h>

static NSString *FWUHex(GLenum e) { return [NSString stringWithFormat:@"%x", e]; }

static NSString *FWUListed(GLuint p) {
    GLint count = 0, longest = 0;
    glGetProgramiv(p, GL_ACTIVE_UNIFORMS, &count);
    glGetProgramiv(p, GL_ACTIVE_UNIFORM_MAX_LENGTH, &longest);
    NSMutableArray *all = [NSMutableArray array];
    for (GLint i = 0; i < count && i < 40; i++) {
        char name[96] = {0};
        GLint size = 0;
        GLenum type = 0;
        glGetActiveUniform(p, (GLuint)i, sizeof name, NULL, &size, &type, name);
        [all addObject:[NSString stringWithFormat:@"%s x%d %@ @%d", name, size, FWUHex(type), glGetUniformLocation(p, name)]];
    }
    return [NSString stringWithFormat:@"%d, longest %d: %@", count, longest, [all componentsJoinedByString:@", "]];
}

static NSString *FWUAsked(GLuint p, NSArray *names) {
    // Those that have one; the rest are the names that answer -1.
    NSMutableArray *all = [NSMutableArray array];
    for (NSString *name in names) {
        const GLint at = glGetUniformLocation(p, name.UTF8String);
        if (at != -1) [all addObject:[NSString stringWithFormat:@"%@ @%d", name, at]];
    }
    return [all componentsJoinedByString:@", "];
}

// A program of the two shaders, and whether each compiled and they linked in
// said[0] to said[2]. NULL for the vertex shader is one with no uniforms.
static GLuint FWUProgram(const char *vertex, const char *fragment, GLint *said) {
    const char *const sources[] = {
        vertex ? vertex : "attribute vec4 p;\nattribute vec2 t;\nvarying vec2 v;\nvoid main() { v = t; gl_Position = p; }\n", fragment};
    GLint answers[3] = {0, 0, 0};
    const GLuint p = glCreateProgram();
    for (int i = 0; i < 2; i++) {
        const GLuint s = glCreateShader(i ? GL_FRAGMENT_SHADER : GL_VERTEX_SHADER);
        glShaderSource(s, 1, &sources[i], NULL);
        glCompileShader(s);
        glGetShaderiv(s, GL_COMPILE_STATUS, &answers[i]);
        glAttachShader(p, s);
        glDeleteShader(s);
    }
    glLinkProgram(p);
    glGetProgramiv(p, GL_LINK_STATUS, &answers[2]);
    if (said) memcpy(said, answers, sizeof answers);
    return p;
}

#define L "struct L { vec3 dir; vec4 amb; float k; };\n"
#define P "precision mediump float;\n"
static const struct {
    const char *name, *vertex, *fragment;
} FWUPrograms[] = {
#define V "attribute vec4 p;\nattribute vec2 t;\nvarying vec2 v;\n"
#define F P "varying vec2 v;\nuniform vec4 c;\nvoid main() { gl_FragColor = c + vec4(v, 0.0, 1.0); }\n"
    {"plain", V "uniform vec4 a;\nuniform mat4 m;\nuniform mat3 n;\nuniform mat2 q;\nuniform vec4 b;\n"
              "void main() { v = q * t + (n * a.xyz).xy + b.xy; gl_Position = m * p; }\n", F},
    {"vectors", V "uniform vec4 z;\nuniform float y;\nuniform vec2 x;\nvoid main() { v = t * x + z.xy; gl_Position = p * y; }\n", F},
    {"matrix-array", V "uniform vec4 a;\nuniform mat4 u[3];\nuniform mat3 n[2];\nuniform vec4 z;\n"
                     "void main() { v = t + (n[0] * a.xyz).xy + (n[1] * z.xyz).xy; gl_Position = u[0] * p + u[1] * p + u[2] * p; }\n", F},
    {"both", V "uniform vec4 b;\nuniform mediump vec4 a;\nvoid main() { v = t + b.xy; gl_Position = p + a; }\n",
     P "varying vec2 v;\nuniform vec4 c;\nuniform vec4 a;\nuniform vec4 d;\nvoid main() { gl_FragColor = a + c + d + vec4(v, 0.0, 1.0); }\n"},
    {"fragment", NULL, P "varying vec2 v;\nuniform vec4 c;\nuniform sampler2D s;\nuniform mat3 n;\nuniform sampler2D r;\nuniform vec4 a;\n"
                       "void main() { gl_FragColor = texture2D(s, v) * c + texture2D(r, v) + vec4(n * a.xyz, 1.0); }\n"},
    {"array", NULL, P "uniform vec4 u[4];\nuniform float f;\nvoid main() { gl_FragColor = u[0] + u[3] * f; }\n"},
    {"array-in-part", NULL, P "uniform vec4 u[4];\nuniform float f;\nvoid main() { gl_FragColor = u[1] * f; }\n"},
    {"array-in-loop", NULL, P "uniform vec4 u[4];\nuniform float f;\nvoid main() { vec4 s = vec4(f);\n"
                            "for (int i = 0; i < 2; i++) s += u[i];\ngl_FragColor = s; }\n"},
    {"array-by-value", V "uniform vec4 u[4];\nuniform float f;\nvoid main() { v = t; gl_Position = p + u[int(t.x)] * f; }\n", F},
    {"array-of-one", NULL, P "uniform vec4 u[1];\nuniform float f;\nvoid main() { gl_FragColor = u[0] * f; }\n"},
    {"sampler-array", NULL, P "varying vec2 v;\nuniform sampler2D s[3];\nuniform float f;\nvoid main() { gl_FragColor = texture2D(s[1], v) * f; }\n"},
    {"struct", NULL, P L "uniform L one;\nvoid main() { gl_FragColor = one.amb * one.k + vec4(one.dir, 1.0); }\n"},
    {"struct-in-part", NULL, P L "uniform L one;\nvoid main() { gl_FragColor = one.amb; }\n"},
    {"structs", NULL, P "uniform vec4 before;\n" L "uniform L light[2];\nuniform vec4 after;\nvoid main() {\n"
                    "gl_FragColor = before + after + light[0].amb * light[0].k + vec4(light[0].dir, 1.0)\n"
                    " + light[1].amb * light[1].k + vec4(light[1].dir, 1.0); }\n"},
    {"structs-in-part", NULL, P L "uniform L light[2];\nvoid main() { gl_FragColor = light[0].amb + vec4(light[1].dir, 1.0); }\n"},
    {"structs-second", NULL, P L "uniform L light[3];\nvoid main() { gl_FragColor = light[1].amb; }\n"},
    {"structs-of-one", NULL, P L "uniform L light[1];\nvoid main() { gl_FragColor = light[0].amb; }\n"},
    {"structs-in-loop", NULL, P L "uniform L light[3];\nvoid main() { vec4 s = vec4(0.0);\n"
                            "for (int i = 0; i < 2; i++) s += light[i].amb + vec4(light[i].dir, 1.0);\ngl_FragColor = s; }\n"},
    {"structs-of-vertex", "attribute vec4 p;\nattribute vec2 t;\nvarying vec2 v;\n"
                     "struct L { highp vec3 dir; lowp vec4 amb; };\nuniform L light[2];\nuniform mat4 m;\n"
                     "void main() { v = t * light[0].dir.xy + light[1].dir.xy + light[0].amb.xy + light[1].amb.xy; gl_Position = m * p; }\n",
     P "varying vec2 v;\nuniform vec4 c;\nvoid main() { gl_FragColor = c + vec4(v, 0.0, 1.0); }\n"},
    {"structs-of-both", "attribute vec4 p;\nattribute vec2 t;\nvarying vec2 v;\n"
                    "struct L { mediump vec3 dir; mediump vec4 amb; };\nuniform L light[2];\n"
                    "void main() { v = t * light[0].dir.xy; gl_Position = p; }\n",
     P "varying vec2 v;\nstruct L { mediump vec3 dir; mediump vec4 amb; };\nuniform L light[2];\n"
       "void main() { gl_FragColor = light[1].amb + vec4(v, 0.0, 1.0); }\n"},
    {"struct-with-array", NULL, P "struct M { vec4 a[3]; float f; };\nuniform M m;\nvoid main() { gl_FragColor = m.a[0] + m.a[1] * m.f; }\n"},
    {"structs-with-arrays", NULL, P "struct M { vec4 a[2]; float f; };\nuniform M m[2];\nvoid main() {\n"
                                     "gl_FragColor = m[0].a[0] + m[0].a[1] * m[0].f + m[1].a[0] + m[1].a[1] * m[1].f; }\n"},
    {"struct-in-struct", NULL, P L "struct N { L in_; float z; };\nuniform N n;\nvoid main() { gl_FragColor = n.in_.amb * n.z + vec4(n.in_.dir, 1.0); }\n"},
    {"structs-in-structs", NULL, P L "struct N { L in_[2]; float z; };\nuniform N n[2];\nvoid main() {\n"
                                          "gl_FragColor = n[0].in_[0].amb * n[0].z + n[1].in_[1].amb * n[1].z; }\n"},
    {"struct-with-sampler", NULL, P "varying vec2 v;\nstruct S { sampler2D t; vec4 c; };\nuniform S s;\nvoid main() { gl_FragColor = texture2D(s.t, v) * s.c; }\n"},
    {"structs-with-sampler", NULL, P "varying vec2 v;\nstruct S { sampler2D t; vec4 c; };\nuniform S s[2];\n"
                            "void main() { gl_FragColor = texture2D(s[0].t, v) * s[0].c + texture2D(s[1].t, v) * s[1].c; }\n"},
    {"passed-whole", NULL, P L "uniform L light[2];\nvec4 lit(L l) { return l.amb + vec4(l.dir, 1.0); }\nvoid main() { gl_FragColor = lit(light[1]); }\n"},
    {"copied-whole", NULL, P L "uniform L one;\nvoid main() { L l = one; gl_FragColor = l.amb; }\n"},
    {"assigned-whole", NULL, P L "uniform L light[3];\nvoid main() { L l; l = light[1]; gl_FragColor = l.amb * l.k; }\n"},
    {"compared-whole", NULL, P L "uniform L light[2];\nvoid main() { gl_FragColor = light[0] == light[1] ? vec4(1.0) : vec4(0.0); }\n"},
    {"inner-whole", NULL, P L "struct N { L in_[2]; float z; };\nuniform N n[2];\nvec4 lit(L l) { return l.amb + vec4(l.dir, 1.0); }\n"
                            "void main() { gl_FragColor = lit(n[0].in_[1]); }\n"},
    {"array-passed", NULL, P "uniform vec4 u[3];\nvec4 f(vec4 x[3]) { return x[1]; }\nvoid main() { gl_FragColor = f(u); }\n"},
    {"structs-passed", NULL, P L "uniform L light[2];\nvec4 f(L l[2]) { return l[1].amb + vec4(l[0].dir, l[0].k); }\nvoid main() { gl_FragColor = f(light); }\n"},
    {"member-array-passed", NULL, P "struct M { vec4 a[2]; float f; };\nuniform M m[2];\nvec4 f(vec4 x[2]) { return x[1] + x[0]; }\n"
                                     "void main() { gl_FragColor = f(m[1].a); }\n"},
    {"sampler-struct-passed", NULL, P "varying vec2 v;\nstruct S { sampler2D t; vec4 c; };\nuniform S s;\n"
                                      "vec4 f(S x) { return texture2D(x.t, v) * x.c; }\nvoid main() { gl_FragColor = f(s); }\n"},
    {"samplers-in-loop", NULL, P "varying vec2 v;\nuniform sampler2D s[2];\nuniform float f;\nvoid main() { vec4 c = vec4(f);\n"
                                 "for (int i = 0; i < 2; i++) c += texture2D(s[i], v);\ngl_FragColor = c; }\n"},
    {"structs-in-structs-in-part", NULL, P L "struct N { L in_[2]; float z; };\nuniform N n[2];\nvoid main() { gl_FragColor = n[0].in_[0].amb; }\n"},
    {"array-by-const", NULL, P "const int K = 1;\nuniform vec4 u[4];\nuniform float f;\nvoid main() { gl_FragColor = u[K + 1] * f; }\n"},
    {"bools", NULL, P "varying vec2 v;\nstruct B { bool on; bvec3 w; };\nuniform bool b;\nuniform bvec2 b2[2];\nuniform int i;\nuniform ivec3 i3;\n"
                      "uniform samplerCube q;\nuniform B s[2];\nvoid main() { gl_FragColor = b && b2[0].x && b2[1].y && s[1].on && s[0].w.y ?"
                      " vec4(float(i)) : vec4(float(i3.z)) + textureCube(q, vec3(v, 1.0)); }\n"},
    {"in-uncalled", NULL, P "uniform vec4 a;\nuniform vec4 b;\nvec4 f() { return b; }\nvoid main() { gl_FragColor = a; }\n"},
    {"in-unread-local", NULL, P "uniform vec4 a;\nuniform vec4 b;\nvoid main() { vec4 x = b; gl_FragColor = a; }\n"},
    {"under-a-parameter", NULL, P L "uniform vec4 a;\nuniform vec4 b;\nuniform L light[2];\nvec4 f(vec4 b) { return b; }\nvec4 lit(L light) { return light.amb; }\n"
                                "void main() { gl_FragColor = f(a) + lit(light[1]); }\n"},
    {"under-a-local", NULL, P "uniform vec4 a;\nuniform vec4 b;\nvoid main() { vec4 b = a; gl_FragColor = b; }\n"},
};
#undef V
#undef F

// One of them: what it lists, and which of the names a program could ask by
// have a location.
static NSString *FWUProgramLine(size_t i) {
    GLint said[3];
    const GLuint p = FWUProgram(FWUPrograms[i].vertex, FWUPrograms[i].fragment, said);
    NSString *line = !said[2]
        ? [NSString stringWithFormat:@"compiled %d %d, linked %d", said[0], said[1], said[2]]
        : [NSString stringWithFormat:@"%@; asked %@", FWUListed(p), FWUAsked(p, @[
              @"one", @"one.amb", @"one.amb[0]", @"light", @"light[0]", @"light[1]", @"light.amb", @"light.amb[1]",
              @"light[0].amb", @"light[1].amb", @"light[2].amb", @"light[0].amb[0]", @"light[1].dir", @"light[0].k", @"m.a",
              @"m.a[1]", @"m[1].a", @"m[1].a[1]", @"s[1].t", @"after", @"u", @"u[0]", @"u[1]", @"u[3]", @"n[1]", @"s",
              @"s[1]", @"m[1]", @"a", @"a[0]", @"f[0]" ])];
    glGetError();
    glDeleteProgram(p);
    return line;
}

// A member of light[0] set with a count of two: whether it is refused, and what
// each location holds then.
static NSString *FWUSetTwoLine(void) {
    const char *whole = NULL;
    for (size_t i = 0; i < sizeof FWUPrograms / sizeof FWUPrograms[0]; i++)
        if (!strcmp(FWUPrograms[i].name, "structs")) whole = FWUPrograms[i].fragment;
    GLuint p = FWUProgram(NULL, whole, NULL);
    glUseProgram(p);
    const GLfloat values[8] = {1, 2, 3, 4, 5, 6, 7, 8};
    const char *const members[] = {"light[0].dir", "light[0].amb", "light[0].k", "light[1].dir", "light[1].amb", "light[1].k", "after"};
    const GLint first = glGetUniformLocation(p, "light[0].amb");
    glUniform4fv(first, 1, values);
    const GLenum one = glGetError();
    glUniform4fv(first, 2, values);
    const GLenum two = glGetError();
    glUniform4fv(first + 1, 1, values + 4);
    const GLenum next = glGetError();
    NSMutableArray *held = [NSMutableArray array];
    for (size_t i = 0; i < sizeof members / sizeof members[0]; i++) {
        GLfloat now[4] = {-1, -1, -1, -1};
        glGetUniformfv(p, glGetUniformLocation(p, members[i]), now);
        [held addObject:[NSString stringWithFormat:@"%s %g %g %g %g", members[i], now[0], now[1], now[2], now[3]]];
    }
    glUseProgram(0);
    glDeleteProgram(p);
    glGetError();
    return [NSString stringWithFormat:@"one %@, two %@, the next %@: %@", FWUHex(one), FWUHex(two), FWUHex(next),
                                      [held componentsJoinedByString:@", "]];
}

// What the calls say of a count that is nothing or less, of a location that is
// neither a uniform's nor -1, and what a value reads back as.
static NSString *FWUAskedBackLine(void) {
    GLuint p = FWUProgram(NULL, P "uniform vec4 a;\nuniform mat4 m;\nuniform bool b;\nuniform bvec2 w;\nuniform int i;\nuniform vec4 u[3];\n"
                                     "void main() { gl_FragColor = b && w.y ? a : m * a + float(i) + u[0] + u[2]; }\n",
                          NULL);
    const GLint a = glGetUniformLocation(p, "a"), m = glGetUniformLocation(p, "m"), b = glGetUniformLocation(p, "b");
    const GLint w = glGetUniformLocation(p, "w"), i = glGetUniformLocation(p, "i"), u = glGetUniformLocation(p, "u");
    GLfloat f[48];
    for (int k = 0; k < 48; k++) f[k] = k + 1;
    const GLint n[2] = {5, 0};
    NSMutableArray *all = [NSMutableArray array];
#define SAY(what) [all addObject:[NSString stringWithFormat:@"%s %x", what, glGetError()]]
    glGetError();
    glUniform4fv(a, 1, f); SAY("none in use");
    glUniform4fv(-1, 1, f); SAY("none in use, at -1");
    glUseProgram(p);
    glUniform4fv(a, 0, f); SAY("count 0");
    glUniform4fv(a, -1, f); SAY("count -1");
    glUniform4fv(-1, -1, f); SAY("count -1 at -1");
    glUniform4fv(-2, 1, f); SAY("at -2");
    glUniform4fv(u, 9, f); SAY("nine of three");
    glUniform4fv(u + 1, 2, f); SAY("two from the second");
    glUniformMatrix4fv(m, 1, GL_TRUE, f); SAY("transposed");
    glUniformMatrix4fv(m, 1, GL_FALSE, f); SAY("matrix");
    glUniform1iv(b, 1, n); SAY("bool");
    glUniform2f(w, 0.5f, 0); SAY("bvec2");
    glUniform1i(i, 7); SAY("int");
    const GLint ats[] = {a, m, m + 1, b, w, i, u, u + 2, -1, 60};
    const char *const names[] = {"a", "m", "m's second column", "b", "w", "i", "u", "u[2]", "-1", "60"};
    for (int k = 0; k < 10; k++) {
        GLfloat now[16];
        GLint whole[16];
        for (int j = 0; j < 16; j++) now[j] = -9, whole[j] = -9;
        glGetUniformfv(p, ats[k], now);
        const GLenum e = glGetError();
        glGetUniformiv(p, ats[k], whole);
        [all addObject:[NSString stringWithFormat:@"%s: %x %g %g %g %g %g, %x %d %d %d", names[k], e, now[0], now[1], now[2], now[3], now[4],
                                                  glGetError(), whole[0], whole[1], whole[2]]];
    }
    glUseProgram(0);
    glDeleteProgram(p);
    glGetError();
    return [all componentsJoinedByString:@"; "];
}
#undef SAY

// Several elements for a uniform that is no array, after one of other values:
// the error, and what the uniform holds then -- the one, the first of the
// several, or nothing.
static NSString *FWUManyForOneLine(void) {
    GLuint p = FWUProgram(NULL, P "uniform vec4 a;\nuniform mat4 m;\nuniform float x;\nuniform int i;\n"
                                     "void main() { gl_FragColor = m * a + vec4(x + float(i)); }\n",
                          NULL);
    const GLint at[] = {glGetUniformLocation(p, "a"), glGetUniformLocation(p, "m"), glGetUniformLocation(p, "x"),
                        glGetUniformLocation(p, "i")};
    GLfloat f[17 * 16];
    GLint n[16];
    for (int k = 0; k < 17 * 16; k++) f[k] = k + 1;
    for (int k = 0; k < 16; k++) n[k] = k + 20;
    const GLint before = 9;
    NSMutableArray *all = [NSMutableArray array];
    glUseProgram(p);
    const char *const names[] = {"vec4", "mat4", "float", "int"};
    for (int k = 0; k < 4; k++) {
        for (int count = 2; count < 17; count += 14) {
            glGetError();
            switch (k) {
                case 0: glUniform4fv(at[k], 1, f); glUniform4fv(at[k], count, f + 16); break;
                case 1: glUniformMatrix4fv(at[k], 1, GL_FALSE, f); glUniformMatrix4fv(at[k], count, GL_FALSE, f + 16); break;
                case 2: glUniform1fv(at[k], 1, f); glUniform1fv(at[k], count, f + 16); break;
                default: glUniform1iv(at[k], 1, &before); glUniform1iv(at[k], count, n); break;
            }
            const GLenum e = glGetError();
            GLfloat now[16];
            for (int j = 0; j < 16; j++) now[j] = -9;
            glGetUniformfv(p, at[k], now);
            [all addObject:[NSString stringWithFormat:@"%s x%d %x: %g %g", names[k], count, e, now[0], now[1]]];
        }
    }
    glUseProgram(0);
    glDeleteProgram(p);
    glGetError();
    return [all componentsJoinedByString:@"; "];
}
#undef P
#undef L

// A uniform of each type, and what reads it: %@ is the uniform.
static const struct {
    const char *type;
    __unsafe_unretained NSString *read;
} FWUTypes[] = {
    {"float", @"%@"},          {"vec2", @"%@.x"},         {"vec3", @"%@.x"},         {"vec4", @"%@.x"},
    {"int", @"float(%@)"},     {"ivec2", @"float(%@.x)"}, {"ivec3", @"float(%@.x)"}, {"ivec4", @"float(%@.x)"},
    {"bool", @"float(%@)"},    {"bvec2", @"float(%@.x)"}, {"bvec3", @"float(%@.x)"}, {"bvec4", @"float(%@.x)"},
    {"mat2", @"%@[0].x"},      {"mat3", @"%@[0].x"},      {"mat4", @"%@[0].x"},      {"sampler2D", @"texture2D(%@, v).x"},
};

// One of them, alone or as an array of two: the error each call raises with a
// count of one, those that raise none by name, and the same with a count of
// two.
static NSString *FWUTypeLine(size_t i, BOOL array) {
    NSString *(^read)(NSString *) = ^(NSString *u) {
        return [FWUTypes[i].read stringByReplacingOccurrencesOfString:@"%@" withString:u];
    };
    NSString *source = [NSString stringWithFormat:@"precision mediump float;\nvarying vec2 v;\nuniform %s u%s;\n"
                                                   "void main() { gl_FragColor = vec4(%@); }\n", FWUTypes[i].type, array ? "[2]" : "",
                                                  array ? [NSString stringWithFormat:@"%@ + %@", read(@"u[0]"), read(@"u[1]")] : read(@"u")];
    GLint said[3];
    const GLuint p = FWUProgram(NULL, source.UTF8String, said);
    if (!said[2]) return @"no program";
    glUseProgram(p);
    const GLint at = glGetUniformLocation(p, "u");
    static const GLfloat f[32] = {1, 0, 1, 0, 1, 0, 1, 0, 1};
    static const GLint n[8] = {1, 0, 1, 0, 1, 0, 1, 0};
    NSMutableArray *none = [NSMutableArray array], *twice = [NSMutableArray array], *others = [NSMutableArray array];
    for (int count = 1; count < 3; count++) {
        const char *const calls[] = {"1fv", "2fv", "3fv", "4fv", "1iv", "2iv", "3iv", "4iv", "Matrix2fv", "Matrix3fv", "Matrix4fv"};
        for (int k = 0; k < 11; k++) {
            glGetError();
            switch (k) {
                case 0: glUniform1fv(at, count, f); break;
                case 1: glUniform2fv(at, count, f); break;
                case 2: glUniform3fv(at, count, f); break;
                case 3: glUniform4fv(at, count, f); break;
                case 4: glUniform1iv(at, count, n); break;
                case 5: glUniform2iv(at, count, n); break;
                case 6: glUniform3iv(at, count, n); break;
                case 7: glUniform4iv(at, count, n); break;
                case 8: glUniformMatrix2fv(at, count, GL_FALSE, f); break;
                case 9: glUniformMatrix3fv(at, count, GL_FALSE, f); break;
                default: glUniformMatrix4fv(at, count, GL_FALSE, f); break;
            }
            const GLenum e = glGetError();
            if (!e) [count == 1 ? none : twice addObject:@(calls[k])];
            else if (e != GL_INVALID_OPERATION) [others addObject:[NSString stringWithFormat:@"%s x%d %x", calls[k], count, e]];
        }
    }
    // And one location on, which is a matrix's second column.
    NSMutableArray *next = [NSMutableArray array];
    glGetError();
    glUniform4fv(at + 1, 1, f);
    [next addObject:FWUHex(glGetError())];
    glUniformMatrix4fv(at + 1, 1, GL_FALSE, f);
    [next addObject:FWUHex(glGetError())];
    glUniform4fv(-1, 1, f);
    [next addObject:FWUHex(glGetError())];
    glUniform4fv(at + 40, 1, f);
    [next addObject:FWUHex(glGetError())];
    glUseProgram(0);
    glDeleteProgram(p);
    glGetError();
    return [NSString stringWithFormat:@"one: %@; two: %@; another error: %@; one on, 4fv and Matrix4fv, at -1, past the end: %@",
                                      [none componentsJoinedByString:@" "], [twice componentsJoinedByString:@" "],
                                      [others componentsJoinedByString:@" "], [next componentsJoinedByString:@" "]];
}

// Every line there is, counted from nothing: its name and, where that is asked
// for, what was answered. NO past the last. Neither is what the function
// returns: a caller that let one drop would import
// objc_unsafeClaimAutoreleasedReturnValue, which is iOS 10's.
static BOOL FWUniformLine(size_t i, NSString **name, NSString **line) {
    const size_t programs = sizeof FWUPrograms / sizeof FWUPrograms[0], types = sizeof FWUTypes / sizeof FWUTypes[0];
    if (i < programs) {
        if (line) *line = FWUProgramLine(i);
        *name = @(FWUPrograms[i].name);
        return YES;
    }
    i -= programs;
    if (i == 0) {
        if (line) *line = FWUSetTwoLine();
        *name = @"set-two";
        return YES;
    }
    if (i == 1) {
        if (line) *line = FWUAskedBackLine();
        *name = @"asked-back";
        return YES;
    }
    if (i == 2) {
        if (line) *line = FWUManyForOneLine();
        *name = @"many-for-one";
        return YES;
    }
    i -= 3;
    if (i >= 2 * types) return NO;
    if (line) *line = FWUTypeLine(i / 2, i % 2);
    *name = [NSString stringWithFormat:@"set.%s%s", FWUTypes[i / 2].type, i % 2 ? "[2]" : ""];
    return YES;
}
