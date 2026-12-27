#include "guest.h"

static int written(void* context, const char* s, int n) {
    bytes((const char*)context, s, n);
    return n;
}
static int closed(void* context) {
    say("%s closed", (const char*)context);
    return 0;
}

// The V form, called as a program's own printf-like function calls it.
static int element(xmlTextWriterPtr w, const char* name, const char* format, ...) {
    va_list ap;
    va_start(ap, format);
    const int n = xmlTextWriterWriteVFormatElement(w, X(name), format, ap);
    va_end(ap);
    return n;
}

static void everything(xmlTextWriterPtr w) {
    say("StartDocument %d", xmlTextWriterStartDocument(w, 0, "UTF-8", "yes"));
    say("SetIndent %d, SetIndentString %d", xmlTextWriterSetIndent(w, 1), xmlTextWriterSetIndentString(w, X("  ")));
    xmlTextWriterStartDTD(w, X("a"), X("-//x"), X("a.dtd"));
    xmlTextWriterWriteDTDElement(w, X("a"), X("ANY"));
    xmlTextWriterWriteDTDAttlist(w, X("a"), X("x CDATA #IMPLIED"));
    xmlTextWriterWriteDTDInternalEntity(w, 0, X("e"), X("value"));
    xmlTextWriterWriteDTDNotation(w, X("n"), 0, X("n"));
    say("EndDTD %d", xmlTextWriterEndDTD(w));
    say("StartElement %d", xmlTextWriterStartElement(w, X("a")));
    say("WriteAttribute %d", xmlTextWriterWriteAttribute(w, X("x"), X("1 < \"2\"")));
    xmlTextWriterWriteFormatAttribute(w, X("y"), "%d-%s-%.2f", 5, "five", 5.5);
    xmlTextWriterStartAttribute(w, X("z"));
    xmlTextWriterWriteString(w, X("a & b"));
    say("EndAttribute %d", xmlTextWriterEndAttribute(w));
    xmlTextWriterWriteAttributeNS(w, X("p"), X("q"), X("urn:p"), X("v"));
    xmlTextWriterStartElementNS(w, X("p"), X("b"), 0);
    say("WriteString %d", xmlTextWriterWriteString(w, X("text <&> \xe4\xb8\x80")));
    xmlTextWriterWriteRaw(w, X("<raw/>"));
    xmlTextWriterWriteRawLen(w, X("<raw/>tail"), 6);
    xmlTextWriterWriteFormatString(w, "%s=%lld", "long", 1234567890123LL);
    say("EndElement %d", xmlTextWriterEndElement(w));
    say("WriteElement %d", xmlTextWriterWriteElement(w, X("c"), X("d")));
    xmlTextWriterWriteElement(w, X("empty"), 0);
    xmlTextWriterWriteElementNS(w, X("p"), X("e"), 0, X("f"));
    xmlTextWriterWriteFormatElement(w, X("g"), "%05d", 42);
    say("a V form %d", element(w, "h", "%s %c", "from a list", '!'));
    xmlTextWriterWriteComment(w, X(" note "));
    xmlTextWriterWriteFormatComment(w, "%d", 3);
    xmlTextWriterWritePI(w, X("t"), X("d"));
    xmlTextWriterWriteCDATA(w, X("<raw>"));
    xmlTextWriterStartElement(w, X("data"));
    xmlTextWriterWriteBase64(w, "some bytes", 0, 10);
    xmlTextWriterWriteBinHex(w, "\x01\xff", 0, 2);
    say("FullEndElement %d", xmlTextWriterFullEndElement(w));
    say("EndDocument %d", xmlTextWriterEndDocument(w));
    say("Flush %d", xmlTextWriterFlush(w));
}

void writer(void) {
    xmlBufferPtr b = xmlBufferCreate();
    xmlTextWriterPtr w = xmlNewTextWriterMemory(b, 0);
    everything(w);
    xmlFreeTextWriter(w);
    bytes("NewTextWriterMemory", b->content, (int)b->use);
    xmlBufferEmpty(b);
    // Read while it is being written, after a flush.
    w = xmlNewTextWriterMemory(b, 0);
    xmlTextWriterStartElement(w, X("half"));
    xmlTextWriterWriteString(w, X("way"));
    xmlTextWriterFlush(w);
    bytes("half way", b->content, (int)b->use);
    xmlTextWriterSetQuoteChar(w, '\'');
    xmlTextWriterStartElement(w, X("in"));
    xmlTextWriterWriteAttribute(w, X("q"), X("1"));
    xmlFreeTextWriter(w);
    bytes("freed with elements open", b->content, (int)b->use);
    xmlBufferFree(b);
    xmlOutputBufferPtr o = xmlOutputBufferCreateIO(written, closed, (void*)"the program's output", 0);
    w = xmlNewTextWriter(o);
    everything(w);
    xmlFreeTextWriter(w);
    w = xmlNewTextWriterFilename(file("writer.xml"), 0);
    say("NewTextWriterFilename %d", w != 0);
    xmlTextWriterStartDocument(w, "1.0", "ISO-8859-1", 0);
    xmlTextWriterWriteElement(w, X("a"), X("caf\xc3\xa9"));
    xmlTextWriterEndDocument(w);
    xmlFreeTextWriter(w);
    char s[200];
    FILE* f = fopen(file("writer.xml"), "r");
    bytes("...the file", s, f ? (int)fread(s, 1, sizeof s, f) : -1);
    if (f) fclose(f);
}
