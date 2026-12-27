// Part of core/host/m32run.cpp: `--dh` and `--nfc`, what the libc bridge
// answers by itself where it used to hand the guest's call to a library of
// Apple's that no header publishes, beside what that library answers.
//
// Each calls the bridge as a guest does -- LibcBridge::call by name, the
// arguments in r0-r3 and on the stack, the buffers in guest memory -- in a
// window of its own: an empty image's (interpreter_diff::emptyImage) and one
// span of memory, kAt for kSpan bytes. The library is opened and asked here,
// which m32run may do and the bridge may not: m32run ships in nothing.
//
// --dh: CommonCrypto's Diffie-Hellman (CCDHCreate, CCDHGenerateKey,
// CCDHComputeKey, CCDHRelease). Keys are made by both and exchanged both
// ways, and every argument CommonCrypto refuses or measures is given to both:
// what each returns, the length it writes and whether it writes the buffer.
// Today's CommonCrypto exports no group, and its CCDHCreate takes the number
// 1 for RFC 3526's group 5; the guest's group is the token the bind writes.
//
// --nfc: ICU's normalisation to NFC (unorm2_getNFCInstance,
// unorm2_normalize, unorm2_hasBoundaryBefore, unorm2_spanQuickCheckYes):
// every code point alone, strings made up of the characters normalisation
// acts on, and the arguments ICU refuses or measures. A destination is
// compared up to the result's terminator, and past an overflow by the
// length and the status: what ICU leaves beyond those, which the bridge does
// not write, is counted and said.
//
// Each prints "label<TAB>agreed/asked" and, for the first few that do not
// agree, what each side said.
namespace ownanswers {

constexpr uint32_t kAt = 0x60000000u, kSpan = 0x00100000u;

struct Window {
    Image image;
    GuestMemory memory;
    Loader loader;
    std::unique_ptr<ObjCBridge> bridge;
    std::unique_ptr<Interpreter> cpu;
    bool open(std::string* err) {
        if (!interpreter_diff::emptyImage(&image, err) || !memory.reserve(err) ||
            !loader.load(image, memory, err) || !memory.mapRange(kAt, kSpan, kProtRead | kProtWrite, err) ||
            !memory.commit(err))
            return false;
        installFaultHandler(memory);
        bridge.reset(new ObjCBridge(memory, loader));
        cpu.reset(new Interpreter(image, memory, loader));
        cpu->setUseRecompiler(false);
        cpu->setRecompilerInner(false);
        memset(memory.host(kAt), 0, kSpan);
        return true;
    }
    // The bridge's answer in r0, as a guest's call would see it; a call the
    // bridge declines is said and answers 0xDEADBEEF.
    uint32_t call(const char* sym, std::initializer_list<uint32_t> args) {
        Interpreter& in = *cpu;
        for (uint32_t& r : in.cpu().r) r = 0xDEADBEEFu;
        in.cpu().sp() = kAt + kSpan - 0x100;
        uint32_t i = 0;
        for (uint32_t v : args) {
            if (i < 4) in.cpu().r[i] = v;
            else memory.write<uint32_t>(in.cpu().sp() + (i - 4) * 4, v);
            ++i;
        }
        in.cpu().lr() = 0;
        std::string why;
        if (!bridge->libc().call(sym, in, *bridge, &why)) {
            printf("declined\t%s: %s\n", sym, why.c_str());
            return 0xDEADBEEFu;
        }
        return in.cpu().r[0];
    }
    uint8_t* host(uint32_t at) { return static_cast<uint8_t*>(memory.host(at)); }
};

struct Tally {
    const char* label;
    unsigned asked = 0, agreed = 0;
    explicit Tally(const char* l) : label(l) {}
    // Counts one comparison, and says the first few that differ.
    template <typename Say>
    void count(bool same, Say say) {
        ++asked;
        if (same) {
            ++agreed;
        } else if (asked - agreed <= 4) {
            printf("  %s differs: ", label);
            say();
            printf("\n");
        }
    }
    void print() const { printf("%s\t%u/%u\n", label, agreed, asked); }
};

// A xorshift, the same every run.
struct Rng {
    uint64_t s;
    uint64_t next() {
        s ^= s << 13;
        s ^= s >> 7;
        s ^= s << 17;
        return s;
    }
};

// ---- CommonCrypto's Diffie-Hellman

constexpr size_t kDh = 192;

// RFC 3526's 1536-bit prime, which the cases need the edges of.
const uint8_t kPrime[kDh] = {
    0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xC9, 0x0F, 0xDA, 0xA2, 0x21, 0x68, 0xC2, 0x34, 0xC4, 0xC6,
    0x62, 0x8B, 0x80, 0xDC, 0x1C, 0xD1, 0x29, 0x02, 0x4E, 0x08, 0x8A, 0x67, 0xCC, 0x74, 0x02, 0x0B, 0xBE, 0xA6,
    0x3B, 0x13, 0x9B, 0x22, 0x51, 0x4A, 0x08, 0x79, 0x8E, 0x34, 0x04, 0xDD, 0xEF, 0x95, 0x19, 0xB3, 0xCD, 0x3A,
    0x43, 0x1B, 0x30, 0x2B, 0x0A, 0x6D, 0xF2, 0x5F, 0x14, 0x37, 0x4F, 0xE1, 0x35, 0x6D, 0x6D, 0x51, 0xC2, 0x45,
    0xE4, 0x85, 0xB5, 0x76, 0x62, 0x5E, 0x7E, 0xC6, 0xF4, 0x4C, 0x42, 0xE9, 0xA6, 0x37, 0xED, 0x6B, 0x0B, 0xFF,
    0x5C, 0xB6, 0xF4, 0x06, 0xB7, 0xED, 0xEE, 0x38, 0x6B, 0xFB, 0x5A, 0x89, 0x9F, 0xA5, 0xAE, 0x9F, 0x24, 0x11,
    0x7C, 0x4B, 0x1F, 0xE6, 0x49, 0x28, 0x66, 0x51, 0xEC, 0xE4, 0x5B, 0x3D, 0xC2, 0x00, 0x7C, 0xB8, 0xA1, 0x63,
    0xBF, 0x05, 0x98, 0xDA, 0x48, 0x36, 0x1C, 0x55, 0xD3, 0x9A, 0x69, 0x16, 0x3F, 0xA8, 0xFD, 0x24, 0xCF, 0x5F,
    0x83, 0x65, 0x5D, 0x23, 0xDC, 0xA3, 0xAD, 0x96, 0x1C, 0x62, 0xF3, 0x56, 0x20, 0x85, 0x52, 0xBB, 0x9E, 0xD5,
    0x29, 0x07, 0x70, 0x96, 0x96, 0x6D, 0x67, 0x0C, 0x35, 0x4E, 0x4A, 0xBC, 0x98, 0x04, 0xF1, 0x74, 0x6C, 0x08,
    0xCA, 0x23, 0x73, 0x27, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF};

struct RealDh {
    void* (*create)(const void*) = nullptr;
    void (*release)(void*) = nullptr;
    int (*generate)(void*, void*, size_t*) = nullptr;
    int (*compute)(unsigned char*, size_t*, const void*, size_t, void*) = nullptr;
    const void* group = nullptr;
    bool open() {
        void* cc = dlopen("/usr/lib/system/libcommonCrypto.dylib", RTLD_LAZY);
        if (!cc) return false;
        create = (void* (*)(const void*))dlsym(cc, "CCDHCreate");
        release = (void (*)(void*))dlsym(cc, "CCDHRelease");
        generate = (int (*)(void*, void*, size_t*))dlsym(cc, "CCDHGenerateKey");
        compute = (int (*)(unsigned char*, size_t*, const void*, size_t, void*))dlsym(cc, "CCDHComputeKey");
        // The guest's iOS exported the group as a pointer to its parameters;
        // today's exports none and takes the number 1.
        auto* exported = static_cast<const void* const*>(dlsym(cc, "kCCDHRFC3526Group5"));
        group = exported ? *exported : reinterpret_cast<const void*>(uintptr_t{1});
        return create && release && generate && compute;
    }
};

// What one call answered: the return, the length written (or that none was),
// and whether the buffer was written.
struct Said {
    int32_t rc;
    int64_t len;
    bool wrote;
    bool operator==(const Said& o) const { return rc == o.rc && len == o.len && wrote == o.wrote; }
};

void say(const Said& s) { printf("rc %d len %lld %s", s.rc, (long long)s.len, s.wrote ? "written" : "untouched"); }

int dh() {
    std::string err;
    Window w;
    if (!w.open(&err)) {
        fprintf(stderr, "dh: %s\n", err.c_str());
        return 2;
    }
    RealDh real;
    if (!real.open()) {
        printf("CommonCrypto's own\tnot found\n");
        return 1;
    }
    const uint32_t group = w.bridge->opaqueHandle(LibcBridge::dhGroupToken());
    // Guest memory: the length cell, the buffer, the peer's key.
    const uint32_t len_at = kAt + 0x100, buf = kAt + 0x1000, peer_at = kAt + 0x2000, big_peer = kAt + 0x10000;
    constexpr uint32_t kBuf = 0x400;

    Tally made("CCDHCreate answers a key for the group, and none for anything else");
    const uint32_t key = w.call("_CCDHCreate", {group});
    const uint32_t none = w.call("_CCDHCreate", {0});
    const uint32_t other = w.call("_CCDHCreate", {w.bridge->opaqueHandle(&made)});
    void* real_none = real.create(nullptr);
    made.count(key != 0 && none == 0 && other == 0 && real_none == nullptr,
               [&] { printf("key %#x, of nothing %#x, of another token %#x", key, none, other); });
    made.print();

    // Generates into a buffer of `room` bytes through the bridge, and the same
    // with CommonCrypto.
    auto ours_generate = [&](uint32_t k, uint32_t room, uint32_t out, uint32_t len_cell) {
        memset(w.host(buf), 0xEE, kBuf);
        w.memory.write<uint32_t>(len_at, room);
        const int32_t rc = static_cast<int32_t>(w.call("_CCDHGenerateKey", {k, out, len_cell}));
        bool wrote = false;
        for (uint32_t i = 0; i < kBuf; ++i) wrote |= w.host(buf)[i] != 0xEE;
        return Said{rc, len_cell ? (int64_t)w.memory.read<uint32_t>(len_at) : -1, wrote};
    };
    auto real_generate = [&](void* k, size_t room, bool with_out, bool with_len) {
        uint8_t b[kBuf];
        memset(b, 0xEE, kBuf);
        size_t n = room;
        const int rc = real.generate(k, with_out ? b : nullptr, with_len ? &n : nullptr);
        bool wrote = false;
        for (uint8_t c : b) wrote |= c != 0xEE;
        return Said{rc, with_len ? (int64_t)n : -1, wrote};
    };
    auto ours_compute = [&](uint32_t k, uint32_t room, const uint8_t* y, size_t y_len, bool with_buf, bool with_len,
                            bool with_peer) {
        memset(w.host(buf), 0xEE, kBuf);
        w.memory.write<uint32_t>(len_at, room);
        const uint32_t at = y_len > 0x1000 ? big_peer : peer_at;
        if (y_len) memcpy(w.host(at), y, y_len);
        const int32_t rc = static_cast<int32_t>(w.call(
            "_CCDHComputeKey", {with_buf ? buf : 0, with_len ? len_at : 0, with_peer ? at : 0,
                                static_cast<uint32_t>(y_len), k}));
        bool wrote = false;
        for (uint32_t i = 0; i < kBuf; ++i) wrote |= w.host(buf)[i] != 0xEE;
        return Said{rc, with_len ? (int64_t)w.memory.read<uint32_t>(len_at) : -1, wrote};
    };
    auto real_compute = [&](void* k, size_t room, const uint8_t* y, size_t y_len, bool with_buf, bool with_len,
                            bool with_peer) {
        uint8_t b[kBuf];
        memset(b, 0xEE, kBuf);
        size_t n = room;
        // A peer of no bytes is still a pointer, as the guest's is.
        static const uint8_t kNothing[1] = {0};
        const uint8_t* peer = with_peer ? (y_len ? y : kNothing) : nullptr;
        const int rc = real.compute(with_buf ? b : nullptr, with_len ? &n : nullptr, peer, y_len, k);
        bool wrote = false;
        for (uint8_t c : b) wrote |= c != 0xEE;
        return Said{rc, with_len ? (int64_t)n : -1, wrote};
    };

    // Keys made by both and exchanged both ways.
    Tally exchanged("a secret is the same, made from either side");
    Tally public_shape("a public key is the prime's 192 bytes, as CommonCrypto's is");
    unsigned short_secrets = 0, zero_led_public = 0;
    constexpr int kExchanges = 400;
    for (int t = 0; t < kExchanges; ++t) {
        const uint32_t ours = w.call("_CCDHCreate", {group});
        void* theirs = real.create(real.group);
        const Said g1 = ours_generate(ours, kBuf, buf, len_at);
        uint8_t our_public[kDh];
        memcpy(our_public, w.host(buf), kDh);
        uint8_t their_public[kBuf];
        size_t their_len = kBuf;
        const int g2 = real.generate(theirs, their_public, &their_len);
        public_shape.count(g1 == Said{0, (int64_t)kDh, true} && g2 == 0 && their_len == kDh,
                           [&] { say(g1); printf(" / CommonCrypto rc %d len %zu", g2, their_len); });
        zero_led_public += our_public[0] == 0;
        // Ours with their key, theirs with ours.
        const Said ours_said = ours_compute(ours, kBuf, their_public, their_len, true, true, true);
        uint8_t our_secret[kBuf];
        memcpy(our_secret, w.host(buf), kBuf);
        uint8_t their_secret[kBuf];
        memset(their_secret, 0xEE, kBuf);
        size_t their_n = kBuf;
        const int rc = real.compute(their_secret, &their_n, our_public, kDh, theirs);
        exchanged.count(ours_said.rc == 0 && rc == 0 && (size_t)ours_said.len == their_n &&
                            !memcmp(our_secret, their_secret, kBuf),
                        [&] { say(ours_said); printf(" / CommonCrypto rc %d len %zu", rc, their_n); });
        short_secrets += their_n < kDh;
        w.call("_CCDHRelease", {ours});
        real.release(theirs);
    }
    exchanged.print();
    printf("...of them, secrets shorter than 192 bytes\t%u\n", short_secrets);
    public_shape.print();
    printf("...of them, public keys led by a zero byte\t%u\n", zero_led_public);

    // Every argument CommonCrypto refuses or measures, to both.
    Tally refused("what CCDHGenerateKey and CCDHComputeKey return and write, case by case");
    void* theirs = real.create(real.group);
    const uint32_t ours = w.call("_CCDHCreate", {group});
    auto both = [&](const char* what, Said o, Said r) {
        refused.count(o == r, [&] { printf("%s: ", what); say(o); printf(" / CommonCrypto "); say(r); });
    };
    uint8_t two[kDh] = {};
    two[kDh - 1] = 2;
    // Before any key: CommonCrypto's private key is nought.
    both("a secret before any key", ours_compute(ours, kBuf, two, kDh, true, true, true),
         real_compute(theirs, kBuf, two, kDh, true, true, true));
    uint8_t zero[kDh] = {};
    both("a peer of nought before any key", ours_compute(ours, kBuf, zero, kDh, true, true, true),
         real_compute(theirs, kBuf, zero, kDh, true, true, true));
    both("generate with no key", ours_generate(0, kBuf, buf, len_at), real_generate(nullptr, kBuf, true, true));
    both("generate with no buffer", ours_generate(ours, kBuf, 0, len_at), real_generate(theirs, kBuf, false, true));
    both("generate with no length", ours_generate(ours, kBuf, buf, 0), real_generate(theirs, kBuf, true, false));
    for (uint32_t room : {0u, 1u, 10u, 191u, 192u, 193u, 0x400u})
        both("generate into a buffer", ours_generate(ours, room, buf, len_at),
             real_generate(theirs, room, true, true));
    // A buffer too small still makes a new key: the secret with the same peer
    // changes.
    {
        uint8_t peer[kDh];
        size_t peer_n = kDh;
        void* other_key = real.create(real.group);
        real.generate(other_key, peer, &peer_n);
        auto secret_ours = [&] {
            ours_compute(ours, kBuf, peer, kDh, true, true, true);
            return std::vector<uint8_t>(w.host(buf), w.host(buf) + kBuf);
        };
        auto secret_theirs = [&] {
            uint8_t b[kBuf];
            memset(b, 0xEE, kBuf);
            size_t n = kBuf;
            real.compute(b, &n, peer, kDh, theirs);
            return std::vector<uint8_t>(b, b + kBuf);
        };
        ours_generate(ours, kBuf, buf, len_at);
        real_generate(theirs, kBuf, true, true);
        const auto o1 = secret_ours(), r1 = secret_theirs();
        ours_generate(ours, 10, buf, len_at);
        real_generate(theirs, 10, true, true);
        const auto o2 = secret_ours(), r2 = secret_theirs();
        refused.count((o1 != o2) == (r1 != r2), [&] {
            printf("a key made into too small a buffer: ours %s, CommonCrypto's %s", o1 != o2 ? "new" : "kept",
                   r1 != r2 ? "new" : "kept");
        });
        real.release(other_key);
    }
    // The peer's keys at the edges.
    struct Peer {
        const char* what;
        std::vector<uint8_t> bytes;
    };
    std::vector<Peer> peers;
    auto edge = [&](const char* what, int delta) {
        std::vector<uint8_t> v(kPrime, kPrime + kDh);
        int carry = delta;
        for (size_t i = kDh; i-- > 0 && carry;) {
            const int x = v[i] + carry;
            v[i] = static_cast<uint8_t>(x & 0xFF);
            carry = x >> 8;  // arithmetic: -1 for a borrow
        }
        peers.push_back({what, v});
    };
    peers.push_back({"no bytes", {}});
    peers.push_back({"nought", std::vector<uint8_t>(kDh, 0)});
    peers.push_back({"one byte, nought", {0}});
    peers.push_back({"one", {1}});
    peers.push_back({"two, in one byte", {2}});
    peers.push_back({"two, in 192", std::vector<uint8_t>(two, two + kDh)});
    edge("p - 2", -2);
    edge("p - 1", -1);
    edge("p", 0);
    edge("p + 1", 1);
    peers.push_back({"all ones", std::vector<uint8_t>(kDh, 0xFF)});
    {
        std::vector<uint8_t> v(kDh + 1, 0);
        v[kDh] = 2;
        peers.push_back({"193 bytes led by a zero", v});
        v[0] = 1;
        peers.push_back({"193 bytes led by a one", v});
        std::vector<uint8_t> far(0x8000, 0);
        far.back() = 2;
        peers.push_back({"32768 bytes, all but the last nought", far});
        std::vector<uint8_t> high(kDh, 0);
        high[0] = 0x80;
        peers.push_back({"2^1535", high});
    }
    // The two have a key each, so one secret in 256 is a byte shorter on one
    // side alone. Both take a key whose secrets with these are of full length;
    // the exchanges above have the short ones.
    auto whole = [&](auto generate, auto compute) {
        for (int tries = 0; tries < 50; ++tries) {
            generate();
            if (std::none_of(peers.begin(), peers.end(), [&](const Peer& p) {
                    const Said s = compute(p);
                    return s.rc == 0 && s.len > (int64_t)kDh - 8 && s.len < (int64_t)kDh;
                }))
                return;
        }
    };
    whole([&] { ours_generate(ours, kBuf, buf, len_at); },
          [&](const Peer& p) { return ours_compute(ours, kBuf, p.bytes.data(), p.bytes.size(), true, true, true); });
    whole([&] { real_generate(theirs, kBuf, true, true); },
          [&](const Peer& p) { return real_compute(theirs, kBuf, p.bytes.data(), p.bytes.size(), true, true, true); });
    both("compute with no buffer", ours_compute(ours, kBuf, two, kDh, false, true, true),
         real_compute(theirs, kBuf, two, kDh, false, true, true));
    both("compute with no length", ours_compute(ours, kBuf, two, kDh, true, false, true),
         real_compute(theirs, kBuf, two, kDh, true, false, true));
    both("compute with no peer", ours_compute(ours, kBuf, two, kDh, true, true, false),
         real_compute(theirs, kBuf, two, kDh, true, true, false));
    both("compute with no key", ours_compute(0, kBuf, two, kDh, true, true, true),
         real_compute(nullptr, kBuf, two, kDh, true, true, true));
    for (uint32_t room : {0u, 10u, 191u, 192u, 193u, 0x400u})
        both("compute into a buffer", ours_compute(ours, room, two, kDh, true, true, true),
             real_compute(theirs, room, two, kDh, true, true, true));
    for (const Peer& p : peers)
        both(p.what, ours_compute(ours, kBuf, p.bytes.data(), p.bytes.size(), true, true, true),
             real_compute(theirs, kBuf, p.bytes.data(), p.bytes.size(), true, true, true));
    // A secret's bytes past its length are not written, and with the peer 2
    // it is the key's own public key.
    {
        ours_generate(ours, kBuf, buf, len_at);
        uint8_t pub[kDh];
        memcpy(pub, w.host(buf), kDh);
        const Said s = ours_compute(ours, kBuf, two, kDh, true, true, true);
        size_t lead = 0;
        while (lead < kDh && pub[lead] == 0) ++lead;
        bool rest = true;
        for (uint32_t i = static_cast<uint32_t>(s.len); i < kBuf; ++i) rest &= w.host(buf)[i] == 0xEE;
        refused.count(s.rc == 0 && (size_t)s.len == kDh - lead && !memcmp(w.host(buf), pub + lead, kDh - lead) && rest,
                      [&] { printf("the secret with the peer 2: "); say(s); });
    }
    w.call("_CCDHRelease", {ours});
    w.call("_CCDHRelease", {0});
    real.release(theirs);
    refused.print();
    Tally released("a released key is no key");
    {
        const uint32_t k = w.call("_CCDHCreate", {group});
        w.call("_CCDHRelease", {k});
        released.count(ours_generate(k, kBuf, buf, len_at) == Said{-4300, kBuf, false},
                       [&] { printf("generate with a released key"); });
    }
    released.print();
    return 0;
}

// ---- ICU's normalisation to NFC

struct RealNfc {
    const void* (*instance)(int32_t*) = nullptr;
    int32_t (*normalize)(const void*, const uint16_t*, int32_t, uint16_t*, int32_t, int32_t*) = nullptr;
    int8_t (*boundary)(const void*, int32_t) = nullptr;
    int32_t (*span)(const void*, const uint16_t*, int32_t, int32_t*) = nullptr;
    uint8_t (*combining)(int32_t) = nullptr;
    int32_t (*value)(int32_t, int32_t) = nullptr;
    int8_t (*binary)(int32_t, int32_t) = nullptr;
    const void* nfc = nullptr;
    bool open() {
        void* icu = dlopen("/usr/lib/libicucore.A.dylib", RTLD_LAZY);
        if (!icu) return false;
        instance = (const void* (*)(int32_t*))dlsym(icu, "unorm2_getNFCInstance");
        normalize = (int32_t (*)(const void*, const uint16_t*, int32_t, uint16_t*, int32_t, int32_t*))dlsym(
            icu, "unorm2_normalize");
        boundary = (int8_t (*)(const void*, int32_t))dlsym(icu, "unorm2_hasBoundaryBefore");
        span = (int32_t (*)(const void*, const uint16_t*, int32_t, int32_t*))dlsym(icu, "unorm2_spanQuickCheckYes");
        combining = (uint8_t (*)(int32_t))dlsym(icu, "u_getCombiningClass");
        value = (int32_t (*)(int32_t, int32_t))dlsym(icu, "u_getIntPropertyValue");
        binary = (int8_t (*)(int32_t, int32_t))dlsym(icu, "u_hasBinaryProperty");
        if (!instance || !normalize || !boundary || !span || !combining || !value || !binary) return false;
        int32_t status = 0;
        nfc = instance(&status);
        return nfc != nullptr;
    }
};

void units(const std::vector<uint16_t>& s) {
    for (uint16_t u : s) printf(" %04X", u);
}

int nfc() {
    std::string err;
    Window w;
    if (!w.open(&err)) {
        fprintf(stderr, "nfc: %s\n", err.c_str());
        return 2;
    }
    RealNfc real;
    if (!real.open()) {
        printf("ICU's own\tnot found\n");
        return 1;
    }
    const uint32_t status_at = kAt + 0x100, src = kAt + 0x1000, dest = kAt + 0x8000;
    constexpr uint32_t kRoom = 0x2000;  // units of each buffer
    int32_t* status_cell = reinterpret_cast<int32_t*>(w.host(status_at));

    Tally instance("unorm2_getNFCInstance answers an instance, and none past a failure");
    *status_cell = 0;
    const uint32_t n = w.call("_unorm2_getNFCInstance", {status_at});
    const int32_t after = *status_cell;
    *status_cell = 15;
    const uint32_t refused = w.call("_unorm2_getNFCInstance", {status_at});
    int32_t real_failed = 15;
    instance.count(n != 0 && after == 0 && refused == 0 && *status_cell == 15 && !real.instance(&real_failed) &&
                       real_failed == 15,
                   [&] { printf("instance %#x status %d, past a failure %#x", n, after, refused); });
    instance.print();

    // What the bridge said of a string, beside what ICU says when it is
    // handed the string as the bridge handed it before: a copy, its length
    // found, and a destination of `room` units, or none for no room.
    // Two answers are the same when the length, the status and the
    // destination up to the result's end and its terminator are. ICU works
    // in the destination itself where the string fits in it -- it writes a
    // character's decomposition and composes it back where it lies -- and
    // what it made on the way is left past the terminator: no part of its
    // answer, and not made by the bridge, whose result is made apart and
    // copied in. Where that is so is counted, and said.
    struct Normalized {
        int32_t length, status;
        std::vector<uint16_t> written;  // the destination after, `room` units and one more
        size_t answered() const {
            return std::min(written.size(), static_cast<size_t>(std::max(length, 0)) + 1);
        }
        bool operator==(const Normalized& o) const {
            const size_t n = answered();
            return length == o.length && status == o.status && n == o.answered() &&
                   std::equal(written.begin(), written.begin() + n, o.written.begin());
        }
        bool leftOver() const {
            for (size_t i = answered(); i < written.size(); ++i)
                if (written[i] != 0xEEEE) return true;
            return false;
        }
    };
    unsigned icu_left_over = 0, compared = 0;
    auto noteLeftOver = [&](const Normalized& r) {
        ++compared;
        icu_left_over += r.leftOver();
    };
    auto ours_normalize = [&](uint32_t inst, const std::vector<uint16_t>& s, int32_t len, int32_t room,
                              int32_t status, bool with_dest) {
        memcpy(w.host(src), s.data(), s.size() * 2);
        w.memory.write<uint16_t>(src + 2u * static_cast<uint32_t>(s.size()), 0);
        for (uint32_t i = 0; i < kRoom; ++i) w.memory.write<uint16_t>(dest + 2 * i, 0xEEEE);
        *status_cell = status;
        Normalized r;
        r.length = static_cast<int32_t>(w.call("_unorm2_normalize", {inst, s.empty() && len == 0 ? 0 : src,
                                                                    static_cast<uint32_t>(len), with_dest ? dest : 0,
                                                                    static_cast<uint32_t>(room), status_at}));
        r.status = *status_cell;
        const uint16_t* d = reinterpret_cast<const uint16_t*>(w.host(dest));
        r.written.assign(d, d + std::min<int32_t>(std::max(room, 0) + 1, kRoom));
        return r;
    };
    auto real_normalize = [&](const std::vector<uint16_t>& s, int32_t room, int32_t status) {
        std::vector<uint16_t> copy(s);
        copy.push_back(0);
        std::vector<uint16_t> d(kRoom, 0xEEEE);
        Normalized r;
        r.status = status;
        r.length = real.normalize(real.nfc, copy.data(), static_cast<int32_t>(s.size()), room ? d.data() : nullptr,
                                  room, &r.status);
        r.written.assign(d.begin(), d.begin() + std::min<int32_t>(std::max(room, 0) + 1, kRoom));
        return r;
    };
    auto ours_span = [&](const std::vector<uint16_t>& s, int32_t status, int32_t* status_out) {
        memcpy(w.host(src), s.data(), s.size() * 2);
        *status_cell = status;
        const int32_t r = static_cast<int32_t>(
            w.call("_unorm2_spanQuickCheckYes", {n, s.empty() ? 0 : src, static_cast<uint32_t>(s.size()), status_at}));
        *status_out = *status_cell;
        return r;
    };
    auto real_span = [&](const std::vector<uint16_t>& s, int32_t status, int32_t* status_out) {
        std::vector<uint16_t> copy(s);
        copy.push_back(0);
        *status_out = status;
        return real.span(real.nfc, copy.data(), static_cast<int32_t>(s.size()), status_out);
    };
    auto unitsOf = [](int32_t c) {
        std::vector<uint16_t> s;
        if (c < 0x10000) {
            s.push_back(static_cast<uint16_t>(c));
        } else {
            s.push_back(static_cast<uint16_t>(0xD7C0 + (c >> 10)));
            s.push_back(static_cast<uint16_t>(0xDC00 | (c & 0x3FF)));
        }
        return s;
    };

    // Every code point alone, lone surrogates among them, and the numbers
    // either side of the code points.
    Tally boundary("unorm2_hasBoundaryBefore, every code point and the numbers past them");
    Tally single("unorm2_normalize, every code point alone");
    Tally single_span("unorm2_spanQuickCheckYes, every code point alone");
    for (int32_t c = 0; c <= 0x10FFFF; ++c) {
        const bool ours = w.call("_unorm2_hasBoundaryBefore", {n, static_cast<uint32_t>(c)}) != 0;
        const bool icu = real.boundary(real.nfc, c) != 0;
        boundary.count(ours == icu, [&] { printf("U+%04X: ours %d, ICU's %d", c, ours, icu); });
        const std::vector<uint16_t> s = unitsOf(c);
        const Normalized o = ours_normalize(n, s, static_cast<int32_t>(s.size()), 8, 0, true);
        const Normalized r = real_normalize(s, 8, 0);
        single.count(o == r && !o.leftOver(),
                     [&] { printf("U+%04X: ours", c); units(o.written); printf(", ICU's"); units(r.written); });
        noteLeftOver(r);
        int32_t so = 0, sr = 0;
        const int32_t a = ours_span(s, 0, &so), b = real_span(s, 0, &sr);
        single_span.count(a == b && so == sr, [&] { printf("U+%04X: ours %d, ICU's %d", c, a, b); });
    }
    for (int64_t c : {-1ll, -2ll, -0x80000000ll, 0x110000ll, 0x7FFFFFFFll, 0x1000000ll}) {
        const bool ours = w.call("_unorm2_hasBoundaryBefore", {n, static_cast<uint32_t>(c)}) != 0;
        const bool icu = real.boundary(real.nfc, static_cast<int32_t>(c)) != 0;
        boundary.count(ours == icu, [&] { printf("%lld: ours %d, ICU's %d", (long long)c, ours, icu); });
    }
    boundary.print();
    single.print();
    single_span.print();

    // Strings made of what normalisation acts on: every character that is not
    // inert under one of the forms, beside letters that compose, Hangul's
    // jamo and syllables, kana and their voicing marks, the scripts that
    // reorder or join, emoji and their joiners, and lone surrogates.
    std::vector<int32_t> pool;
    for (int32_t c = 0; c <= 0x10FFFF; ++c) {
        if (c >= 0xD800 && c <= 0xDFFF) continue;
        if (real.value(c, 0x100E) != 1 || real.combining(c) != 0 || real.value(c, 0x100C) != 1 ||
            !real.binary(c, 39))
            pool.push_back(c);
    }
    const int32_t extra[] = {'a', 'e', 'o', 'A', 'x', ' ', 0x1100, 0x1161, 0x11A8, 0xAC00, 0xAC01, 0x3042, 0x304B,
                             0x3099, 0x309A, 0x0627, 0x0644, 0x05D0, 0x05B4, 0x0E01, 0x0E33, 0x0915, 0x093C, 0x094D,
                             0x1F600, 0x1F44D, 0x1F3FD, 0x200D, 0xFE0F, 0xD800, 0xDC00, 0xDBFF, 0x0300, 0x0301,
                             0x0323, 0x0345};
    Rng rng{0x2545F4914F6CDD1Dull};
    auto made = [&](size_t most) {
        std::vector<uint16_t> s;
        const size_t len = rng.next() % (most + 1);
        for (size_t i = 0; i < len; ++i) {
            const int32_t c = rng.next() % 3 == 0 ? extra[rng.next() % (sizeof extra / sizeof *extra)]
                                                  : pool[rng.next() % pool.size()];
            if (c >= 0xD800 && c <= 0xDFFF) s.push_back(static_cast<uint16_t>(c));
            else for (uint16_t u : unitsOf(c)) s.push_back(u);
        }
        return s;
    };
    Tally strings("unorm2_normalize, strings of what normalisation acts on");
    Tally spans("unorm2_spanQuickCheckYes, the same strings");
    constexpr int kStrings = 200000;
    for (int t = 0; t < kStrings; ++t) {
        const std::vector<uint16_t> s = made(t % 50 == 0 ? 400 : 12);
        const int32_t room = static_cast<int32_t>(s.size()) * 3 + 4;
        const Normalized o = ours_normalize(n, s, static_cast<int32_t>(s.size()), room, 0, true);
        const Normalized r = real_normalize(s, room, 0);
        strings.count(o == r && !o.leftOver(), [&] {
            printf("in"); units(s); printf(": ours %d/%d", o.length, o.status); units(o.written);
            printf(", ICU's %d/%d", r.length, r.status); units(r.written);
        });
        noteLeftOver(r);
        int32_t so = 0, sr = 0;
        const int32_t a = ours_span(s, 0, &so), b = real_span(s, 0, &sr);
        spans.count(a == b && so == sr, [&] { printf("in"); units(s); printf(": ours %d, ICU's %d", a, b); });
    }
    printf("...from a pool of\t%zu\n", pool.size());
    strings.print();
    spans.print();

    // The arguments ICU measures or refuses, given to both as the bridge used
    // to give them: destinations of every size around the result, none, a
    // status that is already a failure or a warning, a string the guest
    // terminated, and no string.
    Tally arguments("unorm2_normalize and unorm2_spanQuickCheckYes, argument by argument");
    unsigned overflows = 0, overflow_icu_wrote = 0;
    for (int t = 0; t < 4000; ++t) {
        const std::vector<uint16_t> s = made(8);
        int32_t probe_status = 0;
        const int32_t length = real_normalize(s, kRoom - 1, 0).length;
        (void)probe_status;
        for (int32_t room : {0, 1, length - 1, length, length + 1, length + 5}) {
            if (room < 0) continue;
            for (int32_t status : {0, -124, -127, 1, 15}) {
                const Normalized o = ours_normalize(n, s, static_cast<int32_t>(s.size()), room, status, room != 0);
                Normalized r = real_normalize(s, room, status);
                const bool overflow = r.status == 15 && status <= 0;
                if (overflow) {
                    ++overflows;
                    bool icu_wrote = false;
                    for (int32_t i = 0; i < room; ++i) icu_wrote |= r.written[i] != 0xEEEE;
                    overflow_icu_wrote += icu_wrote;
                    // Past an overflow the length and the status are compared,
                    // and that ours wrote nothing.
                    bool ours_wrote = false;
                    for (uint16_t u : o.written) ours_wrote |= u != 0xEEEE;
                    arguments.count(o.length == r.length && o.status == r.status && !ours_wrote, [&] {
                        printf("overflow of"); units(s); printf(" into %d: ours %d/%d, ICU's %d/%d", room, o.length,
                                                                o.status, r.length, r.status);
                    });
                    continue;
                }
                arguments.count(o == r && !o.leftOver(), [&] {
                    printf("in"); units(s); printf(" into %d, status %d: ours %d/%d", room, status, o.length, o.status);
                    units(o.written);
                    printf(", ICU's %d/%d", r.length, r.status);
                    units(r.written);
                });
                noteLeftOver(r);
            }
        }
        // Terminated by the guest: the same as its length.
        const Normalized terminated = ours_normalize(n, s, -1, kRoom - 1, 0, true);
        bool has_nul = false;
        for (uint16_t u : s) has_nul |= u == 0;
        if (!has_nul) {
            const Normalized r = real_normalize(s, kRoom - 1, 0);
            arguments.count(terminated == r && !terminated.leftOver(), [&] { printf("terminated"); units(s); });
            noteLeftOver(r);
        }
        int32_t so = 0, sr = 0;
        for (int32_t status : {-124, 1, 15}) {
            const int32_t a = ours_span(s, status, &so), b = real_span(s, status, &sr);
            arguments.count(a == b && so == sr, [&] { printf("span past status %d", status); });
        }
    }
    {
        // No string at all, and the wrong instance.
        const Normalized o = ours_normalize(n, {}, 0, 4, 0, true);
        const Normalized r = real_normalize({}, 4, 0);
        arguments.count(o == r, [&] { printf("no string: ours %d/%d, ICU's %d/%d", o.length, o.status, r.length, r.status); });
        const Normalized none = ours_normalize(n, {}, 0, 0, 0, false);
        const Normalized rnone = real_normalize({}, 0, 0);
        arguments.count(none == rnone, [&] { printf("no string, no room: ours %d/%d, ICU's %d/%d", none.length, none.status,
                                                    rnone.length, rnone.status); });
        const Normalized wrong = ours_normalize(0, {'a'}, 1, 4, 0, true);
        arguments.count(wrong.status == 1 && wrong.length == 0, [&] { printf("no instance: %d/%d", wrong.length, wrong.status); });
    }
    arguments.print();
    printf("...of them, overflows\t%u\n", overflows);
    printf("...of those, where ICU wrote part of its result\t%u\n", overflow_icu_wrote);
    printf("results compared in full\t%u\n", compared);
    printf("...of them, where ICU left what it made on the way past the terminator\t%u\n", icu_left_over);
    return 0;
}

}  // namespace ownanswers
