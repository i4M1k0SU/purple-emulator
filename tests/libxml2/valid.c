#include "guest.h"

#include <libxml/list.h>
#include <libxml/valid.h>

// A DTD and what is checked against it, a step at a time: a validation context
// on the program's own stack, content models it walks and makes, and the
// tables of a DTD's and of a document's.

static const char* or_none(const void* s) { return s ? (const char*)s : "(none)"; }
static void said(void* context, const char* format, ...) {
    char line[256];
    va_list ap;
    va_start(ap, format);
    vsnprintf(line, sizeof line, format, ap);
    va_end(ap);
    text((const char*)context, line);
}

static const char kDoc[] =
    "<!DOCTYPE a [<!ELEMENT a (b, (c | d)*, e?)><!ELEMENT b EMPTY><!ELEMENT c (#PCDATA | b)*><!ELEMENT d ANY><!ELEMENT e (#PCDATA)>"
    "<!ATTLIST a id ID #IMPLIED k (x | y) 'x'><!ATTLIST c to IDREF #IMPLIED n NMTOKEN #IMPLIED><!ATTLIST e id ID #REQUIRED>"
    "<!NOTATION g PUBLIC '-//G' 'g'>]>"
    "<a id='one'><b/><c to='one'>t<b/></c><d>x</d><e id='two'>y</e></a>";
static xmlNodePtr child(xmlNodePtr of, const char* name) {
    for (xmlNodePtr n = of->children; n; n = n->next)
        if (n->type == XML_ELEMENT_NODE && xmlStrEqual(n->name, X(name))) return n;
    return 0;
}

static void a_context(xmlValidCtxt* v) {
    memset(v, 0, sizeof *v);
    v->userData = "said";
    v->error = said;
    v->warning = said;
}
static void whole(void) {
    xmlDocPtr d = parse(kDoc);
    xmlValidCtxt v;
    a_context(&v);
    say("valid: %d, %d", xmlValidateDocument(&v, d), v.valid);
    say("  its DTD: %d, its root: %d", xmlValidateDtdFinal(&v, d), xmlValidateRoot(&v, d));
    say("  its references: %d", xmlValidateDocumentFinal(&v, d));
    xmlNodePtr a = xmlDocGetRootElement(d), c = child(a, "c");
    xmlSetProp(c, X("to"), X("nobody"));
    xmlNewChild(child(a, "b"), 0, X("x"), 0);
    say("not any more: %d", xmlValidateDocument(&v, d));
    say("  its element: %d", xmlValidateElement(&v, d, a));
    say("  one: %d %d", xmlValidateOneElement(&v, d, a), xmlValidateOneElement(&v, d, child(a, "b")));
    say("  an attribute: %d %d", xmlValidateOneAttribute(&v, d, a, a->properties, X("one")), xmlValidateOneAttribute(&v, d, a, xmlHasProp(a, X("k")), X("z")));
    xmlNodeSetName(a, X("other"));
    say("  another root: %d", xmlValidateRoot(&v, d));
    // Nobody is told, and with a context of libxml2's.
    xmlValidCtxtPtr made = xmlNewValidCtxt();
    say("quietly: %d", made->error == 0);
    made->error = said;
    made->userData = "by one that was made";
    say("  %d", xmlValidateRoot(made, d));
    xmlFreeValidCtxt(made);
    xmlFreeDoc(d);

    d = parse("<a><b/></a>");
    a_context(&v);
    say("with no DTD: %d", xmlValidateDocument(&v, d));
    xmlDtdPtr dtd = xmlIOParseDTD(0, xmlParserInputBufferCreateMem("<!ELEMENT a (b)><!ELEMENT b EMPTY>", 34, XML_CHAR_ENCODING_NONE), XML_CHAR_ENCODING_NONE);
    say("with another's: %d", xmlValidateDtd(&v, d, dtd));
    xmlNewChild(xmlDocGetRootElement(d), 0, X("b"), 0);
    say("  not now: %d", xmlValidateDtd(&v, d, dtd));
    xmlFreeDtd(dtd);
    xmlFreeDoc(d);
    // By what a parser has.
    xmlParserCtxtPtr p = xmlNewParserCtxt();
    d = xmlCtxtReadMemory(p, kDoc, sizeof kDoc - 1, 0, 0, 0);
    p->vctxt.userData = "a parser's";
    p->vctxt.error = said;
    say("a parser's: %d", xmlValidateDocument(&p->vctxt, d));
    xmlNodeSetName(xmlDocGetRootElement(d), X("z"));
    say("  %d", xmlValidateRoot(&p->vctxt, d));
    xmlFreeDoc(d);
    xmlFreeParserCtxt(p);
}

