// Part of core/src/bridge/xml_bridge.mm: what a parser reads from -- its inputs, the buffers behind them, and the ways a name is opened -- and the parser's own parts, called one at a time.

namespace ios32 {

namespace {

// ---- input buffers
//
// A struct like an output buffer's: the program's callbacks and what they are
// handed, and the text that waits. A program fills one by hand, or reads what
// is in it and takes that away.

constexpr uint32_t kInputBufferSize = 36, kInputBufferRoom = kInputBufferSize + 2 * kBufferSize;

void showBuffer(XmlState& b, Handle& h) {
    if (b.ended) return;
    GuestMemory& m = b.memory();
    auto* in = static_cast<xmlParserInputBufferPtr>(h.host);
    BufferView& v = *h.buffer;
    for (uint32_t i = 0; i < 2; ++i) {
        const xmlBuf* from = i ? in->raw : in->buffer;
        const xmlChar* text = from ? xmlBufContent(from) : nullptr;
        const uint32_t n = text ? static_cast<uint32_t>(xmlBufUse(const_cast<xmlBufPtr>(from))) : 0;
        auto& t = v.text[i];
        if (!t.block || t.room < n + 1) {
            if (t.block) b.heap.free(t.block);
            t.room = std::max<uint32_t>(4096, n + n / 2 + 1);
            t.block = b.heap.alloc(t.room);
            if (!t.block) return;
        }
        if (n) memcpy(m.host(t.block), text, n);
        m.write<uint8_t>(t.block + n, 0);
        t.use = n;
        const uint32_t words[kBufferSize / 4] = {t.block, n, t.room, XML_BUFFER_ALLOC_DOUBLEIT, 0};
        memcpy(m.host(h.guest + kInputBufferSize + i * kBufferSize), words, sizeof words);
    }
    const uint32_t at = h.guest + kInputBufferSize;
    const uint32_t words[9] = {h.io->context, h.io->move, h.io->close, h.inner, at, in->raw ? at + kBufferSize : 0,
                               static_cast<uint32_t>(in->compressed), static_cast<uint32_t>(in->error),
                               static_cast<uint32_t>(in->rawconsumed)};
    memcpy(v.words, words, sizeof words);
    memcpy(m.host(h.guest), words, sizeof words);
}

// An input buffer's callbacks: the guest's, or in front of the host's own.
int readThrough(void* p, char* buffer, int n) {
    auto* io = static_cast<GuestIo*>(p);
    if (io->move) return readFromGuest(p, buffer, n);
    return io->host_read ? io->host_read(io->host_context, buffer, n) : -1;
}
// The last thing done with one: the guest's struct goes with it.
int closeThrough(void* p) {
    Home home;
    auto* io = static_cast<GuestIo*>(p);
    XmlState& b = *io->bridge;
    const int rc = io->close ? closeGuest(p) : io->host_close ? io->host_close(io->host_context) : 0;
    for (auto& [at, h] : b.handles)
        if (h->io.get() == io) {
            if (b.ended) h->host = nullptr;
            else b.drop(h.get());
            break;
        }
    return rc;
}

Handle* keepBuffer(Call& c, xmlParserInputBufferPtr in, std::unique_ptr<GuestIo> io = nullptr) {
    Handle* h = in ? c.b.keep(What::InputBuffer, in, kInputBufferRoom) : nullptr;
    if (!h) {
        c.ret(0);
        return nullptr;
    }
    if (!io) {
        io = std::make_unique<GuestIo>();
        io->bridge = &c.b;
        io->host_read = in->readcallback;
        io->host_close = in->closecallback;
        io->host_context = in->context;
    }
    in->context = io.get();
    if (in->readcallback) in->readcallback = readThrough;
    in->closecallback = closeThrough;
    h->io = std::move(io);
    h->buffer = std::make_unique<BufferView>();
    h->inner = in->encoder ? encoderFor(c.b, in->encoder->name) : 0;
    ++c.b.inputs_held;
    showBuffer(c.b, *h);
    c.ret(h->guest);
    return h;
}

// What the guest did to one: callbacks of its own put in it, text taken from
// the front, or added at the end.
void readBuffer(XmlState& b, Handle& h) {
    GuestMemory& m = b.memory();
    auto* in = static_cast<xmlParserInputBufferPtr>(h.host);
    BufferView& v = *h.buffer;
    h.io->context = m.read<uint32_t>(h.guest);
    h.io->move = m.read<uint32_t>(h.guest + 4);
    h.io->close = m.read<uint32_t>(h.guest + 8);
    if (h.io->move && !in->readcallback) in->readcallback = readThrough;
    const uint32_t at = h.guest + kInputBufferSize, block = m.read<uint32_t>(at + kContent), use = m.read<uint32_t>(at + kUse);
    const uint32_t was = v.text[0].use;
    v.text[0].block = block;  // which xmlBufferAdd moves
    v.text[0].room = m.read<uint32_t>(at + kSize);
    v.text[0].use = use;
    if (use < was) {
        xmlBufShrink(in->buffer, was - use);
    } else if (use > was && !in->encoder && block && m.regionEnd(block) >= static_cast<uint64_t>(block) + use) {
        xmlParserInputBufferPush(in, static_cast<int>(use - was), reinterpret_cast<const char*>(m.host(block + was)));
    }
}
Handle* bufferAt(XmlState& b, uint32_t guest) {
    Handle* h = b.handleOf(guest, What::InputBuffer);
    if (!h || !h->host) return nullptr;
    readBuffer(b, *h);
    return h;
}
// One the guest gives, which is its new owner's from then on.
xmlParserInputBufferPtr takeBuffer(XmlState& b, uint32_t guest) {
    Handle* h = bufferAt(b, guest);
    if (!h) return nullptr;
    h->borrowed = true;
    return static_cast<xmlParserInputBufferPtr>(h->host);
}
template <class F>
void onBuffer(Call& c, F&& f) {
    const uint32_t at = c.word();
    Handle* h = bufferAt(c.b, at);
    if (!h) return c.ret(-1);
    const int rc = f(static_cast<xmlParserInputBufferPtr>(h->host));
    if (c.b.ended) return;
    if (Handle* still = c.b.handleOf(at, What::InputBuffer)) showBuffer(c.b, *still);
    c.ret(rc);
}

// ---- how a name is opened
//
// libxml2 asks each of the four callbacks registered last first, for the whole
// process. The host's own are never taken away: one of this side's is put
// before them, once, and goes through what the calling guest has registered.

constexpr Way kOwnWay = {};
bool isOwn(const Way& w) { return !w.match && !w.open; }

thread_local uint32_t t_from = 0;  // how many of the guest's ways are left to ask

bool matches(XmlState& b, const Way& w, uint32_t name) {
    uint32_t got = 0;
    return w.match && b.enter(w.match, {name}, &got) && got;
}
// Asked in the guest's order from `t_from` down. The answer is what the guest
// opened, with the way it did in `t_from`.
uint32_t openByGuest(const std::vector<Way>& ways, const char* name, uint32_t more, bool* own) {
    XmlState& b = t_op->b;
    const uint32_t text = b.guestText(BAD_CAST name);
    uint32_t got = 0;
    *own = false;
    while (t_from > 0 && t_from <= ways.size() && !got && !b.ended) {
        const Way w = ways[--t_from];
        if (isOwn(w)) {
            *own = true;
            break;
        }
        if (matches(b, w, text) && !b.ended) b.enter(w.open, {text, more}, &got);
    }
    if (text && !b.ended) b.heap.free(text);
    return b.ended ? 0 : got;
}
bool asksGuest(bool out) {
    return t_op && !t_op->b.ended && (out ? t_op->b.own_ways_out : t_op->b.own_ways_in);
}
// Nobody the guest left opens it.
int refuse(void*, char*, int) { return -1; }

struct Opened {
    GuestIo io;
    bool nobody = false;
};
int matchForGuest(const char*) { return asksGuest(false); }
int matchOutForGuest(const char*) { return asksGuest(true); }
void* openFor(const char* name, bool out) {
    Home home;
    XmlState& b = t_op->b;
    if (b.ended) return nullptr;
    const std::vector<Way> ways = out ? b.ways_out : b.ways_in;
    const uint32_t outer = std::exchange(t_from, static_cast<uint32_t>(ways.size()));
    bool own = false;
    const uint32_t got = openByGuest(ways, name, 0, &own);
    const Way w = got ? ways[t_from] : Way();
    t_from = outer;
    if (own || b.ended) return nullptr;  // and the host goes on to its own
    auto* opened = new Opened;
    opened->io.bridge = &b;
    opened->io.move = w.move;
    opened->io.close = w.close;
    opened->io.context = got;
    opened->nobody = !got;
    return opened;
}
void* openForGuest(const char* name) { return openFor(name, false); }
void* openOutForGuest(const char* name) { return openFor(name, true); }
int readOpened(void* p, char* buffer, int n) {
    auto* o = static_cast<Opened*>(p);
    return o->nobody ? refuse(p, buffer, n) : readFromGuest(&o->io, buffer, n);
}
int writeOpened(void* p, const char* bytes, int n) {
    auto* o = static_cast<Opened*>(p);
    return o->nobody ? -1 : putToGuest(&o->io, bytes, n);
}
int closeOpened(void* p) {
    std::unique_ptr<Opened> o(static_cast<Opened*>(p));
    return o->nobody ? 0 : closeGuest(&o->io);
}
void askGuestFirst() {
    static std::once_flag once;
    std::call_once(once, [] {
        xmlRegisterDefaultInputCallbacks();
        xmlRegisterDefaultOutputCallbacks();
        xmlRegisterInputCallbacks(matchForGuest, openForGuest, readOpened, closeOpened);
        xmlRegisterOutputCallbacks(matchOutForGuest, openOutForGuest, writeOpened, closeOpened);
    });
}
template <bool out>
void registerWay(Call& c) {
    std::vector<Way>& ways = out ? c.b.ways_out : c.b.ways_in;
    if (ways.size() >= 15) return c.ret(-1);
    Way w;
    for (uint32_t* p : {&w.match, &w.open, &w.move, &w.close}) *p = c.word();
    askGuestFirst();
    (out ? c.b.own_ways_out : c.b.own_ways_in) = true;
    ways.push_back(w);
    c.ret(static_cast<uint32_t>(ways.size() - 1));
}
template <bool out>
void popWay(Call& c) {
    std::vector<Way>& ways = out ? c.b.ways_out : c.b.ways_in;
    if (ways.empty()) return c.ret(-1);
    askGuestFirst();
    (out ? c.b.own_ways_out : c.b.own_ways_in) = true;
    ways.pop_back();
    c.ret(static_cast<uint32_t>(ways.size()));
}
template <bool out>
void clearWays(Call& c) {
    askGuestFirst();
    (out ? c.b.own_ways_out : c.b.own_ways_in) = true;
    (out ? c.b.ways_out : c.b.ways_in).clear();
}
// Its own again, before whatever there is by now.
template <bool out>
void ownWays(Call& c) {
    std::vector<Way>& ways = out ? c.b.ways_out : c.b.ways_in;
    for (const Way& w : ways)
        if (isOwn(w)) return;
    ways.insert(ways.end(), out ? 3 : 4, kOwnWay);
}

// ---- a name opened by the guest's one function for it

xmlParserInputBufferPtr hookInputCreate(const char* name, xmlCharEncoding encoding) {
    if (!t_op) return nullptr;
    Home home;
    XmlState& b = t_op->b;
    if (b.ended) return nullptr;
    const uint32_t text = b.guestText(BAD_CAST name);
    uint32_t got = 0;
    b.enter(b.memory().read<uint32_t>(t_op->t.cells + kInputCreate), {text, static_cast<uint32_t>(encoding)}, &got);
    if (b.ended) return nullptr;
    if (text) b.heap.free(text);
    return takeBuffer(b, got);
}

// An output of the guest's that the host closes: the struct goes then.
struct TakenOutput {
    XmlState* b;
    uint32_t guest;
    xmlOutputWriteCallback write;
    xmlOutputCloseCallback close;
    void* context;
};
int writeTaken(void* p, const char* bytes, int n) {
    auto* t = static_cast<TakenOutput*>(p);
    return t->write ? t->write(t->context, bytes, n) : n;
}
int closeTaken(void* p) {
    Home home;
    std::unique_ptr<TakenOutput> t(static_cast<TakenOutput*>(p));
    const int rc = t->close ? t->close(t->context) : 0;
    if (Handle* h = t->b->ended ? nullptr : t->b->handleOf(t->guest, What::Output)) dropOutput(*t->b, h);
    return rc;
}
xmlOutputBufferPtr hookOutputCreate(const char* name, xmlCharEncodingHandlerPtr encoder, int compression) {
    if (!t_op) return nullptr;
    Home home;
    XmlState& b = t_op->b;
    if (b.ended) return nullptr;
    const uint32_t text = b.guestText(BAD_CAST name), handler = encoder ? encoderFor(b, encoder->name) : 0;
    uint32_t got = 0;
    b.enter(b.memory().read<uint32_t>(t_op->t.cells + kOutputCreate), {text, handler, static_cast<uint32_t>(compression)}, &got);
    if (encoder) xmlCharEncCloseFunc(encoder);  // the guest's output has found its own
    if (b.ended) return nullptr;
    if (text) b.heap.free(text);
    Handle* h = b.handleOf(got, What::Output);
    if (!h) return nullptr;
    h->borrowed = true;
    auto* out = static_cast<xmlOutputBufferPtr>(h->host);
    out->context = new TakenOutput{&b, h->guest, out->writecallback, out->closecallback, out->context};
    if (out->writecallback) out->writecallback = writeTaken;
    out->closecallback = closeTaken;
    return out;
}
// The setter answers what was there, which is a function when nobody set it.
template <uint16_t var, bool threads>
void createBy(Call& c) {
    const uint32_t cells = threads ? c.b.newThreadCells() : c.op->t.cells, fn = c.word();
    if (!cells) return c.ret(0);
    const uint32_t was = c.m().read<uint32_t>(cells + var);
    c.m().write<uint32_t>(cells + var, fn);
    c.ret(was ? was : c.b.trap(var == kInputCreate ? "___xmlParserInputBufferCreateFilename" : "___xmlOutputBufferCreateFilename"));
}
void inputByName(Call& c, xmlParserInputBufferPtr (*create)(const char*, xmlCharEncoding)) {
    const char* name = c.chars();
    const auto encoding = static_cast<xmlCharEncoding>(c.integer());
    const std::string path = hostPath(name);
    xmlParserInputBufferPtr in = opening(c, path, [&] { return create(name ? path.c_str() : nullptr, encoding); });
    // Already the guest's, where its own function made it.
    for (auto& [at, h] : c.b.handles)
        if (in && h->host == in) return c.ret(at);
    keepBuffer(c, in);
}

// ---- files, as libxml2 opens them itself
//
// The four functions are public, and a program registers them, or calls them
// from its own.

template <int (*match)(const char*)>
void fileMatch(Call& c) {
    const char* name = c.chars();
    c.ret(match(name ? hostPath(name).c_str() : nullptr));
}
template <void* (*open)(const char*)>
void fileOpen(Call& c) {
    const char* name = c.chars();
    const std::string path = hostPath(name);
    c.hold(What::File, opening(c, path, [&] { return open(name ? path.c_str() : nullptr); }));
}
template <int (*read)(void*, char*, int)>
void fileRead(Call& c) {
    Handle* h = c.handle(What::File);
    const uint32_t to = c.word();
    const int n = c.integer();
    if (!h || !c.bytes(to, n)) return c.ret(-1);
    // Into a block of its own: the guest's threads run while a server is read.
    std::vector<char> bytes(static_cast<size_t>(n));
    c.op->away();
    const int got = read(h->host, bytes.data(), n);
    c.op->back();
    if (got > 0) memcpy(c.m().host(to), bytes.data(), static_cast<size_t>(got));
    c.ret(got);
}
template <int (*close)(void*)>
void fileClose(Call& c) {
    Handle* h = c.handle(What::File);
    if (!h) return c.ret(-1);
    void* host = h->host;
    c.b.drop(h);
    c.ret(close(host));
}

// ---- inputs

InputView* inputAt(XmlState& b, uint32_t guest) {
    if (!guest) return nullptr;
    if (Handle* h = b.handleOf(guest, What::Input)) {
        if (h->host) b.readInput(*h->view);
        return h->host ? h->view.get() : nullptr;
    }
    auto in = [&](Ctxt& x) -> InputView* {
        for (InputView& v : x.inputs)
            if (v.guest == guest)
                for (int i = 0; i < x.running->inputNr; ++i)
                    if (x.running->inputTab[i] == v.host) return &v;
        return nullptr;
    };
    for (auto& [at, x] : b.ctxts)
        if (InputView* v = in(*x)) return b.readInput(*v), v;
    for (auto& [at, x] : b.strangers)
        if (InputView* v = in(*x)) return b.readInput(*v), v;
    return nullptr;
}
template <class F>
void onInput(Call& c, F&& f) {
    const uint32_t at = c.word();
    InputView* v = inputAt(c.b, at);
    if (!v) return c.ret(-1);
    c.ret(f(v->host));
    if (c.b.ended) return;
    if (InputView* still = inputAt(c.b, at)) c.b.showInput(*still);
}
// The parser a call is made for, which may be none.
template <class F>
auto withAny(Call& c, Ctxt* x, F&& f) {
    return x ? with(c, *x, f) : f(static_cast<xmlParserCtxtPtr>(nullptr));
}
// xmlErrMemory, which iOS 16's library has and does not export, though its
// header says nothing of that: a launcher that binds it does not start there.
void noMemory(xmlParserCtxtPtr h, const char* extra) {
    xmlParserInputPtr in = nullptr, within = nullptr;
    if (h) {
        if (h->disableSAX && h->instate == XML_PARSER_EOF) return;
        h->errNo = XML_ERR_NO_MEMORY;
        h->instate = XML_PARSER_EOF;
        h->disableSAX = 1;
        in = h->input;
        if (in && !in->filename && h->inputNr > 1) within = std::exchange(in, h->inputTab[h->inputNr - 2]);
    }
    const std::string text = extra ? std::string("Memory allocation failed : ") + extra + "\n" : "Memory allocation failed\n";
    xmlErrorPtr const last = __xmlLastError(), e = h ? &h->lastError : last;
    xmlResetError(e);
    e->domain = XML_FROM_PARSER;
    e->code = XML_ERR_NO_MEMORY;
    e->level = XML_ERR_FATAL;
    e->message = reinterpret_cast<char*>(xmlStrdup(BAD_CAST text.c_str()));
    e->str1 = reinterpret_cast<char*>(xmlStrdup(BAD_CAST extra));
    e->file = in ? reinterpret_cast<char*>(xmlStrdup(BAD_CAST in->filename)) : nullptr;
    e->line = in ? in->line : 0;
    e->int2 = in ? in->col : 0;
    e->ctxt = h;
    if (e != last) xmlCopyError(e, last);

    const xmlSAXHandler* const sax = h ? h->sax : nullptr;
    if (sax && sax->initialized == XML_SAX2_MAGIC && sax->serror) return sax->serror(h->userData, e);
    if (xmlStructuredErrorFunc told = *__xmlStructuredError()) return told(*__xmlStructuredErrorContext(), e);
    if (sax && !sax->error) return;
    if (sax && sax->error != xmlParserError) return sax->error(h->userData, "%s", e->message);
    // As the library writes one down itself, with where in the text it was.
    const xmlGenericErrorFunc say = *__xmlGenericError();
    void* const to = *__xmlGenericErrorContext();
    if (!h) return say(to, "%s", e->message);
    auto at = [&](xmlParserInputPtr place, const char* end) {
        if (place->filename) say(to, "%s:%d: %s", place->filename, place->line, end);
        else if (e->line) say(to, "Entity: line %d: %s", place->line, end);
    };
    if (in) at(in, "");
    say(to, "parser ");
    say(to, "error : ");
    say(to, "%s", e->message);
    xmlParserPrintFileContext(in);
    if (!within) return;
    at(within, "\n");
    xmlParserPrintFileContext(within);
}
void giveInput(Call& c, xmlParserInputPtr in) {
    if (c.b.ended) return;
    Handle* h = c.b.keepInput(in);
    c.ret(h ? h->guest : 0);
}
template <auto push>
void pushInput(Call& c) {
    Ctxt* x = ctxt(c);
    xmlParserInputPtr in = c.b.takeInput(c.word());
    c.ret(x && in ? with(c, *x, [&](xmlParserCtxtPtr p) { return push(p, in); }) : 0);
}

// ---- where an entity outside the document is read from
//
// One function for the whole process, as the name's callbacks are.

xmlExternalEntityLoader g_loader = nullptr;

// A parser as the guest may be handed it: its own, or one it never made.
struct Shown {
    XmlState& b;
    Ctxt own;
    Ctxt* x = nullptr;
    xmlParserCtxtPtr was = nullptr;

