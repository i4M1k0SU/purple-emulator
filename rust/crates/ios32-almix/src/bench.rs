//! What a render costs, by how many voices play and what they are, and what the alternatives the
//! design passed over would have cost: Accelerate's vDSP for the mixing and the conversions, and a
//! float store made at alBufferData. Ignored by `cargo test`; run with
//!
//! ```text
//! cargo test --release -p ios32-almix -- --ignored --nocapture bench
//! ```
//!
//! Nothing here touches an audio device: every render is called on the test's own thread. vDSP is
//! Apple's, and so are the two benchmarks that measure against it; the one that times renders by
//! voices builds wherever the crate does.

#![expect(unsafe_code, reason = "vDSP's functions, called to be measured, and a voice started with sounds it outlives")]

#[cfg(target_vendor = "apple")]
use crate::kernel::{self, Gains};
use crate::*;
use std::hint::black_box;
use std::ptr::NonNull;
use std::time::Instant;

#[cfg(target_vendor = "apple")]
#[link(name = "Accelerate", kind = "framework")]
unsafe extern "C" {
    fn vDSP_vflt16(a: *const i16, ia: isize, c: *mut f32, ic: isize, n: usize);
    fn vDSP_vsmul(a: *const f32, ia: isize, b: *const f32, c: *mut f32, ic: isize, n: usize);
    fn vDSP_vsma(a: *const f32, ia: isize, b: *const f32, c: *const f32, ic: isize, d: *mut f32, id: isize, n: usize);
    fn vDSP_vrampmul2(
        i0: *const f32,
        i1: *const f32,
        is: isize,
        start: *mut f32,
        step: *const f32,
        o0: *mut f32,
        o1: *mut f32,
        os: isize,
        n: usize,
    );
    fn vDSP_vclr(c: *mut f32, ic: isize, n: usize);
}

const BLOCK: usize = 512;
const OUT: f64 = 48000.0;

struct Setup {
    voices: usize,
    rates: &'static [f32],
    pitches: &'static [f32],
    stereo_every: usize,
    float: bool,
}

fn sine(frames: usize, channels: usize, rate: f32, float: bool) -> Sound {
    let samples: Vec<f32> = (0..frames * channels)
        .map(|i| 0.4 * (2.0 * std::f32::consts::PI * 440.0 * (i / channels) as f32 / rate).sin())
        .collect();
    if float {
        let bytes: Vec<u8> = samples.iter().flat_map(|s| s.to_ne_bytes()).collect();
        Sound::new(SampleKind::F32, Channels::from_count(channels), &bytes, true)
    } else {
        let bytes: Vec<u8> = samples.iter().flat_map(|s| ((s * 32767.0) as i16).to_ne_bytes()).collect();
        Sound::new(SampleKind::I16, Channels::from_count(channels), &bytes, true)
    }
}

/// Nanoseconds a render of BLOCK frames takes, the median of several runs, every voice looping.
fn time_render(s: &Setup) -> f64 {
    let (mut api, r) = crate::new();
    api.set_output_rate(OUT);
    let sounds: Vec<Sound> = (0..s.voices)
        .map(|i| {
            let rate = s.rates[i % s.rates.len()];
            let channels = if s.stereo_every > 0 && i % s.stereo_every == 0 { 2 } else { 1 };
            sine(rate as usize, channels, rate, s.float)
        })
        .collect();
    for (i, snd) in sounds.iter().enumerate() {
        let v = api.claim().unwrap();
        // Spread across the field: every voice at its own pair of equal-power gains.
        let phi = (i as f32 / s.voices.max(1) as f32) * std::f32::consts::FRAC_PI_2;
        api.set_params(
            v,
            VoiceParams {
                left: 0.5 * phi.cos(),
                right: 0.5 * phi.sin(),
                rate: s.pitches[i % s.pitches.len()],
                own_rate: s.rates[i % s.rates.len()],
            },
        );
        let entries = Entries { head: 0, sounds: &[Some(NonNull::from(snd))] };
        // SAFETY: the sounds are not written, and are freed at this function's end, after its last render;
        // none is given back.
        unsafe { api.start(v, entries, Start { play: 1, at: Place::default(), repeat: Repeat::Loop }) };
    }
    let (mut l, mut rr) = (vec![0.0f32; BLOCK], vec![0.0f32; BLOCK]);
    for _ in 0..50 {
        r.render(&mut l, &mut rr);
    }
    let mut runs = Vec::new();
    for _ in 0..7 {
        let t = Instant::now();
        for _ in 0..400 {
            r.render(black_box(&mut l), black_box(&mut rr));
        }
        runs.push(t.elapsed().as_nanos() as f64 / 400.0);
    }
    runs.sort_by(f64::total_cmp);
    runs[3]
}

