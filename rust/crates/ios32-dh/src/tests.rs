use super::*;

/// A xorshift's bytes, the same every run.
struct Bytes(u64);

impl Bytes {
    fn next(&mut self) -> u64 {
        self.0 ^= self.0 << 13;
        self.0 ^= self.0 >> 7;
        self.0 ^= self.0 << 17;
        self.0
    }
    fn fill(&mut self, out: &mut [u8]) {
        for b in out {
            *b = (self.next() >> 56) as u8;
        }
    }
    /// A number below p, as bytes.
    fn below_p(&mut self) -> [u8; BYTES] {
        loop {
            let mut v = [0u8; BYTES];
            self.fill(&mut v);
            let (_, borrow) = sub(&from_bytes(&v), &GROUP.p);
            if borrow == 1 {
                return v;
            }
        }
    }
}

/// (a + b) mod p, for a and b below p, the plain way.
fn add_mod(a: &Limbs, b: &Limbs) -> Limbs {
    let mut s = [0; LIMBS];
    let mut carry = 0;
    for ((o, &x), &y) in s.iter_mut().zip(a).zip(b) {
        (*o, carry) = adc(x, y, carry);
    }
    let (less, borrow) = sub(&s, &GROUP.p);
    if carry == 1 || borrow == 0 { less } else { s }
}

/// a * b mod p by doubling and adding, a bit at a time: slow, and nothing like Montgomery's.
fn mul_mod_slow(a: &Limbs, b: &Limbs) -> Limbs {
    let mut acc = small(0);
    for i in (0..BYTES * 8).rev() {
        acc = add_mod(&acc, &acc);
        if (b[i / 64] >> (i % 64)) & 1 == 1 {
            acc = add_mod(&acc, a);
        }
    }
    acc
}

fn pow_slow(base: &Limbs, exponent: u64) -> Limbs {
    let mut acc = small(1);
    for i in (0..64 - exponent.leading_zeros()).rev() {
        acc = mul_mod_slow(&acc, &acc);
        if (exponent >> i) & 1 == 1 {
            acc = mul_mod_slow(&acc, base);
        }
    }
    acc
}

fn exponent_of(v: u64) -> [u8; BYTES] {
    let mut e = [0u8; BYTES];
    e[BYTES - 8..].copy_from_slice(&v.to_be_bytes());
    e
}

#[test]
fn the_prime_is_rfc_3526s_group_5() {
    // Its first and last 64 bits are ones, and its length is 1536 bits.
    assert_eq!(GROUP.p[LIMBS - 1], u64::MAX);
    assert_eq!(GROUP.p[0], u64::MAX);
    assert_eq!(GROUP.p[LIMBS - 2], 0xC90F_DAA2_2168_C234);
    // Montgomery's constant: p * -n0 is 1 modulo 2^64.
    assert_eq!(GROUP.p[0].wrapping_mul(GROUP.n0.wrapping_neg()), 1);
}

#[test]
fn montgomerys_product_is_the_product() {
    let mut rng = Bytes(0x2545_F491_4F6C_DD1D);
    let g = &*GROUP;
    for _ in 0..40 {
        let a = from_bytes(&rng.below_p());
        let b = from_bytes(&rng.below_p());
        let product = mont_mul(&mont_mul(&a, &g.r2, g), &mont_mul(&b, &g.r2, g), g);
        assert_eq!(mont_mul(&product, &small(1), g), mul_mod_slow(&a, &b));
    }
    // The edges: nought, one and p - 1, whose square is one.
    let edges = [small(0), small(1), g.p_minus_1];
    for a in &edges {
        for b in &edges {
            let product = mont_mul(&mont_mul(a, &g.r2, g), &mont_mul(b, &g.r2, g), g);
            assert_eq!(mont_mul(&product, &small(1), g), mul_mod_slow(a, b));
        }
    }
}

#[test]
fn a_power_is_the_power() {
    let mut rng = Bytes(0x9E37_79B9_7F4A_7C15);
    let g = &*GROUP;
    for e in [0u64, 1, 2, 15, 16, 17, 65537, u64::MAX] {
        let y = from_bytes(&rng.below_p());
        assert_eq!(pow(&y, &exponent_of(e), g), pow_slow(&y, e), "exponent {e}");
    }
    for _ in 0..2 {
        let y = from_bytes(&rng.below_p());
        let e = rng.next();
        assert_eq!(pow(&y, &exponent_of(e), g), pow_slow(&y, e));
    }
}

