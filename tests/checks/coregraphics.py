"""The CoreGraphics bridge and what else is answered beside it: CoreFoundation's collections, Core Text, the network calls."""

from __future__ import annotations

import os
import re
import subprocess
import tempfile
from pathlib import Path

from tests.harness import M32RUN, PRIMARY_IMAGE, ROOT, asm_image, check, read_source
from tests.harness import tier  # noqa: E402


@tier("anywhere")
def check_a_zero_image_context_is_not_made() -> None:
    """UIGraphicsBeginImageContext of no size makes nothing, as iOS 6 did.

    This UIKit raises NSInternalInconsistencyException for it; a guest's image
    decoder may ask for one when a picture has not loaded, and the raise ends
    the session. The matching end is skipped and no image comes out of it.
    """
    print("\nan image context of no size")
    cg = read_source("core/src/bridge/cg_bridge.mm")
    begin = cg[cg.index("auto beginImage = [&]"):]
    begin = begin[:begin.index("};")]
    check("a begin of no size pushes a refusal and makes no context",
          "if (!(w > 0) || !(h > 0)) {" in begin and "image_contexts.push_back(false);" in begin, True)
    end = cg[cg.index('if (sym == "_UIGraphicsEndImageContext") {'):]
    end = end[:end.index("return true;")]
    check("...and its end is not sent",
          "if (real) UIGraphicsEndImageContext();" in end, True)


@tier("anywhere")
def check_a_banner_that_never_loads() -> None:
    """ADBannerView exists again, as a banner with no ad, and a CFHost that is not one fails.

    iAd went with its classes, so a nib that names ADBannerView raised
    "Could not instantiate class named ADBannerView" out of its owner's
    -loadView, and the screens that nib makes came up as bare UIViews. A
    reachability check may hand CFHostStartInfoResolution a host that is not
    one, and "no bridge" stopped its thread.
    """
    print("\na banner that never loads")
    src = read_source("core/src/bridge/objc_bridge.mm")
    check("the stand-in is registered under iAd's own name, where nothing has it",
          'if (objc_getClass("ADBannerView")) return false;' in src
          and 'objc_allocateClassPair([Ios32ADBannerView class], "ADBannerView", 0);' in src, True)
    check("...before the binds and the nibs",
          src.index("static const bool banner_named") < src.index("for (const Import& imp : loader_.imports()) {\n        if (imp.symbol.compare(0, plen, kPrefix) != 0) continue;"),
          True)
    check("...and tells its delegate once that there is no ad",
          "@selector(bannerView:didFailToReceiveAdWithError:)" in src
          and '[NSError errorWithDomain:@"ADErrorDomain" code:3 userInfo:nil]' in src, True)
    cg = read_source("core/src/bridge/cg_bridge.mm")
    i = cg.index('} else if (cfh && (sym == "_CFHostStartInfoResolution" ||')
    check("a CFHost call on something that is not a host fails as a resolution would",
          "return answer(0);" in cg[i:i + 1400], True)


def _showglyphs() -> dict[str, str]:
    """What `m32run --showglyphs` said, by label."""
    import os
    r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--showglyphs", "--classes", "0"],
                       capture_output=True, text=True, timeout=300,
                       env={**os.environ, "IOS32_TRACE": "0"})
    if r.returncode != 0:
        raise SystemExit(f"m32run --showglyphs failed:\n{r.stdout}\n{r.stderr}")
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
    out = out[out.index("glyphs shown the old way"):]
    return dict(re.findall(r"^  (\S.{0,50}?)\s\s+(\d+)$", out, re.M))


@tier("local")
def check_old_glyph_shows_leave_the_text_matrix_to_the_context() -> None:
    """The three pre-CoreText shows of glyphs draw where the context's own drew.

    CGContextShowGlyphsAtPoint, CGContextShowGlyphsAtPositions and
    CGContextShowGlyphsWithAdvances were taken to draw nothing on a phone
    today, and were drawn with CTFontDrawGlyphs; with IOS32_OLD_GLYPHS=ours
    they still are. The font for that was made with the context's
    text matrix as its own matrix, and CTFontDrawGlyphs applies the context's
    text matrix itself: outlines were transformed twice and positions were
    read in the wrong space. Under the identity nothing shows. A guest drawing
    in a flipped UIKit context sets (1, 0, 0, -1) to turn its text upright:
    flipped twice, and at minus its y, its labels were drawn outside their
    bitmaps -- dialogs with pictures and no words. With advances, the start
    was the text position transformed by a matrix that already carried it.

    m32run --showglyphs draws each of the three through the bridge's own
    drawing and through this host's CoreGraphics, which still draws them,
    under four text matrices, and compares where the ink is and where the
    text position was left.
    """
    print("\nthe old shows of glyphs, beside CoreGraphics' own")
    cg = read_source("core/src/bridge/cg_bridge.mm")
    i = cg.index("void drawGlyphs(CGContextRef c, CGFontRef font, CGFloat size,")
    check("the font drawn with has no matrix of its own",
          "CTFontCreateWithGraphicsFont(font, size, nullptr, nullptr);" in cg[i:i + 400], True)
    check("...and nothing else here makes one from a text matrix",
          re.findall(r"CTFontCreateWithGraphicsFont\([^;]*&tm", cg), [])
    i = cg.index("bool CgBridge::oldGlyphs(const Sym& sym,")
    arm = cg[i:cg.index("\n}\n", i)]
    arms = {"_CGContextShowGlyphsAtPoint": "showGlyphsAtPoint(c, font, size, x, y, g.data(), count);",
            "_CGContextShowGlyphsAtPositions": "showGlyphsAtPositions(c, font, size, g.data(), pairs.data(), count);",
            "_CGContextShowGlyphsWithAdvances": "showGlyphsWithAdvances(c, font, size, g.data(), pairs.data(), count);"}
    for sym, call in arms.items():
        check(f"{sym[1:]} is drawn by what the probe draws with",
              (f'sym == "{sym}";' in arm, arm.count(call)), (True, 1))
    if not (M32RUN.exists() and PRIMARY_IMAGE.exists()):
        print("  (no m32run or image: the drawing is not compared)")
        return
    got = _showglyphs()
    check("the font is there", got.get("the font is there (1)"), "1")
    for matrix in ("identity", "flipped", "scaled", "turned"):
        for call in ("AtPoint", "AtPositions", "WithAdvances"):
            tag = f"{matrix} {call}"
            check(f"{tag}: CoreGraphics draws, the ink is where its is, the position too",
                  (got.get(f"{tag}: the context's own draws (1)"),
                   got.get(f"{tag}: the ink is where its is (1)"),
                   got.get(f"{tag}: the position too (1)")),
                  ("1", "1", "1"))


def _oldglyphs() -> tuple[dict[str, str], dict[str, str]]:
    """What `m32run --oldglyphs` said, by label, and its notes by case."""
    import os
    env = {k: v for k, v in os.environ.items() if k != "IOS32_OLD_GLYPHS"}
    r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--oldglyphs", "--classes", "0"],
                       capture_output=True, text=True, timeout=600,
                       env={**env, "IOS32_TRACE": "0"})
    if r.returncode != 0:
        raise SystemExit(f"m32run --oldglyphs failed:\n{r.stdout}\n{r.stderr}")
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
    out = out[out.index("the old shows of glyphs, by the OS"):]
    return (dict(re.findall(r"^  (\S.{0,64}?)\s\s+(\d+)$", out, re.M)),
            dict(re.findall(r"^note: (\w+): (.*)$", out, re.M)))


@tier("local")
def check_old_glyph_shows_go_to_the_os() -> None:
    """The three old shows of glyphs are the OS's, and IOS32_OLD_GLYPHS=ours is the way back.

    CGContextShowGlyphsAtPoint, CGContextShowGlyphsAtPositions and
    CGContextShowGlyphsWithAdvances were drawn here with CoreText on the
    belief that the OS draws nothing for them. It draws them: the same
    screens were the same pictures both ways on a simulator. So a guest's
    call goes to the OS's function of the same name with the guest's own
    arguments, the font and the size are forwarded and not recorded, and the
    text position is the context's. With that the three things the CoreText
    drawing did not do are done: the character spacing AtPoint adds, a font
    that comes back with the graphics state, a font chosen by
    CGContextSelectFont. The switch, and a system without the three names,
    draw as before.

    m32run --oldglyphs makes the calls as a guest makes them, through the
    bridge's dispatch, once each way, and counts the ink.
    """
    print("\nthe old shows of glyphs, by the OS's own functions")
    cg = read_source("core/src/bridge/cg_bridge.mm")
    flat = re.sub(r"\s+", " ", cg)
    i = cg.index("bool CgBridge::oldGlyphsGoToTheOS() {")
    fn = cg[i:cg.index("\n}\n", i)]
    ours = fn.find('if (v && strcmp(v, "ours") == 0) {')
    absent = fn.find("if (!&ios32_os_CGContextShowGlyphsAtPoint || "
                     "!&ios32_os_CGContextShowGlyphsAtPositions ||")
    check("the switch is read once, in one place, and only `ours` asks for the drawing here",
          (cg.count('getenv("IOS32_OLD_GLYPHS")'), cg.count('IOS32_OLD_GLYPHS")'),
           "static const bool os = [] {" in fn, ours > 0,
           fn.count('strcmp(v, "')),
          (1, 1, True, True, 1))
    check("...a system without all three of the names draws here too, and anything else is the OS",
          (0 < ours < fn.find("return false;", ours) < absent
           < fn.find("!&ios32_os_CGContextShowGlyphsWithAdvances) {", absent)
           < fn.find("return false;", absent) < fn.find("return true;"),
           fn.count("return false;"), fn.count("return true;")),
          (True, 2, 1))
    i = cg.index("bool CgBridge::oldGlyphs(const Sym& sym,")
    arm = cg[i:cg.index("\n}\n", i)]
    asked = arm.find("    if (os) {")
    left = arm.find("return true;", asked)
    check("a guest's show goes to the OS with what the guest passed, and nothing is drawn here",
          (arm.count("const bool os = oldGlyphsGoToTheOS();"),
           0 <= asked
           < arm.find("if (at_point) osShowGlyphsAtPoint(c, x, y, g.data(), count);")
           < arm.find("else if (at_positions) osShowGlyphsAtPositions(c, g.data(), pairs.data(), "
                      "count);")
           < arm.find("else osShowGlyphsWithAdvances(c, g.data(), pairs.data(), count);")
           < left < arm.find("auto it = text_.find(c);"),
           "text_" in arm[asked:left]),
          (1, True, False))
    check("...the font and the size are forwarded, and recorded only for the drawing here",
          ("if (f) CGContextSetFont(c, f);" in arm, "CGContextSetFontSize(c, v);" in arm,
           arm.count("text_"), arm.count("if (!os) {\n            TextState& t = text_[c];"),
           arm.count("if (!os) text_[c].size = static_cast<float>(v);"),
           arm.count("auto it = text_.find(c);"), arm.count("it != text_.end()")),
          (True, True, 5, 1, 1, 1, 2))
    check("...and the text position is the context's: the arm neither reads nor sets one",
          "TextPosition" in arm, False)
    for name in ("AtPoint", "AtPositions", "WithAdvances"):
        check(f"CGContextShowGlyphs{name} is the OS's own, by a weak name of its symbol",
              (f'extern "C" __attribute__((weak_import)) decltype(CGContextShowGlyphs{name}) '
               f'ios32_os_CGContextShowGlyphs{name} __asm("_CGContextShowGlyphs{name}");' in flat,
               f"!&ios32_os_CGContextShowGlyphs{name}" in flat,
               f"ios32_os_CGContextShowGlyphs{name}(static_cast<CGContextRef>(ctx)," in flat),
              (True, True, True))
    # The five names have one answer, in the half of the file both builds
    # have: the phone's chain and the harness's each ask it and have no arm
    # of their own.
    names = ("_CGContextSetFont", "_CGContextSetFontSize", "_CGContextShowGlyphsAtPoint",
             "_CGContextShowGlyphsAtPositions", "_CGContextShowGlyphsWithAdvances")
    check("the five names are answered in one place, which both builds ask",
          ([cg.count(f'sym == "{n}"') for n in names],
           cg.count("if (oldGlyphs(sym, interpreter, memory, objc)) return true;"),
           cg.count("if (oldGlyphs(Sym(sym), interpreter, memory, objc)) return true;"),
           i < cg.index("#if !TARGET_OS_IPHONE", cg.index("void CgBridge::forgetObject("))),
          ([1, 1, 1, 1, 1], 1, 1, True))
    docs = (ROOT / "docs/debugging.md").read_text()
    check("the switch is in docs/debugging.md, as the way back",
          ("- `IOS32_OLD_GLYPHS=ours` draws" in docs, "IOS32_OLD_GLYPHS=os`" in docs),
          (True, False))
    if not (M32RUN.exists() and PRIMARY_IMAGE.exists()):
        print("  (no m32run or image: the drawing is not compared)")
        return
    got, notes = _oldglyphs()
    check("both ways ran to the end", got.get("both ways ran to the end (1)"), "1")
    for call in ("AtPoint", "AtPositions", "WithAdvances"):
        check(f"{call}: the OS draws, where the CoreText drawing draws, and leaves the position there",
              (got.get(f"{call}: the OS draws (1)"),
               got.get(f"{call}: the CoreText drawing draws (1)"),
               got.get(f"{call}: the ink is in the same place (1)"),
               got.get(f"{call}: the position too (1)")),
              ("1", "1", "1", "1"))
        print(f"    {call}: {notes.get(call)}")
    check("a character spacing: the OS adds it to AtPoint, the CoreText drawing does not",
          (got.get("spacing: the OS's ink is 24 wider (1)"),
           got.get("spacing: the OS's position is 30 further on (1)"),
           got.get("spacing: the CoreText drawing is as without (1)")),
          ("1", "1", "1"))
    check("a font restored with the graphics state: the OS draws with it, the CoreText drawing "
          "with the one set last",
          (got.get("a restored font: the OS draws with it (1)"),
           got.get("a restored font: the CoreText drawing with the last set (1)")),
          ("1", "1"))
    check("a font selected by name: the OS draws with it, the CoreText drawing draws nothing",
          (got.get("a font selected by name: the OS draws as with one set (1)"),
           got.get("a font selected by name: the CoreText drawing draws nothing (1)")),
          ("1", "1"))
    for case in ("spaced", "restored", "selected"):
        print(f"    {case}: {notes.get(case)}")


