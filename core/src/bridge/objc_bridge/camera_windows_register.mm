// Part of core/src/bridge/objc_bridge.mm: guestImp(), the fake camera and level accelerometer, laying out and adopting guest windows, and registerGuestClasses().
uint32_t ObjCBridge::guestImp(void* obj, const char* name) const {
    if (!obj) return 0;
    SEL sel = sel_registerName(name);
    for (Class c = object_getClass((id)obj); c; c = class_getSuperclass(c)) {
        auto it = guest_imps_.find({(const void*)c, (const void*)sel});
        if (it != guest_imps_.end()) return it->second;
    }
    return 0;
}

// See objc_bridge.h. On a phone the real cameras answer and this stays out of
// the way; on the simulator there is no camera to be worse than.
bool ObjCBridge::fakeCameraWanted() {
    static const int want = [] {
        const char* v = getenv("IOS32_FAKECAMERA");
        if (v && *v) return strcmp(v, "0") == 0 ? 0 : 1;
#if TARGET_OS_SIMULATOR
        return 1;
#else
        return 0;
#endif
    }();
    return want != 0;
}

// The pixel format the frames are made in, for what the guest asked its video
// data output for.
//
// What a guest's delegate does with a frame is decided by the format it asked
// for: it reads CVPixelBufferGetPixelFormatType back or takes it as read, and
// then either walks rows of four bytes or a luma plane and a plane of
// interleaved chroma. A frame of another shape than the one it asked for is a
// picture read as something else -- or, for a guest that takes the format as
// read, a walk of a plane that is not there.
//
// An iPhone's video data output makes three, and an asked-for one of them is
// made: kCVPixelFormatType_32BGRA, and bi-planar 4:2:0 in video range ('420v')
// and in full range ('420f'). Asked for none -- videoSettings nil, empty, or
// never set -- it makes the camera's own, which for the video presets the
// output of this era was used with is '420v'; the photo preset's would be
// '420f', and this side's frames are 640x480, a video preset's. The stand-in
// used to make every frame 32BGRA, whatever was asked. Anything else a guest
// names an iPhone refuses at the setter, with an exception, and here the
// output it was sent to decides that as it always has; what this side makes
// for it is what it makes for none.
uint32_t ObjCBridge::cameraFormatFor(const void* settings) {
    id s = (id)settings;
    if (s && [s isKindOfClass:[NSDictionary class]]) {
        id v = [(NSDictionary*)s objectForKey:(id)kCVPixelBufferPixelFormatTypeKey];
        if (v && [v isKindOfClass:[NSNumber class]]) {
            const uint32_t asked = [(NSNumber*)v unsignedIntValue];
            if (asked == kCVPixelFormatType_32BGRA ||
                asked == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ||
                asked == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange) {
                return asked;
            }
        }
    }
    return kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
}

// A four-character code as it is written: '420v', 'BGRA'.
static std::string fourCharacters(uint32_t code) {
    std::string s;
    for (int shift = 24; shift >= 0; shift -= 8) {
        const char c = static_cast<char>((code >> shift) & 0xFF);
        s += (c >= 0x20 && c < 0x7F) ? c : '?';
    }
    return s;
}

void ObjCBridge::noteCameraSettings(const void* settings) {
    const uint32_t format = cameraFormatFor(settings);
    camera_format_asked_.store(format, std::memory_order_relaxed);
    NSLog(@"ios32: the camera's frames are '%s' from here on, as the guest's video "
          @"settings ask%s",
          fourCharacters(format).c_str(), settings ? "" : " (it named none)");
}

uint32_t ObjCBridge::fakeCameraFormat() const {
    const uint32_t asked = camera_format_asked_.load(std::memory_order_relaxed);
    return asked ? asked : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
}

// A drawn frame. Not a picture of anything, and it will not give a skeleton
// tracker a skeleton -- what it is for is the half of the work that comes
// before one: whether the guest's capture pipeline builds, whether the SDK's
// Init returns, whether frames reach the guest's delegate at all.
//
// A moving band over a grey field: enough that a guest showing the preview can
// see it is live, and enough that a tracker's frame differencing has something
// that changes. Each pixel is the colour it always was, written in the format:
// as BGRA, or as BT.601 luma and chroma -- the matrix a camera of the era
// tagged its frames with -- luma in 16 to 235 and chroma in 16 to 240 for video
// range and the whole of a byte for full range, the chroma of each two by two
// block of pixels their average.
void* ObjCBridge::drawFakeCameraFrame(uint64_t n, uint32_t format) {
    constexpr size_t kW = 640, kH = 480;
    const bool yuv = format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ||
                     format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange;
    const bool full = format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange;
    if (!yuv) format = kCVPixelFormatType_32BGRA;
    // Made and let go of here rather than autoreleased: m32run asks on a
    // thread with no pool.
    CFDictionaryRef surface = CFDictionaryCreate(kCFAllocatorDefault, nullptr, nullptr, 0,
                                                 &kCFTypeDictionaryKeyCallBacks,
                                                 &kCFTypeDictionaryValueCallBacks);
    const void* keys[] = {kCVPixelBufferIOSurfacePropertiesKey};
    const void* values[] = {surface};
    CFDictionaryRef attrs = CFDictionaryCreate(kCFAllocatorDefault, keys, values, 1,
                                               &kCFTypeDictionaryKeyCallBacks,
                                               &kCFTypeDictionaryValueCallBacks);
    CFRelease(surface);
    CVPixelBufferRef px = nullptr;
    const CVReturn created = CVPixelBufferCreate(kCFAllocatorDefault, kW, kH, format, attrs, &px);
    CFRelease(attrs);
    if (created != kCVReturnSuccess) return nullptr;
    CVPixelBufferLockBaseAddress(px, 0);
    const size_t band = (n * 7) % kH;
    struct Rgb {
        int r, g, b;
    };
    auto colour = [&](size_t x, size_t y) -> Rgb {
        const bool lit = y >= band && y < band + 48;
        return {lit ? 0x30 : 0x80, static_cast<int>(x & 0xFF), lit ? 0xF0 : 0x40};
    };
    auto byte = [](int v) { return static_cast<uint8_t>(std::min(255, std::max(0, v))); };
    if (!yuv) {
        uint8_t* base = (uint8_t*)CVPixelBufferGetBaseAddress(px);
        const size_t stride = CVPixelBufferGetBytesPerRow(px);
        for (size_t y = 0; y < kH; ++y) {
            uint8_t* row = base + y * stride;
            for (size_t x = 0; x < kW; ++x) {
                const Rgb c = colour(x, y);
                row[x * 4 + 0] = static_cast<uint8_t>(c.b);
                row[x * 4 + 1] = static_cast<uint8_t>(c.g);
                row[x * 4 + 2] = static_cast<uint8_t>(c.r);
                row[x * 4 + 3] = 0xFF;
            }
        }
    } else {
        uint8_t* luma = (uint8_t*)CVPixelBufferGetBaseAddressOfPlane(px, 0);
        const size_t luma_stride = CVPixelBufferGetBytesPerRowOfPlane(px, 0);
        uint8_t* chroma = (uint8_t*)CVPixelBufferGetBaseAddressOfPlane(px, 1);
        const size_t chroma_stride = CVPixelBufferGetBytesPerRowOfPlane(px, 1);
        for (size_t y = 0; y < kH; ++y) {
            for (size_t x = 0; x < kW; ++x) {
                const Rgb c = colour(x, y);
                luma[y * luma_stride + x] =
                    full ? byte((77 * c.r + 150 * c.g + 29 * c.b + 128) >> 8)
                         : byte(((66 * c.r + 129 * c.g + 25 * c.b + 128) >> 8) + 16);
            }
        }
        for (size_t y = 0; y < kH / 2; ++y) {
            for (size_t x = 0; x < kW / 2; ++x) {
                Rgb sum = {0, 0, 0};
                for (size_t dy = 0; dy < 2; ++dy) {
                    for (size_t dx = 0; dx < 2; ++dx) {
                        const Rgb c = colour(2 * x + dx, 2 * y + dy);
                        sum.r += c.r;
                        sum.g += c.g;
                        sum.b += c.b;
                    }
                }
                const int r = (sum.r + 2) / 4, g = (sum.g + 2) / 4, b = (sum.b + 2) / 4;
                uint8_t* at = chroma + y * chroma_stride + 2 * x;
                at[0] = full ? byte(((-43 * r - 85 * g + 128 * b + 128) >> 8) + 128)
                             : byte(((-38 * r - 74 * g + 112 * b + 128) >> 8) + 128);
                at[1] = full ? byte(((128 * r - 107 * g - 21 * b + 128) >> 8) + 128)
                             : byte(((112 * r - 94 * g - 18 * b + 128) >> 8) + 128);
            }
        }
    }
    CVPixelBufferUnlockBaseAddress(px, 0);
    auto fmt = (CMVideoFormatDescriptionRef)fake_camera_description_;
    if (!fmt || !CMVideoFormatDescriptionMatchesImageBuffer(fmt, px)) {
        CMVideoFormatDescriptionRef made = nullptr;
        if (CMVideoFormatDescriptionCreateForImageBuffer(kCFAllocatorDefault, px, &made) != noErr) {
            CVPixelBufferRelease(px);
            return nullptr;
        }
        if (fmt) CFRelease(fmt);
        fake_camera_description_ = (void*)made;
        fmt = made;
    }
    CMSampleTimingInfo timing = {
        CMTimeMake(1, 30),
        CMTimeMake((int64_t)n, 30),
        kCMTimeInvalid,
    };
    CMSampleBufferRef sample = nullptr;
    CMSampleBufferCreateReadyWithImageBuffer(kCFAllocatorDefault, px, fmt, &timing, &sample);
    CVPixelBufferRelease(px);
    return (void*)sample;
}

#if TARGET_OS_IPHONE
void* ObjCBridge::fakeCameraDevice() {
    if (!fake_camera_device_)
        fake_camera_device_ = (void*)[[Ios32FakeCaptureDevice alloc] init];
    return fake_camera_device_;
}

void* ObjCBridge::fakeCameraInput() {
    if (!fake_camera_input_)
        fake_camera_input_ = (void*)[[Ios32FakeCaptureInput alloc] init];
    return fake_camera_input_;
}

// A frame. From the movie IOS32_FAKECAMERA names, looped, or drawn; in the
// format the guest asked for, from the frame after it asked.
//
// A recording of a person is what a tracker needs, and that is what the movie
// form is for.
void* ObjCBridge::nextFakeCameraFrame() {
    const uint64_t n = fake_camera_frames_++;
    const uint32_t format = fakeCameraFormat();
    // Asked for another format since the movie was opened: opened again,
    // decoding to that one.
    if (fake_camera_reader_ && fake_camera_reader_format_ != format) {
        closeFakeCameraMovie();
        openFakeCameraMovie();
    }
    if (fake_camera_reader_) {
        AVAssetReaderTrackOutput* out = (AVAssetReaderTrackOutput*)fake_camera_reader_;
        if (CMSampleBufferRef s = [out copyNextSampleBuffer]) return (void*)s;
        // The end. Read it again from the start, which is what a camera looks
        // like and what a tracker settling over several seconds needs. It was
        // opened again by startFakeCamera, which returns at once while its
        // timer is running -- which is always, here -- so the movie played
        // once and every frame after it was drawn.
        closeFakeCameraMovie();
        openFakeCameraMovie();
        if (fake_camera_reader_) {
            AVAssetReaderTrackOutput* again =
                (AVAssetReaderTrackOutput*)fake_camera_reader_;
            if (CMSampleBufferRef s = [again copyNextSampleBuffer]) return (void*)s;
        }
    }
    return drawFakeCameraFrame(n, format);
}

