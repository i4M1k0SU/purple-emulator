// The same for the host, which Xcode builds once for every kind of jailbreak and
// without Theos: the program that loads it hands it PurpleRootPath
// (tweak/standalone/Start.swift). Null until then, and in a build without the add-on
// there is none (IOS32_ADDON=1). What it answers stands until it is asked again.
#pragma once

#ifdef __cplusplus
extern "C" {
#endif

__attribute__((visibility("default"))) extern const char *(*PurpleAddonRootPath)(const char *path);

#ifdef __cplusplus
}
#endif
