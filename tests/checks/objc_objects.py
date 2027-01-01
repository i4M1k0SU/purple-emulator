"""The Objective-C bridge: encodings, handles, ownership, selectors and the class's own declaration."""

from __future__ import annotations

from pathlib import Path
import os
import re
import subprocess
import tempfile

from tests.harness import M32RUN, PRIMARY_IMAGE, ROOT, asm_image, check, fixture, read_source
from tests.harness import fixture_values, tier  # noqa: E402
from tools.m32 import MachO
from tools.m32 import ObjCImage


@tier("mac")
def check_type_walk() -> None:
    """What NSGetSizeAndAlignment answers a guest, and where it leaves it.

    Every number here differs from the host's own answer for the same string,
    which is the whole reason the call cannot be forwarded: an `@` is four
    bytes in the guest and eight here, a `d` that is really a CGFloat is four
    against eight, and an NSRange of two `Q`s is eight against sixteen. A
    caller uses this to step through a whole encoding, so the walk is checked
    to the end rather than once -- a step that reports a width and does not
    move is an infinite loop in the guest, not a wrong number.
    """
    print("\nNSGetSizeAndAlignment, in the guest's widths")
    fixtures = [
        # The scalars, where the two address spaces disagree.
        "@", "d", "q", "i", "c", "f", "^v", ":", "v",
        # A qualifier is not part of the type.
        "r^v",
        # Aggregates, laid out in the guest's widths throughout.
        "{CGRect={CGPoint=dd}{CGSize=dd}}",
        "{_NSRange=QQ}",
        "[8c]",
        # A whole method encoding, walked type by type past the offsets.
        "v12@0:4",
    ]
    r = subprocess.run([str(M32RUN), "--typewalk", *fixtures],
                       capture_output=True, text=True)
    if r.returncode != 0:
        check("m32run walks encodings", r.stderr.strip(), "")
        return
    steps: dict[str, list[tuple[str, int, int]]] = {}
    for line in r.stdout.splitlines():
        parts = line.split("\t")
        steps.setdefault(parts[0], [])
        if len(parts) == 4:
            steps[parts[0]].append((parts[1], int(parts[2]), int(parts[3])))
    one = {k: v[0] if v else None for k, v in steps.items()}

    check("an object is four bytes there and eight here", one["@"], ("@", 4, 4))
    check("a CGFloat spelled d is four", one["d"], ("d", 4, 4))
    check("NSInteger spelled q is four, as it is everywhere else here",
          one["q"], ("q", 4, 4))
    check("an int is four on both sides", one["i"], ("i", 4, 4))
    check("a char is one", one["c"], ("c", 1, 1))
    check("a float is four", one["f"], ("f", 4, 4))
    check("a pointer is four", one["^v"], ("^v", 4, 4))
    check("a selector is a pointer's width", one[":"], (":", 4, 4))
    check("void occupies nothing", one["v"], ("v", 0, 1))
    check("a qualifier is stepped over, not measured", one["r^v"], ("r^v", 4, 4))
    check("a CGRect is four CGFloats, so sixteen bytes",
          one["{CGRect={CGPoint=dd}{CGSize=dd}}"],
          ("{CGRect={CGPoint=dd}{CGSize=dd}}", 16, 4))
    check("an NSRange is two guest words", one["{_NSRange=QQ}"],
          ("{_NSRange=QQ}", 8, 4))
    check("an array is its element repeated", one["[8c]"], ("[8c]", 8, 1))
    check("a method encoding walks type by type past its offsets",
          steps["v12@0:4"],
          [("v", 0, 1), ("@0", 4, 4), (":", 4, 4)])


@tier("anywhere")
def check_a_device_specific_main_nib_is_found() -> None:
    """NSMainNibFile~ipad is read for an iPad guest on a phone host.

    CFBundle merges the device-suffixed keys for the device it runs on, and
    the host is a phone: one iPad guest names its main nib only as
    NSMainNibFile~ipad, and its launch was refused for want of a delegate.
    """
    print("\na device-specific main nib is found")
    src = read_source("core/src/bridge/objc_bridge.mm")
    fn = src[src.index("static NSString* guestInfoKey(NSBundle* bundle, NSString* key) {"):]
    fn = fn[:fn.index("\n}\n")]
    # Read from the file: NSBundle's own dictionary is already merged for the
    # host phone and has dropped the ~ipad keys, which is how the first
    # version of this passed its check and still found no nib.
    check("the file's keys, not NSBundle's merged dictionary",
          ('[bundle.bundleURL URLByAppendingPathComponent:@"Info.plist"]' in fn,
           "bundle.infoDictionary" in fn),
          (True, False))
    # The order is the fold's, which the guest's own questions about its
    # Info dictionary are answered with too: see
    # check_a_bundles_info_is_read_on_the_guests_device, which asks it.
    fold = src[src.index("static NSDictionary* ios32InfoForDevice(NSDictionary* raw, bool pad) {"):]
    fold = fold[:fold.index("\n}\n")]
    check("the guest's own idiom first, then the plain key, then the other",
          ("id found = ios32InfoForDevice(info, ios32::guestIsPad())[key];" in fn,
           'NSString* other = ios32::guestIsPad() ? @"~iphone" : @"~ipad";' in fn,
           '@[[@"-iphoneos" stringByAppendingString:other], other]' in fn,
           'NSString* const mine = pad ? @"ipad" : @"iphone";' in fold,
           "if (product && ![product isEqualToString:mine]) continue;" in fold),
          (True, True, True, True, True))
    # A bundle may name its main nib only as NSMainNibFile-iphoneos.
    check("...and the platform's -iphoneos suffix, with the device's or alone, ahead of the plain key",
          ("const int particular = (product ? 2 : 0) + (platform ? 1 : 0);" in fold,
           "if (had && had.intValue > particular) continue;" in fold,
           'if (platform && ![platform isEqualToString:@"iphoneos"]) continue;' in fold,
           "info[[key stringByAppendingString:suffix]]" in fn),
          (True, True, True, True))
    check("...for the main nib and the main storyboard alike",
          ('guestInfoKey(bundle, @"NSMainNibFile")' in src,
           'guestInfoKey(bundle, @"UIMainStoryboardFile")' in src),
          (True, True))


@tier("anywhere")
def check_guest_blocks_enter_containers_as_blocks() -> None:
    """A guest block put into a host container goes in as its native wrapper.

    Its own bytes are not a host object -- the first word is a cell of the
    guest's -- and the container's retain read that as a class: Apptimize
    keeps a block per view in a dictionary. Coming back out,
    the wrapper is the guest's block again rather than a handle.
    """
    print("\nguest blocks in host containers")
    cg = read_source("core/src/bridge/cg_bridge.mm")
    check("an object container's member or key that is a guest block is wrapped",
          "if (objc.isGuestBlockLiteral(g)) return objc.blockFor(g, nullptr);" in cg and
          ": asObject(g);" in cg and
          cg.count("asObject(g)") >= 2, True)
    src = read_source("core/src/bridge/objc_bridge.mm")
    fn = src[src.index("uint32_t ObjCBridge::handleFor(void* obj) {"):]
    fn = fn[:fn.index("\n}\n")]
    check("...and a wrapper handed back to the guest is its own block",
          "if (uint32_t guest = guestBlockAddress(obj)) return guest;" in fn and
          fn.index("guestBlockAddress(obj)") < fn.index("objects_.push_back(obj);"), True)
    check("...asked before a Swift guest is given a shell for it",
          fn.index("guestBlockAddress(obj)") < fn.index("guestShellFor(obj)) return shell;"), True)
    lit = src[src.index("bool ObjCBridge::isGuestBlockLiteral(uint32_t addr) const {"):]
    lit = lit[:lit.index("\n}\n")]
    # By the bound cells -- or, for a literal a runtime built itself, the
    # handle of the stack block class it asked for by name (MonoTouch's
    # BlockLiteral) -- and never by messaging what the word points at.
    isa_fn = src[src.index("bool ObjCBridge::isStackBlockIsa(uint32_t addr, uint32_t isa) const {"):]
    isa_fn = isa_fn[:isa_fn.index("\n}\n")]
    check("...told apart by the bound block cells, never by messaging",
          "isa == global_block_isa_ || isStackBlockIsa(addr, isa)" in lit and
          "isa == stack_block_isa_" in isa_fn and "objectFor(isa)" in isa_fn and
          "msgSend" not in lit + isa_fn,
          True)


@tier("local")
def check_screen_turns_with_the_guest() -> None:
    """An app whose window is left alone gets a new screen when it turns.

    setScreenFollowsOrientation marks the apps UIKit itself would have turned:
    they draw into the screen they are told about, and the launcher turns the
    host rather than the window. That screen is decided once, at launch, from
    the bundle and from the controller's own answer to
    -shouldAutorotateToInterfaceOrientation:. An app that turns half way
    through goes on drawing into the shape it had.

    A guest told 480x320 at launch that later sets the bar upright builds a
    320x480 projection and puts it through the 480x320 viewport that is
    still the size of its layer, and comes up half as wide again and two
    thirds the height, in a strip across the middle of an upright screen.

    Never on the first statement: at launch the screen has already been decided
    by something better informed than one line of the guest's.
    """
    src = read_source("core/src/bridge/objc_bridge.mm")
    fn = src[src.index("void noteGuestOrientation(int orientation) {"):]
    fn = fn[:fn.index("\n}\n")]
    check("the screen turns only for an app whose window is left alone",
          "g_screen_follows_orientation" in fn, True)
    check("...and only when the guest has said something before",
          "const int was = g_guest_orientation;" in fn and "if (was &&" in fn, True)
    check("...and only when what it says now is a different shape",
          "wants_wide != (w > h)" in fn, True)
    check("...transposed, and nothing else about the spec touched",
          'std::to_string(h) + "x" + std::to_string(w)' in fn, True)

    # A guest of the kind it is for: landscape in the bundle, and a
    # controller that answers the rotation question for the whole app.
    exe = fixture("turns_after_launch")
    app = exe.parent
    known = fixture_values("check_screen_turns_with_the_guest") if (app / "Info.plist").exists() else None
    if known is not None:
        import plistlib
        with open(app / "Info.plist", "rb") as fh:
            info = plistlib.load(fh)
        check("the guest declares one landscape and no array",
              info.get("UIInterfaceOrientation") == "UIInterfaceOrientationLandscapeRight"
              and "UISupportedInterfaceOrientations" not in info, True)
        mo = MachO(exe.read_bytes())
        img = ObjCImage(mo)
        names = {c.name for c in img.classes}
        check("...and carries the code whose layout follows the bar",
              set(known["classes"]) <= names, True)


@tier("anywhere")
def check_msgsend_gate() -> None:
    """Every selector-keyed arm of msgSend is behind one bit.

    msgSend answers about forty selectors specially, one `if` per case, flat.
    A send that matches none of them -- nearly every send -- used to learn
    that by running every strcmp in the block: 76 ns, measured on this
    machine against a guest's own 2,750 selector names, for a question
    whose answer is fixed the moment the selector is known.

    The answer is now computed once per selector, when the cache first sees
    it, and read on the hot path as a bit. Most of the arms sit inside one
    `if (cs.flags & kSpecialCase)`; the five that could not be made
    contiguous carry the same test themselves.

    That trade is only safe while the bit is set for everything any arm could
    want, and the failure if it is not is silent -- the arm stops firing, and
    what breaks is a guest, later, somewhere else. So this counts the arms
    out of the source rather than trusting the list to be kept in step:

      * no arm anywhere in msgSend may name a selector the gate does not,
      * no arm inside the gate may be keyed on anything but the selector or
        a flag from that same cache, since either is something the gate is
        set from, and
      * the bit has to be set from both.
    """
    src = read_source("core/src/bridge/objc_bridge.mm")
    lines = src.splitlines()

    sig = next(i for i, l in enumerate(lines)
               if l.startswith("BridgeResult ObjCBridge::msgSendBody("))
    body = next(i for i in range(sig, sig + 8) if "{" in lines[i])
    depth, end = 0, len(lines)
    for i in range(body, len(lines)):
        depth += lines[i].count("{") - lines[i].count("}")
        if depth == 0:
            end = i
            break

    gate_open = "    if (cs.flags & CachedSel::kSpecialCase) {"
    check("msgSend's special cases sit behind one gate",
          lines.count(gate_open), 1)
    g0 = lines.index(gate_open)
    depth, g1 = 0, g0
    for i in range(g0, end):
        depth += lines[i].count("{") - lines[i].count("}")
        if depth == 0:
            g1 = i
            break

    # Every top-level `if` in the function, with its whole condition and
    # whether it is inside the gate.
    arms: list[tuple[int, str, bool]] = []
    depth = 0
    for i in range(body, end):
        text = lines[i].strip()
        # The gate is itself one of these, so its contents sit a level in;
        # they are the arms this is about and are read at that level.
        want = 2 if g0 < i <= g1 else 1
        if depth == want and re.match(r"^(if|for|while|switch)\b", text):
            cond, j = text, i
            while cond.count("(") > cond.count(")") and j + 1 < end:
                j += 1
                cond += " " + lines[j].strip()
            arms.append((i + 1, cond, g0 < i <= g1))
        depth += lines[i].count("{") - lines[i].count("}")

    inside = [a for a in arms if a[2]]
    check("the gate holds the bulk of the block", len(inside) >= 28, True)
    check("every arm inside it is keyed on the selector or on a cached flag",
          [ln for ln, c, _ in inside
           if "sel_name" not in c and "cs.flags" not in c], [])

    # An arm outside the gate that reads the selector has to test the bit
    # itself, or it is one the gate does not protect.
    check("every selector-keyed arm outside it tests the bit itself",
          [ln for ln, c, ins in arms
           if not ins and "sel_name" in c
           and "CachedSel::kSpecialCase" not in c], [])

    # What the gate knows: the names in msgSendSpecialName, the prefixes
    # beside them, and the one substring it also answers for.
    helper = src[src.index("static bool msgSendSpecialName("):]
    helper = helper[:helper.index("\n}\n")]
    known = set(re.findall(r'^\s+"([^"]+)",$', helper, re.M))
    check("the gate names a useful number of selectors", len(known) >= 45, True)

    named, matched = set(), set()
    for _, cond, _ in arms:
        named |= set(re.findall(r'strcmp\(\s*sel_name\s*,\s*"([^"]+)"', cond))
        matched |= set(re.findall(r'strn?(?:cmp|str)\(\s*sel_name\s*,\s*"([^"]+)"',
                                 cond)) - named
    check("every selector an arm names is one the gate lets through",
          sorted(named - known), [])
    check("every prefix or substring an arm matches on is one the gate has",
          sorted(m for m in matched if f'"{m}"' not in helper), [])

    # And the bit is set from the names and from the flags both, because
    # several arms inside the gate are keyed on the flags rather than a name.
    check("the gate's bit is set from the names and from the other flags",
          "if (c.flags || msgSendSpecialName(c.name))" in src, True)


def _spaced_out(line: str) -> str:
    """A source line with its comment gone and the insides of its literals
    blanked, column for column: what is left of it is structure."""
    out, i, n = [], 0, len(line)
    while i < n:
        c = line[i]
        if c == "/" and line[i:i + 2] == "//":
            break
        if c in "\"'":
            j = i + 1
            while j < n and line[j] != c:
                j += 2 if line[j] == "\\" else 1
            j = min(j, n - 1)
            out.append(c + " " * (j - i - 1) + (c if j > i else ""))
            i = j + 1
            continue
        out.append(c)
        i += 1
    return "".join(out)[:n].ljust(n)


@tier("anywhere")
def check_no_send_compares_names_past_the_gate() -> None:
    """No arm of msgSend asks the selector's name before it has asked a bit.

    check_msgsend_gate counts the arms at the top of msgSendBody, by the depth
    of their braces -- and a `'{'` in a character constant a third of the way
    down put every arm after it a level too deep to be counted. About sixty
    were there, each a strcmp or several against the selector's name on every
    send: the guest bundle's answers, the network lines, a player's start, the
    collection, index and format arms, the perform family, a run loop's turn.

    Each is behind a bit now, computed with the selector as kSpecialCase is:
    CachedSel::kLateCase for a name msgSendLateName lists, kCountsReference
    for the six the guest's ledger is asked about -- ahead of the ledger's own
    lookup, which every send made. This reads every comparison of sel_name in
    the function, whatever its depth, with the literals blanked before a brace
    is counted:

      * each is inside a block, or after a test in its own statement, that
        asked a bit of the selector's cache -- or is one of the few that are
        allowed to ask the name outright: a send with no receiver, to a
        receiver that cannot be messaged or has no class, and a diagnostic
        switched on from the environment;
      * a name asked for behind kLateCase is one msgSendLateName lets through,
        and behind kCountsReference one of the six.

    And an ordinary send's rows are in its frame, not a dozen vectors on the
    heap, and its widths are asked of the lists only for a name they know.
    """
    print("\nno send compares names past the gate")
    src = read_source("core/src/bridge/objc_bridge.mm")
    lines = src.splitlines()
    sig = next(i for i, l in enumerate(lines)
               if l.startswith("BridgeResult ObjCBridge::msgSendBody("))
    depth, end = 0, len(lines)
    for i in range(sig, len(lines)):
        bare = _spaced_out(lines[i])
        depth += bare.count("{") - bare.count("}")
        if depth == 0 and i > sig + 1:
            end = i
            break
    check("the function is read to its end", end - sig > 9000, True)

    gates = ("cs.flags &", "cs.more &")
    # Where the name may be asked outright: nothing here is an ordinary send.
    cold = ("if (!receiver) {", "if (!receiverIsObject()) {", "if (!receiver_class) {")
    test = re.compile(r"\bstr(?:n?cmp|str|casecmp)\(\s*sel_name\b")
    literal = re.compile(r'\bstr(n?cmp|str)\(\s*sel_name\s*,\s*((?:"[^"]*"\s*)+)')
    stack: list[str] = []
    head = bare_head = ""
    tests = 0
    ungated: list[int] = []
    late: list[tuple[str, str, bool]] = []
    counted: list[str] = []
    for ln in range(sig, end + 1):
        line = lines[ln]
        bare = _spaced_out(line)
        starts = {m.start() for m in test.finditer(bare)}
        for i, ch in enumerate(bare):
            if i in starts:
                tests += 1
                heads = stack + [head]
                gate = next((h for h in reversed(heads) if any(g in h for g in gates)), None)
                if gate is None:
                    if not (any(h.strip().endswith(c) for h in stack for c in cold)
                            or any("watch" in h for h in heads)):
                        ungated.append(ln + 1)
                else:
                    # The comparison and what it is against, which may run on
                    # to the next line as adjacent literals.
                    m = literal.match(line[i:] + " " + lines[ln + 1].strip())
                    name = "".join(re.findall(r'"([^"]*)"', m.group(2))) if m else None
                    word = gate[max(gate.rfind(g) for g in gates):]
                    if "CachedSel::kLateCase" in word and name is not None:
                        late.append((m.group(1), name, gate is head))
                    elif "CachedSel::kCountsReference" in word and name is not None:
                        counted.append(name)
            head += line[i] if i < len(line) else " "
            bare_head += ch
            if ch == "{":
                stack.append(head)
                head = bare_head = ""
            elif ch == "}":
                if stack:
                    stack.pop()
                head = bare_head = ""
            elif ch == ";" and bare_head.count("(") == bare_head.count(")"):
                head = bare_head = ""
        head += " "
        bare_head += " "
    check("the comparisons were found", tests > 300, True)
    check("every comparison of the selector's name is behind a bit of its cache, "
          "or where no ordinary send goes", ungated, [])

    helper = src[src.index("static bool msgSendLateName("):]
    helper = helper[:helper.index("\n}\n")]
    known = set(re.findall(r'^\s+"([^"]+)",$', helper, re.M))
    prefixes = re.search(r"kPrefixes\[\] = \{([^}]*)\}", helper)
    within = re.search(r"kWithin\[\] = \{([^}]*)\}", helper, re.S)
    prefixes = re.findall(r'"([^"]+)"', prefixes.group(1)) if prefixes else []
    within = re.findall(r'"([^"]+)"', within.group(1)) if within else []
    check("the late gate names a useful number of selectors", len(known) >= 70, True)
    check("the late arms were found", len(late) >= 90, True)

    def let_through(kind: str, name: str, gating: bool) -> bool:
        if kind == "cmp":
            return (name in known or any(name.startswith(p) for p in prefixes)
                    or any(w in name for w in within))
        if kind == "ncmp":  # a prefix: every name with it has a listed one
            return any(name.startswith(p) for p in prefixes)
        # A substring: the gate's own where it is what lets the send in, and
        # part of a listed name where it only tells two of them apart inside
        # an arm they have already entered.
        return name in within or (not gating and any(name in k for k in known))
    check("every name a late arm asks for is one the late gate lets through",
          sorted({n for k, n, g in late if not let_through(k, n, g)}), [])
    # A table of names walked in a loop is not a literal in the comparison,
    # so it is read where it stands.
    table = src[src.index("static const char* const kAttributed[] = {"):]
    table = table[:table.index("};")]
    check("...and the attributed-string names, which are compared out of a table",
          sorted(set(re.findall(r'"([^"]+)"', table)) - known), [])
    check("the ledger's arm asks for the six its bit is set for",
          (sorted(set(counted)),
           'if (is("retain") || is("release") || is("autorelease") || is("dealloc") ||\n'
           '            is("drain") || is("retainCount"))\n'
           '            c.more |= CachedSel::kCountsReference;' in src),
          (["autorelease", "dealloc", "drain", "release", "retain", "retainCount"], True))
    check("...and the bit is asked before the ledger is",
          "    if (!super && !stret && receiver && (cs.more & CachedSel::kCountsReference) &&\n"
          "        !object_isClass(receiver) &&\n        ledgered(recv_handle) && !swiftCounting(recv_handle).retain) {" in src, True)
    check("the late bit is set from the names, apart from the special cases' own",
          ("if (msgSendLateName(c.name)) c.more |= CachedSel::kLateCase;" in src,
           src.index("c.flags |= CachedSel::kSpecialCase;")
           < src.index("if (msgSendLateName(c.name)) c.more |= CachedSel::kLateCase;")),
          (True, True))
    check("the guest's bundle is still made by the first send, whatever its name",
          "    if (!guest_bundle_path_.empty()) guestBundle();\n" in src, True)

    body = "\n".join(lines[sig:end])
    # The rows that are the encoding's -- the types, the fields of each
    # struct, libffi's own -- are the send's shape's, read once; see
    # check_a_sends_call_is_laid_out_once.
    check("a send's rows are in its frame, or its shape's",
          ("const std::vector<ArgType>& types = shape.types;" in body,
           "const std::vector<std::vector<Field>>& fields = shape.fields;" in body,
           "SendVec<void*, 8> values(types.size());" in body,
           "SendVec<uint8_t, 48> ret_buf(" in body,
           len(re.findall(r"^    std::vector<[^;=]*> \w+\(types\.size\(\)", body, re.M))),
          (True, True, True, True, 0))
    shape = src[src.index("void buildSendShape(SendShape& s, const char* enc,"):]
    shape = shape[:shape.index("\n}\n")]
    check("...and no struct table is set aside for an encoding without one",
          ("if (braces) s.struct_types = std::make_unique<StructTypes>(braces + 1);" in shape,
           "        if (!capacity) return;\n        types.reserve(capacity);" in src),
          (True, True))
    asked = src[src.index("const void* ObjCBridge::sendShapeFor("):]
    asked = asked[:asked.index("\n}\n")]
    inv = src[src.index("BridgeResult ObjCBridge::msgSendInvocation("):]
    inv = inv[:inv.index("\n}\n")]
    check("the width lists and the table are asked only for a name they know, or an exchanged "
          "one, and only where the Method's shape is not already this class's",
          ("const bool asks = named_widths || exchanged;" in asked,
           "if (!asks) return SendWidths{};" in asked,
           asked.index("if (same && (!asks || sent.cls == cls)) return sent.shape;")
           < asked.index("const void* const entry = asks ? guestWidthsFor(cls, sel_v, sel_name, "
                         "exchanged) : nullptr;"),
           asked.count("guestWidthsFor("), asked.count("sendWidths("),
           "if (named_widths || exchanged) {\n        widths.guest = " in inv,
           "(cs.more & CachedSel::kNamedWidths) != 0, (const void*)cls));" in body,
           "if (selectorHasNamedWidths(c.name)) c.more |= CachedSel::kNamedWidths;" in src),
          (True, True, True, 2, 1, True, True, True))


