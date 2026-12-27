#include "guest.h"

// What the Objective-C wrappers of the time did with the structs themselves,
// where libxml2 had no function for it or theirs was quicker.

static xmlNodePtr root_of(xmlDocPtr d) { return xmlDocGetRootElement(d); }

// A namespace taken from the element that declares it and given to another.
static void moved_namespace(void) {
    xmlDocPtr d = parse("<a><b xmlns:p='urn:p' xmlns:q='urn:q' p:x='1'><p:c/></b><d/></a>");
    xmlNodePtr b = root_of(d)->children, last = b->next;
    xmlNsPtr p = b->nsDef;
    b->nsDef = p->next;
    p->next = 0;
    last->nsDef = p;
    last->ns = p;
    walk("a declaration moved to another element", d);
    dump("...written", d);
    place("...found from there", xmlSearchNs(d, last, X("p")));
    place("...and not from where it was", xmlSearchNs(d, b->children, X("p")));
    // One of its own, put first in the list.
    xmlNsPtr made = xmlNewNs(0, X("urn:m"), X("m"));
    made->next = b->nsDef;
    b->nsDef = made;
    b->ns = made;
    dump("a declaration made for no element and hung by hand", d);
    xmlFreeDoc(d);
}

// Every reference to a namespace cleared before its declaration is freed.
static void cleared_namespace(void) {
    xmlDocPtr d = parse("<a xmlns='urn:a'><b x='1'/><c/></a>");
    xmlNodePtr a = root_of(d);
    xmlNsPtr ns = a->nsDef;
    a->ns = 0;
    for (xmlNodePtr n = a->children; n; n = n->next) n->ns = 0;
    a->nsDef = 0;
    xmlFreeNs(ns);
    dump("a namespace cleared and freed", d);
    xmlFreeDoc(d);
}

// A child linked in without a function, and one taken out.
static void linked_by_hand(void) {
    xmlDocPtr d = parse("<a><b/><c/><d/></a>");
    xmlNodePtr a = root_of(d), b = a->children, c = b->next, e = xmlNewDocNode(d, 0, X("new"), X("t"));
    e->parent = a;
    e->prev = b;
    e->next = c;
    b->next = e;
    c->prev = e;
    walk("a node linked in", d);
    owned("...is in what is read", xmlNodeGetContent(a));
    dump("...and written", d);
    c->prev->next = c->next;
    c->next->prev = c->prev;
    c->next = c->prev = c->parent = 0;
    dump("one taken out", d);
    walk("...by itself", c);
    xmlFreeNode(c);
    // The first and the last, whose links are the parent's.
    xmlNodePtr last = a->last;
    a->last = last->prev;
    last->prev->next = 0;
    last->prev = last->parent = 0;
    a->children->prev = last;
    last->next = a->children;
    last->parent = a;
    a->children = last;
    walk("the last made the first", d);
    dump("...written", d);
    xmlFreeDoc(d);
}

// A tree cut from its document by hand, then freed on its own.
static void cut_out(void) {
    xmlDocPtr d = parse("<a><b><c>text</c></b></a>");
    xmlNodePtr a = root_of(d), b = a->children;
    a->children = a->last = 0;
    b->parent = 0;
    dump("a branch cut off", d);
    xmlFreeDoc(d);
    // What it was the child of is gone; the branch still says so.
    say("the branch's name is %s", b->name);
    b->doc = 0;
    b->children->doc = 0;
    b->children->children->doc = 0;
    owned("its text", xmlNodeGetContent(b));
    xmlFreeNode(b);
}

// Text written over, in place and by a string of the caller's.
static void written_text(void) {
    xmlDocPtr d = parse("<a><b>first</b><c>second</c></a>");
    xmlNodePtr t = root_of(d)->children->children, u = root_of(d)->last->children;
    t->content[0] = 'F';
    xmlFree(u->content);
    u->content = xmlStrdup(X("another & longer one than it was"));
    owned("text written in place", xmlNodeGetContent(root_of(d)->children));
    dump("...and by another string", d);
    // An element's name.
    xmlNodePtr b = root_of(d)->children;
    b->name = xmlStrdup(X("renamed"));
    dump("a name of the caller's", d);
    xmlFreeDoc(d);
}

// What a document says of itself.
static void of_the_document(void) {
    xmlDocPtr d = parse("<a>\xc3\xa9</a>");
    if (d->encoding) xmlFree((void*)d->encoding);
    d->encoding = xmlStrdup(X("ISO-8859-1"));
    d->standalone = 1;
    dump("an encoding and standalone set", d);
    xmlFree((void*)d->encoding);
    d->encoding = 0;
    d->standalone = -2;
    dump("...and taken away", d);
    d->URL = xmlStrdup(X("http://example.net/x/y.xml"));
    owned("a base by the URL set", xmlNodeGetBase(d, root_of(d)));
    xmlFreeDoc(d);
}

// _private is the program's own, on every kind of struct, and stays through
// whatever is done to the tree.
static void kept_words(void) {
    xmlDocPtr d = parse("<a x='1' xmlns:p='urn:p'><b/>t</a>");
    xmlNodePtr a = root_of(d);
    d->_private = (void*)0x11;
    a->_private = (void*)0x22;
    a->properties->_private = (void*)0x33;
    a->nsDef->_private = (void*)0x44;
    a->children->_private = (void*)0x55;
    xmlSetProp(a, X("x"), X("2"));
    xmlSetProp(a, X("y"), X("3"));
    xmlAddChild(a, xmlNewNode(0, X("c")));
    xmlNodePtr b = a->children;
    xmlUnlinkNode(b);
    xmlAddChild(a, b);
    say("_private: %p %p %p %p %p", d->_private, a->_private, a->properties->_private, a->nsDef->_private, b->_private);
    say("a new node's: %p", a->last->prev->_private);
    // As a wrapper does: one object for a node, found again from it.
    for (xmlNodePtr n = a->children; n; n = n->next) n->_private = n;
    xmlNodePtr n = xmlLastElementChild(a);
    say("an object found from its node: %d", n->_private == n);
    xmlFreeDoc(d);
}

