// Part of core/src/bridge/audio_bridge.mm: AudioBridge::pumpQueues() and pumpChannel(): the guest's render callbacks, run on the guest's side.
void AudioBridge::pumpQueues(ObjCBridge& objc, GuestMemory& memory) {
    ++queue_pumps_;
    {
        std::vector<UnitEvent> events;
        {
            std::lock_guard<std::mutex> lock(unit_events_mu_);
            events.swap(unit_events_);
        }
        for (const UnitEvent& e : events) {
            uint64_t r = 0;
            std::string why;
            if (!objc.callGuestPointer(e.proc, {e.user, e.unit_token, e.property, e.scope},
                                {e.element}, &r, &why))
                NSLog(@"ios32: AudioUnit property listener failed: %s", why.c_str());
        }
    }
    // By index, and the size read again every time round: the callbacks below
    // are the guest's, and a guest makes queues from them. One that plays each
    // sound on a queue of its own and makes the next from the last one's
    // callback moves the vector under a range-for, and the next step reads a
    // queue pointer out of freed storage. A record is never taken out of the
    // list -- a disposed queue keeps it, see queueFor -- so an index stays its
    // queue's.
    for (size_t qi = 0; qi < queues_.size(); ++qi) {
        GuestQueue* q = queues_[qi];
        if (q->input) {
            // Captured audio into the guest's own buffer -- the samples, how
            // many bytes, and the packet descriptions when it made room for
            // them -- and then its input callback: (user, queue, buffer, the
            // start time, the number of descriptions, the descriptions).
            std::vector<GuestQueue::Captured> captured;
            {
                std::lock_guard<AudioLock> lock(q->mu);
                captured.swap(q->captured);
            }
            for (const GuestQueue::Captured& c : captured) {
                AudioQueueBufferRef host = nullptr;
                uint32_t data = 0, capacity = 0;
                {
                    std::lock_guard<AudioLock> lock(q->mu);
                    for (auto& b : q->buffers)
                        if (b.guest == c.gbuf) { host = b.host; data = b.data; capacity = b.capacity; }
                }
                if (!host || !q->callback) continue;
                const uint32_t n = std::min(host->mAudioDataByteSize, capacity);
                memcpy(memory.host(data), host->mAudioData, n);
                memory.write<uint32_t>(c.gbuf + 8, n);
                uint32_t descs = 0, ndescs = 0;
                const uint32_t room = memory.read<uint32_t>(c.gbuf + 16);
                const uint32_t own_at = memory.read<uint32_t>(c.gbuf + 20);
                if (c.ndescs && room && own_at && host->mPacketDescriptions) {
                    ndescs = std::min(c.ndescs, room);
                    memcpy(memory.host(own_at), host->mPacketDescriptions,
                           static_cast<size_t>(ndescs) * sizeof(AudioStreamPacketDescription));
                    memory.write<uint32_t>(c.gbuf + 24, ndescs);
                    descs = own_at;
                }
                memcpy(memory.host(q->stamp_at), &c.time, sizeof c.time);
                uint64_t r = 0;
                std::string why;
                if (!objc.callGuestPointer(q->callback,
                                    {q->user, token(q->host), c.gbuf, q->stamp_at},
                                    {ndescs, descs}, &r, &why)) {
                    NSLog(@"ios32: AudioQueue input callback failed: %s", why.c_str());
                    q->callback = 0;
                } else {
                    std::lock_guard<AudioLock> lock(q->mu);
                    ++q->delivered;
                }
            }
            continue;
        }
        std::vector<uint32_t> finished, changed;
        {
            std::lock_guard<AudioLock> lock(q->mu);
            finished.swap(q->finished);
            changed.swap(q->changed);
        }
        // The listener first: the guest stops its track from here, and telling
        // it a buffer is free after it has decided to stop asks it to refill
        // one it has already given up.
        for (uint32_t id : changed) {
            if (!q->listener) break;
            uint64_t r = 0;
            std::string why;
            if (!objc.callGuestPointer(q->listener, {q->listener_user, token(q->host), id},
                                {}, &r, &why)) {
                NSLog(@"ios32: AudioQueue listener failed: %s", why.c_str());
                q->listener = 0;
            }
        }
        for (uint32_t gbuf : finished) {
            if (!q->callback) {
                // Before the trace below, not after: this used to `break`
                // ahead of it, so a queue whose callback had been cleared
                // drained its finished list every time and left a log with no
                // evidence in it at all -- which reads exactly like a pump
                // that never ran.
                std::lock_guard<AudioLock> lock(q->mu);
                q->orphaned += finished.size();
                static uint32_t said = 0;
                if (said < 20) {
                    ++said;
                    NSLog(@"ios32: AudioQueue %u has %zu played buffers and no "
                          @"callback to hand them to", token(q->host),
                          finished.size());
                }
                break;
            }
            {
                static uint32_t told = 0;
                if (told < 160) {
                    ++told;
                    NSLog(@"ios32: AudioQueue %u -> buffer %#x is free",
                          token(q->host), gbuf);
                }
            }
            // What the guest reads to decide how much it has to write. A stale
            // count from the last time round is a buffer that looks full.
            memory.write<uint32_t>(gbuf + 8, 0);
            uint64_t r = 0;
            std::string why;
            if (!objc.callGuestPointer(q->callback, {q->user, token(q->host), gbuf}, {}, &r,
                                &why)) {
                NSLog(@"ios32: AudioQueue callback failed: %s", why.c_str());
                q->callback = 0;
            } else {
                std::lock_guard<AudioLock> lock(q->mu);
                ++q->delivered;
            }
        }
    }
}

