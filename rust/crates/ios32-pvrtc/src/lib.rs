//! PVRTC1 decoded to RGBA8.
//!
//! Metal makes a PVRTC texture only square and a power of two on a side, and the iPhone OS driver made
//! one of any power-of-two shape: a guest's 64x16 strip is a valid texture that Metal cannot be handed.
//! Such a texture is decoded here and uploaded as RGBA8.
//!
//! A level is a grid of 64-bit blocks, each standing for 4x4 texels at 4bpp and 8x4 at 2bpp. A block
//! holds 32 bits of modulation, then a mode bit and two colours, A and B. Neither colour belongs to the
//! block's own texels: each is one sample of a low-resolution image, placed at the block's centre, and
//! the two images are scaled up bilinearly -- wrapping at the edges -- before the modulation picks,
//! texel by texel, a point between them.
//!
//! The blocks are stored in Morton order, the block row's bits in the even places. A level that is not
//! square in blocks interleaves only as many bits as its shorter side has, and what is left of the
//! longer side's index goes above them as it is.
//!
//! This is the decoder that was C++ in `core/include/ios32/pvrtc_decode.h`, moved, and it answers what
//! that one answered bit for bit: the two were held to each other while both stood, and what they
//! answered is the record `pvrtc_check frozen` holds this one to. No dependency and no `unsafe`.
//!
//! What GL hands over -- a format's number and two signed sizes -- is made into a [`Level`] or refused
//! at the door, and past it a format is a [`Format`] and a side an unsigned power of two.

#![forbid(unsafe_code)]
#![cfg_attr(
    not(test),
    deny(clippy::indexing_slicing, clippy::unwrap_used, clippy::expect_used, clippy::panic, clippy::unreachable)
)]
#![deny(clippy::wildcard_enum_match_arm)]

/// The four formats of IMG_texture_compression_pvrtc, by their GL numbers.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u32)]
pub enum Format {
    /// `GL_COMPRESSED_RGB_PVRTC_4BPPV1_IMG`
    Rgb4 = 0x8C00,
    /// `GL_COMPRESSED_RGB_PVRTC_2BPPV1_IMG`
    Rgb2 = 0x8C01,
    /// `GL_COMPRESSED_RGBA_PVRTC_4BPPV1_IMG`
    Rgba4 = 0x8C02,
    /// `GL_COMPRESSED_RGBA_PVRTC_2BPPV1_IMG`
    Rgba2 = 0x8C03,
}

/// How many bits a texel takes, which is how wide a block is: 4x4 texels at four, 8x4 at two.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Depth {
    Four,
    Two,
}

impl Depth {
    pub const fn bits(self) -> usize {
        match self {
            Depth::Four => 4,
            Depth::Two => 2,
        }
    }

    /// A block is `1 << block_shift` texels wide, and four high at either depth.
    const fn block_shift(self) -> u32 {
        match self {
            Depth::Four => 2,
            Depth::Two => 3,
        }
    }
}

impl Format {
    pub const fn depth(self) -> Depth {
        match self {
            Format::Rgb4 | Format::Rgba4 => Depth::Four,
            Format::Rgb2 | Format::Rgba2 => Depth::Two,
        }
    }

    /// Whether the blocks' alpha is kept. The RGB formats come out opaque whatever the blocks say.
    pub const fn has_alpha(self) -> bool {
        match self {
            Format::Rgba4 | Format::Rgba2 => true,
            Format::Rgb4 | Format::Rgb2 => false,
        }
    }

    /// The bytes a level of `width` by `height` texels occupies: never fewer than two blocks each way.
    const fn level_bytes(self, width: usize, height: usize) -> usize {
        let least_width = 2 << self.depth().block_shift();
        max(width, least_width) * max(height, 8) * self.depth().bits() / 8
    }
}

const fn max(a: usize, b: usize) -> usize {
    if a > b { a } else { b }
}

impl TryFrom<u32> for Format {
    type Error = Refused;

    fn try_from(number: u32) -> Result<Format, Refused> {
        match number {
            0x8C00 => Ok(Format::Rgb4),
            0x8C01 => Ok(Format::Rgb2),
            0x8C02 => Ok(Format::Rgba4),
            0x8C03 => Ok(Format::Rgba2),
            _ => Err(Refused::Format),
        }
    }
}

/// Why a level was not decoded. Nothing is written to the output in any of these cases.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Refused {
    /// The format is not one of the four.
    Format,
    /// A side is not a positive power of two.
    Size,
    /// The data is shorter than `level_bytes` says the level is.
    ShortData,
    /// The output has no room for width x height texels of four bytes.
    ShortOutput,
}