@tier("anywhere")
def check_a_plain_array_takes_null() -> None:
    """An array made with no callbacks is given a null when the guest appends one.

    A guest may pad a table with
    `while (CFArrayGetCount(a) <= i) CFArrayAppendValue(a, NULL);`. The append
    dropped every null, so the count never moved and the launch spun there
    for good, alternating CFArrayAppendValue and CFArrayGetCount at a few
    hundred thousand bridge calls a second. An array of objects is still never
    handed one; its retain callback would crash.
    """
    print("\na plain array takes null")
    src = read_source("core/src/bridge/cg_bridge.mm")
    check("a null goes into a plain-pointer array and nowhere else",
          "if (item || objc.holdsPlainPointers(v)) CFArrayAppendValue(v, item);" in src,
          True)
    check("...and the appliers and comparators a CF container is given are entered by pointer",
          ("objc.callGuest(fn, {g, context}" in src, "objc.callGuest(cmp, {x, y, context}" in src,
           "objc.callGuest(to, {guestWord(s, item), context}" in src),
          (False, False, False))


@tier("anywhere")
def check_a_plain_set_gives_back_its_words() -> None:
    """CFSetGetValues of a set with no retain gives the guest its own words back.

    Titanium's +[KrollBridge krollBridgeExists:] walks a registry made with
    kCFTypeSetCallBacks minus retain and release, and compares each value with
    a bridge pointer. The iOS arm, reached before foundation()'s, wrote handles
    for every set, so the bridge was never found and every require() was null.
    """
    print("\na plain set gives back its words")
    src = read_source("core/src/bridge/cg_bridge.mm")
    shared = src.index('if (sym == "_CFSetGetValues" || sym == "_CFSetApplyFunction") {')
    ios = src.index('    if (sym == "_CFSetGetValues") {\n        ++calls_;\n        auto set =')
    check("both CFSetGetValues arms answer a plain set with the guest's words",
          ("guestWord(s, items[i])" in src[shared:shared + 1200],
           "const bool plain = objc.holdsPlainPointers(set);" in src[ios:ios + 2400]),
          (True, True))


@tier("mac")
def check_a_container_runs_the_guests_callbacks_as_a_device_does() -> None:
    """A container made with the guest's own callbacks runs them, each where an iPhone 5 ran it.

    A protocol buffer library keeps a message's extensions in a CFDictionary
    whose keys are C strings with a hash and an equal of the library's own, and
    looks one up with a key it has built on the stack. The dictionary was made
    to hold plain words, so no lookup found anything.

    CoreFoundation decides when each is called, and does so as iOS 9 did: the
    lines tools/devprobe's fw_containers.m wrote on the device are what
    **m32run --containers** has to print, call for call, with guest functions
    in the interpreter. `sends.enumerate` has a block and is asked on the
    simulator only.
    """
    print("\na container runs the guest's callbacks as a device does")
    with tempfile.TemporaryDirectory() as tmp:
        image = asm_image(Path(tmp), "    .globl _f\n_f:  bx lr\n")
        r = subprocess.run([str(M32RUN), str(image), "--classes", "0", "--containers"],
                           capture_output=True, text=True, timeout=120)
    if r.returncode != 0:
        raise SystemExit(f"m32run --containers failed:\n{r.stdout}\n{r.stderr[-2000:]}")

    def lines(text: str) -> dict[str, str]:
        return dict(re.findall(r"^fw\.containers\.(\S+): (.*)$", text, re.M))

    want = lines((ROOT / "tests/data/device_containers_iphone5_ios9.txt").read_text())
    want.pop("sends.enumerate")
    got = lines(r.stdout)
    check("every call the device was asked is made", (len(want), sorted(set(want) ^ set(got))), (100, []))
    for group in ("dictionary", "set", "bag", "array", "sends"):
        differ = {k: (got.get(k), v) for k, v in want.items() if k.startswith(group + ".") and got.get(k) != v}
        check(f"{group}: the same callbacks, in the same order, with the same answer", differ, {})


@tier("local")
def check_a_plain_container_answers_sends_as_it_answers_c() -> None:
    """A container made with null callbacks is asked by a send with the word it was given.

    A guest's C code builds a notification's userInfo with
    CFDictionaryCreateMutable(alloc, 0, NULL, NULL) and CFDictionarySetValue of
    two constant strings, and its observer reads it back with -objectForKey:
    and the same constant. Such a dictionary compares keys as words. The C
    bridge kept the guest's word, the send looked for the host string the word
    names, and the lookup answered nil -- so the observer never heard which
    message it was and the game stayed on its loading screen.

    **m32run --plaincf** fills a dictionary, an array and a set through the C
    functions and asks each through sends, with the words a guest would use
    (constants of the image's own). Every answer is the word that went in. A
    dictionary given the CFType callbacks is the control: it holds objects and
    answers both ways as before.
    """
    print("\na plain container answers sends as it answers C")
    r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--plaincf", "--classes", "0"],
                       capture_output=True, text=True, timeout=120)
    if r.returncode != 0:
        raise SystemExit(f"m32run --plaincf failed:\n{r.stdout}\n{r.stderr}")
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
    # The probe's own lines, after what the loader has to say about the image.
    out = out[out.index("== plain containers, asked both ways =="):]
    got = dict(re.findall(r"^  (\S.*?)\s\s+(\S.*)$", out, re.M))
    word = "the word that went in"
    want = {
        # What is asked with is what a guest holds: the address of a constant
        # string in its image, which the bridge answers with a host string.
        "the words are image constants": "yes",
        "CFDictionaryGetValue": word,
        "objectForKey:": word,
        "objectForKeyedSubscript:": word,
        "valueForKey:": word,
        "a key that never went in": "nil",
        # Handed to an NSArray these would be retained as objects, which a
        # guest's word is not.
        "allKeys is the one key": "yes",
        "allValues is the one value": "yes",
        "for-in reads the one key": "yes",
        # The local center hands an observer the dictionary it was posted
        # with, so what is known about it still is.
        "an observer is handed it": "yes",
        "...and it is the same one": "yes",
        "objectForKey: of the userInfo": word,
        "a send sets the same entry": "yes",
        "removeObjectForKey: takes it": "yes",
        "set and asked by sends alone": word,
        "objectAtIndex:": word,
        "lastObject": word,
        "containsObject: of an array": "yes",
        "indexOfObject:": "yes",
        "removeObject: of an array": "yes",
        "member:": word,
        "containsObject: of a set": "yes",
        "removeObject: of a set": "yes",
        "the control holds objects": "yes",
        "...and answers both alike": "yes",
        "...and gives up its key": "yes",
    }
    check("every send to a plain container answers with the guest's word",
          {k: got.get(k) for k in want}, want)
    check("a probe label is short enough to be read as one",
          [k for k in got if len(k) >= 30], [])
    src = read_source("core/src/bridge/objc_bridge.mm")
    check("the sends are taken behind a bit of the selector's and one load",
          "if ((cs.more & CachedSel::kPlainContainerAsk) && !super && !stret && receiver &&\n"
          "        anyPlainContainers()) {" in src, True)


@tier("anywhere")
def check_a_plain_array_of_colours_is_colours_to_coregraphics() -> None:
    """A gradient's colours in a null-callbacks array reach CoreGraphics as colours.

    A button of the era fills itself with CFArrayCreateMutable(NULL, 2, NULL),
    two CFArrayAppendValue calls of CGColors, and CGGradientCreateWithColors.
    The array holds the guest's words, which are handles; on a phone they were
    the colours. The hand-written gradient bridge handed the array over as it
    was, and CoreGraphics read a handle as a CGColor and ended the launcher in
    CFGetTypeID -- a login screen that crashed as it drew its first button.
    """
    print("\na plain array of colours is colours to CoreGraphics")
    src = read_source("core/src/bridge/cg_bridge.mm")
    i = src.index('if (sym == "_CGGradientCreateWithColors") {')
    arm = src[i:src.index("give(made);", i)]
    check("the gradient's colours go through plainArrayAsObjects",
          "static_cast<CFArrayRef>(objc.plainArrayAsObjects(obj(a.u())))" in arm, True)
    # And CFArrayGetValues of such an array gives the guest its words back, as
    # CFArrayGetValueAtIndex does: a handle made of a handle names nothing.
    j = src.index('if (sym == "_CFArrayGetValues") {')
    get = src[j:j + 1800]
    check("...and CFArrayGetValues answers a plain array with the guest's words",
          ("const bool plain = objc.holdsPlainPointers(arr);" in get,
           "plain ? objc.containerWord(m)" in get),
          (True, True))


@tier("anywhere")
def check_a_stream_reached_as_a_shell_is_a_stream() -> None:
    """The CF stream bridges resolve an object the guest holds as a shell.

    An object can reach the guest as a shell in its heap rather than as a
    handle, and tokenFor checks one as carefully as the other. The
    hand-written stream bridges asked tokenFor only of words that looked like
    handles, so a stream that was a shell straight out of the generated
    CFReadStreamCreateWithFile was taken as null and every CFReadStreamOpen of
    it was refused.
    """
    print("\na stream reached as a shell is a stream")
    src = read_source("core/src/bridge/cg_bridge.mm")
    check("realOf and any ask tokenFor of every word",
          ("void* o = objc.tokenFor(g, &an_object);\n" in src,
           "void* o = objc.tokenFor(g, &an_object);  // a shell as well; see realOf" in src,
           "isHandle(g) ? objc.tokenFor(g, &an_object)" in src),
          (True, True, False))


@tier("anywhere")
def check_glyph_boxes_are_bridged() -> None:
    """CGFontGetGlyphBBoxes narrows the host's CGRects into the guest's."""
    print("\nglyph boxes are bridged")
    src = read_source("core/src/bridge/cg_bridge.mm")
    arm = src[src.index('if (sym == "_CGFontGetGlyphBBoxes") {'):]
    arm = arm[:arm.index("ret(done);")]
    check("four floats a box, only after the host's call succeeded",
          ("memory.regionEnd(out) >= out + count * 16ull" in arm,
           "done = CGFontGetGlyphBBoxes(f, g.data(), count, boxes.data());" in arm,
           "narrow[i * 4 + 3] = static_cast<float>(boxes[i].size.height);" in arm),
          (True, True, True))


@tier("anywhere")
def check_a_retired_system_font_is_answered() -> None:
    """A system font iOS no longer has is answered with today's face.

    A guest asks CGFontCreateWithFontName for "STHeitiJ-Light" in Japanese;
    today's iOS answers NULL and the guest followed it into its font manager
    at launch.
    """
    print("\na retired system font is answered")
    src = read_source("core/src/bridge/cg_bridge.mm")
    helper = src[src.index("CGFontRef retiredSystemFont(CFStringRef name) {"):]
    helper = helper[:helper.index("\n}\n")]
    arm = src[src.index('if (sym == "_CGFontCreateWithFontName") {'):]
    arm = arm[:arm.index("return true;")]
    check("STHeiti and friends map to the language's system face, and only after NULL",
          ('{"STHeitiJ", "ja"}' in helper, "CTFontCreateUIFontForLanguage(" in helper,
           "if (!f) f = retiredSystemFont(name);" in arm),
          (True, True, True))


