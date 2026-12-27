// libxml2 for a 32-bit guest, answered by the host's. See
// core/include/ios32/xml_bridge.h for what that takes, and the parts for how
// each half of it is done:
//
//   state.mm         the 32-bit layouts, and everything kept of a session
//   mirror.mm        the two copies of a tree, and how they stay the same
//   scope.mm         one call: the variables, the errors, the way into the guest
//   contexts.mm      objects behind a handle, the parser's context, SAX
//   calls.mm         arguments and answers, and functions told by their type
//   call_*.mm        the functions, a table of them in each
//   end.mm           what is left when a session is over
#include "ios32/xml_bridge.h"

#include <Foundation/Foundation.h>

#include <libxml/HTMLparser.h>
#include <libxml/HTMLtree.h>
#include <libxml/SAX2.h>
#include <libxml/c14n.h>
#include <libxml/catalog.h>
#include <libxml/chvalid.h>
#include <libxml/debugXML.h>
#include <libxml/dict.h>
#include <libxml/encoding.h>
#include <libxml/entities.h>
#include <libxml/globals.h>
#include <libxml/hash.h>
#include <libxml/list.h>
#include <libxml/parser.h>
#include <libxml/parserInternals.h>
#include <libxml/pattern.h>
#include <libxml/relaxng.h>
#include <libxml/schemasInternals.h>
#include <libxml/schematron.h>
#include <libxml/tree.h>
#include <libxml/uri.h>
#include <libxml/valid.h>
#include <libxml/xinclude.h>
#include <libxml/xlink.h>
#include <libxml/xmlautomata.h>
#include <libxml/xmlreader.h>
#include <libxml/xmlregexp.h>
#include <libxml/xmlsave.h>
#include <libxml/xmlschemas.h>
#include <libxml/xmlschemastypes.h>
#include <libxml/xmlstring.h>
#include <libxml/xmlunicode.h>
#include <libxml/xmlwriter.h>
#include <libxml/xpath.h>
#include <libxml/xpathInternals.h>
#include <libxml/xpointer.h>

#include <pthread.h>

#include <algorithm>
#include <array>
#include <atomic>
#include <cstdarg>
#include <cstring>
#include <deque>
#include <map>
#include <mutex>
#include <optional>
#include <set>
#include <string>
#include <tuple>
#include <unordered_map>
#include <vector>

#include "ios32/cpu.h"
#include "ios32/libc_bridge.h"
#include "ios32/objc_bridge.h"

#include "xml_bridge/state.mm"
#include "xml_bridge/mirror.mm"
#include "xml_bridge/scope.mm"
#include "xml_bridge/contexts.mm"
#include "xml_bridge/calls.mm"
#include "xml_bridge/call_text.mm"
#include "xml_bridge/call_tree.mm"
#include "xml_bridge/call_parse.mm"
#include "xml_bridge/call_output.mm"
#include "xml_bridge/call_xpath.mm"
#include "xml_bridge/call_path.mm"
#include "xml_bridge/call_handles.mm"
#include "xml_bridge/call_characters.mm"
#include "xml_bridge/call_tools.mm"
#include "xml_bridge/call_library.mm"
#include "xml_bridge/call_inputs.mm"
#include "xml_bridge/call_valid.mm"
#include "xml_bridge/call_catalog.mm"
#include "xml_bridge/call_dumps.mm"
#include "xml_bridge/call_types.mm"
#include "xml_bridge/end.mm"

