// What a program's uniforms are listed as: the name, size, type and location
// of every active uniform of programs that hold vectors, matrices, arrays and
// samplers, of one stage or both, and of programs that hold a struct -- alone,
// in an array, with an array or a struct of its own inside, read in part, read
// in a loop, with a sampler in it -- the length the longest name asks for, the
// locations of names a program could ask by, what setting a member of the
// first element with a count of two sets, and which of the glUniform calls sets
// a uniform of each type.
//
// An engine of the era lists its uniforms with glGetActiveUniform and finds
// the lights of `uniform SLight light[2]` by the names it gets. Lines
// fw.gles.uniform.<program>.

#import "fw_gl.h"

#import "fw_gles_uniforms.h"

DP_CASE(fw_gles_uniforms, behaviour) {
    EAGLContext *before = nil;
    if (!FWGLBegin(kEAGLRenderingAPIOpenGLES2, &before)) {
        [EAGLContext setCurrentContext:before];
        DPSkip(c, "fw.gles.uniform", "no ES 2.0 context");
        return;
    }
    for (size_t i = 0;; i++) {
        NSString *said = nil;
        if (!FWUniformLine(i, &said, NULL)) break;
        NSString *name = [@"fw.gles.uniform." stringByAppendingString:said];
        FWTry(c, name.UTF8String, ^{
            NSString *again = nil, *line = nil;
            FWUniformLine(i, &again, &line);
            DPReport(c, name.UTF8String, YES, nil, DPJStr(line));
        });
    }
    FWGLEnd(before);
}
