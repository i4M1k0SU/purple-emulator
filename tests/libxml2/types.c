#include "guest.h"

#include <libxml/relaxng.h>
#include <libxml/schematron.h>

// RELAX NG, Schematron, what XML Schema has beside reading a document whole,
// and its types, values and facets by themselves.

static void complain(void* context, const char* format, ...) {
    char s[512];
    va_list ap;
    va_start(ap, format);
    vsnprintf(s, sizeof s, format, ap);
    va_end(ap);
    text((const char*)context, s);
}
static void warn(void* context, const char* format, ...) { text("a warning for", context); }
static void structured(void* context, xmlErrorPtr e) { error((const char*)context, e); }

static void shown_file(const char* what, const char* path) {
    char s[4096];
    FILE* f = fopen(path, "r");
    const size_t n = f ? fread(s, 1, sizeof s - 1, f) : 0;
    if (f) fclose(f);
    s[n] = 0;
    text(what, s);
    remove(path);
}

// ---- RELAX NG

static const char kGrammar[] =
    "<element name='book' xmlns='http://relaxng.org/ns/structure/1.0' datatypeLibrary='http://www.w3.org/2001/XMLSchema-datatypes'>"
    "<oneOrMore><element name='page'><attribute name='n'><data type='positiveInteger'/></attribute><text/></element></oneOrMore>"
    "<optional><element name='end'><empty/></element></optional></element>";

static void relax(void) {
    say("types: %d", xmlRelaxNGInitTypes());
    xmlRelaxNGParserCtxtPtr p = xmlRelaxNGNewMemParserCtxt(kGrammar, sizeof kGrammar - 1);
    xmlRelaxNGValidityErrorFunc e = 0;
    xmlRelaxNGValidityWarningFunc w = 0;
    void* context = 0;
    xmlRelaxNGSetParserErrors(p, complain, warn, "the grammar");
    say("the errors' functions: %d %d %d %s", xmlRelaxNGGetParserErrors(p, &e, &w, &context), e == complain, w == warn, (char*)context);
    say("  of nothing: %d", xmlRelaxNGGetParserErrors(0, &e, &w, &context));
    say("a flag: %d, one there is not: %d", xmlRelaxParserSetFlag(p, XML_RELAXNGP_CRNG), xmlRelaxParserSetFlag(p, 64));
    xmlRelaxNGPtr s = xmlRelaxNGParse(p);
    say("a grammar: %d", s != 0);
    xmlRelaxNGFreeParserCtxt(p);
    FILE* f = fopen(file("grammar"), "w");
    xmlRelaxNGDumpTree(f, s);
    fclose(f);
    shown_file("  its tree", file("grammar"));
    f = fopen(file("grammar"), "w");
    xmlRelaxNGDump(f, s);
    fclose(f);
    shown_file("  its patterns", file("grammar"));

    xmlRelaxNGValidCtxtPtr v = xmlRelaxNGNewValidCtxt(s);
    e = 0;
    xmlRelaxNGSetValidErrors(v, complain, warn, "the document");
    say("the errors' functions: %d %d %d %s", xmlRelaxNGGetValidErrors(v, &e, &w, &context), e == complain, w == warn, (char*)context);
    static const char* const kBooks[] = {"<book><page n='1'>a</page><page n='2'/><end/></book>", "<book/>",
                                         "<book><page n='-1'>a</page></book>", "<book><page>a</page><end>x</end></book>"};
    for (int i = 0; i < 4; ++i) {
        xmlDocPtr d = parse(kBooks[i]);
        say("book %d: %d", i, xmlRelaxNGValidateDoc(v, d));
        xmlFreeDoc(d);
    }
    say("no document: %d", xmlRelaxNGValidateDoc(v, 0));
    xmlRelaxNGFreeValidCtxt(v);

    // An element at a time, as a program that reads on would.
    v = xmlRelaxNGNewValidCtxt(s);
    xmlRelaxNGSetValidStructuredErrors(v, structured, "an element at a time");
    xmlDocPtr d = parse(kBooks[0]);
    xmlNodePtr book = xmlDocGetRootElement(d), page = book->children;
    say("push: %d", xmlRelaxNGValidatePushElement(v, d, book));
    say("  a page: %d", xmlRelaxNGValidatePushElement(v, d, page));
    say("  its text: %d", xmlRelaxNGValidatePushCData(v, X("a"), 1));
    say("  over: %d", xmlRelaxNGValidatePopElement(v, d, page));
    say("  another: %d", xmlRelaxNGValidatePushElement(v, d, page->next));
    say("  over: %d", xmlRelaxNGValidatePopElement(v, d, page->next));
    say("  the end: %d", xmlRelaxNGValidatePushElement(v, d, book->last));
    say("  over: %d", xmlRelaxNGValidatePopElement(v, d, book->last));
    say("  all of it: %d", xmlRelaxNGValidatePopElement(v, d, book));
    xmlRelaxNGFreeValidCtxt(v);
    v = xmlRelaxNGNewValidCtxt(s);
    say("in full: %d", xmlRelaxNGValidateFullElement(v, d, book));
    xmlRelaxNGFreeValidCtxt(v);
    xmlFreeDoc(d);
    xmlRelaxNGFree(s);

    // From a document, from a file, and what is none.
    d = parse(kGrammar);
    p = xmlRelaxNGNewDocParserCtxt(d);
    xmlFreeDoc(d);
    s = xmlRelaxNGParse(p);
    say("of a document that is gone: %d", s != 0);
    xmlRelaxNGFree(s);
    xmlRelaxNGFreeParserCtxt(p);
    f = fopen(file("grammar.rng"), "w");
    fputs(kGrammar, f);
    fclose(f);
    p = xmlRelaxNGNewParserCtxt(file("grammar.rng"));
    s = xmlRelaxNGParse(p);
    say("of a file: %d", s != 0);
    xmlRelaxNGFree(s);
    xmlRelaxNGFreeParserCtxt(p);
    remove(file("grammar.rng"));
    p = xmlRelaxNGNewMemParserCtxt("<element xmlns='http://relaxng.org/ns/structure/1.0'/>", 54);
    xmlRelaxNGSetParserStructuredErrors(p, structured, "a wrong one");
    s = xmlRelaxNGParse(p);
    say("a wrong one: %d", s != 0);
    xmlRelaxNGFreeParserCtxt(p);
    xmlRelaxNGCleanupTypes();
}

