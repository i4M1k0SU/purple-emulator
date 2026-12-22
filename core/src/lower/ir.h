// What the lowering's doors share (ir.cpp), and the binding's numbers.
//
// The lowering itself is rust/crates/ios32-lower. It reads capstone's
// structures through a binding of its own, and capstone_abi.h holds every
// offset, size and number that binding has to the headers this is compiled
// against: it is included here so that the app's build and m32run's both
// compile those static_asserts, whichever sources they list.
#pragma once

#include <capstone/capstone.h>

#include <cstdint>

#include "capstone_abi.h"
#include "ios32/ir.h"

namespace ios32 {
namespace lower {

// A fault for the lowering to commit, by its number, or zero for none: what
// `m32run --lower-diff --mutate` sets. Nothing else writes it.
extern uint32_t g_lower_mutate;

}  // namespace lower
}  // namespace ios32
