#include "guest.h"

static const char kFeed[] =
    "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>\n"
    "<!DOCTYPE feed [\n"
    "<!ELEMENT feed (entry|x)*>\n<!ELEMENT entry (#PCDATA|title)*>\n"
    "<!ATTLIST entry id ID #REQUIRED kind (a|b) \"a\">\n"
    "<!ENTITY co \"The <b>Company</b> &amp; Sons\"><!ENTITY out SYSTEM \"out.xml\">\n]>\n"
    "<!-- before --><?go now?>\n"
    "<feed xmlns=\"urn:one\" xmlns:x=\"urn:two\" x:n=\"5\">\n"
    "  <entry id=\"e1\" xml:lang=\"ja\"><title>\xe4\xb8\x80 &lt; two</title>&co;</entry>\n"
    "  <x:entry id=\"e2\" xml:space=\"preserve\"><![CDATA[1 < 2]]> tail</x:entry>\n"
    "  <empty/>\n"
    "</feed>\n<!-- after -->";

static xmlNodePtr child(xmlNodePtr n, const char* name) {
    for (n = n->children; n; n = n->next)
        if (n->type == XML_ELEMENT_NODE && !xmlStrcmp(n->name, X(name))) return n;
    return 0;
}

static void looking(void) {
    xmlDocPtr d = parse(kFeed);
    walk("a document", d);
    xmlNodePtr root = xmlDocGetRootElement(d), e1 = child(root, "entry"), e2 = e1->next->next;
    place("root", root);
    say("line numbers: %ld %ld", xmlGetLineNo(root), xmlGetLineNo(e2));
    owned("content", xmlNodeGetContent(e1));
    owned("content of a CDATA and a text", xmlNodeGetContent(e2));
    owned("content of an attribute", xmlNodeGetContent((xmlNodePtr)e1->properties));
    owned("content of the document", xmlNodeGetContent((xmlNodePtr)d));
    owned("NodeListGetString", xmlNodeListGetString(d, e1->children, 1));
    owned("NodeListGetString, references kept", xmlNodeListGetString(d, e1->children, 0));
    owned("NodeListGetRawString", xmlNodeListGetRawString(d, e1->properties->children, 1));
    owned("GetProp", xmlGetProp(e1, X("id")));
    owned("GetProp by a default of the DTD", xmlGetProp(e1, X("kind")));
    owned("GetProp of none", xmlGetProp(e1, X("none")));
    owned("GetNoNsProp", xmlGetNoNsProp(root, X("n")));
    owned("GetNsProp", xmlGetNsProp(root, X("n"), X("urn:two")));
    owned("GetNsProp of lang", xmlGetNsProp(e1, X("lang"), XML_XML_NAMESPACE));
    say("HasProp %d %d, HasNsProp %d %d", !!xmlHasProp(e1, X("id")), !!xmlHasProp(e1, X("x")), !!xmlHasNsProp(root, X("n"), X("urn:two")),
        !!xmlHasNsProp(root, X("n"), 0));
    place("GetID", xmlGetID(d, X("e1")));
    say("IsID %d %d", xmlIsID(d, e1, e1->properties), xmlIsID(d, root, root->properties));
    owned("lang", xmlNodeGetLang(e1->children));
    say("space %d %d", xmlNodeGetSpacePreserve(e2->children), xmlNodeGetSpacePreserve(root));
    owned("base", xmlNodeGetBase(d, e1));
    place("last child", xmlGetLastChild(root));
    say("text %d %d, blank %d %d", xmlNodeIsText(root->children), xmlNodeIsText(root), xmlIsBlankNode(root->children), xmlIsBlankNode(e1->children));
    place("first element", xmlFirstElementChild(root));
    place("last element", xmlLastElementChild(root));
    place("next element", xmlNextElementSibling(e1));
    place("previous element", xmlPreviousElementSibling(e2));
    say("elements %lu", xmlChildElementCount(root));
    place("SearchNs x", xmlSearchNs(d, e1, X("x")));
    place("SearchNs of the default", xmlSearchNs(d, e1, 0));
    place("SearchNs xml", xmlSearchNs(d, e1, X("xml")));
    place("SearchNsByHref", xmlSearchNsByHref(d, e1, X("urn:one")));
    place("SearchNsByHref of none", xmlSearchNsByHref(d, e1, X("urn:none")));
    xmlNsPtr* list = xmlGetNsList(d, e1);
    for (int i = 0; list && list[i]; ++i) place("GetNsList", list[i]);
    if (list) xmlFree(list);
    say("nothing below declares any: %d", xmlGetNsList(d, 0) == 0);
    xmlDtdPtr dtd = xmlGetIntSubset(d);
    say("the internal subset is the document's: %d", dtd == d->intSubset);
    xmlEntityPtr e = xmlGetDocEntity(d, X("co"));
    owned("an entity's content", e ? xmlStrdup(e->content) : 0);
    walk("...and by its declaration", e);
    walk("GetDtdEntity", xmlGetDtdEntity(d, X("out")));
    walk("GetParameterEntity", xmlGetParameterEntity(d, X("out")));
    walk("GetPredefinedEntity", xmlGetPredefinedEntity(X("lt")));
    walk("GetDtdElementDesc", xmlGetDtdElementDesc(dtd, X("feed")));
    walk("GetDtdAttrDesc", xmlGetDtdAttrDesc(dtd, X("entry"), X("kind")));
    say("compression %d, xhtml %d %d", xmlGetDocCompressMode(d), xmlIsXHTML(0, 0),
        xmlIsXHTML(X("http://www.w3.org/TR/xhtml1/DTD/xhtml1-strict.dtd"), 0));
    dump("written", d);
    xmlFreeDoc(d);
}