@tier("mac")
def check_the_guest_ledger_hears_of_every_reference() -> None:
    """Every reference the guest takes on a host object is written down, by
    whatever path it takes it, and given back with the session.

    The ledger was told about -retain and objc_retain and nothing else, so a
    guest release of anything it had from +alloc, -copy or +new was declined as
    one it never took, and what objc_storeStrong, a retaining property, a
    block's capture or CFRetain took was never given back at all -- hundreds of
    objects a session, each with a count of three against the table's two, and
    an NSAutoreleasePool a frame, all alive when the process ended. The
    selector's family is what says a reference is the caller's: the name, by
    the convention ARC is built on.
    """
    print("\nthe guest's ledger hears of every reference it takes")
    names = ["alloc", "allocWithZone:", "copy", "copyWithZone:", "mutableCopy",
             "mutableCopyWithZone:", "new", "newObject", "init", "initWithFrame:",
             "_copyFoo", "initialize", "copyright", "newsstandIssue",
             "newPersonViewDelegate", "allocate", "stringWithFormat:", "release"]
    r = subprocess.run([str(M32RUN), "--family", *names],
                       capture_output=True, text=True, timeout=30)
    got = {line.split("\t")[0]: line.split("\t")[1]
           for line in r.stdout.strip().splitlines()}
    check("the families are read off the name, underscores skipped and the "
          "word whole",
          [got.get(n) for n in names],
          ["owned"] * 8 + ["init", "init", "owned"] + ["none"] * 7)
    # And CoreFoundation's Create Rule, for the functions a generated bridge
    # answers by calling the real one.
    funcs = ["_CFStringCreateCopy", "_CGColorSpaceCreateDeviceRGB", "_CFUUIDCreate",
             "_CFBundleCopyBundleURL", "_UTTypeCopyPreferredTagWithClass",
             "_objc_copyWeak", "_class_copyMethodList", "_CFStringCreated",
             "_CFArrayGetValueAtIndex"]
    r = subprocess.run([str(M32RUN), "--family", *funcs],
                       capture_output=True, text=True, timeout=30)
    rule = {line.split("\t")[0]: line.split("\t")[2]
            for line in r.stdout.strip().splitlines()}
    check("...and the Create Rule off a framework function's name",
          [rule.get(n) for n in funcs], ["create"] * 5 + ["-"] * 4)
    objc_src = read_source("core/src/bridge/objc_bridge.mm")
    door = objc_src[objc_src.index("BridgeResult ObjCBridge::dispatchCore(Interpreter& interpreter, uint32_t import_index) {"):]
    door = door[:door.index("\n}\n")]
    check("...which a trap that came straight back writes down, for the "
          "families CFRelease gives back",
          ("guestOwnsCreated(cpu.r[0]);" in door, "cpu.pc() == back" in door,
           'static const char* const kFamilies[] = {"_CF", "_UT", "_AB", "_SC", "_CG"};' in objc_src),
          (True, True, True))
    check("...and CFAutorelease is a release it hears of",
          "(owns & (kAutoreleasesArgument | kReleasesArgument)) && ledgered(arg)" in door, True)
    # And a framework type's own release and retain of its argument, which
    # are CFRelease and CFRetain by another name. CFRelease and CFRetain tell
    # the ledger themselves, and a queue's DequeueAndRetain retains its answer.
    typed = ["_CGImageRelease", "_CVBufferRelease", "_CVPixelBufferRetain", "_CGColorRetain",
             "_CFRelease", "_CFRetain", "_CMBufferQueueDequeueAndRetain", "_objc_release",
             "_CFAutorelease", "_vImageConverter_Release", "_CGImageGetWidth"]
    r = subprocess.run([str(M32RUN), "--family", *typed],
                       capture_output=True, text=True, timeout=30)
    kind = {line.split("\t")[0]: line.split("\t")[3]
            for line in r.stdout.strip().splitlines()}
    check("...and a typed release or retain off a framework function's name",
          [kind.get(n) for n in typed],
          ["release", "release", "retain", "retain"] + ["-"] * 7)
    check("...which the door gives back before the call and writes down after "
          "one that answered with what it was given",
          ("(owns & kRetainsArgument) && r.handled && cpu.pc() == back && arg && "
           "cpu.r[0] == arg" in door,
           "if (__builtin_expect(owns == kOwnershipUnread, 0)) owns = "
           "lateImportOwnership(import_index);" in door),
          (True, True))
    check("CFStringCreateWithFormat answers with a reference its caller owns",
          "returnToGuest(interpreter, handleFor((void*)[text copy]));" in objc_src, True)
    objc = read_source("core/src/bridge/objc_bridge.mm")
    send = objc[objc.index("BridgeResult ObjCBridge::msgSend(Interpreter& interpreter, bool super, bool stret,"):]
    send = send[:send.index("\n}\n")]
    check("a send that came straight back writes down what its name says it "
          "handed over",
          ("cpu.pc() != back" in send,
           "noteOwnedResult(receiver, cpu.r[0], (cs.flags & CachedSel::kInitFamily) != 0);" in send),
          (True, True))
    owned = objc[objc.index("void ObjCBridge::noteOwnedResult("):]
    owned = owned[:owned.index("\n}\n")]
    check("...an init passes its receiver's on, and a pool is not written down",
          ("guestMayRelease(consumed)" in owned, '"NSAutoreleasePool"' in owned),
          (True, True))
    check("the selector flags are set after the special-case bit is decided",
          objc.index("c.flags |= CachedSel::kSpecialCase;")
          < objc.index("case SelectorFamily::kOwned: c.flags |= CachedSel::kOwnsResult;"),
          True)
    check("objc_storeStrong takes and gives back through the ledger",
          ("if (ledgered(want)) guestTookReference(fresh);" in objc,
           "if (!ledgered(had) || guestMayRelease(old)) [old release];" in objc),
          (True, True))
    check("...and so does a retaining property",
          ("if (ledgered(stored_token)) guestTookReference(kept);" in objc,
           "(!ledgered(old) || guestMayRelease(prev))" in objc), (True, True))
    check("...and CFRelease, which still releases what a Create made",
          ("const bool owed = ledgered(cpu.r[0]) && guestMayRelease(obj);" in objc,
           "const bool released = !declined && (owed || !isImageLiteral(cpu.r[0]));" in objc,
           "if (released) [obj release];" in objc),
          (True, True, True))
    cg = read_source("core/src/bridge/cg_bridge.mm")
    check("...and CFRetain, which CoreGraphics' bridge answers; CFRelease is the arm "
          "above and nowhere else",
          ("if (objc.ledgered(word)) objc.guestTookReference(p);" in cg,
           "objc.guestMayRelease(p)" in cg,
           'sym == "_CFRelease"' in cg),
          (True, False, False))
    # The image's literals: immortal on a phone, an NSString with the map's
    # one reference here. A guest that releases one it never retained frees it,
    # and the map releases it again when the session gives its literals back.
    led_all = objc[objc.index("bool ObjCBridge::ledgered(uint32_t word) const {"):]
    led_all = led_all[:led_all.index("\n}\n")]
    check("a literal's references are counted, so an unearned release is declined",
          ("if (image_objects_.count(word)) return true;" in led_all,
           "        ledgered(recv_handle) && !swiftCounting(recv_handle).retain) {" in objc), (True, True))
    give_all = objc[objc.index("size_t ObjCBridge::releaseHandles() {"):]
    give_all = give_all[:give_all.index("\nbool ObjCBridge::releaseGuestCode() {")]
    check("...and the literals go back the careful way, before the ledger does",
          ('boundedGiveBack(literals, 1, "constant strings");' in give_all,
           "[(id)str release]" in give_all,
           give_all.index('boundedGiveBack(literals, 1, "constant strings");')
           < give_all.index("std::unordered_map<const void*, uint32_t>().swap(guest_owed_);")),
          (True, False, True))
    libc = read_source("core/src/bridge/libc_bridge.mm")
    check("...and a block's capture",
          "if (objc.ledgered(object)) objc.guestTookReference(o);" in libc, True)
    check("a guest method that hands its caller an owned reference gives it up",
          "if (t->returns_owned) b->guestHandedOverReference(" in objc, True)
    check("the special cases answer with what the real method would: an "
          "initialiser's own, a convenience constructor's not",
          ("if (!fmt_init) [answer autorelease];" in objc,
           objc.count("if (init && !made) [built retain];"),
           "handleFor((void*)[[mine copy] autorelease])" in objc,
           "if (a_class) [made autorelease];" in objc),
          (True, 2, True, True))
    gate = objc[objc.index("// Except a pool's -release, which is declined"):]
    gate = gate[:gate.index("noteDeclinedRelease(receiver, ")]
    check("a pool's declined -release frees the object without popping it",
          "disposeOfGuestPool(receiver);" in gate, True)
    pool = objc[objc.index("void ObjCBridge::disposeOfGuestPool(void* pool) {"):]
    pool = pool[:pool.index("\n}\n")]
    check("...by object_dispose, which runs no -dealloc",
          ("object_dispose((id)pool);" in pool, "release" in pool), (True, False))
    give = objc[objc.index("size_t ObjCBridge::releaseHandles() {"):]
    give = give[:give.index("\nbool ObjCBridge::releaseGuestCode() {")]
    check("...and one never sent -release goes with the session",
          "disposeOfGuestPool(obj);" in give, True)
    books = ["guest_selectors_", "guest_cstrings_", "guest_classes_",
             "classes_by_guest_name_", "synthesised_guest_", "object_ivars_",
             "guest_buffers_", "opaques_", "opaque_tokens_", "selector_counts_"]
    check("the session's books on the guest's image go with it",
          [b for b in books if f"decltype({b})().swap({b});" not in give], [])
    # The stand-ins: a guest block the guest messages is answered by an
    # Ios32OpaqueSwiftObject, a retaining property handed a block retains
    # nothing, and its next assignment released the stand-in's only reference.
    # One was freed a session that way; the dictionary still holding it ended
    # the launcher when the handles were given back. (The MRC -release path once
    # gated handles and shells and not these, and a guest that sent -release by
    # hand freed one the map still pointed at; the guard asks ledgered() now.)
    led = objc[objc.index("bool ObjCBridge::ledgered(uint32_t word) const {"):]
    led = led[:led.index("\n}\n")]
    check("a stand-in's references are counted like a handle's, but a counted one's",
          "return p != swift_proxies_.end() && !counted_stand_ins_.count(p->second);" in led,
          True)
    opaque = objc[objc.index("@implementation Ios32OpaqueSwiftObject"):]
    opaque = opaque[:opaque.index("@end")]
    check("...one its session still names is not freed",
          ("if (b->swiftObjectOf(self)) {" in opaque, "[super dealloc];" in opaque),
          (True, True))
    check("...and the opaque ones are given back with the session, out of the "
          "map first",
          give.index("decltype(swift_proxies_)().swap(swift_proxies_);")
          < give.index('boundedGiveBack(stood_in, 1, "Swift stand-ins");')
          < give.index("std::unordered_map<const void*, uint32_t>().swap(guest_owed_);"),
          True)
    rt = read_source("core/host/guest_runtime.mm")
    reclaim = rt[rt.index("bool reclaimSession(Session* s) {"):]
    reclaim = reclaim[:reclaim.index("\n}\n")]
    check("...and the loader's import tables, once its images are deleted",
          reclaim.index("delete s->image;") < reclaim.index("s->loader->releaseTables();"),
          True)


@tier("local")
def check_an_unowned_coregraphics_release_is_declined() -> None:
    """A release of a CoreGraphics reference the guest never owned is declined.

    A game ended every texture load with CGImageRelease([image CGImage]) and
    never released the UIImage. On a phone nothing shows: the UIImage is never
    deallocated. Here a typed release went through whatever the ledger said,
    since what CGImageCreate answered was the guest's without the ledger having
    heard of it; the release took the UIImage's own reference, the handle
    table's two went at the session's end, and the UIImage's dealloc then
    released a CGImage that was gone -- the launcher died in objc_release after
    the app had closed.

    CoreGraphics' Create Rule answers are written down now, so for one of its
    objects "nothing owed" means the guest holds no reference, and a CFRelease
    or a typed release of one is declined as an unowned -release always was.
    Every other kind goes through as before.
    """
    print("\nan unowned CoreGraphics release is declined")
    objc = read_source("core/src/bridge/objc_bridge.mm")
    cg = read_source("core/src/bridge/cg_bridge.mm")
    r = subprocess.run([str(M32RUN), "--family", "_CGImageCreate", "_CGBitmapContextCreateImage",
                        "_CGContextCopyPath", "_CTFontCopyGraphicsFont",
                        "_CTFontCreatePathForGlyph", "_CGImageGetDataProvider",
                        "createCGImage:fromRect:", "createCGLayerWithSize:info:",
                        "createDirectoryAtPath:attributes:", "CGImage"],
                       capture_output=True, text=True, timeout=30)
    rows = {line.split("\t")[0]: line.split("\t") for line in r.stdout.strip().splitlines()}
    check("CoreGraphics' Create Rule is read off the name, and a getter's is not",
          [rows.get(n, ["", "", ""])[2] for n in
           ("_CGImageCreate", "_CGBitmapContextCreateImage", "_CGContextCopyPath",
            "_CTFontCopyGraphicsFont", "_CTFontCreatePathForGlyph", "_CGImageGetDataProvider")],
          ["create"] * 5 + ["-"])
    check("...and Core Image's two methods that follow it answer an owned reference",
          [rows.get(n, ["", ""])[1] for n in
           ("createCGImage:fromRect:", "createCGLayerWithSize:info:",
            "createDirectoryAtPath:attributes:", "CGImage")],
          ["owned", "owned", "none", "none"])
    owned = objc[objc.index("static bool answersOwnedCFObject(const std::string& s) {"):]
    owned = owned[:owned.index("\n}\n")]
    check("the ledger is told of what CoreGraphics makes, and of the two Core "
          "Text functions that answer one of its objects",
          ('{"_CF", "_UT", "_AB", "_SC", "_CG"}' in owned,
           '"CTFontCopyGraphicsFont"' in owned, '"CTFontCreatePathForGlyph"' in owned),
          (True, True, True))
    whole = objc[objc.index("bool ObjCBridge::ledgerIsWholeFor(const void* obj) {"):]
    whole = whole[:whole.index("\n}\n")]
    check("the ledger is whole for CoreGraphics' own types, told without a message",
          ('object_getClass((id)obj) != cf_type' in whole,
           whole.index("object_getClass((id)obj) != cf_type") < whole.index("CFGetTypeID("),
           "CGImageGetTypeID()" in whole, "CGColorGetTypeID()" in whole,
           "CGContextGetTypeID()" in whole, "CGPathGetTypeID()" in whole,
           "CVPixelBufferGetTypeID" in whole, "CFStringGetTypeID" in whole),
          (True, True, True, True, True, True, False, False))
    door = objc[objc.index("BridgeResult ObjCBridge::dispatchCore(Interpreter& interpreter, uint32_t import_index) {"):]
    door = door[:door.index("\n}\n")]
    check("a typed release with nothing owed is answered at the door and never "
          "reaches the object",
          ("const bool owed = guestMayRelease(obj);" in door,
           "if (!owed && (owns & kReleasesArgument) &&" in door,
           "declinesUnownedRelease(obj, loader_.imports()[import_index].symbol.c_str()," in door,
           door.index("declinesUnownedRelease(") < door.index("dispatchBody(interpreter, import_index);\n    if ((owns & kAnswersOwned)")),
          (True, True, True, True))
    check("...and so is a CFRelease, in the one arm that answers it",
          ("declinesUnownedRelease(obj, \"_CFRelease\", cpu.lr() & ~1u);" in objc,
           "objc.declinesUnownedRelease(p, \"_CFRelease\", cpu.lr() & ~1u);" in cg),
          (True, False))
    decl = objc[objc.index("bool ObjCBridge::declinesUnownedRelease("):]
    decl = decl[:decl.index("\n}\n")]
    check("only of what is an object, and of a kind the ledger is whole for or one only shown, counted",
          ("if (!obj || !messageable(obj)) return false;" in decl,
           "    const bool whole = ledgerIsWholeFor(obj);\n    if (!whole && !onlyShown(obj)) {" in decl,
           "unowned_typed_releases_passed_.fetch_add(1" in decl,
           "unowned_releases_declined_.fetch_add(1" in decl),
          (True, True, True, True))
    check("the session's end says how many",
          "if (unownedReleasesDeclined() || unownedTypedReleasesPassed()) {" in objc, True)
    r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--protos", "--classes", "0"],
                       capture_output=True, text=True, timeout=120)

    def said(what: str) -> str:
        m = re.search(re.escape(what) + r"\s+(-?\d+)\s*$", r.stdout, re.M)
        return m.group(1) if m else "missing"

    check("a typed release and a CFRelease of an image only shown leave it alone",
          (said("a typed release of an image only shown is declined"),
           said("...and a CFRelease of it"), said("...and of a colour only shown")),
          ("1", "1", "1"))
    check("a reference the guest retained is given back, once",
          (said("a reference the guest retained is given back"), said("...once")),
          ("1", "1"))
    check("what the guest made is released by a typed release or by CFRelease, "
          "and not a second time",
          (said("a colour the guest made is released by its typed release"),
           said("...and a second release of it is declined"),
           said("...and one it made, by CFRelease")),
          ("1", "1", "1"))
    check("a CFRelease of another kind the ledger did not count still goes through",
          said("a CFRelease of a string only shown still goes through"), "1")
    check("the declined releases are counted",
          (said("unowned releases declined in all"),
           said("...and typed ones of other kinds let through")), ("5", "0"))


@tier("local")
def check_a_guest_reads_the_count_a_device_would_tell_it() -> None:
    """-retainCount is answered less this bridge's own references.

    The handle table holds two references of every host object it names, and
    a guest's -release reaches the object only while the ledger has one of the
    guest's to give back. A guest was told the real count all the same: three
    for a dictionary it had just made, and two for good once it had released
    it. A guest can end a screen with

        [d release]; while ([d retainCount] > 1) [d release]; [d release];

    which goes round no times on the device of its day and never stopped here
    -- the main thread sent the two messages hundreds of millions of times.
    The declined releases were said twenty times a process, and the launch had
    used those up, so the log had nothing.

    The count is the object's less the table's two, a shell's two and a
    stand-in's one, and less each release declined since the guest last took a
    reference -- which is what ends the loop whatever today's frameworks hold
    on top -- and never below one. What is never deallocated answers
    UINT32_MAX. CFGetRetainCount says the same, by a bridge written by hand.
    """
    print("\nthe count a guest reads")
    objc = read_source("core/src/bridge/objc_bridge.mm")
    gen = (ROOT / "core/src/bridge/generated_bridges.mm").read_text()
    count = objc[objc.index("uint32_t ObjCBridge::guestRetainCount("):]
    count = count[:count.index("\n}\n")]
    check("a constant string and a count past 2^30 are UINT32_MAX",
          "if (image_objects_.count(word) || real >= (1ul << 30)) return UINT32_MAX;" in count,
          True)
    check("the table's two, a shell's two and a stand-in's one come off",
          ("if (filed && held_at(filed)) ours += 2;" in count,
           "if (word != filed && held_at(word)) ours += 2;" in count,
           "if (p != swift_proxies_.end() && p->second == obj && !counted_stand_ins_.count(obj))"
           in count,
           "if (object_shells_.count(obj)) ours += 2;" in count,
           "i < objects_retained_.size() && objects_retained_[i] != 0;" in count),
          (True, True, True, True, True))
    check("...and the declined releases, down to one and no further",
          ("if (it != guest_declined_.end()) declined = it->second;" in count,
           "return real > off ? static_cast<uint32_t>(real - off) : 1u;" in count),
          (True, True))
    took = objc[objc.index("void ObjCBridge::guestTookReference(const void* obj) {"):]
    took = took[:took.index("\n}\n")]
    check("a reference the guest takes puts the declined ones back",
          "if (!guest_declined_.empty()) guest_declined_.erase(obj);" in took, True)
    gone = objc[objc.index("void ObjCBridge::forgetHandle(uint32_t handle, void* obj) {"):]
    gone = gone[:gone.index("\n}\n")]
    check("...and they go with the object, and with the session",
          ("guest_declined_.erase(obj);" in gone,
           "std::unordered_map<const void*, uint32_t>().swap(guest_declined_);" in objc),
          (True, True))
    check("the send answers it in the ledger's arm, unless the guest's class does",
          ('        if (strcmp(sel_name, "retainCount") == 0) {\n'
           '            if (!guestImplements(receiver, "retainCount")) {\n'
           "                const unsigned long real = (unsigned long)[receiver retainCount];\n"
           in objc,
           "returnToGuest(interpreter, guestRetainCount(recv_handle, receiver, real));" in objc),
          (True, True))
    check("a declined -release is counted, and an autorelease is not",
          ("noteDeclinedRelease(receiver, class_getName(receiver_class), sel_name,\n"
           "                                recv_handle, sel_name[0] == 'r');" in objc,
           'word, sym == "_objc_release" || claim_release);' in objc,
           "noteDeclinedRelease(obj, nullptr, nullptr, 0, true);" in objc),
          (True, True, True))
    note = objc[objc.index("void ObjCBridge::noteDeclinedRelease("):]
    note = note[:note.index("\n}\n")]
    check("each class says its first three and counts the rest",
          ("if (counted && obj) ++guest_declined_[obj];" in note,
           "nth = ++it->second.count;" in note,
           "if (nth > 3) return;" in note,
           "static uint64_t held = 0;\n            if (++held <= 20) {" in objc),
          (True, True, True, False))
    check("...which a heartbeat and the session's end say",
          ("            reportTrapsSinceLast();\n"
           "            // And the releases it was declined, which a guest going round\n"
           "            // `while ([o retainCount] > 1) [o release];` is made of.\n"
           "            reportDeclinedReleases();\n" in objc,
           objc.count("reportDeclinedReleases();")),
          (True, 2))
    check("CFGetRetainCount is written by hand and answers the same",
          ('    case 108: {\n    // The count -retainCount answers, asked in C' in objc,
           "count = ledgered(word) ? guestRetainCount(word, obj, real)" in objc,
           "_CFGetRetainCount" in gen),
          (True, True, False))
    r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--protos", "--classes", "0"],
                       capture_output=True, text=True, timeout=120)

    def said(what: str) -> str:
        m = re.search(re.escape(what) + r"\s+(-?\d+)\s*$", r.stdout, re.M)
        return m.group(1) if m else "missing"

    check("a dictionary just made has a count of one, by either spelling, "
          "over the table's two",
          (said("a dictionary just made has a count of one"),
           said("...which CFGetRetainCount says too"),
           said("...over the references this side holds"),
           said("...a retain makes it two")),
          ("1", "1", "2", "2"))
    check("`while ([d retainCount] > 1) [d release];` goes round no times on it",
          (said("the loop over a made object goes round no times"),
           said("...and leaves the count at one")), ("0", "1"))
    check("held three times over by a framework, the loop ends in two turns "
          "and takes nothing of the framework's",
          (said("a count has the framework's references in it"),
           said("...the loop still ends, in two turns"),
           said("...at a count of one"), said("...and by CFGetRetainCount"),
           said("...with every declined release left undone"),
           said("...and never below one")),
          ("4", "2", "1", "1", "1", "1"))
    check("...and a retain after it says what is there",
          said("...a retain after it says what is there"), "4")
    check("an immortal object's count is UINT32_MAX, by either spelling",
          (said("an immortal object's count is UINT32_MAX"),
           said("...by CFGetRetainCount too")), ("-1", "-1"))


