#include "decrypt.h"

#include <errno.h>
#include <libkern/OSByteOrder.h>
#include <mach-o/fat.h>
#include <mach-o/loader.h>
#include <mach/mach.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>

// The two kinds of encryption the call knows. An app's binary is of the first,
// which it takes only over a mapping that may be executed, and iOS makes no
// such mapping of a file whose signature it does not take for this process's.
// The second is what a compiled model is encrypted with; it asks for nothing
// but a mapping to read. Which of the two decides only that: the key is found
// by the file, and is the app's either way.
enum { kEncryptedToBeRead = 2 };

// The slice at `base`, whose encrypted range, if it has one, is `at` in the
// file, `size` long, and named so by the command at `command`.
struct StandaloneRange {
    uint64_t base, at, size;
    size_t command;
    uint32_t cputype, cpusubtype;
};

static int encryptedRange(const uint8_t *bytes, size_t size, uint64_t base,
                          struct StandaloneRange *out) {
    struct mach_header head;
    if (base > size || size - base < sizeof head) return 0;
    memcpy(&head, bytes + base, sizeof head);
    if (head.magic != MH_MAGIC || head.cputype != CPU_TYPE_ARM) return 0;
    uint64_t at = base + sizeof head;
    for (uint32_t i = 0; i < head.ncmds; ++i) {
        struct load_command one;
        if (at > size || size - at < sizeof one) return 0;
        memcpy(&one, bytes + at, sizeof one);
        if (one.cmdsize < sizeof one || one.cmdsize > size - at) return 0;
        if (one.cmd == LC_ENCRYPTION_INFO) {
            struct encryption_info_command info;
            if (one.cmdsize < sizeof info) return 0;
            memcpy(&info, bytes + at, sizeof info);
            if (!info.cryptid || !info.cryptsize) return 0;
            out->base = base;
            out->at = base + info.cryptoff;
            out->size = info.cryptsize;
            out->command = (size_t)at;
            out->cputype = (uint32_t)head.cputype;
            out->cpusubtype = (uint32_t)head.cpusubtype;
            return out->at <= size && out->size <= size - out->at;
        }
        at += one.cmdsize;
    }
    return 0;
}

// One range being asked for, on a thread of its own, because the system can
// leave the question unanswered: a thread it does that to waits in the kernel
// and is not to be had back. Everything the thread touches is here, so that it
// can be left behind; whoever of the two is last lets go of it.
struct Asking {
    pthread_mutex_t lock;
    pthread_cond_t moved;
    int holders;
    // Set before the thread starts.
    uint8_t *seen;
    size_t length, lead, size;
    uint32_t cputype, cpusubtype;
    StandaloneRemap remap;
    // Under the lock: how much of `plain` is in, and whether that is all there
    // will be.
    size_t done;
    int over;
    char why[160];
    uint8_t *plain;
};

static void letGo(struct Asking *a) {
    pthread_mutex_lock(&a->lock);
    const int last = --a->holders == 0;
    pthread_mutex_unlock(&a->lock);
    if (!last) return;
    munmap(a->seen, a->length);
    munmap(a->plain, a->size);
    pthread_cond_destroy(&a->moved);
    pthread_mutex_destroy(&a->lock);
    free(a);
}

static void say(struct Asking *a, size_t done, int over) {
    pthread_mutex_lock(&a->lock);
    a->done = done;
    a->over = over;
    pthread_cond_signal(&a->moved);
    pthread_mutex_unlock(&a->lock);
}

static void *ask(void *context) {
    struct Asking *a = (struct Asking *)context;
    size_t done = 0;
    if (a->remap(a->seen, a->length, kEncryptedToBeRead, a->cputype, a->cpusubtype)) {
        snprintf(a->why, sizeof a->why, "the system does not decrypt it: %s", strerror(errno));
        done = a->size;
    }
    // Copied by the kernel, which answers for a page it cannot decrypt; a load
    // of our own would end the process at it.
    while (done < a->size) {
        const size_t left = a->size - done, piece = left < 0x100000 ? left : 0x100000;
        vm_size_t got = 0;
        const kern_return_t kr =
            vm_read_overwrite(mach_task_self(), (vm_address_t)(a->seen + a->lead + done), piece,
                              (vm_address_t)(a->plain + done), &got);
        if (kr != KERN_SUCCESS || got != piece) {
            snprintf(a->why, sizeof a->why, "%#zx bytes in, it could not be decrypted: %s", done,
                     mach_error_string(kr));
            break;
        }
        done += piece;
        if (done < a->size) say(a, done, 0);
    }
    say(a, done, 1);
    letGo(a);
    return NULL;
}

