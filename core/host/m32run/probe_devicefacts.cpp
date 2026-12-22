// Part of core/host/m32run.cpp: main's probe --device-facts.
        // What the machine and the system say they are, asked as the device
        // probe asks them on a phone (tools/devprobe/cases/os_machine.m,
        // os_limits.m, os_process.m, os_signals.m, os_clocks.m and the
        // __udivmoddi4 rows of libc_helpers.m), call for call, through the
        // traps and the whole dispatch a guest's import goes through. Each
        // answer is printed as a line of the probe's own JSON --
        //
        //   DEVICEFACT {"case": "os.sysctl.hw.model", "value": {...}}
        //
        // -- with the case's name and the value object it would have
        // reported, so that a check can lay it beside what an iPhone 5 said
        // (tests/data/devprobe-iphone5-ios9.0.2-os.jsonl) field by field.
        //
        // Asked twice: first as that iPhone 5 -- machine iPhone5,2, iOS 9.0.2,
        // the device the answers were measured on -- and then as the guest is
        // told by default (the machine guestMachineFor picks and the era's
        // version), each line of the second with "told." in front of its case.
        if (do_device_facts && use_bridge) {
            hdr("the device's facts, as a guest asks for them");
            Interpreter probe(img, memory, loader);
            const uint32_t scratch = 0xC0680000u;
            constexpr uint32_t kScratch = 0x10000;
            std::string perr;
            if (!memory.mapRange(scratch, kScratch, kProtRead | kProtWrite, &perr) ||
                !memory.commit(&perr)) {
                fprintf(stderr, "error: %s\n", perr.c_str());
                return 1;
            }
            memset(memory.host(scratch), 0, kScratch);
            const uint32_t stack_top = scratch + 0xF000;
            const uint32_t text = scratch + 0x100;   // names asked for
            const uint32_t lenp = scratch + 0x800;   // an in-out length
            const uint32_t buf = scratch + 0x1000;   // 1032 bytes of answer
            const uint32_t fence = scratch + 0x1800; // a fenced slot: 4, 64, 4
            const uint32_t work = scratch + 0x2000;  // structs: utsname, kinfo_proc
            // One call at an address, as a guest makes it: r0-r3, then the
            // stack, and every trap it takes answered by the bridge.
            std::string stopped;
            auto callAt = [&](uint32_t addr, const std::vector<uint32_t>& args) -> uint32_t {
                probe.cpu().sp() = stack_top;
                std::vector<uint32_t> regs(args.begin(),
                                           args.begin() + std::min<size_t>(4, args.size()));
                for (size_t i = 4; i < args.size(); ++i)
                    memory.write<uint32_t>(stack_top + static_cast<uint32_t>(i - 4) * 4, args[i]);
                stopped.clear();
                StopReason r = probe.call(addr, regs, 4000000000ull);
                while (r == StopReason::ImportTrap) {
                    const uint32_t idx = probe.stopImport();
                    BridgeResult br = bridge.dispatch(probe, idx);
                    if (!br.handled) {
                        stopped = (idx < loader.imports().size() ? loader.imports()[idx].symbol
                                                                 : std::string("?")) +
                                  ": " + br.error;
                        printf("  stopped: %s\n", stopped.c_str());
                        return 0;
                    }
                    r = probe.run(4000000000ull);
                }
                if (r != StopReason::Returned) {
                    stopped = stopReasonName(r);
                    printf("  stopped: %s\n", stopped.c_str());
                }
                return probe.cpu().r[0];
            };
            auto call = [&](const char* sym, const std::vector<uint32_t>& args) -> uint32_t {
                return callAt(loader.trapForSymbol(sym), args);
            };
            auto errnoCell = [&]() { return call("___error", {}); };
            auto clearErrno = [&]() {
                if (const uint32_t c = errnoCell()) memory.write<uint32_t>(c, 0);
            };
            auto guestErrno = [&]() -> int32_t {
                const uint32_t c = errnoCell();
                return c ? static_cast<int32_t>(memory.read<uint32_t>(c)) : -1;
            };
            auto put = [&](uint32_t at, const std::string& s) {
                memcpy(memory.host(at), s.c_str(), s.size() + 1);
                return at;
            };
            auto fill = [&](uint32_t at, uint32_t n, uint8_t v) { memset(memory.host(at), v, n); };
            // The probe's JSON, as runner.m writes it.
            auto jint = [](long long v) { return std::to_string(v); };
            auto jbool = [](bool v) { return std::string(v ? "true" : "false"); };
            auto jstr = [](const std::string& s) {
                std::string out = "\"";
                for (char ch : s) {
                    if (ch == '"' || ch == '\\') out += '\\';
                    out += ch;
                }
                return out + "\"";
            };
            auto hex = [&](uint32_t at, uint32_t n) {
                std::string out;
                char b[3];
                for (uint32_t i = 0; i < n; ++i) {
                    snprintf(b, sizeof b, "%02x", memory.read<uint8_t>(at + i));
                    out += b;
                }
                return out;
            };
            auto hex32 = [](uint32_t v) {
                char b[16];
                snprintf(b, sizeof b, "\"0x%08x\"", v);
                return std::string(b);
            };
            // DPJMasked: the length and the classes of character in it.
            auto masked = [&](const std::string& s) {
                bool cap = false, small = false, digit = false, space = false, hyphen = false,
                     other = false, beyond = false;
                for (unsigned char ch : s) {
                    if (ch >= 'A' && ch <= 'Z') cap = true;
                    else if (ch >= 'a' && ch <= 'z') small = true;
                    else if (ch >= '0' && ch <= '9') digit = true;
                    else if (ch == ' ') space = true;
                    else if (ch == '-') hyphen = true;
                    else if (ch < 0x80) other = true;
                    else beyond = true;
                }
                std::string classes = std::string(cap ? "A" : "") + (small ? "a" : "") +
                                      (digit ? "9" : "") + (space ? " " : "") + (hyphen ? "-" : "") +
                                      (other ? "." : "") + (beyond ? "u" : "");
                return "{\"length\": " + jint(static_cast<long long>(s.size())) +
                       ", \"classes\": " + jstr(classes) + "}";
            };
            auto cstrAt = [&](uint32_t at, uint32_t cap) {
                const char* p = reinterpret_cast<const char*>(memory.host(at));
                return std::string(p, strnlen(p, cap));
            };
            // A fence: four bytes, the slot, four bytes, all 0xA5 to begin.
            auto fenceArm = [&]() {
                fill(fence, 72, 0xA5);
                return fence + 4;
            };
            auto fenceHex = [&](uint32_t width) {
                return hex(fence, 4) + " " + hex(fence + 4, width) + " " + hex(fence + 4 + width, 4);
            };
            std::string prefix;
            auto report = [&](const std::string& c, const std::string& value,
                              const std::string& bytes = std::string()) {
                printf("DEVICEFACT {\"case\": %s, \"value\": %s%s}\n", jstr(prefix + c).c_str(),
                       value.c_str(), bytes.empty() ? "" : (", \"bytes\": " + jstr(bytes)).c_str());
            };

            // A value as the case's type says, from the bytes a call wrote:
            // 's' a string, 'm' a masked string, 'n' a number, 't' a boot
            // time, 'a' an address, 'b' bytes.
            auto sysctlValue = [&](uint32_t at, uint32_t length, char type) -> std::string {
                switch (type) {
                    case 's': return jstr(cstrAt(at, length));
                    case 'm': return masked(cstrAt(at, length));
                    case 'n':
                        if (length == 4) return jint(static_cast<int32_t>(memory.read<uint32_t>(at)));
                        if (length == 8) return jint(static_cast<int64_t>(memory.read<uint64_t>(at)));
                        return jstr(hex(at, length));
                    case 't': {
                        if (length != 8) return "{\"length\": " + jint(length) + "}";
                        const uint32_t s = memory.read<uint32_t>(at), us = memory.read<uint32_t>(at + 4);
                        return "{\"length\": 8, \"secondsSince2010\": " + jbool(s > 1262304000u) +
                               ", \"microsecondsUnderOne\": " + jbool(us < 1000000u) + "}";
                    }
                    case 'a': {
                        uint64_t v = 0;
                        memcpy(&v, memory.host(at), length < 8 ? length : 8);
                        return "{\"length\": " + jint(length) + ", \"nonzero\": " + jbool(v != 0) +
                               ", \"pageAligned\": " + jbool((v & 0xfff) == 0) + "}";
                    }
                    default: return jstr(hex(at, length));
                }
            };
            // askName in os_machine.m: the length alone, then into a buffer
            // eight bytes longer than it, then into four bytes.
            auto askName = [&](const std::string& name, char type) {
                put(text, name);
                memory.write<uint32_t>(lenp, 0);
                clearErrno();
                const int32_t r1 = static_cast<int32_t>(call("_sysctlbyname", {text, 0, lenp, 0, 0}));
                const int32_t e1 = r1 ? guestErrno() : 0;
                const uint32_t asked = memory.read<uint32_t>(lenp);
                fill(buf, 1032, 0xA5);
                const uint32_t cap = r1 == 0 && asked + 8 <= 1024 ? asked + 8 : 1024;
                memory.write<uint32_t>(lenp, cap);
                clearErrno();
                const int32_t r2 = static_cast<int32_t>(call("_sysctlbyname", {text, buf, lenp, 0, 0}));
                const int32_t e2 = r2 ? guestErrno() : 0;
                const uint32_t got = memory.read<uint32_t>(lenp);
                const bool past_clean = got < cap ? memory.read<uint8_t>(buf + got) == 0xA5 : true;
                std::string four = "null";
                if (r2 == 0 && type != 'b') {
                    const uint32_t slot = fenceArm();
                    memory.write<uint32_t>(lenp, 4);
                    clearErrno();
                    const int32_t r4 = static_cast<int32_t>(call("_sysctlbyname", {text, slot, lenp, 0, 0}));
                    const int32_t e4 = r4 ? guestErrno() : 0;
                    const bool private_value = type == 'm' || type == 't' || type == 'a';
                    four = "{\"returned\": " + jint(r4) + ", \"errno\": " + jint(e4) +
                           ", \"length\": " + jint(memory.read<uint32_t>(lenp)) + ", \"bytes\": " +
                           (private_value ? std::string("null") : jstr(fenceHex(4))) + "}";
                }
                report("os.sysctl." + name,
                       "{\"lengthOnly\": [" + jint(r1) + ", " + jint(e1) + ", " + jint(asked) +
                           "], \"returned\": " + jint(r2) + ", \"errno\": " + jint(e2) +
                           ", \"length\": " + jint(got) + ", \"pastClean\": " + jbool(past_clean) +
                           ", \"value\": " + (r2 == 0 ? sysctlValue(buf, got, type) : "null") +
                           ", \"intoFour\": " + four + "}");
            };

            auto askAll = [&]() {
                static const std::pair<const char*, char> kHw[] = {
                    {"hw.machine", 's'}, {"hw.model", 's'}, {"hw.ncpu", 'n'}, {"hw.activecpu", 'n'},
                    {"hw.availcpu", 'n'}, {"hw.physicalcpu", 'n'}, {"hw.physicalcpu_max", 'n'},
                    {"hw.logicalcpu", 'n'}, {"hw.logicalcpu_max", 'n'}, {"hw.packages", 'n'},
                    {"hw.memsize", 'n'}, {"hw.physmem", 'n'}, {"hw.usermem", 'n'}, {"hw.pagesize", 'n'},
                    {"hw.byteorder", 'n'}, {"hw.cachelinesize", 'n'}, {"hw.l1icachesize", 'n'},
                    {"hw.l1dcachesize", 'n'}, {"hw.l2cachesize", 'n'}, {"hw.l3cachesize", 'n'},
                    {"hw.cpufrequency", 'n'}, {"hw.cpufrequency_max", 'n'}, {"hw.cpufrequency_min", 'n'},
                    {"hw.busfrequency", 'n'}, {"hw.busfrequency_max", 'n'}, {"hw.tbfrequency", 'n'},
                    {"hw.cputype", 'n'}, {"hw.cpusubtype", 'n'}, {"hw.cputhreadtype", 'n'},
                    {"hw.cpufamily", 'n'}, {"hw.cpu64bit_capable", 'n'},
                    {"hw.optional.floatingpoint", 'n'}, {"hw.optional.neon", 'n'},
                    {"hw.optional.neon_hpfp", 'n'}, {"hw.optional.neon_fp16", 'n'},
                    {"hw.optional.watchpoint", 'n'}, {"hw.optional.breakpoint", 'n'},
                    {"hw.optional.armv8_crc32", 'n'}, {"hw.optional.armv8_1_atomics", 'n'},
                    {"hw.optional.64bitops", 'n'}, {"hw.optional.mmx", 'n'}, {"hw.vectorunit", 'n'},
                    {"hw.epoch", 'n'}, {"hw.targettype", 's'},
                    {"kern.ostype", 's'}, {"kern.osrelease", 's'}, {"kern.osrevision", 'n'},
                    {"kern.version", 's'}, {"kern.osversion", 's'}, {"kern.osproductversion", 's'},
                    {"kern.hostname", 'm'}, {"kern.boottime", 't'}, {"kern.maxproc", 'n'},
                    {"kern.maxprocperuid", 'n'}, {"kern.maxfiles", 'n'}, {"kern.maxfilesperproc", 'n'},
                    {"kern.argmax", 'n'}, {"kern.ngroups", 'n'}, {"kern.posix1version", 'n'},
                    {"kern.clockrate", 'b'}, {"kern.usrstack", 'a'}, {"kern.usrstack64", 'a'},
                    {"kern.securelevel", 'n'}, {"kern.job_control", 'n'}, {"kern.saved_ids", 'n'},
                    {"kern.hz", 'n'}, {"kern.stack_size", 'n'}, {"kern.stack_depth_max", 'n'},
                    {"kern.osenvironment", 's'}, {"devprobe.nothing", 'n'}, {"hw", 'b'},
                    {"hw.optional", 'b'},
                };
                for (const auto& [name, type] : kHw) askName(name, type);

                // By number, and what sysctlnametomib makes of a name.
                static const struct {
                    const char* what;
                    uint32_t top, leaf;
                    char type;
                } kMibs[] = {
                    {"hw.machine", 6, 1, 's'},        {"hw.model", 6, 2, 's'},
                    {"hw.ncpu", 6, 3, 'n'},           {"hw.byteorder", 6, 4, 'n'},
                    {"hw.physmem", 6, 5, 'n'},        {"hw.usermem", 6, 6, 'n'},
                    {"hw.pagesize", 6, 7, 'n'},       {"hw.memsize", 6, 24, 'n'},
                    {"hw.availcpu", 6, 25, 'n'},      {"hw.cpufrequency", 6, 15, 'n'},
                    {"hw.busfrequency", 6, 14, 'n'},  {"hw.cachelinesize", 6, 16, 'n'},
                    {"hw.l1icachesize", 6, 17, 'n'},  {"hw.l1dcachesize", 6, 18, 'n'},
                    {"hw.l2cachesize", 6, 20, 'n'},   {"hw.tbfrequency", 6, 23, 'n'},
                    {"kern.ostype", 1, 1, 's'},       {"kern.osrelease", 1, 2, 's'},
                    {"kern.osrevision", 1, 3, 'n'},   {"kern.version", 1, 4, 's'},
                    {"kern.maxproc", 1, 6, 'n'},      {"kern.maxfiles", 1, 7, 'n'},
                    {"kern.argmax", 1, 8, 'n'},       {"kern.hostname", 1, 10, 'm'},
                    {"kern.boottime", 1, 21, 't'},    {"kern.osversion", 1, 65, 's'},
                    {"kern.ngroups", 1, 18, 'n'},     {"kern.posix1version", 1, 17, 'n'},
                    {"kern.usrstack", 1, 35, 'a'},
                };
                const uint32_t mibp = text + 0x200;
                for (const auto& row : kMibs) {
                    memory.write<uint32_t>(mibp, row.top);
                    memory.write<uint32_t>(mibp + 4, row.leaf);
                    memory.write<uint32_t>(lenp, 0);
                    clearErrno();
                    const int32_t r1 = static_cast<int32_t>(call("_sysctl", {mibp, 2, 0, lenp, 0, 0}));
                    const int32_t e1 = r1 ? guestErrno() : 0;
                    const uint32_t asked = memory.read<uint32_t>(lenp);
                    fill(buf, 1032, 0xA5);
                    const uint32_t cap = r1 == 0 && asked + 8 <= 1024 ? asked + 8 : 1024;
                    memory.write<uint32_t>(lenp, cap);
                    clearErrno();
                    const int32_t r2 = static_cast<int32_t>(call("_sysctl", {mibp, 2, buf, lenp, 0, 0}));
                    const int32_t e2 = r2 ? guestErrno() : 0;
                    const uint32_t got = memory.read<uint32_t>(lenp);
                    char name[96];
                    snprintf(name, sizeof name, "os.sysctl.mib:%u,%u(%s)", row.top, row.leaf, row.what);
                    report(name, "{\"lengthOnly\": [" + jint(r1) + ", " + jint(e1) + ", " + jint(asked) +
                                     "], \"returned\": " + jint(r2) + ", \"errno\": " + jint(e2) +
                                     ", \"length\": " + jint(got) + ", \"value\": " +
                                     (r2 == 0 ? sysctlValue(buf, got, row.type) : "null") + "}");
                }
                for (const char* name : {"hw.machine", "hw.ncpu", "hw.memsize", "hw.cputype",
                                         "hw.cpusubtype", "hw.cpufamily", "hw.optional.neon",
                                         "kern.osversion", "kern.osrelease", "devprobe.nothing"}) {
                    fill(buf, 48, 0xA5);
                    memory.write<uint32_t>(lenp, 12);  // CTL_MAXNAME
                    clearErrno();
                    const int32_t r = static_cast<int32_t>(call("_sysctlnametomib", {put(text, name), buf, lenp}));
                    const int32_t e = r ? guestErrno() : 0;
                    const uint32_t n = memory.read<uint32_t>(lenp);
                    std::string mib = "[";
                    for (uint32_t k = 0; r == 0 && k < n && k < 12; ++k)
                        mib += (k ? ", " : "") + jint(static_cast<int32_t>(memory.read<uint32_t>(buf + k * 4)));
                    report(std::string("os.sysctl.nametomib:") + name,
                           "{\"returned\": " + jint(r) + ", \"errno\": " + jint(e) + ", \"count\": " +
                               jint(n) + ", \"mib\": " + mib + "]}");
                }

                // The process's own kinfo_proc.
                {
                    const uint32_t pid = call("_getpid", {});
                    memory.write<uint32_t>(mibp, 1);
                    memory.write<uint32_t>(mibp + 4, 14);
                    memory.write<uint32_t>(mibp + 8, 1);
                    memory.write<uint32_t>(mibp + 12, pid);
                    memory.write<uint32_t>(lenp, 0);
                    clearErrno();
                    const int32_t r1 = static_cast<int32_t>(call("_sysctl", {mibp, 4, 0, lenp, 0, 0}));
                    const int32_t e1 = r1 ? guestErrno() : 0;
                    const uint32_t asked = memory.read<uint32_t>(lenp);
                    fill(work, 492, 0xA5);
                    memory.write<uint32_t>(lenp, 492);
                    clearErrno();
                    const int32_t r2 = static_cast<int32_t>(call("_sysctl", {mibp, 4, work, lenp, 0, 0}));
                    const int32_t e2 = r2 ? guestErrno() : 0;
                    const uint32_t got = memory.read<uint32_t>(lenp);
                    uint32_t nonzero = 0;
                    for (uint32_t k = 0; k < got && k < 492; ++k) nonzero += memory.read<uint8_t>(work + k) != 0;
                    // And the name a crash reporter would read, which p_comm
                    // has to be the same as: the guest's executable.
                    report("os.process.progname",
                           "{\"getprogname\": " + jstr(cstrAt(call("_getprogname", {}), 256)) + "}");
                    report("os.sysctl.mib:kern.proc.pid",
                           "{\"lengthOnly\": [" + jint(r1) + ", " + jint(e1) + ", " + jint(asked) +
                               "], \"returned\": " + jint(r2) + ", \"errno\": " + jint(e2) +
                               ", \"length\": " + jint(got) + ", \"sizeofHere\": 492, \"nonzeroBytes\": " +
                               jbool(nonzero > 0) + ", \"traced\": " +
                               jbool((memory.read<uint32_t>(work + 16) & 0x800) != 0) +
                               ", \"pidIsOwn\": " + jbool(memory.read<uint32_t>(work + 24) == pid) +
                               ", \"comm\": " + jstr(cstrAt(work + 163, 16)) + ", \"ppidIsOne\": " +
                               jbool(memory.read<uint32_t>(work + 416) == 1) + "}");
                }

                // uname, and gethostname into room and into four bytes.
                {
                    fill(work, 5 * 256, 0xA5);
                    clearErrno();
                    const int32_t r = static_cast<int32_t>(call("_uname", {work}));
                    const int32_t e = r ? guestErrno() : 0;
                    report("os.uname", "{\"returned\": " + jint(r) + ", \"errno\": " + jint(e) +
                                           ", \"sysname\": " + jstr(cstrAt(work, 256)) +
                                           ", \"nodename\": " + masked(cstrAt(work + 256, 256)) +
                                           ", \"release\": " + jstr(cstrAt(work + 512, 256)) +
                                           ", \"version\": " + jstr(cstrAt(work + 768, 256)) +
                                           ", \"machine\": " + jstr(cstrAt(work + 1024, 256)) + "}");
                    fill(work, 300, 0xA5);
                    const int32_t hr = static_cast<int32_t>(call("_gethostname", {work, 300}));
                    memory.write<uint8_t>(work + 299, 0);
                    const uint32_t short_host = work + 400;
                    fill(short_host, 4, 0xA5);
                    clearErrno();
                    const int32_t sr = static_cast<int32_t>(call("_gethostname", {short_host, 4}));
                    const int32_t se = sr ? guestErrno() : 0;
                    report("os.gethostname",
                           "{\"returned\": " + jint(hr) + ", \"name\": " +
                               (hr == 0 ? masked(cstrAt(work, 300)) : "null") + ", \"intoFour\": [" +
                               jint(sr) + ", " + jint(se) + ", " +
                               jbool(memchr(memory.host(short_host), 0, 4) != nullptr) + "]}");
                }

                // host_info, the page sizes and the architecture.
                {
                    const uint32_t count = text + 0x300;
                    fill(work, 64, 0xA5);
                    memory.write<uint32_t>(count, 12);
                    const int32_t kr = static_cast<int32_t>(call("_host_info", {0x103, 1, work, count}));
                    std::string words = "[";
                    for (uint32_t i = 0; i < 14; ++i)
                        words += (i ? ", " : "") + hex32(memory.read<uint32_t>(work + i * 4));
                    report("os.host_info.basic",
                           "{\"returned\": " + jint(kr) + ", \"count\": " +
                               jint(memory.read<uint32_t>(count)) + ", \"countAsked\": 12, \"words\": " +
                               words + "]}");
                    fill(work, 64, 0xA5);
                    memory.write<uint32_t>(count, 5);
                    const int32_t kro = static_cast<int32_t>(call("_host_info", {0x103, 1, work, count}));
                    words = "[";
                    for (uint32_t i = 0; i < 7; ++i)
                        words += (i ? ", " : "") + hex32(memory.read<uint32_t>(work + i * 4));
                    report("os.host_info.basic:oldCount",
                           "{\"returned\": " + jint(kro) + ", \"count\": " +
                               jint(memory.read<uint32_t>(count)) + ", \"words\": " + words + "]}");

                    memory.write<uint32_t>(count, 0xA5A5A5A5u);
                    const int32_t kp = static_cast<int32_t>(call("_host_page_size", {0x103, count}));
                    const uint32_t host_page = memory.read<uint32_t>(count);
                    auto word_by_name = [&](const char* name) -> std::string {
                        const uint32_t at = call("_dlsym", {0xFFFFFFFEu, put(text, name)});
                        return at && !Loader::isTrap(at) && memory.regionEnd(at) >= uint64_t(at) + 4
                                   ? jint(memory.read<uint32_t>(at))
                                   : std::string("null");
                    };
                    report("os.pagesize",
                           "{\"host_page_size\": [" + jint(kp) + ", " + jint(host_page) +
                               "], \"vm_page_size\": " + word_by_name("vm_page_size") +
                               ", \"getpagesize\": " + jint(static_cast<int32_t>(call("_getpagesize", {}))) +
                               ", \"sysconf\": " +
                               jint(static_cast<int32_t>(call("_sysconf", {_SC_PAGESIZE}))) +
                               ", \"vm_kernel_page_size\": " + word_by_name("vm_kernel_page_size") + "}");

                    const uint32_t arch = call("_NXGetLocalArchInfo", {});
                    report("os.NXGetLocalArchInfo",
                           arch ? "{\"name\": " + jstr(cstrAt(memory.read<uint32_t>(arch), 64)) +
                                      ", \"cputype\": " + jint(static_cast<int32_t>(memory.read<uint32_t>(arch + 4))) +
                                      ", \"cpusubtype\": " + jint(static_cast<int32_t>(memory.read<uint32_t>(arch + 8))) +
                                      ", \"byteorder\": " + jint(static_cast<int32_t>(memory.read<uint32_t>(arch + 12))) +
                                      ", \"description\": " + jstr(cstrAt(memory.read<uint32_t>(arch + 16), 64)) + "}"
                                : std::string("null"));
                }

                // NSProcessInfo, as the guest's class answers.
                {
                    id info = reinterpret_cast<id (*)(id, SEL)>(objc_msgSend)(
                        (id)objc_getClass("Ios32ProcessInfo"), sel_registerName("processInfo"));
                    using UIntFn = unsigned long (*)(id, SEL);
                    using ULLFn = unsigned long long (*)(id, SEL);
                    report("os.processInfo.machine",
                           "{\"processorCount\": " +
                               jint((long long)reinterpret_cast<UIntFn>(objc_msgSend)(info, sel_registerName("processorCount"))) +
                               ", \"activeProcessorCount\": " +
                               jint((long long)reinterpret_cast<UIntFn>(objc_msgSend)(info, sel_registerName("activeProcessorCount"))) +
                               ", \"physicalMemory\": " +
                               jint((long long)reinterpret_cast<ULLFn>(objc_msgSend)(info, sel_registerName("physicalMemory"))) +
                               "}");
                    struct Version { long major, minor, patch; };
                    const Version v = reinterpret_cast<Version (*)(id, SEL)>(objc_msgSend)(
                        info, sel_registerName("operatingSystemVersion"));
                    id s = reinterpret_cast<id (*)(id, SEL)>(objc_msgSend)(
                        info, sel_registerName("operatingSystemVersionString"));
                    const char* t = reinterpret_cast<const char* (*)(id, SEL)>(objc_msgSend)(
                        s, sel_registerName("UTF8String"));
                    report("os.processInfo.system",
                           "{\"operatingSystemVersionString\": " + jstr(t ? t : "") +
                               ", \"operatingSystemVersion\": [" + jint(v.major) + ", " + jint(v.minor) +
                               ", " + jint(v.patch) + "]}");
                }

                // sysconf.
                static const std::pair<const char*, int> kSysconf[] = {
                    {"_SC_NPROCESSORS_CONF", _SC_NPROCESSORS_CONF}, {"_SC_NPROCESSORS_ONLN", _SC_NPROCESSORS_ONLN},
                    {"_SC_PHYS_PAGES", _SC_PHYS_PAGES},   {"_SC_PAGESIZE", _SC_PAGESIZE},
                    {"_SC_PAGE_SIZE", _SC_PAGE_SIZE},     {"_SC_OPEN_MAX", _SC_OPEN_MAX},
                    {"_SC_ARG_MAX", _SC_ARG_MAX},         {"_SC_CLK_TCK", _SC_CLK_TCK},
                    {"_SC_CHILD_MAX", _SC_CHILD_MAX},     {"_SC_THREAD_STACK_MIN", _SC_THREAD_STACK_MIN},
                    {"_SC_THREAD_KEYS_MAX", _SC_THREAD_KEYS_MAX}, {"_SC_THREAD_THREADS_MAX", _SC_THREAD_THREADS_MAX},
                    {"_SC_LINE_MAX", _SC_LINE_MAX},       {"_SC_HOST_NAME_MAX", _SC_HOST_NAME_MAX},
                    {"_SC_LOGIN_NAME_MAX", _SC_LOGIN_NAME_MAX}, {"_SC_IOV_MAX", _SC_IOV_MAX},
                    {"_SC_NGROUPS_MAX", _SC_NGROUPS_MAX}, {"_SC_STREAM_MAX", _SC_STREAM_MAX},
                    {"_SC_TZNAME_MAX", _SC_TZNAME_MAX},   {"_SC_ATEXIT_MAX", _SC_ATEXIT_MAX},
                    {"_SC_SEM_NSEMS_MAX", _SC_SEM_NSEMS_MAX}, {"_SC_VERSION", _SC_VERSION},
                    {"_SC_THREADS", _SC_THREADS},         {"_SC_MONOTONIC_CLOCK", _SC_MONOTONIC_CLOCK},
                    {"_SC_TIMERS", _SC_TIMERS},           {"_SC_GETPW_R_SIZE_MAX", _SC_GETPW_R_SIZE_MAX},
                    {"_SC_SYMLOOP_MAX", _SC_SYMLOOP_MAX}, {"_SC_RTSIG_MAX", _SC_RTSIG_MAX},
                    {"_SC_SIGQUEUE_MAX", _SC_SIGQUEUE_MAX}, {"_SC_XOPEN_VERSION", _SC_XOPEN_VERSION},
                    {"unknown:9999", 9999},
                };
                for (const auto& [name, which] : kSysconf) {
                    clearErrno();
                    const int32_t v = static_cast<int32_t>(call("_sysconf", {static_cast<uint32_t>(which)}));
                    const int32_t e = guestErrno();
                    report(std::string("os.sysconf.") + name,
                           "{\"value\": " + jint(v) + ", \"errno\": " + jint(e) + "}");
                }

                // getrlimit, getdtablesize and pthread_attr_t's defaults.
                static const std::pair<const char*, int> kLimits[] = {
                    {"RLIMIT_CPU", RLIMIT_CPU},     {"RLIMIT_FSIZE", RLIMIT_FSIZE},
                    {"RLIMIT_DATA", RLIMIT_DATA},   {"RLIMIT_STACK", RLIMIT_STACK},
                    {"RLIMIT_CORE", RLIMIT_CORE},   {"RLIMIT_AS", RLIMIT_AS},
                    {"RLIMIT_RSS", RLIMIT_RSS},     {"RLIMIT_MEMLOCK", RLIMIT_MEMLOCK},
                    {"RLIMIT_NPROC", RLIMIT_NPROC}, {"RLIMIT_NOFILE", RLIMIT_NOFILE},
                    {"unknown:42", 42},
                };
                for (const auto& [name, which] : kLimits) {
                    const uint32_t slot = fenceArm();
                    clearErrno();
                    const int32_t r = static_cast<int32_t>(call("_getrlimit", {static_cast<uint32_t>(which), slot}));
                    const int32_t e = r ? guestErrno() : 0;
                    auto limit = [&](uint64_t v) {
                        return v == 0x7fffffffffffffffull ? std::string("\"infinity\"")
                                                         : jint(static_cast<long long>(v));
                    };
                    report(std::string("os.limits.getrlimit:") + name,
                           "{\"returned\": " + jint(r) + ", \"errno\": " + jint(e) + ", \"cur\": " +
                               (r == 0 ? limit(memory.read<uint64_t>(slot)) : "null") + ", \"max\": " +
                               (r == 0 ? limit(memory.read<uint64_t>(slot + 8)) : "null") + "}",
                           fenceHex(16));
                }
                report("os.limits.getdtablesize",
                       "{\"value\": " + jint(static_cast<int32_t>(call("_getdtablesize", {}))) + "}");
                {
                    const uint32_t attr = work, out = work + 0x100;
                    call("_pthread_attr_init", {attr});
                    auto get = [&](const char* sym) {
                        memory.write<uint32_t>(out, 0xFFFFFFFFu);
                        call(sym, {attr, out});
                        return static_cast<int32_t>(memory.read<uint32_t>(out));
                    };
                    const int32_t stacksize = get("_pthread_attr_getstacksize");
                    const int32_t guardsize = get("_pthread_attr_getguardsize");
                    const int32_t detach = get("_pthread_attr_getdetachstate");
                    const int32_t scope = get("_pthread_attr_getscope");
                    const int32_t inherit = get("_pthread_attr_getinheritsched");
                    const int32_t policy = get("_pthread_attr_getschedpolicy");
                    const int32_t priority = get("_pthread_attr_getschedparam");
                    const int32_t too_small =
                        static_cast<int32_t>(call("_pthread_attr_setstacksize", {attr, 16384 - 4096}));
                    const int32_t not_page =
                        static_cast<int32_t>(call("_pthread_attr_setstacksize", {attr, 16384 + 100}));
                    call("_pthread_attr_destroy", {attr});
                    report("os.limits.pthread_attr",
                           "{\"stacksize\": " + jint(stacksize) + ", \"guardsize\": " + jint(guardsize) +
                               ", \"detachstate\": " + jint(detach) + ", \"scope\": " + jint(scope) +
                               ", \"inheritsched\": " + jint(inherit) + ", \"policy\": " + jint(policy) +
                               ", \"priority\": " + jint(priority) + ", \"PTHREAD_STACK_MIN\": 16384" +
                               ", \"setTooSmall\": " + jint(too_small) + ", \"setNotPage\": " +
                               jint(not_page) + ", \"min_priority\": " +
                               jint(static_cast<int32_t>(call("_sched_get_priority_min", {static_cast<uint32_t>(policy)}))) +
                               ", \"max_priority\": " +
                               jint(static_cast<int32_t>(call("_sched_get_priority_max", {static_cast<uint32_t>(policy)}))) +
                               "}");
                }

                // The signals' dispositions, and the mask and alternate stack.
                {
                    static const char* const kSignals[] = {
                        nullptr,   "SIGHUP",  "SIGINT",    "SIGQUIT", "SIGILL",   "SIGTRAP", "SIGABRT", "SIGEMT",
                        "SIGFPE",  "SIGKILL", "SIGBUS",    "SIGSEGV", "SIGSYS",   "SIGPIPE", "SIGALRM", "SIGTERM",
                        "SIGURG",  "SIGSTOP", "SIGTSTP",   "SIGCONT", "SIGCHLD",  "SIGTTIN", "SIGTTOU", "SIGIO",
                        "SIGXCPU", "SIGXFSZ", "SIGVTALRM", "SIGPROF", "SIGWINCH", "SIGINFO", "SIGUSR1", "SIGUSR2",
                    };
                    std::string rows = "{";
                    for (uint32_t s = 1; s < 32; ++s) {
                        fill(work, 12, 0);
                        const int32_t r = static_cast<int32_t>(call("_sigaction", {s, 0, work}));
                        const uint32_t handler = memory.read<uint32_t>(work);
                        const std::string how = r != 0       ? "\"error\""
                                                : handler == 0 ? "\"default\""
                                                : handler == 1 ? "\"ignore\""
                                                               : "\"handler\"";
                        rows += std::string(s > 1 ? ", " : "") + jstr(kSignals[s]) + ": [" + how + ", " +
                                hex32(memory.read<uint32_t>(work + 8)) + ", " +
                                jbool(memory.read<uint32_t>(work + 4) != 0) + "]";
                    }
                    report("os.signal.dispositions", rows + "}");
                    fill(work, 16, 0);
                    const int32_t pr = static_cast<int32_t>(call("_pthread_sigmask", {1, 0, work}));
                    const int32_t ar = static_cast<int32_t>(call("_sigaltstack", {0, work + 4}));
                    (void)pr;
                    (void)ar;
                    report("os.signal.maskAndStack",
                           "{\"mask\": " + hex32(memory.read<uint32_t>(work)) + ", \"altstackFlags\": " +
                               hex32(memory.read<uint32_t>(work + 12)) + ", \"altstackSize\": " +
                               jint(memory.read<uint32_t>(work + 8)) + "}");
                }

                // Who it runs as; and getpgrp, getsid and getgroups by name.
                {
                    auto byName = [&](const char* name) { return call("_dlsym", {0xFFFFFFFEu, put(text, name)}); };
                    const uint32_t pid = call("_getpid", {});
                    const uint32_t pgrp = byName("getpgrp"), sid = byName("getsid"),
                                   groups = byName("getgroups");
                    report("os.process.ids",
                           "{\"uid\": " + jint(static_cast<int32_t>(call("_getuid", {}))) +
                               ", \"euid\": " + jint(static_cast<int32_t>(call("_geteuid", {}))) +
                               ", \"gid\": " + jint(static_cast<int32_t>(call("_getgid", {}))) +
                               ", \"egid\": " + jint(static_cast<int32_t>(call("_getegid", {}))) +
                               ", \"issetugid\": " + jint(static_cast<int32_t>(call("_issetugid", {}))) +
                               ", \"ppidIsOne\": " + jbool(call("_getppid", {}) == 1) +
                               ", \"pidPositive\": " + jbool(static_cast<int32_t>(pid) > 0) +
                               ", \"pgidIsPid\": " + (pgrp ? jbool(callAt(pgrp, {}) == pid) : "null") +
                               ", \"sidIsPid\": " + (sid ? jbool(callAt(sid, {0}) == pid) : "null") + "}");
                    if (!groups) {
                        printf("DEVICEFACT {\"case\": %s, \"skip\": \"no getgroups by name\"}\n",
                               jstr(prefix + "os.process.groups").c_str());
                    } else {
                        const int32_t ng = static_cast<int32_t>(callAt(groups, {64, work}));
                        std::string gs = "[";
                        for (int32_t k = 0; k < ng && k < 64; ++k)
                            gs += (k ? ", " : "") + jint(static_cast<int32_t>(memory.read<uint32_t>(work + k * 4)));
                        report("os.process.groups", "{\"count\": " + jint(ng) + ", \"groups\": " + gs + "]}");
                    }

                    // Which clocks of later systems the name finds.
                    std::string found = "{";
                    bool first = true;
                    for (const char* name : {"clock_gettime", "clock_gettime_nsec_np", "clock_getres",
                                             "mach_continuous_time", "mach_approximate_time",
                                             "mach_absolute_time", "CACurrentMediaTime", "gettimeofday"}) {
                        found += std::string(first ? "" : ", ") + jstr(name) + ": " + jbool(byName(name) != 0);
                        first = false;
                    }
                    report("os.clock.byName", found + "}");

                    // __udivmoddi4, by name, its remainder into a fence.
                    static const uint64_t kU64[][2] = {{UINT64_MAX, 3},
                                                       {1ULL << 63, 7},
                                                       {5, UINT64_MAX},
                                                       {0x100000000ULL, 0xffffffffULL},
                                                       {0xfedcba9876543210ULL, 0x123456789ULL}};
                    const uint32_t udivmod = byName("__udivmoddi4");
                    for (const auto& ab : kU64) {
                        const uint32_t slot = fenceArm();
                        uint64_t q = 0;
                        if (udivmod) {
                            callAt(udivmod, {static_cast<uint32_t>(ab[0]), static_cast<uint32_t>(ab[0] >> 32),
                                             static_cast<uint32_t>(ab[1]), static_cast<uint32_t>(ab[1] >> 32),
                                             slot});
                            q = probe.cpu().r[0] | (static_cast<uint64_t>(probe.cpu().r[1]) << 32);
                        }
                        char name[96], quotient[32];
                        snprintf(name, sizeof name, "libc.helper.divide.u64:0x%llx,0x%llx",
                                 (unsigned long long)ab[0], (unsigned long long)ab[1]);
                        snprintf(quotient, sizeof quotient, "\"0x%016llx\"", (unsigned long long)q);
                        report(name,
                               std::string("{\"__udivmoddi4\": ") +
                                   (udivmod ? std::string(quotient) : std::string("{\"absent\": true}")) + "}",
                               udivmod ? fenceHex(8) : std::string());
                    }
                    // ...and by nought, as the trap variant asked it on the device
                    // (libc.helper.__udivmoddi4:7,0 and :-7,0): the quotient nought,
                    // the remainder the dividend while its high word is nought and
                    // nought past it, written through the pointer.
                    for (const int64_t a : {int64_t{7}, int64_t{-7}}) {
                        const uint32_t slot = fenceArm();
                        uint64_t q = 0, rest = 0;
                        if (udivmod) {
                            const uint64_t ua = static_cast<uint64_t>(a);
                            callAt(udivmod, {static_cast<uint32_t>(ua), static_cast<uint32_t>(ua >> 32), 0, 0, slot});
                            q = probe.cpu().r[0] | (static_cast<uint64_t>(probe.cpu().r[1]) << 32);
                            rest = memory.read<uint64_t>(slot);
                        }
                        char name[64], value[96];
                        snprintf(name, sizeof name, "libc.helper.__udivmoddi4:%lld,0", static_cast<long long>(a));
                        snprintf(value, sizeof value, "{\"result\": \"0x%016llx\", \"rest\": \"0x%016llx\"}",
                                 (unsigned long long)q, (unsigned long long)rest);
                        report(name, udivmod ? std::string(value) : std::string("{\"absent\": true}"));
                    }
                }
            };

            // As the iPhone 5 the answers were measured on.
            ios32::setGuestMachine("iPhone5,2");
            ios32::setSystemVersionOverride("9.0.2");
            askAll();
            // And as the guest is told by default: the phone of SDK 7.0 on and
            // the version of an app built before iOS 10.
            ios32::setGuestMachine(ios32::guestMachineFor(false, 9.0, true));
            ios32::setSystemVersionOverride("9.3.5");
            prefix = "told.";
            askAll();
            ios32::setGuestMachine(nullptr);
            ios32::setSystemVersionOverride("");
        }