// ---- Schematron

static const char kRules[] =
    "<schema xmlns='http://www.ascc.net/xml/schematron'><pattern name='pages'>"
    "<rule context='book'><assert test='page'>a book has a page</assert><report test='count(page) > 2'>a long book</report></rule>"
    "<rule context='page'><assert test='@n'>a page has a number</assert></rule></pattern></schema>";

static void rules(void) {
    xmlSchematronParserCtxtPtr p = xmlSchematronNewMemParserCtxt(kRules, sizeof kRules - 1);
    xmlSchematronPtr s = xmlSchematronParse(p);
    say("rules: %d", s != 0);
    xmlSchematronFreeParserCtxt(p);
    static const char* const kBooks[] = {"<book><page n='1'/></book>", "<book/>", "<book><page/></book>",
                                         "<book><page n='1'/><page n='1'/><page n='1'/></book>"};
    for (int i = 0; i < 4; ++i) {
        xmlSchematronValidCtxtPtr v = xmlSchematronNewValidCtxt(s, XML_SCHEMATRON_OUT_ERROR);
        xmlSchematronSetValidStructuredErrors(v, structured, "a rule");
        xmlDocPtr d = parse(kBooks[i]);
        say("book %d: %d", i, xmlSchematronValidateDoc(v, d));
        xmlSchematronFreeValidCtxt(v);
        xmlFreeDoc(d);
    }
    xmlSchematronFree(s);
    xmlDocPtr d = parse(kRules);
    p = xmlSchematronNewDocParserCtxt(d);
    s = xmlSchematronParse(p);
    say("rules of a document: %d", s != 0);
    xmlSchematronFreeParserCtxt(p);
    xmlSchematronFree(s);
    dump("  which is as it was", d);
    xmlFreeDoc(d);
    FILE* f = fopen(file("rules.sct"), "w");
    fputs(kRules, f);
    fclose(f);
    p = xmlSchematronNewParserCtxt(file("rules.sct"));
    s = xmlSchematronParse(p);
    say("rules of a file: %d", s != 0);
    xmlSchematronFreeParserCtxt(p);
    xmlSchematronFree(s);
    remove(file("rules.sct"));
}