_CHARACTER_TABLE_DRIVER = r"""// Written by tests/checks/coregraphics.py,
// check_a_fonts_characters_have_the_plain_table: what a guest is given for a font's 'cmap'.
#include <CoreText/CoreText.h>
#include <cstdio>
#include <map>
#include <string>

#include "character_table.mm"
using namespace ios32;
using Bytes = std::vector<uint8_t>;

static void putWord(Bytes& t, uint32_t v) { putHalf(t, v >> 16), putHalf(t, v & 0xffff); }

static Bytes wideTable(const std::vector<CharacterRun>& groups) {
    Bytes t;
    putHalf(t, 12), putHalf(t, 0);
    putWord(t, uint32_t(16 + 12 * groups.size())), putWord(t, 0), putWord(t, uint32_t(groups.size()));
    for (const CharacterRun& g : groups) putWord(t, g.first), putWord(t, g.last), putWord(t, g.glyph);
    return t;
}

struct Entry {
    uint32_t platform, encoding;
    Bytes table;
};

static Bytes fontOf(const std::vector<Entry>& entries) {
    Bytes t, rest;
    putHalf(t, 0), putHalf(t, entries.size());
    for (const Entry& e : entries) {
        putHalf(t, e.platform), putHalf(t, e.encoding);
        putWord(t, uint32_t(4 + 8 * entries.size() + rest.size()));
        rest.insert(rest.end(), e.table.begin(), e.table.end());
    }
    t.insert(t.end(), rest.begin(), rest.end());
    return t;
}

// Given back: what the guest has, and whether it is the very table that was there.
static Bytes given(const Bytes& t, bool* the_same) {
    CFDataRef const was = CFDataCreate(nullptr, t.data(), CFIndex(t.size()));
    CFRetain(was);
    CFDataRef const now = withAPlainCharacterTable(was);
    *the_same = now == was;
    const Bytes b(CFDataGetBytePtr(now), CFDataGetBytePtr(now) + CFDataGetLength(now));
    if (CFGetRetainCount(was) != (now == was ? 2 : 1)) printf("the table that was there: kept or let go of once too often\n");
    CFRelease(was), CFRelease(now);
    return b;
}

// Every character of the basic plane by the subtable for it, which has to be a format 4 one, beside the
// groups of a format 12 one. The first that differs, or how many have a glyph.
static std::string beside(const Bytes& t, size_t from) {
    std::map<uint32_t, uint32_t> want;
    for (uint32_t i = 0; i < bigWord(t, from + 12, 4); ++i) {
        const size_t g = from + 16 + 12 * size_t(i);
        for (uint32_t c = bigWord(t, g, 4); c <= bigWord(t, g + 4, 4) && c < 0xffff; ++c)
            want[c] = bigWord(t, g + 8, 4) + (c - bigWord(t, g, 4));
    }
    uint32_t r = 0;
    while (r < bigWord(t, 2, 2) && bigWord(t, 4 + 8 * r, 4) != 3) ++r;  // (0, 3)
    const size_t at = bigWord(t, 4 + 8 * r + 4, 4), n = bigWord(t, at + 6, 2) / 2;
    if (bigWord(t, at, 2) != 4) return "no format 4 for the basic plane";
    size_t s = 0, glyphs = 0;
    for (uint32_t c = 0; c <= 0xffff; ++c) {
        while (s < n && bigWord(t, at + 14 + 2 * s, 2) < c) ++s;
        if (s == n) return "no segment for a character";
        const size_t starts = at + 16 + 2 * n, place = starts + 4 * n + 2 * s;
        const uint32_t first = bigWord(t, starts + 2 * s, 2), distance = bigWord(t, starts + 2 * n + 2 * s, 2);
        uint32_t g = 0;
        if (c >= first) {
            g = bigWord(t, place, 2) ? bigWord(t, place + bigWord(t, place, 2) + 2 * (c - first), 2) : c;
            if (g) g = (g + distance) & 0xffff;
            if (!bigWord(t, place, 2) && !c) g = distance;
        }
        const auto w = want.find(c);
        if (g != (w == want.end() ? 0 : w->second)) {
            char said[80];
            snprintf(said, sizeof said, "U+%04X %u, not %u", c, g, w == want.end() ? 0 : w->second);
            return said;
        }
        glyphs += g != 0;
    }
    return std::to_string(glyphs) + " as they were";
}

int main(int argc, char**) {
    bool same = false;
    const std::vector<CharacterRun> letters = {
        {0x20, 0x7e, 3}, {0xa0, 0xa0, 700}, {0xa2, 0xa2, 90}, {0xa4, 0xa5, 333}, {0xa9, 0xa9, 12},
        {0x3041, 0x3043, 843}, {0x3044, 0x3044, 999}, {0x3045, 0x3045, 2}, {0x3050, 0x3090, 1200}, {0x3091, 0x3093, 1265},
        {0xffe0, 0xffff, 64000}, {0x1f600, 0x1f640, 5000}};
    const Bytes old = {0, 0, 0, 10, 0, 0, 1, 2, 3, 4}, twelve = wideTable(letters);
    if (argc > 1) {
        given(fontOf({{0, 4, twelve}}), &same);
        printf("switched off: %s\n", same ? "as it is" : "made anew");
        return 0;
    }
    Bytes t = given(fontOf({{0, 1, old}, {0, 4, twelve}, {1, 0, old}, {3, 10, twelve}}), &same);
    printf("a font with the wide one alone: %s\n", same ? "as it is" : "made anew");
    std::string names;
    bool kept = true;
    for (uint32_t i = 0; i < bigWord(t, 2, 2); ++i) {
        const size_t at = bigWord(t, 4 + 8 * i + 4, 4);
        names += std::to_string(bigWord(t, 4 + 8 * i, 2)) + "," + std::to_string(bigWord(t, 6 + 8 * i, 2)) + " ";
        const Bytes& was = i == 2 || i == 4 ? twelve : old;
        if (i != 1) kept = kept && at + was.size() <= t.size() && std::equal(was.begin(), was.end(), t.begin() + long(at));
    }
    printf("its directory: %s\n", names.c_str());
    printf("the others are as they were: %s\n", kept ? "yes" : "no");

    t = given(fontOf({{0, 4, twelve}, {1, 0, old}, {3, 10, twelve}}), &same);
    printf("read by it: %s\n", beside(t, bigWord(t, 4 + 8 + 4, 4)).c_str());
    const size_t at = bigWord(t, 8, 4);
    printf("on a whole word, to the end: %s\n", at % 4 == 0 && at + bigWord(t, at + 2, 2) == t.size() ? "yes" : "no");
    printf("its head: %u %u %u %u, %u bytes\n", bigWord(t, at + 6, 2), bigWord(t, at + 8, 2), bigWord(t, at + 10, 2),
           bigWord(t, at + 12, 2), bigWord(t, at + 2, 2));

    auto left = [&](const char* what, const Bytes& b) {
        const Bytes n = given(b, &same);
        printf("%s: %s\n", what, same && n == b ? "as it is" : "made anew");
    };
    const Bytes four = plainSubtableOf({{0x41, 0x5a, 7}});
    left("one with a format 4 of the basic plane", fontOf({{0, 3, four}, {0, 4, twelve}}));
    left("one with Windows' format 4", fontOf({{0, 4, twelve}, {3, 1, four}}));
    left("one with a symbols' format 4 alone", fontOf({{3, 0, four}, {3, 10, twelve}}));
    left("one with neither", fontOf({{1, 0, old}}));
    left("one out of order", fontOf({{0, 4, wideTable({{0x50, 0x60, 1}, {0x41, 0x42, 50}})}}));
    left("one without a character of the plane", fontOf({{0, 4, wideTable({{0x1f600, 0x1f640, 5000}})}}));
    std::vector<CharacterRun> every;
    for (uint32_t c = 1; c < 0xfffe; ++c) every.push_back({c, c, c * 7919 % 65000 + 1});
    left("one too long to be said", fontOf({{0, 4, wideTable(every)}}));
    Bytes cut = fontOf({{0, 4, wideTable({{0x41, 0x5a, 300}})}});
    cut.pop_back();
    left("one cut short", cut);
    left("one of a few bytes", {0, 0, 0, 9, 0});
    left("none of any", {});

    int made = 0;
    std::string wrong;
    bool hiragino = false;
    CFArrayRef const every_font = CTFontManagerCopyAvailablePostScriptNames();
    for (CFIndex i = 0; i < CFArrayGetCount(every_font); ++i) {
        const auto name = static_cast<CFStringRef>(CFArrayGetValueAtIndex(every_font, i));
        if (CFStringHasPrefix(name, CFSTR("."))) continue;
        CGFontRef const f = CGFontCreateWithFontName(name);
        CFDataRef const table = f ? CGFontCopyTableForTag(f, 'cmap') : nullptr;
        if (f) CGFontRelease(f);
        if (!table) continue;
        const Bytes b = given(Bytes(CFDataGetBytePtr(table), CFDataGetBytePtr(table) + CFDataGetLength(table)), &same);
        CFRelease(table);
        if (same) continue;
        ++made;
        size_t from = 0;
        for (uint32_t r = 0; r < bigWord(b, 2, 2); ++r)
            if (bigWord(b, bigWord(b, 4 + 8 * r + 4, 4), 2) == 12) from = bigWord(b, 4 + 8 * r + 4, 4);
        const std::string said = beside(b, from);
        char called[80] = "";
        CFStringGetCString(name, called, sizeof called, kCFStringEncodingUTF8);
        if (said.find("as they were") == std::string::npos && wrong.empty()) wrong = std::string(called) + " " + said;
        hiragino = hiragino || std::string(called) == "HiraginoSans-W3";
    }
    CFRelease(every_font);
    fprintf(stderr, "%d of this system's fonts were given one\n", made);
    printf("this system's fonts, Hiragino Sans among them: %s\n", !hiragino ? "not given one" : wrong.empty() ? "as they were" : wrong.c_str());
    return 0;
}
"""


@tier("mac")
def check_a_fonts_characters_have_the_plain_table() -> None:
    """A font's 'cmap' has the subtable an app of the time reads, whether the font still has or not.

    A board game makes its font by name and reads the glyphs of its words out of the font's own table: it
    takes the first subtable for a format 4 one, which Hiragino's was. Today's Hiragino and PingFang hold a
    format 12 one alone, and read as format 4 that says for each character the glyph of its own number, so
    the game's Japanese was other Japanese. An iPhone 5 with iOS 9 has Hiragino so already (fw_character_table
    in tools/devprobe). The part is built as it stands, and what it makes is read character by character beside
    the table it was made from, for tables made up here and for every font of this Mac.
    """
    print("\na font's characters have the plain table")
    with tempfile.TemporaryDirectory() as tmp:
        program, exe = Path(tmp) / "character_table_check.mm", Path(tmp) / "check"
        program.write_text(_CHARACTER_TABLE_DRIVER, encoding="utf-8")
        built = subprocess.run(["xcrun", "clang++", "-std=c++17", "-O1", "-Wall", "-Wextra", "-Werror", "-fsanitize=address",
                                f"-I{ROOT / 'core/src/bridge/cg_bridge'}", "-framework", "CoreText", "-framework",
                                "CoreGraphics", "-framework", "CoreFoundation", "-o", str(exe), str(program)],
                               capture_output=True, text=True, timeout=300)
        check("it builds by itself", (built.returncode, built.stderr[-2000:]), (0, ""))
        if built.returncode:
            return
        env = {k: v for k, v in os.environ.items() if k != "IOS32_CHARACTER_TABLE"}
        ran = subprocess.run([str(exe)], capture_output=True, text=True, timeout=300, env=env)
        off = subprocess.run([str(exe), "off"], capture_output=True, text=True, timeout=300,
                             env={**env, "IOS32_CHARACTER_TABLE": "0"})
    said = dict(line.split(": ", 1) for line in (ran.stdout + off.stdout).splitlines() if ": " in line)
    check("it ran to its end", (ran.returncode, off.returncode, ran.stderr[:-200]), (0, 0, ""))
    check("a font with a format 12 subtable alone is given one of format 4, in its place by the directory's order",
          (said.get("a font with the wide one alone"), said.get("its directory"), said.get("the others are as they were")),
          ("made anew", "0,1 0,3 0,4 1,0 3,10 ", "yes"))
    check("...which says every character's glyph as the other does, and nothing of those past the plane",
          said.get("read by it"), "204 as they were")
    check("...lies on a whole word at the end, and is as short as the format lets it be",
          (said.get("on a whole word, to the end"), said.get("its head")), ("yes", "14 8 2 6, 94 bytes"))
    check("a table that has one, that has neither, that is not in order or cut short is given as the font has it",
          {k: said.get(k) for k in (
              "one with a format 4 of the basic plane", "one with Windows' format 4", "one with neither", "one out of order",
              "one without a character of the plane", "one too long to be said", "one cut short", "one of a few bytes",
              "none of any", "switched off") if said.get(k) != "as it is"}, {})
    check("...and a symbols' one is not the plane's", said.get("one with a symbols' format 4 alone"), "made anew")
    check("every font of this system that has none is given one that says the same",
          said.get("this system's fonts, Hiragino Sans among them"), "as they were")
    check("the font's table is let go of once", "the table that was there" in said, False)
    arm = read_source("core/src/bridge/cg_bridge.mm")
    arm = arm[arm.index('if (sym == "_CGFontCopyTableForTag" || sym == "_CTFontCopyTable") {'):]
    check("both of the calls that hand a table out go by it, for that table alone",
          "give((void*)(tag == 'cmap' ? withAPlainCharacterTable(table) : table));" in arm[:arm.index("return true;")], True)


@tier("anywhere")
def check_a_guest_block_is_not_cf_released_by_the_host() -> None:
    """CFRelease and CFRetain of a guest block leave it to the guest.

    ReactiveCocoa keeps blocks as CFBridgingRetain([block copy]); since
    objectFor stopped standing a block literal in with an opaque object, the
    word resolved to the block's own window address and the first
    -[RACDisposable dealloc] took libobjc into a 32-bit isa.
    """
    print("\na guest block is not CF-released by the host")
    cg = read_source("core/src/bridge/cg_bridge.mm")
    arm = cg[cg.index('if (sym == "_CFRetain" || sym == "_ios32_collection_retain") {'):]
    arm = arm[:arm.index("return true;\n    }")]
    ob = read_source("core/src/bridge/objc_bridge.mm")
    oarm = ob[ob.index('    if (sym == "_CFRelease" || sym == "_ios32_collection_release") {'):]
    oarm = oarm[:oarm.index("}  // and on into case 109")]
    check("the CFRetain arm and the CFRelease arm count only what the host can message",
          ("if (p && !objc.messageable(p)) p = nullptr;" in arm,
           "if (obj && !messageable(obj)) obj = nil;" in oarm),
          (True, True))


