#include "guest.h"

#include <libxml/HTMLparser.h>
#include <libxml/parserInternals.h>
#include <libxml/xmlIO.h>
#include <libxml/xmlreader.h>

#include <fcntl.h>
#include <unistd.h>

// What a parser reads from, one step at a time: input buffers and inputs, how
// a name is opened, the entities outside a document, and the parser's own
// parts, called by a program that parses a piece by itself.

static const char* or_none(const void* s) { return s ? (const char*)s : "(none)"; }

typedef struct {
    const char *name, *at;
    int step;
} Source;
static int from_source(void* context, char* to, int n) {
    Source* s = context;
    int have = (int)strlen(s->at);
    if (have > n) have = n;
    if (have > s->step) have = s->step;
    memcpy(to, s->at, have);
    s->at += have;
    return have;
}
static int close_source(void* context) {
    say("closed: %s", ((Source*)context)->name);
    return 0;
}

// ---- input buffers

// The headers of the time have an xmlBuffer there.
#define BUFFER(in) ((xmlBufferPtr)(in)->buffer)
static void waiting(const char* what, xmlParserInputBufferPtr in) {
    if (!in) {
        say("%s: none", what);
        return;
    }
    bytes(what, BUFFER(in)->content, BUFFER(in)->use);
    say("  error %d, encoder %d", in->error, in->encoder != 0);
}
static void buffers(void) {
    Source s = {"by hand", "0123456789abcdef", 5};
    xmlParserInputBufferPtr in = xmlAllocParserInputBuffer(XML_CHAR_ENCODING_NONE);
    waiting("an empty one", in);
    in->context = &s;
    in->readcallback = from_source;
    in->closecallback = close_source;
    say("read %d", xmlParserInputBufferRead(in, 4));
    waiting("filled by hand", in);
    say("grown %d", xmlParserInputBufferGrow(in, 100));
    waiting("  is", in);
    xmlBufferShrink(BUFFER(in), 3);
    say("read %d", xmlParserInputBufferRead(in, 100));
    waiting("three taken", in);
    say("pushed %d", xmlParserInputBufferPush(in, 3, "xyz"));
    waiting("  is", in);
    xmlFreeParserInputBuffer(in);

    in = xmlParserInputBufferCreateMem("<a>m\xe9m</a>", 10, XML_CHAR_ENCODING_8859_1);
    waiting("from memory", in);
    xmlFreeParserInputBuffer(in);
    in = xmlParserInputBufferCreateStatic("<a>static</a>", 13, XML_CHAR_ENCODING_NONE);
    waiting("in place", in);
    xmlFreeParserInputBuffer(in);
    say("none: %d %d", xmlParserInputBufferCreateMem(0, 4, XML_CHAR_ENCODING_NONE) == 0, xmlParserInputBufferCreateIO(0, 0, 0, XML_CHAR_ENCODING_NONE) == 0);
    Source t = {"by callbacks", "<b>text</b>", 100};
    in = xmlParserInputBufferCreateIO(from_source, close_source, &t, XML_CHAR_ENCODING_NONE);
    say("read %d", xmlParserInputBufferRead(in, 100));
    waiting("by callbacks", in);
    xmlFreeParserInputBuffer(in);

    FILE* f = fopen(file("input.xml"), "w");
    fputs("<file>of its own</file>", f);
    fclose(f);
    in = xmlParserInputBufferCreateFilename(file("input.xml"), XML_CHAR_ENCODING_NONE);
    say("read %d", xmlParserInputBufferRead(in, 100));
    waiting("by a name", in);
    xmlFreeParserInputBuffer(in);
    f = fopen(file("input.xml"), "r");
    in = xmlParserInputBufferCreateFile(f, XML_CHAR_ENCODING_NONE);
    say("read %d", xmlParserInputBufferRead(in, 6));
    xmlFreeParserInputBuffer(in);
    fclose(f);
    int fd = open(file("input.xml"), O_RDONLY);
    in = xmlParserInputBufferCreateFd(fd, XML_CHAR_ENCODING_NONE);
    say("read %d", xmlParserInputBufferRead(in, 100));
    waiting("by a descriptor", in);
    xmlFreeParserInputBuffer(in);
    close(fd);
    say("no such file: %d", xmlParserInputBufferCreateFilename(file("nowhere.xml"), XML_CHAR_ENCODING_NONE) == 0);

    // libxml2's own four functions.
    say("a file: %d %d", xmlCheckFilename(file("input.xml")), xmlCheckFilename(file("nowhere.xml")));
    void* own = xmlFileOpen(file("input.xml"));
    char text_of[64] = {0};
    say("matches %d, opens %d, reads %d", xmlFileMatch("anything"), own != 0, xmlFileRead(own, text_of, 6));
    text("  has", text_of);
    say("  closed %d", xmlFileClose(own));
    in = xmlParserInputBufferCreateIO(xmlFileRead, xmlFileClose, xmlFileOpen(file("input.xml")), XML_CHAR_ENCODING_NONE);
    say("read by them %d", xmlParserInputBufferRead(in, 100));
    waiting("  is", in);
    xmlFreeParserInputBuffer(in);
    char* folder = xmlParserGetDirectory("/a/b/c.xml");
    text("a directory", folder);
    xmlFree(folder);
    owned("a path", xmlNormalizeWindowsPath(X("/a b/c")));
}

// ---- an input

