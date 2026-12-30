// Part of core/src/bridge/objc_bridge.mm: the notifications of notify(3) the guest listens for.

// The notifications the guest listens for with a block or a signal: the
// system's own notify(3) counts them on a queue of the host's, and what it has
// counted is given to the guest here, from the pump. A run for each it was told
// of, on the queue the guest named, with the token for its argument.
void ObjCBridge::watchNotification(int token, NotifyWatch watch) {
    notify_watches_[token] = std::move(watch);
}

void ObjCBridge::endNotification(int token) {
    auto it = notify_watches_.find(token);
    if (it == notify_watches_.end()) return;
    if (it->second.block) ended_watches_.push_back(std::move(it->second));
    notify_watches_.erase(it);
}

void ObjCBridge::pumpNotifications() {
    if (notify_watches_.empty() && ended_watches_.empty()) return;
    // Gathered first: giving a queue its block can start a thread, and a
    // handler can register and cancel.
    std::vector<std::pair<uint32_t, uint32_t>> runs;
    std::vector<uint32_t> over;
    std::vector<int> raised;
    const auto stillOut = [this](NotifyWatch& watch) {
        watch.out.erase(std::remove_if(watch.out.begin(), watch.out.end(),
                                       [this](uint32_t call) { return !blockStillOwed(call); }),
                        watch.out.end());
        return !watch.out.empty();
    };
    for (auto it = ended_watches_.begin(); it != ended_watches_.end();) {
        if (stillOut(*it)) {
            ++it;
            continue;
        }
        over.push_back(it->block);
        it = ended_watches_.erase(it);
    }
    for (auto& [token, watch] : notify_watches_) {
        stillOut(watch);
        for (uint32_t times = watch.told->exchange(0); times; --times) {
            if (watch.signum) {
                raised.push_back(watch.signum);
                continue;
            }
            const uint32_t call = dispatchCall(memory_.read<uint32_t>(watch.block + 12),
                                               {watch.block, static_cast<uint32_t>(token)});
            if (!call) continue;
            watch.out.push_back(call);
            runs.push_back({watch.queue, call});
        }
    }
    for (const auto& [queue, call] : runs) startAsyncBlock(queue, call);
    for (const uint32_t block : over) releaseGuestBlock(block, "a notification, cancelled");
    // By a raise() of the guest's own, which has a stack for the handler.
    for (const int signum : raised) {
        std::string why;
        uint64_t answer = 0;
        if (!callGuestPointer(loader_.trapForSymbol("_raise"), {static_cast<uint32_t>(signum)}, {},
                              &answer, &why))
            NSLog(@"ios32: a notification's signal %d was not taken: %s", signum, why.c_str());
    }
}
