//! The loops a voice is rendered with: the resampler, which reads a contiguous run of input as floats,
//! and the mixing, which adds what it made into the two output channels under a gain that is constant
//! or a straight line. Each is a run with no branch per sample; what decides a run's length (a
//! buffer's end, a ramp's end) is the caller's.
//!
//! The mixing, the ramps and the widening are written for the compiler to vectorise, and it does: the
//! library as linked (after its link-time optimisation) mixes with NEON's `fmul.4s` and `fadd.4s` and
//! widens 16-bit samples four at a time (read with objdump; the crate's own object before that step is
//! scalar, the vectoriser running at the link). The resampler is NEON by hand: it needs a gather.
//!
//! Positions are fixed point, 32 bits of frame and 32 of fraction: a run's positions are exact, so a
//! loop wraps on its sample and an offset is the frame the mixer is on, however long a sound plays.
//!
//! A render runs with denormals flushed to zero ([`FlushToZero`]), which this module sets and puts back.

#![expect(
    unsafe_code,
    reason = "NEON's loads and stores into a run `resample` has bounded, and the floating-point control register"
)]

/// Denormals flushed to zero while this lives, as a mixer's tails and ramps would otherwise make them;
/// the floating-point control register put back as it was when it is dropped.
#[must_use = "the mode is put back when this is dropped"]
pub(crate) struct FlushToZero {
    #[cfg(target_arch = "aarch64")]
    fpcr: u64,
}

impl FlushToZero {
    #[cfg(target_arch = "aarch64")]
    pub(crate) fn new() -> Self {
        let fpcr: u64;
        // SAFETY: reading and writing FPCR touches no memory (hence `nomem`) and nothing but this thread's
        // floating-point mode, which `drop` puts back before the render returns. The compiler does not
        // model that mode, so it may move a floating-point operation across these writes or fold one at
        // compile time; with FZ that can change only whether a result too small to be normal is flushed
        // to zero -- never any other value, and nothing the program relies on -- so either order means
        // the same program. (A rounding mode would not be so; only FZ is touched.)
        unsafe {
            std::arch::asm!("mrs {0}, fpcr", out(reg) fpcr, options(nomem, nostack, preserves_flags));
            std::arch::asm!("msr fpcr, {0}", in(reg) fpcr | (1 << 24), options(nomem, nostack, preserves_flags));
        }
        FlushToZero { fpcr }
    }

    #[cfg(not(target_arch = "aarch64"))]
    pub(crate) fn new() -> Self {
        FlushToZero {}
    }
}

#[cfg(target_arch = "aarch64")]
impl Drop for FlushToZero {
    fn drop(&mut self) {
        // SAFETY: as in `new`: the thread's own mode, as it was.
        unsafe { std::arch::asm!("msr fpcr, {0}", in(reg) self.fpcr, options(nomem, nostack, preserves_flags)) };
    }
}

/// One frame in the positions' fixed point.
pub(crate) const ONE: u64 = 1 << 32;
const FRACTION: u64 = ONE - 1;
const FRACTION_SCALE: f32 = 1.0 / 4_294_967_296.0;

/// The position `p` frames on, `step` frames a sample, the step itself moving by `dstep` a sample.
pub(crate) fn advance(p: u64, step: u64, dstep: i64, samples: usize) -> u64 {
    let n = samples as u64;
    let ramp = (n.saturating_sub(1) * n / 2).cast_signed();
    p.wrapping_add(step * n).wrapping_add_signed(dstep.wrapping_mul(ramp))
}

/// Catmull-Rom's cubic through four samples at `t` between the middle two: the tangents at y1 and y2
/// are half the differences of their neighbours, so a run of samples that is a line stays one and a
/// sine of a sixth of the rate comes back within -50 dB.
#[inline(always)]
fn cubic(y0: f32, y1: f32, y2: f32, y3: f32, t: f32) -> f32 {
    let c1 = 0.5 * (y2 - y0);
    let c2 = y0 - 2.5 * y1 + 2.0 * y2 - 0.5 * y3;
    let c3 = 0.5 * (y3 - y0) + 1.5 * (y1 - y2);
    ((c3 * t + c2) * t + c1) * t + y1
}

