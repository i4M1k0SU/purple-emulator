// Draws two translated programs on the GPU and reads back what they wrote:
// one that reads gl_LastFragData (GL_EXT_shader_framebuffer_fetch) and one
// that takes dFdy (GL_OES_standard_derivatives).
//
// m32run has no Metal device, so the pair goes through the translator the app
// links (ios32::glslTranslate, the Rust crate), the MSL it answers is compiled
// here, and the program is drawn the way metal_gl.mm draws one: its attributes
// widened to floats in buffer one, the uniform buffer at index zero of both
// stages, and the float that says whether the target is a texture at fragment
// buffer one where the reflection asks for it.
//
//   * framebuffer fetch: the attachment is cleared to (200, 100, 50, 254) and a
//     full-screen triangle writes gl_LastFragData[0] * 0.5, then a second one
//     in the same pass writes gl_LastFragData[0] + k: what the second reads is
//     what the first wrote.
//   * dFdy: a varying that rises with GL's window y, and red where dFdy says
//     it rises, blue where it falls. Drawn as the drawable is drawn (Metal's
//     rows from the top, the flag 0) and as a texture is (the viewport mirrored,
//     the flag 1); GL's answer is red on both.
//
// Exit 0 with the texels printed, 1 when something could not be made, 2 with
// no GPU to ask or none that reads its colour attachment.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include <cstdio>
#include <cstring>
#include <map>
#include <string>

#include "ios32/glsl_msl.h"

namespace {

constexpr int kSize = 8;

const char* const kVertex =
    "attribute vec4 p;\nattribute vec2 t;\nvarying vec2 v;\nvoid main() { v = t; gl_Position = p; }\n";
// devprobe's fw.gles.shader.framebufferFetch, which an iPhone 5 linked, and
// one that reads the attachment again in a helper, with a uniform.
const char* const kFetchHalf =
    "#extension GL_EXT_shader_framebuffer_fetch : require\nprecision mediump float;\n"
    "void main() { gl_FragColor = gl_LastFragData[0] * 0.5; }\n";
const char* const kFetchAdd =
    "#extension GL_EXT_shader_framebuffer_fetch : require\nprecision mediump float;\n"
    "uniform vec4 k;\nvec4 under() { return gl_LastFragData[0]; }\n"
    "void main() { gl_FragColor = under() + k; }\n";
// v.y rises with GL's window y: the triangle's t is its clip-space y.
const char* const kSlope =
    "#extension GL_OES_standard_derivatives : enable\nprecision mediump float;\nvarying vec2 v;\n"
    "void main() { gl_FragColor = dFdy(v.y) > 0.0 ? vec4(1.0, 0.0, 0.0, 1.0) : vec4(0.0, 0.0, 1.0, 1.0); }\n";

struct Program {
    ios32::GlslProgram t;
    id<MTLRenderPipelineState> state = nil;
};

bool make(id<MTLDevice> dev, const char* fragment, Program* out) {
    out->t = ios32::glslTranslate(kVertex, fragment, {{"p", 0}, {"t", 1}});
    if (!out->t.ok) {
        fprintf(stderr, "translate: %s\n", out->t.error.c_str());
        return false;
    }
    NSError* err = nil;
    id<MTLLibrary> lib = [dev newLibraryWithSource:[NSString stringWithUTF8String:out->t.msl.c_str()]
                                           options:nil
                                             error:&err];
    if (!lib) {
        fprintf(stderr, "compile: %s\n", err.localizedDescription.UTF8String);
        return false;
    }
    MTLRenderPipelineDescriptor* d = [[[MTLRenderPipelineDescriptor alloc] init] autorelease];
    d.vertexFunction = [[lib newFunctionWithName:@"ios32_vs"] autorelease];
    d.fragmentFunction = [[lib newFunctionWithName:@"ios32_fs"] autorelease];
    [lib release];
    MTLVertexDescriptor* vd = [MTLVertexDescriptor vertexDescriptor];
    uint32_t off = 0;
    for (const ios32::GlslAttribute& a : out->t.attributes) {
        vd.attributes[a.index].format = a.components == 2 ? MTLVertexFormatFloat2 : MTLVertexFormatFloat4;
        vd.attributes[a.index].offset = off;
        vd.attributes[a.index].bufferIndex = 1;
        off += 4 * a.components;
    }
    vd.layouts[1].stride = off;
    d.vertexDescriptor = vd;
    d.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
    out->state = [dev newRenderPipelineStateWithDescriptor:d error:&err];
    if (!out->state) {
        fprintf(stderr, "pipeline: %s\n", err.localizedDescription.UTF8String);
        return false;
    }
    return true;
}

// One triangle over the whole target: p, then t = p.xy.
void draw(id<MTLRenderCommandEncoder> enc, const Program& p, const float* uniforms, size_t bytes,
          float target_is_a_texture) {
    const float verts[3][6] = {{-1, -1, 0, 1, -1, -1}, {3, -1, 0, 1, 3, -1}, {-1, 3, 0, 1, -1, 3}};
    [enc setRenderPipelineState:p.state];
    [enc setVertexBytes:verts length:sizeof verts atIndex:1];
    float none[4] = {0, 0, 0, 0};
    const void* u = bytes ? uniforms : none;
    const size_t n = bytes ? bytes : sizeof none;
    [enc setVertexBytes:u length:n atIndex:0];
    [enc setFragmentBytes:u length:n atIndex:0];
    if (p.t.uses_point_coord)
        [enc setFragmentBytes:&target_is_a_texture length:sizeof target_is_a_texture atIndex:1];
    [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
}

id<MTLTexture> target(id<MTLDevice> dev) {
    MTLTextureDescriptor* td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                  width:kSize
                                                                                 height:kSize
                                                                              mipmapped:NO];
    td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    td.storageMode = MTLStorageModeShared;
    return [dev newTextureWithDescriptor:td];
}

void say(const char* what, id<MTLTexture> t, int x, int y) {
    uint8_t px[4] = {0};
    [t getBytes:px bytesPerRow:kSize * 4 fromRegion:MTLRegionMake2D(x, y, 1, 1) mipmapLevel:0];
    printf("%s: %d %d %d %d\n", what, px[0], px[1], px[2], px[3]);
}

}  // namespace

