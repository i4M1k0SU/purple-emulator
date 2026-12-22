// The compiler's helpers as the device's libcompiler_rt answered what the
// language leaves open: a comparison's flags, a remainder of a divisor of
// nought. The interpreter's loop (Interpreter::fastImport) and the bridge
// (LibcBridge::call) both answer by these, so that a call answers alike
// whichever way it goes.
#pragma once

#include <cstdint>

#include "ios32/cpu.h"
#include "ios32/fp_mode.h"

namespace ios32 {

// What ___umoddi3 and ___moddi3 answer of a divisor of nought, as an iPhone 5
// on iOS 9.0.2 answered (tools/devprobe/cases/libc_helpers.m, the run of
// traps, libc.helper.__umoddi3:7,0 and its kin): both go through
// __udivmoddi4, which divides a dividend whose high word is nought by the
// divisor's low word -- armv7s's UDIV answers nought, so the remainder is
// the dividend -- and one with a high word by a divisor the compiler knew
// was nought, which came out nought. A signed one is its magnitude's, the
// sign put back. The quotient is nought either way, as it is here.
inline uint64_t umodByZero(uint64_t x) { return (x >> 32) == 0 ? x : 0; }
inline int64_t modByZero(int64_t x) {
    const uint64_t r = umodByZero(x < 0 ? 0 - static_cast<uint64_t>(x) : static_cast<uint64_t>(x));
    return x < 0 ? -static_cast<int64_t>(r) : static_cast<int64_t>(r);
}

namespace vfp_op {

// VCMP, which every one of the fourteen comparisons is: a quiet compare,
// IOC for a signalling NaN alone and IDC for an input flushed, and NZCV as
// FPSCR has it -- N less, Z and C equal, C greater, C and V unordered --
// which is what FCMP sets in the host's NZCV.
inline uint32_t compareFlags(float x, float y) {
    uint64_t f;
    __asm__ volatile("fcmp %s1, %s2\n\tmrs %0, nzcv" : "=r"(f) : "w"(x), "w"(y) : "cc");
    return static_cast<uint32_t>(f >> 28) & 0xFu;
}
inline uint32_t compareFlags(double x, double y) {
    uint64_t f;
    __asm__ volatile("fcmp %d1, %d2\n\tmrs %0, nzcv" : "=r"(f) : "w"(x), "w"(y) : "cc");
    return static_cast<uint32_t>(f >> 28) & 0xFu;
}
// What a `...vfp` comparison answers of those flags, as compiler-rt's
// conditional moves after VMRS APSR_nzcv read them: moveq, movne, movmi,
// movls, movgt, movge, movvs.
inline uint32_t compareAnswer(FloatCmp k, uint32_t nzcv) {
    const bool n = nzcv & 8, z = nzcv & 4, c = nzcv & 2, v = nzcv & 1;
    switch (k) {
    case FloatCmp::Eq: return z;
    case FloatCmp::Ne: return !z;
    case FloatCmp::Lt: return n;
    case FloatCmp::Le: return !c || z;
    case FloatCmp::Gt: return !z && n == v;
    case FloatCmp::Ge: return n == v;
    case FloatCmp::Unord: return v;
    }
    return 0;
}
// And the flags left where VCMP leaves them, in FPSCR, which the device's
// guest read back after the call (an iPhone 5 on iOS 9.0.2,
// libc.helper.__eqsf2vfp:1,2 and the rest of the run of traps: 0x80000000
// for 1 against 2, 0x60000000 for equal).
inline void leaveCompareFlags(CpuState& c, uint32_t nzcv) {
    c.fn = nzcv & 8;
    c.fz = nzcv & 4;
    c.fc = nzcv & 2;
    c.fv = nzcv & 1;
}
}  // namespace vfp_op

}  // namespace ios32
