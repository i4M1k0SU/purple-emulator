// The process's code-signing flags in a standalone app, by which the JIT knows
// whether it may run (core/host/jit_probe.c). The jailbreak has a part in every
// process that answers csops without CS_DEBUGGED, whatever the kernel has, unless
// the program is where apps are installed; the bundle of a standalone app is not
// (docs/standalone.md). So the kernel is asked, and where it has no such flag the
// jailbreak is asked once to have it set. This is in the add-on's build alone
// (IOS32_ADDON=1); see AGENTS.md, "APIs Apple does not publish".
#pragma once

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// Nought and the flags, or the errno.
int StandaloneCodeSigning(uint32_t *flags);

#ifdef __cplusplus
}
#endif