int main() {
    @autoreleasepool {
        id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
        if (!dev) {
            printf("no Metal device\n");
            return 2;
        }
        // Programmable blending: every Apple GPU family, and no Mac family by itself.
        if (![dev supportsFamily:MTLGPUFamilyApple1]) {
            printf("%s does not read its colour attachment\n", dev.name.UTF8String);
            return 2;
        }
        id<MTLCommandQueue> queue = [dev newCommandQueue];
        int failed = 0;

        // dFdy, drawn as the drawable is and as a texture is.
        Program slope;
        if (!make(dev, kSlope, &slope)) {
            failed = 1;
        } else {
            printf("slope takes the target: %d\n", (int)slope.t.uses_point_coord);
            for (int texture = 0; texture < 2; ++texture) {
                id<MTLTexture> t = target(dev);
                MTLRenderPassDescriptor* pass = [MTLRenderPassDescriptor renderPassDescriptor];
                pass.colorAttachments[0].texture = t;
                pass.colorAttachments[0].loadAction = MTLLoadActionClear;
                pass.colorAttachments[0].storeAction = MTLStoreActionStore;
                id<MTLCommandBuffer> cb = [queue commandBuffer];
                id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:pass];
                MTLViewport vp = {0, 0, (double)kSize, (double)kSize, 0, 1};
                // A texture's viewport is mirrored, as applyViewportAndScissor
                // mirrors it, so that its first row is GL's bottom one.
                if (texture) {
                    vp.originY = kSize;
                    vp.height = -(double)kSize;
                    [enc setFrontFacingWinding:MTLWindingClockwise];
                }
                [enc setViewport:vp];
                draw(enc, slope, nullptr, 0, texture ? 1.0f : 0.0f);
                [enc endEncoding];
                [cb commit];
                [cb waitUntilCompleted];
                say(texture ? "dFdy into a texture" : "dFdy into the drawable", t, kSize / 2, kSize / 2);
                [t release];
            }
        }

        // The fetch: cleared, halved, then k added, in one pass.
        Program half, add;
        if (!make(dev, kFetchHalf, &half) || !make(dev, kFetchAdd, &add)) {
            [queue release];
            return 1;
        }
        printf("fetch reads color(0): %d\n", half.t.msl.find("[[color(0)]]") != std::string::npos);
        id<MTLTexture> fetched = target(dev);
        {
            MTLRenderPassDescriptor* pass = [MTLRenderPassDescriptor renderPassDescriptor];
            pass.colorAttachments[0].texture = fetched;
            pass.colorAttachments[0].loadAction = MTLLoadActionClear;
            pass.colorAttachments[0].storeAction = MTLStoreActionStore;
            pass.colorAttachments[0].clearColor = MTLClearColorMake(200 / 255.0, 100 / 255.0, 50 / 255.0, 254 / 255.0);
            id<MTLCommandBuffer> cb = [queue commandBuffer];
            id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:pass];
            draw(enc, half, nullptr, 0, 1.0f);
            float k[4] = {50 / 255.0f, 50 / 255.0f, 50 / 255.0f, 0.0f};
            uint32_t at = 0;
            for (const ios32::GlslUniform& u : add.t.uniforms)
                if (u.name == "k") at = u.offset;
            float block[8] = {0};
            memcpy(reinterpret_cast<uint8_t*>(block) + at, k, sizeof k);
            draw(enc, add, block, add.t.uniform_size ? add.t.uniform_size : sizeof block, 1.0f);
            [enc endEncoding];
            [cb commit];
            [cb waitUntilCompleted];
            if (cb.error) {
                fprintf(stderr, "fetch: %s\n", cb.error.localizedDescription.UTF8String);
                failed = 1;
            }
        }
        say("fetch, halved then k added", fetched, kSize / 2, kSize / 2);
        [fetched release];
        [queue release];
        return failed;
    }
    return 0;
}
