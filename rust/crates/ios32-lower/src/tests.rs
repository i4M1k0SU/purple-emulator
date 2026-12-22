//! The lowering, held to records the C++ made.
//!
//! `m32run --lower-diff` is what holds the two lowerings to each other, over everything an app
//! ships and over code made up for the purpose. These are the forms a comment in the lowering is
//! about, each lowered here and held to the sixteen bytes `lowerInsn` of `core/src/lower/ir.cpp`
//! answered for the same encoding at the same address -- so a reader of an arm can see what it
//! makes, and a change to one shows here before the differential is run.

use ios32_ir::{Op, Record};

use crate::capstone::{Decoder, Mode, Unnamed};
use crate::mnemonic::{Access, Form, Mnemonic};
use crate::{Mutation, float, lower_instruction, lower_run, lowered_here, neon, vfp};

fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

fn unhex(text: &str) -> Vec<u8> {
    (0..text.len()).step_by(2).map(|i| u8::from_str_radix(&text[i..i + 2], 16).expect("hex")).collect()
}

/// What a run lowers to: capstone's text for each instruction and its record's bytes.
fn lowered(set: Mode, address: u32, code: &str, mutation: Mutation) -> Vec<(String, String)> {
    let mut out = Vec::new();
    lower_run(&unhex(code), address, set, 16, mutation, |instruction, record| {
        let text = format!(
            "{} {}",
            String::from_utf8_lossy(instruction.mnemonic()),
            String::from_utf8_lossy(instruction.op_str())
        );
        out.push((text.trim_end().to_owned(), hex(&record.to_bytes())));
    })
    .expect("a decoder");
    out
}

