#include "guest.h"

#ifndef UNFREED
#define UNFREED 1
#endif

// One of everything libxml2 has to be told to free, never freed: what an app
// leaves when it is closed. The launcher runs the next one in the same
// process, so the host's side of all of it has to go with the session, and
// none of these callbacks may be entered once it is over -- which is why they
// speak through printf, the log, and not the transcript.

static int more(void* context, char* to, int room) {
    const char** at = context;
    const int n = (int)strlen(*at) < room ? (int)strlen(*at) : room;
    memcpy(to, *at, (size_t)n);
    *at += n;
    return n;
}
static int take(void* context, const char* from, int n) {
    printf("%s was written to", (const char*)context);
    return n;
}
static int done(void* context) {
    printf("a callback of an unfreed %s was entered", context ? "thing" : "nothing");
    return 0;
}

static const char kText[] =
    "<!DOCTYPE a [<!ENTITY e \"ent <i>ity</i>\"><!ELEMENT a ANY><!ATTLIST a id ID #IMPLIED z CDATA 'given'>"
    "<!NOTATION n SYSTEM 'n'>]>\n"
    "<a id=\"one\" xmlns=\"urn:a\" xmlns:p=\"urn:p\">short<b p:x=\"2\">a text that is much too long to be kept in the node"
    "</b>&e;<!--comment--><?pi data?><![CDATA[section]]></a>";

static void trees_left(void) {
    parse(kText);
    xmlReadMemory(kText, sizeof kText - 1, 0, 0, XML_PARSE_NOENT | XML_PARSE_DTDATTR);
    htmlReadMemory("<p>one<p>two<br>", 16, 0, 0, HTML_PARSE_NOERROR);
    xmlDocPtr d = parse("<a><b/><c><d/></c></a>");
    xmlNodePtr a = xmlDocGetRootElement(d), b = a->children, c = b->next;
    // By calls and by hand: a node of no document, one taken out of its tree,
    // one whose name and namespace were written into it.
    xmlNewText(X("a text of no document's"));
    xmlNodePtr n = xmlNewNode(0, X("alone"));
    xmlNewProp(n, X("k"), X("v"));
    xmlNewNs(n, X("urn:q"), X("q"));
    n->content = 0;
    xmlUnlinkNode(c);
    b->name = xmlStrdup(X("renamed"));
    b->ns = xmlNewNs(a, X("urn:late"), 0);
    // Two parents that both say the same child is theirs: libxml2 would free
    // it twice, and a device never got that far.
    xmlNodePtr twice = xmlNewNode(0, X("twice"));
    twice->children = twice->last = b;
    xmlUnsetProp(twice, X("nothing"));
    // A copy that shares nothing, and one of a part.
    xmlCopyDoc(d, 1);
    xmlDocCopyNode(c, d, 1);
    say("the trees are left");
}

static void parsers_left(void) {
    static xmlSAXHandler none;
    xmlParserCtxtPtr p = xmlCreatePushParserCtxt(0, 0, kText, 4, 0);
    xmlParseChunk(p, kText + 4, 200, 0);
    say("a document under way: %d", p->myDoc != 0);
    xmlParserCtxtPtr mine = xmlCreatePushParserCtxt(&none, (void*)"mine", kText, 4, 0);
    xmlParseChunk(mine, kText + 4, 200, 0);
    xmlNewParserCtxt();
    xmlParserCtxtPtr m = xmlCreateMemoryParserCtxt(kText, sizeof kText - 1);
    xmlParseDocument(m);
    htmlParserCtxtPtr h = htmlCreatePushParserCtxt(0, 0, "<p>half a", 9, 0, XML_CHAR_ENCODING_UTF8);
    htmlParseChunk(h, " page", 5, 0);
    static const char* at = kText;
    xmlTextReaderPtr r = xmlReaderForIO(more, done, &at, 0, 0, 0);
    xmlTextReaderRead(r);
    xmlTextReaderRead(r);
    xmlTextReaderExpand(r);
    say("a reader under way: %s", xmlTextReaderConstName(r));
    // Its document was asked for, so it is the program's, and unfreed as well.
    r = xmlReaderForMemory(kText, sizeof kText - 1, 0, 0, 0);
    xmlTextReaderRead(r);
    xmlTextReaderCurrentDoc(r);
}

static void outputs_left(void) {
    xmlOutputBufferPtr o = xmlOutputBufferCreateIO(take, done, (void*)"an unfreed output", 0);
    xmlOutputBufferWriteString(o, "kept until it is flushed");
    xmlTextWriterPtr w = xmlNewTextWriter(xmlOutputBufferCreateIO(take, done, (void*)"an unfreed writer", 0));
    xmlTextWriterStartDocument(w, 0, 0, 0);
    xmlTextWriterStartElement(w, X("open"));
    xmlBufferPtr b = xmlBufferCreate();
    xmlTextWriterStartElement(xmlNewTextWriterMemory(b, 0), X("open"));
    xmlSaveCtxtPtr s = xmlSaveToIO(take, done, (void*)"an unfreed save", 0, 0);
    say("the outputs are left: %d", s != 0);
}

static void questions_left(void) {
    xmlDocPtr d = parse(kText);
    xmlXPathContextPtr x = xmlXPathNewContext(d);
    xmlXPathRegisterNs(x, X("a"), X("urn:a"));
    xmlXPathObjectPtr found = xmlXPathEvalExpression(X("//a:b/@* | //namespace::*"), x);
    say("found %d", found->nodesetval->nodeNr);
    xmlXPathCompile(X("a/b"));
    xmlRegexpCompile(X("[a-z]+"));
    static const char kSchema[] =
        "<xs:schema xmlns:xs=\"http://www.w3.org/2001/XMLSchema\"><xs:element name=\"a\" type=\"xs:int\"/></xs:schema>";
    xmlSchemaParserCtxtPtr p = xmlSchemaNewMemParserCtxt(kSchema, sizeof kSchema - 1);
    xmlSchemaPtr schema = xmlSchemaParse(p);
    say("a schema %d, and what validates by it %d", schema != 0, xmlSchemaNewValidCtxt(schema) != 0);
}

// UNFREED times over: one block of the host's forgotten by the end of the
// session is then that many, which stands out of what else the process
// allocates while it runs.
void unfreed(void) {
    for (int i = 0; i < UNFREED; ++i) {
        trees_left();
        parsers_left();
        outputs_left();
        questions_left();
        parse("<not well formed");
    }
    error("the last error is left too", xmlGetLastError());
}
