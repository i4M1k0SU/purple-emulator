// dyld's answers of the executable's LC_VERSION_MIN_IPHONEOS, called as
// imports.
//
// The meta line looks dyld_get_program_sdk_version up with dlsym, so that a
// system without it still runs every case. These import it and its three
// kin -- libdyld's since iOS 6, declared in no public header -- as code of
// the era that chose an old behaviour or a new one by the SDK did: a system
// that cannot bind one ends the case here, or the run.

#import <Foundation/Foundation.h>
#include <mach-o/dyld.h>
#include <mach-o/loader.h>

#import "devprobe.h"

extern uint32_t dyld_get_program_sdk_version(void);
extern uint32_t dyld_get_program_min_os_version(void);
extern uint32_t dyld_get_sdk_version(const struct mach_header *mh);
extern uint32_t dyld_get_min_os_version(const struct mach_header *mh);
extern const struct mach_header _mh_execute_header;

DP_CASE(dyld_versions_by_import, behaviour) {
    const uint32_t sdk = dyld_get_program_sdk_version();
    const uint32_t minOS = dyld_get_program_min_os_version();
    const uint32_t ownSdk = dyld_get_sdk_version(&_mh_execute_header);
    const uint32_t ownMinOS = dyld_get_min_os_version(&_mh_execute_header);
    const uint32_t firstSdk = dyld_get_sdk_version(_dyld_get_image_header(0));
    DPReport(c, "dyld.versions.byImport", sdk != 0 && sdk == ownSdk, nil,
             DPJObject(@"programSdk", DPJHex32(sdk), @"programMinOS", DPJHex32(minOS),
                       @"sdkOfOwnHeader", DPJHex32(ownSdk), @"minOSOfOwnHeader", DPJHex32(ownMinOS),
                       @"sdkOfImage0", DPJHex32(firstSdk), nil));
}
