"""A value whose type another argument names, at the guest's width: CFNumber's
types, NSNumber's constructors and -getValue:, a PDF object's value, a
paragraph style's, an audio file's properties -- and the generator, which
hands no such `void *` over as the guest's address."""

from __future__ import annotations

import re
import subprocess
import sys
import tempfile
from pathlib import Path

from tests.harness import M32RUN, PRIMARY_IMAGE, ROOT, check, read_source
from tests.harness import tier  # noqa: E402


def _numberwidths() -> tuple[str, dict]:
    """What `m32run --numberwidths` said, and each labelled answer's agreement."""
    r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", "--numberwidths"],
                       capture_output=True, text=True, timeout=240)
    if r.returncode != 0:
        raise SystemExit(f"m32run --numberwidths failed:\n{r.stdout[-3000:]}\n{r.stderr[-3000:]}")
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
    out = out[out.find("a value whose type another argument names"):]
    got = {label: want == was
           for label, want, was in re.findall(r"^  (\S.*?) \((\d)\)\s+(\d)$", out, re.M)}
    return out, got


@tier("local")
def check_a_cfnumber_is_made_and_read_at_the_guests_width() -> None:
    """CFNumberCreate, CFNumberGetValue and CFNumberFormatterCreateStringWithValue
    read and write the value at the guest's width of the type they are named,
    and answer as an iPhone 5 on iOS 9 does.

    A long, a CFIndex and an NSInteger are four bytes in the guest and eight
    here, and a CGFloat a float there and a double here. The generated
    bridges handed CoreFoundation the guest's address and the type as it
    came, so a number made of a long 7 read the four bytes after it as its
    high word, and a read of one into a guest's four bytes wrote eight. The
    device answers, for a CGFloat 1.5, CFNumberGetType 5 and a byte size of
    4, and for a long 7 or an NSInteger -7, 3 and 4; Purple Emulator said 6
    and 8, and 4 and 8. Each of the sixteen types is made here from a value at
    its width in the middle of a fence of 0xA5, and an SInt64 of 5000000000
    and a double of 0.1 as well, each read back as each of the sixteen into a
    fence, and held to the device's answers: the type made, the byte size,
    -objCType, the bytes of every read and whether it said the read was exact
    -- an integer read narrower is exact where it fits, which this side's
    CoreFoundation does not say. The device's formatter makes nothing of
    kCFNumberNSIntegerType and kCFNumberCGFloatType. A number this side made
    of an SInt64 an int holds -- a property list's integer, JSON's, a
    formatter's -- is an SInt32 to the guest, as the device's are; one an int
    does not hold, and a Float64, stay as they were made.
    """
    print("\na CFNumber is made and read at the guest's width")
    src = read_source("core/src/bridge/cg_bridge.mm")
    table = src[src.index("static uint32_t guestNumberWidth(uint32_t type, CFNumberType* asked) {"):]
    table = table[:table.index("\n}\n")]
    check("a long, a CFIndex and an NSInteger are asked as an SInt32, a CGFloat as a Float32, "
          "four bytes each, and a type that is none is nothing",
          ("case kCFNumberLongType: case kCFNumberCFIndexType: case kCFNumberNSIntegerType:\n"
           "            *asked = kCFNumberSInt32Type;\n            return 4;" in table,
           "case kCFNumberCGFloatType:\n            *asked = kCFNumberFloat32Type;\n            return 4;" in table,
           "default:\n            return 0;" in table),
          (True, True, True))
    typed = src[src.index('if (sym == "_CFNumberCreate") {'):]
    check("CFNumberCreate, CFNumberGetValue and the formatter's spelling are answered by the table, "
          "a long long made untagged, a narrowing exact where it fits, the two abstract types "
          "spelt as nothing",
          (typed.count("guestNumberWidth(type, &asked)"),
           "memory.writeBytes(out, bytes, width);" in typed,
           "guestNumberWidth(type, &asked)" in src[src.index('if (sym == "_CFNumberFormatterGetValueFromString") {'):],
           "? kCFAllocatorMalloc" in typed,
           "exact = whole >= -top - 1 && whole <= top;" in typed,
           "type == kCFNumberNSIntegerType || type == kCFNumberCGFloatType) {" in typed),
          (3, True, True, True, True, True))
    handles = read_source("core/src/bridge/objc_bridge/handles.mm")
    narrow = handles[handles.index("static void* narrowedHostNumber(void* obj) {"):]
    narrow = narrow[:narrow.index("\n}\n")]
    check("handleFor hands a tagged SInt64 an int holds over as an SInt32",
          ("if (void* narrow = narrowedHostNumber(obj)) obj = narrow;" in handles,
           "if (CFNumberGetType(n) != kCFNumberSInt64Type) return nullptr;" in narrow,
           "if (v < INT32_MIN || v > INT32_MAX) return nullptr;" in narrow),
          (True, True, True))
    if not PRIMARY_IMAGE.exists():
        check("the probe's app is staged", False, True)
        return
    out, got = _numberwidths()
    check("each type, and the two rows more, makes the device's type, byte size and objCType",
          got.get("each type makes the 32-bit type, byte size and objCType"), True)
    check("...every read of every one writes the value at the guest's width, and nothing beside it",
          (got.get("...every read writes the value at the guest's width of its type"),
           got.get("...and nothing beside it")), (True, True))
    check("...and says whether it was exact as the device does",
          got.get("...and says whether it was exact as the device does"), True)
    check("a type that is none of CoreFoundation's makes and writes nothing",
          got.get("a type that is none of CoreFoundation's makes and writes nothing"), True)
    check("a number this side made of an SInt64 an int holds is an SInt32; one it does not, and a "
          "Float64, are as they were made",
          (got.get("a number this side made of an SInt64 an int holds is an SInt32 of 4"),
           got.get("...of one an int does not hold stays SInt64 and 8"),
           got.get("...and of a Float64 stays Float64 and 8"),
           got.get("...and read as a long is the low word, said not to be exact"),
           got.get("...and read as a CGFloat is a float, said not to be")),
          (True,) * 5)
    m = re.search(r"CFNumberFormatterCreateStringWithValue: long NSInteger CFIndex CGFloat SInt64\s+(.*)$",
                  out, re.M)
    check("a formatter spells a long, a CFIndex and an SInt64 read at the guest's width, and makes "
          "nothing of an NSInteger or a CGFloat",
          m.group(1).strip() if m else None, "-7 ? -7 ? -7")


