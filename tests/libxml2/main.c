#include "guest.h"

static FILE* transcript;

void say(const char* format, ...) {
    va_list ap;
    va_start(ap, format);
    vfprintf(transcript, format, ap);
    va_end(ap);
    fputc('\n', transcript);
}

static void quoted(const unsigned char* s, int n) {
    fputc('"', transcript);
    for (int i = 0; i < n; ++i) {
        if (s[i] == '\n') fputs("\\n", transcript);
        else if (s[i] < 32 || s[i] == 127) fprintf(transcript, "\\x%02x", s[i]);
        else fputc(s[i], transcript);
    }
    fputc('"', transcript);
}

void text(const char* what, const void* s) {
    fprintf(transcript, "%s: ", what);
    if (s) quoted(s, (int)strlen(s));
    else fputs("null", transcript);
    fputc('\n', transcript);
}
void owned(const char* what, xmlChar* s) {
    text(what, s);
    if (s) xmlFree(s);
}
void bytes(const char* what, const void* s, int n) {
    fprintf(transcript, "%s: %d ", what, n);
    if (s && n > 0) quoted(s, n);
    fputc('\n', transcript);
}

static const char* wrong_links(const xmlNode* n, const xmlNode* parent, const xmlNode* prev) {
    static char s[64];
    snprintf(s, sizeof s, "%s%s%s%s", n->parent == parent ? "" : " !parent", n->prev == prev ? "" : " !prev",
             n->next || !parent || parent->last == n || n->type == XML_ATTRIBUTE_NODE ? "" : " !last",
             parent && n->doc != parent->doc && (void*)parent != (void*)n->doc ? " !doc" : "");
    return s;
}

static void namespaces(const char* what, const xmlNs* ns) {
    for (; ns; ns = ns->next)
        fprintf(transcript, " %s%s%s=%s", what, ns->prefix ? ":" : "", ns->prefix ? (const char*)ns->prefix : "",
                ns->href ? (const char*)ns->href : "null");
}

static void one(const xmlNode* n, const xmlNode* parent, const xmlNode* prev, int depth);
static void all(const xmlNode* n, const xmlNode* parent, int depth) {
    for (const xmlNode* prev = 0; n; prev = n, n = n->next) one(n, parent, prev, depth);
}
static void one(const xmlNode* n, const xmlNode* parent, const xmlNode* prev, int depth) {
    fprintf(transcript, "%*s%d", 2 * depth + 2, "", n->type);
    if (n->name) {
        fputc(' ', transcript);
        fputs((const char*)n->name, transcript);
    }
    switch (n->type) {
        case XML_ELEMENT_NODE:
        case XML_XINCLUDE_START:
        case XML_XINCLUDE_END:
            if (n->ns) fprintf(transcript, " {%s|%s}", n->ns->prefix ? (const char*)n->ns->prefix : "",
                               n->ns->href ? (const char*)n->ns->href : "null");
            namespaces("xmlns", n->nsDef);
            fprintf(transcript, " line %d", n->line);
            for (const xmlAttr *a = n->properties, *before = 0; a; before = a, a = a->next) {
                fprintf(transcript, "\n%*s@%s%s%s atype %d%s%s", 2 * depth + 4, "", a->ns && a->ns->prefix ? (const char*)a->ns->prefix : "",
                        a->ns ? ":" : "", a->name, a->atype, a->prev == before ? "" : " !prev",
                        a->parent == n ? "" : " !parent");
                for (const xmlNode* c = a->children; c; c = c->next) {
                    fprintf(transcript, " %d", c->type);
                    if (c->type == XML_TEXT_NODE && c->content) quoted(c->content, (int)strlen((const char*)c->content));
                    else if (c->name) fprintf(transcript, "&%s", c->name);
                    if (c->parent != (const xmlNode*)a || (!c->next && a->last != c)) fputs(" !link", transcript);
                }
            }
            break;
        case XML_ENTITY_DECL: {
            const xmlEntity* e = (const xmlEntity*)n;
            fprintf(transcript, " etype %d length %d", e->etype, e->length);
            if (e->content) quoted(e->content, (int)strlen((const char*)e->content));
            if (e->orig) quoted(e->orig, (int)strlen((const char*)e->orig));
            if (e->SystemID) fprintf(transcript, " system %s", e->SystemID);
            if (e->ExternalID) fprintf(transcript, " public %s", e->ExternalID);
            break;
        }
        case XML_ELEMENT_DECL: {
            const xmlElement* e = (const xmlElement*)n;
            fprintf(transcript, " etype %d", e->etype);
            if (e->content) fprintf(transcript, " content %d %d %s", e->content->type, e->content->ocur,
                                    e->content->c1 && e->content->c1->name ? (const char*)e->content->c1->name : "-");
            break;
        }
        case XML_ATTRIBUTE_DECL: {
            const xmlAttribute* a = (const xmlAttribute*)n;
            fprintf(transcript, " atype %d def %d of %s", a->atype, a->def, a->elem);
            if (a->defaultValue) quoted(a->defaultValue, (int)strlen((const char*)a->defaultValue));
            for (const xmlEnumeration* e = a->tree; e; e = e->next) fprintf(transcript, " |%s", e->name);
            break;
        }
        case XML_DTD_NODE: {
            const xmlDtd* d = (const xmlDtd*)n;
            fprintf(transcript, " public %s system %s", d->ExternalID ? (const char*)d->ExternalID : "null",
                    d->SystemID ? (const char*)d->SystemID : "null");
            break;
        }
        case XML_DOCUMENT_NODE:
        case XML_HTML_DOCUMENT_NODE: {
            const xmlDoc* d = (const xmlDoc*)n;
            fprintf(transcript, " version %s encoding %s standalone %d charset %d url %s flags %d properties %d",
                    d->version ? (const char*)d->version : "null", d->encoding ? (const char*)d->encoding : "null",
                    d->standalone, d->charset, d->URL ? "yes" : "null", d->parseFlags, d->properties);
            break;
        }
        default:
            if (n->content) {
                fputc(' ', transcript);
                quoted(n->content, (int)strlen((const char*)n->content));
            }
    }
    if (n->type != XML_DOCUMENT_NODE && n->type != XML_HTML_DOCUMENT_NODE)
        fputs(wrong_links(n, parent, prev), transcript);
    fputc('\n', transcript);
    if (n->type == XML_ENTITY_REF_NODE || n->type == XML_ENTITY_DECL) return;
    all(n->children, n, depth + 1);
}

