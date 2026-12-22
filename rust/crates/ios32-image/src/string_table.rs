//! The string table of an image.

use std::collections::HashMap;

/// Every name an image holds, NUL-terminated and end to end, each once.
///
/// The offset a string is given is where the table stood when it was first added, so the order strings
/// are added in is part of the format rather than an implementation detail: binds sort on their
/// offsets, and the image is compared byte for byte with the one tools/m32/image.py writes. Offset 0
/// is the empty string.
#[derive(Debug)]
pub struct StringTable {
    buf: Vec<u8>,
    map: HashMap<Box<[u8]>, u32>,
}

impl Default for StringTable {
    fn default() -> Self {
        Self::new()
    }
}

impl StringTable {
    pub fn new() -> Self {
        let mut map = HashMap::new();
        map.insert(Box::default(), 0);
        StringTable { buf: vec![0], map }
    }

    /// The offset of `s`, added at the end if it is not there yet.
    pub fn add(&mut self, s: &[u8]) -> u32 {
        if let Some(&off) = self.map.get(s) {
            return off;
        }
        let off = self.buf.len() as u32;
        self.buf.extend_from_slice(s);
        self.buf.push(0);
        self.map.insert(s.into(), off);
        off
    }

    pub fn data(&self) -> &[u8] {
        &self.buf
    }
}