@tier("local")
def check_cfwatch_prints_where_cfrelease_is_answered() -> None:
    """IOS32_CFWATCH says each CFRelease the ledger did not count.

    The watch was written into CoreGraphics' bridge, in an arm that answered
    CFRelease and CFRetain together. A CFRelease never arrived there: the
    bridge's own chain is entered first, by the case its name has in
    kObjCEntry, its `_CFRelease` arm answers every call it is asked, and the
    bridges are only asked what falls out of the bottom of that chain. So
    the switch printed nothing, in a session that was looked at through it.

    The watch is in the arm that answers now, and the half of the other arm
    no call reached is gone; CFRetain, which the chain does not name, is
    still CoreGraphics' bridge's. **m32run --protos** under the switch sends
    three CFReleases through the dispatch: of an image the guest was only
    shown, of a colour it made, and of a string it was only shown. The first
    is said and declined, the second is the guest's own and not said, the
    third is said and let through. Without the switch nothing is said.
    """
    print("\nIOS32_CFWATCH prints where CFRelease is answered")
    import os

    def said(on: bool) -> list:
        env = dict(os.environ)
        env.pop("IOS32_CFWATCH", None)
        if on:
            env["IOS32_CFWATCH"] = "1"
        r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--protos", "--classes", "0"],
                           capture_output=True, text=True, timeout=120, env=env,
                           errors="replace")
        if r.returncode != 0:
            raise SystemExit(f"m32run --protos failed:\n{r.stdout[-2000:]}\n{r.stderr[-2000:]}")
        return re.findall(r"ios32: cfwatch CFRelease of 0x[0-9a-f]+ \((\S+), count \d+\) the "
                          r"ledger did not count, from (?:0x)?[0-9a-f]+: (.+)$", r.stderr, re.M)

    check("an image only shown is said and declined, a string only shown said and let "
          "through, and a colour the guest made is not said",
          said(True), [("__NSCFType", "declined"), ("__NSCFString", "let through")])
    check("without the switch nothing is said", said(False), [])
    ob = read_source("core/src/bridge/objc_bridge.mm")
    cg = read_source("core/src/bridge/cg_bridge.mm")
    oarm = ob[ob.index('    if (sym == "_CFRelease" || sym == "_ios32_collection_release") {'):]
    oarm = oarm[:oarm.index("}  // and on into case 109")]
    check("the watch is in the arm the chain answers with, before the release it reports",
          ('static const bool cfwatch = getenv("IOS32_CFWATCH") != nullptr;' in oarm,
           "if (__builtin_expect(cfwatch, 0) && !owed) {" in oarm,
           oarm.index("ios32: cfwatch CFRelease of") < oarm.index("if (released) [obj release];"),
           '{"_CFRelease", 108},' in ob,
           # Every way out of the arm is an answer: nothing is left to a bridge.
           oarm.count("r.handled = true;\n        return r;"),
           oarm.count("r.handled = true;\n            return r;")),
          (True, True, True, True, 1, 1))
    core = ob[ob.index("BridgeResult ObjCBridge::dispatchCore(Interpreter& interpreter, "
                       "uint32_t import_index) {"):]
    check("...which is entered before the bridges are asked, and records no route",
          (core.index("const uint16_t entry = objcEntry(import_index);")
           < core.index("for (Route which : {Route::Gles, Route::Al, Route::Cg, "
                        "Route::Audio, Route::Libc}) {"),
           core.count("route_[import_index] = which;")), (True, 1))
    check("CoreGraphics' bridge answers CFRetain and has no CFRelease of its own",
          ('if (sym == "_CFRetain" || ' in cg, 'sym == "_CFRelease"' in cg, "IOS32_CFWATCH" in
           cg[cg.index('if (sym == "_CFRetain" || sym == "_ios32_collection_retain") {'):][:2600],
           "getenv(\"IOS32_CFWATCH\")" in cg),
          (True, False, False, False))
    doc = (ROOT / "docs/debugging.md").read_text()
    check("docs/debugging.md names the switch", "`IOS32_CFWATCH=1`" in doc, True)


@tier("anywhere")
def check_two_text_bridges_the_crawl_found_missing() -> None:
    """CTRunGetAdvancesPtr and CFNumberFormatterCreateNumberFromString.

    Guests of a crawl stopped on them.
    """
    print("\ntwo text bridges the crawl found missing")
    cg = read_source("core/src/bridge/cg_bridge.mm")
    check("the advances are mirrored apart from the positions",
          ('sym == "_CTRunGetStringIndicesPtr" || sym == "_CTRunGetAdvancesPtr") {' in cg,
           "uint32_t& mirror = run_arrays_[{run, advances ? 9u : width}];" in cg),
          (True, True))
    check("a number is made from a string with the range read and written back",
          ('if (sym == "_CFNumberFormatterCreateNumberFromString") {' in cg,
           "if (n && ranged) putRange(rp, r);" in cg),
          (True, True))


_NULLS_STUB = """--- !tapi-tbd
tbd-version: 4
targets:         [ armv7-ios ]
install-name:    '/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics'
exports:
  - targets:     [ armv7-ios ]
    symbols:     [ _CGColorSpaceCreatePattern, _CGImageSourceCreateIncremental, _CGColorRelease,
                   _CFDataGetLength, _CGColorGetConstantColor ]
...
"""

# _pattern: 1 for a colour space of a pattern without a base. _incremental: 1 for a source of images.
# _release: 7 past a release of nothing. _length and _constant: 9 and what they answered.
_NULLS = """
    .globl _pattern
_pattern:
    push {r7, lr}
    mov r0, #0
    bl _CGColorSpaceCreatePattern
    cmp r0, #0
    movne r0, #1
    pop {r7, pc}
    .globl _incremental
_incremental:
    push {r7, lr}
    mov r0, #0
    bl _CGImageSourceCreateIncremental
    cmp r0, #0
    movne r0, #1
    pop {r7, pc}
    .globl _release
_release:
    push {r7, lr}
    mov r0, #0
    bl _CGColorRelease
    mov r0, #7
    pop {r7, pc}
    .globl _length
_length:
    push {r7, lr}
    mov r0, #0
    bl _CFDataGetLength
    add r0, r0, #9
    pop {r7, pc}
    .globl _constant
_constant:
    push {r7, lr}
    mov r0, #0
    bl _CGColorGetConstantColor
    add r0, r0, #9
    pop {r7, pc}
"""


@tier("mac")
def check_a_null_the_header_allows_is_passed_on() -> None:
    """A null first token is a word of its own where the SDK's header says it may be one.

    CGColorSpaceCreatePattern(NULL) is the colour space of a pattern that brings its own colours. A null in
    the first position was refused whatever the header said, so the guest was given no colour space, made no
    colour of its pattern and drew its page's ground black: eight apps of a crawl asked. 296 functions name
    that argument nullable (the tag 'o'); each was called with one, and the one that is stopped by it,
    CGColorGetConstantColor, is still refused, as is every function whose header says nothing."""
    print("\na null the header allows is passed on")
    with tempfile.TemporaryDirectory() as tmp:
        image = asm_image(Path(tmp), _NULLS, _NULLS_STUB)
        names = subprocess.run(["xcrun", "nm", str(Path(tmp) / "a.dylib")], capture_output=True, text=True).stdout
        at = {name: int(addr, 16) for addr, name in re.findall(r"^([0-9a-f]+) . _(\w+)$", names, re.M)}
        entries = ("pattern", "incremental", "release", "length", "constant")
        r = subprocess.run([str(M32RUN), str(image), "--classes", "0",
                            *(word for name in entries for word in ("--guestcall", hex(at[name])))],
                           capture_output=True, text=True, timeout=120)
    said = [int(m or "0", 16) for m in
            re.findall(r"^  call 0x[0-9a-f]+  returned (?:zero|.*0x([0-9a-f]+)).*$", r.stdout, re.M)]
    check("a pattern's colour space without a base, a source of images still arriving, a release of nothing",
          (r.returncode, dict(zip(entries, said))),
          (0, {"pattern": 1, "incremental": 1, "release": 7, "length": 9, "constant": 9}))
    refused = sorted(set(re.findall(r"(_C\w+) was handed 0 for argument 1", r.stdout + r.stderr)))
    check("...and what is still refused", refused, ["_CFDataGetLength", "_CGColorGetConstantColor"])
    gen = read_source("core/src/bridge/generated_bridges.mm")
    check("the table says so of every one", len(re.findall(r"^IOS32_GEN(?:\(|_CB\(.*\), )(?:\w+, )?'\w', 'o'", gen, re.M)), 296)


@tier("anywhere")
def check_null_cf_receiver() -> None:
    """A null token in the first position is refused, not handed to the framework.

    The generated bridges take a CoreFoundation token as 'h' when the SDK says
    it may be null and 'N' when it says it may not, and a word that is not a
    token this side gave out has always been refused: the call is not made and
    the guest gets the zero it would have got from an unbridged symbol. The
    reason is in the comment on Frame::refuse -- handing a framework something
    that is not a token faults above this bridge's boundary and takes the
    launcher down with the app.

    Zero went straight through that. Most of CoreFoundation says nothing about
    nullability -- CFData.h has no CF_ASSUME_NONNULL_BEGIN in it at all -- so
    CFDataGetLength is generated nullable, CFDataGetLength(NULL) reaches
    __CF_IS_OBJC and dereferences zero, and the host is simply gone. Measured,
    that is a screenshot of the iOS home screen, an .ips naming CFDataGetLength
    under gen_CFDataGetLength, and nothing in the guest's own log at all.

    The first position only. A null elsewhere in CoreFoundation is routinely
    meaningful -- a base URL, a set of format options, a callbacks struct --
    and it is the object a function is *about* that gets dereferenced. And an
    allocator is the exception in that position: a null CFAllocatorRef means
    kCFAllocatorDefault, which is how every CF creation function is called,
    so refusing it would break all of them. So is an argument the header names
    nullable, 'o': see check_a_null_the_header_allows_is_passed_on.
    """
    print("\nnull CoreFoundation receivers")
    src = read_source("core/include/ios32/generated_marshal.h")
    check("a null first-position token is refused",
          "if (f.taken() == 1) f.refuse(0);" in src
          and "unsigned taken() const { return taken_; }" in src, True)
    check("...and an allocator in that position still means the default",
          "constexpr bool allocator =" in src
          and "__CFAllocator>::value;" in src
          and "} else if constexpr (tag != 'o' && !allocator && !random_source) {" in src, True)
    # So does a random source: kSecRandomDefault is NULL.
    check("...and so does a random source, whose only value is NULL",
          "std::is_same<typename std::remove_cv<P>::type, __SecRandom>::value;" in src
          and "struct __SecRandom;" in src, True)
    # The nonnull case is unchanged: it was already refused wherever it appears.
    check("...and an annotated nonnull is still refused wherever it is",
          "if constexpr (tag == 'N' || detail::neverNull<P>()) {\n                    f.refuse(0);" in src,
          True)
    # The copy functions, whose first position is the allocator: the source
    # is the first token after it, and the generator names it nonnull. The
    # CF container copies are hand-written now (a copy of a plain-pointer
    # container must be told it is one); the rest are still generated.
    gen = read_source("core/src/bridge/generated_bridges.mm")
    check("...and so is the source of a Create...Copy, which follows the allocator",
          ("IOS32_GEN(CFAttributedStringCreateCopy, 'h', 'h', 'N')" in gen,
           "IOS32_GEN(CFArrayCreateCopy," in gen),
          (True, False))
    # And the address book's refusal answers a list that can be walked.
    cg = read_source("core/src/bridge/cg_bridge.mm")
    i = cg.find('sym == "_ABPersonCreatePeopleInSourceWithVCardRepresentation") {')
    check("...and the address book's everyone is an empty array, not a null one",
          i >= 0 and "CFArrayCreate(kCFAllocatorDefault, nullptr, 0," in cg[i:i + 300],
          True)
    # The rest of the family the crawl met: asked for its status, told no;
    # asked to make or keep a person, told it did not happen.
    check("...and its status is Denied, and the writes are refused",
          ('sym == "_ABAddressBookGetAuthorizationStatus") {\n            ret(2);' in cg,
           'sym == "_ABPersonCreate"' in cg, 'sym == "_ABAddressBookHasUnsavedChanges"' in cg),
          (True, True, True))
    # Its settings are the phone's own and are not contacts: a guest may ask the
    # sort ordering from -loadView.
    check("...and its sort ordering and name format are the real ones",
          ('"/System/Library/Frameworks/AddressBook.framework/AddressBook", RTLD_LAZY);' in cg,
           'sym == "_ABPersonGetSortOrdering"' in cg,
           'sym == "_ABGroupCopyArrayOfAllMembers"' in cg),
          (True, True, True))