    Shown(XmlState& state, xmlParserCtxtPtr host) : b(state) {
        if (!host) return;
        x = behind(host);
        if (x) {
            was = std::exchange(x->running, host);
            b.showOpen(*x);
            b.showCtxt(*x);
        } else {
            b.showStranger(own, host);
            x = &own;
        }
    }
    ~Shown() {
        if (x == &own) b.forgetStranger(own);
        else if (x) x->running = was;
    }
    uint32_t guest() const { return x ? x->guest : 0; }
};

constexpr const char* kOwnLoader = "_ios32_xml_entity_loader";
xmlParserInputPtr loadForGuest(const char* url, const char* id, xmlParserCtxtPtr host) {
    if (!t_op) return g_loader(url, id, host);
    Home home;
    XmlState& b = t_op->b;
    const uint32_t fn = b.ended ? 0 : b.entity_loader;
    if (!fn || fn == b.trap(kOwnLoader)) return g_loader(url, id, host);
    if (fn == b.trap("_xmlNoNetExternalEntityLoader")) return xmlNoNetExternalEntityLoader(url, id, host);
    Shown parser(b, host);
    const uint32_t texts[2] = {b.guestText(BAD_CAST url), b.guestText(BAD_CAST id)};
    uint32_t got = 0;
    b.enter(fn, {texts[0], texts[1], parser.guest()}, &got);
    if (b.ended) return nullptr;
    for (uint32_t at : texts)
        if (at) b.heap.free(at);
    if (parser.x) b.readCtxt(*parser.x);
    return b.takeInput(got);
}
void loadBy(Call& c, xmlParserInputPtr (*load)(const char*, const char*, xmlParserCtxtPtr)) {
    const char* url = c.chars();
    const char* id = c.chars();
    Ctxt* x = ctxt(c);
    const std::string path = hostPath(url);
    giveInput(c, withAny(c, x, [&](xmlParserCtxtPtr p) {
        return opening(c, path, [&] { return load(url ? path.c_str() : nullptr, id, p); });
    }));
}

void onReference(xmlEntityPtr entity, xmlNodePtr first, xmlNodePtr last) {
    if (!t_op) return;
    Home home;
    XmlState& b = t_op->b;
    if (b.ended || !b.entity_reference) return;
    if (first && first->doc) b.growing[first->doc];
    b.enter(b.entity_reference, {b.guestOf(entity), b.guestOf(first), b.guestOf(last)});
    // Whose the nodes are is noted in it after this.
    if (Slot* s = b.ended ? nullptr : b.slotOf(entity)) b.made.push_back(s);
}

// ---- the parser's parts
//
// Each reads from the innermost input of a context and goes on past what it
// read, as when the parser calls it itself.

uint32_t parsersText(Call& c, Ctxt& x, const xmlChar* text) {
    if (!text) return 0;
    if (c.m().holds(text)) return c.m().guestAddressOf(text);
    if (x.dict)
        if (const uint32_t at = c.b.dictText(*x.dict, text)) return at;
    return c.b.lendStatic(text);
}
uint32_t giveContent(Call& c, xmlDocPtr doc, xmlElementContentPtr content) {
    std::vector<uint32_t> blocks;
    const uint32_t at = showContent(c.b, content, 0, blocks);
    xmlFreeDocElementContent(doc, content);
    return at;
}
uint32_t giveValues(Call& c, xmlEnumerationPtr values) {
    std::vector<uint32_t> blocks;
    const uint32_t at = showValues(c.b, values, blocks);
    xmlFreeEnumeration(values);
    return at;
}
void writeTo(Call& c, uint32_t to, uint32_t word) {
    if (c.holds(to, 4)) c.m().write<uint32_t>(to, word);
}

template <auto fn, class F = decltype(fn)>
struct Part;
template <auto fn, class R, class... A>
struct Part<fn, R (*)(xmlParserCtxtPtr, A...)> {
    static void answer(Call& c) {
        Ctxt* x = ctxt(c);
        if (!x) return c.ret(0);
        std::tuple<A...> args{Take<A>::from(c)...};
        auto call = [&](xmlParserCtxtPtr p) { return std::apply([&](A... a) { return fn(p, a...); }, args); };
        if constexpr (std::is_void_v<R>) {
            with(c, *x, call);
        } else {
            R got = with(c, *x, call);
            if (c.b.ended) return;
            if constexpr (std::is_same_v<R, const xmlChar*>) c.ret(parsersText(c, *x, got));
            else if constexpr (std::is_same_v<R, xmlEntityPtr>) c.show(got);
            else if constexpr (std::is_same_v<R, xmlElementContentPtr>) c.ret(giveContent(c, x->host->myDoc, got));
            else if constexpr (std::is_same_v<R, xmlEnumerationPtr>) c.ret(giveValues(c, got));
            else answerWith<R>(c, got);
        }
    }
};
template <auto fn>
constexpr Answer part = &Part<fn>::answer;

// With a string the caller gets by an address, and frees.
template <class R, class F>
void partWithText(Call& c, Ctxt* x, uint32_t to, F&& f) {
    if (!x) return c.ret(0);
    xmlChar* text = nullptr;
    R got = with(c, *x, [&](xmlParserCtxtPtr p) { return f(p, &text); });
    if (c.b.ended) return;
    if constexpr (std::is_same_v<R, const xmlChar*>) c.ret(parsersText(c, *x, got));
    else answerWith<R>(c, got);
    // Written where it is null as well: the function begins by doing so.
    if (c.holds(to, 4)) c.give(text, to);
    else if (text) xmlFree(text);
}
template <auto fn>
void partWithValues(Call& c) {
    Ctxt* x = ctxt(c);
    const uint32_t to = c.word();
    if (!x) return c.ret(0);
    xmlEnumerationPtr values = nullptr;
    c.ret(with(c, *x, [&](xmlParserCtxtPtr p) { return fn(p, &values); }));
    if (!c.b.ended) writeTo(c, to, giveValues(c, values));
}

// These say once that they are old, and do nothing any more.
void oldPart(Call& c) {
    sayOld(c, c.symbol, "%s() deprecated function reached\n", c.symbol + 1);
    c.ret(0);
}

// ---- a piece of a document read with a table of the guest's

template <class F>
int withTable(Call& c, uint32_t sax, uint32_t user, uint32_t list_at, F&& parse) {
    xmlNodePtr list = nullptr;
    int rc = -1;
    if (!sax) {
        rc = parse(nullptr, nullptr, &list);
    } else {
        Ctxt* x = c.b.newCtxt(xmlNewParserCtxt());
        if (!x) return -1;
        Once once(c, x, sax);
        if (user) once.user(user);
        c.b.readCtxt(*x);
        Ctxt* const outer = std::exchange(c.b.expected, x);
        rc = parse(x->host->sax, user ? static_cast<void*>(x->stand.get()) : nullptr, &list);
        c.b.expected = outer;
        x->running = x->host;
        if (c.b.ended) return rc;
        // Handlers saw them in a document that is gone.
        for (xmlNodePtr n = list; n; n = n->next)
            if (Slot* s = c.b.slotOf(n)) c.b.touch(s);
    }
    if (!c.b.ended && list_at) writeTo(c, list_at, c.b.guestOf(list));
    return rc;
}

// A DTD by itself, as xmlIOParseDTD reads one with a table: in a document made
// for it, which it is taken out of.
void parseDtd(Call& c, Ctxt* x, uint32_t sax, xmlCharEncoding encoding, xmlParserInputPtr in, const xmlChar* external,
              const xmlChar* system) {
    if (!x || !in) return c.ret(0);
    Once once(c, x, sax);
    xmlParserCtxtPtr p = x->host;
    with(c, *x, [&](xmlParserCtxtPtr) {
        if (xmlPushInput(p, in) < 0) return;
        if (encoding != XML_CHAR_ENCODING_NONE) xmlSwitchEncoding(p, encoding);
        if (!in->filename && system) in->filename = reinterpret_cast<char*>(xmlStrdup(system));
        in->line = in->col = 1;
        p->inSubset = 2;
        p->myDoc = xmlNewDoc(BAD_CAST "1.0");
        if (!p->myDoc) return;
        p->myDoc->properties = XML_DOC_INTERNAL;
        p->myDoc->extSubset = xmlNewDtd(p->myDoc, BAD_CAST "none", external, system);
        if (encoding == XML_CHAR_ENCODING_NONE && in->end - in->cur >= 4)
            xmlSwitchEncoding(p, xmlDetectCharEncoding(in->cur, 4));
        xmlParseExternalSubset(p, external, system);
    });
    if (c.b.ended) return;
    xmlDocPtr doc = p->myDoc;
    xmlDtdPtr dtd = doc && p->wellFormed ? doc->extSubset : nullptr;
    if (dtd) {
        doc->extSubset = nullptr;
        dtd->doc = nullptr;
        for (xmlNodePtr n = dtd->children; n; n = n->next) n->doc = nullptr;
        if (Slot* s = c.b.slotOf(dtd)) {
            c.b.touch(s);
            for (xmlNodePtr n = dtd->children; n; n = n->next)
                if (Slot* d = c.b.slotOf(n)) c.b.touch(d);
        }
    }
    c.show(dtd);
    once.taken(false);
}

// ---- a context's settings by name

struct Feature {
    const char* name;
    uint16_t at;
};
constexpr Feature kFeatures[] = {
    {"validate", 104},        {"keep blanks", 208},   {"disable SAX", 212},   {"fetch external entities", 276},
    {"substitute entities", 16}, {"gather line info", 68}, {"user data", 4},  {"is html", 32},
    {"is standalone", 28},    {"document", 8},   {"is well formed", 12}, {"is valid", 100},
    {"SAX block", 0},
};
constexpr const char* kSaxMembers[] = {
    "internalSubset", "isStandalone", "hasInternalSubset", "hasExternalSubset", "resolveEntity", "getEntity", "entityDecl",
    "notationDecl", "attributeDecl", "elementDecl", "unparsedEntityDecl", "setDocumentLocator", "startDocument",
    "endDocument", "startElement", "endElement", "reference", "characters", "ignorableWhitespace",
    "processingInstruction", "comment", "warning", "error", "fatalError", "getParameterEntity", "cdataBlock",
    "externalSubset"};
uint32_t featureAt(Call& c, const Ctxt& x, const char* name) {
    if (!name) return 0;
    for (const Feature& f : kFeatures)
        if (!strcmp(f.name, name)) return x.guest + f.at;
    constexpr size_t n = sizeof "SAX function " - 1;
    const uint32_t sax = c.m().read<uint32_t>(x.guest);
    if (!strncmp(name, "SAX function ", n) && c.holds(sax, kSaxV1Size))
        for (uint32_t i = 0; i < std::size(kSaxMembers); ++i)
            if (!strcmp(name + n, kSaxMembers[i])) return sax + 4 * i;
    return 0;
}

// ---- HTML's elements and entities

constexpr uint32_t kElemDescSize = 36, kEntityDescSize = 12;
uint32_t shownNames(XmlState& b, const char** names) {
    if (!names) return 0;
    uint32_t n = 0;
    while (names[n]) ++n;
    const uint32_t at = b.heap.alloc(4 * (n + 1));
    for (uint32_t i = 0; at && i <= n; ++i) b.memory().write<uint32_t>(at + 4 * i, b.lendStatic(BAD_CAST names[i]));
    return at;
}
void showElemDesc(Call& c, const htmlElemDesc* d) {
    if (!d) return c.ret(0);
    Handle* h = c.b.handleFor(d, What::ElemDesc);
    if (!h) {
        h = c.b.keep(What::ElemDesc, const_cast<htmlElemDesc*>(d), kElemDescSize);
        if (!h) return c.ret(0);
        GuestMemory& m = c.m();
        const uint32_t at = h->guest;
        m.write<uint32_t>(at, c.b.lendStatic(BAD_CAST d->name));
        const char flags[7] = {d->startTag, d->endTag, d->saveEndTag, d->empty, d->depr, d->dtd, d->isinline};
        memcpy(m.host(at + 4), flags, sizeof flags);
        const uint32_t words[6] = {c.b.lendStatic(BAD_CAST d->desc), shownNames(c.b, d->subelts),
                                   c.b.lendStatic(BAD_CAST d->defaultsubelt), shownNames(c.b, d->attrs_opt),
                                   shownNames(c.b, d->attrs_depr), shownNames(c.b, d->attrs_req)};
        memcpy(m.host(at + 12), words, sizeof words);
    }
    c.ret(h->guest);
}
void showEntityDesc(Call& c, const htmlEntityDesc* d) {
    if (!d) return c.ret(0);
    Handle* h = c.b.handleFor(d, What::EntityDesc);
    if (!h) {
        h = c.b.keep(What::EntityDesc, const_cast<htmlEntityDesc*>(d), kEntityDescSize);
        if (!h) return c.ret(0);
        const uint32_t words[3] = {d->value, c.b.lendStatic(BAD_CAST d->name), c.b.lendStatic(BAD_CAST d->desc)};
        memcpy(c.m().host(h->guest), words, sizeof words);
    }
    c.ret(h->guest);
}
template <>
struct Take<const htmlElemDesc*> : TakeHandle<What::ElemDesc, const htmlElemDesc*> {};

const Entry kInputEntries[] = {
    // ---- input buffers
    {"_xmlAllocParserInputBuffer", [](Call& c) {
         keepBuffer(c, xmlAllocParserInputBuffer(static_cast<xmlCharEncoding>(c.integer())));
     }},
    {"_xmlParserInputBufferCreateMem", [](Call& c) {
         const uint32_t at = c.word();
         const int n = c.integer();
         keepBuffer(c, xmlParserInputBufferCreateMem(c.bytes(at, n), n, static_cast<xmlCharEncoding>(c.integer())));
     }},
    {"_xmlParserInputBufferCreateStatic", [](Call& c) {
         const uint32_t at = c.word();
         const int n = c.integer();
         keepBuffer(c, xmlParserInputBufferCreateStatic(c.bytes(at, n), n, static_cast<xmlCharEncoding>(c.integer())));
     }},
    {"_xmlParserInputBufferCreateFd", [](Call& c) {
         const int fd = c.integer();
         keepBuffer(c, xmlParserInputBufferCreateFd(fd, static_cast<xmlCharEncoding>(c.integer())));
     }},
    {"_xmlParserInputBufferCreateFile", [](Call& c) {
         const uint32_t handle = c.word();
         FILE* f = c.b.stream && handle ? c.b.stream(handle) : nullptr;
         keepBuffer(c, f ? xmlParserInputBufferCreateFile(f, static_cast<xmlCharEncoding>(c.integer())) : nullptr);
     }},
    {"_xmlParserInputBufferCreateFilename", [](Call& c) { inputByName(c, xmlParserInputBufferCreateFilename); }},
    {"___xmlParserInputBufferCreateFilename", [](Call& c) { inputByName(c, __xmlParserInputBufferCreateFilename); }},
    {"___xmlOutputBufferCreateFilename", [](Call& c) {
         const std::string path = hostPath(c.chars());
         const uint32_t encoder = c.word();
         const int compression = c.integer();
         Handle* h = newOutput(c, __xmlOutputBufferCreateFilename(path.c_str(), encoderOf(c.b, encoder), compression),
                               nullptr, encoder);
         c.ret(h ? h->guest : 0);
     }},
    {"_xmlParserInputBufferCreateIO", [](Call& c) {
         std::unique_ptr<GuestIo> io = readerIo(c);
         const auto encoding = static_cast<xmlCharEncoding>(c.integer());
         keepBuffer(c, io->move ? xmlParserInputBufferCreateIO(readFromGuest, closeGuest, io.get(), encoding) : nullptr,
                    std::move(io));
     }},
    {"_xmlFreeParserInputBuffer", [](Call& c) {
         // Which closes it, and the struct goes with that.
         if (Handle* h = bufferAt(c.b, c.word())) xmlFreeParserInputBuffer(static_cast<xmlParserInputBufferPtr>(h->host));
     }},
    {"_xmlParserInputBufferRead", [](Call& c) {
         onBuffer(c, [&](xmlParserInputBufferPtr in) { return xmlParserInputBufferRead(in, c.integer()); });
     }},
    {"_xmlParserInputBufferGrow", [](Call& c) {
         onBuffer(c, [&](xmlParserInputBufferPtr in) { return xmlParserInputBufferGrow(in, c.integer()); });
     }},
    {"_xmlParserInputBufferPush", [](Call& c) {
         onBuffer(c, [&](xmlParserInputBufferPtr in) {
             const int n = c.integer();
             const char* bytes = c.bytes(c.word(), n);
             return bytes ? xmlParserInputBufferPush(in, n, bytes) : n < 0 ? 0 : -1;
         });
     }},
    {"_xmlOutputBufferWriteEscape", [](Call& c) {
         Handle* h = output(c);
         const xmlChar* text = c.text();
         const uint32_t escape = c.word();
         if (!h || !text) return c.ret(-1);
         const uint32_t outer = std::exchange(t_escape, escape);
         int rc = 0;
         onOutput(c, h, [&](xmlOutputBufferPtr out) {
             rc = xmlOutputBufferWriteEscape(out, text, escape ? escapeByGuest : nullptr);
         });
         t_escape = outer;
         c.ret(rc);
     }},

    // ---- how a name is opened
    {"_xmlRegisterInputCallbacks", registerWay<false>},
    {"_xmlRegisterOutputCallbacks", registerWay<true>},
    {"_xmlPopInputCallbacks", popWay<false>},
    {"_xmlPopOutputCallbacks", popWay<true>},
    {"_xmlCleanupInputCallbacks", clearWays<false>},
    {"_xmlCleanupOutputCallbacks", clearWays<true>},
    {"_xmlRegisterDefaultInputCallbacks", ownWays<false>},
    {"_xmlRegisterDefaultOutputCallbacks", ownWays<true>},
    {"_xmlRegisterHTTPPostCallbacks", [](Call&) {
         // Only a document saved to a server's address is any different after.
         static std::once_flag once;
         std::call_once(once, [] {
             askGuestFirst();
             xmlRegisterHTTPPostCallbacks();
         });
     }},
    {"_xmlParserInputBufferCreateFilenameDefault", createBy<kInputCreate, false>},
    {"_xmlOutputBufferCreateFilenameDefault", createBy<kOutputCreate, false>},
    {"_xmlThrDefParserInputBufferCreateFilenameDefault", createBy<kInputCreate, true>},
    {"_xmlThrDefOutputBufferCreateFilenameDefault", createBy<kOutputCreate, true>},
    {"___xmlParserInputBufferCreateFilenameValue", addressOf<kInputCreate>},
    {"___xmlOutputBufferCreateFilenameValue", addressOf<kOutputCreate>},
    {"_xmlCheckFilename", [](Call& c) {
         const char* name = c.chars();
         c.ret(xmlCheckFilename(name ? hostPath(name).c_str() : nullptr));
     }},
    {"_xmlFileMatch", fileMatch<xmlFileMatch>},
    {"_xmlFileOpen", fileOpen<xmlFileOpen>},
    {"_xmlFileRead", fileRead<xmlFileRead>},
    {"_xmlFileClose", fileClose<xmlFileClose>},
    {"_xmlIOHTTPMatch", fileMatch<xmlIOHTTPMatch>},
    {"_xmlIOHTTPOpen", fileOpen<xmlIOHTTPOpen>},
    {"_xmlIOHTTPRead", fileRead<xmlIOHTTPRead>},
    {"_xmlIOHTTPClose", fileClose<xmlIOHTTPClose>},
    {"_xmlIOHTTPOpenW", [](Call& c) {
         const char* name = c.chars();
         c.hold(What::File, xmlIOHTTPOpenW(name, c.integer()));
     }},
    {"_xmlIOFTPMatch", fileMatch<xmlIOFTPMatch>},
    {"_xmlIOFTPOpen", fileOpen<xmlIOFTPOpen>},
    {"_xmlIOFTPRead", fileRead<xmlIOFTPRead>},
    {"_xmlIOFTPClose", fileClose<xmlIOFTPClose>},
    {"_xmlNormalizeWindowsPath", [](Call& c) { c.give(xmlNormalizeWindowsPath(c.text())); }},
    {"_xmlParserGetDirectory", [](Call& c) {
         const char* name = c.chars();
         c.give(BAD_CAST xmlParserGetDirectory(name ? hostPath(name).c_str() : nullptr));
     }},

    // ---- inputs
    {"_xmlNewInputStream", [](Call& c) { giveInput(c, withAny(c, ctxt(c), xmlNewInputStream)); }},
    {"_xmlNewStringInputStream", [](Call& c) {
         Ctxt* x = ctxt(c);
         const xmlChar* text = c.text();
         giveInput(c, withAny(c, x, [&](xmlParserCtxtPtr p) { return xmlNewStringInputStream(p, text); }));
     }},
    {"_xmlNewInputFromFile", [](Call& c) {
         Ctxt* x = ctxt(c);
         const char* name = c.chars();
         const std::string path = hostPath(name);
         giveInput(c, withAny(c, x, [&](xmlParserCtxtPtr p) {
             return opening(c, path, [&] { return xmlNewInputFromFile(p, name ? path.c_str() : nullptr); });
         }));
     }},
    {"_xmlNewEntityInputStream", [](Call& c) {
         Ctxt* x = ctxt(c);
         auto* entity = static_cast<xmlEntityPtr>(c.linked(kEntityOnly));
         giveInput(c, withAny(c, x, [&](xmlParserCtxtPtr p) { return xmlNewEntityInputStream(p, entity); }));
     }},
    {"_xmlNewIOInputStream", [](Call& c) {
         Ctxt* x = ctxt(c);
         xmlParserInputBufferPtr buffer = takeBuffer(c.b, c.word());
         const auto encoding = static_cast<xmlCharEncoding>(c.integer());
         giveInput(c, buffer ? withAny(c, x, [&](xmlParserCtxtPtr p) { return xmlNewIOInputStream(p, buffer, encoding); })
                             : nullptr);
     }},
    {"_xmlFreeInputStream", [](Call& c) {
         Handle* h = c.handle(What::Input);
         if (!h || !h->host) return;
         const uint32_t at = h->guest;
         c.b.readInput(*h->view);
         xmlFreeInputStream(static_cast<xmlParserInputPtr>(h->host));
         // Gone already, unless it was over nothing.
         if (!c.b.ended) c.b.drop(c.b.handleOf(at, What::Input));
     }},
    {"_xmlPushInput", pushInput<xmlPushInput>},
    {"_inputPush", pushInput<inputPush>},
    {"_inputPop", [](Call& c) {
         Ctxt* x = ctxt(c);
         if (!x) return c.ret(0);
         xmlParserInputPtr in = with(c, *x, inputPop);
         if (c.b.ended || !in) return c.ret(0);
         const auto depth = static_cast<size_t>(x->host->inputNr);
         InputView* place = depth < x->inputs.size() && x->inputs[depth].host == in ? &x->inputs[depth] : nullptr;
         Handle* h = c.b.keepInput(in, place);
         if (h) h->borrowed = false;
         c.ret(h ? h->guest : 0);
     }},
    {"_xmlPopInput", part<xmlPopInput>},
    {"_xmlParserInputRead", [](Call& c) {
         onInput(c, [&](xmlParserInputPtr in) { return xmlParserInputRead(in, c.integer()); });
     }},
    {"_xmlParserInputGrow", [](Call& c) {
         onInput(c, [&](xmlParserInputPtr in) { return xmlParserInputGrow(in, c.integer()); });
     }},
    {"_xmlParserInputShrink", [](Call& c) {
         onInput(c, [&](xmlParserInputPtr in) {
             xmlParserInputShrink(in);
             return 0;
         });
     }},
    {"_xmlSwitchInputEncoding", [](Call& c) {
         Ctxt* x = ctxt(c);
         InputView* v = inputAt(c.b, c.word());
         xmlCharEncodingHandlerPtr h = encoderOf(c.b, c.word());
         if (!x || !v || !h) return c.ret(-1);
         c.ret(with(c, *x, [&](xmlParserCtxtPtr p) { return xmlSwitchInputEncoding(p, v->host, h); }));
         if (!c.b.ended) c.b.showInput(*v);
     }},
    {"_xmlCheckHTTPInput", [](Call& c) {
         Ctxt* x = ctxt(c);
         const uint32_t at = c.word();
         InputView* v = inputAt(c.b, at);
         c.ret(v && withAny(c, x, [&](xmlParserCtxtPtr p) { return xmlCheckHTTPInput(p, v->host); }) ? at : 0);
     }},

    // ---- entities outside the document
    {"_xmlSetExternalEntityLoader", [](Call& c) {
         static std::once_flag once;
         std::call_once(once, [] {
             g_loader = xmlGetExternalEntityLoader();
             xmlSetExternalEntityLoader(loadForGuest);
         });
         c.b.entity_loader = c.word();
     }},
    {"_xmlGetExternalEntityLoader", [](Call& c) {
         c.ret(c.b.entity_loader ? c.b.entity_loader : c.b.trap(kOwnLoader));
     }},
    {kOwnLoader, [](Call& c) { loadBy(c, g_loader ? g_loader : xmlGetExternalEntityLoader()); }},
    {"_xmlNoNetExternalEntityLoader", [](Call& c) { loadBy(c, xmlNoNetExternalEntityLoader); }},
    {"_xmlLoadExternalEntity", [](Call& c) { loadBy(c, xmlLoadExternalEntity); }},
    {"_xmlSetEntityReferenceFunc", [](Call& c) {
         c.b.entity_reference = c.word();
         xmlSetEntityReferenceFunc(onReference);
     }},

    // ---- contexts
    {"_xmlCreateEntityParserCtxt", [](Call& c) {
         const char* url = c.chars();
         const xmlChar* id = c.text();
         const char* base = c.chars();
         const std::string path = hostPath(url), from = hostPath(base);
         Ctxt* x = c.b.newCtxt(opening(c, path, [&] {
             return xmlCreateEntityParserCtxt(url ? BAD_CAST path.c_str() : nullptr, id, base ? BAD_CAST from.c_str() : nullptr);
         }));
         c.ret(x ? x->guest : 0);
     }},
    {"_xmlInitParserCtxt", [](Call& c) {
         const uint32_t at = c.word();
         if (Ctxt* x = c.b.ctxtAt(at)) return c.ret(with(c, *x, xmlInitParserCtxt));
         c.ret(c.holds(at, kCtxtSize) && c.b.newCtxt(xmlNewParserCtxt(), at) ? 0 : -1);
     }},
    {"_xmlSetupParserForBuffer", [](Call& c) {
         Ctxt* x = ctxt(c);
         const xmlChar* text = c.text();
         const char* name = c.chars();
         if (x) with(c, *x, [&](xmlParserCtxtPtr p) { xmlSetupParserForBuffer(p, text, name); });
     }},
    {"_xmlGetFeaturesList", [](Call& c) {
         const uint32_t size_at = c.word(), to = c.word();
         const char* names[64];
         int n = static_cast<int>(std::size(names));
         const int all = xmlGetFeaturesList(&n, names);
         if (!c.holds(size_at, 4) || !to) return c.ret(all);
         const int room = c.m().read<int32_t>(size_at);
         if (room < 0 || room >= 1000) return c.ret(-1);
         n = std::min(room, n);
         c.m().write<int32_t>(size_at, n);
         for (int i = 0; i < n && c.holds(to + 4 * i, 4); ++i) c.m().write<uint32_t>(to + 4 * i, c.b.lendStatic(BAD_CAST names[i]));
         c.ret(all);
     }},
    {"_xmlGetFeature", [](Call& c) {
         Ctxt* x = ctxt(c);
         const char* name = c.chars();
         const uint32_t to = c.word(), at = x && to ? featureAt(c, *x, name) : 0;
         if (!at) return c.ret(-1);
         writeTo(c, to, c.m().read<uint32_t>(at));
         c.ret(0);
     }},
    {"_xmlSetFeature", [](Call& c) {
         Ctxt* x = ctxt(c);
         const char* name = c.chars();
         const uint32_t from = c.word(), at = x && c.holds(from, 4) ? featureAt(c, *x, name) : 0;
         if (!at) return c.ret(-1);
         const uint32_t word = c.m().read<uint32_t>(from);
         c.m().write<uint32_t>(at, word);
         if (at == x->guest + 32) x->host->html = static_cast<int>(word);
         c.b.readCtxt(*x);
         c.ret(0);
     }},
    {"_xmlInitNodeInfoSeq", [](Call& c) {
         const uint32_t at = c.word();
         if (c.holds(at, 12)) memset(c.m().host(at), 0, 12);
     }},
    {"_xmlClearNodeInfoSeq", [](Call& c) {
         const uint32_t at = c.word();
         if (!c.holds(at, 12)) return;
         if (Ctxt* x = c.b.ctxtAt(at - 72)) {
             xmlClearNodeInfoSeq(&x->host->node_seq);
             x->infos = x->infos_shown = 0;
         }
         if (const uint32_t buffer = c.m().read<uint32_t>(at + 8)) c.b.heap.free(buffer);
         memset(c.m().host(at), 0, 12);
     }},
    {"_xmlParserAddNodeInfo", [](Call& c) {
         Ctxt* x = ctxt(c);
         const uint32_t at = c.word();
         if (!x || !c.holds(at, 20)) return;
         uint32_t w[5];
         memcpy(w, c.m().host(at), sizeof w);
         Slot* s = c.b.find(w[0], kAnyNode);
         const xmlParserNodeInfo info = {s ? static_cast<xmlNodePtr>(s->host) : nullptr, w[1], w[2], w[3], w[4]};
         if (!info.node) return;
         xmlParserAddNodeInfo(x->host, const_cast<xmlParserNodeInfo*>(&info));
         x->infos_shown = 0;
         c.b.showInfos(*x);
     }},
    {"_xmlParserFindNodeInfo", [](Call& c) {
         Ctxt* x = ctxt(c);
         xmlNodePtr n = c.node();
         if (!x || !n) return c.ret(0);
         c.b.showInfos(*x);
         const xmlParserNodeInfo* info = xmlParserFindNodeInfo(x->host, n);
         c.ret(info && x->infos ? x->infos + 20 * static_cast<uint32_t>(info - x->host->node_seq.buffer) : 0);
     }},
    {"_xmlParserFindNodeInfoIndex", [](Call& c) {
         const uint32_t at = c.word(), node = c.word();
         if (!c.holds(at, 12) || !node) return c.ret(-1);
         if (Ctxt* x = c.b.ctxtAt(at - 72)) {
             Slot* s = c.b.find(node, kAnyNode);
             return c.ret(static_cast<uint32_t>(
                 xmlParserFindNodeInfoIndex(&x->host->node_seq, s ? static_cast<xmlNodePtr>(s->host) : nullptr)));
         }
         // One of the program's own, in order of the addresses it knows.
         const uint32_t n = c.m().read<uint32_t>(at + 4), buffer = c.m().read<uint32_t>(at + 8);
         uint32_t i = 0;
         while (i < n && c.holds(buffer + 20 * i, 4) && c.m().read<uint32_t>(buffer + 20 * i) < node) ++i;
         c.ret(i);
     }},

    // ---- a piece of a document
    {"_xmlParseBalancedChunkMemory", [](Call& c) {
         c.edit();
         xmlDocPtr doc = c.doc();
         const uint32_t sax = c.word(), user = c.word();
         const int depth = c.integer();
         const xmlChar* text = c.text();
         c.ret(withTable(c, sax, user, c.word(), [&](xmlSAXHandlerPtr table, void* data, xmlNodePtr* list) {
             return xmlParseBalancedChunkMemory(doc, table, data, depth, text, list);
         }));
     }},
    {"_xmlParseBalancedChunkMemoryRecover", [](Call& c) {
         c.edit();
         xmlDocPtr doc = c.doc();
         const uint32_t sax = c.word(), user = c.word();
         const int depth = c.integer();
         const xmlChar* text = c.text();
         const uint32_t list_at = c.word();
         const int recover = c.integer();
         c.ret(withTable(c, sax, user, list_at, [&](xmlSAXHandlerPtr table, void* data, xmlNodePtr* list) {
             return xmlParseBalancedChunkMemoryRecover(doc, table, data, depth, text, list, recover);
         }));
     }},
    {"_xmlParseExternalEntity", [](Call& c) {
         c.edit();
         xmlDocPtr doc = c.doc();
         const uint32_t sax = c.word(), user = c.word();
         const int depth = c.integer();
         const char* url = c.chars();
         const xmlChar* id = c.text();
         const std::string path = hostPath(url);
         c.ret(withTable(c, sax, user, c.word(), [&](xmlSAXHandlerPtr table, void* data, xmlNodePtr* list) {
             return xmlParseExternalEntity(doc, table, data, depth, url ? BAD_CAST path.c_str() : nullptr, id, list);
         }));
     }},
    {"_xmlParseCtxtExternalEntity", [](Call& c) {
         Ctxt* x = ctxt(c);
         const char* url = c.chars();
         const xmlChar* id = c.text();
         const uint32_t list_at = c.word();
         const std::string path = hostPath(url);
         if (!x) return c.ret(-1);
         xmlNodePtr list = nullptr;
         c.ret(with(c, *x, [&](xmlParserCtxtPtr p) {
             return xmlParseCtxtExternalEntity(p, url ? BAD_CAST path.c_str() : nullptr, id, &list);
         }));
         if (!c.b.ended) writeTo(c, list_at, c.b.guestOf(list));
     }},
    {"_xmlParseExtParsedEnt", [](Call& c) {
         Ctxt* x = ctxt(c);
         c.ret(x ? with(c, *x, xmlParseExtParsedEnt) : -1);
     }},
    {"_xmlParseEntity", [](Call& c) {
         const char* name = c.chars();
         const std::string path = hostPath(name);
         c.show(named(opening(c, path, [&] { return xmlParseEntity(name ? path.c_str() : nullptr); }), name, path));
     }},
    {"_xmlSAXParseEntity", [](Call& c) {
         const uint32_t sax = c.word();
         const char* name = c.chars();
         const std::string path = hostPath(name);
         if (!sax) return c.show(named(xmlParseEntity(name ? path.c_str() : nullptr), name, path));
         Ctxt* x = c.b.newCtxt(xmlCreateFileParserCtxt(name ? path.c_str() : nullptr));
         if (!x) return c.ret(0);
         Once once(c, x, sax);
         once.user(0);
         with(c, *x, xmlParseExtParsedEnt);
         c.show(once.taken(c.b.ended || x->host->wellFormed));
     }},
    {"_xmlIOParseDTD", [](Call& c) {
         const uint32_t sax = c.word();
         xmlParserInputBufferPtr buffer = takeBuffer(c.b, c.word());
         const auto encoding = static_cast<xmlCharEncoding>(c.integer());
         if (!buffer) return c.ret(0);
         if (!sax) return c.show(xmlIOParseDTD(nullptr, buffer, encoding));
         Ctxt* x = c.b.newCtxt(xmlNewParserCtxt());
         parseDtd(c, x, sax, encoding, x ? xmlNewIOInputStream(x->host, buffer, XML_CHAR_ENCODING_NONE) : nullptr,
                  BAD_CAST "none", BAD_CAST "none");
     }},
    {"_xmlSAXParseDTD", [](Call& c) {
         const uint32_t sax = c.word();
         const xmlChar* external = c.text();
         const char* name = c.chars();
         const std::string path = hostPath(name);
         const xmlChar* system = name ? BAD_CAST path.c_str() : nullptr;
         if (!sax) return c.show(xmlParseDTD(external, system));
         if (!external && !system) return c.ret(0);
         Ctxt* x = c.b.newCtxt(xmlNewParserCtxt());
         if (!x) return c.ret(0);
         // By the table's own function for that.
         const uint32_t own = useTable(c, *x, sax, true);
         c.b.readCtxt(*x);
         xmlSAXHandlerPtr table = x->host->sax;
         xmlParserInputPtr in = table->resolveEntity ? table->resolveEntity(x->host->userData, external, system) : nullptr;
         if (c.b.ended) return;
         c.m().write<uint32_t>(x->guest, own);
         if (in) return parseDtd(c, x, sax, XML_CHAR_ENCODING_NONE, in, external, system);
         c.b.freeCtxt(*x);
         c.ret(0);
     }},

    // ---- the parser's parts
    {"_namePush", [](Call& c) {
         Ctxt* x = ctxt(c);
         const xmlChar* name = c.text();
         c.ret(x ? with(c, *x, [&](xmlParserCtxtPtr p) { return namePush(p, name); }) : -1);
     }},
    {"_namePop", part<namePop>},
    {"_nodePush", [](Call& c) {
         Ctxt* x = ctxt(c);
         xmlNodePtr n = c.node();
         c.ret(x ? with(c, *x, [&](xmlParserCtxtPtr p) { return nodePush(p, n); }) : 0);
     }},
    {"_nodePop", [](Call& c) {
         Ctxt* x = ctxt(c);
         c.show(x ? with(c, *x, nodePop) : nullptr);
     }},
    {"_xmlCheckLanguageID", is<xmlCheckLanguageID>, true},
    {"_xmlCopyChar", [](Call& c) {
         const int n = c.integer();
         const uint32_t to = c.word();
         c.ret(c.holds(to, 6) ? xmlCopyChar(n, c.m().host(to), c.integer()) : 0);
     }},
    {"_xmlCopyCharMultiByte", [](Call& c) {
         const uint32_t to = c.word();
         c.ret(c.holds(to, 6) ? xmlCopyCharMultiByte(c.m().host(to), c.integer()) : 0);
     }},
    {"_xmlCurrentChar", [](Call& c) {
         Ctxt* x = ctxt(c);
         const uint32_t to = c.word();
         int n = 0;
         const int got = x && c.holds(to, 4) ? with(c, *x, [&](xmlParserCtxtPtr p) { return xmlCurrentChar(p, &n); }) : 0;
         writeTo(c, to, static_cast<uint32_t>(n));
         c.ret(got);
     }},
    {"_xmlStringCurrentChar", [](Call& c) {
         Ctxt* x = ctxt(c);
         const xmlChar* text = c.text();
         const uint32_t to = c.word();
         int n = 0;
         const int got = text && c.holds(to, 4) ? withAny(c, x, [&](xmlParserCtxtPtr p) { return xmlStringCurrentChar(p, text, &n); })
                                                : 0;
         writeTo(c, to, static_cast<uint32_t>(n));
         c.ret(got);
     }},
    {"_xmlErrMemory", [](Call& c) {
         Ctxt* x = ctxt(c);
         const char* extra = c.chars();
         withAny(c, x, [&](xmlParserCtxtPtr p) { noMemory(p, extra); });
     }},
    {"_xmlNextChar", part<xmlNextChar>},
    {"_xmlSkipBlankChars", part<xmlSkipBlankChars>},
    {"_xmlSplitQName", [](Call& c) {
         Ctxt* x = ctxt(c);
         const xmlChar* name = c.text();
         partWithText<xmlChar*>(c, x, c.word(), [&](xmlParserCtxtPtr p, xmlChar** prefix) { return xmlSplitQName(p, name, prefix); });
     }},
    {"_xmlParseAttValue", part<xmlParseAttValue>},
    {"_xmlParseAttribute", [](Call& c) {
         Ctxt* x = ctxt(c);
         partWithText<const xmlChar*>(c, x, c.word(), xmlParseAttribute);
     }},
    {"_xmlParseAttributeListDecl", part<xmlParseAttributeListDecl>},
    {"_xmlParseAttributeType", partWithValues<xmlParseAttributeType>},
    {"_xmlParseEnumeratedType", partWithValues<xmlParseEnumeratedType>},
    {"_xmlParseEnumerationType", part<xmlParseEnumerationType>},
    {"_xmlParseNotationType", part<xmlParseNotationType>},
    {"_xmlParseCDSect", part<xmlParseCDSect>},
    {"_xmlParseCharData", part<xmlParseCharData>},
    {"_xmlParseCharRef", part<xmlParseCharRef>},
    {"_xmlParseComment", part<xmlParseComment>},
    {"_xmlParseContent", part<xmlParseContent>},
    {"_xmlParseDefaultDecl", [](Call& c) {
         Ctxt* x = ctxt(c);
         partWithText<int>(c, x, c.word(), xmlParseDefaultDecl);
     }},
    {"_xmlParseDocTypeDecl", part<xmlParseDocTypeDecl>},
    {"_xmlParseElement", part<xmlParseElement>},
    {"_xmlParseElementChildrenContentDecl", part<xmlParseElementChildrenContentDecl>},
    {"_xmlParseElementMixedContentDecl", part<xmlParseElementMixedContentDecl>},
    {"_xmlParseElementContentDecl", [](Call& c) {
         Ctxt* x = ctxt(c);
         const xmlChar* name = c.text();
         const uint32_t to = c.word();
         if (!x) return c.ret(-1);
         xmlElementContentPtr content = nullptr;
         c.ret(with(c, *x, [&](xmlParserCtxtPtr p) { return xmlParseElementContentDecl(p, name, &content); }));
         if (!c.b.ended) writeTo(c, to, giveContent(c, x->host->myDoc, content));
     }},
    {"_xmlParseElementDecl", part<xmlParseElementDecl>},
    {"_xmlParseEncName", part<xmlParseEncName>},
    {"_xmlParseEncodingDecl", part<xmlParseEncodingDecl>},
    {"_xmlParseEndTag", part<xmlParseEndTag>},
    {"_xmlParseEntityDecl", part<xmlParseEntityDecl>},
    {"_xmlParseEntityRef", part<xmlParseEntityRef>},
    {"_xmlParseEntityValue", [](Call& c) {
         Ctxt* x = ctxt(c);
         partWithText<xmlChar*>(c, x, c.word(), xmlParseEntityValue);
     }},
    {"_xmlParseExternalID", [](Call& c) {
         Ctxt* x = ctxt(c);
         const uint32_t to = c.word();
         const int strict = c.integer();
         partWithText<xmlChar*>(c, x, to, [&](xmlParserCtxtPtr p, xmlChar** id) { return xmlParseExternalID(p, id, strict); });
     }},
    {"_xmlParseExternalSubset", part<xmlParseExternalSubset>},
    {"_xmlParseMarkupDecl", part<xmlParseMarkupDecl>},
    {"_xmlParseMisc", part<xmlParseMisc>},
    {"_xmlParseName", part<xmlParseName>},
    {"_xmlParseNmtoken", part<xmlParseNmtoken>},
    {"_xmlParseNotationDecl", part<xmlParseNotationDecl>},
    {"_xmlParsePEReference", part<xmlParsePEReference>},
    {"_xmlParsePI", part<xmlParsePI>},
    {"_xmlParsePITarget", part<xmlParsePITarget>},
    {"_xmlParsePubidLiteral", part<xmlParsePubidLiteral>},
    {"_xmlParseReference", part<xmlParseReference>},
    {"_xmlParseSDDecl", part<xmlParseSDDecl>},
    {"_xmlParseStartTag", part<xmlParseStartTag>},
    {"_xmlParseSystemLiteral", part<xmlParseSystemLiteral>},
    {"_xmlParseTextDecl", part<xmlParseTextDecl>},
    {"_xmlParseVersionInfo", part<xmlParseVersionInfo>},
    {"_xmlParseVersionNum", part<xmlParseVersionNum>},
    {"_xmlParseXMLDecl", part<xmlParseXMLDecl>},
    {"_xmlParserHandlePEReference", part<xmlParserHandlePEReference>},
    {"_xmlDecodeEntities", oldPart},
    {"_xmlHandleEntity", oldPart},
    {"_xmlNamespaceParseNCName", oldPart},
    {"_xmlNamespaceParseNSDef", oldPart},
    {"_xmlNamespaceParseQName", oldPart},
    {"_xmlParseNamespace", oldPart},
    {"_xmlParseQuotedString", oldPart},
    {"_xmlParserHandleReference", oldPart},
    {"_xmlScanName", oldPart},

    // ---- HTML
    {"_htmlInitAutoClose", nothing, true},
    {"_htmlTagLookup", [](Call& c) { showElemDesc(c, htmlTagLookup(c.text())); }},
    {"_htmlEntityLookup", [](Call& c) { showEntityDesc(c, htmlEntityLookup(c.text())); }},
    {"_htmlEntityValueLookup", [](Call& c) { showEntityDesc(c, htmlEntityValueLookup(c.word())); }},
    {"_htmlAttrAllowed", is<htmlAttrAllowed>},
    {"_htmlElementAllowedHere", is<htmlElementAllowedHere>},
    {"_htmlElementStatusHere", is<htmlElementStatusHere>},
    {"_htmlNodeStatus", [](Call& c) {
         xmlNodePtr n = c.node();
         c.b.pullUp(n);
         if (n) c.b.pullProps(n);
         c.ret(n ? static_cast<uint32_t>(htmlNodeStatus(n, c.integer())) : 0);
     }},
    {"_htmlAutoCloseTag", [](Call& c) {
         xmlDocPtr doc = c.doc();
         const xmlChar* name = c.text();
         xmlNodePtr n = c.node();
         c.b.pullTree(n);
         c.ret(htmlAutoCloseTag(doc, name, n));
     }},
    {"_htmlHandleOmittedElem", [](Call& c) {
         c.b.omitted_changed = true;
         c.ret(htmlHandleOmittedElem(c.integer()));
     }},
    {"_htmlParseCharRef", part<htmlParseCharRef>},
    {"_htmlParseElement", part<htmlParseElement>},
    {"_htmlParseEntityRef", [](Call& c) {
         Ctxt* x = ctxt(c);
         const uint32_t to = c.word();
         if (!x) return c.ret(0);
         const xmlChar* name = nullptr;
         const htmlEntityDesc* got = with(c, *x, [&](xmlParserCtxtPtr p) { return htmlParseEntityRef(p, &name); });
         if (c.b.ended) return;
         writeTo(c, to, parsersText(c, *x, name));
         showEntityDesc(c, got);
     }},
    {"_UTF8ToHtml", [](Call& c) { convertLatin(c, UTF8ToHtml); }},
    {"_htmlEncodeEntities", [](Call& c) {
         c.at = 4;
         thread_local int quote;
         quote = c.integer();
         c.at = 0;
         convertLatin(c, [](unsigned char* out, int* room, const unsigned char* in, int* size) {
             return htmlEncodeEntities(out, room, in, size, quote);
         });
     }},

    // ---- the reader over one
    {"_xmlNewTextReader", [](Call& c) {
         Handle* in = bufferAt(c.b, c.word());
         if (!in) return c.ret(0);
         newReader(c, xmlNewTextReader(static_cast<xmlParserInputBufferPtr>(in->host), c.chars()));
     }},
    {"_xmlTextReaderSetup", [](Call& c) {
         Handle* h = c.handle(What::Reader);
         xmlParserInputBufferPtr in = takeBuffer(c.b, c.word());
         const char* url = c.chars();
         const char* encoding = c.chars();
         c.ret(h ? xmlTextReaderSetup(static_cast<xmlTextReaderPtr>(h->host), in, url, encoding, c.integer()) : -1);
     }},
    {"_xmlTextReaderGetRemainder", [](Call& c) {
         Handle* h = c.handle(What::Reader);
         xmlParserInputBufferPtr in = h ? xmlTextReaderGetRemainder(static_cast<xmlTextReaderPtr>(h->host)) : nullptr;
         Handle* known = in ? c.b.handleFor(in, What::InputBuffer) : nullptr;
         if (!known) {
             keepBuffer(c, in);
             return;
         }
         known->borrowed = false;
         showBuffer(c.b, *known);
         c.ret(known->guest);
     }},
};

}  // namespace

}  // namespace ios32
