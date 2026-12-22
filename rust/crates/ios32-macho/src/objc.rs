//! Every method implementation the Objective-C metadata names, with its Thumb bit.
//!
//! This is the third source of function starts, and for some images the only one. It exists because
//! the Objective-C runtime reads this metadata at launch and stripping therefore cannot remove it: a
//! stripped image of this era has no LC_FUNCTION_STARTS and a symbol table of nothing but undefined
//! names, yet still describes every one of its methods, and a method_t's IMP carries the Thumb flag in
//! its low bit -- the same two facts LC_FUNCTION_STARTS carries, in the place the runtime keeps them.
//!
//! Ported from tools/m32/objc32.py by way of the C++, whose output this has to match byte for byte.
//! That is why it reads the class name, the superclass name, the ivars and the protocols whose values
//! it never uses: on the Python's side a class is built in one expression, so a name or an ivar this
//! cannot follow drops the class and every method with it. Agreeing about the seeds means failing in
//! the same places.

use crate::view::{Error, Res, hex, push};
use crate::{AddrSet, MachO, S_ZEROFILL};

// The ILP32 Objective-C 2.0 layouts, from objc-runtime-new.h with __LP64__ undefined: 4-byte pointers,
// no `reserved` word in class_ro_t, 12-byte method_t, 20-byte ivar_t. Every one is made of 32-bit
// words, and is read as so many of them.
const METHOD_T_SIZE: u32 = 12;
const IVAR_T_SIZE: u32 = 20;

/// How a read failed, because the Python distinguishes them and one of its handlers catches only the
/// first.
///
/// `MachO.read` in tools/m32/macho.py raises ValueError when no segment maps the address, and
/// otherwise returns however many bytes the file really holds -- so a structure that runs off the end
/// of the buffer comes back short and raises struct.error at the unpack instead. The metaclass block
/// in ObjCImage._read_class catches ValueError alone, so which of the two happened decides whether a
/// class loses its class methods or is dropped whole.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Miss {
    Unmapped,
    Short,
    /// Not the file's doing: a list could not be made longer. Ends the whole read.
    Memory,
}

type R<T> = Result<T, Miss>;

type Imps = Vec<(u32, bool)>;

pub(crate) struct Seeds {
    /// (address, thumb) for every method, classes before categories, in the order the Python appends
    /// them -- which decides the mode of an address two of them claim differently, since the first
    /// to arrive keeps it.
    pub imps: Imps,
    /// Entries in the class and category lists that do not point at one.
    pub unreadable: Vec<String>,
}

struct Reader<'m, 'a> {
    mo: &'m MachO<'a>,
    /// What dyld fills in at load time, which is how an external superclass or an external category
    /// target is named.
    bound: AddrSet,
}

fn add(out: &mut Imps, item: (u32, bool)) -> R<()> {
    out.try_reserve(1).map_err(|_| Miss::Memory)?;
    out.push(item);
    Ok(())
}

impl Reader<'_, '_> {
    /// The bytes the Python's MachO.read would have produced, which is not always as many as were
    /// asked for: how many of `dst` are the file's or a segment's zero tail. None when nothing maps
    /// the address.
    fn read_some(&self, addr: u32, dst: &mut [u8]) -> Option<u32> {
        let (seg, delta) = self.mo.mapping(addr)?;
        let size = dst.len() as u32;
        let base = seg.fileoff as usize + delta as usize;
        let file = self.mo.data;
        // The tail a segment declares beyond its file payload reads as zeroes, which is how __bss
        // reads; what the file simply does not contain is the short slice.
        let avail = if u64::from(delta) + u64::from(size) > u64::from(seg.filesize) {
            seg.filesize.saturating_sub(delta)
        } else {
            size
        };
        let from = file.get(base..).map_or(&[][..], |rest| rest.get(..avail as usize).unwrap_or(rest));
        dst.fill(0);
        if let Some(head) = dst.get_mut(..from.len()) {
            head.copy_from_slice(from);
        }
        Some(from.len() as u32 + (size - avail))
    }

    /// `N` little-endian words at `addr`: a structure whole, or why not.
    fn words<const N: usize>(&self, addr: u32) -> R<[u32; N]> {
        let mut b = [[0u8; 4]; N];
        match self.read_some(addr, b.as_flattened_mut()) {
            None => Err(Miss::Unmapped),
            Some(got) if got as usize == 4 * N => Ok(b.map(u32::from_le_bytes)),
            Some(_) => Err(Miss::Short),
        }
    }

    fn u32(&self, addr: u32) -> R<u32> {
        let [word] = self.words(addr)?;
        Ok(word)
    }

