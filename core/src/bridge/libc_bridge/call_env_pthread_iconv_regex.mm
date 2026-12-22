// Part of core/src/bridge/libc_bridge.mm: LibcBridge::call: statfs, backtrace, the environment and exit, pthread's attributes and thread calls, hash tables, iconv and POSIX regex.
    // Extended attributes and the file-system calls beside them. Answered
    // honestly rather than stubbed: a guest that asks how much room is left
    // and is told zero behaves worse than one told the truth.
    case 281: {
    if (sym == "_statfs" || sym == "_fstatfs") {
        // The numbers are the host's for the file the guest named; the rest
        // of the struct -- the type, the flags, where it is mounted -- is the
        // phone's mount that file would be on (see kDeviceMounts). Only the
        // first 32 bytes used to be written, and f_mntonname was whatever the
        // guest's stack held. A system path is on the root; the guest's own
        // files, its bundle and anything it opens are on the data volume, as
        // an app's were under /private/var/mobile/Applications; /dev is devfs.
        struct ::statfs st {};
        int rc = -1;
        uint32_t out = 0, mount = kDeviceDataMount;
        if (sym == "_statfs") {
            std::string path = gstr(a.next());
            out = a.next();
            if (std::string media; guestDeviceMediaPath(path, &media)) {
                // The guest's own media directory, on the data volume.
                path = media;
            } else if (std::string home; deviceDataDirectory(path, &home)) {
                // /var/mobile and its like, which every device had on the
                // data volume and this host has not: the home's numbers.
                path = home;
            } else if (std::string sys; guestSystemPath(path, &sys)) {
                path = sys;
                mount = kDeviceRootMount;
            } else if (path == "/dev" || path.compare(0, 5, "/dev/") == 0) {
                mount = 1;
            } else if (path.compare(0, 8, "/System/") == 0 || path.compare(0, 5, "/usr/") == 0 ||
                       path == "/") {
                mount = kDeviceRootMount;
            }
            rc = ::statfs(path.c_str(), &st);
        } else {
            const int fd = static_cast<int>(a.next());
            out = a.next();
            rc = ::fstatfs(fd, &st);
        }
        if (rc != 0) return failWith(errno, UINT32_MAX);
        if (!range(out, kGuestStatfsSize)) return failWith(EFAULT, UINT32_MAX);
        writeDeviceStatfs(memory, out, kDeviceMounts[mount], st);
        ret32(cpu, 0);
        return true;
    }
    }  // and on into case 282
    // backtrace(buffer, size): the guest's own call chain, walked as Darwin's
    // armv7 backtrace walked it. The frames are the guest's, in guest memory:
    // every function of this ABI that keeps a frame opens `push {..., r7,
    // lr}; add r7, sp, #n`, so r7 points at a pair, the caller's r7 and the
    // return address. The first entry is where backtrace returns to, which at
    // the trap is lr; the rest are the return addresses of the records from
    // r7 outward, each as it was saved, Thumb bit and all. The walk stays on
    // the caller's stack, as the library's INSTACK test kept it, and a record
    // that is not above the one before, is misaligned or cannot be read ends
    // it. See ObjCBridge::guestFrameReturns.
    //
    // This answered no frames, on the grounds that every caller was a crash
    // reporter and none is better than wrong. Not every caller is. A managed
    // runtime compiled ahead of time finds "the assembly that is executing"
    // by taking a backtrace and looking for the innermost frame outside its
    // core library; with no frames it answers the core library itself, and
    // code that then enumerates that assembly's types walks somewhere the
    // runtime never meant to be walked.
    //
    // IOS32_GUEST_BACKTRACE=0 answers no frames again.
    case 282: {
    if (sym == "_backtrace") {
        const uint32_t buf = a.next();
        const int32_t size = static_cast<int32_t>(a.next());
        static const bool walks = [] {
            const char* v = getenv("IOS32_GUEST_BACKTRACE");
            return !(v && v[0] == '0' && !v[1]);
        }();
        // As many as the buffer the guest named can really take.
        uint64_t room = 0;
        if (walks && size > 0 && memory.isMapped(buf) && memory.isWritable(buf))
            room = (static_cast<uint64_t>(memory.regionEnd(buf)) - buf) / 4;
        const size_t cap = static_cast<size_t>(
            std::min<uint64_t>({room, static_cast<uint64_t>(size > 0 ? size : 0), 4096}));
        if (!cap) {
            ret32(cpu, 0);
            return true;
        }
        std::vector<uint32_t> pcs(cap, 0);
        pcs[0] = cpu.lr();
        uint32_t low = 0, top = 0;
        objc.guestStackBounds(cpu.sp(), &low, &top);
        size_t n = 1 + objc.guestFrameReturns(cpu.r[7], low, top, pcs.data() + 1, cap - 1);
        // The library drops what it could not name from the end.
        while (n && !pcs[n - 1]) --n;
        for (size_t i = 0; i < n; ++i)
            memory.write<uint32_t>(buf + static_cast<uint32_t>(i) * 4, pcs[i]);
        ret32(cpu, static_cast<uint32_t>(n));
        return true;
    }
    }  // and on into case 283
    // backtrace_symbols(buffer, size): one block the caller frees, the
    // pointers first and the lines after them. A line is the library's --
    // "%-4d%-35s 0x%08x %s + %u" -- with what it printed for an address
    // dladdr could not place: no image, and the address itself for the
    // symbol. This answered null, which went with an array that was always
    // empty; a caller that got frames from backtrace reads the array.
    case 283: {
    if (sym == "_backtrace_symbols") {
        const uint32_t buf = a.next();
        const int32_t size = static_cast<int32_t>(a.next());
        std::vector<std::string> lines;
        for (int32_t i = 0; i < size && i < 4096 && range(buf + 4 * static_cast<uint32_t>(i), 4);
             ++i) {
            const uint32_t pc = memory.read<uint32_t>(buf + 4 * static_cast<uint32_t>(i));
            char line[96];
            snprintf(line, sizeof line, "%-4d%-35s 0x%08x 0x%x + 0", i, "???", pc, pc);
            lines.push_back(line);
        }
        uint32_t total = static_cast<uint32_t>(lines.size()) * 4;
        for (const std::string& l : lines) total += static_cast<uint32_t>(l.size()) + 1;
        const uint32_t block = heap_.alloc(total ? total : 4);
        if (!block) return failWith(ENOMEM, 0);
        uint32_t text = block + static_cast<uint32_t>(lines.size()) * 4;
        for (size_t i = 0; i < lines.size(); ++i) {
            memory.write<uint32_t>(block + static_cast<uint32_t>(i) * 4, text);
            memory.writeBytes(text, lines[i].c_str(), lines[i].size() + 1);
            text += static_cast<uint32_t>(lines[i].size()) + 1;
        }
        ret32(cpu, block);
        return true;
    }
    }  // and on into case 284
    // The environment, kept on the guest's side of the window. A name the
    // guest sets is the guest's own -- a Mono search path put into the host's
    // environment would be inherited by the launcher and by every app after
    // it -- while names it has not set are answered out of the environment a
    // phone would have given it, not out of this process's. See
    // ObjCBridge::guestEnvironment for what is in that and why: HOME used to
    // be the launcher's container here and the guest's own everywhere else,
    // so an app that asked in C saved somewhere no app that asked in
    // Objective-C could find. Nothing is ever taken back: getenv hands out a
    // pointer the caller keeps and reads again long afterwards, and reusing
    // those bytes for the next variable is how a path turns into somebody
    // else's.
    case 284: {
    // getopt, as BSD's: over the guest's own argv, with optind, opterr,
    // optopt and optarg in the guest's variables where it imports them and in
    // cells of this side's where it does not. An app may call it after launch
    // with the argc and argv main was given. A guest here is started with its
    // path alone, so the usual answer is -1 at once, which is what a phone's
    // launch gave it too.
    if (sym == "_getopt") {
        const uint32_t argc = a.next(), argv = a.next(), spec = a.next();
        auto cell = [&](uint32_t& at, uint32_t initial) -> uint32_t {
            if (!at) {
                at = heap_.alloc(4);
                if (at) memory.write<uint32_t>(at, initial);
            }
            return at;
        };
        const uint32_t ind_at = cell(opt_cells_.optind, 1);
        const uint32_t err_at = cell(opt_cells_.opterr, 1);
        const uint32_t opt_at = cell(opt_cells_.optopt, 0);
        const uint32_t arg_at = cell(opt_cells_.optarg, 0);
        if (!ind_at || !err_at || !opt_at || !arg_at) {
            ret32(cpu, static_cast<uint32_t>(-1));
            return true;
        }
        if (opt_cells_.optreset && memory.read<uint32_t>(opt_cells_.optreset)) {
            memory.write<uint32_t>(opt_cells_.optreset, 0);
            opt_pos_ = 0;
        }
        uint32_t optind = memory.read<uint32_t>(ind_at);
        const std::string optstring = gstr(spec);
        auto argAt = [&](uint32_t i) { return memory.read<uint32_t>(argv + i * 4); };
        auto done = [&](int32_t c) {
            memory.write<uint32_t>(ind_at, optind);
            ret32(cpu, static_cast<uint32_t>(c));
            return true;
        };
        if (opt_pos_ == 0) {
            if (optind >= argc || !argv) return done(-1);
            const std::string word = gstr(argAt(optind));
            if (word.size() < 2 || word[0] != '-') return done(-1);
            if (word == "--") {
                ++optind;
                return done(-1);
            }
            opt_pos_ = 1;
        }
        const uint32_t word_at = argAt(optind);
        const std::string word = gstr(word_at);
        const char c = opt_pos_ < word.size() ? word[opt_pos_] : 0;
        ++opt_pos_;
        const bool at_end = opt_pos_ >= word.size();
        const size_t found = c && c != ':' ? optstring.find(c) : std::string::npos;
        if (found == std::string::npos) {
            memory.write<uint32_t>(opt_at, static_cast<uint8_t>(c));
            if (at_end) {
                ++optind;
                opt_pos_ = 0;
            }
            return done('?');
        }
        if (found + 1 < optstring.size() && optstring[found + 1] == ':') {
            if (!at_end) {
                memory.write<uint32_t>(arg_at, word_at + static_cast<uint32_t>(opt_pos_));
                ++optind;
            } else if (optind + 1 < argc) {
                memory.write<uint32_t>(arg_at, argAt(optind + 1));
                optind += 2;
            } else {
                memory.write<uint32_t>(opt_at, static_cast<uint8_t>(c));
                ++optind;
                opt_pos_ = 0;
                return done(!optstring.empty() && optstring[0] == ':' ? ':' : '?');
            }
            opt_pos_ = 0;
        } else {
            memory.write<uint32_t>(arg_at, 0);
            if (at_end) {
                ++optind;
                opt_pos_ = 0;
            }
        }
        return done(static_cast<uint8_t>(c));
    }
    if (sym == "_getenv" || sym == "_setenv" || sym == "_unsetenv") {
        auto store = [&](const char* value, size_t n) -> uint32_t {
            uint32_t addr = heap_.alloc(static_cast<uint32_t>(n) + 1);
            if (!addr) return 0;
            if (n) memory.writeBytes(addr, value, n);
            memory.write<uint8_t>(addr + static_cast<uint32_t>(n), 0);
            return addr;
        };
        std::string name = gstr(a.next());
        if (sym == "_unsetenv") {
            env_[name] = 0;
            ret32(cpu, 0);
            return true;
        }
        if (sym == "_setenv") {
            std::string value = gstr(a.next());
            bool overwrite = a.next() != 0;
            auto it = env_.find(name);
            if (it == env_.end()) env_[name] = store(value.data(), value.size());
            else if (overwrite || !it->second) it->second = store(value.data(), value.size());
            ret32(cpu, 0);
            return true;
        }
        auto it = env_.find(name);
        if (it == env_.end()) {
            std::string value;
            bool have = false;
            for (const auto& [key, v] : objc.guestEnvironment()) {
                if (key != name) continue;
                value = v;
                have = true;
                break;
            }
            // A name a phone would not have had is worth saying once: it is
            // how the next guest that needs one of the host's gets noticed,
            // and the answer it is being given here is null.
            if (!have && getenv_reports_ < 8) {
                ++getenv_reports_;
                NSLog(@"ios32: getenv(\"%s\") -> null; a device has no such "
                      @"variable either",
                      name.c_str());
            }
            it = env_.emplace(name, have ? store(value.data(), value.size()) : 0)
                     .first;
        }
        ret32(cpu, it->second);
        return true;
    }
    }  // and on into case 285
    // The whole environment as one array, which the map above is not: getenv
    // hands out a value at a time and this hands out `char **environ` itself,
    // so the NAME=value strings and the vector of pointers to them have to
    // exist in guest memory.
    //
    // Built once and never rebuilt, and that limitation is the point rather
    // than laziness: what is returned is the address of the *variable*, which
    // the caller loads once and keeps, so a rebuild would have to replace the
    // array in place and free the old one -- out from under whichever caller
    // is halfway through walking it. A variable the guest sets after this call
    // will therefore not appear here, and every caller of _NSGetEnviron is
    // reading the environment it was started with.
    case 285: {
    if (sym == "__NSGetEnviron") {
        auto& holder = string_cells_["\1environ"];
        if (!holder) {
            std::vector<std::string> lines;
            // The phone's, then the guest's own on top: a name the guest set is
            // the one that must win, for the reason getenv above prefers it.
            // This used to walk the host's environ, which put the person
            // running the emulator and their home directory into an array
            // a guest may read whole.
            for (const auto& [name, value] : objc.guestEnvironment()) {
                if (env_.count(name)) continue;
                lines.emplace_back(name + "=" + value);
            }
            for (const auto& [name, value] : env_) {
                if (!value) continue;  // unset by the guest
                lines.emplace_back(name + "=" + gstr(value));
            }
            const uint32_t vec = heap_.alloc(
                static_cast<uint32_t>(lines.size() + 1) * 4);
            holder = heap_.alloc(4);
            if (!vec || !holder) { ret32(cpu, 0); return true; }
            for (size_t i = 0; i < lines.size(); ++i) {
                memory.write<uint32_t>(vec + static_cast<uint32_t>(i) * 4,
                                    objc.guestCString(lines[i].c_str()));
            }
            memory.write<uint32_t>(vec + static_cast<uint32_t>(lines.size()) * 4, 0);
            memory.write<uint32_t>(holder, vec);
        }
        ret32(cpu, holder);
        return true;
    }
    }  // and on into case 286
    // _Exit is exit without the atexit handlers and without flushing, which
    // makes no difference to what has to happen here: the guest has decided to
    // stop, and there is nowhere for this to return to either way.
    case 286: {
    if (sym == "_exit" || sym == "__exit" || sym == "__Exit") {
        // Returning would send the guest to whatever lr happened to hold.
        // Report it as a stop instead, which is what exit means.
        const int status = static_cast<int32_t>(cpu.r[0]);
        // And it ends the session, because that is what exit does on a device
        // -- a zero one only between the launch and the stop; see
        // ObjCBridge::noteGuestExited. What this used to leave behind is a
        // guest that has decided it cannot go on while this side keeps calling
        // its render callback: a plugin throws during Awake(), Mono exits 1,
        // and Unity then says "PlayerLoop called recursively!" every frame for
        // as long as anyone waits, on a frozen loading screen.
        if (status != 0 || objc.cleanExitEndsSession()) ios32::noteGuestExited(status);
        if (err) *err = "guest called exit(" + std::to_string(status) + ")";
        return false;
    }
    }  // and on into case 287
    case 287: {
    if (sym == "___stack_chk_fail") {
        if (err) *err = "guest stack check failed";
        return false;
    }
    }  // and on into case 288
    case 288: {
    if (sym == "___assert_rtn") {
        NSLog(@"ios32: guest assertion failed");
        ret32(cpu, 0);
        return true;
    }
    }  // and on into case 289
    case 289: {
    if (sym == "_usleep" || sym == "_sleep" || sym == "_nanosleep" ||
        sym == "_sched_yield" || sym == "_mach_wait_until") {
        // Never actually sleep, here: on a guest thread the slice is the unit
        // of time anyway, and the time a sleep asks for is ObjCBridge's to
        // spend before this is reached -- a worker's is parked out, and the
        // main context's is waited out with the pump turning (see
        // ObjCBridge::waitOutMainSleep; it was "back at once" there for as
        // long as the main context's pump was what ran every other thread).
        yield_ = true;
        // But somebody blocked on the turn is given it, which is the whole
        // meaning of the call and was the one part not being answered.
        //
        // `yield_` parks a guest thread on its trap, and means nothing on the
        // main context. So there this returned at once and gave way to nobody
        // -- which was fine while one guest context was live at a time, giving
        // way only at an explicit sleep, and stopped being fine when guest
        // threads got host threads of their own.
        //
        // A spinning guest is what it costs. A guest's middleware can take
        // boost::detail::spinlock, and boost's spin calls sched_yield and then
        // nanosleep(1us) as it backs off; with both answered instantly the main
        // context spins at interpreter speed while the thread holding the lock
        // waits for the very section this thread is holding, and the display
        // sits at one frame a second.
        //
        // handOverGuestTurn is free when nobody is waiting -- it reads one
        // atomic and returns -- so a guest that sleeps to pace itself pays
        // nothing new for this.
        //
        // And the turn is not the only thing the other side can be short of.
        // The device's counters say the turn is barely contended at all -- four
        // hand-overs in a whole session against two thousand spins -- so what
        // the thread holding that spinlock is waiting for is something the main
        // context delivers rather than something it holds: a queued block, a UI
        // send remade on the main thread, a camera frame. None of those move
        // while the main context spins, because a spin is not a run loop. So
        // the wait is pumped, which is the same answer the dispatch_sync wait
        // gives for the same shape of problem.
        //
        // Rate-limited, and it has to be: this is the innermost instruction of
        // a spin loop that runs millions of times a frame, and pumping on every
        // one would cost more than the spin. A millisecond is far below what a
        // person can see and far above what the pump costs.
        objc.handOverGuestTurn();
        objc.pumpDuringGuestWait();
        ret32(cpu, 0);
        return true;
    }
    }  // and on into case 290
    case 290: {
    if (sym == "_pthread_yield_np") { yield_ = true; return true; }
    }  // and on into case 291

    // ---- pthread synchronisation
    //
    // Not host primitives. A guest mutex is ObjCBridge's (dispatchGuestMutex:
    // an owner per mutex, waited for by a context with a host thread of its
    // own and retried, then taken over, by the main context, which must never
    // block in a shim); a condition is a generation count that a waiting
    // thread parks on, re-entering its trap until the count moves.
    case 291: {
    if (sym == "_pthread_cond_init" || sym == "_pthread_cond_destroy") {
        uint32_t g = a.next();
        if (sym == "_pthread_cond_init") cond_gen_[g] = 0;
        else cond_gen_.erase(g);
        ret32(cpu, 0);
        return true;
    }
    }  // and on into case 292
    case 292: {
    if (sym == "_pthread_cond_signal" || sym == "_pthread_cond_broadcast") {
        // A waiting thread is parked on the count, not on a host primitive.
        const uint32_t cv = a.next();
        // A signal with nobody registered on the condition is lost, here as
        // on a device, and a guest written for one core could count on never
        // sending one: its worker ran at a real-time priority, so it was
        // back in its wait before the thread it had pre-empted could run
        // again and signal. Here the two run side by side. So a real-time
        // thread above this one that last slept on this condition and is
        // running now -- on its way back to it -- is waited for first, and
        // the signal then finds it registered. Nothing is kept for a waiter
        // that comes later: a mark left on the condition cannot tell the
        // wait this signal was meant for from the next one the thread
        // makes. See ObjCBridge::rtWait; one load and nothing more for a
        // guest with no such thread.
        const bool real_time = objc.rtActive();
        if (real_time) objc.rtSettleCond(interpreter, cv);
        ++cond_gen_[cv];
        cond_signals_.fetch_add(1, std::memory_order_release);
        cond_cells_[condCell(cv)].fetch_add(1, std::memory_order_release);
        // And who did it, and when, for condSummary. The caller's own address
        // rather than this one's: what is being asked is which of the guest's
        // loops paces this variable, and how close it stays to the rate it
        // means to keep.
        CondWho& w = cond_who_[cv];
        struct timeval tv;
        gettimeofday(&tv, nullptr);
        const double now = tv.tv_sec + tv.tv_usec / 1e6;
        if (!w.signals) {
            w.pc = cpu.lr() & ~1u;
            w.first = now;
        }
        w.last = now;
        ++w.signals;
        // And the other half of the same scheduler: a waiter this woke that
        // outranks the caller has the core until it stops again, so the
        // caller waits for that before it goes on.
        if (real_time) objc.rtHandOffCond(interpreter, cv);
        ret32(cpu, 0);
        return true;
    }
    }  // and on into case 293
    case 293: {
    if (sym == "_pthread_getschedparam") {
        // Leaving the outputs alone means the caller reads whatever its stack
        // happened to hold, and CRI stores those values in its thread record.
        // What was set, where anything was: SCHED_OTHER at 31 is a thread
        // nobody has asked anything of.
        const uint32_t thread = a.next();
        uint32_t policy = a.next(), param = a.next();
        int32_t has_policy = 1 /* SCHED_OTHER */, has_priority = 31;
        objc.threadSched(thread, &has_policy, &has_priority);
        if (policy) memory.write<uint32_t>(policy, static_cast<uint32_t>(has_policy));
        if (param) memory.write<uint32_t>(param, static_cast<uint32_t>(has_priority));
        ret32(cpu, 0);
        return true;
    }
    }  // and on into case 294
    // Thread attributes and scheduling only matter once there is more than one
    // thread to schedule.
    case 294: {
    // The scheduling ones are kept, because a guest of the single-core era
    // can depend on them for more than speed: a worker at SCHED_FIFO above
    // the thread that wakes it ran until it slept again before that thread
    // went on, and code written on that needs no predicate round its waits.
    // What is done with the numbers is ObjCBridge's; see rtWait there.
    if (sym == "_pthread_setschedparam") {
        const uint32_t thread = a.next();
        const int32_t policy = static_cast<int32_t>(a.next());
        const uint32_t param = a.next();
        // struct sched_param begins with the priority.
        const int32_t priority =
            range(param, 4) ? static_cast<int32_t>(memory.read<uint32_t>(param)) : 31;
        objc.setThreadSched(interpreter, thread, policy, priority);
        ret32(cpu, 0);
        return true;
    }
    if (sym == "_pthread_attr_init" || sym == "_pthread_attr_destroy") {
        sched_attrs_.erase(a.next());
        ret32(cpu, 0);
        return true;
    }
    if (sym == "_pthread_attr_setinheritsched" || sym == "_pthread_attr_setschedparam" ||
        sym == "_pthread_attr_setschedpolicy") {
        const uint32_t attr = a.next(), value = a.next();
        if (attr) {
            SchedAttr& s = sched_attrs_[attr];
            if (sym == "_pthread_attr_setinheritsched") {
                s.inherit = static_cast<int32_t>(value);
            } else if (sym == "_pthread_attr_setschedpolicy") {
                s.policy = static_cast<int32_t>(value);
            } else if (range(value, 4)) {
                s.priority = static_cast<int32_t>(memory.read<uint32_t>(value));
            }
        }
        ret32(cpu, 0);
        return true;
    }
    if (sym == "_pthread_attr_setdetachstate") {
        // Kept, for the one thing it changes here: whether the thread made
        // with it is owed a join, and so whether its pthread_t is kept its
        // own after it ends. See ObjCBridge::GuestThread::joinable.
        const uint32_t attr = a.next(), value = a.next();
        if (attr && (value == 1 || value == 2)) {
            sched_attrs_[attr].detach = static_cast<int32_t>(value);
        }
        ret32(cpu, 0);
        return true;
    }
    // A stack size libpthread would refuse is refused: one that is not a
    // whole number of pages, or under the 8 KB least a 32-bit thread may
    // have, is EINVAL, as an iPhone 5 answered. One it would take is taken
    // and changes nothing, as below.
    if (sym == "_pthread_attr_setstacksize") {
        a.next();
        const uint32_t size = a.next();
        if ((size & 4095) != 0 || size < 8192) return failWith(EINVAL, EINVAL);
        ret32(cpu, 0);
        return true;
    }
    if (sym == "_pthread_attr_setguardsize" || sym == "_pthread_detach" ||
        sym == "_pthread_cancel" || sym == "_pthread_kill" ||
        sym == "_pthread_setcancelstate" || sym == "_pthread_setcanceltype" ||
        sym == "_pthread_attr_setstack" || sym == "_pthread_attr_setstackaddr" ||
        sym == "_pthread_attr_setscope" || sym == "_pthread_condattr_setpshared" ||
        sym == "_pthread_atfork" || sym == "_pthread_testcancel") {
        // Cancellation has no meaning for a thread here, which only ever
        // stops between bridge calls -- where it would have stopped anyway --
        // and a stack size changes nothing it does. (pthread_detach is
        // answered by ObjCBridge before it comes here.)
        //
        // Two of these are accepted for reasons of their own rather than that
        // one. pthread_attr_setstack offers a thread a stack the caller
        // allocated, and a guest thread's stack comes from the pump instead
        // (see ObjCBridge::pumpThreads) -- so it is taken and dropped, which
        // is what setstacksize beside it already does. pthread_atfork
        // registers handlers to run around a fork, and fork is refused
        // outright above, so those handlers are registered against something
        // that will never happen: successfully registering nothing is exactly
        // right.
        ret32(cpu, 0);
        return true;
    }
    }  // and on into case 295
    // The scheduling an attribute was given, read back: what its setters
    // above wrote down, and pthread_attr_init's for one they were never asked
    // about -- SCHED_OTHER, PTHREAD_INHERIT_SCHED (1) -- as a device answers.
    // The scope is PTHREAD_SCOPE_SYSTEM (1), the only one Darwin has.
    case 295: {
    if (sym == "_pthread_attr_getschedpolicy" || sym == "_pthread_attr_getinheritsched" ||
        sym == "_pthread_attr_getscope") {
        const uint32_t attr = a.next();
        uint32_t out = a.next();
        if (!range(out, 4)) return bail(sym.c_str());
        SchedAttr s;
        schedAttr(attr, &s);  // one nobody set keeps SchedAttr's defaults
        memory.write<uint32_t>(out, sym == "_pthread_attr_getschedpolicy"
                                     ? static_cast<uint32_t>(s.policy)
                                     : sym == "_pthread_attr_getinheritsched"
                                           ? static_cast<uint32_t>(s.inherit)
                                           : 1 /* PTHREAD_SCOPE_SYSTEM */);
        ret32(cpu, 0);
        return true;
    }
    }  // and on into case 296
    // A Mach thread port turned back into a pthread_t. The other direction is
    // answered in the ObjC bridge -- pthread_mach_thread_np and pthread_self
    // both give a context id there, because only that side knows which context
    // is running -- so the two are the same number here and this is the
    // identity. Zero stays zero, which is the answer for a port that names no
    // thread.
    case 296: {
    if (sym == "_pthread_from_mach_thread_np") {
        // The thread in the slot the port names. A port that names none is
        // handed back as it came, as every port once was.
        const uint32_t port = a.next();
        const uint32_t pthread = objc.pthreadOfMachPort(port);
        ret32(cpu, pthread ? pthread : port);
        return true;
    }
    }  // and on into case 297
    // A thread's name, which is a label for a debugger and nothing acts on.
    //
    // One per thread, as on a device: setname names the calling thread and
    // getname reads the name of the thread its pthread_t names, which is the
    // ObjC bridge's to say -- only that side knows which context is calling,
    // and what each pthread_t names. Kept to the 63 bytes a device keeps
    // (MAXTHREADNAMESIZE less the terminator). A pthread_t that names no
    // context reads as a thread never named: "", and 0, as every thread read
    // before any name was set. It was one name for the whole process, the
    // last set by anybody, written when the guest's threads took turns on
    // one context and there was no thread to key a name by.
    case 297: {
    if (sym == "_pthread_setname_np" || sym == "_pthread_getname_np") {
        constexpr size_t kNameMax = 63;
        if (sym == "_pthread_setname_np") {
            std::string name = gstr(a.next());
            if (name.size() > kNameMax) name.resize(kNameMax);
            objc.setThreadName(name);
            ret32(cpu, 0);
            return true;
        }
        const uint32_t thread = a.next();
        uint32_t buf = a.next(), len = a.next();
        const size_t cap = std::min<size_t>(len, room(buf));
        if (!cap) return failWith(ERANGE, ERANGE);
        const std::string name = objc.threadName(thread);
        const size_t n = std::min(name.size(), cap - 1);
        memory.writeBytes(buf, name.data(), n);
        memory.write<uint8_t>(buf + static_cast<uint32_t>(n), 0);
        ret32(cpu, 0);
        return true;
    }
    }  // and on into case 298
    // A 64-bit identity for the thread, which a logger puts beside each line.
    // The host's own for the thread this really ran on: it is stable, it is
    // unique among host threads, and it is the only identity in this process
    // that is not made up. Every guest thread has a host thread of its own,
    // so no two of them share it.
    case 298: {
    if (sym == "_pthread_threadid_np") {
        a.next();
        uint32_t out = a.next();
        uint64_t id = 0;
        ::pthread_threadid_np(nullptr, &id);
        if (out) {
            if (!range(out, 8)) return bail(sym.c_str());
            memory.write<uint64_t>(out, id);
        }
        ret32(cpu, 0);
        return true;
    }
    }  // and on into case 299
    // Read back, and answered with what a thread of the guest's actually has
    // rather than with whatever was set: a runtime asks these to size the
    // region it will scan or to decide whether it must join, and both answers
    // are this emulator's to give.
    case 299: {
    if (sym == "_pthread_attr_getdetachstate") {
        const uint32_t attr = a.next();
        uint32_t out = a.next();
        if (!range(out, 4)) return bail(sym.c_str());
        // The state it was set to, and joinable for an attribute nobody set
        // one on.
        const auto set = sched_attrs_.find(attr);
        memory.write<uint32_t>(out, set == sched_attrs_.end()
                                        ? 1 /* PTHREAD_CREATE_JOINABLE */
                                        : static_cast<uint32_t>(set->second.detach));
        ret32(cpu, 0);
        return true;
    }
    }  // and on into case 300
    case 300: {
    if (sym == "_pthread_attr_getstacksize" || sym == "_pthread_attr_getguardsize") {
        a.next();
        uint32_t out = a.next();
        if (!range(out, 4)) return bail(sym.c_str());
        // The size every guest thread is given; see kGuestThreadStackSize.
        memory.write<uint32_t>(out, sym == "_pthread_attr_getstacksize" ? kGuestThreadStackSize : 4096);
        ret32(cpu, 0);
        return true;
    }
    }  // and on into case 301

    // ---- <strhash.h>, a string-keyed table libSystem has carried since NeXT
    //
    // Built in guest memory rather than kept on this side behind a handle, and
    // that is the whole design decision: the table, its buckets and its nodes
    // are three small structs of words and pointers, every one of which the
    // guest is entitled to walk -- hash_search hands back the *node* when it
    // inserts, and the header is public, so a caller may read key, data and
    // next straight out of it. A host table behind a token could not answer
    // that, and this costs nothing but the arithmetic.
    //
    //   hash_table { int size; hash_node **buckets; }        -- 8 bytes
    //   hash_node  { char *key; void *data; hash_node *next; } -- 12
    //
    // What hash_search returns was read off the real one rather than
    // remembered, because it is not what the shape of the call suggests: a
    // lookup that finds the key answers its data, an insert of a key that was
    // not there answers the new node, and an insert over a key that was there
    // answers null after calling the replace function. Measured on this
    // machine against libSystem's own, which is what settled it.
    case 301: {
    if (sym == "_hash_create" || sym == "_hash_search") {
        constexpr uint32_t kHashTable = 8, kHashNode = 12;
        constexpr uint32_t kDefaultBuckets = 97;  // HASH_SZ
        // The bucket count is the guest's to choose and this is not a bound on
        // its choice, it is a bound on what a wrong word can cost: a size read
        // out of uninitialised memory would otherwise ask the heap for gigabytes.
        constexpr uint32_t kMaxBuckets = 1u << 16;
        if (sym == "_hash_create") {
            int32_t want = static_cast<int32_t>(a.next());
            uint32_t size = want <= 0 ? kDefaultBuckets
                                      : std::min<uint32_t>(want, kMaxBuckets);
            uint32_t buckets = heap_.alloc(size * 4);
            uint32_t table = heap_.alloc(kHashTable);
            if (!buckets || !table) { ret32(cpu, 0); return true; }
            memset(memory.host(buckets), 0, size * 4);
            memory.write<uint32_t>(table, size);
            memory.write<uint32_t>(table + 4, buckets);
            ret32(cpu, table);
            return true;
        }
        uint32_t table = a.next();
        uint32_t key_addr = a.next();
        uint32_t datum = a.next();
        a.next();  // the replace function, see below
        if (!table || !range(table, kHashTable)) { ret32(cpu, 0); return true; }
        const uint32_t size = memory.read<uint32_t>(table);
        const uint32_t buckets = memory.read<uint32_t>(table + 4);
        if (!size || size > kMaxBuckets || !range(buckets, static_cast<uint64_t>(size) * 4)) {
            ret32(cpu, 0);
            return true;
        }
        const std::string key = gstr(key_addr);
        uint32_t h = 5381;
        for (unsigned char c : key) h = h * 33u + c;
        const uint32_t slot = buckets + (h % size) * 4;
        // The chain, with a bound on its length for the reason every walk of
        // guest memory here has one: a `next` the guest scribbled on makes a
        // ring, and following it does not end.
        uint32_t node = memory.read<uint32_t>(slot);
        for (uint32_t steps = 0; node && steps < kMaxBuckets; ++steps) {
            if (!range(node, kHashNode)) break;
            if (gstr(memory.read<uint32_t>(node)) == key) {
                if (!datum) {
                    ret32(cpu, memory.read<uint32_t>(node + 4));  // found
                    return true;
                }
                // The replace function is the caller's chance to free the
                // datum being displaced, and it is guest code: calling it from
                // inside a bridge needs the re-entry that lives on the other
                // side (ObjCBridge::callGuest, which is how qsort's comparator
                // is reached). So it is not called, and what the caller would
                // have freed stays allocated -- guest memory, bounded by how
                // often it replaces a key's value, and never the host's.
                memory.write<uint32_t>(node + 4, datum);
                ret32(cpu, 0);
                return true;
            }
            node = memory.read<uint32_t>(node + 8);
        }
        if (!datum) { ret32(cpu, 0); return true; }  // not there, and not asked to add
        // The key is copied, as the real one copies it: the caller is entitled
        // to reuse the buffer it passed, and a table holding that buffer would
        // change its own keys underneath itself.
        uint32_t held = heap_.alloc(static_cast<uint32_t>(key.size()) + 1);
        uint32_t fresh = heap_.alloc(kHashNode);
        if (!held || !fresh) { ret32(cpu, 0); return true; }
        memory.writeBytes(held, key.data(), key.size());
        memory.write<uint8_t>(held + static_cast<uint32_t>(key.size()), 0);
        memory.write<uint32_t>(fresh, held);
        memory.write<uint32_t>(fresh + 4, datum);
        memory.write<uint32_t>(fresh + 8, memory.read<uint32_t>(slot));
        memory.write<uint32_t>(slot, fresh);
        ret32(cpu, fresh);
        return true;
    }
    }  // and on into case 302

    // ---- iconv, over the host's own
    //
    // The conversion tables are libiconv's and there is no reason to have a
    // second set; what has to be done here is the pointer arithmetic, because
    // iconv's in and out arguments are pointers *to* pointers and the pointers
    // they hold are guest addresses. So each is read out of guest memory,
    // bounded by the count beside it, handed to the host as a host pointer,
    // and written back advanced by however far the host moved it.
    case 302: {
    if (sym == "_iconv_open" || sym == "_iconv_close" || sym == "_iconv") {
        auto iconvFor = [&](uint32_t h) -> iconv_t {
            uint32_t i = h - kIconvBase;
            return i < iconvs().size() ? iconvs()[i] : nullptr;
        };
        static auto open_fn =
            (iconv_t(*)(const char*, const char*))iconvEntry("iconv_open");
        static auto close_fn = (int (*)(iconv_t))iconvEntry("iconv_close");
        static auto convert_fn =
            (size_t(*)(iconv_t, char**, size_t*, char**, size_t*))iconvEntry("iconv");
        // Where iOS 9's libiconv (GNU's, 1.11) answered otherwise than the
        // host's, measured on the iPhone 5 (fw.encodings.iconv.*):
        //
        //  - it has no WINDOWS-31J and no CP51932: iconv_open is EINVAL.
        //  - its CP932 reads the six codes of row 1 where Shift_JIS and
        //    Microsoft's table part as JIS X 0208 has them, as its Shift_JIS
        //    does and the host's still does: 0x8160 is U+301C WAVE DASH and
        //    not U+FF5E, 0x817C U+2212 and not U+FF0D, 0x8191 U+00A2 and not
        //    U+FFE0, with 0x8161, 0x8192 and 0x81CA beside them. And it
        //    writes those six characters as those codes, where the host's
        //    refuses them: a Japanese line with a wave dash in it did not
        //    convert at all.
        //  - its EUC-JP writes U+FF5E FULLWIDTH TILDE as JIS X 0212's
        //    0x8FA2B7, which the host's refuses.
        //
        // So a conversion from UTF-8 to CP932 or EUC-JP writes what the host
        // refused itself where it is one of those characters, and one from
        // CP932 to UTF-8 reads the six codes itself and hands the host the
        // rest. Any other pair of encodings is the host's alone.
        enum : int { kEraNone = 0, kEraToCP932, kEraFromCP932, kEraToEUCJP };
        static std::mutex era_mutex;
        static std::map<iconv_t, int> era_kinds;
        static const struct {
            uint16_t code;
            uint32_t ucs;
            const char* utf8;
        } kCP932Row1[] = {
            {0x8160, 0x301C, "\xE3\x80\x9C"}, {0x8161, 0x2016, "\xE2\x80\x96"},
            {0x817C, 0x2212, "\xE2\x88\x92"}, {0x8191, 0x00A2, "\xC2\xA2"},
            {0x8192, 0x00A3, "\xC2\xA3"},     {0x81CA, 0x00AC, "\xC2\xAC"},
        };
        // A name as iconv compares it: no "//TRANSLIT" or "//IGNORE", any case.
        auto canonical = [](std::string n) {
            if (size_t cut = n.find("//"); cut != std::string::npos) n.resize(cut);
            for (char& c : n) c = static_cast<char>(toupper(static_cast<unsigned char>(c)));
            return n;
        };
        if (sym == "_iconv_open") {
            std::string to = gstr(a.next()), from = gstr(a.next());
            if (!open_fn) return fail(EINVAL);
            const std::string to_n = canonical(to), from_n = canonical(from);
            if (to_n == "WINDOWS-31J" || from_n == "WINDOWS-31J" || to_n == "CP51932" ||
                from_n == "CP51932")
                return fail(EINVAL);
            iconv_t cd = open_fn(to.c_str(), from.c_str());
            // (iconv_t)-1 is the failure, and it is -1 on the guest's side too
            // because that is what its own header compares against.
            if (cd == (iconv_t)-1) return fail(errno);
            const bool from_utf8 = from_n == "UTF-8" || from_n == "UTF8";
            const int kind = from_utf8 && to_n == "CP932" ? kEraToCP932
                             : from_n == "CP932" && (to_n == "UTF-8" || to_n == "UTF8")
                                 ? kEraFromCP932
                             : from_utf8 && (to_n == "EUC-JP" || to_n == "EUCJP") ? kEraToEUCJP
                                                                                  : kEraNone;
            {
                std::lock_guard<std::mutex> held(era_mutex);
                if (kind) era_kinds[cd] = kind;
                else era_kinds.erase(cd);
            }
            iconvs().push_back(cd);
            ret32(cpu, kIconvBase + static_cast<uint32_t>(iconvs().size()) - 1);
            return true;
        }
        const uint32_t handle = a.next();
        iconv_t cd = iconvFor(handle);
        if (!cd) return fail(EBADF);
        if (sym == "_iconv_close") {
            iconvs()[handle - kIconvBase] = nullptr;
            {
                std::lock_guard<std::mutex> held(era_mutex);
                era_kinds.erase(cd);
            }
            ret32(cpu, static_cast<uint32_t>(close_fn ? close_fn(cd) : -1));
            return true;
        }
        if (!convert_fn) return fail(EINVAL);
        const uint32_t inpp = a.next(), inleftp = a.next();
        const uint32_t outpp = a.next(), outleftp = a.next();
        uint32_t inp = 0, outp = 0;
        size_t inleft = 0, outleft = 0;
        if (inpp) {
            if (!range(inpp, 4) || (inleftp && !range(inleftp, 4))) return bail(sym.c_str());
            inp = memory.read<uint32_t>(inpp);
            inleft = inleftp ? memory.read<uint32_t>(inleftp) : 0;
            if (inp && inleft && !range(inp, inleft)) return bail(sym.c_str());
        }
        if (outpp) {
            if (!range(outpp, 4) || (outleftp && !range(outleftp, 4))) return bail(sym.c_str());
            outp = memory.read<uint32_t>(outpp);
            outleft = outleftp ? memory.read<uint32_t>(outleftp) : 0;
            if (outp && outleft && !range(outp, outleft)) return bail(sym.c_str());
        }
        char* in_at = inp ? reinterpret_cast<char*>(memory.host(inp)) : nullptr;
        char* out_at = outp ? reinterpret_cast<char*>(memory.host(outp)) : nullptr;
        char* const in_was = in_at;
        char* const out_was = out_at;
        int era = kEraNone;
        {
            std::lock_guard<std::mutex> held(era_mutex);
            auto it = era_kinds.find(cd);
            if (it != era_kinds.end()) era = it->second;
        }
        // The characters iOS 9's tables write that the host's refuse: each
        // time the host stops at one with EILSEQ, it is written here and the
        // host goes on after it. Counted as no irreversible conversion, as
        // the device counted them (0 for the whole line).
        auto era_encode = [&]() -> size_t {
            size_t total = 0;
            for (;;) {
                const size_t r = convert_fn(cd, &in_at, &inleft, &out_at, &outleft);
                if (r != static_cast<size_t>(-1)) return total + r;
                if (errno != EILSEQ) return r;
                const uint8_t* p = reinterpret_cast<const uint8_t*>(in_at);
                uint32_t ucs = 0;
                size_t len = 0;
                if (inleft >= 2 && (p[0] & 0xE0) == 0xC0) {
                    ucs = ((p[0] & 0x1Fu) << 6) | (p[1] & 0x3Fu);
                    len = 2;
                } else if (inleft >= 3 && (p[0] & 0xF0) == 0xE0) {
                    ucs = ((p[0] & 0x0Fu) << 12) | ((p[1] & 0x3Fu) << 6) | (p[2] & 0x3Fu);
                    len = 3;
                }
                uint8_t bytes[3];
                size_t n = 0;
                if (era == kEraToCP932) {
                    for (const auto& c : kCP932Row1) {
                        if (c.ucs != ucs) continue;
                        bytes[0] = static_cast<uint8_t>(c.code >> 8);
                        bytes[1] = static_cast<uint8_t>(c.code);
                        n = 2;
                    }
                } else if (ucs == 0xFF5E) {
                    bytes[0] = 0x8F, bytes[1] = 0xA2, bytes[2] = 0xB7;
                    n = 3;
                }
                if (!len || !n) {
                    errno = EILSEQ;
                    return r;
                }
                if (outleft < n) {
                    errno = E2BIG;
                    return r;
                }
                memcpy(out_at, bytes, n);
                out_at += n;
                outleft -= n;
                in_at += len;
                inleft -= len;
            }
        };
        // CP932 read by the host a run at a time, between the six codes of
        // row 1, which are written here as JIS X 0208 has them. A run ends
        // only between characters -- a lead byte takes the byte after it --
        // so the host never sees half of one it would otherwise have had.
        auto era_decode = [&]() -> size_t {
            size_t total = 0;
            while (inleft) {
                const uint8_t* p = reinterpret_cast<const uint8_t*>(in_at);
                size_t at = 0;
                int which = -1;
                while (at < inleft && which < 0) {
                    const uint8_t b = p[at];
                    const bool lead = (b >= 0x81 && b <= 0x9F) || (b >= 0xE0 && b <= 0xFC);
                    if (lead && at + 1 < inleft) {
                        const uint16_t pair = static_cast<uint16_t>((b << 8) | p[at + 1]);
                        for (size_t k = 0; k < sizeof kCP932Row1 / sizeof kCP932Row1[0]; ++k)
                            if (kCP932Row1[k].code == pair) which = static_cast<int>(k);
                        if (which < 0) at += 2;
                    } else {
                        at += lead ? 2 : 1;
                    }
                }
                if (at) {
                    char* const before = in_at;
                    size_t run = std::min(at, inleft);
                    const size_t r = convert_fn(cd, &in_at, &run, &out_at, &outleft);
                    inleft -= static_cast<size_t>(in_at - before);
                    if (r == static_cast<size_t>(-1)) return r;
                    total += r;
                }
                if (which < 0) break;
                const char* utf8 = kCP932Row1[which].utf8;
                const size_t n = strlen(utf8);
                if (outleft < n) {
                    errno = E2BIG;
                    return static_cast<size_t>(-1);
                }
                memcpy(out_at, utf8, n);
                out_at += n;
                outleft -= n;
                in_at += 2;
                inleft -= 2;
            }
            return total;
        };
        // A null input is not an empty one: it asks the conversion to reset
        // its state and, if there is an output buffer, to write whatever
        // closing sequence the encoding needs. Passing an empty buffer instead
        // would leave a stateful encoding unterminated.
        const size_t rc = era && inp && in_at && outp && out_at
                              ? (era == kEraFromCP932 ? era_decode() : era_encode())
                              : convert_fn(cd, inp ? &in_at : nullptr, inp ? &inleft : nullptr,
                                           outp ? &out_at : nullptr, outp ? &outleft : nullptr);
        if (inp) {
            memory.write<uint32_t>(inpp, inp + static_cast<uint32_t>(in_at - in_was));
            if (inleftp) memory.write<uint32_t>(inleftp, static_cast<uint32_t>(inleft));
        }
        if (outp) {
            memory.write<uint32_t>(outpp, outp + static_cast<uint32_t>(out_at - out_was));
            if (outleftp) memory.write<uint32_t>(outleftp, static_cast<uint32_t>(outleft));
        }
        // The counts are written back even when the conversion stopped, which
        // is what its caller reads to find out where: E2BIG with the buffers
        // moved is "give me more room and call again".
        if (rc == static_cast<size_t>(-1)) return fail(errno);
        ret32(cpu, static_cast<uint32_t>(rc));
        return true;
    }
    }  // and on into case 303

    // ---- POSIX regular expressions
    //
    // The compiled form is the host's and cannot cross -- a struct re_guts is
    // a graph of host pointers -- so it stays here behind a handle, and the
    // handle is written into the guest's own regex_t where the pointer to it
    // would have gone. The rest of that struct is filled in honestly: re_nsub
    // is what the caller sizes its match array from.
    //
    // regmatch_t is the one struct in this file that needs no translation at
    // all: regoff_t is an off_t, which is eight bytes on both sides, so a
    // match array is the same sixteen bytes per entry either way.
    case 303: {
    if (sym == "_regcomp" || sym == "_regexec" || sym == "_regfree" ||
        sym == "_regerror") {
        constexpr uint32_t kRegexNsub = 4, kRegexHandle = 12;
        constexpr uint32_t kRegInvarg = 16;  // REG_INVARG
        auto regexFor = [&](uint32_t preg) -> regex_t* {
            if (!preg || !range(preg, 16)) return nullptr;
            uint32_t i = memory.read<uint32_t>(preg + kRegexHandle) - kRegexBase;
            return i < regexes().size() ? regexes()[i] : nullptr;
        };
        if (sym == "_regcomp") {
            uint32_t preg = a.next();
            std::string pattern = guestText(memory, a.next(), 1u << 16);
            int cflags = static_cast<int32_t>(a.next());
            if (!preg || !range(preg, 16)) { ret32(cpu, kRegInvarg); return true; }
            auto* compiled = new regex_t{};
            int rc = ::regcomp(compiled, pattern.c_str(), cflags);
            if (rc != 0) {
                // No regfree here. A regcomp that failed has already given
                // back whatever it built, and freeing it again is the one
                // thing POSIX says not to do with it.
                delete compiled;
                ret32(cpu, static_cast<uint32_t>(rc));
                return true;
            }
            regexes().push_back(compiled);
            memory.write<uint32_t>(preg, 0);  // re_magic, which nothing here reads
            memory.write<uint32_t>(preg + kRegexNsub,
                                static_cast<uint32_t>(compiled->re_nsub));
            memory.write<uint32_t>(preg + 8, 0);  // re_endp, REG_PEND being unusable here
            memory.write<uint32_t>(preg + kRegexHandle,
                                kRegexBase + static_cast<uint32_t>(regexes().size()) - 1);
            ret32(cpu, 0);
            return true;
        }
        if (sym == "_regfree") {
            uint32_t preg = a.next();
            if (regex_t* compiled = regexFor(preg)) {
                const uint32_t i = memory.read<uint32_t>(preg + kRegexHandle) - kRegexBase;
                ::regfree(compiled);
                delete compiled;
                regexes()[i] = nullptr;
                memory.write<uint32_t>(preg + kRegexHandle, 0);
            }
            return true;
        }
        if (sym == "_regerror") {
            int code = static_cast<int32_t>(a.next());
            regex_t* compiled = regexFor(a.next());
            uint32_t buf = a.next(), len = a.next();
            char text[256] = {};
            const size_t need = ::regerror(code, compiled, text, sizeof text);
            if (buf && len) {
                const size_t cap = std::min<size_t>(len, room(buf));
                if (cap) {
                    const size_t n = std::min(cap - 1, strnlen(text, sizeof text - 1));
                    memory.writeBytes(buf, text, n);
                    memory.write<uint8_t>(buf + static_cast<uint32_t>(n), 0);
                }
            }
            ret32(cpu, static_cast<uint32_t>(need));
            return true;
        }
        regex_t* compiled = regexFor(a.next());
        uint32_t text_addr = a.next();
        uint32_t nmatch = a.next(), pmatch = a.next();
        int eflags = static_cast<int32_t>(a.next());
        if (!compiled) { ret32(cpu, kRegInvarg); return true; }
        std::string text = guestText(memory, text_addr, 1u << 20);
        constexpr uint32_t kMaxMatches = 1024;
        if (nmatch > kMaxMatches) nmatch = kMaxMatches;
        std::vector<regmatch_t> matches(nmatch ? nmatch : 1);
        const int rc = ::regexec(compiled, text.c_str(), nmatch,
                                 nmatch ? matches.data() : nullptr, eflags);
        if (rc == 0 && nmatch) {
            if (!range(pmatch, static_cast<uint64_t>(nmatch) * 16)) return bail(sym.c_str());
            for (uint32_t i = 0; i < nmatch; ++i) {
                memory.write<uint64_t>(pmatch + i * 16,
                                    static_cast<uint64_t>(matches[i].rm_so));
                memory.write<uint64_t>(pmatch + i * 16 + 8,
                                    static_cast<uint64_t>(matches[i].rm_eo));
            }
        }
        // The error numbers travel as themselves: REG_NOMATCH and the rest are
        // the same values in the guest's own regex.h as in this host's,
        // because both are the same BSD header.
        ret32(cpu, static_cast<uint32_t>(rc));
        return true;
    }
    }  // and on into case 304

    // ---- the account and protocol databases
    //
    // A sandboxed app of this era gets exactly one user out of getpwuid: its
    // own, which on a phone is `mobile`, uid and gid 501, whose home is the
    // container the app writes into. That is what is answered here.
    //
    // It used to be the host's own answer, passed through on the grounds that
    // the host's user *was* that user. On a phone it nearly is; on the Mac,
    // where the simulator runs and where six of the staged apps ask, it is the
    // person's login account -- so a guest asking who it was got their account
    // name, and a guest asking where to write was sent to /Users/<them> rather
    // than into its own container. getuid has answered mobile's 501 since long
    // before this, and pw_dir has to agree with HOME; see
    // ObjCBridge::guestEnvironment, which answers the same directory.
    //
    // The macOS harness, which has no container to name, keeps the host's
    // answer: there is no guest home to put in pw_dir there, and a made-up one
    // would send a file somewhere nothing could find it.
    //
    // The struct is the work either way: struct passwd is five pointers and
    // two four-byte times over there and the same fields at eight bytes each
    // here, so it is written field by field, and the strings go into the
    // caller's own buffer where the real one puts them.
    case 304: {
    if (sym == "_getpwnam_r" || sym == "_getpwuid_r" || sym == "_getgrnam_r" ||
        sym == "_getgrgid_r" || sym == "_getpwnam" || sym == "_getpwuid" ||
        sym == "_getgrnam" || sym == "_getgrgid") {
        const bool reentrant = sym.size() > 2 && sym.compare(sym.size() - 2, 2, "_r") == 0;
        const bool by_name = sym.compare(0, 9, "_getpwnam") == 0 ||
                             sym.compare(0, 9, "_getgrnam") == 0;
        const bool user = sym.compare(0, 6, "_getpw") == 0;
        std::string name;
        uint32_t id = 0;
        if (by_name) name = gstr(a.next());
        else id = a.next();
        uint32_t out, buf, buflen, result;
        if (reentrant) {
            out = a.next(), buf = a.next(), buflen = a.next(), result = a.next();
        } else {
            // The forms that hand out storage of their own, which the next
            // call overwrites: one cell for each kind, holding the struct, the
            // result word and the strings, laid out as the _r form would lay
            // them in a caller's buffer.
            constexpr uint32_t kCell = 64 + 2048;
            uint32_t& cell = user ? passwd_cell_ : group_cell_;
            if (!cell) cell = heap_.alloc(kCell);
            if (!cell) return failWith(ENOMEM, 0);
            out = cell, result = cell + 48, buf = cell + 64, buflen = 2048;
        }
        // The _r forms answer an error number and say "none" with a null
        // result; the others answer the struct or null.
        auto answer = [&](uint32_t rc) {
            ret32(cpu, reentrant ? rc : (rc == 0 ? memory.read<uint32_t>(result) : 0));
            return true;
        };
        if (!result || !range(result, 4)) return bail(sym.c_str());
        memory.write<uint32_t>(result, 0);  // not found, until it is
        struct passwd pw {}, *pwp = nullptr;
        struct group gr {}, *grp = nullptr;
        std::vector<char> scratch(4096);
        int rc = 0;
        // Held here rather than in the branch: pw_dir points into it and the
        // guest's copy is not taken until forty lines below.
        const std::string home = objc.guestHome();
        static char kUser[] = "mobile", kStar[] = "*", kEmpty[] = "",
                    kShell[] = "/bin/sh";
        char* members[1] = {nullptr};
        if (!home.empty()) {
            // The one account there is, matched however it was asked for.
            const bool mine = by_name ? name == kUser : id == 501;
            if (mine && user) {
                pw.pw_name = kUser;
                pw.pw_passwd = kStar;
                pw.pw_uid = 501;
                pw.pw_gid = 501;
                pw.pw_class = kEmpty;
                pw.pw_gecos = kUser;
                pw.pw_dir = const_cast<char*>(home.c_str());
                pw.pw_shell = kShell;
                pwp = &pw;
            } else if (mine) {
                gr.gr_name = kUser;
                gr.gr_passwd = kStar;
                gr.gr_gid = 501;
                gr.gr_mem = members;
                grp = &gr;
            }
        } else if (user) {
            rc = by_name ? ::getpwnam_r(name.c_str(), &pw, scratch.data(), scratch.size(), &pwp)
                         : ::getpwuid_r(static_cast<uid_t>(id), &pw, scratch.data(),
                                        scratch.size(), &pwp);
        } else {
            rc = by_name ? ::getgrnam_r(name.c_str(), &gr, scratch.data(), scratch.size(), &grp)
                         : ::getgrgid_r(static_cast<gid_t>(id), &gr, scratch.data(),
                                        scratch.size(), &grp);
        }
        if (rc != 0) return answer(static_cast<uint32_t>(rc));
        if (!(user ? pwp != nullptr : grp != nullptr)) return answer(0);
        // Everything the guest is given lives in the buffer it supplied, which
        // is the contract: the caller frees nothing and the strings die when
        // its buffer does. A buffer too small is ERANGE, which is the answer
        // its caller retries on with a bigger one.
        uint32_t at = buf, end = buf + buflen;
        auto put = [&](const char* s) -> uint32_t {
            if (!s) return 0;
            const uint32_t n = static_cast<uint32_t>(strlen(s)) + 1;
            if (at + n > end || !range(at, n)) return UINT32_MAX;
            const uint32_t where = at;
            memory.writeBytes(at, s, n);
            at += n;
            return where;
        };
        constexpr uint32_t kPasswdSize = 40, kGroupSize = 16;
        if (!range(out, user ? kPasswdSize : kGroupSize)) return bail(sym.c_str());
        if (user) {
            const uint32_t f[4] = {put(pw.pw_name), put(pw.pw_passwd), put(pw.pw_class),
                                   put(pw.pw_gecos)};
            const uint32_t dir = put(pw.pw_dir), shell = put(pw.pw_shell);
            for (uint32_t v : {f[0], f[1], f[2], f[3], dir, shell}) {
                if (v == UINT32_MAX) return answer(ERANGE);
            }
            memory.write<uint32_t>(out, f[0]);
            memory.write<uint32_t>(out + 4, f[1]);
            memory.write<uint32_t>(out + 8, pw.pw_uid);
            memory.write<uint32_t>(out + 12, pw.pw_gid);
            memory.write<uint32_t>(out + 16, static_cast<uint32_t>(pw.pw_change));
            memory.write<uint32_t>(out + 20, f[2]);
            memory.write<uint32_t>(out + 24, f[3]);
            memory.write<uint32_t>(out + 28, dir);
            memory.write<uint32_t>(out + 32, shell);
            memory.write<uint32_t>(out + 36, static_cast<uint32_t>(pw.pw_expire));
        } else {
            const uint32_t gname = put(gr.gr_name), gpass = put(gr.gr_passwd);
            if (gname == UINT32_MAX || gpass == UINT32_MAX) return answer(ERANGE);
            // The member list is a vector of pointers, which has to be built
            // in the guest's buffer too: the strings first, then the array of
            // their addresses, then the null that ends it.
            std::vector<uint32_t> members;
            for (char** m = gr.gr_mem; m && *m; ++m) {
                const uint32_t where = put(*m);
                if (where == UINT32_MAX) return answer(ERANGE);
                members.push_back(where);
            }
            at = (at + 3) & ~3u;
            const uint32_t vec = at;
            const uint32_t bytes = static_cast<uint32_t>(members.size() + 1) * 4;
            if (vec + bytes > end || !range(vec, bytes)) return answer(ERANGE);
            for (size_t i = 0; i < members.size(); ++i)
                memory.write<uint32_t>(vec + static_cast<uint32_t>(i) * 4, members[i]);
            memory.write<uint32_t>(vec + static_cast<uint32_t>(members.size()) * 4, 0);
            memory.write<uint32_t>(out, gname);
            memory.write<uint32_t>(out + 4, gpass);
            memory.write<uint32_t>(out + 8, gr.gr_gid);
            memory.write<uint32_t>(out + 12, vec);
        }
        memory.write<uint32_t>(result, out);
        return answer(0);
    }
    }  // and on into case 305
    // The protocol numbers, which are a fixed table on every system that has
    // one. Built once per name into a cell of its own and never taken back:
    // the real one hands out storage the next call overwrites, and a caller
    // that keeps two of these at once is better served by two that stay valid
    // than by the promise it was given.
    case 305: {
    if (sym == "_getprotobyname" || sym == "_getprotobynumber") {
        struct protoent* p = nullptr;
        std::string name;
        if (sym == "_getprotobyname") {
            name = gstr(a.next());
            p = ::getprotobyname(name.c_str());
        } else {
            p = ::getprotobynumber(static_cast<int32_t>(a.next()));
        }
        if (!p || !p->p_name) { ret32(cpu, 0); return true; }
        auto& cell = string_cells_["\1protoent " + std::string(p->p_name)];
        if (!cell) {
            // struct protoent, 32-bit: the name, the alias vector, and the
            // number. The aliases are dropped -- an empty vector rather than
            // the real one, because nothing asks a protocol for its other
            // names and the vector would have to be built and kept as well.
            constexpr uint32_t kProtoent = 12;
            const uint32_t n = static_cast<uint32_t>(strlen(p->p_name)) + 1;
            uint32_t block = heap_.alloc(kProtoent + 4 + n);
            if (!block) { ret32(cpu, 0); return true; }
            const uint32_t aliases = block + kProtoent;
            const uint32_t text = aliases + 4;
            memory.write<uint32_t>(aliases, 0);
            memory.writeBytes(text, p->p_name, n);
            memory.write<uint32_t>(block, text);
            memory.write<uint32_t>(block + 4, aliases);
            memory.write<uint32_t>(block + 8, static_cast<uint32_t>(p->p_proto));
            cell = block;
        }
        ret32(cpu, cell);
        return true;
    }
    }  // and on into case 306
    // ICU's UTF-8 decoder, which is not a call the guest chose to make: U8_NEXT
    // is a macro that handles the one-byte case inline and calls this for
    // everything else. So an unbridged one does not stop a library, it stops
    // whatever loop was walking a string the moment it met a character outside
    // ASCII -- which for a Japanese app is the first one.
    //
    // Reached by name through the host's own ICU rather than reimplemented:
    // the rules for what is a well-formed sequence and what a malformed one
    // decodes to are ICU's, and a second opinion about them would differ from
    // the guest's own U8_NEXT in exactly the cases that matter.
    case 306: {
