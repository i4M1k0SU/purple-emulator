//! Finite-field Diffie-Hellman in the one group CommonCrypto's DH answers for: RFC 3526's 1536-bit MODP
//! group (its group 5), generator 2.
//!
//! A guest that imports `CCDHCreate` and its three companions -- a header Apple never published, and
//! the group as the data symbol `kCCDHRFC3526Group5` -- was answered by CommonCrypto itself, opened and
//! looked up by name. The bridge answers it now (`core/src/bridge/libc_bridge/`), and this is the
//! arithmetic it asks: a public key from a private one, and the secret two keys share. What the bridge
//! hands back is CommonCrypto's, as m32run measures it beside CommonCrypto's own (`m32run --dh`): a
//! public key is the prime's 192 bytes, big-endian, padded with leading zeros; a secret is big-endian
//! with its leading zero bytes left off; a peer's key is read whatever its length, leading zeros
//! dropped, and refused as no number of the field at the prime or past it, and as no key at 0, 1 and
//! p - 1. Where it would have been the private key's 0, which CommonCrypto holds before its first
//! key, the secret is 1, and that is refused too.
//!
//! The private key is the caller's: 192 random bytes from the system, taken when [`private_key_fits`]
//! says they are a number from 2 to p - 2. It is the only secret here, and the arithmetic is written
//! so that how long it takes, and what memory it reads, do not follow it: every exponent is read as
//! 1536 bits whatever its value, a fixed window of four bits at a time, every window multiplied in
//! (by one, in Montgomery form, where its bits are nought), the window's power taken out of the table
//! by reading all sixteen entries under a mask rather than by indexing it, and the Montgomery
//! product's last subtraction chosen by a mask rather than a branch. What is not secret -- the peer's
//! key, the prime, whether the secret came out as 1 -- is compared plainly. What this cannot promise
//! is said where the bridge's answer is described (docs/bridge.md, "C functions").
//!
//! No dependency and no `unsafe`.

#![forbid(unsafe_code)]
#![cfg_attr(
    not(test),
    deny(
        clippy::indexing_slicing,
        clippy::unwrap_used,
        clippy::expect_used,
        clippy::panic,
        clippy::unreachable,
        clippy::arithmetic_side_effects
    )
)]

use std::hint::black_box;
use std::sync::LazyLock;

/// The length in bytes of the group's prime: of a private key as this takes it, of a public key, and
/// the most a shared secret can be.
pub const BYTES: usize = 192;

const LIMBS: usize = BYTES / 8;

/// A number of the field, least significant word first.
type Limbs = [u64; LIMBS];

/// RFC 3526, section 2: 2^1536 - 2^1472 - 1 + 2^64 * ( [2^1406 pi] + 741804 ).
const PRIME: [u8; BYTES] = [
    0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xC9, 0x0F, 0xDA, 0xA2, 0x21, 0x68, 0xC2, 0x34, //
    0xC4, 0xC6, 0x62, 0x8B, 0x80, 0xDC, 0x1C, 0xD1, 0x29, 0x02, 0x4E, 0x08, 0x8A, 0x67, 0xCC, 0x74, //
    0x02, 0x0B, 0xBE, 0xA6, 0x3B, 0x13, 0x9B, 0x22, 0x51, 0x4A, 0x08, 0x79, 0x8E, 0x34, 0x04, 0xDD, //
    0xEF, 0x95, 0x19, 0xB3, 0xCD, 0x3A, 0x43, 0x1B, 0x30, 0x2B, 0x0A, 0x6D, 0xF2, 0x5F, 0x14, 0x37, //
    0x4F, 0xE1, 0x35, 0x6D, 0x6D, 0x51, 0xC2, 0x45, 0xE4, 0x85, 0xB5, 0x76, 0x62, 0x5E, 0x7E, 0xC6, //
    0xF4, 0x4C, 0x42, 0xE9, 0xA6, 0x37, 0xED, 0x6B, 0x0B, 0xFF, 0x5C, 0xB6, 0xF4, 0x06, 0xB7, 0xED, //
    0xEE, 0x38, 0x6B, 0xFB, 0x5A, 0x89, 0x9F, 0xA5, 0xAE, 0x9F, 0x24, 0x11, 0x7C, 0x4B, 0x1F, 0xE6, //
    0x49, 0x28, 0x66, 0x51, 0xEC, 0xE4, 0x5B, 0x3D, 0xC2, 0x00, 0x7C, 0xB8, 0xA1, 0x63, 0xBF, 0x05, //
    0x98, 0xDA, 0x48, 0x36, 0x1C, 0x55, 0xD3, 0x9A, 0x69, 0x16, 0x3F, 0xA8, 0xFD, 0x24, 0xCF, 0x5F, //
    0x83, 0x65, 0x5D, 0x23, 0xDC, 0xA3, 0xAD, 0x96, 0x1C, 0x62, 0xF3, 0x56, 0x20, 0x85, 0x52, 0xBB, //
    0x9E, 0xD5, 0x29, 0x07, 0x70, 0x96, 0x96, 0x6D, 0x67, 0x0C, 0x35, 0x4E, 0x4A, 0xBC, 0x98, 0x04, //
    0xF1, 0x74, 0x6C, 0x08, 0xCA, 0x23, 0x73, 0x27, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, //
];

