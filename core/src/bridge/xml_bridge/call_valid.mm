// Part of core/src/bridge/xml_bridge.mm: validation against a DTD one step at a time, and what a DTD is made of: content models, attributes, notations, identifiers and references.

namespace ios32 {

namespace {

// ---- a validation context
//
// The program's own memory, most often on its stack and zeroed, or the one in
// a parser's context, which is the parser's. The host's stands beside it for a
// call, and for longer while elements are open in it.

constexpr uint32_t kValidSize = 64, kParsersValid = 108;

void validSay(void* p, uint32_t at, const char* format, va_list ap) {
    Home home;
    auto* v = static_cast<ValidRec*>(p);
    XmlState& b = *v->bridge;
    if (b.ended) return;
    GuestMemory& m = b.memory();
    m.write<int32_t>(v->guest + 36, v->host->valid);
    b.say(m.read<uint32_t>(v->guest + at), m.read<uint32_t>(v->guest), format, ap);
}
void onValidError(void* p, const char* format, ...) {
    va_list ap;
    va_start(ap, format);
    validSay(p, 4, format, ap);
    va_end(ap);
}
void onValidWarning(void* p, const char* format, ...) {
    va_list ap;
    va_start(ap, format);
    validSay(p, 8, format, ap);
    va_end(ap);
}

void sayNothing(void*, const char*, ...) {}

// What is kept of an element that is open is freed when it is closed, and by
// nothing else. That says an error, so it is not done before the end.
void XmlState::leaveValid(ValidRec& v) {
    if (v.host && v.host->vstateNr) left_valids.push_back(v);
    else if (v.host) xmlFreeValidCtxt(v.host);
    v.host = nullptr;
    v.open.clear();
}
void XmlState::freeValid(ValidRec& v) {
    if (!v.host) return;
    v.host->error = v.host->warning = sayNothing;
    // The element's name and its declaration are looked at: where the program
    // has freed either, what was kept stays.
    auto there = [&](uint32_t guest, const void* host) {
        const Slot* s = slotAt(guest);
        return s && host && s->host == host;
    };
    while (v.host->vstateNr > 0 && static_cast<size_t>(v.host->vstateNr) == v.open.size()) {
        const ValidRec::Open& o = v.open.back();
        if (!there(o.node, o.host_node) || !there(o.doc, o.host_doc)) break;
        auto* doc = static_cast<const xmlDoc*>(o.host_doc);
        if (doc->intSubset != o.within || doc->extSubset != o.outside) break;
        xmlValidatePopElement(v.host, nullptr, nullptr, nullptr);
        v.open.pop_back();
    }
    xmlFreeValidCtxt(v.host);
    v.host = nullptr;
}

void readValid(XmlState& b, ValidRec& v) {
    GuestMemory& m = b.memory();
    if (v.host && m.read<int32_t>(v.guest + 44) != v.host->vstateNr) {
        // Another's by now: a struct on a stack that is not there any more.
        b.leaveValid(v);
    }
    if (!v.host) v.host = xmlNewValidCtxt();
    if (!v.host) return;
    v.host->userData = &v;
    v.host->error = m.read<uint32_t>(v.guest + 4) ? onValidError : nullptr;
    v.host->warning = m.read<uint32_t>(v.guest + 8) ? onValidWarning : nullptr;
    v.host->valid = m.read<int32_t>(v.guest + 36);
}
void showValid(XmlState& b, const ValidRec& v) {
    GuestMemory& m = b.memory();
    m.write<uint32_t>(v.guest + 32, b.guestOf(v.host->doc));
    const uint32_t words[] = {static_cast<uint32_t>(v.host->valid), b.token(v.host->vstate),
                              static_cast<uint32_t>(v.host->vstateNr), static_cast<uint32_t>(v.host->vstateMax),
                              b.token(v.host->vstateTab)};
    memcpy(m.host(v.guest + 36), words, sizeof words);
}

template <class F>
auto onValid(Call& c, uint32_t at, F&& f) {
    using R = decltype(f(static_cast<xmlValidCtxtPtr>(nullptr)));
    XmlState& b = c.b;
    if (!at) return f(nullptr);
    if (Ctxt* x = b.ctxtAt(at - kParsersValid)) {
        b.readCtxt(*x);
        R got = f(&x->running->vctxt);
        if (!b.ended) b.showCtxt(*x);
        return got;
    }
    if (!c.holds(at, kValidSize)) return R{};
    std::unique_ptr<ValidRec>& place = b.valids[at];
    if (!place) {
        place = std::make_unique<ValidRec>();
        place->bridge = &b;
        place->guest = at;
    }
    ValidRec& v = *place;
    if (!v.uses) readValid(b, v);
    if (!v.host) return R{};
    ++v.uses;
    R got = f(v.host);
    if (--v.uses || b.ended) return got;
    showValid(b, v);
    if (!v.host->vstateNr) {
        // Nothing is open, and the struct can go without a word.
        xmlFreeValidCtxt(v.host);
        v.host = nullptr;
        for (uint32_t w : {40u, 48u, 52u}) c.m().write<uint32_t>(at + w, 0);
        b.valids.erase(at);
    }
    return got;
}

template <>
struct Take<xmlDocPtr> {
    static xmlDocPtr from(Call& c) { return c.doc(); }
};
template <>
struct Take<xmlDtdPtr> {
    static xmlDtdPtr from(Call& c) { return c.dtd(); }
};
template <>
struct Take<xmlNodePtr> {
    static xmlNodePtr from(Call& c) { return c.node(); }
};
template <>
struct Take<xmlAttrPtr> {
    // xmlHasProp answers a declared default with its declaration, which begins
    // as an attribute does and has its type in the same place.
    static xmlAttrPtr from(Call& c) { return static_cast<xmlAttrPtr>(c.linked(kAttrOnly | kAttributeOnly)); }
};
template <>
struct Take<xmlNsPtr> {
    static xmlNsPtr from(Call& c) { return c.ns(); }
};
template <>
struct Take<xmlElementPtr> {
    static xmlElementPtr from(Call& c) { return static_cast<xmlElementPtr>(c.linked(bitOf(Kind::Element))); }
};
template <>
struct Take<xmlAttributePtr> {
    static xmlAttributePtr from(Call& c) { return static_cast<xmlAttributePtr>(c.linked(kAttributeOnly)); }
};
// A notation is three strings, wherever the program has it.
template <>
struct Take<xmlNotationPtr> {
    static xmlNotationPtr from(Call& c) {
        thread_local xmlNotation notation;
        const uint32_t at = c.word();
        if (!c.holds(at, 12)) return nullptr;
        notation.name = c.b.textAt(c.m().read<uint32_t>(at));
        notation.PublicID = c.b.textAt(c.m().read<uint32_t>(at + 4));
        notation.SystemID = c.b.textAt(c.m().read<uint32_t>(at + 8));
        return &notation;
    }
};

// How much of the tree a check looks at.
enum class Reads { Nothing, Element, Tree, Doc };
template <auto fn, Reads reads, class F = decltype(fn)>
struct Check;
template <auto fn, Reads reads, class R, class... A>
struct Check<fn, reads, R (*)(xmlValidCtxtPtr, A...)> {
    static void answer(Call& c) {
        const uint32_t at = c.word();
        std::tuple<A...> args{Take<A>::from(c)...};
        // None of these asks whether it was given a context.
        if (!at) return c.ret(0);
        if constexpr (reads == Reads::Doc) {
            c.edit();  // the external subset is read, and the identifiers are found again
            c.b.pullDoc(std::get<0>(args));
        } else if constexpr (reads != Reads::Nothing) {
            xmlNodePtr n = std::get<1>(args);
            c.b.pullUp(n, true);
            if (n && reads == Reads::Element) {
                c.b.pullProps(n);
                for (xmlNodePtr child = n->children; child; child = child->next) c.b.look(child);
            } else if (n) {
                c.b.pullTree(n);
            }
        }
        const R got = onValid(c, at, [&](xmlValidCtxtPtr v) {
            return std::apply([&](A... a) { return fn(v, a...); }, args);
        });
        if (!c.b.ended) answerWith<R>(c, got);
    }
};
template <auto fn, Reads reads = Reads::Nothing>
constexpr Answer check = &Check<fn, reads>::answer;

// ---- a content model
//
// The program's memory outright: seven words for each part, and names that go
// with it.

void freeContent(Call& c, xmlDocPtr doc, uint32_t at) {
    DictRec* dict = doc ? c.b.dictOf(doc->dict) : nullptr;
    std::vector<uint32_t> parts = {at};
    while (!parts.empty()) {
        const uint32_t part = parts.back();
        parts.pop_back();
        if (!c.holds(part, 28)) continue;
        uint32_t w[7];
        memcpy(w, c.m().host(part), sizeof w);
        for (uint32_t name : {w[2], w[6]})
            if (name && !(dict && c.b.dictOwns(dict, name))) c.b.heap.free(name);
        parts.push_back(w[4]);
        parts.push_back(w[3]);
        c.b.heap.free(part);
    }
}
void copyContent(Call& c, xmlDocPtr doc) {
    xmlElementContentPtr content = contentFrom(c, doc, c.word());
    c.ret(giveContent(c, doc, content));
}
void newContent(Call& c, xmlDocPtr doc) {
    const xmlChar* name = c.text();
    c.ret(giveContent(c, doc, xmlNewDocElementContent(doc, name, static_cast<xmlElementContentType>(c.integer()))));
}
// The names of a model, each once.
constexpr const char* kCharacterData = "#PCDATA";
void possible(Call& c, uint32_t at, uint32_t names, int32_t& n, int32_t room) {
    std::vector<uint32_t> parts = {at};
    while (!parts.empty() && n < room) {
        const uint32_t part = parts.back();
        parts.pop_back();
        if (!c.holds(part, 28)) continue;
        const uint32_t type = c.m().read<uint32_t>(part);
        if (type == XML_ELEMENT_CONTENT_SEQ || type == XML_ELEMENT_CONTENT_OR) {
            parts.push_back(c.m().read<uint32_t>(part + 16));
            parts.push_back(c.m().read<uint32_t>(part + 12));
            continue;
        }
        const uint32_t name = type == XML_ELEMENT_CONTENT_PCDATA ? c.b.lendStatic(BAD_CAST kCharacterData)
                                                                 : c.m().read<uint32_t>(part + 8);
        bool had = false;
        for (int32_t i = 0; i < n; ++i)
            had = had || xmlStrEqual(c.b.textAt(c.m().read<uint32_t>(names + 4 * i)), c.b.textAt(name));
        if (!had) c.m().write<uint32_t>(names + 4 * n++, name);
    }
}

// ---- tables of a DTD's, and of a document's

uint32_t entryIn(XmlState& b, const void* table, const void* entry) {
    Handle* h = table && entry ? tableAt(b, b.token(table)) : nullptr;
    return h ? shown(b, *h, entry) : 0;
}
template <class Table, Holds holds, auto copy>
void copyTable(Call& c) {
    auto* from = hostOf<Table>(tableIn(c));
    if (Handle* h = c.hold(What::Table, from ? copy(from) : nullptr)) h->holds = holds;
}
// One of the program's, or one it took: what it frees of a document's it takes
// out of its field itself, and the field has nothing that is not there.
template <class Table, auto release>
void freeTable(Call& c) {
    Handle* h = tableIn(c);
    if (!h) return;
    XmlState& b = c.b;
    auto* table = static_cast<Table>(h->host);
    if (areNodes(h->holds))
        xmlHashScan(tableOf(h), [](void* node, void* to, const xmlChar*) {
            static_cast<XmlState*>(to)->hostFrees(static_cast<xmlNodePtr>(node));
        }, &b);
    dropParts(b, h, h->holds == Holds::Lists ? What::List : What::Entry);
    dropNames(b, h);
    if (h->borrowed) {
        const uint32_t at = h->guest;
        for (auto& slab : b.slabs)
            for (uint32_t i = 0; i < slab->used; ++i)
                if (void** field = slab->slots[i].host ? fieldOf(slab->slots[i], table) : nullptr) {
                    *field = nullptr;
                    b.touch(&slab->slots[i]);
                }
        b.tokens.erase(table);
        b.doc_tables.erase(at);
    } else {
        b.drop(h);
    }
    release(table);
}
template <class T, auto dump, bool table>
void dumpInto(Call& c) {
    const uint32_t buffer = c.word();
    T what;
    if constexpr (table) what = hostOf<T>(tableIn(c));
    else what = Take<T>::from(c);
    if (what && c.holds(buffer, kBufferSize)) intoBuffer(c, buffer, [&](xmlBufferPtr to) { dump(to, what); });
}

const Entry kValidEntries[] = {
    // ---- contexts
    {"_xmlNewValidCtxt", [](Call& c) {
         const uint32_t at = c.b.heap.alloc(kValidSize);
         if (at) memset(c.m().host(at), 0, kValidSize);
         c.ret(at);
     }},
    {"_xmlFreeValidCtxt", [](Call& c) {
         const uint32_t at = c.word();
         if (auto it = c.b.valids.find(at); it != c.b.valids.end()) {
             c.b.leaveValid(*it->second);
             c.b.valids.erase(it);
         }
         if (at) c.b.heap.free(at);
     }},
    {"_xmlValidateDocument", check<xmlValidateDocument, Reads::Doc>},
    {"_xmlValidateDocumentFinal", check<xmlValidateDocumentFinal, Reads::Doc>},
    {"_xmlValidateDtd", check<xmlValidateDtd, Reads::Doc>},
    {"_xmlValidateDtdFinal", check<xmlValidateDtdFinal, Reads::Doc>},
    {"_xmlValidateRoot", check<xmlValidateRoot>},
    {"_xmlValidateElement", check<xmlValidateElement, Reads::Tree>},
    {"_xmlValidateOneElement", check<xmlValidateOneElement, Reads::Element>},
    {"_xmlValidateOneAttribute", check<xmlValidateOneAttribute, Reads::Element>},
    {"_xmlValidateOneNamespace", check<xmlValidateOneNamespace, Reads::Element>},
    {"_xmlValidatePushElement", [](Call& c) {
         const uint32_t at = c.word();
         xmlDocPtr doc = c.doc();
         xmlNodePtr node = c.node();
         const xmlChar* name = c.text();
         // It does not ask whether it was given a context.
         if (!at) return c.ret(0);
         c.ret(onValid(c, at, [&](xmlValidCtxtPtr v) {
             const int got = xmlValidatePushElement(v, doc, node, name);
             auto it = c.b.valids.find(at);
             if (it != c.b.valids.end() && it->second->host == v && v->vstateNr > 0 && doc) {
                 auto& open = it->second->open;
                 open.resize(static_cast<size_t>(v->vstateNr - 1));
                 open.push_back({c.b.guestOf(node), c.b.guestOf(doc), node, doc, doc->intSubset, doc->extSubset});
             }
             return got;
         }));
     }},
    {"_xmlValidatePopElement", check<xmlValidatePopElement>},
    {"_xmlValidatePushCData", [](Call& c) {
         const uint32_t at = c.word(), text = c.word();
         const int n = c.integer();
         const char* bytes = c.bytes(text, n);
         c.ret(at && bytes ? onValid(c, at, [&](xmlValidCtxtPtr v) { return xmlValidatePushCData(v, BAD_CAST bytes, n); }) : 0);
     }},
    {"_xmlValidateElementDecl", check<xmlValidateElementDecl>},
    {"_xmlValidateAttributeDecl", check<xmlValidateAttributeDecl>},
    {"_xmlValidateNotationDecl", check<xmlValidateNotationDecl>},
    {"_xmlValidateNotationUse", check<xmlValidateNotationUse>},
    {"_xmlValidBuildContentModel", check<xmlValidBuildContentModel>},
    {"_xmlValidCtxtNormalizeAttributeValue", check<xmlValidCtxtNormalizeAttributeValue>},

    // ---- strings
    {"_xmlValidNormalizeAttributeValue", is<xmlValidNormalizeAttributeValue>},
    {"_xmlValidateAttributeValue", is<xmlValidateAttributeValue>},
    {"_xmlValidateNameValue", is<xmlValidateNameValue>, true},
    {"_xmlValidateNamesValue", is<xmlValidateNamesValue>, true},
    {"_xmlValidateNmtokenValue", is<xmlValidateNmtokenValue>, true},
    {"_xmlValidateNmtokensValue", is<xmlValidateNmtokensValue>, true},

    // ---- content models
    {"_xmlNewElementContent", [](Call& c) { newContent(c, nullptr); }},
    {"_xmlNewDocElementContent", [](Call& c) { newContent(c, c.doc()); }},
    {"_xmlCopyElementContent", [](Call& c) { copyContent(c, nullptr); }},
    {"_xmlCopyDocElementContent", [](Call& c) { copyContent(c, c.doc()); }},
    {"_xmlFreeElementContent", [](Call& c) { freeContent(c, nullptr, c.word()); }},
    {"_xmlFreeDocElementContent", [](Call& c) {
         xmlDocPtr doc = c.doc();
         freeContent(c, doc, c.word());
     }},
    {"_xmlSnprintfElementContent", [](Call& c) {
         const uint32_t to = c.word();
         const int room = c.integer();
         xmlElementContentPtr content = contentFrom(c, nullptr, c.word());
         if (content && c.bytes(to, room))
             xmlSnprintfElementContent(reinterpret_cast<char*>(c.m().host(to)), room, content, c.integer());
         xmlFreeElementContent(content);
     }},
    {"_xmlSprintfElementContent", nothing, true},
    {"_xmlValidGetPotentialChildren", [](Call& c) {
         const uint32_t content = c.word(), names = c.word(), size_at = c.word();
         const int room = c.integer();
         if (!c.holds(content, 28) || !c.holds(size_at, 4) || room < 0 || !c.bytes(names, 4 * static_cast<int64_t>(room)))
             return c.ret(-1);
         int32_t n = c.m().read<int32_t>(size_at);
         possible(c, content, names, n, room);
         c.m().write<int32_t>(size_at, n);
         c.ret(n);
     }},
    {"_xmlValidGetValidElements", [](Call& c) {
         xmlNodePtr before = c.node();
         xmlNodePtr after = c.node();
         const uint32_t to = c.word();
         const int room = c.integer();
         if (room <= 0 || !c.bytes(to, 4 * static_cast<int64_t>(room))) return c.ret(room ? -1 : 0);
         for (xmlNodePtr n : {before, after})
             if (n) c.b.pullAround(n);
         c.edit();  // each is tried where it would stand
         std::vector<const xmlChar*> names(static_cast<size_t>(room));
         const int n = xmlValidGetValidElements(before, after, names.data(), room);
         for (int i = 0; i < n; ++i) c.m().write<uint32_t>(to + 4 * i, c.b.lendStatic(names[static_cast<size_t>(i)]));
         c.ret(n);
     }},

    // ---- declarations
    {"_xmlAddElementDecl", [](Call& c) {
         c.edit();
         const uint32_t at = c.word();
         xmlDtdPtr dtd = c.dtd();
         readEnds(c, reinterpret_cast<xmlNodePtr>(dtd));
         const xmlChar* name = c.text();
         const auto type = static_cast<xmlElementTypeVal>(c.integer());
         xmlElementContentPtr content = contentFrom(c, dtd ? dtd->doc : nullptr, c.word());
         xmlElementPtr got = onValid(c, at, [&](xmlValidCtxtPtr v) { return xmlAddElementDecl(v, dtd, name, type, content); });
         // For a parser's it is taken as it is, which a parent that is not null says.
         if (content && !content->parent) xmlFreeDocElementContent(dtd ? dtd->doc : nullptr, content);
         c.show(got);
     }},
    {"_xmlAddAttributeDecl", [](Call& c) {
         c.edit();
         const uint32_t at = c.word();
         xmlDtdPtr dtd = c.dtd();
         readEnds(c, reinterpret_cast<xmlNodePtr>(dtd));
         const xmlChar* element = c.text();
         const xmlChar* name = c.text();
         const xmlChar* prefix = c.text();
         const auto type = static_cast<xmlAttributeType>(c.integer());
         const auto def = static_cast<xmlAttributeDefault>(c.integer());
         const xmlChar* value = c.text();
         std::vector<uint32_t> blocks;
         xmlEnumerationPtr values = valuesFrom(c, c.word(), blocks);
         c.show(onValid(c, at, [&](xmlValidCtxtPtr v) {
             return xmlAddAttributeDecl(v, dtd, element, name, prefix, type, def, value, values);
         }));
         if (!c.b.ended)
             for (uint32_t block : blocks) c.b.heap.free(block);
     }},
    {"_xmlAddNotationDecl", [](Call& c) {
         c.edit();
         const uint32_t at = c.word();
         xmlDtdPtr dtd = c.dtd();
         const xmlChar* name = c.text();
         const xmlChar* external = c.text();
         const xmlChar* system = c.text();
         xmlNotationPtr got = onValid(c, at, [&](xmlValidCtxtPtr v) { return xmlAddNotationDecl(v, dtd, name, external, system); });
         c.ret(got ? entryIn(c.b, dtd->notations, got) : 0);
     }},
    {"_xmlGetDtdNotationDesc", [](Call& c) {
         xmlDtdPtr dtd = c.dtd();
         xmlNotationPtr got = xmlGetDtdNotationDesc(dtd, c.text());
         c.ret(got ? entryIn(c.b, dtd->notations, got) : 0);
     }},
    {"_xmlIsMixedElement", is<xmlIsMixedElement>},

    // ---- identifiers and references
    {"_xmlAddID", [](Call& c) {
         c.edit();
         const uint32_t at = c.word();
         xmlDocPtr doc = c.doc();
         const xmlChar* value = c.text();
         xmlAttrPtr attr = c.attr();
         xmlIDPtr got = onValid(c, at, [&](xmlValidCtxtPtr v) { return xmlAddID(v, doc, value, attr); });
         c.ret(got ? entryIn(c.b, doc->ids, got) : 0);
     }},
    {"_xmlAddRef", [](Call& c) {
         c.edit();
         const uint32_t at = c.word();
         xmlDocPtr doc = c.doc();
         const xmlChar* value = c.text();
         xmlAttrPtr attr = c.attr();
         xmlRefPtr got = onValid(c, at, [&](xmlValidCtxtPtr v) { return xmlAddRef(v, doc, value, attr); });
         Handle* list = got ? c.b.handleOf(entryIn(c.b, doc->refs, xmlGetRefs(doc, value)), What::List) : nullptr;
         c.ret(list ? shown(c.b, *list, got) : 0);
     }},
    {"_xmlGetRefs", [](Call& c) {
         xmlDocPtr doc = c.doc();
         xmlListPtr got = xmlGetRefs(doc, c.text());
         c.ret(got ? entryIn(c.b, doc->refs, got) : 0);
     }},
    {"_xmlIsRef", [](Call& c) {
         xmlDocPtr doc = c.doc();
         xmlNodePtr n = c.node();
         c.ret(xmlIsRef(doc, n, c.attr()));
     }},
    {"_xmlRemoveRef", [](Call& c) {
         xmlDocPtr doc = c.doc();
         xmlAttrPtr attr = c.attr();
         if (!doc || !attr) return c.ret(-1);
         c.b.pullTree(reinterpret_cast<xmlNodePtr>(attr));
         xmlChar* value = xmlNodeListGetString(doc, attr->children, 1);
         xmlListPtr list = value ? xmlGetRefs(doc, value) : nullptr;
         Handle* table = list ? tableAt(c.b, c.b.token(doc->refs)) : nullptr;
         c.ret(xmlRemoveRef(doc, attr));
         // The last one takes the list with it.
         if (table && !xmlGetRefs(doc, value)) dropPart(c.b, *table, What::List, list);
         if (value) xmlFree(value);
     }},

    // ---- tables
    {"_xmlCopyElementTable", copyTable<xmlElementTablePtr, Holds::Elements, xmlCopyElementTable>},
    {"_xmlCopyAttributeTable", copyTable<xmlAttributeTablePtr, Holds::Attributes, xmlCopyAttributeTable>},
    {"_xmlCopyNotationTable", copyTable<xmlNotationTablePtr, Holds::Notations, xmlCopyNotationTable>},
    {"_xmlFreeElementTable", freeTable<xmlElementTablePtr, xmlFreeElementTable>},
    {"_xmlFreeAttributeTable", freeTable<xmlAttributeTablePtr, xmlFreeAttributeTable>},
    {"_xmlFreeNotationTable", freeTable<xmlNotationTablePtr, xmlFreeNotationTable>},
    {"_xmlFreeIDTable", freeTable<xmlIDTablePtr, xmlFreeIDTable>},
    {"_xmlFreeRefTable", freeTable<xmlRefTablePtr, xmlFreeRefTable>},
    {"_xmlDumpElementTable", dumpInto<xmlElementTablePtr, xmlDumpElementTable, true>},
    {"_xmlDumpAttributeTable", dumpInto<xmlAttributeTablePtr, xmlDumpAttributeTable, true>},
    {"_xmlDumpNotationTable", dumpInto<xmlNotationTablePtr, xmlDumpNotationTable, true>},
    {"_xmlDumpElementDecl", dumpInto<xmlElementPtr, xmlDumpElementDecl, false>},
    {"_xmlDumpAttributeDecl", dumpInto<xmlAttributePtr, xmlDumpAttributeDecl, false>},
    {"_xmlDumpNotationDecl", dumpInto<xmlNotationPtr, xmlDumpNotationDecl, false>},
};

}  // namespace

}  // namespace ios32