void walk(const char* what, const void* node) {
    const xmlNode* n = node;
    say("%s:%s", what, n ? "" : " null");
    if (n) one(n, n->type == XML_DOCUMENT_NODE || n->type == XML_HTML_DOCUMENT_NODE ? 0 : n->parent, n->prev, 0);
}

void dump(const char* what, xmlDocPtr doc) {
    xmlChar* s = 0;
    int n = -1;
    xmlDocDumpMemory(doc, &s, &n);
    bytes(what, s, n);
    if (s) xmlFree(s);
}

void place(const char* what, const void* node) {
    const xmlNode* n = node;
    if (!n) {
        say("%s: null", what);
        return;
    }
    if (n->type == XML_NAMESPACE_DECL) {
        const xmlNs* ns = node;
        say("%s: namespace %s=%s", what, ns->prefix ? (const char*)ns->prefix : "", ns->href);
        return;
    }
    xmlChar* path = xmlGetNodePath(n);
    say("%s: %d %s", what, n->type, path ? (const char*)path : "no path");
    if (path) xmlFree(path);
}

void error(const char* what, const xmlError* e) {
    if (!e || !e->code) {
        say("%s: no error", what);
        return;
    }
    say("%s: domain %d code %d level %d line %d column %d", what, e->domain, e->code, e->level, e->line, e->int2);
    text("  message", e->message);
    text("  str1", e->str1);
    text("  str2", e->str2);
    text("  str3", e->str3);
    say("  int1 %d, file %s", e->int1, e->file ? e->file : "null");
}

const char* file(const char* name) {
    static char path[4][512];
    static int next;
    char* p = path[next++ & 3];
    snprintf(p, sizeof path[0], "%s/%s", FOLDER, name);
    return p;
}

xmlDocPtr parse(const char* source) { return xmlReadMemory(source, (int)strlen(source), "http://example.com/a/b.xml", 0, 0); }

int main(void) {
    transcript = fopen(file("transcript"), "w");
    if (!transcript) {
        printf("no transcript");
        return 1;
    }
    static const struct {
        const char* name;
        void (*part)(void);
    } kParts[] = {
#ifdef SPEED
        {"speed", speed},
#elif defined UNFREED
        {"unfreed", unfreed},
#elif defined REMOTE
        {"remote", remote},
#elif defined HTTP_AT
        {"servers", servers},
#else
        {"strings", strings}, {"trees", trees}, {"edits", edits}, {"parsing", parsing}, {"sax", sax},
        {"output", output},   {"xpath", xpath}, {"reader", reader}, {"writer", writer}, {"schemas", schemas},
        {"variables", era_variables}, {"sax2", sax2}, {"files", files}, {"rest", rest},
        {"classes", classes}, {"tools", tools}, {"library", library}, {"dumps", dumps}, {"types", types}, {"inputs", inputs},
    {"validity", validity}, {"catalogues", catalogues}, {"paths", paths}, {"threads", threads}, {"mixed", mixed}, {"leaving", leaving},
#endif
    };
#ifdef BESIDE
    // A document larger than any other here, which stays to the end.
    xmlDocPtr beside = xmlNewDoc(X("1.0"));
    xmlNodePtr top = xmlNewNode(0, X("beside"));
    xmlDocSetRootElement(beside, top);
    for (int i = 0; i < BESIDE; ++i) xmlNewTextChild(top, 0, X("n"), X("text"));
#endif
    for (unsigned i = 0; i < sizeof kParts / sizeof kParts[0]; ++i) {
        say("==== %s", kParts[i].name);
        kParts[i].part();
    }
#ifdef BESIDE
    int left = 0;
    for (xmlNodePtr n = top->children; n; n = n->next) left += n->parent == top && n->children->parent == n;
    if (left != BESIDE) say("the document beside them has %d", left);
    xmlFreeDoc(beside);
#endif
    say("==== end");
    fclose(transcript);
    printf("the transcript is written");
    return 0;
}