// The movie IOS32_FAKECAMERA names, opened at its start and decoded to the
// format the guest asked for -- which a reader makes, the three an iPhone's
// output makes among them. Nothing where it names none or one this side
// cannot read.
void ObjCBridge::openFakeCameraMovie() {
    const char* v = getenv("IOS32_FAKECAMERA");
    if (!v || !*v || strcmp(v, "1") == 0 || strcmp(v, "pattern") == 0 || fake_camera_reader_)
        return;
    const uint32_t format = fakeCameraFormat();
    NSString* path = @(v);
    AVURLAsset* asset = (AVURLAsset*)fake_camera_asset_;
    if (!asset) {
        asset = [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:path] options:nil];
        fake_camera_asset_ = (void*)[asset retain];
    }
    NSArray* tracks = [asset tracksWithMediaType:AVMediaTypeVideo];
    NSError* err = nil;
    AVAssetReader* reader =
        tracks.count ? [AVAssetReader assetReaderWithAsset:asset error:&err] : nil;
    if (reader) {
        AVAssetReaderTrackOutput* out = [AVAssetReaderTrackOutput
            assetReaderTrackOutputWithTrack:tracks.firstObject
                             outputSettings:@{
                                 (id)kCVPixelBufferPixelFormatTypeKey : @(format)
                             }];
        if ([reader canAddOutput:out]) {
            [reader addOutput:out];
            [reader startReading];
            fake_camera_reader_ = (void*)[out retain];
            fake_camera_movie_reader_ = (void*)[reader retain];
            fake_camera_reader_format_ = format;
        }
    }
    if (!fake_camera_reader_) {
        NSLog(@"ios32: IOS32_FAKECAMERA=%s has no video track this side can "
              @"read (%@); drawing a pattern instead", v, err);
    }
}

// The reader is cancelled through the one kept as it was made: an output
// names its reader only by a key no header has.
void ObjCBridge::closeFakeCameraMovie() {
    if (!fake_camera_reader_) return;
    [(AVAssetReader*)fake_camera_movie_reader_ cancelReading];
    [(id)fake_camera_movie_reader_ release];
    fake_camera_movie_reader_ = nullptr;
    CFRelease((CFTypeRef)fake_camera_reader_);
    fake_camera_reader_ = nullptr;
}

void ObjCBridge::startFakeCamera() {
    if (fake_camera_timer_) return;
    // The movie, if there is one.
    openFakeCameraMovie();
    dispatch_source_t t = dispatch_source_create(
        DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
        dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0));
    // IOS32_FAKECAMERAFPS sets the rate, thirty by default -- which is a
    // phone's, and is not always the right one here. What consumes these
    // frames is guest code being interpreted, and a guest that falls behind a
    // real camera drops frames and carries on; one that falls behind an AR
    // engine's own bookkeeping does not. A tracking engine's manager can hand its
    // analysis a frame *id* and looks the address up later, so a producer far
    // enough ahead of it means every lookup is of a frame already recycled:
    // "Cannot find frame with id N", once per frame, for ever.
    const double fps = [] {
        const char* v = getenv("IOS32_FAKECAMERAFPS");
        const double n = v ? atof(v) : 0.0;
        return n >= 1.0 && n <= 120.0 ? n : 30.0;
    }();
    dispatch_source_set_timer(t, dispatch_time(DISPATCH_TIME_NOW, 0),
                              (uint64_t)(NSEC_PER_SEC / fps),
                              NSEC_PER_SEC / 300);
    __block ObjCBridge* self_ = this;
    dispatch_source_set_event_handler(t, ^{
        if (void* s = self_->nextFakeCameraFrame()) {
            self_->postCameraFrame(s, nullptr);
            CFRelease((CFTypeRef)s);
        }
    });
    dispatch_resume(t);
    fake_camera_timer_ = (void*)t;
    NSLog(@"ios32: the camera is this side's: 640x480 at %g fps from %s, '%s' frames", fps,
          fake_camera_reader_ ? getenv("IOS32_FAKECAMERA") : "a drawn pattern",
          fourCharacters(fakeCameraFormat()).c_str());
}

void ObjCBridge::stopFakeCamera() {
    if (fake_camera_timer_) {
        dispatch_source_cancel((dispatch_source_t)fake_camera_timer_);
        dispatch_release((dispatch_source_t)fake_camera_timer_);
        fake_camera_timer_ = nullptr;
    }
    if (fake_camera_reader_) {
        CFRelease((CFTypeRef)fake_camera_reader_);
        fake_camera_reader_ = nullptr;
    }
    if (fake_camera_movie_reader_) {
        [(id)fake_camera_movie_reader_ release];
        fake_camera_movie_reader_ = nullptr;
    }
    if (fake_camera_asset_) {
        CFRelease((CFTypeRef)fake_camera_asset_);
        fake_camera_asset_ = nullptr;
    }
    if (fake_camera_description_) {
        CFRelease((CFTypeRef)fake_camera_description_);
        fake_camera_description_ = nullptr;
    }
    if (fake_camera_input_) {
        [(id)fake_camera_input_ release];
        fake_camera_input_ = nullptr;
    }
    if (fake_camera_device_) {
        [(id)fake_camera_device_ release];
        fake_camera_device_ = nullptr;
    }
}

#else
// The macOS harness has no AVFoundation of this shape and no guest
// asking for a camera; the switch above is answered "no" there
// anyway, and these are what keeps the link honest. The drawn frames
// above are made here too, for m32run --camera-frames, and the
// description they share goes with the session as it does on a phone.
void* ObjCBridge::fakeCameraDevice() { return nullptr; }
void* ObjCBridge::fakeCameraInput() { return nullptr; }
void* ObjCBridge::nextFakeCameraFrame() { return nullptr; }
void ObjCBridge::startFakeCamera() {}
void ObjCBridge::stopFakeCamera() {
    if (fake_camera_description_) {
        CFRelease((CFTypeRef)fake_camera_description_);
        fake_camera_description_ = nullptr;
    }
}
#endif

// See objc_bridge.h. Asked of CoreMotion rather than of the build, because the
// question is whether this host has the part: a phone does and its
// UIAccelerometer is left alone.
bool ObjCBridge::levelAccelerometerWanted() {
    static const int want = [] {
        const char* v = getenv("IOS32_LEVELACCEL");
        if (v && *v) return strcmp(v, "0") == 0 ? 0 : 1;
        Class cm = objc_getClass("CMMotionManager");
        if (!cm) return 1;
        id m = [[cm alloc] init];
        const BOOL has = ((BOOL (*)(id, SEL))objc_msgSend)(m, sel_registerName("isAccelerometerAvailable"));
        [m release];
        return has ? 0 : 1;
    }();
    return want != 0;
}

// The clock a stand-in reading is stamped with: seconds since this session's
// readings started, and not the host's uptime, which is what UIKit stamps a
// real one with.
//
// A reading's time is only good for the interval since the reading before, and
// a guest that keeps the last one's time in a field it starts at zero takes
// the first interval to be the whole of the clock. A guest that advances a
// filter one step for every thirty milliseconds of that interval then does an
// hour's steps in an instant on a device not long switched on, and here, where
// the host is a machine that has been up for days and every step is
// interpreted, a minute's work or several before its first frame: 28,800,000
// steps for ten days. A guest that keeps the time in a float has, at ten
// days, a clock that moves a sixteenth of a second at a time as well.
//
// So the clock starts with the readings. It starts at one second and not at
// zero: a device's uptime is never zero, a guest may take a zero time to mean
// "no reading yet", and the first interval of a guest that starts from zero is
// then about two seconds -- the second the first reading waits and this one --
// which is a device read the moment it was switched on, and some sixty steps.
// Successive readings differ by the time between them, as before.
//
// Nothing else reads this clock: the readings are the same level phone each
// time and no event or frame the guest is handed is timed against them. The
// timer that sends them is paced by the host's uptime, as it was.
//
// IOS32_LEVEL_CLOCK=0 stamps them with the host's uptime again.
double ObjCBridge::levelReadingTimestamp(double now, double started) {
    static const bool uptime = [] {
        const char* v = getenv("IOS32_LEVEL_CLOCK");
        return v && strcmp(v, "0") == 0;
    }();
    constexpr double kFirst = 1.0;
    return uptime ? now : kFirst + (now - started);
}

// What the stand-in readings say, in units of gravity: a phone lying level,
// face up, or what IOS32_LEVELACCEL=x,y,z asks for. A guest that turns its
// pictures by the accelerometer and not by the device's orientation is seen
// held on its side with 1,0,0 or -1,0,0, and upright with 0,-1,0.
std::array<double, 3> ObjCBridge::levelReading(const char* told) {
    std::array<double, 3> g{};
    if (told && sscanf(told, "%lf,%lf,%lf", &g[0], &g[1], &g[2]) == 3) return g;
    return {0.0, 0.0, -1.0};
}

#if TARGET_OS_IPHONE
// What the reading being sent says its time is. One for the process, as the
// reading itself is: the accelerometer has one delegate and one session sends
// to it, on the main queue. A guest may ask it from another thread.
static std::atomic<double> g_level_reading_time{0.0};

// A phone lying level, face up: gravity straight through the back of it. A
// reading every game of the era takes as "not tilted" -- a marble stays where
// it is, a ship flies straight -- and one that names no orientation, so a guest
// that turns its scene by the accelerometer keeps the one it has.
//
// A guest may set up the accelerometer and draw nothing until the first
// -accelerometer:didAccelerate: has arrived, and on the simulator, which has no
// accelerometer to deliver one, that was a black screen with its timer running
// for as long as anyone waited.
//
// A UIAcceleration of this side's: the class has no initialiser to give it
// values, so a subclass made here answers them. Made once, at run time, so
// that nothing about it depends on what the SDK still declares of a class
// it calls obsolete.
static id levelAcceleration() {
    static id one = [] () -> id {
        Class base = objc_getClass("UIAcceleration");
        if (!base) base = [NSObject class];
        Class c = objc_allocateClassPair(base, "Ios32LevelAcceleration", 0);
        if (!c) c = objc_getClass("Ios32LevelAcceleration");
        else {
            const std::array<double, 3> g = ObjCBridge::levelReading(getenv("IOS32_LEVELACCEL"));
            const double x = g[0], y = g[1], z = g[2];
            class_addMethod(c, sel_registerName("x"), imp_implementationWithBlock(^double(id) { return x; }), "d16@0:8");
            class_addMethod(c, sel_registerName("y"), imp_implementationWithBlock(^double(id) { return y; }), "d16@0:8");
            class_addMethod(c, sel_registerName("z"), imp_implementationWithBlock(^double(id) { return z; }), "d16@0:8");
            class_addMethod(c, sel_registerName("timestamp"),
                            imp_implementationWithBlock(^double(id) {
                                return g_level_reading_time.load(std::memory_order_relaxed);
                            }),
                            "d16@0:8");
            objc_registerClassPair(c);
        }
        return [[c alloc] init];
    }();
    return one;
}

// Started when a guest names a delegate, and on the main queue, which is where
// UIKit delivered: an app of this era drew from these callbacks as often as it
// steered with them. Each tick asks the accelerometer for its delegate and its
// interval, so that a guest that changes either is followed, and one that lets
// go of the delegate stops the timer.
void ObjCBridge::startLevelAccelerometer() {
    if (level_accel_timer_) return;
    Class ua = objc_getClass("UIAccelerometer");
    if (!ua) return;
    dispatch_source_t t =
        dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    // The first a second after the delegate is named, which is after the
    // launch has settled. A guest names it while it is building its window,
    // and a reading at once lands on the main queue ahead of the launcher's
    // own adoption of that window's root: a guest's root controller then never
    // had its -viewDidAppear:, which is what starts its game thread, and it
    // drew nothing at all.
    dispatch_source_set_timer(t, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC),
                              NSEC_PER_SEC / 60, NSEC_PER_SEC / 600);
    __block ObjCBridge* self_ = this;
    dispatch_source_set_event_handler(t, ^{
        id acc = ((id (*)(id, SEL))objc_msgSend)((id)ua, sel_registerName("sharedAccelerometer"));
        id del = acc ? ((id (*)(id, SEL))objc_msgSend)(acc, sel_registerName("delegate")) : nil;
        SEL said = sel_registerName("accelerometer:didAccelerate:");
        if (!del || ![del respondsToSelector:said]) {
            self_->stopLevelAccelerometer();
            return;
        }
        // At the interval it asked for, clamped to what UIKit would give:
        // never faster than sixty a second, never slower than one.
        double every = ((double (*)(id, SEL))objc_msgSend)(acc, sel_registerName("updateInterval"));
        every = std::min(std::max(every, 1.0 / 60), 1.0);
        const double now = [NSProcessInfo processInfo].systemUptime;
        if (now - self_->level_accel_last_ < every - 0.002) return;
        self_->level_accel_last_ = now;
        ++self_->level_accel_sent_;
        g_level_reading_time.store(levelReadingTimestamp(now, self_->level_accel_started_),
                                   std::memory_order_relaxed);
        ((void (*)(id, SEL, id, id))objc_msgSend)(del, said, acc, levelAcceleration());
    });
    level_accel_last_ = 0;
    level_accel_sent_ = 0;
    // Once a session: a guest that lets go of the delegate and names it again
    // is sent readings that go on from the ones it had, not ones from before
    // them.
    if (level_accel_started_ == 0) level_accel_started_ = [NSProcessInfo processInfo].systemUptime;
    dispatch_resume(t);
    level_accel_timer_ = (void*)t;
    const std::array<double, 3> g = levelReading(getenv("IOS32_LEVELACCEL"));
    NSLog(@"ios32: this host has no accelerometer; the guest's delegate is sent a "
          @"phone lying level (%g, %g, %g)", g[0], g[1], g[2]);
}

