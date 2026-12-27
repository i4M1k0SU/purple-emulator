#include "guest.h"

#include <fcntl.h>
#include <unistd.h>

static void put(const char* name, const char* s) {
    FILE* f = fopen(file(name), "w");
    if (!f) return;
    fwrite(s, 1, strlen(s), f);
    fclose(f);
}
static void contents(const char* name) {
    char s[1000];
    FILE* f = fopen(file(name), "r");
    bytes(name, s, f ? (int)fread(s, 1, sizeof s, f) : -1);
    if (f) fclose(f);
}

static int more(void* context, char* to, int room) {
    const char** at = context;
    int n = (int)strlen(*at);
    if (n > 5) n = 5;
    if (n > room) n = room;
    memcpy(to, *at, (size_t)n);
    *at += n;
    return n;
}
static int done(void* context) {
    say("closed");
    return 0;
}

static void descriptors(void) {
    put("fd.xml", "<a><b>of a descriptor</b></a>");
    int fd = open(file("fd.xml"), O_RDONLY);
    xmlDocPtr d = xmlReadFd(fd, "fd.xml", 0, 0);
    walk("ReadFd", d);
    xmlFreeDoc(d);
    // It is the program's, which closes it.
    say("the descriptor is still open: %d", close(fd));
    xmlParserCtxtPtr c = xmlNewParserCtxt();
    fd = open(file("fd.xml"), O_RDONLY);
    d = xmlCtxtReadFd(c, fd, 0, 0, 0);
    dump("CtxtReadFd", d);
    xmlFreeDoc(d);
    close(fd);
    xmlFreeParserCtxt(c);
    fd = open(file("fd.xml"), O_RDONLY);
    xmlTextReaderPtr r = xmlReaderForFd(fd, 0, 0, 0);
    while (xmlTextReaderRead(r) == 1) say("ReaderForFd %s", xmlTextReaderConstName(r));
    lseek(fd, 0, SEEK_SET);
    say("ReaderNewFd %d, Read %d", xmlReaderNewFd(r, fd, 0, 0, 0), xmlTextReaderRead(r));
    say("ReaderNewFile %d, Read %d", xmlReaderNewFile(r, file("fd.xml"), 0, 0), xmlTextReaderRead(r));
    const char* at = "<io/>";
    say("ReaderNewIO %d, Read %d %s", xmlReaderNewIO(r, more, done, &at, 0, 0, 0), xmlTextReaderRead(r), xmlTextReaderConstName(r));
    xmlFreeTextReader(r);
    close(fd);
    r = xmlNewTextReaderFilename(file("fd.xml"));
    say("NewTextReaderFilename, Read %d", xmlTextReaderRead(r));
    xmlFreeTextReader(r);
    d = parse("<a><b/></a>");
    fd = open(file("saved.xml"), O_WRONLY | O_CREAT | O_TRUNC, 0644);
    xmlSaveCtxtPtr save = xmlSaveToFd(fd, "UTF-8", XML_SAVE_FORMAT);
    say("SaveToFd %d, SaveDoc %ld", save != 0, xmlSaveDoc(save, d));
    xmlSaveClose(save);
    say("still open: %d", close(fd));
    contents("saved.xml");
    fd = open(file("saved.xml"), O_WRONLY | O_CREAT | O_TRUNC, 0644);
    xmlOutputBufferPtr o = xmlOutputBufferCreateFd(fd, 0);
    xmlOutputBufferWriteString(o, "to a descriptor");
    say("OutputBufferCreateFd, closed %d", xmlOutputBufferClose(o));
    close(fd);
    contents("saved.xml");
    xmlFreeDoc(d);
    put("fd.html", "<p>one<p>two");
    fd = open(file("fd.html"), O_RDONLY);
    d = htmlReadFd(fd, 0, 0, HTML_PARSE_NOERROR);
    walk("htmlReadFd", xmlDocGetRootElement(d));
    xmlFreeDoc(d);
    lseek(fd, 0, SEEK_SET);
    htmlParserCtxtPtr h = htmlNewParserCtxt();
    d = htmlCtxtReadFd(h, fd, 0, 0, HTML_PARSE_NOERROR);
    say("htmlCtxtReadFd %d", d != 0);
    xmlFreeDoc(d);
    htmlFreeParserCtxt(h);
    close(fd);
}

