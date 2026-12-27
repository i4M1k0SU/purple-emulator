#include "guest.h"

#ifdef REMOTE
#include <pthread.h>
#include <unistd.h>

// Documents that come from a server which takes its time, read by one thread
// while another makes and frees trees of its own the whole while. The second
// runs while the first waits, as it did on the device, and libxml2 makes and
// frees nodes as the bytes come in.

static volatile int over;
static volatile unsigned rounds;

static void* busy(void* unused) {
    (void)unused;
    while (!over) {
        xmlDocPtr d = parse("<r xmlns='urn:r' xmlns:p='urn:p'><a p:k='v'>one</a><b/><c>two<d/></c></r>");
        const xmlNodePtr root = xmlDocGetRootElement(d);
        for (int i = 0; i < 20; ++i) xmlNewProp(xmlNewChild(root, 0, X("n"), X("text")), X("k"), X("v"));
        int n = 0;
        for (xmlNodePtr k = root->children; k; k = k->next) n += k->parent == root && k->doc == d;
        if (n != 23) say("the second thread's tree has %d", n);
        xmlFreeDoc(d);
        ++rounds;
    }
    return 0;
}

static int elements(const xmlNode* n) {
    int count = 0;
    for (; n; n = n->next) count += (n->type == XML_ELEMENT_NODE) + elements(n->children);
    return count;
}

static startElementNsSAX2Func builds;
static int heard, linked;
static void start(void* ctx, const xmlChar* local, const xmlChar* prefix, const xmlChar* uri, int nn, const xmlChar** ns,
                  int na, int nd, const xmlChar** at) {
    const xmlParserCtxtPtr c = ctx;
    const xmlNodePtr above = c->node;
    builds(ctx, local, prefix, uri, nn, ns, na, nd, at);
    ++heard;
    linked += c->node->parent == (above ? above : (xmlNodePtr)c->myDoc);
}

static void quiet(void* ctx, const char* format, ...) {
    (void)ctx, (void)format;
}

void remote(void) {
    pthread_t t;
    xmlSetGenericErrorFunc(0, quiet);
    if (pthread_create(&t, 0, busy, 0)) {
        say("no thread");
        return;
    }
    for (int i = 0; i < 4; ++i) {
        const unsigned before = rounds;
        xmlDocPtr d = xmlReadFile(REMOTE "/whole.xml", 0, 0);
        say("a document: %d elements", d ? elements(d->children) : -1);
        say("the other thread ran meanwhile: %s", rounds - before > 2 ? "yes" : "no");
        xmlFreeDoc(d);

        // Nodes the program was given, which the reader frees as it goes on.
        xmlTextReaderPtr r = xmlReaderForFile(REMOTE "/whole.xml", 0, 0);
        int nodes = 0, names = 0, whole = 0;
        while (r && xmlTextReaderRead(r) == 1) {
            const xmlNodePtr n = xmlTextReaderCurrentNode(r);
            ++nodes;
            names += n && n->type == XML_ELEMENT_NODE && n->ns && !strcmp((const char*)n->ns->href, "urn:list");
            if (nodes % 50 == 0 && xmlTextReaderNodeType(r) == XML_READER_TYPE_ELEMENT) whole += elements(xmlTextReaderExpand(r)->children);
        }
        say("a reader: %d nodes, %d of the namespace, %d in the ones expanded", nodes, names, whole);
        xmlFreeTextReader(r);

        // A document that breaks off, which libxml2 frees before it answers,
        // with a handler that looked at every element of it.
        xmlParserCtxtPtr c = xmlNewParserCtxt();
        builds = c->sax->startElementNs;
        c->sax->startElementNs = start;
        heard = linked = 0;
        d = xmlCtxtReadFile(c, REMOTE "/broken.xml", 0, 0);
        say("a broken one: %s, %d heard, %d in their place, error %d", d ? "read" : "null", heard, linked, c->errNo);
        xmlFreeParserCtxt(c);
    }
    over = 1;
    pthread_join(t, 0);
}
#endif
