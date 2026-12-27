// Where this host keeps its own settings: the launcher's switches, the fault an
// app ended on, the answers the bridge has collected once and keeps.
//
// The launcher's are the process's standard defaults, and a guest's are a file
// of its own (Ios32UserDefaults). In a standalone app (docs/standalone.md) the
// process has the app's identifier and the standard defaults are the app's, so
// the host's go to a domain of their own: in the app's, they would be in every
// -dictionaryRepresentation the app asks for, and in the backup of its saves.
//
// Those have no launcher to be set in. The add-on's page in the Settings app
// (tweak/settings) sets them for every standalone app at once, in the add-on's
// domain, and what the host's own domain does not have is read there.
#pragma once

#import <Foundation/Foundation.h>

namespace ios32 {

// The domain a standalone app's host keeps its settings in.
static constexpr const char* kStandaloneHostDomain = "jp.i4m1k0su.ios32.standalone";
// The one the Settings app writes, and no app does.
static constexpr const char* kAddonDomain = "jp.i4m1k0su.purple-addon";

inline NSUserDefaults*& hostDefaultsPlace() {
    static NSUserDefaults* place = nil;
    return place;
}

// The host's settings, on any thread.
inline NSUserDefaults* hostDefaults() {
    return hostDefaultsPlace() ?: NSUserDefaults.standardUserDefaults;
}

// Says that this process is a standalone app. Before the first setting is read.
inline void keepHostDefaultsApart(NSString* own = @(kStandaloneHostDomain),
                                  NSString* shared = @(kAddonDomain)) {
    if (hostDefaultsPlace()) return;
    hostDefaultsPlace() = [[NSUserDefaults alloc] initWithSuiteName:own];
    [hostDefaultsPlace() addSuiteNamed:shared];
}

// Whether this process is a standalone app: to the system it is the guest
// itself, and what the system keeps by an app's identifier is the guest's.
inline bool processIsTheGuest() { return hostDefaultsPlace() != nil; }

// Whether the system may ask the person, in the guest's name, for what `purpose`
// has the words to ask in. Without the words it does not refuse: it ends the
// process.
inline bool systemMayAsk(NSString* purpose) {
    if (!processIsTheGuest()) return false;
    CFDictionaryRef info = CFBundleGetInfoDictionary(CFBundleGetMainBundle());
    id words = info ? (id)CFDictionaryGetValue(info, (const void*)purpose) : nil;
    return [words isKindOfClass:[NSString class]] && [(NSString*)words length] > 0;
}

// Whether what the guest buys is bought: the person's own switch for it, on the
// add-on's page. Where the process is the launcher's there is nothing to buy from.
inline bool purchasesReachTheStore() {
    return processIsTheGuest() && [hostDefaults() boolForKey:@"addon.purchases"];
}

}  // namespace ios32
