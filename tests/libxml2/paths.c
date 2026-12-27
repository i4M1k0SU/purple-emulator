// The inside of XPath: a program's own functions and variables in expressions, the stack they work on, the axes, and XPointer.
#include "guest.h"

#include <libxml/xpointer.h>

static const char kBooks[] =
    "<!DOCTYPE shop [<!ATTLIST item id ID #IMPLIED>]>\n"
    "<shop xmlns:x='urn:x' xml:lang='en'><title>A shop</title><item id='i1' price='3'>one<b>bold</b></item>"
    "<item id='i2' price='5'>two</item><!--between--><x:item id='i3' xml:lang='en-GB'>three</x:item>"
    "<group><item id='i4' price='7'>two</item><?go on?></group></shop>";

static void object(const char* what, xmlXPathObjectPtr r) {
    if (!r) {
        say("%s: null", what);
        return;
    }
    say("%s: type %d", what, r->type);
    switch (r->type) {
        case XPATH_NODESET:
        case XPATH_XSLT_TREE:
            say("  %d nodes, %d", r->nodesetval ? r->nodesetval->nodeNr : -1, r->boolval);
            for (int i = 0; r->nodesetval && i < r->nodesetval->nodeNr; ++i) place("  node", r->nodesetval->nodeTab[i]);
            break;
        case XPATH_BOOLEAN: say("  %d", r->boolval); break;
        case XPATH_NUMBER: say("  %g", r->floatval); break;
        case XPATH_STRING: text(" ", r->stringval); break;
        case XPATH_POINT: place("  point", r->user); say("  %d", r->index); break;
        case XPATH_RANGE:
            place("  from", r->user);
            say("  %d", r->index);
            place("  to", r->user2);
            say("  %d", r->index2);
            break;
        case XPATH_LOCATIONSET: {
            xmlLocationSetPtr set = r->user;
            say("  %d places", set ? set->locNr : -1);
            for (int i = 0; set && i < set->locNr; ++i) object("  place", set->locTab[i]);
            break;
        }
        case XPATH_USERS: text("  the program's", r->user); break;
        default: break;
    }
}
static void done(const char* what, xmlXPathObjectPtr r) {
    object(what, r);
    xmlXPathFreeObject(r);
}
static void on_error(void* data, xmlErrorPtr e) {
    say("  told %s: %d of %d, at %d in %s", (const char*)data, e->code, e->domain, e->int1, e->str1 ? e->str1 : "none");
}
static void eval(xmlXPathContextPtr c, const char* expression) {
    done(expression, xmlXPathEval(X(expression), c));
}

// ---- functions of the program's

static xmlXPathContextPtr expected;
static void where(xmlXPathParserContextPtr p, int nargs) {
    say("  called with %d: error %d, its context %d, %d values, room %d", nargs, p->error, p->context == expected,
        p->valueNr, p->valueMax >= p->valueNr);
    say("  as %s of %s", (const char*)p->context->function,
        p->context->functionURI ? (const char*)p->context->functionURI : "none");
    place("  at", p->context->node);
    say("  %d of %d", p->context->proximityPosition, p->context->contextSize);
    for (int i = p->valueNr - nargs; i < p->valueNr; ++i) say("  argument of type %d", p->valueTab[i]->type);
    if (nargs) say("  the last is the value: %d", p->value == p->valueTab[p->valueNr - 1]);
}
static void f_join(xmlXPathParserContextPtr p, int nargs) {
    where(p, nargs);
    xmlChar* all = 0;
    for (int i = 0; i < nargs; ++i) {
        xmlChar* one = xmlStrcat(xmlXPathPopString(p), X("+"));
        one = xmlStrcat(one, all);
        xmlFree(all);
        all = one;
    }
    xmlXPathReturnString(p, all ? all : xmlStrdup(X("nothing")));
}
static void f_items(xmlXPathParserContextPtr ctxt, int nargs) {
    CHECK_ARITY(1);
    if (!xmlXPathStackIsNodeSet(ctxt)) {
        xmlXPathSetTypeError(ctxt);
        return;
    }
    xmlNodeSetPtr set = xmlXPathPopNodeSet(ctxt);
    xmlNodeSetPtr out = xmlXPathNodeSetCreate(0);
    for (int i = xmlXPathNodeSetGetLength(set) - 1; i >= 0; --i)
        for (xmlNodePtr n = xmlXPathNodeSetItem(set, i)->children; n; n = n->next)
            if (n->type == XML_ELEMENT_NODE) xmlXPathNodeSetAdd(out, n);
    xmlXPathFreeNodeSet(set);
    xmlXPathReturnNodeSet(ctxt, out);
}
static void f_twice(xmlXPathParserContextPtr ctxt, int nargs) {
    if (nargs != 1) {
        xmlXPathSetArityError(ctxt);
        return;
    }
    CAST_TO_NUMBER;
    CHECK_TYPE(XPATH_NUMBER);
    double v = xmlXPathPopNumber(ctxt);
    valuePush(ctxt, xmlXPathNewFloat(v));
    valuePush(ctxt, xmlXPathNewFloat(2));
    xmlXPathMultValues(ctxt);
}
static void f_tree(xmlXPathParserContextPtr p, int nargs) {
    xmlDocPtr d = p->context->doc;
    xmlNodePtr top = xmlNewDocNode(d, 0, X("made"), 0);
    xmlNewTextChild(top, 0, X("b"), X("in a tree"));
    xmlNewTextChild(top, 0, X("b"), X("of its own"));
    for (; nargs; --nargs) xmlXPathFreeObject(valuePop(p));
    valuePush(p, xmlXPathNewValueTree(top));
}
static void f_inner(xmlXPathParserContextPtr p, int nargs) {
    // An evaluation with the context the outer one is using.
    xmlNodePtr was = p->context->node;
    int size = p->context->contextSize, at = p->context->proximityPosition;
    xmlXPathObjectPtr r = xmlXPathEval(X("f:join(name(), string(x:item))"), p->context);
    object("  inside", r);
    p->context->node = was;
    p->context->contextSize = size;
    p->context->proximityPosition = at;
    for (; nargs; --nargs) xmlXPathFreeObject(valuePop(p));
    valuePush(p, r);
}
static void f_external(xmlXPathParserContextPtr p, int nargs) {
    if (!nargs) {
        valuePush(p, xmlXPathWrapExternal("kept outside"));
        return;
    }
    say("  external: %d", xmlXPathStackIsExternal(p));
    text("  it is", xmlXPathPopExternal(p));
    xmlXPathReturnTrue(p);
}
static void f_many(xmlXPathParserContextPtr p, int nargs) {
    for (int i = 0; i < 25; ++i) valuePush(p, xmlXPathNewFloat(i));
    say("  %d values on it", p->valueNr);
    for (int i = 0; i < 24; ++i) xmlXPathFreeObject(valuePop(p));
}
static void f_other(xmlXPathParserContextPtr p, int nargs) {
    say("  the other of %s", (const char*)p->context->function);
    xmlXPathReturnNumber(p, 42);
}
static void f_error(xmlXPathParserContextPtr p, int nargs) {
    xmlXPatherror(p, __FILE__, __LINE__, XPATH_INVALID_OPERAND);
    say("  its error is %d", p->error);
}
static xmlXPathFunction look_function(void* data, const xmlChar* name, const xmlChar* uri) {
    say("  %s asked for %s of %s", (const char*)data, (const char*)name, uri ? (const char*)uri : "none");
    return xmlStrEqual(name, X("found")) ? f_other : 0;
}
static xmlXPathObjectPtr look_variable(void* data, const xmlChar* name, const xmlChar* uri) {
    say("  %s asked for $%s of %s", (const char*)data, (const char*)name, uri ? (const char*)uri : "none");
    return xmlStrEqual(name, X("found")) ? xmlXPathNewCString("a value") : 0;
}

