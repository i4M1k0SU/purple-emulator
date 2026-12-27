#include "guest.h"

static const char kSchema[] =
    "<xs:schema xmlns:xs='http://www.w3.org/2001/XMLSchema'><xs:element name='a'><xs:complexType><xs:sequence>"
    "<xs:element name='n' type='xs:int' maxOccurs='2'/></xs:sequence><xs:attribute name='d' default='5'/>"
    "</xs:complexType></xs:element></xs:schema>";

static void said(void* context, const char* format, ...) {
    va_list ap;
    char line[600];
    va_start(ap, format);
    vsnprintf(line, sizeof line, format, ap);
    va_end(ap);
    text((const char*)context, line);
}
static void structured(void* context, xmlErrorPtr e) { error((const char*)context, e); }

static void validate(xmlSchemaPtr schema, const char* what, const char* s) {
    xmlDocPtr d = parse(s);
    xmlSchemaValidCtxtPtr v = xmlSchemaNewValidCtxt(schema);
    xmlSchemaSetValidErrors(v, said, said, (void*)"error");
    say("%s: %d, IsValid %d", what, xmlSchemaValidateDoc(v, d), xmlSchemaIsValid(v));
    xmlSchemaSetValidStructuredErrors(v, structured, (void*)"structured");
    say("...again: %d", xmlSchemaValidateDoc(v, d));
    say("one element: %d", xmlSchemaValidateOneElement(v, xmlDocGetRootElement(d)));
    say("options %d %d", xmlSchemaSetValidOptions(v, XML_SCHEMA_VAL_VC_I_CREATE), xmlSchemaValidCtxtGetOptions(v));
    xmlSchemaValidateDoc(v, d);
    walk("...with defaults created", xmlDocGetRootElement(d));
    xmlSchemaFreeValidCtxt(v);
    xmlFreeDoc(d);
}

static void expressions(void) {
    xmlRegexpPtr r = xmlRegexpCompile(X("[a-c]+\\d{2}"));
    say("RegexpCompile %d, determinist %d", r != 0, xmlRegexpIsDeterminist(r));
    say("RegexpExec %d %d", xmlRegexpExec(r, X("abc12")), xmlRegexpExec(r, X("abc1")));
    xmlRegFreeRegexp(r);
    say("a wrong one: %d", xmlRegexpCompile(X("[a")) == 0);
}

void schemas(void) {
    char* mine = strdup(kSchema);
    xmlSchemaParserCtxtPtr p = xmlSchemaNewMemParserCtxt(mine, (int)strlen(mine));
    xmlSchemaSetParserErrors(p, said, said, (void*)"schema error");
    xmlSchemaPtr schema = xmlSchemaParse(p);
    xmlSchemaFreeParserCtxt(p);
    free(mine);
    say("SchemaParse %d", schema != 0);
    if (schema) {
        validate(schema, "a valid document", "<a><n>1</n><n>2</n></a>");
        validate(schema, "a wrong value", "<a><n>x</n></a>");
        validate(schema, "a wrong element", "<a><m/></a>");
        xmlSchemaFree(schema);
    }
    xmlDocPtr d = parse("<xs:schema xmlns:xs='http://www.w3.org/2001/XMLSchema'><xs:element name='a' type='none'/></xs:schema>");
    p = xmlSchemaNewDocParserCtxt(d);
    xmlSchemaSetParserStructuredErrors(p, structured, (void*)"schema error");
    schema = xmlSchemaParse(p);
    say("a wrong schema: %d", schema == 0);
    if (schema) xmlSchemaFree(schema);
    xmlSchemaFreeParserCtxt(p);
    xmlFreeDoc(d);
    expressions();
}
