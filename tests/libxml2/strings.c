#include "guest.h"

static void compares(const char* a, const char* b) {
    say("%s ~ %s: strcmp %d strncmp %d strcasecmp %d strncasecmp %d equal %d qequal %d", a ? a : "null", b ? b : "null",
        xmlStrcmp(X(a), X(b)) > 0 ? 1 : xmlStrcmp(X(a), X(b)) < 0 ? -1 : 0,
        xmlStrncmp(X(a), X(b), 2) > 0 ? 1 : xmlStrncmp(X(a), X(b), 2) < 0 ? -1 : 0,
        xmlStrcasecmp(X(a), X(b)) > 0 ? 1 : xmlStrcasecmp(X(a), X(b)) < 0 ? -1 : 0,
        xmlStrncasecmp(X(a), X(b), 2) > 0 ? 1 : xmlStrncasecmp(X(a), X(b), 2) < 0 ? -1 : 0, xmlStrEqual(X(a), X(b)),
        xmlStrQEqual(X("p"), X(a), X(b)));
}

static void encodings(void) {
    static const char* const kNames[] = {"UTF-8", "utf-16", "ISO-8859-1", "SHIFT_JIS", "Shift-JIS", "EUC-JP", "ascii", "nonsense", ""};
    for (unsigned i = 0; i < sizeof kNames / sizeof kNames[0]; ++i) {
        const xmlCharEncoding e = xmlParseCharEncoding(kNames[i]);
        xmlCharEncodingHandlerPtr h = xmlFindCharEncodingHandler(kNames[i]);
        say("encoding %s: %d %s, handler %s", kNames[i], e, xmlGetCharEncodingName(e) ? xmlGetCharEncodingName(e) : "null",
            h ? h->name : "null");
        if (h) xmlCharEncCloseFunc(h);
    }
    xmlCharEncodingHandlerPtr h = xmlGetCharEncodingHandler(XML_CHAR_ENCODING_8859_1);
    say("handler for 10: %s", h ? h->name : "null");
    static const unsigned char kStarts[][4] = {{0xFE, 0xFF, 0, 0x3C}, {0xFF, 0xFE, 0x3C, 0}, {0xEF, 0xBB, 0xBF, 0x3C},
                                               {0x3C, 0x3F, 0x78, 0x6D}, {0x3C, 0, 0x3F, 0}, {0, 0, 0, 0x3C}};
    for (unsigned i = 0; i < sizeof kStarts / sizeof kStarts[0]; ++i)
        say("detected: %d", xmlDetectCharEncoding(kStarts[i], 4));
    unsigned char out[16];
    int n = sizeof out, in = 5;
    int rc = isolat1ToUTF8(out, &n, (const unsigned char*)"caf\xe9!", &in);
    say("isolat1ToUTF8: %d", rc < 0 ? -1 : 0);
    bytes("  out", out, n);
    int back = sizeof out, m = n;
    unsigned char latin[16];
    rc = UTF8Toisolat1(latin, &back, out, &m);
    say("UTF8Toisolat1: %d, %d, %d, %x", rc < 0 ? -1 : 0, back, m, latin[3]);
}

static void addresses(void) {
    owned("BuildURI", xmlBuildURI(X("../c?d=e"), X("http://example.com/a/b/x.xml")));
    owned("BuildURI of an absolute one", xmlBuildURI(X("ftp://example.net/z"), X("http://example.com/")));
    owned("BuildURI of nothing", xmlBuildURI(0, X("http://example.com/")));
    owned("BuildRelativeURI", xmlBuildRelativeURI(X("http://example.com/a/c/d.xml"), X("http://example.com/a/b/x.xml")));
    owned("URIEscapeStr", xmlURIEscapeStr(X("a b/\xe4\xb8\x80&c"), X("/")));
    owned("URIEscape", xmlURIEscape(X("http://example.com/a b?c=d e")));
    char* s = xmlURIUnescapeString("a%20b%2Fc%zz", 0, 0);
    text("URIUnescapeString", s);
    if (s) xmlFree(s);
    char into[32];
    text("  into a target, of five", xmlURIUnescapeString("a%20bc", 5, into));
    owned("CanonicPath", xmlCanonicPath(X("/tmp/a b.xml")));
    owned("PathToURI", xmlPathToURI(X("/tmp/a.xml")));
}

static void variables(void) {
    say("defaults: indent %d blanks %d entities %d lines %d dtd %d pedantic %d valid %d warnings %d empty %d", xmlIndentTreeOutput,
        xmlKeepBlanksDefaultValue, xmlSubstituteEntitiesDefaultValue, xmlLineNumbersDefaultValue, xmlLoadExtDtdDefaultValue,
        xmlPedanticParserDefaultValue, xmlDoValidityCheckingDefaultValue, xmlGetWarningsDefaultValue, xmlSaveNoEmptyTags);
    say("KeepBlanksDefault %d, now %d, back %d", xmlKeepBlanksDefault(0), xmlKeepBlanksDefaultValue, xmlKeepBlanksDefault(1));
    say("LineNumbersDefault %d %d", xmlLineNumbersDefault(1), xmlLineNumbersDefault(1));
    say("SubstituteEntitiesDefault %d %d", xmlSubstituteEntitiesDefault(1), xmlSubstituteEntitiesDefault(0));
    say("PedanticParserDefault %d %d", xmlPedanticParserDefault(1), xmlPedanticParserDefault(0));
    text("xmlTreeIndentString", xmlTreeIndentString);
    say("xmlDefaultBufferSize %d, scheme %d", xmlDefaultBufferSize, xmlBufferAllocScheme);
    say("the numbers: %d %d %d", xmlXPathIsNaN(xmlXPathNAN), xmlXPathIsInf(xmlXPathPINF), xmlXPathIsInf(xmlXPathNINF));
    say("features: tree %d writer %d nonsense %d", xmlHasFeature(XML_WITH_TREE), xmlHasFeature(XML_WITH_WRITER), xmlHasFeature(999));
    // The names a text node is compared with, by address.
    xmlDocPtr d = parse("<a>b<!--c--></a>");
    xmlNodePtr t = xmlDocGetRootElement(d)->children;
    say("a text's name is xmlStringText: %d, a comment's xmlStringComment: %d", t->name == xmlStringText,
        t->next->name == xmlStringComment);
    // One that the caller wants written out as it is.
    t->name = xmlStringTextNoenc;
    xmlNodeSetContent(t, X("1 &lt; 2 & 3"));
    dump("a text named xmlStringTextNoenc", d);
    t->name = xmlStringText;
    dump("...and by its own name again", d);
    xmlFreeDoc(d);
}