@tier("anywhere")
def check_run_delegate() -> None:
    """The four functions a guest hands Core Text, and what is not shared.

    kCTRunDelegateAttributeName over a range tells Core Text to ask the
    delegate for the room to leave rather than measuring glyphs, which is how
    an app of 2011 puts an image inline in text; CTRunDelegateCreate was the
    last framework function in the census that the SDK actually has.

    Two facts, and neither is the call being made:

      * the callbacks struct cannot be handed over. It is five words in the
        guest and five double words here, so the four function pointers live at
        4, 8, 12 and 16 and are read one at a time -- and only for version 1,
        because that is the only layout Core Text has ever defined and reading
        any other as though it were would take the pointers out of the wrong
        words.
      * dealloc is installed whether or not the guest asked for one, because it
        is what frees the record the other three read from. The three
        measurements are the opposite: offered only when the guest supplied
        one, because Core Text has its own answer for an absent callback and a
        thunk answering zero is a different answer wearing the same face.
    """
    print("\nCore Text run delegates")
    src = read_source("core/src/bridge/cg_bridge.mm")
    for off, field in ((4, "dealloc_fn"), (8, "ascent_fn"),
                       (12, "descent_fn"), (16, "width_fn")):
        check(f"...{field} is read at the guest's offset {off}",
              f"d->{field} = memory.read<uint32_t>(cbs + {off});" in src, True)
    check("...and only a version this layout describes is read at all",
          "version != kCTRunDelegateVersion1" in src, True)
    check("...dealloc is installed either way, because it frees the record",
          "host.dealloc = runDelegateDealloc;" in src, True)
    for which in ("Ascent", "Descent", "Width"):
        check(f"...and get{which} only when the guest supplied one",
              f"host.get{which} = d->{which.lower()}_fn ? runDelegate{which}"
              in src, True)
    # A float's bits in r0, because this ABI keeps floating point in the core
    # registers -- the same reason the argument reader walks everything as
    # words. Widening the whole 64-bit return would read the wrong half.
    check("...and a CGFloat answer is the low word, read as a float",
          "const uint32_t bits = static_cast<uint32_t>(rv);" in src
          and "memcpy(&f, &bits, 4);" in src, True)


@tier("anywhere")
def check_socket_streams() -> None:
    """CFNetwork's socket half, refused the way its HTTP half already was.

    An analytics SDK's -[GANTCPSocket connect:port:] does not go through
    CFNetwork's HTTP at all: it resolves a name with CFHostCreateWithName, asks
    for a read/write stream pair to what came back, and puts a client on both
    ends of it. Three of those had no answer, and an import with no bridge
    kills the thread that called it -- which is the hang the refusal beside
    them exists to prevent, arriving by another route.

    Two facts. The pair-maker answers nothing in r0 and everything through two
    out-parameters, so the refusal has to be written where the caller will go
    looking for it -- which is also the failure CFSocketStream.h documents. And
    the write-side client was missing while the read side was already here
    because the generator refuses both for the callback they take, and only one
    of the two was ever picked up by hand.
    """
    print("\nCFNetwork's socket half")
    src = read_source("core/src/bridge/cg_bridge.mm")
    check("the host and the stream pair are refused with the rest",
          '"_CFHostCreateWithName"' in src
          and '"_CFStreamCreatePairWithSocketToCFHost"' in src, True)
    # The fourth and fifth arguments: r3, then the first word off the stack.
    check("...and both stream references are cleared, where the caller looks",
          "clear(cpu.r[3]);" in src
          and "clear(memory.read<uint32_t>(cpu.sp()));" in src, True)
    check("...bounded first, because the pointers are the guest's",
          "memory.regionEnd(p) >= static_cast<uint64_t>(p) + 4" in src, True)
    # Both twins in the same list, so an edit to one is an edit next to the
    # other rather than to a symbol standing on its own.
    check("...and the write-side client answers beside the read-side one",
          '"_CFWriteStreamSetClient"' in src
          and '"_CFReadStreamSetClient"' in src, True)
    refused = (ROOT / "docs/generated_bridges_refused.txt").read_text()
    check("...which the generator will not write for either",
          "_CFWriteStreamSetClient" in refused, True)


@tier("anywhere")
def check_path_arcs() -> None:
    """The two arcs, and the argument that is not a whole word.

    A guest may draw every button it has with CGPathAddArc, which had no
    answer. The transform is the same problem the rest of the CGPath family has
    -- six floats where the host wants six doubles -- and is read through the
    same widening copy.

    The last argument is the one thing the two arcs do not share.
    CGContextAddArc really is declared to take an `int` there and CGPathAddArc
    a `bool`, so one is a whole word and the other is a byte with nothing
    promised above it. Reading the path one as a word would be a flag that is
    set whenever the caller left anything in the top three bytes.
    """
    print("\nCGPath arcs")
    src = read_source("core/src/bridge/cg_bridge.mm")
    path = re.search(r'if \(sym == "_CGPathAddArc"\) \{(.*?)\n    \}', src, re.S)
    ctx = re.search(r'if \(sym == "_CGContextAddArc"\) \{(.*?)\n    \}', src, re.S)
    check("the path arc is answered at all", path is not None, True)
    check("...reading its transform through the widening copy",
          "xform_ptr(a.u(), &t)" in (path.group(1) if path else ""), True)
    check("...and its clockwise flag as a byte",
          "(a.u() & 0xffu) != 0" in (path.group(1) if path else ""), True)
    check("...while the context arc, whose argument is an int, reads a word",
          "int clockwise = a.i();" in (ctx.group(1) if ctx else ""), True)


@tier("anywhere")
def check_image_mask() -> None:
    """The mask half of CGImageCreate.

    There was no bridge for CGImageMaskCreate, so a guest whose menu action
    builds a mask stopped there -- with the row's sound already played, which
    is an app whose buttons answer and then do nothing.

    The generator will not write it: the decode array is CGFloat, a pair of
    floats in the guest and a pair of doubles here, which is the same reason
    _CGImageCreate and its other siblings are hand-written. A mask has one
    component, so that array is one pair rather than one per component.
    """
    print("\nCGImageMaskCreate")
    src = read_source("core/src/bridge/cg_bridge.mm")
    mask = re.search(r'if \(sym == "_CGImageMaskCreate"\) \{(.*?)\n    \}', src, re.S)
    check("the mask is answered at all", mask is not None, True)
    body = mask.group(1) if mask else ""
    # One pair, read from the guest's memory as floats and widened by the
    # assignment into CGFloat -- the same crossing _CGImageCreate makes.
    check("...its decode array is the one pair a single component has",
          "CGFloat dv[2] = {0, 0};" in body
          and "dv[0] = memory.read<float>(decode);" in body
          and "dv[1] = memory.read<float>(decode + 4);" in body, True)
    check("...bounded before it is read, because the pointer is the guest's",
          "memory.regionEnd(decode) >= decode + 8ull" in body, True)
    # Null is the identity mapping and is what every caller here passes, so an
    # array that is not there must not become a pair of zeroes.
    check("...and no array means no array, rather than a decode of nothing",
          "given ? dv : nullptr" in body, True)
    refused = (ROOT / "docs/generated_bridges_refused.txt").read_text()
    check("...which the generator will not write", "_CGImageMaskCreate" in refused,
          True)


@tier("local")
def check_a_kept_view_context_is_the_views_store() -> None:
    """A view's -drawRect: context used after that -drawRect: returned draws where the view shows it.

    On iPhone OS a view's backing store was one bitmap and its context one
    context from display to display. A game of the era kept the context its
    first -drawRect: was handed, drew every later frame into it and sent
    -setNeedsDisplay. UIKit now makes a context for each display, the kept
    one draws nowhere, and the game's screen was black for the whole session.

    The first use of such a context after its -drawRect: returned gives the
    view a bitmap of its own, the size of the view in points, and the guest's
    word for the context comes to name it. Every later -drawRect: of the view
    has it as the current context and ends by drawing it into UIKit's.

    **m32run --viewstore** is the game: a view whose first context is kept and
    drawn into between displays through the guest's own C calls, and a view
    that uses its context only inside its -drawRect:. The first is shown what
    was drawn, the right way up, from display to display, cleared first if the
    view clears its context, and across a change of size; the second has no
    store and its word is the context it was. IOS32_KEPT_VIEW_CONTEXT=0 is the
    arm in which the drawing goes to the dead context and the display is empty.
    """
    print("\na kept view context is the view's store")
    import os

    def ask(off: bool) -> dict:
        env = dict(os.environ)
        env.pop("IOS32_KEPT_VIEW_CONTEXT", None)
        if off:
            env["IOS32_KEPT_VIEW_CONTEXT"] = "0"
        r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--viewstore", "--classes", "0"],
                           capture_output=True, text=True, timeout=120, env=env)
        if r.returncode != 0:
            raise SystemExit(f"m32run --viewstore failed:\n{r.stdout}\n{r.stderr}")
        out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
        out = out[out.index("== a view's context, kept past its drawRect: =="):]
        return dict(re.findall(r"^  (\S.*?)\s\s+(\S.*)$", out, re.M))

    white, red, none = "ffffffff", "0000ffff", "00000000"
    want = {
        "the guest's calls are answered": "yes",
        "inside its drawRect: the context is itself": "yes",
        "the first display": white,
        "views with a store": "1",
        "the kept word names the store": "yes",
        "the store is the view's size in points": "8x6",
        "the context of the first display got": none,
        "the second display": white,
        "the third display, top and bottom": f"{red} {white}",
        "the fourth display, nothing drawn since": f"{red} {white}",
        "a view that clears, displayed": f"{none} {none}",
        "the store after the view grew": "16x6",
        "the sixth display, old part and new": f"{white} {none}",
        "the view that kept nothing has no store": "yes",
        "its second display": none,
    }
    got = ask(False)
    check("what a guest draws into a kept context is what the view's next display shows",
          {k: got.get(k) for k in want}, want)
    off = ask(True)
    check("...and without the store it went to the dead context and the display was empty",
          (off.get("views with a store"), off.get("the kept word names the store"),
           off.get("the context of the first display got"), off.get("the second display")),
          ("0", "no", white, none))
    # What the harness has no UIKit to ask: the two ends in the trampoline, the
    # current context, and the places a guest's word for a context is read.
    tramp = read_source("core/src/bridge/objc_bridge.mm")
    head = tramp[tramp.index(
        "void trampolineCall(ffi_cif* cif, void* ret, void** avalues, Trampoline* t) {"):]
    head = head[:head.index("A finished session's answers coming back")]
    check("a -drawRect: is ended however the call is left, with the context UIKit made for it",
          ("~ViewDrawn() {\n            if (cg) cg->endDrawRect(view, ctx);" in head,
           "view_drawn.ctx = (void*)UIGraphicsGetCurrentContext();\n"
           "        b->cg().noteDrawRect(" in head),
          (True, True))
    cg = read_source("core/src/bridge/cg_bridge.mm")
    note = cg[cg.rindex("void CgBridge::noteDrawRect(void* view, void* ctx) {"):]
    note = note[:note.index("\n}\n")]
    check("...and begun where the view is noted, on a device and on the harness alike",
          ("beginDrawRect(view, ctx);" in note,
           "void CgBridge::noteDrawRect(void* view, void* ctx) { beginDrawRect(view, ctx); }" in cg),
          (True, True))
    store = read_source("core/src/bridge/cg_bridge/view_store.mm")
    begin = store[store.index("void CgBridge::beginDrawRect(void* view, void* ctx) {"):]
    begin = begin[:begin.index("\n}\n")]
    end = store[store.index("void CgBridge::endDrawRect(void* view, void* ctx) {"):]
    end = end[:end.index("\n}\n")]
    check("a view with a store draws into it: it is the current context of its -drawRect:",
          ("UIGraphicsPushContext(store);" in begin,
           "if (d.pushed && UIGraphicsGetCurrentContext() == d.pushed) UIGraphicsPopContext();"
           in end,
           end.index("UIGraphicsPopContext();") < end.index("drawViewStore(s->second, ctx);")),
          (True, True, True))
    check("...cleared only for a view that clears its context, and only where it is redrawn",
          ("if (clears) {" in begin,
           "CGContextGetClipBoundingBox(static_cast<CGContextRef>(ctx))" in begin,
           "CGContextResetClip(store);" in begin),
          (True, True, True))
    facts = store[store.index(
        "bool viewFacts(void* view, uint32_t* w, uint32_t* h, bool* clears) {"):]
    facts = facts[:facts.index("\n}\n")]
    check("...and sized by UIView's own answers, not a guest override's",
          ("[UIView instanceMethodForSelector:bounds_sel]" in facts,
           "[UIView instanceMethodForSelector:clears_sel]" in facts),
          (True, True))
    draw = store[store.index("void CgBridge::drawViewStore(const ViewStore& vs, void* ctx) {"):]
    draw = draw[:draw.index("\n}\n")]
    check("the store replaces what the display's context holds, the right way up",
          ("CGContextSetBlendMode(c, kCGBlendModeCopy);" in draw,
           "CGContextScaleCTM(c, 1, -1);" in draw),
          (True, True))
    used = store[store.index("void* CgBridge::keptContextUsed(void* ctx, ObjCBridge& objc) {"):]
    used = used[:used.index("\n}\n")]
    check("only a context whose -drawRect: returned is a kept one, on the main thread, "
          "by its own word",
          ("if (!ctx || !pthread_main_np()) return ctx;" in used,
           "if (it == kept_.end() || !it->second.returned) return ctx;" in used,
           "if (objc.existingHandleFor(ctx) != k.handle) return ctx;" in used,
           "objc.handleBecame(k.handle, ctx, vs.ctx, false)" in used),
          (True, True, True, True))
    geo = read_source("core/src/bridge/cg_bridge/call_geometry_uikit_cf.mm")
    cur = geo[geo.index('if (sym == "_UIGraphicsGetCurrentContext") {'):]
    cur = cur[:cur.index("return true;")]
    check("the word UIGraphicsGetCurrentContext answered is what is watched",
          "give(c);" in cur and "noteContextHanded(c, cpu.r[0]);" in cur, True)
    marshal = read_source("core/include/ios32/generated_marshal.h")
    check("every C call that names a context asks, generated or written by hand",
          ("if constexpr (std::is_same<typename std::remove_cv<P>::type, CGContext>::value) {\n"
           "                p = f.objc().cg().keptContext(p, f.objc());" in marshal,
           "return g ? keptContext(objc.objectFor(g), objc) : nullptr;" in cg),
          (True, True))
    hdr = read_source("core/include/ios32/cg_bridge.h")
    check("...at the cost of one load where no -drawRect: context was ever handed out",
          "return kept_returned_.load(std::memory_order_relaxed) ? keptContextUsed(ctx, objc) "
          ": ctx;" in hdr, True)
    pdf = read_source("core/src/bridge/cg_bridge/call_contexts_patterns_pdf.mm")
    get = pdf[pdf.index('if (sym == "_CGBitmapContextGetData") {'):]
    get = get[:get.index("auto c = static_cast<CGContextRef>(ctx);")]
    check("a guest that only holds its context, or asks for its bytes, is answered as it was",
          ("void* ctx = own(a.u());" in get,
           "auto own = [&](uint32_t g) -> void* { return g ? objc.objectFor(g) : nullptr; };" in cg,
           "if (void* p = own(a.u())) CGContextRetain(static_cast<CGContextRef>(p));" in pdf),
          (True, True, True))
    check("the stores go with the session",
          "CgBridge::~CgBridge() {\n    for (auto& s : view_store_)" in store, True)


