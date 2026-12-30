// Part of core/host/guest_runtime.mm: Ios32Runtime: +launch: and the camera question before it.
+ (void)settleCameraAccessFor:(Ios32AppEntry*)app then:(void (^)(void))start {
    AVAuthorizationStatus status =
        [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeVideo];
    // Everything but an undecided camera starts at once. Granted needs no
    // dialog; refused and restricted are settled answers that only Settings
    // can revisit, so there is nothing to put and nothing to wait for -- the
    // guest is started and finds no cameras, which is the truth about the
    // phone it is running on.
    if (status != AVAuthorizationStatusNotDetermined ||
        !guestWantsCamera(app.directory)) {
        start();
        return;
    }

    // The file is opened here and not left to `launch:`, because on a cold
    // start this is the first thing the process says, and where the answer
    // falls against the guest's own lines is the whole question.
    redirectLogToFile();
    logf("ios32: %s wants a camera; asking before it starts",
         app.identifier.UTF8String);
    // Whichever of the answer and the deadline comes first starts the guest,
    // and the other finds it already started.
    __block BOOL started = NO;
    void (^once)(void) = ^{
        if (started) return;
        started = YES;
        start();
    };
    [AVCaptureDevice requestAccessForMediaType:AVMediaTypeVideo
                             completionHandler:^(BOOL granted) {
                                 // The answer comes back on a queue of
                                 // AVFoundation's choosing, and a launch is a
                                 // main-thread affair from its first line.
                                 dispatch_async(dispatch_get_main_queue(), ^{
                                     logf("ios32: camera %s",
                                          granted ? "granted" : "refused");
                                     once();
                                 });
                             }];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                 (int64_t)(kCameraAnswerWait * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
                       if (!started) {
                           logf("ios32: nobody answered about the camera; "
                                "starting without one");
                       }
                       once();
                   });
}

+ (Ios32JitState*)jitState {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        // The wait's own thread says so when a debugger has attached and
        // the state is another; the launcher hears it on the main thread.
        // Said before the state is made, which is what starts that thread.
        jitStateOnChange([] {
            dispatch_async(dispatch_get_main_queue(), ^{
                [NSNotificationCenter.defaultCenter postNotificationName:Ios32JitStateDidChangeNotification
                                                                  object:nil];
            });
        });
#if IOS32_JIT
        // The state's line and every line of its making go to the log from
        // here, in a build with the JIT, and not from the first launch of a
        // guest: what the making of the state does is said a line a step,
        // and on a device that is over -- or has killed the process --
        // before anything is launched. The file itself was opened before
        // main (logFromTheStart).
        redirectLogToFile();
#endif
    });
    const JitState state = jitState();
    return [[[Ios32JitState alloc] initWithState:state] autorelease];
}

