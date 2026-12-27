#include "guest.h"

#include <pthread.h>

// libxml2 keeps its last error, its error functions and its switches a thread.
// One thread at a time writes to the transcript: the other is joined first.
static void generic(void* context, const char* format, ...) {
    va_list ap;
    char line[300];
    va_start(ap, format);
    vsnprintf(line, sizeof line, format, ap);
    va_end(ap);
    text((const char*)context, line);
}

static xmlDocPtr handed_over;

static void* second(void* what) {
    say("the second thread, given %s", (const char*)what);
    say("IsMainThread %d", xmlIsMainThread());
    error("its last error, before it had one", xmlGetLastError());
    say("xmlIndentTreeOutput %d", xmlIndentTreeOutput);
    say("a broken document: %d", parse("<other>") == 0);
    error("its last error", xmlGetLastError());
    xmlSetGenericErrorFunc((void*)"the second's", generic);
    xmlGenericError(xmlGenericErrorContext, "said through its own %s", "function");
    xmlKeepBlanksDefault(0);
    xmlDocPtr d = xmlParseDoc(X("<a> <b/> </a>"));
    dump("without blanks", d);
    // A document one thread makes and another goes on with and frees.
    handed_over = d;

    return 0;
}

static xmlDocPtr shared;
static void* worker(void* number) {
    const xmlNodePtr root = xmlDocGetRootElement(shared);
    for (int i = 0; i < 20; ++i) {
        char name[16];
        snprintf(name, sizeof name, "n%d-%d", (int)(size_t)number, i);
        xmlNewChild(root, 0, X(name), 0);
    }
    return 0;
}

void threads(void) {
    pthread_t t;
    xmlResetLastError();
    say("a broken document: %d", parse("<first>") == 0);
    if (pthread_create(&t, 0, second, (void*)"a word")) {
        say("no thread");
        return;
    }
    pthread_join(t, 0);
    error("the first's last error is still its own", xmlGetLastError());
    say("its xmlKeepBlanksDefault too: %d", xmlKeepBlanksDefault(1));
    xmlNewChild(xmlDocGetRootElement(handed_over), 0, X("added"), X("by the first"));
    dump("a document handed over", handed_over);
    xmlFreeDoc(handed_over);
    // One after another on the same document.
    shared = parse("<shared/>");
    for (int i = 0; i < 3; ++i) {
        pthread_create(&t, 0, worker, (void*)(size_t)i);
        pthread_join(t, 0);
    }
    say("%lu children", xmlChildElementCount(xmlDocGetRootElement(shared)));
    dump("...", shared);
    xmlFreeDoc(shared);
}
