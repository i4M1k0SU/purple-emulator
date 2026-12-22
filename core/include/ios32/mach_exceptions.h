// The Mach exception ports a guest sets for EXC_BAD_ACCESS, and the exceptions
// raised on them.
//
// Nearly every guest that sets one is a crash reporter, and for those nothing
// here changes: the port is taken, nothing is ever sent to it, and a fault
// ends the session with a name as it always has. See the exception ports in
// LibcBridge::call.
//
// The other kind uses the fault. A runtime that binds lazily maps a page with
// no access, points what is not bound yet into it, and lets the first touch
// fault: the kernel stops the thread and sends exception_raise to the port,
// and a thread of the runtime's own receives it, reads where the fault was
// with thread_get_state, points the stopped thread's pc at a routine that
// binds, and replies. The thread goes on in that routine as if it had called
// it. Without any of that the touch reads zero, and the runtime goes on with a
// null where a constant should be.
//
// So this is the kernel's half of that exchange, and only for a fault in a
// page the guest itself closed (see GuestMappings::enforce) on a thread whose
// own port asks for the plain message -- a port set for the whole task is
// kept and read back, never raised on (see portFor): behaviour EXCEPTION_DEFAULT, which carries
// the thread, the task, the exception and its two codes. The state-carrying
// behaviours and the 64-bit codes are remembered so that a guest reading its
// ports back is told what it set, and are never raised on.
//
// The pieces live here rather than in either bridge because both need them
// and neither owns them: LibcBridge answers the Mach calls, ObjCBridge knows
// which context faulted and how a host thread waits. Everything is under one
// mutex of its own, taken last and held for a few loads -- the thread that
// faulted waits on it with nothing else held, which is what lets the guest's
// handler thread into the bridge to answer.
#pragma once

#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstdint>
#include <deque>
#include <map>
#include <mutex>

namespace ios32 {

class MachExceptions {
public:
    static constexpr uint32_t kExcBadAccess = 1;
    static constexpr uint32_t kExcMaskBadAccess = 1u << kExcBadAccess;
    static constexpr uint32_t kBehaviourDefault = 1;  // EXCEPTION_DEFAULT
    static constexpr uint32_t kKernProtectionFailure = 2;
    // MIG's numbers for exception_raise and for the reply to it, which is
    // always the request's plus a hundred.
    static constexpr uint32_t kRaiseId = 2401, kReplyId = 2501;
    // exception_raise as it arrives: the header, a count of two port
    // descriptors and the two, the data representation record, the exception,
    // the count of codes and two codes. And the trailer a receive adds.
    static constexpr uint32_t kRaiseSize = 76, kTrailerSize = 8;
    // The reply: the header, the representation record and a return code.
    static constexpr uint32_t kReplySize = 36;
    // What the bridge calls the task, and a thread where it has only one name
    // for all of them. See the Mach calls in LibcBridge::call.
    static constexpr uint32_t kTaskName = 1, kOneThreadName = 2;
    // Reply ports, one per exception. Far from the names
    // mach_port_allocate counts up from and from a semaphore's.
    static constexpr uint32_t kReplyPortBase = 0x0E100000u;

    struct Port {
        uint32_t port = 0, behaviour = 0, flavour = 0;
        bool set() const { return port != 0; }
        // Whether a fault is ever raised on it; see the top of the file.
        bool raises() const { return port != 0 && behaviour == kBehaviourDefault; }
    };

    // ARM_THREAD_STATE's seventeen words, the cpsr taken apart into what the
    // interpreter keeps: the four flags and which instruction set.
    struct Registers {
        uint32_t r[16] = {};
        bool n = false, z = false, c = false, v = false, thumb = false;
    };

    struct Raised {
        uint64_t id = 0;
        uint32_t port = 0, reply_port = 0;
        // The name the handler will ask about the thread by, which is the
        // name mach_thread_self gave that thread.
        uint32_t thread = 0;
        uint32_t far = 0;
        bool write = false;
        Registers regs;
    };

    enum class Outcome { Waiting, Resume, Refused };

    // ---- the ports

    // Sets a thread's port, or the task's, and answers what was there. A
    // null port takes the entry away.
    Port setThread(uint32_t context, Port p) {
        std::lock_guard<std::mutex> lk(mu_);
        Port was;
        auto it = threads_.find(context);
        if (it != threads_.end()) was = it->second;
        if (p.set()) threads_[context] = p;
        else if (it != threads_.end()) threads_.erase(it);
        rearm();
        return was;
    }
    Port setTask(Port p) {
        std::lock_guard<std::mutex> lk(mu_);
        const Port was = task_;
        task_ = p;
        rearm();
        return was;
    }
    Port thread(uint32_t context) const {
        std::lock_guard<std::mutex> lk(mu_);
        auto it = threads_.find(context);
        return it == threads_.end() ? Port{} : it->second;
    }
    Port task() const {
        std::lock_guard<std::mutex> lk(mu_);
        return task_;
    }
    // Where a fault on `context` goes: the thread's own port, and nowhere if
    // it has none that takes the plain message. The task's port is kept and
    // read back but not raised on. The kernel would try it after the
    // thread's, but a task-wide EXC_BAD_ACCESS port is mostly a crash
    // reporter's, and raising on it would close every page the guest ever
    // mapped with no access -- loads that have always read zero here would
    // become faults its handler writes up and refuses. A runtime that
    // answers its own faults sets the port on the thread that makes them.
    Port portFor(uint32_t context) const {
        std::lock_guard<std::mutex> lk(mu_);
        auto it = threads_.find(context);
        if (it != threads_.end() && it->second.raises()) return it->second;
        return Port{};
    }
    // Whether any port would be raised on. One load, for the places that ask
    // before deciding to look at anything else.
    bool armed() const { return armed_.load(std::memory_order_acquire); }