void ObjCBridge::stopLevelAccelerometer() {
    if (!level_accel_timer_) return;
    dispatch_source_cancel((dispatch_source_t)level_accel_timer_);
    dispatch_release((dispatch_source_t)level_accel_timer_);
    level_accel_timer_ = nullptr;
    if (level_accel_sent_) {
        NSLog(@"ios32: sent the guest %llu level accelerometer reading(s)",
              (unsigned long long)level_accel_sent_);
    }
}
#else
void ObjCBridge::startLevelAccelerometer() {}
void ObjCBridge::stopLevelAccelerometer() {}
#endif

void ObjCBridge::postCameraFrame(void* sample_buffer, void* connection) {
    if (!sample_buffer) return;
    std::lock_guard<std::mutex> held(camera_lock_);
    ++camera_frames_;
    if (camera_pending_) {
        // The guest has not taken the last one. Dropping it is what
        // alwaysDiscardsLateVideoFrames asks for anyway, and holding on to it
        // would keep a buffer out of the capture pool while the guest fell
        // further behind.
        CFRelease(camera_pending_);
        ++camera_frames_dropped_;
    }
    if (camera_pending_connection_) CFRelease(camera_pending_connection_);
    camera_pending_ = (void*)CFRetain(sample_buffer);
    camera_pending_connection_ = connection ? (void*)CFRetain(connection) : nullptr;
}

// See camera_delegate_. objc_storeWeakOrNil is libobjc's own, not in the
// SDK's headers: objc_storeWeak, but naming nothing where the object is being
// deallocated -- a guest's -dealloc handing the output itself -- where
// objc_storeWeak ends the process.
//
// Nothing published does that. Measured on macOS 26, with an object handed
// over from inside its own -dealloc and with one whose -allowsWeakReference
// answers NO: objc_storeWeak, NSPointerArray's weakObjectsPointerArray
// (added and replaced), NSHashTable's weakObjectsHashTable and NSMapTable
// with a weak value or a weak key all end the process with "Cannot form weak
// reference to instance"; Swift's weak references go through objc_storeWeak
// too (libswiftCore imports no other). Of Apple's own, CoreFoundation and
// QuartzCore import this function and Foundation objc_initWeakOrNil. The
// bridge's own record of a guest object inside its -dealloc
// (ObjCBridge::deallocating) would answer for the guest's objects alone, and
// only while the guest's -dealloc runs: not for a framework object that
// keeps its own count (CALayer, a timer and some forty classes in all answer
// -allowsWeakReference themselves on the Mac), nor for a class that refuses
// weak references, nor after the guest's -dealloc has returned. And a load
// has to answer nil for a dying object as well, which a table of this side's
// own could not do without asking the object -- -_isDeallocating, which the
// SDK does not declare either. So this, and the dialogues' delegates and the
// observations' registrars, stay with it.
extern "C" id objc_storeWeakOrNil(id* location, id obj);
extern "C" id objc_loadWeakRetained(id* location);

void ObjCBridge::nameWeakly(void** slot, void* obj) {
    objc_storeWeakOrNil(reinterpret_cast<id*>(slot), (id)obj);
}

void* ObjCBridge::namedRetained(void** slot) {
    return (void*)objc_loadWeakRetained(reinterpret_cast<id*>(slot));
}

void ObjCBridge::nameCameraDelegate(void* delegate) {
    nameWeakly(&camera_delegate_, delegate);
}

void* ObjCBridge::cameraDelegateRetained() {
    return namedRetained(&camera_delegate_);
}

void ObjCBridge::deliverCameraFrame() {
    // Never two at once: the tokens below stand for the frame in flight, and a
    // second delivery inside the first would move them under it.
    if (!camera_delegate_ || camera_frame_ || shut_down_) return;
    // Only for a frame: the pump asks at every turn.
    {
        std::lock_guard<std::mutex> held(camera_lock_);
        if (!camera_pending_) return;
    }
    // Held across the call, as AVFoundation holds a weak delegate it calls,
    // and given back after it: a delegate freed meanwhile reads null here and
    // is given nothing.
    id delegate = (id)cameraDelegateRetained();
    if (!delegate) return;
    deliverCameraFrameTo(delegate);
    [delegate release];
}

void ObjCBridge::deliverCameraFrameTo(void* delegate) {
    void* sample = nullptr;
    {
        std::lock_guard<std::mutex> held(camera_lock_);
        sample = camera_pending_;
        if (camera_connection_) CFRelease(camera_connection_);
        camera_connection_ = camera_pending_connection_;
        camera_pending_ = nullptr;
        camera_pending_connection_ = nullptr;
    }
    if (!sample) return;
    uint32_t imp = guestImp(delegate, kCaptureOutputSel);
    if (!imp) {
        CFRelease(sample);
        return;
    }
    // The frame stays retained across the call: the guest locks the pixel
    // buffer inside its delegate and reads through the mirror the lock made,
    // and the mirror is only as valid as the buffer it was copied from.
    //
    // And past it, if the guest asked. A delegate of this era does not
    // necessarily read the frame where it is given it: GPUImage takes a
    // semaphore, CFRetains the sample buffer, hands it to a queue of its own
    // and reads it there. The block runs after this call has returned, so a
    // frame let go here is a frame that is gone by the time it is read:
    // CMSampleBufferGetImageBuffer answered 0, the texture upload was handed
    // nothing, and GPUImage's own NSAssert killed the thread. The delivery's
    // reference is dropped below; whatever the guest holds keeps it.
    takeCameraFrame(sample);
    std::string why;
    // What this delegate costs the main context, which is the question the
    // frame split raises next: the camera's delegate runs here, on the main
    // thread, inside the pump -- so its instructions are charged to the main
    // context exactly as the game loop's are, and from outside there is no
    // telling the two apart. A guest can be delivered twenty-eight frames a
    // second into a GPUImage chain and present one and a half, so if the
    // answer is "most of it", the game loop is not what is slow.
    const uint64_t before = guest_steps_;
    id output = [(id)namedRetained(&camera_output_) autorelease];
    if (!callGuest(imp,
                   {handleFor(delegate), guestSelector(kCaptureOutputSel),
                    handleFor((void*)output), camera_sample_token_},
                   {handleFor(camera_connection_)}, nullptr, &why)) {
        // Once. A delegate that fails does it thirty times a second.
        static bool said = false;
        if (!said) {
            said = true;
            NSLog(@"ios32: camera delegate FAILED: %s", why.c_str());
        }
    }
    camera_steps_ += guest_steps_ - before;
    ++camera_frames_run_;
    // The delivery's own reference. If the guest kept one, the frame and its
    // two tokens stay valid and the next frame is dropped until it is let go --
    // which is what alwaysDiscardsLateVideoFrames asks for anyway.
    cameraTokenRef(camera_sample_token_, false);
}

// See the header. The tokens are made once, guest cells that read as zero, and
// stand for whichever frame is in flight.
void ObjCBridge::takeCameraFrame(void* sample) {
    if (!camera_sample_token_) {
        camera_sample_token_ = allocGuest(4);
        camera_pixel_token_ = allocGuest(4);
        if (camera_sample_token_) memory_.write<uint32_t>(camera_sample_token_, 0);
        if (camera_pixel_token_) memory_.write<uint32_t>(camera_pixel_token_, 0);
    }
    camera_frame_ = sample;
    camera_pixel_ = (void*)CMSampleBufferGetImageBuffer((CMSampleBufferRef)sample);
    camera_frame_refs_ = 1;
}

// See the header. Never over a frame in flight, whose tokens it would move.
uint32_t ObjCBridge::takeCameraFrameForProbe(void* sample) {
    if (!sample || camera_frame_) return 0;
    takeCameraFrame((void*)CFRetain((CFTypeRef)sample));
    return camera_sample_token_;
}

// See the header.
bool ObjCBridge::cameraTokenRef(uint32_t token, bool retain) {
    if (!token || (token != camera_sample_token_ && token != camera_pixel_token_)) {
        return false;
    }
    // A token for a frame that has already been let go stands for nothing; a
    // retain of it is not an error and must not resurrect anything.
    if (!camera_frame_) return true;
    if (retain) {
        ++camera_frame_refs_;
        return true;
    }
    if (--camera_frame_refs_ > 0) return true;
    void* sample = camera_frame_;
    camera_frame_ = nullptr;
    camera_pixel_ = nullptr;
    if (camera_connection_) CFRelease(camera_connection_);
    camera_connection_ = nullptr;
    camera_frame_refs_ = 0;
    CFRelease((CFTypeRef)sample);
    return true;
}

