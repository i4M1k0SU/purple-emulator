// Part of core/src/bridge/objc_bridge.mm: the Bonjour types a guest advertises and browses for -- GKSession's, made of its session ID -- and whether the launcher's NSBonjourServices lists them. See ios32/bonjour_types.h.
// Inside namespace ios32, as every part of the file is.

std::string gkSessionServiceType(const std::string& session_id) {
    // The ID itself where it is short and plain. GameKit asks each byte
    // whether it is 0-9, '-', or a small letter by _DefaultRuneLocale's
    // _CTYPE_L -- and the C locale's table marks a-z and no other byte as
    // that (measured on the Mac; the C locale is the same table on iOS).
    const size_t n = session_id.size();
    bool plain = n >= 1 && n <= 14 && session_id.front() != '-' && session_id.back() != '-';
    for (size_t i = 0; plain && i < n; ++i) {
        const unsigned char b = static_cast<unsigned char>(session_id[i]);
        plain = (b >= '0' && b <= '9') || (b >= 'a' && b <= 'z') || b == '-';
    }
    if (plain) return "_" + session_id + "._udp.";
    // Otherwise fourteen characters of the ID's HMAC-SHA1 under an empty
    // key, five bits each from the low bits of each byte up, a five-bit
    // window that runs past a byte's top taking the rest from the next
    // byte's bottom; 0-9 and then a-v.
    uint8_t d[CC_SHA1_DIGEST_LENGTH];
    CCHmac(kCCHmacAlgSHA1, "", 0, session_id.data(), n, d);
    std::string out = "_";
    size_t i = 0;
    unsigned shift = 0;
    for (int k = 0; k < 14; ++k) {
        unsigned v = (d[i] >> shift) & 0x1fu;
        if (shift > 2) {
            ++i;
            if (shift == 3) {
                shift = 0;
            } else {
                v += (static_cast<unsigned>(d[i]) << (8 - shift)) & 0x1fu;
                shift -= 3;
            }
        } else {
            shift += 5;
        }
        out += static_cast<char>(v < 10 ? '0' + v : 'a' + (v - 10));
    }
    return out + "._udp.";
}

std::string bonjourServiceTypeAsListed(const std::string& type) {
    std::string t = type.substr(0, type.find(','));
    while (!t.empty() && t.back() == '.') t.pop_back();
    const size_t dot = t.rfind('.');
    if (dot == std::string::npos || dot == 0) return "";
    const size_t before = t.rfind('.', dot - 1);
    const size_t from = before == std::string::npos ? 0 : before + 1;
    const std::string name = t.substr(from, dot - from), proto = t.substr(dot + 1);
    if (proto != "_tcp" && proto != "_udp") return "";
    if (name.size() < 2 || name[0] != '_') return "";
    return name + "." + proto;
}

namespace {

// The launcher's list, read once, and the lines already said. A guest's
// DNS-SD and CFNetService calls come from its own threads.
struct BonjourList {
    std::mutex mutex;
    bool known = false;
    std::vector<std::string> types;
    std::set<std::string> said;
};

BonjourList& bonjourList() {
    static BonjourList* const list = new BonjourList;
    return *list;
}

}  // namespace

std::vector<std::string> listedBonjourTypes() {
    BonjourList& list = bonjourList();
    std::lock_guard<std::mutex> held(list.mutex);
    if (!list.known) {
        list.known = true;
        // The process's own bundle: the launcher's, which no guest's
        // +[NSBundle mainBundle] is answered with on this side.
        @autoreleasepool {
            id listed = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"NSBonjourServices"];
            if ([listed isKindOfClass:[NSArray class]]) {
                for (id t in (NSArray*)listed) {
                    if (![t isKindOfClass:[NSString class]]) continue;
                    const char* text = [(NSString*)t UTF8String];
                    const std::string as = text ? bonjourServiceTypeAsListed(text) : std::string();
                    if (!as.empty()) list.types.push_back(as);
                }
            }
        }
    }
    return list.types;
}

void setListedBonjourTypes(const std::vector<std::string>& types) {
    BonjourList& list = bonjourList();
    std::lock_guard<std::mutex> held(list.mutex);
    list.known = true;
    list.types.clear();
    for (const std::string& t : types) {
        const std::string as = bonjourServiceTypeAsListed(t);
        if (!as.empty()) list.types.push_back(as);
    }
}

