// Part of core/src/interpreter.cpp: the loop: runInner(), the imports answered inside it (fastImport), runLoop(), and the ways in -- stepOne, runUntil, call.
StopReason Interpreter::runInner(uint64_t max_steps) {
    stop_ = StopReason::Running;
    stop_import_ = UINT32_MAX;
    stop_record_ = nullptr;
    stop_detail_.clear();
    // The call flag must not survive a run boundary. Between two runs sits a
    // bridge service that moves the pc -- and when the serviced call was the
    // last instruction of its function, the return address is the *next*
    // function's entry. A stale flag would let the gate execute that entire
    // neighbouring function as if it had been called, with whatever happened
    // to be in the argument registers.
    last_was_call_ = false;

    // The guest's FPSCR mode is the host's FPCR's from the first of the
    // guest's instructions that answers under it until the run ends, and the
    // host's own wherever the host's code runs inside it: the landing pad
    // here, an SVC (hostRecord). Made before the pad is armed, so that what
    // it holds of the host's FPCR survives a jump to the pad: nothing of it
    // is written after the jump but FPCR itself and the mark in FPSCR, which
    // is the state's. See ios32/fp_mode.h.
    FpGuestScope fp(*this);

    // _setjmp, not setjmp: on Darwin the plain form saves the signal mask,
    // which is two syscalls (sigprocmask + sigaltstack) on every run() -- and
    // with thread slices in the tens of thousands a second that bookkeeping
    // measured at nearly half the main thread. The mask needs no saving: the
    // handler is installed with SA_NODEFER, so nothing is blocked across the
    // recovery jump.
    if (_setjmp(g_fault_jmp) != 0) {
        // The fault was taken in the guest's code, under its mode, or in the
        // host's; what is answered here is the host's code either way.
        if (fpMutation() != FpMutation::Pad) fp.host();
#if IOS32_JIT
        // A fault inside a compiled block. The guest's registers were the
        // host's there, and the handler kept those: the JIT puts back what
        // the record that faulted began with and has the Rust loop run that
        // one record, which faults again -- stepped over by the handler and
        // answered as a fault of the loop's own, with the registers, r15 and
        // stop_pc_ as an interpreted slice leaves them. From there it is the
        // fault below, and the guest's own handler is asked as it is of any.
        // Should the record run this time, the slice goes on from after it
        // as a slice begins.
        if (g_jit_faulted) {
            // The record is run again, by the interpreter, as the guest's:
            // under its mode, which the record puts in if it answers under it.
            const uint32_t r = recoverFaultInBlock(g_jits[jit_].jit.load(std::memory_order_relaxed), core());
            if (fpMutation() != FpMutation::Pad) fp.host();
            if (r == IOS32_JIT_RECOVERED_RAN) return runInner(max_steps);
            if (r == IOS32_RUN_NULL_FAULT) g_fault_addr = fault_addr_;
            else if (r != IOS32_RUN_FAULT && r != IOS32_JIT_NOT_RECOVERED) return static_cast<StopReason>(r);
        }
        // A slice of the JIT's that a fault ended and no block's -- one taken
        // in C++, under an arrival, which jumps here over the JIT's loop --
        // is ended here, where the loop would have ended it.
        endTallySlice();
#endif
        fault_addr_ = g_fault_addr;
        // A fault the guest arranged and has a handler for is answered here,
        // and the run goes on below as if it were starting: armed again, from
        // the pc the handler left, with the slice it was given. Going on here
        // rather than returning is what keeps this from being a kind of stop
        // -- there are callers of run() for which every stop but a trap is the
        // end of the call. The pad is still this frame's, so the next fault
        // lands here again. See answerGuardFault.
        if (!answerGuardFault()) return StopReason::MemoryFault;
    }
    g_fault_armed = 1;

    // Whether the compiled-entry gate below can possibly fire, decided once
    // for the whole slice. A host with no translation linked in -- which is
    // every host running an app the recompiler cannot take, and the case this
    // engine now exists for -- would otherwise pay the gate's four tests and
    // the two branch classifications that feed it on every instruction, to
    // reach a lookup that is always null.
    const bool gate_open =
        kThreadCompiled && recompiler_inner_ && recompilerFunctionCount() != 0;
    // The probe vectors are empty in every run that is not chasing a specific
    // bug, but the loop stores to guest memory, so the compiler must reload
    // their size each time round. Asked once instead.
    const bool have_cntfns = !cntfns.empty();
    const bool have_skipfns = !skipfns.empty();
    // One test for all of them, because a run that is not chasing a bug wants
    // none of them and the loop is where that is paid: separately they were an
    // adrp/ldr pair each at the top of the straight line.
    const bool probing = have_cntfns || have_skipfns || !regprobes.empty() ||
                         (adxprobe && fnprobe_pc);
    // Same bargain for the debug facilities below the fetch, which cost
    // eighteen instructions of the straight line between them -- three globals
    // reloaded per instruction because a record may have written them. Asked
    // once per slice instead, which is exact: trace_ and both watch ranges are
    // armed before a run starts, and the two budgets only ever count down
    // inside one, so a slice that begins cold stays cold.

    // The profile array, allocated here rather than in the constructor because
    // the env globals above are declared after it, and once per slice is early
    // enough for a facility whose first customer is the instruction after this
    // one.
    //
    // Not freed here when it was sized for another image, as it used to be:
    // the array is the process's, and a thread whose pc is in a library has a
    // different count from one in the main image while both are running. One
    // freed it under the other -- a guest's crash-handler thread was writing
    // into it when a thread in libxml2 let it go, and the launcher died in
    // runLoop<true>. A mismatched array is simply not counted into (see
    // pc_profile_mine_ below), and the session's end is what frees it, once every
    // thread that could write has stopped; see releaseProfileCounts.
    if (__builtin_expect(pc_profile_path != nullptr, 0) && !pc_profile_counts) {
        pcProfileClearStale();
        pc_profile_counts =
            static_cast<uint64_t*>(calloc(code_count_, sizeof(uint64_t)));
        pc_profile_for = code_count_;
        pc_profile_left = pcProfileEvery();
    }
    // And the same array, armed by the run rather than by a variable nobody
    // can set on a phone. See kSelfProfileArm: a single guest call that has
    // run two hundred million instructions is a stall, and a stall is the one
    // time what the instrumented loop costs is worth paying.
    // Of the records the frame's array is of, where there is one: the two
    // have one bound.
    if (__builtin_expect(self_profiling, 0) && !pc_profile_counts &&
        (!frame_profile_counts || pc_profile_for == code_count_)) {
        pcProfileClearStale();
        pc_profile_counts =
            static_cast<uint64_t*>(calloc(code_count_, sizeof(uint64_t)));
        pc_profile_for = code_count_;
        // The file dump shares this array and counts down to it. Left at zero
        // it fires on the first instruction and writes to "(null).0", because
        // there is no path when nobody asked for one -- which is what happened
        // the first time this allocated the array without saying so.
        pc_profile_left = pcProfileEvery();
    }
    // Only the interpreter the self-armed profile is about pays for it. The
    // array is one for the process and every interpreter used to write into it
    // the moment any of them armed the count -- which both mixed the report and
    // charged what it costs to threads nobody was asking about. IOS32_PC_PROFILE
    // still gets every thread, which is what it is for, and nothing else
    // does: an array that is there with no claim of this thread's on it is
    // not counted into. See g_self_profile_mine and profileShareHere.
    // On the interpreter rather than in a local: the loop that reads it is a
    // template compiled as its own function and the flag is settled once per
    // slice here, exactly as `instrumented` is; and with it which of the two
    // arrays the slice counts into. pc_profile_for is 0 where there is
    // neither.
    const ProfileShare share = pc_profile_for == code_count_
                                   ? profileShareHere(&pc_profile_into_)
                                   : ProfileShare::None;
    pc_profile_mine_ = share != ProfileShare::None;
    pc_profile_stands_for_ = 1;
    // And of that interpreter's time, only a window of each report period:
    // see kSelfProfileWindow. `counted` is how much of this slice is inside
    // it -- all of it, none of it, or the window's last instructions, in
    // which case the slice is run in two parts below.
    const bool windowed = share == ProfileShare::Window;
    uint64_t counted = max_steps;
    if (windowed) {
        if (g_pc_profile_window_left <= 0) {
            pc_profile_mine_ = false;
        } else if (static_cast<uint64_t>(g_pc_profile_window_left) < max_steps) {
            counted = static_cast<uint64_t>(g_pc_profile_window_left);
        }
    }
    const bool other_facility = trace_ || count_ops_ || g_watch_budget != 0 ||
                                detail::g_mwatch_hi != 0;
    const bool instrumented = other_facility || pc_profile_mine_;
    // Neither flag may survive a run boundary: between two runs sits a bridge
    // service that moves the pc, so a taken branch recorded before it says
    // nothing about the instruction the loop is about to see. last_was_call_
    // has always been cleared here; took_backward_ feeds the same gate and
    // wants the same treatment.
    took_backward_ = false;

    // Two loops out of one source. Everything the debug facilities need --
    // the sixteen registers and thirty-two doubles the watch diffs against,
    // the pc each instruction was reached from, the flag saying whether it was
    // arrived at or fallen into -- is live across the whole loop body whether
    // or not any of it is armed, and the straight line is short of registers:
    // the fall-through path spilled four values an instruction to make room.
    // Which facilities are on is settled once for the whole slice, above, so
    // the answer can be a template parameter rather than a variable, and the
    // cold instantiation never allocates a register for a facility this run is
    // not using.
    //
    // Nothing either loop does changed. Every test below was already decided
    // by `instrumented` before this; what moved is when it is decided.
    //
    // Measured over two guests' own functions with --bench, as user CPU over
    // seven interleaved runs with the process's boot floor subtracted: the
    // IDCT 0.81 -> 0.72 s (11.1%), create_png_image_raw 1.51 -> 1.41 (6.6%),
    // MSID_JRevDctDense 0.955 -> 0.865 (9.4%).
    //
    // Removing single instructions from the same straight line was tried
    // first and is not what this is: the stop_pc_ store, the r15
    // materialisation, the step counter and one of the two loads of in->cond
    // each measured at half a percent, separately and together, and each of
    // them separately measured at seven percent when it was the only thing
    // removed. That is the signature of a loop that is short of registers
    // rather than of instruction slots -- any one removal frees the same
    // spill -- and this is the change that gives it registers instead.
    //
    // The landing pad stays in runInner rather than moving down here, because
    // a longjmp discards the callee's frame and that one has to survive it.
    // The slice runs in the Rust loop: the plain C++ loop it replaced, this
    // template with neither parameter set, is no longer made. Asked here,
    // once a run, and nowhere nearer the instructions.
    if (share == ProfileShare::Frame)
        return runFrameSampled(max_steps, other_facility, gate_open, probing, have_cntfns,
                               have_skipfns);
    if (!instrumented)
        return runRust(max_steps, gate_open, probing, have_cntfns, have_skipfns);
#if IOS32_JIT
    // The loop of the facilities from here: a slice the JIT is not handed,
    // which a session that has one counts.
    if (jit_ != 0) noteSliceElsewhere(jit_, JitSliceReason::Facility);
#endif
    if (!(windowed && pc_profile_mine_)) {
        if (!pc_profile_mine_)
            return runLoop<true>(max_steps, gate_open, probing, have_cntfns,
                                 have_skipfns);
        // The whole slice on IOS32_PC_PROFILE's account. A fault leaves by
        // longjmp and is not added, which costs a number only a probe reads.
        const uint64_t from = steps_;
        const StopReason r = runLoop<true>(max_steps, gate_open, probing, have_cntfns,
                                           have_skipfns);
        g_pc_profile_counted_here += steps_ - from;
        return r;
    }

    // Inside the self-armed profile's window. What it is about to run is
    // taken off the window before the run and what it did not run is put
    // back after, so that a fault -- which leaves this frame by longjmp and
    // comes back in at the top -- can only make the window smaller.
    g_pc_profile_window_left -= static_cast<int64_t>(counted);
    const uint64_t from = steps_;
    const StopReason r = runLoop<true>(counted, gate_open, probing, have_cntfns,
                                       have_skipfns);
    const uint64_t ran = steps_ - from;
    if (ran < counted) g_pc_profile_window_left += static_cast<int64_t>(counted - ran);
    g_self_profile_counted.fetch_add(ran, std::memory_order_relaxed);
    g_pc_profile_counted_here += ran;
    if (r != StopReason::StepLimit || counted >= max_steps) return r;

    // The window closed part of the way through the slice, and the rest of
    // the slice is the plain loop's. One loop handing on to the other is a
    // run boundary like any other -- a caller that got StepLimit and called
    // run() again would arrive here the same way -- so what a boundary
    // clears is cleared.
    pc_profile_mine_ = false;
    stop_ = StopReason::Running;
    last_was_call_ = false;
    took_backward_ = false;
    g_fault_armed = 1;
    return other_facility
               ? runLoop<true>(max_steps - counted, gate_open, probing, have_cntfns, have_skipfns)
               : runRust(max_steps - counted, gate_open, probing, have_cntfns, have_skipfns);
}

