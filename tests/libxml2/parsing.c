#include "guest.h"

static const char kBroken[] = "<a><b>text</a>";
static const char kEntities[] =
    "<!DOCTYPE a [<!ENTITY e \"in <i>e</i>\"><!ENTITY f \"&e; and f\">]>\n<a x=\"&e;\">&f;&#x4e00;&amp;</a>";

static void write_file(const char* name, const char* s) {
    FILE* f = fopen(file(name), "w");
    if (!f) {
        say("no %s", name);
        return;
    }
    fwrite(s, 1, strlen(s), f);
    fclose(f);
}

// Text handed over a few bytes at a time.
struct source {
    const char* at;
    int closed;
};
static int more(void* context, char* to, int room) {
    struct source* s = context;
    int n = (int)strlen(s->at);
    if (n > 7) n = 7;
    if (n > room) n = room;
    memcpy(to, s->at, (size_t)n);
    s->at += n;
    return n;
}
static int done(void* context) {
    struct source* s = context;
    ++s->closed;
    return 0;
}

static void generic(void* context, const char* format, ...) {
    va_list ap;
    char line[512];
    va_start(ap, format);
    vsnprintf(line, sizeof line, format, ap);
    va_end(ap);
    text((const char*)context, line);
}
static void structured(void* context, xmlErrorPtr e) {
    error((const char*)context, e);
    // Good for as long as the error is being said, as the parser is.
    const xmlParserCtxtPtr c = e->ctxt;
    if (e->domain == XML_FROM_PARSER)
        say("  its parser is at line %d, wellFormed %d, error %d", c && c->input ? c->input->line : -1, c ? c->wellFormed : -1,
            c ? c->errNo : -1);
}

static void errors(void) {
    xmlSetGenericErrorFunc((void*)"generic", generic);
    say("a broken document: %d", parse(kBroken) == 0);
    error("GetLastError", xmlGetLastError());
    error("xmlLastError itself", &xmlLastError);
    xmlError copy;
    memset(&copy, 0, sizeof copy);
    say("CopyError %d", xmlCopyError(xmlGetLastError(), &copy));
    xmlResetLastError();
    error("...after a reset", xmlGetLastError());
    error("...and the copy", &copy);
    xmlResetError(&copy);
    xmlSetStructuredErrorFunc((void*)"structured", structured);
    say("a broken document: %d", parse(kBroken) == 0);
    xmlDocPtr d = xmlReadMemory(kBroken, sizeof kBroken - 1, "x.xml", 0, XML_PARSE_RECOVER | XML_PARSE_NOERROR);
    walk("recovered, without a word", d);
    xmlFreeDoc(d);
    d = xmlRecoverMemory(kBroken, sizeof kBroken - 1);
    dump("RecoverMemory", d);
    xmlFreeDoc(d);
    d = xmlRecoverDoc(X("<a>&none;</a>"));
    dump("RecoverDoc", d);
    xmlFreeDoc(d);
    xmlSetStructuredErrorFunc(0, 0);
    // The variables themselves, as a program that never calls the function.
    xmlGenericError = generic;
    xmlGenericErrorContext = (void*)"by the variable";
    say("a broken document: %d", parse("<a") == 0);
    xmlGenericError(xmlGenericErrorContext, "%s %d %c", "a message of the program's", 5, 'x');
    xmlSetGenericErrorFunc(0, 0);
    xmlResetLastError();
}

