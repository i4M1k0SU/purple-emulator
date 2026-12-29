// Part of core/src/bridge/objc_bridge.mm: ObjCBridge::msgSendBody, 4 of 9: the last of the special cases.
        // -getBytes:maxLength:usedLength:encoding:options:range:remainingRange:
        // with a range that runs past the end of the receiver.
        //
        // The same story as -compare:options:range:. A string of 2010 was a
        // CFString and its bytes came out through CFStringGetBytes, which
        // tests the range only in a debug build of CF: an 8-bit string asked
        // for an encoding its bytes already are was copied from its storage
        // for the length asked, and what lies past the last character there
        // is the NUL that ends it. A short string is a tagged pointer now, and
        // that class tests the range and raises. One on the heap still goes
        // the old way, measured on this CF: forty bytes for a string of two
        // characters, the NUL and then whatever the heap had next.
        //
        // A guest that reads every short string it is given with one range --
        // the length of the longest thing it ever reads that way -- into a
        // buffer it has zeroed, and takes what is there up to the first NUL,
        // had its text then. Now it raises wherever it reads one, and a guest
        // that reads one at the top of its start-up never gets past it.
        //
        // Answered as the era did, deterministically: the characters the
        // receiver has in the range through the host, then each character past
        // the end as a NUL in the encoding asked for, for as long as maxLength
        // allows; what was written and what is left of the range, where the
        // guest asked for them; YES. The storage past that first NUL was
        // whatever the heap held, which nothing could have depended on, and
        // which a string on the heap is no longer read for either.
        //
        // Only where the range starts inside the string or at its end and
        // neither word of it is negative as the era's CFIndex -- any other bad
        // range goes on as before -- and only for a host string, as for
        // -compare. Not one of the arms that exist only on a device, so that
        // m32run --stringbytes can ask it. IOS32_STRING_BYTES_PAST_END=0 sends
        // every one on.
        if (embedded_ && !super && !stret &&
            strcmp(sel_name,
                   "getBytes:maxLength:usedLength:encoding:options:range:remainingRange:") == 0 &&
            answersBytesPastTheEnd()) {
            const void* const string_class =
                (reinterpret_cast<uintptr_t>(receiver) >> 63)
                    ? (const void*)object_getClass((id)receiver)
                    : receiverNativeClass();
            const bool host_string = receiver &&
                                     classDescendsFrom(string_class, [NSString class]) &&
                                     !isSynthesisedClass(string_class);
            NSString* const me = (NSString*)receiver;
            forgetReceiverClass();
            const uint64_t length = host_string ? me.length : 0;
            // r2 the buffer and r3 its size; then, on the stack, where to put
            // the bytes used, the encoding, the options, the range's two words
            // and where to put the range left over.
            const uint32_t buffer = cpu.r[2];
            const uint64_t max = cpu.r[3];
            const uint32_t used_at = memory_.read<uint32_t>(cpu.sp());
            const NSStringEncoding encoding = memory_.read<uint32_t>(cpu.sp() + 4);
            const NSStringEncodingConversionOptions options = memory_.read<uint32_t>(cpu.sp() + 8);
            const uint64_t loc = memory_.read<uint32_t>(cpu.sp() + 12);
            const uint64_t len = memory_.read<uint32_t>(cpu.sp() + 16);
            const uint32_t left_at = memory_.read<uint32_t>(cpu.sp() + 20);
            auto guestWords = [&](uint32_t at, uint32_t words) {
                return !at || (memory_.isWritable(at) &&
                               static_cast<uint64_t>(at) + 4 * words <= memory_.regionEnd(at));
            };
            if (host_string && loc <= length && loc + len > length &&
                loc + len <= 0x7FFFFFFFull && max <= 0x7FFFFFFFull &&
                (!buffer || memory_.isWritable(buffer)) && guestWords(used_at, 1) &&
                guestWords(left_at, 2)) {
                // How much of the guest's buffer is there to write, whatever
                // size it was said to have.
                const uint64_t room =
                    buffer ? std::min<uint64_t>(max, memory_.regionEnd(buffer) - buffer) : max;
                // One NUL in this encoding, without the mark a whole external
                // representation starts with.
                uint8_t nul_bytes[8] = {0};
                NSUInteger nul_size = 0;
                const unichar nul = 0;
                // The part the receiver has, into a buffer of this side's: no
                // more than the characters can come to, however large the
                // guest's is said to be.
                const uint64_t in_range = length - loc;
                const uint64_t most = std::min<uint64_t>(room, in_range * 4 + 8);
                std::vector<uint8_t> bytes(buffer ? most : 0);
                NSUInteger used = 0;
                NSRange left = NSMakeRange(loc, 0);
                BOOL converted = NO;
                bool asked = false;
                @try {
                    [[NSString stringWithCharacters:&nul length:1]
                              getBytes:nul_bytes
                             maxLength:sizeof nul_bytes
                            usedLength:&nul_size
                              encoding:encoding
                               options:options & ~NSStringEncodingConversionExternalRepresentation
                                 range:NSMakeRange(0, 1)
                        remainingRange:nullptr];
                    converted = [me getBytes:buffer ? bytes.data() : nullptr
                                   maxLength:most
                                  usedLength:&used
                                    encoding:encoding
                                     options:options
                                       range:NSMakeRange(loc, in_range)
                              remainingRange:&left];
                    asked = true;
                } @catch (NSException*) {
                }
                if (asked && nul_size >= 1 && nul_size <= sizeof nul_bytes && used <= most) {
                    // Past the end only once everything before it is out: a
                    // conversion that stopped short stopped for the size or
                    // for a character the encoding has not got, and the era's
                    // stopped there too.
                    uint64_t past = 0;
                    if (left.length == 0) {
                        past = std::min<uint64_t>(loc + len - length, (room - used) / nul_size);
                    }
                    if (buffer) {
                        if (used) memory_.writeBytes(buffer, bytes.data(), used);
                        for (uint64_t i = 0; i < past; ++i) {
                            memory_.writeBytes(buffer + static_cast<uint32_t>(used + i * nul_size),
                                            nul_bytes, nul_size);
                        }
                    }
                    const uint64_t next = left.length ? left.location : length + past;
                    if (used_at) {
                        memory_.write<uint32_t>(used_at,
                                             static_cast<uint32_t>(used + past * nul_size));
                    }
                    if (left_at) {
                        memory_.write<uint32_t>(left_at, static_cast<uint32_t>(next));
                        memory_.write<uint32_t>(left_at + 4, static_cast<uint32_t>(loc + len - next));
                    }
                    static std::atomic<int> said{0};
                    if (said.fetch_add(1) < 4) {
                        NSLog(@"ios32: -%s given {%llu, %llu} on a string of length %llu; "
                              @"answered as CF did, %llu bytes of it and %llu NUL characters "
                              @"for the part past the end",
                              sel_name, (unsigned long long)loc, (unsigned long long)len,
                              (unsigned long long)length, (unsigned long long)used,
                              (unsigned long long)past);
                    }
                    ++messages_;
                    returnToGuest(interpreter, (converted || past) ? 1u : 0u);
                    result.handled = true;
                    return result;
                }
            }
        }

        // -getBytes:range: with a range that runs past the end of the data.
        //
        // The same story again, for bytes. A guest of 2008 reads a file of
        // its own into a data, takes a length from the file's first two
        // bytes, and asks for that many bytes from offset three: one more
        // than the file has, every time, for every such file it ships. It has
        // no handler anywhere and does this at the top of its start-up, so
        // the Foundation it ran on answered. Today's raises NSRangeException
        // for any range that ends past the end -- every class of data this
        // host has, measured: the inline one, the concrete ones, a mapped
        // file, one of CF's -- and the guest's start-up ends there.
        //
        // What the era put in the bytes past the end was whatever lay after
        // the data's storage, which nothing could have depended on. Answered
        // deterministically: the bytes the data has from the location on,
        // through the host, then zeroes up to the length asked. Never more
        // than the length asked, and never past the end of the mapping the
        // guest's buffer is in.
        //
        // Only where the range starts inside the data or at its end and its
        // end is not negative as the era's NSInteger; a range that starts
        // past the end goes on and raises as before, as does everything sent
        // to a class of the guest's own under NSData, which answers for
        // itself. -getBytes:length: and -getBytes: need nothing: they copy
        // what there is and stop. Built for the harness too, so that
        // m32run --databytes can ask. IOS32_DATA_BYTES_PAST_END=0 sends every
        // one on.
        if (embedded_ && !super && !stret && strcmp(sel_name, "getBytes:range:") == 0 &&
            answersDataBytesPastTheEnd()) {
            const void* const data_class =
                (reinterpret_cast<uintptr_t>(receiver) >> 63)
                    ? (const void*)object_getClass((id)receiver)
                    : receiverNativeClass();
            const bool host_data = receiver && classDescendsFrom(data_class, [NSData class]) &&
                                   !isSynthesisedClass(data_class);
            NSData* const me = (NSData*)receiver;
            forgetReceiverClass();
            const uint64_t length = host_data ? me.length : 0;
            // r2 the buffer; the range's location in r3 and its length the
            // first word on the stack.
            const uint32_t buffer = cpu.r[2];
            const uint64_t loc = cpu.r[3];
            const uint64_t len = memory_.read<uint32_t>(cpu.sp());
            if (host_data && loc <= length && loc + len > length &&
                loc + len <= 0x7FFFFFFFull && buffer && memory_.isWritable(buffer)) {
                // How much of the guest's buffer is there to write, whatever
                // length was asked for.
                const uint64_t room = std::min<uint64_t>(len, memory_.regionEnd(buffer) - buffer);
                const uint64_t have = std::min<uint64_t>(length - loc, room);
                // Zeroes, and the data's own bytes over the first of them.
                std::vector<uint8_t> bytes(room);
                bool asked = false;
                @try {
                    if (have) [me getBytes:bytes.data() range:NSMakeRange(loc, have)];
                    asked = true;
                } @catch (NSException*) {
                }
                if (asked) {
                    if (room) memory_.writeBytes(buffer, bytes.data(), room);
                    static std::atomic<int> said{0};
                    if (said.fetch_add(1) < 4) {
                        NSLog(@"ios32: -%s given {%llu, %llu} on a data of length %llu; "
                              @"answered as the era did, %llu bytes of it and a zero "
                              @"for each of the %llu past the end",
                              sel_name, (unsigned long long)loc, (unsigned long long)len,
                              (unsigned long long)length, (unsigned long long)have,
                              (unsigned long long)(room - have));
                    }
                    ++messages_;
                    // The method answers nothing: r0 is left as the guest
                    // sent it, the receiver.
                    returnToGuest(interpreter, cpu.r[0]);
                    result.handled = true;
                    return result;
                }
            }
        }

        // An ordered set made from an array. Today's Foundation raises
        // "ordered set argument is not an NSOrderedSet" where the one an app
        // of the era was written against took anything that answers -count
        // and -getObjects:range:, which an array does. User defaults and
        // property lists, where such an order is kept, only ever hand back an
        // array. The array spelling of the same initialiser is sent instead;
        // anything else is left to raise as it did.
        if (!stret && !super && cpu.r[2] &&
            (strcmp(sel_name, "initWithOrderedSet:") == 0 ||
             strcmp(sel_name, "initWithOrderedSet:copyItems:") == 0 ||
             strcmp(sel_name, "orderedSetWithOrderedSet:") == 0) &&
            classDescendsFrom(class_isMetaClass(object_getClass((id)receiver))
                                  ? (const void*)receiver
                                  : receiverNativeClass(),
                              [NSOrderedSet class])) {
            const void* arg = objectFor(cpu.r[2]);
            if (arg && classDescendsFrom(nativeClassOf(arg), [NSArray class])) {
                static int said = 0;
                if (said++ < 4)
                    NSLog(@"ios32: -%s was given %s; sent as the array spelling, which "
                          @"is what the Foundation of the era read it as",
                          sel_name, object_getClassName((id)arg));
                id made = nil;
                if (!strcmp(sel_name, "orderedSetWithOrderedSet:"))
                    made = [(Class)receiver orderedSetWithArray:(NSArray*)arg];
                else if (!strcmp(sel_name, "initWithOrderedSet:"))
                    made = [(NSOrderedSet*)receiver initWithArray:(NSArray*)arg];
                else
                    made = [(NSOrderedSet*)receiver initWithArray:(NSArray*)arg
                                                        copyItems:(cpu.r[3] & 0xFF) != 0];
                ++messages_;
                returnToGuest(interpreter, made == (id)receiver ? recv_handle : handleFor((void*)made));
                result.handled = true;
                return result;
            }
        }

        // How wide a method's return is, in the guest. A method signature
        // is the host's and measures the host: an object is eight bytes
        // there and four here. Titanium's -[KrollMethod call:] calls a
        // proxy factory through its IMP and keeps the answer only when
        // -methodReturnLength says 4 -- the size of an object, to it -- so
        // every Ti.UI.createWindow, Ti.Database.open and the like answered
        // JavaScript with undefined. And its types are the host's, which a
        // guest compares with its own @encode or makes a method of. So what
        // is asked of one is answered as the guest's would answer; see
        // guest_types.mm.
        //
        // Asked of object_getClass rather than nativeClassOf, which answers
        // nothing for a method signature: the receiver is the host's own
        // object, handed out by -methodSignatureForSelector: a moment ago.
        if (!stret && !super &&
            (strcmp(sel_name, "methodReturnLength") == 0 || strcmp(sel_name, "frameLength") == 0 ||
             strcmp(sel_name, "methodReturnType") == 0 ||
             strcmp(sel_name, "getArgumentTypeAtIndex:") == 0) &&
            classDescendsFrom((const void*)object_getClass((id)receiver),
                              [NSMethodSignature class])) {
            NSMethodSignature* const signature = (NSMethodSignature*)receiver;
            const bool argument = sel_name[0] == 'g';
            // An index past the end is the framework's to raise for.
            if (!argument || cpu.r[2] < signature.numberOfArguments) {
                uint32_t answer = 0;
                if (argument)
                    answer = guestCString(
                        typeTheGuestReads([signature getArgumentTypeAtIndex:cpu.r[2]]).c_str());
                else if (sel_name[0] == 'f')
                    answer = frameOfSignature((void*)signature);
                else if (strcmp(sel_name, "methodReturnType") == 0)
                    answer = guestCString(typeTheGuestReads(signature.methodReturnType).c_str());
                else
                    answer = widthOfAnswer((void*)signature);
                ++messages_;
                returnToGuest(interpreter, answer);
                result.handled = true;
                return result;
            }
        }

        // And one the guest makes from types it wrote or was told: this
        // side's, with what is eight bytes on both sides marked.
        if (!stret && !super && strcmp(sel_name, "signatureWithObjCTypes:") == 0 &&
            receiver == (id)[NSMethodSignature class]) {
            const std::string types = signatureTypesFrom(guestString(cpu.r[2]));
            NSMethodSignature* made = nil;
            if (!types.empty()) {
                @try {
                    made = [NSMethodSignature signatureWithObjCTypes:types.c_str()];
                } @catch (NSException*) {
                    made = nil;  // asked again below, with the guest's own
                }
            }
            if (made) {
                ++messages_;
                returnToGuest(interpreter, handleFor((void*)made));
                result.handled = true;
                return result;
            }
        }

        // An invocation sent as its method is declared, where the guest made
        // it with types of its own. One the guest was given by the bridge asks
        // this itself; this is one a framework made, handed to the guest's
        // -forwardInvocation: and sent on from there.
        if (!stret && !super &&
            (strcmp(sel_name, "invoke") == 0 || strcmp(sel_name, "invokeWithTarget:") == 0) &&
            classDescendsFrom((const void*)object_getClass((id)receiver), [NSInvocation class]) &&
            object_getClass((id)receiver) != [Ios32WordInvocation class]) {
            NSInvocation* const inv = (NSInvocation*)receiver;
            const id target = sel_name[6] ? (id)objectFor(cpu.r[2]) : inv.target;
            bool sent = false;
            {
                HostCall out(*this);
                sent = invokeAsDeclared((void*)inv, (void*)target);
            }
            if (sent) {
                ++messages_;
                returnToGuest(interpreter, 0);
                result.handled = true;
                return result;
            }
        }

        // The three messages the rest of the stand-in camera is made of, each
        // answered only when this side's own objects are the ones named. See
        // Ios32FakeCaptureDevice.
        // Nothing tests whether the stand-in is wanted: the two fields are
        // null unless it is, and a real device's input is never either of them.
        if (!stret && strcmp(sel_name, "deviceInputWithDevice:error:") == 0 &&
            fake_camera_device_ && objectFor(cpu.r[2]) == (id)fake_camera_device_) {
            if (cpu.r[3]) memory_.write<uint32_t>(cpu.r[3], 0);
            ++messages_;
            returnToGuest(interpreter, handleFor(fakeCameraInput()));
            result.handled = true;
            return result;
        }
        // The other spelling of the same question, and the one that actually
        // arrived. GPUImage writes
        //
        //     videoInput = [[AVCaptureDeviceInput alloc] initWithDevice:_inputCamera
        //                                                         error:&error];
        //
        // rather than the class method above, and the real initialiser refuses
        // a device that is not AVFoundation's. So the guest got nil, added no
        // input, and started a session with nothing in it: the stand-in's frame
        // timer is started by addInput: having happened, so no frame was ever
        // made and the SDK sat on the main run loop waiting for the first one.
        //
        // Retained, because this form hands its caller a reference of its own
        // where the class method hands out an autoreleased one.
        if (!stret && strcmp(sel_name, "initWithDevice:error:") == 0 &&
            fake_camera_device_ && objectFor(cpu.r[2]) == (id)fake_camera_device_) {
            if (cpu.r[3]) memory_.write<uint32_t>(cpu.r[3], 0);
            ++messages_;
            returnToGuest(interpreter, handleFor([(id)fakeCameraInput() retain]));
            result.handled = true;
            return result;
        }
        if (!stret &&
            (strcmp(sel_name, "addInput:") == 0 ||
             strcmp(sel_name, "canAddInput:") == 0) &&
            fake_camera_input_ && objectFor(cpu.r[2]) == (id)fake_camera_input_) {
            ++messages_;
            returnToGuest(interpreter, strcmp(sel_name, "addInput:") == 0 ? 0 : 1);
            result.handled = true;
            return result;
        }

        // +[AVCaptureDevice devicesWithMediaType:], answered from the API that
        // replaced it. It was deprecated in iOS 10 and reports nothing on a system
        // this new, but a guest of this era knows no other way to ask -- and an
        // AR SDK of the era reads the first camera out of the answer
        // without looking, so an empty list is a fault rather than a graceful
        // absence. A discovery session gives the list its own hardware would have.
        //
        // What it will not give is hardware the person has not agreed to. The two
        // halves of that agreement are why this is more than a rename: a guest of
        // 2013 expects enumeration to work always and the dialog to appear when the
        // session starts, and on a phone where the app is still unasked the modern
        // answer to both is nothing at all -- no devices, and no prompt, because
        // enumeration is not what raises one. The guest then never builds the input
        // that would have raised it, so the two silences hold each other up. Asking
        // out of band, at the bind and again here, is what breaks that.
        //
        // The device types named below are the phone's, and the macOS harness has
        // no AVCaptureDevice worth answering about anyway: off-device this falls
        // through and the guest is told there are no cameras, which is true.