// ---- a schema and a program's own handlers

static const char kSchema[] =
    "<xs:schema xmlns:xs='http://www.w3.org/2001/XMLSchema'><xs:element name='a'><xs:complexType mixed='true'><xs:sequence>"
    "<xs:element name='n' type='xs:int' maxOccurs='2'/></xs:sequence><xs:attribute name='k' type='xs:NCName'/></xs:complexType>"
    "</xs:element></xs:schema>";

static void on_start(void* context, const xmlChar* name, const xmlChar* prefix, const xmlChar* uri, int n, const xmlChar** spaces,
                     int m, int defaulted, const xmlChar** attributes) {
    say("%s: <%s> %d %d", (const char*)context, name, n, m);
    for (int i = 0; i < m; ++i)
        say("  %s=%.*s", attributes[5 * i], (int)(attributes[5 * i + 4] - attributes[5 * i + 3]), attributes[5 * i + 3]);
}
static void on_end(void* context, const xmlChar* name, const xmlChar* prefix, const xmlChar* uri) {
    say("%s: </%s>", (const char*)context, name);
}
static void on_text(void* context, const xmlChar* s, int n) { say("%s: \"%.*s\"", (const char*)context, n, s); }
static void on_comment(void* context, const xmlChar* s) { say("%s: a comment, %s", (const char*)context, s); }
static void on_document(void* context) { say("%s: the document", (const char*)context); }

static int where(void* context, const char** name, unsigned long* line) {
    ++*(int*)context;
    if (name) *name = "a name of the program's";
    if (line) *line = 77;
    return 0;
}
static void plugged(void) {
    xmlSchemaParserCtxtPtr p = xmlSchemaNewMemParserCtxt(kSchema, sizeof kSchema - 1);
    xmlSchemaValidityErrorFunc e = 0;
    xmlSchemaValidityWarningFunc w = 0;
    void* context = 0;
    xmlSchemaSetParserErrors(p, complain, warn, "the schema");
    say("the errors' functions: %d %d %d %s", xmlSchemaGetParserErrors(p, &e, &w, &context), e == complain, w == warn, (char*)context);
    xmlSchemaPtr s = xmlSchemaParse(p);
    xmlSchemaFreeParserCtxt(p);
    static const char* const kDocs[] = {"<a k='x'>t<!--c--><n>1</n></a>", "<a k='1 2'><n>one</n><n>2</n><n>3</n></a>"};
    for (int i = 0; i < 4; ++i) {
        xmlSchemaValidCtxtPtr v = xmlSchemaNewValidCtxt(s);
        xmlSchemaSetValidErrors(v, complain, warn, "the document");
        if (!i) say("the errors' functions: %d %d %d %s", xmlSchemaGetValidErrors(v, &e, &w, &context), e == complain, w == warn, (char*)context);
        say("its parser: %d", xmlSchemaValidCtxtGetParserCtxt(v) == 0);
        xmlSAXHandler own;
        memset(&own, 0, sizeof own);
        own.initialized = XML_SAX2_MAGIC;
        own.startElementNs = on_start;
        own.endElementNs = on_end;
        own.characters = on_text;
        own.ignorableWhitespace = on_text;
        own.comment = on_comment;
        own.startDocument = on_document;
        xmlSAXHandlerPtr sax = i < 2 ? &own : 0;
        void* data = i < 2 ? "mine" : 0;
        xmlSchemaSAXPlugPtr plug = xmlSchemaSAXPlug(v, &sax, &data);
        say("plugged %d: %d %d", i, plug != 0, sax != &own);
        say("  has %d %d %d %d", sax->startElementNs != 0, sax->comment != 0, sax->processingInstruction != 0, sax->startElement != 0);
        const char* source = kDocs[i % 2];
        xmlParserCtxtPtr c = xmlCreatePushParserCtxt(sax, data, 0, 0, 0);
        for (const char* at = source; *at; ++at) xmlParseChunk(c, at, 1, 0);
        xmlParseChunk(c, 0, 0, 1);
        say("  well formed %d", c->wellFormed);
        xmlFreeParserCtxt(c);
        say("  unplugged %d, and as it was: %d %d", xmlSchemaSAXUnplug(plug), sax == (i < 2 ? &own : 0), i >= 2 || !strcmp(data, "mine"));
        say("  valid %d", xmlSchemaIsValid(v));
        xmlSchemaFreeValidCtxt(v);
    }
    say("no plug: %d", xmlSchemaSAXUnplug(0));

    // The same with a parser of the schema's own, over an input.
    for (int i = 0; i < 4; ++i) {
        xmlSchemaValidCtxtPtr v = xmlSchemaNewValidCtxt(s);
        xmlSchemaSetValidErrors(v, complain, warn, "of a stream");
        xmlSAXHandler own;
        memset(&own, 0, sizeof own);
        own.initialized = XML_SAX2_MAGIC;
        own.startElementNs = on_start;
        own.endElementNs = on_end;
        own.characters = on_text;
        own.comment = on_comment;
        const char* source = kDocs[i % 2];
        xmlParserInputBufferPtr in = xmlParserInputBufferCreateMem(source, (int)strlen(source), XML_CHAR_ENCODING_NONE);
        say("a stream %d: %d", i, xmlSchemaValidateStream(v, in, XML_CHAR_ENCODING_NONE, i < 2 ? &own : 0, i < 2 ? "theirs" : 0));
        say("  valid %d", xmlSchemaIsValid(v));
        xmlSchemaFreeValidCtxt(v);
    }
    say("no stream: %d", xmlSchemaValidateStream(0, 0, XML_CHAR_ENCODING_NONE, 0, 0));
    xmlSchemaValidCtxtPtr v = xmlSchemaNewValidCtxt(s);
    int asked = 0;
    xmlSchemaSetValidStructuredErrors(v, structured, "located");
    xmlSchemaValidateSetLocator(v, where, &asked);
    xmlDocPtr d = parse(kDocs[1]);
    say("located: %d", xmlSchemaValidateDoc(v, d) > 0);
    xmlFreeDoc(d);
    xmlSchemaFreeValidCtxt(v);
    xmlSchemaFree(s);
}

