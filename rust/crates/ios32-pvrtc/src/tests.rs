//! The decoder held to the format, and to what the C++ it was written from answered.

use super::*;

const FORMATS: [u32; 4] = [0x8C00, 0x8C01, 0x8C02, 0x8C03];

/// The fixed pseudo-random stream `pvrtc_check` makes its textures of. Any 64 bits are a valid block,
/// so every mode and both kinds of colour turn up within a few blocks.
fn noise(n: usize, seed: u64) -> Vec<u8> {
    let mut s = seed.wrapping_mul(0x9E37_79B9_7F4A_7C15).wrapping_add(1);
    (0..n)
        .map(|_| {
            s ^= s << 13;
            s ^= s >> 7;
            s ^= s << 17;
            (s >> 24) as u8
        })
        .collect()
}

fn decoded(format: u32, width: i32, height: i32, data: &[u8]) -> Vec<u8> {
    let mut rgba = vec![0u8; width as usize * height as usize * 4];
    decode(format, width, height, data, &mut rgba).expect("the level is decoded");
    rgba
}

fn block_width(format: u32) -> i32 {
    if format & 1 != 0 { 8 } else { 4 }
}

/// The place of block (x, y) in an nx-by-ny level, said the long way round and not as the decoder says
/// it: the grid is a row or a column of squares, each in Morton order with the row's bits lowest, one
/// square after another.
fn place(nx: i32, ny: i32, x: i32, y: i32) -> usize {
    let side = nx.min(ny);
    let square = if nx < ny { y / side } else { x / side };
    let (x, y) = (x % side, y % side);
    let mut at = 0usize;
    let mut bit = 0;
    while (1 << bit) < side {
        at |= (((y >> bit) & 1) as usize) << (2 * bit);
        at |= (((x >> bit) & 1) as usize) << (2 * bit + 1);
        bit += 1;
    }
    square as usize * (side * side) as usize + at
}

/// The bytes of a level that has some.
fn bytes_of(format: u32, width: i32, height: i32) -> usize {
    level_bytes(format, width, height).expect("a format of the four and a positive size")
}

/// A level with the same second word in every block and no modulation.
fn level_of(format: u32, width: i32, height: i32, colours: u32) -> Vec<u8> {
    let mut data = vec![0u8; bytes_of(format, width, height)];
    for block in data.as_chunks_mut::<8>().0 {
        block[4..].copy_from_slice(&colours.to_le_bytes());
    }
    data
}

#[test]
fn a_level_is_never_fewer_than_two_blocks_each_way() {
    assert_eq!(level_bytes(0x8C00, 64, 16), Some(512));
    assert_eq!(level_bytes(0x8C02, 4, 1), Some(32));
    assert_eq!(level_bytes(0x8C01, 64, 16), Some(256));
    assert_eq!(level_bytes(0x8C03, 8, 2), Some(32));
    assert_eq!(level_bytes(0x8C00, 1024, 1024), Some(1024 * 1024 / 2));
    assert_eq!(level_bytes(0x8C01, 1024, 1024), Some(1024 * 1024 / 4));
    // A size need not be a power of two to have a length; it is the decoder that refuses it.
    assert_eq!(level_bytes(0x8C00, 24, 8), Some(96));
}

#[test]
fn another_format_or_a_size_that_is_not_positive_has_no_bytes() {
    for format in [0, 0x8BFF, 0x8C04, u32::MAX] {
        assert_eq!(level_bytes(format, 8, 8), None);
    }
    for (w, h) in [(0, 8), (8, 0), (-1, 8), (8, -8), (i32::MIN, 8)] {
        assert_eq!(level_bytes(0x8C00, w, h), None);
    }
    assert_eq!(level_bytes(0x8C00, i32::MAX, i32::MAX), Some(i32::MAX as usize * i32::MAX as usize / 2));
}

