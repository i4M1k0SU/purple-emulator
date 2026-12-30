// Part of core/src/bridge/libc_bridge.mm: LibcBridge::call: signals, processes, links, copyfile and the small POSIX calls.
    case 223: {
    // The alternate stack a thread starts with: none, SS_DISABLE, as a device
    // says. One the guest offers is taken and dropped -- a handler here is
    // entered on the guest's own stack whatever it asked for -- so the old one
    // is the same answer after that too.
    if (sym == "_sigaltstack") {
        a.next();
        if (const uint32_t old = a.next()) {
            if (!range(old, 12)) return bail(sym.c_str());
            memory.write<uint32_t>(old, 0);      // ss_sp
            memory.write<uint32_t>(old + 4, 0);  // ss_size
            memory.write<uint32_t>(old + 8, 4);  // ss_flags: SS_DISABLE
        }
        ret32(cpu, 0);
        return true;
    }
    if (sym == "_sigprocmask" || sym == "_pthread_sigmask" || sym == "_siginterrupt") {
        ret32(cpu, 0);
        return true;
    }
    }  // and on into case 224
    // Sending one, which is a different question from installing a handler for
    // one and has to be answered differently.
    //
    // The signal must never reach the host. This process is the launcher's:
    // kill(getpid(), SIGKILL) out of a crash reporter's last step would take
    // the launcher down with the guest, and every app after it. So the pid is
    // read and the signal is not delivered.
    //
    // sig 0 is not a signal at all but the "is this process there" probe, and
    // that one has a true answer: the guest and the launcher are one process,
    // so its own pid is alive and any other pid is not its to ask about.
    //
    // A real signal aimed at the guest itself goes to the handler the guest
    // has for it, or nowhere where it ignores it or the signal does nothing by
    // itself; see ObjCBridge::raiseAtTheGuest. Any other is the app's end, and
    // is reported as abort is -- as a stop, naming the signal. Answering zero
    // to that one would leave the guest running past the point it decided it
    // could not.
    //
    // pthread_kill is deliberately not here. Its first argument is a thread
    // and not a pid, and it is answered with the rest of the pthread family.
    case 224: {
    if (sym == "_kill" || sym == "_killpg" || sym == "_raise") {
        const bool to_self = sym == "_raise";
        uint32_t pid = to_self ? static_cast<uint32_t>(getpid()) : a.next();
        int sig = static_cast<int32_t>(a.next());
        const bool mine = pid == 0 || pid == static_cast<uint32_t>(getpid());
        if (sig == 0) {
            if (!mine) return fail(ESRCH);
            ret32(cpu, 0);
            return true;
        }
        if (!mine) return fail(EPERM);
        if (sig < 0 || sig >= 32) return fail(EINVAL);
        switch (objc.raiseAtTheGuest(interpreter, sig, err)) {
            case ObjCBridge::Raised::Ends: return false;
            case ObjCBridge::Raised::Entered: resume_ = cpu.pc(); break;
            case ObjCBridge::Raised::GoesOn: ret32(cpu, 0); break;
        }
        return true;
    }
    }  // and on into case 225
    // A timer that would deliver SIGALRM. Nothing here delivers signals -- see
    // sigaction above, which takes a handler and never calls it -- so arming
    // one is arming something that will not go off, and it is answered as
    // armed for the same reason the handler is answered as installed: a caller
    // told the call failed is in a state it has probably never been in, while
    // a timer that never fires is a thing a busy device does anyway. The
    // previous setting is written back as none, because there was none.
    case 225: {
    if (sym == "_setitimer" || sym == "_getitimer" || sym == "_alarm") {
        if (sym == "_alarm") {
            a.next();
            ret32(cpu, 0);  // seconds left on the timer there was not
            return true;
        }
        a.next();
        if (sym == "_setitimer") a.next();
        if (uint32_t old = a.next()) {
            // struct itimerval is two guest timevals, four words.
            if (uint8_t* p = range(old, 16)) memset(p, 0, 16);
        }
        ret32(cpu, 0);
        return true;
    }
    }  // and on into case 226
    // ---- making another process, which this cannot do at all
    //
    // Not "does not yet": must not. fork() duplicates the calling process, and
    // the calling process here is the launcher -- UIKit, the GL contexts, the
    // audio graph, the host threads running other guests -- none of which
    // survives being forked from inside a bridge call. exec() replaces it,
    // which is worse. So every one of these fails, and fails with ENOSYS
    // rather than EAGAIN because ENOSYS names the situation and EAGAIN invites
    // a retry loop.
    //
    // Nothing is lost by refusing, because nothing was ever going to be
    // gained. iOS has never let an app start a subprocess, so no caller of
    // these has ever had one succeed on a device and every one of them has a
    // path for the failure. Five of the six apps that import them carry a Mono
    // runtime -- MONO_ strings all through the binary -- whose process API is
    // reachable only from managed code none of them runs.
    case 226: {
    if (sym == "_fork" || sym == "_vfork" || sym == "_execl" || sym == "_execle" ||
        sym == "_execlp" || sym == "_execv" || sym == "_execve" || sym == "_execvp" ||
        sym == "_posix_spawn" || sym == "_posix_spawnp" || sym == "_setsid") {
        return fail(ENOSYS);
    }
    // POSIX shared memory, refused for the same reason and with the same
    // honesty: there is nobody to share it with. iOS grants shm_open only for
    // a name inside an app group the process is entitled to, and refuses
    // everything else with EPERM -- so a device answers these exactly this way
    // for an app that has no group, which is every app here. The two that
    // import them are Unity builds whose Mono uses shared memory for the
    // handle table it keeps across processes, and which falls back to a
    // private one when the call fails.
    if (sym == "_shm_open" || sym == "_shm_unlink") {
        return fail(EPERM);
    }
    }  // and on into case 227
    // There are no children, so there is nothing to wait for -- which is what
    // ECHILD says, and is true rather than a refusal.
    case 227: {
    if (sym == "_wait" || sym == "_waitpid" || sym == "_wait4" || sym == "_waitid") {
        return fail(ECHILD);
    }
    }  // and on into case 228
    // system(NULL) asks whether there is a shell to run commands with, and the
    // answer is no; system(cmd) then cannot have been called, and -1 is what
    // it gives when it could not make the process.
    case 228: {
    if (sym == "_system" || sym == "_popen") {
        uint32_t cmd = a.next();
        if (sym == "_system" && !cmd) { ret32(cpu, 0); return true; }
        return failWith(ENOSYS, sym == "_system" ? UINT32_MAX : 0);
    }
    }  // and on into case 229
    // Scheduling weight, which belongs to the whole process here rather than
    // to the guest. Nicing it down would slow the launcher's own frame, and
    // nicing it up is not the guest's to ask for; so the request is accepted
    // and dropped, which is the same place a guest ends up on a device whose
    // scheduler ignored it. The read answers the normal priority -- and errno
    // is cleared first, because -1 is a legal priority and a caller of
    // getpriority is required to tell the two apart by errno alone.
    case 229: {
    if (sym == "_getpriority") {
        if (uint32_t cell = errnoCell()) memory.write<int32_t>(cell, 0);
        ret32(cpu, 0);
        return true;
    }
    }  // and on into case 230
    case 230: {
    if (sym == "_setpriority") {
        ret32(cpu, 0);
        return true;
    }
    }  // and on into case 231
    // Terminal control. isatty already answers no for every descriptor the
    // guest can hold -- there is no terminal in this process for it to have
    // one on -- so the only consistent answer here is the one the system gives
    // for a descriptor that is not a terminal.
    case 231: {
    if (sym == "_tcgetattr" || sym == "_tcsetattr" || sym == "_tcflush" ||
        sym == "_tcdrain" || sym == "_tcflow" || sym == "_tcsendbreak" ||
        sym == "_tcgetpgrp" || sym == "_tcsetpgrp") {
        return fail(ENOTTY);
    }
    }  // and on into case 232
    // A second name for a descriptor the guest already has. Passed through,
    // except onto the three the process started with: the guest redirecting
    // its stdout onto a file of its own would be redirecting the launcher's,
    // and everything the host logs after that goes into the guest's file. Same
    // reason fclose refuses them.
    case 232: {
    if (sym == "_dup2") {
        uint32_t from = a.next(), to = a.next();
        if (to <= 2) return fail(EBADF);
        int got = ::dup2(static_cast<int>(from), static_cast<int>(to));
        if (got < 0) return fail(errno);
        fds_.insert(static_cast<uint32_t>(got));
        ret32(cpu, static_cast<uint32_t>(got));
        return true;
    }
    }  // and on into case 233
    // Guest code is never executed as host instructions, so there is no host
    // cache to tell about it.
    case 233: {
    if (sym == "_sys_icache_invalidate" || sym == "_sys_dcache_flush") return true;
    }  // and on into case 234

    // ---- the rest of the filesystem a runtime reaches for
    case 234: {
    if (sym == "_getcwd" || sym == "_getwd") {
        // getwd(buf) is getcwd(buf, MAXPATHLEN) -- that is the whole of it in
        // this libc -- with one difference: where it fails, the reason is
        // left in the buffer as text.
        const bool wd = sym == "_getwd";
        uint32_t buf = a.next(), size = wd ? static_cast<uint32_t>(MAXPATHLEN) : a.next();
        char cwd[PATH_MAX];
        if (!::getcwd(cwd, sizeof cwd)) {
            const int why = errno;
            if (wd && buf) {
                const char* said = strerror(why);
                if (range(buf, strlen(said) + 1)) memory.writeBytes(buf, said, strlen(said) + 1);
                overflow = false;
            }
            return failWith(why, 0);
        }
        // The kernel's answer has followed whatever links the guest went
        // through to get there, its home's included; said back through them,
        // as realpath's is.
        const std::string seen = objc.guestViewOfRealPath(cwd);
        const char* here = seen.c_str();
        size_t n = seen.size();
        // getcwd(NULL, size): the buffer is malloc'd for the caller, as big as
        // the path when size is nought, and the caller frees it. Torque asks
        // that way for its current directory, and answered NULL it builds every
        // path from an empty one, cuts "game/main.cs" down to "main.cs", then
        // measures a directory part that is not there and hands strncpy a
        // length of minus the pointer.
        if (!buf) {
            if (size && n + 1 > size) return failWith(ERANGE, 0);
            buf = heap_.alloc(static_cast<uint32_t>(size ? size : n + 1));
            if (!buf) return failWith(ENOMEM, 0);
            size = static_cast<uint32_t>(size ? size : n + 1);
        }
        if (n + 1 > size) return failWith(ERANGE, 0);
        if (!range(buf, n + 1)) return bail(sym.c_str());
        memory.writeBytes(buf, here, n + 1);
        ret32(cpu, buf);
        return true;
    }
    }  // and on into case 235
    case 235: {
    // The two-path forms: a link and the path it is made at.
    if (sym == "_symlink" || sym == "_link") {
        std::string target = gstr(a.next()), path = gstr(a.next());
        // A symlink's target is stored as written, so it is not translated --
        // it is resolved when the link is followed. A hard link names a file
        // that must exist, and is read the way open reads it.
        if (sym == "_link")
            if (std::string sys; guestSystemPath(target, &sys)) target = sys;
        // Where the link is made is a path like any other the guest makes
        // something at; see mkdir below.
        if (std::string folded; guestHomeFoldedPath(path, &folded)) path = folded;
        const int got = sym == "_symlink" ? ::symlink(target.c_str(), path.c_str())
                                          : ::link(target.c_str(), path.c_str());
        if (got != 0) return fail(errno);
        ret32(cpu, 0);
        return true;
    }
    if (sym == "_chdir" || sym == "_rmdir" || sym == "_unlink" || sym == "_remove") {
        std::string path = gstr(a.next());
        // Through the guest's home first, as mkdir below. A directory changed
        // to is one that is read, so chdir asks what stat asks; the three that
        // remove ask only for the fold.
        if (sym == "_chdir") {
            if (std::string sys; guestSystemPath(path, &sys)) path = sys;
        } else if (std::string folded; guestHomeFoldedPath(path, &folded)) {
            path = folded;
        }
        // Not the directories the guest's home is made of: a device's sandbox
        // answered EPERM for an app's own Documents, Library, tmp and bundle,
        // and here each is a link that would really go. See guestHomeEntry.
        // Asked of the folded path: `<bundle>/../Documents` unfolded is a
        // directory beside the .app, which is none of them.
        if (!(sym == "_chdir") && objc.guestHomeEntry(path)) {
            objc.saidHomeEntryRefused(sym_name.c_str() + 1, path);
            return fail(EPERM);
        }
        int got = sym == "_chdir"    ? ::chdir(path.c_str())
                  : sym == "_rmdir"  ? ::rmdir(path.c_str())
                  : sym == "_unlink" ? ::unlink(path.c_str())
                                     : ::remove(path.c_str());
        if (got != 0) return fail(errno);
        ret32(cpu, 0);
        return true;
    }
    // removefile(path, state, flags): unlink or rmdir by what the path is,
    // and the whole tree under it with REMOVEFILE_RECURSIVE. The flags are the
    // host's own numbers and are handed on as they are. The state is not: it
    // is what removefile_state_alloc answers, which nothing here does, so the
    // only state a guest can be holding is none, and none is what the host is
    // given -- no callbacks, no cancelling, the plain removal.
    if (sym == "_removefile") {
        std::string path = gstr(a.next());
        a.next();
        const uint32_t flags = a.next();
        if (std::string folded; guestHomeFoldedPath(path, &folded)) path = folded;
        // Nor this way; see unlink above.
        if (objc.guestHomeEntry(path)) {
            objc.saidHomeEntryRefused("removefile", path);
            return fail(EPERM);
        }
        if (::removefile(path.c_str(), nullptr, static_cast<removefile_flags_t>(flags)) != 0)
            return fail(errno);
        ret32(cpu, 0);
        return true;
    }
    }  // and on into case 236
    // setxattr(path, name, value, size, position, options).
    //
    // A guest calls this one line after creating its data directory, to set
    // com.apple.MobileBackup -- the "do not back this up" convention Apple
    // began requiring in iOS 5.0.1. Without a bridge the trap aborts
    // -application:didFinishLaunchingWithOptions: and the guest calls exit(0),
    // so the app draws nothing at all and reads from outside as "does not
    // launch".
    //
    // Carried out rather than waved through: the attribute goes on the real
    // file in the guest's own container, which is what the call means and
    // costs nothing. A failure is reported the way the others here report one
    // -- the guest ignores the result, but that is the guest's business.
    case 236: {
    if (sym == "_setxattr") {
        std::string path = gstr(a.next());
        std::string name = gstr(a.next());
        uint32_t value = a.next();
        uint32_t size = a.next();
        uint32_t position = a.next();
        uint32_t options = a.next();
        if (size && !range(value, size)) return bail(sym.c_str());
        int got = ::setxattr(path.c_str(), name.c_str(),
                             size ? memory.host(value) : nullptr, size, position,
                             static_cast<int>(options));
        if (got != 0) return fail(errno);
        ret32(cpu, 0);
        return true;
    }
    }  // and on into case 237
    case 237: {
    if (sym == "_mkdir" || sym == "_chmod") {
        std::string path = gstr(a.next());
        uint32_t mode = a.next();
        // A path through the guest's home is folded as fopen folds it. The
        // bundle there is a link, and the kernel takes `..` from the link's
        // target, so `<bundle>/../Documents/Saves` unfolded is a directory
        // beside the real .app. A port of a desktop engine makes each parent
        // of its save file that way and then opens the file, and the open --
        // folded -- looked in a Documents/Saves that had been made somewhere
        // else. See guestHomeFoldedPath.
        if (std::string folded; guestHomeFoldedPath(path, &folded)) path = folded;
        int got = sym == "_mkdir" ? ::mkdir(path.c_str(), static_cast<mode_t>(mode))
                                  : ::chmod(path.c_str(), static_cast<mode_t>(mode));
        if (got != 0) return fail(errno);
        ret32(cpu, 0);
        return true;
    }
    }  // and on into case 238
    // A named pipe, made for real in the guest's own container.
    //
    // Waved through instead, it would be a path the guest then opens and finds
    // nothing at -- and the failure would land on the open, which names a file
    // rather than the call that was supposed to have created it. Made for
    // real, everything after it behaves the way it does on a device, including
    // the part where a reader blocks until somebody writes: that is the
    // guest's own arrangement to get wrong, and it is not this side's business
    // to protect it from a pipe it asked for.
    case 238: {
    if (sym == "_mkfifo") {
        std::string path = gstr(a.next());
        uint32_t mode = a.next();
        // Through the guest's home, as mkdir.
        if (std::string folded; guestHomeFoldedPath(path, &folded)) path = folded;
        if (::mkfifo(path.c_str(), static_cast<mode_t>(mode)) != 0) return fail(errno);
        ret32(cpu, 0);
        return true;
    }
    }  // and on into case 239
    // Reading and removing what setxattr above writes. The same reasoning: the
    // attribute is on a real file in the guest's own container, so it is read
    // off that file rather than invented, and a name that is not there answers
    // ENOATTR the way the real one does -- which is what a caller testing for
    // the backup-exclusion flag is asking about.
    case 239: {
    if (sym == "_getxattr" || sym == "_fgetxattr") {
        const bool by_fd = sym == "_fgetxattr";
        int fd = 0;
        std::string path;
        if (by_fd) fd = static_cast<int>(a.next());
        else path = gstr(a.next());
        if (std::string folded; guestHomeFoldedPath(path, &folded)) path = folded;
        std::string name = gstr(a.next());
        uint32_t value = a.next(), size = a.next();
        uint32_t position = a.next(), options = a.next();
        // A null buffer is the first half of the two-pass call: it asks how
        // big the attribute is and writes nothing.
        if (value && size && !range(value, size)) return bail(sym.c_str());
        ssize_t got = by_fd ? ::fgetxattr(fd, name.c_str(),
                                          value && size ? memory.host(value) : nullptr,
                                          size, position, static_cast<int>(options))
                            : ::getxattr(path.c_str(), name.c_str(),
                                         value && size ? memory.host(value) : nullptr,
                                         size, position, static_cast<int>(options));
        if (got < 0) return fail(errno);
        ret32(cpu, static_cast<uint32_t>(got));
        return true;
    }
    }  // and on into case 240
    case 240: {
    if (sym == "_removexattr" || sym == "_fremovexattr") {
        int got;
        if (sym == "_fremovexattr") {
            int fd = static_cast<int>(a.next());
            std::string name = gstr(a.next());
            got = ::fremovexattr(fd, name.c_str(), static_cast<int>(a.next()));
        } else {
            std::string path = gstr(a.next());
            if (std::string folded; guestHomeFoldedPath(path, &folded)) path = folded;
            std::string name = gstr(a.next());
            got = ::removexattr(path.c_str(), name.c_str(), static_cast<int>(a.next()));
        }
        if (got != 0) return fail(errno);
        ret32(cpu, 0);
        return true;
    }
    }  // and on into case 241
    // Ownership, which in an app container will refuse and is meant to: a
    // sandboxed process may not give its files away, on a device or here. The
    // call goes through so that the guest is told so by the system rather than
    // by this side guessing which way it would have gone.
    //
    // Except giving a file to itself, which a device allows. The guest is told
    // it is mobile, 501 -- see getuid below -- and the container is the host
    // user's, so chown(path, 501, 501) on its own Application Support was
    // refused here where a phone does nothing and says so. A guest may turn
    // that EPERM into an exception and call exit(0) before its first screen.
    // The guest's ids are its own ids, here as there.
    case 241: {
    if (sym == "_fchown" || sym == "_chown" || sym == "_lchown") {
        constexpr uint32_t kGuestId = 501;  // what getuid and getgid answer
        auto hostUid = [&](uint32_t id) { return id == kGuestId ? ::getuid() : static_cast<uid_t>(id); };
        auto hostGid = [&](uint32_t id) { return id == kGuestId ? ::getgid() : static_cast<gid_t>(id); };
        int got;
        if (sym == "_fchown") {
            int fd = static_cast<int>(a.next());
            const uid_t uid = hostUid(a.next());
            got = ::fchown(fd, uid, hostGid(a.next()));
        } else {
            std::string path = gstr(a.next());
            if (std::string folded; guestHomeFoldedPath(path, &folded)) path = folded;
            uid_t uid = hostUid(a.next());
            gid_t gid = hostGid(a.next());
            got = sym == "_chown" ? ::chown(path.c_str(), uid, gid)
                                  : ::lchown(path.c_str(), uid, gid);
        }
        if (got != 0) return fail(errno);
        ret32(cpu, 0);
        return true;
    }
    }  // and on into case 242
    // utimes on an open file. Same two-word timevals as utimes above, read out
    // of the guest's layout for the same reason.
    case 242: {
    if (sym == "_futimes") {
        int fd = static_cast<int>(a.next());
        uint32_t times = a.next();
        struct timeval tv[2] = {};
        const struct timeval* use = nullptr;
        if (times && memory.isMapped(times) &&
            static_cast<uint64_t>(times) + 16 <= memory.regionEnd(times)) {
            tv[0].tv_sec = memory.read<uint32_t>(times);
            tv[0].tv_usec = memory.read<uint32_t>(times + 4);
            tv[1].tv_sec = memory.read<uint32_t>(times + 8);
            tv[1].tv_usec = memory.read<uint32_t>(times + 12);
            use = tv;
        }
        if (::futimes(fd, use) != 0) return fail(errno);
        ret32(cpu, 0);
        return true;
    }
    }  // and on into case 243
    // Flushing a mapping back to the file behind it, which is exactly what a
    // copy in the arena has to be told to do: see the mmap shim for why a
    // file-backed mapping is a copy here rather than the host's own. Only the
    // shared writable ones have anything to put back; a range that names none
    // of them succeeds having done nothing, which is what msync over a private
    // mapping does on the device too.
    //
    // This used to answer 0 without looking, on the reasoning that nothing was
    // ever going to reach the file so nothing could be out of date. That was
    // true and was the bug: a guest that writes through a shared mapping and
    // msyncs is asking for the file to be brought up to date, and answering
    // success while dropping the write is the one thing worse than failing.
    case 243: {
    if (sym == "_msync") {
        uint32_t addr = a.next(), length = a.next();
        a.next();  // flags: MS_SYNC and MS_ASYNC are the same act here
        for (const FileMapping& m : file_maps_) {
            if (addr >= static_cast<uint64_t>(m.addr) + m.length ||
                m.addr >= static_cast<uint64_t>(addr) + length)
                continue;
            if (flushFileMapping(m) < 0) return fail(errno);
        }
        ret32(cpu, 0);
        return true;
    }
    }  // and on into case 244
    // A file-system control, which is a command number and a buffer whose size
    // only that command knows. That is exactly the shape nothing here can
    // bridge: handing the host's fsctl a guest pointer means letting it read
    // or write as many bytes as the command feels like, on the far side of the
    // window, with no length to bound it by. Refused with the errno a volume
    // that does not implement the control gives, which every caller of this
    // has to have a path for.
    case 244: {
    if (sym == "_fsctl" || sym == "_ffsctl") {
        return fail(ENOTTY);
    }
    }  // and on into case 245
    // The configurable strings, which on Darwin are the per-user temporary and
    // cache directories.
    //
    // The host's answer names this process's container, and this process is
    // the launcher -- so it was the fourth way to be sent outside the guest's
    // own corner of it, after HOME, NSTemporaryDirectory and NSSearchPath*.
    // The first two of those are already rewritten; this one is rewritten the
    // same way, into the same directory, so that a guest that asks in any of
    // the four spellings is given one answer.
    case 245: {
    if (sym == "_confstr") {
        int name = static_cast<int32_t>(a.next());
        uint32_t buf = a.next(), len = a.next();
        char here[PATH_MAX + 1] = {};
        if (::confstr(name, here, sizeof here) == 0) return failWith(errno, 0);
        // _CS_PATH is a list of directories and names no container at all, so
        // it passes through; the two that do are the two rewritten.
        const std::string value =
            name == _CS_PATH ? std::string(here)
                             : objc.guestPathFor(std::string(here));
        const size_t need = value.size() + 1;
        // The count is what would have been needed including the terminator,
        // which is how a caller learns to ask again with more room; what is
        // written is bounded by the room it really has.
        if (buf && len) {
            size_t cap = std::min<size_t>(len, room(buf));
            if (!cap) return failWith(EFAULT, 0);
            size_t n = std::min<size_t>(cap - 1, value.size());
            memory.writeBytes(buf, value.data(), n);
            memory.write<uint8_t>(buf + static_cast<uint32_t>(n), 0);
        }
        ret32(cpu, static_cast<uint32_t>(need));
        return true;
    }
    }  // and on into case 246
    // How much room is left, asked in the POSIX spelling rather than the BSD
    // one statfs above answers. The struct is the one place the two widths
    // differ: the block counts are `unsigned int` on both sides, but the five
    // `unsigned long` members are four bytes over there and eight here, so the
    // whole of it is written field by field into the guest's layout.
    case 246: {
    if (sym == "_statvfs" || sym == "_fstatvfs") {
        struct ::statvfs st {};
        int rc = -1;
        uint32_t out = 0;
        if (sym == "_statvfs") {
            std::string path = gstr(a.next());
            if (std::string folded; guestHomeFoldedPath(path, &folded)) path = folded;
            out = a.next();
            rc = ::statvfs(path.c_str(), &st);
        } else {
            int fd = static_cast<int>(a.next());
            out = a.next();
            rc = ::fstatvfs(fd, &st);
        }
        if (rc != 0) return fail(errno);
        constexpr uint32_t kStatvfsSize = 44;
        if (!range(out, kStatvfsSize)) return bail(sym.c_str());
        const uint32_t f[11] = {
            static_cast<uint32_t>(st.f_bsize),   static_cast<uint32_t>(st.f_frsize),
            static_cast<uint32_t>(st.f_blocks),  static_cast<uint32_t>(st.f_bfree),
            static_cast<uint32_t>(st.f_bavail),  static_cast<uint32_t>(st.f_files),
            static_cast<uint32_t>(st.f_ffree),   static_cast<uint32_t>(st.f_favail),
            static_cast<uint32_t>(st.f_fsid),    static_cast<uint32_t>(st.f_flag),
            static_cast<uint32_t>(st.f_namemax),
        };
        for (int i = 0; i < 11; ++i) memory.write<uint32_t>(out + i * 4, f[i]);
        ret32(cpu, 0);
        return true;
    }
    }  // and on into case 247
    // A file copied whole, with the state object the API insists on.
    //
    // The state is a host allocation and cannot cross, so the guest is given a
    // handle out of the same kind of table its files come from. Nothing here
    // asks the state anything -- copyfile_state_get is not imported by any of
    // these apps -- but the real one is kept rather than a placeholder,
    // because it is what carries the copy's progress and the day something
    // does ask, the answer will be the copy's own.
    case 247: {
    if (sym == "_copyfile_state_alloc" || sym == "_copyfile_state_free" ||
        sym == "_copyfile") {
        auto stateFor = [&](uint32_t h) -> copyfile_state_t {
            uint32_t i = h - kCopyfileStateBase;
            return i < copyfileStates().size() ? copyfileStates()[i] : nullptr;
        };
        if (sym == "_copyfile_state_alloc") {
            copyfile_state_t s = ::copyfile_state_alloc();
            if (!s) return failWith(ENOMEM, 0);
            copyfileStates().push_back(s);
            ret32(cpu, kCopyfileStateBase +
                           static_cast<uint32_t>(copyfileStates().size()) - 1);
            return true;
        }
        if (sym == "_copyfile_state_free") {
            uint32_t h = a.next();
            copyfile_state_t s = stateFor(h);
            if (!s) return failWith(EINVAL, UINT32_MAX);
            ::copyfile_state_free(s);
            copyfileStates()[h - kCopyfileStateBase] = nullptr;
            ret32(cpu, 0);
            return true;
        }
        std::string from = gstr(a.next()), to = gstr(a.next());
        for (std::string* path : {&from, &to})
            if (std::string folded; guestHomeFoldedPath(*path, &folded)) *path = folded;
        copyfile_state_t s = stateFor(a.next());
        uint32_t flags = a.next();
        // The callback flag is the one thing that cannot be honoured: a
        // progress callback is guest code, and calling it from inside a host
        // copy needs the re-entry that lives on the other side of the bridge.
        // Dropped rather than refused, because a copy that happens without
        // reporting its progress is still the copy that was asked for.
        int got = ::copyfile(from.c_str(), to.c_str(), s,
                             static_cast<copyfile_flags_t>(flags));
        if (got != 0) return fail(errno);
        ret32(cpu, 0);
        return true;
    }
    }  // and on into case 248
    // open() with a data-protection class named at the call. The class is
    // dropped: every file the guest makes is already inside this process's
    // container and carries the class the container was given, and there is
    // nothing here that could give one file a stricter one than another.
    // Answered as a plain open so that the file exists, which is what the
    // caller wanted; the descriptor joins the set the other shims act on.
    case 248: {
    if (sym == "_open_dprotected_np") {
        std::string path = gstr(a.next());
        int flags = static_cast<int32_t>(a.next());
        a.next();  // the protection class
        a.next();  // and its flags
        // The mode is variadic and only there when the file may be created,
        // so it is read only then: a fifth word the caller never pushed is
        // whatever the stack was holding.
        const mode_t mode =
            (flags & O_CREAT) ? static_cast<mode_t>(a.next()) : 0;
        int fd = ::open(path.c_str(), flags, mode);
        if (fd < 0) return fail(errno);
        fds_.insert(static_cast<uint32_t>(fd));
        ret32(cpu, static_cast<uint32_t>(fd));
        return true;
    }
    }  // and on into case 249
    // Bytes moved from a file to a socket without passing through the caller.
    // Both are real host descriptors here, so this is the host's own call --
    // only the counts have to be translated, because len is an off_t in and
    // out and travels as two words.
    case 249: {
    if (sym == "_sendfile") {
        int fd = static_cast<int>(a.next());
        int s = static_cast<int>(a.next());
        uint64_t offset = a.next64();
        uint32_t lenp = a.next();
        uint32_t hdtr = a.next();
        a.next();  // flags, which are reserved and must be zero
        if (!lenp || !range(lenp, 8)) return bail(sym.c_str());
        // The header/trailer struct holds guest iovec arrays, whose pointers
        // and lengths are the guest's own two-word entries. Refused rather
        // than half-read: the call means "send these bytes as well", and
        // sending fewer bytes than were asked for is the one outcome the
        // caller cannot detect.
        if (hdtr) return failWith(EINVAL, UINT32_MAX);
        off_t len = static_cast<off_t>(memory.read<uint64_t>(lenp));
        int got = ::sendfile(fd, s, static_cast<off_t>(offset), &len, nullptr, 0);
        memory.write<uint64_t>(lenp, static_cast<uint64_t>(len));
        if (got != 0) return fail(errno);
        ret32(cpu, 0);
        return true;
    }
    }  // and on into case 250
    // How busy the machine is. The host's own, because the guest is running on
    // it and its load is the load the guest is competing with.
    case 250: {
    if (sym == "_getloadavg") {
        uint32_t out = a.next();
        int want = static_cast<int32_t>(a.next());
        if (want < 0 || want > 3) want = 3;
        double avg[3] = {};
        int got = ::getloadavg(avg, want);
        if (got < 0) { ret32(cpu, UINT32_MAX); return true; }
        if (!range(out, static_cast<uint64_t>(got) * 8)) return bail(sym.c_str());
        for (int i = 0; i < got; ++i) {
            uint64_t bits;
            memcpy(&bits, &avg[i], 8);
            memory.write<uint64_t>(out + i * 8, bits);
        }
        ret32(cpu, static_cast<uint32_t>(got));
        return true;
    }
    }  // and on into case 251
    // Both timestamps of a file. `struct timeval` is two 32-bit words on the
    // guest and two 64-bit ones here, so the pair is read out of the guest's
    // layout rather than passed through; a null pointer means "now", which is
    // what utimes itself means by it.
    case 251: {
    if (sym == "_utimes" || sym == "_utime") {
        std::string path = gstr(a.next());
        uint32_t times = a.next();
        // Through the guest's home, as mkdir.
        if (std::string folded; guestHomeFoldedPath(path, &folded)) path = folded;
        struct timeval tv[2] = {};
        const struct timeval* use = nullptr;
        if (times && memory.isMapped(times) &&
            static_cast<uint64_t>(times) + 16 <= memory.regionEnd(times)) {
            if (sym == "_utimes") {
                tv[0].tv_sec = memory.read<uint32_t>(times);
                tv[0].tv_usec = memory.read<uint32_t>(times + 4);
                tv[1].tv_sec = memory.read<uint32_t>(times + 8);
                tv[1].tv_usec = memory.read<uint32_t>(times + 12);
            } else {
                // utime's struct is two plain times, no microseconds.
                tv[0].tv_sec = memory.read<uint32_t>(times);
                tv[1].tv_sec = memory.read<uint32_t>(times + 4);
            }
            use = tv;
        }
        if (::utimes(path.c_str(), use) != 0) return fail(errno);
        ret32(cpu, 0);
        return true;
    }
    }  // and on into case 252
    case 252: {
    if (sym == "_rename") {
        std::string from = gstr(a.next());
        std::string to = gstr(a.next());
        // Each end through the guest's home, as mkdir, and before the question
        // below: `<bundle>/../Documents` names the home's own Documents.
        for (std::string* end : {&from, &to})
            if (std::string folded; guestHomeFoldedPath(*end, &folded)) *end = folded;
        // Neither end may be one of the directories the guest's home is made
        // of: a rename takes the link away, and one onto it replaces it. A
        // device's sandbox answered EPERM. See guestHomeEntry.
        for (const std::string* end : {&from, &to}) {
            if (!objc.guestHomeEntry(*end)) continue;
            objc.saidHomeEntryRefused("rename", *end);
            return fail(EPERM);
        }
        if (::rename(from.c_str(), to.c_str()) != 0) return fail(errno);
        ret32(cpu, 0);
        return true;
    }
    }  // and on into case 253
    case 253: {
    if (sym == "_ftruncate" || sym == "_fsync") {
        uint32_t fd = a.next();
        if (!ownFd(fd)) return fail(EBADF);
        int got = sym == "_fsync" ? ::fsync(static_cast<int>(fd))
                                  : ::ftruncate(static_cast<int>(fd),
                                                static_cast<int32_t>(a.next()));
        if (got != 0) return fail(errno);
        ret32(cpu, 0);
        return true;
    }
    // fchdir(fd): the directory behind a descriptor the guest opened, which
    // is the host's own number.
    if (sym == "_fchdir") {
        const uint32_t fd = a.next();
        if (!ownFd(fd)) return fail(EBADF);
        if (::fchdir(static_cast<int>(fd)) != 0) return fail(errno);
        ret32(cpu, 0);
        return true;
    }
    // sync() answers nothing and schedules every dirty buffer on the machine
    // to be written. The guest's files are the host's and are written when
    // the host writes them; asking that of a whole Mac on an app's behalf is
    // more than the call was ever worth, so it returns.
    if (sym == "_sync") return true;
    }  // and on into case 254
    case 254: {
    if (sym == "_readlink") {
        std::string path = gstr(a.next());
        uint32_t buf = a.next(), size = a.next();
        if (!range(buf, size)) return bail(sym.c_str());
        ssize_t n = ::readlink(path.c_str(), reinterpret_cast<char*>(memory.host(buf)), size);
        if (n < 0) return fail(errno);
        ret32(cpu, static_cast<uint32_t>(n));
        return true;
    }
    }  // and on into case 255
    case 255: {
    if (sym == "_isatty") { a.next(); ret32(cpu, 0); return true; }
    }  // and on into case 256
    // Giving up. Reported as a named failure rather than answered, because
    // there is nothing to return to: a guest that calls this has decided it
    // cannot go on, and the run should say so where it happened.
    case 256: {
    if (sym == "_abort" || sym == "___assert_rtn") {
        // The assertion says which one it is, and until this read them the
        // report was "guest called __assert_rtn" and nothing else -- a stop
        // with no way to tell one assertion in an app from another. The four
        // arguments are __assert_rtn's own: the function, the file, the line
        // and the text of the expression that did not hold.
        std::string what = "guest called " + sym.substr(1);
        if (sym == "___assert_rtn") {
            std::string func = gstr(a.next());
            std::string file = gstr(a.next());
            uint32_t line = a.next();
            std::string expr = gstr(a.next());
            if (!expr.empty() || !file.empty()) {
                what = "guest assertion failed: " + (expr.empty() ? "?" : expr);
                if (!func.empty()) what += " in " + func;
                if (!file.empty()) {
                    // The name alone: these paths are the build machine's and
                    // are longer than the line they would be read on.
                    size_t at = file.find_last_of('/');
                    what += " (" + file.substr(at == std::string::npos ? 0 : at + 1) +
                            ":" + std::to_string(line) + ")";
                }
            }
        }
        // And who called it, because the name of the function that gave up
        // says nothing about why. A guest runtime's abort is reached from a
        // check, and the check is the report: a collector prints "Collecting
        // from unknown thread" to stderr and then comes here, and the two lines
        // are in the log next to each other with nothing tying them together or
        // saying where in the collector it was. r7 is a frame pointer in every
        // one of these images; see guestCallChain.
        what += objc.guestCallChain(cpu.r[7]);
        if (err) *err = what;
        return false;
    }
    }  // and on into case 257
    // Strings the guest is handed and keeps the pointer to, so each lives in a
    // cell of its own rather than in a buffer the next call would rewrite.
    case 257: {
    if (sym == "_strerror" || sym == "_setlocale" || sym == "_nl_langinfo" ||
        sym == "_strsignal") {
        std::string answer;
        if (sym == "_strerror") {
            answer = strerror(static_cast<int32_t>(a.next()));
        } else if (sym == "_strsignal") {
            // The host's names for the host's signal numbers, which are the
            // guest's too: both are Darwin. Nothing here ever delivers one --
            // see the signal section -- but a name for a number is a name for
            // a number, and every caller of this is putting it in a message.
            answer = strsignal(static_cast<int32_t>(a.next()));
        } else if (sym == "_setlocale") {
            // The two locales iOS 9 had, "C" and "POSIX", and no other: a
            // device asked for en_US.UTF-8, ja_JP.UTF-8, ja_JP.SJIS, fr_FR,
            // "UTF-8", "C.UTF-8" or any other name answers NULL and keeps
            // the locale it had (tools/devprobe, cases/libc_locale.m) --
            // there are no locale files on the phone to load one from. So
            // every category is one of the two, and nothing here formats by
            // anything else. A category keeps the name it was set by, and
            // LC_ALL is that name where all six agree and FreeBSD's
            // composite of them in category order where they do not:
            // "C/C/C/POSIX/C/C" after LC_NUMERIC is set to "POSIX".
            const int32_t category = static_cast<int32_t>(a.next());
            const uint32_t asked = a.next();
            constexpr int32_t kCategories = 6;  // LC_COLLATE .. LC_MESSAGES
            if (category < 0 || category > kCategories) return failWith(EINVAL, 0);
            auto name = [&](int32_t c) { return (locale_posix_ >> (c - 1)) & 1 ? "POSIX" : "C"; };
            if (asked) {
                const std::string wanted = gstr(asked);
                // A name for each category, as FreeBSD's setlocale takes them
                // apart: one name for all, a composite of up to six for
                // LC_ALL whose last part fills the rest, or "" for the
                // environment's -- LC_ALL, then the category's own variable,
                // then LANG, then "C".
                std::string names[kCategories + 1];
                auto environment = [&](const char* var) -> std::string {
                    auto it = env_.find(var);
                    if (it != env_.end()) return it->second ? gstr(it->second) : std::string();
                    for (const auto& [key, value] : objc.guestEnvironment())
                        if (key == var) return value;
                    return {};
                };
                static const char* const kVariables[kCategories + 1] = {
                    "LC_ALL", "LC_COLLATE", "LC_CTYPE", "LC_MONETARY", "LC_NUMERIC", "LC_TIME", "LC_MESSAGES"};
                const int32_t first = category ? category : 1, last = category ? category : kCategories;
                if (wanted.empty()) {
                    for (int32_t c = first; c <= last; ++c) {
                        std::string v = environment("LC_ALL");
                        if (v.empty()) v = environment(kVariables[c]);
                        if (v.empty()) v = environment("LANG");
                        names[c] = v.empty() ? "C" : v;
                    }
                } else if (category == 0 && wanted.find('/') != std::string::npos) {
                    int32_t c = 1;
                    for (size_t at = 0; at <= wanted.size() && c <= kCategories;) {
                        const size_t slash = std::min(wanted.find('/', at), wanted.size());
                        names[c++] = wanted.substr(at, slash - at);
                        at = slash + 1;
                        while (at < wanted.size() && wanted[at] == '/') ++at;
                        if (at >= wanted.size()) break;
                    }
                    for (; c <= kCategories; ++c) names[c] = names[c - 1];
                } else {
                    for (int32_t c = first; c <= last; ++c) names[c] = wanted;
                }
                uint8_t posix = locale_posix_;
                for (int32_t c = first; c <= last; ++c) {
                    if (names[c] == "POSIX") posix |= static_cast<uint8_t>(1u << (c - 1));
                    else if (names[c] == "C") posix &= static_cast<uint8_t>(~(1u << (c - 1)));
                    else {
                        // Refused, and nothing changed.
                        ret32(cpu, 0);
                        return true;
                    }
                }
                locale_posix_ = posix;
            }
            if (category) {
                answer = name(category);
            } else if (locale_posix_ == 0 || locale_posix_ == (1u << kCategories) - 1) {
                answer = name(1);
            } else {
                for (int32_t c = 1; c <= kCategories; ++c) answer += std::string(c > 1 ? "/" : "") + name(c);
            }
        } else {
            // The C locale's answers, which are every locale's here (see
            // setlocale), as iOS 9 gave them; an item it has none for is "".
            const uint32_t item = a.next();
            static const char* const kItems[] = {
                "US-ASCII",  // CODESET
                "%a %b %e %H:%M:%S %Y", "%m/%d/%y", "%H:%M:%S", "%I:%M:%S %p",  // D_T_FMT .. T_FMT_AMPM
                "AM", "PM",
                "Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday",
                "Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat",
                "January", "February", "March", "April", "May", "June", "July", "August",
                "September", "October", "November", "December",
                "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec",
                "", "", "", "", "",  // ERA, ERA_D_FMT, ERA_D_T_FMT, ERA_T_FMT, ALT_DIGITS
                ".", "",  // RADIXCHAR, THOUSEP
                "^[yY]", "^[nN]", "yes", "no",  // YESEXPR, NOEXPR, YESSTR, NOSTR
                "",  // CRNCYSTR
                "md",  // D_MD_ORDER
            };
            answer = item < sizeof kItems / sizeof kItems[0] ? kItems[item] : "";
        }
        auto& cell = string_cells_[answer];
        if (!cell) {
            cell = heap_.alloc(static_cast<uint32_t>(answer.size()) + 1);
            if (cell) {
                memory.writeBytes(cell, answer.data(), answer.size());
                memory.write<uint8_t>(cell + static_cast<uint32_t>(answer.size()), 0);
            }
        }
        ret32(cpu, cell);
        return true;
    }
    }  // and on into case 258
    case 258: {
    if (sym == "_getrusage") {
        a.next();
        uint32_t out = a.next();
        // Two timevals and fourteen longs, all of them zero: nothing here
        // meters the guest, and a runtime that reads this is reporting rather
        // than deciding.
        constexpr uint32_t kRusageSize = 72;
        if (!range(out, kRusageSize)) return bail(sym.c_str());
        memset(memory.host(out), 0, kRusageSize);
        ret32(cpu, 0);
        return true;
    }
    }  // and on into case 259
    case 259: {
    if (sym == "_getdtablesize") { ret32(cpu, 256); return true; }
    }  // and on into case 260
    case 260: {
    if (sym == "_getuid" || sym == "_geteuid") { ret32(cpu, 501); return true; }
    // mobile's group, which is its uid again: see the account database below.
    if (sym == "_getgid" || sym == "_getegid") { ret32(cpu, 501); return true; }
    }  // and on into case 261
    case 261: {
    if (sym == "_pthread_equal") {
        ret32(cpu, a.next() == a.next() ? 1 : 0);
        return true;
    }
    }  // and on into case 262
    case 262: {
    if (sym == "_sched_get_priority_max") { a.next(); ret32(cpu, 47); return true; }
    }  // and on into case 263
    case 263: {
    if (sym == "_sched_get_priority_min") { a.next(); ret32(cpu, 15); return true; }
    }  // and on into case 264
    case 264: {
    if (sym == "_posix_memalign") {
        uint32_t out = a.next(), alignment = a.next(), size = a.next();
        if (!range(out, 4)) return bail(sym.c_str());
        if (alignment < 4 || (alignment & (alignment - 1))) return failWith(EINVAL, EINVAL);
        // A block of its own, freeable and known to malloc_size, of the size
        // and on the boundary the device's szone_memalign chose: 32 and 1
        // byte is a tiny block of 16 on 32, 4096 and 100 a small one of 512
        // on a page, 65536 and 5000 a large one of 16384 (an iPhone 5 on iOS
        // 9.0.2, libc.malloc.posix_memalign:<a>,<n>; GuestHeap::memalignBlock).
        // A pointer stepped up inside a larger block was what this answered,
        // which malloc_size knew nothing of and free() could not take back.
        uint32_t p = heap_.memalign(alignment, size);
        if (!p) return failWith(ENOMEM, ENOMEM);
        memory.write<uint32_t>(out, p);
        ret32(cpu, 0);
        return true;
    }
    }  // and on into case 265

    // The page size and the machine's shape, asked for through the other two
    // doors. Same answers as hw.pagesize and hw.ncpu above, for the same
    // reason they are those answers.
    case 265: {
    if (sym == "_getpagesize") { ret32(cpu, 4096); return true; }
    }  // and on into case 266
    case 266: {
    if (sym == "_sysconf") {
        const int name = static_cast<int32_t>(a.next());
        switch (name) {
            case _SC_PAGESIZE: ret32(cpu, 4096); return true;
            case _SC_NPROCESSORS_CONF:
            case _SC_NPROCESSORS_ONLN: ret32(cpu, 2); return true;
            case _SC_OPEN_MAX: ret32(cpu, 256); return true;
            case _SC_PHYS_PAGES:
                ret32(cpu, static_cast<uint32_t>(kGuestMemoryBytes / 4096));
                return true;

            // The names whose answer is the machine's, where this machine is
            // not the guest's. The kernel of a phone took 256 KB of arguments
            // (the Mac's takes 1 MB). A stream holds a descriptor, so there
            // are as many as _SC_OPEN_MAX says there are files. A thread's
            // least stack was 8 KB on the 32-bit ARM, 16 KB on this one.
            case _SC_ARG_MAX: ret32(cpu, 256 * 1024); return true;
            case _SC_STREAM_MAX: ret32(cpu, 256); return true;
            case _SC_THREAD_STACK_MIN: ret32(cpu, 8192); return true;
            // The children one user may have, which Libc reads as getrlimit's
            // RLIMIT_NPROC: a phone's kern.maxprocperuid, 950, where the Mac's
            // is in the thousands.
            case _SC_CHILD_MAX: ret32(cpu, 950); return true;
            // Libc asks the kernel for kern.posix.sem.max, which iOS has not
            // got: ENOENT, as a device says.
            case _SC_SEM_NSEMS_MAX: return fail(ENOENT);
            // And the rest of what an iPhone 5 was asked, as it answered,
            // rather than as whichever host this is: the tick, the library's
            // own limits, and the POSIX versions and options -- -1 with errno
            // left alone for the options iOS 9 had not got (a monotonic clock
            // and timers among them; clock_gettime came in iOS 10).
            case _SC_CLK_TCK: ret32(cpu, 100); return true;
            case _SC_NGROUPS_MAX: ret32(cpu, 16); return true;
            case _SC_LINE_MAX: ret32(cpu, 2048); return true;
            case _SC_TZNAME_MAX:
            case _SC_HOST_NAME_MAX:
            case _SC_LOGIN_NAME_MAX: ret32(cpu, 255); return true;
            case _SC_IOV_MAX: ret32(cpu, 1024); return true;
            case _SC_ATEXIT_MAX: ret32(cpu, INT32_MAX); return true;
            case _SC_THREAD_KEYS_MAX: ret32(cpu, 512); return true;
            case _SC_GETPW_R_SIZE_MAX: ret32(cpu, 4096); return true;
            case _SC_SYMLOOP_MAX: ret32(cpu, 32); return true;
            case _SC_VERSION:
            case _SC_THREADS: ret32(cpu, 200112); return true;
            case _SC_XOPEN_VERSION: ret32(cpu, 600); return true;
            case _SC_THREAD_THREADS_MAX:
            case _SC_MONOTONIC_CLOCK:
            case _SC_TIMERS:
            case _SC_RTSIG_MAX:
            case _SC_SIGQUEUE_MAX: ret32(cpu, UINT32_MAX); return true;
            // And the data model: the guest's int, long and pointer are 32
            // bits and its off_t 64, which is ILP32_OFFBIG and no other. An
            // environment that is not there is -1 with errno left alone.
            case _SC_V6_ILP32_OFFBIG:
            case _SC_XBS5_ILP32_OFFBIG: ret32(cpu, 1); return true;
            case _SC_V6_ILP32_OFF32:
            case _SC_V6_LP64_OFF64:
            case _SC_V6_LPBIG_OFFBIG:
            case _SC_XBS5_ILP32_OFF32:
            case _SC_XBS5_LP64_OFF64:
            case _SC_XBS5_LPBIG_OFFBIG: ret32(cpu, UINT32_MAX); return true;

            // The names the C library answers out of its own headers, or out
            // of something the bridge already hands the guest from the host,
            // and that no device was asked about, so the host is asked: the
            // rest of the POSIX versions and options, and the sizes of the
            // library's own buffers. An option Darwin does not have is -1
            // with errno left alone, which is how a guest tells it from a
            // name it should not have asked.
            case _SC_JOB_CONTROL:
            case _SC_SAVED_IDS:
            case _SC_BC_BASE_MAX:
            case _SC_BC_DIM_MAX:
            case _SC_BC_SCALE_MAX:
            case _SC_BC_STRING_MAX:
            case _SC_COLL_WEIGHTS_MAX:
            case _SC_EXPR_NEST_MAX:
            case _SC_RE_DUP_MAX:
            case _SC_2_VERSION:
            case _SC_2_C_BIND:
            case _SC_2_C_DEV:
            case _SC_2_CHAR_TERM:
            case _SC_2_FORT_DEV:
            case _SC_2_FORT_RUN:
            case _SC_2_LOCALEDEF:
            case _SC_2_SW_DEV:
            case _SC_2_UPE:
            case _SC_ASYNCHRONOUS_IO:
            case _SC_MEMLOCK:
            case _SC_MEMLOCK_RANGE:
            case _SC_MEMORY_PROTECTION:
            case _SC_MESSAGE_PASSING:
            case _SC_PRIORITIZED_IO:
            case _SC_PRIORITY_SCHEDULING:
            case _SC_REALTIME_SIGNALS:
            case _SC_SEMAPHORES:
            case _SC_FSYNC:
            case _SC_SHARED_MEMORY_OBJECTS:
            case _SC_SYNCHRONIZED_IO:
            case _SC_AIO_PRIO_DELTA_MAX:
            case _SC_DELAYTIMER_MAX:
            case _SC_MQ_OPEN_MAX:
            case _SC_MAPPED_FILES:
            case _SC_SEM_VALUE_MAX:
            case _SC_TIMER_MAX:
            case _SC_2_PBS:
            case _SC_2_PBS_ACCOUNTING:
            case _SC_2_PBS_CHECKPOINT:
            case _SC_2_PBS_LOCATE:
            case _SC_2_PBS_MESSAGE:
            case _SC_2_PBS_TRACK:
            case _SC_ADVISORY_INFO:
            case _SC_BARRIERS:
            case _SC_CLOCK_SELECTION:
            case _SC_CPUTIME:
            case _SC_GETGR_R_SIZE_MAX:
            case _SC_MQ_PRIO_MAX:
            case _SC_READER_WRITER_LOCKS:
            case _SC_REGEXP:
            case _SC_SHELL:
            case _SC_SPAWN:
            case _SC_SPIN_LOCKS:
            case _SC_SPORADIC_SERVER:
            case _SC_THREAD_ATTR_STACKADDR:
            case _SC_THREAD_ATTR_STACKSIZE:
            case _SC_THREAD_CPUTIME:
            case _SC_THREAD_DESTRUCTOR_ITERATIONS:
            case _SC_THREAD_PRIO_INHERIT:
            case _SC_THREAD_PRIO_PROTECT:
            case _SC_THREAD_PRIORITY_SCHEDULING:
            case _SC_THREAD_PROCESS_SHARED:
            case _SC_THREAD_SAFE_FUNCTIONS:
            case _SC_THREAD_SPORADIC_SERVER:
            case _SC_TIMEOUTS:
            case _SC_TRACE:
            case _SC_TRACE_EVENT_FILTER:
            case _SC_TRACE_INHERIT:
            case _SC_TRACE_LOG:
            case _SC_TTY_NAME_MAX:
            case _SC_TYPED_MEMORY_OBJECTS:
            case _SC_XOPEN_CRYPT:
            case _SC_XOPEN_ENH_I18N:
            case _SC_XOPEN_LEGACY:
            case _SC_XOPEN_REALTIME:
            case _SC_XOPEN_REALTIME_THREADS:
            case _SC_XOPEN_SHM:
            case _SC_XOPEN_STREAMS:
            case _SC_XOPEN_UNIX:
            case _SC_IPV6:
            case _SC_RAW_SOCKETS:
            case _SC_XOPEN_XCU_VERSION:
            case _SC_SS_REPL_MAX:
            case _SC_TRACE_EVENT_NAME_MAX:
            case _SC_TRACE_NAME_MAX:
            case _SC_TRACE_SYS_MAX:
            case _SC_TRACE_USER_EVENT_MAX:
            case _SC_PASS_MAX: {
                errno = 0;
                const long v = ::sysconf(name);
                if (v == -1) {
                    if (errno) return fail(errno);
                    ret32(cpu, UINT32_MAX);
                    return true;
                }
                // The guest's long is 32 bits: a limit past it is its LONG_MAX.
                ret32(cpu, v > INT32_MAX ? static_cast<uint32_t>(INT32_MAX)
                                         : static_cast<uint32_t>(v));
                return true;
            }

            // What is left is what the kernel of the device counted and this
            // one counts differently, with no record of the device's number
            // (the AIO and semaphore tables), and the numbers that name
            // nothing. Those are EINVAL, as a name that is not one is.
            default: return fail(EINVAL);
        }
    }
    }  // and on into case 267

    // ---- process
    case 267: {
    if (sym == "_getpid") { ret32(cpu, static_cast<uint32_t>(getpid())); return true; }
    }  // and on into case 268
    // Its parent is launchd, which launched it -- the launcher's own parent is
    // whatever started the launcher. And it leads its own process group and
    // session, and is in one group, mobile's: what an iPhone 5 answered, and
    // what getpgrp, getsid and getgroups answer to an app that resolves them
    // by name.
    case 268: {
    if (sym == "_getppid") { ret32(cpu, 1); return true; }
    if (sym == "_getpgrp") { ret32(cpu, static_cast<uint32_t>(getpid())); return true; }
    if (sym == "_getsid") {
        const uint32_t pid = a.next();
        if (pid != 0 && pid != static_cast<uint32_t>(getpid())) return fail(ESRCH);
        ret32(cpu, static_cast<uint32_t>(getpid()));
        return true;
    }
    if (sym == "_getgroups") {
        const int32_t n = static_cast<int32_t>(a.next());
        const uint32_t list = a.next();
        if (n == 0) { ret32(cpu, 1); return true; }
        if (n < 1) return fail(EINVAL);
        if (!range(list, 4)) return bail(sym.c_str());
        memory.write<uint32_t>(list, 501);
        ret32(cpu, 1);
        return true;
    }
    }  // and on into case 269
    // The name a crash reporter puts at the top of its report. The launcher's
    // own would be a lie in every one of them, so the guest's bundle is what
    // answers -- the same name the app list shows.
    //
    // The *guest's*, and that took a while to actually be true: this used to
    // ask +[NSBundle mainBundle], which is host code asking host Foundation
    // and so answered "ios32" in every app. What it costs is not only a wrong
    // line in a crash report. An SDK's licence can be an RSA signature
    // with recovery, and the message it recovers names a process: the licence
    // is bound to the process it may run in, the SDK asks getprogname() for
    // that, and "ios32" is not the name it was signed for. The signature was
    // never the problem; the name was. A guest that identifies itself is a
    // guest that runs.
    //
    // Not cached across sessions: the next app in this process has a different
    // name, and a static here would hand it this one.
    case 269: {
    if (sym == "_getprogname") {
        // The guest's name, from the one place that decides it -- see
        // ObjCBridge::guestProcessName, which -[NSProcessInfo processName]
        // answers out of too.
        ret32(cpu, objc.guestCString(objc.guestProcessName().c_str()));
        return true;
    }
    }  // and on into case 270
    // Arithmetic and small odds and ends, each the host's own.
    case 270: {
    if (sym == "_atoll") {
        uint32_t p = a.next();
        ret64(cpu, range(p, 1) ? atoll(reinterpret_cast<const char*>(memory.host(p))) : 0);
        return true;
    }
    }  // and on into case 271
    case 271: {
    if (sym == "_strcasestr") {
        uint32_t h = a.next(), n = a.next();
        const char* found =
            (range(h, 1) && range(n, 1))
                ? strcasestr(reinterpret_cast<const char*>(memory.host(h)),
                             reinterpret_cast<const char*>(memory.host(n)))
                : nullptr;
        ret32(cpu, found ? h + static_cast<uint32_t>(
                                   found - reinterpret_cast<const char*>(memory.host(h)))
                         : 0);
        return true;
    }
    }  // and on into case 272
    case 272: {
    if (sym == "_strerror_r") {
        int err = static_cast<int>(a.next());
        uint32_t buf = a.next(), len = a.next();
        if (range(buf, len) && len) {
            strerror_r(err, reinterpret_cast<char*>(memory.host(buf)), len);
        }
        ret32(cpu, 0);
        return true;
    }
    }  // and on into case 273
    case 273: {
    if (sym == "_drand48") {
        const double v = drand48();
        // A double comes back in the core pair, low half first.
        uint64_t bits;
        memcpy(&bits, &v, 8);
        ret64(cpu, bits);
        return true;
    }
    }  // and on into case 274
    // The descriptor calls a guest of this era makes around its own files.
    // Each is the host's, on the descriptor the file shims already keep.
    case 274: {
    // A copy of one of the guest's descriptors is the guest's too -- and one of
    // somebody else's is not the guest's to copy, by the rule read applies.
    if (sym == "_dup") {
        const uint32_t fd = a.next();
        if (!ownFd(fd)) return fail(EBADF);
        const int got = ::dup(static_cast<int>(fd));
        if (got < 0) return fail(errno);
        fds_.insert(static_cast<uint32_t>(got));
        ret32(cpu, static_cast<uint32_t>(got));
        return true;
    }
    }  // and on into case 275
    case 275: {
    if (sym == "_flock") {
        int fd = static_cast<int>(a.next());
        const int op = static_cast<int>(a.next());
        // A lock that waits, waited for outside the bridge -- see open.
        if ((op & (LOCK_SH | LOCK_EX)) && !(op & LOCK_NB)) {
            for (;;) {
                const int rc = ::flock(fd, op | LOCK_NB);
                if (rc == 0 || errno != EWOULDBLOCK || objc.isShutDown()) {
                    if (rc != 0) return fail(errno);
                    ret32(cpu, 0);
                    return true;
                }
                objc.yieldGuestTurn(0.01);
            }
        }
        if (::flock(fd, op) != 0) return fail(errno);
        ret32(cpu, 0);
        return true;
    }
    }  // and on into case 276
    case 276: {
    if (sym == "_fchmod") {
        int fd = static_cast<int>(a.next());
        ret32(cpu, static_cast<uint32_t>(fchmod(fd, static_cast<mode_t>(a.next()))));
        return true;
    }
    }  // and on into case 277
    case 277: {
    if (sym == "_pread" || sym == "_pwrite") {
        int fd = static_cast<int>(a.next());
        uint32_t buf = a.next(), len = a.next();
        // off_t is 64 bits and travels as a pair, low half first.
        uint64_t off = a.next();
        off |= static_cast<uint64_t>(a.next()) << 32;
        long done = -1;
        if (range(buf, len)) {
            done = sym == "_pread"
                       ? pread(fd, memory.host(buf), len, static_cast<off_t>(off))
                       : pwrite(fd, memory.host(buf), len, static_cast<off_t>(off));
        }
        ret32(cpu, static_cast<uint32_t>(done));
        return true;
    }
    }  // and on into case 278
    case 278: {
    if (sym == "_pipe") {
        uint32_t out = a.next();
        int fds[2] = {-1, -1};
        int rc = range(out, 8) ? pipe(fds) : -1;
        if (rc == 0) {
            // Deaf to SIGPIPE, as the guest's sockets are (adoptSocket's
            // SO_NOSIGPIPE): a write into a pipe whose reader has gone would
            // otherwise raise the signal in this process, which does not
            // ignore it and would be gone without a line. The write answers
            // EPIPE instead. The flag is the open file's, so a dup of either
            // end carries it.
            ::fcntl(fds[0], F_SETNOSIGPIPE, 1);
            ::fcntl(fds[1], F_SETNOSIGPIPE, 1);
            // Both ends are the guest's, or read and write would refuse them.
            fds_.insert(static_cast<uint32_t>(fds[0]));
            fds_.insert(static_cast<uint32_t>(fds[1]));
            memory.write<uint32_t>(out, static_cast<uint32_t>(fds[0]));
            memory.write<uint32_t>(out + 4, static_cast<uint32_t>(fds[1]));
        }
        ret32(cpu, static_cast<uint32_t>(rc));
        return true;
    }
    }  // and on into case 279
    case 279: {
    if (sym == "_mkstemp") {
        uint32_t tmpl = a.next();
        int fd = -1;
        if (range(tmpl, 1)) fd = mkstemp(reinterpret_cast<char*>(memory.host(tmpl)));
        if (fd >= 0) fds_.insert(static_cast<uint32_t>(fd));
        ret32(cpu, static_cast<uint32_t>(fd));
        return true;
    }
    }  // and on into case 280
    case 280: {
    if (sym == "_writev") {
        // The iovec array is the guest's, two words per entry, and the
        // pointers in it are guest addresses -- so the write is done one
        // entry at a time rather than handed to the host's writev.
        int fd = static_cast<int>(a.next());
        uint32_t vec = a.next(), n = a.next();
        long total = 0;
        for (uint32_t i = 0; i < n && n < 4096; ++i) {
            const uint32_t at = vec + i * 8;
            if (!range(at, 8)) break;
            const uint32_t base = memory.read<uint32_t>(at);
            const uint32_t len = memory.read<uint32_t>(at + 4);
            if (!len) continue;
            if (!range(base, len)) break;
            long got = write(fd, memory.host(base), len);
            if (got <= 0) break;
            total += got;
            if (static_cast<uint32_t>(got) < len) break;
        }
        ret32(cpu, static_cast<uint32_t>(total));
        return true;
    }
    }  // and on into case 281