static void making(void) {
    xmlDocPtr d = xmlNewDoc(X("1.0"));
    walk("NewDoc", d);
    xmlNodePtr root = xmlNewNode(0, X("root"));
    walk("NewNode, in no document", root);
    say("DocSetRootElement %d", xmlDocSetRootElement(d, root) == 0);
    xmlNsPtr one = xmlNewNs(root, X("urn:1"), 0), two = xmlNewNs(root, X("urn:2"), X("t"));
    say("a prefix declared twice: %d", xmlNewNs(root, X("urn:3"), X("t")) == 0);
    xmlSetNs(root, one);
    xmlNodePtr a = xmlNewChild(root, 0, X("a"), X("x &amp; y"));
    xmlNodePtr b = xmlNewTextChild(root, two, X("b"), X("x &amp; y"));
    xmlNewChild(root, two, X("c"), 0);
    walk("NewNs, SetNs, NewChild, NewTextChild", root);
    xmlAttrPtr p = xmlNewProp(a, X("p"), X("1 < 2"));
    place("NewProp", p);
    xmlSetProp(a, X("p"), X("changed"));
    xmlSetProp(a, X("q"), X("made"));
    xmlNewNsProp(b, two, X("n"), X("v"));
    xmlSetNsProp(b, two, X("n"), X("w"));
    xmlSetNsProp(b, two, X("m"), 0);
    say("UnsetProp %d %d", xmlUnsetProp(a, X("q")), xmlUnsetProp(a, X("q")));
    walk("properties", root);
    say("UnsetNsProp %d", xmlUnsetNsProp(b, two, X("m")));
    say("RemoveProp %d", xmlRemoveProp(b->properties));
    xmlAddChild(root, xmlNewText(X("text ")));
    place("two texts are one", xmlAddChild(root, xmlNewTextLen(X("and more"), 4)));
    xmlAddChild(root, xmlNewComment(X(" note ")));
    xmlAddChild(root, xmlNewPI(X("pi"), X("content")));
    xmlAddChild(root, xmlNewCDataBlock(d, X("<raw>"), 5));
    xmlAddChild(root, xmlNewCharRef(d, X("&#65;")));
    xmlAddChild(root, xmlNewReference(d, X("&ent;")));
    walk("the other kinds of node", root);
    dump("written", d);
    xmlNodePtr more = xmlNewDocNode(d, one, X("more"), X("&lt;&amp;"));
    xmlNodePtr raw = xmlNewDocRawNode(d, one, X("raw"), X("&lt;&amp;"));
    place("AddPrevSibling", xmlAddPrevSibling(a, more));
    place("AddNextSibling", xmlAddNextSibling(a, raw));
    place("AddSibling", xmlAddSibling(a, xmlNewDocNode(d, 0, X("last"), 0)));
    place("ReplaceNode", xmlReplaceNode(b, xmlNewDocText(d, X("instead"))));
    walk("...what was replaced", b);
    xmlFreeNode(b);
    walk("moved about", root);
    xmlNodePtr moving = root->children->next->next;
    xmlUnlinkNode(moving);
    xmlAddChild(more, moving);
    place("a node moved from one parent to another", more->last);
    xmlUnlinkNode(more);
    walk("UnlinkNode", more);
    walk("...what is left", root);
    xmlFreeNode(more);
    xmlNodePtr list = xmlNewDocNode(d, 0, X("l1"), 0);
    list->next = xmlNewDocNode(d, 0, X("l2"), 0);
    list->next->prev = list;
    place("AddChildList", xmlAddChildList(root, list));
    xmlNodeSetName(root->last, X("renamed"));
    xmlNodeSetContent(a, X("one &amp; two"));
    xmlNodeAddContent(a, X(" three & four"));
    xmlNodeAddContentLen(a, X(" five six"), 5);
    xmlNodeSetContentLen(root->last, X("abcdef"), 3);
    xmlNodeSetLang(a, X("en"));
    xmlNodeSetSpacePreserve(a, 1);
    xmlNodeSetBase(a, X("http://example.org/"));
    walk("contents", root);
    owned("base", xmlNodeGetBase(d, a));
    xmlNodePtr joined = xmlTextMerge(xmlNewText(X("a")), xmlNewText(X("b")));
    walk("TextMerge", joined);
    say("TextConcat %d", xmlTextConcat(joined, X("cdef"), 2));
    walk("...", joined);
    xmlFreeNode(joined);
    xmlSetDocCompressMode(d, 3);
    say("compression %d", d->compression);
    xmlNsPtr held = xmlNewNs(0, X("urn:free"), X("f"));
    place("a namespace of no element", held);
    xmlFreeNs(held);
    xmlFreeDoc(d);
}