#[test]
fn what_is_refused_is_left_as_it_was() {
    let data = noise(64, 5);
    let mut rgba = vec![7u8; 16 * 8 * 4];
    assert_eq!(decode(0x8C04, 8, 8, &data, &mut rgba), Err(Refused::Format));
    assert_eq!(decode(0x8BFF, 8, 8, &data, &mut rgba), Err(Refused::Format));
    assert_eq!(decode(0x8C00, 24, 8, &data, &mut rgba), Err(Refused::Size));
    assert_eq!(decode(0x8C00, 8, 0, &data, &mut rgba), Err(Refused::Size));
    assert_eq!(decode(0x8C00, -8, 8, &data, &mut rgba), Err(Refused::Size));
    assert_eq!(decode(0x8C00, 16, 8, &data[..63], &mut rgba), Err(Refused::ShortData));
    assert_eq!(decode(0x8C00, 16, 8, &data, &mut rgba[..16 * 8 * 4 - 1]), Err(Refused::ShortOutput));
    assert_eq!(decode(0x8C00, 16, 8, &data, &mut []), Err(Refused::ShortOutput));
    assert!(rgba.iter().all(|&b| b == 7));
    // A size the data could never back is refused for the data, before any room is asked for.
    assert_eq!(decode(0x8C00, 1 << 30, 1 << 30, &data, &mut rgba), Err(Refused::ShortData));
    assert!(rgba.iter().all(|&b| b == 7));
    let refused: Box<dyn std::error::Error> = Box::new(Refused::Size);
    assert_eq!(refused.to_string(), "a side is not a positive power of two");
}

#[test]
fn only_the_level_is_written_and_only_the_level_is_read() {
    let data = noise(32 + 24, 9);
    let mut rgba = vec![7u8; 8 * 8 * 4 + 5];
    decode(0x8C02, 8, 8, &data, &mut rgba).unwrap();
    assert_eq!(&rgba[..8 * 8 * 4], &decoded(0x8C02, 8, 8, &data[..32])[..]);
    assert_eq!(&rgba[8 * 8 * 4..], &[7u8; 5]);
}

#[test]
fn every_block_has_one_place_in_the_data() {
    for nx in [1usize, 2, 4, 8, 16, 64] {
        for ny in [1usize, 2, 4, 8, 32] {
            let mut seen = vec![false; nx * ny];
            for y in 0..ny {
                for x in 0..nx {
                    let at = twiddle(nx, ny, x, y);
                    assert_eq!(at, place(nx as i32, ny as i32, x as i32, y as i32), "{nx}x{ny} at {x},{y}");
                    assert!(!seen[at]);
                    seen[at] = true;
                }
            }
        }
    }
}

/// The interpolation wraps, so a w-by-h level is exactly the top left corner of the square level made
/// by repeating its blocks -- as long as the oblong level's blocks are found where the format puts
/// them.
#[test]
fn an_oblong_level_is_the_corner_of_the_square_that_repeats_it() {
    let sizes = [(16, 8), (8, 16), (64, 16), (16, 64), (32, 8), (128, 32), (32, 128), (256, 16), (64, 32), (32, 64)];
    for format in FORMATS {
        let bw = block_width(format);
        for (w, h) in sizes {
            let (nx, ny) = (w / bw, h / 4);
            let side = w.max(h);
            let (sx, sy) = (side / bw, side / 4);
            let small = noise(bytes_of(format, w, h), (format * 977) as u64 + (w * 31 + h) as u64);
            let mut big = vec![0u8; bytes_of(format, side, side)];
            for y in 0..sy {
                for x in 0..sx {
                    let (to, from) = (place(sx, sy, x, y) * 8, place(nx, ny, x % nx, y % ny) * 8);
                    big[to..to + 8].copy_from_slice(&small[from..from + 8]);
                }
            }
            let (a, b) = (decoded(format, w, h, &small), decoded(format, side, side, &big));
            for y in 0..h as usize {
                let (row_a, row_b) = (y * w as usize * 4, y * side as usize * 4);
                assert_eq!(a[row_a..][..w as usize * 4], b[row_b..][..w as usize * 4], "{format:#x} {w}x{h} row {y}");
            }
        }
    }
}

