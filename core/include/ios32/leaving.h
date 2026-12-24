// An app that is left: which ones a phone ended there, and how a standalone
// app (docs/standalone.md) tells being left from the screen going dark.
//
// Until iOS 4 an app that was left was over. It was told
// -applicationWillTerminate:, and that is where an app of the time saves. From
// iOS 4 an app goes to the background and may be brought back, but not one
// built before it, nor one that asks for the old way with
// UIApplicationExitsOnSuspend: those are ended as they were. Kept in the
// background instead, such an app is told nothing, the system takes the process
// away when it wants the memory, and what was played since the start is gone.
#pragma once

namespace ios32 {

// `linked_sdk` is guestLinkedSdk's answer: 0 for an app that does not say, as
// one built before there was a place to say it. `told_of_background`: its
// delegate has -applicationDidEnterBackground:, which nothing built before iOS
// 4 knew of.
inline bool phoneEndedItWhenLeft(bool exits_on_suspend, double linked_sdk, bool told_of_background) {
    return exits_on_suspend || (linked_sdk < 4.0 && !told_of_background);
}

enum class Left { Unsure, Stays, Ends };

// Turning the screen off is not leaving: the app was still there when it came
// on again. Today's iOS tells an app the same of both, that it is in the
// background, so the screen is asked (`screen_off`: 1, 0, or -1 for no answer),
// and for a moment, since nothing promises it is dark by the time the app is
// told. `seconds` have gone by since then.
inline Left whetherItWasLeft(double seconds, bool in_background, int screen_off) {
    if (!in_background || screen_off != 0) return Left::Stays;
    return seconds < 1.0 ? Left::Unsure : Left::Ends;
}

}  // namespace ios32