    // ---- the exceptions

    // Queues exception_raise for `port` and answers its id.
    uint64_t raise(uint32_t port, uint32_t thread, uint32_t far, bool write,
                   const Registers& regs) {
        std::lock_guard<std::mutex> lk(mu_);
        Raised e;
        e.id = ++last_id_;
        e.port = port;
        e.reply_port = kReplyPortBase + static_cast<uint32_t>(e.id & 0xFFFFFu);
        e.thread = thread;
        e.far = far;
        e.write = write;
        e.regs = regs;
        queued_.push_back(e);
        waiting_.fetch_add(1, std::memory_order_release);
        raised_.fetch_add(1, std::memory_order_release);
        return e.id;
    }
    // How many have ever been raised, which is what a parked receiver watches
    // to know its wait may be over.
    uint64_t raisedCount() const { return raised_.load(std::memory_order_acquire); }
    // Whether a receive on `port` would be given a message. A load when
    // nothing is waiting anywhere, which is nearly always.
    bool pending(uint32_t port) const {
        if (!waiting_.load(std::memory_order_acquire)) return false;
        std::lock_guard<std::mutex> lk(mu_);
        for (const Raised& e : queued_)
            if (e.port == port) return true;
        return false;
    }
    // Takes the oldest message for `port`. From here until the reply the
    // exception is in service: its thread is the one thread_get_state and
    // thread_set_state answer about by that name.
    bool receive(uint32_t port, Raised* out) {
        std::lock_guard<std::mutex> lk(mu_);
        for (auto it = queued_.begin(); it != queued_.end(); ++it) {
            if (it->port != port) continue;
            *out = *it;
            served_.push_back(*it);
            queued_.erase(it);
            waiting_.fetch_sub(1, std::memory_order_release);
            ++delivered_;
            return true;
        }
        return false;
    }
    // The stopped thread a handler means by `thread`: the oldest exception in
    // service under that name. One name can stand for every thread -- see
    // kOneThreadName -- and a handler serves one message at a time, so the
    // oldest is the one it is serving.
    bool stopped(uint32_t thread, Registers* regs, uint32_t* far, bool* write) const {
        std::lock_guard<std::mutex> lk(mu_);
        for (const Raised& e : served_) {
            if (e.thread != thread) continue;
            if (regs) *regs = e.regs;
            if (far) *far = e.far;
            if (write) *write = e.write;
            return true;
        }
        return false;
    }
    bool setStopped(uint32_t thread, const Registers& regs) {
        std::lock_guard<std::mutex> lk(mu_);
        for (Raised& e : served_) {
            if (e.thread != thread) continue;
            e.regs = regs;
            return true;
        }
        return false;
    }
    // A message sent to `reply_port`. False when it names no exception in
    // service, which is every other send a guest makes; true when it was the
    // reply, whatever it said -- only exception_raise's own reply with
    // KERN_SUCCESS lets the thread go on, and anything else is a handler that
    // did not deal with the fault.
    bool reply(uint32_t reply_port, uint32_t msgh_id, uint32_t ret_code) {
        std::lock_guard<std::mutex> lk(mu_);
        for (auto it = served_.begin(); it != served_.end(); ++it) {
            if (it->reply_port != reply_port) continue;
            Answer a;
            a.outcome = msgh_id == kReplyId && ret_code == 0 ? Outcome::Resume : Outcome::Refused;
            a.regs = it->regs;
            answers_[it->id] = a;
            served_.erase(it);
            answered_.notify_all();
            return true;
        }
        return false;
    }
    // Waits up to `seconds` for the answer to `id`. Waiting means there is
    // none yet and the exception still stands; either other outcome takes it
    // away, and Resume fills in the registers to go on with.
    Outcome wait(uint64_t id, double seconds, Registers* regs) {
        std::unique_lock<std::mutex> lk(mu_);
        answered_.wait_for(lk, std::chrono::duration<double>(seconds),
                           [&] { return answers_.count(id) != 0; });
        auto it = answers_.find(id);
        if (it == answers_.end()) return Outcome::Waiting;
        const Answer a = it->second;
        answers_.erase(it);
        if (a.outcome == Outcome::Resume && regs) *regs = a.regs;
        return a.outcome;
    }
    // Takes back an exception nobody answered, wherever it had got to.
    void abandon(uint64_t id) {
        std::lock_guard<std::mutex> lk(mu_);
        for (auto it = queued_.begin(); it != queued_.end(); ++it) {
            if (it->id != id) continue;
            queued_.erase(it);
            waiting_.fetch_sub(1, std::memory_order_release);
            break;
        }
        for (auto it = served_.begin(); it != served_.end(); ++it) {
            if (it->id != id) continue;
            served_.erase(it);
            break;
        }
        answers_.erase(id);
    }

    uint64_t delivered() const {
        std::lock_guard<std::mutex> lk(mu_);
        return delivered_;
    }

private:
    struct Answer {
        Outcome outcome = Outcome::Waiting;
        Registers regs;
    };
    // Only a thread's port arms, as only a thread's port is raised on.
    void rearm() {
        bool any = false;
        for (const auto& [context, p] : threads_) any = any || p.raises();
        armed_.store(any, std::memory_order_release);
    }

    mutable std::mutex mu_;
    std::condition_variable answered_;
    std::map<uint32_t, Port> threads_;
    Port task_;
    std::atomic<bool> armed_{false};
    std::deque<Raised> queued_, served_;
    std::map<uint64_t, Answer> answers_;
    std::atomic<uint32_t> waiting_{0};
    std::atomic<uint64_t> raised_{0};
    uint64_t last_id_ = 0, delivered_ = 0;
};

}  // namespace ios32