static void freed_by_program(xmlChar* s) {
    text("freed by the program", s);
    free(s);
}
static void an_input(const char* what, xmlParserInputPtr in) {
    if (!in) {
        say("%s: none", what);
        return;
    }
    say("%s: \"%.20s\", %d left, line %d, column %d, consumed %lu, %s", what, or_none(in->cur), (int)(in->end - in->cur), in->line,
        in->col, in->consumed + (in->cur - in->base), in->filename ? strrchr(in->filename, '/') ? strrchr(in->filename, '/') + 1 : in->filename : "no name");
}
static void inputs_of(void) {
    // As a program fills one by hand.
    xmlParserCtxtPtr c = xmlNewParserCtxt();
    xmlParserInputPtr in = xmlNewInputStream(c);
    say("a new one: %d %d %d", in->base == 0, in->line, in->col);
    in->base = in->cur = xmlStrdup(X("<a><b>by hand</b></a>"));
    in->length = xmlStrlen(in->base);
    in->end = in->base + in->length;
    in->filename = (char*)xmlStrdup(X("/tmp/hand.xml"));
    in->free = freed_by_program;
    say("pushed %d", xmlPushInput(c, in));
    say("  it is the input: %d %d, %d of them", c->input == in, c->inputTab[0] == in, c->inputNr);
    say("parsed %d", xmlParseDocument(c));
    an_input("at the end", c->input);
    dump("  is", c->myDoc);
    xmlFreeDoc(c->myDoc);
    c->myDoc = 0;
    xmlFreeParserCtxt(c);

    // Over a buffer with callbacks: how a stream is read.
    c = xmlNewParserCtxt();
    Source s = {"a stream", "<a>one<b/>two</a>", 4};
    in = xmlNewIOInputStream(c, xmlParserInputBufferCreateIO(from_source, close_source, &s, XML_CHAR_ENCODING_NONE), XML_CHAR_ENCODING_NONE);
    say("pushed %d", inputPush(c, in));
    say("parsed %d", xmlParseDocument(c));
    dump("  is", c->myDoc);
    xmlFreeDoc(c->myDoc);
    xmlFreeParserCtxt(c);

    // Over a string, taken back out.
    c = xmlNewParserCtxt();
    in = xmlNewStringInputStream(c, X("name rest"));
    an_input("over a string", in);
    say("pushed %d", inputPush(c, in));
    text("a name", xmlParseName(c));
    an_input("  past it", c->input);
    xmlSkipBlankChars(c);
    an_input("  past the space", c->input);
    c->input->cur += 2;
    int n = 0;
    say("two on: %c, %d", xmlCurrentChar(c, &n), n);
    xmlNextChar(c);
    in = inputPop(c);
    an_input("taken out", in);
    say("  none left: %d %d", c->input == 0, c->inputNr);
    xmlFreeInputStream(in);
    say("one in another: %d %d", inputPush(c, xmlNewStringInputStream(c, X("outer"))), inputPush(c, xmlNewStringInputStream(c, X("in"))));
    say("  %d of them, %.5s in %.5s", c->inputNr, c->inputTab[1]->cur, c->inputTab[0]->cur);
    say("  after it: %c", xmlPopInput(c));
    an_input("  is left", c->input);
    say("grown %d, read %d", xmlParserInputGrow(c->input, 10), xmlParserInputRead(c->input, 10));
    xmlParserInputShrink(c->input);
    an_input("  the same", c->input);
    xmlFreeParserCtxt(c);

    // From another encoding.
    c = xmlNewParserCtxt();
    static Source latin = {"latin", "\xe9t\xe9 and more", 100};
    in = xmlNewIOInputStream(c, xmlParserInputBufferCreateIO(from_source, close_source, &latin, XML_CHAR_ENCODING_NONE), XML_CHAR_ENCODING_NONE);
    inputPush(c, in);
    xmlParserInputGrow(in, 4);
    say("another encoding: %d", xmlSwitchInputEncoding(c, in, xmlFindCharEncodingHandler("ISO-8859-1")));
    text("  is", in->cur);
    xmlFreeParserCtxt(c);

    // Of a file and of an entity.
    c = xmlNewParserCtxt();
    in = xmlNewInputFromFile(c, file("input.xml"));
    an_input("of a file", in);
    xmlFreeInputStream(in);
    xmlDocPtr d = parse("<!DOCTYPE a [<!ENTITY e 'the text'>]><a/>");
    in = xmlNewEntityInputStream(c, xmlGetDocEntity(d, X("e")));
    an_input("of an entity", in);
    xmlFreeInputStream(in);
    xmlFreeDoc(d);
    in = xmlNewStringInputStream(c, X("\xe9t\xe9"));
    in->free = 0;
    xmlFreeInputStream(in);
    xmlFreeParserCtxt(c);
    c = xmlNewParserCtxt();
    xmlSetupParserForBuffer(c, X("<set>up</set>"), "/tmp/set.xml");
    an_input("set up", c->input);
    say("parsed %d", xmlParseDocument(c));
    dump("  is", c->myDoc);
    xmlFreeDoc(c->myDoc);
    xmlFreeParserCtxt(c);

    // A context in a struct of the program's own.
    xmlParserCtxtPtr mine = malloc(sizeof *mine);
    memset(mine, 0, sizeof *mine);
    say("a struct made a context: %d, %d", xmlInitParserCtxt(mine), mine->sax != 0);
    inputPush(mine, xmlNewStringInputStream(mine, X("<mine/>")));
    say("  parsed %d", xmlParseDocument(mine));
    dump("  is", mine->myDoc);
    xmlFreeDoc(mine->myDoc);
    xmlFreeParserCtxt(mine);
}

