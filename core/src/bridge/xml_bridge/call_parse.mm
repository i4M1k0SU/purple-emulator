// Part of core/src/bridge/xml_bridge.mm: the parsers, and libxml2's own handlers called from the guest's.

namespace ios32 {

namespace {

// ---- where a document comes from

// The guest's read and close callbacks, as an xmlInputReadCallback's.
int readFromGuest(void* p, char* buffer, int n) {
    Home home;
    auto* io = static_cast<GuestIo*>(p);
    XmlState& b = *io->bridge;
    if (b.ended || !t_op || !io->move || n <= 0) return n <= 0 ? 0 : -1;
    const uint32_t at = b.heap.alloc(static_cast<uint32_t>(n));
    if (!at) return -1;
    uint32_t got = 0;
    const bool ok = b.enter(io->move, {io->context, at, static_cast<uint32_t>(n)}, &got);
    if (b.ended) return -1;
    const int count = std::min(static_cast<int>(got), n);
    if (ok && count > 0) memcpy(buffer, b.memory().host(at), static_cast<size_t>(count));
    b.heap.free(at);
    return ok ? count : -1;
}
int closeGuest(void* p) {
    Home home;
    auto* io = static_cast<GuestIo*>(p);
    if (io->bridge->ended || !t_op || !io->close) return 0;
    uint32_t got = 0;
    io->bridge->enter(io->close, {io->context}, &got);
    return static_cast<int>(got);
}
std::unique_ptr<GuestIo> readerIo(Call& c) {
    auto io = std::make_unique<GuestIo>();
    io->bridge = &c.b;
    io->move = c.word();
    io->close = c.word();
    io->context = c.word();
    return io;
}

bool isRemote(const std::string& path) {
    return !path.compare(0, 7, "http://") || !path.compare(0, 6, "ftp://");
}

// A call that opens a document by its name. The guest's other threads run
// while a server is waited for, as they did on the device.
template <class F>
auto opening(Call& c, const std::string& path, F&& f) {
    if (!isRemote(path)) return f();
    c.op->away();
    auto got = f();
    c.op->back();
    return got;
}

// A document says where it was read from, which is what the guest called it
// where the host has the file under another name.
xmlDocPtr named(xmlDocPtr doc, const char* name, const std::string& path) {
    if (!doc || !name || path == name || !doc->URL) return doc;
    if (!doc->dict || xmlDictOwns(doc->dict, doc->URL) != 1) xmlFree(const_cast<xmlChar*>(doc->URL));
    doc->URL = xmlPathToURI(BAD_CAST name);
    return doc;
}

// ---- with a context

// A call that parses with a context, or changes one: what the guest wrote in
// it is read before, and what the call did to it written after.
template <class F>
auto with(XmlState& b, Ctxt& x, F&& f) {
    b.readCtxt(x);
    x.running = x.host;
    const xmlSAXHandler was = x.host->sax ? *x.host->sax : xmlSAXHandler{};
    auto finish = [&] {
        if (b.ended) return;
        x.running = x.host;
        b.showSax(x, was);
        b.showOpen(x);
        b.showCtxt(x);
        if (!x.stranger && x.host->record_info) b.showInfos(x);
    };
    if constexpr (std::is_void_v<decltype(f(x.host))>) {
        f(x.host);
        finish();
    } else {
        auto got = f(x.host);
        finish();
        return got;
    }
}
template <class F>
auto with(Call& c, Ctxt& x, F&& f) {
    return with(c.b, x, std::forward<F>(f));
}

Ctxt* ctxt(Call& c) { return c.b.ctxtAt(c.word()); }

template <auto fn, class... A>
void onCtxt(Call& c, A... args) {
    Ctxt* x = ctxt(c);
    if (x) with(c, *x, [&](xmlParserCtxtPtr p) { return fn(p, args...); });
}

// An address the guest gave as a table of handlers, put where its context
// names one. `whole` is libxml2 using the guest's own struct for the length of
// one call; otherwise it is copied, the short one as short as it is.
uint32_t useTable(Call& c, Ctxt& x, uint32_t sax, bool whole) {
    GuestMemory& m = c.m();
    const uint32_t own = m.read<uint32_t>(x.guest);
    if (!c.holds(sax, kSaxV1Size)) return own;
    if (whole) {
        m.write<uint32_t>(x.guest, sax);
        return own;
    }
    const bool second = m.read<uint32_t>(sax + 108) == XML_SAX2_MAGIC && c.holds(sax, kSaxSize);
    std::vector<uint8_t> copy(m.host(sax), m.host(sax) + (second ? kSaxSize : kSaxV1Size));
    copy.resize(kSaxSize);
    memcpy(m.host(own), copy.data(), kSaxSize);
    return own;
}

// htmlDefaultSAXHandler is a variable, and the one an HTML parser starts from:
// what the guest wrote in it is in every context made after.
Ctxt* newHtmlCtxt(Call& c, xmlParserCtxtPtr host) {
    Ctxt* x = c.b.newCtxt(host);
    const uint32_t cells = c.op->t.cells;
    if (x && c.m().read<uint32_t>(cells + kSaxLocator)) useTable(c, *x, cells + kHtmlSax, false);
    return x;
}

// xmlSAXParse... and htmlSAXParse...: a context made for one document, parsed
// with the guest's own table, and gone.
struct Once {
    Call& c;
    Ctxt* x;
    uint32_t own = 0;