static void functions(xmlDocPtr d) {
    xmlXPathContextPtr c = expected = xmlXPathNewContext(d);
    c->node = xmlDocGetRootElement(d);
    c->error = on_error;
    c->userData = "one";
    xmlXPathRegisterNs(c, X("f"), X("urn:f"));
    xmlXPathRegisterNs(c, X("x"), X("urn:x"));
    say("tables: %d %d %d", c->funcHash != 0, c->varHash != 0, c->nsHash != 0);
    say("registered: %d %d %d", xmlXPathRegisterFuncNS(c, X("join"), X("urn:f"), f_join),
        xmlXPathRegisterFunc(c, X("items"), f_items), xmlXPathRegisterFunc(c, X("twice"), f_twice));
    xmlXPathRegisterFunc(c, X("tree"), f_tree);
    xmlXPathRegisterFunc(c, X("inner"), f_inner);
    xmlXPathRegisterFunc(c, X("external"), f_external);
    xmlXPathRegisterFunc(c, X("many"), f_many);
    xmlXPathRegisterFunc(c, X("error"), f_error);

    eval(c, "f:join()");
    eval(c, "f:join('a', 2, true(), title)");
    eval(c, "item[f:join('p') = 'p+']");
    eval(c, "items(/)");
    eval(c, "items(items(/))");
    eval(c, "items(items(/))[2]/@id");
    eval(c, "items(4)");
    eval(c, "items()");
    eval(c, "twice(item[2]/@price) + 1");
    eval(c, "twice('x')");
    eval(c, "twice(1, 2)");
    eval(c, "tree()/b");
    eval(c, "string(tree(1, 2)/b[2])");
    eval(c, "concat(inner(), '/', inner(1))");
    eval(c, "external(external())");
    eval(c, "external()");
    eval(c, "external(1)");
    eval(c, "many() + 1");
    eval(c, "error()");
    eval(c, "unknown()");
    eval(c, "y:unknown()");
    say("after them: %d", c->lastError.code);

    // By a function that finds them.
    xmlXPathRegisterFuncLookup(c, look_function, "the lookup");
    xmlXPathRegisterVariableLookup(c, look_variable, "the variables");
    eval(c, "found() + f:found()");
    eval(c, "(item|group/item)[f:found() = 42]");
    eval(c, "string-length('four')");
    eval(c, "missing()");
    eval(c, "concat($found, $f:found)");
    eval(c, "$missing");
    done("a variable found", xmlXPathVariableLookup(c, X("found")));
    done("...of a namespace", xmlXPathVariableLookupNS(c, X("found"), X("urn:f")));
    done("...none", xmlXPathVariableLookupNS(c, X("missing"), X("urn:f")));
    say("a function found: %d", xmlXPathFunctionLookup(c, X("found")) == f_other);
    say("...of a namespace: %d", xmlXPathFunctionLookupNS(c, X("found"), X("urn:f")) == f_other);
    say("...registered: %d", xmlXPathFunctionLookupNS(c, X("join"), X("urn:f")) == f_join);
    xmlXPathRegisterFuncLookup(c, 0, 0);
    xmlXPathRegisterVariableLookup(c, 0, 0);
    eval(c, "found()");
    eval(c, "$found");

    // The library's own, under other names.
    say("built in: %d %d %d", xmlXPathFunctionLookup(c, X("string")) == xmlXPathStringFunction,
        xmlXPathFunctionLookup(c, X("name")) != 0, xmlXPathFunctionLookup(c, X("nothing")) != 0);
    xmlXPathRegisterFunc(c, X("text-of"), xmlXPathFunctionLookup(c, X("string")));
    xmlXPathRegisterFunc(c, X("called"), xmlXPathFunctionLookup(c, X("name")));
    xmlXPathRegisterFunc(c, X("both"), xmlXPathConcatFunction);
    eval(c, "both(text-of(title), called(x:item), called())");
    xmlXPathRegisterFunc(c, X("string"), f_other);
    eval(c, "string(title)");
    xmlXPathRegisterFunc(c, X("string"), 0);
    eval(c, "string(title)");
    xmlXPathRegisterAllFunctions(c);
    eval(c, "string(title)");
    xmlXPathRegisteredFuncsCleanup(c);
    say("no functions: %d", c->funcHash != 0);
    eval(c, "string(title)");
    xmlXPathRegisterAllFunctions(c);
    eval(c, "string(title)");

    // An expression remembers the function it found.
    xmlXPathContextPtr other = xmlXPathNewContext(d);
    other->node = c->node;
    xmlXPathRegisterFunc(c, X("one"), f_other);
    xmlXPathCompExprPtr held = xmlXPathCompile(X("one() + one()"));
    done("with one context", xmlXPathCompiledEval(held, c));
    done("...and another", xmlXPathCompiledEval(held, other));
    done("...again", xmlXPathCompiledEval(held, c));
    say("...%d", xmlXPathCompiledEvalToBoolean(held, c));
    xmlXPathFreeCompExpr(held);
    xmlXPathFreeContext(other);
    xmlXPathFreeContext(c);
}