// ---- how a name is opened

static int mine_matches(const char* name) { return !strncmp(name, "mine:", 5); }
static void* mine_opens(const char* name) {
    say("opened: %s", name);
    if (strstr(name, "nothing")) return 0;
    Source* s = malloc(sizeof *s);
    s->name = "one of mine";
    s->at = strstr(name, "dtd") ? "<!ELEMENT a ANY><!ATTLIST a from CDATA 'the dtd'>" : "<a>out of nowhere</a>";
    s->step = 100;
    return s;
}
static int mine_closes(void* p) {
    close_source(p);
    free(p);
    return 0;
}
static char g_written[256];
static int mine_writes(void* p, const char* s, int n) {
    strncat(g_written, s, n);
    return n;
}
static int mine_ends(void* p) {
    say("the end of what was written");
    return 0;
}
static void* mine_makes(const char* name) {
    say("made: %s", name);
    g_written[0] = 0;
    return g_written;
}
static xmlParserInputBufferPtr by_one(const char* name, xmlCharEncoding encoding) {
    say("asked for %s", strrchr(name, '/') ? strrchr(name, '/') + 1 : name);
    return xmlParserInputBufferCreateMem("<one>function</one>", 19, encoding);
}
static xmlOutputBufferPtr out_by_one(const char* name, xmlCharEncodingHandlerPtr encoder, int compression) {
    say("asked to make %s", strrchr(name, '/') ? strrchr(name, '/') + 1 : name);
    return xmlOutputBufferCreateIO(mine_writes, mine_ends, mine_makes("it"), encoder);
}
extern xmlParserInputBufferCreateFilenameFunc input_create __asm__("_xmlParserInputBufferCreateFilenameValue");
extern xmlOutputBufferCreateFilenameFunc output_create __asm__("_xmlOutputBufferCreateFilenameValue");
static int capitals(unsigned char* out, int* room, const unsigned char* in, int* size) {
    int n = 0;
    for (; n < *size && n < *room; ++n) out[n] = in[n] >= 'a' && in[n] <= 'z' ? in[n] - 32 : in[n];
    *room = *size = n;
    return n;
}
static void names_opened(void) {
    const int before = xmlRegisterInputCallbacks(mine_matches, mine_opens, from_source, mine_closes);
    say("registered %d", before > 0);
    xmlDocPtr d = xmlReadFile("mine:document", 0, 0);
    dump("read", d);
    xmlFreeDoc(d);
    d = xmlReadFile("mine:nothing", 0, XML_PARSE_NOERROR | XML_PARSE_NOWARNING);
    say("nothing there: %d", d == 0);
    d = xmlReadFile(file("input.xml"), 0, 0);
    dump("a file still", d);
    xmlFreeDoc(d);
    d = xmlReadMemory("<!DOCTYPE a SYSTEM 'mine:the.dtd'><a/>", 38, "mine:x", 0, XML_PARSE_DTDATTR);
    dump("a DTD of mine", d);
    xmlFreeDoc(d);
    say("taken away: %d", xmlPopInputCallbacks() == before);
    d = xmlReadFile("mine:document", 0, XML_PARSE_NOERROR | XML_PARSE_NOWARNING);
    say("nobody opens it: %d", d == 0);
    xmlCleanupInputCallbacks();
    say("none left: %d", xmlPopInputCallbacks());
    xmlRegisterInputCallbacks(mine_matches, mine_opens, from_source, mine_closes);
    d = xmlReadFile("mine:again", 0, 0);
    dump("only mine", d);
    xmlFreeDoc(d);
    xmlCleanupInputCallbacks();
    xmlRegisterDefaultInputCallbacks();

    say("registered %d", xmlRegisterOutputCallbacks(mine_matches, mine_makes, mine_writes, mine_ends) > 0);
    d = parse("<w>written</w>");
    say("saved %d", xmlSaveFile("mine:out", d));
    text("  is", g_written);
    say("a file still: %d", xmlSaveFile(file("out.xml"), d));
    remove(file("out.xml"));
    xmlPopOutputCallbacks();
    xmlCleanupOutputCallbacks();
    xmlRegisterDefaultOutputCallbacks();

    xmlParserInputBufferCreateFilenameFunc was = xmlParserInputBufferCreateFilenameDefault(by_one);
    say("one function for all: %d", was != 0);
    dump("  reads", d = (xmlFreeDoc(d), xmlReadFile(file("any.xml"), 0, 0)));
    say("  was it: %d", xmlParserInputBufferCreateFilenameDefault(was) == by_one);
    xmlOutputBufferCreateFilenameFunc out_was = xmlOutputBufferCreateFilenameDefault(out_by_one);
    say("  saves %d", xmlSaveFile(file("any.xml"), d));
    text("  is", g_written);
    say("  was it: %d", xmlOutputBufferCreateFilenameDefault(out_was) == out_by_one);
    xmlFreeDoc(d);
    d = xmlReadFile(file("input.xml"), 0, 0);
    dump("as before", d);
    xmlFreeDoc(d);
    // What the variables have, by both their names.
    say("the variables: %d %d", *__xmlParserInputBufferCreateFilenameValue() == input_create, *__xmlOutputBufferCreateFilenameValue() == output_create);
    input_create = by_one;
    output_create = out_by_one;
    d = xmlReadFile(file("any.xml"), 0, 0);
    dump("  set by hand", d);
    say("  saves %d", xmlSaveFile(file("any.xml"), d));
    xmlFreeDoc(d);
    input_create = 0;
    output_create = 0;
    xmlParserInputBufferPtr in = __xmlParserInputBufferCreateFilename(file("input.xml"), XML_CHAR_ENCODING_NONE);
    say("the functions behind them: %d", in != 0);
    xmlFreeParserInputBuffer(in);
    xmlOutputBufferPtr out = __xmlOutputBufferCreateFilename(file("out.xml"), 0, 0);
    say("  escaped: %d", xmlOutputBufferWriteEscape(out, X("a<b>\xc3\xa9"), 0));
    say("  by the program: %d", xmlOutputBufferWriteEscape(out, X("a<b"), capitals));
    say("  closed: %d", xmlOutputBufferClose(out));
    d = 0;
    FILE* f = fopen(file("out.xml"), "r");
    char all[64] = {0};
    fread(all, 1, sizeof all - 1, f);
    fclose(f);
    text("  has", all);
    remove(file("out.xml"));
    xmlThrDefParserInputBufferCreateFilenameDefault(xmlThrDefParserInputBufferCreateFilenameDefault(by_one));
    xmlThrDefOutputBufferCreateFilenameDefault(xmlThrDefOutputBufferCreateFilenameDefault(out_by_one));
}