+ (BOOL)launch:(Ios32AppEntry*)app
        engine:(Ios32Engine)engine
      renderer:(Ios32Renderer)renderer
  audioBackend:(Ios32AudioBackend)audioBackend
       haptics:(Ios32Haptics)haptics
       audioMs:(NSInteger)audioMs
  quarantineMB:(NSInteger)quarantineMB
      progress:(void (^)(NSString*, float))progress
         error:(NSString**)error {
    if (g_session && !g_session->bridge->isShutDown()) {
        if (error) *error = @"another app is already running";
        return NO;
    }
    // An install is swapping directories under Documents/apps, and a guest
    // reads its own resources out of one of them for as long as it runs.
    if (g_installing) {
        if (error) *error = @"an app is being added";
        return NO;
    }
    // The launcher does not offer these, but IOS32_AUTOLAUNCH names an app by
    // identifier and would otherwise walk one of them into a missing image.
    if (app.state != Ios32AppStateReady) {
        if (error)
            *error = app.state == Ios32AppStateShadowed
                         ? @"another app here already has this bundle identifier"
                         : @"this app has not been lowered yet";
        return NO;
    }

    redirectLogToFile();
    hookSignalsOnce();

    // The two that are numbers are set before anything says them, and what is
    // said is what each getter answers rather than what was passed: the
    // environment beats the setting for both, and a log line that reported
    // the losing number would be the kind of diagnostic that costs an
    // afternoon. Set here rather than deeper in the boot because the heap
    // reads the quarantine on the guest's first free, which is below this.
    ios32::audioSetQueueDepthMs(static_cast<long>(audioMs));
    // Per process rather than per session, like the renderer: the buffers and
    // sources one backend handed out mean nothing to the other, and a session
    // that ended took them with it.
    ios32::AlBridge::useEngineBackend(audioBackend == Ios32AudioBackendEngine);
    ios32::audioSetTapticFeedback(haptics == Ios32HapticsTaptic);
    ios32::setQuarantineBudget(static_cast<uint64_t>(quarantineMB) << 20);
    // Where the launch's seconds go, in the log rather than in a measurement
    // somebody has to set up. A launch that takes half a minute is a thing a
    // person reports and cannot answer, and every phase below is a candidate:
    // seeding a mod directory used to read both copies of every file in it and
    // spent thirty seconds proving nothing had changed.
    g_boot_began = CFAbsoluteTimeGetCurrent();
    // Which engine runs the guest's code, settled before anything is made
    // for it and said in the launch line and, with why, in the line after
    // it. What the launcher asks is its setting where the JIT is ready and
    // the interpreter where it is not; IOS32_ENGINE=jit|interpreter beats
    // it, in a build that has a JIT, and a build that has none ignores the
    // variable and says so. Either way the JIT runs only where the
    // process's own answer of it is "ready": the code buffer is mapped, and
    // a block has been run from it (core/host/jit_probe.c). Nothing here
    // maps it, and nothing asked for here can run generated code on a
    // device no debugger has attached to.
    EngineAsked asked = EngineAsked::Interpreter;
    switch (engine) {
    case Ios32EngineJIT:
        asked = EngineAsked::JIT;
        break;
    case Ios32EngineInterpreter:
        break;
    }
    const EngineChoice chosen = chooseEngine(IOS32_JIT, asked, [](const char** why_not) -> const char* {
        // Read once a launch, on the main thread: the words are copied
        // before the next launch could change them.
        static char said[320];
        const JitState state = jitState();
        switch (state.kind) {
        case JitReady:
            snprintf(said, sizeof said, "%s", state.said);
            return said;
        case JitNotBuilt:
        case JitNever:
        case JitWaitingForDebugger:
        case JitFailed:
            snprintf(said, sizeof said, "its state is \"%s\"%s%s", jitStateKindName(state.kind),
                     state.said[0] ? ": " : "", state.said);
            *why_not = said;
            return nullptr;
        }
        return nullptr;
    });
    logf("ios32: launching %s (%s, %s, %s, %s, %ld ms audio, %llu MB quarantine)",
         app.identifier.UTF8String,
         chosen.jit ? "jit" : "interpreter",
         renderer == Ios32RendererMetal ? "metal" : "gles",
         ios32::AlBridge::engineBackend() ? "audio engine" : "openal",
         ios32::audioTapticFeedback() ? "taptic" : "vibration",
         ios32::audioQueueDepthMs(),
         ios32::quarantineBudget() >> 20);
    logf("ios32: engine: %s", chosen.said().c_str());
    // On a line of its own, and only when it is on: it is the one setting
    // here that changes what an app decides to show rather than how it runs,
    // and a shop that appears in one log and not another is otherwise a
    // mystery.
    if (purchasesReachTheStore()) {
        logf("ios32: what is bought in the app is bought, as the add-on's page says");
    } else if (!processIsTheGuest() && ios32PaymentsAllowed()) {
        logf("ios32: In-App Purchases are allowed (%s)",
             getenv("IOS32_PAYMENTS") ? "IOS32_PAYMENTS" : "the setting");
    }
    // Whatever the session before this one would not give back at its stop,
    // asked again, and a session stopped so recently that UIKit has not yet
    // flushed for it retired now -- both here, before an image of our own is
    // open, so that two of them are never mapped at the same moment.
    retireClosing();
    // And what a stop's give-back left for later turns, finished here rather
    // than beside the session about to be made: its objects are released
    // while the bridge that named them is still the newest, and before this
    // launch reuses the guest's memory. Bounded, and what the bound cuts off
    // is let go of as a stop out of time always did. See
    // ObjCBridge::finishGivingBack.
    ObjCBridge::finishGivingBack(10.0);
    logFootprint("before this launch");

    // Each stage, named, with the run loop turned over once beside it.
    //
    // Once, and only between stages. A zero-timeout pass runs whatever the run
    // loop already has and returns; it does not wait. That is enough for the
    // bar to redraw, because the drawing itself belongs to the render server.
    //
    // Between stages rather than inside one, and this is the whole of why it is
    // safe: a stage is where guest code runs -- an initialiser, a +initialize
    // reached from binding a class -- and turning the run loop over there would
    // let a source re-enter the bridge while a guest context is half way
    // through. The gaps between stages are the moments when nothing of the
    // guest's is on the stack. `_CFRunLoopRunInMode` already re-enters from
    // inside a callback deliberately and bounded; this is the smaller cousin of
    // that and does not need the bound because it never blocks.
    //
    // The fractions are measured rather than evenly spaced: on a phone the two
    // binding stages and the class registration are most of the wait, and a bar
    // that moved in eight equal steps would sit still through the long ones and
    // jump through the short ones, which is worse than no bar.
    void (^stage)(NSString*, float) = ^(NSString* name, float fraction) {
        if (progress) progress(name, fraction);
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0, true);
    };

    Session* s = new Session();
    s->app = app;
    s->identifier = app.identifier.UTF8String ?: "";

    std::string err;
    std::string image_path = imagePathFor(app.directory).UTF8String;

    stage(@"Opening the app", 0.02f);
    bootf("opening image");
    s->image = new Image();
    if (!s->image->open(image_path, &err)) {
        const int why = errno;
        // Said in the log as well as in the alert. The alert is the only
        // place this used to appear, and a device log is all anybody
        // diagnosing it gets: a guest's two launches on the phone ended at
        // "boot: opening image" with nothing after either, and which of the
        // ways an open can fail it was had to be worked out from what the
        // process had run before it.
        logf("ios32: could not open %s's image: %s (%zu session(s) still "
             "held back)",
             app.identifier.UTF8String, err.c_str(), g_unreclaimed.size());
        if (why == ENOMEM && err.rfind("mmap image", 0) == 0) {
            // Nothing is wrong with the file. The process has no run of
            // address space as long as the image, and what took it is the
            // sessions before this one -- ImageRoom makes that rare, not
            // impossible, and when it happens the one thing that helps is a
            // fresh process, which only the person can start.
            err += ". There is no room left in this process for the app's "
                   "image after the apps launched before it; quit Purple Emulator and "
                   "launch this app first.";
        } else if (why == ENOSPC) {
            // The image is kept packed and expanded for the run.
            err += ". The app's image takes several times its size while the app runs; "
                   "make some room on this device and launch it again.";
        }
        if (error) *error = @(err.c_str());
        abandonSession(s);
        return NO;
    }

    // Which slice of the app's binary this image was built from. A fat binary
    // offers more than one, the choice is made once at conversion by a rule in
    // macho.cpp, and until the header carried it nothing afterwards could say
    // which one had been taken.
    logf("ios32: boot: the app's image is %s", s->image->arch().c_str());
    // And where it went, because whether it found its own address space or
    // reused the run an earlier image left is the difference that decides
    // whether a big app can open at all late in a long session. See ImageRoom.
    if (s->image->inRoom()) {
        logf("ios32: boot: the image went into the %llu MB an earlier one left",
             static_cast<unsigned long long>(ios32::imageRoomBytes() >> 20));
    }

    // Whether this image knows about the guest functions this host answers
    // itself. Said out loud because the failure it guards against is silent:
    // an image converted before the table existed carries none, the app then
    // interprets a decoder this side could have answered, and nothing about
    // the run says so -- it is just slower. See ios32/standins.h.
    //
    // Three states and three lines, because the one that was left silent is
    // the one that cost a session: a table that is present and empty printed
    // nothing at all, which is indistinguishable from a host that never looked
    // -- and a guest's image can be in exactly that state on the phone and on
    // the simulator, converted after the table existed and before its library
    // was on the list. The session report cannot cover it either: that is
    // gated on something having been registered.
    if (!s->image->hasSubstitutionTable()) {
        logf("ios32: boot: this image predates the stand-in table; if the app "
             "carries a library this host answers for, converting it again is "
             "what turns that on");
    } else if (const uint32_t n = s->image->substitutionCount()) {
        logf("ios32: boot: %u guest function(s) answered by this host rather "
             "than interpreted", n);
    } else {
        logf("ios32: boot: this image was looked at for stand-ins and carries "
             "none; either the app has no library this host answers for, or "
             "the list grew after it was converted -- Convert again (long-press "
             "the icon) is what settles which");
    }

    // The dylibs a person has asked to be injected, ahead of everything else.
    //
    // Converted here rather than when the app was, because a person who drops
    // one in expects the next launch to show it -- the same promise the modded
    // bundle makes. The images are kept in images/mods/<id> as NAME-DIGEST.i32,
    // so a dylib that has not changed costs a read and a hash. Whatever is left
    // there that this launch did not ask for is a dylib that was taken out or
    // changed, and goes.
    //
    // Failures are logged and skipped rather than ending the launch. An
    // injection is somebody's experiment: an app that starts without it is a
    // far better answer than an app that will not start, and the line below
    // says which file and why.
    NSMutableSet<NSString*>* injected = [NSMutableSet set];
    auto inject = [&](NSArray<NSString*>* files, NSString* store) {
        NSMutableSet<NSString*>* loaded = [NSMutableSet set];
        for (NSString* src in files) {
            NSString* file = src.lastPathComponent;
            NSData* bytes = [NSData dataWithContentsOfFile:src
                                                   options:NSDataReadingMappedIfSafe
                                                     error:nil];
            if (!bytes) {
                logf("ios32: inject %s: could not be read", file.UTF8String);
                continue;
            }
            // Put in by hand and installed as a package too: its hooks once.
            NSString* same = storedLibraryName(file.stringByDeletingPathExtension, bytes);
            if ([injected containsObject:same]) {
                logf("ios32: inject %s: it is in already", file.UTF8String);
                continue;
            }
            std::string lib_err;
            NSString* entry = nil;
            Image* lib = openStoredLibrary(store, file.stringByDeletingPathExtension, bytes,
                                           &entry, &lib_err);
            if (entry) [loaded addObject:entry];
            if (!lib) {
                logf("ios32: inject %s: %s", file.UTF8String, lib_err.c_str());
                continue;
            }
            [injected addObject:same];
            s->libraries.push_back(lib);
            s->library_files.emplace_back();
            ++s->injected;
            logf("ios32: injecting %s (%s), ahead of the app's own libraries",
                 file.UTF8String, lib->arch().c_str());
        }
        removeStoredLibrariesExcept(store, loaded, nil);
    };
