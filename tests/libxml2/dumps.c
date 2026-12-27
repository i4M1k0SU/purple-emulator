#include "guest.h"

#include <libxml/SAX.h>
#include <libxml/c14n.h>
#include <libxml/debugXML.h>
#include <libxml/globals.h>
#include <libxml/hash.h>

// Trees written out other ways than as XML, nodes taken from one document to
// another with a wrapper's help, inclusion by a context, and the tables of
// entities, notations and IDs a program may look into itself.

static const char kBook[] =
    "<?xml version=\"1.0\" encoding=\"ISO-8859-1\" standalone=\"yes\"?>\n"
    "<!DOCTYPE book [<!ELEMENT book ANY><!ELEMENT p (#PCDATA|i)*><!ATTLIST p k CDATA 'given' id ID #IMPLIED>\n"
    "<!ENTITY e 'an <i>entity</i>'><!ENTITY out SYSTEM 'out.xml'><!ENTITY % par 'param'>\n"
    "<!NOTATION gif PUBLIC '-//G' 'gif.exe'><!ENTITY pic SYSTEM 'a.gif' NDATA gif>]>\n"
    "<book xmlns=\"urn:b\" xmlns:x=\"urn:x\" x:at='1'><p id=\"one\">text &e; more</p><!-- a comment -->"
    "<?target data?><p id=\"two\" k=\"v&amp;&#10;w\"><![CDATA[<section>]]></p><x:empty/>\n</book>";

static void shown_file(const char* what, const char* path) {
    char s[4096];
    FILE* f = fopen(path, "r");
    const size_t n = f ? fread(s, 1, sizeof s - 1, f) : 0;
    if (f) fclose(f);
    s[n] = 0;
    text(what, s);
    remove(path);
}

// ---- libxml2's debugging

static void debugging(xmlDocPtr d) {
    const char* path = file("debug");
    xmlNodePtr root = xmlDocGetRootElement(d), p = root->children;
    say("true is %s, false %s", xmlBoolToText(1), xmlBoolToText(0));
    FILE* f = fopen(path, "w");
    xmlDebugDumpString(f, X("a string that is longer than the forty bytes of it that are printed"));
    fputs("|", f);
    xmlDebugDumpString(f, 0);
    fclose(f);
    shown_file("strings", path);
    #define SHOW(what, call) f = fopen(path, "w"), call, fclose(f), shown_file(what, path)
    SHOW("an attribute", xmlDebugDumpAttr(f, p->properties, 1));
    SHOW("a list of attributes", xmlDebugDumpAttrList(f, xmlDocGetRootElement(d)->properties, 0));
    SHOW("one node", xmlDebugDumpOneNode(f, p, 0));
    SHOW("a node", xmlDebugDumpNode(f, p, 2));
    SHOW("a list of nodes", xmlDebugDumpNodeList(f, p, 0));
    SHOW("the document's head", xmlDebugDumpDocumentHead(f, d));
    SHOW("the document", xmlDebugDumpDocument(f, d));
    SHOW("no document", xmlDebugDumpDocument(f, 0));
    SHOW("the DTD", xmlDebugDumpDTD(f, d->intSubset));
    // One: the order a table has several in is the library's version's.
    xmlDocPtr one = parse("<!DOCTYPE a [<!ENTITY e 'an <i>entity</i>'>]><a/>");
    SHOW("the entities", xmlDebugDumpEntities(f, one));
    xmlFreeDoc(one);
    for (xmlNodePtr n = root->children; n; n = n->next) {
        SHOW("as ls does", xmlLsOneNode(f, n));
        say("  and has %d", xmlLsCountNode(n));
    }
    SHOW("the root as ls does", xmlLsOneNode(f, root));
    say("the document has %d", xmlLsCountNode((xmlNodePtr)d));
    int rc = 0;
    SHOW("checked", rc = xmlDebugCheckDocument(f, d));
    say("  %d", rc);
    // A link that says something else.
    xmlNodePtr last = root->last;
    root->last = p;
    SHOW("checked with a wrong link", rc = xmlDebugCheckDocument(f, d));
    say("  %d", rc > 0);
    root->last = last;
}

// ---- the shell