// ---- types and values

static void a_type(const char* what, xmlSchemaTypePtr t) {
    if (!t) {
        say("%s: none", what);
        return;
    }
    say("%s: %s of %s, kind %d, built in %d, content %d, flags %#x, on %s", what, t->name, t->targetNamespace, t->type, t->builtInType,
        t->contentType, t->flags, t->baseType ? (const char*)t->baseType->name : "nothing");
}
static void a_value(const char* what, int rc, xmlSchemaValPtr v) {
    const xmlChar* s = 0;
    say("%s: %d, %d", what, rc, v ? (int)xmlSchemaGetValType(v) : -1);
    if (!v) return;
    say("  written out: %d", xmlSchemaGetCanonValue(v, &s));
    owned("  as", (xmlChar*)s);
}
static void types_of(void) {
    static const char kXs[] = "http://www.w3.org/2001/XMLSchema";
    xmlSchemaInitTypes();
    a_type("by a name", xmlSchemaGetPredefinedType(X("int"), X(kXs)));
    a_type("none", xmlSchemaGetPredefinedType(X("nothing"), X(kXs)));
    for (int i = 0; i <= 46; ++i) a_type("by a number", xmlSchemaGetBuiltInType(i));
    xmlSchemaTypePtr list = xmlSchemaGetBuiltInType(XML_SCHEMAS_IDREFS);
    a_type("what a list is of", xmlSchemaGetBuiltInListSimpleTypeItemType(list));
    say("  the same type: %d", xmlSchemaGetBuiltInListSimpleTypeItemType(list) == xmlSchemaGetBuiltInType(XML_SCHEMAS_IDREF));
    xmlSchemaTypePtr number = xmlSchemaGetBuiltInType(XML_SCHEMAS_INT);
    say("facets: %d %d", xmlSchemaIsBuiltInTypeFacet(number, XML_SCHEMA_FACET_MAXINCLUSIVE), xmlSchemaIsBuiltInTypeFacet(number, XML_SCHEMA_FACET_LENGTH));
    xmlSchemaFreeType(0);
    xmlSchemaFreeWildcard(0);

    static const struct { int type; const char* text; } kValues[] = {
        {XML_SCHEMAS_INT, " 0042 "}, {XML_SCHEMAS_INT, "4x"}, {XML_SCHEMAS_DECIMAL, "-01.500"}, {XML_SCHEMAS_DOUBLE, "1.5e3"},
        {XML_SCHEMAS_BOOLEAN, "1"}, {XML_SCHEMAS_DATETIME, "2012-02-29T24:00:00Z"}, {XML_SCHEMAS_DATE, "2011-02-29"},
        {XML_SCHEMAS_DURATION, "P1Y2M3DT4H"}, {XML_SCHEMAS_HEXBINARY, "0aFf"}, {XML_SCHEMAS_BASE64BINARY, "aGk="},
        {XML_SCHEMAS_NMTOKENS, "a  b c"}, {XML_SCHEMAS_TOKEN, "a token"}, {XML_SCHEMAS_STRING, " s "}, {XML_SCHEMAS_GYEARMONTH, "1999-12"},
    };
    xmlSchemaValPtr values[14] = {0};
    for (int i = 0; i < 14; ++i)
        a_value(kValues[i].text, xmlSchemaValidatePredefinedType(xmlSchemaGetBuiltInType(kValues[i].type), X(kValues[i].text), &values[i]), values[i]);
    say("without a value: %d", xmlSchemaValidatePredefinedType(number, X("1"), 0));
    say("true is %d", xmlSchemaValueGetAsBoolean(values[4]));
    text("  and not a string", xmlSchemaValueGetAsString(values[4]));
    // A list's values are one after another.
    int n = 0;
    for (xmlSchemaValPtr v = values[10]; v; v = xmlSchemaValueGetNext(v)) say("  %d is %s", n++, xmlSchemaValueGetAsString(v));
    say("  the second is the second: %d", values[10] && xmlSchemaValueGetNext(values[10]) == xmlSchemaValueGetNext(values[10]));

    xmlSchemaValPtr a = xmlSchemaNewStringValue(XML_SCHEMAS_STRING, xmlStrdup(X("a  b"))), b = xmlSchemaCopyValue(a);
    say("a string %d and its copy: %d", a != 0, xmlSchemaCompareValues(a, b));
    text("  is", xmlSchemaValueGetAsString(b));
    xmlSchemaValPtr other = xmlSchemaNewStringValue(XML_SCHEMAS_STRING, xmlStrdup(X(" a b ")));
    say("  another: %d, collapsed %d", xmlSchemaCompareValues(a, other),
        xmlSchemaCompareValuesWhtsp(a, XML_SCHEMA_WHITESPACE_COLLAPSE, other, XML_SCHEMA_WHITESPACE_COLLAPSE));
    const xmlChar* s = 0;
    say("  written out: %d", xmlSchemaGetCanonValueWhtsp(a, &s, XML_SCHEMA_WHITESPACE_COLLAPSE));
    owned("  as", (xmlChar*)s);
    say("one after another: %d %d", xmlSchemaValueAppend(a, other), xmlSchemaValueGetNext(a) == other);
    xmlSchemaFreeValue(a);
    xmlSchemaFreeValue(b);
    say("no string: %d", xmlSchemaNewStringValue(XML_SCHEMAS_INT, 0) == 0);
    a = xmlSchemaNewQNameValue(xmlStrdup(X("urn:q")), xmlStrdup(X("local")));
    a_value("a name", 0, a);
    b = xmlSchemaNewNOTATIONValue(xmlStrdup(X("gif")), xmlStrdup(X("urn:n")));
    a_value("a notation", 0, b);
    xmlSchemaFreeValue(a);
    xmlSchemaFreeValue(b);
    a = xmlSchemaNewStringValue(XML_SCHEMAS_STRING, xmlStrdup(X("left")));
    xmlSchemaFreeValue(a);
    owned("collapsed", xmlSchemaCollapseString(X("  a \n b  ")));
    owned("nothing to collapse", xmlSchemaCollapseString(X("a b")));
    owned("spaces", xmlSchemaWhiteSpaceReplace(X("a\tb\nc")));

    // By a node, whose namespaces a name is read with, and whose ID it can be.
    xmlDocPtr d = parse("<q:r xmlns:q='urn:q' name='one'/>");
    xmlNodePtr r = xmlDocGetRootElement(d);
    xmlSchemaValPtr v = 0;
    a_value("a name in a document", xmlSchemaValPredefTypeNode(xmlSchemaGetBuiltInType(XML_SCHEMAS_QNAME), X("q:x"), &v, r), v);
    xmlSchemaFreeValue(v);
    v = 0;
    a_value("  of no prefix there is", xmlSchemaValPredefTypeNode(xmlSchemaGetBuiltInType(XML_SCHEMAS_QNAME), X("z:x"), &v, r), v);
    say("an ID: %d", xmlSchemaValPredefTypeNodeNoNorm(xmlSchemaGetBuiltInType(XML_SCHEMAS_ID), X("one"), 0, (xmlNodePtr)r->properties));
    place("  is", xmlGetID(d, X("one")));
    say("  of type %d", r->properties->atype);
    say("  twice: %d", xmlSchemaValPredefTypeNode(xmlSchemaGetBuiltInType(XML_SCHEMAS_ID), X("one"), 0, (xmlNodePtr)r->properties));
    xmlFreeDoc(d);

    // ---- facets
    xmlSchemaFacetPtr f = xmlSchemaNewFacet();
    say("a facet: %d %d %d", f->type, f->value == 0, f->val == 0);
    f->type = XML_SCHEMA_FACET_MAXINCLUSIVE;
    f->value = X("50");
    say("  checked: %d", xmlSchemaCheckFacet(f, number, 0, X("a facet")));
    a_value("  has a value", 0, f->val);
    say("  42: %d", xmlSchemaValidateFacet(number, f, X("42"), values[0]));
    f->value = X("7");
    xmlSchemaFreeFacet(f);
    f = xmlSchemaNewFacet();
    f->type = XML_SCHEMA_FACET_MAXLENGTH;
    f->value = X("3");
    xmlSchemaTypePtr string = xmlSchemaGetBuiltInType(XML_SCHEMAS_STRING);
    say("a length: %d, %lu", xmlSchemaCheckFacet(f, string, 0, 0), xmlSchemaGetFacetValueAsULong(f));
    unsigned long length = 0;
    int rc = xmlSchemaValidateLengthFacet(string, f, X("four"), 0, &length);
    say("  four: %d, %lu", rc, length);
    rc = xmlSchemaValidateLengthFacetWhtsp(f, XML_SCHEMAS_STRING, X(" a  "), 0, &length, XML_SCHEMA_WHITESPACE_COLLAPSE);
    say("  collapsed: %d, %lu", rc, length);
    say("  by the other: %d", xmlSchemaValidateFacetWhtsp(f, XML_SCHEMA_WHITESPACE_PRESERVE, XML_SCHEMAS_STRING, X("abcd"), 0, XML_SCHEMA_WHITESPACE_PRESERVE));
    rc = xmlSchemaValidateListSimpleTypeFacet(f, X("a b c d"), 4, &length);
    say("  of a list: %d, %lu", rc, length);
    xmlSchemaFreeFacet(f);
    f = xmlSchemaNewFacet();
    f->type = XML_SCHEMA_FACET_WHITESPACE;
    f->value = X("collapse");
    say("spaces: %d, %d", xmlSchemaCheckFacet(f, string, 0, 0), f->whitespace);
    xmlSchemaFreeFacet(f);
    f = xmlSchemaNewFacet();
    f->type = XML_SCHEMA_FACET_PATTERN;
    f->value = X("[a-c]+");
    say("a pattern: %d %d", xmlSchemaCheckFacet(f, string, 0, 0), f->regexp != 0);
    say("  %d %d", xmlSchemaValidateFacet(string, f, X("abc"), 0), xmlSchemaValidateFacet(string, f, X("abd"), 0));
    xmlSchemaFreeFacet(f);
    for (int i = 0; i < 14; ++i)
        if (values[i]) xmlSchemaFreeValue(values[i]);
}

void types(void) {
    say("== types");
    relax();
    rules();
    plugged();
    types_of();
}