@tier("anywhere")
def check_a_swift_guests_classes_are_made_in_reach() -> None:
    """A Swift guest's synthesised classes are made where libswiftCore can read them.

    An in-window instance's first word is the low half of libobjc's
    non-pointer isa, and libswiftCore's WeakReference::unknownAssign reads it
    as class metadata, then the byte sixteen past it. For a class calloc'd by
    objc_allocateClassPair that was any address in the window: a guest's weak
    outlet, or its objectForKey:, faulted on a GADBannerView. Made
    in host memory whose low half is kClassReachBase.., the byte is in a range
    the guest reads as zeros: an Objective-C class.
    """
    print("\na Swift guest's classes are made in reach")
    hdr = read_source("core/include/ios32/objc_bridge.h")
    src = read_source("core/src/bridge/objc_bridge.mm")
    check("the reach sits between the mmap arena and the traps",
          ("constexpr uint32_t kClassReachBase = 0xC0000000u;" in hdr,
           "kMmapArenaBase + kMmapArenaSize <= kClassReachBase &&" in hdr), (True, True))
    alloc = src[src.index("Class allocateClassPairAsRegistered(Class super, const char* name, size_t extra) {"):]
    alloc = alloc[:alloc.index("\n}\n")]
    check("...used for a guest with a Swift runtime, libobjc's own otherwise",
          alloc.index("made = allocateClassPairInReach(super, name, extra);")
          < alloc.index("if (!made) made = objc_allocateClassPair(super, name, extra);"), True)
    reach = src[src.index("static Class allocateClassPairInReach("):]
    reach = reach[:reach.index("\n}\n")]
    check("...built with objc_initializeClassPair in memory of this side's choosing",
          'dlsym(RTLD_DEFAULT, "objc_initializeClassPair")' in reach
          and "initialize(super, name, (Class)cls, (Class)(cls + one));" in reach, True)
    host = src[src.index("static uint8_t* classReachHost() {"):]
    host = host[:host.index("\n}\n")]
    check("...whose host addresses have the reach as their low half",
          "void* want = reinterpret_cast<void*>((hi << 32) | kClassReachBase);" in host
          and "if (got == want) return static_cast<uint8_t*>(got);" in host, True)
    check("...and the guest is given the reach as zeros, only where Swift may read it",
          "if (!memory_.openUnlisted(kClassReachBase, kClassReachSize, &reach_err))" in src
          and src.index("swift_present_ = loader_.brought() > 0;")
          < src.index("if (!memory_.openUnlisted(kClassReachBase, kClassReachSize, &reach_err))"), True)


@tier("anywhere")
def check_a_touch_is_immortal_to_the_guest() -> None:
    """A UITouch or its event is UIKit's for the sequence; the guest's own
    retain/release of one does nothing to the real count.

    -[UITouchesEvent _clearTouches] on the phone released a touch whose memory
    had been freed and reused, with nothing of the guest's on the stack: the
    guest had dropped a touch UIKit was still holding. The handle/shell-gated
    ledger balances a retain against a release, but whatever unbalanced this ran
    on an object of this class by a path the ledger did not cover. Gating on the
    class -- retain and release both no-ops, on the message and ARC spellings
    -- is the guarantee the guest cannot drop one, and it is cached because the
    check sits on the retain/release path.
    """
    print("\na touch is immortal to the guest")
    src = read_source("core/src/bridge/objc_bridge.mm")
    check("there is a class gate, cached",
          "bool ObjCBridge::uikitOwnsLifetime(const void* obj) const" in src
          and "std::unordered_map<const void*, bool> cache;" in src, True)
    check("...covering UITouch and UIEvent",
          'objc_getClass("UITouch")' in src and 'objc_getClass("UIEvent")' in src,
          True)
    check("the message path short-circuits retain/release on them",
          "uikitOwnsLifetime(receiver)) {" in src, True)
    check("and the ARC path does too",
          "if (uikitOwnsLifetime(obj)) {" in src, True)


@tier("anywhere")
def check_a_fault_on_the_way_out_is_not_a_crash() -> None:
    """A guest that faults in the notifications sent as it is closed.

    tellGuestItIsGoingAway sends -applicationWillTerminate: and its two
    siblings so an app of this era can save. A fault in one of them is a
    fault in a process a device was ending anyway. A guest that faults in
    its terminate handler whenever it is closed during its load had every
    close followed by the launcher's alert that the app had stopped.
    """
    print("\na fault on the way out is not a crash")
    hdr = read_source("core/include/ios32/objc_bridge.h")
    body = hdr[hdr.index("void noteGuestDeath(Death kind, const char* detail) {"):]
    body = body[:body.index("void noteDeathOnTheWayOut(const char* detail);")]
    check("a death while going away is noted but not reported",
          ("if (going_away_.load(std::memory_order_relaxed)) {" in body,
           body.index("noteDeathOnTheWayOut(detail);") < body.index("if (on_death_) on_death_(kind, detail);"),
           body.index("died_ = true;") < body.index("noteDeathOnTheWayOut(detail);")),
          (True, True, True))


@tier("anywhere")
def check_the_idle_timer_is_set_on_the_main_thread() -> None:
    """-setIdleTimerDisabled: is made on the main thread, whoever sends it.

    UIApplication is off the list of receivers a worker's send is hopped for,
    measured: a game loop asks +sharedApplication several times a frame. But
    this one send updates the scene's client settings, and FrontBoard asserts
    that happens on its own queue -- a guest that sends it from its game
    thread had BSServiceMainRunLoopQueue's assertBarrierOnQueue end the launcher
    with a SIGTRAP. So it is picked out by selector, on both send paths.
    """
    print("\nthe idle timer is set on the main thread")
    src = read_source("core/src/bridge/objc_bridge.mm")
    fn = src[src.index("static bool mainThreadOnlyApplicationSend("):]
    fn = fn[:fn.index("\n}\n")]
    check("the send is picked out by selector, on a UIApplication instance",
          'strcmp(sel, "setIdleTimerDisabled:") != 0' in fn
          and "classDescendsFrom(cls, [UIApplication class])" in fn, True)
    # The NSInvocation path names it by sel_getName; the libffi path and the
    # typed call for a plain struct return both have sel_name to hand.
    check("...on every send path",
          (src.count("mainThreadOnlyApplicationSend(receiver, sel_getName(sel))"),
           src.count("mainThreadOnlyApplicationSend(receiver, sel_name)")), (1, 2))


@tier("anywhere")
def check_a_handle_holds_its_object_for_a_turn() -> None:
    """What the guest was handed is held by the table to the end of the turn.

    The table's two references kept every object the guest was handed for the
    session, and with each array, notification or view the guest's own objects
    in it, whose -dealloc never came. An animation was the first seen: it
    keeps its delegate and its -setValue:forKey: values, and a main menu that
    waited for its own -dealloc to present the game never got it. What the
    table does is measured by m32run --handleturn; this is how it is written.
    """
    print("\na handle holds its object for a turn")
    src = read_source("core/src/bridge/objc_bridge.mm")
    hdr = read_source("core/include/ios32/objc_bridge.h")
    pred = src[src.index("static bool heldForATurn(const void* obj, const void* cls) {"):]
    pred = pred[:pred.index("\n}\n")]
    check("every object but a class and one of CoreFoundation's own class",
          ("return cls != (const void*)plain_cf && !object_isClass((id)obj);" in pred,
           "ios32::plainCFTypeClass()" in pred), (True, True))
    check("...and under IOS32_HANDLES_HELD=session an animation alone",
          ("if (handlesHeld() == HandlesHeld::kSession)\n"
           "        return animation && classDescendsFrom(cls, animation);" in pred,
           'objc_getClass("CAAnimation")' in pred), (True, True))
    made = src[src.index("uint32_t ObjCBridge::handleFor(void* obj) {"):]
    made = made[:made.index("\n}\n")]
    check("a new entry whose references the table took is recorded",
          ("if (took && heldForATurn(obj, obj_class)) {" in made,
           "transient_handles_.push_back(static_cast<uint32_t>(objects_.size() - 1));" in made),
          (True, True))
    check("...and an entry given back takes them again when it crosses again",
          ("transient_dropped_.count((had - kHandleBase) / kHandleStride) != 0;" in made,
           "if (again) takeTransientAgain(had, obj);" in made),
          (True, True))
    sweep = src[src.index("void ObjCBridge::sweepTransientHandles() {"):]
    sweep = sweep[:sweep.index("\n}\n", sweep.index("void ObjCBridge::giveBackTheTables("))]
    check("the sweep gives back only what the guest holds none of, outside the locks",
          ("(guest_owed_.count(e.second) ? owned : free_of).push_back(e);" in sweep,
           "objects_retained_[e.first] = 0;" in sweep,
           "let_go.swap(let_go_);" in sweep,
           sweep.index("for (const auto& e : give) {") > sweep.rindex("std::lock_guard"),
           "if (shut_down_ || died_) return;" in sweep),
          (True, True, True, True, True))
    again = src[src.index("void ObjCBridge::takeTransientAgain(uint32_t handle, void* obj) {"):]
    again = again[:again.index("\n}\n")]
    check("taking again retains before the entry says so, and undoes a lost race",
          (again.index("[(id)obj retain];") < again.index("objects_retained_[i] = 1;"),
           "transient_dropped_.erase(i)" in again,
           "if (!kept) {" in again),
          (True, True, True))
    check("the sweep runs at the end of each main turn and goes with the session",
          ("kCFRunLoopBeforeWaiting | kCFRunLoopExit" in src,
           "if (in_transition_turn_) return;\n                sweepTransientHandles();\n"
           "                sweepWindowsLetGo();\n                sweepRootsLetGo();\n            });" in src,
           "CFRunLoopObserverInvalidate(static_cast<CFRunLoopObserverRef>(transient_observer_));" in src,
           "void* transient_observer_ = nullptr;" in hdr),
          (True, True, True, True))


@tier("mac")
def check_what_the_guest_was_handed_goes_when_its_last_holder_does() -> None:
    """An object lives by the table to the end of a main turn or the guest's own last release, whichever is first.

    Off the main thread, not at all.

    m32run --handleturn hands over an array whose one object says when it is
    deallocated and on which thread, as the guest's calls do, on the main
    thread and off it. IOS32_HANDLES_HELD=session is the table as it was, and
    =never the main thread treated as any other.
    """
    print("\nwhat the guest was handed goes when its last holder does")
    said = {}
    with tempfile.TemporaryDirectory() as tmp:
        image = asm_image(Path(tmp), "    .globl _nothing\n_nothing:\n    bx lr\n")
        for held in ("", "session", "never"):
            env = {k: v for k, v in os.environ.items() if k != "IOS32_HANDLES_HELD"}
            if held:
                env["IOS32_HANDLES_HELD"] = held
            r = subprocess.run([str(M32RUN), str(image), "--classes", "0", "--handleturn"],
                               capture_output=True, text=True, timeout=300, env=env)
            out = r.stdout[r.stdout.find("== how long the handle table holds"):]
            said[held] = [v for _, v in re.findall(r"^  (\S.*?)  +(\S.*)$", out, re.M)]
            check(f"the probe ran{' with ' + held if held else ''}", r.returncode, 0)
    off = "gone, off the main thread"
    check("to the end of the turn; the guest's own, to the release it lets go with; one "
          "handed over again, to the end of that one; off the main thread, no longer than its "
          "holders, and what it held goes there; a timer that went is not the session's end's to "
          "invalidate; a notification no longer than its poster has it; and CoreFoundation's own "
          "class for good",
          said[""][:15], ["there", "gone", "there", "gone", "gone", "there", "gone",
                          "there", off, off, "there", "gone", "gone", "gone", "there"])
    check("IOS32_HANDLES_HELD=session: nothing goes",
          said["session"][:15], ["there"] * 15)
    check("IOS32_HANDLES_HELD=never: with its last holder, on every thread",
          said["never"][:15], ["gone", "gone", "there", "gone", "gone", "gone", "gone",
                               "there", off, off, "gone", "gone", "gone", "gone", "there"])
    check("a data made at the address of one that went has its own bytes; the copies made for "
          "the guest go with the datas; and a weak variable of what has gone is nil",
          [said[held][15:19] for held in ("", "never")],
          [["its own", "2 at most, 0 at the end", "the object", "gone, nil"]] * 2)
    check("what main() was handed before UIApplicationMain is there for as long as the app is",
          said[""][19:], ["there"])


@tier("local")
def check_a_dying_object_gets_a_handle_and_no_references() -> None:
    """The handle table writes down only the references it took.

    -retain sent to an object that is deallocating takes nothing and says
    nothing. handleFor and takeTransientAgain sent it twice and recorded two
    references all the same, and for an entry the end of a turn gives back --
    an animation, a picture the guest let go of -- the sweep then released
    twice what was never retained, after dropping the lock the object's reaper
    was waiting for: the launcher died in the first of those releases, on a
    block already freed. A guest hands over a dying object whenever its
    -dealloc sends anything, and a crash guard that replaces -[UIView dealloc]
    with code of its own does so for every view.

    The first reference is now taken with -_tryRetain (NSObject's over
    _objc_rootTryRetain, CoreFoundation's own for a bridged class), or by
    asking -_isDeallocating first for a class with a -retain of its own; only
    one that took is followed by the second, the flag and the turn's list.
    The sweep, under the lock, passes over an entry whose object is
    deallocating or is no longer an object.

    **m32run --dyinghandle** hands an animation of a class that counts its
    releases over from inside its own -dealloc and ends a turn there: two
    releases were sent it, and none is now -- first handed over there, handed
    again after an earlier turn gave it back, with a -retain of its own, from
    the -dealloc of what it held by association, and a thousand times over. A
    live animation is still given back its two.
    """
    print("\na dying object gets a handle and no references")
    r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--dyinghandle", "--classes", "0"],
                       capture_output=True, text=True, timeout=300)
    if r.returncode != 0:
        raise SystemExit(f"m32run --dyinghandle failed:\n{r.stdout}\n{r.stderr}")
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
    out = out[out.index("== an object handed over while it is deallocating, "
                        "at the end of the turn =="):]
    rows = re.findall(r"^  (\S.*?)\s\s+(\S.*)$", out, re.M)
    live = [
        ("releases given back to a live animation at the end of its turn", "2"),
        ("...and none at the end of the next", "0"),
        ("...handed over again, given back at the end of that turn", "2"),
        ("...under the handle it had, which still names it", "yes"),
        ("...and names nothing once it has gone", "yes"),
    ]
    dying = [
        ("releases given back to an animation first handed over in its -dealloc", "0"),
        ("...which had a handle that named it there", "yes"),
        ("...and names nothing once it has gone", "yes"),
        ("releases given back to one given back before and handed again in -dealloc", "0"),
        ("...which had the handle it had before", "yes"),
        ("...and names nothing once it has gone", "yes"),
    ]
    own = [
        ("releases given back to one with a -retain of its own, handed in -dealloc", "0"),
        ("...whose -retain was not sent as it went", "yes"),
        ("...and names nothing once it has gone", "yes"),
        ("a live one of that class is retained through its own -retain", "2 times"),
        ("...and given back at the end of its turn", "2"),
    ]
    late = [
        ("releases given back to a thousand handed over as they went", "0"),
        ("references the table takes to a live image", "2"),
        ("...to a live string", "2"),
        ("...and to a live data provider, which counts for itself", "2"),
        ("releases given back to one handed over as what it held by association went", "0"),
    ]
    check("a live animation is given back its two at the end of its turn, as before",
          rows[:len(live)], live)
    check("one handed over inside its own -dealloc is sent no release, and its reaper "
          "empties the entry",
          rows[len(live):len(live) + len(dying)], dying)
    check("a class with a -retain of its own is asked first, and retained through it alive",
          rows[len(live) + len(dying):len(live) + len(dying) + len(own)], own)
    check("...and so a thousand times, and from the -dealloc of what it held; what "
          "CoreFoundation counts, or counts for itself, is held twice alive",
          rows[len(live) + len(dying) + len(own):], late)
    src = read_source("core/src/bridge/objc_bridge.mm")
    cf = src[src.index("static bool countsThroughACallback(void* obj, Class cls) {"):]
    cf = cf[:cf.index("\n}\n")]
    check("a CoreFoundation type with a count of its own is told by its class record "
          "and asked neither question",
          ("_CFRuntimeGetClassWithTypeID(CFGetTypeID((CFTypeRef)obj))" in cf,
           "(CFIndex(1) << 3)" in cf,
           "if (cls && countsThroughACallback(obj, cls)) {\n        [(id)obj retain];\n"
           "        return true;" in src,
           "!countsThroughACallback(obj, cls) &&" in src),
          (True, True, True, True))
    take = src[src.index("static bool takeAReferenceIfAlive(void* obj) {"):]
    take = take[:take.index("\n}\n")]
    check("the first reference is tried for, round no class's own -retain, and a class "
          "is asked nothing",
          ('sel_registerName("_tryRetain")' in take,
           "if (object_isClass((id)obj)) {\n        [(id)obj retain];\n        return true;" in take,
           "class_getMethodImplementation(cls, @selector(retain)) != plain_retain" in take,
           "if (objectIsDeallocating(obj)) return false;" in take,
           "return ((BOOL (*)(id, SEL))objc_msgSend)((id)obj, attempt);" in take),
          (True, True, True, True, True))
    made = src[src.index("uint32_t ObjCBridge::handleFor(void* obj) {"):]
    made = made[:made.index("\n}\n")]
    check("a new entry's two are the try and, only where it took, the retain",
          ("if (takeAReferenceIfAlive(obj)) {\n"
           "                if (heldOnThisThread(obj_class) || !heldForATurn(obj, obj_class)) {\n"
           "                    [(id)obj retain];\n"
           "                    took = true;" in made,
           "objects_retained_.push_back(took ? 1 : 0);" in made,
           "if (took && heldForATurn(obj, obj_class)) {" in made,
           "} else if (took && over_a_picture) {" in made),
          (True, True, True, True))
    again = src[src.index("void ObjCBridge::takeTransientAgain(uint32_t handle, void* obj) {"):]
    again = again[:again.index("\n}\n")]
    check("...and so are the two taken again, before the entry is touched",
          (again.index("if (!takeAReferenceIfAlive(obj)) {")
           < again.index("return;", again.index("if (!takeAReferenceIfAlive(obj)) {"))
           < again.index("[(id)obj retain];") < again.index("std::lock_guard"),
           again.count("[(id)obj retain];")), (True, 1))
    became = src[src.index("uint32_t ObjCBridge::handleBecame("):]
    became = became[:became.index("\n}\n")]
    check("...and the two for what an initialiser answered",
          ("if (!takeAReferenceIfAlive(to)) return handleFor(to);\n    [(id)to retain];"
           in became, became.count("[(id)to retain];")), (True, 2))
    sweep = src[src.index("void ObjCBridge::sweepTransientHandles() {"):]
    sweep = sweep[:sweep.index("\n}\n", sweep.index("void ObjCBridge::giveBackTheTables("))]
    third = sweep[sweep.index("std::vector<std::pair<void*, int>> give;"):]
    locked = third[third.index("std::lock_guard<std::mutex> lock(handles_mutex_);"):
                   third.index("for (const auto& e : gone)")]
    check("the sweep passes over the dying and the gone under the lock, and gives "
          "back to neither",
          ("if (!isNativeObject(e.second)) {" in locked,
           "if (objectIsDeallocating(e.second)) {" in locked,
           locked.index("if (!isNativeObject(e.second)) {")
           < locked.index("if (objectIsDeallocating(e.second)) {")
           < locked.index("give.emplace_back(e.second, back);"),
           locked.count("continue;"),
           "for (const auto& e : gone) forgetHandle(kHandleBase + e.first * kHandleStride, "
           "e.second);" in third),
          (True, True, True, 2, True))


@tier("local")
def check_an_entry_that_outlived_its_object_is_not_taken_again() -> None:
    """What has the address of an object that went without emptying its entry
    is filed for what it is, and sent nothing if it is no object.

    An entry of the handle table is emptied by its reaper, held by association.
    A CoreFoundation type that keeps its own count is freed by its own
    callback and takes no association off: a data provider and a colour space
    go and their reapers are never run. Both are given back once the guest has
    let go, so every one a guest made and released left an entry that held
    nothing, was down as given back, and named an address malloc gave to
    somebody else -- and handleFor, finding that entry, took the table's two
    again without looking. A guest that replaces -[__NSCFArray objectAtIndex:]
    reads every array in the process through its own code, CFNetwork's among
    them, whose elements are C++ objects: the launcher died walking a vtable
    as a class.

    handleFor now reads the address first, sending nothing: what is there has
    to be an object of the class the entry was made for or one below it.
    Otherwise the entry is forgotten and what is there gets an entry of its
    own -- a plain token with no references and no class word for a block that
    is no object, the usual two and a reaper for an object.

    **m32run --staleentry** builds an animation in a block of its own, hands
    it over, ends the turn, and writes over the first word without
    deallocating it: with a vtable's address (plain), with bit 0 set as well
    (signed), with another class (object), with a class below its own
    (subclass). The first two ended the process, or came back with the word
    counted into; the third was given back at the end of the turn under the
    animation's handle; the fourth is as it was.
    """
    print("\nan entry that outlived its object is not taken again")

    def rows(shape: str):
        r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--staleentry", shape, "--classes", "0"],
                           capture_output=True, text=True, timeout=300)
        if r.returncode != 0:
            return [("m32run --staleentry " + shape, f"ended with {r.returncode}")]
        out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
        out = out[out.index("== what has the address of an object that went without "
                            "emptying its entry =="):]
        return re.findall(r"^  (\S.*?)\s\s+(\S.*)$", out, re.M)

    block = [
        ("a block that is no object, where an animation given back was, crosses twice", "yes"),
        ("...its first word as it was after the end of that turn", "yes"),
        ("...under a handle of its own, the same both times, which names it", "yes"),
        ("...whose word names no class", "yes"),
        ("...and the animation's handle names nothing", "yes"),
    ]
    check("a block whose first word is a vtable's address is sent nothing and filed "
          "as a token", rows("plain"), block)
    check("...and so is one whose first word has bit 0 set, which a retain would have "
          "counted into", rows("signed"), block)
    check("an object of another class at that address is held as any object is, under "
          "a handle of its own",
          rows("object"),
          [("references taken to an object of another class where the animation was", "2"),
           ("...and left after the end of the turn, which gives any object's back", "0"),
           ("...under a handle of its own, the same both times, which names it", "yes"),
           ("...whose word names its class", "yes"),
           ("...and the animation's handle names nothing", "yes")])
    check("an animation whose class became one below its own keeps its handle and is "
          "given back as before",
          rows("subclass"),
          [("references taken again to an animation now of a class below its own", "2"),
           ("...and left after the end of the turn, which gives them back", "0"),
           ("...under the handle it had, which still names it", "yes")])
    src = read_source("core/src/bridge/objc_bridge.mm")
    made = src[src.index("uint32_t ObjCBridge::handleFor(void* obj) {"):]
    made = made[:made.index("\n}\n")]
    check("handleFor reads the address before an entry given back is taken again, and "
          "forgets one that outlived its object",
          ("if (had && again && entryOutlivedItsObject(had, obj)) {\n"
           "        forgetHandle(had, obj);\n        had = 0;\n    }" in made,
           made.index("entryOutlivedItsObject(had, obj)")
           < made.index("if (again) takeTransientAgain(had, obj);")),
          (True, True))
    asked = src[src.index("bool ObjCBridge::entryOutlivedItsObject(uint32_t handle, void* obj) {"):]
    asked = asked[:asked.index("\n}\n")]
    told = asked[:asked.index("if (outlived) {")]
    check("...asked without a send: the class by its isa, the entry's by the word the "
          "guest reads, a class below it still the object",
          ("const void* now = nativeClassOf(obj);" in told,
           "const uint32_t word = memory_.read<uint32_t>(handle);" in told,
           "if (named && isRegisteredClass(named)) made_for = named;" in told,
           "!now || (made_for && !classDescendsFrom(now, (Class)const_cast<void*>(made_for)))"
           in told,
           "objc_msgSend" in told or "[(id)" in told),
          (True, True, True, True, False))
    again = src[src.index("void ObjCBridge::takeTransientAgain(uint32_t handle, void* obj) {"):]
    again = again[:again.index("\n}\n")]
    check("...and nothing is taken again from what is not an object",
          again.index("if (!isNativeObject(obj)) return;")
          < again.index("if (!takeAReferenceIfAlive(obj)) {"), True)