static const char* const* g_lines;
static char* next_line(char* prompt) {
    text("asked", prompt);
    return *g_lines ? strdup(*g_lines++) : 0;
}
static void shell(void) {
    const char* path = file("shell");
    const char* other = file("other.xml");
    FILE* f = fopen(other, "w");
    fputs("<other><one/><two>2</two></other>", f);
    fclose(f);
    xmlDocPtr d = parse(kBook);
    static const char* const kLines[] = {"pwd", "ls", "cd x", "cd *", "pwd", "ls *", "cat *[1]", "base", "du", "dir", "whereis *",
                                         "grep more", "nothing at all", "bye", 0};
    g_lines = kLines;
    f = fopen(path, "w");
    char name[] = "book.xml";
    xmlShell(d, name, next_line, f);
    fclose(f);
    shown_file("a session", path);

    xmlShellCtxt s;
    memset(&s, 0, sizeof s);
    s.doc = d;
    s.node = xmlDocGetRootElement(d);
    s.filename = strdup("book.xml");
    s.output = f = fopen(path, "w");
    s.pctxt = xmlXPathNewContext(d);
    char room[500] = "";
    say("pwd %d", xmlShellPwd(&s, room, s.node->children, 0));
    text("  is", room);
    say("list %d", xmlShellList(&s, 0, s.node, 0));
    say("dir %d", xmlShellDir(&s, 0, s.node->children, 0));
    say("du %d", xmlShellDu(&s, 0, s.node, 0));
    say("cat %d", xmlShellCat(&s, 0, s.node->children, 0));
    say("base %d", xmlShellBase(&s, 0, s.node, 0));
    say("validate %d", xmlShellValidate(&s, 0, 0, 0));
    say("write %d", xmlShellWrite(&s, (char*)file("written.xml"), s.node->children, 0));
    shown_file("  what was written", file("written.xml"));
    say("save %d", xmlShellSave(&s, (char*)file("saved.xml"), 0, 0));
    shown_file("  what was saved", file("saved.xml"));
    say("load %d, loaded %d", xmlShellLoad(&s, (char*)other, 0, 0), s.loaded);
    place("  is at", s.node);
    dump("  the document", s.doc);
    say("  its questions are the document's: %d", s.pctxt && s.pctxt->doc == s.doc);
    xmlXPathObjectPtr o = xmlXPathEval(X("string(//two)"), s.pctxt);
    text("  and answered", o ? o->stringval : 0);
    xmlXPathFreeObject(o);
    say("load nothing %d", xmlShellLoad(&s, (char*)file("missing.xml"), 0, 0));
    fclose(f);
    shown_file("what they printed", path);
    xmlXPathFreeContext(s.pctxt);
    xmlFreeDoc(s.doc);
    xmlFree(s.filename);
    if (s.doc != d) xmlFreeDoc(d);
    remove(other);
    xmlShellPrintXPathError(XPATH_NODESET, "an argument");
    xmlShellPrintXPathError(XPATH_UNDEFINED, 0);
    xmlShellPrintXPathResult(0);
    xmlShellPrintNode(0);
}

// ---- canonical XML

static const char kCanon[] =
    "<!DOCTYPE a [<!ATTLIST b z CDATA 'given'>]>\n"
    "<a xmlns:q=\"urn:q\" xmlns=\"urn:a\"  c='3' b='2'><!-- c --><b q:k='1' a='&quot;'   />\r\n<q:e xmlns:q='urn:q'/><?pi x?>"
    "<![CDATA[a<b]]></a>";

