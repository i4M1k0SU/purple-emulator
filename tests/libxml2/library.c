#include "guest.h"

#pragma clang diagnostic ignored "-W#warnings"
#include <libxml/DOCBparser.h>
#include <libxml/SAX.h>
#include <libxml/globals.h>
#include <libxml/threads.h>
#include <libxml/xlink.h>
#include <libxml/xmlmemory.h>
#include <pthread.h>

// Which the newest headers make the C library's.
#undef xmlFree
#undef xmlMalloc
#undef xmlMallocAtomic
#undef xmlMemStrdup
#undef xmlRealloc
#undef xmlMallocAtomicLoc
#undef xmlMallocLoc
#undef xmlMemFree
#undef xmlMemMalloc
#undef xmlMemRealloc
#undef xmlMemStrdupLoc
#undef xmlMemoryStrdup
#undef xmlReallocLoc

// The library itself: what a new thread starts with, memory, mutexes, the
// nodes a program is told of, encodings it adds, and the names of before 2.6.

// ---- the variables of a thread there is not yet

static void* start(void* context) {
    say("a new thread: %d %d %d %d %d %d %d", xmlKeepBlanksDefaultValue, xmlSubstituteEntitiesDefaultValue,
        xmlLineNumbersDefaultValue, xmlLoadExtDtdDefaultValue, xmlDoValidityCheckingDefaultValue,
        xmlGetWarningsDefaultValue, xmlPedanticParserDefaultValue);
    say("  %d %d %d %d", xmlSaveNoEmptyTags, xmlIndentTreeOutput, xmlDefaultBufferSize,
        xmlBufferAllocScheme == XML_BUFFER_ALLOC_DOUBLEIT);
    text("  the indent", xmlTreeIndentString);
    say("  errors go to %s", xmlGenericErrorContext ? (const char*)xmlGenericErrorContext : "nothing");
    say("  the thread is the one that made it: %d", xmlGetThreadId() == *(int*)context);
    // The struct is the variables, on a thread of its own.
    state_of_thread();
    say("  written to the state, the variable is %d", xmlSaveNoEmptyTags);
    xmlDocPtr d = parse("<a> <b/> </a>");
    dump("  what it reads", d);
    xmlFreeDoc(d);
    // One of the parser's own is worded otherwise by a later version.
    xmlGenericError(xmlGenericErrorContext, "%s", "an error of the program's");
    return 0;
}

static void says(void* context, const char* format, ...) {
    char s[256];
    va_list ap;
    va_start(ap, format);
    vsnprintf(s, sizeof s, format, ap);
    va_end(ap);
    say("%s says: %s", context ? (const char*)context : "nobody", s);
}

static void of_threads(void) {
    say("were: %d %d %d %d", xmlThrDefKeepBlanksDefaultValue(0), xmlThrDefSubstituteEntitiesDefaultValue(1),
        xmlThrDefLineNumbersDefaultValue(1), xmlThrDefLoadExtDtdDefaultValue(4));
    say("were: %d %d %d %d", xmlThrDefDoValidityCheckingDefaultValue(0), xmlThrDefGetWarningsDefaultValue(0),
        xmlThrDefPedanticParserDefaultValue(1), xmlThrDefParserDebugEntities(0));
    say("were: %d %d %d %d", xmlThrDefSaveNoEmptyTags(1), xmlThrDefIndentTreeOutput(1),
        xmlThrDefDefaultBufferSize(512), xmlThrDefBufferAllocScheme(XML_BUFFER_ALLOC_DOUBLEIT));
    text("was", xmlThrDefTreeIndentString("\t"));
    xmlThrDefSetGenericErrorFunc((void*)"a new thread's", says);
    say("this thread is still at %d %d %d", xmlKeepBlanksDefaultValue, xmlSubstituteEntitiesDefaultValue,
        xmlDefaultBufferSize);
    int me = xmlGetThreadId();
    pthread_t t;
    if (!pthread_create(&t, 0, start, &me)) pthread_join(t, 0);
    say("are: %d %d %d %d", xmlThrDefKeepBlanksDefaultValue(1), xmlThrDefSubstituteEntitiesDefaultValue(0),
        xmlThrDefLineNumbersDefaultValue(0), xmlThrDefLoadExtDtdDefaultValue(0));
    say("are: %d %d %d %d", xmlThrDefGetWarningsDefaultValue(1), xmlThrDefPedanticParserDefaultValue(0),
        xmlThrDefSaveNoEmptyTags(0), xmlThrDefDefaultBufferSize(4096));
    text("is", xmlThrDefTreeIndentString("  "));
    xmlThrDefBufferAllocScheme(XML_BUFFER_ALLOC_EXACT);
    xmlThrDefSetGenericErrorFunc(0, 0);
    xmlThrDefSetStructuredErrorFunc(0, 0);
    state_of_its_own();
}