static void streamed(void) {
    xmlDocPtr d = parse(kDoc);
    xmlNodePtr a = xmlDocGetRootElement(d);
    xmlValidCtxt v;
    a_context(&v);
    say("pushed: %d, %d open", xmlValidatePushElement(&v, d, a, X("a")), v.vstateNr);
    say("  %d", xmlValidatePushElement(&v, d, child(a, "b"), X("b")));
    say("  %d %d", v.vstateNr, xmlValidatePopElement(&v, d, child(a, "b"), X("b")));
    say("  %d", xmlValidatePushElement(&v, d, child(a, "c"), X("c")));
    say("  text %d", xmlValidatePushCData(&v, X("words"), 5));
    say("  %d", xmlValidatePopElement(&v, d, child(a, "c"), X("c")));
    say("  not here: %d", xmlValidatePushCData(&v, X("words"), 5));
    say("  nor this: %d", xmlValidatePushElement(&v, d, child(a, "b"), X("b")));
    xmlValidatePopElement(&v, d, child(a, "b"), X("b"));
    say("  the end: %d, %d open", xmlValidatePopElement(&v, d, a, X("a")), v.vstateNr);
    xmlFreeDoc(d);
}

// ---- content models

static void model(const char* what, xmlElementContentPtr e) {
    char line[512] = "";
    xmlSnprintfElementContent(line, sizeof line, e, 1);
    text(what, line);
    xmlSprintfElementContent(line, e, 1);
    for (; e; e = e->c2) say("  %d %d %s %s, up %d", e->type, e->ocur, or_none(e->prefix), or_none(e->name), e->parent != 0);
}
static void models(void) {
    xmlDocPtr d = parse(kDoc);
    xmlElementPtr a = xmlGetDtdElementDesc(d->intSubset, X("a"));
    model("a's", a->content);
    xmlElementContentPtr copy = xmlCopyElementContent(a->content);
    model("a copy", copy);
    xmlFreeElementContent(copy);
    copy = xmlCopyDocElementContent(d, a->content);
    model("one of a document's", copy);
    xmlFreeDocElementContent(d, copy);
    xmlElementContentPtr top = xmlNewElementContent(0, XML_ELEMENT_CONTENT_SEQ);
    top->c1 = xmlNewElementContent(X("p:first"), XML_ELEMENT_CONTENT_ELEMENT);
    top->c1->ocur = XML_ELEMENT_CONTENT_PLUS;
    top->c2 = xmlNewDocElementContent(d, X("second"), XML_ELEMENT_CONTENT_ELEMENT);
    top->c1->parent = top->c2->parent = top;
    model("made by hand", top);
    text("  a prefix", top->c1->prefix);
    say("  none: %d", xmlNewElementContent(0, XML_ELEMENT_CONTENT_ELEMENT) == 0);
    const xmlChar* names[8];
    int n = 0;
    say("possible: %d", xmlValidGetPotentialChildren(a->content, names, &n, 8));
    for (int i = 0; i < n; ++i) text("  one", names[i]);

    xmlValidCtxt v;
    a_context(&v);
    xmlElementPtr added = xmlAddElementDecl(&v, d->intSubset, X("made"), XML_ELEMENT_TYPE_ELEMENT, top);
    say("declared: %d, its own %d", added != 0, added->content != top);
    model("  is", added->content);
    say("  again: %d", xmlAddElementDecl(&v, d->intSubset, X("made"), XML_ELEMENT_TYPE_ANY, 0) == 0);
    xmlFreeElementContent(top);
    say("  built: %d, checked %d", xmlValidBuildContentModel(&v, added), xmlValidateElementDecl(&v, d, added));
    xmlEnumerationPtr values = xmlCreateEnumeration(X("on"));
    values->next = xmlCreateEnumeration(X("off"));
    xmlAttributePtr k = xmlAddAttributeDecl(&v, d->intSubset, X("made"), X("switch"), 0, XML_ATTRIBUTE_ENUMERATION, XML_ATTRIBUTE_NONE, X("off"), values);
    say("an attribute: %d, checked %d", k != 0, xmlValidateAttributeDecl(&v, d, k));
    values = xmlCreateEnumeration(X("on"));
    k = xmlAddAttributeDecl(&v, d->intSubset, X("made"), X("other"), 0, XML_ATTRIBUTE_ENUMERATION, XML_ATTRIBUTE_NONE, X("none"), values);
    say("  a default that is none of them: %d", k ? xmlValidateAttributeDecl(&v, d, k) : -1);
    dump("the DTD", d);
    say("mixed: %d %d %d", xmlIsMixedElement(d, X("c")), xmlIsMixedElement(d, X("a")), xmlIsMixedElement(d, X("nobody")));
    xmlNodePtr root = xmlDocGetRootElement(d);
    n = xmlValidGetValidElements(child(root, "b"), child(root, "c"), names, 8);
    say("could be between: %d", n);
    for (int i = 0; i < n; ++i) text("  one", names[i]);
    xmlFreeDoc(d);
}

