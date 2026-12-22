// The generated C bridges: what dispatch needs to reach them.
//
// Objective-C needs no per-selector work, because the native method's type
// encoding says how the arguments are laid out. C has no such record, so every
// C entry point has been hand-written -- 1034 of them so far, each added
// because an app trapped on it, and 447 more already known missing across the
// staged apps alone. Hand-writing does not converge.
//
// But the signature is not missing either. It is in the SDK headers, and the
// host compiler has it. tools/generate_bridges.py reads the headers with clang and
// emits a call site per function; the host compiler, which knows the real
// declaration, decides the host side of each argument. See generated_marshal.h for
// the machinery and for what happens to a type it cannot represent (it fails
// to compile, which is the whole reason to generate rather than to interpret a
// signature at run time).
//
// Split from generated_marshal.h so that dispatch can hold a resolved handler
// without pulling in the marshalling templates -- those need the whole of
// objc_bridge.h, which is what includes this.
#pragma once

#include <cstddef>
#include <cstdint>
#include <string>

namespace ios32 {

namespace gen {

// The guest's outgoing argument list and the registers an answer goes back in.
// Only named here; see generated_marshal.h.
class Frame;

// One generated entry point. Always answers: a symbol reaches this only by
// having been found in the table, and everything in the table was emitted
// because its whole signature was understood.
using Handler = void (*)(Frame&);

// The generated bridge for an import name, or null for one that has none.
//
// Costs a binary search over a thousand-odd entries, so dispatch resolves it
// once per import and keeps the answer beside the route -- see ObjCBridge's
// route_. A generated call then costs one indirect jump, which is less than
// the hand-written bridges pay for their string compares.
//
// Asked *last*, after every hand-written bridge has declined. Several of those
// are deliberately not the SDK's behaviour -- _CFSocketCreate answers NULL on
// purpose, the GL entry points are redirected to Metal, _usleep on a worker
// parks the thread on its trap -- so the order is part of the design and not
// an accident of where the call ended up. The generator refuses to emit any
// symbol a hand-written bridge claims, and `tools/generate_bridges.py --check`
// fails the build if the two sets ever overlap; the order is the second half
// of the same guarantee.
//
// Wiring it into ObjCBridge::dispatch is three things:
//
//   * a Route::Gen alongside the five, and a
//     `std::vector<gen::Handler> gen_handler_` sized like route_, so the
//     resolved handler is kept next to the route that names it;
//   * a case in tryBridge that builds a gen::Frame (see generated_marshal.h, which
//     objc_bridge.mm can include -- it is Objective-C++) and calls the cached
//     handler;
//   * a lookup at the very end of dispatch, where "no bridge for X" is
//     reported today: on a hit, record the handler and the route, call it,
//     and answer as the other bridges do.
Handler lookup(const std::string& sym);

// How many entries the table holds.
size_t count();

// A generated entry whose SDK function the running system does not have.
//
// The table is emitted against the newest SDK, and this host is built to run
// on iOS older than that. Nothing in a header says so: CGPDFContextSetIDTree
// carries no availability annotation at all, so the compiler cannot warn and
// the generator, which asks the compiler, cannot refuse it -- and every
// generated reference used to be a strong one, which is dyld's whole reason to
// stop a process before its first line. An iOS 16.4 iPad would not start this
// launcher for it.
//
// So the references are weak instead -- see IOS32_GEN in generated_marshal.h -- and
// a symbol the running system lacks arrives at invoke() as a null pointer
// rather than as a refusal to load. There is nothing to call, so the guest is
// answered the way an unbridged import is: with zero, which is exactly what it
// got before this symbol was generated at all.
//
// One line per symbol, for ever -- the rule ObjCBridge::noteRefusedToken keeps
// and for the same reason: a guest that reaches one of these reaches it in a
// loop. Declared here and defined in the generated file, which is the only
// translation unit that is always Objective-C++ and so the only one that can
// say it the way the rest of this project says things.
void noteAbsentSymbol(const char* symbol);

namespace detail {
// Bumped by every generated call -- see invoke() in generated_marshal.h. It lives
// here rather than in the generated file because the templates have to reach
// it, and a probe that instantiates them without linking the table should
// still count what it calls.
inline uint64_t g_calls = 0;
}  // namespace detail

// How many calls have gone through a generated bridge. Not the same as the
// number of lookups: dispatch resolves an import once and keeps the handler.
inline uint64_t calls() { return detail::g_calls; }

// Whether the table is ordered the way lookup() assumes and names each symbol
// once. Everything here is decided when the table is generated, so a failure
// is a generator bug rather than a runtime condition -- which is exactly why
// it is worth asking once, from the probe and the tests, rather than never.
// Returns the offending symbol, or an empty string.
std::string selfTest();

}  // namespace gen
}  // namespace ios32
