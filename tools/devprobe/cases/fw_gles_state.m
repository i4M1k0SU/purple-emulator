// OpenGL ES's own state on both APIs: lines fw.gles.enum.<ES1|ES2>.<call>, the
// values a call takes and refuses; fw.gles.kept.<ES1|ES2>.<what>, what the
// glGets say of what was set; fw.gles.names.<ES1|ES2>.<glGet>, every name each
// answers; and fw.gles.environment.<mode>.<format>, the pixel ES 1.1's texture
// environment makes; fw.gles.flat.<colours|lit>.<primitive>, the vertex each
// primitive of a draw has its colour of; and fw.gles.buffers.<ES1|ES2>.<kind>, what mapping a
// buffer says. What they run is fw_gles_state.h.

#import "fw_gl.h"

#define GL(name) gl##name
#import "fw_gles_state.h"

static void inNew(DPCase *c, NSString *lines, int which, GLsizei side, void (^run)(FWGLSay say)) {
    EAGLContext *before = nil;
    EAGLContext *const cx = FWGLBegin((EAGLRenderingAPI)which, &before);
    if (!cx) {
        [EAGLContext setCurrentContext:before];
        DPSkip(c, lines.UTF8String, "no such context");
        return;
    }
    FWGLStateTarget(side);
    run(^(NSString *name, NSString *line) {
        DPReport(c, [NSString stringWithFormat:@"%@.%@", lines, name].UTF8String, YES, nil, DPJStr(line));
    });
    FWGLEnd(before);
}

DP_CASE(fw_gles_enums, behaviour) {
    for (int which = 1; which <= 2; which++)
        inNew(c, @"fw.gles.enum", which, 16, ^(FWGLSay say) { FWGLSettings(which, say); });
}

DP_CASE(fw_gles_kept, behaviour) {
    for (int which = 1; which <= 2; which++)
        inNew(c, @"fw.gles.kept", which, 16, ^(FWGLSay say) { FWGLKept(which, say); });
}

DP_CASE(fw_gles_names, behaviour) {
    for (int which = 1; which <= 2; which++)
        inNew(c, @"fw.gles.names", which, 16, ^(FWGLSay say) { FWGLNames(which, say); });
}

DP_CASE(fw_gles_buffers, behaviour) {
    for (int which = 1; which <= 2; which++)
        inNew(c, @"fw.gles.buffers", which, 16, ^(FWGLSay say) { FWGLBuffers(which, say); });
}

DP_CASE(fw_gles_environment, behaviour) {
    inNew(c, @"fw.gles.environment", 1, 4, ^(FWGLSay say) { FWGLEnvironment(say); });
}

DP_CASE(fw_gles_flat, behaviour) {
    inNew(c, @"fw.gles.flat", 1, 32, ^(FWGLSay say) { FWGLFlat(say); });
}