/// One run: what it shows, the set, where it is, its bytes, and for each instruction capstone's
/// text and the record the C++ made of it.
type Case = (&'static str, Mode, u32, &'static str, &'static [(&'static str, &'static str)]);

#[rustfmt::skip]
const CASES: &[Case] = &[
    ("the S of adc is the mnemonic's, whatever capstone says", Mode::Arm, 0x1000, "0000a0e00000b0e00000a020", &[
        ("adc r0, r0, r0", "05000e10000000ff00000000ff000400"),
        ("adcs r0, r0, r0", "05000e11000000ff00000000ff000400"),
        ("adchs r0, r0, r0", "05000210000000ff00000000ff000400"),
    ]),
    ("a rotated immediate in two halves is one constant", Mode::Arm, 0x1000, "000ca0e3ff04e0e3010c50e3", &[
        ("mov r0, #0, #24", "02000e0000ffffff00000000ff000400"),
        ("mvn r0, #0xff000000", "03000e0000ffffff000000ffff000400"),
        ("cmp r0, #0x100", "0f000e01ff00ffff00010000ff000400"),
    ]),
    ("add and sub off the pc are addresses", Mode::Arm, 0x1000, "08008fe208004fe208005fe2", &[
        ("add r0, pc, #8", "02000e4000ffffff10100000ff000400"),
        ("sub r0, pc, #8", "02000e4000ffffff04100000ff000400"),
        ("subs r0, pc, #8", "06000e01000fffff08000000ff000400"),
    ]),
    ("a move of the pc is a constant, and keeps the shift it came with", Mode::Arm, 0x1000, "0f00a0e10f01a0e11f03e0e1", &[
        ("mov r0, pc", "02000e4000ffffff08100000ff000400"),
        ("lsl r0, pc, #2", "15000e0000ff0fff00000000ff020400"),
        ("mvn r0, pc, lsl r3", "03000e6000ffff031010000000000400"),
    ]),
    ("an index taken away, by the scale or by the operand", Mode::Arm, 0x1000, "012054e70120d4e7012114e7", &[
        ("ldrb r2, [r4, -r1]", "41000e1c020401ff00000000ff000400"),
        ("ldrb r2, [r4, r1]", "41000e14020401ff00000000ff000400"),
        ("ldr r2, [r4, -r1, lsl #2]", "40000e1c020401ff0000000000020400"),
    ]),
    ("a post-index: an immediate either way, a register shifted", Mode::Arm, 0x1000, "081016e4081096e4812190e6812110e6", &[
        ("ldr r1, [r6], #-8", "40000e0a0106ffff08000000ff000400"),
        ("ldr r1, [r6], #8", "40000e020106ffff08000000ff000400"),
        ("ldr r2, [r0], r1, lsl #3", "40000e12020001ff0000000000030400"),
        ("ldr r2, [r0], -r1, lsl #3", "40000e1a020001ff0000000000030400"),
    ]),
    ("a literal load is an address", Mode::Arm, 0x1000, "08109fe508101fe5", &[
        ("ldr r1, [pc, #8]", "40000e44010fffff10100000ff000400"),
        ("ldr r1, [pc, #-8]", "40000e44010fffff04100000ff000400"),
    ]),
    ("a load into its own base writes nothing back", Mode::Arm, 0x1000, "005095e40450b5e50450a5e5", &[
        ("ldr r5, [r5], #0", "40000e000505ffff00000000ff000400"),
        ("ldr r5, [r5, #4]!", "40000e040505ffff04000000ff000400"),
        ("str r5, [r5, #4]!", "46000e060505ffff04000000ff000400"),
    ]),
    ("block moves: push, pop, and the four directions", Mode::Arm, 0x1000, "10402de91080bde8060090e80600a0e9060030e8060010e9", &[
        ("push {r4, lr}", "4b000e02ff0dffff10400000ff000403"),
        ("pop {r4, pc}", "4a000e02ff0dffff10800000ff000400"),
        ("ldm r0, {r1, r2}", "4a000e00ff00ffff06000000ff000400"),
        ("stmib r0!, {r1, r2}", "4b000e02ff00ffff06000000ff000401"),
        ("ldmda r0!, {r1, r2}", "4a000e02ff00ffff06000000ff000402"),
        ("ldmdb r0, {r1, r2}", "4a000e00ff00ffff06000000ff000403"),
    ]),
    ("a shift by a register, and ARM's shifted move", Mode::Arm, 0x1000, "5102b0e18404a0e16000a0e1", &[
        ("asrs r0, r1, r2", "17000e2100ff010200000000ff000400"),
        ("lsl r0, r4, #9", "15000e0000ff04ff00000000ff090400"),
        ("rrx r0, r0", "19000e0000ff00ff00000000ff000400"),
    ]),
    ("the multiplies", Mode::Arm, 0x1000, "910200e0913220e0920381e0820360e1121350e7", &[
        ("mul r0, r1, r2", "1a000e00000102ff00000000ff000400"),
        ("mla r0, r1, r2, r3", "1b000e000001020300000000ff000400"),
        ("umull r0, r1, r2, r3", "1d000e000002030100000000ff000400"),
        ("smulbb r0, r2, r3", "23000e00000203ff00000000ff000400"),
        ("smmla r0, r2, r3, r1", "28000e000002030100000000ff000400"),
    ]),
    ("extensions, bit fields, saturation", Mode::Arm, 0x1000, "7104efe67200a1e65102e0e71f02c0e71100a5e6", &[
        ("uxtb r0, r1, ror #8", "34000e0000ff01ff0000000003080400"),
        ("sxtab r0, r1, r2", "3a000e00000102ff00000000ff000400"),
        ("ubfx r0, r1, #4, #1", "30000e0000ff01ff04010000ff000400"),
        ("bfc r0, #0, #1", "33000e0000ffffff00010000ff000400"),
        ("ssat r0, #6, r1", "fc000e0000ff01ff06000000ff000400"),
    ]),
    ("the exclusive pairs and swp", Mode::Arm, 0x1000, "9f0f92e1901f82e19f0fb2e1901fa2e1910002e1", &[
        ("ldrex r0, [r2]", "4c000e000002ffff00000000ff000400"),
        ("strex r1, r0, [r2]", "4f000e00010200ff00000000ff000400"),
        ("ldrexd r0, r1, [r2]", "f9000e000002ff0100000000ff000400"),
        ("strexd r1, r0, r1, [r2]", "fa000e000102000100000000ff000400"),
        ("swp r0, r1, [r2]", "d8000e00000201ff00000000ff000400"),
    ]),
    ("the thread register, the armv6 barriers, the flags moved", Mode::Arm, 0x1000, "700f1deeba0f07ee9a0f07ee950f07ee150f07ee500f1dee00000fe100f028e100f024e1", &[
        ("mrc p15, #0, r0, c13, c0, #3", "fb000e0000ffffff00000000ff000400"),
        ("mcr p15, #0, r0, c7, c10, #5", "5f000e00ffffffff00000000ff000400"),
        ("mcr p15, #0, r0, c7, c10, #4", "5f000e00ffffffff00000000ff000401"),
        ("mcr p15, #0, r0, c7, c5, #4", "5f000e00ffffffff00000000ff000402"),
        ("mcr p15, #0, r0, c7, c5, #0", "01000e00ffffffff00000000ff000400"),
        // TPIDRURW, which the C++ left unsupported (imm 0x6e, capstone's number for MRC): read as an
        // iPhone 5 reads it, where the answers are the iPhone's (`ios32_ir::answers`).
        ("mrc p15, #0, r0, c13, c0, #2", "1f010e0000ffffff00000000ff000400"),
        ("mrs r0, apsr", "61000e0000ffffff00000000ff000400"),
        ("msr apsr_nzcvq, r0", "62000e00ffff00ff00000000ff000401"),
        ("msr apsr_g, r0", "62000e00ffff00ff00000000ff000402"),
    ]),
    ("calls out and stops", Mode::Arm, 0x1000, "800000ef700020e1f000f0e700f020e35ff07ff5", &[
        ("svc #0x80", "5c000e00ffffffff80000000ff000400"),
        ("bkpt #0", "5d000e00ffffffff00000000ff000400"),
        ("udf #0", "5e000e00ffffffff00000000ff000400"),
        ("nop", "01000e00ffffffff00000000ff000400"),
        ("dmb sy", "5f000e00ffffffff00000000ff000400"),
    ]),
    ("branches", Mode::Arm, 0x1000, "000000ea0000001b000000fa31ff2fe11eff2fe1", &[
        ("b #0x1008", "53000e00ffffffff08100000ff000400"),
        ("blne #0x100c", "54000100ffffffff0c100000ff000400"),
        ("blx #0x1010", "55000e00ffffffff10100000ff000400"),
        ("blx r1", "57000e00ffff01ff00000000ff000400"),
        ("bx lr", "56000e00ffff0eff00000000ff000400"),
    ]),
    ("what is not taken carries capstone's number", Mode::Arm, 0x1000, "03f020e3100f10ee", &[
        ("wfi", "00000e00ffffffff3f000000ff000400"),
        ("mrc p15, #0, r0, c0, c0, #0", "00000e00ffffffff6e000000ff000400"),
    ]),
    ("a literal load and an adr two bytes past a word", Mode::Thumb, 0x2002, "014801a0", &[
        ("ldr r0, [pc, #4]", "40000ec4000fffff08200000ff000200"),
        ("adr r0, #4", "02000ec000ffffff0c200000ff000200"),
    ]),
    ("the backward adr", Mode::Thumb, 0x2002, "aff20400", &[
        ("subw r0, pc, #4", "02000ec000ffffff00200000ff000400"),
    ]),
    ("an it block: the it is a nop that runs always", Mode::Thumb, 0x2000, "0cbf01200020", &[
        ("ite eq", "01000e80ffffffff00000000ff000200"),
        ("moveq r0, #1", "0200008000ffffff01000000ff000200"),
        ("movne r0, #0", "0200018000ffffff00000000ff000200"),
    ]),
    ("the same two with no it", Mode::Thumb, 0x2000, "01200020", &[
        ("movs r0, #1", "02000e8100ffffff01000000ff000200"),
        ("movs r0, #0", "02000e8100ffffff00000000ff000200"),
    ]),
    ("table branches off the pc, cbz", Mode::Thumb, 0x2000, "dfe800f0d1e812f010b1", &[
        ("tbb [pc, r0]", "5a000ec0ff0f00ff04200000ff000400"),
        ("tbh [r1, r2, lsl #1]", "5b000e80ff0102ff00000000ff000400"),
        ("cbz r0, #0x2010", "58000e80ff00ffff10200000ff000200"),
    ]),
    ("a pop of the pc alone, thumb's shifts", Mode::Thumb, 0x2000, "5df804fba404a140", &[
        ("ldr pc, [sp], #4", "40000e820f0dffff04000000ff000400"),
        ("lsls r4, r4, #0x12", "15000e8104ff04ff00000000ff120200"),
        ("lsls r1, r4", "15000ea101ff010400000000ff000200"),
    ]),
    ("what is not taken in Thumb says it was read as Thumb", Mode::Thumb, 0x2000, "30bf01df", &[
        ("wfi", "00000e80ffffffff3f000000ff000200"),
        ("svc #1", "5c000e80ffffffff01000000ff000200"),
    ]),
    ("an encoding with no name ends a run", Mode::Thumb, 0x2000, "0120ffffffff", &[
        ("movs r0, #1", "02000e8100ffffff01000000ff000200"),
    ]),
    ("lane by lane, by a lane, against a lane's constant, of bits", Mode::Arm, 0x1000, "e40862f2e009e2f35f27c3f2120101f2120201f3540812f2", &[
        ("vadd.i32 q8, q9, q10", "80000e00101214ff00000000ff000405"),
        ("vmul.f32 q8, q9, d0[1]", "82000e00101200ff01000000ff00043d"),
        ("vorr.i32 q9, #0x3f000000", "b3000e0012ffffff0000003fff000405"),
        ("vand d0, d1, d2", "85000e00000102ff00000000ff000404"),
        ("vqsub.u8 d0, d1, d2", "b7000e00000102ff00000000ff000410"),
        ("vtst.16 q0, q1, q2", "b8000e00000204ff00000000ff000403"),
    ]),
    ("widening multiplies by a lane, comparisons with nought, the estimates", Mode::Arm, 0x1000, "020c91f26a0291f2440322f20101b1f3540112f3540f02f28105bbf3", &[
        ("vmull.s16 q0, d1, d2", "b0000e00000102ff00000000ff00040b"),
        ("vmlal.s16 q0, d1, d2[3]", "b1000e00000102ff03000000ff00042b"),
        ("vcgt.s32 q0, q1, q2", "92000e00000204ff00000000ff00044d"),
        ("vceq.i8 d0, d1, #0", "92000e000001ffff00000000ff000400"),
        ("vbsl q0, q1, q2", "8a000e00000204ff00000000ff000407"),
        ("vrecps.f32 q0, q1, q2", "a2000e00000204ff00000000ff00041d"),
        ("vrsqrte.f32 d0, d1", "a3000e0000ff01ff00000000ff00041c"),
    ]),
    ("a window counted in bytes, reversals, narrowings, the complement", Mode::Arm, 0x1000, "ea24b6f28100b4f30202b6f37000c0f3c205b0f36002f2f3", &[
        ("vext.32 q1, q11, q13, #1", "9e000e0002161aff04000000ff000401"),
        ("vrev32.16 d0, d1", "9f000e0000ff01ff00000000ff000442"),
        ("vmovn.i32 d0, q1", "98000e0000ff02ff00000000ff000402"),
        ("vmvn.i32 q8, #0x80", "93000e0010ffffff7fffffffff000405"),
        ("vmvn q0, q1", "89000e0000ff02ff00000000ff000407"),
        ("vqmovun.s16 d16, q8", "97000e0010ff10ff02000000ff000400"),
    ]),
    ("a lane to and from a core register, constants, a broadcast", Mode::Arm, 0x1000, "700b10ee104b20ee5000c0f3500f87f2520122f2900ba0ee030cf6f30100b2f3c201b6f3", &[
        ("vmov.s16 r0, d0[1]", "a5000e0000ff00ff01000000ff00040a"),
        ("vmov.32 d0[1], r4", "a6000e0000ff04ff01000000ff000404"),
        ("vmov.i32 q8, #0x80", "93000e0010ffffff80000000ff000405"),
        ("vmov.f32 q0, #1.000000e+00", "93000e0000ffffff0000803fff00041d"),
        ("vorr q0, q1, q1", "86000e00000202ff00000000ff000405"),
        ("vdup.32 q8, r0", "95000e0010ff00ff00000000ff000405"),
        ("vdup.16 d16, d3[1]", "96000e0010ff03ff01000000ff000402"),
        ("vswp d0, d1", "ad000e0000ff01ff00000000ff000406"),
        ("vzip.16 q0, q1", "9c000e0000ff02ff00000000ff000403"),
    ]),
    ("shifts, narrowing and widening, and their directions", Mode::Arm, 0x1000, "520898f35200bdf3520898f25205a3f2420424f25206a3f311019ef2120898f20103b2f3110a8bf21105a4f3", &[
        ("vqrshrun.s32 d0, q1, #8", "b5000e0000ff02ff08000000ff020402"),
        ("vshr.u32 q0, q1, #3", "b9000e0000ff02ff03000000ff000415"),
        ("vrshrn.i32 d0, q1, #8", "9a000e0000ff02ff08000000ff000402"),
        ("vshl.i32 q0, q1, #3", "bc000e0000ff02ff03000000ff000405"),
        ("vshl.s32 q0, q1, q2", "bd000e00000204ff00000000ff00040d"),
        ("vqshlu.s32 q0, q1, #3", "df000e0000ff02ff03000000ff02040d"),
        ("vsra.s16 d0, d1, #2", "be000e0000ff01ff02000000ff00040a"),
        ("vshrn.i32 d0, q1, #8", "bf000e0000ff02ff08000000ff000402"),
        ("vshll.i8 q0, d1, #8", "c0000e0000ff01ff08000000ff000401"),
        ("vshll.s8 q0, d1, #3", "c0000e0000ff01ff03000000ff000409"),
        ("vsli.32 d0, d1, #4", "cd000e0000ff01ff04000000ff000404"),
    ]),
    ("widths that change, by a lane, and the table", Mode::Arm, 0x1000, "020192f2020281f3040492f34202b4f3020a01f3440722f24a0c92f3020da1f2020581f3120711f2440022f3fa8178f2540132f30309b1f3", &[
        ("vaddw.s16 q0, q1, d2", "a0000e00000202ff00000000ff00040d"),
        ("vsubl.u8 q0, d1, d2", "c2000e00000102ff00000000ff000411"),
        ("vraddhn.i32 d0, q1, q2", "c4000e00000204ff02000000ff000402"),
        ("vpaddl.s16 q0, q1", "c5000e0000ff02ff00000000ff00040b"),
        ("vpmax.u8 d0, d1, d2", "c7000e00000102ff00000000ff000410"),
        ("vabd.s32 q0, q1, q2", "c9000e00000204ff00000000ff00040d"),
        ("vqdmulh.s16 q0, q1, d2[1]", "e1000e00000202ff01000000ff00042b"),
        ("vqdmull.s32 q0, d1, d2", "e3000e00000102ff00000000ff00040d"),
        ("vabal.u8 q0, d1, d2", "e7000e00000102ff00000000ff000411"),
        ("vaba.s16 d0, d1, d2", "e8000e00000102ff00000000ff00040a"),
        ("vhadd.u32 q0, q1, q2", "da000e00000204ff00000000ff000415"),
        ("vorn q12, q12, q13", "ca000e0018181aff00000000ff000405"),
        ("vbif q0, q1, q2", "cc000e00000204ff00000000ff000407"),
        ("vtbl.8 d0, {d1, d2}, d3", "cf000e0000ff03ff01000000ff020400"),
    ]),
    ("conversions, of halves too and to fixed point", Mode::Arm, 0x1000, "4206bbf30107b6f30206b6f3520fb0f2", &[
        ("vcvt.f32.s32 q0, q1", "a8000e0000ff02ff00000000ff000405"),
        ("vcvt.f32.f16 q0, d1", "ee000e0000ff01ff00000000ff00041d"),
        ("vcvt.f16.f32 d0, q1", "ee000e0000ff02ff01000000ff00041c"),
        ("vcvt.s32.f32 q0, q1, #0x10", "d1000e0000ff02ff10000000ff000421"),
    ]),
    ("structures: a broadcast, a lane, a stride, two passes, a post-index", Mode::Arm, 0x1000, "9d0a20f4af4ce0f48f988df46f05a0f48f0121f40f0322f4050749f44d0ea3f4", &[
        ("vld1.32 {d0, d1}, [r0:0x40]!", "a9000e02ff00ffff00000000ff020404"),
        ("vld1.32 {d20[], d21[]}, [r0]", "a7000e00ff00ffff14000000ff020404"),
        ("vst1.32 {d9[1]}, [sp]", "af000e00090dffff01000000ff000404"),
        ("vld2.16 {d0[1], d2[1]}, [r0]", "ef000e000000ff020100000002000402"),
        ("vld4.32 {d0, d2, d4, d6}, [r1]", "ba000e00ff01ff020000000004040404"),
        ("vld2.8 {d0, d1, d2, d3}, [r2]", "ba000e00ff02ff020000000002040400"),
        ("vst1.8 {d16}, [sb], r5", "aa000e02ff0905ff10000000ff010400"),
        ("vld3.16 {d0[], d1[], d2[]}, [r3]!", "f1000e020003ff010000000003000402"),
    ]),
    ("what no form takes, and what a refused list leaves behind", Mode::Arm, 0x1000, "818a80fee00ab6ee020e81f24de160f44fe160f4", &[
        ("vmaxnm.f32 s16, s1, s2", "ab000e00ffffffff6f010000ff000400"),
        // ARMv8's VRINTZ, where this was VCVTB until VCVT_F16 took it.
        ("vrintz.f32 s0, s1", "ab000e00ffffffffad010000ff000400"),
        ("vmull.p8 q0, d1, d2", "ac000e00ffffffff7d010000ff000400"),
        ("vld4.16 {d30, d0, d2, d4}, [r0]!", "ac000e02ffffffff68010000ff000402"),
        ("vld4.16 {d30, d0, d2, d4}, [r0]", "ac000e00ffffffff68010000ff000402"),
    ]),
    ("a register to and from memory, and a literal folded into an address", Mode::Arm, 0x1000, "020b9fed020a1fed021b01ed000a93ed", &[
        ("vldr d0, [pc, #8]", "63000e44000fffff10100000ff000401"),
        ("vldr s0, [pc, #-8]", "63000e44000fffff04100000ff000400"),
        ("vstr d1, [r1, #-8]", "64000e0c0101ffff08000000ff000401"),
        ("vldr s0, [r3]", "63000e040003ffff00000000ff000400"),
    ]),
    ("a literal two bytes past a word, from the aligned pc", Mode::Thumb, 0x2002, "9fed020b1fed020a", &[
        ("vldr d0, [pc, #8]", "63000ec4000fffff0c200000ff000401"),
        ("vldr s0, [pc, #-8]", "63000ec4000fffff00200000ff000400"),
    ]),
    ("the block moves, and the deprecated ones a word longer", Mode::Arm, 0x1000, "048b2ded048bbdec040ab0ec030b90ec030b20ed", &[
        ("vpush {d8, d9}", "66000e0aff0dffff08000000ff020401"),
        ("vpop {d8, d9}", "65000e02ff0dffff08000000ff020401"),
        ("vldmia r0!, {s0, s1, s2, s3}", "65000e02ff00ffff00000000ff040400"),
        ("fldmiax r0, {d0}", "65000e00ff00ffff00000000ff010403"),
        ("fstmdbx r0!, {d0}", "66000e0aff00ffff00000000ff010403"),
    ]),
    ("a move across the two register files, a pair at a time too", Mode::Arm, 0x1000, "900a10ee900a00ee120b51ec120b41ec100a41ec100a51ec", &[
        ("vmov r0, s1", "69000e0000ff01ff00000000ff000400"),
        ("vmov s1, r0", "6a000e0001ff00ff00000000ff000400"),
        ("vmov r0, r1, d2", "6b000e0000ff020100000000ff000400"),
        ("vmov d2, r0, r1", "6c000e00020001ff00000000ff000400"),
        ("vmov s0, s1, r0, r1", "d6000e00000001ff00000000ff000400"),
        ("vmov r0, r1, s0, s1", "d7000e0000ff000100000000ff000400"),
    ]),
    ("a constant of each precision, and a move within the file", Mode::Arm, 0x1000, "000ab7ee000bb7ee410bb0ee600ab0ee", &[
        ("vmov.f32 s0, #1.000000e+00", "68000e0000ffffff0000803fff000400"),
        ("vmov.f64 d0, #1.000000e+00", "68000e0000ffffff0000f03fff000401"),
        ("vmov.f64 d0, d1", "67000e0000ff01ff00000000ff000401"),
        ("vmov.f32 s0, s1", "67000e0000ff01ff00000000ff000400"),
    ]),
    ("a comparison, against nought too; the status register, whole and as four flags", Mode::Arm, 0x1000, "600ab4eec00bb5ee100af1ee10faf1ee100ae1ee", &[
        ("vcmp.f32 s0, s1", "7e000e00ff0001ff00000000ff000400"),
        ("vcmpe.f64 d0, #0", "7e000e00ff00ffff00000000ff000407"),
        ("vmrs r0, fpscr", "d4000e0000ffffff00000000ff000400"),
        ("vmrs apsr_nzcv, fpscr", "7f000e01ffffffff00000000ff000400"),
        ("vmsr fpscr, r0", "d5000e00ffff00ff00000000ff000400"),
    ]),
    ("conversions, to fixed point too, and the arithmetic", Mode::Arm, 0x1000, "e00ab7ee410bbdeec80abeee020b31ee600ab1eec10bb1ee", &[
        ("vcvt.f64.f32 d0, s1", "7d000e0000ff01ff00000000ff000410"),
        ("vcvtr.s32.f64 s0, d1", "7d000e0000ff01ff00000000ff0004a2"),
        ("vcvt.s32.f32 s0, s0, #0x10", "08010e0000ff00ff10000000ff000420"),
        ("vadd.f64 d0, d1, d2", "6d000e00000102ff00000000ff000401"),
        ("vneg.f32 s0, s1", "72000e0000ff01ff00000000ff000400"),
        ("vsqrt.f64 d0, d1", "74000e0000ff01ff00000000ff000401"),
    ]),
];

#[test]
fn each_form_lowers_to_the_record_the_cxx_made() {
    for &(what, set, address, code, want) in CASES {
        let got = lowered(set, address, code, Mutation::None);
        let want: Vec<_> = want.iter().map(|&(text, record)| (text.to_owned(), record.to_owned())).collect();
        assert_eq!(got, want, "{what}");
    }
}

#[test]
fn every_set_is_lowered_in_one_run() {
    // vadd.f32 s0, s1, s2; add r0, r1, r2; vadd.i32 q8, q0, q1; fldmiax r0, {d0}; vmull.p8 q0, d1, d2
    let got = lowered(Mode::Arm, 0x1000, "810a30ee020081e0420860f2030b90ec020e81f2", Mutation::None);
    let ops: Vec<_> = got
        .iter()
        .map(|(text, record)| {
            let record = Record::from_bytes(unhex(record).as_slice().try_into().expect("sixteen bytes"));
            (text.as_str(), record.opcode())
        })
        .collect();
    assert_eq!(
        ops,
        [
            ("vadd.f32 s0, s1, s2", Some(Op::Vadd)),
            ("add r0, r1, r2", Some(Op::Add)),
            ("vadd.i32 q8, q0, q1", Some(Op::VnAdd)),
            ("fldmiax r0, {d0}", Some(Op::Vldm)),
            ("vmull.p8 q0, d1, d2", Some(Op::NeonTodo))
        ]
    );
}

#[test]
fn an_encoding_with_no_name_is_a_blank_record_of_its_size_and_set() {
    for (set, bytes, want) in [
        (Mode::Arm, "fffffff7", "00000e00ffffffff00000000ff000400"),
        (Mode::Thumb, "ffff", "00000e80ffffffff00000000ff000200"),
    ] {
        let decoder = Decoder::open(set, Unnamed::IsFiller).expect("a decoder");
        let run = decoder.decode(&unhex(bytes), 0x1000, 1);
        let filler = run.get(0).expect("the filler");
        let record = lower_instruction(&filler, set, Mutation::None);
        assert_eq!(hex(&record.to_bytes()), want);
    }
}

#[test]
fn every_fault_changes_some_record_and_none_changes_nothing() {
    let all = |mutation| -> Vec<_> {
        CASES.iter().map(|&(_, set, address, code, _)| lowered(set, address, code, mutation)).collect()
    };
    let honest = all(Mutation::None);
    for (number, (mutation, name)) in (1u32..).zip(Mutation::ALL) {
        // A fault of the code map's leaves every record of a run as it was: no run has a map.
        assert_eq!(all(mutation) == honest, mutation.of_the_map(), "{name}");
        assert_eq!(Mutation::from_number(number), mutation, "{name}");
    }
    assert_eq!(Mutation::from_number(0), Mutation::None);
    assert_eq!(Mutation::from_number(33), Mutation::None);
    assert_eq!(Mutation::from_number(u32::MAX), Mutation::None);
}

/// The opcodes an arm can write for a form, each named.
fn written_by(form: Form) -> Vec<Op> {
    match form {
        // An address off the pc is written as a move.
        Form::Arithmetic { op, .. } => vec![op, Op::Mov],
        Form::Move(op)
        | Form::Compare(op)
        | Form::MoveHalf(op)
        | Form::Shift(op)
        | Form::Unary(op)
        | Form::Extend(op)
        | Form::Multiply(op)
        | Form::MultiplyAccumulate(op)
        | Form::MultiplyLong(op)
        | Form::MultiplyHalves(op)
        | Form::MultiplyHalvesAccumulate(op)
        | Form::MultiplyHalvesLong(op)
        | Form::Saturate(op)
        | Form::SaturateHalves(op)
        | Form::Pack(op)
        | Form::ThreeRegisters(op)
        | Form::SaturatingArithmetic(op)
        | Form::BitfieldExtract(op)
        | Form::Memory { op, .. }
        | Form::Exclusive { op, .. }
        | Form::Swap(op)
        | Form::Branch(op)
        | Form::CompareBranch(op)
        | Form::TableBranch(op)
        | Form::Call(op) => vec![op],
        Form::RotateWithCarry => vec![Op::Rrx],
        Form::Parallel(_) => vec![Op::Parallel],
        Form::SumOfDifferencesAccumulate => vec![Op::Usada8],
        Form::Undefined => vec![Op::Udf],
        Form::Address => vec![Op::Mov],
        Form::BitfieldInsert => vec![Op::Bfi],
        Form::BitfieldClear => vec![Op::Bfc],
        Form::ClearExclusive => vec![Op::Clrex],
        Form::Push => vec![Op::Stm],
        Form::Pop => vec![Op::Ldm],
        Form::Block { access, .. } => vec![match access {
            Access::Load => Op::Ldm,
            Access::Store => Op::Stm,
        }],
        Form::BranchLinkExchange => vec![Op::BlxImm, Op::BlxReg],
        Form::BranchExchange => vec![Op::Bx],
        Form::IfThen | Form::Nothing => vec![Op::Nop],
        Form::Barrier(_) => vec![Op::Barrier],
        Form::CoprocessorWrite => vec![Op::Barrier, Op::Nop, Op::McrTpidrurw],
        Form::CoprocessorRead => vec![Op::MrcTpidruro, Op::MrcTpidrurw],
        Form::StatusRead => vec![Op::Mrs],
        Form::StatusWrite => vec![Op::Msr],
        Form::Preload => vec![Op::Pld],
    }
}

/// The opcodes a scalar floating-point form can write.
fn scalar_written_by(form: vfp::Form) -> Vec<Op> {
    match form {
        vfp::Form::Transfer(Access::Load) => vec![Op::Vldr],
        vfp::Form::Transfer(Access::Store) => vec![Op::Vstr],
        vfp::Form::List(vfp::List { access: Access::Load, .. }) => vec![Op::Vldm],
        vfp::Form::List(vfp::List { access: Access::Store, .. }) => vec![Op::Vstm],
        vfp::Form::Move => vec![
            Op::VmovCoresToSs,
            Op::VmovSsToCores,
            Op::VmovSToCore,
            Op::VmovCoreToS,
            Op::VmovDToCores,
            Op::VmovCoresToD,
            Op::VmovReg,
            Op::VmovImm,
        ],
        vfp::Form::Compare { .. } => vec![Op::Vcmp],
        vfp::Form::StatusRead => vec![Op::Vmrs, Op::VmrsCore],
        vfp::Form::StatusWrite => vec![Op::Vmsr],
        vfp::Form::Convert { .. } => vec![Op::Vcvt],
        vfp::Form::ConvertFixed => vec![Op::VcvtFix],
        vfp::Form::ConvertHalf { .. } => vec![Op::VcvtF16],
        vfp::Form::Arithmetic(op) | vfp::Form::Unary(op) => vec![op],
    }
}

/// The opcodes a NEON form can write.
fn vector_written_by(form: neon::Form) -> Vec<Op> {
    use neon::Form;
    match form {
        Form::Elementwise { op, .. }
        | Form::BitwiseImmediate(op)
        | Form::Saturating(op)
        | Form::MultiplyLong(op)
        | Form::Unary(op)
        | Form::Estimate { op, .. }
        | Form::ShiftByRegister(op)
        | Form::ShiftRightAccumulate(op)
        | Form::Permute(op)
        | Form::PairwiseAddLong(op)
        | Form::PairwiseMinMax(op)
        | Form::DoublingMultiplyHigh(op)
        | Form::DoublingMultiplyLong(op)
        | Form::AbsoluteDifferenceLong(op)
        | Form::Halving(op)
        | Form::Insert(op)
        | Form::ShiftInsert { op, .. }
        | Form::Table(op) => vec![op],
        Form::TestBits => vec![Op::VnTst],
        Form::PairwiseAdd => vec![Op::VnPadd],
        Form::Compare(_) => vec![Op::VnCmp],
        Form::Select => vec![Op::VnBsl],
        Form::Extract => vec![Op::VnExt],
        Form::Reverse(_) => vec![Op::VnRev],
        Form::Narrow => vec![Op::VnMovn],
        Form::Not => vec![Op::VnMovi, Op::VnMvn],
        Form::LaneToCore => vec![Op::VnToCore],
        Form::CoreToLane => vec![Op::VnFromCore],
        Form::Move => vec![Op::VnMovi, Op::VnMov],
        Form::SaturatingShiftRightNarrow { .. } => vec![Op::VnQrshrn, Op::VnQshrn],
        Form::ShiftRight => vec![Op::VnShr],
        Form::RoundingShiftRight { .. } => vec![Op::VnRshr, Op::VnRshrn],
        Form::Swap => vec![Op::VnSwp],
        Form::AddWide => vec![Op::VnAddw],
        Form::SaturatingNarrow { .. } => vec![Op::VnQmovn],
        Form::Duplicate => vec![Op::VnDup, Op::VnDupLane],
        Form::Convert => vec![Op::VnCvt],
        Form::ShiftLeft => vec![Op::VnShl],
        Form::SaturatingShiftLeft { .. } => vec![Op::VnQshl],
        Form::ShiftRightNarrow => vec![Op::VnShrn],
        Form::ShiftLeftLong => vec![Op::VnShll],
        Form::MoveLong => vec![Op::VnMovl],
        Form::SubtractLong { .. } => vec![Op::VnSubl, Op::VnSubw],
        Form::HighHalf { .. } => vec![Op::VnAddhn],
        Form::ConvertHalf => vec![Op::VnCvtF16],
        Form::AbsoluteDifference => vec![Op::VnAbd],
        Form::AbsoluteDifferenceAccumulate => vec![Op::VnAba],
        Form::OrNot => vec![Op::VnOrn],
        Form::ConvertFixed => vec![Op::VnCvtFix],
        Form::Structure { access: Access::Load, .. } => {
            vec![Op::VnLd1, Op::VnLd1Dup, Op::VnLd1Lane, Op::VnLdn, Op::VnLdnDup, Op::VnLdnLane]
        }
        // A broadcast is a load's record whatever the instruction.
        Form::Structure { access: Access::Store, .. } => {
            vec![Op::VnSt1, Op::VnSt1Lane, Op::VnStn, Op::VnStnLane, Op::VnLd1Dup, Op::VnLdnDup]
        }
    }
}

/// The literals of a table in a source file: every other piece between quotes, from the head of
/// the function named to its last arm.
fn stems_of<'s>(source: &'s str, head: &str, last_arm: &str) -> Vec<&'s str> {
    let start = source.find(head).expect("the table");
    let end = start + source[start..].find(last_arm).expect("its last arm");
    source[start..end].split('"').skip(1).step_by(2).collect()
}