// ---- memory

static void memory(void) {
    const int used = xmlMemUsed(), blocks = xmlMemBlocks();
    char* a = xmlMemMalloc(100);
    char* b = xmlMallocLoc(20, "library.c", 1);
    char* c = xmlMallocAtomicLoc(3, "library.c", 2);
    char* s = xmlMemoryStrdup("a string");
    char* t = xmlMemStrdupLoc("another", "library.c", 3);
    memset(a, 'a', 100);
    say("used %d in %d", xmlMemUsed() - used, xmlMemBlocks() - blocks);
    a = xmlMemRealloc(a, 1000);
    b = xmlReallocLoc(b, 10, "library.c", 4);
    say("used %d in %d, and what was there is: %d", xmlMemUsed() - used, xmlMemBlocks() - blocks,
        a[0] == 'a' && a[99] == 'a');
    text("copied", s);
    text("copied", t);
    xmlMemFree(a);
    xmlMemFree(b);
    xmlMemFree(c);
    xmlMemFree(s);
    xmlMemFree(t);
    xmlMemFree(0);
    say("used %d in %d", xmlMemUsed() - used, xmlMemBlocks() - blocks);
    xmlFreeFunc release = 0;
    xmlMallocFunc get = 0, atomic = 0;
    xmlReallocFunc again = 0;
    xmlStrdupFunc copy = 0;
    say("its functions: %d", xmlMemGet(&release, &get, &again, &copy));
    char* block = get(16);
    block = again(block, 64);
    strcpy(block, "a block");
    char* copied = copy(block);
    text("copied by them", copied);
    release(block);
    release(copied);
    say("and with the one for text: %d", xmlGcMemGet(&release, &get, &atomic, &again, &copy));
    block = atomic(8);
    release(block);
    FILE* f = fopen(file("memory"), "w");
    xmlMemDisplay(f);
    xmlMemDisplayLast(f, 10);
    fclose(f);
    f = fopen(file("memory"), "r");
    for (char line[200]; f && fgets(line, sizeof line, f);) text("displayed", line);
    if (f) fclose(f);
    f = fopen(file("memory"), "w");
    xmlMemShow(f, 5);
    fclose(f);
    f = fopen(file("memory"), "r");
    char line[200] = "";
    if (f && fgets(line, sizeof line, f)) say("shown: %d", strncmp(line, "      MEMORY ALLOCATED : ", 25));
    if (f) fclose(f);
}

// ---- mutexes

// A program's own functions to allocate with. A block of theirs has sixteen
// bytes before it, so that no other function can free one and a string from
// anywhere else is told apart.
static const char kMark[] = "of the program's";
static int g_blocks, g_strangers;
static void* own_malloc(size_t n) {
    char* p = malloc(n + 16);
    memcpy(p, kMark, 16);
    ++g_blocks;
    return p + 16;
}
static int is_own(const void* p) { return p && !memcmp((const char*)p - 16, kMark, 16); }
static void own_free(void* p) {
    if (!is_own(p)) {
        ++g_strangers;
        return;
    }
    memset((char*)p - 16, 0, 16);
    --g_blocks;
    free((char*)p - 16);
}
static void* own_realloc(void* p, size_t n) {
    if (!p) return own_malloc(n);
    if (!is_own(p)) return 0;
    char* q = realloc((char*)p - 16, n + 16);
    return q + 16;
}
static char* own_strdup(const char* s) { return strcpy(own_malloc(strlen(s) + 1), s); }

