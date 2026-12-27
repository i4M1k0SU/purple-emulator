#include "guest.h"

#ifdef HTTP_AT
#include <libxml/nanoftp.h>
#include <libxml/nanohttp.h>
#include <libxml/xmlmodule.h>
#include <pthread.h>
#include <unistd.h>

#undef xmlMemFree
#undef xmlMemMalloc

// What the shipped library is built without: the clients for HTTP and FTP, and
// a module loaded by its name. So this is run with the host's library alone,
// behind the bridge and by a program of the Mac's own, against two servers of
// the check's.

static void body(const char* what, void* c, int (*read)(void*, void*, int), int step) {
    char all[400], part[64];
    int n = 0, got;
    while ((got = read(c, part, step)) > 0 && n + got < (int)sizeof all) {
        memcpy(all + n, part, got);
        n += got;
    }
    bytes(what, all, n);
}
static void shown_file(const char* what, const char* path) {
    char all[400];
    FILE* f = fopen(path, "r");
    const int n = f ? (int)fread(all, 1, sizeof all, f) : -1;
    if (f) fclose(f);
    bytes(what, all, n);
}
static void answer(const char* what, void* c) {
    say("%s: %d, %d long", what, xmlNanoHTTPReturnCode(c), xmlNanoHTTPContentLength(c));
    text("  type", xmlNanoHTTPMimeType(c));
    text("  encoding", xmlNanoHTTPEncoding(c));
    text("  asks for", xmlNanoHTTPAuthHeader(c));
    text("  elsewhere", xmlNanoHTTPRedir(c));
}

static volatile int over, rounds;
static void* busy(void* unused) {
    while (!over) {
        xmlFreeDoc(parse("<a><b/></a>"));
        ++rounds;
    }
    return unused;
}

static void http(void) {
    xmlNanoHTTPInit();
    char *type = 0, *moved = 0;
    void* c = xmlNanoHTTPOpen(HTTP_AT "/doc.xml", &type);
    owned("a document of", (xmlChar*)type);
    answer("it", c);
    body("  is", c, xmlNanoHTTPRead, 7);
    xmlNanoHTTPClose(c);

    type = 0;
    c = xmlNanoHTTPOpenRedir(HTTP_AT "/moved", &type, &moved);
    owned("one that moved, of", (xmlChar*)type);
    say("  to where it is: %d", moved && !strcmp(moved, HTTP_AT "/doc.xml"));
    xmlFree(moved);
    say("  as it says itself: %d", xmlNanoHTTPRedir(c) && !strcmp(xmlNanoHTTPRedir(c), HTTP_AT "/doc.xml"));
    body("  is", c, xmlNanoHTTPRead, 64);
    xmlNanoHTTPClose(c);

    c = xmlNanoHTTPOpen(HTTP_AT "/secret", 0);
    answer("one that is not for all", c);
    xmlNanoHTTPClose(c);
    c = xmlNanoHTTPOpen(HTTP_AT "/none", 0);
    say("one there is not: %d", xmlNanoHTTPReturnCode(c));
    xmlNanoHTTPClose(c);

    type = 0;
    c = xmlNanoHTTPMethod(HTTP_AT "/echo", "POST", "a string", &type, "X-Own: yes\r\n", 8);
    owned("posted, answered with", (xmlChar*)type);
    body("  that", c, xmlNanoHTTPRead, 64);
    xmlNanoHTTPClose(c);
    c = xmlNanoHTTPMethod(HTTP_AT "/echo", "POST", "of no length", 0, 0, 0);
    body("  and with no length", c, xmlNanoHTTPRead, 64);
    xmlNanoHTTPClose(c);
    moved = 0;
    c = xmlNanoHTTPMethodRedir(HTTP_AT "/echo", "PUT", "not\0one", 0, &moved, 0, 7);
    say("put, sent elsewhere: %d", moved != 0);
    body("  that", c, xmlNanoHTTPRead, 64);
    xmlNanoHTTPClose(c);

    type = 0;
    say("fetched: %d", xmlNanoHTTPFetch(HTTP_AT "/doc.xml", file("fetched"), &type));
    owned("  of", (xmlChar*)type);
    shown_file("  is", file("fetched"));
    c = xmlNanoHTTPOpen(HTTP_AT "/doc.xml", 0);
    say("saved: %d", xmlNanoHTTPSave(c, file("saved")));
    shown_file("  is", file("saved"));

    // By way of another server, which is asked for the whole address.
    xmlNanoHTTPScanProxy(HTTP_AT "/");
    c = xmlNanoHTTPOpen("http://nowhere.example/asked", 0);
    body("by a proxy", c, xmlNanoHTTPRead, 64);
    xmlNanoHTTPClose(c);
    xmlNanoHTTPScanProxy(0);

    // The other threads are not kept from their work by a server that is slow.
    pthread_t t;
    pthread_create(&t, 0, busy, 0);
    while (!rounds) usleep(1000);
    const int before = rounds;
    say("a slow one: %d", xmlNanoHTTPFetch(HTTP_AT "/slow", file("slow"), 0));
    say("  the other thread ran meanwhile: %d", rounds - before > 2);
    over = 1;
    pthread_join(t, 0);

    say("a way to read it: %d %d", xmlIOHTTPMatch(HTTP_AT "/doc.xml"), xmlIOHTTPMatch("/doc.xml"));
    c = xmlIOHTTPOpen(HTTP_AT "/doc.xml");
    char part[9] = "";
    say("  begins: %d %s", xmlIOHTTPRead(c, part, 8), part);
    say("  closed: %d", xmlIOHTTPClose(c));
    say("  to write by: %d", xmlIOHTTPOpenW(HTTP_AT "/unsaid", 0) != 0);
    xmlDocPtr d = xmlReadFile(HTTP_AT "/doc.xml", 0, 0);
    dump("read as a document", d);
    xmlRegisterHTTPPostCallbacks();
    say("saved to it: %d", xmlSaveFile(HTTP_AT "/given", d) > 0);
    xmlFreeDoc(d);
    c = xmlNanoHTTPOpen(HTTP_AT "/given", 0);
    body("  which has", c, xmlNanoHTTPRead, 64);
    xmlNanoHTTPClose(c);
    say("no address: %d %d", xmlNanoHTTPOpen("nothing", 0) == 0, xmlNanoHTTPFetch(0, file("none"), 0));
    xmlNanoHTTPCleanup();
}