#if TARGET_OS_IPHONE
        // +defaultDeviceWithMediaType:, the third way to ask, and the one a
        // guest that wants the back camera and nothing else takes. On the
        // simulator the real answer is nil, the guest hands that nil to
        // +deviceInputWithDevice:error:, gets nil back, and its -addInput: of
        // it raises between -beginConfiguration and -commitConfiguration --
        // the session is left half configured and the guest's whole setup is
        // gone with the raise. Where the machine has a camera the real one is
        // the answer; where it has none and the stand-in is wanted, the
        // stand-in, as the two list forms below give it.
        if (!stret && strcmp(sel_name, "defaultDeviceWithMediaType:") == 0 &&
            receiver == (id)objc_getClass("AVCaptureDevice") && fakeCameraWanted()) {
            NSString* type = (NSString*)objectFor(cpu.r[2]);
            if ([type isKindOfClass:objc_getClass("NSString")] &&
                [type isEqualToString:AVMediaTypeVideo] &&
                ![AVCaptureDevice defaultDeviceWithMediaType:type]) {
                ++messages_;
                returnToGuest(interpreter, handleFor(fakeCameraDevice()));
                result.handled = true;
                return result;
            }
        }
        // `devices` is the same question without the filter, and it went the same
        // way in iOS 10. A guest of this era asks whichever suited it; this one
        // asks both, and answering only the filtered form left the unfiltered call
        // reaching the deprecated original and coming back empty on a phone that
        // has cameras.
        if (!stret && (strcmp(sel_name, "devicesWithMediaType:") == 0 ||
                       strcmp(sel_name, "devices") == 0) &&
            receiver == (id)objc_getClass("AVCaptureDevice")) {
            bool filtered = strcmp(sel_name, "devices") != 0;
            NSString* type = filtered ? (NSString*)objectFor(cpu.r[2]) : AVMediaTypeVideo;
            NSArray* found = @[];
            // Capped so a guest that enumerates every frame does not bury the
            // launch, and counted outside the branches so that whichever of them
            // the call takes, it is on the record.
            static int said = 0;
            const bool say = said < 8;
            if (say) ++said;
            if (![type isKindOfClass:objc_getClass("NSString")]) {
                // The one answer here that is not about the hardware. A media type
                // reaches this as an object the guest loaded out of a framework
                // constant, and a constant the host never bound reads back as
                // nothing -- which asks about no medium at all and is answered,
                // correctly and uselessly, with nothing. Said aloud because the
                // empty list is otherwise indistinguishable from a phone with no
                // camera, and the guest several layers up reports only the latter.
                if (say) {
                    NSLog(@"ios32: capture devices asked about %#x, which is not a "
                          @"media type", cpu.r[2]);
                }
            } else {
                AVAuthorizationStatus status =
                    [AVCaptureDevice authorizationStatusForMediaType:type];
                // Refused is a settled answer and iOS will not put the question
                // again -- only Settings can change it -- so the guest is told
                // there is no camera and nothing else is attempted. Undecided is
                // the state worth working in: the request fired here is answered
                // on someone else's thread, and whatever the guest is handed this
                // time, the next time it asks the list is real.
                if (status == AVAuthorizationStatusNotDetermined) {
                    askForCaptureAccess(type);
                }
                // Discovery is asked in every state except refusal. While the
                // question is undecided a phone may still list its cameras, and
                // that is the era's path working as it did: the guest opens an
                // input, and iOS raises the dialog itself at that point. Where it
                // lists none, the request above is what makes the next enumeration
                // different.
                if (status != AVAuthorizationStatusDenied &&
                    status != AVAuthorizationStatusRestricted) {
                    NSMutableArray<AVCaptureDeviceType>* types = [@[
                        AVCaptureDeviceTypeBuiltInWideAngleCamera,
                        AVCaptureDeviceTypeBuiltInTelephotoCamera,
                        AVCaptureDeviceTypeBuiltInUltraWideCamera,
                    ] mutableCopy];
                    // The microphone's current name is iOS 17's, and a constant
                    // newer than the system reading it is not a nil string: the
                    // variable is weakly linked and unresolved, which puts it at
                    // address zero, so naming it at all is a read from zero on
                    // anything older. Everything above predates the deployment
                    // target and is therefore always there.
                    if (@available(iOS 17.0, *)) {
                        [types addObject:AVCaptureDeviceTypeMicrophone];
                    }
                    AVCaptureDeviceDiscoverySession* s = [AVCaptureDeviceDiscoverySession
                        discoverySessionWithDeviceTypes:types
                                              mediaType:type
                                               position:AVCaptureDevicePositionUnspecified];
                    found = s.devices ?: @[];
                }
                // And where the machine has none, this side's. See
                // fakeCameraWanted: on the simulator an empty list is not the
                // truth about the person's permission but about the simulator,
                // and an AR app cannot be tried there at all without one.
                if (found.count == 0 && fakeCameraWanted() &&
                    [type isEqualToString:AVMediaTypeVideo]) {
                    found = @[ (id)fakeCameraDevice() ];
                }
                // An AR SDK that finds no camera reports it several layers later
                // as a tracker that would not initialise, and that message says
                // nothing about which of the reasons it was. This one does.
                static const char* const kStatus[] = {"undecided", "restricted",
                                                      "refused", "granted"};
                if (say) {
                    NSLog(@"ios32: %@ capture devices: %lu, permission %s", type,
                          (unsigned long)found.count,
                          status >= 0 && status <= 3 ? kStatus[status] : "unknown");
                }
            }
            ++messages_;
            returnToGuest(interpreter, handleFor((void*)found));
            result.handled = true;
            return result;
        }