static void is_mine(const char* what, xmlChar* s) {
    say("%s: \"%s\", the program's: %d", what, s ? (const char*)s : "(none)", is_own(s));
    if (s) xmlFree(s);
}
static void allocated(void) {
    xmlFreeFunc release;
    xmlMallocFunc get, atomic;
    xmlReallocFunc again;
    xmlStrdupFunc copy;
    xmlGcMemGet(&release, &get, &atomic, &again, &copy);
    say("the variables are those: %d %d %d %d %d", release == xmlFree, get == xmlMalloc, atomic == xmlMallocAtomic,
        again == xmlRealloc, copy == xmlMemStrdup);
    say("not without each: %d %d", xmlMemSetup(own_free, own_malloc, 0, own_strdup),
        xmlGcMemSetup(own_free, own_malloc, 0, own_realloc, own_strdup));
    say("as they were: %d", xmlMalloc == get);
    // What was made before them is gone before them.
    xmlDocPtr d = parse("<a b='c'>text &amp; more<e/></a>");
    say("set: %d", xmlMemSetup(own_free, own_malloc, own_realloc, own_strdup));
    say("the variables: %d %d %d %d %d", xmlFree == own_free, xmlMalloc == own_malloc, xmlMallocAtomic == own_malloc,
        xmlRealloc == own_realloc, xmlMemStrdup == own_strdup);
    g_blocks = g_strangers = 0;
    is_mine("a copy", xmlStrdup(X("copied")));
    is_mine("a part", xmlStrsub(X("copied"), 1, 3));
    is_mine("longer", xmlStrcat(xmlStrdup(X("one")), X(" two")));
    is_mine("longer than none", xmlStrncat(0, X("three"), 2));
    is_mine("by its own", (xmlChar*)own_strdup("own"));
    xmlChar* prefix = 0;
    is_mine("a name", xmlSplitQName2(X("p:local"), &prefix));
    is_mine("  its prefix", prefix);
    xmlNodePtr root = xmlDocGetRootElement(d);
    is_mine("an attribute", xmlGetProp(root, X("b")));
    is_mine("a content", xmlNodeGetContent(root));
    is_mine("a path", xmlGetNodePath(root->last));
    is_mine("escaped", xmlEncodeSpecialChars(d, X("a < b")));
    xmlChar* whole = 0;
    int n = 0;
    xmlDocDumpMemory(d, &whole, &n);
    say("%d bytes", n);
    is_mine("written", whole);
    is_mine("a cast", xmlXPathCastNumberToString(12.5));
    is_mine("an address", xmlBuildURI(X("b"), X("http://h/a")));
    xmlURIPtr uri = xmlParseURI("http://host/path");
    // A string of the program's in place of one of the library's.
    xmlFree(uri->path);
    uri->path = (char*)xmlStrdup(X("/other"));
    is_mine("an address again", xmlSaveUri(uri));
    xmlFreeURI(uri);
    xmlBufferPtr b = xmlBufferCreate();
    xmlBufferCat(b, X("in a buffer"));
    is_mine("out of a buffer", xmlBufferDetach(b));
    xmlBufferFree(b);
    xmlNodePtr eaten = xmlNewNodeEatName(0, xmlStrdup(X("eaten")));
    text("a node of a name given away", eaten->name);
    xmlFreeNode(eaten);
    xmlXPathObjectPtr o = xmlXPathWrapString(xmlStrdup(X("wrapped")));
    text("a string given away", o->stringval);
    xmlXPathFreeObject(o);
    say("left: %d", g_blocks);
    say("and with the one for text: %d", xmlGcMemSetup(release, get, atomic, again, copy));
    say("as it was: %d %d", xmlFree == release, xmlMallocAtomic == atomic);
    xmlFreeDoc(d);
    // By the variables themselves, which are the program's to write.
    xmlFree = own_free;
    xmlMalloc = own_malloc;
    xmlMallocAtomic = own_malloc;
    is_mine("by the variables", xmlStrdup(X("written there")));
    xmlFree = release;
    xmlMalloc = get;
    xmlMallocAtomic = atomic;
    // The library's own functions that count, which its programs set.
    const int used = xmlMemUsed();
    say("counted: %d", xmlMemSetup(xmlMemFree, xmlMemMalloc, xmlMemRealloc, xmlMemoryStrdup));
    xmlChar* counted = xmlStrdup(X("counted"));
    say("  more is used: %d", xmlMemUsed() - used >= 8);
    say("  its size: %d", (int)xmlMemUsed() > 0);
    xmlFree(counted);
    say("  and no more: %d", xmlMemUsed() - used);
    xmlGcMemSetup(release, get, atomic, again, copy);

    // Which the headers give by a function alone.
    extern int old_compatibility __asm__("_oldXMLWDcompatibility");
    say("a variable nobody reads: %d, by a function: %d", old_compatibility, &old_compatibility == __oldXMLWDcompatibility());
    say("the depth: %u", xmlParserMaxDepth);
    xmlParserMaxDepth = 4;
    xmlDocPtr shallow = parse("<a><a><a/></a></a>"), deep = parse("<a><a><a><a><a><a/></a></a></a></a></a>");
    say("under it: %d, past it: %d", shallow != 0, deep != 0);
    error("  last", xmlGetLastError());
    xmlResetLastError();
    xmlFreeDoc(shallow);
    xmlFreeDoc(deep);
    xmlParserMaxDepth = 256;
    deep = parse("<a><a><a><a><a><a/></a></a></a></a></a>");
    say("as it was: %d", deep != 0);
    xmlFreeDoc(deep);
}

