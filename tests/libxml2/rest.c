#include "guest.h"

// What the other files have no place for: the longer names of the writer, the
// reader and the rest, each called at least once.

// The writer's printf-like functions, called with a va_list as a program's own
// wrapper calls them. `which` picks one; the arguments are the same.
static int listed(xmlTextWriterPtr w, int which, const char* format, ...) {
    va_list ap;
    int n = -1;
    va_start(ap, format);
    switch (which) {
        case 0: n = xmlTextWriterWriteVFormatAttribute(w, X("v0"), format, ap); break;
        case 1: n = xmlTextWriterWriteVFormatAttributeNS(w, X("p"), X("v1"), 0, format, ap); break;
        case 2: n = xmlTextWriterWriteVFormatString(w, format, ap); break;
        case 3: n = xmlTextWriterWriteVFormatRaw(w, format, ap); break;
        case 4: n = xmlTextWriterWriteVFormatCDATA(w, format, ap); break;
        case 5: n = xmlTextWriterWriteVFormatComment(w, format, ap); break;
        case 6: n = xmlTextWriterWriteVFormatPI(w, X("v6"), format, ap); break;
        case 7: n = xmlTextWriterWriteVFormatElementNS(w, X("p"), X("v7"), 0, format, ap); break;
        case 8: n = xmlTextWriterWriteVFormatDTDElement(w, X("v8"), format, ap); break;
        case 9: n = xmlTextWriterWriteVFormatDTDAttlist(w, X("v9"), format, ap); break;
        case 10: n = xmlTextWriterWriteVFormatDTDInternalEntity(w, 0, X("v10"), format, ap); break;
        case 11: n = xmlTextWriterWriteVFormatDTD(w, X("a"), 0, X("a.dtd"), format, ap); break;
    }
    va_end(ap);
    return n;
}

