// Part of core/host/m32run.cpp: `m32run IMAGE --privacy-standins`, a guest's
// sends to the stores the launcher carries no usage string for, made as the
// guest makes them, for tests/checks/privacy_standins.py to hold to what an
// iPhone 5 of iOS 9 whose owner said no answered (see
// core/src/bridge/objc_bridge/standins_privacy.mm).
//
// A line a question, `<question><TAB><its JSON>`:
//
//   class:<name>        what the guest is given for the class by
//                       _objc_getClass, _NSClassFromString and dlsym of its
//                       OBJC_CLASS_$_ (ObjCBridge::classSymbolWord): the
//                       name of the class each answer is, or null
//   <store>:<question>  a send through _objc_msgSend and what came of it: the
//                       answer, and for a completion the calls it had when the
//                       send returned, the calls in the end, its arguments --
//                       a number, or an object's class, or an error's domain
//                       and code -- and whether the guest was told it ran on
//                       the main thread (_pthread_main_np, asked from inside
//                       the block, as the guest's code would ask it)
//   decoys              classes of this probe's made under the frameworks'
//                       names where the process has none -- and where it has
//                       the framework's own, that class's own methods of the
//                       names sent here made to count instead -- and how many
//                       sends reached either: none should
//
// and the bridge's own lines on stderr. A block is a literal laid out as a
// 32-bit compiler lays one in a frame -- the stack block's class, a
// signature, a sixth word it captured -- and its invoke is guest code that
// writes down its arguments, asks _pthread_main_np, and counts the call. A
// literal in a frame is the guest's only while the send that hands it over is
// under way (ObjCBridge::scopedBlockFor): a stand-in that is to call it later
// has to copy it before it returns, as a framework does, or the call never
// reaches the guest. A completion that comes on the main queue comes while
// this probe runs the main run loop; one that comes on another queue comes
// when that queue's thread is given the guest's turn, which nothing here
// holds.
namespace privacystandins {

constexpr uint32_t kBase = 0xB3800000u, kSpan = 0x10000u;
constexpr uint32_t kCode = kBase;              // the invoke, and a stand-in for the trap
constexpr uint32_t kDescriptors = kBase + 0x200u;
constexpr uint32_t kBlocks = kBase + 0x1000u;  // 24 bytes a literal
constexpr uint32_t kRecords = kBase + 0x2000u;  // 32 bytes a record
constexpr uint32_t kOut = kBase + 0x3000u;      // NSError ** cells
constexpr uint32_t kText = kBase + 0x4000u;
constexpr uint32_t kStack = kBase + 0xF000u;

// The invoke: (block, a1, a2, a3) -> the record the literal's sixth word
// names gets a1-a3, what _pthread_main_np answered and one more call.
//     push {r4, lr}; ldr r4, [r0, #20]; str r1, [r4, #4]; str r2, [r4, #8]
//     str r3, [r4, #12]; ldr ip, [r4, #16]; blx ip; str r0, [r4, #20]
//     ldr r0, [r4]; add r0, r0, #1; str r0, [r4]; pop {r4, pc}
// and `mov r0, #7; bx lr`, which the record names for the one run before the
// trap is put there.
const uint32_t kInvoke[] = {
    0xe92d4010, 0xe5904014, 0xe5841004, 0xe5842008, 0xe584300c, 0xe594c010,
    0xe12fff3c, 0xe5840014, 0xe5940000, 0xe2800001, 0xe5840000, 0xe8bd8010,
};
const uint32_t kSeven[] = {0xe3a00007, 0xe12fff1e};
constexpr uint32_t kSevenAt = kCode + 0x100u;

enum : uint32_t { kCalls = 0, kA1 = 4, kA2 = 8, kA3 = 12, kTrap = 16, kMain = 20 };

inline std::string jstr(const std::string& s) {
    std::string out = "\"";
    for (unsigned char b : s) {
        char one[8];
        if (b == '"' || b == '\\') snprintf(one, sizeof one, "\\%c", b);
        else if (b >= 0x20 && b < 0x7F) snprintf(one, sizeof one, "%c", b);
        else snprintf(one, sizeof one, "\\u%04x", b);
        out += one;
    }
    return out + "\"";
}

inline std::string cfText(const void* s) {
    if (!s || CFGetTypeID((CFTypeRef)s) != CFStringGetTypeID()) return std::string();
    char buf[256] = {};
    CFStringGetCString((CFStringRef)s, buf, sizeof buf, kCFStringEncodingUTF8);
    return buf;
}

// Sends that reached a decoy, which is a class of this probe's under a
// framework's name: the stand-in is what the guest should have been given.
inline std::atomic<int>& decoyCalls() {
    static std::atomic<int> n{0};
    return n;
}
inline id decoyAnswer(id self, SEL) {
    decoyCalls().fetch_add(1);
    return nil;
}

inline int run(const Image& img, GuestMemory& memory, Loader& loader, ObjCBridge& bridge) {
    std::string err;
    if (!memory.mapRange(kBase, kSpan, kProtRead | kProtWrite, &err) || !memory.commit(&err)) {
        fprintf(stderr, "error: %s\n", err.c_str());
        return 1;
    }
    memset(memory.host(kBase), 0, kSpan);
    for (size_t i = 0; i < sizeof kInvoke / 4; ++i) memory.write<uint32_t>(kCode + uint32_t(i) * 4, kInvoke[i]);
    for (size_t i = 0; i < sizeof kSeven / 4; ++i) memory.write<uint32_t>(kSevenAt + uint32_t(i) * 4, kSeven[i]);
    noteCodeCopiedOutOfAnImage(kCode, 0x200u);

    auto say = [](const std::string& what, const std::string& v) { printf("  %s\t%s\n", what.c_str(), v.c_str()); };

    // The cell a stack block's isa is bound to, or where the app has none the
    // handle of the class: a literal in a frame is told by either.
    uint32_t block_isa = 0;
    for (const auto& imp : loader.imports()) {
        if (!block_isa && imp.symbol == "__NSConcreteStackBlock" && !imp.sites.empty())
            block_isa = memory.read<uint32_t>(imp.sites.front());
    }
    if (!block_isa) block_isa = bridge.handleFor((void*)objc_getClass("__NSStackBlock__"));
    const uint32_t main_np = loader.trapForSymbol("_pthread_main_np");
    const uint32_t send_at = loader.importIndexForTrap(loader.trapForSymbol("_objc_msgSend"));
    const uint32_t get_class_at = loader.importIndexForTrap(loader.trapForSymbol("_objc_getClass"));
    const uint32_t from_string_at = loader.importIndexForTrap(loader.trapForSymbol("_NSClassFromString"));
    if (!block_isa || !main_np || send_at == UINT32_MAX || get_class_at == UINT32_MAX ||
        from_string_at == UINT32_MAX) {
        say("setup", "{\"blocks\": false}");
        return 1;
    }

    // The invoke, run once from here so that it is lowered as ARM before a
    // trampoline enters it naming no instruction set.
    Interpreter probe(img, memory, loader);
    {
        const uint32_t dummy = kBlocks + 0xF00u, rec = kRecords + 0xF00u;
        memory.write<uint32_t>(dummy + 20, rec);
        memory.write<uint32_t>(rec + kTrap, kSevenAt);
        for (uint32_t& r : probe.cpu().r) r = 0;
        probe.cpu().sp() = kStack;
        if (probe.callPointer(kCode, {dummy, 1, 2, 3}, 1000) != StopReason::Returned ||
            memory.read<uint32_t>(rec + kMain) != 7 || memory.read<uint32_t>(rec + kCalls) != 1) {
            say("setup", "{\"invoke\": false}");
            return 1;
        }
    }

    // A call of a trap as the guest makes one: the first four words in
    // r0-r3, the rest on the stack.
    auto call = [&](uint32_t at, std::vector<uint32_t> args, bool* handled = nullptr) -> uint32_t {
        for (uint32_t& r : probe.cpu().r) r = 0xDEADBEEF;
        probe.cpu().sp() = kStack;
        for (size_t i = 0; i < args.size(); ++i) {
            if (i < 4) probe.cpu().r[i] = args[i];
            else memory.write<uint32_t>(kStack + 4 * static_cast<uint32_t>(i - 4), args[i]);
        }
        probe.cpu().lr() = 0;
        const bool ok = bridge.dispatch(probe, at).handled;
        if (handled) *handled = ok;
        return ok ? probe.cpu().r[0] : 0xDEADBEEFu;
    };
    auto send = [&](uint32_t receiver, const char* sel, std::vector<uint32_t> args) {
        args.insert(args.begin(), {receiver, bridge.guestSelector(sel)});
        return call(send_at, args);
    };
    uint32_t text_at = kText;
    auto text = [&](const std::string& s) {
        const uint32_t at = text_at;
        memcpy(memory.host(at), s.c_str(), s.size() + 1);
        text_at += (static_cast<uint32_t>(s.size()) + 4) & ~3u;
        return at;
    };
    std::vector<CFTypeRef> made;
    auto str = [&](const std::string& s) {
        CFStringRef cf = CFStringCreateWithCString(nullptr, s.c_str(), kCFStringEncodingUTF8);
        made.push_back(cf);
        return bridge.handleFor((void*)cf);
    };
    auto className = [&](uint32_t handle) -> std::string {
        if (!handle || handle == 0xDEADBEEFu) return "null";
        void* o = bridge.objectFor(handle);
        return o ? jstr(object_getClassName((id)o)) : std::string("null");
    };
    using SendL = long (*)(id, SEL);
    using SendO = id (*)(id, SEL);
    // An argument a completion was handed: null, a number, or what the
    // object is -- an error's domain and code, a collection's count.
    auto describe = [&](uint32_t word, bool object) -> std::string {
        if (!object) return std::to_string(static_cast<int32_t>(word));
        if (!word) return "null";
        id o = (id)bridge.objectFor(word);
        if (!o) return "\"not an object\"";
        if (object_getClass(o) && class_respondsToSelector(object_getClass(o), sel_registerName("domain")) &&
            class_respondsToSelector(object_getClass(o), sel_registerName("code"))) {
            id domain = reinterpret_cast<SendO>(objc_msgSend)(o, sel_registerName("domain"));
            const long code = reinterpret_cast<SendL>(objc_msgSend)(o, sel_registerName("code"));
            return "{\"domain\": " + jstr(cfText(domain)) + ", \"code\": " + std::to_string(code) + "}";
        }
        if (class_respondsToSelector(object_getClass(o), sel_registerName("count"))) {
            const long n = reinterpret_cast<SendL>(objc_msgSend)(o, sel_registerName("count"));
            return "{\"class\": " + jstr(object_getClassName(o)) + ", \"count\": " + std::to_string(n) + "}";
        }
        return "{\"class\": " + jstr(object_getClassName(o)) + "}";
    };

    // ---- decoys, before anything is asked for.
    static const char* const kNames[] = {
        "PHPhotoLibrary", "PHFetchResult", "PHAsset", "PHCollection", "PHAssetCollection",
        "PHCollectionList", "PHImageManager", "PHCachingImageManager", "CNContactStore", "EKEventStore",
        "CMMotionActivityManager", "CMStepCounter", "CMPedometer", "CMAltimeter", "SFSpeechRecognizer",
        "INPreferences", "SKCloudServiceController", "HMHomeManager",
    };
    static const char* const kSelectors[] = {
        "alloc", "init", "new", "sharedPhotoLibrary", "authorizationStatus", "requestAuthorization:",
        "performChanges:completionHandler:", "performChangesAndWait:error:",
        "fetchAssetsWithMediaType:options:", "fetchAssetCollectionsWithType:subtype:options:",
        "fetchCollectionListsWithType:subtype:options:", "fetchTopLevelUserCollectionsWithOptions:",
        "defaultManager", "requestImageForAsset:targetSize:contentMode:options:resultHandler:",
        "authorizationStatusForEntityType:", "requestAccessForEntityType:completionHandler:",
        "unifiedContactsMatchingPredicate:keysToFetch:error:", "enumerateContactsWithFetchRequest:error:usingBlock:",
        "executeSaveRequest:error:", "defaultContainerIdentifier", "requestAccessToEntityType:completion:",
        "calendarsForEntityType:", "predicateForEventsWithStartDate:endDate:calendars:", "eventsMatchingPredicate:",
        "defaultCalendarForNewEvents", "saveEvent:span:error:", "fetchRemindersMatchingPredicate:completion:",
        "isActivityAvailable", "queryActivityStartingFromDate:toDate:toQueue:withHandler:",
        "startActivityUpdatesToQueue:withHandler:", "isStepCountingAvailable", "isDistanceAvailable",
        "isFloorCountingAvailable", "isPaceAvailable", "isCadenceAvailable",
        "queryStepCountStartingFrom:to:toQueue:withHandler:", "queryPedometerDataFromDate:toDate:withHandler:",
        "isRelativeAltitudeAvailable", "isAvailable", "recognitionTaskWithRequest:resultHandler:",
        "siriAuthorizationStatus", "requestSiriAuthorization:", "requestCapabilitiesWithCompletionHandler:",
        "homes", "addHomeWithName:completionHandler:", "eventWithEventStore:",
    };
    int decoys = 0, hooked = 0;
    std::string present;
    for (const char* name : kNames) {
        if (Class real = objc_getClass(name)) {
            // The framework's own class, which the Mac's frameworks this
            // process links have loaded: what it defines itself under the
            // names sent here counts instead, and nothing it inherits is
            // touched.
            present += (present.empty() ? "" : ", ") + jstr(name);
            for (Class c : {real, object_getClass((id)real)}) {
                unsigned n = 0;
                Method* own = class_copyMethodList(c, &n);
                for (unsigned k = 0; k < n; ++k) {
                    const char* sel = sel_getName(method_getName(own[k]));
                    for (const char* sent : kSelectors) {
                        if (strcmp(sel, sent) == 0) {
                            method_setImplementation(own[k], (IMP)decoyAnswer);
                            ++hooked;
                            break;
                        }
                    }
                }
                free(own);
            }
            continue;
        }
        Class decoy = objc_allocateClassPair(objc_getClass("NSObject"), name, 0);
        if (!decoy) continue;
        for (const char* sel : kSelectors) {
            class_addMethod(decoy, sel_registerName(sel), (IMP)decoyAnswer, "@@:");
            class_addMethod(object_getClass((id)decoy), sel_registerName(sel), (IMP)decoyAnswer, "@@:");
        }
        objc_registerClassPair(decoy);
        ++decoys;
    }

    // ---- the class, three ways.
    std::map<std::string, uint32_t> classes;
    for (const char* name : kNames) {
        const uint32_t by_name = call(get_class_at, {text(name)});
        const uint32_t by_string = call(from_string_at, {str(name)});
        const uint32_t by_symbol = bridge.classSymbolWord(std::string("OBJC_CLASS_$_") + name);
        classes[name] = by_name == 0xDEADBEEFu ? 0 : by_name;
        say(std::string("class:") + name, "{\"objc_getClass\": " + className(by_name) +
                                              ", \"NSClassFromString\": " + className(by_string) +
                                              ", \"symbol\": " + className(by_symbol) + "}");
    }

    // ---- the blocks.
    uint32_t next_block = 0;
    auto block = [&](const char* signature) {
        const uint32_t at = kBlocks + next_block * 24, rec = kRecords + next_block * 32;
        const uint32_t desc = kDescriptors + next_block * 12;
        ++next_block;
        memory.write<uint32_t>(desc, 0);
        memory.write<uint32_t>(desc + 4, 24);
        memory.write<uint32_t>(desc + 8, text(signature));
        memory.write<uint32_t>(at, block_isa);
        memory.write<uint32_t>(at + 4, 0x40000000u);  // in a frame, with a signature
        memory.write<uint32_t>(at + 8, 0);
        memory.write<uint32_t>(at + 12, kCode);
        memory.write<uint32_t>(at + 16, desc);
        memory.write<uint32_t>(at + 20, rec);
        memory.write<uint32_t>(rec + kTrap, main_np);
        return at;
    };
    auto record = [&](uint32_t literal) { return memory.read<uint32_t>(literal + 20); };
    // The main run loop, turned until the block has been called or the time
    // is up -- which is also how long a completion that never comes is
    // waited for.
    auto settle = [&](uint32_t literal, double seconds) {
        const uint32_t rec = record(literal);
        const auto until = std::chrono::steady_clock::now() + std::chrono::duration<double>(seconds);
        while (memory.read<uint32_t>(rec + kCalls) == 0 && std::chrono::steady_clock::now() < until)
            CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.01, true);
        // And a little longer, for a second call that should not come.
        const auto after = std::chrono::steady_clock::now() + std::chrono::milliseconds(50);
        while (std::chrono::steady_clock::now() < after) CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.01, true);
    };
    // What a completion saw: `objects` says which of a1-a3 are objects.
    auto completion = [&](uint32_t literal, uint32_t calls_at_return, const char* objects) {
        const uint32_t rec = record(literal);
        const uint32_t calls = memory.read<uint32_t>(rec + kCalls);
        std::string s = "\"at_return\": " + std::to_string(calls_at_return) + ", \"calls\": " + std::to_string(calls);
        if (calls) {
            for (int i = 0; objects[i]; ++i)
                s += ", \"a" + std::to_string(i + 1) + "\": " +
                     describe(memory.read<uint32_t>(rec + kA1 + 4 * i), objects[i] == '@');
            s += std::string(", \"main\": ") + (memory.read<uint32_t>(rec + kMain) ? "true" : "false");
        }
        return s;
    };
    auto calls = [&](uint32_t literal) { return memory.read<uint32_t>(record(literal) + kCalls); };
    auto outError = [&](int k) {
        const uint32_t cell = kOut + 4u * static_cast<uint32_t>(k);
        memory.write<uint32_t>(cell, 0);
        return cell;
    };
    auto outSaid = [&](uint32_t cell) { return describe(memory.read<uint32_t>(cell), true); };
    auto num = [&](uint32_t v) { return v == 0xDEADBEEFu ? std::string("\"declined\"") : std::to_string(int32_t(v)); };
    auto make = [&](const char* name) { return send(send(classes[name], "alloc", {}), "init", {}); };
    const uint32_t main_queue = bridge.handleFor(
        (void*)reinterpret_cast<SendO>(objc_msgSend)((id)objc_getClass("NSOperationQueue"),
                                                    sel_registerName("mainQueue")));
    auto floatBits = [](float f) {
        uint32_t b;
        memcpy(&b, &f, 4);
        return b;
    };

    // ---- the photo library.
    {
        const uint32_t lib = classes["PHPhotoLibrary"];
        say("photos:authorizationStatus", num(send(lib, "authorizationStatus", {})));
        const uint32_t b = block("v8@?0i4");
        send(lib, "requestAuthorization:", {b});
        const uint32_t at_return = calls(b);
        settle(b, 5.0);
        say("photos:requestAuthorization", "{" + completion(b, at_return, "i") + "}");
        const uint32_t shared = send(lib, "sharedPhotoLibrary", {});
        const uint32_t change = block("v4@?0"), done = block("v12@?0c4@8");
        send(shared, "performChanges:completionHandler:", {change, done});
        const uint32_t done_at_return = calls(done);
        settle(done, 5.0);
        say("photos:performChanges", "{" + completion(done, done_at_return, "i@") +
                                         ", \"changes_run\": " + std::to_string(calls(change)) + "}");
        const uint32_t cell = outError(0);
        const uint32_t ok = send(shared, "performChangesAndWait:error:", {change, cell});
        say("photos:performChangesAndWait", "{\"answer\": " + num(ok) + ", \"error\": " + outSaid(cell) +
                                                ", \"changes_run\": " + std::to_string(calls(change)) + "}");
        const uint32_t assets = send(classes["PHAsset"], "fetchAssetsWithMediaType:options:", {1, 0});
        const uint32_t albums =
            send(classes["PHAssetCollection"], "fetchAssetCollectionsWithType:subtype:options:", {2, 0x7FFFFFFF, 0});
        const uint32_t lists =
            send(classes["PHCollectionList"], "fetchCollectionListsWithType:subtype:options:", {2, 0x7FFFFFFF, 0});
        const uint32_t top = send(classes["PHCollection"], "fetchTopLevelUserCollectionsWithOptions:", {0});
        say("photos:fetch", "{\"assets\": " + describe(assets, true) + ", \"collections\": " +
                                describe(albums, true) + ", \"lists\": " + describe(lists, true) +
                                ", \"top\": " + describe(top, true) + "}");
        const uint32_t image = block("v12@?0@4@8");
        const uint32_t manager = send(classes["PHImageManager"], "defaultManager", {});
        const uint32_t request = send(manager, "requestImageForAsset:targetSize:contentMode:options:resultHandler:",
                                      {0, floatBits(100.0f), floatBits(100.0f), 0, 0, image});
        settle(image, 0.3);
        say("photos:requestImage", "{\"manager\": " + className(manager) + ", \"answer\": " + num(request) +
                                       ", \"calls\": " + std::to_string(calls(image)) + "}");
    }

    // ---- the contacts.
    {
        const uint32_t cls = classes["CNContactStore"];
        say("contacts:authorizationStatus", num(send(cls, "authorizationStatusForEntityType:", {0})));
        const uint32_t store = make("CNContactStore");
        const uint32_t b = block("v12@?0c4@8");
        send(store, "requestAccessForEntityType:completionHandler:", {0, b});
        const uint32_t at_return = calls(b);
        settle(b, 5.0);
        say("contacts:requestAccess", "{" + completion(b, at_return, "i@") + "}");
        const uint32_t cell = outError(1);
        const uint32_t found = send(store, "unifiedContactsMatchingPredicate:keysToFetch:error:", {0, 0, cell});
        say("contacts:unifiedContacts", "{\"answer\": " + describe(found, true) + ", \"error\": " + outSaid(cell) + "}");
        const uint32_t each = block("v12@?0@4^c8");
        const uint32_t cell2 = outError(2);
        const uint32_t walked = send(store, "enumerateContactsWithFetchRequest:error:usingBlock:", {0, cell2, each});
        say("contacts:enumerateContacts", "{\"answer\": " + num(walked) + ", \"error\": " + outSaid(cell2) +
                                              ", \"calls\": " + std::to_string(calls(each)) + "}");
        const uint32_t cell3 = outError(3);
        const uint32_t saved = send(store, "executeSaveRequest:error:", {0, cell3});
        say("contacts:executeSaveRequest", "{\"answer\": " + num(saved) + ", \"error\": " + outSaid(cell3) + "}");
        say("contacts:defaultContainerIdentifier", describe(send(store, "defaultContainerIdentifier", {}), true));
    }

    // ---- the calendars and reminders.
    {
        const uint32_t cls = classes["EKEventStore"];
        say("calendars:authorizationStatus", "{\"events\": " + num(send(cls, "authorizationStatusForEntityType:", {0})) +
                                                 ", \"reminders\": " +
                                                 num(send(cls, "authorizationStatusForEntityType:", {1})) + "}");
        const uint32_t store = make("EKEventStore");
        const uint32_t b = block("v12@?0c4@8");
        send(store, "requestAccessToEntityType:completion:", {0, b});
        const uint32_t at_return = calls(b);
        settle(b, 5.0);
        say("calendars:requestAccess", "{" + completion(b, at_return, "i@") + "}");
        const uint32_t predicate = send(store, "predicateForEventsWithStartDate:endDate:calendars:", {0, 0, 0});
        say("calendars:fetch", "{\"calendars\": " + describe(send(store, "calendarsForEntityType:", {0}), true) +
                                   ", \"events\": " + describe(send(store, "eventsMatchingPredicate:", {predicate}), true) +
                                   ", \"default\": " + describe(send(store, "defaultCalendarForNewEvents", {}), true) + "}");
        const uint32_t cell = outError(4);
        const uint32_t saved = send(store, "saveEvent:span:error:", {0, 0, cell});
        say("calendars:saveEvent", "{\"answer\": " + num(saved) + ", \"error\": " + outSaid(cell) + "}");
        // An event of EventKit's own class, made on the stand-in store as a
        // guest makes one, where this process has EventKit: what EventKit
        // asks the store is answered as nothing, and the event keeps what it
        // is given.
        const uint32_t event_class = call(get_class_at, {text("EKEvent")});
        if (event_class && event_class != 0xDEADBEEFu) {
            const uint32_t event = send(event_class, "eventWithEventStore:", {store});
            const bool made_one = event && event != 0xDEADBEEFu;
            if (made_one) send(event, "setTitle:", {str("probe")});
            const uint32_t title = made_one ? send(event, "title", {}) : 0;
            const uint32_t cell2 = outError(5);
            const uint32_t saved2 = send(store, "saveEvent:span:error:", {made_one ? event : 0, 0, cell2});
            say("calendars:event", "{\"event\": " + className(event) + ", \"title\": " +
                                       jstr(title && title != 0xDEADBEEFu ? cfText(bridge.objectFor(title)) : "") +
                                       ", \"answer\": " + num(saved2) + ", \"error\": " + outSaid(cell2) + "}");
        } else {
            say("calendars:event", "\"no EventKit\"");
        }
        const uint32_t r = block("v8@?0@4");
        send(store, "fetchRemindersMatchingPredicate:completion:", {predicate, r});
        const uint32_t r_at_return = calls(r);
        settle(r, 5.0);
        say("calendars:fetchReminders", "{" + completion(r, r_at_return, "@") + "}");
    }

    // ---- the motion coprocessor.
    {
        const uint32_t activity = classes["CMMotionActivityManager"];
        say("motion:isActivityAvailable", num(send(activity, "isActivityAvailable", {})));
        const uint32_t manager = make("CMMotionActivityManager");
        const uint32_t q = block("v12@?0@4@8");
        send(manager, "queryActivityStartingFromDate:toDate:toQueue:withHandler:", {0, 0, main_queue, q});
        const uint32_t q_at_return = calls(q);
        settle(q, 5.0);
        say("motion:queryActivity", "{" + completion(q, q_at_return, "@@") + "}");
        const uint32_t u = block("v8@?0@4");
        send(manager, "startActivityUpdatesToQueue:withHandler:", {main_queue, u});
        settle(u, 0.3);
        say("motion:startActivityUpdates", "{\"calls\": " + std::to_string(calls(u)) + "}");
        const uint32_t pedometer = classes["CMPedometer"];
        std::string avail = "{";
        for (const char* s : {"isStepCountingAvailable", "isDistanceAvailable", "isFloorCountingAvailable",
                              "isPaceAvailable", "isCadenceAvailable"})
            avail += std::string(avail.size() > 1 ? ", " : "") + jstr(s) + ": " + num(send(pedometer, s, {}));
        say("motion:pedometerAvailable", avail + "}");
        const uint32_t p = block("v12@?0@4@8");
        send(make("CMPedometer"), "queryPedometerDataFromDate:toDate:withHandler:", {0, 0, p});
        const uint32_t p_at_return = calls(p);
        settle(p, 5.0);
        say("motion:queryPedometerData", "{" + completion(p, p_at_return, "@@") + "}");
        const uint32_t counter = classes["CMStepCounter"];
        say("motion:stepCounterAvailable", num(send(counter, "isStepCountingAvailable", {})));
        const uint32_t s = block("v12@?0i4@8");
        send(make("CMStepCounter"), "queryStepCountStartingFrom:to:toQueue:withHandler:", {0, 0, main_queue, s});
        const uint32_t s_at_return = calls(s);
        settle(s, 5.0);
        say("motion:queryStepCount", "{" + completion(s, s_at_return, "i@") + "}");
        say("motion:altimeterAvailable", num(send(classes["CMAltimeter"], "isRelativeAltitudeAvailable", {})));
    }

    // ---- speech recognition.
    {
        const uint32_t cls = classes["SFSpeechRecognizer"];
        say("speech:authorizationStatus", num(send(cls, "authorizationStatus", {})));
        const uint32_t b = block("v8@?0i4");
        send(cls, "requestAuthorization:", {b});
        const uint32_t at_return = calls(b);
        settle(b, 5.0);
        say("speech:requestAuthorization", "{" + completion(b, at_return, "i") + "}");
        const uint32_t recognizer = make("SFSpeechRecognizer");
        const uint32_t t = block("v12@?0@4@8");
        const uint32_t task = send(recognizer, "recognitionTaskWithRequest:resultHandler:", {0, t});
        const uint32_t t_at_return = calls(t);
        settle(t, 5.0);
        say("speech:recognitionTask", "{\"available\": " + num(send(recognizer, "isAvailable", {})) +
                                          ", \"task\": " + className(task) +
                                          ", \"state\": " + num(send(task, "state", {})) + ", " +
                                          completion(t, t_at_return, "@@") + "}");
    }

    // ---- Siri, Apple Music and the homes.
    {
        const uint32_t siri = classes["INPreferences"];
        say("siri:authorizationStatus", num(send(siri, "siriAuthorizationStatus", {})));
        const uint32_t b = block("v8@?0i4");
        send(siri, "requestSiriAuthorization:", {b});
        const uint32_t at_return = calls(b);
        settle(b, 5.0);
        say("siri:requestAuthorization", "{" + completion(b, at_return, "i") + "}");
        const uint32_t music = classes["SKCloudServiceController"];
        say("music:authorizationStatus", num(send(music, "authorizationStatus", {})));
        const uint32_t m = block("v8@?0i4");
        send(music, "requestAuthorization:", {m});
        const uint32_t m_at_return = calls(m);
        settle(m, 5.0);
        say("music:requestAuthorization", "{" + completion(m, m_at_return, "i") + "}");
        const uint32_t c = block("v12@?0I4@8");
        send(make("SKCloudServiceController"), "requestCapabilitiesWithCompletionHandler:", {c});
        const uint32_t c_at_return = calls(c);
        settle(c, 5.0);
        say("music:requestCapabilities", "{" + completion(c, c_at_return, "i@") + "}");
        const uint32_t homes = make("HMHomeManager");
        const uint32_t h = block("v12@?0@4@8");
        send(homes, "addHomeWithName:completionHandler:", {str("Home"), h});
        const uint32_t h_at_return = calls(h);
        settle(h, 5.0);
        say("homes:addHome", "{\"homes\": " + describe(send(homes, "homes", {}), true) + ", " +
                                 completion(h, h_at_return, "@@") + "}");
    }

    say("decoys", "{\"made\": " + std::to_string(decoys) + ", \"hooked\": " + std::to_string(hooked) +
                      ", \"calls\": " + std::to_string(decoyCalls().load()) +
                      ", \"already\": [" + present + "]}");
    for (CFTypeRef cf : made) CFRelease(cf);
    return 0;
}

}  // namespace privacystandins
