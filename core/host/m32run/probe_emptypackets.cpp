// Part of core/host/m32run.cpp: main's probe --emptypackets.
        if (do_emptypackets) {
            hdr("a buffer of packets with nothing in them");
            // A compressed buffer is enqueued with a description a packet:
            // where it starts in the buffer and how many bytes it is. A guest
            // that did not look at what its file read answered enqueues what
            // it was left holding -- a full count of descriptions, every one
            // of them zero -- and AudioToolbox does not come back from the
            // start of a queue that was handed that. So the bridge drops a
            // description of no bytes, or of bytes the buffer does not hold
            // (ios32::keepPlayablePackets), and does not hand over a buffer
            // that then has no packet left.
            //
            // The audio bridge is the device's and is not built here, so this
            // is its rule and the host's own AudioToolbox: an MP3 queue, two
            // buffers of sixty-four descriptions each, passed through the
            // rule, enqueued unless nothing was kept, and the queue started.
            // The queue is silent. An alarm ends the probe if a start does
            // not return -- which is what the first three arms do when their
            // buffers are enqueued as they are.
            alarm(20);
            auto say = [](const char* what, const std::string& value) {
                printf("  %-28s  %s\n", what, value.c_str());
            };
            auto arm = [&](const char* name,
                           const std::function<std::pair<SInt64, UInt32>(UInt32)>& describe) {
                AudioStreamBasicDescription f{};
                f.mSampleRate = 44100;
                f.mFormatID = kAudioFormatMPEGLayer3;
                f.mChannelsPerFrame = 2;
                f.mFramesPerPacket = 1152;
                AudioQueueRef q = nullptr;
                if (AudioQueueNewOutput(&f, [](void*, AudioQueueRef, AudioQueueBufferRef) {},
                                        nullptr, nullptr, nullptr, 0, &q) != noErr || !q) {
                    say(name, "no queue was made");
                    return;
                }
                AudioQueueSetParameter(q, kAudioQueueParam_Volume, 0.0f);
                std::string kept_of, answers;
                for (int i = 0; i < 2; ++i) {
                    AudioQueueBufferRef b = nullptr;
                    if (AudioQueueAllocateBufferWithPacketDescriptions(q, 16384, 64, &b) != noErr) {
                        say(name, "no buffer was made");
                        AudioQueueDispose(q, true);
                        return;
                    }
                    memset(b->mAudioData, 0, 16384);
                    b->mAudioDataByteSize = 16384;
                    for (UInt32 k = 0; k < 64; ++k) {
                        const auto d = describe(k);
                        b->mPacketDescriptions[k].mStartOffset = d.first;
                        b->mPacketDescriptions[k].mVariableFramesInPacket = 0;
                        b->mPacketDescriptions[k].mDataByteSize = d.second;
                    }
                    const uint32_t kept =
                        ios32::keepPlayablePackets(b->mPacketDescriptions, 64, 16384);
                    b->mPacketDescriptionCount = kept;
                    kept_of += (i ? ", " : "") + std::to_string(kept);
                    if (!kept) {
                        answers += std::string(i ? ", " : "") + "not enqueued";
                        continue;
                    }
                    // The order they were in: each one kept starts after the
                    // one before it.
                    bool ordered = true;
                    for (uint32_t k = 1; k < kept; ++k)
                        if (b->mPacketDescriptions[k].mStartOffset <=
                            b->mPacketDescriptions[k - 1].mStartOffset)
                            ordered = false;
                    const OSStatus st = AudioQueueEnqueueBuffer(q, b, 0, nullptr);
                    answers += (i ? ", " : "") + std::string("enqueued ") + std::to_string(st) +
                               (ordered ? "" : " out of order");
                }
                const OSStatus started = AudioQueueStart(q, nullptr);
                AudioQueueStop(q, true);
                AudioQueueDispose(q, true);
                say(name, "kept " + kept_of + " of 64; " + answers + "; the start returned " +
                              std::to_string(started));
            };
            arm("a: every packet empty",
                [](UInt32) { return std::pair<SInt64, UInt32>(0, 0); });
            arm("b: every one past the end", [](UInt32 k) {
                return std::pair<SInt64, UInt32>(16384 - 100 + SInt64(k) * 200, 200);
            });
            arm("c: half of them empty", [](UInt32 k) {
                return std::pair<SInt64, UInt32>(SInt64(k) * 100, k % 2 ? 100u : 0u);
            });
            arm("d: one before the buffer", [](UInt32 k) {
                return std::pair<SInt64, UInt32>(SInt64(k) * 200 - 200, 200);
            });
            arm("e: every packet 200 bytes", [](UInt32 k) {
                return std::pair<SInt64, UInt32>(SInt64(k) * 200, 200);
            });
            alarm(0);
            return 0;
        }