#if TARGET_OS_IPHONE
void ObjCBridge::observeAppLifecycle() {
    // What a phone tells an app delegate around a lock, sent to the guest's.
    //
    // UIApplicationMain is where a guest's delegate would have become the
    // application's, and under the launcher it cannot: the host owns
    // UIApplication and has a delegate of its own (see the embedded_ branch of
    // the shim, which instantiates the guest's and sends it only the launch
    // callback). So the guest's delegate was reachable -- [UIApplication
    // sharedApplication].delegate is answered with it -- and never called. An
    // app of this era does the whole of its suspend and resume in these
    // methods: a cocos2d guest's pause and resume the Director, and
    // CocosDenshion stops and resumes the background music from the same pair.
    // A locked phone therefore left a guest running flat out with its music
    // playing, and nothing on the way back had anything to resume.
    //
    // Notifications rather than becoming the delegate, because the host's own
    // delegate answers a question of its own (which way up the launcher may
    // be) and there is one delegate per application. UIKit posts each of these
    // beside the delegate call, on the main thread, so what the guest sees is
    // the same message at the same moment.
    //
    // And before any code of the guest's has run: UIKit told the delegate and
    // then posted, so an observer of the app's own, one its +load registered
    // included, heard after the delegate (the probe's fw_application.order). The
    // centre calls its observers in the order they came.
    //
    // The background/foreground pair was left out until the turn
    // could be lent across a blocking send: one social SDK puts
    // -applicationDidEnterBackground: and -applicationWillEnterForeground: on a
    // category of *NSObject*, so every guest delegate in an app that links it
    // answers them, and what they reach is a connection service rebuilding its
    // socket with `performSelector:onThread:withObject:waitUntilDone:YES`. That
    // send does not return until a callback has run on the far thread, and the
    // far thread's callback cannot run while this one holds the turn -- so the
    // first unlock hung the main thread inside -[UIApplication
    // _sendWillEnterForegroundCallbacks] and never came out (sampled:
    // __psynch_cvwait under -[_NSThreadPerformInfo wait], the log stopping
    // mid-heartbeat). msgSend now gives the turn up for the length of such a
    // send; see lendGuestTurn.
    static const struct { NSNotificationName name; const char* sel; } kAround[] = {
        {UIApplicationWillResignActiveNotification, "applicationWillResignActive:"},
        {UIApplicationDidEnterBackgroundNotification, "applicationDidEnterBackground:"},
        {UIApplicationWillEnterForegroundNotification, "applicationWillEnterForeground:"},
        {UIApplicationDidBecomeActiveNotification, "applicationDidBecomeActive:"},
        {UIApplicationDidReceiveMemoryWarningNotification, "applicationDidReceiveMemoryWarning:"},
        {UIApplicationSignificantTimeChangeNotification, "applicationSignificantTimeChange:"},
    };
    for (const auto& around : kAround) {
        SEL sel = sel_registerName(around.sel);
        id token = [[NSNotificationCenter defaultCenter]
            addObserverForName:around.name
                        object:nil
                         queue:nil
                    usingBlock:^(NSNotification* note) {
                        // A session that has stopped or died keeps its
                        // observers only until the teardown gets to them, and
                        // one more notification can arrive first. And before
                        // the launch there is nobody to tell.
                        if (shut_down_ || died_ || !launched_ || !launched_delegate_) return;
                        // What is over the screen once the guest is back,
                        // written down before anything else and whether or not
                        // the guest has a method for this one.
                        //
                        // A guest of this era raises a panel in a window of
                        // its own and takes it down by dropping the last
                        // reference to it -- which on a phone is what makes it
                        // leave. Here the handle table holds every guest
                        // object for the session, so nothing is freed and an
                        // invisible window can be left lying over part of the
                        // display, answering hitTest: with itself. The app
                        // then looks alive and takes no touches at all, not
                        // even on the launcher's own bar.
                        //
                        // Coming back from somewhere else is when it happens,
                        // so the stack is written down at exactly that moment,
                        // with what each window answers where the two bars
                        // are. That used to take a debugger attached to a
                        // running process.
                        if (sel == @selector(applicationDidBecomeActive:)) {
                            reportWindowsOverTheScreen();
                        }
                        // Not a resign the system's own prompt made, which the
                        // guest's iOS never put up, nor the active that ends
                        // it; and a background after one tells that resign
                        // first. See system_prompts.mm.
                        if (!appEventToldToTheGuest((void*)note)) return;
                        if (sel == @selector(applicationWillEnterForeground:)) {
                            takePreferencesOthersChanged();
                        }
                        // One that a phone ended when it was left hears nothing
                        // of a background: the host sees to its end.
                        if (sel == @selector(applicationDidEnterBackground:) && guestLeftHook() &&
                            phoneEndedItWhenLeft(guestExitsOnSuspend(), guestLinkedSdkTold(),
                                                 [(id)launched_delegate_ respondsToSelector:sel])) {
                            guestLeftHook()();
                            return;
                        }
                        tellGuestDelegate(sel, "");
                    }];
        lifecycle_observers_.push_back((void*)[token retain]);
    }
    // The pictures kept by name go when memory is short.
    {
        id token = [[NSNotificationCenter defaultCenter]
            addObserverForName:UIApplicationDidReceiveMemoryWarningNotification
                        object:nil
                         queue:nil
                    usingBlock:^(NSNotification*) {
                        letGoOfNamedImages();
                    }];
        lifecycle_observers_.push_back((void*)[token retain]);
    }
    // And the end itself, where the process is the guest's and the system
    // still lets it be told: swiped away before it is suspended, say. Its own
    // observers hear the notification without help.
    if (guestLeftHook()) {
        id token = [[NSNotificationCenter defaultCenter]
            addObserverForName:UIApplicationWillTerminateNotification
                        object:nil
                         queue:nil
                    usingBlock:^(NSNotification*) {
                        if (guest_was_left_ || guest_told_of_the_end_) return;
                        guest_told_of_the_end_ = true;
                        tellGuestDelegate(@selector(applicationWillTerminate:), "");
                    }];
        lifecycle_observers_.push_back((void*)[token retain]);
    }
}

void ObjCBridge::noteOwedBecomeActive() {
    // The one a guest is owed for starting at all.
    //
    // UIApplicationDidBecomeActive is posted once, when the process comes up.
    // The first guest a host runs is therefore told it became active and every
    // guest after it is not -- the post belongs to the app before, and there
    // is no second one until somebody locks the phone. Measured in the
    // simulator: cold, `telling the guest applicationDidBecomeActive:` lands a
    // moment after the launch callback returns; after another app, that line
    // never appears at all. So the two halves of "works the first time, not
    // the second" are not the guest's own leftovers -- one of them is an event
    // it simply never receives.
    //
    // A splash that plays a film is what shows it. Its view controller observes
    // this notification and starts the film again from it, so a cold launch has
    // two chances to play and a warm one has a single -play in -viewDidLoad.
    //
    // Posted rather than sent to the delegate, because a guest listens for it
    // both ways -- some through a plain observer, not the delegate -- and only
    // the real notification reaches both. The host hears it as well; its one
    // observer rescans the app list, which is what returning from the Files app
    // already does and costs a directory read behind the guest.
    //
    // After the launch callback and everything the guest builds inside it,
    // which is where a controller that registers during its own -viewDidLoad
    // needs it to be -- and before the run loop is given back, which is where
    // a device delivered it: in the same launch as the callback, ahead of the
    // first layout pass. It was posted onto the main queue instead, which ran
    // it whenever the run loop came to it, and a layout pass could come
    // first. A guest can make its sound manager in -applicationDidBecomeActive:
    // and read it in -layoutSubviews; a first layout that comes before the
    // notification reads a null one. So it is noted here and paid by
    // payOwedBecomeActive, straight after the callback.
    become_active_owed_ = UIApplication.sharedApplication.applicationState ==
                          UIApplicationStateActive;
}

// The guest's windows as they stand, held for as long as the list is: for a
// walk that runs the guest, which may let go of one (see takeDownWindowLetGo).
static NSArray<UIWindow*>* heldWindows(const std::vector<void*>& windows) {
    NSMutableArray* held = [NSMutableArray arrayWithCapacity:windows.size()];
    for (void* w : windows) [held addObject:(id)w];
    return held;
}

// The guest's visible windows, laid out now.
//
// Called where a device would already have laid them out and this host may
// not have: inside a wait that keeps the run loop from coming round (see
// pumpDuringGuestWait), and once the launch is over -- by the launcher, through
// +[Ios32Runtime layOutGuestWindows], after it has given the windows their
// place. On a device the launch callback, the didBecomeActive after it and the
// commit that lays the new window out are one turn of the run loop, so no
// timer the guest scheduled in either callback can fire before its views have
// had -layoutSubviews. Here UIKit lays the guest's window out when it next
// comes to it, which a timer can beat. A guest can make its game in its view's
// -layoutSubviews and draw it from a timer it schedules in
// -applicationDidBecomeActive:; the layout can come a few milliseconds after
// that callback, or the timer can come first and draw a game that does not
// exist yet.
//
// Not from the launch paths themselves, which is where it was first put. There
// the window still has the size and turn it was adopted with, and the launcher
// settles it -- the landscape screen, a quarter turn -- before the run loop
// comes round; laid out before that, the guest is laid out twice. A guest that
// starts its engine from its view's -layoutSubviews threw out of the second
// pass, on the turned window.
void ObjCBridge::layOutGuestWindows() {
    if (![NSThread isMainThread] || laying_out_guest_windows_) return;
    laying_out_guest_windows_ = true;
    // Held for the walk: the guest runs in it, and may let one go.
    for (UIWindow* win in heldWindows(guest_windows_)) {
        if (!win.hidden) [win layoutIfNeeded];
    }
    laying_out_guest_windows_ = false;
}

// The first picture of the guest's visible windows, drawn now.
//
// The other half of the commit layOutGuestWindows stands in for, and only for
// the launch: the launcher calls it straight after that, through
// +[Ios32Runtime layOutGuestWindows]. On a device the pass of the run loop the
// launch is in ends with the transaction committed -- every view laid out and
// then every layer that needs a picture displayed, so the first -drawRect: --
// before any timer the launch scheduled can fire on the next pass. Here the
// launch is run from wherever the launcher starts it, and where that is a
// block on the main queue the run loop goes round to its timers before it
// comes to the commit. A guest can start a thread in -viewDidLoad that sleeps
// until the end of its view's first -drawRect: has set a flag, and schedule
// a zero timer whose method sleeps, on the main thread, until that thread has
// finished: where the picture comes first all is well, and where the timer
// comes first no -drawRect: can ever follow it, and both sleep for good.
//
// The layers rather than +[CATransaction flush]: a flush commits the host's
// own windows as well and is not something to ask for from inside a guest
// call, which is where a launch that never returns is settled from. See
// displayLayersOwed. What is drawn here is what the commit would have drawn a
// moment later and no more, and a view drawn here through its -drawRect: owes
// the commit nothing: its layer has its picture and no longer asks for one.
//
// Not from a wait (see pumpDuringGuestWait), which lays out and stops there:
// the layout is all that one is known to be owed.
//
// A window the guest shows later, or gives a root later, needs nothing of
// this. It does so from a callback of its own, which UIKit runs in the place
// in the run loop a device ran it, and the commit follows where it always
// did; the launch is the one call into the guest that this host makes from
// somewhere else.
void ObjCBridge::displayGuestWindows() {
    if (![NSThread isMainThread] || laying_out_guest_windows_) return;
    // The same guard as the layout's, for the same reason: a -drawRect: that
    // waits must not be come back to from inside its own wait.
    laying_out_guest_windows_ = true;
    for (UIWindow* win in heldWindows(guest_windows_)) {
        if (!win.hidden) displayLayersOwed((void*)win.layer);
    }
    laying_out_guest_windows_ = false;
}

// The UIDeviceOrientationDidChangeNotification a listening guest is owed.
//
// The system had it waiting for an app by the time a launch was over: which
// way up the device is was known long before, and the event that says so was
// on the run loop's port as the loop first turned, ahead of any timer or
// display link the launch had started. A moment counted from the guest's call
// put it there too, for as long as a launch took longer than the moment. One
// that takes less has its first frame first, and a first frame can load for
// seconds. A game can show a sign-in screen at the end of that frame and give
// its window a new root controller from its handler for this notification:
// heard after the screen came up, the new root takes the screen away, and the
// game waits for the answer to it and draws nothing.
//
// So what the launch asked for is posted at the end of the launch, where
// something listens. Where nothing does yet -- the notifications begun and no
// observer added -- it waits for its moment, which is when it was always
// posted: the observer may be a controller that is yet to appear.
void ObjCBridge::tellTheOrientationTheLaunchAskedFor() {
    if (device_orientation_observed_ && !shut_down_ && !died_) payOwedOrientation();
}

void ObjCBridge::payOwedOrientation() {
    if (!device_orientation_owed_) return;
    device_orientation_owed_ = false;
    [[NSNotificationCenter defaultCenter]
        postNotificationName:UIDeviceOrientationDidChangeNotification
                      object:[UIDevice currentDevice]];
}

void ObjCBridge::payOwedBecomeActive() {
    if (!become_active_owed_) return;
    become_active_owed_ = false;
    if (shut_down_ || died_ || !launched_delegate_) return;
    NSLog(@"ios32: the host was active before this guest; posting the "
          @"didBecomeActive it would have had to itself");
    [[NSNotificationCenter defaultCenter]
        postNotificationName:UIApplicationDidBecomeActiveNotification
                      object:UIApplication.sharedApplication];
}
#endif

// See objc_bridge.h.
//
// Written against the four messages it sends rather than against CALayer, so
// that it is the same code under m32run, which has no UIKit and imports no
// QuartzCore: `m32run --firstdisplay` hands it layers of its own.
int displayLayersOwed(void* root) {
    if (!root) return 0;
    using Flag = BOOL (*)(id, SEL);
    using Do = void (*)(id, SEL);
    using List = NSArray* (*)(id, SEL);
    static const SEL is_hidden = sel_registerName("isHidden");
    static const SEL needs = sel_registerName("needsDisplay");
    static const SEL display = sel_registerName("displayIfNeeded");
    static const SEL sublayers = sel_registerName("sublayers");
    int displayed = 0;
    // Held while they wait their turn: a -drawRect: is the guest's code and
    // may take apart the tree this is walking.
    NSMutableArray* work = [[NSMutableArray alloc] initWithObjects:(id)root, nil];
    while (work.count) {
        id layer = [[work.lastObject retain] autorelease];
        [work removeLastObject];
        // Nothing under a hidden layer: it is not on the screen, a commit
        // owes it no picture the guest could be waiting for, and it keeps
        // what it needs for the commit that shows it.
        if (reinterpret_cast<Flag>(objc_msgSend)(layer, is_hidden)) continue;
        if (reinterpret_cast<Flag>(objc_msgSend)(layer, needs)) {
            reinterpret_cast<Do>(objc_msgSend)(layer, display);
            ++displayed;
        }
        // Read after the display, which is when the guest may have changed
        // them, and pushed back to front so the first is the next one drawn:
        // a parent before its children, and those in the order they lie.
        NSArray* subs = reinterpret_cast<List>(objc_msgSend)(layer, sublayers);
        for (id sub in [subs reverseObjectEnumerator]) [work addObject:sub];
    }
    [work release];
    return displayed;
}