std::string bonjourListing(const std::string& type, bool* listed) {
    const std::string as = bonjourServiceTypeAsListed(type);
    // A standalone app's signature lets it use any
    // (tweak/standalone/Entitlements.swift), since what it will ask for cannot be
    // read in an app that is encrypted.
    bool found = processIsTheGuest();
    if (!as.empty() && !found) {
        for (const std::string& t : listedBonjourTypes()) found = found || t == as;
    }
    found = found && !as.empty();
    if (listed) *listed = found;
    if (as.empty()) return "it is no service type NSBonjourServices could list";
    if (found && processIsTheGuest()) return "the app's signature lets it use " + as;
    if (found) return "NSBonjourServices lists " + as;
    return "NSBonjourServices does not list " + as +
           ", and the system refuses it on a device: add " + as + " to NSBonjourServices";
}

std::string bonjourTypeLine(const std::string& asker, const char* verb, const std::string& type) {
    return asker + " " + verb + " Bonjour type " + type + ": " + bonjourListing(type);
}

void sayUnlistedBonjourType(const char* asker, const char* verb, const std::string& type) {
    const std::string as = bonjourServiceTypeAsListed(type);
    bool listed = false;
    const std::string listing = bonjourListing(type, &listed);
    if (as.empty() || listed) return;
    BonjourList& list = bonjourList();
    {
        std::lock_guard<std::mutex> held(list.mutex);
        if (!list.said.insert(std::string(asker) + "\n" + as).second) return;
    }
    NSLog(@"ios32: %s %s Bonjour type %s: %s", asker, verb, type.c_str(), listing.c_str());
}

bool bonjourSearchFindsNobody(const std::string& type) {
    const std::string as = bonjourServiceTypeAsListed(type);
    if (as.empty() || processIsTheGuest()) return false;
    for (const std::string& t : listedBonjourTypes())
        if (strcasecmp(t.c_str(), as.c_str()) == 0) return false;
    return true;
}

static const char kSearchesForNobody = 0;

void beginSearchForNobody(void* browser) {
    NSNetServiceBrowser* const b = (NSNetServiceBrowser*)browser;
    const id told = [b delegate];
    if (objc_getAssociatedObject(b, &kSearchesForNobody)) {
        if ([told respondsToSelector:@selector(netServiceBrowser:didNotSearch:)])
            [told netServiceBrowser:b
                       didNotSearch:@{NSNetServicesErrorCode : @(NSNetServicesActivityInProgress),
                                      NSNetServicesErrorDomain : @(kCFStreamErrorDomainNetServices)}];
        return;
    }
    objc_setAssociatedObject(b, &kSearchesForNobody, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if ([told respondsToSelector:@selector(netServiceBrowserWillSearch:)]) [told netServiceBrowserWillSearch:b];
}

bool endSearchForNobody(void* browser) {
    NSNetServiceBrowser* const b = (NSNetServiceBrowser*)browser;
    if (!objc_getAssociatedObject(b, &kSearchesForNobody)) return false;
    objc_setAssociatedObject(b, &kSearchesForNobody, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    ObjCBridge* const maker = ObjCBridge::live();
    const uint64_t session = maker ? maker->serial() : 0;
    CFRunLoopRef const loop = CFRunLoopGetCurrent();
    CFRunLoopPerformBlock(loop, kCFRunLoopCommonModes, ^{
        ObjCBridge* const now = ObjCBridge::live();
        if (now != maker || (now && now->serial() != session)) return;
        const id told = [b delegate];
        if ([told respondsToSelector:@selector(netServiceBrowserDidStopSearch:)]) [told netServiceBrowserDidStopSearch:b];
    });
    CFRunLoopWakeUp(loop);
    return true;
}

void noteGuestBonjourUse(const char* asker, const std::string& type, bool browses_or_advertises) {
    bool listed = false;
    bonjourListing(type, &listed);
    guestMayRaiseSystemPrompt(SystemPrompt::LocalNetwork, asker, listed && browses_or_advertises);
}