    Once(Call& call, Ctxt* ctxt, uint32_t sax) : c(call), x(ctxt) {
        if (x) own = useTable(c, *x, sax, true);
    }
    ~Once() {
        if (!x || c.b.ended) return;
        c.m().write<uint32_t>(x->guest, own);
        c.b.freeCtxt(*x);
    }
    void user(uint32_t word) { c.m().write<uint32_t>(x->guest + 4, word); }
    // The document, taken from the context.
    xmlDocPtr taken(bool keep) {
        if (c.b.ended) return nullptr;
        xmlDocPtr doc = x->host->myDoc;
        x->host->myDoc = nullptr;
        if (doc && c.b.slotOf(doc)) c.b.showOpen(*x, doc);
        c.b.showCtxt(*x);
        if (keep) return doc;
        xmlFreeDoc(doc);
        return nullptr;
    }
};

void saxParse(Call& c, Ctxt* x, uint32_t sax, int recovery, uint32_t data, bool nobodys = false) {
    if (!x) return c.ret(0);
    Once once(c, x, sax);
    if (nobodys && sax) once.user(0);
    if (data) c.m().write<uint32_t>(x->guest + 272, data);  // _private
    x->host->recovery = recovery;
    c.b.showCtxt(*x);
    with(c, *x, [](xmlParserCtxtPtr p) { return xmlParseDocument(p); });
    c.show(once.taken(c.b.ended || x->host->wellFormed || recovery));
}
void saxUserParse(Call& c, Ctxt* x, uint32_t sax, uint32_t user) {
    if (!x) return c.ret(-1);
    Once once(c, x, sax);
    if (user) once.user(user);
    with(c, *x, [](xmlParserCtxtPtr p) { return xmlParseDocument(p); });
    if (c.b.ended) return;
    c.ret(x->host->wellFormed ? 0 : x->host->errNo ? x->host->errNo : -1);
    once.taken(false);
}
void htmlSaxParse(Call& c, Ctxt* x, uint32_t sax, uint32_t user) {
    if (!x) return c.ret(0);
    Once once(c, x, sax);
    if (sax) once.user(user);
    with(c, *x, [](xmlParserCtxtPtr p) { return htmlParseDocument(p); });
    c.show(once.taken(true));
}
// htmlCreateDocParserCtxt, which is libxml2's own to itself: a context over a
// string, told its encoding.
Ctxt* htmlOverText(Call& c, const xmlChar* text, const char* encoding) {
    if (!text) return nullptr;
    xmlParserCtxtPtr p = htmlCreateMemoryParserCtxt(reinterpret_cast<const char*>(text), xmlStrlen(text));
    if (!p) return nullptr;
    if (encoding && p->input) {
        if (p->input->encoding) xmlFree(const_cast<xmlChar*>(p->input->encoding));
        p->input->encoding = xmlStrdup(BAD_CAST encoding);
        const xmlCharEncoding known = xmlParseCharEncoding(encoding);
        if (known != XML_CHAR_ENCODING_ERROR) xmlSwitchEncoding(p, known);
        else if (xmlCharEncodingHandlerPtr h = xmlFindCharEncodingHandler(encoding)) xmlSwitchToEncoding(p, h);
    }
    return newHtmlCtxt(c, p);
}

// An HTML read with no context of the guest's, through one all the same where
// the guest has changed the handlers they all start from.
template <class Plain, class Through>
void htmlRead(Call& c, Plain&& plain, Through&& through) {
    if (!c.m().read<uint32_t>(c.op->t.cells + kSaxLocator)) return c.show(plain());
    Ctxt* x = newHtmlCtxt(c, htmlNewParserCtxt());
    if (!x) return c.ret(0);
    xmlDocPtr doc = with(c, *x, through);
    if (c.b.ended) return;
    if (doc) c.b.showOpen(*x, doc);
    c.show(doc);
    c.b.freeCtxt(*x);
}

// xmlCtxtRead...: the document comes back out of the context.
template <class F>
void ctxtRead(Call& c, Ctxt* x, F&& f) {
    if (!x) return c.ret(0);
    xmlDocPtr doc = with(c, *x, f);
    if (c.b.ended) return;
    if (doc) c.b.showOpen(*x, doc);
    c.show(doc);
}

// A push parser: the guest's table copied into the context, its word for the
// user data in place of the context's own.
void pushCtxt(Call& c, bool html) {
    const uint32_t sax = c.word(), user = c.word(), chunk = c.word();
    const int size = c.integer();
    const char* name = c.chars();
    const char* bytes = size > 0 ? c.bytes(chunk, size) : nullptr;
    xmlParserCtxtPtr p = html ? htmlCreatePushParserCtxt(nullptr, nullptr, bytes, bytes ? size : 0, name,
                                                         static_cast<xmlCharEncoding>(c.integer()))
                              : xmlCreatePushParserCtxt(nullptr, nullptr, bytes, bytes ? size : 0, name);
    Ctxt* x = html ? newHtmlCtxt(c, p) : c.b.newCtxt(p);
    if (!x) return c.ret(0);
    if (sax) useTable(c, *x, sax, false);
    if (user) c.m().write<uint32_t>(x->guest + 4, user);
    c.b.readSax(*x);
    c.ret(x->guest);
}
template <int (*parse)(xmlParserCtxtPtr, const char*, int, int)>
void pushChunk(Call& c) {
    Ctxt* x = ctxt(c);
    const uint32_t chunk = c.word();
    const int size = c.integer(), last = c.integer();
    if (!x) return c.ret(XML_ERR_INTERNAL_ERROR);
    const char* bytes = c.bytes(chunk, size);
    c.ret(with(c, *x, [&](xmlParserCtxtPtr p) { return parse(p, bytes, bytes ? size : 0, last); }));
}

// ---- a table of handlers in the guest's memory, filled as libxml2 fills one

void writeTable(Call& c, uint32_t at, const xmlSAXHandler& table) {
    xmlSAXHandlerV1 first;
    memcpy(&first, &table, sizeof first);
    c.b.fillSax(at, first);
    if (table.initialized != XML_SAX2_MAGIC || !c.holds(at, kSaxSize)) return;
    c.m().write<uint32_t>(at + 116, saxWord(c.b, reinterpret_cast<const void*>(table.startElementNs)));
    c.m().write<uint32_t>(at + 120, saxWord(c.b, reinterpret_cast<const void*>(table.endElementNs)));
    c.m().write<uint32_t>(at + 124, 0);
}
void initTable(Call& c, bool html) {
    const uint32_t at = c.word();
    if (!c.holds(at, kSaxV1Size) || c.m().read<uint32_t>(at + 108)) return;
    xmlSAXHandler table{};
    if (html) xmlSAX2InitHtmlDefaultSAXHandler(&table);
    else xmlSAX2InitDefaultSAXHandler(&table, c.integer());
    writeTable(c, at, table);
}
void refill(Call& c, uint16_t cell, bool html) {
    c.b.needSax(c.op->t);
    xmlSAXHandler table{};
    if (html) xmlSAX2InitHtmlDefaultSAXHandler(&table);
    else xmlSAXVersion(&table, 1);
    xmlSAXHandlerV1 first;
    memcpy(&first, &table, sizeof first);
    c.b.fillSax(c.op->t.cells + cell, first);
}

// ---- libxml2's own handlers
//
// A guest's handler calls them with the context it was given, to have the
// document built as well as hearing about it, and a table can name them; so
// can a guest that builds a document by calling them itself.

template <class F>
auto handler(Call& c, F&& f) {
    Ctxt* x = ctxt(c);
    using R = decltype(f(static_cast<xmlParserCtxtPtr>(nullptr), *x));
    if (!x) {
        c.ret(0);
        if constexpr (std::is_void_v<R>) return;
        else return R{};
    }
    XmlState& b = c.b;
    b.readCtxt(*x);
    auto finish = [&] {
        b.showOpen(*x);
        b.showCtxt(*x);
    };
    if constexpr (std::is_void_v<R>) {
        f(x->running, *x);
        finish();
    } else {
        R got = f(x->running, *x);
        finish();
        return got;
    }
}

template <auto fn, class F = decltype(fn)>
struct Sax;
template <auto fn, class R, class... A>
struct Sax<fn, R (*)(void*, A...)> {
    static void answer(Call& c) {
        if constexpr (std::is_void_v<R>) {
            handler(c, [&](xmlParserCtxtPtr p, Ctxt&) {
                std::tuple<A...> args{Take<A>::from(c)...};
                std::apply([&](A... a) { fn(p, a...); }, args);
            });
        } else {
            R got = handler(c, [&](xmlParserCtxtPtr p, Ctxt&) {
                std::tuple<A...> args{Take<A>::from(c)...};
                return std::apply([&](A... a) { return fn(p, a...); }, args);
            });
            if constexpr (std::is_same_v<R, xmlEntityPtr>) c.show(got);
            else if constexpr (std::is_same_v<R, const xmlChar*>) c.ret(c.b.lend(nullptr, 0, got));
            else c.ret(got);
        }
    }
};
template <void (*fn)(void*, const xmlChar*, int)>
void saxRun(Call& c) {
    handler(c, [&](xmlParserCtxtPtr p, Ctxt&) {
        const uint32_t at = c.word();
        const int n = c.integer();
        const char* bytes = c.bytes(at, n);
        fn(p, BAD_CAST bytes, bytes ? n : 0);
    });
}

// A name as the parser has it: its dictionary's, where the parser says the
// names it passes are.
const xmlChar* parsersName(xmlParserCtxtPtr p, const xmlChar* name) {
    return name && p->dictNames && p->dict ? xmlDictLookup(p->dict, name, -1) : name;
}
std::vector<uint32_t> wordsAt(Call& c, uint32_t at, int n) {
    std::vector<uint32_t> v(n > 0 && c.holds(at, static_cast<uint32_t>(4 * n)) ? static_cast<size_t>(n) : 0);
    if (!v.empty()) memcpy(v.data(), c.m().host(at), 4 * v.size());
    return v;
}

void saxStartElementNs(Call& c) {
    handler(c, [&](xmlParserCtxtPtr p, Ctxt&) {
        const xmlChar* local = parsersName(p, c.text());
        const xmlChar* prefix = parsersName(p, c.text());
        const xmlChar* uri = parsersName(p, c.text());
        const int spaces = c.integer();
        const uint32_t spaces_at = c.word();
        const int attributes = c.integer(), defaulted = c.integer();
        const uint32_t list_at = c.word();
        std::vector<const xmlChar*> names, list;
        for (uint32_t w : wordsAt(c, spaces_at, 2 * spaces)) names.push_back(parsersName(p, c.b.textAt(w)));
        const std::vector<uint32_t> words = wordsAt(c, list_at, 5 * attributes);
        for (size_t i = 0; i < words.size(); ++i)
            // The value's two ends are addresses in one string, and are kept so.
            list.push_back(i % 5 < 3 ? parsersName(p, c.b.textAt(words[i]))
                           : words[i] ? c.m().host(words[i]) : nullptr);
        xmlSAX2StartElementNs(p, local, prefix, uri, static_cast<int>(names.size() / 2),
                              names.empty() ? nullptr : names.data(), static_cast<int>(list.size() / 5), defaulted,
                              list.empty() ? nullptr : list.data());
    });
}
void saxStartElement(Call& c) {
    handler(c, [&](xmlParserCtxtPtr p, Ctxt&) {
        const xmlChar* name = c.text();
        const uint32_t at = c.word();
        std::vector<const xmlChar*> list;
        for (uint32_t i = 0; at && c.holds(at + 8 * i, 8); ++i) {
            const uint32_t w = c.m().read<uint32_t>(at + 8 * i);
            if (!w) break;
            list.push_back(c.b.textAt(w));
            list.push_back(c.b.textAt(c.m().read<uint32_t>(at + 8 * i + 4)));
        }
        list.push_back(nullptr);
        xmlSAX2StartElement(p, name, at ? list.data() : nullptr);
    });
}

// The guest's list of an attribute's values and tree of an element's content,
// as the host's: what the two declaration handlers take.
xmlEnumerationPtr valuesFrom(Call& c, uint32_t at, std::vector<uint32_t>& blocks) {
    xmlEnumerationPtr first = nullptr;
    xmlEnumerationPtr* last = &first;
    for (int i = 0; c.holds(at, 8) && i < 65536; ++i) {
        const uint32_t name = c.m().read<uint32_t>(at + 4);
        blocks.push_back(at);
        if (name) blocks.push_back(name);
        *last = xmlCreateEnumeration(c.b.textAt(name));
        if (!*last) break;
        last = &(*last)->next;
        at = c.m().read<uint32_t>(at);
    }
    return first;
}
xmlElementContentPtr contentFrom(Call& c, xmlDocPtr doc, uint32_t at, int depth = 0) {
    GuestMemory& m = c.m();
    xmlElementContentPtr first = nullptr, last = nullptr;
    // A list of many is each in the second half of the one before.
    for (int n = 0; depth < 512 && n < 65536 && c.holds(at, 28); ++n) {
        const uint32_t name = m.read<uint32_t>(at + 8), prefix = m.read<uint32_t>(at + 24);
        // With the prefix in the name: it is taken apart again.
        std::string whole;
        if (const xmlChar* p = c.b.textAt(prefix)) whole = std::string(reinterpret_cast<const char*>(p)) + ":";
        if (const xmlChar* t = c.b.textAt(name)) whole += reinterpret_cast<const char*>(t);
        xmlElementContentPtr got = xmlNewDocElementContent(doc, name ? BAD_CAST whole.c_str() : nullptr,
                                                           static_cast<xmlElementContentType>(m.read<uint32_t>(at)));
        if (!got) break;
        got->ocur = static_cast<xmlElementContentOccur>(m.read<uint32_t>(at + 4));
        got->c1 = contentFrom(c, doc, m.read<uint32_t>(at + 12), depth + 1);
        if (got->c1) got->c1->parent = got;
        got->parent = last;
        if (last) last->c2 = got;
        else first = got;
        last = got;
        at = m.read<uint32_t>(at + 16);
    }
    return first;
}
void saxElementDecl(Call& c) {
    handler(c, [&](xmlParserCtxtPtr p, Ctxt&) {
        const xmlChar* name = c.text();
        const int type = c.integer();
        xmlElementContentPtr content = contentFrom(c, p->myDoc, c.word());
        xmlSAX2ElementDecl(p, name, type, content);
        // Called for a parser it is taken as it is, which is said by a parent
        // that is not null.
        if (content && !content->parent) xmlFreeDocElementContent(p->myDoc, content);
    });
}
void saxAttributeDecl(Call& c) {
    std::vector<uint32_t> blocks;
    handler(c, [&](xmlParserCtxtPtr p, Ctxt&) {
        const xmlChar* element = c.text();
        const xmlChar* name = c.text();
        const int type = c.integer(), def = c.integer();
        const xmlChar* value = c.text();
        xmlSAX2AttributeDecl(p, element, name, type, def, value, valuesFrom(c, c.word(), blocks));
    });
    // It takes the list over, and the guest's was the guest's heap's.
    for (uint32_t at : blocks) c.b.heap.free(at);
}

const Entry kParseEntries[] = {
    // ---- a document at once
    {"_xmlReadMemory", [](Call& c) {
         const uint32_t at = c.word();
         const int n = c.integer();
         const char* url = c.chars();
         const char* encoding = c.chars();
         c.show(xmlReadMemory(c.bytes(at, n), n, url, encoding, c.integer()));
     }},
    {"_xmlReadDoc", [](Call& c) {
         const xmlChar* text = c.text();
         const char* url = c.chars();
         const char* encoding = c.chars();
         c.show(xmlReadDoc(text, url, encoding, c.integer()));
     }},
    {"_xmlReadFile", [](Call& c) {
         const char* name = c.chars();
         const char* encoding = c.chars();
         const int options = c.integer();
         const std::string path = hostPath(name);
         c.show(named(opening(c, path, [&] { return xmlReadFile(name ? path.c_str() : nullptr, encoding, options); }),
                      name, path));
     }},
    {"_xmlReadFd", [](Call& c) {
         const int fd = c.integer();
         const char* url = c.chars();
         const char* encoding = c.chars();
         c.show(xmlReadFd(fd, url, encoding, c.integer()));
     }},
    {"_xmlReadIO", [](Call& c) {
         std::unique_ptr<GuestIo> io = readerIo(c);
         const char* url = c.chars();
         const char* encoding = c.chars();
         c.show(xmlReadIO(readFromGuest, closeGuest, io.get(), url, encoding, c.integer()));
     }},
    {"_xmlParseMemory", [](Call& c) {
         const uint32_t at = c.word();
         const int n = c.integer();
         c.show(xmlParseMemory(c.bytes(at, n), n));
     }},
    {"_xmlParseDoc", [](Call& c) { c.show(xmlParseDoc(c.text())); }},
    {"_xmlParseFile", [](Call& c) {
         const char* name = c.chars();
         const std::string path = hostPath(name);
         c.show(named(opening(c, path, [&] { return xmlParseFile(name ? path.c_str() : nullptr); }), name, path));
     }},
    {"_xmlRecoverMemory", [](Call& c) {
         const uint32_t at = c.word();
         const int n = c.integer();
         c.show(xmlRecoverMemory(c.bytes(at, n), n));
     }},
    {"_xmlRecoverDoc", [](Call& c) { c.show(xmlRecoverDoc(c.text())); }},
    {"_xmlRecoverFile", [](Call& c) {
         const char* name = c.chars();
         const std::string path = hostPath(name);
         c.show(named(opening(c, path, [&] { return xmlRecoverFile(name ? path.c_str() : nullptr); }), name, path));
     }},
    {"_xmlParseInNodeContext", [](Call& c) {
         c.edit();
         xmlNodePtr n = c.node();
         c.b.pullUp(n);
         readEnds(c, n);
         const uint32_t at = c.word();
         const int size = c.integer(), options = c.integer();
         const uint32_t out = c.word();
         xmlNodePtr list = nullptr;
         c.ret(static_cast<uint32_t>(xmlParseInNodeContext(n, c.bytes(at, size), size, options, &list)));
         if (c.holds(out, 4)) c.m().write<uint32_t>(out, c.b.guestOf(list));
     }},
    {"_xmlParseDTD", [](Call& c) {
         const xmlChar* external = c.text();
         const char* name = c.chars();
         const std::string path = hostPath(name);
         c.show(xmlParseDTD(external, name ? BAD_CAST path.c_str() : nullptr));
     }},

    {"_htmlReadMemory", [](Call& c) {
         const uint32_t at = c.word();
         const int n = c.integer();
         const char* bytes = c.bytes(at, n);
         const char* url = c.chars();
         const char* encoding = c.chars();
         const int options = c.integer();
         htmlRead(c, [&] { return htmlReadMemory(bytes, n, url, encoding, options); },
                  [&](xmlParserCtxtPtr p) { return htmlCtxtReadMemory(p, bytes, n, url, encoding, options); });
     }},
    {"_htmlReadDoc", [](Call& c) {
         const xmlChar* text = c.text();
         const char* url = c.chars();
         const char* encoding = c.chars();
         const int options = c.integer();
         htmlRead(c, [&] { return htmlReadDoc(text, url, encoding, options); },
                  [&](xmlParserCtxtPtr p) { return htmlCtxtReadDoc(p, text, url, encoding, options); });
     }},
    {"_htmlReadFile", [](Call& c) {
         const char* name = c.chars();
         const char* encoding = c.chars();
         const int options = c.integer();
         const std::string path = hostPath(name);
         const char* file = name ? path.c_str() : nullptr;
         htmlRead(c, [&] {
             return named(opening(c, path, [&] { return htmlReadFile(file, encoding, options); }), name, path);
         }, [&](xmlParserCtxtPtr p) { return named(htmlCtxtReadFile(p, file, encoding, options), name, path); });
     }},
    {"_htmlReadFd", [](Call& c) {
         const int fd = c.integer();
         const char* url = c.chars();
         const char* encoding = c.chars();
         const int options = c.integer();
         htmlRead(c, [&] { return htmlReadFd(fd, url, encoding, options); },
                  [&](xmlParserCtxtPtr p) { return htmlCtxtReadFd(p, fd, url, encoding, options); });
     }},
    {"_htmlReadIO", [](Call& c) {
         std::unique_ptr<GuestIo> io = readerIo(c);
         const char* url = c.chars();
         const char* encoding = c.chars();
         const int options = c.integer();
         htmlRead(c, [&] { return htmlReadIO(readFromGuest, closeGuest, io.get(), url, encoding, options); },
                  [&](xmlParserCtxtPtr p) {
                      return htmlCtxtReadIO(p, readFromGuest, closeGuest, io.get(), url, encoding, options);
                  });
     }},
    {"_htmlParseDoc", [](Call& c) {
         const xmlChar* text = c.text();
         htmlSaxParse(c, htmlOverText(c, text, c.chars()), 0, 0);
     }},
    {"_htmlParseFile", [](Call& c) {
         const std::string path = hostPath(c.chars());
         const char* encoding = c.chars();
         htmlSaxParse(c, newHtmlCtxt(c, htmlCreateFileParserCtxt(path.c_str(), encoding)), 0, 0);
     }},

    // ---- with the guest's handlers, at once
    {"_xmlSAXUserParseMemory", [](Call& c) {
         const uint32_t sax = c.word(), user = c.word(), at = c.word();
         const int n = c.integer();
         saxUserParse(c, c.b.newCtxt(xmlCreateMemoryParserCtxt(c.bytes(at, n), n)), sax, user);
     }},
    {"_xmlSAXUserParseFile", [](Call& c) {
         const uint32_t sax = c.word(), user = c.word();
         const std::string path = hostPath(c.chars());
         saxUserParse(c, c.b.newCtxt(xmlCreateFileParserCtxt(path.c_str())), sax, user);
     }},
    {"_xmlSAXParseMemory", [](Call& c) {
         const uint32_t sax = c.word(), at = c.word();
         const int n = c.integer(), recovery = c.integer();
         saxParse(c, c.b.newCtxt(xmlCreateMemoryParserCtxt(c.bytes(at, n), n)), sax, recovery, 0);
     }},
    {"_xmlSAXParseMemoryWithData", [](Call& c) {
         const uint32_t sax = c.word(), at = c.word();
         const int n = c.integer(), recovery = c.integer();
         saxParse(c, c.b.newCtxt(xmlCreateMemoryParserCtxt(c.bytes(at, n), n)), sax, recovery, c.word());
     }},
    {"_xmlSAXParseDoc", [](Call& c) {
         const uint32_t sax = c.word();
         const xmlChar* text = c.text();
         const int recovery = c.integer();
         // Alone of these, it hands the program's handlers null for an object.
         saxParse(c, text ? c.b.newCtxt(xmlCreateDocParserCtxt(text)) : nullptr, sax, recovery, 0, true);
     }},
    {"_xmlSAXParseFile", [](Call& c) {
         const uint32_t sax = c.word();
         const std::string path = hostPath(c.chars());
         saxParse(c, c.b.newCtxt(xmlCreateFileParserCtxt(path.c_str())), sax, c.integer(), 0);
     }},
    {"_xmlSAXParseFileWithData", [](Call& c) {
         const uint32_t sax = c.word();
         const std::string path = hostPath(c.chars());
         const int recovery = c.integer();
         saxParse(c, c.b.newCtxt(xmlCreateFileParserCtxt(path.c_str())), sax, recovery, c.word());
     }},
    {"_htmlSAXParseDoc", [](Call& c) {
         const xmlChar* text = c.text();
         const char* encoding = c.chars();
         const uint32_t sax = c.word();
         htmlSaxParse(c, htmlOverText(c, text, encoding), sax, c.word());
     }},
    {"_htmlSAXParseFile", [](Call& c) {
         const std::string path = hostPath(c.chars());
         const char* encoding = c.chars();
         const uint32_t sax = c.word();
         htmlSaxParse(c, newHtmlCtxt(c, htmlCreateFileParserCtxt(path.c_str(), encoding)), sax, c.word());
     }},

    // ---- contexts
    {"_xmlNewParserCtxt", [](Call& c) {
         Ctxt* x = c.b.newCtxt(xmlNewParserCtxt());
         c.ret(x ? x->guest : 0);
     }},
    {"_htmlNewParserCtxt", [](Call& c) {
         Ctxt* x = newHtmlCtxt(c, htmlNewParserCtxt());
         c.ret(x ? x->guest : 0);
     }},
    {"_xmlCreateMemoryParserCtxt", [](Call& c) {
         const uint32_t at = c.word();
         const int n = c.integer();
         Ctxt* x = c.b.newCtxt(xmlCreateMemoryParserCtxt(c.bytes(at, n), n));
         c.ret(x ? x->guest : 0);
     }},
    {"_htmlCreateMemoryParserCtxt", [](Call& c) {
         const uint32_t at = c.word();
         const int n = c.integer();
         Ctxt* x = newHtmlCtxt(c, htmlCreateMemoryParserCtxt(c.bytes(at, n), n));
         c.ret(x ? x->guest : 0);
     }},
    {"_xmlCreateDocParserCtxt", [](Call& c) {
         Ctxt* x = c.b.newCtxt(xmlCreateDocParserCtxt(c.text()));
         c.ret(x ? x->guest : 0);
     }},
    {"_xmlCreateFileParserCtxt", [](Call& c) {
         const char* name = c.chars();
         const std::string path = hostPath(name);
         Ctxt* x = c.b.newCtxt(opening(c, path, [&] { return xmlCreateFileParserCtxt(name ? path.c_str() : nullptr); }));
         c.ret(x ? x->guest : 0);
     }},
    {"_xmlCreateURLParserCtxt", [](Call& c) {
         const char* name = c.chars();
         const int options = c.integer();
         const std::string path = hostPath(name);
         Ctxt* x = c.b.newCtxt(
             opening(c, path, [&] { return xmlCreateURLParserCtxt(name ? path.c_str() : nullptr, options); }));
         c.ret(x ? x->guest : 0);
     }},
    {"_htmlCreateFileParserCtxt", [](Call& c) {
         const std::string path = hostPath(c.chars());
         Ctxt* x = newHtmlCtxt(c, htmlCreateFileParserCtxt(path.c_str(), c.chars()));
         c.ret(x ? x->guest : 0);
     }},
    {"_xmlCreatePushParserCtxt", [](Call& c) { pushCtxt(c, false); }},
    {"_htmlCreatePushParserCtxt", [](Call& c) { pushCtxt(c, true); }},
    {"_xmlCreateIOParserCtxt", [](Call& c) {
         const uint32_t sax = c.word(), user = c.word();
         std::unique_ptr<GuestIo> io = readerIo(c);
         Ctxt* x = c.b.newCtxt(xmlCreateIOParserCtxt(nullptr, nullptr, readFromGuest, closeGuest, io.get(),
                                                     static_cast<xmlCharEncoding>(c.integer())));
         if (!x) return c.ret(0);
         x->ios.push_back(std::move(io));
         if (sax) useTable(c, *x, sax, false);
         if (user) c.m().write<uint32_t>(x->guest + 4, user);
         c.ret(x->guest);
     }},
    {"_xmlFreeParserCtxt", [](Call& c) {
         if (Ctxt* x = ctxt(c)) c.b.freeCtxt(*x);
     }},
    {"_htmlFreeParserCtxt", [](Call& c) {
         if (Ctxt* x = ctxt(c)) c.b.freeCtxt(*x);
     }},
    {"_xmlParseChunk", pushChunk<xmlParseChunk>},
    {"_htmlParseChunk", pushChunk<htmlParseChunk>},
    {"_xmlParseDocument", [](Call& c) {
         Ctxt* x = ctxt(c);
         c.ret(x ? with(c, *x, [](xmlParserCtxtPtr p) { return xmlParseDocument(p); }) : -1);
     }},
    {"_htmlParseDocument", [](Call& c) {
         Ctxt* x = ctxt(c);
         c.ret(x ? with(c, *x, [](xmlParserCtxtPtr p) { return htmlParseDocument(p); })
                 : static_cast<int>(XML_ERR_INTERNAL_ERROR));
     }},
    {"_xmlStopParser", onCtxt<xmlStopParser>},
    {"_xmlCtxtReset", onCtxt<xmlCtxtReset>},
    {"_htmlCtxtReset", onCtxt<htmlCtxtReset>},
    {"_xmlClearParserCtxt", onCtxt<xmlClearParserCtxt>},
    {"_xmlCtxtResetPush", [](Call& c) {
         Ctxt* x = ctxt(c);
         const uint32_t at = c.word();
         const int n = c.integer();
         const char* name = c.chars();
         const char* encoding = c.chars();
         c.ret(x ? with(c, *x, [&](xmlParserCtxtPtr p) { return xmlCtxtResetPush(p, c.bytes(at, n), n, name, encoding); })
                 : 1);
     }},
    {"_xmlCtxtUseOptions", [](Call& c) {
         Ctxt* x = ctxt(c);
         const int options = c.integer();
         c.ret(x ? with(c, *x, [&](xmlParserCtxtPtr p) { return xmlCtxtUseOptions(p, options); }) : -1);
     }},
    {"_htmlCtxtUseOptions", [](Call& c) {
         Ctxt* x = ctxt(c);
         const int options = c.integer();
         c.ret(x ? with(c, *x, [&](xmlParserCtxtPtr p) { return htmlCtxtUseOptions(p, options); }) : -1);
     }},
    {"_xmlSwitchEncoding", [](Call& c) {
         Ctxt* x = ctxt(c);
         const auto encoding = static_cast<xmlCharEncoding>(c.integer());
         c.ret(x ? with(c, *x, [&](xmlParserCtxtPtr p) { return xmlSwitchEncoding(p, encoding); }) : -1);
     }},
    {"_xmlSwitchToEncoding", [](Call& c) {
         Ctxt* x = ctxt(c);
         xmlCharEncodingHandlerPtr h = encoderOf(c.b, c.word());
         c.ret(x && h ? with(c, *x, [&](xmlParserCtxtPtr p) { return xmlSwitchToEncoding(p, h); }) : -1);
     }},
    {"_xmlByteConsumed", [](Call& c) {
         Ctxt* x = ctxt(c);
         c.ret(x ? static_cast<uint32_t>(xmlByteConsumed(x->running)) : ~0u);
     }},
    {"_xmlCtxtGetLastError", [](Call& c) {
         Ctxt* x = ctxt(c);
         c.ret(x && x->host->lastError.code != XML_ERR_OK ? x->guest + 384 : 0);
     }},
    {"_xmlCtxtResetLastError", [](Call& c) {
         Ctxt* x = ctxt(c);
         if (!x) return;
         with(c, *x, [](xmlParserCtxtPtr p) { xmlCtxtResetLastError(p); });
     }},
    {"_xmlStringDecodeEntities", [](Call& c) {
         Ctxt* x = ctxt(c);
         const xmlChar* text = c.text();
         const int what = c.integer();
         const auto a = static_cast<xmlChar>(c.word()), b = static_cast<xmlChar>(c.word()),
                    e = static_cast<xmlChar>(c.word());
         c.give(x ? with(c, *x, [&](xmlParserCtxtPtr p) { return xmlStringDecodeEntities(p, text, what, a, b, e); })
                  : nullptr);
     }},
    {"_xmlStringLenDecodeEntities", [](Call& c) {
         Ctxt* x = ctxt(c);
         const xmlChar* text = c.text();
         const int n = c.integer(), what = c.integer();
         const auto a = static_cast<xmlChar>(c.word()), b = static_cast<xmlChar>(c.word()),
                    e = static_cast<xmlChar>(c.word());
         c.give(x ? with(c, *x, [&](xmlParserCtxtPtr p) { return xmlStringLenDecodeEntities(p, text, n, what, a, b, e); })
                  : nullptr);
     }},

    // ---- a document into a context
    {"_xmlCtxtReadMemory", [](Call& c) {
         Ctxt* x = ctxt(c);
         const uint32_t at = c.word();
         const int n = c.integer();
         const char* url = c.chars();
         const char* encoding = c.chars();
         const int options = c.integer();
         ctxtRead(c, x, [&](xmlParserCtxtPtr p) { return xmlCtxtReadMemory(p, c.bytes(at, n), n, url, encoding, options); });
     }},
    {"_htmlCtxtReadMemory", [](Call& c) {
         Ctxt* x = ctxt(c);
         const uint32_t at = c.word();
         const int n = c.integer();
         const char* url = c.chars();
         const char* encoding = c.chars();
         const int options = c.integer();
         ctxtRead(c, x, [&](xmlParserCtxtPtr p) { return htmlCtxtReadMemory(p, c.bytes(at, n), n, url, encoding, options); });
     }},
    {"_xmlCtxtReadDoc", [](Call& c) {
         Ctxt* x = ctxt(c);
         const xmlChar* text = c.text();
         const char* url = c.chars();
         const char* encoding = c.chars();
         const int options = c.integer();
         ctxtRead(c, x, [&](xmlParserCtxtPtr p) { return xmlCtxtReadDoc(p, text, url, encoding, options); });
     }},
    {"_htmlCtxtReadDoc", [](Call& c) {
         Ctxt* x = ctxt(c);
         const xmlChar* text = c.text();
         const char* url = c.chars();
         const char* encoding = c.chars();
         const int options = c.integer();
         ctxtRead(c, x, [&](xmlParserCtxtPtr p) { return htmlCtxtReadDoc(p, text, url, encoding, options); });
     }},
    {"_xmlCtxtReadFile", [](Call& c) {
         Ctxt* x = ctxt(c);
         const char* name = c.chars();
         const char* encoding = c.chars();
         const int options = c.integer();
         const std::string path = hostPath(name);
         ctxtRead(c, x, [&](xmlParserCtxtPtr p) {
             return named(opening(c, path, [&] {
                 return xmlCtxtReadFile(p, name ? path.c_str() : nullptr, encoding, options);
             }), name, path);
         });
     }},
    {"_htmlCtxtReadFile", [](Call& c) {
         Ctxt* x = ctxt(c);
         const char* name = c.chars();
         const char* encoding = c.chars();
         const int options = c.integer();
         const std::string path = hostPath(name);
         ctxtRead(c, x, [&](xmlParserCtxtPtr p) {
             return named(opening(c, path, [&] {
                 return htmlCtxtReadFile(p, name ? path.c_str() : nullptr, encoding, options);
             }), name, path);
         });
     }},
    {"_xmlCtxtReadFd", [](Call& c) {
         Ctxt* x = ctxt(c);
         const int fd = c.integer();
         const char* url = c.chars();
         const char* encoding = c.chars();
         const int options = c.integer();
         ctxtRead(c, x, [&](xmlParserCtxtPtr p) { return xmlCtxtReadFd(p, fd, url, encoding, options); });
     }},
    {"_htmlCtxtReadFd", [](Call& c) {
         Ctxt* x = ctxt(c);
         const int fd = c.integer();
         const char* url = c.chars();
         const char* encoding = c.chars();
         const int options = c.integer();
         ctxtRead(c, x, [&](xmlParserCtxtPtr p) { return htmlCtxtReadFd(p, fd, url, encoding, options); });
     }},
    {"_xmlCtxtReadIO", [](Call& c) {
         Ctxt* x = ctxt(c);
         std::unique_ptr<GuestIo> io = readerIo(c);
         const char* url = c.chars();
         const char* encoding = c.chars();
         const int options = c.integer();
         // The input stays the context's until the next one or its end.
         GuestIo* p = io.get();
         if (x) x->ios.push_back(std::move(io));
         ctxtRead(c, x, [&](xmlParserCtxtPtr host) {
             return xmlCtxtReadIO(host, readFromGuest, closeGuest, p, url, encoding, options);
         });
     }},
    {"_htmlCtxtReadIO", [](Call& c) {
         Ctxt* x = ctxt(c);
         std::unique_ptr<GuestIo> io = readerIo(c);
         const char* url = c.chars();
         const char* encoding = c.chars();
         const int options = c.integer();
         GuestIo* p = io.get();
         if (x) x->ios.push_back(std::move(io));
         ctxtRead(c, x, [&](xmlParserCtxtPtr host) {
             return htmlCtxtReadIO(host, readFromGuest, closeGuest, p, url, encoding, options);
         });
     }},

    // ---- tables of handlers
    {"_xmlSAX2InitDefaultSAXHandler", [](Call& c) { initTable(c, false); }},
    {"_xmlSAX2InitHtmlDefaultSAXHandler", [](Call& c) { initTable(c, true); }},
    {"_xmlSAXVersion", [](Call& c) {
         const uint32_t at = c.word();
         const int version = c.integer();
         if (!c.holds(at, kSaxV1Size)) return c.ret(-1);
         xmlSAXHandler table{};
         const int rc = xmlSAXVersion(&table, version);
         if (rc == 0) writeTable(c, at, table);
         c.ret(rc);
     }},
    {"_xmlSAXDefaultVersion", [](Call& c) {
         // The second version is what every parser starts with already, and
         // the process's setting is not the guest's to change.
         const int version = c.integer();
         c.ret(version == 1 || version == 2 ? 2 : -1);
     }},
    {"_xmlDefaultSAXHandlerInit", [](Call& c) { refill(c, kXmlSax, false); }},
    {"_htmlDefaultSAXHandlerInit", [](Call& c) { refill(c, kHtmlSax, true); }},

    // ---- the handlers
    {"_xmlSAX2GetPublicId", Sax<xmlSAX2GetPublicId>::answer},
    {"_xmlSAX2GetSystemId", Sax<xmlSAX2GetSystemId>::answer},
    {"_xmlSAX2SetDocumentLocator", [](Call&) {}},
    {"_xmlSAX2GetLineNumber", Sax<xmlSAX2GetLineNumber>::answer},
    {"_xmlSAX2GetColumnNumber", Sax<xmlSAX2GetColumnNumber>::answer},
    {"_xmlSAX2IsStandalone", Sax<xmlSAX2IsStandalone>::answer},
    {"_xmlSAX2HasInternalSubset", Sax<xmlSAX2HasInternalSubset>::answer},
    {"_xmlSAX2HasExternalSubset", Sax<xmlSAX2HasExternalSubset>::answer},
    {"_xmlSAX2InternalSubset", Sax<xmlSAX2InternalSubset>::answer},
    {"_xmlSAX2ExternalSubset", Sax<xmlSAX2ExternalSubset>::answer},
    {"_xmlSAX2GetEntity", Sax<xmlSAX2GetEntity>::answer},
    {"_xmlSAX2GetParameterEntity", Sax<xmlSAX2GetParameterEntity>::answer},
    {"_xmlSAX2ResolveEntity", [](Call& c) {
         xmlParserInputPtr input = handler(c, [&](xmlParserCtxtPtr p, Ctxt&) {
             const xmlChar* external = c.text();
             return xmlSAX2ResolveEntity(p, external, c.text());
         });
         Handle* h = c.b.keepInput(input);
         c.ret(h ? h->guest : 0);
     }},
    {"_xmlSAX2EntityDecl", [](Call& c) {
         handler(c, [&](xmlParserCtxtPtr p, Ctxt&) {
             const xmlChar* name = c.text();
             const int type = c.integer();
             const xmlChar* external = c.text();
             const xmlChar* system = c.text();
             xmlSAX2EntityDecl(p, name, type, external, system, const_cast<xmlChar*>(c.text()));
         });
     }},
    {"_xmlSAX2AttributeDecl", saxAttributeDecl},
    {"_xmlSAX2ElementDecl", saxElementDecl},
    {"_xmlSAX2NotationDecl", Sax<xmlSAX2NotationDecl>::answer},
    {"_xmlSAX2UnparsedEntityDecl", Sax<xmlSAX2UnparsedEntityDecl>::answer},
    {"_xmlSAX2StartDocument", Sax<xmlSAX2StartDocument>::answer},
    {"_xmlSAX2EndDocument", Sax<xmlSAX2EndDocument>::answer},
    {"_xmlSAX2StartElement", saxStartElement},
    {"_xmlSAX2EndElement", Sax<xmlSAX2EndElement>::answer},
    {"_xmlSAX2StartElementNs", saxStartElementNs},
    {"_xmlSAX2EndElementNs", Sax<xmlSAX2EndElementNs>::answer},
    {"_xmlSAX2Reference", Sax<xmlSAX2Reference>::answer},
    {"_xmlSAX2Characters", saxRun<xmlSAX2Characters>},
    {"_xmlSAX2IgnorableWhitespace", [](Call&) {}},
    {"_xmlSAX2ProcessingInstruction", Sax<xmlSAX2ProcessingInstruction>::answer},
    {"_xmlSAX2Comment", Sax<xmlSAX2Comment>::answer},
    {"_xmlSAX2CDataBlock", saxRun<xmlSAX2CDataBlock>},
};

}  // namespace

}  // namespace ios32
