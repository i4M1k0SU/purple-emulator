//! The guest's memory, as the loop touches it: one host instruction an access, and a fault that is
//! an answer.
//!
//! The window is 4 GiB of the host's address space reserved whole, so `base + address` is inside it
//! for every address a guest can form and no access is bounds-checked: what is not mapped faults.
//! The C++ takes such a fault by jumping out of the signal handler to a pad a frame up. This does
//! not jump. Each access here is one instruction inside `asm!`, and the address of that instruction
//! is written to a table (the section `__DATA,__i32_ext`, on Linux `i32_ext`); the handler, finding
//! the pc that faulted in the table, sets x17 and steps over the instruction, and the access comes
//! back as `Err(Fault)` by an ordinary return through every frame it was made under.
//! `ios32::faultHandler` in `core/src/interpreter.cpp` is that handler, and [`ext_has`] what it asks.
//!
//! x17 is cleared before the access and read after it, and is nothing's but ours between: it is the
//! second intra-procedure scratch register, which no compiler keeps a value in across an instruction
//! it did not write.
//!
//! The two atomic forms -- the store half of an exclusive pair and SWP -- are a load-exclusive and a
//! store-exclusive, each listed, with x17 looked at between them so that a faulted load is not
//! followed by a store. A compare that fails still stores -- what it read, back where it read it --
//! because the C++'s is the host's one compare-and-swap instruction, which wants the page writable
//! whether or not it writes: a guest's STREX on a page it may only read faults, held reservation
//! or stale, and does not quietly answer that it failed.

use core::arch::asm;

/// A guest access the host refused: the page is not mapped, or not for this, or the address is not
/// aligned for an exclusive access.
#[derive(Debug)]
pub struct Fault;

/// The body of one listed access: clears x17, runs `$instruction` at a label, and lists the label.
macro_rules! listed {
    ($instruction:literal) => {
        concat!(
            "mov x17, #0\n",
            "2:\n",
            $instruction,
            "\n",
            concat!(ext_section!(), "\n"),
            ".p2align 3\n",
            ".quad 2b\n",
            ".popsection"
        )
    };
}

macro_rules! load {
    ($name:ident, $t:ty, $instruction:literal) => {
        /// One load from the window at `addr`.
        ///
        /// # Safety
        ///
        /// `base` is the base of a guest window: 4 GiB reserved, so that `base + addr` is inside the
        /// reservation whatever `addr` is; and the process's fault handler is the one that knows the
        /// table.
        #[inline(always)]
        pub(crate) unsafe fn $name(base: *mut u8, addr: u32) -> Result<$t, Fault> {
            let v: u64;
            let flag: u64;
            // SAFETY: one load inside the reservation the caller vouches for. A page that cannot be
            // read faults at the listed instruction, the handler sets x17 and steps over it, and `v`
            // is then whatever the register held and is not looked at.
            unsafe {
                asm!(
                    listed!($instruction),
                    b = in(reg) base,
                    a = in(reg) u64::from(addr),
                    v = lateout(reg) v,
                    out("x17") flag,
                    options(nostack, preserves_flags, readonly),
                );
            }
            if flag != 0 { Err(Fault) } else { Ok(v as $t) }
        }
    };
}
load!(ld8, u8, "ldrb {v:w}, [{b}, {a}]");
load!(ld16, u16, "ldrh {v:w}, [{b}, {a}]");
load!(ld32, u32, "ldr {v:w}, [{b}, {a}]");
load!(ld64, u64, "ldr {v}, [{b}, {a}]");

macro_rules! store {
    ($name:ident, $t:ty, $instruction:literal) => {
        /// One store to the window at `addr`.
        ///
        /// # Safety
        ///
        /// As the loads; and what is stored is the guest's own memory, which nothing on the host
        /// side holds a reference to.
        #[inline(always)]
        pub(crate) unsafe fn $name(base: *mut u8, addr: u32, v: $t) -> Result<(), Fault> {
            let flag: u64;
            // SAFETY: one store inside the reservation the caller vouches for. A page that cannot be
            // written faults at the listed instruction with nothing stored.
            unsafe {
                asm!(
                    listed!($instruction),
                    b = in(reg) base,
                    a = in(reg) u64::from(addr),
                    v = in(reg) u64::from(v),
                    out("x17") flag,
                    options(nostack, preserves_flags),
                );
            }
            if flag != 0 { Err(Fault) } else { Ok(()) }
        }
    };
}
store!(st8, u8, "strb {v:w}, [{b}, {a}]");
store!(st16, u16, "strh {v:w}, [{b}, {a}]");
store!(st32, u32, "str {v:w}, [{b}, {a}]");
store!(st64, u64, "str {v}, [{b}, {a}]");