@tier("local")
def check_an_nsnumber_of_an_nsinteger_is_an_int() -> None:
    """NSNumber's constructors make what an iPhone 5 on iOS 9 makes, and
    -getValue: writes the guest's width of a number's type.

    The device makes a number of an NSInteger or a long an SInt32: -objCType
    "i", CFNumberGetType 3, a byte size of 4, -getValue: four bytes; and
    every unsigned constructor of 7 -- an unsigned char's, short's, int's,
    NSUInteger's, long's, long long's -- an "i" as well, while a long long of
    -7 is a "q" of eight bytes. This side's made SInt64s of the first, and a
    guest that sized a buffer by its own @encode(NSInteger) had eight bytes
    written into it. Each is sent here as a guest sends it, and -getValue: of
    each into a fence. A number this side made of an SInt64 an int holds is
    an int to the guest, one of 5000000000 a long long; key-value coding of a
    framework object's CGFloat is a float, of its NSInteger an int, of a real
    double a double, as the device's alpha and tag are. An NSValue of a long
    is four bytes on both sides.
    """
    print("\nan NSNumber of an NSInteger is an int")
    body = read_source("core/src/bridge/objc_bridge/msgsend_body_7.mm")
    arm = body[body.index("    // NSNumber's constructors whose number is not the one this side would"):]
    arm = arm[:arm.index("    // Counted collection constructors.")]
    check("the constructors make an int of the guest's word, an unsigned char's of its byte and a "
          "long long untagged, to NSNumber and its placeholder alone",
          ("if (!super && !stret && (cs.more & CachedSel::kLateCase) &&" in arm,
           "number = (id)CFNumberCreate(nullptr, kCFNumberSInt32Type, &value);" in arm,
           "number = (id)CFNumberCreate(kCFAllocatorMalloc, kCFNumberSInt64Type, &value);" in arm,
           "static_cast<int32_t>(cpu.r[2] & 0xffu)" in arm,
           "object_getClass(receiver) == number_placeholder" in arm,
           "receiver == (id)number_class" in arm),
          (True,) * 6)
    check("key-value coding of a CGFloat getter is answered as a float",
          ("cgfloat = w ? w->guest[0] == 'f' : !selectorReturnsRealDouble(sel_getName(getter));" in arm,
           "value = [(id)CFNumberCreate(nullptr, kCFNumberFloat32Type, &f) autorelease];" in arm),
          (True, True))
    names = read_source("core/src/bridge/objc_bridge/selectors_slots_settings.mm")
    late = names[names.index("static bool msgSendLateName("):]
    late = late[:late.index("\n}\n")]
    check("...and the late arms' gate lets their names through",
          [n for n in ("numberWithInteger:", "numberWithLong:", "initWithInteger:", "initWithLong:",
                       "numberWithUnsignedChar:", "initWithUnsignedChar:", "numberWithLongLong:",
                       "initWithLongLong:", "valueForKey:")
           if f'"{n}",' not in late], [])
    value = body[body.index("        // A bare scalar's -getValue: writes the width of its letter"):]
    value = value[:value.index("        std::vector<Field> fields;")]
    check("a scalar's -getValue: writes its letter's width, no more than is mapped",
          ("case 'i': case 'I': case 'l': case 'L': case 'f': scalar_width = 4; break;" in value,
           "case 'q': case 'Q': case 'd': scalar_width = 8; break;" in value,
           "const uint32_t room = end > buf ? std::min(scalar_width, end - buf) : 0;" in value,
           "memory_.writeBytes(buf, native, want);" in value),
          (True,) * 4)
    if not PRIMARY_IMAGE.exists():
        check("the probe's app is staged", False, True)
        return
    _, got = _numberwidths()
    check("+numberWithInteger:, +numberWithLong: and their initialisers make an int, as "
          "+numberWithInt: does, and -getValue: writes its four bytes",
          (got.get("+numberWithInteger: and +numberWithLong: make an int"),
           got.get("...and so do -initWithInteger: and -initWithLong:"),
           got.get("...as +numberWithInt: does")),
          (True,) * 3)
    check("the unsigned constructors of 7 make an int, and a long long of -7 a long long",
          (got.get("the unsigned constructors of 7 make an int"),
           got.get("+numberWithLongLong: and -initWithLongLong: of -7 make a long long")),
          (True, True))
    check("a number this side made of a long long an int holds is an int, one of 5000000000 not",
          (got.get("...is an int whose -getValue: writes four bytes"),
           got.get("...and one of 5000000000 a long long of eight")),
          (True, True))
    check("key-value coding of a CGFloat is a float, of an NSInteger an int, of a real double a double",
          (got.get("key-value coding of a CGFloat is a float"),
           got.get("...of an NSInteger an int, and of a real double a double")),
          (True, True))
    check("an NSValue of a long is made of four bytes and gives back four",
          (got.get("an NSValue of a long is made of the guest's four bytes"),
           got.get("...and its -getValue: writes four")),
          (True, True))


