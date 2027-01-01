"""The tools and the tree: generated bridges, the census, the crawl, and how a source file is cut into parts."""

from __future__ import annotations

from pathlib import Path
import collections
import os
import re
import subprocess
import sys
import tempfile

from tests.harness import (ARMV6_SYMTAB_APP, M32RUN, M32RUN_JIT, PRIMARY, PRIMARY_IMAGE, ROOT, check, damaged_ipa,
                           fixture_image, m32run_jit_is_stale, read_source)
from tests.harness import tier  # noqa: E402
from tools import fixtures  # noqa: E402


@tier("anywhere")
def check_generated_bridges_refuse_a_null_socket() -> None:
    """A generated bridge refuses a null CFSocket or run-loop object anywhere.

    CFSocketCreate answers NULL here on purpose, and GCDAsyncSocket hands that
    to CFSocketCreateRunLoopSource -- the socket is the second argument, after
    the allocator, so the first-position rule missed it and CoreFoundation took
    the launcher down.
    """
    print("\na null socket at a generated bridge")
    m = read_source("core/include/ios32/generated_marshal.h")
    fn = m[m.index("constexpr bool neverNull() {"):]
    fn = fn[:fn.index("\n}\n")]
    check("CFSocket and the run-loop types are never a meaningful null",
          ["__CFSocket" in fn, "__CFRunLoopSource" in fn, "__CFRunLoop>" in fn],
          [True, True, True])
    check("...and a null one is refused in any position",
          "if constexpr (tag == 'N' || detail::neverNull<P>()) {" in m, True)


@tier("local")
def check_token_arguments() -> None:
    """A word the guest hands a framework as a token has to be one.

    A generated bridge resolves an opaque token -- a CFStringRef, a SecKeyRef,
    an AudioFileID -- to a host address. objectFor answers *any* mapped guest
    address with the window base plus it, which is right for an `@` argument
    (a guest Objective-C instance really is an object there) and wrong for a
    token: the guest can only hold one of these because this side handed it
    over.

    A guest that imports SecKeyGetBlockSize and not a bridged
    SecItemCopyMatching, which is where a key comes from, ends the process on
    it: it asks for a key, gets a trap, and hands what it got to the one call
    that would take it -- `fatal signal 11 in SecKeyGetBlockSize`, above this
    bridge's boundary, launcher and all. Answering the consumer of a family
    whose producer traps is worse than answering neither.

    Three shapes, and all three used to reach the framework. The null is the
    one such a guest actually passes, and which token arguments tolerate a
    null is not something this side decides -- the SDK says, and the generator
    now emits a tag of its own for the ones inside CF_ASSUME_NONNULL_BEGIN.
    The probe asks it of an image that imports SecKeyGetBlockSize: the
    private overlay's sec_key_import part (tools/fixtures.py).
    """
    print("\ntoken arguments")
    image = fixture_image("sec_key_import")
    if not image.exists():
        check("the token probe's app is staged", False, True)
        return
    r = subprocess.run(
        [str(M32RUN), str(image), "--classes", "0", "--tokens"],
        capture_output=True, text=True, timeout=300,
    )
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout + r.stderr)
    # The exit code first: every one of these used to be a fatal signal, and a
    # probe that died would have no lines to read at all.
    check("the probe runs to the end rather than faulting", r.returncode, 0)
    check("...and says so itself", "the process is still here" in out, True)
    for what, pat in (
        ("a nil token", r"SecKeyGetBlockSize\(nil\) = (\d+)"),
        ("a mapped guest address", r"of a mapped guest address = (\d+)"),
        ("an import trap", r"of an import trap = (\d+)"),
        ("a handle for the wrong kind of object",
         r"wrong kind of object \(\w+\) = (\d+)"),
    ):
        m = re.search(pat, out)
        check(f"{what} is refused rather than handed over",
              m.group(1) if m else "missing", "0")
    # And the refusal names the symbol and the word, because the cause is
    # always somewhere else: whatever was meant to produce the token.
    check("...and the refusal names the call that would have made it",
          "_SecKeyGetBlockSize was handed" in out, True)
    # The fourth is the one such a guest actually hands over, and the only
    # one that is a token at all: a handle for the keychain query dictionary it
    # built, because SecItemCopyMatching -- which is where a key comes from --
    # traps. CoreFoundation says what each kind of token is, so the refusal can
    # name what it got as well as what was wanted.
    check("...and says what the wrong kind was",
          "is a __NSDictionaryM and not the kind of token it asked for" in out,
          True)

    # The tag really is emitted. A run where the generator stopped marking
    # nonnull tokens would leave the nil case reaching the framework again, and
    # the probe above would say nothing about it -- it would simply die.
    gen = read_source("core/src/bridge/generated_bridges.mm")
    check("SecKeyGetBlockSize's key is tagged as never null",
          "IOS32_GEN(SecKeyGetBlockSize, 'n', 'N')" in gen, True)
    nonnull = len([l for l in gen.splitlines()
                   if l.startswith("IOS32_GEN(") and "'N'" in l])
    # And the type-ID table, which is the same argument one step further: the
    # SDK names the kind, so this side does not guess it.
    kinds = gen.count("IOS32_GEN_TYPEID(")
    check("the kinds come out of CoreFoundation's own functions", kinds > 60,
          True)
    check("...and SecKey is one of them",
          "IOS32_GEN_TYPEID(struct __SecKey, SecKeyGetTypeID);" in gen, True)
    # Most of them are not behind TARGET_OS_IPHONE, and that is deliberate: a
    # guard over all of them would leave the check doing nothing in every host
    # tool, and a host tool is the only place it is tested.
    guarded = gen.split("IOS32_GEN_TYPEID(")[0].count("#if TARGET_OS_IPHONE")
    check("...and they are not all guarded away from the host build",
          gen.count("IOS32_GEN_TYPEID(") - 2 > guarded, True)
    # Not a threshold on a count for its own sake: this is one SDK-wide rule,
    # and a run where it fired for one function is a run where the regular
    # expression stopped matching.
    check("...and it is a rule rather than a special case", nonnull > 400, True)


@tier("anywhere")
def check_copied_pointees() -> None:
    """A pointer to something the two sides lay out differently is copied, and
    how much is copied is only ever what the signature says.

    Nine hundred and forty SDK functions were refused for "it has to be copied,
    and nothing says how long". How to copy was never the missing half: clang's
    record layout for the guest says where each field lies. How long is, and a
    wrong answer to it is not a wrong value -- a run taken for one element is a
    callee writing past a one-element copy on this host's heap. So what is
    checked here is mostly what is *refused*: the functions whose pointer is a
    run with no count beside it must still be in the refusal list, by name,
    with the reason.

    The rules themselves are asked directly, without clang: they read names,
    and a name is all they are given.
    """
    print("\ncopied pointees")
    sys.path.insert(0, str(ROOT))
    import tools.generate_bridges as g

    # A count is the integer beside the pointer whose name is about that
    # pointer. One that counts something else is not, and neither is a size.
    counts = {
        ("tagCount", "tags"): True,
        ("containedTagCount", "containedTags"): True,
        ("tagBufferCount", "tagBuffer"): True,
        ("maxPositions", "positions"): True,
        ("histogram_entries", "histogram"): True,
        ("count", "boundingRects"): True,
        # AudioQueueProcessingTapGetSourceAudio: a number of frames, and then
        # one timestamp.
        ("inNumberFrames", "ioTimeStamp"): False,
        # Bytes, not elements.
        ("packetDescriptionsSize", "packetDescriptionsOut"): False,
        ("maxRangeLength", "ranges"): False,
        ("dataLength", "data"): False,
        ("__N", "__I"): False,
    }
    check("a count is named for the pointer beside it",
          {k: g._counts(*k, bare=True) for k in counts}, counts)
    check("...and before the pointer it has to name it outright",
          [g._counts("numSampleSizeEntries", "sampleSizeArray", bare=False),
           g._counts("sizeArrayEntries", "sizeArrayOut", bare=False),
           g._counts("count", "locations", bare=False)],
          [True, True, False])

    # A name that says a run, with no count, is refused rather than cut to one.
    runs = {
        ("srcs", "holder"): True,            # vImageConvert_AnyToAny
        ("src", "holder"): False,
        ("__Buffer", "holder"): False,       # one DSPSplitComplex of scratch
        ("ranges", "value"): True,
        ("advancesBuffer", "value"): True,
        ("matrix", "value"): False,          # one CGAffineTransform
        ("matrix", "scalar"): True,
        ("histogram", "scalar"): True,
        ("colorComponentsOut", "scalar"): True,
        ("numCiphers", "scalar"): False,     # a count is one number
        ("extraColumnsOnLeft", "scalar"): False,
        ("responseFlags", "scalar"): False,
        ("peerNameLen", "scalar"): False,
    }
    check("a plural or collective name is a run",
          {k: g._says_run(*k) for k in runs}, runs)

    # Whether a copy is written back is the pointee's `const`, read off the
    # spelling as written and through the typedefs that can hide it.
    parse = g.Parse()
    parse.typedefs.update({"CX": "const struct X", "XRef": "const struct X *",
                           "YRef": "struct Y *"})
    m = g.Model(parse, g.LP64)
    constants = {
        "const vImage_Buffer * _Nonnull": True,
        "vImage_Buffer *": False,
        "CX *": True,
        "XRef": True,
        "YRef": False,
        # The pointer's own const says nothing about what it points at.
        "struct Z *const": False,
    }
    check("const is read from the pointee, not the pointer",
          {k: g._pointee_const(m, k) for k in constants}, constants)

    # The length through the whole rule, on signatures written out here.
    def length(params, at, kind, const):
        gp = [(t, t) for t, _ in params]
        around = g.Around(at, [n for _, n in params], gp, gp, const)
        try:
            return g._run_length(m, m, around, kind, "T *")
        except g.Refusal as r:
            return "refused: " + r.detail.split(" -- ")[1].split(",")[0]
    check("a run is as long as the count after it",
          length([("T *", "tags"), ("int", "tagCount")], 0, "value", True), "after")
    check("...or the one before it",
          length([("int", "numSampleSizeEntries"), ("T *", "sampleSizeArray")],
                 1, "scalar", True), "before")
    check("a buffer description is one, whatever vDSP calls it",
          length([("T *", "__A"), ("int", "__IA")], 0, "holder", True), "one")
    check("...but a number vDSP names says nothing",
          length([("T *", "__I"), ("int", "__N")], 0, "scalar", False),
          "refused: one or a run")
    check("a number read through a pointer is a run",
          length([("T *", "decode"), ("int", "shouldInterpolate")], 0, "scalar", True),
          "refused: a number read through a pointer is a run")
    check("an out-parameter with a name of its own is one",
          length([("T *", "lineEndIndex")], 0, "scalar", False), "one")
    check("a pointer shares no count with its neighbour",
          length([("T *", "components"), ("T *", "locations"), ("int", "count")],
                 0, "scalar", True),
          "refused: the name says a run")

    # And what came out of the generator. The tags first.
    gen = read_source("core/src/bridge/generated_bridges.mm")

    def tags(fn):
        hit = re.search(rf"^IOS32_GEN(?:_AS)?\({fn}, (.*)\)$", gen, re.M)
        return hit.group(1).replace("'", "").replace(", ", "") if hit else None
    check("a const vImage_Buffer * is copied in, twice",
          tags("vImageVerticalReflect_Planar8"), "nmmw")
    check("a CFIndex * is copied in and back",
          tags("CFStringGetLineBounds"), "vhsMMM")
    check("a run takes its length from the count after it",
          tags("vImageHistogramCalculation_PlanarF"), "nmAwffw")
    check("an enumeration over four bytes is read where it lies",
          tags("SSLGetProtocolVersionMax"), "wNp")
    check("...and one over a long is copied",
          tags("CFPropertyListCreateWithStream"), "hhhnnMH")

    # The struct itself: the guest's offsets and sizes, this host's members.
    at = gen.index("template <> struct Mirror<struct vImage_Buffer> {")
    mirror = gen[at:gen.index("\n};\n", at)]
    check("a vImage_Buffer is sixteen bytes in the guest",
          "kGuestSize = 16;" in mirror, True)
    check("...a pointer, which is never written back",
          ["io.addr(g + 0, v.data);" in mirror, "kWritable = false;" in mirror],
          [True, True])
    check("...and three counts four bytes wide",
          [f"io.template conv<4>(g + {o}, v.{n});" in mirror
           for o, n in ((4, "height"), (8, "width"), (12, "rowBytes"))],
          [True, True, True])

    # What must not have been generated, each for the reason the list gives.
    refused = read_source("docs/generated_bridges_refused.txt")
    table = set(re.findall(r'^\s*\{\d+, 0x[0-9A-F]+ull, "(_[A-Za-z0-9_]*)"', gen, re.M))

    def why(sym):
        hit = re.search(rf"^    {sym}    (.*)$", refused, re.M)
        return hit.group(1) if hit else "not listed"
    for sym, reason in (
        # Allocates `data`: a host address in a field no guest word can hold.
        ("_vImageBuffer_InitWithCVPixelBuffer",
         "a pointer field the callee may set to host memory"),
        ("_compression_stream_process",
         "a pointer field the callee may set to host memory"),
        # Runs with no count beside them.
        ("_vImageConvert_AnyToAny", "`srcs` -- the name says a run"),
        ("_vImageHistogramSpecification_Planar8",
         "`desired_histogram` -- the name says a run"),
        ("_CGImageCreateWithContentHeadroom",
         "`decode` -- a number read through a pointer is a run"),
        # A vector of indices in one vDSP call and one index in the next.
        ("_vDSP_vsorti", "`__I` -- one or a run"),
        # Not one size: the struct's own count says how many buffers follow.
        ("_AudioCodecAppendInputBufferList", "ends in a run whose length the struct"),
        # Callbacks.
        ("_CFTreeSetContext", "a function pointer field"),
        ("_inflateGetHeader", "a function pointer field (`zalloc`)"),
    ):
        check(f"{sym[1:]} is still refused", sym in table, False)
        check(f"...because {reason.split(' -- ')[-1].strip('`')}",
              reason in why(sym), True)
    # No struct with a pointer field is ever written back. Asked of every
    # entry rather than of the ones named above: an upper-case tag is a
    # pointer the callee writes through, and MirrorOut has no way to return a
    # pointer -- the build would stop, and this says why before it does.
    bodies = {m.group(1): m.group(0) for m in re.finditer(
        r"template <> struct Mirror<([^>]+)> \{\n.*?\n\};\n", gen, re.S)}
    check("the copied structs were emitted", len(bodies) > 10, True)
    check("a struct with a pointer field says it cannot be written back",
          [t for t, body in bodies.items()
           if "io.addr(" in body and "kWritable = true;" in body], [])
    check("the frame keeps as many copies as the generator allows",
          f"kMirrors = {g.MIRRORS_MAX};" in read_source("core/include/ios32/generated_marshal.h"),
          True)
    # The category, which was the largest in the list and is not any more.
    count = re.search(r"^pointee is not laid out the same  \((\d+)\)$", refused, re.M)
    check("the refused pointees are a quarter of what they were",
          int(count.group(1)) < 250 if count else None, True)


@tier("anywhere")
def check_synchronous_callbacks() -> None:
    """A callback is generated only where the declaration says the callee is
    finished with it when the call returns.

    Guest code is entered from the thread that owns it. A thunk the callee
    calls while the bridged call is still in progress, on the calling thread,
    can do that; one kept and called later from a framework's own queue
    cannot. Nothing about a function pointer's type says which it is, so the
    rule reads the two things in a header that do -- CF_NOESCAPE, and a name
    whose verb is the callback -- and what is checked here is mostly what that
    rule must go on refusing, by name.

    The other half is what the callback is handed. A thunk turns host values
    into guest words, and a pointer into the callee's own memory has no guest
    word. Those are refused with the parameter named.
    """
    print("\nsynchronous callbacks")
    sys.path.insert(0, str(ROOT))
    import tools.generate_bridges as g

    sync = {
        # The verb is the callback.
        ("CGPDFArrayApplyBlock", "CGPDFArrayApplierBlock _Nullable"): True,
        ("CTLineEnumerateCaretOffsets", "void (^ _Nonnull)(double)"): True,
        ("CFTreeSortChildren", "CFComparatorFunction"): True,
        ("CMSampleBufferCallForEachSample", "OSStatus (*)(void)"): True,
        ("sec_identity_access_certificates", "void (^ _Nonnull)(id)"): True,
        # Sorted, which is over when the new array is returned.
        ("CTFontCollectionCreateMatchingFontDescriptorsSortedWithCallback",
         "CTFontCollectionSortDescriptorsCallback _Nullable"): True,
        # No verb, but the SDK says the callee does not keep it.
        ("CMBufferQueueResetWithCallback",
         "CF_NOESCAPE void (*)(CMBufferRef _Nonnull, void * _Nullable)"): True,
        # Kept: a source, a handler, a notification, a completion.
        ("CFMachPortCreate", "CFMachPortCallBack"): False,
        ("CMBufferQueueInstallTrigger", "CMBufferQueueTriggerCallback"): False,
        ("AUGraphAddRenderNotify", "AURenderCallback"): False,
        ("SecTrustEvaluateAsync", "SecTrustCallback"): False,
        ("CGAnimateImageAtURLWithBlock", "CGImageSourceAnimationBlock"): False,
        ("AudioQueueNewOutputWithDispatchQueue", "AudioQueueOutputCallbackBlock"): False,
        ("sec_protocol_options_set_verify_block", "sec_protocol_verify_t"): False,
        # A verb and a word for keeping together is not a verb.
        ("CFFooSetSortFunction", "CFComparatorFunction"): False,
        ("CFFooAddApplier", "CFFooApplierFunction"): False,
        # `access` belongs to the lower-case families only.
        ("CFFooAccessValues", "void (^)(void)"): False,
        # The applier is not the verb: nothing says when a filter is run.
        ("CMTagCollectionCountTagsWithFilterFunction",
         "CMTagCollectionTagFilterFunction"): False,
    }
    check("the name or CF_NOESCAPE says a callback is finished with",
          {k: g._synchronous(*k) for k in sync}, sync)

    parts = {
        "CFComparisonResult (*)(const void *, const void *, void *)":
            ("*", "CFComparisonResult", ["const void *", "const void *", "void *"]),
        "void (^ _Nonnull)(double, CFIndex, bool, bool * _Nonnull)":
            ("^", "void", ["double", "CFIndex", "bool", "bool * _Nonnull"]),
        "CF_NOESCAPE OSStatus (*)(CMBufferRef _Nonnull, void * _Nullable)":
            ("*", "OSStatus", ["CMBufferRef _Nonnull", "void * _Nullable"]),
        "void (^)(NSArray<NSString *> * _Nonnull, void (^)(int, int))":
            ("^", "void", ["NSArray<NSString *> * _Nonnull", "void (^)(int, int)"]),
        "__CLPK_logical (*)()": ("*", "__CLPK_logical", []),
        # A function returning a function pointer, and something that is not
        # a function type at all.
        "void (*(*)(int))(void)": None,
        "const float (*)[2]": None,
    }
    check("a function type is taken apart at its own commas",
          {k: g._callback_parts(k) for k in parts}, parts)

    # One parameter of a callback, turned round. Asked with a parse written
    # out here: the widths are the two models', and the rest is spelling.
    parse = g.Parse()
    parse.typedefs.update({
        "CFIndex": "long", "size_t": "unsigned long", "OSStatus": "int",
        "CFTypeRef": "const void *", "CMBufferRef": "CFTypeRef",
        "CGPDFObjectRef": "struct CGPDFObject *",
        "CFComparisonResult": "CFIndex",
    })
    parse.declared.update({"CGPDFObject", "CGPathElement"})
    parse.defined.add("CGPathElement")
    gm, hm = g.Model(parse, g.ILP32), g.Model(parse, g.LP64)

    def word(spelling, is_return=False):
        try:
            return g._callback_word(gm, hm, spelling, spelling,
                                    is_return=is_return, what="cb")
        except g.Refusal as r:
            return "refused: " + r.detail.split(" -- ")[-1][:40]
    words = {
        "CFIndex": "n",
        "size_t": "n",
        "double": "q",
        "bool": "w",
        "OSStatus": "w",
        "CMBufferRef _Nonnull": "h",
        "CGPDFObjectRef _Nonnull": "h",
        "void * _Nullable": "x",
        "bool * _Nonnull": "o",
        "const void *": "refused: it is handed a `const void *`, which is ",
        "const char * _Nonnull": "refused: it is handed `const char * _Nonnull`, me",
        "const struct CGPathElement * _Nonnull":
            "refused: it is handed `const struct CGPathElement",
        "const bool *": "refused: it is handed `const bool *`, memory of t",
        "void (^)(void)": "refused: `void (^)(void)` is a callback of its ow",
    }
    check("a number, a token, the context and a flag can be turned round",
          {k: word(k) for k in words}, words)
    check("the guest's function answers a number",
          [word("CFComparisonResult", True), word("bool", True)], ["n", "w"])
    check("...and not a pointer or an object",
          [word("void * _Nullable", True)[:8], word("CMBufferRef", True)[:8]],
          ["refused:", "refused:"])

    # The context is the one `void *` the call takes after the callback, by
    # name. Through the whole rule, on signatures written out here.
    def callback(name, params, at):
        gp = [(t, t) for t, _ in params]
        around = g.Around(at, [n for _, n in params], gp, gp)
        saved = g.RECORD
        g.RECORD = False
        try:
            tag = g._callback_tag(gm, hm, gp[at], gp[at], name=name, around=around)
            return (tag,) + g.CALLBACKS_MAC[name]
        except g.Refusal as r:
            return "refused: " + r.detail.split(" -- ")[-1][:36]
        finally:
            g.RECORD = saved
            g.CALLBACKS_MAC.pop(name, None)
    apply_fn = "OSStatus (*)(CMBufferRef _Nonnull, void * _Nullable)"
    check("a context is the `void *` after the callback",
          callback("XApplyFunction",
                   [("CFTypeRef", "queue"), (apply_fn, "callback"), ("void *", "refcon")], 1),
          ("k", 2, True, "whx"))
    check("...whatever AudioToolbox prefixes it with",
          callback("XApplyFunction",
                   [(apply_fn, "inCallback"), ("void *", "inClientData")], 0),
          ("k", 1, True, "whx"))
    check("...and not a `void *` that is called something else",
          callback("XApplyFunction",
                   [(apply_fn, "callback"), ("void *", "buffer")], 0),
          "refused: it is handed a `void *`, and the cal")
    check("...nor one of two",
          callback("XApplyFunction",
                   [(apply_fn, "callback"), ("void *", "context"), ("void *", "info")], 0),
          "refused: it is handed a `void *`, and the cal")
    check("...nor one that comes before the callback",
          callback("XApplyFunction",
                   [("void *", "context"), (apply_fn, "callback")], 1),
          "refused: it is handed a `void *`, and the cal")
    # Null is passed on only where the SDK says the callback itself may be
    # null: its own declarator, not a parameter's.
    check("a block the SDK does not call nullable is never null",
          callback("XEnumerateUsingBlock",
                   [("bool (^ _Nonnull)(CFIndex, bool * _Nullable)", "block")], 0),
          ("K", -1, True, "wno"))
    check("...and one it does may be",
          [callback("XEnumerateUsingBlock",
                    [("bool (^ _Nullable)(CFIndex, bool * _Nonnull)", "block")], 0),
           g._callback_nullable("CGPDFArrayApplierBlock _Nullable"),
           g._callback_nullable("CFComparatorFunction")],
          [("K", -1, False, "wno"), True, False])
    check("a callback with no prototype is not called",
          callback("XApplyFunction", [("__CLPK_logical (*)()", "select")], 0),
          "refused: declared without a prototype, so not")
    check("a kept callback is refused before anything is asked of it",
          callback("XSetCallback", [(apply_fn, "callback"), ("void *", "refcon")], 0),
          "refused: kept: the callee may call it later, ")

    # What came out of the generator.
    gen = read_source("core/src/bridge/generated_bridges.mm")
    entries = re.findall(r"^IOS32_GEN_CB\((\w+), IOS32_CB\((.*?)\), (.*)\)$", gen, re.M)
    emitted = {fn: shape for fn, shape, _ in entries}
    plain = lambda s: s.replace("'", "").replace(", ", " ")  # noqa: E731
    for fn, shape in (
        # Context argument 2, a callback that may be null, and
        # bool (size_t, CGPDFObjectRef, void *).
        ("CGPDFArrayApplyBlock", "2 false w n h x"),
        ("CMBufferQueueCallForEachBuffer", "2 true w h x"),
        ("CMBufferQueueResetWithCallback", "2 true v h x"),
        ("CMSampleBufferCallForEachSample", "2 true w h n x"),
        ("CGImageMetadataEnumerateTagsUsingBlock", "-1 true w h h"),
        ("CTLineEnumerateCaretOffsets", "-1 true v q n w o"),
        ("CTFontCollectionCreateMatchingFontDescriptorsSortedWithCallback",
         "2 false n h h x"),
        ("sec_protocol_metadata_access_supported_signature_algorithms", "-1 true v w"),
    ):
        check(f"{fn} is generated with its callback's shape",
              plain(emitted.get(fn, "missing")), shape)
    table = set(re.findall(r'^\s*\{\d+, 0x[0-9A-F]+ull, "(_[A-Za-z0-9_]*)"', gen, re.M))
    check("every callback entry is in the table",
          sorted(fn for fn in emitted if "_" + fn not in table), [])
    # A callback tag anywhere but in an IOS32_GEN_CB would be a thunk with no
    # shape. generated_marshal.h stops the build for it; this says so first.
    check("no callback is emitted without its shape",
          [l for l in gen.splitlines()
           if l.startswith(("IOS32_GEN(", "IOS32_GEN_AS(")) and ("'k'" in l or "'K'" in l)],
          [])
    # The context the shape names is a `void *` of the call's own.
    # The first tag is the call's return, so argument i is tag i + 1.
    check("a shape's context is a pointer argument of the call",
          [fn for fn, shape, tags in entries
           if shape.split(", ")[0] != "-1"
           and plain(tags).split()[1 + int(shape.split(", ")[0])] != "p"],
          [])

    # What must not have been generated, each for the reason the list gives.
    refused = read_source("docs/generated_bridges_refused.txt")

    def why(sym):
        hit = re.search(rf"^    {sym}    (.*)$", refused, re.M)
        return hit.group(1) if hit else "not listed"
    for sym, reason in (
        # Kept, and called from wherever the framework likes.
        ("_CFMachPortCreate", "kept: the callee may call it later"),
        ("_CMBufferQueueInstallTrigger", "kept: the callee may call it later"),
        ("_SecTrustEvaluateAsync", "kept: the callee may call it later"),
        ("_AUGraphAddRenderNotify", "kept: the callee may call it later"),
        ("_CGErrorSetCallback", "kept: the callee may call it later"),
        ("_AudioFileInitializeWithCallbacks", "kept: the callee may call it later"),
        ("_CTFontManagerRegisterFontURLs", "kept: the callee may call it later"),
        # Finished with, and handed something no guest word holds.
        ("_CFTreeSortChildren", "it is handed a `const void *`"),
        ("_CFTreeApplyFunctionToChildren", "it is handed a `const void *`"),
        ("_CGPDFDictionaryApplyBlock", "it is handed `const char * _Nonnull`"),
        ("_CGPathApplyWithBlock", "it is handed `const CGPathElement * _Nonnull`"),
        ("_CMTagCollectionApply", "`CMTag` is a struct by value"),
        # LAPACK's selectors, declared `()`.
        ("_dgees_", "declared without a prototype"),
        # Not parameters.
        ("_CFMachPortGetInvalidationCallBack", "a callback handed *to* the guest"),
        ("_UICellAccessoryPositionAfterAccessoryOfClass",
         "a callback handed *to* the guest"),
    ):
        check(f"{sym[1:]} is still refused", sym in table, False)
        check(f"...because {reason}", reason in why(sym), True)
    # A struct with a callback in it is the other list's, and stays there: CF
    # calls a context's retain and release whenever it lets go of the object.
    check("a context struct is not turned into thunks",
          ["_CFTreeCreate" in table, "a function pointer field" in why("_CFTreeCreate")],
          [False, True])
    # What used to be filed under the same name and never was a callback: a
    # vector by value, which has its own check now that it is generated.
    check("a vector by value is not listed as a callback",
          "__vector_size__" in refused[refused.index("\nfunction pointer  ("):]
          .split("\n" + "-" * 72)[0], False)
    check("rows of floats are read where they lie",
          re.search(r"^IOS32_GEN\(vImageGetPerspectiveWarp, (.*)\)$", gen, re.M).group(1),
          "'n', 'p', 'p', 'p', 'w'")
    count = re.search(r"^function pointer  \((\d+)\)$", refused, re.M)
    check("what is left under the name is callbacks",
          int(count.group(1)) < 100 if count else None, True)

    # The run-time half, which is what makes the rule safe to be wrong about:
    # a thunk finds its call on the thread it is called on, or does nothing.
    m = read_source("core/include/ios32/generated_marshal.h")
    enter = m[m.index("Ret callbackEnter(Ps... ps) {"):]
    enter = enter[:enter.index("\n}\n")]
    check("the call in progress is kept per thread",
          "inline thread_local CallbackRec* t_callback = nullptr;" in m, True)
    check("a thunk with no call of its own on this thread does not enter the guest",
          ["if (!rec || rec->owner != callbackOwner<Id>()) {" in enter,
           enter.index("return Ret();") < enter.index("callbackCall<")],
          [True, True])
    check("plain invoke() refuses a callback tag",
          "a callback argument goes through invokeCb" in m, True)


@tier("anywhere")
def check_structs_and_vectors_by_value() -> None:
    """A struct or a vector passed by value is read as what the guest's
    argument list holds, and refused where that cannot be turned round.

    A hundred and thirty-nine SDK functions were refused because a struct
    they take or return is not a run of whole words, and forty-five because
    vForce passes four floats as one vector. Neither was a question about the
    function. The guest's convention says where the bytes are -- the struct's
    memory image a word at a time through r0-r3 and on to the stack, a vector
    likewise and its answer in r0-r3 -- and that is asked of the compiler in
    the comments beside each rule. What is checked here is the deciding: which
    records are the same bytes, which answers go through a buffer, and that a
    pointer never travels in a direction it cannot. m32run --gen makes the
    calls.

    The rules are asked directly, on declarations written out here.
    """
    print("\nstructs and vectors by value")
    sys.path.insert(0, str(ROOT))
    import tools.generate_bridges as g

    def sides():
        gp, hp = g.Parse(), g.Parse()
        for parse, cgfloat in ((gp, "float"), (hp, "double")):
            parse.typedefs.update({"CGFloat": cgfloat, "XRef": "struct __X *"})
            parse.declared.add("__X")
        return gp, hp, g.Model(gp, g.ILP32), g.Model(hp, g.LP64)

    def record(parses, tag, fields, layouts, union=None):
        for parse, layout in zip(parses, layouts):
            if union is None:
                parse.fields[tag] = [(n, t, t) for n, t in fields]
            else:
                # A union with a bit-field in it is one whose members were
                # not listed at all.
                parse.unions[tag] = None if union == "bits" else [(t, t) for t in union]
            parse.defined.add(tag)
            parse.declared.add(tag)
            parse.layout[tag] = layout

    gp, hp, gm, hm = sides()
    both = (gp, hp)
    floats = ["float"] * 4 + ["float[4]"]
    # GLKit's shape: named floats beside an array of them, aligned alike.
    record(both, "V4", None, [(128, 128, (0, 0)), (128, 128, (0, 0))], union=floats)
    # A double inside: after a char it would sit at four there and eight here.
    record(both, "UD", None, [(64, 32, (0, 0)), (64, 64, (0, 0))],
           union=["double", "char[8]"])
    record(both, "UP", None, [(32, 32, (0, 0)), (64, 64, (0, 0))],
           union=["void *", "int"])
    record(both, "UB", None, [(32, 32, (0,)), (32, 32, (0,))], union="bits")
    check("a union of floats is the same bytes whichever member is live",
          g._union_differs(gm, hm, "V4"), None)
    check("...and not one holding eight bytes, a pointer or a bit-field",
          [(g._union_differs(gm, hm, t) or "same")[:32] for t in ("UD", "UP", "UB")],
          ["a union the two sides give a dif", "a union the two sides give a dif",
           "a union with a bit-field in it"])
    record(both, "UD2", None, [(64, 32, (0, 0)), (64, 32, (0, 0))],
           union=["double", "char[8]"])
    check("...even where the sizes happen to agree",
          (g._union_differs(gm, hm, "UD2") or "same")[:40],
          "a union with a member (double) that is n")

    # Which answers come back in r0. APCS's integer-like: one integer or
    # pointer and nothing else. Everything else goes through the buffer, a
    # four-byte struct of a float or of two shorts included.
    record(both, "I1", [("x", "int")], [(32, 32, (0,))] * 2)
    record(both, "F1", [("x", "float")], [(32, 32, (0,))] * 2)
    record(both, "H2", [("a", "short"), ("b", "short")], [(32, 16, (0, 16))] * 2)
    record(both, "C4", [("c", "char[4]")], [(32, 8, (0,))] * 2)
    record(both, "N1", [("inner", "struct I1")], [(32, 32, (0,))] * 2)
    check("only a lone integer is answered in r0",
          {t: g._integer_like(gm, t) for t in ("I1", "F1", "H2", "C4", "N1", "V4")},
          {"I1": True, "F1": False, "H2": False, "C4": False, "N1": True, "V4": None})

    def image(tag, is_return=False):
        try:
            return g._image_tag(gm, hm, tag, is_return=is_return, name="probe")
        except g.Refusal as r:
            return "refused: " + r.detail.split(" -- ", 1)[1][:44]

    # Six bytes, alike on both sides: copied whole.
    record(both, "Odd", [("a", "short"), ("b", "char"), ("c", "char"), ("d", "short")],
           [(48, 16, (0, 16, 24, 32))] * 2)
    # A short, a long, a CGFloat and a token: twenty-odd bytes here, sixteen
    # there, field by field.
    mixed = [("tag", "short"), ("count", "long"), ("scale", "CGFloat"), ("label", "XRef")]
    record(both, "Mixed", mixed, [(128, 32, (0, 32, 64, 96)), (256, 64, (0, 64, 128, 192))])
    # The same with a pointer into guest memory.
    record(both, "Holder", mixed[:2] + [("bytes", "char *")],
           [(96, 32, (0, 32, 64)), (192, 64, (0, 64, 128))])
    # And one the library makes: something returns it by value.
    record(both, "Minted", [("data", "void *"), ("size", "unsigned long")],
           [(64, 32, (0, 32)), (128, 64, (0, 64))])
    hp.decls["XMake"] = g.Decl("XMake", "_XMake", "x.h", "struct Minted", [], False, False)
    record(both, "Fn", [("call", "void (*)(void)")], [(32, 32, (0,)), (64, 64, (0,))])
    try:
        check("a struct with a short in it is read as its image",
              [image("Odd"), g.MIRRORS["Odd"]["size"], g.MIRRORS["Odd"]["fields"]],
              ["s", 6, [("whole", 0, 6, "")]])
        check("one the two sides lay out differently is read field by field",
              [image("Mixed"), g.MIRRORS["Mixed"]["size"], g.MIRRORS["Mixed"]["fields"]],
              ["s", 16, [("same", 0, 2, "tag"), ("conv", 4, 4, "count"),
                         ("conv", 8, 4, "scale"), ("token", 12, 4, "label")]])
        check("...and is answered the same way, token and all",
              image("Mixed", is_return=True), "s")
        check("a union is read whole", [image("V4"), image("V4", is_return=True)],
              ["s", "s"])
        check("a pointer field goes in as the guest's address",
              [image("Holder"), ("addr", 8, 4, "bytes") in g.MIRRORS["Holder"]["fields"]],
              ["s", True])
        check("...and never comes back",
              image("Holder", is_return=True),
              "refused: handed back with a pointer field, which woul")
        check("a struct the library hands out is not read as the guest's",
              [image("Minted"), image("Minted", is_return=True)],
              ["refused: a pointer field in Minted, which the library",
               "refused: handed back with a pointer field, which woul"])
        check("an integer-like answer is not written into a buffer",
              image("I1", is_return=True),
              "refused: an integer-like answer, which comes back in ")
        check("a float in a struct is", image("F1", is_return=True), "s")
        check("a callback in a struct, a wide union and a bit-field are refused",
              [image("Fn"), image("UD2"), image("UB")],
              ["refused: a function pointer field (`call`), which nee",
               "refused: a union with a member (double) that is not f",
               "refused: a union with a bit-field in it"])
    finally:
        # What the rule wrote down for emit(), which is not this check's.
        for table in (g.MIRRORS, g.IMAGES, g.PLAIN):
            for t in list(table):
                if t in gp.defined:
                    del table[t]
        g.SHAPE_USE.pop("probe", None)
        g.MIRROR_USE.pop("probe", None)
        g._MIRROR_MEMO.clear()
        g._MINTED_MEMO.clear()
        g._UNION_NAMES.clear()

    # A vector: sixteen bytes of float, int or unsigned int, declared alike.
    def vector(count, element, host_element=None):
        spell = lambda e: (f"__attribute__((__vector_size__({count} * "  # noqa: E731
                           f"sizeof({e})))) {e}")
        try:
            return g.tag_for(gm, hm, spell(element), spell(host_element or element),
                             is_return=False, name="probe")
        except g.Refusal as r:
            return f"refused under {r.group}"
    check("four floats or four ints are one vector",
          [vector(4, "float"), vector(4, "int"), vector(4, "unsigned int")],
          ["V", "V", "V"])
    check("...and nothing else is taken for one",
          [vector(2, "float"), vector(8, "float"), vector(2, "double"),
           vector(4, "float", "int")],
          ["refused under vector by value"] * 4)

    # What came out of the generator.
    gen = read_source("core/src/bridge/generated_bridges.mm")
    refused = read_source("docs/generated_bridges_refused.txt")
    table = set(re.findall(r'^\s*\{\d+, 0x[0-9A-F]+ull, "(_[A-Za-z0-9_]*)"', gen, re.M))

    def tags(fn):
        hit = re.search(rf"^IOS32_GEN(?:_AS)?\({fn}, (.*)\)$", gen, re.M)
        return hit.group(1).replace("'", "").replace(", ", "") if hit else None
    check("vForce's vectors are generated",
          {fn: tags(fn) for fn in ("vsinf", "vatan2f", "vclassifyf", "vipowf")},
          {"vsinf": "VV", "vatan2f": "VVV", "vclassifyf": "VV", "vipowf": "VVV"})
    check("...and a pointer to one is the guest's own sixteen bytes",
          [tags("vsincosf"), tags("vremquof"), tags("vtablelookup")],
          ["VVp", "VVVp", "VVp"])
    check("no vector is left refused",
          re.search(r"^vector by value  \(", refused, re.M) is None, True)
    check("GLKit's unions are passed and answered by value",
          {fn: tags(fn) for fn in ("GLKMatrixStackLoadMatrix4", "GLKMatrixStackGetMatrix4",
                                   "GLKMatrixStackRotateWithVector3", "GLKQuaternionAngle",
                                   "GLKMathProject", "NSStringFromGLKMatrix4")},
          {"GLKMatrixStackLoadMatrix4": "vNs", "GLKMatrixStackGetMatrix4": "sN",
           "GLKMatrixStackRotateWithVector3": "vNfs", "GLKQuaternionAngle": "fs",
           "GLKMathProject": "ssssp", "NSStringFromGLKMatrix4": "hs"})
    check("...and a run of them behind a pointer is read where it lies",
          [tags("GLKQuaternionRotateVector3Array"),
           "template <> struct SameBytes<GLKVector3> : std::true_type {};" in gen],
          ["vspn", True])
    # Each is its image, read through a Mirror that copies it whole. Named by
    # the typedef: the file is built as strict C++, where GLKit declares these
    # as structs and `union _GLKMatrix4` names nothing.
    images = re.findall(r"^template <> struct ByValue<(\w[\w ]*)> : "
                        r"detail::ByImage<\1> \{\};$", gen, re.M)
    check("seven GLKit types are read as their image",
          sorted(images), ["GLKMatrix2", "GLKMatrix3", "GLKMatrix4", "GLKQuaternion",
                           "GLKVector2", "GLKVector3", "GLKVector4"])
    bodies = {m.group(1): m.group(0) for m in re.finditer(
        r"template <> struct Mirror<([^>]+)> \{\n.*?\n\};\n", gen, re.S)}
    check("...each with the description it is read through",
          [t for t in images if t not in bodies], [])
    check("a GLKMatrix4 is sixty-four bytes copied whole",
          ["kGuestSize = 64;" in bodies.get("GLKMatrix4", ""),
           "io.template same<64>(g, v);" in bodies.get("GLKMatrix4", "")],
          [True, True])

    # What is still refused, each for the reason the list gives.
    def why(sym):
        hit = re.search(rf"^    {sym}    (.*)$", refused, re.M)
        return hit.group(1) if hit else "not listed"
    for sym, reason in (
        ("_NSCreateHashTable", "a function pointer field (`hash`)"),
        ("_NSEnumerateHashTable", "handed back with a pointer field"),
        ("_BNNSGraphCompileFromFile_v2", "handed back with a pointer field"),
        ("_BNNSGraphGetInputCount", "which the library hands out by value"),
        ("__SparseFromAttributeComplex", "a bit-field"),
        ("_CGConvertColorDataWithFormat",
         "`decode` points at a scalar of a different width"),
    ):
        check(f"{sym.lstrip('_')} is still refused", sym in table, False)
        check(f"...because of {reason.replace('`', '')}", reason in why(sym), True)
    count = re.search(r"^struct by value  \((\d+)\)$", refused, re.M)
    check("what is left names what is wrong with each struct",
          [int(count.group(1)) < 120 if count else None,
           "not a run of whole words" in refused],
          [True, False])

    # The run-time half.
    m = read_source("core/include/ios32/generated_marshal.h")
    check("an image is as many words as cover it, and as many bytes as it is",
          ["static constexpr uint32_t kWords = (kSize + 3) / 4;" in m,
           "w.bytes(words, kSize);" in m],
          [True, True])
    out_visitor = m[m.index("struct ImageOut {"):m.index("template <class T, class M = Mirror<T>>")]
    check("a pointer field cannot be compiled into an answer",
          "template <class M> void addr(uint32_t, M&) {\n        static_assert(never<M>,"
          in out_visitor, True)
    check("a vector answer is four registers",
          ["void ret128(const uint32_t w[4]) {" in m, "f.ret128(words);" in m],
          [True, True])


@tier("anywhere")
def check_a_damaged_archive_does_not_end_the_crawl() -> None:
    """An .ipa that will not unpack is that app's result, not the crawl's end."""
    print("\na damaged archive does not end the crawl")
    driver = read_source("tools/compat/crawl.py")
    check("staging failures are caught per app and recorded as damaged",
          ("except (zlib.error, zipfile.BadZipFile, EOFError, OSError) as e:" in driver,
           '"reason": "damaged-archive"' in driver,
           "if app.key in damaged:" in driver,
           "staged = {a.key: stage(a, data, images, revision) for a in group" in driver),
          (True, True, True, False))


@tier("anywhere")
def check_a_bundle_a_guest_wrote_into_is_removed_whole() -> None:
    """A directory a guest made with no permissions does not outlive the run.

    The crawl removed its staged bundles with shutil.rmtree(ignore_errors=True),
    which cannot list a directory its owner may not read and says nothing. One
    guest makes its save folder inside its own bundle with mode 0, so the bundle
    stayed, and the next run that staged the same app stopped on the assert
    that nothing is in the way.
    """
    print("\na bundle a guest wrote into is removed whole")
    import os
    import tempfile
    from tools.compat import crawl
    with tempfile.TemporaryDirectory() as d:
        t = Path(d)
        bundle = t / "Documents/apps/Game.app"
        saves = bundle / "Saves"
        (saves / "deeper").mkdir(parents=True)
        (saves / "deeper/slot1.sav").write_bytes(b"x")
        (bundle / "Info.plist").write_bytes(b"x")
        os.chmod(saves / "deeper", 0)
        os.chmod(saves, 0)
        crawl.remove_tree(bundle)
        gone = not bundle.exists()
        if not gone:  # leave nothing the temporary directory cannot remove
            for root, dirs, _ in os.walk(t):
                for x in dirs:
                    os.chmod(os.path.join(root, x), 0o700)
        check("a staged bundle holding a mode 0 directory is removed", gone, True)
        link_target = t / "elsewhere"
        (link_target / "keep").mkdir(parents=True)
        os.chmod(link_target / "keep", 0)
        os.symlink(link_target, t / "Documents/apps/Linked.app")
        crawl.remove_tree(t / "Documents/apps/Linked.app")
        kept = (link_target / "keep").exists()
        os.chmod(link_target / "keep", 0o700)
        check("...and what a link in its place points at is not touched", kept, True)
    driver = read_source("tools/compat/crawl.py")
    disk = driver[driver.index("class ThisDisk:"):driver.index("class Simctl(ThisDisk):")]
    check("the run's cleanup and the leftovers' removal both go through it",
          ("                    sim.remove_tree(path)\n" in driver,
           'sim.remove_tree(data / "Documents/apps" / name)' in driver,
           'sim.remove_tree(data / "Documents/apps" / a.dirname())' in driver,
           "    def remove_tree(self, path: Path) -> None:\n"
           '        """A staged bundle removed, whatever the guest wrote into it."""\n'
           "        remove_tree(path)\n" in disk),
          (True, True, True, True))


@tier("anywhere")
def check_a_selector_called_died_is_not_a_death() -> None:
    """The crawl's `died` signal is onGuestDeath's line and not a guest's selector.

    A game's player dies by a method of its own called `died:`, and the trace of
    its return, `<- guest died: = 0x...`, was counted as the app dying: a new
    death in a regression crawl for a run that went on to its end.
    """
    print("\na selector called died: is not a death")
    from tools.compat import crawl

    stamp = "2026-01-01 00:00:00.000 ios32[1:2] ios32: "
    traced = (stamp + "-> guest [Game_Player died:]\n" + stamp + "<- guest died: = 0xac6bc4c00020c\n")
    death = stamp + "com.example.game died: memory fault at 0x00000004 (pc 0x0001f00c)\n"
    runtime = read_source("core/host/guest_runtime.mm")
    check("onGuestDeath's line is the app's identifier, then died:",
          'logf("ios32: %s died: %s", s->app.identifier.UTF8String, detail);' in runtime, True)
    check("a guest selector's call and return are no death",
          "died" in crawl.read_signals(traced), False)
    check("onGuestDeath's line is one, with its detail",
          crawl.read_signals(traced + death).get("died", {}).get("distinct"),
          ["com.example.game died: memory fault at 0x00000004 (pc 0x0001f00c)"])


@tier("anywhere")
def check_a_quiet_guest_that_is_loading_is_not_called_stuck() -> None:
    """Five quiet minutes are not "no progress" while the log shows a load going on.

    An engine that decodes its music into memory before its first frame keeps
    the main thread, and so the walk, for as long as that takes: five and a
    half minutes interpreted, and the crawl called it stuck at five. The stall
    watch's line says the guest is looping, which a main thread waiting for
    ever on a flag says too; the progress line's malloc arena and object heap
    move only while something is loaded. Quiet with those growing waits on, up
    to a cap; quiet without them is stuck at the same five minutes as before.
    """
    print("\na quiet guest that is loading is not called stuck")
    from tools.compat import crawl

    def stall(secs: int, steps: int, verdict: str) -> str:
        return ("2026-01-01 00:00:00.000 ios32[1:2] ios32: the main thread has not returned "
                f"to its run loop for {secs} s (heartbeat 1). The guest has run {steps} steps "
                f"and taken 1631847 traps in the last 5 s, so it is {verdict}. 1008075 of those "
                "traps were the main thread's. 1 calls into it are in flight; the turn is "
                "held for launch for 20 s on thread 7; the bridge was last entered by "
                "thread 7.\n")

    def progress(steps: int, heap: int, objects: int) -> str:
        return ("2026-01-01 00:00:00.000 ios32[1:2] ios32: 23 callbacks, 556 messages, "
                f"{steps} guest steps, 4424 GL calls, 460 handles, 19059 pumps, 25/26 threads "
                f"live, heap {heap}/1027604480, objects {objects}/201326592, gl 4424 al 0 "
                "audio 8, compiled entries 0, double frees 0, stray frees 0, handles "
                "outlived 0, used after 0, is-a-class asked 0 answered from the runtime 0\n")

    noise = "2026-01-01 00:00:00.000 ios32[1:2] ios32: something else\n" * 40
    check("the end of a log gives the looping guest's steps and heaps",
          (crawl.work_mark(progress(100, 10, 5) + noise + stall(20, 9000, "looping")),
           crawl.work_mark(progress(100, 10, 5) + stall(20, 0, "blocked, not looping")),
           crawl.work_mark(stall(20, 9000, "looping") + progress(100, 10, 5)
                           + stall(25, 0, "blocked, not looping")),
           crawl.work_mark(progress(100, 10, 5) + noise),
           crawl.work_mark(stall(20, 9000, "looping"))),
          ((100, 10, 5), None, None, None, None))

    def walk(logs: list[str], quiet: float = 300, cap: float = 900,
             every: float = 10) -> float:
        """Seconds of silence after which the crawl says no-progress; the log
        handed to each look is the next of `logs`, the last one from then on."""
        working = crawl.StillWorking()
        now = 0.0
        while not crawl.no_progress(now, 0.0, working.at, quiet, cap):
            now += every
            working.look(logs[min(int(now / every) - 1, len(logs) - 1)], now)
        return now

    # A load: a progress line a minute, the arena growing, the watch saying
    # looping throughout. Six looks to a line.
    def loading(minutes: int, then: str = "") -> list[str]:
        out = []
        for m in range(minutes):
            text = progress(1000 * (m + 1), (m + 1) << 20, 5) + stall(60 * m, 9000, "looping")
            out += [text] * 6
        return out + ([then] if then else [])

    spinning = [progress(1000 * (i + 1), 4096, 5) + stall(10 * i, 9000, "looping")
                for i in range(200)]
    blocked = [progress(1000, 4096 * (i + 1), 5) + stall(10 * i, 0, "blocked, not looping")
               for i in range(200)]
    returning = [progress(1000 * (i + 1), 4096 * (i + 1), 5) for i in range(200)]
    objects = [progress(1000 * (i + 1), 4096, 64 * (i + 1)) + stall(10 * i, 9000, "looping")
               for i in range(200)]
    check("a guest loading for twenty minutes is given the cap and no more",
          walk(loading(20)), 910.0)
    check("...one that grows only its object heap as well", walk(objects), 910.0)
    # The eighth minute's line is first seen at 430 s, and nothing grows after.
    check("...and one whose load ends is given five minutes from its last growth",
          walk(loading(8, progress(9000, 8 << 20, 5) + stall(480, 9000, "looping"))),
          430.0 + 310.0)
    check("steps without a byte allocated are a spin, stuck at five minutes",
          walk(spinning), 310.0)
    check("a blocked guest is stuck at five minutes whatever its heap says",
          walk(blocked), 310.0)
    check("...and so is one whose main thread is returning",
          walk(returning), 310.0)
    check("a silence asked for past the cap is honoured",
          walk(spinning, quiet=1200), 1210.0)
    check("an event since the work was seen counts from the event",
          (crawl.no_progress(1000.0, 800.0, 400.0, 300, 900),
           crawl.no_progress(1101.0, 800.0, 400.0, 300, 900)), (False, True))
    driver = read_source("tools/compat/crawl.py")
    check("the run asks it, with the cap an argument",
          ("if started is not None and no_progress(now, last_line, working.at,\n"
           "                                               args.quiet, args.quiet_cap):"
           in driver,
           'working.look(log_tail(docs / "ios32.log"), now)' in driver,
           'ap.add_argument("--quiet-cap", type=float, default=900,' in driver,
           "now - last_line > args.quiet:" in driver), (True, True, True, False))
    watch = read_source("core/src/bridge/objc_bridge.mm")
    check("the two lines read are the two the runtime writes",
          ('@"ios32: the main thread has not returned to its run loop for "' in watch,
           '@"%.0f s (heartbeat %llu). The guest has run %llu steps and "' in watch,
           '@"taken %llu traps in the last %.0f s, so it is %s. %llu of "' in watch,
           '? "looping" : "blocked, not looping";'
           in read_source("core/include/ios32/objc_bridge.h"),
           '@"ios32: %llu callbacks, %llu messages, %llu guest steps, %llu GL calls, "\n'
           '           "%zu handles, %llu pumps, %zu/%zu threads live, heap %u/%u, "' in watch,
           '"objects %u/%u, "' in watch), (True,) * 6)


@tier("anywhere")
def check_the_crawl_asks_for_the_identifier_the_list_holds() -> None:
    """An identifier the catalog will not use is asked for as the catalog names it.

    The catalog lists a bundle whose CFBundleIdentifier is empty, holds a
    separator or begins with a dot under the bundle's own name, and the crawl
    asked for the identifier as the archive spelled it: two apps whose
    Info.plist begins `.com.` were never found in the list and never started.
    """
    print("\nthe crawl asks for the identifier the list holds")
    from tools.compat import corpus, crawl

    def app(identifier: str) -> corpus.App:
        return corpus.App(key="k", path="/x/Game.app", source="/x/Game.app",
                          identifier=identifier, name="Game", version="1", executable="Game")

    check("an ordinary identifier, a leading dot, a separator, none",
          [crawl.listed_as(app(i)) for i in ("com.example.game", ".com.example.game",
                                              "com/example", "")],
          ["com.example.game", "Game", "Game", "Game"])
    check("...and a trailing dot is the catalog's to keep, as it is",
          crawl.listed_as(app("com.example.")), "com.example.")
    catalog = read_source("core/host/guest_runtime/runtime_catalog_install.mm")
    driver = read_source("tools/compat/crawl.py")
    check("the catalog's rule and the crawl's are the same three tests",
          ('[ident rangeOfString:@"/"].location != NSNotFound ||' in catalog,
           '[ident hasPrefix:@"."]) {' in catalog,
           'if not i or "/" in i or i.startswith("."):' in driver,
           '"IOS32_AUTOLAUNCH": listed_as(app),' in driver,
           "shelve(data, ident)" in driver),
          (True, True, True, True, True))


@tier("anywhere")
def check_a_damaged_member_is_staged_unless_the_app_needs_it() -> None:
    """The crawl stages a damaged member the way the launcher's installer installs it.

    corpus.extract read every member through zipfile, so one bad CRC-32 or one
    deflate stream that failed part way raised out of the staging, and the app
    went into the results as a damaged archive without having been tried. It
    now writes such a member as far as it decodes, says so in a line, hands the
    names back, and the crawl keeps them in the app's result. A damaged
    Info.plist, executable or library binary still raises, as does an archive
    whose own structure is broken. The archives are the ones the installer's
    check builds; see damaged_ipa.
    """
    import contextlib
    import io
    import plistlib
    import unicodedata
    import zipfile
    from tools.compat import corpus, crawl

    print("\na damaged member is staged unless the app needs it")
    exe = b"\xce\xfa\xed\xfe" + bytes(range(256)) * 64
    sound = b"".join(b"sample %d of a looping sound\n" % i for i in range(20000))
    members = {
        "Game": exe,
        "Sounds/theme.caf": sound,
        "art/title.png": bytes(range(256)) * 300,
        "Frameworks/libextra.dylib": b"\xce\xfa\xed\xfe" + bytes(3000),
        "Frameworks/Extra.framework/Extra": b"\xce\xfa\xed\xfe" + bytes(3000),
        "Frameworks/Extra.framework/Info.plist": plistlib.dumps({"CFBundleExecutable": "Extra"}),
        "Info.plist": plistlib.dumps({"CFBundleExecutable": "Game",
                                      "CFBundleIdentifier": "com.example.game"}),
    }
    cut = 300_001

    def app(ipa: Path, executable: str = "Game") -> corpus.App:
        # Made here rather than found by discover, which reads the Info.plist
        # itself and so cannot be asked about one that is damaged.
        return corpus.App(key=ipa.stem, path="", source=str(ipa), identifier="com.example.game",
                          name="Game", version="", executable=executable,
                          archive=str(ipa), inner="Payload/Game.app/")

    def extract(a: corpus.App, dest: Path) -> tuple[str, list[str], str]:
        """What extract did -- "ok" or the exception's type -- the names it
        handed back, and what it printed, with the temporary directory as TMP."""
        names: list[str] = []
        said = io.StringIO()
        with contextlib.redirect_stdout(said):
            try:
                corpus.extract(a, dest, everything=True, damaged=names)
                how = "ok"
            except Exception as e:  # noqa: BLE001 -- which one is the answer
                how = type(e).__name__
        return how, names, said.getvalue().strip().replace(str(t), "TMP")

    def files(root: Path) -> dict:
        return {str(p.relative_to(root)): p.read_bytes()
                for p in root.rglob("*") if p.is_file()}

    with tempfile.TemporaryDirectory() as tmp:
        t = Path(tmp)

        damaged_ipa(t / "whole.ipa", "Game.app", members)
        found = corpus.discover([t / "whole.ipa"])
        check("a whole archive stages as before and names nothing",
              extract(found[0], t / "whole/Game.app"), ("ok", [], ""))
        check("...every file byte for byte", files(t / "whole/Game.app") == members, True)

        damaged_ipa(t / "crc.ipa", "Game.app", members, bad_crc=("Sounds/theme.caf",))
        how, names, said = extract(corpus.discover([t / "crc.ipa"])[0], t / "crc/Game.app")
        check("a resource whose CRC-32 disagrees is staged and named",
              (how, names), ("ok", ["Sounds/theme.caf"]))
        check("...in a line that names the bundle, how many and which",
              said, "corpus: TMP/crc.ipa: Game.app: 1 damaged member written as far "
                    "as it decodes: Sounds/theme.caf")
        check("...with every byte its stream decoded to, and every other file whole",
              files(t / "crc/Game.app") == members, True)

        damaged_ipa(t / "cut.ipa", "Game.app", members, broken={"Sounds/theme.caf": cut})
        check("a resource whose deflate stream breaks is staged and named",
              extract(app(t / "cut.ipa"), t / "cut/Game.app")[:2], ("ok", ["Sounds/theme.caf"]))
        got = (t / "cut/Game.app/Sounds/theme.caf").read_bytes()
        check("...as far as the stream decoded, and no further",
              (len(got), got == sound[:cut]), (cut, True))

        damaged_ipa(t / "many.ipa", "Game.app", members,
                    bad_crc=("art/title.png", "Frameworks/Extra.framework/Info.plist"),
                    broken={"Sounds/theme.caf": cut})
        check("several damaged members are all named, in archive order",
              extract(app(t / "many.ipa"), t / "many/Game.app")[:2],
              ("ok", ["Sounds/theme.caf", "art/title.png",
                      "Frameworks/Extra.framework/Info.plist"]))

        for n, rel in enumerate(("Game", "Info.plist", "Frameworks/libextra.dylib",
                                 "Frameworks/Extra.framework/Extra")):
            damaged_ipa(t / f"needed{n}.ipa", "Game.app", members, bad_crc=(rel,))
            check(f"a damaged {rel} still stops the staging",
                  extract(app(t / f"needed{n}.ipa"), t / f"needed{n}/Game.app")[:2],
                  ("BadZipFile", []))
        damaged_ipa(t / "exe-cut.ipa", "Game.app", members, broken={"Game": 5000})
        check("...and so does an executable whose stream breaks",
              extract(app(t / "exe-cut.ipa"), t / "exe-cut/Game.app")[:2], ("error", []))
        name = "게임"
        nfd = unicodedata.normalize("NFD", name)
        damaged_ipa(t / "nfd.ipa", "Game.app",
                    {"Info.plist": plistlib.dumps({"CFBundleExecutable": name}),
                     nfd: exe, "Sounds/theme.caf": sound}, bad_crc=(nfd,))
        check("...and an executable named in the other normal form",
              extract(app(t / "nfd.ipa", name), t / "nfd/Game.app")[:2], ("BadZipFile", []))
        # A broken local header is the archive rather than the member, and
        # zipfile finds it on opening the member, before any of its data.
        with zipfile.ZipFile(t / "whole.ipa") as z:
            at = z.getinfo("Payload/Game.app/Sounds/theme.caf").header_offset
        bad = bytearray((t / "whole.ipa").read_bytes())
        bad[at] ^= 0xFF
        (t / "header.ipa").write_bytes(bytes(bad))
        check("a resource whose local header is broken still stops the staging",
              extract(app(t / "header.ipa"), t / "header/Game.app")[:2], ("BadZipFile", []))

        # Through the crawl's own staging, into a stand-in container: the
        # names come back to the caller that writes the app's result.
        names: list[str] = []
        with contextlib.redirect_stdout(io.StringIO()):
            staged = crawl.stage(app(t / "crc.ipa"), t / "container", t / "images", -1,
                                 damaged=names)
        check("the crawl's staging hands the names back",
              (staged == t / "container/Documents/apps/Game.app", names),
              (True, ["Sounds/theme.caf"]))
    driver = read_source("tools/compat/crawl.py")
    check("...and the crawl keeps them in the app's result",
          'v["damaged_members"] = damaged_members[app.key]' in driver, True)


@tier("mac")
def check_census_report_leaves_notes_alone() -> None:
    """The census's directory holds two kinds of file, and only one of them is this tool's.

    Most of what is in it (docs/gaps in the private overlay: census.GAPS) is
    written by tools/census.py --write and
    is the work queue: one file per family, rewritten from the run so that it
    can never keep naming work that is already done. A few are not. Sixty-seven
    lines of one of them are a hand-written record of
    where one guest stopped and what the three diagnostics that misled the
    search have since been changed to say.

    The rule for which files get emptied used to be a list of exceptions --
    `gl-*` and simd-lowering.txt -- and that record matched neither, so the
    next --write would have replaced all of it with a one-line "(0)". The rule
    now is the header the program puts at the top of everything it writes,
    which is a property of the file rather than a list somebody has to
    remember to extend.
    """
    print("\nthe census report")
    sys.path.insert(0, str(ROOT / "tools"))
    argv, sys.argv = sys.argv, ["census.py"]
    try:
        import census
    finally:
        sys.argv = argv
    gaps = ROOT / "build" / "census-gaps-test"
    if gaps.exists():
        for f in gaps.glob("*.txt"):
            f.unlink()
    gaps.mkdir(parents=True, exist_ok=True)
    note = "Where one guest stopped, and what it turned out to be"
    (gaps / "unity-mono-deadlock.txt").write_text(note + "\n\nprose\n")
    (gaps / "opengl-es.txt").write_text(
        "Generated by tools/census.py from 1 apps. Do not edit.\n"
        "    Game\n\n--- OpenGL ES (2)\n    _glFoo\n    _glBar\n")
    was, census.GAPS = census.GAPS, gaps
    try:
        census.write_report([], ["nothing"], {"C++ library": ["__ZNfoo"]},
                            collections.defaultdict(set, {"__ZNfoo": {"an app"}}))
    finally:
        census.GAPS = was
    check("a hand-written note among the census's files survives a rewrite",
          (gaps / "unity-mono-deadlock.txt").read_text().splitlines()[0], note)
    check("...and a family the run no longer has is emptied rather than left "
          "naming work that is done",
          (gaps / "opengl-es.txt").read_text().splitlines()[-1],
          "--- OpenGL ES (0)")
    check("...and the family it does have is written",
          (gaps / "cxx-library.txt").read_text().splitlines()[-1].split(),
          ["__ZNfoo", "an", "app"])
    for f in gaps.glob("*.txt"):
        f.unlink()
    gaps.rmdir()


@tier("mac")
def check_a_link_inside_the_bundle_is_made_and_no_other() -> None:
    """A bundle's links that stay inside it are written; every other is left out.

    Both extractors dropped every link, on the ground that the only one a
    bundle has is codesign's CodeResources. Some bundles give a directory a
    second name with one -- each language's `local/fonts` naming the one
    directory of fonts -- and open their files only through it; a device's
    installer kept the link, and without it every such open fails.

    One archive holds every kind: links to a directory from one level and from
    two, to a file, to another link listed before the link it names, and the
    ones that must not be made -- a target that climbs out of the bundle, an
    absolute one, the bundle itself, a directory the link is in, nothing at
    all, two that name each other, and one whose spelling stays inside the
    bundle while the path it really takes, through an earlier link, comes out
    above it. The installer (m32run --unzip) and the crawl's staging
    (corpus.extract) are each given it and must leave the same links.

    What is held about the result is what the old rule was for: no link
    resolves outside the bundle or to the bundle, a write through any of them
    lands inside it, nothing beside the bundle changes, and a walk that
    follows links ends.
    """
    print("\na link inside the bundle is made, and no other")
    import os
    import stat
    import zipfile
    from tools.compat import corpus

    inner = "Payload/X.app/"
    files = {
        "Info.plist": b"ok",
        "X": b"\xce\xfa\xed\xfe" + b"\0" * 60,
        "base/fonts/arial.txt": b"ascent = 15\n",
        "base/de/local/keep.txt": b"de",
        "a/x/in.txt": b"x",
        "z/y/w/v/keep.txt": b"v",
    }
    # In this order: a link to a link comes before the link it names, and the
    # one that escapes through a/b/c/k comes after it.
    links = [
        ("base/again", "local/fonts"),
        ("base/local/fonts", "../fonts"),
        ("base/de/local/fonts", "../../fonts"),
        ("base/arial", "fonts/arial.txt"),
        ("a/b/c/k", "../../x"),
        ("out", "../etc"),
        ("abs", "/etc/passwd"),
        ("Resources", "."),
        ("base/loop", ".."),
        ("base/de/up", "../../base"),
        ("gone", "nothing"),
        ("base/x1", "x2"),
        ("base/x2", "x1"),
        ("z/y/w/v/e", "../../../../a/b/c/k/../../.."),
        ("long", "base/" + "f" * 1100),
    ]
    want_links = {"base/again": "local/fonts", "base/local/fonts": "../fonts",
                  "base/de/local/fonts": "../../fonts", "base/arial": "fonts/arial.txt",
                  "a/b/c/k": "../../x"}

    def archive(path: Path) -> None:
        with zipfile.ZipFile(path, "w", zipfile.ZIP_DEFLATED) as z:
            for rel, data in files.items():
                z.writestr(inner + rel, data)
            for rel, target in links:
                info = zipfile.ZipInfo(inner + rel)
                info.create_system = 3
                info.external_attr = (stat.S_IFLNK | 0o777) << 16
                z.writestr(info, target)

    def read(p: Path):
        try:
            return p.read_bytes()
        except OSError as why:
            return type(why).__name__

    def found(root: Path) -> dict:
        out = {}
        for d, subdirs, names in os.walk(root):
            for n in subdirs + names:
                p = Path(d) / n
                if p.is_symlink():
                    out[p.relative_to(root).as_posix()] = os.readlink(p)
        return out

    def plain(root: Path) -> set:
        return {(Path(d) / n).relative_to(root).as_posix()
                for d, _s, names in os.walk(root) for n in names
                if not (Path(d) / n).is_symlink()}

    def beside(root: Path) -> list:
        out = []
        for d, subdirs, names in os.walk(root.parent):
            if Path(d) == root.parent:
                subdirs.remove(root.name)
            out += [(Path(d) / n).relative_to(root.parent).as_posix() for n in subdirs + names]
        return sorted(out)

    def held(root: Path) -> dict:
        real_root = os.path.realpath(root)
        got = found(root)
        outside = [rel for rel in got
                   if not os.path.realpath(root / rel).startswith(real_root + os.sep)]
        was = beside(root)
        landed = []
        for rel in sorted(got):
            if (root / rel).is_dir():
                through = root / rel / "written-through"
                through.write_bytes(b"w")
                landed.append(os.path.realpath(through).startswith(real_root + os.sep))
        walked = 0
        for _d, _s, names in os.walk(root, followlinks=True):
            walked += len(names)
            if walked > 10000:
                break
        return {"links": got, "outside": outside,
                "writes inside": all(landed) and len(landed) == 4,
                "beside unchanged": beside(root) == was,
                "walk ends": walked <= 10000}

    with tempfile.TemporaryDirectory() as tmp:
        t = Path(tmp)
        ipa = t / "X.ipa"
        archive(ipa)
        # The directory above each bundle exists and has a sibling in it, so
        # a link that came out above the bundle would resolve, and be seen.
        for side in ("installed", "staged"):
            (t / side / "etc").mkdir(parents=True)
            (t / side / "etc" / "canary").write_bytes(b"c")

        dest = t / "installed" / "X.app"
        dest.mkdir()
        r = subprocess.run([str(M32RUN), "--unzip", str(ipa), str(dest)],
                           capture_output=True, text=True)
        check("the installer takes an archive with every kind of link",
              (r.returncode, r.stdout.strip()), (0, "extracted X.app"))
        got = held(dest)
        check("...and makes the ones that stay inside the bundle, and only those",
              got["links"], want_links)
        check("...a font is read through its language's link, from one level and two",
              (read(dest / "base/local/fonts/arial.txt"),
               read(dest / "base/de/local/fonts/arial.txt")),
              (b"ascent = 15\n", b"ascent = 15\n"))
        check("...and through a link to a file, and a link to a link",
              (read(dest / "base/arial"), read(dest / "base/again/arial.txt")),
              (b"ascent = 15\n", b"ascent = 15\n"))
        check("no link it made leads out of the bundle, or to the bundle",
              got["outside"], [])
        check("...a write through each one lands inside it",
              got["writes inside"], True)
        check("...nothing beside the bundle was made or changed",
              (got["beside unchanged"], (t / "installed/etc/canary").read_bytes(),
               sorted(p.name for p in (t / "installed").iterdir())),
              (True, b"c", ["X.app", "etc"]))
        check("...and a walk that follows links ends", got["walk ends"], True)

        a = corpus.App(key="x", path="", source=str(ipa), identifier="com.example.x",
                       name="X", version="", executable="X", archive=str(ipa), inner=inner)
        staged = t / "staged" / "X.app"
        corpus.extract(a, staged, everything=True)
        was = held(staged)
        check("the crawl's staging leaves the same links as the installer",
              was["links"], want_links)
        check("...none leading out, writes inside, nothing beside it, a walk that ends",
              (was["outside"], was["writes inside"], was["beside unchanged"],
               was["walk ends"], (t / "staged/etc/canary").read_bytes()),
              ([], True, True, True, b"c"))
        check("...and the same files",
              (plain(staged) == plain(dest), "base/fonts/arial.txt" in plain(staged)),
              (True, True))
        only = t / "binaries" / "X.app"
        corpus.extract(a, only, everything=False)
        check("the binaries-only form writes no link", found(only), {})

    # The two properties where the reader holds them.
    passes = (ROOT / "rust/crates/ios32-unzip/src/extract.rs").read_text()
    links = (ROOT / "rust/crates/ios32-unzip/src/links.rs").read_text()
    make = links[links.index("    pub(crate) fn make_links(&self, mut links: Vec<PendingLink>) {"):]
    make = make[:make.index("\n#[cfg(test)]")]
    # The loop over the directory's records is the whole of the writing: a
    # record that is not one ends it with `e?`, and the links come after it.
    run = passes[passes.index("    fn run(mut self) -> Result<Extracted, Refusal> {"):]
    run = run[:run.index("\n    }\n")]
    check("the installer makes links after every other member is written",
          (0 < run.index("        for e in Entries::new(self.central) {\n            let e = e?;\n")
           < run.index("self.write_file(&e, rel)?;")
           < run.index("\n        }\n        // Links last, and only those that stay inside the bundle.\n"
                       "        self.to.make_links(self.links);\n"),
           passes.count("make_links(")), (True, 1))
    check("...and asks where each one really leads before it keeps it",
          ("let Some(named) = link_target_inside(&l.rel, &l.target) else { return Attempt::Dropped };\n"
           "        if is_within(&l.rel, &named) {\n            return Attempt::Dropped;" in make,
           "!self.parents_are_directories(&l.rel)" in make,
           "if real == real_root || !is_within(&real, real_root) || "
           "holder.is_none_or(|holder| is_within(&holder, &real)) {" in make,
           make.count("let _ = fs::remove_file(path_of(&path));")),
          (True, True, True, 2))


@tier("anywhere")
def check_a_new_set_is_sorted_against_the_verified_corpus() -> None:
    """tools/compat/known.py tells which apps of a new set were verified already.

    A new set of thousands of archives overlaps the corpus: the same file
    under another name, the same app packed again, the same build decrypted
    by another hand, or another version of an app that was crawled. Each is
    sorted by the strongest of those that holds, against the corpus's
    fingerprints and the results its crawls left.
    """
    print("\na new set is sorted against the verified corpus")
    import json
    import plistlib
    import struct
    import zipfile
    from tools.compat import known

    def macho(uuid: bytes, pad: bytes) -> bytes:
        return (struct.pack("<7I", 0xFEEDFACE, 12, 9, 2, 1, 24, 0)
                + struct.pack("<2I", 0x1B, 24) + uuid + pad)

    def ipa(path: Path, ident: str, short: str, build: str, exe: bytes,
            extra: dict[str, bytes] | None = None, stored: bool = False) -> None:
        info = plistlib.dumps({"CFBundleIdentifier": ident, "CFBundleExecutable": "Game",
                               "CFBundleShortVersionString": short, "CFBundleVersion": build,
                               "CFBundleName": "Game"})
        how = zipfile.ZIP_STORED if stored else zipfile.ZIP_DEFLATED
        with zipfile.ZipFile(path, "w", how) as z:
            z.writestr("Payload/Game.app/Info.plist", info)
            z.writestr("Payload/Game.app/Game", exe)
            z.writestr("Payload/Game.app/art.png", b"picture")
            for name, data in (extra or {}).items():
                z.writestr("Payload/Game.app/" + name, data)

    u1, u2, u3 = bytes(range(16)), bytes(range(16, 32)), bytes(range(32, 48))
    e1, e2 = macho(u1, b"decrypted by one"), macho(u2, b"two")
    with tempfile.TemporaryDirectory() as tmp:
        t = Path(tmp)
        old, new, out = t / "old", t / "new", t / "out"
        old.mkdir()
        new.mkdir()
        ipa(old / "Alpha.ipa", "com.example.alpha", "1.0", "100", e1)
        ipa(old / "Beta.ipa", "com.example.beta", "2.0", "200", e2)
        results = t / "diag" / "crawl"
        results.mkdir(parents=True)
        (results / "results.jsonl").write_text(json.dumps(
            {"key": "alpha", "end": "stopped", "reason": "steps", "presses": 60,
             "screens": 12}) + "\n")
        rows = known.write([str(old)], [], str(t / "diag" / "*" / "results.jsonl"), out)
        check("the corpus is written with its fingerprints and the result its crawl left",
              ([r["key"] for r in rows], rows[0]["uuids"], rows[0]["short_version"],
               (rows[0]["result"] or {}).get("screens"), rows[1]["result"],
               (out / "known-apps.tsv").read_text().count("\n")),
              (["alpha", "beta"], [u1.hex()], "1.0", 12, None, 3))

        ipa(new / "a-renamed-and-stored.ipa", "com.example.alpha", "1.0", "100", e1,
            stored=True)
        ipa(new / "a-with-a-file-more.ipa", "com.example.alpha", "1.0", "100", e1,
            extra={"iTunesArtwork": b"x"})
        ipa(new / "a-decrypted-elsewhere.ipa", "com.example.alpha", "1.0", "100",
            macho(u1, b"decrypted by another"))
        ipa(new / "b-rebuilt.ipa", "com.example.beta", "2.0", "200", macho(u3, b"rebuilt"))
        ipa(new / "b-newer.ipa", "com.example.beta", "2.1", "210", macho(u3, b"newer"))
        ipa(new / "c.ipa", "com.example.gamma", "1.0", "1", macho(u3, b"gamma"))
        got = known.match([str(new)], [], out / "known-apps.jsonl", out / "m")
        by = {Path(r["source"]).name: r for r in got}
        check("each new app is sorted by the strongest class that holds",
              {n: r["class"] for n, r in by.items()},
              {"a-renamed-and-stored.ipa": "same-contents",
               "a-with-a-file-more.ipa": "same-binary",
               "a-decrypted-elsewhere.ipa": "same-build",
               "b-rebuilt.ipa": "same-version",
               "b-newer.ipa": "other-version",
               "c.ipa": "new"})
        check("...naming the verified app and what its crawl said",
              (by["a-decrypted-elsewhere.ipa"]["known"]["key"],
               by["a-decrypted-elsewhere.ipa"]["known"]["result"]["screens"],
               by["b-newer.ipa"]["known"]["version"]),
              ("alpha", 12, "2.0"))
        check("...and the ones the corpus has not seen are listed to verify",
              sorted(Path(p).name for p in (out / "m" / "to-verify.txt").read_text().split()),
              ["b-newer.ipa", "c.ipa"])
    fat = (struct.pack(">2I", 0xCAFEBABE, 2)
           + struct.pack(">5I", 12, 9, 56, 52, 0) + struct.pack(">5I", 12, 11, 108, 52, 0)
           + b"\0" * 8 + macho(u1, b"") + macho(u2, b""))
    check("...a universal executable names the build of every slice",
          known.macho_uuids(fat), [u1.hex(), u2.hex()])


@tier("anywhere")
def check_an_executable_named_in_another_normal_form_is_found() -> None:
    """An executable whose name the archive holds decomposed is still the executable.

    An archive packed on a Mac holds a Hangul name such as 게임 in NFD, while
    its Info.plist names the executable in NFC. The launcher installs
    onto a file system that finds either; the corpus compared the bytes, said
    "no executable", and left the app out of every crawl.
    """
    print("\nan executable named in another normal form is found")
    import plistlib
    import unicodedata
    import zipfile
    from tools.compat import corpus, known

    name = "\uac8c\uc784"
    nfd = unicodedata.normalize("NFD", name)
    exe = b"\xce\xfa\xed\xfe" + bytes(24)
    with tempfile.TemporaryDirectory() as tmp:
        t = Path(tmp)
        (t / "set").mkdir()
        with zipfile.ZipFile(t / "set" / "Game.ipa", "w") as z:
            z.writestr("Payload/Game.app/Info.plist", plistlib.dumps(
                {"CFBundleIdentifier": "com.example.game", "CFBundleExecutable": name}))
            z.writestr("Payload/Game.app/" + nfd, exe)
        apps = corpus.discover([t / "set"])
        check("the app is found though its executable is named in NFD",
              [(a.key, a.executable) for a in apps], [("game", name)])
        check("its fingerprint reads that executable",
              known.fingerprint(apps[0])["executable_size"], len(exe))
        bundle = corpus.extract(apps[0], t / "out" / "Game.app", everything=False)
        check("the binaries-only extraction writes it",
              [p.read_bytes() == exe for p in bundle.iterdir() if p.name != "Info.plist"], [True])


@tier("anywhere")
def check_a_member_is_named_by_the_central_directory() -> None:
    """An archive whose local headers name a member otherwise is read by its central directory.

    The central directory is what an archive holds; a local header repeats
    the member's name in front of its data. In archives of the first years the
    copy may disagree: a name written there in another encoding and so of
    another length, or an empty file and a directory whose entries point at
    the first file's header. unzip says so and goes on with the central name,
    and the launcher's installer reads a local header for its two lengths and
    nothing else. The corpus read members through ZipFile.open, which compares
    the two names, so discover left such an app out or its staging raised and
    the crawl wrote it down as a damaged archive. A local header that is not
    one, and data that disagrees with the central CRC-32, are still refused.
    """
    print("\na member is named by the central directory")
    import plistlib
    import struct
    import zipfile
    from tools.compat import corpus, known

    exe = b"\xce\xfa\xed\xfe" + bytes(range(256)) * 16
    info = plistlib.dumps({"CFBundleIdentifier": "com.example.game",
                           "CFBundleExecutable": "Game"})
    picture = bytes(range(256)) * 40
    sound = b"".join(b"sample %d\n" % i for i in range(3000))
    inner = "Payload/Game.app/"
    # Central name -> the name the local header has instead.
    renamed = {inner + "art/title.png": inner + "art/a-longer-name-for-the-title.png",
               inner + "Sounds/sh-+ut.caf": inner + "Sounds/sh\u043eut.caf",
               inner + "Info.plist": inner + "Info.plist.orig"}
    whole = {"Info.plist": info, "Game": exe, "art/title.png": picture,
             "Sounds/sh-+ut.caf": sound, "art/empty.dat": b""}

    def archive(path: Path) -> None:
        # zipfile writes each local header as the member goes in and the
        # central directory on closing, from the names its list holds then.
        with zipfile.ZipFile(path, "w", zipfile.ZIP_DEFLATED) as z:
            z.writestr(inner + "Game", exe)
            z.writestr(renamed[inner + "Info.plist"], info)
            z.writestr(renamed[inner + "art/title.png"], picture)
            z.writestr(renamed[inner + "Sounds/sh-+ut.caf"], sound)
            z.writestr(zipfile.ZipInfo(inner + "art/empty.dat"), b"")
            z.writestr(zipfile.ZipInfo(inner + "art/"), b"")
            back = {local: central for central, local in renamed.items()}
            for m in z.filelist:
                if m.filename in back:
                    m.filename = m.orig_filename = back[m.filename]
                elif not m.file_size:
                    m.header_offset = 0

    def local_names(path: Path) -> list[bytes]:
        blob = path.read_bytes()
        out = []
        with zipfile.ZipFile(path) as z:
            for m in z.infolist():
                n = struct.unpack_from("<H", blob, m.header_offset + 26)[0]
                out.append(blob[m.header_offset + 30:m.header_offset + 30 + n])
        return out

    def files(root: Path) -> dict:
        return {p.relative_to(root).as_posix(): p.read_bytes()
                for p in root.rglob("*") if p.is_file()}

    def extract(a: corpus.App, dest: Path) -> str:
        try:
            corpus.extract(a, dest, everything=True)
            return "ok"
        except Exception as e:  # noqa: BLE001 -- which one is the answer
            return type(e).__name__

    with tempfile.TemporaryDirectory() as tmp:
        t = Path(tmp)
        (t / "set").mkdir()
        ipa = t / "set" / "Game.ipa"
        archive(ipa)
        check("its local headers name five members otherwise, two of them by the first file's",
              local_names(ipa),
              [(inner + "Game").encode(), (inner + "Info.plist.orig").encode(),
               (inner + "art/a-longer-name-for-the-title.png").encode(),
               (inner + "Sounds/sh\u043eut.caf").encode(),
               (inner + "Game").encode(), (inner + "Game").encode()])
        apps = corpus.discover([t / "set"])
        check("the app is found by the Info.plist its central directory names",
              [(a.key, a.identifier, a.executable) for a in apps],
              [("game", "com.example.game", "Game")])
        fp = known.fingerprint(apps[0])
        check("its fingerprint reads the executable and counts the central names",
              (fp["executable_size"], fp["files"]), (len(exe), len(whole)))
        check("staging writes every member", extract(apps[0], t / "out/Game.app"), "ok")
        check("...under its central name, with its own data",
              files(t / "out/Game.app") == whole, True)
        check("...and the binaries-only extraction reads the same Info.plist",
              files(corpus.extract(apps[0], t / "bin/Game.app", everything=False))
              == {"Info.plist": info, "Game": exe}, True)

        blob = ipa.read_bytes()
        with zipfile.ZipFile(ipa) as z:
            at = z.getinfo(inner + "art/title.png").header_offset
            plist = z.getinfo(inner + "Info.plist").header_offset
        a = corpus.App(key="game", path="", source="", identifier="com.example.game",
                       name="Game", version="", executable="Game", archive="",
                       inner=inner)
        bad = bytearray(blob)
        bad[at] ^= 0xFF
        (t / "header.ipa").write_bytes(bytes(bad))
        a.archive = str(t / "header.ipa")
        check("a local header that is not one still stops the staging",
              extract(a, t / "header/Game.app"), "BadZipFile")
        bad = bytearray(blob)
        bad[plist + 30 + len(inner) + len("Info.plist.orig") + 4] ^= 0xFF
        (t / "set2").mkdir()
        (t / "set2" / "Game.ipa").write_bytes(bytes(bad))
        a.archive = str(t / "set2" / "Game.ipa")
        check("an Info.plist whose data is damaged still stops it",
              extract(a, t / "plist/Game.app") in ("BadZipFile", "error"), True)
        bad = bytearray(blob)
        bad[at + 14] ^= 0xFF
        (t / "localcrc.ipa").write_bytes(bytes(bad))
        a.archive = str(t / "localcrc.ipa")
        check("a CRC-32 only the local header has wrong is not the member's",
              (extract(a, t / "localcrc/Game.app"), files(t / "localcrc/Game.app") == whole),
              ("ok", True))


@tier("anywhere")
def check_an_app_is_found_by_the_part_it_plays() -> None:
    """A check, a tool and the Makefile find a staged app by the part it plays, in the private overlay.

    Nothing in the tree names an app: which apps are under apps/ is a
    person's. The private overlay's fixtures.toml says which bundle plays
    which part (tools/fixtures.py), and every way of having none of it is
    one answer, nothing to read: no file, a file without the part, and a
    part whose app is not there. A part that is not one of PARTS is a
    mistake and refused, and so is a file that names something other than
    one name under apps/. make may find a python3 older than 3.11 first on a
    Mac, which has no tomllib: the forms the file is written in read the
    same by the reader's own, and anything else is refused with its line.
    The harness makes a part with no app a path that is not there, so a
    check of it skips; and the Makefile's APP is the primary part's, or the
    command line's, or nothing, and then a target that reads it stops and
    says how to name one.
    """
    print("\nan app is found by the part it plays")
    from tests import harness  # noqa: PLC0415
    written = ('# the apps the checks read\n'
               '[primary]\n'
               'bundle = "Some Game.app"   # a comment\n'
               'executable = "Some Game"\n'
               '\n'
               '[dispatch]\n'
               'bundle = "Q#\\"uoted.app"\n')
    with tempfile.TemporaryDirectory() as tmp:
        tmp = Path(tmp)
        none, some, bad = tmp / "none", tmp / "some", tmp / "bad"
        for d in (none, some, bad):
            d.mkdir()
        (some / "fixtures.toml").write_text(written)
        apps, fixtures.APPS = fixtures.APPS, tmp / "apps"
        try:
            check("with no fixtures.toml no part has an app, and nothing is read",
                  ({p: fixtures.where(p, none) for p in fixtures.PARTS}, fixtures.load(none),
                   fixtures.app("primary", none)),
                  ({p: None for p in fixtures.PARTS}, {}, None))
            check("...a part the file does not name has none",
                  (fixtures.where("categories", some), fixtures.app("categories", some)), (None, None))
            check("...a part it names is the executable in the bundle under apps/, the bundle's stem when the "
                  "file names no executable",
                  (fixtures.where("primary", some), fixtures.where("dispatch", some)),
                  (tmp / "apps/Some Game.app/Some Game", tmp / 'apps/Q#"uoted.app/Q#"uoted'))
            check("...and it is an app only once it is there",
                  fixtures.app("primary", some), None)
            (tmp / "apps/Some Game.app").mkdir(parents=True)
            (tmp / "apps/Some Game.app/Some Game").write_bytes(b"\xce\xfa\xed\xfe")
            check("...as it is now", fixtures.app("primary", some), tmp / "apps/Some Game.app/Some Game")
            refused = []
            for text in ('[primary]\nexecutable = "x"\n', '[primary]\nbundle = "../up.app"\n',
                         '[primary]\nbundle = "a/b.app"\n', '[primary]\nbundle = "x.app"\nexecutable = ""\n',
                         'primary = "x.app"\n', '[primary\n'):
                (bad / "fixtures.toml").write_text(text)
                try:
                    fixtures.where("primary", bad)
                    refused.append(None)
                except ValueError as e:
                    refused.append(str(bad / "fixtures.toml") in str(e))
            check("a part with no bundle, a bundle or an executable that is not one name under apps/, a part that "
                  "is not a table and a file that is not TOML are refused, naming the file",
                  refused, [True] * 6)
            try:
                fixtures.where("Some Game", some)
                unknown = None
            except KeyError as e:
                unknown = "primary" in str(e)
            check("...and a part that is not one of PARTS, naming those", unknown, True)
            (some / "fixture-values.toml").write_text(
                'not_a_table = 3\n[a_check]\naddress = 0x1f2c\nnames = ["one", "two"]\nclass = "Thing"\n')
            check("a check's values are the table of fixture-values.toml it names, numbers and lists as "
                  "written; none with no file or no such table",
                  (fixtures.values("a_check", some), fixtures.values("another", some),
                   fixtures.values("a_check", none)),
                  ({"address": 0x1f2c, "names": ["one", "two"], "class": "Thing"}, None, None))
            refused_values = []
            for name, text in (("not_a_table", None), ("a_check", "[a_check\n")):
                if text is not None:
                    (bad / "fixture-values.toml").write_text(text)
                try:
                    fixtures.values(name, some if text is None else bad)
                    refused_values.append(None)
                except ValueError as e:
                    refused_values.append("fixture-values.toml" in str(e))
            check("...and a name that is not a table, or a file that is not TOML, is refused naming the file",
                  refused_values, [True, True])
        finally:
            fixtures.APPS = apps
    import tomllib  # noqa: PLC0415
    refusals = []
    for text in ("[primary]\nbundle = 'single.app'\n", "[primary]\nbundle = [\"x\"]\n", "[primary]\n[primary]\n"):
        try:
            fixtures._read_simple(text, "fixtures.toml")
            refusals.append(None)
        except ValueError as e:
            refusals.append(str(e).split(":")[:2])
    check("without tomllib the file reads as tomllib reads it", fixtures._read_simple(written, "fixtures.toml"),
          tomllib.loads(written))
    check("...and a form the reader's own does not know is refused with its line",
          refusals, [["fixtures.toml", "2"]] * 3)
    with tempfile.TemporaryDirectory() as tmp:
        unnamed = harness.fixture("primary", Path(tmp))
    check("the harness: a part with no app is a path under apps/ that is not there and says which part, and its "
          "image is under build/fixtures by the part's name",
          ((unnamed.parent.parent, unnamed.exists(), "primary" in unnamed.parent.name),
           harness.PRIMARY_IMAGE, harness.fixtures.image("dispatch")),
          ((ROOT / "apps", False, True), ROOT / "build/fixtures/primary.i32", ROOT / "build/fixtures/dispatch.i32"))
    with tempfile.TemporaryDirectory() as tmp:
        tmp = Path(tmp)
        (tmp / "some").mkdir()
        (tmp / "some/fixtures.toml").write_text('[primary]\nbundle = "Game.app"\nexecutable = "Game"\n')
        env = {k: v for k, v in os.environ.items() if k not in ("APP", "IMAGE", "MAKEFLAGS", "MFLAGS")}
        said = []
        for overlay, extra in (("none", []), ("some", []), ("none", ["APP=apps/Other.app/Other"])):
            r = subprocess.run(["make", "-n", "analyze", *extra], cwd=ROOT, capture_output=True, text=True,
                               env={**env, "IOS32_PRIVATE": str(tmp / overlay)}, timeout=120)
            said.append((r.returncode, [line.split("analyze ", 1)[1] for line in r.stdout.splitlines()
                                        if "-m tools.m32.analyze" in line],
                         "make analyze needs an app" in r.stderr and "private/fixtures.toml" in r.stderr))
    check("make analyze with no app stops and says how to name one; with the primary part's, or one the command "
          "line names, it is of that app",
          said, [(2, [], True), (0, ["apps/Game.app/Game"], False), (0, ["apps/Other.app/Other"], False)])


@tier("anywhere")
def check_the_corpus_tools_never_open_what_the_overlay_denies() -> None:
    """What the corpus tools never open is the private overlay's to say, and an overlay that cannot say stops them.

    Which archives are not to be opened at all -- a directory of bad ones,
    and titles, by their key in a survey and by their bundle identifier -- is
    a person's corpus, so the tree names none: tools/compat/denied.py reads
    them from the overlay's compat.toml, and the six corpus tools and
    tools/frozen.py take the table from there. With no overlay nothing is
    denied but what --denied-under adds. An overlay that is there and cannot
    be read -- no compat.toml, not TOML, no [denied] table, a name in it that
    is not one of the three, a value that is not a list of strings -- is
    refused, since a table that failed to read must not read as an empty one
    and open what it is there to keep shut: a tool given one stops before it
    opens anything.
    """
    print("\nthe corpus tools never open what the overlay denies")
    from tools.compat import denied  # noqa: PLC0415
    tools = ["glsl_corpus_scan", "interpreter_corpus", "lower_corpus_diff", "macho_corpus_diff",
             "pvrtc_corpus_diff", "unzip_corpus_diff"]
    sources = {name: (ROOT / f"tools/compat/{name}.py").read_text() for name in tools}
    check("each corpus tool takes its table from tools/compat/denied.py, by its path, and adds --denied-under's "
          "directories to it; tools/frozen.py takes the identifiers from it; none names one of its own",
          ({name: ("DENIED_UNDER, DENIED_KEYS, DENIED_IDENTIFIERS = denied_list().table()" in src,
                   'with_name("denied.py")' in src,
                   "DENIED_UNDER += denied_list().directories(args.denied_under)" in src,
                   re.search(r"(?m)^DENIED_\w+ = [({]", src) is None) for name, src in sources.items()},
           "compat_denied.load().identifiers" in (ROOT / "tools/frozen.py").read_text()),
          ({name: (True, True, True, True) for name in tools}, True))
    with tempfile.TemporaryDirectory() as tmp:
        tmp = Path(tmp)
        (tmp / "tree").mkdir()
        check("with no IOS32_PRIVATE and no private/ in the tree there is no overlay, and nothing is denied",
              (denied.overlay(tmp / "tree", {}), tuple(denied.Denied())), (None, ((), frozenset(), frozenset())))
        (tmp / "tree/private").mkdir()
        check("...the tree's private/ is the overlay once it is there, and the directory IOS32_PRIVATE names before "
              "it, there or not",
              (denied.overlay(tmp / "tree", {}), denied.overlay(tmp / "tree", {"IOS32_PRIVATE": str(tmp / "absent")})),
              (tmp / "tree/private", tmp / "absent"))
        for name, text in (("named", '[denied]\nunder = ["/some/where/invalid", "/else/"]\nkeys = ["a-title"]\n'
                                     'identifiers = ["com.example.title"]\n'),
                           ("empty", "[denied]\n")):
            (tmp / name).mkdir()
            (tmp / name / "compat.toml").write_text(text)
        check("an overlay's [denied] is read -- the directories ending in one slash, the keys, the identifiers -- and "
              "an empty one denies nothing",
              (denied.load(tmp / "named"), denied.load(tmp / "empty")),
              (denied.Denied(("/some/where/invalid/", "/else/"), frozenset({"a-title"}),
                             frozenset({"com.example.title"})), denied.Denied()))
        refused = []
        for n, text in enumerate((None, "", "[denied\n", "[other]\n", 'denied = ["x"]\n',
                                  '[denied]\nidentifier = ["x"]\n', '[denied]\nunder = "/x/"\n',
                                  '[denied]\nkeys = ["a", 3]\n', '[denied]\nkeys = [""]\n')):
            bad = tmp / f"bad{n}"
            bad.mkdir()
            if text is not None:
                (bad / "compat.toml").write_text(text)
            try:
                denied.load(bad)
                refused.append(None)
            except denied.Unreadable as e:
                refused.append(str(bad / "compat.toml") in str(e))
        try:
            denied.load(tmp / "absent")
            refused.append(None)
        except denied.Unreadable as e:
            refused.append(str(tmp / "absent/compat.toml") in str(e))
        check("an overlay with no compat.toml, an empty one, one that is not TOML, with no [denied] table, a name in it "
              "that is not one of the three, a value that is not a list of strings that are not empty, and one "
              "IOS32_PRIVATE names that is not there, are refused naming the file",
              refused, [True] * 10)
        # interpreter_corpus.py needs nothing but Python to list images: what it opens is what is not denied.
        image = b"IOS32IMG".ljust(76, b"\0") + (1).to_bytes(4, "little") + (128).to_bytes(4, "little")
        image = image.ljust(128, b"\0") + bytes(range(16))
        for where in ("one", "bad", "a-title", "deep/com.example.title", "else"):
            (tmp / "images" / where).mkdir(parents=True)
            (tmp / "images" / where / "x.i32").write_bytes(image)
        (tmp / "named/compat.toml").write_text(f'[denied]\nunder = ["{tmp}/images/else"]\nkeys = ["a-title"]\n'
                                               'identifiers = ["com.example.title"]\n')
        env = {k: v for k, v in os.environ.items() if k != "IOS32_PRIVATE"}
        ran = {}
        for overlay, more in (("named", ["--denied-under", str(tmp / "images/bad")]), ("bad0", []), ("bad3", [])):
            r = subprocess.run([sys.executable, "-I", str(ROOT / "tools/compat/interpreter_corpus.py"),
                                str(tmp / "images"), "--out", str(tmp / f"{overlay}.rec"), *more],
                               capture_output=True, text=True, env={**env, "IOS32_PRIVATE": str(tmp / overlay)},
                               timeout=120)
            ran[overlay] = (r.returncode, [Path(l.split('"')[3]).parent.name for l in r.stdout.splitlines()
                                           if l.startswith('{"image"')],
                            r.stderr.startswith("not opening anything: ") and "compat.toml" in r.stderr,
                            (tmp / f"{overlay}.rec").exists())
        check("a tool opens nothing under a directory the overlay or --denied-under names, nor a title it names by "
              "its key or its identifier; with an overlay it cannot read it stops before it opens anything",
              ran, {"named": (0, ["one"], False, True), "bad0": (1, [], True, False), "bad3": (1, [], True, False)})
        helped = {}
        for name in tools:
            r = subprocess.run([sys.executable, "-I", str(ROOT / f"tools/compat/{name}.py"), "--help"],
                               capture_output=True, text=True, env={**env, "IOS32_PRIVATE": str(tmp / "bad1")},
                               timeout=120)
            helped[name] = (r.returncode, r.stdout, r.stderr.startswith("not opening anything: "))
        check("...and so does each of the six, before it so much as reads its arguments",
              helped, {name: (1, "", True) for name in tools})


@tier("local")
def check_the_app_notes_point_at_code_that_is_there() -> None:
    """Every line an app note points at is still in the file it names.

    A note about one app -- in the private overlay, as docs/apps under it
    (tools/fixtures.py) -- says where its fix lives by a line of the code. A
    change to that line left the note pointing at nothing, and nothing said
    so: seven were found at once, three left by the change that had moved the
    line. "the module" is the whole file and needs no line. A tree without the
    notes skips.
    """
    print("\nthe app notes point at code that is there")
    notes = fixtures.private_root() / "docs" / "apps"
    if not notes.is_dir():
        print(f"  \033[33mskip\033[0m no app notes at {notes}")
        return
    anchors = 0
    gone = []
    for md in sorted(notes.glob("*.md")):
        for m in re.finditer(r"^`([^`]+)`, at `(.+)`\s*$", md.read_text(), re.M):
            path, line = m.group(1), m.group(2)
            anchors += 1
            if line == "the module":
                continue
            f = ROOT / path
            if not f.is_file() or line not in f.read_text(errors="replace"):
                gone.append(f"{md.name}: {path}: {line[:60]}")
    check("the notes point at code in a few thousand places", anchors > 2000, True)
    check("...and every one of those lines is still in its file", gone, [])


@tier("anywhere")
def check_every_check_says_which_tier_it_runs_in() -> None:
    """Every check says, by one @tier(...) of tests/harness.py and nothing else, which tier it needs, and the suite
    runs every one.

    The mark is what runs a check: it registers the function, and
    run_tests.py runs what the modules its MODULES names registered, module by
    module and each in the order it defines them. Nothing lists the checks by
    hand any more. When main() did, a check written and not listed was never
    run, and the suite said "all good" without it -- three were found at once,
    each passing once called. So a function named check_ with no tier, a
    module of tests/checks that MODULES does not name, and a second definition
    of a name are each a check that does not run, or does not run as itself.
    The runner calls a check with nothing, so none takes an argument; and
    none is called by its name, which would run it twice -- once collected,
    once inside the caller, in the caller's tier: what two checks share is a
    helper with no tier. What a tier is said to need is held where the checks
    run: see check_a_check_that_reaches_past_its_tier_is_stopped_there.
    """
    import ast  # noqa: PLC0415

    from tests import harness, run_tests  # noqa: PLC0415
    print("\nevery check says which tier it runs in, and is run")
    files = sorted(p.stem for p in (ROOT / "tests/checks").glob("*.py") if p.stem != "__init__")
    check("run_tests.py names every module of tests/checks once, and nothing else",
          (sorted(set(files) - set(run_tests.MODULES)), sorted(set(run_tests.MODULES) - set(files)),
           len(run_tests.MODULES) - len(set(run_tests.MODULES))), ([], [], 0))
    modules = [m for m in run_tests.MODULES if m in files] + [f for f in files if f not in run_tests.MODULES]
    trees = {p: ast.parse(p.read_text()) for p in [*(ROOT / "tests/checks" / f"{m}.py" for m in modules),
                                                   ROOT / "tests/run_tests.py", ROOT / "tests/harness.py"]}
    defined: list[str] = []
    said: dict[str, list] = {}
    others, taking = [], []
    for p in trees:
        if p.parent.name != "checks":
            continue
        for node in trees[p].body:
            if not (isinstance(node, ast.FunctionDef) and node.name.startswith("check_")):
                continue
            words = []
            for d in node.decorator_list:
                if isinstance(d, ast.Call) and isinstance(d.func, ast.Name) and d.func.id == "tier":
                    words.append(d.args[0].value if len(d.args) == 1 and not d.keywords
                                 and isinstance(d.args[0], ast.Constant) else ast.unparse(d))
                else:
                    others.append(f"{node.name}: @{ast.unparse(d)}")
            a = node.args
            if a.posonlyargs or a.args or a.vararg or a.kwonlyargs or a.kwarg:
                taking.append(node.name)
            defined.append(node.name)
            said.setdefault(node.name, []).extend(words)
    one = {name: words[0] for name, words in said.items() if len(words) == 1 and words[0] in harness.TIERS}
    check("every check has one tier, and it is one of the three",
          ([n for n, w in said.items() if not w], [n for n, w in said.items() if len(w) > 1],
           sorted({w for words in said.values() for w in words} - set(harness.TIERS)), len(said) > 1000),
          ([], [], [], True))
    check("...and no other decorator", others, [])
    check("no name is a check's twice", sorted({n for n in defined if defined.count(n) > 1}), [])
    calling = [f"{p.name}:{c.lineno} calls {c.func.id}" for p, tree in trees.items() for c in ast.walk(tree)
               if isinstance(c, ast.Call) and isinstance(c.func, ast.Name) and c.func.id.startswith("check_")]
    check("no check takes an argument, and none is called by its name", (taking, calling), ([], []))
    # What run_tests.py runs is what the files define, each once, in their order, of the tier each says.
    ran = [(f.__name__, getattr(f, "tier", None)) for f in run_tests.collected()]
    want = [(n, one.get(n)) for n in defined]
    check("run_tests.py runs every check the modules define, in their order and each in its tier, and nothing else",
          (sorted(set(want) - set(ran), key=str), sorted(set(ran) - set(want), key=str), ran == want), ([], [], True))
    print("  " + ", ".join(f"{sum(w == t for w in one.values())} {t}" for t in harness.TIERS))


# What check_a_check_that_reaches_past_its_tier_is_stopped_there runs, in a process of its own: a
# check of each tier that keeps to it, and some that reach past it -- for a file the program does not
# have to be there to reach for.
_REACHING = r'''
import json, os, subprocess, sys
sys.path.insert(0, sys.argv[1])
from tests import harness
from tests.harness import PRIMARY_IMAGE, ROOT, check, tier
if sys.argv[2] != "all":
    harness.choose(sys.argv[2].split(","))

def quietly(reach):
    try:
        reach()
    except OSError:
        pass

@tier("anywhere")
def a_check_that_reads_the_tree():
    check("the tree is read", (ROOT / "README.md").read_text() != "", True)

@tier("anywhere")
def a_check_that_opens_a_build():
    quietly(lambda: (ROOT / "build/m32run").read_bytes())
    check("after the build is opened", True, True)

@tier("anywhere")
def a_check_that_runs_xcrun():
    quietly(lambda: subprocess.run(["xcrun", "--find", "clang"], capture_output=True))
    check("after xcrun", True, True)

@tier("anywhere")
def a_check_that_lists_the_apps():
    quietly(lambda: os.listdir(ROOT / "apps"))
    check("after the apps are listed", True, True)

@tier("mac")
def a_check_that_runs_m32run():
    quietly(lambda: subprocess.run([str(ROOT / "build/m32run"), "--rust"], capture_output=True))
    check("after m32run", True, True)

@tier("mac")
def a_check_that_opens_the_staged_image():
    quietly(lambda: PRIMARY_IMAGE.read_bytes())
    check("after the staged image is opened", True, True)

@tier("local")
def a_check_of_the_staged_apps():
    check("a check of local", True, True)

for f in (a_check_that_reads_the_tree, a_check_that_opens_a_build, a_check_that_runs_xcrun,
          a_check_that_lists_the_apps, a_check_that_runs_m32run, a_check_that_opens_the_staged_image,
          a_check_of_the_staged_apps):
    f()
print(json.dumps({"failures": harness._failures, "checks": harness._checks, "not run": harness.passed_over()}))
'''


@tier("anywhere")
def check_a_check_that_reaches_past_its_tier_is_stopped_there() -> None:
    """With --only, a check that reaches past its tier fails where it reaches, on whatever machine it runs.

    A check of anywhere is run on Linux, where nothing of Xcode and nothing
    under build/ or apps/ is there: one that reaches for them anyway fails
    there, and on a Mac -- which has everything -- it would pass and say
    nothing. So the harness watches the process (sys.addaudithook) while a
    check runs: a program run, or a file opened or listed, of a tier after
    the check's is the check's failure at once, whether or not it is there.
    A program is of mac unless it is one a Linux machine with Python and git
    has, or is under build/; a file is by where it is (harness._path_tier).
    Without --only nothing is watched, and the suite counts as it always did.
    """
    import json  # noqa: PLC0415
    print("\na check that reaches past its tier is stopped there")
    with tempfile.TemporaryDirectory() as tmp:
        runs = {}
        for only in ("anywhere,mac", "all"):
            r = subprocess.run([sys.executable, "-c", _REACHING, str(ROOT), only], capture_output=True, text=True,
                               cwd=tmp, timeout=120)
            said = r.stdout.strip().splitlines()
            runs[only] = (r.returncode, json.loads(said[-1]) if said and said[-1].startswith("{") else r.stderr[-500:],
                          r.stdout)
    rc, got, out = runs["anywhere,mac"]
    check("a check of anywhere that opens a file under build/, runs xcrun or lists apps/ fails there, and so does "
          "a check of mac that opens the staged image; what keeps to its tier passes, and local is not run",
          (rc, got),
          (0, {"failures": [f"a_check_that_{name} reaches only what a check of {where} may"
                            for name, where in (("opens_a_build", "anywhere"), ("runs_xcrun", "anywhere"),
                                                ("lists_the_apps", "anywhere"),
                                                ("opens_the_staged_image", "mac"))],
               "checks": 6, "not run": {"local": 1}}))
    check("...each failure naming what it reached for",
          [f"{where}: {what}" in out for where, what in (("mac", ROOT / "build/m32run"), ("mac", "xcrun"),
                                                         ("local", ROOT / "apps"),
                                                         ("local", PRIMARY_IMAGE))],
          [True] * 4)
    check("without --only every check runs, and nothing is watched",
          runs["all"][:2], (0, {"failures": [], "checks": 7, "not run": {}}))


# What check_checks_run_beside_each_other_say_what_they_say_alone runs, in a process of its own: the suite with
# checks of its own for the modules'. Two of them wait for each other, for as long as the last word says.
_BESIDE = r'''
import os, sys, time, types
from pathlib import Path
sys.path.insert(0, sys.argv[1])
from tests import harness, run_tests
from tests.harness import check, tier
wait, main = float(sys.argv[2]), os.getpid()

def met(mine, other):
    Path(mine).touch()
    end = time.time() + wait
    while not Path(other).exists() and time.time() < end:
        time.sleep(0.01)
    return Path(other).exists()

@tier("anywhere")
def one():
    print("one begins", flush=True)
    os.system("echo a program of one")
    check("one meets two", met("1", "2"), True)

@tier("anywhere")
def two():
    check("two meets one", met("2", "1"), True)
    check("two and two", 2 + 2, 5)

@tier("anywhere")
def three():
    raise ValueError("three is broken")

@tier("mac")
def four():
    check("four is run", True, True)

@tier("anywhere")
def five():
    if len(sys.argv) > 4:
        os._exit(3)
    check("five is run", True, True)

@tier("anywhere")
def six():
    check("six has the suite's own process", os.getpid() == main, True)

for run in (one, two, three, four, five):
    run.__module__ = "first"
six.__module__ = "last"
harness._registered.update(first=[one, two, three, four, five], last=[six])
run_tests._modules = [types.SimpleNamespace(__name__="first"), types.SimpleNamespace(__name__="last")]
sys.exit(run_tests.main(["--only", "anywhere", "--jobs", sys.argv[3]]))
'''


@tier("anywhere")
def check_checks_run_beside_each_other_say_what_they_say_alone() -> None:
    """run_tests.py --jobs N runs N checks at a time, each in a process of the suite's own, and what they print, the
    count, the failures and the checks passed over are those of a run of one at a time.

    What a check and the programs it runs print is kept and printed whole, in the suite's order. Those of the last
    module, which build what the others run, are run in the suite's own process after the rest. A check that raises
    has failed, and the others are run. One whose process ends under it ends the suite, which would wait for it
    otherwise.
    """
    print("\nchecks run beside each other say what they say alone")

    def ran(*words: str) -> tuple[int, str, str]:
        with tempfile.TemporaryDirectory() as tmp:
            r = subprocess.run([sys.executable, "-c", _BESIDE, str(ROOT), *words], capture_output=True, text=True,
                               cwd=tmp, timeout=120)
        return r.returncode, re.sub(r"\033\[\d*m", "", r.stdout), r.stderr
    alone, beside = ran("0", "1"), ran("60", "3")
    check("two that wait for each other meet, which they do not one at a time",
          [[f"ok   {one} meets {other}: True" in said for one, other in (("one", "two"), ("two", "one"))]
           for _, said, _ in (alone, beside)], [[False, True], [True, True]])
    met = alone[1].replace("FAIL one meets two: got False, want True", "ok   one meets two: True").replace(
        "failed: one meets two, ", "failed: ").replace("3/6 checks", "4/6 checks")
    check("...and nothing else is said otherwise", (beside[0], beside[1].splitlines(), beside[2]),
          (alone[0], met.splitlines(), alone[2]))
    check("what a program prints stands where it was run", "one begins\na program of one\n  ok   one meets" in beside[1], True)
    check("one that raises has failed by its name, says where, and those after it are run",
          (beside[0], "FAIL three runs to its end: got 'Traceback" in beside[1], "three is broken" in beside[1],
           beside[1].splitlines()[-4:]),
          (1, True, True, ["not run: 1 check functions of mac", "", "4/6 checks passed",
                           "failed: two and two, three runs to its end"]))
    code, _, said = ran("60", "3", "five ends its process")
    check("one whose process ends under it ends the suite", (code, "BrokenProcessPool" in said), (1, True))


# A header and a Swift interface of the shapes the SDK's are written in, and what they declare.
_DECLARING_HEADER = """
// _commentedOut is named in a comment, and /* _blockCommented */ in another.
#define API_AVAILABLE(...) __attribute__((availability(__VA_ARGS__)))
#define UIKIT_EXTERN extern
#define NS_ENUM(_type, _name) enum _name : _type _name; enum _name : _type
#define OS_OBJECT_CLASS(name) OS_##name
#define OBJECT_DECL(name) @protocol OS_OBJECT_CLASS(name) @end typedef id<OS_OBJECT_CLASS(name)> name##_t
#define SAMPLE_INIT_UNAVAILABLE - (instancetype)init;
#define UISampleOldName UISampleNewName
@class _UIForwardOnly;
@protocol _UIForwardProtocol;
OBJECT_DECL(sample_queue);
typedef NS_ENUM(NSInteger, UISampleStyle) {
    UISampleStyleOne API_AVAILABLE(ios(2.0)) = 1 << 0,
    UISampleStyleTwo,
};
typedef void (^UISampleHandler)(BOOL finished);
typedef struct { CGFloat width; } UISampleSize;
UIKIT_EXTERN NSString *const UISampleKey API_AVAILABLE(ios(2.0));
UIKIT_EXTERN void UISampleCall(int count, void (^done)(int blockArgument));
static inline int UISampleInline(int a) { return a + _notDeclaredInABody; }
#define const
extern void UISamplePointers(const double *first, double (*second)(int));
@interface UISample : NSObject <UISampleProtocol> {
    id _sampleIvar;
}
@property (nonatomic, readonly, getter=isSampled) BOOL sampled;
@property (nonatomic, copy) void (^sampleHandler)(BOOL);
@property (nonatomic) float first, second;
- (instancetype)initWithStyle:(UISampleStyle)style handler:(UISampleHandler)handler API_AVAILABLE(ios(3.0));
- (void)pair:(id)a :(id)b;
SAMPLE_INIT_UNAVAILABLE
+ (void)reset;
- (Class)class;
@end
"""

_DECLARING_INTERFACE = """
@_Concurrency.MainActor @preconcurrency open class UISampleHostingController<Content> : UIKit.UIViewController {
  @objc(sampleWithName:) public func sample(name: Swift.String)
  @objc public func reload()
  @objc public var sampledFlag: Swift.Bool
  public var _swiftOnlyValue: Swift.Int
  @usableFromInline internal func _internalOnly()
}
public enum UISampleSwiftKind { case plain, fancy(Swift.Int) }
"""


@tier("anywhere")
def check_the_sdk_is_read_for_what_it_declares_and_not_its_words() -> None:
    """tools/nonpublic.py takes a name for published where the SDK declares it, and for no other word of a header.

    The record of Apple's names the launcher carries that are not published
    (tests/data/apple-nonpublic-names.txt) is only as good as what it is told
    is published. An earlier survey took every word of the headers, and a
    private selector named in a comment, a class only forward-declared with
    @class and a word of a macro's body went for published; and it took no
    setter of a property, and no class only Swift sees. So: a declaration's
    name -- a class, a protocol, a method's selector, a property's name,
    getter and setter (none for one read-only), a C function, an extern, a
    type, an enumerator, a member, a macro, and what a macro invoked pastes
    together -- and a Swift interface's public types and what Objective-C
    sees of its members, but not a member only Swift reaches (SwiftUI's
    `_statusBar(hidden:)` publishes no key `_statusBar`);
    not a comment's words, a forward declaration, an instance variable, a
    parameter or a word of a body -- not even after a header has defined
    `const` away for an old compiler, which once made a function's first
    parameter, `(const double *first`, read as a pointer to a function
    named `first`; nor after a macro that stands alone on its line
    (AV_INIT_UNAVAILABLE), which once took the method after it for part of
    itself. Then what of a binary counts: the imports
    the compiler makes for the code do not, and a name come, gone or found
    elsewhere is a line of the difference the suite fails on.
    """
    from tools import nonpublic  # noqa: PLC0415
    print("\nthe SDK is read for what it declares and not its words")
    names = nonpublic.declared([_DECLARING_HEADER], [_DECLARING_INTERFACE])
    check("the names the header and the interface declare", sorted(names), sorted([
        "API_AVAILABLE", "UIKIT_EXTERN", "NS_ENUM", "OS_OBJECT_CLASS", "OBJECT_DECL", "SAMPLE_INIT_UNAVAILABLE",
        "UISampleOldName", "UISampleNewName",
        "OS_sample_queue", "sample_queue", "sample_queue_t",
        "NSInteger", "UISampleStyle", "UISampleStyleOne", "UISampleStyleTwo",
        "UISampleHandler", "UISampleSize", "width", "UISampleKey", "UISampleCall", "UISampleInline", "const",
        "UISamplePointers",
        "UISample", "sampled", "isSampled", "sampleHandler", "setSampleHandler:", "first", "setFirst:", "second",
        "setSecond:", "initWithStyle:handler:", "pair::", "reset", "class",
        "UISampleHostingController", "sampleWithName:", "reload", "sampledFlag", "setSampledFlag:",
        "UISampleSwiftKind"]))
    check("the compiler's imports are not counted, and a symbol is its C name or its class",
          [nonpublic.imported_name(s) for s in ("_OBJC_CLASS_$_UISample", "_stat$INODE64", "_objc_retain_x8",
                                                "_$s10Foundation4DateVMa", "_objc_msgSend", "__ZNSt3__16chrono",
                                                "_UISampleCall")],
          ["UISample", "stat", None, None, "objc_msgSend", None, "UISampleCall"])
    check("a name come, a name gone and a name found elsewhere are each a line of the difference",
          nonpublic.differences({"_come": {"sends"}, "_kept": {"string"}, "_moved": {"defines", "sends"}},
                                {"_kept": "string", "_moved": "sends", "_gone": "import"}),
          ["+ _come  sends", "- _gone  import", "~ _moved  sends -> sends,defines"])



def _anchors(text: str) -> set[str]:
    """What GitHub calls the headings of a Markdown file."""
    text = re.sub(r"(?ms)^```.*?^```", "", text)
    return {re.sub(r"[^\w\- ]", "", re.sub(r"\[([^\]]*)\]\([^)]*\)", r"\1", h).lower()).strip().replace(" ", "-")
            for h in re.findall(r"(?m)^#+ +(.*)$", text)}


@tier("anywhere")
def check_the_notes_are_linked_and_in_english() -> None:
    """Every link of the README and the notes leads somewhere, every note is in the index, and an item of the launcher's is called what an English screen calls it.

    The README was the notes as well, 730 lines of them, and named the
    launcher's buttons and settings in Japanese, which nobody reading it in
    English could find on a screen in English. What it said is in docs/ now,
    and it links there. PRIVACY.md is in both languages, and the words the
    survey's crawler looks for on a guest's screens are the guests'.
    """
    print("\nthe notes are linked and in English")
    notes = [ROOT / "README.md", ROOT / "AGENTS.md", *sorted((ROOT / "docs").glob("*.md"))]
    broken = []
    for note in notes:
        text = re.sub(r"(?ms)^```.*?^```", "", note.read_text())
        for link in re.findall(r"\]\(([^)\s]+)\)", text):
            if re.match(r"[a-z]+:", link):
                continue
            name, _, anchor = link.partition("#")
            there = note.parent / name if name else note
            if not there.exists() or anchor and anchor not in _anchors(there.read_text()):
                broken.append(f"{note.name}: {link}")
    check("every link leads to a file that is there, and to a heading of it", broken, [])
    index = (ROOT / "docs/README.md").read_text()
    check("every note is in the index", [n.name for n in notes if n.parent.name == "docs" and n.name != "README.md"
                                         and f"]({n.name})" not in index], [])
    japanese = re.compile(r"[\u3040-\u30ff\u3400-\u9fff]")
    check("nothing in them is called by its Japanese name",
          [f"{n.name}:{i}" for n in notes if n.name != "compat-survey.md"
           for i, line in enumerate(n.read_text().splitlines(), 1) if japanese.search(line)], [])
    check("the README stays one that is read through", len((ROOT / "README.md").read_text().splitlines()) <= 150, True)


@tier("anywhere")
def check_the_record_of_apples_names_is_of_the_published_build() -> None:
    """tools/nonpublic.py reads the published build, the .ipa's -- Release-JIT, in build/xcode or where tools/make_ipa.sh builds it -- and a build without the JIT is the App Store's, not the published one; the record says it is of that build.

    The App Store's build is not submitted for now (docs/building.md, "The two
    builds"), and what is published is the .ipa with the JIT, so the record
    of Apple's names that the SDK does not declare is of that build: it has
    the JIT's names as well, csops among them, with which the JIT asks how
    the copy was signed and which a build without the JIT does not import.
    Here on directories shaped as Xcode's products: Release-JIT's for the
    simulator and a device are found, in build/xcode and in build/ipa/derived
    a level further down, newest first, and Release's and Debug's are not; a
    launcher whose Info.plist has no key that only ios32/Info-JIT.plist has
    is the App Store's build. The add-on's host is built in Release-JIT as well,
    in build/addon/derived, and names what the .ipa's launcher must not: it is
    a library, and is not taken for it however new it is.
    """
    import plistlib
    import struct
    from tools import nonpublic
    print("\nthe record of Apple's names is of the published build")
    plain = plistlib.load(open(ROOT / "ios32/Info.plist", "rb"))
    jit = plistlib.load(open(ROOT / "ios32/Info-JIT.plist", "rb"))
    # A 64-bit Mach-O of arm64 with no load command: no class of the crawler's in it.
    program, library = (struct.pack("<IiiIIIII", 0xFEEDFACF, 0x0100000C, 0, kind, 0, 0, 0, 0) for kind in (2, 6))
    shapes = [("xcode/Build/Products/Release-JIT-iphonesimulator", jit, program),
              ("xcode/Build/Products/Release-iphonesimulator", plain, program),
              ("xcode/Build/Products/Debug-iphonesimulator", plain, program),
              ("ipa/derived/Build/Products/Release-JIT-iphoneos", jit, program),
              ("addon/derived/Build/Products/Release-JIT-iphoneos", jit, library)]
    with tempfile.TemporaryDirectory() as tmp:
        build = Path(tmp)
        for when, (where, info, code) in enumerate(shapes):
            app = build / where / "ios32.app"
            app.mkdir(parents=True)
            (app / "ios32").write_bytes(code)
            with open(app / "Info.plist", "wb") as f:
                plistlib.dump(info, f)
            os.utime(app / "ios32", (1_000_000 + when, 1_000_000 + when))
        check("Release-JIT's launchers, in build/xcode and in tools/make_ipa.sh's build/ipa/derived, newest first, "
              "and no other",
              [str(p.relative_to(build)) for p in nonpublic.published_launchers(build)],
              ["ipa/derived/Build/Products/Release-JIT-iphoneos/ios32.app",
               "xcode/Build/Products/Release-JIT-iphonesimulator/ios32.app"])
        check("...one with the JIT is the published build, and one without it the App Store's",
              [nonpublic.not_the_published(build / where / "ios32.app") for where, _, _ in shapes],
              [None, "it has no JIT (IOS32_JIT=0): the App Store's build",
               "it has no JIT (IOS32_JIT=0): the App Store's build", None, "it is the add-on's host (IOS32_ADDON=1)"])
    record = nonpublic.RECORD.read_text() if nonpublic.RECORD.is_file() else ""
    check("...and the record says it is of the published build, and lists the JIT's csops",
          (record.startswith("# Apple's names the published build of the launcher, the .ipa with the JIT, carries "),
           "Release-JIT (tools/make_ipa.sh's" in record, nonpublic.read_record().get("csops")),
          (True, True, "import"))


@tier("anywhere")
def check_a_file_cut_into_parts_reads_as_one() -> None:
    """A source file's parts are put back where they were, for whoever reads it.

    A file too long to work in keeps its place in the build and has runs of
    its lines moved into the directory beside it that has its name, with an
    #include where each run was: see tools/source_unit.py. The compiler is given
    the same text as before. So is a check that reads the source, as long as
    it reads through read_source -- and most of this suite finds a function by
    its first line and reads to its last, so it has to be exactly the same
    text, not nearly.

    The second half is about the tree: a part is one file's, is included there
    once, says so on its first line, and is never handed to a compiler by
    itself -- it can begin halfway down a function.
    """
    print("\na file cut into parts reads as one")
    from tools import source_unit  # noqa: PLC0415

    whole = ('#include "other/x.h"\n'
             "int f(int a) {\n"
             "    int b = a + 1;\n"
             "    // Part of the answer.\n"
             "    return b;\n"
             "}\n"
             "int c;\n")
    with tempfile.TemporaryDirectory() as tmp:
        tmp = Path(tmp)
        (tmp / "unit").mkdir()
        (tmp / "unit.cpp").write_text('#include "other/x.h"\n'
                                      "int f(int a) {\n"
                                      '#include "unit/body.cpp"\n'
                                      "}\n"
                                      '#include "unit/tail.cpp"\n')
        (tmp / "unit/body.cpp").write_text("// Part of unit.cpp: the body.\n"
                                           "    int b = a + 1;\n"
                                           "    // Part of the answer.\n"
                                           "    return b;\n")
        (tmp / "unit/tail.cpp").write_text("// Part of unit.cpp: the rest.\nint c;\n")
        (tmp / "plain.cpp").write_text(whole)
        check("the parts go back where their #include lines were",
              source_unit.read_unit(tmp / "unit.cpp") == whole, True)
        check("...each without the one line that says whose part it is, and no other",
              (source_unit.read_unit(tmp / "unit.cpp").count("// Part of"),
               '#include "other/x.h"' in source_unit.read_unit(tmp / "unit.cpp")), (1, True))
        check("...in the order the file includes them",
              [p.name for p in source_unit.parts(tmp / "unit.cpp")], ["body.cpp", "tail.cpp"])
        check("a file with no directory of its name is read as it is",
              (source_unit.read_unit(tmp / "plain.cpp") == whole, source_unit.parts(tmp / "plain.cpp")),
              (True, []))
        check("...and a part is known by where it is",
              (source_unit.is_part(tmp / "unit/body.cpp"), source_unit.is_part(tmp / "plain.cpp")),
              (True, False))
        # The tools that collect what the bridges answer glob for sources. A
        # part found that way and read alone has lost the lines above it.
        check("...and left out of a search for sources, so every line is read once",
              [p.name for p in source_unit.units(tmp, "**/*.cpp")], ["plain.cpp", "unit.cpp"])

    # The tree. Every directory under core/ that has a file of its name beside
    # it holds that file's parts and nothing else. Two files can have the name
    # -- guest_runtime.h and guest_runtime.mm -- and then a part is whichever's
    # includes it.
    makefile = (ROOT / "Makefile").read_text()
    project = (ROOT / "ios32.xcodeproj/project.pbxproj").read_text()
    strays, unheaded, compiled, repeated = [], [], [], []
    owners = sorted(p for p in (ROOT / "core").rglob("*")
                    if p.is_file() and (p.parent / p.stem).is_dir()
                    and p.suffix in (".mm", ".cpp", ".h", ".m", ".c"))
    for directory in sorted({p.parent / p.stem for p in owners}):
        mine = [p for p in owners if p.parent / p.stem == directory]
        listed = [(part, owner) for owner in mine for part in source_unit.parts(owner)]
        there = sorted(p for p in directory.iterdir() if p.is_file())
        strays += [p.relative_to(ROOT).as_posix() for p in there
                   if p not in [part for part, _ in listed]]
        repeated += [p.name for p in there if [part for part, _ in listed].count(p) > 1]
        for part, owner in listed:
            name = part.relative_to(ROOT).as_posix()
            if not part.read_text().startswith(f"// Part of {owner.relative_to(ROOT).as_posix()}"):
                unheaded.append(name)
            if name in makefile or f"{directory.name}/{part.name}" in project:
                compiled.append(name)
    check("every file in a directory of parts is included by the file it is part of", strays, [])
    check("...once", repeated, [])
    check("...and begins by naming that file", unheaded, [])
    check("...and neither build compiles a part by itself", compiled, [])


@tier("anywhere")
def check_the_trees_frozen_records_keep_no_line_of_a_staged_app() -> None:
    """The frozen records in the tree have no line over a staged app: those are the private overlay's.

    A record's run over an input that is not in the repository -- a staged
    app's binary, or an image made of one -- names its lines by the input's
    SHA-256, and what was answered of an app is the person's who has it, as
    the app is. tools/frozen.py keeps those lines in the private overlay's
    frozen/ under the tree's file name, and the tree's record says so in lines
    of its own (docs/architecture.md, "Frozen answers"). Held here, of every
    part: each SHA-256 a line of the tree's record is named by is one a
    `# input` line names, and each of those is an input the suite makes -- the
    binaries the image checks make, the ones made for the code map's faults
    and the four kept for the interpreter's lockstep -- by its bytes and its
    name; the record has a `# command` line for each run that is not over
    staged inputs and none for one that is; and a part with such runs says
    where their lines are. The overlay's own lines need the apps, and are held
    by each part's check of the local tier.
    """
    print("\nthe tree's frozen records keep no line of a staged app")
    from tools import frozen  # noqa: PLC0415
    made: dict[str, str] = {}
    for run in (r for part in frozen.PARTS.values() for r in part.runs if r.named):
        for p in run.inputs():
            made.setdefault(frozen.sha256(p), p.name.split(".")[0])
    undeclared, unmade, commands, apart = {}, {}, {}, {}
    for name, part in frozen.PARTS.items():
        text = part.path.read_text()
        declared = dict(re.findall(r"(?m)^# input ([0-9a-f]{64}) is (\S+)$", text))
        undeclared[name] = sorted({d for l in frozen.body(text)
                                   for d in re.findall(r"(?<![0-9a-f])[0-9a-f]{64}(?![0-9a-f])", l.split()[0])
                                   if d not in declared})
        unmade[name] = sorted(n for d, n in declared.items() if made.get(d) != n)
        commands[name] = (text.count("\n# command: "), sum(not r.again and not r.staged for r in part.runs))
        apart[name] = all(l in text.splitlines() for l in frozen.kept_apart(name)) if part.staged else None
    check("no line of a record in the tree is named by an input that no `# input` line names",
          undeclared, {name: [] for name in frozen.PARTS})
    check("...and every input a `# input` line names is one the suite makes, by its SHA-256 and its name",
          (unmade, len(made) > 20), ({name: [] for name in frozen.PARTS}, True))
    check("each record in the tree has the command of each run that is not over staged inputs, and of no other",
          {n: c[0] for n, c in commands.items()}, {n: c[1] for n, c in commands.items()})
    check("...and the parts that have runs over staged inputs say where their lines are",
          apart, {name: True if part.staged else None for name, part in frozen.PARTS.items()})
    check("...which are the runs over inputs the suite does not make: the staged apps' binaries, and the image "
          "the records name",
          sorted({r.inputs.__name__ for part in frozen.PARTS.values() for r in part.runs if r.staged}),
          ["recorded_image", "staged_app", "staged_binaries", "staged_binary"])


@tier("anywhere")
def check_a_linked_apps_directory_still_lists_its_bundles() -> None:
    """`make apps` finds the bundles when apps/ is a link, or holds links.

    The bundles moved to removable storage and apps/ became a link to them.
    The Makefile listed apps/ with `find apps -mindepth 1 -type d`, and find
    does not descend a link it is given, nor call a link a directory: the list
    came back empty, so `make apps` built nothing and said it had succeeded.
    Both shapes are made here, a link for the directory and one link per
    bundle, and the Makefile's own list is read out of each.
    """
    print("\na linked apps directory still lists its bundles")
    with tempfile.TemporaryDirectory() as tmp:
        tmp = Path(tmp)
        for name in ("A.app", "B.app"):
            (tmp / "store" / name).mkdir(parents=True)
            (tmp / "store" / name / "Info.plist").write_bytes(b"")
        (tmp / "store/data").mkdir()   # an app's own files parked beside it
        (tmp / "whole").mkdir()
        (tmp / "whole/apps").symlink_to(tmp / "store")
        (tmp / "each/apps").mkdir(parents=True)
        for name in ("A.app", "B.app"):
            (tmp / "each/apps" / name).symlink_to(tmp / "store" / name)
        (tmp / "show.mk").write_text(f"include {ROOT / 'Makefile'}\n"
                                     "show-app-ids:\n\t@echo \"[$(APP_IDS)]\"\n")
        listed = []
        for shape in ("whole", "each"):
            r = subprocess.run(["make", "-s", "-f", str(tmp / "show.mk"), "show-app-ids"],
                               cwd=tmp / shape, capture_output=True, text=True, timeout=60)
            listed.append(r.stdout.strip().splitlines()[-1:] if r.returncode == 0 else r.stderr[-200:])
        check("apps/ as a link, and apps/ holding a link per bundle, list the bundles",
              listed, [["[A.app B.app]"], ["[A.app B.app]"]])


def _image_of_nothing(revision: int) -> bytes:
    from tools.m32.image import VERSION
    head = bytearray(128)
    head[:8] = b"IOS32IMG"
    head[8:12] = VERSION.to_bytes(4, "little")
    head[116:120] = revision.to_bytes(4, "little")
    return bytes(head)


@tier("mac")
def check_an_image_is_staged_as_the_launcher_keeps_one() -> None:
    """An image `make apps` built is packed on its way to where the launcher looks, and the tools read either form.

    One that is not packed is no image to the launcher, which would convert
    the app again: a crawl's cached images would save it nothing.
    """
    from tools import packed_image
    from tools.compat import crawl
    print("\nan image is staged as the launcher keeps one")
    with tempfile.TemporaryDirectory() as d:
        t = Path(d)
        built, put, again = t / "built.i32", t / "put.i32", t / "again.i32"
        built.write_bytes(_image_of_nothing(7))
        crawl.put_image(built, put)
        crawl.put_image(put, again)
        check("an image is packed as it is put there, and one that is packed is put there as it is",
              ([packed_image.is_packed(p) for p in (built, put, again)], again.read_bytes() == put.read_bytes()),
              ([False, True, True], True))
        check("...and is the same image to the tools, with the same lowering revision",
              [(packed_image.whole(p) == built.read_bytes(), crawl.image_revision(p)) for p in (built, put)],
              [(True, 7), (True, 7)])


@tier("anywhere")
def check_a_crawl_stages_only_an_image_of_its_own_executable() -> None:
    """A cached image is staged for an app only when it was built from the
    executable the staging writes.

    cached_image offered build/apps/X.app/guest.i32 to every app whose bundle
    is called X.app, and the launcher takes a staged image with no record of
    its source as the bundle's (imageMatchesBundle). Two versions of a game
    in a corpus can ship the bundle name of a third, the edition `make apps` built
    that image from: their crawls ran the third one's code under their own
    identifier and resources, and nothing in their results said so. The same
    hole was in OUT/images/<key>.i32, which a later corpus that gives the key
    to another archive would have found.
    """
    import plistlib

    from tools.compat import corpus, crawl
    print("\na crawl stages only an image of its own executable")

    def ipa(path: Path, exe: bytes) -> corpus.App:
        damaged_ipa(path, "Game.app", {"Game": exe, "Info.plist": plistlib.dumps(
            {"CFBundleExecutable": "Game", "CFBundleIdentifier": "com.example.game"})})
        return corpus.discover([path])[0]

    def image(path: Path, revision: int) -> None:
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(_image_of_nothing(revision))

    built_from = b"\xce\xfa\xed\xfe" + b"the edition make apps built its image from " * 64
    another = b"\xce\xfa\xed\xfe" + b"another version under the same bundle name " * 64
    with tempfile.TemporaryDirectory() as d:
        t = Path(d)
        tree = t / "tree"
        (tree / "apps/Game.app").mkdir(parents=True)
        (tree / "apps/Game.app/Game").write_bytes(built_from)
        image(tree / "build/apps/Game.app/guest.i32", 7)
        same, other = ipa(t / "same.ipa", built_from), ipa(t / "other.ipa", another)
        was, crawl.ROOT = crawl.ROOT, tree
        try:
            check("build/apps/X.app's image is staged for the executable it was built from",
                  crawl.cached_image(same, t / "images", 7), tree / "build/apps/Game.app/guest.i32")
            check("...and not for another executable in a bundle of the same name",
                  crawl.cached_image(other, t / "images", 7), None)
            check("...nor at another lowering revision",
                  crawl.cached_image(same, t / "images", 8), None)
            staged = crawl.stage(other, t / "container", t / "images", 7)
            held = crawl.image_dir(t / "container", "Game.app") / "guest.i32"
            check("...so the launcher is left to convert the bundle's own",
                  held.exists(), False)
            held.parent.mkdir(parents=True)
            held.write_bytes(b"IOS32PAK" + bytes(24) + _image_of_nothing(7))  # what the launcher's conversion leaves
            crawl.keep_image(other, staged, t / "images", 7)
            check("an image kept under a key is staged again for that key's executable",
                  crawl.cached_image(other, t / "images", 7), t / f"images/{other.key}.i32")
            check("...by the size and CRC-32 written beside it",
                  (t / f"images/{other.key}.src").read_text().split(),
                  [str(len(another)), str(__import__("zlib").crc32(another))])
            moved = corpus.App(**{**other.as_dict(), "archive": str(t / "same.ipa"),
                                  "source": str(t / "same.ipa")})
            (tree / "apps/Game.app/Game").unlink()
            check("...and not for another archive a later corpus gives the same key",
                  crawl.cached_image(moved, t / "images", 7), None)
            # An image kept before there were records has none, and is not
            # trusted; the next conversion replaces it and writes one.
            (t / f"images/{other.key}.src").unlink()
            check("an image kept with no record is not staged",
                  crawl.cached_image(other, t / "images", 7), None)
            crawl.keep_image(other, staged, t / "images", 7)
            crawl.stage(other, t / "again", t / "images", 7)
            check("...and is put back as it was kept",
                  (crawl.image_dir(t / "again", "Game.app") / "guest.i32").read_bytes(), held.read_bytes())
            check("...and is kept again with one",
                  crawl.cached_image(other, t / "images", 7), t / f"images/{other.key}.i32")
        finally:
            crawl.ROOT = was


@tier("local")
def check_a_recordless_image_is_asked_whose_it_is() -> None:
    """The launcher converts again an image with no record of its source whose
    header is not of the executable beside it.

    imageMatchesBundle took such an image as the bundle's and wrote the
    executable's size and time beside it: a tool stages its cached images that
    way. One staged by the bundle's name alone was another executable's, and
    it ran. The header says which slice the image was built from, its entry
    point and the span of its segments, and the converter is asked whether the
    executable's are those: **m32run --image-of**, over the suite's own image
    and executables. The launcher's use of the answer is read.
    """
    print("\na record-less image is asked whose it is")
    if not ARMV6_SYMTAB_APP.exists():
        print("  (skipped: no second staged app to ask about)")
        return
    asked = [str(PRIMARY), str(ARMV6_SYMTAB_APP), "/dev/null"]
    r = subprocess.run([str(M32RUN), "--image-of", str(PRIMARY_IMAGE), *asked],
                       capture_output=True, text=True, timeout=120)
    got = {line.split("\t")[0]: line.split("\t")[1]
           for line in r.stdout.strip().splitlines() if "\t" in line}
    check("an image is its own executable's, not another app's; a file that is no "
          "executable is no evidence",
          [got.get(a) for a in asked], ["its own", "another's", "its own"])
    lower = (ROOT / "rust/crates/ios32-core/src/build.rs").read_text()
    launcher = (ROOT / "rust/crates/ios32-image/src/launcher.rs").read_text()
    rs = launcher[launcher.index("pub fn image_header_is_of("):]
    rs = rs[:rs.index("\n}\n")]
    abi = (ROOT / "rust/crates/ios32-core/src/image.rs").read_text()
    check("by the slice the converter picks, its entry and the span build() writes, which the builder's "
          "span is too; and it says nothing of a file it cannot read, which the ABI takes for yes",
          ("let mo = MachO::parse(file).ok()?;" in rs,
           "let (base, end) = vm_span(&mo)?;" in rs,
           "if let Some(subtype) = header.subtype\n        && subtype.get() != mo.cpusubtype & 0xFF\n" in rs,
           "header.entry == mo.entry & !1 && header.vm_base == base && header.vm_size == end.wrapping_sub(base)" in rs,
           "subtype: NonZeroU32::new(cpu_subtype)" in abi
           and "launcher::image_header_is_of(&header, file).unwrap_or(true)" in abi,
           "    let (vm_base, vm_end) = vm_span(mo).unwrap_or((0, 0));\n" in lower),
          (True,) * 6)
    store = (ROOT / "core/host/guest_runtime/image_store.mm").read_text()
    fn = store[store.index("BOOL imageMatchesBundle(NSString* bundle_dir, NSString* exe) {"):]
    fn = fn[:fn.index("\n}\n")]
    arm = fn[fn.index("if (!stamp) {"):]
    arm = arm[:arm.index("\n    }\n")]
    check("the launcher asks it before it records an image with no record as the bundle's",
          ("const BOOL read = readImageHeader(imagePathFor(bundle_dir), &packed);" in arm
           and "const ios32::ImageHeader& hdr = packed.image;" in arm and "if (mach.length && read &&" in arm,
           "!ios32_image_header_is_of(hdr.cpu_subtype, hdr.entry, hdr.vm_base, hdr.vm_size," in arm,
           arm.index("return NO;") < arm.index("recordImageSource(bundle_dir, exe, nil);")),
          (True, True, True))


@tier("anywhere")
def check_a_farm_calls_an_app_by_the_key_its_set_gave_it() -> None:
    """A farm holding one of two archives whose names spell the same key calls it
    by the key its set gave it.

    discover() names a second archive whose path spells an earlier one's key
    KEY-2, so the name depends on what else is under the root. A farm holding
    only that second archive called it KEY: its crawl went into the results,
    and its directory, as the other archive's. --keys names each app by its
    set's list, and every result row says which archive it is of.
    """
    import json
    import os
    import plistlib

    from tools.compat import corpus, crawl
    print("\na farm calls an app by the key its set gave it")
    with tempfile.TemporaryDirectory() as d:
        t = Path(d)
        (t / "set").mkdir()
        for name, ident in (("Game_v1.0.ipa", "com.example.one"),
                            ("Game\u2122_v1.0.ipa", "com.example.two")):
            damaged_ipa(t / "set" / name, "Game.app", {
                "Game": b"\xce\xfa\xed\xfe",
                "Info.plist": plistlib.dumps({"CFBundleExecutable": "Game",
                                              "CFBundleIdentifier": ident})})
        whole = corpus.discover([t / "set"])
        (t / "keys.jsonl").write_text(
            "".join(json.dumps({"key": a.key, "source": a.source}) + "\n" for a in whole))
        (t / "farm").mkdir()
        os.symlink(t / "set/Game\u2122_v1.0.ipa", t / "farm/Game\u2122_v1.0.ipa")
        farm = corpus.discover([t / "farm"])
        check("the set calls the two archives KEY and KEY-2",
              sorted((a.key, a.identifier) for a in whole),
              [("game-v1-0", "com.example.one"), ("game-v1-0-2", "com.example.two")])
        check("a farm of the second alone, read as it is, calls it KEY",
              [(a.key, a.identifier) for a in farm], [("game-v1-0", "com.example.two")])
        check("...and named by the set's list, KEY-2",
              [(a.key, a.identifier) for a in crawl.named_keys(farm, t / "keys.jsonl")],
              [("game-v1-0-2", "com.example.two")])
        # An archive the list does not name has no key to be recorded under.
        damaged_ipa(t / "farm/Other_v2.0.ipa", "Other.app", {
            "Other": b"\xce\xfa\xed\xfe",
            "Info.plist": plistlib.dumps({"CFBundleExecutable": "Other",
                                          "CFBundleIdentifier": "com.example.other"})})
        both = corpus.discover([t / "farm"])
        check("an archive the list does not name is left out",
              (len(both), [a.identifier for a in crawl.named_keys(both, t / "keys.jsonl")]),
              (2, ["com.example.two"]))
        row = crawl.verdict(farm[0], "ended", [], "", t)
        check("a result row says which archive it is of, by its real path",
              row.get("source"), os.path.realpath(t / "set/Game\u2122_v1.0.ipa"))
    src = (ROOT / "tools/compat/crawl.py").read_text()
    check("--keys is applied to what was found, before --only chooses among the keys",
          src.index("apps = named_keys(apps, args.keys)") < src.index("want = set(args.only)"),
          True)
    check("...and the row of an archive that could not be staged says its source too",
          'v = {"key": a.key, "source": os.path.realpath(a.source),' in src, True)


class _SimboxHost:
    """A host for the crawl's Simbox to drive, here, in place of ssh.

    x86sim's answers are canned as the host gives them; the host's own tar, rm
    and chmod are run for real on a directory standing in for the volume (the
    test's mount), with every absolute path mapped from the volume to it and
    held inside it. Every command is kept, as ssh was handed it and as the
    remote shell splits it. `failing` commands from now answer as ssh does
    when the host is gone (exit 255), `hanging` as a command that never
    finishes, and `stopped` commands run in the container (x86sim's, kill) as
    podman does when the container is not running (exit 125); a host command
    named in `host_codes` exits with its code there and is not run.
    `launched` is called at each launch with its environment.
    """

    VOLUME = "/srv/volumes/simdata/_data"
    DATA = "/data/x86sim/var/device-a64-p1/data/Containers/Data/Application/0A1B2C3D"

    def __init__(self, mount: Path) -> None:
        self.mount = mount
        self.calls: list[tuple[list[str], dict]] = []
        self.words: list[list[str]] = []
        self.failing = 0
        self.hanging = 0
        self.stopped = 0
        self.host_codes: dict[str, int] = {}
        self.running: set[int] = set()
        self.launched = None
        self.shot = b"\x89PNG\r\n\x1a\n not a real picture"
        (self.here(self.DATA) / "Documents").mkdir(parents=True)
        (mount / "home").mkdir()

    def here(self, path: str) -> Path:
        """The test's path of a container path, /data/REST."""
        assert path.startswith("/data/"), path
        return self.mount / path[len("/data/"):]

    def __call__(self, argv, **kw):
        import shlex
        argv = list(argv)
        self.calls.append((argv, kw))

        def answer(code: int = 0, out: str = "", err: str = ""):
            return subprocess.CompletedProcess(argv, code, out, err)
        if self.hanging:
            self.hanging -= 1
            raise subprocess.TimeoutExpired(argv, kw.get("timeout"))
        if self.failing:
            self.failing -= 1
            return answer(255, "", "ssh: connect to host port 22: Operation timed out\n")
        try:
            words = shlex.split(argv[-1])
        except ValueError as e:
            return answer(2, "", f"sh: {e}\n")
        self.words.append(words)
        if self.stopped and (words[-3:-1] == ["kill", "-0"] or "--phone" in words):
            self.stopped -= 1
            return answer(125, "", "Error: can only create exec sessions on running containers: "
                                   "container state improper\n")
        if words[-3:-1] == ["kill", "-0"]:
            return answer(0 if int(words[-1]) in self.running else 1)
        if words[0] in self.host_codes:
            if hasattr(kw.get("stdin"), "read"):    # the stream tar would have read
                kw["stdin"].read()
            return answer(self.host_codes[words[0]], "", f"{words[0]}: failed\n")
        if words[0] in ("tar", "rm", "chmod"):
            # The host's tar is GNU's, which writes a ._ member as the file it
            # is named; the Mac's would fold it back into an attribute.
            real = [words[0]] + (["--no-mac-metadata"] if words[0] == "tar" else [])
            for w in words[1:]:
                if w.startswith("/"):
                    # Nothing is run on a path outside the stand-in volume.
                    inside = w.startswith(self.VOLUME + "/")
                    w = str(self.mount / w[len(self.VOLUME) + 1:]) if inside else w
                    if not inside or not Path(w).resolve().is_relative_to(self.mount.resolve()):
                        return answer(126, "", f"{w}: outside the test's volume\n")
                real.append(w)
            r = subprocess.run(real, stdin=kw.get("stdin"), capture_output=True, text=True,
                               timeout=60)
            return answer(r.returncode, r.stdout, r.stderr)
        if "--phone" not in words:
            return answer(127, "", f"{words[0]}: command not found\n")
        rest = words[words.index("--phone") + 2:]
        if rest[0] == "get_app_container":
            return answer(0, self.DATA + "\n")
        if rest[0] == "terminate":
            gone, self.running = bool(self.running), set()
            return answer(0) if gone else answer(3, "", "found nothing to terminate\n")
        if rest[0] == "io":
            self.here(rest[2]).write_bytes(self.shot)
            return answer(0, rest[2] + "\n")
        assert rest[0] == "launch", rest
        env, args, i = {}, [], 1
        while i < len(rest):
            if rest[i] == "--terminate-running-process":
                i += 1
            elif rest[i] == "--env":
                k, _, v = rest[i + 1].partition("=")
                env[k], i = v, i + 2
            else:
                args = rest[i:]
                break
        if self.launched:
            self.launched(env, args[1:])
        self.running = {4242}
        return answer(0, f"{args[0]}: 4242\n")


def _simbox_env(mount: Path, **more: str) -> dict[str, str]:
    return {"IOS32_SIMBOX_SSH": "someone@host.example", "IOS32_SIMBOX_MOUNT": str(mount),
            "IOS32_SIMBOX_VOLUME": _SimboxHost.VOLUME, **more}


def _simbox(host: _SimboxHost, clock: list[float] | None = None, **kw):
    """A Simbox on `host`, its waits counted on `clock` rather than slept."""
    from tools.compat import crawl
    clock = clock if clock is not None else [0.0]

    def sleep(s: float) -> None:
        clock[0] += s
    kw.setdefault("patience", 30.0)
    return crawl.simulator("simbox:p1", _simbox_env(host.mount), control="/tmp/i32ssh-check/cm",
                           run=host, sleep=sleep, clock=lambda: clock[0], **kw)


def _a_bundle(path: Path, identifier: str) -> None:
    import plistlib
    (path / "Data").mkdir(parents=True)
    (path / "Info.plist").write_bytes(plistlib.dumps(
        {"CFBundleIdentifier": identifier, "CFBundleExecutable": "Game"}))
    (path / "Game").write_bytes(b"\xce\xfa\xed\xfe" + bytes(60))
    (path / "Data/level 1 (easy).dat").write_bytes(b"x" * 300)
    (path / "Data/latest.dat").symlink_to("level 1 (easy).dat")
    (path / "guest.i32").write_bytes(b"an earlier host's image")


def _crawl_on(host: _SimboxHost, argv: list[str], look=None) -> tuple[int, str]:
    """crawl.main on a simbox phone of `host`, and what it printed."""
    import contextlib
    import io
    from tools.compat import crawl
    clock = [0.0]
    made = crawl.simulator

    def simulator(udid, environ, display=None, patience=crawl.HOST_PATIENCE):
        def sleep(s: float) -> None:
            clock[0] += s
        return made(udid, _simbox_env(host.mount), display=display, patience=patience,
                    control="/tmp/i32ssh-check/cm", run=host, sleep=sleep,
                    clock=lambda: clock[0], look=look)
    said = io.StringIO()
    crawl.simulator = simulator
    try:
        with contextlib.redirect_stdout(said):
            code = crawl.main(argv)
    finally:
        crawl.simulator = made
    return code, said.getvalue()


def _json_key(line: str) -> str:
    import json
    return json.loads(line)["key"]


def _open_up(root: Path) -> None:
    """Every directory under `root` readable again, so a temporary directory goes."""
    for where, dirs, _ in os.walk(root):
        for d in dirs:
            if not os.path.islink(os.path.join(where, d)):
                os.chmod(os.path.join(where, d), 0o700)


_KEPT = ".fuse_hidden0000661000000003"


def _a_mount_that_keeps(walk: Path, times: list[int]):
    """shutil.rmtree, for the directory `walk` alone, as an sshfs mount without
    hard_remove removed it when FUSE-T's release of the walk's ack came after
    the unlink: libfuse renamed the file to .fuse_hidden* and kept it, so the
    directory stayed, and rmtree with ignore_errors said nothing. The next
    `times[0]` removals of `walk` do that (the ack renamed, a kept file kept,
    the rest removed); after them the release has come, and a kept file goes
    like any other. Every other path is the real rmtree's."""
    import shutil
    from unittest import mock
    real = shutil.rmtree

    def rmtree(path, *a, **kw):
        if Path(path) != walk or not walk.is_dir():
            return real(path, *a, **kw)
        if times[0] <= 0:
            return real(path, *a, **kw)
        times[0] -= 1
        for q in walk.iterdir():
            if q.name == "ack":
                q.rename(walk / _KEPT)
            elif q.is_dir() and not q.is_symlink():
                real(q)
            elif not q.name.startswith(".fuse_hidden"):
                q.unlink()
        if not kw.get("ignore_errors") and not (a and a[0]):
            raise OSError(66, "Directory not empty", str(walk))
    return mock.patch.object(shutil, "rmtree", rmtree)


def _crawl_or_its_exception(host: _SimboxHost, argv: list[str]) -> tuple[int | str, str]:
    """_crawl_on's exit and what it printed, or the exception that ended it
    (what the crawl stopped with before) named in place of the exit."""
    try:
        return _crawl_on(host, argv)
    except Exception as e:  # noqa: BLE001 -- the old crawl's traceback is the answer
        return f"{type(e).__name__}: {e}", ""


@tier("anywhere")
def check_a_mac_simulator_is_driven_by_the_commands_it_was() -> None:
    """A simulator of this Mac's is asked through simctl as it was before simbox.

    The simulator became one of two kinds chosen by --udid; a Mac one must run
    exactly the commands it ran: the launch's environment as SIMCTL_CHILD_*,
    the screenshot with --display when one is asked for, liveness by the
    Mac's own kill(pid, 0), and `sample` of a stuck launcher.

    Each has a limit. Without one, a password dialogue a debugger had left on
    the Mac's screen held every launch and every `sample` of three crawls at
    once until somebody came and looked.
    """
    print("\na mac simulator is driven by the commands it was")
    from tools.compat import crawl
    calls: list[tuple[list[str], dict]] = []

    def run(argv, **kw):
        calls.append((list(argv), kw))
        out = {"get_app_container": "/Users/x/Containers/Data/Application/U1\n",
               "launch": "jp.example.host: 4242\n"}.get(argv[2], "")
        return subprocess.CompletedProcess(argv, 0, out, "")
    sim = crawl.simulator("U", {}, run=run)
    with tempfile.TemporaryDirectory() as d:
        shot, sample = Path(d) / "001.png", Path(d) / "sample.txt"
        shot.write_bytes(b"x")
        answers = (sim.container("jp.example.host"),
                   sim.launch("jp.example.host", {"IOS32_CRAWL": "steps=1", "K": "a (b)"},
                              ["-AppleLanguages", "(ja)"]),
                   sim.screenshot(shot, "front"), sim.screenshot(shot, None))
        sim.terminate("jp.example.host")
        sim.bring_back("jp.example.host")
        sim.sample(4242, sample)
    check("a Mac udid needs no IOS32_SIMBOX_* and is simctl's",
          (type(sim).__name__, answers),
          ("Simctl", (Path("/Users/x/Containers/Data/Application/U1"), 4242, True, True)))
    check("...which it is asked with the commands it always was",
          [argv for argv, _ in calls],
          [["xcrun", "simctl", "get_app_container", "U", "jp.example.host", "data"],
           ["xcrun", "simctl", "launch", "--terminate-running-process", "U", "jp.example.host",
            "-AppleLanguages", "(ja)"],
           ["xcrun", "simctl", "io", "U", "screenshot", "--display=front", str(shot)],
           ["xcrun", "simctl", "io", "U", "screenshot", str(shot)],
           ["xcrun", "simctl", "terminate", "U", "jp.example.host"],
           ["xcrun", "simctl", "launch", "U", "jp.example.host"],
           ["sample", "4242", "3", "-file", str(sample)]])
    env = calls[1][1].get("env") or {}
    check("...the launch's environment as SIMCTL_CHILD_*, over the crawl's own",
          ({k: v for k, v in env.items() if os.environ.get(k) != v},
           all(env.get(k) == v for k, v in os.environ.items()
               if not k.startswith("SIMCTL_CHILD_"))),
          ({"SIMCTL_CHILD_IOS32_CRAWL": "steps=1", "SIMCTL_CHILD_K": "a (b)"}, True))
    gone = subprocess.Popen(["/usr/bin/true"])
    gone.wait()
    check("...and its pid asked of the Mac itself",
          (sim.alive(os.getpid()), sim.alive(None), sim.alive(gone.pid), len(calls)),
          (True, False, False, 7))

    def silent(argv, **kw):
        raise subprocess.TimeoutExpired(argv, kw["timeout"])
    dead, gave_up = crawl.simulator("U", {}, run=silent), {}
    for name, ask in {"container": lambda: dead.container("h"), "launch": lambda: dead.launch("h", {}),
                      "terminate": lambda: dead.terminate("h"), "bring_back": lambda: dead.bring_back("h"),
                      "screenshot": lambda: dead.screenshot(Path("x.png"), None),
                      "sample": lambda: dead.sample(4242, Path("x.txt"))}.items():
        try:
            ask()
            gave_up[name] = None
        except crawl.HostGone as e:
            gave_up[name] = re.search(r"`(.*)`", str(e))[1]
    check("a simulator that never answers stops the crawl, and a `sample` that never comes does not",
          gave_up, {"container": "simctl get_app_container", "launch": "simctl launch",
                    "terminate": "simctl terminate", "bring_back": "simctl launch",
                    "screenshot": "simctl io", "sample": None})
    driver = read_source("tools/compat/crawl.py")
    run_body = driver[driver.index("def _run(app: App, args, data: Path, outdir: Path"):]
    run_body = run_body[:run_body.index("\n\n\n")]
    check("the run asks the simulator and runs no command of its own",
          ("pid = sim.launch(args.host, {" in run_body,
           "if sim.screenshot(path, args.display):" in run_body,
           'sim.sample(pid, outdir / "sample.txt")' in run_body,
           "subprocess" in run_body),
          (True, True, True, False))


@tier("anywhere")
def check_a_simbox_phone_is_driven_over_ssh_with_its_words_intact() -> None:
    """A phone of x86Sim's on another host is driven by its CLI over ssh.

    ssh hands the host one string, which the shell there splits again: a word
    with a space, a bracket or a quote in it -- -AppleLanguages "(ja)", or an
    environment value -- arrives as it was given only when each word is quoted
    for that shell. The person's ssh options come first (ssh keeps the first
    value it is given, so theirs win) and the destination after every option;
    the environment is --env K=V, one each; the container's paths are the
    mount's; and the launcher's pid is asked in the container, with the words
    of IOS32_SIMBOX_EXEC before its program.
    """
    print("\na simbox phone is driven over ssh with its words intact")
    from tools.compat import crawl
    with tempfile.TemporaryDirectory() as d:
        mount = Path(d) / "mount"
        host = _SimboxHost(mount)
        opts = '-o "IdentityAgent=/Users/someone/agent dir/agent.sock" -p 2222'
        sim = crawl.simulator("simbox:p1", _simbox_env(mount, IOS32_SIMBOX_SSH_OPTS=opts),
                              control="/tmp/i32ssh-check/cm", run=host)
        data = sim.container("jp.example.host")
        odd = "it's (a) \"test\" $HOME `id` ; \\ end"
        pid = sim.launch("jp.example.host", {"IOS32_AUTOLAUNCH": "com.example.game",
                                             "IOS32_CRAWL": "steps=60,seconds=240", "ODD": odd},
                         ["-AppleLanguages", "(ja)"])
        sim.terminate("jp.example.host")
        sim.bring_back("jp.example.host")
        alive = sim.alive(pid)
        argv = host.calls[1][0]
        prefix = crawl.SIMBOX_EXEC.split()
        launch = [*prefix, "--phone", "p1", "launch", "--terminate-running-process",
                  "--env", "IOS32_AUTOLAUNCH=com.example.game",
                  "--env", "IOS32_CRAWL=steps=60,seconds=240", "--env", f"ODD={odd}",
                  "jp.example.host", "-AppleLanguages", "(ja)"]
        check("ssh is given the person's options, the crawl's, the socket, the host, one string",
              argv[:-1],
              ["ssh", "-o", "IdentityAgent=/Users/someone/agent dir/agent.sock", "-p", "2222",
               "-o", "BatchMode=yes", "-o", "ConnectTimeout=15", "-o", "ServerAliveInterval=5",
               "-o", "ServerAliveCountMax=3", "-o", "ControlMaster=auto",
               "-o", "ControlPersist=60", "-o", "ControlPath=/tmp/i32ssh-check/cm",
               "someone@host.example"])
        # The string through a real shell, as the host's would split it.
        split = subprocess.run(["/bin/sh", "-c", "printf '%s\\0' " + argv[-1]],
                               capture_output=True, timeout=30).stdout.decode().split("\0")[:-1]
        check("...which a shell splits back into the launch's words, odd ones and all",
              split, launch)
        check("...each word quoted for it",
              (argv[-1].endswith(" jp.example.host -AppleLanguages '(ja)'"),
               "'ODD=it'\"'\"'s (a) \"test\" $HOME `id` ; \\ end'" in argv[-1]), (True, True))
        check("the other commands are x86sim's for the phone, and the pid is the container's",
              [w for w in host.words if w[-3:-1] != ["kill", "-0"]][2:] + [host.words[-1]],
              [[*prefix, "--phone", "p1", "terminate", "jp.example.host"],
               [*prefix, "--phone", "p1", "launch", "jp.example.host"],
               [*prefix[:-1], "kill", "-0", "4242"]])
        check("the container's path is the mount's, and the launch's pid is read",
              (data, pid, alive),
              (host.here(host.DATA), 4242, True))
        host.words.clear()
        other = crawl.simulator("simbox:phone 2", _simbox_env(
            mount, IOS32_SIMBOX_EXEC="podman exec -i box2 /opt/x86sim/x86sim"),
            control="/tmp/i32ssh-check/cm", run=host)
        other.terminate("jp.example.host")
        host.running = {77}
        other.alive(77)
        check("IOS32_SIMBOX_EXEC is the prefix when set, and its words less the last run kill",
              host.words,
              [["podman", "exec", "-i", "box2", "/opt/x86sim/x86sim", "--phone", "phone 2",
                "terminate", "jp.example.host"],
               ["podman", "exec", "-i", "box2", "kill", "-0", "77"]])

        def outside(said: str, code: int = 0):
            def run(argv, **kw):
                return subprocess.CompletedProcess(argv, code, said, "")
            box = crawl.simulator("simbox:p1", _simbox_env(mount),
                                  control="/tmp/i32ssh-check/cm", run=run)
            try:
                return box.container("jp.example.host")
            except crawl.Misconfigured as e:
                return type(e).__name__
        check("a container outside /data is said, and an app not installed is None",
              (outside("/var/mobile/Containers/Data/Application/0A1B\n"), outside("", 1)),
              ("Misconfigured", None))
    check("a pid is read from the answer simctl and x86sim both give",
          (crawl.launched_pid("jp.example.host: 4242\n"), crawl.launched_pid("no such app\n")),
          (4242, None))


@tier("anywhere")
def check_a_simbox_screenshot_is_moved_here_and_its_file_there_removed() -> None:
    """A simbox screenshot leaves nothing on the host.

    x86sim writes the newest frame where the container can, under /data/home,
    which the Mac reads through the mount. Each shot has a name of the phone's
    and its own, is moved to the crawl's shots (not copied), and is removed
    there even when the move fails or x86sim does; what a crawl of the same
    phone left when it was stopped mid-shot goes at the first shot, and a
    shot of another phone's stays. There is one display: --display is refused.
    """
    print("\na simbox screenshot is moved here and its file there removed")
    from tools.compat import crawl
    with tempfile.TemporaryDirectory() as d:
        t = Path(d)
        host = _SimboxHost(t / "mount")
        home = t / "mount/home"
        (home / "ios32-crawl.p1.999.3.png").write_bytes(b"left")
        (home / "ios32-crawl.p10.999.3.png").write_bytes(b"another phone's")
        sim = _simbox(host)
        shots = t / "shots"
        shots.mkdir()
        first = sim.screenshot(shots / "001.png", None)
        second = sim.screenshot(shots / "002.png", None)
        names = [w[-1] for w in host.words]
        check("each shot is x86sim's io screenshot to a name of its own under /data/home",
              [w[-3:-1] for w in host.words] + [len(set(names))]
              + [n.startswith(f"/data/home/ios32-crawl.p1.{os.getpid()}.") for n in names],
              [["io", "screenshot"], ["io", "screenshot"], 2, True, True])
        check("...moved here whole, and gone from the host, with an earlier crawl's leftover",
              (first, second, (shots / "001.png").read_bytes(), (shots / "002.png").read_bytes(),
               sorted(p.name for p in home.iterdir())),
              (True, True, host.shot, host.shot, ["ios32-crawl.p10.999.3.png"]))
        missed = sim.screenshot(t / "no such dir/003.png", None)
        check("a move that fails still removes the file there",
              (missed, sorted(p.name for p in home.iterdir())),
              (False, ["ios32-crawl.p10.999.3.png"]))

        def half(argv, **kw):
            r = host(argv, **kw)
            return subprocess.CompletedProcess(argv, 1, "", "io: no frame yet\n")
        sim.run = half
        check("...and so does x86sim's own failure after it began the file",
              (sim.screenshot(shots / "004.png", None), (shots / "004.png").exists(),
               sorted(p.name for p in home.iterdir())),
              (False, False, ["ios32-crawl.p10.999.3.png"]))
        try:
            crawl.simulator("simbox:p1", _simbox_env(t / "mount"), display="front",
                            control="/tmp/i32ssh-check/cm", run=host)
            refused = None
        except crawl.Misconfigured as e:
            refused = "--display" in str(e)
        check("--display is refused for a phone with one display", refused, True)


@tier("anywhere")
def check_a_simbox_is_asked_after_the_launcher_every_few_seconds() -> None:
    """The crawl's loop asks whether the launcher lives five times a second.

    On a Mac that is a kill(pid, 0); of a simbox it is a round trip over ssh
    into the container. So the answer is kept for ALIVE_EVERY seconds and the
    host asked again only after, which still sees a launcher that has gone
    within a few seconds. A launch, or another pid, is asked at once. And
    `sample` has nothing to read there: it runs nothing and writes nothing.
    """
    print("\na simbox is asked after the launcher every few seconds")
    from tools.compat import crawl
    with tempfile.TemporaryDirectory() as d:
        t = Path(d)
        host = _SimboxHost(t / "mount")
        clock = [100.0]
        sim = _simbox(host, clock)
        host.running = {4242}
        seen = []
        for at, running in ((100.0, True), (101.0, True), (102.9, True), (102.95, False),
                            (103.0, False), (103.1, False), (106.1, False)):
            clock[0] = at
            if not running:
                host.running = set()
            seen.append((sim.alive(4242), sum(1 for w in host.words if w[-3:-1] == ["kill", "-0"])))
        check("one ask per interval: the answer kept, and a launcher gone seen at the next",
              seen, [(True, 1), (True, 1), (True, 1), (True, 1), (False, 2), (False, 2),
                     (False, 3)])
        host.running = {4242, 5151}
        check("...another pid is asked at once, and a launch asks again",
              (sim.alive(5151), sim.launch("jp.example.host", {}) and sim.alive(4242),
               sum(1 for w in host.words if w[-3:-1] == ["kill", "-0"])),
              (True, True, 5))
        before = len(host.calls)
        import contextlib
        import io
        said = io.StringIO()
        with contextlib.redirect_stdout(said):
            sim.sample(4242, t / "sample.txt")
            sim.sample(4242, t / "sample.txt")
        check("sample runs nothing, writes nothing, and says so once",
              (len(host.calls) - before, (t / "sample.txt").exists(),
               said.getvalue().count("no sample.txt")), (0, False, 1))
        check("the interval is a few seconds", 1 <= crawl.ALIVE_EVERY <= 5, True)


@tier("anywhere")
def check_a_simbox_that_is_not_set_up_stops_the_crawl_with_exit_2() -> None:
    """A simbox the environment does not describe is said, by name, with exit 2.

    The host's address and user are nobody else's business, so they are read
    from the environment and never from the tree; a missing variable is named
    before anything runs. And ssh's control socket must have a short path: a
    Unix socket's holds 104 bytes with ssh's 17 added while it is made, and a
    longer one fails every command with exit 255 -- which would read as a
    host that does not answer, and stop the crawl with 5 after six minutes.
    """
    print("\na simbox that is not set up stops the crawl with exit 2")
    import contextlib
    import io
    from unittest import mock
    from tools.compat import crawl

    def crawl_with(env: dict[str, str], *more: str, udid: str = "simbox:p1") -> tuple[int, str]:
        said = io.StringIO()
        with tempfile.TemporaryDirectory() as d, mock.patch.dict(os.environ, env):
            for k in [k for k in os.environ if k.startswith("IOS32_SIMBOX_") and k not in env]:
                del os.environ[k]
            with contextlib.redirect_stdout(said):
                code = crawl.main(["--udid", udid, "--out", str(Path(d) / "out"), *more])
        return code, said.getvalue().strip()
    names = ("IOS32_SIMBOX_SSH", "IOS32_SIMBOX_MOUNT", "IOS32_SIMBOX_VOLUME")
    none, ssh_only = crawl_with({}), crawl_with({"IOS32_SIMBOX_SSH": "someone@host.example"})
    check("with nothing set, exit 2 naming the three it needs",
          (none[0], [n in none[1] for n in names]), (2, [True, True, True]))
    check("...and with one set, the two left",
          (ssh_only[0], [n in ssh_only[1] for n in names]), (2, [False, True, True]))
    full = {"IOS32_SIMBOX_SSH": "someone@host.example", "IOS32_SIMBOX_MOUNT": "/nonexistent/mount",
            "IOS32_SIMBOX_VOLUME": _SimboxHost.VOLUME}
    for name, env, more, udid, word in (
            ("a phone with no name", full, (), "simbox:", "NAME"),
            ("options that do not split", {**full, "IOS32_SIMBOX_SSH_OPTS": "-o 'Foo=bar"}, (),
             "simbox:p1", "IOS32_SIMBOX_SSH_OPTS"),
            ("a volume that is not absolute", {**full, "IOS32_SIMBOX_VOLUME": "srv/v"}, (),
             "simbox:p1", "IOS32_SIMBOX_VOLUME"),
            ("a volume with ..", {**full, "IOS32_SIMBOX_VOLUME": "/srv/../etc"}, (),
             "simbox:p1", "IOS32_SIMBOX_VOLUME"),
            ("the volume /", {**full, "IOS32_SIMBOX_VOLUME": "/"}, (), "simbox:p1",
             "IOS32_SIMBOX_VOLUME"),
            ("an exec of one word", {**full, "IOS32_SIMBOX_EXEC": "x86sim"}, (), "simbox:p1",
             "IOS32_SIMBOX_EXEC"),
            ("--display", full, ("--display", "front"), "simbox:p1", "--display")):
        code, said = crawl_with(env, *more, udid=udid)
        check(f"...{name}: exit 2, saying so", (code, word in said), (2, True))
    long = ("/private/tmp/a-scratch-directory-of-someones/that-is-longer-than-a-socket/"
            "i32ssh-abcdefgh/cm")
    try:
        crawl.simulator("simbox:p1", full, control=long, run=lambda *a, **k: None)
        too_long = None
    except crawl.Misconfigured as e:
        too_long = str(e)
    check("a control socket path past 80 bytes is refused before ssh runs, its length said",
          (len(long) > crawl.CONTROL_PATH_LONGEST, too_long is not None
           and f"{len(long)} bytes" in too_long), (True, True))
    deep = "/var/folders/ab/cdefghijklmnopqrstuvwxyz0123/T/and/then/some/more/than/fits"
    check("the socket's directory is the temporary one where its path fits, /tmp where not",
          (crawl.control_base("/var/folders/ab/cdefghijklmnopqrstuvwxyz0123/T/"),
           crawl.control_base(deep), crawl.control_base("/tmp")),
          ("/var/folders/ab/cdefghijklmnopqrstuvwxyz0123/T/", "/tmp", "/tmp"))
    check("...and a path made in either fits",
          [len(os.path.join(b, crawl.CONTROL_DIR_PREFIX + "abcdefgh", "cm"))
           <= crawl.CONTROL_PATH_LONGEST
           for b in (crawl.control_base("/var/folders/ab/cdefghijklmnopqrstuvwxyz0123/T/"),
                     crawl.control_base(deep))], [True, True])
    driver = read_source("tools/compat/crawl.py")
    check("the factory makes its directory there and the socket a short name in it",
          ("dir=control_base(tempfile.gettempdir()))" in driver,
           'control = os.path.join(made, "cm")' in driver), (True, True))


@tier("mac")
def check_a_host_that_does_not_answer_stops_the_crawl_with_exit_5() -> None:
    """A simbox host that stops answering is not an app's failure.

    ssh's own failure (exit 255) or a command that does not finish is asked
    again with a growing wait; a host that answers again is used as before.
    One that has not answered for --host-patience seconds stops the crawl with
    exit 5, writes no result for the app that was running, and asks nothing
    more of the host. What can be put right is: the app's saved data comes
    back if the mount answers, and the staged bundle is left listed, for the
    next run -- a --resume, which runs the app again -- to remove.
    """
    print("\na host that does not answer stops the crawl with exit 5")
    import json
    from tools.compat import crawl
    with tempfile.TemporaryDirectory() as d:
        t = Path(d)
        host = _SimboxHost(t / "mount")
        clock = [0.0]
        sim = _simbox(host, clock)
        host.failing, host.hanging = 2, 1
        sim.terminate("jp.example.host")
        check("a host that hangs once and fails twice is asked again, after 2, 4 and 8 s",
              (len(host.calls), clock[0], sim.gone), (4, 14.0, None))
        host.failing = 10 ** 6
        clock[0] = 0.0
        try:
            sim.terminate("jp.example.host")
            gone = None
        except crawl.HostGone as e:
            gone = str(e)
        check("...and one that does not answer for the patience is gone, saying for how long",
              (len(host.calls) - 4, clock[0], gone is not None and "for 30 s" in gone),
              (5, 30.0, True))
        asked = len(host.calls)
        try:
            sim.alive(4242)
        except crawl.HostGone:
            pass
        check("...after which nothing more is asked of it", len(host.calls), asked)

    with tempfile.TemporaryDirectory() as d:
        t = Path(d)
        host = _SimboxHost(t / "mount")
        _a_bundle(t / "corpus/CrawlCheck.app", "com.example.crawlcheck")
        data = host.here(host.DATA)
        saved = data / "Documents/data/com.example.crawlcheck"
        saved.mkdir(parents=True)
        (saved / "slot.sav").write_text("a person's")
        jl = data / "Documents/crawl/crawl.jsonl"
        bundle = data / "Documents/apps/CrawlCheck.app"

        def walk_then_lose_the_host(env, args):
            jl.write_text('{"event": "start"}\n')
            saved.mkdir(parents=True, exist_ok=True)
            (saved / "slot.sav").write_text("the crawl's")
            (bundle / "Saves/deeper").mkdir(parents=True)
            (bundle / "Saves/deeper/slot1.sav").write_bytes(b"x")
            os.chmod(bundle / "Saves/deeper", 0)
            os.chmod(bundle / "Saves", 0)
            host.failing = 10 ** 6
        host.launched = walk_then_lose_the_host
        argv = [str(t / "corpus"), "--udid", "simbox:p1", "--out", str(t / "out"), "--no-ocr",
                "--no-keep-images", "--min-free-gb", "0", "--host-patience", "30"]
        try:
            code, said = _crawl_on(host, argv)
            results = t / "out/crawl/results.jsonl"
            check("the host lost mid-app: exit 5, and no result for the app",
                  (code, results.read_text() if results.exists() else ""), (5, ""))
            check("...said, with the app named as not recorded",
                  ("crawlcheck: not recorded" in said, "did not answer for 30 s" in said,
                   "run again with --resume" in said), (True, True, True))
            check("...its saved data is back as it was, and nothing says it is running",
                  ((saved / "slot.sav").read_text(), (data / crawl.SHELF).exists(),
                   (data / crawl.RUNNING).exists()), ("a person's", False, False))
            check("...and the bundle it staged is left listed for the next run",
                  (bundle.exists(), (data / crawl.STAGED).read_text()),
                  (True, "CrawlCheck.app\n"))

            def walk(env, args):
                jl.write_text('{"event": "start"}\n{"event": "stopped"}\n')
            host.launched = walk
            host.failing = 0
            host.words.clear()
            code, said = _crawl_on(host, argv + ["--resume"])
            rows = [json.loads(line) for line in results.read_text().splitlines()]
            check("--resume runs it again, to its result",
                  (code, [(r["key"], r["end"]) for r in rows]), (0, [("crawlcheck", "stopped")]))

            from pathlib import PurePosixPath

            def what(w: list[str]) -> tuple[str, str]:
                return w[0], PurePosixPath(w[2] if w[0] == "tar" else w[-1]).name
            check("...removing the bundle left behind (rm, chmod, rm: a guest's mode-0 "
                  "directory in it), staging it in one stream and removing it after",
                  [what(w) for w in host.words if w[0] in ("rm", "chmod", "tar")],
                  [("rm", "CrawlCheck.app"), ("chmod", "CrawlCheck.app"), ("rm", "CrawlCheck.app"),
                   ("rm", "CrawlCheck_app"), ("tar", "apps"), ("rm", "CrawlCheck_app"),
                   ("rm", "CrawlCheck.app"), ("rm", "CrawlCheck_app")])
            check("...and leaves the container as it found it",
                  (sorted(p.name for p in (data / "Documents/apps").iterdir()),
                   (data / crawl.STAGED).exists(), (saved / "slot.sav").read_text()),
                  ([], False, "a person's"))
        finally:
            _open_up(t)
    driver = read_source("tools/compat/crawl.py")
    check("exit 5 is main's answer to a host that is gone, documented beside 2, 3 and 4",
          ("    except HostGone as e:\n" in driver and "        return 5\n" in driver,
           "| 5 |" in read_source("docs/compat-survey.md")), (True, True))


@tier("mac")
def check_a_stopped_container_is_waited_for_as_a_lost_host_is() -> None:
    """A simbox container that is not running is no answer, not an app's result.

    podman refuses to run anything in a stopped container with its own exit
    code, 125 ("container ... is not running", "no such container"). Read as
    an answer, a launch had no pid, the launcher read as gone, and every app
    was recorded as process-gone within seconds. A command run through
    IOS32_SIMBOX_EXEC -- x86sim's, and kill -- that exits 125 is waited out
    as ssh's own failure is: a container back within --host-patience lets the
    crawl go on, one that is not stops it with exit 5 and no result for the
    app. A command run on the host itself (tar, rm, chmod) keeps its codes.
    """
    print("\na stopped container is waited for as a lost host is")
    import json
    from tools.compat import crawl
    with tempfile.TemporaryDirectory() as d:
        t = Path(d)
        host = _SimboxHost(t / "mount")
        clock = [0.0]
        sim = _simbox(host, clock)
        host.stopped = 3
        sim.terminate("jp.example.host")
        check("a container stopped for three commands is asked again, after 2, 4 and 8 s",
              (len(host.calls), clock[0], sim.gone), (4, 14.0, None))
        host.host_codes = {"rm": 125, "chmod": 125, "tar": 125}
        bundle = t / "local/CrawlCheck.app"
        bundle.mkdir(parents=True)
        (bundle / "Info.plist").write_bytes(b"x")
        dest = host.here(host.DATA) / "Documents/apps/CrawlCheck.app"
        sim.remove_tree(dest)
        try:
            sim.send(bundle, dest)
            sent = None
        except crawl.HostGone:
            sent = "HostGone"
        except OSError:
            sent = "OSError"
        check("...but tar, rm and chmod on the host exiting 125 are their own answers, "
              "asked once each",
              ([w[0] for w in host.words[-4:]], len(host.calls), clock[0], sent, sim.gone),
              (["rm", "chmod", "rm", "tar"], 8, 14.0, "OSError", None))

    with tempfile.TemporaryDirectory() as d:
        t = Path(d)
        host = _SimboxHost(t / "mount")
        _a_bundle(t / "corpus/CrawlCheck.app", "com.example.crawlcheck")
        data = host.here(host.DATA)
        jl = data / "Documents/crawl/crawl.jsonl"

        def walk_then_stop_the_container(env, args):
            jl.write_text('{"event": "start"}\n')
            host.stopped = 10 ** 6
        host.launched = walk_then_stop_the_container
        argv = [str(t / "corpus"), "--udid", "simbox:p1", "--out", str(t / "out"), "--no-ocr",
                "--no-keep-images", "--min-free-gb", "0", "--host-patience", "30"]
        code, said = _crawl_on(host, argv)
        results = t / "out/crawl/results.jsonl"
        check("a container stopped mid-app for the patience: exit 5, and no result for the app",
              (code, results.read_text() if results.exists() else "",
               "crawlcheck: not recorded" in said, "container state improper" in said),
              (5, "", True, True))

        def walk(env, args):
            jl.write_text('{"event": "start"}\n{"event": "stopped"}\n')
        host.launched = walk
        host.stopped = 3
        code, said = _crawl_on(host, argv + ["--resume"])
        rows = [json.loads(line) for line in results.read_text().splitlines()]
        check("...and one that is back within it lets the crawl go on to the app's result",
              (code, [(r["key"], r["end"]) for r in rows], "answered again" in said),
              (0, [("crawlcheck", "stopped")], True))
    driver = read_source("tools/compat/crawl.py")
    box = driver[driver.index("class Simbox:"):driver.index("def simulator(")]
    check("every command run in the container goes through the 125 rule, and none on the host",
          (box.count("self.boxed(self.x86sim("), box.count("self.boxed(self.in_container("),
           box.count("self.remote(self.x86sim("), box.count("self.remote(self.in_container(")),
          (5, 1, 0, 0))


@tier("mac")
def check_a_mount_that_does_not_answer_does_not_hold_the_crawl() -> None:
    """The simbox's mount is looked at in a process of its own, with a timeout.

    A call into a FUSE mount whose host has gone can block the process making
    it, and a Python blocked in one cannot be woken. So the mount is looked
    at by `stat` in a process that is killed when it has not answered in time
    -- at the start and before each batch -- and a mount that does not answer
    for the patience stops the crawl with exit 5, as its host would. One that
    answers that the mount is not there at the start is a mistake in the
    setting, exit 2.
    """
    print("\na mount that does not answer does not hold the crawl")
    import time as _time
    from tools.compat import crawl
    with tempfile.TemporaryDirectory() as d:
        t = Path(d)
        pidfile = t / "pid"
        never = ["/bin/sh", "-c", f"echo $$ > '{pidfile}'; exec sleep 30"]
        began = _time.monotonic()
        answer = crawl.answers_within(never, 0.5)
        took = _time.monotonic() - began
        pid = int(pidfile.read_text())
        try:
            os.kill(pid, 0)
            lives = True
        except ProcessLookupError:
            lives = False
        check("a look that never returns is None in its time, and its process is gone",
              (answer, took < 5, lives), (None, True, False))
        check("...one that answers says yes or no, and a missing program no",
              (crawl.answers_within(["/usr/bin/true"], 5),
               crawl.answers_within(["/usr/bin/false"], 5),
               crawl.answers_within([str(t / "no such program")], 5)), (True, False, False))

        host = _SimboxHost(t / "mount")
        looks = []

        def hung(argv, seconds):
            looks.append(argv)
            return crawl.answers_within(never, 0.2)
        clock = [0.0]
        sim = _simbox(host, clock, look=hung)
        try:
            sim.reach(t / "mount")
            gone = None
        except crawl.HostGone as e:
            gone = str(e)
        check("a mount that does not answer is looked at again, then gone, by name",
              (len(looks), looks[0], clock[0], gone is not None and f"the mount ({t / 'mount'})"
               in gone), (5, ["stat", str(t / "mount")], 30.0, True))
        try:
            crawl.simulator("simbox:p1", _simbox_env(t / "nowhere"),
                            control="/tmp/i32ssh-check/cm", run=host).container("jp.example.host")
            nowhere = None
        except crawl.Misconfigured as e:
            nowhere = "IOS32_SIMBOX_MOUNT" in str(e) and "is not there" in str(e)
        empty = _SimboxHost(t / "empty")
        import shutil as _shutil
        _shutil.rmtree(empty.here(empty.DATA))
        try:
            _simbox(empty).container("jp.example.host")
            unmounted = None
        except crawl.Misconfigured as e:
            unmounted = "mounted at IOS32_SIMBOX_MOUNT" in str(e)
        _a_bundle(t / "corpus/CrawlCheckOne.app", "com.example.crawlcheckone")
        code, said = _crawl_on(empty, [str(t / "corpus"), "--udid", "simbox:p1", "--out",
                                       str(t / "out-empty"), "--no-ocr"])
        check("at the start, a mount that is not there and a container not under it are "
              "the setting's: exit 2, saying which",
              (nowhere, unmounted, code, "mounted at IOS32_SIMBOX_MOUNT" in said),
              (True, True, 2, True))

        host = _SimboxHost(t / "batches")
        _a_bundle(t / "corpus/CrawlCheckTwo.app", "com.example.crawlchecktwo")
        data = host.here(host.DATA)

        def walk(env, args):
            (data / "Documents/crawl/crawl.jsonl").write_text(
                '{"event": "start"}\n{"event": "stopped"}\n')
        host.launched = walk
        asked = []

        def three_then_none(argv, seconds):
            asked.append(argv[-1])
            return crawl.answers_within(argv, seconds) if len(asked) <= 3 else None
        code, said = _crawl_on(host, [str(t / "corpus"), "--udid", "simbox:p1", "--out",
                                      str(t / "out"), "--no-ocr", "--no-keep-images",
                                      "--min-free-gb", "0", "--batch", "1",
                                      "--host-patience", "30"], look=three_then_none)
        results = t / "out/crawl/results.jsonl"
        rows = results.read_text().splitlines() if results.exists() else []
        check("looked at before each batch: the mount gone before the second stops the crawl, "
              "exit 5, the first app's result kept",
              (code, [_json_key(r) for r in rows], asked[:4],
               "the mount" in said and "did not answer" in said),
              (5, ["crawlcheckone"], [str(t / "batches"), str(data), str(data), str(data)], True))
    driver = read_source("tools/compat/crawl.py")
    body = driver[driver.index("def crawl_corpus(args) -> int:"):]
    check("...looked at before the disk's free space is asked, which is the batch's first call",
          body.index("        sim.reach(data)\n")
          < body.index("free = shutil.disk_usage(data).free"),
          True)


@tier("mac")
def check_an_app_too_large_for_the_disk_is_passed_over() -> None:
    """One app the disk has no room for does not end the crawl: the apps after it still run.

    It ended there, so a set whose next app was a large one gave nothing at all while the disk was short.
    """
    print("\nan app too large for the disk is passed over")
    from unittest import mock

    from tools.compat import crawl
    with tempfile.TemporaryDirectory() as d:
        t = Path(d)
        for name in ("One", "Two", "Three"):
            _a_bundle(t / f"corpus/CrawlCheck{name}.app", f"com.example.crawlcheck{name.lower()}")
        (t / "corpus/CrawlCheckThree.app/Data/film.dat").write_bytes(bytes(1 << 20))
        host = _SimboxHost(t / "room")
        data = host.here(host.DATA)

        def walk(env, args):
            (data / "Documents/crawl/crawl.jsonl").write_text('{"event": "start"}\n{"event": "stopped"}\n')
        host.launched = walk

        def crawled(free: int) -> tuple[int, list[str], bool]:
            with mock.patch.object(crawl.shutil, "disk_usage", return_value=mock.Mock(free=free)):
                code, said = _crawl_on(host, [str(t / "corpus"), "--udid", "simbox:p1", "--out", str(t / "out"),
                                              "--no-ocr", "--no-keep-images", "--resume",
                                              "--min-free-gb", "1", "--batch", "1"])
            results = t / "out/crawl/results.jsonl"
            return code, [_json_key(r) for r in results.read_text().splitlines()], "1 of 3 batches passed over" in said
        check("the others have their results, and exit 3 says that one is left",
              crawled((1 << 30) + (1 << 19)), (3, ["crawlcheckone", "crawlchecktwo"], True))
        check("...which --resume runs once there is room",
              crawled(2 << 30), (0, ["crawlcheckone", "crawlchecktwo", "crawlcheckthree"], False))


@tier("mac")
def check_a_bundle_goes_to_a_simbox_in_one_stream_and_is_removed_by_one_rm() -> None:
    """A simbox's bundles are made here and sent whole; removed by rm on the host.

    Through the mount every file is a round trip: an app of some hundreds of
    files took over a minute to stage, where a tar stream over ssh took a few. So the bundle is
    made in a temporary directory here (extract or ditto, and the migration's
    removal of an image it carries) and streamed into tar on the host; the
    Mac's tar writes nothing of the Mac's own, or the host's would write a ._
    file per extended attribute into the bundle. A bundle or its images is
    removed by one rm -rf on the host (with chmod -R u+rwX and again for a
    directory a guest made unreadable), and only a path the crawl stages is
    taken: under the volume's x86sim/var, ending in Documents/apps/NAME.app or
    Documents/images/NAME_app, with no empty, . or .. part.
    """
    print("\na bundle goes to a simbox in one stream and is removed by one rm")
    from tools.compat import corpus, crawl
    with tempfile.TemporaryDirectory() as d:
        t = Path(d)
        host = _SimboxHost(t / "mount")
        packs = []

        def popen(argv, **kw):
            packs.append((list(argv), kw.get("env", {}).get("COPYFILE_DISABLE")))
            return subprocess.Popen(argv, **kw)
        sim = _simbox(host, popen=popen)
        _a_bundle(t / "corpus/CrawlCheck.app", "com.example.crawlcheck")
        subprocess.run(["xattr", "-w", "com.example.note", "kept here",
                        str(t / "corpus/CrawlCheck.app/Info.plist")], capture_output=True)
        app = corpus.discover([t / "corpus"])[0]
        data = host.here(host.DATA)
        try:
            staged = crawl.stage(app, data, t / "images", -1, sim=sim)
            on_host = f"{host.VOLUME}/{host.DATA[len('/data/'):]}/Documents"
            sent = [w for w in host.words if w[0] == "tar"]
            check("the bundle is one tar stream into tar on the host, in Documents/apps",
                  sent, [["tar", "-C", f"{on_host}/apps", "-xf", "-"]])
            pack, quiet = packs[0]
            where = pack[pack.index("-C") + 1] if "-C" in pack[:-1] else ""
            check("...packed by the Mac's tar with nothing of the Mac's own, from a directory "
                  "removed after",
                  ([w for w in pack if w != where], quiet, Path(where).exists()),
                  (["tar", "--no-mac-metadata", "--no-xattrs", "--no-acls", "--no-fflags",
                    "-C", "-cf", "-", "CrawlCheck.app"], "1", False))
            check("...and arrives whole, its link a link, without an image of its own and "
                  "without a ._ file",
                  (staged, sorted(str(p.relative_to(staged)) for p in staged.rglob("*")),
                   (staged / "Data/level 1 (easy).dat").read_bytes() == b"x" * 300,
                   os.readlink(staged / "Data/latest.dat")),
                  (data / "Documents/apps/CrawlCheck.app",
                   ["Data", "Data/latest.dat", "Data/level 1 (easy).dat", "Game", "Info.plist"],
                   True, "level 1 (easy).dat"))
            (staged / "Saves/deeper").mkdir(parents=True)
            (staged / "Saves/deeper/slot1.sav").write_bytes(b"x")
            os.chmod(staged / "Saves/deeper", 0)
            os.chmod(staged / "Saves", 0)
            (data / "Documents/images/CrawlCheck_app").mkdir(parents=True)
            host.words.clear()
            sim.remove_tree(staged)
            sim.remove_images(data / "Documents/images/CrawlCheck_app")
            check("a bundle a guest made unreadable is removed by rm, chmod -R u+rwX and rm",
                  (host.words, staged.exists(),
                   (data / "Documents/images/CrawlCheck_app").exists()),
                  ([["rm", "-rf", "--", f"{on_host}/apps/CrawlCheck.app"],
                    ["chmod", "-R", "u+rwX", "--", f"{on_host}/apps/CrawlCheck.app"],
                    ["rm", "-rf", "--", f"{on_host}/apps/CrawlCheck.app"],
                    ["rm", "-rf", "--", f"{on_host}/images/CrawlCheck_app"]], False, False))
        finally:
            _open_up(t)
        root = f"{host.VOLUME}/x86sim/var/device-a64-p1/data/Containers/Data/Application/0A1B"
        refused = {
            "a bundle with no name": f"{root}/Documents/apps/.app",
            "images with no name": f"{root}/Documents/images/_app",
            "a .. part": f"{root}/Documents/apps/../../../../../../../../etc/Documents/apps/X.app",
            "a . part": f"{root}/./Documents/apps/X.app",
            "a trailing slash": f"{root}/Documents/apps/X.app/",
            "a doubled slash": f"{root}//Documents/apps/X.app",
            "outside the volume": "/home/someone/x86sim/var/d/Documents/apps/X.app",
            "a volume's sibling": f"{host.VOLUME}2/x86sim/var/d/Documents/apps/X.app",
            "the volume outside x86sim/var": f"{host.VOLUME}/home/Documents/apps/X.app",
            "a relative path": "x86sim/var/d/Documents/apps/X.app",
            "the container itself": root,
            "another directory of it": f"{root}/Documents/data/com.example.crawlcheck",
            "a file in a bundle": f"{root}/Documents/apps/X.app/Info.plist",
        }
        check("the rm on the host refuses anything but a staged bundle or its images",
              {k: sim.refusal(v) is not None for k, v in refused.items()},
              {k: True for k in refused})
        check("...and takes those",
              (sim.refusal(f"{root}/Documents/apps/X.app"),
               sim.refusal(f"{root}/Documents/images/X_app")), (None, None))
        import contextlib
        import io
        said = io.StringIO()
        before = len(host.calls)
        with contextlib.redirect_stdout(said):
            sim.remove_tree(t / "mount/x86sim/var/d/Documents/apps/../../../../../X.app")
            sim.remove_tree(Path("/etc/X.app"))
            sim.remove_tree(t / "mount/x86sim/var/d/Documents/apps/.app")
            sim.remove_images(t / "mount/x86sim/var/d/Documents/data/X_app")
        check("...running nothing for a path it refuses, and saying so",
              (len(host.calls) - before, said.getvalue().count("refused to remove")), (0, 4))
        check("...a path not under the mount among them",
              "not under the mount" in said.getvalue(), True)
    driver = read_source("tools/compat/crawl.py")
    check("staging, the leftovers, a damaged archive's half and a batch's end go through it",
          ("staged[a.key] = stage(a, data, images, revision, damaged=names, sim=sim)" in driver,
           "unstage_leftovers(data, sim)" in driver,
           "sim.remove_images(image_dir(data, a.dirname()))" in driver,
           "sim.remove_images(image_dir(data, path.name))" in driver,
           "    sim.remove_images(held)\n" in driver), (True,) * 5)


@tier("mac")
def check_a_walk_directory_the_mount_cannot_empty_is_removed_on_the_host() -> None:
    """What the mount leaves in Documents/crawl is removed by rm on the host.

    Before each app the crawl removed the walk's directory with
    shutil.rmtree(ignore_errors=True) and made it again with mkdir. Through a
    simbox's sshfs mount, libfuse renames a file it believes is still open to
    .fuse_hidden* rather than unlinking it (unless mounted with hard_remove),
    and over FUSE-T's NFS the release of the ack this Mac wrote can come after
    the unlink: the directory kept that one file, the rmtree said nothing,
    mkdir raised FileExistsError, and a crawl of 20 apps stopped after 11 with
    a traceback. The directory is now removed by the simulator: a Mac's in
    place as before, a simbox's through the mount and then, for what the
    mount left, by the guarded rm on the host, which is said; and the app runs.
    """
    print("\na walk directory the mount cannot empty is removed on the host")
    import contextlib
    import io
    import json
    from tools.compat import crawl
    with tempfile.TemporaryDirectory() as d:
        t = Path(d)
        host = _SimboxHost(t / "mount")
        sim = _simbox(host)
        walk = host.here(host.DATA) / "Documents/crawl"
        walk.mkdir()
        (walk / "crawl.jsonl").write_text('{"event": "start"}\n')
        (walk / "ack").write_text("3 00ff00ff00ff00ff 8x8\ntext\t10.0\t20.0\tStart\n")
        on_host = f"{host.VOLUME}/{host.DATA[len('/data/'):]}/Documents/crawl"
        said = io.StringIO()
        with _a_mount_that_keeps(walk, [1]), contextlib.redirect_stdout(said):
            sim.remove_crawl(walk)
        check("a walk directory the mount kept a .fuse_hidden file in is removed by one rm on "
              "the host, saying what was left",
              (host.words, walk.exists(),
               f"was not emptied through the mount (it holds {_KEPT}); removing it on the host"
               in said.getvalue()),
              ([["rm", "-rf", "--", on_host]], False, True))
        walk.mkdir(exist_ok=True)
        (walk / "ack").write_text("1\n")
        host.words.clear()
        with contextlib.redirect_stdout(said):
            sim.remove_crawl(walk)
            sim.remove_crawl(walk)
        check("...and one the mount empties, or that is not there, asks nothing of the host",
              (host.words, walk.exists()), ([], False))

    calls: list[list[str]] = []

    def run(argv, **kw):
        calls.append(list(argv))
        return subprocess.CompletedProcess(argv, 0, "", "")
    mac = crawl.simulator("U", {}, run=run)
    with tempfile.TemporaryDirectory() as d:
        walk = Path(d) / "Documents/crawl"
        (walk / "deeper").mkdir(parents=True)
        (walk / "deeper/ack").write_text("1\n")
        (walk / "crawl.jsonl").write_text("{}\n")
        mac.remove_crawl(walk)
        check("a Mac's walk directory is removed in place, with no command run",
              (walk.exists(), calls), (False, []))

    with tempfile.TemporaryDirectory() as d:
        t = Path(d)
        host = _SimboxHost(t / "mount")
        _a_bundle(t / "corpus/CrawlCheckOne.app", "com.example.crawlcheckone")
        _a_bundle(t / "corpus/CrawlCheckTwo.app", "com.example.crawlchecktwo")
        walk = host.here(host.DATA) / "Documents/crawl"
        found: list[list[str]] = []

        def walked(env, args):
            # What the walk found in its directory, then its lines and the ack
            # this side writes through the mount.
            found.append(sorted(p.name for p in walk.iterdir()))
            (walk / "crawl.jsonl").write_text('{"event": "start"}\n{"event": "stopped"}\n')
            (walk / "ack").write_text("1 00ff00ff00ff00ff 8x8\ntext\t10.0\t20.0\tStart\n")
        host.launched = walked
        argv = [str(t / "corpus"), "--udid", "simbox:p1", "--out", str(t / "out"), "--no-ocr",
                "--no-keep-images", "--min-free-gb", "0"]
        on_host = f"{host.VOLUME}/{host.DATA[len('/data/'):]}/Documents/crawl"
        try:
            with _a_mount_that_keeps(walk, [1]):
                code, said = _crawl_or_its_exception(host, argv)
            results = t / "out/crawl/results.jsonl"
            rows = [json.loads(line) for line in results.read_text().splitlines()] \
                if results.exists() else []
            check("the second app, whose directory the mount kept the first's ack in, runs: "
                  "exit 0, both walked, each from an empty directory",
                  (code, [(r["key"], r["end"]) for r in rows], found),
                  (0, [("crawlcheckone", "stopped"), ("crawlchecktwo", "stopped")], [[], []]))
            check("...the kept file removed by one rm on the host, said",
                  (host.words.count(["rm", "-rf", "--", on_host]),
                   f"(it holds {_KEPT}); removing it on the host" in said), (1, True))
        finally:
            _open_up(t)
    driver = read_source("tools/compat/crawl.py")
    one = driver[driver.index("def run_one(app: App, args, data: Path"):]
    one = one[:one.index("    try:\n")]
    check("run_one asks the simulator for the directory and removes nothing itself",
          ("in_the_way = fresh_walk_directory(args.sim, crawl)" in one, "rmtree" in one,
           "    sim.remove_crawl(crawl)\n" in driver),
          (True, False, True))


@tier("mac")
def check_a_walk_directory_that_cannot_be_emptied_is_the_apps_result() -> None:
    """A walk directory that stays is that app's recorded result, and the crawl goes on.

    The last app's ack kept by the mount and an rm on the host that cannot
    remove it either: the app is not launched -- its lines would be read
    among the last app's -- and gets a row like an archive that will not
    unpack, not-launched/crawl-directory-not-emptied with what the directory
    holds, while its saved data is left where it was. The next app, whose
    directory empties by then, runs. A Mac's simulator, whose rmtree can
    leave a directory a guest made unreadable, answers the same.
    """
    print("\na walk directory that cannot be emptied is the app's result")
    import argparse
    import contextlib
    import io
    import json
    from tools.compat import crawl
    from tools.compat.corpus import App
    with tempfile.TemporaryDirectory() as d:
        t = Path(d)
        host = _SimboxHost(t / "mount")
        _a_bundle(t / "corpus/CrawlCheckOne.app", "com.example.crawlcheckone")
        _a_bundle(t / "corpus/CrawlCheckTwo.app", "com.example.crawlchecktwo")
        data = host.here(host.DATA)
        saved = data / "Documents/data/com.example.crawlcheckone"
        saved.mkdir(parents=True)
        (saved / "slot.sav").write_text("a person's")
        walk = data / "Documents/crawl"
        walk.mkdir()
        (walk / _KEPT).write_text("text\t10.0\t20.0\tStart\n" * 14)
        # The host's rm and chmod cannot remove it either, until the next
        # app is launched.
        host.host_codes = {"rm": 1, "chmod": 1}
        found: list[list[str]] = []

        def walked(env, args):
            host.host_codes = {}
            found.append(sorted(p.name for p in walk.iterdir()))
            (walk / "crawl.jsonl").write_text('{"event": "start"}\n{"event": "stopped"}\n')
        host.launched = walked
        argv = [str(t / "corpus"), "--udid", "simbox:p1", "--out", str(t / "out"), "--no-ocr",
                "--no-keep-images", "--min-free-gb", "0"]
        on_host = f"{host.VOLUME}/{host.DATA[len('/data/'):]}/Documents/crawl"
        try:
            with _a_mount_that_keeps(walk, [1]):
                code, said = _crawl_or_its_exception(host, argv)
            results = t / "out/crawl/results.jsonl"
            rows = [json.loads(line) for line in results.read_text().splitlines()] \
                if results.exists() else []
            check("the first app's directory could not be emptied: its row says so, and the "
                  "next app runs to its result from an empty one, exit 0",
                  (code, [(r["key"], r["end"], r["reason"]) for r in rows], found),
                  (0, [("crawlcheckone", "not-launched", "crawl-directory-not-emptied"),
                       ("crawlchecktwo", "stopped", "")], [[]]))
            first = rows[0] if rows else {}
            check("...the row names what the directory holds, and its source and directory",
                  (f"could not be emptied (FileExistsError: File exists); it holds {_KEPT}"
                   in (first.get("message") or [""])[0],
                   first.get("source") == os.path.realpath(t / "corpus/CrawlCheckOne.app"),
                   first.get("dir") == str(t / "out/crawl/crawlcheckone"),
                   first.get("presses"), first.get("screens"), "wall" in first),
                  (True, True, True, 0, 0, True))
            check("...said as the app's line, after the host was asked (rm, chmod -R, rm)",
                  ("crawlcheckone: not run -- " in said,
                   "crawlcheckone: not-launched/crawl-directory-not-emptied 0 presses" in said,
                   [w for w in host.words if w[-1] == on_host][:3]),
                  (True, True, [["rm", "-rf", "--", on_host],
                                ["chmod", "-R", "u+rwX", "--", on_host],
                                ["rm", "-rf", "--", on_host]]))
            check("...the app's saved data left where it was, nothing shelved or running",
                  ((saved / "slot.sav").read_text(), (data / crawl.SHELF).exists(),
                   (data / crawl.RUNNING).exists()), ("a person's", False, False))
        finally:
            _open_up(t)

    calls: list[list[str]] = []

    def run(argv, **kw):
        calls.append(list(argv))
        return subprocess.CompletedProcess(argv, 0, "", "")
    args = argparse.Namespace(sim=crawl.simulator("U", {}, run=run), host="jp.example.host",
                              keep_data=False)
    app = App(key="crawlcheck", path="/c/CrawlCheck.app", source="/c/CrawlCheck.app",
              identifier="com.example.crawlcheck", name="CrawlCheck", version="1",
              executable="Game")
    said = io.StringIO()
    with tempfile.TemporaryDirectory() as d:
        t = Path(d)
        walk = t / "data/Documents/crawl"
        (walk / "unread").mkdir(parents=True)
        (walk / "unread/ack").write_text("1\n")
        os.chmod(walk / "unread", 0)
        try:
            try:
                with contextlib.redirect_stdout(said):
                    row = crawl.run_one(app, args, t / "data", t / "out", "steps=1")
            except Exception as e:  # noqa: BLE001 -- the old crawl's traceback
                row = {"end": f"{type(e).__name__}: {e}"}
        finally:
            _open_up(t)
    check("a Mac's directory that stays is the app's row too, said, only the launcher's "
          "terminate run",
          (row.get("end"), row.get("reason"), "it holds unread" in (row.get("message") or [""])[0],
           "crawlcheck: not run -- " in said.getvalue(), calls),
          ("not-launched", "crawl-directory-not-emptied", True, True,
           [["xcrun", "simctl", "terminate", "U", "jp.example.host"]]))


@tier("anywhere")
def check_the_host_rm_takes_a_containers_walk_directory_and_nothing_near_it() -> None:
    """The rm on the host takes a container's Documents/crawl, and no path near it.

    The guarded rm -rf on the host took a staged bundle and its images; it now
    takes the walk's directory too, for what the mount could not remove, and
    only as a container's: VOLUME/x86sim/var/DEVICE/data/Containers/Data/
    Application/UUID/Documents/crawl, with no empty, . or .. part. A guest's
    own Documents/crawl among its saved data or in its bundle, a file in the
    directory, another container kind, a name like it, and a path one part
    longer or shorter are refused and nothing is run; the shapes it refused
    before stay refused (check_a_bundle_goes_to_a_simbox_in_one_stream_and_
    is_removed_by_one_rm).
    """
    print("\nthe host rm takes a container's walk directory and nothing near it")
    import contextlib
    import io
    with tempfile.TemporaryDirectory() as d:
        t = Path(d)
        host = _SimboxHost(t / "mount")
        sim = _simbox(host)
        v = host.VOLUME
        root = f"{v}/x86sim/var/device-a64-p1/data/Containers/Data/Application/0A1B2C3D"
        check("a container's Documents/crawl is taken, on any device and in any container",
              (sim.refusal(f"{root}/Documents/crawl"),
               sim.refusal(f"{v}/x86sim/var/device-x-p2/data/Containers/Data/Application/"
                           f"FFFF-0000/Documents/crawl")), (None, None))
        app = "data/Containers/Data/Application"
        near = {
            "with a trailing slash": f"{root}/Documents/crawl/",
            "a doubled slash": f"{root}/Documents//crawl",
            "a . part": f"{root}/Documents/./crawl",
            "a .. part": f"{root}/Documents/../Documents/crawl",
            "a .. for the container": f"{v}/x86sim/var/device-a64-p1/{app}/../Documents/crawl",
            "a file in it": f"{root}/Documents/crawl/ack",
            "a kept file in it": f"{root}/Documents/crawl/{_KEPT}",
            "the container's Documents": f"{root}/Documents",
            "crawl beside Documents": f"{root}/crawl",
            "another case": f"{root}/Documents/Crawl",
            "a longer name": f"{root}/Documents/crawls",
            "a guest's own, in its saved data":
                f"{root}/Documents/data/com.example.crawlcheck/Documents/crawl",
            "a guest's own, in its bundle": f"{root}/Documents/apps/X.app/Documents/crawl",
            "a container with no UUID": f"{v}/x86sim/var/device-a64-p1/{app}/Documents/crawl",
            "no device": f"{v}/x86sim/var/{app}/0A1B/Documents/crawl",
            "a device two parts deep": f"{v}/x86sim/var/a/b/{app}/0A1B/Documents/crawl",
            "an app group's container":
                f"{v}/x86sim/var/device-a64-p1/data/Containers/Shared/AppGroup/0A1B/Documents/crawl",
            "a bundle container":
                f"{v}/x86sim/var/device-a64-p1/data/Containers/Bundle/Application/0A1B/"
                f"Documents/crawl",
            "directly under x86sim/var": f"{v}/x86sim/var/Documents/crawl",
            "the volume outside x86sim/var": f"{v}/home/d/{app}/0A1B/Documents/crawl",
            "a volume's sibling": f"{v}2/x86sim/var/d/{app}/0A1B/Documents/crawl",
            "outside the volume": f"/home/someone/x86sim/var/d/{app}/0A1B/Documents/crawl",
            "a relative path": f"x86sim/var/d/{app}/0A1B/Documents/crawl",
        }
        check("...and none of the paths near it",
              {k: sim.refusal(p) is not None for k, p in near.items()},
              {k: True for k in near})
        check("...while a staged bundle and its images are still taken",
              (sim.refusal(f"{root}/Documents/apps/X.app"),
               sim.refusal(f"{root}/Documents/images/X_app")), (None, None))
        mounted = host.here(host.DATA)
        walk = mounted / "Documents/crawl"
        (walk / "deeper").mkdir(parents=True)
        (walk / "deeper/ack").write_text("1\n")
        guests = mounted / "Documents/data/com.example.crawlcheck/Documents/crawl"
        guests.mkdir(parents=True)
        (guests / "save.dat").write_text("a guest's")
        said = io.StringIO()
        with contextlib.redirect_stdout(said):
            took = sim.remove_on_host(walk)
            words = list(host.words)
            refused = (sim.remove_on_host(guests), sim.remove_on_host(walk / "deeper"),
                       sim.remove_on_host(mounted / "Documents/Crawl"))
        check("the walk's directory is removed by one rm; a guest's of the same name, one "
              "inside it, and another case run nothing, saying so",
              (took, walk.exists(), words,
               refused, len(host.words), said.getvalue().count("refused to remove"),
               (guests / "save.dat").exists()),
              (True, False, [["rm", "-rf", "--",
                              f"{host.VOLUME}/{host.DATA[len('/data/'):]}/Documents/crawl"]],
               (False, False, False), 1, 3, True))


def _hash_apart(bits: int) -> str:
    """A picture's hash that many bits from the one of all zeros."""
    return f"{(1 << bits) - 1:016x}"


def _shot(bits: int = 0, spread: float = 40.0, content=(0, 0, 320, 480), screen=(402, 874)) -> dict:
    return {"event": "shot", "content": list(content), "screen": list(screen),
            "picture": {"hash": _hash_apart(bits), "spread": spread}}


def _pressed(key: str = "a", via: str = "touch") -> dict:
    return {"event": "press", "key": key, "via": via}


def _screen(key: str = "a") -> dict:
    return {"event": "state", "key": key}


@tier("anywhere")
def check_a_walk_is_judged_by_its_pictures_and_its_presses() -> None:
    """How far an app got is a stage from 0 to 4, and not how many screens it had.

    A guest that animates counts screen after screen with nobody pressing, and
    one that draws a single colour has view trees that differ, so the number
    of screens put both above a guest that works and waits. A stage asks
    whether a picture was drawn, whether anything came of a press, and how
    many pictures were unlike every one before.
    """
    print("\na walk is judged by its pictures and its presses")
    from tools.compat import stages

    def stage(events: list[dict], **row) -> tuple[int, int, int]:
        m = stages.measure({"end": "stopped", "reason": "exhausted", "signals": {}, **row}, events)
        return m["stage"], m["looks"], m["answered"]
    many = [_shot(0), _pressed(), _shot(16), _pressed(), _shot(32), _pressed(), _shot(48)]
    check("an app that did not launch, hung at its launch, or left no picture is at 0",
          [stage(many, reason="did-not-launch")[0], stage(many, end="hung-at-launch")[0],
           stage([_screen(), {"event": "shot", "picture": {"hash": None, "spread": None}}])[0]],
          [0, 0, 0])
    check("one colour in every picture is 1, however many screens and presses there were",
          stage([_shot(0, 2.9), _pressed("a"), _screen("b"), _shot(40, 0.0), _pressed("b"),
                 _screen("c")]), (1, 0, 2))
    check("a picture that changes by itself is no answer to a press: 2",
          (stage([_screen("a"), _shot(0), _screen("b"), _shot(16), _screen("c"), _shot(32)]),
           stage([_shot(0), _pressed("a"), _screen("a"), _shot(10)]),
           stage([_shot(0), _pressed("a", "unpressable"), _screen("b"), _shot(32)])),
          ((2, 3, 0), (2, 1, 0), (2, 2, 0)))
    check("another screen, or a picture more than ten bits apart, answers one: 3",
          (stage([_shot(0), _pressed("a"), _screen("b"), _shot(0)]),
           stage([_shot(0), _pressed("a"), _screen("a"), _shot(11)])), ((3, 1, 1), (3, 2, 1)))
    check("...and with four looks it is 4, a look seen before not counted again",
          (stage(many), stage(many[:5] + [_pressed(), _shot(0)])), ((4, 4, 3), (3, 3, 3)))


@tier("anywhere")
def check_a_walks_defects_are_listed_beside_its_stage() -> None:
    """An app that got far and then died is at its stage, with its death beside it.

    A defect is what the runtime or the driver saw go wrong: a death, a hang,
    what the runtime does not implement. What the guest draws having the
    shape of no device's screen is listed with them, as a hint; the host's own
    screen, a landscape guest and a square one are no such shape.
    """
    print("\na walk's defects are listed beside its stage")
    from tools.compat import stages

    def defects(end: str = "stopped", events=None, **signals) -> list[str]:
        return stages.measure({"end": end, "reason": "", "signals": signals},
                              events or [_shot()])["defects"]
    check("a process that went and a guest said to have died",
          (defects("process-gone"), defects(died={"count": 1, "distinct": ["x died: y"]})),
          (["died"], ["died"]))
    away = "the main thread has not returned to its run loop for {} s"
    check("a main thread away for 30 s, by the row's longest or its lines, and not for 29",
          (defects(stall={"longest": 30}), defects(stall={"distinct": [away.format(31)]}),
           defects(stall={"longest": 29, "distinct": [away.format(29)]})),
          (["hung"], ["hung"], []))
    check("...a walk that stopped making progress, ran out of time, or never began",
          [defects(e) for e in ("no-progress", "timeout", "hung-at-launch")], [["hung"]] * 3)
    gaps = ("unimplemented", "no_bridge", "not_lowered", "unrecognized", "uncaught")
    check("each of the runtime's gaps, and none of its context",
          (defects(**{g: {"count": 1, "distinct": ["x"]} for g in gaps}),
           defects(network={}, failed={}, url_refused={}, gl_error={})), (list(gaps), []))

    def aspect(*boxes: tuple[int, int], screen=(402, 874)) -> float | None:
        return stages.measure({}, [_shot(content=(0, 0, *b), screen=screen) for b in boxes])["aspect"]
    check("the screens of the devices, on either side, the host's own and a square fit",
          [aspect(b) for b in ((320, 480), (480, 320), (768, 1024), (1024, 768), (320, 568),
                               (568, 320), (402, 874), (480, 480))], [None] * 8)
    check("...a strip does not, nor a screen of another host, by most of the pictures",
          (aspect((480, 120)), aspect((320, 480), (480, 120), (480, 120)),
           aspect((480, 120), (320, 480), (320, 480)), aspect((402, 874), screen=(1024, 768))),
          (4.0, 4.0, None, 2.17))
    check("...and it is listed last", defects("process-gone", [_shot(content=(0, 0, 480, 120))]),
          ["died", "odd-aspect"])


def _net_log(*said: str) -> str:
    return "".join(f"2026-01-01 00:00:00.000 Purple Emu[1:2] ios32: net: {s}\n" for s in said)


@tier("anywhere")
def check_an_app_whose_server_is_gone_is_no_fault() -> None:
    """An app that stopped because its server is gone is set apart, with the reason.

    Such an app does on a phone today what it does here. What says so is a
    request that failed: a name that does not resolve, no connection, a
    certificate, a status of 400 and over. That the app used the network says
    nothing, nor does an error that is no server's, nor a failure of the
    services beside the app -- advertising, statistics, score boards -- which
    many apps ask and do not wait for. An app with a defect,
    or one that got everywhere, is not one of these whatever its server did.
    """
    print("\nan app whose server is gone is no fault")
    from tools.compat import crawl, stages
    from tools.compat.corpus import App
    gone = "failed -- NSURLErrorDomain -1003: no such host (http://game.example.com/start?udid=1234)"

    def said(*lines: str) -> list[str]:
        return stages.server_failures(_net_log(*lines))
    check("a name that does not resolve, with its address and not its query",
          said("POST http://game.example.com/start?udid=1234 as Game/1.0", gone),
          ["host not found (-1003): http://game.example.com/start"])
    check("no connection, a certificate, and a status of 400 and over, two at the most",
          (said("failed -- NSURLErrorDomain -1004: no (https://game.example.com/a)",
                "failed -- NSURLErrorDomain -1202: untrusted (https://game.example.com/b)"),
           said("404 http://game.example.com/a", "404 http://game.example.com/b",
                "503 http://news.example.com/", gone)),
          (["cannot connect (-1004): https://game.example.com/a",
            "certificate not trusted (-1202): https://game.example.com/b"],
           ["HTTP 404: http://game.example.com/a", "HTTP 503: http://news.example.com/"]))
    check("a request, an answer and its bytes are no failure",
          said("GET http://game.example.com/a as Game/1.0", "200 http://game.example.com/a",
               "404 bytes to the guest", "finished"), [])
    check("...nor is an error with no server behind it: a request cancelled, not an address, "
          "this host offline, the store, files, or the bridge giving no stream",
          said("failed -- NSURLErrorDomain -999: cancelled (http://game.example.com/a)",
               "failed -- NSURLErrorDomain -1002: unsupported ()",
               "failed -- NSURLErrorDomain -1009: offline (http://game.example.com/a)",
               "GKErrorDomain 2: no description", "NSCocoaErrorDomain 260: no description",
               "ASIHTTPRequestErrorDomain 6: Unable to create read stream"), [])
    check("...nor a service beside the app, this device, or a name no server ever had",
          said("failed -- NSURLErrorDomain -1003: no (http://data.flurry.com/aap.do)",
               "failed -- NSURLErrorDomain -1003: no (http://stats.example.com/x)",
               "failed -- NSURLErrorDomain -1001: no (http://game.example.com/api/tracking/x)",
               "failed -- NSURLErrorDomain -1003: no (http://ebub.gmvssz.cpm/aap.do)",
               "failed -- NSURLErrorDomain -1004: no (http://localhost:8080/)",
               "failed -- NSURLErrorDomain -1004: no (http://127.0.0.1/)"), [])
    check("an error that names no address is about the last one named",
          (said("GET http://data.flurry.com/aap.do as Game/1.0", "NSURLErrorDomain -1003: no"),
           said("GET http://game.example.com/a as Game/1.0", "NSURLErrorDomain -1003: no")),
          ([], ["host not found (-1003): http://game.example.com/a"]))
    check("...but for a library's whose requests are not logged",
          said("GET http://data.flurry.com/aap.do as Game/1.0",
               "ASIHTTPRequestErrorDomain 1: A connection failure occurred"),
          ["cannot connect (1 of ASIHTTPRequestErrorDomain)"])

    app = App(key="game", path="/c/Game.app", source="/c/Game.app", identifier="com.example.game",
              name="Game", version="1", executable="Game")
    still = [_shot(), _pressed(), _shot()]
    far = [_shot(0), _pressed(), _shot(16), _pressed(), _shot(32), _shot(48)]

    def row(events: list[dict], log: str, end: str = "stopped") -> tuple:
        with tempfile.TemporaryDirectory() as d:
            v = crawl.verdict(app, end, events, log, Path(d))
        return (v.get("stage"), v.get("looks"), v.get("answered"), v.get("defects"),
                v.get("held_by_server"))
    held = ["host not found (-1003): http://game.example.com/start"]
    check("the crawl's row has the stage, the looks, the answers, the defects and the server",
          (row(still, _net_log(gone)), row(still, _net_log("200 http://game.example.com/a"))),
          ((2, 1, 0, [], held), (2, 1, 0, [], [])))
    check("...no server for an app that got everywhere, that died, or that met a gap",
          (row(far, _net_log(gone)), row(still, _net_log(gone), "process-gone"),
           row(still, _net_log(gone) + "ios32: unimplemented import _nothing\n")),
          ((4, 4, 2, [], []), (2, 1, 0, ["died"], []), (2, 1, 0, ["unimplemented"], [])))
    check("...and one whose view has an odd shape, which is only a hint, still held by its server",
          row([_shot(content=(0, 0, 480, 120))], _net_log(gone)), (2, 1, 0, ["odd-aspect"], held))


@tier("anywhere")
def check_the_report_counts_stages_and_sets_servers_apart() -> None:
    """triage.md counts the apps at each stage, lists each defect's, and sets
    apart those a server that is gone holds, with the requests that say so.

    Results from before the crawl judged its apps are read as well: a row
    without a stage is judged from the walk's crawl.jsonl and the log beside
    it, gzipped or not, or from the failures the row kept when the log is gone.
    """
    print("\nthe report counts stages and sets servers apart")
    import contextlib
    import gzip
    import io
    import json
    from tools.compat import report
    gone = "NSURLErrorDomain -1003: no such host (http://game.example.com/start?udid=1234)"
    still = [_shot(), _pressed(), _shot()]
    far = [_shot(0), _pressed(), _shot(16), _pressed(), _shot(32), _shot(48)]
    with tempfile.TemporaryDirectory() as d:
        out = Path(d)
        rows = []

        def app(key: str, events: list[dict] | None, log: str = "", **row) -> None:
            rows.append({"key": key, "name": key, "end": "stopped", "reason": "exhausted",
                         "message": ["", ""], "presses": 2, "screens": 9, "signals": {}, **row})
            if events is not None:
                (out / "crawl" / key).mkdir(parents=True)
                (out / "crawl" / key / "crawl.jsonl").write_text(
                    "".join(json.dumps(e) + "\n" for e in events) + '{"event": "sh')
            if log:
                with gzip.open(out / "crawl" / key / "ios32.log.gz", "wt") as f:
                    f.write(log)
        app("still", still)
        app("held", still, _net_log("failed -- " + gone))
        app("log-gone", still, signals={"network": {"count": 1, "distinct": [gone]}})
        app("works", far)
        app("died-twice-over", far, end="process-gone",
            signals={"uncaught": {"count": 1, "distinct": ["uncaught NSException"]}})
        app("strip", [_shot(content=(0, 0, 480, 120))])
        app("unpacked-badly", None, reason="damaged-archive")
        # As the crawl writes one now, which is taken as it says.
        app("judged", None, stage=1, looks=0, answered=0, defects=[], aspect=None,
            held_by_server=["HTTP 404: http://game.example.com/"])
        (out / "crawl/results.jsonl").write_text("".join(json.dumps(r) + "\n" for r in rows))
        with contextlib.redirect_stdout(io.StringIO()):
            code = report.main(["--out", d, "--no-sheets"])
        triage = json.loads((out / "report/triage.json").read_text())
        text = (out / "report/triage.md").read_text()
    check("each app is in the first category that fits it",
          (code, {c: [r["key"] for r in apps] for c, apps in triage.items() if apps}),
          (0, {"died": ["died-twice-over"], "stage 2": ["still", "strip"],
               "server": ["held", "judged", "log-gone"], "stage 4": ["works"],
               "not measured": ["unpacked-badly"]}))
    check("the apps at each stage, with a defect, held by a server, and neither",
          re.findall(r"^\| (?:\d )?\| .*", text[:text.index("| defect |")], re.M),
          ["| 0 | did not start | 0 | 0 | 0 | 0 |", "| 1 | one colour | 1 | 0 | 1 | 0 |",
           "| 2 | answers no press | 4 | 0 | 2 | 2 |", "| 3 | under four looks | 0 | 0 | 0 | 0 |",
           "| 4 | four looks or more | 2 | 1 | 0 | 1 |", "| | not measured | 1 | | | |"])
    check("the apps with each defect, one with two under both",
          ("| died | 1 |" in text, "| uncaught | 1 |" in text, "| odd-aspect | 1 |" in text,
           "## uncaught (1)\n\n- `died-twice-over` — under died\n" in text,
           "- **strip** `strip` — draws 4.0 to 1; under stage 2\n" in text), (True,) * 5)
    servers = text[text.index("## server (3)"):text.index("## stage 4")]
    check("the requests that say so are under each app a server holds",
          (servers.count("  - server: host not found (-1003): http://game.example.com/start\n"),
           servers.count("  - server: HTTP 404: http://game.example.com/\n")), (2, 1))


@tier("anywhere")
def check_a_blank_streak_waits_for_an_app_that_draws() -> None:
    """The rows of apps that drew one colour wait until another draws.

    A streak as long as the limit is the simulator's and its rows are dropped;
    one that ends sooner is written, before the app that ended it.
    """
    print("\na blank streak waits for an app that draws")
    import json
    from tools.compat import crawl
    with tempfile.TemporaryDirectory() as d:
        def results(limit: int, *at: int | None) -> tuple[list[bool], list[str], list[str]]:
            """What add() answered of apps a, b, ... at those stages, the keys
            written, and those still held."""
            path = Path(d) / "results.jsonl"
            path.write_text("")
            r = crawl.Results(path, limit)
            full = [r.add({"key": chr(ord("a") + i)} | ({} if s is None else {"stage": s}))
                    for i, s in enumerate(at)]
            return full, [json.loads(line)["key"] for line in path.read_text().splitlines()], r.drop()
        check("the limit reached: said at that app, and none of the streak written",
              results(3, 4, 1, 1, 1), ([False, False, False, True], ["a"], ["b", "c", "d"]))
        check("an app that draws ends the streak, whose rows are written before its own",
              results(3, 1, 1, 2, 1, 1), ([False] * 5, ["a", "b", "c"], ["d", "e"]))
        check("one that did not start, or was not run, neither ends nor makes a streak",
              results(3, 1, 0, None, 1, 1), ([False] * 4 + [True], ["b", "c"], ["a", "d", "e"]))
        check("a limit of 0 writes every row as it comes",
              results(0, 1, 1, 1, 1, 1, 1), ([False] * 6, list("abcdef"), []))
        path = Path(d) / "results.jsonl"
        path.write_text("")
        r = crawl.Results(path, 3)
        r.add({"key": "a", "stage": 1})
        r.release()
        check("...and release() writes what is held, once",
              (path.read_text(), r.held), ('{"key": "a", "stage": 1}\n', []))


def _a_png(columns: list[int], tall: int = 64) -> bytes:
    """A grey picture whose columns have these brightnesses, eight pixels each."""
    import struct
    import zlib

    def chunk(kind: bytes, body: bytes) -> bytes:
        return struct.pack(">I", len(body)) + kind + body + struct.pack(">I", zlib.crc32(kind + body))
    line = b"\0" + b"".join(bytes([c]) * 8 for c in columns)
    return (b"\x89PNG\r\n\x1a\n" +
            chunk(b"IHDR", struct.pack(">IIBBBBB", len(columns) * 8, tall, 8, 0, 0, 0, 0)) +
            chunk(b"IDAT", zlib.compress(line * tall)) + chunk(b"IEND", b""))


@tier("mac")
def check_a_streak_of_blank_apps_stops_the_crawl_with_exit_6() -> None:
    """A simulator whose drawing is gone stops the crawl instead of using up the set.

    Every picture of one is a single colour while the apps go on running, so
    each app after the first was recorded as blank and --resume passed over
    them all. --blank-streak apps like that in a row stop the crawl with exit
    6, none of them recorded, and --resume runs them again. A streak the
    crawl ends in the middle of is recorded as it is.
    """
    print("\na streak of blank apps stops the crawl with exit 6")
    import json
    from tools.compat import crawl
    drawn, flat = _a_png([0, 255] * 8), _a_png([40] * 16)
    with tempfile.TemporaryDirectory() as d:
        t = Path(d)
        host = _SimboxHost(t / "mount")
        names = ["One", "Three", "Two", "Zero"]    # in the order the crawl runs them
        for name in names:
            _a_bundle(t / f"corpus/{name}.app", f"com.example.{name.lower()}")
        data = host.here(host.DATA)
        blank: set[str] = set()
        ran: list[str] = []

        def walk(env, args):
            name = env["IOS32_AUTOLAUNCH"].rsplit(".", 1)[-1]
            ran.append(name)
            host.shot = flat if name in blank else drawn
            (data / "Documents/crawl/crawl.jsonl").write_text("".join(
                json.dumps(e) + "\n" for e in ({"event": "start"}, {"event": "shot", "step": 0},
                                               {"event": "stopped"})))
        host.launched = walk
        argv = [str(t / "corpus"), "--udid", "simbox:p1", "--out", str(t / "out"), "--no-ocr",
                "--no-keep-images", "--min-free-gb", "0", "--batch", "2"]
        results = t / "out/crawl/results.jsonl"

        def rows() -> list[tuple[str, int]]:
            return [(r["key"], r["stage"]) for r in map(json.loads, results.read_text().splitlines())]
        try:
            blank |= {"three", "two", "zero"}
            code, said = _crawl_on(host, argv + ["--blank-streak", "2"])
            check("the second blank app in a row stops the crawl with exit 6, and the fourth is not run",
                  (code, ran, rows()), (6, ["one", "three", "two"], [("one", 2)]))
            check("...it says why, which apps, and what to do",
                  ("crawl: stopped -- the last 2 apps drew one colour" in said,
                   "Nothing is recorded for them: three, two." in said,
                   "run again with --resume" in said), (True, True, True))
            check("...and leaves nothing of the batch behind",
                  (sorted(p.name for p in (data / "Documents/apps").iterdir()),
                   (data / crawl.STAGED).exists()), ([], False))
            blank -= {"three", "zero"}
            ran.clear()
            code, said = _crawl_on(host, argv + ["--blank-streak", "2", "--resume"])
            check("--resume runs the streak again, and one blank app among others is its result",
                  (code, ran, rows()),
                  (0, ["three", "two", "zero"], [("one", 2), ("three", 2), ("two", 1), ("zero", 2)]))
            blank |= {"three", "zero"}
            results.unlink()
            code, said = _crawl_on(host, argv)
            check("a streak shorter than the limit when the set ends is recorded",
                  (code, rows()), (0, [("one", 2), ("three", 1), ("two", 1), ("zero", 1)]))
        finally:
            _open_up(t)
    doc = read_source("docs/compat-survey.md")
    check("exit 6 is documented beside the others, with the option and its default",
          ("\n| 6 | `--blank-streak` apps in a row" in doc,
           f"When `--blank-streak`\n(default {crawl.BLANK_STREAK}) of them wait" in doc), (True, True))


def _devprobe_build():
    """tools/devprobe/build.py as a module; the directory is not a package."""
    import importlib.util
    spec = importlib.util.spec_from_file_location("devprobe_build", ROOT / "tools/devprobe/build.py")
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


@tier("mac")
def check_the_device_probe_builds_and_has_the_shape_both_load() -> None:
    """The measurement app builds, and is a binary an iPhone of iOS 9 and Purple Emulator both start.

    tools/devprobe is one armv7 app run on a 32-bit device and under Purple
    Emulator, so that the device's answers are what the bridge is held to.
    Today's Xcode compiles armv7 but its stubs name arm64 alone, and build.py
    links against copies of them made armv7's. The device is not here and
    nothing is run; what is held is what would stop the app before its first
    case, or have Purple Emulator run it as some other app. Each was a way it
    went wrong or could: a Thumb main entered in ARM state (today's linker
    writes the entry without the Thumb bit, and the device died of SIGILL on
    main's first instruction); chained fixups or LC_BUILD_VERSION, which iOS
    9's dyld does not read; a library iOS 9 does not have, loaded because a
    stub of today re-exports it; an import of the runtime of today --
    objc_alloc_init, objc_opt_*, the selector stubs -- that dyld would not
    find; a stub left with an arm64 target, which ld refuses; a storyboard, or
    no 4-inch launch image, which letterboxes the app at 320x480 on the device
    and under Purple Emulator alike; an Info.plist without DTXcode, which
    Purple Emulator took for an app of before Xcode 11 and laid a class below
    NSObject out over the host's isa, so the first run under it died four cases
    in; one without DTPlatformVersion, which Purple Emulator takes for an app
    linked before any SDK; and no URL type, with which the device's uiopen has
    nothing to open. A variant built with --sdk 3.1 is the same bytes but
    LC_VERSION_MIN_IPHONEOS's two versions, with an identifier, a scheme and a
    bundle of its own, and a build of traps (--traps) the same bytes with names
    of its own and DevprobeRuns "traps". The cases are found by the section the
    runner reads, and every case written is in it with its phase and its kind
    -- a case of a launch of its own (DP_ALONE_CASE) with the phase that keeps
    it out of every run that did not ask for it. The Thumb functions are the
    tables' (cases/tables/, asmgen.py) and nothing the compiler made: each is
    in its table with its address, state, frame and size, the words a table
    gave by encoding are where its body begins, and a call to one by name from
    ARM code is a BLX. OpenAL and OpenGLES are linked, and the names the
    sysroot adds for armv7 -- the VFP helpers and the divides -- link to
    libcompiler_rt. compare.py is run on lines made here: the same run, a run
    that differs in its bytes, in a behaviour case alone and in a case of no
    kind, a log, a run of another build, a run that did not end, and a file
    with no run.
    """
    print("\nthe device probe builds, and has the shape a device of iOS 9 and Purple Emulator both load")
    import plistlib
    import struct as st
    from tools.m32.macho import MachO

    dp = _devprobe_build()

    # The sysroot's rewriting, on a stub made here: targets collapsed, the
    # armv7 names added to the library they were in, a foreign target refused.
    stub = ("--- !tapi-tbd\ntbd-version:     4\ntargets:         [ arm64-ios, arm64e-ios ]\n"
            "install-name:    '/usr/lib/libSystem.B.dylib'\n"
            "--- !tapi-tbd\ntbd-version:     4\ntargets:         [ arm64e-ios, arm64e.x1-ios ]\n"
            "install-name:    '/usr/lib/system/libunwind.dylib'\nexports:\n"
            "  - targets:         [ arm64e-ios, arm64e.x1-ios ]\n"
            "    symbols:         [ __Unwind_Resume ]\n...\n")
    made = dp.rewrite_tbd(stub)
    try:
        dp.rewrite_tbd(stub.replace("arm64-ios", "x86_64-macos"))
        refused = False
    except SystemExit:
        refused = True
    check("a stub's targets become armv7-ios alone, SjLj is added to libunwind's names, and a "
          "target not of an iOS device is refused",
          (re.findall(r"targets:\s*\[([^\]]*)\]", made),
           "__Unwind_SjLj_Register, " in made and "__Unwind_Resume ]" in made, refused),
          ([" armv7-ios "] * 3, True, True))

    with tempfile.TemporaryDirectory() as d:
        tmp = Path(d)
        r = subprocess.run([sys.executable, str(ROOT / "tools/devprobe/build.py"), "--out", str(tmp),
                            "--sdk", "9.0", "3.1", "--traps"],
                           cwd=ROOT, capture_output=True, text=True, timeout=900)
        if r.returncode != 0:
            print((r.stdout + r.stderr)[-3000:])
        app, app31 = tmp / "Devprobe.app", tmp / "Devprobe-sdk31.app"
        traps, traps31 = tmp / "Devprobe-traps.app", tmp / "Devprobe-sdk31-traps.app"
        exe, exe31 = app / "Devprobe", app31 / "Devprobe"
        check("tools/devprobe/build.py --sdk 9.0 3.1 --traps builds Devprobe.app, Devprobe-sdk31.app "
              "and the builds of traps of both",
              (r.returncode, exe.exists(), exe31.exists(), (traps / "Devprobe").exists(),
               (traps31 / "Devprobe").exists()), (0, True, True, True, True))
        if r.returncode != 0 or not exe.exists() or not exe31.exists():
            return
        s = dp.shape(exe)
        check("armv7, a position-independent executable",
              (s["cpu"], s["filetype"], s["pie"]), ("armv7", 2, True))
        check("LC_VERSION_MIN_IPHONEOS 9.0 with an SDK of 9.0, and no LC_BUILD_VERSION",
              (s["min_os"], s["sdk"], s["build_version_command"]), ("9.0", "9.0", False))
        check("classic dyld information, and no chained fixups or exports trie",
              (s["dyld_info"], s["chained_fixups"]), (True, False))
        check("main is ARM code: the entry's low bit clear, _main not Thumb, its first word an "
              "ARM push; and the Thumb functions are the tables' alone",
              (s["entry_thumb_bit"], s["main_thumb"], (s["entry_word"] or "")[:4],
               "_dpgen_example_adds_thumb" in s["thumb_functions"],
               [f for f in s["thumb_functions"] if not f.startswith("_dpgen_")]),
              (False, False, "e92d", True, []))
        check("...and the shape holds a Thumb function of the compiler's to be wrong",
              dp.shape_problems({**s, "thumb_functions": s["thumb_functions"] + ["_main"]}),
              ["functions that are not the tables' are Thumb: ['_main']"])
        sk = "/System/Library/Frameworks/SpriteKit.framework/SpriteKit"
        check("it loads the libraries it links, all of them on iOS 9.0, SpriteKit weakly",
              (sorted(s["dylibs"]), s["weak_dylibs"]),
              (sorted(lib for lib in dp.ERA_LIBRARIES if lib != sk), [sk]))
        check("it is not signed (the device signs it with ldid), and build.py finds nothing wrong",
              (s["signed"], dp.shape_problems(s)), (False, []))
        # The libraries cases/libc_own_library.m opens.
        own = {f.name: dp.shape(f) for f in sorted((app / "Own").iterdir())}
        check("the libraries the app opens itself are in Own: ARM code for armv7 and iOS 9.0, with classic dyld "
              "information, unsigned, and `linked` alone links one of the others",
              {name: ([o[k] for k in ("cpu", "filetype", "min_os", "dyld_info", "chained_fixups", "thumb_functions",
                                      "signed")], [lib for lib in o["dylibs"] if lib not in dp.ERA_LIBRARIES])
               for name, o in own.items()},
              {f"{name}.dylib": (["armv7", 6, "9.0", True, False, [], False], links) for name, links in
               (("classes", []), ("flat1", []), ("flat2", []), ("flat3", []), ("linked", ["@executable_path/Own/one.dylib"]), ("one", []), ("two", []))})

        # The variant: the same bytes but the eight of LC_VERSION_MIN_IPHONEOS.
        data, data31 = exe.read_bytes(), exe31.read_bytes()
        s31 = dp.shape(exe31)
        check("the --sdk 3.1 variant says 3.1 and 3.1, has the same shape otherwise, and is the "
              "same bytes once its LC_VERSION_MIN_IPHONEOS says 9.0 again",
              (s31["min_os"], s31["sdk"], dp.shape_problems(s31, "3.1"),
               sum(x != y for x, y in zip(data, data31)), len(data) == len(data31),
               dp.set_version_min(data31, "9.0") == data),
              ("3.1", "3.1", [], 4, True, True))
        check("a build that says iPhone OS 2.2.1 asks for 2.2.1, and one that says iOS 10.3 asks "
              "for 9.0, the device's",
              (dp._packed("2.2.1"), dp.min_os_for("2.2.1"), dp.min_os_for("10.3"),
               dp.variant("2.2.1")["bundle_id"], dp.variant("10.3")["scheme"]),
              (0x00020201, "2.2.1", "9.0", "jp.i4m1k0su.devprobe.sdk221", "devprobe-sdk103"))

        mo = MachO.from_file(str(exe))
        defined = {sym.name: sym for sym in mo.symbols
                   if not sym.is_stab and not sym.is_undefined and sym.name}
        check("tools/m32's reader says the same: armv7, 9.0 and 9.0, the entry, and Thumb functions "
              "at the tables' Thumb symbols alone",
              (mo.arch, mo.min_os, mo.sdk, mo.entry, sorted(mo.thumb_functions)),
              ("armv7", "9.0.0", "9.0.0", s["entry"],
               sorted(sym.value & ~1 for n, sym in defined.items() if sym.is_thumb)))
        undef = {sym.name for sym in mo.symbols if sym.is_undefined and not sym.is_stab}
        today = sorted(n for n in undef
                       if n in ("_objc_alloc_init", "_objc_opt_new", "_objc_opt_self", "_objc_opt_class",
                                "_objc_opt_isKindOfClass", "_objc_opt_respondsToSelector",
                                "_objc_claimAutoreleasedReturnValue",
                                "_objc_unsafeClaimAutoreleasedReturnValue",
                                "___isPlatformVersionAtLeast", "___isOSVersionAtLeast",
                                "___chkstk_darwin", "___stack_chk_fail", "___stack_chk_guard")
                       or n.startswith("_objc_msgSend$") or n.startswith("_objc_retain_x")
                       or n.startswith("_objc_release_x"))
        check("no import iOS 9 does not have, and armv7's own (SjLj, objc_msgSend_stret) are "
              "imported from the stubs' additions",
              (today, "__Unwind_SjLj_Register" in undef, "_objc_msgSend_stret" in undef),
              ([], True, True))

        sysroot = dp.BUILD / "sysroot"
        stubs = sorted(sysroot.rglob("*.tbd"))
        targets = {t for p in stubs if p.is_file() and not p.is_symlink()
                   for t in re.findall(r"targets:\s*\[([^\]]*)\]", p.read_text())}
        check("every stub in the sysroot names armv7-ios and nothing else", (bool(stubs), targets),
              (True, {" armv7-ios "}))

        # The cases: every DP_CASE, DP_LAUNCH_CASE, DP_TRAP_CASE and
        # DP_ALONE_CASE written is an entry of the section, with its name, an
        # ARM function in __text, its phase and its kind.
        written = []
        for src in sorted((ROOT / "tools/devprobe/cases").glob("*.m")):
            for m in re.finditer(r"(?m)^DP_(LAUNCH_|TRAP_|ALONE_)?CASE\((\w+), (\w+)\)", src.read_text()):
                written.append((m.group(2), {"LAUNCH_": 0, None: 1, "TRAP_": 2, "ALONE_": 3}[m.group(1)],
                                m.group(3)))
        sec = mo.section("__DATA", "__devprobe")
        text = mo.section("__TEXT", "__text")
        entries = []
        if sec:
            raw = mo.read(sec.addr, sec.size)
            for i in range(sec.size // 16):
                name, fn, phase, kind = st.unpack_from("<4I", raw, 16 * i)
                entries.append((mo.cstring(name), phase, mo.cstring(kind)))
                if not (text.addr <= fn < text.addr + text.size) or fn & 1:
                    entries.append(("not an ARM function in __text", fn))
        check("the section __DATA,__devprobe holds every case written, with its phase and its "
              "kind, in order; every kind is one of the four, and a trap case and a case of a "
              "launch of its own are among them",
              (len(written) > 10, sec.size % 16 if sec else None, entries,
               {k for _, _, k in written} <= {"abi", "behaviour", "core", "device"},
               ("example_traps", 2, "behaviour") in written,
               ("fw_audiosession_implicit_froma", 3, "behaviour") in written),
              (True, 0, written, True, True, True))

        # The example table's functions: each in the table with where it
        # begins, its state, its frame and its size -- the distance to the
        # next, but for the next one's alignment -- and the words given by
        # encoding right after the frame's prologue, five ARM instructions or
        # 16 bytes of Thumb's.
        table, count = defined.get("_dpgen_example_table"), defined.get("_dpgen_example_count")
        rows = []
        if table and count:
            for i in range(mo.u32(count.value)):
                name, code, flags, size = st.unpack_from("<4I", mo.read(table.value + 16 * i, 16))
                sym = defined.get("_dpgen_example_" + mo.cstring(name))
                rows.append((mo.cstring(name), sym is not None and code & ~1 == sym.value & ~1,
                             bool(flags & 1), sym is not None and sym.is_thumb, flags >> 8, size))
        starts = sorted(sym.value & ~1 for n, sym in defined.items() if n.startswith("_dpgen_example_")
                        and n not in ("_dpgen_example_table", "_dpgen_example_count"))
        word = (lambda n, at, width=4: int.from_bytes(mo.read((defined[n].value & ~1) + at, width), "little")
                if n in defined else None)
        check("the example table: each function where its symbol is, its state its symbol's, its "
              "frame and its size the distance to the next",
              (rows, [0 <= (b - a) - r[5] < 4 for a, b, r in zip(starts, starts[1:], rows)] == [True] * 7),
              ([("adds_arm", True, False, False, 1, 76), ("adds_thumb", True, True, True, 1, 58),
                ("adds_arm_inst", True, False, False, 1, 76), ("adds_thumb_inst", True, True, True, 1, 58),
                ("vfma_arm", True, False, False, 2, 152), ("vfma_thumb", True, True, True, 2, 130),
                ("udf_arm", True, False, False, 1, 76), ("udf_thumb", True, True, True, 1, 56)], True))
        check("...and the words .inst, .inst.w and .inst.n gave are the bodies, as the mnemonics "
              "assemble to the same",
              (word("_dpgen_example_adds_arm", 20), word("_dpgen_example_adds_arm_inst", 20),
               word("_dpgen_example_adds_thumb", 16, 2), word("_dpgen_example_adds_thumb", 18, 2),
               word("_dpgen_example_adds_thumb_inst", 16, 2), word("_dpgen_example_adds_thumb_inst", 18, 2),
               word("_dpgen_example_udf_arm", 20), word("_dpgen_example_udf_thumb", 16, 2)),
              (0xE0910002, 0xE0910002, 0xEB11, 0x0002, 0xEB11, 0x0002, 0xE7F000F0, 0xDE00))
        dis = subprocess.run(["xcrun", "otool", "-tv", "-p", "_example_generated", str(exe)],
                             capture_output=True, text=True).stdout
        thumb_at = defined["_dpgen_example_adds_thumb"].value & ~1 if "_dpgen_example_adds_thumb" in defined else 0
        check("...and the example case calls the Thumb one by name with a BLX",
              bool(re.search(rf"\bblx\s+0x{thumb_at:x}\b", dis)), True)

        # OpenAL and OpenGLES, and the names added for armv7, by a program
        # linked here against the sysroot the app was.
        probe = tmp / "linkprobe.c"
        probe.write_text(
            "extern int alGetError(void); extern unsigned glGetError(void);\n"
            "extern float __addsf3vfp(float, float); extern int __eqdf2vfp(double, double);\n"
            "extern int __divmodsi4(int, int, int *); extern unsigned long long __udivmoddi4("
            "unsigned long long, unsigned long long, unsigned long long *);\n"
            "int main(void) { int r; unsigned long long q;\n"
            "  return alGetError() + (int)glGetError() + (int)__addsf3vfp(1, 2) + __eqdf2vfp(1, 2)\n"
            "         + __divmodsi4(7, 2, &r) + (int)__udivmoddi4(7, 2, &q); }\n")
        sysroot_now = dp.make_sysroot()
        made = subprocess.run(["xcrun", "clang", "-target", dp.TARGET, "-marm", "-isysroot", str(dp.sdk_path()),
                               "-c", str(probe), "-o", str(tmp / "linkprobe.o")], capture_output=True, text=True)
        linked = None
        if made.returncode == 0:
            try:
                dp.link(sysroot_now, [tmp / "linkprobe.o"], tmp / "linkprobe")
                linked = MachO.from_file(str(tmp / "linkprobe"))
            except SystemExit:
                linked = None
        if linked is None:
            print(made.stderr[-2000:])
        lib_of = {}
        if linked:
            nm = subprocess.run(["xcrun", "nm", "-m", str(tmp / "linkprobe")], capture_output=True, text=True).stdout
            lib_of = dict((m[1], m[2]) for m in re.finditer(r"\(undefined\).* (\S+) \(from (\S+)\)", nm))
        check("a program calling OpenAL, OpenGLES, a VFP helper, a VFP compare and two divides links "
              "against the sysroot, each name from the library that has it",
              {n: lib_of.get(n) for n in ("_alGetError", "_glGetError", "___addsf3vfp", "___eqdf2vfp",
                                          "___divmodsi4", "___udivmoddi4")},
              {"_alGetError": "OpenAL", "_glGetError": "OpenGLES", "___addsf3vfp": "libSystem",
               "___eqdf2vfp": "libSystem", "___divmodsi4": "libSystem", "___udivmoddi4": "libSystem"})
        # Each ownership case of both layouts: a class below NSObject, which
        # Purple Emulator lays out the guest's way, and one below
        # UIResponder, which it makes in place.
        own = (ROOT / "tools/devprobe/cases/ownership.m").read_text()
        names = re.findall(r'"(ownership\.[\w.:]+)"', own)
        cases = re.findall(r"(?m)^DP_CASE\((\w+), behaviour\)", own)
        check("...and every ownership case is asked of a class below NSObject and of one below "
              "UIResponder, under its own name",
              (len(names) > 5, sorted(n for n in names if not n.endswith(".classic")),
               sorted(c for c in cases if not c.endswith("_classic")),
               "@interface DPClassicMortal : UIResponder" in own,
               "@interface DPClassicSelfObserver : UIResponder" in own),
              (True, sorted(n[:-len(".classic")] for n in names if n.endswith(".classic")),
               sorted(c[:-len("_classic")] for c in cases if c.endswith("_classic")), True, True))

        xc = dp.xcode()
        info = plistlib.loads((app / "Info.plist").read_bytes())
        check("Info.plist: the bundle, iOS 9.0, armv7, an iPhone app, and no storyboard or nib",
              (info.get("CFBundleIdentifier"), info.get("CFBundleExecutable"), info.get("MinimumOSVersion"),
               info.get("UIRequiredDeviceCapabilities"), info.get("UIDeviceFamily"),
               [k for k in ("UILaunchStoryboardName", "UIMainStoryboardFile", "NSMainNibFile") if k in info]),
              (dp.BUNDLE_ID, "Devprobe", "9.0", ["armv7"], [1], []))
        check("...the Xcode and the compiler that built it, the SDK it says it was linked against, "
              "and the URL that opens it",
              (info.get("DTXcode"), info.get("DTXcodeBuild"), info.get("DTCompiler"),
               info.get("DTPlatformVersion"), info.get("DTSDKName"),
               [t.get("CFBundleURLSchemes") for t in info.get("CFBundleURLTypes", [])]),
              (xc["DTXcode"], xc["DTXcodeBuild"], "com.apple.compilers.llvm.clang.1_0",
               "9.0", "iphoneos9.0", [["devprobe"]]))
        info_traps = plistlib.loads((traps / "Info.plist").read_bytes())
        changed_traps = sorted(k for k in set(info) | set(info_traps) if info.get(k) != info_traps.get(k))
        check("the build of traps is the same bytes, and its Info.plist differs in its identifier, "
              "scheme, display name and DevprobeRuns \"traps\" alone; the 3.1 one's is the 3.1 "
              "variant's bytes with its own names",
              ((traps / "Devprobe").read_bytes() == data, changed_traps,
               info_traps.get("CFBundleIdentifier"),
               [t.get("CFBundleURLSchemes") for t in info_traps.get("CFBundleURLTypes", [])],
               info_traps.get("DevprobeRuns"), (traps31 / "Devprobe").read_bytes() == data31,
               plistlib.loads((traps31 / "Info.plist").read_bytes()).get("CFBundleIdentifier"),
               dp.variant("3.1", True)["scheme"], dp.variant("3.1", True)["app"]),
              (True, ["CFBundleDisplayName", "CFBundleIdentifier", "CFBundleURLTypes", "DevprobeRuns"],
               dp.BUNDLE_ID + ".traps", [["devprobe-traps"]], "traps", True, dp.BUNDLE_ID + ".sdk31.traps",
               "devprobe-sdk31-traps", "Devprobe-sdk31-traps.app"))
        info31 = plistlib.loads((app31 / "Info.plist").read_bytes())
        changed = sorted(k for k in set(info) | set(info31) if info.get(k) != info31.get(k))
        check("...and the 3.1 variant's differs in its identifier, scheme, SDK and display name alone",
              (changed, info31.get("CFBundleIdentifier"),
               [t.get("CFBundleURLSchemes") for t in info31.get("CFBundleURLTypes", [])],
               info31.get("DTPlatformVersion"), info31.get("DTSDKName"),
               info31.get("CFBundleExecutable"), info31.get("MinimumOSVersion")),
              (["CFBundleDisplayName", "CFBundleIdentifier", "CFBundleURLTypes", "DTPlatformVersion",
                "DTSDKName"], dp.BUNDLE_ID + ".sdk31", [["devprobe-sdk31"]], "3.1", "iphoneos3.1",
               "Devprobe", "9.0"))
        png = (app / "Default-568h@2x.png").read_bytes()
        check("Default-568h@2x.png is a 640x1136 PNG, which is the 4-inch screen",
              (png[:8], st.unpack_from(">II", png, 16)), (b"\x89PNG\r\n\x1a\n", (640, 1136)))

        # compare.py, on lines made here.
        meta = '{"meta":"devprobe","format":2,"sdk":"9.0","system":"S","machine":"M","files":[]}'
        a = ('{"case":"A","kind":"abi","value":{"double":150.5},'
             '"bytes":"a5a5a5a5 0000000000d06240 a5a5a5a5","ok":true}')
        b = '{"case":"B","kind":"behaviour","value":{"rect":[0,20,320,548]},"ok":true}'
        a2 = a.replace("0000000000d06240", "00001643a5a5a5a5").replace("150.5", "5.56e-315")
        b2 = b.replace("[0,20,320,548]", "[0,0,320,568]")
        kindless = (a.replace('"kind":"abi",', ""), b2.replace('"kind":"behaviour",', ""))
        files = {
            "dev.jsonl": "\n".join([meta, a, b, '{"done":2}']) + "\n",
            "same.log": "\n".join(f"2026-12-16 ios32[1:2] devprobe: {x}" for x in
                                  ["{\"meta\":\"old\"}", a, meta, b,
                                   a, '{"done":2}']) + "\n2026-12-16 ios32[1:2] devprobe: done 2\n",
            "differs.jsonl": "\n".join([meta, a2, b, '{"done":2}']) + "\n",
            "behaviour.jsonl": "\n".join([meta, a, b2, '{"done":2}']) + "\n",
            "kindless.jsonl": "\n".join([meta, *kindless, '{"done":2}']) + "\n",
            "kindless-same.jsonl": "\n".join([meta, kindless[0], b.replace('"kind":"behaviour",', ""),
                                               '{"done":2}']) + "\n",
            "other-sdk.jsonl": "\n".join([meta.replace('"9.0"', '"3.1"'), a, b, '{"done":2}']) + "\n",
            "unfinished.jsonl": "\n".join([meta, a, b]) + "\n",
            "empty.log": "nothing of the probe's\n",
        }
        for name, body in files.items():
            (tmp / name).write_text(body)

        def compare(other: str, *more: str, dev: str = "dev.jsonl") -> tuple[int, str]:
            r = subprocess.run([sys.executable, str(ROOT / "tools/devprobe/compare.py"),
                                str(tmp / dev), str(tmp / other), *more],
                               capture_output=True, text=True, timeout=60)
            return r.returncode, r.stdout + r.stderr

        same, differs, unfinished, empty, other = (
            compare(n) for n in ("same.log", "differs.jsonl", "unfinished.jsonl", "empty.log",
                                 "other-sdk.jsonl"))
        check("compare.py: a log's last run that says the same is 0; different bytes are 1 and "
              "named with their kind and the digits marked; a run without its end is 1; a run of "
              "a build of another SDK is 1; no run is 2",
              (same[0], differs[0], "\nA [abi]\n" in differs[1], "^^^^" in differs[1],
               "1 of 2 cases differ: 1 abi" in differs[1], unfinished[0],
               "did not reach its end" in unfinished[1], other[0], "different builds" in other[1],
               empty[0]),
              (0, 1, True, True, True, 1, True, 1, True, 2))
        behaviour, behaviour_all = compare("behaviour.jsonl"), compare("behaviour.jsonl", "--all")
        kindless_vs, neither = compare("kindless.jsonl"), compare("kindless.jsonl", dev="kindless-same.jsonl")
        check("...a behaviour case alone that differs is said with its kind and is 0, and 1 with "
              "--all; a line of no kind takes the other run's, and is abi where neither says",
              (behaviour[0], "\nB [behaviour]\n" in behaviour[1], behaviour_all[0],
               kindless_vs[0], "\nB [behaviour]\n" in kindless_vs[1],
               neither[0], "\nB [abi]\n" in neither[1]),
              (0, True, 1, 0, True, 1, True))


def _devprobe_compare(tmp: Path, dev: str, emu: str, *more: str) -> tuple[int, str]:
    r = subprocess.run([sys.executable, str(ROOT / "tools/devprobe/compare.py"), str(tmp / dev), str(tmp / emu),
                        *more], capture_output=True, text=True, timeout=60)
    return r.returncode, r.stdout + r.stderr


@tier("anywhere")
def check_the_device_probe_compare_fails_on_abi_alone_and_reads_a_resumed_run() -> None:
    """compare.py fails a run on an abi difference alone, counts by kind, and reads a run that died and went on.

    The kinds are four: abi (every iOS's), behaviour (one version's), core
    (the A6's own choice where the architecture leaves one) and device (the
    model's facts, which Purple Emulator answers as the model it says it is).
    Only an abi difference -- or one of a kind compare.py does not know, held
    as abi -- fails a run without --all; it said "not behaviour" before,
    which would have failed every core and device case Purple Emulator
    answers otherwise on purpose. Each kind's cases compared and differing
    are counted. A run that died goes on in the same file with {"case": ...,
    "died": true} and {"resume": ...} and no second meta line: the death is a
    case, the resume is none and starts no run, and the summary says how
    often it went on. A large line is whole in the file and a summary in the
    log, which is compared with the other side's whole line by FNV-1a. Runs
    of cases and of traps are not compared. The nine runs kept in results/
    read as before.
    """
    print("\nthe device probe's compare.py: abi alone fails, kinds are counted, a resumed run is read")
    meta = ('{"meta":"devprobe","format":3,"bundle":"jp.i4m1k0su.devprobe","runs":"cases","sdk":"9.0",'
            '"system":"S","machine":"M","uuid":"00","files":[]}')
    lines = {k: f'{{"case":"{k[0].upper()}","kind":"{k}","value":1,"ok":true}}'
             for k in ("abi", "behaviour", "core", "device")}

    def run(*cases: str, head: str = meta, done: int | None = None) -> str:
        n = sum(1 for c in cases if c.startswith('{"case"'))
        return "\n".join([head, *cases, f'{{"done":{n if done is None else done}}}']) + "\n"

    def changed(kind: str, to: str = "2") -> list[str]:
        return [lines[k].replace('"value":1', f'"value":{to}') if k == kind else lines[k] for k in lines]

    large = '{"case":"L","kind":"abi","value":[1,2,3],"ok":true}'

    def fnv(b: bytes) -> str:
        h = 0xCBF29CE484222325
        for x in b:
            h = ((h ^ x) * 0x100000001B3) & 0xFFFFFFFFFFFFFFFF
        return f"0x{h:016x}"

    summary = (f'{{"case":"L","kind":"abi","large":{{"length":{len(large.encode())},'
               f'"fnv1a64":"{fnv(large.encode())}"}}}}')
    died = '{"case":"C","kind":"core","died":true}'
    files = {
        "dev.jsonl": run(*lines.values()),
        "core.jsonl": run(*changed("core")),
        "device.jsonl": run(*changed("device")),
        "abi.jsonl": run(*changed("abi")),
        "unknown.jsonl": run(*lines.values(), '{"case":"U","kind":"cpu","value":1,"ok":true}'),
        "unknown2.jsonl": run(*lines.values(), '{"case":"U","kind":"cpu","value":2,"ok":true}'),
        "died-dev.jsonl": run(lines["abi"], lines["behaviour"], died, lines["device"]),
        "died-emu.log": "\n".join(f"2026-12-18 ios32[1:2] devprobe: {x}" for x in run(
            lines["abi"], lines["behaviour"], died, '{"resume":3,"entry":"next_case","step":0}',
            lines["device"]).splitlines()) + "\n",
        "large.jsonl": run(*lines.values(), large),
        "large.log": "\n".join(f"x devprobe: {x}" for x in run(*lines.values(), summary).splitlines()) + "\n",
        "large-other.log": "\n".join(f"x devprobe: {x}" for x in run(
            *lines.values(), summary.replace(fnv(large.encode()), "0x0000000000000001")).splitlines()) + "\n",
        "traps.jsonl": run(*lines.values(), head=meta.replace('"cases"', '"traps"')),
    }
    with tempfile.TemporaryDirectory() as d:
        tmp = Path(d)
        for name, body in files.items():
            (tmp / name).write_text(body)
        core, core_all = (_devprobe_compare(tmp, "dev.jsonl", "core.jsonl", *a) for a in ((), ("--all",)))
        device, device_all = (_devprobe_compare(tmp, "dev.jsonl", "device.jsonl", *a) for a in ((), ("--all",)))
        abi = _devprobe_compare(tmp, "dev.jsonl", "abi.jsonl")
        unknown = _devprobe_compare(tmp, "unknown.jsonl", "unknown2.jsonl")
        check("a core or a device case that differs is said with its kind and is 0, and 1 with --all; "
              "an abi one, or one of a kind not known, is 1",
              (core[0], "\nC [core]\n" in core[1], core_all[0], device[0], "\nD [device]\n" in device[1],
               device_all[0], abi[0], unknown[0], "\nU [cpu]\n" in unknown[1]),
              (0, True, 1, 0, True, 1, 1, 1, True))
        check("...and the cases are counted by kind, those that need --all to fail said so",
              re.search(r"(?m)^by kind: .*$", core[1]).group(0) if "by kind:" in core[1] else core[1],
              "by kind: abi 0 of 1, behaviour 0 of 1 (not failing without --all), "
              "core 1 of 1 (not failing without --all), device 0 of 1 (not failing without --all)")
        resumed = _devprobe_compare(tmp, "died-dev.jsonl", "died-emu.log")
        resumed_vs_whole = _devprobe_compare(tmp, "dev.jsonl", "died-emu.log", "--all")
        check("a run that died in a case and went on is one run: its death a case compared as any, "
              "its resume no case and no new run, its end counted; the summary says it went on",
              (resumed[0], "emulator: S M, linked against SDK 9.0, a run of cases: 4 lines, done 4, "
                           "resumed 1 time after 1 death" in resumed[1],
               "did not reach" in resumed[1], resumed_vs_whole[0],
               "\nC [core]\n" in resumed_vs_whole[1]
               and "\n  died\n            device:   null\n            emulator: true\n" in resumed_vs_whole[1]),
              (0, True, False, 1, True))
        same_large = _devprobe_compare(tmp, "large.jsonl", "large.log")
        both_large = _devprobe_compare(tmp, "large.log", "large.log")
        other_large = _devprobe_compare(tmp, "large.jsonl", "large-other.log")
        check("a large line's summary in a log is the same as the whole line in a file whose FNV-1a it "
              "is, and as itself; another summary differs, and says where the whole lines are",
              (same_large[0], both_large[0], other_large[0], "\nL [abi]\n  large" in other_large[1],
               "devprobe.jsonl files have the whole lines" in other_large[1]),
              (0, 0, 1, True, True))
        traps = _devprobe_compare(tmp, "dev.jsonl", "traps.jsonl")
        check("a run of traps and a run of cases are not compared as one",
              (traps[0], "different runs: the device's of cases, the emulator's of traps" in traps[1]), (1, True))

    results = sorted((ROOT / "tools/devprobe/results").glob("iphone5-*.jsonl"))
    said = []
    for p in results:
        r = subprocess.run([sys.executable, str(ROOT / "tools/devprobe/compare.py"), str(p), str(p)],
                           capture_output=True, text=True, timeout=60)
        said.append((r.returncode, bool(re.search(r"(?m)^0 of \d+ cases differ$", r.stdout)),
                     "by kind: abi 0 of" in r.stdout))
    other = subprocess.run([sys.executable, str(ROOT / "tools/devprobe/compare.py"),
                            str(ROOT / "tools/devprobe/results/iphone5-ios9.0.2-sdk9.0.jsonl"),
                            str(ROOT / "tools/devprobe/results/iphone5-ios9.0.2-sdk3.1.jsonl")],
                           capture_output=True, text=True, timeout=60)
    check("the nine runs kept in results/ each compare with themselves as the same, and the 9.0 one "
          "with the 3.1 one as another build",
          (len(results), said, other.returncode, "different builds" in other.stdout),
          (9, [(0, True, True)] * 9, 1, True))


@tier("mac")
def check_the_device_probe_makes_assembly_from_tables() -> None:
    """A table in tools/devprobe/cases/tables/ becomes assembly and a header that a case runs.

    The sweeps of instructions are written as data: a table says FUNCTIONS,
    each ARM or Thumb, a body in a frame, and asmgen.py makes the assembly
    and the header of it, which build.py assembles with VFPv4 and the
    integer divide. So each owner of a group of cases adds a table and a case
    file of their own and touches nothing shared. Here: the example table's
    assembly says each state, the Thumb function as one, the words given by
    encoding as .inst, .inst.w and .inst.n, the frame's APSR and its table;
    the header asserts the frame's offsets and declares each function; a
    table of mistakes is refused before anything is assembled; a helper
    beside the tables is no table; build.py --generate writes the files; and
    what is made -- with VFPv4's VFMA and the divides by mnemonic -- assembles.
    """
    print("\nthe device probe makes assembly from the tables")
    sys.path.insert(0, str(ROOT / "tools/devprobe"))
    import asmgen
    dp = _devprobe_build()

    example = ROOT / "tools/devprobe/cases/tables/example.py"
    asm, header = asmgen.generate("example", asmgen.load(example))
    check("the example table: both states, the Thumb function marked so, the words by encoding, "
          "the frame setting APSR from the frame, and the table with its count",
          (".arm\n    .globl _dpgen_example_adds_arm\n" in asm,
           ".thumb\n    .thumb_func _dpgen_example_adds_thumb\n" in asm,
           ".inst 0xe0910002" in asm, ".inst.w 0xeb110002" in asm, ".inst.n 0xde00" in asm,
           asm.count("    msr APSR_nzcvqg, r1\n"), asm.count("    vmsr fpscr, r1\n"),
           "_dpgen_example_table:\n" in asm, "_dpgen_example_count:\n    .long 8\n" in asm),
          (True, True, True, True, True, 8, 4, True, True))
    check("...and its header asserts the frame's offsets and declares the table and each function",
          ("_Static_assert(offsetof(DPGenFrame, outD) == 256" in header,
           "extern const DPGenEntry dpgen_example_table[];" in header,
           "void dpgen_example_udf_thumb(DPGenFrame *f);  // thumb, regs" in header),
          (True, True, True))

    def refused(fns, stem="t") -> str:
        try:
            asmgen.generate(stem, fns)
        except asmgen.TableError as e:
            return str(e)
        return "made"

    def raises(f, *a) -> bool:
        try:
            f(*a)
        except ValueError:
            return True
        return False

    arm, thumb = asmgen.arm, asmgen.thumb
    check("a table of mistakes is refused: a name twice, ARM given a Thumb word, Thumb a word of no "
          "width, a frame there is none of, a name that is no symbol's; and a word of the wrong "
          "width is refused as it is written",
          (refused([arm("a", "nop"), thumb("a", "nop")]), refused([arm("a", ".inst.w 0xeb110002")]),
           refused([thumb("a", ".inst 0xe0910002")]), refused([arm("a", "nop", frame="neon")]),
           refused([arm("A-b", "nop")]), refused([arm("a", "nop")], stem="T"),
           raises(asmgen.inst_w, 0x4410), raises(asmgen.inst_n, 0xF000), raises(asmgen.inst, 1 << 32)),
          ("t: a is named twice", "t.a: .inst.w is Thumb's; ARM's is .inst",
           "t.a: a Thumb word says its width, .inst.n or .inst.w",
           "t.a: the frame is one of ['raw', 'regs', 'vfp'], not 'neon'",
           "t: a function's name is lower case letters, digits and _, not 'A-b'",
           "a table's name is lower case letters, digits and _, not 'T'", True, True, True))

    with tempfile.TemporaryDirectory() as d:
        tmp = Path(d)
        tables, out = tmp / "tables", tmp / "out"
        tables.mkdir()
        (tables / "_shared.py").write_text("from asmgen import arm\n"
                                           "def divide(name, op):\n    return arm(name, op)\n")
        (tables / "cpu_a.py").write_text(
            "from asmgen import thumb\nfrom _shared import divide\n"
            "FUNCTIONS = [divide('sdiv_arm', 'sdiv r0, r1, r2'), thumb('udiv_thumb', 'udiv r0, r1, r2'),\n"
            "             thumb('vfma_thumb', 'vfma.f32 s0, s1, s2', frame='vfp'),\n"
            "             thumb('raw_thumb', 'bx lr', frame='raw')]\n")
        (tables / "os_b.py").write_text("from asmgen import arm\nFUNCTIONS = [arm('nop', 'nop')]\n")
        made = asmgen.generate_all(tables, out)
        check("each table beside a helper makes its assembly and its header, and the helper none",
              (sorted(p.name for p in out.iterdir()),
               "void dpgen_cpu_a_raw_thumb(void *arg);  // thumb, raw" in (out / "generated_cpu_a.h").read_text()),
              (["generated_cpu_a.S", "generated_cpu_a.h", "generated_os_b.S", "generated_os_b.h"], True))
        assembled = [subprocess.run(["xcrun", "clang", *dp.ASFLAGS, "-isysroot", str(dp.sdk_path()), "-c",
                                     str(p), "-o", str(p.with_suffix(".o"))],
                                    capture_output=True, text=True) for p in made]
        cli = subprocess.run([sys.executable, str(ROOT / "tools/devprobe/build.py"), "--generate", str(tmp / "cli")],
                             capture_output=True, text=True, timeout=120)
        ex = subprocess.run(["xcrun", "clang", *dp.ASFLAGS, "-isysroot", str(dp.sdk_path()), "-c",
                             str(tmp / "cli/generated_example.S"), "-o", str(tmp / "example.o")],
                            capture_output=True, text=True)
        # A file for each table of the tree's, the example's among them.
        every = sorted(f"generated_{t.stem}{x}" for t in asmgen.tables(ROOT / "tools/devprobe/cases/tables")
                       for x in (".S", ".h"))
        check("...and it assembles, the divides and VFPv4's VFMA by mnemonic among it; build.py --generate "
              "writes each table's, the example's among them, which assembles too",
              ([(r.returncode, r.stderr.strip()[-300:]) for r in assembled], cli.returncode,
               sorted(p.name for p in (tmp / "cli").iterdir()) if (tmp / "cli").exists() else [],
               "generated_example.S" in every, (ex.returncode, ex.stderr.strip()[-300:])),
              ([(0, "")] * 2, 0, every, True, (0, "")))


_DEVPROBE_HOST_PROGRAM = r"""
#include <signal.h>
#include <stdio.h>
#include <string.h>
#include <sys/mman.h>
#include "runner_core.h"
#include "trap.h"

static void returns(void *a) { (void)a; }
static void udf(void *a) {
    (void)a;
    dp_set_fp_control(dp_fp_control() | (1u << 24) | (3u << 22));
    __asm volatile(".inst 0x00000000");
}
static void brk(void *a) { (void)a; __asm volatile("brk #0"); }
static void readsNull(void *a) { (void)a; (void)*(volatile int *)(unsigned long)0x10; }
static void writes(void *a) { *(volatile int *)a = 1; }
static void nested(void *a) { DPTrapState s; *(int *)a = dp_trap_call(&s, returns, 0); }
static void mine(int s) { (void)s; }

static void decision(const char *what, const DPProgress *p, int parsed, int output) {
    static const char *const names[] = {"a_case", "example_traps", "c_case"};
    DPResume r;
    dp_resume_decide(p, parsed, "jp.x.traps", "aa", output, names, 3, &r);
    printf("decide %s %d|%s|%zu|%ld|%d|%s|%zu\n", what, r.fresh, r.why, r.position, r.skipThrough, r.died,
           r.diedName, r.diedAt);
}

int main(void) {
    int phases[] = {1, 0, 2, 1, 0};
    size_t order[5], n;
    n = dp_run_order(phases, 5, 0, order);
    printf("order cases");
    for (size_t i = 0; i < n; i++) printf(" %zu", order[i]);
    n = dp_run_order(phases, 5, 1, order);
    printf("\norder traps");
    for (size_t i = 0; i < n; i++) printf(" %zu", order[i]);
    printf("\n");

    DPProgress p, q;
    memset(&p, 0, sizeof p);
    strcpy(p.bundle, "jp.x.traps");
    strcpy(p.uuid, "aa");
    p.position = 1;
    strcpy(p.entry, "example_traps");
    p.step = 2;
    strcpy(p.name, "example.trap.udf\nthumb");
    char text[1024];
    dp_progress_format(&p, text, sizeof text);
    for (char *c = text; *c; c++) if (*c == '\n') *c = '|';
    printf("format %s\n", text);
    dp_progress_format(&p, text, sizeof text);
    int parsed = dp_progress_parse(text, &q);
    printf("parse %d %s|%ld|%s|%d\n", parsed, q.entry, q.step, q.name, q.over);
    char cut[64];
    snprintf(cut, sizeof cut, "%.50s", text);
    printf("refuse %d %d\n", dp_progress_parse("hello\n", &q), dp_progress_parse(cut, &q));

    strcpy(p.name, "example.trap.udf_thumb");
    decision("none", NULL, 0, 1);
    decision("unread", &p, 0, 1);
    decision("nooutput", &p, 1, 0);
    DPProgress o = p;
    strcpy(o.bundle, "jp.x");
    decision("bundle", &o, 1, 1);
    o = p;
    strcpy(o.uuid, "bb");
    decision("uuid", &o, 1, 1);
    o = p;
    o.position = 2;
    decision("moved", &o, 1, 1);
    decision("instep", &p, 1, 1);
    o = p;
    o.step = -1;
    decision("beforesteps", &o, 1, 1);
    o = p;
    o.over = 1;
    decision("over", &o, 1, 1);

    const char *file = "{\"case\":\"old\"}\n{\"meta\":1}\n{\"case\":\"A\",\"ok\":true}\n{\"resume\":1}\n"
                       "{\"case\":\"B\",\"died\":true}\n{\"done\":2}\n{\"case\":\"cut";
    printf("count %zu\n", dp_count_case_lines(file, strlen(file)));
    printf("fnv %016llx\n", (unsigned long long)dp_fnv1a64("devprobe", 8));

    // A case of lines and steps that dies in its second step the first time
    // it runs, and is run again as the runner runs it after the decision.
    static const char *const script[] = {"L0", "S0", "L1", "S1", "L2", "S2", "L3"};
    char said[256] = "";
    long skip = -1;
    for (int pass = 0; pass < 2; pass++) {
        long begun = 0;
        for (size_t i = 0; i < sizeof script / sizeof script[0]; i++) {
            if (script[i][0] == 'L') {
                if (dp_line_said(begun, skip)) { strcat(said, script[i]); strcat(said, " "); }
                continue;
            }
            const long step = begun++;
            if (!dp_step_runs(step, skip)) continue;
            if (pass == 0 && step == 1) {
                DPProgress died;
                memset(&died, 0, sizeof died);
                strcpy(died.bundle, "jp.x.traps");
                strcpy(died.uuid, "aa");
                died.position = 1;
                strcpy(died.entry, "example_traps");
                died.step = step;
                strcpy(died.name, script[i]);
                DPResume r;
                static const char *const names[] = {"a_case", "example_traps", "c_case"};
                dp_resume_decide(&died, 1, "jp.x.traps", "aa", 1, names, 3, &r);
                strcat(said, "died:");
                strcat(said, r.diedName);
                strcat(said, " ");
                skip = r.skipThrough;
                break;
            }
            strcat(said, script[i]);
            strcat(said, " ");
        }
    }
    printf("resumed %s\n", said);

    signal(SIGILL, mine);
    const unsigned fp = dp_fp_control();
    DPTrapState s;
    int r = dp_trap_call(&s, returns, 0);
    printf("trap returns %d %d\n", r, s.returned);
    r = dp_trap_call(&s, udf, 0);
    long at = (long)(s.pc - (unsigned long)udf);
    printf("trap udf %d %d %s %d %d %d\n", r, s.returned, dp_signal_name(s.signo), at >= 0 && at < 64,
           dp_fp_control() == fp, (s.cpsr >> 5) & 1);
    r = dp_trap_call(&s, brk, 0);
    printf("trap brk %d %s\n", r, dp_signal_name(s.signo));
    r = dp_trap_call(&s, readsNull, 0);
    printf("trap null %d %s %lx %lx\n", r, dp_signal_name(s.signo), (unsigned long)s.addr, (unsigned long)s.far);
    void *page = mmap(0, 16384, PROT_READ, MAP_ANON | MAP_PRIVATE, -1, 0);
    r = dp_trap_call(&s, writes, page);
    printf("trap readonly %d %s %d\n", r, dp_signal_name(s.signo), s.addr == (unsigned long)page);
    int inner = 5;
    r = dp_trap_call(&s, nested, &inner);
    printf("trap nested %d %d %d\n", r, s.returned, inner);
    struct sigaction now;
    sigaction(SIGILL, 0, &now);
    stack_t alt;
    sigaltstack(0, &alt);
    printf("after %d %d\n", now.sa_handler == mine, (alt.ss_flags & SS_DISABLE) != 0);
    r = dp_trap_call(&s, udf, 0);
    printf("trap again %d %s\n", r, dp_signal_name(s.signo));
    return 0;
}
"""


@tier("mac")
def check_the_device_probe_runner_goes_on_where_it_died() -> None:
    """The runner's plain C, built for the host: the run order, the progress file, where a launch goes on, and the traps.

    The device is not here, and a run of traps under Purple Emulator is a run
    that dies: Purple Emulator stops a session at an undefined instruction
    where the device raises SIGILL. So the runner writes what it has got to
    before each case and each step, and the next launch goes on after what
    died; what decides that is runner_core.c, and what catches a signal is
    trap.c, both plain C and built here for the host and run. A run of cases
    is the launch cases and then the running ones and never a trap case, and
    a run of traps the trap cases alone. The progress file reads back as it
    was written, a name kept on one line, and a file cut short or of another
    sort is no progress. A launch goes on only where the progress is of this
    bundle and this executable, its output is there and the case at its
    position is the one it names; then a death in a step is said under the
    step's name and the case runs again past it, a death before any step
    passes the case over, and a case that was over is followed by the next.
    The lines of cases since the last meta line are counted, a resume and a
    cut line not among them. A case that died in its second step says, over
    its two runs, each of its lines once and its steps but the one that died,
    which is said to have died. And the handler catches the host's SIGILL,
    SIGTRAP, SIGSEGV and SIGBUS, with where each came from, puts the
    floating-point control register, the handler it found and the alternate
    stack back, refuses a body inside a body, and catches again afterwards.
    """
    print("\nthe device probe's runner goes on where it died, and catches what a body raises")
    src = ROOT / "tools/devprobe/src"
    with tempfile.TemporaryDirectory() as d:
        tmp = Path(d)
        (tmp / "host.c").write_text(_DEVPROBE_HOST_PROGRAM)
        built = subprocess.run(["xcrun", "clang", "-std=c11", "-O1", "-Wall", "-Wextra", "-I", str(src),
                                str(tmp / "host.c"), str(src / "runner_core.c"), str(src / "trap.c"),
                                "-o", str(tmp / "host")], capture_output=True, text=True)
        check("runner_core.c and trap.c build for the host, with nothing said",
              (built.returncode, built.stderr.strip()[-2000:]), (0, ""))
        if built.returncode != 0:
            return
        out = subprocess.run([str(tmp / "host")], capture_output=True, text=True, timeout=60).stdout
    said = {}
    for line in out.splitlines():
        head, _, rest = line.partition(" ")
        if head in ("decide", "trap", "order"):
            sub, _, rest = rest.partition(" ")
            said[f"{head} {sub}"] = rest
        else:
            said[head] = rest
    check("a run of cases is the launch cases then the running ones, and a run of traps the trap cases",
          (said.get("order cases"), said.get("order traps")), ("1 4 0 3", "2"))
    check("the progress file is written as lines of a key and a value, a name kept on one line; it "
          "reads back; a file of another sort or cut short is no progress",
          (said.get("format"), said.get("parse"), said.get("refuse")),
          ("devprobe-progress 1|bundle jp.x.traps|uuid aa|position 1|entry example_traps|step 2|"
           "name example.trap.udf thumb|over 0|", "1 example_traps|2|example.trap.udf thumb|0", "0 0"))
    check("a launch goes on only where the progress was read, is this bundle's and this "
          "executable's, its output is there and its case is where it says",
          [said.get(f"decide {k}") for k in ("none", "unread", "nooutput", "bundle", "uuid", "moved")],
          ["1||0|-1|0||0", "1|the progress file could not be read|0|-1|0||0",
           "1|the output the progress was of is not there|0|-1|0||0",
           "1|the progress is another bundle's|0|-1|0||0", "1|the progress is another build's|0|-1|0||0",
           "1|the progress names a case this build does not run there|0|-1|0||0"])
    check("...then a death in a step is said under its name and the case goes on after it; one "
          "before any step passes the case over under its own name; a case over is followed by the next",
          [said.get(f"decide {k}") for k in ("instep", "beforesteps", "over")],
          ["0||1|2|1|example.trap.udf_thumb|1", "0||2|-1|1|example_traps|1", "0||2|-1|0||0"])

    def fnv(b: bytes) -> str:
        h = 0xCBF29CE484222325
        for x in b:
            h = ((h ^ x) * 0x100000001B3) & 0xFFFFFFFFFFFFFFFF
        return f"{h:016x}"

    check("the lines of cases since the last meta line are counted, a resume, an end and a cut line "
          "not among them; FNV-1a is Python's",
          (said.get("count"), said.get("fnv")), ("2", fnv(b"devprobe")))
    check("a case that died in its second step says each line once and each step but the one that "
          "died, which is said to have died, over its two runs",
          said.get("resumed"), "L0 S0 L1 died:S1 L2 S2 L3 ")
    check("the handler catches a body that returns, SIGILL with the pc in the body and FPCR put back, "
          "SIGTRAP, SIGSEGV of the null page and SIGBUS of a page that cannot be written",
          [said.get(f"trap {k}") for k in ("returns", "udf", "brk", "null", "readonly")],
          ["0 1", "0 0 SIGILL 1 1 0", "0 SIGTRAP", "0 SIGSEGV 10 10", "0 SIGBUS 1"])
    check("...refuses a body inside a body, puts back the handler and the alternate stack it found, "
          "and catches again",
          (said.get("trap nested"), said.get("after"), said.get("trap again")),
          ("0 1 -1", "1 1", "0 SIGILL"))


_DEVPROBE_SELECTION_PROGRAM = r"""
#include <stdio.h>
#include <string.h>
#include "runner_core.h"

static const char *const names[] = {"launch_a", "net_ifname_index", "fw_audio_hardware", "net_ifname_lists",
                                    "fw_audiosession_implicit_froma", "fw_audiosession_implicit_fromb",
                                    "example_traps", "fw_audiosession_rate_c"};
static const int phases[] = {0, 1, 1, 1, 3, 3, 2, 3};

static void order(const char *label, int traps, const char *only) {
    size_t out[8], passed = 99;
    const size_t n = dp_run_order_selected(phases, names, 8, traps, only, out, &passed);
    printf("order %s", label);
    for (size_t i = 0; i < n; i++) printf(" %zu", out[i]);
    printf(" |%zu\n", passed);
}

static void query(const char *label, const char *q) {
    char out[64];
    const int found = dp_only_from_query(q, out, sizeof out);
    printf("query %s %d|%s\n", label, found, out);
}

int main(void) {
    size_t plain[8];
    const size_t n = dp_run_order(phases, 8, 0, plain);
    printf("order plain");
    for (size_t i = 0; i < n; i++) printf(" %zu", plain[i]);
    printf("\n");
    order("all", 0, NULL);
    order("empty", 0, "");
    order("traps", 1, NULL);
    order("net", 0, "net.ifname");
    order("netindex", 0, "net.ifname.index");
    order("underscores", 0, "net_ifname_lists");
    order("froma", 0, "fw.audiosession.implicit.froma");
    order("implicit", 0, "fw.audiosession.implicit");
    order("fwaudio", 0, "fw.audio");
    order("launch", 0, "launch");
    order("nothing", 0, "nothing");
    order("trapsasked", 1, "example");
    order("trapsalone", 1, "fw.audiosession");
    printf("selected %d %d %d %d %d\n", dp_name_selected("net_ifname_index", "net.ifname"),
           dp_name_selected("net.ifname.x", "net_ifname"), dp_name_selected("net_ifname", "net.ifname.index"),
           dp_name_selected("abc", ""), dp_name_selected("abc", NULL));
    query("plain", "only=fw.audiosession.implicit.froma");
    query("among", "?a=1&only=net%2Eifname&b=2");
    query("none", "a=1");
    query("emptyvalue", "only=");
    query("fragment", "only=x#only=y");
    query("lookalike", "onlyx=1&only=y");
    query("badescape", "only=a%zzb%4");
    query("null", NULL);
    char stem[64];
    dp_only_stem("fw.audiosession/x y-1_2", stem, sizeof stem);
    printf("stem %s\n", stem);
    return 0;
}
"""


@tier("mac")
def check_the_device_probe_runs_the_cases_a_launch_asks_for() -> None:
    """A launch of the measurement app runs the cases it asks for by name, and a case of a launch of its own runs only so.

    Some answers are of the state a process starts in and each step changes
    for good: whether AVAudioSession made the audio session's C API ready
    before AudioSessionInitialize was called is lost once anything has called
    either. So a case may be a DP_ALONE_CASE, which no run of every case
    runs, and a launch may ask for cases by name -- `devprobe://?only=NAME`
    on the device, the first line of Documents/devprobe-only where nothing
    opens a URL, as Purple Emulator's autolaunch does not. What decides is
    runner_core.c, built here for the host and run: a name is asked for
    where the case's function's begins with it, a '.' read as '_', so that
    the lines' own names reach their case; a run of every case is the launch
    and running cases alone, as before; a run that asked is the launch cases
    asked for and then the running ones, and where a case of its own launch
    is among them, that case, the first, alone, with how many others were
    passed over; a build of traps runs trap cases alone either way. The
    query's value is %-decoded and a fragment ends it, and the name goes
    into the files' names with anything but letters, digits, '.', '-' and
    '_' made '_'. The app hands the launch URL to the runner, which reads
    the file where the URL asks nothing, names its files apart, says what
    was asked in the meta line and removes the file at the run's end; every
    case of its own launch says its lines under its own name, so that the
    name a line has asks for its case. compare.py does not lay a run of some
    cases beside a run of others, or of every case.
    """
    print("\nthe device probe runs the cases a launch asks for, and a case of its own launch alone")
    src = ROOT / "tools/devprobe/src"
    with tempfile.TemporaryDirectory() as d:
        tmp = Path(d)
        (tmp / "select.c").write_text(_DEVPROBE_SELECTION_PROGRAM)
        built = subprocess.run(["xcrun", "clang", "-std=c11", "-O1", "-Wall", "-Wextra", "-I", str(src),
                                str(tmp / "select.c"), str(src / "runner_core.c"), "-o", str(tmp / "select")],
                               capture_output=True, text=True)
        check("runner_core.c builds for the host with the selection, with nothing said",
              (built.returncode, built.stderr.strip()[-2000:]), (0, ""))
        if built.returncode != 0:
            return
        out = subprocess.run([str(tmp / "select")], capture_output=True, text=True, timeout=60).stdout
    said = {}
    for line in out.splitlines():
        head, _, rest = line.partition(" ")
        if head in ("order", "query"):
            sub, _, rest = rest.partition(" ")
            said[f"{head} {sub}"] = rest
        else:
            said[head] = rest
    check("a run of every case is the launch cases and then the running ones, and no case of its own "
          "launch; a build of traps runs its trap cases",
          [said.get(f"order {k}") for k in ("plain", "all", "empty", "traps")],
          ["0 1 2 3", "0 1 2 3 |0", "0 1 2 3 |0", "6 |0"])
    check("a run that asked is the cases whose functions' names begin with what it asked, a '.' "
          "read as '_'",
          [said.get(f"order {k}") for k in ("net", "netindex", "underscores", "launch", "nothing")],
          ["1 3 |0", "1 |0", "3 |0", "0 |0", "|0"])
    check("...a case of its own launch, asked for, runs alone, the first of them, and the others asked "
          "for are counted as passed over",
          [said.get(f"order {k}") for k in ("froma", "implicit", "fwaudio")],
          ["4 |0", "4 |1", "4 |3"])
    check("...and a build of traps runs the trap cases asked for, never a case of its own launch",
          [said.get(f"order {k}") for k in ("trapsasked", "trapsalone")], ["6 |0", "|0"])
    check("a '.' asked for is a '_' in a name and not the other way round; a longer name is not "
          "asked for by a shorter function's; nothing asked is no case",
          said.get("selected"), "1 0 0 0 0")
    check("only= is read from a query, a leading '?' and the other parameters passed over, %-decoded "
          "where it is a byte, ended by a fragment; an empty one or none is nothing",
          [said.get(f"query {k}") for k in ("plain", "among", "none", "emptyvalue", "fragment", "lookalike",
                                            "badescape", "null")],
          ["1|fw.audiosession.implicit.froma", "1|net.ifname", "0|", "0|", "1|x", "1|y", "1|a%zzb%4", "0|"])
    check("what was asked goes into the files' names with anything but letters, digits, '.', '-' "
          "and '_' made '_'", said.get("stem"), "fw.audiosession_x_y-1_2")

    main_m = read_source("tools/devprobe/src/main.m")
    runner = read_source("tools/devprobe/src/runner.m")
    check("the app hands the URL it was launched with to the runner, which reads Documents/devprobe-only "
          "where it asks nothing, names its files after what was asked, says it in the meta line and "
          "removes the file at the run's end",
          ("UIApplicationLaunchOptionsURLKey" in main_m and "DPOpenOutput([url isKindOfClass:" in main_m,
           'stringByAppendingPathComponent:@"devprobe-only"' in runner,
           'stringByAppendingFormat:@"-only-%s", tail' in runner,
           'DPJStr(@"only"), DPJStr(gOnly)' in runner and 'DPJStr(@"entries")' in runner,
           "if (gOnlyFile) unlink(gOnlyFile.fileSystemRepresentation);" in runner),
          (True, True, True, True, True))
    unnamed = []
    for src_file in sorted((ROOT / "tools/devprobe/cases").glob("*.m")):
        text = src_file.read_text()
        for fn in re.findall(r"(?m)^DP_ALONE_CASE\((\w+), \w+\)", text):
            if f'@"{fn.replace("_", ".")}' not in text:
                unnamed.append(fn)
    check("every case of a launch of its own says its lines under its function's name with dots, so "
          "that a line's name asks for its case", unnamed, [])

    meta = ('{"meta":"devprobe","format":3,"bundle":"jp.i4m1k0su.devprobe","runs":"cases","sdk":"9.0",'
            '"system":"S","machine":"M","files":[]')
    a = '{"case":"net.ifname.if_nametoindex.en0","kind":"device","value":{"index":2,"errno":0},"ok":true}'
    files = {
        "asked.jsonl": "\n".join([meta + ',"only":"net.ifname"}', a, '{"done":1}']) + "\n",
        "asked-too.jsonl": "\n".join([meta + ',"only":"net.ifname"}', a, '{"done":1}']) + "\n",
        "other.jsonl": "\n".join([meta + ',"only":"net"}', a, '{"done":1}']) + "\n",
        "every.jsonl": "\n".join([meta + "}", a, '{"done":1}']) + "\n",
    }
    with tempfile.TemporaryDirectory() as d:
        tmp = Path(d)
        for name, body in files.items():
            (tmp / name).write_text(body)
        same = _devprobe_compare(tmp, "asked.jsonl", "asked-too.jsonl")
        other = _devprobe_compare(tmp, "asked.jsonl", "other.jsonl")
        every = _devprobe_compare(tmp, "asked.jsonl", "every.jsonl")
    check("compare.py: two runs that asked for the same cases are compared and said to have asked; "
          "runs that asked for others, or one of every case, are different runs",
          (same[0], "a run of cases asking for net.ifname alone" in same[1], other[0],
           "the device's asked for net.ifname, the emulator's for net" in other[1], every[0],
           "the emulator's for every case" in every[1]),
          (0, True, 1, True, 1, True))


@tier("mac")
def check_the_device_probe_cpu_tables_encode_what_they_say() -> None:
    """The processor's tables in tools/devprobe/cases/tables/ assemble, are the instructions they name, and are the functions their cases ask for.

    The cases of the processor (cases/cpu_*.m) run instructions made from
    tables (cpu_*.py): hundreds of integer and floating-point instructions
    by their mnemonics, and the forms today's assembler refuses -- the
    writebacks the architecture calls UNPREDICTABLE, an immediate with a
    rotation the assembler would not choose -- as words made by
    _cpu_enc.py's encoders. A word with a field one bit off is another
    instruction, run on the device and under Purple Emulator alike, and the
    two agreeing on it says nothing; and a case that asks for a function by
    a name no table has says only that it skipped it. So each table is
    assembled here (as build.py assembles it, with VFPv4, NEON and the
    divide) with nothing said, llvm-objdump reads every instruction of
    every function back (a function that changes state in its middle apart,
    which one triple cannot read), each word a table gives by its encoding
    disassembles to the instruction its EXPECT names, every function the
    cases look up by name -- the instructions cpu_integer.m runs again with
    Q set, cpu_traps.m's traps and unaligned accesses, cpu_vfp.m's write of
    FPSCR -- is in its table, and every floating-point function's shape is
    one cpu_vfp.m knows how to feed.
    """
    print("\nthe device probe's processor tables encode what they say")
    import importlib.util
    sys.path.insert(0, str(ROOT / "tools/devprobe"))
    sys.path.insert(0, str(ROOT / "tools/devprobe/cases/tables"))
    import asmgen
    from _cpu_enc import normalize
    dp = _devprobe_build()
    tables = ROOT / "tools/devprobe/cases/tables"
    cases = ROOT / "tools/devprobe/cases"
    stems = sorted(p.stem for p in tables.glob("cpu_*.py"))

    def module(stem: str):
        spec = importlib.util.spec_from_file_location(f"devprobe_cpu_{stem}", tables / f"{stem}.py")
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        return mod

    def bodies(listing: str) -> dict[str, list[str]]:
        out: dict[str, list[str]] = {}
        current = None
        for line in listing.splitlines():
            m = re.match(r"^[0-9a-f]+ <(_dpgen_\w+)>:", line)
            if m:
                current = out.setdefault(m.group(1), [])
                continue
            m = re.match(r"^\s+[0-9a-f]+:\s+(.*)$", line)
            if m and current is not None:
                current.append(normalize(m.group(1)))
        return out

    names: dict[str, set[str]] = {}
    said, unread, wrong, expected = [], [], [], 0
    with tempfile.TemporaryDirectory() as d:
        tmp = Path(d)
        for stem in stems:
            mod = module(stem)
            fns = list(mod.FUNCTIONS)
            names[stem] = {fn.name for fn in fns}
            asm, _ = asmgen.generate(stem, fns)
            (tmp / f"{stem}.S").write_text(asm)
            made = subprocess.run(["xcrun", "clang", *dp.ASFLAGS, "-isysroot", str(dp.sdk_path()), "-c",
                                   str(tmp / f"{stem}.S"), "-o", str(tmp / f"{stem}.o")],
                                  capture_output=True, text=True)
            if made.returncode or made.stderr.strip():
                said.append((stem, made.returncode, made.stderr.strip()[-300:]))
                continue
            read = {state: bodies(subprocess.run(
                        ["xcrun", "llvm-objdump", "-d", "--no-show-raw-insn", f"--triple={triple}-apple-ios",
                         "--mattr=+vfp4,+neon,+hwdiv,+hwdiv-arm", str(tmp / f"{stem}.o")],
                        capture_output=True, text=True).stdout)
                    for state, triple in (("arm", "armv7"), ("thumb", "thumbv7"))}
            for fn in fns:
                body = read[fn.state].get(f"_dpgen_{stem}_{fn.name}", [])
                mixed = any(line.strip() in (".arm", ".thumb") for line in fn.body)
                if not body or (not mixed and any("<unknown>" in line for line in body)):
                    unread.append(f"{stem}.{fn.name}")
                for text in getattr(mod, "EXPECT", {}).get(fn.name, []):
                    expected += 1
                    if normalize(text) not in body:
                        wrong.append((f"{stem}.{fn.name}", normalize(text)))
    check("each processor table assembles with nothing said, and llvm-objdump reads every instruction "
          "of every function",
          (len(stems) >= 9, said, unread), (True, [], []))
    check("...and every word a table gives by its encoding is the instruction it says it is",
          (expected > 50, wrong), (True, []))

    integer = (cases / "cpu_integer.m").read_text()
    q = re.search(r"kQNames\[\] = \{(.*?)\};", integer, re.S)
    q_names = [f"{s}_{n}" for n in re.findall(r'"(\w+)"', q.group(1) if q else "") for s in "at"]
    traps = (cases / "cpu_traps.m").read_text()
    trap_names = set(re.findall(r'"((?:ua|mrc|mcr|tpidrurw|vmrs|vec|undef|bkpt)_\w+|swpb?)"', traps))
    vfp = (cases / "cpu_vfp.m").read_text()
    known = set(re.findall(r'strcmp\(shape, "(\w+)"\)', vfp)) | {"e"}

    def shape(name: str) -> str:
        s = name.split("_", 1)[0]
        return s[:-1] if s.endswith("r") else s

    unfed = sorted(fn for stem in ("cpu_vfp", "cpu_neon") for fn in names.get(stem, ())
                   if fn != "fpscr_write_read" and shape(fn) not in known and not shape(fn).startswith("z"))
    check("every function the cases ask for by name is in its table, and every floating-point "
          "function's shape is one cpu_vfp.m feeds",
          (len(q_names) > 10, sorted(set(q_names) - names.get("cpu_alu", set())),
           len(trap_names) > 30, sorted(trap_names - names.get("cpu_trap", set())),
           "fpscr_write_read" in names.get("cpu_vfp", set()), unfed),
          (True, [], True, [], True, []))


@tier("mac")
def check_the_rust_core_is_linked_and_nothing_chooses_a_part() -> None:
    """m32run links the one Rust static library, and no variable says which parts run in it.

    The compute-only parts of the core moved to Rust a part at a time, and
    the C++ of a part stood beside it until the move was over, chosen by one
    variable, IOS32_RUST_CORE. Every part's C++ is deleted now, and the
    switch with it. One library carries all of the Rust -- a Rust static
    library holds the standard library, so a second one in the same
    executable defines it twice. `m32run --rust` prints the library's ABI
    version beside the one its headers were written for, and nothing else:
    there are no parts to list.
    """
    print("\nthe Rust core is linked, and nothing chooses a part")

    def said(binary) -> tuple[int, list[str], str]:
        r = subprocess.run([str(binary), "--rust"], capture_output=True, text=True)
        return r.returncode, r.stdout.splitlines(), r.stderr.strip()

    core = (ROOT / "core/include/ios32/rust/core.h").read_text()
    lib = (ROOT / "rust/crates/ios32-core/src/lib.rs").read_text()
    header_version = re.search(r"#define IOS32_RUST_ABI_VERSION (\d+)u\n", core)
    rust_version = re.search(r"pub const ABI_VERSION: u32 = (\d+);\n", lib)
    check("the header and the library are written for the same ABI version",
          (header_version and header_version[1]) == (rust_version and rust_version[1])
          and header_version is not None, True)
    line = "rust core ABI {0}, headers {0}".format(header_version[1] if header_version else "?")
    check("the library answers with that version, and m32run says so and nothing else",
          said(M32RUN), (0, [line], ""))
    if M32RUN_JIT.exists():
        check("...m32run-jit the same", said(M32RUN_JIT), (0, [line], ""))

    # One static library, and every host tool that could hold a moved part
    # links it.
    manifests = sorted((ROOT / "rust/crates").glob("*/Cargo.toml"))
    check("one crate of the workspace is a static library, and it is ios32-core",
          [m.parent.name for m in manifests if "staticlib" in m.read_text()], ["ios32-core"])
    check("...and none is a dynamic one",
          [m.parent.name for m in manifests if re.search(r"dylib", m.read_text())], [])
    mk = (ROOT / "Makefile").read_text()

    def rule(target: str) -> str:
        i = mk.index("\n$(BUILD)/" + target + ":")
        return mk[i:mk.index("\n\n", i)]

    check("m32run, glslc and pvrtc_check depend on the library and link it",
          ["$(RUST_LIB)" in rule("m32run").splitlines()[1] and "$^" in rule("m32run"),
           rule("glslc").count("$(RUST_LIB)"), rule("pvrtc_check").count("$(RUST_LIB)")],
          [True, 2, 2])
    lib_rule = mk[mk.index("\n$(RUST_LIB): FORCE\n"):]
    lib_rule = lib_rule[:lib_rule.index("\n\n")]
    check("the library is cargo's to bring up to date, from the lock file",
          ("build $(CARGO_FLAGS) --release --target $(RUST_HOST) -p ios32-core" in lib_rule,
           "CARGO_FLAGS = --locked --manifest-path rust/Cargo.toml\n" in mk,
           "CARGO_RUN   = $(CARGO)\n" in mk),
          (True, True, True))
    # The crates the workspace uses are cargo's to fetch, as the lock file pins
    # them, and not the repository's to carry: nothing vendored, no source
    # replaced, and every one of them named in the lock with the checksum a
    # download is held to. The app's build fetches as the Makefile's does, and
    # neither keeps rustup from installing the toolchain rust-toolchain.toml
    # names.
    config = (ROOT / ".cargo/config.toml").read_text()
    lock = (ROOT / "rust/Cargo.lock").read_text()
    project = (ROOT / "ios32.xcodeproj/project.pbxproj").read_text()
    registry = re.findall(r'\[\[package\]\]\nname = "([^"]+)"\nversion = "[^"]+"\n'
                          r'source = "registry\+https://github.com/rust-lang/crates.io-index"\n'
                          r'checksum = "[0-9a-f]{64}"\n', lock)
    check("no crate is carried in the repository: cargo fetches each, held to the lock's checksum",
          ((ROOT / "rust/vendor").exists(), "[source." in config, sorted(registry)),
          (False, False, ["adler2", "cfg-if", "crc32fast", "miniz_oxide"]))
    check("...and both builds let cargo fetch and rustup install: --locked, and no --offline",
          ("cargo build --locked --release --target" in project,
           [w for w in ("--offline", "RUSTUP_AUTO_INSTALL") if w in mk or w in project]),
          (True, []))
    profile = (ROOT / "rust/Cargo.toml").read_text()
    profile = profile[profile.index("[profile.release]"):]
    check("a panic in it aborts and unwinds through no C++ frame", 'panic = "abort"' in profile, True)


@tier("mac")
def check_the_ipa_reader_is_rust_behind_the_same_door() -> None:
    """ios32_unzip_extract is the one door, and its callers call it.

    The reader of an .ipa is rust/crates/ios32-unzip: the zip container read
    by hand, inflate through miniz_oxide, CRC-32 through crc32fast. What
    CoreFoundation answers -- a name composed and folded, the executable an
    Info.plist names, asked only of an archive with a damaged member or two
    spellings of one path -- it asks CoreFoundation itself
    (src/foundation.rs), with the same functions and arguments the C++ door
    used to answer its callbacks with. That door (core/src/unzip.cpp,
    ios32/unzip.h) is deleted: the callers call ios32_unzip_extract, once an
    archive, read the result it answers and free it, and nothing is called
    back but their progress. The words of an OS error are strerror's, put
    after the detail by the C ABI, so a refusal reads as the C++ reader's
    did: held here for the three a record of trees cannot reach, an archive
    that is not there, a destination that cannot be written and a file where
    a directory has to go.
    """
    print("\nthe .ipa reader is Rust behind the same door")
    import zipfile

    abi = read_source("core/include/ios32/rust/unzip.h")
    callers = {rel: read_source(rel) for rel in ("core/host/guest_runtime.mm", "core/host/m32run.cpp")}
    check("the door is the library's: each caller calls it once and frees what it answered",
          {rel: (text.count("ios32_unzip_extract("), text.count("ios32_unzip_result_free("))
           for rel, text in callers.items()},
          {"core/host/guest_runtime.mm": (1, 1), "core/host/m32run.cpp": (2, 3)})
    check("...whose result is the whole of what came of an archive, and nothing is called back but the progress",
          ("const Ios32UnzipResult* ios32_unzip_extract(const char* ipa, const char* dest,\n"
           "                                            void (*progress)(void* ctx, float fraction),\n"
           "                                            void* ctx);" in abi,
           "IOS32_UNZIP_ITEM_" in abi, "Ios32UnzipHost" in abi), (True, False, False))
    found = (ROOT / "rust/crates/ios32-unzip/src/foundation.rs").read_text()
    check("CoreFoundation is asked by the reader, as the C++ asked it",
          ("        CFStringNormalize(ms, NORMALIZATION_FORM_C);\n        if fold {\n"
           "            CFStringFold(ms, COMPARE_CASE_INSENSITIVE, ptr::null());\n" in found,
           "CFPropertyListCreateWithData(ptr::null(), data.0, PROPERTY_LIST_IMMUTABLE, ptr::null_mut(), ptr::null_mut())"
           in found,
           "if unsafe { CFStringGetCString(s, buf.as_mut_ptr().cast(), max, UTF8) } == 0 {" in found),
          (True, True, True))
    core_rs = (ROOT / "rust/crates/ios32-core/src/unzip.rs").read_text()
    words_rs = (ROOT / "rust/crates/ios32-core/src/strerror.rs").read_text()
    check("the words of an OS error are strerror's, put after the detail, read through strerror_r into a buffer "
          "of the call's own",
          ("            detail.extend_from_slice(b\": \");\n" in core_rs,
           "        detail.extend_from_slice(&strerror::words(errno));\n" in core_rs,
           "    unsafe { strerror_r(errno, buf.as_mut_ptr().cast::<c_char>(), buf.len()) };\n" in words_rs,
           "strerror(" in core_rs), (True, True, True, False))

    crate = ROOT / "rust/crates/ios32-unzip"
    manifest = (crate / "Cargo.toml").read_text()
    sources = {f.name: f.read_text() for f in sorted((crate / "src").glob("*.rs"))}
    code = "".join(re.sub(r"//[^\n]*", "", text) for name, text in sources.items() if name != "tests.rs")
    check("the crate depends on miniz_oxide and crc32fast and nothing else",
          manifest[manifest.index("[dependencies]"):].split(),
          ["[dependencies]", "miniz_oxide.workspace", "=", "true", "crc32fast.workspace", "=", "true"])
    reader = "".join(re.sub(r"//[^\n]*", "", text) for name, text in sources.items()
                     if name not in ("tests.rs", "foundation.rs"))
    check("...asks CoreFoundation only in foundation.rs, and calls one C function besides: close, for what it "
          "answers",
          (sorted(set(re.findall(r"CoreFoundation|CFString|libc::", reader))),
           re.findall(r"unsafe extern \"C\" \{\s*fn (\w+)", reader), reader.count("unsafe {"),
           re.findall(r"#\[link\(name = \"(\w+)\"", code)),
          ([], ["close"], 1, ["CoreFoundation"]))
    member = sources["member.rs"]
    check("inflate writes into a room that is no ring, so a distance too far back is refused as zlib refuses it",
          ("const FLAGS: u32 = TINFL_FLAG_HAS_MORE_INPUT | TINFL_FLAG_USING_NON_WRAPPING_OUTPUT_BUF;" in member
           and "decompress(self.state, next, self.room, self.pos, Self::FLAGS);" in member,
           "self.room.copy_within(self.pos - WINDOW.., 0);" in member,
           "const ROOM: usize = WINDOW + 4 * CHUNK;" in member), (True, True, True))
    check("...and a length the archive gives is never allocated on its word",
          (sources["extract.rs"].count("central.try_reserve_exact(len)"),
           "const MAX_CENTRAL_DIRECTORY: u64 = 64 << 20;" in sources["zip.rs"],
           "self.bytes.try_reserve(p.len()).map_err(|_| Errno::ENOMEM)?;" in member), (1, True, True))

    def refusal(ipa: Path, dest: Path) -> str:
        r = subprocess.run([str(M32RUN), "--unzip", str(ipa), str(dest)], capture_output=True, text=True)
        out = re.sub(r"\033\[[0-9;]*m", "", r.stdout + r.stderr)
        m = re.search(r"unzip failed: (.*)", out)
        return m.group(1).strip() if m else out.strip()

    with tempfile.TemporaryDirectory() as tmp:
        t = Path(tmp)
        check("an archive that is not there is refused in strerror's words",
              refusal(t / "none.ipa", t / "none"), "not-a-zip No such file or directory")
        ipa = t / "x.ipa"
        with zipfile.ZipFile(ipa, "w") as z:
            z.writestr("Payload/X.app/sub/Info.plist", "x")
            z.writestr("Payload/X.app/Info.plist", "x")
        dest = t / "closed"
        dest.mkdir()
        dest.chmod(0o555)
        said = refusal(ipa, dest)
        dest.chmod(0o755)
        check("...and so is a destination that cannot be written",
              said, "write-failed could not make sub/Info.plist: Permission denied")
        (t / "file").mkdir()
        (t / "file" / "sub").write_bytes(b"in the way")
        check("...and a file where a directory has to go",
              refusal(ipa, t / "file"), "write-failed could not create sub/Info.plist: Not a directory")


def without_macro_definitions(code: str) -> str:
    """`code` without its `#define` lines, a line continued with a backslash taken with the next.

    A macro declares no function: interpreter.h makes each line of
    interpreter_layout.def a static_assert with two of them, whose bodies name
    static_assert and offsetof.
    """
    return re.sub(r"^[ \t]*#[ \t]*define\b(?:[^\n]*\\\n)*[^\n]*", "", code, flags=re.M)


def rust_abi_names() -> tuple[dict[str, str], dict[str, str], list[str]]:
    """The ios32_ functions the Rust headers declare, the ones the crates export, and what is out of shape."""
    odd: list[str] = []
    declared: dict[str, str] = {}
    for h in sorted((ROOT / "core/include/ios32/rust").glob("*.h")):
        text = h.read_text()
        code = without_macro_definitions(re.sub(r"//[^\n]*", "", text))
        if 'extern "C" {' not in code or "#ifdef __cplusplus" not in code or "#pragma once" not in code:
            odd.append(f"{h.name}: no extern \"C\" guard")
        # A name before `(*` is the type a pointer to a function returns, in
        # a struct of callbacks, and declares no function.
        for m in re.finditer(r"\b(\w+)\s*\((?!\*)", code):
            name = m[1]
            if name in ("defined", "sizeof"):
                continue
            if not name.startswith("ios32_"):
                odd.append(f"{h.name}: {name} is not named ios32_")
            elif name in declared:
                odd.append(f"{h.name}: {name} is declared twice")
            else:
                declared[name] = h.name
    exported: dict[str, str] = {}
    for rs in sorted((ROOT / "rust/crates").rglob("*.rs")):
        text = rs.read_text()
        rel = str(rs.relative_to(ROOT / "rust/crates"))
        found = re.findall(r'#\[unsafe\(no_mangle\)\]\n\s*pub (?:unsafe )?extern "C" fn (\w+)\(', text)
        # Anything exported another way would be a name no header answers for.
        if len(found) != len(re.findall(r"no_mangle|export_name", re.sub(r"//[^\n]*", "", text))):
            odd.append(f"{rel}: an export that is not `#[unsafe(no_mangle)] pub extern \"C\" fn`")
        for name in found:
            if not name.startswith("ios32_"):
                odd.append(f"{rel}: {name} is not named ios32_")
            if name in exported:
                odd.append(f"{rel}: {name} is exported twice")
            exported[name] = rel
    return declared, exported, odd


@tier("anywhere")
def check_the_kinds_the_rust_abi_answers_are_enums_with_the_headers_numbers() -> None:
    """A status or a kind crosses the Rust ABI as a number, and is an enum on the Rust side of it.

    The headers under core/include/ios32/rust name what a function answers or
    a callback is handed in anonymous enums, and the Rust that answers wrote
    the same numbers as integer constants of its own: nothing held the two
    lists to each other but the differentials that happened to reach each
    value, and a match on the number could leave one out. They are
    `#[repr]` enums now, made of the reader's own types where the call
    returns, and each number is held three ways: a const assert beside the
    Rust enum, a static_assert in the C++ that reads the header's name, and
    here, the header's list against the enum's, name for name.
    """
    print("\nthe kinds the Rust ABI answers are enums with the headers' numbers")
    # enum: its header, how its names begin there (and how they do not), the
    # Rust file, the integer it is, the C++ that holds the header's side, and
    # what answers or carries it.
    kinds = {
        "Ios32UnzipStatus": ("unzip.h", r"IOS32_UNZIP_", "unzip.rs", "i32", "core/host/guest_runtime.mm",
                             "    pub status: Ios32UnzipStatus,"),
        "Ios32GuestMemoryMapped": ("guest_memory.h", r"IOS32_GUEST_MEMORY_", "guest_memory.rs", "u32", "core/src/guest_memory.cpp",
                           ") -> Ios32GuestMemoryMapped {"),
        "Ios32MachoStatus": ("macho.h", r"IOS32_MACHO_(?!STARTS_)", "macho.rs", "u32",
                             "core/src/lower/macho.cpp", ") -> Ios32MachoStatus {"),
        "Ios32LowerStatus": ("lower.h", r"IOS32_LOWER_CODE_", "lower.rs", "u32", "core/src/lower/macho.cpp",
                             "    pub status: Ios32LowerStatus,"),
        "Ios32InterpreterStep": ("interpreter.h", r"IOS32_STEP_", "interpreter.rs", "u32", "core/src/interpreter.cpp",
                            ") -> Ios32InterpreterStep {"),
        "Ios32DhShared": ("dh.h", r"IOS32_DH_", "dh.rs", "u32", "core/src/bridge/libc_bridge.mm",
                          ") -> Ios32DhShared {"),
    }
    # How many names a list has at the least, where it is not three.
    least: dict[str, int] = {}
    for enum, (header, prefix, rs_name, integer, cxx_path, carried) in kinds.items():
        h = re.sub(r"//[^\n]*", "", (ROOT / "core/include/ios32/rust" / header).read_text())
        named = [(name, int(n)) for name, n in re.findall(rf"\b{prefix}(\w+) = (\d+),", h)]
        rs = (ROOT / "rust/crates/ios32-core/src" / rs_name).read_text()
        m = re.search(rf"#\[repr\({integer}\)\]\n#\[derive\([^\n]*\)\]\npub enum {enum} \{{\n(.*?)\n\}}\n", rs, re.S)
        body = re.sub(r"//[^\n]*", "", m[1]) if m else ""
        variants = re.findall(r"^    (\w+) = (\d+),$", body, re.M)
        check(f"{enum} is the header's list, name for name and number for number",
              [(re.sub(r"(?<!^)(?=[A-Z])", "_", v).upper(), int(n)) for v, n in variants],
              named if len(named) >= least.get(enum, 3) else None)
        cxx = read_source(cxx_path)
        prefix_text = prefix.split("(")[0]
        check(f"...each number held by a const assert beside it and a static_assert in {cxx_path}",
              ([v for v, n in variants if f"{enum}::{v} as {integer} == {n}" not in rs],
               [name for name, n in named if f"{prefix_text}{name} == {n}" not in cxx],
               f'"{enum} has these numbers");' in cxx), ([], [], True))
        check("...and it is what the function answers or the callback is handed",
              carried in rs, True)
    rs = {name: (ROOT / "rust/crates/ios32-core/src" / name).read_text()
          for name in ("unzip.rs", "guest_memory.rs", "macho.rs", "image.rs", "lower.rs")}
    check("no kind is left an integer constant on the Rust side",
          [name for name, text in rs.items()
           if re.search(r"const (?:ITEM_\w+|OK|MAPPED|NOT_RESERVED|ESCAPES|NOTHING|IOS32_MACHO_\w+|LOWERED|"
                        r"NOT_MINE|MINE): [iu]32", text)],
          [])
    check("a refusal's status becomes the ABI's by a match that names every one",
          ("impl From<Status> for Ios32UnzipStatus {" in rs["unzip.rs"],
           "                refusal.status().into(),\n" in rs["unzip.rs"],
           "        MapOutcome::NotReserved => Ios32GuestMemoryMapped::NotReserved,\n" in rs["guest_memory.rs"],
           "    match e {\n        Error::Refused(_) => Ios32MachoStatus::Refused,\n"
           "        Error::Guarded(_) => Ios32MachoStatus::Guarded,\n    }\n" in rs["macho.rs"]),
          (True, True, True, True))


@tier("anywhere")
def check_every_rust_abi_function_is_declared_and_defined() -> None:
    """Each function the Rust headers declare is one the crates export by that name, and back.

    The headers under core/include/ios32/rust are written by hand, so nothing
    but this holds them to the Rust: a function declared and not exported is a
    link error only where something calls it, and one exported and not
    declared is called by nobody or, worse, declared again somewhere by hand.
    Names only -- the arguments are held by the differential checks each part
    has -- and every one begins ios32_, in a header with an extern "C" guard,
    exported as `#[unsafe(no_mangle)] pub extern "C" fn` and no other way. All
    of them are in ios32-core, the one crate that is the library.
    """
    print("\nevery function of the Rust ABI is declared in a header and exported by a crate")
    declared, exported, odd = rust_abi_names()
    check("the headers and the exports are all in shape", odd, [])
    macros = ("#define A 1\n#define B(S, N) \\\n    static_assert(sizeof(S) == N, \"\");\n"
              "  # define C(x) offsetof(x, y)\nint ios32_after(void);\n")
    check("...a macro's definition, continued lines too, declares nothing, and what follows it does",
          re.findall(r"\b(\w+)\s*\(", without_macro_definitions(macros)), ["ios32_after"])
    interpreter_h = re.sub(r"//[^\n]*", "", read_source("core/include/ios32/rust/interpreter.h"))

    def not_ios32(code: str) -> list[str]:
        return [name for name in re.findall(r"\b(\w+)\s*\((?!\*)", code)
                if not name.startswith("ios32_") and name not in ("defined", "sizeof")]

    check("...and interpreter.h's layout macros are definitions it reads past",
          (not_ios32(interpreter_h), not_ios32(without_macro_definitions(interpreter_h))),
          (["IOS32_LAYOUT_SIZE", "static_assert", "IOS32_LAYOUT_FIELD", "static_assert", "offsetof"], []))
    check("there is an ABI at all", "ios32_rust_abi_version" in declared, True)
    check("every function a header declares is exported",
          sorted(set(declared) - set(exported)), [])
    check("...and every exported function is declared in a header",
          sorted(set(exported) - set(declared)), [])
    check("...all of them by the one crate that is the library",
          sorted({rel.split("/")[0] for rel in exported.values()}), ["ios32-core"])


@tier("local")
def check_the_jit_is_in_m32run_jit_and_in_nothing_else() -> None:
    """Of the harness, the block JIT is linked into build/m32run-jit, and m32run has no symbol of it.

    The JIT was a measurement the harness kept.
    m32run carried it all the same -- core/src/jit.cpp among its objects, and
    with it the two libSystem calls only a JIT makes -- so "not in the default
    harness" was a sentence in a comment. It is a second binary now: m32run-jit
    is m32run with jit.cpp and with two files compiled again under
    -DIOS32_JIT=1: m32run.cpp, which is the one place the JIT's arms are
    turned on, and interpreter.cpp, whose slices have a JIT to run in only
    there. The symbols are read both ways (`make jit-check`), and an arm of
    the JIT's asked of m32run says where it is. The app has the JIT where it
    is built with one, by a build setting that is 0 in the project: the Xcode
    project lists the two files, which are whole under the macro, and hands
    every file the macro as that setting has it
    (check_the_apps_build_has_the_jit_under_one_number).
    """
    print("\nthe JIT is in m32run-jit and in nothing else")
    check("build/m32run-jit is there and no older than what it is built from",
          m32run_jit_is_stale(), "")
    r = subprocess.run(["make", "jit-check"], cwd=ROOT, capture_output=True, text=True)
    said = r.stdout + r.stderr
    if r.returncode != 0:
        print(said[-2000:])
    check("make jit-check passes", (r.returncode, "jit-check: all good" in said), (0, True))

    def symbols(binary) -> list[str]:
        out = subprocess.run(["nm", str(binary)], capture_output=True, text=True).stdout
        return [line.split()[-1] for line in out.splitlines() if "jit" in line.lower()]
    check("m32run has no symbol with jit in its name", symbols(M32RUN), [])

    with_jit = symbols(M32RUN_JIT) if M32RUN_JIT.exists() else []
    check("m32run-jit has the emitter, which is the Rust one and the only one, and the two calls that make memory "
          "executable",
          ("_ios32_jit_emit" in with_jit and "_ios32_jit_run" in with_jit
           and any(s.startswith("__ZN5ios326addJit") for s in with_jit),
           "_pthread_jit_write_protect_np" in with_jit, "_sys_icache_invalidate" in
           subprocess.run(["nm", str(M32RUN_JIT)], capture_output=True, text=True).stdout),
          (True, True, True))
    # An address the --bench-jit arm is asked of: the image's integer transform (the overlay's primary_functions),
    # or where it has none, the address the arm is refused before it reads.
    dct = (fixtures.values("primary_functions") or {}).get("dct", 0x1000)
    for arm in (["--jit-diff"], ["--bench-jit", f"{dct:#x}:1"], ["--jit-slices", "7", "1"]):
        r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", *arm],
                           capture_output=True, text=True)
        check(f"m32run {arm[0]} says the arm is m32run-jit's",
              (r.returncode, f"m32run: {arm[0]} is the JIT's, and this binary is built without "
               "it: make build/m32run-jit" in r.stderr), (2, True))

    mk = (ROOT / "Makefile").read_text()
    check("the Makefile links jit.cpp into m32run-jit alone, beside m32run.cpp and interpreter.cpp under IOS32_JIT",
          ("JIT_AGAIN = core/src/interpreter.cpp $(HOST_SRC)\n"
           "JIT_OBJ   = $(patsubst %.cpp,$(BUILD)/jit/%.o,$(JIT_SRC) $(JIT_AGAIN))\n" in mk,
           "HOST_OBJ  = $(patsubst %.cpp,$(BUILD)/%.o,$(HOST_SRC)) $(HOST_MM_OBJ)\n" in mk,
           re.search(r"(?m)^\$\(BUILD\)/m32run-jit: \$\(JIT_CORE_OBJ\) \$\(HOST_MM_OBJ\) \$\(JIT_OBJ\) "
                     r"\$\(MAC_EXTRA\) \$\(RUST(_JIT)?_LIB\) \$\(THIRD_PARTY_MACOS\)$", mk) is not None,
           "$(BUILD)/jit/%.o: %.cpp\n\t@mkdir -p $(@D)\n"
           "\t$(CXX) $(CXXFLAGS) -DIOS32_JIT=1 $(INCLUDES) -MMD -MP -c -o $@ $<\n" in mk,
           # The one compile with the macro that is the harness's: the others are of the check of the
           # app's answer of its JIT (build/jit_state_check), which m32run links nothing of.
           len([line for line in re.findall(r"(?m)^\t.*-DIOS32_JIT.*$", mk) if "jit_state" not in line]) == 1),
          (True, True, True, True, True))
    check("...and `make` builds both",
          re.search(r"(?m)^all: \$\(BUILD\)/m32run \$\(BUILD\)/m32run-jit ", mk) is not None, True)
    target = mk[mk.index("\njit-check: $(BUILD)/m32run $(BUILD)/m32run-jit\n"):]
    target = target[:target.index("\n\n")]
    check("jit-check reads the symbols of both",
          ("if nm $(BUILD)/m32run 2>/dev/null | grep -i jit; then" in target,
           "nm $(BUILD)/m32run-jit 2>/dev/null | grep -q ' T __ZN5ios323Jit' ||" in target),
          (True, True))
    host = (ROOT / "core/host/m32run.cpp").read_text()
    check("m32run.cpp includes the JIT's header under the macro and not otherwise",
          ("#ifndef IOS32_JIT\n#define IOS32_JIT 0\n#endif\n#if IOS32_JIT\n"
           '#include "ios32/jit.h"\n#include "ios32/rust/jit.h"\n#endif\n' in host,
           host.count('#include "ios32/jit.h"'), host.count('#include "ios32/rust/jit.h"')),
          (True, 1, 1))
    parts = {p.name: p.read_text() for p in sorted((ROOT / "core/host/m32run").glob("*.cpp"))}
    parts["m32run.cpp"] = host

    def outside(text: str) -> list[str]:
        """The lines of `text` that are not between #if IOS32_JIT and its #endif or #else."""
        kept, depth, inside = [], 0, []
        for line in text.splitlines():
            s = line.strip()
            if s.startswith("#if"):
                depth += 1
                if s == "#if IOS32_JIT":
                    inside.append(depth)
            elif s.startswith(("#else", "#elif")) and inside and inside[-1] == depth:
                inside.pop()
            elif s.startswith("#endif"):
                if inside and inside[-1] == depth:
                    inside.pop()
                depth -= 1
            elif not inside:
                kept.append(line)
        return kept
    # A part the macro includes is the JIT's whole, and the others are held line by line.
    held = {m[1] for line in outside(host) if (m := re.match(r'#include "m32run/(.*)"', line.strip()))}
    named = {name: [line.strip() for line in outside(text)
                    if re.search(r"\bJit\b|\bjit->|\bjit\.", line.split("//")[0])]
             for name, text in parts.items() if name in held or name == "m32run.cpp"}
    check("...every part but the JIT's own ten probes among them",
          sorted(set(parts) - held - {"m32run.cpp"}),
          ["probe_importloop.cpp", "probe_jitdiff.cpp", "probe_jitfaults.cpp", "probe_jitfences.cpp",
           "probe_jitlinks.cpp", "probe_jitsessions.cpp", "probe_jitslices.cpp", "probe_jitstandins.cpp",
           "probe_jitthreads.cpp", "probe_standinloop.cpp"])
    check("no line of m32run outside the macro names the Jit class or an instance of it",
          {k: v for k, v in named.items() if v}, {})
    project = (ROOT / "ios32.xcodeproj/project.pbxproj").read_text()
    jit_configuration = project[project.index("/* Release-JIT */ = {\n\t\t\tisa = XCBuildConfiguration;\n"):]
    jit_configuration = jit_configuration[:jit_configuration.index('\t\t\tname = "Release-JIT";\n')]
    check("the Xcode project lists jit.cpp and jit_host.cpp, and the macro as a setting that is nought in Debug "
          "and in Release: the app as the scheme `ios32` builds it has none of the JIT, and the one configuration "
          "where the setting is 1 is Release-JIT, the other scheme's",
          ("/* jit.cpp in Sources */" in project, "/* jit_host.cpp in Sources */" in project,
           sorted(re.findall(r"(?m)^\t\t\t\tIOS32_JIT = (\S+);$", project)), '"IOS32_JIT=$(IOS32_JIT)"' in project,
           re.findall(r"-DIOS32_JIT", project), project.count("IOS32_JIT = 1;"),
           jit_configuration.count("\t\t\t\tIOS32_JIT = 1;\n")), (True, True, ["0", "0", "1"], True, [], 1, 1))


@tier("local")
def check_the_rust_side_is_formatted_linted_and_tested() -> None:
    """`make rust-check`: rustfmt, clippy, the crates' own tests, and no JIT in the library.

    The suite is what says the tree is good, so it runs the Rust side's own
    checks as one of its own: the formatting rustfmt.toml fixes, clippy with
    every warning an error, each crate's unit tests, and the library's symbols
    read both ways -- none with `jit` in its name as the app and m32run link
    it, and the JIT's there when the Cargo feature asks for them, built to a
    directory of its own so that it never stands in for the other. The JIT's
    crate is a member of the workspace, so the lints and its tests run with
    the feature off; the few lines of C ABI that only the feature compiles
    are linted by a second clippy, over the workspace with the feature on.
    The steps are the Makefile's canned recipes, which the two halves CI runs
    share (`check_the_rust_side_is_checked_on_arm64_linux_and_the_rest_on_a_mac`).
    """
    print("\nthe Rust side is formatted, linted and tested, and has no JIT unless asked")
    r = subprocess.run(["make", "rust-check"], cwd=ROOT, capture_output=True, text=True)
    said = r.stdout + r.stderr
    if r.returncode != 0:
        print(said[-3000:])
    check("make rust-check passes", (r.returncode, "rust-check: all good" in said), (0, True))
    check("...and its tests ran and none failed",
          (len(re.findall(r"test result: ok\.", said)) > 0,
           re.findall(r"test result: FAILED[^\n]*", said)), (True, []))
    mk = (ROOT / "Makefile").read_text()
    target = mk[mk.index("\nrust-check: $(RUST_LIB) $(RUST_JIT_LIB) $(RUST_CAPSTONE)\n"):]
    target = target[:target.index("\n\n")]
    anywhere, clippy, mac = (make_define(mk, name) for name in ("rust-check-anywhere", "rust-clippy", "rust-check-mac"))
    check("it is rustfmt, clippy with warnings as errors, the tests, and the symbols both ways",
          ("\t$(call rust-check-anywhere,$(RUST_DIR))\n" in target and "\t$(rust-check-mac)\n" in target,
           "fmt --manifest-path rust/Cargo.toml --all --check" in anywhere,
           "$(call rust-clippy,$(1))" in anywhere
           and "clippy $(CARGO_FLAGS) --workspace --all-targets --target-dir $(1) -- -D warnings" in clippy,
           "test $(CARGO_FLAGS) --workspace --target-dir $(1)" in anywhere,
           "if nm $(RUST_LIB) 2>/dev/null | grep -i jit; then" in mac,
           "$(RUST_JIT_LIB): FORCE\n\t$(CARGO_RUN) build $(CARGO_FLAGS) --release --target $(RUST_HOST) "
           "-p ios32-core \\\n\t\t--features jit --target-dir $(RUST_JIT_DIR)\n" in mk,
           "nm $(RUST_JIT_LIB) 2>/dev/null | grep -q ' T _ios32_jit_' ||" in mac),
          (True,) * 7)
    check("...and the lines only the feature compiles are linted too, over the whole workspace",
          "clippy $(CARGO_FLAGS) --workspace --all-targets --features jit --target-dir $(1)" in clippy, True)
    check("...and what the JIT's loop costs between two blocks is held, by the one test run alone and in release, "
          "since its count of host instructions is the process's",
          ("test $(CARGO_FLAGS) --release -p ios32-jit --target-dir $(RUST_DIR) what_the_loop_costs\n" in mac,
           re.search(r"test run::tests::what_the_loop_costs_between_blocks_is_held \.\.\. ok", said) is not None,
           re.search(r"what_the_loop_costs_between_blocks_is_held \.\.\. ignored, host instructions are a release "
                     r"build's to count", said) is not None), (True, True, True))
    members = sorted(p.parent.name for p in (ROOT / "rust/crates").glob("*/Cargo.toml"))
    check("the JIT's crate is a member of the workspace, which the lints and the tests run over",
          ("ios32-jit" in members, 'members = ["crates/*"]' in (ROOT / "rust/Cargo.toml").read_text(),
           re.search(r"Running unittests src/lib\.rs \(\S*ios32_jit-", said) is not None),
          (True, True, True))


def make_define(mk: str, name: str) -> str:
    """The body of the Makefile's `define NAME`, or nothing where there is none."""
    m = re.search(r"\ndefine " + re.escape(name) + r"\n(.*?)\nendef\n", mk, re.S)
    return m.group(1) if m else ""


def make_recipe(mk: str, target: str) -> tuple[str, str]:
    """A rule of the Makefile: what follows `target:` on its line, and its recipe."""
    m = re.search(r"\n" + re.escape(target) + r":([^\n]*)\n((?:\t[^\n]*\n)+)", mk)
    return (m.group(1).strip(), m.group(2)) if m else ("", "")


def rust_tests_built_for_apple_alone() -> list[tuple[str, str]]:
    """Every test of the Rust crates that is compiled for Apple's systems alone, as (crate, name).

    Read from the sources: a `#[cfg(...)]` that names `target_vendor = "apple"`
    or `target_os = "macos"` and not Linux, on a `#[test]` function -- named
    by itself -- or on a module that holds tests, or at the head of a module's
    file as `#![cfg(...)]` -- named `module::`. A test that is `#[ignore]`d is a
    benchmark, run by hand, and is not one of them.
    """
    found = []
    gate = re.compile(r"#!?\[cfg\((.*)\)\]$")
    crates = ROOT / "rust/crates"
    for path in sorted(crates.glob("*/src/**/*.rs")):
        crate = path.relative_to(crates).parts[0]
        text = path.read_text()
        lines = text.splitlines()
        own = path.parent if path.name in ("lib.rs", "mod.rs") else path.parent / path.stem
        for i, line in enumerate(lines):
            m = gate.match(line.strip())
            if (not m or 'target_os = "linux"' in m.group(1)
                    or not re.search(r'target_vendor = "apple"|target_os = "macos"', m.group(1))):
                continue
            if line.strip().startswith("#!["):
                if "#[test]" in text:
                    found.append((crate, path.stem + "::"))
                continue
            first = i
            while first > 0 and lines[first - 1].strip().startswith(("#[", "//")):
                first -= 1
            last = i
            while last + 1 < len(lines) and lines[last + 1].strip().startswith(("#[", "//")):
                last += 1
            attributes = [x.strip() for x in lines[first:last + 1] if x.strip().startswith("#[")]
            item = lines[last + 1].strip() if last + 1 < len(lines) else ""
            fn = re.match(r"(?:pub(?:\([^)]*\))? )?(?:unsafe )?fn (\w+)", item)
            module = re.match(r"(?:pub(?:\([^)]*\))? )?mod (\w+)\s*([;{])", item)
            if fn and "#[test]" in attributes and not any(a.startswith("#[ignore") for a in attributes):
                found.append((crate, fn.group(1)))
            elif module and module.group(2) == ";":
                files = [own / (module.group(1) + ".rs"), own / module.group(1) / "mod.rs"]
                if any(f.exists() and "#[test]" in f.read_text() for f in files):
                    found.append((crate, module.group(1) + "::"))
            elif module:
                depth, body = 0, []
                for x in lines[last + 1:]:
                    body.append(x)
                    depth += x.count("{") - x.count("}")
                    if depth <= 0:
                        break
                if "#[test]" in "\n".join(body):
                    found.append((crate, module.group(1) + "::"))
    return sorted(found)


@tier("anywhere")
def check_the_rust_side_is_checked_on_arm64_linux_and_the_rest_on_a_mac() -> None:
    """`make rust-check-linux` and `make rust-check-apple`: `make rust-check` in two halves, by machine.

    Continuous integration runs the Rust side's checks where they cost least:
    on arm64 Linux whatever needs no Apple system, and on a Mac only what does.
    Read from the Makefile: the Linux half is rustfmt, clippy with the feature
    `jit` and without, and every crate's tests, into a directory of its own;
    the Apple half runs none of those tests again and does run the tests built
    for Apple's systems alone -- each of them, which the sources are read for
    (`rust_tests_built_for_apple_alone`) -- clippy over what only Apple's
    systems compile, the loop's cost and the library's symbols; and
    `make rust-check` is both on a Mac, after the capstone its tests link is
    built from the submodule. On Linux the lowering's tests link the capstone
    the Python binding carries, which ios32-lower's build script holds to
    5.0.9 by pip's own word, and no capstone library is in the tree. And a Linux
    machine can read the Makefile for its half: nothing that reading needs
    asks xcrun, which `make -n` is run with a stand-in for to show.
    """
    print("\nthe Rust side is checked on arm64 Linux, and on a Mac what only a Mac can check")
    mk = (ROOT / "Makefile").read_text()
    anywhere, clippy, mac = (make_define(mk, name) for name in ("rust-check-anywhere", "rust-clippy", "rust-check-mac"))
    linux, apple, both = (make_recipe(mk, t) for t in ("rust-check-linux", "rust-check-apple", "rust-check"))
    check("the steps are said once, as canned recipes: rustfmt, clippy both ways and the tests; and the loop's "
          "cost and the symbols",
          ("$(CARGO_RUN) fmt --manifest-path rust/Cargo.toml --all --check\n$(call rust-clippy,$(1))\n"
           "$(CARGO_RUN) test $(CARGO_FLAGS) --workspace --target-dir $(1)" == anywhere,
           re.findall(r"clippy \$\(CARGO_FLAGS\) --workspace --all-targets (?:--features jit )?--target-dir \$\(1\)",
                      clippy),
           ["what_the_loop_costs" in mac, "nm $(RUST_LIB)" in mac, "nm $(RUST_JIT_LIB)" in mac]),
          (True, ["clippy $(CARGO_FLAGS) --workspace --all-targets --target-dir $(1)",
                  "clippy $(CARGO_FLAGS) --workspace --all-targets --features jit --target-dir $(1)"],
           [True, True, True]))
    check("rust-check-linux is the first half alone, for arm64 Linux, into build/rust-linux, with the Python found "
          "for the capstone",
          (linux[0], re.findall(r"\$\(call rust-check-anywhere,\$\((\w+)\)\)", linux[1]),
           "RUST_LINUX_DIR = $(BUILD)/rust-linux\n" in mk, "Linux/aarch64" in linux[1],
           "\nrust-check-linux: export IOS32_PYTHON := $(PYTHON)\n" in mk, "rust-check-mac" in linux[1]),
          ("", ["RUST_LINUX_DIR"], True, True, True, False))
    check("rust-check-apple is the rest, on a Mac: clippy, the tests built for Apple alone, the loop's cost and the "
          "symbols -- and not the first half's tests again",
          (apple[0], "Darwin" in apple[1], "\t$(call rust-clippy,$(RUST_DIR))\n" in apple[1],
           "\t$(CARGO_RUN) test $(CARGO_FLAGS) --target-dir $(RUST_DIR) $(RUST_APPLE_TESTS)\n" in apple[1],
           "\t$(rust-check-mac)\n" in apple[1], "rust-check-anywhere" in apple[1], "--workspace" in apple[1]),
          ("$(RUST_LIB) $(RUST_JIT_LIB) $(RUST_CAPSTONE)", True, True, True, True, False, False))
    check("rust-check is both halves on a Mac: the first for the Mac's own target, whose tests are the Apple ones "
          "too, and the rest of the second",
          (both[0], re.findall(r"\t(\$\([^\n]*\))\n", both[1])),
          ("$(RUST_LIB) $(RUST_JIT_LIB) $(RUST_CAPSTONE)",
           ["$(call rust-check-anywhere,$(RUST_DIR))", "$(rust-check-mac)"]))
    # Every test the sources build for Apple alone is one the Apple half runs, and it runs no other.
    m = re.search(r"\nRUST_APPLE_TESTS = ((?:[^\n]*\\\n)*[^\n]*)\n", mk)
    words = m.group(1).replace("\\\n", " ").split() if m else []
    packages = [words[k + 1] for k, w in enumerate(words) if w == "-p"]
    filters = words[words.index("--") + 1:] if "--" in words else []
    named = sorted(f.removesuffix("tests::").removesuffix("::").rsplit("::", 1)[-1] + ("::" if f.endswith("::") else "")
                   for f in filters)
    built = rust_tests_built_for_apple_alone()
    loop = [name for crate, name in built if crate == "ios32-jit" and name.startswith("what_the_loop_costs")]
    check("every test built for Apple's systems alone is named by RUST_APPLE_TESTS, or is the loop's cost, which "
          "is run apart -- and the list names nothing else",
          (sorted(name for crate, name in built if name not in loop),
           sorted({crate for crate, name in built if name not in loop}), loop),
          (named, sorted(packages), ["what_the_loop_costs_between_blocks_is_held"]))
    check("...and there are such tests, each with its reason: CoreFoundation's answers, Apple's libcompression, "
          "and Apple's libm",
          [(crate, name) for crate, name in built],
          [("ios32-core", "packed::"),
           ("ios32-core", "unzip::"),
           ("ios32-interpreter", "every_case_is_answered_as_the_bridge_answered_it"),
           ("ios32-interpreter", "libm_answers_as_the_iphone_did_but_where_its_last_bit_is_its_own"),
           ("ios32-interpreter", "the_loop_answers_what_the_bridge_answered_or_leaves_it_to_the_bridge"),
           ("ios32-interpreter", "the_rounding_functions_round_and_raise_as_the_iphone_did_under_each_mode"),
           ("ios32-jit", "what_the_loop_costs_between_blocks_is_held"),
           ("ios32-unzip", "foundation::")])
    # On Linux the lowering's tests link the pip binding's libcapstone, of 5.0.9 and no other; on a Mac
    # the static library the Makefile builds from the submodule. The tree holds no capstone library.
    build = (ROOT / "rust/crates/ios32-lower/build.rs").read_text()
    tracked = subprocess.run(["git", "ls-files", "--", "*.a", "*.so", "*.dylib"], cwd=ROOT, capture_output=True,
                             text=True).stdout.split()
    check("on Linux the tests link the capstone pip installs, held to 5.0.9 by pip's word; on a Mac the one "
          "built from the submodule; and the tree has no capstone library",
          ('const CAPSTONE: &str = "5.0.9";' in build, "importlib.metadata.version('capstone')" in build,
           "IOS32_PYTHON" in build, "cargo:rustc-link-lib=dylib=capstone" in build,
           'println!("cargo:rustc-link-search=native={dir}/../../../build/third_party/macos");' in build,
           [p for p in tracked if "capstone" in p or "ffi" in p],
           re.findall(r"#\[cfg[^\n]*\]\n#\[link\(name = \"capstone[^\n]*",
                      (ROOT / "rust/crates/ios32-core/src/lower.rs").read_text()),
           re.findall(r"#\[cfg_attr\([^\n]*link\(name = \"capstone[^\n]*",
                      (ROOT / "rust/crates/ios32-lower/src/capstone.rs").read_text())),
          (True, True, True, True, True, [],
           ['#[cfg(all(test, target_vendor = "apple"))]\n#[link(name = "capstone", kind = "static")]'],
           ['#[cfg_attr(all(test, target_vendor = "apple"), link(name = "capstone", kind = "static"))]']))
    # Read as a Linux machine reads it: whatever asks xcrun is the stand-in's to answer.
    with tempfile.TemporaryDirectory() as tmp:
        asked = Path(tmp) / "asked"
        xcrun = Path(tmp) / "xcrun"
        xcrun.write_text(f'#!/bin/sh\necho "$*" >> "{asked}"\nexit 1\n')
        xcrun.chmod(0o755)
        r = subprocess.run(["make", "-n", "rust-check-linux"], cwd=ROOT, capture_output=True, text=True,
                           env=dict(os.environ, PATH=f"{tmp}:{os.environ.get('PATH', '')}"))
        xcrun_asked = asked.read_text() if asked.exists() else ""
    check("make -n rust-check-linux reads the Makefile and asks xcrun nothing",
          (r.returncode, xcrun_asked, [line for line in r.stdout.splitlines() if line.startswith("cargo ")]),
          (0, "", ["cargo fmt --manifest-path rust/Cargo.toml --all --check",
                   "cargo clippy --locked --manifest-path rust/Cargo.toml --workspace --all-targets --target-dir "
                   "build/rust-linux -- -D warnings",
                   "cargo clippy --locked --manifest-path rust/Cargo.toml --workspace --all-targets --features jit "
                   "--target-dir build/rust-linux -- -D warnings",
                   "cargo test --locked --manifest-path rust/Cargo.toml --workspace --target-dir build/rust-linux"]))


@tier("anywhere")
def check_m32run_writes_down_no_function_of_an_app() -> None:
    """m32run and its probes run the guest's own code by what the caller hands them, and name nothing of one app.

    --bench-mix ran a table of one app's functions written into m32run.cpp --
    thirty addresses, their names and how often each was called -- and the
    probes that run a guest's own code took theirs from it by position or by
    name (--parallel, --bridge, --slices, --gen, the JIT's --jit-diff,
    --jit-slices and --jit-threads), or wrote one of its addresses down
    themselves (--jit-sessions, --jit-standins, the functions --jit-slices
    and --bench-jit know two runs differ on). Those are the caller's now: a
    file of the functions, one a line, with the part some of them play and
    why two runs differ on one, which `--mix FILE` names (MixEntry; the
    checks hand over the private overlay's, tests/harness.py's mix_args), and
    an arm asked without it says so and stops. What the probes read of one
    app is said in general terms: --dispatch makes an instance of the first
    of the image's own classes it can make safely rather than of three named
    ones, --digest puts the digest just past the largest context rather than
    where one app did, --imageslack reads a quarter of the span past the
    image rather than where one app read, and --survey's fread is of a short
    file and a negative count rather than one app's. IOS32_TOUCHPROBE, which
    printed one app's hit test by its selector and five of its ivar offsets'
    addresses, is gone: what is general of it is IOS32_SELWATCH's and
    IOS32_REGPROBE's. And IOS32_SHADER's arms sample and paint with the names
    the shader itself declares (firstDeclared), not one shader's.
    """
    print("\nm32run writes down no function of an app")
    host = read_source("core/host/m32run.cpp")
    parts = {p.name: p.read_text() for p in sorted((ROOT / "core/host/m32run").glob("*.cpp"))}
    check("the mix is the file --mix names, read and refused where an arm needs what it does not have",
          ("constexpr MixEntry" in host, "std::vector<MixEntry> theMix;" in host,
           "if (mix_path && !readMix(mix_path, &theMix, &mix_err)) {" in host,
           sorted(set(re.findall(r'return needsMix\((?:do_jitsessions \? )?"(--[a-z-]+)"', host)))),
          (False, True, True, sorted(["--bench-mix", "--bridge", "--gen", "--jit-diff", "--jit-sessions", "--jit-slices",
                                      "--jit-threads", "--parallel", "--slices"])))
    table = re.compile(r'(?m)^\s*\{0x[0-9a-f]+, (?:\d+, )?"')
    check("...and no part of m32run has a table of a guest's functions, nor a probe of the JIT's a function of the "
          "image's own",
          ([n for n, t in parts.items() if table.search(t)],
           [n for n in ("probe_jitsessions.cpp", "probe_jitstandins.cpp", "probe_jitslices.cpp", "probe_jitthreads.cpp")
            if re.search(r"constexpr uint32_t k\w+ = 0x[0-9a-f]{5};", parts[n])]),
          ([], []))
    check("...the probes take the functions they run by their part in the mix",
          ("mixOf(kMixTrapDense)" in parts["probes_gmutex_to_slices.cpp"],
           "mixOf(kMixComputeOnly)" in parts["probes_hthreads_to_tokens.cpp"],
           "mixOf(kMixPaeth)[0]" in parts["probes_gen_dispatch_sources.cpp"],
           "mixOf(kMixComputeOnly).front()" in parts["probe_jitsessions.cpp"],
           "mixOf(kMixComputeOnly).front()" in parts["probe_jitstandins.cpp"],
           "if (!m.why.empty() && (m.addr & ~1u) == (fn & ~1u)) return m.why.c_str();" in parts["probe_jitslices.cpp"]),
          (True,) * 6)
    dispatch = parts["probes_gen_dispatch_sources.cpp"]
    check("...a guest class is the image's own first that can be made here, a digest goes past the largest "
          "context, the byte above the image is a quarter of the span away, and fread's file is short",
          ('for (const char* n : {"' in dispatch,
           'img.findSection("__DATA", "__objc_classlist")' in dispatch and "bridge.classForGuestName(n)" in dispatch,
           "const uint32_t digest = ctx + sizeof(CC_SHA256_CTX);" in parts["probes_dlsym_to_dsp.cpp"],
           "const uint32_t past = kImageSlackSize / 4;" in parts["probe_imageslack.cpp"],
           "constexpr uint32_t kNegative = 0u - 0x1000u;" in parts["probe_survey_1.cpp"]),
          (False, True, True, True, True))
    send = read_source("core/src/bridge/objc_bridge/msgsend_body_6.mm")
    shaders = read_source("core/src/bridge/gles_bridge/call_framebuffers_programs.mm")
    check("IOS32_TOUCHPROBE is gone, from the code and the notes; IOS32_SHADER names no varying of its own",
          ("IOS32_TOUCHPROBE" in send, "IOS32_TOUCHPROBE" in read_source("docs/debugging.md"),
           "texcoordVarying" in shaders, 'firstDeclared(body, "varying", "vec2")' in shaders,
           'firstDeclared(body, "uniform", "sampler2D")' in shaders),
          (False, False, False, True, True))


def _mix_probe_image(tmp: Path) -> tuple[Path, dict[str, int]] | None:
    """A made image of four functions -- two, which answers 2; count, a loop of ten; three, which answers the
    nearest of three integers to a + b - c as PNG's Paeth predictor does; and spin, a loop of a thousand -- and
    their addresses; or None, said, where there is no iphoneos SDK."""
    sdk = subprocess.run(["xcrun", "-sdk", "iphoneos", "--find", "clang"], capture_output=True, text=True)
    if sdk.returncode != 0:
        print("  \033[33mskip\033[0m no iphoneos SDK to build armv7 with")
        return None
    src = r"""
    .syntax unified
    .text
    .arm
    .globl _two
    .globl _count
    .globl _three
    .globl _spin
    .align 2
_two:
    mov r0, #2
    bx lr
_count:
    mov r0, #10
1:
    subs r0, r0, #1
    bne 1b
    bx lr
_three:
    add r3, r0, r1
    sub r3, r3, r2
    subs r12, r3, r0
    rsbmi r12, r12, #0
    subs r1, r3, r1
    rsbmi r1, r1, #0
    subs r3, r3, r2
    rsbmi r3, r3, #0
    cmp r12, r1
    cmple r12, r3
    bxle lr
    cmp r1, r3
    movle r0, #1
    movgt r0, #2
    bx lr
_spin:
    movw r0, #1000
2:
    subs r0, r0, #1
    bne 2b
    bx lr
"""
    (tmp / "m.s").write_text(src)
    r = subprocess.run(["xcrun", "-sdk", "iphoneos", "clang", "-arch", "armv7", "-miphoneos-version-min=8.0",
                        "-dynamiclib", "-nostdlib", "-Wl,-no_adhoc_codesign", "-install_name",
                        "@executable_path/m.dylib", str(ROOT / "tools/inject/libSystem.tbd"), str(tmp / "m.s"),
                        "-o", str(tmp / "m.dylib")], capture_output=True, text=True)
    if r.returncode != 0:
        check("the armv7 probe of the mix builds", r.stderr.strip()[-800:], "")
        return None
    r = subprocess.run([str(M32RUN), "--build-image", str(tmp / "m.dylib"), str(tmp / "m.i32")],
                       capture_output=True, text=True)
    if r.returncode != 0:
        check("the probe of the mix lowers", r.stderr.strip()[-800:], "")
        return None
    names = {}
    for line in subprocess.run(["nm", str(tmp / "m.dylib")], capture_output=True, text=True).stdout.splitlines():
        m = re.match(r"([0-9a-f]+) T _(\w+)$", line)
        if m:
            names[m[2]] = int(m[1], 16)
    return tmp / "m.i32", names


@tier("mac")
def check_m32run_runs_the_mix_its_caller_hands_it() -> None:
    """`m32run --mix FILE`: the functions an arm of the mix runs are the caller's, and without them it stops.

    Over a made image of four functions, with made values: each arm that
    runs the mix, asked without one, says what it needs and answers 2; a
    file with a line it cannot read is refused with the line; and a mix of
    two functions is what --bench-mix and --slices run -- the entries, the
    calls and the instructions are the file's -- while --bench-mix with a
    spec of its own needs none. The JIT's arms are asked the same where
    m32run-jit is built: --jit-sessions refuses without a compute-only
    function, and --jit-slices runs the mix's functions and names the one the
    file says two runs differ on, with the file's why.
    """
    print("\nm32run runs the mix its caller hands it")
    if not M32RUN.exists():
        print("  \033[33mskip\033[0m m32run is not built")
        return
    with tempfile.TemporaryDirectory() as d:
        tmp = Path(d)
        made = _mix_probe_image(tmp)
        if made is None:
            return
        image, fn = made

        def run(*args: str, runner: Path = M32RUN) -> tuple[int, str, str]:
            r = subprocess.run([str(runner), str(image), "--classes", "0", *args], capture_output=True, text=True,
                               timeout=300, env={k: v for k, v in os.environ.items() if k != "IOS32_ENGINE"})
            return r.returncode, re.sub(r"\033\[[0-9;]*m", "", r.stdout), r.stderr

        needs = {}
        for arm in ("--bench-mix", "--slices", "--parallel", "--bridge", "--gen"):
            rc, _, err = run(arm)
            needs[arm] = (rc, re.search(rf"^m32run: {arm} needs .*: --mix FILE", err, re.M) is not None)
        check("an arm of the mix asked without one says what it needs and stops",
              needs, {arm: (2, True) for arm in needs})
        mix = tmp / "made.mix"
        mix.write_text(f"# made\n{fn['two']:#x} 3 trap-dense   # answers 2\n\n"
                       f"{fn['count']:#x} 5 compute-only -- the made why  # a loop of ten\n")
        plain = tmp / "plain.mix"
        plain.write_text(f"{fn['two']:#x} 1\n")
        lacking = {}
        for arm in ("--parallel", "--bridge", "--gen"):
            rc, _, err = run("--mix", str(plain), arm)
            lacking[arm] = (rc, f"m32run: {arm} needs a mix with" in err)
        check("...and one whose mix has no function of the part it runs is refused the same way",
              lacking, {arm: (2, True) for arm in lacking})
        bad = {}
        for name, text, said in (("a part", f"{fn['two']:#x} 3 bogus\n", ":1: bogus is no part"),
                                 ("no calls", f"\n{fn['two']:#x}\n", ":2: ADDRESS CALLS"),
                                 ("an address", "two 3\n", ":1: two is no address"),
                                 ("a why", f"{fn['two']:#x} 3 --\n", ":1: \"--\" says why"),
                                 ("nothing", "# nothing\n", ": no functions")):
            (tmp / "bad.mix").write_text(text)
            rc, _, err = run("--mix", str(tmp / "bad.mix"), "--bench-mix")
            bad[name] = (rc, f"m32run: --mix {tmp / 'bad.mix'}{said}" in err)
        check("a mix file with a line m32run cannot read is refused with the line", bad,
              {name: (2, True) for name in bad})
        rc, out, _ = run("--mix", str(mix), "--bench-mix")
        said = re.search(r"(?m)^  (\d+) entries, (\d+) instructions, (\d+) calls, (\d+) bridge$", out)
        check("--bench-mix runs the file's functions as often as it says: two entries, eight calls, 3 x 2 + 5 x 22 "
              "instructions",
              (rc, said and tuple(int(x) for x in said.groups())), (0, (2, 3 * 2 + 5 * 22, 8, 0)))
        rc, out, _ = run("--bench-mix", f"{fn['count']:#x}:4")
        said = re.search(r"(?m)^  (\d+) entries, (\d+) instructions, (\d+) calls", out)
        check("...and with a spec of its own needs no mix",
              (rc, said and tuple(int(x) for x in said.groups())), (0, (1, 4 * 22, 4)))
        rc, out, _ = run("--mix", str(mix), "--slices")
        check("--slices cuts the file's functions, and no others",
              (rc, re.findall(r"(?m)^  (\d+) repeatable functions, (\d+) skipped", out),
               "cut at every instruction: identical" in out), (0, [("2", "0")], True))
        if not M32RUN_JIT.exists() or m32run_jit_is_stale():
            print("  \033[33mskip\033[0m m32run-jit is not built, or is older than what it is built from")
            return
        rc, _, err = run("--jit-sessions", runner=M32RUN_JIT)
        check("m32run-jit --jit-sessions without a compute-only function says so and stops",
              (rc, "m32run: --jit-sessions needs a mix with a compute-only function: --mix FILE" in err), (2, True))
        rc, _, err = run("--mix", str(plain), "--jit-standins", runner=M32RUN_JIT)
        check("...and --jit-standins the same, with a mix that has none",
              (rc, "m32run: --jit-standins needs a mix with a compute-only function: --mix FILE" in err), (2, True))
        rc, out, _ = run("--mix", str(mix), "--jit-slices", "7", "1", "mix", runner=M32RUN_JIT)
        tallies = re.findall(r"(?m)^  jit-slices: (\d+) (.*?),? in slices of 1 to 7 instructions, seed 1: (\d+) agree", out)
        check("--jit-slices runs the file's functions, and not the one the file says two runs differ on with its "
              "imports served, said with the file's why",
              (rc, [(n, a) for n, _, a in tallies],
               f"{fn['count']:#010x} is not run with its imports served: two runs of one engine differ then, because "
               "the made why" in out),
              (0, [("2", "2"), ("1", "1")], True))


@tier("mac")
def check_the_probes_of_one_apps_values_ask_any_image() -> None:
    """--dispatch, --imageslack and --digest ask a made image what they asked of one staged app.

    --dispatch made an instance of a guest class it knew by one app's name,
    or of one of two Unity classes, and of nothing in an image that has
    neither; it makes one of the first class of the image's own that the
    bridge made, that fits its buffer and that no class of the guest's own
    in its line gives a C++ constructor or destructor. --imageslack read a
    byte as far past the image as one app read, and reads a quarter of the
    span past it. --digest put the digest where one app put it, and puts it
    just past the largest of the three contexts. Asked here of an armv7
    image with two classes of its own -- one whose instances are too large
    for the buffer, then one that fits -- linked against a made libobjc.
    """
    print("\nthe probes of one app's values ask any image")
    if not M32RUN.exists():
        print("  \033[33mskip\033[0m m32run is not built")
        return
    sdk = subprocess.run(["xcrun", "-sdk", "iphoneos", "--find", "clang"], capture_output=True, text=True)
    if sdk.returncode != 0:
        print("  \033[33mskip\033[0m no iphoneos SDK to build armv7 with")
        return
    with tempfile.TemporaryDirectory() as d:
        tmp = Path(d)
        (tmp / "libobjc.tbd").write_text(
            "--- !tapi-tbd\ntbd-version: 4\ntargets: [ armv7-ios ]\ninstall-name: '/usr/lib/libobjc.A.dylib'\n"
            "exports:\n  - targets: [ armv7-ios ]\n    objc-classes: [ NSObject ]\n"
            "    symbols: [ _objc_msgSend, _objc_msgSendSuper2, __objc_empty_cache ]\n...\n")
        (tmp / "k.m").write_text(
            "#import <objc/NSObject.h>\n"
            "@interface Big : NSObject { char room[400]; } @end\n"
            "@implementation Big - (int)size { return 400; } @end\n"
            "@interface Small : NSObject { int a; int b; } - (int)sum; @end\n"
            "@implementation Small - (int)sum { return a + b; } @end\n")
        r = subprocess.run(["xcrun", "-sdk", "iphoneos", "clang", "-arch", "armv7", "-miphoneos-version-min=8.0",
                            "-fno-objc-arc", "-dynamiclib", "-nostdlib", "-Wl,-no_adhoc_codesign", "-install_name",
                            "@executable_path/k.dylib", str(tmp / "libobjc.tbd"), str(tmp / "k.m"), "-o",
                            str(tmp / "k.dylib")], capture_output=True, text=True)
        if r.returncode != 0:
            check("the armv7 image with classes of its own builds", r.stderr.strip()[-800:], "")
            return
        r = subprocess.run([str(M32RUN), "--build-image", str(tmp / "k.dylib"), str(tmp / "k.i32")],
                           capture_output=True, text=True)
        if r.returncode != 0:
            check("the image with classes of its own lowers", r.stderr.strip()[-800:], "")
            return

        def ask(arm: str) -> tuple[int, str]:
            r = subprocess.run([str(M32RUN), str(tmp / "k.i32"), "--classes", "0", arm], capture_output=True,
                               text=True, timeout=300, env={k: v for k, v in os.environ.items()
                                                            if k not in ("IOS32_IMAGE_SLACK", "IOS32_ENGINE")})
            return r.returncode, re.sub(r"\033\[[0-9;]*m", "", r.stdout)
        rc, out = ask("--dispatch")
        check("--dispatch makes an instance of the image's own class that fits, and its name comes back",
              (rc, re.findall(r"class_getName\(object_getClass\(a guest class's instance\)\): (\S+) \(made as (\S+)\)",
                              out)), (0, [("Small", "Small")]))
        rc, out = ask("--imageslack")
        said = dict(re.findall(r"(?m)^  (\S.{0,38}?)\s\s+(\S.*)$", out))
        check("--imageslack reads a byte a quarter of the span past the image: mapped, nought and writable",
              (rc, [said.get(k) for k in ("...of", "the image's end + 0x40000 is mapped", "...reads as",
                                          "...and can be written", "...memchr over sixteen bytes of it")]),
              (0, ["0x100000", "yes", "0", "yes", "finds nothing"]))
        rc, out = ask("--digest")
        check("--digest answers the published vectors into a buffer just past the largest context, and leaves "
              "what is behind the buffer alone",
              (rc, re.findall(r'(\w+)\("abc"\) = ([0-9a-f]+), guard (\w+)', out)),
              (0, [("MD5", "900150983cd24fb0d6963f7d28e17f72", "intact"),
                   ("SHA1", "a9993e364706816aba3e25717850c26c9cd0d89d", "intact"),
                   ("SHA256", "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad", "intact")]))


@tier("mac")
def check_the_shader_arms_read_the_names_a_shader_declares() -> None:
    """IOS32_SHADER's tex, uv and patch arms sample and paint with the names the guest's own shader declares.

    They read a varying called texcoordVarying and a sampler called texture,
    which were one app's shader's names: another shader's coordinate was not
    found, and the arm left it alone. They read what the shader itself
    declares now -- its first vec2 varying and its first sampler2D, a
    precision qualifier or none, comments passed over -- by firstDeclared of
    core/src/bridge/gles_bridge.mm, which this builds for the host on its
    own and asks of made shaders.
    """
    print("\nthe shader arms read the names a shader declares")
    src = read_source("core/src/bridge/gles_bridge.mm")
    start = src.index("std::string firstDeclared(const std::string& source, const char* storage, const char* type) {")
    fn = src[start:src.index("\n}\n", start) + 3]
    cases = {
        "named its own": "precision mediump float;\nvarying mediump vec2 v_uv;\nuniform sampler2D u_tex;\n"
                         "void main() { gl_FragColor = texture2D(u_tex, v_uv); }\n",
        "after a colour, with no qualifier": "varying lowp vec4 colour;\nvarying vec2 tc, other;\n"
                                             "uniform lowp sampler2D s;\n",
        "past its comments": "// varying vec2 said;\n/* uniform sampler2D said;\nvarying vec2 said; */\n"
                             "varying highp vec2 real;\n",
        "none": "varying vec3 normal;\nuniform vec2 size;\nvoid main() {}\n",
    }
    body = "".join(f'    ask("{name}", {_c_string(text)});\n' for name, text in cases.items())
    program = ("#include <cctype>\n#include <cstdio>\n#include <string>\n#include <vector>\n" + fn +
               "static void ask(const char* name, const char* text) {\n"
               '    printf("%s|%s|%s\\n", name, firstDeclared(text, "varying", "vec2").c_str(),\n'
               '           firstDeclared(text, "uniform", "sampler2D").c_str());\n}\n'
               "int main() {\n" + body + "    return 0;\n}\n")
    with tempfile.TemporaryDirectory() as d:
        (Path(d) / "declared.cpp").write_text(program)
        built = subprocess.run(["xcrun", "clang++", "-std=c++17", "-Wall", "-Wextra", "-Werror", "-o",
                                str(Path(d) / "declared"), str(Path(d) / "declared.cpp")], capture_output=True, text=True)
        if built.returncode != 0:
            check("firstDeclared builds for the host on its own", built.stderr.strip()[-800:], "")
            return
        out = subprocess.run([str(Path(d) / "declared")], capture_output=True, text=True).stdout
    got = {name: (uv, sampler) for name, uv, sampler in (l.split("|") for l in out.splitlines())}
    check("the first vec2 varying and the first sampler2D a shader declares, whatever it calls them",
          got, {"named its own": ("v_uv", "u_tex"), "after a colour, with no qualifier": ("tc", "s"),
                "past its comments": ("real", ""), "none": ("", "")})


def _c_string(text: str) -> str:
    """A C string literal of `text`."""
    import json  # noqa: PLC0415
    return json.dumps(text)


@tier("anywhere")
def check_the_names_the_frameworks_took_are_read_off_the_headers() -> None:
    """What generate_taken_names.py keeps of what clang says of a framework's headers.

    The names that came with iOS 10 or later to a class older than that, a property's by both its accessors, a
    category's and an adopted protocol's among them. Not one that was the class's before, by itself or from above, nor
    one of a protocol of iOS 10's, when the informal protocols were written down as real ones."""
    print("\nthe names the frameworks took")
    from tools import generate_taken_names as names

    def version(major: int) -> dict:
        return {"availability": [{"domain": "ios", "introduced": {"major": major}}] if major else []}

    def member(precise: str, major: int = 0, text: str = "") -> dict:
        return {"identifier": {"precise": "c:objc" + precise}, "declarationFragments": [{"spelling": text}], **version(major)}

    def relation(kind: str, source: str, target: str) -> dict:
        return {"kind": kind, "source": "c:objc" + source, "target": "c:objc" + target}

    api = {"symbols": [member("(cs)Root", 2), member("(cs)Old", 2), member("(cs)New", 13), member("(pl)Late", 13), member("(pl)Informal", 10),
                       member("(cs)Root(im)always"), member("(cs)Old(im)always", 14), member("(cs)Old(im)plain:", 8),
                       member("(cs)Old(py)menu", 14, "@property UIMenu *menu;"),
                       member("(cs)Old(py)eligible", 12, "@property(getter = isEligible) BOOL eligible;"),
                       member("(cs)Old(py)insets", 11, "@property(readonly) UIEdgeInsets insets;"),
                       member("(cy)Old@Extra(im)added:", 15), member("(cs)New(im)own", 13),
                       member("(pl)Late(im)fromLate"), member("(pl)Informal(im)drawLayer:", 10)],
           "relationships": [relation("inheritsFrom", "(cs)Old", "(cs)Root"), relation("conformsTo", "(cs)Old", "(pl)Late"),
                             relation("conformsTo", "(cs)Old", "(pl)Informal")]}
    check("each came with its version, and sorted as the core looks them up", names.taken([api]),
          [("Old", "added:", 15), ("Old", "fromLate", 13), ("Old", "insets", 11), ("Old", "isEligible", 12), ("Old", "menu", 14),
           ("Old", "setEligible:", 12), ("Old", "setMenu:", 14)])


@tier("mac")
def check_the_core_has_the_names_the_sdk_says() -> None:
    """The table the build made of the SDK's headers, as the core was built with it."""
    print("\nthe names the SDK's headers say")
    with tempfile.TemporaryDirectory() as tmp:
        out = Path(tmp) / "names.inc"
        made = subprocess.run([sys.executable, str(ROOT / "tools/generate_taken_names.py"), "--sdk", "iphoneos", str(out)],
                              capture_output=True, text=True, timeout=300)
        check("the headers are read", (made.returncode, made.stderr), (0, ""))
        rows = out.read_text()
        check("the build's table is this SDK's", (ROOT / "build/gen/taken_names.inc").read_text() == rows, True)
    said = {(a, b): int(c) for a, b, c in re.findall(r'^\{"(\w+)", "([^"]+)", (\d+)\},$', rows, re.M)}
    check("a view's names have their versions",
          [said.get(("UIView", n)) for n in ("anchorPoint", "setAnchorPoint:", "safeAreaInsets", "updateProperties")], [16, 16, 11, 26])
    check("...and its old ones are not there", [said.get(("UIView", n)) for n in ("center", "maskView", "drawLayer:inContext:", "setNeedsLayout")],
          [None] * 4)
    order = [(a.encode(), b.encode()) for a, b in re.findall(r'^\{"(\w+)", "([^"]+)"', rows, re.M)]
    check("they are in the order they are looked up in, each once", (order == sorted(set(order)), len(order) > 1000), (True, True))
    project, rules = read_source("ios32.xcodeproj/project.pbxproj"), read_source("Makefile")
    check("the app's build makes it before it compiles", project.find("/* List the names the frameworks took */,")
          < project.find("/* Sources */,\n\t\t\t\t5185AFF1"), True)
    check("...and another SDK has it made again",
          "$(BUILD)/gen/taken_names.inc: tools/generate_taken_names.py $(BUILD)/gen/ios-sdk" in rules, True)
