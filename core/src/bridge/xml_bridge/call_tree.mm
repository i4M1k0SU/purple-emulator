// Part of core/src/bridge/xml_bridge.mm: the functions that make, change and ask about a document's nodes.

namespace ios32 {

namespace {

// ---- what each kind of edit reads
//
// A call reads the structs libxml2 is going to follow, as the guest has them
// now, before it is made: these say which those are. In a call that edits,
// the same ones are written again afterwards.

xmlNodePtr asNode(void* p) { return static_cast<xmlNodePtr>(p); }

// The ends of a node's list of children, where one is added.
void readEnds(Call& c, xmlNodePtr parent) {
    if (!parent || parent->type == XML_NAMESPACE_DECL) return;
    c.b.look(parent);
    c.b.look(parent->children);
    c.b.look(parent->last);
    c.b.look(parent->doc);
}
// A node that is about to be put next to or under another. What is under it
// changes as well where the documents differ: every node names its document,
// and takes its strings out of the old one's dictionary.
void readMoved(Call& c, xmlNodePtr node, const xmlDoc* to) {
    if (!node) return;
    c.b.pullAround(node);
    if (node->type != XML_NAMESPACE_DECL && node->doc != to) c.b.pullTree(node);
}
void readList(Call& c, xmlNodePtr first) {
    for (; first; first = first->next) {
        c.b.look(first);
        if (first->type == XML_NAMESPACE_DECL) return;
    }
}
void readTrees(Call& c, xmlNodePtr first) {
    for (; first; first = first->next) c.b.pullTree(first);
}
// The elements next to a node, one at a time and no further than the first:
// a loop over ten thousand of them asks ten thousand times.
template <xmlNodePtr xmlNode::*link>
void readToElement(Call& c, xmlNodePtr n) {
    for (; n; n = n->*link) {
        c.b.look(n);
        if (n->type == XML_ELEMENT_NODE) return;
    }
}

// The number of bytes at a guest's address that a (content, length) pair
// names, which need not end in a zero.
const xmlChar* run(Call& c, uint32_t at, int n) {
    return reinterpret_cast<const xmlChar*>(c.bytes(at, n));
}

// ---- making nodes

// (doc or parent, ns, name, content), in the four spellings there are.
template <auto make, bool under>
void newElement(Call& c) {
    if (under) c.edit();
    auto* first = under ? static_cast<void*>(c.node()) : static_cast<void*>(c.doc());
    if (under) readEnds(c, asNode(first));
    xmlNsPtr ns = c.ns();
    const xmlChar* name = c.text();
    c.show(make(static_cast<std::tuple_element_t<0, typename Is<make>::Arguments>>(first), ns, name, c.text()));
}

template <xmlAttrPtr (*set)(xmlNodePtr, const xmlChar*, const xmlChar*)>
void setProp(Call& c) {
    c.edit();
    xmlNodePtr n = c.node();
    const xmlChar* name = c.text();
    const xmlChar* value = c.text();
    if (n) {
        c.b.pullProps(n);
        // "prefix:name" is looked for in the namespaces in reach.
        if (name && strchr(reinterpret_cast<const char*>(name), ':')) c.b.pullUp(n);
    }
    c.show(set(n, name, value));
}
template <xmlAttrPtr (*set)(xmlNodePtr, xmlNsPtr, const xmlChar*, const xmlChar*)>
void setNsProp(Call& c) {
    c.edit();
    xmlNodePtr n = c.node();
    xmlNsPtr ns = c.ns();
    const xmlChar* name = c.text();
    c.b.pullProps(n);
    c.show(set(n, ns, name, c.text()));
}

// ---- putting them somewhere

template <xmlNodePtr (*add)(xmlNodePtr, xmlNodePtr), bool under>
void addNode(Call& c) {
    c.edit();
    xmlNodePtr where = c.node(), n = c.node();
    if (where && n) {
        if (under) readEnds(c, where);
        else c.b.pullAround(where);
        readMoved(c, n, where->doc);
        // An attribute takes the place of the one with its name.
        if (n->type == XML_ATTRIBUTE_NODE) c.b.pullProps(under ? where : where->parent);
    }
    c.show(add(where, n));
}

// ---- freeing them
//
// The callback libxml2 makes as it frees a node (hookFrees) gives back the
// mirrors. It is not made for a namespace, nor for a node that is one.

void freeNode(Call& c) {
    c.edit();
    xmlNodePtr n = c.nodeOrNs();
    if (!n) return;
    if (n->type == XML_NAMESPACE_DECL) return c.b.freeNs(reinterpret_cast<xmlNsPtr>(n));
    c.b.pullTree(n);
    xmlFreeNode(n);
}

// ---- asking

template <xmlChar* (*get)(const xmlNode*, const xmlChar*)>
void getProp(Call& c) {
    xmlNodePtr n = c.node();
    c.b.pullProps(n);
    if (n && n->type != XML_NAMESPACE_DECL) c.b.look(n->doc);
    c.give(get(n, c.text()));
}

template <auto fn>
void entityByName(Call& c) {
    xmlDocPtr doc = c.doc();
    if (doc) {
        c.b.look(doc->intSubset);
        c.b.look(doc->extSubset);
    }
    c.show(fn(doc, c.text()));
}
template <xmlEntityPtr (*add)(xmlDocPtr, const xmlChar*, int, const xmlChar*, const xmlChar*, const xmlChar*)>
void newEntity(Call& c) {
    c.edit();
    xmlDocPtr doc = c.doc();
    if (doc)
        for (xmlDtdPtr d : {doc->intSubset, doc->extSubset}) readEnds(c, reinterpret_cast<xmlNodePtr>(d));
    const xmlChar* name = c.text();
    const int type = c.integer();
    const xmlChar* external = c.text();
    const xmlChar* system = c.text();
    c.show(add(doc, name, type, external, system, c.text()));
}

template <xmlDtdPtr (*make)(xmlDocPtr, const xmlChar*, const xmlChar*, const xmlChar*)>
void newDtd(Call& c) {
    c.edit();
    xmlDocPtr doc = c.doc();
    readList(c, doc ? doc->children : nullptr);
    const xmlChar* name = c.text();
    const xmlChar* external = c.text();
    c.show(make(doc, name, external, c.text()));
}

const Entry kTreeEntries[] = {
    // ---- documents
    {"_xmlNewDoc", [](Call& c) { c.show(xmlNewDoc(c.text())); }},
    {"_htmlNewDoc", [](Call& c) {
         const xmlChar* uri = c.text();
         c.show(htmlNewDoc(uri, c.text()));
     }},
    {"_htmlNewDocNoDtD", [](Call& c) {
         const xmlChar* uri = c.text();
         c.show(htmlNewDocNoDtD(uri, c.text()));
     }},
    {"_xmlFreeDoc", [](Call& c) {
         xmlDocPtr doc = c.doc();
         c.b.pullDoc(doc);
         xmlFreeDoc(doc);
     }},
    {"_xmlCopyDoc", [](Call& c) {
         xmlDocPtr doc = c.doc();
         c.b.pullDoc(doc);
         c.show(xmlCopyDoc(doc, c.integer()));
     }},
    {"_xmlDocGetRootElement", [](Call& c) {
         xmlDocPtr doc = c.doc();
         if (doc) readToElement<&xmlNode::next>(c, doc->children);
         c.show(xmlDocGetRootElement(doc));
     }},
    {"_xmlDocSetRootElement", [](Call& c) {
         c.edit();
         xmlDocPtr doc = c.doc();
         xmlNodePtr root = c.node();
         if (doc) readList(c, doc->children);
         readMoved(c, root, doc);
         c.show(xmlDocSetRootElement(doc, root));
     }},
    {"_xmlSetTreeDoc", [](Call& c) {
         c.edit();
         xmlNodePtr tree = c.node();
         c.b.pullTree(tree);
         xmlSetTreeDoc(tree, c.doc());
     }},
    {"_xmlSetListDoc", [](Call& c) {
         c.edit();
         xmlNodePtr list = c.node();
         readTrees(c, list);
         xmlSetListDoc(list, c.doc());
     }},
    {"_xmlGetDocCompressMode", [](Call& c) { c.ret(xmlGetDocCompressMode(c.doc())); }},
    {"_xmlSetDocCompressMode", [](Call& c) {
         c.edit();
         xmlDocPtr doc = c.doc();
         xmlSetDocCompressMode(doc, c.integer());
     }},
    {"_xmlIsXHTML", is<xmlIsXHTML>},

    // ---- their DTDs and entities
    {"_xmlNewDtd", newDtd<xmlNewDtd>},
    {"_xmlCreateIntSubset", newDtd<xmlCreateIntSubset>},
    {"_xmlGetIntSubset", [](Call& c) {
         xmlDocPtr doc = c.doc();
         readList(c, doc ? doc->children : nullptr);
         c.show(xmlGetIntSubset(doc));
     }},
    {"_xmlFreeDtd", [](Call& c) {
         c.edit();
         xmlDtdPtr dtd = c.dtd();
         if (dtd) readList(c, dtd->children);
         xmlFreeDtd(dtd);
     }},
    {"_xmlCopyDtd", [](Call& c) {
         xmlDtdPtr dtd = c.dtd();
         if (dtd) readList(c, dtd->children);
         c.show(xmlCopyDtd(dtd));
     }},
    {"_xmlAddDocEntity", newEntity<xmlAddDocEntity>},
    {"_xmlAddDtdEntity", newEntity<xmlAddDtdEntity>},
    {"_xmlGetDocEntity", entityByName<xmlGetDocEntity>},
    {"_xmlGetDtdEntity", entityByName<xmlGetDtdEntity>},
    {"_xmlGetParameterEntity", entityByName<xmlGetParameterEntity>},
    {"_xmlGetPredefinedEntity", [](Call& c) { c.show(xmlGetPredefinedEntity(c.text())); }},
    {"_xmlEncodeEntitiesReentrant", [](Call& c) {
         xmlDocPtr doc = c.doc();
         c.give(xmlEncodeEntitiesReentrant(doc, c.text()));
     }},
    {"_xmlEncodeSpecialChars", [](Call& c) {
         xmlDocPtr doc = c.doc();
         c.give(xmlEncodeSpecialChars(doc, c.text()));
     }},
    {"_xmlGetDtdElementDesc", [](Call& c) {
         xmlDtdPtr dtd = c.dtd();
         c.show(xmlGetDtdElementDesc(dtd, c.text()));
     }},
    {"_xmlGetDtdQElementDesc", [](Call& c) {
         xmlDtdPtr dtd = c.dtd();
         const xmlChar* name = c.text();
         c.show(xmlGetDtdQElementDesc(dtd, name, c.text()));
     }},
    {"_xmlGetDtdAttrDesc", [](Call& c) {
         xmlDtdPtr dtd = c.dtd();
         const xmlChar* element = c.text();
         c.show(xmlGetDtdAttrDesc(dtd, element, c.text()));
     }},
    {"_xmlGetDtdQAttrDesc", [](Call& c) {
         xmlDtdPtr dtd = c.dtd();
         const xmlChar* element = c.text();
         const xmlChar* name = c.text();
         c.show(xmlGetDtdQAttrDesc(dtd, element, name, c.text()));
     }},
    // An attribute declaration's list of values, which a SAX handler is
    // handed and frees: next, name.
    {"_xmlCreateEnumeration", [](Call& c) {
         const xmlChar* name = c.text();
         const uint32_t at = c.b.heap.alloc(8);
         if (at) {
             const uint32_t words[2] = {0, c.b.guestText(name)};
             memcpy(c.m().host(at), words, sizeof words);
         }
         c.ret(at);
     }},
    {"_xmlCopyEnumeration", [](Call& c) {
         uint32_t first = 0, last = 0;
         for (uint32_t e = c.word(); c.holds(e, 8); e = c.m().read<uint32_t>(e)) {
             const uint32_t at = c.b.heap.alloc(8);
             if (!at) break;
             const uint32_t words[2] = {0, c.b.guestText(c.b.textAt(c.m().read<uint32_t>(e + 4)))};
             memcpy(c.m().host(at), words, sizeof words);
             if (last) c.m().write<uint32_t>(last, at);
             else first = at;
             last = at;
         }
         c.ret(first);
     }},
    {"_xmlFreeEnumeration", [](Call& c) {
         for (uint32_t e = c.word(), next; c.holds(e, 8); e = next) {
             next = c.m().read<uint32_t>(e);
             if (const uint32_t name = c.m().read<uint32_t>(e + 4)) c.b.heap.free(name);
             c.b.heap.free(e);
         }
     }},

    {"_xmlGetID", [](Call& c) {
         xmlDocPtr doc = c.doc();
         c.show(xmlGetID(doc, c.text()));
     }},
    {"_xmlIsID", [](Call& c) {
         xmlDocPtr doc = c.doc();
         xmlNodePtr element = c.node();
         c.ret(xmlIsID(doc, element, c.attr()));
     }},
    {"_xmlRemoveID", [](Call& c) {
         c.edit();
         xmlDocPtr doc = c.doc();
         c.ret(xmlRemoveID(doc, c.attr()));
     }},

    // ---- new nodes
    {"_xmlNewNode", [](Call& c) {
         xmlNsPtr ns = c.ns();
         c.show(xmlNewNode(ns, c.text()));
     }},
    {"_xmlNewNodeEatName", [](Call& c) {
         xmlNsPtr ns = c.ns();
         const uint32_t name = c.word();
         c.show(xmlNewNode(ns, c.b.textAt(name)));
         if (name) c.b.heap.free(name);
     }},
    {"_xmlNewDocNode", newElement<xmlNewDocNode, false>},
    {"_xmlNewDocRawNode", newElement<xmlNewDocRawNode, false>},
    {"_xmlNewDocNodeEatName", [](Call& c) {
         xmlDocPtr doc = c.doc();
         xmlNsPtr ns = c.ns();
         const uint32_t name = c.word();
         c.show(xmlNewDocNode(doc, ns, c.b.textAt(name), c.text()));
         if (name) c.b.heap.free(name);
     }},
    {"_xmlNewChild", newElement<xmlNewChild, true>},
    {"_xmlNewTextChild", newElement<xmlNewTextChild, true>},
    {"_xmlNewText", [](Call& c) { c.show(xmlNewText(c.text())); }},
    {"_xmlNewDocText", [](Call& c) {
         xmlDocPtr doc = c.doc();
         c.show(xmlNewDocText(doc, c.text()));
     }},
    {"_xmlNewTextLen", [](Call& c) {
         const uint32_t at = c.word();
         const int n = c.integer();
         c.show(xmlNewTextLen(run(c, at, n), n));
     }},
    {"_xmlNewDocTextLen", [](Call& c) {
         xmlDocPtr doc = c.doc();
         const uint32_t at = c.word();
         const int n = c.integer();
         c.show(xmlNewDocTextLen(doc, run(c, at, n), n));
     }},
    {"_xmlNewComment", [](Call& c) { c.show(xmlNewComment(c.text())); }},
    {"_xmlNewDocComment", [](Call& c) {
         xmlDocPtr doc = c.doc();
         c.show(xmlNewDocComment(doc, c.text()));
     }},
    {"_xmlNewPI", [](Call& c) {
         const xmlChar* name = c.text();
         c.show(xmlNewPI(name, c.text()));
     }},
    {"_xmlNewDocPI", [](Call& c) {
         xmlDocPtr doc = c.doc();
         const xmlChar* name = c.text();
         c.show(xmlNewDocPI(doc, name, c.text()));
     }},
    {"_xmlNewCDataBlock", [](Call& c) {
         xmlDocPtr doc = c.doc();
         const uint32_t at = c.word();
         const int n = c.integer();
         c.show(xmlNewCDataBlock(doc, run(c, at, n), n));
     }},
    {"_xmlNewReference", [](Call& c) {
         xmlDocPtr doc = c.doc();
         c.show(xmlNewReference(doc, c.text()));
     }},
    {"_xmlNewCharRef", [](Call& c) {
         xmlDocPtr doc = c.doc();
         c.show(xmlNewCharRef(doc, c.text()));
     }},
    {"_xmlNewDocFragment", [](Call& c) { c.show(xmlNewDocFragment(c.doc())); }},
    {"_xmlStringGetNodeList", [](Call& c) {
         xmlDocPtr doc = c.doc();
         c.show(xmlStringGetNodeList(doc, c.text()));
     }},
    {"_xmlStringLenGetNodeList", [](Call& c) {
         xmlDocPtr doc = c.doc();
         const uint32_t at = c.word();
         const int n = c.integer();
         c.show(xmlStringLenGetNodeList(doc, run(c, at, n), n));
     }},

    // ---- copies
    {"_xmlCopyNode", [](Call& c) {
         xmlNodePtr n = c.nodeOrNs();
         c.b.pullTree(n);
         c.b.pullUp(n);
         c.show(xmlCopyNode(n, c.integer()));
     }},
    {"_xmlDocCopyNode", [](Call& c) {
         c.edit();  // a namespace the copy needs can be declared on its document
         xmlNodePtr n = c.nodeOrNs();
         xmlDocPtr doc = c.doc();
         c.b.pullTree(n);
         c.b.pullUp(n);
         c.show(xmlDocCopyNode(n, doc, c.integer()));
     }},
    {"_xmlCopyNodeList", [](Call& c) {
         xmlNodePtr n = c.node();
         readTrees(c, n);
         c.show(xmlCopyNodeList(n));
     }},
    {"_xmlDocCopyNodeList", [](Call& c) {
         c.edit();
         xmlDocPtr doc = c.doc();
         xmlNodePtr n = c.node();
         readTrees(c, n);
         c.show(xmlDocCopyNodeList(doc, n));
     }},
    {"_xmlCopyProp", [](Call& c) {
         c.edit();
         xmlNodePtr target = c.node();
         xmlAttrPtr a = c.attr();
         c.b.pullUp(target);
         c.b.pullTree(reinterpret_cast<xmlNodePtr>(a));
         c.b.pullUp(a ? a->parent : nullptr);
         c.show(xmlCopyProp(target, a));
     }},
    {"_xmlCopyPropList", [](Call& c) {
         c.edit();
         xmlNodePtr target = c.node();
         xmlAttrPtr a = c.attr();
         c.b.pullUp(target);
         readTrees(c, reinterpret_cast<xmlNodePtr>(a));
         c.b.pullUp(a ? a->parent : nullptr);
         c.show(xmlCopyPropList(target, a));
     }},

    // ---- where nodes are
    {"_xmlAddChild", addNode<xmlAddChild, true>},
    {"_xmlAddNextSibling", addNode<xmlAddNextSibling, false>},
    {"_xmlAddPrevSibling", addNode<xmlAddPrevSibling, false>},
    {"_xmlAddSibling", [](Call& c) {
         c.edit();
         xmlNodePtr cur = c.node(), n = c.node();
         if (cur && n) {
             c.b.pullAround(cur);
             if (!cur->parent) readList(c, cur);
             readMoved(c, n, cur->doc);
             if (n->type == XML_ATTRIBUTE_NODE) c.b.pullProps(cur->parent);
         }
         c.show(xmlAddSibling(cur, n));
     }},
    {"_xmlAddChildList", [](Call& c) {
         c.edit();
         xmlNodePtr parent = c.node(), list = c.node();
         readEnds(c, parent);
         for (xmlNodePtr n = list; parent && n; n = n->next) readMoved(c, n, parent->doc);
         c.show(xmlAddChildList(parent, list));
     }},
    {"_xmlReplaceNode", [](Call& c) {
         c.edit();
         xmlNodePtr old = c.node(), n = c.node();
         c.b.pullAround(old);
         if (old) readMoved(c, n, old->doc);
         if (old && old->type == XML_ATTRIBUTE_NODE) c.b.pullProps(old->parent);
         c.show(xmlReplaceNode(old, n));
     }},
    {"_xmlUnlinkNode", [](Call& c) {
         c.edit();
         xmlNodePtr n = c.node();
         c.b.pullAround(n);
         xmlUnlinkNode(n);
     }},
    {"_xmlTextMerge", [](Call& c) {
         c.edit();
         xmlNodePtr first = c.node(), second = c.node();
         c.b.pullAround(first);
         c.b.pullAround(second);
         c.show(xmlTextMerge(first, second));
     }},
    {"_xmlTextConcat", [](Call& c) {
         c.edit();
         xmlNodePtr n = c.node();
         const uint32_t at = c.word();
         const int size = c.integer();
         c.ret(xmlTextConcat(n, run(c, at, size), size));
     }},

    // ---- freeing
    {"_xmlFreeNode", freeNode},
    {"_xmlFreeNodeList", [](Call& c) {
         c.edit();
         xmlNodePtr n = c.nodeOrNs();
         if (n && n->type == XML_NAMESPACE_DECL) return xmlFreeNsList(reinterpret_cast<xmlNsPtr>(n));
         readTrees(c, n);
         xmlFreeNodeList(n);
     }},
    {"_xmlFreeProp", [](Call& c) {
         c.edit();
         xmlAttrPtr a = c.attr();
         c.b.pullTree(reinterpret_cast<xmlNodePtr>(a));
         xmlFreeProp(a);
     }},
    {"_xmlFreePropList", [](Call& c) {
         c.edit();
         xmlAttrPtr a = c.attr();
         readTrees(c, reinterpret_cast<xmlNodePtr>(a));
         xmlFreePropList(a);
     }},
    {"_xmlFreeNs", [](Call& c) {
         xmlNsPtr ns = c.ns();
         if (ns) c.b.freeNs(ns);
     }},
    {"_xmlFreeNsList", [](Call& c) {
         for (xmlNsPtr ns = c.ns(); ns;) {
             c.b.look(ns);
             xmlNsPtr next = ns->next;
             c.b.freeNs(ns);
             ns = next && next->type == XML_NAMESPACE_DECL ? next : nullptr;
         }
     }},

    // ---- names and namespaces
    {"_xmlNodeSetName", [](Call& c) {
         c.edit();
         xmlNodePtr n = c.node();
         xmlNodeSetName(n, c.text());
     }},
    {"_xmlNewNs", [](Call& c) {
         c.edit();
         xmlNodePtr n = c.node();
         if (n && n->type == XML_ELEMENT_NODE) c.b.pullNames(n->nsDef);
         const xmlChar* href = c.text();
         c.show(xmlNewNs(n, href, c.text()));
     }},
    {"_xmlNewGlobalNs", [](Call& c) {
         xmlDocPtr doc = c.doc();
         const xmlChar* href = c.text();
         c.show(xmlNewGlobalNs(doc, href, c.text()));
     }},
    {"_xmlSetNs", [](Call& c) {
         c.edit();
         xmlNodePtr n = c.node();
         xmlSetNs(n, c.ns());
     }},
    {"_xmlCopyNamespace", [](Call& c) { c.show(xmlCopyNamespace(c.ns())); }},
    {"_xmlCopyNamespaceList", [](Call& c) {
         xmlNsPtr ns = c.ns();
         c.b.pullNames(ns);
         c.show(xmlCopyNamespaceList(ns));
     }},
    {"_xmlSearchNs", [](Call& c) {
         c.edit();  // "xml" is declared on the document by being asked for
         xmlDocPtr doc = c.doc();
         xmlNodePtr n = c.node();
         c.b.pullUp(n);
         c.show(xmlSearchNs(doc, n, c.text()));
     }},
    {"_xmlSearchNsByHref", [](Call& c) {
         c.edit();
         xmlDocPtr doc = c.doc();
         xmlNodePtr n = c.node();
         c.b.pullUp(n);
         c.show(xmlSearchNsByHref(doc, n, c.text()));
     }},
    {"_xmlGetNsList", [](Call& c) {
         xmlDocPtr doc = c.doc();
         xmlNodePtr n = c.node();
         c.b.pullUp(n);
         xmlNsPtr* list = xmlGetNsList(doc, n);
         uint32_t count = 0;
         while (list && list[count]) ++count;
         // The array is the guest's to free, the namespaces the tree's.
         const uint32_t at = list ? c.b.heap.alloc(4 * (count + 1)) : 0;
         for (uint32_t i = 0; at && i <= count; ++i)
             c.m().write<uint32_t>(at + 4 * i, i < count ? c.b.guestOf(list[i]) : 0);
         if (list) xmlFree(list);
         c.ret(at);
     }},
    {"_xmlReconciliateNs", [](Call& c) {
         c.edit();
         xmlDocPtr doc = c.doc();
         xmlNodePtr tree = c.node();
         c.b.pullTree(tree);
         c.b.pullUp(tree);
         c.ret(xmlReconciliateNs(doc, tree));
     }},
    {"_xmlBuildQName", [](Call& c) {
         const uint32_t local = c.word();
         const xmlChar* prefix = c.text();
         const uint32_t room = c.word();
         const int n = c.integer();
         const xmlChar* name = c.b.textAt(local);
         xmlChar* to = room && c.bytes(room, n) ? c.m().host(room) : nullptr;
         xmlChar* got = xmlBuildQName(name, prefix, to, to ? n : 0);
         if (got == name) c.ret(local);
         else if (got && got == to) c.ret(room);
         else c.give(got);
     }},
    {"_xmlSplitQName3", [](Call& c) {
         const xmlChar* name = c.text();
         const uint32_t at = c.word();
         int n = 0;
         const xmlChar* got = c.holds(at, 4) ? xmlSplitQName3(name, &n) : nullptr;
         if (got) c.m().write<int32_t>(at, n);
         within(c, got);
     }},

    // ---- attributes
    {"_xmlSetProp", setProp<xmlSetProp>},
    {"_xmlNewProp", setProp<xmlNewProp>},
    {"_xmlSetNsProp", setNsProp<xmlSetNsProp>},
    {"_xmlNewNsProp", setNsProp<xmlNewNsProp>},
    {"_xmlNewDocProp", [](Call& c) {
         xmlDocPtr doc = c.doc();
         const xmlChar* name = c.text();
         c.show(xmlNewDocProp(doc, name, c.text()));
     }},
    {"_xmlGetProp", getProp<xmlGetProp>},
    {"_xmlGetNoNsProp", getProp<xmlGetNoNsProp>},
    {"_xmlGetNsProp", [](Call& c) {
         xmlNodePtr n = c.node();
         c.b.pullProps(n);
         const xmlChar* name = c.text();
         c.give(xmlGetNsProp(n, name, c.text()));
     }},
    {"_xmlHasProp", [](Call& c) {
         xmlNodePtr n = c.node();
         c.b.pullProps(n);
         c.show(xmlHasProp(n, c.text()));
     }},
    {"_xmlHasNsProp", [](Call& c) {
         xmlNodePtr n = c.node();
         c.b.pullProps(n);
         const xmlChar* name = c.text();
         c.show(xmlHasNsProp(n, name, c.text()));
     }},
    {"_xmlRemoveProp", [](Call& c) {
         c.edit();
         xmlAttrPtr a = c.attr();
         if (a) c.b.pullProps(a->parent);
         c.b.pullTree(reinterpret_cast<xmlNodePtr>(a));
         c.ret(xmlRemoveProp(a));
     }},
    {"_xmlUnsetProp", [](Call& c) {
         c.edit();
         xmlNodePtr n = c.node();
         c.b.pullProps(n);
         c.ret(xmlUnsetProp(n, c.text()));
     }},
    {"_xmlUnsetNsProp", [](Call& c) {
         c.edit();
         xmlNodePtr n = c.node();
         xmlNsPtr ns = c.ns();
         c.b.pullProps(n);
         c.ret(xmlUnsetNsProp(n, ns, c.text()));
     }},

    // ---- content
    {"_xmlNodeGetContent", [](Call& c) {
         xmlNodePtr n = c.nodeOrNs();
         c.b.pullTree(n);
         c.give(xmlNodeGetContent(n));
     }},
    {"_xmlNodeSetContent", [](Call& c) {
         c.edit();
         xmlNodePtr n = c.node();
         c.b.pullTree(n);
         xmlNodeSetContent(n, c.text());
     }},
    {"_xmlNodeSetContentLen", [](Call& c) {
         c.edit();
         xmlNodePtr n = c.node();
         c.b.pullTree(n);
         const uint32_t at = c.word();
         const int size = c.integer();
         xmlNodeSetContentLen(n, run(c, at, size), size);
     }},
    {"_xmlNodeAddContent", [](Call& c) {
         c.edit();
         xmlNodePtr n = c.node();
         readEnds(c, n);
         xmlNodeAddContent(n, c.text());
     }},
    {"_xmlNodeAddContentLen", [](Call& c) {
         c.edit();
         xmlNodePtr n = c.node();
         readEnds(c, n);
         const uint32_t at = c.word();
         const int size = c.integer();
         xmlNodeAddContentLen(n, run(c, at, size), size);
     }},
    {"_xmlNodeListGetString", [](Call& c) {
         xmlDocPtr doc = c.doc();
         xmlNodePtr list = c.node();
         readTrees(c, list);
         c.give(xmlNodeListGetString(doc, list, c.integer()));
     }},
    {"_xmlNodeListGetRawString", [](Call& c) {
         xmlDocPtr doc = c.doc();
         xmlNodePtr list = c.node();
         readTrees(c, list);
         c.give(xmlNodeListGetRawString(doc, list, c.integer()));
     }},
    {"_xmlNodeIsText", [](Call& c) { c.ret(xmlNodeIsText(c.node())); }},
    {"_xmlIsBlankNode", [](Call& c) { c.ret(xmlIsBlankNode(c.node())); }},

    // ---- the xml: attributes
    {"_xmlNodeGetLang", [](Call& c) {
         xmlNodePtr n = c.node();
         c.b.pullUp(n, true);
         c.give(xmlNodeGetLang(n));
     }},
    {"_xmlNodeGetSpacePreserve", [](Call& c) {
         xmlNodePtr n = c.node();
         c.b.pullUp(n, true);
         c.ret(xmlNodeGetSpacePreserve(n));
     }},
    {"_xmlNodeGetBase", [](Call& c) {
         xmlDocPtr doc = c.doc();
         xmlNodePtr n = c.node();
         c.b.pullUp(n, true);
         c.give(xmlNodeGetBase(doc, n));
     }},
    {"_xmlNodeSetLang", [](Call& c) {
         c.edit();
         xmlNodePtr n = c.node();
         c.b.pullUp(n, true);
         xmlNodeSetLang(n, c.text());
     }},
    {"_xmlNodeSetSpacePreserve", [](Call& c) {
         c.edit();
         xmlNodePtr n = c.node();
         c.b.pullUp(n, true);
         xmlNodeSetSpacePreserve(n, c.integer());
     }},
    {"_xmlNodeSetBase", [](Call& c) {
         c.edit();
         xmlNodePtr n = c.node();
         c.b.pullUp(n, true);
         xmlNodeSetBase(n, c.text());
     }},

    // ---- walking
    {"_xmlGetLastChild", [](Call& c) { c.show(xmlGetLastChild(c.node())); }},
    {"_xmlFirstElementChild", [](Call& c) {
         xmlNodePtr n = c.node();
         if (n) readToElement<&xmlNode::next>(c, n->children);
         c.show(xmlFirstElementChild(n));
     }},
    {"_xmlLastElementChild", [](Call& c) {
         xmlNodePtr n = c.node();
         if (n) readToElement<&xmlNode::prev>(c, n->last);
         c.show(xmlLastElementChild(n));
     }},
    {"_xmlNextElementSibling", [](Call& c) {
         xmlNodePtr n = c.node();
         if (n) readToElement<&xmlNode::next>(c, n->next);
         c.show(xmlNextElementSibling(n));
     }},
    {"_xmlPreviousElementSibling", [](Call& c) {
         xmlNodePtr n = c.node();
         if (n) readToElement<&xmlNode::prev>(c, n->prev);
         c.show(xmlPreviousElementSibling(n));
     }},
    {"_xmlChildElementCount", [](Call& c) {
         xmlNodePtr n = c.node();
         if (n) readList(c, n->children);
         c.ret(static_cast<uint32_t>(xmlChildElementCount(n)));
     }},
    {"_xmlGetLineNo", [](Call& c) {
         xmlNodePtr n = c.node();
         c.b.pullAround(n);
         c.ret(static_cast<uint32_t>(xmlGetLineNo(n)));
     }},
    {"_xmlGetNodePath", [](Call& c) {
         xmlNodePtr n = c.nodeOrNs();
         if (n && n->type != XML_NAMESPACE_DECL) c.b.pullDoc(n->doc);
         c.give(xmlGetNodePath(n));
     }},

    // ---- HTML's own
    {"_htmlGetMetaEncoding", [](Call& c) {
         xmlDocPtr doc = c.doc();
         c.b.pullDoc(doc);
         c.ret(c.b.lend(nullptr, c.op->entry, htmlGetMetaEncoding(doc)));
     }},
    {"_htmlSetMetaEncoding", [](Call& c) {
         c.edit();
         xmlDocPtr doc = c.doc();
         c.b.pullDoc(doc);
         c.ret(htmlSetMetaEncoding(doc, c.text()));
     }},
    {"_htmlIsBooleanAttr", is<htmlIsBooleanAttr>, true},
    {"_htmlIsScriptAttribute", is<htmlIsScriptAttribute>, true},
    {"_htmlIsAutoClosed", [](Call& c) {
         xmlDocPtr doc = c.doc();
         c.ret(htmlIsAutoClosed(doc, c.node()));
     }},
};

}  // namespace

}  // namespace ios32
