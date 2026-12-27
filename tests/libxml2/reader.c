#include "guest.h"

static const char kText[] =
    "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<!DOCTYPE a [<!ENTITY e \"ent\">]>\n"
    "<a xmlns=\"urn:a\" xmlns:p=\"urn:p\" p:x=\"1\" y=\"2 &amp; 3\" xml:lang=\"en\">\n <b>text &e;</b><c/><!--n--><?t d?><![CDATA[<x>]]>\n"
    " <p:d><e>deep</e></p:d></a>";

static int more(void* context, char* to, int room) {
    const char** at = context;
    int n = (int)strlen(*at);
    if (n > 11) n = 11;
    if (n > room) n = room;
    memcpy(to, *at, (size_t)n);
    *at += n;
    return n;
}
static int done(void* context) {
    say("closed");
    return 0;
}

static void node(xmlTextReaderPtr r) {
    say("type %d depth %d empty %d value %d attributes %d %d, state %d, line %d", xmlTextReaderNodeType(r), xmlTextReaderDepth(r),
        xmlTextReaderIsEmptyElement(r), xmlTextReaderHasValue(r), xmlTextReaderHasAttributes(r), xmlTextReaderAttributeCount(r),
        xmlTextReaderReadState(r), xmlTextReaderGetParserLineNumber(r));
    text("  name", xmlTextReaderConstName(r));
    text("  local", xmlTextReaderConstLocalName(r));
    text("  prefix", xmlTextReaderConstPrefix(r));
    text("  uri", xmlTextReaderConstNamespaceUri(r));
    text("  value", xmlTextReaderConstValue(r));
    text("  lang", xmlTextReaderConstXmlLang(r));
}

static void errors(void* context, const char* message, xmlParserSeverities severity, xmlTextReaderLocatorPtr l) {
    say("%s: severity %d, line %d", (const char*)context, severity, xmlTextReaderLocatorLineNumber(l));
    text("  message", message);
    owned("  base", xmlTextReaderLocatorBaseURI(l));
}
static void structured(void* context, xmlErrorPtr e) { error((const char*)context, e); }

static void through(void) {
    xmlTextReaderPtr r = xmlReaderForMemory(kText, sizeof kText - 1, "http://example.com/r.xml", 0, 0);
    int rc;
    while ((rc = xmlTextReaderRead(r)) == 1) {
        node(r);
        if (xmlTextReaderNodeType(r) != XML_READER_TYPE_ELEMENT) continue;
        for (rc = xmlTextReaderMoveToFirstAttribute(r); rc == 1; rc = xmlTextReaderMoveToNextAttribute(r)) {
            say("  @%s = %s, a namespace %d, default %d", xmlTextReaderConstName(r), xmlTextReaderConstValue(r),
                xmlTextReaderIsNamespaceDecl(r), xmlTextReaderIsDefault(r));
            while (xmlTextReaderReadAttributeValue(r) == 1) text("   part", xmlTextReaderConstValue(r));
        }
        say("  MoveToElement %d", xmlTextReaderMoveToElement(r));
        owned("  y", xmlTextReaderGetAttribute(r, X("y")));
        owned("  p:x", xmlTextReaderGetAttributeNs(r, X("x"), X("urn:p")));
        owned("  number 1", xmlTextReaderGetAttributeNo(r, 1));
        owned("  p is", xmlTextReaderLookupNamespace(r, X("p")));
    }
    say("the end: %d, version %s, encoding %s, standalone %d, consumed all %d", rc, xmlTextReaderConstXmlVersion(r),
        xmlTextReaderConstEncoding(r), xmlTextReaderStandalone(r), xmlTextReaderByteConsumed(r) == (long)sizeof kText - 1);
    text("base", xmlTextReaderConstBaseUri(r));
    say("Close %d", xmlTextReaderClose(r));
    xmlFreeTextReader(r);
}