static void a_writer(void) {
    xmlBufferPtr b = xmlBufferCreate();
    xmlTextWriterPtr w = xmlNewTextWriterMemory(b, 0);
    xmlTextWriterStartDocument(w, 0, 0, 0);
    xmlTextWriterStartDTD(w, X("a"), 0, 0);
    say("StartDTDElement %d", xmlTextWriterStartDTDElement(w, X("a")));
    xmlTextWriterWriteString(w, X("ANY"));
    say("EndDTDElement %d", xmlTextWriterEndDTDElement(w));
    say("WriteFormatDTDElement %d", xmlTextWriterWriteFormatDTDElement(w, X("b"), "(%s)", "#PCDATA"));
    say("StartDTDAttlist %d", xmlTextWriterStartDTDAttlist(w, X("a")));
    xmlTextWriterWriteString(w, X("x CDATA #IMPLIED"));
    say("EndDTDAttlist %d", xmlTextWriterEndDTDAttlist(w));
    say("WriteFormatDTDAttlist %d", xmlTextWriterWriteFormatDTDAttlist(w, X("b"), "%s CDATA #IMPLIED", "y"));
    say("StartDTDEntity %d", xmlTextWriterStartDTDEntity(w, 0, X("e")));
    xmlTextWriterWriteString(w, X("value"));
    say("EndDTDEntity %d", xmlTextWriterEndDTDEntity(w));
    say("WriteDTDEntity %d", xmlTextWriterWriteDTDEntity(w, 0, X("f"), 0, 0, 0, X("inside")));
    say("WriteDTDExternalEntity %d", xmlTextWriterWriteDTDExternalEntity(w, 0, X("g"), X("-//g"), X("g"), 0));
    xmlTextWriterStartDTDEntity(w, 1, X("h"));
    say("WriteDTDExternalEntityContents %d", xmlTextWriterWriteDTDExternalEntityContents(w, 0, X("h"), 0));
    xmlTextWriterEndDTDEntity(w);
    say("WriteFormatDTDInternalEntity %d", xmlTextWriterWriteFormatDTDInternalEntity(w, 0, X("i"), "%d", 9));
    for (int i = 8; i < 11; ++i) say("a V form, %d: %d", i, listed(w, i, "%s", "EMPTY"));
    xmlTextWriterEndDTD(w);
    xmlTextWriterStartElementNS(w, X("p"), X("a"), X("urn:p"));
    say("StartAttributeNS %d", xmlTextWriterStartAttributeNS(w, X("q"), X("x"), X("urn:q")));
    xmlTextWriterWriteString(w, X("1"));
    xmlTextWriterEndAttribute(w);
    say("WriteFormatAttributeNS %d", xmlTextWriterWriteFormatAttributeNS(w, X("q"), X("y"), 0, "%x", 255));
    for (int i = 0; i < 2; ++i) say("a V form, %d: %d", i, listed(w, i, "%d %s", 5, "five"));
    say("StartComment %d", xmlTextWriterStartComment(w));
    xmlTextWriterWriteString(w, X("a note"));
    say("EndComment %d", xmlTextWriterEndComment(w));
    say("StartCDATA %d", xmlTextWriterStartCDATA(w));
    xmlTextWriterWriteString(w, X("a < b"));
    say("EndCDATA %d", xmlTextWriterEndCDATA(w));
    say("StartPI %d", xmlTextWriterStartPI(w, X("t")));
    xmlTextWriterWriteString(w, X("data"));
    say("EndPI %d", xmlTextWriterEndPI(w));
    say("WriteFormatPI %d", xmlTextWriterWriteFormatPI(w, X("t"), "%c", 'c'));
    say("WriteFormatCDATA %d", xmlTextWriterWriteFormatCDATA(w, "%s", "<x>"));
    say("WriteFormatRaw %d", xmlTextWriterWriteFormatRaw(w, "<%s/>", "raw"));
    say("WriteFormatElementNS %d", xmlTextWriterWriteFormatElementNS(w, X("q"), X("f"), X("urn:q"), "%.3f", 2.5));
    for (int i = 2; i < 8; ++i) say("a V form, %d: %d", i, listed(w, i, "%d %s %.1f", -1, "minus", -1.5));
    xmlFreeTextWriter(w);
    bytes("written", b->content, (int)b->use);
    xmlBufferEmpty(b);
    w = xmlNewTextWriterMemory(b, 0);
    say("WriteDTD %d", xmlTextWriterWriteDTD(w, X("a"), X("-//a"), X("a.dtd"), X("<!ELEMENT a ANY>")));
    xmlTextWriterStartElement(w, X("a"));
    xmlFreeTextWriter(w);
    bytes("written", b->content, (int)b->use);
    xmlBufferEmpty(b);
    w = xmlNewTextWriterMemory(b, 0);
    say("WriteFormatDTD %d", xmlTextWriterWriteFormatDTD(w, X("a"), 0, 0, "<!ELEMENT %s ANY>", "a"));
    xmlFreeTextWriter(w);
    w = xmlNewTextWriterMemory(b, 0);
    say("WriteVFormatDTD %d", listed(w, 11, "<!ELEMENT %s ANY>", "a"));
    xmlFreeTextWriter(w);
    bytes("written", b->content, (int)b->use);
    xmlBufferFree(b);
}

static void reader_error(void* context, const char* message, xmlParserSeverities severity, xmlTextReaderLocatorPtr l) {}

static void a_reader(void) {
    static const char kText[] = "<a xmlns:p='urn:p' p:x='1' y='2' z='3' xml:lang='en'><b/><p:c>t</p:c><d><e/></d></a>";
    xmlTextReaderPtr r = xmlReaderForMemory(kText, sizeof kText - 1, "http://example.com/base.xml", 0, 0);
    xmlTextReaderErrorFunc f = 0;
    void* context = 0;
    xmlTextReaderGetErrorHandler(r, &f, &context);
    say("no handler at first: %d", f == 0);
    xmlTextReaderSetErrorHandler(r, reader_error, (void*)"mine");
    xmlTextReaderGetErrorHandler(r, &f, &context);
    say("GetErrorHandler answers the one set: %d %s", f == reader_error, (const char*)context);
    xmlTextReaderRead(r);
    owned("BaseUri", xmlTextReaderBaseUri(r));
    owned("XmlLang", xmlTextReaderXmlLang(r));
    say("Normalization %d, QuoteChar %d, IsValid %d", xmlTextReaderNormalization(r), xmlTextReaderQuoteChar(r), xmlTextReaderIsValid(r));
    text("ConstString", xmlTextReaderConstString(r, X("kept in its dictionary")));
    say("MoveToAttribute %d", xmlTextReaderMoveToAttribute(r, X("y")));
    text("...", xmlTextReaderConstValue(r));
    say("MoveToAttributeNo %d", xmlTextReaderMoveToAttributeNo(r, 0));
    text("...", xmlTextReaderConstName(r));
    say("MoveToAttributeNs %d", xmlTextReaderMoveToAttributeNs(r, X("x"), X("urn:p")));
    owned("Prefix", xmlTextReaderPrefix(r));
    say("...of none %d", xmlTextReaderMoveToAttribute(r, X("none")));
    say("GetParserColumnNumber %d", xmlTextReaderGetParserColumnNumber(r) > 0);
    while (xmlTextReaderRead(r) == 1)
        if (xmlTextReaderNodeType(r) == XML_READER_TYPE_ELEMENT && !xmlStrcmp(xmlTextReaderConstName(r), X("p:c"))) {
            owned("Prefix", xmlTextReaderPrefix(r));
            xmlNodePtr n = xmlTextReaderPreserve(r);
            say("Preserve %s", n->name);
        }
    // What was asked to be kept is all that is left.
    xmlDocPtr d = xmlTextReaderCurrentDoc(r);
    xmlFreeTextReader(r);
    walk("what is left", d);
    xmlFreeDoc(d);
    // For a document that is there already; over a stream it cannot.
    r = xmlReaderForDoc(X(kText), 0, 0, 0);
    xmlTextReaderRead(r);
    say("NextSibling %d", xmlTextReaderNextSibling(r));
    xmlFreeTextReader(r);
}

