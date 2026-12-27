#include "guest.h"

#include <libxml/catalog.h>
#include <libxml/relaxng.h>

// Catalogs, and the readers and writers that work on a document that is there.

static const char* or_none(const void* s) { return s ? (const char*)s : "(none)"; }
static void put(const char* name, const char* s) {
    FILE* f = fopen(file(name), "w");
    fputs(s, f);
    fclose(f);
}
static const char kCatalog[] =
    "<?xml version='1.0'?>\n<catalog xmlns='urn:oasis:names:tc:entity:xmlns:xml:catalog'>"
    "<system systemId='urn:s' uri='http://example.com/s'/><public publicId='-//P' uri='http://example.com/p'/>"
    "<uri name='urn:u' uri='http://example.com/u'/><rewriteURI uriStartString='urn:r/' rewritePrefix='http://example.com/r/'/></catalog>";
static const char kSgml[] = "PUBLIC \"-//Q\" \"http://example.com/q\"\nSYSTEM \"urn:t\" \"http://example.com/t\"\n";

// What a catalog is written out as, by the names of its entries: in no order.
static void written(const char* what, const char* name) {
    FILE* f = fopen(file(name), "r");
    char all[2048];
    all[f ? fread(all, 1, sizeof all - 1, f) : 0] = 0;
    if (f) fclose(f);
    say("%s: %d %d %d %d", what, strstr(all, "urn:s") != 0, strstr(all, "-//P") != 0, strstr(all, "-//Q") != 0, strstr(all, "urn:mine") != 0);
    remove(file(name));
}
static void catalogs_of(void) {
    put("catalog.xml", kCatalog);
    put("catalog.soc", kSgml);
    xmlCatalogPtr c = xmlLoadACatalog(file("catalog.xml"));
    say("loaded: %d, empty %d", c != 0, xmlCatalogIsEmpty(c));
    owned("a system's", xmlACatalogResolveSystem(c, X("urn:s")));
    owned("a public one", xmlACatalogResolvePublic(c, X("-//P")));
    owned("either", xmlACatalogResolve(c, X("-//P"), X("urn:nothing")));
    owned("a URI", xmlACatalogResolveURI(c, X("urn:r/deep")));
    owned("none", xmlACatalogResolveURI(c, X("urn:nothing")));
    say("added: %d", xmlACatalogAdd(c, X("uri"), X("urn:mine"), X("http://example.com/mine")));
    owned("  is", xmlACatalogResolveURI(c, X("urn:mine")));
    FILE* f = fopen(file("out.xml"), "w");
    xmlACatalogDump(c, f);
    fclose(f);
    written("written", "out.xml");
    say("removed: %d", xmlACatalogRemove(c, X("urn:mine")));
    owned("  gone", xmlACatalogResolveURI(c, X("urn:mine")));
    xmlFreeCatalog(c);
    c = xmlNewCatalog(1);
    say("a new one: %d, empty %d", c != 0, xmlCatalogIsEmpty(c));
    xmlFreeCatalog(c);
    c = xmlLoadSGMLSuperCatalog(file("catalog.soc"));
    say("of SGML: %d", c != 0);
    owned("  a public one", xmlACatalogResolvePublic(c, X("-//Q")));
    say("  made XML: %d", xmlConvertSGMLCatalog(c));
    xmlFreeCatalog(c);
    xmlDocPtr d = xmlParseCatalogFile(file("catalog.xml"));
    say("a file of one: %s", d ? (const char*)xmlDocGetRootElement(d)->name : "none");
    xmlFreeDoc(d);

    // The process's.
    say("what is allowed: %d", xmlCatalogGetDefaults());
    xmlCatalogSetDefaults(XML_CATA_ALLOW_GLOBAL);
    say("  now %d", xmlCatalogGetDefaults());
    xmlCatalogSetDefaults(XML_CATA_ALLOW_ALL);
    say("prefers: %d", xmlCatalogSetDefaultPrefer(XML_CATA_PREFER_SYSTEM));
    say("  then %d", xmlCatalogSetDefaultPrefer(XML_CATA_PREFER_PUBLIC));
    say("debugged: %d %d", xmlCatalogSetDebug(0), xmlCatalogSetDebug(0));
    xmlCatalogCleanup();
    xmlLoadCatalogs(file("catalog.xml"));
    owned("by all of them", xmlCatalogResolveSystem(X("urn:s")));
    text("  the old way", xmlCatalogGetSystem(X("urn:s")));
    text("  and", xmlCatalogGetPublic(X("-//P")));
    text("  none", xmlCatalogGetSystem(X("urn:nothing")));
    xmlCatalogAdd(X("system"), X("urn:mine"), X("http://example.com/mine"));
    f = fopen(file("out.xml"), "w");
    xmlCatalogDump(f);
    fclose(f);
    written("written", "out.xml");
    say("converted: %d", xmlCatalogConvert() <= 0);
    xmlCatalogCleanup();
    // One document's.
    void* local = xmlCatalogAddLocal(0, X(file("catalog.xml")));
    say("a document's: %d, and another %d", local != 0, xmlCatalogAddLocal(local, X(file("none.xml"))) == local);
    owned("  a system's", xmlCatalogLocalResolve(local, 0, X("urn:s")));
    owned("  a URI", xmlCatalogLocalResolveURI(local, X("urn:u")));
    xmlCatalogFreeLocal(local);
    remove(file("catalog.xml"));
    remove(file("catalog.soc"));
}