#if TARGET_OS_IPHONE
// Gives the root controller's view, and the views of UIKit's that hold it, the
// size of the window, where they came up at `was` with it.
//
// A nib can hold a window nobody framed and its root controller, already
// connected. UIKit puts the controller's view in as the nib is read, at the
// size the window has then, the display's; and a new size for the window does
// not reach that far while it is on no scene. A game's GL view was left
// 874x402 in a window of 480x320 so, and the game drew for the first: the
// middle of its picture was at the corner of the screen.
//
// From the outside in, and only what has the window's old size: a view the
// guest has given one of its own keeps it, and what is in it.
static void layRootWithItsWindow(UIWindow* w, CGSize was) {
    @autoreleasepool {
        NSMutableArray<UIView*>* inwards = [NSMutableArray array];
        UIView* v = w.rootViewController.viewIfLoaded;
        for (; v && v != w; v = v.superview) [inwards insertObject:v atIndex:0];
        if (!v) return;
        for (UIView* held in inwards) {
            if (CGSizeEqualToSize(held.bounds.size, w.bounds.size)) continue;
            if (!CGSizeEqualToSize(held.bounds.size, was) ||
                !CGAffineTransformIsIdentity(held.transform))
                return;
            held.frame = CGRectMake(0, 0, w.bounds.size.width, w.bounds.size.height);
        }
    }
}

// The half of adopting a window that belongs to UIKit.
//
// Split out so it can be run on the main thread and nothing else has to be:
// every line of it reads or changes the window's scene, which is what UIKit
// refuses anywhere else, and the bookkeeping its caller does afterwards is
// this side's own and belongs on the thread that asked. See runOnMainThread.
static void adoptWindowOnScreen(UIWindow* w) {
    // Onto the scene the host is showing, and away from any other: having a
    // scene is not the same as having this one. A guest that names its display
    // the way its era did -- `window.screen = [UIScreen mainScreen]`, one line
    // after making the window, which is what Unity's DisplayConnection does --
    // comes away already belonging to a scene UIKit raised for that screen
    // rather than the one on the phone. Such a window is alive, key, laid out
    // and drawn nowhere, and every message the guest sends it goes on
    // succeeding, so nothing about it reads as a failure from either side.
    UIWindowScene* host = nil;
    for (UIScene* scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        if (scene.activationState != UISceneActivationStateForegroundActive &&
            UIApplication.sharedApplication.connectedScenes.count > 1) {
            continue;
        }
        host = (UIWindowScene*)scene;
        break;
    }
    if (host && w.windowScene != host) w.windowScene = host;
    // Nothing the guest draws may leave the screen it was told it has. On a
    // phone that costs nothing to enforce, because the screen is the edge of
    // the glass; here the guest's screen is a window occupying part of a much
    // larger one, and anything hanging over the edge lands on the launcher.
    // A splash film is the case that shows it: an AVPlayerLayer is given the
    // view's bounds and then fills them by aspect, and a film taller than the
    // rectangle it was handed spills over the top and bottom rather than being
    // cropped -- which on the 320x568 screen the app was drawn for would have
    // been off the glass entirely.
    w.clipsToBounds = YES;
    // And in the appearance every one of these apps was written in. A guest
    // that predates iOS 13 never names a colour's dark variant, but it does not
    // have to: UILabel's default ink is UIColor.labelColor, which is black or
    // white depending on the window's traits. A guest's narration can be a
    // UILabel laid over the GL view, and with `style dark` on the window it is
    // white ink on cream paper, drawn every frame and read as never drawn at
    // all.
    //
    // What put that window in dark was the launcher: it pinned the whole scene
    // dark for the length of a session, so the clock would stay legible over a
    // letterbox that was black. Neither of those is true any more -- the
    // letterbox is systemBackground and nothing forces an appearance; see
    // LauncherView's overlay -- which leaves this line doing more work rather
    // than less. The appearance now reaching the guest is the phone's own, and
    // a phone in dark mode is the ordinary case, not the launcher's doing.
    w.overrideUserInterfaceStyle = UIUserInterfaceStyleLight;
    // And with what it scrolls drawn to the edge.
    leaveEdgesInAlone(w);
    // And in a phone's environment, because a guest is a phone's app.
    //
    // UIKit builds its own furniture from the traits of the view it is in
    // rather than from anything the app says: on a tablet a UITabBarController
    // takes the tablet presentation, and in iOS 26 that is a container over
    // the content which answers the hit test itself. A guest's whole form is
    // then under it -- drawn, because the container is clear, and unreachable,
    // because a touch stops there. Every control ignores a tap while the
    // launcher's own way back, a window level higher, still works.
    //
    // Set on the window rather than on the controller, and here rather than
    // where the controller is adopted, because the guest builds its interface
    // inside this window and a trait that arrives afterwards is a trait the
    // views were not laid out against.
    //
    // The guest is told it is on a phone as well -- see the userInterfaceIdiom
    // answer in msgSend -- and the two are different halves. That one keeps
    // the app on the code paths it shipped; this one keeps UIKit's furniture
    // the shape those paths were written for. A guest's window is 320 points
    // wide whatever it is on, which is compact by every measure UIKit has.
    // A guest that runs as an iPad -- an iPad-only app, or a universal one on
    // an iPad -- has a window 768 points wide and an iPad's furniture, so it
    // is told so here as well; see guestIsPad.
    if (@available(iOS 17.0, *)) {
        const bool pad = guestIsPad();
        w.traitOverrides.userInterfaceIdiom = pad ? UIUserInterfaceIdiomPad
                                                  : UIUserInterfaceIdiomPhone;
        w.traitOverrides.horizontalSizeClass = pad ? UIUserInterfaceSizeClassRegular
                                                   : UIUserInterfaceSizeClassCompact;
    }
    // And with nothing of its own in it, if the guest never gave it a rectangle.
    //
    // `[[UIWindow alloc] init]` is `-[UIView init]` on the SDK these apps were
    // built against -- `initWithFrame:CGRectZero` -- so the window has no area
    // at all. Whatever it is painted cannot be seen; only the subviews hung
    // outside its bounds are, because a view does not clip them. An app of the
    // era could therefore treat such a window as a bare place to hang something
    // over everything else and never think about what colour it was. Modern
    // UIKit answers the same call with the real display's bounds and an opaque
    // system background, so a window meant to have no area arrives the size of
    // the phone with something in it.
    //
    // An achievement notice is the case that shows it. A social SDK's
    // notification view makes an `-init` window, paints it `redColor`, hangs a
    // 60-point banner on it and raises it above the game -- and here the red
    // has 402x874 to land in, so the moment an achievement is earned the
    // picture turns entirely red and stays red until the notice dismisses
    // itself. GuestChrome's fitNewWindows then fits it to the guest's
    // rectangle, which is the part of the display the player is looking at; the
    // note there records this as a case the size test excludes, which it
    // cannot, because the size the window arrives at is the host's and not the
    // guest's. Nothing about the red is the renderer's, which is why it happens
    // under both of them.
    //
    // That size is what tells the two kinds of window apart. A guest is told its
    // screen is the one it was drawn for -- see screenOverride, which answers
    // 320x480 unless the launcher names another of that era -- so a window the
    // size of the host's own display is one no guest could have asked for. The
    // area is UIKit's rather than the app's, and it is given back the only thing
    // the app can be sure of: nothing drawn in it.
    unsigned told_w = 0, told_h = 0;
    const char* told = screenOverride();
    UIWindowScene* on = host ? host : w.windowScene;
    CGSize display = on ? on.coordinateSpace.bounds.size : CGSizeZero;
    if (told && sscanf(told, "%ux%u", &told_w, &told_h) == 2 && display.width > 0 &&
        CGSizeEqualToSize(w.bounds.size, display) &&
        !CGSizeEqualToSize(display, CGSizeMake(told_w, told_h))) {
        w.backgroundColor = UIColor.clearColor;
        w.opaque = NO;
        // And given the size it was told about, because a window the guest
        // never framed is not always a window the guest does not use.
        // A guest can make one with -[UIWindow init], which UIKit sizes to the
        // real display, and then lay its whole interface out inside it -- a
        // navigation controller and its images, at coordinates chosen for the
        // 320x480 it was told about. Left at the host's size such a guest drew a
        // band across the top of a screen two and a half times too big, which
        // reads as a black screen. Resized here rather than in GuestChrome
        // because here is before the app has built anything into it: the
        // chrome's own resize comes after, and a subview laid out against the
        // old bounds stays the size it was.
        const CGRect told_frame = CGRectMake(0, 0, told_w, told_h);
        if (!CGRectEqualToRect(w.frame, told_frame)) w.frame = told_frame;
        layRootWithItsWindow(w, display);
        NSLog(@"ios32: a window the guest never framed came up %.0fx%.0f, which "
              @"is the host's own size and not the %ux%u it was told about; "
              @"cleared its background and gave it the size it was told",
              display.width, display.height, told_w, told_h);
    }
}
#endif


// Setting a guest's root controller, and why it is not done here.
//
// An app of this era ends its delegate with
// `[window addSubview:controller.view]` and leaves rootViewController nil, and
// the launcher adopts it afterwards -- see GuestChrome.adoptGuestRoots, which
// is where the whole of this now lives.
//
// It cannot be done at this end. -makeKeyAndVisible is intercepted before it
// is forwarded, which looks like the moment before anything appears, and it is
// not: adoptWindowOnScreen's first act is to give the window a scene, and
// giving a UIWindow a scene is what shows it. By the time anything here can
// test w.hidden it reads zero. Both halves of that were built and measured
// before being taken out again.
//
// What the assignment costs, and how it is paid, is written where it happens.

void ObjCBridge::adoptWindow(void* window) {
#if TARGET_OS_IPHONE
    UIWindow* w = (UIWindow*)window;
    if (!w) return;
    // And one the guest's appearance is applied in, before it is shown; see
    // keepGuestAppearanceIn.
    runOnMainThread(^{
        keepGuestAppearanceIn(w);
        adoptWindowOnScreen(w);
    });
    // Remembered, and retained, so the session can be taken off the screen
    // when it ends: the guest never tells anyone which windows are its, and it
    // is free to release one at any point before then.
    if (std::find(guest_windows_.begin(), guest_windows_.end(), window) ==
        guest_windows_.end()) {
        guest_windows_.push_back((void*)[w retain]);
        // A blank screen has too many explanations to guess between, and the
        // first three are here: whether a window arrived at all, whether it
        // brought a scene and a size with it, and which level the guest gave
        // it -- one below UIWindowLevelNormal is under the app's other
        // windows by the guest's own choice, and until the launcher's root
        // was moved out from between them it was under that as well.
        NSLog(@"ios32: adopted a %s of %.0fx%.0f at level %g%s",
              object_getClassName(w), w.bounds.size.width,
              w.bounds.size.height, (double)w.windowLevel,
              w.windowScene ? "" : ", belonging to no scene");
    }
#else
    (void)window;
#endif
}

// The film player's own window, as iPhone OS 3.1 and earlier had it.
//
// That player had no view to place: -play put the film full-screen in a window
// of MediaPlayer's own, over the app's, and that window was the second in
// -[UIApplication windows] and the key one while the film ran. An app laid its
// own controls over the film by adding them to it -- Apple's sample did, by
// -keyWindow, and many games by `windows objectAtIndex:1`, which with only the
// app's own window listed raised out of the launch. So the film's window is
// listed and key for as long as it is up, and the window that was key before
// is key again once it comes down.
void ObjCBridge::putUpSystemWindow(void* window) {
#if TARGET_OS_IPHONE
    if (!window) return;
    if (std::find(guest_windows_.begin(), guest_windows_.end(), window) != guest_windows_.end())
        return;
    adoptWindow(window);
    key_before_system_window_ = key_window_;
    key_window_ = window;
    // And shown, as the system showed it. A window a guest puts up comes
    // through -makeKeyAndVisible or -setHidden:NO, which reach UIKit; this one
    // is made here, and a new UIWindow is hidden until somebody says
    // otherwise -- a scene alone did not show it. The film played, its
    // chapters ran on the clock, and the screen was the app's own window
    // behind it, black, with the controls the game had laid over the film
    // never on it either. Not made key: UIKit's key window stays the
    // launcher's, and the guest is answered from key_window_ above.
    UIWindow* shown = (UIWindow*)window;
    runOnMainThread(^{
        const bool was_hidden = shown.hidden;
        shown.hidden = NO;
        NSLog(@"ios32: the system's window is shown%s",
              was_hidden ? " (it was still hidden)" : "");
    });
#else
    (void)window;
#endif
}