// ---- entities outside the document

static xmlExternalEntityLoader g_own_loader;
static xmlParserInputPtr load(const char* url, const char* id, xmlParserCtxtPtr c) {
    const char* end = url ? strrchr(url, '/') : 0;
    say("load %s, %s, for one at line %d", end ? end + 1 : or_none(url), or_none(id), c && c->input ? c->input->line : -1);
    if (url && strstr(url, "string")) return xmlNewStringInputStream(c, X("<from>a string</from>"));
    if (url && strstr(url, "none")) return 0;
    if (url && strstr(url, "stream")) {
        static Source s;
        s.name = "the entity's stream";
        s.at = "<from>a stream</from>";
        s.step = 7;
        return xmlNewIOInputStream(c, xmlParserInputBufferCreateIO(from_source, close_source, &s, XML_CHAR_ENCODING_NONE), XML_CHAR_ENCODING_NONE);
    }
    return g_own_loader(url, id, c);
}
static void referred(xmlEntityPtr e, xmlNodePtr first, xmlNodePtr last) {
    say("the first reference to %s: %s to %s", e->name, or_none(first ? first->name : 0), or_none(last ? last->name : 0));
}
static void loaded(void) {
    static const char kDoc[] =
        "<!DOCTYPE a [<!ENTITY s SYSTEM 'string.xml'><!ENTITY t PUBLIC '-//T' 'stream.xml'><!ENTITY f SYSTEM 'input.xml'>"
        "<!ENTITY n SYSTEM 'none.xml'>]>\n<a>&s;&t;\n&f;</a>";
    g_own_loader = xmlGetExternalEntityLoader();
    say("a loader: %d", g_own_loader != 0);
    xmlSetExternalEntityLoader(load);
    say("  is mine: %d", xmlGetExternalEntityLoader() == load);
    xmlSetEntityReferenceFunc(referred);
    xmlDocPtr d = xmlReadMemory(kDoc, sizeof kDoc - 1, file("doc.xml"), 0, XML_PARSE_NOENT);
    dump("with its entities", d);
    xmlFreeDoc(d);
    xmlSetEntityReferenceFunc(0);
    // With a context of the program's.
    xmlParserCtxtPtr c = xmlNewParserCtxt();
    d = xmlCtxtReadMemory(c, kDoc, sizeof kDoc - 1, file("doc.xml"), 0, XML_PARSE_NOENT);
    say("the same by a context: %d", d != 0);
    xmlFreeDoc(d);
    xmlParserInputPtr in = xmlLoadExternalEntity(file("input.xml"), 0, c);
    an_input("loaded by itself", in);
    xmlFreeInputStream(in);
    xmlSetExternalEntityLoader(xmlNoNetExternalEntityLoader);
    in = xmlLoadExternalEntity(file("input.xml"), 0, c);
    an_input("  not from a network", in);
    say("  no answer from a server: %d", xmlCheckHTTPInput(c, in) == in);
    xmlFreeInputStream(in);
    in = xmlNoNetExternalEntityLoader("http://example.com/x.xml", 0, c);
    an_input("  nor this", in);
    xmlSetExternalEntityLoader(g_own_loader);
    in = xmlLoadExternalEntity(file("input.xml"), 0, c);
    an_input("  as before", in);
    xmlFreeInputStream(in);
    xmlFreeParserCtxt(c);
    c = xmlCreateEntityParserCtxt(X(file("input.xml")), 0, 0);
    say("a context for one: %d, parsed %d", c != 0, xmlParseExtParsedEnt(c));
    dump("  is", c->myDoc);
    xmlFreeDoc(c->myDoc);
    xmlFreeParserCtxt(c);
    d = xmlParseEntity(file("input.xml"));
    dump("an entity by itself", d);
    xmlFreeDoc(d);
}

// ---- the parser's parts