namespace ios32 {

namespace {

// Every function there is, by name.
const std::vector<Entry>& table() {
    static const std::vector<Entry> all = [] {
        std::vector<Entry> v;
        auto add = [&](const auto& entries) { v.insert(v.end(), std::begin(entries), std::end(entries)); };
        add(kTextEntries);
        add(kTreeEntries);
        add(kParseEntries);
        add(kOutputEntries);
        add(kXPathEntries);
        add(kPathEntries);
        add(kHandleEntries);
        add(kCharacterEntries);
        add(kToolEntries);
        add(kLibraryEntries);
        add(kInputEntries);
        add(kValidEntries);
        add(kCatalogEntries);
        add(kDumpEntries);
        add(kTypeEntries);
        std::sort(v.begin(), v.end(), [](const Entry& a, const Entry& b) { return strcmp(a.symbol, b.symbol) < 0; });
        return v;
    }();
    return all;
}

// The variables an image binds as data. They are the main thread's cells.
struct Variable {
    std::string_view symbol;
    uint16_t at;
};
constexpr Variable kVariables[] = {
    {"_docbDefaultSAXHandler", kDocbSax},
    {"_htmlDefaultSAXHandler", kHtmlSax},
    {"_xmlBufferAllocScheme", kBufferScheme},
    {"_xmlDefaultBufferSize", kBufferDefaultSize},
    {"_xmlDefaultSAXHandler", kXmlSax},
    {"_xmlDefaultSAXLocator", kSaxLocator},
    {"_xmlDeregisterNodeDefaultValue", kDeregisterNode},
    {"_xmlDoValidityCheckingDefaultValue", kValidate},
    {"_xmlGenericError", kGenericError},
    {"_xmlGenericErrorContext", kGenericErrorContext},
    {"_xmlGetWarningsDefaultValue", kGetWarnings},
    {"_xmlIndentTreeOutput", kIndentTreeOutput},
    {"_xmlKeepBlanksDefaultValue", kKeepBlanks},
    {"_xmlLastError", kLastError},
    {"_xmlLineNumbersDefaultValue", kLineNumbers},
    {"_xmlLoadExtDtdDefaultValue", kLoadExtDtd},
    {"_xmlOutputBufferCreateFilenameValue", kOutputCreate},
    {"_xmlParserDebugEntities", kDebugEntities},
    {"_xmlParserInputBufferCreateFilenameValue", kInputCreate},
    {"_xmlParserVersion", kVersion},
    {"_xmlPedanticParserDefaultValue", kPedantic},
    {"_xmlRegisterNodeDefaultValue", kRegisterNode},
    {"_xmlSaveNoEmptyTags", kSaveNoEmptyTags},
    {"_xmlStructuredError", kStructuredError},
    {"_xmlStructuredErrorContext", kStructuredErrorContext},
    {"_xmlSubstituteEntitiesDefaultValue", kSubstituteEntities},
    {"_xmlTreeIndentString", kIndentString},
    {"_xmlXPathNAN", kXPathNan},
    {"_xmlXPathNINF", kXPathNan + 16},
    {"_xmlXPathPINF", kXPathNan + 8},
};

const Variable* variableNamed(std::string_view symbol) {
    for (const Variable& v : kVariables)
        if (v.symbol == symbol) return &v;
    return nullptr;
}

// The names of nodes that have none, which code compares a node's `name` with
// by address: these are arrays, so the symbol is the text itself.
bool isNodeName(std::string_view symbol) {
    return symbol == "_xmlStringText" || symbol == "_xmlStringTextNoenc" || symbol == "_xmlStringComment";
}

}  // namespace

struct XmlBridge::Impl : XmlState {
    using XmlState::XmlState;
};

int XmlBridge::indexOf(std::string_view symbol) {
    if (symbol.size() < 4 || symbol[0] != '_') return -1;
    const std::vector<Entry>& all = table();
    auto it = std::lower_bound(all.begin(), all.end(), symbol,
                               [](const Entry& e, std::string_view s) { return std::string_view(e.symbol) < s; });
    return it != all.end() && symbol == it->symbol ? static_cast<int>(it - all.begin()) : -1;
}

bool XmlBridge::answers(std::string_view symbol) {
    return indexOf(symbol) >= 0 || variableNamed(symbol) || isNodeName(symbol) ||
           characterTableNamed(symbol);
}

XmlBridge::XmlBridge(GuestHeap& heap, Streams stream, Format format, Library library)
    : impl_(std::make_shared<Impl>(heap, std::move(stream), std::move(format), std::move(library))) {}
XmlBridge::~XmlBridge() = default;

bool XmlBridge::call(unsigned index, Interpreter& interpreter, ObjCBridge& objc, std::string* err) {
    const std::vector<Entry>& all = table();
    if (index >= all.size()) {
        if (err) *err = "a libxml2 function that is not in the table";
        return false;
    }
    const std::shared_ptr<Impl> state = impl_;
    state->loader = &interpreter.loaderRef();
    const Entry& e = all[index];
    Call c{*state, interpreter.cpu(), objc, interpreter};
    c.symbol = e.symbol;
    if (e.plain) {
        e.answer(c);
        return true;
    }
    {
        Op op(*state, objc);
        op.entry = static_cast<uint16_t>(index);
        op.call = &c;
        c.op = &op;
        e.answer(c);
    }
    // IOS32_XMLCHECK=1: whether the two copies of every tree say the same.
    static const bool check = [] {
        const char* v = getenv("IOS32_XMLCHECK");
        return v && strcmp(v, "0");
    }();
    if (check && !state->ended && !t_op)
        if (const std::string wrong = state->selfCheck(); !wrong.empty()) {
            static std::atomic<int> said{0};
            if (said.fetch_add(1) < 20) NSLog(@"ios32: after %s, %s", e.symbol, wrong.c_str());
        }
    return true;
}

uint32_t XmlBridge::variable(const std::string& symbol, const Loader& loader) {
    if (const CharacterTable* t = characterTableNamed(symbol)) return showCharacterTable(*impl_, *t);
    const Variable* v = variableNamed(symbol);
    if (!v && !isNodeName(symbol)) return 0;
    impl_->loader = &loader;
    Thread& main = impl_->threadFor(0);
    if (!main.cells) return 0;
    if (!v) return symbol == "_xmlStringText" ? impl_->text_text
                  : symbol == "_xmlStringComment" ? impl_->text_comment : impl_->text_noenc;
    if (isSaxVar(v->at)) impl_->needSax(main);
    return main.cells + v->at;
}

void XmlBridge::endSession() { impl_->end(); }

}  // namespace ios32
