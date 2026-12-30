// Part of core/src/bridge/objc_bridge.mm: the signals the guest sends itself.

// A signal the guest sends itself: raise(), kill() of its own process,
// pthread_kill() of the thread it is on. Nothing of it reaches the host.
//
// Its handler is entered where the call was made, on the guest's own stack
// below the caller's frame, as a kernel enters one, and not by a call of this
// side's: a handler may leave by siglongjmp, which would go on inside that
// call and come back out of it a second time. The return address is a trap of
// this side's, where the call that raised the signal is answered.
//
// The handlers entered on this thread and not left, the innermost last.
struct RaisedSignal {
    int signum;
    uint32_t sp, lr;    // the caller's, as it raised the signal
    bool held;          // another of the same waits until this one is over
    bool again;         // ...and one does
};
static thread_local std::vector<RaisedSignal> t_raised;

size_t ObjCBridge::raisedSignals() { return t_raised.size(); }

void ObjCBridge::dropRaisedSignals(size_t left) {
    if (t_raised.size() > left) t_raised.resize(left);
}

// The stack is back at `sp` or above it: whatever was entered below is left.
void ObjCBridge::leaveRaisedSignals(uint32_t sp) {
    while (!t_raised.empty() && sp >= t_raised.back().sp) t_raised.pop_back();
}

ObjCBridge::Raised ObjCBridge::raiseAtTheGuest(Interpreter& interpreter, int signum,
                                               std::string* why) {
    for (auto& entry : dispatch_sources_) {
        DispatchSource& s = entry.second;
        if (s.kind != DispatchSource::Kind::Signal || !s.installed || s.cancelled ||
            s.handle != static_cast<uint32_t>(signum))
            continue;
        ++s.pending;
        s.merged = true;
    }
    const CpuState& cpu = interpreter.cpu();
    leaveRaisedSignals(cpu.r[13]);
    // A signal is held back while its own handler runs, and comes once that
    // has returned.
    for (RaisedSignal& running : t_raised) {
        if (running.signum != signum || !running.held) continue;
        running.again = true;
        return Raised::GoesOn;
    }
    return enterRaisedSignal(interpreter, signum, why);
}

ObjCBridge::Raised ObjCBridge::enterRaisedSignal(Interpreter& interpreter, int signum,
                                                 std::string* why) {
    constexpr uint32_t kIgnored = 1;                                  // SIG_IGN
    constexpr uint32_t kResetHand = 0x4, kNoDefer = 0x10, kSigInfo = 0x40;  // SA_*
    constexpr uint32_t kNothingByItself = 1u << SIGURG | 1u << SIGCONT | 1u << SIGCHLD |
                                          1u << SIGIO | 1u << SIGWINCH | 1u << SIGINFO;
    constexpr uint32_t kFrame = kSigInfoSize + kUContextSize + kMContextSize;
    const LibcBridge::GuestSignalHandler h = libc_.signalHandler(signum);
    if (h.fn == kIgnored || (!h.fn && (kNothingByItself >> signum & 1))) return Raised::GoesOn;
    // A fault's handler that raises its own signal and leaves it where it was
    // would be entered again for ever, there as here: that is the end too.
    if (!h.fn || signum == in_signal_handler_) {
        if (why) *why = "guest raised signal " + std::to_string(signum) + " at itself";
        return Raised::Ends;
    }
    CpuState& cpu = interpreter.cpu();
    const uint32_t sp = cpu.sp(), lr = cpu.lr();
    const uint32_t info = (sp - kFrame) & ~7u, context = info + kSigInfoSize;
    if (sp < kFrame || !memory_.isMapped(info)) {
        if (why) *why = "no stack is left for the handler of signal " + std::to_string(signum);
        return Raised::Ends;
    }
    if (h.flags & kResetHand) libc_.setSignalHandler(signum, 0, 0);
    if (h.flags & kSigInfo) {
        memset(memory_.host(info), 0, kSigInfoSize);
        memory_.write<uint32_t>(info, static_cast<uint32_t>(signum));
        writeSignalContext(context, cpu, lr & ~1u, lr & 1u, 0, 0);
        cpu.r[1] = info;
        cpu.r[2] = context;
    }
    t_raised.push_back({signum, sp, lr, !(h.flags & kNoDefer), false});
    cpu.r[0] = static_cast<uint32_t>(signum);
    cpu.sp() = info;
    cpu.lr() = loader_.trapForSymbol("__ios32_raised");
    interpreter.enterByPointer(h.fn);
    return Raised::Entered;
}

// The handler has returned, to the trap: the call that raised the signal is
// answered nought where it was made, once one held back has had its turn.
ObjCBridge::Raised ObjCBridge::raisedSignalReturned(Interpreter& interpreter, std::string* why) {
    if (t_raised.empty()) {
        if (why) *why = "a signal's handler returned that was not entered";
        return Raised::Ends;
    }
    const RaisedSignal was = t_raised.back();
    t_raised.pop_back();
    CpuState& cpu = interpreter.cpu();
    cpu.sp() = was.sp;
    cpu.lr() = was.lr;
    if (was.again) {
        const Raised next = enterRaisedSignal(interpreter, was.signum, why);
        if (next != Raised::GoesOn) return next;
    }
    cpu.r[0] = 0;
    interpreter.enterWhereAFrameSaid(was.lr);
    return Raised::Entered;
}
