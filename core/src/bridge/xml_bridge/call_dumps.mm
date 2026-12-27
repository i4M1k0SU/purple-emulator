// Part of core/src/bridge/xml_bridge.mm: trees written out other ways than as XML -- libxml2's own debugging, its shell, canonical XML -- and nodes moved between documents with a wrapper's help.

namespace ios32 {

namespace {

// ---- what a tree is made of, printed

// (stream, a node or a list of them, how deep)
template <class T, void (*dump)(FILE*, T, int), bool list>
void dumpNode(Call& c) {
    const uint32_t handle = c.word();
    xmlNodePtr n = c.nodeOrNs();
    const int depth = c.integer();
    for (xmlNodePtr each = n; each && each->type != XML_NAMESPACE_DECL; each = list ? each->next : nullptr)
        c.b.pullTree(each);
    onStream(c, handle, [&](FILE* f) {
        dump(f, reinterpret_cast<T>(n), depth);
        return 0;
    });
}
template <void (*dump)(FILE*, xmlDocPtr)>
void dumpDoc(Call& c) {
    const uint32_t handle = c.word();
    xmlDocPtr doc = c.doc();
    c.b.pullDoc(doc);
    onStream(c, handle, [&](FILE* f) {
        dump(f, doc);
        return 0;
    });
}

// ---- the shell
//
// The guest's struct is filled from the host's and the other way: a command
// can go to another node, or load another document in place of its own.

constexpr uint32_t kShellSize = 28, kShellDoc = 4, kShellNode = 8, kShellPath = 12, kShellLoaded = 16,
                   kShellOutput = 20;

thread_local uint32_t t_shell_input = 0;
// The line the program's function answers with is one the host frees.
char* readShellLine(char* prompt) {
    if (!t_op || t_op->b.ended || !t_shell_input) return nullptr;
    XmlState& b = t_op->b;
    const uint32_t asked = b.guestText(BAD_CAST prompt);
    uint32_t got = 0;
    b.enter(t_shell_input, {asked}, &got);
    if (b.ended) return nullptr;
    if (asked) b.heap.free(asked);
    const xmlChar* text = b.textAt(got);
    char* line = text ? strdup(reinterpret_cast<const char*>(text)) : nullptr;
    if (got) b.heap.free(got);
    return line;
}

template <int (*command)(xmlShellCtxtPtr, char*, xmlNodePtr, xmlNodePtr)>
void shellCommand(Call& c) {
    const uint32_t at = c.word();
    if (!c.holds(at, kShellSize)) return c.ret(-1);
    c.edit();
    GuestMemory& m = c.m();
    // Where it says it is goes into a room of the caller's.
    const bool answers = command == xmlShellPwd;
    const uint32_t arg_at = c.word();
    const xmlChar* given = answers ? nullptr : c.b.textAt(arg_at);
    std::string arg = given ? reinterpret_cast<const char*>(given) : "";
    if (command == xmlShellLoad || command == xmlShellWrite || command == xmlShellSave || command == xmlShellValidate)
        arg = hostPath(arg.c_str());
    arg.resize(std::max<size_t>(arg.size(), 512));
    xmlNodePtr n = c.node(), n2 = c.node();

    auto linked = [&](uint32_t word, uint32_t kinds) -> void* {
        Slot* s = c.b.find(word, kinds);
        return s ? s->host : nullptr;
    };
    XPathCtx* x = xpathAt(c, m.read<uint32_t>(at + kShellPath));
    const uint32_t name = m.read<uint32_t>(at);
    xmlShellCtxt shell{};
    shell.filename = reinterpret_cast<char*>(xmlStrdup(c.b.textAt(name)));
    shell.doc = static_cast<xmlDocPtr>(linked(m.read<uint32_t>(at + kShellDoc), kDocOnly));
    shell.node = static_cast<xmlNodePtr>(linked(m.read<uint32_t>(at + kShellNode), kAnyNode));
    shell.pctxt = x ? x->host : nullptr;
    shell.loaded = m.read<int32_t>(at + kShellLoaded);
    c.b.pullDoc(shell.doc);
    c.b.pullTree(n);
    const xmlShellCtxt was = shell;
    const int rc = onStream(c, m.read<uint32_t>(at + kShellOutput), [&](FILE* f) {
        shell.output = f;
        return command(&shell, given || answers ? arg.data() : nullptr, n, n2);
    });
    c.ret(rc);
    if (c.b.ended) return;
    if (answers && rc == 0 && c.holds(arg_at, static_cast<uint32_t>(strlen(arg.c_str())) + 1))
        strcpy(reinterpret_cast<char*>(m.host(arg_at)), arg.c_str());
    if (shell.pctxt != was.pctxt) {
        // Freed with the document it was for.
        if (x) dropXPath(c, *x);
        m.write<uint32_t>(at + kShellPath, newXPath(c, shell.pctxt, c.b.guestOf(shell.doc)));
    }
    if (shell.filename != was.filename) {
        if (name) c.b.heap.free(name);
        m.write<uint32_t>(at, c.b.guestText(BAD_CAST shell.filename));
    }
    if (shell.doc != was.doc) m.write<uint32_t>(at + kShellDoc, c.b.guestOf(shell.doc));
    if (shell.node != was.node) m.write<uint32_t>(at + kShellNode, c.b.guestOf(shell.node));
    m.write<int32_t>(at + kShellLoaded, shell.loaded);
    if (shell.filename) xmlFree(shell.filename);
}

// ---- canonical XML

// The prefixes a call names, up to a null.
std::vector<xmlChar*> prefixesAt(Call& c, uint32_t at) {
    std::vector<xmlChar*> names;
    for (; c.holds(at, 4) && c.m().read<uint32_t>(at); at += 4)
        names.push_back(const_cast<xmlChar*>(c.b.textAt(c.m().read<uint32_t>(at))));
    if (!names.empty()) names.push_back(nullptr);
    return names;
}
int isVisible(void* p, xmlNodePtr node, xmlNodePtr parent) {
    auto* io = static_cast<GuestIo*>(p);
    XmlState& b = *io->bridge;
    if (b.ended) return 0;
    // A namespace is shown as one of its own, which goes when it is answered.
    uint32_t got = 0;
    const uint32_t at = b.guestOf(node);
    b.enter(io->move, {io->context, at, b.guestOf(parent)}, &got);
    return static_cast<int>(got);
}
// The answer is the last flush's, how many bytes went out: none do of an
// output that only collects.
int flushed(bool collects, int rc) { return collects ? std::min(rc, 0) : rc; }
// The document, which of its nodes, and how: what these begin with.
struct Canonical {
    xmlDocPtr doc;
    xmlNodeSetPtr nodes;
    int mode;
    std::vector<xmlChar*> prefixes;
    int comments;
    explicit Canonical(Call& c) : doc(c.doc()) {
        c.b.pullDoc(doc);
        const uint32_t set = c.word();
        nodes = hostSet(c, set);
        mode = c.integer();
        prefixes = prefixesAt(c, c.word());
        comments = c.integer();
    }
    ~Canonical() {
        if (nodes) xmlXPathFreeNodeSet(nodes);
    }
    xmlChar** names() { return prefixes.empty() ? nullptr : prefixes.data(); }
};

// ---- nodes from one document to another
//
// The wrapper's struct is the guest's: its own word, and the function libxml2
// asks for a namespace.

constexpr uint32_t kWrapSize = 16, kWrapAsks = 12;
xmlNsPtr namespaceFor(xmlDOMWrapCtxtPtr wrap, xmlNodePtr node, const xmlChar* name, const xmlChar* prefix) {
    if (!t_op || t_op->b.ended) return nullptr;
    XmlState& b = t_op->b;
    const uint32_t at = wordOf(wrap->_private);
    const uint32_t one = b.guestText(name), two = b.guestText(prefix);
    uint32_t got = 0;
    b.enter(b.memory().read<uint32_t>(at + kWrapAsks), {at, b.guestOf(node), one, two}, &got);
    if (b.ended) return nullptr;
    for (uint32_t g : {one, two})
        if (g) b.heap.free(g);
    Slot* s = b.find(got, kNsOnly);
    if (s) b.pull(s);
    return s ? static_cast<xmlNsPtr>(s->host) : nullptr;
}
xmlDOMWrapCtxtPtr wrapper(Call& c) {
    Handle* h = c.handle(What::DomWrap);
    auto* wrap = hostOf<xmlDOMWrapCtxtPtr>(h);
    if (wrap) wrap->getNsForNodeFunc = c.m().read<uint32_t>(h->guest + kWrapAsks) ? namespaceFor : nullptr;
    return wrap;
}

// ---- entities
//
// One that no DTD has is freed by the table it is in or not at all, and no
// callback says so. A DTD's may be in a program's table as well.
void freeLoose(XmlState& b, const std::set<xmlEntityPtr>& loose) {
    xmlHashTablePtr table = loose.empty() ? nullptr : xmlCreateEntitiesTable();
    if (!table) return;
    for (xmlEntityPtr e : loose) {
        b.hostFrees(reinterpret_cast<xmlNodePtr>(e));
        xmlHashAddEntry(table, BAD_CAST std::to_string(reinterpret_cast<uintptr_t>(e)).c_str(), e);
    }
    xmlFreeEntitiesTable(reinterpret_cast<xmlEntitiesTablePtr>(table));
}
void freeEntities(XmlState& b, Handle* table) {
    std::set<xmlEntityPtr> loose;
    xmlHashScan(tableOf(table), [](void* entity, void* to, const xmlChar*) {
        auto* e = static_cast<xmlEntityPtr>(entity);
        if (e && !e->parent) static_cast<std::set<xmlEntityPtr>*>(to)->insert(e);
    }, &loose);
    xmlHashFree(tableOf(table), nullptr);
    freeLoose(b, loose);
}

// ---- what a program escapes itself, as a document is saved
//
template <int (*set)(xmlSaveCtxtPtr, xmlCharEncodingOutputFunc), bool text>
void setEscape(Call& c) {
    Handle* h = c.handle(What::Save);
    const uint32_t fn = c.word();
    if (!h) return c.ret(-1);
    if (text) h->escape = fn;
    c.ret(set(static_cast<xmlSaveCtxtPtr>(h->host), fn ? escapeByGuest : nullptr));
}

// ---- where a parser's input is

void sayInput(Call& c, void (*say)(xmlParserInputPtr)) {
    const uint32_t at = c.word();
    if (InputView* v = inputAt(c.b, at)) say(v->host);
}

// The newest headers have no function for it.
xmlSAXHandler docbTable() {
    xmlSAXHandler t{};
    t.internalSubset = xmlSAX2InternalSubset;
    t.isStandalone = xmlSAX2IsStandalone;
    t.hasInternalSubset = xmlSAX2HasInternalSubset;
    t.hasExternalSubset = xmlSAX2HasExternalSubset;
    t.resolveEntity = xmlSAX2ResolveEntity;
    t.getEntity = xmlSAX2GetEntity;
    t.entityDecl = xmlSAX2EntityDecl;
    t.setDocumentLocator = xmlSAX2SetDocumentLocator;
    t.startDocument = xmlSAX2StartDocument;
    t.endDocument = xmlSAX2EndDocument;
    t.startElement = xmlSAX2StartElement;
    t.endElement = xmlSAX2EndElement;
    t.reference = xmlSAX2Reference;
    t.characters = xmlSAX2Characters;
    t.ignorableWhitespace = xmlSAX2IgnorableWhitespace;
    t.comment = xmlSAX2Comment;
    t.warning = xmlParserWarning;
    t.error = xmlParserError;
    t.fatalError = xmlParserError;
    t.initialized = 1;
    return t;
}

// The tables of the first version, by the names they were filled by before 2.6.
constexpr const char* kFirstHandlers[27] = {
    "_xmlSAX2InternalSubset", "_xmlSAX2IsStandalone", "_xmlSAX2HasInternalSubset", "_xmlSAX2HasExternalSubset",
    "_xmlSAX2ResolveEntity", "_xmlSAX2GetEntity", "_xmlSAX2EntityDecl", "_xmlSAX2NotationDecl", "_xmlSAX2AttributeDecl",
    "_xmlSAX2ElementDecl", "_xmlSAX2UnparsedEntityDecl", "_xmlSAX2SetDocumentLocator", "_xmlSAX2StartDocument",
    "_xmlSAX2EndDocument", "_xmlSAX2StartElement", "_xmlSAX2EndElement", "_xmlSAX2Reference", "_xmlSAX2Characters",
    "_xmlSAX2Characters", "_xmlSAX2ProcessingInstruction", "_xmlSAX2Comment", "_xmlParserWarning", "_xmlParserError",
    "_xmlParserError", "_xmlSAX2GetParameterEntity", "_xmlSAX2CDataBlock", "_xmlSAX2ExternalSubset"};
void firstTable(Call& c, uint32_t at, uint32_t without, bool html = false) {
    if (!c.holds(at, kSaxV1Size) || c.m().read<uint32_t>(at + 108) == 1) return;
    for (uint32_t i = 0; i < 27; ++i)
        if (html || i != 20)  // the one for comments is left as it is in XML's
            c.m().write<uint32_t>(at + 4 * i, without >> i & 1 ? 0 : c.b.trap(kFirstHandlers[i]));
    if (html) c.m().write<uint32_t>(at + 4 * 18, c.b.trap("_xmlSAX2IgnorableWhitespace"));
    c.m().write<uint32_t>(at + 108, 1);
}
constexpr uint32_t bits(std::initializer_list<int> which) {
    uint32_t all = 0;
    for (int i : which) all |= 1u << i;
    return all;
}

// A schema's validation of what a parser of its own reads from an input. The
// handlers behind it are the guest's, called as a parser's are: over a context
// that is there for its table alone.
void validateStream(Call& c) {
    auto* v = hostOf<xmlSchemaValidCtxtPtr>(c.handle(What::SchemaValid));
    const uint32_t input = c.word();
    const auto encoding = static_cast<xmlCharEncoding>(c.integer());
    const uint32_t sax = c.word(), user = c.word();
    if (!v || !bufferAt(c.b, input)) return c.ret(-1);
    Ctxt* x = c.b.newCtxt(xmlNewParserCtxt());
    if (!x) return c.ret(-1);
    Once once(c, x, sax);
    once.user(user);
    c.ret(with(c, *x, [&](xmlParserCtxtPtr p) {
        return xmlSchemaValidateStream(v, takeBuffer(c.b, input), encoding, sax ? p->sax : nullptr, p);
    }));
}

const Entry kDumpEntries[] = {
    {"_xmlSchemaValidateStream", validateStream},
    {"_xmlBoolToText", is<xmlBoolToText>},
    {"_xmlDebugDumpString", [](Call& c) {
         const uint32_t handle = c.word();
         const xmlChar* text = c.text();
         onStream(c, handle, [&](FILE* f) {
             xmlDebugDumpString(f, text);
             return 0;
         });
     }},
    {"_xmlDebugDumpAttr", dumpNode<xmlAttrPtr, xmlDebugDumpAttr, false>},
    {"_xmlDebugDumpAttrList", dumpNode<xmlAttrPtr, xmlDebugDumpAttrList, true>},
    {"_xmlDebugDumpOneNode", dumpNode<xmlNodePtr, xmlDebugDumpOneNode, false>},
    {"_xmlDebugDumpNode", dumpNode<xmlNodePtr, xmlDebugDumpNode, false>},
    {"_xmlDebugDumpNodeList", dumpNode<xmlNodePtr, xmlDebugDumpNodeList, true>},
    {"_xmlDebugDumpDocumentHead", dumpDoc<xmlDebugDumpDocumentHead>},
    {"_xmlDebugDumpDocument", dumpDoc<xmlDebugDumpDocument>},
    {"_xmlDebugDumpEntities", dumpDoc<xmlDebugDumpEntities>},
    {"_xmlDebugDumpDTD", [](Call& c) {
         const uint32_t handle = c.word();
         xmlDtdPtr dtd = c.dtd();
         c.b.pullTree(reinterpret_cast<xmlNodePtr>(dtd));
         onStream(c, handle, [&](FILE* f) {
             xmlDebugDumpDTD(f, dtd);
             return 0;
         });
     }},
    {"_xmlDebugCheckDocument", [](Call& c) {
         const uint32_t handle = c.word();
         xmlDocPtr doc = c.doc();
         c.b.pullDoc(doc);
         c.ret(onStream(c, handle, [&](FILE* f) { return xmlDebugCheckDocument(f, doc); }));
     }},
    {"_xmlLsOneNode", [](Call& c) {
         const uint32_t handle = c.word();
         xmlNodePtr n = c.node();
         c.b.pullTree(n);
         onStream(c, handle, [&](FILE* f) {
             xmlLsOneNode(f, n);
             return 0;
         });
     }},
    {"_xmlLsCountNode", [](Call& c) {
         xmlNodePtr n = c.node();
         c.b.pullTree(n);
         c.ret(xmlLsCountNode(n));
     }},
    {"_xmlShell", [](Call& c) {
         c.edit();
         xmlDocPtr doc = c.doc();
         const char* name = c.chars();
         std::string file = name ? name : "";
         const uint32_t input = c.word(), handle = c.word();
         if (!doc || !name || !input) return;
         c.b.pullDoc(doc);
         const uint32_t was = std::exchange(t_shell_input, input);
         onStream(c, handle, [&](FILE* f) {
             xmlShell(doc, file.data(), readShellLine, f);
             return 0;
         });
         t_shell_input = was;
     }},
    {"_xmlShellBase", shellCommand<xmlShellBase>},
    {"_xmlShellCat", shellCommand<xmlShellCat>},
    {"_xmlShellDir", shellCommand<xmlShellDir>},
    {"_xmlShellDu", shellCommand<xmlShellDu>},
    {"_xmlShellList", shellCommand<xmlShellList>},
    {"_xmlShellLoad", shellCommand<xmlShellLoad>},
    {"_xmlShellPwd", shellCommand<xmlShellPwd>},
    {"_xmlShellSave", shellCommand<xmlShellSave>},
    {"_xmlShellValidate", shellCommand<xmlShellValidate>},
    {"_xmlShellWrite", shellCommand<xmlShellWrite>},
    // The program's standard output is not the host's, so what this does there
    // is done here.
    {"_xmlShellPrintNode", [](Call& c) {
         xmlNodePtr n = c.node();
         if (!n) return;
         readWritten(c, n->doc, n);
         onStream(c, 0, [&](FILE* f) {
             if (n->type == XML_DOCUMENT_NODE) xmlDocDump(f, reinterpret_cast<xmlDocPtr>(n));
             else if (n->type == XML_ATTRIBUTE_NODE) xmlDebugDumpAttrList(f, reinterpret_cast<xmlAttrPtr>(n), 0);
             else xmlElemDump(f, n->doc, n);
             return fprintf(f, "\n");
         });
     }},
    {"_xmlShellPrintXPathError", is<xmlShellPrintXPathError>},
    // It prints on a shell's stream, and is given no shell.
    {"_xmlShellPrintXPathResult", nothing},

    // ---- canonical XML
    {"_xmlC14NDocDumpMemory", [](Call& c) {
         Canonical k(c);
         const uint32_t to = c.word();
         if (!c.holds(to, 4)) return c.ret(-1);
         xmlChar* text = nullptr;
         c.ret(xmlC14NDocDumpMemory(k.doc, k.nodes, k.mode, k.names(), k.comments, &text));
         if (!c.b.ended) c.give(text, to);
     }},
    {"_xmlC14NDocSave", [](Call& c) {
         Canonical k(c);
         const char* name = c.chars();
         const std::string path = hostPath(name);
         c.ret(xmlC14NDocSave(k.doc, k.nodes, k.mode, k.names(), k.comments, name ? path.c_str() : nullptr, c.integer()));
     }},
    {"_xmlC14NDocSaveTo", [](Call& c) {
         Canonical k(c);
         Handle* out = output(c);
         if (!out) return c.ret(-1);
         const bool collects = out->io && out->io->collects;
         onOutput(c, out, [&](xmlOutputBufferPtr to) {
             c.ret(flushed(collects, xmlC14NDocSaveTo(k.doc, k.nodes, k.mode, k.names(), k.comments, to)));
         });
     }},
    {"_xmlC14NExecute", [](Call& c) {
         xmlDocPtr doc = c.doc();
         c.b.pullDoc(doc);
         GuestIo io;
         io.bridge = &c.b;
         io.move = c.word();
         io.context = c.word();
         const int mode = c.integer();
         std::vector<xmlChar*> names = prefixesAt(c, c.word());
         const int comments = c.integer();
         Handle* out = output(c);
         if (!out) return c.ret(-1);
         const uint32_t at = out->guest;
         const bool collects = out->io && out->io->collects;
         const int rc = xmlC14NExecute(doc, io.move ? isVisible : nullptr, &io, mode, names.empty() ? nullptr : names.data(),
                                       comments, static_cast<xmlOutputBufferPtr>(out->host));
         c.ret(flushed(collects, rc));
         if (Handle* h = c.b.ended ? nullptr : c.b.handleOf(at, What::Output)) showOutput(c, h);
     }},

    // ---- between documents
    {"_xmlDOMWrapNewCtxt", [](Call& c) {
         xmlDOMWrapCtxtPtr wrap = xmlDOMWrapNewCtxt();
         Handle* h = c.b.keep(What::DomWrap, wrap, kWrapSize);
         c.ret(h ? h->guest : 0);
         if (h) wrap->_private = payload(h->guest);
     }},
    {"_xmlDOMWrapFreeCtxt", letGo<What::DomWrap, xmlDOMWrapFreeCtxt, xmlDOMWrapCtxtPtr>},
    {"_xmlDOMWrapReconcileNamespaces", [](Call& c) {
         c.edit();
         xmlDOMWrapCtxtPtr wrap = wrapper(c);
         xmlNodePtr n = c.node();
         c.b.pullTree(n);
         c.b.pullUp(n);
         c.ret(xmlDOMWrapReconcileNamespaces(wrap, n, c.integer()));
     }},
    {"_xmlDOMWrapRemoveNode", [](Call& c) {
         c.edit();
         xmlDOMWrapCtxtPtr wrap = wrapper(c);
         xmlDocPtr doc = c.doc();
         xmlNodePtr n = c.node();
         c.b.pullTree(n);
         c.b.pullAround(n);
         c.b.pullUp(n);
         c.ret(xmlDOMWrapRemoveNode(wrap, doc, n, c.integer()));
     }},
    {"_xmlDOMWrapAdoptNode", [](Call& c) {
         c.edit();
         xmlDOMWrapCtxtPtr wrap = wrapper(c);
         xmlDocPtr from = c.doc();
         xmlNodePtr n = c.node();
         c.b.pullTree(n);
         c.b.pullAround(n);
         c.b.pullUp(n);
         xmlDocPtr to = c.doc();
         xmlNodePtr under = c.node();
         c.b.pullUp(under);
         c.ret(xmlDOMWrapAdoptNode(wrap, from, n, to, under, c.integer()));
     }},
    {"_xmlDOMWrapCloneNode", [](Call& c) {
         c.edit();
         xmlDOMWrapCtxtPtr wrap = wrapper(c);
         xmlDocPtr from = c.doc();
         xmlNodePtr n = c.node();
         c.b.pullTree(n);
         c.b.pullUp(n);
         const uint32_t answer = c.word();
         xmlDocPtr to = c.doc();
         xmlNodePtr under = c.node();
         c.b.pullUp(under);
         const int deep = c.integer();
         xmlNodePtr clone = nullptr;
         c.ret(xmlDOMWrapCloneNode(wrap, from, n, c.holds(answer, 4) ? &clone : nullptr, to, under, deep, c.integer()));
         if (!c.b.ended && c.holds(answer, 4)) c.m().write<uint32_t>(answer, c.b.guestOf(clone));
     }},

    // ---- inclusion, by a context
    {"_xmlXIncludeNewContext", [](Call& c) {
         xmlDocPtr doc = c.doc();
         c.b.pullDoc(doc);
         c.hold(What::XInclude, xmlXIncludeNewContext(doc));
     }},
    {"_xmlXIncludeFreeContext", letGo<What::XInclude, xmlXIncludeFreeContext, xmlXIncludeCtxtPtr>},
    {"_xmlXIncludeSetFlags", [](Call& c) {
         auto* x = hostOf<xmlXIncludeCtxtPtr>(c.handle(What::XInclude));
         c.ret(xmlXIncludeSetFlags(x, c.integer()));
     }},
    {"_xmlXIncludeProcessNode", [](Call& c) {
         c.edit();
         auto* x = hostOf<xmlXIncludeCtxtPtr>(c.handle(What::XInclude));
         xmlNodePtr n = c.node();
         if (n) c.b.pullDoc(n->doc);
         c.ret(xmlXIncludeProcessNode(x, n));
     }},
    // What the program would find as the parser's own word is the bridge's.
    {"_xmlXIncludeProcessFlagsData", [](Call& c) {
         c.edit();
         xmlDocPtr doc = c.doc();
         c.b.pullDoc(doc);
         c.ret(xmlXIncludeProcessFlags(doc, c.integer()));
     }},
    {"_xmlXIncludeProcessTree", [](Call& c) {
         c.edit();
         xmlNodePtr n = c.node();
         if (n) c.b.pullDoc(n->doc);
         c.ret(xmlXIncludeProcessTree(n));
     }},
    {"_xmlXIncludeProcessTreeFlags", [](Call& c) {
         c.edit();
         xmlNodePtr n = c.node();
         if (n) c.b.pullDoc(n->doc);
         c.ret(xmlXIncludeProcessTreeFlags(n, c.integer()));
     }},
    {"_xmlXIncludeProcessTreeFlagsData", [](Call& c) {
         c.edit();
         xmlNodePtr n = c.node();
         if (n) c.b.pullDoc(n->doc);
         c.ret(xmlXIncludeProcessTreeFlags(n, c.integer()));
     }},

    // ---- entities
    {"_xmlNewEntity", [](Call& c) {
         c.edit();
         xmlDocPtr doc = c.doc();
         if (doc)
             if (xmlDtdPtr d = doc->intSubset) readEnds(c, reinterpret_cast<xmlNodePtr>(d));
         const xmlChar* name = c.text();
         const int type = c.integer();
         const xmlChar* external = c.text();
         const xmlChar* system = c.text();
         c.show(xmlNewEntity(doc, name, type, external, system, c.text()));
     }},
    {"_xmlCreateEntitiesTable", [](Call& c) {
         if (Handle* h = c.hold(What::Table, xmlCreateEntitiesTable())) h->holds = Holds::Entities;
     }},
    {"_xmlCopyEntitiesTable", [](Call& c) {
         auto* from = hostOf<xmlEntitiesTablePtr>(tableIn(c));
         if (Handle* h = c.hold(What::Table, from ? xmlCopyEntitiesTable(from) : nullptr)) h->holds = Holds::Entities;
     }},
    {"_xmlFreeEntitiesTable", [](Call& c) {
         Handle* h = tableIn(c);
         if (!h || h->borrowed) return;
         freeEntities(c.b, h);
         dropNames(c.b, h);
         c.b.drop(h);
     }},
    {"_xmlDumpEntitiesTable", [](Call& c) {
         const uint32_t buffer = c.word();
         auto* table = hostOf<xmlEntitiesTablePtr>(tableIn(c));
         if (table && c.holds(buffer, kBufferSize))
             intoBuffer(c, buffer, [&](xmlBufferPtr to) { xmlDumpEntitiesTable(to, table); });
     }},
    {"_xmlEncodeEntities", [](Call& c) {
         sayOld(c, c.symbol, "%s\n",
                "Deprecated API xmlEncodeEntities() used\n   change code to use xmlEncodeEntitiesReentrant()");
         c.ret(0);
     }},
    {"_xmlInitializePredefinedEntities", nothing, true},
    {"_xmlCleanupPredefinedEntities", nothing, true},

    // ---- the rest of trees
    {"_xmlGetCompressMode", [](Call& c) { c.ret(c.b.compress_mode); }, true},
    {"_xmlSetCompressMode", [](Call& c) { c.b.compress_mode = std::clamp(c.integer(), 0, 9); }, true},
    {"_xmlNewNsPropEatName", [](Call& c) {
         c.edit();
         xmlNodePtr n = c.node();
         c.b.pullProps(n);
         xmlNsPtr ns = c.ns();
         const uint32_t name = c.word();
         c.show(xmlNewNsProp(n, ns, c.b.textAt(name), c.text()));
         if (name) c.b.heap.free(name);
     }},
    {"_xmlBufShrink", [](Call& c) {
         const uint32_t at = c.word(), n = c.word();
         if (!c.holds(at, kBufSize) || !n || n > c.m().read<uint32_t>(at + kUse)) return c.ret(0);
         bufferShrink(c, at, n);
         c.m().write<uint32_t>(at + kUseAgain, c.m().read<uint32_t>(at + kUse));
         c.m().write<uint32_t>(at + kSizeAgain, c.m().read<uint32_t>(at + kSize));
         c.ret(n);
     }},
    {"_xmlBufGetNodeContent", [](Call& c) {
         const uint32_t at = c.word();
         xmlNodePtr n = c.nodeOrNs();
         if (!c.holds(at, kBufSize) || !n) return c.ret(-1);
         if (n->type != XML_NAMESPACE_DECL) c.b.pullTree(n);
         int rc = -1;
         intoBuf(c, at, [&](xmlBufferPtr to) { rc = xmlNodeBufGetContent(to, n); });
         c.ret(rc);
     }},
    {"_xmlBufNodeDump", [](Call& c) {
         const uint32_t at = c.word();
         xmlDocPtr doc = c.doc();
         xmlNodePtr n = c.nodeOrNs();
         const int level = c.integer(), format = c.integer();
         if (!c.holds(at, kBufSize) || !n) return c.ret(-1);
         readWritten(c, doc, n);
         c.ret(intoBuf(c, at, [&](xmlBufferPtr to) { xmlNodeDump(to, doc, n, level, format); }));
     }},

    {"_xmlSaveSetEscape", setEscape<xmlSaveSetEscape, true>},
    // Kept, and asked of nothing.
    {"_xmlSaveSetAttrEscape", setEscape<xmlSaveSetAttrEscape, false>},

    // ---- where an input is
    {"_xmlParserPrintFileInfo", [](Call& c) { sayInput(c, xmlParserPrintFileInfo); }},
    {"_xmlParserPrintFileContext", [](Call& c) { sayInput(c, xmlParserPrintFileContext); }},

    // ---- DocBook's handlers
    {"_xmlSAX2InitDocbDefaultSAXHandler", [](Call& c) {
         const uint32_t at = c.word();
         if (!c.holds(at, kSaxV1Size) || c.m().read<uint32_t>(at + 108)) return;
         writeTable(c, at, docbTable());
     }},
    {"_initxmlDefaultSAXHandler", [](Call& c) {
         const uint32_t at = c.word();
         firstTable(c, at, c.integer() ? 0 : bits({21}));
     }},
    {"_inithtmlDefaultSAXHandler", [](Call& c) {
         firstTable(c, c.word(), bits({1, 2, 3, 4, 6, 7, 8, 9, 10, 16, 24, 26}), true);
     }},
    {"_initdocbDefaultSAXHandler", [](Call& c) {
         firstTable(c, c.word(), bits({7, 8, 9, 10, 19, 24, 25, 26}), true);
     }},
    {"_docbDefaultSAXHandlerInit", [](Call& c) {
         c.b.needSax(c.op->t);
         writeTable(c, c.op->t.cells + kDocbSax, docbTable());
     }},
};

}  // namespace

}  // namespace ios32