static int is_visible(void* context, xmlNodePtr node, xmlNodePtr parent) {
    ++*(int*)context;
    if (node->type == XML_NAMESPACE_DECL) return 1;
    if (node->type == XML_ELEMENT_NODE && !strcmp((const char*)node->name, "b")) return 0;
    return !(parent && parent->type == XML_ELEMENT_NODE && !strcmp((const char*)parent->name, "b"));
}
static void canonical(void) {
    xmlDocPtr d = xmlReadMemory(kCanon, sizeof kCanon - 1, "c.xml", 0, XML_PARSE_DTDATTR | XML_PARSE_NOENT);
    xmlChar* s = 0;
    xmlChar* prefixes[] = {(xmlChar*)"q", 0};
    for (int mode = 0; mode < 3; ++mode)
        for (int comments = 0; comments < 2; ++comments) {
            const int n = xmlC14NDocDumpMemory(d, 0, mode, 0, comments, &s);
            say("mode %d, comments %d: %d", mode, comments, n);
            owned("  is", s);
        }
    xmlXPathContextPtr x = xmlXPathNewContext(d);
    xmlXPathRegisterNs(x, X("a"), X("urn:a"));
    xmlXPathObjectPtr o = xmlXPathEval(X("//a:b | //a:b/@* | //a:b/namespace::*"), x);
    for (int with = 0; with < 2; ++with) {
        say("a part: %d", xmlC14NDocDumpMemory(d, o->nodesetval, XML_C14N_EXCLUSIVE_1_0, with ? prefixes : 0, 0, &s));
        owned("  is", s);
    }
    const char* path = file("canon");
    say("saved: %d", xmlC14NDocSave(d, 0, 0, 0, 0, path, 0));
    shown_file("  is", path);
    say("saved nowhere: %d", xmlC14NDocSave(d, 0, 0, 0, 0, 0, 0));
    xmlOutputBufferPtr out = xmlAllocOutputBuffer(0);
    say("onto an output: %d", xmlC14NDocSaveTo(d, o->nodesetval, 0, 0, 1, out));
    text("  is", xmlOutputBufferGetContent(out));
    xmlOutputBufferClose(out);
    out = xmlAllocOutputBuffer(0);
    int asked = 0;
    say("by a callback: %d", xmlC14NExecute(d, is_visible, &asked, 0, 0, 1, out));
    text("  is", xmlOutputBufferGetContent(out));
    say("  asked %d times", asked);
    xmlOutputBufferClose(out);
    xmlXPathFreeObject(o);
    xmlXPathFreeContext(x);
    xmlFreeDoc(d);
}

// ---- between documents

static xmlNsPtr g_offered;
static xmlNsPtr offer(xmlDOMWrapCtxtPtr c, xmlNodePtr node, const xmlChar* name, const xmlChar* prefix) {
    say("a namespace for %s: %s as %s, %s", node ? (const char*)node->name : "nothing", name, prefix ? (const char*)prefix : "none",
        (const char*)c->_private);
    return g_offered;
}
static void between(void) {
    xmlDocPtr a = parse("<a xmlns:p='urn:p'><p:b p:k='1'><p:c/>text</p:b><d/></a>"), b = parse("<z xmlns:o='urn:p'/>");
    xmlNodePtr from = xmlDocGetRootElement(a)->children, to = xmlDocGetRootElement(b);
    xmlDOMWrapCtxtPtr c = xmlDOMWrapNewCtxt();
    say("a wrapper: %d %d", c->type, c->getNsForNodeFunc == 0);
    xmlNodePtr clone = 0;
    say("cloned: %d", xmlDOMWrapCloneNode(c, a, from, &clone, b, to, 1, 0));
    walk("  is", clone);
    say("  of the other document: %d", clone && clone->doc == b);
    if (clone) xmlAddChild(to, clone);
    dump("  put in", b);
    say("adopted: %d", xmlDOMWrapAdoptNode(c, a, from, b, to, 0));
    xmlAddChild(to, from);
    dump("  it is gone from", a);
    dump("  and in", b);
    // An element whose namespace is declared on no ancestor of its.
    xmlNodePtr late = xmlNewChild(xmlDocGetRootElement(a), xmlNewNs(xmlDocGetRootElement(a)->children, X("urn:l"), X("l")), X("late"), 0);
    say("reconciled: %d", xmlDOMWrapReconcileNamespaces(c, late, 0));
    dump("  is", a);
    say("removed: %d", xmlDOMWrapRemoveNode(c, a, late, 0));
    dump("  is", a);
    walk("  what was", late);
    // The program gives the namespaces.
    c->_private = (void*)"the wrapper's";
    c->getNsForNodeFunc = offer;
    g_offered = xmlNewNs(xmlDocGetRootElement(b), X("urn:offered"), X("off"));
    say("cloned with its help: %d", xmlDOMWrapCloneNode(c, a, late, &clone, b, 0, 1, 0));
    walk("  is", clone);
    if (clone) xmlFreeNode(clone);
    xmlFreeNode(late);
    xmlDOMWrapFreeCtxt(c);
    xmlFreeDoc(a);
    xmlFreeDoc(b);
}