// The slice a render callback is asked for, of an input at `rate`: what the
// hardware of the guest's session asks for at a time (AudioBridge::
// guestIoFrames), which the unit converts to the input's own rate. An engine
// that prefers 256 frames, makes its buffers that long and was asked for 1024
// refused every slice of the game, whose sound is all there is to it.
// IOS32_ASLICE is a slice of its own for every input; see pumpChannel.
uint32_t AudioBridge::sliceFrames(double rate) const {
    static const long asked = [] {
        const char* v = getenv("IOS32_ASLICE");
        return v ? std::clamp(strtol(v, nullptr, 10), 64l, 4096l) : 0l;
    }();
    if (asked) return static_cast<uint32_t>(asked);
    return audioSliceOfIo(guestIoFrames(), guestSessionRate(), rate);
}

// A unit's render notify where nothing of the guest's renders into it.
//
// The notify is raised around the guest's render callback below, which is
// where it belongs when there is one. An output unit whose input is a mixer
// has none: the mixer's inputs may have callbacks of their own or play
// nothing at all, and the output unit itself is rendered by CoreAudio alone.
// One engine runs its whole sound system from the output unit's post-render
// notify -- the channels' commands are taken there, voices are started there,
// and a stop is acknowledged there -- and its loader waits for those
// acknowledgements with usleep(0). Never raised, the first unload of a sound
// group spun for ever.
//
// So a running unit whose notify has no render callback to ride on is given
// one pre- and one post-render per slice of real time, counted from the clock
// rather than from CoreAudio's thread (no guest code runs there), at most four
// at a pump so a pump that comes late catches up without a burst.
void AudioBridge::pumpNotifyOnly(RenderChannel& ch, ObjCBridge& objc, GuestMemory& memory,
                                 GuestHeap& heap, uint32_t slice_frames) {
    if (!ch.notify_fn || ch.element != 0) return;
    if (std::find(running_units_.begin(), running_units_.end(), ch.unit) ==
        running_units_.end()) {
        ch.notify_clock = 0.0;
        return;
    }
    for (RenderChannel* o : channels_)
        if (o->unit == ch.unit && o->fn) return;  // raised around that callback
    const double now = std::chrono::duration<double>(
                           std::chrono::steady_clock::now().time_since_epoch())
                           .count();
    const double slice_s = slice_frames / (ch.sample_rate > 0 ? ch.sample_rate : 44100.0);
    int cycles = 0;
    if (ch.notify_clock == 0.0) {
        ch.notify_clock = now;
        cycles = 1;
    } else {
        cycles = static_cast<int>((now - ch.notify_clock) / slice_s);
        if (cycles <= 0) return;
        if (cycles > 4) {
            cycles = 4;
            ch.notify_clock = now;
        } else {
            ch.notify_clock += cycles * slice_s;
        }
    }
    const uint32_t frame_bytes = ch.bytes_per_frame * (ch.planar ? ch.channels : 1);
    const uint32_t slice_bytes = slice_frames * frame_bytes;
    if (!ch.pcm || ch.pcm_bytes < slice_bytes) {
        ch.pcm = heap.alloc(slice_bytes);
        ch.pcm_bytes = ch.pcm ? slice_bytes : 0;
        if (!ch.abl) ch.abl = heap.alloc(4 + 12 * 8);
        if (!ch.ts) ch.ts = heap.alloc(64);
        if (!ch.flags) ch.flags = heap.alloc(4);
        if (!ch.pcm || !ch.abl || !ch.ts || !ch.flags) {
            ch.notify_fn = 0;
            NSLog(@"ios32: no guest memory for a render notify");
            return;
        }
    }
    constexpr uint32_t kPreRender = 1u << 2, kPostRender = 1u << 3;
    for (int i = 0; i < cycles && ch.notify_fn; ++i) {
        memory.write<uint32_t>(ch.abl + 0, 1);
        memory.write<uint32_t>(ch.abl + 4, ch.channels);
        memory.write<uint32_t>(ch.abl + 8, slice_bytes);
        memory.write<uint32_t>(ch.abl + 12, ch.pcm);
        for (uint32_t b = 0; b < 64; b += 4) memory.write<uint32_t>(ch.ts + b, 0);
        double st = ch.time;
        memory.writeBytes(ch.ts, &st, 8);
        memory.write<uint32_t>(ch.ts + 56, 1 /* kAudioTimeStampSampleTimeValid */);
        for (uint32_t action : {kPreRender, kPostRender}) {
            memory.write<uint32_t>(ch.flags, action);
            uint64_t rv = 0;
            std::string why;
            if (!objc.callGuestPointer(ch.notify_fn,
                                       {ch.notify_ref, ch.flags, ch.ts, ch.element},
                                       {slice_frames, ch.abl}, &rv, &why)) {
                NSLog(@"ios32: render notify failed: %s", why.c_str());
                ch.notify_fn = 0;
                break;
            }
        }
        memory.write<uint32_t>(ch.flags, 0);
        ch.time += slice_frames;
    }
}

