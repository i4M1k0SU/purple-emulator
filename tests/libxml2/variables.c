#include "guest.h"

// libxml2's globals as a program of the time has them: bound by name, as data.
// Today's headers make each a call that answers its address (and xmlFree the C
// library's free), so the names are asked for under others.
extern int indent_tree_output __asm__("_xmlIndentTreeOutput");
extern int save_no_empty_tags __asm__("_xmlSaveNoEmptyTags");
extern int keep_blanks __asm__("_xmlKeepBlanksDefaultValue");
extern int substitute_entities __asm__("_xmlSubstituteEntitiesDefaultValue");
extern int load_external_dtd __asm__("_xmlLoadExtDtdDefaultValue");
extern int check_validity __asm__("_xmlDoValidityCheckingDefaultValue");
extern int warnings __asm__("_xmlGetWarningsDefaultValue");
extern int line_numbers __asm__("_xmlLineNumbersDefaultValue");
extern int pedantic __asm__("_xmlPedanticParserDefaultValue");
extern int buffer_scheme __asm__("_xmlBufferAllocScheme");
extern int default_buffer_size __asm__("_xmlDefaultBufferSize");
extern const char* tree_indent_string __asm__("_xmlTreeIndentString");
extern const char* parser_version __asm__("_xmlParserVersion");
extern xmlError last_error __asm__("_xmlLastError");
extern xmlGenericErrorFunc generic_error __asm__("_xmlGenericError");
extern void* generic_error_context __asm__("_xmlGenericErrorContext");
extern xmlStructuredErrorFunc structured_error __asm__("_xmlStructuredError");
extern void* structured_error_context __asm__("_xmlStructuredErrorContext");
extern xmlSAXHandlerV1 default_sax_handler __asm__("_xmlDefaultSAXHandler");
extern xmlSAXHandlerV1 html_default_sax_handler __asm__("_htmlDefaultSAXHandler");
extern xmlSAXHandlerV1 docbook_default_sax_handler __asm__("_docbDefaultSAXHandler");
extern xmlRegisterNodeFunc node_made __asm__("_xmlRegisterNodeDefaultValue");
extern xmlDeregisterNodeFunc node_freed __asm__("_xmlDeregisterNodeDefaultValue");
extern int debug_entities __asm__("_xmlParserDebugEntities");
extern xmlSAXLocator default_sax_locator __asm__("_xmlDefaultSAXLocator");
extern xmlFreeFunc its_free __asm__("_xmlFree");
extern xmlMallocFunc its_malloc __asm__("_xmlMalloc");
extern xmlReallocFunc its_realloc __asm__("_xmlRealloc");
extern xmlStrdupFunc its_strdup __asm__("_xmlMemStrdup");

extern xmlSAXHandlerV1* __docbDefaultSAXHandler(void);

static void generic(void* context, const char* format, ...) {
    va_list ap;
    char line[512];
    va_start(ap, format);
    vsnprintf(line, sizeof line, format, ap);
    va_end(ap);
    text((const char*)context, line);
}
static void structured(void* context, xmlErrorPtr e) { error((const char*)context, e); }

static void formatted(const char* what, xmlDocPtr d) {
    xmlChar* s = 0;
    int n = 0;
    xmlDocDumpFormatMemory(d, &s, &n, 1);
    bytes(what, s, n);
    its_free(s);
}

static int g_nodes;
static void one_more(xmlNodePtr n) { ++g_nodes; }
static void one_less(xmlNodePtr n) { --g_nodes; }
static void told_of_nodes(void) {
    say("nobody is told of nodes: %d %d", node_made == 0, node_freed == 0);
    node_made = one_more;
    node_freed = one_less;
    xmlDocPtr d = parse("<a><b/>text</a>");
    say("told of %d", g_nodes);
    xmlFreeDoc(d);
    say("  and of all of them again: %d", g_nodes);
    node_made = 0;
    node_freed = 0;
    xmlFreeDoc(parse("<a/>"));
    say("  no more: %d", g_nodes);
}

static void allocators(void) {
    char* s = its_malloc(8);
    strcpy(s, "malloc");
    s = its_realloc(s, 64);
    strcat(s, ", realloc");
    text("xmlMalloc", s);
    char* t = its_strdup(s);
    its_free(s);
    text("xmlMemStrdup", t);
    its_free(t);
    xmlDocPtr d = parse("<a x='1'>t</a>");
    xmlChar* v = xmlGetProp(xmlDocGetRootElement(d), X("x"));
    text("freed by the variable", v);
    its_free(v);
    // What the program allocated and libxml2 frees with the document.
    xmlNodePtr n = xmlDocGetRootElement(d)->children;
    its_free(n->content);
    n->content = (xmlChar*)its_strdup("put there by hand");
    dump("...", d);
    xmlFreeDoc(d);
}