#[test]
fn the_opcodes_the_forms_write_are_the_ones_said_to_be_lowered_here() {
    use std::collections::BTreeSet;

    // Every stem of the integer table, read out of its source.
    let stems = stems_of(include_str!("mnemonic.rs"), "pub fn named(", "_ => return None,");
    assert!(stems.len() > 150, "{}", stems.len());

    let mut written = BTreeSet::from([Op::Unsupported]);
    for stem in &stems {
        let form = Form::named(stem.as_bytes()).unwrap_or_else(|| panic!("{stem} is in the table"));
        assert_eq!(Mnemonic::of(stem.as_bytes()).form(), Some(form), "{stem}");
        written.extend(written_by(form));
    }
    // And of the floating point's and NEON's, and the two records of what neither takes.
    let scalar = stems_of(include_str!("vfp.rs"), "pub fn named(", "_ => &[],");
    let vector = stems_of(include_str!("neon.rs"), "pub fn named(", "_ => &[],");
    assert!(scalar.len() > 30 && vector.len() > 100, "{} {}", scalar.len(), vector.len());
    for stem in scalar.iter().chain(&vector) {
        let forms = float::Forms::named(stem.as_bytes()).unwrap_or_else(|| panic!("{stem} is a stem"));
        written.extend(forms.scalar.iter().flat_map(|&form| scalar_written_by(form)));
        written.extend(forms.vector.iter().flat_map(|&form| vector_written_by(form)));
    }
    written.extend([Op::VfpTodo, Op::NeonTodo]);
    let said: BTreeSet<Op> = (0..=u16::MAX).map_while(Op::from_u16).filter(|&op| lowered_here(op)).collect();
    let names = |ops: &BTreeSet<Op>| ops.iter().map(|op| op.name()).collect::<Vec<_>>();
    assert_eq!(names(&written), names(&said));
    // And a record is the size ios32-ir says one is.
    assert_eq!(size_of::<Record>(), 16);
}

