#include "guest.h"

#include <libxml/globals.h>

// The variables as members of the struct a thread's are in, whose names the
// headers' macros hide.
#undef xmlDefaultBufferSize
#undef xmlDefaultSAXHandler
#undef xmlDefaultSAXLocator
#undef xmlGetWarningsDefaultValue
#undef xmlIndentTreeOutput
#undef xmlKeepBlanksDefaultValue
#undef xmlSaveNoEmptyTags
#undef xmlStructuredError
#undef xmlTreeIndentString
#undef htmlDefaultSAXHandler

// Whatever a linker says of Thumb, which the bundled build's does not.
#define SAME(a, b) (((size_t)(a) & ~1u) == ((size_t)(b) & ~1u))

static void one(const char* what, const xmlGlobalState* s) {
    say("%s: %d %d %d %d, %d", what, s->xmlKeepBlanksDefaultValue, s->xmlDefaultBufferSize, s->xmlIndentTreeOutput,
        s->xmlSaveNoEmptyTags, s->xmlGetWarningsDefaultValue);
    text("  indent", s->xmlTreeIndentString);
    say("  handlers: %d %d %d, of the errors %d", SAME(s->xmlDefaultSAXHandler.startElement, xmlSAX2StartElement),
        SAME(s->htmlDefaultSAXHandler.characters, xmlSAX2Characters),
        SAME(s->xmlDefaultSAXLocator.getLineNumber, xmlSAX2GetLineNumber), s->xmlStructuredError == 0);
}

void state_of_thread(void) {
    xmlGlobalStatePtr s = xmlGetGlobalState();
    if (!s) {
        say("no state");
        return;
    }
    one("the thread's state", s);
    s->xmlSaveNoEmptyTags = 0;
}

void state_of_its_own(void) {
    static xmlGlobalState mine;
    memset(&mine, 0x55, sizeof mine);
    xmlInitializeGlobalState(&mine);
    one("a state of its own", &mine);
}
