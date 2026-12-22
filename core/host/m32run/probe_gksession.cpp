// Part of core/host/m32run.cpp: `m32run IMAGE --gksession`, the Bonjour types
// a guest's play over the local network asks for, for
// tests/checks/local_network.py to hold to what GameKit made of them in the
// iOS 27.3 simulator.
//
// A line a question, `<question><TAB><its JSON>`:
//
//   type:<session ID>     ios32::gkSessionServiceType of the ID, for each
//                         of the eight the simulator was measured with
//   listed:<type>         ios32::bonjourServiceTypeAsListed of the type
//   send:<case>           what -[GKSession initWithSessionID:displayName:
//                         sessionMode:] was handed when a guest sent it
//                         through _objc_msgSend -- the session ID, the
//                         display name, the mode -- and whether the guest was
//                         answered with the session it sent it to
//   send:netservice       the same of NSNetService's publishing init
//   send:browser          and of -[NSNetServiceBrowser searchForServicesOfType:
//                         inDomain:]
//
// and the bridge's own lines on stderr. The session is a class of this
// probe's below GKSession -- the Mac's GameKit's, which a framework this
// process links loads, or a stand-in of the name where none is loaded --
// whose init writes down what it was handed and makes no session; the
// NSNetService is Foundation's own, whose init only makes the object, and
// the browser is a class of this probe's below Foundation's whose search
// writes down its type and starts none: no line of this probe is put on the
// network. The guest's bundle is one this probe makes, with the identifier
// probe.gksession, and the launcher's NSBonjourServices is read as listing
// _probe._udp alone.
namespace gksession {

constexpr uint32_t kBase = 0xB3600000u, kSpan = 0x10000u;
constexpr uint32_t kStack = kBase + 0xF000u;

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

// A CFString's UTF-8, or nothing for a null one.
inline std::string cfText(const void* s, bool* none) {
    *none = s == nullptr;
    if (!s || CFGetTypeID((CFTypeRef)s) != CFStringGetTypeID()) return std::string();
    char buf[256] = {};
    CFStringGetCString((CFStringRef)s, buf, sizeof buf, kCFStringEncodingUTF8);
    return buf;
}

// What the stand-ins were handed, for the send that has just been made.
struct Handed {
    bool called = false;
    std::string session, name, type;
    bool session_nil = true, name_nil = true;
    int mode = -1;
};
inline Handed& handed() {
    static Handed h;
    return h;
}

inline id standInInit(id self, SEL, id session, id name, int mode) {
    Handed& h = handed();
    h.called = true;
    h.session = cfText(session, &h.session_nil);
    h.name = cfText(name, &h.name_nil);
    h.mode = mode;
    return self;
}

inline void standInSearch(id self, SEL, id type, id domain) {
    Handed& h = handed();
    bool none = false;
    h.called = true;
    h.type = cfText(type, &none);
}

inline int run(const Image& img, GuestMemory& memory, Loader& loader, ObjCBridge& bridge) {
    std::string err;
    if (!memory.mapRange(kBase, kSpan, kProtRead | kProtWrite, &err) || !memory.commit(&err)) {
        fprintf(stderr, "error: %s\n", err.c_str());
        return 1;
    }
    memset(memory.host(kBase), 0, kSpan);
    Interpreter probe(img, memory, loader);
    const uint32_t send_at = loader.importIndexForTrap(loader.trapForSymbol("_objc_msgSend"));
    // A send as a guest makes one: the receiver, the selector and the first
    // two arguments in r0-r3, the rest on the stack.
    auto send = [&](uint32_t receiver, const char* sel, std::vector<uint32_t> args) {
        for (uint32_t& r : probe.cpu().r) r = 0xDEADBEEF;
        probe.cpu().sp() = kStack;
        args.insert(args.begin(), {receiver, bridge.guestSelector(sel)});
        for (size_t i = 0; i < args.size(); ++i) {
            if (i < 4) probe.cpu().r[i] = args[i];
            else memory.write<uint32_t>(kStack + 4 * static_cast<uint32_t>(i - 4), args[i]);
        }
        probe.cpu().lr() = 0;
        if (send_at == UINT32_MAX || !bridge.dispatch(probe, send_at).handled) {
            printf("  %s\tdeclined\n", sel);
            return 0xDEADBEEFu;
        }
        return probe.cpu().r[0];
    };
    std::vector<CFTypeRef> made;
    auto str = [&](const std::string& s) {
        CFStringRef cf = CFStringCreateWithCString(nullptr, s.c_str(), kCFStringEncodingUTF8);
        made.push_back(cf);
        return bridge.handleFor((void*)cf);
    };
    auto say = [](const std::string& what, const std::string& v) { printf("  %s\t%s\n", what.c_str(), v.c_str()); };
    using Make = id (*)(id, SEL);
    auto make = [](id receiver, const char* how) {
        return reinterpret_cast<Make>(objc_msgSend)(receiver, sel_registerName(how));
    };

    // ---- the rule, for the session IDs the simulator was measured with.
    static const char* const kMeasured[] = {
        "com.example.game-1.0", "a-b-c", "Mixed14Chars99", "Abc", "-edge", "with space", "fifteen-chars15", "probe",
    };
    for (const char* sid : kMeasured) say(std::string("type:") + sid, jstr(gkSessionServiceType(sid)));
    static const char* const kTypes[] = {
        "_7hi4t6fedt5td3._udp.", "_7hi4t6fedt5td3._udp", "_http._tcp,_printer", "_printer._sub._http._tcp.",
        "_MyGame._tcp.", "http", "_x._sctp", "._udp", "_x",
    };
    for (const char* t : kTypes) say(std::string("listed:") + t, jstr(bonjourServiceTypeAsListed(t)));

    // ---- the guest's bundle, and what the launcher's list is read as.
    const char* tmp_env = getenv("TMPDIR");
    std::string root = std::string(tmp_env && *tmp_env ? tmp_env : "/tmp");
    if (root.back() != '/') root += '/';
    root += "ios32-gksession-XXXXXX";
    if (!mkdtemp(root.data())) {
        fprintf(stderr, "error: no temporary directory at %s\n", root.c_str());
        return 1;
    }
    const std::string app = root + "/Probe.app";
    mkdir(app.c_str(), 0755);
    if (FILE* fp = fopen((app + "/Info.plist").c_str(), "w")) {
        fputs("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
              "<plist version=\"1.0\"><dict>"
              "<key>CFBundleExecutable</key><string>Probe</string>"
              "<key>CFBundleIdentifier</key><string>probe.gksession</string>"
              "</dict></plist>\n",
              fp);
        fclose(fp);
    }
    bridge.setGuestBundlePath(app);
    setListedBonjourTypes({"_probe._udp"});

    // ---- GKSession: a class below it whose init makes no session.
    Class gamekit = objc_getClass("GKSession");
    if (!gamekit) {
        gamekit = objc_allocateClassPair(objc_getClass("NSObject"), "GKSession", 0);
        objc_registerClassPair(gamekit);
    }
    say("send:gamekit", gamekit && class_getImageName(gamekit) ? "\"GameKit's\"" : "\"a stand-in\"");
    Class session_class = objc_allocateClassPair(gamekit, "Ios32ProbeQuietSession", 0);
    {
        class_addMethod(session_class, sel_registerName("initWithSessionID:displayName:sessionMode:"),
                        (IMP)standInInit, "@@:@@i");
        objc_registerClassPair(session_class);
        static const struct {
            const char* label;
            const char* session;  // null for nil
            const char* name;     // null for nil
            uint32_t mode;        // GKSessionModeServer 0, Client 1, Peer 2
        } kSends[] = {
            {"nil", nullptr, nullptr, 1},
            {"empty", "", "Player", 0},
            {"listed", "probe", nullptr, 2},
            {"named", "com.example.game-1.0", "Player", 1},
        };
        for (const auto& c : kSends) {
            const uint32_t receiver = bridge.handleFor((void*)make((id)session_class, "alloc"));
            handed() = Handed{};
            const uint32_t answer = send(receiver, "initWithSessionID:displayName:sessionMode:",
                                         {c.session ? str(c.session) : 0u, c.name ? str(c.name) : 0u, c.mode});
            const Handed& h = handed();
            say(std::string("send:") + c.label,
                std::string("{\"called\": ") + (h.called ? "true" : "false") +
                    ", \"session\": " + (h.session_nil ? "null" : jstr(h.session)) +
                    ", \"name\": " + (h.name_nil ? "null" : jstr(h.name)) +
                    ", \"mode\": " + std::to_string(h.mode) +
                    ", \"answered_with_the_session\": " + (answer == receiver ? "true" : "false") + "}");
        }
    }

    // ---- NSNetService's publishing init: Foundation's own, twice with a type
    // not listed and once with one that is. Its port is the stack's second
    // word.
    if (Class service = objc_getClass("NSNetService")) {
        int lines = 0;
        for (const char* type : {"_ios32probe._tcp.", "_ios32probe._tcp.", "_probe._udp."}) {
            const uint32_t receiver = bridge.handleFor((void*)make((id)service, "alloc"));
            const uint32_t answer = send(receiver, "initWithDomain:type:name:port:",
                                         {str("local."), str(type), str("probe"), 9});
            lines += answer && answer != 0xDEADBEEFu;
        }
        say("send:netservice", "{\"made\": " + std::to_string(lines) + "}");
    }
    // ---- a browser below Foundation's whose search writes down its type.
    if (Class browser = objc_getClass("NSNetServiceBrowser")) {
        Class quiet = objc_allocateClassPair(browser, "Ios32ProbeQuietServiceBrowser", 0);
        class_addMethod(quiet, sel_registerName("searchForServicesOfType:inDomain:"), (IMP)standInSearch,
                        "v@:@@");
        objc_registerClassPair(quiet);
        const uint32_t receiver = bridge.handleFor((void*)make(make((id)quiet, "alloc"), "init"));
        handed() = Handed{};
        send(receiver, "searchForServicesOfType:inDomain:", {str("_ios32probe._tcp."), str("local.")});
        const Handed& h = handed();
        say("send:browser", std::string("{\"called\": ") + (h.called ? "true" : "false") +
                                ", \"type\": " + jstr(h.type) + "}");
    }

    for (CFTypeRef cf : made) CFRelease(cf);
    unlink((app + "/Info.plist").c_str());
    rmdir(app.c_str());
    rmdir(root.c_str());
    return 0;
}

}  // namespace gksession