/// A vector form never meets what a scalar one left behind: of the scalar forms that leave
/// something, only `vmov`'s shares its stem with vector forms, and every record those make
/// writes the `extra` that is all it leaves. `float::lower` relies on this, and says so.
#[test]
fn a_vector_form_never_meets_what_a_scalar_one_left() {
    let stems = stems_of(include_str!("vfp.rs"), "pub fn named(", "_ => &[],");
    let shared: Vec<&str> = stems
        .iter()
        .copied()
        .filter(|stem| {
            let forms = float::Forms::named(stem.as_bytes()).expect("a stem");
            let leaves = forms
                .scalar
                .iter()
                .any(|form| matches!(form, vfp::Form::Transfer(_) | vfp::Form::List(_) | vfp::Form::Move));
            leaves && !forms.vector.is_empty()
        })
        .collect();
    assert_eq!(shared, ["vmov"]);
    assert_eq!(neon::Form::named(b"vmov"), [neon::Form::LaneToCore, neon::Form::CoreToLane, neon::Form::Move]);
    // Each of those three, and the scalar `vmov`, on what each takes: every record has its extra
    // made by the form, as a record that refused would show in its place.
    let got = lowered(Mode::Arm, 0x1000, "700b10ee104b20ee5000c0f3500f87f2520122f2000ab7ee", Mutation::None);
    let refused = |(_, record): &(String, String)| {
        let record = Record::from_bytes(unhex(record).as_slice().try_into().expect("sixteen bytes"));
        matches!(record.opcode(), Some(Op::VfpTodo | Op::NeonTodo))
    };
    assert!(!got.iter().any(refused), "{got:?}");
}