@tier("local")
def check_a_pdf_object_and_a_paragraph_style_answer_at_the_guests_width() -> None:
    """CGPDFObjectGetValue and CTParagraphStyleGetValueForSpecifier write the
    value of the type their second argument names, at the guest's width.

    A PDF integer is a long and a real a CGFloat, a word each in the guest; a
    name a pointer to a C string, which is given a cell of the guest's; a
    string, an array and a dictionary a reference, which is a handle. A
    paragraph style's CGFloats are four bytes to the guest, and CoreText
    refuses a size smaller than its own type's: handed the guest's honest
    sizeof(CGFloat) it refused every one. Both are asked here of objects made
    here, each into a fence; and the audio file's rule, which the device's
    half of the bridge answers its properties by -- twenty bytes for a
    frame's translation, forty-four an item of a format list -- is held to
    its layouts.
    """
    print("\na PDF object and a paragraph style answer at the guest's width")
    cg = read_source("core/src/bridge/cg_bridge.mm")
    kinds = cg[cg.index("static char paragraphSpecifierKind(uint32_t spec) {"):]
    kinds = kinds[:kinds.index("\n}\n")]
    create = cg[cg.index('if (sym == "_CTParagraphStyleCreate") {'):]
    create = create[:create.index('if (sym == "_CTParagraphStyleGetValueForSpecifier") {')]
    check("a paragraph style is made and asked by one table of what each specifier names, the "
          "options and the tab stops among them, and made in the half the harness has",
          ("case kCTParagraphStyleSpecifierLineBoundsOptions:\n            return 'l';" in kinds,
           "case kCTParagraphStyleSpecifierTabStops:\n            return 'h';" in kinds,
           "const char kind = paragraphSpecifierKind(spec);" in create,
           "options[i] = memory.read<uint32_t>(value_at);" in create,
           "refs[i] = typedToken(memory.read<uint32_t>(value_at), CFArrayGetTypeID());" in create,
           cg.count('if (sym == "_CTParagraphStyleCreate") {'),
           cg.count("paragraphSpecifierKind(spec);")),
          (True, True, True, True, True, 1, 2))
    files = read_source("core/src/bridge/audio_bridge/call_units_files.mm")
    # Each getter asks the rule before it asks the framework with the guest's
    # pointers, and each asker of a size answers in the guest's units.
    getters = re.findall(r"\n        if \(itemsAtGuestWidth\(id, size, data, \[&\]\(UInt32\* n, void\* into\) \{\n"
                         r"(?:                HostCall out\(objc\);[^\n]*\n)?"
                         r"                return (\w+)\(", files)
    sizes = re.findall(r"\n( +)if \(st == noErr\) sizeAtGuestWidth\(id, size\);", files)
    check("a file's, a file stream's and a converter's getters lay their items out by the rule, "
          "and their sizes are said in the guest's units",
          ([s for s in ("_AudioFileStreamGetProperty", "_AudioFileStreamGetPropertyInfo",
                        "_AudioFileStreamSetProperty", "_AudioFileSetProperty", "_AudioConverterGetProperty",
                        "_MusicTrackGetProperty", "_MusicEventIteratorSetEventInfo")
            if f'"{s}"' not in files],
           sorted(getters), len(sizes)),
          ([], ["AudioConverterGetProperty", "AudioFileGetProperty", "AudioFileStreamGetProperty"], 3))
    if not PRIMARY_IMAGE.exists():
        check("the probe's app is staged", False, True)
        return
    _, got = _numberwidths()
    check("CGPDFObjectGetValue: an integer and a real a word each, a boolean a byte, a name a "
          "guest C string, an array and a dictionary tokens, and nothing of a kind it is not",
          (got.get("CGPDFObjectGetValue writes an integer and a real in a word each"),
           got.get("...a boolean in a byte, and a name as a guest C string"),
           got.get("...an array and a dictionary as tokens"),
           got.get("...and nothing for a kind the object is not")),
          (True,) * 4)
    check("CTParagraphStyleGetValueForSpecifier: a CGFloat in a word, an alignment in a byte, "
          "the options in a word, the tab stops a token",
          (got.get("CTParagraphStyleGetValueForSpecifier writes a CGFloat in a word"),
           got.get("...an alignment in a byte and the options in a word"),
           got.get("...the tab stops as a token, and nothing for no specifier")),
          (True,) * 3)
    check("a style the guest makes of every specifier holds each value, and answers it back, at the "
          "guest's width",
          (got.get("CTParagraphStyleCreate takes every specifier's value at the guest's width"),
           got.get("...and each is answered back at the guest's width")),
          (True, True))
    check("an audio file's translations and format list are laid out at the guest's widths",
          (got.get("a frame's translation is twenty bytes and an item of a format list forty-four"),
           got.get("...and items are copied member for member, as many as both hold")),
          (True, True))


