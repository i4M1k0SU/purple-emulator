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
constexpr uint32_t kObjectSet = 4, kObjectBool = 8, kObjectNumber = 12, kObjectString = 20, kObjectUser = 24,
                   kObjectIndex = 28, kObjectUser2 = 32, kObjectIndex2 = 36;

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
// `trees`: with the nodes in it, and those after each.
void freeSet(Call& c, uint32_t at, bool trees = false) {
    if (!c.holds(at, kNodeSetSize)) return;
    for (uint32_t w : setWords(c, at)) {
        if (Slot* s = c.b.slotAt(w); s && s->host && s->loose) {
            auto* ns = static_cast<xmlNsPtr>(s->host);
            c.b.release(s);
            xmlXPathNodeSetFreeNs(ns);
        } else if (Slot* n = trees ? c.b.find(w, kAnyNode) : nullptr) {
            c.edit();
            readTrees(c, static_cast<xmlNodePtr>(n->host));
            xmlFreeNodeList(static_cast<xmlNodePtr>(n->host));
        }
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
bool hasSet(uint32_t type) { return type == XPATH_NODESET || type == XPATH_XSLT_TREE; }
bool isPlace(uint32_t type) { return type == XPATH_POINT || type == XPATH_RANGE; }

// The type and the words of an object of the host's, apart from what is a
// block of its own.
void showWords(Call& c, uint32_t at, xmlXPathObjectPtr obj) {
    GuestMemory& m = c.m();
    m.write<uint32_t>(at, obj->type);
    m.write<int32_t>(at + kObjectBool, obj->boolval);
    memcpy(m.host(at + kObjectNumber), &obj->floatval, 8);
    if (isPlace(obj->type)) {
        m.write<uint32_t>(at + kObjectUser, c.b.guestOf(obj->user));
        m.write<uint32_t>(at + kObjectUser2, c.b.guestOf(obj->user2));
    } else if (obj->type == XPATH_USERS) {
        // The guest's own address, which nothing here looks behind.
        m.write<uint32_t>(at + kObjectUser, static_cast<uint32_t>(reinterpret_cast<uintptr_t>(obj->user)));
    }
    m.write<int32_t>(at + kObjectIndex, obj->index);
    m.write<int32_t>(at + kObjectIndex2, obj->index2);
}
// Frees one of the host's whose tree, if it has one, is the guest's now.
void dropObject(xmlXPathObjectPtr obj) {
    if (hasSet(obj->type)) obj->boolval = 0;
    xmlXPathFreeObject(obj);
}

uint32_t showObject(Call& c, xmlXPathObjectPtr obj);
constexpr uint32_t kLocationsSize = 12;
using Locations = xmlLocationSet;
// An empty set for the host, which has forgotten how to free one with the
// object it is in: it goes with the call.
Locations* newLocationSet() {
    auto* set = static_cast<Locations*>(xmlMalloc(sizeof(Locations)));
    set->locNr = 0;
    set->locMax = 10;
    set->locTab = static_cast<xmlXPathObjectPtr*>(xmlMalloc(sizeof(void*) * 10));
    t_op->places.push_back(set);
    return set;
}
void addPlace(Locations* set, xmlXPathObjectPtr place) {
    if (set->locNr == set->locMax) {
        set->locMax *= 2;
        set->locTab = static_cast<xmlXPathObjectPtr*>(
            xmlRealloc(set->locTab, sizeof(void*) * static_cast<size_t>(set->locMax)));
    }
    set->locTab[set->locNr++] = place;
}
// `stays`: and the host has it still.
uint32_t showLocations(Call& c, Locations* set, bool stays = false) {
    if (!set) return 0;
    // Laid out as a node set is: how many, room for how many, and where.
    const uint32_t at = newSet(c, static_cast<uint32_t>(std::max(set->locNr, 0)));
    std::vector<uint32_t> words;
    for (int i = 0; at && i < set->locNr; ++i) {
        const xmlXPathObjectPtr place = set->locTab[i];
        // One that is filtered has holes in it.
        words.push_back(stays && place ? newObject(c, place->type) : stays ? 0 : showObject(c, place));
        if (stays && words.back()) showWords(c, words.back(), place);
        if (!stays) set->locTab[i] = nullptr;
    }
    if (!stays) set->locNr = 0;
    if (at) writeSet(c, at, words);
    return at;
}

void fillObject(Call& c, uint32_t at, xmlXPathObjectPtr obj) {
    GuestMemory& m = c.m();
    showWords(c, at, obj);
    m.write<uint32_t>(at + kObjectSet, showSet(c, obj->nodesetval));
    m.write<uint32_t>(at + kObjectString, c.b.guestText(obj->stringval));
    if (obj->type == XPATH_LOCATIONSET)
        m.write<uint32_t>(at + kObjectUser, showLocations(c, static_cast<Locations*>(obj->user)));
}
uint32_t showObject(Call& c, xmlXPathObjectPtr obj) {
    if (!obj || c.b.ended) return 0;
    const uint32_t at = newObject(c, obj->type);
    if (at) fillObject(c, at, obj);
    dropObject(obj);
    return at;
}

// `whole`: with what is behind it. `trees`: and, of a set that says so, its
// nodes, which is how a result tree is freed.
void freeObject(Call& c, uint32_t at, bool whole, bool trees = true);
void emptyObject(Call& c, uint32_t at, bool trees) {
    GuestMemory& m = c.m();
    const uint32_t type = m.read<uint32_t>(at);
    if (hasSet(type)) {
        freeSet(c, m.read<uint32_t>(at + kObjectSet), trees && m.read<uint32_t>(at + kObjectBool));
    } else if (type == XPATH_STRING) {
        c.release(m.read<uint32_t>(at + kObjectString));
    } else if (type == XPATH_LOCATIONSET) {
        const uint32_t set = m.read<uint32_t>(at + kObjectUser);
        for (uint32_t w : setWords(c, set)) freeObject(c, w, true, trees);
        freeSet(c, set);
    }
}
void freeObject(Call& c, uint32_t at, bool whole, bool trees) {
    if (!c.holds(at, kXPathObjectSize)) return;
    if (whole) emptyObject(c, at, trees);
    c.b.heap.free(at);
}

// A guest's object as one of the host's: to look at, unless it is `given`,
// when the tree of one that has a tree goes with it.
xmlXPathObjectPtr hostObject(Call& c, uint32_t at, bool given = false) {
    if (!c.holds(at, kXPathObjectSize)) return nullptr;
    GuestMemory& m = c.m();
    double number;
    memcpy(&number, m.host(at + kObjectNumber), 8);
    const uint32_t type = m.read<uint32_t>(at);
    switch (type) {
        case XPATH_BOOLEAN: return xmlXPathNewBoolean(m.read<int32_t>(at + kObjectBool));
        case XPATH_NUMBER: return xmlXPathNewFloat(number);
        case XPATH_STRING: return xmlXPathNewString(c.b.textAt(m.read<uint32_t>(at + kObjectString)));
        case XPATH_NODESET:
        case XPATH_XSLT_TREE: {
            const uint32_t set = m.read<uint32_t>(at + kObjectSet);
            // Its string value is the text below a node.
            for (uint32_t w : setWords(c, set)) c.b.pullTree(member(c, w));
            xmlXPathObjectPtr obj = xmlXPathWrapNodeSet(hostSet(c, set));
            if (!obj) return nullptr;
            obj->type = static_cast<xmlXPathObjectType>(type);
            if (given && m.read<uint32_t>(at + kObjectBool)) {
                c.edit();
                for (uint32_t w : setWords(c, set)) readTrees(c, member(c, w));
                obj->boolval = 1;
            }
            return obj;
        }
        default: break;
    }
    xmlXPathObjectPtr obj = xmlXPathNewBoolean(0);
    if (!obj) return nullptr;
    obj->type = type <= XPATH_XSLT_TREE ? static_cast<xmlXPathObjectType>(type) : XPATH_UNDEFINED;
    obj->index = m.read<int32_t>(at + kObjectIndex);
    obj->index2 = m.read<int32_t>(at + kObjectIndex2);
    const uint32_t user = m.read<uint32_t>(at + kObjectUser);
    if (type == XPATH_USERS) {
        obj->user = reinterpret_cast<void*>(static_cast<uintptr_t>(user));
    } else if (isPlace(type)) {
        xmlNodePtr from = member(c, user), to = member(c, m.read<uint32_t>(at + kObjectUser2));
        for (xmlNodePtr n : {from, to})
            if (n) c.b.pullUp(n);
        obj->user = from;
        obj->user2 = to;
    } else if (type == XPATH_LOCATIONSET) {
        // Of none it is an empty one: the host's evaluator does not look.
        Locations* const set = newLocationSet();
        for (uint32_t w : setWords(c, user))
            if (xmlXPathObjectPtr one = hostObject(c, w, given)) addPlace(set, one);
        obj->user = set;
    }
    return obj;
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
// A set of the guest's that a function of the host's works on, and may put in
// order: libxml2 sorts the sets it is given to find what comes before what.
struct SortedSet {
    Call& c;
    const uint32_t at;
    xmlNodeSetPtr host;
    std::vector<std::pair<xmlNodePtr, uint32_t>> words;
    SortedSet(Call& call, uint32_t set) : c(call), at(set) {
        const std::vector<uint32_t> all = setWords(c, at);
        for (uint32_t w : all) {
            c.b.pullTree(member(c, w));
            if (xmlNodePtr n = member(c, w); n && n->type != XML_NAMESPACE_DECL) c.b.pullUp(n);
        }
        host = hostSet(c, at);
        if (host && static_cast<size_t>(host->nodeNr) == all.size())
            for (size_t i = 0; i < all.size(); ++i) words.emplace_back(host->nodeTab[i], all[i]);
    }
    ~SortedSet() {
        if (!c.b.ended && host && static_cast<size_t>(host->nodeNr) == words.size()) {
            std::vector<uint32_t> now;
            bool moved = false;
            for (size_t i = 0; i < words.size(); ++i) {
                const xmlNodePtr n = host->nodeTab[i];
                moved |= n != words[i].first;
                auto of = std::find_if(words.begin(), words.end(), [&](auto& one) { return one.first == n; });
                if (of != words.end()) now.push_back(of->second);
            }
            if (moved && now.size() == words.size()) writeSet(c, at, now);
        }
        if (host) xmlXPathFreeNodeSet(host);
    }
    // What a function answered, which can be the set itself.
    uint32_t show(xmlNodeSetPtr got) {
        if (got == host && got) return at;
        const uint32_t shown = showSet(c, got);
        if (got) xmlXPathFreeNodeSet(got);
        return shown;
    }
};
template <xmlNodeSetPtr (*op)(xmlNodeSetPtr, xmlNodeSetPtr)>
void twoSets(Call& c) {
    const uint32_t a = c.word();
    SortedSet one(c, a), two(c, c.word());
    xmlNodeSetPtr got = op(one.host, two.host);
    // Some of them answer one of their arguments.
    c.ret(got && got == two.host && got != one.host ? two.at : one.show(got));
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

constexpr uint32_t kPathNode = 4, kPathVariables = 16, kPathFunctions = 40, kPathXptr = 76, kPathHere = 80,
                   kPathOrigin = 84, kPathNamespaces = 88, kPathVariableLookup = 92, kPathFunction = 104,
                   kPathFunctionLookup = 112, kPathDebugNode = 188, kPathFlags = 196;

// Whether there are any variables, functions or namespaces, which is all the
// guest can tell of the tables they are in.
void showTables(Call& c, XPathCtx& x) {
    GuestMemory& m = c.m();
    m.write<uint32_t>(x.guest + kPathVariables, c.b.token(x.host->varHash));
    m.write<uint32_t>(x.guest + kPathFunctions, c.b.token(x.host->funcHash));
    m.write<uint32_t>(x.guest + kPathNamespaces, c.b.token(x.host->nsHash));
}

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
    m.write<int32_t>(at + kPathXptr, host->xptr);
    auto x = std::make_unique<XPathCtx>();
    x->bridge = &c.b;
    x->host = host;
    x->guest = at;
    showTables(c, *x);
    c.b.xpaths[at] = std::move(x);
    return at;
}
// The guest's struct of one the host has freed.
void dropXPath(Call& c, XPathCtx& x) {
    for (uint32_t g : x.error_blocks) c.b.heap.free(g);
    for (auto& [name, g] : x.names) c.b.heap.free(g);
    for (auto& [g, p] : c.b.paths)
        if (p->context == &x) {
            p->context = nullptr;
            p->host->context = nullptr;
        }
    const uint32_t at = x.guest;
    c.b.xpaths.erase(at);
    c.b.heap.free(at);
}

void onXPathError(void* p, xmlErrorPtr e) {
    auto* x = static_cast<XPathCtx*>(p);
    XmlState& b = *x->bridge;
    if (b.ended || !t_op) return;
    mend(e);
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

// Defined in call_path.mm: a function and a variable of an expression, from
// the function the guest has for finding either.
xmlXPathFunction onFunctionLookup(void* data, const xmlChar* name, const xmlChar* uri);
xmlXPathObjectPtr onVariableLookup(void* data, const xmlChar* name, const xmlChar* uri);
void dropRunning(Call& c, XPathCtx& x, size_t from);

// What the guest's struct says goes into the host's, and what libxml2 leaves
// there comes back.
void readContext(Call& c, XPathCtx& x) {
    XmlState& b = c.b;
    xmlXPathContextPtr host = x.host;
    const uint32_t* w = reinterpret_cast<const uint32_t*>(c.m().host(x.guest));
    auto link = [&](uint32_t word, uint32_t kinds) -> void* {
        Slot* s = b.find(word, kinds);
        if (!s) return nullptr;
        b.pull(s);
        return s->host;
    };
    host->doc = static_cast<xmlDocPtr>(link(w[0], kDocOnly));
    host->node = static_cast<xmlNodePtr>(link(w[kPathNode / 4], kAnyNode | kNsOnly));
    host->here = static_cast<xmlNodePtr>(link(w[kPathHere / 4], kAnyNode));
    host->origin = static_cast<xmlNodePtr>(link(w[kPathOrigin / 4], kAnyNode));
    host->debugNode = static_cast<xmlNodePtr>(link(w[kPathDebugNode / 4], kAnyNode));
    host->contextSize = static_cast<int>(w[68 / 4]);
    host->proximityPosition = static_cast<int>(w[72 / 4]);
    host->xptr = static_cast<int>(w[kPathXptr / 4]);
    host->flags = static_cast<int>(w[kPathFlags / 4]);
    x.namespaces.clear();
    for (uint32_t at : wordsAt(c, w[56 / 4], static_cast<int>(w[60 / 4])))
        if (auto* ns = static_cast<xmlNsPtr>(link(at, kNsOnly))) x.namespaces.push_back(ns);
    host->namespaces = x.namespaces.empty() ? nullptr : x.namespaces.data();
    host->nsNr = static_cast<int>(x.namespaces.size());
    host->error = w[132 / 4] ? onXPathError : nullptr;
    host->userData = &x;
    host->varLookupFunc = w[kPathVariableLookup / 4] || x.placed ? onVariableLookup : nullptr;
    host->varLookupData = &x;
    host->funcLookupFunc = w[kPathFunctionLookup / 4] ? onFunctionLookup : nullptr;
    host->funcLookupData = &x;
}
void showContext(Call& c, XPathCtx& x) {
    XmlState& b = c.b;
    GuestMemory& m = c.m();
    const xmlXPathContextPtr host = x.host;
    const uint32_t node = host->node ? b.guestOf(host->node) : 0;
    if (m.read<uint32_t>(x.guest + kPathNode) != node) m.write<uint32_t>(x.guest + kPathNode, node);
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

void leaveContext(Call& c, XPathCtx& x) {
    if (!c.b.ended) showContext(c, x);
    x.host->namespaces = nullptr;
    x.host->nsNr = 0;
}

// An evaluation with a context.
template <class F>
auto evaluate(Call& c, XPathCtx& x, bool down, F&& f) {
    XmlState& b = c.b;
    xmlXPathContextPtr host = x.host;
    readContext(c, x);
    xmlNodePtr const node = host->node;
    if (down && node && node->type != XML_DOCUMENT_NODE && node->type != XML_HTML_DOCUMENT_NODE &&
        node->type != XML_NAMESPACE_DECL) {
        b.pullTree(node);
        b.pullUp(node);
    } else {
        b.pullDoc(host->doc);
        if (node && node->type != XML_NAMESPACE_DECL && node->doc != host->doc) b.pullDoc(node->doc);
    }
    const size_t running = x.running.size();
    auto got = f(host);
    if (!b.ended) dropRunning(c, x, running);
    leaveContext(c, x);
    return got;
}
// With an expression the guest holds.
template <class F>
auto evaluateHeld(Call& c, XPathCtx& x, Handle* h, F&& f) {
    Handle* const outer = std::exchange(x.comp, h);
    auto got = evaluate(c, x, !h->kept.empty(), [&](xmlXPathContextPtr p) {
        return f(static_cast<xmlXPathCompExprPtr>(h->host), p);
    });
    x.comp = outer;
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

// ---- what a context knows

// The trees of its variables, which are about to be freed.
void readVariables(Call& c, XPathCtx& x) {
    if (!x.trees.empty()) c.edit();
    for (uint32_t w : x.trees)
        if (Slot* s = c.b.find(w, kAnyNode)) readTrees(c, static_cast<xmlNodePtr>(s->host));
}
void newVariable(Call& c, bool spaced) {
    XPathCtx* x = xpathAt(c, c.word());
    const xmlChar* name = c.text();
    const xmlChar* uri = spaced ? c.text() : nullptr;
    const uint32_t value = c.word();
    if (!x || !name) return c.ret(-1);
    // It may take the place of another.
    readVariables(c, *x);
    const bool tree = c.holds(value, kXPathObjectSize) && hasSet(c.m().read<uint32_t>(value)) &&
                      c.m().read<uint32_t>(value + kObjectBool);
    if (tree)
        for (uint32_t w : setWords(c, c.m().read<uint32_t>(value + kObjectSet))) x->trees.push_back(w);
    xmlXPathObjectPtr obj = hostObject(c, value, true);
    if (obj && obj->type == XPATH_LOCATIONSET) {
        x->placed = true;
        x->host->varLookupFunc = onVariableLookup;
        // The set goes with this call, and is not looked at again.
        obj->user = nullptr;
    }
    c.ret(xmlXPathRegisterVariableNS(x->host, name, uri, obj));
    // It is the context's now, and freed with it.
    freeObject(c, value, true, false);
    showTables(c, *x);
}
// A function that changes what is in the tables.
template <auto fn>
void tabled(Call& c) {
    XPathCtx* x = xpathAt(c, c.cpu.r[0]);
    is<fn>(c);
    if (x) showTables(c, *x);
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
         readVariables(c, *x);
         xmlXPathFreeContext(x->host);
         dropXPath(c, *x);
     }},
    {"_xmlXPathRegisterNs", tabled<xmlXPathRegisterNs>},
    {"_xmlXPathRegisteredNsCleanup", tabled<xmlXPathRegisteredNsCleanup>},
    {"_xmlXPathNsLookup", [](Call& c) {
         XPathCtx* x = xpathAt(c, c.word());
         const xmlChar* prefix = c.text();
         c.ret(x ? c.b.lendStatic(evaluate(c, *x, true, [&](xmlXPathContextPtr h) { return xmlXPathNsLookup(h, prefix); }))
                 : 0);
     }},
    {"_xmlXPathContextSetCache", is<xmlXPathContextSetCache>},
    {"_xmlXPathRegisterVariable", [](Call& c) { newVariable(c, false); }},
    {"_xmlXPathRegisterVariableNS", [](Call& c) { newVariable(c, true); }},
    {"_xmlXPathRegisteredVariablesCleanup", [](Call& c) {
         XPathCtx* x = xpathAt(c, c.word());
         if (!x) return;
         readVariables(c, *x);
         xmlXPathRegisteredVariablesCleanup(x->host);
         x->trees.clear();
         showTables(c, *x);
     }},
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
         if (x) readContext(c, *x);
         if (Handle* h = c.hold(What::XPathComp, xmlXPathCtxtCompile(x ? x->host : nullptr, text)))
             h->kept = goesDown(text) ? "down" : "";
         if (x) leaveContext(c, *x);
     }},
    {"_xmlXPathCompiledEval", [](Call& c) {
         Handle* h = c.handle(What::XPathComp);
         XPathCtx* x = xpathAt(c, c.word());
         if (!h || !x) return c.ret(0);
         c.ret(showObject(c, evaluateHeld(c, *x, h, xmlXPathCompiledEval)));
     }},
    {"_xmlXPathCompiledEvalToBoolean", [](Call& c) {
         Handle* h = c.handle(What::XPathComp);
         XPathCtx* x = xpathAt(c, c.word());
         if (!h || !x) return c.ret(-1);
         c.ret(evaluateHeld(c, *x, h, xmlXPathCompiledEvalToBoolean));
     }},
    {"_xmlXPathFreeCompExpr", [](Call& c) {
         Handle* h = c.handle(What::XPathComp);
         if (!h) return;
         xmlXPathFreeCompExpr(static_cast<xmlXPathCompExprPtr>(h->host));
         c.b.cached_functions.erase(h);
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
         const uint32_t from = c.word();
         const uint32_t type = c.holds(from, kXPathObjectSize) ? c.m().read<uint32_t>(from) : XPATH_UNDEFINED;
         if (!isPlace(type) && type != XPATH_LOCATIONSET && type != XPATH_USERS)
             return c.ret(showObject(c, hostObject(c, from)));
         // Its words, except that a set of places is left behind.
         const uint32_t at = newObject(c, type);
         if (at) memcpy(c.m().host(at), c.m().host(from), kXPathObjectSize);
         if (at && type == XPATH_LOCATIONSET) c.m().write<uint32_t>(at + kObjectUser, 0);
         c.ret(at);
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