static void walkers(void) {
    xmlDocPtr d = parse("<a><b k='v'>x</b><c/></a>");
    xmlNewChild(xmlDocGetRootElement(d), 0, X("added"), 0);
    xmlTextReaderPtr r = xmlReaderWalker(d);
    while (xmlTextReaderRead(r) == 1) {
        xmlNodePtr n = xmlTextReaderCurrentNode(r);
        say("  %d %s, the document's %d", xmlTextReaderNodeType(r), or_none(xmlTextReaderConstName(r)), n && n->doc == d);
    }
    xmlDocPtr other = parse("<other/>");
    say("another: %d", xmlReaderNewWalker(r, other));
    xmlTextReaderRead(r);
    text("  is", xmlTextReaderConstName(r));
    xmlFreeTextReader(r);
    xmlFreeDoc(other);
    dump("  still there", d);
    xmlFreeDoc(d);

    r = xmlReaderForDoc(X("<a><keep>x</keep><drop>y</drop><keep/></a>"), 0, 0, 0);
    say("kept by a pattern: %d", xmlTextReaderPreservePattern(r, X("keep"), 0));
    while (xmlTextReaderRead(r) == 1) {}
    d = xmlTextReaderCurrentDoc(r);
    xmlFreeTextReader(r);
    dump("  is", d);
    xmlFreeDoc(d);

    static const char kGrammar[] =
        "<element name='a' xmlns='http://relaxng.org/ns/structure/1.0'><zeroOrMore><element name='b'><empty/></element></zeroOrMore></element>";
    static const char kSchema[] = "<xs:schema xmlns:xs='http://www.w3.org/2001/XMLSchema'><xs:element name='a' type='xs:int'/></xs:schema>";
    xmlRelaxNGParserCtxtPtr p = xmlRelaxNGNewMemParserCtxt(kGrammar, sizeof kGrammar - 1);
    xmlRelaxNGPtr grammar = xmlRelaxNGParse(p);
    xmlRelaxNGFreeParserCtxt(p);
    static const char* const kDocs[] = {"<a><b/><b/></a>", "<a><b/><c/></a>"};
    for (int i = 0; i < 2; ++i) {
        r = xmlReaderForDoc(X(kDocs[i]), 0, 0, XML_PARSE_NOERROR);
        say("by a grammar: %d", xmlTextReaderRelaxNGSetSchema(r, grammar));
        while (xmlTextReaderRead(r) == 1) {}
        say("  valid %d", xmlTextReaderIsValid(r));
        xmlFreeTextReader(r);
        r = xmlReaderForDoc(X(kDocs[i]), 0, 0, 0);
        xmlRelaxNGValidCtxtPtr v = xmlRelaxNGNewValidCtxt(grammar);
        say("  by a context: %d", xmlTextReaderRelaxNGValidateCtxt(r, v, 0));
        while (xmlTextReaderRead(r) == 1) {}
        say("  valid %d", xmlTextReaderIsValid(r));
        xmlFreeTextReader(r);
        xmlRelaxNGFreeValidCtxt(v);
    }
    xmlRelaxNGFree(grammar);
    put("grammar.rng", kGrammar);
    r = xmlReaderForDoc(X("<a/>"), 0, 0, 0);
    say("by a file: %d", xmlTextReaderRelaxNGValidate(r, file("grammar.rng")));
    while (xmlTextReaderRead(r) == 1) {}
    say("  valid %d", xmlTextReaderIsValid(r));
    xmlFreeTextReader(r);
    remove(file("grammar.rng"));
    xmlSchemaParserCtxtPtr sp = xmlSchemaNewMemParserCtxt(kSchema, sizeof kSchema - 1);
    xmlSchemaPtr schema = xmlSchemaParse(sp);
    xmlSchemaFreeParserCtxt(sp);
    xmlSchemaValidCtxtPtr sv = xmlSchemaNewValidCtxt(schema);
    r = xmlReaderForDoc(X("<a>12</a>"), 0, 0, 0);
    say("by a schema: %d", xmlTextReaderSchemaValidateCtxt(r, sv, 0));
    while (xmlTextReaderRead(r) == 1) {}
    say("  valid %d", xmlTextReaderIsValid(r));
    xmlFreeTextReader(r);
    xmlSchemaFreeValidCtxt(sv);
    xmlSchemaFree(schema);
}

