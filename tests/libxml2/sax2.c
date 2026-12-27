#include "guest.h"

// A program's handlers that do something of their own and then what libxml2
// would have done: every one of xmlSAX2...'s functions, called by the guest.
static const xmlSAXLocator* where;

static const char* or_null(const xmlChar* s) { return s ? (const char*)s : "null"; }

static void subset(void* c, const xmlChar* name, const xmlChar* external, const xmlChar* system) {
    say("internalSubset %s %s %s", name, or_null(external), or_null(system));
    xmlSAX2InternalSubset(c, name, external, system);
}
static void external_subset(void* c, const xmlChar* name, const xmlChar* external, const xmlChar* system) {
    say("externalSubset %s", name);
    xmlSAX2ExternalSubset(c, name, external, system);
}
static int standalone(void* c) {
    const int n = xmlSAX2IsStandalone(c);
    say("isStandalone %d", n);
    return n;
}
static int has_internal(void* c) {
    const int n = xmlSAX2HasInternalSubset(c);
    say("hasInternalSubset %d", n);
    return n;
}
static int has_external(void* c) {
    const int n = xmlSAX2HasExternalSubset(c);
    say("hasExternalSubset %d", n);
    return n;
}
static xmlParserInputPtr resolve(void* c, const xmlChar* external, const xmlChar* system) {
    say("resolveEntity %s", or_null(external));
    return xmlSAX2ResolveEntity(c, external, system);
}
static xmlEntityPtr entity(void* c, const xmlChar* name) {
    const xmlEntityPtr e = xmlSAX2GetEntity(c, name);
    say("getEntity %s: %s", name, e ? or_null(e->content) : "none");
    return e;
}
static xmlEntityPtr parameter_entity(void* c, const xmlChar* name) {
    const xmlEntityPtr e = xmlSAX2GetParameterEntity(c, name);
    say("getParameterEntity %s: %s", name, e ? or_null(e->content) : "none");
    return e;
}
static void entity_declared(void* c, const xmlChar* name, int type, const xmlChar* external, const xmlChar* system, xmlChar* content) {
    say("entityDecl %s %d", name, type);
    xmlSAX2EntityDecl(c, name, type, external, system, content);
}
static void attribute_declared(void* c, const xmlChar* element, const xmlChar* name, int type, int def, const xmlChar* value,
                               xmlEnumerationPtr tree) {
    say("attributeDecl %s %s, first of its values %s", element, name, tree ? or_null(tree->name) : "none");
    xmlSAX2AttributeDecl(c, element, name, type, def, value, tree);
}
static void element_declared(void* c, const xmlChar* name, int type, xmlElementContentPtr content) {
    say("elementDecl %s", name);
    xmlSAX2ElementDecl(c, name, type, content);
}
static void notation(void* c, const xmlChar* name, const xmlChar* external, const xmlChar* system) {
    say("notationDecl %s", name);
    xmlSAX2NotationDecl(c, name, external, system);
}
static void unparsed(void* c, const xmlChar* name, const xmlChar* external, const xmlChar* system, const xmlChar* notation) {
    say("unparsedEntityDecl %s %s", name, notation);
    xmlSAX2UnparsedEntityDecl(c, name, external, system, notation);
}
static void located(void* c, xmlSAXLocatorPtr l) {
    where = l;
    xmlSAX2SetDocumentLocator(c, l);
}
static void started(void* c) {
    xmlSAX2StartDocument(c);
    say("startDocument: a document %d", ((xmlParserCtxtPtr)c)->myDoc != 0);
}
static void ended(void* c) {
    say("endDocument");
    xmlSAX2EndDocument(c);
}
static void element(void* c, const xmlChar* name, const xmlChar** atts) {
    xmlSAX2StartElement(c, name, atts);
    say("startElement %s: at %d, by the locator %d, column %d, ids %s %s", name, xmlSAX2GetLineNumber(c),
        where ? where->getLineNumber(c) : -1, xmlSAX2GetColumnNumber(c), or_null(xmlSAX2GetPublicId(c)),
        xmlSAX2GetSystemId(c) ? "a system one" : "null");
}
static void element_ended(void* c, const xmlChar* name) {
    say("endElement %s of %s", name, ((xmlParserCtxtPtr)c)->node->name);
    xmlSAX2EndElement(c, name);
}
static void element_ns(void* c, const xmlChar* local, const xmlChar* prefix, const xmlChar* uri, int declared,
                       const xmlChar** namespaces, int n, int defaulted, const xmlChar** attributes) {
    xmlSAX2StartElementNs(c, local, prefix, uri, declared, namespaces, n, defaulted, attributes);
    say("startElementNs %s, now %s", local, ((xmlParserCtxtPtr)c)->node->name);
}
static void element_ns_ended(void* c, const xmlChar* local, const xmlChar* prefix, const xmlChar* uri) {
    xmlSAX2EndElementNs(c, local, prefix, uri);
    const xmlNodePtr n = ((xmlParserCtxtPtr)c)->node;
    say("endElementNs %s, back in %s", local, n ? or_null(n->name) : "none");
}
static void reference(void* c, const xmlChar* name) {
    say("reference %s", name);
    xmlSAX2Reference(c, name);
}
static void characters(void* c, const xmlChar* s, int n) {
    bytes("characters", s, n);
    // Louder, in the tree and nowhere else.
    xmlChar loud[64];
    if (n > 63) n = 63;
    for (int i = 0; i < n; ++i) loud[i] = s[i] >= 'a' && s[i] <= 'z' ? s[i] - 32 : s[i];
    xmlSAX2Characters(c, loud, n);
}
static void blanks(void* c, const xmlChar* s, int n) {
    bytes("ignorableWhitespace", s, n);
    xmlSAX2IgnorableWhitespace(c, s, n);
}
static void instruction(void* c, const xmlChar* target, const xmlChar* data) {
    say("processingInstruction %s", target);
    xmlSAX2ProcessingInstruction(c, target, data);
}
static void comment(void* c, const xmlChar* s) {
    text("comment", s);
    xmlSAX2Comment(c, s);
}
static void cdata(void* c, const xmlChar* s, int n) {
    bytes("cdata", s, n);
    xmlSAX2CDataBlock(c, s, n);
}