@tier("local")
def check_a_type_that_counts_for_itself_is_held_to_the_last() -> None:
    """The table lets go last of what goes without emptying its entry.

    An entry of the handle table is emptied by a reaper the object holds by
    association. A CoreFoundation type that keeps its own count -- of what a
    guest is handed, a data provider and a colour space -- is freed by its own
    callback with its associations where they were, so no reaper runs. Given
    back both of the table's references once the guest had let go, each one
    went with the image made from it and left its entry naming the address:
    one for every provider a guest made, for the rest of the session.

    The end of a turn now gives back one of the two and keeps the other, and
    at the end of each turn after reads the count: at one, the reference is
    the table's alone, and the entry is emptied, the associations taken off
    and the reference given back. Nothing is read of an address the table
    holds no reference to.

    **m32run --lastheld** makes a provider, a colour space and an image from
    them a turn and lets them go; lets the provider go a turn before the
    image; holds a provider across turns; and retains one again. With
    IOS32_HELD_TO_LAST=0 the entries of the freed are left as they were.
    """
    print("\na type that counts for itself is held to the last")

    said = []

    def rows(env=None):
        r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--lastheld", "--classes", "0"],
                           capture_output=True, text=True, timeout=300,
                           env=dict(os.environ, **(env or {})))
        if r.returncode != 0:
            raise SystemExit(f"m32run --lastheld failed:\n{r.stdout}\n{r.stderr}")
        said.append(r.stderr)
        out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
        out = out[out.index("== a data provider and a colour space the guest made and "
                            "let go of, in the table =="):]
        return re.findall(r"^  (\S.*?)\s\s+(\S.*)$", out, re.M)

    held = rows()
    check("every one of them was there to be let go of: none had lost its header, and "
          "the log says once that the table let go last",
          ("had gone all the same" in said[0],
           said[0].count("the handle table let go of the last reference to")),
          (False, 1))
    check("no entry is left naming a provider or a colour space that has gone, and one "
          "the guest or an image holds keeps its entry and handle",
          held,
          [("pictures made from a provider and a colour space, one a turn, all let go", "200"),
           ("...providers CoreGraphics freed", "200"),
           ("...whose entries still name the address they had", "0"),
           ("...colour spaces whose entries still name an address", "0"),
           ("...images whose entries do", "0"),
           ("...entries the table has more than before", "0"),
           ("providers freed while the images made from them are still held", "0"),
           ("...whose handles name them, as the colour spaces' do", "yes"),
           ("...and are the handles they are handed over under again", "yes"),
           ("...references to one of them besides the image's", "1"),
           ("...none freed by being handed over again", "yes"),
           ("...and freed at the end of the turn the images are let go in", "100"),
           ("...entries of theirs and their colour spaces' that still name an address", "0"),
           ("...entries the table has more than before", "0"),
           ("of 1500 providers whose images went in one turn, freed four turns later", "1500"),
           ("...entries the table has more than before", "0"),
           ("a provider the guest holds keeps its entry and handle across the turns", "yes"),
           ("...and is not one the table holds a last reference to", "yes"),
           ("...and goes at the end of the turn the guest lets go in", "yes"),
           ("a provider retained again by the guest outlives the image it was held by", "yes"),
           ("...and goes with the release of that reference", "yes"),
           ("the shared colour space, made and let go a turn, keeps one handle", "yes"),
           ("...entries the table has more than before", "1"),
           ("providers freed more than once", "0")])
    # Without it: which block malloc hands out next decides how many entries
    # there are, so only what does not depend on that is compared.
    old = rows({"IOS32_HELD_TO_LAST": "0"})
    was = dict()
    for label, value in old:
        was.setdefault(label, value)
    check("with IOS32_HELD_TO_LAST=0 the entries of the freed name their addresses "
          "still, and the table holds nothing of a provider an image holds",
          (int(was["...whose entries still name the address they had"]) > 100,
           int(was["...colour spaces whose entries still name an address"]) > 100,
           int(was["...entries of theirs and their colour spaces' that still name an "
                   "address"]) > 100,
           was["...references to one of them besides the image's"],
           was["...and goes at the end of the turn the guest lets go in"],
           was["providers freed more than once"]),
          (True, True, True, "0", "no", "0"))
    src = read_source("core/src/bridge/objc_bridge.mm")
    sweep = src[src.index("void ObjCBridge::sweepTransientHandles() {"):]
    sweep = sweep[:sweep.index("\n}\n", sweep.index("void ObjCBridge::giveBackTheTables("))]
    check("the end of a turn gives back all but one of such an object's, once, and "
          "looks at the kept ones after its releases",
          ("if (transient_handles_.empty() && last_held_.empty() && !any_gone_.load()) return;" in sweep,
           "int back = 2;\n                if (heldToTheLast(e.second)) {\n"
           "                    if (last_held_.insert(e.first).second) {\n"
           "                        last_held_queue_.push_back(e.first);\n"
           "                        back = 1;" in sweep,
           "for (int n = 0; n < e.second; ++n) [(id)e.first release];" in sweep,
           sweep.index("[(id)e.first release];") < sweep.index("sweepLastHeld(fresh);")),
          (True, True, True, True))
    told = src[src.index("static bool heldToTheLast(void* obj) {"):]
    told = told[:told.index("\n}\n")]
    check("...told by the type's own count, as the references are taken",
          ("countsThroughACallback(obj, cls)" in told, "holdsToTheLast()" in told,
           'getenv("IOS32_HELD_TO_LAST")' in src), (True, True, True))
    last = src[src.index("void ObjCBridge::sweepLastHeld(const std::vector<uint32_t>& fresh) {"):]
    last = last[:last.index("\n}\n")]
    emptied = last.index("objects_[i] = nullptr;")
    check("the count is read under the lock, of an entry not taken again whose object "
          "still has its header, and the entry emptied there before anything is released",
          ("there[k] = stillHasItsHeader(ask[k].second);" in last,
           last.index("there[k] = stillHasItsHeader(ask[k].second);")
           < last.rindex("std::lock_guard<std::mutex> lock(handles_mutex_);")
           < last.index("if (there[k] && CFGetRetainCount((CFTypeRef)obj) != 1) continue;")
           < emptied < last.index("[(id)e.second release];"),
           "objects_[i] != obj ||\n                objects_retained_[i]) {\n"
           "                continue;" in last,
           "handles_.erase(named);" in last and "last_held_.erase(i);" in last,
           "(there[k] ? last : gone).emplace_back(i, obj);" in last,
           last.count("[(id)e.second release];"),
           "retain]" in last),
          (True, True, True, True, True, 1, False))
    check("...its associations taken off by hand, the reaper among them saying nothing",
          ("t_entry_emptied_by_hand = e.second;\n"
           "        objc_removeAssociatedObjects((id)e.second);\n"
           "        t_entry_emptied_by_hand = nullptr;\n"
           "        [(id)e.second release];" in last,
           "if (reaper_object == ios32::t_entry_emptied_by_hand) {\n"
           "        [super dealloc];\n        return;" in src),
          (True, True))
    header = src[src.index("static bool stillHasItsHeader(const void* obj) {"):]
    header = header[:header.index("\n}\n")]
    check("...the header read in one read that cannot fault, and nothing sent",
          ("vm_read_overwrite(mach_task_self()," in header,
           "words[1] != 0" in header, "objc_msgSend" in header or "[(id)" in header),
          (True, True, False))
    gone = src[src.index("void ObjCBridge::forgetHandle(uint32_t handle, void* obj) {"):]
    gone = gone[:gone.index("\n}\n")]
    stop = src[src.index("if (its != rank) continue;"):]
    stop = stop[:stop.index("std::unordered_map<void*, uint32_t>().swap(handles_);")]
    check("an entry that is forgotten is no longer held, and the session's end gives "
          "the kept one back with the table's others",
          ("if (!last_held_.empty()) last_held_.erase(idx);" in gone,
           "table = (took ? 2 : 0) + (last_held_.erase(static_cast<uint32_t>(i)) ? 1 : 0);"
           in stop,
           "if (obj && (table || the_guests)) {" in stop, "giveBack(obj, table, i);" in stop),
          (True, True, True, True))
    count = src[src.index("uint32_t ObjCBridge::guestRetainCount("):]
    count = count[:count.index("\n}\n")]
    check("...and the guest is not shown it in a count",
          "last_held_.count((filed - kHandleBase) / kHandleStride)) {\n"
          "            ours += 1;" in count, True)
    doc = (ROOT / "docs/debugging.md").read_text()
    check("the switch is documented", "`IOS32_HELD_TO_LAST=0`" in doc, True)


@tier("anywhere")
def check_a_nib_is_loaded_on_the_main_thread() -> None:
    """A nib a worker asks for is loaded on the main thread.

    Loading a nib builds its views as it decodes them, and one of them does
    not raise off the main thread but asserts: -[UIImageView initWithCoder:]
    sets its hidden flag, which begins loading its image, which is
    dispatch_assert_queue on the main queue -- a SIGTRAP, so the retry after a
    refusal never has a refusal to retry. A guest that loads a nib from the
    thread that starts its game ended the launcher there. Picked out
    by selector, on a bundle or a nib instance, on both send paths.
    """
    print("\na nib is loaded on the main thread")
    src = read_source("core/src/bridge/objc_bridge.mm")
    fn = src[src.index("static bool mainThreadOnlyNibSend("):]
    fn = fn[:fn.index("\n}\n")]
    check("both ways of loading one are picked out, on an instance",
          ('"loadNibNamed:owner:options:"' in fn,
           '"instantiateWithOwner:options:"' in fn,
           "bundle ? [NSBundle class] : [UINib class]" in fn,
           "!class_isMetaClass(" in fn), (True, True, True, True))
    # The NSInvocation path names it by sel_getName; the libffi path and the
    # typed call for a plain struct return both have sel_name to hand.
    check("...on every send path",
          (src.count("mainThreadOnlyNibSend(receiver, sel_getName(sel))"),
           src.count("mainThreadOnlyNibSend(receiver, sel_name)")), (1, 2))


@tier("anywhere")
def check_a_url_read_lends_the_turn() -> None:
    """Foundation's contents-of-URL readers lend the guest turn for a remote URL.

    +[NSDictionary dictionaryWithContentsOfURL:] on an http URL is a
    synchronous request inside, and it was made with the turn held:
    a guest that reads a plist that way on a worker had the sample show the
    thread in CFURLConnectionSendSynchronousRequest for two and a half seconds, and the main thread's rotation questions were declined
    against it. sendSynchronousRequest: itself lent already; the readers that
    wrap it did not.
    """
    print("\na URL read lends the turn")
    src = read_source("core/src/bridge/objc_bridge.mm")
    fn = src[src.index("bool sendBlocksOutsideTheGuest(id receiver, const char* sel,"):]
    fn = fn[:fn.index("\n}\n")]
    i = fn.index('if (strstr(sel, "ContentsOfURL:") &&')
    arm = fn[i:fn.index("return ![(NSURL*)url isFileURL];", i)]
    check("the contents-of-URL readers of the four Foundation families lend the turn",
          all(f'strncmp(sel, "{p}", {len(p)}) == 0' in arm
              for p in ("dictionaryWith", "arrayWith", "stringWith", "dataWith", "initWith")),
          True)
    check("...for Foundation's own receivers and the placeholders their +alloc answers",
          ('"NSDictionary", "NSMutableDictionary", "NSArray",' in arm,
           '"NSData", "NSMutableData"};' in arm,
           "foundation[i++] = k ? (const void*)object_getClass([k alloc]) : nullptr;" in arm,
           "if (!ours || storage.size() <= 2 || !storage[2]) return false;" in arm),
          (True,) * 4)
    check("...for a URL that is not a file's, read off its class and never asked",
          ("classDescendsFrom((const void*)object_getClass(url), [NSURL class])" in arm,
           "[url isKindOfClass:" in arm,
           fn.index('if (strstr(sel, "ContentsOfURL:") &&')
           > fn.index('if (strcmp(sel, "sendSynchronousRequest:returningResponse:error:") == 0) {')),
          (True, False, True))
    # And the classifier's answer is used on the ffi path, where these sends go.
    # Once what the send uses is held for it: see SendOutside.
    ffi = src[src.index("const bool blocks = sendBlocksOutsideTheGuest(receiver, sel_name, storage);\n"):]
    check("...and the ffi path lends what the classifier says blocks",
          0 < ffi.index("outside.uses(used, count);")
          < ffi.index("const LentTurn lent = blocks ? lendGuestTurn() : LentTurn{};") < 1000, True)


@tier("local")
def check_the_orientation_it_launches_in() -> None:
    """An app that turns its own view has to be told which way iOS started it.

    An armv6 Unity 3.0 guest that starts landscape on a device started
    portrait here, and both halves of why are in its Info.plist.

    Its UISupportedInterfaceOrientations names all four, which is the template's
    default and not a statement -- read as one it says "portrait is supported,
    therefore not landscape-only", and the launcher left the window upright.
    Its UIInterfaceOrientation names LandscapeRight, which in 4.2 was the
    orientation iOS launched the app in, and is the only line in the file that
    says anything. A bundle whose array names more than three is rare, so
    reading it this way moves few guests: an array that names Portrait alone
    is a statement, and the bundles that name no array at all go on resting
    on the nib test.

    Then the telling. A Unity 3 guest turns its own view -- the launcher
    leaves its window upright for exactly that reason -- and can learn which
    way up it is by polling -[UIDevice orientation] every frame. Told
    portrait, such a guest drew portrait for ever. The bundle's declared orientation is now what that
    answers, below anything the guest itself has said and above the scene,
    which belongs to the launcher and is upright whatever the guest draws.

    Only where the window is *not* being turned: an app this side turns has
    been dealt with, and telling it as well is the double turn
    setScreenFollowsOrientation exists to avoid.

    And the two landscapes are crossed. UIInterfaceOrientationLandscapeLeft is
    4 where UIDeviceOrientationLandscapeLeft is 3: the pair names the same
    physical position from opposite ends and the numbers follow the name. Put
    in the wrong way round it is invisible in every log and unmistakable on the
    screen -- a whole title screen drawn upside down, which is the only
    symptom that mistake has.
    """
    print("\nthe orientation it launches in")
    src = read_source("core/host/guest_runtime.mm")
    bridge = read_source("core/src/bridge/objc_bridge.mm")
    says = src[src.index("static bool guestOrientationArraySaysNothing("):]
    says = says[:says.index("\n}\n")]
    check("an array that names all four has said nothing",
          "return named == 4;" in says, True)
    check("...and the older key then decides, without the nib test",
          "if (guestOrientationArraySaysNothing(want)) {" in src
          and "NSString* one = guestLaunchOrientation(d);\n"
              "        if ([one isKindOfClass:NSString.class] && want) {" in src, True)
    # The two landscapes, written out because getting them backwards is a
    # picture upside down and nothing else.
    # Said once, in the core's reading of a name, which
    # check_a_plist_orientation_is_its_interface_number asks of m32run.
    check("the interface constants are used, not the device ones",
          "ios32::interfaceOrientationNamed(guestOrientationName(app.directory).UTF8String);"
          in src and "setGuestDeclaredOrientation(which);" in src
          and 'which = 4;' not in src, True)
    check("...and only where this side is not turning the window",
          "if (!turning_for_it) {" in src
          and "setGuestDeclaredOrientation(0);" in src, True)
    seed = bridge[bridge.index("void setGuestDeclaredOrientation("):]
    seed = seed[:seed.index("\n}\n")]
    check("the seed takes an interface orientation and nothing else",
          "(orientation >= 1 && orientation <= 4) ? orientation : 0;" in seed, True)
    # The order is interfaceOrientationTold's, which hostInterfaceOrientation
    # asks with the scene's own orientation in hand.
    host = bridge[bridge.index("int interfaceOrientationTold(int scene) {"):]
    host = host[:host.index("\n}\n")]
    scene = bridge[bridge.index("int sceneInterfaceOrientation() {"):]
    scene = scene[:scene.index("\n}\n")]
    check("what the guest said wins, then the bundle, then the scene",
          host.index("g_guest_orientation") < host.index("g_declared_orientation")
          and host.index("g_declared_orientation") < host.index("return scene < 0 ? 1 : scene;")
          and "connectedScenes" in scene
          and "int hostInterfaceOrientation() { return interfaceOrientationTold("
              "sceneInterfaceOrientation()); }" in bridge, True)
    check("...and it does not outlive the app that declared it",
          "g_declared_orientation = 0;" in bridge, True)

    # Read off the bundles themselves: the rule is about the staged apps and
    # is asserted against them rather than described.
    import plistlib
    def keys(bundle):
        with open(bundle / "Info.plist", "rb") as f:
            d = plistlib.load(f)
        return d.get("UISupportedInterfaceOrientations"), d.get("UIInterfaceOrientation")
    all_four, fewer = fixture("names_all_four_orientations").parent, fixture("names_fewer_orientations").parent
    for bundle in (all_four, fewer):
        if not (bundle / "Info.plist").exists():
            print(f"  \033[33mskip\033[0m {bundle.name} is not staged")
            return
    arr, one = keys(all_four)
    check("an app that names all four and starts LandscapeRight does",
          len(arr) == 4 and one == "UIInterfaceOrientationLandscapeRight", True)
    arr, _ = keys(fewer)
    check("...and one that names fewer, so it is left where it was, does",
          arr is not None and len(arr) < 4, True)


@tier("anywhere")
def check_an_exchange_answers_for_either_name_after_death() -> None:
    """After the guest has died, a framework method it exchanged answers with
    the framework's body whichever name the refused hook carries.

    A guest can exchange -objectForKey: and -replaceCharactersInRange:
    withString: with twins of its own; its refused hooks carried the twins'
    names, the lookup only knew the framework's, and UIKit's next label draw
    ran an attributed string off its end and aborted the launcher.
    """
    print("\nan exchange answers for either name after death")
    src = read_source("core/src/bridge/objc_bridge.mm")
    fn = src[src.index("void* ObjCBridge::exchangedOriginal(const void* receiver, const void* sel_v) const {"):]
    fn = fn[:fn.index("\n}\n")]
    check("the other side's body first, then this side's, never the guest's code",
          ("const IMP orig = method_getImplementation(other);" in fn,
           "const IMP here = method_getImplementation(m);" in fn,
           "if (here && !isGuestCode(here)) return (void*)here;" in fn,
           fn.index("method_getImplementation(other)") < fn.index("method_getImplementation(m)")),
          (True, True, True, True))


@tier("anywhere")
def check_an_introspected_class_is_realized_first() -> None:
    """The runtime's introspection calls get a realized class or none.

    class_getProperty on a shared-cache class this process had never used
    (ReactiveCocoa observing a CLLocation key path, in a guest) read the
    class's read-only data as the writable kind and took the launcher down.
    """
    print("\nan introspected class is realized first")
    src = read_source("core/src/bridge/objc_bridge.mm")
    helper = src[src.index("static Class realizedClass(Class cls) {"):]
    helper = helper[:helper.index("\n}\n")]
    check("the helper refuses a non-class and realizes through class_getInstanceMethod",
          ("if (!cls || !object_isClass((id)cls)) return nil;" in helper,
           "(void)class_getInstanceMethod(cls, @selector(class));" in helper),
          (True, True))
    check("...and the six introspection bridges go through it",
          src.count("if (!cls) cls = (Class)classForGuestAddress(cpu.r[0]);\n        cls = realizedClass(cls);"),
          6)


@tier("anywhere")
def check_a_guest_ivar_is_read_as_a_word() -> None:
    """object_get/setIvar and object_getInstanceVariable read a guest ivar's word.

    Guest ivars are registered as `[Nc]` blobs; object_getIvar reads a whole
    host id. A guest's settings walk got two NSString ivars run together
    (0x2adc98002adc98) or the guest's own address taken for the host's, and
    -initWithString: ended the process in object_getClass.
    """
    print("\na guest ivar is read as a word")
    src = read_source("core/src/bridge/objc_bridge.mm")
    fn = src[src.index("uint32_t* ObjCBridge::guestIvarWord(void* target, const void* ivar) const {"):]
    fn = fn[:fn.index("\n}\n")]
    check("a word of the ivar's bytes",
          "return reinterpret_cast<uint32_t*>(guestIvarBytes(target, ivar, 4));" in fn, True)
    fn = src[src.index("uint8_t* ObjCBridge::guestIvarBytes(void* target, const void* ivar, uint32_t size) const {"):]
    fn = fn[:fn.index("\n}\n")]
    check("only a guest blob ivar inside the guest window",
          ("if (!type || type[0] != '[') return nullptr;" in fn,
           "at + size > memory_.base() + GuestMemory::kAddressSpace" in fn),
          (True, True))
    check("...used by object_getIvar and object_setIvar",
          "if (uint32_t* word = guestIvarWord(target, iv)) {" in src, True)
    check("...and by object_getInstanceVariable",
          "const uint32_t* word = iv ? guestIvarWord(target, iv) : nullptr;" in src, True)


@tier("anywhere")
def check_mach_threads_are_per_app() -> None:
    """Whose Mach thread calls answer with real ports, decided per app by what its own image carries.

    A Boehm collector -- which Mono brings, and so every Unity app here has one
    -- reads the port back out of each of its thread records and compares it
    with mach_thread_self() to find itself. The constant port makes that
    comparison true for every record, and the record that matches is scanned
    from the collector's own sp up to *that record's* stack top: so each
    collection pairs its own sp with every registered thread's bound.

    Measured both ways, and each way has its death. A collector that asks
    thread_get_state for a thread nothing stopped is refused, and a refusal is
    a thing Boehm answers only by ABORT, so the app dies inside
    application:didFinishLaunchingWithOptions: with a black screen. The other
    is the pairing itself: GC_stack_range_for returns the main context's sp in
    callback slice zero and the top of a worker's stack in the malloc arena,
    and GC_mark_from walks up from one towards the other until the first
    unmapped page.

    What an app imports does not separate the two kinds: many more apps import
    thread_get_state than need the ports. What does is the collector itself --
    Boehm's darwin_stop_world.c, recognised by the message it aborts with --
    and so the image decides (stopsThreadsByPort), and nothing else does. The
    bundle identifier the launch hands over names the app in the log line and
    decides nothing: there was a list of identifiers once, the record of the
    apps measured one at a time, and every one of them carries the collector,
    which is check_ports_follow_the_collector's to show;
    check_an_identifier_alone_turns_no_ports_on asks the answer itself.

    Per launch rather than per process, because one process runs many guests --
    the same reason the screen override is set per launch.
    """
    print("\nMach threads are per app")
    src = read_source("core/src/bridge/objc_bridge.mm")
    head = read_source("core/include/ios32/objc_bridge.h")
    runtime = read_source("core/host/guest_runtime.mm")
    check("the decision is made per app",
          "void setMachThreadsForGuest(const char* bundle_id, bool stops_threads_by_port) {" in src
          and "void setMachThreadsForGuest(const char* bundle_id, bool stops_threads_by_port);"
          in head, True)
    fn = src[src.index("void setMachThreadsForGuest(const char* bundle_id, bool stops_threads_by_port) {"):]
    fn = fn[:fn.index("\n}\n")]
    # By the image alone: the identifier is in the log line and nowhere else,
    # so no list of apps can turn the ports on for one whose image does not
    # carry the collector.
    check("...by the image alone, and no identifier turns the ports on",
          ("g_mach_threads.store(stops_threads_by_port ? 1 : 0, std::memory_order_relaxed);" in fn,
           [line.strip() for line in fn.splitlines()[1:] if "bundle_id" in line], "strcmp" in fn),
          (True, ['bundle_id ? bundle_id : "the guest");'], False))
    check("...held per launch, not per process",
          "static std::atomic<int> g_mach_threads{0};" in src, True)
    check("...and set before any guest code runs",
          "setMachThreadsForGuest(app.identifier.UTF8String,\n" in runtime, True)
    # The variable has to win both ways or a run cannot be compared with
    # itself, which is how both measurements above were made.
    check("the environment variable overrides in both directions",
          "const int said = machThreadsFromEnv();" in src
          and "if (said >= 0) return said != 0;" in src
          and 'return strcmp(v, "0") == 0 ? 0 : 1;' in src, True)
    # The order matters: the container is what the identifier is read from,
    # and the guest's first pthread_create is what reads the answer.
    ident = runtime.find("setGuestContainer(app.identifier.UTF8String);")
    mach = runtime.find("setMachThreadsForGuest(app.identifier.UTF8String,")
    check("...and after the container it takes the identifier from",
          ident != -1 and mach != -1 and ident < mach, True)


