// Part of core/src/bridge/xml_bridge.mm: the ways of validating a document beside its DTD -- RELAX NG, Schematron, what is left of XML Schema -- and the types and values of XML Schema by themselves.

namespace ios32 {

namespace {

template <>
struct Take<xmlRelaxNGParserCtxtPtr> : TakeHandle<What::RelaxParser, xmlRelaxNGParserCtxtPtr> {};
template <>
struct Take<xmlSchemaParserCtxtPtr> : TakeHandle<What::SchemaParser, xmlSchemaParserCtxtPtr> {};

// (context, where its error, its warning and what they are handed go)
template <What what>
void getErrors(Call& c) {
    Handle* h = c.handle(what);
    if (!h) return c.ret(-1);
    const uint32_t words[3] = {h->errors ? h->errors->error : 0, h->errors ? h->errors->warning : 0,
                               h->errors ? h->errors->context : 0};
    for (uint32_t w : words)
        if (const uint32_t to = c.word(); c.holds(to, 4)) c.m().write<uint32_t>(to, w);
    c.ret(0);
}

// (context, document, element): what is asked of an element while a document
// is walked by the program.
template <int (*fn)(xmlRelaxNGValidCtxtPtr, xmlDocPtr, xmlNodePtr)>
void relaxElement(Call& c) {
    auto* v = hostOf<xmlRelaxNGValidCtxtPtr>(c.handle(What::RelaxValid));
    xmlDocPtr doc = c.doc();
    xmlNodePtr n = c.node();
    c.b.pullTree(n);
    c.b.pullUp(n);
    c.ret(fn(v, doc, n));
}
template <void (*dump)(FILE*, xmlRelaxNGPtr)>
void relaxDump(Call& c) {
    const uint32_t handle = c.word();
    auto* schema = hostOf<xmlRelaxNGPtr>(c.handle(What::Relax));
    onStream(c, handle, [&](FILE* f) {
        dump(f, schema);
        return 0;
    });
}

// ---- types
//
// The types there are without a schema are the library's own, one of each, and
// a program reads their struct.

constexpr uint32_t kTypeSize = 120;
uint32_t typeShown(XmlState& b, xmlSchemaTypePtr type) {
    if (!type) return 0;
    if (type->type != XML_SCHEMA_TYPE_BASIC && type->type != XML_SCHEMA_TYPE_SIMPLE &&
        type->type != XML_SCHEMA_TYPE_COMPLEX)
        return b.token(type);  // a part of anyType's content, which is another struct
    if (Handle* h = b.handleFor(type, What::SchemaType)) return h->guest;
    Handle* h = b.keep(What::SchemaType, type, kTypeSize);
    if (!h) return 0;
    const uint32_t at = h->guest;
    uint32_t w[kTypeSize / 4] = {};
    w[0] = type->type;
    w[2] = b.lendStatic(type->name);
    w[12] = static_cast<uint32_t>(type->flags);
    w[13] = type->contentType;
    w[14] = b.lendStatic(type->base);
    w[15] = b.lendStatic(type->baseNs);
    w[22] = static_cast<uint32_t>(type->builtInType);
    w[28] = b.lendStatic(type->targetNamespace);
    w[7] = typeShown(b, type->subtypes);
    w[16] = typeShown(b, type->baseType);
    w[21] = b.token(type->attributeWildcard);
    w[26] = typeShown(b, type->contentTypeDef);
    memcpy(b.memory().host(at), w, sizeof w);
    return at;
}
template <>
struct Take<xmlSchemaTypePtr> : TakeHandle<What::SchemaType, xmlSchemaTypePtr> {};

// ---- values
//
// One may have others after it, which go with it. A string it was made of is
// the value's from then on, and the block the program gave is freed with it.

template <>
struct Take<xmlSchemaValPtr> : TakeHandle<What::SchemaValue, xmlSchemaValPtr> {};
uint32_t valueShown(XmlState& b, xmlSchemaValPtr value) {
    if (!value) return 0;
    Handle* h = b.handleFor(value, What::SchemaValue);
    if (!h) h = b.keep(What::SchemaValue, value);
    return h ? h->guest : 0;
}
void forgetValues(XmlState& b, xmlSchemaValPtr first) {
    for (xmlSchemaValPtr v = first; v; v = xmlSchemaValueGetNext(v)) b.drop(b.handleFor(v, What::SchemaValue));
}
// (..., text or name, name) -- the value made of them.
template <int strings, class F>
void newValue(Call& c, F&& make) {
    uint32_t at[2] = {};
    xmlChar* text[2] = {};
    for (int i = 0; i < strings; ++i) {
        at[i] = c.word();
        text[i] = xmlStrdup(c.b.textAt(at[i]));
    }
    xmlSchemaValPtr value = make(text);
    Handle* h = c.hold(What::SchemaValue, value);
    for (int i = 0; i < strings; ++i)
        if (!value && text[i]) xmlFree(text[i]);
        else if (h && at[i]) h->lent[static_cast<uint16_t>(0xfff0 + i)] = at[i];
}
// Where a value found is to go, if anywhere.
void valueTo(Call& c, uint32_t to, xmlSchemaValPtr value) {
    if (c.b.ended || !c.holds(to, 4)) {
        if (value) xmlSchemaFreeValue(value);
        return;
    }
    c.m().write<uint32_t>(to, valueShown(c.b, value));
}
template <int (*check)(xmlSchemaTypePtr, const xmlChar*, xmlSchemaValPtr*, xmlNodePtr)>
void valueOfNode(Call& c) {
    auto* type = Take<xmlSchemaTypePtr>::from(c);
    const xmlChar* text = c.text();
    const uint32_t to = c.word();
    // An attribute of the type ID is entered in its document's table.
    c.edit();
    xmlNodePtr n = c.node();
    c.b.pullUp(n);
    if (n) c.b.pullDoc(n->doc);
    xmlSchemaValPtr value = nullptr;
    c.ret(check(type, text, to ? &value : nullptr, n));
    valueTo(c, to, value);
}

// ---- facets
//
// A facet is a struct the program makes and fills, and the library completes
// when it is checked against its type.

constexpr uint32_t kFacetSize = 40;
constexpr uint32_t kFacetValue = 8, kFacetFixed = 24, kFacetSpace = 28, kFacetVal = 32, kFacetRegexp = 36;
xmlSchemaFacetPtr facetAt(Call& c, uint32_t at) {
    Handle* h = c.b.handleOf(at, What::Facet);
    if (!h) return nullptr;
    auto* f = static_cast<xmlSchemaFacetPtr>(h->host);
    GuestMemory& m = c.m();
    f->type = static_cast<xmlSchemaTypeType>(m.read<uint32_t>(at));
    f->value = c.b.textAt(m.read<uint32_t>(at + kFacetValue));
    f->fixed = m.read<int32_t>(at + kFacetFixed);
    f->whitespace = m.read<int32_t>(at + kFacetSpace);
    f->val = hostOf<xmlSchemaValPtr>(c.b.handleOf(m.read<uint32_t>(at + kFacetVal), What::SchemaValue));
    return f;
}
template <>
struct Take<xmlSchemaFacetPtr> {
    static xmlSchemaFacetPtr from(Call& c) { return facetAt(c, c.word()); }
};
void showFacet(Call& c, uint32_t at, xmlSchemaFacetPtr f) {
    if (!f || c.b.ended) return;
    GuestMemory& m = c.m();
    m.write<int32_t>(at + kFacetSpace, f->whitespace);
    m.write<uint32_t>(at + kFacetVal, valueShown(c.b, f->val));
    m.write<uint32_t>(at + kFacetRegexp, c.b.token(f->regexp));
}
// (type or what stands for it, facet, text, value, where the length goes, ...)
template <class F>
void lengthTo(Call& c, uint32_t to, F&& f) {
    unsigned long length = 0;
    c.ret(f(&length));
    if (!c.b.ended && c.holds(to, 4)) c.m().write<uint32_t>(to, static_cast<uint32_t>(length));
}

// ---- a schema put between a parser and its handlers
//
// What the program's parser calls is then the library's, which validates what
// it hears and calls the program's. The table the guest gets names a trap for
// each of its handlers; the words it was called with are handed on as they
// are, and only what the library looks at is made the host's.

constexpr uint16_t kSaxStartNs = 29, kSaxEndNs = 30, kSaxCharacters = 17, kSaxSpace = 18, kSaxCData = 25,
                   kSaxReference = 16, kSaxMagicAt = 27;

const xmlChar* plugsName(const Plug& p, const xmlChar* name) { return name ? xmlDictLookup(p.names, name, -1) : nullptr; }
// Calls the program's own handler with what the trap was called with.
void tellPlug(Plug& p, uint32_t slot) {
    if (p.bridge->ended || !p.words[slot]) return;
    std::vector<uint32_t> args = p.args;
    if (!args.empty()) args[0] = p.data;
    p.bridge->enter(p.words[slot], args, &p.answer);
}
template <uint32_t slot>
void plugged(Call& c) {
    auto it = c.b.plugs.find(c.word());
    if (it == c.b.plugs.end()) return c.ret(0);
    Plug& p = *it->second;
    const std::vector<uint32_t> outer = std::exchange(p.args, {});
    const uint32_t outer_answer = std::exchange(p.answer, 0);
    c.at = 0;
    for (int i = 0; i < 16; ++i) p.args.push_back(c.word());
    const std::vector<uint32_t> a = p.args;
    auto name = [&](uint32_t word) { return plugsName(p, c.b.textAt(word)); };
    void* to = p.context;
    if constexpr (slot == kSaxStartNs) {
        std::vector<const xmlChar*> spaces, attributes;
        const int n_spaces = static_cast<int>(a[4]), n_attributes = static_cast<int>(a[6]);
        for (int i = 0; i < 2 * n_spaces && c.holds(a[5] + 4 * i, 4); ++i)
            spaces.push_back(name(c.m().read<uint32_t>(a[5] + 4 * i)));
        for (int i = 0; i < 5 * n_attributes && c.holds(a[8] + 4 * i, 4); ++i) {
            const uint32_t word = c.m().read<uint32_t>(a[8] + 4 * i);
            // The value's two ends are addresses in one string.
            attributes.push_back(i % 5 < 3 ? name(word) : word ? c.m().host(word) : nullptr);
        }
        p.table->startElementNs(to, name(a[1]), name(a[2]), name(a[3]), static_cast<int>(spaces.size() / 2),
                                spaces.empty() ? nullptr : spaces.data(), static_cast<int>(attributes.size() / 5),
                                static_cast<int>(a[7]), attributes.empty() ? nullptr : attributes.data());
    } else if constexpr (slot == kSaxEndNs) {
        p.table->endElementNs(to, name(a[1]), name(a[2]), name(a[3]));
    } else if constexpr (slot == kSaxReference) {
        p.table->reference(to, name(a[1]));
    } else if constexpr (slot == kSaxCharacters || slot == kSaxSpace || slot == kSaxCData) {
        const char* bytes = c.bytes(a[1], static_cast<int>(a[2]));
        // A copy: the program's handler may move what is in its memory.
        const std::string text = bytes ? std::string(bytes, a[2]) : std::string();
        auto* fn = slot == kSaxCharacters ? p.table->characters
                   : slot == kSaxSpace    ? p.table->ignorableWhitespace : p.table->cdataBlock;
        if (bytes && fn) fn(to, BAD_CAST text.data(), static_cast<int>(text.size()));
    } else {
        tellPlug(p, slot);
    }
    c.ret(p.answer);
    p.args = outer;
    p.answer = outer_answer;
}
constexpr const char* kPlugTraps[32] = {
    "_ios32_xml_plug_0", "_ios32_xml_plug_1", "_ios32_xml_plug_2", "_ios32_xml_plug_3", "_ios32_xml_plug_4",
    "_ios32_xml_plug_5", "_ios32_xml_plug_6", "_ios32_xml_plug_7", "_ios32_xml_plug_8", "_ios32_xml_plug_9",
    "_ios32_xml_plug_10", "_ios32_xml_plug_11", "_ios32_xml_plug_12", "_ios32_xml_plug_13", "_ios32_xml_plug_14",
    "_ios32_xml_plug_15", "_ios32_xml_plug_16", "_ios32_xml_plug_17", "_ios32_xml_plug_18", "_ios32_xml_plug_19",
    "_ios32_xml_plug_20", "_ios32_xml_plug_21", "_ios32_xml_plug_22", "_ios32_xml_plug_23", "_ios32_xml_plug_24",
    "_ios32_xml_plug_25", "_ios32_xml_plug_26", nullptr, nullptr, "_ios32_xml_plug_29", "_ios32_xml_plug_30", nullptr};

void plug(Call& c) {
    auto* v = hostOf<xmlSchemaValidCtxtPtr>(c.handle(What::SchemaValid));
    const uint32_t sax_at = c.word(), data_at = c.word();
    if (!v || !c.holds(sax_at, 4) || !c.holds(data_at, 4)) return c.ret(0);
    GuestMemory& m = c.m();
    auto p = std::make_unique<Plug>();
    p->bridge = &c.b;
    p->sax_at = sax_at;
    p->data_at = data_at;
    p->sax = m.read<uint32_t>(sax_at);
    p->data = m.read<uint32_t>(data_at);
    xmlSAXHandler& u = p->user;
    if (p->sax) {
        if (!c.holds(p->sax, sizeof p->words)) return c.ret(0);
        memcpy(p->words, m.host(p->sax), sizeof p->words);
        u.initialized = p->words[kSaxMagicAt];
        const uint32_t* w = p->words;
        if (w[kSaxStartNs])
            u.startElementNs = [](void* p, const xmlChar*, const xmlChar*, const xmlChar*, int, const xmlChar**, int, int,
                                  const xmlChar**) { tellPlug(*static_cast<Plug*>(p), kSaxStartNs); };
        if (w[kSaxEndNs])
            u.endElementNs = [](void* p, const xmlChar*, const xmlChar*, const xmlChar*) {
                tellPlug(*static_cast<Plug*>(p), kSaxEndNs);
            };
        if (w[14]) u.startElement = [](void*, const xmlChar*, const xmlChar**) {};
        if (w[15]) u.endElement = [](void*, const xmlChar*) {};
        if (w[kSaxReference])
            u.reference = [](void* p, const xmlChar*) { tellPlug(*static_cast<Plug*>(p), kSaxReference); };
        if (w[kSaxCharacters])
            u.characters = [](void* p, const xmlChar*, int) { tellPlug(*static_cast<Plug*>(p), kSaxCharacters); };
        if (w[kSaxSpace] == w[kSaxCharacters]) u.ignorableWhitespace = u.characters;
        else if (w[kSaxSpace])
            u.ignorableWhitespace = [](void* p, const xmlChar*, int) { tellPlug(*static_cast<Plug*>(p), kSaxSpace); };
        if (w[kSaxCData])
            u.cdataBlock = [](void* p, const xmlChar*, int) { tellPlug(*static_cast<Plug*>(p), kSaxCData); };
        p->table = &u;
        p->context = p.get();
    }
    p->host = xmlSchemaSAXPlug(v, &p->table, &p->context);
    if (!p->host) return c.ret(0);
    p->names = xmlDictCreate();
    // What it is known by, its table, and what the table's handlers are given.
    const uint32_t at = c.b.heap.alloc(16), table = c.b.heap.alloc(128);
    uint32_t words[32] = {};
    for (uint32_t i = 0; i < 32; ++i) {
        const bool heard = i == kSaxStartNs || i == kSaxEndNs || i == kSaxCharacters || i == kSaxSpace || i == kSaxCData ||
                           i == kSaxReference;
        if (kPlugTraps[i] && (heard || p->words[i]) && i != 14 && i != 15) words[i] = c.b.trap(kPlugTraps[i]);
    }
    words[kSaxMagicAt] = XML_SAX2_MAGIC;
    memcpy(m.host(table), words, sizeof words);
    p->guest_table = table;
    m.write<uint32_t>(sax_at, table);
    m.write<uint32_t>(data_at, at);
    c.b.plugs[at] = std::move(p);
    c.ret(at);
}
void unplug(Call& c) {
    auto it = c.b.plugs.find(c.word());
    if (it == c.b.plugs.end()) return c.ret(-1);
    const uint32_t at = it->first;
    std::unique_ptr<Plug> p = std::move(it->second);
    c.b.plugs.erase(it);
    c.ret(xmlSchemaSAXUnplug(p->host));
    xmlDictFree(p->names);
    if (c.holds(p->sax_at, 4)) c.m().write<uint32_t>(p->sax_at, p->sax);
    if (p->sax && c.holds(p->data_at, 4)) c.m().write<uint32_t>(p->data_at, p->data);
    c.b.heap.free(p->guest_table);
    c.b.heap.free(at);
}

// Where an error is, asked of the program: a file's name of its own and a line.
int locate(void* p, const char** file, unsigned long* line) {
    Home home;
    auto* io = static_cast<GuestIo*>(p);
    XmlState& b = *io->bridge;
    const uint32_t cells = b.ended ? 0 : b.heap.alloc(8);
    if (!cells) return -1;
    GuestMemory& m = b.memory();
    m.write<uint32_t>(cells, 0);
    m.write<uint32_t>(cells + 4, 0);
    uint32_t got = static_cast<uint32_t>(-1);
    b.enter(io->move, {io->context, file ? cells : 0, line ? cells + 4 : 0}, &got);
    if (b.ended) return -1;
    if (file) *file = reinterpret_cast<const char*>(b.textAt(m.read<uint32_t>(cells)));
    if (line) *line = m.read<uint32_t>(cells + 4);
    b.heap.free(cells);
    return static_cast<int>(got);
}

const Entry kTypeEntries[] = {
    // ---- RELAX NG
    {"_xmlRelaxNGNewParserCtxt", [](Call& c) {
         const char* name = c.chars();
         const std::string path = hostPath(name);
         c.hold(What::RelaxParser, xmlRelaxNGNewParserCtxt(name ? path.c_str() : nullptr));
     }},
    {"_xmlRelaxNGNewMemParserCtxt", [](Call& c) {
         const uint32_t at = c.word();
         const int n = c.integer();
         auto kept = std::make_unique<std::string>(copyOf(c, at, n));
         xmlRelaxNGParserCtxtPtr p = at ? xmlRelaxNGNewMemParserCtxt(kept->data(), n) : nullptr;
         if (Handle* h = c.hold(What::RelaxParser, p)) h->text = std::move(kept);
     }},
    {"_xmlRelaxNGNewDocParserCtxt", [](Call& c) {
         xmlDocPtr doc = c.doc();
         c.b.pullDoc(doc);
         c.hold(What::RelaxParser, xmlRelaxNGNewDocParserCtxt(doc));
     }},
    {"_xmlRelaxNGFreeParserCtxt", letGo<What::RelaxParser, xmlRelaxNGFreeParserCtxt, xmlRelaxNGParserCtxtPtr>},
    {"_xmlRelaxParserSetFlag", is<xmlRelaxParserSetFlag>},
    {"_xmlRelaxNGSetParserErrors", setErrors<What::RelaxParser, xmlRelaxNGParserCtxtPtr, xmlRelaxNGSetParserErrors>},
    {"_xmlRelaxNGGetParserErrors", getErrors<What::RelaxParser>},
    {"_xmlRelaxNGSetParserStructuredErrors",
     setStructured<What::RelaxParser, xmlRelaxNGParserCtxtPtr, xmlRelaxNGSetParserStructuredErrors>},
    {"_xmlRelaxNGParse", [](Call& c) {
         auto* p = hostOf<xmlRelaxNGParserCtxtPtr>(c.handle(What::RelaxParser));
         c.hold(What::Relax, p ? xmlRelaxNGParse(p) : nullptr);
     }},
    {"_xmlRelaxNGFree", letGo<What::Relax, xmlRelaxNGFree, xmlRelaxNGPtr>},
    {"_xmlRelaxNGDump", relaxDump<xmlRelaxNGDump>},
    {"_xmlRelaxNGDumpTree", relaxDump<xmlRelaxNGDumpTree>},
    {"_xmlRelaxNGNewValidCtxt", [](Call& c) {
         c.hold(What::RelaxValid, xmlRelaxNGNewValidCtxt(hostOf<xmlRelaxNGPtr>(c.handle(What::Relax))));
     }},
    {"_xmlRelaxNGFreeValidCtxt", letGo<What::RelaxValid, xmlRelaxNGFreeValidCtxt, xmlRelaxNGValidCtxtPtr>},
    {"_xmlRelaxNGSetValidErrors", setErrors<What::RelaxValid, xmlRelaxNGValidCtxtPtr, xmlRelaxNGSetValidErrors>},
    {"_xmlRelaxNGGetValidErrors", getErrors<What::RelaxValid>},
    {"_xmlRelaxNGSetValidStructuredErrors",
     setStructured<What::RelaxValid, xmlRelaxNGValidCtxtPtr, xmlRelaxNGSetValidStructuredErrors>},
    {"_xmlRelaxNGValidateDoc", [](Call& c) {
         auto* v = hostOf<xmlRelaxNGValidCtxtPtr>(c.handle(What::RelaxValid));
         xmlDocPtr doc = c.doc();
         c.b.pullDoc(doc);
         c.ret(xmlRelaxNGValidateDoc(v, doc));
     }},
    {"_xmlRelaxNGValidatePushElement", relaxElement<xmlRelaxNGValidatePushElement>},
    {"_xmlRelaxNGValidatePopElement", relaxElement<xmlRelaxNGValidatePopElement>},
    {"_xmlRelaxNGValidateFullElement", relaxElement<xmlRelaxNGValidateFullElement>},
    {"_xmlRelaxNGValidatePushCData", [](Call& c) {
         auto* v = hostOf<xmlRelaxNGValidCtxtPtr>(c.handle(What::RelaxValid));
         const uint32_t at = c.word();
         const int n = c.integer();
         const std::string text = copyOf(c, at, n);
         c.ret(xmlRelaxNGValidatePushCData(v, at ? BAD_CAST text.c_str() : nullptr, n));
     }},
    // The types are the process's, which another guest may be using.
    {"_xmlRelaxNGInitTypes", is<xmlRelaxNGInitTypes>},
    {"_xmlRelaxNGCleanupTypes", nothing, true},

    // ---- Schematron
    {"_xmlSchematronNewParserCtxt", [](Call& c) {
         const char* name = c.chars();
         const std::string path = hostPath(name);
         c.hold(What::RuleParser, xmlSchematronNewParserCtxt(name ? path.c_str() : nullptr));
     }},
    {"_xmlSchematronNewMemParserCtxt", [](Call& c) {
         const uint32_t at = c.word();
         const int n = c.integer();
         auto kept = std::make_unique<std::string>(copyOf(c, at, n));
         xmlSchematronParserCtxtPtr p = at ? xmlSchematronNewMemParserCtxt(kept->data(), n) : nullptr;
         if (Handle* h = c.hold(What::RuleParser, p)) h->text = std::move(kept);
     }},
    {"_xmlSchematronNewDocParserCtxt", [](Call& c) {
         xmlDocPtr doc = c.doc();
         c.b.pullDoc(doc);
         c.hold(What::RuleParser, xmlSchematronNewDocParserCtxt(doc));
     }},
    {"_xmlSchematronFreeParserCtxt", letGo<What::RuleParser, xmlSchematronFreeParserCtxt, xmlSchematronParserCtxtPtr>},
    {"_xmlSchematronParse", [](Call& c) {
         auto* p = hostOf<xmlSchematronParserCtxtPtr>(c.handle(What::RuleParser));
         c.hold(What::Rules, p ? xmlSchematronParse(p) : nullptr);
     }},
    {"_xmlSchematronFree", letGo<What::Rules, xmlSchematronFree, xmlSchematronPtr>},
    {"_xmlSchematronNewValidCtxt", [](Call& c) {
         auto* rules = hostOf<xmlSchematronPtr>(c.handle(What::Rules));
         c.hold(What::RulesValid, xmlSchematronNewValidCtxt(rules, c.integer()));
     }},
    {"_xmlSchematronFreeValidCtxt", letGo<What::RulesValid, xmlSchematronFreeValidCtxt, xmlSchematronValidCtxtPtr>},
    {"_xmlSchematronSetValidStructuredErrors",
     setStructured<What::RulesValid, xmlSchematronValidCtxtPtr, xmlSchematronSetValidStructuredErrors>},
    {"_xmlSchematronValidateDoc", [](Call& c) {
         auto* v = hostOf<xmlSchematronValidCtxtPtr>(c.handle(What::RulesValid));
         xmlDocPtr doc = c.doc();
         c.b.pullDoc(doc);
         c.ret(xmlSchematronValidateDoc(v, doc));
     }},

    // ---- XML Schema
    {"_xmlSchemaGetParserErrors", getErrors<What::SchemaParser>},
    {"_xmlSchemaGetValidErrors", getErrors<What::SchemaValid>},
    {"_xmlSchemaValidateSetLocator", [](Call& c) {
         Handle* h = c.handle(What::SchemaValid);
         if (!h) return;
         h->io = std::make_unique<GuestIo>();
         h->io->bridge = &c.b;
         h->io->move = c.word();
         h->io->context = c.word();
         xmlSchemaValidateSetLocator(static_cast<xmlSchemaValidCtxtPtr>(h->host), h->io->move ? locate : nullptr, h->io.get());
     }},
    // It has one while it reads a file or a stream itself.
    {"_xmlSchemaValidCtxtGetParserCtxt", [](Call& c) {
         auto* v = hostOf<xmlSchemaValidCtxtPtr>(c.handle(What::SchemaValid));
         const xmlParserCtxt* running = v ? xmlSchemaValidCtxtGetParserCtxt(v) : nullptr;
         c.ret(0);
         for (auto& [guest, x] : c.b.ctxts)
             if (running && (x->host == running || x->running == running)) c.ret(guest);
     }},
    {"_xmlSchemaSAXPlug", plug},
    {"_xmlSchemaSAXUnplug", unplug},
    {"_ios32_xml_plug_0", plugged<0>},   {"_ios32_xml_plug_1", plugged<1>},   {"_ios32_xml_plug_2", plugged<2>},
    {"_ios32_xml_plug_3", plugged<3>},   {"_ios32_xml_plug_4", plugged<4>},   {"_ios32_xml_plug_5", plugged<5>},
    {"_ios32_xml_plug_6", plugged<6>},   {"_ios32_xml_plug_7", plugged<7>},   {"_ios32_xml_plug_8", plugged<8>},
    {"_ios32_xml_plug_9", plugged<9>},   {"_ios32_xml_plug_10", plugged<10>}, {"_ios32_xml_plug_11", plugged<11>},
    {"_ios32_xml_plug_12", plugged<12>}, {"_ios32_xml_plug_13", plugged<13>}, {"_ios32_xml_plug_14", plugged<14>},
    {"_ios32_xml_plug_15", plugged<15>}, {"_ios32_xml_plug_16", plugged<16>}, {"_ios32_xml_plug_17", plugged<17>},
    {"_ios32_xml_plug_18", plugged<18>}, {"_ios32_xml_plug_19", plugged<19>}, {"_ios32_xml_plug_20", plugged<20>},
    {"_ios32_xml_plug_21", plugged<21>}, {"_ios32_xml_plug_22", plugged<22>}, {"_ios32_xml_plug_23", plugged<23>},
    {"_ios32_xml_plug_24", plugged<24>}, {"_ios32_xml_plug_25", plugged<25>}, {"_ios32_xml_plug_26", plugged<26>},
    {"_ios32_xml_plug_29", plugged<29>}, {"_ios32_xml_plug_30", plugged<30>},

    // ---- its types
    {"_xmlSchemaInitTypes", is<xmlSchemaInitTypes>},
    {"_xmlSchemaGetPredefinedType", [](Call& c) {
         const xmlChar* name = c.text();
         c.ret(typeShown(c.b, xmlSchemaGetPredefinedType(name, c.text())));
     }},
    {"_xmlSchemaGetBuiltInType", [](Call& c) {
         c.ret(typeShown(c.b, xmlSchemaGetBuiltInType(static_cast<xmlSchemaValType>(c.word()))));
     }},
    {"_xmlSchemaGetBuiltInListSimpleTypeItemType", [](Call& c) {
         c.ret(typeShown(c.b, xmlSchemaGetBuiltInListSimpleTypeItemType(Take<xmlSchemaTypePtr>::from(c))));
     }},
    {"_xmlSchemaIsBuiltInTypeFacet", is<xmlSchemaIsBuiltInTypeFacet>},
    // The only ones a program is given are the library's own, which stay.
    {"_xmlSchemaFreeType", nothing},
    {"_xmlSchemaFreeWildcard", nothing},
    {"_xmlSchemaValidatePredefinedType", [](Call& c) {
         auto* type = Take<xmlSchemaTypePtr>::from(c);
         const xmlChar* text = c.text();
         const uint32_t to = c.word();
         xmlSchemaValPtr value = nullptr;
         c.ret(xmlSchemaValidatePredefinedType(type, text, to ? &value : nullptr));
         valueTo(c, to, value);
     }},
    {"_xmlSchemaValPredefTypeNode", valueOfNode<xmlSchemaValPredefTypeNode>},
    {"_xmlSchemaValPredefTypeNodeNoNorm", valueOfNode<xmlSchemaValPredefTypeNodeNoNorm>},
    {"_xmlSchemaCollapseString", is<xmlSchemaCollapseString>},
    {"_xmlSchemaWhiteSpaceReplace", is<xmlSchemaWhiteSpaceReplace>},

    // ---- its values
    {"_xmlSchemaNewStringValue", [](Call& c) {
         const auto type = static_cast<xmlSchemaValType>(c.word());
         newValue<1>(c, [&](xmlChar** text) { return xmlSchemaNewStringValue(type, text[0]); });
     }},
    {"_xmlSchemaNewNOTATIONValue", [](Call& c) {
         newValue<2>(c, [](xmlChar** text) { return xmlSchemaNewNOTATIONValue(text[0], text[1]); });
     }},
    {"_xmlSchemaNewQNameValue", [](Call& c) {
         newValue<2>(c, [](xmlChar** text) { return xmlSchemaNewQNameValue(text[0], text[1]); });
     }},
    {"_xmlSchemaFreeValue", [](Call& c) {
         auto* value = Take<xmlSchemaValPtr>::from(c);
         if (!value) return;
         forgetValues(c.b, value);
         xmlSchemaFreeValue(value);
     }},
    {"_xmlSchemaCopyValue", [](Call& c) {
         c.ret(valueShown(c.b, xmlSchemaCopyValue(Take<xmlSchemaValPtr>::from(c))));
     }},
    {"_xmlSchemaValueAppend", is<xmlSchemaValueAppend>},
    {"_xmlSchemaValueGetNext", [](Call& c) {
         c.ret(valueShown(c.b, xmlSchemaValueGetNext(Take<xmlSchemaValPtr>::from(c))));
     }},
    {"_xmlSchemaValueGetAsString", is<xmlSchemaValueGetAsString>},
    {"_xmlSchemaValueGetAsBoolean", is<xmlSchemaValueGetAsBoolean>},
    {"_xmlSchemaGetValType", is<xmlSchemaGetValType>},
    {"_xmlSchemaCompareValues", is<xmlSchemaCompareValues>},
    {"_xmlSchemaCompareValuesWhtsp", is<xmlSchemaCompareValuesWhtsp>},
    {"_xmlSchemaGetCanonValue", [](Call& c) {
         auto* value = Take<xmlSchemaValPtr>::from(c);
         const uint32_t to = c.word();
         const xmlChar* text = nullptr;
         c.ret(c.holds(to, 4) ? xmlSchemaGetCanonValue(value, &text) : -1);
         if (c.holds(to, 4)) c.m().write<uint32_t>(to, c.b.guestText(text));
         if (text) xmlFree(const_cast<xmlChar*>(text));
     }},
    {"_xmlSchemaGetCanonValueWhtsp", [](Call& c) {
         auto* value = Take<xmlSchemaValPtr>::from(c);
         const uint32_t to = c.word();
         const auto space = static_cast<xmlSchemaWhitespaceValueType>(c.word());
         const xmlChar* text = nullptr;
         c.ret(c.holds(to, 4) ? xmlSchemaGetCanonValueWhtsp(value, &text, space) : -1);
         if (c.holds(to, 4)) c.m().write<uint32_t>(to, c.b.guestText(text));
         if (text) xmlFree(const_cast<xmlChar*>(text));
     }},

    // ---- its facets
    {"_xmlSchemaNewFacet", [](Call& c) {
         Handle* h = c.b.keep(What::Facet, xmlSchemaNewFacet(), kFacetSize);
         c.ret(h ? h->guest : 0);
     }},
    {"_xmlSchemaFreeFacet", [](Call& c) {
         const uint32_t at = c.word();
         xmlSchemaFacetPtr f = facetAt(c, at);
         if (!f) return;
         forgetValues(c.b, f->val);
         f->value = nullptr;
         xmlSchemaFreeFacet(f);
         c.b.drop(c.b.handleOf(at, What::Facet));
     }},
    {"_xmlSchemaCheckFacet", [](Call& c) {
         const uint32_t at = c.word();
         xmlSchemaFacetPtr f = facetAt(c, at);
         auto* type = Take<xmlSchemaTypePtr>::from(c);
         auto* parser = Take<xmlSchemaParserCtxtPtr>::from(c);
         c.ret(xmlSchemaCheckFacet(f, type, parser, c.text()));
         showFacet(c, at, f);
     }},
    {"_xmlSchemaGetFacetValueAsULong", is<xmlSchemaGetFacetValueAsULong>},
    {"_xmlSchemaValidateFacet", is<xmlSchemaValidateFacet>},
    {"_xmlSchemaValidateFacetWhtsp", is<xmlSchemaValidateFacetWhtsp>},
    {"_xmlSchemaValidateLengthFacet", [](Call& c) {
         auto* type = Take<xmlSchemaTypePtr>::from(c);
         auto* f = Take<xmlSchemaFacetPtr>::from(c);
         const xmlChar* text = c.text();
         auto* value = Take<xmlSchemaValPtr>::from(c);
         lengthTo(c, c.word(), [&](unsigned long* n) { return xmlSchemaValidateLengthFacet(type, f, text, value, n); });
     }},
    {"_xmlSchemaValidateLengthFacetWhtsp", [](Call& c) {
         auto* f = Take<xmlSchemaFacetPtr>::from(c);
         const auto type = static_cast<xmlSchemaValType>(c.word());
         const xmlChar* text = c.text();
         auto* value = Take<xmlSchemaValPtr>::from(c);
         const uint32_t to = c.word();
         const auto space = static_cast<xmlSchemaWhitespaceValueType>(c.word());
         lengthTo(c, to, [&](unsigned long* n) {
             return xmlSchemaValidateLengthFacetWhtsp(f, type, text, value, n, space);
         });
     }},
    {"_xmlSchemaValidateListSimpleTypeFacet", [](Call& c) {
         auto* f = Take<xmlSchemaFacetPtr>::from(c);
         const xmlChar* text = c.text();
         const uint32_t actual = c.word();
         lengthTo(c, c.word(), [&](unsigned long* n) {
             return xmlSchemaValidateListSimpleTypeFacet(f, text, actual, n);
         });
     }},
};

}  // namespace

}  // namespace ios32
