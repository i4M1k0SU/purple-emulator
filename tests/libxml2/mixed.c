#include "guest.h"

// A tree changed over and over by calls and by hand in no particular order,
// the same for each seed. What goes wrong when a mirror and its original part
// goes wrong some steps later, in a call that had nothing to do with it; no
// list of cases written down has them all.
static unsigned state;
static unsigned pick(unsigned n) {
    state = state * 1103515245u + 12345u;
    return (state >> 16) % n;
}

static xmlDocPtr doc;
static xmlNodePtr found[4096];
static int count;

static void gather(xmlNodePtr n) {
    for (; n; n = n->next) {
        if (count < 4096) found[count++] = n;
        if (n->type == XML_ELEMENT_NODE) gather(n->children);
    }
}
static xmlNodePtr any(void) {
    count = 0;
    gather(doc->children);
    return found[pick((unsigned)count)];
}
static xmlNodePtr any_element(void) {
    for (;;) {
        const xmlNodePtr n = any();
        if (n->type == XML_ELEMENT_NODE) return n;
    }
}
static int within(const xmlNode* n, const xmlNode* what) {
    for (; n; n = n->parent)
        if (n == what) return 1;
    return 0;
}
// Whether two texts stand side by side anywhere in it, which a copy joins in
// one version of libxml2 and not in the next: see copying() in trees.c.
static int side_by_side(const xmlNode* n) {
    if (n->type != XML_ELEMENT_NODE) return 0;
    for (const xmlNode* k = n->children; k; k = k->next)
        if ((k->type == XML_TEXT_NODE && k->next && k->next->type == XML_TEXT_NODE) || side_by_side(k)) return 1;
    return 0;
}
static const xmlChar* name(void) {
    static const char* const kNames[] = {"a", "b", "item", "title", "x"};
    return X(kNames[pick(5)]);
}
static const char* words(void) {
    static const char* const kWords[] = {"one", "two & three", "", "<four>", "f\xc3\xafve", "a longer run of text than the others"};
    return kWords[pick(6)];
}

// A node taken out and put in with nothing but its links.
static void out_by_hand(xmlNodePtr n) {
    if (n->prev) n->prev->next = n->next;
    else if (n->parent) n->parent->children = n->next;
    if (n->next) n->next->prev = n->prev;
    else if (n->parent) n->parent->last = n->prev;
    n->parent = n->next = n->prev = 0;
}
static void in_by_hand(xmlNodePtr parent, xmlNodePtr n) {
    n->parent = parent;
    n->prev = parent->last;
    if (parent->last) parent->last->next = n;
    else parent->children = n;
    parent->last = n;
}

// What a program does after it moved a node: without it, the node goes on
// naming a namespace of where it was, which goes away with that.
static void settled(xmlNodePtr n) {
    if (n->type == XML_ELEMENT_NODE) xmlReconciliateNs(doc, n);
}

