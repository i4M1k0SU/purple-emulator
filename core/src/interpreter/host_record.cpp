// Part of core/src/interpreter.cpp: the three records that are the host's -- SVC, BKPT and UDF -- which the Rust interpreter hands back with nothing changed: hostRecord() and supervisorCall().
// The records that are the host's: the stops. Each names its own pc -- an
// undefined instruction was once reported at whatever pc the last load or
// store had.
//
// Answered by the host's code, under the host's FPCR, inside a run that may
// have the guest's mode in it (ios32/fp_mode.h): the host's put in for it by
// the run's own scope, and the guest's again where the guest next needs it.
bool Interpreter::hostRecord(const Record& in, uint32_t pc) {
    FpGuestScope* const fp = fp_scope_;
    if (fp && fpMutation() != FpMutation::Svc) fp->host();
    fpcrAtDispatch(*this, kFpcrAtSupervisorCall);
    bool answered = false;
    switch (in.op) {
        case OP_UDF:
            stop_pc_ = pc;
            stop_ = StopReason::Undefined;
            break;
        case OP_SVC:
            answered = supervisorCall(in, pc);
            break;
        default:
            // BKPT, which nothing here answers: the guest's SIGTRAP where it
            // has a handler (ObjCBridge::guestSignalOf), and otherwise the stop.
            stop_pc_ = pc;
            stop_ = StopReason::UnsupportedOp;
            break;
    }
    // For whoever says what the guest stopped at.
    if (!answered) stop_record_ = &in;
    return answered;
}

// SVC: the kernel's answer to the few traps a guest makes inline, and
// otherwise the stop. True when the trap was answered and the guest goes on.
bool Interpreter::supervisorCall(const Record& in, uint32_t pc) {
    // Darwin's own trap, `svc #0x80` with the call number in r12: what
    // a libsystem stub makes, and what an app makes inline when it
    // wants to be sure nothing has interposed the stub. The one that
    // arrives is the era's anti-debugging,
    // ptrace(PT_DENY_ATTACH) -- a guest can set r0 to
    // 31 and r12 to 26 and trap, on a block during its launch -- and
    // it and the identity calls next to it are answered the way the
    // kernel answers a process nobody is tracing: success, carry
    // clear. Anything else is still a stop, because a call the kernel
    // does not have is SIGSYS on a device and not a quiet error.
    if (in.imm == 0x80) {
        switch (reg(12)) {
            case 26:  // SYS_ptrace
                reg(0) = 0;
                cpu_.c = false;
                return true;
            case 20:  // SYS_getpid, as the libc bridge answers it
                reg(0) = static_cast<uint32_t>(::getpid());
                cpu_.c = false;
                return true;
            case 39:  // SYS_getppid
                reg(0) = static_cast<uint32_t>(::getppid());
                cpu_.c = false;
                return true;
            case 37: {  // SYS_kill
                // kill(pid, sig) made inline. The kernel reads the
                // signal before it looks for anybody: a number that
                // is no signal is EINVAL with the carry set, and the
                // caller goes on. A guest can make it after a shader
                // program failed to link, with the contents of a
                // pointer where the signal belongs -- its `signal`
                // import's address -- and on a device that is an
                // error it never looks at. Stopped here, its thread
                // was gone and the main thread waited on it for good.
                //
                // What is left is answered as the libc bridge answers
                // the stub: signal 0 asks whether the process is
                // there, and its own is; another process is not this
                // one's to see or to signal. A real signal sent to
                // itself is the guest asking to die, and is still the
                // stop below.
                const uint32_t pid = reg(0);
                const int32_t sig = static_cast<int32_t>(reg(1));
                const bool mine = pid == 0 || pid == static_cast<uint32_t>(::getpid());
                int answer = 0;
                if (sig < 0 || sig >= 32) answer = 22;  // EINVAL; NSIG is 32
                else if (sig == 0) answer = mine ? 0 : 3;  // ESRCH
                else if (!mine) answer = 1;  // EPERM
                else break;
                reg(0) = static_cast<uint32_t>(answer);
                cpu_.c = answer != 0;
                return true;
            }
            case 24:  // SYS_getuid
            case 25:  // SYS_geteuid
            case 43:  // SYS_getegid
            case 47:  // SYS_getgid
                reg(0) = 501;
                cpu_.c = false;
                return true;
            case 202: {  // SYS___sysctl
                // The other half of the same check: the process's own
                // kinfo_proc, read for P_TRACED in kp_proc.p_flag.
                // A guest can trap for it inline in
                // -application:didFinishLaunchingWithOptions:, and the
                // launch stopped there. Answered as the libc bridge
                // answers the stub's spelling of it: all zero is a
                // process nobody traces. Any other name is ENOENT,
                // carry set, which is how the kernel says "no such
                // thing".
                const uint32_t mib = reg(0), depth = reg(1);
                const uint32_t oldp = reg(2), oldlenp = reg(3);
                const bool own = depth == 4 && mib >= 0x1000 &&
                                 memory_.regionEnd(mib) >= uint64_t(mib) + 16 &&
                                 memory_.read<uint32_t>(mib) == 1 &&       // CTL_KERN
                                 memory_.read<uint32_t>(mib + 4) == 14 &&  // KERN_PROC
                                 memory_.read<uint32_t>(mib + 8) == 1;     // KERN_PROC_PID
                if (!own) {
                    reg(0) = 2;  // ENOENT
                    cpu_.c = true;
                    return true;
                }
                constexpr uint32_t kKinfoProc32 = 492;
                uint32_t cap = kKinfoProc32;
                if (oldlenp >= 0x1000 && memory_.regionEnd(oldlenp) >= uint64_t(oldlenp) + 4)
                    cap = memory_.read<uint32_t>(oldlenp);
                const uint32_t have = cap < 4096 ? cap : 4096;
                if (oldp >= 0x1000 && have &&
                    memory_.regionEnd(oldp) >= uint64_t(oldp) + have) {
                    for (uint32_t k = 0; k < have; ++k) memory_.write<uint8_t>(oldp + k, 0);
                }
                if (oldlenp >= 0x1000 && memory_.regionEnd(oldlenp) >= uint64_t(oldlenp) + 4)
                    memory_.write<uint32_t>(oldlenp, oldp ? have : kKinfoProc32);
                reg(0) = 0;
                cpu_.c = false;
                return true;
            }
            default:
                break;
        }
    }
    stop_pc_ = pc;
    stop_ = StopReason::Supervisor;
    return false;
}