static int decryptRange(int fd, uint8_t *bytes, const struct StandaloneRange *r,
                        StandaloneRemap remap, int patience, char *why, size_t whySize) {
    // The range begins on a page of 4 KiB, which is a quarter of one of these:
    // mapped from the page it is in. What of the slice is before it in that
    // page comes out as noise, and is not read. What is before the slice is
    // another matter: the system knows each page of an app by its place in the
    // slice, and asked for one before the first it never answers, nor for that
    // file again until the one who asked has been ended. A slice of a file of
    // several begins on any page of 4 KiB when it was linked before 2013.
    const uint64_t page = (uint64_t)getpagesize(), low = r->at & ~(page - 1), lead = r->at - low;
    if (low < r->base) {
        snprintf(why, whySize,
                 "the slice at %#llx begins within the page its code begins in, at %#llx",
                 (unsigned long long)r->base, (unsigned long long)low);
        return 0;
    }
    struct Asking *a = (struct Asking *)calloc(1, sizeof *a);
    if (!a) {
        snprintf(why, whySize, "there is no memory to ask with");
        return 0;
    }
    a->length = (size_t)(lead + r->size);
    a->lead = (size_t)lead;
    a->size = (size_t)r->size;
    a->cputype = r->cputype;
    a->cpusubtype = r->cpusubtype;
    a->remap = remap;
    a->holders = 2;
    a->seen = (uint8_t *)mmap(NULL, a->length, PROT_READ, MAP_PRIVATE, fd, (off_t)low);
    a->plain = (uint8_t *)mmap(NULL, a->size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON,
                               -1, 0);
    pthread_mutex_init(&a->lock, NULL);
    pthread_cond_init(&a->moved, NULL);
    pthread_t thread;
    if (a->seen == MAP_FAILED || a->plain == MAP_FAILED ||
        pthread_create(&thread, NULL, ask, a) != 0) {
        snprintf(why, whySize, "it could not be asked for: %s", strerror(errno));
        if (a->seen == MAP_FAILED) a->length = 0;
        if (a->plain == MAP_FAILED) a->size = 0;
        a->holders = 1;
        letGo(a);
        return 0;
    }
    pthread_detach(thread);
    pthread_mutex_lock(&a->lock);
    for (size_t before = 0; !a->over; before = a->done) {
        // As long again for each piece that comes.
        struct timespec until;
        clock_gettime(CLOCK_REALTIME, &until);
        until.tv_sec += patience;
        int late = 0;
        while (!a->over && a->done == before && !late)
            late = pthread_cond_timedwait(&a->moved, &a->lock, &until) == ETIMEDOUT;
        if (late && !a->over && a->done == before) break;
    }
    const int ok = a->over && !a->why[0];
    if (!a->over)
        snprintf(why, whySize, "the system has not answered in %d s", patience);
    else if (!ok)
        snprintf(why, whySize, "%s", a->why);
    pthread_mutex_unlock(&a->lock);
    if (ok) memcpy(bytes + r->at, a->plain, a->size);
    letGo(a);
    return ok;
}

int StandaloneDecrypt(int fd, uint8_t *bytes, size_t size, StandaloneRemap remap, int patience,
                      char *why, size_t whySize) {
    if (whySize) why[0] = 0;
    uint64_t bases[16] = {0};
    uint32_t count = 1;
    struct fat_header fat;
    memset(&fat, 0, sizeof fat);
    if (size >= sizeof fat) memcpy(&fat, bytes, sizeof fat);
    if (OSSwapBigToHostInt32(fat.magic) == FAT_MAGIC) {
        const uint32_t n = OSSwapBigToHostInt32(fat.nfat_arch);
        count = 0;
        for (uint32_t i = 0; i < n && count < 16; ++i) {
            struct fat_arch arch;
            const size_t at = sizeof fat + (size_t)i * sizeof arch;
            if (at > size || size - at < sizeof arch) break;
            memcpy(&arch, bytes + at, sizeof arch);
            bases[count++] = OSSwapBigToHostInt32(arch.offset);
        }
    }
    int readable = 0;
    for (uint32_t i = 0; i < count; ++i) {
        struct StandaloneRange r;
        if (!encryptedRange(bytes, size, bases[i], &r)) continue;
        if (!decryptRange(fd, bytes, &r, remap, patience, why, whySize)) continue;
        const uint32_t none = 0;
        memcpy(bytes + r.command + offsetof(struct encryption_info_command, cryptid), &none,
               sizeof none);
        ++readable;
    }
    return readable;
}
