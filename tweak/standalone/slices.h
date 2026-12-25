// What an executable or a library has code for, by its headers.
#pragma once

#import <Foundation/Foundation.h>

#include <libkern/OSByteOrder.h>
#include <mach-o/fat.h>
#include <mach-o/loader.h>

typedef NS_OPTIONS(NSUInteger, StandaloneCode) {
    StandaloneCodeNone = 0,  // not a Mach-O, or for neither
    StandaloneCodeThirtyTwoBit = 1,
    StandaloneCodeSixtyFourBit = 2,
};

static inline StandaloneCode StandaloneCodeOf(NSString *path) {
    NSFileHandle *file = [NSFileHandle fileHandleForReadingAtPath:path];
    // The headers of every slice are in here: a universal header names twenty
    // bytes a slice, and what is asked is only what it names.
    NSData *head = [file readDataOfLength:4096];
    [file closeFile];
    if (head.length < sizeof(struct mach_header)) return StandaloneCodeNone;
    const uint8_t *bytes = (const uint8_t *)head.bytes;
    const uint32_t magic = *(const uint32_t *)bytes;
    if (magic == MH_MAGIC || magic == MH_MAGIC_64) {
        const cpu_type_t cpu = ((const struct mach_header *)bytes)->cputype;
        return cpu == CPU_TYPE_ARM     ? StandaloneCodeThirtyTwoBit
               : cpu == CPU_TYPE_ARM64 ? StandaloneCodeSixtyFourBit
                                       : StandaloneCodeNone;
    }
    if (OSSwapBigToHostInt32(magic) != FAT_MAGIC) return StandaloneCodeNone;
    const struct fat_arch *arch = (const struct fat_arch *)(bytes + sizeof(struct fat_header));
    const uint32_t count = OSSwapBigToHostInt32(((const struct fat_header *)bytes)->nfat_arch);
    NSUInteger code = StandaloneCodeNone;
    for (uint32_t i = 0; i < count; ++i) {
        if ((const uint8_t *)(arch + i + 1) > bytes + head.length) return StandaloneCodeNone;
        const cpu_type_t cpu = (cpu_type_t)OSSwapBigToHostInt32((uint32_t)arch[i].cputype);
        if (cpu == CPU_TYPE_ARM64) code |= StandaloneCodeSixtyFourBit;
        if (cpu == CPU_TYPE_ARM) code |= StandaloneCodeThirtyTwoBit;
    }
    return (StandaloneCode)code;
}
