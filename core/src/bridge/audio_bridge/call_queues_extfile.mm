// Part of core/src/bridge/audio_bridge.mm: AudioBridge::call()'s chain: AudioQueue and ExtAudioFile.
    // ------------------------------------------------------- AudioQueue
    // Making, freeing and listening to a queue or its buffers, off the bridge's
    // section and with no lock of this side's held. iOS 16's AudioToolbox has
    // one lock for all of the process's queues, and holds it while a queue
    // that renders offline is in its callback, which is the guest's and comes
    // back into the section: a thread that waited for the lock inside the
    // section had the two wait for each other. Measured on iOS 16.4: of the
    // calls here, New, Allocate, Free, Dispose, AddPropertyListener and
    // OfflineRender wait, and Stop and Reset of a queue that plays (which lend
    // the turn as well). Enqueue does not. iOS 27 has no such lock.
    auto offTheSection = [&](auto&& call) {
        HostCall off(objc);
        return call();
    };
    auto freeHostBuffers = [&](AudioQueueRef host, std::initializer_list<AudioQueueBufferRef> gone) {
        offTheSection([&] {
            for (AudioQueueBufferRef b : gone)
                if (b) AudioQueueFreeBuffer(host, b);
            return 0;
        });
    };
    // A guest buffer's own on the host, with room for `descs` packet
    // descriptions, made if it has none or less. `head` is the one for the
    // first half of an enqueue made as two, with the room the other has.
    auto hostBuffer = [&](GuestQueue* q, uint32_t gbuf, uint32_t descs, bool head = false) -> OSStatus {
        auto find = [&]() -> GuestQueue::Buffer* {
            for (auto& c : q->buffers)
                if (c.guest == gbuf) return &c;
            return nullptr;
        };
        AudioQueueRef host = nullptr;
        uint32_t capacity = 0;
        {
            std::lock_guard<AudioLock> lock(q->mu);
            GuestQueue::Buffer* b = find();
            if (!b || !q->host) return kAudio_ParamError;
            if (head ? b->head != nullptr : b->host && b->descs >= descs) return noErr;
            host = q->host;
            capacity = b->capacity;
            if (head) descs = b->descs;
        }
        AudioQueueBufferRef made = nullptr;
        const OSStatus st = offTheSection([&] {
            return descs ? AudioQueueAllocateBufferWithPacketDescriptions(host, capacity, descs, &made)
                         : AudioQueueAllocateBuffer(host, capacity, &made);
        });
        if (st != noErr) return st;
        AudioQueueBufferRef old = made, old_head = nullptr;
        {
            std::lock_guard<AudioLock> lock(q->mu);
            // Disposed of meanwhile, and its buffers with it.
            if (!q->host) return kAudio_ParamError;
            GuestQueue::Buffer* b = find();
            if (b && head) {
                std::swap(b->head, old);
            } else if (b) {
                std::swap(b->host, old);
                std::swap(b->head, old_head);
                b->descs = descs;
            }
        }
        freeHostBuffers(host, {old, old_head});
        return noErr;
    };
    if (sym == "_AudioQueueNewOutput") {
        ++calls_;
        uint32_t fmt = a.u();
        uint32_t cb = a.u(), user = a.u();
        a.u();  // the run loop the guest wants its callback on
        a.u();  // and the mode
        a.u();  // flags, reserved and always zero
        uint32_t out = a.u();
        if (!fmt) { ret(kAudio_ParamError); return true; }
        auto* q = new GuestQueue();
        // The stream description is all scalars with the Float64 first, so it
        // is the same forty bytes on both sides.
        memcpy(&q->format, memory.host(fmt), sizeof q->format);
        if (normalisePackedPCM(q->format)) {
            // mBytesPerPacket at 16, mFramesPerPacket at 20, mBytesPerFrame at 24.
            NSLog(@"ios32: an audio queue's PCM said %u bytes a frame and %u bytes in a packet "
                  @"of %u frames for %u x %u bits; made %u bytes a frame, one frame a packet",
                  memory.read<uint32_t>(fmt + 24), memory.read<uint32_t>(fmt + 16),
                  memory.read<uint32_t>(fmt + 20), q->format.mChannelsPerFrame,
                  q->format.mBitsPerChannel, q->format.mBytesPerFrame);
        }
        // Linear PCM of no rate is made at 44100 Hz, as iOS 9 makes it; see
        // giveQueueItsRate.
        giveQueueItsRate(q->format);
        q->callback = cb;
        q->user = user;
        // No run loop is asked for, and the guest's choice is ignored on
        // purpose: what arrives on the callback thread is only a note that a
        // buffer is free, which costs a mutex. Handing the guest its callback
        // there instead would put guest code on whichever thread CoreAudio
        // chose, and there is one register file. pumpQueues does that part.
        OSStatus st = offTheSection([&] {
            return AudioQueueNewOutput(&q->format, queueBufferDone, q, nullptr, nullptr, 0, &q->host);
        });
        if (st != noErr) {
            // Said, because the guest seldom checks: its buffers then come
            // back null and the first sign of it is a read into nothing.
            const uint32_t id = q->format.mFormatID;
            NSLog(@"ios32: AudioQueueNewOutput refused %d for '%c%c%c%c' at %.0f Hz, "
                  @"%u channel(s), %u bytes a packet, %u frames a packet",
                 static_cast<int>(st), (id >> 24) & 0xFF, (id >> 16) & 0xFF,
                 (id >> 8) & 0xFF, id & 0xFF, q->format.mSampleRate,
                 static_cast<unsigned>(q->format.mChannelsPerFrame),
                 static_cast<unsigned>(q->format.mBytesPerPacket),
                 static_cast<unsigned>(q->format.mFramesPerPacket));
            delete q;
            if (out) memory.write<uint32_t>(out, 0);
            ret(static_cast<uint32_t>(st));
            return true;
        }
        queues_.push_back(q);
        if (out) memory.write<uint32_t>(out, token(q->host));
        // Silent at the speaker for a crawl; see audio_mute.h.
        if (guestAudioMuted()) AudioQueueSetParameter(q->host, kAudioQueueParam_Volume, 0.0f);
        // A format id reads as four characters big-endian, which is the order
        // its bytes are not in on this host.
        const uint32_t id = q->format.mFormatID;
        const char fourcc[5] = {char(id >> 24), char(id >> 16), char(id >> 8),
                                char(id), 0};
        NSLog(@"ios32: AudioQueue %u: %g Hz, %u ch, format %s, %u bits",
              token(q->host), q->format.mSampleRate, q->format.mChannelsPerFrame,
              fourcc, q->format.mBitsPerChannel);
        ret(noErr);
        return true;
    }
    // Recording. The same queue object as an output one, over CoreAudio's
    // input queue, with the session put into a category that may record --
    // an app of this era set its category through AudioSessionSetProperty,
    // and a playback-only session would have the queue capture silence.
    if (sym == "_AudioQueueNewInput") {
        ++calls_;
        uint32_t fmt = a.u();
        uint32_t cb = a.u(), user = a.u();
        a.u();  // the run loop
        a.u();  // and the mode
        a.u();  // flags, reserved
        uint32_t out = a.u();
        if (!fmt) { ret(kAudio_ParamError); return true; }
        auto* q = new GuestQueue();
        memcpy(&q->format, memory.host(fmt), sizeof q->format);
        normalisePackedPCM(q->format);
        q->callback = cb;
        q->user = user;
        q->input = true;
        q->stamp_at = heap.alloc(sizeof(AudioTimeStamp));
        // From here a recording category is what the guest asked for and is
        // given as such; see AudioSessionSetProperty.
        records_ = true;
        AVAudioSession* session = [AVAudioSession sharedInstance];
        if (![session.category isEqualToString:AVAudioSessionCategoryPlayAndRecord] &&
            ![session.category isEqualToString:AVAudioSessionCategoryRecord]) {
            NSError* e = nil;
            [session setCategory:AVAudioSessionCategoryPlayAndRecord
                     withOptions:AVAudioSessionCategoryOptionDefaultToSpeaker
                           error:&e];
        }
        OSStatus st = offTheSection([&] {
            return AudioQueueNewInput(&q->format, queueInputDone, q, nullptr, nullptr, 0, &q->host);
        });
        if (st != noErr || !q->stamp_at) {
            NSLog(@"ios32: an AudioQueue that records was refused: %d, for %g Hz, %u ch, format %#x, "
                  @"flags %#x, %u bits, %u bytes a frame",
                  (int)st, q->format.mSampleRate, q->format.mChannelsPerFrame, q->format.mFormatID,
                  q->format.mFormatFlags, q->format.mBitsPerChannel, q->format.mBytesPerFrame);
            if (q->stamp_at) heap.free(q->stamp_at);
            delete q;
            if (out) memory.write<uint32_t>(out, 0);
            ret(static_cast<uint32_t>(st != noErr ? st : kAudio_MemFullError));
            return true;
        }
        queues_.push_back(q);
        if (out) memory.write<uint32_t>(out, token(q->host));
        const uint32_t id = q->format.mFormatID;
        const char fourcc[5] = {char(id >> 24), char(id >> 16), char(id >> 8), char(id), 0};
        NSLog(@"ios32: AudioQueue %u records: %g Hz, %u ch, format %s, %u bits",
              token(q->host), q->format.mSampleRate, q->format.mChannelsPerFrame, fourcc,
              q->format.mBitsPerChannel);
        ret(noErr);
        return true;
    }
    // The device's own clock, which a guest lines an input queue's timestamps
    // up against. An AudioTimeStamp is the same sixty-four bytes on both sides.
    if (sym == "_AudioQueueDeviceGetCurrentTime") {
        ++calls_;
        GuestQueue* gq = queueFor(a.u());
        const uint32_t out_time = a.u();
        if (!gq || !out_time || !memory.isWritable(out_time) ||
            static_cast<uint64_t>(out_time) + sizeof(AudioTimeStamp) > memory.regionEnd(out_time)) {
            ret(kAudio_ParamError);
            return true;
        }
        ret(static_cast<uint32_t>(
            AudioQueueDeviceGetCurrentTime(gq->host, static_cast<AudioTimeStamp*>(ptr(out_time)))));
        return true;
    }
    // Both allocators, because the second is the first with room for packet
    // descriptions set aside up front. A compressed stream needs that room --
    // the descriptions say where each packet starts and how long it is -- and
    // an app that means to send them asks for it here rather than at the
    // enqueue. Six of the staged apps import this form and nothing answered
    // it; the enqueue path already knows what to do with the descriptions
    // once they are there.
    if (sym == "_AudioQueueAllocateBuffer" ||
        sym == "_AudioQueueAllocateBufferWithPacketDescriptions") {
        ++calls_;
        const bool with_descs =
            sym == "_AudioQueueAllocateBufferWithPacketDescriptions";
        GuestQueue* q = queueFor(a.u());
        uint32_t size = a.u();
        uint32_t ndescs = with_descs ? a.u() : 0;
        uint32_t out = a.u();
        if (!q || !size) { ret(kAudio_ParamError); return true; }
        GuestQueue::Buffer b;
        b.capacity = size;
        b.data = heap.alloc(size);
        b.guest = heap.alloc(28);
        // Out of guest memory. Said to the guest as a null buffer and a memory
        // error, as AudioToolbox says it, rather than leaving the guest's slot
        // as it was: a guest that does not check reads its buffer through the
        // slot, and a stale or null one is better than a stale live one.
        if (!b.data || !b.guest) {
            if (b.data) heap.free(b.data);
            if (b.guest) heap.free(b.guest);
            if (out) memory.write<uint32_t>(out, 0);
            ret(static_cast<uint32_t>(kAudio_MemFullError));
            return true;
        }
        // An AudioStreamPacketDescription is sixteen bytes on both sides: an
        // SInt64 offset, which is eight-byte aligned in either ABI, and two
        // UInt32s after it.
        uint32_t descs_at = 0;
        if (ndescs) {
            if (ndescs > (1u << 20)) { ret(kAudio_ParamError); return true; }
            descs_at = heap.alloc(ndescs * 16);
            if (!descs_at) { ret(kAudio_ParamError); return true; }
            memset(memory.host(descs_at), 0, ndescs * 16);
        }
        memset(memory.host(b.data), 0, size);
        memory.write<uint32_t>(b.guest + 0, size);  // mAudioDataBytesCapacity
        memory.write<uint32_t>(b.guest + 4, b.data);
        memory.write<uint32_t>(b.guest + 8, 0);  // mAudioDataByteSize
        memory.write<uint32_t>(b.guest + 12, 0);
        memory.write<uint32_t>(b.guest + 16, ndescs);  // mPacketDescriptionCapacity
        memory.write<uint32_t>(b.guest + 20, descs_at);
        b.own_room = ndescs;
        b.own_at = descs_at;
        memory.write<uint32_t>(b.guest + 24, 0);  // mPacketDescriptionCount
        // The host counterpart waits for the first enqueue, which is where the
        // packet descriptions the guest wants to send with it become known --
        // a buffer allocated without room for them cannot carry a VBR format.
        std::lock_guard<AudioLock> lock(q->mu);
        q->buffers.push_back(b);
        if (out) memory.write<uint32_t>(out, b.guest);
        ret(noErr);
        return true;
    }
    // Both forms, because they differ only in what follows the packet
    // descriptions. The trim counts are the reason an app reaches for the
    // second one: they are how a compressed stream is played gaplessly.
    if (sym == "_AudioQueueEnqueueBuffer" ||
        sym == "_AudioQueueEnqueueBufferWithParameters") {
        ++calls_;
        const bool with_params = sym == "_AudioQueueEnqueueBufferWithParameters";
        GuestQueue* q = queueFor(a.u());
        uint32_t gbuf = a.u();
        uint32_t ndescs = a.u(), descs = a.u();
        uint32_t trim_start = 0, trim_end = 0, nparams = 0, params = 0;
        uint32_t start_time = 0, actual_start = 0;
        if (with_params) {
            trim_start = a.u();
            trim_end = a.u();
            nparams = a.u();
            params = a.u();
            start_time = a.u();
            actual_start = a.u();
        }
        if (!q || !gbuf) { ret(kAudio_ParamError); return true; }
        // Its host buffer first, which is made without the lock: see
        // hostBuffer. Room enough for whichever way the descriptions arrive,
        // the buffer's own capacity rather than this enqueue's count, because
        // the next enqueue on the same buffer may carry more and another
        // buffer drops what is in it.
        uint32_t own_room = 0;
        {
            std::lock_guard<AudioLock> lock(q->mu);
            for (auto& c : q->buffers)
                if (c.guest == gbuf) own_room = c.own_room;
        }
        const uint32_t want_descs = ndescs && !q->input ? ndescs : own_room;
        if (const OSStatus st = hostBuffer(q, gbuf, want_descs); st != noErr) {
            ret(static_cast<uint32_t>(st));
            return true;
        }
        // And the half that goes first, where this one may have to go as two;
        // see where it is split. No more of them than are brought are passed on.
        const size_t brought = ndescs ? ndescs : std::min(memory.read<uint32_t>(gbuf + 24), own_room);
        if (!q->input && brought * sizeof(AudioStreamPacketDescription) > kStuckDescBytesAbove)
            hostBuffer(q, gbuf, 0, true);
        // Held across the whole exchange: CoreAudio's thread walks this same
        // list looking for the buffer it has just finished with.
        std::lock_guard<AudioLock> lock(q->mu);
        // A queue being disposed of is one no longer: see _AudioQueueDispose,
        // which takes it out of the record before CoreAudio frees anything.
        if (!q->host) { ret(kAudio_ParamError); return true; }
        GuestQueue::Buffer* b = nullptr;
        for (auto& c : q->buffers)
            if (c.guest == gbuf) b = &c;
        if (!b || !b->host) { ret(kAudio_ParamError); return true; }
        if (q->input) {
            // A recording queue is given a buffer to fill, not samples to play:
            // the host buffer goes back to CoreAudio empty, with room for the
            // packet descriptions a compressed capture writes.
            b->host->mAudioDataByteSize = 0;
            ret(static_cast<uint32_t>(AudioQueueEnqueueBuffer(q->host, b->host, 0, nullptr)));
            return true;
        }
        uint32_t filled = memory.read<uint32_t>(gbuf + 8);
        if (filled > b->capacity) filled = b->capacity;
        // A buffer may carry its own packet descriptions rather than be handed
        // them. AudioQueueEnqueueBuffer's own rule is that a guest which
        // allocated the buffer with room for descriptions fills
        // mPacketDescriptions and mPacketDescriptionCount and passes zero here.
        // A compressed stream with no packet boundaries is not a stream the
        // queue can parse, so without them an offline render produces
        // near-silence.
        //
        // The room and the array are the ones this side allocated, not what the
        // struct says now: both are the queue's to set and the guest's only to
        // read, and a struct the guest has written over says anything -- a
        // count of thirty million, once, and a copy that ran off the end of
        // guest memory.
        const uint32_t own_at = b->own_at;
        uint32_t own_count = memory.read<uint32_t>(gbuf + 24);
        if (own_count > own_room) own_count = own_room;
        // A budget of its own, for the reason the texture uploads have one:
        // what matters about a queue is not the thousandth buffer but the
        // moment the guest stops handing them over, and the general trace is
        // spent long before a track has played once. When music goes silent,
        // the question -- did the guest stop enqueueing, or did it enqueue
        // silence -- is one line each way.
        {
            static uint32_t told = 0;
            if (told < 160) {
                ++told;
                NSLog(@"ios32: AudioQueue %u <- buffer %#x, %u of %u bytes "
                      @"in %u packet(s), %u of them the buffer's own",
                      token(q->host), gbuf, filled, b->capacity,
                      ndescs ? ndescs : own_count, own_count);
            }
        }
        const uint8_t* src = static_cast<const uint8_t*>(memory.host(b->data));
        memcpy(b->host->mAudioData, src, filled);
        b->host->mAudioDataByteSize = filled;
        // An AudioStreamPacketDescription is sixteen bytes in either ABI: an
        // SInt64 that is four-byte aligned on 32-bit iOS and eight-byte
        // aligned here, followed by two UInt32s -- so twenty at four and
        // twenty-four at eight would be the shape if it were three members of
        // eight, four and four, and it is not. It copies as it stands.
        static_assert(sizeof(AudioStreamPacketDescription) == 16,
                      "the guest's descriptions are copied as they stand");
        b->host->mPacketDescriptionCount = 0;
        if (!ndescs && own_count && own_at && b->host->mPacketDescriptions) {
            uint32_t n = own_count;
            if (n > b->host->mPacketDescriptionCapacity)
                n = b->host->mPacketDescriptionCapacity;
            if (const void* from = ptr(own_at)) {
                memcpy(b->host->mPacketDescriptions, from,
                       static_cast<size_t>(n) * sizeof(AudioStreamPacketDescription));
                b->host->mPacketDescriptionCount = n;
            }
        }
        // Descriptions the guest handed over separately go into the buffer's
        // own as well, which was made with room for them, so that every
        // enqueue arrives in one shape and the split below has one array to
        // cut.
        uint32_t pass_descs = ndescs;
        const AudioStreamPacketDescription* pass_at =
            static_cast<const AudioStreamPacketDescription*>(ptr(descs));
        if (ndescs && pass_at && b->host->mPacketDescriptions &&
            ndescs <= b->host->mPacketDescriptionCapacity) {
            memcpy(b->host->mPacketDescriptions, pass_at,
                   static_cast<size_t>(ndescs) * sizeof(AudioStreamPacketDescription));
            b->host->mPacketDescriptionCount = ndescs;
            pass_descs = 0;
            pass_at = nullptr;
        }
        // Of a format that is decoded by its packets, only the descriptions
        // that describe one go on, and a buffer left with none does not: see
        // keepPlayablePackets. The guest is told the buffer was empty, which
        // is what it was, and the queue is not handed something its start
        // never returns from. A format of constant packets has no use for
        // descriptions and is passed as it came.
        std::vector<AudioStreamPacketDescription> passed;
        if (!q->format.mBytesPerPacket || !q->format.mFramesPerPacket) {
            const uint32_t had = pass_descs ? pass_descs : b->host->mPacketDescriptionCount;
            uint32_t kept = had;
            if (pass_descs && pass_at) {
                passed.assign(pass_at, pass_at + pass_descs);
                kept = keepPlayablePackets(passed.data(), pass_descs, filled);
                pass_descs = kept;
                pass_at = passed.data();
            } else if (had) {
                kept = keepPlayablePackets(b->host->mPacketDescriptions, had, filled);
                b->host->mPacketDescriptionCount = kept;
            }
            if (kept != had) {
                static uint32_t dropped_told = 0;
                if (dropped_told < 16) {
                    ++dropped_told;
                    NSLog(@"ios32: AudioQueue %u <- buffer %#x: %u of %u packet "
                          @"description(s) name no bytes of its %u and are dropped%s",
                          token(q->host), gbuf, had - kept, had, filled,
                          kept ? "" : "; nothing is left to enqueue");
                }
            }
            if (had && !kept) {
                ret(static_cast<uint32_t>(kAudioQueueErr_BufferEmpty));
                return true;
            }
        }
        // One buffer of 993 to 1008 compressed packets is one the queue never
        // starts: its converter thread copies the descriptions into memory from
        // CoreAudio's real-time allocator, and a request of 15,888 to 16,128
        // bytes -- the top quarter-kilobyte of one of its size tiers -- spins
        // there for good, holding the lock AudioQueueStart waits on. Measured
        // outside Purple Emulator, on the iOS 27 simulator: 992 packets and
        // 1009 play. Such a buffer goes to the queue as two, each with the
        // whole of the data and half of the packets; the first one's completion
        // is not the guest's to hear about.
        const uint32_t count = b->host->mPacketDescriptionCount;
        const size_t desc_bytes = static_cast<size_t>(count) * sizeof(AudioStreamPacketDescription);
        const bool split = !pass_descs && desc_bytes > kStuckDescBytesAbove &&
                           desc_bytes <= kStuckDescBytesUpTo;
        measure(*q, q->format, src, filled);
        // AudioQueueParameterEvent and AudioTimeStamp are made of fixed-width
        // members and nothing else, so both sides lay them out identically and
        // the guest's own pointers go through unconverted.
        OSStatus st = noErr;
        if (split && b->head) {
            const uint32_t k = count / 2;
            AudioStreamPacketDescription* all = b->host->mPacketDescriptions;
            memcpy(b->head->mAudioData, src, filled);
            b->head->mAudioDataByteSize = filled;
            memcpy(b->head->mPacketDescriptions, all, k * sizeof(AudioStreamPacketDescription));
            b->head->mPacketDescriptionCount = k;
            memmove(all, all + k, (count - k) * sizeof(AudioStreamPacketDescription));
            b->host->mPacketDescriptionCount = count - k;
            // What the guest asked of the start goes with the half that
            // starts, and what it asked of the end with the half that ends.
            st = with_params
                     ? AudioQueueEnqueueBufferWithParameters(
                           q->host, b->head, 0, nullptr, trim_start, 0, nparams,
                           static_cast<const AudioQueueParameterEvent*>(ptr(params)),
                           static_cast<const AudioTimeStamp*>(ptr(start_time)),
                           static_cast<AudioTimeStamp*>(ptr(actual_start)))
                     : AudioQueueEnqueueBuffer(q->host, b->head, 0, nullptr);
            if (st == noErr) {
                st = with_params ? AudioQueueEnqueueBufferWithParameters(
                                       q->host, b->host, 0, nullptr, 0, trim_end, 0,
                                       nullptr, nullptr, nullptr)
                                 : AudioQueueEnqueueBuffer(q->host, b->host, 0, nullptr);
            }
        } else {
            st = with_params
                     ? AudioQueueEnqueueBufferWithParameters(
                           q->host, b->host, pass_descs, pass_at,
                           trim_start, trim_end, nparams,
                           static_cast<const AudioQueueParameterEvent*>(ptr(params)),
                           static_cast<const AudioTimeStamp*>(ptr(start_time)),
                           static_cast<AudioTimeStamp*>(ptr(actual_start)))
                     : AudioQueueEnqueueBuffer(q->host, b->host, pass_descs, pass_at);
        }
        if (st == noErr) {
            b->in_flight = filled;
            q->enqueued += filled;
            q->flushed = false;
        }
        ret(static_cast<uint32_t>(st));
        return true;
    }
    if (sym == "_AudioQueueFreeBuffer") {
        ++calls_;
        GuestQueue* q = queueFor(a.u());
        uint32_t gbuf = a.u();
        if (!q) { ret(kAudio_ParamError); return true; }
        AudioQueueRef host = nullptr;
        AudioQueueBufferRef gone = nullptr, gone_head = nullptr;
        {
            std::lock_guard<AudioLock> lock(q->mu);
            for (size_t i = 0; i < q->buffers.size(); ++i) {
                if (q->buffers[i].guest != gbuf) continue;
                host = q->host;
                gone = q->buffers[i].host;
                gone_head = q->buffers[i].head;
                heap.free(q->buffers[i].data);
                heap.free(q->buffers[i].guest);
                q->buffers.erase(q->buffers.begin() + i);
                break;
            }
        }
        if (host) freeHostBuffers(host, {gone, gone_head});
        ret(noErr);
        return true;
    }
    // Where the queue has got to, which a guest reads to line its own clock up
    // with what is being heard. Both structures are made of fixed-width members
    // and are laid out identically on the two sides, so the guest's pointers go
    // through unconverted -- the same reason
    // AudioQueueEnqueueBufferWithParameters passes its AudioTimeStamp straight
    // down. A rhythm game uses it to keep the notes and the music together.
    if (sym == "_AudioQueueGetCurrentTime") {
        ++calls_;
        GuestQueue* gq = queueFor(a.u());
        uint32_t timeline = a.u();
        uint32_t out_time = a.u();
        uint32_t discontinuity = a.u();
        if (!gq) { ret(kAudio_ParamError); return true; }
        // Written through, so it has to be somewhere the guest may be written.
        if (out_time && (!memory.isWritable(out_time) ||
                         static_cast<uint64_t>(out_time) + sizeof(AudioTimeStamp) >
                             memory.regionEnd(out_time))) {
            ret(kAudio_ParamError);
            return true;
        }
        Boolean disc = false;
        OSStatus st = AudioQueueGetCurrentTime(
            gq->host, static_cast<AudioQueueTimelineRef>(ptr(timeline)),
            static_cast<AudioTimeStamp*>(ptr(out_time)),
            discontinuity ? &disc : nullptr);
        if (discontinuity && memory.isWritable(discontinuity) &&
            static_cast<uint64_t>(discontinuity) + 1 <= memory.regionEnd(discontinuity)) {
            memory.write<uint8_t>(discontinuity, disc ? 1 : 0);
        }
        ret(static_cast<uint32_t>(st));
        return true;
    }
    if (sym == "_AudioQueueStart") {
        ++calls_;
        GuestQueue* gq = queueFor(a.u());
        uint32_t when = a.u();
        if (!gq) { ret(kAudio_ParamError); return true; }
        AudioQueueRef q = gq->host;
        // With the guest given up, section and turn both: a queue that starts
        // asks the guest's callback for its first buffers, on CoreAudio's own
        // thread, before AudioQueueStart returns -- and that thread has to
        // enter the bridge and take the turn to run it. Held across the call,
        // they were what the callback waited for while the caller waited for
        // the callback, and a guest that starts its music from a callback of
        // its own stops there for good. Giving up the section alone (HostCall)
        // was not enough -- the turn was still this thread's. Stop, Pause,
        // Flush, Reset, Prime and Dispose below wait on the same thread for the
        // same reason.
        const AudioTimeStamp* at = static_cast<const AudioTimeStamp*>(ptr(when));
        OSStatus st;
        {
            LentGuestTurn out(objc);
            // A queue starting is the point where the app expects to be
            // heard, so it is also the point to make sure this process is
            // allowed to be.
            NSError* e = nil;
            [[AVAudioSession sharedInstance] setActive:YES error:&e];
            st = AudioQueueStart(q, at);
        }
        ret(static_cast<uint32_t>(st));
        return true;
    }
    if (sym == "_AudioQueueStop") {
        ++calls_;
        GuestQueue* gq = queueFor(a.u());
        bool now = a.u() != 0;
        if (!gq) { ret(kAudio_ParamError); return true; }
        OSStatus st;
        {
            LentGuestTurn out(objc);
            st = AudioQueueStop(gq->host, now);
        }
        ret(static_cast<uint32_t>(st));
        return true;
    }
    if (sym == "_AudioQueuePause" || sym == "_AudioQueueFlush" ||
        sym == "_AudioQueueReset") {
        ++calls_;
        GuestQueue* gq = queueFor(a.u());
        if (!gq) { ret(kAudio_ParamError); return true; }
        AudioQueueRef q = gq->host;
        OSStatus st;
        {
            LentGuestTurn out(objc);
            st = sym == "_AudioQueuePause"   ? AudioQueuePause(q)
                 : sym == "_AudioQueueFlush" ? AudioQueueFlush(q)
                                             : AudioQueueReset(q);
        }
        if (st == noErr && sym == "_AudioQueueFlush") {
            std::lock_guard<AudioLock> lock(gq->mu);
            gq->flushed = true;
        }
        ret(static_cast<uint32_t>(st));
        return true;
    }
    if (sym == "_AudioQueuePrime") {
        ++calls_;
        GuestQueue* gq = queueFor(a.u());
        uint32_t frames = a.u(), out = a.u();
        if (!gq) { ret(kAudio_ParamError); return true; }
        AudioQueueRef q = gq->host;
        UInt32 prepared = 0;
        OSStatus st;
        {
            LentGuestTurn out(objc);
            st = AudioQueuePrime(q, frames, &prepared);
        }
        if (out) memory.write<uint32_t>(out, prepared);
        ret(static_cast<uint32_t>(st));
        return true;
    }
    // Offline decoding: an AudioQueue used as a codec rather than as a voice.
    //
    // The queue is created over the *compressed* format, told what PCM to
    // produce, fed packets through the ordinary enqueue, and then asked for
    // samples by hand. Nothing it makes reaches a speaker; the caller takes
    // the PCM and mixes it itself. FMOD's iOS build decodes this way
    // (fmod_codec_audioqueue.cpp), and six of the apps staged here carry that
    // codec -- so for a game whose clips are MP3 this pair is not a corner of
    // the audio, it is all of it.
    //
    // Both structures are laid out identically at 32 and 64 bits -- an
    // AudioStreamBasicDescription is a Float64 and then UInt32s, an
    // AudioChannelLayout is UInt32s and Float32s -- so the guest's own
    // pointers go straight down, as they do at the enqueue.
    if (sym == "_AudioQueueSetOfflineRenderFormat") {
        ++calls_;
        GuestQueue* q = queueFor(a.u());
        uint32_t fmt = a.u(), layout = a.u();
        if (!q) { ret(kAudio_ParamError); return true; }
        OSStatus st = AudioQueueSetOfflineRenderFormat(
            q->host, static_cast<const AudioStreamBasicDescription*>(ptr(fmt)),
            static_cast<const AudioChannelLayout*>(ptr(layout)));
        if (st == noErr) {
            // A null format is how the API is told to stop rendering offline,
            // so it is also how this record is cleared.
            if (fmt) memcpy(&q->offline, memory.host(fmt), sizeof q->offline);
            else memset(&q->offline, 0, sizeof q->offline);
        }
        NSLog(@"ios32: AudioQueue %u offline render format: %.0f Hz, %u ch, "
              @"%u bits -> %d",
              token(q->host), q->offline.mSampleRate,
              q->offline.mChannelsPerFrame, q->offline.mBitsPerChannel, (int)st);
        ret(static_cast<uint32_t>(st));
        return true;
    }
    if (sym == "_AudioQueueOfflineRender") {
        ++calls_;
        GuestQueue* q = queueFor(a.u());
        uint32_t ts = a.u();
        uint32_t gbuf = a.u();
        uint32_t frames = a.u();
        if (!q || !gbuf) { ret(kAudio_ParamError); return true; }

        // Found and prepared under the lock, rendered without it. Unlike the
        // enqueue, this call *drives* the queue rather than handing it
        // something -- it consumes input buffers as it goes, and each one
        // finished is reported from inside it, which takes this same mutex.
        // Held across the render, that is a deadlock rather than a slow frame.
        //
        // The capture buffer's host counterpart is made here rather than at
        // the allocation: an offline queue is told what PCM to produce *after*
        // its buffers are asked for, and a real AudioQueueBuffer sized before
        // that is sized in the wrong units.
        if (const OSStatus ast = hostBuffer(q, gbuf, 0); ast != noErr) {
            ret(static_cast<uint32_t>(ast));
            return true;
        }
        AudioQueueRef host = nullptr;
        AudioQueueBufferRef host_buf = nullptr;
        uint32_t data = 0, capacity = 0;
        {
            std::lock_guard<AudioLock> lock(q->mu);
            GuestQueue::Buffer* b = nullptr;
            for (auto& c : q->buffers)
                if (c.guest == gbuf) b = &c;
            if (!b || !b->host) { ret(kAudio_ParamError); return true; }
            host = q->host;
            b->host->mAudioDataByteSize = 0;
            host_buf = b->host;
            data = b->data;
            capacity = b->capacity;
        }
        // The buffers it uses up go back to the guest from inside it, and the
        // guest refills them there; see g_offline_render. Safe from here for the
        // same reason AudioFileOpenWithCallbacks's read proc is: this is a bridge
        // call the guest made, so the guest is between instructions and callGuest
        // may re-enter it. The section is given up around it all, as a thread
        // of the guest's may be in the same call for another queue: see
        // offTheSection.
        const OfflineRender render{q, &objc, &memory, token(q->host)};
        OSStatus st = noErr;
        {
            OfflineRenderGuard inside(&render);
            const auto* when = static_cast<const AudioTimeStamp*>(ptr(ts));
            st = offTheSection([&] { return AudioQueueOfflineRender(host, when, host_buf, frames); });
        }
        // Its callback may have disposed of the queue, and the buffers with it.
        if (!q->host) { ret(static_cast<uint32_t>(st)); return true; }
        uint32_t got = 0;
        if (st == noErr) {
            got = host_buf->mAudioDataByteSize;
            if (got > capacity) got = capacity;
            memcpy(memory.host(data), host_buf->mAudioData, got);
            std::lock_guard<AudioLock> lock(q->mu);
            measure(*q, q->offline, static_cast<const uint8_t*>(memory.host(data)), got);
            ++q->offline_renders;
            q->offline_bytes += got;
        }
        // Written whether or not anything came back: a stale count from the
        // last round reads as a full buffer, which is the previous packet
        // played twice.
        memory.write<uint32_t>(gbuf + 8, got);   // mAudioDataByteSize
        memory.write<uint32_t>(gbuf + 24, 0);    // mPacketDescriptionCount
        // And a decoder asked for samples it keeps not having, said at a
        // thousand in a row and at every hundredfold after. The lines below
        // stop after two dozen renders, and this is the shape they never
        // reach: a guest's audio thread can decode with its lock held, in a
        // loop that ends only when the decoder has produced the stream's
        // whole length, and call here six hundred thousand times a
        // second without a word from this side. Whether the input had run
        // out, and how far the decode got, are what say why.
        {
            uint64_t run = 0;
            bool flushed = false;
            {
                std::lock_guard<AudioLock> lock(q->mu);
                run = got ? (q->empty_run = 0) : ++q->empty_run;
                flushed = q->flushed;
            }
            if (run == 1000 || run == 100000 || run == 10000000) {
                const uint32_t bpf =
                    q->offline.mBytesPerFrame ? q->offline.mBytesPerFrame : 1;
                NSLog(@"ios32: AudioQueue %u offline render has produced nothing %llu "
                      @"times in a row, status %d; %llu frames from %llu renders in "
                      @"all, %llu bytes enqueued, %llu buffer(s) handed back, %s",
                      token(q->host), (unsigned long long)run, (int)st,
                      (unsigned long long)(q->offline_bytes / bpf),
                      (unsigned long long)q->offline_renders,
                      (unsigned long long)q->enqueued,
                      (unsigned long long)q->delivered,
                      flushed ? "flushed since the last enqueue"
                              : "not flushed since the last enqueue");
            }
        }
        {
            static uint32_t told = 0;
            if (told < 24) {
                ++told;
                NSLog(@"ios32: AudioQueue %u offline render %u frames -> %u "
                      @"of %u bytes, status %d (%llu renders, %llu bytes, "
                      @"peak %d, %llu buffer(s) handed back)",
                      token(q->host), frames, got, capacity, (int)st,
                      (unsigned long long)q->offline_renders,
                      (unsigned long long)q->offline_bytes, q->peak,
                      (unsigned long long)q->delivered);
            }
        }
        ret(static_cast<uint32_t>(st));
        return true;
    }
    if (sym == "_AudioQueueDispose") {
        ++calls_;
        uint32_t tok = a.u();
        GuestQueue* q = queueFor(tok);
        bool now = a.u() != 0;
        if (!q) { ret(kAudio_ParamError); return true; }
        // Out of the record first, under its lock, and only then disposed of.
        // The dispose lends the turn, and a callback on another thread can be
        // inside the guest enqueueing a buffer on this same queue the whole
        // time: it held the lock and memcpy'd into a buffer CoreAudio had just
        // freed. With the queue and its buffers taken out first, that enqueue
        // finds no queue and says so.
        AudioQueueRef dying = nullptr;
        {
            std::lock_guard<AudioLock> lock(q->mu);
            dying = q->host;
            q->host = nullptr;
            for (auto& b : q->buffers) {
                b.host = nullptr;
                b.head = nullptr;
            }
        }
        OSStatus st = noErr;
        if (dying) {
            LentGuestTurn out(objc);
            st = AudioQueueDispose(dying, now);
        }
        // The buffers went with it; only the guest-side copies are this
        // bridge's to give back. The record itself stays -- CoreAudio's thread
        // may hold it -- with a null queue, which is what makes the token
        // unusable from here on.
        std::lock_guard<AudioLock> lock(q->mu);
        for (auto& b : q->buffers) {
            heap.free(b.data);
            heap.free(b.guest);
        }
        q->buffers.clear();
        q->finished.clear();
        q->captured.clear();
        if (q->stamp_at) {
            heap.free(q->stamp_at);
            q->stamp_at = 0;
        }
        q->callback = 0;
        q->listener = 0;
        ret(static_cast<uint32_t>(st));
        return true;
    }
    if (sym == "_AudioQueueSetParameter") {
        ++calls_;
        GuestQueue* gq = queueFor(a.u());
        AudioQueueParameterID id = a.u();
        // The value is a Float32 and armv7 passes it in a core register.
        uint32_t bits = a.u();
        float v;
        memcpy(&v, &bits, 4);
        // A guest's own volume does not undo a crawl's silence; see audio_mute.h.
        if (id == kAudioQueueParam_Volume && guestAudioMuted()) v = 0.0f;
        ret(gq ? static_cast<uint32_t>(AudioQueueSetParameter(gq->host, id, v))
               : kAudio_ParamError);
        return true;
    }
    if (sym == "_AudioQueueGetParameter") {
        ++calls_;
        GuestQueue* gq = queueFor(a.u());
        AudioQueueParameterID id = a.u();
        uint32_t out = a.u();
        if (!gq) { ret(kAudio_ParamError); return true; }
        AudioQueueParameterValue v = 0;
        OSStatus st = AudioQueueGetParameter(gq->host, id, &v);
        if (out) memory.writeBytes(out, &v, sizeof v);
        ret(static_cast<uint32_t>(st));
        return true;
    }
    if (sym == "_AudioQueueSetProperty") {
        ++calls_;
        GuestQueue* gq = queueFor(a.u());
        AudioQueuePropertyID id = a.u();
        uint32_t data = a.u(), size = a.u();
        if (!gq) { ret(kAudio_ParamError); return true; }
        ret(static_cast<uint32_t>(
            AudioQueueSetProperty(gq->host, id, ptr(data), size)));
        return true;
    }
    if (sym == "_AudioQueueGetProperty") {
        ++calls_;
        GuestQueue* gq = queueFor(a.u());
        AudioQueuePropertyID id = a.u();
        uint32_t data = a.u(), size = a.u();
        if (!gq) { ret(kAudio_ParamError); return true; }
        ret(static_cast<uint32_t>(AudioQueueGetProperty(
            gq->host, id, ptr(data), static_cast<UInt32*>(ptr(size)))));
        return true;
    }
    if (sym == "_AudioQueueAddPropertyListener") {
        ++calls_;
        GuestQueue* q = queueFor(a.u());
        AudioQueuePropertyID id = a.u();
        uint32_t proc = a.u(), user = a.u();
        if (!q) { ret(kAudio_ParamError); return true; }
        q->listener = proc;
        q->listener_user = user;
        AudioQueueRef host = q->host;
        ret(static_cast<uint32_t>(offTheSection([&] {
            return AudioQueueAddPropertyListener(host, id, queuePropertyChanged, q);
        })));
        return true;
    }
    // The other half, which an app that tears a queue down calls and nothing
    // answered. Only the guest's own record is cleared: the host listener is
    // this side's and stays, because the queue is still ours to watch until it
    // is disposed of -- and a property change with nobody to tell is a line in
    // the log rather than a callback into a guest that asked not to hear.
    if (sym == "_AudioQueueRemovePropertyListener") {
        ++calls_;
        GuestQueue* q = queueFor(a.u());
        AudioQueuePropertyID id = a.u();
        uint32_t proc = a.u();
        a.u();  // the user data, which the API matches on and this does not
                // need to: there is one listener per queue here.
        (void)id;
        if (!q) { ret(kAudio_ParamError); return true; }
        if (!proc || q->listener == proc) {
            q->listener = 0;
            q->listener_user = 0;
        }
        ret(noErr);
        return true;
    }

    // ----------------------------------------------------- AudioUnit listeners
    if (sym == "_AudioUnitAddPropertyListener") {
        ++calls_;
        const uint32_t tok = a.u();
        AudioUnit unit = static_cast<AudioUnit>(handle(tok));
        const AudioUnitPropertyID id = a.u();
        const uint32_t proc = a.u(), user = a.u();
        if (!unit || !proc) { ret(kAudioUnitErr_InvalidParameter); return true; }
        auto* l = new UnitListener{this, unit, tok, id, proc, user};
        auto host = [](void* ref, AudioUnit, AudioUnitPropertyID pid, AudioUnitScope scope,
                       AudioUnitElement elem) {
            auto* l = static_cast<UnitListener*>(ref);
            l->self->noteUnitEvent({l->unit_token, pid, scope, elem, l->proc, l->user});
        };
        const OSStatus st = AudioUnitAddPropertyListener(unit, id, host, l);
        if (st == noErr) unit_listeners_.push_back(l);
        else delete l;
        ret(static_cast<uint32_t>(st));
        return true;
    }
    if (sym == "_AudioUnitRemovePropertyListenerWithUserData" ||
        sym == "_AudioUnitRemovePropertyListener") {
        // The listener is found by its unit, property, function and -- for
        // the WithUserData form -- its refCon, and taken off the host unit
        // with the host trampoline it was put on with.
        ++calls_;
        const bool with_user = sym == "_AudioUnitRemovePropertyListenerWithUserData";
        AudioUnit unit = static_cast<AudioUnit>(handle(a.u()));
        const AudioUnitPropertyID id = a.u();
        const uint32_t proc = a.u(), user = with_user ? a.u() : 0;
        OSStatus st = kAudioUnitErr_InvalidParameter;
        for (size_t i = 0; i < unit_listeners_.size(); ++i) {
            UnitListener* l = unit_listeners_[i];
            if (l->unit != unit || l->property != id || l->proc != proc) continue;
            if (with_user && l->user != user) continue;
            auto host = [](void* ref, AudioUnit, AudioUnitPropertyID pid, AudioUnitScope scope,
                           AudioUnitElement elem) {
                auto* lr = static_cast<UnitListener*>(ref);
                lr->self->noteUnitEvent({lr->unit_token, pid, scope, elem, lr->proc, lr->user});
            };
            st = AudioUnitRemovePropertyListenerWithUserData(unit, id, host, l);
            unit_listeners_.erase(unit_listeners_.begin() + static_cast<long>(i));
            // Not deleted: CoreAudio's thread may be inside the trampoline
            // with this record right now, and a listener is a few words.
            break;
        }
        ret(static_cast<uint32_t>(st));
        return true;
    }
    // A sound started with AudioServicesPlaySystemSound, stopped; the host's
    // own players finish by themselves, so there is nothing to cut short.
    if (sym == "_AudioServicesStopSystemSound") {
        ++calls_;
        a.u();
        ret(noErr);
        return true;
    }

    // ----------------------------------------------------- ExtAudioFile
    //
    // A guest AudioBufferList is a count and then twelve-byte buffers --
    // channels, bytes, a 32-bit pointer -- where the host's buffers are
    // sixteen bytes with the pointer eight-aligned. So a list goes down as a
    // host list whose pointers are into the guest's own memory, which is all
    // host memory too, and only the byte counts come back.
    auto hostList = [&](uint32_t abl, std::vector<uint8_t>* storage) -> AudioBufferList* {
        if (!abl || memory.regionEnd(abl) < static_cast<uint64_t>(abl) + 4) return nullptr;
        const uint32_t n = memory.read<uint32_t>(abl);
        if (n == 0 || n > 64 || memory.regionEnd(abl) < static_cast<uint64_t>(abl) + 4 + 12ull * n)
            return nullptr;
        storage->assign(sizeof(AudioBufferList) + (n - 1) * sizeof(AudioBuffer), 0);
        auto* host = reinterpret_cast<AudioBufferList*>(storage->data());
        host->mNumberBuffers = n;
        for (uint32_t i = 0; i < n; ++i) {
            const uint32_t at = abl + 4 + 12 * i;
            const uint32_t bytes = memory.read<uint32_t>(at + 4), data = memory.read<uint32_t>(at + 8);
            host->mBuffers[i].mNumberChannels = memory.read<uint32_t>(at);
            // A buffer the guest has not given storage to is passed as one of
            // no bytes, which AudioToolbox accepts; a null pointer with a size
            // is one it traps the process over.
            const bool real = data && memory.regionEnd(data) >= static_cast<uint64_t>(data) + bytes;
            host->mBuffers[i].mDataByteSize = real ? bytes : 0;
            host->mBuffers[i].mData = real ? memory.host(data) : nullptr;
        }
        return host;
    };
    auto writeBackSizes = [&](uint32_t abl, const AudioBufferList* host) {
        for (uint32_t i = 0; i < host->mNumberBuffers; ++i)
            memory.write<uint32_t>(abl + 4 + 12 * i + 4, host->mBuffers[i].mDataByteSize);
    };
    if (sym == "_ExtAudioFileCreateWithURL") {
        // An AudioChannelLayout is UInt32s and Float32s, the same bytes on
        // both sides, so its pointer goes straight down whatever its length.
        ++calls_;
        const uint32_t url = a.u(), type = a.u(), fmt = a.u(), layout = a.u(), flags = a.u();
        const uint32_t out = a.u();
        CFURLRef cfurl = static_cast<CFURLRef>(objc.objectFor(url));
        if (!cfurl || !fmt) { ret(kAudio_ParamError); return true; }
        ExtAudioFileRef f = nullptr;
        OSStatus st;
        {
            HostCall off(objc);
            st = ExtAudioFileCreateWithURL(
                cfurl, type, static_cast<const AudioStreamBasicDescription*>(ptr(fmt)),
                static_cast<const AudioChannelLayout*>(ptr(layout)), flags, &f);
        }
        if (out) memory.write<uint32_t>(out, st == noErr ? token(f) : 0);
        NSLog(@"ios32: ExtAudioFileCreateWithURL(%@) -> %d", [(__bridge NSURL*)cfurl path], (int)st);
        ret(static_cast<uint32_t>(st));
        return true;
    }
    if (sym == "_ExtAudioFileWrite" || sym == "_ExtAudioFileWriteAsync") {
        // WriteAsync copies what it is given before it returns, so the
        // guest's buffers are free again either way.
        ++calls_;
        ExtAudioFileRef f = static_cast<ExtAudioFileRef>(handle(a.u()));
        const uint32_t frames = a.u(), abl = a.u();
        std::vector<uint8_t> storage;
        AudioBufferList* host = abl ? hostList(abl, &storage) : nullptr;
        if (!f || (abl && !host)) { ret(kAudio_ParamError); return true; }
        OSStatus st;
        {
            HostCall off(objc);
            st = sym == "_ExtAudioFileWrite" ? ExtAudioFileWrite(f, frames, host)
                                             : ExtAudioFileWriteAsync(f, frames, host);
        }
        ret(static_cast<uint32_t>(st));
        return true;
    }
    // AudioConverterFillComplexBuffer: the converter asks for input through
    // the guest's own proc, synchronously, on this thread. That proc is given
    // a guest AudioBufferList to fill and answers with pointers into its own
    // memory, which go into the host's list as host pointers; the packet
    // descriptions it may hand back are sixteen bytes on both sides and go
    // across as they are.
    // PCM to PCM in one call, over two of the guest's lists: the frames are
    // its own, read and written where they lie.
    if (sym == "_AudioConverterConvertComplexBuffer") {
        ++calls_;
        AudioConverterRef conv = static_cast<AudioConverterRef>(handle(a.u()));
        const uint32_t frames = a.u(), in_abl = a.u(), out_abl = a.u();
        std::vector<uint8_t> in_storage, out_storage;
        AudioBufferList* in_host = hostList(in_abl, &in_storage);
        AudioBufferList* out_host = hostList(out_abl, &out_storage);
        if (!conv || !in_host || !out_host) { ret(kAudio_ParamError); return true; }
        OSStatus st;
        {
            HostCall off(objc);
            st = AudioConverterConvertComplexBuffer(conv, frames, in_host, out_host);
        }
        writeBackSizes(out_abl, out_host);
        ret(static_cast<uint32_t>(st));
        return true;
    }
    if (sym == "_AudioConverterFillComplexBuffer") {
        ++calls_;
        AudioConverterRef conv = static_cast<AudioConverterRef>(handle(a.u()));
        const uint32_t proc = a.u(), user = a.u(), io_packets = a.u(), out_abl = a.u();
        const uint32_t out_descs = a.u();
        std::vector<uint8_t> out_storage;
        AudioBufferList* out_host = hostList(out_abl, &out_storage);
        if (!conv || !proc || !io_packets || !out_host) { ret(kAudio_ParamError); return true; }
        struct Feed {
            AudioBridge* self;
            ObjCBridge* objc;
            GuestMemory* memory;
            GuestHeap* heap;
            uint32_t proc, user, conv_token;
            uint32_t list = 0, count_at = 0, descs_at = 0;
            std::string why;
        } feed{this, &objc, &memory, &heap, proc, user, token(conv)};
        // Room the guest's proc fills: a count, a list of up to eight
        // buffers, and a slot for the packet-description pointer.
        feed.list = heap.alloc(4 + 12 * 8);
        feed.count_at = heap.alloc(4);
        feed.descs_at = heap.alloc(4);
        if (!feed.list || !feed.count_at || !feed.descs_at) {
            ret(kAudio_MemFullError);
            return true;
        }
        auto input = [](AudioConverterRef, UInt32* io_n, AudioBufferList* io_data,
                        AudioStreamPacketDescription** out_d, void* ud) -> OSStatus {
            auto* f = static_cast<Feed*>(ud);
            GuestMemory& m = *f->memory;
            const uint32_t n = std::min<uint32_t>(io_data->mNumberBuffers, 8);
            m.write<uint32_t>(f->list, n);
            for (uint32_t i = 0; i < n; ++i) {
                m.write<uint32_t>(f->list + 4 + 12 * i, io_data->mBuffers[i].mNumberChannels);
                m.write<uint32_t>(f->list + 4 + 12 * i + 4, 0);
                m.write<uint32_t>(f->list + 4 + 12 * i + 8, 0);
            }
            m.write<uint32_t>(f->count_at, *io_n);
            m.write<uint32_t>(f->descs_at, 0);
            uint64_t r = 0;
            if (!f->objc->callGuestPointer(f->proc, {f->conv_token, f->count_at, f->list,
                                              out_d ? f->descs_at : 0u},
                                    {f->user}, &r, &f->why))
                return kAudio_ParamError;
            *io_n = m.read<uint32_t>(f->count_at);
            for (uint32_t i = 0; i < n; ++i) {
                const uint32_t bytes = m.read<uint32_t>(f->list + 4 + 12 * i + 4);
                const uint32_t data = m.read<uint32_t>(f->list + 4 + 12 * i + 8);
                const bool real = data && m.regionEnd(data) >= static_cast<uint64_t>(data) + bytes;
                io_data->mBuffers[i].mNumberChannels = m.read<uint32_t>(f->list + 4 + 12 * i);
                io_data->mBuffers[i].mDataByteSize = real ? bytes : 0;
                io_data->mBuffers[i].mData = real ? m.host(data) : nullptr;
            }
            if (out_d) {
                const uint32_t d = m.read<uint32_t>(f->descs_at);
                *out_d = d ? reinterpret_cast<AudioStreamPacketDescription*>(m.host(d)) : nullptr;
            }
            return static_cast<OSStatus>(r);
        };
        UInt32 packets = memory.read<uint32_t>(io_packets);
        const OSStatus st = AudioConverterFillComplexBuffer(
            conv, input, &feed, &packets, out_host,
            static_cast<AudioStreamPacketDescription*>(ptr(out_descs)));
        memory.write<uint32_t>(io_packets, packets);
        writeBackSizes(out_abl, out_host);
        heap.free(feed.list);
        heap.free(feed.count_at);
        heap.free(feed.descs_at);
        if (!feed.why.empty()) NSLog(@"ios32: AudioConverter input proc: %s", feed.why.c_str());
        ret(static_cast<uint32_t>(st));
        return true;
    }
    if (sym == "_ExtAudioFileOpenURL") {
        ++calls_;
        uint32_t url = a.u();
        uint32_t out = a.u();
        CFURLRef cfurl = static_cast<CFURLRef>(objc.objectFor(url));
        if (!cfurl) { ret(kAudio_ParamError); return true; }
        // An Ogg file is no type iOS 9's AudioFile reads; see audioBytesAreOgg.
        if (urlNamesOgg(cfurl)) {
            if (out) memory.write<uint32_t>(out, 0);
            ret(static_cast<uint32_t>(kAudioFileUnsupportedFileTypeError));
            return true;
        }
        ExtAudioFileRef f = nullptr;
        OSStatus st = ExtAudioFileOpenURL(cfurl, &f);
        if (out) memory.write<uint32_t>(out, st == noErr ? token(f) : 0);
        ret(static_cast<uint32_t>(st));
        return true;
    }
    if (sym == "_ExtAudioFileDispose") {
        ++calls_;
        ExtAudioFileRef f = static_cast<ExtAudioFileRef>(handle(a.u()));
        ret(f ? static_cast<uint32_t>(ExtAudioFileDispose(f)) : kAudio_ParamError);
        return true;
    }
    if (sym == "_ExtAudioFileSetProperty") {
        ++calls_;
        ExtAudioFileRef f = static_cast<ExtAudioFileRef>(handle(a.u()));
        ExtAudioFilePropertyID id = a.u();
        uint32_t size = a.u();
        uint32_t data = a.u();
        if (!f) { ret(kAudio_ParamError); return true; }
        // A client format of packed PCM that gives no sample size is given
        // the one its frame says, in a copy: the guest's own is left as it
        // wrote it. See givePackedPCMItsSampleSize.
        AudioStreamBasicDescription client;
        if (id == kExtAudioFileProperty_ClientDataFormat && size >= sizeof client &&
            memory.regionEnd(data) >= static_cast<uint64_t>(data) + sizeof client) {
            memcpy(&client, memory.host(data), sizeof client);
            if (givePackedPCMItsSampleSize(client)) {
                static std::atomic<bool> said{false};
                if (!said.exchange(true))
                    NSLog(@"ios32: an ExtAudioFile's client format of PCM gave no sample size for "
                          @"%u bytes a frame of %u channels; set at %u bits (said once)",
                          client.mBytesPerFrame, client.mChannelsPerFrame, client.mBitsPerChannel);
                ret(static_cast<uint32_t>(ExtAudioFileSetProperty(f, id, sizeof client, &client)));
                return true;
            }
        }
        ret(static_cast<uint32_t>(ExtAudioFileSetProperty(f, id, size, ptr(data))));
        return true;
    }
    if (sym == "_ExtAudioFileGetProperty") {
        ++calls_;
        ExtAudioFileRef f = static_cast<ExtAudioFileRef>(handle(a.u()));
        ExtAudioFilePropertyID id = a.u();
        uint32_t size = a.u();
        uint32_t data = a.u();
        if (!f) { ret(kAudio_ParamError); return true; }
        // The two that answer with a reference rather than with data: the
        // file's AudioConverterRef and its AudioFileID. A pointer is eight
        // bytes here and four in the guest, so the guest's size was refused
        // and its converter never came back; a guest then set the converter's
        // priming on nothing, decoded nothing, and stopped loading on
        // alBufferData of a null buffer. Asked at the host's width and handed
        // over as a handle, as AudioConverterNew's would be.
        if (id == kExtAudioFileProperty_AudioConverter || id == kExtAudioFileProperty_AudioFile) {
            void* ref = nullptr;
            UInt32 n = sizeof(ref);
            const OSStatus st = ExtAudioFileGetProperty(f, id, &n, &ref);
            if (st == noErr) {
                if (data && memory.regionEnd(data) >= uint64_t(data) + 4)
                    memory.write<uint32_t>(data, ref ? objc.handleFor(ref) : 0);
                if (size && memory.regionEnd(size) >= uint64_t(size) + 4) memory.write<uint32_t>(size, 4);
            }
            ret(static_cast<uint32_t>(st));
            return true;
        }
        ret(static_cast<uint32_t>(
            ExtAudioFileGetProperty(f, id, static_cast<UInt32*>(ptr(size)), ptr(data))));
        return true;
    }
    if (sym == "_ExtAudioFileSeek") {
        ++calls_;
        ExtAudioFileRef f = static_cast<ExtAudioFileRef>(handle(a.u()));
        SInt64 frame = static_cast<SInt64>(a.u64());
        ret(f ? static_cast<uint32_t>(ExtAudioFileSeek(f, frame)) : kAudio_ParamError);
        return true;
    }
    if (sym == "_ExtAudioFileRead") {
        ++calls_;
        ExtAudioFileRef f = static_cast<ExtAudioFileRef>(handle(a.u()));
        uint32_t frames = a.u();
        uint32_t abl = a.u();
        if (!f || !abl) { ret(kAudio_ParamError); return true; }

        // The guest's AudioBufferList has 4-byte mData and no padding after
        // mNumberBuffers, so it has to be unpacked into a host one and the
        // resulting byte counts copied back.
        uint32_t n = memory.read<uint32_t>(abl);
        // AudioToolbox does not tolerate a malformed list: a null mData with a
        // non-zero byte count trips CrashIfClientProvidedBogusAudioBufferList,
        // which traps the whole process rather than returning an error. The
        // guest reaches that state honestly -- it mallocs the buffer and does
        // not check -- so the check has to be here.
        if (n == 0 || n > 64) {
            if (err) *err = "ExtAudioFileRead: buffer list has " +
                            std::to_string(n) + " buffers";
            return false;
        }
        std::vector<uint8_t> storage(sizeof(AudioBufferList) +
                                     (n ? n - 1 : 0) * sizeof(AudioBuffer));
        auto* host = reinterpret_cast<AudioBufferList*>(storage.data());
        host->mNumberBuffers = n;
        for (uint32_t i = 0; i < n; ++i) {
            uint32_t g = abl + 4 + i * 12;
            uint32_t size = memory.read<uint32_t>(g + 4);
            uint32_t data = memory.read<uint32_t>(g + 8);
            if (size && (!data || memory.regionEnd(data) < uint64_t(data) + size)) {
                if (err) {
                    char buf[96];
                    snprintf(buf, sizeof buf,
                             "ExtAudioFileRead: buffer %u is %#x + %u, not mapped",
                             i, data, size);
                    *err = buf;
                }
                return false;
            }
            host->mBuffers[i].mNumberChannels = memory.read<uint32_t>(g);
            host->mBuffers[i].mDataByteSize = size;
            host->mBuffers[i].mData = ptr(data);
        }

        UInt32 io = frames ? memory.read<uint32_t>(frames) : 0;
        OSStatus st = ExtAudioFileRead(f, &io, host);
        if (frames) memory.write<uint32_t>(frames, io);
        // ExtAudioFileRead shortens mDataByteSize to what it actually wrote.
        for (uint32_t i = 0; i < n; ++i) {
            memory.write<uint32_t>(abl + 4 + i * 12 + 4, host->mBuffers[i].mDataByteSize);
        }
        ret(static_cast<uint32_t>(st));
        return true;
    }