/// The four samples from `i`, or silence where there are not four (which `resample` sees to).
#[inline(always)]
fn taps(input: &[f32], i: usize) -> [f32; 4] {
    input.get(i..i + 4).and_then(|s| <[f32; 4]>::try_from(s).ok()).unwrap_or([0.0; 4])
}

/// `out.len()` samples resampled from `input`, where the first is at `p` -- the frame `p >> 32` of the
/// input counted from `input[1]`, so that `input[0]` is the one before it -- and each next `step` on,
/// the step moving by `dstep` each sample. False, with nothing written, if the run would read past the
/// input: the caller sizes it so it does not.
pub(crate) fn resample(input: &[f32], p: u64, step: u64, dstep: i64, out: &mut [f32]) -> bool {
    let Some(last) = out.len().checked_sub(1) else { return true };
    let end = advance(p, step, dstep, last + 1).wrapping_sub(step.wrapping_add_signed(dstep * last as i64));
    // The last sample's position, and the last tap it reads.
    if ((end >> 32) as usize).saturating_add(3) >= input.len()
        || (dstep < 0 && step < dstep.unsigned_abs() * last as u64)
    {
        return false;
    }
    if step == ONE && dstep == 0 && p & FRACTION == 0 {
        let at = (p >> 32) as usize + 1;
        if let Some(src) = input.get(at..at + out.len()) {
            out.copy_from_slice(src);
            return true;
        }
        return false;
    }
    #[cfg(target_arch = "aarch64")]
    // SAFETY: NEON is always there on aarch64; and the check above holds the last sample's last tap,
    // `(end >> 32) + 3`, inside `input`, and refuses a step that would turn negative within the run.
    unsafe {
        resample_cubic(input, p, step, dstep, out);
    }
    #[cfg(not(target_arch = "aarch64"))]
    resample_cubic(input, p, step, dstep, out);
    true
}

#[cfg(not(target_arch = "aarch64"))]
fn resample_cubic(input: &[f32], mut p: u64, mut step: u64, dstep: i64, out: &mut [f32]) {
    for o in out.iter_mut() {
        let i = (p >> 32) as usize;
        let t = (p & FRACTION) as f32 * FRACTION_SCALE;
        let [y0, y1, y2, y3] = taps(input, i);
        *o = cubic(y0, y1, y2, y3, t);
        p = p.wrapping_add(step);
        step = step.wrapping_add_signed(dstep);
    }
}