void era_variables(void) {
    text("xmlParserVersion begins with a digit", parser_version && *parser_version >= '0' && *parser_version <= '9' ? "yes" : "no");
    xmlDocPtr d = parse("<a><b/><c><d>x</d></c></a>");
    formatted("as they start", d);
    indent_tree_output = 0;
    say("xmlIndentTreeOutput 0: the function's is the same %d", xmlIndentTreeOutput);
    formatted("...", d);
    indent_tree_output = 1;
    tree_indent_string = "....";
    formatted("xmlTreeIndentString", d);
    tree_indent_string = "  ";
    save_no_empty_tags = 1;
    formatted("xmlSaveNoEmptyTags 1", d);
    save_no_empty_tags = 0;
    xmlFreeDoc(d);
    keep_blanks = 0;
    d = xmlParseDoc(X("<a> <b/> </a>"));
    walk("xmlKeepBlanksDefaultValue 0", d);
    xmlFreeDoc(d);
    keep_blanks = 1;
    // The functions set the same variables, and answer what was there.
    say("xmlKeepBlanksDefault(0) was %d, now %d", xmlKeepBlanksDefault(0), keep_blanks);
    say("xmlKeepBlanksDefault(1) was %d, now %d", xmlKeepBlanksDefault(1), keep_blanks);
    say("xmlSubstituteEntitiesDefault(1) was %d, now %d", xmlSubstituteEntitiesDefault(1), substitute_entities);
    d = xmlParseDoc(X("<!DOCTYPE a [<!ENTITY e 'v'>]><a>&e;</a>"));
    walk("...", xmlDocGetRootElement(d));
    xmlFreeDoc(d);
    substitute_entities = 0;
    say("xmlLoadExtDtdDefaultValue %d", load_external_dtd);
    generic_error = generic;
    generic_error_context = (void*)"xmlGenericError";
    say("a broken document %d", xmlParseDoc(X("<a")) == 0);
    xmlSetGenericErrorFunc(0, 0);
    say("xmlSetGenericErrorFunc(0, 0) puts another in the variable: %d", generic_error != generic && generic_error != 0);
    structured_error = structured;
    structured_error_context = (void*)"xmlStructuredError";
    say("a broken document %d", xmlParseDoc(X("<a>\n</b>")) == 0);
    structured_error = 0;
    structured_error_context = 0;
    error("xmlLastError", &last_error);
    // As a program clears it by hand.
    memset(&last_error, 0, sizeof last_error);
    error("...cleared by hand", xmlGetLastError());
    say("xmlDefaultSAXHandler: startElement %d, characters is xmlSAX2Characters %d, initialized %u", default_sax_handler.startElement != 0,
        default_sax_handler.characters == xmlSAX2Characters, default_sax_handler.initialized);
    say("htmlDefaultSAXHandler: cdataBlock is xmlSAX2CDataBlock %d, initialized %u",
        html_default_sax_handler.cdataBlock == xmlSAX2CDataBlock, html_default_sax_handler.initialized);
    say("xmlDefaultSAXLocator: getLineNumber %d", default_sax_locator.getLineNumber != 0);
    // The calls today's headers make of the rest of them.
    const char* const version = *__xmlParserVersion();
    say("__xmlParserVersion: the same %d", version == parser_version);
    say("__xmlParserDebugEntities %d: the same %d", debug_entities, __xmlParserDebugEntities() == &debug_entities);
    say("__xmlDefaultSAXLocator: the same %d", __xmlDefaultSAXLocator() == &default_sax_locator);
    say("__htmlDefaultSAXHandler: the same %d", __htmlDefaultSAXHandler() == &html_default_sax_handler);
    say("__docbDefaultSAXHandler: the same %d", __docbDefaultSAXHandler() == &docbook_default_sax_handler);
    *__xmlStructuredError() = structured;
    *__xmlStructuredErrorContext() = (void*)"through the calls";
    say("a broken document %d, the variable is the same %d", xmlParseDoc(X("<a")) == 0, structured_error == structured);
    xmlSetStructuredErrorFunc(0, 0);
    say("...and xmlSetStructuredErrorFunc's %d", structured_error == 0);
    say("the numbers: %d %d %d %d %d, %d", check_validity, warnings, line_numbers, pedantic, buffer_scheme, default_buffer_size);
    told_of_nodes();
    allocators();
}
