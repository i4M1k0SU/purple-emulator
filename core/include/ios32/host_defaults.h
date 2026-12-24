// Where this host keeps its own settings: the launcher's switches, the fault an
// app ended on, the answers the bridge has collected once and keeps.
//
// The launcher's are the process's standard defaults, and a guest's are a file
// of its own (Ios32UserDefaults). In a standalone app (docs/standalone.md) the
// process has the app's identifier and the standard defaults are the app's, so
// the host's go to a domain of their own: in the app's, they would be in every
// -dictionaryRepresentation the app asks for, and in the backup of its saves.
#pragma once

#import <Foundation/Foundation.h>

namespace ios32 {

// The domain a standalone app's host keeps its settings in.
static constexpr const char* kStandaloneHostDomain = "jp.i4m1k0su.ios32.standalone";

inline NSUserDefaults*& hostDefaultsPlace() {
    static NSUserDefaults* place = nil;
    return place;
}

// The host's settings, on any thread.
inline NSUserDefaults* hostDefaults() {
    return hostDefaultsPlace() ?: NSUserDefaults.standardUserDefaults;
}

// Says that this process is a standalone app. Before the first setting is read.
inline void keepHostDefaultsApart() {
    if (hostDefaultsPlace()) return;
    hostDefaultsPlace() = [[NSUserDefaults alloc] initWithSuiteName:@(kStandaloneHostDomain)];
}

}  // namespace ios32
