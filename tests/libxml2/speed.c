#include "guest.h"

#include <sys/time.h>

// How long the same work takes with either library, a line for each: the
// check that builds this reads the numbers and asks that none grows faster
// than the document does.

static double now(void) {
    struct timeval t;
    gettimeofday(&t, 0);
    return t.tv_sec * 1000.0 + t.tv_usec / 1000.0;
}
static double since;
static void took(const char* what, int n) {
    const double t = now();
    say("%s, %d: %.1f ms", what, n, t - since);
    since = now();
}

static xmlDocPtr made(int items) {
    xmlDocPtr d = xmlNewDoc(X("1.0"));
    xmlNodePtr root = xmlNewNode(0, X("feed"));
    xmlDocSetRootElement(d, root);
    for (int i = 0; i < items; ++i) {
        char s[24];
        snprintf(s, sizeof s, "%d", i);
        xmlNodePtr n = xmlNewChild(root, 0, X("item"), 0);
        xmlSetProp(n, X("id"), X(s));
        xmlNewTextChild(n, 0, X("title"), X("a title"));
    }
    return d;
}

static int walked(xmlNodePtr n) {
    int count = 0;
    for (; n; n = n->next) count += 1 + walked(n->children);
    return count;
}

static void of(int items) {
    since = now();
    xmlDocPtr d = made(items);
    took("built by calls", items);
    xmlChar* s;
    int n;
    xmlDocDumpMemory(d, &s, &n);
    took("written out", items);
    xmlFreeDoc(d);
    took("freed", items);
    d = xmlReadMemory((const char*)s, n, 0, 0, 0);
    took("parsed", items);
    const int count = walked(d->children);
    took("walked by its links", items);
    say("nodes %d", count);
    xmlNodePtr root = xmlDocGetRootElement(d);
    for (xmlNodePtr i = root->children; i; i = i->next) {
        xmlChar* id = xmlGetProp(i, X("id"));
        xmlFree(id);
        xmlChar* t = xmlNodeGetContent(i);
        xmlFree(t);
    }
    took("two questions of each item", items);
    for (xmlNodePtr i = root->children; i; i = i->next) {
        i->children->children->content[0] = 'A';
        i->_private = i;
    }
    took("each written by hand", items);
    xmlXPathContextPtr c = xmlXPathNewContext(d);
    xmlXPathObjectPtr r = xmlXPathEvalExpression(X("//item[title]"), c);
    say("found %d", r->nodesetval->nodeNr);
    xmlXPathFreeObject(r);
    took("one XPath over it all", items);
    for (xmlNodePtr i = root->children; i; i = i->next) {
        c->node = i;
        r = xmlXPathEval(X("title"), c);
        xmlXPathFreeObject(r);
    }
    took("an XPath from each item", items);
    xmlXPathFreeContext(c);
    for (xmlNodePtr i = root->children, next; i; i = next) {
        next = i->next;
        xmlUnlinkNode(i);
        xmlFreeNode(i);
    }
    took("each unlinked and freed", items);
    xmlFreeDoc(d);
    xmlTextReaderPtr t = xmlReaderForMemory((const char*)s, n, 0, 0, 0);
    int reads = 0;
    while (xmlTextReaderRead(t) == 1) reads += xmlTextReaderConstName(t) != 0;
    xmlFreeTextReader(t);
    took("read by a reader", items);
    xmlParserCtxtPtr p = xmlCreatePushParserCtxt(0, 0, 0, 0, 0);
    for (int i = 0; i < n; i += 1024) xmlParseChunk(p, (const char*)s + i, n - i < 1024 ? n - i : 1024, 0);
    xmlParseChunk(p, 0, 0, 1);
    xmlFreeDoc(p->myDoc);
    xmlFreeParserCtxt(p);
    took("pushed a kilobyte at a time", items);
    // Each element made of a string, taken out of the document parsed for it.
    d = xmlNewDoc(X("1.0"));
    root = xmlNewNode(0, X("feed"));
    xmlDocSetRootElement(d, root);
    for (int i = 0; i < items; ++i) {
        xmlDocPtr of_it = xmlReadMemory("<m><n>w</n></m>", 15, 0, 0, XML_PARSE_NODICT);
        xmlNodePtr m = of_it->children;
        of_it->children = of_it->last = 0;
        m->parent = 0;
        m->doc = m->children->doc = m->children->children->doc = 0;
        xmlFreeDoc(of_it);
        xmlAddChild(root, m);
    }
    took("each made of a string and put in", items);
    xmlFreeDoc(d);
    xmlFree(s);
}

void speed(void) {
    of(1000);
    of(4000);
#ifdef MORE
    of(MORE);
#endif
}
