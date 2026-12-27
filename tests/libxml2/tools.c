#include "guest.h"

#include <libxml/dict.h>
#include <libxml/hash.h>
#include <libxml/list.h>
#include <libxml/pattern.h>
#include <libxml/xmlautomata.h>

// ---- lists

static int by_number(const void* a, const void* b) { return *(const int*)a - *(const int*)b; }
static int gone;
static void let_go(xmlLinkPtr link) { say("  a link let go of, %d", *(int*)xmlLinkGetData(link)); ++gone; }
static int each(const void* data, void* user) {
    int* left = user;
    say("  %d", *(const int*)data);
    return --*left;
}
static void whole(const char* what, xmlListPtr l) {
    int left = 100;
    say("%s: %d, empty %d", what, xmlListSize(l), xmlListEmpty(l));
    xmlListWalk(l, each, &left);
}

static void lists(void) {
    static int n[] = {5, 3, 9, 3, 7, 1};
    static int three = 3, four = 4;
    xmlListPtr l = xmlListCreate(let_go, by_number);
    say("a new list: %d, empty %d", xmlListSize(l), xmlListEmpty(l));
    for (int i = 0; i < 4; ++i) say("Insert %d", xmlListInsert(l, &n[i]));
    say("Append %d", xmlListAppend(l, &n[4]));
    whole("in order", l);
    say("Search %d, ReverseSearch %d", xmlListSearch(l, &three) == &n[3], xmlListReverseSearch(l, &three) == &n[1]);
    say("...of what is not there: %d %d", xmlListSearch(l, &four) == 0, xmlListReverseSearch(l, &four) == 0);
    say("PushFront %d, PushBack %d", xmlListPushFront(l, &n[2]), xmlListPushBack(l, &n[5]));
    say("Front %d, End %d", *(int*)xmlLinkGetData(xmlListFront(l)), *(int*)xmlLinkGetData(xmlListEnd(l)));
    say("the front asked for twice is the same link: %d", xmlListFront(l) == xmlListFront(l));
    int left = 2;
    say("the first two from the end:");
    xmlListReverseWalk(l, each, &left);
    xmlListReverse(l);
    whole("reversed", l);
    xmlListSort(l);
    whole("sorted", l);
    say("RemoveFirst %d, RemoveLast %d, RemoveAll %d, and what is not there %d", xmlListRemoveFirst(l, &three),
        xmlListRemoveLast(l, &three), xmlListRemoveAll(l, &n[2]), xmlListRemoveFirst(l, &four));
    whole("without them", l);
    xmlListPtr copy = xmlListDup(l);
    whole("a copy", copy);
    xmlListPopFront(l);
    xmlListPopBack(l);
    whole("popped", l);
    say("Copy %d", xmlListCopy(copy, l));
    whole("copied into", copy);
    xmlListMerge(l, copy);
    whole("merged", l);
    whole("...and the one it came from", copy);
    xmlListClear(copy);
    xmlListDelete(copy);
    gone = 0;
    xmlListDelete(l);
    say("%d let go of with the list", gone);

    // With no comparison there is still an order: the addresses'.
    l = xmlListCreate(0, 0);
    xmlListPushBack(l, &n[0]);
    xmlListPushBack(l, &n[1]);
    say("without functions: %d, found %d", xmlListSize(l), xmlListSearch(l, &n[1]) == &n[1]);
    xmlListDelete(l);
    xmlListDelete(0);
    say("of no list: %d %d %d %d", xmlListEmpty(0), xmlListSize(0), xmlListInsert(0, &three), xmlListDup(0) == 0);
}

// ---- tables

// A table is gone over in no order that is promised, so what a scan is handed
// is put in order before it is written down.
static char seen[32][96];
static int seen_n;
static int by_text(const void* a, const void* b) { return strcmp(a, b); }
static void told(const char* what) {
    qsort(seen, (size_t)seen_n, sizeof seen[0], by_text);
    say("%s: %d", what, seen_n);
    for (int i = 0; i < seen_n; ++i) say("  %s", seen[i]);
    seen_n = 0;
}
static const char* or_none(const xmlChar* s) { return s ? (const char*)s : "-"; }
static void scan(void* payload, void* data, const xmlChar* name) {
    snprintf(seen[seen_n++ & 31], sizeof seen[0], "%s=%s %s", or_none(name), (char*)payload, (char*)data);
}
static void scan_whole(void* payload, void* data, const xmlChar* name, const xmlChar* name2, const xmlChar* name3) {
    snprintf(seen[seen_n++ & 31], sizeof seen[0], "%s:%s:%s=%s %s", or_none(name), or_none(name2), or_none(name3),
             (char*)payload, (char*)data);
}
static void entry_gone(void* payload, const xmlChar* name) {
    snprintf(seen[seen_n++ & 31], sizeof seen[0], "%s=%s freed", or_none(name), (char*)payload);
    free(payload);
}
static void* entry_copied(void* payload, const xmlChar* name) {
    char s[64];
    snprintf(s, sizeof s, "%s of %s", (char*)payload, or_none(name));
    return strdup(s);
}
static const char* found(void* payload) { return payload ? payload : "nothing"; }

