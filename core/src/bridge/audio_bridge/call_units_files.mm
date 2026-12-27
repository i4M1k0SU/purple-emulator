// Part of core/src/bridge/audio_bridge.mm: AudioBridge::call()'s chain: unit parameters and properties, AudioFile and AudioFileStream.
    // A listener on a unit's render, which CoreAudio calls before and after
    // each one. Registered against this side's channel rather than against
    // CoreAudio's unit, for the same reason the render callback is: the
    // guest's procs run from the frame loop and not on the real-time thread,
    // so the notification has to be raised where the render it is about
    // actually happens. See pumpChannel.
    //
    // One at a time. CoreAudio allows a list; nothing measured registers two,
    // and a second registration replacing the first is a failure that shows
    // up as missing samples rather than as a crash -- so it says so.
    // A parameter on a unit, forwarded -- and said, because the one that
    // matters is invisible otherwise.
    //
    // Kamcord's mixer is the embedded 3D mixer, and the pitch CocosDenshion
    // asks for with playEffect:pitch: is k3DMixerParam_PlaybackRate (4) set on
    // the input bus the sound plays on. The generated bridge forwards this call
    // correctly, but nothing said whether the unit took it, and a parameter the
    // unit refuses is a sound that plays at the wrong speed with no line to say
    // so. (AudioUnitSetParameter, AudioUnitParameterID, scope, element, Float32
    // value, UInt32 offset: the value is the fifth word on this ABI, on the
    // stack.)
    if (sym == "_AudioUnitSetParameter") {
        ++calls_;
        AudioUnit unit = static_cast<AudioUnit>(handle(a.u()));
        const AudioUnitParameterID id = a.u();
        const AudioUnitScope scope = a.u();
        const AudioUnitElement elem = a.u();
        const uint32_t bits = a.u();
        const uint32_t offset = a.u();
        float value;
        memcpy(&value, &bits, sizeof value);
        if (!unit) { ret(kAudioUnitErr_InvalidParameter); return true; }
        // An input's playback rate. Parameter 4 is the rate only on a 3D mixer,
        // so the unit's kind is asked first: '3dem', AU3DMixerEmbedded as the
        // guest named it, which this OS answers as the spatial mixer under the
        // same code.
        const bool playback_rate = [&] {
            if (id != 4 /* k3DMixerParam_PlaybackRate */ || scope != kAudioUnitScope_Input)
                return false;
            AudioComponentDescription desc = {};
            if (AudioComponent comp = AudioComponentInstanceGetComponent(unit))
                AudioComponentGetDescription(comp, &desc);
            return desc.componentType == kAudioUnitType_Mixer &&
                   desc.componentSubType == kAudioUnitSubType_SpatialMixer;
        }();
        // Held to the range the embedded 3D mixer has, 0.5 to 2: the era's
        // mixer played a rate past it at its end, where today's plays it as
        // asked. An engine that turns a pitch straight into this parameter was
        // tuned on the first. CocosDenshion's playEffect:pitch:3.8 came out
        // at nearly twice the speed it had on a phone -- a squeak a quarter
        // of its length, two octaves up, which reads as the sound being
        // quiet -- while every sound at a pitch of one was as it was.
        //
        // IOS32_ARATE_RAW=1 passes the rate through as asked, to compare.
        static const bool raw_rate = getenv("IOS32_ARATE_RAW") != nullptr;
        if (playback_rate && !raw_rate && (value > 2.0f || value < 0.5f)) {
            const float asked = value;
            value = std::min(std::max(value, 0.5f), 2.0f);
            static std::atomic<uint32_t> told{0};
            if (told.fetch_add(1, std::memory_order_relaxed) < 4) {
                NSLog(@"ios32: a 3D mixer input asked for a playback rate of %g; "
                      @"held to %g, the end of the range that mixer had",
                      asked, value);
            }
        }
        const OSStatus st = AudioUnitSetParameter(unit, id, scope, elem, value, offset);
        // Kept on its channel so that the pump fills it as deep as CoreAudio
        // will pull it; see RenderChannel::playback_rate.
        if (st == noErr && playback_rate)
            channelFor(unit, elem)->playback_rate.store(value > 0 ? value : 1.0f,
                                                        std::memory_order_relaxed);
        static uint64_t said = 0;
        if (st != noErr || ++said <= 12) {
            NSLog(@"ios32: AudioUnitSetParameter(unit %p, param %u, scope %u, "
                  @"elem %u) = %g -> %d", (void*)unit, (unsigned)id,
                  (unsigned)scope, (unsigned)elem, value, (int)st);
        }
        ret(static_cast<uint32_t>(st));
        return true;
    }
    if (sym == "_AudioUnitAddRenderNotify" || sym == "_AudioUnitRemoveRenderNotify") {
        ++calls_;
        AudioUnit unit = static_cast<AudioUnit>(handle(a.u()));
        const uint32_t proc = a.u();
        const uint32_t refcon = a.u();
        if (!unit) { ret(kAudioUnitErr_InvalidParameter); return true; }
        // The notify is the unit's, so it goes on every input of it -- the one
        // that exists now and, through channelFor, any registered later.
        RenderChannel* chan = channelFor(unit, 0);
        if (sym == "_AudioUnitRemoveRenderNotify") {
            if (chan->notify_fn == proc && chan->notify_ref == refcon) {
                chan->notify_fn = 0;
                chan->notify_ref = 0;
            }
        } else {
            if (chan->notify_fn && chan->notify_fn != proc) {
                NSLog(@"ios32: a second render notify on unit %p replaces the "
                      @"first (%#x -> %#x)", (void*)unit, chan->notify_fn, proc);
            }
            chan->notify_fn = proc;
            chan->notify_ref = refcon;
        }
        // Onto the unit's other inputs as well, for the reason channelFor
        // inherits it onto later ones: a mixer's notify is about the unit and
        // the render it wraps happens per input.
        for (RenderChannel* o : channels_) {
            if (o->unit == chan->unit && o != chan) {
                o->notify_fn = chan->notify_fn;
                o->notify_ref = chan->notify_ref;
            }
        }
        ret(0);
        return true;
    }
    if (sym == "_AudioUnitGetProperty") {
        ++calls_;
        AudioUnit unit = static_cast<AudioUnit>(handle(a.u()));
        AudioUnitPropertyID id = a.u();
        AudioUnitScope scope = a.u();
        AudioUnitElement elem = a.u();
        uint32_t data = a.u();
        uint32_t size = a.u();
        if (!unit) { ret(kAudioUnitErr_InvalidParameter); return true; }
        // The properties whose value is an object rather than bytes. The
        // guest's four bytes are a CFTypeRef to it and the unit's answer is a
        // host pointer, which does not fit -- what arrived was its low half,
        // and Everyplay sends a message to that half of the unit's ClassInfo
        // dictionary. Asked into a host word and handed over as a handle; the
        // reference the unit gives with it is the guest's, as the header says
        // it is the caller's. A preset is the same thing with a number in front
        // of the name.
        constexpr AudioUnitPropertyID kObjectValued[] = {
            kAudioUnitProperty_ClassInfo, kAudioUnitProperty_ParameterValueStrings,
            kAudioUnitProperty_FactoryPresets, kAudioUnitProperty_ElementName,
        };
        const bool object_valued =
            std::find(std::begin(kObjectValued), std::end(kObjectValued), id) !=
            std::end(kObjectValued);
        if (object_valued || id == kAudioUnitProperty_PresentPreset) {
            const uint32_t want = object_valued ? 4u : 8u;
            if (!data || !size || memory.read<uint32_t>(size) < want ||
                memory.regionEnd(data) < static_cast<uint64_t>(data) + want) {
                ret(kAudioUnitErr_InvalidPropertyValue);
                return true;
            }
            AUPreset preset{};
            CFTypeRef value = nullptr;
            UInt32 host_size = object_valued ? sizeof value : sizeof preset;
            OSStatus st = AudioUnitGetProperty(
                unit, id, scope, elem,
                object_valued ? static_cast<void*>(&value) : static_cast<void*>(&preset),
                &host_size);
            if (st == noErr) {
                if (object_valued) {
                    memory.write<uint32_t>(data, value ? objc.handleFor((void*)value) : 0);
                } else {
                    memory.write<uint32_t>(data, static_cast<uint32_t>(preset.presetNumber));
                    memory.write<uint32_t>(data + 4, preset.presetName
                                                      ? objc.handleFor((void*)preset.presetName)
                                                      : 0);
                }
                memory.write<uint32_t>(size, want);
            }
            ret(static_cast<uint32_t>(st));
            return true;
        }
        // The stream format of element 0 of an output unit given the format
        // it starts with (started_units_). Asked on the global scope, it is
        // the format it was given, which is on input 0: a guest of iPhone OS
        // 2 reads the fraction bits of its samples off this answer, and
        // today's unit answers the global scope with a format of its own --
        // on a Mac the hardware side's, at the hardware's rate. And asked on
        // the output scope, the hardware's side, it is at the rate input 0
        // was given, the guest session's: on the device the two sides say
        // one rate (0 on a unit as it is made, fw.audiohw.RemoteIO.defaults),
        // and a guest that reads the hardware's side for the rate to make its
        // sound at, and sets nothing, is played at input 0's.
        // An input fed packets says the format the guest gave it, and not the
        // samples' its unit was given for it.
        if (id == kAudioUnitProperty_StreamFormat && scope == kAudioUnitScope_Input) {
            for (RenderChannel* c : channels_) {
                if (c->unit != (void*)unit || c->element != elem || !c->packets) continue;
                constexpr uint32_t want = sizeof(AudioStreamBasicDescription);
                if (!data || !size || memory.read<uint32_t>(size) < want ||
                    memory.regionEnd(data) < static_cast<uint64_t>(data) + want) {
                    ret(kAudioUnitErr_InvalidPropertyValue);
                    return true;
                }
                memory.writeBytes(data, c->packets->format(), want);
                memory.write<uint32_t>(size, want);
                ret(noErr);
                return true;
            }
        }
        const bool started = id == kAudioUnitProperty_StreamFormat && elem == 0 &&
                             hasStartingFormat(unit);
        if (started && scope == kAudioUnitScope_Global) scope = kAudioUnitScope_Input;
        const OSStatus got = AudioUnitGetProperty(unit, id, scope, elem, ptr(data),
                                                  static_cast<UInt32*>(ptr(size)));
        UnitFormat given;
        if (got == noErr && started && scope == kAudioUnitScope_Output && unitSessionRateOn() &&
            outputUnitMeetsHardware(unit) && data &&
            memory.regionEnd(data) >= static_cast<uint64_t>(data) + 8 &&
            unitInputFormat(unit, 0, &given) && given.sample_rate > 0) {
            memory.write<double>(data, given.sample_rate);
        }
        ret(static_cast<uint32_t>(got));
        return true;
    }

    // Audio pulled *out* of a unit rather than pushed into one, which is how a
    // guest of this era reads the microphone: AudioUnitRender on the input bus
    // of the same RemoteIO unit it already plays through. A guest that records
    // through FMOD reaches it in FMOD::OutputCoreAudio::updateRecord, from
    // inside the render callback FMOD installed -- and an unbridged import
    // ends the callback it is in, which here is the pump's own call into the
    // guest, so the cost of not having this is the whole of that unit's audio
    // and not merely its recording.
    //
    // Forwarded rather than answered, and that is the substance of it: whether
    // a unit may be rendered from the thread that is asking is CoreAudio's own
    // question and it has a status for exactly that, so the answer comes from
    // the unit rather than from a guess made here. What this side must not
    // pretend about is the context. A guest render callback does not run on
    // CoreAudio's real-time thread -- it runs from the frame loop, a queue
    // depth ahead of the samples reaching the speaker, see queuedRender -- so
    // a pull of a live output unit's input bus arrives outside the render
    // cycle it belongs to, and whatever AudioUnitRender makes of that is a
    // status its caller already has to handle. FMOD turns a non-zero one into
    // an error of its own and goes on without recording, which is a better
    // answer than a dead audio thread and a truer one than silence invented
    // here.
    if (sym == "_AudioUnitRender") {
        ++calls_;
        AudioUnit unit = static_cast<AudioUnit>(handle(a.u()));
        uint32_t flags = a.u();
        uint32_t ts = a.u();
        AudioUnitElement bus = a.u();
        uint32_t frames = a.u();
        uint32_t abl = a.u();
        // The timestamp is required where the flags word is not: the flags are
        // documented as optional, and there is no timestamp to invent for a
        // unit whose clock this side does not keep.
        if (!unit || !ts || !abl) { ret(kAudioUnitErr_InvalidParameter); return true; }

        // An AudioUnitRenderActionFlags is a UInt32, and an AudioTimeStamp is
        // sixty-four bytes of fixed-width scalars at eight-byte alignment with
        // no pointer among them, so both are laid out the same at both widths
        // and are read where the guest put them -- the render pump below fills
        // a guest one field by field, in those same sixty-four bytes. The
        // buffer list is the one that does not cross: 4-byte mData and twelve
        // bytes to an AudioBuffer rather than sixteen, unpacked exactly as in
        // ExtAudioFileRead below.
        uint32_t n = memory.read<uint32_t>(abl);
        if (n == 0 || n > 64) {
            if (err) *err = "AudioUnitRender: buffer list has " +
                            std::to_string(n) + " buffers";
            return false;
        }
        std::vector<uint8_t> storage(sizeof(AudioBufferList) +
                                     (n - 1) * sizeof(AudioBuffer));
        auto* host = reinterpret_cast<AudioBufferList*>(storage.data());
        host->mNumberBuffers = n;
        for (uint32_t i = 0; i < n; ++i) {
            uint32_t g = abl + 4 + i * 12;
            uint32_t size = memory.read<uint32_t>(g + 4);
            uint32_t data = memory.read<uint32_t>(g + 8);
            // A null mData is a legitimate way to make this call -- it asks the
            // unit for a buffer of its own -- and it is the one form of it this
            // bridge has no answer to, because what would come back is a host
            // address and a guest cannot follow one. Refused by name rather
            // than papered over: the alternative is to size a buffer out of a
            // stream format nobody here has read and hand the guest whatever
            // was in it.
            if (!data) {
                if (err) *err = "AudioUnitRender: buffer " + std::to_string(i) +
                                " has no memory of its own, so the unit would"
                                " answer with a host address the guest cannot"
                                " follow";
                return false;
            }
            if (size && memory.regionEnd(data) < uint64_t(data) + size) {
                if (err) {
                    char buf[96];
                    snprintf(buf, sizeof buf,
                             "AudioUnitRender: buffer %u is %#x + %u, not mapped",
                             i, data, size);
                    *err = buf;
                }
                return false;
            }
            host->mBuffers[i].mNumberChannels = memory.read<uint32_t>(g);
            host->mBuffers[i].mDataByteSize = size;
            host->mBuffers[i].mData = ptr(data);
        }

        OSStatus st = AudioUnitRender(
            unit, static_cast<AudioUnitRenderActionFlags*>(ptr(flags)),
            static_cast<const AudioTimeStamp*>(ptr(ts)), bus, frames, host);

        // Where the samples ended up, which is not always where they were
        // asked for: a unit may answer with a buffer of its own even when it
        // was handed one, and that address cannot go into the guest's list. So
        // the bytes are copied into the buffer the guest supplied and the
        // guest keeps the pointer it already had. The count is written back
        // either way, because AudioUnitRender shortens it to what it produced.
        for (uint32_t i = 0; i < n; ++i) {
            uint32_t g = abl + 4 + i * 12;
            uint32_t size = memory.read<uint32_t>(g + 4);
            void* mine = ptr(memory.read<uint32_t>(g + 8));
            UInt32 got = host->mBuffers[i].mDataByteSize;
            if (got > size) got = size;
            if (got && mine && host->mBuffers[i].mData &&
                host->mBuffers[i].mData != mine) {
                memcpy(mine, host->mBuffers[i].mData, got);
            }
            memory.write<uint32_t>(g + 4, got);
        }
        // The first few failures and no more. This is a render path and the
        // guest's own caller usually swallows the status, so without a line
        // here a microphone that never delivers a sample looks exactly like a
        // room that is quiet.
        if (st != noErr) {
            static int reports = 0;
            if (reports < 4) {
                ++reports;
                NSLog(@"ios32: AudioUnitRender(unit %p, bus %u, %u frames) -> %d",
                      (void*)unit, bus, frames, (int)st);
            }
        }
        ret(static_cast<uint32_t>(st));
        return true;
    }

    // -------------------------------------------------------- AudioFile
    // Straight forwards. Every property these guests ask for -- the stream
    // description, the packet size bound, the magic cookie, the channel layout
    // -- is either a scalar or a struct of scalars laid out the same at both
    // widths, so the guest's own buffer can be filled in place.
    if (sym == "_AudioFileOpenURL") {
        ++calls_;
        CFURLRef url = static_cast<CFURLRef>(objc.objectFor(a.u()));
        uint32_t perms = a.u();
        uint32_t hint = a.u();
        uint32_t out = a.u();
        if (!url) { ret(kAudio_ParamError); return true; }
        // An Ogg file is no type iOS 9's AudioFile reads; see audioBytesAreOgg.
        if (urlNamesOgg(url)) {
            if (out) memory.write<uint32_t>(out, 0);
            ret(static_cast<uint32_t>(kAudioFileUnsupportedFileTypeError));
            return true;
        }
        AudioFileID file = nullptr;
        OSStatus st = AudioFileOpenURL(url, static_cast<AudioFilePermissions>(perms),
                                       hint, &file);
        if (out) memory.write<uint32_t>(out, st == noErr ? token(file) : 0);
        ret(static_cast<uint32_t>(st));
        return true;
    }
    // The same file, opened over bytes the guest already has rather than over a
    // path: with the audio unpacked from an archive into guest memory there is
    // nothing on disk to name and AudioFileOpenURL cannot be reached at all.
    // See GuestFile above for what has to exist for a guest function pointer to
    // be callable from CoreAudio.
    if (sym == "_AudioFileOpenWithCallbacks") {
        ++calls_;
        uint32_t client = a.u();
        uint32_t read_fn = a.u(), write_fn = a.u();
        uint32_t size_fn = a.u(), set_size_fn = a.u();
        uint32_t hint = a.u();
        uint32_t out = a.u();
        // The two the API requires. The other two are only there for a file the
        // guest means to write, and a guest that only reads passes NULL for
        // them.
        if (!read_fn || !size_fn) { ret(kAudio_ParamError); return true; }
        // The one guest address this call writes through, so the one that has
        // to be bounded. Everything else it is handed is either a function
        // address, which is only ever branched to, or the guest's own client
        // data, which is passed back to the guest untouched -- neither is
        // dereferenced here or in the procs.
        if (!out || !memory.isWritable(out) ||
            memory.regionEnd(out) < static_cast<uint64_t>(out) + 4) {
            NSLog(@"ios32: AudioFileOpenWithCallbacks: outAudioFile %#x is not a"
                   " writable word", out);
            ret(kAudio_ParamError);
            return true;
        }

        auto* f = new GuestFile();
        f->objc = &objc;
        f->memory = &memory;
        f->heap = &heap;
        f->client = client;
        f->read_fn = read_fn;
        f->write_fn = write_fn;
        f->size_fn = size_fn;
        f->set_size_fn = set_size_fn;
        // Allocated before the open and not inside the read proc, because the
        // open reads: AudioFile sniffs the header to decide what parser to
        // build, and a proc that had to allocate first would be allocating
        // from the guest heap while the guest is stopped in this trap.
        f->actual = heap.alloc(4);
        if (!f->actual) { delete f; ret(kAudio_ParamError); return true; }
        memory.write<uint32_t>(f->actual, 0);

        // Read whole first where it can be; see readWholeGuestFile.
        if (!write_fn) readWholeGuestFile(f, static_cast<uint64_t>(guestFileGetSize(f)));
        AudioFileID file = nullptr;
        // An Ogg file is no type iOS 9's AudioFile reads (audioBytesAreOgg):
        // refused here as the framework's own refusals are, below.
        const bool ogg = f->whole_read && audioBytesAreOgg(f->whole.data(), f->whole.size());
        OSStatus st = ogg ? static_cast<OSStatus>(kAudioFileUnsupportedFileTypeError)
                          : AudioFileOpenWithCallbacks(
                                f, guestFileRead, write_fn ? guestFileWrite : nullptr,
                                guestFileGetSize, set_size_fn ? guestFileSetSize : nullptr,
                                hint, &file);
        if (st != noErr || !file) {
            if (f->scratch) heap.free(f->scratch);
            heap.free(f->actual);
            delete f;
            memory.write<uint32_t>(out, 0);
            ret(static_cast<uint32_t>(st != noErr ? st
                                                  : kAudioFileUnspecifiedError));
            return true;
        }
        f->host = file;
        f->tok = token(file);
        files_.push_back(f);
        memory.write<uint32_t>(out, f->tok);
        // A type id reads as four characters big-endian, and is zero when the
        // guest declines to guess.
        const char fourcc[5] = {char(hint >> 24), char(hint >> 16),
                                char(hint >> 8), char(hint), 0};
        NSLog(@"ios32: AudioFile %u opened on the guest's own reader: %llu bytes,"
              @" hint %s, read %#x get-size %#x",
              token(file), (unsigned long long)f->size, hint ? fourcc : "none",
              read_fn, size_fn);
        ret(noErr);
        return true;
    }
    if (sym == "_AudioFileStreamOpen") {
        ++calls_;
        uint32_t client = a.u();
        uint32_t listener = a.u(), packets = a.u();
        uint32_t hint = a.u();
        uint32_t out = a.u();
        // The one guest address this call writes through, so the one that has
        // to be bounded; see _AudioFileOpenWithCallbacks for the rest of the
        // argument. Both procs may be null -- an app that only wants the
        // format passes no packets proc -- and AudioFileStream accepts that.
        if (!out || !memory.isWritable(out) ||
            memory.regionEnd(out) < static_cast<uint64_t>(out) + 4) {
            NSLog(@"ios32: AudioFileStreamOpen: outAudioFileStream %#x is not a"
                   " writable word", out);
            ret(kAudio_ParamError);
            return true;
        }
        auto* f = new GuestFileStream();
        f->objc = &objc;
        f->memory = &memory;
        f->heap = &heap;
        f->client = client;
        f->listener_fn = listener;
        f->packets_fn = packets;
        // Before the open, not inside the proc: the first property arrives
        // while AudioFileStreamParseBytes is running, and a proc that had to
        // allocate would be taking from the guest heap with the guest stopped
        // in a trap. Same reasoning as GuestFile::actual.
        f->flags_cell = heap.alloc(4);
        if (!f->flags_cell) { delete f; ret(kAudio_ParamError); return true; }
        memory.write<uint32_t>(f->flags_cell, 0);

        AudioFileStreamID stream = nullptr;
        OSStatus st = AudioFileStreamOpen(
            f, listener ? guestStreamProperty : nullptr,
            packets ? guestStreamPackets : nullptr, hint, &stream);
        if (st != noErr || !stream) {
            heap.free(f->flags_cell);
            delete f;
            memory.write<uint32_t>(out, 0);
            ret(static_cast<uint32_t>(st != noErr ? st
                                                  : kAudioFileUnspecifiedError));
            return true;
        }
        f->host = stream;
        f->tok = token(stream);
        streams_.push_back(f);
        memory.write<uint32_t>(out, f->tok);
        const char fourcc[5] = {char(hint >> 24), char(hint >> 16),
                                char(hint >> 8), char(hint), 0};
        NSLog(@"ios32: AudioFileStream %u opened: hint %s, property %#x "
              @"packets %#x", f->tok, hint ? fourcc : "none", listener, packets);
        ret(noErr);
        return true;
    }
    // Refused by the generator over its last argument -- a pointer to an enum,
    // and nothing in C says how wide one is -- so it is written out here with
    // the rest of its family. Four bytes on both sides: the flags are an
    // unfixed enum, which is int-sized in AAPCS32 and AAPCS64 alike, and the
    // guest's own word is passed straight through in and out.
    //
    // The packet offset is an SInt64 by value. See Args::u64 for why that is
    // two ordinary words here and not an even register pair.
    if (sym == "_AudioFileStreamSeek") {
        ++calls_;
        GuestFileStream* f = streamFor(a.u());
        const int64_t packet = static_cast<int64_t>(a.u64());
        const uint32_t out_offset = a.u();
        const uint32_t io_flags = a.u();
        if (!f) { ret(kAudio_ParamError); return true; }
        SInt64 byte_offset = 0;
        UInt32 flags = io_flags ? memory.read<uint32_t>(io_flags) : 0;
        OSStatus st = AudioFileStreamSeek(f->host, packet, &byte_offset,
                                          &flags);
        if (st == noErr) {
            if (out_offset) {
                const uint64_t v = static_cast<uint64_t>(byte_offset);
                memory.write<uint32_t>(out_offset, static_cast<uint32_t>(v));
                memory.write<uint32_t>(out_offset + 4,
                                    static_cast<uint32_t>(v >> 32));
            }
            if (io_flags) memory.write<uint32_t>(io_flags, flags);
        }
        ret(static_cast<uint32_t>(st));
        return true;
    }
    // Hand-written only because the record behind the token has to go back:
    // the generated form would close the stream and leave the guest memory the
    // procs bounce through allocated for the rest of the session, and leave
    // streams_ holding a pointer to a stream that no longer exists.
    if (sym == "_AudioFileStreamClose") {
        ++calls_;
        const uint32_t tok = a.u();
        // By token and not through the handle table, for the reason
        // _AudioFileClose gives: a stopped session has already closed this and
        // the table still holds what was closed.
        GuestFileStream* gs = nullptr;
        size_t at = 0;
        for (size_t i = 0; i < streams_.size(); ++i) {
            if (streams_[i]->tok != tok) continue;
            gs = streams_[i];
            at = i;
            break;
        }
        AudioFileStreamID s =
            gs ? gs->host : static_cast<AudioFileStreamID>(handle(tok));
        if (!s) { ret(kAudio_ParamError); return true; }
        OSStatus st = AudioFileStreamClose(s);
        if (gs) {
            streams_.erase(streams_.begin() + static_cast<long>(at));
            if (gs->data) heap.free(gs->data);
            if (gs->descs) heap.free(gs->descs);
            if (gs->flags_cell) heap.free(gs->flags_cell);
            delete gs;
        }
        ret(static_cast<uint32_t>(st));
        return true;
    }
    if (sym == "_AudioFileClose") {
        ++calls_;
        const uint32_t tok = a.u();
        // A file opened on the guest's own reader is found by its token rather
        // than by the pointer the token names. The two differ in exactly one
        // case and it is the one that matters: a session that has stopped has
        // already closed the file, and the handle table still holds the pointer
        // that was closed. Going through it would close it a second time.
        GuestFile* gf = nullptr;
        for (size_t i = 0; i < files_.size(); ++i) {
            if (files_[i]->tok != tok) continue;
            gf = files_[i];
            break;
        }
        AudioFileID f = gf ? gf->host : static_cast<AudioFileID>(handle(tok));
        if (!f) { ret(kAudio_ParamError); return true; }
        OSStatus st;
        {  // Off the turn; see AudioFileGetPropertyInfo. Close waits on the same
           // per-file lock, so a hosted thread holding the turn here would be the
           // other half of that ABBA.
            HostCall out(objc);
            st = AudioFileClose(f);
        }
        // The record and the two guest allocations behind it go back here. The
        // turn was free across the close, so another audio call may have moved
        // the vector meanwhile; find the record again by identity rather than by
        // an index taken before. AudioFile cannot call a closed file's procs, so
        // nothing else can still be holding them.
        if (gf) {
            for (size_t i = 0; i < files_.size(); ++i) {
                if (files_[i] != gf) continue;
                files_.erase(files_.begin() + static_cast<long>(i));
                break;
            }
            if (gf->scratch) heap.free(gf->scratch);
            if (gf->actual) heap.free(gf->actual);
            delete gf;
        }
        ret(static_cast<uint32_t>(st));
        return true;
    }
    // Both askers of a file's properties, and both of them say which property
    // when the answer is a refusal.
    //
    // A property that fails here is a decoder that stops, and the status alone
    // does not say what was asked for: everything before it can be noErr, and
    // then one AudioFileGetProperty answers '!siz' and the guest stops the
    // queue, disposes it and closes the file without decoding a frame. Which
    // property that was is the whole question.
    auto say_property = [](const char* which, AudioFilePropertyID id,
                           uint32_t asked, OSStatus st) {
        if (st == noErr) return;
        static uint32_t said = 0;
        if (++said > 24) return;
        const char name[5] = {char(id >> 24), char(id >> 16), char(id >> 8),
                              char(id), 0};
        const uint32_t code = static_cast<uint32_t>(st);
        const char why[5] = {char(code >> 24), char(code >> 16),
                             char(code >> 8), char(code), 0};
        NSLog(@"ios32: %s('%s') refused: %s (%d), %u byte(s) asked for", which,
              name, why, (int)st, asked);
    };
    // The properties whose data is items the guest lays out otherwise --
    // the frame-and-packet translations, twenty bytes to the guest and
    // twenty-four here, and the format list, forty-four bytes an item and
    // forty-eight here (audioPropertyItemWidths) -- asked of a file or of a
    // file stream through `get`, the framework's own call. The guest's items
    // are widened into a buffer of this side's, as many whole ones as its size
    // holds -- the first member of a translation is the guest's question --
    // and the answer narrowed back into the guest's, with its size in the
    // guest's units. CoreAudio compares the size it is given against its own
    // and answers kAudioFileBadPropertySizeError for anything else, so the
    // guest's honest sizeof was refused, and a guest that is refused a
    // translation stops its queue and closes the file without decoding a
    // frame; the format list, asked with the guest's forty-four bytes an
    // item, was written forty-eight bytes an item into it.
    auto itemsAtGuestWidth = [&](uint32_t id, uint32_t size, uint32_t data,
                                 const std::function<OSStatus(UInt32*, void*)>& get,
                                 OSStatus* st) {
        uint32_t gw = 0, hw = 0;
        if (!audioPropertyItemWidths(id, &gw, &hw) || !size || !data) return false;
        const uint32_t asked = memory.read<uint32_t>(size);
        if (memory.regionEnd(data) < uint64_t(data) + asked) {
            *st = kAudio_ParamError;
            return true;
        }
        const uint32_t n = asked / gw;
        std::vector<uint8_t> wide(std::max<uint32_t>(n, 1) * hw, 0);
        uint8_t* narrow = static_cast<uint8_t*>(ptr(data));
        audioPropertyItemsCopy(narrow, asked, gw, wide.data(), n * hw, hw);
        UInt32 host_size = n * hw;
        *st = get(&host_size, wide.data());
        if (*st == noErr) {
            const uint32_t got = audioPropertyItemsCopy(wide.data(), host_size, hw, narrow, asked, gw);
            memory.write<uint32_t>(size, got * gw);
        }
        return true;
    };
    // And what a property's size is to the guest, from this side's: as many
    // of the guest's items as there are of this side's, or one pointer of
    // four bytes for a reference.
    auto sizeAtGuestWidth = [&](uint32_t id, uint32_t size) {
        if (!size || memory.regionEnd(size) < uint64_t(size) + 4) return;
        uint32_t gw = 0, hw = 0;
        if (audioPropertyItemWidths(id, &gw, &hw))
            memory.write<uint32_t>(size, memory.read<uint32_t>(size) / hw * gw);
        if (audioFilePropertyIsReference(id)) memory.write<uint32_t>(size, 4);
    };
    if (sym == "_AudioFileGetPropertyInfo") {
        ++calls_;
        AudioFileID f = static_cast<AudioFileID>(handle(a.u()));
        AudioFilePropertyID id = a.u();
        uint32_t size = a.u(), writable = a.u();
        if (!f) { ret(kAudio_ParamError); return true; }
        // The turn comes off across it. AudioFile takes a lock of its own per
        // file, and this call blocks on it -- so a hosted guest thread that
        // holds the emulator turn here is holding it while it waits, and the
        // thread that would let go of the file lock is the main thread, which
        // needs the turn to run the file's own getSize callback. That is the
        // ABBA: main in AudioFileReadPacketData holds the file lock and wants
        // the turn; a hosted thread in this call holds the turn and wants the
        // file lock. Off the turn, this waits for the file lock without it, and
        // the main thread's callback can run.
        OSStatus st;
        {
            HostCall out(objc);
            st = AudioFileGetPropertyInfo(f, id, static_cast<UInt32*>(ptr(size)),
                                          static_cast<UInt32*>(ptr(writable)));
        }
        // Answered in the guest's own units, so that a guest which asks how
        // big before it asks for the thing gets a number its next call can
        // use; a reference is a pointer of the guest's (see
        // audioReferenceAtGuestWidth).
        if (st == noErr) sizeAtGuestWidth(id, size);
        say_property("AudioFileGetPropertyInfo", id,
                     size ? memory.read<uint32_t>(size) : 0, st);
        ret(static_cast<uint32_t>(st));
        return true;
    }
    if (sym == "_AudioFileGetProperty") {
        ++calls_;
        AudioFileID f = static_cast<AudioFileID>(handle(a.u()));
        AudioFilePropertyID id = a.u();
        uint32_t size = a.u(), data = a.u();
        if (!f) { ret(kAudio_ParamError); return true; }
        const uint32_t asked = size ? memory.read<uint32_t>(size) : 0;
        OSStatus laid = noErr;
        if (itemsAtGuestWidth(id, size, data, [&](UInt32* n, void* into) {
                HostCall out(objc);  // off the turn; see AudioFileGetPropertyInfo
                return AudioFileGetProperty(f, id, n, into);
            }, &laid)) {
            say_property("AudioFileGetProperty", id, asked, laid);
            ret(static_cast<uint32_t>(laid));
            return true;
        }
        if (audioFilePropertyIsReference(id) && size && data &&
            memory.regionEnd(data) >= uint64_t(data) + 4) {
            // The info dictionary and the artwork: a reference, asked at
            // this side's width and handed over as a handle in the guest's
            // four bytes. Copied for the caller, so the guest owns it and its
            // CFRelease is one the ledger knows of. See
            // audioReferenceAtGuestWidth.
            const void* ref = nullptr;
            OSStatus st;
            {  // Off the turn; see AudioFileGetPropertyInfo.
                HostCall out(objc);
                st = audioReferenceAtGuestWidth(asked, [&](uint32_t* n, void* into) {
                    UInt32 host_size = *n;
                    const OSStatus got = AudioFileGetProperty(f, id, &host_size, into);
                    *n = host_size;
                    return static_cast<int>(got);
                }, &ref);
            }
            if (st == noErr) {
                const uint32_t word = ref ? objc.handleFor(const_cast<void*>(ref)) : 0;
                memory.write<uint32_t>(data, word);
                memory.write<uint32_t>(size, 4);
                if (word) objc.guestOwnsCreated(word);
            }
            say_property("AudioFileGetProperty", id, asked, st);
            ret(static_cast<uint32_t>(st));
            return true;
        }
        OSStatus st;
        {  // Off the turn; see AudioFileGetPropertyInfo.
            HostCall out(objc);
            st = AudioFileGetProperty(f, id, static_cast<UInt32*>(ptr(size)),
                                      ptr(data));
        }
        say_property("AudioFileGetProperty", id, asked, st);
        ret(static_cast<uint32_t>(st));
        return true;
    }
    // A file stream's properties, which are a file's under the same codes and
    // were generated: the guest's own pointers went to the framework as they
    // came, so a frame's packet was refused at the guest's twenty bytes, the
    // format list -- which a stream of HE-AAC is played from -- was written
    // forty-eight bytes an item into the guest's forty-four, and the info
    // dictionary was refused at the guest's four. Asked as a file's are, and
    // not off the turn: a stream has no lock a callback of the guest's waits
    // for.
    if (sym == "_AudioFileStreamGetPropertyInfo") {
        ++calls_;
        GuestFileStream* gs = streamFor(a.u());
        const uint32_t id = a.u(), size = a.u(), writable = a.u();
        if (!gs) { ret(kAudio_ParamError); return true; }
        const OSStatus st = AudioFileStreamGetPropertyInfo(gs->host, id, static_cast<UInt32*>(ptr(size)),
                                                           static_cast<Boolean*>(ptr(writable)));
        if (st == noErr) sizeAtGuestWidth(id, size);
        ret(static_cast<uint32_t>(st));
        return true;
    }
    if (sym == "_AudioFileStreamGetProperty") {
        ++calls_;
        GuestFileStream* gs = streamFor(a.u());
        const uint32_t id = a.u(), size = a.u(), data = a.u();
        if (!gs) { ret(kAudio_ParamError); return true; }
        OSStatus st = noErr;
        if (itemsAtGuestWidth(id, size, data, [&](UInt32* n, void* into) {
                return AudioFileStreamGetProperty(gs->host, id, n, into);
            }, &st)) {
            ret(static_cast<uint32_t>(st));
            return true;
        }
        if (audioFilePropertyIsReference(id) && size && data &&
            memory.regionEnd(data) >= uint64_t(data) + 4) {
            // The info dictionary, the caller's to release, as a file's is.
            const void* ref = nullptr;
            st = audioReferenceAtGuestWidth(memory.read<uint32_t>(size), [&](uint32_t* n, void* into) {
                UInt32 host_size = *n;
                const OSStatus got = AudioFileStreamGetProperty(gs->host, id, &host_size, into);
                *n = host_size;
                return static_cast<int>(got);
            }, &ref);
            if (st == noErr) {
                const uint32_t word = ref ? objc.handleFor(const_cast<void*>(ref)) : 0;
                memory.write<uint32_t>(data, word);
                memory.write<uint32_t>(size, 4);
                if (word) objc.guestOwnsCreated(word);
            }
            ret(static_cast<uint32_t>(st));
            return true;
        }
        st = AudioFileStreamGetProperty(gs->host, id, static_cast<UInt32*>(ptr(size)), ptr(data));
        ret(static_cast<uint32_t>(st));
        return true;
    }
    // A property set, through `set`, the framework's own call: the guest's
    // items widened as a get widens them, a reference's handle given as this
    // side's pointer, and everything else the guest's own bytes, which they
    // are the same as on both sides.
    auto setAtGuestWidth = [&](uint32_t id, uint32_t size, uint32_t data,
                               const std::function<OSStatus(UInt32, const void*)>& set) -> OSStatus {
        uint32_t gw = 0, hw = 0;
        if (data && memory.regionEnd(data) < uint64_t(data) + size) return kAudio_ParamError;
        if (audioPropertyItemWidths(id, &gw, &hw)) {
            const uint32_t n = size / gw;
            std::vector<uint8_t> wide(std::max<uint32_t>(n, 1) * hw, 0);
            if (data) audioPropertyItemsCopy(static_cast<const uint8_t*>(ptr(data)), size, gw, wide.data(), n * hw, hw);
            return set(n * hw, wide.data());
        }
        if (audioFilePropertyIsReference(id) && size == 4 && data) {
            const void* ref = objc.objectFor(memory.read<uint32_t>(data));
            return set(sizeof ref, &ref);
        }
        return set(size, ptr(data));
    };
    // The setters of a file's and a file stream's properties, generated until
    // their data was found to be laid out by the property: see
    // TYPED_BY_ANOTHER_ARGUMENT in tools/generate_bridges.py.
    if (sym == "_AudioFileSetProperty") {
        ++calls_;
        AudioFileID f = static_cast<AudioFileID>(handle(a.u()));
        const uint32_t id = a.u(), size = a.u(), data = a.u();
        if (!f) { ret(kAudio_ParamError); return true; }
        ret(static_cast<uint32_t>(setAtGuestWidth(id, size, data, [&](UInt32 n, const void* from) {
            HostCall out(objc);  // off the turn; see AudioFileGetPropertyInfo
            return AudioFileSetProperty(f, id, n, from);
        })));
        return true;
    }
    if (sym == "_AudioFileStreamSetProperty") {
        ++calls_;
        GuestFileStream* gs = streamFor(a.u());
        const uint32_t id = a.u(), size = a.u(), data = a.u();
        if (!gs) { ret(kAudio_ParamError); return true; }
        ret(static_cast<uint32_t>(setAtGuestWidth(id, size, data, [&](UInt32 n, const void* from) {
            return AudioFileStreamSetProperty(gs->host, id, n, from);
        })));
        return true;
    }
    // A converter's properties. The format list is the file's list, items of
    // forty-four bytes to the guest, and the settings a CFArray, a handle of
    // four bytes; every other property of a converter is numbers laid out
    // alike on both sides -- descriptions, ranges of Float64, the prime info,
    // a channel map, a cookie's bytes.
    if (sym == "_AudioConverterGetPropertyInfo" || sym == "_AudioConverterGetProperty" ||
        sym == "_AudioConverterSetProperty") {
        ++calls_;
        auto conv = static_cast<AudioConverterRef>(handle(a.u()));
        const uint32_t id = a.u();
        if (!conv) { ret(kAudio_ParamError); return true; }
        if (sym == "_AudioConverterSetProperty") {
            const uint32_t size = a.u(), data = a.u();
            if (id == kAudioConverterPropertySettings && size == 4 && data &&
                memory.regionEnd(data) >= uint64_t(data) + 4) {
                const void* ref = objc.objectFor(memory.read<uint32_t>(data));
                ret(static_cast<uint32_t>(AudioConverterSetProperty(conv, id, sizeof ref, &ref)));
                return true;
            }
            ret(static_cast<uint32_t>(setAtGuestWidth(id, size, data, [&](UInt32 n, const void* from) {
                return AudioConverterSetProperty(conv, id, n, from);
            })));
            return true;
        }
        const uint32_t size = a.u(), data = a.u();
        if (sym == "_AudioConverterGetPropertyInfo") {
            const OSStatus st = AudioConverterGetPropertyInfo(conv, id, static_cast<UInt32*>(ptr(size)),
                                                              static_cast<Boolean*>(ptr(data)));
            if (st == noErr) sizeAtGuestWidth(id, size);
            if (st == noErr && id == kAudioConverterPropertySettings && size) memory.write<uint32_t>(size, 4);
            ret(static_cast<uint32_t>(st));
            return true;
        }
        OSStatus st = noErr;
        if (itemsAtGuestWidth(id, size, data, [&](UInt32* n, void* into) {
                return AudioConverterGetProperty(conv, id, n, into);
            }, &st)) {
            ret(static_cast<uint32_t>(st));
            return true;
        }
        if (id == kAudioConverterPropertySettings && size && data &&
            memory.regionEnd(data) >= uint64_t(data) + 4) {
            const void* ref = nullptr;
            st = audioReferenceAtGuestWidth(memory.read<uint32_t>(size), [&](uint32_t* n, void* into) {
                UInt32 host_size = *n;
                const OSStatus got = AudioConverterGetProperty(conv, id, &host_size, into);
                *n = host_size;
                return static_cast<int>(got);
            }, &ref);
            if (st == noErr) {
                memory.write<uint32_t>(data, ref ? objc.handleFor(const_cast<void*>(ref)) : 0);
                memory.write<uint32_t>(size, 4);
            }
            ret(static_cast<uint32_t>(st));
            return true;
        }
        st = AudioConverterGetProperty(conv, id, static_cast<UInt32*>(ptr(size)), ptr(data));
        ret(static_cast<uint32_t>(st));
        return true;
    }
    // A sequence track's properties. The loop's information is a
    // MusicTrackLoopInfo, a Float64 and an SInt32: twelve bytes to the guest,
    // whose double is aligned to four, and sixteen here. The rest are a
    // MusicTimeStamp, a Boolean, a UInt32 or an SInt16, alike on both sides.
    // (track, property, &data, &length) to get, (track, property, &data,
    // length) to set.
    if (sym == "_MusicTrackGetProperty" || sym == "_MusicTrackSetProperty") {
        ++calls_;
        auto track = static_cast<MusicTrack>(handle(a.u()));
        const uint32_t id = a.u(), data = a.u(), length = a.u();
        if (!track) { ret(kAudio_ParamError); return true; }
        const bool loop = id == kSequenceTrackProperty_LoopInfo;
        constexpr uint32_t kGuestLoopInfo = 12;
        static_assert(sizeof(MusicTrackLoopInfo) == 16, "this side's loop info is the wide one");
        if (sym == "_MusicTrackSetProperty") {
            if (loop && data && length >= kGuestLoopInfo && memory.regionEnd(data) >= uint64_t(data) + kGuestLoopInfo) {
                MusicTrackLoopInfo info{};
                memcpy(&info.loopDuration, memory.host(data), 8);
                memcpy(&info.numberOfLoops, memory.host(data) + 8, 4);
                ret(static_cast<uint32_t>(MusicTrackSetProperty(track, id, &info, sizeof info)));
                return true;
            }
            ret(static_cast<uint32_t>(MusicTrackSetProperty(track, id, ptr(data), length)));
            return true;
        }
        if (loop && data && length && memory.regionEnd(length) >= uint64_t(length) + 4) {
            const uint32_t asked = memory.read<uint32_t>(length);
            MusicTrackLoopInfo info{};
            UInt32 n = sizeof info;
            const OSStatus st = asked >= kGuestLoopInfo && memory.regionEnd(data) >= uint64_t(data) + kGuestLoopInfo
                                    ? MusicTrackGetProperty(track, id, &info, &n)
                                    : static_cast<OSStatus>(kAudio_ParamError);
            if (st == noErr) {
                memcpy(memory.host(data), &info.loopDuration, 8);
                memcpy(memory.host(data) + 8, &info.numberOfLoops, 4);
                memory.write<uint32_t>(length, kGuestLoopInfo);
            }
            ret(static_cast<uint32_t>(st));
            return true;
        }
        ret(static_cast<uint32_t>(MusicTrackGetProperty(track, id, ptr(data), static_cast<UInt32*>(ptr(length)))));
        return true;
    }
    // An event's information set in place, by the event's type. An audio
    // unit's preset is an AUPresetEvent, a scope, an element and a property
    // list, whose reference is four bytes to the guest and eight here; every
    // other event's information is numbers and bytes, alike on both sides.
    if (sym == "_MusicEventIteratorSetEventInfo") {
        ++calls_;
        auto it = static_cast<MusicEventIterator>(handle(a.u()));
        const uint32_t type = a.u(), data = a.u();
        if (!it) { ret(kAudio_ParamError); return true; }
        if (type == kMusicEventType_AUPreset && data && memory.regionEnd(data) >= uint64_t(data) + 12) {
            AUPresetEvent preset{};
            preset.scope = memory.read<uint32_t>(data);
            preset.element = memory.read<uint32_t>(data + 4);
            preset.preset = static_cast<CFPropertyListRef>(objc.objectFor(memory.read<uint32_t>(data + 8)));
            ret(static_cast<uint32_t>(MusicEventIteratorSetEventInfo(it, type, &preset)));
            return true;
        }
        ret(static_cast<uint32_t>(MusicEventIteratorSetEventInfo(it, type, ptr(data))));
        return true;
    }
    // The two askers that have no file: what the system's audio files are
    // (AudioFileGetGlobalInfo) and what a format is called
    // (AudioFormatGetProperty), each with the call that says how big the
    // answer is. They take a property, a specifier, and the size and the data
    // as a file's properties do, and went to the framework with the guest's
    // pointers as they came. Most of what they answer is plain data and still
    // does. The names and the lists are references, refused at the guest's
    // four bytes for the same reason a file's info dictionary was -- see
    // audioReferenceAtGuestWidth -- and three are asked with one.
    if (sym == "_AudioFileGetGlobalInfoSize" || sym == "_AudioFormatGetPropertyInfo" ||
        sym == "_AudioFileGetGlobalInfo" || sym == "_AudioFormatGetProperty") {
        ++calls_;
        const bool format = sym == "_AudioFormatGetPropertyInfo" || sym == "_AudioFormatGetProperty";
        const bool sizing = sym == "_AudioFileGetGlobalInfoSize" || sym == "_AudioFormatGetPropertyInfo";
        const uint32_t id = a.u(), spec_size = a.u(), spec = a.u(), size = a.u();
        const uint32_t data = sizing ? 0 : a.u();
        // The specifier, as this side's framework reads it: the guest's bytes,
        // or the object its handle stands for.
        const void* spec_ref = nullptr;
        UInt32 host_spec_size = spec_size;
        const void* host_spec = ptr(spec);
        if (!format && audioFileGlobalInfoSpecifierIsReference(id) && spec && spec_size == 4 &&
            memory.regionEnd(spec) >= uint64_t(spec) + 4) {
            spec_ref = objc.objectFor(memory.read<uint32_t>(spec));
            host_spec = &spec_ref;
            host_spec_size = sizeof spec_ref;
        }
        const bool reference =
            format ? audioFormatPropertyIsReference(id) : audioFileGlobalInfoIsReference(id);
        const bool size_ok = size && memory.regionEnd(size) >= uint64_t(size) + 4;
        if (sizing) {
            UInt32 n = 0;
            const OSStatus st =
                format ? AudioFormatGetPropertyInfo(id, host_spec_size, host_spec, &n)
                       : AudioFileGetGlobalInfoSize(id, host_spec_size,
                                                    const_cast<void*>(host_spec), &n);
            // A reference is a pointer of the guest's.
            if (st == noErr && reference) n = 4;
            if (size_ok) memory.write<uint32_t>(size, n);
            ret(static_cast<uint32_t>(st));
            return true;
        }
        if (reference && size_ok && data && memory.regionEnd(data) >= uint64_t(data) + 4) {
            const void* ref = nullptr;
            const OSStatus st = audioReferenceAtGuestWidth(
                memory.read<uint32_t>(size),
                [&](uint32_t* n, void* into) {
                    UInt32 host_size = *n;
                    const OSStatus got =
                        format ? AudioFormatGetProperty(id, host_spec_size, host_spec, &host_size,
                                                        into)
                               : AudioFileGetGlobalInfo(id, host_spec_size,
                                                        const_cast<void*>(host_spec), &host_size,
                                                        into);
                    *n = host_size;
                    return static_cast<int>(got);
                },
                &ref);
            if (st == noErr) {
                // Copied for the caller: the guest's to release.
                const uint32_t word = ref ? objc.handleFor(const_cast<void*>(ref)) : 0;
                memory.write<uint32_t>(data, word);
                memory.write<uint32_t>(size, 4);
                if (word) objc.guestOwnsCreated(word);
            }
            ret(static_cast<uint32_t>(st));
            return true;
        }
        const OSStatus st =
            format ? AudioFormatGetProperty(id, host_spec_size, host_spec,
                                            static_cast<UInt32*>(ptr(size)), ptr(data))
                   : AudioFileGetGlobalInfo(id, host_spec_size, const_cast<void*>(host_spec),
                                            static_cast<UInt32*>(ptr(size)), ptr(data));
        ret(static_cast<uint32_t>(st));
        return true;
    }
    if (sym == "_AudioFileReadPackets") {
        ++calls_;
        AudioFileID f = static_cast<AudioFileID>(handle(a.u()));
        bool cache = a.u() != 0;
        uint32_t bytes = a.u(), descs = a.u();
        // The starting packet is a SInt64 and so begins on an even register --
        // reading it as two plain words consumes the wrong ones and every read
        // after the first lands somewhere else in the file.
        SInt64 start = static_cast<SInt64>(a.u64());
        uint32_t packets = a.u(), buffer = a.u();
        if (!f) { ret(kAudio_ParamError); return true; }
        UInt32 nbytes = 0;
        UInt32 npackets = packets ? memory.read<uint32_t>(packets) : 0;
        // Where the packets are to go has to be somewhere the guest may write.
        // A guest that never checked its AudioQueueAllocateBuffer read the
        // mAudioData of a null buffer reference and passed that -- the null
        // page's poison word, 0xdead0000 -- and the host framework's memmove
        // into it took the whole process down. A device would have faulted in
        // the guest at the null read; here the read gave a word and the fault
        // came later, inside AudioToolbox, where nothing can catch it. Refused
        // as the bad parameter it is, with nothing read.
        if ((buffer && !memory.isWritable(buffer)) || (descs && !memory.isWritable(descs))) {
            static int said = 0;
            if (said++ < 4) {
                NSLog(@"ios32: AudioFileReadPackets into %#x (descriptions %#x), which the "
                      @"guest cannot write%s: refused",
                     buffer, descs,
                     (buffer & 0xFFFF0000u) == 0xDEAD0000u ? " -- a field of a null object" : "");
            }
            if (bytes) memory.write<uint32_t>(bytes, 0);
            if (packets) memory.write<uint32_t>(packets, 0);
            ret(kAudio_ParamError);
            return true;
        }
        OSStatus st;
        {
            // Off the turn; see AudioFileGetPropertyInfo. This one also waits on
            // the file's lock, and it may run the guest's own read/getSize procs
            // on the way -- callGuest takes the turn back for each of those -- so
            // holding it across the read is both that ABBA and a nested turn we
            // do not need. The pointers into the arena stay valid across the
            // release: the base never moves.
            HostCall out(objc);
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
            st = AudioFileReadPackets(
                f, cache, &nbytes,
                static_cast<AudioStreamPacketDescription*>(ptr(descs)), start,
                &npackets, ptr(buffer));
#pragma clang diagnostic pop
        }
        if (bytes) memory.write<uint32_t>(bytes, nbytes);
        if (packets) memory.write<uint32_t>(packets, npackets);
        // The end of the file is where a track decides whether to go round
        // again, and zero packets with no error is how the API says it. Given
        // its own budget so the moment is visible however long the music has
        // been playing.
        {
            static uint32_t told = 0;
            if (told < 160) {
                ++told;
                NSLog(@"ios32: AudioFileReadPackets from %lld: %u packets, "
                      @"%u bytes, status %d",
                      (long long)start, npackets, nbytes, (int)st);
            }
        }
        ret(static_cast<uint32_t>(st));
        return true;
    }