// ---- inclusion

static void included(void) {
    FILE* f = fopen(file("part.xml"), "w");
    fputs("<part>of it</part>", f);
    fclose(f);
    char source[1024];
    snprintf(source, sizeof source, "<a xmlns:xi='http://www.w3.org/2001/XInclude'><b><xi:include href='%s'/></b><xi:include href='missing.xml'>"
             "<xi:fallback>none</xi:fallback></xi:include></a>", file("part.xml"));
    for (int way = 0; way < 5; ++way) {
        xmlDocPtr d = parse(source);
        xmlNodePtr root = xmlDocGetRootElement(d);
        int rc = -2;
        if (way == 0) {
            xmlXIncludeCtxtPtr x = xmlXIncludeNewContext(d);
            say("flags: %d", xmlXIncludeSetFlags(x, XML_PARSE_NOXINCNODE));
            rc = xmlXIncludeProcessNode(x, root->children);
            say("the other: %d", xmlXIncludeProcessNode(x, root->last));
            xmlXIncludeFreeContext(x);
        } else if (way == 1) rc = xmlXIncludeProcessTree(root);
        else if (way == 2) rc = xmlXIncludeProcessTreeFlags(root->children, XML_PARSE_NOXINCNODE);
        else if (way == 3) rc = xmlXIncludeProcessTreeFlagsData(root, XML_PARSE_NOBASEFIX, 0);
        else rc = xmlXIncludeProcessFlagsData(d, XML_PARSE_NOXINCNODE, 0);
        say("included, way %d: %d", way, rc);
        int kinds = 0;
        for (xmlNodePtr n = root->children->children; n; n = n->next) kinds = kinds * 100 + n->type;
        say("  %d", kinds);
        xmlChar* s = xmlNodeGetContent(root);
        owned("  says", s);
        xmlFreeDoc(d);
    }
    say("no context: %d", xmlXIncludeNewContext(0) == 0);
    remove(file("part.xml"));
}

// ---- tables