/// The same, four samples at a time with NEON: each sample's four taps are four floats in a row, loaded
/// as one vector, and the four vectors turned so that each tap is a vector of the four samples', which
/// the cubic is then worked out on lane by lane. NEON has no gather; this is the load it has.
///
/// # Safety
///
/// NEON is there, as it always is on aarch64; the last sample's last tap, its frame plus three, is inside
/// `input`; and the step stays non-negative over the run, so that the positions only grow and every
/// sample's taps are inside `input` too. `resample` checks the last two before it calls this.
#[cfg(target_arch = "aarch64")]
#[target_feature(enable = "neon")]
unsafe fn resample_cubic(input: &[f32], mut p: u64, mut step: u64, dstep: i64, out: &mut [f32]) {
    use std::arch::aarch64::*;
    let (quads, rest) = out.as_chunks_mut::<4>();
    let base = input.as_ptr();
    for quad in quads.iter_mut() {
        let mut at = [0usize; 4];
        let mut t = [0.0f32; 4];
        for (a, tt) in at.iter_mut().zip(t.iter_mut()) {
            *a = (p >> 32) as usize;
            *tt = (p & FRACTION) as f32 * FRACTION_SCALE;
            p = p.wrapping_add(step);
            step = step.wrapping_add_signed(dstep);
        }
        // SAFETY: by this function's contract the last sample's last tap is inside `input` and the
        // positions only grow, so every `at + 3` is inside it too.
        let [r0, r1, r2, r3] = unsafe {
            [
                vld1q_f32(base.add(at[0])),
                vld1q_f32(base.add(at[1])),
                vld1q_f32(base.add(at[2])),
                vld1q_f32(base.add(at[3])),
            ]
        };
        // Turned: y0 is every sample's first tap, and so on.
        let a = vtrn1q_f32(r0, r1);
        let b = vtrn2q_f32(r0, r1);
        let c = vtrn1q_f32(r2, r3);
        let d = vtrn2q_f32(r2, r3);
        let y0 = vreinterpretq_f32_f64(vtrn1q_f64(vreinterpretq_f64_f32(a), vreinterpretq_f64_f32(c)));
        let y1 = vreinterpretq_f32_f64(vtrn1q_f64(vreinterpretq_f64_f32(b), vreinterpretq_f64_f32(d)));
        let y2 = vreinterpretq_f32_f64(vtrn2q_f64(vreinterpretq_f64_f32(a), vreinterpretq_f64_f32(c)));
        let y3 = vreinterpretq_f32_f64(vtrn2q_f64(vreinterpretq_f64_f32(b), vreinterpretq_f64_f32(d)));
        // SAFETY: `t` is four floats.
        let tv = unsafe { vld1q_f32(t.as_ptr()) };
        let half = vdupq_n_f32(0.5);
        let c1 = vmulq_f32(half, vsubq_f32(y2, y0));
        // y0 - 2.5 y1 + 2 y2 - 0.5 y3
        let c2 = vfmsq_n_f32(vfmaq_n_f32(vfmsq_n_f32(y0, y1, 2.5), y2, 2.0), y3, 0.5);
        // 0.5 (y3 - y0) + 1.5 (y1 - y2)
        let c3 = vfmaq_n_f32(vmulq_f32(half, vsubq_f32(y3, y0)), vsubq_f32(y1, y2), 1.5);
        let v = vfmaq_f32(y1, vfmaq_f32(c1, vfmaq_f32(c2, c3, tv), tv), tv);
        // SAFETY: `quad` is four floats.
        unsafe { vst1q_f32(quad.as_mut_ptr(), v) };
    }
    for o in rest.iter_mut() {
        let i = (p >> 32) as usize;
        let t = (p & FRACTION) as f32 * FRACTION_SCALE;
        let [y0, y1, y2, y3] = taps(input, i);
        *o = cubic(y0, y1, y2, y3, t);
        p = p.wrapping_add(step);
        step = step.wrapping_add_signed(dstep);
    }
}

/// The plain cubic, one sample at a time, for the tests to hold the NEON one to.
#[cfg(test)]
pub(crate) fn resample_scalar(input: &[f32], mut p: u64, mut step: u64, dstep: i64, out: &mut [f32]) {
    for o in out.iter_mut() {
        let i = (p >> 32) as usize;
        let t = (p & FRACTION) as f32 * FRACTION_SCALE;
        let taps = &input[i..i + 4];
        *o = cubic(taps[0], taps[1], taps[2], taps[3], t);
        p = p.wrapping_add(step);
        step = step.wrapping_add_signed(dstep);
    }
}

/// A mono run added to both sides: the left at `gl` and the right at `gr`, each moving by `dl` and `dr`
/// a sample (a ramp) or not.
pub(crate) fn mix_mono(src: &[f32], left: &mut [f32], right: &mut [f32], gains: Gains) {
    let Gains { l: gl, r: gr, dl, dr } = gains;
    if dl == 0.0 && dr == 0.0 {
        for ((l, r), &s) in left.iter_mut().zip(right.iter_mut()).zip(src) {
            *l += gl * s;
            *r += gr * s;
        }
    } else {
        ramp_add(src, left, gl, dl);
        ramp_add(src, right, gr, dr);
    }
}

