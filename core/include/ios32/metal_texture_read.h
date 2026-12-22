// Reading a texture's pixels back to the CPU, whatever storage it has.
//
// -[MTLTexture getBytes:] reads only a texture whose storage the CPU shares.
// A texture made without a storage mode gets the device's default, and that
// is not the same everywhere: shared on a phone, private in the iOS simulator,
// whose textures live where the Mac's GPU keeps them. Asked of a private
// texture, getBytes is a misuse Metal does not stop outside its validation
// layer, and what it hands back is not the picture: every glReadPixels a
// measuring app made on the simulator came back as zeroes, a clear's colour
// included, and so would a glCopyTexSubImage2D's source.
//
// A texture the CPU shares is read as it was, in the one call. Any other is
// copied by a blit into a buffer the CPU shares, on a command buffer of its
// own that is waited for, and read from there: the way Metal's documentation
// gives for a private texture. The caller has already waited for the work
// that drew into it (see flushCommands), so the blit is the only thing in the
// queue it waits behind.
//
// Here rather than in metal_gl.mm so that the macOS tool that asks a GPU what
// it does (tools/texture_read_check.mm) runs the same code.
#pragma once

#ifdef __OBJC__
#import <Metal/Metal.h>

#include <cstring>

namespace ios32 {

// `region` of level 0 of `src` into `out`, rows `bytes_per_row` apart, as
// getBytes would write them. False, with `out` left alone, when the copy
// could not be made.
//
// `before_commit` is given the blit's command buffer in front of its commit,
// where there is one to give it: the renderer's is noteGpuTimeOf, because
// the launcher's GPU readout counts every buffer the renderer commits, and a
// read back is the renderer's work like any other (ios32/gpu_time.h). The
// GPU check has no renderer and gives none.
inline bool readTextureRegion(id<MTLTexture> src, id<MTLCommandQueue> queue, MTLRegion region,
                              void* out, NSUInteger bytes_per_row,
                              void (*before_commit)(id<MTLCommandBuffer>)) {
    if (!src || !out || !region.size.width || !region.size.height) return false;
    if (src.storageMode == MTLStorageModeShared) {
        [src getBytes:out bytesPerRow:bytes_per_row fromRegion:region mipmapLevel:0];
        return true;
    }
    if (!queue) return false;
    const NSUInteger length = bytes_per_row * region.size.height;
    id<MTLBuffer> staging = [src.device newBufferWithLength:length
                                                    options:MTLResourceStorageModeShared];
    if (!staging) return false;
    id<MTLCommandBuffer> cmd = [queue commandBuffer];
    id<MTLBlitCommandEncoder> blit = [cmd blitCommandEncoder];
    [blit copyFromTexture:src
                     sourceSlice:0
                     sourceLevel:0
                    sourceOrigin:region.origin
                      sourceSize:region.size
                        toBuffer:staging
               destinationOffset:0
          destinationBytesPerRow:bytes_per_row
        destinationBytesPerImage:length];
    [blit endEncoding];
    if (before_commit) before_commit(cmd);
    [cmd commit];
    [cmd waitUntilCompleted];
    const bool read = cmd.status == MTLCommandBufferStatusCompleted;
    if (read) memcpy(out, staging.contents, length);
    [staging release];
    return read;
}

}  // namespace ios32
#endif