// ---- a tree that is a value

static void values(xmlDocPtr d) {
    xmlXPathContextPtr c = xmlXPathNewContext(d);
    xmlNodePtr top = xmlNewDocNode(d, 0, X("v"), 0);
    xmlNewTextChild(top, 0, X("w"), X("text"));
    xmlXPathObjectPtr r = xmlXPathNewValueTree(top);
    say("a tree: %d %d", r->user == top, r->boolval);
    object("...", r);
    say("registered: %d", xmlXPathRegisterVariable(c, X("tree"), r));
    eval(c, "$tree/w");
    eval(c, "string($tree)");
    r = xmlXPathVariableLookup(c, X("tree"));
    done("looked up", r);
    top = xmlNewDocNode(d, 0, X("next"), 0);
    xmlXPathRegisterVariable(c, X("tree"), xmlXPathNewValueTree(top));
    eval(c, "name($tree)");
    top = xmlNewDocNode(d, 0, X("alone"), 0);
    xmlXPathFreeObject(xmlXPathNewValueTree(top));
    done("of none", xmlXPathNewValueTree(0));
    r = xmlXPathWrapExternal("outside");
    done("copied", xmlXPathObjectCopy(r));
    done("external", r);
    xmlXPathFreeContext(c);
}

// ---- a stack of the program's own