/// `out` plus `src` times a gain from `g` by `d` a sample. Four lanes, each its own gain moving by four
/// steps, so that the loop is a vector multiply-add a quad: a gain counted up sample by sample is a chain
/// from one to the next and is not vectorised (measured: eight times slower than this).
fn ramp_add(src: &[f32], out: &mut [f32], g: f32, d: f32) {
    let n = src.len().min(out.len());
    let (src, out) = (src.get(..n).unwrap_or_default(), out.get_mut(..n).unwrap_or_default());
    let (sq, sr) = src.as_chunks::<4>();
    let (oq, or) = out.as_chunks_mut::<4>();
    let mut lanes = [g, g + d, g + 2.0 * d, g + 3.0 * d];
    let step = 4.0 * d;
    for (o, s) in oq.iter_mut().zip(sq) {
        for ((o, lane), &s) in o.iter_mut().zip(lanes.iter_mut()).zip(s) {
            *o += *lane * s;
            *lane += step;
        }
    }
    let mut gain = lanes[0];
    for (o, &s) in or.iter_mut().zip(sr) {
        *o += gain * s;
        gain += d;
    }
}

/// A stereo run, each side to its own: the left at `gl`, the right at `gr`.
pub(crate) fn mix_stereo(src_l: &[f32], src_r: &[f32], left: &mut [f32], right: &mut [f32], gains: Gains) {
    let Gains { l: gl, r: gr, dl, dr } = gains;
    if dl == 0.0 && dr == 0.0 {
        for (l, &s) in left.iter_mut().zip(src_l) {
            *l += gl * s;
        }
        for (r, &s) in right.iter_mut().zip(src_r) {
            *r += gr * s;
        }
    } else {
        ramp_add(src_l, left, gl, dl);
        ramp_add(src_r, right, gr, dr);
    }
}

/// The two sides' gains at a run's first sample, and how much each moves a sample.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub(crate) struct Gains {
    pub(crate) l: f32,
    pub(crate) r: f32,
    pub(crate) dl: f32,
    pub(crate) dr: f32,
}