#[test]
#[ignore = "benchmark: cargo test --release -p ios32-almix -- --ignored --nocapture bench"]
fn bench_render_by_voices() {
    let mixed: &[f32] = &[22050.0, 44100.0, 11025.0, 32000.0, 48000.0];
    let pitches: &[f32] = &[1.0, 0.7, 1.3, 2.0, 0.5, 1.05];
    println!("== render of {BLOCK} frames at {OUT} Hz (one cycle is {:.0} us)", BLOCK as f64 / OUT * 1e6);
    for float in [false, true] {
        for v in [1usize, 8, 32, 64] {
            let ns = time_render(&Setup { voices: v, rates: mixed, pitches, stereo_every: 4, float });
            println!(
                "  {} voices, mixed rates and pitches, a quarter stereo, {}: {:.0} ns a render, {:.0} ns a voice, {:.2}% of a core",
                v,
                if float { "float store" } else { "16-bit store" },
                ns,
                ns / v as f64,
                ns / (BLOCK as f64 / OUT * 1e9) * 100.0
            );
        }
    }
    let cases: &[(&str, &[f32], &[f32])] = &[
        ("all at 48000 and one (no resampling)", &[48000.0], &[1.0]),
        ("all at 44100 and one", &[44100.0], &[1.0]),
        ("all at 22050 and one", &[22050.0], &[1.0]),
        ("all at 44100, pitch 0.01", &[44100.0], &[0.01]),
        ("all at 11025, pitch 8 (step 1.8)", &[11025.0], &[8.0]),
        ("all at 48000, pitch 8 (step 8)", &[48000.0], &[8.0]),
    ];
    for (label, rates, pitches) in cases {
        let ns = time_render(&Setup { voices: 64, rates, pitches, stereo_every: 0, float: false });
        println!(
            "  64 voices, {label}: {:.0} ns a voice, {:.2}% of a core",
            ns / 64.0,
            ns / (BLOCK as f64 / OUT * 1e9) * 100.0
        );
    }
}

#[cfg(target_vendor = "apple")]
#[test]
#[ignore = "benchmark: cargo test --release -p ios32-almix -- --ignored --nocapture bench"]
fn bench_mixing_against_vdsp() {
    let n = BLOCK;
    let src: Vec<f32> = (0..n).map(|i| (i as f32 * 0.01).sin()).collect();
    let (mut l, mut r) = (vec![0.0f32; n], vec![0.0f32; n]);
    let reps = 200_000;
    let t = Instant::now();
    for _ in 0..reps {
        kernel::mix_mono(black_box(&src), &mut l, &mut r, Gains { l: 0.7, r: 0.3, dl: 0.0, dr: 0.0 });
    }
    let ours = t.elapsed().as_nanos() as f64 / reps as f64;
    let t = Instant::now();
    for _ in 0..reps {
        let (gl, gr) = (0.7f32, 0.3f32);
        // SAFETY: every pointer names a live buffer of `n` floats; `l` and `r` are written in place.
        unsafe {
            vDSP_vsma(src.as_ptr(), 1, &gl, l.as_ptr(), 1, l.as_mut_ptr(), 1, n);
            vDSP_vsma(src.as_ptr(), 1, &gr, r.as_ptr(), 1, r.as_mut_ptr(), 1, n);
        }
        black_box(&l);
    }
    let vdsp = t.elapsed().as_nanos() as f64 / reps as f64;
    println!("== a mono run of {n} into both sides, constant gains: ours {ours:.0} ns, vDSP_vsma twice {vdsp:.0} ns");
    let t = Instant::now();
    for _ in 0..reps {
        kernel::mix_stereo(
            black_box(&src),
            black_box(&src),
            &mut l,
            &mut r,
            Gains { l: 0.7, r: 0.3, dl: 1e-4, dr: 1e-4 },
        );
    }
    let ours = t.elapsed().as_nanos() as f64 / reps as f64;
    let mut tmp_l = vec![0.0f32; n];
    let mut tmp_r = vec![0.0f32; n];
    let t = Instant::now();
    for _ in 0..reps {
        let (mut start, step) = (0.7f32, 1e-4f32);
        let one = 1.0f32;
        // SAFETY: as above.
        unsafe {
            vDSP_vrampmul2(
                src.as_ptr(),
                src.as_ptr(),
                1,
                &mut start,
                &step,
                tmp_l.as_mut_ptr(),
                tmp_r.as_mut_ptr(),
                1,
                n,
            );
            vDSP_vsma(tmp_l.as_ptr(), 1, &one, l.as_ptr(), 1, l.as_mut_ptr(), 1, n);
            vDSP_vsma(tmp_r.as_ptr(), 1, &one, r.as_ptr(), 1, r.as_mut_ptr(), 1, n);
        }
        black_box(&l);
    }
    let vdsp = t.elapsed().as_nanos() as f64 / reps as f64;
    println!("== a stereo run of {n}, a ramped gain: ours {ours:.0} ns, vDSP_vrampmul2 and two vDSP_vsma {vdsp:.0} ns");
    let t = Instant::now();
    for _ in 0..reps {
        l.fill(0.0);
        black_box(&l);
    }
    let ours = t.elapsed().as_nanos() as f64 / reps as f64;
    let t = Instant::now();
    for _ in 0..reps {
        // SAFETY: as above.
        unsafe { vDSP_vclr(l.as_mut_ptr(), 1, n) };
        black_box(&l);
    }
    let vdsp = t.elapsed().as_nanos() as f64 / reps as f64;
    println!("== {n} floats cleared: fill {ours:.0} ns, vDSP_vclr {vdsp:.0} ns");
    let t = Instant::now();
    for _ in 0..reps {
        kernel::mix_mono(black_box(&src), &mut l, &mut r, Gains { l: 0.7, r: 0.3, dl: 1e-4, dr: -1e-4 });
    }
    let ours = t.elapsed().as_nanos() as f64 / reps as f64;
    println!("== a mono run of {n} into both sides, ramped gains: ours {ours:.0} ns");
}

