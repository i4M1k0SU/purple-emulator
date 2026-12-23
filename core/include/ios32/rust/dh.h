// The Rust core's C ABI: the arithmetic of CommonCrypto's Diffie-Hellman as
// the libc bridge answers it (rust/crates/ios32-dh), in RFC 3526's 1536-bit
// MODP group, generator 2. The keys, the random bytes and what each of
// CCDHCreate, CCDHGenerateKey, CCDHComputeKey and CCDHRelease returns are the
// bridge's (core/src/bridge/libc_bridge/).
#pragma once

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

// The length in bytes of the group's prime: of a private key, of a public key,
// and the most a shared secret can be.
#define IOS32_DH_BYTES 192

#ifdef __cplusplus
extern "C" {
#endif

// What ios32_dh_shared_secret answers.
enum {
    // The secret is written, and its length.
    IOS32_DH_AGREED = 0,
    // The peer's key is the prime or past it: no number of the field.
    IOS32_DH_PEER_TOO_LARGE = 1,
    // The peer's key is 0, 1 or p - 1, or a pointer was null.
    IOS32_DH_PEER_REFUSED = 2,
    // The secret came out as 1: the private key was nought.
    IOS32_DH_NO_SECRET = 3,
};

// Whether the IOS32_DH_BYTES bytes at `candidate`, big-endian, are a private
// key the group takes: a number from 2 to p - 2. False for a null pointer. It
// reads every byte and does not branch on them.
bool ios32_dh_private_key_fits(const uint8_t* candidate);

// Writes 2^x mod p for the private key x at `private_key` to the
// IOS32_DH_BYTES bytes at `public_key`, big-endian, leading zeros kept. False,
// with nothing written, for a null pointer.
bool ios32_dh_public_key(const uint8_t* private_key, uint8_t* public_key);

// The secret y^x mod p for the private key x at `private_key` and the peer's
// key y, the `peer_len` bytes at `peer` read big-endian whatever their length.
// On IOS32_DH_AGREED it is written to the start of the IOS32_DH_BYTES bytes at
// `secret` without its leading zero bytes, and that length to `*secret_len`;
// on anything else neither is touched. A null `peer` is a key of no bytes.
uint32_t ios32_dh_shared_secret(const uint8_t* private_key, const uint8_t* peer, size_t peer_len,
                                uint8_t* secret, size_t* secret_len);

#ifdef __cplusplus
}  // extern "C"
#endif