// ---- strings

static void values(void) {
    say("names: %d %d %d %d", xmlValidateNameValue(X("a:b")), xmlValidateNameValue(X("1")), xmlValidateNamesValue(X("a b")), xmlValidateNamesValue(X("a  1")));
    say("tokens: %d %d %d %d", xmlValidateNmtokenValue(X("1a")), xmlValidateNmtokenValue(X("a b")), xmlValidateNmtokensValue(X("1 2")), xmlValidateNmtokensValue(X("")));
    say("of a type: %d %d", xmlValidateAttributeValue(XML_ATTRIBUTE_ID, X("one")), xmlValidateAttributeValue(XML_ATTRIBUTE_NMTOKEN, X("two three")));
    xmlDocPtr d = parse(kDoc);
    xmlNodePtr c = child(xmlDocGetRootElement(d), "c");
    owned("normal", xmlValidNormalizeAttributeValue(d, c, X("n"), X("  a   b ")));
    owned("  not declared", xmlValidNormalizeAttributeValue(d, c, X("other"), X("  a   b ")));
    xmlValidCtxt v;
    a_context(&v);
    owned("  with a context", xmlValidCtxtNormalizeAttributeValue(&v, d, c, X("n"), X(" a ")));
    xmlNsPtr ns = xmlNewNs(c, X("urn:n"), X("p"));
    say("a namespace: %d", xmlValidateOneNamespace(&v, d, c, X("p"), ns, X("urn:n")));
    xmlFreeDoc(d);
}

// ---- notations, identifiers, references

