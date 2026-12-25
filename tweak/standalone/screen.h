// Whether the screen is off or locked: 1, 0, or -1 when the system does not
// say. The home screen publishes both to whoever asks by name, and Apple
// documents neither, so this is in the add-on's build alone (IOS32_ADDON=1);
// see core/include/ios32/leaving.h for what it is asked for.
#pragma once

#ifdef __cplusplus
extern "C" {
#endif

int StandaloneScreenIsOff(void);

#ifdef __cplusplus
}
#endif