static void others(void) {
    const char* at = "<html><body>from callbacks</body></html>";
    xmlDocPtr d = htmlReadIO(more, done, &at, 0, 0, HTML_PARSE_NOERROR);
    walk("htmlReadIO", xmlDocGetRootElement(d));
    xmlFreeDoc(d);
    htmlParserCtxtPtr h = htmlNewParserCtxt();
    d = htmlCtxtReadDoc(h, X("<b>x</b>"), 0, 0, HTML_PARSE_NOERROR);
    walk("htmlCtxtReadDoc", xmlDocGetRootElement(d));
    xmlFreeDoc(d);
    htmlCtxtReset(h);
    d = htmlCtxtReadFile(h, file("fd.html"), 0, HTML_PARSE_NOERROR);
    say("htmlCtxtReadFile %d", d != 0);
    xmlFreeDoc(d);
    at = "<i>y";
    d = htmlCtxtReadIO(h, more, done, &at, 0, 0, HTML_PARSE_NOERROR);
    walk("htmlCtxtReadIO", xmlDocGetRootElement(d));
    FILE* f = fopen(file("page.html"), "w");
    say("htmlDocDump %d", htmlDocDump(f, d));
    htmlNodeDumpFile(f, d, xmlDocGetRootElement(d));
    say("htmlNodeDumpFileFormat %d", htmlNodeDumpFileFormat(f, d, xmlDocGetRootElement(d), 0, 1));
    fclose(f);
    contents("page.html");
    xmlBufferPtr b = xmlBufferCreate();
    xmlOutputBufferPtr o = xmlOutputBufferCreateBuffer(b, 0);
    htmlNodeDumpOutput(o, d, xmlDocGetRootElement(d), 0);
    htmlDocContentDumpFormatOutput(o, d, 0, 0);
    xmlOutputBufferClose(o);
    bytes("htmlNodeDumpOutput", b->content, (int)b->use);
    xmlBufferFree(b);
    say("htmlSaveFileEnc %d", htmlSaveFileEnc(file("page.html"), d, "UTF-8"));
    contents("page.html");
    xmlFreeDoc(d);
    htmlFreeParserCtxt(h);
    h = htmlCreateFileParserCtxt(file("fd.html"), 0);
    htmlParseDocument(h);
    say("htmlCreateFileParserCtxt: a document %d", h->myDoc != 0);
    xmlFreeDoc(h->myDoc);
    htmlFreeParserCtxt(h);
    at = "<a>io</a>";
    xmlParserCtxtPtr c = xmlCreateIOParserCtxt(0, 0, more, done, &at, XML_CHAR_ENCODING_NONE);
    xmlParseDocument(c);
    dump("CreateIOParserCtxt", c->myDoc);
    xmlFreeDoc(c->myDoc);
    xmlFreeParserCtxt(c);
    c = xmlCreateURLParserCtxt(file("fd.xml"), XML_PARSE_NOBLANKS);
    xmlParseDocument(c);
    dump("CreateURLParserCtxt", c->myDoc);
    xmlFreeDoc(c->myDoc);
    xmlFreeParserCtxt(c);
    put("broken.xml", "<a><b></a>");
    xmlSetGenericErrorFunc(0, 0);
    xmlSetStructuredErrorFunc(0, 0);
    d = xmlReadFile(file("broken.xml"), 0, XML_PARSE_RECOVER | XML_PARSE_NOERROR);
    dump("a broken file, recovered", d);
    xmlFreeDoc(d);
}

static void catalogs(void) {
    put("catalog.xml",
        "<catalog xmlns='urn:oasis:names:tc:entity:xmlns:xml:catalog'><system systemId='http://example.com/s' uri='file:///s'/>"
        "<public publicId='-//Example//P' uri='file:///p'/><uri name='http://example.com/u' uri='file:///u'/></catalog>");
    xmlInitializeCatalog();
    say("LoadCatalog %d", xmlLoadCatalog(file("catalog.xml")));
    owned("CatalogResolveSystem", xmlCatalogResolveSystem(X("http://example.com/s")));
    owned("CatalogResolvePublic", xmlCatalogResolvePublic(X("-//Example//P")));
    owned("CatalogResolveURI", xmlCatalogResolveURI(X("http://example.com/u")));
    owned("CatalogResolve", xmlCatalogResolve(X("-//Example//P"), X("http://example.com/none")));
    owned("...nothing", xmlCatalogResolveSystem(X("http://example.com/none")));
    say("CatalogAdd %d", xmlCatalogAdd(X("system"), X("http://example.com/added"), X("file:///added")));
    owned("...found", xmlCatalogResolveSystem(X("http://example.com/added")));
    say("CatalogRemove %d", xmlCatalogRemove(X("http://example.com/added")));
    owned("...gone", xmlCatalogResolveSystem(X("http://example.com/added")));
    xmlCatalogCleanup();
}

void files(void) {
    descriptors();
    others();
    catalogs();
}
