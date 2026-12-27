// Part of core/src/bridge/xml_bridge.mm: what libxml2 has beside XML -- lists, tables, dictionaries, addresses taken apart, patterns and automata.

namespace ios32 {

namespace {

// What a program puts into one of these is a word of its own, which the host
// keeps for it as the pointer it takes it for.
void* payload(uint32_t word) { return reinterpret_cast<void*>(static_cast<uintptr_t>(word)); }
uint32_t wordOf(const void* payload) { return static_cast<uint32_t>(reinterpret_cast<uintptr_t>(payload)); }

template <class T>
T hostOf(const Handle* h) {
    return h ? static_cast<T>(h->host) : nullptr;
}

// (to, its room, the format, ...): what fits, and how long it all is.
void putFormatted(Call& c, uint32_t to, int room, const xmlChar* format, const std::string& text) {
    if (!to || !format || room <= 0) return c.ret(-1);
    if (!c.bytes(to, room)) return c.ret(-1);
    snprintf(reinterpret_cast<char*>(c.m().host(to)), static_cast<size_t>(room), "%s", text.c_str());
    c.ret(static_cast<uint32_t>(text.size()));
}

// ---- a part of an object, which the guest holds by an address as well: a
// list's link, an automaton's state. It goes with the object at the latest.

uint32_t partOf(XmlState& b, Handle& whole, What what, void* host) {
    if (!host) return 0;
    uint32_t& at = whole.parts[host];
    if (!at)
        if (Handle* h = b.keep(what, host)) at = h->guest;
    return at;
}
void dropPart(XmlState& b, Handle& whole, What what, const void* host) {
    auto it = whole.parts.find(host);
    if (it == whole.parts.end()) return;
    b.drop(b.handleOf(it->second, what));
    whole.parts.erase(it);
}
void dropParts(XmlState& b, Handle* whole, What parts) {
    if (!whole) return;
    for (auto& [host, at] : whole->parts) b.drop(b.handleOf(at, parts));
    whole->parts.clear();
}

// A string that is the object's for as long as it lives, at one address. The
// host may free it and have another there later.
uint32_t nameOf(XmlState& b, Handle& whole, const xmlChar* text) {
    if (!text) return 0;
    uint32_t& at = whole.names[text];
    if (at && xmlStrcmp(b.textAt(at), text)) {
        b.heap.free(at);
        at = 0;
    }
    if (!at) at = b.guestText(text);
    return at;
}
void dropNames(XmlState& b, Handle* whole) {
    if (!whole) return;
    for (auto& [host, at] : whole->names) b.heap.free(at);
    whole->names.clear();
}

// ---- lists
//
// libxml2 hands a list's functions nothing that says whose they are: the
// comparison is given two of the program's words and the deallocator a link.
// So the list a call works on is remembered while it does.

thread_local Handle* t_list = nullptr;
struct OnList {
    Handle* const was = t_list;
    explicit OnList(Handle* h) { t_list = h; }
    ~OnList() { t_list = was; }
};

int compareLinks(const void* a, const void* b) {
    uint32_t got = 0;
    if (t_op && t_list) t_op->b.enter(t_list->io->move, {wordOf(a), wordOf(b)}, &got);
    return static_cast<int>(got);
}
void freeLink(xmlLinkPtr link) {
    if (!t_op || !t_list || t_op->b.ended) return;
    Handle& list = *t_list;
    XmlState& b = t_op->b;
    if (list.io->close) b.enter(list.io->close, {partOf(b, list, What::Link, link)});
    if (!b.ended) dropPart(b, list, What::Link, link);
}
// What is in a list as the guest has it, and the other way: a word of the
// program's, or a reference in a document's. See the tables below.
uint32_t shown(XmlState& b, Handle& table, const void* value);
void* hidden(XmlState& b, const Handle& table, uint32_t word);
int walkLink(const void* data, void* p) {
    auto* io = static_cast<GuestIo*>(p);
    uint32_t got = 0;
    return io->bridge->enter(io->move, {shown(*io->bridge, *t_list, data), io->context}, &got) ? static_cast<int>(got) : 0;
}

Handle* newList(XmlState& b, uint32_t deallocator, uint32_t compare) {
    xmlListPtr list = xmlListCreate(freeLink, compare ? compareLinks : nullptr);
    Handle* h = b.keep(What::List, list);
    if (!h) {
        if (list) xmlListDelete(list);
        return nullptr;
    }
    h->io = std::make_unique<GuestIo>();
    h->io->bridge = &b;
    h->io->move = compare;
    h->io->close = deallocator;
    return h;
}

// One of the functions of (list, data) that answer an int.
template <int (*fn)(xmlListPtr, void*)>
void listData(Call& c) {
    Handle* h = c.handle(What::List);
    const OnList on(h);
    c.ret(h ? fn(static_cast<xmlListPtr>(h->host), hidden(c.b, *h, c.word())) : fn(nullptr, nullptr));
}
template <void* (*fn)(xmlListPtr, void*)>
void listFind(Call& c) {
    Handle* h = c.handle(What::List);
    const OnList on(h);
    c.ret(h ? shown(c.b, *h, fn(static_cast<xmlListPtr>(h->host), hidden(c.b, *h, c.word()))) : 0);
}
template <void (*fn)(xmlListPtr)>
void listChange(Call& c) {
    Handle* h = c.handle(What::List);
    const OnList on(h);
    if (h) fn(static_cast<xmlListPtr>(h->host));
}
template <xmlLinkPtr (*fn)(xmlListPtr)>
void listLink(Call& c) {
    Handle* h = c.handle(What::List);
    const uint32_t at = h ? partOf(c.b, *h, What::Link, fn(static_cast<xmlListPtr>(h->host))) : 0;
    if (Handle* link = c.b.handleOf(at, What::Link)) link->inner = h->guest;
    c.ret(at);
}
template <void (*fn)(xmlListPtr, xmlListWalker, void*)>
void listWalk(Call& c) {
    Handle* h = c.handle(What::List);
    GuestIo io;
    io.bridge = &c.b;
    io.move = c.word();
    io.context = c.word();
    const OnList on(h);
    if (h && io.move) fn(static_cast<xmlListPtr>(h->host), walkLink, &io);
}

// ---- tables
//
// One the program made holds words of its own. One of a document's or a DTD's
// is known by the word its field has, and holds structs: what is handed over
// of it is what the guest has for each.

struct TableField {
    Kind of;
    size_t at;
    Holds holds;
};
constexpr TableField kDocTables[] = {
    {Kind::Dtd, offsetof(xmlDtd, entities), Holds::Entities},   {Kind::Dtd, offsetof(xmlDtd, pentities), Holds::Entities},
    {Kind::Dtd, offsetof(xmlDtd, elements), Holds::Elements},   {Kind::Dtd, offsetof(xmlDtd, attributes), Holds::Attributes},
    {Kind::Dtd, offsetof(xmlDtd, notations), Holds::Notations}, {Kind::Doc, offsetof(xmlDoc, ids), Holds::Ids},
    {Kind::Doc, offsetof(xmlDoc, refs), Holds::Lists},
};
// Where a document or a DTD has a table, and what is in it.
void** fieldOf(const Slot& s, const void* table, Holds* holds = nullptr) {
    for (const TableField& f : kDocTables) {
        if (f.of != s.kind) continue;
        auto** field = reinterpret_cast<void**>(static_cast<char*>(s.host) + f.at);
        if (*field != table) continue;
        if (holds) *holds = f.holds;
        return field;
    }
    return nullptr;
}
Handle* tableAt(XmlState& b, uint32_t at) {
    if (Handle* h = b.handleOf(at, What::Table)) return h;
    const void* host = nullptr;
    for (auto& [table, word] : b.tokens)
        if (at && word == at) host = table;
    // A program can keep the word for longer than there is a table: it is one
    // for as long as a document has it.
    if (host)
        for (auto& slab : b.slabs)
            for (uint32_t i = 0; i < slab->used; ++i) {
                const Slot& s = slab->slots[i];
                Holds holds;
                if (!s.host || !fieldOf(s, host, &holds)) continue;
                std::unique_ptr<Handle>& h = b.doc_tables[at];
                if (!h) h = std::make_unique<Handle>();
                h->what = What::Table;
                h->host = const_cast<void*>(host);
                h->guest = at;
                h->holds = holds;
                h->borrowed = true;
                return h.get();
            }
    return nullptr;
}
Handle* tableIn(Call& c) { return tableAt(c.b, c.word()); }

// An entry as the guest has it, and the other way.
uint32_t shown(XmlState& b, Handle& table, const void* value) {
    if (!value || table.holds == Holds::Words) return wordOf(value);
    if (areNodes(table.holds)) return b.guestOf(static_cast<const xmlNode*>(value));
    uint32_t& at = table.parts[value];
    if (table.holds == Holds::Lists) {
        Handle* h = at ? nullptr : b.keep(What::List, const_cast<void*>(value));
        if (!h) return at;
        h->holds = Holds::Refs;
        h->borrowed = true;
        h->io = std::make_unique<GuestIo>();
        h->io->bridge = &b;
        return at = h->guest;
    }
    if (!at)
        if (Handle* h = b.keep(What::Entry, const_cast<void*>(value), 24)) at = h->guest;
    if (!at) return 0;
    uint32_t words[6] = {};
    if (table.holds == Holds::Notations) {
        auto* n = static_cast<const xmlNotation*>(value);
        words[0] = nameOf(b, table, n->name);
        words[1] = nameOf(b, table, n->PublicID);
        words[2] = nameOf(b, table, n->SystemID);
    } else if (table.holds == Holds::Refs) {
        auto* ref = static_cast<const xmlRef*>(value);
        words[1] = nameOf(b, table, ref->value);
        words[2] = b.guestOf(reinterpret_cast<const xmlNode*>(ref->attr));
        words[3] = nameOf(b, table, ref->name);
        words[4] = static_cast<uint32_t>(ref->lineno);
    } else {
        auto* id = static_cast<const xmlID*>(value);
        words[1] = nameOf(b, table, id->value);
        words[2] = b.guestOf(reinterpret_cast<const xmlNode*>(id->attr));
        words[3] = nameOf(b, table, id->name);
        words[4] = static_cast<uint32_t>(id->lineno);
        words[5] = b.guestOf(reinterpret_cast<const xmlNode*>(id->doc));
    }
    memcpy(b.memory().host(at), words, sizeof words);
    return at;
}
void* hidden(XmlState& b, const Handle& table, uint32_t word) {
    if (table.holds == Holds::Words) return payload(word);
    if (areNodes(table.holds)) {
        Slot* s = b.find(word, kAnyNode);
        return s ? s->host : nullptr;
    }
    Handle* h = b.handleOf(word, table.holds == Holds::Lists ? What::List : What::Entry);
    return h ? h->host : nullptr;
}

// The table whose function is entered, and which function.
struct OnTable {
    XmlState* b;
    Handle* table;
    uint32_t fn, data;
};
thread_local const OnTable* t_table = nullptr;
struct WithTable {
    const OnTable* const was = t_table;
    explicit WithTable(const OnTable& t) { t_table = &t; }
    ~WithTable() { t_table = was; }
};

void freeEntry(void* value, const xmlChar* name) {
    if (const OnTable* t = t_table)
        t->b->enter(t->fn, {shown(*t->b, *t->table, value), nameOf(*t->b, *t->table, name)});
}
void* copyEntry(void* value, const xmlChar* name) {
    uint32_t got = 0;
    if (const OnTable* t = t_table)
        t->b->enter(t->fn, {shown(*t->b, *t->table, value), nameOf(*t->b, *t->table, name)}, &got);
    return payload(got);
}
void scanEntry(void* value, void* p, const xmlChar* name) {
    auto* t = static_cast<const OnTable*>(p);
    if (t->b->ended) return;
    const uint32_t entry = shown(*t->b, *t->table, value);
    t->b->enter(t->fn, {entry, t->data, nameOf(*t->b, *t->table, name)});
}
void scanWholeEntry(void* value, void* p, const xmlChar* name, const xmlChar* name2, const xmlChar* name3) {
    auto* t = static_cast<const OnTable*>(p);
    if (t->b->ended) return;
    const uint32_t entry = shown(*t->b, *t->table, value);
    const uint32_t first = nameOf(*t->b, *t->table, name), second = nameOf(*t->b, *t->table, name2);
    t->b->enter(t->fn, {entry, t->data, first, second, nameOf(*t->b, *t->table, name3)});
}

xmlHashTablePtr tableOf(const Handle* h) { return hostOf<xmlHashTablePtr>(h); }

// The functions of one, two and three names are the one of three with null in
// the place of the others, in libxml2 as well.
struct Names {
    const xmlChar* name[3] = {};
    Names(Call& c, int n) {
        for (int i = 0; i < n; ++i) name[i] = c.text();
    }
};
template <int n>
void tableAdd(Call& c) {
    Handle* h = tableIn(c);
    const Names k(c, n);
    const uint32_t value = c.word();
    void* entry = h ? hidden(c.b, *h, value) : nullptr;
    c.ret(entry || !value ? xmlHashAddEntry3(tableOf(h), k.name[0], k.name[1], k.name[2], entry) : -1);
}
template <int n>
void tableUpdate(Call& c) {
    Handle* h = tableIn(c);
    const Names k(c, n);
    const uint32_t word = c.word();
    void* value = h ? hidden(c.b, *h, word) : nullptr;
    if (word && !value) return c.ret(-1);
    const OnTable t{&c.b, h, c.word(), 0};
    const WithTable with(t);
    c.ret(xmlHashUpdateEntry3(tableOf(h), k.name[0], k.name[1], k.name[2], value, t.fn ? freeEntry : nullptr));
}
template <int n>
void tableRemove(Call& c) {
    Handle* h = tableIn(c);
    const Names k(c, n);
    const OnTable t{&c.b, h, c.word(), 0};
    const WithTable with(t);
    c.ret(xmlHashRemoveEntry3(tableOf(h), k.name[0], k.name[1], k.name[2], t.fn ? freeEntry : nullptr));
}
template <int n>
void tableLookup(Call& c) {
    Handle* h = tableIn(c);
    const Names k(c, n);
    c.ret(h ? shown(c.b, *h, xmlHashLookup3(tableOf(h), k.name[0], k.name[1], k.name[2])) : 0);
}
template <int n>
void tableLookupQ(Call& c) {
    Handle* h = tableIn(c);
    const xmlChar* k[6] = {};
    for (int i = 0; i < 2 * n; ++i) k[i] = c.text();
    c.ret(h ? shown(c.b, *h, xmlHashQLookup3(tableOf(h), k[0], k[1], k[2], k[3], k[4], k[5])) : 0);
}
template <bool some, bool whole>
void tableScan(Call& c) {
    Handle* h = tableIn(c);
    const Names k(c, some ? 3 : 0);
    const uint32_t fn = c.word();
    OnTable t{&c.b, h, fn, c.word()};
    if (!h || !fn) return;
    if (some && whole) xmlHashScanFull3(tableOf(h), k.name[0], k.name[1], k.name[2], scanWholeEntry, &t);
    else if (some) xmlHashScan3(tableOf(h), k.name[0], k.name[1], k.name[2], scanEntry, &t);
    else if (whole) xmlHashScanFull(tableOf(h), scanWholeEntry, &t);
    else xmlHashScan(tableOf(h), scanEntry, &t);
}

// ---- an address taken apart
//
// An xmlURI is the guest's own memory outright: eleven words, all but two of
// them strings it may replace. The host is given one like it for a call.

constexpr uint32_t kUriSize = 44, kUriPort = 20, kUriCleanup = 36;
struct UriText {
    uint32_t at;
    char* xmlURI::*text;
};
constexpr UriText kUriTexts[] = {
    {0, &xmlURI::scheme},     {4, &xmlURI::opaque}, {8, &xmlURI::authority}, {12, &xmlURI::server},
    {16, &xmlURI::user},      {24, &xmlURI::path},  {28, &xmlURI::query},    {32, &xmlURI::fragment},
    {40, &xmlURI::query_raw},
};

uint32_t newUri(Call& c) {
    const uint32_t at = c.b.heap.alloc(kUriSize);
    if (at) memset(c.m().host(at), 0, kUriSize);
    return at;
}
xmlURIPtr readUri(Call& c, uint32_t at) {
    xmlURIPtr uri = c.holds(at, kUriSize) ? xmlCreateURI() : nullptr;
    if (!uri) return nullptr;
    for (const UriText& t : kUriTexts)
        uri->*t.text = reinterpret_cast<char*>(xmlStrdup(c.b.textAt(c.m().read<uint32_t>(at + t.at))));
    uri->port = c.m().read<int32_t>(at + kUriPort);
    uri->cleanup = c.m().read<int32_t>(at + kUriCleanup);
    return uri;
}
void writeUri(Call& c, uint32_t at, const xmlURI& uri) {
    for (const UriText& t : kUriTexts) {
        const uint32_t was = c.m().read<uint32_t>(at + t.at);
        c.m().write<uint32_t>(at + t.at, c.b.guestText(BAD_CAST(uri.*t.text)));
        if (was) c.b.heap.free(was);
    }
    c.m().write<int32_t>(at + kUriPort, uri.port);
    c.m().write<int32_t>(at + kUriCleanup, uri.cleanup);
}
void giveUri(Call& c, xmlURIPtr uri) {
    const uint32_t at = uri ? newUri(c) : 0;
    if (at) writeUri(c, at, *uri);
    if (uri) xmlFreeURI(uri);
    c.ret(at);
}

// ---- patterns

int pushStep(Call& c, int (*push)(xmlStreamCtxtPtr, const xmlChar*, const xmlChar*)) {
    Handle* h = c.handle(What::PatternStream);
    const xmlChar* name = c.text();
    return push(hostOf<xmlStreamCtxtPtr>(h), name, c.text());
}
template <int (*fn)(xmlPatternPtr)>
void ofPattern(Call& c) {
    c.ret(fn(hostOf<xmlPatternPtr>(c.handle(What::Pattern))));
}

// ---- automata, and an expression matched a word at a time

// The callback is handed what the program gave with it in the place of the
// context, then the word of the transition, and the program's data of the
// transition and of the word.
void onTransition(xmlRegExecCtxtPtr p, const xmlChar* token, void* transition, void* input) {
    auto* h = reinterpret_cast<Handle*>(p);
    if (!t_op || !h->io || h->io->bridge->ended) return;
    XmlState& b = *h->io->bridge;
    b.enter(h->io->move, {h->io->context, nameOf(b, *h, token), wordOf(transition), wordOf(input)});
}

// (context, the word refused, how many follow and must not, them, whether it could end)
void nextValues(Call& c, bool refused) {
    Handle* h = c.handle(What::RegExec);
    const uint32_t string_at = refused ? c.word() : 0;
    const uint32_t some_at = c.word(), none_at = c.word(), values_at = c.word(), end_at = c.word();
    if (!h) return c.ret(-1);
    const int asked = c.holds(some_at, 4) && c.holds(none_at, 4) ? c.m().read<int32_t>(some_at) : 0;
    const int room = asked > 0 && c.bytes(values_at, int64_t{4} * asked) ? asked : 0;
    // With no room for any it still says which word was refused.
    std::vector<xmlChar*> values(static_cast<size_t>(room) + 1);
    int some = room, none = 0, end = 0;
    const xmlChar* string = nullptr;
    auto* exec = static_cast<xmlRegExecCtxtPtr>(h->host);
    const int rc = refused ? xmlRegExecErrInfo(exec, string_at ? &string : nullptr, &some, &none, values.data(), &end)
                           : xmlRegExecNextValues(exec, &some, &none, values.data(), &end);
    if (c.holds(string_at, 4)) c.m().write<uint32_t>(string_at, nameOf(c.b, *h, string));
    if (rc < 0) return c.ret(rc);
    c.m().write<int32_t>(some_at, some);
    c.m().write<int32_t>(none_at, none);
    if (c.holds(end_at, 4)) c.m().write<int32_t>(end_at, end);
    for (int i = 0; i < some + none && i < room; ++i)
        c.m().write<uint32_t>(values_at + 4 * static_cast<uint32_t>(i), nameOf(c.b, *h, values[static_cast<size_t>(i)]));
    c.ret(rc);
}

// The two states every transition is given between.
struct Between {
    Handle* am;
    xmlAutomataPtr host;
    xmlAutomataStatePtr from, to;
    explicit Between(Call& c) : am(c.handle(What::Automata)), host(hostOf<xmlAutomataPtr>(am)) {
        from = hostOf<xmlAutomataStatePtr>(c.handle(What::AutomataState));
        to = hostOf<xmlAutomataStatePtr>(c.handle(What::AutomataState));
    }
    void answer(Call& c, xmlAutomataStatePtr state) {
        c.ret(am ? partOf(c.b, *am, What::AutomataState, state) : 0);
    }
};
template <xmlAutomataStatePtr (*fn)(xmlAutomataPtr, xmlAutomataStatePtr, xmlAutomataStatePtr, const xmlChar*,
                                    const xmlChar*, void*)>
void transition2(Call& c) {
    Between w(c);
    const xmlChar* token = c.text();
    const xmlChar* second = c.text();
    w.answer(c, fn(w.host, w.from, w.to, token, second, payload(c.word())));
}
template <xmlAutomataStatePtr (*fn)(xmlAutomataPtr, xmlAutomataStatePtr, xmlAutomataStatePtr, const xmlChar*, int, int,
                                    void*)>
void countedTransition(Call& c) {
    Between w(c);
    const xmlChar* token = c.text();
    const int least = c.integer(), most = c.integer();
    w.answer(c, fn(w.host, w.from, w.to, token, least, most, payload(c.word())));
}
template <xmlAutomataStatePtr (*fn)(xmlAutomataPtr, xmlAutomataStatePtr, xmlAutomataStatePtr, const xmlChar*,
                                    const xmlChar*, int, int, void*)>
void countedTransition2(Call& c) {
    Between w(c);
    const xmlChar* token = c.text();
    const xmlChar* second = c.text();
    const int least = c.integer(), most = c.integer();
    w.answer(c, fn(w.host, w.from, w.to, token, second, least, most, payload(c.word())));
}
template <xmlAutomataStatePtr (*fn)(xmlAutomataPtr, xmlAutomataStatePtr, xmlAutomataStatePtr, int)>
void numberedTransition(Call& c) {
    Between w(c);
    w.answer(c, fn(w.host, w.from, w.to, c.integer()));
}

// The namespaces of a pattern: an address and a prefix each, up to an address
// that is null.
std::vector<const xmlChar*> namesOf(Call& c, uint32_t at) {
    std::vector<const xmlChar*> names;
    for (; c.holds(at, 8) && c.m().read<uint32_t>(at); at += 8)
        for (uint32_t i : {0u, 4u}) names.push_back(c.b.textAt(c.m().read<uint32_t>(at + i)));
    names.insert(names.end(), 2, nullptr);
    return names;
}

const Entry kToolEntries[] = {
    // ---- lists
    {"_xmlListCreate", [](Call& c) {
         const uint32_t deallocator = c.word();
         Handle* h = newList(c.b, deallocator, c.word());
         c.ret(h ? h->guest : 0);
     }},
    {"_xmlListDelete", [](Call& c) {
         Handle* h = c.handle(What::List);
         const OnList on(h);
         if (!h || h->borrowed) return;
         xmlListDelete(static_cast<xmlListPtr>(h->host));
         if (c.b.ended) return;
         dropParts(c.b, h, What::Link);
         c.b.drop(h);
     }},
    {"_xmlListSearch", listFind<xmlListSearch>},
    {"_xmlListReverseSearch", listFind<xmlListReverseSearch>},
    {"_xmlListInsert", listData<xmlListInsert>},
    {"_xmlListAppend", listData<xmlListAppend>},
    {"_xmlListRemoveFirst", listData<xmlListRemoveFirst>},
    {"_xmlListRemoveLast", listData<xmlListRemoveLast>},
    {"_xmlListRemoveAll", listData<xmlListRemoveAll>},
    {"_xmlListPushFront", listData<xmlListPushFront>},
    {"_xmlListPushBack", listData<xmlListPushBack>},
    {"_xmlListClear", listChange<xmlListClear>},
    {"_xmlListPopFront", listChange<xmlListPopFront>},
    {"_xmlListPopBack", listChange<xmlListPopBack>},
    {"_xmlListReverse", listChange<xmlListReverse>},
    {"_xmlListSort", listChange<xmlListSort>},
    {"_xmlListEmpty", [](Call& c) { c.ret(xmlListEmpty(hostOf<xmlListPtr>(c.handle(What::List)))); }},
    {"_xmlListSize", [](Call& c) { c.ret(xmlListSize(hostOf<xmlListPtr>(c.handle(What::List)))); }},
    {"_xmlListFront", listLink<xmlListFront>},
    {"_xmlListEnd", listLink<xmlListEnd>},
    {"_xmlLinkGetData", [](Call& c) {
         Handle* h = c.handle(What::Link);
         void* data = h ? xmlLinkGetData(static_cast<xmlLinkPtr>(h->host)) : nullptr;
         Handle* list = h ? c.b.handleOf(h->inner, What::List) : nullptr;
         c.ret(list ? shown(c.b, *list, data) : wordOf(data));
     }},
    {"_xmlListWalk", listWalk<xmlListWalk>},
    {"_xmlListReverseWalk", listWalk<xmlListReverseWalk>},
    // A copy has the comparison and not the deallocator, in libxml2 too.
    {"_xmlListDup", [](Call& c) {
         Handle* old = c.handle(What::List);
         if (!old) return c.ret(0);
         Handle* copy = newList(c.b, 0, old->io->move);
         const OnList on(copy);
         if (copy) xmlListCopy(static_cast<xmlListPtr>(copy->host), static_cast<xmlListPtr>(old->host));
         c.ret(copy ? copy->guest : 0);
     }},
    {"_xmlListCopy", [](Call& c) {
         Handle* to = c.handle(What::List);
         Handle* from = c.handle(What::List);
         const OnList on(to);
         c.ret(xmlListCopy(hostOf<xmlListPtr>(to), hostOf<xmlListPtr>(from)));
     }},
    // Which is a copy into the one and the other emptied, each by its own
    // functions.
    {"_xmlListMerge", [](Call& c) {
         Handle* to = c.handle(What::List);
         Handle* from = c.handle(What::List);
         {
             const OnList on(to);
             xmlListCopy(hostOf<xmlListPtr>(to), hostOf<xmlListPtr>(from));
         }
         const OnList on(from);
         if (from && !c.b.ended) xmlListClear(static_cast<xmlListPtr>(from->host));
     }},

    // ---- tables
    {"_xmlHashCreate", [](Call& c) { c.hold(What::Table, xmlHashCreate(c.integer())); }},
    {"_xmlHashCreateDict", [](Call& c) {
         const int size = c.integer();
         c.hold(What::Table, xmlHashCreateDict(size, hostOf<xmlDictPtr>(c.handle(What::Dict))));
     }},
    {"_xmlHashFree", [](Call& c) {
         Handle* h = tableIn(c);
         if (!h || h->borrowed) return;
         const OnTable t{&c.b, h, c.word(), 0};
         const WithTable with(t);
         xmlHashFree(tableOf(h), t.fn ? freeEntry : nullptr);
         if (c.b.ended) return;
         dropParts(c.b, h, What::Entry);
         dropNames(c.b, h);
         c.b.drop(h);
     }},
    {"_xmlHashDefaultDeallocator", [](Call& c) {
         if (const uint32_t at = c.word()) c.b.heap.free(at);
     }, true},
    {"_xmlHashAddEntry", tableAdd<1>},
    {"_xmlHashAddEntry2", tableAdd<2>},
    {"_xmlHashAddEntry3", tableAdd<3>},
    {"_xmlHashUpdateEntry", tableUpdate<1>},
    {"_xmlHashUpdateEntry2", tableUpdate<2>},
    {"_xmlHashUpdateEntry3", tableUpdate<3>},
    {"_xmlHashRemoveEntry", tableRemove<1>},
    {"_xmlHashRemoveEntry2", tableRemove<2>},
    {"_xmlHashRemoveEntry3", tableRemove<3>},
    {"_xmlHashLookup", tableLookup<1>},
    {"_xmlHashLookup2", tableLookup<2>},
    {"_xmlHashLookup3", tableLookup<3>},
    {"_xmlHashQLookup", tableLookupQ<1>},
    {"_xmlHashQLookup2", tableLookupQ<2>},
    {"_xmlHashQLookup3", tableLookupQ<3>},
    {"_xmlHashCopy", [](Call& c) {
         Handle* h = tableIn(c);
         const OnTable t{&c.b, h, c.word(), 0};
         const WithTable with(t);
         xmlHashTablePtr copy = h && t.fn ? xmlHashCopy(tableOf(h), copyEntry) : nullptr;
         if (!c.b.ended) c.hold(What::Table, copy);
         else if (copy) xmlHashFree(copy, nullptr);
     }},
    {"_xmlHashSize", [](Call& c) { c.ret(xmlHashSize(tableOf(tableIn(c)))); }},
    {"_xmlHashScan", tableScan<false, false>},
    {"_xmlHashScan3", tableScan<true, false>},
    {"_xmlHashScanFull", tableScan<false, true>},
    {"_xmlHashScanFull3", tableScan<true, true>},

    // ---- the rest of dictionaries
    {"_xmlDictCreateSub", [](Call& c) {
         auto* over = hostOf<xmlDictPtr>(c.handle(What::Dict));
         xmlDictPtr dict = xmlDictCreateSub(over);
         DictRec* rec = c.b.dictOf(dict);
         if (!rec) return c.ret(0);
         c.b.holdDict(rec->parent, over);
         ++rec->holders;
         xmlDictFree(dict);  // the record has a reference of its own
         c.ret(c.b.dictHandle(rec));
     }},
    {"_xmlDictExists", [](Call& c) {
         Handle* h = c.handle(What::Dict);
         const uint32_t at = c.word();
         const int n = c.integer();
         const xmlChar* text = n < 0 ? c.b.textAt(at) : reinterpret_cast<const xmlChar*>(c.bytes(at, n));
         DictRec* rec = h && text ? c.b.dictOf(static_cast<xmlDictPtr>(h->host)) : nullptr;
         const xmlChar* found = rec ? xmlDictExists(rec->host, text, n) : nullptr;
         c.ret(found ? c.b.dictText(*rec, found) : 0);
     }},
    {"_xmlDictQLookup", [](Call& c) {
         Handle* h = c.handle(What::Dict);
         const xmlChar* prefix = c.text();
         const xmlChar* name = c.text();
         DictRec* rec = h && name ? c.b.dictOf(static_cast<xmlDictPtr>(h->host)) : nullptr;
         const xmlChar* found = rec ? xmlDictQLookup(rec->host, prefix, name) : nullptr;
         c.ret(found ? c.b.dictText(*rec, found) : 0);
     }},
    {"_xmlDictSetLimit", [](Call& c) {
         Handle* h = c.handle(What::Dict);
         c.ret(static_cast<uint32_t>(xmlDictSetLimit(hostOf<xmlDictPtr>(h), c.word())));
     }},
    {"_xmlDictGetUsage", [](Call& c) {
         c.ret(static_cast<uint32_t>(xmlDictGetUsage(hostOf<xmlDictPtr>(c.handle(What::Dict)))));
     }},
    {"_xmlInitializeDict", is<xmlInitializeDict>, true},
    {"_xmlDictCleanup", nothing, true},

    // ---- an address taken apart
    {"_xmlCreateURI", [](Call& c) { c.ret(newUri(c)); }, true},
    {"_xmlParseURI", [](Call& c) { giveUri(c, xmlParseURI(c.chars())); }, true},
    {"_xmlParseURIRaw", [](Call& c) {
         const char* text = c.chars();
         giveUri(c, xmlParseURIRaw(text, c.integer()));
     }, true},
    {"_xmlParseURIReference", [](Call& c) {
         const uint32_t at = c.word();
         const char* text = c.chars();
         xmlURIPtr uri = readUri(c, at);
         c.ret(xmlParseURIReference(uri, text));
         if (uri && text) writeUri(c, at, *uri);
         if (uri) xmlFreeURI(uri);
     }, true},
    {"_xmlSaveUri", [](Call& c) {
         xmlURIPtr uri = readUri(c, c.word());
         c.give(uri ? xmlSaveUri(uri) : nullptr);
         if (uri) xmlFreeURI(uri);
     }},
    {"_xmlPrintURI", [](Call& c) {
         const uint32_t stream = c.word();
         xmlURIPtr uri = readUri(c, c.word());
         if (!uri) return;
         onStream(c, stream, [&](FILE* f) {
             xmlPrintURI(f, uri);
             return 0;
         });
         xmlFreeURI(uri);
     }},
    // In place: what it leaves is never longer.
    {"_xmlNormalizeURIPath", [](Call& c) { c.ret(xmlNormalizeURIPath(const_cast<char*>(c.chars()))); }, true},
    {"_xmlFreeURI", [](Call& c) {
         const uint32_t at = c.word();
         if (!c.holds(at, kUriSize)) return;
         for (const UriText& t : kUriTexts)
             if (const uint32_t s = c.m().read<uint32_t>(at + t.at)) c.b.heap.free(s);
         c.b.heap.free(at);
     }, true},

    // ---- patterns
    {"_xmlPatterncompile", [](Call& c) {
         const xmlChar* pattern = c.text();
         xmlDictPtr dict = hostOf<xmlDictPtr>(c.handle(What::Dict));
         const int flags = c.integer();
         const uint32_t at = c.word();
         std::vector<const xmlChar*> names = namesOf(c, at);
         c.hold(What::Pattern, xmlPatterncompile(pattern, dict, flags, at ? names.data() : nullptr));
     }},
    {"_xmlFreePattern", letGo<What::Pattern, xmlFreePattern, xmlPatternPtr>},
    {"_xmlFreePatternList", letGo<What::Pattern, xmlFreePatternList, xmlPatternPtr>},
    {"_xmlPatternMatch", [](Call& c) {
         Handle* h = c.handle(What::Pattern);
         xmlNodePtr n = c.node();
         c.b.pullUp(n, true);
         if (n && n->type == XML_ELEMENT_NODE)
             for (xmlNodePtr child = n->children; child; child = child->next) c.b.pull(child);
         c.ret(xmlPatternMatch(hostOf<xmlPatternPtr>(h), n));
     }},
    {"_xmlPatternStreamable", ofPattern<xmlPatternStreamable>},
    {"_xmlPatternMaxDepth", ofPattern<xmlPatternMaxDepth>},
    {"_xmlPatternMinDepth", ofPattern<xmlPatternMinDepth>},
    {"_xmlPatternFromRoot", ofPattern<xmlPatternFromRoot>},
    {"_xmlPatternGetStreamCtxt", [](Call& c) {
         c.hold(What::PatternStream, xmlPatternGetStreamCtxt(hostOf<xmlPatternPtr>(c.handle(What::Pattern))));
     }},
    {"_xmlFreeStreamCtxt", letGo<What::PatternStream, xmlFreeStreamCtxt, xmlStreamCtxtPtr>},
    {"_xmlStreamPush", [](Call& c) { c.ret(pushStep(c, xmlStreamPush)); }},
    {"_xmlStreamPushAttr", [](Call& c) { c.ret(pushStep(c, xmlStreamPushAttr)); }},
    {"_xmlStreamPushNode", [](Call& c) {
         Handle* h = c.handle(What::PatternStream);
         const xmlChar* name = c.text();
         const xmlChar* ns = c.text();
         c.ret(xmlStreamPushNode(hostOf<xmlStreamCtxtPtr>(h), name, ns, c.integer()));
     }},
    {"_xmlStreamPop", [](Call& c) { c.ret(xmlStreamPop(hostOf<xmlStreamCtxtPtr>(c.handle(What::PatternStream)))); }},
    {"_xmlStreamWantsAnyNode", [](Call& c) {
         c.ret(xmlStreamWantsAnyNode(hostOf<xmlStreamCtxtPtr>(c.handle(What::PatternStream))));
     }},

    // ---- an expression matched a word at a time
    {"_xmlRegNewExecCtxt", [](Call& c) {
         auto* comp = hostOf<xmlRegexpPtr>(c.handle(What::Regexp));
         const uint32_t fn = c.word(), data = c.word();
         auto io = std::make_unique<GuestIo>();
         io->bridge = &c.b;
         io->move = fn;
         io->context = data;
         // The host's callback is handed the handle, which there is once the
         // context is.
         Handle* h = c.b.keep(What::RegExec, io.get());
         if (!h) return c.ret(0);
         h->host = xmlRegNewExecCtxt(comp, fn ? onTransition : nullptr, h);
         h->io = std::move(io);
         if (h->host) return c.ret(h->guest);
         c.b.drop(h);
         c.ret(0);
     }},
    {"_xmlRegFreeExecCtxt", [](Call& c) {
         Handle* h = c.handle(What::RegExec);
         if (!h) return;
         xmlRegFreeExecCtxt(static_cast<xmlRegExecCtxtPtr>(h->host));
         dropNames(c.b, h);
         c.b.drop(h);
     }},
    {"_xmlRegExecPushString", [](Call& c) {
         Handle* h = c.handle(What::RegExec);
         const xmlChar* value = c.text();
         c.ret(xmlRegExecPushString(hostOf<xmlRegExecCtxtPtr>(h), value, payload(c.word())));
     }},
    {"_xmlRegExecPushString2", [](Call& c) {
         Handle* h = c.handle(What::RegExec);
         const xmlChar* value = c.text();
         const xmlChar* second = c.text();
         c.ret(xmlRegExecPushString2(hostOf<xmlRegExecCtxtPtr>(h), value, second, payload(c.word())));
     }},
    {"_xmlRegExecNextValues", [](Call& c) { nextValues(c, false); }},
    {"_xmlRegExecErrInfo", [](Call& c) { nextValues(c, true); }},
    {"_xmlRegexpPrint", [](Call& c) {
         const uint32_t stream = c.word();
         auto* regexp = hostOf<xmlRegexpPtr>(c.handle(What::Regexp));
         onStream(c, stream, [&](FILE* f) {
             xmlRegexpPrint(f, regexp);
             return 0;
         });
     }},

    // ---- automata
    {"_xmlNewAutomata", [](Call& c) { c.hold(What::Automata, xmlNewAutomata()); }},
    {"_xmlFreeAutomata", [](Call& c) {
         Handle* h = c.handle(What::Automata);
         if (h) xmlFreeAutomata(static_cast<xmlAutomataPtr>(h->host));
         dropParts(c.b, h, What::AutomataState);
         c.b.drop(h);
     }},
    {"_xmlAutomataGetInitState", [](Call& c) {
         Handle* h = c.handle(What::Automata);
         c.ret(h ? partOf(c.b, *h, What::AutomataState, xmlAutomataGetInitState(static_cast<xmlAutomataPtr>(h->host))) : 0);
     }},
    {"_xmlAutomataNewState", [](Call& c) {
         Handle* h = c.handle(What::Automata);
         c.ret(h ? partOf(c.b, *h, What::AutomataState, xmlAutomataNewState(static_cast<xmlAutomataPtr>(h->host))) : 0);
     }},
    {"_xmlAutomataSetFinalState", [](Call& c) {
         auto* am = hostOf<xmlAutomataPtr>(c.handle(What::Automata));
         c.ret(xmlAutomataSetFinalState(am, hostOf<xmlAutomataStatePtr>(c.handle(What::AutomataState))));
     }},
    {"_xmlAutomataNewTransition", [](Call& c) {
         Between w(c);
         const xmlChar* token = c.text();
         w.answer(c, xmlAutomataNewTransition(w.host, w.from, w.to, token, payload(c.word())));
     }},
    {"_xmlAutomataNewTransition2", transition2<xmlAutomataNewTransition2>},
    {"_xmlAutomataNewNegTrans", transition2<xmlAutomataNewNegTrans>},
    {"_xmlAutomataNewCountTrans", countedTransition<xmlAutomataNewCountTrans>},
    {"_xmlAutomataNewOnceTrans", countedTransition<xmlAutomataNewOnceTrans>},
    {"_xmlAutomataNewCountTrans2", countedTransition2<xmlAutomataNewCountTrans2>},
    {"_xmlAutomataNewOnceTrans2", countedTransition2<xmlAutomataNewOnceTrans2>},
    {"_xmlAutomataNewAllTrans", numberedTransition<xmlAutomataNewAllTrans>},
    {"_xmlAutomataNewCountedTrans", numberedTransition<xmlAutomataNewCountedTrans>},
    {"_xmlAutomataNewCounterTrans", numberedTransition<xmlAutomataNewCounterTrans>},
    {"_xmlAutomataNewEpsilon", [](Call& c) {
         Between w(c);
         w.answer(c, xmlAutomataNewEpsilon(w.host, w.from, w.to));
     }},
    {"_xmlAutomataNewCounter", [](Call& c) {
         auto* am = hostOf<xmlAutomataPtr>(c.handle(What::Automata));
         const int least = c.integer();
         c.ret(xmlAutomataNewCounter(am, least, c.integer()));
     }},
    {"_xmlAutomataIsDeterminist", [](Call& c) {
         c.ret(xmlAutomataIsDeterminist(hostOf<xmlAutomataPtr>(c.handle(What::Automata))));
     }},
    // The states go into the expression, and are the automaton's no more.
    {"_xmlAutomataCompile", [](Call& c) {
         Handle* h = c.handle(What::Automata);
         c.hold(What::Regexp, h ? xmlAutomataCompile(static_cast<xmlAutomataPtr>(h->host)) : nullptr);
         dropParts(c.b, h, What::AutomataState);
     }},

    // ---- text made by a format
    {"_xmlStrPrintf", [](Call& c) {
         const uint32_t to = c.word();
         const int room = c.integer();
         const xmlChar* format = c.text();
         putFormatted(c, to, room, format, formatted(c, format));
     }, true},
    {"_xmlStrVPrintf", [](Call& c) {
         const uint32_t to = c.word();
         const int room = c.integer();
         const xmlChar* format = c.text();
         uint32_t at = c.word();
         putFormatted(c, to, room, format, format && c.b.format
             ? c.b.format(reinterpret_cast<const char*>(format), [&] {
                   const uint32_t v = c.holds(at, 4) ? c.m().read<uint32_t>(at) : 0;
                   at += 4;
                   return v;
               }) : std::string());
     }, true},
};

}  // namespace

}  // namespace ios32