void ObjCBridge::takeDownSystemWindow(void* window) {
#if TARGET_OS_IPHONE
    auto it = std::find(guest_windows_.begin(), guest_windows_.end(), window);
    if (it == guest_windows_.end()) return;
    guest_windows_.erase(it);
    if (key_window_ == window) {
        key_window_ = std::find(guest_windows_.begin(), guest_windows_.end(),
                                key_before_system_window_) != guest_windows_.end()
                          ? key_before_system_window_
                          : nullptr;
    }
    key_before_system_window_ = nullptr;
    UIWindow* w = (UIWindow*)window;
    runOnMainThread(^{
        w.hidden = YES;
        w.windowScene = nil;
    });
    [w release];  // adoptWindow's
#else
    (void)window;
#endif
}

// A window the guest made, shown, and has given back its last reference to.
//
// A library of the era puts a panel up in a window of its own and takes it
// down by letting go of the window: `[[[self view] window] release]` at the
// end of the panel's fade, with nothing hidden and nothing removed first. On
// a device that release deallocated the window. The window left the screen,
// its subviews left the window, and the controller of a view in it was sent
// -viewDidDisappear: -- which is where such a library tells the app its
// panel is finished, and the app shows its own window again, hidden since
// before the panel came up.
//
// So it goes here (fw.window.end.*, tools/devprobe/cases/fw_window_end.m).
// This side has references of its own to it: the handle table's two, the one
// adoptWindow took, and UIKit's for the session's appearance. Where nobody
// but the guest has another they are given back first, and the release on its
// way, the guest's, deallocates the window: UIKit takes its views out of it,
// tells the controllers that somebody still holds, and one that only the
// window held goes with it. Kept to the session's end, as every window once
// was, a window kept its controllers too, and a library that makes its
// screens again once the old ones are gone showed them a single time.
//
// Somebody else often has one, for the turn: `[[[self view] window] release]`
// is a release of what -window has just put in a pool. Such a window is
// looked at at the end of the turn, when those have gone, and goes then, or
// at the end of whichever turn after it nobody has it any more; the
// application's windows are without it from the release on. See
// sweepWindowsLetGo.
//
// One that is still held at the end of that turn -- by a transition of
// UIKit's, or by the guest through a reference the ledger never heard of, a
// collection's say -- is taken from the screen all the same, with what the
// device showed of the -dealloc:
//
//   * the controllers in it are told they disappeared: the window's root, if
//     it has one, and the controller of each of its direct subviews, through
//     UIKit's own appearance transition, so that UIKit's record of each moves
//     with what the guest was told and one that was never told it appeared,
//     or has been told it went, is sent nothing;
//   * the window is hidden, through UIWindow's own -setHidden: and with the
//     guest's -viewWillDisappear: and -viewDidDisappear: not passed on for
//     the length of it, because hiding tells a root controller once more.
//
// The views stay in it, and a window hidden whole is put back whole if the
// guest turns out to hold it after all: it is listed with the windows hidden
// for having been emptied, so a root controller or a view given to it
// afterwards shows it again, and -makeKeyAndVisible and -setHidden:NO show it
// as they always did (see windowCameBack).
//
// Which release is the last is guestLetGoOfItsLast's to say, and it says so
// only of a window the guest made with +alloc, on a -release that reaches it
// now. A window that was never adopted is not on the screen and nothing is
// done. IOS32_RELEASED_WINDOW=0 turns all of it off.
void ObjCBridge::takeDownWindowLetGo(void* window) {
#if TARGET_OS_IPHONE
    if (!embedded_ || !window || shut_down_ || died_) return;
    static const bool off = [] {
        const char* v = getenv("IOS32_RELEASED_WINDOW");
        return v && *v == '0';
    }();
    if (off) return;
    if (std::find(guest_windows_.begin(), guest_windows_.end(), window) == guest_windows_.end())
        return;
    if (std::find(let_go_windows_.begin(), let_go_windows_.end(), window) !=
        let_go_windows_.end())
        return;
    let_go_windows_.push_back(window);
    any_window_let_go_.store(true, std::memory_order_release);
    if (key_window_ == window) key_window_ = nullptr;
    // Let go of on another thread: at the end of the main one's turn.
    if (![NSThread isMainThread]) return;
    // UIKit retains the window and leaves it to a pool as it is taken out of
    // the appearance, and each controller as it is asked for. In the turn's
    // pool they went at its end, after what the guest took apart next. The
    // views in it are another matter: a device left those to the turn's.
    std::vector<UIView*> views;
    @autoreleasepool {
        tableLetsGoOf(window);
        // Beside the reference whose release is on its way.
        if (windowIsHeldBeside(window, 1)) return;
        static std::atomic<int> said{0};
        if (said.fetch_add(1, std::memory_order_relaxed) < 4)
            NSLog(@"ios32: the guest gave back its last reference to a %s it made and had shown, "
                  @"and the window goes with it", object_getClassName((id)window));
        UIWindow* const w = (UIWindow*)window;
        for (UIView* sub in w.subviews) views.push_back([sub retain]);
        UIViewController* const root = w.rootViewController;
        if (root.isViewLoaded && root.view.window == w && root.view.superview != w)
            views.push_back([root.view retain]);
        hearTheWindowsEnd(window, false);
        forgetWindow(window);
        [(id)window release];  // adoptWindow's
    }
    for (UIView* v : views) [v autorelease];
#else
    (void)window;
#endif
}

// Whether anybody has a reference to one of the guest's windows beside this
// side -- adoptWindow's, and UIKit's for the session's appearance -- and
// `others` more. UIWindow's own count, so nothing of the guest's is run.
bool ObjCBridge::windowIsHeldBeside(const void* window, unsigned long others) const {
#if TARGET_OS_IPHONE
    static IMP count = class_getMethodImplementation([UIWindow class], @selector(retainCount));
    const bool in_appearance = std::find(appearance_windows_.begin(), appearance_windows_.end(),
                                         window) != appearance_windows_.end();
    return ((NSUInteger(*)(id, SEL))count)((id)window, @selector(retainCount)) >
           others + 1 + (in_appearance ? 1 : 0);
#else
    (void)window, (void)others;
    return true;
#endif
}

// Everything kept of a window by its address, which another may be given once
// it has gone. The reference adoptWindow took is the caller's to give back.
void ObjCBridge::forgetWindow(void* window) {
    for (std::vector<void*>* list :
         {&guest_windows_, &emptied_windows_, &let_go_windows_, &let_go_told_})
        list->erase(std::remove(list->begin(), list->end(), window), list->end());
    if (key_window_ == window) key_window_ = nullptr;
    if (key_before_system_window_ == window) key_before_system_window_ = nullptr;
    forgetARootTheLauncherAdopted(window);
    endGuestAppearanceIn(window);
}

// What the controllers in a window are told as it goes.
//
// On a device one that somebody still held was told -viewWillDisappear: and
// -viewDidDisappear: inside the window's last release, and one that only the
// window held was told nothing: it was deallocated
// (fw.window.end.root, .root.held, .view.held). Today's UIKit tells a window's
// root from inside UIWindow's -dealloc, before it lets go of it, whether it
// is about to go or not, and the controller of a view the guest added to the
// window by hand nothing at all.
//
// So what UIKit says while the window goes is kept back (waitsForAWindowsEnd),
// and once it has gone each of its controllers that is still there is told:
// what was kept back, or, where nothing was, through UIKit's own transition.
// `told`: hideWindowLetGo has told them, and they are told nothing now.
void ObjCBridge::hearTheWindowsEnd(void* window, bool told) {
#if TARGET_OS_IPHONE
    static IMP presented_by =
        class_getMethodImplementation([UIViewController class], @selector(presentedViewController));
    static IMP children_of =
        class_getMethodImplementation([UIViewController class], @selector(childViewControllers));
    UIWindow* w = (UIWindow*)window;
    auto ending = std::make_unique<WindowEnding>();
    WindowEnding* into = ending.get();
    into->told = told;
    // Bounded, so a chain that came round to itself ends.
    std::vector<std::pair<UIViewController*, bool>> look;
    if (UIViewController* root = w.rootViewController) look.push_back({root, true});
    for (UIView* sub in w.subviews) {
        id owner = sub.nextResponder;
        if ([owner isKindOfClass:[UIViewController class]]) look.push_back({owner, true});
    }
    for (size_t i = 0; i < look.size() && into->shown.size() < 64; ++i) {
        const auto [c, hung] = look[i];
        bool known = false;
        for (const auto& s : into->shown) known = known || s->controller == (const void*)c;
        if (known) continue;
        auto s = std::make_unique<WindowEnding::Shown>();
        s->controller = (const void*)c;
        s->hung = hung;
        nameWeakly(&s->weak, (void*)c);
        into->shown.push_back(std::move(s));
        if (UIViewController* p = ((id(*)(id, SEL))presented_by)(c, @selector(presentedViewController)))
            look.push_back({p, false});
        for (UIViewController* child in
             ((NSArray * (*)(id, SEL))children_of)(c, @selector(childViewControllers)))
            look.push_back({child, false});
    }
    windows_ending_.push_back(std::move(ending));
    static const char kEndKey = 0;
    Ios32WindowEnd* end = [[Ios32WindowEnd alloc] init];
    end->end_generation = bridgeGeneration();
    end->end_of = into;
    objc_setAssociatedObject(w, &kEndKey, end, OBJC_ASSOCIATION_RETAIN);
    [end release];
#else
    (void)window, (void)told;
#endif
}

bool ObjCBridge::waitsForAWindowsEnd(const void* controller, const std::string& selector) {
    if (windows_ending_.empty()) return false;
    const bool will = selector == "viewWillDisappear:";
    if (!will && selector != "viewDidDisappear:") return false;
    for (const auto& ending : windows_ending_) {
        for (const auto& s : ending->shown) {
            if (s->controller != controller) continue;
            (will ? s->will : s->did) = true;
            return true;
        }
    }
    return false;
}

void ObjCBridge::windowHasEnded(const void* which) {
#if TARGET_OS_IPHONE
    const auto it = std::find_if(windows_ending_.begin(), windows_ending_.end(),
                                 [&](const auto& e) { return e.get() == which; });
    if (it == windows_ending_.end()) return;
    // Out of the list first: what is said below is to be heard.
    const std::unique_ptr<WindowEnding> ending = std::move(*it);
    windows_ending_.erase(it);
    for (const auto& s : ending->shown) {
        UIViewController* c = (UIViewController*)namedRetained(&s->weak);
        nameWeakly(&s->weak, nullptr);
        if (!c) continue;
        if (!shut_down_ && !died_ && !ending->told) {
            if (s->will) [c viewWillDisappear:NO];
            if (s->did) [c viewDidDisappear:NO];
            if (s->hung && !s->will && !s->did) {
                [c beginAppearanceTransition:NO animated:NO];
                [c endAppearanceTransition];
            }
        }
        [c release];
    }
#else
    (void)which;
#endif
}

// The end of a main turn, after the handle table's own: the windows let go of
// that nobody else has now go, and one somebody still has is taken from the
// screen, once. See takeDownWindowLetGo.
void ObjCBridge::sweepWindowsLetGo() {
#if TARGET_OS_IPHONE
    // One whose end did not come with the release that was its last: a window
    // of the guest's own whose -dealloc does not end in UIKit's, say.
    while (!windows_ending_.empty()) windowHasEnded(windows_ending_.front().get());
    if (!any_window_let_go_.load(std::memory_order_acquire) || shut_down_ || died_) return;
    std::vector<std::pair<void*, bool>> go;  // and whether its controllers have been told
    std::vector<void*> held;
    {
        const BridgeSection section(*this);
        for (void* w : let_go_windows_) {
            if (!windowIsHeldBeside(w, 0)) {
                go.push_back({w, std::find(let_go_told_.begin(), let_go_told_.end(), w) !=
                                     let_go_told_.end()});
            } else if (std::find(let_go_told_.begin(), let_go_told_.end(), w) ==
                       let_go_told_.end()) {
                held.push_back((void*)[(id)w retain]);
                let_go_told_.push_back(w);
            }
        }
        @autoreleasepool {
            for (const auto& [w, told] : go) forgetWindow(w);
        }
        any_window_let_go_.store(!let_go_windows_.empty(), std::memory_order_release);
    }
    // Outside the section, because both run the guest: a window's end is that
    // of the controllers only it held.
    for (const auto& [w, told] : go) {
        @autoreleasepool {
            hearTheWindowsEnd(w, told);
        }
        [(id)w release];
    }
    for (void* w : held) {
        @autoreleasepool {
            hideWindowLetGo(w);
        }
        [(id)w release];
    }
#endif
}