static void ways_in(void) {
    static const char kText[] = "<?xml version='1.0'?><a n='1'>text<b/></a>";
    xmlDocPtr d = xmlParseMemory(kText, sizeof kText - 1);
    dump("ParseMemory", d);
    xmlFreeDoc(d);
    d = xmlParseDoc(X(kText));
    dump("ParseDoc", d);
    xmlFreeDoc(d);
    d = xmlReadDoc(X(kText), "u", "UTF-8", XML_PARSE_NOBLANKS);
    walk("ReadDoc", d);
    xmlFreeDoc(d);
    write_file("in.xml", kText);
    d = xmlParseFile(file("in.xml"));
    dump("ParseFile", d);
    xmlFreeDoc(d);
    d = xmlReadFile(file("in.xml"), 0, 0);
    dump("ReadFile", d);
    xmlFreeDoc(d);
    say("a file that is not there: %d", xmlReadFile(file("none.xml"), 0, XML_PARSE_NOERROR | XML_PARSE_NOWARNING) == 0);
    struct source s = {kText, 0};
    d = xmlReadIO(more, done, &s, "io.xml", 0, 0);
    dump("ReadIO", d);
    say("closed %d", s.closed);
    xmlFreeDoc(d);
    d = xmlReadMemory(kEntities, sizeof kEntities - 1, 0, 0, 0);
    walk("entities kept", d);
    owned("...and read", xmlNodeGetContent(xmlDocGetRootElement(d)));
    owned("...in an attribute", xmlGetProp(xmlDocGetRootElement(d), X("x")));
    dump("...written", d);
    xmlFreeDoc(d);
    d = xmlReadMemory(kEntities, sizeof kEntities - 1, 0, 0, XML_PARSE_NOENT | XML_PARSE_NOCDATA | XML_PARSE_COMPACT);
    walk("entities substituted", d);
    xmlFreeDoc(d);
    static const char kSjis[] = "<?xml version='1.0' encoding='Shift_JIS'?><a>\x88\xea\x82\xa0</a>";
    d = xmlReadMemory(kSjis, sizeof kSjis - 1, 0, 0, 0);
    walk("Shift_JIS", d);
    dump("...written back in it", d);
    xmlFreeDoc(d);
    static const char kUtf16[] = {(char)0xff, (char)0xfe, '<', 0, 'a', 0, '>', 0, 'x', 0, '<', 0, '/', 0, 'a', 0, '>', 0};
    d = xmlReadMemory(kUtf16, sizeof kUtf16, 0, 0, 0);
    walk("UTF-16", d);
    xmlFreeDoc(d);
    d = parse("<a xmlns:p='urn:p'><b/></a>");
    xmlNodePtr made = 0;
    say("ParseInNodeContext %d", xmlParseInNodeContext(xmlDocGetRootElement(d)->children, "<p:c>x</p:c>y", 13, 0, &made));
    walk("...made", made);
    xmlAddChildList(xmlDocGetRootElement(d)->children, made);
    dump("...added", d);
    xmlFreeDoc(d);
    write_file("in.dtd", "<!ELEMENT a (b,c?)><!ATTLIST a x CDATA #IMPLIED>");
    xmlDtdPtr dtd = xmlParseDTD(0, X(file("in.dtd")));
    say("ParseDTD: %d", dtd != 0);
    if (dtd) {
        walk("...an element of it", xmlGetDtdElementDesc(dtd, X("a")));
        xmlFreeDtd(dtd);
    }
    write_file("part.xml", "<part/>");
    d = xmlReadMemory("<a xmlns:xi='http://www.w3.org/2001/XInclude'><xi:include href='part.xml'/></a>", 80, file("whole.xml"), 0, 0);
    say("XIncludeProcess %d", xmlXIncludeProcess(d));
    walk("...", xmlDocGetRootElement(d));
    xmlFreeDoc(d);
}