static void a_notation(const char* what, xmlNotationPtr n) {
    if (n) say("%s: %s, %s, %s", what, or_none(n->name), or_none(n->PublicID), or_none(n->SystemID));
    else say("%s: none", what);
}
static int each_reference(const void* data, const void* user) {
    const xmlRef* r = data;
    say("  %s: from %s, %d", (const char*)user, or_none(r->attr ? r->attr->name : r->name), r->value != 0);
    return 1;
}
static void marks(void) {
    xmlDocPtr d = parse(kDoc);
    xmlValidCtxt v;
    a_context(&v);
    a_notation("a notation", xmlGetDtdNotationDesc(d->intSubset, X("g")));
    a_notation("  none", xmlGetDtdNotationDesc(d->intSubset, X("nobody")));
    a_notation("  added", xmlAddNotationDecl(&v, d->intSubset, X("i"), X("-//I"), 0));
    a_notation("  again", xmlAddNotationDecl(&v, d->intSubset, X("i"), 0, X("i")));
    say("  used: %d %d", xmlValidateNotationUse(&v, d, X("i")), xmlValidateNotationUse(&v, d, X("nobody")));
    say("  checked: %d", xmlValidateNotationDecl(&v, d, xmlGetDtdNotationDesc(d->intSubset, X("g"))));

    xmlNodePtr a = xmlDocGetRootElement(d), c = child(a, "c");
    xmlAttrPtr mark = xmlSetProp(c, X("n"), X("three"));
    xmlIDPtr id = xmlAddID(&v, d, X("three"), mark);
    say("an identifier: %d, of %d, %s", id != 0, id && id->attr == mark, or_none(id ? id->value : 0));
    say("  found %d, once %d", xmlGetID(d, X("three")) == mark, xmlAddID(&v, d, X("three"), mark) == 0);
    say("a reference: %d %d", xmlIsRef(d, c, xmlHasProp(c, X("to"))), xmlIsRef(d, c, mark));
    xmlListPtr list = xmlGetRefs(d, X("one"));
    say("%d to one", list ? xmlListSize(list) : -1);
    xmlRefPtr more = xmlAddRef(&v, d, X("one"), mark);
    say("  another: %d, now %d", more && more->attr == mark, xmlListSize(xmlGetRefs(d, X("one"))));
    list = xmlGetRefs(d, X("one"));
    xmlListWalk(list, each_reference, "walked");
    const xmlRef* first = xmlLinkGetData(xmlListFront(list));
    say("  the first is from %s", first && first->attr ? (const char*)first->attr->name : "none");
    say("removed: %d", xmlRemoveRef(d, xmlHasProp(c, X("to"))));
    say("  %d left", xmlGetRefs(d, X("one")) ? xmlListSize(xmlGetRefs(d, X("one"))) : 0);
    say("  none to nobody: %d", xmlGetRefs(d, X("nobody")) == 0);
    xmlFreeRefTable(d->refs);
    d->refs = 0;
    say("  none at all: %d", xmlGetRefs(d, X("one")) == 0);
    xmlFreeIDTable(d->ids);
    d->ids = 0;
    say("  no identifiers: %d", xmlGetID(d, X("one")) == 0);
    xmlFreeDoc(d);
}

// ---- tables

static void count(void* entry, void* n, const xmlChar* name) {
    if (entry && xmlStrEqual(((xmlNodePtr)entry)->name, name)) ++*(int*)n;
}
static void tables(void) {
    // One of each, for a table has no order.
    xmlDocPtr d = parse("<!DOCTYPE a [<!ELEMENT a (b)*><!ATTLIST a k CDATA 'v'><!NOTATION g SYSTEM 'g'>]><a/>");
    xmlBufferPtr b = xmlBufferCreate();
    xmlDumpElementTable(b, d->intSubset->elements);
    xmlDumpAttributeTable(b, d->intSubset->attributes);
    xmlDumpNotationTable(b, d->intSubset->notations);
    text("the tables", xmlBufferContent(b));
    xmlBufferEmpty(b);
    xmlElementTablePtr elements = xmlCopyElementTable(d->intSubset->elements);
    xmlAttributeTablePtr attributes = xmlCopyAttributeTable(d->intSubset->attributes);
    xmlNotationTablePtr notations = xmlCopyNotationTable(d->intSubset->notations);
    say("copied: %d %d %d", xmlHashSize((xmlHashTablePtr)elements), xmlHashSize((xmlHashTablePtr)attributes), xmlHashSize((xmlHashTablePtr)notations));
    int n = 0;
    xmlHashScan((xmlHashTablePtr)elements, count, &n);
    say("  %d by its name", n);
    xmlDumpElementDecl(b, xmlHashLookup((xmlHashTablePtr)elements, X("a")));
    xmlDumpAttributeDecl(b, xmlGetDtdAttrDesc(d->intSubset, X("a"), X("k")));
    xmlDumpNotationDecl(b, xmlHashLookup((xmlHashTablePtr)notations, X("g")));
    xmlNotation mine = {X("mine"), X("-//M"), 0};
    xmlDumpNotationDecl(b, &mine);
    text("  written", xmlBufferContent(b));
    xmlFreeElementTable(elements);
    xmlFreeAttributeTable(attributes);
    xmlFreeNotationTable(notations);
    xmlBufferFree(b);
    dump("the document still", d);
    xmlFreeDoc(d);
}

void validity(void) {
    say("== validity");
    whole();
    streamed();
    models();
    values();
    marks();
    tables();
}