#endif

#if TARGET_OS_IPHONE
        // Where the person is: asked for at the call that wants it, and never
        // before. Falls through afterwards -- the framework still gets the
        // send it was given, in the order the guest made it.
        //
        // The start selectors and not -init, because a manager is a cheap
        // object an app may keep around from launch, and a dialog raised for
        // one is a dialog nobody asked for. The delegate is taught here rather
        // than at -setDelegate: for the same reason and one more: a guest that
        // sets its delegate after starting still gets the translation, and one
        // that only ever sets a delegate is left alone.
        if (!stret &&
            (strcmp(sel_name, "startUpdatingLocation") == 0 ||
             strcmp(sel_name, "startMonitoringSignificantLocationChanges") == 0 ||
             strcmp(sel_name, "startUpdatingHeading") == 0) &&
            classDescendsFrom(receiverNativeClass(),
                              objc_getClass("CLLocationManager"))) {
            SEL delegate_sel = sel_registerName("delegate");
            if ([(id)receiver respondsToSelector:delegate_sel]) {
                teachLocationDelegate(
                    ((id (*)(id, SEL))objc_msgSend)((id)receiver, delegate_sel));
            }
            forgetReceiverClass();
            askForLocationAccess((id)receiver);
        }
        // A delegate set after the start is one the teaching above has already
        // missed. Cheap: both halves of it return at once for a class that has
        // been through it, and this is a setter an app calls once.
        if ((cs.flags & CachedSel::kSetsDelegate) && !stret && cpu.r[2] &&
            classDescendsFrom(receiverNativeClass(),
                              objc_getClass("CLLocationManager"))) {
            teachLocationDelegate((id)objectFor(cpu.r[2]));
        }