#if IOS32_ADDON
    // The jailbreak's tweaks for this app first, so that one put in by hand
    // hooks what they left.
    if (standaloneAppsRoot())
        inject(jailbreakTweaks(app.directory, app.identifier), tweakLibraryDirectory());
#endif
    if (NSString* directory = userModsDylibDirectory(app.identifier))
        inject(dylibsIn(directory), modLibraryDirectory(app.identifier));

    // Every library the converter built beside the executable's image, as
    // links in images/X_app/Frameworks. Sorted, so that two runs of the same
    // app put them at the same addresses -- a log from one run has to be
    // readable against another.
    NSString* frameworks =
        [imageDirectoryFor(app.directory) stringByAppendingPathComponent:@"Frameworks"];
    NSArray<NSString*>* found =
        [[NSFileManager defaultManager] contentsOfDirectoryAtPath:frameworks
                                                            error:nil];
    NSArray<NSString*>* i32s = [[found sortedArrayUsingSelector:@selector(compare:)]
        filteredArrayUsingPredicate:
            [NSPredicate predicateWithBlock:^BOOL(NSString* f, NSDictionary*) {
                return [f.pathExtension isEqualToString:@"i32"];
            }]];
    // And the ones it ships elsewhere, in images/X_app/Libraries, each under its
    // path in the bundle. Those the app is linked against, or a library of its
    // own is, are there from the start as the ones of Frameworks are; the rest
    // are the app's to open as it runs. See LibcBridge::openOwnLibrary.
    NSString* loose =
        [imageDirectoryFor(app.directory) stringByAppendingPathComponent:@"Libraries"];
    NSMutableArray<NSString*>* at = [NSMutableArray array];
    for (NSString* f in i32s) [at addObject:[frameworks stringByAppendingPathComponent:f]];
    for (NSString* f in [[[NSFileManager defaultManager] subpathsOfDirectoryAtPath:loose error:nil]
             sortedArrayUsingSelector:@selector(compare:)])
        if ([f.pathExtension isEqualToString:@"i32"]) [at addObject:[loose stringByAppendingPathComponent:f]];
    // Where a library is in the bundle, from where its image's link is.
    auto fileOf = [&](NSString* link) -> std::string {
        NSString* name = link.stringByDeletingPathExtension;
        if ([link hasPrefix:[loose stringByAppendingString:@"/"]])
            return [app.directory stringByAppendingPathComponent:[name substringFromIndex:loose.length + 1]].UTF8String;
        name = [@"Frameworks" stringByAppendingPathComponent:name.lastPathComponent];
        NSString* file = [app.directory stringByAppendingPathComponent:name];
        if (![file.pathExtension isEqualToString:@"framework"])
            return [file stringByAppendingPathExtension:@"dylib"].UTF8String;
        NSString* binary = [NSBundle bundleWithPath:file].infoDictionary[@"CFBundleExecutable"];
        return [file stringByAppendingPathComponent:[binary isKindOfClass:NSString.class]
                                                        ? binary
                                                        : file.lastPathComponent.stringByDeletingPathExtension]
            .UTF8String;
    };
    std::vector<Image*> later;
    std::vector<std::string> later_files;
    // Opened together rather than one after another. Opening an image is not
    // reading a header: it walks the whole pc map to work out which records
    // fall through to the one after them, which is the table the interpreter's
    // fetch reads instead of dividing and indexing. That is per-image work
    // with nothing shared between images, and one Swift app brings fifteen of
    // them -- libswiftCore among them. Measured at 1.74 s for the sixteen on
    // the simulator, in a boot the person is watching a spinner through.
    //
    // The results go into a fixed array indexed by position, not appended, so
    // the order is still the sorted one and two runs still put the same
    // library at the same address.
    {
        const size_t n = at.count;
        std::vector<Image*> opened(n, nullptr);
        std::vector<std::string> errs(n);
        // Through pointers, because a block captures by value and a captured
        // vector is a const copy nothing can be written into.
        Image** slots = opened.data();
        std::string* why = errs.data();
        dispatch_apply(n, DISPATCH_APPLY_AUTO, ^(size_t i) {
            auto* lib = new Image();
            if (lib->open([at[i] UTF8String], &why[i])) {
                slots[i] = lib;
            } else {
                delete lib;
            }
        });
        for (size_t i = 0; i < n; ++i) {
            if (!opened[i]) {
                logf("ios32: boot: %s did not open: %s",
                     [at[i] lastPathComponent].UTF8String, errs[i].c_str());
            } else if (i < i32s.count) {
                s->libraries.push_back(opened[i]);
                s->library_files.push_back(fileOf(at[i]));
            } else {
                later.push_back(opened[i]);
                later_files.push_back(fileOf(at[i]));
            }
        }
    }
    // What is linked, and what that links.
    for (size_t i = 0; i < later.size();) {
        const std::string_view name = later[i]->installName();
        bool linked = !name.empty() && bindsTo(*s->image, name);
        for (size_t j = 0; j < s->libraries.size() && !linked && !name.empty(); ++j)
            linked = bindsTo(*s->libraries[j], name);
        if (!linked) {
            ++i;
            continue;
        }
        s->libraries.push_back(later[i]);
        s->library_files.push_back(later_files[i]);
        later.erase(later.begin() + i);
        later_files.erase(later_files.begin() + i);
        i = 0;
    }
    if (!s->libraries.empty())
        logf("ios32: boot: %zu libraries beside the app", s->libraries.size());
    if (!later.empty())
        logf("ios32: boot: %zu more are the app's to open as it runs", later.size());

    // The launcher's own copies of system libraries, for an app that binds to
    // one and brought none. See kShippedLibraries. Kept in images/system; an
    // earlier build of the same library there is one this launcher no longer
    // ships, and goes.
    for (const auto& shipped : kShippedLibraries) {
        bool wanted = bindsTo(*s->image, shipped.install_name), brought = false;
        for (const Image* lib : s->libraries) {
            wanted = wanted || bindsTo(*lib, shipped.install_name);
            brought = brought ||
                      lastPathComponent(lib->installName()) == shipped.install_name;
        }
        for (const Image* lib : later) wanted = wanted || bindsTo(*lib, shipped.install_name);
        if (!wanted || brought) continue;
        // Automatic, the default, leaves libxml2 to the host's library through
        // the bridge, which mirrors its tree into guest memory in the 32-bit
        // layout (core/src/bridge/xml_bridge.mm), instead of loading the
        // shipped build. Only for an app whose every libxml2 name the bridge
        // answers: for one that asks for another, the shipped copy is the only
        // thing that answers all of them. The setting is the person's; the
        // environment is a crawl's, and wins.
        if (!strcmp(shipped.install_name, "libxml2.2.dylib")) {
            const char* which = getenv("IOS32_LIBXML2");
            const bool host = which ? !strcmp(which, "host") : g_host_libxml2;
            const char* why = which ? "IOS32_LIBXML2=host" : "the setting is Automatic";
            std::set<std::string> unanswered;
            if (host) {
                LibcBridge::unansweredLibxml2(*s->image, unanswered);
                for (const Image* lib : s->libraries) LibcBridge::unansweredLibxml2(*lib, unanswered);
                for (const Image* lib : later) LibcBridge::unansweredLibxml2(*lib, unanswered);
            }
            if (host && unanswered.empty()) {
                logf("ios32: boot: the app links libxml2.2.dylib; %s, so the host's "
                     "libxml2 answers it through the bridge", why);
                continue;
            }
            if (host) {
                logf("ios32: boot: %s, but %zu of the libxml2 names the app asks for "
                     "have no answer on the host's side (%s first), so the "
                     "launcher's own copy is loaded instead",
                     why, unanswered.size(), unanswered.begin()->c_str());
            }
        }
        NSString* src = [hostBundle() pathForResource:shipped.resource ofType:@"guestlib"];
        NSData* gz = src ? [NSData dataWithContentsOfFile:src] : nil;
        NSData* bytes = gz ? gunzipped(gz) : nil;
        std::string lib_err = gz ? "it does not inflate" : "it is not in the launcher's bundle";
        NSString* entry = nil;
        Image* lib = bytes ? openStoredLibrary(systemLibraryDirectory(), shipped.resource, bytes,
                                               &entry, &lib_err)
                           : nullptr;
        if (entry) {
            removeStoredLibrariesExcept(systemLibraryDirectory(), [NSSet setWithObject:entry],
                                        shipped.resource);
        }
        if (!lib) {
            logf("ios32: boot: the launcher's %s: %s", shipped.install_name,
                 lib_err.c_str());
            continue;
        }
        s->libraries.push_back(lib);
        s->library_files.emplace_back();
        logf("ios32: boot: the app links %s; the launcher's own copy is loaded",
             shipped.install_name);
    }
    // Last, for they are nothing the others are bound to. See Loader::load.
    s->later = later.size();
    s->libraries.insert(s->libraries.end(), later.begin(), later.end());
    s->library_files.insert(s->library_files.end(), later_files.begin(), later_files.end());

    stage(@"Reserving memory", 0.05f);
    bootf("reserving guest space");
    s->memory = guestSpace(&err);
    if (!s->memory) {
        if (error) *error = @(err.c_str());
        abandonSession(s);
        return NO;
    }

    stage(@"Reading", 0.08f);
    bootf("loading");
    s->loader = new Loader();
    if (!s->loader->load(*s->image, s->libraries.data(), s->libraries.size(),
                         *s->memory, &err, s->injected, s->later) ||
        // Plus the headroom above the top. Its bottom is the top of the
        // callback area the bridge maps: the two are one run. See
        // kGuestStackTop and kGuestStackHeadroom.
        !s->memory->mapRange(kStackTop - kStackSize,
                          kStackSize + ios32::kGuestStackHeadroom,
                          kProtRead | kProtWrite, &err) ||
        !s->memory->commit(&err)) {
        if (error) *error = @(err.c_str());
        abandonSession(s);
        return NO;
    }