    /// Only whether the name can be followed. Nothing here wants its text, and a name that cannot be
    /// read is what costs a class its methods.
    fn cstring(&self, addr: u32) -> R<()> {
        if addr == 0 {
            return Ok(());
        }
        let mut total = 0u32;
        loop {
            let mut buf = [0u8; 32];
            let got = self.read_some(addr.wrapping_add(total), &mut buf).ok_or(Miss::Unmapped)?;
            if buf.iter().take(got as usize).any(|&b| b == 0) {
                return Ok(());
            }
            // A mapped address the file has no bytes for at all. The Python reads the same nothing
            // and loops on it forever; no image in the corpus reaches this, and stopping is the only
            // answer that can be given.
            if got == 0 {
                return Ok(());
            }
            total += got;
            if total > 4096 {
                return Ok(());
            }
        }
    }

    fn class_ro(&self, class_addr: u32) -> R<u32> {
        Ok(self.u32(class_addr.wrapping_add(16))? & !3)
    }

    /// The words of a pointer-list section. None where the section runs past the file, which is fatal
    /// to the whole source rather than to one entry: the Python unpacks the section in one call,
    /// outside any handler it has. A zerofill section's words are all nought, and a nought is passed
    /// over by everything that reads a list, so it is given as no words at all.
    fn ptr_list(&self, seg: &[u8], sect: &[u8]) -> Res<Option<Vec<u32>>> {
        let mut out = Vec::new();
        let Some(s) = self.mo.section(seg, sect) else { return Ok(Some(out)) };
        if s.size == 0 || s.kind() == S_ZEROFILL {
            return Ok(Some(out));
        }
        let n = (s.size / 4) as usize;
        let Some(words) = self.mo.data.get(s.offset as usize..).and_then(|rest| rest.get(..n * 4)) else {
            return Ok(None);
        };
        out.try_reserve(n)?;
        out.extend(words.as_chunks::<4>().0.iter().map(|w| u32::from_le_bytes(*w)));
        Ok(Some(out))
    }

    fn method_list(&self, addr: u32, out: &mut Imps) -> R<()> {
        if addr == 0 {
            return Ok(());
        }
        let [entsize_and_flags, count] = self.words(addr)?;
        // The high half of entsize holds flags, not a size.
        let mut entsize = entsize_and_flags & 0xFFFF;
        if entsize == 0 {
            entsize = METHOD_T_SIZE;
        }
        for i in 0..count {
            let at = u64::from(addr) + 8 + u64::from(i) * u64::from(entsize);
            let at = u32::try_from(at).map_err(|_| Miss::Unmapped)?;
            let [name, types, imp] = self.words(at)?;
            self.cstring(name)?;
            self.cstring(types)?;
            add(out, (imp & !1, imp & 1 != 0))?;
        }
        Ok(())
    }

    fn ivar_list(&self, addr: u32) -> R<()> {
        if addr == 0 {
            return Ok(());
        }
        // Not masked, unlike a method list's: the Python does not mask this one.
        let [mut entsize, count] = self.words(addr)?;
        if entsize == 0 {
            entsize = IVAR_T_SIZE;
        }
        for i in 0..count {
            let at = u64::from(addr) + 8 + u64::from(i) * u64::from(entsize);
            let at = u32::try_from(at).map_err(|_| Miss::Unmapped)?;
            let [offset_p, name, types, _alignment, _size] = self.words(at)?;
            if offset_p != 0 {
                self.u32(offset_p)?;
            }
            self.cstring(name)?;
            self.cstring(types)?;
        }
        Ok(())
    }

    fn protocol_list(&self, addr: u32) -> R<()> {
        if addr == 0 {
            return Ok(());
        }
        let count = self.u32(addr)?;
        for i in 0..count {
            let at = u64::from(addr) + 4 + u64::from(i) * 4;
            let at = u32::try_from(at).map_err(|_| Miss::Unmapped)?;
            let proto = self.u32(at)?;
            if proto == 0 {
                continue;
            }
            let name_p = self.u32(proto.wrapping_add(4))?;
            self.cstring(name_p)?;
        }
        Ok(())
    }

    /// The name of the class at `addr`, followed for whether it can be: its class_ro_t, the name
    /// pointer in it, the string.
    fn class_name(&self, addr: u32) -> R<()> {
        let ro = self.class_ro(addr)?;
        let name = self.u32(ro.wrapping_add(16))?;
        self.cstring(name)
    }