static xmlMutexPtr g_mutex;
static xmlRMutexPtr g_nesting;
static int g_count;
static void* counting(void* unused) {
    for (int i = 0; i < 300; ++i) {
        xmlMutexLock(g_mutex);
        const int was = g_count;
        if (!(i % 50)) sched_yield();
        g_count = was + 1;
        xmlMutexUnlock(g_mutex);
        xmlRMutexLock(g_nesting);
        xmlRMutexLock(g_nesting);
        ++g_count;
        xmlRMutexUnlock(g_nesting);
        xmlRMutexUnlock(g_nesting);
        xmlLockLibrary();
        xmlUnlockLibrary();
    }
    return 0;
}
static void mutexes(void) {
    g_mutex = xmlNewMutex();
    g_nesting = xmlNewRMutex();
    say("made: %d %d", g_mutex != 0, g_nesting != 0);
    xmlMutexLock(0);
    xmlMutexUnlock(0);
    xmlRMutexLock(0);
    xmlRMutexUnlock(0);
    // Only the first kind of the two counts by itself here: the other thread's
    // additions are made under a different one.
    pthread_t t[3];
    int made = 0;
    xmlMutexLock(g_mutex);
    for (int i = 0; i < 3; ++i) made += !pthread_create(&t[i], 0, counting, 0);
    for (int i = 0; i < 20; ++i) sched_yield();
    say("held: %d", g_count);
    xmlMutexUnlock(g_mutex);
    for (int i = 0; i < made; ++i) pthread_join(t[i], 0);
    say("%d threads were in there", made);
    xmlFreeMutex(g_mutex);
    xmlFreeRMutex(g_nesting);
    xmlFreeMutex(0);
    xmlFreeRMutex(0);
}

// ---- nodes it is told of

static int g_made, g_freed, g_marked;
static void made(xmlNodePtr n) {
    ++g_made;
    n->_private = (void*)"marked";
    say("made: %d %s", n->type, n->type == XML_DOCUMENT_NODE || !n->name ? "-" : (const char*)n->name);
}
static void freed(xmlNodePtr n) {
    ++g_freed;
    g_marked += n->_private && !strcmp(n->_private, "marked");
    say("freed: %d %s", n->type, n->type == XML_DOCUMENT_NODE || !n->name ? "-" : (const char*)n->name);
}
static void told(void) {
    say("none before: %d %d", xmlRegisterNodeDefault(made) == 0, xmlDeregisterNodeDefault(freed) == 0);
    say("the variables: %d %d", xmlRegisterNodeDefaultValue == made, xmlDeregisterNodeDefaultValue == freed);
    xmlDocPtr d = parse("<a k='v'>text<b><c/>more</b><!--comment--><?pi?></a>");
    walk("told of", d);
    xmlNodePtr n = xmlNewChild(xmlDocGetRootElement(d), 0, X("late"), X("its text"));
    xmlUnlinkNode(n);
    xmlFreeNode(n);
    xmlFreeDoc(d);
    say("%d made, %d freed, %d of them marked", g_made, g_freed, g_marked);
    d = parse("<!DOCTYPE a [<!ENTITY e 'v'>]><a k='&e;'><b xmlns='urn:b'/>&e;</a>");
    xmlFreeDoc(d);
    say("%d made, %d freed, %d of them marked", g_made, g_freed, g_marked);
    say("they were: %d %d", xmlRegisterNodeDefault(0) == made, xmlDeregisterNodeDefault(0) == freed);
    say("a thread's: %d %d", xmlThrDefRegisterNodeDefault(0) == 0, xmlThrDefDeregisterNodeDefault(0) == 0);
    xmlFreeDoc(parse("<silent/>"));
}

