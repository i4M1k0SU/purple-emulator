// The offsets the bridge writes libxml2's structs at, against libxml2's own
// headers compiled for armv7. Nothing here runs: tests/checks/libxml2.py
// compiles it, and a number that is wrong does not compile.
//
// fields.inc is made by the check from the tables of
// core/src/bridge/xml_bridge/state.mm, a FIELD(struct, offset, member) for each
// row, so that a row is written down once. Below it is what the bridge writes
// by hand, word by word.
#include "guest.h"

#include <libxml/chvalid.h>
#include <libxml/debugXML.h>
#include <libxml/globals.h>
#include <libxml/schemasInternals.h>
#include <libxml/xpointer.h>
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
FIELD(xmlXPathObject, 24, user)
FIELD(xmlXPathObject, 28, index)
FIELD(xmlXPathObject, 32, user2)
FIELD(xmlXPathObject, 36, index2)
FIELD(xmlXPathContext, 16, varHash)
FIELD(xmlXPathContext, 76, xptr)
FIELD(xmlXPathContext, 80, here)
FIELD(xmlXPathContext, 84, origin)
FIELD(xmlXPathContext, 88, nsHash)
FIELD(xmlXPathContext, 92, varLookupFunc)
FIELD(xmlXPathContext, 96, varLookupData)
FIELD(xmlXPathContext, 100, extra)
FIELD(xmlXPathContext, 104, function)
FIELD(xmlXPathContext, 108, functionURI)
FIELD(xmlXPathContext, 112, funcLookupFunc)
FIELD(xmlXPathContext, 116, funcLookupData)
FIELD(xmlXPathContext, 188, debugNode)
FIELD(xmlXPathContext, 196, flags)
SIZE(xmlXPathParserContext, 48)
FIELD(xmlXPathParserContext, 0, cur)
FIELD(xmlXPathParserContext, 4, base)
FIELD(xmlXPathParserContext, 8, error)
FIELD(xmlXPathParserContext, 12, context)
FIELD(xmlXPathParserContext, 16, value)
FIELD(xmlXPathParserContext, 20, valueNr)
FIELD(xmlXPathParserContext, 24, valueMax)
FIELD(xmlXPathParserContext, 28, valueTab)
FIELD(xmlXPathParserContext, 32, comp)
FIELD(xmlXPathParserContext, 36, xptr)
FIELD(xmlXPathParserContext, 40, ancestor)
FIELD(xmlXPathParserContext, 44, valueFrame)
SIZE(xmlLocationSet, 12)
FIELD(xmlLocationSet, 0, locNr)
FIELD(xmlLocationSet, 4, locMax)
FIELD(xmlLocationSet, 8, locTab)