def _mach_ports_for(*identifiers: str) -> dict[str, tuple[str, str]]:
    """What m32run --mach-ports answers for each identifier: the ports a guest of it is given with an image that
    carries no collector that stops threads by port, and with one that does -- "constant" or "own" each. Asked with
    IOS32_MACHTHREADS unset, which would answer for both."""
    env = {k: v for k, v in os.environ.items() if k != "IOS32_MACHTHREADS"}
    r = subprocess.run([str(M32RUN), "--mach-ports", *identifiers], capture_output=True, text=True, env=env)
    said = {}
    for line in r.stdout.splitlines():
        name, without, with_it = line.rsplit(" ", 2)
        said[name] = (without, with_it)
    return said


@tier("mac")
def check_an_identifier_alone_turns_no_ports_on() -> None:
    """A guest is given Mach ports of its own for the collector its image carries, and for nothing about its name.

    setMachThreadsForGuest is handed the bundle identifier and whether the
    app's own image carries a collector that stops threads by port
    (stopsThreadsByPort), and the second alone decides: m32run --mach-ports
    sets it both ways for each identifier it is given and says what
    machThreadsHonest answers. The apps once named in a list here are asked
    the same question by the private overlay's check of them,
    check_ports_follow_the_collector.
    """
    print("\nan identifier alone turns no ports on")
    said = _mach_ports_for("com.example.guest")
    check("a guest whose image carries no such collector keeps the constant port, and one whose image does gets "
          "its own", said.get("com.example.guest"), ("constant", "own"))
    check("...and docs/debugging.md names the probe",
          "`m32run --mach-ports ID...`" in read_source("docs/debugging.md"), True)


@tier("anywhere")
def check_a_pool_is_drained_only_where_it_was_made() -> None:
    """A guest pool's -drain pops only inside the call that made it.

    Once the call into the guest that pushed a pool has returned, the host
    may pop past its boundary, and a pop to a boundary that is gone is fatal
    in objc4. A guest can make its pool in main() and drain it at the end
    of every frame, from -layoutSubviews.
    """
    print("\na pool is drained only where it was made")
    src = read_source("core/src/bridge/objc_bridge.mm")
    fn = src[src.index("bool ObjCBridge::guestPoolIsOpenHere(const void* pool) {"):]
    fn = fn[:fn.index("\n}\n")]
    check("a pool made on another thread or in another call is not popped",
          ("if (it == guest_pools_.end()) return true;" in fn,
           "made.thread != (const void*)pthread_self() ||" in fn,
           "made.entry != currentGuestEntry()) {" in fn),
          (True, True, True))
    check("...and one that is takes the pools made after it with it",
          "j->second.order >= made.order" in fn, True)
    call = src[src.index("bool ObjCBridge::makeGuestCall("):]
    call = call[:call.index("r = runGuestCall(nested, c.addr_, core, c.by_pointer_, c.slot_, run, c.why_);")]
    owned = src[src.index("void ObjCBridge::noteOwnedResult("):]
    owned = owned[:owned.index("\n}\n")]
    check("each call into the guest is an entry, and a pool is noted where it is made",
          ("GuestEntry entry;" in call, "noteGuestPoolMade(made);" in owned),
          (True, True))
    body = src[src.index("BridgeResult ObjCBridge::msgSendBody("):]
    drain = body[body.index('strcmp(sel_name, "drain") == 0'):]
    drain = drain[:drain.index('if (strcmp(sel_name, "retain") == 0) {')]
    check("a -drain that cannot pop is answered and goes no further",
          ("!guestPoolIsOpenHere(receiver)" in drain,
           "returnToGuest(interpreter, 0);" in drain,
           "disposeOfGuestPool" in drain),
          (True, True, False))
    dispose = src[src.index("void ObjCBridge::disposeOfGuestPool(void* pool) {"):]
    dispose = dispose[:dispose.index("\n}\n")]
    check("a disposed pool is forgotten",
          "guest_pools_.erase(pool);" in dispose, True)


@tier("anywhere")
def check_a_registered_observer_is_not_kept_alive() -> None:
    """The bridge's record of a guest observer does not hold the observer.

    A guest's layer can observe its film; the record's retain kept
    it alive past its last release, so its -dealloc -- which takes the film
    off the screen and restarts the director -- never ran.
    """
    print("\na registered observer is not kept alive")
    src = read_source("core/src/bridge/objc_bridge.mm")
    note = src[src.index("void ObjCBridge::noteRegistration(void* receiver, const char* sel_name,"):]
    note = note[:note.index("\n}\n")]
    recycle = src[src.index("void ObjCBridge::recycleInstance(const void* obj, size_t size) {"):]
    recycle = recycle[:recycle.index("const uint8_t* p = static_cast<const uint8_t*>(obj);")]
    check("the observer is recorded bare and its entry goes when its instance is recycled",
          ("r.observer = observer;" in note, "[observer retain]" in note,
           "forgetRegistrationsOf(obj);" in recycle,
           "[(id)r.observer release];" in src),
          (True, False, True, False))


@tier("anywhere")
def check_a_tagged_word_without_a_class_is_nil() -> None:
    """A word with the tagged bit that the runtime gives no class is not filed.

    Two 32-bit registers read as one id became a handle whose every
    send failed as having no class this side can vouch for.
    """
    print("\na tagged word without a class is nil")
    src = read_source("core/src/bridge/objc_bridge.mm")
    body = src[src.index("uint32_t ObjCBridge::handleFor(void* obj) {"):]
    body = body[:body.index("if (uint32_t g = swiftObjectOf(obj)) return g;")]
    check("handleFor answers nil for a tagged-looking word with no class",
          "if ((reinterpret_cast<uintptr_t>(obj) >> 63) && !object_getClass((id)obj)) {" in body,
          True)


@tier("anywhere")
def check_a_framework_class_gets_its_frameworks_bundle() -> None:
    """bundleForClass: of a class an embedded framework defines is that framework's.

    The converter keeps only the last component of a library's install name,
    and frameworkBundleHolding looked for ".framework/" in it -- so it never
    matched, and a guest's SVProgressHUD looked for its .bundle of images in
    the app's directory.
    """
    print("\na framework class gets its framework's bundle")
    lower = read_source("rust/crates/ios32-core/src/build.rs")
    check("the converter stores the install name's last component",
          "let last = name.rsplit(|&c| c == b'/').next().unwrap_or(name);" in lower, True)
    src = read_source("core/src/bridge/objc_bridge.mm")
    fn = src[src.index("void* ObjCBridge::frameworkBundleHolding(uint32_t addr) {"):]
    fn = fn[:fn.index("\n}\n")]
    check("...so the directory is that name with .framework after it, and must exist",
          ('const std::string dir = name + ".framework";' in fn,
           '".framework/"' in fn.split("const std::string name(")[1],
           "fileExistsAtPath:path isDirectory:&is_dir] && is_dir" in fn),
          (True, False, True))


_LINKED_SDK_DRIVER = r"""// Written by tests/checks/objc_objects.py,
// check_the_sdk_a_guest_was_linked_against_is_read_in_one_place: linkedSdkNamed and linkedSdkOf, cut from
// core/src/bridge/objc_bridge/guest_facts_strings.mm.
#import <Foundation/Foundation.h>
#include <stdlib.h>
#include <initializer_list>
@@CUT@@
int main() {
    @autoreleasepool {
        const auto say = [](const char* what, NSDictionary* info) {
            printf("%s: %g\n", what, linkedSdkOf((const void*)info));
        };
        say("the SDK of 3.2 out of the tools of 4", @{@"DTSDKName" : @"iphoneos3.2", @"DTPlatformVersion" : @"4.0 GM"});
        say("the SDK of 3.0 out of the tools of 3.2", @{@"DTSDKName" : @"iphoneos3.0", @"DTPlatformVersion" : @"3.2"});
        say("the name alone", @{@"DTSDKName" : @"iphoneos3.1.3"});
        say("the platform alone", @{@"DTPlatformVersion" : @"4.2 Seed 2"});
        say("a name with no version", @{@"DTSDKName" : @"iphoneos", @"DTPlatformVersion" : @"6.1"});
        say("a name that is no string", @{@"DTSDKName" : @7, @"DTPlatformVersion" : @"5.0"});
        say("two digits", @{@"DTSDKName" : @"iphoneos10.3", @"DTPlatformVersion" : @"10.3"});
        say("neither", @{@"CFBundleName" : @"x"});
        say("no Info.plist", nil);
    }
    return 0;
}
"""


@tier("mac")
def check_the_sdk_a_guest_was_linked_against_is_read_in_one_place() -> None:
    """The SDK an app names is DTSDKName's, DTPlatformVersion's where that names none, and one function reads it.

    The second key is the version of the developer tools' platform. An iPad app of 2010 was built against the SDK
    of 3.2 by the tools of iOS 4, and was taken for an app of iOS 4; one built by the first tools of 3.0 has the
    name alone, and was taken for one older than iPhone OS 2. Each of five places read the keys its own way."""
    print("\nthe SDK a guest was linked against")
    src = read_source("core/src/bridge/objc_bridge/guest_facts_strings.mm")

    def cut(start: str) -> str:
        body = src[src.index(start):]
        return body[:body.index("\n}\n") + 3]

    with tempfile.TemporaryDirectory() as tmp:
        source, exe = Path(tmp) / "linked_sdk.mm", Path(tmp) / "linked_sdk"
        source.write_text(_LINKED_SDK_DRIVER.replace(
            "@@CUT@@", cut("double linkedSdkNamed(const char* sdk_name") + cut("double linkedSdkOf(const void* info_plist")))
        built = subprocess.run(["xcrun", "clang++", "-std=c++17", "-fno-objc-arc", "-framework", "Foundation",
                                "-o", str(exe), str(source)], capture_output=True, text=True)
        check("the driver compiles", built.stderr if built.returncode else "", "")
        said = dict(line.split(": ", 1) for line in
                    subprocess.run([str(exe)], capture_output=True, text=True).stdout.splitlines()) if not built.returncode else {}
    check("the SDK's own name before its tools' version",
          (said.get("the SDK of 3.2 out of the tools of 4"), said.get("the SDK of 3.0 out of the tools of 3.2"),
           said.get("two digits")), ("3.2", "3", "10.3"))
    check("...the name where it is all there is, and the version where the name says none",
          (said.get("the name alone"), said.get("the platform alone"), said.get("a name with no version"),
           said.get("a name that is no string")), ("3.1", "4.2", "6.1", "5"))
    check("...and zero, older than any, where nothing names one", (said.get("neither"), said.get("no Info.plist")), ("0", "0"))

    readers = sorted({str(p.relative_to(ROOT)) for top in ("core/src", "core/include", "core/host", "ios32")
                      for p in (ROOT / top).rglob("*") if p.suffix in (".mm", ".m", ".h", ".cpp", ".swift")
                      and "/m32run/" not in str(p)
                      and re.search(r'"DTSDKName"|"DTPlatformVersion"', p.read_text(errors="replace"))})
    check("nothing else reads either key", readers, ["core/src/bridge/objc_bridge/guest_facts_strings.mm"])
    check("...and there each once", (src.count('"DTSDKName"'), src.count('"DTPlatformVersion"')), (1, 1))


@tier("anywhere")
def check_an_older_sdks_guest_is_told_a_single_digit_system() -> None:
    """A guest built against an SDK before iOS 10 is told 9.3.5.

    A guest that reads the major as the first character of -systemVersion
    took "27.0" for iOS 2, made no iPod player, and in its first frame after
    the intro film used the null one.
    """
    print("\nan older SDK's guest is told a single-digit system")
    src = read_source("core/src/bridge/objc_bridge.mm")
    fn = src[src.index("const char* ObjCBridge::eraSystemVersion() {"):]
    fn = fn[:fn.index("\n}\n")]
    check("an SDK below 10, or none, is 9.3.5",
          'if (linkedSdkOf(bundle.infoDictionary) < 10.0) era_version_ = "9.3.5";' in fn, True)
    over = src[src.index("const char* systemVersionOverride() {"):]
    over = over[:over.index("\n}\n")]
    check("...after IOS32_OSVERSION and a per-app setting, and for both UIDevice and NSProcessInfo",
          ("if (ObjCBridge* b = ObjCBridge::live()) return b->eraSystemVersion();" in over,
           over.index("g_system_version_override") < over.index("eraSystemVersion"),
           src.count("ios32::systemVersionOverride();") >= 2),
          (True, True, True))


@tier("mac")
def check_the_system_name_and_a_fonts_leading_are_told_by_the_era() -> None:
    """-[UIDevice systemName] is "iPhone OS" beside a version before 10; a font's leading and line height go by the link SDK.

    An iPhone 5 of iOS 9.0.2 answers "iPhone OS" (tools/devprobe,
    fw.device.UIDevice), the name every system before iOS 10 gave itself;
    the host says "iOS", and a guest told 9.3.5 was told the two of
    different systems. And it answers -[UIFont leading] and -lineHeight by the
    SDK the app was linked against, in three tiers (fw.fonts.metrics.*, the
    same app linked against 3.1, 6.1, 7.1 and 9.0): before 7, both the era's
    line height, each part of the font's height rounded up on its own --
    Helvetica at 12 points 15, Hiragino at 12 19; at 7.1 -lineHeight Core
    Text's and -leading the same, 13.8 for Helvetica at 12; at 9.0 -leading
    the font's own line gap, 0 for Helvetica. The bridge answered every guest
    the middle tier's -leading and the host's -lineHeight. The rules are pure,
    so they are cut out of the bridge and run here on the device's own
    ascenders, descenders and gaps, and the two arms are read for where they
    ask them.
    """
    print("\nthe system name and a font's leading are told by the era")
    src = read_source("core/src/bridge/objc_bridge.mm")
    header = read_source("core/include/ios32/objc_bridge.h")
    at = src.index("bool systemNameIsTheEras(const char* told_version) {")
    name = src[at:src.index("\n}\n", at) + 3]
    at = src.index("FontLineAnswer fontLineAnswerFor(double linked_sdk) {")
    tiers = src[at:src.index("\n}\n", at) + 3]
    at = src.index("static double wholePointsUp(double v) {")
    era = src[at:src.index("return todays;\n}\n", at) + 17]
    era = header[header.index("struct EraFont {"):header.index("double eraFontLineHeight(const EraFont& font);")] + era
    at = header.index("enum class FontLineAnswer {")
    kinds = header[at:header.index("\n", at) + 1]
    # Each row: the font, its ascender, descender and gap as iOS 9 linked
    # against 9.0 answers them -- today's faces -- and the line height the
    # same device answers an app linked against 3.1.
    program = ("#include <algorithm>\n#include <cmath>\n#include <cstdio>\n#include <cstdlib>\n#include <cstring>\n#include <string>\n"
               + kinds + name + tiers + era + r"""
struct Row { const char* font; double ascender, descender, gap, era; };
static const Row kRows[] = {
    {"Helvetica:12", 11.040234565734863, -2.759765625, 0, 15},
    {"ArialMT:12", 10.86328125, -2.54296875, 0.392578125, 15},
    {"ArialMT:17", 15.3896484375, -3.6025390625, 0.55615234375, 21},
    {"HelveticaNeue:12", 11.423999786376953, -2.555999994277954, 0.335999995470047, 16},
    {"HelveticaNeue-Bold:17", 16.575000762939453, -3.689000129699707, 0.4930000305175781, 22},
    {"Georgia:17", 15.5888671875, -3.72705078125, 0, 20},
    {"HiraKakuProN-W3:12", 10.5600004196167, -1.440000057220459, 6, 19},
    {"HiraKakuProN-W3:12 on the Mac", 10.5600004196167, -1.440000057220459, 6.00001, 19},
    {"HiraMinProN-W3:17", 14.960000991821289, -2.0400002002716064, 8.5, 27},
    {"TimesNewRomanPSMT:17", 15.14892578125, -3.67724609375, 0.72216796875, 21},
    {"Verdana:12", 12.064453125, -2.51953125, 0, 16},
    {"Zapfino:17", 31.875, -25.542499542236328, 0, 58},
    {"MarkerFelt-Thin:12", 10.416000366210938, -2.615999937057495, 0, 14},
    {"AmericanTypewriter:17", 15.368000984191895, -4.25, 0, 21},
    {".SFUI-Regular:12", 11.42578125, -2.89453125, 0, 15},
    {"Helvetica:17", 15.640332221984863, -3.90966796875, 0, 21},
    {"Courier:12", 9.046875, -2.953125, 0, 14},
    {"Courier-Bold:17", 12.8164, -4.1836, 0, 21},
    {".SFUI-Regular:17", 16.1865234375, -4.1005859375, 0, 21},
    {".SFUI-Semibold:20", 19.043, -4.82422, 0, 24},
};
int main() {
    const char* told[] = {"9.3.5", "4.3", "3.1.3", "10.3", "27.2", ""};
    for (const char* t : told) printf("name %s %d\n", t, systemNameIsTheEras(t) ? 1 : 0);
    printf("name null %d\n", systemNameIsTheEras(nullptr) ? 1 : 0);
    for (const char* f : {"Helvetica", ".SFUI-Regular"}) {
        printf("texts %s", f);
        for (int size = 8; size <= 40; size++) printf(" %g", eraTextLine(eraFont(f, size, {1, 1, 1})));
        printf("\nheld %s", f);
        for (int h : {0, 10, 19, 20, 21, 39, 40, 42, 59, 60, 63, 79, 80, 84, 1000})
            printf(" %d", eraLinesWithin(eraFont(f, 17, {1, 1, 1}), h));
        printf("\n");
    }
    const double sdk[] = {0, 2.2, 3.1, 4.3, 6.1, 7.0, 7.1, 8.4, 9.0, 10.3};
    for (double v : sdk) printf("tier %g %d\n", v, static_cast<int>(fontLineAnswerFor(v)));
    for (const Row& r : kRows)
    {
        const std::string all = r.font, name = all.substr(0, all.find(':'));
        const EraFont then = eraFont(name.c_str(), atof(all.c_str() + name.size() + 1), {r.ascender, r.descender, r.gap});
        printf("era %s %g %g\n", r.font, eraFontLineHeight(then), r.era);
        if (r.gap == 0) printf("parts %s %.3f/%.3f\n", r.font, then.ascender, then.descender);
    }
    return 0;
}
""")
    with tempfile.TemporaryDirectory() as tmp:
        source = Path(tmp) / "rules.cpp"
        source.write_text(program)
        exe = Path(tmp) / "rules"
        built = subprocess.run(["xcrun", "clang++", "-std=c++17", "-o", str(exe), str(source)],
                               capture_output=True, text=True)
        ran = subprocess.run([str(exe)], capture_output=True, text=True) \
            if built.returncode == 0 else None
    lines = ran.stdout.splitlines() if ran else []
    said = dict(l.rsplit(" ", 1) for l in lines if l.startswith(("name ", "tier ")))
    era = {l[4:].rsplit(" ", 2)[0]: tuple(l.rsplit(" ", 2)[1:]) for l in lines if l.startswith("era ")}
    check("the rules build", built.stderr.strip()[-2000:], "")
    check("\"iPhone OS\" beside 9.3.5, 4.3 or 3.1.3; the host's name beside 10 and later, "
          "an empty version or none",
          [said.get(f"name {t}") for t in ("9.3.5", "4.3", "3.1.3", "10.3", "27.2", "", "null")],
          ["1", "1", "1", "0", "0", "0", "0"])
    # 0 the era's, 1 the leading the line height, 2 the host's: the device has
    # 3.1 and 6.1 in the first, 7.1 in the second and 9.0 in the third.
    check("the era's line height for a guest linked before 7.0, or naming no SDK; -leading the "
          "line height from 7.0; the host's from 9.0",
          [said.get(f"tier {v}") for v in ("0", "2.2", "3.1", "4.3", "6.1", "7", "7.1", "8.4", "9",
                                            "10.3")],
          ["0", "0", "0", "0", "0", "1", "1", "1", "2", "2"])
    check("the era's line height is the device's for 3.1, from the font's name, its size and today's "
          "ascender, descender and gap",
          (len(era), [f for f, (got, want) in era.items() if got != want]), (20, []))
    lines_of = "11 12 13 14 15 16 18 19 20 21 22 23 24 26 27 28 29 30 31 33 34 35 36 37 38 39 41 42 43 44 45 46 47"
    held = "1 1 1 1 1 2 2 2 3 3 3 3 4 4 47"
    check("a line of a text is as high as the device's, of Helvetica and of the system's font at every size from 8 to "
          "40, and as many are within a height",
          [l for l in lines if l.startswith(("texts ", "held "))],
          [f"{k} {f} {v}" for f in ("Helvetica", ".SFUI-Regular") for k, v in (("texts", lines_of), ("held", held))])
    parts = dict(l[6:].rsplit(" ", 1) for l in lines if l.startswith("parts "))
    check("...and so are the ascender and descender, of Helvetica, Courier and the system's font its own",
          [parts.get(f) for f in ("Helvetica:12", "Helvetica:17", "Courier:12", "Courier-Bold:17", ".SFUI-Regular:12",
                                  ".SFUI-Semibold:20", "Verdana:12")],
          ["11.240/-2.760", "16.090/-3.910", "9.990/-3.604", "14.153/-5.105", "11.240/-2.760", "18.400/-4.600",
           "12.064/-2.520"])
    arm = src[src.index("// -[UIFont leading], which meant the line height"):]
    arm = arm[:arm.index("result.handled = true;")]
    check("one arm answers -leading and -lineHeight of a font by the guest's link SDK: the era's "
          "for both and its ascender and descender, the line height for -leading, or the host's",
          (all(f'strcmp(sel_name, "{s}") == 0' in arm for s in ("leading", "lineHeight", "ascender", "descender")),
           "fontLineAnswerFor(guestLinkedSdkTold())" in arm,
           "answer = sel_name[0] == 'a' ? era.ascender : sel_name[0] == 'd' ? era.descender : eraFontLineHeight(era);" in arm,
           "} else if (told == FontLineAnswer::kLeadingIsTheLineHeight && leading) {" in arm,
           'objc_getClass("UIFont")' in arm),
          (True, True, True, True, True))
    arm = src[src.index('strcmp(sel_name, "systemName") == 0 &&'):]
    arm = arm[:arm.index("result.handled = true;")]
    check("...and the system name's asks the version the guest is told, and answers "
          "\"iPhone OS\"",
          ("systemNameIsTheEras(systemVersionOverride()) &&" in arm,
           'handleFor((void*)@"iPhone OS")' in arm,
           'objc_getClass("UIDevice")' in arm),
          (True, True, True))


