#include "guest.h"

static int written(void* context, const char* s, int n) {
    bytes((const char*)context, s, n);
    return n;
}
static int closed(void* context) {
    say("%s closed", (const char*)context);
    return 0;
}

static void buffer_says(const char* what, xmlBufferPtr b) {
    say("%s: use %u, size enough %d, the length %d, the function's content is the struct's %d", what, b->use, b->size > b->use,
        xmlBufferLength(b), xmlBufferContent(b) == b->content);
    bytes("  content", b->content, (int)b->use);
}

static void file_says(const char* name) {
    char s[2000];
    FILE* f = fopen(file(name), "r");
    const int n = f ? (int)fread(s, 1, sizeof s, f) : -1;
    if (f) fclose(f);
    bytes(name, s, n);
}

static void buffers(void) {
    xmlBufferPtr b = xmlBufferCreate();
    say("BufferCreate: use %u size %u", b->use, b->size);
    say("BufferAdd %d", xmlBufferAdd(b, X("added text"), 5));
    xmlBufferCat(b, X(" cat"));
    xmlBufferCCat(b, " ccat");
    xmlBufferWriteCHAR(b, X(" CHAR"));
    xmlBufferWriteChar(b, " char");
    buffer_says("a buffer", b);
    xmlBufferAddHead(b, X("head "), 5);
    xmlBufferWriteQuotedString(b, X("it's"));
    xmlBufferWriteQuotedString(b, X("a \"b\" 'c'"));
    buffer_says("...with more", b);
    say("BufferShrink %d", xmlBufferShrink(b, 5));
    buffer_says("...shrunk", b);
    // Cut by hand, as a program does to take back the last bytes.
    b->content[b->use -= 3] = 0;
    xmlBufferCat(b, X("|"));
    buffer_says("...cut by hand", b);
    say("BufferGrow %d", xmlBufferGrow(b, 1000) > 0);
    for (int i = 0; i < 300; ++i) xmlBufferCat(b, X("0123456789"));
    say("a long one: use %u, size enough %d", b->use, b->size > b->use);
    xmlBufferEmpty(b);
    buffer_says("...emptied", b);
    xmlBufferCat(b, X("detached"));
    owned("BufferDetach", xmlBufferDetach(b));
    say("...and nothing is left: %u", b->use);
    xmlBufferFree(b);
    b = xmlBufferCreateSize(64);
    say("BufferCreateSize: use %u size %u", b->use, b->size);
    xmlBufferFree(b);
}

static void writing(void) {
    xmlDocPtr d = parse("<!DOCTYPE a><a x=\"1 &amp; '2'\"><b>text\xc3\xa9</b><c/><d></d><!--e--></a>");
    xmlNodePtr root = xmlDocGetRootElement(d);
    xmlChar* s;
    int n;
    xmlDocDumpFormatMemory(d, &s, &n, 1);
    bytes("DocDumpFormatMemory", s, n);
    xmlFree(s);
    xmlDocDumpMemoryEnc(d, &s, &n, "ISO-8859-1");
    bytes("DocDumpMemoryEnc", s, n);
    xmlFree(s);
    xmlDocDumpFormatMemoryEnc(d, &s, &n, "UTF-16", 1);
    bytes("DocDumpFormatMemoryEnc", s, n);
    xmlFree(s);
    xmlSaveNoEmptyTags = 1;
    dump("xmlSaveNoEmptyTags", d);
    xmlSaveNoEmptyTags = 0;
    xmlIndentTreeOutput = 0;
    xmlDocDumpFormatMemory(d, &s, &n, 1);
    bytes("xmlIndentTreeOutput 0", s, n);
    xmlFree(s);
    xmlIndentTreeOutput = 1;
    xmlTreeIndentString = "\t";
    xmlDocDumpFormatMemory(d, &s, &n, 1);
    bytes("xmlTreeIndentString", s, n);
    xmlFree(s);
    xmlTreeIndentString = "  ";
    xmlBufferPtr b = xmlBufferCreate();
    say("NodeDump %d", xmlNodeDump(b, d, root->children, 0, 0));
    say("NodeDump, formatted, to the same %d", xmlNodeDump(b, d, root, 2, 1));
    buffer_says("...", b);
    xmlBufferEmpty(b);
    say("NodeBufGetContent %d", xmlNodeBufGetContent(b, root));
    buffer_says("...", b);
    xmlBufferEmpty(b);
    xmlAttrSerializeTxtContent(b, d, root->properties, X("<&\">\n"));
    buffer_says("AttrSerializeTxtContent", b);
    xmlBufferEmpty(b);
    say("htmlNodeDump %d", htmlNodeDump(b, d, root));
    buffer_says("...", b);
    xmlBufferEmpty(b);
    xmlSaveCtxtPtr save = xmlSaveToBuffer(b, "UTF-8", XML_SAVE_FORMAT | XML_SAVE_NO_DECL);
    say("SaveDoc %ld", xmlSaveDoc(save, d));
    say("SaveClose %d", xmlSaveClose(save));
    buffer_says("SaveToBuffer", b);
    xmlBufferEmpty(b);
    save = xmlSaveToBuffer(b, 0, XML_SAVE_NO_EMPTY);
    xmlSaveTree(save, root);
    xmlSaveFlush(save);
    buffer_says("SaveTree, flushed", b);
    xmlSaveClose(save);
    xmlBufferFree(b);
    save = xmlSaveToIO(written, closed, (void*)"SaveToIO", 0, XML_SAVE_FORMAT);
    xmlSaveDoc(save, d);
    xmlSaveClose(save);
    save = xmlSaveToFilename(file("saved.xml"), 0, 0);
    xmlSaveDoc(save, d);
    xmlSaveClose(save);
    file_says("saved.xml");
    say("SaveFile %d", xmlSaveFile(file("file.xml"), d));
    file_says("file.xml");
    say("SaveFormatFile %d", xmlSaveFormatFile(file("file.xml"), d, 1));
    file_says("file.xml");
    say("SaveFormatFileEnc %d", xmlSaveFormatFileEnc(file("file.xml"), d, "ISO-8859-1", 1));
    file_says("file.xml");
    say("SaveFileEnc %d", xmlSaveFileEnc(file("file.xml"), d, "UTF-8"));
    say("a folder that is not there: %d", xmlSaveFile(file("no/such.xml"), d));
    FILE* f = fopen(file("stream.xml"), "w");
    say("DocDump %d", xmlDocDump(f, d));
    xmlElemDump(f, d, root->children);
    say("DocFormatDump %d", xmlDocFormatDump(f, d, 1));
    fclose(f);
    file_says("stream.xml");
    xmlFreeDoc(d);
}