    fn read_class(&self, class_addr: u32, out: &mut Imps) -> R<()> {
        let super_addr = self.u32(class_addr.wrapping_add(4))?;
        let ro = self.class_ro(class_addr)?;
        // class_ro_t: flags, instanceStart, instanceSize, ivarLayout, name, baseMethods,
        // baseProtocols, ivars, weakIvarLayout, baseProperties.
        let [_, _, _, _, name_p, methods_p, protos_p, ivars_p, _, _] = self.words(ro)?;

        // An external superclass leaves the field at 0 with a bind record on it, and then there is
        // no class_ro_t of its own to read.
        if !self.bound.contains(&class_addr.wrapping_add(4)) && super_addr != 0 {
            self.class_name(super_addr)?;
        }
        self.cstring(name_p)?;

        let mut methods = Imps::new();
        self.method_list(methods_p, &mut methods)?;
        self.ivar_list(ivars_p)?;
        self.protocol_list(protos_p)?;

        // The metaclass holds the class methods, and it is the one place the Python narrows its
        // handler: an address it cannot map costs the class its class methods and nothing more, while
        // a structure that runs off the end of the file still drops the class whole. Partial results
        // are discarded either way, because on that side the list is assigned only once the call has
        // returned.
        let meta_addr = self.u32(class_addr)?;
        let mut class_methods = Imps::new();
        if meta_addr != 0 && !self.bound.contains(&class_addr) {
            let mut got = Imps::new();
            let read = self
                .class_ro(meta_addr)
                .and_then(|mro| self.u32(mro.wrapping_add(20)))
                .and_then(|meta_methods_p| self.method_list(meta_methods_p, &mut got));
            match read {
                Ok(()) => class_methods = got,
                Err(Miss::Unmapped) => {}
                Err(miss) => return Err(miss),
            }
        }

        out.try_reserve(methods.len() + class_methods.len()).map_err(|_| Miss::Memory)?;
        out.extend(methods);
        out.extend(class_methods);
        Ok(())
    }

    fn read_category(&self, cat_addr: u32, out: &mut Imps) -> R<()> {
        // category_t: name, cls, instanceMethods, classMethods, protocols, instanceProperties.
        let [name_p, cls_p, inst_m, cls_m, _, _] = self.words(cat_addr)?;

        if !self.bound.contains(&cat_addr.wrapping_add(4)) && cls_p != 0 {
            self.class_name(cls_p)?;
        }
        self.cstring(name_p)?;

        let mut methods = Imps::new();
        self.method_list(inst_m, &mut methods)?;
        self.method_list(cls_m, &mut methods)?;

        out.try_reserve(methods.len()).map_err(|_| Miss::Memory)?;
        out.extend(methods);
        Ok(())
    }
}

/// The seeds, or the reason there are none where the Python's `except Exception` around
/// ObjCImage(...) would have caught: the metadata could not be read at all and this source answers
/// nothing, rather than answering in part. The outer error is this reader's own guard.
pub(crate) fn seeds(mo: &MachO) -> Res<Result<Seeds, String>> {
    let mut bound = AddrSet::default();
    let visited = mo.each_bind(&mut |b| {
        if !b.symbol.is_empty() {
            bound.try_reserve(1)?;
            bound.insert(b.address);
        }
        Ok(())
    });
    match visited {
        Ok(()) => {}
        Err(e @ Error::Guarded(_)) => return Err(e),
        Err(Error::Refused(why)) => return Ok(Err(why)),
    }
    let reader = Reader { mo, bound };

    const PAST: &str = "a metadata list runs past the end of the file";
    // The first is read for whether it can be, as the others are.
    let Some(_nonlazy) = reader.ptr_list(b"__DATA", b"__objc_nlclslist")? else { return Ok(Err(PAST.into())) };
    let Some(classlist) = reader.ptr_list(b"__DATA", b"__objc_classlist")? else { return Ok(Err(PAST.into())) };
    let Some(catlist) = reader.ptr_list(b"__DATA", b"__objc_catlist")? else { return Ok(Err(PAST.into())) };

    let mut imps = Imps::new();
    let mut unreadable = Vec::new();
    for &addr in classlist.iter().filter(|&&a| a != 0) {
        let mut got = Imps::new();
        match reader.read_class(addr, &mut got) {
            Ok(()) => {
                imps.try_reserve(got.len())?;
                imps.extend(got);
            }
            Err(Miss::Memory) => return crate::view::guard("out of memory reading the binary"),
            Err(_) => push(&mut unreadable, format!("{}: not a class", hex(u64::from(addr))))?,
        }
    }
    for &addr in catlist.iter().filter(|&&a| a != 0) {
        let mut got = Imps::new();
        match reader.read_category(addr, &mut got) {
            Ok(()) => {
                imps.try_reserve(got.len())?;
                imps.extend(got);
            }
            Err(Miss::Memory) => return crate::view::guard("out of memory reading the binary"),
            Err(_) => push(&mut unreadable, format!("category {}: not a category", hex(u64::from(addr))))?,
        }
    }

    // Read for its failure alone. The Python walks the selector references after the classes and
    // outside any handler of its own, so a selector name it cannot follow discards the whole reader
    // -- classes, categories and all -- and this source answers nothing. Nothing here wants the names.
    let Some(selrefs) = reader.ptr_list(b"__DATA", b"__objc_selrefs")? else {
        return Ok(Err("the selector reference list runs past the end of the file".into()));
    };
    for &p in selrefs.iter().filter(|&&p| p != 0) {
        if reader.cstring(p).is_err() {
            return Ok(Err(format!("a selector name at {} is not mapped", hex(u64::from(p)))));
        }
    }
    Ok(Ok(Seeds { imps, unreadable }))
}