static const char kSchema[] =
    "<xs:schema xmlns:xs='http://www.w3.org/2001/XMLSchema'><xs:element name='a' type='xs:int'/></xs:schema>";

static void a_schema(void) {
    FILE* f = fopen(file("int.xsd"), "w");
    fwrite(kSchema, 1, sizeof kSchema - 1, f);
    fclose(f);
    f = fopen(file("int.xml"), "w");
    fputs("<a>12</a>", f);
    fclose(f);
    xmlSchemaParserCtxtPtr p = xmlSchemaNewParserCtxt(file("int.xsd"));
    xmlSchemaPtr schema = xmlSchemaParse(p);
    xmlSchemaFreeParserCtxt(p);
    say("SchemaNewParserCtxt %d", schema != 0);
    if (!schema) return;
    xmlSchemaValidCtxtPtr v = xmlSchemaNewValidCtxt(schema);
    xmlSchemaValidateSetFilename(v, "named.xml");
    say("SchemaValidateFile %d", xmlSchemaValidateFile(v, file("int.xml"), 0));
    xmlSchemaFreeValidCtxt(v);
    for (int good = 1; good >= 0; --good) {
        xmlTextReaderPtr r = xmlReaderForDoc(X(good ? "<a>5</a>" : "<a>five</a>"), 0, 0, 0);
        xmlTextReaderSetErrorHandler(r, reader_error, 0);
        say("SetSchema %d", xmlTextReaderSetSchema(r, schema));
        while (xmlTextReaderRead(r) == 1) {}
        say("...IsValid %d", xmlTextReaderIsValid(r));
        xmlFreeTextReader(r);
    }
    xmlTextReaderPtr r = xmlReaderForDoc(X("<a>5</a>"), 0, 0, 0);
    say("SchemaValidate %d", xmlTextReaderSchemaValidate(r, file("int.xsd")));
    while (xmlTextReaderRead(r) == 1) {}
    say("...IsValid %d", xmlTextReaderIsValid(r));
    xmlFreeTextReader(r);
    f = fopen(file("schema.txt"), "w");
    xmlSchemaDump(f, schema);
    fclose(f);
    char s[1000];
    f = fopen(file("schema.txt"), "r");
    bytes("SchemaDump", s, (int)fread(s, 1, sizeof s, f));
    fclose(f);
    xmlSchemaFree(schema);
    xmlSchemaCleanupTypes();
}

