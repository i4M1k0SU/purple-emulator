// The block JIT's code buffer: the one place memory is made executable.
//
// The JIT (rust/crates/ios32-jit) makes a block as a vector of words and hands
// it here, and what comes back is an address to call. Mapping the buffer,
// writing a block into it and telling the processor its instruction cache is
// stale are all in jit_host.cpp and nowhere else; the Rust side never has the
// buffer's address to write through, and never asks the system for anything.
//
// A process has one buffer (JitCode::ofProcess), mapped the first time a JIT
// is made and never unmapped. A session has a JIT of its own and every JIT of
// the process puts its blocks here, one after another: a block is installed
// once, by whichever thread came to its record first, and run from then on by
// any thread of its session. Nothing installed is changed or moved. The
// buffer is begun again from its start only when no JIT holds it -- when the
// last session that had blocks here is gone, with its image, which is to say
// when no thread can be running in what is written over. A session held back
// at its stop holds the buffer with it, and the next session's blocks go
// after its own.
//
// There are three ways the buffer is backed, and a process uses one:
//
//   the toggle     one MAP_JIT region, which is writable or executable a
//                  thread at a time: pthread_jit_write_protect_np around the
//                  copy. macOS only -- both iOS SDKs declare the call
//                  unavailable, the simulator's too.
//   two views      the same pages mapped twice: one view read-execute, which
//                  blocks run through, and one read-write, which they are
//                  written through. No thread loses the code while another
//                  writes, and nothing here is macOS's alone: it is what the
//                  simulator has, and a device once a debugger has attached
//                  to the process.
//   prepared       the two views, with the debugger asked between the making
//                  of the first and of the second to prepare the region code
//                  runs from, and sent away after: a device whose code
//                  signing TXM guards (iOS 26 and later), where a page that
//                  was not prepared so does not run. Once a process: a region
//                  made after the debugger has gone would need it again, so
//                  the whole buffer is prepared and never grown.
//
// Which, is the caller's to say before the buffer is mapped (Plan): the
// app's answer of its JIT says it (core/host/jit_probe.c). With nothing said
// macOS takes the toggle and, where that is not granted, the two views.
// IOS32_JIT_CODE_MEMORY=two-views|toggle|prepared says it over either, so
// that what is checked of the JIT is checked on each. Whichever it is, what
// the kernel granted is read back before a word is run: a mapping that came
// back is not thereby the mapping that was asked for.
//
// Like the JIT it is for, this is in a build made with IOS32_JIT and in no
// other: build/m32run-jit, and the app built with IOS32_JIT=1. See ios32/jit.h.
#pragma once

#include <cstddef>
#include <cstdint>
#include <mutex>

namespace ios32 {

class JitCode {
public:
    // How much is reserved. Pages are committed as blocks are written to
    // them, and nothing installed is ever freed, so this is all the code a
    // process may come to hold: a whole guest's image measured 2.6 MB.
    // IOS32_JIT_CODE_MEMORY_BYTES asks for another size, which is how a
    // check comes to a full buffer.
    static constexpr size_t kReserved = size_t(128) << 20;

    // How the buffer is to be backed, where the caller has something to say
    // of it.
    enum class Backing { AsAsked, Toggle, TwoViews, Prepared };
    // The debugger's two answers, for a prepared buffer: `prepare` asks that
    // the bytes at an address be made ready to run code from and answers
    // what the debugger did -- the address, if it did it -- and `detach`
    // sends it away. core/host/jit_probe.c has them.
    struct Debugger {
        uint64_t (*prepare)(void* addr, size_t size) = nullptr;
        void (*detach)() = nullptr;
    };
    struct Plan {
        Backing backing = Backing::AsAsked;
        Debugger debugger;
    };

    // The process's buffer. Mapped by the first call, by its plan or by a
    // plan that says nothing, and told to the fault handler, which asks
    // whether a fault's pc is a block's (noteJitCode). A plan handed to a
    // later call is not read: the buffer is the one there is.
    static JitCode& ofProcess();
    static JitCode& ofProcess(const Plan& plan);

    JitCode(const JitCode&) = delete;
    JitCode& operator=(const JitCode&) = delete;

    // False when this host will not give out executable memory, with whyNot()
    // naming which step refused.
    bool available() const { return run_ != nullptr; }
    const char* whyNot() const { return why_not_; }
    // Which way the buffer is backed, for the record.
    const char* mapping() const { return mapping_; }

    // Copies a block's words in and answers where they are, ready to run by
    // any thread; null when the buffer has no room for them, which is said
    // once each time the buffer fills. From any thread, one at a time.
    // Nothing installed is moved, nor written over while a JIT holds the
    // buffer, and what is changed of it is a word by patch.
    const void* install(const uint32_t* words, size_t count);

    // Writes one word over a word that was installed, through the view
    // install writes through and with the instruction cache told as install
    // tells it, and answers whether it did. Only a `b` over a `b`: the word
    // there and the word given are both an unconditional branch, or nothing
    // is written. That is what makes it safe while another thread is running
    // the block the word is in: the architecture says of a `b` written over a
    // `b` that a thread executing there executes one or the other, whole, and
    // says it of few other instructions. From any thread, one at a time.
    bool patch(const void* at, uint32_t word);

    // A JIT takes the buffer before its first block and gives it back when
    // nothing can run its blocks again. With none holding it the buffer is
    // empty again, and the next block is at its start.
    void take();
    void giveBack();

    // How many bytes of the buffer hold code, of every JIT that holds it.
    size_t used() const;

    // Runs a block of two instructions from the buffer -- mov w0, #42; ret --
    // and answers what it answered; -1 where the buffer has no room for it.
    // What says that a buffer runs code at all, before any block of a
    // guest's is put in it: it leaves the buffer as it found it where no JIT
    // holds it.
    int test();

    // The addresses blocks run at: where the buffer begins and how long it
    // is. A fault whose pc is in there is a block's.
    const void* begin() const { return run_; }
    size_t size() const { return size_; }

private:
    explicit JitCode(const Plan& plan);
    ~JitCode() = delete;
    bool mapToggled();
    bool mapTwoViews(const Debugger* debugger);

    // What install, take and giveBack are under: the JITs of two sessions
    // compile at once where one is held back, each under a lock of its own.
    mutable std::mutex lock_;
    // How many JITs hold the buffer.
    size_t holders_ = 0;

    // The view blocks run through, and the view they are written through:
    // one address under the toggle, two with two views.
    uint8_t* run_ = nullptr;
    uint8_t* write_ = nullptr;
    // How much is mapped, how much of it blocks may fill, and how much they
    // have.
    size_t size_ = 0;
    size_t room_ = 0;
    size_t used_ = 0;
    // Read where there is a toggle, which is macOS.
    [[maybe_unused]] bool toggled_ = false;
    bool full_ = false;
    const char* why_not_ = "";
    const char* mapping_ = "";
};

}  // namespace ios32