/// The generator.
const GENERATOR: u64 = 2;

/// The group as the arithmetic reads it: the prime, and what Montgomery multiplication modulo it needs.
struct Group {
    p: Limbs,
    /// -p^-1 modulo 2^64.
    n0: u64,
    /// R^2 mod p, R being 2^1536: what turns a number into Montgomery form.
    r2: Limbs,
    /// R mod p: one, in Montgomery form.
    one: Limbs,
    /// p - 1, the one key besides 0 and 1 that is refused.
    p_minus_1: Limbs,
    /// p - 2, the greatest private key.
    p_minus_2: Limbs,
}

static GROUP: LazyLock<Group> = LazyLock::new(Group::new);

impl Group {
    fn new() -> Self {
        let p = from_bytes(&PRIME);
        let [p0, ..] = p;
        // p0 is odd, so it has an inverse modulo 2^64; each step of Newton's doubles the bits that are
        // right, from the three an odd number's own inverse modulo 8 starts with.
        let mut inverse = p0;
        for _ in 0..6 {
            inverse = inverse.wrapping_mul(2u64.wrapping_sub(p0.wrapping_mul(inverse)));
        }
        // 2^1536 mod p: the prime is above 2^1535, so it is 2^1536 - p, which is -p in 1536 bits.
        let (one, _) = sub(&[0; LIMBS], &p);
        // R^2 mod p, as R mod p doubled 1536 times. None of this is secret.
        let mut r2 = one;
        for _ in 0..BYTES * 8 {
            r2 = double_mod(&r2, &p);
        }
        let (p_minus_1, _) = sub(&p, &small(1));
        let (p_minus_2, _) = sub(&p, &small(2));
        Group { p, n0: inverse.wrapping_neg(), r2, one, p_minus_1, p_minus_2 }
    }
}

/// a + b * c + carry, as its low and high words. It cannot overflow: at most (2^64 - 1) * (2^64 + 1),
/// which is 2^128 - 1.
#[inline(always)]
fn mac(a: u64, b: u64, c: u64, carry: u64) -> (u64, u64) {
    let t = u128::from(b).wrapping_mul(u128::from(c)).wrapping_add(u128::from(a)).wrapping_add(u128::from(carry));
    (t as u64, (t >> 64) as u64)
}

/// a + b + carry, as its low word and the carry out.
#[inline(always)]
fn adc(a: u64, b: u64, carry: u64) -> (u64, u64) {
    let t = u128::from(a).wrapping_add(u128::from(b)).wrapping_add(u128::from(carry));
    (t as u64, (t >> 64) as u64)
}

/// a - b - borrow, as its low word and the borrow out (0 or 1).
#[inline(always)]
fn sbb(a: u64, b: u64, borrow: u64) -> (u64, u64) {
    let t = u128::from(a).wrapping_sub(u128::from(b)).wrapping_sub(u128::from(borrow));
    (t as u64, (t >> 127) as u64)
}