static const char kText[] =
    "<?xml version='1.0' standalone='yes'?>\n<!DOCTYPE a [<!ENTITY e 'value'><!ENTITY % q ''>%q;<!ELEMENT a ANY>"
    "<!ATTLIST a k (x|y) 'x'><!NOTATION n SYSTEM 'n'><!ENTITY pic SYSTEM 'pic.gif' NDATA n>]>\n"
    "<a xmlns='urn:a' xmlns:p='urn:p' p:one='1' two='a&amp;b'><!-- c --><?t d?>one &e; <p:b/>\n<![CDATA[<raw>]]></a>";

static xmlSAXHandler wrapped(void) {
    xmlSAXHandler h;
    memset(&h, 0, sizeof h);
    h.internalSubset = subset;
    h.isStandalone = standalone;
    h.hasInternalSubset = has_internal;
    h.hasExternalSubset = has_external;
    h.resolveEntity = resolve;
    h.getEntity = entity;
    h.entityDecl = entity_declared;
    h.notationDecl = notation;
    h.attributeDecl = attribute_declared;
    h.elementDecl = element_declared;
    h.unparsedEntityDecl = unparsed;
    h.setDocumentLocator = located;
    h.startDocument = started;
    h.endDocument = ended;
    h.startElement = element;
    h.endElement = element_ended;
    h.reference = reference;
    h.characters = characters;
    h.ignorableWhitespace = blanks;
    h.processingInstruction = instruction;
    h.comment = comment;
    h.cdataBlock = cdata;
    h.getParameterEntity = parameter_entity;
    h.externalSubset = external_subset;
    return h;
}

static void tables(void) {
    xmlSAXHandler h;
    memset(&h, 0, sizeof h);
    xmlSAX2InitDefaultSAXHandler(&h, 0);
    say("InitDefaultSAXHandler: getEntity is xmlSAX2GetEntity %d, startElementNs %d, warning %d, initialized %x",
        h.getEntity == xmlSAX2GetEntity, h.startElementNs == xmlSAX2StartElementNs, h.warning != 0, h.initialized);
    memset(&h, 0, sizeof h);
    xmlSAX2InitHtmlDefaultSAXHandler(&h);
    say("InitHtmlDefaultSAXHandler: startElement is xmlSAX2StartElement %d, getEntity %d, cdataBlock %d, initialized %x",
        h.startElement == xmlSAX2StartElement, h.getEntity == xmlSAX2GetEntity, h.cdataBlock != 0, h.initialized);
    say("SAXDefaultVersion %d, then %d", xmlSAXDefaultVersion(2), xmlSAXDefaultVersion(0));
    xmlDefaultSAXHandlerInit();
    htmlDefaultSAXHandlerInit();
}

static void own_context(void* c, const xmlChar* name, const xmlChar** atts) {
    say("startElement %s, _private %s", name, (const char*)((xmlParserCtxtPtr)c)->_private);
    xmlSAX2StartElement(c, name, atts);
}

static void whose(void* c, const xmlChar* name, const xmlChar** atts) { say("startElement %s, handed something %d", name, c != 0); }