// The root controllers the launcher gave the guest's windows, once the guest has
// let go of them.
//
// A window of the time had no root. An app put a controller's view straight into
// it, and the controller was the app's alone: one that let go of itself at the
// end of a fade was deallocated there, and took its view out of the window in
// its -dealloc. Here the launcher makes such a controller the window's root (see
// GuestTransition.adoptGuestRoots), and a window holds its root. So the
// controller stayed, with its panel over the game; and one whose view the app
// had taken out for the next screen's stayed as well, its -dealloc never run and
// the window's root for good.
//
// So the references are looked at at the end of a turn. Where there are none but
// UIKit's, for a root, the window's root is taken off it, with the view left
// where it is, as a device left it, any other controller's too, and nothing said
// of an appearance; and the controller goes.
//
// How many are UIKit's is not written anywhere. For the root of a window that is
// shown, with no presentation and no transition under way, it was three on iOS
// 16.4 and two on iOS 27.3. More are held at other times, and then the controller
// is left alone. UIKit has some of a root just taken off as well, until it has
// drawn, so whether it went is asked a moment later, and until then the launcher
// does not make it a root again (see rootIsLetGo). Where it did not go, somebody
// had a reference after all: what is left tells how many UIKit's were, which is
// what is counted from then on, and that controller is not tried a second time.
// IOS32_ADOPTED_ROOT_GOES=0 leaves every one to the session's end.
void ObjCBridge::sweepRootsLetGo() {
#if TARGET_OS_IPHONE
    if (!embedded_ || shut_down_ || died_) return;
    if (rootsTheLauncherAdopted().empty() && roots_let_go_.empty()) return;
    static const bool off = [] {
        const char* v = getenv("IOS32_ADOPTED_ROOT_GOES");
        return v && *v == '0';
    }();
    if (off) return;
    static NSUInteger uikits = [] {
        if (@available(iOS 17.0, *)) return 2;
        return 3;
    }();
    static const IMP count =
        class_getMethodImplementation([UIViewController class], @selector(retainCount));
    const auto references = [](id c) {
        return ((NSUInteger (*)(id, SEL))count)(c, @selector(retainCount));
    };
    constexpr double kUntilUIKitHasDrawn = 0.3;
    const CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    bool settle = false;
    // The ones taken off before: gone, or somebody's.
    std::vector<std::unique_ptr<RootLetGo>> waiting;
    waiting.swap(roots_let_go_);
    for (auto& was : waiting) {
        id const still = (id)namedRetained(&was->weak);
        if (still && now - was->when < kUntilUIKitHasDrawn) {
            [still release];
            roots_let_go_.push_back(std::move(was));
            continue;
        }
        settle = true;
        if (!still) continue;
        const NSUInteger others = references(still) - 1;
        if (others && others < was->had) uikits = std::min(uikits, was->had - others);
        roots_kept_.insert((const void*)still);
        NSLog(@"ios32: ...but the %s is somebody's yet: it had %lu references, and has %lu",
              object_getClassName(still), (unsigned long)was->had, (unsigned long)others);
        nameWeakly(&was->weak, nullptr);
        [still release];
    }
    std::vector<std::pair<UIWindow*, UIViewController*>> go;
    for (const auto& [window, controller] : rootsTheLauncherAdopted()) {
        UIWindow* const w = (UIWindow*)window;
        if (std::find(guest_windows_.begin(), guest_windows_.end(), window) == guest_windows_.end())
            continue;
        bool is_root = false;
        @autoreleasepool {
            is_root = !w.hidden && w.rootViewController == (id)controller;
        }
        // One of a class that counts its own references is nobody's to judge.
        if (is_root && !roots_kept_.count(controller) &&
            class_getMethodImplementation(object_getClass((id)controller), @selector(retain)) ==
                class_getMethodImplementation([UIViewController class], @selector(retain)) &&
            references((id)controller) <= uikits)
            go.push_back({w, (UIViewController*)controller});
    }
    for (const auto& [w, c] : go) {
        auto gone = std::make_unique<RootLetGo>();
        gone->controller = (const void*)c;
        gone->had = references(c);
        gone->when = now;
        nameWeakly(&gone->weak, (void*)c);
        roots_let_go_.push_back(std::move(gone));
        [w retain];
        [c retain];
        @autoreleasepool {
            UIView* const v = c.viewIfLoaded;
            UIView* top = v;
            while (top && top.superview != w) top = top.superview;
            const NSUInteger at = top ? [w.subviews indexOfObjectIdenticalTo:top] : 0;
            const CGPoint centre =
                top ? [w convertPoint:v.center fromView:v.superview] : CGPointZero;
            // UIKit takes the other controllers' views out of the window with it.
            std::vector<std::pair<UIView*, NSUInteger>> beside;
            NSArray* const before = w.subviews;
            for (UIView* s in before)
                if (s != top && [s.nextResponder isKindOfClass:[UIViewController class]])
                    beside.push_back({s, [before indexOfObjectIdenticalTo:s]});
            controllersAreMoved((void*)w);
            // Its own too where the guest has taken that view out already.
            moved_.insert((const void*)c);
            const bool quiet = quietDisappearance();
            setQuietDisappearance(true);
            static const IMP unroot =
                class_getMethodImplementation([UIWindow class], @selector(setRootViewController:));
            ((void (*)(id, SEL, id))unroot)(w, @selector(setRootViewController:), nil);
            if (top && v.superview != w) {
                [w insertSubview:v atIndex:std::min(at, w.subviews.count)];
                v.center = centre;
            }
            for (const auto& [s, was] : beside)
                if (s.superview != w) [w insertSubview:s atIndex:std::min(was, w.subviews.count)];
            setQuietDisappearance(quiet);
            forgetARootTheLauncherAdopted((const void*)w);
            static std::atomic<int> said{0};
            if (said.fetch_add(1, std::memory_order_relaxed) < 8)
                NSLog(@"ios32: the guest has let go of a %s the launcher had made a window's root; "
                      @"it goes, and the window is without one",
                      object_getClassName(c));
        }
        // Its -dealloc is the guest's code, as at any release.
        @autoreleasepool {
            [c release];
        }
        [w release];
    }
    // A turn to ask in, should nothing else make one.
    if (!go.empty())
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                     (int64_t)((kUntilUIKitHasDrawn + 0.05) * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{});
    if (settle && g_root_let_go_hook) g_root_let_go_hook();
#endif
}

// Whether this is a controller just taken off its window because the guest has
// let go of it, and not gone yet: not one to make a root again.
bool ObjCBridge::rootIsLetGo(const void* controller) const {
    for (const auto& r : roots_let_go_)
        if (r->controller == controller) return true;
    return false;
}

// What a device showed of a window's -dealloc, done to one that something
// still holds. See takeDownWindowLetGo.
void ObjCBridge::hideWindowLetGo(void* window) {
#if TARGET_OS_IPHONE
    UIWindow* w = (UIWindow*)window;
    ObjCBridge* self_bridge = this;
    std::vector<void*>* hidden_here = &emptied_windows_;
    runOnMainThread(^{
        // One controller at a time, found again each time round: telling one
        // runs the guest, which may take a view out or let another
        // controller go. Named by address and never held, because they are
        // the guest's.
        std::vector<const void*> told;
        auto next = [&]() -> UIViewController* {
            auto fresh = [&](id c) {
                return c && [c isKindOfClass:[UIViewController class]] &&
                       std::find(told.begin(), told.end(), (const void*)c) == told.end();
            };
            if (fresh(w.rootViewController)) return w.rootViewController;
            for (UIView* sub in w.subviews) {
                id owner = sub.nextResponder;
                if (fresh(owner)) return (UIViewController*)owner;
            }
            return nil;
        };
        while (told.size() < 16) {
            UIViewController* gone = next();
            if (!gone) break;
            told.push_back((const void*)gone);
            [gone beginAppearanceTransition:NO animated:NO];
            [gone endAppearanceTransition];
        }
        const bool was_shown = !w.hidden;
        if (was_shown) {
            IMP hide = class_getMethodImplementation([UIWindow class], @selector(setHidden:));
            const bool quiet = self_bridge->quietDisappearance();
            self_bridge->setQuietDisappearance(true);
            ((void (*)(id, SEL, BOOL))hide)(w, @selector(setHidden:), YES);
            self_bridge->setQuietDisappearance(quiet);
            const BridgeSection section(*self_bridge);
            if (std::find(hidden_here->begin(), hidden_here->end(), (void*)w) ==
                hidden_here->end())
                hidden_here->push_back((void*)w);
        }
        NSLog(@"ios32: the guest gave back its last reference to a %s it made and "
              @"had shown, and something still holds it; "
              @"%zu controller(s) in it are told they disappeared%s",
              object_getClassName(w), told.size(),
              was_shown ? " and it is hidden" : " (it was hidden already)");
    });
#else
    (void)window;
#endif
}

// A window let go of that the guest shows again. It held it after all, by a
// reference the ledger did not count, and showing it is UIKit's or the
// emptied window's rule; here it is only a window that may be key again.
void ObjCBridge::windowCameBack(void* window) {
    for (std::vector<void*>* list : {&let_go_windows_, &let_go_told_})
        list->erase(std::remove(list->begin(), list->end(), window), list->end());
}

int ObjCBridge::registerGuestClasses(const Image& img) {
    img_ = &img;
    // The trap histogram used to be sized here. It is built in the constructor
    // now, beside the classification it is indexed by -- see classifyImports --
    // because the interpreter is handed a pointer to its storage and a vector
    // that was swapped afterwards left that pointer naming a buffer that had
    // been freed. Which is not hypothetical: m32run runs the image's static
    // initialisers before it registers any class, and those are guest code,
    // which traps.
    // Which app's classes these are, rather than which session's. The bundle
    // path is what tells two apps in one host apart; a host that runs a single
    // image never sets one and gets the same realm every time, which for a
    // process with one session is the same thing.
    class_realm_ = &g_realms[guest_bundle_path_];
    int made = 0;
    registering_ = true;
    // Every loaded image's classes, not just the executable's. A Swift app's
    // libraries define classes of their own -- SwiftObject and the native
    // array and dictionary bases live in libswiftCore -- and a guest that
    // sends a message to one of those was answered with "guest bytes rather
    // than an object" until they were registered too.
    struct Listed { const ImageSection* list; uint32_t slide; };
    std::vector<Listed> lists;
    for (const auto& [image, slide] : loader_.images()) {
        if (const ImageSection* l =
                image->findSection("__DATA", "__objc_classlist")) {
            lists.push_back({l, slide});
        }
    }
    if (lists.empty()) {
        if (const ImageSection* l = img.findSection("__DATA", "__objc_classlist"))
            lists.push_back({l, 0});
    }
    for (const Listed& entry : lists) {
    const ImageSection* list = entry.list;
    for (uint32_t i = 0; list && i < list->size / 4; ++i) {
        uint32_t guest_class = memory_.read<uint32_t>(list->addr + entry.slide + i * 4);
        if (!guest_class || !memory_.isMapped(guest_class)) continue;
        if (materialiseClass(guest_class, img, 0)) {
            ++made;
        } else {
            uint32_t ro = memory_.read<uint32_t>(guest_class + kClassData) & ~3u;
            std::string name = memory_.isMapped(ro)
                                   ? guestString(memory_.read<uint32_t>(ro + kRoName))
                                   : "?";
            unregistered_.push_back(name);
        }
    }
    }
    // Inside the window, where nothing this side does can send a message: a
    // category names its class rather than defining it, and the one it names is
    // as likely to be further down the list as behind it -- `GameLayer
    // (Positions)` is written before `GameLayer` itself appears. Every class
    // is standing by the time the first category is read.
    attachGuestCategories(img);
    registering_ = false;
    // A method with no trampoline is one the frameworks cannot reach at all, so
    // the count is worth a line even when it is zero: a blank view with a
    // drawRect: the guest never sees looks the same as one that draws nothing.
    NSLog(@"ios32: %u trampolines, %u signatures without one", trampolines_,
          trampolines_failed_);
    // Which of the guest's classes have a method IOS32_SELWATCH names: a send that is
    // refused because its receiver has none says nothing of where it is.
    for (const std::string& name : watchedSends()) {
        std::string who;
        for (const auto& [key, imp] : guest_imps_)
            if (name == sel_getName((SEL)key.second))
                who += std::string(who.empty() ? "" : ", ") + (class_isMetaClass((Class)key.first) ? "+" : "-") +
                       class_getName((Class)key.first);
        NSLog(@"ios32: sel: %s is a method of %s", name.c_str(), who.empty() ? "no class of the guest's" : who.c_str());
    }
    if (!guest_initialisers_.empty()) {
        NSLog(@"ios32: %zu guest classes have a +initialize", guest_initialisers_.size());
    }
    return made;
}