@tier("mac")
def check_an_image_shows_the_guests_buffer_as_the_turn_ends() -> None:
    """An image over a buffer the guest goes on writing shows, given to a layer, what the buffer holds.

    A game that draws its own picture kept one image over its frame buffer
    and handed its layer a copy of it each frame. The bytes the image is made
    of are a copy of the guest's, read again only where an image was made or
    drawn, and a layer's contents are neither: the screen stayed as black as
    the buffer had been when the game made the image. An iPhone 5 on iOS 9
    reads the buffer as the turn's changes are committed
    (tools/devprobe/cases/fw_layer_bytes.m). Of a part cut out of a larger
    image only its own pixels are read, since a game may draw a hundred of
    them a frame out of one picture.
    """
    print("\nan image shows the guest's buffer as the turn ends")
    with tempfile.TemporaryDirectory() as tmp:
        image = asm_image(Path(tmp), "    .globl _nothing\n_nothing:\n    bx lr\n")
        r = subprocess.run([str(M32RUN), str(image), "--shown-images", "--classes", "0"],
                           capture_output=True, text=True, timeout=120)
    said = dict(re.findall(r"^  ([^:\n]+): (.*)$", r.stdout, re.M))
    check("a layer is given the bytes of now, and those written after it in the same turn",
          [said.get(k) for k in ("written and shown to nobody", "given to a layer",
                                 "written after that, as the turn ends", "written a turn later", "a copy of it")],
          ["red", "green", "blue", "blue", "white"])
    check("a part has its own pixels read, and no more",
          [said.get(k) for k in ("a part of a part, read again", "the part, read again")],
          ["red, the part around it red white, the rest white", "red red, the rest white white"])
    calls = read_source("core/src/bridge/cg_bridge.mm")
    part = calls[calls.index('if (sym == "_CGImageCreateWithImageInRect") {'):]
    draw = calls[calls.index('if (sym == "_CGContextDrawImage") {'):]
    check("the guest's own calls ask for them: a part noted as it is cut, an image read as it is drawn",
          ("partOfImage(part, img," in part[:part.index("return true;")],
           draw.index("refreshImage(memory, img);") < draw.index("CGContextDrawImage(c, r, img);")), (True, True))
    sends = read_source("core/src/bridge/objc_bridge.mm")
    arm = sends[sends.index('(strcmp(sel_name, "setContents:") == 0 ||'):]
    check("...and an image view's setter and a UIImage's making are asked as a layer's is",
          [f'"{n}"' in arm[:arm.index("CgBridge::imageIsShown(*this,")]
           for n in ("setImage:", "imageWithCGImage:", "initWithCGImage:")], [True] * 3)


@tier("mac")
def check_a_bitmap_contexts_bytes_are_the_guests_to_read_and_write() -> None:
    """CGBitmapContextGetData answers for a context CoreGraphics allocated the bytes of.

    A guest that blurs a picture in place makes a context with no buffer,
    draws the picture into it, works on the bytes and makes an image of the
    context. The bytes had no address in its space, and it was told there
    were none; one that did not ask for nil wrote from address nought on,
    over what it had there.

    **m32run --contextbytes** draws into contexts of four shapes and reads the
    pointer, writes through the pointer and reads the image, and lets
    contexts go.
    """
    print("\na bitmap context's bytes are the guest's to read and write")
    with tempfile.TemporaryDirectory() as tmp:
        image = asm_image(Path(tmp), "    .globl _nothing\n_nothing:\n    bx lr\n")
        r = subprocess.run([str(M32RUN), str(image), "--contextbytes", "--classes", "0"],
                           capture_output=True, text=True, timeout=120)
    out = r.stdout[r.stdout.find("where a bitmap context's bytes are"):] if r.returncode == 0 else r.stderr[-2000:]
    said = re.findall(r"([^:;\n]+): (yes|NO)\b", out)
    check("each of four contexts has its bytes, seen from both sides, and one address",
          ([m[0].strip() for m in re.finditer(r"(?m)^  (?:a screen|a small one|a long row|grey): rows of \d+, bytes$", out)],
           [(q.strip(), a) for q, a in said[:20]]),
          (["a screen: rows of 2560, bytes", "a small one: rows of 32, bytes", "a long row: rows of 1024, bytes",
            "grey: rows of 64, bytes"],
           [(q, "yes") for q in ("all of it the guest's to write", "drawn, and read", "written, and in the image",
                                 "drawn over, and read", "the same when asked again")] * 4))
    check("two at once are apart, their pages go with them, and a buffer of the guest's own is the one it gave",
          [(q.strip(), a) for q, a in said[20:]],
          [(q, "yes") for q in ("two at once are two", "the pages of those that have gone are given back",
                                "over the guest's own buffer, the buffer", "no context, no bytes")])
    pdf = read_source("core/src/bridge/cg_bridge/call_contexts_patterns_pdf.mm")
    get = pdf[pdf.index('if (sym == "_CGBitmapContextGetData") {'):]
    ask = get.find("ret(contextBytes(ctx, objc));")
    check("the call answers with them, but for a context a view draws with",
          0 < get.find("!aViewDrawsWith(ctx) && CGBitmapContextGetData(c)) {") < ask < get.index("return true;") + 1
          if ask >= 0 else False, True)


@tier("local")
def check_a_bitmap_context_is_made_with_rows_that_are_not_whole_pixels() -> None:
    """A bitmap context asked for with a row that is not whole pixels is made, with the row rounded down.

    A guest sizes a label's bitmap from the measured width of its text, a
    float: 120 pixels wide and (unsigned)(120.77 * 4) = 483 bytes a row.
    iPhone OS's CoreGraphics made that context. Today's refuses a context
    whose row is not a multiple of the pixel's bytes, and _CGBitmapContextCreate
    handed the guest NULL: the image of a NULL context is NULL, the UIImage
    made of it nil, and the nil went into a dictionary, which raises.

    **m32run --skippad** asks this host's CoreGraphics first, which has to
    refuse or the arm shows nothing, and then CgBridge::bitmapContext, which
    is the whole of the call: a context over the guest's own bytes, 120 wide
    in rows of 480, whose image after a fill is there with its last pixel
    filled. A row short of the width, a row of whole pixels and a pixel of
    one byte are not asked again.
    """
    print("\na bitmap context is made with rows that are not whole pixels")
    r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--skippad", "--classes", "0"],
                       capture_output=True, text=True, timeout=120)
    if r.returncode != 0:
        raise SystemExit(f"m32run --skippad failed:\n{r.stdout}\n{r.stderr}")
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
    got = dict(re.findall(r"^  (\S.*?)\s\s+(\S.*)$", out, re.M))
    check("this host's CoreGraphics refuses 120 pixels in rows of 483 bytes",
          got.get("rows of 483 bytes for 120 pixels: this host's context"), "refused")
    check("...and the guest's call makes it, over its own bytes, in rows of 480",
          got.get("rows of 483 bytes for 120 pixels: the guest's context"),
          "made, 120 wide in rows of 480, over the guest's bytes")
    check("...whose image, after a fill, is the whole label",
          got.get("rows of 483 bytes for 120 pixels: filled, its image"),
          "120x32, its last pixel filled")
    check("...and only a row that holds the width in pixels of several bytes is asked again",
          got.get("the row asked again with"),
          "483 for 120: 480, 481 for 121: 0, 484 for 120: 0, 123 of gray for 121: 0, "
          "121 of 16-bit pixels for 60: 120")
    calls = read_source("core/src/bridge/cg_bridge.mm")
    k = calls.index('if (sym == "_CGBitmapContextCreate") {')
    w = calls.index('if (sym == "_CGBitmapContextCreateWithData") {')
    check("_CGBitmapContextCreate and ...WithData are made that way",
          ("bitmapContext(data ? memory.host(data) : nullptr, w, h, bpc, bpr" in calls[k:w],
           "wholePixelRow(w, bpc, bpr" in calls[w:w + 1800]),
          (True, True))


@tier("local")
def check_a_skipped_byte_is_opaque_in_what_the_host_draws_from() -> None:
    """An image over pixels with a skipped byte is made from a copy in which that byte is 0xFF.

    Eight bits a component, thirty-two a pixel, and kCGImageAlphaNoneSkipFirst
    or NoneSkipLast: iPhone OS skipped the fourth byte whatever it held, and a
    game that blits its own frame leaves it zero. The simulator's CoreGraphics,
    drawing such an image scaled into an eight-bit destination without alpha,
    composites it as if the byte were a premultiplied alpha: with zero there
    the result is destination plus source, wrapping at 256, and a view that
    does not clear its context had every frame added onto the last.

    CoreGraphics on this host skips the byte, so no picture drawn here differs.
    **m32run --skippad** asks what the host is handed instead: through what
    _CGBitmapContextCreateImage, _CGDataProviderCreateWithData, _CGImageCreate
    and _CGContextDrawImage end in, the bytes of the image read back from its
    provider have every skipped byte 0xFF and every colour byte the guest's,
    for skip first and skip last in the default order, 32Big and 32Little, and
    the guest's buffer is as the guest wrote it. Which byte is the skipped one
    is CoreGraphics' to say: the image draws the same picture as one made of
    the guest's bytes as they are. IOS32_SKIP_PAD_OPAQUE=0 is the arm in which
    the host is handed the guest's bytes, zero and all.
    """
    print("\na skipped byte is opaque in what the host draws from")
    import os

    def ask(off: bool) -> dict:
        env = dict(os.environ)
        env.pop("IOS32_SKIP_PAD_OPAQUE", None)
        if off:
            env["IOS32_SKIP_PAD_OPAQUE"] = "0"
        r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--skippad", "--classes", "0"],
                           capture_output=True, text=True, timeout=120, env=env)
        if r.returncode != 0:
            raise SystemExit(f"m32run --skippad failed:\n{r.stdout}\n{r.stderr}")
        out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
        out = out[out.index("== the byte a pixel format skips, in what the host draws from =="):]
        return dict(re.findall(r"^  (\S.*?)\s\s+(\S.*)$", out, re.M))

    # The first pixel as the guest wrote it and after its next frame, with
    # the skipped byte where the format has it: first in memory, or last.
    formats = {
        "skip first": True, "skip first, 32 big": True, "skip first, 32 little": False,
        "skip last": False, "skip last, 32 big": False, "skip last, 32 little": True,
    }

    def pixel(first: bool, colours: str, pad: str) -> str:
        return pad + colours if first else colours + pad

    def wanted(pad: str, filled: int) -> dict:
        want = {}
        for name, first in formats.items():
            one = f"{pixel(first, '305070', pad)} pads {filled}/12 colours 12/12"
            two = f"{pixel(first, '375777', pad)} pads {filled}/12 colours 12/12"
            want[f"{name}: a context's image"] = one
            want[f"{name}: a provider's image"] = one
            want[f"{name}: the image drawn after the next frame"] = two
            want[f"{name}: drawn, it is the guest's picture"] = "yes"
            want[f"{name}: the guest's buffers are as it wrote them"] = "yes"
        want["rows of 18 bytes: a provider's image"] = (
            f"{pixel(True, '305070', pad)} pads {filled}/12 colours 12/12")
        want["rows of 18 bytes: the bytes past a row's pixels"] = "kept"
        want["no alpha, 32 bits: a provider's image"] = (
            f"{pixel(False, '305070', pad)} pads {filled}/12 colours 12/12")
        want["a data object's provider: its image"] = (
            f"{pixel(True, '305070', pad)} pads {filled}/12 colours 12/12")
        want["a data object's provider: the data itself"] = "kept"
        want["a context with bytes of its own: its image"] = (
            f"{pixel(True, '000000', pad)} pads {filled}/12 colours 12/12")
        # A fourth byte that is alpha is nobody's to fill, either way.
        want["premultiplied last: a context's image"] = "30507000 pads 0/12 colours 12/12"
        want["premultiplied last: a provider's image"] = "30507000 pads 0/12 colours 12/12"
        return want

    got = ask(False)
    want = wanted("ff", 12)
    check("the host's image has every skipped byte 0xFF and every colour the guest's",
          {k: got.get(k) for k in want}, want)
    off = ask(True)
    want = wanted("00", 0)
    check("...and without the copy it is handed the guest's bytes, the zero with them",
          {k: off.get(k) for k in want}, want)
    # What the harness has no calls to ask: that the four C calls end in what
    # was asked. The half of the bridge they are in is built for the phone.
    cg = read_source("core/src/bridge/cg_bridge.mm")

    def arm(first_line: str) -> str:
        body = cg[cg.index(first_line):]
        return body[:body.index("\n    }\n")]

    def function(first_line: str) -> str:
        body = cg[cg.index(first_line):]
        return body[:body.index("\n}\n")]

    check("a bitmap context's image is made by the one function, for the guest and the harness",
          ("give((void*)createBitmapContextImage(c));"
           in arm('if (sym == "_CGBitmapContextCreateImage") {'),
           "return (void*)createBitmapContextImage(static_cast<CGContextRef>(ctx));"
           in function("void* CgBridge::bitmapContextImage(void* ctx) {")),
          (True, True))
    check("...a provider over the guest's bytes by another",
          ("give((void*)makeGuestProvider(memory, data, size));"
           in arm('if (sym == "_CGDataProviderCreateWithData") {'),
           "return (void*)makeGuestProvider(memory, data, size);"
           in function("void* CgBridge::guestProvider(GuestMemory& memory, uint32_t data, "
                       "uint32_t size) {")),
          (True, True))
    created = arm('if (sym == "_CGImageCreate") {')
    check("...an image is made from the provider chosen for it, the retry too",
          ("imageProvider(memory, provider, w, h, bpc, bpp, bpr, pairs / 2, info);" in created,
           created.count("longer ? longer : provider") == 2,
           "return (void*)imageProvider(memory, static_cast<CGDataProviderRef>(provider), "
           "w, h, bpc, bpp, bpr," in cg),
          (True, True, True))
    check("...and an image is read again from the guest's buffer before it is drawn",
          ("refreshImage(memory, img);" in arm('if (sym == "_CGContextDrawImage") {'),
           "if (!part) return refreshGuestProvider(memory, CGImageGetDataProvider(img));" in cg),
          (True, True))
    chosen = function("CGDataProviderRef imageProvider(GuestMemory& memory, "
                      "CGDataProviderRef provider, size_t w, size_t h,")
    check("the copy is made first, and the guest's own provider read again only without one",
          (chosen.index("skipPaddedProvider(memory, provider, needed, pad)")
           < chosen.index("refreshGuestProvider(memory, provider);"),
           "padded ? (info & ~kCGBitmapAlphaInfoMask) | kCGImageAlphaNoneSkipLast : info"
           in chosen),
          (True, True))
    mask = function("uint32_t skipPadMask(size_t bpc, size_t bpp, CGBitmapInfo info) {")
    check("only eight bits a component and thirty-two a pixel, in a byte order of 32 bits",
          ("if (bpc != 8 || bpp != 32 || !skipPadOpaque()) return 0;" in mask,
           "order != kCGBitmapByteOrderDefault && order != kCGBitmapByteOrder32Big &&" in mask,
           "order != kCGBitmapByteOrder32Little" in mask),
          (True, True, True))
    snap = function("CGImageRef createBitmapContextImage(CGContextRef c) {")
    check("...and a context whose skipped bytes are 0xFF already is CoreGraphics' own image",
          "if (!pad.mask || skipPadFilled(bytes, size, pad)) return CGBitmapContextCreateImage(c);"
          in snap, True)


