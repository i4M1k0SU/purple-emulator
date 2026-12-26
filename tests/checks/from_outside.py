"""What the system hands a standalone app from outside, and what it lets one do that is left.

A URL of the app's, a document it opens, a notification it scheduled: in the
launcher none of it is a guest's, since the launcher is the app the system
knows. A standalone app is the app to the system (docs/standalone.md), so what
comes is the guest's, told the way UIKit told an app of its time.
"""

from __future__ import annotations

import re
import subprocess
import tempfile
from pathlib import Path

from tests.harness import ROOT, check, read_source
from tests.harness import tier  # noqa: E402


def _cut(src: str, start: str, end: str = "\n}\n") -> str:
    """From `start` to the end of what it begins, as the file has it."""
    body = src[src.index(start):]
    return body[:body.index(end) + len(end)]


def _ran(driver: str, *args: str) -> list[str]:
    """What a driver written here says, built over the sources it includes."""
    with tempfile.TemporaryDirectory() as tmp:
        (Path(tmp) / "check.mm").write_text(driver)
        built = subprocess.run(["xcrun", "clang++", "-std=c++20", "-Wall", "-Wextra", "-Werror",
                                "-Wno-unused-function", "-Wno-unused-parameter", "-fno-objc-arc", "-I", str(ROOT), "-framework", "Foundation",
                                "-o", f"{tmp}/check", f"{tmp}/check.mm"], capture_output=True, text=True, timeout=120)
        check("the driver builds", (built.returncode, built.stderr[:1200]), (0, ""))
        return subprocess.run([f"{tmp}/check", *args], capture_output=True, text=True, timeout=60).stdout.splitlines()


@tier("mac")
def check_an_app_that_plays_in_the_background_is_heard_there() -> None:
    """The OpenAL engine stops as the app is left, because the launcher declares
    no background audio and is suspended anyway. A standalone app has the modes
    its own Info.plist declares. One that declares audio went on playing on a
    device, under the categories that are heard with the screen dark."""
    print("\nan app that plays in the background is heard there")
    engine = (ROOT / "core/src/al_engine.mm").read_text()
    said = _ran(_AUDIO_DRIVER.replace("@HEARD@", _cut(engine, "bool heardInTheBackground() {")))
    check("a standalone app that declares it, under a playback category", said, [
        "the app, audio, AVAudioSessionCategoryPlayback: 1",
        "the app, audio, AVAudioSessionCategoryPlayAndRecord: 1",
        "the app, audio, AVAudioSessionCategorySoloAmbient: 0",
        "the app, location, AVAudioSessionCategoryPlayback: 0",
        "the app, nothing, AVAudioSessionCategoryPlayback: 0",
        "the launcher, audio, AVAudioSessionCategoryPlayback: 0",
    ])
    observed = engine[engine.index("void observeTheSystem() {"):]
    observed = observed[:observed.index("\n}\n")]
    check("the engine is told of the background only where it is to stop",
          (observed.count("SystemEvent::kEnteredBackground"),
           len(re.findall(r"!heardInTheBackground\(\)\)\s*queueSystem\(SystemEvent::kEnteredBackground", observed))),
          (2, 2))


_AUDIO_DRIVER = r"""// Written by tests/checks/from_outside.py: whether an app is heard as it is left.
#include <Foundation/Foundation.h>
#include <cstdio>
static NSString* const AVAudioSessionCategoryPlayback = @"AVAudioSessionCategoryPlayback";
static NSString* const AVAudioSessionCategoryPlayAndRecord = @"AVAudioSessionCategoryPlayAndRecord";
static NSArray* g_modes;
static bool g_guest;
static bool processIsTheGuest() { return g_guest; }
@interface AVAudioSession : NSObject
@property(copy) NSString* category;
+ (instancetype)sharedInstance;
@end
@implementation AVAudioSession
+ (instancetype)sharedInstance { static id it = [self new]; return it; }
@end
@interface Bundle : NSObject
@end
@implementation Bundle
+ (instancetype)mainBundle { return [[self new] autorelease]; }
- (id)objectForInfoDictionaryKey:(NSString*)key { return [key isEqualToString:@"UIBackgroundModes"] ? g_modes : nil; }
@end
#define NSBundle Bundle
@HEARD@
int main() {
    @autoreleasepool {
        auto ask = [](bool guest, NSString* mode, NSString* category) {
            g_guest = guest, g_modes = mode ? @[ mode ] : nil;
            AVAudioSession.sharedInstance.category = [@"AVAudioSessionCategory" stringByAppendingString:category];
            printf("%s, %s, %s: %d\n", guest ? "the app" : "the launcher", mode ? mode.UTF8String : "nothing",
                   AVAudioSession.sharedInstance.category.UTF8String, heardInTheBackground());
        };
        ask(true, @"audio", @"Playback");
        ask(true, @"audio", @"PlayAndRecord");
        ask(true, @"audio", @"SoloAmbient");
        ask(true, @"location", @"Playback");
        ask(true, nil, @"Playback");
        ask(false, @"audio", @"Playback");
    }
}
"""