// A slice of the frame a profile is out on: the parts of it that are counted
// in the loop of the facilities and the parts that are left out where they
// would run otherwise, by kFrameProfileWhole's rule. As above, what a part is
// about to run is taken off before it and what it did not run put back after,
// and one loop hands on to the other as at any boundary between runs.
StopReason Interpreter::runFrameSampled(uint64_t max_steps, bool other_facility, bool gate_open,
                                        bool probing, bool have_cntfns, bool have_skipfns) {
    FrameSample& at = g_frame_sample;
    for (;;) {
        if (at.counted_left == 0 && at.skipped_left == 0)
            at = {kFrameProfilePiece, kFrameProfilePiece * (kProfileOneIn - 1),
                  static_cast<uint32_t>(kProfileOneIn)};
        const bool counting = at.counted_left != 0;
        uint64_t& left = counting ? at.counted_left : at.skipped_left;
        const uint64_t part = left < max_steps ? left : max_steps;
        pc_profile_mine_ = counting;
        pc_profile_stands_for_ = at.stands_for;
        left -= part;
        const uint64_t from = steps_;
#if IOS32_JIT
        if (jit_ != 0 && (counting || other_facility))
            noteSliceElsewhere(jit_, JitSliceReason::Facility);
#endif
        const StopReason r =
            counting || other_facility
                ? runLoop<true>(part, gate_open, probing, have_cntfns, have_skipfns)
                : runRust(part, gate_open, probing, have_cntfns, have_skipfns);
        const uint64_t ran = steps_ - from;
        if (ran < part) left += part - ran;
        if (counting) g_pc_profile_counted_here += ran;
        if (r != StopReason::StepLimit || part >= max_steps) return r;
        max_steps -= part;
        stop_ = StopReason::Running;
        last_was_call_ = false;
        took_backward_ = false;
        g_fault_armed = 1;
    }
}

// One import trap answered without leaving the loop, or a refusal.
//
// Why this is here at all: every trap today stops the interpreter, returns to
// whoever called run(), runs ObjCBridge::dispatch and re-enters. --bench prices
// that stop and re-entry at 33 ns on this Mac. For the two symbols below the
// work itself is two guest words -- __Unwind_SjLj_Register writes the old chain
// head into the frame and makes the frame the head; Unregister reads the head
// back out -- and --bench-import prices the pair at 32 ns through the bridge's
// own fast path, which is already the floor of what a trap costs (_malloc is
// 37, ___umodsi3 24). So the round trip is not overhead on the work, it is
// several times the work: the same pair driven through the loop is 45 ns with
// the stop in it (IOS32_SJLJ_FAST=bridge) and 16 without.
//
// And it is the whole workload for an il2cpp guest. The heartbeat over
// such a guest's launch of most of a minute counted 29 million traps in five
// seconds over eleven symbols, with __Unwind_SjLj_Register and
// __Unwind_SjLj_Unregister at 50% each: 5.85 million traps a second,
// essentially nothing else. il2cpp emits the pair around every C# method with a
// try block, so Unity's Mono class walk is made of them.
//
// What is deliberately *not* here is a second implementation of the chain. The
// two words are done by LibcBridge::sjljOp, which is the same body
// ObjCBridge::dispatchUnlocked calls, over the same thread_local head, with the
// same bounds check and the same session stamp. This side contributes the
// classification, the counter and the return -- and nothing about what an
// unwind will later walk.
bool Interpreter::fastImport(uint32_t import_index) {
    // An import the library answers -- libm, OSAtomic, the C strings that
    // write, the rest of libgcc, std::string::compare, the time of day -- is
    // taken as the Rust loop takes it where it arrives there itself: the one
    // body is the library's, and so are the count, the cap and the return.
    // This is the C++ loop of the debug facilities, and an arrival the Rust
    // loop handed over, asking it. See rust/crates/ios32-interpreter/src/imports.rs.
    if (imports_ && import_index < imports_->count && imports_->kind[import_index])
        return ios32_import_take(core(), kTrapBase + import_index * kTrapStride) ==
               IOS32_IMPORT_ANSWERED;
    // Empty for an interpreter the bridge has not reached yet, and for every
    // host that runs without one. Both then stop on every trap, which is what
    // this loop has always done.
    if (import_index >= fast_.count) return false;
    const FastImport op = fast_.op[import_index];
    if (op == FastImport::No) return false;
    // Owed to the bridge: see takeFastTraps. Declining is not a failure, it is
    // this trap taking the long way so that the pump keeps its cadence. The
    // counter is left where it is rather than incremented past the cap, so that
    // a host which ignores the stop altogether (--no-bridge) simply stops using
    // the fast path instead of wrapping back into it 4.3 billion traps later.
    if (fast_traps_ >= kFastTrapRun) return false;
    // The bridge's own bodies are asked before anything is counted: each may
    // decline, and a trap that declines is the stop's, counted there.
    if (op >= FastImport::PthreadSelf && !(fast_.answer && fast_.answer(fast_.bridge, op, cpu_)))
        return false;
    ++fast_traps_;
    ++fast_answered_;
#if IOS32_JIT
    ++tally_.imports_answered;
#endif
    // libgcc's float helpers answer under the caller's FPSCR, as the device's
    // did: the guest's mode into FPCR, where this run has not put it in yet.
    // The compares are among them: a denormal is nought under FZ.
    if (op >= FastImport::AddDf && op <= FastImport::FloatDiDf) fpLive(cpu_);
    // Counted here because the guest took the trap here. IOS32_SYMHIST and the
    // heartbeat that found this pair on the device read one array, and an
    // instrument that stopped seeing the hottest trap in the process the moment
    // it got cheap would have inverted the next investigation.
    if (fast_.counting && fast_.counting->load(std::memory_order_relaxed))
        fast_.hits[import_index].fetch_add(1, std::memory_order_relaxed);
    // The integer helpers, with LibcBridge's own answers: a divide by zero is
    // zero, as it is there, and the one quotient two's complement cannot hold
    // -- INT_MIN / -1 -- is what the hardware divider of a later ARM gives,
    // INT_MIN remainder 0, rather than a host trap.
    auto u64 = [&](int lo) {
        return static_cast<uint64_t>(cpu_.r[lo]) | (static_cast<uint64_t>(cpu_.r[lo + 1]) << 32);
    };
    auto put64 = [&](uint64_t v) {
        cpu_.r[0] = static_cast<uint32_t>(v);
        cpu_.r[1] = static_cast<uint32_t>(v >> 32);
    };
    auto d64 = [&](int lo) {
        const uint64_t bits = u64(lo);
        double d;
        memcpy(&d, &bits, 8);
        return d;
    };
    auto f32 = [&](int at) {
        float f;
        memcpy(&f, &cpu_.r[at], 4);
        return f;
    };
    auto putd = [&](double d) {
        uint64_t bits;
        memcpy(&bits, &d, 8);
        put64(bits);
    };
    auto putf = [&](float f) { memcpy(&cpu_.r[0], &f, 4); };
    switch (op) {
    case FastImport::SjljPush:
    case FastImport::SjljPop:
        fast_.libc->sjljOp(memory_, cpu_.r[0], op == FastImport::SjljPush);
        break;
    case FastImport::UDivSi:
    case FastImport::UModSi: {
        const uint32_t x = cpu_.r[0], y = cpu_.r[1];
        cpu_.r[0] = y == 0 ? 0 : (op == FastImport::UDivSi ? x / y : x % y);
        break;
    }
    case FastImport::DivSi:
    case FastImport::ModSi: {
        const int32_t x = static_cast<int32_t>(cpu_.r[0]);
        const int32_t y = static_cast<int32_t>(cpu_.r[1]);
        int32_t v = 0;
        if (y == -1 && x == INT32_MIN) v = op == FastImport::DivSi ? INT32_MIN : 0;
        else if (y != 0) v = op == FastImport::DivSi ? x / y : x % y;
        cpu_.r[0] = static_cast<uint32_t>(v);
        break;
    }
    case FastImport::UDivDi:
    case FastImport::UModDi: {
        const uint64_t x = u64(0), y = u64(2);
        put64(y == 0 ? (op == FastImport::UDivDi ? 0 : umodByZero(x))
                     : (op == FastImport::UDivDi ? x / y : x % y));
        break;
    }
    case FastImport::DivDi:
    case FastImport::ModDi: {
        const int64_t x = static_cast<int64_t>(u64(0));
        const int64_t y = static_cast<int64_t>(u64(2));
        int64_t v = 0;
        if (y == -1 && x == INT64_MIN) v = op == FastImport::DivDi ? INT64_MIN : 0;
        else if (y != 0) v = op == FastImport::DivDi ? x / y : x % y;
        else if (op == FastImport::ModDi) v = modByZero(x);
        put64(static_cast<uint64_t>(v));
        break;
    }
    case FastImport::MulDi:
        put64(u64(0) * u64(2));
        break;
    // The floating-point helpers, as LibcBridge answers them: each the one
    // host instruction the device's helper is (vfp_op), under the guest's
    // mode that fpLive put in above, raising that instruction's flags and no
    // other's -- and the same registers written: retf touches r0 alone, retd
    // and ret64 the pair.
    case FastImport::AddDf: putd(vfp_op::add(d64(0), d64(2))); break;
    case FastImport::SubDf: putd(vfp_op::sub(d64(0), d64(2))); break;
    case FastImport::MulDf: putd(vfp_op::mul(d64(0), d64(2))); break;
    case FastImport::DivDf: putd(vfp_op::div(d64(0), d64(2))); break;
    case FastImport::NegDf: putd(vfp_op::neg(d64(0))); break;
    case FastImport::AddSf: putf(vfp_op::add(f32(0), f32(1))); break;
    case FastImport::SubSf: putf(vfp_op::sub(f32(0), f32(1))); break;
    case FastImport::MulSf: putf(vfp_op::mul(f32(0), f32(1))); break;
    case FastImport::DivSf: putf(vfp_op::div(f32(0), f32(1))); break;
    case FastImport::NegSf: putf(vfp_op::neg(f32(0))); break;
    case FastImport::ExtendSfDf: putd(vfp_op::extend(f32(0))); break;
    case FastImport::TruncDfSf: putf(vfp_op::trunc(d64(0))); break;
    case FastImport::FloatSiDf:
        putd(vfp_op::floatDouble(static_cast<int32_t>(cpu_.r[0])));
        break;
    case FastImport::FloatSiSf:
        putf(vfp_op::floatSingle(static_cast<int32_t>(cpu_.r[0])));
        break;
    case FastImport::FloatUnsSiDf: putd(vfp_op::floatDouble(cpu_.r[0])); break;
    case FastImport::FloatUnsSiSf: putf(vfp_op::floatSingle(cpu_.r[0])); break;
    // Toward nought and saturating, a NaN nought, with IOC where either.
    case FastImport::FixDfSi: cpu_.r[0] = static_cast<uint32_t>(vfp_op::fix(d64(0))); break;
    case FastImport::FixSfSi: cpu_.r[0] = static_cast<uint32_t>(vfp_op::fix(f32(0))); break;
    case FastImport::FixUnsDfSi: cpu_.r[0] = vfp_op::fixuns(d64(0)); break;
    case FastImport::FixUnsSfSi: cpu_.r[0] = vfp_op::fixuns(f32(0)); break;
    case FastImport::FixUnsDfDi:
        put64(static_cast<uint64_t>(d64(0)));
        break;
    case FastImport::FloatUnDiDf:
        putd(static_cast<double>(u64(0)));
        break;
    case FastImport::FloatDiDf:
        putd(static_cast<double>(static_cast<int64_t>(u64(0))));
        break;
    // The bulk memory calls, with LibcBridge's own bounds: every byte mapped,
    // and nothing under a memory watch, which reports bulk writes from its own
    // arm. A guest can load its atlases inside -glkView:drawInRect:
    // through millions of small memcpys, each of which was a stop and a
    // re-entry of this loop on its way to a three-line copy.
    case FastImport::Memmove:
    case FastImport::Memset:
    case FastImport::Bzero: {
        if (detail::g_mwatch_hi != 0) return false;
        const uint32_t d = cpu_.r[0];
        const uint32_t n = op == FastImport::Bzero ? cpu_.r[1] : cpu_.r[2];
        auto mapped = [&](uint32_t g) {
            return static_cast<uint64_t>(g) + n <= GuestMemory::kAddressSpace &&
                   memory_.regionEnd(g) >= static_cast<uint64_t>(g) + n;
        };
        if (n == 0) break;
        if (!mapped(d)) return false;
        if (op == FastImport::Memmove) {
            const uint32_t s = cpu_.r[1];
            if (!mapped(s)) return false;
            memmove(memory_.host(d), memory_.host(s), n);
        } else {
            memset(memory_.host(d), op == FastImport::Memset ? static_cast<int>(cpu_.r[1]) : 0, n);
        }
        break;
    }
    // The reads. A string is answered here only when its terminator is inside
    // the region it starts in, and a null or unmapped pointer is not answered
    // at all: LibcBridge reads those as empty, and that is its rule to keep.
    // strlen leads the heartbeats' trap counts in fifteen apps of the crawl,
    // with strcmp, memcmp and __tolower not far behind.
    case FastImport::Strlen:
    case FastImport::Strcmp:
    case FastImport::Strncmp: {
        auto terminated = [&](uint32_t g, size_t* len) {
            if (g < 0x1000) return false;
            const uint32_t end = memory_.regionEnd(g);
            if (end <= g) return false;
            const char* c = reinterpret_cast<const char*>(memory_.host(g));
            const size_t n = strnlen(c, end - g);
            if (n == end - g) return false;
            *len = n;
            return true;
        };
        size_t lx = 0, ly = 0;
        if (!terminated(cpu_.r[0], &lx)) return false;
        if (op == FastImport::Strlen) {
            cpu_.r[0] = static_cast<uint32_t>(lx);
            break;
        }
        if (!terminated(cpu_.r[1], &ly)) return false;
        // LibcBridge compares at most 16 MB of each, and a string that long
        // is its question to answer.
        constexpr size_t kLong = 16u << 20;
        if (lx >= kLong || ly >= kLong) return false;
        const char* x = reinterpret_cast<const char*>(memory_.host(cpu_.r[0]));
        const char* y = reinterpret_cast<const char*>(memory_.host(cpu_.r[1]));
        cpu_.r[0] = static_cast<uint32_t>(op == FastImport::Strcmp ? strcmp(x, y)
                                                                    : strncmp(x, y, cpu_.r[2]));
        break;
    }
    case FastImport::Memcmp: {
        const uint32_t p = cpu_.r[0], q = cpu_.r[1], n = cpu_.r[2];
        auto mapped = [&](uint32_t g) {
            return static_cast<uint64_t>(g) + n <= GuestMemory::kAddressSpace &&
                   memory_.regionEnd(g) >= static_cast<uint64_t>(g) + n;
        };
        if (n && (!mapped(p) || !mapped(q))) return false;
        cpu_.r[0] = n ? static_cast<uint32_t>(memcmp(memory_.host(p), memory_.host(q), n)) : 0u;
        break;
    }
    case FastImport::ToLower:
    case FastImport::ToUpper: {
        const int c = static_cast<int32_t>(cpu_.r[0]);
        cpu_.r[0] = static_cast<uint32_t>(op == FastImport::ToUpper ? toupper(c) : tolower(c));
        break;
    }
    // A step along a std::map: the bridge's own walk, over the same checked
    // links, and a node or a link that is not mapped is the bridge's to
    // report. A guest's first frame can walk its maps fourteen million times,
    // each step a stop, a locked import and libstdc++'s whole string and
    // stream chain on the way to twenty lines.
    case FastImport::RbNext:
    case FastImport::RbPrev: {
        uint32_t to = 0;
        if (!LibcBridge::rbStep(memory_, cpu_.r[0], op == FastImport::RbNext, &to)) return false;
        cpu_.r[0] = to;
        break;
    }
    case FastImport::MachAbsoluteTime: {
        // The host's ticks, as the bridge answers them; see _mach_absolute_time.
        put64(mach_absolute_time());
        break;
    }
    // Answered above, by the bridge's own body, before the count.
    case FastImport::PthreadSelf:
    case FastImport::GetSpecific:
    case FastImport::SetSpecific:
    case FastImport::Errno:
        break;
    case FastImport::No:
        return false;
    default: {
        // The comparison blocks, which are ranges rather than cases; see
        // floatCompare for what each spelling answers.
        const uint8_t code = static_cast<uint8_t>(op);
        const uint8_t first = static_cast<uint8_t>(FastImport::CmpDf);
        if (code < first || code > static_cast<uint8_t>(FastImport::VfpCmpSfLast))
            return false;
        const uint8_t at = code - first;  // 0..27: four blocks of seven
        const bool vfp = at >= 14, single = at % 14 >= 7;
        if (vfp) {
            // VCMP, under the guest's mode, and its flags left in FPSCR.
            const uint32_t nzcv = single ? vfp_op::compareFlags(f32(0), f32(1))
                                         : vfp_op::compareFlags(d64(0), d64(2));
            vfp_op::leaveCompareFlags(cpu_, nzcv);
            cpu_.r[0] = vfp_op::compareAnswer(static_cast<FloatCmp>(at % 7), nzcv);
            break;
        }
        const double x = single ? f32(0) : d64(0), y = single ? f32(1) : d64(2);
        cpu_.r[0] = static_cast<uint32_t>(
            floatCompare(static_cast<FloatCmp>(at % 7), vfp, x, y));
        break;
    }
    }
    // The plain return the bridge's arm makes: pc from lr. The SjLj pair
    // writes no result -- both calls are void, so no caller may read r0, and
    // the bridge leaves it alone -- and the arithmetic writes exactly the
    // registers the bridge's ret32 and ret64 would. A shim that behaved one way
    // on most traps and another on the ones that go the long way would be a bug
    // nobody could reproduce.
    cpu_.pc() = cpu_.lr() & ~1u;
    return true;
}