static void count(void* p, void* data, xmlChar* name) { ++*(int*)data; }
static void entity_found(void* p, void* data, xmlChar* name) {
    xmlEntityPtr e = p;
    if (!strcmp((const char*)name, (const char*)data)) say("  %s is %d: %s", e->name, e->etype, e->content ? (const char*)e->content : "nothing");
}
static void looked_into(xmlDocPtr d) {
    xmlDtdPtr t = d->intSubset;
    say("entities %d, of a DTD %d, elements %d, attributes %d, notations %d, IDs %d", xmlHashSize(t->entities), xmlHashSize(t->pentities),
        xmlHashSize(t->elements), xmlHashSize(t->attributes), xmlHashSize(t->notations), xmlHashSize(d->ids));
    xmlEntityPtr e = xmlHashLookup(t->entities, X("e"));
    text("one of them", e ? e->content : 0);
    say("  the same as asked for: %d", e == xmlGetDocEntity(d, X("e")));
    say("  none: %d", xmlHashLookup(t->entities, X("nothing")) == 0);
    xmlElementPtr p = xmlHashLookup2(t->elements, X("p"), 0);
    say("an element of kind %d, the DTD's: %d", p ? p->etype : -1, p == xmlGetDtdElementDesc(t, X("p")));
    xmlAttributePtr k = xmlHashLookup3(t->attributes, X("k"), 0, X("p"));
    text("an attribute's default", k ? k->defaultValue : 0);
    xmlNotationPtr n = xmlHashLookup(t->notations, X("gif"));
    say("a notation: %s %s %s", n->name, n->PublicID, n->SystemID);
    say("  the same again: %d", n == xmlHashLookup(t->notations, X("gif")));
    xmlDocPtr other = parse("<!DOCTYPE a [<!NOTATION png SYSTEM 'png.exe'>]><a/>");
    n = xmlHashLookup(other->intSubset->notations, X("png"));
    say("another: %s %d %s", n->name, n->PublicID == 0, n->SystemID);
    xmlFreeDoc(other);
    xmlIDPtr id = xmlHashLookup(d->ids, X("two"));
    say("an ID: %s, line %d", id->value, id->lineno);
    place("  of", id->attr->parent);
    int all = 0;
    xmlHashScan(t->entities, (xmlHashScanner)count, &all);
    say("scanned %d", all);
    xmlHashScan(t->entities, (xmlHashScanner)entity_found, "pic");
}
static void entities_apart(xmlDocPtr d) {
    xmlEntitiesTablePtr t = xmlCreateEntitiesTable();
    say("a table with %d", xmlHashSize(t));
    xmlEntityPtr e = xmlNewEntity(0, X("alone"), XML_INTERNAL_GENERAL_ENTITY, 0, 0, X("no document's & <b>"));
    walk("an entity", e);
    say("added %d, twice %d", xmlHashAddEntry(t, X("alone"), e), xmlHashAddEntry(t, X("alone"), e));
    say("  looked up it is itself: %d", xmlHashLookup(t, X("alone")) == e);
    xmlBufferPtr b = xmlBufferCreate();
    xmlDumpEntitiesTable(b, t);
    text("  written", xmlBufferContent(b));
    xmlBufferEmpty(b);
    xmlFreeEntitiesTable(t);
    t = xmlCopyEntitiesTable(d->intSubset->pentities);
    e = xmlHashLookup(t, X("par"));
    say("a copy with %d", xmlHashSize(t));
    text("  has", e ? e->content : 0);
    say("  and is no longer the DTD's: %d", e != xmlHashLookup(d->intSubset->pentities, X("par")));
    xmlDumpEntitiesTable(b, t);
    text("  written", xmlBufferContent(b));
    xmlFreeEntitiesTable(t);
    xmlBufferFree(b);
    e = xmlNewEntity(d, X("late"), XML_INTERNAL_GENERAL_ENTITY, 0, 0, X("added"));
    say("one of the document's: %d", e == xmlGetDocEntity(d, X("late")) && e->parent == d->intSubset);
    say("an old one: %d", xmlEncodeEntities(d, X("a & b")) == 0);
    xmlEncodeEntities(d, X("a & b"));
    xmlInitializePredefinedEntities();
    xmlCleanupPredefinedEntities();
    text("still there", xmlGetPredefinedEntity(X("lt"))->content);
}

// ---- and the rest