@tier("anywhere")
def check_the_generator_hands_over_no_void_another_argument_types() -> None:
    """No generated bridge hands a `void *` another argument types to its
    callee as the guest's address.

    Nothing in a signature says that CFNumberGetValue's `void *` is a long
    when its second argument says kCFNumberLongType, so every such call is
    named in TYPED_BY_ANOTHER_ARGUMENT and never generated: answered by hand
    at the guest's widths, or refused. A `void *` beside a code -- a
    parameter whose type or name says it is a ...Type, a ...PropertyID, a
    specifier -- that is in neither that list nor PLAIN_BESIDE_A_CODE, the
    ones read and found to be the same bytes on both sides, is refused as not
    yet read, so that one the SDK adds cannot be generated before somebody
    has looked; and `--check`, which the build runs, fails a table that
    generates one of the list.
    """
    print("\nthe generator hands over no void* another argument types")
    sys.path.insert(0, str(ROOT))
    import tools.generate_bridges as gb  # noqa: PLC0415

    exact, prefixes = gb.claimed(ROOT)
    unanswered = sorted(n for n in gb.TYPED_BY_ANOTHER_ARGUMENT
                        if not gb.is_claimed("_" + n, exact, prefixes))
    check("every call the list names is answered by hand but the codec's two, which are refused",
          unanswered, ["AudioCodecGetProperty", "AudioCodecSetProperty"])
    check("...and the two lists do not overlap",
          sorted(set(gb.TYPED_BY_ANOTHER_ARGUMENT) & set(gb.PLAIN_BESIDE_A_CODE)), [])
    refused = read_source("docs/generated_bridges_refused.txt")
    check("the refusal list has the group and the two codec calls in it",
          ("\nvoid* typed by another argument  (2)\n" in refused,
           "    _AudioCodecGetProperty    the data is laid out by the property" in refused),
          (True, True))

    # plan() on declarations written here: a listed call, a `void *` beside a
    # property ID nobody listed, a buffer with its length, and the address of
    # a reference.
    parse = gb.Parse()
    parse.typedefs.update({"CFNumberRef": "const struct __CFNumber *", "CFNumberType": "long",
                           "Boolean": "unsigned char", "UInt32": "unsigned int",
                           "FooRef": "struct Foo *", "FooPropertyID": "UInt32"})
    parse.declared.update({"__CFNumber", "Foo"})

    def decl(name, params):
        return gb.Decl(name, "_" + name, "x.h", "Boolean", [(t, t) for t, _ in params], False, False,
                       [n for _, n in params])
    parse.decls.update({
        "CFNumberGetValue": decl("CFNumberGetValue", [("CFNumberRef", "number"), ("CFNumberType", "theType"),
                                                      ("void *", "valuePtr")]),
        "FooGetProperty": decl("FooGetProperty", [("FooRef", "foo"), ("FooPropertyID", "inPropertyID"),
                                                  ("void *", "outData")]),
        "FooWrite": decl("FooWrite", [("FooRef", "foo"), ("const void *", "bytes"), ("UInt32", "length")]),
        "FooCopyValue": decl("FooCopyValue", [("FooRef", "foo"), ("void *", "valueTypeRefPtr")]),
    })
    gm, hm = gb.Model(parse, gb.ILP32), gb.Model(parse, gb.LP64)

    def planned(name):
        was, gb.RECORD = gb.RECORD, False
        try:
            return gb.plan(gm, hm, name)
        except gb.Refusal as r:
            return r.group + (" (listed)" if r.detail == gb.TYPED_BY_ANOTHER_ARGUMENT.get(name) else "")
        finally:
            gb.RECORD = was
    check("a listed call is refused for the list's reason, and a void* beside a property ID or "
          "named as a reference's address as not yet read; a buffer with its length is the "
          "guest's address",
          {n: planned(n) for n in ("CFNumberGetValue", "FooGetProperty", "FooCopyValue", "FooWrite")},
          {"CFNumberGetValue": gb.TYPED + " (listed)", "FooGetProperty": gb.TYPED,
           "FooCopyValue": gb.TYPED, "FooWrite": "whpw"})
    gb.PLAIN_BESIDE_A_CODE["FooGetProperty"] = "written here"
    try:
        check("...and one read and found to be plain bytes is generated", planned("FooGetProperty"), "whwp")
    finally:
        del gb.PLAIN_BESIDE_A_CODE["FooGetProperty"]

    # The build's check, fed a table that generates one of the list.
    with tempfile.NamedTemporaryFile("w", suffix=".mm", delete=False) as fh:
        fh.write('    {22, 0x6F436F696475415Full, "_AudioCodecGetProperty", &gen_AudioCodecGetProperty},\n')
        planted = Path(fh.name)
    # A `void *` that is one of the library's own objects is its token, and
    # never null: iOS 16's CAShow faults on both a null and an address.
    table = read_source("core/src/bridge/generated_bridges.mm")
    check("a void* that is an object of the library's is handed over as one",
          (sorted(gb.AN_OBJECT), [f"IOS32_GEN({n}, 'v', 'N')" in table for n in sorted(gb.AN_OBJECT)]),
          (["CAShow"], [True]))
    real, gb.GEN_SOURCE = gb.GEN_SOURCE, planted
    try:
        check("a generated table that hands one over fails the build", gb.check_overlap(), 1)
    finally:
        gb.GEN_SOURCE = real
        planted.unlink(missing_ok=True)
    r = subprocess.run([sys.executable, str(ROOT / "tools/generate_bridges.py"), "--check"],
                       capture_output=True, text=True)
    check("...and the table checked in hands none over", r.returncode, 0)