// An arrival at an import's stub, whose three instructions load a pointer the
// loader filled before the app started and branch through it: the pointer is
// read here instead. False, with nothing changed, for an address in a stub
// section that is not the start of a stub. See addStubs.
__attribute__((always_inline)) inline bool Interpreter::takeStub(uint32_t pc) {
    if (const uint32_t ptr = stubPointerFor(pc)) {
        const uint32_t instructions = stubInstructionsAt(pc);
        stub_instructions_saved_ += instructions;
        // The value, not a cached target: a guest that rebinds a
        // symbol writes this word, and the stub would have read
        // it too. `ldr pc` takes the thumb bit with it and the pc
        // map absorbs it, which is what the three instructions do.
        cpu_.pc() = memory_.read<uint32_t>(ptr);
        // And ip, which the two indirect forms leave holding the
        // pointer's own address: `ldr ip, ...; ldr pc, [ip]`. A
        // pointer that still names a binder inside the image --
        // one that resolves the symbol itself the first time, as
        // dyld_stub_binding_helper did -- is told by ip which
        // pointer it was reached through, and writes the answer
        // back there. The four-byte `ldr pc, [pc, #imm]` loads
        // nothing but pc.
        if (instructions > 1) cpu_.r[12] = ptr;
        want_mode_ = modeOfTarget(cpu_.pc());
        // As the stub left them: its last instruction is a load
        // into pc, not a call and not a backward branch.
        last_was_call_ = false;
        took_backward_ = false;
        ++stubs_taken_;
        return true;
    }
    return false;
}

// An arrival at an import's trap: one of the handful the loop answers itself,
// or the stop. See fastImport: it returns false for everything not on the
// table, and the stop is then the one that was always taken.
__attribute__((always_inline)) inline bool Interpreter::takeTrap(uint32_t pc) {
    const uint32_t import = loader_.importIndexForTrap(pc);
    if (fastImport(import)) {
        // Both classifications have to be cleared, exactly as
        // runInner clears them across a run boundary and for the
        // same reason. The pc is now the return address of the call
        // that reached the trap: that is not a call arrival, and it
        // is not a loop head, so neither half of the compiled-entry
        // gate may fire on it. Left set, `last_was_call_` would
        // hand recompilerLookup the address *after* a call and run
        // whatever function happens to start there.
        last_was_call_ = false;
        took_backward_ = false;
        return true;
    }
    stop_pc_ = pc;
    stop_import_ = import;
    g_fault_armed = 0;
    return false;
}

// A slice in the Rust loop (rust/crates/ios32-interpreter/src/run.rs).
//
// The loop is handed this object's own head -- see the shared state at the top
// of the class -- with the window's base, what runInner settled for the slice,
// and the three doors back: an arrival it does not take by itself, a record it
// does not run, and a record only the sweep vouched for. It returns as
// runLoop returns, with one answer more: a guest access of its own faulted.
// The handler has stepped over that access and noted the address, the loop has
// returned through its own frames, and the fault is landed here by jumping to
// runInner's pad, which is still this call's caller -- so what the pad does
// with a fault, and what answerGuardFault makes of one, is the same code for
// both loops. A fault inside one of the three doors is a fault in C++ and
// jumps to that pad from where it is, over a Rust frame that owns nothing.
// IOS32_FPWATCH, asked once a process and told to the Rust side a run and a
// stepped record: its report of a float that leaves any sane range is made
// there, where the float is made.
//
// Put in line: runRust asks at every run, and as a function of its own this
// was a call and a guard check of each run a guest makes between two imports.
__attribute__((always_inline))
static uint8_t floatFlags() {
    static const bool fpwatch = getenv("IOS32_FPWATCH") != nullptr;
    return fpwatch ? IOS32_INTERPRETER_FPWATCH : 0;
}

#if IOS32_JIT
// The process's JITs by their numbers, and where blocks run: kept beside the
// fault handler (core/src/interpreter.cpp), which asks whether a fault's pc
// is a block's. See ios32/jit.h.
//
// g_jits_told is held by whoever tells every JIT of a switch thrown
// (tellJitsOfSwitches), for as long as it is in one of them, and by removeJit
// where it takes a JIT out: a JIT that is being told is not freed under the
// telling. Nothing on the way from block to block takes it.
static std::mutex g_jits_told;

void tellJitsOfSwitches() {
    std::lock_guard<std::mutex> hold(g_jits_told);
    const uint32_t used = g_jits_used.load(std::memory_order_acquire);
    for (uint32_t n = 1; n <= used; ++n) {
        if (Ios32Jit* jit = g_jits[n].jit.load(std::memory_order_acquire))
            ios32_jit_switched(jit, detail::g_mwatch_hi != 0, detail::g_null_page_faults);
    }
}

void tellJitsOfAddressesGivenUp(uint32_t lo, uint32_t span) {
    std::lock_guard<std::mutex> hold(g_jits_told);
    const uint32_t used = g_jits_used.load(std::memory_order_acquire);
    for (uint32_t n = 1; n <= used; ++n) {
        if (Ios32Jit* jit = g_jits[n].jit.load(std::memory_order_acquire))
            ios32_jit_given_up(jit, lo, span);
    }
}

uint32_t addJit(Ios32Jit* jit, const Loader* session) {
    // From the first JIT on, the throwing of a switch is said to the JITs.
    detail::g_switch_thrown = &tellJitsOfSwitches;
    for (uint32_t n = 1; n <= kMaxJits; ++n) {
        Ios32Jit* none = nullptr;
        if (!g_jits[n].jit.compare_exchange_strong(none, jit, std::memory_order_acq_rel)) continue;
        for (auto& count : g_jits[n].elsewhere) count.store(0, std::memory_order_relaxed);
        // And what the interpreters of the number's last JIT handed in after
        // its counts were last read: none of it is this one's.
        for (auto& count : g_jits[n].handed) count.store(0, std::memory_order_relaxed);
        g_jits[n].session.store(session, std::memory_order_release);
        uint32_t used = g_jits_used.load(std::memory_order_acquire);
        while (used < n && !g_jits_used.compare_exchange_weak(used, n, std::memory_order_acq_rel)) {
        }
        return n;
    }
    return 0;
}