static void contexts(void) {
    xmlParserCtxtPtr c = xmlNewParserCtxt();
    say("NewParserCtxt: wellFormed %d, sax %d, userData is the context %d, dict %d", c->wellFormed, c->sax != 0, c->userData == c,
        c->dict != 0);
    xmlDocPtr d = xmlCtxtReadMemory(c, "<a><b/></a>", 11, "m.xml", 0, 0);
    dump("CtxtReadMemory", d);
    say("the context does not keep it: %d, wellFormed %d", c->myDoc == 0, c->wellFormed);
    xmlFreeDoc(d);
    say("a broken one: %d, wellFormed %d", xmlCtxtReadDoc(c, X("<a><b></a>"), 0, 0, XML_PARSE_NOERROR) == 0, c->wellFormed);
    error("CtxtGetLastError", xmlCtxtGetLastError(c));
    error("...in the struct", &c->lastError);
    xmlCtxtResetLastError(c);
    xmlCtxtReset(c);
    say("CtxtReset: wellFormed %d, options left %d", c->wellFormed, xmlCtxtUseOptions(c, XML_PARSE_NOBLANKS | 0x40000000));
    say("...keepBlanks %d", c->keepBlanks);
    struct source s = {"<a> <b/> </a>", 0};
    d = xmlCtxtReadIO(c, more, done, &s, 0, 0, XML_PARSE_NOBLANKS);
    walk("CtxtReadIO, without blanks", d);
    xmlFreeDoc(d);
    d = xmlCtxtReadFile(c, file("in.xml"), 0, 0);
    dump("CtxtReadFile", d);
    xmlFreeDoc(d);
    xmlFreeParserCtxt(c);
    c = xmlCreateMemoryParserCtxt("<a>\n<b>x</b></a>", 16);
    c->recovery = 1;
    say("ParseDocument %d", xmlParseDocument(c));
    say("wellFormed %d, line %d", c->wellFormed, c->input ? c->input->line : -1);
    d = c->myDoc;
    walk("myDoc", d);
    c->myDoc = 0;
    xmlFreeParserCtxt(c);
    xmlFreeDoc(d);
    // A document the program does not take from the context, nor free: see
    // that the context can go.
    c = xmlCreateDocParserCtxt(X("<a/>"));
    xmlParseDocument(c);
    d = c->myDoc;
    xmlFreeParserCtxt(c);
    dump("CreateDocParserCtxt", d);
    xmlFreeDoc(d);
    c = xmlCreateFileParserCtxt(file("in.xml"));
    say("CreateFileParserCtxt %d", c != 0);
    if (c) {
        xmlParseDocument(c);
        xmlFreeDoc(c->myDoc);
        c->myDoc = 0;
        xmlFreeParserCtxt(c);
    }
}

static void pushing(void) {
    static const char kText[] = "<?xml version='1.0'?>\n<a n='1'>some text<b>in b</b><c/></a>";
    xmlParserCtxtPtr c = xmlCreatePushParserCtxt(0, 0, 0, 0, "push.xml");
    for (unsigned i = 0; i < sizeof kText - 1; i += 9) {
        const int n = sizeof kText - 1 - i < 9 ? (int)(sizeof kText - 1 - i) : 9;
        say("ParseChunk %d", xmlParseChunk(c, kText + i, n, 0));
        // What there is so far, which a program may already be showing.
        if (c->myDoc) walk("so far", c->myDoc);
        say("the open element: %s, depth %d", c->node ? (const char*)c->node->name : "none", c->nodeNr);
    }
    say("the end %d, wellFormed %d", xmlParseChunk(c, 0, 0, 1), c->wellFormed);
    dump("a document pushed", c->myDoc);
    xmlFreeDoc(c->myDoc);
    c->myDoc = 0;
    say("CtxtResetPush %d", xmlCtxtResetPush(c, "<z>", 3, 0, 0));
    say("ParseChunk %d %d", xmlParseChunk(c, "</z>", 4, 1), c->wellFormed);
    dump("...and another", c->myDoc);
    xmlFreeDoc(c->myDoc);
    xmlFreeParserCtxt(c);
    // Stopped halfway, and a broken one.
    c = xmlCreatePushParserCtxt(0, 0, "<a><b>", 6, 0);
    xmlParseChunk(c, "<c>", 3, 0);
    xmlStopParser(c);
    say("stopped: %d", xmlParseChunk(c, "</c>", 4, 0) != 0);
    xmlFreeDoc(c->myDoc);
    xmlFreeParserCtxt(c);
    c = xmlCreatePushParserCtxt(0, 0, 0, 0, 0);
    xmlCtxtUseOptions(c, XML_PARSE_NOERROR);
    say("a broken one: %d", xmlParseChunk(c, "<a><b></a>", 10, 1));
    error("CtxtGetLastError", xmlCtxtGetLastError(c));
    if (c->myDoc) xmlFreeDoc(c->myDoc);
    xmlFreeParserCtxt(c);
}

