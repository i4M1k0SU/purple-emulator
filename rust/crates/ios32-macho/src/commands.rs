//! What the load commands this reader keeps say, by name.
//!
//! Each command is read in the order its words lie in the file, a word at a time, so a command cut
//! short is refused at the first word that is not there, at its offset in the command.

use crate::view::{Cursor, Res};

/// Where something lies in the file: an offset and a length in bytes.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct FileRange {
    pub offset: u32,
    pub size: u32,
}

impl FileRange {
    fn read(f: &mut Cursor) -> Res<Self> {
        Ok(FileRange { offset: f.u32()?, size: f.u32()? })
    }
}

/// A table of records of one size in the file: where the first is, and how many there are.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Table {
    pub offset: u32,
    pub count: u32,
}

impl Table {
    fn read(f: &mut Cursor) -> Res<Self> {
        Ok(Table { offset: f.u32()?, count: f.u32()? })
    }
}

/// A run of the symbol table: the index of its first symbol and how many follow.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct SymbolRun {
    pub first: u32,
    pub count: u32,
}

impl SymbolRun {
    fn read(f: &mut Cursor) -> Res<Self> {
        Ok(SymbolRun { first: f.u32()?, count: f.u32()? })
    }
}

/// `LC_SYMTAB`: the nlist records and the strings their names are in.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Symtab {
    pub symbols: Table,
    pub strings: FileRange,
}

impl Symtab {
    /// From the command's first word after `cmd` and `cmdsize`.
    pub(crate) fn read(mut f: Cursor) -> Res<Self> {
        Ok(Symtab { symbols: Table::read(&mut f)?, strings: FileRange::read(&mut f)? })
    }
}

/// `LC_DYSYMTAB`, every word of it. The image build reads the indirect symbols and the external
/// relocations; the rest are kept because the C++ reader keeps them and a comparison holds the two
/// readers to every word.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Dysymtab {
    pub local_symbols: SymbolRun,
    pub defined_external_symbols: SymbolRun,
    pub undefined_symbols: SymbolRun,
    /// The table of contents, the module table and the referenced symbols, which only a library
    /// laid out for the classic two-level namespace fills in.
    pub contents: Table,
    pub modules: Table,
    pub referenced_symbols: Table,
    /// A word a slot of each pointer and stub section: an index into the symbol table, or a marker.
    pub indirect_symbols: Table,
    /// Eight bytes each: a slot's address and what is bound there.
    pub external_relocations: Table,
    pub local_relocations: Table,
}

impl Dysymtab {
    /// From the command's first word after `cmd` and `cmdsize`.
    pub(crate) fn read(mut f: Cursor) -> Res<Self> {
        Ok(Dysymtab {
            local_symbols: SymbolRun::read(&mut f)?,
            defined_external_symbols: SymbolRun::read(&mut f)?,
            undefined_symbols: SymbolRun::read(&mut f)?,
            contents: Table::read(&mut f)?,
            modules: Table::read(&mut f)?,
            referenced_symbols: Table::read(&mut f)?,
            indirect_symbols: Table::read(&mut f)?,
            external_relocations: Table::read(&mut f)?,
            local_relocations: Table::read(&mut f)?,
        })
    }
}

/// `LC_DYLD_INFO` and `LC_DYLD_INFO_ONLY`: the four opcode streams and the export trie.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct DyldInfo {
    pub rebase: FileRange,
    pub bind: FileRange,
    pub weak_bind: FileRange,
    pub lazy_bind: FileRange,
    pub export: FileRange,
}

impl DyldInfo {
    /// From the command's first word after `cmd` and `cmdsize`.
    pub(crate) fn read(mut f: Cursor) -> Res<Self> {
        Ok(DyldInfo {
            rebase: FileRange::read(&mut f)?,
            bind: FileRange::read(&mut f)?,
            weak_bind: FileRange::read(&mut f)?,
            lazy_bind: FileRange::read(&mut f)?,
            export: FileRange::read(&mut f)?,
        })
    }
}

/// `LC_FUNCTION_STARTS` and `LC_DATA_IN_CODE`: where the table is.
pub(crate) fn linkedit_data(mut f: Cursor) -> Res<FileRange> {
    FileRange::read(&mut f)
}

/// `LC_ENCRYPTION_INFO`, of which only the id is read: where the encrypted range is does not matter
/// to a reader that refuses what is still encrypted. The range is passed over unread, so a command
/// too short for the id is refused at the id's offset, as the C++ reader refuses it.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Encryption {
    pub cryptid: u32,
}

impl Encryption {
    /// From the command's first word after `cmd` and `cmdsize`.
    pub(crate) fn read(mut f: Cursor) -> Res<Self> {
        // cryptoff and cryptsize, passed over unread.
        f.skip(8);
        Ok(Encryption { cryptid: f.u32()? })
    }

    /// Whether the range is still encrypted: an id of nought is a binary that was decrypted.
    pub fn applies(&self) -> bool {
        self.cryptid != 0
    }
}
