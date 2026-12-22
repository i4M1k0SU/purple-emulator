//! A buffer's sound: the guest's samples as it gave them, at their own rate, copied once.
//!
//! alBufferData is a copy and nothing more -- no conversion of rate or type, which the mixer does as it
//! reads -- so filling a buffer costs what the framework's does (a fraction of a microsecond for a small
//! one), and a 16-bit sound takes half the memory a float one would and half the memory traffic to mix.
//! Measured both ways (src/bench.rs): keeping 16 bits and widening in the mixing loop costs the mixer
//! nothing it can measure, and a float store made with vDSP at alBufferData costs 2 to 10 microseconds
//! a buffer more. Eight-bit samples stay eight-bit and float ones float.

use std::fmt;

/// How a sample is stored: OpenAL's four core formats and Apple's two float ones.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SampleKind {
    /// Unsigned, 128 the middle.
    U8,
    /// Signed sixteen bits, in the host's order.
    I16,
    /// A float, in the host's order.
    F32,
}

impl SampleKind {
    /// How many bytes a sample of the kind takes.
    #[must_use]
    pub fn bytes(self) -> usize {
        match self {
            SampleKind::U8 => 1,
            SampleKind::I16 => 2,
            SampleKind::F32 => 4,
        }
    }
}

/// How many channels a sound has: a stereo frame is left and right, interleaved.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Channels {
    Mono,
    Stereo,
}

impl Channels {
    /// The channels a count says, as the framework reads it: none or one is mono, two or more stereo.
    #[must_use]
    pub fn from_count(count: usize) -> Self {
        if count >= 2 { Channels::Stereo } else { Channels::Mono }
    }

    /// How many samples a frame holds.
    #[must_use]
    pub fn count(self) -> usize {
        match self {
            Channels::Mono => 1,
            Channels::Stereo => 2,
        }
    }
}

pub(crate) enum Samples {
    U8(Box<[u8]>),
    I16(Box<[i16]>),
    F32(Box<[f32]>),
}

/// One buffer's sound. Made on the API thread, read by the render thread, and freed on the API thread
/// once the render thread can no longer reach it (see `Api::release_sound`).
pub struct Sound {
    pub(crate) samples: Samples,
    pub(crate) channels: Channels,
    /// Whole frames, as the guest's bytes hold them: what the offsets count in.
    pub(crate) frames: usize,
    /// False for a sound nothing of is heard -- the null buffer's, a rate of zero or less -- which a
    /// queue passes over at once, counted processed, its length still in the offsets.
    pub(crate) heard: bool,
}

impl fmt::Debug for Sound {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("Sound")
            .field("kind", &self.kind())
            .field("channels", &self.channels)
            .field("frames", &self.frames)
            .field("heard", &self.heard)
            .finish_non_exhaustive()
    }
}

const I16_SCALE: f32 = 1.0 / 32768.0;
const U8_SCALE: f32 = 1.0 / 128.0;

impl Sound {
    /// The guest's bytes, `channels` interleaved, copied: whole frames only, a part frame at the end left
    /// out as the framework leaves it. Unaligned bytes are fine.
    #[must_use]
    pub fn new(kind: SampleKind, channels: Channels, bytes: &[u8], heard: bool) -> Sound {
        let frame_bytes = channels.count() * kind.bytes();
        let frames = bytes.len() / frame_bytes;
        let whole = bytes.get(..frames * frame_bytes).unwrap_or_default();
        let samples = match kind {
            SampleKind::U8 => Samples::U8(whole.into()),
            SampleKind::I16 => Samples::I16(whole.as_chunks::<2>().0.iter().map(|&b| i16::from_ne_bytes(b)).collect()),
            SampleKind::F32 => Samples::F32(whole.as_chunks::<4>().0.iter().map(|&b| f32::from_ne_bytes(b)).collect()),
        };
        Sound { samples, channels, frames, heard: heard && frames > 0 }
    }

    /// Whole frames, what the offsets count in.
    #[must_use]
    pub fn frames(&self) -> usize {
        self.frames
    }

    /// Mono, or stereo with left and right interleaved.
    #[must_use]
    pub fn channels(&self) -> Channels {
        self.channels
    }

    fn kind(&self) -> SampleKind {
        match self.samples {
            Samples::U8(_) => SampleKind::U8,
            Samples::I16(_) => SampleKind::I16,
            Samples::F32(_) => SampleKind::F32,
        }
    }

