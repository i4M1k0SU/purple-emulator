#include "guest.h"

#include <libxml/dict.h>
#include <libxml/hash.h>
#include <libxml/list.h>
#include <libxml/nanoftp.h>
#include <libxml/pattern.h>
#include <libxml/relaxng.h>
#include <libxml/schematron.h>
#include <libxml/threads.h>
#include <libxml/xmlautomata.h>
#include <libxml/xpointer.h>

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
    static const char kStrict[] = "<!DOCTYPE a [<!ELEMENT a (b, c)><!ELEMENT b (d?)><!ELEMENT c EMPTY><!ELEMENT d EMPTY>]><a><b><d/>";
    xmlParserCtxtPtr strict = xmlCreatePushParserCtxt(0, 0, 0, 0, 0);
    xmlCtxtUseOptions(strict, XML_PARSE_DTDVALID);
    xmlParseChunk(strict, kStrict, sizeof kStrict - 1, 0);
    say("two elements open while it validates: %d, %d", strict->nodeNr, strict->vctxt.vstateNr);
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

static void tools_left(void) {
    static int later;
    static int n = 5;
    xmlListPushBack(xmlListCreate(0, 0), &n);
    xmlDictPtr names = xmlDictCreate();
    xmlDictLookup(xmlDictCreateSub(names), X("a name"), -1);
    xmlHashAddEntry(xmlHashCreate(4), X("a key"), &n);
    xmlHashAddEntry2(xmlHashCreateDict(4, names), X("a key"), X("and another"), &n);
    xmlDocPtr d = parse("<!DOCTYPE a [<!ELEMENT a (b, c)><!ELEMENT b EMPTY><!ATTLIST b k CDATA 'v'><!NOTATION n SYSTEM 'n'>"
                        "<!ENTITY e 'text'>]><a><b/><c/></a>");
    xmlDtdPtr t = d->intSubset;
    // The tables of a DTD, copied; an entity that is in one; one in none.
    xmlHashTablePtr copies[] = {xmlCopyEntitiesTable(t->entities), xmlCopyElementTable(t->elements),
                                xmlCopyAttributeTable(t->attributes), xmlCopyNotationTable(t->notations)};
    int held = 0;
    for (int i = 0; i < 4; ++i) held += xmlHashSize(copies[i]);
    xmlEntityPtr loose = xmlNewEntity(0, X("loose"), XML_INTERNAL_GENERAL_ENTITY, 0, 0, X("of no document"));
    say("the tables are left with %d, and an entity: %d", held, loose != 0);

    xmlPatternPtr pattern = xmlPatterncompile(X("a/b"), 0, 0, 0);
    xmlStreamCtxtPtr stream = xmlPatternGetStreamCtxt(pattern);
    say("a pattern under way: %d", xmlStreamPush(stream, X("a"), 0));
    xmlAutomataPtr am = xmlNewAutomata();
    xmlAutomataNewTransition(am, xmlAutomataGetInitState(am), 0, X("one"), 0);
    xmlRegExecCtxtPtr e = xmlRegNewExecCtxt(xmlRegexpCompile(X("ab*")), 0, 0);
    say("an expression under way: %d", xmlRegExecPushString(e, X("a"), 0));

    xmlDOMWrapNewCtxt();
    xmlXIncludeNewContext(d);
    static xmlValidCtxt v;
    memset(&v, 0, sizeof v);
    xmlNodePtr a = xmlDocGetRootElement(d);
    say("a validation under way: %d %d", xmlValidatePushElement(&v, d, a, X("a")),
        xmlValidatePushElement(&v, d, a->children, X("b")));
    // Two given up; the first time, one of them after its document. What it
    // kept of that one is past finding.
    for (int i = 0; i < 2; ++i) {
        xmlDocPtr own = i ? parse("<!DOCTYPE a [<!ELEMENT a (b)>]><a><b/></a>") : d;
        xmlValidCtxtPtr one = xmlNewValidCtxt();
        say("  given up: %d", xmlValidatePushElement(one, own, xmlDocGetRootElement(own), X("a")));
        xmlFreeValidCtxt(one);
        if (i && !later) xmlFreeDoc(own);
    }
    later = 1;
    xmlCreateURI();
    xmlParseURI("http://example.com/a?b#c");
    xmlNewMutex();
    xmlRMutexLock(xmlNewRMutex());
    // There is room for so many encodings, and one alias of a name.
    static int encodings;
    if (encodings++ < 5) xmlNewCharEncodingHandler(encodings & 1 ? "one-of-mine" : "another", 0, 0);
    xmlAddEncodingAlias("ISO-8859-1", "left-as-well");
}

