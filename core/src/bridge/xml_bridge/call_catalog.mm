// Part of core/src/bridge/xml_bridge.mm: catalogs, and the readers and writers that work on a document that is there.

namespace ios32 {

namespace {

// ---- catalogs

xmlCatalogPtr catalog(Call& c) { return hostOf<xmlCatalogPtr>(c.handle(What::Catalog)); }

template <xmlCatalogPtr (*load)(const char*)>
void loadCatalog(Call& c) {
    const char* name = c.chars();
    c.b.used_catalogs = true;
    c.hold(What::Catalog, load(name ? hostPath(name).c_str() : nullptr));
}
template <>
struct Take<xmlCatalogPtr> : TakeHandle<What::Catalog, xmlCatalogPtr> {};

// What is the process's, and is put back when the session is over.
template <auto CatalogSettings::*field, class V>
void remember(Call& c, V was) {
    if (!(c.b.catalog_settings.*field)) c.b.catalog_settings.*field = was;
}
// Answered with a string that is libxml2's, and said once to be old.
template <xmlChar* (*resolve)(const xmlChar*)>
void oldCatalog(Call& c) {
    const xmlChar* id = c.text();
    c.b.used_catalogs = true;
    sayOld(c, c.symbol, "Use of deprecated %s() call\n", c.symbol + 1);
    xmlChar* got = id ? resolve(id) : nullptr;
    c.ret(c.b.lend(nullptr, c.op->entry, got));
    if (got) xmlFree(got);
}

// ---- a writer into a document
//
// What it writes is parsed as it comes, into the document or a parser of the
// program's. libxml2's own is not used for it: nothing says when it adds a
// node, and the program has the document in its hands.

struct Sink {
    XmlState* b;
    uint32_t ctxt;
    bool takes;  // whether the document goes with the writer, as the parser does
};
int writeToParser(void* p, const char* bytes, int n) {
    Home home;
    auto* sink = static_cast<Sink*>(p);
    Ctxt* x = sink->b->ended ? nullptr : sink->b->ctxtAt(sink->ctxt);
    if (!x) return n;
    xmlNodePtr const into = x->host->node;
    const int rc = with(*sink->b, *x, [&](xmlParserCtxtPtr ctxt) { return xmlParseChunk(ctxt, bytes, n, 0); });
    if (sink->b->ended) return n;
    if (into)
        for (xmlNodePtr at : {into, into->last}) sink->b->touch(sink->b->slotOf(at));
    if (!rc) return n;
    xmlGenericError(xmlGenericErrorContext, "xmlTextWriterWriteDocCallback : XML error %d !\n", rc);
    return -1;
}
int closeParser(void* p) {
    Home home;
    std::unique_ptr<Sink> sink(static_cast<Sink*>(p));
    XmlState& b = *sink->b;
    Ctxt* x = b.ended ? nullptr : b.ctxtAt(sink->ctxt);
    if (!x) return 0;
    const int rc = with(b, *x, [](xmlParserCtxtPtr ctxt) { return xmlParseChunk(ctxt, "", 0, 1); });
    if (b.ended) return 0;
    xmlDocPtr doc = std::exchange(x->host->myDoc, nullptr);
    x->host->node = nullptr;
    b.showCtxt(*x);
    b.freeCtxt(*x);
    if (sink->takes && doc) xmlFreeDoc(doc);
    return rc ? -1 : 0;
}
Handle* writeInto(Call& c, Ctxt* x, bool takes = false) {
    if (!x) {
        c.ret(0);
        return nullptr;
    }
    auto* sink = new Sink{&c.b, x->guest, takes};
    xmlOutputBufferPtr out = xmlOutputBufferCreateIO(writeToParser, closeParser, sink, nullptr);
    return c.hold(What::Writer, out ? xmlNewTextWriter(out) : nullptr);
}
// The document is there before the parser says that one begins.
void beginInto(void* p) {
    auto* ctxt = static_cast<xmlParserCtxtPtr>(p);
    xmlDocPtr doc = ctxt->myDoc;
    if (!doc || doc->children) return;
    if (doc->encoding) xmlFree(const_cast<xmlChar*>(doc->encoding));
    doc->encoding = ctxt->encoding ? xmlStrdup(ctxt->encoding) : nullptr;
    doc->standalone = ctxt->standalone;
}
Ctxt* parserInto(Call& c, xmlDocPtr doc, xmlNodePtr node, int compression) {
    xmlSAXHandler table = {};
    xmlSAX2InitDefaultSAXHandler(&table, 1);
    table.startDocument = beginInto;
    table.startElement = xmlSAX2StartElement;
    table.endElement = xmlSAX2EndElement;
    xmlParserCtxtPtr ctxt = doc ? xmlCreatePushParserCtxt(&table, nullptr, nullptr, 0, nullptr) : nullptr;
    if (!ctxt) return nullptr;
    ctxt->dictNames = 0;
    ctxt->myDoc = doc;
    ctxt->node = node;
    xmlSetDocCompressMode(doc, compression);
    return c.b.newCtxt(ctxt);
}

const Entry kCatalogEntries[] = {
    // ---- the catalogs of the process
    {"_xmlLoadCatalogs", [](Call& c) {
         const char* paths = c.chars();
         c.b.used_catalogs = true;
         // Each by its own name: they stand one after another, a colon or a
         // blank between.
         for (std::string_view left = paths ? paths : ""; !left.empty();) {
             const size_t n = std::min(left.find_first_of(": \t\r\n"), left.size());
             if (n) xmlLoadCatalog(hostPath(std::string(left.substr(0, n)).c_str()).c_str());
             left.remove_prefix(std::min(n + 1, left.size()));
         }
     }},
    {"_xmlCatalogDump", [](Call& c) {
         c.b.used_catalogs = true;
         onStream(c, c.word(), [](FILE* f) {
             xmlCatalogDump(f);
             return 0;
         });
     }},
    {"_xmlCatalogConvert", [](Call& c) {
         c.b.used_catalogs = true;
         c.ret(xmlCatalogConvert());
     }},
    {"_xmlCatalogGetSystem", oldCatalog<xmlCatalogResolveSystem>},
    {"_xmlCatalogGetPublic", oldCatalog<xmlCatalogResolvePublic>},
    {"_xmlCatalogGetDefaults", is<xmlCatalogGetDefaults>},
    {"_xmlCatalogSetDefaults", [](Call& c) {
         remember<&CatalogSettings::allow>(c, xmlCatalogGetDefaults());
         xmlCatalogSetDefaults(static_cast<xmlCatalogAllow>(c.integer()));
     }},
    {"_xmlCatalogSetDefaultPrefer", [](Call& c) {
         const auto was = xmlCatalogSetDefaultPrefer(static_cast<xmlCatalogPrefer>(c.integer()));
         remember<&CatalogSettings::prefer>(c, was);
         c.ret(static_cast<uint32_t>(was));
     }},
    {"_xmlCatalogSetDebug", [](Call& c) {
         const int was = xmlCatalogSetDebug(c.integer());
         remember<&CatalogSettings::debug>(c, was);
         c.ret(was);
     }},

    // ---- one by itself
    {"_xmlNewCatalog", [](Call& c) { c.hold(What::Catalog, xmlNewCatalog(c.integer())); }},
    {"_xmlLoadACatalog", loadCatalog<xmlLoadACatalog>},
    {"_xmlLoadSGMLSuperCatalog", loadCatalog<xmlLoadSGMLSuperCatalog>},
    {"_xmlFreeCatalog", letGo<What::Catalog, xmlFreeCatalog, xmlCatalogPtr>},
    {"_xmlConvertSGMLCatalog", [](Call& c) {
         // libxml2 looks for what to convert in an entry's place, not in the
         // catalogue: it finds nothing, or what is not its to read. So one
         // that has entries is answered for, and left as it is.
         xmlCatalogPtr of = catalog(c);
         if (!of) return c.ret(-1);
         char* text = nullptr;
         size_t size = 0;
         if (FILE* f = open_memstream(&text, &size)) {
             xmlACatalogDump(of, f);
             fclose(f);
         }
         const bool entries = size && text[0] != '<';
         free(text);
         if (!entries) return c.ret(xmlConvertSGMLCatalog(of));
         const int debugs = xmlCatalogSetDebug(0);
         xmlCatalogSetDebug(debugs);
         if (debugs) (*__xmlGenericError())(*__xmlGenericErrorContext(), "Converting SGML catalog to XML\n");
         c.ret(0);
     }},
    {"_xmlCatalogIsEmpty", is<xmlCatalogIsEmpty>},
    {"_xmlACatalogAdd", is<xmlACatalogAdd>},
    {"_xmlACatalogRemove", is<xmlACatalogRemove>},
    {"_xmlACatalogResolve", is<xmlACatalogResolve>},
    {"_xmlACatalogResolveSystem", is<xmlACatalogResolveSystem>},
    {"_xmlACatalogResolvePublic", is<xmlACatalogResolvePublic>},
    {"_xmlACatalogResolveURI", is<xmlACatalogResolveURI>},
    {"_xmlACatalogDump", [](Call& c) {
         xmlCatalogPtr of = catalog(c);
         if (!of) return;
         onStream(c, c.word(), [&](FILE* f) {
             xmlACatalogDump(of, f);
             return 0;
         });
     }},
    {"_xmlParseCatalogFile", [](Call& c) {
         const char* name = c.chars();
         const std::string path = hostPath(name);
         c.show(named(name ? xmlParseCatalogFile(path.c_str()) : nullptr, name, path));
     }},

    // ---- a document's own, which it names in a processing instruction
    {"_xmlCatalogAddLocal", [](Call& c) {
         Handle* h = c.handle(What::LocalCatalogs);
         const char* url = c.chars();
         c.b.used_catalogs = true;
         void* got = xmlCatalogAddLocal(h ? h->host : nullptr, url ? BAD_CAST hostPath(url).c_str() : nullptr);
         if (h) c.ret(h->guest);
         else c.hold(What::LocalCatalogs, got);
     }},
    {"_xmlCatalogFreeLocal", letGo<What::LocalCatalogs, xmlCatalogFreeLocal, void*>},
    {"_xmlCatalogLocalResolve", [](Call& c) {
         Handle* h = c.handle(What::LocalCatalogs);
         const xmlChar* external = c.text();
         c.give(xmlCatalogLocalResolve(h ? h->host : nullptr, external, c.text()));
     }},
    {"_xmlCatalogLocalResolveURI", [](Call& c) {
         Handle* h = c.handle(What::LocalCatalogs);
         c.give(xmlCatalogLocalResolveURI(h ? h->host : nullptr, c.text()));
     }},

    // ---- readers
    {"_xmlReaderWalker", [](Call& c) {
         xmlDocPtr doc = c.doc();
         c.b.pullDoc(doc);
         newReader(c, xmlReaderWalker(doc));
     }},
    {"_xmlReaderNewWalker", [](Call& c) {
         c.word();
         xmlDocPtr doc = c.doc();
         c.b.pullDoc(doc);
         if (!doc) return c.ret(-1);
         again(c, nullptr, nullptr, [&](xmlTextReaderPtr r, Handle*) { return xmlReaderNewWalker(r, doc); });
     }},
    {"_xmlTextReaderPreservePattern", [](Call& c) {
         Handle* h = c.handle(What::Reader);
         const xmlChar* pattern = c.text();
         const uint32_t at = c.word();
         std::vector<const xmlChar*> names = namesOf(c, at);
         c.ret(h ? xmlTextReaderPreservePattern(static_cast<xmlTextReaderPtr>(h->host), pattern, at ? names.data() : nullptr)
                 : -1);
     }},
    {"_xmlTextReaderRelaxNGSetSchema", [](Call& c) {
         Handle* h = c.handle(What::Reader);
         c.ret(xmlTextReaderRelaxNGSetSchema(hostOf<xmlTextReaderPtr>(h), hostOf<xmlRelaxNGPtr>(c.handle(What::Relax))));
     }},
    {"_xmlTextReaderRelaxNGValidate", [](Call& c) {
         Handle* h = c.handle(What::Reader);
         const char* name = c.chars();
         c.ret(xmlTextReaderRelaxNGValidate(hostOf<xmlTextReaderPtr>(h), name ? hostPath(name).c_str() : nullptr));
     }},
    {"_xmlTextReaderRelaxNGValidateCtxt", [](Call& c) {
         Handle* h = c.handle(What::Reader);
         auto* valid = hostOf<xmlRelaxNGValidCtxtPtr>(c.handle(What::RelaxValid));
         c.ret(xmlTextReaderRelaxNGValidateCtxt(hostOf<xmlTextReaderPtr>(h), valid, c.integer()));
     }},
    {"_xmlTextReaderSchemaValidateCtxt", [](Call& c) {
         Handle* h = c.handle(What::Reader);
         auto* valid = hostOf<xmlSchemaValidCtxtPtr>(c.handle(What::SchemaValid));
         c.ret(xmlTextReaderSchemaValidateCtxt(hostOf<xmlTextReaderPtr>(h), valid, c.integer()));
     }},

    // ---- writers
    {"_xmlNewTextWriterDoc", [](Call& c) {
         const uint32_t to = c.word();
         xmlDocPtr doc = xmlNewDoc(BAD_CAST XML_DEFAULT_VERSION);
         const uint32_t shown = c.b.guestOf(doc);
         Handle* h = writeInto(c, parserInto(c, doc, nullptr, c.integer()));
         if (h && c.holds(to, 4)) c.m().write<uint32_t>(to, shown);
         else if (!h || !to) xmlFreeDoc(doc);
     }},
    {"_xmlNewTextWriterTree", [](Call& c) {
         xmlDocPtr doc = c.doc();
         xmlNodePtr node = c.node();
         if (node) readEnds(c, node);
         writeInto(c, parserInto(c, doc, node, c.integer()));
     }},
    {"_xmlNewTextWriterPushParser", [](Call& c) { writeInto(c, ctxt(c), true); }},
};

}  // namespace

}  // namespace ios32