static void copying(void) {
    xmlDocPtr d = parse(kFeed), other = xmlNewDoc(X("1.0"));
    xmlDocPtr whole = xmlCopyDoc(d, 1), shallow = xmlCopyDoc(d, 0);
    walk("CopyDoc", whole);
    walk("CopyDoc, shallow", shallow);
    xmlFreeDoc(shallow);
    xmlNodePtr root = xmlDocGetRootElement(d), e1 = child(root, "entry");
    xmlNodePtr one = xmlCopyNode(e1, 1), two = xmlDocCopyNode(e1, other, 1), three = xmlDocCopyNode(e1, other, 2);
    walk("CopyNode", one);
    walk("DocCopyNode", two);
    walk("DocCopyNode, with attributes only", three);
    xmlFreeNode(one);
    xmlDocSetRootElement(other, two);
    xmlAddChild(two, three);
    say("ReconciliateNs %d", xmlReconciliateNs(other, two));
    walk("in another document", other);
    xmlNodePtr list = xmlDocCopyNodeList(other, e1->children);
    walk("DocCopyNodeList", list);
    xmlFreeNodeList(list);
    list = xmlCopyNodeList(e1->children);
    walk("CopyNodeList", list);
    xmlFreeNodeList(list);
    xmlAttrPtr p = xmlCopyProp(three, e1->properties), all = xmlCopyPropList(two, e1->properties);
    say("CopyProp %s, CopyPropList %s %s", p->name, all->name, all->next->name);
    xmlFreeProp(p);
    xmlFreePropList(all);
    xmlNsPtr ns = xmlCopyNamespace(root->nsDef), nss = xmlCopyNamespaceList(root->nsDef);
    place("CopyNamespace", ns);
    place("CopyNamespaceList", nss->next);
    xmlFreeNs(ns);
    xmlFreeNsList(nss);
    xmlDtdPtr dtd = xmlCopyDtd(d->intSubset);
    walk("CopyDtd", dtd);
    xmlFreeDtd(dtd);
    xmlNodePtr moved = xmlDocGetRootElement(whole);
    xmlUnlinkNode(moved);
    xmlSetTreeDoc(moved, d);
    say("SetTreeDoc: the document of it and of what is in it %d %d", moved->doc == d, moved->children->doc == d);
    xmlFreeNode(moved);
    xmlFreeDoc(whole);
    // Two texts side by side, which only a program that links nodes by hand
    // makes. 2.9.13 joins them in a copy and 2.9.14 does not.
    d = parse("<a><b>one</b></a>");
    const xmlNodePtr b = xmlDocGetRootElement(d)->children, more = xmlNewDocText(d, X(" two"));
    more->parent = b;
    more->prev = b->last;
    b->last = b->last->next = more;
    xmlNodePtr copy = xmlCopyNode(b, 1);
    say("a copy of two texts side by side has %d", copy->children->next ? 2 : 1);
    owned("...and reads as they do", xmlNodeGetContent(copy));
    xmlFreeNode(copy);
    xmlFreeDoc(d);
    dump("the copy outlives what it was made of", other);
    xmlFreeDoc(other);
}