void removeJit(uint32_t number) {
    if (number == 0 || number > kMaxJits) return;
    std::lock_guard<std::mutex> hold(g_jits_told);
    g_jits[number].session.store(nullptr, std::memory_order_release);
    g_jits[number].jit.store(nullptr, std::memory_order_release);
}

void noteJitCode(const void* code, size_t size) {
    g_jit_code = reinterpret_cast<uintptr_t>(code);
    g_jit_code_size = size;
}

// Out of line and cold: a slice turned away from its JIT is one with a
// facility, a probe, a gate or a check, and the plain slice never comes here.
__attribute__((noinline, cold)) void noteSliceElsewhere(uint32_t number, JitSliceReason why) {
    if (number == 0 || number > kMaxJits || why >= JitSliceReason::Count) return;
    g_jits[number].elsewhere[size_t(why)].fetch_add(1, std::memory_order_relaxed);
}

void slicesElsewhere(uint32_t number, uint64_t* out) {
    for (size_t k = 0; k < size_t(JitSliceReason::Count); ++k)
        out[k] = number == 0 || number > kMaxJits
                     ? 0
                     : g_jits[number].elsewhere[k].load(std::memory_order_relaxed);
}
#endif

StopReason Interpreter::runRust(uint64_t max_steps, bool gate_open, bool probing,
                                bool have_cntfns, bool have_skipfns) {
    settled_ = {gate_open, probing, have_cntfns, have_skipfns};
    // An arrival is the loop's own to take only when nothing here has
    // anything to say about one: no probe and no gate. A stand-in is no
    // reason, however many there are: the loop has the table of their
    // addresses (settleStandins) and asks about an arrival at one of them.
    const bool plain = !probing && !gate_open;
    run_flags_ = static_cast<uint8_t>((kFuseCmpBranch ? IOS32_INTERPRETER_FUSE : 0) |
                                      (gate_open ? IOS32_INTERPRETER_GATE : 0) |
                                      (plain ? IOS32_INTERPRETER_PLAIN_ARRIVAL : 0) | floatFlags());
    base_ = memory_.base();
    host_ = &kRustHost;
    // A run that begins on an import's stub or trap would ask rustArrive
    // before it did anything else, and most such runs end there, in the
    // stop: asked here, they end without the Rust loop having been entered
    // and left. The same question, answered by the same function, a call
    // earlier; a run that begins anywhere else pays two compares for it.
    uint64_t taken = 0;
    if (plain && (cpu_.pc() - stub_lo_ < stub_span_ || Loader::isTrap(cpu_.pc()))) {
        const StopReason stop = arriveAtImport(max_steps, &taken);
        if (stop != StopReason::Running) return stop;
    }
#if IOS32_JIT
    // The same slice in the JIT, where this interpreter has one: the loop
    // below with one more way to run a straight line, which ends as that loop
    // would have -- the same answer, pc and count of instructions -- and so
    // is landed below as it is. Its arrivals are this object's as before
    // (rustArrive), and a fault of an access the interpreter made for it comes
    // back as one. Only a slice the Rust loop would have taken its own
    // arrivals in is the JIT's: with a probe or a gate every arrival is
    // asked of runLoop, and that slice stays here.
    // And not: with a check hung (m32run --interpreter-diff), which the
    // JIT's blocks note no store for; nor with the pair not fused
    // (IOS32_NOFUSE), which its blocks are cut to; nor with the floats
    // watched (IOS32_FPWATCH), which is a report the interpreter makes where
    // it makes a single, and a block makes its singles itself. A guest access a block
    // makes may fault: the handler jumps to runInner's pad from inside the
    // block, over this frame and the library's, and the pad puts the guest's
    // state back. The null page's fault, where the guest asked for it, is
    // one of those: the JIT makes its blocks with a guard in front of a load
    // for as long as the switch is on, and the guard leaves by a fault.
    //
    // The JIT is the session's, and other threads are in it now: each with
    // an interpreter of its own, which is all a slice is handed. A session
    // that runs interpreted in a build with a JIT pays the one test of jit_.
    if (__builtin_expect(jit_ != 0, 0) && plain && !check_ && kFuseCmpBranch &&
        !(run_flags_ & IOS32_INTERPRETER_FPWATCH)) {
        const uint32_t r = ios32_jit_run(g_jits[jit_].jit.load(std::memory_order_relaxed), core(),
                                         max_steps - taken);
        if (r == IOS32_RUN_FAULT || r == IOS32_RUN_NULL_FAULT) {
            if (r == IOS32_RUN_NULL_FAULT) g_fault_addr = fault_addr_;
            g_fault_armed = 0;
            _longjmp(g_fault_jmp, 1);
        }
        g_fault_armed = 0;
        return static_cast<StopReason>(r);
    }
    // A slice of an interpreter that has a JIT, and not the JIT's: counted
    // by the first reason it is not, so that the session says so when it
    // ends. One test of jit_ more, on a path that has something armed.
    if (__builtin_expect(jit_ != 0, 0))
        noteSliceElsewhere(jit_, probing             ? JitSliceReason::Probe
                                 : gate_open         ? JitSliceReason::Gate
                                 : check_            ? JitSliceReason::Check
                                 : !kFuseCmpBranch   ? JitSliceReason::NoFuse
                                                     : JitSliceReason::FpWatch);
#endif
    const uint32_t r = check_ ? ios32_interpreter_run_checked(core(), max_steps - taken)
                              : ios32_interpreter_run(core(), max_steps - taken);
    if (r == IOS32_RUN_FAULT || r == IOS32_RUN_NULL_FAULT) {
        // The fault a guest asked for of a null-page load is one the loop
        // made no access for, so no handler has said where: the loop has.
        if (r == IOS32_RUN_NULL_FAULT) g_fault_addr = fault_addr_;
        g_fault_armed = 0;
        _longjmp(g_fault_jmp, 1);
    }
    g_fault_armed = 0;
    return static_cast<StopReason>(r);
}

// The arrival is the library's, which answers an import of its own and hands
// every other arrival on to rustArrive (arrive_host_): see
// ios32_interpreter_arrive.
const Ios32InterpreterHost Interpreter::kRustHost = {&ios32_interpreter_arrive,
                                                &Interpreter::rustHostOp,
                                                &Interpreter::rustUnverified,
                                                &Interpreter::rustStored};

// A store the memory watch covers, as the Rust side tells of one: the
// watch's own report, which GuestMemory::write makes of a store made in C++.
void Interpreter::rustStored(uint32_t addr, uint32_t size, uint64_t value) noexcept {
    detail::reportWrite(addr, size, value);
}

// The end of the run of regions `addr` is in, as the library asks it of an
// import's pointer (Ios32Interpreter::region_end): GuestMemory's own answer.
uint32_t Interpreter::rustRegionEnd(const void* memory, uint32_t addr) noexcept {
    return static_cast<const GuestMemory*>(memory)->regionEnd(addr);
}

// The arrival an import's call makes -- its stub, and the trap the stub's
// pointer names -- taken as runLoop takes it and without entering runLoop.
//
// Why: of what a call of an import cost through the Rust loop over what it
// cost through this one, most was this arrival's way round. The Rust loop
// asks rustArrive, rustArrive ran runLoop<false, true>, and that function
// is the whole of the arrival -- the probes with their line buffers, the
// stand-ins, the compiled-entry gate, code lowered where the guest arrives
// -- so it is entered with seven pairs of registers saved, half a kilobyte
// of frame and a stack guard, to do two words of work and return a stop. The
// C++ loop pays for that frame once a run, as its own; the Rust loop paid
// for it a second time beside its own.
//
// Nothing is decided here that runLoop does not decide. It is the first two
// turns of its arrival for the case where every other part of the arrival
// has nothing to say, which is what IOS32_INTERPRETER_PLAIN_ARRIVAL already means
// -- no probe, no gate, no stand-in but at an address of the table -- and each turn is the
// piece runLoop itself runs, takeStub and takeTrap, in its order, charged a
// step as it charges one: a pc in a stub section whose pointer is taken;
// then, if that or the pc as it came is an import's trap and not the address
// with a stand-in, the trap answered by fastImport or the stop. Whatever
// else the pc is, and whatever follows a trap the loop answered, is
// runLoop's as before: this returns Running, with `*taken` the steps it
// charged, and the pc, want_mode_ and the two classifications as runLoop's
// own turns would have left them for its next.
StopReason Interpreter::arriveAtImport(uint64_t left, uint64_t* taken) {
    *taken = 0;
    // runLoop ends a slice that is spent between two turns. With room for
    // both of these and the one after there is nothing to count; a slice
    // shorter than that is its to end.
    if (left < 3) return StopReason::Running;
    uint32_t pc = cpu_.pc();
    if (pc - stub_lo_ < stub_span_) {
        stop_pc_ = pc;
        // takeStub leaves want_mode_ as the pointer names it, which is what
        // taking it first and clearing it would come to; where no stub is
        // taken it is left for runLoop to take.
        if (!takeStub(pc)) return StopReason::Running;
        *taken = 1;
        pc = cpu_.pc();
    }
    if (!Loader::isTrap(pc) || pc - stub_lo_ < stub_span_ || atStandin(pc))
        return StopReason::Running;
    stop_pc_ = pc;
    want_mode_ = 0;
    if (takeTrap(pc)) {
        ++*taken;
        return StopReason::Running;
    }
#if IOS32_JIT
    ++tally_.import_stops;
#endif
    return StopReason::ImportTrap;
}

// The C++ loop's own arrival, run until there is a record to execute.
uint32_t Interpreter::rustArrive(Ios32Interpreter* core, uint64_t left, uint64_t* charged,
                                 const Ios32Record** rec, uint32_t* index) noexcept {
    Interpreter* self = reinterpret_cast<Interpreter*>(core);
    uint64_t taken = 0;
#if IOS32_JIT
    ++self->tally_.host_arrivals;
#endif
    if (self->run_flags_ & IOS32_INTERPRETER_PLAIN_ARRIVAL) {
        const StopReason stop = self->arriveAtImport(left, &taken);
        if (stop != StopReason::Running) return static_cast<uint32_t>(stop);
    }
    const auto s = self->settled_;
    const StopReason r = self->runLoop<false, true>(left - taken, s.gate_open, s.probing,
                                                    s.have_cntfns, s.have_skipfns);
    *charged = taken + self->arrive_charged_;
    *rec = reinterpret_cast<const Ios32Record*>(self->arrived_);
    *index = self->arrived_idx_;
    return static_cast<uint32_t>(r);
}

// One record the Rust loop leaves to the host: the stops (SVC, BKPT, UDF),
// which hostRecord answers, and a store that found a memory watch armed in
// the middle of a slice begun without one, which the instantiation that tells
// the watch of it makes.
uint32_t Interpreter::rustHostOp(Ios32Interpreter* core, const Ios32Record* rec, uint32_t pc,
                                 uint32_t* next_pc) noexcept {
    Interpreter* self = reinterpret_cast<Interpreter*>(core);
    return self->stepLeft(IOS32_STEP_HOST, *reinterpret_cast<const Record*>(rec), pc, next_pc) ? 1u
                                                                                             : 0u;
}

// A record of the linear sweep's that the Rust loop fell into: what runLoop
// does with one at the same place.
uint32_t Interpreter::rustUnverified(Ios32Interpreter* core, const Ios32Record* rec,
                                     uint32_t pc) noexcept {
    Interpreter* self = reinterpret_cast<Interpreter*>(core);
    const Record* in = reinterpret_cast<const Record*>(rec);
    if (kStrictCode) {
        self->stop_pc_ = pc;
        self->stop_record_ = in;
        return static_cast<uint32_t>(StopReason::UnverifiedCode);
    }
    verifyOnDemand(in, pc, self->cpu_.lr());
    return 0;
}

