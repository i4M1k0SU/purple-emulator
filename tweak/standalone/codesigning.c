#include "codesigning.h"
#include "hostroot.h"

#include <dlfcn.h>
#include <errno.h>
#include <pthread.h>
#include <stdbool.h>
#include <sys/syscall.h>
#include <unistd.h>

enum { kStatus = 0, kDebugged = 0x10000000 };

static int kernels(uint32_t *flags) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    return syscall(SYS_csops, getpid(), kStatus, flags, sizeof *flags) == 0 ? 0 : errno;
#pragma clang diagnostic pop
}

// Dopamine's, for a process that is to run what nobody signed. Another jailbreak
// has no such library, or needs none.
static void ask(void) {
    const char *library = PurpleAddonRootPath ? PurpleAddonRootPath("/usr/lib/libjailbreak.dylib") : NULL;
    void *jailbreak = library ? dlopen(library, RTLD_NOW) : NULL;
    int (*allow)(uint64_t, bool) =
        jailbreak ? (int (*)(uint64_t, bool))dlsym(jailbreak, "jbclient_platform_set_process_debugged") : NULL;
    if (allow) allow((uint64_t)getpid(), true);
}

int StandaloneCodeSigning(uint32_t *flags) {
    const int why = kernels(flags);
    if (why || (*flags & kDebugged)) return why;
    static pthread_once_t once = PTHREAD_ONCE_INIT;
    pthread_once(&once, ask);
    return kernels(flags);
}
