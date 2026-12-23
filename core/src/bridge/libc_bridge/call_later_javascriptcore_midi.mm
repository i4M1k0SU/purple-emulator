// Part of core/src/bridge/libc_bridge.mm: LibcBridge::call: the names that came later: JavaScriptCore, CoreMIDI, Diffie-Hellman, and more of libgcc.
    if (sym == "_xmlURIUnescapeString") {
        // (string, length, target): into the guest's target, or a new block.
        const uint32_t s0 = a.next();
        const int32_t len = static_cast<int32_t>(a.next());
        const uint32_t target = a.next();
        std::string t = gstr(s0);
        if (len > 0 && static_cast<size_t>(len) < t.size()) t.resize(static_cast<size_t>(len));
        char* out = xmlURIUnescapeString(t.c_str(), static_cast<int>(t.size()), nullptr);
        if (!out) { ret32(cpu, 0); return true; }
        const size_t n = strlen(out);
        uint32_t at = target;
        if (!at) at = heap_.alloc(static_cast<uint32_t>(n) + 1);
        if (at && range(at, n + 1)) memcpy(memory.host(at), out, n + 1);
        xmlFree(out);
        ret32(cpu, at);
        return true;
    }
    // ---- CoreMIDI, opened rather than linked
    //
    // Every MIDI object is a UInt32 on both sides, so clients, ports and
    // endpoints cross as themselves; a packet list is laid out the same on
    // both, packed to four, and is worked on where it lies. Notifications are
    // not delivered -- the guest's procedure is not handed over -- and an
    // input port drops what a source sends, said once: both would be guest
    // code called on CoreMIDI's own thread.
    if (sym == "_MIDIClientCreate" || sym == "_MIDIClientDispose" || sym == "_MIDIOutputPortCreate" ||
        sym == "_MIDIInputPortCreate" || sym == "_MIDIPortDispose" || sym == "_MIDIEndpointDispose" ||
        sym == "_MIDIGetNumberOfDestinations" || sym == "_MIDIGetDestination" ||
        sym == "_MIDIGetNumberOfSources" || sym == "_MIDIGetSource" || sym == "_MIDIPortConnectSource" ||
        sym == "_MIDIPortDisconnectSource" || sym == "_MIDIObjectGetIntegerProperty" ||
        sym == "_MIDIObjectGetStringProperty" || sym == "_MIDIPacketListInit" || sym == "_MIDIPacketListAdd" ||
        sym == "_MIDISend") {
        static void* lib = dlopen("/System/Library/Frameworks/CoreMIDI.framework/CoreMIDI", RTLD_LAZY);
        auto entry = [&](const char* name) { return lib ? dlsym(lib, name) : nullptr; };
        const std::string name(sym.c_str() + 1);
        constexpr int32_t kMIDIUnavailable = -10830;  // kMIDIServerStartErr's neighbour: no MIDI here
        if (!lib) {
            ret32(cpu, static_cast<uint32_t>(kMIDIUnavailable));
            return true;
        }
        auto put = [&](uint32_t at, uint32_t v) {
            if (at && range(at, 4)) memory.write<uint32_t>(at, v);
        };
        if (sym == "_MIDIClientCreate") {
            auto fn = (int32_t (*)(CFStringRef, void*, void*, uint32_t*))entry(name.c_str());
            auto label = (CFStringRef)objc.objectFor(a.next());
            a.next();
            a.next();
            const uint32_t out = a.next();
            uint32_t client = 0;
            const int32_t st = fn ? fn(label ? label : CFSTR("ios32"), nullptr, nullptr, &client) : kMIDIUnavailable;
            put(out, client);
            ret32(cpu, static_cast<uint32_t>(st));
            return true;
        }
        if (sym == "_MIDIOutputPortCreate") {
            auto fn = (int32_t (*)(uint32_t, CFStringRef, uint32_t*))entry(name.c_str());
            const uint32_t client = a.next();
            auto label = (CFStringRef)objc.objectFor(a.next());
            const uint32_t out = a.next();
            uint32_t port = 0;
            const int32_t st = fn ? fn(client, label ? label : CFSTR("out"), &port) : kMIDIUnavailable;
            put(out, port);
            ret32(cpu, static_cast<uint32_t>(st));
            return true;
        }
        if (sym == "_MIDIInputPortCreate") {
            using ReadProc = void (*)(const void*, void*, void*);
            auto fn = (int32_t (*)(uint32_t, CFStringRef, ReadProc, void*, uint32_t*))entry(name.c_str());
            const uint32_t client = a.next();
            auto label = (CFStringRef)objc.objectFor(a.next());
            a.next();
            a.next();
            const uint32_t out = a.next();
            uint32_t port = 0;
            const int32_t st = fn ? fn(client, label ? label : CFSTR("in"),
                                       [](const void*, void*, void*) {
                                           static bool said = false;
                                           if (!said) {
                                               said = true;
                                               NSLog(@"ios32: a MIDI source sent packets; a guest's input port "
                                                      "is not handed them");
                                           }
                                       },
                                       nullptr, &port)
                                    : kMIDIUnavailable;
            put(out, port);
            ret32(cpu, static_cast<uint32_t>(st));
            return true;
        }
        if (sym == "_MIDIGetNumberOfDestinations" || sym == "_MIDIGetNumberOfSources") {
            auto fn = (unsigned long (*)())entry(name.c_str());
            ret32(cpu, fn ? static_cast<uint32_t>(fn()) : 0);
            return true;
        }
        if (sym == "_MIDIGetDestination" || sym == "_MIDIGetSource") {
            auto fn = (uint32_t (*)(unsigned long))entry(name.c_str());
            const uint32_t i = a.next();
            ret32(cpu, fn ? fn(i) : 0);
            return true;
        }
        if (sym == "_MIDIClientDispose" || sym == "_MIDIPortDispose" || sym == "_MIDIEndpointDispose") {
            auto fn = (int32_t (*)(uint32_t))entry(name.c_str());
            const uint32_t object = a.next();
            ret32(cpu, static_cast<uint32_t>(fn ? fn(object) : kMIDIUnavailable));
            return true;
        }
        if (sym == "_MIDIPortConnectSource" || sym == "_MIDIPortDisconnectSource") {
            const uint32_t port = a.next(), source = a.next();
            int32_t st = kMIDIUnavailable;
            if (sym == "_MIDIPortConnectSource") {
                auto fn = (int32_t (*)(uint32_t, uint32_t, void*))entry(name.c_str());
                a.next();
                if (fn) st = fn(port, source, nullptr);
            } else if (auto fn = (int32_t (*)(uint32_t, uint32_t))entry(name.c_str())) {
                st = fn(port, source);
            }
            ret32(cpu, static_cast<uint32_t>(st));
            return true;
        }
        if (sym == "_MIDIObjectGetIntegerProperty") {
            auto fn = (int32_t (*)(uint32_t, CFStringRef, int32_t*))entry(name.c_str());
            const uint32_t object = a.next();
            auto prop = (CFStringRef)objc.objectFor(a.next());
            const uint32_t out = a.next();
            int32_t v = 0;
            const int32_t st = fn && prop ? fn(object, prop, &v) : kMIDIUnavailable;
            put(out, static_cast<uint32_t>(v));
            ret32(cpu, static_cast<uint32_t>(st));
            return true;
        }
        if (sym == "_MIDIObjectGetStringProperty") {
            auto fn = (int32_t (*)(uint32_t, CFStringRef, CFStringRef*))entry(name.c_str());
            const uint32_t object = a.next();
            auto prop = (CFStringRef)objc.objectFor(a.next());
            const uint32_t out = a.next();
            CFStringRef v = nullptr;
            const int32_t st = fn && prop ? fn(object, prop, &v) : kMIDIUnavailable;
            put(out, v ? objc.handleFor((void*)v) : 0);
            ret32(cpu, static_cast<uint32_t>(st));
            return true;
        }
        const uint8_t* base = memory.host(0);
        if (sym == "_MIDIPacketListInit") {
            auto fn = (const uint8_t* (*)(void*))entry(name.c_str());
            const uint32_t list = a.next();
            if (!fn || !range(list, 4 + 8 + 2)) { ret32(cpu, 0); return true; }
            const uint8_t* p = fn(memory.host(list));
            ret32(cpu, p ? static_cast<uint32_t>(p - base) : 0);
            return true;
        }
        if (sym == "_MIDIPacketListAdd") {
            // (list, size, current, time64, n, data): the time takes r3 and
            // the first stack word, with no alignment between.
            auto fn = (const uint8_t* (*)(void*, unsigned long, void*, uint64_t, unsigned long, const uint8_t*))
                entry(name.c_str());
            const uint32_t list = a.next(), size = a.next(), current = a.next();
            const uint64_t time = a.next64();
            const uint32_t n = a.next(), data = a.next();
            if (!fn || !range(list, size) || current < list || current >= list + size || (n && !range(data, n))) {
                ret32(cpu, 0);
                return true;
            }
            const uint8_t* p = fn(memory.host(list), size, memory.host(current), time, n, memory.host(data));
            ret32(cpu, p ? static_cast<uint32_t>(p - base) : 0);
            return true;
        }
        // MIDISend(port, destination, list): the list measured by its own
        // packets before CoreMIDI is pointed at it.
        auto fn = (int32_t (*)(uint32_t, uint32_t, const void*))entry(name.c_str());
        const uint32_t port = a.next(), dest = a.next(), list = a.next();
        uint32_t at = list + 4;
        const uint32_t count = range(list, 4) ? memory.read<uint32_t>(list) : 0;
        for (uint32_t i = 0; i < count && range(at, 10); ++i) at += (10 + memory.read<uint16_t>(at + 8) + 3) & ~3u;
        if (!fn || !count || !range(list, at - list)) {
            ret32(cpu, static_cast<uint32_t>(-50));
            return true;
        }
        ret32(cpu, static_cast<uint32_t>(fn(port, dest, memory.host(list))));
        return true;
    }
    // ---- JavaScriptCore's C API
    //
    // Opened rather than linked, as CoreMIDI is. Every reference -- a context,
    // a value, an object, a string, a class, a property-name array -- crosses
    // as an opaque token that is never looked into: a JSValueRef for a number
    // is no pointer at all, and asking it what it is would be the crash.
    // Arrays of values are the guest's words, read into the host's array.
    // Exceptions come back through the guest's cell as a token. A class's
    // callbacks are guest code entered from the trampolines below, inside the
    // guest's own call into JavaScript.
    // Named one by one below; this only spares every other name the walk.
    if (sym.size() > 3 && sym.str()[1] == 'J' && sym.str()[2] == 'S') {
        static void* lib = dlopen("/System/Library/Frameworks/JavaScriptCore.framework/JavaScriptCore", RTLD_LAZY);
        auto entry = [&](const char* name) { return lib ? dlsym(lib, name) : nullptr; };
#define IOS32_JS(name) static auto name##_fn = reinterpret_cast<decltype(&name)>(entry(#name))
        auto ref = [&](uint32_t h) -> void* { return const_cast<void*>(objc.opaqueFor(h)); };
        auto tok = [&](const void* p) -> uint32_t { return p ? objc.opaqueHandle(p) : 0; };
        auto ctx = [&](uint32_t h) { return static_cast<JSContextRef>(ref(h)); };
        auto val = [&](uint32_t h) { return static_cast<JSValueRef>(ref(h)); };
        auto obj = [&](uint32_t h) { return static_cast<JSObjectRef>(ref(h)); };
        auto jstr = [&](uint32_t h) { return static_cast<JSStringRef>(ref(h)); };
        auto putExc = [&](uint32_t at, JSValueRef e) {
            if (at && range(at, 4)) memory.write<uint32_t>(at, tok(e));
        };
        auto values = [&](uint32_t at, uint32_t n) {
            std::vector<JSValueRef> v;
            for (uint32_t i = 0; i < n && n < 4096 && range(at + 4 * i, 4); ++i) v.push_back(val(memory.read<uint32_t>(at + 4 * i)));
            return v;
        };
        auto retBool = [&](bool b) { ret32(cpu, b ? 1u : 0u); return true; };
        auto retTok = [&](const void* p) { ret32(cpu, tok(p)); return true; };
        // Strings
        if (sym == "_JSStringCreateWithCFString") {
            IOS32_JS(JSStringCreateWithCFString);
            auto text = (CFStringRef)objc.objectFor(a.next());
            return retTok(text && JSStringCreateWithCFString_fn ? JSStringCreateWithCFString_fn(text) : nullptr);
        }
        if (sym == "_JSStringCreateWithUTF8CString") {
            IOS32_JS(JSStringCreateWithUTF8CString);
            const uint32_t at = a.next();
            const std::string text = at ? gstr(at) : std::string();
            return retTok(JSStringCreateWithUTF8CString_fn ? JSStringCreateWithUTF8CString_fn(at ? text.c_str() : nullptr) : nullptr);
        }
        if (sym == "_JSStringRelease") {
            IOS32_JS(JSStringRelease);
            if (JSStringRef s0 = jstr(a.next())) if (JSStringRelease_fn) JSStringRelease_fn(s0);
            return true;
        }
        if (sym == "_JSStringCopyCFString") {
            IOS32_JS(JSStringCopyCFString);
            a.next();
            JSStringRef s0 = jstr(a.next());
            CFStringRef made = s0 && JSStringCopyCFString_fn ? JSStringCopyCFString_fn(nullptr, s0) : nullptr;
            ret32(cpu, made ? objc.handleFor((void*)made) : 0);
            return true;
        }
        if (sym == "_JSStringGetLength") {
            IOS32_JS(JSStringGetLength);
            JSStringRef s0 = jstr(a.next());
            ret32(cpu, s0 && JSStringGetLength_fn ? static_cast<uint32_t>(JSStringGetLength_fn(s0)) : 0);
            return true;
        }
        if (sym == "_JSStringGetCharactersPtr") {
            // The string's own UTF-16, mirrored into a cell per string.
            IOS32_JS(JSStringGetCharactersPtr);
            IOS32_JS(JSStringGetLength);
            JSStringRef s0 = jstr(a.next());
            if (!s0 || !JSStringGetCharactersPtr_fn || !JSStringGetLength_fn) { ret32(cpu, 0); return true; }
            const size_t n = JSStringGetLength_fn(s0);
            const std::string key = "\1jschars " + std::to_string(reinterpret_cast<uintptr_t>(s0));
            uint32_t& cellv = libc_text_cells_[key];
            if (!cellv) cellv = heap_.alloc(static_cast<uint32_t>(2 * n + 2));
            if (cellv) memcpy(memory.host(cellv), JSStringGetCharactersPtr_fn(s0), 2 * n);
            ret32(cpu, cellv);
            return true;
        }
        if (sym == "_JSStringIsEqualToUTF8CString") {
            IOS32_JS(JSStringIsEqualToUTF8CString);
            JSStringRef s0 = jstr(a.next());
            const std::string text = gstr(a.next());
            return retBool(s0 && JSStringIsEqualToUTF8CString_fn && JSStringIsEqualToUTF8CString_fn(s0, text.c_str()));
        }
        // Contexts
        if (sym == "_JSGlobalContextCreate") {
            IOS32_JS(JSGlobalContextCreate);
            auto cls = static_cast<JSClassRef>(ref(a.next()));
            return retTok(JSGlobalContextCreate_fn ? JSGlobalContextCreate_fn(cls) : nullptr);
        }
        if (sym == "_JSGlobalContextRetain" || sym == "_JSGlobalContextRelease") {
            IOS32_JS(JSGlobalContextRetain);
            IOS32_JS(JSGlobalContextRelease);
            const uint32_t h = a.next();
            auto g = static_cast<JSGlobalContextRef>(ref(h));
            if (g && sym == "_JSGlobalContextRetain" && JSGlobalContextRetain_fn) JSGlobalContextRetain_fn(g);
            if (g && sym == "_JSGlobalContextRelease" && JSGlobalContextRelease_fn) JSGlobalContextRelease_fn(g);
            ret32(cpu, sym == "_JSGlobalContextRetain" ? h : 0);
            return true;
        }
        if (sym == "_JSContextGetGlobalObject") {
            IOS32_JS(JSContextGetGlobalObject);
            JSContextRef c0 = ctx(a.next());
            return retTok(c0 && JSContextGetGlobalObject_fn ? JSContextGetGlobalObject_fn(c0) : nullptr);
        }
        if (sym == "_JSGarbageCollect") {
            IOS32_JS(JSGarbageCollect);
            if (JSContextRef c0 = ctx(a.next())) if (JSGarbageCollect_fn) JSGarbageCollect_fn(c0);
            return true;
        }
        if (sym == "_JSEvaluateScript") {
            // (context, script, this, source URL, starting line, &exception)
            IOS32_JS(JSEvaluateScript);
            JSContextRef c0 = ctx(a.next());
            JSStringRef script = jstr(a.next());
            JSObjectRef self_obj = obj(a.next());
            JSStringRef url = jstr(a.next());
            const int line = static_cast<int32_t>(a.next());
            const uint32_t exc_at = a.next();
            JSValueRef exc = nullptr;
            JSValueRef v = c0 && script && JSEvaluateScript_fn ? JSEvaluateScript_fn(c0, script, self_obj, url, line, &exc) : nullptr;
            putExc(exc_at, exc);
            return retTok(v);
        }
        // Values
        if (sym == "_JSValueGetType" || sym == "_JSValueIsBoolean" || sym == "_JSValueIsNumber" ||
            sym == "_JSValueIsObject" || sym == "_JSValueIsString" || sym == "_JSValueIsUndefined" ||
            sym == "_JSValueToBoolean") {
            IOS32_JS(JSValueGetType);
            IOS32_JS(JSValueToBoolean);
            JSContextRef c0 = ctx(a.next());
            JSValueRef v = val(a.next());
            if (!c0 || !v || !JSValueGetType_fn) { ret32(cpu, 0); return true; }
            const JSType t = JSValueGetType_fn(c0, v);
            if (sym == "_JSValueGetType") { ret32(cpu, static_cast<uint32_t>(t)); return true; }
            if (sym == "_JSValueToBoolean") return retBool(JSValueToBoolean_fn && JSValueToBoolean_fn(c0, v));
            const JSType want = sym == "_JSValueIsBoolean" ? kJSTypeBoolean : sym == "_JSValueIsNumber" ? kJSTypeNumber
                                : sym == "_JSValueIsObject" ? kJSTypeObject : sym == "_JSValueIsString" ? kJSTypeString
                                                                                  : kJSTypeUndefined;
            return retBool(t == want);
        }
        if (sym == "_JSValueIsInstanceOfConstructor") {
            IOS32_JS(JSValueIsInstanceOfConstructor);
            JSContextRef c0 = ctx(a.next());
            JSValueRef v = val(a.next());
            JSObjectRef ctor = obj(a.next());
            const uint32_t exc_at = a.next();
            JSValueRef exc = nullptr;
            const bool b = c0 && v && ctor && JSValueIsInstanceOfConstructor_fn && JSValueIsInstanceOfConstructor_fn(c0, v, ctor, &exc);
            putExc(exc_at, exc);
            return retBool(b);
        }
        if (sym == "_JSValueMakeBoolean" || sym == "_JSValueMakeNull" || sym == "_JSValueMakeNumber" ||
            sym == "_JSValueMakeString" || sym == "_JSValueMakeUndefined") {
            IOS32_JS(JSValueMakeBoolean);
            IOS32_JS(JSValueMakeNull);
            IOS32_JS(JSValueMakeNumber);
            IOS32_JS(JSValueMakeString);
            IOS32_JS(JSValueMakeUndefined);
            JSContextRef c0 = ctx(a.next());
            if (!c0) { ret32(cpu, 0); return true; }
            if (sym == "_JSValueMakeBoolean") return retTok(JSValueMakeBoolean_fn ? JSValueMakeBoolean_fn(c0, (a.next() & 0xFF) != 0) : nullptr);
            if (sym == "_JSValueMakeNull") return retTok(JSValueMakeNull_fn ? JSValueMakeNull_fn(c0) : nullptr);
            if (sym == "_JSValueMakeUndefined") return retTok(JSValueMakeUndefined_fn ? JSValueMakeUndefined_fn(c0) : nullptr);
            if (sym == "_JSValueMakeString") {
                JSStringRef s0 = jstr(a.next());
                return retTok(s0 && JSValueMakeString_fn ? JSValueMakeString_fn(c0, s0) : nullptr);
            }
            const double d = a.nextd();
            return retTok(JSValueMakeNumber_fn ? JSValueMakeNumber_fn(c0, d) : nullptr);
        }
        if (sym == "_JSValueToNumber" || sym == "_JSValueToObject") {
            IOS32_JS(JSValueToNumber);
            IOS32_JS(JSValueToObject);
            JSContextRef c0 = ctx(a.next());
            JSValueRef v = val(a.next());
            const uint32_t exc_at = a.next();
            JSValueRef exc = nullptr;
            if (sym == "_JSValueToNumber") {
                const double d = c0 && v && JSValueToNumber_fn ? JSValueToNumber_fn(c0, v, &exc) : NAN;
                putExc(exc_at, exc);
                retd(cpu, d);
                return true;
            }
            JSObjectRef o = c0 && v && JSValueToObject_fn ? JSValueToObject_fn(c0, v, &exc) : nullptr;
            putExc(exc_at, exc);
            return retTok(o);
        }
        if (sym == "_JSValueToStringCopy") {
            IOS32_JS(JSValueToStringCopy);
            JSContextRef c0 = ctx(a.next());
            JSValueRef v = val(a.next());
            const uint32_t exc_at = a.next();
            JSValueRef exc = nullptr;
            JSStringRef made = c0 && v && JSValueToStringCopy_fn ? JSValueToStringCopy_fn(c0, v, &exc) : nullptr;
            putExc(exc_at, exc);
            return retTok(made);
        }
        if (sym == "_JSValueProtect" || sym == "_JSValueUnprotect") {
            IOS32_JS(JSValueProtect);
            IOS32_JS(JSValueUnprotect);
            JSContextRef c0 = ctx(a.next());
            JSValueRef v = val(a.next());
            if (c0 && v) {
                if (sym == "_JSValueProtect" && JSValueProtect_fn) JSValueProtect_fn(c0, v);
                if (sym == "_JSValueUnprotect" && JSValueUnprotect_fn) JSValueUnprotect_fn(c0, v);
            }
            return true;
        }
        // Classes
        if (sym == "_JSClassCreate") {
            // The guest's JSClassDefinition: version, attributes, the name,
            // the parent, the static values (name, getter, setter,
            // attributes: sixteen bytes) and functions (name, function,
            // attributes: twelve), then eleven callbacks.
            IOS32_JS(JSClassCreate);
            const uint32_t at = a.next();
            if (!range(at, 68) || !JSClassCreate_fn) { ret32(cpu, 0); return true; }
            js_classes_.emplace_back();
            JsGuestClass* c = &js_classes_.back();
            c->self = this;
            c->objc = &objc;
            for (int k = 0; k < 11; ++k) c->cb[k] = memory.read<uint32_t>(at + 24 + 4 * k);
            if (const uint32_t n = memory.read<uint32_t>(at + 8)) c->name = gstr(n);
            for (uint32_t v = memory.read<uint32_t>(at + 16); v && range(v, 16) && memory.read<uint32_t>(v); v += 16)
                c->values.push_back({gstr(memory.read<uint32_t>(v)), memory.read<uint32_t>(v + 4), memory.read<uint32_t>(v + 8)});
            for (uint32_t f = memory.read<uint32_t>(at + 20); f && range(f, 12) && memory.read<uint32_t>(f); f += 12)
                c->functions.push_back({gstr(memory.read<uint32_t>(f)), memory.read<uint32_t>(f + 4)});
            JSClassDefinition d{};  // kJSClassDefinitionEmpty, which is all zeroes
            d.attributes = memory.read<uint32_t>(at + 4);
            d.className = c->name.empty() ? nullptr : c->name.c_str();
            d.parentClass = static_cast<JSClassRef>(ref(memory.read<uint32_t>(at + 12)));
            jsKeepAlive(c, true);
            d.initialize = [](JSContextRef c0, JSObjectRef o) {
                if (JsPrivate* p = jsPrivateOf(o); p && p->cls->cb[0])
                    jsEnter(p->cls, p->cls->cb[0], {jsToken(p->cls, c0), jsToken(p->cls, o)}, nullptr, false);
            };
            d.finalize = [](JSObjectRef o) {
                // The record goes whether or not its session is still here.
                void* raw = jsRawPrivate(o);
                if (JsPrivate* p = jsPrivateOf(o); p && p->cls->cb[1])
                    jsEnter(p->cls, p->cls->cb[1], {jsToken(p->cls, o)}, nullptr, false);
                delete static_cast<JsPrivate*>(raw);
            };
            d.hasProperty = [](JSContextRef c0, JSObjectRef o, JSStringRef name) -> bool {
                JsPrivate* p = jsPrivateOf(o);
                if (!p) return false;
                if (jsStaticValue(p->cls, name) || jsStaticFunction(p->cls, name)) return true;
                if (!p->cls->cb[2]) return false;
                return jsEnter(p->cls, p->cls->cb[2], {jsToken(p->cls, c0), jsToken(p->cls, o), jsToken(p->cls, name)},
                               nullptr, false) & 0xFF;
            };
            d.getProperty = [](JSContextRef c0, JSObjectRef o, JSStringRef name, JSValueRef* exc) -> JSValueRef {
                JsPrivate* p = jsPrivateOf(o);
                if (!p) return nullptr;
                const std::vector<uint32_t> args = {jsToken(p->cls, c0), jsToken(p->cls, o), jsToken(p->cls, name)};
                if (const JsGuestClass::Value* v = jsStaticValue(p->cls, name))
                    return v->get ? (JSValueRef)jsValue(p->cls, jsEnter(p->cls, v->get, args, (void**)exc, true)) : nullptr;
                if (const JsGuestClass::Function* f = jsStaticFunction(p->cls, name)) return (JSValueRef)jsFunctionObject(p->cls, c0, name, f->call);
                return p->cls->cb[3] ? (JSValueRef)jsValue(p->cls, jsEnter(p->cls, p->cls->cb[3], args, (void**)exc, true)) : nullptr;
            };
            d.setProperty = [](JSContextRef c0, JSObjectRef o, JSStringRef name, JSValueRef value, JSValueRef* exc) -> bool {
                JsPrivate* p = jsPrivateOf(o);
                if (!p) return false;
                const std::vector<uint32_t> args = {jsToken(p->cls, c0), jsToken(p->cls, o), jsToken(p->cls, name),
                                                    jsToken(p->cls, value)};
                if (const JsGuestClass::Value* v = jsStaticValue(p->cls, name))
                    return v->set ? (jsEnter(p->cls, v->set, args, (void**)exc, true) & 0xFF) : false;
                return p->cls->cb[4] ? (jsEnter(p->cls, p->cls->cb[4], args, (void**)exc, true) & 0xFF) : false;
            };
            d.deleteProperty = [](JSContextRef c0, JSObjectRef o, JSStringRef name, JSValueRef* exc) -> bool {
                JsPrivate* p = jsPrivateOf(o);
                if (!p || !p->cls->cb[5]) return false;
                return jsEnter(p->cls, p->cls->cb[5], {jsToken(p->cls, c0), jsToken(p->cls, o), jsToken(p->cls, name)},
                               (void**)exc, true) & 0xFF;
            };
            d.getPropertyNames = [](JSContextRef c0, JSObjectRef o, JSPropertyNameAccumulatorRef acc) {
                JsPrivate* p = jsPrivateOf(o);
                if (!p) return;
                jsAddStaticNames(p->cls, acc);
                if (p->cls->cb[6])
                    jsEnter(p->cls, p->cls->cb[6], {jsToken(p->cls, c0), jsToken(p->cls, o), jsToken(p->cls, acc)}, nullptr, false);
            };
            if (c->cb[7])
                d.callAsFunction = [](JSContextRef c0, JSObjectRef fn, JSObjectRef self_obj, size_t argc, const JSValueRef argv[],
                                      JSValueRef* exc) -> JSValueRef {
                    JsPrivate* p = jsPrivateOf(fn);
                    return p ? (JSValueRef)jsCallWithArgs(p->cls, p->cls->cb[7], c0, fn, self_obj, false, argc, (const void* const*)argv, exc) : nullptr;
                };
            if (c->cb[8])
                d.callAsConstructor = [](JSContextRef c0, JSObjectRef ctor, size_t argc, const JSValueRef argv[],
                                         JSValueRef* exc) -> JSObjectRef {
                    JsPrivate* p = jsPrivateOf(ctor);
                    return p ? (JSObjectRef)jsCallWithArgs(p->cls, p->cls->cb[8], c0, ctor, nullptr, true, argc, (const void* const*)argv, exc) : nullptr;
                };
            if (c->cb[9])
                d.hasInstance = [](JSContextRef c0, JSObjectRef ctor, JSValueRef inst, JSValueRef* exc) -> bool {
                    JsPrivate* p = jsPrivateOf(ctor);
                    if (!p) return false;
                    return jsEnter(p->cls, p->cls->cb[9], {jsToken(p->cls, c0), jsToken(p->cls, ctor), jsToken(p->cls, inst)},
                                   (void**)exc, true) & 0xFF;
                };
            if (c->cb[10])
                d.convertToType = [](JSContextRef c0, JSObjectRef o, JSType type, JSValueRef* exc) -> JSValueRef {
                    JsPrivate* p = jsPrivateOf(o);
                    if (!p) return nullptr;
                    return (JSValueRef)jsValue(p->cls, jsEnter(p->cls, p->cls->cb[10],
                                                   {jsToken(p->cls, c0), jsToken(p->cls, o), static_cast<uint32_t>(type)},
                                                   (void**)exc, true));
                };
            c->host = JSClassCreate_fn(&d);
            return retTok(c->host);
        }
        if (sym == "_JSClassRelease") {
            IOS32_JS(JSClassRelease);
            if (auto cls = static_cast<JSClassRef>(ref(a.next()))) if (JSClassRelease_fn) JSClassRelease_fn(cls);
            return true;
        }
        // Objects
        if (sym == "_JSObjectMake") {
            // An object of a guest class carries a JsPrivate, which is how its
            // callbacks find the class; JSObjectGetPrivate answers the data.
            IOS32_JS(JSObjectMake);
            JSContextRef c0 = ctx(a.next());
            auto cls = static_cast<JSClassRef>(ref(a.next()));
            const uint32_t data = a.next();
            JsGuestClass* guest = nullptr;
            for (auto& gc : js_classes_)
                if (gc.host == cls) guest = &gc;
            void* priv = cls && guest ? new JsPrivate{guest, data} : nullptr;
            return retTok(c0 && JSObjectMake_fn ? JSObjectMake_fn(c0, cls, priv) : nullptr);
        }
        if (sym == "_JSObjectGetPrivate" || sym == "_JSObjectSetPrivate") {
            IOS32_JS(JSObjectGetPrivate);
            JSObjectRef o = obj(a.next());
            auto* p = o && JSObjectGetPrivate_fn ? static_cast<JsPrivate*>(JSObjectGetPrivate_fn(o)) : nullptr;
            bool ours = false;
            for (auto& gc : js_classes_) ours = ours || (p && p->cls == &gc);
            if (sym == "_JSObjectGetPrivate") { ret32(cpu, ours ? p->data : 0); return true; }
            const uint32_t data = a.next();
            if (ours) p->data = data;
            return retBool(ours);
        }
        if (sym == "_JSObjectMakeArray" || sym == "_JSObjectMakeDate" || sym == "_JSObjectMakeError") {
            IOS32_JS(JSObjectMakeArray);
            IOS32_JS(JSObjectMakeDate);
            IOS32_JS(JSObjectMakeError);
            JSContextRef c0 = ctx(a.next());
            const uint32_t argc = a.next(), argv_at = a.next(), exc_at = a.next();
            const std::vector<JSValueRef> argv = values(argv_at, argc);
            JSValueRef exc = nullptr;
            JSObjectRef o = nullptr;
            if (c0) {
                if (sym == "_JSObjectMakeArray" && JSObjectMakeArray_fn) o = JSObjectMakeArray_fn(c0, argv.size(), argv.data(), &exc);
                else if (sym == "_JSObjectMakeDate" && JSObjectMakeDate_fn) o = JSObjectMakeDate_fn(c0, argv.size(), argv.data(), &exc);
                else if (JSObjectMakeError_fn) o = JSObjectMakeError_fn(c0, argv.size(), argv.data(), &exc);
            }
            putExc(exc_at, exc);
            return retTok(o);
        }
        if (sym == "_JSObjectMakeFunction") {
            // (context, name, parameter count, parameter names, body, source
            // URL, starting line, &exception): a function written in script.
            IOS32_JS(JSObjectMakeFunction);
            JSContextRef c0 = ctx(a.next());
            JSStringRef name = jstr(a.next());
            const uint32_t n = a.next(), names_at = a.next();
            JSStringRef body = jstr(a.next());
            JSStringRef url = jstr(a.next());
            const int line = static_cast<int32_t>(a.next());
            const uint32_t exc_at = a.next();
            std::vector<JSStringRef> names;
            for (uint32_t i = 0; i < n && n < 256 && range(names_at + 4 * i, 4); ++i) names.push_back(jstr(memory.read<uint32_t>(names_at + 4 * i)));
            JSValueRef exc = nullptr;
            JSObjectRef f = c0 && body && JSObjectMakeFunction_fn
                                ? JSObjectMakeFunction_fn(c0, name, static_cast<unsigned>(names.size()), names.data(), body, url, line, &exc)
                                : nullptr;
            putExc(exc_at, exc);
            return retTok(f);
        }
        if (sym == "_JSObjectCallAsFunction" || sym == "_JSObjectCallAsConstructor") {
            IOS32_JS(JSObjectCallAsFunction);
            IOS32_JS(JSObjectCallAsConstructor);
            const bool as_fn = sym == "_JSObjectCallAsFunction";
            JSContextRef c0 = ctx(a.next());
            JSObjectRef o = obj(a.next());
            JSObjectRef self_obj = as_fn ? obj(a.next()) : nullptr;
            const uint32_t argc = a.next(), argv_at = a.next(), exc_at = a.next();
            const std::vector<JSValueRef> argv = values(argv_at, argc);
            JSValueRef exc = nullptr;
            const void* v = nullptr;
            if (c0 && o && as_fn && JSObjectCallAsFunction_fn) v = JSObjectCallAsFunction_fn(c0, o, self_obj, argv.size(), argv.data(), &exc);
            else if (c0 && o && JSObjectCallAsConstructor_fn) v = JSObjectCallAsConstructor_fn(c0, o, argv.size(), argv.data(), &exc);
            putExc(exc_at, exc);
            return retTok(v);
        }
        if (sym == "_JSObjectGetProperty" || sym == "_JSObjectHasProperty" || sym == "_JSObjectDeleteProperty" ||
            sym == "_JSObjectSetProperty") {
            IOS32_JS(JSObjectGetProperty);
            IOS32_JS(JSObjectHasProperty);
            IOS32_JS(JSObjectDeleteProperty);
            IOS32_JS(JSObjectSetProperty);
            JSContextRef c0 = ctx(a.next());
            JSObjectRef o = obj(a.next());
            JSStringRef name = jstr(a.next());
            if (!c0 || !o || !name) { ret32(cpu, 0); return true; }
            if (sym == "_JSObjectHasProperty") return retBool(JSObjectHasProperty_fn && JSObjectHasProperty_fn(c0, o, name));
            if (sym == "_JSObjectSetProperty") {
                JSValueRef v = val(a.next());
                const uint32_t attrs = a.next(), exc_at = a.next();
                JSValueRef exc = nullptr;
                if (JSObjectSetProperty_fn) JSObjectSetProperty_fn(c0, o, name, v, attrs, &exc);
                putExc(exc_at, exc);
                return true;
            }
            const uint32_t exc_at = a.next();
            JSValueRef exc = nullptr;
            if (sym == "_JSObjectDeleteProperty") {
                const bool b = JSObjectDeleteProperty_fn && JSObjectDeleteProperty_fn(c0, o, name, &exc);
                putExc(exc_at, exc);
                return retBool(b);
            }
            JSValueRef v = JSObjectGetProperty_fn ? JSObjectGetProperty_fn(c0, o, name, &exc) : nullptr;
            putExc(exc_at, exc);
            return retTok(v);
        }
        if (sym == "_JSObjectGetPropertyAtIndex") {
            IOS32_JS(JSObjectGetPropertyAtIndex);
            JSContextRef c0 = ctx(a.next());
            JSObjectRef o = obj(a.next());
            const uint32_t index = a.next(), exc_at = a.next();
            JSValueRef exc = nullptr;
            JSValueRef v = c0 && o && JSObjectGetPropertyAtIndex_fn ? JSObjectGetPropertyAtIndex_fn(c0, o, index, &exc) : nullptr;
            putExc(exc_at, exc);
            return retTok(v);
        }
        if (sym == "_JSObjectGetPrototype" || sym == "_JSObjectSetPrototype" || sym == "_JSObjectIsConstructor" ||
            sym == "_JSObjectIsFunction") {
            IOS32_JS(JSObjectGetPrototype);
            IOS32_JS(JSObjectSetPrototype);
            IOS32_JS(JSObjectIsConstructor);
            IOS32_JS(JSObjectIsFunction);
            JSContextRef c0 = ctx(a.next());
            JSObjectRef o = obj(a.next());
            if (!c0 || !o) { ret32(cpu, 0); return true; }
            if (sym == "_JSObjectGetPrototype") return retTok(JSObjectGetPrototype_fn ? JSObjectGetPrototype_fn(c0, o) : nullptr);
            if (sym == "_JSObjectSetPrototype") {
                JSValueRef v = val(a.next());
                if (JSObjectSetPrototype_fn) JSObjectSetPrototype_fn(c0, o, v);
                return true;
            }
            if (sym == "_JSObjectIsConstructor") return retBool(JSObjectIsConstructor_fn && JSObjectIsConstructor_fn(c0, o));
            return retBool(JSObjectIsFunction_fn && JSObjectIsFunction_fn(c0, o));
        }
        if (sym == "_JSObjectCopyPropertyNames") {
            IOS32_JS(JSObjectCopyPropertyNames);
            JSContextRef c0 = ctx(a.next());
            JSObjectRef o = obj(a.next());
            return retTok(c0 && o && JSObjectCopyPropertyNames_fn ? JSObjectCopyPropertyNames_fn(c0, o) : nullptr);
        }
        if (sym == "_JSPropertyNameArrayGetCount" || sym == "_JSPropertyNameArrayGetNameAtIndex" ||
            sym == "_JSPropertyNameArrayRelease") {
            IOS32_JS(JSPropertyNameArrayGetCount);
            IOS32_JS(JSPropertyNameArrayGetNameAtIndex);
            IOS32_JS(JSPropertyNameArrayRelease);
            auto arr = static_cast<JSPropertyNameArrayRef>(ref(a.next()));
            if (!arr) { ret32(cpu, 0); return true; }
            if (sym == "_JSPropertyNameArrayGetCount") {
                ret32(cpu, JSPropertyNameArrayGetCount_fn ? static_cast<uint32_t>(JSPropertyNameArrayGetCount_fn(arr)) : 0);
                return true;
            }
            if (sym == "_JSPropertyNameArrayGetNameAtIndex") {
                const uint32_t i = a.next();
                return retTok(JSPropertyNameArrayGetNameAtIndex_fn ? JSPropertyNameArrayGetNameAtIndex_fn(arr, i) : nullptr);
            }
            if (JSPropertyNameArrayRelease_fn) JSPropertyNameArrayRelease_fn(arr);
            return true;
        }
        if (sym == "_JSPropertyNameAccumulatorAddName") {
            IOS32_JS(JSPropertyNameAccumulatorAddName);
            auto acc = static_cast<JSPropertyNameAccumulatorRef>(ref(a.next()));
            JSStringRef name = jstr(a.next());
            if (acc && name && JSPropertyNameAccumulatorAddName_fn) JSPropertyNameAccumulatorAddName_fn(acc, name);
            return true;
        }
#undef IOS32_JS
    }
    // ---- CommonCrypto's Diffie-Hellman, answered here. Its header is not a
    // public one, and CommonCrypto keeps of it only the four functions:
    // today's exports no kCCDHRFC3526Group5 and no other group, and its
    // CCDHCreate takes the number 1 for the one group it has. The group the guest
    // finds in kCCDHRFC3526Group5 is a token of this side's (dhGroupToken),
    // a key is a DhKey, and the arithmetic, in RFC 3526's 1536-bit group, is
    // the Rust core's (rust/crates/ios32-dh). What each function returns and
    // writes is CommonCrypto's as m32run --dh measures it beside the real
    // one: kCCParamError for a null argument; a public key the prime's 192
    // bytes, big-endian, made again by every CCDHGenerateKey even where the
    // buffer is too small for it; a secret big-endian without its leading
    // zeros, after a buffer under 192 bytes (-1), a peer's key that is no
    // number of the field (-2) and one that is 0, 1 or p - 1, or a private
    // key of nought (-3) have been refused. The keys' bytes are the guest's,
    // measured, and the lengths size_t words. A buffer that is not the
    // guest's memory is -1, as it was before.
    if (sym == "_CCDHCreate" || sym == "_CCDHRelease" || sym == "_CCDHGenerateKey" || sym == "_CCDHComputeKey") {
        static_assert(IOS32_DH_AGREED == 0 && IOS32_DH_PEER_TOO_LARGE == 1 && IOS32_DH_PEER_REFUSED == 2 &&
                          IOS32_DH_NO_SECRET == 3,
                      "Ios32DhShared has these numbers");
        constexpr uint32_t kBytes = IOS32_DH_BYTES;
        constexpr int32_t kParamError = kCCParamError;
        auto keyFor = [&](uint32_t token) -> DhKey* {
            auto* key = static_cast<DhKey*>(const_cast<void*>(objc.opaqueFor(token)));
            return key && dh_keys_.count(key) ? key : nullptr;
        };
        auto answer = [&](int32_t rc) {
            ret32(cpu, static_cast<uint32_t>(rc));
            return true;
        };
        if (sym == "_CCDHCreate") {
            if (objc.opaqueFor(a.next()) != dhGroupToken()) {
                ret32(cpu, 0);
                return true;
            }
            auto* key = new DhKey;
            dh_keys_.insert(key);
            ret32(cpu, objc.opaqueHandle(key));
            return true;
        }
        if (sym == "_CCDHRelease") {
            if (DhKey* key = keyFor(a.next())) {
                dh_keys_.erase(key);
                wipeSecret(key->private_key.data(), kBytes);
                delete key;
            }
            return true;
        }
        if (sym == "_CCDHGenerateKey") {
            DhKey* key = keyFor(a.next());
            const uint32_t out = a.next(), len_at = a.next();
            if (!key || !out || !len_at) return answer(kParamError);
            const uint32_t n = range(len_at, 4) ? memory.read<uint32_t>(len_at) : 0;
            if (n && !range(out, n)) return answer(-1);
            // A number from 2 to p - 2, drawn until one is: one draw in some
            // 2^64 is not.
            std::array<uint8_t, kBytes> drawn{};
            do {
                if (SecRandomCopyBytes(kSecRandomDefault, kBytes, drawn.data()) != errSecSuccess)
                    return answer(-1);
            } while (!ios32_dh_private_key_fits(drawn.data()));
            key->private_key = drawn;
            wipeSecret(drawn.data(), kBytes);
            if (range(len_at, 4)) memory.write<uint32_t>(len_at, kBytes);
            if (n < kBytes) return answer(-1);
            ios32_dh_public_key(key->private_key.data(), static_cast<uint8_t*>(memory.host(out)));
            return answer(0);
        }
        // (shared, &sharedLen, peer, peerLen, ref)
        const uint32_t shared = a.next(), len_at = a.next(), peer = a.next(), peer_n = a.next();
        DhKey* key = keyFor(a.next());
        if (!shared || !len_at || !peer || !key) return answer(kParamError);
        const uint32_t n = range(len_at, 4) ? memory.read<uint32_t>(len_at) : 0;
        if ((n && !range(shared, n)) || (peer_n && !range(peer, peer_n))) return answer(-1);
        auto tell = [&](uint32_t len) {
            if (range(len_at, 4)) memory.write<uint32_t>(len_at, len);
        };
        if (n < kBytes) {
            tell(kBytes);
            return answer(-1);
        }
        size_t made = 0;
        const uint32_t said = ios32_dh_shared_secret(key->private_key.data(),
                                                    static_cast<const uint8_t*>(memory.host(peer)), peer_n,
                                                    static_cast<uint8_t*>(memory.host(shared)), &made);
        switch (said) {
            case IOS32_DH_AGREED:
                tell(static_cast<uint32_t>(made));
                return answer(0);
            case IOS32_DH_PEER_TOO_LARGE:
                tell(kBytes);
                return answer(-2);
            case IOS32_DH_NO_SECRET:
                tell(0);
                return answer(-3);
            default:
                return answer(-3);
        }
    }
    // ---- the one-app stretch of libc
    if (sym == "___ashrdi3") {
        const int64_t v = static_cast<int64_t>(a.next64());
        const uint32_t by = a.next() & 63;
        ret64(cpu, static_cast<uint64_t>(v >> by));
        return true;
    }
    // The other way, which armv6 code calls for where the count is not a
    // constant. libgcc's own takes the count as an int and answers for 0 to
    // 63; a count past that is undefined there and is masked here, as it is
    // above, so that the host's shift is never the undefined one.
    if (sym == "___ashldi3") {
        const uint64_t v = a.next64();
        ret64(cpu, v << (a.next() & 63));
        return true;
    }
    // Leading zeros of a word, for a function built for a target without the
    // clz instruction -- thumb-1, which is what a thumb function of an armv6
    // app is. Zero has thirty-two, which is what libgcc's own walk answers
    // and what the host's builtin leaves undefined.
    if (sym == "___clzsi2") {
        const uint32_t v = a.next();
        ret32(cpu, v ? static_cast<uint32_t>(__builtin_clz(v)) : 32u);
        return true;
    }
    if (sym == "___floatunsidf" || sym == "___floatunsisf") {
        const uint32_t v = a.next();
        if (sym == "___floatunsidf") {
            retd(cpu, static_cast<double>(v));
        } else {
            const float f = static_cast<float>(v);
            uint32_t bits;
            memcpy(&bits, &f, 4);
            ret32(cpu, bits);
        }
        return true;
    }
    if (sym == "_csqrtf") {
        const float re = a.nextf(), im = a.nextf();
        const std::complex<float> root = std::sqrt(std::complex<float>(re, im));
        const float parts[2] = {root.real(), root.imag()};
        uint32_t bits[2];
        memcpy(bits, parts, 8);
        cpu.r[0] = bits[0];
        cpu.r[1] = bits[1];
        return true;
    }
    if (sym == "_daemon" || sym == "_execvP" || sym == "_task_for_pid" || sym == "_mach_msg_server") {
        // A new process, another program, another task's port, a server
        // loop: none of it is an app's to have.
        if (sym == "_task_for_pid") { ret32(cpu, 5); return true; }  // KERN_FAILURE
        if (sym == "_mach_msg_server") { ret32(cpu, 0x10000003u); return true; }  // MACH_SEND_INVALID_DEST
        return failWith(EPERM, UINT32_MAX);
    }
    if (sym == "_fchmodat") {
        const int32_t dirfd = static_cast<int32_t>(a.next());
        std::string path = gstr(a.next());
        const uint32_t mode = a.next(), flags = a.next();
        if (dirfd != -2 /* AT_FDCWD */ && !ownFd(static_cast<uint32_t>(dirfd))) return failWith(EBADF, UINT32_MAX);
        if (std::string sys; guestSystemPath(path, &sys)) path = sys;
        if (::fchmodat(dirfd, path.c_str(), static_cast<mode_t>(mode), static_cast<int>(flags)) != 0)
            return failWith(errno, UINT32_MAX);
        ret32(cpu, 0);
        return true;
    }
    if (sym == "_fls" || sym == "_flsl") {
        const uint32_t v = a.next();
        ret32(cpu, v ? 32u - static_cast<uint32_t>(__builtin_clz(v)) : 0u);
        return true;
    }
    if (sym == "_fpathconf") {
        const uint32_t fd = a.next();
        const int name = static_cast<int32_t>(a.next());
        if (!ownFd(fd)) return failWith(EBADF, UINT32_MAX);
        const long v = hfsPathconf(name, ::fpathconf(static_cast<int>(fd), name));
        if (v < 0) return failWith(errno, UINT32_MAX);
        ret32(cpu, static_cast<uint32_t>(v));
        return true;
    }
    if (sym == "_ftok") {
        std::string path = gstr(a.next());
        const int id = static_cast<int32_t>(a.next());
        if (std::string sys; guestSystemPath(path, &sys)) path = sys;
        const key_t k = ::ftok(path.c_str(), id);
        if (k == -1) return failWith(errno, UINT32_MAX);
        ret32(cpu, static_cast<uint32_t>(k));
        return true;
    }
    if (sym == "_gcvt") {
        // (value, digits, buffer): %g at that many significant digits.
        const double v = a.nextd();
        const int32_t digits = static_cast<int32_t>(a.next());
        const uint32_t out = a.next();
        char text[64];
        snprintf(text, sizeof text, "%.*g", std::clamp(digits, 1, 40), v);
        if (!range(out, strlen(text) + 1)) return bail("gcvt");
        memory.writeBytes(out, text, strlen(text) + 1);
        ret32(cpu, out);
        return true;
    }
    if (sym == "_getbsize") {
        // (&headerlen, &blocksize): BLOCKSIZE is not set, so 512-blocks.
        const uint32_t hl = a.next(), bs = a.next();
        if (range(hl, 4)) memory.write<uint32_t>(hl, 9);
        if (range(bs, 4)) memory.write<uint32_t>(bs, 512);
        uint32_t& cellv = libc_text_cells_["\1getbsize"];
        if (!cellv && (cellv = heap_.alloc(16))) memcpy(memory.host(cellv), "512-blocks", 11);
        ret32(cpu, cellv);
        return true;
    }
    // The mounted file systems, which a sandboxed app on a phone is shown like
    // any other process: the phone's three (see kDeviceMounts). It used to
    // answer none, and Office's Win32 layer finds a path's root by matching it
    // against these mount points -- PathStripToRootW -- so with none every
    // path is "not fully qualified": a file cache is an invalid location, and a
    // runtime cache ends the launch in an error dialog and exit(0).
    if (sym == "_getfsstat") {
        const uint32_t buf = a.next(), size = a.next();
        a.next();  // MNT_WAIT or MNT_NOWAIT: nothing here is ever stale
        constexpr uint32_t n = std::size(kDeviceMounts);
        if (!buf) {
            ret32(cpu, n);
            return true;
        }
        const uint32_t fits = std::min<uint32_t>(n, size / kGuestStatfsSize);
        if (fits && !range(buf, fits * kGuestStatfsSize)) return failWith(EFAULT, UINT32_MAX);
        struct ::statfs root {}, data {}, none {};
        ::statfs("/", &root);
        ::statfs(NSHomeDirectory().fileSystemRepresentation, &data);
        for (uint32_t i = 0; i < fits; ++i) {
            const struct ::statfs& numbers =
                i == kDeviceRootMount ? root : i == kDeviceDataMount ? data : none;
            writeDeviceStatfs(memory, buf + i * kGuestStatfsSize, kDeviceMounts[i], numbers);
        }
        ret32(cpu, fits);
        return true;
    }
    if (sym == "_gethostuuid") {
        // (uuid, timeout): the host's would identify the phone; a fixed one
        // per launcher install is what an app may be told.
        const uint32_t out = a.next();
        a.next();
        if (!range(out, 16)) return failWith(EFAULT, UINT32_MAX);
        NSString* key = @"ios32.hostuuid";
        NSString* text = [[NSUserDefaults standardUserDefaults] stringForKey:key];
        if (!text) {
            text = [[NSUUID UUID] UUIDString];
            [[NSUserDefaults standardUserDefaults] setObject:text forKey:key];
        }
        uuid_t u;
        [[[NSUUID alloc] initWithUUIDString:text] getUUIDBytes:u];
        memory.writeBytes(out, u, 16);
        ret32(cpu, 0);
        return true;
    }
    if (sym == "_herror") {
        const uint32_t prefix = a.next();
        const int32_t code = h_errno_cell_ ? memory.read<int32_t>(h_errno_cell_) : 0;
        NSLog(@"ios32: guest herror: %s%s%s", prefix ? gstr(prefix).c_str() : "", prefix ? ": " : "", hstrerror(code));
        return true;
    }
    if (sym == "_if_nameindex" || sym == "_if_freenameindex") {
        // An array of {index, name} pairs, eight bytes each here, ending in a
        // zero pair; the names in the same block, which is what lets the
        // free be one. The device's nine, in its order (ios32/guest_network.h),
        // and not the host's.
        if (sym == "_if_freenameindex") {
            if (const uint32_t p = a.next()) heap_.free(p);
            return true;
        }
        const uint32_t n = net::kInterfaceCount;
        uint32_t text = 0;
        for (const net::Interface& i : net::kInterfaces) text += static_cast<uint32_t>(strlen(i.name)) + 1;
        const uint32_t out = heap_.alloc(8 * (n + 1) + text);
        if (!out) return failWith(ENOMEM, 0);
        uint32_t at = out + 8 * (n + 1);
        for (uint32_t k = 0; k < n; ++k) {
            const net::Interface& i = net::kInterfaces[k];
            const size_t len = strlen(i.name) + 1;
            memory.write<uint32_t>(out + 8 * k, i.index);
            memory.write<uint32_t>(out + 8 * k + 4, at);
            memory.writeBytes(at, i.name, len);
            at += static_cast<uint32_t>(len);
        }
        memory.write<uint32_t>(out + 8 * n, 0);
        memory.write<uint32_t>(out + 8 * n + 4, 0);
        ret32(cpu, out);
        return true;
    }
    if (sym == "_erand48") {
        // The same generator over the caller's three shorts, as a double in
        // the core pair.
        const uint32_t xsubi = a.next();
        if (!range(xsubi, 6)) return bail(sym.c_str());
        unsigned short x[3];
        memcpy(x, memory.host(xsubi), 6);
        const double v = ::erand48(x);
        memcpy(memory.host(xsubi), x, 6);
        uint64_t bits;
        memcpy(&bits, &v, 8);
        ret64(cpu, bits);
        return true;
    }
    // The memory pressure a process is under, which a launcher's guest is
    // told is normal: the level that asks nothing of it.
    if (sym == "_OSMemoryNotificationCurrentLevel") {
        ret32(cpu, 0);
        return true;
    }
    // <complex.h>, double precision. A double complex travels as two doubles
    // in the core registers -- the real part in r0:r1, the imaginary in r2:r3
    // -- both ways, and cpow's second argument follows on the stack; that is
    // what clang emits for armv7 iOS, checked by compiling a call. free
    // GraCalc evaluates its complex expressions through these.
    {
        static const char* const kUnary[] = {"_cacos", "_casin", "_catan", "_ccos", "_ccosh",
                                             "_cexp", "_csin", "_csinh", "_csqrt", "_ctan",
                                             "_ctanh", "_clog", "_cacosh", "_casinh", "_catanh",
                                             "_conj", "_cproj"};
        const std::string& name = sym.str();
        const bool unary = std::find_if(std::begin(kUnary), std::end(kUnary),
                                        [&](const char* n) { return name == n; }) != std::end(kUnary);
        if (unary || sym == "_cabs" || sym == "_carg" || sym == "_cpow") {
            const double re = a.nextd(), im = a.nextd();
            const std::complex<double> z(re, im);
            auto give = [&](std::complex<double> w) {
                uint64_t lo, hi;
                const double r = w.real(), i = w.imag();
                memcpy(&lo, &r, 8);
                memcpy(&hi, &i, 8);
                cpu.r[0] = static_cast<uint32_t>(lo);
                cpu.r[1] = static_cast<uint32_t>(lo >> 32);
                cpu.r[2] = static_cast<uint32_t>(hi);
                cpu.r[3] = static_cast<uint32_t>(hi >> 32);
            };
            auto giveReal = [&](double v) {
                uint64_t bits;
                memcpy(&bits, &v, 8);
                ret64(cpu, bits);
            };
            if (sym == "_cabs") giveReal(std::abs(z));
            else if (sym == "_carg") giveReal(std::arg(z));
            else if (sym == "_cpow") {
                const double pre = a.nextd(), pim = a.nextd();
                give(std::pow(z, std::complex<double>(pre, pim)));
            } else if (name == "_cacos") give(std::acos(z));
            else if (name == "_casin") give(std::asin(z));
            else if (name == "_catan") give(std::atan(z));
            else if (name == "_ccos") give(std::cos(z));
            else if (name == "_ccosh") give(std::cosh(z));
            else if (name == "_cexp") give(std::exp(z));
            else if (name == "_csin") give(std::sin(z));
            else if (name == "_csinh") give(std::sinh(z));
            else if (name == "_csqrt") give(std::sqrt(z));
            else if (name == "_ctan") give(std::tan(z));
            else if (name == "_ctanh") give(std::tanh(z));
            else if (name == "_clog") give(std::log(z));
            else if (name == "_cacosh") give(std::acosh(z));
            else if (name == "_casinh") give(std::asinh(z));
            else if (name == "_catanh") give(std::atanh(z));
            else if (name == "_conj") give(std::conj(z));
            else give(std::proj(z));
            return true;
        }
    }
    // memccpy: up to n bytes, stopping after the first c, and where in the
    // destination the copy stopped -- or null when c never came.
    if (sym == "_memccpy") {
        const uint32_t dst = a.next(), src = a.next();
        const uint8_t c = static_cast<uint8_t>(a.next());
        const uint32_t n = a.next();
        if (n && (!range(dst, n) || !range(src, 1))) return bail("memccpy");
        for (uint32_t i = 0; i < n; ++i) {
            if (!range(src + i, 1)) return bail("memccpy");
            const uint8_t b = memory.read<uint8_t>(src + i);
            memory.write<uint8_t>(dst + i, b);
            if (b == c) {
                ret32(cpu, dst + i + 1);
                return true;
            }
        }
        ret32(cpu, 0);
        return true;
    }
    // A device node is not the guest's to make, and a shared memory segment
    // it never attached is not there to detach -- both as a phone says.
    if (sym == "_mknod") return failWith(EPERM, UINT32_MAX);
    if (sym == "_shmdt") return failWith(EINVAL, UINT32_MAX);
    // strmode: ls's eleven characters and a terminator for a mode.
    if (sym == "_strmode") {
        const uint32_t mode = a.next(), out = a.next();
        char buf[16] = {};
        ::strmode(static_cast<mode_t>(mode), buf);
        if (out && range(out, 12)) memory.writeBytes(out, buf, 12);
        return true;
    }
    // A reader-writer lock's attributes: there is nothing in one this side
    // reads, so a fresh one is zeroes and getting rid of it is nothing.
    if (sym == "_pthread_rwlockattr_init" || sym == "_pthread_rwlockattr_destroy") {
        const uint32_t attr = a.next();
        if (attr && range(attr, 16)) memset(memory.host(attr), 0, 16);
        ret32(cpu, 0);
        return true;
    }
    // random()'s state array, which the host's own generator stands in for:
    // initstate seeds it, and both answer the array that was in force before
    // -- the guest's own pointer, kept here, which is all a caller does with
    // it besides handing it back to setstate.
    if (sym == "_initstate" || sym == "_setstate") {
        const bool init = sym == "_initstate";
        const uint32_t seed = init ? a.next() : 0;
        const uint32_t state = a.next();
        uint32_t& current = libc_text_cells_["random state"];
        const uint32_t was = current;
        if (init) ::srandom(seed);
        current = state;
        ret32(cpu, was);
        return true;
    }
