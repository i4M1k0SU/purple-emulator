//! The C ABI of CommonCrypto's Diffie-Hellman as the bridge answers it: `core/include/ios32/rust/dh.h`.
//!
//! The arithmetic is `ios32_dh`'s; the keys, their lifetimes, the system's random bytes and what each
//! of CommonCrypto's four functions returns are the bridge's (`core/src/bridge/libc_bridge/`).

use std::slice;

use ios32_dh::{BYTES, Shared};

/// What `ios32_dh_shared_secret` answers: `IOS32_DH_*`, by their numbers.
#[repr(u32)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Ios32DhShared {
    /// The secret is written, and its length.
    Agreed = 0,
    /// The peer's key is the prime or past it; nothing is written.
    PeerTooLarge = 1,
    /// The peer's key is 0, 1 or p - 1, or there is none; nothing is written.
    PeerRefused = 2,
    /// The secret came out as 1, from the private key of nought; nothing is written.
    NoSecret = 3,
}

const _: () = assert!(
    Ios32DhShared::Agreed as u32 == 0
        && Ios32DhShared::PeerTooLarge as u32 == 1
        && Ios32DhShared::PeerRefused as u32 == 2
        && Ios32DhShared::NoSecret as u32 == 3
);

/// Whether the 192 bytes at `candidate` are a private key the group takes, a number from 2 to p - 2;
/// false for a null pointer.
///
/// # Safety
///
/// `candidate` is null or names 192 bytes that can be read.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_dh_private_key_fits(candidate: *const u8) -> bool {
    if candidate.is_null() {
        return false;
    }
    // SAFETY: not null, so by the contract above it names 192 readable bytes.
    let candidate = unsafe { &*candidate.cast::<[u8; BYTES]>() };
    ios32_dh::private_key_fits(candidate)
}

/// Writes the public key of the private key at `private_key` to the 192 bytes at `public_key`. False,
/// with nothing written, for a null pointer.
///
/// # Safety
///
/// `private_key` is null or names 192 bytes that can be read, `public_key` is null or names 192 bytes
/// that can be written, and the two do not overlap.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_dh_public_key(private_key: *const u8, public_key: *mut u8) -> bool {
    if private_key.is_null() || public_key.is_null() {
        return false;
    }
    // SAFETY: not null, so by the contract above it names 192 readable bytes.
    let private_key = unsafe { &*private_key.cast::<[u8; BYTES]>() };
    // SAFETY: not null, so by the contract above it names 192 writable bytes nothing else touches.
    let public_key = unsafe { &mut *public_key.cast::<[u8; BYTES]>() };
    *public_key = ios32_dh::public_key(private_key);
    true
}