uint32_t Interpreter::stepRecordRust(const Record& in, uint32_t pc, uint32_t* next_pc) {
    stop_ = StopReason::Running;
    const uint32_t r =
        ios32_interpreter_step_checked(core(), reinterpret_cast<const Ios32Record*>(&in), pc, next_pc);
    if (r == IOS32_STEP_FAULT) fault_addr_ = g_fault_addr;
    if (r == IOS32_STEP_STOP || r == IOS32_STEP_UNMADE) stop_record_ = &in;
    return r;
}

// One record of a guest, run by the Rust side against this object's state,
// for the loop the debug facilities have, for stepRecord and for stepOne,
// which have no other way to run one. True when it ran, with `*next_pc` where
// control goes; false when it stopped, with stop_ the reason. A fault leaves
// as a fault taken in C++ leaves, by the pad that is armed.
//
// Which instantiation runs it is asked a record: the one that observes while
// a memory watch is armed, since a store under one is told to the watch, or
// while m32run --interpreter-diff has hung a check on this interpreter; the plain
// one otherwise. Put in line, so that the loop pays a call into the library
// and not two.
__attribute__((always_inline))
inline bool Interpreter::stepGuest(const Record& in, uint32_t pc, uint32_t* next_pc) {
    const Ios32Record* rec = reinterpret_cast<const Ios32Record*>(&in);
    const uint32_t r = __builtin_expect(check_ != nullptr || *mwatch_hi_ != 0, 0)
                           ? ios32_interpreter_step_checked(core(), rec, pc, next_pc)
                           : ios32_interpreter_step(core(), rec, pc, next_pc);
    if (__builtin_expect(r == IOS32_STEP_DONE, 1)) return true;
    return stepLeft(r, in, pc, next_pc);
}

// Everything a step answers but "it ran".
__attribute__((noinline, cold))
bool Interpreter::stepLeft(uint32_t answer, const Record& in, uint32_t pc, uint32_t* next_pc) {
    const Ios32Record* rec = reinterpret_cast<const Ios32Record*>(&in);
    switch (answer) {
        case IOS32_STEP_DONE:
            return true;
        case IOS32_STEP_HOST:
            // The three stops are the host's. Anything else handed back is a
            // store the plain instantiation met a memory watch at, armed
            // since the record was begun: the observing one makes it.
            if (in.op == OP_SVC || in.op == OP_UDF || in.op == OP_BKPT) return hostRecord(in, pc);
            answer = ios32_interpreter_step_checked(core(), rec, pc, next_pc);
            if (answer == IOS32_STEP_HOST) return hostRecord(in, pc);
            return stepLeft(answer, in, pc, next_pc);
        case IOS32_STEP_NULL_FAULT:
            // The fault a guest asked for of a load from the null page is
            // one somebody has to be there to take. With no pad armed -- a
            // probe stepping a record by itself -- the load reads what the
            // loader left there, as it always did: the record again, with
            // the switch off for it.
            if (!g_fault_armed) {
                static const bool kNever = false;
                const bool* const asked = null_page_faults_;
                null_page_faults_ = &kNever;
                answer = ios32_interpreter_step(core(), rec, pc, next_pc);
                null_page_faults_ = asked;
                return stepLeft(answer, in, pc, next_pc);
            }
            g_fault_addr = fault_addr_;
            [[fallthrough]];
        case IOS32_STEP_FAULT:
            // The handler stepped over the access and noted the address;
            // the fault is landed where a fault taken in C++ lands. With no
            // pad armed there is nowhere to land it, and it is a stop.
            if (g_fault_armed) {
                g_fault_armed = 0;
                _longjmp(g_fault_jmp, 1);
            }
            fault_addr_ = g_fault_addr;
            stop_ = StopReason::MemoryFault;
            return false;
        default:
            // IOS32_STEP_STOP, IOS32_STEP_UNMADE: the Rust side has said why.
            return false;
    }
}

