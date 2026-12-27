// Part of core/src/bridge/xml_bridge.mm: buffers, output and the ways a document is written out.

namespace ios32 {

namespace {

// ---- xmlBuffer
//
// The one struct of libxml2's that callers read as a matter of course --
// `buffer->content` is the documented way to have a node's text -- and one
// that is only bytes, so it is not mirrored but made in guest memory, and
// grows there as libxml2 grows it. What the host writes is written into a
// buffer of its own and added.
//
// The struct behind an output buffer (xmlBuf, since 2.9) begins the same way
// on purpose, for programs compiled before it, and has its two counts again
// after them.
constexpr uint32_t kContent = 0, kUse = 4, kSize = 8, kScheme = 12, kContentIO = 16, kUseAgain = 20, kSizeAgain = 24;
constexpr uint32_t kBufSize = 36;

uint32_t XmlState::newBuffer(uint32_t size) {
    const uint32_t at = heap.alloc(kBufferSize);
    if (!at) return 0;
    GuestMemory& m = memory();
    const uint32_t content = size ? heap.alloc(size) : 0;
    if (content) m.write<uint8_t>(content, 0);
    const uint32_t scheme = m.read<uint32_t>(thread().cells + kBufferScheme);
    const uint32_t words[kBufferSize / 4] = {content, 0, content ? size : 0, scheme, 0};
    memcpy(m.host(at), words, sizeof words);
    return at;
}

// Room for `size` bytes in all. What the struct says of its size is what
// libxml2 makes it; the block behind it is larger where that would have it
// copied for every few bytes that are added.
bool bufferResize(XmlState& b, uint32_t at, uint32_t size) {
    GuestMemory& m = b.memory();
    const uint32_t content = m.read<uint32_t>(at + kContent), use = m.read<uint32_t>(at + kUse);
    const uint32_t had = m.read<uint32_t>(at + kSize), scheme = m.read<uint32_t>(at + kScheme);
    if (scheme == XML_BUFFER_ALLOC_IMMUTABLE) return false;
    if (size < had) return true;
    uint32_t now = size + 10;
    const bool hybrid = scheme == XML_BUFFER_ALLOC_HYBRID;
    if (hybrid && use < 4096) now = size;
    if (scheme == XML_BUFFER_ALLOC_DOUBLEIT || scheme == XML_BUFFER_ALLOC_IO || (hybrid && use >= 4096))
        for (now = had ? had : size + 10; now < size;) {
            if (now > UINT32_MAX / 2) return false;
            now *= 2;
        }
    // Moved to the front of its block, where a buffer that is read from has
    // left a gap.
    const uint32_t base = m.read<uint32_t>(at + kContentIO);
    if (scheme == XML_BUFFER_ALLOC_IO && base && content > base) {
        memmove(m.host(base), m.host(content), use);
        m.write<uint32_t>(at + kContent, base);
        m.write<uint32_t>(at + kSize, now);
        m.write<uint8_t>(base + use, 0);
        return bufferResize(b, at, size);
    }
    uint32_t block = content;
    if (!content || b.heap.blockSize(content) < now) {
        const uint32_t room = std::max<uint32_t>(now, content ? now + now / 2 : now);
        block = content ? b.heap.realloc(content, room) : b.heap.alloc(room);
        if (!block) return false;
        if (!content) m.write<uint8_t>(block, 0);
    }
    m.write<uint32_t>(at + kContent, block);
    m.write<uint32_t>(at + kSize, now);
    if (base) m.write<uint32_t>(at + kContentIO, block);
    return true;
}

bool XmlState::bufferAdd(uint32_t at, const void* bytes, size_t n) {
    GuestMemory& m = memory();
    if (!at || m.regionEnd(at) < static_cast<uint64_t>(at) + kBufferSize) return false;
    if (m.read<uint32_t>(at + kScheme) == XML_BUFFER_ALLOC_IMMUTABLE) return false;
    if (!n) return true;
    const uint32_t use = m.read<uint32_t>(at + kUse), need = use + static_cast<uint32_t>(n) + 2;
    if (need > m.read<uint32_t>(at + kSize)) {
        const std::string copy(static_cast<const char*>(bytes), n);  // it may be the buffer's own
        if (!bufferResize(*this, at, need)) return false;
        memcpy(m.host(m.read<uint32_t>(at + kContent) + use), copy.data(), n);
    } else {
        memmove(m.host(m.read<uint32_t>(at + kContent) + use), bytes, n);
    }
    m.write<uint32_t>(at + kUse, use + static_cast<uint32_t>(n));
    m.write<uint8_t>(m.read<uint32_t>(at + kContent) + use + static_cast<uint32_t>(n), 0);
    return true;
}

// The bytes a guest's buffer holds, or null where it is not one.
const xmlChar* bufferBytes(Call& c, uint32_t at, uint32_t& n) {
    n = 0;
    if (!c.holds(at, kBufferSize)) return nullptr;
    const uint32_t content = c.m().read<uint32_t>(at + kContent), use = c.m().read<uint32_t>(at + kUse);
    if (!content || !c.bytes(content, use)) return nullptr;
    n = use;
    return c.m().host(content);
}

// Takes `n` bytes off the front.
void bufferShrink(Call& c, uint32_t at, uint32_t n) {
    GuestMemory& m = c.m();
    const uint32_t content = m.read<uint32_t>(at + kContent), use = m.read<uint32_t>(at + kUse);
    const uint32_t scheme = m.read<uint32_t>(at + kScheme);
    m.write<uint32_t>(at + kUse, use - n);
    if (scheme == XML_BUFFER_ALLOC_IMMUTABLE ||
        (scheme == XML_BUFFER_ALLOC_IO && m.read<uint32_t>(at + kContentIO))) {
        m.write<uint32_t>(at + kContent, content + n);
        m.write<uint32_t>(at + kSize, m.read<uint32_t>(at + kSize) - n);
        return;
    }
    memmove(m.host(content), m.host(content + n), use - n);
    if (m.read<uint32_t>(at + kSize)) m.write<uint8_t>(content + use - n, 0);
}

// What a function of the host's writes into an xmlBuffer, added to the
// guest's. Answers how many bytes there were, or -1.
template <class F>
int intoBuffer(Call& c, uint32_t buffer, F&& f) {
    xmlBufferPtr mine = xmlBufferCreate();
    if (!mine) return -1;
    xmlBufferSetAllocationScheme(mine, XML_BUFFER_ALLOC_DOUBLEIT);
    f(mine);
    const int n = xmlBufferLength(mine);
    const bool ok = c.b.bufferAdd(buffer, xmlBufferContent(mine), static_cast<size_t>(n));
    xmlBufferFree(mine);
    return ok ? n : -1;
}

// The same into an output buffer's, which says twice how much it holds.
template <class F>
int intoBuf(Call& c, uint32_t at, F&& f) {
    const int n = intoBuffer(c, at, f);
    c.m().write<uint32_t>(at + kUseAgain, c.m().read<uint32_t>(at + kUse));
    c.m().write<uint32_t>(at + kSizeAgain, c.m().read<uint32_t>(at + kSize));
    return n;
}

// ---- onto one of the guest's streams

// `f` with a FILE of the host's that is the guest's stream. The standard ones
// go to the log, so what is written to one of those is collected first.
template <class F>
int onStream(Call& c, uint32_t handle, F&& f) {
    if (FILE* file = c.b.stream ? c.b.stream(handle) : nullptr) return f(file);
    std::string text;
    FILE* file = funopen(&text, nullptr, [](void* to, const char* bytes, int n) {
        static_cast<std::string*>(to)->append(bytes, static_cast<size_t>(n));
        return n;
    }, nullptr, nullptr);
    if (!file) return -1;
    const int rc = f(file);
    fclose(file);
    c.b.write(handle, text);
    return rc;
}

// ---- xmlOutputBuffer
//
// A struct of the guest's in front of one of the host's: the callbacks are
// words in it that a guest may set by hand, and what is waiting to be written
// is where its `buffer` says. One with nothing behind it (xmlAllocOutputBuffer)
// only collects, which is done in the guest's buffer directly: every call is
// followed by a flush of the host's into it.

int putToGuest(void* p, const char* bytes, int n) {
    Home home;
    auto* io = static_cast<GuestIo*>(p);
    XmlState& b = *io->bridge;
    if (n < 0) return -1;
    // What an output still held when the session ended goes nowhere. Refused,
    // it would be an error libxml2 prints.
    if (b.ended) return n;
    // With nothing in it too: a flush says so to the program's function.
    if (io->move) {
        const uint32_t at = t_op ? b.guestText(bytes, static_cast<size_t>(n)) : 0;
        if (!at) return -1;
        uint32_t got = 0;
        const bool ok = b.enter(io->move, {io->context, at, static_cast<uint32_t>(n)}, &got);
        if (b.ended) return n;
        b.heap.free(at);
        return ok ? static_cast<int>(got) : -1;
    }
    if (io->stream) {
        b.write(io->context, std::string(bytes, static_cast<size_t>(n)));
        return n;
    }
    if (!b.bufferAdd(io->buffer, bytes, static_cast<size_t>(n))) return -1;
    if (io->shape) {
        GuestMemory& m = b.memory();
        m.write<uint32_t>(io->buffer + kUseAgain, m.read<uint32_t>(io->buffer + kUse));
        m.write<uint32_t>(io->buffer + kSizeAgain, m.read<uint32_t>(io->buffer + kSize));
    }
    return n;
}

xmlOutputBufferPtr outputTo(GuestIo* io, xmlCharEncodingHandlerPtr encoder) {
    return xmlOutputBufferCreateIO(putToGuest, closeGuest, io, encoder);
}
std::unique_ptr<GuestIo> toBuffer(Call& c, uint32_t buffer) {
    auto io = std::make_unique<GuestIo>();
    io->bridge = &c.b;
    io->buffer = buffer;
    return io;
}

uint32_t newBuf(Call& c) {
    const uint32_t at = c.b.heap.alloc(kBufSize), content = c.b.heap.alloc(4096);
    if (!at || !content) return 0;
    c.m().write<uint8_t>(content, 0);
    const uint32_t words[kBufSize / 4] = {content, 0, 4096, XML_BUFFER_ALLOC_DOUBLEIT, 0, 0, 4096, 0, 0};
    memcpy(c.m().host(at), words, sizeof words);
    return at;
}
void freeBuf(XmlState& b, uint32_t at) {
    if (!at) return;
    if (const uint32_t content = b.memory().read<uint32_t>(at)) b.heap.free(content);
    b.heap.free(at);
}

// The struct for the host's `out`, which is `io`'s where the callbacks are.
Handle* newOutput(Call& c, xmlOutputBufferPtr out, std::unique_ptr<GuestIo> io, uint32_t encoder) {
    Handle* h = out ? c.b.keep(What::Output, out, kOutputSize) : nullptr;
    if (!h) return nullptr;
    GuestMemory& m = c.m();
    const uint32_t words[kOutputSize / 4] = {io ? io->context : 0, io ? io->move : 0, io ? io->close : 0, encoder,
                                             newBuf(c), encoder ? newBuf(c) : 0, 0, 0};
    memcpy(m.host(h->guest), words, sizeof words);
    h->io = std::move(io);
    return h;
}

Handle* output(Call& c) {
    Handle* h = c.b.handleOf(c.word(), What::Output);
    // The callbacks as the struct has them now.
    if (h && h->io) {
        const uint32_t* w = reinterpret_cast<const uint32_t*>(c.m().host(h->guest));
        if (h->io->collects && w[1]) h->io->collects = false;
        if (!h->io->buffer || h->io->shape) {
            h->io->context = w[0];
            h->io->move = w[1];
            h->io->close = w[2];
        }
    }
    return h;
}

void showOutput(Call& c, Handle* h) {
    if (c.b.ended) return;
    auto* out = static_cast<xmlOutputBufferPtr>(h->host);
    GuestMemory& m = c.m();
    if (h->io && h->io->collects) {
        xmlOutputBufferFlush(out);
    } else if (const uint32_t at = m.read<uint32_t>(h->guest + 16)) {
        // What is waiting: rewritten whole, and never more than libxml2 keeps
        // before it writes.
        m.write<uint32_t>(at + kUse, 0);
        c.b.bufferAdd(at, xmlOutputBufferGetContent(out), xmlOutputBufferGetSize(out));
        if (!xmlOutputBufferGetSize(out)) m.write<uint8_t>(m.read<uint32_t>(at), 0);
        m.write<uint32_t>(at + kUseAgain, m.read<uint32_t>(at + kUse));
        m.write<uint32_t>(at + kSizeAgain, m.read<uint32_t>(at + kSize));
        m.write<int32_t>(h->guest + 24, out->written);
    }
    m.write<int32_t>(h->guest + 28, out->error);
}

void dropOutput(XmlState& b, Handle* h) {
    if (b.ended) return;
    for (uint32_t at : {b.memory().read<uint32_t>(h->guest + 16), b.memory().read<uint32_t>(h->guest + 20)}) freeBuf(b, at);
    b.drop(h);
}

template <class F>
void onOutput(Call& c, Handle* h, F&& f) {
    auto* out = static_cast<xmlOutputBufferPtr>(h->host);
    f(out);
    showOutput(c, h);
}

// What a function that writes a node or a document reads of it.
void readWritten(Call& c, xmlDocPtr doc, xmlNodePtr n) {
    if (doc) {
        c.b.look(doc->children);
        c.b.look(doc->intSubset);
    }
    c.b.pullTree(n);
}

// (doc, &text, &size, ...): the text is the guest's to free.
template <class F>
void toMemory(Call& c, F&& f) {
    xmlDocPtr doc = c.doc();
    const uint32_t text_at = c.word(), size_at = c.word();
    if (!c.holds(text_at, 4) || !c.holds(size_at, 4)) return;
    c.b.pullDoc(doc);
    xmlChar* text = nullptr;
    int size = 0;
    f(doc, &text, &size);
    if (c.b.ended) return;
    c.give(text, static_cast<size_t>(size), text_at);
    c.m().write<int32_t>(size_at, size);
    if (text) xmlFree(text);
}

template <class F>
void toFile(Call& c, F&& f) {
    const char* name = c.chars();
    const std::string path = hostPath(name);
    xmlDocPtr doc = c.doc();
    c.b.pullDoc(doc);
    c.b.touch(c.b.slotOf(doc));  // it is told how its file is compressed
    c.ret(f(name ? path.c_str() : nullptr, doc));
}

void addTo(Call& c, uint32_t at, const char* bytes, int64_t n) {
    // libxml2's own answers for what cannot be added, and for nothing.
    if (!at || !bytes || !c.holds(at, kBufferSize)) return c.ret(-1);
    c.ret(c.b.bufferAdd(at, bytes, static_cast<size_t>(n)) ? 0 : static_cast<int>(XML_ERR_NO_MEMORY));
}

void quoted(Call& c, uint32_t at, const char* s) {
    if (!s || !c.holds(at, kBufferSize)) return;
    auto add = [&](const char* t, size_t n) { c.b.bufferAdd(at, t, n); };
    if (strchr(s, '"') && strchr(s, '\'')) {
        add("\"", 1);
        for (const char* p = s; *p; ++p)
            if (*p == '"') add("&quot;", 6);
            else add(p, 1);
        add("\"", 1);
        return;
    }
    const char* q = strchr(s, '"') ? "'" : "\"";
    add(q, 1);
    add(s, strlen(s));
    add(q, 1);
}

// ---- xmlSave

Handle* newSave(Call& c, xmlSaveCtxtPtr save, std::unique_ptr<GuestIo> io) {
    Handle* h = c.hold(What::Save, save);
    if (h) h->io = std::move(io);
    return h;
}

// The program's function that escapes text for the context a call saves by.
thread_local uint32_t t_escape = 0;
struct Escaping {
    const uint32_t was = t_escape;
    explicit Escaping(const Handle* h) { t_escape = h ? h->escape : 0; }
    ~Escaping() { t_escape = was; }
};

const Entry kOutputEntries[] = {
    // ---- xmlBuffer
    {"_xmlBufferCreate", [](Call& c) {
         c.ret(c.b.newBuffer(c.m().read<uint32_t>(c.op->t.cells + kBufferDefaultSize)));
     }},
    {"_xmlBufferCreateSize", [](Call& c) {
         const uint32_t n = c.word();
         c.ret(n < UINT32_MAX - 2 ? c.b.newBuffer(n ? n + 1 : 0) : 0);
     }},
    {"_xmlBufferCreateStatic", [](Call& c) {
         const uint32_t bytes = c.word(), n = c.word();
         if (!bytes) return c.ret(0);
         const uint32_t at = c.b.newBuffer(0);
         if (at) {
             const uint32_t words[kBufferSize / 4] = {bytes, n, n, XML_BUFFER_ALLOC_IMMUTABLE, 0};
             memcpy(c.m().host(at), words, sizeof words);
         }
         c.ret(at);
     }},
    {"_xmlBufferFree", [](Call& c) {
         const uint32_t at = c.word();
         if (!c.holds(at, kBufferSize)) return;
         const uint32_t content = c.m().read<uint32_t>(at + kContent), base = c.m().read<uint32_t>(at + kContentIO);
         const uint32_t scheme = c.m().read<uint32_t>(at + kScheme);
         if (scheme == XML_BUFFER_ALLOC_IO && base) c.b.heap.free(base);
         else if (scheme != XML_BUFFER_ALLOC_IMMUTABLE) c.release(content);
         c.b.heap.free(at);
     }},
    {"_xmlBufferContent", [](Call& c) {
         const uint32_t at = c.word();
         c.ret(c.holds(at, kBufferSize) ? c.m().read<uint32_t>(at + kContent) : 0);
     }},
    {"_xmlBufferLength", [](Call& c) {
         const uint32_t at = c.word();
         c.ret(c.holds(at, kBufferSize) ? c.m().read<uint32_t>(at + kUse) : 0);
     }},
    {"_xmlBufferAdd", [](Call& c) {
         const uint32_t at = c.word(), text = c.word();
         const int n = c.integer();
         if (!n && text && c.holds(at, kBufferSize)) return c.ret(0);
         const xmlChar* s = n < 0 ? c.b.textAt(text) : nullptr;
         if (n < -1) return c.ret(-1);
         if (n < 0) addTo(c, at, reinterpret_cast<const char*>(s), s ? xmlStrlen(s) : 0);
         else addTo(c, at, c.bytes(text, n), n);
     }},
    {"_xmlBufferCat", [](Call& c) {
         const uint32_t at = c.word();
         const char* s = c.chars();
         addTo(c, at, s, s ? static_cast<int64_t>(strlen(s)) : 0);
     }},
    {"_xmlBufferCCat", [](Call& c) {
         const uint32_t at = c.word();
         const char* s = c.chars();
         addTo(c, at, s, s ? static_cast<int64_t>(strlen(s)) : 0);
     }},
    {"_xmlBufferAddHead", [](Call& c) {
         const uint32_t at = c.word(), text = c.word();
         int n = c.integer();
         const xmlChar* s = c.b.textAt(text);
         if (n < 0) n = s ? xmlStrlen(s) : -1;
         uint32_t have = 0;
         const xmlChar* now = bufferBytes(c, at, have);
         const char* add = c.bytes(text, n);
         if (!c.holds(at, kBufferSize) || !add || c.m().read<uint32_t>(at + kScheme) == XML_BUFFER_ALLOC_IMMUTABLE)
             return c.ret(-1);
         const std::string rest = now ? std::string(reinterpret_cast<const char*>(now), have) : std::string();
         const std::string front(add, static_cast<size_t>(n));
         c.m().write<uint32_t>(at + kUse, 0);
         const std::string all = front + rest;
         addTo(c, at, all.data(), static_cast<int64_t>(all.size()));
     }},
    {"_xmlBufferWriteCHAR", [](Call& c) {
         const uint32_t at = c.word();
         if (const char* s = c.chars()) c.b.bufferAdd(at, s, strlen(s));
     }},
    {"_xmlBufferWriteChar", [](Call& c) {
         const uint32_t at = c.word();
         if (const char* s = c.chars()) c.b.bufferAdd(at, s, strlen(s));
     }},
    {"_xmlBufferWriteQuotedString", [](Call& c) {
         const uint32_t at = c.word();
         quoted(c, at, c.chars());
     }},
    {"_xmlBufferEmpty", [](Call& c) {
         const uint32_t at = c.word();
         if (!c.holds(at, kBufferSize) || !c.m().read<uint32_t>(at + kContent)) return;
         GuestMemory& m = c.m();
         m.write<uint32_t>(at + kUse, 0);
         const uint32_t base = m.read<uint32_t>(at + kContentIO), content = m.read<uint32_t>(at + kContent);
         if (m.read<uint32_t>(at + kScheme) == XML_BUFFER_ALLOC_IMMUTABLE) {
             m.write<uint32_t>(at + kContent, c.b.lendStatic(BAD_CAST ""));
         } else if (m.read<uint32_t>(at + kScheme) == XML_BUFFER_ALLOC_IO && base) {
             m.write<uint32_t>(at + kSize, m.read<uint32_t>(at + kSize) + (content - base));
             m.write<uint32_t>(at + kContent, base);
             m.write<uint8_t>(base, 0);
         } else {
             m.write<uint8_t>(content, 0);
         }
     }},
    {"_xmlBufferShrink", [](Call& c) {
         const uint32_t at = c.word(), n = c.word();
         if (!c.holds(at, kBufferSize)) return c.ret(-1);
         if (!n) return c.ret(0);
         if (n > c.m().read<uint32_t>(at + kUse)) return c.ret(-1);
         bufferShrink(c, at, n);
         c.ret(n);
     }},
    {"_xmlBufferResize", [](Call& c) {
         const uint32_t at = c.word();
         c.ret(c.holds(at, kBufferSize) && bufferResize(c.b, at, c.word()) ? 1 : 0);
     }},
    {"_xmlBufferGrow", [](Call& c) {
         const uint32_t at = c.word(), n = c.word();
         if (!c.holds(at, kBufferSize)) return c.ret(-1);
         GuestMemory& m = c.m();
         if (m.read<uint32_t>(at + kScheme) == XML_BUFFER_ALLOC_IMMUTABLE) return c.ret(0);
         const uint32_t use = m.read<uint32_t>(at + kUse), size = m.read<uint32_t>(at + kSize);
         if (n < size - use) return c.ret(0);
         const uint32_t now = size > n ? size * 2 : use + n + 100;
         const uint32_t content = m.read<uint32_t>(at + kContent);
         const uint32_t block = content ? c.b.heap.realloc(content, now) : c.b.heap.alloc(now);
         if (!block) return c.ret(-1);
         m.write<uint32_t>(at + kContent, block);
         m.write<uint32_t>(at + kSize, now);
         c.ret(now - use);
     }},
    {"_xmlBufferDetach", [](Call& c) {
         const uint32_t at = c.word();
         if (!c.holds(at, kBufferSize) || c.m().read<uint32_t>(at + kScheme) == XML_BUFFER_ALLOC_IMMUTABLE)
             return c.ret(0);
         const uint32_t content = c.m().read<uint32_t>(at + kContent), size = c.m().read<uint32_t>(at + kSize);
         c.ret(content);
         if (c.b.ownAllocator() && c.b.heap.blockSize(content)) c.given.push_back({0, content, size});
         for (uint32_t w : {kContent, kUse, kSize}) c.m().write<uint32_t>(at + w, 0);
     }},
    {"_xmlBufferSetAllocationScheme", [](Call& c) {
         const uint32_t at = c.word(), scheme = c.word();
         if (!c.holds(at, kBufferSize)) return;
         const uint32_t now = c.m().read<uint32_t>(at + kScheme);
         if (now == XML_BUFFER_ALLOC_IMMUTABLE || now == XML_BUFFER_ALLOC_IO) return;
         if (scheme == XML_BUFFER_ALLOC_DOUBLEIT || scheme == XML_BUFFER_ALLOC_EXACT ||
             scheme == XML_BUFFER_ALLOC_HYBRID || scheme == XML_BUFFER_ALLOC_IMMUTABLE)
             c.m().write<uint32_t>(at + kScheme, scheme);
     }},
    {"_xmlSetBufferAllocationScheme", [](Call& c) {
         xmlSetBufferAllocationScheme(static_cast<xmlBufferAllocationScheme>(c.word()));
     }},
    {"_xmlGetBufferAllocationScheme", [](Call& c) { c.ret(static_cast<uint32_t>(xmlGetBufferAllocationScheme())); }},
    {"_xmlBufferDump", [](Call& c) {
         const uint32_t handle = c.word(), at = c.word();
         uint32_t n = 0;
         const xmlChar* bytes = bufferBytes(c, at, n);
         if (!bytes) return c.ret(0);
         c.ret(onStream(c, handle, [&](FILE* f) { return static_cast<int>(fwrite(bytes, 1, n, f)); }));
     }},
    // An output buffer's, which has the same beginning.
    {"_xmlBufContent", [](Call& c) {
         const uint32_t at = c.word();
         c.ret(c.holds(at, kBufSize) ? c.m().read<uint32_t>(at + kContent) : 0);
     }},
    {"_xmlBufUse", [](Call& c) {
         const uint32_t at = c.word();
         c.ret(c.holds(at, kBufSize) ? c.m().read<uint32_t>(at + kUse) : 0);
     }},
    {"_xmlBufEnd", [](Call& c) {
         const uint32_t at = c.word();
         c.ret(c.holds(at, kBufSize) ? c.m().read<uint32_t>(at + kContent) + c.m().read<uint32_t>(at + kUse) : 0);
     }},

    // ---- into an xmlBuffer
    {"_xmlNodeDump", [](Call& c) {
         const uint32_t buffer = c.word();
         xmlDocPtr doc = c.doc();
         xmlNodePtr n = c.nodeOrNs();
         const int level = c.integer(), format = c.integer();
         if (!c.holds(buffer, kBufferSize) || !n) return c.ret(-1);
         readWritten(c, doc, n);
         c.ret(intoBuffer(c, buffer, [&](xmlBufferPtr to) { xmlNodeDump(to, doc, n, level, format); }));
     }},
    {"_htmlNodeDump", [](Call& c) {
         const uint32_t buffer = c.word();
         xmlDocPtr doc = c.doc();
         xmlNodePtr n = c.node();
         if (!c.holds(buffer, kBufferSize) || !n) return c.ret(-1);
         readWritten(c, doc, n);
         c.ret(intoBuffer(c, buffer, [&](xmlBufferPtr to) { htmlNodeDump(to, doc, n); }));
     }},
    {"_xmlNodeBufGetContent", [](Call& c) {
         const uint32_t buffer = c.word();
         xmlNodePtr n = c.nodeOrNs();
         if (!c.holds(buffer, kBufferSize) || !n) return c.ret(-1);
         c.b.pullTree(n);
         int rc = -1;
         const int wrote = intoBuffer(c, buffer, [&](xmlBufferPtr to) { rc = xmlNodeBufGetContent(to, n); });
         c.ret(wrote < 0 ? -1 : rc);
     }},
    {"_xmlAttrSerializeTxtContent", [](Call& c) {
         const uint32_t buffer = c.word();
         xmlDocPtr doc = c.doc();
         xmlAttrPtr a = c.attr();
         const xmlChar* text = c.text();
         intoBuffer(c, buffer, [&](xmlBufferPtr to) { xmlAttrSerializeTxtContent(to, doc, a, text); });
     }},
    {"_xmlDumpEntityDecl", [](Call& c) {
         const uint32_t buffer = c.word();
         auto* e = static_cast<xmlEntityPtr>(c.linked(kEntityOnly));
         intoBuffer(c, buffer, [&](xmlBufferPtr to) { xmlDumpEntityDecl(to, e); });
     }},

    // ---- into memory
    {"_xmlDocDumpMemory", [](Call& c) { toMemory(c, xmlDocDumpMemory); }},
    {"_xmlDocDumpFormatMemory", [](Call& c) {
         toMemory(c, [&](xmlDocPtr d, xmlChar** t, int* n) { xmlDocDumpFormatMemory(d, t, n, c.integer()); });
     }},
    {"_xmlDocDumpMemoryEnc", [](Call& c) {
         toMemory(c, [&](xmlDocPtr d, xmlChar** t, int* n) { xmlDocDumpMemoryEnc(d, t, n, c.chars()); });
     }},
    {"_xmlDocDumpFormatMemoryEnc", [](Call& c) {
         toMemory(c, [&](xmlDocPtr d, xmlChar** t, int* n) {
             const char* encoding = c.chars();
             xmlDocDumpFormatMemoryEnc(d, t, n, encoding, c.integer());
         });
     }},
    {"_htmlDocDumpMemory", [](Call& c) { toMemory(c, htmlDocDumpMemory); }},
    {"_htmlDocDumpMemoryFormat", [](Call& c) {
         toMemory(c, [&](xmlDocPtr d, xmlChar** t, int* n) { htmlDocDumpMemoryFormat(d, t, n, c.integer()); });
     }},

    // ---- into a file
    {"_xmlSaveFile", [](Call& c) { toFile(c, xmlSaveFile); }},
    {"_xmlSaveFormatFile", [](Call& c) {
         toFile(c, [&](const char* name, xmlDocPtr d) { return xmlSaveFormatFile(name, d, c.integer()); });
     }},
    {"_xmlSaveFileEnc", [](Call& c) {
         toFile(c, [&](const char* name, xmlDocPtr d) { return xmlSaveFileEnc(name, d, c.chars()); });
     }},
    {"_xmlSaveFormatFileEnc", [](Call& c) {
         toFile(c, [&](const char* name, xmlDocPtr d) {
             const char* encoding = c.chars();
             return xmlSaveFormatFileEnc(name, d, encoding, c.integer());
         });
     }},
    {"_htmlSaveFile", [](Call& c) { toFile(c, htmlSaveFile); }},
    {"_htmlSaveFileEnc", [](Call& c) {
         toFile(c, [&](const char* name, xmlDocPtr d) { return htmlSaveFileEnc(name, d, c.chars()); });
     }},
    {"_htmlSaveFileFormat", [](Call& c) {
         toFile(c, [&](const char* name, xmlDocPtr d) {
             const char* encoding = c.chars();
             return htmlSaveFileFormat(name, d, encoding, c.integer());
         });
     }},
    {"_xmlDocDump", [](Call& c) {
         const uint32_t handle = c.word();
         xmlDocPtr doc = c.doc();
         c.b.pullDoc(doc);
         c.ret(onStream(c, handle, [&](FILE* f) { return xmlDocDump(f, doc); }));
     }},
    {"_xmlDocFormatDump", [](Call& c) {
         const uint32_t handle = c.word();
         xmlDocPtr doc = c.doc();
         const int format = c.integer();
         c.b.pullDoc(doc);
         c.ret(onStream(c, handle, [&](FILE* f) { return xmlDocFormatDump(f, doc, format); }));
     }},
    {"_htmlDocDump", [](Call& c) {
         const uint32_t handle = c.word();
         xmlDocPtr doc = c.doc();
         c.b.pullDoc(doc);
         c.ret(onStream(c, handle, [&](FILE* f) { return htmlDocDump(f, doc); }));
     }},
    {"_xmlElemDump", [](Call& c) {
         const uint32_t handle = c.word();
         xmlDocPtr doc = c.doc();
         xmlNodePtr n = c.node();
         readWritten(c, doc, n);
         onStream(c, handle, [&](FILE* f) {
             xmlElemDump(f, doc, n);
             return 0;
         });
     }},
    {"_htmlNodeDumpFile", [](Call& c) {
         const uint32_t handle = c.word();
         xmlDocPtr doc = c.doc();
         xmlNodePtr n = c.node();
         readWritten(c, doc, n);
         onStream(c, handle, [&](FILE* f) {
             htmlNodeDumpFile(f, doc, n);
             return 0;
         });
     }},
    {"_htmlNodeDumpFileFormat", [](Call& c) {
         const uint32_t handle = c.word();
         xmlDocPtr doc = c.doc();
         xmlNodePtr n = c.node();
         const char* encoding = c.chars();
         const int format = c.integer();
         readWritten(c, doc, n);
         c.ret(onStream(c, handle, [&](FILE* f) { return htmlNodeDumpFileFormat(f, doc, n, encoding, format); }));
     }},

    // ---- xmlOutputBuffer
    {"_xmlAllocOutputBuffer", [](Call& c) {
         const uint32_t encoder = c.word();
         auto io = toBuffer(c, 0);
         io->collects = true;
         Handle* h = newOutput(c, outputTo(io.get(), encoderOf(c.b, encoder)), nullptr, encoder);
         if (!h) return c.ret(0);
         // The converted text, where there is a conversion.
         io->buffer = c.m().read<uint32_t>(h->guest + (encoder ? 20 : 16));
         io->shape = h->guest;
         h->io = std::move(io);
         c.ret(h->guest);
     }},
    {"_xmlOutputBufferCreateIO", [](Call& c) {
         std::unique_ptr<GuestIo> io = readerIo(c);
         const uint32_t encoder = c.word();
         if (!io->move) return c.ret(0);
         xmlOutputBufferPtr out = outputTo(io.get(), encoderOf(c.b, encoder));
         Handle* h = newOutput(c, out, std::move(io), encoder);
         if (h) h->io->shape = h->guest;
         c.ret(h ? h->guest : 0);
     }},
    {"_xmlOutputBufferCreateBuffer", [](Call& c) {
         const uint32_t buffer = c.word(), encoder = c.word();
         if (!c.holds(buffer, kBufferSize)) return c.ret(0);
         std::unique_ptr<GuestIo> io = toBuffer(c, buffer);
         xmlOutputBufferPtr out = outputTo(io.get(), encoderOf(c.b, encoder));
         Handle* h = newOutput(c, out, std::move(io), encoder);
         c.ret(h ? h->guest : 0);
     }},
    {"_xmlOutputBufferCreateFile", [](Call& c) {
         const uint32_t handle = c.word(), encoder = c.word();
         if (!handle) return c.ret(0);
         std::unique_ptr<GuestIo> io;
         xmlOutputBufferPtr out;
         if (FILE* f = c.b.stream ? c.b.stream(handle) : nullptr) {
             out = xmlOutputBufferCreateFile(f, encoderOf(c.b, encoder));
         } else {
             io = toBuffer(c, 0);
             io->stream = true;
             io->context = handle;
             out = outputTo(io.get(), encoderOf(c.b, encoder));
         }
         Handle* h = newOutput(c, out, std::move(io), encoder);
         c.ret(h ? h->guest : 0);
     }},
    {"_xmlOutputBufferCreateFd", [](Call& c) {
         const int fd = c.integer();
         const uint32_t encoder = c.word();
         Handle* h = newOutput(c, xmlOutputBufferCreateFd(fd, encoderOf(c.b, encoder)), nullptr, encoder);
         c.ret(h ? h->guest : 0);
     }},
    {"_xmlOutputBufferCreateFilename", [](Call& c) {
         const std::string path = hostPath(c.chars());
         const uint32_t encoder = c.word();
         const int compression = c.integer();
         Handle* h = newOutput(c, xmlOutputBufferCreateFilename(path.c_str(), encoderOf(c.b, encoder), compression),
                               nullptr, encoder);
         c.ret(h ? h->guest : 0);
     }},
    {"_xmlOutputBufferWrite", [](Call& c) {
         Handle* h = output(c);
         const int n = c.integer();
         const char* bytes = c.bytes(c.word(), n);
         if (!h || (n && !bytes)) return c.ret(-1);
         int rc = 0;
         onOutput(c, h, [&](xmlOutputBufferPtr out) { rc = xmlOutputBufferWrite(out, n, bytes); });
         c.ret(rc);
     }},
    {"_xmlOutputBufferWriteString", [](Call& c) {
         Handle* h = output(c);
         const char* text = c.chars();
         if (!h || !text) return c.ret(-1);
         int rc = 0;
         onOutput(c, h, [&](xmlOutputBufferPtr out) { rc = xmlOutputBufferWriteString(out, text); });
         c.ret(rc);
     }},
    {"_xmlOutputBufferFlush", [](Call& c) {
         Handle* h = output(c);
         if (!h) return c.ret(-1);
         int rc = 0;
         // One that only collects has nowhere to flush to.
         onOutput(c, h, [&](xmlOutputBufferPtr out) {
             if (!h->io || !h->io->collects) rc = xmlOutputBufferFlush(out);
         });
         c.ret(rc);
     }},
    {"_xmlOutputBufferClose", [](Call& c) {
         Handle* h = output(c);
         if (!h) return c.ret(-1);
         const bool collects = h->io && h->io->collects;
         const int rc = xmlOutputBufferClose(static_cast<xmlOutputBufferPtr>(h->host));
         c.ret(collects && rc > 0 ? 0 : rc);
         dropOutput(c.b, h);
     }},
    {"_xmlOutputBufferGetContent", [](Call& c) {
         Handle* h = output(c);
         const uint32_t buffer = h ? c.m().read<uint32_t>(h->guest + 16) : 0;
         c.ret(buffer ? c.m().read<uint32_t>(buffer + kContent) : 0);
     }},
    {"_xmlOutputBufferGetSize", [](Call& c) {
         Handle* h = output(c);
         const uint32_t buffer = h ? c.m().read<uint32_t>(h->guest + 16) : 0;
         c.ret(buffer ? c.m().read<uint32_t>(buffer + kUse) : 0);
     }},
    {"_xmlNodeDumpOutput", [](Call& c) {
         Handle* h = output(c);
         xmlDocPtr doc = c.doc();
         xmlNodePtr n = c.nodeOrNs();
         const int level = c.integer(), format = c.integer();
         const char* encoding = c.chars();
         if (!h || !n) return;
         readWritten(c, doc, n);
         onOutput(c, h, [&](xmlOutputBufferPtr out) { xmlNodeDumpOutput(out, doc, n, level, format, encoding); });
     }},
    {"_htmlNodeDumpOutput", [](Call& c) {
         Handle* h = output(c);
         xmlDocPtr doc = c.doc();
         xmlNodePtr n = c.node();
         const char* encoding = c.chars();
         if (!h || !n) return;
         readWritten(c, doc, n);
         onOutput(c, h, [&](xmlOutputBufferPtr out) { htmlNodeDumpOutput(out, doc, n, encoding); });
     }},
    {"_htmlNodeDumpFormatOutput", [](Call& c) {
         Handle* h = output(c);
         xmlDocPtr doc = c.doc();
         xmlNodePtr n = c.node();
         const char* encoding = c.chars();
         const int format = c.integer();
         if (!h || !n) return;
         readWritten(c, doc, n);
         onOutput(c, h, [&](xmlOutputBufferPtr out) { htmlNodeDumpFormatOutput(out, doc, n, encoding, format); });
     }},
    {"_htmlDocContentDumpOutput", [](Call& c) {
         Handle* h = output(c);
         xmlDocPtr doc = c.doc();
         const char* encoding = c.chars();
         if (!h || !doc) return;
         c.b.pullDoc(doc);
         onOutput(c, h, [&](xmlOutputBufferPtr out) { htmlDocContentDumpOutput(out, doc, encoding); });
     }},
    {"_htmlDocContentDumpFormatOutput", [](Call& c) {
         Handle* h = output(c);
         xmlDocPtr doc = c.doc();
         const char* encoding = c.chars();
         const int format = c.integer();
         if (!h || !doc) return;
         c.b.pullDoc(doc);
         onOutput(c, h, [&](xmlOutputBufferPtr out) { htmlDocContentDumpFormatOutput(out, doc, encoding, format); });
     }},
    // These two close the buffer they are given.
    {"_xmlSaveFileTo", [](Call& c) {
         Handle* h = output(c);
         xmlDocPtr doc = c.doc();
         c.b.pullDoc(doc);
         c.ret(xmlSaveFileTo(h ? static_cast<xmlOutputBufferPtr>(h->host) : nullptr, doc, c.chars()));
         if (h) dropOutput(c.b, h);
     }},
    {"_xmlSaveFormatFileTo", [](Call& c) {
         Handle* h = output(c);
         xmlDocPtr doc = c.doc();
         const char* encoding = c.chars();
         c.b.pullDoc(doc);
         c.ret(xmlSaveFormatFileTo(h ? static_cast<xmlOutputBufferPtr>(h->host) : nullptr, doc, encoding, c.integer()));
         if (h) dropOutput(c.b, h);
     }},

    // ---- xmlSave
    {"_xmlSaveToBuffer", [](Call& c) {
         std::unique_ptr<GuestIo> io = toBuffer(c, c.word());
         const char* encoding = c.chars();
         xmlSaveCtxtPtr save = xmlSaveToIO(putToGuest, closeGuest, io.get(), encoding, c.integer());
         newSave(c, save, std::move(io));
     }},
    {"_xmlSaveToIO", [](Call& c) {
         std::unique_ptr<GuestIo> io = readerIo(c);
         const char* encoding = c.chars();
         xmlSaveCtxtPtr save = xmlSaveToIO(putToGuest, closeGuest, io.get(), encoding, c.integer());
         newSave(c, save, std::move(io));
     }},
    {"_xmlSaveToFd", [](Call& c) {
         const int fd = c.integer();
         const char* encoding = c.chars();
         newSave(c, xmlSaveToFd(fd, encoding, c.integer()), nullptr);
     }},
    {"_xmlSaveToFilename", [](Call& c) {
         const std::string path = hostPath(c.chars());
         const char* encoding = c.chars();
         newSave(c, xmlSaveToFilename(path.c_str(), encoding, c.integer()), nullptr);
     }},
    {"_xmlSaveDoc", [](Call& c) {
         Handle* h = c.handle(What::Save);
         const Escaping escaping(h);
         xmlDocPtr doc = c.doc();
         c.b.pullDoc(doc);
         c.ret(h ? static_cast<int>(xmlSaveDoc(static_cast<xmlSaveCtxtPtr>(h->host), doc)) : -1);
     }},
    {"_xmlSaveTree", [](Call& c) {
         Handle* h = c.handle(What::Save);
         const Escaping escaping(h);
         xmlNodePtr n = c.nodeOrNs();
         if (n && n->type != XML_NAMESPACE_DECL) readWritten(c, n->doc, n);
         c.ret(h ? static_cast<int>(xmlSaveTree(static_cast<xmlSaveCtxtPtr>(h->host), n)) : -1);
     }},
    {"_xmlSaveFlush", [](Call& c) {
         Handle* h = c.handle(What::Save);
         const Escaping escaping(h);
         c.ret(h ? xmlSaveFlush(static_cast<xmlSaveCtxtPtr>(h->host)) : -1);
     }},
    {"_xmlSaveClose", [](Call& c) {
         Handle* h = c.handle(What::Save);
         const Escaping escaping(h);
         if (!h) return c.ret(-1);
         c.ret(xmlSaveClose(static_cast<xmlSaveCtxtPtr>(h->host)));
         if (!c.b.ended) c.b.drop(h);
     }},
};

}  // namespace

}  // namespace ios32