static void an_xpath(void) {
    xmlDocPtr d = parse("<a xmlns:p='urn:p'><b>1</b><b>2</b><p:c/></a>");
    const xmlNodePtr root = xmlDocGetRootElement(d);
    xmlXPathInit();
    xmlXPathContextPtr c = xmlXPathNewContext(d);
    say("ContextSetCache %d", xmlXPathContextSetCache(c, 1, 10, 0));
    say("SetContextNode %d", xmlXPathSetContextNode(root->children, c));
    xmlXPathObjectPtr r = xmlXPathEval(X("string(.)"), c);
    text("...", r ? r->stringval : 0);
    say("EvalPredicate %d", xmlXPathEvalPredicate(c, r));
    xmlXPathFreeObject(r);
    xmlXPathRegisterNs(c, X("q"), X("urn:p"));
    text("NsLookup", xmlXPathNsLookup(c, X("q")));
    text("...of none", xmlXPathNsLookup(c, X("none")));
    say("RegisterVariableNS %d", xmlXPathRegisterVariableNS(c, X("v"), X("urn:p"), xmlXPathNewFloat(2)));
    r = xmlXPathEval(X("//b[$q:v]"), c);
    say("a variable: %d of them", r && r->nodesetval ? r->nodesetval->nodeNr : -1);
    xmlXPathFreeObject(r);
    xmlXPathRegisteredVariablesCleanup(c);
    r = xmlXPathEval(X("//b"), c);
    xmlNodeSetPtr set = xmlXPathNodeSetCreate(root);
    say("NodeSetAddUnique %d", xmlXPathNodeSetAddUnique(set, r->nodesetval->nodeTab[0]));
    say("%d of them", set->nodeNr);
    xmlXPathObjectPtr list = xmlXPathNewNodeSetList(r->nodesetval);
    say("NewNodeSetList: %d, of its own %d", list->nodesetval->nodeNr, list->nodesetval != r->nodesetval);
    xmlXPathFreeObject(list);
    xmlXPathFreeNodeSet(set);
    xmlXPathFreeObject(r);
    r = xmlXPathWrapCString((char*)xmlStrdup(X("wrapped")));
    say("WrapCString: type %d", r->type);
    text("...", r->stringval);
    xmlXPathFreeObject(r);
    xmlXPathFreeContext(c);
    xmlFreeDoc(d);
}

static void a_tree(void) {
    xmlDocPtr d = parse("<!DOCTYPE a [<!ATTLIST a p:x CDATA 'd' i ID #IMPLIED><!ELEMENT p:b ANY><!ENTITY e 'v'>]><a i='one'/>");
    const xmlNodePtr root = xmlDocGetRootElement(d);
    const xmlDtdPtr dtd = xmlGetIntSubset(d);
    say("GetDtdQAttrDesc %d, GetDtdQElementDesc %d", xmlGetDtdQAttrDesc(dtd, X("a"), X("x"), X("p")) != 0,
        xmlGetDtdQElementDesc(dtd, X("b"), X("p")) != 0);
    xmlBufferPtr b = xmlBufferCreate();
    xmlDumpEntityDecl(b, xmlGetDocEntity(d, X("e")));
    bytes("DumpEntityDecl", b->content, (int)b->use);
    xmlBufferFree(b);
    place("GetID", xmlGetID(d, X("one")));
    say("RemoveID %d", xmlRemoveID(d, root->properties));
    place("...", xmlGetID(d, X("one")));
    xmlNodePtr n = xmlNewNodeEatName(0, xmlStrdup(X("eaten")));
    xmlAddChild(root, n);
    xmlAddChild(root, xmlNewDocNodeEatName(d, 0, xmlStrdup(X("too")), X("text")));
    xmlAddChild(n, xmlNewDocTextLen(d, X("longer"), 4));
    walk("made", root);
    say("NewGlobalNs %d", xmlNewGlobalNs(d, X("urn:g"), X("g")) != 0);
    xmlDocPtr other = xmlNewDoc(0);
    xmlUnlinkNode(n);
    xmlSetListDoc(n, other);
    say("SetListDoc %d, its text's too %d", n->doc == other, n->children->doc == other);
    xmlDocSetRootElement(other, n);
    dump("...", other);
    xmlFreeDoc(other);
    xmlFreeDoc(d);
    d = parse("<a xmlns:xi='http://www.w3.org/2001/XInclude'><xi:include href='none.xml'><xi:fallback>instead</xi:fallback></xi:include></a>");
    say("XIncludeProcessFlags %d", xmlXIncludeProcessFlags(d, XML_PARSE_NOXINCNODE | XML_PARSE_NOWARNING));
    dump("...", d);
    xmlFreeDoc(d);
    xmlEnumerationPtr e = xmlCreateEnumeration(X("one"));
    e->next = xmlCreateEnumeration(X("two"));
    xmlEnumerationPtr copy = xmlCopyEnumeration(e);
    xmlFreeEnumeration(e);
    say("CopyEnumeration %s %s", copy->name, copy->next ? (const char*)copy->next->name : "null");
    xmlFreeEnumeration(copy);
    d = xmlRecoverFile(file("broken.xml"));
    say("RecoverFile %d", d != 0);
    if (d) dump("...", d);
    xmlFreeDoc(d);
}