#[cfg(target_vendor = "apple")]
#[test]
#[ignore = "benchmark: cargo test --release -p ios32-almix -- --ignored --nocapture bench"]
fn bench_buffer_data() {
    let cases: &[(&str, usize, usize)] = &[
        ("0.1 s mono 16-bit 22050 Hz", 2205, 1),
        ("4096 frames mono 16-bit (a stream's buffer)", 4096, 1),
        ("4096 frames stereo 16-bit", 4096, 2),
        ("1 s stereo 16-bit 44100 Hz", 44100, 2),
    ];
    println!("== alBufferData's copy, microseconds a buffer (the median of 2000)");
    for &(label, frames, channels) in cases {
        let bytes: Vec<u8> = (0..frames * channels * 2).map(|i| (i * 31 % 251) as u8).collect();
        let mut kept = Vec::new();
        let mut copy = Vec::new();
        for _ in 0..2000 {
            let t = Instant::now();
            // Boxed, as the C ABI hands it over.
            kept.push(Box::new(Sound::new(SampleKind::I16, Channels::from_count(channels), black_box(&bytes), true)));
            copy.push(t.elapsed().as_nanos() as f64 / 1000.0);
            if kept.len() > 16 {
                kept.clear();
            }
        }
        copy.sort_by(f64::total_cmp);
        let mut float = Vec::new();
        let mut kept_f: Vec<Vec<f32>> = Vec::new();
        for _ in 0..2000 {
            let t = Instant::now();
            let samples: Vec<i16> = bytes.as_chunks::<2>().0.iter().map(|&b| i16::from_ne_bytes(b)).collect();
            let mut out = vec![0.0f32; samples.len()];
            let scale = 1.0f32 / 32768.0;
            // SAFETY: both buffers hold `samples.len()` elements; vDSP converts and scales in place.
            unsafe {
                vDSP_vflt16(samples.as_ptr(), 1, out.as_mut_ptr(), 1, samples.len());
                vDSP_vsmul(out.as_ptr(), 1, &scale, out.as_mut_ptr(), 1, samples.len());
            }
            kept_f.push(black_box(out));
            float.push(t.elapsed().as_nanos() as f64 / 1000.0);
            if kept_f.len() > 16 {
                kept_f.clear();
            }
        }
        float.sort_by(f64::total_cmp);
        println!("  {label}: kept as 16 bits {:.2} us; made float with vDSP {:.2} us", copy[1000], float[1000]);
    }
}