static void stack(const char* what, xmlXPathParserContextPtr p) {
    say("%s: error %d, %d values, at %d", what, p->error, p->valueNr, (int)(p->cur - p->base));
    p->error = 0;
    while (p->valueNr) {
        xmlXPathObjectPtr top = p->value;
        say("  the value is the last: %d", top == p->valueTab[p->valueNr - 1]);
        if (valuePop(p) != top) say("  which is not what is popped");
        done("  ", top);
    }
}
static void by_hand(xmlDocPtr d) {
    xmlXPathContextPtr c = xmlXPathNewContext(d);
    c->node = xmlDocGetRootElement(d);
    c->error = on_error;
    c->userData = "two";
    xmlXPathRegisterNs(c, X("x"), X("urn:x"));
    const char* source = "count(item)";
    xmlXPathParserContextPtr p = xmlXPathNewParserContext(X(source), c);
    say("a parser: %d %d %d %d %d", p->context == c, p->cur == X(source), p->base == X(source), p->valueNr, p->comp != 0);
    xmlXPathEvalExpr(p);
    say("read to %d", (int)(p->cur - p->base));
    stack("evaluated", p);

    // Every function there is, with what is on the stack.
    static const struct {
        const char* name;
        xmlXPathFunction f;
        const char* args[4];
    } kFunctions[] = {
        {"boolean", xmlXPathBooleanFunction, {"'x'"}},
        {"ceiling", xmlXPathCeilingFunction, {"1.5"}},
        {"concat", xmlXPathConcatFunction, {"'a'", "2", "title"}},
        {"contains", xmlXPathContainsFunction, {"title", "'shop'"}},
        {"count", xmlXPathCountFunction, {"//item"}},
        {"count of a number", xmlXPathCountFunction, {"2"}},
        {"false", xmlXPathFalseFunction, {0}},
        {"floor", xmlXPathFloorFunction, {"-1.5"}},
        {"id", xmlXPathIdFunction, {"'i4 i2 none'"}},
        {"id of nodes", xmlXPathIdFunction, {"//item/@id"}},
        {"lang", xmlXPathLangFunction, {"'en'"}},
        {"last", xmlXPathLastFunction, {0}},
        {"local-name", xmlXPathLocalNameFunction, {"x:item"}},
        {"local-name here", xmlXPathLocalNameFunction, {0}},
        {"namespace-uri", xmlXPathNamespaceURIFunction, {"x:item"}},
        {"normalize-space", xmlXPathNormalizeFunction, {"'  a   b '"}},
        {"normalize-space here", xmlXPathNormalizeFunction, {0}},
        {"not", xmlXPathNotFunction, {"1 = 1"}},
        {"number", xmlXPathNumberFunction, {"item[2]/@price"}},
        {"number here", xmlXPathNumberFunction, {0}},
        {"position", xmlXPathPositionFunction, {0}},
        {"round", xmlXPathRoundFunction, {"2.5"}},
        {"starts-with", xmlXPathStartsWithFunction, {"title", "'A '"}},
        {"string", xmlXPathStringFunction, {"item"}},
        {"string here", xmlXPathStringFunction, {0}},
        {"string-length", xmlXPathStringLengthFunction, {"title"}},
        {"substring", xmlXPathSubstringFunction, {"'12345'", "2", "3"}},
        {"substring-after", xmlXPathSubstringAfterFunction, {"'1999/04'", "'/'"}},
        {"substring-before", xmlXPathSubstringBeforeFunction, {"'1999/04'", "'/'"}},
        {"sum", xmlXPathSumFunction, {"//@price"}},
        {"translate", xmlXPathTranslateFunction, {"'bar'", "'abc'", "'AB'"}},
        {"true", xmlXPathTrueFunction, {0}},
    };
    c->contextSize = 5;
    c->proximityPosition = 3;
    for (unsigned i = 0; i < sizeof kFunctions / sizeof kFunctions[0]; ++i) {
        int n = 0;
        xmlXPathObjectPtr below = xmlXPathNewCString("below them");
        valuePush(p, below);
        for (; n < 4 && kFunctions[i].args[n]; ++n) {
            xmlNodePtr node = c->node;
            int size = c->contextSize, at = c->proximityPosition;
            valuePush(p, xmlXPathEval(X(kFunctions[i].args[n]), c));
            c->node = node;
            c->contextSize = size;
            c->proximityPosition = at;
        }
        kFunctions[i].f(p, n);
        if (p->valueTab[0] != below) say("  what was below is another");
        stack(kFunctions[i].name, p);
    }
    xmlXPathStringFunction(p, 2);
    stack("too many arguments", p);

    // Numbers, and values against each other.
    static const struct {
        const char* name;
        void (*f)(xmlXPathParserContextPtr);
    } kTwo[] = {{"added", xmlXPathAddValues}, {"less", xmlXPathSubValues}, {"times", xmlXPathMultValues},
                {"over", xmlXPathDivValues}, {"rest", xmlXPathModValues}, {"negative", xmlXPathValueFlipSign}};
    for (unsigned i = 0; i < sizeof kTwo / sizeof kTwo[0]; ++i) {
        valuePush(p, xmlXPathNewFloat(7));
        valuePush(p, xmlXPathNewCString("2"));
        kTwo[i].f(p);
        stack(kTwo[i].name, p);
    }
    xmlXPathAddValues(p);
    stack("of none", p);
    static const char* const kPairs[][2] = {{"1", "2"}, {"'a'", "'a'"}, {"//@price", "5"}, {"//item", "group/item"}, {"true()", "//none"}};
    for (unsigned i = 0; i < sizeof kPairs / sizeof kPairs[0]; ++i) {
        int got[5];
        for (int k = 0; k < 5; ++k) {
            valuePush(p, xmlXPathEval(X(kPairs[i][0]), c));
            valuePush(p, xmlXPathEval(X(kPairs[i][1]), c));
            got[k] = k == 0   ? xmlXPathEqualValues(p)
                     : k == 1 ? xmlXPathNotEqualValues(p)
                              : xmlXPathCompareValues(p, k & 1, k == 4);
        }
        say("%s and %s: %d %d %d %d %d, %d left", kPairs[i][0], kPairs[i][1], got[0], got[1], got[2], got[3], got[4], p->valueNr);
    }
    stack("after them", p);

    // What is popped as something else than it is.
    valuePush(p, xmlXPathNewCString("12"));
    say("a number: %g", xmlXPathPopNumber(p));
    valuePush(p, xmlXPathNewFloat(0));
    say("a boolean: %d", xmlXPathPopBoolean(p));
    valuePush(p, xmlXPathNewBoolean(1));
    owned("a string", xmlXPathPopString(p));
    xmlXPathObjectPtr r = xmlXPathEval(X("//b"), c);
    xmlNodeSetPtr set = r->nodesetval;
    valuePush(p, r);
    say("a set: %d", xmlXPathPopNodeSet(p) == set);
    xmlXPathFreeNodeSet(set);
    valuePush(p, xmlXPathNewFloat(1));
    say("not a set: %d, error %d", xmlXPathPopNodeSet(p) != 0, p->error);
    say("not external: %d", xmlXPathPopExternal(p) != 0);
    stack("still there", p);
    say("nothing: %d, error %d", xmlXPathPopNodeSet(p) != 0, p->error);
    p->error = 0;
    say("nothing: %d %d", valuePop(p) != 0, p->error);
    say("a number of nothing: %g, error %d", xmlXPathPopNumber(p), p->error);
    p->error = 0;
    say("pushed null: %d, error %d", valuePush(p, 0), p->error);
    p->error = 0;
    say("pushed: %d", valuePush(p, xmlXPathNewFloat(8)));
    say("pushed: %d", valuePush(p, xmlXPathNewFloat(9)));
    xmlXPathRoot(p);
    stack("with the root", p);
    r = xmlXPathNewFloat(3);
    say("a predicate: %d", xmlXPathEvaluatePredicateResult(p, r));
    r->floatval = 4;
    say("a predicate: %d", xmlXPathEvaluatePredicateResult(p, r));
    xmlXPathFreeObject(r);
    c->debugNode = c->node->children;
    xmlXPathErr(p, XPATH_INVALID_CTXT);
    say("an error: %d, last %d", p->error, c->lastError.code);
    place("  on", c->lastError.node);
    valuePush(p, xmlXPathNewCString("left on it"));
    xmlXPathFreeParserContext(p);

    // Names, read off the text.
    p = xmlXPathNewParserContext(X("a:b-c d.e *"), c);
    owned("a name", xmlXPathParseNCName(p));
    say("  %s", (const char*)p->cur);
    ++p->cur;
    owned("a name", xmlXPathParseName(p));
    ++p->cur;
    owned("a name", xmlXPathParseName(p));
    ++p->cur;
    owned("no name", xmlXPathParseName(p));
    owned("no name", xmlXPathParseNCName(p));
    say("  %s", (const char*)p->cur);
    xmlXPathFreeParserContext(p);
    p = xmlXPathNewParserContext(X("item["), c);
    xmlXPathEvalExpr(p);
    say("a wrong one: %d %d", p->error, p->valueNr);
    xmlXPathFreeParserContext(p);
    p = xmlXPathNewParserContext(X("1 + 1 ]"), c);
    xmlXPathEvalExpr(p);
    say("too long a one: %d %d", p->error, p->valueNr);
    xmlXPathFreeParserContext(p);
    p = xmlXPathNewParserContext(X("//item[position() < 3]"), c);
    xmlXPathEvalExpr(p);
    stack("an evaluation", p);
    // Which can leave what it was compiled to.
    xmlXPathCompExprPtr taken = p->comp;
    p->comp = 0;
    xmlXPathFreeParserContext(p);
    done("and once more", xmlXPathCompiledEval(taken, c));
    xmlXPathFreeCompExpr(taken);
    static const char* const kTypes[] = {"node", "text", "comment", "processing-instruction", "item", ""};
    for (int i = 0; i < 6; ++i) say("%s a type: %d", kTypes[i], xmlXPathIsNodeType(X(kTypes[i])));
    xmlXPathFreeContext(c);
}

// ---- axes

