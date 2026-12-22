// Whether the guest's sound is kept from the speaker.
//
// A crawl runs app after app for an hour on a machine that may be somewhere a
// sound must not be made, and nothing the simulator offers stops it: the
// launcher's audio session is Playback, which on a phone ignores the silent
// switch as well, and the simulator's own volume does not reach a host
// process's output. The person at the machine had to stop the launcher by
// hand, several times, in the middle of a regression -- and every one of
// those stops ended a session the run then counted as the app's.
//
// So a crawl is silent unless asked otherwise: IOS32_CRAWL, which is what
// tools/compat/crawl.py launches with, mutes; IOS32_MUTE=1 mutes any launch
// and IOS32_MUTE=0 lets a crawl be heard. Only what reaches the speaker is
// taken away. The guest's audio is produced, queued, counted and timed
// exactly as before -- underruns, silent slices and player starts are what
// half the regressions are read from -- and is zeroed or turned down at the
// last step to the host.
#pragma once

#include <cstdlib>
#include <cstring>

namespace ios32 {

inline bool guestAudioMuted() {
    static const bool muted = [] {
        if (const char* v = std::getenv("IOS32_MUTE")) return std::strcmp(v, "0") != 0;
        return std::getenv("IOS32_CRAWL") != nullptr;
    }();
    return muted;
}

}  // namespace ios32
