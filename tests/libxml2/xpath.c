#include "guest.h"

static const char kShop[] =
    "<shop xmlns:x='urn:x' name='s'><item id='1' price='10'>one</item><item id='2' price='2.5'>two<b>bold</b></item>"
    "<x:item id='3'>three</x:item><group><item id='4' price='7'>four</item></group><!--c--></shop>";

static void result(const char* what, xmlXPathObjectPtr r) {
    if (!r) {
        say("%s: null", what);
        return;
    }
    say("%s: type %d", what, r->type);
    if (r->type == XPATH_NODESET && r->nodesetval) {
        say("  %d nodes, room %d, empty %d", r->nodesetval->nodeNr, r->nodesetval->nodeMax >= r->nodesetval->nodeNr,
            xmlXPathNodeSetIsEmpty(r->nodesetval));
        for (int i = 0; i < r->nodesetval->nodeNr; ++i) place("  node", r->nodesetval->nodeTab[i]);
    } else if (r->type == XPATH_NODESET) {
        say("  no set");
    } else if (r->type == XPATH_BOOLEAN) {
        say("  %d", r->boolval);
    } else if (r->type == XPATH_NUMBER) {
        say("  %g", r->floatval);
    } else if (r->type == XPATH_STRING) {
        text(" ", r->stringval);
    }
    owned("  as a string", xmlXPathCastToString(r));
    say("  as a number %g, as a boolean %d", xmlXPathCastToNumber(r), xmlXPathCastToBoolean(r));
}

static void structured(void* context, xmlErrorPtr e) { error((const char*)context, e); }

static void expressions(xmlDocPtr d) {
    xmlXPathContextPtr c = xmlXPathNewContext(d);
    say("NewContext: the document is there %d, no node %d, size %d, position %d", c->doc == d, c->node == 0, c->contextSize,
        c->proximityPosition);
    say("RegisterNs %d", xmlXPathRegisterNs(c, X("x"), X("urn:x")));
    static const char* const kAsked[] = {
        "//item", "/shop/item[@id='2']/b", "//x:item", "count(//item)", "string(/shop/item[1])", "//item[@price > 5]/@id",
        "sum(//@price)", "//item[last()]", "/shop/item[2]/following::item", "//none", "'a string'", "1 div 0", "0 div 0",
        "true()", "//item | //comment()", "/shop/namespace::*", "name(//*[4])", "//item/ancestor::*", "concat(//@name, '-', 2 + 3)",
        "contains(//b, 'ol')", "substring-after('a=b','=')", "//text()", "normalize-space('  a  b ')", "translate('abc','b','x')"};
    for (unsigned i = 0; i < sizeof kAsked / sizeof kAsked[0]; ++i) {
        xmlXPathObjectPtr r = xmlXPathEvalExpression(X(kAsked[i]), c);
        result(kAsked[i], r);
        xmlXPathFreeObject(r);
    }
    // Relative ones, to a node written into the struct.
    c->node = xmlDocGetRootElement(d)->last->prev;
    xmlXPathObjectPtr r = xmlXPathEval(X("item"), c);
    result("item, from the group", r);
    xmlXPathFreeObject(r);
    r = xmlXPathEval(X("../item[1]"), c);
    result("../item[1], from the group", r);
    xmlXPathFreeObject(r);
    r = xmlXPathNodeEval(xmlDocGetRootElement(d)->children, X("string(@id)"), c);
    result("NodeEval", r);
    xmlXPathFreeObject(r);
    say("...and the context's node is it: %d", c->node == xmlDocGetRootElement(d)->children);
    c->node = 0;
    c->error = structured;
    c->userData = (void*)"an error";
    r = xmlXPathEvalExpression(X("//["), c);
    say("a wrong expression: %d", r == 0);
    r = xmlXPathEvalExpression(X("//y:none"), c);
    say("a prefix nobody registered: %d", r == 0);
    if (r) xmlXPathFreeObject(r);
    // The namespaces of an element, as the list a program hands over.
    xmlNsPtr* list = xmlGetNsList(d, xmlDocGetRootElement(d));
    c->namespaces = list;
    c->nsNr = 1;
    xmlXPathRegisteredNsCleanup(c);
    r = xmlXPathEvalExpression(X("//x:item"), c);
    result("//x:item by the context's list", r);
    xmlXPathFreeObject(r);
    c->namespaces = 0;
    c->nsNr = 0;
    xmlFree(list);
    say("RegisterVariable %d", xmlXPathRegisterVariable(c, X("v"), xmlXPathNewCString("2")));
    r = xmlXPathEvalExpression(X("//item[@id = $v]"), c);
    result("//item[@id = $v]", r);
    xmlXPathFreeObject(r);
    xmlXPathCompExprPtr e = xmlXPathCompile(X("//item[@price]"));
    say("Compile %d, of a wrong one %d", e != 0, xmlXPathCompile(X("a[")) == 0);
    r = xmlXPathCompiledEval(e, c);
    result("CompiledEval", r);
    xmlXPathFreeObject(r);
    say("CompiledEvalToBoolean %d", xmlXPathCompiledEvalToBoolean(e, c));
    xmlXPathFreeCompExpr(e);
    e = xmlXPathCtxtCompile(c, X("b"));
    c->node = xmlDocGetRootElement(d)->children->next;
    r = xmlXPathCompiledEval(e, c);
    result("CtxtCompile, from an item", r);
    xmlXPathFreeObject(r);
    xmlXPathFreeCompExpr(e);
    xmlXPathFreeContext(c);
}