static const char* step(void) {
    const xmlNodePtr root = xmlDocGetRootElement(doc), n = any(), e = any_element();
    switch (pick(27)) {
        case 0: xmlNewChild(e, 0, name(), 0); return "NewChild";
        case 1: xmlNewTextChild(e, 0, name(), X(words())); return "NewTextChild";
        case 2: {
            const xmlNodePtr made = xmlNewNode(0, name());
            if (n != root) xmlAddNextSibling(n, made);
            else xmlAddChild(root, made);
            return "AddNextSibling";
        }
        case 3: {
            const xmlNodePtr made = xmlNewDocText(doc, X(words()));
            if (n != root) xmlAddPrevSibling(n, made);
            else xmlAddChild(root, made);
            return "AddPrevSibling of text";
        }
        case 4:
        case 5:
            if (n == root || count < 12) return "nothing";
            xmlUnlinkNode(n);
            xmlFreeNode(n);
            return "FreeNode";
        case 6:
            if (n == root || within(e, n)) return "nothing";
            xmlUnlinkNode(n);
            settled(xmlAddChild(e, n));
            return "moved";
        case 7:
            if (n == root || within(e, n)) return "nothing";
            out_by_hand(n);
            in_by_hand(e, n);
            settled(n);
            return "moved by hand";
        case 8:
            if (n == root || count < 12) return "nothing";
            out_by_hand(n);
            xmlFreeNode(n);
            return "taken out by hand and freed";
        case 9: xmlSetProp(e, name(), X(words())); return "SetProp";
        case 10: xmlUnsetProp(e, name()); return "UnsetProp";
        case 11:
            if (e->properties) xmlRemoveProp(e->properties);
            return "RemoveProp";
        case 12:
            if (n->type == XML_TEXT_NODE && n->content && *n->content) n->content[0] = '!';
            return "a letter by hand";
        case 13: xmlNodeSetName(e, name()); return "NodeSetName";
        case 14:
            if (n->type != XML_ELEMENT_NODE) xmlNodeSetContent(n, X("set"));
            else xmlNodeAddContent(n, X("added"));
            return "content";
        case 15: e->ns = root->nsDef; return "a namespace by hand";
        case 16: e->ns = 0; return "none by hand";
        case 17: xmlSetNs(e, root->nsDef ? root->nsDef->next : 0); return "SetNs";
        case 18: {
            if (side_by_side(e)) return "nothing";
            const xmlNodePtr copy = xmlCopyNode(e, 1);
            if (count < 400) xmlAddChild(root, copy);
            else xmlFreeNode(copy);
            return "a copy";
        }
        case 19: {
            if (n == root || count < 12) return "nothing";
            xmlReplaceNode(n, xmlNewNode(0, name()));
            xmlFreeNode(n);
            return "ReplaceNode";
        }
        case 20: {
            xmlChar* s = xmlNodeGetContent(e);
            const int long_is = xmlStrlen(s);
            xmlFree(s);
            return long_is > 40 ? "a long content" : "a short content";
        }
        case 21: {
            const xmlXPathContextPtr c = xmlXPathNewContext(doc);
            const xmlXPathObjectPtr r = xmlXPathEval(X("//item|//title/text()"), c);
            for (int i = 0; i < r->nodesetval->nodeNr; ++i) r->nodesetval->nodeTab[i]->_private = (void*)(size_t)(i + 1);
            say("  found %d", r->nodesetval->nodeNr);
            xmlXPathFreeObject(r);
            xmlXPathFreeContext(c);
            return "xpath";
        }
        case 22: {
            // An attribute's value, by its node.
            if (!e->properties || !e->properties->children) return "nothing";
            const xmlNodePtr value = e->properties->children;
            xmlFree(value->content);
            value->content = xmlStrdup(X("by hand"));
            return "a value by hand";
        }
        case 23: {
            // The children of one handed to another, all at once.
            const xmlNodePtr from = any_element();
            if (from == e || within(e, from) || !from->children) return "nothing";
            const xmlNodePtr first = from->children, last = from->last;
            for (xmlNodePtr k = first; k; k = k->next) k->parent = e;
            if (e->last) e->last->next = first;
            else e->children = first;
            first->prev = e->last;
            e->last = last;
            from->children = from->last = 0;
            settled(e);
            return "children handed over by hand";
        }
        case 25: {
            in_by_hand(e, taken_out("<m xmlns:q='urn:q' q:k='v'><n>w</n>x</m>", doc, (int)pick(2)));
            return "an element made of a string";
        }
        case 24: xmlTextMerge(0, 0); xmlReconciliateNs(doc, root); return "ReconciliateNs";
        default: xmlNewNsProp(e, root->nsDef, X("n"), X(words())); xmlUnsetNsProp(e, root->nsDef, X("n")); return "NewNsProp";
    }
}

static unsigned sum(const xmlChar* s) {
    unsigned h = 5381;
    while (*s) h = h * 33 + *s++;
    return h;
}

void mixed(void) {
    for (unsigned seed = 1; seed <= SEEDS; ++seed) {
        state = seed;
        doc = parse("<a xmlns='urn:d' xmlns:p='urn:p'><item id='1'>one<b/></item><p:item id='2'><title>two</title></p:item><!--c--></a>");
        say("seed %u", seed);
        for (int i = 0; i < 300; ++i) {
            const char* did = step();
            xmlChar* s = 0;
            int n = 0;
            xmlDocDumpMemory(doc, &s, &n);
            count = 0;
            gather(doc->children);
            say("%d %s: %d nodes, %d bytes, %08x", i, did, count, n, s ? sum(s) : 0);
            if (s) xmlFree(s);
            if (i % 100 == 99 || TREES) walk("the tree", doc);
        }
        xmlFreeDoc(doc);
    }
}
