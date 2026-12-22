// What the audio cases (cases/fw_audio_*.m) share: an
// AudioStreamBasicDescription as JSON.

#pragma once

#import <AudioToolbox/AudioToolbox.h>

#import "fw_common.h"

static inline NSString *FWJASBD(const AudioStreamBasicDescription *a) {
    return DPJObject(@"rate", DPJDouble(a->mSampleRate), @"format", FWJStatus((int32_t)a->mFormatID),
                     @"flags", DPJHex32(a->mFormatFlags), @"bytesPerPacket", DPJUInt(a->mBytesPerPacket),
                     @"framesPerPacket", DPJUInt(a->mFramesPerPacket), @"bytesPerFrame", DPJUInt(a->mBytesPerFrame),
                     @"channels", DPJUInt(a->mChannelsPerFrame), @"bits", DPJUInt(a->mBitsPerChannel), nil);
}