#[test]
fn fermat_holds_for_a_whole_exponent() {
    // The prime is prime: y^(p-1) is 1 and y^p is y, which only a whole 1536-bit exponent reaches.
    let mut rng = Bytes(0x0123_4567_89AB_CDEF);
    let g = &*GROUP;
    for _ in 0..2 {
        let y = from_bytes(&rng.below_p());
        if y == small(0) {
            continue;
        }
        assert_eq!(pow(&y, &to_bytes(&g.p_minus_1), g), small(1));
        assert_eq!(pow(&y, &PRIME, g), y);
    }
}

#[test]
fn two_keys_share_one_secret() {
    let mut rng = Bytes(0xDEAD_BEEF_CAFE_F00D);
    for _ in 0..2 {
        let a = rng.below_p();
        let b = rng.below_p();
        assert!(private_key_fits(&a) && private_key_fits(&b));
        let (pa, pb) = (public_key(&a), public_key(&b));
        let (Shared::Agreed(s1), Shared::Agreed(s2)) = (shared_secret(&a, &pb), shared_secret(&b, &pa)) else {
            panic!("no secret");
        };
        assert_eq!(s1, s2);
        assert!(s1.as_bytes().len() <= BYTES && s1.as_bytes().first() != Some(&0));
    }
    // A peer key of 2 gives back the private key's own public key, which is 2^x.
    let x = rng.below_p();
    let Shared::Agreed(s) = shared_secret(&x, &[2]) else { panic!("no secret") };
    let public = public_key(&x);
    let first = public.iter().position(|&b| b != 0).unwrap();
    assert_eq!(s.as_bytes(), &public[first..]);
}

#[test]
fn a_public_key_keeps_its_leading_zeros_and_a_secret_drops_them() {
    // x = 1: the public key is 2, written out in all 192 bytes.
    let public = public_key(&exponent_of(1));
    assert_eq!(public[..BYTES - 1], [0u8; BYTES - 1]);
    assert_eq!(public[BYTES - 1], 2);
    // ...and the secret with any peer is the peer's key, which here has a zero byte in front.
    let mut peer = [0x5Au8; BYTES];
    peer[0] = 0;
    let Shared::Agreed(s) = shared_secret(&exponent_of(1), &peer) else { panic!("no secret") };
    assert_eq!(s.as_bytes(), &peer[1..]);
}

#[test]
fn a_peer_is_read_as_commoncrypto_reads_it() {
    let x = exponent_of(0x1234_5678);
    let p = PRIME;
    let mut p_minus_1 = p;
    p_minus_1[BYTES - 1] -= 1;
    let mut p_minus_2 = p;
    p_minus_2[BYTES - 1] -= 2;
    assert_eq!(shared_secret(&x, &[]), Shared::PeerRefused);
    assert_eq!(shared_secret(&x, &[0]), Shared::PeerRefused);
    assert_eq!(shared_secret(&x, &[0, 0, 1]), Shared::PeerRefused);
    assert_eq!(shared_secret(&x, &p_minus_1), Shared::PeerRefused);
    assert_eq!(shared_secret(&x, &p), Shared::PeerTooLarge);
    assert_eq!(shared_secret(&x, &[0xFF; BYTES]), Shared::PeerTooLarge);
    let mut longer = vec![0u8; BYTES + 1];
    longer[0] = 1;
    assert_eq!(shared_secret(&x, &longer), Shared::PeerTooLarge);
    assert!(matches!(shared_secret(&x, &p_minus_2), Shared::Agreed(_)));
    // Leading zeros, however many, are nothing.
    let mut padded = vec![0u8; 4096];
    padded[4095] = 2;
    assert_eq!(shared_secret(&x, &padded), shared_secret(&x, &[2]));
    // The private key of nought, which CommonCrypto holds before its first key, makes 1.
    assert_eq!(shared_secret(&[0; BYTES], &[2]), Shared::NoSecret);
}

#[test]
fn a_private_key_is_two_to_p_minus_two() {
    let mut p_minus_2 = PRIME;
    p_minus_2[BYTES - 1] -= 2;
    let mut p_minus_1 = PRIME;
    p_minus_1[BYTES - 1] -= 1;
    assert!(!private_key_fits(&[0; BYTES]));
    assert!(!private_key_fits(&exponent_of(1)));
    assert!(private_key_fits(&exponent_of(2)));
    assert!(private_key_fits(&p_minus_2));
    assert!(!private_key_fits(&p_minus_1));
    assert!(!private_key_fits(&PRIME));
    assert!(!private_key_fits(&[0xFF; BYTES]));
}