@tier("mac")
def check_a_screens_native_bounds_are_the_told_screens_pixels() -> None:
    """-[UIScreen nativeBounds] is the screen the guest is told, in pixels and upright.

    An iPhone 5 of iOS 9 answers 0,0 640x1136 (tools/devprobe,
    fw.device.UIScreen); the bridge told the guest a 320x568 screen at 2 and
    let this one through to the host, 1206x2622 in the simulator. It is
    answered beside -bounds now, from the same spec: the shorter side across
    whichever way the screen is turned. The lines that make it are cut out of
    the bridge and run on the specs a guest is given.
    """
    print("\na screen's native bounds are the told screen's pixels")
    src = read_source("core/src/bridge/objc_bridge.mm")
    check("-nativeBounds carries the screen geometry bit, as -bounds does",
          'if (is("bounds") || is("applicationFrame") || is("nativeBounds"))\n'
          '            c.flags |= CachedSel::kScreenGeometry;' in src, True)
    at = src.index('if (strcmp(sel_name, "nativeBounds") == 0) {')
    lines = src[at:src.index("\n                }\n", at) + len("\n                }\n")]
    program = r"""#include <algorithm>
#include <cstdio>
#include <cstdlib>
#include <cstring>
static void answer(const char* spec, unsigned w, unsigned h) {
    const char* sel_name = "nativeBounds";
    float r[4] = {0.0f, 0.0f, static_cast<float>(w), static_cast<float>(h)};
""" + lines + r"""
    printf("%s %g,%g %gx%g\n", spec, r[0], r[1], r[2], r[3]);
}
int main() {
    answer("320x568@2", 320, 568);
    answer("568x320@2", 568, 320);
    answer("320x480", 320, 480);
    answer("1024x768@2", 1024, 768);
    return 0;
}
"""
    with tempfile.TemporaryDirectory() as tmp:
        source = Path(tmp) / "native.cpp"
        source.write_text(program)
        exe = Path(tmp) / "native"
        built = subprocess.run(["xcrun", "clang++", "-std=c++17", "-o", str(exe), str(source)],
                               capture_output=True, text=True)
        ran = subprocess.run([str(exe)], capture_output=True, text=True) \
            if built.returncode == 0 else None
    check("the lines build", built.stderr.strip()[-2000:], "")
    check("an iPhone 5's screen is 640x1136 upright or turned, a 320x480 one told no scale "
          "is at the 2 -scale answers, and an iPad on its side is 1536x2048",
          ran.stdout.splitlines() if ran else None,
          ["320x568@2 0,0 640x1136", "568x320@2 0,0 640x1136", "320x480 0,0 640x960",
           "1024x768@2 0,0 1536x2048"])


@tier("anywhere")
def check_a_guest_instance_is_a_token_too() -> None:
    """A guest Objective-C instance passes where a CF token is wanted.

    tokenFor refuses a mapped guest address (a guest's SecKeyGetBlockSize), but
    a word whose first word is a class_t this side knows is an object, and a
    CFStringRef may be any NSString: Swift 2's runtime hands its own
    _NSContiguousString to CFStringGetLength.
    """
    print("\na guest instance is a token too")
    src = read_source("core/src/bridge/objc_bridge.mm")
    fn = src[src.index("void* ObjCBridge::tokenFor(uint32_t token, bool* an_object) const {"):]
    fn = fn[:fn.index("\n}\n")]
    tail = fn[fn.index('"a synthesised class");'):]
    check("only an address whose first word is a known guest class, through objectFor",
          ("const uint32_t isa = memory_.read<uint32_t>(token);" in tail,
           "if (isa && guest_classes_.count(isa)) {" in tail,
           "void* o = objectFor(token);" in tail,
           tail.rstrip().endswith("return nullptr;")),
          (True, True, True, True))
    # ReactiveCocoa CFReleases its copied blocks; a block's isa is a guest class
    # cell, and the resolved word took libobjc down.
    check("...never a guest block, and only what resolves to something messageable",
          ("!isGuestBlockLiteral(token)) {" in tail, "if (o && messageable(o)) {" in tail),
          (True, True))


@tier("anywhere")
def check_a_consumed_receiver_is_not_read() -> None:
    """An init's consumed receiver is looked up by address, never read.

    -[NSManagedObject initWithContext:] answered another object and released
    its receiver; noteOwnedResult read the freed receiver's first word as an
    isa and took the launcher down in class_isMetaClass.
    """
    print("\na consumed receiver is not read")
    src = read_source("core/src/bridge/objc_bridge.mm")
    fn = src[src.index("void ObjCBridge::noteOwnedResult("):]
    fn = fn[:fn.index("\n}\n")]
    tail = fn[fn.index("if (result == receiver) return;"):]
    check("the init path keeps the receiver to its address",
          ("hostObject(receiver)" not in tail,
           "const void* consumed = objectFor(receiver);" in tail,
           "if (id made = hostObject(result)) guestTookReference(made);" in tail),
          (True, True, True))


@tier("anywhere")
def check_late_callbacks_find_nothing_freed() -> None:
    """Callbacks that outlive what they were about.

    A guest run loop observer is still on the main run loop after its session,
    and the next launch's boot turns that loop: such an observer asked for a
    handle of the finished session and took the launcher down. And the
    rotation retries run for a second after a controller is first shown: when
    a guest dismissed one inside it, the next retry messaged the freed
    controller.
    """
    print("\nlate callbacks")
    src = read_source("core/src/bridge/objc_bridge.mm")
    obs = src[src.index('if (sym == "_CFRunLoopObserverCreateWithHandler") {'):]
    obs = obs[:obs.index("\n    }\n")]
    check("a guest observer says nothing once the session is over",
          obs.index("if (self->shut_down_ || self->died_) return;")
          < obs.index("self->callGuestPointer(invoke,"), True)
    turn = src[src.index("void ObjCBridge::tellControllerWhichWayUp(void* receiver, bool came_again) {"):]
    turn = turn[:turn.index("\n}\n")]
    check("...and the rotation retries hold their controller weakly",
          ("objc_storeWeak(slot, vc);" in turn,
           "id vc = objc_loadWeak(weak.get());" in turn,
           "if (!vc) return;" in turn),
          (True, True, True))
    name = src[src.index("void ObjCBridge::nameHandleWord(uint32_t h, void* obj) {"):]
    name = name[:name.index("\n}\n")]
    check("...and a handle is named only in a live session of a Swift guest, a root metaclass as itself",
          ("if (swift_present_ && !shut_down_ && !died_ && isHandle(h) &&" in name,
           "!cls ? 0u : cls == obj ? h : handleFor(const_cast<void*>(cls));" in name),
          (True, True))
    rt = src[src.index("static bool isRuntimeMadeClass(const void* cls) {"):]
    rt = rt[:rt.index("\n}\n")]
    # A dictionary value: an instance of a class the runtime made after the
    # class list was read (a heap address no image owns), so it was given a
    # handle whose word reads as no class rather than a shell. Outside the
    # guest's window only: see check_an_isa_the_guest_wrote_reclasses_its_instance.
    check("...and a class the runtime made is known by its isa chain, read without a send",
          ("const void* again = root && readIsa(root, &word) ? classInIsa(word) : nullptr;" in rt,
           "again == root && meta != cls && isRegisteredClass(root) &&" in rt,
           "isRegisteredClass(cls, true);" in rt,
           "return isRegisteredClass(cls) || (runtime_made && isRuntimeMadeClass(cls)) ? cls : nullptr;"
           in src,
           "return isRegisteredClass(cls) || (mayBeRuntimeMade(obj) && isRuntimeMadeClass(cls));"
           in src),
          (True, True, True, True, True))
    check("...whether the table answers or the guest hands the handle back as itself",
          (src.count("nameHandleWord(had, obj);"),
           src.count("nameHandleWord(static_cast<uint32_t>(v), objectFor(static_cast<uint32_t>(v)));")),
          (1, 1))


_ISA_PROBE = r"""
#include "ios32/isa_class.h"
#import <Foundation/Foundation.h>
#include <dlfcn.h>
#include <cstdio>
#include <cstring>

static const char* verdict(id o, uintptr_t mask) {
    uintptr_t raw = 0;
    const void* at = o;
    std::memcpy(&raw, at, sizeof raw);
    return (raw & mask) == reinterpret_cast<uintptr_t>(object_getClass(o))
               ? "ok" : "wrong";
}

int main() {
    const ios32::IsaClassMask found = ios32::findIsaClassMask();
    // The runtime's own, kept for debuggers and in no header: what the bridge
    // read before it read the layout off an object, read here to compare.
    const auto* kept = static_cast<const uintptr_t*>(dlsym(RTLD_DEFAULT, "objc_debug_isa_class_mask"));
    const uintptr_t runtime = kept ? *kept : 0;
    printf("mask %#lx %s\n", (unsigned long)found.mask, found.how);
    printf("runtime %#lx\n", (unsigned long)runtime);
    NSObject* fresh = [NSObject new];
    NSObject* held = [NSObject new];
    for (int i = 0; i < 300; ++i) [held retain];
    NSObject* tied = [NSObject new];
    static char key;
    objc_setAssociatedObject(tied, &key, fresh, OBJC_ASSOCIATION_RETAIN);
    NSString* string = [[NSString alloc]
        initWithFormat:@"%@ %d", @"far too long to be a tagged pointer", 12345];
    CFMutableArrayRef cf = CFArrayCreateMutable(nullptr, 0, &kCFTypeArrayCallBacks);
    struct { const char* name; id obj; } all[] = {
        {"fresh", fresh}, {"retained", held}, {"associated", tied},
        {"array", [NSMutableArray new]}, {"string", string}, {"cfarray", (id)cf},
    };
    for (auto& e : all) {
        printf("%s found %s runtime %s arm64e %s\n", e.name,
               verdict(e.obj, found.mask), runtime ? verdict(e.obj, runtime) : "none",
               verdict(e.obj, 0x007ffffffffffff8ull));
    }
    return 0;
}
"""


@tier("mac")
def check_an_isa_is_read_on_every_layout() -> None:
    """The class in an isa word, on the layouts objc4 has.

    The bridge reads an object's isa itself -- object_getClass authenticates a
    signed isa and traps on a forged one; messageable() says more -- and it
    took the class out with the arm64e mask, written in at five sites. That is
    the only layout a simulator or a phone from the A12 on ever shows. An iPad
    Pro (A9X) on iOS 16 packs its isa the older arm64 way, with a constant in
    bits 36-41 and the retain count above it; under the arm64e mask that names
    no class, so every object was refused and no app started there, on any
    build. The tester's logs end at the same send in every run of every app
    across three builds: "has no class this side can vouch for, sending init",
    to the game's own [NSAutoreleasePool alloc].

    Neither a simulator nor this Mac's arm64 can show that layout. x86_64 can:
    it is a third packing, and under Rosetta the arm64e mask is wrong there in
    the same way and for the same reason. So the layout is read off a fresh
    object -- its isa beside what object_getClass says of it -- and this reads
    real objects with what that finds, natively and under Rosetta: fresh,
    retained past what the isa can count, with an associated object, and a
    Foundation and a CoreFoundation collection and string. The runtime's own
    mask for debuggers, objc_debug_isa_class_mask, which is in no header and
    which the bridge read before, is read beside it here and must name the
    same classes; and the old constant, to show that the x86_64 half can see
    the fault at all.
    """
    print("\nan isa is read on every layout")
    src = read_source("core/src/bridge/objc_bridge.mm")
    check("no mask is written into the bridge", "0x007ffffffffffff8" in src, False)
    check("...every isa it reads goes through the one mask it found",
          src.count("classInIsa(isa)"), 6)
    ctor = src[src.index("ObjCBridge::ObjCBridge(GuestMemory& memory, const Loader& loader)"):]
    ctor = ctor[:ctor.index("\n}\n")]
    check("...asked as a session starts, so the log names it before it is used",
          "isaClassMask();" in ctor, True)
    rosetta = subprocess.run(["arch", "-x86_64", "/usr/bin/true"],
                             capture_output=True).returncode == 0
    check("Rosetta is here, so a layout that is not arm64e can be read", rosetta, True)
    with tempfile.TemporaryDirectory() as tmp:
        probe = Path(tmp) / "isa.mm"
        probe.write_text(_ISA_PROBE)
        for arch in ("arm64", "x86_64") if rosetta else ("arm64",):
            exe = Path(tmp) / f"isa-{arch}"
            built = subprocess.run(
                ["xcrun", "clang++", "-std=c++17", "-fno-objc-arc", "-arch", arch,
                 f"-I{ROOT / 'core/include'}", "-framework", "Foundation",
                 "-o", str(exe), str(probe)], capture_output=True, text=True)
            if built.returncode != 0:
                check(f"the {arch} probe builds", built.stderr.strip(), "")
                continue
            out = subprocess.run([str(exe)], capture_output=True, text=True).stdout
            rows = re.findall(r"^(\w+) found (\w+) runtime (\w+) arm64e (\w+)$", out, re.M)
            check(f"{arch}: six objects are read", len(rows), 6)
            check(f"{arch}: the mask is read off an object",
                  re.search(r"^mask \S+ read off an object$", out, re.M) is not None, True)
            check(f"{arch}: ...and it names every one's class",
                  [r[0] for r in rows if r[1] != "ok"], [])
            check(f"{arch}: ...as the runtime's own mask for debuggers does",
                  [r[0] for r in rows if r[2] != "ok"], [])
            if arch == "x86_64":
                check("x86_64: the arm64e mask names none of them, as on the A9X",
                      [r[0] for r in rows if r[3] == "ok"], [])


_CLASS_LIST_DRIVER = r"""// Written by tests/checks/objc_objects.py,
// check_the_class_list_is_read_without_the_sets_lock: the bridge's rule for
// what a registered class is, cut from lifecycle_native_classes.mm, with a
// class list that asks the same question while it is being read.
#import <Foundation/Foundation.h>
#include <mach/mach.h>
#include <mach-o/dyld.h>
#include <malloc/malloc.h>
#include <objc/runtime.h>
#include <atomic>
#include <mutex>
#include <unordered_set>
#include <vector>
#include "ios32/isa_class.h"

static const void* classInIsa(uintptr_t isa) {
    static const ios32::IsaClassMask found = ios32::findIsaClassMask();
    return reinterpret_cast<const void*>(isa & found.mask);
}
static Class classRegisteredAs(const char* name) { return objc_getClass(name); }
static std::atomic<uint64_t> g_class_asks{0}, g_class_rebuilds{0};
static Class* listed(unsigned* count);
#define objc_copyClassList listed
//@@CUT@@
#undef objc_copyClassList

static Class made(const char* name) {
    Class c = objc_allocateClassPair([NSObject class], name, 0);
    objc_registerClassPair(c);
    return c;
}
static int g_lists = 0;
static bool g_inside = false, g_noted = false;
static Class g_other = nil, g_guests = nil;
// The runtime's list, whose reading realises a class of Swift's: what runs
// then asks about another class, and one of the guest's is noted.
static Class* listed(unsigned* count) {
    Class* const all = objc_copyClassList(count);
    if (++g_lists == 1) {
        g_inside = isRegisteredClass((const void*)g_other);
        g_noted = isRegisteredClass((const void*)g_guests, true);
    }
    return all;
}
int main() {
    @autoreleasepool {
        alarm(20);
        isRegisteredClass((const void*)[NSObject class]);
        Class one = made("Ios32ListedOne");
        g_other = made("Ios32ListedOther");
        g_guests = made("Ios32ListedGuests");
        const bool it = isRegisteredClass((const void*)one);
        printf("asked while the list is read: %d %d %d\n", it, g_inside, g_noted);
        const int before = g_lists;
        const bool kept = isRegisteredClass((const void*)one) && isRegisteredClass((const void*)g_other) &&
                          isRegisteredClass((const void*)g_guests) &&
                          isRegisteredClass((const void*)object_getClass(g_other));
        printf("...and known from then on: %d, %d lists more\n", kept, g_lists - before);
        int nothing[8] = {};
        printf("an object, a number and plain memory: %d %d %d\n",
               isRegisteredClass((const void*)[NSMutableArray array]), isRegisteredClass((const void*)0x7051000),
               isRegisteredClass(nothing));
    }
}
"""


@tier("mac")
def check_the_class_list_is_read_without_the_sets_lock() -> None:
    """What a class is, asked while the runtime's list is being read, does not wait for itself.

    The bridge remembers which addresses are classes, under a lock, and reads
    the runtime's whole list for one it has not met. Reading it realises
    every class of the process, and a class of UIKit's written in Swift is
    initialised as it is realised. +initialize is inherited: an app with a
    category on UIView that has one was called there, in the middle of the
    list, and the bridge asked about the class that call was for. The lock
    was this thread's own, and the app stayed on its launch picture for good.
    """
    print("\nthe class list is read without the set's lock")
    src = read_source("core/src/bridge/objc_bridge/lifecycle_native_classes.mm")
    cut = src[src.index("static Class classAnImageBrought("):]
    cut = cut[:cut.index("\n}\n", cut.index("static bool isRegisteredClass(")) + 3]
    with tempfile.TemporaryDirectory() as tmp:
        probe = Path(tmp) / "list.mm"
        probe.write_text(_CLASS_LIST_DRIVER.replace("//@@CUT@@", cut))
        exe = Path(tmp) / "list"
        built = subprocess.run(["xcrun", "clang++", "-std=c++17", "-fno-objc-arc", f"-I{ROOT / 'core/include'}",
                                "-framework", "Foundation", "-o", str(exe), str(probe)], capture_output=True, text=True)
        check("the rule builds by itself", built.stderr.strip()[-1500:] if built.returncode else "", "")
        if built.returncode:
            return
        ran = subprocess.run([str(exe)], capture_output=True, text=True, timeout=60)
    said = dict(line.split(": ", 1) for line in ran.stdout.splitlines() if ": " in line)
    check("a class is told, and another asked about and one noted while the list is read",
          (ran.returncode, said.get("asked while the list is read")), (0, "1 1 1"))
    check("...all three known from then on, with their metaclasses", said.get("...and known from then on"),
          "1, 0 lists more")
    check("...and what is no class is none", said.get("an object, a number and plain memory"), "0 0 0")


@tier("mac")
def check_the_runtimes_classes_are_found_without_their_names() -> None:
    """The classes the bridge tells blocks, CoreFoundation objects and literals by, found without their names.

    The bridge told a block on the heap from one in a frame, a block from a button passed where a
    block was declared, a plain CoreFoundation object (a colour space, a data provider) from any
    other, and gave a guest's constant strings their class, by classes it looked up by name --
    __NSMallocBlock__, __NSStackBlock__, __NSGlobalBlock__, NSBlock, __NSCFType,
    __NSCFConstantString -- and by two data symbols no header declares, _NSConcreteMallocBlock
    and __CFConstantStringClassReference. Each is now read off an object the SDK says how to make
    (core/include/ios32/runtime_classes.h): a block, a copy of one made with Block_copy, a colour
    space, a CFSTR of the bridge's own. **m32run --runtime-classes** asks each of those beside the
    class of the old name, and each has to be that very class: a different one would keep a heap
    block the guest only borrowed, let a button through as a block, or give a constant string an
    isa CoreFoundation does not take for one.

    __NSStackBlock, the class a .NET runtime asks for by name to build a literal of its own, is
    still asked for by its name: no published object has it as its class or above it any longer
    (__NSStackBlock__ is directly below NSBlock today), so nothing else finds it.
    """
    print("\nthe runtime's classes are found without their names")
    r = subprocess.run([str(M32RUN), "--runtime-classes"], capture_output=True, text=True,
                       timeout=30)
    check("m32run --runtime-classes answers", r.returncode, 0)
    rows = {line.split("\t")[0]: line.split("\t")[1:] for line in r.stdout.splitlines()
            if line.count("\t") == 2}
    want = {
        "a block in a frame": "__NSStackBlock__",
        "a block on the heap": "__NSMallocBlock__",
        "a block that captures nothing": "__NSGlobalBlock__",
        "the class every block descends from": "NSBlock",
        "an object of a plain CoreFoundation type": "__NSCFType",
        "a compiled-in string literal": "__NSCFConstantString",
        "a literal's isa": "__CFConstantStringClassReference",
    }
    check("each is the class of the name it used to be asked by",
          {label: rows.get(label) for label in want},
          {label: [name, "the same"] for label, name in want.items()})
    src = read_source("core/src/bridge/objc_bridge.mm")
    # Held by its text because a name asked of the runtime is what this
    # replaces, and behaviour cannot show which way a class was found.
    check("...and the bridge asks the runtime for none of them by name",
          [n for n in ('objc_getClass("__NSMallocBlock__")', 'objc_getClass("__NSStackBlock__")',
                       'objc_getClass("__NSGlobalBlock__")', 'objc_getClass("NSBlock")',
                       'objc_getClass("__NSCFType")', 'objc_getClass("__NSCFConstantString")',
                       "_NSConcreteMallocBlock[", '"__CFConstantStringClassReference")')
           if n in src],
          [])


@tier("anywhere")
def check_call_stack_slice() -> None:
    """A callback's stack is the stack the app had, and the app had the main one.

    The outermost slice is where application:didFinishLaunchingWithOptions:
    runs, and on the device of the day that is the main thread with a megabyte
    under it. The constant was 512 KB -- iOS's *secondary* thread size, which
    is the wrong stack to have copied -- and an app that used between half a
    megabyte and a megabyte at launch ran then and died here: one did a hundred
    and twenty-nine kilobytes below kCallStackBase, out of slice zero.

    Two facts, and neither is the constant restated. The first is the floor and
    why it is where it is. The second is what a future increase would break
    silently: twenty slices have to fit between kCallStackBase and the guest
    heap, and nothing else in the build says so -- kCallStackSize is a
    multiplication with no bound on it.
    """
    print("\nthe callback stack")
    src = read_source("core/include/ios32/objc_bridge.h")

    # The constants refer to each other now -- the region is placed against the
    # main stack rather than at an address of its own -- so they are read in
    # dependency order and evaluated against the ones already read.
    env: dict[str, int] = {}

    def const(name: str) -> int:
        m = re.search(rf"constexpr uint32_t {name} = ([^;]+);", src)
        if not m:
            raise SystemExit(f"{name} is not in objc_bridge.h any more")
        # The `u` suffix goes from the numbers and from nothing else: these
        # expressions name other constants now, and stripping every `u` turned
        # kGuestStackTop into kGestStackTop.
        expr = re.sub(r"(\d)u\b", r"\1", m.group(1)).strip()
        env[name] = int(eval(expr, dict(env)))
        return env[name]

    const("kGuestStackTop")
    const("kGuestStackSize")
    slice_ = const("kCallStackSlice")
    depth = const("kCallStackDepth")
    const("kCallStackSize")
    base = const("kCallStackBase")
    top = const("kCallStackTop")
    heap = const("kGuestHeapBase")
    # What iOS gives the main thread, which is the stack the outermost slice
    # stands in for.
    check("a callback slice is at least the main thread's stack",
          slice_ >= (1 << 20), True)
    check("...and every slice fits below the guest heap",
          base + slice_ * depth <= heap, True)
    # The region's top is the one bound a collector is told, from any slice
    # and from the main stack under them; see the checks after these, and
    # kCallStackTop, and the pthread_get_stackaddr_np shim.
    check("...and the region's top is where its slices end",
          top, base + slice_ * depth)
    # The other direction, so that "it fits" is not passing because the depth
    # went to one: a callback that enters the guest from inside a callback
    # needs a slice of its own, and twenty is what the deepest measured chain
    # wanted.
    check("...and there are enough slices to nest in", depth >= 16, True)
    # And what is over them. The main context runs main() and the static
    # initialisers on the main stack and everything after UIApplicationMain in
    # a slice, and a collector that asked where its main thread's stack ends
    # from the first keeps the answer for the second. So the main stack
    # begins exactly where the slices end -- one run of mapped memory with one
    # top above every sp the main context can have. An il2cpp collector that
    # asked from the main stack and was told that stack's own top never scanned
    # its main thread's callback frames from then on: every collection's range
    # for it was a slice's sp and that top, low above high. And it is over them
    # rather than under, because main()'s frames are over every callback's on a
    # device, and one runtime scans from a callback's sp up to a local in
    # main().
    check("the main stack begins where the callback slices end",
          env["kGuestStackTop"] - env["kGuestStackSize"], top)
    check("...and is the megabyte a device's main thread has",
          env["kGuestStackSize"], 1 << 20)
    headroom = const("kGuestStackHeadroom")
    check("...with it and its headroom below the guest heap",
          env["kGuestStackTop"] + headroom <= heap, True)
    check("...and the shim answers that run, from either half of it",
          "    *lo = kCallStackBase;\n    *top = kGuestStackTop;\n" in
          read_source("core/src/bridge/objc_bridge.mm")
          and "const uint32_t size = top - low;" in read_source("core/src/bridge/objc_bridge.mm")
          and "static_assert(kGuestStackTop - kGuestStackSize == kCallStackTop," in src,
          True)


