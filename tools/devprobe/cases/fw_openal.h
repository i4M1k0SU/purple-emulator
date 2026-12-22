// What the OpenAL cases (cases/fw_openal*.m) share: the audio session, which
// opening a device makes active -- in the default category that stops another
// app's audio, so no case is asked while one plays -- and which a case lets go
// of once its device is closed, the others told.

#pragma once

#import <AVFAudio/AVAudioSession.h>
#import <OpenAL/al.h>
#import <OpenAL/alc.h>

#import "fw_common.h"

// AVFoundation is not linked (its stub of today re-exports AVFAudio, which
// iOS 9 has not): loaded, and the class asked by name.
static inline AVAudioSession *FWALSession(void) {
    DPLoad("/System/Library/Frameworks/AVFoundation.framework/AVFoundation");
    Class cls = NSClassFromString(@"AVAudioSession");
    return cls ? [cls sharedInstance] : nil;
}

// The session let go of, the others told; NO, with *error, where it was not.
static inline BOOL FWALLetGo(NSError **error) {
    return [FWALSession() setActive:NO withOptions:AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation error:error];
}