#endif

        // The UDID, which iOS 7 removed outright -- there is no method left to
        // find, so this one does not merely return the wrong thing, it reaches the
        // unknown-selector fallthrough and ends the caller. A leaderboard SDK
        // can call it retrieving its user context, which every one of its
        // screens waits on: a guest sat on "Please wait" before its first round,
        // and at game over the same SDK presents the same context and the same
        // send killed it, which is the end screen never arriving.
        //
        // The value is eraUniqueIdentifier's, which the method installed on
        // UIDevice answers too; see installEraUniqueIdentifier.
#if TARGET_OS_IPHONE
        if (!stret && strcmp(sel_name, "uniqueIdentifier") == 0 &&
            classDescendsFrom(receiverNativeClass(), objc_getClass("UIDevice"))) {
            ++messages_;
            returnToGuest(interpreter, handleFor(eraUniqueIdentifier()));
            result.handled = true;
            return result;
        }

        // The system's name, which was "iPhone OS" on every iPhone, iPod touch
        // and iPad up to iOS 9 -- an iPhone of iOS 9 answers it
        // (tools/devprobe, fw.device.UIDevice) -- and is "iOS" since iOS 10.
        // Told with the number the guest is told, so that the two are one
        // system's: "iPhone OS" beside a version before 10
        // (systemNameIsTheEras), and the host's own name beside the host's own
        // number.
        if (!stret && strcmp(sel_name, "systemName") == 0 &&
            systemNameIsTheEras(systemVersionOverride()) &&
            classDescendsFrom(receiverNativeClass(), objc_getClass("UIDevice"))) {
            ++messages_;
            returnToGuest(interpreter, handleFor((void*)@"iPhone OS"));
            result.handled = true;
            return result;
        }

        // The screen's fixed coordinate space, in the screen the guest is
        // told: UIKit's own answered the host's display, 0,0 402x874 in the
        // simulator beside a told 320x568, where an iPhone 5 of iOS 9 said
        // 0,0 320x568 (tools/devprobe, fw.device.UIScreen). One for the
        // process; it reads the told screen at each question. See
        // Ios32FixedCoordinateSpace. The host's own where no screen is told,
        // and under IOS32_ERA_UIKIT=0 (eraUIKitWanted).
        if (!stret && !super && strcmp(sel_name, "fixedCoordinateSpace") == 0 && screenOverride() &&
            eraUIKitWanted() &&
            classDescendsFrom(receiverNativeClass(), objc_getClass("UIScreen"))) {
            static Ios32FixedCoordinateSpace* const fixed = [[Ios32FixedCoordinateSpace alloc] init];
            ++messages_;
            returnToGuest(interpreter, handleFor((void*)fixed));
            result.handled = true;
            return result;
        }

        // The orientations the application supports for a window, as UIKit
        // answered the guest's own application: its delegate's
        // -application:supportedInterfaceOrientationsForWindow: where it has
        // one, and otherwise what its Info.plist's
        // UISupportedInterfaceOrientations names -- and where it names none,
        // all four on an iPad and all but upside down on a phone, as UIKit's
        // header says of the method. The application here is the launcher's,
        // and UIKit answered the launcher's -- 30, the four the launcher may
        // be turned to -- where an iPhone 5 of iOS 9 said 2, the portrait the
        // app's own plist names (tools/devprobe, fw.device.UIApplication). The
        // plist is the one guestInfoDictionary folds for the device the guest
        // is told it is, and its names are read as every reader of the key
        // reads them; see plistOrientationMask. A guest application class
        // that answers the question itself is asked.
        if (!stret && !super && strcmp(sel_name, "supportedInterfaceOrientationsForWindow:") == 0 &&
            classDescendsFrom(receiverNativeClass(), objc_getClass("UIApplication")) &&
            !guestImplements((void*)receiver, sel_name)) {
            uint32_t mask = 0;
            id const del = (id)launched_delegate_;
            const char* const asks = "application:supportedInterfaceOrientationsForWindow:";
            if (del && guestImplements((void*)del, asks)) {
                id const app = guest_application_ ? (id)guest_application_ : (id)receiver;
                id const window = cpu.r[2] ? (id)objectFor(cpu.r[2]) : nil;
                // Outside the section, as a send that calls back into the
                // guest is made; see HostCall.
                const HostCall out(*this);
                mask = static_cast<uint32_t>(((NSUInteger (*)(id, SEL, id, id))objc_msgSend)(
                    del, sel_registerName(asks), app, window));
            } else {
                mask = plistOrientationMask((NSDictionary*)guestInfoDictionary());
                // UIInterfaceOrientationMaskAll, and ...AllButUpsideDown.
                if (!mask) mask = guestIsPad() ? 0x1eu : 0x1au;
            }
            ++messages_;
            returnToGuest(interpreter, mask);
            result.handled = true;
            return result;
        }