macro_rules! compare_exchange {
    ($name:ident, $t:ty, $ld:literal, $cmp:literal, $st:literal, $back:literal) => {
        /// Replaces what is at `addr` with `new` if it still holds `expected`, atomically against
        /// every other host thread: `GuestMemory::compareExchange`. Whether it did.
        ///
        /// # Safety
        ///
        /// As the stores.
        #[inline(always)]
        pub(crate) unsafe fn $name(base: *mut u8, addr: u32, expected: $t, new: $t) -> Result<bool, Fault> {
            let flag: u64;
            let failed: u64;
            // SAFETY: a load-exclusive and a store-exclusive inside the reservation the caller
            // vouches for, each listed. x17 is looked at after each, so a load that faulted is not
            // compared and a store that faulted is not retried; the scratch registers are this
            // block's own. Where the compare fails the store is of the bytes just read, under the
            // same exclusive access, so it changes nothing another thread could see and faults
            // where the page cannot be written.
            unsafe {
                asm!(
                    "mov x17, #0",
                    "2:",
                    $ld,
                    "cbnz x17, 5f",
                    $cmp,
                    "b.ne 4f",
                    "3:",
                    $st,
                    "cbnz x17, 5f",
                    "cbnz {s:w}, 2b",
                    "b 5f",
                    "4:",
                    $back,
                    "mov {s:w}, #1",
                    "5:",
                    ext_section!(),
                    ".p2align 3",
                    ".quad 2b",
                    ".quad 3b",
                    ".quad 4b",
                    ".popsection",
                    p = in(reg) base.wrapping_add(addr as usize),
                    e = in(reg) u64::from(expected),
                    n = in(reg) u64::from(new),
                    t = out(reg) _,
                    s = out(reg) failed,
                    out("x17") flag,
                    options(nostack),
                );
            }
            if flag != 0 { Err(Fault) } else { Ok(failed as u32 == 0) }
        }
    };
}
compare_exchange!(
    cas8,
    u8,
    "ldaxrb {t:w}, [{p}]",
    "cmp {t:w}, {e:w}",
    "stlxrb {s:w}, {n:w}, [{p}]",
    "stlxrb {s:w}, {t:w}, [{p}]"
);
compare_exchange!(
    cas16,
    u16,
    "ldaxrh {t:w}, [{p}]",
    "cmp {t:w}, {e:w}",
    "stlxrh {s:w}, {n:w}, [{p}]",
    "stlxrh {s:w}, {t:w}, [{p}]"
);
compare_exchange!(
    cas32,
    u32,
    "ldaxr {t:w}, [{p}]",
    "cmp {t:w}, {e:w}",
    "stlxr {s:w}, {n:w}, [{p}]",
    "stlxr {s:w}, {t:w}, [{p}]"
);
compare_exchange!(cas64, u64, "ldaxr {t}, [{p}]", "cmp {t}, {e}", "stlxr {s:w}, {n}, [{p}]", "stlxr {s:w}, {t}, [{p}]");

macro_rules! exchange {
    ($name:ident, $t:ty, $ld:literal, $st:literal) => {
        /// Puts `new` at `addr` and answers what was there, in one access:
        /// `GuestMemory::exchange`.
        ///
        /// # Safety
        ///
        /// As the stores.
        #[inline(always)]
        pub(crate) unsafe fn $name(base: *mut u8, addr: u32, new: $t) -> Result<$t, Fault> {
            let flag: u64;
            let old: u64;
            // SAFETY: as the compare-and-exchange, with nothing compared.
            unsafe {
                asm!(
                    "mov x17, #0",
                    "2:",
                    $ld,
                    "cbnz x17, 5f",
                    "3:",
                    $st,
                    "cbnz x17, 5f",
                    "cbnz {s:w}, 2b",
                    "5:",
                    ext_section!(),
                    ".p2align 3",
                    ".quad 2b",
                    ".quad 3b",
                    ".popsection",
                    p = in(reg) base.wrapping_add(addr as usize),
                    n = in(reg) u64::from(new),
                    t = out(reg) old,
                    s = out(reg) _,
                    out("x17") flag,
                    options(nostack, preserves_flags),
                );
            }
            if flag != 0 { Err(Fault) } else { Ok(old as $t) }
        }
    };
}
exchange!(xchg8, u8, "ldaxrb {t:w}, [{p}]", "stlxrb {s:w}, {n:w}, [{p}]");
exchange!(xchg32, u32, "ldaxr {t:w}, [{p}]", "stlxr {s:w}, {n:w}, [{p}]");

#[cfg(target_vendor = "apple")]
unsafe extern "C" {
    #[link_name = "\x01section$start$__DATA$__i32_ext"]
    static EXT_START: u64;
    #[link_name = "\x01section$end$__DATA$__i32_ext"]
    static EXT_END: u64;
}

/// How many accesses are listed.
pub fn ext_count() -> usize {
    let start = (&raw const EXT_START).addr();
    let end = (&raw const EXT_END).addr();
    end.saturating_sub(start) >> 3
}

/// Whether `pc` is the address of one of the listed accesses.
///
/// Asked from a signal handler: it reads a table that never changes and calls nothing.
pub fn ext_has(pc: u64) -> bool {
    let mut p = &raw const EXT_START;
    let end = &raw const EXT_END;
    while p < end {
        // SAFETY: `p` is inside the section the linker bounded, which holds whole, aligned u64s:
        // every entry is written by a `.p2align 3` and a `.quad`.
        if unsafe { p.read() } == pc {
            return true;
        }
        p = p.wrapping_add(1);
    }
    false
}

// The bounds of the table, which the linker makes of the section's name: Mach-O's
// `section$start$` and `section$end$` of it (the block above, on an Apple system), and ELF's
// `__start_` and `__stop_`, which a linker on Linux defines for a section whose name is an
// identifier -- as `i32_ext` is, and `__DATA,__i32_ext` is not (`ext_section!`).
#[cfg(target_os = "linux")]
unsafe extern "C" {
    #[link_name = "__start_i32_ext"]
    static EXT_START: u64;
    #[link_name = "__stop_i32_ext"]
    static EXT_END: u64;
}