static void tables(xmlHashTablePtr t) {
    say("AddEntry %d %d", xmlHashAddEntry(t, X("one"), strdup("1")), xmlHashAddEntry(t, X("two"), strdup("2")));
    char* again = strdup("again");
    say("...the same again %d", xmlHashAddEntry(t, X("one"), again));
    free(again);
    say("AddEntry2 %d, AddEntry3 %d", xmlHashAddEntry2(t, X("a"), X("b"), strdup("a b")),
        xmlHashAddEntry3(t, X("a"), X("b"), X("c"), strdup("a b c")));
    say("AddEntry3 %d %d", xmlHashAddEntry3(t, X("p:n"), X("q:m"), X("r:k"), strdup("prefixed")),
        xmlHashAddEntry2(t, X("p:n"), X("q:m"), strdup("prefixed twice")));
    say("AddEntry %d", xmlHashAddEntry(t, X("p:n"), strdup("prefixed once")));
    say("Size %d", xmlHashSize(t));
    say("Lookup %s, %s", found(xmlHashLookup(t, X("one"))), found(xmlHashLookup(t, X("none"))));
    say("Lookup2 %s, Lookup3 %s", found(xmlHashLookup2(t, X("a"), X("b"))),
        found(xmlHashLookup3(t, X("a"), X("b"), X("c"))));
    say("QLookup %s, QLookup2 %s, QLookup3 %s", found(xmlHashQLookup(t, X("p"), X("n"))),
        found(xmlHashQLookup2(t, X("p"), X("n"), X("q"), X("m"))),
        found(xmlHashQLookup3(t, X("p"), X("n"), X("q"), X("m"), X("r"), X("k"))));
    xmlHashScan(t, scan, "every");
    told("Scan");
    xmlHashScan3(t, X("a"), 0, 0, scan, "those of a");
    told("Scan3");
    xmlHashScanFull(t, scan_whole, "whole");
    told("ScanFull");
    xmlHashScanFull3(t, 0, X("b"), 0, scan_whole, "those with b");
    told("ScanFull3");
    say("UpdateEntry %d", xmlHashUpdateEntry(t, X("one"), strdup("one more"), entry_gone));
    say("UpdateEntry2 %d", xmlHashUpdateEntry2(t, X("a"), X("b"), strdup("two more"), entry_gone));
    say("UpdateEntry3 %d", xmlHashUpdateEntry3(t, X("x"), X("y"), X("z"), strdup("new"), entry_gone));
    told("what that let go of");
    say("RemoveEntry %d, once more %d", xmlHashRemoveEntry(t, X("two"), entry_gone),
        xmlHashRemoveEntry(t, X("two"), entry_gone));
    say("RemoveEntry2 %d, RemoveEntry3 %d", xmlHashRemoveEntry2(t, X("p:n"), X("q:m"), entry_gone),
        xmlHashRemoveEntry3(t, X("x"), X("y"), X("z"), entry_gone));
    told("what that let go of");
    xmlHashTablePtr copy = xmlHashCopy(t, entry_copied);
    say("a copy: %d", xmlHashSize(copy));
    xmlHashFree(copy, entry_gone);
    told("its entries");
    // The default one is the program's free.
    say("RemoveEntry %d", xmlHashRemoveEntry(t, X("p:n"), xmlHashDefaultDeallocator));
    xmlHashFree(t, entry_gone);
    told("the rest");
}

// ---- dictionaries