static void axes(xmlDocPtr d) {
    static const struct {
        const char* name;
        xmlNodePtr (*next)(xmlXPathParserContextPtr, xmlNodePtr);
    } kAxes[] = {{"self", xmlXPathNextSelf},
                 {"child", xmlXPathNextChild},
                 {"parent", xmlXPathNextParent},
                 {"attribute", xmlXPathNextAttribute},
                 {"namespace", xmlXPathNextNamespace},
                 {"ancestor", xmlXPathNextAncestor},
                 {"ancestor-or-self", xmlXPathNextAncestorOrSelf},
                 {"descendant", xmlXPathNextDescendant},
                 {"descendant-or-self", xmlXPathNextDescendantOrSelf},
                 {"following", xmlXPathNextFollowing},
                 {"following-sibling", xmlXPathNextFollowingSibling},
                 {"preceding", xmlXPathNextPreceding},
                 {"preceding-sibling", xmlXPathNextPrecedingSibling}};
    xmlXPathContextPtr c = xmlXPathNewContext(d);
    xmlXPathParserContextPtr p = xmlXPathNewParserContext(X("."), c);
    xmlXPathObjectPtr from = xmlXPathEval(X("//item[@id='i2'] | //item/@price[.=7] | //comment() | //group | /"), c);
    for (int i = 0; i < from->nodesetval->nodeNr; ++i) {
        c->node = from->nodesetval->nodeTab[i];
        place("from", c->node);
        for (unsigned k = 0; k < sizeof kAxes / sizeof kAxes[0]; ++k) {
            if (c->node->type == XML_DOCUMENT_NODE && kAxes[k].next == xmlXPathNextPreceding) continue;
            say(" %s", kAxes[k].name);
            int n = 0;
            for (xmlNodePtr at = 0; (at = kAxes[k].next(p, at)) && n < 40; ++n) place("  ", at);
            say("  %d", n);
        }
    }
    xmlXPathFreeObject(from);
    xmlXPathFreeParserContext(p);
    xmlXPathFreeContext(c);
}

// ---- sets

static void set_of(const char* what, xmlNodeSetPtr s) {
    say("%s: %d", what, s ? s->nodeNr : -1);
    for (int i = 0; s && i < s->nodeNr; ++i) place("  node", s->nodeTab[i]);
}
static void sets(xmlDocPtr d) {
    xmlXPathContextPtr c = xmlXPathNewContext(d);
    xmlXPathObjectPtr items = xmlXPathEval(X("//item"), c), some = xmlXPathEval(X("//item[2] | //group"), c);
    xmlNodeSetPtr all = items->nodesetval, two = some->nodesetval;
    // Out of order, which the ones that sort put right.
    xmlNodePtr first = all->nodeTab[0], third = all->nodeTab[2];
    all->nodeTab[0] = third;
    all->nodeTab[2] = first;
    static const struct {
        const char* name;
        xmlNodeSetPtr (*f)(xmlNodeSetPtr, xmlNodeSetPtr);
    } kTwo[] = {{"leading, sorted", xmlXPathLeadingSorted}, {"trailing, sorted", xmlXPathTrailingSorted},
                {"leading", xmlXPathLeading}, {"trailing", xmlXPathTrailing}};
    static const struct {
        const char* name;
        xmlNodeSetPtr (*f)(xmlNodeSetPtr, xmlNodePtr);
    } kOne[] = {{"before a node, sorted", xmlXPathNodeLeadingSorted}, {"after a node, sorted", xmlXPathNodeTrailingSorted},
                {"before a node", xmlXPathNodeLeading}, {"after a node", xmlXPathNodeTrailing}};
    xmlNodeSetPtr none = xmlXPathNodeSetCreate(0);
    for (int i = 0; i < 4; ++i) {
        xmlNodeSetPtr got = kTwo[i].f(all, two);
        set_of(kTwo[i].name, got);
        if (got != all) xmlXPathFreeNodeSet(got);
        got = kTwo[i].f(all, none);
        say("  of none: the first %d", got == all);
        got = kTwo[i].f(none, two);
        set_of("  from none", got);
        if (got != none) xmlXPathFreeNodeSet(got);
        got = kOne[i].f(all, first);
        set_of(kOne[i].name, got);
        if (got != all) xmlXPathFreeNodeSet(got);
        got = kOne[i].f(all, 0);
        say("  of none: the set %d", got == all);
        set_of("the set after it", all);
        all->nodeTab[0] = third;
        all->nodeTab[2] = first;
    }
    // One that has a node twice is put in order as well.
    all->nodeTab[1] = first;
    xmlXPathFreeNodeSet(xmlXPathDistinct(all));
    set_of("with one of them twice", all);
    xmlNodeSetPtr got = xmlXPathDistinctSorted(all);
    set_of("distinct, sorted", got);
    xmlXPathFreeNodeSet(got);
    got = xmlXPathDistinct(all);
    set_of("distinct", got);
    xmlXPathFreeNodeSet(got);
    set_of("the set after it", all);
    say("distinct of none: %d", xmlXPathDistinct(none) == none);

    xmlNodePtr root = xmlDocGetRootElement(d);
    say("a namespace: %d", xmlXPathNodeSetAddNs(none, root, root->nsDef));
    say("...again: %d", xmlXPathNodeSetAddNs(none, root, root->nsDef));
    say("...of another: %d", xmlXPathNodeSetAddNs(none, root->children, root->nsDef));
    say("...of a text: %d", xmlXPathNodeSetAddNs(none, root->children->children, root->nsDef));
    set_of("with them", none);
    xmlNsPtr copy = (xmlNsPtr)none->nodeTab[1];
    say("a copy: %d, of %s", copy != root->nsDef, ((xmlNodePtr)copy->next)->name);
    xmlXPathNodeSetRemove(none, 1);
    xmlXPathNodeSetFreeNs(copy);
    xmlXPathNodeSetFreeNs(root->nsDef);
    text("the tree's own is not freed", root->nsDef->href);
    xmlXPathFreeNodeSet(none);

    // What is written of them.
    FILE* f = fopen(file("path.txt"), "w");
    xmlXPathDebugDumpObject(f, items, 1);
    xmlXPathDebugDumpObject(f, 0, 0);
    done("a text", some);
    some = xmlXPathNewCString("text");
    xmlXPathDebugDumpObject(f, some, 0);
    xmlXPathFreeObject(some);
    some = xmlXPathNewFloat(-0.5);
    xmlXPathDebugDumpObject(f, some, 2);
    xmlXPathFreeObject(some);
    xmlXPathCompExprPtr held = xmlXPathCompile(X("//item[@price > 3]/b"));
    xmlXPathDebugDumpCompExpr(f, held, 0);
    xmlXPathFreeCompExpr(held);
    fclose(f);
    f = fopen(file("path.txt"), "r");
    char line[256];
    while (fgets(line, sizeof line, f)) text("  written", line);
    fclose(f);
    remove(file("path.txt"));
    xmlXPathFreeObject(items);
    xmlXPathFreeContext(c);
}