void AudioBridge::pumpChannel(RenderChannel& ch, ObjCBridge& objc, GuestMemory& memory,
                              GuestHeap& heap) {
    if (!ch.fn) {
        if (ch.notify_fn) pumpNotifyOnly(ch, objc, memory, heap, sliceFrames(ch.sample_rate));
        return;
    }
    // An input whose format is compressed -- a converter fed IMA4 packets --
    // is asked for packets, not for a slice of frames: asked for a slice, a
    // guest's callback measured it in the wrong unit and cleared three
    // gigabytes. Where the packets can be decoded here (ch.packets) it is
    // asked for them below; where not it is left silent, and that said once.
    if (ch.compressed && !ch.packets) {
        static bool said = false;
        if (!said) {
            said = true;
            NSLog(@"ios32: a render callback on unit %p feeds a compressed format; "
                  @"it is not asked for frames and the input stays silent", ch.unit);
        }
        return;
    }
    // Not before CoreAudio has asked for anything. A device calls a render
    // callback once the output is running -- AudioOutputUnitStart, or
    // AUGraphStart, which is generated and never passes through here -- and a
    // guest may build what the callback reads in between, after
    // AudioUnitInitialize and before the start. Asked for a slice the moment
    // the callback is set, such a guest follows a pointer that is still null.
    // The first pull is the start, wherever it came from: it finds the queue
    // empty and is answered with silence, and the next pump fills it.
    if (ch.pull_frames.load(std::memory_order_relaxed) == 0) return;
    // And the unit is asked its format once more, now that it is running:
    // initialising or connecting it may have moved the one the channel was
    // made with. Nothing is in the ring yet. See syncChannelFormat.
    if (!ch.synced_at_pull) {
        ch.synced_at_pull = true;
        syncChannelFormat(ch);
        if (ch.compressed && !ch.packets) return;
    }

    // One slice is what the hardware asks for at a time -- 1024 frames, a
    // little over a frame's worth at 60Hz, unless the guest prefers another
    // I/O buffer -- and the queue holds about a quarter of a second. Deeper
    // would hide underruns; shallower and a slow frame is audible.
    //
    // A guest mixer may hold this against its own buffering: FMOD's render
    // callback compares the request against the length of its ring and, when
    // the request is longer, memsets silence and returns without the
    // semaphore_signal on the other branch -- which is the only thing that ever
    // wakes the thread that fills that ring. A 4096-frame ring survives this
    // 1024 with room to spare, but a guest that configured one buffer of 512
    // would go permanently, silently mute, and nothing in CoreAudio or in these
    // counters would say why. So this stays a slice the hardware itself
    // plausibly asks for.
    //
    // IOS32_ASLICE=frames overrides it: the cheap way to ask, of a guest that
    // has gone quiet, whether the slice is the reason.
    //
    // An input fed packets is asked for whole ones, as many as a slice is.
    const uint32_t packet_frames = ch.packets ? ch.packets->packetFrames() : 1;
    const uint32_t asked = std::max(1u, sliceFrames(ch.sample_rate) / packet_frames);
    const uint32_t kSliceFrames = asked * packet_frames;
    // A frame of every channel, which is what the ring holds either way; a
    // non-interleaved format's mBytesPerFrame is one channel's.
    const bool planar = ch.planar && ch.channels > 1 && ch.channels <= 8;
    const uint32_t frame_bytes =
        planar ? ch.bytes_per_frame * ch.channels : ch.bytes_per_frame;
    const uint32_t plane_bytes = kSliceFrames * ch.bytes_per_frame;
    const uint32_t slice_bytes = kSliceFrames * frame_bytes;
    // And what of the guest's own a slice is: its frames, or its packets.
    const uint32_t asked_bytes = ch.packets ? asked * ch.packets->packetBytes() : slice_bytes;
    // The fill TARGET, which is the audible latency: a rhythm game's note chart
    // was tuned against the era's AudioQueue start-up delay, so the speaker
    // should run about this far behind the guest's play cursor -- no further
    // (music late, the 1.5s-queue symptom) and no closer (music early, the
    // empty-queue symptom). A deep queue was also armor for the starved
    // pre-bite-chain scheduler, and the "made silence worse" measurement
    // against a shallow one predates both that scheduler and the NEON decode
    // fix, so today the shallow default rides comfortably on the pump cadence.
    //
    // Which is the whole reason it is a setting now ("Audio buffer" in the launcher,
    // IOS32_AQUEUE over the top of it): at the default a guest can drop nothing
    // in steady state and still drain to just over one slice at a scene change,
    // where a deeper queue would have had room to spare -- and would have cost
    // the player that depth in latency for the rest of the song. No one depth
    // is right for every app, so none is hard-coded.
    //
    // Read here rather than latched into a static, so that a launch after the
    // picker moved uses the number the person just chose.
    const size_t target_ms = static_cast<size_t>(audioQueueDepthMs());
    const size_t target_bytes = static_cast<size_t>(
        ch.sample_rate * frame_bytes * target_ms / 1000);
    // How long an empty slice may be held back before it is pushed anyway.
    // One queue depth -- the setting's, not a number of its own: past a whole
    // depth the guest is not late, it has stopped, and the silence is the
    // answer. See the hold-back below.
    const double kHoldGrace = target_ms / 1000.0;
    {
        std::lock_guard<AudioLock> lock(ch.q.mu);
        if (ch.q.buf.empty()) {
            // Capacity is not the target: the ring is sized two and a half
            // targets deep and the refill stops at one, so the rest is jitter
            // room -- a pump that arrives late finds somewhere to put the
            // catch-up rather than truncating it. Proportional rather than a
            // fixed quarter second because the target moved: a 200 ms fill
            // into a 250 ms ring would be a ring with no room in it, which is
            // the deep setting silently behaving like the shallow one.
            ch.q.buf.assign(
                std::max<size_t>(target_bytes * 5 / 2, slice_bytes * 8), 0);
        }
    }
    // An input played faster than real time is pulled faster than real time.
    // A mixer's input whose playback rate is above one -- the embedded 3D
    // mixer's k3DMixerParam_PlaybackRate, which is how one engine plays a
    // sound at a pitch -- is asked for that many times the frames each render:
    // 3,891 for a 1,024-frame output at a pitch of 3.8 (which the bridge now
    // holds to 2, the range that mixer had; see AudioUnitSetParameter). A ring
    // filled to the 50 ms the setting asked for held 2,205, the rest of every
    // pull was silence, and the sound came out at a fraction of its loudness
    // while every other sound, at a pitch of one, was whole. So the fill is at least the
    // largest pull this input has seen plus a slice, and the ring grows to
    // keep the jitter room the target has.
    //
    // And as deep as the rate the guest set says it will be pulled, which is
    // known before the first pull is: a sound at a pitch of 3.8 lasts three or
    // four pulls, and the first of them is the one that went silent.
    const size_t pull_bytes =
        static_cast<size_t>(ch.pull_frames.load(std::memory_order_relaxed)) * frame_bytes;
    const float rate = ch.playback_rate.load(std::memory_order_relaxed);
    const size_t rated_bytes =
        rate > 1.0f ? static_cast<size_t>(static_cast<double>(target_bytes) * rate) : target_bytes;
    const size_t fill_bytes = std::max(rated_bytes, pull_bytes + slice_bytes);
    if (fill_bytes > target_bytes) {
        std::lock_guard<AudioLock> lock(ch.q.mu);
        ch.q.grow(fill_bytes * 5 / 2);
    }

    if (!ch.pcm || ch.pcm_bytes < slice_bytes) {
        // The guest writes into this, so it has to live in guest memory.
        ch.pcm = heap.alloc(slice_bytes);
        ch.pcm_bytes = ch.pcm ? slice_bytes : 0;
        // Room for a buffer per channel, which a non-interleaved format asks
        // for: a count and up to eight twelve-byte AudioBuffers.
        if (!ch.abl) ch.abl = heap.alloc(4 + 12 * 8);
        if (!ch.ts) ch.ts = heap.alloc(64);
        if (!ch.flags) ch.flags = heap.alloc(4);
        if (!ch.pcm || !ch.abl || !ch.ts || !ch.flags) {
            ch.fn = 0;  // no memory for it; do not try again every frame
            NSLog(@"ios32: no guest memory for the render callback");
            return;
        }
    }

    // Adaptive refill. A deep queue must be refilled gently -- 64 slices
    // back-to-back asks the guest mixer for seconds of audio in one burst,
    // outrunning the tick-paced decode servers that feed its voice ring --
    // but a starving queue must be rescued faster than real time or the
    // device underruns: a flat cap of 4 measured 2135 underruns on the
    // iPhone (10 a second, audible as fragmentation) against ~80 in the
    // simulator. Below half the target the cap opens up; above it the refill
    // stays gentle. Half of the target rather than a fixed number of
    // milliseconds, because what "starving" means is a fraction of the depth
    // that was asked for -- see target_ms above, at the ring it sizes.
    size_t ready_now;
    {
        std::lock_guard<AudioLock> lock(ch.q.mu);
        ready_now = ch.q.ready();
    }
    const size_t low_mark = fill_bytes / 2;
    // Of slices of 1024 frames; as many frames of shorter ones.
    const int shorter = static_cast<int>(std::max(1u, 1024u / kSliceFrames));
    const int max_slices = (ready_now < low_mark ? 32 : 4) * shorter;
    for (int slice = 0; slice < max_slices; ++slice) {
        // Both questions under one hold of the lock. They were two, and the
        // pair is the same two numbers -- ready and capacity minus ready --
        // so reading them together is if anything the more consistent answer.
        // The lock matters because CoreAudio's real-time thread wants it to
        // pop, and every acquire here is a chance for that thread to find it
        // taken; halving the acquires halves the chances.
        size_t room;
        {
            std::lock_guard<AudioLock> lock(ch.q.mu);
            if (ch.q.ready() >= fill_bytes) break;
            room = ch.q.room();
        }
        if (room < slice_bytes) break;

        // And not while a guest thread the slice before woke is still
        // answering it.
        //
        // CoreAudio asks a render callback once an I/O period, and whatever
        // the callback wakes has that period to run in before it is asked
        // again. This loop asks as fast as the ring wants -- two, four,
        // thirty-two slices back to back after a slow frame -- and a thread
        // the first one woke may not have run yet when the second is asked.
        // FMOD is the case that was measured: its callback copies the slice
        // out of a ring, moves the ring's read position and posts its mixer
        // thread's semaphore, and the mixer, woken, mixes from its write
        // position up to the read position -- where the two positions meet
        // it takes the ring for empty and mixes all of it. Asked twice before
        // it runs, the mixer's first pass catches up with both reads and its
        // second wake finds the positions met: it mixes a whole ring of the
        // song over audio nobody has heard yet, and the song jumps ahead by a
        // ring. Under the interpreter a guest's song ran out in seven tenths
        // of its length, the pitch right, and whatever follows the song's
        // position ran ahead with it; the JIT, at sixty frames a second,
        // seldom needs two slices in one pump.
        //
        // So the threads a slice's posts woke are noted (watchGuestWakes) and
        // the next slice is asked for once each of them has taken the post
        // and stopped again, or once a slice's length has gone by since the
        // last was asked, which is the soonest a device would have asked
        // again. A callback that wakes nobody is asked as before.
        // IOS32_RENDER_SETTLE=0 asks at once, as this loop did.
        //
        // And the answer is waited for here, with the turn and the section
        // lent, while the ring still wants audio -- the test above has just
        // said it does. The settle first left the pump instead and let the
        // next one look, and on the phone under the interpreter there was no
        // next one until the next frame: the main context held thirteen guest
        // mutexes for the whole of a song, every offer mid-frame was refused
        // inside a mutex, and the pump at the end of the outermost call asked
        // one slice a frame -- 23 ms of audio a 33 ms frame, the song at 71 %
        // of its speed. The wait is bounded twice: by the slice's length, and
        // by a share of the pump's time (IOS32_RENDER_SETTLE_WAIT, a slice's
        // length by default) counted from `settle_until_`, which pumpRender
        // clears; and a wait that runs out unanswered holds waiting off for a
        // while, so a thread that never answers is not waited for every
        // pump. See ObjCBridge::settleBeforeSlice.
        //
        // IOS32_RENDERWATCH=1 says, for each slice asked of a callback whose
        // slice before woke somebody, how long after that one it was asked,
        // how many threads it had woken, whether they had answered and how
        // long the pump waited for them -- with IOS32_RENDER_SETTLE=0, the
        // slices asked before the answer are the ones FMOD skips a ring for.
        // The first two thousand.
        if (!ch.settle.woke.empty()) {
            const double slice_seconds =
                kSliceFrames / (ch.sample_rate > 0 ? ch.sample_rate : 44100.0);
            const ObjCBridge::SettleStep step = objc.settleBeforeSlice(
                ch.settle, slice_seconds, &settle_until_, ch.unit, ch.slices + 1);
            if (step == ObjCBridge::SettleStep::Stop) return;
            if (step == ObjCBridge::SettleStep::Leave) break;
            // The section was lent, and a guest thread may have disposed of
            // the unit meanwhile (AudioComponentInstanceDispose clears fn).
            if (!ch.fn) return;
        }

        // AudioBufferList as the guest sees it: a count, then one AudioBuffer
        // of {channels, bytes, pointer} -- twelve bytes, not sixteen.
        //
        // Or one buffer per channel, each a plane of the guest buffer, for a
        // non-interleaved format -- the iOS AudioUnit canonical one (8.24 fixed
        // point, flags 0xc2c) is one. A mixer handed a single interleaved
        // buffer for its two reads the second's mData out of whatever follows,
        // and writes its right channel through zero.
        if (planar) {
            memory.write<uint32_t>(ch.abl + 0, ch.channels);
            for (uint32_t c = 0; c < ch.channels; ++c) {
                memory.write<uint32_t>(ch.abl + 4 + 12 * c, 1);
                memory.write<uint32_t>(ch.abl + 8 + 12 * c, plane_bytes);
                memory.write<uint32_t>(ch.abl + 12 + 12 * c, ch.pcm + c * plane_bytes);
            }
        } else {
            memory.write<uint32_t>(ch.abl + 0, 1);
            memory.write<uint32_t>(ch.abl + 4, ch.channels);
            memory.write<uint32_t>(ch.abl + 8, asked_bytes);
            memory.write<uint32_t>(ch.abl + 12, ch.pcm);
        }
        memory.write<uint32_t>(ch.flags, 0);
        // The timestamp: the guest reads mSampleTime to know where it is.
        for (uint32_t i = 0; i < 64; i += 4) memory.write<uint32_t>(ch.ts + i, 0);
        double st = ch.time;
        memory.writeBytes(ch.ts, &st, 8);
        memory.write<uint32_t>(ch.ts + 56, 1 /* kAudioTimeStampSampleTimeValid */);
        memset(memory.host(ch.pcm), 0, slice_bytes);

        uint64_t result = 0;
        std::string err;
        // A render notify, if the guest asked for one. The proc takes exactly
        // the arguments the render callback takes; only the flags differ, and
        // they are what tell it which side of the render it is on.
        auto notify = [&](uint32_t action) {
            if (!ch.notify_fn) return;
            memory.write<uint32_t>(ch.flags, action);
            uint64_t rv = 0;
            std::string why;
            if (!objc.callGuestPointer(ch.notify_fn,
                                {ch.notify_ref, ch.flags, ch.ts, ch.element},
                                {asked, ch.abl}, &rv, &why)) {
                NSLog(@"ios32: render notify failed: %s", why.c_str());
                // Dropped rather than retried every slice: a proc that faulted
                // once faults again, and the audio it was listening to is
                // worth more than the listening.
                ch.notify_fn = 0;
            }
            memory.write<uint32_t>(ch.flags, 0);
        };
        constexpr uint32_t kPreRender = 1u << 2, kPostRender = 1u << 3;
        // What this slice's posts wake, the notifies' included, for the
        // settle above. Closed on every way out of the call.
        ch.settle.woke.clear();
        ch.settle.deferred = false;
        struct WakeWatch {
            explicit WakeWatch(std::vector<ObjCBridge::GuestWake>* into) {
                ObjCBridge::watchGuestWakes(into);
            }
            ~WakeWatch() { ObjCBridge::watchGuestWakes(nullptr); }
        };
        std::optional<WakeWatch> watch(std::in_place, &ch.settle.woke);
        notify(kPreRender);
        // r0..r3 then the stack: (refcon, flags, timestamp, bus, frames, abl).
        //
        // The bus is the channel's own input, and it was a zero for every
        // channel there was. A callback that serves several inputs of a mixer
        // from one function reads inBusNumber to know which voice it is being
        // asked for: Kamcord's does, one input per sound it plays. Told zero
        // for every input, its second voice rendered the first voice's buffer
        // again -- gasp.mp3 came out in half its length, 0.33 s of 0.68,
        // because two callbacks were emptying the one source -- and the sound
        // that was actually meant for the second input, oh.mp3, was never
        // read at all. That is what "the sound is not the one the 32-bit phone
        // makes" was.
        if (!objc.callGuestPointer(ch.fn, {ch.ref, ch.flags, ch.ts, ch.element},
                            {asked, ch.abl}, &result, &err)) {
            NSLog(@"ios32: render callback failed: %s", err.c_str());
            ch.fn = 0;
            return;
        }
        notify(kPostRender);
        watch.reset();
        ch.settle.asked_at = std::chrono::duration<double>(
                          std::chrono::steady_clock::now().time_since_epoch())
                          .count();
        ch.time += kSliceFrames;

        // The guest may have pointed the buffer somewhere of its own.
        uint32_t got_ptr = memory.read<uint32_t>(ch.abl + 12);
        uint32_t got_bytes = memory.read<uint32_t>(ch.abl + 8);
        if (got_bytes > asked_bytes) got_bytes = asked_bytes;
        size_t n = got_bytes ? got_bytes : asked_bytes;
        // Checked before it is followed. mData is whatever the guest's render
        // callback left there, and a guest that has just come back from the
        // background leaves an address from before it went: a legal 32-bit
        // number and nothing this session has mapped. memory.host() of that is
        // base plus a number, and reading it is a SIGBUS on a framework's audio
        // thread with no guest frame under it -- the shape of crash the
        // launcher can only report afterwards. A slice this side cannot read is
        // silence, said once, and the channel goes on.
        if (got_ptr && (!memory.isMapped(got_ptr) ||
                        memory.regionEnd(got_ptr) <
                            static_cast<uint64_t>(got_ptr) + n)) {
            if (!ch.said_bad_data) {
                ch.said_bad_data = true;
                NSLog(@"ios32: a render callback left mData at %#x for %zu "
                      @"bytes, which is not mapped; the slice is silence",
                      got_ptr, n);
            }
            got_ptr = 0;
            memset(memory.host(ch.pcm), 0, slice_bytes);
        }
        const uint8_t* src = static_cast<const uint8_t*>(
            memory.host(got_ptr ? got_ptr : ch.pcm));
        // The planes joined into frames, for the ring. Each buffer's mData is
        // the guest's to move, as the single one's is, and is checked the same
        // way before it is followed.
        static thread_local std::vector<uint8_t> joined;
        size_t joined_n = 0;
        if (ch.packets) {
            ch.packets->decode(src, n, &joined);
            src = joined.data();
            n = joined.size();
        } else if (planar) {
            const uint32_t bps = ch.bytes_per_frame;
            joined.assign(slice_bytes, 0);
            for (uint32_t c = 0; c < ch.channels; ++c) {
                uint32_t pp = memory.read<uint32_t>(ch.abl + 12 + 12 * c);
                if (!pp || !memory.isMapped(pp) ||
                    memory.regionEnd(pp) < static_cast<uint64_t>(pp) + plane_bytes)
                    pp = ch.pcm + c * plane_bytes;
                const uint8_t* plane = static_cast<const uint8_t*>(memory.host(pp));
                for (uint32_t f = 0; f < kSliceFrames; ++f)
                    memcpy(joined.data() + (static_cast<size_t>(f) * ch.channels + c) * bps,
                           plane + static_cast<size_t>(f) * bps, bps);
            }
            src = joined.data();
            joined_n = slice_bytes;
            n = joined_n;
        }
        // The longest run of consecutive full-scale samples in the slice. A
        // decode that has diverged sits at a rail for hundreds to tens of
        // thousands of samples at a time, so this is the cheapest standing
        // warning that a guest's audio has gone wrong.
        //
        // Counted, not acted on, and the run has to be long. Replacing a
        // tripped slice with silence cuts the music out whenever a sound effect
        // overlaps it: FMOD sums its voices at unity, and an explosion over the
        // music clips hard -- a quarter of the samples at a rail, a clipped
        // waveform by every measure. A run limit of 64 could not tell that from
        // a divergence; one measured session reached 277 and never 512, which
        // is where the limit sits now.
        //
        // The rail run, the peak and the non-zero byte count are all taken in
        // this one pass. They were three passes over the same slice, and the
        // second half of the reason they are one now is where the passes
        // happen: the refill below runs up to 32 slices back-to-back when the
        // ring is starving, which is exactly the moment that must not be made
        // longer. Measured on this Mac over a 4,096-byte slice, three passes
        // were **3.36 us** and one is **1.93 us** -- 46 us against 107 us for
        // a full 32-slice rescue.
        //
        // Every number is the same number it was, byte-for-byte: `nonzero`
        // still counts non-zero *bytes* (which is what the shutdown line
        // reports), taken here as the two halves of each sample rather than in
        // a loop of its own, and a trailing odd byte is still counted.
        //
        // Whether the guest actually put samples in there matters as much as
        // the rail: a queue that fills and drains at exactly the right rate
        // while every byte is zero looks identical from the counters and
        // sounds like nothing at all. Counted for every slice, not just the
        // first few -- a run that is silent at the menu and loud in a song is
        // a different situation from one that is silent throughout, and only
        // the running totals tell them apart.
        uint64_t slice_nonzero = 0;
        {
            constexpr uint32_t kRunLimit = 512;
            uint32_t run = 0, max_run = 0;
            int32_t peak = ch.peak;
            size_t i = 0;
            for (; i + 1 < n; i += 2) {
                // memcpy rather than an int16_t* walk: the guest chooses this
                // buffer's address and nothing here promises it is aligned.
                // It compiles to the same halfword load.
                int16_t v;
                memcpy(&v, src + i, 2);
                if (v >= 32767 || v <= -32768) {
                    if (++run > max_run) max_run = run;
                } else {
                    run = 0;
                }
                const int32_t mag = v < 0 ? -static_cast<int32_t>(v) : v;
                if (mag > peak) peak = mag;
                slice_nonzero += (src[i] != 0) + (src[i + 1] != 0);
            }
            for (; i < n; ++i) slice_nonzero += src[i] != 0;
            if (max_run >= kRunLimit) ++ch.railed;
            ch.peak = peak;
        }
        ch.nonzero += slice_nonzero;

        // And whether *this* slice had anything in it, which the running
        // totals above cannot say.
        //
        // The distinction is the whole difference between the two ways a
        // guest's audio can fail, and until now only one of them was counted.
        // queue.underruns is the host's: a CoreAudio callback that found the
        // ring short. But the ring is fed unconditionally a few lines below --
        // a slice the guest returned untouched is pushed exactly like one full
        // of music -- so a guest mixer whose decode server has not run produces
        // silence, the ring stays healthy, the underrun count stays flat, and
        // the ear hears a gap that no counter in this process ever saw. That is
        // not a hypothesis about the ring: `q.push(src, n)` has no branch in
        // front of it.
        //
        // A total of silent slices on its own is not that measurement, though,
        // and neither is the longest run of them: a title screen and a menu are
        // legitimately silent for as long as the player leaves them there, and
        // over a session that silence is always the longest.
        //
        // What a dropout is, exactly, is silence with audio on both sides of
        // it. So a run is only counted once a later slice closes it, and only
        // runs that started after this unit had been heard from are counted at
        // all -- which leaves out the lead-in, and leaves out whatever silence
        // the session happens to end in. Reported in milliseconds because that
        // is the unit the complaint arrives in, and because a slice is a fixed
        // number of frames rather than a fixed span once a guest picks a rate.
        const bool quiet = slice_nonzero == 0;
        ++ch.slices;
        if (quiet) ++ch.silent_slices;

        // And whether the guest handed back what it handed back last time.
        //
        // The failure every counter above is blind to. A mixer whose decode is
        // behind need not go quiet: CRI's plays its last block again, the
        // slice arrives full, the ring is fed, no deadline is missed, and what
        // the listener hears is the music running slow with a seam at every
        // repeat. Measured with IOS32_AUDIODUMP on such a guest -- four of
        // these a second on the phone, none at all on a Mac over twice the
        // audio.
        //
        // Five milliseconds a block, because the repeats measured were ten and
        // a block has to be shorter than what it is looking for. Silence is
        // left out: a quiet block matching the quiet block before it is the
        // thing `silent_slices` already counts, and counting it here as well
        // would bury the one shape this is for. The tail of each slice is kept
        // so that a repeat across the seam is seen as one.
        if (!quiet && ch.sample_rate > 0 && frame_bytes > 0) {
            const size_t rep_bytes =
                static_cast<size_t>(ch.sample_rate / 200.0) * frame_bytes;
            static std::vector<uint8_t> zeros;
            if (zeros.size() < rep_bytes) zeros.assign(rep_bytes, 0);
            if (rep_bytes && n >= rep_bytes) {
                const uint8_t* prev = ch.repeat_tail.size() == rep_bytes
                                          ? ch.repeat_tail.data()
                                          : nullptr;
                for (size_t off = 0; off + rep_bytes <= n; off += rep_bytes) {
                    const uint8_t* cur = src + off;
                    if (memcmp(cur, zeros.data(), rep_bytes) == 0) {
                        ch.repeating = false;
                        prev = cur;
                        continue;
                    }
                    if (prev && memcmp(prev, cur, rep_bytes) == 0) {
                        ++ch.repeats;
                        if (!ch.repeating) {
                            ch.repeating = true;
                            ++ch.repeat_runs;
                            size_t ready = 0;
                            {
                                std::lock_guard<AudioLock> lock(ch.q.mu);
                                ready = ch.q.ready();
                            }
                            objc.reportAudioRepeat(
                                ready * 1000.0 /
                                    (ch.sample_rate * frame_bytes),
                                ch.repeat_runs);
                        }
                    } else {
                        ch.repeating = false;
                    }
                    prev = cur;
                }
                if (prev) ch.repeat_tail.assign(prev, prev + rep_bytes);
            }
        }

        // An empty buffer from a guest that is mid-stream means "not ready
        // yet", not "silence is what the music does here" -- and pushing it
        // puts a hole in the stream *in front of* audio the ring is already
        // holding, which the listener hears one ring-depth later.
        //
        // That this is what happens is measured and not deduced. With guest
        // threads on host threads, every dropout measured on a guest
        // had 61-93 ms still queued (see ObjCBridge::reportAudioDropout) with
        // all its guest threads running and nothing refused; and the
        // cooperative arm (gone since 2026-12), which ran the guest's decode
        // servers from `pumpThreads()` between every render call, produced
        // **no** silent slice at all through the whole of gameplay. So mid-song an empty
        // slice is the ask arriving ahead of the decode, and the ring already
        // holds the answer: wait.
        //
        // Two bounds on the waiting, and the second is not a refinement of the
        // first -- it is what stops this being a spin.
        //
        //   * the ring must hold more than one CoreAudio callback's worth, so
        //     that what is left over is longer than any single pull. While the
        //     ring is being played from this is already a wall clock bound: it
        //     loses a slice every 23 ms whatever this code does, so it reaches
        //     the floor within a slice or two and the silence goes in.
        //   * and the waiting itself is capped at one queue depth. A ring
        //     nobody is pulling from -- the unit the guest stopped when the
        //     song ended -- does not drain at all, and there the floor never
        //     arrives: without this the first silent slice after the music ends
        //     is held for ever and the guest is asked for the same stretch on
        //     every callback for the rest of the run. Measured before the cap
        //     was here: 4081 held slices and still climbing after the
        //     song.
        //
        // The cap was first written as "the ring must have been pulled from
        // since the last hold", which is wrong in the other direction and was
        // caught by the report below naming it: the pump asks for audio several
        // times per frame and CoreAudio pulls every 10 ms, so that test refused
        // within a millisecond of each hold and the dropouts came straight
        // back. Time is what has to bound this, because time is what the ring
        // is measured in.
        //
        // All of which is also what keeps the gap counter a measurement rather
        // than a definition: it counts what reaches the ring, and a guest that
        // is really silent still reaches it.
        static const bool push_silent = getenv("IOS32_APUSH_SILENT") != nullptr;
        // Which of them refused, for the dropout report. A report that only
        // said "the guest went quiet" would leave the reader to assume which,
        // and assuming that is how an afternoon goes missing.
        const char* not_held = push_silent ? "IOS32_APUSH_SILENT is set" : "";
        size_t ring_bytes = 0;
        if (quiet && ch.heard && !push_silent) {
            size_t ready;
            {
                std::lock_guard<AudioLock> lock(ch.q.mu);
                ready = ch.q.ready();
            }
            ring_bytes = ready;
            const double now = std::chrono::duration<double>(
                                   std::chrono::steady_clock::now()
                                       .time_since_epoch())
                                   .count();
            if (ch.held_since == 0.0) ch.held_since = now;
            // What has to be left after a hold is more than one pull, and a
            // pull is what CoreAudio asks for -- 235 to 552 frames on this
            // device -- not the guest's slice, which is 1024 and has nothing to
            // do with the speaker. Written as two slices it came to 46 ms where
            // the stated requirement is 13, and a ring holding 27 to 29 ms --
            // above what the callback needed, below what the test asked for --
            // had its slice pushed as silence instead of being waited for.
            //
            // Two pulls, so that the one after the one in flight is covered
            // too. Bounded on both sides: never below a whole slice, because
            // a device that has only ever asked for 235 frames should still
            // not let the ring run to nothing; and never above half the
            // target, or a large pull would turn the hold-back off on a
            // setting that has room for it.
            const size_t pull = ch.pull_frames.load(std::memory_order_relaxed);
            size_t floor_bytes = 2 * pull * frame_bytes;
            if (floor_bytes < slice_bytes) floor_bytes = slice_bytes;
            if (floor_bytes > fill_bytes / 2) floor_bytes = fill_bytes / 2;
            not_held = ready < floor_bytes
                           ? "the ring was already short"
                           : now - ch.held_since >= kHoldGrace
                                 ? "the guest had had its grace and not come back"
                                 : "";
            if (!*not_held) {
                ++ch.held;
                // Not consumed, so the guest is asked for the same stretch
                // again rather than for the one after it.
                ch.time -= kSliceFrames;
                break;
            }
        }

        if (quiet) {
            if (ch.heard) {
                // The first slice of a run is the interesting one: the guest
                // was producing audio a moment ago and now is not, and this is
                // the only instant at which what everybody was doing explains
                // it. Later slices of the same run say nothing new.
                if (ch.silent_run == 0) {
                    const double rate =
                        ch.sample_rate > 0 ? ch.sample_rate : 44100.0;
                    objc.reportAudioDropout(
                        ring_bytes * 1000.0 / (rate * frame_bytes),
                        static_cast<double>(ring_bytes) / slice_bytes,
                        not_held);
                }
                ++ch.silent_run;
            }
        } else {
            if (ch.silent_run) {
                ++ch.gaps;
                ch.gap_slices += ch.silent_run;
                const double rate = ch.sample_rate > 0 ? ch.sample_rate : 44100.0;
                const uint64_t ms = static_cast<uint64_t>(
                    ch.silent_run * kSliceFrames * 1000.0 / rate);
                if (ms > ch.worst_gap_ms) ch.worst_gap_ms = ms;
                ch.silent_run = 0;
            }
            ch.heard = true;
            // The guest is back, so the next time it goes quiet gets its own
            // grace rather than the remains of this one.
            ch.held_since = 0.0;
        }

        // IOS32_AUDIODUMP writes what the guest produced to a raw file in the
        // app container. Being unable to hear the simulator is not the same as
        // there being nothing to hear, and the counters cannot tell a stream
        // that is quiet from one that is intermittent.
        // One file per unit. Both units used to write into one audio.raw,
        // which made every waveform statistic describe an interleaving of two
        // unrelated streams -- the music and the effects mixer -- rather than
        // anything a listener hears.
        //
        // Read once. getenv is a linear walk of the environment with a strncmp
        // at each entry, and this sits in the refill loop -- so a run with the
        // variable unset paid for the whole environment on every slice, up to
        // 32 of them per pump, for an answer that cannot change.
        static const bool want_dump = getenv("IOS32_AUDIODUMP") != nullptr;
        if (!ch.dump && want_dump) {
            NSString* dir = NSSearchPathForDirectoriesInDomains(
                NSDocumentDirectory, NSUserDomainMask, YES)[0];
            int idx = 0;
            for (RenderChannel* c2 : channels_) {
                if (c2 == &ch) break;
                ++idx;
            }
            NSString* p = [dir stringByAppendingPathComponent:
                [NSString stringWithFormat:@"audio-u%d.raw", idx]];
            NSLog(@"ios32: dumping unit %p audio to %@", ch.unit, p);
            ch.dump = fopen(p.UTF8String, "wb");
        }
        if (ch.dump) fwrite(src, 1, n, ch.dump);
        std::lock_guard<AudioLock> lock(ch.q.mu);
        ch.q.push(src, n);
        ch.q.produced += n;
    }
}
