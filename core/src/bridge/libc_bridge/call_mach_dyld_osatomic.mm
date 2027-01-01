// Part of core/src/bridge/libc_bridge.mm: LibcBridge::call: the Mach VM calls and ports, dyld's questions, OSAtomic and the block runtime.
    // Protection over that arena is bookkeeping, exactly as it is for
    // mprotect: every page of it is readable and writable from the moment it
    // is reserved. See GuestMappings for why that is the permissive direction
    // -- a real host fault raised inside bridge code, where the guest fault
    // handler is disarmed, takes the process down with nothing to attribute it
    // to.
    //
    // Kept in the one respect mprotect's is: no access, or some. See
    // GuestMappings.
    //
    // And refused where mprotect's is: write access to an image's text, whose
    // maximum protection never had it, is KERN_PROTECTION_FAILURE. With
    // VM_PROT_COPY the kernel gave the caller a private copy of the pages
    // instead and said yes, so that request keeps the answer it had.
    if (sym == "_vm_protect") {
        a.next();  // the task
        const uint32_t addr = a.next(), size = a.next();
        a.next();  // whether it is the maximum being set, which nothing keeps
        const uint32_t prot = a.next();
        constexpr uint32_t kVmProtWrite = 2, kVmProtCopy = 0x10;
        constexpr uint32_t kKernProtectionFailure = 2;
        if ((prot & kVmProtWrite) && !(prot & kVmProtCopy) &&
            refusesWrite(memory, addr, size)) {
            ret32(cpu, kKernProtectionFailure);
            return true;
        }
        mappings_.protect(addr, size, prot == 0);
        ret32(cpu, kKernSuccess);
        return true;
    }
    if (sym == "_vm_inherit" || sym == "_vm_msync" ||
        sym == "_vm_behavior_set") {
        ret32(cpu, kKernSuccess);
        return true;
    }
    // Reading memory without faulting on it, which is the whole point of this
    // call and the reason it is worth answering properly: a crash reporter
    // walking a stack uses it to ask "can these bytes be read" about addresses
    // it has no other way to check. Both ends are bounded, and a range the
    // guest window does not cover is answered as KERN_INVALID_ADDRESS -- the
    // answer the caller asked for -- rather than treated as a failure of the
    // shim.
    if (sym == "_vm_read_overwrite") {
        a.next();
        uint32_t from = a.next(), size = a.next(), to = a.next(), got = a.next();
        auto readable = [&](uint32_t g, uint32_t n) {
            return n == 0 ||
                   (static_cast<uint64_t>(g) + n <= GuestMemory::kAddressSpace &&
                    memory.regionEnd(g) >= static_cast<uint64_t>(g) + n);
        };
        if (!readable(from, size) || !readable(to, size)) {
            ret32(cpu, kKernInvalidAddress);
            return true;
        }
        // memmove, not memcpy: nothing says the two ranges are disjoint, and
        // the real one copies through the kernel, which is a copy either way.
        if (size) memmove(memory.host(to), memory.host(from), size);
        if (got && range(got, 4)) memory.write<uint32_t>(got, size);
        ret32(cpu, kKernSuccess);
        return true;
    }
    // Remapping one range of an address space onto another.
    //
    // Shared, where the caller asked for that (copy FALSE): the second range
    // becomes a view of the first's pages, so a write through either is seen
    // through both. A ring buffer is built that way -- twice its length
    // allocated, the upper half given back and the lower half mapped there --
    // so that a write running off its end lands at its start. Refused, as it
    // once was here, a recorder's audio ring was never made, its recording
    // never finished, and a guest's button to watch the last play back waited
    // for a video that was never coming. Only on whole host pages, which is the
    // granularity two ranges can share in; vm_allocate places a span of whole
    // host pages on one so the halves line up. A private copy where the pages
    // cannot be shared is refused rather than answered: see
    // [[ios32-mmap-succeeded-wrongly]], a shared mapping answered as a private
    // one is worse than no answer.
    //
    // A copy (copy TRUE) is what it says, and is made.
    //
    // And a range inside an image's own __TEXT, which nothing writes, so a
    // copy shows everything a second view of the same pages would. That is
    // what Mono's AOT runtime remaps. It takes two pages, gives back the upper
    // one and has its image's trampoline page put there, so that each
    // trampoline finds its data a page below itself; refused, the runtime says
    // "Cannot allocate more trampoline pages" and aborts before its first
    // screen. The copy is code the guest goes on to run, and is lowered where
    // it is entered; see noteCodeCopiedOutOfAnImage.
    if (sym == "_vm_remap") {
        a.next();  // the target task, which is only ever this one
        const uint32_t out = a.next();
        const uint32_t size = a.next();
        const uint32_t mask = a.next();
        const uint32_t flags = a.next();
        a.next();  // the source task, the same
        const uint32_t from = a.next();
        const uint32_t copy = a.next() & 0xFF;
        const uint32_t cur = a.next(), max = a.next();
        auto inText = [&](uint32_t lo, uint32_t n) {
            for (const auto& [img, slide] : interpreter.loaderRef().images()) {
                const ImageSegment* seg = img->segments();
                for (uint32_t k = 0; k < img->segmentCount(); ++k) {
                    if (!seg[k].vmsize || img->str(seg[k].name_off) != "__TEXT") continue;
                    const uint64_t s = uint64_t(seg[k].vmaddr) + slide;
                    if (lo >= s && uint64_t(lo) + n <= s + seg[k].vmsize) return true;
                }
            }
            return false;
        };
        if (!out || !range(out, 4) || !size || mask || (size & (GuestMappings::kPageSize - 1)) ||
            (from & (GuestMappings::kPageSize - 1))) {
            ret32(cpu, kKernInvalidArgument);
            return true;
        }
        const uint32_t at = (flags & kVmFlagsAnywhere) ? 0 : memory.read<uint32_t>(out);
        if (at & (GuestMappings::kPageSize - 1)) {
            ret32(cpu, kKernInvalidArgument);
            return true;
        }
        const bool text = inText(from, size);
        const bool sharing = !text && !copy;
        if (!text && !mappings_.owns(from)) {
            ret32(cpu, kKernInvalidArgument);
            return true;
        }
        // Somewhere to put it: where the caller said, or a place of the
        // arena's own choosing -- on a host page when the pages are to be
        // shared, the same widening vm_allocate does for an alignment.
        const uint32_t host_page = static_cast<uint32_t>(memory.hostPageSize());
        uint32_t got = 0;
        if (at || !sharing) {
            got = mappings_.map(at, size, /*zeroed=*/!sharing);
            if (got && at && got != at) {
                mappings_.unmap(got, size);
                got = 0;
            }
        } else if (const uint32_t wide = mappings_.map(0, size + host_page, false)) {
            got = (wide + host_page - 1) & ~(host_page - 1);
            if (got > wide) mappings_.unmap(wide, got - wide);
            if (static_cast<uint64_t>(wide) + size + host_page > static_cast<uint64_t>(got) + size)
                mappings_.unmap(got + size, wide + size + host_page - (got + size));
        }
        if (!got) {
            ret32(cpu, kKernNoSpace);
            return true;
        }
        if (sharing) {
            if (!mappings_.share(got, from, size)) {
                mappings_.unmap(got, size);
                static std::atomic<int> refused{0};
                if (refused.fetch_add(1) < 3) {
                    NSLog(@"ios32: vm_remap of %#x bytes at %#x to %#x is not on whole host "
                          @"pages of %#x, so the two cannot share; refused",
                          size, from, got, host_page);
                }
                ret32(cpu, kKernInvalidArgument);
                return true;
            }
            constexpr uint32_t kVmProtReadWrite = 0x1 | 0x2;
            if (cur && range(cur, 4)) memory.write<uint32_t>(cur, kVmProtReadWrite);
            if (max && range(max, 4)) memory.write<uint32_t>(max, kVmProtReadWrite);
            memory.write<uint32_t>(out, got);
            static std::atomic<int> said{0};
            if (said.fetch_add(1) < 3) {
                NSLog(@"ios32: vm_remap: %#x bytes at %#x are now the pages at %#x as well",
                      size, got, from);
            }
            ret32(cpu, kKernSuccess);
            return true;
        }
        memcpy(memory.host(got), memory.host(from), size);
        if (text) noteCodeCopiedOutOfAnImage(got, size);
        // What __TEXT is mapped as, which is what the caller is told it got;
        // a copy of anything else is the caller's to write.
        constexpr uint32_t kVmProtReadExecute = 0x1 | 0x4, kVmProtReadWrite = 0x1 | 0x2;
        const uint32_t prot = text ? kVmProtReadExecute : kVmProtReadWrite;
        if (cur && range(cur, 4)) memory.write<uint32_t>(cur, prot);
        if (max && range(max, 4)) memory.write<uint32_t>(max, prot);
        memory.write<uint32_t>(out, got);
        static std::atomic<int> said{0};
        if (text && said.fetch_add(1) < 3) {
            NSLog(@"ios32: vm_remap of %#x bytes of an image's text at %#x copied to %#x",
                  size, from, got);
        }
        ret32(cpu, kKernSuccess);
        return true;
    }
    // The kernel's own name for a kern_return_t. The string outlives the call
    // on a device, so it has to here too; the table is the session's, like
    // every other string this file hands out.
    if (sym == "_mach_error_string") {
        const uint32_t code = a.next();
        char text[64];
        snprintf(text, sizeof text, "(os/kern) error %u", code);
        auto it = mach_error_names_.find(code);
        if (it != mach_error_names_.end()) { ret32(cpu, it->second); return true; }
        const size_t n = strlen(text);
        const uint32_t at = heap_.alloc(static_cast<uint32_t>(n) + 1);
        // Remembered only when there was something to remember, the way
        // u_errorName's table is: a heap with no room this once is asked
        // again rather than answering null for the rest of the session.
        if (at) {
            memory.writeBytes(at, text, n);
            memory.write<uint8_t>(at + static_cast<uint32_t>(n), 0);
            mach_error_names_.emplace(code, at);
        }
        ret32(cpu, at);
        return true;
    }
    // A port that names a range of memory, so that somebody else can map it.
    // There is no somebody else and there are no memory objects: the guest
    // window is one flat mapping this process owns, and a name for part of it
    // would have nothing on the other end. Refused, which is what the kernel
    // says for a range it will not name.
    if (sym == "_mach_make_memory_entry" || sym == "_mach_make_memory_entry_64") {
        ret32(cpu, kKernInvalidArgument);
        return true;
    }

    // ---- port names
    //
    // A port name is a number the guest is given and hands back, and nothing
    // on this side stands behind one: there is no ipc space, no message queue
    // and nobody to receive. What these have to get right is therefore only
    // that a name issued here is never mistaken for one of the fixed three
    // above or for a semaphore's -- see semaphoreCreate, which counts up from
    // one -- because those are acted on and these are not.
    if (sym == "_mach_port_allocate" || sym == "_mach_port_allocate_name") {
        a.next();  // the space, which is only ever this task's
        a.next();  // the right being asked for
        uint32_t out = a.next();
        // Static, and atomic because malloc is not the only shim answered off
        // the bridge lock and a second session must not reissue the first
        // one's names to a guest that is still holding them. A name means
        // nothing to anything but the guest that was given it, so counting on
        // from where the last session stopped is as good a name as any.
        static std::atomic<uint32_t> next_port{0x1000};
        if (!out || !range(out, 4)) return bail(sym.c_str());
        memory.write<uint32_t>(out, next_port.fetch_add(1, std::memory_order_relaxed));
        ret32(cpu, kKernSuccess);
        return true;
    }
    if (sym == "_mach_port_insert_right" || sym == "_mach_port_mod_refs" ||
        sym == "_mach_port_move_member" || sym == "_mach_port_set_attributes" ||
        sym == "_mach_port_get_attributes") {
        ret32(cpu, kKernSuccess);
        return true;
    }
    // Asking to be told when a port dies or loses its last sender. Nothing
    // here will ever post one, and the previous registration is written back
    // as none because there was none: this is the first and only.
    if (sym == "_mach_port_request_notification") {
        for (int i = 0; i < 6; ++i) a.next();
        uint32_t previous = a.next();
        if (previous && range(previous, 4)) memory.write<uint32_t>(previous, 0);
        ret32(cpu, kKernSuccess);
        return true;
    }

    // ---- the exception ports a crash reporter installs
    //
    // Nearly every caller of these is one: it reads the task's or the thread's
    // exception ports, puts a port of its own in their place, and keeps what
    // was there so that its handler can forward. None of that happens here.
    // A fault the guest did not arrange is caught by the interpreter and ends
    // the run with a name, and is never turned into a Mach message.
    //
    // So the choice is between telling the reporter its install failed and
    // telling it the handler is armed. Armed wins, on the same reasoning
    // sigaction is answered with below: a handler that is never called is
    // exactly what a device gives an app that never crashes, and is therefore
    // a state the library is written to be in. A kernel that refuses to hand
    // over the task's exception ports is not, and what a library does next is
    // its own business -- decided on the launch path, where a reporter starts.
    //
    // What must not be invented is the *previous* handlers. A reporter that
    // saves them forwards to them, and forwarding means exception_raise on a
    // port that names nothing. The count is written back as zero, which is
    // true and is the one answer that stops the chain rather than sending it
    // somewhere: there was no handler installed before, because nothing here
    // installs one.
    //
    // One kind of caller is not a reporter, and for it the port is the point:
    // a runtime that closes a page and binds on the fault. That is the one
    // case in which there is something to send -- a fault in a page the guest
    // itself closed -- and so the EXC_BAD_ACCESS port is kept, per thread and
    // for the task, with the behaviour and flavour it was set with. Only a
    // thread's is raised on: a task-wide port is the reporter's way, and the
    // runtime that binds sets its port on the thread that faults. A fault
    // anywhere else still ends the run as it did, port or no port. See
    // MachExceptions, and GuestMappings for the page.
    //
    // A port that was kept is read back as what was set, because the caller
    // that saved it puts it back when it is done. Nothing else is: with no
    // port kept the count is still zero.
    if (sym == "_task_get_exception_ports" || sym == "_thread_get_exception_ports" ||
        sym == "_task_set_exception_ports" || sym == "_thread_set_exception_ports" ||
        sym == "_task_swap_exception_ports" || sym == "_thread_swap_exception_ports") {
        const bool getting = sym.find("_get_exception") != std::string::npos;
        const bool swapping = sym.find("_swap_exception") != std::string::npos;
        const bool of_task = sym.find("_task_") == 0;
        const uint32_t who = a.next();   // the task or the thread
        const uint32_t mask = a.next();  // the mask of exception types this covers
        MachExceptions::Port next;
        if (!getting) {
            next.port = a.next();       // the new port
            next.behaviour = a.next();  // the behaviour it wants messages in
            next.flavour = a.next();    // and the thread-state flavour to carry
        }
        // Which thread a thread's port names. With one name for all of them
        // it can only be the caller's own, which is what a thread setting its
        // own handler passes anyway.
        const uint32_t context = machThreadsHonest() ? who : objc.machThreadSelf();
        const bool bad_access = (mask & MachExceptions::kExcMaskBadAccess) != 0;
        MachExceptions::Port was;
        if (bad_access) {
            was = of_task ? mach_exceptions_.task() : mach_exceptions_.thread(context);
            if (!getting) {
                if (of_task) mach_exceptions_.setTask(next);
                else mach_exceptions_.setThread(context, next);
                // The pages the guest closed are closed for real for exactly
                // as long as there is a port to send their fault to.
                mappings_.enforce(mach_exceptions_.armed());
                static std::atomic<uint32_t> said{0};
                if (said.fetch_add(1, std::memory_order_relaxed) < 8) {
                    NSLog(@"ios32: EXC_BAD_ACCESS port %#x set for %s %#x, behaviour %#x "
                          @"flavour %u; %u byte(s) the guest closed, %zu host page(s) "
                          @"closed for them",
                          next.port, of_task ? "the task" : "thread", of_task ? who : context,
                          next.behaviour, next.flavour, mappings_.closedBytes(),
                          mappings_.closedHostPages());
                }
            }
        }
        if (getting || swapping) {
            const uint32_t masks = a.next();  // the array the old masks would go in
            uint32_t count = a.next();
            const uint32_t ports = a.next(), behaviours = a.next(), flavours = a.next();
            if (count) {
                if (!range(count, 4)) return bail(sym.c_str());
                const bool told = was.set() && range(masks, 4) && range(ports, 4) &&
                                  range(behaviours, 4) && range(flavours, 4);
                if (told) {
                    memory.write<uint32_t>(masks, MachExceptions::kExcMaskBadAccess);
                    memory.write<uint32_t>(ports, was.port);
                    memory.write<uint32_t>(behaviours, was.behaviour);
                    memory.write<uint32_t>(flavours, was.flavour);
                }
                memory.write<uint32_t>(count, told ? 1 : 0);
            }
        }
        ret32(cpu, kKernSuccess);
        return true;
    }
    // The other end of that protocol: a handler forwarding an exception to the
    // port it displaced. By the above there is never a port to forward to, so
    // nothing should reach this at all -- and the answer only matters if that
    // is wrong. A failure is the safe half of the bet: a forwarder told the
    // send succeeded believes the exception was dealt with and lets the thread
    // run on from a fault nobody fixed.
    constexpr uint32_t kMachSendInvalidDest = 0x10000003;
    if (sym == "_exception_raise" || sym == "_exception_raise_state" ||
        sym == "_exception_raise_state_identity") {
        ret32(cpu, kMachSendInvalidDest);
        return true;
    }
    // And the messages themselves.
    //
    // A send has no destination, for the same reason. A receive is the
    // exception server's own loop waiting for work that is never coming, and
    // it is answered as a timeout rather than as a broken port because a
    // timeout is the one outcome such a loop must go round again on: a receive
    // that times out is ordinary, where a port that has died is a reason to
    // stop, and stopping is a path this side cannot see the far end of.
    //
    // Going round again for ever is only affordable because the turn is given
    // up with the answer: the thread costs one trap per pump round instead of
    // a whole bite spent spinning. That is what a thread blocked in mach_msg
    // costs a device, near enough.
    constexpr uint32_t kMachRcvTimedOut = 0x10004003;
    constexpr uint32_t kMachRcvMsg = 0x00000002;
    constexpr uint32_t kMachRcvTimeout = 0x00000100;
    // Except for the one message there is: exception_raise, for a fault in a
    // page the guest closed, on the port the guest set for it. That one is
    // queued by the thread that faulted and is what a receive on the port is
    // given, laid out as the kernel lays it out, and the send that answers
    // it -- to the reply port the message named -- is what lets the faulted
    // thread go. See MachExceptions and ObjCBridge::raiseGuardFault.
    constexpr uint32_t kMachSendMsg = 0x00000001;
    constexpr uint32_t kMachRcvTooLarge = 0x10004004;
    if (sym == "_mach_msg" || sym == "_mach_msg_overwrite") {
        const uint32_t msg = a.next();  // the message
        const uint32_t option = a.next();
        const uint32_t send_size = a.next(), rcv_size = a.next(), rcv_name = a.next();
        // A send first, as the call does them. The reply to an exception is
        // told from every other send by where it is going.
        bool replied = false;
        if ((option & kMachSendMsg) && send_size >= 24 && range(msg, send_size)) {
            const uint32_t to = memory.read<uint32_t>(msg + 8);
            const uint32_t id = memory.read<uint32_t>(msg + 20);
            // The return code sits after the header and the representation
            // record. A reply too short to hold one has not said success.
            const uint32_t ret_code = send_size >= MachExceptions::kReplySize
                                          ? memory.read<uint32_t>(msg + 32)
                                          : ~0u;
            replied = mach_exceptions_.reply(to, id, ret_code);
        }
        if (option & kMachRcvMsg) {
            if (mach_exceptions_.pending(rcv_name)) {
                if (rcv_size < MachExceptions::kRaiseSize || !range(msg, rcv_size)) {
                    ret32(cpu, kMachRcvTooLarge);
                    return true;
                }
                MachExceptions::Raised e;
                if (mach_exceptions_.receive(rcv_name, &e)) {
                    memset(memory.host(msg), 0, MachExceptions::kRaiseSize);
                    // Complex, with the reply port a send-once right and the
                    // port it arrived on a send right, as a receiver sees them.
                    memory.write<uint32_t>(msg + 0, 0x80001112u);
                    memory.write<uint32_t>(msg + 4, MachExceptions::kRaiseSize);
                    memory.write<uint32_t>(msg + 8, e.reply_port);
                    memory.write<uint32_t>(msg + 12, rcv_name);
                    memory.write<uint32_t>(msg + 20, MachExceptions::kRaiseId);
                    // Two port descriptors, the thread and the task: a name,
                    // a pad, and a word whose top bytes are the kind of
                    // right (a send right, 17) and the descriptor's type.
                    memory.write<uint32_t>(msg + 24, 2);
                    memory.write<uint32_t>(msg + 28, e.thread);
                    memory.write<uint32_t>(msg + 36, 17u << 16);
                    memory.write<uint32_t>(msg + 40, MachExceptions::kTaskName);
                    memory.write<uint32_t>(msg + 48, 17u << 16);
                    // The data representation record: little-endian integers
                    // and nothing else to say.
                    memory.write<uint8_t>(msg + 52 + 4, 1);
                    memory.write<uint32_t>(msg + 60, MachExceptions::kExcBadAccess);
                    memory.write<uint32_t>(msg + 64, 2);
                    memory.write<uint32_t>(msg + 68, MachExceptions::kKernProtectionFailure);
                    memory.write<uint32_t>(msg + 72, e.far);
                    // And the trailer a receive appends where there is room:
                    // its type, which is zero, and its own size.
                    if (rcv_size >= MachExceptions::kRaiseSize + MachExceptions::kTrailerSize) {
                        memory.write<uint32_t>(msg + MachExceptions::kRaiseSize, 0);
                        memory.write<uint32_t>(msg + MachExceptions::kRaiseSize + 4,
                                            MachExceptions::kTrailerSize);
                    }
                    ret32(cpu, kKernSuccess);
                    return true;
                }
            }
            // A receive with no timeout of its own blocks for good on a
            // device. A guest thread that does it is held on its trap for
            // good by ObjCBridge and never gets here; the main context, which
            // cannot be held, and a receive that also sends, are answered a
            // quarter of a second at a time rather than at once. The once-per-pump-round above is not what
            // a thread of its own gets: its park is ended by every lock any
            // other thread releases. See ObjCBridge::idleGuestThread.
            if (!(option & kMachRcvTimeout)) objc.idleGuestThread(0.25);
            yield_ = true;
            ret32(cpu, kMachRcvTimedOut);
            return true;
        }
        if (replied) {
            ret32(cpu, kKernSuccess);
            return true;
        }
        ret32(cpu, kMachSendInvalidDest);
        return true;
    }

    // What the machine is, asked through the third door.
    //
    // Same numbers as hw.ncpu and hw.memsize give above, and for the reason
    // named there: an app told "iPhone6,1" by one query and sixteen cores by
    // the next has been told about no device that ever existed. Only
    // HOST_BASIC_INFO is answered -- the scheduling and priority flavours
    // describe a kernel this is not, and host_statistics is already refused
    // next door because a caller handed a plausible free-page count divides by
    // it.
    //
    // In the kernel's two lengths. HOST_BASIC_INFO grew from five words to
    // twelve, and the kernel still takes a count of five, or anything short of
    // twelve, as a caller of the old struct: it fills the first five and says
    // five, as an iPhone 5 answered. Under five is KERN_FAILURE.
    if (sym == "_host_info") {
        constexpr uint32_t kHostBasicInfo = 1;
        constexpr uint32_t kHostBasicInfoWords = 12;  // 48 bytes, packed to 4
        constexpr uint32_t kHostBasicInfoOldWords = 5;
        a.next();  // the host port
        uint32_t flavor = a.next();
        uint32_t out = a.next(), count = a.next();
        if (flavor != kHostBasicInfo) {
            ret32(cpu, kKernInvalidArgument);
            return true;
        }
        if (!count || !range(count, 4)) return bail(sym.c_str());
        const uint32_t asked = memory.read<uint32_t>(count);
        if (asked < kHostBasicInfoOldWords) {
            ret32(cpu, kKernFailure);
            return true;
        }
        const uint32_t words = asked < kHostBasicInfoWords ? kHostBasicInfoOldWords
                                                           : kHostBasicInfoWords;
        if (!range(out, words * 4)) return bail(sym.c_str());
        const uint32_t f[10] = {
            kGuestCpuCount,  // max_cpus
            kGuestCpuCount,  // avail_cpus
            static_cast<uint32_t>(kGuestMemoryBytes),  // memory_size, as hw.physmem
            kGuestCpuType,     // cpu_type, as NXGetLocalArchInfo says below
            kGuestCpuSubtype,  // cpu_subtype
            0,  // cpu_threadtype, which armv7 has none of
            // physical and logical, now and possible
            kGuestCpuCount, kGuestCpuCount, kGuestCpuCount, kGuestCpuCount,
        };
        for (uint32_t i = 0; i < words && i < 10; ++i) memory.write<uint32_t>(out + i * 4, f[i]);
        if (words == kHostBasicInfoWords)
            memory.write<uint64_t>(out + 40, kGuestMemoryBytes);  // max_mem, hw.memsize
        memory.write<uint32_t>(count, words);
        ret32(cpu, kKernSuccess);
        return true;
    }
    }  // and on into case 207

    // ---- the image, as the loader would describe it
    //
    // There is one image and its Mach-O header is really there: the flat image
    // this runtime loads is a faithful copy of the original file's segments, so
    // the header and its load commands sit at the bottom of __TEXT exactly
    // where they were on disk. That is what makes it possible to answer these
    // with the real thing rather than a fabrication -- a collector asking where
    // a section starts and ends is told the truth, and registers the guest's
    // own statics as roots because of it.
    case 207: {
    auto machHeader = [&]() -> uint32_t {
        // Every 32-bit iOS binary of this era starts __TEXT immediately above
        // the page zero it reserves, so this is a short list and not a search.
        for (uint32_t at : {0x1000u, 0x2000u, 0x4000u}) {
            if (memory.regionEnd(at) >= at + 28 && memory.read<uint32_t>(at) == 0xFEEDFACEu) {
                return at;
            }
        }
        return 0;
    };
    if (sym == "__dyld_image_count") { ret32(cpu, 1); return true; }
    if (sym == "__dyld_get_image_header") {
        ret32(cpu, a.next() == 0 ? machHeader() : 0);
        return true;
    }
    // What dyld answers of an image's LC_VERSION_MIN_IPHONEOS: the system the
    // image asks for (the command's version) and the SDK it was linked against
    // (its sdk), each packed 0xXXXXYYZZ for X.Y.Z, 0x00060100 for 6.1.
    // dyld_get_program_sdk_version and dyld_get_program_min_os_version ask it
    // of the executable, dyld_get_sdk_version and dyld_get_min_os_version of
    // the image whose header they are handed. libdyld's since iOS 6 and in no
    // public header, they are what UIKit itself asks to choose between an old
    // behaviour and a new one, and code of the guest's -- a library it links,
    // or its own -- asks them the same way, by import or through dlsym (which
    // finds them by this arm's row in kLibcEntry). With no answer the import
    // was refused, and the guest call that made it ended there: a measuring
    // app's -application:didFinishLaunchingWithOptions:, once.
    //
    // The header is read where it is, in guest memory, and a header that is
    // not a 32-bit Mach-O one, or a command that runs past what is mapped,
    // answers 0. An image with no such command -- linked before the linker
    // wrote one -- or whose sdk is nought: dyld of iOS 9 answered the minimum
    // as 0, and derived the SDK from the versions of the libraries the image
    // links. Here the executable's SDK is the one the rest of the bridge goes
    // by, the one its Info.plist names as the launcher read it
    // (guestLinkedSdkTold; see linkedSdkNamed), so that the guest is not
    // told one SDK by dyld and treated as another; another image's is 0, as
    // dyld answered where there was nothing to derive it from. Every build
    // Xcode makes writes the command and the key with the same SDK; where
    // they differ the command is answered, as dyld answered it, and the
    // difference is said once.
    if (sym == "_dyld_get_program_sdk_version" || sym == "_dyld_get_program_min_os_version" ||
        sym == "_dyld_get_sdk_version" || sym == "_dyld_get_min_os_version") {
        const bool of_program =
            sym == "_dyld_get_program_sdk_version" || sym == "_dyld_get_program_min_os_version";
        const bool sdk = sym == "_dyld_get_program_sdk_version" || sym == "_dyld_get_sdk_version";
        const uint32_t main = machHeader();
        const uint32_t hdr = of_program ? main : a.next();
        constexpr uint32_t kLcVersionMinIphoneos = 0x25;
        uint32_t version = 0, linked = 0;
        bool found = false;
        if (hdr && memory.regionEnd(hdr) >= uint64_t(hdr) + 28 &&
            memory.read<uint32_t>(hdr) == 0xFEEDFACEu) {
            const uint32_t ncmds = memory.read<uint32_t>(hdr + 16);
            uint64_t at = uint64_t(hdr) + 28;
            for (uint32_t i = 0; i < ncmds && at <= 0xFFFFFFF0u; ++i) {
                if (memory.regionEnd(static_cast<uint32_t>(at)) < at + 8) break;
                const uint32_t cmd = memory.read<uint32_t>(static_cast<uint32_t>(at));
                const uint32_t size = memory.read<uint32_t>(static_cast<uint32_t>(at) + 4);
                if (size < 8) break;
                if (cmd == kLcVersionMinIphoneos) {
                    if (size < 16 || memory.regionEnd(static_cast<uint32_t>(at)) < at + 16) break;
                    version = memory.read<uint32_t>(static_cast<uint32_t>(at) + 8);
                    linked = memory.read<uint32_t>(static_cast<uint32_t>(at) + 12);
                    found = true;
                    break;
                }
                at += size;
            }
        }
        // The Info.plist's, 6.1 as 0x00060100.
        const double told = guestLinkedSdkTold();
        uint32_t plist = 0;
        if (told > 0 && told < 65536) {
            const uint32_t major = static_cast<uint32_t>(told);
            const uint32_t minor = static_cast<uint32_t>(lround((told - major) * 10.0));
            plist = (major << 16) | (std::min<uint32_t>(minor, 255) << 8);
        }
        const bool executable = hdr && hdr == main;
        uint32_t answer = sdk ? linked : version;
        if (sdk && !linked && executable) answer = plist;
        if (executable && found && linked && plist && (linked & 0xFFFF00u) != plist &&
            !linked_sdk_said_) {
            linked_sdk_said_ = true;
            NSLog(@"ios32: the executable's LC_VERSION_MIN_IPHONEOS says it was linked against "
                  @"SDK %u.%u and its Info.plist names %g: %s answers the first, "
                  @"as dyld did, and the bridge's own era rules go by the second",
                  linked >> 16, (linked >> 8) & 0xFF, told, sym.c_str() + 1);
        }
        ret32(cpu, answer);
        return true;
    }
    // The ends of the image's text and data, out of its own header, as
    // libmacho answers them: get_etext is the first address past __TEXT,__text,
    // get_edata past __DATA,__data, and get_end past the last of __DATA's
    // sections. An engine of the era sizes a scan of its own code by them.
    if (sym == "_get_etext" || sym == "_get_edata" || sym == "_get_end") {
        const uint32_t hdr = machHeader();
        const bool text = sym == "_get_etext", end = sym == "_get_end";
        uint32_t found = 0;
        auto name16 = [&](uint32_t at) {
            char buf[17] = {};
            memcpy(buf, memory.host(at), 16);
            return std::string(buf, strnlen(buf, 16));
        };
        if (hdr && memory.regionEnd(hdr) >= hdr + 28 && memory.read<uint32_t>(hdr) == 0xFEEDFACEu) {
            const uint32_t ncmds = memory.read<uint32_t>(hdr + 16);
            uint32_t at = hdr + 28;
            for (uint32_t i = 0; i < ncmds; ++i) {
                if (memory.regionEnd(at) < at + 56) break;
                const uint32_t cmd = memory.read<uint32_t>(at), size = memory.read<uint32_t>(at + 4);
                if (size < 8) break;
                if (cmd == 1 && name16(at + 8) == (text ? "__TEXT" : "__DATA")) {
                    const uint32_t nsects = memory.read<uint32_t>(at + 48);
                    for (uint32_t k = 0; k < nsects; ++k) {
                        const uint32_t rec = at + 56 + k * 68;
                        if (memory.regionEnd(rec) < rec + 68) break;
                        const uint32_t past = memory.read<uint32_t>(rec + 32) + memory.read<uint32_t>(rec + 36);
                        if (end) found = std::max(found, past);
                        else if (name16(rec) == (text ? "__text" : "__data")) found = past;
                    }
                }
                at += size;
            }
        }
        ret32(cpu, found);
        return true;
    }
    }  // and on into case 208
    case 208: {
    if (sym == "__dyld_get_image_vmaddr_slide") {
        a.next();
        ret32(cpu, 0);  // loaded where it was linked; there is nothing to slide
        return true;
    }
    }  // and on into case 209
    // What binary this process is running, which is the one question in this
    // group whose honest answer is not about the guest at all: the executable
    // is the launcher's, because the guest is a context inside the launcher's
    // process rather than a process of its own.
    //
    // That was a real disagreement with the header above, which is the guest's,
    // and it is no longer left standing: ObjCBridge does publish the guest's
    // bundle -- it is what +[NSBundle mainBundle] answers with, see
    // setGuestBundlePath -- so both of these answer with the guest's own
    // executable now. A caller deriving a resource directory from this used to
    // look inside the launcher's bundle and find nothing there; one deriving a
    // *name* from it got "ios32", which is the shape that cost the most. See
    // getprogname below.
    case 209: {
    if (sym == "__NSGetExecutablePath" || sym == "__dyld_get_image_name") {
        // A cell of this session's rather than a static: the address is guest
        // memory and the guest heap is recycled between sessions, so a static
        // would hand the second guest the first one's address.
        auto& path = string_cells_["\1execpath"];
        if (!path) path = objc.guestCString(objc.guestExecutablePath().c_str());
        const std::string text = gstr(path);
        if (sym == "__dyld_get_image_name") {
            // One image, so index zero is it and everything else names none --
            // the same shape _dyld_get_image_header answers with above.
            ret32(cpu, a.next() == 0 ? path : 0);
            return true;
        }
        uint32_t buf = a.next(), sizep = a.next();
        if (!sizep || !range(sizep, 4)) return bail(sym.c_str());
        const uint32_t asked = memory.read<uint32_t>(sizep);
        // The size is written back whichever way this goes: too small is
        // reported as -1 with the size that would be needed, which is the
        // two-pass call every caller of this makes.
        memory.write<uint32_t>(sizep, static_cast<uint32_t>(text.size()) + 1);
        if (asked <= text.size() || !buf || room(buf) <= text.size()) {
            ret32(cpu, UINT32_MAX);
            return true;
        }
        memory.writeBytes(buf, text.data(), text.size() + 1);
        ret32(cpu, 0);
        return true;
    }
    }  // and on into case 210
    // What processor this is, in the shape the linker's own library answers
    // with: a name, the two type numbers, the byte order, and a description,
    // all five words of it behind one pointer the caller keeps. The answer is
    // the processor's, an iPhone 5's A6 -- armv7s, "arm v7s" -- as hw.cputype
    // and hw.cpusubtype say, whatever slice the guest was built as: an armv7
    // app on an iPhone 5 was told armv7s too. NXGetArchInfoFromCpuType answers
    // out of the same table, the row for the subtype asked or none.
    case 210: {
    if (sym == "_NXGetLocalArchInfo" || sym == "_NXGetArchInfoFromCpuType") {
        static const struct {
            const char* name;
            uint32_t subtype;
            const char* what;
        } kArm[] = {
            {"arm", 0, "ARM"}, {"armv6", 6, "arm v6"}, {"armv7", 9, "arm v7"},
            {"armv7s", 11, "arm v7s"},
        };
        uint32_t want = kGuestCpuSubtype;
        if (sym == "_NXGetArchInfoFromCpuType") {
            const uint32_t type = a.next(), subtype = a.next();
            want = subtype == UINT32_MAX ? 0 : subtype;  // CPU_SUBTYPE_MULTIPLE
            if (type != kGuestCpuType) want = UINT32_MAX;
        }
        uint32_t cell = 0;
        for (const auto& row : kArm) {
            if (row.subtype != want) continue;
            constexpr uint32_t kArchInfoSize = 20;
            auto& held = string_cells_[std::string("\1NXArchInfo ") + row.name];
            if (!held) {
                const uint32_t name_len = static_cast<uint32_t>(strlen(row.name)) + 1;
                const uint32_t what_len = static_cast<uint32_t>(strlen(row.what)) + 1;
                held = heap_.alloc(kArchInfoSize + name_len + what_len);
                if (held) {
                    const uint32_t name = held + kArchInfoSize;
                    const uint32_t what = name + name_len;
                    memory.writeBytes(name, row.name, name_len);
                    memory.writeBytes(what, row.what, what_len);
                    memory.write<uint32_t>(held, name);
                    memory.write<uint32_t>(held + 4, kGuestCpuType);  // CPU_TYPE_ARM
                    memory.write<uint32_t>(held + 8, row.subtype);
                    memory.write<uint32_t>(held + 12, 1);  // NX_LittleEndian
                    memory.write<uint32_t>(held + 16, what);
                }
            }
            cell = held;
        }
        ret32(cpu, cell);
        return true;
    }
    }  // and on into case 211
    case 211: {
    if (sym == "_getsectbynamefromheader") {
        uint32_t hdr = a.next();
        std::string want_seg = gstr(a.next()), want_sect = gstr(a.next());
        uint32_t found = 0;
        auto name16 = [&](uint32_t p) {
            char buf[17] = {};
            memcpy(buf, memory.host(p), 16);
            return std::string(buf, strnlen(buf, 16));
        };
        if (hdr && memory.regionEnd(hdr) >= hdr + 28 &&
            memory.read<uint32_t>(hdr) == 0xFEEDFACEu) {
            uint32_t ncmds = memory.read<uint32_t>(hdr + 16);
            uint32_t at = hdr + 28;
            for (uint32_t i = 0; i < ncmds && !found; ++i) {
                if (memory.regionEnd(at) < at + 56) break;
                uint32_t cmd = memory.read<uint32_t>(at), size = memory.read<uint32_t>(at + 4);
                if (size < 8) break;
                // LC_SEGMENT, whose sections follow it inline: sixteen bytes of
                // segment name at eight, the section count at forty-eight, and
                // then one sixty-eight-byte section record after another.
                if (cmd == 1 && name16(at + 8) == want_seg) {
                    uint32_t nsects = memory.read<uint32_t>(at + 48);
                    for (uint32_t s = 0; s < nsects; ++s) {
                        uint32_t rec = at + 56 + s * 68;
                        if (memory.regionEnd(rec) < rec + 68) break;
                        if (name16(rec) == want_sect) { found = rec; break; }
                    }
                }
                at += size;
            }
        }
        ret32(cpu, found);
        return true;
    }
    }  // and on into case 212
    // The same lookup over a 64-bit header, of which there are none: this is a
    // 32-bit emulator, every image in the guest's address space is MH_MAGIC
    // and not MH_MAGIC_64, and a section record in a 64-bit image would have
    // eight-byte addresses the guest could not hold anyway. So the answer is
    // always "no such section", which is what the real one says about a header
    // that does not carry it.
    //
    // Answered rather than left to trap because a caller that has both
    // spellings compiled in has both linked in, and reaching the wrong one is
    // a branch it takes and recovers from -- a guest may import this beside the
    // 32-bit form it actually uses.
    case 212: {
    if (sym == "_getsectbynamefromheader_64" || sym == "_getsectdatafromheader_64") {
        ret32(cpu, 0);
        return true;
    }
    }  // and on into case 213

    // ---- the block runtime's capture helpers
    //
    // These are what a block's copy and dispose functions call for each thing
    // it captured: the copy helper's _Block_object_assign takes a reference to
    // the capture for the heap copy -- retains an object, copies a block,
    // moves a __block variable to the heap or counts the one already there --
    // and the dispose helper's _Block_object_dispose gives that reference
    // back when the copy's last release comes (see block_counts.mm, which
    // counts the copies). The store is not optional either: the capture is
    // how the block reaches the variable at all.
    case 213: {
    if (sym == "__Block_object_assign") {
        uint32_t dst = a.next(), object = a.next();
        uint32_t kind = a.next();
        if (!range(dst, 4)) return bail(sym.c_str());
        // A __block variable is a byref struct in the frame of whoever
        // declared it, and the real runtime's answer to a block outliving
        // that frame is to move the struct to the heap here and leave a
        // forwarding pointer behind, so every holder -- the frame included --
        // reaches the survivor. Storing the frame address as-is leaves the
        // copied literal safe on the heap and its captured byref still naming a
        // frame that the next callback has since written over.
        if (kind & 8u) {
            // Every way this can decline says so. A byref that is not moved is
            // a forwarding pointer still naming a frame, and the fault that
            // follows is in the guest several callbacks later -- which is a
            // long way from the decision that caused it, with nothing else in
            // the log to say which of these four tests refused.
            uint32_t why = 0;  // 0 = moved
            if (!range(object, 16)) {
                why = 1;
            } else {
                // A byref already on the heap, which is the one this side
                // made: marked as the block runtime marks its own copies, and
                // used as it is. A block made inside a heap block captures the
                // variable through that copy, whose forwarding pointer is
                // itself -- so "forwards elsewhere" alone took it for a stack
                // variable and moved it a second time, and the two blocks then
                // wrote to two different variables. A guest that sets a __block
                // flag from such an inner block and spins its main run loop
                // until the flag is set reads the first copy and waits for
                // ever.
                constexpr uint32_t kByrefNeedsFree = 1u << 24;
                uint32_t fwd = memory.read<uint32_t>(object + 4);
                if (fwd && range(fwd, 16) &&
                    (memory.read<uint32_t>(fwd + 8) & kByrefNeedsFree)) {
                    object = fwd;
                    // And this copy's reference to it, which its dispose
                    // helper gives back; nothing for one this side does not
                    // count.
                    objc.retainGuestByref(object);
                } else if (fwd && fwd != object && range(fwd, 16)) {
                    object = fwd;  // already moved, by this call or an earlier one
                } else {
                    uint32_t size = memory.read<uint32_t>(object + 12);
                    if (size < 16 || size >= (1u << 16)) {
                        why = 2;
                    } else if (!range(object, size)) {
                        why = 3;
                    } else {
                        uint32_t moved = objc.allocGuest(size);
                        if (!moved) {
                            why = 4;
                        } else {
                            memcpy(memory.host(moved), memory.host(object), size);
                            memory.write<uint32_t>(moved + 4, moved);
                            memory.write<uint32_t>(moved + 8,
                                                memory.read<uint32_t>(moved + 8) | kByrefNeedsFree);
                            memory.write<uint32_t>(object + 4, moved);
                            // Counted from two: this copy, and the frame,
                            // which gives its own back with
                            // _Block_object_dispose at the end of the
                            // variable's scope. See noteMovedGuestByref.
                            objc.noteMovedGuestByref(moved, size);
                            // And the struct's own copy helper, which the
                            // runtime runs over the copy: for `__block id x`
                            // under ARC it is what retains x into the heap
                            // struct, through _Block_object_assign with
                            // BLOCK_FIELD_IS_OBJECT below. A memcpy alone left
                            // the heap's x unowned, the frame released its own
                            // at the end of the scope, and the object died
                            // under every block that had moved it.
                            // BLOCK_BYREF_HAS_COPY_DISPOSE is 1 << 25; the
                            // helper is the word after size.
                            constexpr uint32_t kByrefHasCopyDispose = 1u << 25;
                            const uint32_t from = object;
                            object = moved;
                            if ((memory.read<uint32_t>(from + 8) & kByrefHasCopyDispose) &&
                                size >= 24) {
                                const uint32_t keep = memory.read<uint32_t>(from + 16);
                                std::string kept_why;
                                if (keep &&
                                    !objc.callGuestPointer(keep, {moved, from}, {}, nullptr,
                                                           &kept_why)) {
                                    if (err) *err = "a __block variable's copy helper: " + kept_why;
                                    return false;
                                }
                            }
                        }
                    }
                }
            }
            if (why) {
                static uint32_t refused = 0;
                if (++refused <= 20) {
                    static const char* const kWhy[] = {
                        "", "the struct is not sixteen readable bytes",
                        "its size field is not a size",
                        "it is not as readable as its size claims",
                        "there was no room in the guest window"};
                    // With the literal whose copy helper is running, and the
                    // words of it, because a capture that came out wrong has
                    // nothing else to name it by: `object` is what the helper
                    // read out of the source block, and if that is zero the
                    // question is which block and which of its captures.
                    const uint32_t from = objc.blockBeingCopied();
                    std::string words;
                    const uint32_t size = objc.blockSizeForGuest(from);
                    // The literal, and then the thirty-two bytes above it.
                    // A __block variable lives in the same frame as the block
                    // that captured it, so if the capture is zero the struct
                    // itself is very likely still sitting next to it -- and
                    // whether it is says whether the capture was never
                    // written or was written and lost.
                    for (uint32_t at = 0; at < size + 32 && at < 160; at += 4) {
                        const uint32_t one_at = from + at;
                        if (!one_at || memory.regionEnd(one_at) <
                                           static_cast<uint64_t>(one_at) + 4) {
                            words += " ........";
                            continue;
                        }
                        char one[20];
                        snprintf(one, sizeof one, "%s%08x",
                                 at == size ? " | " : " ",
                                 memory.read<uint32_t>(one_at));
                        words += one;
                    }
                    NSLog(@"ios32: a __block variable at %#x stayed in its "
                          @"frame: %s (size %#x, region ends %#x); the helper "
                          @"is copying block %#x into %#x, writing the capture "
                          @"at %#x; the guest asked from sp %#x lr %#x. The "
                          @"source reads%s",
                          object, kWhy[why],
                          range(object, 16) ? memory.read<uint32_t>(object + 12) : 0,
                          memory.regionEnd(object), from, dst, dst,
                          objc.blockCopyAskedAtSp(), objc.blockCopyAskedAtLr(),
                          words.empty() ? " nothing this can size" : words.c_str());
                }
            }
        } else if ((kind & 128u) != 0) {
            // BLOCK_BYREF_CALLER: a __block variable's own copy helper storing
            // what the variable holds into the moved struct, which the runtime
            // answers with the store and nothing else -- an MRC __block object
            // is not retained by being captured, and an ARC __block strong one
            // is moved by its helper without coming here at all. Now that the
            // helper runs (see the move above), retaining here would leak
            // every MRC one.
        } else if ((kind & 7u) == 3 && object) {
            // A captured object, which the real helper retains -- and so must
            // this one, now that the heap recycles. The old note here said a
            // capture never has to be retained to survive the block; that was
            // true while a released instance kept its bytes for ever. Flurry's
            // launch showed the new price: its session's whole object graph
            // was owned by nothing but a drain-scoped pool, the pool popped,
            // and the copied block's captures named corpses.
            // Where it is the literal of a host block this side holds no
            // reference to, the capture keeps it: see
            // ObjCBridge::keepUnownedNativeBlock.
            objc.guestKeepsNativeBlock(object);
            // A heap block of ours captured as an object -- an `id` that holds
            // one -- is counted, as the runtime's retain of a heap block
            // counts it; it is no object here to retain.
            if (objc.isCountedGuestBlock(object)) {
                objc.retainGuestBlock(object);
                memory.write<uint32_t>(dst, object);
                return true;
            }
            // And one Swift counts is counted by its own method, as the
            // runtime's retain has it done; see swift_counts.mm.
            if (objc.countSwiftObject(object, true)) {
                memory.write<uint32_t>(dst, object);
                return true;
            }
            id o = (id)objc.objectFor(object);
            if (o && objc.messageable(o)) {
                [o retain];
                // The guest's, through its block, and a host object's
                // references are counted; see ObjCBridge::guestTookReference.
                // Given back by the copy's dispose helper, through
                // __Block_object_dispose below, at its last release.
                if (objc.ledgered(object)) objc.guestTookReference(o);
                else objc.guestInstanceRetained(o);
            }
        } else if ((kind & 7u) == 7 && object) {
            // A captured block is copied, which is what the real helper does
            // with one: the literal may be in the very frame that is going.
            // A heap copy of ours is counted instead, as _Block_copy counts
            // it.
            object = objc.retainGuestBlock(object);
        }
        memory.write<uint32_t>(dst, object);
        return true;
    }
    }  // and on into case 214
    // What a dispose helper calls for each capture, at its copy's last
    // release, and what a frame calls for its own __block variable at the end
    // of the variable's scope: the reference _Block_object_assign took, given
    // back. A __block variable by its forwarding pointer, which the frame's
    // struct names the heap's by; a block by its release; an object by the
    // release its retain above balances. BLOCK_BYREF_CALLER's forms, which
    // took nothing, give nothing back.
    case 214: {
    if (sym == "__Block_object_dispose") {
        const uint32_t object = a.next(), kind = a.next();
        if (!ObjCBridge::blocksCounted() || !object || (kind & 128u)) {
            ret32(cpu, 0);
            return true;
        }
        if (kind & 8u) {
            objc.releaseGuestByref(object, "_Block_object_dispose");
        } else if ((kind & 7u) == 7) {
            objc.releaseGuestBlock(object, "_Block_object_dispose");
        } else if ((kind & 7u) == 3) {
            if (objc.isCountedGuestBlock(object))
                objc.releaseGuestBlock(object, "_Block_object_dispose");
            else
                objc.guestReleasesCapturedObject(object);
        }
        ret32(cpu, 0);
        return true;
    }
    }  // and on into case 215
    // _Block_copy, and the promise it has to keep.
    //
    // The compiler emits this exactly where a literal has to outlive the frame
    // it was built in, so answering with the address it was given -- which is
    // what this did -- is a promise this side cannot keep: the next call down
    // the same frame builds something else at that address. It is the shape of
    // both blocks that have taken this emulator down, and it is why
    // ObjCBridge::blockFor copies a literal onto the guest heap when it wraps
    // one. This is that same copy, for the guest's own use of the same runtime
    // call, and it is bounded by how often the guest makes it: MEASURED-TODO.
    //
    // A heap copy of ours gains a reference, as the runtime's _Block_copy of a
    // heap block does (see block_counts.mm). Anything else comes straight
    // back: a global block, and a pointer that is not a block at all.
    case 215: {
    if (sym == "__Block_copy") {
        const uint32_t block = a.next();
        const bool literal = objc.blockSizeForGuest(block) != 0;
        // Told it is a block, which is what lets a literal of a blocks
        // runtime the guest carries be one; see stackBlockSize.
        const uint32_t copy = objc.retainGuestBlock(block, true);
        if (literal && copy != block) {
            static uint32_t copies = 0;
            if (++copies <= 20) {
                NSLog(@"ios32: _Block_copy %u moved the literal at %#x to %#x",
                      copies, block, copy);
            }
        }
        ret32(cpu, copy);
        return true;
    }
    }  // and on into case 216
    // And _Block_release: a heap copy of ours loses one, and the last runs its
    // dispose helper -- guest code, entered from inside this runtime call, as
    // _Block_copy's copy helper is -- and gives it back. A literal, global or
    // in a frame, is left alone, as the runtime leaves one; anything else is
    // said and left alone. IOS32_BLOCKS_COUNTED=0 leaves everything alone, as
    // this did while the copies were marked global.
    case 216: {
    if (sym == "__Block_release") {
        const uint32_t block = a.next();
        objc.releaseGuestBlock(block, "_Block_release");
        ret32(cpu, block);
        return true;
    }
    }  // and on into case 217

    // ---- atomics
    //
    // These were once a read, a change and a write back, with nothing to stop
    // anyone in between, on the grounds that there was nobody to stop: the
    // guest's threads took turns on one context and changed hands only at a
    // bridge call or a yield. Atomically now, which they were not.
    //
    // These were a read, an arithmetic operation and a write, on the reasoning
    // the whole of this file used to rest on: one context, so nothing can be
    // racing. That reasoning stopped being true when guest contexts got host
    // threads of their own, which is how every one of these apps runs -- and
    // it is the same mistake STREX made and had corrected. Its comment names
    // the failure exactly: not a crash, but two threads quietly inside one
    // critical section.
    //
    // A read-modify-write loop over Memory::compareExchange, which is the host
    // compare-and-swap the interpreter's own exclusive pair is built on. The
    // loop is not a spin against another thread's lock: it turns again only
    // when somebody else changed the word between the read and the swap, which
    // is exactly when the old code silently lost that other write.
    //
    // Sequential consistency for the plain forms as well as the Barrier ones.
    // The real plain forms are relaxed, and being stronger than asked can only
    // remove interleavings -- the same trade compareExchange documents, and at
    // the rate these are called the difference is unmeasurable. What it buys is
    // that the Barrier forms are right without a second code path: the fence a
    // guest asked for is the fence it gets. OSAtomicCompareAndSwap32Barrier is
    // the primitive a publication is built out of.
    //
    // The OSAtomic family itself, OSMemoryBarrier with it, is the library's
    // now, with the same loop over the host's compare-and-swap
    // (rust/crates/ios32-interpreter/src/imports.rs); what is left here is
    // GCC's __sync family.
    case 217: {
    // GCC's __sync builtins, called out of line: an armv6 build has no
    // exclusive pair below a word, and libgcc's own versions are what its
    // compiler emitted calls to for every width -- one engine of that era
    // counts its references with ___sync_fetch_and_add_4, and with no answer
    // every frame fails on it. All of them are full barriers, which the
    // compare-exchange loop already is. `fetch_and_op` answers the value
    // before, `op_and_fetch` the value after; nand is ~(old & v), as GCC 4.4
    // and later define it.
    if (sym.compare(0, 8, "___sync_") == 0) {
        std::string_view name(sym.c_str());
        name.remove_prefix(8);
        if (name == "synchronize") {
            __atomic_thread_fence(__ATOMIC_SEQ_CST);
            ret32(cpu, 0);
            return true;
        }
        const char w = name.back();
        if (name.size() < 3 || name[name.size() - 2] != '_' || (w != '1' && w != '2' && w != '4'))
            return bail(sym.c_str());
        name.remove_suffix(2);
        const uint32_t cell = a.next();
        auto run = [&](auto zero) -> bool {
            using T = decltype(zero);
            if (!range(cell, sizeof(T))) return bail(sym.c_str());
            if (name == "bool_compare_and_swap" || name == "val_compare_and_swap") {
                const T expect = static_cast<T>(a.next()), want = static_cast<T>(a.next());
                for (;;) {
                    const T was = memory.read<T>(cell);
                    if (was != expect) {
                        ret32(cpu, name[0] == 'b' ? 0u : static_cast<uint32_t>(was));
                        return true;
                    }
                    if (memory.compareExchange<T>(cell, expect, want)) {
                        ret32(cpu, name[0] == 'b' ? 1u : static_cast<uint32_t>(expect));
                        return true;
                    }
                }
            }
            if (name == "lock_release") {
                for (;;) {
                    const T was = memory.read<T>(cell);
                    if (memory.compareExchange<T>(cell, was, T(0))) break;
                }
                ret32(cpu, 0);
                return true;
            }
            const T v = static_cast<T>(a.next());
            const bool after = name.find("_and_fetch") != std::string_view::npos;
            std::string_view op = name;
            if (after) op.remove_suffix(10);         // "add_and_fetch" -> "add"
            else if (op.compare(0, 10, "fetch_and_") == 0) op.remove_prefix(10);
            else if (op != "lock_test_and_set") return bail(sym.c_str());
            for (;;) {
                const T was = memory.read<T>(cell);
                const T now = op == "add"    ? T(was + v)
                            : op == "sub"    ? T(was - v)
                            : op == "and"    ? T(was & v)
                            : op == "or"     ? T(was | v)
                            : op == "xor"    ? T(was ^ v)
                            : op == "nand"   ? T(~(was & v))
                                             : v;  // lock_test_and_set
                if (memory.compareExchange<T>(cell, was, now)) {
                    ret32(cpu, static_cast<uint32_t>(after ? now : was));
                    return true;
                }
            }
        };
        return w == '1' ? run(uint8_t(0)) : w == '2' ? run(uint16_t(0)) : run(uint32_t(0));
    }
    }  // and on into case 219
    case 219: {
    // The spin locks are not here any more.
    //
    // They were answered by doing nothing -- "taken" without taking anything,
    // so two contexts could be inside one section -- and they could not be
    // fixed in place: this runs inside the bridge's own critical section, so a
    // wait spun here holds the one lock the holder may need in order to reach
    // its own unlock. That is the deadlock _pthread_mutex_lock grew
    // requestYield, a pump, a handover and a bounded takeover to avoid, and
    // the answer is to use those rather than to grow a fourth set.
    //
    // So ObjCBridge::dispatchGuestMutex owns them now, reached through
    // Sym::spinPrefix at the head of the dispatch chain, and nothing routed
    // here ever gets this far. The table entries stay because a symbol has to
    // be classified to be counted.
    }  // and on into case 221; 220 is unused since the try forms joined 219

    // ---- signals
    //
    // Taken and dropped. A runtime installs handlers for the faults it means
    // to recover from -- a null dereference turned into an exception, a
    // collector's write barrier -- but those faults are the emulator's to
    // notice, not the host's, and a host handler for them would be entered
    // with the guest's state nowhere it could be read from. Reporting the
    // installation as successful is what lets startup carry on past it.
    case 221: {
    if (sym == "_sigaction") {
        const uint32_t signum = a.next();
        const uint32_t act = a.next();
        // SIGKILL and SIGSTOP cannot be caught, and the kernel will not even
        // say what they are set to: EINVAL, asked or set, as an iPhone 5
        // answered. Nor is there a signal 0 or one past 31.
        if (signum == 0 || signum >= 32 || signum == SIGKILL || signum == SIGSTOP)
            return fail(EINVAL);
        // Said, because a handler this side forgets is not the same as one the
        // guest did not install. A guest that catches SIGSEGV is usually
        // probing -- Boehm's GC_find_limit walks memory until it faults and
        // reads the boundary off the fault -- and this side turns that fault
        // into the end of the app. The line is what tells the two apart.
        // Darwin's 32-bit struct sigaction: the handler, the mask, the flags.
        // Read rather than skipped now, because a fault this guest meant to
        // catch is one this side can hand it. See GuestSignalHandler.
        uint32_t new_fn = 0, new_flags = 0;
        bool have_new = false;
        if (act) {
            uint32_t fn = 0, flags = 0;
            if (const uint8_t* p = range(act, 12)) {
                memcpy(&fn, p, 4);
                memcpy(&flags, p + 8, 4);
            }
            new_fn = fn;
            new_flags = flags;
            have_new = true;
            static uint32_t said = 0;
            if (fn > 1 && (++said <= 12 || sigWatch())) {
                NSLog(@"ios32: the guest will be told about signal %u at %#x"
                      @"%s (from %#x)", signum, fn,
                      (flags & 0x40) ? " (with siginfo)" : "",
                      cpu.lr() & ~1u);
            }
        }
        // What was there before, which used to be sixteen bytes of zeros.
        //
        // A crash reporter installs itself over whatever is already handling
        // the signal and *chains*: it saves the old handler here and calls it
        // when the fault is not its own to report. Zeroing this left it with
        // nothing to chain to, so a fault a collector meant to catch was
        // reported as a crash instead. A guest may install two handlers for
        // signal eleven from two different places, and the second is the one
        // that needs this.
        //
        // Read before the new one is stored, because the guest may pass the
        // same address for both.
        const LibcBridge::GuestSignalHandler was =
            signalHandler(static_cast<int>(signum));
        if (uint32_t old = a.next()) {
            if (uint8_t* p = range(old, 12)) {
                memset(p, 0, 12);
                memcpy(p, &was.fn, 4);
                memcpy(p + 8, &was.flags, 4);
            }
        }
        if (have_new) {
            setSignalHandler(static_cast<int>(signum), new_fn, new_flags);
        }
        ret32(cpu, 0);
        return true;
    }
    }  // and on into case 222
    case 222: {
    if (sym == "_signal") {
        const uint32_t signum = a.next();
        const uint32_t handler = a.next();
        // SIG_DFL is 0 and SIG_IGN is 1; neither is a handler, and neither is
        // anything this side has to call. signal() never carries SA_SIGINFO.
        setSignalHandler(static_cast<int>(signum), handler, 0);
        static uint32_t said = 0;
        if (handler > 1 && (++said <= 12 || sigWatch())) {
            NSLog(@"ios32: the guest will be told about signal %u at %#x "
                  @"(from %#x)", signum, handler, cpu.lr() & ~1u);
        }
        ret32(cpu, 0);
        return true;
    }
    }  // and on into case 223
