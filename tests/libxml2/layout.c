// The offsets the bridge writes libxml2's structs at, against libxml2's own
// headers compiled for armv7. Nothing here runs: tests/checks/libxml2.py
// compiles it, and a number that is wrong does not compile.
//
// fields.inc is made by the check from the tables of
// core/src/bridge/xml_bridge/state.mm, a FIELD(struct, offset, member) for each
// row, so that a row is written down once. Below it is what the bridge writes
// by hand, word by word.
#include "guest.h"

#include <stddef.h>

#define FIELD(type, at, member) \
    _Static_assert(offsetof(type, member) == at, #type "." #member " is not at " #at);
#define SIZE(type, bytes) _Static_assert(sizeof(type) == bytes, #type " is not " #bytes " bytes");

#include "fields.inc"

SIZE(xmlNode, 60)
SIZE(xmlAttr, 48)
SIZE(xmlNs, 24)
SIZE(xmlDoc, 96)
SIZE(xmlDtd, 64)
SIZE(xmlEntity, 76)
SIZE(xmlElement, 56)
SIZE(xmlAttribute, 64)

// showCtxt, newCtxt, readCtxt.
SIZE(xmlParserCtxt, 472)
FIELD(xmlParserCtxt, 0, sax)
FIELD(xmlParserCtxt, 4, userData)
FIELD(xmlParserCtxt, 36, input)
FIELD(xmlParserCtxt, 48, inputTab)
FIELD(xmlParserCtxt, 64, nodeTab)
FIELD(xmlParserCtxt, 108, vctxt.userData)
FIELD(xmlParserCtxt, 112, vctxt.error)
FIELD(xmlParserCtxt, 116, vctxt.warning)
FIELD(xmlParserCtxt, 272, _private)
FIELD(xmlParserCtxt, 384, lastError)

// showInput.
SIZE(xmlParserInput, 60)
FIELD(xmlParserInput, 0, buf)
FIELD(xmlParserInput, 4, filename)
FIELD(xmlParserInput, 8, directory)
FIELD(xmlParserInput, 12, base)
FIELD(xmlParserInput, 16, cur)
FIELD(xmlParserInput, 20, end)
FIELD(xmlParserInput, 24, length)
FIELD(xmlParserInput, 28, line)
FIELD(xmlParserInput, 32, col)
FIELD(xmlParserInput, 36, consumed)
FIELD(xmlParserInput, 40, free)
FIELD(xmlParserInput, 44, encoding)
FIELD(xmlParserInput, 48, version)
FIELD(xmlParserInput, 52, standalone)
FIELD(xmlParserInput, 56, id)

// writeError.
SIZE(xmlError, 52)
FIELD(xmlError, 0, domain)
FIELD(xmlError, 4, code)
FIELD(xmlError, 8, message)
FIELD(xmlError, 12, level)
FIELD(xmlError, 16, file)
FIELD(xmlError, 20, line)
FIELD(xmlError, 24, str1)
FIELD(xmlError, 28, str2)
FIELD(xmlError, 32, str3)
FIELD(xmlError, 36, int1)
FIELD(xmlError, 40, int2)
FIELD(xmlError, 44, ctxt)
FIELD(xmlError, 48, node)

// The table of handlers, a word each in the order hookSax counts them.
SIZE(xmlSAXHandler, 128)
SIZE(xmlSAXHandlerV1, 112)
FIELD(xmlSAXHandler, 4 * 0, internalSubset)
FIELD(xmlSAXHandler, 4 * 1, isStandalone)
FIELD(xmlSAXHandler, 4 * 2, hasInternalSubset)
FIELD(xmlSAXHandler, 4 * 3, hasExternalSubset)
FIELD(xmlSAXHandler, 4 * 4, resolveEntity)
FIELD(xmlSAXHandler, 4 * 5, getEntity)
FIELD(xmlSAXHandler, 4 * 6, entityDecl)
FIELD(xmlSAXHandler, 4 * 7, notationDecl)
FIELD(xmlSAXHandler, 4 * 8, attributeDecl)
FIELD(xmlSAXHandler, 4 * 9, elementDecl)
FIELD(xmlSAXHandler, 4 * 10, unparsedEntityDecl)
FIELD(xmlSAXHandler, 4 * 11, setDocumentLocator)
FIELD(xmlSAXHandler, 4 * 12, startDocument)
FIELD(xmlSAXHandler, 4 * 13, endDocument)
FIELD(xmlSAXHandler, 4 * 14, startElement)
FIELD(xmlSAXHandler, 4 * 15, endElement)
FIELD(xmlSAXHandler, 4 * 16, reference)
FIELD(xmlSAXHandler, 4 * 17, characters)
FIELD(xmlSAXHandler, 4 * 18, ignorableWhitespace)
FIELD(xmlSAXHandler, 4 * 19, processingInstruction)
FIELD(xmlSAXHandler, 4 * 20, comment)
FIELD(xmlSAXHandler, 4 * 21, warning)
FIELD(xmlSAXHandler, 4 * 22, error)
FIELD(xmlSAXHandler, 4 * 23, fatalError)
FIELD(xmlSAXHandler, 4 * 24, getParameterEntity)
FIELD(xmlSAXHandler, 4 * 25, cdataBlock)
FIELD(xmlSAXHandler, 4 * 26, externalSubset)
FIELD(xmlSAXHandler, 4 * 27, initialized)
FIELD(xmlSAXHandler, 4 * 28, _private)
FIELD(xmlSAXHandler, 4 * 29, startElementNs)
FIELD(xmlSAXHandler, 4 * 30, endElementNs)
FIELD(xmlSAXHandler, 4 * 31, serror)
FIELD(xmlSAXHandlerV1, 4 * 26, externalSubset)
FIELD(xmlSAXHandlerV1, 4 * 27, initialized)

// showContent, showValues.
SIZE(xmlElementContent, 28)
FIELD(xmlElementContent, 0, type)
FIELD(xmlElementContent, 4, ocur)
FIELD(xmlElementContent, 8, name)
FIELD(xmlElementContent, 12, c1)
FIELD(xmlElementContent, 16, c2)
FIELD(xmlElementContent, 20, parent)
FIELD(xmlElementContent, 24, prefix)
SIZE(xmlEnumeration, 8)
FIELD(xmlEnumeration, 0, next)
FIELD(xmlEnumeration, 4, name)

// What is written out.
SIZE(xmlBuffer, 20)
FIELD(xmlBuffer, 0, content)
FIELD(xmlBuffer, 4, use)
FIELD(xmlBuffer, 8, size)
FIELD(xmlBuffer, 12, alloc)
FIELD(xmlBuffer, 16, contentIO)
SIZE(xmlOutputBuffer, 32)
FIELD(xmlOutputBuffer, 0, context)
FIELD(xmlOutputBuffer, 4, writecallback)
FIELD(xmlOutputBuffer, 8, closecallback)
FIELD(xmlOutputBuffer, 12, encoder)
FIELD(xmlOutputBuffer, 16, buffer)
FIELD(xmlOutputBuffer, 20, conv)
FIELD(xmlOutputBuffer, 24, written)
FIELD(xmlOutputBuffer, 28, error)
SIZE(xmlCharEncodingHandler, 20)
FIELD(xmlCharEncodingHandler, 0, name)

// XPath.
SIZE(xmlNodeSet, 12)
FIELD(xmlNodeSet, 0, nodeNr)
FIELD(xmlNodeSet, 4, nodeMax)
FIELD(xmlNodeSet, 8, nodeTab)
SIZE(xmlXPathObject, 40)
FIELD(xmlXPathObject, 0, type)
FIELD(xmlXPathObject, 4, nodesetval)
FIELD(xmlXPathObject, 8, boolval)
FIELD(xmlXPathObject, 12, floatval)
FIELD(xmlXPathObject, 20, stringval)
SIZE(xmlXPathContext, 204)
FIELD(xmlXPathContext, 0, doc)
FIELD(xmlXPathContext, 4, node)
FIELD(xmlXPathContext, 40, funcHash)
FIELD(xmlXPathContext, 68, contextSize)
FIELD(xmlXPathContext, 72, proximityPosition)
FIELD(xmlXPathContext, 128, userData)
FIELD(xmlXPathContext, 132, error)
FIELD(xmlXPathContext, 136, lastError)