#endif

        // -[NSData bytes] hands back the address of the object's own storage. Every
        // other pointer-shaped value the marshaller meets is either a C string,
        // which it copies, or something of unknown extent, which it refuses -- a
        // data knows its own length, so this one can be answered honestly. A
        // guest that reads a bitmap a pixel at a time out of the file it has
        // just loaded, given the truncated host address, put every one of those
        // reads in an unmapped page.
        //
        // A class of the guest's under NSData that answers the question itself
        // is asked, as on a device: its method runs and what it returns is
        // the guest's own word. Answered here, the send asked the guest for
        // its length and its bytes from this side and made an empty data's
        // pointer null whatever the method said.
        if (!stret && (strcmp(sel_name, "bytes") == 0 ||
                       strcmp(sel_name, "mutableBytes") == 0) &&
            classDescendsFrom(receiverNativeClass(), objc_getClass("NSData")) &&
            !guestImplements((void*)receiver, sel_name)) {
            ++messages_;
            returnToGuest(interpreter, guestData((void*)receiver));
            result.handled = true;
            return result;
        }

        // +[NSString availableStringEncodings] answers the address of a list
        // the framework keeps: NSStringEncodings one after another, ended by a
        // zero. Like -bytes its extent is known, and unlike a C string nothing
        // in `r^Q` says so, so it travelled as a host address cut to 32 bits
        // -- "returned a native pointer the guest cannot read" -- and a guest
        // that walks the list while it sets up its text faulted on the first
        // word. Answered as a list of the guest's own words, the same one for
        // the session; see guestStringEncodings.
        //
        // For NSString and any class under it that has not put a method of
        // its own in the way.
        if (!stret && !super && strcmp(sel_name, "availableStringEncodings") == 0 && receiver &&
            class_isMetaClass((Class)receiverNativeClass()) &&
            classDescendsFrom(receiverNativeClass(), object_getClass([NSString class])) &&
            class_getMethodImplementation((Class)receiverNativeClass(), sel) ==
                class_getMethodImplementation(object_getClass([NSString class]), sel)) {
            ++messages_;
            returnToGuest(interpreter, guestStringEncodings());
            result.handled = true;
            return result;
        }

        // -[NSCoder decodeBytesWithReturnedLength:] and
        // -decodeBytesForKey:returnedLength: answer the address of bytes the
        // coder holds and their length through the caller's pointer. Like
        // -bytes, the extent is known, so the answer is a copy in the guest's
        // arena rather than a refusal. A guest that reads its archived bytes
        // that way faults on a host address.
        //
        // The copy is kept for the session: the bytes are the coder's for as
        // long as it lives, and nothing here hears when that ends.
        if (!stret && (strcmp(sel_name, "decodeBytesWithReturnedLength:") == 0 ||
                       strcmp(sel_name, "decodeBytesForKey:returnedLength:") == 0) &&
            classDescendsFrom(receiverNativeClass(), objc_getClass("NSCoder"))) {
            const bool keyed = sel_name[11] == 'F';
            const uint32_t length_at = keyed ? cpu.r[3] : cpu.r[2];
            NSUInteger len = 0;
            const void* bytes =
                keyed ? (const void*)[(NSCoder*)receiver
                            decodeBytesForKey:(NSString*)objectFor(cpu.r[2])
                               returnedLength:&len]
                      : [(NSCoder*)receiver decodeBytesWithReturnedLength:&len];
            uint32_t at = 0;
            if (bytes && len && len <= UINT32_MAX) {
                at = libc_.heap().alloc(static_cast<uint32_t>(len));
                if (at) memcpy(memory_.host(at), bytes, len);
            }
            if (!at) len = 0;
            if (length_at && memory_.isMapped(length_at))
                memory_.write<uint32_t>(length_at, static_cast<uint32_t>(len));
            ++messages_;
            returnToGuest(interpreter, at);
            result.handled = true;
            return result;
        }

        // A buffer the guest hands over for Foundation to own -- and free.
        //
        // "NoCopy" is a promise in two halves: the object keeps the pointer it was
        // given, and it calls free() on that pointer when it is done. The second
        // half cannot be kept here. The pointer is a guest address, so the block
        // was cut out of the guest's own arena and libmalloc never saw it; the
        // free aborts the process on the spot, in
        // ___BUG_IN_CLIENT_OF_LIBMALLOC_POINTER_BEING_FREED_WAS_NOT_ALLOCATED, three
        // frames under a send the guest thinks succeeded.
        //
        // So the block is lent rather than given: freeWhenDone:NO, which is the
        // one half that can be kept, and the guest's arena keeps the memory until
        // the session ends. The guest believes it handed ownership over and will
        // not free it either, so nothing frees it twice and nothing reads it after
        // it is gone -- a leak for the length of a session, in exchange for a
        // launch. Sixteen of the staged apps ask for one of these four.
        //
        // Only for a pointer inside the guest window. A buffer this side handed
        // out is the host's and free() is the right thing to do with it.
        //
        // -initWithBytesNoCopy:length: as well, the two-argument instance form,
        // which frees when done by default exactly as the class form does. It
        // was missing from the four, and three apps of the 1,346 built their
        // data that way, so the free came at the end of the session instead,
        // when the handles were given back, and took the launcher down with the
        // app. And NSString's UTF-16 twin,
        // -initWithCharactersNoCopy:length:freeWhenDone:.
        //
        // And the C-string one of 2.0, -initWithCStringNoCopy:length:freeWhenDone:,
        // deprecated since and still answered: a byte count in the default C
        // string encoding, and the same free. A guest that builds its strings
        // that way has them given back at the session's end --
        // __CFStringDeallocate freeing a guest address, and the launcher goes
        // with the app.
        if (!stret &&
            (strcmp(sel_name, "dataWithBytesNoCopy:length:") == 0 ||
             strcmp(sel_name, "dataWithBytesNoCopy:length:freeWhenDone:") == 0 ||
             strcmp(sel_name, "initWithBytesNoCopy:length:") == 0 ||
             strcmp(sel_name, "initWithBytesNoCopy:length:freeWhenDone:") == 0 ||
             strcmp(sel_name, "initWithBytesNoCopy:length:encoding:freeWhenDone:")
                 == 0 ||
             strcmp(sel_name, "initWithCharactersNoCopy:length:freeWhenDone:") == 0 ||
             strcmp(sel_name, "initWithCStringNoCopy:length:freeWhenDone:") == 0)) {
            const uint32_t addr = cpu.r[2];
            const bool utf16 = strncmp(sel_name, "initWithCharacters", 18) == 0;
            const bool c_string = strncmp(sel_name, "initWithCString", 15) == 0;
            // A count of UTF-16 units for the character form, of bytes otherwise.
            uint32_t len = utf16 ? cpu.r[3] * 2 : cpu.r[3];
            const bool a_string =
                utf16 || c_string || strstr(sel_name, "encoding:") != nullptr;
            const bool a_class = sel_name[0] == 'd';
            // A class receiver is the class; an instance receiver is the
            // placeholder +alloc handed back. Both are asked about the same way
            // the neighbours here are: walked, never messaged.
            const void* cls = a_class ? (const void*)receiver : receiverNativeClass();
            Class want = objc_getClass(a_string ? "NSString" : "NSData");
            // A length of zero still has to be caught. It is not a degenerate
            // case that can be left to Foundation: the free happens either way,
            // and zero is exactly what a guest passes when it reads an empty
            // pasteboard item, gets _NSZeroData back, asks its length, and
            // hands the pointer over with that length.
            //
            // Nor can a length the bytes do not have. A guest hands over a
            // count it never set -- a loader whose out-parameter is written
            // on one of its two paths and read after both -- and on a device
            // nothing came of it: the buffer was not copied, and the image
            // decoder of the day read a PNG as far as its last chunk. Today's
            // walks every chunk up to the length it was told, off the end of
            // the block and of the guest's memory, and the launcher went with
            // the app. Left to the marshalled send, such a count also made a
            // data that frees a guest address when it goes. So the length is
            // what there is: the block's, where the pointer is one the
            // guest's heap gave out, and otherwise what is mapped from there.
            if (addr && cls && want && classDescendsFrom(cls, want) &&
                memory_.isMapped(addr)) {
                const uint32_t block = libc_.heap().blockSize(addr);
                const uint64_t mapped = static_cast<uint64_t>(memory_.regionEnd(addr)) - addr;
                uint64_t room = block && block < mapped ? block : mapped;
                if (utf16) room &= ~uint64_t(1);
                if (len > room) {
                    static std::atomic<int> said{0};
                    if (said.fetch_add(1, std::memory_order_relaxed) < 4) {
                        NSLog(@"ios32: %s was given %u bytes at %#x, which has %llu; "
                              @"the length is what is there",
                              sel_name, len, addr, (unsigned long long)room);
                    }
                    len = static_cast<uint32_t>(room);
                }
                void* bytes = memory_.host(addr);
                id built = nil;
                // What +[NSMutableString alloc] handed back makes a mutable
                // string, which keeps a copy of its own: FBAudienceNetwork
                // builds one this way and then edits it with
                // -replaceOccurrencesOfString:..., and an NSString answered
                // "Attempt to mutate immutable object".
                static Class mutable_string = objc_getClass("NSMutableString");
                const bool mutable_wanted =
                    a_string && !a_class && classDescendsFrom(cls, mutable_string);
                if (mutable_wanted) {
                    const NSStringEncoding encoding =
                        utf16 ? NSUTF16LittleEndianStringEncoding
                        : c_string ? [NSString defaultCStringEncoding]
                                   : (NSStringEncoding)memory_.read<uint32_t>(cpu.sp());
                    built = [[NSMutableString alloc] initWithBytes:bytes
                                                            length:len
                                                          encoding:encoding];
                } else if (utf16) {
                    built = [[NSString alloc] initWithCharactersNoCopy:(unichar*)bytes
                                                                length:len / 2
                                                          freeWhenDone:NO];
                } else if (a_string) {
                    // The C-string form has no encoding argument; it is the
                    // one -initWithCStringNoCopy: itself reads.
                    const NSStringEncoding encoding =
                        c_string ? [NSString defaultCStringEncoding]
                                 : (NSStringEncoding)memory_.read<uint32_t>(cpu.sp());
                    built = [[NSString alloc] initWithBytesNoCopy:bytes
                                                           length:len
                                                         encoding:encoding
                                                     freeWhenDone:NO];
                } else {
                    // What +[NSData alloc] answered this guest is an
                    // allocation of its own, and what it becomes is an NSData.
                    Class made_as = a_class ? (Class)receiver : object_getClass((id)receiver);
                    if ((const void*)made_as == dataAllocationClass()) made_as = [NSData class];
                    built = [[made_as alloc] initWithBytesNoCopy:bytes
                                                          length:len
                                                    freeWhenDone:NO];
                }
                if (built) {
                    // Autoreleased for the class form, which is a convenience
                    // method the guest will not release; kept for the init form,
                    // which the guest owns and releases itself.
                    if (a_class) [built autorelease];
                    ++messages_;
                    // A data initialised is the allocation it was sent to,
                    // for a guest that kept that word; see handleBecame.
                    returnToGuest(interpreter,
                                  a_class || a_string
                                      ? handleFor((void*)built)
                                      : initialisedDataHandle(recv_handle, (void*)receiver,
                                                              (void*)built));
                    result.handled = true;
                    return result;
                }
            }
        }

        // An empty mutable data, built over guest memory instead of the host's.
        // mutableBytes on one of these is a pointer the guest writes through, and
        // a copy handed out in its place is written into and thrown away -- the
        // guest fills a buffer and the object it belongs to never changes. Putting
        // the storage where the guest can reach it makes the two the same bytes.
        // The allocation is not freed with the object; the arena goes when the
        // session does.
        //
        // An Ios32GuestData, as +dataWithLength: below makes, and not
        // -initWithBytesNoCopy:length:freeWhenDone:NO on the placeholder, which
        // is what this used to send. A *mutable* data does not keep the buffer
        // it is given: measured on the simulator, its -bytes is a fresh host
        // block whatever pointer went in, so the storage was the host's after
        // all, -mutableBytes answered guestData()'s copy, and -bytes refreshed
        // that copy from the object -- over whatever the guest had written.
        // A guest that draws each texture with CGContextDrawImage into
        // -mutableBytes and reads it back through -bytes uploads nothing but
        // zeros, and draws black at sixty frames.
        //
        // Only on Foundation's placeholder, which is what +alloc answers and
        // which an init may replace: a guest's own subclass is a real instance
        // the guest will go on using, and it keeps the old answer.
        // The selector first, always: asking an arbitrary receiver what class it
        // is means messaging it, and not every receiver that reaches here is a
        // host object yet.
        if (!stret &&
            (strcmp(sel_name, "initWithLength:") == 0 ||
             strcmp(sel_name, "initWithCapacity:") == 0) &&
            classDescendsFrom(receiverNativeClass(), objc_getClass("NSMutableData"))) {
            static const void* const placeholder =
                (const void*)object_getClass([NSMutableData alloc]);
            const bool by_length = sel_name[8] == 'L';  // initWith(L)ength:
            uint32_t len = cpu.r[2];
            uint32_t addr = libc_.heap().alloc(len ? len : 1);
            if (addr) {
                memset(memory_.host(addr), 0, len ? len : 1);
                id built = nil;
                bool replaced = false;
                if (receiverNativeClass() == placeholder) {
                    replaced = true;
                    built = [[Ios32GuestData alloc] initWithGuestBlock:addr
                                                                length:by_length ? len : 0
                                                                  heap:&libc_.heap()
                                                                memory:&memory_];
                    [(Ios32GuestData*)built ios32SetRoom:len];
                } else {
                    built = [(id)receiver initWithBytesNoCopy:memory_.host(addr)
                                                       length:by_length ? len : 0
                                                 freeWhenDone:NO];
                }
                ++messages_;
                // Built in place of the instance +alloc answered, whose word
                // the guest may be the one it keeps; see handleBecame.
                returnToGuest(interpreter,
                              replaced ? initialisedDataHandle(recv_handle, (void*)receiver,
                                                               (void*)built)
                                       : handleFor((void*)built));
                result.handled = true;
                return result;
            }
        }

        // The same storage, asked for the other way -- and the way a guest that
        // does not own the object asks. +dataWithLength: builds its data inside
        // Foundation, so the -initWithLength: case above never sees it: what comes
        // back has the host's bytes, -mutableBytes answers with the copy
        // guestData() makes of them, and everything the guest writes through that
        // pointer is thrown away when the copy is.
        //
        // A guest that reads a song this way -- +[NSMutableData
        // dataWithLength:], -mutableBytes, and an fread into it -- hands
        // -[AVAudioPlayer initWithData:error:] nothing but zeros. The player
        // comes back nil with 'typ?' and every later -play goes to nil, while
        // sounds read with +[NSData dataWithContentsOfFile:] play, because
        // those never leave the host side at all.
        //
        // The receiver is compared rather than messaged: it is a Class here, and
        // -isKindOfClass: on a class object asks about its metaclass, which would
        // answer NO for exactly the case this is looking for.
        //
        // +dataWithCapacity: is the same object by another name and is here for
        // the same reason. An unarchiver builds one, fills it with
        // -appendBytes:length:, and a decoder then decrypts it **in place**
        // through -mutableBytes. Against a Foundation data that plaintext goes
        // into guestData()'s copy and the object keeps its ciphertext -- a
        // screen that looks like missing content and is a lost write.
        //
        // A capacity is a hint and a length is not: the data starts empty and the
        // append grows it through -setLength:, which is why the block allocated
        // here is the capacity while the object's length is zero.
        if (!stret &&
            (strcmp(sel_name, "dataWithLength:") == 0 ||
             strcmp(sel_name, "dataWithCapacity:") == 0) &&
            receiver == (id)objc_getClass("NSMutableData")) {
            const bool by_length = sel_name[8] == 'L';  // dataWith(L)ength:
            uint32_t want = cpu.r[2];
            // Never a zero-byte block: the arena answers 0 for one, and 0 is also
            // how it says it has nothing left. A capacity of zero is legal and
            // common -- the guest above asks for exactly that.
            uint32_t addr = libc_.heap().alloc(want ? want : 1);
            if (addr) {
                memset(memory_.host(addr), 0, want ? want : 1);
                // Autoreleased, because that is what a guest expects back from a
                // class convenience method and what it will not release itself.
                id built = [[[Ios32GuestData alloc] initWithGuestBlock:addr
                                                                length:by_length ? want : 0
                                                                  heap:&libc_.heap()
                                                                memory:&memory_]
                    autorelease];
                [(Ios32GuestData*)built ios32SetRoom:want];
                ++messages_;
                returnToGuest(interpreter, handleFor((void*)built));
                result.handled = true;
                return result;
            }
        }

        // And a mutable data that starts with something in it: read from a file
        // or a URL, or copied from another data or from bytes. Foundation's
        // answer keeps its bytes on the host side, -mutableBytes hands the guest
        // guestData()'s copy, and what the guest writes there never reaches the
        // object. A guest that reads each texture with +[NSMutableData
        // dataWithContentsOfFile:], decrypts it in place through -mutableBytes
        // and gives the data to -[UIImage initWithData:] has given it the
        // ciphertext, and is answered nil. Built here over guest memory, the
        // content copied in, for the class's convenience methods and for the
        // same initialisers on the placeholder +alloc answers; a guest's own
        // subclass keeps Foundation's answer.
        //
        // And an immutable one, for the same reason by a worse route: the
        // guest casts -bytes and writes through it, which a device's data
        // allowed because its storage was the same malloc block either way.
        // A guest that decrypts every XML file it reads that way --
        // -initWithData: on NSData and an XOR through -bytes -- was handed a
        // copy by guestData(), so NSXMLParser was given the ciphertext and
        // called no delegate at all. Built over guest memory with
        // makeGuestData, which gives the block back with the data.
        if (!stret && (strcmp(sel_name, "dataWithContentsOfFile:") == 0 ||
                       strcmp(sel_name, "dataWithContentsOfURL:") == 0 ||
                       strcmp(sel_name, "dataWithData:") == 0 ||
                       strcmp(sel_name, "dataWithBytes:length:") == 0 ||
                       strcmp(sel_name, "initWithContentsOfFile:") == 0 ||
                       strcmp(sel_name, "initWithContentsOfURL:") == 0 ||
                       strcmp(sel_name, "initWithData:") == 0 ||
                       strcmp(sel_name, "initWithBytes:length:") == 0)) {
            static const void* const mutable_placeholder =
                (const void*)object_getClass([NSMutableData alloc]);
            // +[NSData alloc] answers a placeholder of a class of its own,
            // _NSPlaceholderData; +[NSMutableData alloc] answers a real
            // NSConcreteMutableData. Measured, so the two cannot be confused.
            static const void* const data_placeholder =
                (const void*)object_getClass([NSData alloc]);
            const bool immutable_class = receiver == (id)objc_getClass("NSData");
            const bool by_class =
                immutable_class || receiver == (id)objc_getClass("NSMutableData");
            const void* const receiver_class = by_class ? nullptr : receiverNativeClass();
            // And the allocation of its own this guest is answered with in
            // the placeholder's place; see Ios32DataAllocation.
            const bool immutable_init =
                receiver_class && (receiver_class == data_placeholder ||
                                   receiver_class == dataAllocationClass());
            const bool by_init = immutable_init || (receiver_class && receiver_class == mutable_placeholder);
            const bool immutable = immutable_class || immutable_init;
            const char* how = (by_class && strncmp(sel_name, "dataWith", 8) == 0)  ? sel_name + 8
                              : (by_init && strncmp(sel_name, "initWith", 8) == 0) ? sel_name + 8
                                                                                   : nullptr;
            const bool from_file = how && strcmp(how, "ContentsOfFile:") == 0;
            const bool from_url = how && strcmp(how, "ContentsOfURL:") == 0;
            const bool from_data = how && strcmp(how, "Data:") == 0;
            const bool from_bytes = how && strcmp(how, "Bytes:length:") == 0;
            if (from_file || from_url || from_data || from_bytes) {
                NSData* src = nil;
                const uint8_t* bytes = nullptr;
                uint32_t len = 0;
                bool ok = true;
                if (from_bytes) {
                    len = cpu.r[3];
                    if (len) {
                        if (!cpu.r[2] || memory_.regionEnd(cpu.r[2]) < uint64_t(cpu.r[2]) + len) ok = false;
                        else bytes = memory_.host(cpu.r[2]);
                    }
                } else {
                    id arg = (id)objectFor(cpu.r[2]);
                    if (arg && !messageable(arg)) arg = nil;
                    // The read is Foundation's, made outside the section as
                    // the generic send made it (see HostCall). A URL's is a
                    // network round trip as well, which lends the turn as
                    // sendSynchronousRequest: does, and it can call the guest
                    // on the loader's thread: a guest NSURLProtocol is asked
                    // +canInitWithRequest:. A launch that reads a URL on the
                    // main thread with Google's ad interceptor registered
                    // leaves the loader's thread waiting to enter the bridge
                    // this thread would hold inside the read, for as long as
                    // anyone watches.
                    if (from_file && [arg isKindOfClass:[NSString class]]) {
                        const HostCall out(*this);
                        src = [NSData dataWithContentsOfFile:(NSString*)arg];
                    } else if (from_url && [arg isKindOfClass:[NSURL class]]) {
                        const LentGuestTurn lent(*this);
                        const HostCall out(*this);
                        src = [NSData dataWithContentsOfURL:(NSURL*)arg];
                    } else if (from_data && [arg isKindOfClass:[NSData class]])
                        src = (NSData*)arg;
                    if (src) {
                        len = static_cast<uint32_t>(src.length);
                        bytes = static_cast<const uint8_t*>(src.bytes);
                    } else if (!from_data) {
                        // Nothing to read, which Foundation answers with nil and
                        // so does this. dataWithData:nil is an empty data.
                        ok = false;
                    }
                }
                id built = nil;
                if (ok && src && src.length > UINT32_MAX) ok = false;
                if (ok && immutable) {
                    built = (id)makeGuestData(bytes, len);
                    if (built && by_class) [built autorelease];
                } else if (ok) {
                    const uint32_t addr = libc_.heap().alloc(len ? len : 1);
                    if (addr) {
                        if (len && bytes) memcpy(memory_.host(addr), bytes, len);
                        built = [[Ios32GuestData alloc] initWithGuestBlock:addr
                                                                    length:len
                                                                      heap:&libc_.heap()
                                                                    memory:&memory_];
                        if (by_class) [built autorelease];
                    }
                }
                // Out of arena with content in hand: Foundation's own answer,
                // which is what this always was, rather than nil -- by falling
                // through, below, with built still nil.
                if (built || !ok) {
                    // An initialiser's answer is the allocation it was sent
                    // to, for a guest that kept that word; see handleBecame.
                    const uint32_t made =
                        !built ? 0
                        : by_init ? initialisedDataHandle(recv_handle, (void*)receiver,
                                                          (void*)built)
                                  : handleFor((void*)built);
                    // An initialiser's answer is the guest's to release, as the
                    // generic send's would have been, and msgSend writes it into
                    // the ledger once this comes straight back -- as it does for
                    // every send of the init family. Written here as well, it
                    // was written twice whenever the shared placeholder had a
                    // reference to spare from a second +alloc: the guest
                    // released its data once, and the session's end gave the
                    // other back from ImageIO, which still held it for an
                    // image, and the launcher went down at the next launch.
                    ++messages_;
                    returnToGuest(interpreter, made);
                    result.handled = true;
                    return result;
                }
            }
        }

        // +[NSFileManager defaultManager], answered with one of this session's
        // own rather than the process's.
        //
        // See guest_file_manager_ for why. The short version is that
        // -setDelegate: on the shared manager is a trap on iOS 27 -- brk #1
        // inside Foundation, with the message "You cannot set a delegate on
        // the default file manager" left in a global on the way past -- and
        // that the check guarding it is dyld_program_sdk_at_least, which
        // answers about the launcher. A guest of 2011 sets that delegate and
        // the whole emulator goes down.
        //
        // Made here rather than at -setDelegate:, because by the time the
        // guest sets a delegate it is holding the manager already and there is
        // nothing left to substitute. One per session, released with it.
        if (!stret && strcmp(sel_name, "defaultManager") == 0 &&
            receiver == (id)objc_getClass("NSFileManager")) {
            if (!guest_file_manager_) {
                guest_file_manager_ = (void*)[[NSFileManager alloc] init];
                NSLog(@"ios32: the guest gets an NSFileManager of its own; the "
                      @"shared one traps on -setDelegate: for a program linked "
                      @"this year, and this guest was not");
            }
            ++messages_;
            returnToGuest(interpreter, handleFor(guest_file_manager_));
            result.handled = true;
            return result;
        }

        // +[NSInvocation invocationWithMethodSignature:]: one that can hold a
        // word of the guest's that is no object. See Ios32WordInvocation. A
        // signature that is none is the framework's to refuse.
        if (!stret && strcmp(sel_name, "invocationWithMethodSignature:") == 0 &&
            receiver == (id)[NSInvocation class]) {
            id signature = (id)objectFor(cpu.r[2]);
            // object_getClass, as for -methodReturnLength: nativeClassOf knows
            // none of the signatures that are a tagged word.
            if (signature && classDescendsFrom((const void*)object_getClass(signature),
                                               [NSMethodSignature class])) {
                ++messages_;
                returnToGuest(interpreter,
                              handleFor((void*)[Ios32WordInvocation invocationWithMethodSignature:signature]));
                result.handled = true;
                return result;
            }
        }

        // -[NSFileHandle fileDescriptor]: the number is the handle's, opened by
        // Foundation on this side, and the guest reads it with read(2) -- which
        // refused it with EBADF, because the libc bridge answers only for
        // descriptors it handed over itself. A runtime that opens its content
        // with +fileHandleForReadingAtPath: and reads the descriptor never
        // read a byte of it. So the number is lent to the guest as the handle
        // gives it out. A handle that has been closed raises, and that goes
        // the usual way below.
        if (!super && !stret && strcmp(sel_name, "fileDescriptor") == 0 &&
            classDescendsFrom(receiverNativeClass(), objc_getClass("NSFileHandle"))) {
            int fd = -1;
            bool answered = false;
            @try {
                forgetReceiverClass();
                fd = [(NSFileHandle*)receiver fileDescriptor];
                answered = true;
            } @catch (NSException*) {
            }
            if (answered) {
                libc_.lendDescriptor(fd);
                ++messages_;
                returnToGuest(interpreter, static_cast<uint32_t>(fd));
                result.handled = true;
                return result;
            }
        }

        // -[NSFileManager URLsForDirectory:inDomains:] is the same question
        // NSSearchPathForDirectoriesInDomains answers, put in URLs, and it reaches
        // the real NSFileManager -- which knows only the host's container. The two
        // have to agree: a guest that saves through the URL and reads back through
        // the path would find nothing it had written.
        if (!stret && strcmp(sel_name, "URLsForDirectory:inDomains:") == 0 &&
            !guest_home_.empty() &&
            classDescendsFrom(receiverNativeClass(), objc_getClass("NSFileManager"))) {
            NSArray<NSURL*>* urls = [(NSFileManager*)receiver
                URLsForDirectory:static_cast<NSSearchPathDirectory>(cpu.r[2])
                       inDomains:static_cast<NSSearchPathDomainMask>(cpu.r[3])];
            NSMutableArray<NSURL*>* mine = [NSMutableArray arrayWithCapacity:urls.count];
            for (NSURL* u in urls) {
                NSString* path = guestContainerPath(u.path);
                [mine addObject:path ? [NSURL fileURLWithPath:path isDirectory:YES] : u];
            }
            ++messages_;
            // Not an owned answer, so not a reference the guest could ever
            // give back; see msgSend.
            returnToGuest(interpreter, handleFor((void*)[[mine copy] autorelease]));
            result.handled = true;
            return result;
        }

        // -[NSFileManager fileExistsAtPath:] asked about the system, on a
        // harness whose system is macOS.
        //
        // This went nowhere near the bridge before: the send reached the real
        // NSFileManager, which answered about the developer's Mac, where
        // /usr/sbin/sshd and /usr/libexec/sftp-server both exist and neither
        // exists on any iPhone. A jailbreak check walks a list of such paths
        // here -- Cydia, WinterBoard, MobileSubstrate, apt -- and two of them
        // answering yes is the whole of its verdict.
        //
        // guestSystemPath is where the reasoning is. It moves nothing the
        // guest was handed and nothing the iOS system volume does not model,
        // so this is the same send with the right root under it.
        if (!stret && (strcmp(sel_name, "fileExistsAtPath:") == 0 ||
                       strcmp(sel_name, "fileExistsAtPath:isDirectory:") == 0) &&
            classDescendsFrom(receiverNativeClass(),
                              objc_getClass("NSFileManager"))) {
            id arg = (__bridge id)objectFor(cpu.r[2]);
            std::string sys;
            if ([arg isKindOfClass:[NSString class]] &&
                guestSystemPath([(NSString*)arg UTF8String], &sys)) {
                NSString* moved = @(sys.c_str());
                BOOL isdir = NO;
                const bool wants_dir =
                    strcmp(sel_name, "fileExistsAtPath:isDirectory:") == 0;
                const BOOL there =
                    wants_dir ? [(NSFileManager*)receiver fileExistsAtPath:moved
                                                              isDirectory:&isdir]
                              : [(NSFileManager*)receiver fileExistsAtPath:moved];
                // The out parameter is a guest BOOL, one byte in its memory,
                // and it is only written when the guest asked for it.
                if (wants_dir && cpu.r[3]) memory_.write<uint8_t>(cpu.r[3], isdir ? 1 : 0);
                ++messages_;
                returnToGuest(interpreter, there ? 1u : 0u);
                result.handled = true;
                return result;
            }
        }

        // -[NSFileManager attributesOfFileSystemForPath:error:] and the 2008
        // spelling of it, asked about /var/mobile.
        //
        // How an app asks what room the device has left before it unpacks
        // what it downloads: the file system of the user's directory, and
        // NSFileSystemFreeSize out of the answer. Every device had
        // /var/mobile, on the data partition. This host has no such
        // directory, the real file manager answered nil, the free size read
        // out of nil was zero, and a guest that waits for room waited for
        // good. deviceDataDirectory says which paths and what answers for
        // them; any other path, and one of these that the host does have, is
        // the same send as ever.
        if (!stret && (strcmp(sel_name, "attributesOfFileSystemForPath:error:") == 0 ||
                       strcmp(sel_name, "fileSystemAttributesAtPath:") == 0) &&
            classDescendsFrom(receiverNativeClass(),
                              objc_getClass("NSFileManager"))) {
            id arg = (__bridge id)objectFor(cpu.r[2]);
            const char* asked =
                [arg isKindOfClass:[NSString class]] ? [(NSString*)arg UTF8String] : nullptr;
            std::string home;
            // The media directory is the guest's own (guestDeviceMediaPath),
            // and is asked about by the name it has here.
            if (asked && (guestDeviceMediaPath(asked, &home) || deviceDataDirectory(asked, &home))) {
                NSDictionary* attributes =
                    [(NSFileManager*)receiver attributesOfFileSystemForPath:@(home.c_str())
                                                                      error:nil];
                if (attributes) {
                    ++messages_;
                    // Not an owned answer; see msgSend.
                    returnToGuest(interpreter, handleFor((void*)attributes));
                    result.handled = true;
                    return result;
                }
            }
        }

        // -[NSFileManager moveItemAtPath:toPath:error:] and its kin, asked to
        // move or remove one of the directories the guest's home is made of.
        //
        // On a device an app's Documents, Library, tmp and bundle were the
        // container's own and the sandbox refused to move, rename or remove
        // them: the call answered NO with NSFileWriteNoPermissionError over
        // EPERM, and the directory was there afterwards. Here each is a link
        // in a home this side made (see setGuestContainer), the real file
        // manager moves a link as readily as anything else, and it did: a
        // store library that moves its old files out of "<Documents>/" on
        // every first run moved the link itself into Library, and the guest
        // had no Documents. Worse, the directory made in its place at the
        // next question stayed in the home for every guest after it.
        //
        // Refused, then, as it was: NO, and the error where one was asked
        // for. What is inside these directories is moved and removed as
        // before. The two selectors of 2008 that take a handler are answered
        // NO without the handler being asked whether to go on. See
        // guestHomeEntry for what counts and for IOS32_HOME_GUARD=0.
        if (!stret && !guest_home_.empty() &&
            (strcmp(sel_name, "moveItemAtPath:toPath:error:") == 0 ||
             strcmp(sel_name, "moveItemAtURL:toURL:error:") == 0 ||
             strcmp(sel_name, "movePath:toPath:handler:") == 0 ||
             strcmp(sel_name, "removeFileAtPath:handler:") == 0 ||
             strcmp(sel_name, "removeItemAtPath:error:") == 0 ||
             strcmp(sel_name, "removeItemAtURL:error:") == 0) &&
            classDescendsFrom(receiverNativeClass(), objc_getClass("NSFileManager"))) {
            const bool moves = sel_name[0] == 'm';
            const bool errs = strstr(sel_name, "error:") != nullptr;
            auto named = [&](uint32_t handle) -> NSString* {
                id arg = (__bridge id)objectFor(handle);
                if ([arg isKindOfClass:[NSURL class]]) return [(NSURL*)arg path];
                return [arg isKindOfClass:[NSString class]] ? (NSString*)arg : nil;
            };
            NSString* refused = nil;
            for (uint32_t handle : {cpu.r[2], moves ? cpu.r[3] : 0u}) {
                NSString* path = handle ? named(handle) : nil;
                if (!refused && path.length &&
                    guestHomeEntry(path.stringByExpandingTildeInPath.fileSystemRepresentation))
                    refused = path;
            }
            if (refused) {
                saidHomeEntryRefused(sel_name, refused.UTF8String);
                // The error is the third argument of a move, on the stack,
                // and the second of a removal.
                const uint32_t out =
                    !errs ? 0u : moves ? memory_.read<uint32_t>(cpu.sp()) : cpu.r[3];
                if (out) {
                    NSError* why = [NSError
                        errorWithDomain:NSCocoaErrorDomain
                                   code:NSFileWriteNoPermissionError
                               userInfo:@{
                                   NSFilePathErrorKey : refused,
                                   NSUnderlyingErrorKey :
                                       [NSError errorWithDomain:NSPOSIXErrorDomain
                                                           code:EPERM
                                                       userInfo:nil],
                               }];
                    memory_.write<uint32_t>(out, handleFor((void*)why));
                }
                ++messages_;
                returnToGuest(interpreter, 0u);
                result.handled = true;
                return result;
            }
        }
    }

    // +[NSData alloc], answered with an allocation of the caller's own
    // rather than the one placeholder Foundation hands every caller. The
    // Foundation of iPhone OS 2 and 3 answered +alloc with the instance
    // and filled it in place, and code of that age drops what the
    // initialiser answers and uses what +alloc gave it; see
    // Ios32DataAllocation and handleBecame. NSData itself and only
    // itself: +[NSMutableData alloc] answers an instance already, and a
    // subclass allocates what it is. Not for a guest that carries Swift,
    // which is handed shells rather than handles and is newer than the
    // habit by years.
    //
    // Outside the block of special cases above, which is entered by selector
    // name: this one is asked by the flag every +alloc already carries.
    if (!stret && !super && (cs.flags & CachedSel::kAllocCall) && !swift_present_ &&
        receiver == (id)objc_getClass("NSData")) {
        if (void* made = newDataAllocation()) {
            ++messages_;
            // The reference is the guest's, and msgSend writes it into
            // the ledger as it does for every +alloc.
            returnToGuest(interpreter, handleFor(made));
            result.handled = true;
            return result;
        }
    }
