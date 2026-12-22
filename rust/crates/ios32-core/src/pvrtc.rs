//! The C ABI of the PVRTC decoder: `core/include/ios32/rust/pvrtc.h`.

use std::slice;

/// The bytes one mip level occupies; zero for a format that is not one of the four or a size that is
/// not positive. See `ios32_pvrtc::level_bytes`.
#[unsafe(no_mangle)]
pub extern "C" fn ios32_pvrtc_level_bytes(internalformat: u32, width: i32, height: i32) -> usize {
    ios32_pvrtc::level_bytes(internalformat, width, height).unwrap_or(0)
}

/// Decodes one mip level into the first width x height x 4 bytes of `rgba`. False, with nothing
/// written, for a null pointer, a format that is not one of the four, a side that is not a power of
/// two, data shorter than the level, or an `rgba_len` with no room for the level.
///
/// # Safety
///
/// `data` is null or names `size` bytes that can be read, `rgba` is null or names `rgba_len` bytes that
/// can be written, and the two do not overlap.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_pvrtc_decode(
    internalformat: u32,
    width: i32,
    height: i32,
    data: *const u8,
    size: usize,
    rgba: *mut u8,
    rgba_len: usize,
) -> bool {
    if data.is_null() || rgba.is_null() {
        return false;
    }
    // SAFETY: `data` is not null, so by the contract above it names `size` readable bytes, which
    // nothing writes while this call runs: the only buffer written is `rgba`, and it does not overlap.
    let data = unsafe { slice::from_raw_parts(data, size) };
    // SAFETY: `rgba` is not null, so by the contract above it names `rgba_len` writable bytes that
    // nothing else reads or writes during the call.
    let rgba = unsafe { slice::from_raw_parts_mut(rgba, rgba_len) };
    ios32_pvrtc::decode(internalformat, width, height, data, rgba).is_ok()
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::ptr;

    #[test]
    fn a_level_is_decoded_through_the_abi_as_the_crate_decodes_it() {
        let data: Vec<u8> = (0..32u32).map(|i| (i * 37 + 11) as u8).collect();
        let mut direct = vec![0u8; 8 * 8 * 4];
        ios32_pvrtc::decode(0x8C02, 8, 8, &data, &mut direct).unwrap();
        let mut through = vec![0u8; 8 * 8 * 4];
        // SAFETY: both pointers name the whole of a live Vec with the length passed beside it.
        let ok =
            unsafe { ios32_pvrtc_decode(0x8C02, 8, 8, data.as_ptr(), data.len(), through.as_mut_ptr(), through.len()) };
        assert!(ok);
        assert_eq!(direct, through);
        assert_eq!(ios32_pvrtc_level_bytes(0x8C02, 8, 8), 32);
    }

    #[test]
    fn a_null_pointer_or_a_short_buffer_is_refused_and_nothing_is_written() {
        let data = [0x5au8; 32];
        let mut out = vec![7u8; 8 * 8 * 4];
        // SAFETY: a null pointer is allowed by the contract, and the other names a live Vec.
        assert!(!unsafe { ios32_pvrtc_decode(0x8C00, 8, 8, ptr::null(), 32, out.as_mut_ptr(), out.len()) });
        // SAFETY: as above, the other way round.
        assert!(!unsafe { ios32_pvrtc_decode(0x8C00, 8, 8, data.as_ptr(), data.len(), ptr::null_mut(), 256) });
        // SAFETY: both name live buffers; the length given for the output is one short of the level.
        assert!(!unsafe {
            ios32_pvrtc_decode(0x8C00, 8, 8, data.as_ptr(), data.len(), out.as_mut_ptr(), out.len() - 1)
        });
        assert!(out.iter().all(|&b| b == 7));
    }
}