/// A refusal in words, and an error as the standard library has them: two traits of `core`'s
/// implemented, which calls nothing outside the crate.
impl core::fmt::Display for Refused {
    fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
        f.write_str(match self {
            Refused::Format => "the format is not one of the four PVRTC1 formats",
            Refused::Size => "a side is not a positive power of two",
            Refused::ShortData => "the data is shorter than the level",
            Refused::ShortOutput => "the output has no room for the level",
        })
    }
}

impl core::error::Error for Refused {}

/// A size as GL gives it, a signed number, as the count it is. None for one that is not positive.
fn positive(size: i32) -> Option<usize> {
    usize::try_from(size).ok().filter(|size| *size != 0)
}

/// The bytes one mip level of a PVRTC1 texture occupies, as IMG_texture_compression_pvrtc gives them:
/// never fewer than two blocks each way, 8x8 texels at 4bpp and 16x8 at 2bpp. None for a format that
/// is not one of the four or a size that is not positive.
pub fn level_bytes(format: u32, width: i32, height: i32) -> Option<usize> {
    let format = Format::try_from(format).ok()?;
    Some(format.level_bytes(positive(width)?, positive(height)?))
}

/// Decodes one mip level into the first width x height x 4 bytes of `rgba`: RGBA8, tightly packed, top
/// row first as the data has it. The RGB formats come out with an alpha of 255 whatever the blocks say.
/// A refusal leaves `rgba` as it was.
pub fn decode(format: u32, width: i32, height: i32, data: &[u8], rgba: &mut [u8]) -> Result<(), Refused> {
    Level::new(format, width, height)?.decode(data, rgba)
}

/// One mip level that can be decoded: one of the four formats, and each side a power of two.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Level {
    format: Format,
    width: usize,
    height: usize,
}

/// Two modulation bits as eighths of the way from A to B.
const WEIGHTS: [i32; 4] = [0, 3, 5, 8];
/// The same in a 4bpp block's punch-through mode: one of the two middle values is half way and has no
/// alpha.
const PUNCH_WEIGHTS: [i32; 4] = [0, 4, 4, 8];

/// One block, unpacked: five bits a colour channel and four of alpha, both colours.
#[derive(Clone, Copy, Default)]
struct Block {
    a: [i32; 4],
    b: [i32; 4],
    modulation: u32,
    flag: bool,
}

impl Block {
    /// A block as the data has it: the modulation, then the word of the mode and the colours, each
    /// little-endian, as the guest and every host are.
    fn unpack(bytes: &[u8; 8]) -> Block {
        let [m0, m1, m2, m3, c0, c1, c2, c3] = *bytes;
        let colours = u32::from_le_bytes([c0, c1, c2, c3]);
        let (a, b) = unpack_colours(colours);
        Block { a, b, modulation: u32::from_le_bytes([m0, m1, m2, m3]), flag: colours & 1 != 0 }
    }

    /// What a 2bpp block stores for one of its texels. A block in its direct mode has one bit for
    /// each. One in its interpolated mode has two bits for every other texel, a checkerboard, and two
    /// of its 32 bits are not modulation: bit 0 says whether the missing texels are made from one
    /// direction only, and then bit 20 says which. The texels those two bits belonged to get their
    /// high bit twice.
    #[inline]
    fn stored_weight2(&self, lx: usize, ly: usize) -> i32 {
        if !self.flag {
            return if (self.modulation >> (ly * 8 + lx)) & 1 != 0 { 8 } else { 0 };
        }
        let mut m = self.modulation;
        if m & 1 != 0 {
            m = if m & (1 << 21) != 0 { m | (1 << 20) } else { m & !(1 << 20) };
        }
        m = if m & 2 != 0 { m | 1 } else { m & !1 };
        two_bits(&WEIGHTS, m >> (2 * (ly * 4 + lx / 2)))
    }
}

/// The weight the low two bits of `modulation` pick.
#[inline]
#[allow(clippy::indexing_slicing)] // Two bits index four weights.
fn two_bits(weights: &[i32; 4], modulation: u32) -> i32 {
    weights[(modulation & 3) as usize]
}

