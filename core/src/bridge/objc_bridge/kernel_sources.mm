// Part of core/src/bridge/objc_bridge.mm: the dispatch sources that the kernel feeds.

// What watches on behalf of one source, from its first resume until it is
// cancelled or the session ends.
//
// A kqueue of its own and not a host dispatch source. libdispatch ends the
// process where a descriptor is closed under a source that watches it, which
// the libdispatch of the guest's day did not do; and a kqueue forgets such a
// descriptor by itself. One for each, since a kqueue keeps one entry for a
// descriptor and two sources may watch the same file for different things.
struct SourceWatch {
    int kernel = -1;
    // Memory pressure has no public filter, so it is libdispatch that says it.
    dispatch_source_t pressure = nullptr;
    std::shared_ptr<std::atomic<uint32_t>> told = std::make_shared<std::atomic<uint32_t>>(0);

    ~SourceWatch() {
        if (kernel >= 0) ::close(kernel);
        if (!pressure) return;
        dispatch_source_cancel(pressure);
        dispatch_release(pressure);
    }
};

// The first resume is when libdispatch gives a source to the kernel, and what
// was done to the file before it is not told (an iPhone 5 on iOS 9;
// tools/devprobe/cases/fw_dispatch_source.m).
void ObjCBridge::installSource(DispatchSource& s) {
    using Kind = DispatchSource::Kind;
    if (s.installed || s.cancelled) return;
    s.installed = true;
    if (s.kind == Kind::Vnode || s.kind == Kind::Proc) {
        auto watch = std::make_shared<SourceWatch>();
        watch->kernel = ::kqueue();
        struct kevent ask;
        EV_SET(&ask, s.handle, s.kind == Kind::Vnode ? EVFILT_VNODE : EVFILT_PROC,
               EV_ADD | EV_CLEAR, s.mask, 0, nullptr);
        const struct timespec at_once = {0, 0};
        if (watch->kernel >= 0 &&
            ::kevent(watch->kernel, &ask, 1, nullptr, 0, &at_once) == 0) {
            s.watch = watch;
            return;
        }
        // A process there is not has ended, and that is what its source is
        // told. Anything else that cannot be watched is never heard of, as
        // there: a source of a descriptor that is not open says nothing.
        if (s.kind == Kind::Proc && errno == ESRCH && (s.mask & NOTE_EXIT)) {
            s.pending |= NOTE_EXIT;
            s.merged = true;
        }
        return;
    }
    if (s.kind == Kind::Memory && s.mask) {
        auto watch = std::make_shared<SourceWatch>();
        dispatch_source_t pressure =
            dispatch_source_create(DISPATCH_SOURCE_TYPE_MEMORYPRESSURE, 0, s.mask,
                                   dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0));
        if (!pressure) return;
        const auto told = watch->told;
        dispatch_source_set_event_handler(pressure, ^{
          told->fetch_or(static_cast<uint32_t>(dispatch_source_get_data(pressure)));
        });
        dispatch_resume(pressure);
        watch->pressure = pressure;
        s.watch = watch;
    }
}

void ObjCBridge::installSourceNamed(uint32_t token) {
    auto it = dispatch_sources_.find(token);
    if (it != dispatch_sources_.end()) installSource(it->second);
}

// What the kernel has said of the source's own since it was last asked, added
// to what its handler is yet to be told. The filter clears itself when read
// (EV_CLEAR) and puts together what comes in between, so two changes made
// while a source was suspended arrive as one with both their flags.
void ObjCBridge::askTheKernel(DispatchSource& s) {
    if (!s.watch) return;
    uint32_t told = s.watch->told->exchange(0);
    if (s.watch->kernel >= 0) {
        struct kevent event;
        const struct timespec at_once = {0, 0};
        if (::kevent(s.watch->kernel, nullptr, 0, &event, 1, &at_once) == 1 &&
            !(event.flags & EV_ERROR))
            told |= event.fflags;
    }
    if (!told) return;
    s.pending |= told;
    s.merged = true;
}
