// Part of core/src/bridge/xml_bridge.mm: what is left of a session when it is over.

namespace ios32 {

namespace {

// The launcher runs one guest after another in the same process, and a guest
// that is closed frees nothing: every tree, parser and reader it had is still
// there. The guest's memory is not touched for any of it -- it is going, or
// has gone -- and none of its callbacks is entered.
void XmlState::end() {
    if (ended) return;
    ended = true;
    // A call can be under way: a callback in it is what ended the session, or
    // another thread's reads from a server. What it is using is freed when it
    // is over; see ~Op.
    if (!in_flight) finish();
}

// A mirrored struct of the host's, by itself. Not by libxml2's functions,
// which follow the links from one struct to the next: these are links the
// guest could write, one that hung a list of children under two parents never
// freed either, and the device that ran it only had to exit. Every struct of a
// tree has a mirror, so each one freed by itself is all of them.
void XmlState::freeSlot(Slot& s) {
    void* host = s.host;
    const Layout& l = layoutOf(s.kind);
    const Image im = imageOf(s);
    for (uint32_t i = 0; i < l.count; ++i) {
        const Field& f = l.fields[i];
        if (f.as != As::Text || !applies(l, host, f)) continue;
        const xmlChar* text;
        memcpy(&text, static_cast<uint8_t*>(host) + f.host, sizeof text);
        if (text && ownsText(im, f, text)) xmlFree(const_cast<xmlChar*>(text));
    }
    s.host = nullptr;
    xmlFree(host);
}

void XmlState::finish() {
    // What is freed with a reader or a parser is said by the same callback as
    // in a call, and has no mirror after it.
    HostVars& h = hostVars();
    const xmlDeregisterNodeFunc was = *h.deregistered;
    *h.deregistered = hookFrees;
    t_ending = this;

    auto each = [&](What what, auto&& f) {
        for (auto& [at, handle] : handles)
            if (handle->what == what) f(*handle);
    };
    std::set<uint32_t> written;  // the outputs that go with their writers
    each(What::Writer, [&](Handle& w) {
        written.insert(w.inner);
        xmlFreeTextWriter(static_cast<xmlTextWriterPtr>(w.host));
    });
    each(What::Output, [&](Handle& o) {
        if (!written.count(o.guest) && !o.borrowed) xmlOutputBufferClose(static_cast<xmlOutputBufferPtr>(o.host));
    });
    each(What::Save, [](Handle& s) { xmlSaveClose(static_cast<xmlSaveCtxtPtr>(s.host)); });
    each(What::Reader, [](Handle& r) { xmlFreeTextReader(static_cast<xmlTextReaderPtr>(r.host)); });
    for (auto& [at, p] : plugs) {
        xmlSchemaSAXUnplug(p->host);
        xmlDictFree(p->names);
    }
    plugs.clear();
    each(What::RelaxValid, [](Handle& v) { xmlRelaxNGFreeValidCtxt(static_cast<xmlRelaxNGValidCtxtPtr>(v.host)); });
    each(What::Relax, [](Handle& s) { xmlRelaxNGFree(static_cast<xmlRelaxNGPtr>(s.host)); });
    each(What::RelaxParser, [](Handle& p) { xmlRelaxNGFreeParserCtxt(static_cast<xmlRelaxNGParserCtxtPtr>(p.host)); });
    each(What::RulesValid, [](Handle& v) { xmlSchematronFreeValidCtxt(static_cast<xmlSchematronValidCtxtPtr>(v.host)); });
    each(What::Rules, [](Handle& s) { xmlSchematronFree(static_cast<xmlSchematronPtr>(s.host)); });
    each(What::RuleParser, [](Handle& p) { xmlSchematronFreeParserCtxt(static_cast<xmlSchematronParserCtxtPtr>(p.host)); });
    // A facet's value is freed with it, and one after another with the first.
    std::set<const void*> others;
    each(What::SchemaValue, [&](Handle& v) { others.insert(xmlSchemaValueGetNext(static_cast<xmlSchemaValPtr>(v.host))); });
    each(What::Facet, [&](Handle& f) {
        auto* facet = static_cast<xmlSchemaFacetPtr>(f.host);
        others.insert(facet->val);
        facet->value = nullptr;
        xmlSchemaFreeFacet(facet);
    });
    each(What::SchemaValue, [&](Handle& v) {
        if (!others.count(v.host)) xmlSchemaFreeValue(static_cast<xmlSchemaValPtr>(v.host));
    });
    each(What::SchemaValid, [](Handle& v) { xmlSchemaFreeValidCtxt(static_cast<xmlSchemaValidCtxtPtr>(v.host)); });
    each(What::Schema, [](Handle& s) { xmlSchemaFree(static_cast<xmlSchemaPtr>(s.host)); });
    each(What::SchemaParser, [](Handle& p) { xmlSchemaFreeParserCtxt(static_cast<xmlSchemaParserCtxtPtr>(p.host)); });
    for (auto& [at, p] : paths)
        if (p->own) xmlXPathFreeParserContext(p->host);
    paths.clear();
    paths_by_host.clear();
    cached_functions.clear();
    each(What::XPathComp, [](Handle& e) {
        if (!e.borrowed) xmlXPathFreeCompExpr(static_cast<xmlXPathCompExprPtr>(e.host));
    });
    each(What::List, [](Handle& l) {
        if (!l.borrowed) xmlListDelete(static_cast<xmlListPtr>(l.host));
    });
    each(What::Table, [&](Handle& t) {
        const auto table = static_cast<xmlHashTablePtr>(t.host);
        switch (t.holds) {
            case Holds::Entities: return freeEntities(*this, &t);
            case Holds::Elements: return xmlFreeElementTable(reinterpret_cast<xmlElementTablePtr>(table));
            case Holds::Attributes: return xmlFreeAttributeTable(reinterpret_cast<xmlAttributeTablePtr>(table));
            case Holds::Notations: return xmlFreeNotationTable(reinterpret_cast<xmlNotationTablePtr>(table));
            default: xmlHashFree(table, nullptr);
        }
    });
    each(What::DomWrap, [](Handle& w) { xmlDOMWrapFreeCtxt(static_cast<xmlDOMWrapCtxtPtr>(w.host)); });
    each(What::XInclude, [](Handle& x) { xmlXIncludeFreeContext(static_cast<xmlXIncludeCtxtPtr>(x.host)); });
    each(What::PatternStream, [](Handle& s) { xmlFreeStreamCtxt(static_cast<xmlStreamCtxtPtr>(s.host)); });
    each(What::Pattern, [](Handle& p) { xmlFreePatternList(static_cast<xmlPatternPtr>(p.host)); });
    each(What::RegExec, [](Handle& e) { xmlRegFreeExecCtxt(static_cast<xmlRegExecCtxtPtr>(e.host)); });
    each(What::Regexp, [](Handle& r) { xmlRegFreeRegexp(static_cast<xmlRegexpPtr>(r.host)); });
    each(What::Automata, [](Handle& a) { xmlFreeAutomata(static_cast<xmlAutomataPtr>(a.host)); });
    for (auto& [at, x] : xpaths) xmlXPathFreeContext(x->host);
    xpaths.clear();
    for (auto& [at, c] : ctxts) {
        xmlFreeParserCtxt(c->host);
        dropDict(c->dict);
    }
    ctxts.clear();
    // What no parser took: an input frees its buffer.
    each(What::Input, [](Handle& i) {
        if (i.host && !i.borrowed) xmlFreeInputStream(static_cast<xmlParserInputPtr>(i.host));
    });
    each(What::InputBuffer, [](Handle& b) {
        if (b.host && !b.borrowed) xmlFreeParserInputBuffer(static_cast<xmlParserInputBufferPtr>(b.host));
    });
    each(What::Catalog, [](Handle& c) { xmlFreeCatalog(static_cast<xmlCatalogPtr>(c.host)); });
    each(What::LocalCatalogs, [](Handle& c) { xmlCatalogFreeLocal(c.host); });
    each(What::Http, [](Handle& c) { xmlNanoHTTPClose(c.host); });
    // Not xmlNanoFTPClose, which says goodbye to the server and waits.
    each(What::Ftp, [](Handle& c) { xmlNanoFTPFreeCtxt(c.host); });
    if (proxies_set) {
        xmlNanoHTTPScanProxy(nullptr);
        xmlNanoFTPScanProxy(nullptr);
    }
    by_host.clear();
    handles.clear();
    for (auto& [at, v] : valids) freeValid(*v);
    valids.clear();
    for (ValidRec& v : left_valids) freeValid(v);
    left_valids.clear();
    if (omitted_changed) htmlHandleOmittedElem(1);
    t_ending = nullptr;
    *h.deregistered = was;

    // The trees. A declaration is its DTD's, in a table that frees it, and the
    // content parsed for an entity is not then hung from it any more.
    auto every = [&](auto&& f) {
        for (auto& slab : slabs)
            for (uint32_t i = 0; i < slab->used; ++i)
                if (slab->slots[i].host) f(slab->slots[i]);
    };
    every([&](Slot& s) {
        if (s.kind == Kind::Entity && !isPredefined(s.host)) {
            auto* e = static_cast<xmlEntityPtr>(s.host);
            e->children = e->last = nullptr;
        }
    });
    std::set<xmlEntityPtr> loose;
    every([&](Slot& s) {
        auto* e = static_cast<xmlEntityPtr>(s.host);
        if (s.kind == Kind::Entity && !isPredefined(e) && !e->parent) loose.insert(e);
    });
    freeLoose(*this, loose);
    every([&](Slot& s) {
        if (s.kind == Kind::Node || s.kind == Kind::Attr || s.kind == Kind::Ns) freeSlot(s);
    });
    every([&](Slot& s) {
        if (s.kind != Kind::Dtd) return;
        auto* dtd = static_cast<xmlDtdPtr>(s.host);
        dtd->children = dtd->last = nullptr;
        xmlFreeDtd(dtd);
    });
    every([&](Slot& s) {
        if (s.kind != Kind::Doc) return;
        auto* doc = static_cast<xmlDocPtr>(s.host);
        doc->children = doc->last = nullptr;
        doc->intSubset = doc->extSubset = nullptr;
        doc->oldNs = nullptr;
        xmlFreeDoc(doc);
    });
    slabs.clear();
    freed_at.clear();
    released.clear();
    docs.clear();
    gone_docs.clear();
    statics.clear();
    for (auto& [host, rec] : dicts) xmlDictFree(host);
    dicts.clear();
    // And the accounts of where everything was in the guest's memory.
    spare_small = {};
    spare_large = {};
    open_small = open_large = nullptr;
    pages = {};
    adopted.clear();
    extras.clear();
    tokens.clear();
    static_texts.clear();
    character_tables.clear();
    encoder_names.clear();
    doc_tables.clear();
    said_old.clear();
    counted_blocks.clear();
    endEncodings();
    if (used_catalogs) xmlCatalogCleanup();
    if (catalog_settings.allow) xmlCatalogSetDefaults(*catalog_settings.allow);
    if (catalog_settings.prefer) xmlCatalogSetDefaultPrefer(*catalog_settings.prefer);
    if (catalog_settings.debug) xmlCatalogSetDebug(*catalog_settings.debug);
}

}  // namespace

}  // namespace ios32