/// The two colours of a block's second word. Each is 555 opaque or 4443 with alpha, said by its top
/// bit; colour A gives its lowest bit up to the mode flag and so has a bit less of blue.
fn unpack_colours(c: u32) -> ([i32; 4], [i32; 4]) {
    let a = if c & 0x8000 != 0 {
        [(c >> 10) & 31, (c >> 5) & 31, (c & 0x1e) | ((c & 0x1e) >> 4), 15]
    } else {
        [
            ((c & 0xf00) >> 7) | ((c & 0xf00) >> 11),
            ((c & 0xf0) >> 3) | ((c & 0xf0) >> 7),
            ((c & 0xe) << 1) | ((c & 0xe) >> 2),
            (c & 0x7000) >> 11,
        ]
    };
    let b = if c & 0x8000_0000 != 0 {
        [(c >> 26) & 31, (c >> 21) & 31, (c >> 16) & 31, 15]
    } else {
        [
            ((c & 0xf00_0000) >> 23) | ((c & 0xf00_0000) >> 27),
            ((c & 0xf0_0000) >> 19) | ((c & 0xf0_0000) >> 23),
            ((c & 0xf_0000) >> 15) | ((c & 0xf_0000) >> 19),
            (c & 0x7000_0000) >> 27,
        ]
    };
    // Every channel is five bits at most.
    (a.map(|v| v as i32), b.map(|v| v as i32))
}

/// Where block (x, y) of an nx-by-ny grid is in the data, in blocks.
fn twiddle(nx: usize, ny: usize, x: usize, y: usize) -> usize {
    let least = nx.min(ny);
    let (mut at, mut shift, mut bit) = (0usize, 0u32, 1usize);
    while bit < least {
        if y & bit != 0 {
            at |= 1 << (2 * shift);
        }
        if x & bit != 0 {
            at |= 2 << (2 * shift);
        }
        bit <<= 1;
        shift += 1;
    }
    let rest = (if nx < ny { y } else { x }) >> shift;
    at | (rest << (2 * shift))
}

/// The blocks of a level, unpacked and put in rows: `nx` to a row, `ny` rows.
fn read_blocks(data: &[u8], nx: usize, ny: usize) -> Result<Vec<Block>, Refused> {
    let mut blocks = vec![Block::default(); nx * ny];
    for (y, row) in blocks.chunks_exact_mut(nx).enumerate() {
        for (x, block) in row.iter_mut().enumerate() {
            let bytes = data.get(twiddle(nx, ny, x, y) * 8..).and_then(<[u8]>::first_chunk);
            *block = Block::unpack(bytes.ok_or(Refused::ShortData)?);
        }
    }
    Ok(blocks)
}

impl Level {
    /// The level GL describes with a format's number and two sizes, or why there is none.
    pub fn new(format: u32, width: i32, height: i32) -> Result<Level, Refused> {
        let format = Format::try_from(format)?;
        let side = |size| positive(size).filter(|size| size.is_power_of_two()).ok_or(Refused::Size);
        Ok(Level { format, width: side(width)?, height: side(height)? })
    }

    /// The bytes of data the level occupies.
    pub const fn bytes(&self) -> usize {
        self.format.level_bytes(self.width, self.height)
    }