static void dictionaries(void) {
    say("InitializeDict %d", xmlInitializeDict() >= 0);
    xmlDictPtr d = xmlDictCreate();
    const xmlChar* a = xmlDictLookup(d, X("alpha"), -1);
    text("Exists", xmlDictExists(d, X("alphabet"), 5));
    say("...the same one %d, and of what is not there %d", xmlDictExists(d, X("alpha"), -1) == a,
        xmlDictExists(d, X("beta"), -1) == 0);
    const xmlChar* q = xmlDictQLookup(d, X("p"), X("name"));
    text("QLookup", q);
    say("...is Lookup's of the whole %d", xmlDictLookup(d, X("p:name"), -1) == q);
    text("...with no prefix", xmlDictQLookup(d, 0, X("name")));
    xmlDictPtr sub = xmlDictCreateSub(d);
    say("one over it finds the same string: %d %d", xmlDictLookup(sub, X("alpha"), -1) == a,
        xmlDictExists(sub, X("p:name"), -1) == q);
    const xmlChar* own = xmlDictLookup(sub, X("its own"), -1);
    say("...and has its own: %d %d, %d", xmlDictOwns(sub, own), xmlDictOwns(d, own), xmlDictOwns(sub, a));
    say("usage %d, a limit %d, %d", xmlDictGetUsage(d) > 0, (int)xmlDictSetLimit(d, 5000000),
        (int)xmlDictSetLimit(d, 0));
    xmlDictFree(d);
    text("after the first is let go of", xmlDictLookup(sub, X("alpha"), -1));
    xmlDictFree(sub);
    xmlHashTablePtr t = xmlHashCreateDict(4, 0);
    say("CreateDict %d", t != 0);
    xmlHashFree(t, 0);
    xmlDictCleanup();
    d = xmlDictCreate();
    t = xmlHashCreateDict(4, d);
    xmlDictFree(d);
    tables(t);
}

// ---- addresses

static void parts(const char* what, const xmlURI* u) {
    if (!u) {
        say("%s: null", what);
        return;
    }
    say("%s: scheme %s opaque %s authority %s server %s user %s port %d path %s query %s fragment %s cleanup %d raw %s",
        what, u->scheme ? u->scheme : "-", u->opaque ? u->opaque : "-", u->authority ? u->authority : "-",
        u->server ? u->server : "-", u->user ? u->user : "-", u->port, u->path ? u->path : "-",
        u->query ? u->query : "-", u->fragment ? u->fragment : "-", u->cleanup, u->query_raw ? u->query_raw : "-");
}

static void addresses(void) {
    static const char* const all[] = {
        "http://me:secret@example.com:8080/a/b%20c/../d?x=%31&y=2#part", "mailto:someone@example.com", "../up/one?q",
        "file:///tmp/a%2Fb", "urn:isbn:0451450523", "//host/path", "", "http://[::1]/", "http://a b/", "%zz"};
    for (unsigned i = 0; i < sizeof all / sizeof all[0]; ++i) {
        xmlURIPtr u = xmlParseURI(all[i]);
        parts(all[i], u);
        if (u) owned("  SaveUri", xmlSaveUri(u));
        xmlFreeURI(u);
        u = xmlParseURIRaw(all[i], 1);
        parts("  raw", u);
        xmlFreeURI(u);
    }
    xmlURIPtr u = xmlCreateURI();
    parts("a new one", u);
    say("ParseURIReference %d", xmlParseURIReference(u, "http://example.com/one?two"));
    parts("...into it", u);
    // The strings are the program's to replace.
    xmlFree(u->path);
    u->path = (char*)xmlStrdup(X("/another path"));
    u->port = 81;
    owned("...changed by hand", xmlSaveUri(u));
    say("...and one that is wrong: %d", xmlParseURIReference(u, "http://a b/") != 0);
    parts("...leaves", u);
    FILE* f = fopen(file("printed"), "w");
    xmlParseURIReference(u, "ftp://example.com/printed");
    xmlPrintURI(f, u);
    fclose(f);
    xmlFreeURI(u);
    char line[64] = "";
    f = fopen(file("printed"), "r");
    if (f && !fgets(line, sizeof line, f)) line[0] = 0;
    if (f) fclose(f);
    text("PrintURI", line);
    char path[] = "/a/./b/../c//d/..";
    say("NormalizeURIPath %d", xmlNormalizeURIPath(path));
    text("  ", path);
    say("...of nothing %d", xmlNormalizeURIPath(0));
}

// ---- patterns