// An attribute's struct, its value's text node and its order.
static void attributes(void) {
    xmlDocPtr d = parse("<a one='1' two='2' three='3'/>");
    xmlNodePtr a = root_of(d);
    xmlAttrPtr one = a->properties, two = one->next, three = two->next;
    xmlFree(two->children->content);
    two->children->content = xmlStrdup(X("22"));
    a->properties = three;
    three->prev = 0;
    three->next = one;
    one->prev = three;
    two->next = 0;
    walk("attributes in another order", d);
    owned("...a value written over", xmlGetProp(a, X("two")));
    dump("...written", d);
    xmlFreeDoc(d);
}

// A node freed while its parent still points at it, which the program puts
// right afterwards; and the callback-free way of walking while deleting.
static void deleting(void) {
    xmlDocPtr d = parse("<a><b/><c/><b/><b/><c/></a>");
    xmlNodePtr a = root_of(d);
    for (xmlNodePtr n = a->children, next; n; n = next) {
        next = n->next;
        if (xmlStrcmp(n->name, X("b"))) continue;
        xmlUnlinkNode(n);
        xmlFreeNode(n);
    }
    walk("every other one deleted", d);
    // Unlinked by hand, the freed one's neighbours corrected first.
    xmlNodePtr c = a->children;
    a->children = c->next;
    c->next->prev = 0;
    xmlFreeNode(c);
    walk("...and another", d);
    xmlFreeNodeList(a->children);
    a->children = a->last = 0;
    walk("...and the rest", d);
    xmlNodeSetContent(a, X("something"));
    dump("...and written to", d);
    xmlFreeDoc(d);
}

// Nodes that outlive their document, and a document put together from them.
static void outliving(void) {
    xmlDocPtr d = parse("<a><b id='1'><c/>text</b></a>"), e = xmlNewDoc(X("1.0"));
    xmlNodePtr b = root_of(d)->children;
    xmlUnlinkNode(b);
    xmlDocSetRootElement(e, b);
    xmlFreeDoc(d);
    walk("a node of a document that is gone", e);
    dump("...written", e);
    xmlFreeDoc(e);
}

// What an Objective-C wrapper does for an element made of a string: a document
// is parsed for it, the element taken out by hand, and the document freed with
// no call in between that would have looked at the element.
static void belongs_to(xmlNodePtr n, xmlDocPtr d) {
    for (; n; n = n->next) {
        n->doc = d;
        for (xmlAttrPtr a = n->type == XML_ELEMENT_NODE ? n->properties : 0; a; a = a->next) {
            a->doc = d;
            for (xmlNodePtr c = a->children; c; c = c->next) c->doc = d;
        }
        if (n->type == XML_ELEMENT_NODE) belongs_to(n->children, d);
    }
}
xmlNodePtr taken_out(const char* source, xmlDocPtr to, int links) {
    // With names of its own: the dictionary of a document goes with it.
    xmlDocPtr d = xmlReadMemory(source, (int)strlen(source), 0, 0, XML_PARSE_NODICT);
    const xmlNodePtr e = root_of(d);
    d->children = d->last = 0;
    if (links) {
        e->parent = e->next = e->prev = 0;
        belongs_to(e, to);
    }
    xmlFreeDoc(d);
    if (!links) {
        e->parent = e->next = e->prev = 0;
        belongs_to(e, to);
    }
    return e;
}
static void made_of_a_string(void) {
    const char* const source = "<e xmlns:p='urn:p' k='v' p:j='w'><p:in>text</p:in><!--c--></e>";
    for (int links = 0; links < 2; ++links) {
        xmlNodePtr e = taken_out(source, 0, links);
        walk("an element whose document is gone", e);
        xmlDocPtr d = xmlNewDoc(X("1.0"));
        xmlDocSetRootElement(d, e);
        dump("...in one of its own", d);
        // Put into another by hand, which says so in every node.
        xmlNodePtr f = taken_out(source, d, links);
        f->parent = e;
        f->prev = e->last;
        e->last->next = f;
        e->last = f;
        walk("...with another in it", d);
        dump("...written", d);
        xmlUnlinkNode(f);
        xmlFreeNode(f);
        xmlFreeDoc(d);
        xmlFreeNode(taken_out(source, 0, links));
    }
}

// A global that is a pointer to a struct the program fills by itself.
static void node_on_the_stack(void) {
    xmlDocPtr d = parse("<a><b/></a>");
    xmlNs ns;
    memset(&ns, 0, sizeof ns);
    ns.type = XML_NAMESPACE_DECL;
    ns.href = X("urn:stack");
    ns.prefix = X("s");
    xmlNodePtr b = root_of(d)->children;
    b->ns = &ns;
    dump("a namespace on the stack", d);
    b->ns = 0;
    xmlNode n;
    memset(&n, 0, sizeof n);
    n.type = XML_TEXT_NODE;
    n.name = xmlStringText;
    n.content = xmlStrdup(X("on the stack"));
    owned("the content of a node on the stack", xmlNodeGetContent(&n));
    xmlFree(n.content);
    xmlFreeDoc(d);
}

void edits(void) {
    moved_namespace();
    cleared_namespace();
    linked_by_hand();
    cut_out();
    written_text();
    of_the_document();
    kept_words();
    attributes();
    deleting();
    outliving();
    made_of_a_string();
    node_on_the_stack();
}