/// a - b in 1536 bits, and the borrow out: 1 where b was the greater.
fn sub(a: &Limbs, b: &Limbs) -> (Limbs, u64) {
    let mut out = [0; LIMBS];
    let mut borrow = 0;
    for ((o, &x), &y) in out.iter_mut().zip(a).zip(b) {
        (*o, borrow) = sbb(x, y, borrow);
    }
    (out, borrow)
}

/// `a` where `bit` is 1 and `b` where it is 0, by a mask: which one does not decide what is read.
#[inline(always)]
fn select(a: &Limbs, b: &Limbs, bit: u64) -> Limbs {
    let mask = black_box(0u64.wrapping_sub(bit));
    let mut out = [0; LIMBS];
    for ((o, &x), &y) in out.iter_mut().zip(a).zip(b) {
        *o = (x & mask) | (y & !mask);
    }
    out
}

/// 2a mod p, for a below p. Only for the group's own constants.
fn double_mod(a: &Limbs, p: &Limbs) -> Limbs {
    let mut doubled = [0; LIMBS];
    let mut carry = 0;
    for (d, &x) in doubled.iter_mut().zip(a) {
        (*d, carry) = adc(x, x, carry);
    }
    let (less, borrow) = sub(&doubled, p);
    select(&less, &doubled, carry | (borrow ^ 1))
}

/// a * b * R^-1 mod p, for a and b below p: Montgomery's product, by the coarsely integrated operand
/// scanning of Koc, Acar and Kaliski. The same words are read and the same instructions run whatever
/// a and b are.
fn mont_mul(a: &Limbs, b: &Limbs, g: &Group) -> Limbs {
    // t is LIMBS words and `t_hi`; each pass adds a * b_i and then m * p, which leaves its lowest word
    // nought, and shifts it down a word. It stays below 2p throughout.
    let mut t: Limbs = [0; LIMBS];
    let mut t_hi = 0u64;
    for &bi in b {
        let mut carry = 0;
        for (tj, &aj) in t.iter_mut().zip(a) {
            (*tj, carry) = mac(*tj, aj, bi, carry);
        }
        let (hi, top) = adc(t_hi, carry, 0);
        let [t0, ..] = t;
        let [p0, ..] = g.p;
        let m = t0.wrapping_mul(g.n0);
        let (_, mut carry) = mac(t0, m, p0, 0);
        let mut shifted: Limbs = [0; LIMBS];
        for ((s, &tj), &pj) in shifted.iter_mut().zip(t.iter().skip(1)).zip(g.p.iter().skip(1)) {
            (*s, carry) = mac(tj, m, pj, carry);
        }
        let (last, out) = adc(hi, carry, 0);
        if let Some(s) = shifted.last_mut() {
            *s = last;
        }
        t = shifted;
        t_hi = top.wrapping_add(out);
    }
    // Below 2p: one subtraction of p at most, taken where t_hi is set or the subtraction does not
    // borrow, and chosen by mask.
    let (less, borrow) = sub(&t, &g.p);
    select(&less, &t, t_hi | (borrow ^ 1))
}

/// The entry of a table of sixteen whose index is `nibble`, read by reading every entry under a mask.
#[inline(always)]
fn entry(table: &[Limbs; 16], nibble: u8) -> Limbs {
    let mut out = [0; LIMBS];
    for (i, row) in (0u8..).zip(table) {
        let d = u64::from(i ^ nibble);
        // 0 where d is nought, all ones otherwise; then the other way round.
        let differs = (d | d.wrapping_neg()) >> 63;
        let mask = black_box(0u64.wrapping_sub(differs ^ 1));
        for (o, &x) in out.iter_mut().zip(row) {
            *o |= x & mask;
        }
    }
    out
}

/// base^exponent mod p, for base below p and a 1536-bit exponent, big-endian. A fixed window of four
/// bits: 1536 squarings and 384 products whatever the exponent.
fn pow(base: &Limbs, exponent: &[u8; BYTES], g: &Group) -> Limbs {
    let b = mont_mul(base, &g.r2, g);
    let mut table = [g.one; 16];
    let mut running = g.one;
    for row in &mut table {
        *row = running;
        running = mont_mul(&running, &b, g);
    }
    let mut acc = g.one;
    for &byte in exponent {
        for nibble in [byte >> 4, byte & 0x0F] {
            for _ in 0..4 {
                acc = mont_mul(&acc, &acc, g);
            }
            acc = mont_mul(&acc, &entry(&table, nibble), g);
        }
    }
    mont_mul(&acc, &small(1), g)
}