// ---- XPointer

static void pointers(xmlDocPtr d) {
    xmlNodePtr root = xmlDocGetRootElement(d), title = root->children, item = title->next, last = root->last;
    xmlXPathContextPtr c = xmlXPtrNewContext(d, item, last);
    say("a context: %d %d %d %d", c->xptr, c->doc == d, c->here == item, c->origin == last);
    c->error = on_error;
    c->userData = "three";
    static const char* const kPointers[] = {"xpointer(//item)", "i2", "/1/3", "element(i1/1)", "xpointer(id('i4'))",
                                            "xmlns(q=urn:x) xpointer(//q:item)", "xpointer(origin()/item)",
                                            "xpointer(//none)", "nothing(", "none"};
    for (unsigned i = 0; i < sizeof kPointers / sizeof kPointers[0]; ++i) done(kPointers[i], xmlXPtrEval(X(kPointers[i]), c));
    say("a function of it: %d", xmlXPathFunctionLookup(c, X("range-to")) == xmlXPtrRangeToFunction);

    done("a range", xmlXPtrNewRange(title, 1, item, 2));
    done("the other way", xmlXPtrNewRange(item, 2, title, 1));
    done("less than none", xmlXPtrNewRange(item, -1, title, 1));
    xmlXPathObjectPtr nodes = xmlXPtrNewRangeNodes(title, item), one = xmlXPtrNewCollapsedRange(title);
    object("nodes", nodes);
    object("one node", one);
    // A point has no function that makes one.
    xmlXPathObjectPtr from = xmlXPathNewBoolean(0), to = xmlXPathNewBoolean(0);
    from->type = to->type = XPATH_POINT;
    from->user = title;
    from->index = 1;
    to->user = item;
    to->index = 2;
    object("a point", from);
    done("points", xmlXPtrNewRangePoints(from, to));
    done("points, one of them none", xmlXPtrNewRangePoints(from, one));
    done("a point and a node", xmlXPtrNewRangePointNode(from, item));
    done("a node and a point", xmlXPtrNewRangeNodePoint(title, to));
    done("a node and an object", xmlXPtrNewRangeNodeObject(title, nodes));
    done("copied", xmlXPathObjectCopy(from));
    xmlXPathFreeObject(from);
    xmlXPathFreeObject(to);
    done("a set of one", xmlXPtrNewLocationSetNodes(title, 0));
    done("a set of two", xmlXPtrNewLocationSetNodes(title, item));
    xmlXPathObjectPtr items = xmlXPathEval(X("//item"), c);
    done("a set of a set", xmlXPtrNewLocationSetNodeSet(items->nodesetval));
    xmlXPathFreeObject(items);

    xmlLocationSetPtr set = xmlXPtrLocationSetCreate(one), more = xmlXPtrLocationSetCreate(0);
    say("sets: %d %d, %d", set->locNr, more->locNr, set->locTab[0] == one);
    xmlXPtrLocationSetAdd(set, nodes);
    xmlXPtrLocationSetAdd(set, xmlXPtrNewCollapsedRange(title));
    say("added: %d", set->locNr);
    for (int i = 0; i < 12; ++i) xmlXPtrLocationSetAdd(more, xmlXPtrNewRange(title, i, item, i));
    say("many: %d, room %d", more->locNr, more->locMax >= more->locNr);
    xmlXPathObjectPtr out = more->locTab[3];
    xmlXPtrLocationSetDel(more, out);
    xmlXPathFreeObject(out);
    out = more->locTab[0];
    xmlXPtrLocationSetRemove(more, 0);
    xmlXPathFreeObject(out);
    xmlXPtrLocationSetRemove(more, 100);
    say("fewer: %d, from %d", more->locNr, more->locTab[0]->index);
    say("merged: %d", xmlXPtrLocationSetMerge(set, more) == set);
    more->locNr = 0;
    xmlXPtrFreeLocationSet(more);
    xmlXPathObjectPtr wrapped = xmlXPtrWrapLocationSet(set);
    object("wrapped", wrapped);
    done("copied", xmlXPathObjectCopy(wrapped));
    xmlXPathFreeObject(wrapped);
    nodes = xmlXPathEval(X("//item[@price > 3]"), c);
    wrapped = xmlXPtrNewLocationSetNodeSet(nodes->nodesetval);
    xmlNodePtr list = xmlXPtrBuildNodeList(wrapped);
    walk("a list of places", list);
    xmlFreeNodeList(list);
    xmlXPathFreeObject(wrapped);
    list = xmlXPtrBuildNodeList(nodes);
    walk("a list of nodes", list);
    xmlFreeNodeList(list);
    xmlXPathFreeObject(nodes);

    // Places in an expression.
    xmlXPathParserContextPtr p = xmlXPathNewParserContext(X("//item"), c);
    xmlXPathEvalExpr(p);
    xmlXPtrRangeToFunction(p, 1);
    stack("a range to", p);
    p->cur = p->base = X("[1]");
    valuePush(p, xmlXPtrNewLocationSetNodes(title, 0));
    xmlXPtrEvalRangePredicate(p);
    stack("a predicate of a range", p);
    p->cur = p->base = X("1]");
    xmlXPtrEvalRangePredicate(p);
    stack("not a predicate", p);
    p->cur = p->base = X("[1]");
    valuePush(p, xmlXPathNewFloat(1));
    xmlXPtrEvalRangePredicate(p);
    stack("not of a range", p);
    xmlXPathFreeParserContext(p);
    xmlXPathFreeContext(c);
}

// ---- places in the text of an expression

