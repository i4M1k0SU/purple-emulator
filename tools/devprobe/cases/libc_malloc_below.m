// What lies in front of a large malloc block: how many bytes just below it
// can be read, one mapping after another, and how many can be written.
//
// A program that indexes a table with a small negative number reads there.
// Eight blocks of each size are held together; a line is
// libc.malloc.below.<size>, readable/writable KB for each block, no
// more than 16 MB looked at.

#import <Foundation/Foundation.h>
#include <mach/mach.h>
#include <stdio.h>
#include <stdlib.h>

#import "devprobe.h"

static unsigned below(uintptr_t at, vm_prot_t want) {
    const uintptr_t from = at;
    while (from - at < 16u << 20 && at) {
        vm_address_t address = at - 1;
        vm_size_t size = 0;
        vm_region_basic_info_data_64_t info;
        mach_msg_type_number_t count = VM_REGION_BASIC_INFO_COUNT_64;
        mach_port_t object = MACH_PORT_NULL;
        if (vm_region_64(mach_task_self(), &address, &size, VM_REGION_BASIC_INFO_64, (vm_region_info_t)&info, &count,
                         &object) != KERN_SUCCESS)
            break;
        if (address > at - 1 || (info.protection & want) != want) break;
        at = address;
    }
    const uintptr_t bytes = from - at;
    return (unsigned)((bytes > 16u << 20 ? 16u << 20 : bytes) >> 10);
}

DP_CASE(libc_malloc_below, behaviour) {
    static const size_t sizes[] = {15361, 20480, 65536, 262144, 1048576};
    for (unsigned s = 0; s < sizeof sizes / sizeof *sizes; s++) {
        void *held[8];
        for (int i = 0; i < 8; i++) held[i] = malloc(sizes[s]);
        NSMutableString *said = [NSMutableString string];
        for (int i = 0; i < 8; i++) {
            const uintptr_t at = (uintptr_t)held[i];
            [said appendFormat:@"%s%u/%u", i ? " " : "", below(at, VM_PROT_READ), below(at, VM_PROT_READ | VM_PROT_WRITE)];
        }
        for (int i = 0; i < 8; i++) free(held[i]);
        char name[64];
        snprintf(name, sizeof name, "libc.malloc.below:%zu", sizes[s]);
        DPReport(c, name, YES, nil, DPJStr(said));
    }
}