    /// Decodes the level into the first width x height x 4 bytes of `rgba`. A refusal leaves `rgba`
    /// as it was.
    // Every index below is into a row of `nx` blocks or the `ny` rows of them, by a number masked to
    // less than that: the sides are powers of two, so `nx`, `ny`, `w_all` and `h_all` are too.
    #[allow(clippy::indexing_slicing)]
    pub fn decode(&self, data: &[u8], rgba: &mut [u8]) -> Result<(), Refused> {
        let Level { format, width, height } = *self;
        if data.len() < self.bytes() {
            return Err(Refused::ShortData);
        }
        let row_bytes = width * 4;
        let rgba = height.checked_mul(row_bytes).and_then(|n| rgba.get_mut(..n)).ok_or(Refused::ShortOutput)?;

        let depth = format.depth();
        let has_alpha = format.has_alpha();
        // The data of a level is never less than two blocks each way, and that is a rule about its
        // length only. A level smaller than one block is decoded as one block, whose colours then wrap
        // onto themselves, and is the top left corner of it: the first block of the data and no other.
        // That is what a GPU that has the format makes of the same bytes, to the bit, and decoding the
        // two-by-two grid the length suggests is not.
        //
        // Every size here is a power of two, so a place in the grid is a shift and a mask: a block is
        // 1 << block_shift texels wide and four high.
        let block_shift = depth.block_shift();
        let (bw, bh): (usize, usize) = (1 << block_shift, 4);
        let (w_all, h_all) = (width.max(bw), height.max(bh));
        let (nx, ny) = (w_all >> block_shift, h_all >> 2);

        let blocks = read_blocks(data, nx, ny)?;
        let blocks = &blocks[..];
        // The stored weight of the texel at (x, y), which may be over the edge either way: a place
        // one before the first has wrapped to the top of the numbers, and the mask brings it to the
        // last as it brings one past the last to the first.
        let stored2 = |x: usize, y: usize| {
            let (x, y) = (x & (w_all - 1), y & (h_all - 1));
            blocks[(y >> 2) * nx + (x >> block_shift)].stored_weight2(x & (bw - 1), y & 3)
        };
        // To eight bits: the sum carries the weights' 16 or 32.
        let (colour_hi, colour_lo, alpha_hi, alpha_lo) = match depth {
            Depth::Two => (7, 2, 5, 1),
            Depth::Four => (6, 1, 4, 0),
        };
        // How far a texel is from a block's centre, as the weight it gives the next block: less than
        // a block's width, which is eight at most.
        let weight = |distance: usize| distance as i32;
        let (bw_all, bh_all) = (weight(bw), weight(bh));

        // A texel's two colours are each a bilinear mix of four blocks': the ones whose centres
        // surround it, P and Q above and R and S below, by how far it is from the first of them, u
        // across and v down. As the format's description writes the sum,
        //     (P (bw - u) + Q u) (bh - v) + (R (bw - u) + S u) v
        // and here with the same terms gathered by column,
        //     (P (bh - v) + R v) (bw - u) + (Q (bh - v) + S v) u
        // which is the same integer exactly, and whose brackets are the same for every texel of a row
        // that shares a column of blocks. They are made once a row, in `columns`.
        let mut columns = vec![([0i32; 4], [0i32; 4]); nx];
        for (y, out_row) in rgba.chunks_exact_mut(row_bytes).enumerate() {
            let fy = y.wrapping_sub(bh / 2) & (h_all - 1);
            let (y0, v) = (fy >> 2, weight(fy & 3));
            let y1 = (y0 + 1) & (ny - 1);
            let upper = &blocks[y0 * nx..][..nx];
            let lower = &blocks[y1 * nx..][..nx];
            for ((column, p), r) in columns.iter_mut().zip(upper).zip(lower) {
                for c in 0..4 {
                    column.0[c] = p.a[c] * (bh_all - v) + r.a[c] * v;
                    column.1[c] = p.b[c] * (bh_all - v) + r.b[c] * v;
                }
            }
            let own_row = &blocks[(y >> 2) * nx..][..nx];
            let ly = y & 3;
            for (x, o) in out_row.as_chunks_mut::<4>().0.iter_mut().enumerate() {
                let fx = x.wrapping_sub(bw / 2) & (w_all - 1);
                let (x0, u) = (fx >> block_shift, weight(fx & (bw - 1)));
                let x1 = (x0 + 1) & (nx - 1);
                let (left, right) = (&columns[x0], &columns[x1]);
                let (mut ca, mut cb) = ([0i32; 4], [0i32; 4]);
                for c in 0..4 {
                    let a = left.0[c] * (bw_all - u) + right.0[c] * u;
                    let b = left.1[c] * (bw_all - u) + right.1[c] * u;
                    let (hi, lo) = if c < 3 { (colour_hi, colour_lo) } else { (alpha_hi, alpha_lo) };
                    ca[c] = (a >> hi) + (a >> lo);
                    cb[c] = (b >> hi) + (b >> lo);
                }
                let own = &own_row[x >> block_shift];
                let lx = x & (bw - 1);
                let mut punch = false;
                let m = match depth {
                    Depth::Four => {
                        let bits = own.modulation >> (2 * (ly * 4 + lx));
                        if own.flag {
                            punch = bits & 3 == 2;
                            two_bits(&PUNCH_WEIGHTS, bits)
                        } else {
                            two_bits(&WEIGHTS, bits)
                        }
                    }
                    Depth::Two if !own.flag || (lx ^ ly) & 1 == 0 => own.stored_weight2(lx, ly),
                    // A texel the block has no bits for, made from its neighbours: all four, the two
                    // above and below, or the two beside it.
                    Depth::Two => {
                        let (above, below) = (y.wrapping_sub(1), y + 1);
                        let (before, after) = (x.wrapping_sub(1), x + 1);
                        if own.modulation & 1 == 0 {
                            (stored2(x, above) + stored2(x, below) + stored2(before, y) + stored2(after, y) + 2) / 4
                        } else if own.modulation & (1 << 20) != 0 {
                            (stored2(x, above) + stored2(x, below) + 1) / 2
                        } else {
                            (stored2(before, y) + stored2(after, y) + 1) / 2
                        }
                    }
                };
                for c in 0..4 {
                    // Never more than 255: a channel is at most 255 at either end of the mix.
                    o[c] = ((ca[c] * (8 - m) + cb[c] * m) >> 3) as u8;
                }
                if punch {
                    o[3] = 0;
                }
                if !has_alpha {
                    o[3] = 255;
                }
            }
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests;
