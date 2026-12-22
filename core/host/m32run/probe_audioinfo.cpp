// Part of core/host/m32run.cpp: main's probe --audioinfo.
        if (do_audioinfo) {
            hdr("an audio file's info dictionary, asked for in four bytes");
            // A player reads a song's title and artist with
            // AudioFileGetProperty(file, kAudioFilePropertyInfoDictionary,
            // &size, &dictionary), size the sizeof of a CFDictionaryRef --
            // four, in the guest -- and asserts on the answer. CoreAudio
            // holds the size to its own pointer's, which is eight here.
            //
            // The audio bridge is the device's and is not built here, so this
            // is its rule (ios32::audioReferenceAtGuestWidth) in front of the
            // host's own AudioToolbox: a short AIFF made in the temporary
            // directory, opened, and asked for the property as the framework
            // is asked by a caller of each width. Then what the bridge does
            // with the reference: a handle, and one release owed the guest.
            auto num = [&](const char* what, bool v) {
                printf("  %-58s %d\n", what, v ? 1 : 0);
            };
            char path[1024];
            snprintf(path, sizeof path, "%s/ios32-audioinfo-%d.aiff",
                     getenv("TMPDIR") ? getenv("TMPDIR") : "/tmp", (int)getpid());
            CFURLRef url = CFURLCreateFromFileSystemRepresentation(
                nullptr, (const UInt8*)path, (CFIndex)strlen(path), false);
            AudioStreamBasicDescription f{};
            f.mSampleRate = 8000;
            f.mFormatID = kAudioFormatLinearPCM;
            f.mFormatFlags = kAudioFormatFlagIsBigEndian | kAudioFormatFlagIsSignedInteger |
                             kAudioFormatFlagIsPacked;
            f.mBytesPerPacket = 2;
            f.mFramesPerPacket = 1;
            f.mBytesPerFrame = 2;
            f.mChannelsPerFrame = 1;
            f.mBitsPerChannel = 16;
            AudioFileID made = nullptr;
            OSStatus st = AudioFileCreateWithURL(url, kAudioFileAIFFType, &f,
                                                 kAudioFileFlags_EraseFile, &made);
            if (st == noErr) {
                int16_t samples[800] = {};
                UInt32 bytes = sizeof samples;
                st = AudioFileWriteBytes(made, false, 0, &bytes, samples);
                AudioFileClose(made);
            }
            AudioFileID file = nullptr;
            if (st == noErr) st = AudioFileOpenURL(url, kAudioFileReadPermission, 0, &file);
            if (st != noErr || !file) {
                printf("  the file could not be made: %d\n", (int)st);
                unlink(path);
                CFRelease(url);
                return 1;
            }
            num("the info dictionary is a reference (1)",
                ios32::audioFilePropertyIsReference(kAudioFilePropertyInfoDictionary));
            num("...and the artwork (1)",
                ios32::audioFilePropertyIsReference(kAudioFilePropertyAlbumArtwork));
            num("...and the data format is not (0)",
                ios32::audioFilePropertyIsReference(kAudioFilePropertyDataFormat));

            // What the guest's own size is answered here, handed on as it
            // comes: the refusal a guest saw.
            {
                uint64_t room = 0;
                UInt32 four = 4;
                const OSStatus raw =
                    AudioFileGetProperty(file, kAudioFilePropertyInfoDictionary, &four, &room);
                num("this framework refuses four bytes itself (1)", raw != noErr);
            }
            auto ask = [&](uint32_t asked, const void** ref) {
                return ios32::audioReferenceAtGuestWidth(
                    asked,
                    [&](uint32_t* n, void* into) {
                        UInt32 host_size = *n;
                        const OSStatus got = AudioFileGetProperty(
                            file, kAudioFilePropertyInfoDictionary, &host_size, into);
                        *n = host_size;
                        return static_cast<int>(got);
                    },
                    ref);
            };
            const void* ref = nullptr;
            const int four = ask(4, &ref);
            num("asked in four bytes: noErr (1)", four == noErr);
            num("...and a dictionary (1)",
                ref && CFGetTypeID((CFTypeRef)ref) == CFDictionaryGetTypeID());
            const void* none = nullptr;
            num("asked in eight, as no 32-bit caller asks: '!siz' (1)",
                ask(8, &none) == kAudioFileBadPropertySizeError && !none);
            num("asked in none: '!siz' (1)",
                ask(0, &none) == kAudioFileBadPropertySizeError && !none);
            if (ref) {
                // The bridge's half: the guest's word for it, and the release
                // the Copy rule owes the guest.
                const uint32_t word = bridge.handleFor(const_cast<void*>(ref));
                num("the reference has a handle, four bytes (1)", ObjCBridge::isHandle(word));
                num("before it is written down the guest is owed no release (0)",
                    bridge.guestMayRelease(ref));
                bridge.guestOwnsCreated(word);
                num("written down, it is owed one (1)", bridge.guestMayRelease(ref));
                num("...and only one (0)", bridge.guestMayRelease(ref));
                CFRelease((CFTypeRef)ref);
            }
            AudioFileClose(file);
            unlink(path);
            CFRelease(url);

            // The two askers that have no file, by the same rule: a file
            // type's extensions and a format's name.
            num("the list of a type's extensions is a reference (1)",
                ios32::audioFileGlobalInfoIsReference(kAudioFileGlobalInfo_ExtensionsForType));
            num("...and the types for an extension are not (0)",
                ios32::audioFileGlobalInfoIsReference(kAudioFileGlobalInfo_TypesForExtension));
            num("...but are asked with one (1)",
                ios32::audioFileGlobalInfoSpecifierIsReference(
                    kAudioFileGlobalInfo_TypesForExtension));
            num("a format's name is a reference (1)",
                ios32::audioFormatPropertyIsReference(kAudioFormatProperty_FormatName));
            num("...and its description is not (0)",
                ios32::audioFormatPropertyIsReference(kAudioFormatProperty_FormatInfo));
            {
                UInt32 type = kAudioFileAIFFType;
                const void* list = nullptr;
                const int got = ios32::audioReferenceAtGuestWidth(
                    4,
                    [&](uint32_t* n, void* into) {
                        UInt32 host_size = *n;
                        const OSStatus s = AudioFileGetGlobalInfo(
                            kAudioFileGlobalInfo_ExtensionsForType, sizeof type, &type,
                            &host_size, into);
                        *n = host_size;
                        return static_cast<int>(s);
                    },
                    &list);
                num("AIFF's extensions, asked in four bytes: an array (1)",
                    got == noErr && list &&
                        CFGetTypeID((CFTypeRef)list) == CFArrayGetTypeID() &&
                        CFArrayGetCount((CFArrayRef)list) > 0);
                if (list) CFRelease((CFTypeRef)list);
                const void* name = nullptr;
                const int named = ios32::audioReferenceAtGuestWidth(
                    4,
                    [&](uint32_t* n, void* into) {
                        UInt32 host_size = *n;
                        const OSStatus s = AudioFormatGetProperty(
                            kAudioFormatProperty_FormatName, sizeof f, &f, &host_size, into);
                        *n = host_size;
                        return static_cast<int>(s);
                    },
                    &name);
                num("a PCM format's name, asked in four bytes: a string (1)",
                    named == noErr && name &&
                        CFGetTypeID((CFTypeRef)name) == CFStringGetTypeID());
                if (name) CFRelease((CFTypeRef)name);
            }
            return 0;
        }
