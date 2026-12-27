#include "guest.h"

static int asked;  // what a handler hands back, where one asks

static void start_document(void* c) { say("startDocument %s", (const char*)c); }
static void end_document(void* c) { say("endDocument %s", (const char*)c); }
static void start_element(void* c, const xmlChar* name, const xmlChar** atts) {
    say("startElement %s", name);
    // In HTML an attribute may have no value, and the list goes on after it.
    for (int i = 0; atts && atts[i]; i += 2) text((const char*)atts[i], atts[i + 1]);
}
static void end_element(void* c, const xmlChar* name) { say("endElement %s", name); }
static void start_element_ns(void* c, const xmlChar* local, const xmlChar* prefix, const xmlChar* uri, int declared,
                             const xmlChar** namespaces, int n, int defaulted, const xmlChar** attributes) {
    say("startElementNs %s %s %s, %d, %d, %d", local, prefix ? (const char*)prefix : "null", uri ? (const char*)uri : "null", declared,
        n, defaulted);
    for (int i = 0; i < declared; ++i)
        say("  xmlns %s %s", namespaces[2 * i] ? (const char*)namespaces[2 * i] : "null", namespaces[2 * i + 1]);
    for (int i = 0; i < n; ++i) {
        const xmlChar** a = attributes + 5 * i;
        say("  %s %s %s", a[0], a[1] ? (const char*)a[1] : "null", a[2] ? (const char*)a[2] : "null");
        bytes("  value", a[3], (int)(a[4] - a[3]));
    }
}
static void end_element_ns(void* c, const xmlChar* local, const xmlChar* prefix, const xmlChar* uri) {
    say("endElementNs %s %s %s", local, prefix ? (const char*)prefix : "null", uri ? (const char*)uri : "null");
}
static void characters(void* c, const xmlChar* s, int n) { bytes("characters", s, n); }
static void cdata(void* c, const xmlChar* s, int n) { bytes("cdata", s, n); }
static void blanks(void* c, const xmlChar* s, int n) { bytes("ignorableWhitespace", s, n); }
static void comment(void* c, const xmlChar* s) { text("comment", s); }
static void instruction(void* c, const xmlChar* target, const xmlChar* data) {
    say("processingInstruction %s", target);
    text("  data", data);
}
static void reference(void* c, const xmlChar* name) { say("reference %s", name); }
static void subset(void* c, const xmlChar* name, const xmlChar* external, const xmlChar* system) {
    say("internalSubset %s %s %s", name, external ? (const char*)external : "null", system ? (const char*)system : "null");
}
static void entity_declared(void* c, const xmlChar* name, int type, const xmlChar* external, const xmlChar* system, xmlChar* content) {
    say("entityDecl %s %d %s", name, type, system ? (const char*)system : "null");
    text("  content", content);
}
static void attribute_declared(void* c, const xmlChar* element, const xmlChar* name, int type, int def, const xmlChar* value,
                               xmlEnumerationPtr tree) {
    say("attributeDecl %s %s %d %d %s", element, name, type, def, value ? (const char*)value : "null");
    for (xmlEnumerationPtr e = tree; e; e = e->next) say("  %s", e->name);
    xmlFreeEnumeration(tree);
}
static void element_declared(void* c, const xmlChar* name, int type, xmlElementContentPtr content) {
    say("elementDecl %s %d, %d", name, type, content ? (int)content->type : -1);
}
static void notation(void* c, const xmlChar* name, const xmlChar* external, const xmlChar* system) {
    say("notationDecl %s %s", name, system ? (const char*)system : "null");
}
static xmlEntityPtr get_entity(void* c, const xmlChar* name) {
    static xmlEntity e;
    say("getEntity %s", name);
    if (xmlStrcmp(name, X("mine"))) return 0;
    ++asked;
    memset(&e, 0, sizeof e);
    e.type = XML_ENTITY_DECL;
    e.name = X("mine");
    e.orig = e.content = (xmlChar*)X("of the program's");
    e.length = 16;
    e.etype = XML_INTERNAL_PREDEFINED_ENTITY;
    return &e;
}
static void message(void* c, const char* format, ...) {
    va_list ap;
    char line[400];
    va_start(ap, format);
    vsnprintf(line, sizeof line, format, ap);
    va_end(ap);
    text("message", line);
}
static void structured(void* c, xmlErrorPtr e) { error("structured", e); }
static void locator(void* c, xmlSAXLocatorPtr l) { say("setDocumentLocator %d", l != 0); }

static const char kText[] =
    "<?xml version='1.0'?>\n<!DOCTYPE a [<!ENTITY e 'value'><!ELEMENT a ANY><!ATTLIST a k (x|y) 'x'><!NOTATION n SYSTEM 'n'>]>\n"
    "<a xmlns='urn:a' xmlns:p='urn:p' p:one='1' two='a&amp;b'><!-- c --><?t d?>one &e; &lt; <p:b/>\n<![CDATA[<raw>]]></a>";