static void objects(xmlDocPtr d) {
    xmlNodePtr root = xmlDocGetRootElement(d), first = root->children;
    xmlXPathObjectPtr r = xmlXPathNewString(X("5.5"));
    result("NewString", r);
    xmlXPathObjectPtr copy = xmlXPathObjectCopy(r);
    result("ObjectCopy", copy);
    xmlXPathFreeObject(copy);
    r = xmlXPathConvertNumber(r);
    result("ConvertNumber", r);
    r = xmlXPathConvertString(r);
    result("ConvertString", r);
    r = xmlXPathConvertBoolean(r);
    result("ConvertBoolean", r);
    xmlXPathFreeObject(r);
    r = xmlXPathNewFloat(-2.25);
    result("NewFloat", r);
    xmlXPathFreeObject(r);
    r = xmlXPathNewBoolean(1);
    result("NewBoolean", r);
    xmlXPathFreeObject(r);
    r = xmlXPathWrapString(xmlStrdup(X("the object's")));
    result("WrapString", r);
    xmlXPathFreeObject(r);
    r = xmlXPathNewNodeSet(first);
    result("NewNodeSet", r);
    xmlXPathFreeObject(r);
    xmlNodeSetPtr s = xmlXPathNodeSetCreate(0);
    say("NodeSetCreate of nothing: %d %d", s->nodeNr, s->nodeMax);
    for (xmlNodePtr n = root->last; n; n = n->prev) xmlXPathNodeSetAdd(s, n);
    xmlXPathNodeSetAdd(s, first);
    say("NodeSetAdd: %d, holds %d and not %d", s->nodeNr, xmlXPathNodeSetContains(s, first), xmlXPathNodeSetContains(s, root));
    xmlXPathNodeSetSort(s);
    for (int i = 0; i < s->nodeNr; ++i) place("sorted", s->nodeTab[i]);
    xmlXPathNodeSetDel(s, first);
    xmlXPathNodeSetRemove(s, 0);
    place("NodeSetDel, NodeSetRemove", s->nodeNr ? s->nodeTab[0] : 0);
    xmlNodeSetPtr t = xmlXPathNodeSetCreate(first);
    t = xmlXPathNodeSetMerge(t, s);
    say("NodeSetMerge: %d", t->nodeNr);
    xmlNodeSetPtr u = xmlXPathDifference(t, s);
    say("Difference: %d", u->nodeNr);
    xmlNodeSetPtr v = xmlXPathIntersection(t, s);
    say("Intersection: %d, HasSameNodes %d %d", v->nodeNr, xmlXPathHasSameNodes(t, s), xmlXPathHasSameNodes(u, s));
    owned("CastNodeSetToString", xmlXPathCastNodeSetToString(t));
    say("CastNodeSetToNumber %d, ToBoolean %d", xmlXPathIsNaN(xmlXPathCastNodeSetToNumber(t)), xmlXPathCastNodeSetToBoolean(t));
    xmlXPathFreeNodeSet(s);
    xmlXPathFreeNodeSet(t);
    xmlXPathFreeNodeSet(u);
    // A set a program fills by itself, put in an object of its own.
    r = xmlXPathWrapNodeSet(v);
    v->nodeNr = 1;
    v->nodeTab[0] = first;
    result("WrapNodeSet", r);
    xmlXPathFreeNodeSet(v);
    xmlXPathFreeNodeSetList(r);
    owned("CastNodeToString", xmlXPathCastNodeToString(first->next));
    say("numbers: %g %g %g %g", xmlXPathCastStringToNumber(X(" 12.5 ")), xmlXPathCastBooleanToNumber(1),
        xmlXPathCastNodeToNumber((xmlNodePtr)first->properties), xmlXPathStringEvalNumber(X("1e3")));
    owned("CastNumberToString", xmlXPathCastNumberToString(1234567.25));
    owned("CastNumberToString of a whole one", xmlXPathCastNumberToString(-3));
    owned("CastBooleanToString", xmlXPathCastBooleanToString(0));
    say("booleans: %d %d %d", xmlXPathCastNumberToBoolean(0), xmlXPathCastStringToBoolean(X("")), xmlXPathCastStringToBoolean(X("x")));
    say("CmpNodes %d %d %d", xmlXPathCmpNodes(first, root->last), xmlXPathCmpNodes(root->last, first), xmlXPathCmpNodes(first, first));
    say("OrderDocElems %ld", xmlXPathOrderDocElems(d));
    // Numbered by that, an element is still what it was.
    owned("...and its text", xmlNodeGetContent(first));
}

// What the program changed by hand before it asked.
static void after_an_edit(void) {
    xmlDocPtr d = parse("<a><b/><c/></a>");
    xmlXPathContextPtr c = xmlXPathNewContext(d);
    xmlNodePtr b = xmlDocGetRootElement(d)->children;
    b->name = xmlStrdup(X("z"));
    xmlXPathObjectPtr r = xmlXPathEvalExpression(X("//z"), c);
    result("//z, a name written by hand", r);
    xmlXPathFreeObject(r);
    // Nodes of a result unlinked and freed, the result after them.
    r = xmlXPathEvalExpression(X("//c"), c);
    for (int i = 0; i < r->nodesetval->nodeNr; ++i) {
        xmlUnlinkNode(r->nodesetval->nodeTab[i]);
        xmlFreeNode(r->nodesetval->nodeTab[i]);
        r->nodesetval->nodeTab[i] = 0;
    }
    xmlXPathFreeObject(r);
    dump("what was found, deleted", d);
    xmlXPathFreeContext(c);
    xmlFreeDoc(d);
}

void xpath(void) {
    xmlDocPtr d = parse(kShop);
    expressions(d);
    objects(d);
    after_an_edit();
    xmlFreeDoc(d);
}