void* ObjCBridge::materialiseForProbe(uint32_t guest_class, const Image& img) {
    if (!class_realm_) class_realm_ = &g_realms[guest_bundle_path_];
    const bool was = registering_;
    registering_ = true;
    void* made = materialiseClass(guest_class, img, 0);
    registering_ = was;
    return made;
}

// The image's +load methods, as dyld would run them.
//
// Nothing ran them. A class with +load is one the compiler lists in
// __objc_nlclslist, a category with one in __objc_nlcatlist, and on a device
// both are run as the image loads -- every class's after its superclass's,
// the categories after the classes, all of it before the image's C++
// initialisers. Here the classes were built and the categories attached and
// the method itself never sent, so a library that keeps its tables in statics
// it fills in +load found them nil: JSONModel had no primitive types and no
// value transformer, and refused its first model's float property as a type it
// did not support.
//
// Read off the method lists, as the titled-section check reads them, so no
// class is asked anything; a class's +load is its metaclass's own, never an
// inherited one, which is exactly what one list holds.
std::vector<std::pair<uint32_t, uint32_t>> ObjCBridge::guestLoadMethods(const Image& img, uint32_t slide) {
    std::vector<std::pair<uint32_t, uint32_t>> out;
    auto loadIn = [&](uint32_t list) -> uint32_t {
        if (!list || !memory_.isMapped(list) ||
            static_cast<uint64_t>(list) + 8 > memory_.regionEnd(list))
            return 0;
        const uint32_t entsize = memory_.read<uint32_t>(list) & 0xFFFCu;
        const uint32_t count = memory_.read<uint32_t>(list + 4);
        if (entsize < 12 || count > 65536) return 0;
        for (uint32_t i = 0; i < count; ++i) {
            const uint32_t rec = list + 8 + i * entsize;
            if (static_cast<uint64_t>(rec) + 12 > memory_.regionEnd(rec)) break;
            if (guestString(memory_.read<uint32_t>(rec)) == "load")
                return memory_.read<uint32_t>(rec + 8);
        }
        return 0;
    };
    auto classLoad = [&](uint32_t cls) -> uint32_t {
        if (!cls || static_cast<uint64_t>(cls) + kClassData + 4 > memory_.regionEnd(cls)) return 0;
        const uint32_t meta = memory_.read<uint32_t>(cls);
        if (!meta || isHandle(meta) ||
            static_cast<uint64_t>(meta) + kClassData + 4 > memory_.regionEnd(meta))
            return 0;
        const uint32_t ro = memory_.read<uint32_t>(meta + kClassData) & ~3u;
        if (!ro || static_cast<uint64_t>(ro) + kRoMethods + 4 > memory_.regionEnd(ro)) return 0;
        return loadIn(memory_.read<uint32_t>(ro + kRoMethods));
    };
    std::unordered_set<uint32_t> listed, done;
    std::vector<uint32_t> classes;
    if (const ImageSection* l = img.findSection("__DATA", "__objc_nlclslist")) {
        for (uint32_t i = 0; i < l->size / 4; ++i) {
            const uint32_t cls = memory_.read<uint32_t>(l->addr + slide + i * 4);
            if (cls && listed.insert(cls).second) classes.push_back(cls);
        }
    }
    // Superclass first, as call_load_methods schedules it: a listed class
    // whose superclass is also listed waits for it.
    std::function<void(uint32_t, int)> schedule = [&](uint32_t cls, int depth) {
        if (!cls || depth > 64 || done.count(cls)) return;
        if (static_cast<uint64_t>(cls) + kClassSuperclass + 4 <= memory_.regionEnd(cls)) {
            const uint32_t super = memory_.read<uint32_t>(cls + kClassSuperclass);
            if (listed.count(super)) schedule(super, depth + 1);
        }
        done.insert(cls);
        if (const uint32_t imp = classLoad(cls)) out.push_back({cls, imp});
    };
    for (uint32_t cls : classes) schedule(cls, 0);
    if (const ImageSection* l = img.findSection("__DATA", "__objc_nlcatlist")) {
        for (uint32_t i = 0; i < l->size / 4; ++i) {
            const uint32_t cat = memory_.read<uint32_t>(l->addr + slide + i * 4);
            if (!cat || memory_.regionEnd(cat) - cat < kCategorySize) continue;
            const uint32_t imp = loadIn(memory_.read<uint32_t>(cat + kCategoryClassMethods));
            // The class the category is on, in the word the guest uses for it:
            // its own class_t, or the handle the bind wrote for a host class.
            const uint32_t cls = memory_.read<uint32_t>(cat + kCategoryClass);
            if (imp && cls && !Loader::isTrap(cls)) out.push_back({cls, imp});
        }
    }
    return out;
}

int ObjCBridge::attachGuestCategories(const Image& img) {
    int attached = 0, found = 0, methods = 0, properties = 0, orphaned = 0;
    // Both lists, and each category only once. `__objc_nlcatlist` is the subset
    // whose categories define a +load, which on a device decides only *when*
    // they are attached -- before the image's own load methods run rather than
    // after -- and every one of them is in `__objc_catlist` as well. Nothing
    // here runs a +load, for categories or for classes, so the distinction has
    // no consequence and the second list is read purely so that a compiler that
    // ever emits one without the other cannot drop a category on the floor.
    std::unordered_set<uint32_t> seen;
    // Every loaded image's lists, not just the executable's, for the same
    // reason registerGuestClasses walks every classlist. What Swift writes as
    // `extension` compiles to a category, and libswiftCore keeps the entire
    // NSArray core of its own array classes in one -- count, objectAtIndex:,
    // getObjects:range:, fast enumeration, copyWithZone: -- attached to
    // _SwiftNativeNSArrayWithContiguousStorage. While only the app's list was
    // read, those five methods existed nowhere, and every bridged Swift array
    // was an NSArray subclass with none of NSArray's primitives: the abstract
    // class raised on the first element access, which for a guest can be
    // CoreBluetooth copying the options dictionary it had just been handed. The
    // overlays extend host classes the same way -- NSError's _domain and _code,
    // NSObject's hashValue -- and those attach through the same door the app's
    // own categories on framework classes do.
    struct Listed { const ImageSection* list; uint32_t slide; };
    std::vector<Listed> lists;
    for (const auto& [image, slide] : loader_.images()) {
        for (const char* section : {"__objc_catlist", "__objc_nlcatlist"}) {
            if (const ImageSection* l = image->findSection("__DATA", section))
                lists.push_back({l, slide});
        }
    }
    if (lists.empty()) {
        for (const char* section : {"__objc_catlist", "__objc_nlcatlist"}) {
            if (const ImageSection* l = img.findSection("__DATA", section))
                lists.push_back({l, 0});
        }
    }
    for (const Listed& entry : lists) {
        const ImageSection* list = entry.list;
        for (uint32_t i = 0; i < list->size / 4; ++i) {
            uint32_t cat = memory_.read<uint32_t>(list->addr + entry.slide + i * 4);
            // Bounded before the struct is read rather than after: a null entry
            // would name the base of the guest window and read six pointers'
            // worth of whatever the image begins with.
            if (!cat || memory_.regionEnd(cat) - cat < kCategorySize) continue;
            if (!seen.insert(cat).second) continue;
            ++found;

            std::string name = guestString(memory_.read<uint32_t>(cat + kCategoryName));
            uint32_t cls_field = memory_.read<uint32_t>(cat + kCategoryClass);
            // The same two shapes the superclass field comes in: a handle the
            // class binding wrote for a class the host owns, or the address of
            // a class_t in this image. Asked as a class and only as a class --
            // a raw address that is neither is guest bytes, and the runtime's
            // first question about those is a fault this side cannot report.
            Class target = isHandle(cls_field)
                               ? (Class)objectFor(cls_field)
                               : (Class)classForGuestAddress(cls_field);
            if (!target || !object_isClass((id)target)) {
                // A framework this host does not have, or a guest class whose
                // own superclass was missing -- and the app will go on sending
                // these methods either way, so which class it was is the part
                // worth saying. A missing framework class kept the import trap
                // that names it; a guest class that failed to materialise still
                // has its own class_t to read a name out of.
                std::string missing = "?";
                if (Loader::isTrap(cls_field)) {
                    uint32_t idx = loader_.importIndexForTrap(cls_field);
                    if (idx < loader_.imports().size()) {
                        missing = loader_.imports()[idx].symbol;
                    }
                } else if (!isHandle(cls_field) &&
                           memory_.regionEnd(cls_field) - cls_field > kClassData) {
                    uint32_t ro = memory_.read<uint32_t>(cls_field + kClassData) & ~3u;
                    if (memory_.regionEnd(ro) - ro > kRoName) {
                        missing = guestString(memory_.read<uint32_t>(ro + kRoName));
                    }
                }
                ++orphaned;
                if (orphaned <= 20) {
                    NSLog(@"ios32: category %s (%s) has no class to attach to",
                          missing.c_str(), name.c_str());
                }
                continue;
            }
            // A class the guest did not define makes ordinary native instances,
            // which never had a guest address; the message path has to know
            // that before it takes one for the leftover of a dead session.
            // A shadow counts the same as a handle here: both mean the
            // class is one this side owns and its instances never had a guest
            // address. Testing only for a handle stopped recognising them the
            // moment class binds started writing stand-ins, and every guest
            // category on a framework class was then declined as a finished
            // session's leftover -- an -[NSString isNotEmpty] of the guest's
            // own among them, which is what its analytics SDK asks before it
            // will believe the key it just read out of the plist.
            if (isHandle(cls_field) || shadow_addrs_.count(cls_field)) {
                category_hosts_.insert((const void*)target);
            }
            const int before = methods;
            methods += addGuestMethods((void*)target,
                                       memory_.read<uint32_t>(cat + kCategoryMethods),
                                       false, true);
            methods += addGuestMethods((void*)target,
                                       memory_.read<uint32_t>(cat + kCategoryClassMethods),
                                       true, true);
            // And its properties. A category's @property is only a declaration
            // until something asks the runtime for it -- and CALayer does: it
            // makes the accessors of a @dynamic property itself, in
            // +resolveInstanceMethod:, from the property it finds. A guest may
            // declare one that way in a category on CALayer; left off the host
            // class, its layers answered "unknown selector" to their own getter
            // in -display.
            properties += addGuestPropertyList(
                (void*)target, memory_.read<uint32_t>(cat + kCategoryInstanceProperties), true);
            // IOS32_CATWATCH=<part of a name>: where a category went, for one
            // whose methods a send then cannot find.
            static const char* catwatch = getenv("IOS32_CATWATCH");
            if (__builtin_expect(catwatch != nullptr, 0) &&
                (strstr(name.c_str(), catwatch) ||
                 strstr(class_getName((Class)target), catwatch))) {
                NSLog(@"ios32: category %s on %s (%p, field %#x): %d methods",
                      name.c_str(), class_getName((Class)target), target, cls_field,
                      methods - before);
            }
            ++attached;
        }
    }
    // Worth a line even at zero, for the same reason the trampoline count is:
    // an app whose categories were never read looks exactly like an app that
    // has none, right up until the first selector it cannot find.
    NSLog(@"ios32: %d of %d categories attached, %d methods, %d properties", attached,
          found, methods, properties);
    return attached;
}
