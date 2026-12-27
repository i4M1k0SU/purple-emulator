// Part of core/src/bridge/xml_bridge.mm: one call into libxml2: the guest's variables in place of the host's, its errors, and the way back into guest code.

namespace ios32 {

namespace {

HostVars& hostVars() {
    static thread_local HostVars v = [] {
        // Asked for once in the process, and undone at once: it is what makes
        // libxml2 look at the callback at all.
        static std::once_flag once;
        std::call_once(once, [] {
            xmlInitParser();
            xmlDeregisterNodeDefault(xmlDeregisterNodeDefault(nullptr));
        });
        HostVars h;
        int* const ints[kIntVars] = {
            __xmlIndentTreeOutput(), __xmlKeepBlanksDefaultValue(), __xmlSubstituteEntitiesDefaultValue(),
            __xmlLineNumbersDefaultValue(), __xmlLoadExtDtdDefaultValue(), __xmlPedanticParserDefaultValue(),
            __xmlDoValidityCheckingDefaultValue(), __xmlGetWarningsDefaultValue(), __xmlSaveNoEmptyTags(),
            __xmlParserDebugEntities(), reinterpret_cast<int*>(__xmlBufferAllocScheme()), __xmlDefaultBufferSize()};
        memcpy(h.ints, ints, sizeof ints);
        h.indent = __xmlTreeIndentString();
        h.generic = __xmlGenericError();
        h.generic_context = __xmlGenericErrorContext();
        h.structured = __xmlStructuredError();
        h.structured_context = __xmlStructuredErrorContext();
        h.registered = __xmlRegisterNodeDefaultValue();
        h.deregistered = __xmlDeregisterNodeDefaultValue();
        h.input_create = __xmlParserInputBufferCreateFilenameValue();
        h.output_create = __xmlOutputBufferCreateFilenameValue();
        return h;
    }();
    return v;
}

// One call. While it is made, this host thread's libxml2 variables say what
// the calling guest thread's do, and its callbacks are the bridge's; they are
// put back at its end, and for as long as a callback runs guest code, because
// the thread is not the guest's alone: Foundation's and WebKit's own use of
// libxml2 is on it too.
struct Call;
struct Op {
    XmlState& b;
    ObjCBridge& objc;
    Call* call = nullptr;           // what it is the scope of
    Op* outer;
    Thread& t;
    SavedVars saved;
    int given[kIntVars];
    bool outer_edits;
    uint16_t entry = 0;             // which row of the table it is
    std::optional<ObjCBridge::LentTurn> lent;
    bool stays = false;             // see away
    std::vector<xmlLocationSetPtr> places;  // sets made for the host, which does not free them (newLocationSet)
    Respelt* respelt = nullptr;             // the expression at hand, if the host reads it otherwise

    Op(XmlState& state, ObjCBridge& o) : b(state), objc(o), outer(t_op), t(state.thread()), outer_edits(state.edits) {
        b.edits = false;
        ++b.in_flight;
        ++b.operation;
        t_op = this;
        put();
    }
    ~Op() {
        if (!b.ended) {
            if (!outer) {
                b.showGrowing();
                b.growing.clear();
                for (Slot* s : b.made)
                    if (s->host) b.touch(s);
                b.made.clear();
            }
            b.settle();
        }
        for (xmlLocationSetPtr set : places) {
            for (int i = 0; i < set->locNr; ++i) xmlXPathFreeObject(set->locTab[i]);
            xmlFree(set->locTab);
            xmlFree(set);
        }
        takeBack();
        if (!b.ended) b.showLastError(t);
        b.edits = outer_edits;
        t_op = outer;
        // The last call out of a session that ended under it puts it away.
        if (!--b.in_flight && b.ended) b.finish();
    }
    Op(const Op&) = delete;