static void declaring(void) {
    xmlDocPtr d = xmlNewDoc(X("1.0"));
    xmlDtdPtr dtd = xmlCreateIntSubset(d, X("r"), X("-//x//y"), X("r.dtd"));
    place("CreateIntSubset", dtd);
    say("AddDocEntity %d", !!xmlAddDocEntity(d, X("e"), XML_INTERNAL_GENERAL_ENTITY, 0, 0, X("value")));
    say("AddDtdEntity %d", !!xmlAddDtdEntity(d, X("f"), XML_INTERNAL_GENERAL_ENTITY, 0, 0, X("value")));
    xmlNodePtr r = xmlNewDocNode(d, 0, X("r"), X("a&e;b"));
    xmlDocSetRootElement(d, r);
    walk("a reference made of text", d);
    owned("...and read", xmlNodeGetContent(r));
    xmlNodePtr list = xmlStringGetNodeList(d, X("one &e; two &amp; &#66;"));
    walk("StringGetNodeList", list);
    xmlAddChildList(r, list);
    list = xmlStringLenGetNodeList(d, X("cut short"), 3);
    walk("StringLenGetNodeList", list);
    xmlFreeNodeList(list);
    dump("written", d);
    xmlDtdPtr ext = xmlNewDtd(d, X("r"), 0, X("ext.dtd"));
    say("NewDtd is the external subset: %d", ext == d->extSubset);
    xmlUnlinkNode((xmlNodePtr)dtd);
    xmlFreeDtd(dtd);
    say("the internal one is gone: %d", d->intSubset == 0);
    xmlNodePtr fragment = xmlNewDocFragment(d);
    xmlAddChild(fragment, xmlNewDocComment(d, X("in a fragment")));
    walk("NewDocFragment", fragment);
    xmlFreeNode(fragment);
    xmlAttrPtr p = xmlNewDocProp(d, X("p"), X("a&lt;b"));
    say("NewDocProp %s", p->name);
    xmlFreeProp(p);
    xmlNodePtr pi = xmlNewDocPI(d, X("t"), 0);
    walk("NewDocPI", pi);
    xmlFreeNode(pi);
    xmlFreeDoc(d);
    htmlDocPtr h = htmlNewDoc(X("u"), X("e"));
    walk("htmlNewDoc", h);
    xmlFreeDoc(h);
    h = htmlNewDocNoDtD(0, 0);
    walk("htmlNewDocNoDtD", h);
    say("htmlSetMetaEncoding %d", htmlSetMetaEncoding(h, X("utf-8")));
    xmlFreeDoc(h);
}

void trees(void) {
    looking();
    making();
    copying();
    declaring();
}