template <bool kInstr, bool kArrive>
StopReason Interpreter::runLoop(uint64_t max_steps, const bool gate_open,
                                const bool probing, const bool have_cntfns,
                                const bool have_skipfns) {
    // Out of the loop only so the frame is set up once; the watch fills them.
    uint32_t before[16];
    uint64_t before_d[32];
    // Read under `probing`, which already says whether any probe is armed.
    const bool have_regprobes = !regprobes.empty();

    // What the fetch below needs to stay off the pc map. `in` is the record
    // the previous instruction fell into, carried across iterations and null
    // when the pc moved anywhere else; `pc` is its address, kept here so the
    // straight line never reads r15 back out of the register file.
    // Not hoisted any more: which image the pc is in can change mid-run, and
    // the record numbers this indexes belong to whichever one that is.
    const Record* in = nullptr;
    uint32_t in_idx = 0;
    uint32_t pc = 0;
    // Where the watched pc came from. Only the instrumented path keeps them,
    // because only the watch reads them.
    uint32_t prev_pc = 0, src_pc = 0;
    for (uint64_t i = 0; i < max_steps; ++i) {
        // Whether this pc was fallen into or arrived at. A fall-through leaves
        // `in` set from the last iteration; a taken branch, a computed one and
        // a bridge that resumed the guest somewhere new all clear it. Only the
        // second kind can put the pc where no branch in the binary points, so
        // the watch prints a source for it and stays quiet otherwise. Read
        // here because the fetch below fills `in` in and the answer is gone.
        const bool arrived_here = kInstr && (in == nullptr);
        // The cold half of the fetch: everything that only a pc arriving from
        // somewhere else can need. A fall-through skips the lot -- the gate
        // cannot fire on one (neither classification below is true of an
        // instruction that fell through), and an address the record array
        // covers is neither the return sentinel nor a trap.
        if (!in) {
            pc = cpu_.pc();
            stop_pc_ = pc;  // so a fault knows which instruction was running
            // Which instruction set the arrival named, taken now so that no
            // later arrival -- a stub, a trap, a compiled body -- reads it. A
            // pc with bit 0 set names Thumb by itself: a callback's entry, a
            // return a bridge made to a Thumb caller's lr.
            const uint8_t want =
                want_mode_ ? want_mode_ : (pc & 1) ? (kWantThumb | kWantByValue) : 0;
            want_mode_ = 0;
            // An import stub, whose three instructions load a pointer the
            // loader filled before the app started and branch through it.
            // Read the pointer here instead. One unsigned compare says no for
            // every address that is not in a stub section, which is every
            // address a guest spends its time at. See addStubs.
            if (__builtin_expect(pc - stub_lo_ < stub_span_, 0)) {
                if (takeStub(pc)) continue;
            }
            if (__builtin_expect(probing, 0)) {
                if (have_cntfns) {
                    static uint64_t cnt_total = 0;
                    for (auto& [fn, count] : cntfns) {
                        if ((pc & ~1u) == fn) {
                            ++count;
                            if (++cnt_total % 4096 == 0) {
                                char line[256];
                                int nw = snprintf(line, sizeof line, "ios32: cntfn");
                                for (const auto& [f2, c2] : cntfns)
                                    nw += snprintf(line + nw, sizeof line - nw,
                                                   " %x=%llu", f2,
                                                   (unsigned long long)c2);
                                fprintf(stderr, "%s\n", line);
                            }
                            break;
                        }
                    }
                }
                if (have_regprobes) {
                    for (size_t pi = 0; pi < regprobes.size(); ++pi) {
                        const uint32_t at = regprobes[pi];
                        if ((pc & ~1u) != at) continue;
                        // IOS32_REGPROBE_IF=rN=value: only the arrivals where a
                        // register holds that value -- a probe on a loop that
                        // runs every frame, asked about the one pass in a
                        // thousand that carries a null.
                        static const std::pair<int, uint32_t> when = [] {
                            const char* v = getenv("IOS32_REGPROBE_IF");
                            unsigned reg = 0;
                            long val = 0;
                            if (!v || sscanf(v, "r%u=%li", &reg, &val) != 2 || reg > 15)
                                return std::pair<int, uint32_t>{-1, 0};
                            return std::pair<int, uint32_t>{static_cast<int>(reg),
                                                            static_cast<uint32_t>(val)};
                        }();
                        if (when.first >= 0 && cpu_.r[when.first] != when.second) continue;
                        // Four hundred lines each, not between them: a probe on
                        // an interpreter's entry spent the whole budget before
                        // the collector's one fired, and a guest's single
                        // collection was the line the run was for.
                        static std::atomic<uint32_t> said[16];
                        if (said[pi < 16 ? pi : 15].fetch_add(1, std::memory_order_relaxed) >= 400)
                            break;
                        const auto& r = cpu_.r;
                        fprintf(stderr,
                                "ios32: probe %#x: r0 %#x r1 %#x r2 %#x r3 %#x r4 %#x "
                                "r5 %#x r6 %#x r7 %#x r8 %#x r9 %#x r10 %#x r11 %#x "
                                "r12 %#x sp %#x lr %#x\n",
                                at, r[0], r[1], r[2], r[3], r[4], r[5], r[6], r[7], r[8],
                                r[9], r[10], r[11], r[12], cpu_.sp(), cpu_.lr());
                        // And who called, by the r7 chain: past the first
                        // call lr is long gone, and "which caller handed this
                        // in" is the next question a conditional probe asks.
                        {
                            char line[256];
                            int at_ = snprintf(line, sizeof line, "ios32:   frames:");
                            uint32_t fp = r[7];
                            for (int k = 0; k < 8 && fp >= 0x1000 && (fp & 3) == 0 &&
                                            memory_.isMapped(fp) && memory_.regionEnd(fp) >= fp + 8 &&
                                            at_ > 0 && at_ < static_cast<int>(sizeof line) - 12;
                                 ++k) {
                                at_ += snprintf(line + at_, sizeof line - at_, " %#x",
                                                memory_.read<uint32_t>(fp + 4));
                                const uint32_t up = memory_.read<uint32_t>(fp);
                                if (up <= fp) break;
                                fp = up;
                            }
                            fprintf(stderr, "%s\n", line);
                        }
                        // And the strings the registers point at, which is
                        // what a probe on a path or a name is usually after --
                        // the callee-saved ones too: inside a loop the name
                        // being compared lives in r4..r11, and the arguments
                        // are whatever the last call left there.
                        for (int k = 0; k < 13; ++k) {
                            const uint32_t p = r[k];
                            if (p < 0x1000 || !memory_.isMapped(p)) continue;
                            const uint32_t end = memory_.regionEnd(p);
                            const char* c = reinterpret_cast<const char*>(memory_.host(p));
                            uint32_t n = 0;
                            while (n < 96 && p + n < end && c[n] >= 0x20 && c[n] < 0x7f) ++n;
                            if (n >= 2 && (p + n >= end || c[n] == 0 || n == 96))
                                fprintf(stderr, "ios32:   r%d -> \"%.*s\"\n", k, (int)n, c);
                        }
                        // IOS32_REGPROBE_WORDS=n: and the first n words each
                        // register points at, then those of the word it holds
                        // first -- a struct passed by pointer and an object
                        // behind a handle-like slot are the two shapes a
                        // stripped binary hides its numbers in. r4 to r11 too:
                        // where a call has come back they are what the caller
                        // was at.
                        static const uint32_t words = [] {
                            const char* v = getenv("IOS32_REGPROBE_WORDS");
                            return v ? static_cast<uint32_t>(strtoul(v, nullptr, 0)) : 0u;
                        }();
                        auto dump = [&](const char* name, uint32_t p) {
                            if (!words || p < 0x1000 || !memory_.isMapped(p)) return;
                            const uint32_t end = memory_.regionEnd(p);
                            char line[512];
                            int at_ = snprintf(line, sizeof line, "ios32:   %s %#x:", name, p);
                            for (uint32_t w = 0; w < words && w < 24 && p + w * 4 + 4 <= end &&
                                                 at_ > 0 && at_ < static_cast<int>(sizeof line) - 12;
                                 ++w)
                                at_ += snprintf(line + at_, sizeof line - at_, " %08x",
                                                memory_.read<uint32_t>(p + w * 4));
                            fprintf(stderr, "%s\n", line);
                        };
                        for (int k = 0; k < 12 && words; ++k) {
                            if (k == 7) continue;  // the frame, said above
                            const uint32_t p = r[k];
                            char name[12];
                            snprintf(name, sizeof name, "[r%d]", k);
                            dump(name, p);
                            if (p >= 0x1000 && memory_.isMapped(p) && memory_.regionEnd(p) >= p + 4u) {
                                snprintf(name, sizeof name, "[[r%d]]", k);
                                dump(name, memory_.read<uint32_t>(p));
                            }
                        }
                        break;
                    }
                }
                if (have_skipfns) {
                    bool skipped = false;
                    for (uint32_t fn : skipfns) {
                        if ((pc & ~1u) == fn) {
                            cpu_.r[0] = 0;
                            cpu_.pc() = cpu_.lr() & ~1u;
                            last_was_call_ = false;
                            took_backward_ = false;
                            skipped = true;
                            break;
                        }
                    }
                    if (skipped) continue;
                }
                if (adxprobe && fnprobe_pc && (pc & ~1u) == fnprobe_pc) {
                    static uint64_t probes = 0;
                    static uint32_t prev_r0 = 0;
                    if (++probes <= 1200) {
                        // Previous call's r0 buffer, read back as floats: whether the
                        // explosion happens inside this stage.
                        float pk = 0.0f;
                        int weird = 0;
                        for (int s = 0; s < 16 && prev_r0; ++s) {
                            uint32_t b = memory_.read<uint32_t>(prev_r0 + s * 4);
                            float f;
                            memcpy(&f, &b, 4);
                            float af = f < 0 ? -f : f;
                            if (af > pk) pk = af;
                            if (!(af <= 1.0e6f)) ++weird;  // inf/nan/huge
                        }
                        uint32_t st0 = memory_.read<uint32_t>(cpu_.sp());
                        uint32_t st1 = memory_.read<uint32_t>(cpu_.sp() + 4);
                        float fr3, fst0, fst1;
                        memcpy(&fr3, &cpu_.r[3], 4);
                        memcpy(&fst0, &st0, 4);
                        memcpy(&fst1, &st1, 4);
                        fprintf(stderr,
                                "ios32: fnprobe %llu r0=%x r1=%x r2=%u r3=%g "
                                "sp0=%g sp1=%g prev(pk=%g weird=%d)\n",
                                (unsigned long long)probes, cpu_.r[0], cpu_.r[1],
                                cpu_.r[2], fr3, fst0, fst1, pk, weird);
                        prev_r0 = cpu_.r[0];
                    }
                }
            }
            // A stand-in for whatever was just called. Before the compiled
            // body, because a function this host answers for itself is one it
            // should answer whether or not a translation of it exists -- and
            // the two never overlap in practice, since the phone has no
            // translations at all.
            //
            // Only on the arrival of a call, for the same reason the gate
            // below is: this is "pc equals a function's entry", and a
            // function whose first instruction is also its loop head passes
            // through its own entry every iteration.
            if (__builtin_expect(have_standins_, 0)) {
                if (const uint32_t id = standinFor(pc & ~1u)) {
                    const StandinRan ran = runStandin(id);
                    if (ran == StandinRan::Faulted) {
                        // A guest access of the stand-in's, which the
                        // handler stepped over and noted: landed where a
                        // fault of this loop's own lands.
                        g_fault_armed = 0;
                        _longjmp(g_fault_jmp, 1);
                    }
                    if (ran == StandinRan::Answered) {
                        // The plain return the function would have made. Its
                        // answer is already in r0, the rest of what it leaves
                        // is left, and the pc is the address it returns to --
                        // not lr, which the function may leave pointing
                        // elsewhere (ios32/standins.h).
                        cpu_.pc() = cpu_.pc() & ~1u;
                        last_was_call_ = false;
                        took_backward_ = false;
                        // Charged as a compiled body is, and for the same
                        // reason: what it stands in for is an unknown amount
                        // of work and the budget is a time limit.
                        i += kCompiledStepCharge;
                        continue;
                    }
                }
            }
            // A compiled body for whatever was just called. The fault handler is
            // already armed for this whole run, and lr already holds the return
            // address, so running it here is the same deal ios32_dispatch makes on
            // the main context -- with the difference that this loop, not the C
            // stack, keeps the thread's position between calls.
            Ios32Fn gate_fn = nullptr;
            uint32_t gate_entry = 0;
            // Biased shut for the same reason the last_was_call_ classification
            // below is: an app added on the phone has no translation at all, and
            // written plainly the compiler evaluated the sentinel comparison and
            // a select before it ever looked at gate_open -- four instructions of
            // the straight line, every instruction, to reach a gate that on this
            // host can never open. Told which way it leans, it tests the one flag
            // and jumps over the rest.
            if (__builtin_expect(gate_open, 0) && pc != kReturnSentinel &&
                !Loader::isTrap(pc) && (!kLeafOnly || recompilerLeafSafe(pc))) {
                // Only when the previous instruction was a call. The check below
                // is "pc equals a function's entry", and a call is not the only
                // way to arrive there: a function whose first instruction is also
                // its loop head passes through its own entry every iteration.
                // Entering the compiled body from there runs the whole function a
                // second time on top of its own half-finished interpreted
                // iteration -- a ring buffer's write pointer advanced twice per
                // chunk -- and then `pc = lr` resumes at whatever lr happened to
                // hold. Only a call makes both halves of the contract true: the
                // body starts from its real beginning, and lr is the place to go
                // back to.
                if (last_was_call_) {
                    gate_fn = recompilerLookup(pc);
                } else if (took_backward_ && kLoopEntry) {
                    // A taken backward branch is a loop head; re-enter the body
                    // that hosts it through its entry switch. The table is
                    // authoritative -- exactly the switch cases the emitter
                    // wrote -- so this can never land in a body that does not
                    // know the pc.
                    gate_fn = recompilerLoopEntry(pc);
                    gate_entry = pc;
                }
            }
            {
                if (Ios32Fn fn = gate_fn) {
                    Interpreter* prev = recompilerSetInterpreter(this);
                    recompilerCountEntry();
                    enterCompiled();
                    // Compiled guest code asks nothing of the mode.
                    fpLive(cpu_);
                    // Only the outermost entry fills the tank; a nested entry
                    // reached through the bridge must not refill, or a spin never
                    // runs dry.
                    const uint32_t outer_fuel = cpu_.fuel;
                    if (outer_fuel == 0) {
                        uint64_t left = (max_steps - i) / 8;
                        cpu_.fuel = static_cast<uint32_t>(
                            left < 2000 ? 2000 : left > 16384 ? 16384 : left);
                        ++fuel_fills_;
                    }
                    cpu_.entry_pc = gate_entry;
                    fn(reinterpret_cast<RecompilerCpu*>(&cpu_));
                    cpu_.entry_pc = 0;
                    if (outer_fuel == 0) cpu_.fuel = 0;
                    leaveCompiled();
                    recompilerSetInterpreter(prev);
                    if (cpu_.halted && cpu_.resume_pc) {
                        uint32_t resume = cpu_.resume_pc;
                        cpu_.resume_pc = 0;
                        cpu_.halted = false;
                        if (resume == 0xFFFFFFFFu) {
                            g_fault_armed = 0;
                            stop_ = StopReason::NoCode;
                            stop_pc_ = pc;
                            return stop_;
                        }
                        cpu_.pc() = resume;
                        last_was_call_ = false;
                        took_backward_ = false;
                        i += kCompiledStepCharge;
                        continue;
                    }
                                    if (park_unwind_) {
                        // Not a failure: a wait below these compiled frames asked
                        // to park, and halting was the only way to fold the C
                        // stack out from under it. The pc is already on the trap
                        // and the registers are the wait's own, so this stop is
                        // indistinguishable from having interpreted every step to
                        // the same wait -- which is the point.
                        clearParkUnwind();
                        stop_pc_ = cpu_.pc();
                        stop_import_ = loader_.importIndexForTrap(cpu_.pc());
                        g_fault_armed = 0;
                        stop_ = StopReason::ImportTrap;
                        return stop_;
                    }
                    if (cpu_.halted) {
                        // The compiled body gave up -- an unhandled import, or a
                        // branch somewhere with no code. It has already said why.
                        g_fault_armed = 0;
                        stop_ = StopReason::NoCode;
                        return stop_;
                    }
                    cpu_.pc() = cpu_.r[15] & ~1u;
                    last_was_call_ = false;
                    took_backward_ = false;
                    // Charged well above one so a slice still bounds the wall clock
                    // it can take: a compiled function is an unknown amount of work
                    // and the budget is meant to be a time limit, not a count.
                    i += kCompiledStepCharge;
                    continue;
                }
            }
            if (pc == kReturnSentinel) {
                stop_pc_ = pc;
                g_fault_armed = 0;
                return StopReason::Returned;
            }
            if (Loader::isTrap(pc)) {
                // The handful this loop answers itself, or the stop.
                if (takeTrap(pc)) continue;
                return StopReason::ImportTrap;
            }
            // recordAt over the hoisted copies, and with its four rejections folded
            // into two. A pc below the map wraps `pc - base` to something enormous,
            // so the low bound needs no test of its own; and kNoRecord is UINT32_MAX,
            // which `>= code_count` already rejects.
            in = recordAt(pc);
            // No record, only the sweep's guess, or a record in the other set
            // from the one the arriving branch named: the places the image's
            // map may be wrong about the instruction set. See lowerOnDemand.
            const bool named_other =
                in && want && ((in->flags & IF_THUMB) != 0) != ((want & 3) == kWantThumb);
            if (__builtin_expect(!in || (in->cond & kCondUnverified) || named_other, 0)) {
                const uint8_t mode = want ? (want & 3) : modeWitness(pc & ~1u);
                const bool thumb = mode == kWantThumb;
                if (mode && (!in || ((in->flags & IF_THUMB) != 0) != thumb)) {
                    const OnDemandTrust trust = !want                   ? OnDemandTrust::kWitness
                                                : (want & kWantByValue) ? OnDemandTrust::kValue
                                                                        : OnDemandTrust::kEncoding;
                    if (const Record* lowered = lowerOnDemand(pc & ~1u, thumb, trust)) in = lowered;
                }
            }
            if (!in) {
                stop_pc_ = pc;
                g_fault_armed = 0;
                return StopReason::NoCode;
            }
            in_idx = static_cast<uint32_t>(in - code_);
        } else {
            stop_pc_ = pc;
        }
        if (__builtin_expect((in->cond & kCondUnverified) != 0, 0)) {
            if (kStrictCode) {
                stop_pc_ = pc;
                stop_record_ = in;
                g_fault_armed = 0;
                return StopReason::UnverifiedCode;
            }
            verifyOnDemand(in, pc, cpu_.lr());
        }
        // The Rust loop asked where the pc has arrived, and this is where: on
        // a record, with everything an arrival can do done. It executes the
        // record itself.
        if constexpr (kArrive) {
            arrived_ = in;
            arrived_idx_ = in_idx;
            arrive_charged_ = i;
            return StopReason::Running;
        }

        // Copying the record into a local was tried here and measured 20%
        // slower (58.3 -> 46.8 M instructions/s over the profile's own functions).
        // -fno-strict-aliasing does make the loop re-read `cond` and `flags`
        // from the IR array after each store to CpuState, and reading the
        // sixteen bytes once would settle that -- but the copy needs four
        // registers held across the whole opcode switch, in a function that
        // already spills `probing`, `instrumented` and next_pc, and the spills
        // it forces cost several times the two loads it saves. The record
        // stays where it is, and the fields are read through the pointer.
        ++steps_;

        bool watching = false;
        if constexpr (kInstr) {
            // The dynamic opcode histogram, which is what --bench reports and
            // nothing else ever reads. In the straight line it was a data
            // pointer load and a read-modify-write into 1.6 KB per
            // instruction, for a facility one benchmark iteration can fill.
            if (count_ops_) op_counts_[in->op]++;
            // And which followed which. Only pairs that really ran back to
            // back: prev_op_ is cleared wherever this loop stops or the pc
            // moves somewhere the fall-through did not put it, so a branch,
            // a trap and a callback all end a pair rather than joining two
            // instructions that never touched.
            if (__builtin_expect(!pair_counts_.empty(), 0)) {
                // Address-adjacent, not merely consecutive in time: a pair
                // can only become one record if the second instruction is the
                // one after the first in the binary, and `arrived_here` is
                // exactly "the pc came from somewhere else".
                if (prev_op_ != 0xFFFF && !arrived_here)
                    ++pair_counts_[size_t(prev_op_) * OP_COUNT + in->op];
                prev_op_ = in->op;
            }

            // The per-record profile. The index is free -- recordAt already
            // resolved it -- and the count is what a real run's shares are
            // computed from offline.
            // The bound is belt and braces on a diagnostic: the array is
            // sized for this image and the index comes from recordAt, so they
            // agree -- but they did not once, across a session boundary, and
            // what that cost was the host.
            //
            // And compared at its full width. `in` and `code_` can belong to
            // different images for a moment -- recordAt switches code_ when the
            // pc crosses into a library -- and then the difference is negative.
            // Cut to 32 bits it passed this test as a small index and was used
            // as the 64-bit one: a guest's crash-handler thread, armed by the
            // self-profile, wrote below the array and the launcher died in
            // runLoop<true> with "fault ... outside the guest".
            if (pc_profile_mine_ && static_cast<size_t>(in - code_) < pc_profile_for) {
                pc_profile_into_[in - code_] += pc_profile_stands_for_;
                if (pc_profile_path && --pc_profile_left <= 0) {
                    pc_profile_left = pcProfileEvery();
                    pcProfileDump(code_count_);
                }
            }

            // Watch: print the instruction and whatever registers it changed.
            // The point is to see a callee-saved register lose its value,
            // which no amount of staring at the source will show.
            // Published for every instruction the slice runs: a write may
            // happen in a bridge call this instruction makes, and attributing
            // it to the call site is the right answer.
            if (detail::g_mwatch_hi) {
                setWatchPc(pc);
                recompilerNoteWatchInterpreter(this);
            }

            src_pc = prev_pc;
            prev_pc = pc;

            watching = g_watch_budget && pc >= g_watch_lo && pc < g_watch_hi;
            if (watching) {
                memcpy(before, cpu_.r, sizeof before);
                memcpy(before_d, cpu_.d, sizeof before_d);
            }
            if (trace_) {
                printf("  %08x  %-10s rd=%-3d rn=%-3d rm=%-3d imm=%#-10x f=%02x\n", pc,
                       irOpName(in->op), in->rd, in->rn, in->rm, in->imm, in->flags);
            }
        }

        // Reading r15 as an operand yields the address of the current
        // instruction plus 8 in ARM and plus 4 in Thumb -- unaligned; the
        // Align(PC,4) rule applies only to literal loads and ADR, both of
        // which the lowering already folded into absolute addresses.
        //
        // Without the Thumb bit, which the pc carries whenever a Thumb
        // function was *entered through a pointer* rather than by a direct
        // branch: a bind, a vtable slot, a block's invoke. A function pointer
        // to Thumb code has the bit set, the branch stores it, and every
        // instruction of that function then runs at an odd pc -- which no
        // lookup minds, because they all mask it, and which `pc + 4` does not
        // mask at all. The whole of ARM's rule is that the value read from r15
        // is the instruction's own address, and an instruction's address is
        // even. The line that makes it so is the step's: pc_operand on the
        // Rust side.
        //
        // A Swift guest is where that showed: libswiftCore's
        // swift_getInitializedObjCClass is three instructions, `movw/movt r1`
        // then `add r1, pc` then `ldr r1, [r1]`, and it is tail-called through
        // a lazy pointer. The add landed one past the even address, the load
        // came back one byte along -- the selector's three low bytes moved up
        // and the next word's low byte under them -- and the tail call into
        // objc_msgSend arrived with a selector that is not the address of any
        // name. The guest stopped before its delegate ran.
        uint32_t next_pc = pc + in->size;
        // A compare whose flags the very next instruction is a conditional
        // branch on. Counted rather than guessed at: over --bench-mix that
        // pair is 10.04% of every adjacent pair the guest runs, three and a
        // half times its share of the instructions the binaries *contain* --
        // it is the back edge of a loop, so it runs every iteration where a
        // static count sees it once.
        //
        // Fusing it costs the branch one trip through the head of this loop,
        // one condition test in the step's prologue and one dispatch. The
        // compare itself still goes through the step: its arithmetic is shared
        // with SUB, RSB, RSC and CMN and has the shifter behind it, and a
        // second copy of that here is the kind of divergence that is found
        // years later. The branch is `*next_pc = imm + slide`, which is not a
        // copy of anything.
        //
        // NZCV are written exactly as the compare would write them, so code
        // after the branch that reads them -- ARM's predication makes that
        // ordinary -- sees what it always saw. What is saved is dispatch, not
        // work.
        //
        // One pair, and one is the number. movw/movt into the same register
        // is the next candidate by the dynamic count -- 2.49% of adjacent
        // pairs, both halves inlineable, no flags, no memory, no branch --
        // and it was written, measured three ways, and taken back out:
        //
        //   this, alone                     3,770 ms vs 3,908   3.5%
        //   plus movw/movt as its own `if`  3,820 ms vs 3,894   1.9%
        //   plus movw/movt behind a table   3,702 ms vs 3,764   1.6%
        //
        // interleaved, three rounds each. The second pair earns about 1.2%
        // where it fires and costs more than that standing in front of every
        // instruction that is not it -- a compare, or an indexed load if the
        // test is made flat in the number of pairs. This loop is at a cliff
        // where anything added to its straight line costs about what a fusion
        // earns; the comment on the recompiler gate above says the same thing
        // from the other side, at 4% for six comparisons.
        //
        // So the bar for a second pair is not "is it common" but "is it
        // common enough to repay a test on every instruction that is not
        // it". At 9.6% of the instructions the mix runs, this one is. The
        // next one on the list would have to be about as large, and nothing
        // measured is: LDR->CMP is 6.76% of pairs but its CMP is this pair's
        // CMP, so the two cannot both have it.
        const bool fuse_branch =
            kFuseCmpBranch &&
            in->op == OP_CMP && (in->cond & kCondMask) >= COND_AL &&
            ((linear_[in_idx >> 3] >> (in_idx & 7)) & 1) &&
            in[1].op == OP_B && (in[1].cond & kCondMask) < COND_AL;
        // The record itself: the Rust side's, a step.
        if (!stepGuest(*in, pc, &next_pc)) {
            stop_pc_ = pc;
            stop_record_ = in;
            g_fault_armed = 0;
            return stop_;
        }
        if (__builtin_expect(fuse_branch, 0)) {
            const Record& b = in[1];
            const uint32_t bpc = pc + in->size;
            if constexpr (kInstr) {
                // The branch ran, so every instrument has to say it ran.
                if (count_ops_) op_counts_[b.op]++;
                if (!pair_counts_.empty()) {
                    ++pair_counts_[size_t(in->op) * OP_COUNT + b.op];
                    prev_op_ = b.op;
                }
            }
            ++fused_pairs_;
            ++i;  // two instructions, so two against the slice
            ++steps_;
            next_pc = condHolds(b.cond) ? ((b.imm + slide_) & ~1u)
                                        : (bpc + b.size);
            if (__builtin_expect(gate_open, 0)) {
                last_was_call_ = false;
                took_backward_ = (next_pc & ~1u) < bpc && next_pc != bpc + b.size;
            }
            if (next_pc == bpc + b.size &&
                ((linear_[(in_idx + 1) >> 3] >> ((in_idx + 1) & 7)) & 1)) {
                in += 2;
                in_idx += 2;
            } else {
                want_mode_ = (b.flags & IF_THUMB) ? kWantThumb : kWantArm;
                in = nullptr;
            }
            pc = next_pc;
            cpu_.pc() = next_pc;
            continue;
        }
        // For the compiled-entry gate above -- and for nothing else, which is
        // why it is skipped when that gate is shut: whether this instruction
        // was a call that was actually taken. A conditional call whose
        // condition failed fell through, and `bl` to the very next instruction
        // is the get-pc idiom rather than a call -- in both cases the next pc
        // is pc + size, which is the test.
        // Biased shut on purpose, which is worth 4% of interpreter throughput:
        // it keeps six comparisons out of the straight line for a host with no
        // translation linked in. A host that has one spends its time inside
        // compiled bodies rather than in this loop, so it is the side that can
        // afford the out-of-line jump.
        if (__builtin_expect(gate_open, 0)) {
            last_was_call_ = (in->op == OP_BL || in->op == OP_BLX_IMM ||
                              in->op == OP_BLX_REG) &&
                             next_pc != pc + in->size;
            // A taken backward branch that is not a call: a loop head, and the
            // one moment mid-function re-entry into compiled code is sound.
            took_backward_ = !last_was_call_ && (next_pc & ~1u) < pc &&
                             next_pc != pc + in->size;
        }
        // `kInstr &&` rather than an `if constexpr` around it: watching is only
        // ever set inside the block above, so in the cold instantiation this is
        // a constant false and the report below is not compiled at all.
        if (__builtin_expect(kInstr && watching, 0)) {
            char delta[192];
            int n = 0;
            for (int r = 0; r < 15 && n < 150; ++r) {
                if (cpu_.r[r] != before[r]) {
                    n += snprintf(delta + n, sizeof delta - n, " r%d=%x", r,
                                  cpu_.r[r]);
                }
            }
            // Floating point too: a function whose whole job is arithmetic
            // says nothing through the core registers, and the values are what
            // the bug is about. Printed as both float lanes, which is how the
            // guest is using them.
            for (int r = 0; r < 32 && n < 150; ++r) {
                if (cpu_.d[r] == before_d[r]) continue;
                float lo, hi;
                uint32_t lb = static_cast<uint32_t>(cpu_.d[r]);
                uint32_t hb = static_cast<uint32_t>(cpu_.d[r] >> 32);
                memcpy(&lo, &lb, 4);
                memcpy(&hi, &hb, 4);
                n += snprintf(delta + n, sizeof delta - n, " d%d={%g,%g}", r, lo, hi);
            }
            delta[n] = 0;
            if (arrived_here) {
                fprintf(stderr, "ios32: w %08x %-12s ->%08x%s <-%08x lr=%08x\n",
                        pc, irOpName(in->op), next_pc, delta, src_pc,
                        cpu_.lr());
            } else {
                fprintf(stderr, "ios32: w %08x %-12s ->%08x%s\n", pc,
                        irOpName(in->op), next_pc, delta);
            }
            --g_watch_budget;
        }

        // The next fetch, when the pc simply moved on: the record after this
        // one is the instruction after it, so neither the pc map nor the code
        // array is indexed again and the two dependent loads the fetch used to
        // wait on become a pointer increment. Image::linearNext says which
        // records that holds for -- 99.88% of a guest's, the exceptions
        // being the holes where __text carries data or a pad.
        //
        // The equality is the same test the branch classification above makes,
        // and it has to be here rather than a property of the opcode: a `bl`
        // to the following instruction is the get-pc idiom, a conditional
        // branch that failed its condition falls through, and both are ordinary
        // straight line. What matters is only where the pc ended up.
        if (next_pc == pc + in->size &&
            ((linear_[in_idx >> 3] >> (in_idx & 7)) & 1)) {
            ++in;
            ++in_idx;
        } else {
            // Off the straight line, so the next fetch is the cold one, and
            // it may need to know which instruction set the processor is now
            // in. An interworking instruction has said; anything else stayed
            // where it was.
            if (!want_mode_) want_mode_ = (in->flags & IF_THUMB) ? kWantThumb : kWantArm;
            in = nullptr;
        }
        pc = next_pc;
        cpu_.pc() = next_pc;
    }
    stop_pc_ = cpu_.pc();
    g_fault_armed = 0;
    return StopReason::StepLimit;
}