static void outputs(void) {
    xmlDocPtr d = parse("<a><b>\xe4\xb8\x80</b></a>");
    xmlOutputBufferPtr o = xmlOutputBufferCreateIO(written, closed, (void*)"an output", 0);
    say("OutputBufferWrite %d %d", xmlOutputBufferWrite(o, 5, "bytes"), xmlOutputBufferWriteString(o, " and a string"));
    xmlNodeDumpOutput(o, d, xmlDocGetRootElement(d), 0, 1, "UTF-8");
    say("OutputBufferFlush %d, error %d, written %d", xmlOutputBufferFlush(o), o->error, o->written);
    say("OutputBufferClose %d", xmlOutputBufferClose(o));
    o = xmlAllocOutputBuffer(0);
    xmlOutputBufferWriteString(o, "kept");
    say("AllocOutputBuffer: size %d", (int)xmlOutputBufferGetSize(o));
    text("...", xmlOutputBufferGetContent(o));
    say("...closed %d", xmlOutputBufferClose(o));
    xmlBufferPtr b = xmlBufferCreate();
    o = xmlOutputBufferCreateBuffer(b, xmlFindCharEncodingHandler("ISO-8859-1"));
    xmlOutputBufferWriteString(o, "caf\xc3\xa9");
    xmlOutputBufferClose(o);
    buffer_says("OutputBufferCreateBuffer", b);
    xmlBufferFree(b);
    o = xmlOutputBufferCreateFilename(file("out.xml"), 0, 0);
    say("SaveFileTo %d", xmlSaveFileTo(o, d, "UTF-8"));
    file_says("out.xml");
    FILE* f = fopen(file("out.xml"), "w");
    o = xmlOutputBufferCreateFile(f, 0);
    say("SaveFormatFileTo %d", xmlSaveFormatFileTo(o, d, 0, 1));
    fclose(f);
    file_says("out.xml");
    xmlFreeDoc(d);
    htmlDocPtr h = htmlReadDoc(X("<p>a<br>b"), 0, 0, HTML_PARSE_NOERROR);
    o = xmlOutputBufferCreateIO(written, 0, (void*)"html", 0);
    htmlDocContentDumpOutput(o, h, 0);
    htmlNodeDumpFormatOutput(o, h, xmlDocGetRootElement(h), 0, 0);
    xmlOutputBufferClose(o);
    say("htmlSaveFile %d", htmlSaveFile(file("out.html"), h));
    file_says("out.html");
    say("htmlSaveFileFormat %d", htmlSaveFileFormat(file("out.html"), h, "UTF-8", 0));
    file_says("out.html");
    xmlFreeDoc(h);
}

void output(void) {
    buffers();
    writing();
    outputs();
}