@tier("local")
def check_an_opaque_views_bytes_are_drawn_without_alpha() -> None:
    """The bytes a guest wrote into an opaque view's context are drawn as pixels without alpha.

    A guest that asks CGBitmapContextGetData for its view's -drawRect: context
    writes its frame into a buffer that stands for the view's backing store on
    iPhone OS: B, G, R and a fourth byte. An opaque view's store skipped that
    byte; any other's read it as premultiplied alpha. A game that blits its
    own frame into an opaque view leaves there what its arithmetic left: 0xFF
    from a plain copy and zero from a blend. Read as alpha, the zero made the
    blended pixels the destination plus the source, and a view that does not
    clear its context had them added onto themselves every frame.

    **m32run --viewbytes** asks for the image the bridge draws those bytes
    from, for a frame whose fourth byte is zero in one row, 0x80 in the next
    and 0xFF in the last. An opaque view's is kCGImageAlphaNoneSkipFirst,
    32Little, with every fourth byte 0xFF and every colour the guest's, and
    drawn three times into a destination that is not cleared it is the
    picture it was drawn once; a view that is not opaque has its bytes as
    they are, premultiplied; and the guest's buffer is as the guest wrote it.
    IOS32_VIEW_BYTES_OPAQUE=0 is the arm in which the opaque view's bytes are
    premultiplied too, and a third draw no longer shows what the first did.
    """
    print("\nan opaque view's bytes are drawn without alpha")
    import os

    def ask(off: bool) -> dict:
        env = dict(os.environ)
        env.pop("IOS32_VIEW_BYTES_OPAQUE", None)
        if off:
            env["IOS32_VIEW_BYTES_OPAQUE"] = "0"
        r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--viewbytes", "--classes", "0"],
                           capture_output=True, text=True, timeout=120, env=env)
        if r.returncode != 0:
            raise SystemExit(f"m32run --viewbytes failed:\n{r.stdout}\n{r.stderr}")
        out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
        out = out[out.index("== the fourth byte of a view's bytes, in what the host draws from =="):]
        return dict(re.findall(r"^  (\S.*?)\s\s+(\S.*)$", out, re.M))

    skipped = {
        "the image's format": "skip first, 32 little, 8 of 32 bits, rows of 16",
        "the image's bytes": "305070ff 3c5c7cff 486888ff pads 12/12 colours 12/12",
        "drawn once": "305070 3c5c7c 486888",
        "drawn three times": "305070 3c5c7c 486888",
        "the third draw shows what the first did": "yes",
    }
    # What a premultiplied pixel with less alpha than colour draws is the
    # host's to say, and is not asked: only that it is not what it drew once.
    alpha = {
        "the image's format": "premultiplied first, 32 little, 8 of 32 bits, rows of 16",
        "the image's bytes": "30507000 3c5c7c80 486888ff pads 4/12 colours 12/12",
        "the third draw shows what the first did": "no",
    }

    def wanted(opaque: dict) -> dict:
        want = {f"an opaque view: {k}": v for k, v in opaque.items()}
        want.update({f"a view that is not opaque: {k}": v for k, v in alpha.items()})
        want["the guest's buffer is as it wrote it"] = "yes"
        want["no bytes, or no size"] = "no image"
        return want

    got = ask(False)
    want = wanted(skipped)
    check("an opaque view's image skips the fourth byte, filled 0xFF, and draws the same every time",
          {k: got.get(k) for k in want}, want)
    off = ask(True)
    want = wanted(alpha)
    check("...and without it the byte is alpha again, and a third draw is not the first",
          {k: off.get(k) for k in want}, want)
    # What the harness has no view to ask: that the draw after a -drawRect: is
    # made from that image, and for whom it is opaque.
    cg = read_source("core/src/bridge/cg_bridge.mm")

    def function(first_line: str) -> str:
        body = cg[cg.index(first_line):]
        return body[:body.index("\n}\n")]

    check("the harness is given the image the view's bytes are drawn from",
          ("return (void*)makeViewBytesImage(bytes, w, h, opaque);"
           in function("void* CgBridge::viewBytesImage(const void* bytes, uint32_t w, uint32_t h, "
                       "bool opaque) {"),
           "CGImageRef img = makeViewBytesImage(memory.host(vb.guest), vb.w, vb.h, opaque);"
           in function("void CgBridge::drawViewBytes(const ViewBytes& vb, void* ctx, "
                       "bool opaque) {")),
          (True, True))
    made = function("CGImageRef makeViewBytesImage(const void* bytes, uint32_t w, uint32_t h, "
                    "bool opaque) {")
    check("...made of a copy, so the guest reads back what it wrote",
          ("void* copy = malloc(size);" in made, "copySkipPadded(copy, bytes, size, pad);" in made,
           "if (opaque && viewBytesOpaque()) {" in made),
          (True, True, True))
    asked = function("bool storeOpaque(void* drawn) {")
    check("opacity is asked of UIView's and CALayer's own getters, not of a guest's override",
          ("[UIView instanceMethodForSelector:opaque_sel]" in asked,
           "[CALayer instanceMethodForSelector:opaque_sel]" in asked,
           "if (c == ui_view) return view_imp((__bridge id)drawn, opaque_sel) != NO;" in asked,
           "if (c == ca_layer) return layer_imp((__bridge id)drawn, opaque_sel) != NO;" in asked),
          (True, True, True, True))
    tramp = read_source("core/src/bridge/objc_bridge.mm")
    i = tramp.index('} else if (t->selector == "drawLayer:inContext:"')
    layer = function("void CgBridge::flushLayerBytes(void* layer, void* ctx) {")
    check("...of the view whose -drawRect: returned, or the layer whose delegate drew",
          ("(__bridge void*)self_obj);" in tramp[tramp.index('if (t->selector == "drawRect:") {'):i],
           "b->cg().flushViewBytes(ctx, layer);" in tramp[i:i + 400],
           "drawViewBytes(vbi->second, ctx, storeOpaque(layer));" in layer),
          (True, True, True))


@tier("local")
def check_a_picture_the_guest_let_go_of_is_given_back() -> None:
    """What the guest made with a Create and released to nothing leaves the handle table too.

    The table takes two references to whatever the guest is handed and kept
    them for the session. A game that draws its own frames makes a CGImage a
    frame from one direct provider over its frame buffer -- 320 by 480,
    thirty-two bits, bitmap info 0 -- shows it and releases it; each image is
    made from a copy of the frame with the skipped byte filled, so the table
    kept 614 KB a frame and the host heap passed fifteen gigabytes in a minute.

    The ledger already counted the Create and the typed release (dispatchCore).
    Now the release that takes the count to nothing queues the entry, and the
    end of the turn gives the table's two back where the ledger still has
    none: for the CoreGraphics kinds the ledger is whole for and whose end
    runs nothing of the guest's. **m32run --cgrelease** makes five hundred
    such images, releasing each and ending a turn: none is left, no copy of
    the frame is left, and the heap has not grown by the frames. An image the
    guest retained or never released stays; a release it does not own is
    declined; an image something of the host's still holds keeps its handle;
    an object the guest was only shown, which the ledger never counted, is
    held as before. IOS32_CG_GIVE_BACK=0 is the arm in which all five hundred
    stay.

    The image the guest shows is under a UIImage it made with
    +imageWithCGImage: on a thread of its own, inside a pool it releases every
    frame. Neither is in the harness, so both are read: an image first handed
    over when its picture is already one of the guest's is held for a turn,
    and a pool's -release on the thread and in the call that made it is let
    through to the pool. IOS32_POOL_RELEASE=0 disposes of the pool unpopped,
    as before.
    """
    print("\na picture the guest let go of is given back")
    import os

    def ask(off: bool) -> dict:
        env = dict(os.environ)
        env.pop("IOS32_CG_GIVE_BACK", None)
        if off:
            env["IOS32_CG_GIVE_BACK"] = "0"
        r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--cgrelease", "--classes", "0"],
                           capture_output=True, text=True, timeout=300, env=env)
        if r.returncode != 0:
            raise SystemExit(f"m32run --cgrelease failed:\n{r.stdout}\n{r.stderr}")
        out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
        out = out[out.index("== a picture the guest made and let go of, "
                            "in what the host still holds =="):]
        return dict(re.findall(r"^  (\S.*?)\s\s+(\S.*)$", out, re.M))

    frames = {
        "images made, each released once": "500 of 500",
        "...of which the handle table still has an object for": "0",
        "...and copies of the frame still held": "0",
        "...the host heap grew by less than 4 MB": "yes",
    }
    kept = {
        "an image retained and released once is still the picture": "yes",
        "...and goes with the release of its last reference": "yes",
        "an image never released is still the picture": "yes",
        "a second release of an image released once is declined": "yes",
        "an image a view still shows keeps its handle": "yes",
        "...and goes when the view lets go": "yes",
        "an object the guest was only shown is held as before": "yes",
    }
    got = ask(False)
    check("five hundred frames' images are gone, their copies of the frame with them",
          {k: got.get(k) for k in frames}, frames)
    check("...and what the guest still holds, or never counted, is where it was",
          {k: got.get(k) for k in kept}, kept)
    off = ask(True)
    check("without the rule the table keeps every one, as it did",
          (off.get("...of which the handle table still has an object for"),
           off.get("...and copies of the frame still held"),
           off.get("...the host heap grew by less than 4 MB"),
           off.get("an image never released is still the picture")),
          ("500", "500", "no", "yes"))
    # What the harness has no calls to ask: that the paths the probe stands
    # in for are the ones a trap takes.
    src = read_source("core/src/bridge/objc_bridge.mm")
    core = src[src.index("BridgeResult ObjCBridge::dispatchCore(Interpreter& interpreter, "
                         "uint32_t import_index) {"):]
    core = core[:core.index("\n}\n")]
    check("a Create's answer is written down, and a typed release that is owed is let go of",
          ("guestOwnsCreated(cpu.r[0]);" in core,
           "if (owed && (owns & kReleasesArgument)) guestLetGoOfItsLast(obj);" in core),
          (True, True))
    cg = read_source("core/src/bridge/cg_bridge.mm")
    check("...CFRelease's too",
          ("if (owed || !ledgered(cpu.r[0])) guestLetGoOfItsLast(obj);" in src,
           "objc.guestLetGoOfItsLast(p);" in cg), (True, False))
    let_go = src[src.index("void ObjCBridge::guestLetGoOfItsLast(const void* obj) {"):]
    let_go = let_go[:let_go.index("\n}\n")]
    may = src[src.index("bool ObjCBridge::guestMayRelease(const void* obj) {"):]
    may = may[:may.index("\n}\n")]
    pool = src[src.index("void ObjCBridge::guestLeftItToAPool(const void* obj) {"):]
    pool = pool[:pool.index("\n}\n")]
    check("only the release that took the ledger's last, and not one left to a pool",
          ("if (last) {\n        t_gave_back_last_of = obj;" in may,
           may.index("t_gave_back_last_of = nullptr;") < may.index("if (!obj) return false;"),
           "if (last_counted) guestGaveBackWhatItMade(obj);" in let_go,
           "t_gave_back_last_of = nullptr;" in pool),
          (True, True, True, True))
    gave = src[src.index("void ObjCBridge::guestGaveBackWhatItMade(const void* obj) {"):]
    gave = gave[:gave.index("\n}\n")]
    kinds = src[src.index("static bool givenBackOnceLetGo(const void* obj) {"):]
    kinds = kinds[:kinds.index("\n}\n")]
    check("the entry is queued for the turn's end, for the kinds the ledger is whole for "
          "and no others",
          ("if (i < objects_retained_.size() && objects_retained_[i]) "
           "transient_handles_.push_back(i);" in gave,
           "cg_.forgetObject(obj);" in gave,
           "if (!ObjCBridge::ledgerIsWholeFor(obj)) return false;" in kinds,
           sorted(re.findall(r"(CG\w+)GetTypeID\(\)", kinds))),
          (True, True, True,
           ["CGColor", "CGColorSpace", "CGDataProvider", "CGFont", "CGGradient", "CGImage",
            "CGPath"]))
    # The wrapper and the pool, which the harness has neither of.
    over = src[src.index("bool ObjCBridge::imageOverAPictureOfTheGuests(void* obj, "
                         "const void* cls) {"):]
    over = over[:over.index("\n}\n")]
    made = src[src.index("uint32_t ObjCBridge::handleFor(void* obj) {"):]
    made = made[:made.index("\n}\n")]
    check("a UIImage over a picture the guest was given is held for a turn",
          ('objc_getClass("UIImage")' in over,
           "if (!under || !givenBackOnceLetGo(under)) return false;" in over,
           "return handles_.count(under) != 0;" in over,
           "} else if (took && over_a_picture) {" in made),
          (True, True, True, True))
    pops = src[src.index("bool ObjCBridge::guestPoolReleasePopsHere(const void* pool, "
                         "const void* cls, uint32_t handle) {"):]
    pops = pops[:pops.index("\n}\n")]
    body = src[src.index("BridgeResult ObjCBridge::msgSendBody("):]
    check("a pool's -release pops it on the thread and in the call that made it, "
          "and nowhere else",
          ("if (!pool || !classDescendsFrom(cls, pool_class)) return false;" in pops,
           "if (it == guest_pools_.end()) return false;" in pops,
           "made.thread != (const void*)pthread_self() || "
           "made.entry != currentGuestEntry()" in pops,
           "j->second.order >= made.order" in pops,
           "noteDrainedPool(handle);" in pops,
           "guestPoolReleasePopsHere(receiver, (const void*)receiver_class," in body),
          (True, True, True, True, True, True))
    doc = read_source("docs/debugging.md")
    check("both switches are written down",
          ("`IOS32_CG_GIVE_BACK=0`" in doc, "`IOS32_POOL_RELEASE=0`" in doc), (True, True))