static void a_buffer(void) {
    static char kStill[] = "static bytes";
    xmlBufferPtr b = xmlBufferCreateStatic(kStill, sizeof kStill - 1);
    say("BufferCreateStatic: use %u, the program's own %d, BufferAdd %d", b->use, b->content == (xmlChar*)kStill,
        xmlBufferAdd(b, X("x"), 1) != 0);
    say("BufferShrink %d", xmlBufferShrink(b, 7));
    bytes("...", xmlBufferContent(b), xmlBufferLength(b));
    xmlBufferFree(b);
    const xmlBufferAllocationScheme was = xmlGetBufferAllocationScheme();
    xmlSetBufferAllocationScheme(XML_BUFFER_ALLOC_DOUBLEIT);
    say("the scheme was %d, is %d", was, xmlGetBufferAllocationScheme());
    b = xmlBufferCreate();
    say("...and a new buffer's %d", b->alloc);
    xmlSetBufferAllocationScheme(was);
    xmlBufferSetAllocationScheme(b, XML_BUFFER_ALLOC_EXACT);
    say("BufferResize %d", xmlBufferResize(b, 500));
    xmlBufferCat(b, X("dumped"));
    FILE* f = fopen(file("buffer.txt"), "w");
    say("BufferDump %d", xmlBufferDump(f, b));
    fclose(f);
    xmlBufferFree(b);
    xmlOutputBufferPtr o = xmlAllocOutputBuffer(0);
    xmlOutputBufferWriteString(o, "in an xmlBuf");
    say("BufUse %d", (int)xmlBufUse(o->buffer));
    bytes("BufContent", xmlBufContent(o->buffer), (int)xmlBufUse(o->buffer));
    say("BufEnd is its end %d", xmlBufEnd(o->buffer) == xmlBufContent(o->buffer) + xmlBufUse(o->buffer));
    xmlOutputBufferClose(o);
}

// Exported, and in no header of today's.

static void message(void* c, const char* format, ...) {
    va_list ap;
    char line[200];
    va_start(ap, format);
    vsnprintf(line, sizeof line, format, ap);
    va_end(ap);
    text((const char*)c, line);
}

static void messages(void) {
    // libxml2's own handlers, called by the program: they say where they are,
    // through the generic function.
    xmlSetGenericErrorFunc((void*)"generic", message);
    xmlParserCtxtPtr c = xmlCreateDocParserCtxt(X("<a>\n</a>"));
    xmlParseDocument(c);
    xmlParserWarning(c, "a warning of the program's, %d\n", 1);
    xmlParserError(c, "an error, %s\n", "two");
    xmlParserValidityWarning(c, "a warning of validity, %c\n", '3');
    xmlParserValidityError(c, "and an error, %ld\n", 4L);
    xmlFreeDoc(c->myDoc);
    xmlFreeParserCtxt(c);
    xmlSetGenericErrorFunc(0, 0);
    xmlGenericErrorFunc its = message;
    initGenericErrorDefaultFunc(&its);
    initGenericErrorDefaultFunc(0);
    // What it is now is libxml2's own, which writes to the standard error.
    xmlGenericError(xmlGenericErrorContext, "to standard error, %d\n", 1);
    htmlDocPtr d = htmlReadDoc(X("<p>a"), 0, 0, HTML_PARSE_NOERROR);
    say("htmlIsAutoClosed %d", htmlIsAutoClosed(d, xmlDocGetRootElement(d)->children->children));
    xmlFreeDoc(d);
}

void rest(void) {
    a_writer();
    a_reader();
    a_schema();
    an_xpath();
    a_tree();
    a_buffer();
    messages();
}

// The last things a program does, after which it may begin again.
void leaving(void) {
    xmlInitThreads();
    xmlInitGlobals();
    xmlInitMemory();
    xmlInitCharEncodingHandlers();
    xmlLockLibrary();
    xmlUnlockLibrary();
    say("IsMainThread %d", xmlIsMainThread());
    xmlCleanupCharEncodingHandlers();
    xmlCleanupParser();
    xmlCleanupMemory();
    say("MemBlocks %d, MemUsed %d", xmlMemBlocks(), xmlMemUsed());
    xmlMemoryDump();
    xmlInitParser();
    xmlDocPtr d = parse("<a>after it was all cleaned up</a>");
    dump("...", d);
    xmlFreeDoc(d);
    xmlCleanupThreads();
    xmlCleanupGlobals();
}