#[test]
fn a_stem_no_table_has_is_not_taken_and_says_which_instruction_it_was() {
    // wfi, which capstone names and no arm takes: its number is in the record.
    let got = lowered(Mode::Arm, 0x1000, "03f020e3", Mutation::None);
    let (text, record) = &got[0];
    assert_eq!(text, "wfi");
    let bytes = unhex(record);
    let record = Record::from_bytes(bytes.as_slice().try_into().expect("sixteen bytes"));
    assert_eq!((record.opcode(), record.rd, record.cond), (Some(Op::Unsupported), 0xFF, 14));
    assert_ne!({ record.imm }, 0);
}

/// What an iPhone 5 was asked about (tools/devprobe) and no lowering took until December 2026, each
/// a record now: VCVTB and VCVTT, VCVT of a halfword's fixed point, VACGE and VACGT, VQRSHL, the
/// estimates of words, and TPIDRURW read and written -- and VMRS of a register user code may not
/// read, which nothing takes, as nothing takes an MRC of one.
#[test]
fn what_an_iphone_was_asked_about_is_a_record_of_its_own() {
    let words = concat!(
        "410ab3ee", // vcvtb.f16.f32 s0, s2
        "e10af2ee", // vcvtt.f32.f16 s1, s3
        "440abeee", // vcvt.s16.f32 s0, s0, #8
        "401abbee", // vcvt.f32.u16 s2, s2, #16
        "460bbeee", // vcvt.s16.f64 d0, d0, #4
        "540e02f3", // vacge.f32 q0, q1, q2
        "120e21f3", // vacgt.f32 d0, d1, d2
        "520514f2", // vqrshl.s16 q0, q1, q2
        "4204bbf3", // vrecpe.u32 q0, q1
        "8104bbf3", // vrsqrte.u32 d0, d1
        "503f1dee", // mrc p15, 0, r3, c13, c0, 2
        "504f0dee", // mcr p15, 0, r4, c13, c0, 2
        "100af7ee", // vmrs r0, mvfr0
        "100af8ee", // vmrs r0, fpexc
        "100af1ee", // vmrs r0, fpscr
    );
    // Capstone's text, and of the record the opcode, rd, rn, rm, imm and extra.
    type Fields<'t> = (&'t str, Option<Op>, u8, u8, u8, u32, u8);
    let got = lowered(Mode::Arm, 0x1000, words, Mutation::None);
    let fields: Vec<Fields<'_>> = got
        .iter()
        .map(|(text, record)| {
            let r = Record::from_bytes(unhex(record).as_slice().try_into().expect("sixteen bytes"));
            (text.as_str(), r.opcode(), r.rd, r.rn, r.rm, r.imm, r.extra)
        })
        .collect();
    let id = |at: usize| fields[at].5;
    let want: Vec<Fields<'_>> = vec![
        ("vcvtb.f16.f32 s0, s2", Some(Op::VcvtF16), 0, 0xFF, 2, 1, 0),
        ("vcvtt.f32.f16 s1, s3", Some(Op::VcvtF16), 1, 0xFF, 3, 0, float::VCVT_F16_TOP),
        // S32 from F32, a halfword; F32 from U32, a halfword; S32 from F64, a halfword, of doubles.
        ("vcvt.s16.f32 s0, s0, #8", Some(Op::VcvtFix), 0, 0xFF, 0, 8, 0x20 | float::FP_FIX_HALFWORD),
        ("vcvt.f32.u16 s2, s2, #0x10", Some(Op::VcvtFix), 2, 0xFF, 2, 16, 0x06 | float::FP_FIX_HALFWORD),
        ("vcvt.s16.f64 d0, d0, #4", Some(Op::VcvtFix), 0, 0xFF, 0, 4, 0x23 | float::FP_FIX_HALFWORD),
        // A quad of singles, the predicate 5; a double of singles, 6.
        ("vacge.f32 q0, q1, q2", Some(Op::VnCmp), 0, 2, 4, 0, 0x1D | 5 << 5),
        ("vacgt.f32 d0, d1, d2", Some(Op::VnCmp), 0, 1, 2, 0, 0x1C | 6 << 5),
        // A quad of signed halfwords; unsigned words, a quad and a double.
        ("vqrshl.s16 q0, q1, q2", Some(Op::VnQrshlReg), 0, 2, 4, 0, 0x0B),
        ("vrecpe.u32 q0, q1", Some(Op::VnRecpe), 0, 0xFF, 2, 0, 0x15),
        ("vrsqrte.u32 d0, d1", Some(Op::VnRsqrte), 0, 0xFF, 1, 0, 0x14),
        ("mrc p15, #0, r3, c13, c0, #2", Some(Op::MrcTpidrurw), 3, 0xFF, 0xFF, 0, 0),
        ("mcr p15, #0, r4, c13, c0, #2", Some(Op::McrTpidrurw), 0xFF, 0xFF, 4, 0, 0),
        ("vmrs r0, mvfr0", Some(Op::Unsupported), 0xFF, 0xFF, 0xFF, id(12), 0),
        ("vmrs r0, fpexc", Some(Op::Unsupported), 0xFF, 0xFF, 0xFF, id(13), 0),
        ("vmrs r0, fpscr", Some(Op::VmrsCore), 0, 0xFF, 0xFF, 0, 0),
    ];
    assert_eq!(fields, want);
    // The two not taken say which instruction each was.
    assert!(id(12) != 0 && id(13) != 0);
}