static void dictionaries(void) {
    xmlDictPtr dict = xmlDictCreate();
    const xmlChar* a = xmlDictLookup(dict, X("one"), -1);
    const xmlChar* b = xmlDictLookup(dict, X("one more"), 3);
    text("DictLookup", a);
    say("the same string is the same address: %d, size %d, owns %d and not %d", a == b, xmlDictSize(dict), xmlDictOwns(dict, a),
        xmlDictOwns(dict, X("one")));
    say("reference %d", xmlDictReference(dict));
    xmlDictFree(dict);
    say("still there: %d", xmlDictSize(dict));
    xmlDictFree(dict);
}

void strings(void) {
    xmlInitParser();
    LIBXML_TEST_VERSION
    compares("abc", "abc");
    compares("abc", "abd");
    compares("ABD", "abc");
    compares("ab", "abc");
    compares(0, "abc");
    compares("", 0);
    compares(0, 0);
    say("strlen %d %d", xmlStrlen(X("four")), xmlStrlen(0));
    owned("Strdup", xmlStrdup(X("copy")));
    owned("Strdup of null", xmlStrdup(0));
    owned("Strndup", xmlStrndup(X("copying"), 4));
    owned("Strndup of more than there is", xmlStrndup(X("ab"), 9));
    owned("CharStrdup", xmlCharStrdup("chars"));
    owned("CharStrndup", xmlCharStrndup("chars", 2));
    owned("Strsub", xmlStrsub(X("substring"), 3, 4));
    owned("Strsub past the end", xmlStrsub(X("ab"), 5, 1));
    owned("Strsub of UTF-8 counts bytes", xmlStrsub(X("\xe4\xb8\x80\xe3\x81\x82"), 3, 3));
    text("Strchr", xmlStrchr(X("a=b"), '='));
    text("Strstr", xmlStrstr(X("one two"), X("two")));
    text("Strstr with nothing", xmlStrstr(X("one two"), X("three")));
    text("Strcasestr", xmlStrcasestr(X("one TWO"), X("two")));
    owned("Strcat", xmlStrcat(xmlStrdup(X("one ")), X("two")));
    owned("Strcat to nothing", xmlStrcat(0, X("two")));
    owned("Strncat", xmlStrncat(xmlStrdup(X("one ")), X("two three"), 3));
    owned("StrncatNew", xmlStrncatNew(X("one "), X("two three"), 3));
    const xmlChar* u = X("a\xc3\xa9\xe4\xb8\x80\xf0\x9f\x98\x80z");
    say("UTF8: length %d, size of two %d, check %d and not %d, of the first %d, cmp %d, loc %d", xmlUTF8Strlen(u), xmlUTF8Strsize(u, 2),
        xmlCheckUTF8(u), xmlCheckUTF8((const unsigned char*)"\xff"), xmlUTF8Size(u + 1), xmlUTF8Charcmp(u + 1, u + 1),
        xmlUTF8Strloc(u, u + 3));
    owned("UTF8Strsub", xmlUTF8Strsub(u, 1, 2));
    owned("UTF8Strndup", xmlUTF8Strndup(u, 3));
    text("UTF8Strpos", xmlUTF8Strpos(u, 3));
    int n = 4;
    const int c = xmlGetUTF8Char(u + 6, &n);
    say("GetUTF8Char %x, %d", c, n);
    say("names: %d %d %d %d %d %d %d", xmlValidateNCName(X("a"), 0), xmlValidateNCName(X("a:b"), 0), xmlValidateQName(X("a:b"), 0),
        xmlValidateName(X("1a"), 0), xmlValidateNMToken(X("1a"), 0), xmlValidateNCName(X(" a "), 1), xmlValidateNCName(X(" a "), 0));
    xmlChar* prefix = 0;
    xmlChar* local = xmlSplitQName2(X("a:b"), &prefix);
    owned("SplitQName2", local);
    owned("  prefix", prefix);
    text("SplitQName2 of a name with none", xmlSplitQName2(X("b"), &prefix));
    int at = 0;
    text("SplitQName3", xmlSplitQName3(X("pre:local"), &at));
    say("  at %d", at);
    owned("BuildQName", xmlBuildQName(X("b"), X("a"), 0, 0));
    xmlChar room[16];
    text("BuildQName in the caller's memory", xmlBuildQName(X("b"), X("a"), room, sizeof room));
    encodings();
    addresses();
    variables();
    dictionaries();
    xmlChar* s = xmlEncodeEntitiesReentrant(0, X("a<b>&\"'\xc3\xa9"));
    owned("EncodeEntitiesReentrant", s);
    owned("EncodeSpecialChars", xmlEncodeSpecialChars(0, X("a<b>&\"'\r")));
    say("html: %d %d", htmlIsBooleanAttr(X("checked")), htmlIsScriptAttribute(X("onclick")));
}