static xmlParserCtxtPtr over(const char* s) {
    xmlParserCtxtPtr c = xmlNewParserCtxt();
    inputPush(c, xmlNewStringInputStream(c, X(s)));
    return c;
}
static void remains(xmlParserCtxtPtr c) {
    text("  leaves", c->input ? c->input->cur : 0);
    say("  error %d", c->errNo);
    if (c->myDoc) xmlFreeDoc(c->myDoc);
    c->myDoc = 0;
    xmlFreeParserCtxt(c);
}
static void on_generic(void* context, const char* format, ...) {
    char line[300];
    va_list ap;
    va_start(ap, format);
    vsnprintf(line, sizeof line, format, ap);
    va_end(ap);
    text((const char*)context, line);
}
static void on_structured(void* context, xmlErrorPtr e) { error(context ? "  told, of one's own" : "  told", e); }
// xmlErrMemory, by each of the ways an error can go.
static void no_memory(void) {
    xmlSetGenericErrorFunc("  generic", on_generic);
    for (int way = 0; way < 6; ++way) {
        xmlParserCtxtPtr c = over("one\ntwo <three");
        c->input->cur += 5;
        c->input->line = 2;
        c->input->col = 2;
        say("no memory, %d", way);
        if (way == 1) c->input->filename = (const char*)xmlStrdup(X("a.xml"));
        if (way == 2) c->sax->error = on_generic, c->userData = "  its own";
        if (way == 3) c->sax->serror = on_structured, c->userData = c;
        if (way == 4) xmlSetStructuredErrorFunc(0, on_structured);
        if (way == 5) inputPush(c, xmlNewStringInputStream(c, X("inside")));
        xmlErrMemory(c, way == 5 ? 0 : "a program's");
        say("  %d %d %d %d", c->errNo, c->wellFormed, c->disableSAX, c->instate);
        error("  the parser's", &c->lastError);
        error("  the last", xmlGetLastError());
        xmlResetLastError();
        xmlErrMemory(c, "again");
        error("  the last", xmlGetLastError());
        remains(c);
        xmlSetStructuredErrorFunc(0, 0);
    }
    xmlErrMemory(0, "no parser's");
    error("  the last", xmlGetLastError());
    xmlErrMemory(0, 0);
    xmlResetLastError();
    xmlSetGenericErrorFunc(0, 0);
}
static void values_of(xmlEnumerationPtr e) {
    for (xmlEnumerationPtr v = e; v; v = v->next) text("  one of", v->name);
    xmlFreeEnumeration(e);
}
static void content_of(xmlElementContentPtr e, int depth) {
    if (!e) return;
    say("  %*s%d %d %s", 2 * depth, "", e->type, e->ocur, or_none(e->name));
    content_of(e->c1, depth + 1);
    content_of(e->c2, depth + 1);
}
static void parts(void) {
    xmlParserCtxtPtr c;
    xmlChar* s = 0;
    xmlEnumerationPtr e = 0;
#define PART(input, ...) c = over(input); __VA_ARGS__; remains(c)
    PART("name>", text("a name", xmlParseName(c)));
    PART("12.a b", owned("a token", xmlParseNmtoken(c)));
    PART("'a &lt; &#65;' b", owned("a value", xmlParseAttValue(c)));
    PART("k = 'v' l", text("an attribute", xmlParseAttribute(c, &s)); owned("  is", s));
    PART("&#x41;&#66;", say("a character: %d", xmlParseCharRef(c)));
    PART("<!-- said -->x", xmlParseComment(c));
    PART("<?pi of data?>x", xmlParsePI(c));
    PART("pi x", text("a target", xmlParsePITarget(c)));
    PART("\"lit\"x", owned("a literal", xmlParseSystemLiteral(c)));
    PART("'-//P'x", owned("a public one", xmlParsePubidLiteral(c)));
    PART("PUBLIC '-//P' 'sys'x", s = 0; owned("an external ID", xmlParseExternalID(c, &s, 1)); owned("  public", s));
    PART("version='1.0' x", owned("a version", xmlParseVersionInfo(c)));
    PART("1.1x", owned("a number", xmlParseVersionNum(c)));
    PART("UTF-8x", owned("an encoding", xmlParseEncName(c)));
    PART("encoding='UTF-8' x", text("declared", xmlParseEncodingDecl(c)));
    PART(" standalone='yes' x", say("standalone: %d", xmlParseSDDecl(c)));
    PART("<?xml version='1.0'?><a/>", xmlParseXMLDecl(c); text("  version", c->version));
    PART("<?xml version='1.0' encoding='UTF-8'?>x", xmlParseTextDecl(c));
    PART("'an &e; value'x", s = 0; owned("an entity's value", xmlParseEntityValue(c, &s)); owned("  as written", s));
    PART("#FIXED 'one'x", s = 0; say("a default: %d", xmlParseDefaultDecl(c, &s)); owned("  is", s));
    PART("(one|two)x", say("values: %d", xmlParseEnumeratedType(c, &e)); values_of(e));
    PART("NMTOKENx", e = 0; say("a type: %d %d", xmlParseAttributeType(c, &e), e == 0));
    PART("one | two )x", values_of(xmlParseNotationType(c)));
    PART("one | two )x", values_of(xmlParseEnumerationType(c)));
    xmlElementContentPtr content = 0;
    PART("(a, (b | c)*, d?)x", say("a content: %d", xmlParseElementContentDecl(c, X("e"), &content)); content_of(content, 0); xmlFreeElementContent(content));
    PART("a | b)*>x", content = xmlParseElementChildrenContentDecl(c, c->input->id); content_of(content, 0); xmlFreeElementContent(content));
    PART("#PCDATA | a)*>x", content = xmlParseElementMixedContentDecl(c, c->input->id); content_of(content, 0); xmlFreeElementContent(content));
    PART("<a k='1'><b/>t</a>x", xmlParseElement(c); dump("an element", c->myDoc));
    PART("<b/></a>", xmlParseContent(c));
    PART("<!-- c --></a>", xmlParseContent(c));
    PART("<a k='1' l='2'>t</a>x", text("a start", xmlParseStartTag(c)));
    PART("text]]>", xmlParseCharData(c, 0));
    PART("</a>x", namePush(c, X("a")); xmlParseEndTag(c));
    PART("&lt;x", xmlParseReference(c));
    static const char kWithEntity[] = "<!DOCTYPE a [<!ENTITY % p '<!ELEMENT a ANY>'>]><a/>";
    PART("%p;x", c->myDoc = parse(kWithEntity); c->inSubset = 1; xmlParsePEReference(c); say("  inputs %d", c->inputNr));
    PART("%p;x", c->myDoc = parse(kWithEntity); c->inSubset = 1; c->instate = XML_PARSER_DTD; xmlParserHandlePEReference(c); say("  inputs %d", c->inputNr));
    PART("<![CDATA[raw]]>x", xmlParseCDSect(c));
    PART("<!-- a --> <?b?> <c/>", xmlParseMisc(c));
    PART("<!DOCTYPE a [<!ENTITY e 'v'>]><a/>", xmlParseDocTypeDecl(c); text("  of", c->intSubName));
    PART("&amp;x", xmlEntityPtr a = xmlParseEntityRef(c); text("an entity", a ? a->name : 0));
    PART("a:b c", owned("a name", xmlSplitQName(c, X("a:b"), &s)); owned("  prefix", s));
    PART("x", say("names: %d", namePush(c, X("one"))); text("  is", c->name); text("  taken", namePop(c)); say("  none: %d", c->name == 0));

    // Its open elements, by hand.
    c = over("x");
    c->myDoc = xmlNewDoc(X("1.0"));
    xmlNodePtr outer = xmlNewDocNode(c->myDoc, 0, X("outer"), 0), within = xmlNewChild(outer, 0, X("within"), 0);
    xmlDocSetRootElement(c->myDoc, outer);
    say("none open: %d", nodePop(c) == 0);
    say("opened: %d %d, %d deep", nodePush(c, outer), nodePush(c, within), c->nodeNr);
    say("  the last is where it is: %d, below %d", c->node == within, c->nodeTab[0] == outer);
    say("closed: %d", nodePop(c) == within);
    say("  back in the other: %d, %d deep", c->node == outer, c->nodeNr);
    say("closed: %d, in none %d", nodePop(c) == outer, c->node == 0);
    xmlFreeDoc(c->myDoc);
    c->myDoc = 0;
    xmlFreeParserCtxt(c);

    // The declarations, into a DTD.
    static const char kDeclared[] =
        "<!ELEMENT a (b|c)*><!ATTLIST a k (x|y) 'x' n NMTOKEN #REQUIRED><!ENTITY e 'v'><!NOTATION g SYSTEM 'g'><!ENTITY % p 'q'>rest";
    c = over(kDeclared);
    c->myDoc = xmlNewDoc(X("1.0"));
    xmlCreateIntSubset(c->myDoc, X("a"), 0, 0);
    c->inSubset = 1;
    say("an element's: %d", xmlParseElementDecl(c));
    xmlParseAttributeListDecl(c);
    xmlParseEntityDecl(c);
    xmlParseNotationDecl(c);
    xmlParseMarkupDecl(c);
    dump("declared", c->myDoc);
    remains(c);
    c = over("<!ELEMENT a ANY>");
    c->myDoc = xmlNewDoc(X("1.0"));
    c->myDoc->extSubset = xmlNewDtd(c->myDoc, X("a"), 0, X("a.dtd"));
    c->inSubset = 2;
    xmlParseExternalSubset(c, 0, X("a.dtd"));
    say("a subset: %d", xmlGetDtdElementDesc(c->myDoc->extSubset, X("a")) != 0);
    remains(c);

    say("languages: %d %d %d", xmlCheckLanguageID(X("en")), xmlCheckLanguageID(X("en-GB")), xmlCheckLanguageID(X("1")));
    xmlChar to[8] = {0};
    say("a character: %d", xmlCopyChar(0, to, 0x20ac));
    text("  is", to);
    memset(to, 0, sizeof to);
    say("another: %d", xmlCopyCharMultiByte(to, 0xe9));
    text("  is", to);
    int n = 0;
    say("read: %#x, %d", xmlStringCurrentChar(0, X("\xe2\x82\xacx"), &n), n);
    no_memory();
    // Old ones, that do nothing but say so.
    c = over("a:b");
    say("old: %d %d %d", xmlDecodeEntities(c, 1, 0, 0, 0, 0) == 0, xmlNamespaceParseNCName(c) == 0, xmlNamespaceParseNSDef(c) == 0);
    say("old: %d %d %d", xmlNamespaceParseQName(c, &s) == 0, xmlParseQuotedString(c) == 0, xmlScanName(c) == 0);
    xmlParseNamespace(c);
    xmlParserHandleReference(c);
    xmlHandleEntity(c, 0);
    remains(c);
}

