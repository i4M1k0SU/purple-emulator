// Part of core/src/bridge/xml_bridge.mm: XPath: contexts the guest writes in, and results that are the guest's own memory.

namespace ios32 {

namespace {

// A context is written by its callers as much as by libxml2 -- `ctx->node`,
// `ctx->doc`, the list of namespaces -- so the guest has a struct of its own,
// read before every evaluation. A result, and a node set, is the guest's
// whole: it reads the type and the nodes, may add to the set or take from it,
// and frees it by either of two functions, and nothing of the host's is kept
// behind it but the namespaces in it, which libxml2 copies for a set.

constexpr uint32_t kSetNr = 0, kSetMax = 4, kSetTab = 8;
constexpr uint32_t kObjectSet = 4, kObjectBool = 8, kObjectNumber = 12, kObjectString = 20;

// ---- node sets

uint32_t newSet(Call& c, uint32_t room) {
    const uint32_t at = c.b.heap.alloc(kNodeSetSize), tab = room ? c.b.heap.alloc(4 * room) : 0;
    if (!at) return 0;
    const uint32_t words[3] = {0, tab ? room : 0, tab};
    memcpy(c.m().host(at), words, sizeof words);
    return at;
}
std::vector<uint32_t> setWords(Call& c, uint32_t at) {
    return c.holds(at, kNodeSetSize) ? wordsAt(c, c.m().read<uint32_t>(at + kSetTab), c.m().read<int32_t>(at + kSetNr))
                                     : std::vector<uint32_t>();
}
void writeSet(Call& c, uint32_t at, const std::vector<uint32_t>& words) {
    if (!c.holds(at, kNodeSetSize)) return;
    GuestMemory& m = c.m();
    const uint32_t n = static_cast<uint32_t>(words.size());
    if (n > m.read<uint32_t>(at + kSetMax)) {
        // As libxml2 grows it: ten, and then twice as many each time.
        uint32_t room = std::max<uint32_t>(m.read<uint32_t>(at + kSetMax), 10);
        while (room < n) room *= 2;
        const uint32_t old = m.read<uint32_t>(at + kSetTab);
        const uint32_t tab = old ? c.b.heap.realloc(old, 4 * room) : c.b.heap.alloc(4 * room);
        if (!tab) return;
        m.write<uint32_t>(at + kSetTab, tab);
        m.write<uint32_t>(at + kSetMax, room);
    }
    if (n) memcpy(m.host(m.read<uint32_t>(at + kSetTab)), words.data(), 4 * n);
    m.write<uint32_t>(at + kSetNr, n);
}

// The guest's words for the nodes of the host's set. The namespaces in it are
// the set's own copies, and belong to the guest's from here on.
std::vector<uint32_t> takeNodes(Call& c, xmlNodeSetPtr set) {
    std::vector<uint32_t> words;
    if (!set) return words;
    words.reserve(static_cast<size_t>(std::max(set->nodeNr, 0)));
    for (int i = 0; i < set->nodeNr; ++i) {
        Slot* s = c.b.mirror(set->nodeTab[i]);
        if (!s) continue;
        if (s->kind == Kind::Ns) {
            s->loose = true;
            set->nodeTab[i] = nullptr;
        }
        words.push_back(s->guest);
    }
    return words;
}
uint32_t showSet(Call& c, xmlNodeSetPtr set) {
    if (!set) return 0;
    const std::vector<uint32_t> words = takeNodes(c, set);
    const uint32_t at = newSet(c, static_cast<uint32_t>(words.size()));
    if (at) writeSet(c, at, words);
    return at;
}
void freeSet(Call& c, uint32_t at) {
    if (!c.holds(at, kNodeSetSize)) return;
    for (uint32_t w : setWords(c, at))
        if (Slot* s = c.b.slotAt(w); s && s->host && s->loose) {
            auto* ns = static_cast<xmlNsPtr>(s->host);
            c.b.release(s);
            xmlXPathNodeSetFreeNs(ns);
        }
    if (const uint32_t tab = c.m().read<uint32_t>(at + kSetTab)) c.b.heap.free(tab);
    c.b.heap.free(at);
}

xmlNodePtr member(Call& c, uint32_t w) {
    Slot* s = c.b.find(w, kAnyNode | kNsOnly);
    if (s) c.b.pull(s);
    return s ? static_cast<xmlNodePtr>(s->host) : nullptr;
}
// The set as one of the host's, for the length of a call: which frees it with
// xmlXPathFreeNodeSet, and the copies it made of the namespaces with it.
xmlNodeSetPtr hostSet(Call& c, uint32_t at) {
    if (!c.holds(at, kNodeSetSize)) return nullptr;
    xmlNodeSetPtr set = xmlXPathNodeSetCreate(nullptr);
    for (uint32_t w : setWords(c, at))
        if (xmlNodePtr n = member(c, w)) xmlXPathNodeSetAddUnique(set, n);
    return set;
}

// ---- objects

uint32_t newObject(Call& c, uint32_t type) {
    const uint32_t at = c.b.heap.alloc(kXPathObjectSize);
    if (!at) return 0;
    memset(c.m().host(at), 0, kXPathObjectSize);
    c.m().write<uint32_t>(at, type);
    return at;
}
uint32_t showObject(Call& c, xmlXPathObjectPtr obj) {
    if (!obj || c.b.ended) return 0;
    const uint32_t at = newObject(c, obj->type);
    if (at) {
        GuestMemory& m = c.m();
        m.write<uint32_t>(at + kObjectSet, showSet(c, obj->nodesetval));
        m.write<int32_t>(at + kObjectBool, obj->boolval);
        memcpy(m.host(at + kObjectNumber), &obj->floatval, 8);
        m.write<uint32_t>(at + kObjectString, c.b.guestText(obj->stringval));
    }
    xmlXPathFreeObject(obj);
    return at;
}
void freeObject(Call& c, uint32_t at, bool whole) {
    if (!c.holds(at, kXPathObjectSize)) return;
    GuestMemory& m = c.m();
    const uint32_t type = m.read<uint32_t>(at);
    if (whole) {
        if (type == XPATH_NODESET || type == XPATH_XSLT_TREE) freeSet(c, m.read<uint32_t>(at + kObjectSet));
        else if (type == XPATH_STRING)
            if (const uint32_t text = m.read<uint32_t>(at + kObjectString)) c.b.heap.free(text);
    }
    c.b.heap.free(at);
}

// A guest's object as one of the host's.
xmlXPathObjectPtr hostObject(Call& c, uint32_t at) {
    if (!c.holds(at, kXPathObjectSize)) return nullptr;
    GuestMemory& m = c.m();
    double number;
    memcpy(&number, m.host(at + kObjectNumber), 8);
    switch (m.read<uint32_t>(at)) {
        case XPATH_BOOLEAN: return xmlXPathNewBoolean(m.read<int32_t>(at + kObjectBool));
        case XPATH_NUMBER: return xmlXPathNewFloat(number);
        case XPATH_STRING: return xmlXPathNewString(c.b.textAt(m.read<uint32_t>(at + kObjectString)));
        case XPATH_NODESET:
        case XPATH_XSLT_TREE: {
            const uint32_t set = m.read<uint32_t>(at + kObjectSet);
            // Its string value is the text below a node.
            for (uint32_t w : setWords(c, set)) c.b.pullTree(member(c, w));
            return xmlXPathWrapNodeSet(hostSet(c, set));
        }
        default: return nullptr;
    }
}
// A function of an object, asked of the host's.
template <class F>
auto ofObject(Call& c, F&& f) {
    xmlXPathObjectPtr obj = hostObject(c, c.word());
    auto got = f(obj);
    if (obj) xmlXPathFreeObject(obj);
    return got;
}
template <class F>
auto ofSet(Call& c, F&& f) {
    const uint32_t at = c.word();
    for (uint32_t w : setWords(c, at)) c.b.pullTree(member(c, w));
    xmlNodeSetPtr set = hostSet(c, at);
    auto got = f(set);
    if (set) xmlXPathFreeNodeSet(set);
    return got;
}
template <xmlNodeSetPtr (*op)(xmlNodeSetPtr, xmlNodeSetPtr)>
void twoSets(Call& c) {
    const uint32_t a = c.word(), b = c.word();
    for (uint32_t at : {a, b})
        for (uint32_t w : setWords(c, at))
            if (xmlNodePtr n = member(c, w); n && n->type != XML_NAMESPACE_DECL) c.b.pullUp(n);
    xmlNodeSetPtr one = hostSet(c, a), two = hostSet(c, b);
    xmlNodeSetPtr got = op(one, two);
    // Some of them answer one of their arguments.
    const bool first = got == one, second = got == two;
    c.ret(first && a ? a : second && b ? b : showSet(c, got));
    if (got && !first && !second) xmlXPathFreeNodeSet(got);
    if (one) xmlXPathFreeNodeSet(one);
    if (two) xmlXPathFreeNodeSet(two);
}

// ---- contexts

XPathCtx* xpathAt(Call& c, uint32_t at) {
    auto it = at ? c.b.xpaths.find(at) : c.b.xpaths.end();
    return it == c.b.xpaths.end() ? nullptr : it->second.get();
}
template <>
struct Take<xmlXPathContextPtr> {
    static xmlXPathContextPtr from(Call& c) {
        XPathCtx* x = xpathAt(c, c.word());
        return x ? x->host : nullptr;
    }
};

// The guest's struct for a context of the host's, which is freed if there is
// no room for one.
uint32_t newXPath(Call& c, xmlXPathContextPtr host, uint32_t doc) {
    const uint32_t at = host ? c.b.heap.alloc(kXPathContextSize) : 0;
    if (!at) {
        if (host) xmlXPathFreeContext(host);
        return 0;
    }
    GuestMemory& m = c.m();
    memset(m.host(at), 0, kXPathContextSize);
    m.write<uint32_t>(at, doc);
    m.write<int32_t>(at + 68, host->contextSize);
    m.write<int32_t>(at + 72, host->proximityPosition);
    m.write<uint32_t>(at + 40, c.b.token(host->funcHash));
    auto x = std::make_unique<XPathCtx>();
    x->bridge = &c.b;
    x->host = host;
    x->guest = at;
    c.b.xpaths[at] = std::move(x);
    return at;
}
// The guest's struct of one the host has freed.
void dropXPath(Call& c, XPathCtx& x) {
    for (uint32_t g : x.error_blocks) c.b.heap.free(g);
    const uint32_t at = x.guest;
    c.b.xpaths.erase(at);
    c.b.heap.free(at);
}

void onXPathError(void* p, xmlErrorPtr e) {
    auto* x = static_cast<XPathCtx*>(p);
    XmlState& b = *x->bridge;
    if (b.ended || !t_op) return;
    GuestMemory& m = b.memory();
    b.structured(m.read<uint32_t>(x->guest + 132), m.read<uint32_t>(x->guest + 128), e);
}

// Whether an expression only ever goes down from the node it is asked of. For
// one of those the nodes below that one are all there is to read; any other
// may reach the whole document. A few names and signs decide, on the side of
// the document wherever there is a doubt.
bool goesDown(const xmlChar* text) {
    if (!text) return false;
    const char* p = reinterpret_cast<const char*>(text);
    char before = 0;  // the last sign or letter that was not a space
    while (*p) {
        const char ch = *p;
        if (isspace(static_cast<unsigned char>(ch))) {
            ++p;
            continue;
        }
        if (ch == '"' || ch == '\'') {
            const char* end = strchr(p + 1, ch);
            if (!end) return false;
            p = end + 1;
            before = 'x';
            continue;
        }
        if (ch == '/' && (!before || strchr("([,|=<>+-*!", before))) return false;  // from the root
        if (ch == '$' || (ch == '.' && p[1] == '.')) return false;
        if (isalpha(static_cast<unsigned char>(ch)) || ch == '_') {
            const char* end = p;
            while (isalnum(static_cast<unsigned char>(*end)) || strchr("_-.", *end)) {
                if (!*end) break;
                ++end;
            }
            const std::string_view name(p, static_cast<size_t>(end - p));
            const char* next = end;
            while (isspace(static_cast<unsigned char>(*next))) ++next;
            if (next[0] == ':' && next[1] == ':') {
                static constexpr std::string_view kDown[] = {"child", "descendant", "descendant-or-self", "self",
                                                             "attribute"};
                if (std::find(std::begin(kDown), std::end(kDown), name) == std::end(kDown)) return false;
            } else if (*next == '(') {
                static constexpr std::string_view kHere[] = {
                    "text", "node", "comment", "processing-instruction", "position", "last", "count", "name",
                    "local-name", "string", "concat", "contains", "starts-with", "substring", "substring-before",
                    "substring-after", "string-length", "normalize-space", "translate", "boolean", "not", "true",
                    "false", "number", "sum", "floor", "ceiling", "round", "and", "or", "div", "mod"};
                if (std::find(std::begin(kHere), std::end(kHere), name) == std::end(kHere)) return false;
            }
            // `and /x`: a word that joins two is followed by a new beginning.
            before = name == "and" || name == "or" || name == "div" || name == "mod" ? '|' : 'x';
            p = end;
            continue;
        }
        // The `*` after a step's slash is a name, and after a name a sign.
        before = ch == '*' && (!before || strchr("/@:([,|", before)) ? 'x' : ch;
        ++p;
    }
    return true;
}

// An evaluation with a context: what the guest's struct says goes into the
// host's, and what libxml2 leaves in it comes back.
template <class F>
auto evaluate(Call& c, XPathCtx& x, bool down, F&& f) {
    XmlState& b = c.b;
    GuestMemory& m = c.m();
    xmlXPathContextPtr host = x.host;
    const uint32_t* w = reinterpret_cast<const uint32_t*>(m.host(x.guest));
    auto link = [&](uint32_t word, uint32_t kinds) -> void* {
        Slot* s = b.find(word, kinds);
        if (!s) return nullptr;
        b.pull(s);
        return s->host;
    };
    host->doc = static_cast<xmlDocPtr>(link(w[0], kDocOnly));
    host->node = static_cast<xmlNodePtr>(link(w[1], kAnyNode | kNsOnly));
    host->here = static_cast<xmlNodePtr>(link(w[80 / 4], kAnyNode));
    host->origin = static_cast<xmlNodePtr>(link(w[84 / 4], kAnyNode));
    host->contextSize = static_cast<int>(w[68 / 4]);
    host->proximityPosition = static_cast<int>(w[72 / 4]);
    x.namespaces.clear();
    for (uint32_t at : wordsAt(c, w[56 / 4], static_cast<int>(w[60 / 4])))
        if (auto* ns = static_cast<xmlNsPtr>(link(at, kNsOnly))) x.namespaces.push_back(ns);
    host->namespaces = x.namespaces.empty() ? nullptr : x.namespaces.data();
    host->nsNr = static_cast<int>(x.namespaces.size());
    host->error = w[132 / 4] ? onXPathError : nullptr;
    host->userData = &x;
    xmlNodePtr const node = host->node;
    if (down && node && node->type != XML_DOCUMENT_NODE && node->type != XML_HTML_DOCUMENT_NODE &&
        node->type != XML_NAMESPACE_DECL) {
        b.pullTree(node);
        b.pullUp(node);
    } else {
        b.pullDoc(host->doc);
        if (node && node->type != XML_NAMESPACE_DECL && node->doc != host->doc) b.pullDoc(node->doc);
    }
    auto got = f(host);
    if (!b.ended) {
        if (host->node != node) m.write<uint32_t>(x.guest + 4, b.guestOf(host->node));
        m.write<int32_t>(x.guest + 68, host->contextSize);
        m.write<int32_t>(x.guest + 72, host->proximityPosition);
        const xmlError& e = host->lastError;
        if (e.code != XML_ERR_OK) {
            for (uint32_t g : x.error_blocks) b.heap.free(g);
            x.error_blocks.clear();
            Slot* on = e.node && host->doc ? b.slotOf(e.node) : nullptr;
            b.writeError(x.guest + 136, e, x.error_blocks, 0, on ? on->guest : 0);
            xmlResetError(&host->lastError);
        }
    }
    host->namespaces = nullptr;
    host->nsNr = 0;
    return got;
}

void evalText(Call& c, const xmlChar* text, uint32_t ctx) {
    XPathCtx* x = xpathAt(c, ctx);
    if (!x || !text) return c.ret(0);
    c.ret(showObject(c, evaluate(c, *x, goesDown(text), [&](xmlXPathContextPtr h) { return xmlXPathEval(text, h); })));
}

template <auto convert>
void converted(Call& c) {
    // The object given is freed by the function, as one of the guest's.
    const uint32_t at = c.word();
    xmlXPathObjectPtr obj = hostObject(c, at);
    c.ret(showObject(c, convert(obj)));
    freeObject(c, at, true);
}

const Entry kXPathEntries[] = {
    // ---- contexts
    {"_xmlXPathNewContext", [](Call& c) {
         const uint32_t doc = c.word();
         c.b.find(doc, kDocOnly);
         c.ret(newXPath(c, xmlXPathNewContext(nullptr), doc));
     }},
    {"_xmlXPathFreeContext", [](Call& c) {
         XPathCtx* x = xpathAt(c, c.word());
         if (!x) return;
         xmlXPathFreeContext(x->host);
         dropXPath(c, *x);
     }},
    {"_xmlXPathRegisterNs", is<xmlXPathRegisterNs>},
    {"_xmlXPathRegisteredNsCleanup", is<xmlXPathRegisteredNsCleanup>},
    {"_xmlXPathNsLookup", [](Call& c) {
         XPathCtx* x = xpathAt(c, c.word());
         const xmlChar* prefix = c.text();
         c.ret(x ? c.b.lendStatic(evaluate(c, *x, true, [&](xmlXPathContextPtr h) { return xmlXPathNsLookup(h, prefix); }))
                 : 0);
     }},
    {"_xmlXPathContextSetCache", is<xmlXPathContextSetCache>},
    {"_xmlXPathRegisterVariable", [](Call& c) {
         XPathCtx* x = xpathAt(c, c.word());
         const xmlChar* name = c.text();
         const uint32_t value = c.word();
         c.ret(x ? xmlXPathRegisterVariable(x->host, name, hostObject(c, value)) : -1);
         // It is the context's now, and freed with it.
         if (x) freeObject(c, value, true);
     }},
    {"_xmlXPathRegisterVariableNS", [](Call& c) {
         XPathCtx* x = xpathAt(c, c.word());
         const xmlChar* name = c.text();
         const xmlChar* uri = c.text();
         const uint32_t value = c.word();
         c.ret(x ? xmlXPathRegisterVariableNS(x->host, name, uri, hostObject(c, value)) : -1);
         if (x) freeObject(c, value, true);
     }},
    {"_xmlXPathRegisteredVariablesCleanup", is<xmlXPathRegisteredVariablesCleanup>},
    {"_xmlXPathSetContextNode", [](Call& c) {
         const uint32_t word = c.word();
         xmlNodePtr n = member(c, word);
         XPathCtx* x = xpathAt(c, c.word());
         // It has to be of the context's document.
         if (!n || !x || n->type == XML_NAMESPACE_DECL || c.b.guestOf(n->doc) != c.m().read<uint32_t>(x->guest))
             return c.ret(-1);
         c.m().write<uint32_t>(x->guest + 4, word);
         c.ret(0);
     }},
    {"_xmlXPathInit", [](Call&) { xmlXPathInit(); }},

    // ---- expressions
    {"_xmlXPathEval", [](Call& c) {
         const xmlChar* text = c.text();
         evalText(c, text, c.word());
     }},
    {"_xmlXPathEvalExpression", [](Call& c) {
         const xmlChar* text = c.text();
         evalText(c, text, c.word());
     }},
    {"_xmlXPathNodeEval", [](Call& c) {
         const uint32_t node = c.word();
         const xmlChar* text = c.text();
         XPathCtx* x = xpathAt(c, c.word());
         xmlNodePtr n = member(c, node);
         if (!x || !n || n->type == XML_NAMESPACE_DECL || c.b.guestOf(n->doc) != c.m().read<uint32_t>(x->guest))
             return c.ret(0);
         c.m().write<uint32_t>(x->guest + 4, node);
         evalText(c, text, x->guest);
     }},
    {"_xmlXPathCompile", [](Call& c) {
         const xmlChar* text = c.text();
         if (Handle* h = c.hold(What::XPathComp, xmlXPathCompile(text))) h->kept = goesDown(text) ? "down" : "";
     }},
    {"_xmlXPathCtxtCompile", [](Call& c) {
         XPathCtx* x = xpathAt(c, c.word());
         const xmlChar* text = c.text();
         if (Handle* h = c.hold(What::XPathComp, xmlXPathCtxtCompile(x ? x->host : nullptr, text)))
             h->kept = goesDown(text) ? "down" : "";
     }},
    {"_xmlXPathCompiledEval", [](Call& c) {
         Handle* h = c.handle(What::XPathComp);
         XPathCtx* x = xpathAt(c, c.word());
         if (!h || !x) return c.ret(0);
         c.ret(showObject(c, evaluate(c, *x, !h->kept.empty(), [&](xmlXPathContextPtr p) {
             return xmlXPathCompiledEval(static_cast<xmlXPathCompExprPtr>(h->host), p);
         })));
     }},
    {"_xmlXPathCompiledEvalToBoolean", [](Call& c) {
         Handle* h = c.handle(What::XPathComp);
         XPathCtx* x = xpathAt(c, c.word());
         if (!h || !x) return c.ret(-1);
         c.ret(evaluate(c, *x, !h->kept.empty(), [&](xmlXPathContextPtr p) {
             return xmlXPathCompiledEvalToBoolean(static_cast<xmlXPathCompExprPtr>(h->host), p);
         }));
     }},
    {"_xmlXPathFreeCompExpr", [](Call& c) {
         Handle* h = c.handle(What::XPathComp);
         if (!h) return;
         xmlXPathFreeCompExpr(static_cast<xmlXPathCompExprPtr>(h->host));
         c.b.drop(h);
     }},
    {"_xmlXPathEvalPredicate", [](Call& c) {
         XPathCtx* x = xpathAt(c, c.word());
         const uint32_t at = c.word();
         if (!x) return c.ret(0);
         xmlXPathObjectPtr obj = hostObject(c, at);
         c.ret(obj ? evaluate(c, *x, true, [&](xmlXPathContextPtr h) { return xmlXPathEvalPredicate(h, obj); }) : 0);
         if (obj) xmlXPathFreeObject(obj);
     }},
    {"_xmlXPathOrderDocElems", [](Call& c) {
         xmlDocPtr doc = c.doc();
         c.b.pullDoc(doc);
         c.ret(static_cast<uint32_t>(xmlXPathOrderDocElems(doc)));
     }},
    {"_xmlXPathCmpNodes", [](Call& c) {
         xmlNodePtr a = c.nodeOrNs(), b = c.nodeOrNs();
         if (a && a->type != XML_NAMESPACE_DECL) c.b.pullDoc(a->doc);
         c.ret(xmlXPathCmpNodes(a, b));
     }},

    // ---- objects
    {"_xmlXPathFreeObject", [](Call& c) { freeObject(c, c.word(), true); }},
    {"_xmlXPathFreeNodeSetList", [](Call& c) { freeObject(c, c.word(), false); }},
    {"_xmlXPathObjectCopy", [](Call& c) {
         c.ret(showObject(c, hostObject(c, c.word())));
     }},
    {"_xmlXPathNewString", [](Call& c) {
         const xmlChar* s = c.text();
         const uint32_t at = newObject(c, XPATH_STRING);
         if (at) c.m().write<uint32_t>(at + kObjectString, c.b.guestText(s ? s : BAD_CAST ""));
         c.ret(at);
     }},
    {"_xmlXPathNewCString", [](Call& c) {
         const xmlChar* s = c.text();
         const uint32_t at = newObject(c, XPATH_STRING);
         if (at) c.m().write<uint32_t>(at + kObjectString, c.b.guestText(s ? s : BAD_CAST ""));
         c.ret(at);
     }},
    {"_xmlXPathWrapString", [](Call& c) {
         const uint32_t s = c.word(), at = newObject(c, XPATH_STRING);
         if (at) c.m().write<uint32_t>(at + kObjectString, s);
         c.ret(at);
     }},
    {"_xmlXPathWrapCString", [](Call& c) {
         const uint32_t s = c.word(), at = newObject(c, XPATH_STRING);
         if (at) c.m().write<uint32_t>(at + kObjectString, s);
         c.ret(at);
     }},
    {"_xmlXPathNewFloat", [](Call& c) {
         const double v = c.number();
         const uint32_t at = newObject(c, XPATH_NUMBER);
         if (at) memcpy(c.m().host(at + kObjectNumber), &v, 8);
         c.ret(at);
     }},
    {"_xmlXPathNewBoolean", [](Call& c) {
         const uint32_t v = c.word(), at = newObject(c, XPATH_BOOLEAN);
         if (at) c.m().write<uint32_t>(at + kObjectBool, v ? 1 : 0);
         c.ret(at);
     }},
    {"_xmlXPathNewNodeSet", [](Call& c) {
         const uint32_t node = c.word(), at = newObject(c, XPATH_NODESET), set = newSet(c, node ? 10 : 0);
         if (node) writeSet(c, set, {node});
         if (at) c.m().write<uint32_t>(at + kObjectSet, set);
         c.ret(at);
     }},
    {"_xmlXPathWrapNodeSet", [](Call& c) {
         const uint32_t set = c.word(), at = newObject(c, XPATH_NODESET);
         if (at) c.m().write<uint32_t>(at + kObjectSet, set);
         c.ret(at);
     }},
    {"_xmlXPathNewNodeSetList", [](Call& c) {
         const uint32_t from = c.word();
         if (!from) return c.ret(0);
         const uint32_t at = newObject(c, XPATH_NODESET);
         xmlNodeSetPtr copy = hostSet(c, from);
         if (at) c.m().write<uint32_t>(at + kObjectSet, showSet(c, copy));
         if (copy) xmlXPathFreeNodeSet(copy);
         c.ret(at);
     }},

    // ---- node sets
    {"_xmlXPathNodeSetCreate", [](Call& c) {
         const uint32_t node = c.word();
         xmlNodePtr n = node ? member(c, node) : nullptr;
         const uint32_t at = newSet(c, node ? 10 : 0);
         if (n && n->type == XML_NAMESPACE_DECL) {
             xmlNodeSetPtr one = xmlXPathNodeSetCreate(n);
             writeSet(c, at, takeNodes(c, one));
             if (one) xmlXPathFreeNodeSet(one);
         } else if (node) {
             writeSet(c, at, {node});
         }
         c.ret(at);
     }},
    {"_xmlXPathFreeNodeSet", [](Call& c) { freeSet(c, c.word()); }},
    {"_xmlXPathNodeSetAdd", [](Call& c) {
         const uint32_t at = c.word(), node = c.word();
         if (!c.holds(at, kNodeSetSize) || !node) return c.ret(-1);
         std::vector<uint32_t> words = setWords(c, at);
         if (std::find(words.begin(), words.end(), node) == words.end()) {
             xmlNodePtr n = member(c, node);
             if (n && n->type == XML_NAMESPACE_DECL) {
                 xmlNodeSetPtr one = xmlXPathNodeSetCreate(n);
                 for (uint32_t w : takeNodes(c, one)) words.push_back(w);
                 if (one) xmlXPathFreeNodeSet(one);
             } else {
                 words.push_back(node);
             }
             writeSet(c, at, words);
         }
         c.ret(0);
     }},
    {"_xmlXPathNodeSetAddUnique", [](Call& c) {
         const uint32_t at = c.word(), node = c.word();
         if (!c.holds(at, kNodeSetSize) || !node) return c.ret(-1);
         std::vector<uint32_t> words = setWords(c, at);
         words.push_back(node);
         writeSet(c, at, words);
         c.ret(0);
     }},
    {"_xmlXPathNodeSetContains", [](Call& c) {
         const uint32_t at = c.word(), node = c.word();
         const std::vector<uint32_t> words = setWords(c, at);
         c.ret(node && std::find(words.begin(), words.end(), node) != words.end() ? 1 : 0);
     }},
    {"_xmlXPathNodeSetDel", [](Call& c) {
         const uint32_t at = c.word(), node = c.word();
         std::vector<uint32_t> words = setWords(c, at);
         auto it = std::find(words.begin(), words.end(), node);
         if (it == words.end()) return;
         words.erase(it);
         writeSet(c, at, words);
     }},
    {"_xmlXPathNodeSetRemove", [](Call& c) {
         const uint32_t at = c.word(), i = c.word();
         std::vector<uint32_t> words = setWords(c, at);
         if (i >= words.size()) return;
         words.erase(words.begin() + static_cast<long>(i));
         writeSet(c, at, words);
     }},
    {"_xmlXPathNodeSetSort", [](Call& c) {
         const uint32_t at = c.word();
         std::vector<uint32_t> words = setWords(c, at);
         std::unordered_map<uint32_t, xmlNodePtr> nodes;
         for (uint32_t w : words) {
             xmlNodePtr n = member(c, w);
             // A namespace stands where its element does.
             if (n && n->type == XML_NAMESPACE_DECL) n = reinterpret_cast<xmlNodePtr>(reinterpret_cast<xmlNsPtr>(n)->next);
             if (n && n->type == XML_NAMESPACE_DECL) n = nullptr;
             c.b.pullUp(n);
             nodes[w] = n;
         }
         std::stable_sort(words.begin(), words.end(),
                          [&](uint32_t x, uint32_t y) { return xmlXPathCmpNodes(nodes[x], nodes[y]) == 1; });
         writeSet(c, at, words);
     }},
    {"_xmlXPathNodeSetMerge", [](Call& c) {
         const uint32_t a = c.word(), b = c.word();
         if (!b) return c.ret(a);
         const uint32_t to = a ? a : newSet(c, 0);
         std::vector<uint32_t> words = setWords(c, to);
         for (uint32_t w : setWords(c, b))
             if (std::find(words.begin(), words.end(), w) == words.end()) words.push_back(w);
         writeSet(c, to, words);
         c.ret(to);
     }},
    {"_xmlXPathDifference", twoSets<xmlXPathDifference>},
    {"_xmlXPathIntersection", twoSets<xmlXPathIntersection>},
    {"_xmlXPathHasSameNodes", [](Call& c) {
         const std::vector<uint32_t> a = setWords(c, c.word()), b = setWords(c, c.word());
         for (uint32_t w : a)
             if (std::find(b.begin(), b.end(), w) != b.end()) return c.ret(1);
         c.ret(0);
     }},

    // ---- values
    {"_xmlXPathIsNaN", is<xmlXPathIsNaN>, true},
    {"_xmlXPathIsInf", is<xmlXPathIsInf>, true},
    {"_xmlXPathCastNumberToBoolean", is<xmlXPathCastNumberToBoolean>, true},
    {"_xmlXPathCastStringToBoolean", is<xmlXPathCastStringToBoolean>, true},
    {"_xmlXPathCastBooleanToNumber", is<xmlXPathCastBooleanToNumber>, true},
    {"_xmlXPathCastStringToNumber", is<xmlXPathCastStringToNumber>, true},
    {"_xmlXPathStringEvalNumber", is<xmlXPathStringEvalNumber>, true},
    {"_xmlXPathCastBooleanToString", is<xmlXPathCastBooleanToString>, true},
    {"_xmlXPathCastNumberToString", is<xmlXPathCastNumberToString>, true},
    {"_xmlXPathCastNodeToNumber", [](Call& c) {
         xmlNodePtr n = c.nodeOrNs();
         c.b.pullTree(n);
         c.ret(xmlXPathCastNodeToNumber(n));
     }},
    {"_xmlXPathCastNodeToString", [](Call& c) {
         xmlNodePtr n = c.nodeOrNs();
         c.b.pullTree(n);
         c.give(xmlXPathCastNodeToString(n));
     }},
    {"_xmlXPathCastNodeSetToBoolean", [](Call& c) { c.ret(ofSet(c, xmlXPathCastNodeSetToBoolean)); }},
    {"_xmlXPathCastNodeSetToNumber", [](Call& c) { c.ret(ofSet(c, xmlXPathCastNodeSetToNumber)); }},
    {"_xmlXPathCastNodeSetToString", [](Call& c) { c.give(ofSet(c, xmlXPathCastNodeSetToString)); }},
    {"_xmlXPathCastToBoolean", [](Call& c) { c.ret(ofObject(c, xmlXPathCastToBoolean)); }},
    {"_xmlXPathCastToNumber", [](Call& c) { c.ret(ofObject(c, xmlXPathCastToNumber)); }},
    {"_xmlXPathCastToString", [](Call& c) { c.give(ofObject(c, xmlXPathCastToString)); }},
    {"_xmlXPathConvertBoolean", converted<xmlXPathConvertBoolean>},
    {"_xmlXPathConvertNumber", converted<xmlXPathConvertNumber>},
    {"_xmlXPathConvertString", converted<xmlXPathConvertString>},
};

}  // namespace

}  // namespace ios32