static void html(void) {
    static const char kPage[] =
        "<html><head><title>T &amp; U</title><meta http-equiv='Content-Type' content='text/html; charset=utf-8'></head>"
        "<body bgcolor=red><p>one<p>two<br><img src=a.png alt='x' ismap><ul><li>1<li>2</ul>&nbsp;&copy;<script>if (a<b) {}</script>";
    htmlDocPtr d = htmlReadMemory(kPage, sizeof kPage - 1, "http://example.com/", 0,
                                  HTML_PARSE_NOERROR | HTML_PARSE_NOWARNING | HTML_PARSE_RECOVER);
    walk("htmlReadMemory", d);
    text("htmlGetMetaEncoding", htmlGetMetaEncoding(d));
    xmlChar* s = 0;
    int n = 0;
    htmlDocDumpMemory(d, &s, &n);
    bytes("htmlDocDumpMemory", s, n);
    if (s) xmlFree(s);
    htmlDocDumpMemoryFormat(d, &s, &n, 0);
    bytes("htmlDocDumpMemoryFormat", s, n);
    if (s) xmlFree(s);
    say("htmlSetMetaEncoding %d", htmlSetMetaEncoding(d, X("EUC-JP")));
    text("...now", htmlGetMetaEncoding(d));
    xmlFreeDoc(d);
    d = htmlReadDoc(X("<b>bold"), 0, "UTF-8", HTML_PARSE_NOERROR | HTML_PARSE_NOIMPLIED | HTML_PARSE_NODEFDTD);
    walk("htmlReadDoc, nothing implied", d);
    xmlFreeDoc(d);
    d = htmlParseDoc((xmlChar*)X("<p class=\"c\">x</p>"), 0);
    walk("htmlParseDoc", d);
    xmlFreeDoc(d);
    write_file("in.html", "<p>from a file");
    d = htmlReadFile(file("in.html"), 0, HTML_PARSE_NOERROR);
    walk("htmlReadFile", xmlDocGetRootElement(d));
    xmlFreeDoc(d);
    d = htmlParseFile(file("in.html"), 0);
    say("htmlParseFile %d", d != 0);
    xmlFreeDoc(d);
    htmlParserCtxtPtr c = htmlCreatePushParserCtxt(0, 0, 0, 0, 0, XML_CHAR_ENCODING_UTF8);
    htmlCtxtUseOptions(c, HTML_PARSE_NOERROR | HTML_PARSE_RECOVER);
    htmlParseChunk(c, "<div><p>half", 12, 0);
    htmlParseChunk(c, " and the rest", 13, 0);
    say("htmlParseChunk, at the end %d", htmlParseChunk(c, 0, 0, 1));
    walk("...", c->myDoc);
    xmlFreeDoc(c->myDoc);
    htmlFreeParserCtxt(c);
    c = htmlNewParserCtxt();
    say("htmlNewParserCtxt: html %d", c->html);
    d = htmlCtxtReadMemory(c, "<i>x</i>", 8, 0, 0, HTML_PARSE_NOERROR);
    walk("htmlCtxtReadMemory", d);
    xmlFreeDoc(d);
    htmlFreeParserCtxt(c);
    c = htmlCreateMemoryParserCtxt("<u>x</u>", 8);
    htmlParseDocument(c);
    walk("htmlParseDocument", c->myDoc);
    xmlFreeDoc(c->myDoc);
    htmlFreeParserCtxt(c);
}

static void by_the_variables(void) {
    xmlKeepBlanksDefaultValue = 0;
    xmlDocPtr d = xmlParseDoc(X("<a> <b/> </a>"));
    walk("xmlKeepBlanksDefaultValue 0", d);
    xmlFreeDoc(d);
    xmlKeepBlanksDefaultValue = 1;
    xmlSubstituteEntitiesDefaultValue = 1;
    d = xmlParseDoc(X(kEntities));
    walk("xmlSubstituteEntitiesDefaultValue 1", xmlDocGetRootElement(d));
    xmlFreeDoc(d);
    xmlSubstituteEntitiesDefaultValue = 0;
}

void parsing(void) {
    errors();
    ways_in();
    contexts();
    pushing();
    html();
    by_the_variables();
}