#if IOS32_JIT
    // The session's JIT, before anything makes an interpreter over the
    // loader: an interpreter takes its session's JIT as it is made.
    if (chosen.jit) {
        s->jit = new Jit(*s->loader);
        if (!s->jit->available()) {
            logf("ios32: engine: the interpreter after all: %s", s->jit->whyNot());
            delete s->jit;
            s->jit = nullptr;
        }
    }
#endif

    installFaultHandler(*s->memory);

    // Metal answers the guest's OpenGL ES. It has to be decided before the
    // guest binds its classes, because that is where EAGLContext and
    // CAEAGLLayer are pointed at the stand-ins, and before any GL call,
    // because a texture created on one backend is invisible to the other.
    //
    // The renderer is one per process where a session is not, so the app before
    // this one has to be swept out of it first -- see metalGlReset. Done
    // whichever backend is chosen, because the choice is the launcher's and can
    // differ from the last run's.
    //
    // The layers earlier sessions drew into go first. Not at their own stop,
    // where frames and fingers can still be reaching them; see retiredLayers.
    metalGlLetGoOfRetiredLayers();
    metalGlReset();
    if (renderer == Ios32RendererMetal) {
        std::string merr;
        if (metalGlEnable(&merr)) logf("ios32: rendering through Metal");
        else logf("ios32: Metal unavailable (%s); staying on OpenGL ES", merr.c_str());
    }

    ios32_guest_base = s->memory->base();
    recompilerInit();
    // Each app's translation is a separate table; the previous session's has
    // to go before this one's arrives, or a lookup would answer with another
    // app's code for the same guest address.
    recompilerReset();
    // And for the same reason the code the last app had lowered as it ran.
    forgetCodeLoweredOnDemand();
    // Every app the launcher runs is one somebody added, and generated code is
    // compiled into the host -- so there is never any for an added app and the
    // interpreter is the whole of it. This used to consult the engine and the
    // app; both answers are now fixed and saying so is clearer than a branch
    // that cannot take its other arm. The recompiler itself is untouched: it is
    // still the IR's second opinion and still what the tests compare against,
    // and m32run links a translation when RECOMPILER=1. What no longer links one
    // is any iOS binary -- the single-guest bench that did was retired with
    // the Makefile's iOS targets.
    //
    // Disabling the whole address range rather than flipping a switch, because
    // a disabled range is already the one thing every lookup consults, on the
    // main context and on the guest's own threads alike.
    recompilerDisableRange(0, 0xFFFFFFFFu);
    logf("ios32: interpreting everything");
    s->bridge = new ObjCBridge(*s->memory, *s->loader);
    s->bridge->setEmbedded(true);
    // The merged directory when the person has put files in Documents/mods for
    // this app or it is an iPad app with resources named per device, and the
    // app's own otherwise. See moddedBundlePath. Built once: each build throws
    // the last one away and makes it again.
    NSString* const bundle_dir = moddedBundlePath(app);
    s->bridge->setGuestBundlePath(bundle_dir.UTF8String);
    {
        std::vector<std::string> files{(bundleExecutable(app.directory) ?: app.directory).UTF8String};
        files.insert(files.end(), s->library_files.begin(), s->library_files.end());
        s->bridge->libc().setOwnLibraries(std::move(files));
    }
    // Before any guest code runs. A font is asked for by name from the first
    // frame that draws text, and the answer has to already be there.
    registerGuestFonts(bundle_dir);
    // Before any guest code runs, and before the initialisers in particular:
    // an app that reads a saved setting does it from a C++ constructor as
    // often as from its delegate.
    // MIGRATION: what earlier hosts named or placed differently, before the
    // container links to it and the mods are read. See migrations.mm.
    migrateGuestDirectories(app.identifier);
    s->bridge->setGuestHasTheContainer(standaloneAppsRoot() != nil);
    s->bridge->setGuestKeychain(systemKeychain());
    s->bridge->setGuestContainer(app.identifier.UTF8String);
    // Where a device starts every app: at the root. The process does not stay
    // there -- a guest that changes directory leaves it wherever it went, and
    // this process runs the next guest too -- and a guest of this era opens
    // "." followed by an absolute path, which only reaches the file from "/".
    if (::chdir("/") != 0) logf("ios32: could not start the guest at / (errno %d)", errno);
    // Before any guest code too, and before the guest's first pthread_create
    // above all: whether its threads have ports of their own is a thing its
    // collector reads once per thread and compares for ever after.
    setMachThreadsForGuest(app.identifier.UTF8String,
                           stopsThreadsByPort(*s->memory, *s->loader));
    // After the container, which is what makes the directories these copy into.
    // The mod directory itself is not made here: a person makes it from the
    // launcher's menu. See makeModDirectory.
    applyWritableMods(app);
    setScreenOverride(guestScreen(app.directory));
    // And where it is turned at once after its launch: an app that starts
    // upright and names a landscape, launched with the device held sideways
    // (or, on an iPad, upside down), starts upright as it did on a phone of
    // its day and is turned to the way the device is held as soon as it has
    // launched, as UIKit turned it then -- its views made at the upright size
    // and grown to the other by the turn. Not an app that turns its own view
    // (Unity 3), which reads the device and swaps whatever it is told; it is
    // left upright as before. See ios32::turnAtTheLaunchFor and
    // +turnWithTheDeviceAtTheLaunch, which makes the turn.
    g_launch_turn = guestLaunchTurn(app.directory);
    if (g_launch_turn && guestTurnsItsOwnView(app.directory)) g_launch_turn = 0;
    if (g_launch_turn) {
        logf("ios32: %s starts upright and names orientation %d, which the device is held "
             "in; it starts upright, as it did on its device, and is turned to %d as soon "
             "as it has launched",
             app.identifier.UTF8String, g_launch_turn, g_launch_turn);
    }
    // And what the app before this one said about which way up it draws,
    // which is not this app's word. Here and not inside setScreenOverride,
    // which the launcher calls again mid-session for a screen decided late:
    // see forgetWhatTheLastGuestSaid.
    forgetWhatTheLastGuestSaid();
    // The device the guest is on, for every answer that names it: an iPad app
    // and nothing else, or a universal one on an iPad, is on an iPad. See
    // guestRunsAsPad, which guestScreen above asked too. Said, because which
    // it was decides the layout a universal app draws, and the screen it was
    // told is the other half.
    const bool as_pad = guestRunsAsPad(app.directory);
    setGuestIsPad(as_pad);
    logf("ios32: the guest is told it is on %s%s, with a %s screen",
         as_pad ? "an iPad" : "a phone",
         as_pad && !guestIsPadOnly(app.directory) ? " (a universal app on an iPad)" : "",
         screenOverride() ? screenOverride() : "default");
    // And the machine, which has to be the same device the idiom, the model
    // name and the screen describe. An iPad app was told "iPhone6,1" here
    // while UIDevice said iPad, and a guest can ask the machine:
    // an HD test of `platformString == "iPad"`, which its own table answers
    // for iPad1,1 alone -- the only iPad when it shipped -- so it went looking
    // for the phone's fonts in an archive that has only the iPad's, and
    // retried for ever. The iPad of the guest's own era, by the SDK it was
    // built against, as the screen's scale is: the first before the iPad 2
    // came with 4.3, the iPad 2 before the retina iPad came with 5.1, and the
    // retina one after.
    //
    // A phone app the same way, and for the same kind of reason: an engine of
    // 2011 looks hw.machine up in a list that ends at the devices of 2011,
    // finds no "iPhone6,1" in it, and treats the unknown device as no phone
    // at all. Before SDK 7.0 the phone is one of the app's own time, chosen
    // by the screen the app is shown so that the two name one device. See
    // guestMachineFor, which holds the table and the switch.
    const char* const machine = guestMachineFor(as_pad,
                                                guestLinkedSdk(app.directory),
                                                guestSupports568(app.directory));
    setGuestMachine(machine);
    logf("ios32: the guest is told its machine is %s", machine);
    // And how a file URL is spelled to it: with "localhost" for a guest linked
    // before iOS 7, which is when the systems stopped writing it. Every
    // launch, on or off, because the next app's answer is its own.
    setFileURLsNameLocalhost(guestLinkedBefore(app.directory, 7.0));
    // And whether a real-time thread of its own has the core to itself, as
    // it had on the one core of every device before the iPad 2, which came
    // with 4.3: see setGuestSingleCoreEra. By the SDK, as the machine above
    // is, and every launch for the same reason.
    setGuestSingleCoreEra(guestLinkedBefore(app.directory, 4.3));
    // And the SDK itself, for what is decided by it later than this: the
    // scale a GL view that draws itself comes up at (guestDrawRectViewScale).
    // Every launch, for the same reason.
    setGuestLinkedSdk(guestLinkedSdk(app.directory));
    // And what an app of that SDK had from the system without asking.
    s->bridge->readyForOutside();