@tier("anywhere")
def check_the_outermost_slice_is_at_the_top() -> None:
    """The slices count down, so a conservative collector scans live frames only.

    A collector asks where its stack begins, is told once, and thereafter reads
    every word between whatever sp it is standing on and that bound. The bound
    has to be above every sp any slice can hold, so it is the top of the
    region. Which end slice zero sits at therefore decides what the scan costs:
    at the bottom, a collection in the outermost call reads the whole region,
    all but one slice of it pages no call has ever written.

    Measured, that was 83% of every guest instruction a Mono guest ran, inside
    Boehm's GC_mark_from, scanning twenty megabytes about three times a second
    to find that 0.18% of the words even looked like pointers. Counting the
    slices down from the top costs nothing and makes the span from the
    outermost frame to the bound a few hundred bytes.

    So: slice zero ends at the top of the region, and each deeper one is a
    slice lower. Checked against the header's own expression rather than
    restated, because the arithmetic is the whole of the claim.
    """
    print("\nwhich end the callback slices are counted from")
    src = read_source("core/include/ios32/objc_bridge.h")
    m = re.search(r"inline constexpr uint32_t callSlotTop\(uint32_t slot\) \{\s*"
                  r"return ([^;]+);", src)
    check("objc_bridge.h still has callSlotTop", bool(m), True)
    if not m:
        return

    # Read in dependency order: the region is placed against the main stack, so
    # its constants name each other. The `u` suffix goes from the numbers and
    # from nothing else -- stripping every `u` turns kGuestStackTop into
    # kGestStackTop.
    env: dict[str, int] = {}

    def const(name: str) -> int:
        c = re.search(rf"constexpr uint32_t {name} = ([^;]+);", src)
        if not c:
            return 0
        env[name] = int(eval(re.sub(r"(\d)u\b", r"\1", c.group(1)).strip(),
                             dict(env)))
        return env[name]

    for name in ("kGuestStackTop", "kGuestStackSize", "kCallStackSlice",
                 "kCallStackDepth", "kCallStackSize", "kCallStackBase",
                 "kCallStackTop"):
        const(name)
    top = lambda slot: int(eval(m.group(1), dict(env, slot=slot)))  # noqa: E731
    region_top = env["kCallStackTop"]

    check("the outermost slice ends at the top of the region",
          top(0), region_top)
    check("...so the collector's bound is one slice above its sp, not twenty",
          region_top - (top(0) - env["kCallStackSlice"]), env["kCallStackSlice"])
    check("...and each nested call is a slice lower",
          top(3), region_top - 3 * env["kCallStackSlice"])
    check("...with the deepest still inside the region",
          top(env["kCallStackDepth"] - 1) - env["kCallStackSlice"]
          >= env["kCallStackBase"], True)


@tier("anywhere")
def check_an_embedded_framework_is_converted() -> None:
    """An app's embedded .framework is converted beside its dylibs.

    The conversion took only Frameworks/*.dylib, which is how a Swift app of
    the time carried its runtime. An app of iOS 8 on carries its own code as
    frameworks too -- fifteen of them, in some -- and
    every symbol it took from one was an unimplemented import. The binary is
    the bundle's CFBundleExecutable, and the image is named for the bundle so
    a framework and a dylib of one name cannot share it.
    """
    print("\nan embedded framework is converted")
    rt = read_source("core/host/guest_runtime.mm")
    i = rt.index("// The app's own Frameworks, each into an image of its own.")
    arm = rt[i:i + 4000]
    check("a .framework is converted, by its CFBundleExecutable, into X.framework.i32",
          ('[file.pathExtension isEqualToString:@"framework"]' in arm,
           'info[@"CFBundleExecutable"]' in arm,
           "lib_name = file;" in arm),
          (True, True, True))
    boot = rt[rt.index("// Every library the converter built beside the executable's image"):]
    boot = boot[:boot.index("libraries beside the app")]
    check("...and the boot opens every .i32 there, the framework's among them",
          'return [f.pathExtension isEqualToString:@"i32"];' in boot, True)
    objc = read_source("core/src/bridge/objc_bridge.mm")
    arm = objc[objc.index('strcmp(sel_name, "bundleForClass:") == 0 && guest_bundle_) {'):]
    arm = arm[:arm.index('strcmp(sel_name, "mainBundle") == 0')]
    held = objc[objc.index("void* ObjCBridge::frameworkBundleHolding(uint32_t addr) {"):]
    held = held[:held.index("\n}\n")]
    lib = objc[objc.index("const Image* ObjCBridge::libraryHolding(uint32_t addr) const {"):]
    lib = lib[:lib.index("\n}\n")]
    check("...and a class a framework defines is answered with that framework's bundle",
          ("frameworkBundleHolding(sg->second)" in arm,
           'const std::string dir = name + ".framework";' in held,
           "if (const Image* img = libraryHolding(addr)) {" in held,
           "for (size_t k = 1; k < images.size(); ++k) {" in lib),
          (True, True, True, True))


@tier("anywhere")
def check_a_cloudkit_container_is_none() -> None:
    """CloudKit gives the guest no container rather than trapping.

    +[CKContainer defaultContainer] and +containerWithIdentifier: check the
    caller's iCloud entitlement and trap without it, and the launcher holds
    none of a guest's containers. A guest that asked at launch, once its
    embedded frameworks loaded, took the launcher down inside CloudKit.
    """
    print("\na CloudKit container is none")
    objc = read_source("core/src/bridge/objc_bridge.mm")
    i = objc.index('strcmp(sel_name, "containerWithIdentifier:") == 0) &&')
    arm = objc[i - 300:i + 900]
    names = objc[objc.index("static bool msgSendSpecialName(const char* n) {"):]
    names = names[:names.index("};")]
    check("+defaultContainer and +containerWithIdentifier: answer nil, and are special names",
          ('[(Class)receiver isSubclassOfClass:objc_getClass("CKContainer")]' in arm,
           "returnToGuest(interpreter, 0);" in arm,
           '"containerWithIdentifier:",' in names, '"defaultContainer",' in names),
          (True, True, True, True))


@tier("anywhere")
def check_a_guest_word_from_a_plain_container_is_itself() -> None:
    """A framework handing back a guest object's own address gets it back.

    A map whose value callbacks are the guest's own holds the guest's words,
    and -objectEnumerator answered one of those addresses as
    an id. Filed as a host pointer it named __PAGEZERO.
    """
    print("\na guest word from a plain container is itself")
    src = read_source("core/src/bridge/objc_bridge.mm")
    body = src[src.index("uint32_t ObjCBridge::handleFor(void* obj) {"):]
    body = body[:body.index("\n}\n")]
    small = body.index("if (v < (1ull << 32)) {")
    rule = body.index("nativeClassOf(memory_.host(static_cast<uint32_t>(v)))")
    check("handleFor answers a live window object's guest address as itself, before filing a token",
          (small < rule < body.index("if (uint32_t g = swiftObjectOf(obj)) return g;"),
           "memory_.regionEnd(static_cast<uint32_t>(v)) >= v + 8" in body),
          (True, True))


@tier("anywhere")
def check_an_exit_stops_the_guest_on_every_thread() -> None:
    """An exit() that ends the session stops the guest everywhere, not only
    on the thread that called it.

    An emulator's Exit button calls exit(0) on its emulation thread while the
    main thread waits in -glkView:drawInRect: on a condition that thread was
    to signal. The host's stop is queued on the main thread, every half-second
    wait came back a spurious wakeup, the guest waited again, and the app sat
    frozen on its menu for good instead of going away.
    """
    print("\nan exit stops the guest on every thread")
    objc = read_source("core/src/bridge/objc_bridge.mm")
    hdr = read_source("core/include/ios32/objc_bridge.h")
    fn_ = objc[objc.index("void noteGuestExited(int status) {"):]
    fn_ = fn_[:fn_.index("\n}\n")]
    quit_at = fn_.index("if (ObjCBridge* b = ObjCBridge::live()) b->noteGuestQuit();")
    check("an exit the host ends the session for marks the guest stopped, before the stop is queued",
          (fn_.index("if (!g_exited_hook) return;") < quit_at < fn_.index("g_exited_hook(status);"),
           "void noteGuestQuit() { died_ = true; }" in hdr),
          (True, True))
    # Not a death: no handler, so the launcher says the app quit rather than
    # that it crashed.
    q = hdr[hdr.index("void noteGuestQuit()"):]
    q = q[:q.index("}")]
    check("...without the death handler, which would call a quit a crash",
          "on_death_" in q, False)
    loop = objc[objc.index("r = by_pointer ? nested.callPointer(addr, core, kGuestSlice)"):]
    loop = loop[:loop.index("    return r;\n}\n")]
    check("a call in flight stops at its next slice and after its next trap once the guest has stopped",
          loop.count("if (died_) {\n                run.abandoned = true;\n"
                     "                run.stopped_elsewhere = true;\n                break;\n            }"),
          2)
    check("...and says why it stopped",
          "? \"the guest stopped (exit, or a death on another \"" in objc, True)


@tier("anywhere")
def check_a_transaction_the_guest_leaves_open_is_closed_for_it() -> None:
    """A [CATransaction begin] the guest never commits is committed for it.

    A transaction is the process's: one left open on the main thread holds
    back every change under it, the launcher's included. A web-wrapper app
    began one to fade its splash when its page loaded and never committed;
    its page stayed white, and the launcher's own animation taking the app off
    the screen never finished, so the stop that waits for it never ran.
    """
    print("\na transaction the guest leaves open is closed for it")
    objc = read_source("core/src/bridge/objc_bridge.mm")
    hdr = read_source("core/include/ios32/objc_bridge.h")
    check("the guest's begins and commits on the main thread are counted, on the phone",
          ('(strcmp(sel_name, "begin") == 0 || strcmp(sel_name, "commit") == 0) &&' in objc,
           "[(Class)receiver isSubclassOfClass:[CATransaction class]]" in objc,
           "++guest_transactions_;" in objc,
           "int guest_transactions_ = 0;" in hdr),
          (True, True, True, True))
    arm = objc[objc.index("[(Class)receiver isSubclassOfClass:[CATransaction class]]"):]
    arm = arm[:arm.index("#endif")]
    before = objc[:objc.index("[(Class)receiver isSubclassOfClass:[CATransaction class]]")]
    check("...behind the phone's guard, since the host has no screen",
          before.rindex("#if TARGET_OS_IPHONE") > before.rindex("#endif"), True)
    check("...and a late commit of its own for one closed for it is answered, not passed on",
          ("--guest_transactions_closed_;" in arm, "result.handled = true;" in arm),
          (True, True))
    tail = objc[objc.index("const int left_here = --calls_here_;"):]
    tail = tail[:tail.index("if (r != StopReason::Returned) {\n        if (c.last_.abandoned) {")]
    check("what is open when the main thread's outermost call returns is committed",
          "if (left_here == 0 && guest_transactions_ > 0 && pthread_main_np()) {" in tail
          and "closeGuestTransactions();" in tail, True)
    fn_ = objc[objc.index("void ObjCBridge::closeGuestTransactions() {"):]
    fn_ = fn_[:fn_.index("\n}\n")]
    check("...as many as it left, remembered for its own commits to come",
          ("guest_transactions_closed_ += open;" in fn_,
           "for (int i = 0; i < open; ++i) [CATransaction commit];" in fn_),
          (True, True))
    names = objc[objc.index("static bool msgSendSpecialName("):]
    names = names[:names.index("\n}\n")]
    check("both selectors open the special-case gate",
          ('"begin",' in names, '"commit",' in names), (True, True))


@tier("anywhere")
def check_every_session_can_exit() -> None:
    """A guest's exit() ends its own session, not only the process's first.

    noteGuestExited was guarded by `static int said`, so in a launcher that
    had seen one exit() every later guest's exit() was ignored and the app
    ran on past it.
    """
    print("\nevery session can exit")
    src = read_source("core/src/bridge/objc_bridge.mm")
    fn_ = src[src.index("void noteGuestExited(int status) {"):]
    fn_ = fn_[:fn_.index("\n}\n")]
    check("noteGuestExited says and stops once per bridge generation",
          ("static int said = 0;" in fn_, "if (said_in == bridgeGeneration()) return;" in fn_),
          (False, True))
    libc = read_source("core/src/bridge/libc_bridge.mm")
    hdr = read_source("core/include/ios32/objc_bridge.h")
    check("...and an exit(0) between the launch and the stop ends it too",
          ("if (status != 0 || objc.cleanExitEndsSession()) ios32::noteGuestExited(status);" in libc,
           "return launched_ && !shut_down_ && !going_away_.load(std::memory_order_relaxed);" in hdr),
          (True, True))


@tier("anywhere")
def check_two_image_classes_of_one_name_are_two_classes() -> None:
    """Two classes compiled into an image under one name are registered apart.

    The shortcut that takes a class of a name already made for the same class
    was written for Swift's run-time generics, which arrive again at new
    addresses. Taken for two image classes -- two copies of a common helper
    from two libraries, with different ivars -- it registered only the first:
    the second's ivar offset globals kept the guest's own values, and a
    property store at offset 4 wrote into each instance's isa.
    """
    print("\ntwo image classes of one name are two classes")
    src = read_source("core/src/bridge/objc_bridge/registration_materialise.mm")
    check("the same-name shortcut is for classes made at run time only",
          ("if (void* existing = made_at_run_time ? classForGuestName(name) : nullptr) {" in src,
           "if (void* existing = classForGuestName(name)) {" in src),
          (True, False))
    check("...and the first image class of a name keeps it for lookups by name",
          "if (made_at_run_time || !classes_by_guest_name_.count(name))\n"
          "        classes_by_guest_name_[name] = (void*)cls;" in src, True)


def _observations() -> tuple[str, dict[str, str]]:
    """What `m32run --observations` said, by label: (what went wrong, answers)."""
    if not PRIMARY_IMAGE.exists():
        return f"{PRIMARY_IMAGE.name} is missing", {}
    r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--observations", "--classes", "0"],
                       capture_output=True, text=True, timeout=300,
                       env={**os.environ, "IOS32_TRACE": "0"})
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
    out = out[out.find("what is held of an observed object"):]
    said = dict(re.findall(r"^  (\S.*?)\s{2,}(\S.*)$", out, re.M))
    return ("" if r.returncode == 0 else f"m32run exited {r.returncode}: {r.stderr[-2000:]}"), said


@tier("local")
def check_an_observation_holds_neither_object() -> None:
    """The bridge's record of an observation holds neither the observer nor the observed.

    Key-value observing keeps neither: measured on this Mac's Foundation,
    both counts stay at one, an object observing itself included, and each
    goes with its own release. The bridge records every observation a guest
    object makes, so that the session's end can take it off what it
    observes, and the record retained the observed object until the
    observer went -- for good where the observer was the object itself --
    and was not taken out when the guest took the observation off, so an
    object its owner let go of lived on, and its -dealloc, where a guest
    stops what it was doing, did not run. The record names the observed
    object weakly now and goes with -removeObserver:forKeyPath: and
    -removeObserver:forKeyPath:context:; one of a class that refuses weak
    references is held as before, so that its observation is still taken
    off when the observer goes. m32run --observations asks Foundation, then
    the bridge with a class made the guest's way.
    """
    print("\nan observation holds neither object")
    error, said = _observations()
    check("m32run --observations runs", error, "")
    check("Foundation, measured: observing keeps neither object, and the observed one goes "
          "with its release, an object observing itself as well",
          (said.get("Foundation: observed and observer, before and after"),
           said.get("Foundation: ...and the observed object goes with its release"),
           said.get("Foundation: an object observing itself")),
          ("1 1 | 1 1", "freed", "1 1, freed"))
    check("the bridge's record of a guest's observation holds neither either",
          (said.get("the observed object and its observer, before and after"),
           said.get("...recorded")), ("1 1 | 1 1", "1"))
    check("...and goes when the guest takes the observation off, one at a time",
          (said.get("...and taken out with removeObserver:forKeyPath:"),
           said.get("...one at a time with removeObserver:forKeyPath:context:")),
          ("0", "2 1 0"))
    check("an object observed goes with the guest's last release of it, and its observer after "
          "it, the record with them",
          (said.get("an observed object goes with the guest's last release"),
           said.get("...and its observer after it, with the record")), ("freed", "freed, 0"))
    check("...an object observing itself as well, with the observation still on or taken off",
          (said.get("an object observing itself goes with the guest's last release"),
           said.get("...and one that took the observation off first")),
          ("1 1, freed, 0", "freed, 0"))
    check("...and one of a class that refuses weak references is held while observed, as every "
          "one was before, and taken off when its observer goes (counts with the handle "
          "table's two)",
          said.get("one that refuses weak references, held while observed"),
          "3 4, 1 | freed, 3, observed by nobody, 0")
    src = read_source("core/src/bridge/objc_bridge/registration_materialise.mm")
    check("the record names its registrar weakly, by a slot the runtime may refuse",
          ("r.registrar = [(id)receiver retain];" in src,
           "if (!objc_storeWeakOrNil(slot, (id)receiver)) {" in src), (False, True))


@tier("local")
def check_a_camera_delegate_is_named_weakly() -> None:
    """The guest's sample-buffer delegate is named weakly, as AVFoundation names it.

    AVCaptureVideoDataOutput does not retain its sample-buffer delegate, and
    one freed by its owner reads back as nil: measured on this Mac. The
    bridge stands its own shim in front of the guest's delegate and kept the
    guest's as a bare pointer it never cleared, so a delegate the guest
    freed without taking it off was still the one the next frame was given
    to -- its block, or whatever the allocator put there next. m32run
    --observations names a guest instance the way the setter's arm does and
    lets the guest release it.
    """
    print("\na camera delegate is named weakly")
    error, said = _observations()
    check("m32run --observations runs", error, "")
    check("AVFoundation, measured: the output keeps the delegate's count, and names nil once "
          "its owner lets go",
          said.get("AVFoundation: a sample-buffer delegate, given and let go of"),
          "1 1, freed, names nil")
    check("the bridge names the guest's delegate the same way: not held, and nobody once it "
          "has gone",
          said.get("a camera's delegate, named and let go of by the guest"),
          "1 1, names it, freed, names nobody")
    body = read_source("core/src/bridge/objc_bridge/camera_windows_register.mm")
    deliver = body[body.index("void ObjCBridge::deliverCameraFrame() {"):]
    deliver = deliver[:deliver.index("\n}\n")]
    check("...and a frame is given to the delegate read through the weak reference, held "
          "across the call",
          ("id delegate = (id)cameraDelegateRetained();" in deliver,
           "deliverCameraFrameTo(delegate);\n    [delegate release];" in deliver), (True, True))


def _fixed_layout(counted: bool = True) -> tuple[str, dict[str, str]]:
    """What `m32run --fixedlayout` said, by label: (what went wrong, answers).

    With counted false, as IOS32_FIXED_LAYOUT_COUNTED=0 has it."""
    if not PRIMARY_IMAGE.exists():
        return f"{PRIMARY_IMAGE.name} is missing", {}
    env = {**os.environ, "IOS32_TRACE": "0"}
    if not counted:
        env["IOS32_FIXED_LAYOUT_COUNTED"] = "0"
    with tempfile.TemporaryDirectory() as tmp:
        env["TMPDIR"] = tmp
        r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--fixedlayout", "--classes", "0"],
                           capture_output=True, text=True, timeout=300, env=env)
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
    out = out[out.find("the count of an instance laid out the guest's way"):]
    said = dict(re.findall(r"^  (\S.*?)\s{2,}(\S.*)$", out, re.M))
    return ("" if r.returncode == 0 else f"m32run exited {r.returncode}: {r.stderr[-2000:]}"), said


@tier("local")
def check_an_instance_laid_out_the_guests_way_is_freed_at_its_last_release() -> None:
    """An instance laid out the guest's way is counted, and freed at its last release.

    A guest built by Xcode 11 or later has the ivars of a class whose chain up
    to NSObject is its own read at constant offsets, so such an instance is
    the guest's block with its own class_t first and a stand-in for the host
    (guestAllocWithZone). The stand-in was kept as a Swift object's is: the
    map's reference was never given back, the guest's objc_retain and
    objc_release skipped it, and guestDealloc kept it if it ever reached zero.
    So none was freed and no -dealloc of theirs ran: one measurement binary on
    a 32-bit iPhone saw six objects die at their last release that never died
    here. Now the map's reference is the guest's +alloc and the stand-in's
    count is the object's: every road a guest has to retain and release
    reaches it, -retainCount says it, and the last release runs the guest's
    -dealloc once, with its own word for self, and gives both blocks back, a
    __weak slot reading nil after. m32run --fixedlayout lays two such classes
    out under a bundle that says Xcode 15, and runs once more with
    IOS32_FIXED_LAYOUT_COUNTED=0, which is the stand-in as it was.
    """
    print("\nan instance laid out the guest's way is freed at its last release")
    error, said = _fixed_layout()
    check("m32run --fixedlayout runs", error, "")
    check("the bundle says Xcode 11 or later, the classes are laid out the guest's way, and "
          "the stand-in is counted",
          (said.get("built by Xcode 11 or later, by its Info.plist"),
           said.get("each is laid out the guest's way"),
           said.get("its stand-in is counted")),
          ("yes", "yes, yes", "yes"))
    gone = "freed, -dealloc 1, self its word, its ivar at +4"
    check("-retain and -release reach its count, -retainCount and CFGetRetainCount say it, "
          "and the last release runs its -dealloc once",
          said.get("-retain and -release: the counts, and after the last"),
          f"1 2 2 1, alive, -dealloc 0 | {gone}")
    check("...and its word names the stand-in no longer",
          said.get("...and its word is no longer the stand-in's"), "yes")
    check("objc_retain and objc_release",
          said.get("objc_retain and objc_release"), f"1 2 1, alive, -dealloc 0 | {gone}")
    check("objc_storeStrong, which keeps it past the +alloc's release until nil is stored",
          said.get("objc_storeStrong, then the +alloc's release, then nil"),
          f"2 1, alive, -dealloc 0 | {gone}")
    check("objc_autorelease, which leaves it to the pool's pop",
          said.get("objc_autorelease, then the pool's pop"), f"1, alive, -dealloc 0 | {gone}")
    check("a __weak variable's objc_loadWeakRetained answers it at +1, and nil once it is gone",
          said.get("objc_loadWeakRetained, its release, then the last"),
          f"the instance 2 1, alive, -dealloc 0 | {gone}, loads nil")
    check("a framework's collection keeps it past the guest's release, and lets it go last",
          said.get("held by an NSMutableArray past the guest's release"),
          f"2 1, alive, -dealloc 0 | {gone}")
    check("one class_createInstance made, which the ledger never hears of, is the guest's to "
          "release all the same",
          said.get("made by class_createInstance, then -release"), f"1 | {gone}")
    check("a subclass with no -dealloc of its own ends through its superclass's",
          said.get("a subclass with no -dealloc, through its superclass's"),
          f"1 | {gone}")

    # As it was: the ARC calls pass the word over, so nothing let go of by
    # them is told; and no block is ever given back, so a __weak slot naming
    # one never reads nil. An MRC release could reach the stand-in, and its
    # -dealloc then ran -- and ended in NSObject's, which freed the stand-in
    # the map still named.
    error, kept = _fixed_layout(counted=False)
    check("IOS32_FIXED_LAYOUT_COUNTED=0: m32run --fixedlayout runs", error, "")
    every = ("-retain and -release: the counts, and after the last",
             "objc_retain and objc_release",
             "objc_storeStrong, then the +alloc's release, then nil",
             "objc_autorelease, then the pool's pop",
             "objc_loadWeakRetained, its release, then the last",
             "held by an NSMutableArray past the guest's release",
             "made by class_createInstance, then -release",
             "a subclass with no -dealloc, through its superclass's")
    arc = every[1:5]
    after = {k: (kept.get(k) or "").partition(" | ")[2] for k in every}
    check("...the stand-in is kept as before: not counted, no block given back, and nothing "
          "the ARC calls let go of told",
          (kept.get("its stand-in is counted"),
           [k for k in every if not after[k].startswith("alive")],
           [k for k in arc if not after[k].startswith("alive, -dealloc 0")]),
          ("no", [], []))

    src = read_source("core/src/bridge/objc_bridge.mm")
    dealloc = src[src.index("void guestDealloc(id self, SEL cmd) {"):]
    dealloc = dealloc[:dealloc.index("\n}\n")]
    arc = src[src.index('if (sym == "_objc_retain" || sym == "_objc_retainAutorelease" ||'):]
    arc = arc[:arc.index("id obj = (id)objectFor(word);")]
    check("guestDealloc keeps a Swift stand-in at zero and not a counted one, and the ARC "
          "calls count a counted one's word",
          ("stood_for && !g_bridge->countsStandIn(self)) {" in dealloc,
           "!messageable(memory_.base() + word) && !countsStandInFor(word)) {" in arc),
          (True, True))
    recycle = src[src.index("void ObjCBridge::recycleInstance(const void* obj, size_t size) {"):]
    recycle = recycle[:recycle.index("\n}\n")]
    check("...and a counted stand-in recycled takes the guest's block with it",
          "if (const uint32_t stood_for = forgetCountedStandIn(obj)) {" in recycle, True)
    check("the switch is in docs/debugging.md",
          "`IOS32_FIXED_LAYOUT_COUNTED=0`" in (ROOT / "docs/debugging.md").read_text(), True)