/// The secret the private key at `private_key` shares with the `peer_len` bytes of a peer's public key
/// at `peer`: on `Agreed` it is written to the start of the 192 bytes at `secret` and its length to
/// `*secret_len`, and on anything else neither is touched. A null `peer` is a peer of no bytes, and a
/// null `private_key`, `secret` or `secret_len` is answered `PeerRefused`.
///
/// # Safety
///
/// `private_key` is null or names 192 readable bytes; `peer` is null or names `peer_len` readable
/// bytes; `secret` is null or names 192 writable bytes, and `secret_len` is null or a writable size;
/// none of what is written overlaps what is read.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_dh_shared_secret(
    private_key: *const u8,
    peer: *const u8,
    peer_len: usize,
    secret: *mut u8,
    secret_len: *mut usize,
) -> Ios32DhShared {
    if private_key.is_null() || secret.is_null() || secret_len.is_null() {
        return Ios32DhShared::PeerRefused;
    }
    // SAFETY: not null, so by the contract above it names 192 readable bytes.
    let private_key = unsafe { &*private_key.cast::<[u8; BYTES]>() };
    let peer = if peer.is_null() {
        &[][..]
    } else {
        // SAFETY: not null, so by the contract above it names `peer_len` readable bytes, which
        // nothing writes during the call.
        unsafe { slice::from_raw_parts(peer, peer_len) }
    };
    match ios32_dh::shared_secret(private_key, peer) {
        Shared::Agreed(s) => {
            let bytes = s.as_bytes();
            // SAFETY: not null, so by the contract above it names 192 writable bytes, and a secret
            // is never longer than that.
            let out = unsafe { slice::from_raw_parts_mut(secret, BYTES) };
            if let Some(head) = out.get_mut(..bytes.len()) {
                head.copy_from_slice(bytes);
            }
            // SAFETY: not null, so by the contract above it is a writable size.
            unsafe { *secret_len = bytes.len() };
            Ios32DhShared::Agreed
        }
        Shared::PeerTooLarge => Ios32DhShared::PeerTooLarge,
        Shared::PeerRefused => Ios32DhShared::PeerRefused,
        Shared::NoSecret => Ios32DhShared::NoSecret,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::ptr;

    #[test]
    fn two_keys_agree_through_the_abi() {
        let mut a = [0u8; BYTES];
        let mut b = [0u8; BYTES];
        a[BYTES - 1] = 3;
        b[0] = 0x12;
        b[BYTES - 1] = 0x34;
        // SAFETY: each pointer names a live array of 192 bytes.
        assert!(unsafe { ios32_dh_private_key_fits(a.as_ptr()) && ios32_dh_private_key_fits(b.as_ptr()) });
        let (mut pa, mut pb) = ([0u8; BYTES], [0u8; BYTES]);
        // SAFETY: as above, and the outputs are other arrays.
        assert!(unsafe { ios32_dh_public_key(a.as_ptr(), pa.as_mut_ptr()) });
        // SAFETY: as above.
        assert!(unsafe { ios32_dh_public_key(b.as_ptr(), pb.as_mut_ptr()) });
        assert_eq!(pa, ios32_dh::public_key(&a));
        let (mut s1, mut s2) = ([0xEEu8; BYTES], [0xEEu8; BYTES]);
        let (mut n1, mut n2) = (0usize, 0usize);
        // SAFETY: every pointer names a live buffer of the length the contract asks for.
        let r1 = unsafe { ios32_dh_shared_secret(a.as_ptr(), pb.as_ptr(), BYTES, s1.as_mut_ptr(), &raw mut n1) };
        // SAFETY: as above.
        let r2 = unsafe { ios32_dh_shared_secret(b.as_ptr(), pa.as_ptr(), BYTES, s2.as_mut_ptr(), &raw mut n2) };
        assert_eq!((r1, r2), (Ios32DhShared::Agreed, Ios32DhShared::Agreed));
        assert_eq!((n1, &s1[..n1]), (n2, &s2[..n2]));
        assert!(s1[n1..].iter().all(|&x| x == 0xEE));
    }

    #[test]
    fn a_refusal_writes_nothing() {
        let a = [7u8; BYTES];
        let mut s = [0xEEu8; BYTES];
        let mut n = 99usize;
        // SAFETY: a null peer is allowed by the contract; the rest name live buffers.
        let r = unsafe { ios32_dh_shared_secret(a.as_ptr(), ptr::null(), 0, s.as_mut_ptr(), &raw mut n) };
        assert_eq!((r, n), (Ios32DhShared::PeerRefused, 99));
        let p = [0xFFu8; BYTES];
        // SAFETY: as above.
        let r = unsafe { ios32_dh_shared_secret(a.as_ptr(), p.as_ptr(), BYTES, s.as_mut_ptr(), &raw mut n) };
        assert_eq!((r, n), (Ios32DhShared::PeerTooLarge, 99));
        // SAFETY: the null private key is allowed by the contract.
        let r = unsafe { ios32_dh_shared_secret(ptr::null(), p.as_ptr(), BYTES, s.as_mut_ptr(), &raw mut n) };
        assert_eq!(r, Ios32DhShared::PeerRefused);
        let zero = [0u8; BYTES];
        // SAFETY: as above.
        let r = unsafe { ios32_dh_shared_secret(zero.as_ptr(), [2u8].as_ptr(), 1, s.as_mut_ptr(), &raw mut n) };
        assert_eq!((r, n), (Ios32DhShared::NoSecret, 99));
        assert!(s.iter().all(|&x| x == 0xEE));
        // SAFETY: null pointers are allowed by the contract.
        assert!(!unsafe { ios32_dh_private_key_fits(ptr::null()) });
        // SAFETY: as above.
        assert!(!unsafe { ios32_dh_public_key(a.as_ptr(), ptr::null_mut()) });
    }
}