static void listed(void* context, const char* name, const char* attributes, const char* owner, const char* group,
                   unsigned long size, int links, int year, const char* month, int day, int hour, int minute) {
    say("  %s: %s %s %s/%s %lu bytes, %d links, %d %s %d %d:%d", (const char*)context, name ? name : "(none)",
        attributes ? attributes : "(none)", owner ? owner : "(none)", group ? group : "(none)", size, links, year,
        month ? month : "(none)", day, hour, minute);
}
static void given(void* context, const char* s, int n) { say("  %s: %d \"%.*s\"", (const char*)context, n, n, s ? s : ""); }

static void ftp(void) {
    xmlNanoFTPInit();
    void* c = xmlNanoFTPNewCtxt("ftp://" FTP_AT "/dir/");
    say("connected: %d", xmlNanoFTPConnect(c));
    say("into a folder: %d, one there is not: %d", xmlNanoFTPCwd(c, "/dir"), xmlNanoFTPCwd(c, "/none"));
    say("listed: %d", xmlNanoFTPList(c, listed, "all", 0));
    say("listed one: %d", xmlNanoFTPList(c, listed, "one", "b.xml"));
    say("got: %d", xmlNanoFTPGet(c, given, "a file", "a.xml"));
    say("by hand: %d", xmlNanoFTPGetSocket(c, "a.xml") >= 0);
    body("  is", c, xmlNanoFTPRead, 5);
    say("  nothing waits: %d", xmlNanoFTPCheckResponse(c));
    say("not read: %d", xmlNanoFTPGetSocket(c, "a.xml") >= 0);
    say("  let go of: %d", xmlNanoFTPCloseConnection(c));
    say("deleted: %d, not one there is not: %d", xmlNanoFTPDele(c, "b.xml"), xmlNanoFTPDele(c, "none"));
    say("the same server's: %d, another's: %d", xmlNanoFTPUpdateURL(c, "ftp://" FTP_AT "/dir/c.xml"),
        xmlNanoFTPUpdateURL(c, "ftp://nowhere.example/c.xml"));
    say("a line for nothing: %d", xmlNanoFTPGetConnection(c) >= 0);
    say("goodbye: %d", xmlNanoFTPQuit(c));
    say("  its answer: %d", xmlNanoFTPGetResponse(c));
    xmlNanoFTPFreeCtxt(c);

    c = xmlNanoFTPOpen("ftp://" FTP_AT "/dir/a.xml");
    body("opened", c, xmlNanoFTPRead, 64);
    say("  closed: %d", xmlNanoFTPClose(c));
    c = xmlNanoFTPConnectTo("127.0.0.1", FTP_PORT);
    say("by its number: %d", c != 0);
    xmlNanoFTPClose(c);

    // Sent to another by a proxy, which is told whom for.
    xmlNanoFTPProxy("127.0.0.1", FTP_PORT, 0, 0, 1);
    c = xmlNanoFTPOpen("ftp://nowhere.example/dir/a.xml");
    body("by a proxy", c, xmlNanoFTPRead, 64);
    xmlNanoFTPClose(c);
    xmlNanoFTPScanProxy("ftp://" FTP_AT "/");
    xmlNanoFTPScanProxy(0);

    say("a way to read it: %d %d", xmlIOFTPMatch("ftp://" FTP_AT "/dir/a.xml"), xmlIOFTPMatch("/a.xml"));
    c = xmlIOFTPOpen("ftp://" FTP_AT "/dir/a.xml");
    char part[9] = "";
    say("  begins: %d %s", xmlIOFTPRead(c, part, 8), part);
    say("  closed: %d", xmlIOFTPClose(c));
    xmlDocPtr d = xmlReadFile("ftp://" FTP_AT "/dir/a.xml", 0, 0);
    dump("read as a document", d);
    xmlFreeDoc(d);
    xmlNanoFTPCleanup();
}

void servers(void) {
    say("== HTTP");
    http();
    say("== FTP");
    ftp();
    say("== a module");
    xmlModulePtr m = xmlModuleOpen("/usr/lib/libxml2.2.dylib", 0);
    say("opened: %d", m != 0);
    int (*length)(const xmlChar*) = 0;
    void* none = 0;
    say("  has: %d, has not: %d", xmlModuleSymbol(m, "xmlStrlen", (void**)&length), xmlModuleSymbol(m, "xmlNothing", &none) != 0);
    say("  which is it: %d", length ? length(X("four")) : -1);
    say("  closed: %d", xmlModuleClose(xmlModuleOpen("/usr/lib/libxml2.2.dylib", 0)));
    say("  freed: %d", xmlModuleFree(xmlModuleOpen("/usr/lib/libxml2.2.dylib", 0)));
    say("none: %d", xmlModuleOpen("/nothing", 0) == 0);
    void* p = xmlMemMalloc(100);
    // The host's own keeps none for a block it does not count.
    say("a block's size: %d", sizeof p == 4 ? (int)xmlMemSize(p) : 100);
    xmlMemFree(p);
}
#endif
