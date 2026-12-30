// Where a file of the jailbreak's is, for what is Swift here: ROOT_PATH is a macro,
// which Swift does not see. Objective-C asks ROOT_PATH_NS itself.
//
// A rootful jailbreak has its files among the system's, a rootless one has them under
// /var/jb, and roothide in a directory that is called something else each time the device
// is jailbroken. Which it is follows from the scheme the package is made for
// (THEOS_PACKAGE_SCHEME, tools/make_addon.sh): Theos's macro asks libroot, and that of
// roothide's Theos is its jbroot().
#pragma once

// roothide's takes the name of rootless.h for a sign of a package nobody has looked at.
#define DISABLE_ROOTLESS_COMPAT_WARNING
#include <rootless.h>

static inline const char *_Nullable PurpleRootPath(const char *_Nonnull path) {
    return ROOT_PATH(path);
}

// Where the bundles of the installed apps are, which is tweak/Makefile's to say: by a
// macro again.
static inline const char *_Nullable PurpleBundlesPath(void) {
    return ROOT_PATH(PURPLE_BUNDLES_IN_THE_ROOT);
}