static xmlSAXHandler plain(void) {
    xmlSAXHandler h;
    memset(&h, 0, sizeof h);
    h.startDocument = start_document;
    h.endDocument = end_document;
    h.startElement = start_element;
    h.endElement = end_element;
    h.characters = characters;
    h.cdataBlock = cdata;
    h.comment = comment;
    h.processingInstruction = instruction;
    h.reference = reference;
    h.internalSubset = subset;
    h.entityDecl = entity_declared;
    h.attributeDecl = attribute_declared;
    h.elementDecl = element_declared;
    h.notationDecl = notation;
    h.warning = message;
    h.error = message;
    h.fatalError = message;
    h.setDocumentLocator = locator;
    return h;
}

// A handler that lets libxml2 build the tree and looks at each element.
static startElementNsSAX2Func built_by;
static void looking_on(void* c, const xmlChar* local, const xmlChar* prefix, const xmlChar* uri, int declared,
                       const xmlChar** namespaces, int n, int defaulted, const xmlChar** attributes) {
    built_by(c, local, prefix, uri, declared, namespaces, n, defaulted, attributes);
    xmlParserCtxtPtr p = c;
    say("built %s: depth %d, parent %s, line %d", p->node->name, p->nodeNr,
        p->node->parent && p->node->parent->type == XML_ELEMENT_NODE ? (const char*)p->node->parent->name : "none", xmlSAX2GetLineNumber(p));
    p->node->_private = (void*)0x77;
    xmlSetProp(p->node, X("seen"), X("yes"));
}

void sax(void) {
    xmlSAXHandler h = plain();
    say("SAXUserParseMemory %d", xmlSAXUserParseMemory(&h, (void*)"user", kText, sizeof kText - 1));
    h.initialized = XML_SAX2_MAGIC;
    h.startElementNs = start_element_ns;
    h.endElementNs = end_element_ns;
    say("...and with SAX2's: %d", xmlSAXUserParseMemory(&h, (void*)"user", kText, sizeof kText - 1));
    say("a broken document: %d", xmlSAXUserParseMemory(&h, (void*)"user", "<a>&none;<b></a>", 16));
    h.serror = structured;
    say("...to serror: %d", xmlSAXUserParseMemory(&h, (void*)"user", "<a>&none;<b></a>", 16));
    h = plain();
    h.getEntity = get_entity;
    say("getEntity: %d", xmlSAXUserParseMemory(&h, (void*)"user", "<a x='&mine;'>&mine;</a>", 24));
    // The same, pushed, with a table that is gone before the first chunk.
    h = plain();
    h.initialized = XML_SAX2_MAGIC;
    h.startElementNs = start_element_ns;
    h.endElementNs = end_element_ns;
    xmlParserCtxtPtr c = xmlCreatePushParserCtxt(&h, (void*)"pushed", 0, 0, 0);
    memset(&h, 0, sizeof h);
    for (unsigned i = 0; i < sizeof kText - 1; i += 50)
        xmlParseChunk(c, kText + i, sizeof kText - 1 - i < 50 ? (int)(sizeof kText - 1 - i) : 50, 0);
    say("pushed: %d, wellFormed %d", xmlParseChunk(c, 0, 0, 1), c->wellFormed);
    if (c->myDoc) xmlFreeDoc(c->myDoc);
    xmlFreeParserCtxt(c);
    // HTML.
    htmlSAXHandler s = plain();
    c = htmlCreatePushParserCtxt(&s, (void*)"html", 0, 0, 0, XML_CHAR_ENCODING_UTF8);
    static const char kPage[] = "<html><body><input type=checkbox checked name='n'><p>a &amp; b<br></body></html>";
    htmlParseChunk(c, kPage, sizeof kPage - 1, 0);
    htmlParseChunk(c, 0, 0, 1);
    htmlFreeParserCtxt(c);
    // The default handler, asked for, with one of its functions replaced.
    memset(&h, 0, sizeof h);
    xmlSAXVersion(&h, 2);
    say("SAXVersion: initialized %x, startElementNs is xmlSAX2StartElementNs %d, startElement %d", h.initialized,
        h.startElementNs == xmlSAX2StartElementNs, h.startElement != 0);
    built_by = h.startElementNs;
    h.startElementNs = looking_on;
    c = xmlCreateMemoryParserCtxt("<a><b x='1'/>\n<c/></a>", 22);
    *c->sax = h;
    xmlParseDocument(c);
    walk("a tree built through a handler", c->myDoc);
    say("_private %p", xmlDocGetRootElement(c->myDoc)->_private);
    xmlFreeDoc(c->myDoc);
    c->myDoc = 0;
    xmlFreeParserCtxt(c);
    say("the default's: %d %d", xmlDefaultSAXHandler.startElement != 0, xmlDefaultSAXHandler.characters == xmlSAX2Characters);
    h = plain();
    xmlDocPtr d = xmlSAXParseMemory(0, "<a><b/></a>", 11, 0);
    dump("SAXParseMemory with no handler", d);
    xmlFreeDoc(d);
}
