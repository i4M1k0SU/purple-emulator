// libxml2, answered by the host's own library.
//
// A guest of the 32-bit era walks libxml2's structures itself -- node->children,
// node->ns->prefix, nodesetval->nodeTab -- and some write them: a wrapper that
// moves a namespace from one element to another does it by relinking nsDef. The
// host's libxml2 is a 64-bit library whose every structure is laid out
// differently, so the bridge keeps two trees: the host's, which libxml2 works
// on, and a mirror of it in guest memory in the 32-bit layout, which the guest
// reads and writes. What the host changed is written to the mirror after a
// call, and what the guest changed is read from it before one. See
// core/src/bridge/xml_bridge/mirror.mm for how each is found.
//
// The class here is the door LibcBridge has; everything behind it, libxml2's
// headers included, is core/src/bridge/xml_bridge.mm's.
#pragma once

#include <cstdint>
#include <cstdio>
#include <functional>
#include <memory>
#include <string>
#include <string_view>

namespace ios32 {

class GuestHeap;
class Interpreter;
class Loader;
class ObjCBridge;

class XmlBridge {
public:
    // The place of a libxml2 function in the table of the ones answered here,
    // or -1. The place is what LibcBridge::entrySection keeps beside an import
    // (kEntryXml and up), so that a call costs no search.
    static int indexOf(std::string_view symbol);
    // Whether `symbol` is a function answered here or one of libxml2's
    // variables that `variable` below has a cell for.
    static bool answers(std::string_view symbol);

    // The host's FILE for one of the guest's, or null for its standard
    // streams, which are the log's.
    using Streams = std::function<FILE*(uint32_t)>;
    // printf's formatting of a guest's arguments, which is the C library's
    // side's: the format, and what hands over each word.
    using Format = std::function<std::string(const std::string&, const std::function<uint32_t()>&)>;

    // One of the C library's functions, called with what is in the registers.
    using Library = std::function<bool(const char*, Interpreter&, ObjCBridge&)>;

    XmlBridge(GuestHeap& heap, Streams stream, Format format, Library library);
    ~XmlBridge();
    XmlBridge(const XmlBridge&) = delete;
    XmlBridge& operator=(const XmlBridge&) = delete;

    // Answers one call. False, with why, for one that cannot be.
    bool call(unsigned index, Interpreter& interpreter, ObjCBridge& objc, std::string* err);

    // The guest address of one of libxml2's variables -- xmlLastError,
    // xmlIndentTreeOutput, xmlDefaultSAXHandler -- which an image binds as
    // data and reads and writes by itself; 0 for a name that is none.
    uint32_t variable(const std::string& symbol, const Loader& loader);

    // The session is over: every host object the guest made and did not free
    // is freed, and nothing of the guest's is entered or touched again.
    void endSession();

private:
    struct Impl;
    std::shared_ptr<Impl> impl_;  // a call holds it too: a session can end under one
};

}  // namespace ios32
