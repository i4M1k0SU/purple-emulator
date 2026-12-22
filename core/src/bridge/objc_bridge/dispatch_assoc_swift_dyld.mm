// Part of core/src/bridge/objc_bridge.mm: ObjCBridge::dispatchBody: associated objects, the Swift runtime's entry points, method and class questions, MapKit's points, and dyld's image callbacks.
    // Associated objects, which is how a category keeps state on a class it
    // does not own. The runtime's own table does the keeping: the key is the
    // guest's own address, unique and stable for the session, and the value
    // is whatever the token stands for. A screen can make dozens of these --
    // an analytics SDK hangs a context off every view it watches, and
    // without them each read answered nothing.
    case 20: {
    if (sym.compare(0, 15, "_objc_setAssoci") == 0 ||
        sym.compare(0, 15, "_objc_getAssoci") == 0 ||
        sym == "_objc_removeAssociatedObjects") {
        id obj = (id)objectFor(cpu.r[0]);
        if (!obj || !messageable(obj)) {
            returnToGuest(interpreter, 0);
            r.handled = true;
            return r;
        }
        if (sym == "_objc_removeAssociatedObjects") {
            objc_removeAssociatedObjects(obj);
            returnToGuest(interpreter, 0);
            r.handled = true;
            return r;
        }
        const void* key = reinterpret_cast<const void*>(
            static_cast<uintptr_t>(cpu.r[1]));
        if (sym == "_objc_getAssociatedObject") {
            returnToGuest(interpreter,
                          handleFor((void*)objc_getAssociatedObject(obj, key)));
            r.handled = true;
            return r;
        }
        id value = (id)objectFor(cpu.r[2]);
        // Only something the runtime can hold. A policy that copies or
        // retains reads the value's isa, and the guest may be handing over
        // its own bytes; the association is dropped rather than the process.
        if (value && !messageable(value)) value = nil;
        objc_setAssociatedObject(obj, key, value,
                                 static_cast<objc_AssociationPolicy>(cpu.r[3]));
        returnToGuest(interpreter, 0);
        r.handled = true;
        return r;
    }
    }  // and on into case 21
    // The map geometry an app of this era calls out of line.
    //
    // Every one of these is a static inline in the SDK header, so a compiler
    // usually copies it into the app and nothing has to answer -- but only
    // usually: at -O0, or when the address is taken, the app calls the real
    // symbol instead and there has to be one. A guest's map
    // screen can do exactly that, with these three.
    //
    // The projection is Mercator onto a square world of 2^28 points, which is
    // what MKMapPoint is defined against and is the same on both sides. Each
    // of these returns a struct larger than a register pair, so it comes back
    // through the hidden buffer the caller put in r0 -- and the doubles in it
    // are doubles on the guest too, because CLLocationDegrees is a double
    // whatever the word size is.
    case 21: {
    if (sym == "_MKMapPointForCoordinate" || sym == "_MKCoordinateForMapPoint" ||
        sym == "_MKMapRectContainsPoint" || sym == "_MKMapRectContainsRect" ||
        sym == "_MKCoordinateRegionMakeWithDistance" ||
        sym == "_CLLocationCoordinate2DMake" ||
        sym == "_CLLocationCoordinate2DIsValid") {
        constexpr double kWorld = 268435456.0;  // MKMapSizeWorld.width
        auto putPair = [&](uint32_t at, double x, double y) {
            uint64_t a, b;
            memcpy(&a, &x, 8);
            memcpy(&b, &y, 8);
            memory_.write<uint64_t>(at, a);
            memory_.write<uint64_t>(at + 8, b);
        };
        if (sym == "_CLLocationCoordinate2DIsValid") {
            // The coordinate is two doubles in the argument registers, which
            // on this ABI is r0..r3.
            uint64_t la = (static_cast<uint64_t>(cpu.r[1]) << 32) | cpu.r[0];
            uint64_t lo = (static_cast<uint64_t>(cpu.r[3]) << 32) | cpu.r[2];
            double lat, lon;
            memcpy(&lat, &la, 8);
            memcpy(&lon, &lo, 8);
            const bool ok = lat >= -90.0 && lat <= 90.0 && lon >= -180.0 &&
                            lon <= 180.0 && lat == lat && lon == lon;
            returnToGuest(interpreter, ok ? 1u : 0u);
            r.handled = true;
            return r;
        }
        // Everything else returns a struct: r0 is the buffer, and the
        // arguments start after it.
        const uint32_t out = cpu.r[0];
        if (sym == "_CLLocationCoordinate2DMake") {
            uint64_t la = (static_cast<uint64_t>(cpu.r[3]) << 32) | cpu.r[2];
            uint64_t lo = memory_.read<uint64_t>(cpu.sp());
            double lat, lon;
            memcpy(&lat, &la, 8);
            memcpy(&lon, &lo, 8);
            if (out) putPair(out, lat, lon);
        } else if (sym == "_MKMapPointForCoordinate") {
            uint64_t la = (static_cast<uint64_t>(cpu.r[3]) << 32) | cpu.r[2];
            uint64_t lo = memory_.read<uint64_t>(cpu.sp());
            double lat, lon;
            memcpy(&lat, &la, 8);
            memcpy(&lon, &lo, 8);
            const double sn = sin(lat * M_PI / 180.0);
            const double x = (lon + 180.0) / 360.0 * kWorld;
            const double y =
                (0.5 - log((1.0 + sn) / (1.0 - sn)) / (4.0 * M_PI)) * kWorld;
            if (out) putPair(out, x, y);
        } else if (sym == "_MKCoordinateForMapPoint") {
            uint64_t px = (static_cast<uint64_t>(cpu.r[3]) << 32) | cpu.r[2];
            uint64_t py = memory_.read<uint64_t>(cpu.sp());
            double x, y;
            memcpy(&x, &px, 8);
            memcpy(&y, &py, 8);
            const double lon = x / kWorld * 360.0 - 180.0;
            const double lat =
                90.0 - 360.0 * atan(exp((y / kWorld - 0.5) * 2.0 * M_PI)) / M_PI;
            if (out) putPair(out, lat, lon);
        } else if (sym == "_MKCoordinateRegionMakeWithDistance") {
            // centre (2 doubles), then latitudinal and longitudinal metres.
            uint64_t la = (static_cast<uint64_t>(cpu.r[3]) << 32) | cpu.r[2];
            double lat, lon, lat_m, lon_m;
            memcpy(&lat, &la, 8);
            uint64_t lo = memory_.read<uint64_t>(cpu.sp());
            uint64_t lm = memory_.read<uint64_t>(cpu.sp() + 8);
            uint64_t gm = memory_.read<uint64_t>(cpu.sp() + 16);
            memcpy(&lon, &lo, 8);
            memcpy(&lat_m, &lm, 8);
            memcpy(&lon_m, &gm, 8);
            // A degree of latitude is the same everywhere; a degree of
            // longitude narrows with the cosine of the latitude.
            const double kMetresPerDegree = 111319.49079327358;
            const double dlat = lat_m / kMetresPerDegree;
            const double cosl = cos(lat * M_PI / 180.0);
            const double dlon =
                cosl > 1e-9 ? lon_m / (kMetresPerDegree * cosl) : 360.0;
            if (out) {
                putPair(out, lat, lon);
                putPair(out + 16, dlat, dlon);
            }
        } else {
            // The containment tests, which return a BOOL rather than a
            // struct -- so there is no hidden buffer and the arguments start
            // at the first register. A rect is four doubles and a point is
            // two, read as a run of words with nothing skipped between them:
            // iOS aligns a 64-bit value to four, not to eight.
            auto word = [&](uint32_t i) {
                return i < 4 ? cpu.r[i] : memory_.read<uint32_t>(cpu.sp() + (i - 4) * 4);
            };
            auto dbl = [&](uint32_t i) {
                const uint64_t bits =
                    (static_cast<uint64_t>(word(i + 1)) << 32) | word(i);
                double v;
                memcpy(&v, &bits, 8);
                return v;
            };
            const double x = dbl(0), y = dbl(2), w = dbl(4), h = dbl(6);
            bool inside = false;
            if (sym == "_MKMapRectContainsPoint") {
                const double px = dbl(8), py = dbl(10);
                inside = px >= x && px <= x + w && py >= y && py <= y + h;
            } else {
                const double ox = dbl(8), oy = dbl(10);
                const double ow = dbl(12), oh = dbl(14);
                inside = ox >= x && oy >= y && ox + ow <= x + w &&
                         oy + oh <= y + h;
            }
            returnToGuest(interpreter, inside ? 1u : 0u);
            r.handled = true;
            return r;
        }
        cpu.r[0] = out;
        cpu.pc() = cpu.lr() & ~1u;
        r.handled = true;
        return r;
    }
    }  // and on into case 22
    case 22: {
    if (sym == "_objc_destructInstance") {
        id obj = (id)objectFor(cpu.r[0]);
        if (obj && nativeClassOf(obj)) objc_destructInstance(obj);
        returnToGuest(interpreter, cpu.r[0]);
        r.handled = true;
        return r;
    }
    }  // and on into case 23
    // Retain and release for something that may be a Swift object or an
    // Objective-C one. Swift decides by reading the isa, which a token for a
    // host object does not have -- swift_unknownRetain faulted on `ldr r1,
    // [r0]` the first time a bridged NSArray came back. A token is retained
    // and released here, where what it stands for is known; anything that
    // really is the guest's own object goes to the implementation this
    // displaced, which is the only code that understands its refcount.
    case 23: {
    if (sym == "_swift_unknownRetain" || sym == "_swift_unknownRelease" ||
        sym == "_swift_unknownRetain_n" || sym == "_swift_unknownRelease_n") {
        const uint32_t obj = cpu.r[0];
        const bool release = sym == "_swift_unknownRelease" ||
                             sym == "_swift_unknownRelease_n";
        const uint32_t times =
            (sym == "_swift_unknownRetain_n" || sym == "_swift_unknownRelease_n")
                ? cpu.r[1]
                : 1;
        if (!obj) {
            returnToGuest(interpreter, 0);
            r.handled = true;
            return r;
        }
        if (isHandle(obj)) {
            if (id o = (id)objectFor(obj)) {
                for (uint32_t i = 0; i < times && i < 1024; ++i) {
                    if (release) [o release]; else [o retain];
                }
            }
            returnToGuest(interpreter, obj);
            r.handled = true;
            return r;
        }
        // What the guest's own implementation would do with it: read the
        // first word. So it is read here first, and only something that
        // carries a mapped one is handed over -- the implementation faulted
        // inside itself on a cell whose first word was zero, which is a
        // block copy mid-construction as often as anything. A host-owned
        // instance in the guest window is retained on this side instead,
        // which is where its count lives.
        // A head this side wrote is not a Swift object, however readable it
        // is. A shell's first word is a shadow class -- five Objective-C
        // words and a name -- and libswiftCore's own retain walks what it
        // finds there as Swift metadata: a Swift guest's screen died
        // inside swift_unknownRetain on a shell, several megabytes into the
        // library's own data. Both are this side's to count.
        if (shell_objects_.count(obj)) {
            // Nothing at all. The shell table owns the reference and the
            // guest's counts are its own bookkeeping -- and the two do not
            // balance: a guest's retain of a shell reaches this side through
            // the ARC path, which already declines to touch one, while its
            // release arrives here. Moving the host's count from one side
            // only is how a Swift guest's screen sent reloadData to a
            // UITableView UIKit had freed underneath it.
            returnToGuest(interpreter, obj);
            r.handled = true;
            return r;
        }
        const bool readable =
            memory_.isMapped(obj) &&
            memory_.regionEnd(obj) >= static_cast<uint64_t>(obj) + 8;
        uint32_t first = readable ? memory_.read<uint32_t>(obj) : 0;
        if (first && shadow_addrs_.count(first)) first = 0;
        // And only where the class the object names is one Swift built. The
        // library's own retain reads a Swift refcount out of the object and
        // walks the class as Swift metadata; an Objective-C class_t is
        // neither, and handing one over faulted several megabytes into the
        // library's data. The low bits of a class's data pointer are what say
        // so -- the same bits materialiseClass reads to know a swift_class_t
        // from a class_t.
        if (first) {
            const bool klass_readable =
                memory_.isMapped(first) &&
                memory_.regionEnd(first) >=
                    static_cast<uint64_t>(first) + kClassData + 4;
            if (!klass_readable ||
                (memory_.read<uint32_t>(first + kClassData) & 3u) == 0) {
                first = 0;
            }
        }
        if (first && memory_.isMapped(first)) {
            if (uint32_t real = loader_.overriddenAddress(std::string(sym))) {
                std::string why;
                uint64_t out = 0;
                std::vector<uint32_t> args{obj};
                if (times != 1) args.push_back(times);
                if (!callGuest(real & ~1u, args, {}, &out, &why)) {
                    r.error = std::string(sym) + ": " + why;
                    return r;
                }
                returnToGuest(interpreter, static_cast<uint32_t>(out));
                r.handled = true;
                return r;
            }
        }
        returnToGuest(interpreter, obj);
        r.handled = true;
        return r;
    }
    }  // and on into case 24
    // Swift asks what an object is by reading its first word. A token for a
    // host object has no first word, so the question is answered here: the
    // class this side can vouch for, given back as the guest-readable class_t
    // that stands for it. A guest object still answers with its own isa,
    // which is what its own runtime would have read.
    // The three metadata questions, and one rule: anything guest-readable is
    // handed to the implementation this side displaced. Shadows and shells
    // made every class and every crossing object readable, and libswiftCore's
    // own code is the only code that builds what compiled Swift goes on to
    // walk. Answering with the class itself was almost right and failed one
    // layer down: a pure Objective-C class used as a generic argument must be
    // *wrapped* -- the runtime allocates an ObjCClassWrapper record whose
    // value-witness table sits the word before its address point -- and the
    // identity answer put a shadow where a wrapper belonged.
    // _conditionallyBridgeFromObjectiveC then read the shadow's absent
    // witness table and an analytics bridge died on the null.
    //
    // The bridge still answers first for what only it understands: a raw
    // handle with no memory behind it, on the paths shells have not reached.
    case 24: {
    if (sym == "_swift_getObjectType" ||
        sym == "_swift_getObjCClassMetadata" ||
        // "Initialized" is the whole of the difference from the line above:
        // Swift asks for the class only after its metadata has been brought
        // up, and every class here is brought up when its image is read. So
        // the class is its own answer, which is what the two below already
        // agree on. A Swift class reached from Objective-C -- `[AppendMusic
        // foo]` in a tweak -- goes through this and nothing else.
        sym == "_swift_getInitializedObjCClass" ||
        sym == "_swift_getMetatypeMetadata") {
        const uint32_t arg = cpu.r[0];
        const bool readable =
            arg && !isHandle(arg) && !Loader::isTrap(arg) &&
            memory_.isMapped(arg) &&
            memory_.regionEnd(arg) >= static_cast<uint64_t>(arg) + 8;
        if (readable) {
            if (uint32_t real = loader_.overriddenAddress(std::string(sym))) {
                std::string why;
                uint64_t out = 0;
                if (!callGuest(real & ~1u, {arg}, {}, &out, &why)) {
                    r.error = std::string(sym) + ": " + why;
                    return r;
                }
                returnToGuest(interpreter, static_cast<uint32_t>(out));
                r.handled = true;
                return r;
            }
        }
        // No displaced implementation, or nothing readable to hand it. The
        // old answers: an object resolves to its class's shadow, a class is
        // its own metadata.
        uint32_t out = arg;
        if (sym == "_swift_getObjectType") {
            id obj = (id)objectFor(arg);
            const void* c = obj ? nativeClassOf(obj) : nullptr;
            out = 0;
            if (c && isRegisteredClass(c)) {
                out = guestShadowClass(const_cast<void*>(c));
            } else if (readable) {
                out = memory_.read<uint32_t>(arg);
            }
        }
        returnToGuest(interpreter, out);
        r.handled = true;
        return r;
    }
    }  // and on into case 25
    // Both answer a pointer into the string's own storage, or null when there
    // isn't one to give. Null is always a legal answer -- every caller has to
    // fall back to CFStringGetCString -- and it is the only honest one here:
    // the storage is this side's and the guest cannot read it. Not generated,
    // because a `const char*` return is exactly what the generator refuses.
    // What Swift uses to find its type metadata: it asks to be told about
    // every image and reads __swift2_proto out of each. There is no dyld here
    // and the images are not Mach-O, so the headers are built for it -- see
    // machHeaders -- and the callback is called once per image, now, the way
    // dyld calls it for everything already loaded.
    case 25: {
    if (sym == "__dyld_register_func_for_add_image") {
        const uint32_t fn = cpu.r[0] & ~1u;
        if (fn) {
            for (const auto& [header, slide] : machHeaders()) {
                std::string why;
                if (!callGuest(fn, {header, slide}, {}, nullptr, &why)) {
                    r.error = "_dyld_register_func_for_add_image: " + why;
                    return r;
                }
            }
        }
        returnToGuest(interpreter, 0);
        r.handled = true;
        return r;
    }
    }  // and on into case 26
    // The other half of the walk: given one of the headers above and a
    // section's name, the address of that section and how long it is. Answered
    // from the image the header stands for rather than by reading the header
    // back, because the image is where the sections really are.
    case 26: {
    // The older spelling of the same question, about the main executable and
    // with no header to name it by: getsectdata answers the section's address
    // as the file has it, which is where this side maps the executable. A
    // guest's script engine can read its compiled scripts out of a section of
    // its own this way, and stopped on the missing bridge. getsectdatafromheader
    // names the header but asks the same thing, and is answered the same way
    // for the executable's.
    if (sym == "_getsectdata" || sym == "_getsectdatafromheader") {
        const bool with_header = sym == "_getsectdatafromheader";
        const uint32_t header = with_header ? cpu.r[0] : 0;
        const std::string seg = guestString(with_header ? cpu.r[1] : cpu.r[0]);
        const std::string sect = guestString(with_header ? cpu.r[2] : cpu.r[1]);
        const uint32_t size_out = with_header ? cpu.r[3] : cpu.r[2];
        uint32_t addr = 0, size = 0;
        const auto& headers = machHeaders();
        size_t which = 0;
        if (with_header) {
            which = headers.size();
            for (size_t i = 0; i < headers.size(); ++i)
                if (headers[i].first == header) which = i;
        }
        if (which < loader_.images().size()) {
            if (const ImageSection* found = loader_.images()[which].first->findSection(seg, sect)) {
                addr = found->addr;
                size = found->size;
            }
        }
        if (size_out && memory_.isWritable(size_out)) memory_.write<uint32_t>(size_out, size);
        returnToGuest(interpreter, size ? addr : 0u);
        r.handled = true;
        return r;
    }
    if (sym == "_getsectiondata" || sym == "_getsectbynamefromheader") {
        const uint32_t header = cpu.r[0];
        const std::string seg = guestString(cpu.r[1]);
        const std::string sect = guestString(cpu.r[2]);
        const uint32_t size_out = cpu.r[3];
        uint32_t addr = 0, size = 0;
        const auto& headers = machHeaders();
        for (size_t i = 0; i < headers.size() && i < loader_.images().size(); ++i) {
            if (headers[i].first != header) continue;
            const Image* img = loader_.images()[i].first;
            const uint32_t slide = headers[i].second;
            if (const ImageSection* found = img->findSection(seg, sect)) {
                addr = found->addr + slide;
                size = found->size;
            }
            break;
        }
        if (sym == "_getsectiondata") {
            if (size_out && memory_.isWritable(size_out)) {
                memory_.write<uint32_t>(size_out, size);
            }
            returnToGuest(interpreter, size ? addr : 0u);
        } else {
            // getsectbynamefromheader answers the section record, which this
            // side does not keep in the guest's layout. Nothing that matters
            // here asks for it; saying so beats answering with a wrong shape.
            returnToGuest(interpreter, 0);
        }
        r.handled = true;
        return r;
    }
    }  // and on into case 27
    // Nothing is ever unloaded here, so a remove callback has nothing to say.
    case 27: {
    if (sym == "__dyld_register_func_for_remove_image") {
        returnToGuest(interpreter, 0);
        r.handled = true;
        return r;
    }
    }  // and on into case 28
    // The string's bytes, where the era's CoreFoundation had them to hand.
    // NULL is within CFStringGetCStringPtr's contract, and it is also an answer
    // no app of the era ever saw for a string of plain ASCII: those were kept
    // eight bits wide, and a request in any encoding that is ASCII below 0x80
    // found them. Several apps in the corpus make a CFUUID string, ask for its
    // fastest encoding and its pointer, and hand the pointer straight to
    // +stringWithCString:encoding:, which raises "NULL cString" -- and the
    // launch, or the block it was in, ended there.
    //
    // So the answer is a copy in the encoding asked for, one per distinct
    // text and kept for the session, as UTF8String's is. Only for the
    // encodings that agree with ASCII: a pointer is to bytes the guest reads
    // up to a zero, and a sixteen-bit encoding has no such bytes.
    // CFStringGetCharactersPtr stays NULL; its callers were always told it
    // may be, because eight-bit storage left it nothing to point at.
    case 28: {
    if (sym == "_CFStringGetCStringPtr") {
        const void* s = objectFor(cpu.r[0]);
        const CFStringEncoding enc = cpu.r[1];
        const bool ascii_below =
            enc == kCFStringEncodingMacRoman || enc == kCFStringEncodingASCII ||
            enc == kCFStringEncodingUTF8 || enc == kCFStringEncodingISOLatin1 ||
            enc == kCFStringEncodingWindowsLatin1 || enc == kCFStringEncodingNextStepLatin ||
            enc == kCFStringEncodingNonLossyASCII;
        uint32_t answer = 0;
        if (s && ascii_below && isNativeObject(s) && !cfHeaderIsGone(s) &&
            CFGetTypeID((CFTypeRef)s) == CFStringGetTypeID()) {
            CFStringRef str = (CFStringRef)s;
            const CFIndex room =
                CFStringGetMaximumSizeForEncoding(CFStringGetLength(str), enc) + 1;
            if (room > 0 && room <= (1 << 20)) {
                std::vector<char> bytes(static_cast<size_t>(room));
                if (CFStringGetCString(str, bytes.data(), room, enc)) {
                    answer = guestCString(bytes.data());
                }
            }
        }
        returnToGuest(interpreter, answer);
        r.handled = true;
        return r;
    }
    if (sym == "_CFStringGetCharactersPtr") {
        returnToGuest(interpreter, 0);
        r.handled = true;
        return r;
    }
    }  // and on into case 29
    case 29: {
    if (sym == "_class_getInstanceSize") {
        Class cls = (Class)objectFor(cpu.r[0]);
        returnToGuest(interpreter,
                      cls ? static_cast<uint32_t>(class_getInstanceSize(cls)) : 0u);
        r.handled = true;
        return r;
    }
    }  // and on into case 30
    // A method the guest installs at run time rather than in its method list.
    // Unity's launch reaches for this to give its view controller the rotation
    // callbacks the version of iOS it finds actually asks for -- a decision no
    // compiled method list can carry -- and refusing it ends the launch.
    // An IMP asked for by runtime call rather than by message: same answer
    // methodForSelector: gives. A guest implementation is branchable as it
    // stands; a framework's is the send trap, whose register layout an IMP
    // call already has.
    case 30: {
    // The _stret form differs only in which send an IMP-less answer stands
    // for: a structure return arrives with the buffer in r0, and the send
    // that knows that is objc_msgSend_stret.
    if (sym == "_class_getMethodImplementation" ||
        sym == "_class_getMethodImplementation_stret") {
        Class target = (Class)objectFor(cpu.r[0]);
        if (!target) target = (Class)classForGuestAddress(cpu.r[0]);
        const CachedSel& gm_cs = cachedSelector(cpu.r[1]);
        uint32_t answer = 0;
        if (target && gm_cs.sel) {
            const SEL gm_sel = (SEL)gm_cs.sel;
            // The guest's own implementation, from the class asked up to the
            // first class that has the selector of its own: past that, a
            // guest method higher up is not what this class runs.
            for (Class c = target; c && !answer; c = class_getSuperclass(c)) {
                auto it = guest_imps_.find({(const void*)c, (const void*)gm_sel});
                if (it != guest_imps_.end()) {
                    answer = it->second;
                    break;
                }
                unsigned n = 0;
                Method* list = class_copyMethodList(c, &n);
                bool own = false;
                for (unsigned i = 0; i < n && !own; ++i) {
                    const IMP imp = method_getImplementation(list[i]);
                    own = method_getName(list[i]) == gm_sel && imp != (IMP)guestDealloc &&
                          imp != (IMP)guestAllocWithZone;
                }
                free(list);
                if (own) break;
            }
            // And a framework's: the body the class runs now, given a selector
            // of its own on the class that holds it, and answered with a trap
            // that sends that one. The send trap that used to be answered
            // looks the selector up again from the receiver -- and the caller
            // passes whatever selector it likes. A guest's method, exchanged
            // with -[UINavigationBar layoutSubviews], can call the original as
            //   class_getMethodImplementation([self class],
            //       @selector(itsOwnName))(self, @selector(layoutSubviews))
            // so the send re-sent -layoutSubviews, which is the guest's again:
            // the launcher's own SwiftUI navigation bar went round it until
            // the stack ran out.
            //
            // Only for a method the guest exchanged: for any other, sending the
            // selector finds the same body, and an alias per body would spend
            // the trap reserve on an SDK that asks of every method it can see.
            Method m = answer ? nullptr : class_getInstanceMethod(target, gm_sel);
            const bool exchanged =
                m && std::any_of(host_exchanges_.begin(), host_exchanges_.end(),
                                 [&](const std::pair<const void*, const void*>& x) {
                                     return x.first == (const void*)m ||
                                            x.second == (const void*)m;
                                 });
            if (!exchanged) m = nullptr;
            const IMP cur = m ? method_getImplementation(m) : nullptr;
            const char* types = m ? method_getTypeEncoding(m) : nullptr;
            if (cur && cur != (IMP)_objc_msgForward && types && *types) {
                Class holder = target;
                for (Class up = class_getSuperclass(holder);
                     up && class_getInstanceMethod(up, gm_sel) == m;
                     up = class_getSuperclass(up)) {
                    holder = up;
                }
                const auto key = std::make_tuple((const void*)holder, (const void*)gm_sel,
                                                 (const void*)cur);
                auto known = g_impl_aliases.find(key);
                if (known == g_impl_aliases.end()) {
                    char made[320];
                    snprintf(made, sizeof made, "ios32impl_%c%s_%s_%lx",
                             class_isMetaClass(holder) ? '+' : '-', class_getName(holder),
                             sel_getName(gm_sel), (unsigned long)(uintptr_t)cur);
                    const SEL alias = sel_registerName(made);
                    if (class_addMethod(holder, alias, cur, types) ||
                        class_getInstanceMethod(holder, alias)) {
                        known = g_impl_aliases.emplace(key, made).first;
                        noteAliasStandsFor(made, gm_sel);
                    }
                }
                if (known != g_impl_aliases.end()) {
                    const std::string trap = "_ios32_msgorig_" + known->second;
                    const bool fresh = orig_send_.find(trap) == orig_send_.end();
                    answer = loader_.trapForSymbol(trap);
                    if (answer && fresh) {
                        orig_send_[trap] = {guestCString(known->second.c_str()),
                                            encodingReturnsStret(types)};
                        ++orig_sends_;
                    }
                }
            }
            // And a framework's body asked of a class that a guest class below
            // it has the selector of its own on. The send trap looks the
            // selector up from the receiver, and an IMP asked of a superclass
            // is meant for exactly the receivers that do not run that body:
            // the instances of the subclass. A weak-reference library of this
            // era makes a subclass of each class it watches, gives it a
            // -release of its own, and has that call
            //   class_getMethodImplementation(realSuperclass, @selector(release))
            // -- answered with the send, its own -release again, until the
            // main stack ran out. Answered instead with the trap
            // -methodForSelector: answers for the same reason, which sends
            // from the class asked the way objc_msgSendSuper does: see
            // "_ios32_imp_from$". One per class, since the selector arrives
            // with the call; and not for a structure return, which that trap
            // does not take.
            //
            // Only where a guest class below has the selector, for the trap
            // reserve the alias above is careful with.
            const void* below = answer || sym != "_class_getMethodImplementation"
                                    ? nullptr
                                    : overriddenBelow((const void*)target, (const void*)gm_sel);
            if (below) {
                Method had = class_getInstanceMethod(target, gm_sel);
                const char* types = had ? method_getTypeEncoding(had) : nullptr;
                while (types && strchr("rnNoORV", *types)) ++types;
                if (types && *types != '{') {
                    answer = loader_.trapForSymbol(std::string("_ios32_imp_from$") +
                                                   (class_isMetaClass(target) ? "+" : "") +
                                                   class_getName(target));
                }
                // Said a few times a session, with the class below: which apps
                // take this path is otherwise not visible from their logs.
                if (answer && imp_from_said_ < 3) {
                    ++imp_from_said_;
                    NSLog(@"ios32: the IMP of %c%s asked of %s is a send from that class, "
                          @"since %s below it has its own",
                          class_isMetaClass(target) ? '+' : '-', sel_getName(gm_sel),
                          class_getName(target), class_getName((Class)below));
                }
            }
            if (!answer)
                answer = loader_.trapForSymbol(sym == "_class_getMethodImplementation_stret"
                                                   ? "_objc_msgSend_stret"
                                                   : "_objc_msgSend");
            noteImpAsked(answer, target, gm_sel);
        }
        returnToGuest(interpreter, answer);
        r.handled = true;
        return r;
    }
    }  // and on into case 31
    // Swizzling, and the pieces an SDK of this era swizzles with.
    //
    // Analytics and crash reporters of 2016 all do the same thing: take a
    // method off a framework class, put their own in its place, and call the
    // original from it. Every one of those calls is here -- the Method token,
    // its implementation, and the exchange -- and without them the SDK either
    // installs nothing or installs half of a pair.
    //
    // A Method and an IMP are host addresses, so both travel as tokens; an
    // IMP the guest means to *call* is the one exception, and it gets the
    // send trap for the same reason methodForSelector: does.
    case 31: {
    if (sym == "_class_getInstanceMethod" || sym == "_class_getClassMethod") {
        Class cls = (Class)objectFor(cpu.r[0]);
        if (!cls) cls = (Class)classForGuestAddress(cpu.r[0]);
        const CachedSel& want = cachedSelector(cpu.r[1]);
        Method m = nullptr;
        if (cls && want.sel) {
            m = sym == "_class_getInstanceMethod"
                    ? class_getInstanceMethod(cls, (SEL)want.sel)
                    : class_getClassMethod(cls, (SEL)want.sel);
        }
        returnToGuest(interpreter, methodHandle(m, cls,
                                           sym == "_class_getClassMethod"));
        r.handled = true;
        return r;
    }
    }  // and on into case 32
    case 32: {
    if (sym == "_method_exchangeImplementations") {
        auto a = (Method)opaqueFor(cpu.r[0]);
        auto b = (Method)opaqueFor(cpu.r[1]);
        // A framework class's method the guest asked for by that class, and
        // that the class no longer has of its own -- class_getInstanceMethod
        // found it higher up. The guest meant that class: in its day the class
        // owned the method. A guest can exchange -[UINavigationBar
        // drawRect:] and -layoutSubviews with its own category methods, and
        // UINavigationBar today inherits both from UIView, so the exchange
        // went into UIView itself: every view drew through the guest's
        // drawing method, the launcher's own windows among them, and the
        // launcher's SwiftUI navigation bar called the guest's
        // layout method from its super call, which looked up the
        // original from the bar's class and found itself -- until the stack
        // ran out. The method is first given to the class the guest named,
        // with the body it inherits, and that one is exchanged; the classes
        // around it keep theirs, as they did on the guest's phone.
        auto localise = [&](Method m) -> Method {
            auto owner = method_owner_.find((const void*)m);
            if (owner == method_owner_.end()) return m;
            const Class asked = (Class)owner->second;
            const Class holder = (Class)methodHolder((const void*)m);
            if (!asked || !holder || asked == holder || isSynthesisedClass((const void*)asked))
                return m;
            const SEL sel = method_getName(m);
            if (!class_addMethod(asked, sel, method_getImplementation(m), method_getTypeEncoding(m)))
                return m;
            unsigned n = 0;
            Method* list = class_copyMethodList(asked, &n);
            Method own = nullptr;
            for (unsigned i = 0; i < n && !own; ++i)
                if (method_getName(list[i]) == sel) own = list[i];
            free(list);
            if (!own) return m;
            method_owner_[(const void*)own] = (void*)asked;
            static int said = 0;
            if (said++ < 8) {
                NSLog(@"ios32: %c[%s %s] is inherited from %s now; the exchange is made on "
                      @"%s alone, as it was when the class had its own",
                      class_isMetaClass(asked) ? '+' : '-', class_getName(asked),
                      sel_getName(sel), class_getName(holder), class_getName(asked));
            }
            return own;
        };
        if (a && b) {
            a = localise(a);
            b = localise(b);
        }
        if (a && b) {
            // What each answered with before, for the shutdown to set back:
            // see session_before_. Only a first touch is kept, so an exchange
            // of a method a category already took over records nothing new.
            const IMP before[2] = {method_getImplementation(a), method_getImplementation(b)};
            method_exchangeImplementations(a, b);
            // The class whose own list holds a Method, which
            // class_getInstanceMethod can have found above the class it was
            // asked about. Nil where the Method did not come from one here.
            auto holderOf = [&](Method m) -> Class { return (Class)methodHolder((const void*)m); };
            const Class holders[2] = {holderOf(a), holderOf(b)};
            for (int which = 0; which < 2; ++which) {
                if (holders[which] && !isSynthesisedClass((const void*)holders[which]))
                    noteBefore((const void*)holders[which],
                               (const void*)method_getName(which ? b : a), (void*)before[which]);
            }
            // Remembered for shutdown wherever either Method is a framework
            // class's: a class this app synthesised goes with the session,
            // and a framework's stays exchanged for the next one. See there.
            bool on_host = false;
            for (Class h : holders) {
                on_host = on_host || !h || !isSynthesisedClass((const void*)h);
            }
            if (on_host) host_exchanges_.push_back({(const void*)a, (const void*)b});
            // And the guest-to-guest table told, which the runtime is not.
            // A send from guest code to a method the guest wrote branches
            // straight to the guest_imps_ entry without asking libobjc, so
            // after the swap that entry still named the method's old body.
            // Three20 exchanges -[UIViewController dealloc] with its own
            // -ttdealloc, which ends in [self ttdealloc] meaning the
            // original. The table answered ttdealloc with ttdealloc, and
            // a guest built on it recursed off the bottom of its stack on the
            // first controller it released.
            //
            // Each entry is re-read from what the runtime now holds rather
            // than the two entries swapped: a host class keeps an exchange
            // past the session that made it, so a relaunch that exchanges
            // again puts the runtime back, and the table has to follow.
            ClassRealm* realm = static_cast<ClassRealm*>(class_realm_);
            for (int which = 0; which < 2; ++which) {
                const Method m = which ? b : a;
                const Class holder = holders[which];
                if (!holder) continue;
                const std::pair<const void*, const void*> key{
                    (const void*)holder, (const void*)method_getName(m)};
                const IMP now = method_getImplementation(m);
                const Trampoline* t = nullptr;
                if (realm) {
                    for (const auto& [k, tr] : realm->imps) {
                        if (tr && tr->code == (void*)now) { t = tr; break; }
                    }
                }
                if (t && t->guest_imp) {
                    noteGuestImpSelector(key.second);
                    guest_imps_[key] = t->guest_imp;
                    guest_imps_withdrawn_.erase(key);
                    if (t->imp_block) guest_imp_blocks_[key] = t->imp_block;
                    else guest_imp_blocks_.erase(key);
                } else {
                    guest_imps_.erase(key);
                    noteGuestImpSelector(key.second);
                    guest_imps_withdrawn_.insert(key);
                    guest_imp_blocks_.erase(key);
                }
            }
        }
        returnToGuest(interpreter, 0);
        r.handled = true;
        return r;
    }
    }  // and on into case 33
    case 33: {
    // method_invoke(receiver, method, ...): the method's selector sent to the
    // receiver with the rest of the arguments where they already are, which
    // is objc_msgSend's layout with the Method in the selector's place.
    if (sym == "_method_invoke") {
        auto m = (Method)opaqueFor(cpu.r[1]);
        if (!m) {
            returnToGuest(interpreter, 0);
            r.handled = true;
            return r;
        }
        cpu.r[1] = guestSelector(sel_getName(method_getName(m)));
        return msgSend(interpreter, false, false);
    }
    if (sym == "_method_getImplementation" || sym == "_method_setImplementation" ||
        sym == "_method_getName" || sym == "_method_getTypeEncoding" ||
        sym == "_method_getDescription") {
        auto m = (Method)opaqueFor(cpu.r[0]);
        if (!m) {
            returnToGuest(interpreter, 0);
            r.handled = true;
            return r;
        }
        if (sym == "_method_getDescription") {
            // struct objc_method_description is the selector and the types.
            // libobjc answers with a pointer into the method itself, which
            // lives as long as its class; this is a cell per distinct pair,
            // which lives as long as the session.
            const char* name = sel_getName(method_getName(m));
            const char* enc = method_getTypeEncoding(m);
            uint32_t& cell = method_descriptions_[std::string(name) + '\0' + (enc ? enc : "")];
            if (!cell && (cell = allocGuest(8))) {
                memory_.write<uint32_t>(cell, guestSelector(name));
                memory_.write<uint32_t>(cell + 4, enc ? guestCString(enc) : 0u);
            }
            returnToGuest(interpreter, cell);
        } else if (sym == "_method_getName") {
            returnToGuest(interpreter, guestSelector(sel_getName(method_getName(m))));
        } else if (sym == "_method_getTypeEncoding") {
            const char* enc = method_getTypeEncoding(m);
            returnToGuest(interpreter, enc ? guestCString(enc) : 0u);
        } else if (sym == "_method_setImplementation") {
            // What this hands over is one of the guest's own functions, to be
            // called as a native IMP -- and the only address that can be is a
            // trampoline this side builds, which is added to a *class*. A
            // Method does not say which class it came from, which is why this
            // used to be refused and named; the class is remembered instead,
            // where it is still in hand, at the class_getInstanceMethod or
            // class_getClassMethod that handed the token out. See methodHandle.
            //
            // Unity is what needed it. Its UnityRenderingView declares
            //
            //     + (Class)layerClass { return nil; }
            //
            // -- eight bytes, `mov r0, #0; bx lr` -- and picks the real one in
            // +InitializeForAPI:, by swizzling that method with
            // method_setImplementation. Refused, the nil stays: UIView is told
            // its layer class is nil, builds no layer, and the first time UIKit
            // adds the view to a hierarchy it does
            //
            //     objc_setAssociatedObject(view->_layer, key, view, RETAIN)
            //
            // on a null layer and the process is gone. One Unity guest died
            // there on every launch, in -[UIWindow setRootViewController:],
            // with nothing in the log between the swizzle and the fault.
            //
            // Answered with the implementation that was there, the way libobjc
            // does -- a swizzler keeps it to call the original through.
            //
            // Which class it belongs to decides the answer, so it is asked
            // first. This used to take the first entry in guest_imps_ with a
            // matching *selector*, whatever class it was on, and to fall back
            // to the send trap -- and the send trap is the one address that
            // cannot be right here, because the swizzle is what makes an
            // ordinary send find the new implementation. See
            // displacedImplementation.
            //
            // Asked of the class whose list holds the Method, not the class it
            // was looked up from: see methodHolder. The two differ for an
            // inherited method, and a swizzler that adds to the subclass in
            // between is then told about its own addition. A guest's GIF
            // category can take -willMoveToSuperview: from UIImageView -- UIView's
            // -- add its own to UIImageView, and put "the original" under
            // a selector of its own; asked by name it gets its own hook back
            // and calls itself until the stack runs out.
            auto owner = method_owner_.find((const void*)m);
            void* holder = methodHolder((const void*)m);
            if (!holder && owner != method_owner_.end()) holder = owner->second;
            const uint32_t was =
                !holder ? 0
                        : displacedImplementation(holder,
                                                  (const void*)method_getName(m),
                                                  sel_getName(method_getName(m)),
                                                  nullptr);
            const uint32_t blk = impBlockFor(cpu.r[1]);
            const bool done =
                holder && cpu.r[1] &&
                addGuestMethod(holder, sel_getName(method_getName(m)),
                               method_getTypeEncoding(m)
                                   ? method_getTypeEncoding(m)
                                   : std::string(),
                               blk ? blockInvokeOf(blk) : cpu.r[1], blk, true);
            // The same registration a guest category on a framework class
            // gets, and a swizzle is the same exception: without it the send
            // path reads an instance of the class as the leftover of a
            // finished session and declines the message.
            //
            // Unconditionally, without asking which side owns the class,
            // because for a guest's own class the entry cannot matter: the
            // decline it suppresses only fires for a receiver that arrived as
            // a handle, and an instance of a guest class has a guest address.
            if (done && holder) {
                category_hosts_.insert(holder);
            }
            if (!done) {
                static bool said = false;
                if (!said) {
                    said = true;
                    NSLog(@"ios32: method_setImplementation of %s could not be "
                          @"installed%s", sel_getName(method_getName(m)),
                          !holder
                              ? "; the Method did not come from a "
                                "class_get*Method here"
                              : "");
                }
            }
            returnToGuest(interpreter, was);
        } else {
            // An IMP the guest is going to branch to, and the same question
            // -setImplementation answers: what a swizzler will call the
            // original through.
            //
            // This used to take the first entry in guest_imps_ with a matching
            // *selector*, whatever class it was on, and to fall back to the
            // send trap. Both halves are wrong for a framework method, and the
            // second is the worse one: installing the replacement is what
            // makes an ordinary send find the replacement, so calling through
            // the trap comes straight back and never stops. Logos'
            // substrate-free generator saves this IMP and %orig calls it, so
            // -[CADisplayLink setFrameInterval:] hooked that way would have
            // recursed until the stack ran out. See displacedImplementation.
            // Of the class whose list holds it; see methodHolder and the
            // setter above.
            auto owner = method_owner_.find((const void*)m);
            void* holder = methodHolder((const void*)m);
            if (!holder && owner != method_owner_.end()) holder = owner->second;
            const uint32_t answer =
                !holder ? 0
                        : displacedImplementation(holder,
                                                  (const void*)method_getName(m),
                                                  sel_getName(method_getName(m)),
                                                  nullptr);
            returnToGuest(interpreter, answer);
        }
        r.handled = true;
        return r;
    }
    }  // and on into case 34
    // A guest block standing in as an IMP.
    //
    // libobjc builds a trampoline that shuffles registers -- self becomes the
    // block's second argument, the block itself takes register zero, and _cmd
    // is dropped, because a block has nowhere to put one. Nothing about the
    // signature is known here yet: the types string arrives with
    // class_addMethod, which is where the trampoline is really built, so this
    // only has to hand back something that names the block and comes back
    // recognisable. Realm installs every accessor on every model class this
    // way.
    //
    // The literal is copied first, for the reason blockFor gives: what the
    // guest passes is usually on its stack, and the class outlives the frame.
    case 34: {
    if (sym == "_imp_implementationWithBlock") {
        const uint32_t block = cpu.r[0];
        uint32_t kept = 0;
        if (block) {
            // blockFor is what copies a stack literal onto the guest heap
            // and keeps it; `guest` is where the copy ended up, and it is
            // the address the invoke has to be handed as its own first
            // argument.
            if (void* w = blockFor(block, "imp_implementationWithBlock")) {
                kept = static_cast<GuestBlock*>(w)->guest;
            }
        }
        // Its own tag rather than an opaque handle, because the guest hands
        // this straight back to class_addMethod, where a word that is not one
        // of these has to read as an ordinary guest function pointer.
        const uint32_t imp = kept ? (kImpBlockTag | static_cast<uint32_t>(
                                         imp_blocks_.size() + 1))
                                  : 0;
        if (imp) imp_blocks_[imp] = kept;
        returnToGuest(interpreter, imp);
        r.handled = true;
        return r;
    }
    }  // and on into case 35
    case 35: {
    if (sym == "_imp_getBlock") {
        returnToGuest(interpreter, impBlockFor(cpu.r[0]));
        r.handled = true;
        return r;
    }
    }  // and on into case 36
    case 36: {
    if (sym == "_imp_removeBlock") {
        // The trampoline the IMP is installed in stays: a class that is still
        // holding it would otherwise branch into a freed closure. What goes is
        // this side's claim that the word means a block, which is all the
        // runtime promises -- and the guest's own copy of the literal, which
        // nothing can reach once the class no longer names it.
        const bool had = imp_blocks_.erase(cpu.r[0]) != 0;
        returnToGuest(interpreter, had ? 1u : 0u);
        r.handled = true;
        return r;
    }
    }  // and on into case 37
    case 37: {
    if (sym == "_class_replaceMethod") {
        Class target = (Class)objectFor(cpu.r[0]);
        if (!target) target = (Class)classForGuestAddress(cpu.r[0]);
        const CachedSel& rs = cachedSelector(cpu.r[1]);
        const uint32_t blk = impBlockFor(cpu.r[2]);
        // What it answers is the implementation it replaced, not whether it
        // did -- an IMP, which a swizzler keeps and calls the original
        // through. This answered 1, and a guest's injection library stored
        // it as -init's original and branched there: the Thumb bit off, pc 0,
        // "no IR at pc at 0" from every -init it had injected, retried until
        // the launch was given up on. Only the class's own method counts, as
        // libobjc counts it -- an inherited one is added over, and the answer
        // is NULL -- and it is looked up before it is replaced.
        uint32_t was = 0;
        if (target && rs.sel) {
            auto own = guest_imps_.find({(const void*)target, rs.sel});
            if (own != guest_imps_.end()) {
                was = own->second;
            } else {
                unsigned n = 0;
                Method* list = class_copyMethodList(target, &n);
                bool here = false;
                for (unsigned i = 0; i < n && !here; ++i)
                    here = method_getName(list[i]) == (SEL)rs.sel;
                free(list);
                if (here) was = displacedImplementation(target, rs.sel, rs.name, nullptr);
            }
        }
        if (target && rs.sel && cpu.r[2]) {
            addGuestMethod(target, rs.name, guestString(cpu.r[3]),
                           blk ? blockInvokeOf(blk) : cpu.r[2], blk, true);
        }
        returnToGuest(interpreter, was);
        r.handled = true;
        return r;
    }
    }  // and on into case 38
    // MobileSubstrate's hook, which is what a Theos tweak is built out of.
    //
    //     void MSHookMessageEx(Class cls, SEL sel, IMP hook, IMP *old)
    //
    // and it is class_replaceMethod with the old implementation handed back,
    // which is the pair this file already answers separately. A tweak written
    // with logos -- %hook, %orig -- compiles to one of these per hooked method
    // in a constructor, so answering it is the difference between a dylib
    // whose initialisers run and a dylib that does anything.
    //
    // The one thing it must get right is `old`: %orig calls through it, so it
    // has to be an address the guest can branch to. That is the same answer
    // methodForSelector: gives -- the guest's own implementation where this
    // side has one, and the send trap otherwise, which ends in the ordinary
    // dispatch and so in the method the hook replaced.
    //
    // MSHookMessageEx and not MSHookMessage: the older two-argument spelling
    // takes the class by name and no tweak built this decade emits it.
    case 38: {
    if (sym == "_MSHookMessageEx") {
        // Which side the class belongs to, asked the same way the category
        // reader asks it: a class this side owns arrives as a handle or as a
        // shadow, and objectFor is what turns either of those into a Class.
        // Everything below forks on it, because a hook on the app's own class
        // and a hook on a framework's are different problems.
        Class target = (Class)objectFor(cpu.r[0]);
        const bool host_owned = target != nil;
        if (!target) target = (Class)classForGuestAddress(cpu.r[0]);
        const CachedSel& hooked = cachedSelector(cpu.r[1]);
        const uint32_t hook = cpu.r[2];
        const uint32_t out = cpu.r[3];
        uint32_t was = 0;
        const char* through = nullptr;
        if (target && hooked.sel) {
            const uint32_t blk = impBlockFor(hook);
            std::string types;
            if (Method prior = class_getInstanceMethod(target, (SEL)hooked.sel)) {
                if (const char* enc = method_getTypeEncoding(prior)) types = enc;
            }
            // Looked up before the replacement, which is the whole point of
            // the argument.
            was = displacedImplementation(target, hooked.sel, hooked.name, &through);
            if (hook) {
                // Replacing rather than adding, which is the difference
                // between this and class_addMethod: the class already has an
                // implementation of a method a tweak wants to hook, and
                // class_addMethod refuses in exactly that case. It refused
                // silently -- guest_imps_ recorded the hook and the class kept
                // its own -- so the two halves disagreed and the hook only
                // ever ran for sends that came through this bridge.
                addGuestMethod(target, hooked.name, types,
                               blk ? blockInvokeOf(blk) : hook, blk, true);
                // And the same registration a guest category on a framework
                // class gets, for the same reason: without it the send path
                // reads an instance of this class as the leftover of a
                // finished session and declines the message. A tweak hooking
                // UIWindow is writing on a class this side owns, which is what
                // that set means.
                if (host_owned) category_hosts_.insert((const void*)target);
            }
        }
        if (out && memory_.regionEnd(out) >= static_cast<uint64_t>(out) + 4) {
            memory_.write<uint32_t>(out, was);
        }
        static uint32_t hooks = 0;
        if (++hooks <= 20) {
            NSLog(@"ios32: a tweak hooked %c[%s %s]; %%orig reaches %s",
                  target && class_isMetaClass(target) ? '+' : '-',
                  target ? class_getName(target) : "?",
                  hooked.name ? hooked.name : "?",
                  through ? through : "nothing");
        }
        returnToGuest(interpreter, was);
        r.handled = true;
        return r;
    }
    }  // and on into case 39