static void grammars_left(void) {
    static const char kGrammar[] = "<element name='a' xmlns='http://relaxng.org/ns/structure/1.0'><text/></element>";
    xmlRelaxNGPtr g = xmlRelaxNGParse(xmlRelaxNGNewMemParserCtxt(kGrammar, sizeof kGrammar - 1));
    xmlDocPtr d = parse("<a>text</a>");
    say("by a grammar: %d", xmlRelaxNGValidateDoc(xmlRelaxNGNewValidCtxt(g), d));
    static const char kRules[] = "<schema xmlns='http://purl.oclc.org/dsdl/schematron'><pattern><rule context='a'>"
                                 "<assert test='b'>there is a b</assert></rule></pattern></schema>";
    xmlSchematronPtr r = xmlSchematronParse(xmlSchematronNewMemParserCtxt(kRules, sizeof kRules - 1));
    say("by rules: %d", xmlSchematronValidateDoc(xmlSchematronNewValidCtxt(r, XML_SCHEMATRON_OUT_QUIET), d));

    xmlSchemaInitTypes();
    xmlSchemaTypePtr number = xmlSchemaGetBuiltInType(XML_SCHEMAS_INT);
    xmlSchemaValPtr one = 0, two = 0;
    xmlSchemaValPredefTypeNode(number, X("1"), &one, 0);
    xmlSchemaValPredefTypeNode(number, X("2"), &two, 0);
    xmlSchemaCopyValue(one);
    say("values, one after another: %d", xmlSchemaValueAppend(one, two));
    xmlSchemaFacetPtr f = xmlSchemaNewFacet();
    f->type = XML_SCHEMA_FACET_MAXINCLUSIVE;
    f->value = X("50");
    say("a facet with a value: %d", xmlSchemaCheckFacet(f, number, 0, 0));

    static const char kSchema[] =
        "<xs:schema xmlns:xs='http://www.w3.org/2001/XMLSchema'><xs:element name='a' type='xs:string'/></xs:schema>";
    xmlSchemaValidCtxtPtr v = xmlSchemaNewValidCtxt(xmlSchemaParse(xmlSchemaNewMemParserCtxt(kSchema, sizeof kSchema - 1)));
    static xmlSAXHandler none;
    none.initialized = XML_SAX2_MAGIC;
    xmlSAXHandlerPtr sax = &none;
    void* data = "mine";
    say("a parser's handlers behind a schema's: %d", xmlSchemaSAXPlug(v, &sax, &data) != 0);
}

