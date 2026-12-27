// Part of core/src/bridge/xml_bridge.mm: one call's arguments and answer, and the functions whose types say everything there is to do.

namespace ios32 {

namespace {

// The arguments of the call under way, in the order the function declares
// them, and its answer.
struct Call {
    XmlState& b;
    CpuState& cpu;
    ObjCBridge& objc;
    Interpreter& interpreter;
    Op* op = nullptr;
    const char* symbol = "";
    unsigned at = 0;
    std::vector<uint32_t> instead = {};  // arguments in place of the guest's: see `as`
    // Blocks for the guest to free, each with where its address was written, or
    // no place for the answer; and blocks of the guest's own to be freed. Both
    // are gone through when the call is over: see tradeBlocks.
    struct Given {
        uint32_t place, at, size;
    };
    std::vector<Given> given = {};
    std::vector<uint32_t> taken = {};

    GuestMemory& m() const { return b.memory(); }
    // Says that the call changes the structs it reads: each is written again
    // when it is over.
    void edit() { b.edits = true; }

    uint32_t word() {
        const unsigned i = at++;
        if (!instead.empty()) return i < instead.size() ? instead[i] : 0;
        if (i < 4) return cpu.r[i];
        const uint32_t from = cpu.sp() + 4 * (i - 4);
        return m().regionEnd(from) >= static_cast<uint64_t>(from) + 4 ? m().read<uint32_t>(from) : 0;
    }
    int integer() { return static_cast<int>(word()); }
    double number() {
        uint32_t half[2];
        half[0] = word();
        half[1] = word();
        double v;
        memcpy(&v, half, sizeof v);
        return v;
    }
    const xmlChar* text() { return b.textAt(word()); }
    const char* chars() { return reinterpret_cast<const char*>(text()); }
    // `n` bytes of the guest's at `guest`, or null where there are not as many.
    const char* bytes(uint32_t guest, int64_t n) const {
        if (!guest || n < 0 || m().regionEnd(guest) < guest + static_cast<uint64_t>(n)) return nullptr;
        return reinterpret_cast<const char*>(m().host(guest));
    }
    bool holds(uint32_t guest, uint32_t n) const {
        return guest && m().regionEnd(guest) >= static_cast<uint64_t>(guest) + n;
    }

    // A struct of the tree by the guest's address of it, read as it is now.
    void* linked(uint32_t kinds) {
        Slot* s = b.find(word(), kinds);
        if (!s) return nullptr;
        b.look(s->host);
        return s->host;
    }
    xmlNodePtr node() { return static_cast<xmlNodePtr>(linked(kAnyNode)); }
    // Where a namespace may stand for a node, as it does in a node set.
    xmlNodePtr nodeOrNs() { return static_cast<xmlNodePtr>(linked(kAnyNode | kNsOnly)); }
    xmlAttrPtr attr() { return static_cast<xmlAttrPtr>(linked(kAttrOnly)); }
    xmlNsPtr ns() { return static_cast<xmlNsPtr>(linked(kNsOnly)); }
    xmlDocPtr doc() { return static_cast<xmlDocPtr>(linked(kDocOnly)); }
    xmlDtdPtr dtd() { return static_cast<xmlDtdPtr>(linked(kDtdOnly)); }
    Handle* handle(What what) { return b.handleOf(word(), what); }