// ---- a piece of a document

static void started(void* context, const xmlChar* name, const xmlChar** attributes) {
    say("%s: <%s", (const char*)context, name);
}
static void ended(void* context, const xmlChar* name) { say("%s: </%s", (const char*)context, name); }
static void heard(void* context, const xmlChar* s, int n) { say("%s: %.*s", (const char*)context, n, s); }
static void declared(void* context, const xmlChar* name, int type, xmlElementContentPtr content) {
    say("%s declared", name);
    xmlSAX2ElementDecl(context, name, type, content);
}
static void siblings(const char* what, xmlNodePtr n) {
    for (; n; n = n->next) {
        place(what, n);
        say("  no parent %d", n->parent == 0);
    }
}
static void pieces(void) {
    xmlDocPtr d = parse("<!DOCTYPE a [<!ENTITY e 'v'>]><a/>");
    xmlNodePtr list = 0;
    int rc = xmlParseBalancedChunkMemory(d, 0, 0, 0, X("one<two/>three"), &list);
    say("a piece: %d", rc);
    siblings("  has", list);
    xmlFreeNodeList(list);
    list = 0;
    rc = xmlParseBalancedChunkMemoryRecover(d, 0, 0, 0, X("one<two>three"), &list, 1);
    say("an open one: %d", rc);
    siblings("  has", list);
    xmlFreeNodeList(list);
    xmlSAXHandler h;
    memset(&h, 0, sizeof h);
    h.startElement = started;
    h.endElement = ended;
    h.characters = heard;
    say("told of: %d", xmlParseBalancedChunkMemory(d, &h, "a piece", 0, X("one<two/>three"), 0));
    memset(&h, 0, sizeof h);
    xmlSAXVersion(&h, 2);
    h.characters = xmlSAX2Characters;
    list = 0;
    rc = xmlParseBalancedChunkMemory(d, &h, 0, 0, X("<x>by its own</x>"), &list);
    say("by a table of its own: %d", rc);
    siblings("  has", list);
    xmlFreeNodeList(list);
    list = 0;
    rc = xmlParseExternalEntity(d, 0, 0, 0, X(file("input.xml")), 0, &list);
    say("from a file: %d", rc);
    siblings("  has", list);
    xmlFreeNodeList(list);
    xmlParserCtxtPtr c = xmlNewParserCtxt();
    c->myDoc = d;
    list = 0;
    rc = xmlParseCtxtExternalEntity(c, X(file("input.xml")), 0, &list);
    say("in a context: %d", rc);
    siblings("  has", list);
    xmlFreeNodeList(list);
    c->myDoc = 0;
    xmlFreeParserCtxt(c);
    xmlFreeDoc(d);

    FILE* f = fopen(file("a.dtd"), "w");
    fputs("<!ELEMENT a (b)><!ELEMENT b EMPTY><!ATTLIST b k CDATA #IMPLIED>", f);
    fclose(f);
    xmlDtdPtr t = xmlIOParseDTD(0, xmlParserInputBufferCreateFilename(file("a.dtd"), XML_CHAR_ENCODING_NONE), XML_CHAR_ENCODING_NONE);
    say("a DTD: %d, %d", t != 0, xmlGetDtdElementDesc(t, X("b")) != 0);
    xmlFreeDtd(t);
    xmlSAXVersion(&h, 2);
    h.elementDecl = declared;
    t = xmlIOParseDTD(&h, xmlParserInputBufferCreateFilename(file("a.dtd"), XML_CHAR_ENCODING_NONE), XML_CHAR_ENCODING_NONE);
    say("  told of: %d, of no document %d", t != 0, t && t->doc == 0);
    xmlFreeDtd(t);
    t = xmlSAXParseDTD(&h, 0, X(file("a.dtd")));
    say("  by its name: %d", t != 0);
    xmlFreeDtd(t);
    t = xmlSAXParseDTD(0, 0, X(file("a.dtd")));
    say("  with no table: %d", t != 0);
    xmlFreeDtd(t);
    remove(file("a.dtd"));
    memset(&h, 0, sizeof h);
    xmlSAXVersion(&h, 2);
    d = xmlSAXParseEntity(&h, file("input.xml"));
    say("an entity with a table: %d", d != 0);
    xmlFreeDoc(d);
}