/// The output times a gain that is constant or a straight line from `g` by `d` a sample.
pub(crate) fn scale(out: &mut [f32], g: f32, d: f32) {
    if d == 0.0 {
        if g != 1.0 {
            for o in out.iter_mut() {
                *o *= g;
            }
        }
    } else {
        let (oq, or) = out.as_chunks_mut::<4>();
        let mut lanes = [g, g + d, g + 2.0 * d, g + 3.0 * d];
        let step = 4.0 * d;
        for o in oq.iter_mut() {
            for (o, lane) in o.iter_mut().zip(lanes.iter_mut()) {
                *o *= *lane;
                *lane += step;
            }
        }
        let mut gain = lanes[0];
        for o in or.iter_mut() {
            *o *= gain;
            gain += d;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_run_at_one_with_no_fraction_is_the_input_itself() {
        let input: Vec<f32> = (0..20).map(|i| i as f32).collect();
        let mut out = [0.0f32; 8];
        assert!(resample(&input, 3 * ONE, ONE, 0, &mut out));
        assert_eq!(out, [4.0, 5.0, 6.0, 7.0, 8.0, 9.0, 10.0, 11.0]);
    }

    #[test]
    fn the_cubic_passes_through_its_samples_and_keeps_a_line_a_line() {
        let input: Vec<f32> = (0..64).map(|i| 2.0 * i as f32 - 7.0).collect();
        let mut out = vec![0.0f32; 40];
        assert!(resample(&input, ONE / 3, ONE * 5 / 4, 0, &mut out));
        for (j, &o) in out.iter().enumerate() {
            let x = 1.0 + (1.0 / 3.0 + j as f64 * 1.25);
            assert!((o as f64 - (2.0 * x - 7.0)).abs() < 1e-3, "{j}: {o}");
        }
        let mut at = [0.0f32; 5];
        assert!(resample(&input, 0, ONE, 0, &mut at[..1]));
        assert_eq!(at[0], input[1]);
    }

    #[test]
    fn the_neon_cubic_is_the_scalar_one() {
        let input: Vec<f32> = (0..4000).map(|i| ((i as f32) * 0.37).sin()).collect();
        for &(p, step, dstep) in
            &[(0u64, ONE / 3, 0i64), (ONE / 7, ONE * 13 / 7, 0), (5, ONE / 2, 1 << 20), (0, ONE * 3, -(1 << 18))]
        {
            for n in [1usize, 3, 4, 5, 255, 256] {
                let mut a = vec![0.0f32; n];
                let mut b = vec![0.0f32; n];
                assert!(resample(&input, p, step, dstep, &mut a));
                resample_scalar(&input, p, step, dstep, &mut b);
                // The same arithmetic, fused or not: within a few units in the last place.
                for (x, y) in a.iter().zip(&b) {
                    assert!((x - y).abs() <= 4.0 * f32::EPSILON, "p {p} step {step} dstep {dstep} n {n}: {x} {y}");
                }
            }
        }
    }

    #[test]
    fn a_run_that_would_read_past_its_input_is_refused() {
        let input = [0.0f32; 10];
        let mut out = [0.0f32; 8];
        assert!(!resample(&input, 0, ONE, 0, &mut out));
        assert!(resample(&input, 0, ONE, 0, &mut out[..6]));
        assert!(resample(&input, ONE / 2, ONE, 0, &mut out[..7]));
        assert!(!resample(&input, ONE / 2, ONE, 0, &mut out[..8]));
    }

    #[test]
    fn a_sine_resampled_is_within_fifty_decibels_of_the_sine() {
        // 1 kHz at 22050 Hz read at 48 kHz: the error of the cubic against the sine itself.
        let input: Vec<f32> =
            (-1..30000).map(|i| (2.0 * std::f64::consts::PI * 1000.0 * i as f64 / 22050.0).sin() as f32).collect();
        let step = ((22050.0 / 48000.0) * ONE as f64) as u64;
        let mut out = vec![0.0f32; 48000];
        assert!(resample(&input, 0, step, 0, &mut out));
        let (mut err, mut sig) = (0.0f64, 0.0f64);
        for (j, &o) in out.iter().enumerate() {
            let want = (2.0 * std::f64::consts::PI * 1000.0 * j as f64 / 48000.0).sin();
            err += (o as f64 - want).powi(2);
            sig += want * want;
        }
        let db = 10.0 * (err / sig).log10();
        assert!(db < -50.0, "{db} dB");
    }

    #[test]
    fn a_ramp_is_a_straight_line_from_its_first_gain() {
        let src = [1.0f32; 5];
        let (mut l, mut r) = ([0.0f32; 5], [0.0f32; 5]);
        mix_mono(&src, &mut l, &mut r, Gains { l: 1.0, r: 0.0, dl: -0.25, dr: 0.25 });
        assert_eq!(l, [1.0, 0.75, 0.5, 0.25, 0.0]);
        assert_eq!(r, [0.0, 0.25, 0.5, 0.75, 1.0]);
        let (mut l, mut r) = ([0.5f32; 2], [0.0f32; 2]);
        mix_stereo(&[1.0, 2.0], &[3.0, 4.0], &mut l, &mut r, Gains { l: 1.0, r: 0.5, dl: 0.0, dr: 0.0 });
        assert_eq!((l, r), ([1.5, 2.5], [1.5, 2.0]));
    }

    #[test]
    fn advance_is_the_sum_of_the_steps() {
        let (mut p, mut s) = (12345u64, ONE / 3);
        for _ in 0..1000 {
            p += s;
            s = s.wrapping_add_signed(-1000);
        }
        assert_eq!(advance(12345, ONE / 3, -1000, 1000), p);
    }
}