/// One white block at the corner of a black 64x16 level reaches a quarter of the way to each
/// neighbouring centre per texel: 255 at its own centre; across the right edge one part in four of 31,
/// which is 124 of the 496 the sum carries, and (124>>1)+(124>>6) is 63; the same across the bottom; a
/// sixteenth across both, 31, is 15; and nothing at the middle.
#[test]
fn a_blocks_colour_crosses_the_edges_of_the_level() {
    let (black, white) = (0x8000_8000u32, 0xFFFF_FFFEu32);
    let mut data = level_of(0x8C00, 64, 16, black);
    data[place(16, 4, 0, 0) * 8 + 4..][..4].copy_from_slice(&white.to_le_bytes());
    let px = decoded(0x8C00, 64, 16, &data);
    let red = |px: &[u8], x: usize, y: usize| px[(y * 64 + x) * 4];
    assert_eq!(
        [red(&px, 2, 2), red(&px, 63, 2), red(&px, 2, 15), red(&px, 63, 15), red(&px, 32, 8)],
        [255, 63, 63, 15, 0]
    );
    // The seventeenth block of that level is the fifth of its first row -- sixteen is past the two
    // bits the four rows have -- so its centre is texel (18, 2).
    let mut data = level_of(0x8C00, 64, 16, black);
    data[16 * 8 + 4..][..4].copy_from_slice(&white.to_le_bytes());
    let px = decoded(0x8C00, 64, 16, &data);
    let brightest: Vec<(usize, usize)> =
        (0..16).flat_map(|y| (0..64).map(move |x| (x, y))).filter(|&(x, y)| red(&px, x, y) == 255).collect();
    assert_eq!(brightest, [(18, 2)]);
}

/// A level smaller than one block is one block wrapped onto itself and cut to its corner: the first
/// block of the data, though the data is four blocks long.
#[test]
fn a_level_smaller_than_a_block_is_the_corner_of_its_first_block() {
    for format in FORMATS {
        let bw = block_width(format);
        let data = noise(32, format as u64);
        let whole = decoded(format, bw, 4, &data);
        let mut w = 1;
        while w <= bw {
            for h in [1, 2, 4] {
                let small = decoded(format, w, h, &data);
                for y in 0..h as usize {
                    let (from, to) = (y * w as usize * 4, y * bw as usize * 4);
                    assert_eq!(small[from..][..w as usize * 4], whole[to..][..w as usize * 4], "{format:#x} {w}x{h}");
                }
                // Nothing of the other three blocks is read.
                let mut other = data.clone();
                other[8..].fill(0xA5);
                assert_eq!(decoded(format, w, h, &other), small);
            }
            w *= 2;
        }
    }
}

#[test]
fn the_rgb_formats_are_the_rgba_ones_with_an_alpha_of_255() {
    for (rgb, with_alpha, w, h) in [(0x8C00, 0x8C02, 32, 16), (0x8C01, 0x8C03, 32, 16), (0x8C00, 0x8C02, 4, 4)] {
        let data = noise(bytes_of(rgb, w, h), 77);
        let (a, b) = (decoded(rgb, w, h, &data), decoded(with_alpha, w, h, &data));
        let mut clear = 0;
        for (p, q) in a.as_chunks::<4>().0.iter().zip(b.as_chunks::<4>().0) {
            assert_eq!(p[..3], q[..3]);
            assert_eq!(p[3], 255);
            clear += usize::from(q[3] != 255);
        }
        assert!(clear > 0, "noise has translucent colours in it");
    }
}

/// With both colours the same and opaque, the modulation says nothing: every texel is that colour, the
/// five bits of each channel spread to eight.
#[test]
fn a_level_of_one_opaque_colour_is_that_colour_everywhere() {
    // A: opaque, red 31, green 0, blue 15 of 15 (stored 0x1e, read 31); B: opaque, 31, 0, 31. The
    // flag bit is clear.
    let colours = 0x8000_0000 | (31 << 26) | (31 << 16) | 0x8000 | (31 << 10) | 0x1e;
    for format in FORMATS {
        for (w, h) in [(8, 8), (64, 16), (4, 32), (2, 2)] {
            let mut data = level_of(format, w, h, colours);
            let fill = noise(data.len(), 3);
            for (block, noise) in data.as_chunks_mut::<8>().0.iter_mut().zip(fill.as_chunks::<8>().0) {
                block[..4].copy_from_slice(&noise[..4]);
            }
            for texel in decoded(format, w, h, &data).as_chunks::<4>().0 {
                assert_eq!(texel, &[255, 0, 255, 255], "{format:#x} {w}x{h}");
            }
        }
    }
}