static void whole_parts(void) {
    xmlTextReaderPtr r = xmlReaderForDoc(X(kText), 0, 0, XML_PARSE_NOENT);
    say("SetParserProp %d, Get %d", xmlTextReaderSetParserProp(r, XML_PARSER_SUBST_ENTITIES, 1), xmlTextReaderGetParserProp(r, XML_PARSER_SUBST_ENTITIES));
    while (xmlTextReaderRead(r) == 1) {
        const xmlChar* name = xmlTextReaderConstLocalName(r);
        if (xmlTextReaderNodeType(r) != XML_READER_TYPE_ELEMENT) continue;
        if (!xmlStrcmp(name, X("b"))) {
            owned("ReadInnerXml", xmlTextReaderReadInnerXml(r));
            owned("ReadOuterXml", xmlTextReaderReadOuterXml(r));
            owned("ReadString", xmlTextReaderReadString(r));
            owned("Name", xmlTextReaderName(r));
            owned("LocalName", xmlTextReaderLocalName(r));
            owned("NamespaceUri", xmlTextReaderNamespaceUri(r));
            owned("Value of an element", xmlTextReaderValue(r));
            say("Next %d", xmlTextReaderNext(r));
            node(r);
        } else if (!xmlStrcmp(name, X("d"))) {
            xmlNodePtr n = xmlTextReaderExpand(r);
            walk("Expand", n);
            owned("...its text", xmlNodeGetContent(n));
            xmlNodePtr copy = xmlCopyNode(n, 1);
            xmlTextReaderNext(r);
            walk("...a copy outlives it", copy);
            xmlFreeNode(copy);
        }
    }
    xmlFreeTextReader(r);
}

static void its_nodes(void) {
    const char* at = kText;
    xmlTextReaderPtr r = xmlReaderForIO(more, done, &at, "io.xml", 0, 0);
    xmlDocPtr d = 0;
    while (xmlTextReaderRead(r) == 1) {
        xmlNodePtr n = xmlTextReaderCurrentNode(r);
        if (!d) d = xmlTextReaderCurrentDoc(r);
        if (n) say("current node: %d %s, of the document %d", n->type, n->name ? (const char*)n->name : "null", n->doc == d);
        // The way down to it is there; what comes next is not yet.
        for (xmlNodePtr up = n ? n->parent : 0; up && up->type == XML_ELEMENT_NODE; up = up->parent) say("  in %s", up->name);
    }
    xmlFreeTextReader(r);
    say("the document is the program's: %d", d != 0);
    if (d) {
        say("its version %s", d->version);
        xmlFreeDoc(d);
    }
}

static void broken(void) {
    static const char kBroken[] = "<a>\n<b>x</c>\n</a>";
    xmlTextReaderPtr r = xmlReaderForMemory(kBroken, sizeof kBroken - 1, "broken.xml", 0, 0);
    xmlTextReaderSetErrorHandler(r, errors, (void*)"the reader's error");
    while (xmlTextReaderRead(r) == 1) say("read %s", xmlTextReaderConstName(r));
    say("Read %d, state %d", xmlTextReaderRead(r), xmlTextReaderReadState(r));
    say("ReaderNewMemory %d", xmlReaderNewMemory(r, kBroken, sizeof kBroken - 1, 0, 0, 0));
    xmlTextReaderSetStructuredErrorHandler(r, structured, (void*)"structured");
    while (xmlTextReaderRead(r) == 1) say("read %s", xmlTextReaderConstName(r));
    say("ReaderNewDoc %d", xmlReaderNewDoc(r, X("<ok/>"), 0, 0, 0));
    say("Read %d %s", xmlTextReaderRead(r), xmlTextReaderConstName(r));
    xmlFreeTextReader(r);
    xmlSetStructuredErrorFunc((void*)"by nobody", structured);
    r = xmlReaderForMemory(kBroken, sizeof kBroken - 1, 0, 0, XML_PARSE_NOERROR);
    while (xmlTextReaderRead(r) == 1) {}
    xmlFreeTextReader(r);
    xmlSetStructuredErrorFunc(0, 0);
    say("a file that is not there: %d", xmlReaderForFile(file("none.xml"), 0, XML_PARSE_NOWARNING) == 0);
    r = xmlReaderForFile(file("in.xml"), 0, 0);
    say("ReaderForFile %d", r != 0);
    if (r) {
        while (xmlTextReaderRead(r) == 1) say("read %s", xmlTextReaderConstName(r));
        xmlFreeTextReader(r);
    }
}

void reader(void) {
    through();
    whole_parts();
    its_nodes();
    broken();
}