    void ret(uint32_t v) { cpu.r[0] = v; }
    void ret(int v) { cpu.r[0] = static_cast<uint32_t>(v); }
    void ret(double v) {
        uint32_t half[2];
        memcpy(half, &v, sizeof v);
        cpu.r[0] = half[0];
        cpu.r[1] = half[1];
    }
    void show(const void* host) { ret(b.guestOf(host)); }
    // A string the guest frees with xmlFree, which is its own free unless it has
    // said otherwise (xmlMemSetup): as the answer, or written at `place`.
    void give(const void* text, size_t n, uint32_t place = 0) {
        const uint32_t at = text ? b.guestText(text, n) : 0;
        if (at && b.ownAllocator()) given.push_back({place, at, static_cast<uint32_t>(n) + 1});
        if (place) m().write<uint32_t>(place, at);
        else ret(at);
    }
    void give(xmlChar* text, uint32_t place = 0) {
        give(text, text ? strlen(reinterpret_cast<const char*>(text)) : 0, place);
        if (text) xmlFree(text);
    }
    // A block that is the library's to free, which the guest may have made.
    void release(uint32_t block) {
        if (!block) return;
        if (b.ownAllocator() && (b.guests_blocks.erase(block) || !b.heap.blockSize(block))) taken.push_back(block);
        else b.heap.free(block);
    }
    // An object the guest holds by its address.
    Handle* hold(What what, void* host) {
        Handle* h = b.keep(what, host);
        ret(h ? h->guest : 0);
        return h;
    }
};

using Answer = void (*)(Call&);
struct Entry {
    const char* symbol;
    Answer answer;
    // A function of strings and numbers alone, for which nothing has to be
    // set up: no tree is read, no error raised, nothing called back.
    bool plain = false;
};

// ---- a function from its type
//
// Most of the text, reader and writer functions take an object, strings and
// numbers and answer a number or a string: what crosses, and which way a
// string is owned -- `xmlChar *` the caller frees, `const xmlChar *` it does
// not -- is all in the type. `is<fn>` is the whole answer for one of those.

template <class T>
struct Take {
    static_assert(std::is_enum_v<T>, "a type with nothing said about how it crosses");
    static T from(Call& c) { return static_cast<T>(c.integer()); }
};
template <>
struct Take<int> {
    static int from(Call& c) { return c.integer(); }
};
template <>
struct Take<unsigned> {
    static unsigned from(Call& c) { return c.word(); }
};
template <>
struct Take<unsigned char> {
    static unsigned char from(Call& c) { return static_cast<unsigned char>(c.word()); }
};
template <>
struct Take<unsigned long> {
    static unsigned long from(Call& c) { return c.word(); }
};
template <>
struct Take<double> {
    static double from(Call& c) { return c.number(); }
};
template <>
struct Take<const xmlChar*> {
    static const xmlChar* from(Call& c) { return c.text(); }
};
template <>
struct Take<const char*> {
    static const char* from(Call& c) { return c.chars(); }
};
template <What what, class T>
struct TakeHandle {
    static T from(Call& c) {
        Handle* h = c.handle(what);
        return h ? static_cast<T>(h->host) : nullptr;
    }
};
template <>
struct Take<xmlTextReaderPtr> : TakeHandle<What::Reader, xmlTextReaderPtr> {};
template <>
struct Take<xmlTextWriterPtr> : TakeHandle<What::Writer, xmlTextWriterPtr> {};
template <>
struct Take<xmlTextReaderLocatorPtr> : TakeHandle<What::Locator, xmlTextReaderLocatorPtr> {};
template <>
struct Take<xmlRegexpPtr> : TakeHandle<What::Regexp, xmlRegexpPtr> {};
template <>
struct Take<xmlSchemaValidCtxtPtr> : TakeHandle<What::SchemaValid, xmlSchemaValidCtxtPtr> {};

template <class R>
void answerWith(Call& c, R v) {
    if constexpr (std::is_same_v<R, double> || std::is_same_v<R, float>) {
        c.ret(static_cast<double>(v));
    } else if constexpr (std::is_same_v<R, xmlChar*>) {
        c.give(v);
    } else if constexpr (std::is_same_v<R, const xmlChar*> || std::is_same_v<R, const char*>) {
        // The object's own, if there is one: the first argument. The lending
        // is by the call's place in the table, which `slot` is.
        c.ret(c.b.lend(c.b.handles.count(c.cpu.r[0]) ? c.b.handles[c.cpu.r[0]].get() : nullptr, c.op ? c.op->entry : 0,
                       reinterpret_cast<const xmlChar*>(v)));
    } else {
        static_assert(std::is_integral_v<R> || std::is_enum_v<R>, "a type with nothing said about how it crosses");
        c.ret(static_cast<uint32_t>(v));
    }
}

template <auto fn, class F = decltype(fn)>
struct Is;
template <auto fn, class R, class... A>
struct Is<fn, R (*)(A...)> {
    using Arguments = std::tuple<A...>;
    static void answer(Call& c) {
        // Braces, which evaluate in order.
        std::tuple<A...> args{Take<A>::from(c)...};
        if constexpr (std::is_void_v<R>) std::apply(fn, args);
        else answerWith<R>(c, std::apply(fn, args));
    }
};
template <auto fn>
constexpr Answer is = &Is<fn>::answer;

}  // namespace

}  // namespace ios32
