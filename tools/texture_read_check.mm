// Checks that a texture is read back whatever its storage, against the GPU.
//
// glReadPixels and glCopyTexSubImage2D read the framebuffer's texture through
// ios32::readTextureRegion (ios32/metal_texture_read.h). A texture made with
// no storage mode is private on the iOS simulator, and -getBytes: on one does
// not hand back the picture. m32run has no Metal device, so the same function
// is given here:
//
//   * a private RGBA8 texture, 4x3, cleared by a render pass to 7f336699 and
//     then given two texels of another colour by a blit, read whole and as a
//     region of two texels -- which a blit into a shared buffer reads;
//   * a shared texture of the same shape, written by -replaceRegion:, read
//     the same two ways -- which -getBytes: reads, as it did.
//
// Exit 0 with the rows printed, 1 when something could not be made, 2 with
// no GPU to ask.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include <cstdint>
#include <cstdio>

#include "ios32/metal_texture_read.h"

namespace {

constexpr int kW = 4, kH = 3;

id<MTLTexture> texture(id<MTLDevice> dev, MTLStorageMode storage) {
    MTLTextureDescriptor* d =
        [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                           width:kW
                                                          height:kH
                                                       mipmapped:NO];
    d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    d.storageMode = storage;
    return [[dev newTextureWithDescriptor:d] autorelease];
}

void say(const char* which, const char* what, const uint8_t* px, int n) {
    printf("%s, %s:", which, what);
    for (int i = 0; i < n; ++i) printf(" %02x%02x%02x%02x", px[i * 4], px[i * 4 + 1], px[i * 4 + 2], px[i * 4 + 3]);
    printf("\n");
}

void readBoth(const char* which, id<MTLTexture> t, id<MTLCommandQueue> queue) {
    uint8_t all[kH][kW][4] = {};
    if (!ios32::readTextureRegion(t, queue, MTLRegionMake2D(0, 0, kW, kH), all, kW * 4, nullptr)) {
        printf("%s, whole: not read\n", which);
        return;
    }
    char row[16];
    for (int r = 0; r < kH; ++r) {
        snprintf(row, sizeof row, "row %d", r);
        say(which, row, all[r][0], kW);
    }
    uint8_t two[2][4] = {};
    if (!ios32::readTextureRegion(t, queue, MTLRegionMake2D(1, 1, 2, 1), two, 2 * 4, nullptr)) {
        printf("%s, region: not read\n", which);
        return;
    }
    say(which, "region 1,1 2x1", two[0], 2);
}

}  // namespace

int main() {
    @autoreleasepool {
        id<MTLDevice> dev = [MTLCreateSystemDefaultDevice() autorelease];
        if (!dev) {
            printf("no Metal device\n");
            return 2;
        }
        id<MTLCommandQueue> queue = [[dev newCommandQueue] autorelease];
        id<MTLTexture> priv = texture(dev, MTLStorageModePrivate);
        id<MTLTexture> shared = texture(dev, MTLStorageModeShared);
        if (!queue || !priv || !shared) return 1;

        // The private one: a clear, then two texels from a buffer by a blit.
        const uint8_t marks[2][4] = {{0x10, 0x20, 0x30, 0x40}, {0xa0, 0xb0, 0xc0, 0xd0}};
        id<MTLBuffer> from = [[dev newBufferWithBytes:marks
                                               length:sizeof marks
                                              options:MTLResourceStorageModeShared] autorelease];
        id<MTLCommandBuffer> cmd = [queue commandBuffer];
        MTLRenderPassDescriptor* rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = priv;
        rp.colorAttachments[0].loadAction = MTLLoadActionClear;
        rp.colorAttachments[0].clearColor = MTLClearColorMake(0x7f / 255.0, 0x33 / 255.0, 0x66 / 255.0, 0x99 / 255.0);
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        [[cmd renderCommandEncoderWithDescriptor:rp] endEncoding];
        id<MTLBlitCommandEncoder> blit = [cmd blitCommandEncoder];
        [blit copyFromBuffer:from
                   sourceOffset:0
              sourceBytesPerRow:sizeof marks
            sourceBytesPerImage:sizeof marks
                     sourceSize:MTLSizeMake(2, 1, 1)
                      toTexture:priv
               destinationSlice:0
               destinationLevel:0
              destinationOrigin:MTLOriginMake(1, 1, 0)];
        [blit endEncoding];
        [cmd commit];
        [cmd waitUntilCompleted];
        if (cmd.error) {
            fprintf(stderr, "command buffer: %s\n", cmd.error.description.UTF8String);
            return 1;
        }

        // The shared one: the same picture, written by the CPU.
        uint8_t picture[kH][kW][4];
        for (int r = 0; r < kH; ++r)
            for (int c = 0; c < kW; ++c) {
                const uint8_t clear[4] = {0x7f, 0x33, 0x66, 0x99};
                const uint8_t* px = r == 1 && (c == 1 || c == 2) ? marks[c - 1] : clear;
                for (int i = 0; i < 4; ++i) picture[r][c][i] = px[i];
            }
        [shared replaceRegion:MTLRegionMake2D(0, 0, kW, kH) mipmapLevel:0 withBytes:picture bytesPerRow:kW * 4];

        printf("private storage: %s\n", priv.storageMode == MTLStorageModePrivate ? "yes" : "no");
        readBoth("private", priv, queue);
        readBoth("shared", shared, queue);
    }
    return 0;
}
