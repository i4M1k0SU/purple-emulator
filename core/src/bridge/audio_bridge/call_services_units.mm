// Part of core/src/bridge/audio_bridge.mm: AudioBridge::call()'s chain: system sounds, the audio session, audio components and units.
    // ---------------------------------------------------------- AudioSession
    // Reimplemented on AVAudioSession: the old C API's symbols survive but its
    // behaviour does not, and the mapping is exact for what guests use it for.
    // System sounds: a short file registered once and then played by id. The
    // registration takes a CFURL the guest built for a file in its own bundle,
    // so both ends are already things this process can hold, and the id
    // AudioToolbox hands back is a plain integer the guest can keep.
    if (sym == "_AudioServicesCreateSystemSoundID") {
        ++calls_;
        CFURLRef url = static_cast<CFURLRef>(objc.objectFor(a.u()));
        uint32_t out = a.u();
        SystemSoundID sound = 0;
        // An Ogg file is no sound on iOS 9 (audioBytesAreOgg), and is refused
        // before a framework that takes it -- macOS's makes an id of it -- is
        // asked.
        OSStatus st = !url ? kAudioServicesBadPropertySizeError
                    : urlNamesOgg(url) ? kAudioFileUnsupportedFileTypeError
                                       : AudioServicesCreateSystemSoundID(url, &sound);
        if (out) memory.write<uint32_t>(out, static_cast<uint32_t>(sound));
        // A sound the framework would not make is -1500 to the guest, as it
        // is on the device, whatever today's says of why.
        ret(static_cast<uint32_t>(url ? systemSoundStatus(st) : st));
        return true;
    }
    if (sym == "_AudioServicesPlaySystemSound" ||
        sym == "_AudioServicesPlayAlertSound") {
        ++calls_;
        SystemSoundID sound = a.u();
        // The two ids that mean "vibrate" rather than "play this sound":
        // kSystemSoundID_Vibrate, and the 1352 the same constant had before it
        // was published. Everything else is a real sound and goes through
        // untouched.
        if (playAsTaptic(sound)) return true;
        // Not played at all for a crawl: a system sound has no volume of its
        // own to turn down. See audio_mute.h.
        if (guestAudioMuted()) return true;
        if (sym == "_AudioServicesPlaySystemSound") AudioServicesPlaySystemSound(sound);
        else AudioServicesPlayAlertSound(sound);
        return true;
    }
    // A completion for a system sound, which is a guest function: the record
    // is what AudioToolbox is handed as the client data, one per sound as the
    // real one keeps them, and taking it away leaves the record with nothing
    // to call -- AudioToolbox may still be holding it.
    if (sym == "_AudioServicesAddSystemSoundCompletion") {
        ++calls_;
        const SystemSoundID sound = a.u();
        auto loop = static_cast<CFRunLoopRef>(objc.objectFor(a.u()));
        auto mode = static_cast<CFStringRef>(objc.objectFor(a.u()));
        const uint32_t fn = a.u(), data = a.u();
        SoundCompletion& c = sound_completions_[sound];
        c = {&objc, fn, data};
        ret(static_cast<uint32_t>(AudioServicesAddSystemSoundCompletion(
            sound, loop, mode,
            [](SystemSoundID s, void* info) {
                auto* rec = static_cast<SoundCompletion*>(info);
                if (!rec->fn) return;
                std::string why;
                rec->bridge->callGuestPointer(rec->fn, {static_cast<uint32_t>(s), rec->data}, {},
                                       nullptr, &why);
            },
            &c)));
        return true;
    }
    if (sym == "_AudioServicesRemoveSystemSoundCompletion") {
        ++calls_;
        const SystemSoundID sound = a.u();
        AudioServicesRemoveSystemSoundCompletion(sound);
        auto it = sound_completions_.find(sound);
        if (it != sound_completions_.end()) it->second.fn = 0;
        return true;
    }
    // The block forms: played, and the guest's block entered when the sound
    // has finished. Copied, because it runs after this call has returned.
    if (sym == "_AudioServicesPlaySystemSoundWithCompletion" ||
        sym == "_AudioServicesPlayAlertSoundWithCompletion") {
        ++calls_;
        const SystemSoundID sound = a.u();
        // Held until the completion has run, which it does once; the
        // reference goes back at the pump, from whatever thread ran it.
        bool held = false;
        uint32_t block = a.u();
        if (block) block = objc.retainGuestBlock(block, false, &held);
        const uint32_t invoke = block && memory.regionEnd(block) >= static_cast<uint64_t>(block) + 16
                                    ? memory.read<uint32_t>(block + 12)
                                    : 0;
        ObjCBridge* bridge = &objc;
        const uint64_t session = objc.serial();
        auto done = ^{
            if (invoke) {
                std::string why;
                bridge->callGuestPointer(invoke, {block}, {}, nullptr, &why);
            }
            if (held) ObjCBridge::releaseGuestBlockLaterIn(bridge, session, block);
        };
        // Finished at once for a crawl, which plays nothing; see audio_mute.h.
        if (playAsTaptic(sound) || guestAudioMuted()) done();
        else if (sym == "_AudioServicesPlaySystemSoundWithCompletion")
            AudioServicesPlaySystemSoundWithCompletion(sound, done);
        else
            AudioServicesPlayAlertSoundWithCompletion(sound, done);
        return true;
    }
    // A private one, (sound, nil, pattern), that plays the sound with a
    // vibration pattern; the pattern is the phone's to have, and the sound is
    // played as the public call plays it.
    if (sym == "_AudioServicesPlaySystemSoundWithVibration") {
        ++calls_;
        const SystemSoundID sound = a.u();
        if (!playAsTaptic(sound) && !guestAudioMuted()) AudioServicesPlaySystemSound(sound);
        return true;
    }
    if (sym == "_AudioServicesDisposeSystemSoundID") {
        ++calls_;
        ret(static_cast<uint32_t>(AudioServicesDisposeSystemSoundID(a.u())));
        return true;
    }
    if (sym == "_AudioSessionInitialize") {
        // (runLoop, runLoopMode, interruptionListener, clientData).
        //
        // The listener is the guest's only notice that the phone took the
        // route away from it -- a call, an alarm, or the screen going off --
        // and it is how an app of this era stops and restarts its own music.
        // Discarding it was half of why a lock left a song running: nothing
        // told the guest to stop, so nothing had stopped when it came back.
        ++calls_;
        a.u();  // run loop: the guest's, and it is not the one we are on
        a.u();  // run loop mode
        session_listener_ = a.u();
        session_client_data_ = a.u();
        observeInterruptions(objc);
        // A second call is noErr as the first is: the device does not answer
        // 'init' (kAudioSessionAlreadyInitialized) for it, nor for one made
        // after +[AVAudioSession sharedInstance] made the session
        // (fw.audiosession.implicit.*.end.AudioSessionInitialize).
        session_initialised_ = true;
        ret(noErr);
        return true;
    }
    // (active) and (active, flags): iOS 4 added the flags, whose one bit
    // asks for others to be told the session was let go, which is what
    // AVAudioSession's option says. Answered here rather than generated, as a
    // pass-through to the C call would be, so that both reach the engine.
    if (sym == "_AudioSessionSetActive" || sym == "_AudioSessionSetActiveWithFlags") {
        ++calls_;
        BOOL active = a.u() != 0;
        constexpr uint32_t kNotifyOthersOnDeactivation = 1u << 3;
        const uint32_t flags = sym == "_AudioSessionSetActiveWithFlags" ? a.u() : 0;
        NSError* e = nil;
        [[AVAudioSession sharedInstance]
              setActive:active
            withOptions:(flags & kNotifyOthersOnDeactivation)
                            ? AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation
                            : 0
                  error:&e];
        // Active or let go, the rate the guest is told follows it; see
        // guestSessionRate.
        if (!e) guestSessionWentActive(active);
        // The session is the guest's again -- at an interruption's end above
        // all, where this is the first line of every listener of the era --
        // so the OpenAL engine backend is started again with it, before the
        // guest makes its context current (al_engine.h, the system's side).
        if (active && !e) alengine::SessionActivated();
        ret(e ? static_cast<uint32_t>([e code]) : noErr);
        return true;
    }
    if (sym == "_AudioSessionSetProperty") {
        ++calls_;
        uint32_t id = a.u();
        uint32_t size = a.u();
        uint32_t data = a.u();
        // Before the session is made the device answers '!ini' and changes
        // nothing (fw.audiosession.implicit.froma, the category written at
        // (a)); this answered noErr and set the host's category.
        if (!session_initialised_) {
            ret(kSession_NotInitialized);
            return true;
        }
        if (id == kProp_AudioCategory && size >= 4 && data) {
            uint32_t cat = memory.read<uint32_t>(data);
            NSString* mapped = AVAudioSessionCategoryAmbient;
            switch (cat) {
                case kCat_AmbientSound: mapped = AVAudioSessionCategoryAmbient; break;
                case kCat_SoloAmbientSound: mapped = AVAudioSessionCategorySoloAmbient; break;
                case kCat_MediaPlayback: mapped = AVAudioSessionCategoryPlayback; break;
                // A category that records is played as Playback until the
                // guest makes something that records. Nothing else here hands
                // it what the microphone hears -- an output unit's input bus
                // is left off -- and the category alone makes the simulator
                // move its output to a device with an input when the unit
                // starts. That move can stall: AURemoteIO waited nine seconds
                // for it and aborted the launcher ("RPC timeout. Apparently
                // deadlocked"), under guests that only ever played.
                case kCat_RecordAudio:
                    mapped = records_ ? AVAudioSessionCategoryRecord
                                      : AVAudioSessionCategoryPlayback;
                    break;
                case kCat_PlayAndRecord:
                    mapped = records_ ? AVAudioSessionCategoryPlayAndRecord
                                      : AVAudioSessionCategoryPlayback;
                    break;
                default: break;
            }
            NSError* e = nil;
            guest_category_ = cat;
            guest_category_as_ = sessionCategoryCode(mapped);
            if (records_ && mapped == AVAudioSessionCategoryPlayAndRecord) {
                // As the input queue sets it: to the speaker, not the
                // receiver a recording category otherwise plays from.
                [[AVAudioSession sharedInstance]
                    setCategory:mapped
                    withOptions:AVAudioSessionCategoryOptionDefaultToSpeaker
                          error:&e];
            } else {
                [[AVAudioSession sharedInstance] setCategory:mapped error:&e];
            }
            ret(e ? static_cast<uint32_t>([e code]) : noErr);
            return true;
        }
        if (id == kProp_OverrideCategoryMixWithOthers && size >= 4 && data) {
            NSError* e = nil;
            AVAudioSessionCategoryOptions opts =
                memory.read<uint32_t>(data) ? AVAudioSessionCategoryOptionMixWithOthers : 0;
            [[AVAudioSession sharedInstance]
                setCategory:[[AVAudioSession sharedInstance] category]
                withOptions:opts
                      error:&e];
            ret(e ? static_cast<uint32_t>([e code]) : noErr);
            return true;
        }
        // The preferred rate and I/O buffer are remembered to be read back,
        // as the device reads them back, and go no further: the host
        // session's preferences are the launcher's, which sizes its own
        // buffers (see the pump). The current rate the guest is told follows
        // the preferred one as the device's does (guestSessionRate).
        if (id == 'hwsr' && size >= 8 && data && memory.regionEnd(data) >= uint64_t(data) + 8) {
            preferGuestRate(memory.read<double>(data));
            ret(noErr);
            return true;
        }
        if (id == 'iobd' && size >= 4 && data && memory.regionEnd(data) >= uint64_t(data) + 4) {
            preferGuestIoDuration(memory.read<float>(data));
            ret(noErr);
            return true;
        }
        // Anything else is a hint (route override, ducking) that
        // AVAudioSession picks its own answer for.
        ret(noErr);
        return true;
    }
    // The size of a property to the guest, as iOS 9's session answers it:
    // '!ini' before the session is made -- by AudioSessionInitialize, or by
    // the guest's +[AVAudioSession sharedInstance] -- 'pty?' for an
    // identifier its AudioSession.h does not define, and otherwise the
    // guest's widths -- a route or its description is a four-byte reference,
    // where today's framework said eight, the width of its own.
    if (sym == "_AudioSessionGetPropertySize") {
        ++calls_;
        const uint32_t id = a.u(), size_at = a.u();
        if (const uint32_t refused = sessionRefusal(id)) {
            ret(refused);
            return true;
        }
        if (size_at) memory.write<uint32_t>(size_at, audioSessionPropertyGuestSize(id));
        ret(noErr);
        return true;
    }
    if (sym == "_AudioSessionAddPropertyListener" ||
        sym == "_AudioSessionRemovePropertyListener" ||
        sym == "_AudioSessionRemovePropertyListenerWithUserData") {
        // Accepted and forgotten. Unlike the interruption listener above,
        // what these would be told about -- a headset coming out, the route
        // changing under the app -- costs nothing when it is missed: a game
        // goes on playing to whatever speaker it now has. An interruption is
        // the one a guest must answer, so that one is delivered.
        ++calls_;
        ret(noErr);
        return true;
    }
    if (sym == "_AudioSessionGetProperty") {
        ++calls_;
        uint32_t id = a.u(), size_at = a.u(), data = a.u();
        uint32_t room = size_at ? memory.read<uint32_t>(size_at) : 0;
        // Before the session is made the device answers '!ini' and writes
        // nothing, and 'pty?' for an identifier that is no property of the
        // SDK's, again writing nothing (tools/devprobe, the lines
        // fw.audiohw.AudioSession.beforeInitialize,
        // fw.audiohw.AudioSessionGetProperty.zzzz and
        // fw.audiosession.implicit.*).
        if (const uint32_t refused = sessionRefusal(id)) {
            ret(refused);
            return true;
        }
        AVAudioSession* session = [AVAudioSession sharedInstance];
        // Only the properties a game asks before it decides how to play. Each
        // is answered from the live session rather than from a remembered
        // value, because what the guest set is a request and what came back
        // from the hardware is the answer.
        // The identifiers are the SDK's own four characters. They were
        // spelled from memory -- 'srat', 'chan', 'ipav', 'ppao' -- and none of
        // them is one, so every property a game asked fell through to the
        // default below. A guest that asks CurrentHardwareSampleRate ('chsr')
        // into a Float64 on its stack was written four bytes of zero, and divided
        // the uninitialised high word it was left with into the size of its
        // mixer's output buffer: four gigabytes, refused, and the audio
        // system it was building came back null.
        uint32_t answer = 0;
        auto float32 = [&](double v) {
            const float f = static_cast<float>(v);
            memcpy(&answer, &f, 4);
        };
        auto float64 = [&](double v) {
            if (room >= 8 && data) memory.writeBytes(data, &v, 8);
            if (size_at) memory.write<uint32_t>(size_at, 8);
            ret(noErr);
        };
        switch (id) {
            case 'chsr':  // CurrentHardwareSampleRate: a Float64, the guest session's (guestSessionRate)
                float64(guestSessionRate());
                return true;
            case 'hwsr':  // PreferredHardwareSampleRate: a Float64, 0 until set
                float64(guest_preferred_rate_);
                return true;
            case 'chbd':  // CurrentHardwareIOBufferDuration: a Float32
                float32(guestIoDuration());
                break;
            case 'iobd':  // PreferredHardwareIOBufferDuration: a Float32, 0 until set
                float32(guest_preferred_io_);
                break;
            case 'acat':  // AudioCategory: the C API's code, 'solo' by default
                answer = guestSessionCategory();
                break;
            case 'mode':  // Mode: 'dflt' by default
                answer = sessionModeCode([session mode]);
                break;
            case 'cmix':  // OverrideCategoryMixWithOthers, as the guest set it
                answer = ([session categoryOptions] & AVAudioSessionCategoryOptionMixWithOthers) ? 1 : 0;
                break;
            case 'died':
                // ServerDied is a property to listen for and not to read: the
                // device writes four bytes of zero and answers '!siz'.
                if (room >= 4 && data) memory.write<uint32_t>(data, 0);
                ret(kSession_BadPropertySize);
                return true;
            case 'choc':  // CurrentHardwareOutputNumberChannels
                answer = static_cast<uint32_t>([session outputNumberOfChannels]);
                break;
            case 'chic':  // CurrentHardwareInputNumberChannels
                answer = static_cast<uint32_t>([session inputNumberOfChannels]);
                break;
            case 'chov':  // CurrentHardwareOutputVolume: a Float32
                float32([session outputVolume]);
                break;
            case 'cilt':  // CurrentHardwareInputLatency: a Float32
                float32([session inputLatency]);
                break;
            case 'colt':  // CurrentHardwareOutputLatency: a Float32
                float32([session outputLatency]);
                break;
            case 'aiav':  // AudioInputAvailable
                answer = [session isInputAvailable] ? 1 : 0;
                break;
            case 'othr':  // OtherAudioIsPlaying
                answer = [session isOtherAudioPlaying] ? 1 : 0;
                break;
            case 'rout': {  // AudioRoute: a CFStringRef the caller releases
                // In the words of the release that defined it -- "Speaker",
                // "Headphone", "ReceiverAndMicrophone" -- read off today's
                // route. A game searches the string for "Head" or "Speaker" to
                // decide how loud to play, and an answer of nothing is a null
                // it hands straight to CFStringFind.
                NSString* name = @"Speaker";
                NSArray<AVAudioSessionPortDescription*>* outs = session.currentRoute.outputs;
                NSString* port = outs.count ? outs.firstObject.portType : nil;
                const bool mic = session.currentRoute.inputs.count > 0;
                if ([port isEqualToString:AVAudioSessionPortHeadphones])
                    name = mic ? @"HeadsetInOut" : @"Headphone";
                else if ([port isEqualToString:AVAudioSessionPortBuiltInReceiver])
                    name = @"ReceiverAndMicrophone";
                else if ([port isEqualToString:AVAudioSessionPortLineOut])
                    name = @"LineOut";
                else if (mic)
                    name = @"SpeakerAndMicrophone";
                // Owned, as the property's own string was: the guest releases it.
                answer = objc.handleFor((void*)[name copy]);
                break;
            }
            case 'crar': {  // AudioRouteDescription: a CFDictionaryRef the caller releases
                // The inputs and the outputs, each an array of one dictionary
                // a port, its type under RouteDetailedDescription_PortType in
                // the words AVAudioSession's ports still have ("Speaker",
                // "MicrophoneBuiltIn"). It answered a zero, which a guest
                // hands to CFDictionaryGetValue.
                auto ports = [](NSArray<AVAudioSessionPortDescription*>* list) {
                    NSMutableArray* out = [NSMutableArray array];
                    for (AVAudioSessionPortDescription* p in list)
                        [out addObject:@{@"RouteDetailedDescription_PortType" : p.portType ?: @""}];
                    return out;
                };
                NSDictionary* route = @{
                    @"RouteDetailedDescription_Inputs" : ports(session.currentRoute.inputs),
                    @"RouteDetailedDescription_Outputs" : ports(session.currentRoute.outputs),
                };
                answer = objc.handleFor((void*)[route copy]);
                break;
            }
            default: {
                // The SDK's other properties come back as zero rather than as
                // an error: a game that reads one this does not answer goes
                // on, and one told the read failed often does not. The whole
                // of the room it gave, up to a Float64 pair, so that no half
                // of a wider value is left as whatever its stack held. (One
                // the SDK never defined was refused above, as the device
                // refuses it.)
                const uint32_t zeroed = std::min<uint32_t>(room, 16);
                if (data && zeroed && memory.regionEnd(data) >= uint64_t(data) + zeroed) {
                    const uint8_t none[16] = {0};
                    memory.writeBytes(data, none, zeroed);
                }
                if (size_at) memory.write<uint32_t>(size_at, zeroed ? zeroed : 4);
                ret(noErr);
                return true;
            }
        }
        if (room >= 4 && data) memory.write<uint32_t>(data, answer);
        if (size_at) memory.write<uint32_t>(size_at, 4);
        ret(noErr);
        return true;
    }

    // ------------------------------------------------- AudioComponent / Unit
    if (sym == "_AudioComponentFindNext") {
        ++calls_;
        AudioComponent prev = static_cast<AudioComponent>(handle(a.u()));
        uint32_t desc = a.u();
        if (!desc) { ret(0); return true; }
        // Five UInt32s, identical at both widths, so it is read in place.
        AudioComponentDescription d;
        memcpy(&d, memory.host(desc), sizeof(d));
        ret(token(AudioComponentFindNext(prev, &d)));
        return true;
    }
    if (sym == "_AudioComponentInstanceNew") {
        ++calls_;
        AudioComponent comp = static_cast<AudioComponent>(handle(a.u()));
        uint32_t out = a.u();
        if (!comp) { ret(kAudioUnitErr_InvalidParameter); return true; }
        AudioComponentInstance inst = nullptr;
        OSStatus st = AudioComponentInstanceNew(comp, &inst);
        // The guest's slot is four bytes; the host pointer is eight. It gets a
        // token, not a truncation.
        if (out) memory.write<uint32_t>(out, st == noErr ? token(inst) : 0);
        // Once per session, and the first of the four answers that decide
        // whether a guest is ever heard -- the unit, its format, its callback
        // and the start. A guest that gives up between them takes its whole
        // output with it and says nothing. Reading them in order is how a
        // silence is told from a refusal.
        NSLog(@"ios32: AudioComponentInstanceNew -> %d, unit %p", (int)st, inst);
        // An output unit starts at the guest session's rate, and an iPhone
        // OS 2 guest's with the format that system's had; see
        // started_units_.
        if (st == noErr) giveStartingFormat(inst, "its making");
        ret(static_cast<uint32_t>(st));
        return true;
    }
    if (sym == "_AudioComponentInstanceDispose") {
        ++calls_;
        AudioComponentInstance inst = static_cast<AudioComponentInstance>(handle(a.u()));
        // Off the list of units teardown will stop, because after this call the
        // pointer is somebody else's memory. Disposing a unit that was never
        // stopped is a perfectly ordinary thing for a guest to do -- disposal
        // stops it -- so the list only stays true if it is told. A guest that
        // swaps its output unit between one screen and the next leaves a freed
        // pointer behind otherwise, and the session that ends after it dies in
        // AudioOutputUnitStop rather than in anything the app did.
        auto at = std::find(running_units_.begin(), running_units_.end(), (void*)inst);
        if (at != running_units_.end()) running_units_.erase(at);
        // And off the list of units given the format they start with, for
        // the same reason: the address is the next unit's.
        dropStartingFormat(inst);
        // The channel outlives the unit deliberately -- a real-time callback
        // can still have one call in flight -- but it must not go on asking a
        // dead unit's callback for audio, and it must not hand what it already
        // holds to whatever comes next. CoreAudio reissues addresses, so the
        // unit the guest builds for its next screen can arrive at exactly this
        // one, find this channel by it, and open with a queue full of the
        // previous screen. Emptying is moving the read cursor, as in stop().
        for (RenderChannel* c : channels_) {
            if (c->unit != (void*)inst) continue;
            c->fn = 0;
            std::lock_guard<AudioLock> lock(c->q.mu);
            c->q.head = c->q.tail;
        }
        ret(inst ? static_cast<uint32_t>(AudioComponentInstanceDispose(inst)) : noErr);
        return true;
    }
    if (sym == "_AudioUnitInitialize" || sym == "_AudioUnitUninitialize") {
        ++calls_;
        AudioUnit unit = static_cast<AudioUnit>(handle(a.u()));
        if (!unit) { ret(kAudioUnitErr_InvalidParameter); return true; }
        // An output unit that started at the guest session's rate has the
        // rate the session has now, before it is initialised; see
        // followSessionRate.
        if (sym == "_AudioUnitInitialize") followSessionRate(unit, "its initialising");
        // Out of the bridge and with the turn lent, for the reason
        // AudioOutputUnitStart below is: these talk to the audio server.
        OSStatus ist;
        {
            LentGuestTurn out(objc);
            ist = sym == "_AudioUnitInitialize" ? AudioUnitInitialize(unit)
                                                : AudioUnitUninitialize(unit);
        }
        NSLog(@"ios32: %s(unit %p) -> %d", sym.c_str() + 1, (void*)unit, (int)ist);
        ret(static_cast<uint32_t>(ist));
        return true;
    }
    if (sym == "_AudioOutputUnitStart" || sym == "_AudioOutputUnitStop") {
        ++calls_;
        AudioUnit unit = static_cast<AudioUnit>(handle(a.u()));
        if (!unit) { ret(kAudioUnitErr_InvalidParameter); return true; }
        // Everything from here to the answer waits on the audio server, and the
        // server can wait on this process's main thread -- which, while a guest
        // thread holds the turn, waits on that thread to enter the bridge. A
        // guest that starts its output unit from a thread of its own leaves the
        // main thread waiting behind it, and AURemoteIO::Start gives up with
        // ReportXPCTimeout and aborts the process. Lent, as AudioQueueStart's
        // is, and taken back before the bookkeeping below.
        OSStatus st;
        {
            LentGuestTurn out(objc);
            if (sym == "_AudioOutputUnitStart") {
                // The old AudioSession API let a game start playing without
                // ever saying so; AVAudioSession does not. A guest that only
                // ever calls AudioSessionInitialize ends up with a session
                // that is never activated, and its render callback is pulled
                // and thrown away. Starting the output unit is an unambiguous
                // statement of intent, so the session is put in order here.
                AVAudioSession* ses = [AVAudioSession sharedInstance];
                NSError* ce = nil;
                if ([[ses category] isEqualToString:AVAudioSessionCategoryAmbient] ||
                    [[ses category] isEqualToString:AVAudioSessionCategorySoloAmbient]) {
                    [ses setCategory:AVAudioSessionCategoryPlayback error:&ce];
                }
                NSError* ae = nil;
                [ses setActive:YES error:&ae];
                if (ce || ae)
                    NSLog(@"ios32: audio session: category %@ active %@",
                          ce ? [ce localizedDescription] : @"ok",
                          ae ? [ae localizedDescription] : @"ok");
            }
            st = (sym == "_AudioOutputUnitStart") ? AudioOutputUnitStart(unit)
                                                  : AudioOutputUnitStop(unit);
        }
        // Remembered so a session that ends without stopping its own units can
        // still be silenced. A running output unit outlives the guest that
        // started it and goes on pulling its render callback, which is the one
        // part of a stopped app that a person can still hear.
        auto at = std::find(running_units_.begin(), running_units_.end(), (void*)unit);
        if (sym == "_AudioOutputUnitStart") {
            if (st == noErr && at == running_units_.end())
                running_units_.push_back((void*)unit);
        } else if (at != running_units_.end()) {
            running_units_.erase(at);
        }
        // Whether the graph is actually running, and what the session thinks it
        // is doing. Silence with a healthy render callback is almost always one
        // of these rather than the samples.
        AVAudioSession* ses = [AVAudioSession sharedInstance];
        NSLog(@"ios32: %s -> %d | session category %@ active-volume %.2f "
               "sample rate %.0f, output channels %ld",
              sym.c_str() + 1, (int)st, [ses category], [ses outputVolume],
              [ses sampleRate], (long)[ses outputNumberOfChannels]);
        ret(static_cast<uint32_t>(st));
        return true;
    }
    // The one call of AUGraph's nine that the generator does not answer.
    //
    // It refuses it over its last argument -- a pointer to a struct, which it
    // cannot copy without being told how many -- and that argument is two
    // words: the guest's render function and the refcon it wants handed back.
    // Everything else about AUGraph is generated, so an app builds its graph,
    // opens it, connects its nodes, initialises it and starts it, and then has
    // no way to say what should fill the buffers. A graph with no callback
    // plays silence.
    //
    // Nothing new is needed to answer it. Setting a node's input callback is
    // setting kAudioUnitProperty_SetRenderCallback on that node's unit, which
    // is the arm below, so the node is resolved to its unit and the same path
    // taken: the guest's function is remembered against the channel and
    // CoreAudio is given queuedRender, which only copies out of the queue the
    // frame loop fills. See pumpRender for why the guest's own callback may
    // not run on CoreAudio's thread.
    if (sym == "_AUGraphSetNodeInputCallback") {
        ++calls_;
        AUGraph graph = static_cast<AUGraph>(handle(a.u()));
        const AUNode node = static_cast<AUNode>(a.u());
        const uint32_t input = a.u();
        const uint32_t cbs_at = a.u();
        if (!graph) { ret(kAudioUnitErr_InvalidParameter); return true; }
        AudioUnit unit = nullptr;
        OSStatus st = AUGraphNodeInfo(graph, node, nullptr, &unit);
        if (st != noErr || !unit) {
            NSLog(@"ios32: AUGraphSetNodeInputCallback: node %d of graph %p has"
                  @" no unit (%d)", (int)node, (void*)graph, (int)st);
            ret(static_cast<uint32_t>(st != noErr ? st
                                                  : kAudioUnitErr_InvalidElement));
            return true;
        }
        ++silenced_;
        // What the unit is, and how it spatialises, said once per unit. The
        // 3D mixer of the era answers on this OS as the spatial mixer, and
        // a spatial mixer's defaults are not the embedded one's: a guest that
        // never set an algorithm gets whatever the OS prefers today, which is
        // the difference between the sound it made on the phone and one run
        // through a head-related transfer function.
        {
            static std::set<void*> seen;
            if (seen.insert((void*)unit).second) {
                AudioComponentDescription desc = {};
                if (AudioComponent comp = AudioComponentInstanceGetComponent(unit)) {
                    AudioComponentGetDescription(comp, &desc);
                }
                UInt32 algo = 0, algo_size = sizeof algo;
                const OSStatus ast = AudioUnitGetProperty(
                    unit, kAudioUnitProperty_SpatializationAlgorithm,
                    kAudioUnitScope_Input, input, &algo, &algo_size);
                NSLog(@"ios32: unit %p is type '%c%c%c%c' subtype '%c%c%c%c'; "
                      @"spatialization algorithm on input %u: %u (%d)",
                      (void*)unit, (char)(desc.componentType >> 24),
                      (char)(desc.componentType >> 16),
                      (char)(desc.componentType >> 8), (char)desc.componentType,
                      (char)(desc.componentSubType >> 24),
                      (char)(desc.componentSubType >> 16),
                      (char)(desc.componentSubType >> 8), (char)desc.componentSubType,
                      input, (unsigned)algo, (int)ast);
            }
        }
        // A graph's output node fed by a callback is an output unit this side
        // did not see made; see started_units_.
        if (input == 0) giveStartingFormat(unit, "its node's input callback");
        RenderChannel* chan = channelFor(unit, input);
        // Eight bytes there and sixteen here; see the arm below and the note
        // at the top of this file.
        if (const uint32_t* cbs = static_cast<const uint32_t*>(ptr(cbs_at))) {
            chan->fn = cbs[0];
            chan->ref = cbs[1];
        }
        AURenderCallbackStruct cb = {queuedRender, chan};
        st = AudioUnitSetProperty(unit, kAudioUnitProperty_SetRenderCallback,
                                  kAudioUnitScope_Input, input, &cb, sizeof cb);
        NSLog(@"ios32: render callback #%u installed on graph %p node %d "
              @"(input %u, unit %p) -> %d", silenced_, (void*)graph, (int)node,
              input, (void*)unit, (int)st);
        ret(static_cast<uint32_t>(st));
        return true;
    }
    if (sym == "_AudioUnitSetProperty") {
        ++calls_;
        AudioUnit unit = static_cast<AudioUnit>(handle(a.u()));
        AudioUnitPropertyID id = a.u();
        AudioUnitScope scope = a.u();
        AudioUnitElement elem = a.u();
        uint32_t data = a.u();
        uint32_t size = a.u();
        if (!unit) { ret(kAudioUnitErr_InvalidParameter); return true; }

        if (id == kAudioUnitProperty_SetRenderCallback) {
            // AURenderCallbackStruct is {guest fn ptr, guest refcon}: eight
            // bytes there, sixteen here. The guest's function is remembered and
            // run from the frame loop; CoreAudio gets one of ours that only
            // copies out of the queue. See queuedRender.
            ++silenced_;
            // As for a graph's output node above: an output unit fed by a
            // callback, whoever made it. Whatever scope the guest names --
            // the channel is the element's either way.
            if (elem == 0) giveStartingFormat(unit, "its render callback");
            RenderChannel* chan = channelFor(unit, elem);
            if (uint32_t* cbs = static_cast<uint32_t*>(ptr(data))) {
                chan->fn = cbs[0];
                chan->ref = cbs[1];
            }
            AURenderCallbackStruct cb = {queuedRender, chan};
            OSStatus cst = AudioUnitSetProperty(unit, id, scope, elem, &cb, sizeof(cb));
            NSLog(@"ios32: render callback #%u installed on unit %p (scope %u, "
                  @"elem %u) -> %d", silenced_, (void*)unit, scope, elem, (int)cst);
            ret(static_cast<uint32_t>(cst));
            return true;
        }
        // And the input bus is not turned on. Its callback is never installed
        // (below), so nothing would ever read what it records, and turning it
        // on is a request for the microphone: on this simulator AURemoteIO's
        // -Initialize then waited on the audio server for it, timed out, and
        // aborted the launcher. Accepted, and left off.
        if (id == kAudioOutputUnitProperty_EnableIO && scope == kAudioUnitScope_Input &&
            elem == 1 && data && size >= 4 &&
            memory.regionEnd(data) >= static_cast<uint64_t>(data) + 4 &&
            memory.read<uint32_t>(data) != 0) {
            NSLog(@"ios32: AudioUnitSetProperty(unit %p) would enable the input bus; "
                  @"left off, since nothing here hands the guest what it records",
                  (void*)unit);
            ret(noErr);
            return true;
        }
        if (id == kAudioOutputUnitProperty_SetInputCallback ||
            id == kAudioUnitProperty_HostCallbacks ||
            id == kAudioUnitProperty_MIDIOutputCallback) {
            // A struct of guest function pointers, which forwarded as it stands
            // is a host thread jumping to a guest address: a guest that enables
            // the microphone and sets its input callback ends the launcher at
            // the first AURemoteIO cycle. Accepted and not installed: the guest
            // is never told input is waiting -- which is what a unit with
            // nothing to record says -- and its own AudioUnitRender on the
            // input bus is never asked for.
            uint32_t fn = 0;
            if (data && size >= 4 && memory.regionEnd(data) >= static_cast<uint64_t>(data) + 4)
                fn = memory.read<uint32_t>(data);
            NSLog(@"ios32: AudioUnitSetProperty(unit %p, prop %u) names guest code at %#x; "
                  @"accepted but not given to CoreAudio, whose threads cannot run it",
                  (void*)unit, (unsigned)id, fn);
            ret(noErr);
            return true;
        }
        if (id == kAudioUnitProperty_StreamFormat) {
            // AudioStreamBasicDescription is laid out identically at both
            // widths, so it forwards untouched -- but the frame size is needed
            // here to know how much to ask the guest for.
            if (const uint8_t* p = static_cast<const uint8_t*>(ptr(data))) {
                double rate;
                uint32_t bpf, ch;
                // mSampleRate 0, mFormatID 8, mFormatFlags 12,
                // mBytesPerPacket 16, mFramesPerPacket 20, mBytesPerFrame 24,
                // mChannelsPerFrame 28, mBitsPerChannel 32.
                memcpy(&rate, p + 0, 8);
                memcpy(&bpf, p + 24, 4);
                memcpy(&ch, p + 28, 4);
                if (rate > 0) sample_rate_ = rate;
                if (bpf) bytes_per_frame_ = bpf;
                if (ch) channels_per_frame_ = ch;
                // The format usually arrives before the callback, but a guest
                // is free to change it afterwards.
                uint32_t fid, flags, bpp, fpp, bits;
                memcpy(&fid, p + 8, 4);
                memcpy(&flags, p + 12, 4);
                if (scope == kAudioUnitScope_Input) {
                    RenderChannel* chan = channelFor(unit, elem);
                    if (rate > 0) chan->sample_rate = rate;
                    if (bpf) chan->bytes_per_frame = bpf;
                    if (ch) chan->channels = ch;
                    chan->planar = (flags & kAudioFormatFlagIsNonInterleaved) != 0;
                    chan->compressed = fid != kAudioFormatLinearPCM;
                    // The guest's own, from here on: the unit is not asked
                    // again, and an output unit given the format it starts
                    // with -- the session's rate, an iPhone OS 2 system's
                    // 8.24 -- is answered as itself and not given the rate
                    // again. See syncChannelFormat and started_units_.
                    chan->guest_set_format = true;
                    if (elem == 0) dropStartingFormat(unit);
                }
                memcpy(&bpp, p + 16, 4);
                memcpy(&fpp, p + 20, 4);
                memcpy(&bits, p + 32, 4);
                NSLog(@"ios32: guest stream format: %.0f Hz, id %#x flags %#x, "
                      @"%u B/packet %u frames/packet %u B/frame %u ch %u bits "
                      @"(scope %u elem %u)",
                      rate, fid, flags, bpp, fpp, bpf, ch, bits, scope, elem);
            }
        }
        // An object, or a preset naming one, is a handle in the guest's word
        // and a pointer in the unit's: the other direction of the same
        // properties AudioUnitGetProperty translates above.
        if ((id == kAudioUnitProperty_ClassInfo || id == kAudioUnitProperty_ElementName ||
             id == kAudioUnitProperty_PresentPreset) &&
            data && size >= 4 && memory.regionEnd(data) >= static_cast<uint64_t>(data) + size) {
            OSStatus st;
            if (id == kAudioUnitProperty_PresentPreset) {
                if (size < 8) { ret(kAudioUnitErr_InvalidPropertyValue); return true; }
                AUPreset preset{static_cast<SInt32>(memory.read<uint32_t>(data)),
                                (CFStringRef)objc.objectFor(memory.read<uint32_t>(data + 4))};
                st = AudioUnitSetProperty(unit, id, scope, elem, &preset, sizeof preset);
            } else {
                CFTypeRef value = objc.objectFor(memory.read<uint32_t>(data));
                st = AudioUnitSetProperty(unit, id, scope, elem, &value, sizeof value);
            }
            ret(static_cast<uint32_t>(st));
            return true;
        }
        // A connection names the unit it takes its input from, which is a
        // handle in the guest's twelve bytes ({unit, output, input}) and a
        // pointer in the host's sixteen. Passed through as it was, the host
        // read the handle as half a pointer and refused it (-10851), and the
        // mixer behind an output unit was never connected. A source of 0 is a
        // disconnect, as it is on a device.
        if (id == kAudioUnitProperty_MakeConnection && data && size >= 12 &&
            memory.regionEnd(data) >= static_cast<uint64_t>(data) + 12) {
            const uint32_t source = memory.read<uint32_t>(data);
            AudioUnitConnection c{source ? static_cast<AudioUnit>(handle(source)) : nullptr,
                                  memory.read<uint32_t>(data + 4), memory.read<uint32_t>(data + 8)};
            const OSStatus cst = AudioUnitSetProperty(unit, id, scope, elem, &c, sizeof c);
            NSLog(@"ios32: AudioUnit %p input %u takes output %u of %p -> %d", (void*)unit,
                  (unsigned)c.destInputNumber, (unsigned)c.sourceOutputNumber,
                  (void*)c.sourceAudioUnit, (int)cst);
            // An output unit given the format it starts with and then fed by
            // another unit takes what that unit puts out. A connection is not
            // checked: the source's Float32 would be read as the iPhone OS 2
            // format's 8.24 -- on that system both ends came with the one
            // canonical format, and here only the output unit was given it --
            // and its samples at the session's rate where the source makes
            // them at its own.
            if (cst == noErr && c.sourceAudioUnit && c.destInputNumber == 0 &&
                hasStartingFormat(unit)) {
                AudioStreamBasicDescription f = {};
                UInt32 fsize = sizeof f;
                OSStatus fst = AudioUnitGetProperty(
                    c.sourceAudioUnit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output,
                    c.sourceOutputNumber, &f, &fsize);
                if (fst == noErr) {
                    fst = AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat,
                                               kAudioUnitScope_Input, 0, &f, sizeof f);
                }
                NSLog(@"ios32: output unit %p takes the format of the unit now feeding it, "
                      @"%.0f Hz, flags %#x, in place of the one it started with -> %d",
                      (void*)unit, f.mSampleRate, (unsigned)f.mFormatFlags, (int)fst);
                dropStartingFormat(unit);
            }
            ret(static_cast<uint32_t>(cst));
            return true;
        }
        // Everything else guests set here -- stream formats, EnableIO, slice
        // size -- is UInt32s and a leading Float64, laid out the same at both
        // widths.
        OSStatus pst = AudioUnitSetProperty(unit, id, scope, elem, ptr(data), size);
        // The hardware's side of an output unit: bus 0's output and bus 1's
        // input. What it is no guest decides, and today's unit says so,
        // -10865, on a device of iOS 16 as in the simulator. The systems of
        // the time took the format and went on: an app of iOS 4 sets it on
        // every unit it makes, throws where the status is not noErr, and
        // played. So it is taken, and the side keeps the format it has.
        if (id == kAudioUnitProperty_StreamFormat && pst == kAudioUnitErr_PropertyNotWritable &&
            isHardwareSide(scope, elem) && outputUnitMeetsHardware(unit)) {
            NSLog(@"ios32: the hardware's side of output unit %p (scope %u, elem %u) is taken to "
                  @"have the guest's format, and keeps its own", (void*)unit, (unsigned)scope,
                  (unsigned)elem);
            pst = noErr;
        }
        // A converter's input the guest feeds packets, which today's converter
        // refuses: it is given the samples the packets hold, and pumpChannel
        // decodes them. See PacketDecoder.
        if (id == kAudioUnitProperty_StreamFormat && scope == kAudioUnitScope_Input) {
            RenderChannel* chan = channelFor(unit, elem);
            chan->packets.reset();
            if (pst == kAudioUnitErr_FormatNotSupported && data &&
                size >= sizeof(AudioStreamBasicDescription) &&
                memory.regionEnd(data) >= static_cast<uint64_t>(data) + size && unitIsConverter(unit)) {
                std::unique_ptr<PacketDecoder> decoder = PacketDecoder::make(ptr(data));
                if (decoder && decoder->giveTo(unit, elem) == noErr) {
                    NSLog(@"ios32: input %u of converter %p is fed packets of %u bytes and %u "
                          @"frames; they are decoded here and the unit is given the samples",
                          (unsigned)elem, (void*)unit, decoder->packetBytes(), decoder->packetFrames());
                    chan->bytes_per_frame = 2 * decoder->channels();
                    chan->channels = decoder->channels();
                    chan->sample_rate = decoder->sampleRate();
                    chan->planar = false;
                    chan->packets = std::move(decoder);
                    std::lock_guard<AudioLock> lock(chan->q.mu);
                    chan->q.head = chan->q.tail;
                    pst = noErr;
                }
            }
        }
        // Said with the id, for the properties that decide what a mixer
        // sounds like. Kamcord's is the embedded 3D mixer, which this OS
        // answers with the spatial mixer, and whether the guest set a
        // spatialization algorithm (3000), distance params (3010) or a
        // rendering flag (3003) is the difference between the sound it made
        // on the phone and a sound run through a head-related transfer
        // function it never asked for.
        // A stream format is said too, on a count of its own: the line above
        // it says what was asked, and this one what the unit made of it.
        static uint64_t said = 0, said_formats = 0;
        if (pst != noErr ||
            (id == kAudioUnitProperty_StreamFormat ? ++said_formats <= 24 : ++said <= 24)) {
            uint32_t word = 0;
            if (const uint8_t* p = static_cast<const uint8_t*>(ptr(data))) {
                memcpy(&word, p, std::min<uint32_t>(4, size));
            }
            NSLog(@"ios32: AudioUnitSetProperty(unit %p, prop %u, scope %u, "
                  @"elem %u, %u bytes, first word %#x) -> %d",
                  (void*)unit, (unsigned)id, (unsigned)scope, (unsigned)elem,
                  size, word, (int)pst);
        }
        ret(static_cast<uint32_t>(pst));
        return true;
    }
