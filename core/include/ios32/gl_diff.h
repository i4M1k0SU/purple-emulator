// The two GL backends, run against each other on the same calls.
//
// gl_dispatch.h sends every entry point to ios32_gl* in metal_gl.mm, and each
// of those begins with FORWARD_IF_GL -- so with Metal off the identical call
// reaches the real OpenGL ES driver. That makes the driver an oracle that is
// already in the process: no expected pixels to write down, and nothing to
// install. Writing expected pixels by hand is laborious and is also a way to
// write down the author's misconceptions; two implementations disagreeing is a
// fact about the code.
//
// Why this rather than more entry points. The GL census (tools/gl_census.py)
// says the guests import 204 GL symbols and that all 34 nobody answers are
// ES 3.0's -- so the "missing function" gap is closed, and
// what is left is the kind where a call is answered and answered *differently*.
// Nothing in the tree checked for that: tests/run_tests.py's check_shaders
// confirms the GLSL->MSL translation compiles, and no drawn pixel had ever been
// compared against anything.
//
// It has to run on a phone or a simulator, because Metal and OpenGL ES are both
// iOS frameworks and `make test` is a macOS harness. So it lives in the app,
// behind an environment variable, in the shape every other diagnostic here has.
#pragma once

#include <string>

namespace ios32 {

// Runs the cases when IOS32_GLDIFF is set, and writes the report.
//
//   IOS32_GLDIFF=1            every case
//   IOS32_GLDIFF=ff-,blend    only the cases whose names start with one of
//                             these, comma-separated -- for narrowing a
//                             disagreement without waiting for the rest
//   IOS32_GLDIFF_SHADERS=DIR  where tests/shaders lives. A simulator app can
//                             read the checked-out tree directly; a phone
//                             cannot, and there the nine pairs are skipped and
//                             the report says so rather than pretending.
//   IOS32_GLDIFF_TOL=N        the per-channel tolerance, default 2. See the
//                             report for why 2.
//
// Returns the path the report was written to, or an empty string when the
// variable was not set. Must be called on the main thread and with no guest
// running: it makes a guest address space of its own for the ES 1.1 arrays.
std::string glDiffRunIfAsked();

}  // namespace ios32
