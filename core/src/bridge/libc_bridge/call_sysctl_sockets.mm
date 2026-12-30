// Part of core/src/bridge/libc_bridge.mm: LibcBridge::call: sysctl, interfaces and sockets.
    // Every leaf sysctl answers, by the name and the numbers a device knows it
    // by, and the shape the kernel hands it out in. The values describe the
    // device the guest is told about rather than the machine this is really
    // running on -- an app that reads "iPhone6,1" and then sixteen cores and
    // thirty-two gigabytes has been told something no device has ever been --
    // and each is what an iPhone 5 on iOS 9.0.2 answered (tools/devprobe,
    // os_machine.m), the machine's names and the system's version excepted:
    // those are the ones the guest is told (guestBoardFor, guestReleaseFor).
    //
    // The shapes, as XNU's sysctl handlers give them:
    //   Int      four bytes.
    //   Quad     a 64-bit number by sysctl_io_number, which hands it to a
    //            buffer of exactly four bytes as the int, when it fits one,
    //            and refuses with ERANGE when it does not. Code of the 32-bit
    //            years reads hw.memsize into an int and does not look at what
    //            the call returned.
    //   Raw64    a 64-bit number sysctl_hw_generic copies whole whatever the
    //            buffer: hw.cachelinesize and the cache sizes, by name. Their
    //            numbered twins (HW_CACHELINE, ...) are ints.
    //   Text     a string and its terminator.
    //   Cut      a string cut to the buffer and terminated: the host name.
    //   Bytes    a structure.
    //   Invalid  a leaf that is there and answers EINVAL: the A6 has no L3.
    enum class SysOut : uint8_t { Int, Quad, Raw64, Text, Cut, Bytes, Invalid };
    // The leaves, by name and by number. The numbers <sys/sysctl.h> fixes are
    // those; a leaf the kernel numbers as it registers it (OID_AUTO, from 100)
    // has the number the device gave it where one was read -- hw.cputype is
    // {6, 106}, hw.cpusubtype {6, 107}, hw.cpufamily {6, 109}, hw.optional.neon
    // {6, 121, 104} -- and otherwise one of this table's own, unique in its
    // node, so that sysctlnametomib and sysctl agree with each other. A name
    // ending "#int" is a leaf only a number reaches: hw.pagesize is eight bytes
    // by name and four as {CTL_HW, HW_PAGESIZE}, and hw.availcpu has no name
    // on a device at all.
    struct SysLeaf {
        const char* name;
        uint8_t depth;
        uint32_t oid[3];
        bool by_name;
    };
    static const SysLeaf kSysLeaves[] = {
        {"hw.machine", 2, {CTL_HW, HW_MACHINE}, true},
        {"hw.model", 2, {CTL_HW, HW_MODEL}, true},
        {"hw.ncpu", 2, {CTL_HW, HW_NCPU}, true},
        {"hw.byteorder", 2, {CTL_HW, HW_BYTEORDER}, true},
        {"hw.physmem", 2, {CTL_HW, HW_PHYSMEM}, true},
        {"hw.usermem", 2, {CTL_HW, HW_USERMEM}, true},
        {"hw.pagesize#int", 2, {CTL_HW, HW_PAGESIZE}, false},
        {"hw.epoch", 2, {CTL_HW, HW_EPOCH}, true},
        {"hw.vectorunit", 2, {CTL_HW, HW_VECTORUNIT}, true},
        {"hw.cachelinesize#int", 2, {CTL_HW, HW_CACHELINE}, false},
        {"hw.l1icachesize#int", 2, {CTL_HW, HW_L1ICACHESIZE}, false},
        {"hw.l1dcachesize#int", 2, {CTL_HW, HW_L1DCACHESIZE}, false},
        {"hw.l2cachesize#int", 2, {CTL_HW, HW_L2CACHESIZE}, false},
        {"hw.l3cachesize#int", 2, {CTL_HW, HW_L3CACHESIZE}, false},
        {"hw.tbfrequency#int", 2, {CTL_HW, HW_TB_FREQ}, false},
        {"hw.memsize", 2, {CTL_HW, HW_MEMSIZE}, true},
        {"hw.availcpu#int", 2, {CTL_HW, HW_AVAILCPU}, false},
        {"hw.activecpu", 2, {CTL_HW, 100}, true},
        {"hw.physicalcpu", 2, {CTL_HW, 101}, true},
        {"hw.physicalcpu_max", 2, {CTL_HW, 102}, true},
        {"hw.logicalcpu", 2, {CTL_HW, 103}, true},
        {"hw.logicalcpu_max", 2, {CTL_HW, 104}, true},
        {"hw.packages", 2, {CTL_HW, 105}, true},
        {"hw.cputype", 2, {CTL_HW, 106}, true},
        {"hw.cpusubtype", 2, {CTL_HW, 107}, true},
        {"hw.cpu64bit_capable", 2, {CTL_HW, 108}, true},
        {"hw.cpufamily", 2, {CTL_HW, 109}, true},
        {"hw.pagesize", 2, {CTL_HW, 110}, true},
        {"hw.cachelinesize", 2, {CTL_HW, 111}, true},
        {"hw.l1icachesize", 2, {CTL_HW, 112}, true},
        {"hw.l1dcachesize", 2, {CTL_HW, 113}, true},
        {"hw.l2cachesize", 2, {CTL_HW, 114}, true},
        {"hw.l3cachesize", 2, {CTL_HW, 115}, true},
        {"hw.tbfrequency", 2, {CTL_HW, 116}, true},
        {"hw.targettype", 2, {CTL_HW, 117}, true},
        {"hw.cpufrequency", 2, {CTL_HW, 118}, true},
        {"hw.cpufrequency_max", 2, {CTL_HW, 119}, true},
        {"hw.optional.floatingpoint", 3, {CTL_HW, 121, 100}, true},
        {"hw.optional.watchpoint", 3, {CTL_HW, 121, 101}, true},
        {"hw.optional.breakpoint", 3, {CTL_HW, 121, 102}, true},
        {"hw.optional.neon", 3, {CTL_HW, 121, 104}, true},
        {"hw.optional.neon_hpfp", 3, {CTL_HW, 121, 105}, true},
        {"kern.ostype", 2, {CTL_KERN, KERN_OSTYPE}, true},
        {"kern.osrelease", 2, {CTL_KERN, KERN_OSRELEASE}, true},
        {"kern.osrevision", 2, {CTL_KERN, KERN_OSREV}, true},
        {"kern.version", 2, {CTL_KERN, KERN_VERSION}, true},
        {"kern.maxproc", 2, {CTL_KERN, KERN_MAXPROC}, true},
        {"kern.maxfiles", 2, {CTL_KERN, KERN_MAXFILES}, true},
        {"kern.argmax", 2, {CTL_KERN, KERN_ARGMAX}, true},
        {"kern.securelevel", 2, {CTL_KERN, KERN_SECURELVL}, true},
        {"kern.hostname", 2, {CTL_KERN, KERN_HOSTNAME}, true},
        {"kern.clockrate", 2, {CTL_KERN, KERN_CLOCKRATE}, true},
        {"kern.posix1version", 2, {CTL_KERN, KERN_POSIX1}, true},
        {"kern.ngroups", 2, {CTL_KERN, KERN_NGROUPS}, true},
        {"kern.job_control", 2, {CTL_KERN, KERN_JOB_CONTROL}, true},
        {"kern.saved_ids", 2, {CTL_KERN, KERN_SAVED_IDS}, true},
        {"kern.boottime", 2, {CTL_KERN, KERN_BOOTTIME}, true},
        {"kern.maxfilesperproc", 2, {CTL_KERN, KERN_MAXFILESPERPROC}, true},
        {"kern.maxprocperuid", 2, {CTL_KERN, KERN_MAXPROCPERUID}, true},
        {"kern.usrstack", 2, {CTL_KERN, KERN_USRSTACK32}, true},
        {"kern.usrstack64", 2, {CTL_KERN, KERN_USRSTACK64}, true},
        {"kern.osversion", 2, {CTL_KERN, KERN_OSVERSION}, true},
        {"kern.stack_size", 2, {CTL_KERN, 100}, true},
        {"kern.stack_depth_max", 2, {CTL_KERN, 101}, true},
    };
    // And the nodes above them, which sysctlnametomib names and sysctl itself
    // answers with ENOENT, as a device does for "hw".
    static const SysLeaf kSysNodes[] = {
        {"hw", 1, {CTL_HW}, true},
        {"kern", 1, {CTL_KERN}, true},
        {"hw.optional", 2, {CTL_HW, 121}, true},
        {"kern.proc", 2, {CTL_KERN, KERN_PROC}, true},
        {"kern.proc.pid", 3, {CTL_KERN, KERN_PROC, KERN_PROC_PID}, true},
    };
    auto leafNamed = [](const std::string& name) -> const SysLeaf* {
        for (const SysLeaf& l : kSysLeaves)
            if (l.by_name && name == l.name) return &l;
        return nullptr;
    };
    // The numbers past the leaf's own are the caller's business (kern.proc.pid
    // is a node with the pid after it) and are not looked at here.
    auto leafNumbered = [](const uint32_t* mib, uint32_t depth) -> const SysLeaf* {
        for (const SysLeaf& l : kSysLeaves) {
            if (l.depth != depth) continue;
            bool same = true;
            for (uint32_t i = 0; i < depth; ++i) same = same && mib[i] == l.oid[i];
            if (same) return &l;
        }
        return nullptr;
    };
    // A leaf's value and shape. The names are kSysLeaves'.
    auto leafValue = [&](const std::string& name, std::string* out, SysOut* shape) -> bool {
        auto word = [&](uint32_t v) {
            out->assign(reinterpret_cast<const char*>(&v), 4);
            *shape = SysOut::Int;
            return true;
        };
        auto quad = [&](uint64_t v, SysOut s) {
            out->assign(reinterpret_cast<const char*>(&v), 8);
            *shape = s;
            return true;
        };
        auto text = [&](const char* v, SysOut s) {
            out->assign(v, strlen(v) + 1);
            *shape = s;
            return true;
        };
        static const struct {
            const char* name;
            uint32_t value;
        } kWords[] = {
            {"hw.ncpu", kGuestCpuCount},
            {"hw.activecpu", kGuestCpuCount},
            {"hw.availcpu#int", kGuestCpuCount},
            {"hw.physicalcpu", kGuestCpuCount},
            {"hw.physicalcpu_max", kGuestCpuCount},
            {"hw.logicalcpu", kGuestCpuCount},
            {"hw.logicalcpu_max", kGuestCpuCount},
            {"hw.packages", 1},
            {"hw.byteorder", 1234},
            {"hw.physmem", static_cast<uint32_t>(kGuestMemoryBytes)},
            {"hw.usermem", kGuestUserMemoryBytes},
            {"hw.pagesize#int", 4096},
            {"hw.cachelinesize#int", kGuestCacheLineBytes},
            {"hw.l1icachesize#int", kGuestL1CacheBytes},
            {"hw.l1dcachesize#int", kGuestL1CacheBytes},
            {"hw.l2cachesize#int", kGuestL2CacheBytes},
            {"hw.tbfrequency#int", static_cast<uint32_t>(kGuestTimebaseHz)},
            {"hw.cputype", kGuestCpuType},
            {"hw.cpusubtype", kGuestCpuSubtype},
            {"hw.cpu64bit_capable", 0},
            {"hw.cpufamily", kGuestCpuFamily},
            {"hw.epoch", 1},
            {"hw.vectorunit", 0},
            {"hw.optional.floatingpoint", 1},
            {"hw.optional.neon", 1},
            {"hw.optional.neon_hpfp", 1},
            {"hw.optional.watchpoint", 4},
            {"hw.optional.breakpoint", 6},
            {"kern.osrevision", 199506},
            {"kern.maxproc", 1000},
            {"kern.maxprocperuid", 950},
            {"kern.maxfiles", 12288},
            {"kern.maxfilesperproc", 10240},
            {"kern.argmax", 256u << 10},
            {"kern.ngroups", 16},
            {"kern.posix1version", 200112},
            {"kern.securelevel", 0},
            {"kern.job_control", 1},
            {"kern.saved_ids", 1},
            {"kern.stack_size", 16u << 10},
            {"kern.stack_depth_max", 0},
            // The main thread's stack's top, which a device gives a 32-bit
            // process as four bytes under both names.
            {"kern.usrstack", kGuestStackTop},
            {"kern.usrstack64", kGuestStackTop},
        };
        for (const auto& w : kWords)
            if (name == w.name) return word(w.value);
        if (name == "hw.memsize") return quad(kGuestMemoryBytes, SysOut::Quad);
        if (name == "hw.pagesize") return quad(4096, SysOut::Quad);
        if (name == "hw.tbfrequency") return quad(kGuestTimebaseHz, SysOut::Quad);
        if (name == "hw.cachelinesize") return quad(kGuestCacheLineBytes, SysOut::Raw64);
        if (name == "hw.l1icachesize" || name == "hw.l1dcachesize")
            return quad(kGuestL1CacheBytes, SysOut::Raw64);
        if (name == "hw.l2cachesize") return quad(kGuestL2CacheBytes, SysOut::Raw64);
        if (name == "hw.l3cachesize" || name == "hw.l3cachesize#int") {
            *shape = SysOut::Invalid;
            return true;
        }
        // The one number iOS 9 no longer gives and this still does. An A6 on
        // iOS 9.0.2 answers hw.cpufrequency with ENOENT; the devices of the
        // years these apps were written for answered it, by name, and a game
        // that reads it into an int and does not look at the call would read
        // its stack. By number it is ENOENT here, as on the device.
        if (name == "hw.cpufrequency" || name == "hw.cpufrequency_max")
            return quad(1300000000ull, SysOut::Quad);
        // The machine, and the board it is built on. hw.model is the board on
        // a phone, not the identifier; a machine with no board in the table
        // answers with itself, as every machine did before the table.
        if (name == "hw.machine") return text(guestMachine(), SysOut::Text);
        if (name == "hw.model" || name == "hw.targettype") {
            const GuestBoard* board = guestBoardFor(guestMachine());
            if (!board) return text(guestMachine(), SysOut::Text);
            return text(name == "hw.model" ? board->model : board->target, SysOut::Text);
        }
        // When the kernel started, as a 32-bit timeval: two words, seconds and
        // microseconds. A guest can measure its ticks as the time of day
        // less this, and not check the call -- so the ENOENT it got left
        // the struct as whatever its stack held, every thread measured from a
        // boot time of its own, and one thread thought another's tasks were due
        // hours from now. The host's own boot time is this kernel's, which is
        // the answer a device gives about its own and the one
        // mach_absolute_time already agrees with.
        if (name == "kern.boottime") {
            struct timeval boot {};
            size_t len = sizeof boot;
            int mib[2] = {CTL_KERN, KERN_BOOTTIME};
            if (::sysctl(mib, 2, &boot, &len, nullptr, 0) != 0) return false;
            const uint32_t words[2] = {static_cast<uint32_t>(boot.tv_sec),
                                       static_cast<uint32_t>(boot.tv_usec)};
            out->assign(reinterpret_cast<const char*>(words), sizeof words);
            *shape = SysOut::Bytes;
            return true;
        }
        // struct clockinfo: hz, tick, tickadj, stathz, profhz.
        if (name == "kern.clockrate") {
            const uint32_t clock[5] = {100, 10000, 0, 100, 100};
            out->assign(reinterpret_cast<const char*>(clock), sizeof clock);
            *shape = SysOut::Bytes;
            return true;
        }
        if (name == "kern.ostype") return text("Darwin", SysOut::Text);
        // The third route to the machine's name, answered with the device
        // uname and gethostname already name rather than with this one's.
        if (name == "kern.hostname") return text(kGuestHostname, SysOut::Cut);
        // The kernel and the build of the system the guest is told it is on.
        // A version with no row is the host's, and the host's is what every
        // version was answered with before the rows.
        if (name == "kern.osrelease" || name == "kern.version" || name == "kern.osversion") {
            if (const GuestRelease* r = guestRelease()) {
                return text(name == "kern.osrelease" ? r->darwin
                            : name == "kern.version" ? r->kernel
                                                     : r->build,
                            SysOut::Text);
            }
            char host[256] = {};
            size_t len = sizeof host - 1;
            if (::sysctlbyname(name.c_str(), host, &len, nullptr, 0) != 0) return false;
            return text(host, SysOut::Text);
        }
        return false;
    };
    // What the kernel's SYSCTL_OUT makes of the caller's buffer, and what its
    // sysctl() makes of that.
    //
    // A buffer too small for the value is ENOMEM inside the kernel, with
    // nothing copied -- and sysctl() itself passes ENOMEM over whenever it has
    // a length to write back, so the caller sees success and a length of
    // zero, and its buffer as it was. That is what an iPhone 5 answered every
    // string and every eight-byte value asked into four bytes with: 0, 0
    // bytes, nothing written. The exceptions are the kernel's own: a Quad into
    // exactly four bytes, and the host name, which is cut. A failure leaves
    // the length as it was.
    auto sysctlOut = [&](const std::string& value, SysOut shape, uint32_t oldp,
                         uint32_t oldlenp) -> bool {
        if (shape == SysOut::Invalid) return fail(EINVAL);
        uint32_t cap = 0;
        if (oldlenp) {
            if (!range(oldlenp, 4)) return bail(sym.c_str());
            cap = memory.read<uint32_t>(oldlenp);
        }
        const uint32_t have = static_cast<uint32_t>(value.size());
        if (!oldp) {
            if (oldlenp) memory.write<uint32_t>(oldlenp, have);
            ret32(cpu, 0);
            return true;
        }
        if (shape == SysOut::Quad && cap == 4) {
            int64_t big = 0;
            memcpy(&big, value.data(), 8);
            const int32_t small = static_cast<int32_t>(big);
            if (static_cast<int64_t>(small) != big) return fail(ERANGE);
            uint8_t* dst = range(oldp, 4);
            if (overflow) return bail(sym.c_str());
            memcpy(dst, &small, 4);
            memory.write<uint32_t>(oldlenp, 4);
            ret32(cpu, 0);
            return true;
        }
        if (shape == SysOut::Cut && cap && cap < have) {
            uint8_t* dst = range(oldp, cap);
            if (overflow) return bail(sym.c_str());
            memcpy(dst, value.data(), cap - 1);
            dst[cap - 1] = 0;
            memory.write<uint32_t>(oldlenp, cap);
            ret32(cpu, 0);
            return true;
        }
        if (cap < have) {
            if (!oldlenp) return fail(ENOMEM);
            memory.write<uint32_t>(oldlenp, 0);
            ret32(cpu, 0);
            return true;
        }
        if (have) {
            uint8_t* dst = range(oldp, have);
            if (overflow) return bail(sym.c_str());
            memcpy(dst, value.data(), have);
        }
        if (oldlenp) memory.write<uint32_t>(oldlenp, have);
        ret32(cpu, 0);
        return true;
    };
    // The same leaves, named by the guest and numbered here: what sysctl is
    // then asked with. Libc's sysctlnametomib is the kernel's name2oid behind a
    // length counted in ints, so an unknown name leaves the count alone and a
    // count too small for the answer is the swallowed ENOMEM above.
    if (sym == "_sysctlnametomib") {
        const std::string name = gstr(a.next());
        const uint32_t mib = a.next(), sizep = a.next();
        if (!range(sizep, 4)) return bail(sym.c_str());
        const SysLeaf* leaf = leafNamed(name);
        for (const SysLeaf& n : kSysNodes)
            if (!leaf && name == n.name) leaf = &n;
        if (!leaf) return fail(ENOENT);
        if (memory.read<uint32_t>(sizep) < leaf->depth) {
            memory.write<uint32_t>(sizep, 0);
            ret32(cpu, 0);
            return true;
        }
        if (!range(mib, leaf->depth * 4u)) return bail(sym.c_str());
        for (uint32_t i = 0; i < leaf->depth; ++i) memory.write<uint32_t>(mib + i * 4, leaf->oid[i]);
        memory.write<uint32_t>(sizep, leaf->depth);
        ret32(cpu, 0);
        return true;
    }
    if (sym == "_sysctl" || sym == "_sysctlbyname") {
        // The route table, answered the way the device answers it.
        //
        // CTL_NET/AF_ROUTE/NET_RT_IFLIST is how an app of this era read the
        // Wi-Fi hardware address, because before iOS 6 that was the device's
        // identifier and every advertising SDK of the time carries the same
        // twenty lines to fetch it. This used to refuse the whole query, on
        // the grounds that rebuilding a chain of routing messages to disclose
        // a hardware address is work in the service of a lie -- but refusing
        // is not what the device does. iOS 7 kept the call working and made
        // every device answer 02:00:00:00:00:00, which is why those SDKs all
        // started seeing one identifier for the whole world rather than an
        // error. An app written before that copes with the constant; nothing
        // copes with the call failing.
        //
        // The code that fetches it asks if_nametoindex for en0, sysctls twice,
        // reads the six bytes at sockaddr_dl + 8 + sdl_nlen, and returns nil
        // when the call fails. A guest can hand that nil on until Foundation
        // raises, catch nothing and call exit(0).
        //
        // As an iPhone 5 answered it (ios32/guest_network.h): one RTM_IFINFO
        // for the interface numbered, or for each of its nine where the
        // number is 0, and none for a number it has not -- success, and a
        // length of nothing, as the kernel walks its list and finds no match.
        // Each is an if_msghdr, a hundred and twelve bytes at this width, with
        // the interface's flags and number and its if_data, and then its
        // sockaddr_dl of twenty bytes, 132 in all: the name, and the address
        // every iOS since 7 gives, 02:00:00:00:00:00, where the interface has
        // one. Nothing of the host is disclosed; what it is asked is only
        // whether an interface carries an address, which makes it up and
        // running.
        std::string route;
        bool is_route = false;
        if (sym == "_sysctl") {
            const uint32_t mib = a.peek(), depth = a.peek(1);
            if (depth >= 5 && depth <= 6 && mib) {
                uint32_t m[6] = {};
                for (uint32_t i = 0; i < depth && i < 6; ++i)
                    m[i] = memory.read<uint32_t>(mib + i * 4);
                if (m[0] == CTL_NET && m[1] == AF_ROUTE && m[3] == AF_LINK &&
                    m[4] == NET_RT_IFLIST) {
                    is_route = true;
                    const uint32_t asked = depth >= 6 ? m[5] : 0;
                    const std::vector<net::Shown> shown = net::shown(net::askHost());
                    for (uint32_t k = 0; k < net::kInterfaceCount; ++k) {
                        const net::Interface& i = net::kInterfaces[k];
                        if (asked && asked != i.index) continue;
                        const std::vector<uint8_t> msg = net::ifInfoMessage(i, shown[k].flags);
                        route.append(reinterpret_cast<const char*>(msg.data()), msg.size());
                    }
                }
            }
        }
        // {CTL_KERN, KERN_PROC, KERN_PROC_PID, pid}: one process's kinfo_proc,
        // which a guest asks for its own pid to see whether a debugger has it
        // -- P_TRACED in kp_proc.p_flag. TestFlight's SDK asserts that the call
        // succeeded before it looks, so ENOENT was a failed assertion inside
        // a launch.
        //
        // As the device answers its own: 492 bytes, the 32-bit kinfo_proc, with
        // its pid, its name (the executable's, as p_comm holds it, sixteen
        // characters at most), its state (SRUN), launchd for its parent, its
        // own process group, and mobile's ids -- and nothing traced. Asked for
        // the size, the kernel says room for what it found and five more
        // (KERN_PROCSLOP), 2952 bytes. A pid that is not this process's is no
        // process: nothing found, which is success and a length of nothing.
        if (sym == "_sysctl") {
            const uint32_t mib = a.peek(), depth = a.peek(1);
            if (depth == 4 && mib && memory.regionEnd(mib) >= uint64_t(mib) + 16 &&
                memory.read<uint32_t>(mib) == CTL_KERN &&
                memory.read<uint32_t>(mib + 4) == KERN_PROC &&
                memory.read<uint32_t>(mib + 8) == KERN_PROC_PID) {
                const uint32_t pid = memory.read<uint32_t>(mib + 12);
                a.next();
                a.next();
                const uint32_t oldp = a.next(), oldlenp = a.next();
                constexpr uint32_t kKinfoProc32 = 492;
                constexpr uint32_t kProcSlop = 5 * kKinfoProc32;
                const bool own = pid == static_cast<uint32_t>(::getpid());
                std::string record;
                if (own) {
                    record.assign(kKinfoProc32, '\0');
                    auto put = [&](uint32_t at, uint32_t v) { memcpy(&record[at], &v, 4); };
                    put(20, 2);    // kp_proc.p_stat: SRUN
                    put(24, pid);  // kp_proc.p_pid
                    const std::string comm = objc.guestProcessName().substr(0, 16);
                    memcpy(&record[163], comm.data(), comm.size());  // kp_proc.p_comm
                    // kp_eproc.e_pcred: real and saved uid and gid.
                    for (uint32_t at : {280u, 284u, 288u, 292u}) put(at, 501);
                    put(304, 501);  // e_ucred.cr_uid
                    put(308, 1);    // e_ucred.cr_ngroups
                    put(312, 501);  // e_ucred.cr_groups[0]
                    put(416, 1);    // kp_eproc.e_ppid: launchd
                    put(420, pid);  // kp_eproc.e_pgid
                }
                if (!oldp) {
                    if (oldlenp) {
                        if (!range(oldlenp, 4)) return bail("sysctl");
                        memory.write<uint32_t>(oldlenp,
                                               static_cast<uint32_t>(record.size()) + kProcSlop);
                    }
                    ret32(cpu, 0);
                    return true;
                }
                return sysctlOut(record, SysOut::Bytes, oldp, oldlenp);
            }
        }
        const SysLeaf* leaf = nullptr;
        if (sym == "_sysctlbyname") {
            leaf = leafNamed(gstr(a.next()));
        } else {
            uint32_t mib = a.next(), depth = a.next();
            range(mib, static_cast<uint64_t>(depth) * 4);
            if (overflow) return bail("sysctl");
            uint32_t m[3] = {};
            for (uint32_t i = 0; i < depth && i < 3; ++i) m[i] = memory.read<uint32_t>(mib + i * 4);
            if (depth >= 2 && depth <= 3) leaf = leafNumbered(m, depth);
        }
        // size_t is four bytes here, so oldlenp is one guest word.
        const uint32_t oldp = a.next(), oldlenp = a.next();
        std::string value;
        SysOut shape = SysOut::Bytes;
        if (is_route) {
            value = route;
        } else if (!leaf || !leafValue(leaf->name, &value, &shape)) {
            // Nothing here is settable either, so a guest writing gets the
            // same answer as one asking for a name this has no business
            // inventing: there is no such thing. The length is left as the
            // caller gave it, as the kernel leaves it.
            return fail(ENOENT);
        }
        return sysctlOut(value, shape, oldp, oldlenp);
    }
    }  // and on into case 194

    // The interface list, rebuilt in guest memory: the device's nine
    // interfaces (ios32/guest_network.h) in its order, and the host's IPv4
    // addresses under the ones that carry them. Handing the host's structs
    // over is not possible -- every link in them is a 64-bit pointer -- and
    // refusing is a failure no real device has, so code that copes with
    // finding no usable address is well travelled while code that copes with
    // the call itself failing is not. Two kinds of entry are listed: each
    // interface's link-layer one, made from the table -- a sockaddr_dl with
    // its number, its type, its whole name and the hardware address every
    // iOS since 7 answers in place of the real one, which is the same thing
    // the route table above declines to disclose, and an if_data (see
    // linkNode) -- and then the IPv4 ones it carries, with their
    // sockaddr_ins, its name and its flags. An IPv6 entry is not listed.
    case 194: {
    if (sym == "_getifaddrs") {
        uint32_t out = a.next();
        range(out, 4);
        if (overflow) return bail("getifaddrs");
        // A host that cannot say what its interfaces are leaves the guest's
        // nine with no addresses, which a phone with no network answers.
        const std::vector<net::Shown> shown = net::shown(net::askHost());

        constexpr uint32_t kIfAddrs = 28;    // struct ifaddrs, 32-bit
        constexpr uint32_t kSockAddrIn = 16;
        std::vector<uint32_t> blocks;
        uint32_t head = 0, tail = 0;
        auto inetAddr = [&](uint32_t s_addr) -> uint32_t {
            uint32_t g = heap_.alloc(kSockAddrIn);
            if (!g) return 0;
            blocks.push_back(g);
            memory.write<uint8_t>(g, kSockAddrIn);
            memory.write<uint8_t>(g + 1, AF_INET);
            memory.write<uint16_t>(g + 2, 0);
            memory.write<uint32_t>(g + 4, s_addr);
            memory.write<uint32_t>(g + 8, 0);
            memory.write<uint32_t>(g + 12, 0);
            return g;
        };
        auto nameBlock = [&](const char* name) -> uint32_t {
            const uint32_t len = static_cast<uint32_t>(strlen(name));
            const uint32_t g = heap_.alloc(len + 1);
            if (!g) return 0;
            blocks.push_back(g);
            memory.writeBytes(g, name, len + 1);
            return g;
        };
        // An interface's link-layer entry: a sockaddr_dl naming it, with the
        // hardware address every iOS since 7 answers instead of the real one,
        // 02:00:00:00:00:00 -- the host's own would be the developer's Mac's.
        // An app of this era finds its device's MAC by walking this list for
        // en0's AF_LINK entry, and one that does not find it can return
        // whatever it last read: one handed the family it had just
        // compared, AF_INET's 2, to -UTF8String as if it were the string.
        //
        // And ifa_data, which Darwin points at a struct if_data for every
        // AF_LINK entry and for no other: the interface's type, its MTU and
        // its traffic counters. A guest that totals the bytes its device has
        // sent and received walks the list for the en and pdp_ip entries and
        // reads ifi_ibytes and ifi_obytes through the pointer without
        // looking at it; a null there was a read of address 0x28 in a class's
        // +initialize. The struct is fixed-width fields throughout, so it is
        // laid out for a 32-bit process as it is for this one. What kind of
        // interface it is, is the device's; the counters are zero, because
        // the host's traffic is not the guest's to read, and a device just
        // started says the same.
        auto linkNode = [&](const net::Interface& i, uint32_t flags) -> uint32_t {
            const std::vector<uint8_t> dl = net::linkAddress(i);
            const std::array<uint8_t, net::kIfData> data = net::linkData(i);
            uint32_t node = heap_.alloc(kIfAddrs);
            uint32_t g = node ? heap_.alloc(static_cast<uint32_t>(dl.size())) : 0;
            uint32_t gdata = g ? heap_.alloc(net::kIfData) : 0;
            if (!node || !g || !gdata) {
                for (uint32_t b : {node, g, gdata}) if (b) heap_.free(b);
                return 0;
            }
            blocks.push_back(node);
            blocks.push_back(g);
            blocks.push_back(gdata);
            memory.writeBytes(g, dl.data(), dl.size());
            memory.writeBytes(gdata, data.data(), data.size());
            memory.write<uint32_t>(node, 0);
            memory.write<uint32_t>(node + 4, nameBlock(i.name));
            memory.write<uint32_t>(node + 8, flags);
            memory.write<uint32_t>(node + 12, g);
            memory.write<uint32_t>(node + 16, 0);
            memory.write<uint32_t>(node + 20, 0);
            memory.write<uint32_t>(node + 24, gdata);  // ifa_data
            return node;
        };
        // An IPv4 entry: the address, its mask, and the far end --
        // ifa_dstaddr, which <ifaddrs.h> also spells ifa_broadaddr -- which a
        // game finding its peers on the local network sends to. A guest
        // takes en0's and hands sin_addr straight to inet_ntoa, so the zero
        // that was written here was a read of address four, every launch
        // (net::hostInterfaces makes one where the host gives none).
        auto inetNode = [&](const net::Interface& i, uint32_t flags,
                            const net::Address& v4) -> uint32_t {
            const uint32_t node = heap_.alloc(kIfAddrs);
            if (!node) return 0;
            blocks.push_back(node);
            memory.write<uint32_t>(node, 0);
            memory.write<uint32_t>(node + 4, nameBlock(i.name));
            memory.write<uint32_t>(node + 8, flags);
            memory.write<uint32_t>(node + 12, inetAddr(v4.addr));
            memory.write<uint32_t>(node + 16, v4.hasMask ? inetAddr(v4.mask) : 0);
            memory.write<uint32_t>(node + 20, v4.hasDst ? inetAddr(v4.dst) : 0);
            memory.write<uint32_t>(node + 24, 0);
            return node;
        };
        auto link = [&](uint32_t node) {
            if (!node) return;
            if (tail) memory.write<uint32_t>(tail, node);
            else head = node;
            tail = node;
        };
        for (uint32_t k = 0; k < net::kInterfaceCount; ++k) {
            const net::Interface& i = net::kInterfaces[k];
            link(linkNode(i, shown[k].flags));
            for (const net::Address& v4 : shown[k].inet) link(inetNode(i, shown[k].flags, v4));
        }
        if (head) ifaddr_lists_[head] = std::move(blocks);
        else for (uint32_t b : blocks) heap_.free(b);
        memory.write<uint32_t>(out, head);
        ret32(cpu, 0);
        return true;
    }
    }  // and on into case 195
    case 195: {
    if (sym == "_freeifaddrs") {
        // Only the head comes back, and the links behind it are guest memory
        // the guest could have moved, so what gets freed is what was recorded
        // at the time rather than what the list says now.
        auto it = ifaddr_lists_.find(a.next());
        if (it == ifaddr_lists_.end()) return true;
        for (uint32_t b : it->second) heap_.free(b);
        ifaddr_lists_.erase(it);
        return true;
    }
    }  // and on into case 196


    // ---- BSD sockets
    //
    // What stood here was a refusal, and the argument behind it was that half
    // a network stack is worse than none: a guest handed a working descriptor
    // goes on to connect, send, select and walk a resolver answer, and each of
    // those is another surface that has to be right or the app sits waiting on
    // it. That argument was never wrong -- it was a statement of what the
    // whole family costs. So the refusal goes and the family arrives together,
    // every call a descriptor from socket() can reach, and the two ends of it
    // that are not calls at all: the resolver, and the wait.
    //
    // Most of it is thinner than it looks. A sockaddr_in is the same sixteen
    // bytes in both worlds and a sockaddr_in6 the same twenty-eight -- neither
    // holds a pointer and socklen_t is 32 bits either side -- a struct pollfd
    // is the same eight, and an fd_set is thirty-two 32-bit words on 64-bit
    // Darwin exactly as on 32-bit. Those are bounds-checked copies. The shapes
    // that are *not* the same are struct addrinfo, struct hostent and struct
    // msghdr, whose members are four bytes wide in the guest, and struct
    // timeval, whose seconds are eight bytes on the host; each of those is
    // built or translated by hand below.
    //
    // The waiting is the half the refusal was really about. A recv that blocks
    // in the host holds the guest turn and the bridge across a wait only the
    // network can end, which starves every other context -- including the
    // hosted guest thread that would answer it. So every socket this side
    // opens is O_NONBLOCK underneath whatever the guest believes, and the wait
    // a blocking descriptor promises is put back around the call by waitAsking,
    // which gives up both halves of the guest for the length of it and asks
    // for the thread pump on the way out.
    //
    // And no wait here is longer than kSocketTimeoutSeconds, whatever the
    // guest asked for -- not its blocking recv, not its select with a minute
    // on the clock. That bound is set on the host socket as SO_RCVTIMEO and
    // SO_SNDTIMEO as well, so getsockopt tells the truth about it, and it is
    // the one place in the family that is deliberately not faithful. It is
    // survivable because of what each call answers when it hits: EAGAIN from a
    // read or a write, which is exactly what a descriptor carrying SO_RCVTIMEO
    // says and what every read loop already branches on; zero from select and
    // poll, which is a timeout they are asked to report at all; and ETIMEDOUT
    // from connect. Each of those costs a caller one more turn round its loop.
    // The alternative costs it the guest turn for as long as it asked, on a
    // context that may be the one drawing the frame.
    //
    // A guest with a network game can reach all of this -- socket, connect,
    // bind, listen, accept, send, recv, sendto, recvfrom, select, setsockopt,
    // getsockname, fcntl and gethostbyname -- and such a guest is the reason
    // the floor is where it is. The rest of the family is here
    // because a descriptor that works is a descriptor the next app will use
    // differently, which is the whole of the argument above.

    // How long a socket waits when the guest set no timeout of its own, and
    // how long one poll inside that wait runs before the deadline is looked at
    // again. The slice exists so the wait can be given up on a deadline poll()
    // cannot express, and so an interrupted poll does not turn a bounded wait
    // into an unbounded one.
    case 196: {
    constexpr double kSocketTimeoutSeconds = 5.0;
    constexpr int kSocketWaitSliceMs = 50;
    // A guest count of descriptors or iovecs that is not a count at all. Both
    // arrive as guest words and both are multiplied by a struct width before
    // anything is read.
    constexpr uint32_t kSocketVectorMax = 1024;

    auto nowSeconds = []() -> double {
        struct timeval tv {};
        ::gettimeofday(&tv, nullptr);
        return tv.tv_sec + tv.tv_usec / 1e6;
    };

    // The wait every blocking call here is made of.
    //
    // Both halves of the guest go for the length of it, which is what
    // lendGuestTurn is for: a shim about to sit in poll() is inside guest code
    // and inside the bridge and must hold neither, or the context that would
    // deliver the answer cannot run. And the thread pump is asked for on the
    // way out, the same as the sleep path asks for it -- a shim that has just
    // spent real time waiting is exactly the one whose siblings are owed a
    // turn.
    //
    // `ask` is the question, poll or select, given how many milliseconds it may
    // take. Answers what it did: more than 0 ready, 0 timed out, -1 with errno set.
    auto waitAsking = [&](auto&& ask, double limit) -> int {
        const ObjCBridge::LentTurn lent = objc.lendGuestTurn();
        const double until = nowSeconds() + limit;
        int got = 0;
        for (;;) {
            double left = until - nowSeconds();
            if (left < 0) left = 0;
            int ms = static_cast<int>(left * 1000.0);
            if (ms > kSocketWaitSliceMs) ms = kSocketWaitSliceMs;
            else if (!ms && left > 0) ms = 1;
            // Always asked at least once, however little time is left: a limit
            // of zero is a caller asking what is ready now, which is what
            // select and poll mean by a timeout of nothing.
            got = ask(ms);
            if (got > 0) break;
            if (got < 0 && errno != EINTR) break;
            // Nothing ready, or an interrupted poll. Both are worth trying
            // again only while there is time left to try in.
            if (left <= 0) {
                got = 0;
                break;
            }
            // And not in a thread that was cancelled, which ends as this
            // call returns.
            if (objc.cancelledHere()) {
                got = -1;
                errno = EINTR;
                break;
            }
        }
        // Taking the turn back is a mutex and a condition variable, either of
        // which is free to leave errno holding something of its own.
        const int e = errno;
        objc.regainGuestTurn(lent);
        errno = e;
        yield_ = true;
        return got;
    };
    auto waitPoll = [&](struct pollfd* fds, nfds_t n, double limit) -> int {
        return waitAsking([&](int ms) { return ::poll(fds, n, ms); }, limit);
    };
    // A select or poll that asked to wait for ever, kept to it on any thread
    // but the main one.
    //
    // The bound above is for the main thread, which a wait would take from the
    // frame. A worker has nothing else to do, and a worker that asks to wait
    // for ever is told nothing else on a device: it is woken by a descriptor
    // or not at all. Answered "nothing ready" after the bound instead, one
    // shared worker read that as work to do -- it pops its queue whatever
    // select says -- and took up an entry whose owner had been freed, which
    // on a device it never reached. So the wait is made again until something
    // is ready, an error comes back, or the session ends, which is EINTR: the
    // answer of a wait cut short, and the one the next turn's refusal follows.
    // In slices, so the end is seen within one.
    auto waitForEver = [&](bool forever, auto&& ask, double limit) -> int {
        if (!forever || pthread_main_np()) return waitAsking(ask, limit);
        constexpr double kForeverSlice = 0.5;
        for (;;) {
            const int got = waitAsking(ask, kForeverSlice);
            if (got != 0) return got;
            if (objc.isShutDown()) {
                errno = EINTR;
                return -1;
            }
        }
    };
    auto waitReady = [&](uint32_t fd, short events, double limit) -> int {
        struct pollfd p {};
        p.fd = static_cast<int>(fd);
        p.events = events;
        return waitPoll(&p, 1, limit);
    };
    // How long a wait the guest asked for really runs. Shorter than the bound
    // is the guest's own business and is honoured exactly; longer than it, or
    // none at all, is the bound. See the note above for why the difference is
    // one the caller can be in.
    auto waitLimit = [&](double asked) {
        return asked > 0 && asked < kSocketTimeoutSeconds ? asked
                                                          : kSocketTimeoutSeconds;
    };

    auto socketFor = [&](uint32_t fd) -> GuestSocket* {
        auto it = sockets_.find(fd);
        return it == sockets_.end() ? nullptr : &it->second;
    };
    // A descriptor handed back to the guest, in the state the rest of this
    // depends on: non-blocking underneath, deaf to SIGPIPE, and carrying the
    // default timeout the waits below read. SO_NOSIGPIPE is not a nicety --
    // a guest writing to a peer that has gone would otherwise raise SIGPIPE in
    // *this* process, and the launcher does not ignore it.
    auto adoptSocket = [&](int fd) -> GuestSocket& {
        ::fcntl(fd, F_SETFL, ::fcntl(fd, F_GETFL, 0) | O_NONBLOCK);
        int on = 1;
        ::setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, sizeof on);
        struct timeval tv {};
        tv.tv_sec = static_cast<time_t>(kSocketTimeoutSeconds);
        tv.tv_usec = 0;
        ::setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv);
        ::setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof tv);
        fds_.insert(static_cast<uint32_t>(fd));
        GuestSocket& s = sockets_[static_cast<uint32_t>(fd)];
        s.blocking = true;
        s.rcvtimeo = s.sndtimeo = kSocketTimeoutSeconds;
        return s;
    };

    // The retry a transfer on a descriptor the guest thinks is blocking is
    // wrapped in. `once` makes the host call and answers what it returned;
    // anything that is not a would-block answer belongs to the guest as it
    // stands.
    auto blockingRetry = [&](GuestSocket& s, uint32_t fd, short events, int flags,
                             auto&& once) -> ssize_t {
        for (;;) {
            ssize_t got = once();
            if (got >= 0) return got;
            if (errno == EINTR) continue;
            if (errno != EAGAIN && errno != EWOULDBLOCK) return got;
            // The two ways a caller says it does not want the wait: the flag
            // on this one call, and the flag it set on the descriptor.
            if (!s.blocking || (flags & MSG_DONTWAIT)) {
                errno = EAGAIN;
                return -1;
            }
            const int ready = waitReady(
                fd, events, waitLimit(events == POLLIN ? s.rcvtimeo : s.sndtimeo));
            if (ready < 0) return -1;
            if (ready == 0) {
                errno = EAGAIN;
                return -1;
            }
        }
    };

    // A guest sockaddr, copied rather than pointed at. The layout is the same
    // either side, so the copy is not a translation -- it is there because a
    // guest pointer is not a thing to hand the host's kernel, and because the
    // bytes behind it can change under a call this side has already started.
    //
    // sa_len is repaired on the way through. A caller that memsets its
    // sockaddr_in and fills in only the family, the port and the address
    // leaves that field zero; Darwin takes the length from the argument and
    // does not mind (checked: a bind of exactly that succeeds), so this is not
    // what makes the call work -- it is that once the bytes are this side's,
    // anything that reads the field should find it agreeing with the length
    // that came with it. Answers false for a range it will not read; the
    // caller checks `overflow` to tell which failure it was.
    auto readSockaddr = [&](uint32_t addr, uint32_t len,
                            struct sockaddr_storage* out) -> bool {
        if (!addr || !len || len > sizeof *out) return false;
        const uint8_t* src = range(addr, len);
        if (overflow) return false;
        memset(out, 0, sizeof *out);
        memcpy(out, src, len);
        reinterpret_cast<struct sockaddr*>(out)->sa_len = static_cast<uint8_t>(len);
        return true;
    };
    // The other direction: what accept, recvfrom, getsockname and getpeername
    // hand back. The guest's capacity arrives through the length pointer and
    // the length the address really needed goes back through it, which is how
    // POSIX says a buffer that was too small is reported -- truncated bytes
    // and an honest count, rather than a failure.
    auto writeSockaddr = [&](uint32_t addr, uint32_t lenp,
                             const struct sockaddr_storage* src,
                             socklen_t have) -> bool {
        if (!lenp) return true;
        range(lenp, 4);
        if (overflow) return false;
        const uint32_t cap = memory.read<uint32_t>(lenp);
        if (addr && cap) {
            const uint32_t n = std::min<uint32_t>(cap, have);
            uint8_t* dst = range(addr, n);
            if (overflow) return false;
            memcpy(dst, src, n);
        }
        memory.write<uint32_t>(lenp, have);
        return true;
    };

    if (sym == "_socket") {
        const int domain = static_cast<int32_t>(a.next());
        const int type = static_cast<int32_t>(a.next());
        const int protocol = static_cast<int32_t>(a.next());
        // AF_INET is 2, SOCK_STREAM 1 and SOCK_DGRAM 2 on both sides, so the
        // arguments cross untouched -- these are kernel numbers and the kernel
        // is the same one.
        const int fd = ::socket(domain, type, protocol);
        if (fd < 0) return fail(errno);
        adoptSocket(fd);
        ret32(cpu, static_cast<uint32_t>(fd));
        return true;
    }
    if (sym == "_socketpair") {
        const int domain = static_cast<int32_t>(a.next());
        const int type = static_cast<int32_t>(a.next());
        const int protocol = static_cast<int32_t>(a.next());
        const uint32_t out = a.next();
        range(out, 8);
        if (overflow) return bail("socketpair");
        int pair[2] = {-1, -1};
        if (::socketpair(domain, type, protocol, pair) != 0) return fail(errno);
        adoptSocket(pair[0]);
        adoptSocket(pair[1]);
        memory.write<int32_t>(out, pair[0]);
        memory.write<int32_t>(out + 4, pair[1]);
        ret32(cpu, 0);
        return true;
    }
    if (sym == "_connect") {
        const uint32_t fd = a.next(), addr = a.next(), len = a.next();
        GuestSocket* s = socketFor(fd);
        if (!s) return fail(EBADF);
        struct sockaddr_storage ss {};
        if (!readSockaddr(addr, len, &ss)) {
            if (overflow) return bail("connect");
            return fail(EINVAL);
        }
        // A peer on the local network: the first time, the system puts up its
        // local network prompt, which the guest's iOS never showed. See
        // noteGuestLocalAddress; the same for sendto, sendmsg and a group
        // joined, below.
        noteGuestLocalAddress("connect", reinterpret_cast<const struct sockaddr*>(&ss), sizeof ss);
        // IOS32_NETWATCH: every way out of here from now on says who was
        // asked for and what came of it. The answer itself is not changed.
        const double asked_at = netWatchOn() ? CFAbsoluteTimeGetCurrent() : 0.0;
        auto answered = [&](int e) {
            if (netWatchOn()) {
                netWatchSay("connect", netPeer(reinterpret_cast<struct sockaddr*>(&ss)),
                            e == 0             ? "connected"
                            : e == EINPROGRESS ? "in progress (the socket is non-blocking)"
                                               : std::string(strerror(e)) + " (errno " +
                                                     std::to_string(e) + ")",
                            CFAbsoluteTimeGetCurrent() - asked_at);
            }
            if (e) return fail(e);
            ret32(cpu, 0);
            return true;
        };
        if (::connect(static_cast<int>(fd), reinterpret_cast<struct sockaddr*>(&ss),
                      static_cast<socklen_t>(len)) == 0)
            return answered(0);
        // The descriptor is non-blocking underneath, so the first call almost
        // always says this. A guest that asked for non-blocking is told so and
        // will come back through select or a second connect, which the kernel
        // answers with EALREADY and then EISCONN exactly as it would on the
        // device; a guest that did not gets the wait put back.
        if (errno != EINPROGRESS) return answered(errno);
        if (!s->blocking) return answered(EINPROGRESS);
        const int ready = waitReady(fd, POLLOUT, kSocketTimeoutSeconds);
        if (ready < 0) return answered(errno);
        // ETIMEDOUT and not EAGAIN: a connect that gives up is the one wait in
        // this family whose bounded answer is also the faithful one.
        if (ready == 0) return answered(ETIMEDOUT);
        int pending = 0;
        socklen_t pending_len = sizeof pending;
        if (::getsockopt(static_cast<int>(fd), SOL_SOCKET, SO_ERROR, &pending,
                         &pending_len) != 0)
            return answered(errno);
        return answered(pending);
    }
    if (sym == "_bind") {
        const uint32_t fd = a.next(), addr = a.next(), len = a.next();
        if (!socketFor(fd)) return fail(EBADF);
        struct sockaddr_storage ss {};
        if (!readSockaddr(addr, len, &ss)) {
            if (overflow) return bail("bind");
            return fail(EINVAL);
        }
        if (::bind(static_cast<int>(fd), reinterpret_cast<struct sockaddr*>(&ss),
                   static_cast<socklen_t>(len)) != 0)
            return fail(errno);
        ret32(cpu, 0);
        return true;
    }
    if (sym == "_listen") {
        const uint32_t fd = a.next();
        const int backlog = static_cast<int32_t>(a.next());
        if (!socketFor(fd)) return fail(EBADF);
        if (::listen(static_cast<int>(fd), backlog) != 0) return fail(errno);
        ret32(cpu, 0);
        return true;
    }
    if (sym == "_accept") {
        const uint32_t fd = a.next(), addr = a.next(), lenp = a.next();
        GuestSocket* s = socketFor(fd);
        if (!s) return fail(EBADF);
        for (;;) {
            struct sockaddr_storage ss {};
            socklen_t have = sizeof ss;
            const int got = ::accept(static_cast<int>(fd),
                                     reinterpret_cast<struct sockaddr*>(&ss), &have);
            if (got >= 0) {
                // The accepted descriptor is the guest's now and has to start
                // life in the same state socket() hands one over in. Darwin
                // does carry O_NONBLOCK across accept -- measured, and it is
                // the BSD behaviour rather than the POSIX one -- but it
                // carries neither SO_NOSIGPIPE nor the timeouts, and the
                // guest's own view of this descriptor has to be recorded
                // either way.
                adoptSocket(got);
                if (!writeSockaddr(addr, lenp, &ss, have)) {
                    ::close(got);
                    fds_.erase(static_cast<uint32_t>(got));
                    sockets_.erase(static_cast<uint32_t>(got));
                    return bail("accept");
                }
                ret32(cpu, static_cast<uint32_t>(got));
                return true;
            }
            if (errno == EINTR) continue;
            if (errno != EAGAIN && errno != EWOULDBLOCK) return fail(errno);
            if (!s->blocking) return fail(EAGAIN);
            // The receive timeout, because a connection arriving is the only
            // thing a listening descriptor ever receives and it is the only
            // timeout such a descriptor carries.
            const int ready = waitReady(fd, POLLIN, waitLimit(s->rcvtimeo));
            if (ready < 0) return fail(errno);
            if (ready == 0) return fail(EAGAIN);
        }
    }
    if (sym == "_shutdown") {
        const uint32_t fd = a.next();
        const int how = static_cast<int32_t>(a.next());
        if (!socketFor(fd)) return fail(EBADF);
        if (::shutdown(static_cast<int>(fd), how) != 0) return fail(errno);
        ret32(cpu, 0);
        return true;
    }
    if (sym == "_send" || sym == "_recv") {
        const uint32_t fd = a.next(), buf = a.next(), count = a.next();
        const int flags = static_cast<int32_t>(a.next());
        const bool sending = sym == "_send";
        uint8_t* p = range(buf, count);
        if (overflow) return bail(sym.c_str());
        GuestSocket* s = socketFor(fd);
        // A descriptor of the guest's that is no socket -- a pipe's end, which
        // is what one shared worker wakes itself through -- is ENOTSOCK, as
        // the kernel says: Darwin's pipes are not sockets. EBADF says the
        // descriptor is not open, which is a different thing to be told.
        if (!s) return fail(ownFd(fd) ? ENOTSOCK : EBADF);
        ssize_t moved;
        if (!sending && (flags & MSG_WAITALL) && s->blocking) {
            // MSG_WAITALL asks for the whole buffer, and a descriptor that is
            // non-blocking underneath cannot promise that on its own -- the
            // kernel hands back whatever has arrived so far. So the promise is
            // kept here, one wait per instalment, and given up exactly where
            // the real one gives it up: at the end of the stream, or at an
            // error, with whatever had already been read.
            uint32_t whole = 0;
            for (;;) {
                const ssize_t bit = blockingRetry(*s, fd, POLLIN, flags, [&] {
                    return ::recv(static_cast<int>(fd), p + whole, count - whole,
                                  flags);
                });
                if (bit <= 0) {
                    moved = whole ? static_cast<ssize_t>(whole) : bit;
                    break;
                }
                whole += static_cast<uint32_t>(bit);
                if (whole >= count) {
                    moved = static_cast<ssize_t>(whole);
                    break;
                }
            }
        } else {
            moved = blockingRetry(
                *s, fd, sending ? POLLOUT : POLLIN, flags, [&] {
                    return sending ? ::send(static_cast<int>(fd), p, count, flags)
                                   : ::recv(static_cast<int>(fd), p, count, flags);
                });
        }
        if (moved < 0) return fail(errno);
        ret32(cpu, static_cast<uint32_t>(moved));
        return true;
    }
    if (sym == "_sendto" || sym == "_recvfrom") {
        const uint32_t fd = a.next(), buf = a.next(), count = a.next();
        const int flags = static_cast<int32_t>(a.next());
        // The sixth argument is a length going out and the address of
        // one coming back, the same double duty setsockopt's fifth does.
        const uint32_t addr = a.next(), addrlen = a.next();
        const bool sending = sym == "_sendto";
        uint8_t* p = range(buf, count);
        if (overflow) return bail(sym.c_str());
        GuestSocket* s = socketFor(fd);
        if (!s) return fail(ownFd(fd) ? ENOTSOCK : EBADF);  // as send's
        struct sockaddr_storage ss {};
        socklen_t have = 0;
        if (sending) {
            // sendto with no address is send, which is how a connected
            // datagram socket is written to.
            if (addr && addrlen) {
                if (!readSockaddr(addr, addrlen, &ss)) {
                    if (overflow) return bail("sendto");
                    return fail(EINVAL);
                }
                have = static_cast<socklen_t>(addrlen);
                noteGuestLocalAddress("sendto", reinterpret_cast<const struct sockaddr*>(&ss), sizeof ss);
            }
        }
        const ssize_t moved = blockingRetry(
            *s, fd, sending ? POLLOUT : POLLIN, flags, [&] {
                if (sending)
                    return ::sendto(static_cast<int>(fd), p, count, flags,
                                    have ? reinterpret_cast<struct sockaddr*>(&ss)
                                         : nullptr,
                                    have);
                have = sizeof ss;
                return ::recvfrom(static_cast<int>(fd), p, count, flags,
                                  reinterpret_cast<struct sockaddr*>(&ss), &have);
            });
        if (moved < 0) return fail(errno);
        if (!sending && !writeSockaddr(addr, addrlen, &ss, have))
            return bail("recvfrom");
        ret32(cpu, static_cast<uint32_t>(moved));
        return true;
    }
    if (sym == "_sendmsg" || sym == "_recvmsg") {
        const uint32_t fd = a.next(), msgp = a.next();
        const int flags = static_cast<int32_t>(a.next());
        const bool sending = sym == "_sendmsg";
        GuestSocket* s = socketFor(fd);
        if (!s) return fail(EBADF);
        // struct msghdr, 32-bit: three pointers and a socklen_t between them,
        // then the flags. Twenty-eight bytes, against the host's fifty-six.
        constexpr uint32_t kMsgHdr = 28;
        range(msgp, kMsgHdr);
        if (overflow) return bail(sym.c_str());
        const uint32_t namep = memory.read<uint32_t>(msgp);
        const uint32_t namelen = memory.read<uint32_t>(msgp + 4);
        const uint32_t iovp = memory.read<uint32_t>(msgp + 8);
        const int32_t iovlen = memory.read<int32_t>(msgp + 12);
        const uint32_t controllen = memory.read<uint32_t>(msgp + 20);
        // Ancillary data is the one part of a message whose shape really is
        // different: a cmsghdr's payload is aligned to the machine's word, so
        // a guest's control buffer is not a host one and copying it would hand
        // the kernel a descriptor or a credential read out of the wrong bytes.
        // Refused rather than dropped, because a guest that passes rights and
        // is told they went is worse off than one told they cannot.
        if (controllen) return fail(EOPNOTSUPP);
        if (iovlen < 0 || static_cast<uint32_t>(iovlen) > kSocketVectorMax)
            return fail(EMSGSIZE);
        range(iovp, static_cast<uint64_t>(iovlen) * 8);
        if (overflow) return bail(sym.c_str());
        std::vector<struct iovec> iov(static_cast<size_t>(iovlen));
        for (int32_t i = 0; i < iovlen; ++i) {
            const uint32_t base = memory.read<uint32_t>(iovp + i * 8);
            const uint32_t n = memory.read<uint32_t>(iovp + i * 8 + 4);
            uint8_t* p = range(base, n);
            if (overflow) return bail(sym.c_str());
            iov[i].iov_base = p;
            iov[i].iov_len = n;
        }
        struct sockaddr_storage ss {};
        socklen_t have = 0;
        if (sending && namep && namelen) {
            if (!readSockaddr(namep, namelen, &ss)) {
                if (overflow) return bail("sendmsg");
                return fail(EINVAL);
            }
            have = static_cast<socklen_t>(namelen);
            noteGuestLocalAddress("sendmsg", reinterpret_cast<const struct sockaddr*>(&ss), sizeof ss);
        }
        struct msghdr m {};
        m.msg_iov = iov.data();
        m.msg_iovlen = static_cast<int>(iovlen);
        const ssize_t moved = blockingRetry(
            *s, fd, sending ? POLLOUT : POLLIN, flags, [&] {
                if (sending) {
                    m.msg_name = have ? &ss : nullptr;
                    m.msg_namelen = have;
                    return ::sendmsg(static_cast<int>(fd), &m, flags);
                }
                m.msg_name = &ss;
                m.msg_namelen = sizeof ss;
                m.msg_flags = 0;
                const ssize_t got = ::recvmsg(static_cast<int>(fd), &m, flags);
                have = m.msg_namelen;
                return got;
            });
        if (moved < 0) return fail(errno);
        if (!sending) {
            if (namep && namelen) {
                const uint32_t n = std::min<uint32_t>(namelen, have);
                uint8_t* dst = range(namep, n);
                if (overflow) return bail("recvmsg");
                memcpy(dst, &ss, n);
            }
            memory.write<uint32_t>(msgp + 4, have);
            memory.write<uint32_t>(msgp + 20, 0);
            memory.write<int32_t>(msgp + 24, m.msg_flags);
        }
        ret32(cpu, static_cast<uint32_t>(moved));
        return true;
    }
    if (sym == "_setsockopt" || sym == "_getsockopt") {
        const uint32_t fd = a.next();
        const int level = static_cast<int32_t>(a.next());
        const int option = static_cast<int32_t>(a.next());
        // The fifth argument, which is a length going in and the address of
        // one coming out -- the only place in the family where one position
        // means two things, and the reason the two calls share a body at all.
        const uint32_t val = a.next(), optlen = a.next();
        const bool setting = sym == "_setsockopt";
        GuestSocket* s = socketFor(fd);
        if (!s) return fail(EBADF);
        // getsockopt reports the length it wrote through that address, so a
        // caller that did not supply one has not asked a question that can be
        // answered. Checked before the pointer is read, because a null one is
        // a mapped address in this window and would read the guest's page zero
        // as a capacity.
        if (!setting && !optlen) return fail(EFAULT);
        // The two options whose value is a struct timeval, which is the one
        // socket option that is not the same bytes either side: the guest's
        // seconds are a 32-bit long and the host's are 64-bit, so eight bytes
        // against sixteen. They are also the two this side reads for itself --
        // a wait below is as long as the descriptor says it is.
        const bool is_timeout = level == SOL_SOCKET &&
                                (option == SO_RCVTIMEO || option == SO_SNDTIMEO);
        if (is_timeout) {
            struct timeval tv {};
            if (setting) {
                if (optlen < 8) return fail(EINVAL);
                range(val, 8);
                if (overflow) return bail("setsockopt");
                tv.tv_sec = memory.read<int32_t>(val);
                tv.tv_usec = memory.read<int32_t>(val + 4);
                const double seconds = tv.tv_sec + tv.tv_usec / 1e6;
                (option == SO_RCVTIMEO ? s->rcvtimeo : s->sndtimeo) = seconds;
                if (::setsockopt(static_cast<int>(fd), level, option, &tv,
                                 sizeof tv) != 0)
                    return fail(errno);
                ret32(cpu, 0);
                return true;
            }
            range(optlen, 4);
            if (overflow) return bail("getsockopt");
            if (memory.read<uint32_t>(optlen) < 8) return fail(EINVAL);
            const double seconds = option == SO_RCVTIMEO ? s->rcvtimeo : s->sndtimeo;
            range(val, 8);
            if (overflow) return bail("getsockopt");
            memory.write<int32_t>(val, static_cast<int32_t>(seconds));
            memory.write<int32_t>(
                val + 4, static_cast<int32_t>((seconds - static_cast<int32_t>(seconds)) * 1e6));
            memory.write<uint32_t>(optlen, 8);
            ret32(cpu, 0);
            return true;
        }
        // Everything else is a plain int, a struct linger, a struct ip_mreq or
        // a struct ipv6_mreq, and all four are the same bytes in both worlds.
        //
        // But an interface's number is not the same number in both: the
        // guest's are an iPhone 5's (ios32/guest_network.h), and a socket
        // bound to en0, 7, would be bound to whatever the host numbers 7. So
        // where an option's value is or holds one (net::indexOffsetOf), it
        // crosses as the number of the host's interface that carries the
        // guest's -- the host's en0, or its network where its en0 is not --
        // and a getsockopt's comes back the other way. A number the host has
        // nothing for is the kernel's answer for an interface it has not.
        const int index_at = net::indexOffsetOf(level, option);
        if (setting) {
            const uint8_t* p = optlen ? range(val, optlen) : nullptr;
            if (overflow) return bail("setsockopt");
            // A multicast group joined -- struct ip_mreq and struct ipv6_mreq
            // both begin with the group -- is the local network's traffic.
            const bool joins4 = level == IPPROTO_IP && option == IP_ADD_MEMBERSHIP && optlen >= 4;
            const bool joins6 = level == IPPROTO_IPV6 && option == IPV6_JOIN_GROUP && optlen >= 16;
            if (p && (joins4 || joins6)) {
                struct sockaddr_storage group {};
                if (joins4) {
                    auto* in = reinterpret_cast<struct sockaddr_in*>(&group);
                    in->sin_len = sizeof *in;
                    in->sin_family = AF_INET;
                    memcpy(&in->sin_addr, p, 4);
                } else {
                    auto* in6 = reinterpret_cast<struct sockaddr_in6*>(&group);
                    in6->sin6_len = sizeof *in6;
                    in6->sin6_family = AF_INET6;
                    memcpy(&in6->sin6_addr, p, 16);
                }
                noteGuestLocalAddress(
                    joins4 ? "setsockopt(IP_ADD_MEMBERSHIP)" : "setsockopt(IPV6_JOIN_GROUP)",
                    reinterpret_cast<const struct sockaddr*>(&group), sizeof group);
            }
            std::vector<uint8_t> crossed;
            if (index_at >= 0 && p && optlen >= static_cast<uint32_t>(index_at) + 4) {
                crossed.assign(p, p + optlen);
                uint32_t guest_index = 0;
                memcpy(&guest_index, &crossed[index_at], 4);
                if (guest_index) {
                    const uint32_t host_index =
                        net::hostIndexOf(guest_index, net::askHost(::if_nametoindex));
                    if (!host_index) return fail(index_at ? EADDRNOTAVAIL : ENXIO);
                    memcpy(&crossed[index_at], &host_index, 4);
                }
                p = crossed.data();
            }
            if (::setsockopt(static_cast<int>(fd), level, option, p,
                             static_cast<socklen_t>(optlen)) != 0)
                return fail(errno);
            ret32(cpu, 0);
            return true;
        }
        range(optlen, 4);
        if (overflow) return bail("getsockopt");
        uint32_t cap = memory.read<uint32_t>(optlen);
        uint8_t held[128];
        if (cap > sizeof held) cap = sizeof held;
        socklen_t have = cap;
        if (::getsockopt(static_cast<int>(fd), level, option, held, &have) != 0)
            return fail(errno);
        if (index_at == 0 && have >= 4) {
            uint32_t host_index = 0;
            memcpy(&host_index, held, 4);
            const uint32_t guest_index =
                host_index ? net::guestIndexOf(host_index, net::askHost(::if_nametoindex)) : 0;
            memcpy(held, &guest_index, 4);
        }
        if (have) {
            uint8_t* dst = range(val, have);
            if (overflow) return bail("getsockopt");
            memcpy(dst, held, have);
        }
        memory.write<uint32_t>(optlen, have);
        ret32(cpu, 0);
        return true;
    }