#if IOS32_ADDON
    // And whether it asks to be ended when it is left. See ios32/leaving.h.
    setGuestExitsOnSuspend(guestSaysExitsOnSuspend(app.directory));
    setGuestLeftHook(standaloneAppsRoot() ? onGuestLeft : nullptr);
#endif
    // And whether its output unit comes with the 8.24 format an iPhone OS 2
    // system's came with: see setGuestCanonicalUnitEra. For an SDK before
    // 3.0, and every launch for the same reason.
    setGuestCanonicalUnitEra(guestLinkedBefore(app.directory, 3.0));
    // After the override, never as part of computing it: setScreenOverride
    // clears this for the next launch, so a flag set while its argument was
    // being evaluated would be thrown away by the call it was made for.
    const bool turning_for_it = guestIsLandscapeOnly(app.directory) &&
                                !guestTurnsItsOwnView(app.directory);
    setScreenFollowsOrientation(turning_for_it);
    // And, for such a guest, whether -[UIScreen bounds] should still answer
    // the upright rectangle the way iOS answered a binary of its age. See
    // screenBoundsOverride: the surface stays landscape, only the number the
    // app is told turns back.
    setScreenBoundsUpright(turning_for_it &&
                           guestLinkedBeforeIOS8(app.directory));
    // And, where this side is *not* turning the window, the orientation the
    // app's own plist says it launches in.
    //
    // iOS had already turned the status bar to it before the app's first line
    // ran, so it is what the app finds when it asks -- and an app that turns
    // its own view is one that has to ask. One polls -[UIDevice orientation]
    // every frame and turns to match; told portrait, it drew portrait, on a
    // device that starts it landscape.
    //
    // Not for an app whose window this side turns: that one has been dealt
    // with, and telling it as well is the double turn setScreenFollowsOrientation
    // exists to avoid.
    if (!turning_for_it) {
        // Spelled by number, the interface's: LandscapeLeft 4 and
        // LandscapeRight 3, which UIDeviceOrientation names the other way
        // round. Getting it backwards is invisible in every log and a whole
        // title screen upside down on the glass; the pair is said once, in
        // ios32::interfaceOrientationNamed, which +launchOrientationFor: and
        // the launcher's launch image read too.
        const int which =
            ios32::interfaceOrientationNamed(guestOrientationName(app.directory).UTF8String);
        setGuestDeclaredOrientation(which);
        if (which != 1) {
            logf("ios32: the app's plist starts it in orientation %d; that is "
                 "what it will be told when it asks", which);
        }
    } else {
        setGuestDeclaredOrientation(0);
    }
    // Each app speaks for itself; the last one's word must not outlive it.
    g_declared_mask = 0;
    [g_running_orientation_name release];
    g_running_orientation_name = nil;
    // Nor what its root controller refused of it; see askTheRootAboutTheBar.
    g_bar_asked.store(0);
    g_bar_refused.store(0);
    g_bar_allowed.store(0);
    g_asked_controller_rotation = false;
    g_turned_by_its_own_word = false;
    g_rotation_unanswered = false;
    g_rotation_retries = 0;
    ++g_session_number;
    setGuestOrientationHook(onGuestOrientation);
    setGuestChromeHook(onGuestChrome);
    setGuestWindowShownHook(onGuestWindowShown);
    setGuestControllerViewInWindowHook(onGuestControllerViewInItsWindow);
    setGuestUprightWindowHook(onGuestUprightWindow);
    setGuestRootLetGoHook(onGuestRootLetGo);
    setGuestExitedHook(onGuestExited);
    setGuestRunsInLaunchHook(onGuestRunsInLaunch);
    setGuestStatusBarHook(onGuestStatusBar);
    recompilerSetBridge(s->bridge);
    // Both before the initialisers run, because an initialiser is guest code
    // and guest code can already die: this is the first line of the app.
    s->bridge->setDeathHandler(onGuestDeath);
    noteRunningGuest(app);
    g_session = s;

    applyEnvironmentDiagnostics(*s->bridge);

    stage(@"Binding classes", 0.12f);
    bootf("binding classes");
    linkTheAppsFrameworks(*s->bridge, app.directory);
    int bound = s->bridge->bindClasses();
    stage(@"Binding data", 0.45f);
    bootf("binding data symbols");
    int data = s->bridge->bindDataSymbols();
    stage(@"Binding strings", 0.48f);
    bootf("binding constant strings");
    // Every loaded image, not only the app's own.
    //
    // A library's @"..." is a __builtin_CFString in its own __cfstring
    // section, exactly as the app's is, and one that is never turned into an
    // NSString reads as a pointer nothing here recognises: an injected
    // tweak's hook installed, ran, and then asked one of its own constant
    // strings for -length, which came back "unknown selector
    // -[Ios32OpaqueSwiftObject length]" and ended the initialiser. Every
    // constant string in an injected tweak was in that state, so
    // NSClassFromString of the class it hooked answered nil and the tweak
    // added nothing, with the hooks all correctly in place.
    int strings = 0;
    int selectors = 0;
    for (const auto& [img, at] : s->loader->images()) {
        strings += s->bridge->bindConstantStrings(*img, at);
        // Beside it, and over the same images in the same order -- the app's
        // own is images()[0] and so is the one whose addresses the rest are
        // pointed at. See uniqueSelectors.
        selectors += s->bridge->uniqueSelectors(*img, at);
    }
    if (selectors) logf("ios32: %d selector references re-aimed", selectors);
    stage(@"Registering classes", 0.52f);
    bootf("registering guest classes");
    // The libraries come with it, out of the loader -- see Loader::images.
    s->interpreter = new Interpreter(*s->image, *s->memory, *s->loader);
    for (const auto& [name, base] : s->loader->libraryBases())
        logf("ios32: boot: %s at %#x", name.c_str(), base);
    int made = s->bridge->registerGuestClasses(*s->image);
    logf("ios32: %d framework classes bound, %d data symbols, %d constant strings, "
         "%d guest classes registered, %u ivars relocated, %u trampolines",
         bound, data, strings, made, s->bridge->ivarsRelocated(),
         s->bridge->trampolines());
    logf("ios32: %u recompiled functions available", recompilerFunctionCount());
    for (const auto& n : s->bridge->unregisteredClasses()) {
        logf("ios32: could not register guest class %s", n.c_str());
    }

    // C++ static constructors, best effort: one that cannot finish is not
    // allowed to stop the launch, because most of them are not load-bearing
    // for reaching UIKit.
    //
    // The ones that are load-bearing are indistinguishable from the outside,
    // and that is what the naming below is for: an initialiser that gives up
    // part way leaves whatever it was building half made -- a registry with no
    // entries, a table of function pointers still full of zeroes -- and the
    // guest meets that much later as a null where it expected its own code.
    // Nothing connects the two unless the stop is named here.
    stage(@"Running initialisers", 0.86f);
    // Before main(): see ObjCBridge::setInitialisersRunning.
    s->bridge->setInitialisersRunning(true);
    s->bridge->setBeforeApplicationMain(true);
    // An injected library's own initialisers, before the app's.
    //
    // Before, because the point of putting one there is to be in place when
    // the app starts looking around -- a category to attach, a class to
    // swizzle, a function to interpose. After the app had run its own
    // initialisers it would be too late for most of that.
    //
    // The addresses are the library's own, so each needs the slide the loader
    // gave it. Asked of the loader rather than assumed: which base a library
    // ended up at depends on the sizes of the ones before it.
    for (size_t li = 0; li < s->injected && li < s->libraries.size(); ++li) {
        const Image* lib = s->libraries[li];
        uint32_t slide = 0;
        for (const auto& [img, at] : s->loader->images()) {
            if (img == lib) { slide = at; break; }
        }
        for (uint32_t i = 0; i < lib->initialiserCount(); ++i) {
            const uint32_t at = lib->initialisers()[i] + slide;
            Interpreter interpreter(*s->image, *s->memory, *s->loader);
            StopReason r = runGuest(at, 20000000, &interpreter);
            if (r == StopReason::Returned) continue;
            logf("ios32: injected initialiser %u of %u at %#x: %s after %llu steps",
                 i, lib->initialiserCount(), at,
                 stopSummary(interpreter, *s->loader, r).c_str(),
                 static_cast<unsigned long long>(interpreter.steps()));
        }
        if (lib->initialiserCount()) {
            logf("ios32: an injected library ran %u initialiser(s)",
                 lib->initialiserCount());
        }
    }
    // The app's +load methods, before its initialisers, which is dyld's
    // order. See ObjCBridge::guestLoadMethods.
    {
        const auto loads = s->bridge->guestLoadMethods(*s->image);
        const uint32_t load_sel = s->bridge->guestSelector("load");
        int ran = 0;
        for (const auto& [self, imp] : loads) {
            Interpreter interpreter(*s->image, *s->memory, *s->loader);
            StopReason r = runGuest(imp, 20000000, &interpreter, {self, load_sel});
            if (r == StopReason::Returned) {
                ++ran;
                continue;
            }
            logf("ios32: +load of %#x at %#x: %s after %llu steps", self, imp,
                 stopSummary(interpreter, *s->loader, r).c_str(),
                 static_cast<unsigned long long>(interpreter.steps()));
        }
        if (!loads.empty()) logf("ios32: %d/%zu +load methods completed", ran, loads.size());
    }
    int done = 0;
    for (uint32_t i = 0; i < s->image->initialiserCount(); ++i) {
        Interpreter interpreter(*s->image, *s->memory, *s->loader);
        StopReason r = runGuest(s->image->initialisers()[i], 20000000, &interpreter);
        if (r == StopReason::Returned) {
            ++done;
            continue;
        }
        logf("ios32: initialiser %u of %u at %#x: %s after %llu steps", i,
             s->image->initialiserCount(), s->image->initialisers()[i],
             stopSummary(interpreter, *s->loader, r).c_str(),
             static_cast<unsigned long long>(interpreter.steps()));
    }
    logf("ios32: %d/%u initialisers completed", done, s->image->initialiserCount());
    s->bridge->setInitialisersRunning(false);
    stage(@"Starting the app", 0.94f);

    // crt start reads argc at [sp] and treats sp+4 as argv[].
    //
    // argv[0] is the executable's path, as it always was on a phone. It was
    // null, and with argc saying one, a guest that reads it read nothing:
    // a guest's main() can cut the directory off its own path with
    // strrchr(argv[0], '/') and write a NUL through the answer, and died
    // there before UIApplicationMain. The path is the bundle as the guest
    // is told it, so the directory it cuts off is the one NSBundle names.
    uint32_t argv0 = 0;
    {
        NSString* exe = bundleExecutable(bundle_dir);
        const std::string& shown = s->bridge->guestBundleShownPath();
        if (exe && !shown.empty()) {
            const std::string path = shown + "/" + exe.lastPathComponent.UTF8String;
            argv0 = s->bridge->guestCString(path.c_str());
        }
    }
    s->memory->write<uint32_t>(kInitialSp, 1);
    s->memory->write<uint32_t>(kInitialSp + 4, argv0);
    s->memory->write<uint32_t>(kInitialSp + 8, 0);
    // And an empty environment after it, terminated: crt's envp starts one
    // past argv's terminator.
    s->memory->write<uint32_t>(kInitialSp + 12, 0);

    // Unlike the standalone host, this comes back: the UIApplicationMain shim
    // is in embedded mode, so it instantiates the guest's delegate, tells it
    // the app launched, and returns. The guest's main() then finishes, and
    // everything after this point happens on UIKit callbacks.
    //
    // And in registers as well as on the stack, because only an image that
    // enters through crt's start reads the stack. One linked against iOS 6 or
    // later names main() itself with LC_MAIN, and dyld calls it as a function:
    // argc in r0, argv in r1, envp in r2 and the apple strings in r3. Entered
    // with all four zero, a guest's Unity runtime read its
    // boot.config, then walked argv+1 for argc-1 -- 0xffffffff -- entries and
    // faulted on 0x4 before its delegate existed. crt's start loads its own
    // from the stack and is not troubled by them. The apple strings are an
    // empty list: the word after envp's terminator is zero.
    //
    // "Comes back" for most. A guest may run its whole session from inside
    // the launch callback, turning the main run loop itself once a frame, and
    // then this returns when the session ends. The bridge is told the launch
    // is open for exactly this call, so that the first such turn reaches the
    // launcher while it is still waiting here; see watchLaunchForTurns. The
    // initialisers above are left out of it: the bar is still moving through
    // them and nothing of the app's is on the screen to be reached.
    // Once, before a launch that will otherwise say nothing: see
    // entryReadsAsDamaged.
    if (entryReadsAsDamaged(*s->memory, s->image->entry())) {
        NSLog(@"ios32: this dump looks damaged: the %u bytes at its entry point %#x are "
              @"zero, so its text does not start where its header says. Running it as "
              @"it is; expect nothing on the screen.",
              kEntryBytesRead, s->image->entry());
    }
    s->bridge->setLaunchOptions((void*)takeWhatWasHanded());
    s->bridge->watchLaunchForTurns(true);
    StopReason r = runGuest(s->image->entry(), 2000000000, s->interpreter,
                            {1u, kInitialSp + 4, kInitialSp + 12, kInitialSp + 12});
    // Through g_session, not s: a guest that ran its session in here may have
    // been stopped in here, and a stop retires the session it was given.
    if (g_session == s && s->bridge) {
        s->bridge->watchLaunchForTurns(false);
        s->bridge->setBeforeApplicationMain(false);
    }
    if (!s->bridge->launched()) {
        // With the registers: a stop whose pc is not code -- a call through a
        // pointer that was never filled in -- says nothing about itself, and
        // lr is the one word that names the call site that made it.
        CpuState& c = s->interpreter->cpu();
        logf("ios32: guest stopped before launching: %s (lr %#x sp %#x "
             "r0 %#x r1 %#x r2 %#x r3 %#x)",
             stopSummary(*s->interpreter, *s->loader, r).c_str(), c.lr(), c.sp(),
             c.r[0], c.r[1], c.r[2], c.r[3]);
        if (error) *error = @"the guest stopped before its delegate launched";
        // Unpublished before it is freed. g_session was set the moment the
        // bridge existed, because the guest can already die by then, and
        // everything that reads it afterwards -- guestWindows, isRunning,
        // runningApp -- takes the stale pointer for a live session. The
        // launcher asks all three on its way back to the list, so a launch
        // that failed here did not return to the list: it ended the host,
        // inside +[Ios32Runtime guestWindows] under GuestTransition.pop,
        // with the app's own name on a crash it had nothing to do with.
        if (g_session == s) {
            g_session = nullptr;
            noteRunningGuest(nil);
        }
        // Retired, not abandoned. By this point the guest's classes are
        // registered and the frameworks are holding views built out of them,
        // so a trampoline can still be entered -- UIKit laid a tab bar out
        // one turn of the run loop after a guest gave up, and the
        // trampoline it called reached a bridge whose GuestMemory had been
        // deleted underneath it. Shutting the bridge down first is what makes
        // that call be refused rather than followed, and retireSession keeps
        // the bridge itself for exactly as long as anything can reach it.
        if (s->bridge) {
            s->bridge->shutdown();
            retireSession(s);
        } else {
            abandonSession(s);
        }
        return NO;
    }
    return YES;
}