fn small(v: u64) -> Limbs {
    let mut out = [0; LIMBS];
    if let Some(low) = out.first_mut() {
        *low = v;
    }
    out
}

fn from_bytes(bytes: &[u8; BYTES]) -> Limbs {
    let mut out = [0; LIMBS];
    for (o, chunk) in out.iter_mut().zip(bytes.rchunks_exact(8)) {
        *o = <[u8; 8]>::try_from(chunk).map_or(0, u64::from_be_bytes);
    }
    out
}

fn to_bytes(limbs: &Limbs) -> [u8; BYTES] {
    let mut out = [0; BYTES];
    for (chunk, limb) in out.rchunks_exact_mut(8).zip(limbs) {
        chunk.copy_from_slice(&limb.to_be_bytes());
    }
    out
}

/// Whether 192 bytes, big-endian, are a private key the group takes: a number from 2 to p - 2. Asked
/// of the system's random bytes, which are taken again where they are not -- one draw in about 2^64.
/// Whatever the bytes, it reads them all and decides by what both subtractions borrowed.
pub fn private_key_fits(candidate: &[u8; BYTES]) -> bool {
    let g = &*GROUP;
    let x = from_bytes(candidate);
    let (_, below_two) = sub(&x, &small(2));
    let (_, past_top) = sub(&g.p_minus_2, &x);
    (below_two | past_top) == 0
}

/// The public key of a private one: 2^x mod p, the prime's 192 bytes, big-endian, leading zeros kept.
pub fn public_key(private_key: &[u8; BYTES]) -> [u8; BYTES] {
    let g = &*GROUP;
    to_bytes(&pow(&small(GENERATOR), private_key, g))
}

/// A shared secret: y^x mod p, big-endian, without its leading zero bytes.
#[derive(Clone, PartialEq, Eq)]
pub struct Secret {
    bytes: [u8; BYTES],
    start: usize,
}

impl Secret {
    /// The secret's bytes: its length is what CommonCrypto says it is.
    pub fn as_bytes(&self) -> &[u8] {
        self.bytes.get(self.start..).unwrap_or_default()
    }
}

impl std::fmt::Debug for Secret {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "Secret({} bytes)", self.as_bytes().len())
    }
}

/// What a peer's key and a private key make.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Shared {
    /// The secret.
    Agreed(Secret),
    /// The peer's key is no number of the field: the prime or past it, however many leading zeros it
    /// is written with.
    PeerTooLarge,
    /// The peer's key is 0, 1 or p - 1, which no key of the group's is.
    PeerRefused,
    /// The secret came out as 1: the private key was nought, as it is until a key is made.
    NoSecret,
}

/// The secret a private key shares with a peer's public key, as `CCDHComputeKey` measures it out.
pub fn shared_secret(private_key: &[u8; BYTES], peer: &[u8]) -> Shared {
    let g = &*GROUP;
    let first = peer.iter().position(|&b| b != 0).unwrap_or(peer.len());
    let significant = peer.get(first..).unwrap_or_default();
    if significant.len() > BYTES {
        return Shared::PeerTooLarge;
    }
    let mut padded = [0u8; BYTES];
    if let Some(tail) = padded.get_mut(BYTES.saturating_sub(significant.len())..) {
        tail.copy_from_slice(significant);
    }
    let y = from_bytes(&padded);
    let (_, below_p) = sub(&y, &g.p);
    if below_p == 0 {
        return Shared::PeerTooLarge;
    }
    if y == small(0) || y == small(1) || y == g.p_minus_1 {
        return Shared::PeerRefused;
    }
    let r = pow(&y, private_key, g);
    if r == small(1) {
        return Shared::NoSecret;
    }
    let bytes = to_bytes(&r);
    let start = bytes.iter().position(|&b| b != 0).unwrap_or(BYTES);
    Shared::Agreed(Secret { bytes, start })
}

#[cfg(test)]
mod tests;
