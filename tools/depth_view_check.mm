// Checks what a plain sampler2D is handed for a depth texture, against the GPU.
//
// metal_gl.mm binds a depth texture under a sampler2D as a view of it with a
// swizzle (depthAsLuminance), into a slot the shader declared texture2d<float>.
// That rests on three things only a device can say, and m32run has no Metal
// device, so they are measured here in the same shapes:
//
//   * a texture view with a swizzle can be made of a Depth32Float_Stencil8
//     render target (the swizzle cannot be the texture's own);
//   * a texture2d<float> reads a depth format, and through that view the
//     answer is (d, d, d, 1) -- GL_OES_depth_texture's luminance;
//   * the texture itself still compares as a depth2d, which is how a
//     sampler2DShadow goes on reading it.
//
// Two quads are drawn into the depth texture, at window depth 0.25 on the left
// half and 0.75 on the right; the rest of the picture is the two reads of it.
//
// Exit 0 with the texels printed, 1 when something could not be made, 2 with
// no GPU to ask.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include <cstdio>

namespace {

NSString* const kSource = @R"(
#include <metal_stdlib>
using namespace metal;
struct V { float4 pos [[position]]; float2 uv; };
struct Draw { float x0, x1, z; };
vertex V vs(uint vid [[vertex_id]], constant Draw& d [[buffer(0)]]) {
    const float2 c[6] = {float2(0, 0), float2(1, 0), float2(0, 1),
                         float2(1, 0), float2(1, 1), float2(0, 1)};
    V o;
    float2 p = float2(mix(d.x0, d.x1, c[vid].x), c[vid].y * 2.0 - 1.0);
    o.pos = float4(p, d.z, 1.0);
    o.uv = float2(p.x * 0.5 + 0.5, 0.5 - p.y * 0.5);
    return o;
}
fragment float4 fs_depth_only(V in [[stage_in]]) { return float4(0.0); }
fragment float4 fs_plain(V in [[stage_in]], texture2d<float> t [[texture(0)]],
                         sampler s [[sampler(0)]]) {
    return t.sample(s, in.uv);
}
fragment float4 fs_shadow(V in [[stage_in]], depth2d<float> t [[texture(0)]]) {
    constexpr sampler cs(compare_func::less_equal, filter::nearest);
    return float4(t.sample_compare(cs, in.uv, 0.5), 0.0, 0.0, 1.0);
}
)";

constexpr int kSize = 8;
constexpr MTLPixelFormat kDepth = MTLPixelFormatDepth32Float_Stencil8;

struct Draw { float x0, x1, z; };

id<MTLRenderPipelineState> pipeline(id<MTLDevice> dev, id<MTLLibrary> lib, NSString* fs,
                                    bool depth) {
    MTLRenderPipelineDescriptor* d = [[[MTLRenderPipelineDescriptor alloc] init] autorelease];
    d.vertexFunction = [[lib newFunctionWithName:@"vs"] autorelease];
    d.fragmentFunction = [[lib newFunctionWithName:fs] autorelease];
    d.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
    if (depth) {
        d.depthAttachmentPixelFormat = kDepth;
        d.stencilAttachmentPixelFormat = kDepth;
    }
    NSError* err = nil;
    id<MTLRenderPipelineState> p = [dev newRenderPipelineStateWithDescriptor:d error:&err];
    if (!p) fprintf(stderr, "pipeline %s: %s\n", fs.UTF8String, err.description.UTF8String);
    return [p autorelease];
}

id<MTLTexture> colour(id<MTLDevice> dev) {
    MTLTextureDescriptor* d =
        [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                           width:kSize
                                                          height:kSize
                                                       mipmapped:NO];
    d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    d.storageMode = MTLStorageModeManaged;
    return [[dev newTextureWithDescriptor:d] autorelease];
}

void say(const char* what, id<MTLTexture> t, int x) {
    uint8_t px[4] = {0, 0, 0, 0};
    [t getBytes:px
        bytesPerRow:4
      fromRegion:MTLRegionMake2D(x, kSize / 2, 1, 1)
     mipmapLevel:0];
    printf("%s: %d %d %d %d\n", what, px[0], px[1], px[2], px[3]);
}

}  // namespace

