// Part of core/host/m32run.cpp: main's probe --unitformat.
        if (do_unitformat) {
            hdr("the format an output unit's input has, the guest having set none");
            // A guest may give an output unit a render callback and never set
            // a stream format on it. What it writes is then the format the
            // unit came with, which it read off the unit or was written
            // knowing, and CoreAudio asks this side for exactly that: on
            // today's unit Float32, a buffer per channel. The channel that
            // asks the guest has to ask in the same format, or the host's two
            // buffers are a list of one to the guest and its right channel is
            // written through zero.
            //
            // The half of the bridge that runs a guest's callbacks is built
            // for the phone; the two questions it puts to a unit are not, and
            // are put here to the Mac's default output unit: what format its
            // input has (unitInputFormat, which is where a channel's comes
            // from), and whether it takes the one an iPhone OS 2 system's
            // output unit came with (giveUnitEraFormat) -- 8.24 fixed point,
            // flags 0xC2C -- and then answers with it. A callback is set and
            // the unit initialised before it is asked again, since that is
            // when a format would move; nothing is started, so nothing is
            // played and the callback never runs.
            //
            // And the rate: a guest's output unit starts at the rate its
            // session runs at, which 'chsr' says (giveUnitSessionRate), and
            // is given the rate the session has again before it is
            // initialised, as AudioUnitInitialize's arm does
            // (AudioBridge::followSessionRate). The session is an
            // AudioBridge's, made active at a preferred 22050 between the
            // two -- this host has no session of its own to ask -- and
            // every rate is said as the unit says it. The session starts at
            // 44100, which may be the rate this Mac's unit comes with too;
            // 22050 is no Mac's.
            //
            // IOS32_ERA_AU_FORMAT=0 gives no guest the old format,
            // IOS32_UNIT_FORMAT_SYNC=0 has no channel ask its unit at all,
            // and IOS32_UNIT_SESSION_RATE=0 gives no unit the session's
            // rate: the unit keeps its own.
            auto say = [](const char* what, const std::string& v) {
                printf("  %-44s %s\n", what, v.c_str());
            };
            auto yes = [](bool b) { return std::string(b ? "yes" : "no"); };
            auto hz = [](double v) {
                char buf[32];
                snprintf(buf, sizeof buf, "%.0f", v);
                return std::string(buf);
            };
            auto rate = [&](void* unit) {
                ios32::UnitFormat f;
                return ios32::unitInputFormat(unit, 0, &f) ? hz(f.sample_rate) : std::string("-");
            };
            auto told = [](void* unit) {
                ios32::UnitFormat f;
                if (!ios32::unitInputFormat(unit, 0, &f)) return std::string("-");
                char buf[120];
                snprintf(buf, sizeof buf, "flags %#x, %u B/frame, %u ch, %u bits, %s%s",
                         f.flags, f.bytes_per_frame, f.channels, f.bits,
                         f.planar() ? "a buffer per channel" : "one buffer",
                         f.compressed() ? ", compressed" : "");
                return std::string(buf);
            };
            AudioComponentDescription d = {kAudioUnitType_Output, kAudioUnitSubType_DefaultOutput,
                                           kAudioUnitManufacturer_Apple, 0, 0};
            AudioComponent comp = AudioComponentFindNext(nullptr, &d);
            AudioUnit unit = nullptr;
            if (!comp || AudioComponentInstanceNew(comp, &unit) != noErr || !unit) {
                say("an output unit", "none on this host");
                return 0;
            }
            say("an output unit", "made");
            say("its input, nothing set", told(unit));
            say("its input's rate, nothing set", rate(unit));
            say("a channel with no format set asks it", yes(ios32::unitFormatSyncOn()));

            ios32::AudioBridge session;
            const bool session_rate = ios32::unitSessionRateOn();
            say("the guest's session runs at", hz(session.guestSessionRate()));
            say("a guest's unit is given its session's rate", yes(session_rate));
            if (session_rate) {
                int st = 0;
                const bool given = ios32::giveUnitSessionRate(unit, session.guestSessionRate(), &st);
                say("...and the unit takes that rate", given ? "yes" : "no (" + std::to_string(st) + ")");
            }
            say("its input's rate, for the guest", rate(unit));
            say("its input, for the guest", told(unit));

            ios32::setGuestCanonicalUnitEra(false);
            say("a guest of SDK 3 or later is given 8.24", yes(ios32::eraUnitFormatOn()));
            ios32::setGuestCanonicalUnitEra(true);
            const bool era = ios32::eraUnitFormatOn();
            say("an iPhone OS 2 guest is given 8.24", yes(era));
            if (era) {
                int st = 0;
                const bool given = ios32::giveUnitEraFormat(unit, &st);
                say("...and the unit takes it", given ? "yes" : "no (" + std::to_string(st) + ")");
            }
            say("its input, for that guest", told(unit));
            say("its input's rate, for that guest", rate(unit));
            // -setPreferredSampleRate:22050 error: and -setActive:YES error:,
            // the category SoloAmbient's, which plays and does not record.
            session.preferGuestRate(22050);
            session.guestSessionWentActive(true);
            say("the session made active at 22050 runs at", hz(session.guestSessionRate()));
            if (session_rate) {
                int st = 0;
                ios32::giveUnitSessionRate(unit, session.guestSessionRate(), &st);
            }
            say("its input's rate, as it is initialised", rate(unit));
            AURenderCallbackStruct cb = {
                [](void*, AudioUnitRenderActionFlags*, const AudioTimeStamp*, UInt32, UInt32,
                   AudioBufferList*) -> OSStatus { return noErr; },
                nullptr};
            AudioUnitSetProperty(unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input,
                                 0, &cb, sizeof cb);
            const OSStatus ist = AudioUnitInitialize(unit);
            say("...and with a callback, initialised",
                ist == noErr ? told(unit) : "not initialised (" + std::to_string(ist) + ")");
            say("its input's rate, initialised", ist == noErr ? rate(unit) : "-");
            // Not an output unit: a mixer keeps what it has.
            {
                AudioComponentDescription md = {kAudioUnitType_Mixer,
                                                kAudioUnitSubType_MultiChannelMixer,
                                                kAudioUnitManufacturer_Apple, 0, 0};
                AudioComponent mc = AudioComponentFindNext(nullptr, &md);
                AudioUnit mixer = nullptr;
                if (mc && AudioComponentInstanceNew(mc, &mixer) == noErr && mixer) {
                    int st = 0;
                    say("a mixer is given it", yes(ios32::giveUnitEraFormat(mixer, &st)));
                    say("...or the session's rate", yes(ios32::giveUnitSessionRate(mixer, 22050, &st)));
                    AudioComponentInstanceDispose(mixer);
                }
            }
            // Nor the generic output unit, which meets no hardware.
            {
                AudioComponentDescription gd = {kAudioUnitType_Output,
                                                kAudioUnitSubType_GenericOutput,
                                                kAudioUnitManufacturer_Apple, 0, 0};
                AudioComponent gc = AudioComponentFindNext(nullptr, &gd);
                AudioUnit generic = nullptr;
                if (gc && AudioComponentInstanceNew(gc, &generic) == noErr && generic) {
                    int st = 0;
                    say("a generic output unit is given the rate",
                        yes(ios32::giveUnitSessionRate(generic, 22050, &st)));
                    AudioComponentInstanceDispose(generic);
                }
            }
            ios32::setGuestCanonicalUnitEra(false);
            if (ist == noErr) AudioUnitUninitialize(unit);
            AudioComponentInstanceDispose(unit);
            return 0;
        }