static void writers(void) {
    xmlDocPtr d = 0;
    xmlTextWriterPtr w = xmlNewTextWriterDoc(&d, 0);
    say("into a document: %d %d", w != 0, d != 0);
    xmlTextWriterStartDocument(w, 0, "ISO-8859-1", 0);
    xmlTextWriterStartElement(w, X("a"));
    xmlTextWriterWriteAttribute(w, X("k"), X("caf\xc3\xa9"));
    xmlTextWriterWriteElement(w, X("b"), X("one & two"));
    xmlTextWriterFlush(w);
    xmlNodePtr a = xmlDocGetRootElement(d);
    say("so far: %s, %s", a ? (const char*)a->name : "none", a && a->children ? (const char*)a->children->name : "none");
    xmlTextWriterWriteElement(w, X("c"), 0);
    xmlTextWriterEndDocument(w);
    xmlFreeTextWriter(w);
    say("  its last: %s, below the same %d", a && a->last ? (const char*)a->last->name : "none", a == xmlDocGetRootElement(d));
    dump("  is", d);

    w = xmlNewTextWriterTree(d, a, 0);
    xmlTextWriterStartElement(w, X("under"));
    xmlTextWriterWriteString(w, X("a"));
    xmlTextWriterEndElement(w);
    xmlFreeTextWriter(w);
    place("under a node", a->last);
    dump("  is", d);
    xmlFreeDoc(d);

    xmlParserCtxtPtr c = xmlCreatePushParserCtxt(0, 0, 0, 0, 0);
    w = xmlNewTextWriterPushParser(c, 0);
    xmlTextWriterStartElement(w, X("pushed"));
    xmlTextWriterWriteString(w, X("in"));
    xmlTextWriterEndElement(w);
    xmlTextWriterFlush(w);
    say("into a parser: %d", c->wellFormed);
    dump("  is", c->myDoc);
    // The parser is the writer's, and its document.
    xmlFreeTextWriter(w);
}

void catalogues(void) {
    say("== catalogs");
    catalogs_of();
    walkers();
    writers();
}