static int shout(unsigned char* out, int* room, const unsigned char* in, int* size) {
    int n = 0;
    for (; n < *size && n < *room; ++n) out[n] = in[n] >= 'a' && in[n] <= 'z' ? in[n] - 32 : in[n];
    *room = *size = n;
    return n;
}
static void written_by_hand(xmlDocPtr d) {
    const char* path = file("escaped");
    xmlSaveCtxtPtr s = xmlSaveToFilename(path, 0, 0);
    say("escapes: %d %d", xmlSaveSetEscape(s, shout), xmlSaveSetAttrEscape(s, shout));
    xmlSaveTree(s, xmlDocGetRootElement(d));
    xmlSaveClose(s);
    shown_file("  is", path);
    say("no context: %d %d", xmlSaveSetEscape(0, shout), xmlSaveSetAttrEscape(0, shout));
    say("compression: %d", xmlGetCompressMode());
    xmlSetCompressMode(5);
    say("  %d", xmlGetCompressMode());
    xmlSetCompressMode(20);
    say("  %d", xmlGetCompressMode());
    xmlSetCompressMode(-3);
    say("  %d", xmlGetCompressMode());
    xmlNodePtr root = xmlDocGetRootElement(d);
    xmlNewNsPropEatName(root, root->nsDef->next, xmlStrdup(X("eaten")), X("yes"));
    owned("a property by a name it frees", xmlGetNsProp(root, X("eaten"), X("urn:x")));

    xmlOutputBufferPtr out = xmlAllocOutputBuffer(0);
    say("content: %d", xmlBufGetNodeContent(out->buffer, root->children));
    text("  is", xmlOutputBufferGetContent(out));
    say("  less %d, then %d", (int)xmlBufShrink(out->buffer, 2), (int)xmlOutputBufferGetSize(out));
    say("  more than there is: %d", (int)xmlBufShrink(out->buffer, 5000));
    say("a node: %d", (int)xmlBufNodeDump(out->buffer, d, root->children, 0, 0));
    text("  is", xmlOutputBufferGetContent(out));
    xmlOutputBufferClose(out);

    xmlParserCtxtPtr p = xmlCreateMemoryParserCtxt(kBook, sizeof kBook - 1);
    xmlParserPrintFileInfo(p->input);
    xmlParserPrintFileContext(p->input);
    xmlParserPrintFileInfo(0);
    xmlFreeParserCtxt(p);

    xmlSAXHandler h;
    memset(&h, 0, sizeof h);
    xmlSAX2InitDocbDefaultSAXHandler(&h);
    say("DocBook's: %d %d %d %d %d", h.startElement != 0, h.processingInstruction == 0, h.cdataBlock == 0, h.initialized,
        h.startElementNs == 0);
    docbDefaultSAXHandlerInit();
    say("  and the variable: %d", docbDefaultSAXHandler.startElement == h.startElement);

    // The first version's tables, by the names they were filled by before. The
    // low bit of a function's address is left out: the linker the shipped
    // library is built with leaves it out of the library's own words.
    void* const known[] = {xmlSAX2InternalSubset, xmlSAX2IsStandalone, xmlSAX2HasInternalSubset, xmlSAX2HasExternalSubset,
        xmlSAX2ResolveEntity, xmlSAX2GetEntity, xmlSAX2EntityDecl, xmlSAX2NotationDecl, xmlSAX2AttributeDecl,
        xmlSAX2ElementDecl, xmlSAX2UnparsedEntityDecl, xmlSAX2SetDocumentLocator, xmlSAX2StartDocument, xmlSAX2EndDocument,
        xmlSAX2StartElement, xmlSAX2EndElement, xmlSAX2Reference, xmlSAX2Characters, xmlSAX2IgnorableWhitespace,
        xmlSAX2ProcessingInstruction, xmlSAX2Comment, xmlParserWarning, xmlParserError, xmlSAX2GetParameterEntity,
        xmlSAX2CDataBlock, xmlSAX2ExternalSubset};
    for (int i = 0; i < 4; ++i) {
        xmlSAXHandlerV1 v;
        memset(&v, 0, sizeof v);
        if (i == 1) v.comment = xmlSAX2Comment;
        i < 2 ? initxmlDefaultSAXHandler(&v, i) : i == 2 ? inithtmlDefaultSAXHandler(&v) : initdocbDefaultSAXHandler(&v);
        char line[200];
        int n = 0;
        void* words[27];
        memcpy(words, &v, sizeof words);
        for (int w = 0; w < 27; ++w) {
            int which = -1;
            for (int k = 0; k < 26 && words[w]; ++k)
                if (((size_t)words[w] | 1) == ((size_t)known[k] | 1)) which = k;
            n += snprintf(line + n, sizeof line - n, words[w] ? "%d " : "- ", which);
        }
        say("the first version's %d: %s of %d", i, line, v.initialized);
        v.comment = 0;
        i < 2 ? initxmlDefaultSAXHandler(&v, i) : i == 2 ? inithtmlDefaultSAXHandler(&v) : initdocbDefaultSAXHandler(&v);
        say("  not again: %d", v.comment == 0);
        xmlSAXHandler whole;
        memset(&whole, 0, sizeof whole);
        memcpy(&whole, &v, sizeof v);
        xmlDocPtr read = i < 2 ? xmlSAXParseMemory(&whole, "<a b='c'>text<e/></a>", 21, 0) : 0;
        dump("  parsed with", read);
        xmlFreeDoc(read);
    }
}

void dumps(void) {
    say("== dumps");
    xmlDocPtr d = parse(kBook);
    debugging(d);
    shell();
    canonical();
    between();
    included();
    looked_into(d);
    entities_apart(d);
    written_by_hand(d);
    xmlFreeDoc(d);
}