static void at_place(xmlXPathObjectPtr p) {
    if (!p) return say("  none");
    xmlChar *from = xmlGetNodePath(p->user), *to = p->user2 ? xmlGetNodePath(p->user2) : 0;
    if (p->type == XPATH_POINT) say("  %s %d", (const char*)from, p->index);
    else say("  %s %d to %s %d", (const char*)from, p->index, to ? (const char*)to : "none", p->index2);
    xmlFree(from);
    xmlFree(to);
}
static void brief(xmlXPathObjectPtr r) {
    if (!r) return say("  null");
    xmlLocationSetPtr set = r->type == XPATH_LOCATIONSET ? r->user : 0;
    if (!set) return object(" ", r);
    for (int i = 0; i < set->locNr; ++i) at_place(set->locTab[i]);
}
static int calls;
// Leaves its argument as its answer; every third time it asks another pointer
// with the same context meanwhile, and counts in it.
static void f_asks(xmlXPathParserContextPtr p, int n) {
    xmlChar* at = xmlGetNodePath(p->context->node);
    say("  asks: %d of type %d, at %d of %s, %d of %d, on %s", n, p->value ? (int)p->value->type : -1,
        (int)(p->cur - p->base), (const char*)p->base, p->context->proximityPosition, p->context->contextSize, (const char*)at);
    xmlFree(at);
    if (++calls % 3) return;
    xmlXPathObjectPtr r = xmlXPtrEval(X("xpointer(//item[count(//item) = 5][1]/range-to(//item[2]))"), p->context);
    brief(r);
    xmlXPathFreeObject(r);
}
static void f_places(xmlXPathParserContextPtr p, int n) {
    while (n--) xmlXPathFreeObject(valuePop(p));
    xmlLocationSetPtr set = xmlXPtrLocationSetCreate(0);
    for (xmlNodePtr k = xmlDocGetRootElement(p->context->doc)->children; k; k = k->next)
        xmlXPtrLocationSetAdd(set, xmlXPtrNewRange(k, 1, k, 2));
    valuePush(p, xmlXPtrWrapLocationSet(set));
}
static void f_count(xmlXPathParserContextPtr p, int n) {
    say("  counts %d", n);
    while (n--) xmlXPathFreeObject(valuePop(p));
    valuePush(p, xmlXPathNewFloat(2));
}
static xmlXPathFunction by_name(void* data, const xmlChar* name, const xmlChar* uri) {
    say("  asked for %s", (const char*)name);
    return xmlStrEqual(name, X("asks")) ? f_asks : xmlStrEqual(name, X("count")) ? f_count : 0;
}