static void inputs_left(void) {
    static const char* at = kText;
    xmlAllocParserInputBuffer(XML_CHAR_ENCODING_NONE);
    xmlParserInputBufferPtr b = xmlParserInputBufferCreateIO(more, done, &at, XML_CHAR_ENCODING_NONE);
    say("an input under way: %d", xmlParserInputBufferGrow(b, 16) >= 0);
    xmlParserCtxtPtr c = xmlNewParserCtxt();
    // One no parser took, one that two are in, and one that is a file's.
    xmlNewIOInputStream(c, xmlParserInputBufferCreateMem("<a/>", 4, XML_CHAR_ENCODING_NONE), XML_CHAR_ENCODING_NONE);
    xmlPushInput(c, xmlNewStringInputStream(c, X("<a>")));
    xmlPushInput(c, xmlNewStringInputStream(c, X("<b/>")));
    xmlNewInputFromFile(c, file("left.xml"));
    say("a parser with %d inputs", c->inputNr);
    // A process may have so many files open, and no more.
    static int files;
    if (files++ < 5) xmlOutputBufferCreateFilename(file("left.out"), 0, 0);

    say("a catalogue: %d", xmlACatalogAdd(xmlNewCatalog(0), X("system"), X("a"), X("b")));
    say("a document's: %d", xmlCatalogAddLocal(0, X(file("left.catalog"))) != 0);
    xmlDocPtr d = 0;
    xmlTextWriterPtr w = xmlNewTextWriterDoc(&d, 0);
    xmlTextWriterStartDocument(w, 0, 0, 0);
    xmlTextWriterStartElement(w, X("open"));
    xmlDocPtr to = parse("<a/>");
    xmlTextWriterStartElement(xmlNewTextWriterTree(to, to->children, 0), X("open"));
    xmlTextWriterStartElement(xmlNewTextWriterPushParser(xmlCreatePushParserCtxt(0, 0, 0, 0, 0), 0), X("open"));
    xmlNanoFTPNewCtxt("ftp://nowhere.example/a.xml");
}

static xmlXPathParserContextPtr g_inside;
static void f_kept(xmlXPathParserContextPtr p, int nargs) {
    while (nargs--) xmlXPathFreeObject(valuePop(p));
    valuePush(p, xmlXPathNewCString("kept"));
    g_inside = p;
}
static void paths_left(void) {
    xmlDocPtr d = parse(kText);
    xmlNodePtr root = xmlDocGetRootElement(d);
    xmlXPathContextPtr x = xmlXPathNewContext(d);
    x->node = root;
    xmlXPathRegisterFunc(x, X("kept"), f_kept);
    xmlXPathRegisterVariable(x, X("v"), xmlXPathNewNodeSet(root));
    xmlXPathRegisterVariable(x, X("t"), xmlXPathNewValueTree(xmlCopyNode(root, 1)));
    say("a variable's: %d", xmlXPathEvalExpression(X("$v | //*[kept(1)]"), x) != 0 && g_inside);
    xmlXPathParserContextPtr p = xmlXPathNewParserContext(X("count(//*)"), x);
    xmlXPathEvalExpr(p);
    valuePush(p, xmlXPathNewCString("on its stack"));
    valuePush(p, xmlXPathNewNodeSet(root));
    say("a parser with %d values", p->valueNr);
    xmlXPathCtxtCompile(x, X("//a[@k=$v]"));
    xmlXPtrEval(X("xpointer(//*)"), xmlXPtrNewContext(d, root, root));
    x = xmlXPtrNewContext(d, root, root);
    xmlXPathRegisterFunc(x, X("kept"), f_kept);
    xmlXPathRegisterVariable(x, X("v"), xmlXPtrNewLocationSetNodes(root, root));
    say("places: %d", xmlXPtrEval(X("xpointer(range(//*)[kept(.)]/range-to(//*[kept(1)]))"), x) != 0 && g_inside);
    say("none: %d", xmlXPtrEval(X("xpointer($v[1]) xpointer(//*/range-to(nothing()))"), x) == 0);
    say("text: %d", xmlXPtrEval(X("xpointer(string-range(//*/range-to(.), 'o'))"), x) != 0);
    xmlXPtrWrapLocationSet(xmlXPtrLocationSetCreate(xmlXPtrNewRangeNodes(root, root)));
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
        tools_left();
        grammars_left();
        inputs_left();
        paths_left();
        parse("<not well formed");
    }
    error("the last error is left too", xmlGetLastError());
}