    void put();
    void takeBack();
    // For a call that waits on the network: the guest's other threads run
    // meanwhile, and nothing of the session is touched until it is back. That
    // holds for as long as what libxml2 works on is its own alone. From the
    // first struct with a mirror on -- a handler was shown the tree so far, a
    // parser frees the document it had -- another thread's call may look at
    // the same one, and the call keeps its turn to the end.
    void away() {
        if (stays) return;
        b.settle();
        lent = objc.lendGuestTurn();
    }
    void back() {
        if (!lent) return;
        objc.regainGuestTurn(*lent);
        lent.reset();
    }
};

// An error the host found in a text that was spelt for it, as one in the
// program's.
void mend(xmlErrorPtr e) {
    const Respelt* const now = t_op ? t_op->respelt : nullptr;
    if (!now || !e || (e->domain != XML_FROM_XPATH && e->domain != XML_FROM_XPOINTER)) return;
    // XPointer's own errors have it in the second.
    char*& said = e->str2 ? e->str2 : e->str1;
    const Respelt::Text* const text = now->find(BAD_CAST said);
    if (!text) return;
    e->int1 = text->back(said ? e->int1 : -1);
    xmlFree(said);
    said = reinterpret_cast<char*>(xmlStrdup(BAD_CAST text->meant.c_str()));
}

// In a hook, for as long as it runs: back from away().
struct Home {
    Op* const op = t_op;
    const bool was = op && op->lent;
    Home() {
        if (was) op->back();
    }
    ~Home() {
        if (was) op->away();
    }
};

void XmlState::keepTurn() {
    if (t_op) t_op->stays = true;
}

// The session whose host objects are being freed on this thread; see end.mm.
thread_local XmlState* t_ending = nullptr;

void hookFrees(xmlNodePtr node) {
    if (t_ending) return t_ending->hostFrees(node);
    if (!t_op) return;
    // Away, a node without a mirror is nobody else's business. A document is
    // asked about in any case: the parser it was made by still names it.
    const bool shown = node->_private;
    if (t_op->lent && !shown && kindOf(node) != Kind::Doc && !t_op->b.registers) return;
    Home home;
    if (shown) t_op->stays = true;
    if (!t_op->b.ended && t_op->b.registers) t_op->b.tellNode(kDeregisterNode, node);
    if (!t_op->b.ended) t_op->b.hostFrees(node);
}
void hookMakes(xmlNodePtr node) {
    // Away, nothing freed is waiting for its place to be used again.
    if (!t_op) return;
    if (!t_op->b.registers) {
        if (!t_op->lent && !t_op->b.ended) t_op->b.hostMakes(node);
        return;
    }
    Home home;
    if (t_op->b.ended) return;
    t_op->b.hostMakes(node);
    t_op->b.tellNode(kRegisterNode, node);
}
void hookGeneric(void*, const char* format, ...) {
    if (!t_op || !format) return;
    Home home;
    XmlState& b = t_op->b;
    va_list ap;
    va_start(ap, format);
    if (!b.ended) {
        const uint32_t cells = t_op->t.cells;
        const uint32_t fn = b.memory().read<uint32_t>(cells + kGenericError);
        const uint32_t context = b.memory().read<uint32_t>(cells + kGenericErrorContext);
        if (!fn || fn == b.default_error) b.sayDefault(context, format, ap);
        else b.say(fn, context, format, ap);
    }
    va_end(ap);
}
void hookStructured(void*, xmlErrorPtr e) {
    if (!t_op) return;
    Home home;
    if (t_op->b.ended) return;
    mend(e);
    const uint32_t cells = t_op->t.cells;
    GuestMemory& m = t_op->b.memory();
    t_op->b.structured(m.read<uint32_t>(cells + kStructuredError), m.read<uint32_t>(cells + kStructuredErrorContext), e);
}

// Defined with the inputs and outputs: a name opened by the guest's function.
xmlParserInputBufferPtr hookInputCreate(const char* name, xmlCharEncoding encoding);
xmlOutputBufferPtr hookOutputCreate(const char* name, xmlCharEncodingHandlerPtr encoder, int compression);

void Op::put() {
    HostVars& h = hostVars();
    for (unsigned i = 0; i < kIntVars; ++i) saved.ints[i] = *h.ints[i];
    saved.depth = xmlParserMaxDepth;
    saved.indent = *h.indent;
    saved.generic = *h.generic;
    saved.generic_context = *h.generic_context;
    saved.structured = *h.structured;
    saved.structured_context = *h.structured_context;
    saved.registered = *h.registered;
    saved.deregistered = *h.deregistered;
    saved.input_create = *h.input_create;
    saved.output_create = *h.output_create;
    if (b.ended) {
        // The session went while a callback ran, and its memory with it. The
        // hooks stay, and do nothing.
        memcpy(given, saved.ints, sizeof given);
        *h.generic = hookGeneric;
        *h.structured = nullptr;
        *h.registered = nullptr;
        *h.deregistered = nullptr;
        *h.input_create = nullptr;
        *h.output_create = nullptr;
        return;
    }
    GuestMemory& m = b.memory();
    for (unsigned i = 0; i < kIntVars; ++i) *h.ints[i] = given[i] = m.read<int32_t>(t.cells + kIntCells[i]);
    if (const uint32_t depth = m.read<uint32_t>(b.threadFor(0).cells + kMaxDepth); depth != saved.depth)
        xmlParserMaxDepth = depth;
    const xmlChar* indent = b.textAt(m.read<uint32_t>(t.cells + kIndentString));
    *h.indent = indent ? reinterpret_cast<const char*>(indent) : "";
    *h.generic = hookGeneric;
    *h.generic_context = nullptr;
    *h.structured = m.read<uint32_t>(t.cells + kStructuredError) ? hookStructured : nullptr;
    *h.structured_context = nullptr;
    *h.registered = hookMakes;
    *h.deregistered = hookFrees;
    *h.input_create = m.read<uint32_t>(t.cells + kInputCreate) ? hookInputCreate : nullptr;
    *h.output_create = m.read<uint32_t>(t.cells + kOutputCreate) ? hookOutputCreate : nullptr;
}

void Op::takeBack() {
    HostVars& h = hostVars();
    // What the call itself changed -- xmlKeepBlanksDefault sets two -- is the
    // guest's to see.
    for (unsigned i = 0; i < kIntVars; ++i) {
        if (*h.ints[i] != given[i] && !b.ended) b.memory().write<int32_t>(t.cells + kIntCells[i], *h.ints[i]);
        *h.ints[i] = saved.ints[i];
    }
    if (xmlParserMaxDepth != saved.depth) xmlParserMaxDepth = saved.depth;
    *h.indent = saved.indent;
    *h.generic = saved.generic;
    *h.generic_context = saved.generic_context;
    *h.structured = saved.structured;
    *h.structured_context = saved.structured_context;
    *h.registered = saved.registered;
    *h.deregistered = saved.deregistered;
    *h.input_create = saved.input_create;
    *h.output_create = saved.output_create;
}

// ---- the variables

// What xmlGenericError is until the guest sets it: a function of libxml2's
// that its headers do not declare, so the name is this side's, and a guest
// that binds libxml2's gets the bundled library.
constexpr const char* kDefaultError = "_ios32_xml_default_error";

uint32_t XmlState::trap(const char* symbol) {
    uint32_t& at = traps[symbol];
    if (!at && loader) at = loader->trapForSymbol(symbol);
    return at;
}

// The variables that hold what libxml2 allocates with, and what each is before
// a program sets it.
struct Allocator {
    uint16_t at;
    const char* first;
};
constexpr Allocator kAllocators[] = {{kFree, "_free"}, {kMalloc, "_malloc"}, {kMallocAtomic, "_malloc"},
                                     {kRealloc, "_realloc"}, {kMemStrdup, "_strdup"}};

bool XmlState::ownAllocator() const {
    auto main = threads.find(0);
    if (main == threads.end() || !main->second->cells) return false;
    for (const Allocator& a : kAllocators) {
        auto first = traps.find(a.first);
        if (first != traps.end() && memory().read<uint32_t>(main->second->cells + a.at) != first->second) return true;
    }
    return false;
}

struct SaxName {
    const char* symbol;
    void* host;
};
// The handlers libxml2 itself gives a parser, which the guest's tables name by
// the traps of their symbols.
const SaxName kSaxNames[] = {
    {"_xmlSAX2InternalSubset", reinterpret_cast<void*>(xmlSAX2InternalSubset)},
    {"_xmlSAX2IsStandalone", reinterpret_cast<void*>(xmlSAX2IsStandalone)},
    {"_xmlSAX2HasInternalSubset", reinterpret_cast<void*>(xmlSAX2HasInternalSubset)},
    {"_xmlSAX2HasExternalSubset", reinterpret_cast<void*>(xmlSAX2HasExternalSubset)},
    {"_xmlSAX2ResolveEntity", reinterpret_cast<void*>(xmlSAX2ResolveEntity)},
    {"_xmlSAX2GetEntity", reinterpret_cast<void*>(xmlSAX2GetEntity)},
    {"_xmlSAX2EntityDecl", reinterpret_cast<void*>(xmlSAX2EntityDecl)},
    {"_xmlSAX2NotationDecl", reinterpret_cast<void*>(xmlSAX2NotationDecl)},
    {"_xmlSAX2AttributeDecl", reinterpret_cast<void*>(xmlSAX2AttributeDecl)},
    {"_xmlSAX2ElementDecl", reinterpret_cast<void*>(xmlSAX2ElementDecl)},
    {"_xmlSAX2UnparsedEntityDecl", reinterpret_cast<void*>(xmlSAX2UnparsedEntityDecl)},
    {"_xmlSAX2SetDocumentLocator", reinterpret_cast<void*>(xmlSAX2SetDocumentLocator)},
    {"_xmlSAX2StartDocument", reinterpret_cast<void*>(xmlSAX2StartDocument)},
    {"_xmlSAX2EndDocument", reinterpret_cast<void*>(xmlSAX2EndDocument)},
    {"_xmlSAX2StartElement", reinterpret_cast<void*>(xmlSAX2StartElement)},
    {"_xmlSAX2EndElement", reinterpret_cast<void*>(xmlSAX2EndElement)},
    {"_xmlSAX2Reference", reinterpret_cast<void*>(xmlSAX2Reference)},
    {"_xmlSAX2Characters", reinterpret_cast<void*>(xmlSAX2Characters)},
    {"_xmlSAX2IgnorableWhitespace", reinterpret_cast<void*>(xmlSAX2IgnorableWhitespace)},
    {"_xmlSAX2ProcessingInstruction", reinterpret_cast<void*>(xmlSAX2ProcessingInstruction)},
    {"_xmlSAX2Comment", reinterpret_cast<void*>(xmlSAX2Comment)},
    {"_xmlParserWarning", reinterpret_cast<void*>(xmlParserWarning)},
    {"_xmlParserError", reinterpret_cast<void*>(xmlParserError)},
    {"_xmlSAX2GetParameterEntity", reinterpret_cast<void*>(xmlSAX2GetParameterEntity)},
    {"_xmlSAX2CDataBlock", reinterpret_cast<void*>(xmlSAX2CDataBlock)},
    {"_xmlSAX2ExternalSubset", reinterpret_cast<void*>(xmlSAX2ExternalSubset)},
    {"_xmlSAX2StartElementNs", reinterpret_cast<void*>(xmlSAX2StartElementNs)},
    {"_xmlSAX2EndElementNs", reinterpret_cast<void*>(xmlSAX2EndElementNs)},
};

// The word a guest's table has for one of the host's handlers: 0 for none and
// for one that is not among the above.
uint32_t saxWord(XmlState& b, const void* host) {
    if (host)
        for (size_t i = 0; i < std::size(kSaxNames); ++i)
            if (kSaxNames[i].host == host) {
                if (!b.sax_traps[i]) b.sax_traps[i] = b.trap(kSaxNames[i].symbol);
                return b.sax_traps[i];
            }
    return 0;
}
const void* saxHost(XmlState& b, uint32_t word) {
    if (word)
        for (size_t i = 0; i < std::size(kSaxNames); ++i) {
            if (!b.sax_traps[i]) b.sax_traps[i] = b.trap(kSaxNames[i].symbol);
            if (b.sax_traps[i] == word) return kSaxNames[i].host;
        }
    return nullptr;
}

// The first 27 members of a handler are pointers on both sides.
void XmlState::fillSax(uint32_t at, const xmlSAXHandlerV1& table) {
    void* slots[27];
    static_assert(offsetof(xmlSAXHandlerV1, initialized) == sizeof slots, "27 handlers, then the version");
    memcpy(slots, &table, sizeof slots);
    GuestMemory& m = memory();
    for (uint32_t i = 0; i < 27; ++i) m.write<uint32_t>(at + 4 * i, saxWord(*this, slots[i]));
    m.write<uint32_t>(at + 108, table.initialized);
}

uint32_t XmlState::newCells() {
    const uint32_t cells = heap.alloc(kThreadBytes);
    GuestMemory& m = memory();
    if (!text_text) {
        text_empty = guestText(BAD_CAST "", 0);
        text_text = guestText(xmlStringText);
        text_noenc = guestText(xmlStringTextNoenc);
        text_comment = guestText(xmlStringComment);
        default_error = trap(kDefaultError);
    }
    if (!cells) return 0;
    memset(m.host(cells), 0, kThreadBytes);
    static const int kFirst[kIntVars] = {1, 1, 0, 0, 0, 0, 0, 1, 0, 0, XML_BUFFER_ALLOC_EXACT, 4096};
    for (unsigned i = 0; i < kIntVars; ++i) m.write<int32_t>(cells + kIntCells[i], kFirst[i]);
    m.write<uint32_t>(cells + kMaxDepth, 256);
    memcpy(m.host(cells + kIndentText), "  ", 3);
    m.write<uint32_t>(cells + kIndentString, cells + kIndentText);
    m.write<uint32_t>(cells + kVersion, lendStatic(BAD_CAST *__xmlParserVersion()));
    m.write<uint32_t>(cells + kGenericError, default_error);
    for (const Allocator& a : kAllocators) m.write<uint32_t>(cells + a.at, trap(a.first));
    xmlXPathInit();  // which is what works them out
    const double constants[3] = {xmlXPathNAN, xmlXPathPINF, xmlXPathNINF};
    memcpy(m.host(cells + kXPathNan), constants, sizeof constants);
    return cells;
}

// What the variables of a thread that has asked for none yet will be: the
// guest sets these apart from any thread's own.
uint32_t XmlState::newThreadCells() {
    if (!thread_cells) thread_cells = newCells();
    return thread_cells;
}

Thread& XmlState::threadFor(uint32_t identity) {
    auto& t = threads[identity];
    if (!t) {
        t = std::make_unique<Thread>();
        t->cells = newCells();
        // The main thread's are the variables themselves, which nothing the
        // guest says of new threads is about.
        if (t->cells && thread_cells && identity) {
            GuestMemory& m = memory();
            for (uint16_t at : kThreadFirsts) m.write<uint32_t>(t->cells + at, m.read<uint32_t>(thread_cells + at));
        }
    }
    return *t;
}

Thread& XmlState::thread() {
    const uint32_t identity = ObjCBridge::currentContextIdentity();
    Thread* t = &threadFor(identity);
    // Not pthread_self(), which the next thread can have as well: it is where
    // the last one's stack was.
    static thread_local const uint64_t self = [] {
        uint64_t id = 0;
        pthread_threadid_np(nullptr, &id);
        return id;
    }();
    if (t->host != self) {
        // A guest thread's identity goes to another when it ends, and the
        // variables of a new thread are at their first values. The host
        // thread's last error may be anything's: Foundation's parser's, or the
        // session's before.
        if (t->host && identity) {
            heap.free(t->cells);
            for (uint32_t g : t->error_blocks) heap.free(g);
            threads.erase(identity);
            t = &threadFor(identity);
        }
        t->host = self;
        xmlResetLastError();
    }
    return *t;
}

// The tables of handlers in a thread's block, filled when something asks for
// one: twenty-eight traps are not worth taking for a guest that parses a file.
void XmlState::needSax(Thread& t) {
    GuestMemory& m = memory();
    if (m.read<uint32_t>(t.cells + kSaxLocator)) return;
    const char* const locator[4] = {"_xmlSAX2GetPublicId", "_xmlSAX2GetSystemId", "_xmlSAX2GetLineNumber",
                                    "_xmlSAX2GetColumnNumber"};
    for (uint32_t i = 0; i < 4; ++i) m.write<uint32_t>(t.cells + kSaxLocator + 4 * i, trap(locator[i]));
    xmlSAXHandler full{};
    xmlSAXVersion(&full, 1);
    xmlSAXHandlerV1 v1{};
    memcpy(&v1, &full, sizeof v1);
    fillSax(t.cells + kXmlSax, v1);
    fillSax(t.cells + kDocbSax, v1);
    full = {};
    xmlSAX2InitHtmlDefaultSAXHandler(&full);
    memcpy(&v1, &full, sizeof v1);
    fillSax(t.cells + kHtmlSax, v1);
}

// ---- errors

void XmlState::writeError(uint32_t at, const xmlError& e, std::vector<uint32_t>& blocks, uint32_t ctxt, uint32_t node) {
    auto text = [&](const char* s) {
        const uint32_t g = guestText(BAD_CAST s);
        if (g) blocks.push_back(g);
        return g;
    };
    const uint32_t words[13] = {static_cast<uint32_t>(e.domain), static_cast<uint32_t>(e.code), text(e.message),
                                static_cast<uint32_t>(e.level), text(e.file), static_cast<uint32_t>(e.line),
                                text(e.str1), text(e.str2), text(e.str3), static_cast<uint32_t>(e.int1),
                                static_cast<uint32_t>(e.int2), ctxt, node};
    static_assert(sizeof words == kErrorSize, "an xmlError is thirteen words to the guest");
    memcpy(memory().host(at), words, sizeof words);
}

// xmlLastError, after a call: libxml2 keeps one a thread, and the guest reads
// its fields and its message as its own library's. Its `node` and `ctxt` are
// left null: what they named may be gone by the time anybody looks.
void XmlState::showLastError(Thread& t) {
    const xmlError& e = *__xmlLastError();
    const uint32_t at = t.cells + kLastError;
    if (!e.code && !t.error_words[1]) return;
    const char* const texts[5] = {e.message, e.file, e.str1, e.str2, e.str3};
    const uint32_t mine[8] = {static_cast<uint32_t>(e.domain), static_cast<uint32_t>(e.code),
                              static_cast<uint32_t>(e.level), static_cast<uint32_t>(e.line),
                              static_cast<uint32_t>(e.int1), static_cast<uint32_t>(e.int2), 0, 0};
    const uint32_t was[8] = {t.error_words[0], t.error_words[1], t.error_words[3], t.error_words[5],
                             t.error_words[9], t.error_words[10], 0, 0};
    bool same = !memcmp(mine, was, sizeof mine);
    for (int i = 0; same && i < 5; ++i) same = t.error_texts[i] == (texts[i] ? texts[i] : "");
    if (same) return;
    for (uint32_t g : t.error_blocks) heap.free(g);
    t.error_blocks.clear();
    writeError(at, e, t.error_blocks, 0, 0);
    memcpy(t.error_words, memory().host(at), sizeof t.error_words);
    for (int i = 0; i < 5; ++i) t.error_texts[i] = texts[i] ? texts[i] : "";
}

// A message in the words a guest function with a variable argument list is
// given it in: the format as libxml2 wrote it, and after it each argument as
// 32-bit code pushes it. A handler may pass the format to vsnprintf, and may
// as well look at it to tell one message from another.
void XmlState::say(uint32_t fn, uint32_t first, const char* format, va_list ap) {
    std::vector<uint32_t> blocks, args;
    auto text = [&](const char* s, size_t n) {
        const uint32_t g = guestText(s, n);
        if (g) blocks.push_back(g);
        return g;
    };
    args.push_back(first);
    args.push_back(text(format, strlen(format)));
    for (const char* p = format; *p; ++p) {
        if (*p != '%') continue;
        ++p;
        int longs = 0;
        bool size = false;
        int precision = -1;
        for (; *p && !strchr("diouxXcsSpfFeEgGaAn%", *p); ++p) {
            if (*p == '*') {
                const int v = va_arg(ap, int);
                if (p[-1] == '.') precision = v;
                args.push_back(static_cast<uint32_t>(v));
            } else if (*p == '.') {
                if (p[1] != '*') precision = static_cast<int>(strtol(p + 1, nullptr, 10));
            } else if (*p == 'l' || *p == 'q') {
                ++longs;
            } else if (*p == 'z' || *p == 't' || *p == 'j') {
                size = true;
            }
        }
        if (!*p) break;
        if (*p == '%') continue;
        if (*p == 's') {
            const char* s = va_arg(ap, const char*);
            if (!s) s = "(null)";
            args.push_back(text(s, precision >= 0 ? strnlen(s, static_cast<size_t>(precision)) : strlen(s)));
        } else if (strchr("fFeEgGaA", *p)) {
            const double v = va_arg(ap, double);
            uint32_t half[2];
            memcpy(half, &v, sizeof v);
            args.push_back(half[0]);
            args.push_back(half[1]);
        } else if (*p == 'p' || *p == 'n' || *p == 'S') {
            (void)va_arg(ap, void*);
            args.push_back(0);
        } else if (longs || size) {
            const long long v = va_arg(ap, long long);
            args.push_back(static_cast<uint32_t>(v));
            if (longs > 1) args.push_back(static_cast<uint32_t>(v >> 32));
        } else {
            args.push_back(static_cast<uint32_t>(va_arg(ap, int)));
        }
    }
    enter(fn, args);
    if (!ended)
        for (uint32_t g : blocks) heap.free(g);
}

void XmlState::write(uint32_t handle, const std::string& text) {
    if (FILE* f = stream ? stream(handle) : nullptr) fwrite(text.data(), 1, text.size(), f);
    else NSLog(@"ios32 guest: %s", text.c_str());
}

// What libxml2's own error function does: onto the stream that is the context,
// or the standard error.
void XmlState::sayDefault(uint32_t handle, const char* format, va_list ap) {
    char* text = nullptr;
    if (vasprintf(&text, format, ap) < 0 || !text) return;
    write(handle, text);
    ::free(text);
}

void XmlState::structured(uint32_t fn, uint32_t first, const xmlError* e) {
    if (!fn) return;
    std::vector<uint32_t> blocks;
    uint32_t at = 0;
    Ctxt stranger;
    if (e) {
        at = heap.alloc(kErrorSize);
        if (!at) return;
        blocks.push_back(at);
        uint32_t ctxt = 0;
        for (auto& [g, c] : ctxts)
            if (e->ctxt && (c->host == e->ctxt || c->running == e->ctxt)) ctxt = g;
        // The errors that are said with a parser; the others name an XPath
        // context, a schema's, one of those the guest has no struct of.
        const bool parsers = e->domain == XML_FROM_PARSER || e->domain == XML_FROM_NAMESPACE ||
                             e->domain == XML_FROM_DTD || e->domain == XML_FROM_HTML ||
                             e->domain == XML_FROM_VALID || e->domain == XML_FROM_IO;
        if (e->ctxt && !ctxt && parsers) {
            showStranger(stranger, static_cast<xmlParserCtxtPtr>(e->ctxt));
            ctxt = stranger.guest;
        }
        // A node the guest has a mirror of. One it was never shown is not
        // shown for this: it can be in the middle of being made.
        Slot* node = e->node ? slotOf(e->node) : nullptr;
        writeError(at, *e, blocks, ctxt, node ? node->guest : 0);
    }
    enter(fn, {first, at});
    if (!ended)
        for (uint32_t g : blocks) heap.free(g);
    forgetStranger(stranger);
}

// ---- into guest code

// A node just made, or about to be freed, to the function the guest named for
// that. A new one is not in its tree yet and is written again at the end.
void XmlState::tellNode(uint16_t cell, const xmlNode* node) {
    const uint32_t fn = memory().read<uint32_t>(t_op->t.cells + cell);
    Slot* s = fn ? mirror(node) : nullptr;
    if (!s) return;
    enter(fn, {s->guest});
    if (!ended && cell == kRegisterNode) made.push_back(s);
}

bool XmlState::enter(uint32_t fn, const std::vector<uint32_t>& args, uint32_t* answer) {
    if (ended || !fn || !t_op) return false;
    Op& op = *t_op;
    // The guest may look at anything while it runs, and call anything: what
    // has changed so far is written, and the thread is the host's again.
    showGrowing();
    std::vector<Slot*> held = touched;
    const bool editing = edits;
    settle();
    edits = false;
    showLastError(op.t);
    op.takeBack();
    const std::vector<uint32_t> core(args.begin(), args.begin() + static_cast<long>(std::min<size_t>(args.size(), 4)));
    const std::vector<uint32_t> stack(args.begin() + static_cast<long>(core.size()), args.end());
    uint64_t got = 0;
    std::string why;
    const bool ok = op.objc.callGuestPointer(fn, core, stack, &got, &why);
    if (!ok && !ended) {
        static std::atomic<uint32_t> said{0};
        if (said.fetch_add(1) < 8) NSLog(@"ios32: a libxml2 callback at %#x did not run: %s", fn, why.c_str());
    }
    op.put();
    if (ended) return false;
    ++operation;
    edits = editing;
    for (Slot* s : held)
        if (s->host) touch(s);
    if (ok && answer) *answer = static_cast<uint32_t>(got);
    return ok;
}

}  // namespace

}  // namespace ios32
