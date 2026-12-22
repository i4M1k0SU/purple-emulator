// Which engine a session's guest code runs in, and why: said once, where a
// session is made, in the words of the line that says it.
//
// There are two: the interpreter, and the block JIT that runs under the
// interpreter's run (ios32/jit.h), which only a build made with IOS32_JIT has.
// IOS32_ENGINE=jit|interpreter chooses in such a build. In a build without the
// JIT the variable is ignored, and the line says so: nobody is to read a log
// of an interpreted run as a JIT's because the variable was set. With the
// variable not set the harness runs the interpreter, and the launcher what
// its setting asks: the JIT wherever one can run, unless a person chose the
// interpreter.
//
// A header and nothing else, for the two places that ask: the launcher's
// session (core/host/guest_runtime) and the harness (core/host/m32run.cpp).
// It names nothing of the JIT, so that a build without one reads it too.
#pragma once

#include <cstdlib>
#include <cstring>
#include <string>

namespace ios32 {

struct EngineChoice {
    // Whether the session is to have a JIT.
    bool jit = false;
    // Why, for the line.
    std::string why;

    // "the JIT (IOS32_ENGINE=jit; code buffer: ...)", "the interpreter (...)".
    std::string said() const { return std::string(jit ? "the JIT (" : "the interpreter (") + why + ")"; }
};

// The engine of a session about to be made. `built_with_jit` is whether this
// build has one. `code_buffer` is asked only where the JIT was asked for and
// could be the answer: how the process's code buffer is backed, or null with
// the reason in *why_not -- memory to run code from is the system's to give,
// and a session that is not given any is interpreted, with the reason said.
inline EngineChoice chooseEngine(bool built_with_jit, const char* (*code_buffer)(const char** why_not)) {
    const char* asked = getenv("IOS32_ENGINE");
    const bool set = asked && *asked;
    if (!built_with_jit) {
        if (!set) return {false, "this build has no JIT"};
        return {false, std::string("this build has no JIT, and IOS32_ENGINE=") + asked + " is ignored"};
    }
    if (!set) return {false, "IOS32_ENGINE is not set, and without it the interpreter runs"};
    if (!strcmp(asked, "interpreter")) return {false, "IOS32_ENGINE=interpreter"};
    if (strcmp(asked, "jit") != 0)
        return {false, std::string("IOS32_ENGINE=") + asked + " is neither jit nor interpreter"};
    const char* why_not = "";
    const char* backing = code_buffer(&why_not);
    if (!backing)
        return {false, std::string("IOS32_ENGINE=jit, and this process has no memory to run code from: ") + why_not};
    return {true, std::string("IOS32_ENGINE=jit; code buffer: ") + backing};
}

// What the launcher asks for the session it is about to make: its setting,
// where the JIT is ready, and the interpreter where it is not.
enum class EngineAsked { JIT, Interpreter };

// The engine of a session the launcher makes. The variable beats the
// setting, as the environment does for the launcher's numbers: with it set
// the answer is the one above. Without it the answer is what the launcher
// asked, if the process can run that -- `code_buffer` is how the JIT's code
// buffer is backed where the JIT is ready to run, and null with why not
// where it is not -- and the line says which of the three decided: the
// variable, the setting, or the state the JIT is in.
inline EngineChoice chooseEngine(bool built_with_jit, EngineAsked asked,
                                 const char* (*code_buffer)(const char** why_not)) {
    const char* variable = getenv("IOS32_ENGINE");
    if (variable && *variable) return chooseEngine(built_with_jit, code_buffer);
    if (!built_with_jit) return {false, "this build has no JIT"};
    const char* why_not = "";
    const char* backing = code_buffer(&why_not);
    switch (asked) {
    case EngineAsked::Interpreter:
        // The launcher asks for the interpreter for either reason, and the
        // state says which it was.
        if (backing) return {false, "the setting says the interpreter"};
        return {false, std::string("the JIT is not ready to run: ") + why_not};
    case EngineAsked::JIT:
        if (backing) return {true, std::string("the setting says the JIT; code buffer: ") + backing};
        return {false, std::string("the setting says the JIT, and it is not ready to run: ") + why_not};
    }
    return {false, "nothing was asked"};
}

}  // namespace ios32
