// Checks the draw a multisample resolve is made with, against the GPU.
//
// metal_gl.mm resolves between two framebuffers whose colour formats or row
// orders differ by drawing one triangle over the destination (copyByDraw),
// with the shader in ios32/metal_resolve_copy.h. m32run has no Metal device,
// so the same shader is given the same pass here -- one colour attachment, no
// depth, nothing loaded -- and what it writes is read back:
//
//   * a BGRA8 source lands in an RGBA8 destination with its channels where
//     they were, not exchanged as a copy of the bytes would leave them;
//   * the plain fragment keeps row y at row y, and the other puts it at row
//     h-1-y, which is the copy between rows counted from the top and rows in
//     GL's order;
//   * a column stays its column either way, and the alpha is carried.
//
// The source is 3 texels by 4: row 0 red, row 3 blue, and in between one texel
// at column 1 of row 1 with four different channels, on black.
//
// Exit 0 with the texels printed, 1 when something could not be made, 2 with
// no GPU to ask.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include <cstdint>
#include <cstdio>

#include "ios32/metal_resolve_copy.h"

namespace {

constexpr int kW = 3, kH = 4;

id<MTLTexture> texture(id<MTLDevice> dev, MTLPixelFormat format) {
    MTLTextureDescriptor* d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format
                                                                                 width:kW
                                                                                height:kH
                                                                             mipmapped:NO];
    d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    d.storageMode = MTLStorageModeManaged;
    return [[dev newTextureWithDescriptor:d] autorelease];
}

// As resolveCopyPipelineFor makes it: the destination's format and nothing else.
id<MTLRenderPipelineState> pipeline(id<MTLDevice> dev, id<MTLLibrary> lib, bool flip) {
    MTLRenderPipelineDescriptor* d = [[[MTLRenderPipelineDescriptor alloc] init] autorelease];
    d.vertexFunction = [[lib newFunctionWithName:@(ios32::kResolveCopyVertex)] autorelease];
    d.fragmentFunction =
        [[lib newFunctionWithName:@(flip ? ios32::kResolveCopyFlipFragment
                                         : ios32::kResolveCopyFragment)] autorelease];
    d.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
    NSError* err = nil;
    id<MTLRenderPipelineState> p = [dev newRenderPipelineStateWithDescriptor:d error:&err];
    if (!p) fprintf(stderr, "pipeline: %s\n", err.description.UTF8String);
    return [p autorelease];
}

void say(const char* which, const char* what, id<MTLTexture> t, int x, int y) {
    uint8_t px[4] = {0, 0, 0, 0};
    [t getBytes:px bytesPerRow:4 fromRegion:MTLRegionMake2D(x, y, 1, 1) mipmapLevel:0];
    printf("%s, %s: %d %d %d %d\n", which, what, px[0], px[1], px[2], px[3]);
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
        id<MTLLibrary> lib = [[dev newLibraryWithSource:@(ios32::kResolveCopyMsl)
                                                options:nil
                                                  error:&err] autorelease];
        if (!lib) {
            fprintf(stderr, "library: %s\n", err.description.UTF8String);
            return 1;
        }
        id<MTLTexture> src = texture(dev, MTLPixelFormatBGRA8Unorm);
        id<MTLTexture> kept = texture(dev, MTLPixelFormatRGBA8Unorm);
        id<MTLTexture> turned = texture(dev, MTLPixelFormatRGBA8Unorm);
        id<MTLRenderPipelineState> plain = pipeline(dev, lib, false);
        id<MTLRenderPipelineState> flip = pipeline(dev, lib, true);
        if (!src || !kept || !turned || !plain || !flip) return 1;

        // In the source's own byte order: blue, green, red, alpha.
        uint8_t bytes[kH][kW][4] = {};
        for (int x = 0; x < kW; ++x) {
            bytes[0][x][2] = 255;       // red
            bytes[0][x][3] = 255;
            bytes[kH - 1][x][0] = 255;  // blue
            bytes[kH - 1][x][3] = 255;
        }
        const uint8_t odd[4] = {30, 20, 10, 40};  // red 10, green 20, blue 30, alpha 40
        for (int i = 0; i < 4; ++i) bytes[1][1][i] = odd[i];
        [src replaceRegion:MTLRegionMake2D(0, 0, kW, kH)
               mipmapLevel:0
                 withBytes:bytes
               bytesPerRow:kW * 4];

        id<MTLCommandQueue> queue = [[dev newCommandQueue] autorelease];
        id<MTLCommandBuffer> cmd = [queue commandBuffer];
        for (int pass = 0; pass < 2; ++pass) {
            // The pass copyByDraw opens.
            MTLRenderPassDescriptor* rp = [MTLRenderPassDescriptor renderPassDescriptor];
            rp.colorAttachments[0].texture = pass ? turned : kept;
            rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
            rp.colorAttachments[0].storeAction = MTLStoreActionStore;
            id<MTLRenderCommandEncoder> enc = [cmd renderCommandEncoderWithDescriptor:rp];
            [enc setRenderPipelineState:pass ? flip : plain];
            [enc setCullMode:MTLCullModeNone];
            [enc setFragmentTexture:src atIndex:0];
            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [enc endEncoding];
        }
        id<MTLBlitCommandEncoder> blit = [cmd blitCommandEncoder];
        [blit synchronizeResource:kept];
        [blit synchronizeResource:turned];
        [blit endEncoding];
        [cmd commit];
        [cmd waitUntilCompleted];
        if (cmd.error) {
            fprintf(stderr, "command buffer: %s\n", cmd.error.description.UTF8String);
            return 1;
        }
        id<MTLTexture> both[2] = {kept, turned};
        const char* names[2] = {"rows kept", "rows turned over"};
        for (int i = 0; i < 2; ++i) {
            say(names[i], "row 0", both[i], 0, 0);
            say(names[i], "row 0, last column", both[i], kW - 1, 0);
            say(names[i], "row 1, column 1", both[i], 1, 1);
            say(names[i], "row 2, column 1", both[i], 1, 2);
            say(names[i], "row 2, column 0", both[i], 0, 2);
            say(names[i], "last row", both[i], 0, kH - 1);
        }
    }
    return 0;
}