    /// Frames `from..from + left.len()` as floats, the left channel (or the only one) into `left` and the
    /// right into `right`, which a mono sound leaves alone. The range is within the sound.
    pub(crate) fn read(&self, from: usize, left: &mut [f32], right: &mut [f32]) {
        let n = left.len();
        let right = right.get_mut(..n).unwrap_or_default();
        match (&self.samples, self.channels) {
            (Samples::I16(s), Channels::Mono) => {
                for (o, &v) in left.iter_mut().zip(s.get(from..from + n).unwrap_or_default()) {
                    *o = f32::from(v) * I16_SCALE;
                }
            }
            (Samples::I16(s), Channels::Stereo) => {
                let s = s.get(from * 2..(from + n) * 2).unwrap_or_default();
                for ((l, r), &[a, b]) in left.iter_mut().zip(right.iter_mut()).zip(s.as_chunks::<2>().0) {
                    *l = f32::from(a) * I16_SCALE;
                    *r = f32::from(b) * I16_SCALE;
                }
            }
            (Samples::U8(s), Channels::Mono) => {
                for (o, &v) in left.iter_mut().zip(s.get(from..from + n).unwrap_or_default()) {
                    *o = (f32::from(v) - 128.0) * U8_SCALE;
                }
            }
            (Samples::U8(s), Channels::Stereo) => {
                let s = s.get(from * 2..(from + n) * 2).unwrap_or_default();
                for ((l, r), &[a, b]) in left.iter_mut().zip(right.iter_mut()).zip(s.as_chunks::<2>().0) {
                    *l = (f32::from(a) - 128.0) * U8_SCALE;
                    *r = (f32::from(b) - 128.0) * U8_SCALE;
                }
            }
            (Samples::F32(s), Channels::Mono) => {
                if let Some(s) = s.get(from..from + n) {
                    left.copy_from_slice(s);
                }
            }
            (Samples::F32(s), Channels::Stereo) => {
                let s = s.get(from * 2..(from + n) * 2).unwrap_or_default();
                for ((l, r), &[a, b]) in left.iter_mut().zip(right.iter_mut()).zip(s.as_chunks::<2>().0) {
                    *l = a;
                    *r = b;
                }
            }
        }
    }

    /// One frame as left and right, a mono one the same on both sides; silence past the end.
    pub(crate) fn frame(&self, i: usize) -> [f32; 2] {
        if i >= self.frames {
            return [0.0; 2];
        }
        let (mut l, mut r) = ([0.0f32], [0.0f32]);
        self.read(i, &mut l, &mut r);
        match self.channels {
            Channels::Mono => [l[0], l[0]],
            Channels::Stereo => [l[0], r[0]],
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_sound_reads_as_floats_in_each_format() {
        let s = Sound::new(SampleKind::I16, Channels::Mono, &[0x00, 0x40, 0x00, 0xC0, 0xFF], true);
        assert_eq!((s.frames, s.channels), (2, Channels::Mono));
        assert_eq!((s.frame(0), s.frame(1), s.frame(2)), ([0.5, 0.5], [-0.5, -0.5], [0.0, 0.0]));
        let s = Sound::new(SampleKind::U8, Channels::Stereo, &[128, 192, 0, 255], true);
        assert_eq!((s.frame(0), s.frame(1)), ([0.0, 0.5], [-1.0, 127.0 / 128.0]));
        let bytes: Vec<u8> = [0.25f32, -0.75].iter().flat_map(|v| v.to_ne_bytes()).collect();
        let s = Sound::new(SampleKind::F32, Channels::Stereo, &bytes, true);
        assert_eq!((s.frames, s.frame(0)), (1, [0.25, -0.75]));
        // Unaligned bytes are copied all the same.
        let raw = [9u8, 0x00, 0x40, 0x00, 0x20];
        let s = Sound::new(SampleKind::I16, Channels::Mono, &raw[1..], true);
        assert_eq!((s.frame(0)[0], s.frame(1)[0]), (0.5, 0.25));
    }

    #[test]
    fn a_sound_with_nothing_whole_in_it_is_not_heard() {
        assert!(!Sound::new(SampleKind::I16, Channels::Stereo, &[1, 2, 3], true).heard);
        assert!(!Sound::new(SampleKind::I16, Channels::Mono, &[1, 2], false).heard);
        assert!(Sound::new(SampleKind::I16, Channels::Mono, &[1, 2], true).heard);
    }

    #[test]
    fn a_count_of_channels_is_read_as_the_framework_reads_it() {
        let read: Vec<Channels> = [0, 1, 2, 3, usize::MAX].into_iter().map(Channels::from_count).collect();
        assert_eq!(read, [Channels::Mono, Channels::Mono, Channels::Stereo, Channels::Stereo, Channels::Stereo]);
    }
}