int main() {
    @autoreleasepool {
        id<MTLDevice> dev = [MTLCreateSystemDefaultDevice() autorelease];
        if (!dev) {
            printf("no Metal device\n");
            return 2;
        }
        NSError* err = nil;
        id<MTLLibrary> lib = [[dev newLibraryWithSource:kSource options:nil error:&err] autorelease];
        if (!lib) {
            fprintf(stderr, "library: %s\n", err.description.UTF8String);
            return 1;
        }
        // The depth texture as makeDepthTexture makes it, and the view as
        // depthAsLuminance makes it.
        MTLTextureDescriptor* dd =
            [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:kDepth
                                                               width:kSize
                                                              height:kSize
                                                           mipmapped:NO];
        dd.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        dd.storageMode = MTLStorageModePrivate;
        id<MTLTexture> depth = [[dev newTextureWithDescriptor:dd] autorelease];
        id<MTLTexture> view = [[depth
            newTextureViewWithPixelFormat:depth.pixelFormat
                              textureType:MTLTextureType2D
                                   levels:NSMakeRange(0, 1)
                                   slices:NSMakeRange(0, 1)
                                  swizzle:MTLTextureSwizzleChannelsMake(
                                              MTLTextureSwizzleRed, MTLTextureSwizzleRed,
                                              MTLTextureSwizzleRed, MTLTextureSwizzleOne)]
            autorelease];
        if (!depth || !view) {
            fprintf(stderr, "the depth texture or its view was not made\n");
            return 1;
        }
        id<MTLTexture> scratch = colour(dev), plain = colour(dev), shadow = colour(dev);
        id<MTLRenderPipelineState> write = pipeline(dev, lib, @"fs_depth_only", true);
        id<MTLRenderPipelineState> read_plain = pipeline(dev, lib, @"fs_plain", false);
        id<MTLRenderPipelineState> read_shadow = pipeline(dev, lib, @"fs_shadow", false);
        if (!write || !read_plain || !read_shadow) return 1;

        id<MTLCommandQueue> queue = [[dev newCommandQueue] autorelease];
        id<MTLCommandBuffer> cmd = [queue commandBuffer];
        {
            MTLRenderPassDescriptor* rp = [MTLRenderPassDescriptor renderPassDescriptor];
            rp.colorAttachments[0].texture = scratch;
            rp.colorAttachments[0].loadAction = MTLLoadActionClear;
            rp.colorAttachments[0].storeAction = MTLStoreActionStore;
            rp.depthAttachment.texture = depth;
            rp.depthAttachment.loadAction = MTLLoadActionClear;
            rp.depthAttachment.clearDepth = 1.0;
            rp.depthAttachment.storeAction = MTLStoreActionStore;
            rp.stencilAttachment.texture = depth;
            rp.stencilAttachment.loadAction = MTLLoadActionClear;
            rp.stencilAttachment.storeAction = MTLStoreActionStore;
            id<MTLRenderCommandEncoder> enc = [cmd renderCommandEncoderWithDescriptor:rp];
            MTLDepthStencilDescriptor* ds = [[[MTLDepthStencilDescriptor alloc] init] autorelease];
            ds.depthCompareFunction = MTLCompareFunctionLess;
            ds.depthWriteEnabled = YES;
            [enc setDepthStencilState:[[dev newDepthStencilStateWithDescriptor:ds] autorelease]];
            [enc setRenderPipelineState:write];
            const Draw halves[2] = {{-1.0f, 0.0f, 0.25f}, {0.0f, 1.0f, 0.75f}};
            for (const Draw& h : halves) {
                [enc setVertexBytes:&h length:sizeof h atIndex:0];
                [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
            }
            [enc endEncoding];
        }
        MTLSamplerDescriptor* sd = [[[MTLSamplerDescriptor alloc] init] autorelease];
        id<MTLSamplerState> nearest = [[dev newSamplerStateWithDescriptor:sd] autorelease];
        const Draw all = {-1.0f, 1.0f, 0.5f};
        for (int pass = 0; pass < 2; ++pass) {
            MTLRenderPassDescriptor* rp = [MTLRenderPassDescriptor renderPassDescriptor];
            rp.colorAttachments[0].texture = pass ? shadow : plain;
            rp.colorAttachments[0].loadAction = MTLLoadActionClear;
            rp.colorAttachments[0].storeAction = MTLStoreActionStore;
            id<MTLRenderCommandEncoder> enc = [cmd renderCommandEncoderWithDescriptor:rp];
            [enc setRenderPipelineState:pass ? read_shadow : read_plain];
            [enc setVertexBytes:&all length:sizeof all atIndex:0];
            [enc setFragmentTexture:pass ? depth : view atIndex:0];
            [enc setFragmentSamplerState:nearest atIndex:0];
            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
            [enc endEncoding];
        }
        id<MTLBlitCommandEncoder> blit = [cmd blitCommandEncoder];
        [blit synchronizeResource:plain];
        [blit synchronizeResource:shadow];
        [blit endEncoding];
        [cmd commit];
        [cmd waitUntilCompleted];
        if (cmd.error) {
            fprintf(stderr, "command buffer: %s\n", cmd.error.description.UTF8String);
            return 1;
        }
        say("a plain sampler, depth 0.25", plain, 1);
        say("a plain sampler, depth 0.75", plain, kSize - 2);
        say("a shadow sampler at 0.5, depth 0.25", shadow, 1);
        say("a shadow sampler at 0.5, depth 0.75", shadow, kSize - 2);
    }
    return 0;
}