static void matches(const char* pattern, const xmlChar** names, xmlDocPtr d) {
    xmlPatternPtr p = xmlPatterncompile(X(pattern), 0, XML_PATTERN_DEFAULT, names);
    if (!p) {
        say("%s: does not compile", pattern);
        return;
    }
    say("%s: streamable %d, depths %d to %d, from the root %d", pattern, xmlPatternStreamable(p), xmlPatternMinDepth(p),
        xmlPatternMaxDepth(p), xmlPatternFromRoot(p));
    xmlNodePtr top = xmlDocGetRootElement(d);
    for (xmlNodePtr n = top; n;) {
        if (n->type == XML_ELEMENT_NODE) {
            if (xmlPatternMatch(p, n) == 1) place("  matches", n);
            for (xmlAttrPtr a = n->properties; a; a = a->next)
                if (xmlPatternMatch(p, (xmlNodePtr)a) == 1) place("  matches", a);
        }
        if (n->children) n = n->children;
        else {
            while (n && n != top && !n->next) n = n->parent;
            n = n == top ? 0 : n ? n->next : 0;
        }
    }
    xmlStreamCtxtPtr s = xmlPatternGetStreamCtxt(p);
    if (s) {
        say("  a stream: %d", xmlStreamPush(s, 0, 0));
        say("  a %d, b %d", xmlStreamPush(s, X("a"), 0), xmlStreamPush(s, X("b"), X("urn:b")));
        say("  @k %d, wants any %d", xmlStreamPushAttr(s, X("k"), 0), xmlStreamWantsAnyNode(s));
        say("  back %d %d, a text %d", xmlStreamPop(s), xmlStreamPop(s), xmlStreamPushNode(s, 0, 0, XML_TEXT_NODE));
        xmlFreeStreamCtxt(s);
    } else say("  no stream");
    xmlFreePattern(p);
}

static void patterns(void) {
    xmlDocPtr d = parse("<a k='1'><b xmlns='urn:b' k='2'><c xmlns='' k='3'/>text</b><c><b/></c></a>");
    const xmlChar* names[] = {X("urn:b"), X("n"), 0, 0};
    static const char* const all[] = {"a", "a/n:b", "//c", "/a/c", "//@k", "n:b/c|c/b", "*", "n:*", "no:b", "a[1]", "."};
    for (unsigned i = 0; i < sizeof all / sizeof all[0]; ++i) matches(all[i], names, d);
    xmlDictPtr dict = xmlDictCreate();
    xmlPatternPtr p = xmlPatterncompile(X("a|b|c"), dict, XML_PATTERN_XSSEL, 0);
    xmlDictFree(dict);
    say("with a dictionary: %d", p && xmlPatternMatch(p, xmlDocGetRootElement(d)));
    xmlFreePatternList(p);
    say("of no pattern: %d %d", xmlPatternMatch(0, 0), xmlPatternStreamable(0));
    xmlFreeDoc(d);
}

// ---- automata

static void on_word(xmlRegExecCtxtPtr exec, const xmlChar* token, void* transition, void* input) {
    say("  %s: %s, %s, %s", (const char*)exec, or_none(token), transition ? (char*)transition : "-",
        input ? (char*)input : "-");
}

static void next_values(xmlRegExecCtxtPtr e) {
    xmlChar* values[8] = {0};
    int some = 8, none = -1, end = -1;
    const int rc = xmlRegExecNextValues(e, &some, &none, values, &end);
    say("NextValues %d: %d and %d, at an end %d", rc, some, none, end);
    for (int i = 0; i < some + none && i < 8; ++i) text("  ", values[i]);
}

static void run(xmlRegexpPtr r, const char* const* words) {
    xmlRegExecCtxtPtr e = xmlRegNewExecCtxt(r, on_word, "the program's");
    next_values(e);
    for (; *words; ++words) {
        const int rc = xmlRegExecPushString(e, X(*words), (void*)*words);
        say("PushString %s: %d", *words, rc);
        if (rc < 0) {
            const xmlChar* refused = 0;
            xmlChar* values[8] = {0};
            int some = 8, none = -1, end = -1;
            const int said = xmlRegExecErrInfo(e, &refused, &some, &none, values, &end);
            say("ErrInfo %d: %d and %d, at an end %d", said, some, none, end);
            text("  refused", refused);
            for (int i = 0; i < some + none && i < 8; ++i) text("  ", values[i]);
        }
    }
    say("the end: %d", xmlRegExecPushString(e, 0, 0));
    xmlRegFreeExecCtxt(e);
}