static void ways_in(void) {
    xmlSAXHandler h;
    memset(&h, 0, sizeof h);
    h.startElement = whose;
    xmlDocPtr d = xmlSAXParseDoc(&h, X("<a><b>one</b></a>"), 0);
    walk("SAXParseDoc", d);
    xmlFreeDoc(d);
    d = xmlSAXParseDoc(0, X("<a><b>one</b></a>"), 0);
    walk("SAXParseDoc with no handler", d);
    xmlFreeDoc(d);
    h = wrapped();
    d = xmlSAXParseFile(&h, file("in.xml"), 0);
    walk("SAXParseFile", d);
    xmlFreeDoc(d);
    d = xmlSAXParseMemory(&h, "<a><b></a>", 10, 1);
    walk("SAXParseMemory, recovering", d);
    xmlFreeDoc(d);
    h.startElement = own_context;
    h.warning = h.error = h.fatalError = 0;
    d = xmlSAXParseMemoryWithData(&h, "<a/>", 4, 0, (void*)"the program's");
    xmlFreeDoc(d);
    d = xmlSAXParseFileWithData(&h, file("in.xml"), 0, (void*)"the program's");
    xmlFreeDoc(d);
    h = wrapped();
    h.setDocumentLocator = 0;
    h.characters = 0;
    say("SAXUserParseFile %d", xmlSAXUserParseFile(&h, 0, file("in.xml")));
    say("...of none %d", xmlSAXUserParseFile(&h, 0, file("none.xml")));
    htmlDocPtr page = htmlSAXParseDoc((xmlChar*)X("<p class=c>one<br>two"), 0, 0, 0);
    walk("htmlSAXParseDoc", page);
    xmlFreeDoc(page);
    page = htmlSAXParseFile(file("in.html"), 0, 0, 0);
    walk("htmlSAXParseFile", xmlDocGetRootElement(page));
    xmlFreeDoc(page);
}

static void of_a_context(void) {
    xmlParserCtxtPtr c = xmlCreateDocParserCtxt(X("<!DOCTYPE a [<!ENTITY e 'v'>]><a>x</a>"));
    xmlParseDocument(c);
    c->instate = XML_PARSER_CONTENT;  // at the end of a document it decodes nothing
    owned("StringDecodeEntities", xmlStringDecodeEntities(c, X("a &e; &amp; &#65;"), XML_SUBSTITUTE_REF, 0, 0, 0));
    owned("StringLenDecodeEntities", xmlStringLenDecodeEntities(c, X("&e;&e;"), 3, XML_SUBSTITUTE_REF, 0, 0, 0));
    owned("...up to a character", xmlStringDecodeEntities(c, X("one;two"), XML_SUBSTITUTE_REF, ';', 0, 0));
    say("ByteConsumed %ld", xmlByteConsumed(c));
    xmlFreeDoc(c->myDoc);
    c->myDoc = 0;
    xmlClearParserCtxt(c);
    say("ClearParserCtxt: nodeNr %d, wellFormed %d", c->nodeNr, c->wellFormed);
    xmlFreeParserCtxt(c);
    static const char kLatin[] = "<a>caf\xe9</a>";
    c = xmlCreateMemoryParserCtxt(kLatin, sizeof kLatin - 1);
    say("SwitchEncoding %d", xmlSwitchEncoding(c, XML_CHAR_ENCODING_8859_1));
    xmlParseDocument(c);
    walk("...", c->myDoc);
    xmlFreeDoc(c->myDoc);
    xmlFreeParserCtxt(c);
    c = xmlCreateMemoryParserCtxt(kLatin, sizeof kLatin - 1);
    say("SwitchToEncoding %d", xmlSwitchToEncoding(c, xmlFindCharEncodingHandler("windows-1252")));
    xmlParseDocument(c);
    walk("...", c->myDoc);
    xmlFreeDoc(c->myDoc);
    xmlFreeParserCtxt(c);
}

void sax2(void) {
    tables();
    // SAX1's, then with SAX2's two.
    for (int second = 0; second < 2; ++second) {
        xmlSAXHandler h = wrapped();
        if (second) {
            h.initialized = XML_SAX2_MAGIC;
            h.startElementNs = element_ns;
            h.endElementNs = element_ns_ended;
        }
        xmlParserCtxtPtr c = xmlCreateMemoryParserCtxt(kText, sizeof kText - 1);
        memcpy(c->sax, &h, second ? sizeof(xmlSAXHandler) : sizeof(xmlSAXHandlerV1));
        c->sax2 = second;
        say("ParseDocument %d", xmlParseDocument(c));
        walk(second ? "built by hand with SAX2's" : "built by hand", c->myDoc);
        dump("...", c->myDoc);
        xmlFreeDoc(c->myDoc);
        c->myDoc = 0;
        xmlFreeParserCtxt(c);
    }
    ways_in();
    of_a_context();
}