namespace {
std::atomic<GuardFaultHook> g_guard_fault_hook{nullptr};
}  // namespace

void setGuardFaultHook(GuardFaultHook hook) {
    g_guard_fault_hook.store(hook, std::memory_order_release);
}

// Only a fault taken by an instruction this loop was executing can be taken up
// again, and the landing pad has to tell that from the other ways of arriving
// on it without the loop having kept anything for the purpose. It does not
// need to: the loop names the instruction it is on in stop_pc_ and
// materialises r15 for it -- the instruction's address plus eight, or four in
// Thumb -- before it executes it, so the two agreeing is the instruction
// having been under way. A fault inside an import answered in the loop has
// r15 on the trap; one inside a compiled body has left by the time it is
// noticed and is ruled out by name.
//
// The registers are as the fault left them, which for a load or a store of
// one register is as they were before it: the access comes before the
// destination or the base is written. An instruction that moves several
// registers and faults part way has moved the ones before the fault, and is
// taken up again from there.
bool Interpreter::answerGuardFault() {
    const GuardFaultHook hook = g_guard_fault_hook.load(std::memory_order_acquire);
    if (!hook || inCompiled()) return false;
    const uint32_t pc = stop_pc_ & ~1u;
    const Record* in = recordAt(pc);
    if (!in) return false;
    const bool thumb = (in->flags & IF_THUMB) != 0;
    const uint32_t r15 = cpu_.r[kRegPC];
    if (r15 != pc + (thumb ? 4u : 8u)) return false;
    GuardFault fault;
    fault.addr = fault_addr_;
    fault.pc = pc;
    fault.thumb = thumb;
    fault.write = in->op == OP_STR || in->op == OP_STRB || in->op == OP_STRH ||
                  in->op == OP_STRD || in->op == OP_STM || in->op == OP_STREX ||
                  in->op == OP_STREXB || in->op == OP_STREXH || in->op == OP_STREXD ||
                  in->op == OP_VSTR || in->op == OP_VSTM;
    // The pc as a stopped thread's is read: on the instruction, where the
    // loop had it eight or four past for the instruction's own use.
    cpu_.pc() = pc;
    if (!hook(*this, &fault)) {
        cpu_.pc() = r15;
        return false;
    }
    // Where the handler said, in the set it said: a thread whose pc was
    // moved goes on in whatever is there, which need not be what faulted.
    cpu_.pc() = fault.pc & ~1u;
    want_mode_ = fault.thumb ? kWantThumb : kWantArm;
    stop_pc_ = cpu_.pc();
    // Not a call arrival and not a loop head, whatever the instruction before
    // the fault was; see the same two lines after fastImport.
    last_was_call_ = false;
    took_backward_ = false;
    return true;
}

