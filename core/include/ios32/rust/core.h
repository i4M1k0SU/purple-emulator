// The Rust core's C ABI: what every part of it shares.
//
// rust/crates/ios32-core is the one static library the Rust workspace makes,
// libios32_core.a, and the headers in this directory are its C ABI, written by
// hand: one header a part, every function named ios32_ and declared here
// exactly as its `#[unsafe(no_mangle)] pub extern "C" fn` is written there. A
// check holds the two lists to each other by name. No function declared here
// throws, and none unwinds: the library aborts on a panic.
#pragma once

#include <stdint.h>

// What ios32_rust_abi_version answers for the library these headers describe.
// It goes up whenever a function declared in this directory changes what it
// takes or returns.
#define IOS32_RUST_ABI_VERSION 7u

#ifdef __cplusplus
extern "C" {
#endif

// The version of this ABI the linked library was built with.
uint32_t ios32_rust_abi_version(void);

#ifdef __cplusplus
}  // extern "C"
#endif