// ---- settings by name, and where a node was read

static void settings(void) {
    const char* names[64];
    int n = 64;
    const int all = xmlGetFeaturesList(&n, names);
    say("%d settings, %d", all, n);
    xmlParserCtxtPtr c = xmlNewParserCtxt();
    for (int i = 0; i < n; ++i) {
        void* v = 0;
        const int rc = xmlGetFeature(c, names[i], &v);
        const int plain = strncmp(names[i], "SAX", 3) && strcmp(names[i], "user data") && strcmp(names[i], "document");
        say("  %s: %d %d", names[i], rc, plain ? (int)(long)v : v != 0);
    }
    int one = 1, got = 0;
    say("set: %d %d %d", xmlSetFeature(c, "substitute entities", &one), xmlSetFeature(c, "gather line info", &one), xmlSetFeature(c, "no such", &one));
    say("  is %d %d, asked %d %d", c->replaceEntities, c->record_info, xmlGetFeature(c, "gather line info", &got), got);
    void* fn = started;
    say("  a handler: %d %d", xmlSetFeature(c, "SAX function startElement", &fn), c->sax->startElement == started);
    void* own = xmlSAX2StartElement;
    xmlSetFeature(c, "SAX function startElement", &own);

    inputPush(c, xmlNewStringInputStream(c, X("<a>\n<b>x</b>\n<c/></a>")));
    xmlParseDocument(c);
    xmlDocPtr d = c->myDoc;
    xmlNodePtr b = xmlDocGetRootElement(d)->children->next;
    say("%lu nodes noted", c->node_seq.length);
    const xmlParserNodeInfo* i = xmlParserFindNodeInfo(c, b);
    say("  one is: %d, to line %lu, %lu", i && i->node == b, i ? i->end_line : 0, i ? i->end_pos : 0);
    say("  in its place: %d", c->node_seq.buffer[xmlParserFindNodeInfoIndex(&c->node_seq, b)].node == b);
    xmlParserNodeInfo more = {(xmlNodePtr)d, 1, 2, 3, 4};
    xmlParserAddNodeInfo(c, &more);
    i = xmlParserFindNodeInfo(c, (xmlNodePtr)d);
    say("  another: %lu, %lu", c->node_seq.length, i ? i->end_line : 0);
    xmlClearNodeInfoSeq(&c->node_seq);
    say("  none: %lu %d", c->node_seq.length, c->node_seq.buffer == 0);
    xmlParserNodeInfoSeq seq = {1, 2, 0};
    xmlInitNodeInfoSeq(&seq);
    say("  one of its own: %lu %lu %d, %lu", seq.maximum, seq.length, seq.buffer == 0, xmlParserFindNodeInfoIndex(&seq, b));
    xmlFreeDoc(d);
    xmlFreeParserCtxt(c);
}