# What an iPhone 5 on iOS 9.0.2 answered (tools/devprobe/cases/fw_graphics.m
# and floating_point.m), line for line, where this host's CoreGraphics
# answers otherwise.
IOS9_BITMAP_CONTEXTS = (
    "8.32.PremultipliedLast.rgb 8.32.PremultipliedFirst.rgb 8.32.NoneSkipLast.rgb "
    "8.32.NoneSkipFirst.rgb 8.32.PremultipliedFirst|32Little.rgb 8.32.PremultipliedLast|32Big.rgb "
    "8.32.PremultipliedLast|32Little.rgb 8.32.NoneSkipFirst|32Little.rgb "
    "8.32.NoneSkipLast|32Little.rgb 5.16.NoneSkipFirst.rgb 5.16.NoneSkipFirst|16Little.rgb "
    "8.8.Only.none 8.8.None.gray")
IOS9_PNG_RGBA = (
    "89504e470d0a1a0a0000000d49484452000000030000000208060000009d74661a000000017352474200aece1ce9"
    "0000001c69444f5400000002000000000000000100000028000000010000000100000046090fa500000000124944"
    "4154181962f8cfc0d0c0f01f088100000000ffffef34910d000000134944415463f8ffffbfc38964a3130c0c0c8c"
    "007b0408e15ce07bb30000000049454e44ae426082")


@tier("mac")
def check_coregraphics_answers_as_an_iphone_of_ios_9() -> None:
    """Where CoreGraphics on iOS 9 answered otherwise than today's, the bridge answers as iOS 9 did.

    An iPhone 5 on iOS 9.0.2 makes a bitmap context in thirteen of the
    thirty pixel formats asked -- the table iOS has had since iPhone OS 2 --
    and today's makes sixteen bits and floats a component, grey with alpha
    and CMYK too; its five-bit context's bitmap info is 0x6, today's 0x10006
    with a pixel format in it. It matches no colour between spaces: a grey of
    0.5 in the generic RGB, the generic grey, the linear RGB or ITU-R 709
    fills the device's RGB with 0x80, and Display P3 (iOS 9.3) is no space at
    all. It draws a decoded PNG's samples as they are, whatever its gAMA
    says. Its PNG encoder wrote no eXIf and
    no pHYs of 72 dots an inch. And its geometry was NEON's: the identity
    scaled by the denormal 0x00000010 is nought there, with IDC raised.

    **m32run --cgdevice** asks the CgBridge functions the phone's calls end
    in, with what the device's probe asked, and the lines are the device's.
    The generic CMYK still fills through this host's conversion (0x4a4541,
    where the device's naive one made 0x000000), and a sixteen-bit 0x8000
    under an alpha of 0x8034 still draws as 0x7F where the device made each
    channel eight bits before it premultiplied and drew 0x80: neither is
    asked here.
    """
    print("\nCoreGraphics answers as an iPhone of iOS 9")
    r = subprocess.run([str(M32RUN), "--cgdevice"], capture_output=True, text=True, timeout=120)
    if r.returncode != 0:
        raise SystemExit(f"m32run --cgdevice failed:\n{r.stdout}\n{r.stderr}")
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
    got = dict(re.findall(r"^  (\S.*?)\s\s+(\S.*)$", out, re.M))
    check("a bitmap context is made in the pixel formats iOS 9 made one in, and in no other",
          got.get("bitmap contexts made"), IOS9_BITMAP_CONTEXTS)
    hosts = got.get("...of which this host's CoreGraphics makes", "")
    check("...where this host's makes sixteen bits, floats, grey with alpha and CMYK as well",
          [f in hosts.split() for f in ("16.64.PremultipliedLast.rgb", "32.128.NoneSkipLast|Float.rgb",
                                        "8.16.PremultipliedLast.gray", "8.32.None.cmyk")],
          [True] * 4)
    check("a five-bit context's bitmap info is told without today's pixel format",
          (got.get("bitmap info of 5.16.NoneSkipFirst.rgb"),
           got.get("bitmap info of 5.16.NoneSkipFirst|16Little.rgb")),
          ("0x00000006, this host's 0x00010006", "0x00001006, this host's 0x00011006"))
    check("a grey of 0.5 in a named space fills the device's RGB as on the device, and Display P3 is none",
          [got.get("colour space " + n) for n in (
              "kCGColorSpaceSRGB", "kCGColorSpaceGenericRGB", "kCGColorSpaceGenericGray",
              "kCGColorSpaceGenericRGBLinear", "kCGColorSpaceAdobeRGB1998", "kCGColorSpaceDisplayP3",
              "kCGColorSpaceGenericGrayGamma2_2", "kCGColorSpaceITUR_709")],
          ["rgb, 3, 808080ff", "rgb, 3, 808080ff", "monochrome, 1, 808080ff", "rgb, 3, 808080ff",
           "rgb, 3, 808080ff", "null", "monochrome, 1, 808080ff", "rgb, 3, 808080ff"])
    check("...and the generic CMYK is a CMYK space of four",
          (got.get("colour space kCGColorSpaceGenericCMYK") or "")[:9], "cmyk, 4, ")
    check("a decoded PNG of gamma 1.0 draws its samples as they are",
          got.get("decoded png_rgb8_gamma1, drawn"), "ff0000ff00ff00ff0000ffffffffffffc86432ff0a141eff")
    check("...where this host's own draws them colour-matched",
          got.get("decoded png_rgb8_gamma1, drawn by this host's own") !=
          "ff0000ff00ff00ff0000ffffffffffffc86432ff0a141eff", True)
    check("today's PNG has an eXIf and a pHYs of 72 dots an inch",
          got.get("today's PNG"),
          "312 bytes, IHDR:13 sRGB:1 eXIf:120 pHYs:9 iDOT:28 IDAT:18 IDAT:19 IEND:0")
    check("...and the guest is handed the device's 159 bytes, byte for byte",
          (got.get("the PNG handed over"), got.get("...its bytes")),
          ("159 bytes, IHDR:13 sRGB:1 iDOT:28 IDAT:18 IDAT:19 IEND:0", IOS9_PNG_RGBA))
    check("the identity scaled by a denormal is nought with IDC, as NEON left it",
          (got.get("CGAffineTransformScale(identity, 0x00000010, 1).a"),
           got.get("...by this host's own arithmetic")),
          ("0x00000000, flags 0x00000080", "0x00000010"))
    tiny = re.fullmatch(r"(0x[0-9a-f]{8}), flags (0x[0-9a-f]{8})", got.get("a scale of 1e-20 by 1e-20", ""))
    check("...and a product that is a denormal is nought with UFC",
          (tiny.group(1), int(tiny.group(2), 16) & 0x08 != 0) if tiny else None, ("0x00000000", True))


@tier("anywhere")
def check_the_coregraphics_calls_answer_as_ios_9() -> None:
    """The calls of the phone's half end in what m32run --cgdevice asks.

    _CGBitmapContextCreate and ...WithData make nothing in a pixel format iOS
    had no context of; _CGBitmapContextGetBitmapInfo and _CGImageGetBitmapInfo
    say no pixel format; _CGColorSpaceCreateWithName makes the device's space
    of the name's model; the PNG and JPEG decoders' images are in the
    device's space; _UIImagePNGRepresentation drops the chunks iOS 9 did not
    write; an image context of scale 0 is made at the scale of the screen
    the guest is shown (2 on the device, where the host's is 3); and the
    geometry reads and writes its CGFloats as NEON did. The two calls taken
    from the generated bridges are no longer generated.
    """
    print("\nthe CoreGraphics calls answer as iOS 9")
    cg = read_source("core/src/bridge/cg_bridge.mm")
    k = cg.index('if (sym == "_CGBitmapContextCreateWithData") {')
    check("a context's pixel format is asked first, by both calls",
          ("if (!iosMakesBitmapContext(bpc, space, info)) return nullptr;" in cg,
           "CGContextRef made = iosMakesBitmapContext(bpc, (void*)cs, info) ? create(bpr) : nullptr;"
           in cg[k:k + 2000]), (True, True))
    check("the bitmap info is told without the pixel format, of a context and of an image",
          ("ret(c ? guestBitmapInfo(CGBitmapContextGetBitmapInfo(c)) : 0);" in cg,
           ': sym == "_CGImageGetBitmapInfo"  ? guestBitmapInfo(CGImageGetBitmapInfo(img))' in cg),
          (True, True))
    check("a colour space by name is the bridge's",
          'give(namedColorSpace(own(a.u())));' in cg, True)
    check("a decoded image is in the device's space, and a PNG is handed over as iOS 9 wrote it",
          ("made = static_cast<CGImageRef>(deviceSpacedImage((void*)made));" in cg,
           "void* wrote = png ? pngAsIOS9Wrote((void*)png) : nullptr;" in cg), (True, True))
    check("an image context of scale 0 has the told screen's scale",
          "if (with_options && !(scale > 0)) scale = toldScreenScale();" in cg, True)
    check("the geometry reads its CGFloats and writes its answers as NEON",
          ("auto cgfIn = [&]() -> CGFloat { return neonInput(static_cast<float>(a.cgf())); };" in cg,
           "for (CGFloat v : fields) f[n++] = neonResult(static_cast<float>(v));" in cg,
           "float f = neonResult(static_cast<float>(v));" in cg,
           "CGFloat sx = cgfIn(), sy = cgfIn();" in cg), (True, True, True, True))
    gen = read_source("core/src/bridge/generated_bridges.mm")
    check("...and the two calls taken from the generated bridges are not generated",
          ("IOS32_GEN(CGColorSpaceCreateWithName," in gen, "IOS32_GEN(CGBitmapContextGetBitmapInfo," in gen),
          (False, False))