static void places(void) {
    static const char* const kPointers[] = {
        // The functions, of each kind of node.
        "xpointer(range(/))", "xpointer(range-inside(/))", "xpointer(range(//@id))", "xpointer(range-inside(//@id))",
        "xpointer(range(//text()))", "xpointer(range-inside(//text()))", "xpointer(range(//comment()|//processing-instruction()))",
        "xpointer(range-inside(//comment()|//processing-instruction()))", "xpointer(range(//namespace::*))",
        "xpointer(range(range(//item)))", "xpointer(range-inside(range(//item)))", "xpointer(range(start-point(range(//item))))",
        "xpointer(range-inside(start-point(range(//b))))", "xpointer(start-point(//@id))", "xpointer(end-point(//@id))",
        "xpointer(start-point(range(//@id)))", "xpointer(end-point(range(//item)))", "xpointer(end-point(range-inside(//title/text())))",
        "xpointer(here())", "xpointer(range(here()))", "xpointer(here(1))", "xpointer(range())", "xpointer(range(1))",
        // Text.
        "xpointer(string-range(//text,'string'))", "xpointer(string-range(/,'shop'))", "xpointer(string-range(/,'shop',2))",
        "xpointer(string-range(/,'shop',1,0))", "xpointer(string-range(/,'shop',-1,3))", "xpointer(string-range(//item,'on',2,6))",
        "xpointer(string-range(//title,'shop',3,900))", "xpointer(string-range(//item[3],''))", "xpointer(string-range(//b,'',1,1))",
        "xpointer(string-range(//title,'nothing'))", "xpointer(string-range(//text,'g, a s'))",
        "xpointer(string-range(//item,'\xe3\x81\x84'))", "xpointer(string-range(//title,1))", "xpointer(string-range(//title,'sh','b'))",
        "xpointer(string-range('sh','sh'))", "xpointer(string-range(//title,'sh',1,2,3))", "xpointer(string-range(//title,'sh',0 div 0))",
        "xpointer(string-range(//title,'shop',2,-1 div 0))",
        // Sets of places where one of nodes might be.
        "xpointer(range(//item)[position()>1][1])", "xpointer((range(//item))[last()])", "xpointer(range(//b)[parent::item])",
        "xpointer(range(//item)[position()=last()-1])", "xpointer(//item[here()][2])", "xpointer(count(range(//item)))",
        "xpointer(range(//item)|//item)", "xpointer(range(//item)/b)", "xpointer(places())", "xpointer(places(1)[2])",
        "xpointer(places()/range-to(//b))", "xpointer(range(places()))", "xpointer($places)", "xpointer(range($places))",
        // From one to another.
        "xpointer(id('i1')/range-to(id('i3')))", "xpointer(id('i3')/range-to(id('i1')))", "xpointer(id('i1')/range-to(..))",
        "xpointer(//item/range-to(b))", "xpointer(id('i3')/preceding-sibling::*/range-to(following-sibling::*[1])[2])",
        "xpointer(//range-to(//b))", "xpointer(/range-to(//b))", "xpointer(range-to(//b)/range-to(//title))",
        "xpointer(//item/range-to(//b)/x)", "xpointer(//item/range-to(//b)[9][nothing()])",
        "xpointer( //item / range-to (  id('i2') ) )", "xpointer(//item/range-to('x'))", "xpointer(//none/range-to(//item))",
        "xpointer(//item/range-to(id('i4')/range-to(id('i5'))))",
        "xpointer(range(//item)/range-to(range(id('i4')/range-to(id('i5')))))", "xpointer(range(//item)/range-to(end-point(range(.))))",
        "xpointer(start-point(range(//item))/range-to(end-point(range(id('i3')))))", "xpointer(range(//item)/range-to(id('i5')))",
        "xpointer(//item/range-to(end-point(range(.))))", "xpointer((//item/range-to(id('i4')))[2])",
        "xpointer(//item[position()<3]/range-to(id('i4'))|//b)", "xpointer('x'/range-to(//b))", "xpointer(1 + //item/range-to(//b))",
        "xpointer(child :: shop/child :: item/range-to( self :: item ))", "xpointer(//item[2 div-1 < 0]/range-to(//b))",
        "xpointer(1.5e1 * 2 + count(//item) div 2 mod 2 - .5 = //b/range-to(//b))",
        "xpointer(//*[@id >= 1 or @id != 'i2']/range-to(//b))", "xpointer(//node()[self::processing-instruction('go')]/range-to(//b))",
        "xpointer(.//b/../range-to(//title))", "xpointer(//item/@range-to)", "xpointer(//item[.='range-to(']/range-to(//b))",
        // Not well written, or of nothing.
        "xpointer(//item/range-to(//b)[)", "xpointer(//item/range-to(//b)", "xpointer(//item/range-to())", "xpointer(//item/range-to)",
        "xpointer(//item/range-to(1+))", "xpointer(//item/range-to($none))", "xpointer(nothing()/range-to(//b))",
        "xpointer(shop/range-to(//b) ] )", "xpointer(shop range-to(//b))", "range-to(//b)", "here()",
        // Of more than one part, with brackets of the text's own.
        "xpointer(//none/range-to(//b))xpointer(//item[1]/range-to(//item[2]))", "xpointer(range(//none)) xpointer(//title)",
        "what(//title/range-to(//b)) xpointer(//b)", "xpointer(//none/range-to(//b)) more(", "xpointer(//none/range-to(//b)) 5",
        "element(/9) xpointer(//title/range-to(//b))", "xpointer(//title[.!='^)']/range-to(//b[.!='^(^^']))",
        // With the program's functions in them.
        "xpointer(//title/range-to(asks(//b)))", "xpointer(//item/range-to(asks(//b)))", "xpointer(asks(//item)/range-to(id('i4')))",
        "xpointer(range(//item)[asks(.)])", "xpointer(range(//item)[asks(range(.))][asks(.)])",
        "xpointer(//item[count(b) = 2]/range-to(//b))", "xpointer(//item/range-to(//item[count(.)]))"};
    static const char* const kAgain[] = {"range(//item)[2]", "//item/range-to(//b)", "range(//item)/range-to(asks(id('i4')))",
                                         "asks(//item)/range-to(id('i4'))", " //item/range-to(1+)", "//item/range-to($none)", "here()"};
    xmlDocPtr d = parse("<!DOCTYPE shop [<!ATTLIST item id ID #IMPLIED><!ENTITY e 'of the entity'>]><shop><title>a shop of shops</title>"
                        "<item id='i1'>one<b>two</b>shop</item><item id='i2'>three<!--shop--></item><item id='i3'/>"
                        "<text>half a st<i>ri</i>ng, a <![CDATA[string]]> and &e; str<?go string?>ing</text>"
                        "<group><item id='i4'>x<item id='i5'>\xe3\x81\x82\xe3\x81\x84</item></item></group></shop>");
    xmlNodePtr root = xmlDocGetRootElement(d), title = root->children;
    for (unsigned i = 0; i < sizeof kPointers / sizeof kPointers[0] + sizeof kAgain / sizeof kAgain[0]; ++i) {
        const unsigned by_hand = i - sizeof kPointers / sizeof kPointers[0];
        const int pointer = i < sizeof kPointers / sizeof kPointers[0];
        const char* const it = pointer ? kPointers[i] : kAgain[by_hand];
        xmlXPathContextPtr c = i % 5 ? xmlXPtrNewContext(d, title->next, root) : xmlXPtrNewContext(d, 0, 0);
        c->error = on_error;
        c->userData = "it";
        xmlXPathRegisterFunc(c, X("places"), f_places);
        xmlXPathRegisterVariable(c, X("places"), xmlXPtrNewLocationSetNodes(title, title->next));
        if (i % 2) xmlXPathRegisterFuncLookup(c, by_name, 0);
        else xmlXPathRegisterFunc(c, X("asks"), f_asks);
        calls = 1;
        say("%s", it);
        if (pointer) {
            xmlXPathObjectPtr r = xmlXPtrEval(X(it), c);
            brief(r);
            xmlXPathFreeObject(r);
        } else {
            // An expression by itself has `range-to` only where it is said to
            // be a pointer's.
            c->node = root;
            for (int as = 0; as < 2; ++as) {
                xmlXPathParserContextPtr p = xmlXPathNewParserContext(X(it), c);
                p->xptr = as;
                xmlXPathEvalExpr(p);
                say("  by hand: %d, at %d, %d values", p->error, (int)(p->cur - p->base), p->valueNr);
                if (!p->error) brief(p->value);
                xmlXPathFreeParserContext(p);
            }
        }
        say("  %d of %d", c->proximityPosition, c->contextSize);
        xmlXPathFreeContext(c);
    }

    // A place in a set of places, which one of the two libraries does not look
    // in. It is also the one that never comes back from a single letter, and
    // falls over a variable that is a set of places.
    xmlXPathContextPtr c = xmlXPtrNewContext(d, 0, 0);
    say("in places");
    xmlXPathObjectPtr r = xmlXPtrEval(X("xpointer(string-range(range(//title),'shop'))"), c);
    if (r) {
        xmlXPathRegisterVariable(c, X("places"), xmlXPtrNewLocationSetNodes(title, title->next));
        brief(r);
        static const char* const kMore[] = {"xpointer(string-range(//title,'s'))", "xpointer(string-range(//title/text(),'o',2,1)[2])",
                                            "xpointer($places[1])", "xpointer($places/range-to(//b))"};
        for (unsigned i = 0; i < sizeof kMore / sizeof kMore[0]; ++i) {
            say("%s", kMore[i]);
            xmlXPathObjectPtr more = xmlXPtrEval(X(kMore[i]), c);
            brief(more);
            xmlXPathFreeObject(more);
        }
    }
    xmlXPathFreeObject(r);
    xmlXPathFreeContext(c);
    xmlResetLastError();
    dump("the document after them", d);
    xmlFreeDoc(d);
}

void paths(void) {
    xmlDocPtr d = parse(kBooks);
    functions(d);
    values(d);
    by_hand(d);
    axes(d);
    sets(d);
    pointers(d);
    dump("the document after them", d);
    xmlFreeDoc(d);
    places();
}