// enum Var: a thread's variables.
// Each name is a macro as well, for the variable of the thread that asks.
#undef xmlParserVersion
#undef xmlDefaultSAXLocator
#undef xmlDefaultSAXHandler
#undef docbDefaultSAXHandler
#undef htmlDefaultSAXHandler
#undef xmlFree
#undef xmlMalloc
#undef xmlMemStrdup
#undef xmlRealloc
#undef xmlGenericError
#undef xmlStructuredError
#undef xmlGenericErrorContext
#undef oldXMLWDcompatibility
#undef xmlBufferAllocScheme
#undef xmlDefaultBufferSize
#undef xmlSubstituteEntitiesDefaultValue
#undef xmlDoValidityCheckingDefaultValue
#undef xmlGetWarningsDefaultValue
#undef xmlKeepBlanksDefaultValue
#undef xmlLineNumbersDefaultValue
#undef xmlLoadExtDtdDefaultValue
#undef xmlParserDebugEntities
#undef xmlPedanticParserDefaultValue
#undef xmlSaveNoEmptyTags
#undef xmlIndentTreeOutput
#undef xmlTreeIndentString
#undef xmlRegisterNodeDefaultValue
#undef xmlDeregisterNodeDefaultValue
#undef xmlMallocAtomic
#undef xmlLastError
#undef xmlParserInputBufferCreateFilenameValue
#undef xmlOutputBufferCreateFilenameValue
#undef xmlStructuredErrorContext
SIZE(xmlGlobalState, 516)
FIELD(xmlGlobalState, 0, xmlParserVersion)
FIELD(xmlGlobalState, 4, xmlDefaultSAXLocator)
FIELD(xmlGlobalState, 20, xmlDefaultSAXHandler)
FIELD(xmlGlobalState, 132, docbDefaultSAXHandler)
FIELD(xmlGlobalState, 244, htmlDefaultSAXHandler)
FIELD(xmlGlobalState, 356, xmlFree)
FIELD(xmlGlobalState, 360, xmlMalloc)
FIELD(xmlGlobalState, 364, xmlMemStrdup)
FIELD(xmlGlobalState, 368, xmlRealloc)
FIELD(xmlGlobalState, 372, xmlGenericError)
FIELD(xmlGlobalState, 376, xmlStructuredError)
FIELD(xmlGlobalState, 380, xmlGenericErrorContext)
FIELD(xmlGlobalState, 384, oldXMLWDcompatibility)
FIELD(xmlGlobalState, 388, xmlBufferAllocScheme)
FIELD(xmlGlobalState, 392, xmlDefaultBufferSize)
FIELD(xmlGlobalState, 396, xmlSubstituteEntitiesDefaultValue)
FIELD(xmlGlobalState, 400, xmlDoValidityCheckingDefaultValue)
FIELD(xmlGlobalState, 404, xmlGetWarningsDefaultValue)
FIELD(xmlGlobalState, 408, xmlKeepBlanksDefaultValue)
FIELD(xmlGlobalState, 412, xmlLineNumbersDefaultValue)
FIELD(xmlGlobalState, 416, xmlLoadExtDtdDefaultValue)
FIELD(xmlGlobalState, 420, xmlParserDebugEntities)
FIELD(xmlGlobalState, 424, xmlPedanticParserDefaultValue)
FIELD(xmlGlobalState, 428, xmlSaveNoEmptyTags)
FIELD(xmlGlobalState, 432, xmlIndentTreeOutput)
FIELD(xmlGlobalState, 436, xmlTreeIndentString)
FIELD(xmlGlobalState, 440, xmlRegisterNodeDefaultValue)
FIELD(xmlGlobalState, 444, xmlDeregisterNodeDefaultValue)
FIELD(xmlGlobalState, 448, xmlMallocAtomic)
FIELD(xmlGlobalState, 452, xmlLastError)
FIELD(xmlGlobalState, 504, xmlParserInputBufferCreateFilenameValue)
FIELD(xmlGlobalState, 508, xmlOutputBufferCreateFilenameValue)
FIELD(xmlGlobalState, 512, xmlStructuredErrorContext)

// What is read: showBuffer and readBuffer, showInfos.
SIZE(xmlParserInputBuffer, 36)
FIELD(xmlParserInputBuffer, 0, context)
FIELD(xmlParserInputBuffer, 4, readcallback)
FIELD(xmlParserInputBuffer, 8, closecallback)
FIELD(xmlParserInputBuffer, 12, encoder)
FIELD(xmlParserInputBuffer, 16, buffer)
FIELD(xmlParserInputBuffer, 20, raw)
FIELD(xmlParserInputBuffer, 24, compressed)
FIELD(xmlParserInputBuffer, 28, error)
FIELD(xmlParserInputBuffer, 32, rawconsumed)
SIZE(xmlParserNodeInfo, 20)
FIELD(xmlParserNodeInfo, 0, node)
FIELD(xmlParserNodeInfo, 4, begin_pos)
FIELD(xmlParserNodeInfo, 8, begin_line)
FIELD(xmlParserNodeInfo, 12, end_pos)
FIELD(xmlParserNodeInfo, 16, end_line)
FIELD(xmlParserCtxt, 72, node_seq.maximum)
FIELD(xmlParserCtxt, 76, node_seq.length)
FIELD(xmlParserCtxt, 80, node_seq.buffer)
FIELD(xmlCharEncodingHandler, 4, input)
FIELD(xmlCharEncodingHandler, 8, output)

// readValid, showValid, and the one in a parser's context.
SIZE(xmlValidCtxt, 64)
FIELD(xmlValidCtxt, 0, userData)
FIELD(xmlValidCtxt, 4, error)
FIELD(xmlValidCtxt, 8, warning)
FIELD(xmlValidCtxt, 32, doc)
FIELD(xmlValidCtxt, 36, valid)
FIELD(xmlValidCtxt, 40, vstate)
FIELD(xmlValidCtxt, 44, vstateNr)
FIELD(xmlValidCtxt, 48, vstateMax)
FIELD(xmlValidCtxt, 52, vstateTab)