static void automata(void) {
    xmlAutomataPtr am = xmlNewAutomata();
    xmlAutomataStatePtr start = xmlAutomataGetInitState(am);
    say("the first state is the same one: %d", start && start == xmlAutomataGetInitState(am));
    xmlAutomataStatePtr one = xmlAutomataNewTransition(am, start, 0, X("one"), "first");
    xmlAutomataStatePtr two = xmlAutomataNewState(am);
    say("a transition into a state answers it: %d", xmlAutomataNewTransition2(am, one, two, X("two"), X("urn:t"), "second") == two);
    // One to three of a word, as libxml2's own schemas ask for them.
    const int one_to_three = xmlAutomataNewCounter(am, 0, 2);
    xmlAutomataStatePtr hop = xmlAutomataNewEpsilon(am, two, 0);
    xmlAutomataStatePtr some = xmlAutomataNewTransition(am, hop, 0, X("some"), "counted");
    xmlAutomataNewCountedTrans(am, some, hop, one_to_three);
    xmlAutomataStatePtr last = xmlAutomataNewCounterTrans(am, some, 0, one_to_three);
    say("SetFinalState %d, IsDeterminist %d", xmlAutomataSetFinalState(am, last), xmlAutomataIsDeterminist(am));
    xmlRegexpPtr r = xmlAutomataCompile(am);
    xmlFreeAutomata(am);
    say("Compile %d, determinist %d", r != 0, xmlRegexpIsDeterminist(r));
    static const char* const right[] = {"one", "two|urn:t", "some", "some", 0};
    static const char* const more[] = {"one", "two|urn:t", "some", "some", "some", "some", 0};
    static const char* const wrong[] = {"one", "three", 0};
    static const char* const less[] = {"one", "two|urn:t", 0};
    run(r, right);
    run(r, more);
    run(r, wrong);
    run(r, less);
    xmlRegExecCtxtPtr e = xmlRegNewExecCtxt(r, 0, 0);
    say("PushString2 %d %d", xmlRegExecPushString2(e, X("one"), 0, 0), xmlRegExecPushString2(e, X("two"), X("urn:t"), 0));
    xmlRegFreeExecCtxt(e);
    xmlRegFreeRegexp(r);

    // The kinds a schema's groups are made of.
    am = xmlNewAutomata();
    start = xmlAutomataGetInitState(am);
    xmlAutomataStatePtr s = xmlAutomataNewNegTrans(am, start, 0, X("not"), X("urn:n"), "anything else");
    s = xmlAutomataNewCountTrans(am, s, 0, X("n"), 0, 3, "three at most");
    s = xmlAutomataNewCountTrans2(am, s, 0, X("c"), X("urn:c"), 1, 2, "twice at most");
    s = xmlAutomataNewOnceTrans(am, s, 0, X("once"), 1, 1, "once");
    s = xmlAutomataNewOnceTrans2(am, s, 0, X("o"), X("urn:o"), 1, 1, "once more");
    say("of every kind: %d", s != 0);
    const int counter = xmlAutomataNewCounter(am, 0, 2);
    say("NewCounter %d", counter);
    s = xmlAutomataNewCountedTrans(am, s, 0, counter);
    s = xmlAutomataNewCounterTrans(am, s, 0, counter);
    s = xmlAutomataNewAllTrans(am, s, 0, 0);
    say("...and those that count: %d", s != 0);
    xmlAutomataSetFinalState(am, s);
    xmlFreeAutomata(am);
    say("of no automaton: %d %d %d", xmlAutomataNewState(0) == 0, xmlAutomataSetFinalState(0, 0), xmlAutomataCompile(0) == 0);

    r = xmlRegexpCompile(X("a(b|c)*"));
    FILE* f = fopen(file("regexp"), "w");
    xmlRegexpPrint(f, r);
    fclose(f);
    xmlRegFreeRegexp(r);
    char line[128];
    f = fopen(file("regexp"), "r");
    // What is said of a group is more or less, by the version.
    while (f && fgets(line, sizeof line, f))
        if (!strstr(line, "subexpr")) text("RegexpPrint", line);
    if (f) fclose(f);
}

// ---- text made by a format

static int by_list(xmlChar* to, int room, const char* format, ...) {
    va_list ap;
    va_start(ap, format);
    const int n = xmlStrVPrintf(to, room, format, ap);
    va_end(ap);
    return n;
}

static void formats(void) {
    xmlChar s[16];
    say("StrPrintf %d", xmlStrPrintf(s, sizeof s, "%d %s %.2f", 7, "seven", 7.5));
    text("  ", s);
    xmlStrPrintf(s, sizeof s, "%s", "longer than there is room for");
    text("cut short", s);
    say("StrVPrintf %d", by_list(s, sizeof s, "%s-%lld", "a", 1234567890123LL));
    text("  ", s);
    say("without a place %d, a format %d", xmlStrPrintf(0, 16, "a"), xmlStrPrintf(s, sizeof s, 0));
}

void tools(void) {
    lists();
    tables(xmlHashCreate(0));
    dictionaries();
    addresses();
    patterns();
    automata();
    formats();
}
