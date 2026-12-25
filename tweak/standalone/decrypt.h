// Reads an app as it was bought. The App Store encrypts the code of an app for
// the account that bought it, and iOS decrypts it, page by page as they are
// touched, on a device that account is signed in to. A 32-bit app is no
// exception: no system since iOS 11 runs one, and iPadOS 16.7 still decrypts
// it (docs/standalone.md, "An app that is still encrypted").
//
// This is not a decryption. It asks the system for its own, by the call dyld
// maps an encrypted library with, and copies what the system then lets this
// process read. Where the system refuses -- another account's app, one whose
// SC_Info is missing -- there is nothing here to go round it with, and the
// bytes are left encrypted.
//
// Apple publishes no way to ask, so this is in the add-on's build alone
// (IOS32_ADDON=1); see AGENTS.md, "APIs Apple does not publish".
#pragma once

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// The call: a range already mapped from a file is from then on what the
// system decrypts of it. mremap_encrypted, or a check's stand-in for it. Called
// on a thread of its own.
typedef int (*StandaloneRemap)(void *at, size_t size, uint32_t cryptid, uint32_t cputype,
                               uint32_t cpusubtype);

// `bytes` is the Mach-O open at `fd`, whole and writable, and the memory's own
// (a private mapping of the file or a copy of it). Every encrypted range of its
// 32-bit ARM slices is replaced by what the system decrypts it to, and that
// slice's cryptid by 0, which is how a slice nobody encrypted reads.
//
// Answers how many slices are now readable that were not. One the system
// refuses is left as it was, and so is one it says nothing of for `patience`
// seconds; `why` says what became of the last of them, and is empty when there
// was none.
int StandaloneDecrypt(int fd, uint8_t *bytes, size_t size, StandaloneRemap remap, int patience,
                      char *why, size_t whySize);

#ifdef __cplusplus
}
#endif