// showEntry: what the tables of a DTD and of a document hold.
SIZE(xmlNotation, 12)
FIELD(xmlNotation, 0, name)
FIELD(xmlNotation, 4, PublicID)
FIELD(xmlNotation, 8, SystemID)
SIZE(xmlRef, 20)
FIELD(xmlRef, 4, value)
FIELD(xmlRef, 8, attr)
FIELD(xmlRef, 12, name)
FIELD(xmlRef, 16, lineno)
SIZE(xmlID, 24)
FIELD(xmlID, 4, value)
FIELD(xmlID, 8, attr)
FIELD(xmlID, 12, name)
FIELD(xmlID, 16, lineno)
FIELD(xmlID, 20, doc)

// HTML's elements and entities.
SIZE(htmlElemDesc, 36)
FIELD(htmlElemDesc, 0, name)
FIELD(htmlElemDesc, 4, startTag)
FIELD(htmlElemDesc, 5, endTag)
FIELD(htmlElemDesc, 6, saveEndTag)
FIELD(htmlElemDesc, 7, empty)
FIELD(htmlElemDesc, 8, depr)
FIELD(htmlElemDesc, 9, dtd)
FIELD(htmlElemDesc, 10, isinline)
FIELD(htmlElemDesc, 12, desc)
FIELD(htmlElemDesc, 16, subelts)
FIELD(htmlElemDesc, 20, defaultsubelt)
FIELD(htmlElemDesc, 24, attrs_opt)
FIELD(htmlElemDesc, 28, attrs_depr)
FIELD(htmlElemDesc, 32, attrs_req)
SIZE(htmlEntityDesc, 12)
FIELD(htmlEntityDesc, 0, value)
FIELD(htmlEntityDesc, 4, name)
FIELD(htmlEntityDesc, 8, desc)

// An address taken apart, a class of characters, the shell, a wrapper.
SIZE(xmlURI, 44)
FIELD(xmlURI, 0, scheme)
FIELD(xmlURI, 4, opaque)
FIELD(xmlURI, 8, authority)
FIELD(xmlURI, 12, server)
FIELD(xmlURI, 16, user)
FIELD(xmlURI, 20, port)
FIELD(xmlURI, 24, path)
FIELD(xmlURI, 28, query)
FIELD(xmlURI, 32, fragment)
FIELD(xmlURI, 36, cleanup)
FIELD(xmlURI, 40, query_raw)
SIZE(xmlChRangeGroup, 16)
FIELD(xmlChRangeGroup, 0, nbShortRange)
FIELD(xmlChRangeGroup, 4, nbLongRange)
FIELD(xmlChRangeGroup, 8, shortRange)
FIELD(xmlChRangeGroup, 12, longRange)
SIZE(xmlChSRange, 4)
SIZE(xmlChLRange, 8)
SIZE(xmlShellCtxt, 28)
FIELD(xmlShellCtxt, 0, filename)
FIELD(xmlShellCtxt, 4, doc)
FIELD(xmlShellCtxt, 8, node)
FIELD(xmlShellCtxt, 12, pctxt)
FIELD(xmlShellCtxt, 16, loaded)
FIELD(xmlShellCtxt, 20, output)
FIELD(xmlShellCtxt, 24, input)
SIZE(xmlDOMWrapCtxt, 16)
FIELD(xmlDOMWrapCtxt, 0, _private)
FIELD(xmlDOMWrapCtxt, 12, getNsForNodeFunc)

// typeShown, facetAt.
SIZE(xmlSchemaType, 120)
FIELD(xmlSchemaType, 4 * 0, type)
FIELD(xmlSchemaType, 4 * 2, name)
FIELD(xmlSchemaType, 4 * 7, subtypes)
FIELD(xmlSchemaType, 4 * 12, flags)
FIELD(xmlSchemaType, 4 * 13, contentType)
FIELD(xmlSchemaType, 4 * 14, base)
FIELD(xmlSchemaType, 4 * 15, baseNs)
FIELD(xmlSchemaType, 4 * 16, baseType)
FIELD(xmlSchemaType, 4 * 21, attributeWildcard)
FIELD(xmlSchemaType, 4 * 22, builtInType)
FIELD(xmlSchemaType, 4 * 26, contentTypeDef)
FIELD(xmlSchemaType, 4 * 28, targetNamespace)
SIZE(xmlSchemaFacet, 40)
FIELD(xmlSchemaFacet, 0, type)
FIELD(xmlSchemaFacet, 8, value)
FIELD(xmlSchemaFacet, 24, fixed)
FIELD(xmlSchemaFacet, 28, whitespace)
FIELD(xmlSchemaFacet, 32, val)
FIELD(xmlSchemaFacet, 36, regexp)
