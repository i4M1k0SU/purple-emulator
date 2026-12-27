// Part of core/src/bridge/xml_bridge.mm: libxml2's structures as a 32-bit guest lays them out, and what the bridge keeps of a session.

namespace ios32 {

namespace {

// ---- the guest's layouts
//
// libxml2's public structs with four-byte pointers and longs, as its headers
// of 2.9 declare them. Every member is a word except `line` and `extra` at the
// end of a node, which are two halves of one in the same order on both sides
// and travel as one. tests/libxml2/layout.c asserts each number here against
// the headers, compiled for armv7.

// What a mirrored struct is. A Free one is a place whose struct the host freed.
enum class Kind : uint8_t { Free, Node, Attr, Ns, Doc, Dtd, Entity, Element, Attribute };

constexpr uint32_t bitOf(Kind k) { return 1u << static_cast<unsigned>(k); }
// Which kinds a link may name. The host dereferences a link as the type its
// field has, so a word that names another kind is no link at all.
constexpr uint32_t kNsOnly = bitOf(Kind::Ns);
constexpr uint32_t kAttrOnly = bitOf(Kind::Attr);
constexpr uint32_t kDocOnly = bitOf(Kind::Doc);
constexpr uint32_t kDtdOnly = bitOf(Kind::Dtd);
constexpr uint32_t kEntityOnly = bitOf(Kind::Entity);
constexpr uint32_t kAttributeOnly = bitOf(Kind::Attribute);
// xmlNode *, which the headers use for everything that begins as one does. A
// namespace is among them for a node set and for the `next` of a namespace in
// one, which is the element it was found on.
constexpr uint32_t kAnyNode = bitOf(Kind::Node) | bitOf(Kind::Attr) | bitOf(Kind::Doc) | bitOf(Kind::Dtd) |
                              bitOf(Kind::Entity) | bitOf(Kind::Element) | bitOf(Kind::Attribute);

// How one field crosses.
enum class As : uint8_t {
    Int,      // four bytes, the same on both sides
    Long,     // a long: eight bytes on the host, four on the guest
    Link,     // a pointer to another mirrored struct
    Text,     // a C string, copied
    Table,    // a pointer to something opaque: a word that is not null
    Dict,     // the dictionary, which a guest may ask for a string by
    Content,  // an element declaration's content model, copied and not read back
    Values,   // an attribute declaration's enumeration, copied and not read back
};

struct Field {
    uint16_t at;        // the guest's offset
    As as;
    uint16_t host;      // the host's
    uint8_t text = 0;   // which of the struct's strings
    uint16_t kinds = 0; // what a Link may name
    bool writable = true;
};

#define IOS32_XML_FIELD(type, at, as, member, ...) \
    Field { at, As::as, static_cast<uint16_t>(offsetof(type, member)), ##__VA_ARGS__ }

// `doc` comes first in each, because whose dictionary a string is in is asked
// of it. What a table does not list is the guest's own and never crosses:
// _private and psvi, which hold guest pointers, and the padding.
constexpr Field kNodeFields[] = {
    IOS32_XML_FIELD(xmlNode, 32, Link, doc, 0, kDocOnly),
    IOS32_XML_FIELD(xmlNode, 4, Int, type),
    IOS32_XML_FIELD(xmlNode, 8, Text, name, 0),
    IOS32_XML_FIELD(xmlNode, 12, Link, children, 0, kAnyNode),
    IOS32_XML_FIELD(xmlNode, 16, Link, last, 0, kAnyNode),
    IOS32_XML_FIELD(xmlNode, 20, Link, parent, 0, kAnyNode),
    IOS32_XML_FIELD(xmlNode, 24, Link, next, 0, kAnyNode),
    IOS32_XML_FIELD(xmlNode, 28, Link, prev, 0, kAnyNode),
    IOS32_XML_FIELD(xmlNode, 36, Link, ns, 0, kNsOnly),
    IOS32_XML_FIELD(xmlNode, 40, Text, content, 1),
    IOS32_XML_FIELD(xmlNode, 44, Link, properties, 0, kAttrOnly),
    IOS32_XML_FIELD(xmlNode, 48, Link, nsDef, 0, kNsOnly),
    IOS32_XML_FIELD(xmlNode, 56, Int, line),
};
constexpr Field kAttrFields[] = {
    IOS32_XML_FIELD(xmlAttr, 32, Link, doc, 0, kDocOnly),
    IOS32_XML_FIELD(xmlAttr, 4, Int, type, 0, 0, false),
    IOS32_XML_FIELD(xmlAttr, 8, Text, name, 0),
    IOS32_XML_FIELD(xmlAttr, 12, Link, children, 0, kAnyNode),
    IOS32_XML_FIELD(xmlAttr, 16, Link, last, 0, kAnyNode),
    IOS32_XML_FIELD(xmlAttr, 20, Link, parent, 0, kAnyNode),
    IOS32_XML_FIELD(xmlAttr, 24, Link, next, 0, kAttrOnly),
    IOS32_XML_FIELD(xmlAttr, 28, Link, prev, 0, kAttrOnly),
    IOS32_XML_FIELD(xmlAttr, 36, Link, ns, 0, kNsOnly),
    IOS32_XML_FIELD(xmlAttr, 40, Int, atype),
};
constexpr Field kNsFields[] = {
    IOS32_XML_FIELD(xmlNs, 0, Link, next, 0, kNsOnly | kAnyNode),
    IOS32_XML_FIELD(xmlNs, 4, Int, type, 0, 0, false),
    IOS32_XML_FIELD(xmlNs, 8, Text, href, 0),
    IOS32_XML_FIELD(xmlNs, 12, Text, prefix, 1),
    IOS32_XML_FIELD(xmlNs, 20, Link, context, 0, kDocOnly),
};
constexpr Field kDocFields[] = {
    IOS32_XML_FIELD(xmlDoc, 32, Link, doc, 0, kDocOnly),
    IOS32_XML_FIELD(xmlDoc, 4, Int, type),
    IOS32_XML_FIELD(xmlDoc, 8, Text, name, 0),
    IOS32_XML_FIELD(xmlDoc, 12, Link, children, 0, kAnyNode),
    IOS32_XML_FIELD(xmlDoc, 16, Link, last, 0, kAnyNode),
    IOS32_XML_FIELD(xmlDoc, 20, Link, parent, 0, kAnyNode),
    IOS32_XML_FIELD(xmlDoc, 24, Link, next, 0, kAnyNode),
    IOS32_XML_FIELD(xmlDoc, 28, Link, prev, 0, kAnyNode),
    IOS32_XML_FIELD(xmlDoc, 36, Int, compression),
    IOS32_XML_FIELD(xmlDoc, 40, Int, standalone),
    IOS32_XML_FIELD(xmlDoc, 44, Link, intSubset, 0, kDtdOnly),
    IOS32_XML_FIELD(xmlDoc, 48, Link, extSubset, 0, kDtdOnly),
    IOS32_XML_FIELD(xmlDoc, 52, Link, oldNs, 0, kNsOnly),
    IOS32_XML_FIELD(xmlDoc, 56, Text, version, 1),
    IOS32_XML_FIELD(xmlDoc, 60, Text, encoding, 2),
    IOS32_XML_FIELD(xmlDoc, 64, Table, ids),
    IOS32_XML_FIELD(xmlDoc, 68, Table, refs),
    IOS32_XML_FIELD(xmlDoc, 72, Text, URL, 3),
    IOS32_XML_FIELD(xmlDoc, 76, Int, charset),
    IOS32_XML_FIELD(xmlDoc, 80, Dict, dict),
    IOS32_XML_FIELD(xmlDoc, 88, Int, parseFlags),
    IOS32_XML_FIELD(xmlDoc, 92, Int, properties),
};
constexpr Field kDtdFields[] = {
    IOS32_XML_FIELD(xmlDtd, 32, Link, doc, 0, kDocOnly),
    IOS32_XML_FIELD(xmlDtd, 4, Int, type, 0, 0, false),
    IOS32_XML_FIELD(xmlDtd, 8, Text, name, 0),
    IOS32_XML_FIELD(xmlDtd, 12, Link, children, 0, kAnyNode),
    IOS32_XML_FIELD(xmlDtd, 16, Link, last, 0, kAnyNode),
    IOS32_XML_FIELD(xmlDtd, 20, Link, parent, 0, kDocOnly),
    IOS32_XML_FIELD(xmlDtd, 24, Link, next, 0, kAnyNode),
    IOS32_XML_FIELD(xmlDtd, 28, Link, prev, 0, kAnyNode),
    IOS32_XML_FIELD(xmlDtd, 36, Table, notations),
    IOS32_XML_FIELD(xmlDtd, 40, Table, elements),
    IOS32_XML_FIELD(xmlDtd, 44, Table, attributes),
    IOS32_XML_FIELD(xmlDtd, 48, Table, entities),
    IOS32_XML_FIELD(xmlDtd, 52, Text, ExternalID, 1),
    IOS32_XML_FIELD(xmlDtd, 56, Text, SystemID, 2),
    IOS32_XML_FIELD(xmlDtd, 60, Table, pentities),
};
constexpr Field kEntityFields[] = {
    IOS32_XML_FIELD(xmlEntity, 32, Link, doc, 0, kDocOnly),
    IOS32_XML_FIELD(xmlEntity, 4, Int, type, 0, 0, false),
    IOS32_XML_FIELD(xmlEntity, 8, Text, name, 0),
    IOS32_XML_FIELD(xmlEntity, 12, Link, children, 0, kAnyNode),
    IOS32_XML_FIELD(xmlEntity, 16, Link, last, 0, kAnyNode),
    IOS32_XML_FIELD(xmlEntity, 20, Link, parent, 0, kDtdOnly),
    IOS32_XML_FIELD(xmlEntity, 24, Link, next, 0, kAnyNode),
    IOS32_XML_FIELD(xmlEntity, 28, Link, prev, 0, kAnyNode),
    IOS32_XML_FIELD(xmlEntity, 36, Text, orig, 1),
    IOS32_XML_FIELD(xmlEntity, 40, Text, content, 2),
    IOS32_XML_FIELD(xmlEntity, 44, Int, length),
    IOS32_XML_FIELD(xmlEntity, 48, Int, etype, 0, 0, false),
    IOS32_XML_FIELD(xmlEntity, 52, Text, ExternalID, 3),
    IOS32_XML_FIELD(xmlEntity, 56, Text, SystemID, 4),
    IOS32_XML_FIELD(xmlEntity, 60, Link, nexte, 0, kEntityOnly),
    IOS32_XML_FIELD(xmlEntity, 64, Text, URI, 5),
    IOS32_XML_FIELD(xmlEntity, 68, Int, owner, 0, 0, false),
    IOS32_XML_FIELD(xmlEntity, 72, Int, checked, 0, 0, false),
};
constexpr Field kElementFields[] = {
    IOS32_XML_FIELD(xmlElement, 32, Link, doc, 0, kDocOnly),
    IOS32_XML_FIELD(xmlElement, 4, Int, type, 0, 0, false),
    IOS32_XML_FIELD(xmlElement, 8, Text, name, 0),
    IOS32_XML_FIELD(xmlElement, 12, Link, children, 0, kAnyNode),
    IOS32_XML_FIELD(xmlElement, 16, Link, last, 0, kAnyNode),
    IOS32_XML_FIELD(xmlElement, 20, Link, parent, 0, kDtdOnly),
    IOS32_XML_FIELD(xmlElement, 24, Link, next, 0, kAnyNode),
    IOS32_XML_FIELD(xmlElement, 28, Link, prev, 0, kAnyNode),
    IOS32_XML_FIELD(xmlElement, 36, Int, etype, 0, 0, false),
    IOS32_XML_FIELD(xmlElement, 40, Content, content),
    IOS32_XML_FIELD(xmlElement, 44, Link, attributes, 0, kAttributeOnly),
    IOS32_XML_FIELD(xmlElement, 48, Text, prefix, 1),
};
constexpr Field kAttributeFields[] = {
    IOS32_XML_FIELD(xmlAttribute, 32, Link, doc, 0, kDocOnly),
    IOS32_XML_FIELD(xmlAttribute, 4, Int, type, 0, 0, false),
    IOS32_XML_FIELD(xmlAttribute, 8, Text, name, 0),
    IOS32_XML_FIELD(xmlAttribute, 12, Link, children, 0, kAnyNode),
    IOS32_XML_FIELD(xmlAttribute, 16, Link, last, 0, kAnyNode),
    IOS32_XML_FIELD(xmlAttribute, 20, Link, parent, 0, kDtdOnly),
    IOS32_XML_FIELD(xmlAttribute, 24, Link, next, 0, kAnyNode),
    IOS32_XML_FIELD(xmlAttribute, 28, Link, prev, 0, kAnyNode),
    IOS32_XML_FIELD(xmlAttribute, 36, Link, nexth, 0, kAttributeOnly),
    IOS32_XML_FIELD(xmlAttribute, 40, Int, atype, 0, 0, false),
    IOS32_XML_FIELD(xmlAttribute, 44, Int, def, 0, 0, false),
    IOS32_XML_FIELD(xmlAttribute, 48, Text, defaultValue, 1),
    IOS32_XML_FIELD(xmlAttribute, 52, Values, tree),
    IOS32_XML_FIELD(xmlAttribute, 56, Text, prefix, 2),
    IOS32_XML_FIELD(xmlAttribute, 60, Text, elem, 3),
};
// The parser's context. Its stacks, its input's buffer and the tables it keeps
// for itself (nameTab, spaceTab, nsTab, atts, pushTab) are not here: what a
// guest is told of them is null. The first five words, `input` and `inputTab`,
// `nodeTab`, vctxt's callbacks and lastError are written by hand; see Ctxt.
constexpr Field kCtxtFields[] = {
    IOS32_XML_FIELD(xmlParserCtxt, 8, Link, myDoc, 0, kDocOnly),
    IOS32_XML_FIELD(xmlParserCtxt, 12, Int, wellFormed),
    IOS32_XML_FIELD(xmlParserCtxt, 16, Int, replaceEntities),
    IOS32_XML_FIELD(xmlParserCtxt, 20, Text, version, 0),
    IOS32_XML_FIELD(xmlParserCtxt, 24, Text, encoding, 1),
    IOS32_XML_FIELD(xmlParserCtxt, 28, Int, standalone),
    IOS32_XML_FIELD(xmlParserCtxt, 32, Int, html, 0, 0, false),
    IOS32_XML_FIELD(xmlParserCtxt, 40, Int, inputNr, 0, 0, false),
    IOS32_XML_FIELD(xmlParserCtxt, 44, Int, inputMax, 0, 0, false),
    IOS32_XML_FIELD(xmlParserCtxt, 52, Link, node, 0, kAnyNode),
    IOS32_XML_FIELD(xmlParserCtxt, 56, Int, nodeNr, 0, 0, false),
    IOS32_XML_FIELD(xmlParserCtxt, 60, Int, nodeMax, 0, 0, false),
    IOS32_XML_FIELD(xmlParserCtxt, 68, Int, record_info),
    IOS32_XML_FIELD(xmlParserCtxt, 84, Int, errNo),
    IOS32_XML_FIELD(xmlParserCtxt, 88, Int, hasExternalSubset),
    IOS32_XML_FIELD(xmlParserCtxt, 92, Int, hasPErefs),
    IOS32_XML_FIELD(xmlParserCtxt, 96, Int, external),
    IOS32_XML_FIELD(xmlParserCtxt, 100, Int, valid),
    IOS32_XML_FIELD(xmlParserCtxt, 104, Int, validate),
    IOS32_XML_FIELD(xmlParserCtxt, 144, Int, vctxt.valid),
    IOS32_XML_FIELD(xmlParserCtxt, 172, Int, instate),
    IOS32_XML_FIELD(xmlParserCtxt, 176, Int, token),
    IOS32_XML_FIELD(xmlParserCtxt, 180, Text, directory, 2),
    IOS32_XML_FIELD(xmlParserCtxt, 184, Text, name, 3, 0, false),
    IOS32_XML_FIELD(xmlParserCtxt, 188, Int, nameNr, 0, 0, false),
    IOS32_XML_FIELD(xmlParserCtxt, 192, Int, nameMax, 0, 0, false),
    IOS32_XML_FIELD(xmlParserCtxt, 200, Long, nbChars, 0, 0, false),
    IOS32_XML_FIELD(xmlParserCtxt, 204, Long, checkIndex, 0, 0, false),
    IOS32_XML_FIELD(xmlParserCtxt, 208, Int, keepBlanks),
    IOS32_XML_FIELD(xmlParserCtxt, 212, Int, disableSAX),
    IOS32_XML_FIELD(xmlParserCtxt, 216, Int, inSubset),
    IOS32_XML_FIELD(xmlParserCtxt, 220, Text, intSubName, 4, 0, false),
    IOS32_XML_FIELD(xmlParserCtxt, 224, Text, extSubURI, 5, 0, false),
    IOS32_XML_FIELD(xmlParserCtxt, 228, Text, extSubSystem, 6, 0, false),
    IOS32_XML_FIELD(xmlParserCtxt, 236, Int, spaceNr, 0, 0, false),
    IOS32_XML_FIELD(xmlParserCtxt, 240, Int, spaceMax, 0, 0, false),
    IOS32_XML_FIELD(xmlParserCtxt, 248, Int, depth, 0, 0, false),
    IOS32_XML_FIELD(xmlParserCtxt, 256, Int, charset),
    IOS32_XML_FIELD(xmlParserCtxt, 260, Int, nodelen, 0, 0, false),
    IOS32_XML_FIELD(xmlParserCtxt, 264, Int, nodemem, 0, 0, false),
    IOS32_XML_FIELD(xmlParserCtxt, 268, Int, pedantic),
    IOS32_XML_FIELD(xmlParserCtxt, 276, Int, loadsubset),
    IOS32_XML_FIELD(xmlParserCtxt, 280, Int, linenumbers),
    IOS32_XML_FIELD(xmlParserCtxt, 288, Int, recovery),
    IOS32_XML_FIELD(xmlParserCtxt, 292, Int, progressive, 0, 0, false),
    IOS32_XML_FIELD(xmlParserCtxt, 296, Dict, dict),
    IOS32_XML_FIELD(xmlParserCtxt, 304, Int, maxatts, 0, 0, false),
    IOS32_XML_FIELD(xmlParserCtxt, 308, Int, docdict, 0, 0, false),
    IOS32_XML_FIELD(xmlParserCtxt, 312, Text, str_xml, 7, 0, false),
    IOS32_XML_FIELD(xmlParserCtxt, 316, Text, str_xmlns, 8, 0, false),
    IOS32_XML_FIELD(xmlParserCtxt, 320, Text, str_xml_ns, 9, 0, false),
    IOS32_XML_FIELD(xmlParserCtxt, 324, Int, sax2, 0, 0, false),
    IOS32_XML_FIELD(xmlParserCtxt, 328, Int, nsNr, 0, 0, false),
    IOS32_XML_FIELD(xmlParserCtxt, 332, Int, nsMax, 0, 0, false),
    IOS32_XML_FIELD(xmlParserCtxt, 348, Table, attsDefault),
    IOS32_XML_FIELD(xmlParserCtxt, 352, Table, attsSpecial),
    IOS32_XML_FIELD(xmlParserCtxt, 356, Int, nsWellFormed),
    IOS32_XML_FIELD(xmlParserCtxt, 360, Int, options),
    IOS32_XML_FIELD(xmlParserCtxt, 364, Int, dictNames),
    IOS32_XML_FIELD(xmlParserCtxt, 436, Int, parseMode, 0, 0, false),
    IOS32_XML_FIELD(xmlParserCtxt, 440, Long, nbentities, 0, 0, false),
    IOS32_XML_FIELD(xmlParserCtxt, 444, Long, sizeentities, 0, 0, false),
    IOS32_XML_FIELD(xmlParserCtxt, 464, Int, input_id, 0, 0, false),
};
constexpr Field kInputFields[] = {
    IOS32_XML_FIELD(xmlParserInput, 4, Text, filename, 0),
    IOS32_XML_FIELD(xmlParserInput, 8, Text, directory, 1),
    IOS32_XML_FIELD(xmlParserInput, 24, Int, length),
    IOS32_XML_FIELD(xmlParserInput, 28, Int, line),
    IOS32_XML_FIELD(xmlParserInput, 32, Int, col),
    IOS32_XML_FIELD(xmlParserInput, 44, Text, encoding, 2),
    IOS32_XML_FIELD(xmlParserInput, 48, Text, version, 3),
    IOS32_XML_FIELD(xmlParserInput, 52, Int, standalone),
    IOS32_XML_FIELD(xmlParserInput, 56, Int, id),
};
#undef IOS32_XML_FIELD

constexpr uint32_t kCtxtSize = 472, kCtxtTexts = 10;
constexpr uint32_t kInputSize = 60, kErrorSize = 52, kSaxSize = 128, kSaxV1Size = 112;
constexpr uint32_t kBufferSize = 20, kOutputSize = 32, kXPathObjectSize = 40, kNodeSetSize = 12;
constexpr uint32_t kXPathContextSize = 204, kEncoderSize = 20;

struct Layout {
    const Field* fields;
    uint32_t count, bytes, texts;
};
template <size_t N>
constexpr Layout layout(const Field (&fields)[N], uint32_t bytes, uint32_t texts) {
    return {fields, static_cast<uint32_t>(N), bytes, texts};
}
constexpr Layout kLayouts[] = {
    {nullptr, 0, 0, 0},                 // Free
    layout(kNodeFields, 60, 2),
    layout(kAttrFields, 48, 1),
    layout(kNsFields, 24, 2),
    layout(kDocFields, 96, 4),
    layout(kDtdFields, 64, 3),
    layout(kEntityFields, 76, 6),
    layout(kElementFields, 56, 2),
    layout(kAttributeFields, 64, 4),
};
constexpr const Layout& layoutOf(Kind k) { return kLayouts[static_cast<unsigned>(k)]; }

int typeOf(const void* host) { return static_cast<const xmlNode*>(host)->type; }
static_assert(offsetof(xmlNode, type) == offsetof(xmlNs, type), "a namespace is told apart by its type");

Kind kindOf(const void* host) {
    switch (typeOf(host)) {
        case XML_ATTRIBUTE_NODE: return Kind::Attr;
        case XML_NAMESPACE_DECL: return Kind::Ns;
        case XML_DOCUMENT_NODE:
        case XML_HTML_DOCUMENT_NODE: return Kind::Doc;
        case XML_DTD_NODE:
        case XML_DOCUMENT_TYPE_NODE: return Kind::Dtd;
        case XML_ENTITY_DECL: return Kind::Entity;
        case XML_ELEMENT_DECL: return Kind::Element;
        case XML_ATTRIBUTE_DECL: return Kind::Attribute;
        default: return Kind::Node;
    }
}
// The nodes that have attributes and namespaces. In any other, libxml2 keeps a
// short text in the place of `properties` and `nsDef` (XML_PARSE_COMPACT), and
// in these it numbers the elements in the place of `content` for XPath's
// document order: neither is what the field's name says, and neither crosses.
bool hasProperties(int type) {
    return type == XML_ELEMENT_NODE || type == XML_XINCLUDE_START || type == XML_XINCLUDE_END;
}

struct Slab;
struct DocRec;

// One string of a mirrored struct: the host's, and the copy the guest's field
// names. A `block` is the guest heap's and this struct's own, as the string
// was on the device: a guest that frees it and puts another in its place is
// doing what libxml2 would have. A `shared` one is a dictionary's.
struct Text {
    const xmlChar* host = nullptr;
    uint32_t guest = 0;
    uint32_t size : 30;
    uint32_t block : 1;
    uint32_t shared : 1;
    Text() : size(0), block(0), shared(0) {}
};

// One mirrored struct. The host's struct names it back in its own _private,
// which nothing else of the host's reads: the guest's _private is in the
// mirror and never leaves it.
struct Slot {
    void* host = nullptr;
    const void* freed = nullptr;  // where `host` was, until something else is there
    Slab* slab = nullptr;
    DocRec* doc = nullptr;  // of the document the host's `doc` names
    Slot* before = nullptr;  // and the next to it of that document's
    Slot* after = nullptr;
    uint32_t guest = 0;
    uint32_t refs = 0;      // links in other mirrors, as last written, that name this one
    uint32_t mark = 0;      // the last operation that touched it
    uint32_t read = 0;      // and the last that read it
    Kind kind = Kind::Free;
    bool loose = false;     // a namespace of a node set, which belongs to no tree
};

// A run of places in guest memory with what was last written to each. The
// comparison that finds what the guest changed is between the two, a slab at a
// time where a whole document is asked about.
//
// The first place of a slab is never used: its address is the heap block's,
// and a guest that frees a node with xmlFree would free the slab. Freeing any
// other place is a stray free, which the heap counts and ignores.
struct Slab {
    uint32_t base = 0, stride = 0, count = 0, used = 0, texts_each = 0;
    bool adopted = false;  // one struct, the guest's own
    std::vector<uint32_t> shadow;
    std::vector<Text> texts;
    std::vector<Slot> slots;
};

// libxml2's dictionary: strings the host interns, each copied once for the
// guest however many nodes name it, and given back together with the last
// document or parser that holds the dictionary.
struct DictRec {
    xmlDictPtr host = nullptr;
    uint32_t holders = 0;
    DictRec* parent = nullptr;  // the one it was made over, whose strings it answers with
    std::unordered_map<const xmlChar*, uint32_t> at;
    std::vector<uint32_t> blocks;
    uint32_t next = 0, room = 0;
    uint32_t handle = 0;  // what the guest calls it
};

struct DocRec {
    xmlDocPtr host = nullptr;
    DictRec* dict = nullptr;
    Slot* first = nullptr;  // the mirrored structs whose `doc` it is
    uint32_t live = 0;      // how many those are
    uint32_t read = 0, read_in = 0;  // how many of them an operation has read, and which that was
};

// A copy of `kCtxtFields`' struct and the others that are not in a slab, for
// the code that compares and writes: where the host's is, where the guest's
// is, what was last written, its strings, and whose dictionary they may be in.
struct Image {
    void* host;
    uint32_t guest;
    uint32_t* shadow;
    Text* texts;
    const Layout& layout;
    DictRec* dict;
};

// The variables of libxml2, by where each has its cell in a thread's block,
// which begins with the headers' xmlGlobalState: xmlGetGlobalState answers it.
// They are a thread's own when the library is built with threads, which iOS's
// was: the names an image binds as data are the main thread's, and any other
// thread reaches its own through the functions the headers' macros call.
enum Var : uint16_t {
    kVersion = 0,
    kSaxLocator = 4,         // 16 bytes
    kXmlSax = 20,            // 112 each
    kDocbSax = 132,
    kHtmlSax = 244,
    kFree = 356,
    kMalloc = 360,
    kMemStrdup = 364,
    kRealloc = 368,
    kGenericError = 372,
    kStructuredError = 376,
    kGenericErrorContext = 380,
    kOldCompatibility = 384,
    kBufferScheme = 388,
    kBufferDefaultSize = 392,
    kSubstituteEntities = 396,
    kValidate = 400,
    kGetWarnings = 404,
    kKeepBlanks = 408,
    kLineNumbers = 412,
    kLoadExtDtd = 416,
    kDebugEntities = 420,
    kPedantic = 424,
    kSaveNoEmptyTags = 428,
    kIndentTreeOutput = 432,
    kIndentString = 436,
    kRegisterNode = 440,
    kDeregisterNode = 444,
    kMallocAtomic = 448,
    kLastError = 452,
    kInputCreate = 504,
    kOutputCreate = 508,
    kStructuredErrorContext = 512,
    kGlobalStateBytes = 516,
    kIndentText = 516,       // "  " and its end
    kXPathNan = 520,         // three doubles: not a number, and the infinities
    kMaxDepth = 544,         // one for all threads: the main thread's is read
    kThreadBytes = 548,
};
constexpr bool isSaxVar(uint16_t at) { return at >= kSaxLocator && at < kFree; }

// The host's side of the same variables, for one host thread: where each is.
// The accessors are asked once a thread, because a variable stays where it is
// for the thread's life.
constexpr unsigned kIntVars = 12;
struct HostVars {
    int* ints[kIntVars];
    const char** indent;
    xmlGenericErrorFunc* generic;
    void** generic_context;
    xmlStructuredErrorFunc* structured;
    void** structured_context;
    xmlRegisterNodeFunc* registered;
    xmlDeregisterNodeFunc* deregistered;
    xmlParserInputBufferCreateFilenameFunc* input_create;
    xmlOutputBufferCreateFilenameFunc* output_create;
};
constexpr uint16_t kIntCells[kIntVars] = {kIndentTreeOutput, kKeepBlanks, kSubstituteEntities, kLineNumbers,
                                          kLoadExtDtd, kPedantic, kValidate, kGetWarnings,
                                          kSaveNoEmptyTags, kDebugEntities, kBufferScheme, kBufferDefaultSize};

// What a thread's variables take from the ones set for the threads to come.
constexpr uint16_t kThreadFirsts[] = {
    kIndentTreeOutput, kKeepBlanks, kSubstituteEntities, kLineNumbers, kLoadExtDtd, kPedantic, kValidate,
    kGetWarnings, kSaveNoEmptyTags, kDebugEntities, kBufferScheme, kBufferDefaultSize, kIndentString,
    kGenericError, kGenericErrorContext, kStructuredError, kStructuredErrorContext, kRegisterNode, kDeregisterNode,
    kInputCreate, kOutputCreate};

struct SavedVars {
    int ints[kIntVars];
    unsigned depth;
    const char* indent;
    xmlGenericErrorFunc generic;
    void* generic_context;
    xmlStructuredErrorFunc structured;
    void* structured_context;
    xmlRegisterNodeFunc registered;
    xmlDeregisterNodeFunc deregistered;
    xmlParserInputBufferCreateFilenameFunc input_create;
    xmlOutputBufferCreateFilenameFunc output_create;
};

// What is kept for one of the guest's threads.
struct Thread {
    uint32_t cells = 0;
    uint64_t host = 0;                   // the thread that has it, which a new one may take over
    uint32_t error_words[13] = {};       // xmlLastError as last written
    std::string error_texts[5];
    std::vector<uint32_t> error_blocks;
};

// A host object the guest holds by an address and never looks into: a reader,
// a writer, a schema. The address is a small block of its own, so that two of
// them are never the same word and a freed one names nothing.
enum class What : uint8_t {
    Reader, Writer, Output, Save, SchemaParser, Schema, SchemaValid, Regexp, XPathComp, Input, Dict, Locator, Pattern,
    InputBuffer, List, Link, Table, Entry, PatternStream, RegExec, Automata, AutomataState, DomWrap, XInclude,
    RelaxParser, Relax, RelaxValid, RuleParser, Rules, RulesValid, SchemaType, SchemaValue, Facet, File, ElemDesc, EntityDesc,
    Catalog, LocalCatalogs, Http, Ftp
};
// What a table's entries are: the program's own words, or structs of
// libxml2's, which the guest is shown as it is shown any other.
enum class Holds : uint8_t { Words, Entities, Elements, Attributes, Notations, Ids, Lists, Refs };
constexpr bool areNodes(Holds h) { return h == Holds::Entities || h == Holds::Elements || h == Holds::Attributes; }
struct Handle {
    What what;
    void* host = nullptr;
    uint32_t guest = 0;
    std::unique_ptr<std::string> text;      // what the host reads in place for as long as it lives
    std::string kept;                       // what this side has to remember of it
    uint32_t inner = 0;                     // the output buffer a writer writes on
    bool remote = false;                    // whether what it reads comes over the network
    Holds holds = Holds::Words;             // for a table, and a list that is in one
    uint32_t escape = 0;                    // for a save, the program's function for text
    bool borrowed = false;                  // whether it is a document's, which frees it
    bool seen = false;                      // whether the guest was given a node of a reader's
    std::vector<uint32_t> open;             // the last of each list in a reader's document, as last shown
    std::map<uint16_t, uint32_t> lent;      // strings of its own it answered with, by which call
    std::map<const void*, uint32_t> parts;  // what is held of its insides: a list's links, an automaton's states
    std::map<const xmlChar*, uint32_t> names;  // its strings that the guest was handed, by where the host's are
    std::unique_ptr<struct GuestIo> io;     // callbacks it was given
    std::unique_ptr<struct InputView> view; // of an input
    std::unique_ptr<struct BufferView> buffer;  // of an input buffer
    std::unique_ptr<struct GuestIo> errors;
};

// An input of a parser's as the guest sees it. Its text is the host's, and of
// that the guest has the stretch around the place the parser is at -- or all
// of it where it is, for an input over text in the guest's own memory.
struct InputView {
    uint32_t guest = 0, window = 0;
    xmlParserInputPtr host = nullptr;
    uint32_t shadow[kInputSize / 4] = {};
    Text texts[4];
};

// An input buffer's: its words, and the text that waits in it, as it was read
// and in UTF-8.
struct BufferView {
    uint32_t words[9] = {};
    struct {
        uint32_t block = 0, use = 0, room = 0;
    } text[2];
};

// The host's beside a validation context of the program's.
struct ValidRec {
    struct XmlState* bridge = nullptr;
    uint32_t guest = 0;
    xmlValidCtxtPtr host = nullptr;
    int uses = 0;
    // The elements open in it, each by where it and its document are.
    struct Open {
        uint32_t node, doc;
        const void *host_node, *host_doc;
        const xmlDtd *within, *outside;
    };
    std::vector<Open> open;
};

// The process's, as they were before the session changed them.
struct CatalogSettings {
    std::optional<xmlCatalogAllow> allow;
    std::optional<xmlCatalogPrefer> prefer;
    std::optional<int> debug;
};

// One of the ways a name is opened, the last registered asked first: the
// guest's four functions, or one that is libxml2's own.
struct Way {
    uint32_t match = 0, open = 0, move = 0, close = 0;
};

// Guest callbacks behind a host object: read or write, close, and what each is
// handed first. For an output buffer, where the guest's own struct is, which
// has the callbacks in it.
struct GuestIo {
    struct XmlState* bridge = nullptr;
    uint32_t move = 0, close = 0, context = 0;
    uint32_t error = 0, warning = 0, structured = 0;
    uint32_t buffer = 0;       // an xmlBuffer of the guest's that is written into
    bool collects = false;     // whether that is all the output there is, and has to be seen after each call
    bool stream = false;       // `context` is a standard stream of the guest's
    uint32_t shape = 0;        // the guest's xmlOutputBuffer
    // What the host's own input buffer reads and closes with, in front of
    // which this is.
    xmlInputReadCallback host_read = nullptr;
    xmlInputCloseCallback host_close = nullptr;
    void* host_context = nullptr;
};

// A parser context the guest holds, or is shown for the time of a callback.
struct Ctxt {
    struct XmlState* bridge = nullptr;
    xmlParserCtxtPtr host = nullptr;
    // The one a callback came from: libxml2 parses an entity's content with a
    // context of its own that keeps the first one's _private.
    xmlParserCtxtPtr running = nullptr;
    uint32_t guest = 0, nodes = 0, nodes_room = 0;
    std::vector<InputView> inputs;        // by how deep each is, the ones the guest has no other struct of
    uint32_t input_tab = 0, input_room = 0;
    uint32_t infos = 0, infos_shown = 0;  // node_seq's buffer, and how many are in it
    // A parser the guest never made: xmlReadMemory's or a reader's own, which
    // it is shown for as long as a callback runs.
    bool stranger = false;
    std::vector<uint32_t> shadow;
    Text texts[kCtxtTexts];
    DictRec* dict = nullptr;
    // What the host's userData is where the guest's is not its context: a
    // context in nothing but its _private, which is how a hook finds this.
    std::unique_ptr<xmlParserCtxt> stand;
    bool sax_own = true;                  // whether it was not, when the table was last read
    uint32_t sax_words[32] = {};          // the guest's table as last read
    uint32_t sax_given[32] = {};          // and as this side filled it
    void* sax_default[32] = {};           // with what the host's had
    std::vector<uint32_t> error_blocks;
    std::vector<uint32_t> open;           // the elements that were open at the last callback, and the document
    std::string kept;                     // the document, for a parser that reads it in place
    std::vector<std::unique_ptr<GuestIo>> ios;
    std::string error_message;            // lastError as last written
    int error_code = 0, error_line = 0;
};

struct XPathCtx {
    struct XmlState* bridge = nullptr;
    xmlXPathContextPtr host = nullptr;
    uint32_t guest = 0;
    std::vector<xmlNsPtr> namespaces;
    std::vector<uint32_t> error_blocks;

    // The program's functions, by their names and the namespaces of those:
    // the ones it registered, and what its lookup has just answered.
    std::map<std::string, uint32_t> functions, looked;
    bool placed = false;        // whether a variable was ever a set of places: see onVariableLookup
    std::map<std::string, uint32_t> names;  // what `function` of its struct has named
    std::vector<uint32_t> trees;            // of the variables it was given, the trees that are freed with it
    Handle* comp = nullptr;                 // the expression it is evaluating, if that is one the guest holds
    std::vector<struct PathRec*> running;   // the evaluations under way that have called the guest
};

// What an expression is evaluated on: the state a function in one is handed,
// with the stack its arguments are on and its answer goes to. The guest's
// struct has the values for as long as the guest runs, and libxml2's own for
// as long as one of its functions does.
struct PathRec {
    xmlXPathParserContextPtr host = nullptr;
    uint32_t guest = 0;
    XPathCtx* context = nullptr;
    bool own = false;           // whether the guest made it, and frees it
    std::string text;           // the expression, for one of those
    uint32_t text_at = 0;       // and the guest's
    Handle* comp = nullptr;     // what it was compiled to
    // Of the values that are on the host's stack now, which of the guest's
    // each was, and the nodes it had.
    struct Value {
        uint32_t guest;
        std::vector<xmlNodePtr> nodes;
        bool kept = false;
    };
    std::unordered_map<xmlXPathObjectPtr, Value> values;
    // The sets of places a function finds below its arguments: the host is in
    // the middle of one when it filters it, and has it back as it was.
    struct Below {
        size_t at;
        uint32_t guest;
        xmlXPathObjectPtr obj;
    };
    std::vector<Below> below;
    std::map<std::string, uint32_t> functions;  // as `cached_functions`, for an expression nobody holds
};

// An expression as it was spelt for the host, which cannot read the program's
// own (see call_places.mm).
struct Respelt {
    struct Text {
        std::string said, meant;
        std::vector<int> from;  // for each letter the host reads, where in the program's it is from
        int back(int at) const {
            return at >= 0 && static_cast<size_t>(at) < from.size() ? from[static_cast<size_t>(at)]
                                                                    : static_cast<int>(meant.size());
        }
    };
    // What a `range-to` goes to, an expression by itself.
    struct End {
        size_t said, within;  // which of the texts it is, and which it is part of
        xmlXPathCompExprPtr comp = nullptr;
    };
    std::vector<Text> texts;
    std::vector<End> ends;
    const Text* inside = nullptr;               // that of the end at hand, whose own context has no text
    std::map<std::string, uint32_t> functions;  // as `cached_functions`, for the ends
    xmlXPathFunction count = nullptr;           // what count() is to the program
    bool asked = false, asking = false;         // whether its lookup was asked for that, or is now

    Respelt() = default;
    Respelt(const Respelt&) = delete;
    ~Respelt() {
        for (const End& e : ends) xmlXPathFreeCompExpr(e.comp);
    }
    const Text* find(const xmlChar* said) const {
        if (!said) return inside;
        for (const Text& t : texts)
            if (t.said == reinterpret_cast<const char*>(said)) return &t;
        return nullptr;
    }
};

// A schema put between a parser and its handlers (xmlSchemaSAXPlug).
struct Plug {
    struct XmlState* bridge = nullptr;
    xmlSchemaSAXPlugPtr host = nullptr;
    xmlDictPtr names = nullptr;           // what it hears of, for as long as an element is open
    xmlSAXHandler user{};                 // the program's handlers, as the host calls them
    xmlSAXHandlerPtr table = nullptr;     // the host's in front of them
    void* context = nullptr;              // and what those are given
    uint32_t sax_at = 0, data_at = 0;     // where the program keeps its table and its context
    uint32_t sax = 0, data = 0;           // which they were
    uint32_t words[32] = {};              // the table's
    uint32_t guest_table = 0;             // the one that is in its place
    std::vector<uint32_t> args;           // what a handler is under way with
    uint32_t answer = 0;                  // and answered
};

struct Op;
struct Call;

// Everything the bridge keeps of a session's libxml2.
struct XmlState {
    XmlState(GuestHeap& h, XmlBridge::Streams s, XmlBridge::Format f, XmlBridge::Library l)
        : heap(h), stream(std::move(s)), format(std::move(f)), library(std::move(l)) {}
    ~XmlState() { end(); }

    GuestHeap& heap;
    const XmlBridge::Streams stream;
    const XmlBridge::Format format;
    const XmlBridge::Library library;
    const Loader* loader = nullptr;
    bool ended = false;
    GuestMemory& memory() const { return *heap.memory(); }

    // ---- mirror.mm: the places
    std::vector<std::unique_ptr<Slab>> slabs;       // of 64-byte and of 128-byte places
    std::deque<Slot*> spare_small, spare_large;     // freed places, the oldest first
    Slab* open_small = nullptr;                     // the slabs new places are cut from
    Slab* open_large = nullptr;
    std::array<std::unique_ptr<std::array<uint32_t, 1024>>, 256> pages;  // 16 KB of guest memory -> slab + 1
    std::unordered_map<uint32_t, Slab*> adopted;
    std::unordered_map<const void*, Slot*> statics;  // the predefined entities, which are the library's own
    std::unordered_map<xmlDictPtr, std::unique_ptr<DictRec>> dicts;
    std::unordered_map<Slot*, std::unique_ptr<DocRec>> docs;
    std::unordered_map<Slot*, std::vector<uint32_t>> extras;  // blocks of a declaration's own
    std::unordered_map<const void*, uint32_t> tokens;
    size_t live = 0;                                 // places in use
    uint32_t text_empty = 0, text_text = 0, text_noenc = 0, text_comment = 0;  // xmlStringText and its two fellows

    uint32_t* shadowOf(const Slot& s) const {
        return s.slab->shadow.data() + (s.guest - s.slab->base) / 4;
    }
    Text* textsOf(const Slot& s) const {
        return s.slab->texts.data() + (s.guest - s.slab->base) / s.slab->stride * s.slab->texts_each;
    }
    Image imageOf(Slot& s) const {
        return {s.host, s.guest, shadowOf(s), textsOf(s), layoutOf(s.kind), s.doc ? s.doc->dict : nullptr};
    }
    Slot* slotAt(uint32_t guest) const;
    Slot* slotOf(const void* host) const;
    void setSlotOf(void* host, Slot* s);
    Slab* newSlab(uint32_t base, uint32_t stride, uint32_t count, uint32_t texts_each);
    Slot* take(bool large);
    Slot* mirror(const void* host);
    uint32_t guestOf(const void* host) {
        Slot* s = mirror(host);
        return s ? s->guest : 0;
    }
    uint32_t token(const void* host);

    // ---- mirror.mm: strings
    uint32_t guestText(const void* text, size_t n);
    uint32_t guestText(const xmlChar* text) { return text ? guestText(text, strlen(reinterpret_cast<const char*>(text))) : 0; }
    const xmlChar* textAt(uint32_t guest) const;
    DictRec* dictOf(xmlDictPtr dict);
    void holdDict(DictRec*& where, xmlDictPtr dict);
    void dropDict(DictRec*& where);
    uint32_t dictHandle(DictRec* dict);
    uint32_t dictText(DictRec& dict, const xmlChar* text);
    uint32_t staticText(const xmlChar* text) const;
    const xmlChar* staticHost(uint32_t guest) const;
    uint32_t showText(Text& t, const xmlChar* text, DictRec* dict);
    void dropText(Text& t);

    // ---- mirror.mm: what crosses
    void show(const Image& im);
    void show(Slot& s);
    void read(const Image& im);
    void replaceText(const Image& im, const Field& f, uint32_t word);
    void retype(const Image& im, uint32_t type);
    void linkTo(uint32_t was, uint32_t now);
    void moveToDoc(Slot& s, Slot* doc);
    void countDoc(Slot& s, DocRec* rec);
    Slot* adopt(uint32_t guest, uint32_t kinds);
    Slot* find(uint32_t guest, uint32_t kinds);
    void abandon(Slot& s);

    void touch(Slot* s);
    void look(const void* host);
    void pull(Slot* s);
    void pull(const void* host) { if (host) pull(slotOf(host)); }
    void pullNames(xmlNsPtr list);
    void pullProps(xmlNodePtr node);
    void pullUp(xmlNodePtr node, bool attributes = false);
    void pullTree(xmlNodePtr node);
    void pullAround(xmlNodePtr node);
    void pullDoc(xmlDocPtr doc);
    void pullAll();
    void pullStrays(DocRec& rec);
    void fill();
    void settle();
    void release(Slot* s);
    void hostFrees(xmlNodePtr node);
    void hostMakes(const xmlNode* node);
    void freeNs(xmlNsPtr ns);
    void forgetDangling(Slot& s);
    std::string selfCheck();

    std::vector<Slot*> queue;      // mirrored and not yet written
    std::vector<Slot*> touched;    // to be written again when the call is over
    std::vector<Slot*> released;   // to be given out again once it is
    std::unordered_map<const void*, Slot*> freed_at;  // the same, by where the host's struct was
    std::vector<Slot*> neighbours; // what those linked to
    std::vector<std::unique_ptr<DocRec>> gone_docs;  // of the documents freed in this call
    // Documents the host is reading in this call and the guest was shown a node
    // of: the last of each list, as last shown.
    std::map<xmlDocPtr, std::vector<uint32_t>> growing;
    void showEdge(xmlDocPtr doc, std::vector<uint32_t>& open);
    void showGrowing();
    std::vector<Slot*> made;       // nodes the guest was told of as they were made, which are linked later
    bool registers = false;        // whether the guest asked to be told of nodes made and freed
    void tellNode(uint16_t cell, const xmlNode* node);
    bool edits = false;            // whether the call changes the structs it reads
    uint32_t operation = 0;

    // ---- scope.mm: a call, the variables, the errors, and the guest's callbacks
    int in_flight = 0;             // calls under way, on whatever threads
    uint32_t default_error = 0;    // the guest's address of what xmlGenericError is at first
    std::unordered_map<uint32_t, std::unique_ptr<Thread>> threads;
    Thread& threadFor(uint32_t identity);
    uint32_t newCells();
    uint32_t newThreadCells();
    uint32_t thread_cells = 0;     // what the variables of a thread start as, once the guest has set any of it
    Thread& thread();
    static void keepTurn();
    void needSax(Thread& t);
    void fillSax(uint32_t at, const xmlSAXHandlerV1& table);
    uint32_t trap(const char* symbol);
    // Whether the guest has set functions of its own to allocate with.
    bool ownAllocator() const;
    bool proxies_set = false;  // the process's proxies for HTTP and FTP: see call_net.mm
    std::unordered_set<uint32_t> guests_blocks;  // which those gave a call
    std::unordered_map<std::string, uint32_t> traps;
    std::array<uint32_t, 32> sax_traps{};
    void writeError(uint32_t at, const xmlError& e, std::vector<uint32_t>& blocks, uint32_t ctxt, uint32_t node);
    void showLastError(Thread& t);
    bool enter(uint32_t fn, const std::vector<uint32_t>& args, uint32_t* answer = nullptr);
    void say(uint32_t fn, uint32_t first, const char* format, va_list ap);
    void sayDefault(uint32_t stream_handle, const char* format, va_list ap);
    void structured(uint32_t fn, uint32_t first, const xmlError* e);
    void write(uint32_t stream_handle, const std::string& text);

    // ---- contexts.mm: what a guest holds by an address
    std::unordered_map<uint32_t, std::unique_ptr<Handle>> handles;
    std::unordered_multimap<const void*, Handle*> by_host;  // the same, by what is behind each: standFor's
    Handle* keep(What what, void* host, uint32_t bytes = 16);
    Handle* handleOf(uint32_t guest, What what) const;
    Handle* handleFor(const void* host, What what) const;
    void standFor(Handle& h, void* host);
    bool dictOwns(const DictRec* rec, uint32_t guest) const;
    void drop(Handle* h);
    uint32_t lend(Handle* h, uint16_t slot, const xmlChar* text);
    uint32_t lendStatic(const xmlChar* text);
    std::unordered_map<const void*, uint32_t> static_texts;
    std::unordered_map<const void*, uint32_t> character_tables;  // libxml2's ranges of characters, bound as data

    // ---- contexts.mm: a parser's context
    std::unordered_map<uint32_t, std::unique_ptr<Ctxt>> ctxts;
    Ctxt* ctxtAt(uint32_t guest) const;
    Ctxt* newCtxt(xmlParserCtxtPtr host, uint32_t place = 0);
    void showCtxt(Ctxt& c);
    void showInputs(Ctxt& c);
    void showInput(InputView& v);
    void readInput(InputView& v);
    void dropView(InputView& v);
    void dropInputs(Ctxt& c);
    void showInfos(Ctxt& c);
    Handle* inputHandle(const xmlParserInput* host) const;
    Handle* keepInput(xmlParserInputPtr host, InputView* place = nullptr);
    xmlParserInputPtr takeInput(uint32_t guest);
    std::unordered_map<uint32_t, Ctxt*> strangers;
    Ctxt* expected = nullptr;      // whose a context is that libxml2 makes itself in the call under way
    int inputs_held = 0;           // how many inputs and input buffers have a handle
    uint32_t entity_loader = 0;    // the guest's function that finds an external entity
    uint32_t entity_reference = 0; // and the one told of the first reference to one
    bool omitted_changed = false;  // whether htmlHandleOmittedElem has set it
    void showStranger(Ctxt& c, xmlParserCtxtPtr host);
    void forgetStranger(Ctxt& c);
    void showOpen(Ctxt& c, xmlDocPtr finished = nullptr);
    void readCtxt(Ctxt& c);
    void readSax(Ctxt& c);
    void giveSax(Ctxt& c);
    void showSax(Ctxt& c, const xmlSAXHandler& was);
    void freeCtxt(Ctxt& c);

    // ---- call_xpath.mm
    std::unordered_map<uint32_t, std::unique_ptr<XPathCtx>> xpaths;
    std::unordered_map<uint32_t, std::unique_ptr<PathRec>> paths;  // by the guest's struct
    std::unordered_map<const void*, PathRec*> paths_by_host;
    // Which function each name in an expression turned out to be, which
    // libxml2 asks once and remembers in the expression.
    std::unordered_map<Handle*, std::map<std::string, uint32_t>> cached_functions;
    xmlNsPtr xml_namespace = nullptr;  // the one of the prefix `xml`, for a guest walking the namespaces

    // ---- call_output.mm: xmlBuffer, which is the guest's own memory
    uint32_t newBuffer(uint32_t size);
    bool bufferAdd(uint32_t buffer, const void* bytes, size_t n);

    std::unordered_map<uint32_t, std::string> encoder_names;  // the guest's xmlCharEncodingHandler -> its name
    bool used_catalogs = false;
    CatalogSettings catalog_settings;
    std::unordered_map<uint32_t, std::unique_ptr<ValidRec>> valids;  // by the program's struct
    std::vector<ValidRec> left_valids;  // given up with elements open, to the end of the session
    void leaveValid(ValidRec& v);
    void freeValid(ValidRec& v);

    // ---- call_tools.mm
    std::unordered_map<uint32_t, std::unique_ptr<Handle>> doc_tables;  // the tables of documents, as looked into
    int compress_mode = 0;

    // ---- call_inputs.mm
    std::vector<Way> ways_in{4}, ways_out{3};
    bool own_ways_in = false, own_ways_out = false;  // whether the guest has changed them

    // ---- call_types.mm
    std::unordered_map<uint32_t, std::unique_ptr<Plug>> plugs;

    // ---- call_library.mm
    std::set<std::string> said_old;                            // the old names that have said so
    std::set<std::string> aliases;                             // of encodings, which are the process's
    std::unordered_map<uint32_t, uint32_t> counted_blocks;     // xmlMemMalloc's: each one's size
    uint32_t counted_bytes = 0, counted_most = 0;
    uint32_t xlink_detect = 0, xlink_handler = 0;
    void endEncodings();

    // ---- end.mm
    void end();
    void finish();
    void freeSlot(Slot& s);
};

// The call under way on this host thread, for the hooks libxml2 calls with
// nothing that says whose they are.
thread_local Op* t_op = nullptr;

}  // namespace

}  // namespace ios32