// ---- encodings

static int from_rot13(unsigned char* out, int* room, const unsigned char* in, int* size) {
    int n = 0;
    for (; in && n < *size && n < *room; ++n) {
        const unsigned char ch = in[n], lower = ch | 32;
        out[n] = lower >= 'a' && lower <= 'z' ? (unsigned char)((lower - 'a' + 13) % 26 + 'a' - (lower - ch)) : ch;
    }
    *room = *size = n;
    return n;
}
static void with(const char* name) {
    xmlCharEncodingHandlerPtr h = xmlFindCharEncodingHandler(name);
    say("%s: %s, in %d, out %d", name, h ? h->name : "none", h && h->input, h && h->output);
    if (!h) return;
    static const char kText[] = "caf\303\251 & <b>";
    unsigned char out[80], back[80];
    int n = sizeof out, m = sizeof kText - 1;
    if (h->output) {
        const int rc = h->output(out, &n, X(kText), &m);
        say("  out: %d, %d of %d", rc, n, m);
        bytes("  ", out, rc >= -2 ? n : 0);
        int k = sizeof back;
        if (h->input) {
            const int got = h->input(back, &k, out, &n);
            say("  in: %d, %d of %d", got, k, n);
            bytes("  ", back, k);
        }
        // Not room for it all.
        n = 3, m = sizeof kText - 1;
        const int some = h->output(out, &n, X(kText), &m);
        say("  into three: %d, %d of %d", some < 0 ? -1 : some, n, m);
    }
    xmlCharEncCloseFunc(h);
}
static void encodings(void) {
    static const char* const kNames[] = {"UTF-8", "UTF-16LE", "UTF-16BE", "UTF-16", "ISO-8859-1", "ASCII", "US-ASCII",
                                         "HTML", "Shift_JIS", "no-such"};
    for (unsigned i = 0; i < sizeof kNames / sizeof kNames[0]; ++i) with(kNames[i]);

    say("an alias: %d", xmlAddEncodingAlias("ISO-8859-1", "my-latin"));
    text("  stands for", xmlGetEncodingAlias("My-Latin"));
    say("  again: %d, and of nothing: %d", xmlAddEncodingAlias("UTF-8", "my-latin"), xmlAddEncodingAlias(0, "x"));
    text("  stands for", xmlGetEncodingAlias("my-latin"));
    say("  gone: %d, not there: %d", xmlDelEncodingAlias("MY-LATIN"), xmlDelEncodingAlias("my-latin"));
    say("  null now: %d", xmlGetEncodingAlias("my-latin") == 0);
    xmlAddEncodingAlias("ISO-8859-1", "my-other");
    static const char kAliased[] = "<?xml version='1.0' encoding='my-other'?><a>caf\351</a>";
    xmlDocPtr d = xmlReadMemory(kAliased, sizeof kAliased - 1, 0, 0, 0);
    walk("read by an alias", d);
    xmlFreeDoc(d);
    xmlCleanupEncodingAliases();
    say("  all gone: %d", xmlGetEncodingAlias("my-other") == 0);

    xmlCharEncodingHandlerPtr mine = xmlNewCharEncodingHandler("rot13", from_rot13, from_rot13);
    text("one of its own", mine ? mine->name : 0);
    say("  its functions: %d, found: %d", mine && mine->input == from_rot13 && mine->output == from_rot13,
        xmlFindCharEncodingHandler("Rot13") == mine);
    xmlBufferPtr in = xmlBufferCreate(), out = xmlBufferCreate();
    xmlBufferCat(in, X("<n>uryyb</n>"));
    say("into: %d", xmlCharEncInFunc(mine, out, in));
    bytes("  ", xmlBufferContent(out), xmlBufferLength(out));
    say("  left %d", xmlBufferLength(in));
    say("out of: %d", xmlCharEncOutFunc(mine, in, out));
    bytes("  ", xmlBufferContent(in), xmlBufferLength(in));
    say("  left %d", xmlBufferLength(out));
    say("no buffer: %d %d", xmlCharEncInFunc(mine, out, 0), xmlCharEncOutFunc(0, out, in));
    xmlBufferEmpty(out);
    say("a first line: %d", xmlCharEncFirstLine(mine, out, in));
    bytes("  ", xmlBufferContent(out), xmlBufferLength(out));

    // A document in it, read and written.
    xmlParserCtxtPtr p = xmlCreatePushParserCtxt(0, 0, 0, 0, 0);
    xmlSwitchToEncoding(p, mine);
    static const char kRot[] = "<ebbg x='i'>grkg</ebbg>";
    xmlParseChunk(p, kRot, sizeof kRot - 1, 1);
    walk("a document in it", p->myDoc);
    xmlOutputBufferPtr o = xmlOutputBufferCreateFilename(file("rot13"), mine, 0);
    say("written: %d", xmlSaveFormatFileTo(o, p->myDoc, "rot13", 0) > 0);
    xmlFreeDoc(p->myDoc);
    xmlFreeParserCtxt(p);
    FILE* f = fopen(file("rot13"), "r");
    for (char line[200]; f && fgets(line, sizeof line, f);) text("  ", line);
    if (f) fclose(f);

    static xmlCharEncodingHandler other;
    static char name[] = "ROT-13-TOO";
    other.name = name;
    other.input = from_rot13;
    other.output = from_rot13;
    xmlRegisterCharEncodingHandler(&other);
    say("one it made, found: %d", xmlFindCharEncodingHandler("rot-13-too") == &other);
    xmlBufferEmpty(out);
    xmlBufferEmpty(in);
    xmlBufferCat(in, X("uryyb"));
    say("  into: %d", xmlCharEncInFunc(&other, out, in));
    text("  ", xmlBufferContent(out));
    xmlBufferFree(in);
    xmlBufferFree(out);
}