StopReason Interpreter::runGuarded(StopReason (*body)(void*), void* ctx) {
    jmp_buf outer;
    memcpy(&outer, &g_fault_jmp, sizeof outer);
    const sig_atomic_t outer_armed = g_fault_armed;
    StopReason r;
    if (_setjmp(g_fault_jmp) != 0) {
        fault_addr_ = g_fault_addr;
        r = StopReason::MemoryFault;
    } else {
        g_fault_armed = 1;
        r = body(ctx);
    }
    g_fault_armed = 0;
    memcpy(&g_fault_jmp, &outer, sizeof outer);
    g_fault_armed = outer_armed;
    return r;
}

// One record of a guest, for whoever has one to run outside a loop: the Rust
// side's, with the host's three answered here.
bool Interpreter::stepRecord(const Record& in, uint32_t pc, uint32_t* next_pc) {
    stop_ = StopReason::Running;
    if (stepGuest(in, pc, next_pc)) return true;
    stop_pc_ = pc;
    stop_record_ = &in;
    return false;
}

uint32_t Interpreter::stepOne(uint32_t pc) {
    // Cleared so lastStop() reports this instruction rather than whatever the
    // last slice ended on: an instruction that legitimately leaves the pc
    // where it was must not read as a stop.
    stop_ = StopReason::Running;
    const Record* in = recordAt(pc);
    if (!in) {
        stop_ = StopReason::NoCode;
        stop_pc_ = pc;
        return pc;
    }
    // A record only the sweep vouched for, as the loop takes one wherever it
    // comes to it: the stop under IOS32_STRICTCODE, and otherwise verified and
    // named before it runs. Stepped without this, a record ran with its mark
    // on and no line said so, and the strict run that is asked for to find
    // such a record went straight through it.
    if (__builtin_expect((in->cond & kCondUnverified) != 0, 0)) {
        if (kStrictCode) {
            stop_ = StopReason::UnverifiedCode;
            stop_pc_ = pc;
            stop_record_ = in;
            return pc;
        }
        verifyOnDemand(in, pc, cpu_.lr());
    }
    ++steps_;
    uint32_t next_pc = pc + in->size;
    // The Rust side's step, as the loop of the facilities runs a record; a
    // fault in it lands on the pad the compiled body's caller armed.
    const bool ran = stepGuest(*in, pc, &next_pc);
    // Inside a compiled body, which keeps no such thing; left set, it would
    // be read by the run loop's next arrival as that arrival's.
    want_mode_ = 0;
    if (!ran) {
        stop_pc_ = pc;
        stop_record_ = in;
        return pc;  // the caller sees no progress and can report the stop
    }
    cpu_.pc() = next_pc;
    return next_pc;
}

// The stand-in `id` for the function the pc is at the entry of, with its
// arguments in r0-r3: the inflating one here, for the guest's heap, which is
// the bridge's; every other in Rust (ios32_standin_run), as the Rust loop runs
// it where it arrives at one itself (rust/crates/ios32-interpreter/src/standin.rs).
// What comes here is the rest: an arrival in a slice with a probe or a gate,
// one the Rust loop left because the stand-in is this side's or declined, and
// a call into the guest the host makes (call). A write the memory watch covers
// is reported as the loop reports one.
Interpreter::StandinRan Interpreter::runStandin(uint32_t id) {
    if (id == static_cast<uint32_t>(StandinId::StbiZlibDecodeMallocGuesssize)) {
        // No session heap means no bridge, and nothing to hand a buffer back
        // out of: the guest's own function runs, as before any of this.
        GuestHeap* heap = static_cast<GuestHeap*>(ios32_standins_heap());
        if (!heap) return StandinRan::Declined;
        stbiZlibDecodeStandin(cpu_, memory_, *heap);
        // Where it returns to, as an answer of the Rust's leaves it.
        cpu_.pc() = cpu_.lr();
        return StandinRan::Answered;
    }
    switch (ios32_standin_run(id, reinterpret_cast<Ios32Cpu*>(&cpu_), memory_.base(), mwatch_lo_,
                              mwatch_hi_, &Interpreter::rustStored)) {
        case IOS32_STANDIN_ANSWERED: return StandinRan::Answered;
        case IOS32_STANDIN_FAULT: return StandinRan::Faulted;
        default: return StandinRan::Declined;
    }
}

StopReason Interpreter::runUntil(uint32_t pc, uint32_t until, uint64_t max_steps) {
    cpu_.pc() = pc;
    for (uint64_t i = 0; i < max_steps; ++i) {
        if (cpu_.pc() == until) return StopReason::Returned;
        // One step at a time so the `until` check happens between every
        // instruction; run() itself has no notion of a stopping address.
        StopReason r = run(1);
        if (r != StopReason::StepLimit) return r;
    }
    return StopReason::StepLimit;
}

StopReason Interpreter::call(uint32_t addr, const std::vector<uint32_t>& args,
                             uint64_t max_steps) {
    // A call that returns promptly pushes this out of reach again, so only a
    // call that does not return is ever counted. Once the counting is on it
    // stays on and the deadline becomes the reporting interval -- a stall does
    // not have to be one call to be worth naming, and an interpreter made
    // after the arming would otherwise never look at all. See kSelfProfileArm.
    self_profile_next_ =
        steps_ + (self_profiling ? kSelfProfileEvery : kSelfProfileArm);
    // A call begun afresh goes on from no slice. See run().
    slice_flags_kept_ = 0;
    for (size_t i = 0; i < args.size() && i < 4; ++i) cpu_.r[i] = args[i];
    cpu_.lr() = kReturnSentinel;
    cpu_.pc() = addr & ~1u;

    // A stand-in for it, if this host has one. Here as well as in the loop
    // because a guest function is entered two ways -- called by the guest,
    // which the loop sees, and called by the host through a trampoline or a
    // bench, which only ever comes through here. A substitution that fired on
    // one and not the other would be a function that behaved differently
    // depending on who called it, which is the hardest kind of difference to
    // find.
    if (have_standins_) {
        if (const uint32_t id = standinFor(addr & ~1u)) {
            StandinRan ran;
            {
                // The guest's function, answered under the guest's mode as
                // the loop answers it where it arrives at one: the stand-in
                // puts it in if it is the Rust's.
                FpGuestScope fp(*this);
                ran = runStandin(id);
            }
            if (ran == StandinRan::Answered) {
                cpu_.pc() = kReturnSentinel;
                stop_ = StopReason::Returned;
                return stop_;
            }
            // No run is under way, so no pad is armed to land a fault on:
            // it is the call's stop, as a run's fault is.
            if (ran == StandinRan::Faulted) {
                fault_addr_ = g_fault_addr;
                stop_pc_ = addr & ~1u;
                stop_ = StopReason::MemoryFault;
                return stop_;
            }
        }
    }

    // Prefer the recompiled body. It shares this CpuState, so anything it
    // cannot translate comes straight back here for that one instruction.
    Ios32Fn fn = use_recompiler_ ? recompilerLookup(addr & ~1u) : nullptr;
    if (fn) {
        Interpreter* prev = recompilerSetInterpreter(this);
        recompilerCountEntry();
        // Compiled guest code, under the guest's mode; the host's back when
        // the call returns, whichever way.
        FpGuestScope fp(*this);
        // Compiled code touches guest memory with no bounds check at all --
        // that is the point of the 4 GiB window. A guest null dereference in
        // there is therefore a real SIGBUS, and without the handler armed it
        // takes the process with it instead of being reported. There is no
        // resuming compiled code after a fault, but there is a difference
        // between a diagnosable stop and a dead process.
        jmp_buf outer;
        memcpy(&outer, &g_fault_jmp, sizeof outer);
        const sig_atomic_t outer_armed = g_fault_armed;
        StopReason faulted = StopReason::Running;
        if (_setjmp(g_fault_jmp) != 0) {
            fault_addr_ = g_fault_addr;
            faulted = StopReason::MemoryFault;
        } else {
            g_fault_armed = 1;
            fp.live();
            fn(reinterpret_cast<RecompilerCpu*>(&cpu_));
        }
        g_fault_armed = 0;
        memcpy(&g_fault_jmp, &outer, sizeof outer);
        g_fault_armed = outer_armed;
        recompilerSetInterpreter(prev);
        if (faulted != StopReason::Running) {
            stop_ = faulted;
            stop_pc_ = addr & ~1u;
            return faulted;
        }
        if (cpu_.halted && cpu_.resume_pc) {
            // The compiled root met something it could not run -- a stub, a
            // call into untranslated code, an exhausted fuel tank -- and
            // unwound with the destination in resume_pc. Interpretation
            // continues there; the next call with a compiled body re-enters
            // compiled code through the gate.
            uint32_t resume = cpu_.resume_pc;
            cpu_.resume_pc = 0;
            cpu_.halted = false;
            if (resume == 0xFFFFFFFFu) {
                stop_ = StopReason::NoCode;
                stop_pc_ = cpu_.pc();
                return stop_;
            }
            cpu_.pc() = resume;
            return run(max_steps);
        }
        if (cpu_.halted) {
            cpu_.halted = false;
            return stop_ == StopReason::Running ? StopReason::ImportTrap : stop_;
        }
        return StopReason::Returned;
    }
    return run(max_steps);
}

// A pointer's own bit 0 says which instruction set it is entered in, and the
// image's map is only a second opinion -- for a function reached only through
// a pointer it is the sweep's guess. A guest can hand qsort an ARM
// comparator in a Thumb-heavy image; entered by address it ran as Thumb and
// faulted in its first frame.
StopReason Interpreter::callPointer(uint32_t ptr, const std::vector<uint32_t>& args,
                                    uint64_t max_steps) {
    want_mode_ = modeOfTarget(ptr);
    return call(ptr, args, max_steps);
}

void Interpreter::enterByPointer(uint32_t target) {
    cpu_.pc() = target & ~1u;
    want_mode_ = modeOfTarget(target);
}

void Interpreter::enterWhereAFrameSaid(uint32_t target) {
    cpu_.pc() = target & ~1u;
    want_mode_ = (target & 1) ? kWantThumb : 0;
}

const char* Interpreter::mapSays(uint32_t pc) const {
    const Record* at = recordAt(pc & ~1u);
    if (!at) return "nothing";
    const bool guess = (at->cond & kCondUnverified) != 0;
    if (at->flags & IF_THUMB) return guess ? "Thumb, a guess" : "Thumb";
    return guess ? "ARM, a guess" : "ARM";
}