def _block_counts(counted: bool = True, wrappers: bool = True) -> tuple[str, dict[str, str]]:
    """What `m32run --blockcounts` said, by label: (what went wrong, answers).

    With counted false, as IOS32_BLOCKS_COUNTED=0 has it; with wrappers false,
    as IOS32_BLOCK_WRAPPERS_COUNTED=0 has it."""
    if not PRIMARY_IMAGE.exists():
        return f"{PRIMARY_IMAGE.name} is missing", {}
    env = {**os.environ, "IOS32_TRACE": "0"}
    env.pop("IOS32_BLOCKDEBUG", None)
    if not counted:
        env["IOS32_BLOCKS_COUNTED"] = "0"
    if not wrappers:
        env["IOS32_BLOCK_WRAPPERS_COUNTED"] = "0"
    with tempfile.TemporaryDirectory() as tmp:
        env["TMPDIR"] = tmp
        r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--blockcounts", "--classes", "0"],
                           capture_output=True, text=True, timeout=300, env=env)
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
    out = out[out.find("the count of the guest's heap blocks"):]
    said = dict(re.findall(r"^  (\S.*?)\s{2,}(\S.*)$", out, re.M))
    return ("" if r.returncode == 0 else f"m32run exited {r.returncode}: {r.stderr[-2000:]}"), said


@tier("local")
def check_a_guest_heap_block_is_counted_and_given_back_at_its_last_release() -> None:
    """A heap copy of a guest block is counted, and its last release gives back what it held.

    The copies of the guest's block literals were marked global and never
    given back, and _Block_release and _Block_object_dispose did nothing, so
    an object a block captured outlived it for good: on a 32-bit iPhone the
    object a dispatch_async block captured is freed right after the block has
    run (tools/devprobe, ownership.dispatch_async.*), and here it never was.
    The copies are counted as libclosure counts its own, in the copy's flags
    with BLOCK_NEEDS_FREE, and so is a __block variable moved to the heap; the
    last release runs the copy's dispose helper, or the byref's destroy, where
    the guest may be entered -- or at the pump, in order, once -- and gives
    the memory back. m32run --blockcounts lays blocks out as clang does for
    armv7, with copy and dispose helpers of guest code, and reads the counts,
    the helpers' runs and the captured objects' -dealloc along each road: the
    runtime's calls, ARC's, the messages, a pool, a __block variable two
    blocks share, a block that captured a block, a release where the guest
    may not be entered and one from a host thread, dispatch_async and
    dispatch_after. And once more with IOS32_BLOCKS_COUNTED=0, which is the
    side as it was.
    """
    print("\na guest heap block is counted, and given back at its last release")
    error, said = _block_counts()
    check("m32run --blockcounts runs", error, "")
    check("the copies are counted", said.get("counted"), "yes")
    gone = "freed, -dealloc 1"
    check("_Block_copy makes a copy at one, a copy of the copy counts it, the literal copied "
          "again is handed the same copy and counts it too, and the last _Block_release runs "
          "the dispose helper once, which frees the captured object, and gives the copy back",
          said.get("_Block_copy, _Block_copy, release, _Block_release twice"),
          "a copy, 1 2, again the same 2, the literal again the same 3, 1 alive, -dealloc 0 | "
          f"{gone}, given back yes")
    check("a release past the last is refused and runs nothing again",
          said.get("...and a release past the last"), "nothing more")
    check("objc_retainBlock, objc_retain, -retain, -copy and objc_storeStrong count a copy, "
          "objc_release and -release let it go, and an autorelease is the pool's release, made "
          "at the pump",
          said.get("the ARC calls, the messages, objc_storeStrong and a pool"),
          "a copy 1 2 3 4 5 (itself) 6 5 1 alive, -dealloc 0, autoreleased 1 alive, -dealloc 0, "
          f"popped alive, -dealloc 0, pumped {gone}, given back yes")
    check("a __block variable two blocks share is moved once, counted for each and for its "
          "frame, and destroyed -- its destroy run once -- only at the last release",
          said.get("a __block variable two blocks share"),
          "moved 2, shared 3, the frame's end 2, one block 1 destroy 0 alive, -dealloc 0 | "
          f"the other: destroy 1 {gone}, given back yes")
    check("one with no helpers is moved with its contents and given back",
          said.get("a __block variable with no helpers"), "moved 2, holds 7 | given back yes")
    check("a block that captured a block copies it, and its dispose helper releases it, which "
          "frees what the inner one captured",
          said.get("a block that captured a block"),
          f"the inner copied 1 1 alive, -dealloc 0 | {gone}, given back yes yes")
    check("a copy captured as an object is counted by the copy helper and let go of by the "
          "dispose helper",
          said.get("a copy of ours captured as an object"),
          f"2 1 alive, -dealloc 0 | {gone}, given back yes yes")
    check("a copy put into a framework's collection is held by the box that stands for it, for "
          "the session",
          said.get("a copy of ours handed over as an object"),
          "2 1 alive, -dealloc 0 | the array gone: 1 alive, -dealloc 0")
    check("a __weak variable's load counts a copy -- objc_loadWeak's until its pool's end, "
          "objc_loadWeakRetained's at +1, so a queue handed it keeps it past every other "
          "release -- and the variable reads nil once it is given back",
          said.get("a __weak block loaded and handed to dispatch_after"),
          "loadWeak itself 2, after the pool 1; "
          f"itself 2 3 1 alive, -dealloc 0 | ran 1 {gone}, the variable nil, loads nil")
    check("a block run on a guest thread, a global queue's or a serial queue's, is given back "
          "when the pump finds the thread done",
          said.get("blocks run on a global queue's thread and a serial queue's"),
          "ran 1 freed; ran 1 freed, -dealloc 2")
    check("a last release where the guest may not be entered waits for the pump, and runs "
          "there once",
          said.get("the last release where the guest is not entered"),
          f"0 alive, -dealloc 0, counted yes | pumped {gone}, given back yes, again {gone}")
    check("a release from a host thread is made at the pump",
          said.get("a release from a host thread"),
          f"1 alive, -dealloc 0 | pumped {gone}, given back yes")
    check("dispatch_async holds its copy until the block has run, and the object only the "
          "block held is freed then",
          said.get("dispatch_async to the main queue, the object let go of"),
          f"ran 0 alive, -dealloc 0 | ran 1 {gone}")
    check("dispatch_after the same, and one for never is let go of at once",
          said.get("dispatch_after now, and for never"), f"ran 1 {gone}; for never: {gone}")
    check("a framework method that keeps a block copies the wrapper, whose copy holds the "
          "guest's copy until the framework lets go of it, at the pump",
          said.get("a block a framework method keeps, calls and lets go of"),
          f"kept a copy 1 alive, -dealloc 0, ran 1, let go alive, -dealloc 0 | pumped {gone}, "
          "given back yes")
    check("a block a framework method only calls is given back as the send ends",
          said.get("a block a framework method only calls"),
          f"ran 1, a copy, given back yes, the object 1 alive, -dealloc 0 | {gone}")
    check("a copy a framework method takes as an object is held by blockFor's wrapper for the "
          "session",
          said.get("a copy of ours a framework method holds as an object"),
          "2 1 alive, -dealloc 0, ran 1")
    check("a wrapper kept without a copy is not called once its send is over, nor is a copy "
          "made of it then, which counts nothing of what its cell holds now",
          said.get("a wrapper a framework kept without copying it"),
          "its copy given back yes, called later: ran 0, copied later and called: ran 0, the "
          f"cell's block uncounted and ran 0 | {gone}")
    check("a literal's release, stack or global, and a word's, touch nothing",
          (said.get("releases of what is not a copy of ours") or "").replace(
              ", a global one: itself", ""),
          "a stack literal: as it was, a word: as it was")
    check("every copy and variable made is given back but the two a box and a wrapper hold, every "
          "helper ran once, one waited for the pump, and the two releases of what was not a "
          "live copy were refused",
          said.get("what is alive at the end"),
          "block copies 22 made, 20 given back, 2 alive; __block variables 2 moved, 2 given "
          "back, 0 alive; dispose helpers 21 run, 1 put off; releases refused 2")

    # As it was: the copies are marked global and never counted, so nothing
    # a copy captured is let go of, by any road.
    error, kept = _block_counts(counted=False)
    check("IOS32_BLOCKS_COUNTED=0: m32run --blockcounts runs", error, "")
    check("...nothing is counted, and no captured object is freed by any release",
          (kept.get("counted"),
           kept.get("_Block_copy, _Block_copy, release, _Block_release twice"),
           kept.get("dispatch_async to the main queue, the object let go of"),
           kept.get("a block that captured a block"),
           kept.get("a copy of ours captured as an object"),
           kept.get("what is alive at the end")),
          ("no",
           "a copy, 0 2, again the same 0, the literal again the same 0, 0 alive, -dealloc 0 | "
           "alive, -dealloc 0, given back no",
           "ran 0 alive, -dealloc 0 | ran 1 alive, -dealloc 0",
           "the inner copied 0 0 alive, -dealloc 0 | alive, -dealloc 0, given back no no",
           "0 0 alive, -dealloc 0 | alive, -dealloc 0, given back no no",
           "block copies 0 made, 0 given back, 0 alive; __block variables 0 moved, 0 given "
           "back, 0 alive; dispose helpers 0 run, 0 put off; releases refused 0"))

    # And the wrappers as they were, with the rest counted: blockFor's, which
    # keep their copy for the session, so a framework's release gives back
    # nothing; the rest is as above.
    error, held = _block_counts(wrappers=False)
    check("IOS32_BLOCK_WRAPPERS_COUNTED=0: m32run --blockcounts runs", error, "")
    check("...a framework's wrapper keeps its copy for good, and the rest is counted as above",
          (held.get("a block a framework method keeps, calls and lets go of"),
           held.get("a block a framework method only calls"),
           held.get("dispatch_async to the main queue, the object let go of")),
          ("kept a copy 1 alive, -dealloc 0, ran 1, let go alive, -dealloc 0 | pumped alive, "
           "-dealloc 0, given back no",
           "ran 1, a copy, given back no, the object 2 alive, -dealloc 0 | alive, -dealloc 0",
           f"ran 0 alive, -dealloc 0 | ran 1 {gone}"))

    src = read_source("core/src/bridge/objc_bridge.mm")
    pump = src[src.index("void ObjCBridge::pumpThreads(bool paced, bool main_too) {"):]
    pump = pump[:pump.index("\n}\n")]
    check("the pump makes the releases that waited, and counts them as work to pump for",
          ("runDeferredBlockReleases();" in pump,
           "!haveLiveSources() && !deferredBlockReleasesWaiting()" in pump), (True, True))
    debugging = (ROOT / "docs/debugging.md").read_text()
    check("the switches are in docs/debugging.md",
          ("`IOS32_BLOCKS_COUNTED=0`" in debugging,
           "`IOS32_BLOCK_WRAPPERS_COUNTED=0`" in debugging,
           "`IOS32_BLOCKDEBUG=1`" in debugging), (True, True, True))


@tier("local")
def check_a_data_allocation_is_the_guests_own() -> None:
    """What +[NSData alloc] answers a guest is its own, and becomes the data.

    Foundation's +[NSData alloc] answers one placeholder the process shares,
    and the initialiser answers the data. The Foundation of iPhone OS 2 and 3
    answered +alloc with the instance and filled it in place, so code of that
    age drops the initialiser's answer and uses what +alloc gave it: handed
    to -[UIImage initWithData:] or -createFileAtPath:contents:attributes:,
    the shared placeholder raised "-length only defined for abstract class".
    Each +alloc is an Ios32DataAllocation with a handle of its own, and the
    handle is made to name what the initialiser answers. m32run --protos
    sends each kind of initialiser as a guest does and drops the answer.
    """
    print("\n+[NSData alloc] answers an allocation of the guest's own")
    src = read_source("core/src/bridge/objc_bridge.mm")
    body = src[src.index("BridgeResult ObjCBridge::msgSendBody("):]
    arm = body[body.index("// +[NSData alloc], answered with an allocation of the caller's own"):]
    arm = arm[:arm.index("return result;")]
    check("+[NSData alloc] itself, by the flag, and not for a guest that carries Swift",
          ("(cs.flags & CachedSel::kAllocCall) && !swift_present_ &&" in arm,
           'receiver == (id)objc_getClass("NSData")) {' in arm,
           "newDataAllocation()" in arm,
           "returnToGuest(interpreter, handleFor(made));" in arm),
          (True, True, True, True))
    check("the initialisers answered by hand answer the receiver's own handle",
          body.count("initialisedDataHandle(recv_handle, (void*)receiver,"), 3)
    check("...and build an NSData where the receiver is the allocation",
          ("if ((const void*)made_as == dataAllocationClass()) made_as = [NSData class];" in body,
           "receiver_class == dataAllocationClass());" in body), (True, True))
    own = src[src.index("uint32_t ObjCBridge::initialisedDataHandle("):]
    own = own[:own.index("\n}\n")]
    check("only one allocation's own receiver, never a placeholder a class shares",
          "if (cls && (cls == dataAllocationClass() || cls == mutable_alloc)) {" in own
          and "return handleFor(built);" in own, True)
    became = src[src.index("uint32_t ObjCBridge::handleBecame("):]
    became = became[:became.index("\n}\n")]
    check("the handle is moved only where the entry still names the receiver",
          "if (i < objects_.size() && objects_[i] == from && i < objects_retained_.size()) {"
          in became, True)
    check("...with the table's references, the guest's ledger and a reaper",
          ("guest_owed_[to] += static_cast<uint32_t>(owed);" in became,
           "giveBackLater(from, owed + (held ? 2 : 0));" in became,
           "reaper->reaper_handle = handle;" in became,
           became.index("std::lock_guard<std::mutex> lock(handles_mutex_);")
           < became.index("std::lock_guard<std::mutex> lock(guest_owed_mutex_);")),
          (True, True, True, True))
    cls = src[src.index("@implementation Ios32DataAllocation"):]
    cls = cls[:cls.index("@end")]
    check("every initialiser the placeholder declares is forwarded to it",
          ("class_addMethod(self, method_getName(list[i]), (IMP)_objc_msgForward," in cls,
           "[invocation invokeWithTarget:[NSData alloc]];" in cls,
           "b->dataAllocationBecame(self, made);" in cls), (True, True, True))
    r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--protos", "--classes", "0"],
                       capture_output=True, text=True, timeout=120)

    def said(what: str) -> str:
        m = re.search(re.escape(what) + r"\s+(-?\d+)\s*$", r.stdout, re.M)
        return m.group(1) if m else "missing"

    check("two allocations are two words, and one initialised leaves the other alone",
          (said("two +[NSData alloc] are two words"),
           said("...while the second is still its own")), ("1", "1"))
    check("an initialiser answered by hand fills the allocation, and answers its word",
          (said("...and the first, initialised over bytes, has them"),
           said("...which is the word its initialiser answers"),
           said("a file read into one is there")), ("16", "1", "7"))
    check("...and so does one the send marshals",
          (said("an initialiser the send marshals fills it too"),
           said("...and answers the same word")), ("5", "1"))
    check("the guest's one release reaches the data, and a second is declined",
          said("...whose one release is the guest's"), "1")
    check("an initialiser that answers a shared object is named as well",
          said("a bare -init leaves an empty data, twice over"), "1")
    check("a mutable data initialised in place is the word +alloc answered",
          (said("a mutable data initialised in place has its length"),
           said("...its bytes in guest memory, and one word")), ("8", "1"))
    # A count the guest never set: a loader writes its out-parameter on one
    # of two paths, the caller reads it after both, and what +alloc answered
    # is handed to -[UIImage initWithData:] with the stack's leavings for a
    # length. The by-hand arm used to decline a length that ran off the end of
    # guest memory, the marshalled send made a data of that length which
    # frees its bytes, and the image decoder walked off the end of the window.
    nocopy = body[body.index('strcmp(sel_name, "dataWithBytesNoCopy:length:") == 0'):]
    nocopy = nocopy[:nocopy.index("// An empty mutable data, built over guest memory")]
    check("a NoCopy length is held to the block's, or to what is mapped from the pointer",
          ("const uint32_t block = libc_.heap().blockSize(addr);" in nocopy,
           "uint64_t room = block && block < mapped ? block : mapped;" in nocopy,
           "len = static_cast<uint32_t>(room);" in nocopy,
           "memory_.isMapped(addr)) {" in nocopy,
           "len <= memory_.regionEnd(addr)" in nocopy),
          (True, True, True, True, False))
    check("a count past the guest's memory, or past the block, is the block's",
          (said("a count past the guest's memory is the block's"),
           said("...and so is one past the block alone"),
           said("...a pointer into a block has what is mapped from it")),
          ("1", "1", "1"))
    check("...a count the block has is kept, and the block stays the guest's",
          (said("...and a count the block has is the guest's"),
           said("...and the block is still the guest's to free")), ("24", "1"))
    check("an allocation never initialised raises for -length, -bytes and -getBytes:",
          said("an allocation never initialised raises when read"), "3")


@tier("local")
def check_a_constant_string_is_no_other_strings_object() -> None:
    """A guest's constant string is a constant here, and nothing else is it.

    A guest compares a name it cut out of a file with its own constants by
    address and skips the record on a match. On a device the two are never
    one object. Here each constant was made with -initWithBytes:length:
    encoding:, which for seven ASCII characters or fewer is a tagged pointer:
    one value for every string with that text. The constant's guest address
    was filed against that value, so the substring reached the guest as the
    constant's address, the compare matched, and the file was read out of
    step from there to an exception a device never reaches.

    bindConstantStrings now makes each one the record a compiler lays out for
    this host -- __CFConstantStringClassReference, 0x7c8 or 0x7d0, the
    characters, the length -- one per address and contents for the process,
    never given back. **m32run --literals** asks every short constant of the
    image; IOS32_LITERAL_RECORDS=0 has to answer as before.
    """
    print("\na constant string is a constant, and no other string is it")
    src = read_source("core/src/bridge/objc_bridge.mm")
    make = src[src.index("void* hostConstantString(uint32_t addr, const void* chars, uint32_t length, bool wide) {"):]
    make = make[:make.index("\n}\n")]
    check("a record: the constant string class, the compiler's flags, a copy of the characters",
          ("static void* const isa = ios32::constantStringIsa();" in make,
           "record->flags = wide ? 0x7d0u : 0x7c8u;" in make,
           "memcpy(copy, chars, bytes);" in make,
           "record->length = static_cast<long>(length);" in make),
          (True,) * 4)
    check("...one for an address and its contents, for the process",
          ("static std::unordered_map<std::string, void*> made;" in make,
           "if (had != made.end()) return had->second;" in make),
          (True, True))
    bind = src[src.index("bool ObjCBridge::bindConstantString(uint32_t addr) {"):]
    bind = bind[:bind.index("\n}\n")]
    check("bytes past ASCII under the 8-bit flag are read as UTF-8 and held as UTF-16",
          ("if (literalRecordsWanted()) {" in bind,
           "std::all_of(chars, chars + len, [](uint8_t c) { return c < 0x80; })" in bind,
           "static_cast<uint32_t>(read.length), true);" in bind),
          (True,) * 3)
    stop = src[src.index("    // And the guest's constant strings, one NSString for every"):]
    stop = stop[:stop.index("sayWhatWasKept();")]
    check("a record is not given back when the session ends",
          "if (!literalRecordsWanted()) {\n"
          "            literals.reserve(image_objects_.size());" in stop, True)
    check("the switch is read once",
          'getenv("IOS32_LITERAL_RECORDS")' in src, True)
    check("the switch is in docs/debugging.md",
          "`IOS32_LITERAL_RECORDS=0`" in (ROOT / "docs/debugging.md").read_text(), True)
    if not PRIMARY_IMAGE.exists():
        check("the probe's app is staged", False, True)
        return

    def asked(env: dict) -> dict:
        r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", "--literals"],
                           capture_output=True, text=True, timeout=120,
                           env={**os.environ, **env})
        if r.returncode != 0:
            raise SystemExit(f"m32run --literals failed:\n{r.stdout}\n{r.stderr}")
        out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
        out = out[out.find("a constant string is a constant, and no other string is it"):]
        return {label: want == was
                for label, want, was in re.findall(r"^  (\S.*?) \((\d)\)\s+(\d)$", out, re.M)}

    got = asked({"IOS32_LITERAL_RECORDS": ""})
    check("the image has short constants, each with an object that is its address again",
          (got.get("there are short constants to ask"), got.get("every constant has an object"),
           got.get("every constant's object is its address again"),
           got.get("every constant reads as its record's text")),
          (True,) * 4)
    check("a short constant is a constant string and not a tagged pointer",
          (got.get("a short constant is not a tagged pointer"),
           got.get("...and is a constant string"), got.get("...of its record's length"),
           got.get("...whose word is its address")),
          (True,) * 4)
    check("a substring with a constant's text is equal to it and is not it",
          (got.get("a substring with its text is equal to it"),
           got.get("...and is not it, here or to the guest")),
          (True, True))
    check("a copy and +stringWithString: of a constant are the constant",
          (got.get("a copy of a constant is the constant"),
           got.get("+stringWithString: of one is the constant")),
          (True, True))
    check("an empty constant is the guest's own",
          got.get("an empty constant is its own, not the framework's"), True)
    old = asked({"IOS32_LITERAL_RECORDS": "0"})
    check("IOS32_LITERAL_RECORDS=0: a substring is the constant again",
          (old.get("a short constant is not a tagged pointer"),
           old.get("...and is not it, here or to the guest"),
           old.get("every constant reads as its record's text")),
          (False, False, True))
