// Part of core/src/bridge/libc_bridge.mm: LibcBridge::call: CoreVideo, CoreMedia, VideoToolbox, and the start of ICU's regex.
    // ---- CoreVideo, and the CoreMedia calls that lead to it.
    //
    // What a camera frame arrives as. The buffers themselves stay native --
    // they are IOSurface-backed and owned by the capture pool -- and reach the
    // guest as the tokens the ObjC bridge keeps for the frame in flight; only
    // the pixels are copied, and only to where the guest can read them.
    //
    // So a call a delegate makes of its frame is answered here by hand, or it
    // is not answered for the frame at all. A token is no handle, and the
    // generated table resolves its arguments through the handle table: there
    // the frame is not a token, and the call is refused with nought.
    // CVPixelBufferGetPixelFormatType was, and a game that took nought for its
    // frame's format died in its delegate touching 0. Here: the format, size,
    // planes, rows, data size and extended pixels; the lock, the base
    // addresses and the unlock; and the retain and release by CVPixelBuffer's
    // names and CVBuffer's, counted on the frame as CFRetain and CFRelease of
    // its token are. In case 309, an attachment, and the sample buffer's image
    // buffer, format description and times. What is still the generated
    // table's, and so refused for a frame, is in docs/bridge.md.
    //
    // A token from a frame that has been let go resolves to nothing, and every
    // one of these answers that with zero. That is the honest answer and the
    // one the guest survives; a stale host pointer is neither.
    case 308: {
    // Or a buffer the guest made itself -- CVPixelBufferCreate, a pool --
    // which is an object of the handle table like any other CoreFoundation
    // type. A recorder makes one to append to its movie writer; resolved as
    // the camera's alone, every lock of it failed and no frame was ever
    // appended. Resolved as the generated table resolves a token, so that a
    // word this side never gave out -- an address of the guest's own -- is
    // nothing here, and not an object CoreFoundation is asked the type of.
    auto pixbuf = [&]() -> CVPixelBufferRef {
        const uint32_t word = a.next();
        if (void* cam = objc.cameraPixelBuffer(word)) return (CVPixelBufferRef)cam;
        bool an_object = false;
        void* made = word ? objc.tokenFor(word, &an_object) : nullptr;
        if (made && an_object && CFGetTypeID((CFTypeRef)made) == CVPixelBufferGetTypeID())
            return (CVPixelBufferRef)made;
        return nullptr;
    };
    if (sym == "_CVPixelBufferIsPlanar" || sym == "_CVPixelBufferGetPlaneCount" ||
        sym == "_CVPixelBufferGetWidth" || sym == "_CVPixelBufferGetHeight" ||
        sym == "_CVPixelBufferGetBytesPerRow" || sym == "_CVPixelBufferGetDataSize" ||
        sym == "_CVPixelBufferGetPixelFormatType" || sym == "_CVPixelBufferGetBaseAddress") {
        CVPixelBufferRef pb = pixbuf();
        uint32_t v = 0;
        if (!pb) v = 0;
        else if (sym == "_CVPixelBufferIsPlanar") v = CVPixelBufferIsPlanar(pb) ? 1 : 0;
        else if (sym == "_CVPixelBufferGetPlaneCount") v = CVPixelBufferGetPlaneCount(pb);
        else if (sym == "_CVPixelBufferGetWidth") v = CVPixelBufferGetWidth(pb);
        else if (sym == "_CVPixelBufferGetHeight") v = CVPixelBufferGetHeight(pb);
        else if (sym == "_CVPixelBufferGetBytesPerRow") v = CVPixelBufferGetBytesPerRow(pb);
        else if (sym == "_CVPixelBufferGetDataSize") v = CVPixelBufferGetDataSize(pb);
        // The format the frame is in, which is the one the guest asked its
        // output for: see ObjCBridge::cameraFormatFor for this side's camera.
        else if (sym == "_CVPixelBufferGetPixelFormatType") v = CVPixelBufferGetPixelFormatType(pb);
        // Plane 0, which for a buffer with no planes is the whole of it.
        // CoreVideo answers a planar buffer here with its plane-info struct or
        // with nothing at all, and neither is something a guest can do
        // arithmetic on; one that means to read a planar buffer asks IsPlanar
        // first, as this one does.
        else if (!pixel_planes_.empty()) v = pixel_mirror_ + pixel_planes_[0];
        ret32(cpu, v);
        return true;
    }
    // The plane-indexed half. Answered from the same buffer rather than
    // refused for a buffer with no planes, because that is what CoreVideo
    // does: plane 0 of one of those is the buffer.
    if (sym == "_CVPixelBufferGetWidthOfPlane" ||
        sym == "_CVPixelBufferGetHeightOfPlane" ||
        sym == "_CVPixelBufferGetBytesPerRowOfPlane" ||
        sym == "_CVPixelBufferGetBaseAddressOfPlane") {
        CVPixelBufferRef pb = pixbuf();
        size_t plane = a.next();
        uint32_t v = 0;
        if (!pb) v = 0;
        else if (sym == "_CVPixelBufferGetWidthOfPlane") {
            v = CVPixelBufferGetWidthOfPlane(pb, plane);
        } else if (sym == "_CVPixelBufferGetHeightOfPlane") {
            v = CVPixelBufferGetHeightOfPlane(pb, plane);
        } else if (sym == "_CVPixelBufferGetBytesPerRowOfPlane") {
            v = CVPixelBufferGetBytesPerRowOfPlane(pb, plane);
        } else if (plane < pixel_planes_.size()) {
            v = pixel_mirror_ + pixel_planes_[plane];
        }
        ret32(cpu, v);
        return true;
    }
    // The columns and rows a buffer keeps beyond its picture: four size_t
    // out-parameters, a word each in the guest, any of them null. A camera's
    // frame keeps none, and a buffer that is nothing keeps none either.
    if (sym == "_CVPixelBufferGetExtendedPixels") {
        CVPixelBufferRef pb = pixbuf();
        size_t edge[4] = {0, 0, 0, 0};
        if (pb) CVPixelBufferGetExtendedPixels(pb, &edge[0], &edge[1], &edge[2], &edge[3]);
        for (size_t e : edge) {
            const uint32_t at = a.next();
            if (at && range(at, 4)) memory.write<uint32_t>(at, static_cast<uint32_t>(e));
        }
        return true;
    }
    // A retain and a release, by either family's name. Of a frame's token they
    // are counted on the frame, as CFRetain and CFRelease of it are (see
    // ObjCBridge::cameraTokenRef): a delegate that keeps the pixel buffer past
    // its callback with CVPixelBufferRetain reads, after it, a frame let go of
    // when the callback returned -- and the retain it reached in the generated
    // table was refused and answered nought for the buffer it was to keep. A
    // retain answers its argument, the token. Anything else is what the
    // generated table made of it: a token this side gave out, of a pixel
    // buffer's type, retained or released and a retain answered with its
    // handle; a word that is none, or another kind of object, is refused and
    // nothing is counted.
    if (sym == "_CVPixelBufferRetain" || sym == "_CVBufferRetain" ||
        sym == "_CVPixelBufferRelease" || sym == "_CVBufferRelease") {
        const uint32_t word = a.next();
        const bool retain = sym == "_CVPixelBufferRetain" || sym == "_CVBufferRetain";
        if (objc.cameraTokenRef(word, retain)) {
            if (retain) ret32(cpu, word);
            return true;
        }
        bool an_object = false;
        void* p = word ? objc.tokenFor(word, &an_object) : nullptr;
        if (p && an_object && CFGetTypeID((CFTypeRef)p) != CVPixelBufferGetTypeID()) {
            objc.noteWrongKindToken(sym.c_str(), 1, word, p);
            p = nullptr;
        } else if (word && (!p || !an_object)) {
            objc.noteRefusedToken(sym.c_str(), 1, word);
            p = nullptr;
        }
        if (retain) {
            if (p) CVBufferRetain((CVBufferRef)p);
            ret32(cpu, p ? objc.handleFor(p) : 0);
        } else if (p) {
            CVBufferRelease((CVBufferRef)p);
        }
        return true;
    }
    if (sym == "_CVPixelBufferUnlockBaseAddress") {
        CVPixelBufferRef pb = pixbuf();
        const uint32_t flags = a.next();
        if (pb) {
            // What the guest wrote into the copy goes back into the buffer when
            // it locked for writing -- a buffer of its own, which it fills to
            // hand on, not the camera's, which it only reads.
            if (pixel_mirrored_ == pb && pixel_lock_depth_ == 1 && pixel_writable_ &&
                !(flags & kCVPixelBufferLock_ReadOnly)) {
                for (size_t i = 0; i < pixel_spans_.size(); ++i) {
                    void* base = pixel_spans_[i].first;
                    const uint32_t n = pixel_spans_[i].second;
                    if (base && n && range(pixel_mirror_ + pixel_planes_[i], n))
                        memcpy(base, host(pixel_mirror_ + pixel_planes_[i]), n);
                }
            }
            const CVPixelBufferLockFlags held =
                pixel_mirrored_ == pb && pixel_writable_ ? 0 : kCVPixelBufferLock_ReadOnly;
            if (pixel_lock_depth_ && --pixel_lock_depth_ == 0) {
                pixel_mirrored_ = nullptr;
                pixel_writable_ = false;
                pixel_spans_.clear();
            }
            CVPixelBufferUnlockBaseAddress(pb, held);
        }
        ret32(cpu, kCVReturnSuccess);
        return true;
    }
    // The lock, which is where the pixels are copied.
    if (sym == "_CVPixelBufferLockBaseAddress") {
        const uint32_t word = cpu.r[0];
        CVPixelBufferRef pb = pixbuf();
        const uint32_t flags = a.next();
        // Read-only for the camera's frame whatever the guest asked for: the
        // buffer belongs to the capture pool and what the guest writes goes
        // into a copy either way, so a write lock would only cost the surface
        // its cached contents. A buffer of the guest's own is locked the way
        // it asked, and a write lock's copy goes back in at the unlock.
        const bool writable = !(flags & kCVPixelBufferLock_ReadOnly) &&
                              !objc.cameraPixelBuffer(word);
        const bool nested = pixel_mirrored_ == pb && pixel_lock_depth_;
        // Before the copy: a buffer a texture cache handed out as a texture
        // holds what was drawn into that texture, which lives in GL.
        if (pb && !nested) ios32::cachePixelBufferWillBeRead(pb);
        const bool lock_writable = nested ? pixel_writable_ : writable;
        CVReturn rc = pb ? CVPixelBufferLockBaseAddress(
                               pb, lock_writable ? 0 : kCVPixelBufferLock_ReadOnly)
                         : kCVReturnInvalidPixelBufferAttributes;
        if (rc != kCVReturnSuccess) {
            ret32(cpu, static_cast<uint32_t>(rc));
            return true;
        }
        // A recursive lock re-uses the copy the outer one made: the buffer
        // cannot have changed underneath it, and the copy is the whole cost of
        // this path.
        if (pixel_mirrored_ == pb && pixel_lock_depth_) {
            ++pixel_lock_depth_;
            ret32(cpu, kCVReturnSuccess);
            return true;
        }
        const size_t planes = CVPixelBufferGetPlaneCount(pb);
        std::vector<uint32_t> offsets;
        std::vector<std::pair<const void*, uint32_t>> spans;
        uint32_t total = 0;
        for (size_t i = 0; i < (planes ? planes : 1); ++i) {
            const void* base = planes ? CVPixelBufferGetBaseAddressOfPlane(pb, i)
                                      : CVPixelBufferGetBaseAddress(pb);
            uint32_t rows = static_cast<uint32_t>(
                planes ? CVPixelBufferGetHeightOfPlane(pb, i) : CVPixelBufferGetHeight(pb));
            uint32_t pitch = static_cast<uint32_t>(
                planes ? CVPixelBufferGetBytesPerRowOfPlane(pb, i)
                       : CVPixelBufferGetBytesPerRow(pb));
            offsets.push_back(total);
            spans.emplace_back(base, base ? rows * pitch : 0);
            total += rows * pitch;
        }
        // The guest is entitled to read GetDataSize bytes from the base
        // address, and CoreVideo's answer can be larger than the rows are --
        // padding after the last of them, or a plane-info header in front of
        // the first. Room for it costs nothing; a guest reading off the end of
        // the mirror costs the host.
        uint32_t want = std::max<uint32_t>(
            total, static_cast<uint32_t>(CVPixelBufferGetDataSize(pb)));
        if (want > pixel_mirror_size_) {
            // The old block is not freed: it is still the address a guest that
            // has not asked again is holding.
            uint32_t addr = heap_.alloc(want);
            if (!addr) {
                CVPixelBufferUnlockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
                ret32(cpu, static_cast<uint32_t>(kCVReturnAllocationFailed));
                return true;
            }
            NSLog(@"ios32: pixel mirror is %u bytes at %#x (%zu plane%s)", want, addr,
                  planes, planes == 1 ? "" : "s");
            pixel_mirror_ = addr;
            pixel_mirror_size_ = want;
        }
        for (size_t i = 0; i < spans.size(); ++i) {
            if (!spans[i].first || !spans[i].second) continue;
            if (!range(pixel_mirror_ + offsets[i], spans[i].second)) {
                return bail(sym.c_str());
            }
            memcpy(host(pixel_mirror_ + offsets[i]), spans[i].first, spans[i].second);
            pixel_bytes_copied_ += spans[i].second;
        }
        pixel_planes_ = offsets;
        pixel_spans_.clear();
        for (const auto& sp : spans) pixel_spans_.emplace_back(const_cast<void*>(sp.first), sp.second);
        pixel_mirrored_ = pb;
        pixel_writable_ = writable;
        pixel_lock_depth_ = 1;
        ++pixel_copies_;
        ret32(cpu, kCVReturnSuccess);
        return true;
    }
    }  // and on into case 309
    case 309: {
    // ---- CoreMedia and CoreVideo calls whose arguments are structs
    //
    // A buffer is either the camera's frame in flight, by the token pair the
    // ObjC bridge keeps for it, or an object of the handle table.
    auto mediaObject = [&](uint32_t t) -> void* {
        if (void* p = objc.cameraSampleBuffer(t)) return p;
        if (void* p = objc.cameraPixelBuffer(t)) return p;
        return objc.objectFor(t);
    };
    // The allocator a CoreMedia or CoreVideo creation makes its object with,
    // as this host is to be handed it: the default one, whatever the guest
    // named, but for kCFAllocatorNull -- which allocates nothing, so that
    // the creation fails with the framework's own word for that, as it does
    // on a device, and leaves its out-parameter null.
    auto structureAllocator = [&](uint32_t word) -> CFAllocatorRef {
        return objc.isNullAllocator(word) ? kCFAllocatorNull : kCFAllocatorDefault;
    };
    if (sym == "_CVBufferGetAttachment") {
        // The mode comes back as a 32-bit enum; the value is a Get, so the
        // guest takes no reference.
        auto buffer = (CVBufferRef)mediaObject(a.next());
        auto key = (CFStringRef)objc.objectFor(a.next());
        const uint32_t mode_at = a.next();
        CVAttachmentMode mode = kCVAttachmentMode_ShouldNotPropagate;
        CFTypeRef v = buffer && key ? CVBufferGetAttachment(buffer, key, &mode) : nullptr;
        if (mode_at && range(mode_at, 4)) memory.write<uint32_t>(mode_at, static_cast<uint32_t>(mode));
        ret32(cpu, v ? objc.handleFor((void*)v) : 0);
        return true;
    }
    if (sym == "_CMAudioFormatDescriptionGetStreamBasicDescription" ||
        sym == "_CMAudioFormatDescriptionGetChannelLayout" ||
        sym == "_CMAudioFormatDescriptionGetRichestDecodableFormat" ||
        sym == "_CMAudioFormatDescriptionGetMostCompatibleFormat" ||
        sym == "_CMAudioFormatDescriptionGetFormatList") {
        // Pointers into the description, which the guest reads and never
        // frees: copied once per description into a cell of this side's.
        // An AudioStreamBasicDescription is a Float64 and UInt32s and an
        // AudioChannelLayout UInt32s and Float32s, the same bytes on both
        // sides -- and an AudioFormatListItem is one of the first and a
        // UInt32 tag, padded to forty-eight on both, which the format list
        // is an array of. Unity's video player asks for the richest one.
        static_assert(sizeof(AudioFormatListItem) == 48, "the guest's AudioFormatListItem");
        const bool layout = sym == "_CMAudioFormatDescriptionGetChannelLayout";
        const bool list = sym == "_CMAudioFormatDescriptionGetFormatList";
        const bool item = sym == "_CMAudioFormatDescriptionGetRichestDecodableFormat" ||
                          sym == "_CMAudioFormatDescriptionGetMostCompatibleFormat";
        auto desc = (CMAudioFormatDescriptionRef)objc.objectFor(a.next());
        const uint32_t size_at = layout || list ? a.next() : 0;
        const void* src = nullptr;
        size_t n = 0;
        if (desc && layout) {
            src = CMAudioFormatDescriptionGetChannelLayout(desc, &n);
        } else if (desc && list) {
            src = CMAudioFormatDescriptionGetFormatList(desc, &n);
        } else if (desc && item) {
            src = sym == "_CMAudioFormatDescriptionGetRichestDecodableFormat"
                      ? CMAudioFormatDescriptionGetRichestDecodableFormat(desc)
                      : CMAudioFormatDescriptionGetMostCompatibleFormat(desc);
            n = src ? sizeof(AudioFormatListItem) : 0;
        } else if (desc) {
            src = CMAudioFormatDescriptionGetStreamBasicDescription(desc);
            n = src ? sizeof(AudioStreamBasicDescription) : 0;
        }
        if (size_at && range(size_at, 4)) memory.write<uint32_t>(size_at, static_cast<uint32_t>(n));
        uint32_t at = 0;
        if (src && n) {
            const std::string key = std::string(layout ? "cm layout " : list ? "cm list "
                                                : item ? sym.c_str() : "cm asbd ") +
                                    std::to_string(reinterpret_cast<uintptr_t>(desc));
            uint32_t& cellv = libc_text_cells_[key];
            if (!cellv && (cellv = heap_.alloc(static_cast<uint32_t>(n)))) {}
            if (cellv) memcpy(memory.host(cellv), src, n);
            at = cellv;
        }
        ret32(cpu, at);
        return true;
    }
    // CoreVideo's host clock, which is mach_absolute_time and its rate: the
    // timebase the display link's timestamps are in. A game times its frames by
    // it.
    if (sym == "_CVGetCurrentHostTime") {
        ret64(cpu, mach_absolute_time());
        return true;
    }
    if (sym == "_CVGetHostClockFrequency") {
        mach_timebase_info_data_t tb{};
        mach_timebase_info(&tb);
        const double hz = tb.numer ? 1e9 * tb.denom / tb.numer : 1e9;
        uint64_t bits;
        memcpy(&bits, &hz, 8);
        ret64(cpu, bits);
        return true;
    }
    if (sym == "_CVGetHostClockMinimumTimeDelta") {
        ret32(cpu, 1);
        return true;
    }
    // An audio processing tap, which would have this side's audio thread
    // enter five guest callbacks per buffer -- init, prepare, process,
    // unprepare, finalize -- with an AudioBufferList laid out for the host.
    // Not made: the create fails with paramErr and leaves no tap, which a
    // caller hears as "this mix has no tap" and plays the item without one.
    // Unity's video player attaches one to read a movie's audio. The two calls
    // only a tap's own callbacks make are answered for the tap that does not
    // exist.
    if (sym == "_MTAudioProcessingTapCreate") {
        a.next();  // allocator
        a.next();  // callbacks
        a.next();  // flags
        const uint32_t out = a.next();
        if (out && range(out, 4)) memory.write<uint32_t>(out, 0);
        ret32(cpu, static_cast<uint32_t>(-50));  // paramErr
        return true;
    }
    if (sym == "_MTAudioProcessingTapGetStorage") {
        ret32(cpu, 0);
        return true;
    }
    if (sym == "_MTAudioProcessingTapGetSourceAudio") {
        ret32(cpu, static_cast<uint32_t>(-50));
        return true;
    }
    // A CMSampleTimingInfo is three CMTimes, each an int64, an int32, a
    // uint32 and an int64 -- twenty-four bytes with no padding on either
    // side -- so arrays of them go across as they are.
    if (sym == "_CMSampleBufferGetSampleTimingInfo") {
        auto sb = (CMSampleBufferRef)mediaObject(a.next());
        const int32_t index = static_cast<int32_t>(a.next());
        const uint32_t out = a.next();
        CMSampleTimingInfo info = {kCMTimeInvalid, kCMTimeInvalid, kCMTimeInvalid};
        const OSStatus st = sb ? CMSampleBufferGetSampleTimingInfo(sb, index, &info) : kCMSampleBufferError_InvalidSampleData;
        static_assert(sizeof info == 72, "three CMTimes, as on the guest");
        if (out && range(out, 72)) memory.writeBytes(out, &info, 72);
        ret32(cpu, static_cast<uint32_t>(st));
        return true;
    }
    // The whole array, which a caller sizes with a first call: the count is a
    // CMItemCount, a word here, both ways. The output timing is the same.
    if (sym == "_CMSampleBufferGetSampleTimingInfoArray" || sym == "_CMSampleBufferGetOutputSampleTimingInfoArray") {
        auto sb = (CMSampleBufferRef)mediaObject(a.next());
        const int32_t room = static_cast<int32_t>(a.next());
        const uint32_t out = a.next(), needed_at = a.next();
        if (room < 0 || room > (1 << 16) || (room && out && !range(out, 72ull * room)))
            return failWith(EINVAL, static_cast<uint32_t>(kCMSampleBufferError_ArrayTooSmall));
        std::vector<CMSampleTimingInfo> each(static_cast<size_t>(room));
        CMItemCount needed = 0;
        auto get = sym == "_CMSampleBufferGetSampleTimingInfoArray" ? CMSampleBufferGetSampleTimingInfoArray
                                                                    : CMSampleBufferGetOutputSampleTimingInfoArray;
        const OSStatus st = sb ? get(sb, room, out && room ? each.data() : nullptr, &needed)
                               : kCMSampleBufferError_InvalidSampleData;
        if (st == noErr && out && room)
            memory.writeBytes(out, each.data(), 72ull * std::min<CMItemCount>(room, needed));
        if (needed_at && range(needed_at, 4)) memory.write<int32_t>(needed_at, static_cast<int32_t>(needed));
        ret32(cpu, static_cast<uint32_t>(st));
        return true;
    }
    // A description made from the guest's own structs, which are the same
    // bytes on both sides; the cookie is bytes, the extensions a dictionary.
    if (sym == "_CMAudioFormatDescriptionCreate") {
        CFAllocatorRef structure = structureAllocator(a.next());
        const uint32_t asbd_at = a.next(), layout_size = a.next(), layout_at = a.next();
        const uint32_t cookie_size = a.next(), cookie_at = a.next();
        auto extensions = (CFDictionaryRef)objc.objectFor(a.next());
        const uint32_t out = a.next();
        if (!range(asbd_at, sizeof(AudioStreamBasicDescription)) ||
            (layout_size && !range(layout_at, layout_size)) || (cookie_size && !range(cookie_at, cookie_size)))
            return failWith(EINVAL, static_cast<uint32_t>(kCMFormatDescriptionError_InvalidParameter));
        CMAudioFormatDescriptionRef made = nullptr;
        const OSStatus st = CMAudioFormatDescriptionCreate(
            structure, reinterpret_cast<const AudioStreamBasicDescription*>(memory.host(asbd_at)),
            layout_size, layout_size ? reinterpret_cast<const AudioChannelLayout*>(memory.host(layout_at)) : nullptr,
            cookie_size, cookie_size ? memory.host(cookie_at) : nullptr, extensions, &made);
        if (out && range(out, 4)) memory.write<uint32_t>(out, made ? objc.handleFor((void*)made) : 0);
        ret32(cpu, static_cast<uint32_t>(st));
        return true;
    }
    // The audio in a sample buffer as an AudioBufferList the guest reads. The
    // guest's list is four bytes and then twelve per buffer -- two UInt32s and
    // a pointer -- against sixteen here, and every mData has to be a guest
    // address: so the bytes are copied into a block of the guest's heap. That
    // block is kept until eight more lists have been asked for, which is room
    // for a decoder that holds a few at once; the block buffer the guest is
    // handed is CoreMedia's own, for it to release.
    if (sym == "_CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer") {
        auto sb = (CMSampleBufferRef)mediaObject(a.next());
        const uint32_t needed_at = a.next(), list_at = a.next(), list_size = a.next();
        a.next();
        a.next();
        const uint32_t flags = a.next(), block_out = a.next();
        if (!sb) return failWith(EINVAL, static_cast<uint32_t>(kCMSampleBufferError_RequiredParameterMissing));
        size_t host_size = 0;
        OSStatus st = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sb, &host_size, nullptr, 0, nullptr, nullptr, flags, nullptr);
        const size_t buffers =
            host_size > offsetof(AudioBufferList, mBuffers)
                ? (host_size - offsetof(AudioBufferList, mBuffers)) / sizeof(AudioBuffer)
                : 0;
        const uint32_t guest_size = 4 + 12 * static_cast<uint32_t>(buffers);
        if (needed_at && range(needed_at, 4)) memory.write<uint32_t>(needed_at, guest_size);
        if (!list_at) {
            ret32(cpu, static_cast<uint32_t>(st));
            return true;
        }
        if (list_size < guest_size || !range(list_at, guest_size)) {
            ret32(cpu, static_cast<uint32_t>(kCMSampleBufferError_ArrayTooSmall));
            return true;
        }
        std::vector<uint8_t> host_list(std::max(host_size, sizeof(AudioBufferList)));
        auto* list = reinterpret_cast<AudioBufferList*>(host_list.data());
        CMBlockBufferRef block = nullptr;
        st = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sb, nullptr, list, host_list.size(), kCFAllocatorDefault, kCFAllocatorDefault, flags, &block);
        if (st != noErr) {
            ret32(cpu, static_cast<uint32_t>(st));
            return true;
        }
        uint64_t total = 0;
        for (UInt32 i = 0; i < list->mNumberBuffers; ++i) total += list->mBuffers[i].mDataByteSize;
        uint32_t copy = total && total < (256u << 20) ? heap_.alloc(static_cast<uint32_t>(total)) : 0;
        if (total && !copy) {
            if (block) CFRelease(block);
            ret32(cpu, static_cast<uint32_t>(kCMSampleBufferError_AllocationFailed));
            return true;
        }
        uint32_t& slot = cm_audio_copies_[cm_audio_next_++ % cm_audio_copies_.size()];
        if (slot) heap_.free(slot);
        slot = copy;
        memory.write<uint32_t>(list_at, list->mNumberBuffers);
        uint32_t at = copy;
        for (UInt32 i = 0; i < list->mNumberBuffers; ++i) {
            const AudioBuffer& b = list->mBuffers[i];
            const uint32_t entry = list_at + 4 + 12 * i;
            memory.write<uint32_t>(entry, b.mNumberChannels);
            memory.write<uint32_t>(entry + 4, b.mDataByteSize);
            memory.write<uint32_t>(entry + 8, b.mData && b.mDataByteSize ? at : 0);
            if (b.mData && b.mDataByteSize) {
                memory.writeBytes(at, b.mData, b.mDataByteSize);
                at += b.mDataByteSize;
            }
        }
        if (block_out && range(block_out, 4)) memory.write<uint32_t>(block_out, block ? objc.handleFor((void*)block) : 0);
        else if (block) CFRelease(block);
        ret32(cpu, static_cast<uint32_t>(st));
        return true;
    }
    // The other way: the guest's list, its pointers resolved to the bytes
    // they name, copied by CoreMedia into a block buffer of its own.
    if (sym == "_CMSampleBufferSetDataBufferFromAudioBufferList") {
        auto sb = (CMSampleBufferRef)mediaObject(a.next());
        a.next();
        a.next();
        const uint32_t flags = a.next(), list_at = a.next();
        const uint32_t n = range(list_at, 4) ? memory.read<uint32_t>(list_at) : 0;
        if (!sb || !n || n > 64 || !range(list_at, 4 + 12ull * n))
            return failWith(EINVAL, static_cast<uint32_t>(kCMSampleBufferError_RequiredParameterMissing));
        std::vector<uint8_t> host_list(offsetof(AudioBufferList, mBuffers) + sizeof(AudioBuffer) * n);
        auto* list = reinterpret_cast<AudioBufferList*>(host_list.data());
        list->mNumberBuffers = n;
        for (uint32_t i = 0; i < n; ++i) {
            const uint32_t entry = list_at + 4 + 12 * i;
            const uint32_t size = memory.read<uint32_t>(entry + 4), data = memory.read<uint32_t>(entry + 8);
            if (size && !range(data, size))
                return failWith(EINVAL, static_cast<uint32_t>(kCMSampleBufferError_RequiredParameterMissing));
            list->mBuffers[i].mNumberChannels = memory.read<uint32_t>(entry);
            list->mBuffers[i].mDataByteSize = size;
            list->mBuffers[i].mData = size ? memory.host(data) : nullptr;
        }
        ret32(cpu, static_cast<uint32_t>(CMSampleBufferSetDataBufferFromAudioBufferList(
                       sb, kCFAllocatorDefault, kCFAllocatorDefault, flags, list)));
        return true;
    }
    // A sample buffer around a picture: (allocator, image, ready, callback,
    // refcon, format, timing, out). The callback is refused the way
    // CMSampleBufferCreate refuses one, by making the buffer ready.
    if (sym == "_CMSampleBufferCreateForImageBuffer") {
        CFAllocatorRef structure = structureAllocator(a.next());
        auto image = (CVImageBufferRef)mediaObject(a.next());
        a.next();
        a.next();
        a.next();
        auto format = (CMVideoFormatDescriptionRef)objc.objectFor(a.next());
        const uint32_t timing = a.next(), out = a.next();
        if (!image || !format || !range(timing, 72))
            return failWith(EINVAL, static_cast<uint32_t>(kCMSampleBufferError_RequiredParameterMissing));
        CMSampleBufferRef made = nullptr;
        const OSStatus st = CMSampleBufferCreateForImageBuffer(
            structure, image, true, nullptr, nullptr, format,
            reinterpret_cast<const CMSampleTimingInfo*>(memory.host(timing)), &made);
        if (out && range(out, 4)) memory.write<uint32_t>(out, made ? objc.handleFor((void*)made) : 0);
        ret32(cpu, static_cast<uint32_t>(st));
        return true;
    }
    // A buffer queue's callbacks are a struct of function pointers. The two
    // CoreMedia publishes are answered with a cell each that stands for them,
    // and a queue made with one of those is made with the real ones; a
    // guest's own table is guest code CoreMedia would call on its own
    // threads, and is refused.
    if (sym == "_CMBufferQueueGetCallbacksForUnsortedSampleBuffers" ||
        sym == "_CMBufferQueueGetCallbacksForSampleBuffersSortedByOutputPTS") {
        uint32_t& cellv = libc_text_cells_[sym.c_str()];
        if (!cellv && (cellv = heap_.alloc(32))) memset(memory.host(cellv), 0, 32);
        ret32(cpu, cellv);
        return true;
    }
    if (sym == "_CMBufferQueueCreate") {
        CFAllocatorRef structure = structureAllocator(a.next());
        const int32_t capacity = static_cast<int32_t>(a.next());
        const uint32_t callbacks = a.next(), out = a.next();
        const CMBufferCallbacks* host = nullptr;
        if (callbacks && callbacks == libc_text_cells_["_CMBufferQueueGetCallbacksForUnsortedSampleBuffers"])
            host = CMBufferQueueGetCallbacksForUnsortedSampleBuffers();
        else if (callbacks && callbacks == libc_text_cells_["_CMBufferQueueGetCallbacksForSampleBuffersSortedByOutputPTS"])
            host = CMBufferQueueGetCallbacksForSampleBuffersSortedByOutputPTS();
        if (!host) {
            if (out && range(out, 4)) memory.write<uint32_t>(out, 0);
            ret32(cpu, static_cast<uint32_t>(kCMBufferQueueError_RequiredParameterMissing));
            return true;
        }
        CMBufferQueueRef made = nullptr;
        const OSStatus st = CMBufferQueueCreate(structure, capacity, host, &made);
        if (out && range(out, 4)) memory.write<uint32_t>(out, made ? objc.handleFor((void*)made) : 0);
        ret32(cpu, static_cast<uint32_t>(st));
        return true;
    }
    // A block buffer: (allocator, memory, length, block allocator, custom
    // source, offset, data length, flags, out). The guest's memory is used
    // where it lies only when the block allocator is kCFAllocatorNull, which
    // says nobody will free it; otherwise CoreMedia would free a guest
    // address with a host allocator, so the bytes are copied into a block of
    // CoreMedia's own. A custom source is guest code, and is not used.
    //
    // The guest's kCFAllocatorNull is a handle for the host's -- see
    // ObjCBridge::allocatorConstant -- which is what makes the comparison one
    // that can be true. With no block of the guest's, the null allocator is
    // CoreMedia's to refuse: there is nothing to allocate one with.
    if (sym == "_CMBlockBufferCreateWithMemoryBlock") {
        CFAllocatorRef structure = structureAllocator(a.next());
        const uint32_t block = a.next(), length = a.next();
        const bool lent = objc.isNullAllocator(a.next());
        a.next();
        const uint32_t offset = a.next(), data_len = a.next(), flags = a.next(), out = a.next();
        CMBlockBufferRef made = nullptr;
        OSStatus st;
        if (block && lent) {
            if (!range(block, length)) return failWith(EFAULT, static_cast<uint32_t>(kCMBlockBufferBadPointerParameterErr));
            st = CMBlockBufferCreateWithMemoryBlock(structure, memory.host(block), length, kCFAllocatorNull, nullptr,
                                                    offset, data_len, flags, &made);
        } else if (lent) {
            st = CMBlockBufferCreateWithMemoryBlock(structure, nullptr, length, kCFAllocatorNull, nullptr, offset, data_len,
                                                    flags, &made);
        } else {
            st = CMBlockBufferCreateWithMemoryBlock(structure, nullptr, length, kCFAllocatorDefault, nullptr, offset,
                                                    data_len, flags | kCMBlockBufferAssureMemoryNowFlag, &made);
            if (st == noErr && made && block && range(block, length) && length > offset)
                CMBlockBufferReplaceDataBytes(memory.host(block + offset), made, 0, std::min(data_len, length - offset));
        }
        if (out && range(out, 4)) memory.write<uint32_t>(out, made ? objc.handleFor((void*)made) : 0);
        ret32(cpu, static_cast<uint32_t>(st));
        return true;
    }
    // An H.264 parameter set, a pointer into the description: mirrored into
    // a cell per description and index, the lengths size_t words.
    if (sym == "_CMVideoFormatDescriptionGetH264ParameterSetAtIndex") {
        auto desc = (CMFormatDescriptionRef)objc.objectFor(a.next());
        const uint32_t index = a.next(), ptr_out = a.next(), size_out = a.next(), count_out = a.next(), nal_out = a.next();
        const uint8_t* set = nullptr;
        size_t size = 0, count = 0;
        int nal = 0;
        const OSStatus st = desc ? CMVideoFormatDescriptionGetH264ParameterSetAtIndex(desc, index, ptr_out ? &set : nullptr,
                                                                                    &size, &count, &nal)
                                 : kCMFormatDescriptionError_InvalidParameter;
        uint32_t at = 0;
        if (set && size) {
            const std::string key = "\1h264 " + std::to_string(reinterpret_cast<uintptr_t>(desc)) + " " + std::to_string(index);
            uint32_t& cellv = libc_text_cells_[key];
            if (!cellv) cellv = heap_.alloc(static_cast<uint32_t>(size));
            if (cellv) memcpy(memory.host(cellv), set, size);
            at = cellv;
        }
        if (ptr_out && range(ptr_out, 4)) memory.write<uint32_t>(ptr_out, at);
        if (size_out && range(size_out, 4)) memory.write<uint32_t>(size_out, static_cast<uint32_t>(size));
        if (count_out && range(count_out, 4)) memory.write<uint32_t>(count_out, static_cast<uint32_t>(count));
        if (nal_out && range(nal_out, 4)) memory.write<int32_t>(nal_out, nal);
        ret32(cpu, static_cast<uint32_t>(st));
        return true;
    }
    // ---- VideoToolbox, opened rather than linked
    if (sym == "_VTCompressionSessionCreate" || sym == "_VTCompressionSessionEncodeFrame" ||
        sym == "_VTCompressionSessionCompleteFrames" || sym == "_VTCompressionSessionGetPixelBufferPool" ||
        sym == "_VTCompressionSessionPrepareToEncodeFrames" || sym == "_VTSessionSetProperty" ||
        sym == "_VTSessionCopyProperty" || sym == "_VTDecompressionSessionDecodeFrame" ||
        sym == "_VTDecompressionSessionWaitForAsynchronousFrames") {
        static void* vt = dlopen("/System/Library/Frameworks/VideoToolbox.framework/VideoToolbox", RTLD_LAZY);
        auto entry = [&](const char* name) { return vt ? dlsym(vt, name) : nullptr; };
#define IOS32_VT(name) static auto name##_fn = reinterpret_cast<decltype(&name)>(entry(#name))
        auto cmtime = [&]() {
            CMTime t;
            const uint64_t value = a.next64();
            t.value = static_cast<CMTimeValue>(value);
            t.timescale = static_cast<CMTimeScale>(a.next());
            t.flags = static_cast<CMTimeFlags>(a.next());
            t.epoch = static_cast<CMTimeEpoch>(a.next64());
            return t;
        };
        auto encoderOf = [&](void* session) -> VtEncoder* {
            for (VtEncoder& e : vt_encoders_)
                if (e.session == session) return &e;
            return nullptr;
        };
        // What the encoder made since the guest last called in, handed to
        // its callback: (refcon, frame refcon, status, flags, sample).
        auto deliver = [&](VtEncoder* e) {
            std::vector<VtEncoder::Out> out;
            {
                std::lock_guard<std::mutex> g(e->lock);
                out.swap(e->pending);
            }
            for (const VtEncoder::Out& o : out) {
                std::string why;
                if (e->fn && !objc.callGuestPointer(e->fn,
                                             {e->refcon, o.frame_refcon, static_cast<uint32_t>(o.status), o.flags,
                                              o.sample ? objc.handleFor(o.sample) : 0u},
                                             {}, nullptr, &why))
                    NSLog(@"ios32: a compression session's output callback did not run: %s", why.c_str());
                if (o.sample) CFRelease(o.sample);
            }
        };
        if (sym == "_VTCompressionSessionCreate") {
            // (allocator, width, height, codec, encoder spec, source
            // attributes, compressed-data allocator, callback, refcon, out)
            IOS32_VT(VTCompressionSessionCreate);
            a.next();
            const int32_t w = static_cast<int32_t>(a.next()), h = static_cast<int32_t>(a.next());
            const uint32_t codec = a.next();
            auto spec = (CFDictionaryRef)objc.objectFor(a.next());
            auto attrs = (CFDictionaryRef)objc.objectFor(a.next());
            a.next();
            const uint32_t fn = a.next(), refcon = a.next(), out = a.next();
            vt_encoders_.emplace_back();
            VtEncoder* e = &vt_encoders_.back();
            e->fn = fn;
            e->refcon = refcon;
            VTCompressionSessionRef session = nullptr;
            const OSStatus st = VTCompressionSessionCreate_fn
                                    ? VTCompressionSessionCreate_fn(
                                          kCFAllocatorDefault, w, h, codec, spec, attrs, kCFAllocatorDefault,
                                          [](void* outRef, void* frameRef, OSStatus status, VTEncodeInfoFlags flags,
                                             CMSampleBufferRef sample) {
                                              auto* e = static_cast<VtEncoder*>(outRef);
                                              std::lock_guard<std::mutex> g(e->lock);
                                              e->pending.push_back({static_cast<uint32_t>(reinterpret_cast<uintptr_t>(frameRef)),
                                                                    status, flags, sample ? (void*)CFRetain(sample) : nullptr});
                                          },
                                          e, &session)
                                    : kVTCouldNotFindVideoEncoderErr;
            e->session = session;
            if (out && range(out, 4)) memory.write<uint32_t>(out, session ? objc.handleFor((void*)session) : 0);
            ret32(cpu, static_cast<uint32_t>(st));
            return true;
        }
        void* session = objc.objectFor(a.next());
        if (sym == "_VTCompressionSessionEncodeFrame") {
            // (session, image, pts, duration, properties, frame refcon,
            // &flags): each CMTime six words. The frame is completed at once,
            // so its output is the guest's before the call returns.
            IOS32_VT(VTCompressionSessionEncodeFrame);
            IOS32_VT(VTCompressionSessionCompleteFrames);
            auto image = (CVImageBufferRef)objc.objectFor(a.next());
            const CMTime pts = cmtime(), duration = cmtime();
            auto props = (CFDictionaryRef)objc.objectFor(a.next());
            const uint32_t frame_refcon = a.next(), flags_out = a.next();
            VtEncoder* e = encoderOf(session);
            VTEncodeInfoFlags flags = 0;
            OSStatus st = kVTInvalidSessionErr;
            if (e && image && VTCompressionSessionEncodeFrame_fn) {
                st = VTCompressionSessionEncodeFrame_fn(static_cast<VTCompressionSessionRef>(session), image, pts, duration, props,
                                                        reinterpret_cast<void*>(static_cast<uintptr_t>(frame_refcon)), &flags);
                if (st == noErr && VTCompressionSessionCompleteFrames_fn)
                    VTCompressionSessionCompleteFrames_fn(static_cast<VTCompressionSessionRef>(session), pts);
                deliver(e);
            }
            if (flags_out && range(flags_out, 4)) memory.write<uint32_t>(flags_out, flags);
            ret32(cpu, static_cast<uint32_t>(st));
            return true;
        }
        if (sym == "_VTCompressionSessionCompleteFrames") {
            IOS32_VT(VTCompressionSessionCompleteFrames);
            const CMTime until = cmtime();
            VtEncoder* e = encoderOf(session);
            const OSStatus st = e && VTCompressionSessionCompleteFrames_fn
                                    ? VTCompressionSessionCompleteFrames_fn(static_cast<VTCompressionSessionRef>(session), until)
                                    : kVTInvalidSessionErr;
            if (e) deliver(e);
            ret32(cpu, static_cast<uint32_t>(st));
            return true;
        }
        if (sym == "_VTCompressionSessionGetPixelBufferPool") {
            IOS32_VT(VTCompressionSessionGetPixelBufferPool);
            CVPixelBufferPoolRef pool = session && VTCompressionSessionGetPixelBufferPool_fn
                                            ? VTCompressionSessionGetPixelBufferPool_fn(static_cast<VTCompressionSessionRef>(session))
                                            : nullptr;
            ret32(cpu, pool ? objc.handleFor((void*)pool) : 0);
            return true;
        }
        if (sym == "_VTCompressionSessionPrepareToEncodeFrames") {
            IOS32_VT(VTCompressionSessionPrepareToEncodeFrames);
            ret32(cpu, static_cast<uint32_t>(session && VTCompressionSessionPrepareToEncodeFrames_fn
                                                 ? VTCompressionSessionPrepareToEncodeFrames_fn(static_cast<VTCompressionSessionRef>(session))
                                                 : kVTInvalidSessionErr));
            return true;
        }
        if (sym == "_VTSessionSetProperty" || sym == "_VTSessionCopyProperty") {
            IOS32_VT(VTSessionSetProperty);
            IOS32_VT(VTSessionCopyProperty);
            auto key = (CFStringRef)objc.objectFor(a.next());
            if (sym == "_VTSessionSetProperty") {
                auto value = (CFTypeRef)objc.objectFor(a.next());
                ret32(cpu, static_cast<uint32_t>(session && key && VTSessionSetProperty_fn ? VTSessionSetProperty_fn(session, key, value)
                                                                                           : kVTInvalidSessionErr));
                return true;
            }
            a.next();
            const uint32_t out = a.next();
            CFTypeRef v = nullptr;
            const OSStatus st = session && key && VTSessionCopyProperty_fn ? VTSessionCopyProperty_fn(session, key, nullptr, &v)
                                                                           : kVTInvalidSessionErr;
            if (out && range(out, 4)) memory.write<uint32_t>(out, v ? objc.handleFor((void*)v) : 0);
            ret32(cpu, static_cast<uint32_t>(st));
            return true;
        }
        if (sym == "_VTDecompressionSessionDecodeFrame") {
            // The session's own output callback decides where frames go; the
            // frame refcon is the guest's word, handed through.
            IOS32_VT(VTDecompressionSessionDecodeFrame);
            auto sample = (CMSampleBufferRef)mediaObject(a.next());
            const uint32_t flags = a.next(), frame_refcon = a.next(), info_out = a.next();
            VTDecodeInfoFlags info = 0;
            const OSStatus st = session && sample && VTDecompressionSessionDecodeFrame_fn
                                    ? VTDecompressionSessionDecodeFrame_fn(static_cast<VTDecompressionSessionRef>(session), sample,
                                                                           flags, reinterpret_cast<void*>(static_cast<uintptr_t>(frame_refcon)),
                                                                           &info)
                                    : kVTInvalidSessionErr;
            if (info_out && range(info_out, 4)) memory.write<uint32_t>(info_out, info);
            ret32(cpu, static_cast<uint32_t>(st));
            return true;
        }
        IOS32_VT(VTDecompressionSessionWaitForAsynchronousFrames);
        ret32(cpu, static_cast<uint32_t>(session && VTDecompressionSessionWaitForAsynchronousFrames_fn
                                             ? VTDecompressionSessionWaitForAsynchronousFrames_fn(static_cast<VTDecompressionSessionRef>(session))
                                             : kVTInvalidSessionErr));
        return true;
#undef IOS32_VT
    }
    // A pixel buffer over the guest's own bytes, which stay where they are --
    // the guest may go on writing them, as it would on a device -- and are
    // handed back through its callback once CoreVideo lets the buffer go.
    if (sym == "_CVPixelBufferCreateWithBytes") {
        CFAllocatorRef structure = structureAllocator(a.next());
        const uint32_t w = a.next(), h = a.next(), format = a.next();
        const uint32_t base = a.next(), bpr = a.next(), release = a.next(), refcon = a.next();
        auto attributes = (CFDictionaryRef)objc.objectFor(a.next());
        const uint32_t out = a.next();
        if (!w || !h || !range(base, static_cast<uint64_t>(bpr) * h))
            return failWith(EINVAL, static_cast<uint32_t>(kCVReturnInvalidArgument));
        auto* rec = release ? new GuestBytesRelease{&objc, release, refcon, base} : nullptr;
        CVPixelBufferRef made = nullptr;
        const CVReturn st = CVPixelBufferCreateWithBytes(
            structure, w, h, format, memory.host(base), bpr,
            rec ? [](void* i, const void*) { GuestBytesRelease::deliver(i); } : nullptr, rec, attributes, &made);
        if (!made) delete rec;
        if (out && range(out, 4)) memory.write<uint32_t>(out, made ? objc.handleFor((void*)made) : 0);
        ret32(cpu, static_cast<uint32_t>(st));
        return true;
    }
    if (sym == "_CMSampleBufferCreateCopyWithNewTiming") {
        CFAllocatorRef structure = structureAllocator(a.next());
        auto sb = (CMSampleBufferRef)mediaObject(a.next());
        const int32_t n = static_cast<int32_t>(a.next());
        const uint32_t timing = a.next(), out = a.next();
        if (n < 0 || n > (1 << 16) || (n && !range(timing, 72ull * n))) return failWith(EINVAL, static_cast<uint32_t>(kCMSampleBufferError_RequiredParameterMissing));
        CMSampleBufferRef made = nullptr;
        const OSStatus st = sb ? CMSampleBufferCreateCopyWithNewTiming(
                                     structure, sb, n,
                                     n ? reinterpret_cast<const CMSampleTimingInfo*>(memory.host(timing)) : nullptr,
                                     &made)
                               : kCMSampleBufferError_RequiredParameterMissing;
        if (out && range(out, 4)) memory.write<uint32_t>(out, made ? objc.handleFor((void*)made) : 0);
        ret32(cpu, static_cast<uint32_t>(st));
        return true;
    }
    if (sym == "_CMSampleBufferCreate") {
        // (allocator, dataBuffer, dataReady, makeDataReadyCallback, refcon,
        //  formatDescription, numSamples, numTimings, timings, numSizes,
        //  sizes, out). The sizes are size_t, four bytes here and eight
        // there, so they are widened. A make-data-ready callback would be
        // called later from CoreMedia's thread, which guest code may not run
        // on; a buffer whose data the guest has not made ready is made with
        // its data marked ready, which is what the callback would have done.
        CFAllocatorRef structure = structureAllocator(a.next());
        auto data = (CMBlockBufferRef)objc.objectFor(a.next());
        bool ready = (a.next() & 0xFF) != 0;
        const uint32_t callback = a.next();
        a.next();  // refcon
        auto format = (CMFormatDescriptionRef)objc.objectFor(a.next());
        const int32_t samples = static_cast<int32_t>(a.next());
        const int32_t ntimings = static_cast<int32_t>(a.next());
        const uint32_t timings = a.next();
        const int32_t nsizes = static_cast<int32_t>(a.next());
        const uint32_t sizes_at = a.next(), out = a.next();
        if (callback && !ready) ready = true;
        if (ntimings < 0 || nsizes < 0 || ntimings > (1 << 16) || nsizes > (1 << 20) ||
            (ntimings && !range(timings, 72ull * ntimings)) || (nsizes && !range(sizes_at, 4ull * nsizes)))
            return failWith(EINVAL, static_cast<uint32_t>(kCMSampleBufferError_RequiredParameterMissing));
        std::vector<size_t> sizes(static_cast<size_t>(nsizes));
        for (int32_t i = 0; i < nsizes; ++i) sizes[static_cast<size_t>(i)] = memory.read<uint32_t>(sizes_at + 4 * i);
        CMSampleBufferRef made = nullptr;
        const OSStatus st = CMSampleBufferCreate(
            structure, data, ready, nullptr, nullptr, format, samples, ntimings,
            ntimings ? reinterpret_cast<const CMSampleTimingInfo*>(memory.host(timings)) : nullptr, nsizes,
            nsizes ? sizes.data() : nullptr, &made);
        if (out && range(out, 4)) memory.write<uint32_t>(out, made ? objc.handleFor((void*)made) : 0);
        ret32(cpu, static_cast<uint32_t>(st));
        return true;
    }
    if (sym == "_CMSampleBufferGetImageBuffer") {
        ret32(cpu, objc.cameraSampleBuffer(a.next()) ? objc.cameraPixelToken() : 0);
        return true;
    }
    // The sample buffer's format description, which is how a delegate reads
    // its frame's size and format without the pixel buffer --
    // CMVideoFormatDescriptionGetDimensions and
    // CMFormatDescriptionGetMediaSubType of it. Of the frame in flight by its
    // token, which the generated table refused, or of a sample buffer the
    // guest holds a handle of; handed over as a handle, which is what every
    // call that reads a description takes. A camera's frames share one
    // description for as long as their format stands, and this side's do too
    // (ObjCBridge::drawFakeCameraFrame), so frame after frame it is the one
    // handle. A Get: the guest takes no reference.
    if (sym == "_CMSampleBufferGetFormatDescription") {
        const uint32_t word = a.next();
        void* sb = objc.cameraSampleBuffer(word);
        if (!sb && word) {
            bool an_object = false;
            void* p = objc.tokenFor(word, &an_object);
            if (p && an_object && CFGetTypeID((CFTypeRef)p) == CMSampleBufferGetTypeID()) sb = p;
        }
        CMFormatDescriptionRef fd =
            sb ? CMSampleBufferGetFormatDescription((CMSampleBufferRef)sb) : nullptr;
        ret32(cpu, fd ? objc.handleFor((void*)fd) : 0);
        return true;
    }
    // When the frame was taken, which is what a camera's own consumer paces
    // itself by -- GPUImage hands it to its targets as the frame time and
    // skips a frame whose time is not after the last one's.
    //
    // Hand-written rather than generated for the same reason the buffer's
    // pixels are: the generated form resolves its argument through the handle
    // table, and a camera frame is not in it -- it is the token pair this
    // bridge keeps for the frame in flight, so the generated call was refused
    // and the guest's CMTime was left holding whatever its stack had.
    //
    // A 24-byte return, so r0 is the caller's buffer and the argument follows
    // it; the layout is the same on both sides. See _CMTimeMake below.
    if (sym == "_CMSampleBufferGetPresentationTimeStamp" ||
        sym == "_CMSampleBufferGetOutputPresentationTimeStamp") {
        uint32_t out = a.next();
        auto sb = (CMSampleBufferRef)objc.cameraSampleBuffer(a.next());
        // kCMTimeInvalid for a token whose frame has been let go, which is
        // what the real one answers for a buffer with no timing.
        CMTime t = kCMTimeInvalid;
        if (sb) {
            t = sym == "_CMSampleBufferGetOutputPresentationTimeStamp"
                    ? CMSampleBufferGetOutputPresentationTimeStamp(sb)
                    : CMSampleBufferGetPresentationTimeStamp(sb);
        }
        if (!range(out, 24)) return bail(sym.c_str());
        memory.write<uint64_t>(out, static_cast<uint64_t>(t.value));
        memory.write<uint32_t>(out + 8, static_cast<uint32_t>(t.timescale));
        memory.write<uint32_t>(out + 12, static_cast<uint32_t>(t.flags));
        memory.write<uint64_t>(out + 16, static_cast<uint64_t>(t.epoch));
        ret32(cpu, out);
        return true;
    }
    }  // and on into case 310
    case 310: {
    if (sym == "_CMTimeMake") {
        // A 24-byte return, so r0 is the caller's buffer and the arguments
        // start after it. Built here rather than called for: CMTimeMake is
        // four field stores and a flag, and the struct has the same layout on
        // both sides.
        uint32_t out = a.next();
        int64_t value = static_cast<int64_t>(a.next64());
        int32_t timescale = static_cast<int32_t>(a.next());
        if (!range(out, 24)) return bail(sym.c_str());
        CMTime t = CMTimeMake(value, timescale);
        memory.write<uint64_t>(out, static_cast<uint64_t>(t.value));
        memory.write<uint32_t>(out + 8, static_cast<uint32_t>(t.timescale));
        memory.write<uint32_t>(out + 12, static_cast<uint32_t>(t.flags));
        memory.write<uint64_t>(out + 16, static_cast<uint64_t>(t.epoch));
        ret32(cpu, out);
        return true;
    }
    }  // and on into case 311

    // ---- ICU's regular expressions
    //
    // Forwarded, not refused, and that distinction is the whole point of the
    // block. These arrive through RegexKitLite, whose NSString category is how
    // an app of this era spells a regular expression, and which reads a failed
    // uregex_open as "this pattern matches nothing" -- so a refusal here would
    // not surface as an error the guest reports but as every match quietly
    // coming back empty.
    //
    // An app may route its screens by URL, registering patterns like
    // `^/media/(\d+)$` and matching each path against them. Neither outcome of
    // leaving this unanswered is survivable -- an unhandled import inside a
    // trampoline abandons the guest call that made it, so the launch never
    // finishes putting its view up, and a refusal that RegexKitLite swallowed
    // would instead leave an app that routes nowhere. The host has ICU and
    // exports exactly the names the guest imports, so there is nothing to
    // invent.
    //
    // Hand-written rather than generated, for reasons the generator itself
    // records as refusal categories:
    //
    //   * the family shares state between calls. uregex_setText hands ICU a
    //     pointer it keeps, so something has to own that buffer until the
    //     close -- and a generated marshaller has no memory between calls to
    //     own it in. See IcuRegex above.
    //   * uregex_appendReplacement and uregex_appendTail take a `UChar **` the
    //     callee walks forward, which is `pointer to pointer` and not a token.
    //   * u_errorName answers a `const char *` the guest keeps, which is
    //     `pointer return that is not a token`.
    //
    // And structurally there is nowhere to put it: the generator reads whole
    // libSystem headers or whole frameworks, and ICU is neither -- its symbols
    // are not in libSystem.B.tbd and libicucore is not a framework.
    case 311: {
    if (sym == "_uregex_open") {
        const uint32_t pattern = a.next();
        const int32_t pattern_len = static_cast<int32_t>(a.next());
        const uint32_t flags = a.next();
        const uint32_t parse_err = a.next(), status_p = a.next();
        if (!status_p || !range(status_p, 4)) return bail(sym.c_str());
        // Passed through rather than zeroed. ICU refuses to do anything at all
        // when the status it is handed already holds a failure, and a caller
        // that chained two calls without clearing it means that.
        IcuStatus status = static_cast<IcuStatus>(memory.read<uint32_t>(status_p));
        // Filled here and copied out afterwards rather than written through.
        // The struct is the same 72 bytes on both sides, but ICU writes all of
        // it, and a pointer this side has rejected must not become a write
        // into whatever the guest actually passed. RegexKitLite does read it:
        // its RKLICURegexLine, RKLICURegexOffset and the two context keys are
        // these four fields, put into the NSError it raises for a bad pattern.
        alignas(4) uint8_t pe[kIcuParseErrorSize] = {};
        auto* re = new IcuRegex;
        if (!icuText(pattern, pattern_len, &re->pattern)) {
            delete re;
            return bail(sym.c_str());
        }
        static auto open_fn = (IcuOpenFn)icuEntry("uregex_open");
        if (open_fn) {
            re->re = open_fn(re->pattern.data(),
                             static_cast<int32_t>(re->pattern.size()) - 1, flags,
                             pe, &status);
        } else if (!icuFailure(status)) {
            status = kIcuInternalError;
        }
        uint32_t handle = 0;
        if (re->re) {
            icuRegexes().push_back(re);
            handle = kIcuRegexBase + static_cast<uint32_t>(icuRegexes().size()) - 1;
        } else {
            delete re;
        }
        if (parse_err && range(parse_err, kIcuParseErrorSize))
            memory.writeBytes(parse_err, pe, kIcuParseErrorSize);
        memory.write<uint32_t>(status_p, static_cast<uint32_t>(status));
        ret32(cpu, handle);
        return true;
    }
    }  // and on into case 312
    case 312: {
    if (sym == "_uregex_close") {
        const uint32_t i = a.next() - kIcuRegexBase;
        // The slot is emptied rather than removed, so that every handle handed
        // out before this one still names what it named -- the same reason
        // regfree above leaves a hole.
        if (i < icuRegexes().size() && icuRegexes()[i]) {
            static auto close_fn = (IcuCloseFn)icuEntry("uregex_close");
            if (close_fn && icuRegexes()[i]->re) close_fn(icuRegexes()[i]->re);
            delete icuRegexes()[i];
            icuRegexes()[i] = nullptr;
        }
        cpu.r[0] = 0;
        return true;
    }
    }  // and on into case 313
    case 313: {
    if (sym == "_uregex_setText") {
        IcuRegex* re = icuRegexFor(a.next());
        const uint32_t text = a.next();
        const int32_t text_len = static_cast<int32_t>(a.next());
        const uint32_t status_p = a.next();
        if (!status_p || !range(status_p, 4)) return bail(sym.c_str());
        IcuStatus status = static_cast<IcuStatus>(memory.read<uint32_t>(status_p));
        // Built beside the kept copy and swapped in only once it is whole. The
        // regex is still pointing at the old bytes until the call below
        // replaces them, so a read that fails half way must not already have
        // freed what ICU is reading.
        std::vector<IcuChar> copy;
        if (!icuText(text, text_len, &copy)) return bail(sym.c_str());
        if (!re || !re->re) {
            if (!icuFailure(status)) status = kIcuIllegalArgument;
        } else {
            re->text.swap(copy);
            static auto set_fn = (IcuSetTextFn)icuEntry("uregex_setText");
            if (set_fn) {
                set_fn(re->re, re->text.data(),
                       static_cast<int32_t>(re->text.size()) - 1, &status);
            } else if (!icuFailure(status)) {
                status = kIcuInternalError;
            }
        }
        memory.write<uint32_t>(status_p, static_cast<uint32_t>(status));
        cpu.r[0] = 0;
        return true;
    }
    }  // and on into case 314
    // Everything that asks the regex a question: whether it matches, where,
    // and how many groups it has. All of them take the expression, four of
    // them an index, and all of them the status cell last.
    case 314: {
    if (sym == "_uregex_find" || sym == "_uregex_findNext" ||
        sym == "_uregex_reset" || sym == "_uregex_start" ||
        sym == "_uregex_end" || sym == "_uregex_groupCount") {
        IcuRegex* re = icuRegexFor(a.next());
        const bool takes_index =
            sym != "_uregex_findNext" && sym != "_uregex_groupCount";
        const int32_t index = takes_index ? static_cast<int32_t>(a.next()) : 0;
        const uint32_t status_p = a.next();
        if (!status_p || !range(status_p, 4)) return bail(sym.c_str());
        IcuStatus status = static_cast<IcuStatus>(memory.read<uint32_t>(status_p));
        // What comes back if the guard below fires: minus one for the two that
        // answer a position, because that is what ICU means by "no such group"
        // and zero there would be a position the caller could act on. A caller
        // that reads the status -- RegexKitLite does -- never looks at either.
        uint32_t v = (sym == "_uregex_start" || sym == "_uregex_end")
                         ? static_cast<uint32_t>(-1)
                         : 0;
        if (!re || !re->re) {
            // What ICU itself answers for a null expression.
            if (!icuFailure(status)) status = kIcuIllegalArgument;
        } else {
            static auto find_fn = (IcuFindFn)icuEntry("uregex_find");
            static auto next_fn = (IcuFindNextFn)icuEntry("uregex_findNext");
            static auto reset_fn = (IcuResetFn)icuEntry("uregex_reset");
            static auto start_fn = (IcuIndexFn)icuEntry("uregex_start");
            static auto end_fn = (IcuIndexFn)icuEntry("uregex_end");
            static auto count_fn = (IcuGroupCountFn)icuEntry("uregex_groupCount");
            if (sym == "_uregex_find") {
                if (find_fn) v = find_fn(re->re, index, &status) ? 1u : 0u;
                else if (!icuFailure(status)) status = kIcuInternalError;
            } else if (sym == "_uregex_findNext") {
                if (next_fn) v = next_fn(re->re, &status) ? 1u : 0u;
                else if (!icuFailure(status)) status = kIcuInternalError;
            } else if (sym == "_uregex_reset") {
                if (reset_fn) reset_fn(re->re, index, &status);
                else if (!icuFailure(status)) status = kIcuInternalError;
            } else if (sym == "_uregex_start") {
                if (start_fn) v = static_cast<uint32_t>(start_fn(re->re, index, &status));
                else if (!icuFailure(status)) status = kIcuInternalError;
            } else if (sym == "_uregex_end") {
                if (end_fn) v = static_cast<uint32_t>(end_fn(re->re, index, &status));
                else if (!icuFailure(status)) status = kIcuInternalError;
            } else {
                if (count_fn) v = static_cast<uint32_t>(count_fn(re->re, &status));
                else if (!icuFailure(status)) status = kIcuInternalError;
            }
        }
        memory.write<uint32_t>(status_p, static_cast<uint32_t>(status));
        ret32(cpu, v);
        return true;
    }
    }  // and on into case 315
    // Building the replaced string, which is the one place ICU writes into the
    // guest's own memory rather than answering about it.
    //
    // Both of these take a `UChar **` and an `int32_t *` that ICU advances and
    // decrements as it writes, so the destination is written through rather
    // than bounced through a host buffer: the pieces of a replacement have to
    // land next to each other in the guest's buffer, and a caller drives the
    // pair forward across several calls. What comes back is turned into guest
    // terms by how far the host pointer moved, which is the only part of it
    // that is this side's arithmetic.
    //
    // Preflighting is the normal case and not an error: RegexKitLite calls
    // both of these once with a null destination and a capacity of nothing to
    // be told the length it needs, allocates, and calls them again. A null
    // there is passed on as a null.
    case 315: {