// ---- HTML

static void html(void) {
    htmlInitAutoClose();
    static const char* const kTags[] = {"p", "IMG", "table", "font", "nonsense"};
    for (int i = 0; i < 5; ++i) {
        const htmlElemDesc* e = htmlTagLookup(X(kTags[i]));
        if (!e) {
            say("%s: none", kTags[i]);
            continue;
        }
        say("%s: %s, %d %d %d %d %d %d %d, %s, %s", kTags[i], e->name, e->startTag, e->endTag, e->saveEndTag, e->empty, e->depr, e->dtd, e->isinline, e->desc, or_none(e->defaultsubelt));
        for (const char** s = e->attrs_req; s && *s; ++s) say("  needs %s", *s);
        say("  k %d, src %d, p in it %d, img in it %d", htmlAttrAllowed(e, X("k"), 1), htmlAttrAllowed(e, X("src"), 0), htmlElementAllowedHere(e, X("p")),
            htmlElementStatusHere(e, htmlTagLookup(X("img"))));
    }
    const htmlEntityDesc* e = htmlEntityLookup(X("eacute"));
    say("an entity: %u %s %s, %d", e->value, e->name, e->desc, htmlEntityValueLookup(233) == e);
    say("  none: %d %d", htmlEntityLookup(X("nonsense")) == 0, htmlEntityValueLookup(5) == 0);
    htmlDocPtr d = htmlReadDoc(X("<html><body><p align='left'>x<li>y</body></html>"), 0, 0, 0);
    xmlNodePtr body = xmlDocGetRootElement(d)->children;
    say("a node: %d %d", htmlNodeStatus(body, 0), htmlNodeStatus(body->children, 1));
    say("closed by another: %d %d", htmlAutoCloseTag(d, X("p"), body), htmlAutoCloseTag(d, X("b"), body));
    xmlFreeDoc(d);
    say("omitted: %d %d", htmlHandleOmittedElem(0), htmlHandleOmittedElem(1));
    unsigned char out[64];
    int room = 63, size = 9;
    int rc = UTF8ToHtml(out, &room, (const unsigned char*)"a<\xc3\xa9\xe2\x82\xac" "bc", &size);
    out[room] = 0;
    say("as HTML: %d, %d, %d, %s", rc, room, size, out);
    room = 63, size = 5;
    rc = htmlEncodeEntities(out, &room, (const unsigned char*)"<\"\xc3\xa9'", &size, '"');
    out[room] = 0;
    say("escaped: %d, %d, %d, %s", rc, room, size, out);
    htmlParserCtxtPtr c = htmlCreateMemoryParserCtxt("&#65;&eacute;<b>x</b>", 21);
    say("a character: %d", htmlParseCharRef(c));
    const xmlChar* name = 0;
    e = htmlParseEntityRef(c, &name);
    say("an entity: %s, %s", or_none(name), e ? e->name : "none");
    c->myDoc = htmlNewDocNoDtD(0, 0);
    htmlParseElement(c);
    dump("an element", c->myDoc);
    remains(c);
}

// ---- the reader over a buffer

static void readers(void) {
    Source s = {"the reader's", "<a><b>x</b></a>", 6};
    xmlParserInputBufferPtr in = xmlParserInputBufferCreateIO(from_source, close_source, &s, XML_CHAR_ENCODING_NONE);
    xmlTextReaderPtr r = xmlNewTextReader(in, "/tmp/r.xml");
    int n = 0;
    while (xmlTextReaderRead(r) == 1) ++n;
    say("%d nodes read", n);
    xmlFreeTextReader(r);
    xmlFreeParserInputBuffer(in);
    Source t = {"set up again", "<c/>", 6};
    r = xmlReaderForDoc(X("<x/>"), 0, 0, 0);
    say("set up: %d", xmlTextReaderSetup(r, xmlParserInputBufferCreateIO(from_source, close_source, &t, XML_CHAR_ENCODING_NONE), 0, 0, 0));
    xmlTextReaderRead(r);
    text("  is", xmlTextReaderConstName(r));
    in = xmlTextReaderGetRemainder(r);
    say("the rest of it: %d", in != 0);
    xmlFreeTextReader(r);
    if (in) xmlFreeParserInputBuffer(in);
}

void inputs(void) {
    say("== inputs");
    buffers();
    inputs_of();
    names_opened();
    loaded();
    parts();
    pieces();
    settings();
    html();
    readers();
    remove(file("input.xml"));
}