/// A 4bpp block in punch-through mode: modulation 2 is half way between the colours and has no alpha,
/// and modulation 1 is half way with it.
#[test]
fn punch_through_is_half_way_and_clear() {
    // A opaque black, B opaque white, the flag set.
    let colours: u32 = 0xFFFF_0000 | 0x8000 | 1;
    let mut data = level_of(0x8C02, 8, 8, colours);
    for block in data.as_chunks_mut::<8>().0 {
        // Texel by texel, two bits each: 0, 1, 2, 3 along every row.
        block[..4].copy_from_slice(&[0b1110_0100; 4]);
    }
    let with_alpha = decoded(0x8C02, 8, 8, &data);
    let rgb = decoded(0x8C00, 8, 8, &data);
    for (i, (p, q)) in with_alpha.as_chunks::<4>().0.iter().zip(rgb.as_chunks::<4>().0).enumerate() {
        let want: [u8; 4] = match i % 4 {
            0 => [0, 0, 0, 255],
            1 => [127, 127, 127, 255],
            2 => [127, 127, 127, 0],
            _ => [255, 255, 255, 255],
        };
        assert_eq!(p, &want, "texel {i}");
        assert_eq!(q, &[want[0], want[1], want[2], 255], "texel {i}");
    }
}

/// A 2bpp block in its direct mode has one bit a texel: colour A or colour B and nothing between.
#[test]
fn a_direct_2bpp_block_is_one_bit_a_texel() {
    // A opaque black, B opaque white, the flag clear.
    let colours: u32 = 0xFFFF_0000 | 0x8000;
    let mut data = level_of(0x8C01, 16, 8, colours);
    for block in data.as_chunks_mut::<8>().0 {
        block[..4].copy_from_slice(&[0b0101_0101, 0b0000_1111, 0xFF, 0x00]);
    }
    let px = decoded(0x8C01, 16, 8, &data);
    for y in 0..8usize {
        for x in 0..16usize {
            let (lx, ly) = (x % 8, y % 4);
            let lit = match ly {
                0 => lx % 2 == 0,
                1 => lx < 4,
                2 => true,
                _ => false,
            };
            assert_eq!(px[(y * 16 + x) * 4], if lit { 255 } else { 0 }, "{x},{y}");
        }
    }
}