// ---- XLink

static void detects(void* context, xmlNodePtr node) {}
static void links(void) {
    static xlinkHandler handler;
    say("none at first: %d %d", xlinkGetDefaultDetect() == 0, xlinkGetDefaultHandler() == 0);
    xlinkSetDefaultDetect(detects);
    xlinkSetDefaultHandler(&handler);
    say("its own then: %d %d", xlinkGetDefaultDetect() == detects, xlinkGetDefaultHandler() == &handler);
    xlinkSetDefaultDetect(0);
    xlinkSetDefaultHandler(0);
    xmlDocPtr d = parse("<a xmlns:x='http://www.w3.org/1999/xlink/namespace/'><b x:type='simple'/><c x:type='extended'/>"
                        "<d x:type='other'/><e/></a>");
    for (xmlNodePtr n = xmlDocGetRootElement(d)->children; n; n = n->next)
        say("%s: %d", n->name, xlinkIsLink(d, n));
    say("nothing: %d", xlinkIsLink(d, 0));
    xmlFreeDoc(d);
}

// ---- the names of before

static xmlParserCtxtPtr g_parser;
static void old_start(void* context, const xmlChar* name, const xmlChar** attributes) {
    startElement(context, name, attributes);
}
static void old_end(void* context, const xmlChar* name) { endElement(context, name); }
static void old_text(void* context, const xmlChar* s, int n) { characters(context, s, n); }
static void old_names(void) {
    xmlSetGenericErrorFunc((void*)"the library", says);
    xmlSAXHandler sax;
    memset(&sax, 0, sizeof sax);
    sax.startDocument = startDocument;
    sax.endDocument = endDocument;
    sax.startElement = old_start;
    sax.endElement = old_end;
    sax.characters = old_text;
    sax.ignorableWhitespace = old_text;
    sax.comment = comment;
    sax.cdataBlock = cdataBlock;
    sax.processingInstruction = processingInstruction;
    sax.internalSubset = internalSubset;
    sax.externalSubset = externalSubset;
    sax.entityDecl = entityDecl;
    sax.elementDecl = elementDecl;
    sax.attributeDecl = attributeDecl;
    sax.notationDecl = notationDecl;
    sax.unparsedEntityDecl = unparsedEntityDecl;
    sax.getEntity = getEntity;
    sax.getParameterEntity = getParameterEntity;
    sax.resolveEntity = resolveEntity;
    sax.reference = reference;
    sax.isStandalone = isStandalone;
    sax.hasInternalSubset = hasInternalSubset;
    sax.hasExternalSubset = hasExternalSubset;
    sax.setDocumentLocator = setDocumentLocator;
    static const char kText[] =
        "<!DOCTYPE a [<!ENTITY e 'v'><!ENTITY % p '<!ELEMENT q ANY>'>%p;<!ELEMENT a ANY><!ATTLIST a k CDATA 'd'>"
        "<!NOTATION n SYSTEM 'n'><!ENTITY u SYSTEM 'u' NDATA n>]>\n<a>text<!--c--><b/>&e;<![CDATA[d]]><?pi x?></a>";
    g_parser = xmlCreateMemoryParserCtxt(kText, sizeof kText - 1);
    xmlSAXHandlerPtr was = g_parser->sax;
    g_parser->sax = &sax;
    say("parsed by them: %d", xmlParseDocument(g_parser));
    walk("made by them", g_parser->myDoc);
    text("public", getPublicId(g_parser));
    text("system", getSystemId(g_parser));
    say("line %d, column %d", getLineNumber(g_parser) > 0, getColumnNumber(g_parser) > 0);
    g_parser->sax = was;
    attribute(g_parser, X("n"), X("v"));
    ignorableWhitespace(g_parser, X(" "), 1);
    globalNamespace(g_parser, X("urn:x"), X("x"));
    setNamespace(g_parser, X("x"));
    say("a namespace: %d, checked: %d", getNamespace(g_parser) != 0, checkNamespace(g_parser, (xmlChar*)"x"));
    namespaceDecl(g_parser, X("urn:x"), X("x"));
    xmlFreeDoc(g_parser->myDoc);
    g_parser->myDoc = 0;
    xmlFreeParserCtxt(g_parser);

    // DocBook's.
    xmlChar source[] = "<book><title>t</title></book>";
    docbDocPtr d = docbParseDoc(source, 0);
    walk("a book", d);
    xmlFreeDoc(d);
    d = docbSAXParseDoc(source, 0, 0, 0);
    walk("a book", d);
    FILE* f = fopen(file("book"), "w");
    fputs((const char*)source, f);
    fclose(f);
    xmlFreeDoc(d);
    d = docbParseFile(file("book"), 0);
    dump("from a file", d);
    xmlFreeDoc(d);
    d = docbSAXParseFile(file("book"), 0, 0, 0);
    dump("from a file", d);
    xmlFreeDoc(d);
    docbParserCtxtPtr p = docbCreateFileParserCtxt(file("book"), 0);
    say("one by one: %d", docbParseDocument(p));
    dump("  ", p->myDoc);
    xmlFreeDoc(p->myDoc);
    docbFreeParserCtxt(p);
    p = docbCreatePushParserCtxt(0, 0, (const char*)source, 4, 0, XML_CHAR_ENCODING_NONE);
    say("in pieces: %d", docbParseChunk(p, (const char*)source + 4, sizeof source - 5, 1));
    dump("  ", p->myDoc);
    xmlFreeDoc(p->myDoc);
    docbFreeParserCtxt(p);
    unsigned char out[10];
    int n = sizeof out, m = 1;
    say("entities: %d", docbEncodeEntities(out, &n, X("<"), &m, 0));
    say("again, without a word: %d", docbEncodeEntities(out, &n, X("<"), &m, 0));
    xmlSetGenericErrorFunc(0, 0);
}

void library(void) {
    of_threads();
    memory();
    allocated();
    mutexes();
    told();
    encodings();
    links();
    old_names();
}