/// What the C++ decoder this one was written from made of the same noise, as the FNV-1a hash of its
/// output: its `decodePvrtc` (`pvrtc_cxx::` at the tag `cxx-last`, deleted since) on
/// `noise(level_bytes, format * 1000 + width * 10 + height)`. That decoder agreed with a GPU's own PVRTC
/// on every square level, to the bit.
#[test]
fn noise_decodes_to_what_the_cxx_decoder_made_of_it() {
    const WANT: [(u32, i32, i32, u64); 36] = [
        (0x8c00, 1, 1, 0x0a8cf277b04dc1b6),
        (0x8c00, 2, 4, 0x772c875b8de67e2e),
        (0x8c00, 4, 4, 0x74a2fd0605489f63),
        (0x8c00, 8, 8, 0x071a7e118d6d71fd),
        (0x8c00, 16, 8, 0xfe8c00c44f99ae8e),
        (0x8c00, 8, 32, 0xbdf9c4131793d601),
        (0x8c00, 64, 16, 0xc2541222d2e78dda),
        (0x8c00, 32, 32, 0xd68ef586c4e3a788),
        (0x8c00, 128, 64, 0x112ccee5dc1fe610),
        (0x8c01, 1, 1, 0x16af28d461e51c9d),
        (0x8c01, 2, 4, 0x472da0ee87b289c9),
        (0x8c01, 4, 4, 0xd6d1fb82a240a716),
        (0x8c01, 8, 8, 0xd057956070e4f466),
        (0x8c01, 16, 8, 0x559c9d49bc9d90ec),
        (0x8c01, 8, 32, 0xb8d7248e73a69426),
        (0x8c01, 64, 16, 0xf1b3475ce39f78ff),
        (0x8c01, 32, 32, 0x1c842fa9c0d5ece9),
        (0x8c01, 128, 64, 0xaaa713ccaecca531),
        (0x8c02, 1, 1, 0x232ac3a6be7d1519),
        (0x8c02, 2, 4, 0x59738f781e172aef),
        (0x8c02, 4, 4, 0x2f665a783688d09b),
        (0x8c02, 8, 8, 0x38aa6cec03e73213),
        (0x8c02, 16, 8, 0x8d29a29e826ed9fe),
        (0x8c02, 8, 32, 0x37043586ff7f1ff4),
        (0x8c02, 64, 16, 0x472e542f2562fda8),
        (0x8c02, 32, 32, 0xe0ba829f9d41992f),
        (0x8c02, 128, 64, 0xdd8c3cda8c3fb6a3),
        (0x8c03, 1, 1, 0x828bc1e05e721844),
        (0x8c03, 2, 4, 0xa2f29c94d17d437d),
        (0x8c03, 4, 4, 0xfbd9a9111a5cd199),
        (0x8c03, 8, 8, 0x0c7830d49c7db0f5),
        (0x8c03, 16, 8, 0x5761c2791a35437e),
        (0x8c03, 8, 32, 0x6f5d7b23427ce90a),
        (0x8c03, 64, 16, 0xdfb883fe874d9d0e),
        (0x8c03, 32, 32, 0x261239e847821a4c),
        (0x8c03, 128, 64, 0xdd4dd7d84c9dd981),
    ];
    for (format, w, h, want) in WANT {
        let data = noise(bytes_of(format, w, h), format as u64 * 1000 + w as u64 * 10 + h as u64);
        let hash = decoded(format, w, h, &data)
            .iter()
            .fold(0xcbf2_9ce4_8422_2325u64, |hash, &b| (hash ^ b as u64).wrapping_mul(0x0000_0100_0000_01b3));
        assert_eq!(hash, want, "{format:#x} {w}x{h}");
    }
}

#[test]
fn a_format_says_its_depth_and_whether_it_keeps_alpha() {
    let told: Vec<_> =
        FORMATS.iter().map(|&n| Format::try_from(n).map(|f| (f, f as u32, f.depth().bits(), f.has_alpha()))).collect();
    assert_eq!(
        told,
        [
            Ok((Format::Rgb4, 0x8C00, 4, false)),
            Ok((Format::Rgb2, 0x8C01, 2, false)),
            Ok((Format::Rgba4, 0x8C02, 4, true)),
            Ok((Format::Rgba2, 0x8C03, 2, true)),
        ]
    );
    for other in [0, 0x8BFF, 0x8C04, u32::MAX] {
        assert_eq!(Format::try_from(other), Err(Refused::Format));
    }
}

#[test]
fn a_level_is_made_of_what_gl_gives_or_refused_format_first() {
    let level = Level::new(0x8C01, 64, 16).expect("a level");
    assert_eq!(level.bytes(), 256);
    assert_eq!(Some(level.bytes()), level_bytes(0x8C01, 64, 16));
    assert_eq!(Level::new(0x8C04, 24, 8), Err(Refused::Format));
    for (w, h) in [(24, 8), (8, 24), (0, 8), (8, 0), (-8, 8), (8, i32::MIN), (i32::MAX, 8)] {
        assert_eq!(Level::new(0x8C00, w, h), Err(Refused::Size), "{w}x{h}");
    }
    // A level's bytes are for any positive size; only a power of two is decoded.
    assert_eq!(level_bytes(0x8C00, 24, 8), Some(96));
}
