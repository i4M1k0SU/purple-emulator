"""The Objective-C bridge: native calls into guest code -- trampolines, callGuest, guest methods and blocks."""

from __future__ import annotations

import os
from pathlib import Path
import platform
import re
import subprocess
import tempfile

from tests.harness import M32RUN, M32RUN_JIT, PRIMARY_IMAGE, ROOT, asm_image, check, field, fixture_image, read_source
from tests.harness import tier  # noqa: E402
from tools import fixtures
from tools.m32 import MachO
from tools.m32 import ObjCImage


def _staged(part: str, table: str) -> tuple[Path, dict] | None:
    """The executable that plays `part` (tools/fixtures.py) and what the private overlay's fixture-values.toml
    knows of it, under `table`; None, said as a skip, when the overlay names neither or the app is not staged."""
    app, known = fixtures.app(part), fixtures.values(table)
    if app is None or known is None:
        why = f"no staged app plays {part}" if app is None else f"no [{table}] in {fixtures.VALUES_FILE}"
        print(f"  \033[33mskip\033[0m {why}")
        return None
    return app, known


@tier("local")
def check_an_empty_leftover_view_lets_a_touch_through() -> None:
    """A guest view left on the guest's window with nothing in it is not pressed.

    The handle table holds every host object the guest made for the length of
    the session, so a view the guest added to its window is still there after
    everything that owned it has gone. An empty one hit-tests and whatever is
    under it stops answering -- the hole -setRootViewController: closes for a
    whole window, one level down.

    An ad banner whose server has been gone for a decade is such a view: a
    strip across the bottom of the guest's window that is never filled in, and
    the buttons a screen has on that line cannot be pressed at all.
    """
    src = read_source("core/src/bridge/objc_bridge.mm")
    i = src.index("BOOL guestEmptyPointInside(id self, SEL, CGPoint point, id) {")
    fn = src[i:src.index("\n}\n", i)]
    check("the answer starts as UIView's own, which is the bounds",
          "CGRectContainsPoint(v.bounds, point)" in fn, True)
    check("...and only a view the guest hung on its own window is asked further",
          "v.superview != (UIView*)window" in fn and "guestWindows()" in fn, True)
    for what, needle in (("a subview", "v.subviews.count"),
                         ("anything drawn", "v.layer.contents"),
                         ("a layer of its own kind", "isMemberOfClass:[CALayer class]"),
                         ("a gesture recogniser", "v.gestureRecognizers.count"),
                         ("a control", "isKindOfClass:[UIControl class]"),
                         ("a background", "CGColorGetAlpha")):
        check(f"...{what} keeps the touch", needle in fn, True)
    check("...and so does a touch method the guest wrote",
          "@selector(touchesBegan:withEvent:)" in fn and
          "class_getMethodImplementation(view_class, sel)" in fn, True)
    check("the method is put on synthesised view classes, not on controllers",
          'if (Class vw = objc_getClass("UIView")) {' in src and
          "(IMP)guestEmptyPointInside,\n                                method_getTypeEncoding(m));"
          in src, True)

    staged = _staged("empty_banner", "check_an_empty_leftover_view_lets_a_touch_through")
    if staged:
        app, known = staged
        img = ObjCImage(MachO(app.read_bytes()))
        banner = next((c for c in img.classes if c.name == known["banner"]), None)
        check("the guest's banner is a UIView the guest wrote",
              banner is not None and banner.superclass_name == "UIView", True)
        check("...and it answers none of the touch methods",
              banner is not None and
              not any(m.name.startswith("touches") or m.name.startswith("hitTest")
                      or m.name.startswith("pointInside")
                      for m in banner.methods), True)


@tier("anywhere")
def check_guest_cxx_members_are_constructed() -> None:
    """A guest class's C++ members are constructed when an instance is made.

    The runtime sends .cxx_construct only for a class its image marked
    RO_HAS_CXX_STRUCTORS, and a class made at run time has no such mark.
    A guest class that embeds a C++ object and calls through its vtable found
    the vtable zero.
    """
    print("\nC++ members of a guest class")
    src = read_source("core/src/bridge/objc_bridge.mm")
    fn = src[src.index("static void runGuestCxxConstructors(id obj, Class cls) {"):]
    fn = fn[:fn.index("\n}\n")]
    check("each class's own constructor, root-most first, by implementation",
          ["for (auto it = chain.rbegin(); it != chain.rend(); ++it) {" in fn,
           "method_getName(list[i]) == ctor" in fn,
           "((id (*)(id, SEL))imp)(obj, ctor);" in fn],
          [True, True, True])
    check("...and not where a framework ancestor has one, which the runtime runs",
          "if (class_getInstanceMethod(c, ctor)) return;" in fn, True)
    alloc = src[src.index("id guestAllocWithZone(id self, SEL cmd, void* zone) {"):]
    alloc = alloc[:alloc.index("\n}\n")]
    check("...run by +allocWithZone: and by class_createInstance",
          "runGuestCxxConstructors(made, cls);" in alloc and
          "runGuestCxxConstructors((id)memory_.host(addr), cls);" in src, True)


@tier("anywhere")
def check_off_main_calls_commit_their_transaction() -> None:
    """A guest call off the main thread commits its CA transaction in a handler.

    Left open, pthread's exit commits it from a TSD destructor, UIKit refuses
    the background layout there, and nothing can catch it: a guest's NSThread
    that ends that way aborts the launcher.
    """
    print("\nCoreAnimation off the main thread")
    src = read_source("core/src/bridge/objc_bridge.mm")
    fn = src[src.index("void trampolineEntry(ffi_cif* cif, void* ret, void** avalues, void* user) {"):]
    block = fn[fn.index("struct OffMainFlush {"):]
    block = block[:block.index("} off_main_flush;")]
    check("the outermost call off the main thread flushes in a handler",
          ["if (--depth() != 0 || NSThread.isMainThread) return;" in block,
           "[CATransaction flush];" in block, "@catch (NSException* e)" in block],
          [True, True, True])


@tier("anywhere")
def check_a_host_blocks_stand_in_is_a_block() -> None:
    """The literal a host block is handed to the guest as carries a block's isa.

    It was zero, on the reading that nothing would look; but a guest that keeps
    a block it is handed sends it -copy, and a guest category that the host's
    own frameworks call had every one refused as "guest bytes rather than an
    object". Coming back, it is the block it stands for.
    """
    print("\na host block's stand-in is a block")
    src = read_source("core/src/bridge/objc_bridge.mm")
    fn = src[src.index("uint32_t ObjCBridge::guestBlockForNative(void* block, const std::string& encoding,"):]
    fn = fn[:fn.index("\n}\n")]
    check("its isa is the guest's global block cell, or the stack one",
          "memory_.write<uint32_t>(lit, global_block_isa_ ? global_block_isa_ : stack_block_isa_);" in fn,
          True)
    back = src[src.index("void* ObjCBridge::blockFor(uint32_t addr, const char* selector, bool hold) {"):]
    back = back[:back.index("auto have = blocks_.find(addr);")]
    check("...and handed back it is the host block, not a wrapper of the trap",
          "auto nb = native_blocks_.find(addr);" in back, True)


@tier("anywhere")
def check_a_failing_callback_is_logged_on_a_budget() -> None:
    """A guest callback that keeps failing does not write the disk full.

    A callback that fails inside a loop that retries it writes the same line
    for as long as the loop runs: 1.9 GB of it in four minutes, once, until the
    simulator's disk filled and the crawl died copying the log. The first two
    hundred a session are written, then only the round numbers.
    """
    print("\na failing callback is logged on a budget")
    src = read_source("core/src/bridge/objc_bridge.mm")
    i = src.index("const uint64_t n = b->failedWhileAlive();")
    arm = src[i:i + 700]
    check("the first two hundred, then the round numbers, per session",
          ("if (n <= 200) {" in arm, "} else if (round) {" in arm),
          (True, True))
    # And the crawl keeps an oversized log as its head and tail: the copy of
    # one such log is what filled the disk.
    import importlib, tempfile
    crawl = importlib.import_module("tools.compat.crawl")
    with tempfile.TemporaryDirectory() as d:
        a = Path(d) / "a"
        a.write_bytes(b"S" + b"x" * 998 + b"E")
        crawl.copy_bounded(a, Path(d) / "b", keep=100)
        got = (Path(d) / "b").read_bytes()
        crawl.copy_bounded(a, Path(d) / "c")
        check("...and the crawl copies an oversized log as its head and tail",
              (got[:1], got[-1:], len(got) < 200, (Path(d) / "c").read_bytes() == a.read_bytes()),
              (b"S", b"E", True, True))


@tier("anywhere")
def check_a_framework_release_reaches_the_guest_only_at_the_last() -> None:
    """A guest -release override sees the frameworks' last release, not every one.

    A guest view may clear its C++ controller in -release. iOS 27's UIKit
    released one such view 276 times after the controller was set, and the next
    button press called into nil.
    """
    print("\na framework release reaches the guest's override only at the last")
    src = read_source("core/src/bridge/objc_bridge.mm")
    body = src[src.index("void trampolineCall(ffi_cif* cif, void* ret, void** avalues, Trampoline* t) {"):]
    arm = body[:body.index("uint8_t known = t->polyfill.load")]
    i = arm.find('t->selector == "release" && !object_isClass(self_obj)')
    rest = arm[i:]
    check("a release that is not the last counts down natively and returns",
          (i >= 0, "if (count > 1 && count < (NSUInteger(1) << 30)) {" in rest,
           "class_getMethodImplementation(native, release_sel))(" in rest),
          (True, True, True))
    check("...only where the class keeps the native -retain",
          "class_getMethodImplementation(cls, retain_sel) ==" in rest, True)


@tier("anywhere")
def check_fast_enumeration_keeps_the_guests_pointers() -> None:
    """A continuing -countByEnumeratingWithState: call sees the guest's own pointers.

    The caller is handed host pointers in itemsPtr and mutationsPtr. Narrowed
    on the next call, they are nothing the guest wrote. JSONKit sets itemsPtr
    only when `state` is zero, so its keys were read back from the narrowed
    host pointer: nil, and a guest's -addEntriesFromDictionary: raised "key
    cannot be nil" during its launch.
    """
    print("\nfast enumeration keeps the guest's pointers")
    src = read_source("core/src/bridge/objc_bridge.mm")
    i = src.index('t->selector == "countByEnumeratingWithState:objects:count:") {')
    into = src[i:src.index("std::vector<uint32_t> core(words.begin(),", i)]
    check("a continuing call is given back what the guest left",
          ("src[1] == reinterpret_cast<unsigned long>(fe_items_dst)" in into,
           "fe_state + 4, it->items == it->lent ? fe_items : it->items);" in into,
           "if (src[0] == 0) {" in into),
          (True, True, True))
    out = src[src.index("    if (fe_state) {\n        unsigned long* dst"):]
    out = out[:out.index("dst[1] = reinterpret_cast<unsigned long>(fe_items_dst);")]
    check("...which is recorded before the caller's copy is rewritten",
          "it->items = b->memory().read<uint32_t>(fe_state + 4);" in out, True)
    # The state is a struct pointer as well, and the generic struct bounce
    # copied its untouched cell over the arm's answer: mutationsPtr null
    # (a guest's MOBFJDictionary under -initWithDictionary:).
    back = src[src.index("    for (const StructBounce& sb : struct_bounces) {"):]
    back = back[:back.index("\n    }\n")]
    check("...and the struct copy-back leaves an argument an arm replaced",
          ("if (sb.word >= words.size() || words[sb.word] != sb.cell) continue;" in back,
           "struct_bounces.push_back({i, words.size(), cell, fields, std::move(lent)});" in src,
           src.index("    if (fe_state) {\n        unsigned long* dst") <
           src.index("    for (const StructBounce& sb : struct_bounces) {")),
          (True, True, True))


@tier("anywhere")
def check_coder_values_cross_in_a_cell() -> None:
    """A guest coder's value primitive is handed a cell, not a null.

    -[NSCoder decodeObject] passes the address of its own local to
    -decodeValueOfObjCType:at:, and a host address went to the guest as null:
    a guest unarchiver wrote its decoded value to address zero.
    """
    print("\nNSCoder values from the guest")
    src = read_source("core/src/bridge/objc_bridge.mm")
    fn = src[src.index("void trampolineCall(ffi_cif* cif, void* ret, void** avalues, Trampoline* t) {"):]
    setup = fn[fn.index("struct CoderValue {"):fn.index("// -getObjects:range: is the same bounce")]
    check("the value primitives get a guest cell in place of the caller's address",
          ['t->selector == "decodeValueOfObjCType:at:"' in setup,
           't->selector == "encodeValueOfObjCType:at:"' in setup,
           "words[3] = cell;" in setup],
          [True, True, True])
    check("...a cell of the call's own, because decoding an object decodes its values",
          ("const uint32_t cell = loan.take(16);" in setup, "static thread_local" in setup),
          (True, False))
    back = fn[fn.index("if (coder.decode && coder.cell) {"):]
    back = back[:back.index("lent_to_fill.giveBack();")]
    check("...and a decoded object goes back to the caller as the object",
          "*static_cast<id*>(coder.dst) = v;" in back, True)


@tier("anywhere")
def check_a_root_adopted_is_not_a_disappearance() -> None:
    """Giving a guest window its root does not tell the guest it went away.

    -setRootViewController: takes every controller's view out of the window
    and GuestTransition.adoptGuestRoots puts them straight back. A guest that
    invalidates its display link in -viewWillDisappear: stood still after three
    frames. The two disappearance callbacks are held back for the length of the
    assignment.
    """
    print("\na root adopted is not a disappearance")
    chrome = read_source("ios32/GuestChrome.swift")
    i = chrome.index("static func adoptGuestRoots() {")
    adopt = chrome[i:i + 3000]
    check("the launcher brackets the guest root's assignment",
          "Ios32Runtime.quietGuestDisappearance(true)\n"
          "                    Ios32Runtime.resize(sub, to: w.bounds.size) { w.rootViewController = vc }\n"
          "                    Ios32Runtime.quietGuestDisappearance(false)" in adopt, True)
    src = read_source("core/src/bridge/objc_bridge.mm")
    check("...and the trampoline does not pass the two disappearances on meanwhile",
          ('(t->selector == "viewWillDisappear:" || t->selector == "viewDidDisappear:")' in src,
           "if (b->quietDisappearance() && !t->block && !t->function &&" in src),
          (True, True))
    runtime = read_source("core/host/guest_runtime.mm")
    check("...set through the runtime on the running session's bridge",
          "g_session->bridge->setQuietDisappearance(on);" in runtime, True)


@tier("anywhere")
def check_nearest_host_class_is_above_the_guest() -> None:
    """The host class a guest method falls back to is above every guest class.

    Key-value observing subclasses an observed object's class at run time, so
    NSKVONotifying_X is a host class under a guest one, overriding only the
    setters. Taken as "the nearest host class", its -loadView was the guest
    class's guestLoadView again: a guest that observes one of its own view
    controllers recursed until the stack ran out.
    """
    print("\nthe nearest host class")
    src = read_source("core/src/bridge/objc_bridge.mm")
    i = src.index("Class nearestHostClass(id self) {")
    body = src[i:i + 400]
    check("a guest class further up forgets the host class found below it",
          "found = nullptr;" in body and "else if (!found) found = c;" in body, True)
    i = src.index("void ObjCBridge::hostInitIfRaw(")
    body = src[i:i + 1200]
    check("...and hostInitIfRaw walks the same way",
          "host = nullptr;" in body and "else if (!host) host = c;" in body, True)


@tier("anywhere")
def check_runtime_traps_are_not_spent_on_repeats() -> None:
    """The reserve of runtime traps holds a Unity 5 app, and a hook alias is one trap.

    Unity 5 fills its GLES table through dlsym, a trap per name, and the hook
    aliases took a fresh trap every time method_getImplementation was asked
    about a framework method. A guest that spends the 1024 is handed a null
    for MTLCreateSystemDefaultDevice, which Unity calls unchecked.
    """
    print("\nruntime traps")
    hdr = read_source("core/include/ios32/image.h")
    loader = read_source("core/src/image.cpp")
    objc = read_source("core/src/bridge/objc_bridge.mm")
    check("the reserve is eight thousand", "static constexpr uint32_t kRuntimeTraps = 8192;" in hdr,
          True)
    check("...and running out of it is said",
          '"ios32: no room for a trap for %s; %zu imports, the "' in loader, True)
    check("a hook alias is named after itself, so the same alias is the same trap",
          'const std::string trap = "_ios32_msgorig_" + known->second;' in objc
          and "if (fresh) {" in objc, True)
    # On the class that holds the method: a guest may ask its UIView subclass
    # for -dealloc and hook UIView with the answer, and an alias on the subclass
    # is then a selector every other view's teardown re-sends and lacks.
    fn = objc[objc.index("uint32_t ObjCBridge::displacedImplementation("):]
    fn = fn[:fn.index("\n}\n")]
    walk = fn.index("class_getInstanceMethod(up, sel) == prior")
    check("a hook alias goes on the class that holds the method",
          ("holder = up;" in fn, walk < fn.index("const auto key = std::make_pair((const void*)target")),
          (True, True))


@tier("anywhere")
def check_refused_add_leaves_the_table() -> None:
    """A class_addMethod the class refuses leaves guest_imps_ as it was.

    The commonest swizzle adds first and, refused, calls
    method_setImplementation and keeps its answer as the original. That
    answer reads guest_imps_ first, and the refused add had already written
    the replacement there: a guest's hook of -[UIView setNeedsDisplay] was
    handed itself and recursed until the stack ran out.
    """
    print("\na refused class_addMethod")
    src = read_source("core/src/bridge/objc_bridge.mm")
    fn = src[src.index("bool ObjCBridge::addGuestMethod(void* target_v"):]
    fn = fn[:fn.index("\n}\n")]
    refused = fn[fn.index('NSLog(@"ios32: cannot add %s to %s (%s)"'):]
    refused = refused[:refused.index("return false;")]
    check("the refusal puts back the entry it found",
          "if (had_imp) guest_imps_[key] = old_imp;" in refused and
          "else guest_imps_.erase(key);" in refused, True)
    check("...and the block beside it",
          "if (had_block) guest_imp_blocks_[key] = old_block;" in refused, True)
    check("...having read both before writing either",
          fn.index("const bool had_imp") < fn.index("guest_imps_[key] = imp;"), True)
    # And a replacement that does install is put back with the session: an
    # SDK's +[UIViewController allocWithZone:] outlived its guest's session and
    # the launcher's own hosting controller came back nil.
    install = fn[fn.index("const auto install = [&] {"):]
    install = install[:install.index("};")]
    check("a replaced framework method is written down for the shutdown to put back",
          "noteDisplaced(target, (const void*)sel, (void*)method_getImplementation(m));" in install
          and install.index("noteDisplaced") < install.index("class_replaceMethod"), True)
    check("...and so is an inherited one an addition stands in front of",
          "if (inherited) noteDisplaced(target, (const void*)sel, (void*)inherited);" in install, True)
    check("...and installed again when a later session re-aims its trampoline",
          "class_replaceMethod(target, sel, (IMP)known->second->code," in fn, True)
    # And an add is refused outright for a selector the class implements
    # itself, before the realm's trampoline for it can be re-aimed: Soomla's
    # swizzle of -[AppsFlyerTracker setDelegate:] took the "added" branch and
    # the guest's first setDelegate: called itself off the main stack.
    check("an add of a method the class implements is refused before anything moves",
          "bool own = had_imp;" in fn and "if (own) return false;" in fn
          and fn.index("if (own) return false;") < fn.index("guest_imps_[key] = imp;"), True)
    check("...including a framework method the realm has a trampoline beside",
          "method_getImplementation(list[i]) != (IMP)realm_t->second->code;" in fn, True)
    # A class method's owner is the metaclass, and a metaclass is its own:
    # New Relic asks class_getClassMethod of objc_getMetaClass(...), and the
    # original IMP it saved came back zero.
    # A relaunch starts a guest class's own methods from their own trampolines:
    # a previous session's exchange stays on the host methods otherwise, while
    # guest_imps_ starts over, and a guest's second launch recursed.
    reg = src[src.index("int ObjCBridge::addGuestMethods(void* cls_v"):]
    reg = reg[:reg.index("\n}\n")]
    check("a relaunch puts a class's own exchanged methods back on their trampolines",
          "} else if (Method had = class_getInstanceMethod(target, sel);" in reg
          and reg.index("} else if (Method had = class_getInstanceMethod(target, sel);")
          < reg.index("++trampolines_;"), True)
    check("a class method asked of a metaclass is owned by that metaclass",
          "method_owner_[m] = class_method && !class_isMetaClass((Class)cls)" in src, True)
    # And NSStringFromClass(nil) is nil, which a superclass walk ends on.
    i = src.index('if (sym == "_NSStringFromClass") {')
    check("NSStringFromClass of nil answers nil before asking what it is",
          src.index("if (!cpu.r[0]) {", i) < src.index("Class c = (Class)objectFor(cpu.r[0]);", i),
          True)


@tier("anywhere")
def check_a_method_added_without_types() -> None:
    """A method the guest adds with no encoding is given one from its class.

    class_addMethod takes NULL types, and a resolver that synthesises accessors
    passes it: a guest's protocol buffers add every setter in
    +resolveInstanceMethod: that way. With no encoding there was no trampoline,
    class_addMethod answered NO, and the setter was an unknown selector.
    """
    print("\na method added without types")
    src = read_source("core/src/bridge/objc_bridge.mm")
    fn = src[src.index("std::string encodingFromShape(Class target, const char* name) {"):]
    fn = fn[:fn.index("\n}\n")]
    check("an accessor's encoding is its property's type",
          'if (!t.empty()) return "v@:" + t;' in fn and "class_getProperty(target, prop)" in fn, True)
    check("...an object's declared class is not part of it",
          'if (t.size() > 1 && t[0] == \'@\' && t[1] == \'"\') t = "@";' in fn, True)
    check("...and anything else is objects throughout",
          'return "@@:" + std::string(colons, \'@\');' in fn, True)
    check("addGuestMethod asks for it only where neither side gave one",
          "if (t->encoding.empty()) t->encoding = encodingFromShape(target, name);" in src, True)


@tier("anywhere")
def check_callback_trace_is_per_selector() -> None:
    """One selector cannot spend the whole callback budget.

    The native -> guest trace was bounded at four hundred calls in total, and
    on a phone that is not enough to reach anything a person does. A guest that
    makes itself the accelerometer's delegate is sent
    accelerometer:didAccelerate: sixty times a second from the moment it starts
    -- a simulator has no accelerometer and never sends one. In the device log
    this was written for, that one selector took 174 of the 400 lines and the
    budget was spent at the same second the menu finished appearing: every
    callback a person could then cause was invisible.

    The log said nothing about the taps and was read as saying the taps did
    nothing, which cost a round trip and a wrong conclusion about a fix that
    was in the build all along.

    So a selector already said eight times stops spending the budget and one
    nobody has seen still gets its line however late it comes. Keyed by class
    and selector together, for the reason the line itself is: two of a guest's
    classes implement touchesEnded:withEvent:, and which one UIKit picked is
    the whole question when a button stops working.
    """
    src = read_source("core/src/bridge/objc_bridge.mm")
    fn = src[src.index("bool sayTrampolineCall(uint64_t seq, const char* key) {"):]
    fn = fn[:fn.index("\n}\n")]
    check("the first four hundred are said whatever they are",
          "if (seq <= trampolineLogLimit()) return true;" in fn, True)
    check("...then eight of any one selector",
          "]++ < 8" in fn, True)
    check("...with a ceiling, because many selectors is a different failure",
          "trampolineLogLimit() * 10" in fn, True)
    check("...and IOS32_TRACE still raises the whole thing",
          "traceLimit() > 3000" in fn, True)
    check("...under a lock, because a trampoline runs on any thread",
          "std::lock_guard<std::mutex>" in fn, True)
    # The key is class and selector, and the return line shares the call's
    # answer so a return never appears without its call.
    call = src[src.index("uint64_t seq = ++g_trampoline_calls;"):]
    call = call[:call.index("\n    // Native (AAPCS64) arguments in")]
    check("the key names the class as well as the selector",
          "std::string(self_cls) + \" \"" in call, True)
    ret = src[src.index('NSLog(@"ios32: <- guest %s = %#llx"') - 200:]
    check("...and the return is said exactly when the call was",
          "if (say) {" in ret[:400], True)

    # The touch dump says whether a control is disabled. A disabled control is
    # drawn and takes nothing, which is the exact shape of the report.
    dump = src[src.index("__block void (^walk)(UIView*, int) = ^(UIView* v, int d) {"):]
    dump = dump[:dump.index("for (UIView* c in v.subviews) walk(c, d + 1);")]
    check("the touch dump says when a control is disabled",
          "(disabled)" in dump and "isKindOfClass:[UIControl class]" in dump, True)


@tier("anywhere")
def check_a_block_is_called_the_way_the_caller_calls_it() -> None:
    """A block's own signature was written for a 32-bit runtime.

    The descriptor carries what the guest's compiler wrote, and that compiler
    had NSUInteger at four bytes: NSRange is {_NSRange=II} there and
    {_NSRange=QQ} here. On arm64 the first is one register and the second is
    two, so every argument after such a struct arrives from a register nobody
    is reading -- and Foundation calls the block with today's ABI whatever the
    block believes about itself.

    -[NSData enumerateByteRangesUsingBlock:] is the case. It hands a block
    (const void *bytes, NSRange, BOOL *stop); `stop` came out of the register
    holding the range's *length*, 19, and the trampoline dereferenced it -- a
    fault in the host with the guest nowhere in the report, on a dispatch
    worker, inside memmove.

    So the signature this side knows wins over the one the block carries, and
    a block out parameter is only written through when the word really is an
    address. The second is the general half: a signature that disagrees with
    its caller by one register does not announce itself, and nothing
    legitimate lives in the first page.
    """
    src = read_source("core/src/bridge/objc_bridge.mm")
    known = src[src.index("const char* blockSignatureFor(const char* selector)"):]
    known = known[:known.index("\n}\n")]
    check("the byte-ranges block is described in the host's own widths",
          '{"enumerateByteRangesUsingBlock:", "v@?^v{_NSRange=QQ}^c"}' in known,
          True)
    # A guest's unsigned block for NSNotificationCenter went over
    # as nil. Every shape in the table is a return type and then the block
    # itself, and a selector is listed once.
    rows = re.findall(r'\{"([^"]+)",\s*"([^"]+)"\}', known)
    check("an unsigned observer block has a shape, and every shape is well formed",
          (dict(rows).get("addObserverForName:object:queue:usingBlock:"),
           all(re.match(r"^[vcq]@\?", sig) for _, sig in rows),
           len(rows) == len({sel for sel, _ in rows})),
          ("v@?@", True, True))
    make = src[src.index("    // What the *caller* will pass, before what the block says"):]
    make = make[:make.index("\n    const bool hold_only = signature.empty() && hold;")]
    check("...and what this side knows is asked first",
          make.index("blockSignatureFor(selector)")
          < make.index("kBlockHasSignature"), True)
    check("...leaving the block's own for everything nothing was said about",
          "signature.empty() && (flags & kBlockHasSignature)" in make, True)
    out = src[src.index("uint32_t cell = blockOutSlot(*b, *t, i);"):]
    out = out[:out.index("continue;")]
    check("an out parameter is written through only where it is an address",
          "reinterpret_cast<uintptr_t>(p) >= 0x1000" in out, True)


@tier("anywhere")
def check_turn_offered_on_traps() -> None:
    """A callback that only traps still stands aside.

    callGuest runs the guest in slices. When a slice runs out it offers the
    turn, so a framework thread waiting to deliver a callback gets in within a
    few milliseconds. When the slice ends in an import trap it does not: it
    answers the trap and runs another slice, and a guest that traps on every
    few instructions never reaches a slice limit at all.

    An il2cpp loading screen is exactly that callback. il2cpp implements a C#
    `finally` by throwing a C++ exception and catching it one frame up, so the
    screen runs at a million traps a heartbeat and repaintDisplayLink held the
    guest for ten seconds without once offering it. What was waiting was
    NSURLConnection: connection:didReceiveResponse:, connection:didReceiveData:
    and connectionDidFinishLoading: were all declined in the same second. The
    download the loading bar was waiting on had finished and the guest never
    heard about it.

    dispatch() cannot make the offer itself -- it holds the bridge, and
    handing the turn to a thread that would then block on that lock is not a
    hand-over. The trap loop in callGuest is past the section and is where it
    goes.
    """
    src = read_source("core/src/bridge/objc_bridge.mm")
    # The loop every call runs and the end of a slice it calls, whole, not a
    # count of characters: a few lines added above the offer once pushed it
    # out of a window of 24000 and failed this.
    at = src.index("void ObjCBridge::atGuestSliceEnd(")
    body = src[at:src.index("\n}\n", src.index("StopReason ObjCBridge::runGuestCall("))]

    check("the slice limit still offers the turn",
          body.count("offerGuestTurn()") >= 1, True)
    check("and so does the trap that ends a slice",
          "(++dispatch_traps & (kDispatchPump - 1)) == 0" in body, True)
    # The trap-loop offer asks for the turn alone. Pumping the guest's own
    # threads is the expensive half and belongs at a slice boundary, not on a
    # path that runs hundreds of thousands of times a second.
    check("the trap-loop offer does not pump",
          "offerGuestTurn(/*pump=*/false)" in body, True)
    # Both sites have to put the context back: whoever was let in ran a
    # callback of its own through the same field.
    # And it puts `current_` back only when somebody else really ran.
    # `current_` is shared bridge state naming the interpreter a re-entrant
    # call continues on: writing it after a handover is right, and writing it
    # when nothing handed over is one host thread stamping its answer over
    # another's, from outside the section.
    check("the context is put back only after a real handover",
          "if (offerGuestTurn(/*pump=*/false)) {" in body, True)
    # And the offer is not made from inside the bridge's own section, which
    # is why dispatch() does not make it.
    # From the front door, which writes down what an import's name says the
    # guest owns, through the body that answers it.
    dispatch_at = src.index("BridgeResult ObjCBridge::dispatch(")
    body_at = src.index("BridgeResult ObjCBridge::dispatchBody(")
    dispatch_body = src[dispatch_at:body_at + 12000]
    check("dispatch does not offer while it holds the bridge",
          "offerGuestTurn()" not in dispatch_body, True)


@tier("local")
def check_block_copies() -> None:
    """What a native block the bridge builds still stands for later on.

    A guest block is a literal in a frame, and a framework given one calls it
    whenever it likes. Twice on a phone that was long after the frame had been
    handed to the next callback: a share sheet sent a message to what the frame
    then held twelve milliseconds later, and three handlers came back from Game
    Center after six hundred and read their captured self as a small number,
    which took the process down inside libobjc. So the literal is moved onto
    the guest heap when the wrapper is built.

    Both halves are pinned here, because either alone is a bug: the copy has to
    outlive the frame, and there has to be one copy per wrapper rather than one
    per call -- a block handed over every frame would otherwise spend the heap.
    """
    print("\nguest block literals")
    r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", "--blocks"],
                       capture_output=True, text=True)
    if r.returncode != 0:
        raise SystemExit(f"m32run --blocks failed:\n{r.stdout}\n{r.stderr}")
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout + r.stderr)

    m = re.search(r"handler at (0x\w+) captured (0x\w+), body (0x\w+), "
                  r"on the heap (\w+)", out)
    check("a handler built in a frame is wrapped", bool(m), True)
    if not m:
        return
    frame, body = int(m.group(1), 16), int(m.group(3), 16)
    check("the wrapper does not stand for the frame", body != frame, True)
    check("what it stands for is on the object heap", m.group(4), "yes")

    # The frame written over, which is the whole of what went wrong.
    reused = re.search(r"frame reused: literal now (0x\w+), body still (0x\w+)", out)
    check("the frame really was reused", reused.group(1), "0xa5a5a5a5")
    check("the copy outlives the frame", reused.group(2), "0x1111")

    # The same call site with different captures is two blocks, not one block
    # twice. A guest builds a sheet's actions in a loop -- one invoke, a
    # different capture each time round -- and while the wrapper was shared and
    # its copy refreshed, both UIAlertActions stood for the last block built:
    # the first button did what the second does.
    again = re.search(r"wrapped again: same wrapper (\w+), same body (\w+), "
                      r"second body holds (0x\w+), first body still holds (0x\w+)",
                      out)
    check("two live blocks from one call site get a wrapper each",
          again.group(1), "no")
    check("and a copy each", again.group(2), "no")
    check("the second holds its own captures", again.group(3), "0x2222")
    check("and the first one's holder does not notice", again.group(4), "0x1111")
    # Bounded, because a wrapper costs a closure and a copy and nothing frees
    # either. A site that hands a block over every frame shares again past the
    # bound, which is what every holder saw before this.
    capped = re.search(r"wrappers per site: shared again after (\d+)", out)
    check("wrappers per call site are bounded", 0 < int(capped.group(1)) <= 40, True)

    # A frame handed to a different call site: same address, another block.
    other = re.search(r"another block there: new wrapper (\w+), body (0x\w+) "
                      r"holds (0x\w+), first body still holds (0x\w+)", out)
    check("a different block at the same address is a different block",
          other.group(1), "yes")
    check("with captures of its own", other.group(3), "0x3333")
    check("and the first block is still itself", other.group(4), "0x1111")

    # Neither of these is in a frame. Copying them would be heap spent on
    # memory nothing reuses, which is why the isa and the flags decide and not
    # the address.
    for what in ("marked global", "another isa"):
        m = re.search(re.escape(what) + r": body (0x\w+), wrapped where it lies (\w+)",
                      out)
        check(f"a block {what} is not copied", m.group(2), "yes")

    # A literal MonoTouch built itself, whose isa is the handle of the
    # __NSStackBlock class rather than the bound cell. It lives in a frame like
    # any other and is copied like one: an animation completion wrapped where it
    # lay read a reused frame's word as its GC handle.
    mono = re.search(r"a runtime's literal: a block (\w+), body (0x\w+), "
                     r"copied (\w+), holds (0x\w+)", out)
    check("a literal whose isa is the stack block class is a block",
          (mono.group(1), mono.group(3), mono.group(4)), ("yes", "yes", "0x7777"))
    check("...and the class's handle is not one",
          field(out, r"the class handle itself a block: (\w+)", str), "no")


@tier("mac")
def check_trampolines_share_their_shape() -> None:
    """Every trampoline spelled the same way shares one parsed signature.

    A trampoline is made for every method of every guest class and lives as
    long as the process, and each carried its own ArgTypes, ffi_types, field
    lists, StructTypes and cif -- some 700 bytes in eight allocations, ten
    thousand times for an app of 2012, and again for every other app played.
    """
    print("\ntrampolines share their shape")
    objc = read_source("core/src/bridge/objc_bridge.mm")
    tramp = objc[objc.index("struct Trampoline {"):]
    tramp = tramp[:tramp.index("\n};\n")]
    check("a trampoline holds a shape, not its own copy of one",
          ("const TrampolineShape* shape = nullptr;" in tramp,
           "std::vector<ArgType> args;" in tramp, "ffi_cif cif;" in tramp),
          (True, False, False))
    prep = objc[objc.index("bool prepareTrampoline(Trampoline* t, size_t least) {"):]
    prep = prep[:prep.index("\n}\n")]
    check("...found by its encoding, and the cif prepared once per shape",
          ("trampolineShape(t->encoding, w)" in prep, "ffi_prep_cif" in prep,
           "ffi_prep_closure_loc" in prep),
          (True, False, True))
    # And by the selector's widths where they are unusual: a guest's NSTimer
    # category, called from the host, was handed its NSTimeInterval as a float
    # and read its block from the word past its arguments.
    check("...with the selector's say in what a d or a q is",
          ("w.double_args = selectorTakesRealDouble(t->selector);" in prep,
           "w.double_ret = selectorReturnsRealDouble(t->selector);" in prep,
           "w.ll_args = selectorTakesRealLongLong(t->selector);" in prep,
           "w.ll_ret = selectorReturnsRealLongLong(t->selector);" in prep),
          (True, True, True, True))
    shape = objc[objc.index("const TrampolineShape* trampolineShape(const std::string& encoding, ShapeWidths w = {}) {"):]
    shape = shape[:shape.index("\n}\n")]
    check("...and the widths are part of what a shape is found by",
          ("if (w.any()) {" in shape, "shapes.find(key)" in shape,
           "buildTrampolineShape(*made, encoding, w)" in shape),
          (True, True, True))
    build = objc[objc.index("bool buildTrampolineShape(TrampolineShape& s, const std::string& encoding,\n"):]
    build = build[:build.index("\n}\n")]
    check("...with no StructTypes where there is no struct",
          "if (braces) s.struct_types = std::make_unique<StructTypes>(braces + 1);" in build,
          True)
    r = subprocess.run([str(M32RUN), "--encoding", "v12@0:4@8", "v12@0:4@8",
                        "{CGRect={CGPoint=ff}{CGSize=ff}}8@0:4"],
                       capture_output=True, text=True, timeout=30)
    check("...and a shape read twice reads the same",
          [line.split("\t")[1] for line in r.stdout.strip().splitlines()],
          ["ok ret=0 a0=4 a1=4 a2=4", "ok ret=0 a0=4 a1=4 a2=4",
           "ok ret={ffff}/16/16 a0=4 a1=4"])


@tier("anywhere")
def check_a_wait_that_outlives_its_session_answers_nothing() -> None:
    """A send that waited outside the guest and came back after its session
    ended writes nothing back and runs nothing more.

    The guest window is reserved once and every session is given the same
    addresses, so a held-back session's thread that comes back from a blocking
    call is standing in the next app's memory. A guest that sends a synchronous
    request from a thread of its own, and is stopped while it waits out its
    sixty seconds, is answered several apps later, and the launcher went down
    in that app's interpreter the same millisecond.
    """
    print("\na wait that outlives its session answers nothing")
    objc = read_source("core/src/bridge/objc_bridge.mm")
    refusal = ("if (lent.any() && shut_down_) {\n"
               "        if (raised) [raised release];\n"
               "        result.error = \"the session ended while this send waited outside the guest\";")
    check("both send paths refuse an answer that comes back to an ended session",
          objc.count(refusal), 2)
    ffi = objc[objc.index("    regainGuestTurn(lent);\n    // A send that waited outside the guest"):]
    check("...before anything is written back",
          ffi.index("if (lent.any() && shut_down_) {") < ffi.index("if (ffiwatch_hit) {"),
          True)
    loop = objc[objc.index("            BridgeResult br = dispatch(nested, nested.stopImport());"):]
    loop = loop[:loop.index("static const bool trap_offer")]
    check("and callGuest stops between the trap and the next instruction",
          "if (shut_down_) {\n                run.abandoned = true;\n                break;\n            }" in loop,
          True)


@tier("anywhere")
def check_a_dead_pointer_is_placed_by_the_fault_report() -> None:
    """A register holding an address should say which region, not just a number.

    A guest died reading a field out of an address just below where a guest
    thread's stack was allocated. Placing that number took a hand comparison
    against the stack -- and the comparison was wrong: a thread's stack_base is
    the *bottom* of its stack, so an address below it is outside, not inside.
    The heap knew what the block was the whole time and was never asked.

    So the fault report asks: the call stacks and the guest thread stacks by
    range, the object heap for shells and instances, and GuestHeap::describe
    for everything else -- which is the one that can say whether the bytes a
    dead pointer names are still handed out.
    """
    print("\na fault report places the pointers it prints")
    src = read_source("core/src/bridge/objc_bridge.mm")
    at = src.index("A dangling pointer is only readable as one")
    body = src[at:at + 16000]
    check("a guest stack is tested from its base upwards",
          "v < bottom ||" in body
          and "v >= bottom + kGuestThreadStackSize" in body, True)
    check("the malloc heap is asked what the address is",
          "libc_.heap().describe(v)" in body, True)
    check("...and whether it still adds up",
          "libc_.heap().selfCheck()" in body, True)
    # And the address the fault was actually on, which used to be left to
    # whichever register happened to hold it. A register the loop cannot place
    # is passed over in silence, which is right for a register -- there are
    # thirteen of them and most mean nothing -- and wrong for this one: a
    # guest died touching an address that was in r11 with not a word about it,
    # and "the describer said nothing" read exactly like "nobody asked". It
    # answers for every address now, including the one that says the arena does
    # not begin where the range test assumed.
    check("...and the address the fault was on is placed, always",
          'named += ", the address it touched" + place;' in body, True)
    check("...with the region named when the heap cannot place it",
          "is in the malloc arena, in front of its first block" in body
          and "is not mapped at all" in body, True)
    # And the one address that is not a region at all: the word the loader
    # fills the null page with, plus an offset. See
    # check_a_field_of_a_null_object_is_named, which runs it.
    check("...and the null page's poison word is named for what it is",
          "} else if (isNullPoison(a)) {" in body
          and "is the null page's poison word + %#x: a field of a " in body
          and body.index("} else if (isNullPoison(a)) {") < body.index("Loader::isTrap(a)"),
          True)
    heap = read_source("core/src/bridge/libc_bridge.mm")
    body = heap[heap.index("std::string GuestHeap::describe"):][:3000]
    check("describe separates live from freed",
          "is in a live block" in body and "is in freed heap" in body
          and "is in a freed block still held back" in body, True)
    body = heap[heap.index("std::string GuestHeap::selfCheck"):][:2000]
    check("selfCheck counts every block, not only the live ones",
          "for (const auto& f : free_)" in body
          and "for (const auto& q : quarantine_)" in body, True)


@tier("local")
def check_a_field_of_a_null_object_is_named() -> None:
    """A load from the null page faults where it is, by every form of load, as on a device.

    On an iPhone 5 the null page is __PAGEZERO and a read of it is SIGSEGV at
    the load. The host's page is 16 KB on a Mac, so where an image's first
    segment starts at 0x1000 the host page under it maps the null page too:
    the loader fills that part with 0xdead0000, which is what the bridge's
    own reads find there, and a guest load used to read it and go on -- or
    die one dereference later, "touching 0xdead0008", which named neither the
    object that was null nor the load that read it. It faulted where it is
    only for a guest that installed Mono's pair of handlers, or under
    IOS32_NULL_PAGE_FAULTS=1. Now every guest load from the null page faults
    at the load, whatever the host's page: the ten loads of one or two
    registers, LDM, the exclusives, VLDR, VLDM, NEON's, and TBB and TBH, in
    the interpreter (before anything is read) and in a block of the JIT's (a
    guard of two words in front of each); and the fault goes to the guest's
    SIGSEGV handler where it has one, as any fault does.

    m32run --nullfield runs both of the old loads with r0 = 0 -- `ldrb r3,
    [r0, #0x16e]`, and `ldr r0, [r0, #4]` followed by `ldrb r0, [r0, #8]` --
    and `mov r0, #0 ; mov r2, #1 ; <load from r0> ; mov r0, r2 ; bx lr` for
    each form: with nobody to answer the fault, and as a callback with a
    SIGSEGV handler of the guest's own that sets r2 to 42 in its context and
    moves the pc past the load. By the interpreter, and by m32run-jit with
    IOS32_ENGINE=jit, whose blocks have the guard. It needs an image that
    starts at 0x1000, so that the host's page drags the null page in under
    it; one that starts on a host page has no null page to read and faults
    there already.
    """
    print("\na field of a null object is named")
    image = fixture_image("starts_at_0x1000")
    if not image.exists():
        check("the null-field probe's app is staged", False, True)
        return

    def run(binary, engine=None):
        env = {k: v for k, v in os.environ.items() if k not in ("IOS32_NULL_PAGE_FAULTS", "IOS32_ENGINE")}
        if engine:
            env["IOS32_ENGINE"] = engine
        r = subprocess.run([str(binary), str(image), "--classes", "0", "--nullfield"],
                           capture_output=True, text=True, env=env, timeout=600)
        if r.returncode != 0:
            raise SystemExit(f"{binary.name} --nullfield failed:\n{r.stdout}\n{r.stderr}")
        return re.sub(r"\033\[[0-9;]*m", "", r.stdout), re.sub(r"\033\[[0-9;]*m", "", r.stderr)

    def sayer(out: str):
        def said(prefix: str):
            m = re.search(r"(?m)^  " + re.escape(prefix) + r"(.*)$", out)
            return m.group(1).strip() if m else None
        return said

    def place(died):
        # The pc is wherever the probe put its code; the rest is the claim.
        return re.sub(r"^0x[0-9a-f]+ ", "", died or "")

    flag = ("arm ldrb r3, [null, #0x16e]: ", "thumb ldrb r3, [null, #0x16e]: ")
    follow = ("arm ldr r0, [null, #4] then ldrb r0, [r0, #8]: ",
              "thumb ldr r0, [null, #4] then ldrb r0, [r0, #8]: ")
    # Each form, the load's place in its routine and the address it asks for.
    forms = [("arm ldr r2, [r0, #0x10]", 8, "0x10"), ("arm vldr d0, [r0, #0x10]", 8, "0x10"),
             ("arm ldm r0, {r2, r3}", 8, "0"), ("arm ldrd r2, r3, [r0, #0x10]", 8, "0x10"),
             ("arm vldmia r0, {d0, d1}", 8, "0"), ("arm vld1.64 {d0}, [r0]", 8, "0"),
             ("arm ldrex r2, [r0]", 8, "0"), ("thumb ldr r2, [r0, #0x10]", 4, "0x10")]
    out, _ = run(M32RUN)
    said = sayer(out)
    check("the staged image has a null page the host maps, poisoned for what the bridge reads of it, and a guest's "
          "load from it faults with no switch in the environment",
          (said("the null page is "), said("a load from the null page faults where it is: ")),
          ("poisoned", "yes"))
    check("a byte of a null object faults at the null object's field, where a device's did",
          tuple(said(f) for f in flag), ("is a guest memory fault touching 0x16e",) * 2)
    check("...and the pointer's load faults before there is anything to follow",
          tuple(said(f) for f in follow)
          + (said("the report says: "), place(said("died: "))),
          ("is a guest memory fault touching 0x4",) * 2
          + ("the address it touched is the null page", "touching 0x4"))
    check("every form of load from the null page faults at the load itself, at the address it asked for",
          [said(f"the null page, {name}: ") for name, _, _ in forms],
          [f"is a guest memory fault at +{at:#x} touching {addr}" for _, at, addr in forms])
    told = [f"returns 0x2a; the handler ran 1 time, told signal 11 code 2 si_addr {addr} fsr 0x7, the pc at "
            f"+{at:#x}, {'Thumb' if name.startswith('thumb') else 'ARM'}" for name, at, addr in forms]
    check("...and is handed to the guest's own SIGSEGV handler, which is told the signal, SEGV_ACCERR, the "
          "address and a translation fault, with the pc on the load and the set in the CPSR; it moves the pc on "
          "and the call goes on from its context",
          [said(f"the null page with a SIGSEGV handler, {name}: ") for name, _, _ in forms], told)

    jit_out, jit_err = run(M32RUN_JIT, "jit")
    blocks = re.search(r"the session's JIT compiled (\d+) blocks of \d+ guest instructions into \d+ bytes of code, "
                       r"and put (\d+) faults inside a block back", jit_err)
    def probe_lines(text: str) -> list[str]:
        # The probe's own lines: what comes before them is the image's and the session's, which the
        # two binaries say each their own way.
        at = text.find("== a field of a null object ==")
        return [line for line in text[at:].splitlines() if line.startswith("  ")] if at >= 0 else []
    lines, jit_lines = probe_lines(out), probe_lines(jit_out)
    check("m32run-jit with the session's JIT prints the interpreter's lines, the blocks compiled and the faults "
          "of their guards put back to the load",
          (len(lines) > 20, jit_lines == lines, blocks is not None and int(blocks[1]) > 0,
           blocks is not None and int(blocks[2]) > 8),
          (True, True, True, True))

    memory = read_source("core/src/guest_memory.cpp")
    libc_h = read_source("core/include/ios32/libc_bridge.h")
    image_h = read_source("core/include/ios32/image.h")
    check("the switch is on for every guest from the start and at every reset: no environment and no handler "
          "decides it",
          ("IOS32_NULL_PAGE_FAULTS" in memory, "bool g_null_page_faults = true;" in memory,
           "    setNullPageFaults(true);\n" in memory, "setNullPageFaults(" in libc_h,
           "IOS32_NULL_PAGE_FAULTS=1" in (ROOT / "docs" / "debugging.md").read_text()),
          (False, True, True, False, False))
    check("one test says what a poisoned address is, for every line that prints one",
          ("constexpr bool isNullPoison(uint32_t a) { return (a & 0xFFFF0000u) == kNullPoison; }"
           in image_h,
           [rel for rel in ("core/src/bridge/objc_bridge.mm", "core/host/guest_runtime.mm",
                            "core/host/m32run.cpp")
            if "nullPoisonNote(" not in read_source(rel)]),
          (True, []))


@tier("anywhere")
def check_a_block_is_asked_before_a_class() -> None:
    """`[block copy]` is answered before the receiver is asked what class it is.

    A stack literal's address is its frame's, and a frame is reused: the same
    four bytes were an object's handle a moment ago, so the tables still answer
    for them -- with whatever that object has since become. A guest had two
    such addresses both resolving to one host pointer that was already freed,
    so the copy was refused as "receiver ... has no class this side can vouch
    for, sending copy" several times a second, and the process ended in
    objc_msgSend inside UIKit's update cycle on the pointer nobody had stopped
    handing out.

    Both halves were already written; only their order was wrong.
    """
    print("\na block is asked before a class")
    src = read_source("core/src/bridge/objc_bridge.mm")
    copy_at = src.index("A guest block sent -copy, before it is treated as an object")
    class_at = src.index("The receiver's class, read once and vouched for")
    check("the block copy comes first", copy_at < class_at, True)
    # And it is still the move, not a second copy: a literal goes to the heap
    # exactly once however many people ask for it.
    body = src[copy_at:class_at]
    check("...through blockCopyForGuest", "blockCopyForGuest(recv_handle" in body, True)
    # And on the way back in: a block-typed argument that is a stand-in for a
    # guest word is that word, and never a host block to be copied. A guest sent
    # its copied block through performSelector:onThread:withObject:, which types
    # it as an id, and its method received the stand-in.
    tramp = src[src.index("The block travelling back the way it came"):]
    tramp = tramp[:tramp.index("b->guestBlockForNative(blk")]
    check("...and a stand-in arriving as a block is the guest's own word",
          "if (uint32_t word = blk ? b->swiftObjectOf(blk) : 0) {" in tramp, True)


@tier("anywhere")
def check_a_block_as_an_id_is_its_wrapper_everywhere() -> None:
    """A guest block where an id goes is its native wrapper on every path.

    A guest hands NSTimer a copied block as the userInfo through the invocation
    path, which passed the raw block once objectFor stopped making block
    literals the opaque stand-in; the timer's retain took the launcher.
    """
    print("\na block as an id is its wrapper everywhere")
    src = read_source("core/src/bridge/objc_bridge.mm")
    inv = src[src.index("        if (t.is_object || t.is_opaque) {\n            uint32_t obj_raw = nextWord();"):]
    inv = inv[:inv.index("[inv setArgument:&obj atIndex:i];")]
    check("the invocation path wraps a block argument",
          "if (void* w = blockFor(obj_raw, sel_getName(sel), /*hold=*/true)) obj = w;" in inv, True)
    # A guest that observes its AVPlayer sends
    # -addPeriodicTimeObserverForInterval:queue:usingBlock: this way, and
    # AVFoundation retained the main-queue token as base + address.
    check("...and hands a framework the real queue behind a dispatch queue token, "
          "as the ffi path does",
          ("if (t.is_object && obj && !messageable(obj)) {\n"
           "                if (void* q = hostQueueFor(obj_raw)) obj = q;" in inv,
           "if (void* q = hostQueueFor(static_cast<uint32_t>(raw))) {" in src),
          (True, True))
    tramp = src[src.index("void trampolineCall(ffi_cif* cif, void* ret, void** avalues, Trampoline* t) {"):]
    check("...and a trampoline wraps a block the guest answers as an id",
          "if (void* w = b->blockFor(static_cast<uint32_t>(raw), t->selector.c_str()))" in tramp, True)
    check("...and collections and invocation arguments the guest builds do too",
          (src.count("id o = (id)objectOrBlockFor(memory_.read<uint32_t>(g_objects + i * 4));"),
           src.count("id obj = (id)objectOrBlockFor(w);"),
           src.count("void* obj = t.is_object ? objectOrBlockFor(word) : objectFor(word);")),
          # The second of the two is a list that ends at nil. See kNilTerminated.
          (1, 2, 1))


@tier("anywhere")
def check_a_block_copy_is_reused_only_when_its_captured_literals_are_unchanged() -> None:
    """A literal built again at the same address is a new block if what it captured changed.

    A block that captured another literal names it by its frame address, the
    same each time the same code builds the pair. A guest's -map: on NSArray
    wraps the caller's block in a block of its own, and the copy cached for the
    first map was handed back for the second: its inner block was the first
    map's. A cache hit now needs every nested literal unchanged as well.
    """
    print("\na block copy is reused only when its captured literals are unchanged")
    src = read_source("core/src/bridge/objc_bridge.mm")
    body = src[src.index("bool ObjCBridge::blockCopyForGuest(uint32_t addr, uint32_t* out, bool told_a_block) {"):]
    body = body[:body.index("bool ObjCBridge::isGuestBlockLiteral")]
    check("the hit walks the nested literals, and the record keeps them",
          ("for (uint32_t n : k.nested)" in body,
           "unchanged(addr, 0)" in body,
           "if (w != addr && stackBlockSize(w)) kept.nested.push_back(w);" in body),
          (True, True, True))
    hdr = read_source("core/include/ios32/objc_bridge.h")
    check("...and the record has room for them",
          "std::vector<uint32_t> nested;" in hdr[hdr.index("struct GuestBlockCopy {"):][:600], True)
    # And the __block variables, which the frame rebuilds at the same address
    # too: a guest's main-queue helper ran the first call's copy again on the
    # struct it had already emptied, and called nil at launch.
    check("...and a hit needs every captured __block struct still forwarding to the moved one",
          ("memory_.read<uint32_t>(frame + 4) != moved" in body,
           "kept.byrefs.push_back({w, fwd});" in body,
           "memory_.read<uint32_t>(fwd + 4) == fwd &&" in body,
           "std::vector<std::pair<uint32_t, uint32_t>> byrefs;"
           in hdr[hdr.index("struct GuestBlockCopy {"):][:1200]),
          (True, True, True, True))


@tier("anywhere")
def check_a_callback_flood_names_itself() -> None:
    """Every hundred thousandth call of one trampoline says which it is.

    The heartbeat counts callbacks and never names them. A guest can take
    millions in minutes, two new handles each, and run the guest heap out with
    nothing past the trace cap to say what was calling.
    """
    print("\na callback flood names itself")
    src = read_source("core/src/bridge/objc_bridge.mm")
    call = src[src.index("    uint64_t seq = ++g_trampoline_calls;"):]
    call = call[:call.index("    const bool say = sayTrampolineCall(seq, trace_key.c_str());")]
    check("each trampoline counts its calls and names every hundred thousandth",
          ("std::atomic<uint64_t> calls{0};" in src,
           "t->calls.fetch_add(1, std::memory_order_relaxed) + 1;" in call,
           "if (mine % 100000 == 0) {" in call),
          (True, True, True))


@tier("anywhere")
def check_a_hook_looks_past_this_sides_methods() -> None:
    """The original a guest hooks is never a method this side added.

    Every class synthesised from the guest's gets this side's -dealloc and
    +allocWithZone:. A guest asks a UIView subclass of its own for -dealloc and
    hooks UIView with the answer; the alias went onto the subclass, holder of
    guestDealloc, and UIKit's own views raised "unrecognized selector" for the
    alias in teardown.
    """
    print("\na hook looks past this side's methods")
    src = read_source("core/src/bridge/objc_bridge.mm")
    body = src[src.index("uint32_t ObjCBridge::displacedImplementation(void* target_v,"):]
    body = body[:body.index("\n}\n")]
    walk = body.index("method_getImplementation(prior) == (IMP)guestDealloc")
    check("guestDealloc and guestAllocWithZone are walked past before the holder is found",
          ("method_getImplementation(prior) == (IMP)guestAllocWithZone" in body,
           walk < body.index("Class holder = target;")),
          (True, True))


@tier("anywhere")
def check_a_displaced_dealloc_never_frees_guest_memory() -> None:
    """callDisplacedOnce does not run a framework -dealloc on a window object.

    The displaced -dealloc ends in NSObject's, which hands the block to the
    host's free. A guest object reached it while the guest could not answer,
    and malloc aborted the launcher.
    """
    print("\na displaced dealloc never frees guest memory")
    src = read_source("core/src/bridge/objc_bridge.mm")
    body = src[src.index("bool callDisplacedOnce(ObjCBridge* b, const Trampoline* t,"):]
    body = body[:body.index("\n}\n")]
    guard = body.index('if (self_obj && t->selector == "dealloc") {')
    check("a dealloc on an object in the guest window is left to be asked again",
          ("p >= base && p < base + GuestMemory::kAddressSpace) return false;" in body,
           guard < body.index("ffi_call(cif, FFI_FN(was), ret, avalues);")),
          (True, True))
    # Nor NSObject's own answer where that answer is a raise: a guest view had a
    # KVO notification routed here, and the "received but not handled" raise
    # ended the session and the launcher.
    guard = body.index("static const IMP raising[] = {")
    check("NSObject's raising defaults are refused as stand-ins, before the call",
          ("@selector(observeValueForKeyPath:ofObject:change:context:)" in body,
           "@selector(valueForUndefinedKey:)" in body,
           "@selector(setValue:forUndefinedKey:)" in body,
           guard < body.index("ffi_call(cif, FFI_FN(was), ret, avalues);")),
          (True, True, True, True))


@tier("anywhere")
def check_a_finished_session_cannot_recurse_without_end() -> None:
    """After the session, a trampoline entered inside another's answer is bounded.

    No guest code runs after the session, so nested trampolines can only come
    round through an implementation this side called for the guest -- and one
    such loop, with no refusal counted on the way down, ran a file manager's
    stop out of stack and ended the launcher.
    """
    print("\na finished session cannot recurse without end")
    src = read_source("core/src/bridge/objc_bridge.mm")
    body = src[src.index("void trampolineCall(ffi_cif* cif, void* ret, void** avalues, Trampoline* t) {"):]
    bound = body.index("if (finished_depth >= kFinishedDepth) {")
    # Only once the session is over: a live session's nesting is the call
    # slices' to bound.
    check("the bound applies only to a finished session",
          body.index("const bool finished = b && (b->isShutDown() || b->isDead());") <
          body.index("if (finished) {") < bound, True)
    check("the bound is the first thing a finished session's trampoline meets",
          (bound < body.index("NilCellGuard nil_cell;"),
           bound < body.index("if (callDisplacedOnce(b, t, self_obj, cif, ret, avalues)) return;"),
           "constexpr int kFinishedDepth = 32;" in body),
          (True, True, True))
    guard = body[bound:body.index("finished_guard.on = true;")]
    check("...answers past it as a refusal does, and says which messages made the loop",
          ("substituteAfterDeath(t->selector.c_str(), self_obj)" in guard,
           "came back into itself %d deep" in guard,
           "return;" in guard,
           "++finished_depth;" in guard),
          (True, True, True, True))
    check("...and gives its level back however the call leaves",
          "if (on) --finished_depth;" in body[:bound], True)


@tier("anywhere")
def check_a_forwarding_class_answers_its_protocols_signatures() -> None:
    """A guest-only protocol's methods have signatures for a class that forwards.

    Guest-only protocols are registered empty, so NSObject's
    -methodSignatureForSelector: finds nothing in them. A guest class may
    declare its keys in a protocol of its own and answer them in
    -forwardInvocation:; each of them was an unknown selector.
    """
    print("\na forwarding class answers its protocols' signatures")
    src = read_source("core/src/bridge/objc_bridge.mm")
    imp = src[src.index("static id guestProtocolSignature(id self, SEL _cmd, SEL want) {"):]
    imp = imp[:imp.index("\n}\n")]
    adds = src[src.index("void ObjCBridge::addGuestProtocols(void* cls_v, uint32_t ro) {"):]
    adds = adds[:adds.index("\nvoid ObjCBridge::collectProtocolSignatures(")]
    collect = src[src.index("void ObjCBridge::collectProtocolSignatures(void* cls_v, uint32_t proto, int depth) {"):]
    collect = collect[:collect.index("\n}\n")]
    check("the runtime is asked first, and only a forwarding class is answered",
          (imp.index("((id (*)(id, SEL, SEL))imp)(self, _cmd, want)") < imp.index("plain_forward)"),
           "signatureWithObjCTypes:types.c_str()" in imp),
          (True, True))
    check("...from the required, optional and inherited declarations of guest-only protocols",
          ("for (uint32_t field : {12u, 20u})" in collect,
           "memory_.read<uint32_t>(proto + 8)" in collect,
           "if (guest_only) collectProtocolSignatures(cls_v, entry, 0);" in adds,
           "(IMP)guestProtocolSignature" in adds),
          (True, True, True, True))


@tier("anywhere")
def check_every_guest_is_told_its_own_protocols() -> None:
    """A guest's classes carry the protocols they declare, whichever guest it is.

    -conformsToProtocol: tells a guest the truth only where its protocol lists
    were copied onto its classes, and a guest can need the truth to run at all:
    a delegate that asserts it conforms to a protocol of its own raises out of
    the display link when told no. One guest was once excepted by its bundle
    identifier, for a launch that died after Fabric accepted its kit -- a lazy
    static read nil through the fast path of a dispatch_once, which is what a
    once whose predicate reads done before its block has run looks like, and
    dispatch_once keeps its latecomers until the block has run now. So the
    answer is the same for every guest, and the switch alone turns it off.
    """
    print("\nevery guest is told its own protocols")
    src = read_source("core/src/bridge/objc_bridge.mm")
    fn = src[src.index("bool ObjCBridge::guestProtocolsWanted() const {"):]
    fn = fn[:fn.index("\n}\n")]
    check("whether a guest is told its protocols asks the switch and nothing about the guest",
          ('getenv("IOS32_GUESTPROTOCOLS")' in fn,
           [w for w in ("guest_bundle_path_", "guest_bundle_short_", "classPrefix()") if w in fn],
           fn.rstrip().endswith("guest_protocols_ = 1;\n    return true;")),
          (True, [], True))
    check("...and a class made for the guest is given its protocols when it is",
          "if (guestProtocolsWanted()) addGuestProtocols((void*)cls, ro);" in src, True)
    check("...and docs/debugging.md names the switch that tells none of them",
          "`IOS32_GUESTPROTOCOLS=0`" in read_source("docs/debugging.md"), True)
    # The once the excepted launch died in: latecomers wait until the block
    # has run, and only then is the predicate done.
    once = src[src.index('if (sym == "_dispatch_once" || sym == "_dispatch_once_f") {'):]
    once = once[:once.index("// ---- dispatch time")]
    check("...and a once's predicate reads done only after its block has run",
          (once.index("memory_.write<uint32_t>(pred, kOnceRunning);")
           < once.index("b.memory_.write<uint32_t>(pred, ~0u);"),
           "if (state == kOnceRunning) {" in once),
          (True, True))


@tier("anywhere")
def check_a_guest_stream_is_lent_its_buffer() -> None:
    """A framework's -read:maxLength: of a guest stream lends the guest a block that long.

    The buffer used to cross as the char* its encoding says: a copy of the
    caller's uninitialised bytes up to the first zero, which the guest then
    wrote maxLength into. AFNetworking's AFMultipartBodyStream, read by
    CFNetwork as an upload's body, wrote the body over its own isa.
    """
    print("\na guest stream is lent its buffer")
    src = read_source("core/src/bridge/objc_bridge.mm")
    body = src[src.index("const bool stream_bounce = !t->block && !ret_slot &&"):]
    loop = body[:body.index("// -read:maxLength: and -write:maxLength: of a stream of the guest's,")]
    check("both selectors, and the buffer is not read as a string first",
          ('t->selector == "read:maxLength:"' in body[:400],
           't->selector == "write:maxLength:"' in body[:400],
           "if ((stream_bounce || (to_fill && !b->memory().holds(p))) && i == 2) {" in loop,
           loop.index("if ((stream_bounce ||") < loop.index("b->guestCString(static_cast<const char*>(p))")),
          (True, True, True, True))
    arm = body[body.index("// -read:maxLength: and -write:maxLength: of a stream of the guest's,"):]
    arm = arm[:arm.index("} stream_block{b, stream_buf};")]
    check("the guest's block is the argument's length, filled for a write",
          ("stream_len = words[3];" in arm,
           "stream_buf = b->libc().heap().alloc(stream_len);" in arm,
           "if (t->selector[0] == 'w') {" in arm,
           "words[2] = stream_buf;" in arm),
          (True, True, True, True))
    check("...and given back however the call ends",
          ("~StreamBlock() { if (addr) b->libc().heap().free(addr); }" in body,), (True,))
    back = body[body.index("if (stream_buf && t->selector[0] == 'r') {"):]
    back = back[:back.index("lent_to_fill.giveBack();")]
    check("a read copies back what the guest says it read, no more than the buffer",
          ("const int32_t got = static_cast<int32_t>(raw);" in back,
           "if (got > 0) {" in back,
           "std::min<uint32_t>(static_cast<uint32_t>(got), stream_len)" in back),
          (True, True, True))
    call = body.index("b->callGuest(t->guest_imp, core, stack, &raw, &why)")
    check("the copy back is after the guest's call",
          call < body.index("if (stream_buf && t->selector[0] == 'r') {"), True)


@tier("mac")
def check_a_class_is_initialised_before_its_first_message() -> None:
    """+initialize is sent to every class, inherited or not, and is over before the next message.

    The runtime sends each class +initialize before its first message, its
    superclass's first, by an ordinary lookup: a class with none of its own is
    sent its superclass's, as itself. The bridge, which a guest's sends reach
    instead of the runtime, sent it to the classes that have the method alone.
    Google's protocol buffers register a file's extensions from the root
    class's +initialize, sent to the subclass made for the file: a map's tiles
    were refused for an extension nobody had registered.

    And a message that finds the method running on another thread waits until
    it is out. It went by, and found what the method had made so far.

    **m32run --initialises** makes such classes as an image holds them.
    IOS32_CLASS_INITIALISES=0 is the arm that has to lose all of it.
    """
    print("\na class is initialised before its first message")

    def lines(image: Path, switch: str | None) -> dict[str, str]:
        env = dict(os.environ)
        env.pop("IOS32_CLASS_INITIALISES", None)
        if switch is not None:
            env["IOS32_CLASS_INITIALISES"] = switch
        r = subprocess.run([str(M32RUN), str(image), "--classes", "0", "--initialises"],
                           capture_output=True, text=True, env=env, timeout=120)
        if r.returncode != 0:
            raise SystemExit(f"m32run --initialises failed:\n{r.stdout[-2000:]}\n{r.stderr[-2000:]}")
        out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
        out = out[out.find("a class's +initialize"):]
        return dict(re.findall(r"^  (\S.{0,40}?)\s\s+(\S.*)$", out, re.M))

    with tempfile.TemporaryDirectory() as tmp:
        image = asm_image(Path(tmp), "    .globl _f\n_f:  bx lr\n")
        on, off = lines(image, None), lines(image, "0")
    check("a leaf's first message initialises its superclasses first, and then itself",
          (on.get("the guest's first to a leaf"), off.get("the guest's first to a leaf")),
          ("Base Middle Leaf", "Base"))
    check("...once", on.get("...and any after it"), "nobody")
    check("a class with a method of its own is sent that one",
          (on.get("one with a method of its own"), off.get("one with a method of its own")),
          ("Other", "Other"))
    check("a framework's first message does the same, and the guest's after it nothing more",
          (on.get("a framework's first"), on.get("...and the guest's after it")),
          ("Asked", "nobody"))
    check("...and so for a class a framework makes below a guest's",
          on.get("a class a framework made below it"), "BelowLeaf")
    waits = ["the thread that sent the first finds", "a second one, meanwhile",
             "...by a class below it", "...and the main thread"]
    check("every thread finds what the method leaves, whoever sent the first message",
          [on.get(w) for w in waits], ["all of it"] * 4)
    check("...which the arm that does not wait does not",
          [off.get(w) for w in waits], ["all of it"] + ["half of it"] * 3)
    check("the switch is written down",
          "`IOS32_CLASS_INITIALISES=0`" in (ROOT / "docs/debugging.md").read_text(), True)


@tier("mac")
def check_a_guests_string_fills_the_callers_buffer() -> None:
    """A guest's own NSString or NSData fills the buffer a framework hands it.

    Foundation reads a string that is not its own by the methods any NSString
    may override, with a buffer on its own stack. A guest cannot write there
    and was handed null, for all of them but -getCharacters:range:, or for a
    char* a copy of the caller's uninitialised bytes up to the first zero. A
    protocol library's string, which keeps the bytes it parsed, wrote its
    text to address zero, in a map's every reply.

    **m32run --lentbuffers** makes a string and a data of the guest's whose
    methods are a guest's code, sends each from this side, and then has
    CoreFoundation read the string by itself. What a call borrows of the
    guest's heap goes back as it ends: the same calls again take nothing more.
    """
    print("\na guest's string fills the caller's buffer")
    with tempfile.TemporaryDirectory() as tmp:
        image = asm_image(Path(tmp), "    .globl _f\n_f:  bx lr\n")
        r = subprocess.run([str(M32RUN), str(image), "--classes", "0", "--lentbuffers"],
                           capture_output=True, text=True, timeout=120)
    if r.returncode != 0:
        raise SystemExit(f"m32run --lentbuffers failed:\n{r.stdout[-2000:]}\n{r.stderr[-2000:]}")
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
    out = out[out.find("a buffer a framework has a guest's string"):]
    found = dict(re.findall(r"^  (\S.{0,34}?)\s\s+(\S.*)$", out, re.M))
    check("a range of its letters, and not one past it",
          found.get("getCharacters:range:"), "cdefg.")
    check("bytes up to the buffer's length, how many, and what is left of the range",
          found.get("getBytes:maxLength:..."), "bcdefg. 1, used 6, left 7+3")
    check("...and how many alone, where there is no buffer",
          found.get("...asked only how long"), "20")
    check("a C string of the buffer's length, its end among it",
          found.get("getCString:maxLength:encoding:"), "abcde0.")
    check("the ends of a line, each a word of the caller's width, and none where none is asked",
          found.get("getLineStart:end:..."), "3 7")
    check("a data's bytes, by range and by length",
          found.get("a data's, by range and by length"), "defg. abcde.")
    check("CoreFoundation reads the string by itself",
          (found.get("CFStringGetCString"), found.get("its UTF-8 bytes")),
          ("abcdefghijklmnopqrst", "abcdefghijklmnopqrst"))
    check("...and what a call borrows goes back as it ends",
          found.get("two thousand more calls take"), "0 of the heap, 0 of the objects'")
    # The rest of the arms that lend, which no longer take from the arena
    # nothing is given back to.
    src = read_source("core/src/bridge/objc_bridge.mm")
    fn = src[src.index("void trampolineCall(ffi_cif* cif, void* ret, void** avalues, Trampoline* t) {"):]
    fn = fn[:fn.index("lent_to_fill.giveBack();")]
    check("the lists and the enumerations borrow the same way",
          (fn.count("loan.take("), "allocGuest(" in fn), (6, False))
    check("a dictionary's later spelling says how many pairs",
          't->selector == "getObjects:andKeys:count:"' in fn, True)


@tier("anywhere")
def check_rrtrace_is_behind_the_environment() -> None:
    """IOS32_RRTRACE taps a guest class's retains and releases only when it is set.

    The taps and the heap scan are a diagnostic: a class with a retain of its
    own takes the slow path for every count, and the scan locks every malloc
    zone. Nothing of either may run in a launch that did not ask.
    """
    print("\nIOS32_RRTRACE is behind the environment")
    src = read_source("core/src/bridge/objc_bridge.mm")
    made = src[src.index('class_addMethod(cls, sel_registerName("dealloc"), (IMP)guestDealloc, "v@:");'):]
    made = made[:made.index("objc_registerClassPair(cls);")]
    check("installed for a class whose name has the substring, and only then",
          ('static const char* const rrtrace = getenv("IOS32_RRTRACE");' in made,
           "if (__builtin_expect(rrtrace != nullptr, 0) && strstr(class_getName(cls), rrtrace))" in made,
           "traceRetainsOf(cls);" in made),
          (True, True, True))
    check("traceRetainsOf has no other caller",
          src.count("traceRetainsOf(cls);"), 1)
    tap = src[src.index("void traceRetainsOf(Class cls) {"):]
    tap = tap[:tap.index("\n}\n")]
    check("each tap passes the count on to the superclass's own",
          (tap.count("class_getMethodImplementation(super_cls,") == 2,
           "said.fetch_add(1) < 20000" in tap),
          (True, True))
    check("the scan is of the guest's own release, a few times, after a dismissal has had time",
          ('frames().rfind("ffi_call_SYSV < ffi_call_int < _ZN5ios3210ObjCBridge11msgSendBody", 0) == 0' in tap,
           "scans.fetch_add(1) < 6" in tap,
           "objc_initWeak(slot, me);" in tap,
           "dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC)" in tap),
          (True, True, True, True))
    scan = src[src.index("size_t findOnHeap("):]
    scan = scan[:scan.index("\n}\n")]
    check("every zone is read through a reader, locked while it is read",
          ("malloc_get_all_zones(mach_task_self(), readInProcess, &zones, &count)" in scan,
           "z->introspect->force_lock(z)" in scan,
           "z->introspect->force_unlock(z)" in scan,
           scan.index("force_lock") < scan.index("force_unlock")),
          (True, True, True, True))


@tier("anywhere")
def check_a_declined_category_answers_with_the_framework() -> None:
    """A category method declined for want of a turn answers as the framework would.

    A category on a framework class is met by every caller in the process,
    and a framework's own call arrives on whatever thread it likes. When the
    guest cannot be had in time the trampoline used to answer zero -- and
    a guest's NSString -containsString: answering NO inside ImageIO failed an
    assertion there, which took the launcher down. The method it displaced is
    on record (shutdown puts it back), so a declined call is made on that.
    """
    print("\na declined category answers with the framework")
    src = read_source("core/src/bridge/objc_bridge.mm")
    i = src.index("b->noteDeclinedCall(t->selector.c_str());")
    arm = src[i:i + 1500]
    once = src[src.index("bool callDisplacedOnce("):]
    once = once[:once.index("\n}\n")]
    check("a declined call on a displaced method is made on the method it displaced",
          "if (callDisplacedOnce(b, t, self_obj, cif, ret, avalues)) return;" in arm
          and "b->displacedImplementation((const void*)self_obj, t->selector.c_str());" in once
          and "ffi_call(cif, FFI_FN(was), ret, avalues);" in once, True)
    fn = src[src.index("void* ObjCBridge::displacedImplementation("):]
    fn = fn[:fn.index("\n}\n")]
    dead = src[src.index("if (b && (b->isShutDown() || b->isDead())) {"):]
    dead = dead[:dead.index("const uint64_t n = b->refusedAfterDeath();")]
    check("...and so is one refused because the session has ended",
          "if (callDisplacedOnce(b, t, self_obj, cif, ret, avalues)) return;" in dead, True)
    # And NSObject's questions asked of a class the guest made, answered by the
    # framework class above it. Apptimize swaps a guest's UIAlertController for
    # a runtime subclass that overrides -class; asked after the session, a
    # refusal's nil had UIKit raise that the presentation held no alert.
    intro = src[src.index("static bool isIntrospectionSelector(const char* s) {"):]
    intro = intro[:intro.index("\n}\n")]
    check("...and an object's own questions on a guest-made class get the framework's answer",
          (dead.index("if (callDisplacedOnce(b, t, self_obj, cif, ret, avalues)) return;") <
               dead.index("isIntrospectionSelector(t->selector.c_str())"),
           'while (native && strncmp(class_getName(native), "ios32_", 6) == 0)' in dead and
               "class_getInstanceMethod(native, sel)" in dead and
               "if ((void*)imp != forwarder) {" in dead and
               "ffi_call(cif, FFI_FN(imp), ret, avalues);" in dead,
           all(f'"{n}"' in intro for n in ("class", "respondsToSelector:", "isKindOfClass:",
                                            "instancesRespondToSelector:")),
           '"dealloc"' not in intro and '"init"' not in intro),
          (True, True, True, True))
    # And a method that answers a class. The corpse a refusal is owed is an
    # instance, and a guest view's +layerClass asked after the guest died came
    # back as it: UIKit allocated from it and realized an instance as a class.
    returns = src[src.index("static bool encodingReturnsAClass(const char* enc) {"):]
    returns = returns[:returns.index("\n}\n")]
    check("...and so does a method that answers a class",
          ("encodingReturnsAClass(t->encoding.c_str()))) {" in dead,
           'while (*enc && strchr("rnNoORVA", *enc)) ++enc;' in returns,
           "return *enc == '#';" in returns),
          (True, True, True))
    # And one the guest took and failed. A guest backfills NSArray -firstObject
    # as [self objectAtIndex:0]; iOS 27's UIKit asks it of empty arrays, and
    # each raise came back to UIKit as nil until the launch hung.
    i = src.index('NSLog(@"ios32: guest %s FAILED: %s", t->selector.c_str(), why.c_str());')
    failed = src[i:src.index("memset(ret, 0, ret_size);", i)]
    check("...and so is one the guest took and failed",
          "if (callDisplacedOnce(b, t, self_obj, cif, ret, avalues)) return;" in failed, True)
    # A guest's category on UINavigationBar takes over -addSubview:, and the
    # bar's own -addSubview: sends it again to the same bar. Declined again and
    # handed to the framework again, the host stack ran out.
    check("...once per object and method on a thread, so the framework's own "
          "re-send is not handed back to it",
          "in_displaced[i].self == (const void*)self_obj && in_displaced[i].t == t" in once
          and "in_displaced[displaced_n++] = {(const void*)self_obj, t};" in once
          and "--displaced_n;" in once, True)
    check("...found up the receiver's class chain, where the category was installed",
          "for (Class c = object_getClass((id)receiver); c; c = class_getSuperclass(c))" in fn, True)


@tier("anywhere")
def check_what_blocks_is_read_not_asked() -> None:
    """sendBlocksOutsideTheGuest reads its receiver's class and sends it nothing.

    It runs for every send, and it used to ask -isKindOfClass: of the
    receiver -- a message, which a guest NSProxy forwards through its own
    -methodSignatureForSelector: and -forwardInvocation:. A guest proxy
    answered no signature, and NSProxy's forwarding aborted the launcher.
    """
    print("\nwhat blocks is read, not asked")
    src = read_source("core/src/bridge/objc_bridge.mm")
    fn = src[src.index("bool sendBlocksOutsideTheGuest(id receiver, const char* sel,"):]
    fn = fn[:fn.index("\n}\n")]
    check("the receiver is never sent -isKindOfClass:", "[receiver isKindOfClass:" in fn, False)
    check("...its class is walked instead",
          "auto kind = [cls](Class want) { return classDescendsFrom(cls, want); };" in fn, True)
    # And the same rule where a guest instance is let go of: guestDealloc and
    # the teardown's view detach used to ask the dying object -isKindOfClass:,
    # which a guest NSProxy forwards too.
    dealloc = src[src.index("void guestDealloc(id self, SEL cmd) {"):]
    dealloc = dealloc[:dealloc.index("\n}\n")]
    detach = src[src.index("static void detachGuestViewForTeardown(id self) {"):]
    detach = detach[:detach.index("\n}\n")]
    owns = src[src.index("bool ObjCBridge::uikitOwnsLifetime(const void* obj) const {"):]
    owns = owns[:owns.index("\n}\n")]
    check("...nor is an object the retain path asks about",
          "isKindOfClass:touch_class" in owns or "isKindOfClass:event_class" in owns, False)
    check("...nor is a dying guest instance, in its dealloc or its teardown",
          ("[self isKindOfClass:" in dealloc, "[self isKindOfClass:" in detach), (False, False))


@tier("anywhere")
def check_a_blocks_framework_structs_are_widened() -> None:
    """A guest block's NSRange and CGFloat structs are read at today's width.

    The descriptor is the guest compiler's: {_NSRange=II}, one register on
    arm64, where Foundation passes two. A guest's
    -enumerateSubstringsInRange:options:usingBlock: block has two NSRanges and
    then `BOOL *stop`, which came out of a range's length and was written
    through. The framework's own struct names are widened in every block
    signature, the general form of the per-selector table.
    """
    print("\na block's framework structs are widened")
    src = read_source("core/src/bridge/objc_bridge.mm")
    i = src.index("static const std::pair<const char*, const char*> kFrameworkStructWidths[] = {")
    arm = src[i:i + 1400]
    check("NSRange and the CGFloat structs are widened in a block's own signature",
          '{"{_NSRange=II}", "{_NSRange=QQ}"},' in arm
          and '{"{CGPoint=ff}", "{CGPoint=dd}"},' in arm
          and "enc.replace(at, strlen(from), to);" in arm
          and "return respellFrameworkStructs(std::move(enc), true);" in arm
          and "signature = widenFrameworkStructs(std::move(signature));" in src, True)
    back = src[src.index("// Whatever the guest wrote into an out parameter, back where the caller"):]
    back = back[:back.index("if (!t->shape->ret_fields.empty()) {")]
    check("...and an out parameter is copied back only to a real address",
          "if (reinterpret_cast<uintptr_t>(p) < 0x1000 || b->memory().holds(p)) continue;" in back, True)


@tier("anywhere")
def check_a_navigation_item_echo_is_uikits() -> None:
    """A guest -navigationItem re-entered for the same controller gets UIKit's.

    iOS 27 asks for the item while the override is still setting its buttons;
    a guest's override went dozens of levels deep.
    """
    print("\na navigation item echo is UIKit's")
    src = read_source("core/src/bridge/objc_bridge.mm")
    i = src.index("struct NavItemGuard {")
    arm = src[i:i + 3600]
    check("same controller, same thread: the native class's -navigationItem answers",
          ('t->selector == "navigationItem" && !object_isClass(self_obj)' in arm,
           "std::find(inside.begin(), inside.end(), self_obj) != inside.end()" in arm,
           "class_getMethodImplementation(native, item_sel)" in arm,
           "nav_item_guard.inside = &inside;" in arm),
          (True, True, True, True))
    # UIKit's own, ahead of the native class's: a guest's category may take over
    # -[SUViewController navigationItem], whose implementation is then this very
    # trampoline, and the echo recursed until the host stack ran out.
    check("...the displaced framework implementation first, and an echo of an echo is nil",
          ('b->displacedImplementation((const void*)self_obj, "navigationItem")' in arm,
           "if (echoing > 0) {" in arm),
          (True, True))


@tier("anywhere")
def check_a_reaimed_method_is_not_looked_up_through_initialize() -> None:
    """The realm's re-aim compares IMPs without sending +initialize.

    class_getMethodImplementation initialises first, and initialising a
    metaclass looks its class up by name. With the launcher's ADBannerView
    stand-in and iAd.framework's both behind the name, that is objc's fatal
    "no class for metaclass": a guest took the launcher down while its classes
    were being built.
    """
    print("\na re-aimed method is not looked up through +initialize")
    src = read_source("core/src/bridge/objc_bridge.mm")
    a = src.index("auto known = realm.imps.find({(const void*)target, (const void*)sel});")
    body = src[a:src.index("++trampolines_;", a)]
    check("the comparison goes through class_getInstanceMethod",
          ("Method had = class_getInstanceMethod(target, sel);" in body,
           "class_getMethodImplementation(target, sel)" in body),
          (True, False))


@tier("anywhere")
def check_an_original_stops_at_the_class_that_has_one() -> None:
    """The original implementation a swizzler is told stops at the first
    class implementing the selector itself.

    ReactiveCocoa hooks -dealloc on UIView and then on UILabel; asked for
    UILabel's original it was handed UIView's hook (a block's invoke), and
    a guest's next UILabel teardown called it as a plain function.
    """
    print("\nan original stops at the class that has one")
    src = read_source("core/src/bridge/objc_bridge.mm")
    fn = src[src.index("uint32_t ObjCBridge::displacedImplementation(void* target_v, const void* sel_v,"):]
    fn = fn[:fn.index("Method prior = class_getInstanceMethod(target, sel);")]
    check("the walk returns a guest entry, or stops at a class's own method that is not this side's",
          ("own = method_getName(list[i]) == sel && imp != (IMP)guestDealloc &&" in fn,
           "if (own) break;" in fn,
           fn.index("guest_imps_.find") < fn.index("class_copyMethodList(c, &n)")),
          (True, True, True))


@tier("local")
def check_a_parent_chain_that_loops() -> None:
    """A -parentViewController chain that names a controller twice.

    A guest controller may override -parentViewController with a plain getter
    for an ivar of its own, which in 2011 was a harmless thing to write: the
    property then meant "whoever put me on screen" and nothing of UIKit's own
    walked it. Modern UIKit walks it --
    -[UIViewController _rootAncestorViewControllerInWindow:] climbs it looking
    for the window -- and takes the guest's answer as containment, so a chain
    that leads back to where it started is climbed until the stack runs out.
    The launcher died on it: EXC_BAD_ACCESS, "Could not determine thread index
    for stack guard region", sixty-odd identical UIKit frames.

    Not a depth counter, and that distinction is the whole of why the first
    attempt did nothing. The recursion is UIKit's own, on UIKit's stack: each
    -parentViewController answers and returns, and UIKit climbs from the
    answer. Nothing is ever nested, so a counter around the call reads one
    every time. What repeats is the receiver, so that is what is remembered.

    Any other question ends the walk, because UIKit asks nothing else while it
    climbs.
    """
    print("\na parent chain that loops")
    src = read_source("core/src/bridge/objc_bridge.mm")
    check("the controllers already named are remembered, not the depth",
          "static thread_local id g_parent_seen[32];" in src
          and "static thread_local unsigned g_parent_seen_n = 0;" in src, True)
    check("...the walk ends on any other question",
          "g_parent_seen_n = 0;" in src, True)
    check("...a receiver named twice answers nil",
          "if (g_parent_seen[i] == self_obj) {" in src
          and "if (again || g_parent_seen_n == 32) {" in src, True)
    # Before the turn is asked for: this answers without running guest code.
    turn = src.find("GuestTurn turn(*b,")
    seen = src.find("static bool said = false;\n            if (!said) {\n                said = true;\n                NSLog(@\"ios32: a -parentViewController chain")
    check("...and answers before the turn is asked for",
          seen != -1 and turn != -1 and seen < turn, True)

    staged = _staged("parent_getter", "check_a_parent_chain_that_loops")
    if staged:
        exe, known = staged
        import sys
        sys.path.insert(0, str(ROOT / "tools"))
        from m32.macho import MachO
        from m32.objc32 import ObjCImage
        img = ObjCImage(MachO(exe.read_bytes(), str(exe)))
        by = {c.name: c for c in img.classes}
        ad = by.get(known["controller"])
        check("the guest's controller really overrides it",
              ad is not None
              and any(m.name == "parentViewController" for m in ad.methods), True)
        check("...and really keeps an ivar of its own for it",
              ad is not None and any(i.name == known["ivar"] for i in ad.ivars),
              True)


@tier("anywhere")
def check_a_struct_pointer_is_lent_to_the_guest() -> None:
    """A struct a framework passes by pointer reaches the guest in a cell of its layout.

    -scrollViewWillEndDragging:withVelocity:targetContentOffset: hands the
    guest a CGPoint to move; the pointer arrived as null.
    """
    print("\na struct pointer is lent to the guest")
    src = read_source("core/src/bridge/objc_bridge.mm")
    tramp = src[src.index("void trampolineCall(ffi_cif* cif, void* ret, void** avalues, Trampoline* t) {"):]
    check("the cell is filled on the way in and read back on the way out",
          ("if (uint32_t cell = structOutSlot(*b, *t, i)) {" in tramp,
           "nativeStructToGuest(b->memory(), fields, static_cast<const uint8_t*>(p)," in tramp,
           "guestStructToNative(sb.fields, b->memory().host(sb.cell), static_cast<uint8_t*>(p));" in tramp),
          (True, True, True))


@tier("anywhere")
def check_an_embedded_frameworks_classes_are_initialised() -> None:
    """+initialize runs for an embedded framework's classes; not for libswift*.

    The debt was kept only below kLibraryBase, to keep libswiftCore's
    SwiftObject from being initialised out of its library's order -- which
    left every embedded framework's +initialize unrun. MagicalRecord turns its
    automatic model on there, and a guest's in-memory store raised on a nil
    model.
    """
    print("\nan embedded framework's classes are initialised")
    src = read_source("core/src/bridge/objc_bridge.mm")
    i = src.index('const bool is_initialize = class_methods && name == "initialize";')
    arm = src[i:src.index("guest_initialisers_[(const void*)cls] = imp;", i)]
    check("only the Swift runtime's libraries are left out",
          ("method_list >= kLibraryBase ? libraryHolding(method_list) : nullptr;" in arm,
           '(!lib || lib->installName().substr(0, 8) == "libswift");' in arm,
           "if (is_initialize && !swift_runtime) {" in arm,
           "if (is_initialize && method_list < kLibraryBase) {" in arm),
          (True, True, True, False))


@tier("anywhere")
def check_a_managed_object_is_core_datas_to_allocate() -> None:
    """A guest NSManagedObject subclass is allocated by Core Data, not the guest heap.

    -initWithEntity:insertIntoManagedObjectContext: replaces an instance that
    is not of the entity's dynamic subclass and frees the one it was sent; a
    block out of the guest heap aborted in libmalloc at a guest's plain alloc
    and init. A Swift class keeps its host stand-in.
    """
    print("\na managed object is Core Data's to allocate")
    src = read_source("core/src/bridge/objc_bridge.mm")
    fn = src[src.index("id guestAllocWithZone(id self, SEL cmd, void* zone) {"):]
    fn = fn[:fn.index("\n}\n")]
    check("an Objective-C managed object goes to NSManagedObject's +allocWithZone:, before the guest heap",
          ("if (!meta && managed && classDescendsFrom((const void*)cls, managed)) {" in fn,
           "class_getClassMethod(managed, @selector(allocWithZone:))" in fn,
           fn.index("classDescendsFrom((const void*)cls, managed)") < fn.index("g_bridge->allocGuest(size)")),
          (True, True, True))


@tier("anywhere")
def check_a_class_method_asked_too_early_is_answered_by_super() -> None:
    """A guest class method refused before the session is live falls back to the host superclass.

    Core Animation asks a layer subclass's +defaultValueForKey: for every
    property while the class is being registered and keeps the answers;
    a guest's layer class had every default answered nil.
    """
    print("\na class method asked too early is answered by super")
    src = read_source("core/src/bridge/objc_bridge.mm")
    i = src.index("// A class method of the guest's asked before the guest can run at")
    arm = src[i:src.index("memset(ret, 0, ret_size);", i)]
    check("only class methods, only before the guest can run, through the nearest host class",
          ('why == "no interpreter context" && self_obj &&' in arm,
           "class_isMetaClass(object_getClass(self_obj))" in arm,
           "while (up && b->isSynthesisedClass((const void*)up)) up = class_getSuperclass(up);" in arm,
           "callDisplacedOnce(b, t, self_obj, cif, ret, avalues, imp)" in arm),
          (True, True, True, True))


@tier("anywhere")
def check_a_layers_dynamic_struct_is_at_todays_width() -> None:
    """A layer's @dynamic property of a framework struct is registered at today's width.

    Core Animation makes @dynamic accessors from the property's type and knows
    a CGSize only as {CGSize=dd}; a guest layer declares a property as
    T{CGSize=ff},D and its getter never existed.
    """
    print("\na layer's @dynamic struct is at today's width")
    src = read_source("core/src/bridge/objc_bridge.mm")
    fn = src[src.index("int ObjCBridge::addGuestPropertyList(void* cls_v, uint32_t list, bool from_category) {"):]
    fn = fn[:fn.index("\n}\n")]
    check("only @dynamic properties of CALayer subclasses, only the type, through widenFrameworkStructs",
          ('std::find(keep.begin(), keep.end(), "D") != keep.end() &&' in fn,
           "classDescendsFrom((const void*)cls, layer_class);" in fn,
           'if (layer_dynamic && letters[k] == "T") keep[k] = widenFrameworkStructs(keep[k]);' in fn,
           fn.index("widenFrameworkStructs(keep[k])") < fn.index("pairs.push_back")),
          (True, True, True, True))


@tier("anywhere")
def check_a_selector_named_twice_in_one_list_keeps_its_first_entry() -> None:
    """A method list that names a selector twice keeps the first entry.

    ld64 merges a category of the same image into its class, ahead of the
    methods it replaces, and the runtime's lookup takes the first entry of a
    list. Every entry used to overwrite the one before it in guest_imps_ and
    in the realm's trampoline, so the class's own method ran instead of the
    category's: a texture cache whose category reads WebP could not read its
    images, and the guest's first scene was never made.
    """
    print("\na selector named twice in one method list keeps its first entry")
    src = read_source("core/src/bridge/objc_bridge.mm")
    adds = src[src.index("int ObjCBridge::addGuestMethods("):]
    adds = adds[:adds.index("\n}\n")]
    check("the list's selectors are remembered as they are read",
          "std::unordered_set<SEL> named;" in adds, True)
    skip = adds.index("if (!named.insert(sel).second) {")
    check("...and a second entry is passed over before anything is recorded for it",
          (skip < adds.index("guest_imps_[{(const void*)target, (const void*)sel}] = imp;"),
           "continue;" in adds[skip:skip + 400]), (True, True))


@tier("anywhere")
def check_a_guest_methods_long_longs_come_from_its_own_encoding() -> None:
    """A trampoline's 64-bit return and arguments follow the guest's encoding.

    The selector lists say "length" returns a long long (AVAudioFile), and every
    guest -length came home as r0:r1: a guest's Swift string storage answered
    68 plus the next register, and Foundation tried to allocate 2.4e18 bytes.
    On a 32-bit guest a q/Q is a long long and an NSUInteger is I.
    """
    print("\na guest method's long longs come from its own encoding")
    src = read_source("core/src/bridge/objc_bridge.mm")
    fn = src[src.index("bool prepareTrampoline(Trampoline* t, size_t least) {"):]
    fn = fn[:fn.index("\n}\n")]
    check("the guest encoding overrides the selector lists for ll_ret and ll_args",
          ("if (!t->guest_encoding.empty()) {" in fn,
           "w.ll_ret = *g == 'q' || *g == 'Q';" in fn,
           'w.ll_args = strpbrk(rest, "qQ") != nullptr;' in fn),
          (True, True, True))
    check("...and both method trampoline sites record it",
          src.count("t->guest_encoding = enc;"), 2)


@tier("anywhere")
def check_layer_accessors_are_for_categories() -> None:
    """Only a category's @dynamic layer property gets Purple Emulator's accessors.

    Given to a guest subclass's own @dynamic properties as well, they
    replaced CALayer's and, kept through -valueForKey:, recursed for a
    property whose getter is its name.
    """
    print("\nlayer accessors are for categories")
    src = read_source("core/src/bridge/objc_bridge.mm")
    fn = src[src.index("int ObjCBridge::addGuestPropertyList("):]
    fn = fn[:fn.index("\n}\n")]
    acc = src[src.index("void ObjCBridge::addLayerDynamicAccessors("):]
    acc = acc[:acc.index("\n}\n")]
    check("the accessors are made for a category's properties, kept as associated objects",
          ("if (from_category) addLayerDynamicAccessors(cls, name, letters, keep);" in fn,
           "[self valueForKey:" not in acc and "[self setValue:" not in acc,
           "objc_setAssociatedObject(self, key, value, OBJC_ASSOCIATION_RETAIN_NONATOMIC);" in acc),
          (True, True, True))


@tier("anywhere")
def check_a_framework_retain_of_a_countless_retain_counts() -> None:
    """A guest -retain that keeps no count, under NSObject's -release.

    A guest class may answer -retain with self and -retainCount with UINT_MAX
    and leave -release to NSObject. UITabBarController's -setDelegate: pairs a
    retain with a release today, so the one count alloc gave such a delegate
    went, -dealloc ran, and every send after reached the corpse. The trampoline
    for an instance -retain checks the real count on the way out and adds
    NSObject's retain when it did not move -- unless a guest -release stands
    behind it.
    """
    print("\na countless retain")
    src = read_source("core/src/bridge/objc_bridge.mm")
    check("flagged per trampoline, instance methods only",
          'bool plain_retain = false;' in src
          and 't->plain_retain = !class_methods && name == "retain";' in src, True)
    entry = src[src.index("void trampolineEntry(ffi_cif* cif, void* ret, void** avalues, void* user) {"):]
    entry = entry[:entry.index("\n}\n")]
    check("...every other trampoline goes straight through",
          entry.index("if (!t->plain_retain || !avalues[0]) {")
          < entry.index("trampolineEntryBody(cif, ret, avalues, user);\n        return;"), True)
    check("...the real count is read before and after the guest's retain",
          entry.index("const NSUInteger before = count();")
          < entry.rindex("trampolineEntryBody(cif, ret, avalues, user);")
          < entry.index("count() != before"), True)
    check("...and NSObject's retain added only without a guest -release",
          'count() != before || (t->bridge && t->bridge->guestReleases((void*)self)))'
          in entry
          and "((id (*)(id, SEL))real_retain)(self, retain_sel);" in entry, True)


@tier("anywhere")
def check_a_layer_made_in_place_counts_from_one() -> None:
    """An instance constructed in place starts as +alloc would have left it.

    CALayer keeps its own retain count in the first word of its _attr, and
    +[CALayer allocWithZone:] starts it at one; objc_constructInstance leaves it
    at zero, which Core Animation reads as a layer on its way out. A guest's
    own layer class -- a guest class, so constructed in the guest's window --
    was shown when it went into the tree, and nothing added under it afterwards
    reached the render server: a black menu with every animation unfinished. A
    plain CALayer constructed in a calloc'd block did the same.
    """
    print("\na layer made in place counts from one")
    src = read_source("core/src/bridge/objc_bridge.mm")
    fn = src[src.index("static void startAsAllocated(id obj) {"):]
    fn = fn[:fn.index("\n}\n")]
    check("CALayer's own count is set to one, for its descendants only",
          ('class_getInstanceVariable(layer, "_attr")' in fn,
           "classDescendsFrom((const void*)object_getClass(obj), layer)" in fn,
           "+ count_at) = 1;" in fn),
          (True, True, True))
    # All but one: the counted stand-in of an instance laid out the guest's
    # way (standInForFixedLayout), which is constructed in place too but is
    # of a class whose chain up to NSObject is the guest's own -- that is
    # what fixedLayoutGuestClass asks -- and so never a CALayer, with no count
    # of its own to set.
    stand_in = src[src.index("void* ObjCBridge::standInForFixedLayout(uint32_t guest_obj, void* cls) {"):]
    stand_in = stand_in[:stand_in.index("\n}\n")]
    check("...at every place an instance is constructed in place, but a fixed-layout "
          "instance's stand-in, which is never a layer",
          (src.count("objc_constructInstance("), src.count("startAsAllocated(") - 1,
           stand_in.count("objc_constructInstance("), "startAsAllocated(" in stand_in),
          (6, 5, 1, False))


@tier("local")
def check_a_guest_nib_comes_from_the_guests_own_bundle() -> None:
    """A view controller UIKit builds looks for its nib where the guest lives.

    -[UIViewController loadView] resolves a nib against the controller's nib
    bundle or, for the nil every archived controller carries, against
    +[NSBundle mainBundle] -- which in this process is the launcher's, and
    holds no guest's resources. The lookup misses, UIKit makes the bare UIView
    it makes when there is no nib at all, and every outlet in the class stays
    nil.

    Every tab that comes out of a main nib gets the empty view that way: a tab
    can fetch its list over the network, parse it and write it to its database,
    and then send -reloadData to nil. A request that succeeded over an empty
    screen is what that looks like from outside.

    The guest's own -initWithNibName:bundle: has been handed the guest bundle
    for a nil argument since long before this. A controller UIKit builds out of
    a nib never passes through that call, which is why answering -nibBundle was
    not enough either -- UIKit's own view loading does not go through the
    accessor. -loadView is the documented hook and it is the one taken.

    The second guess matters as much as the first: a controller's nib may be
    named for its class and no archived name says so, so the name comes from
    the class -- and UIKit's own rule is that a class whose name ends in
    "Controller" also answers to the name without it.
    """
    print("\na guest's nib comes from the guest's own bundle")
    src = read_source("core/src/bridge/objc_bridge.mm")
    body = src[src.index("void guestLoadView(id self, SEL cmd) {"):]
    body = body[:body.index("\n#else")]
    check("the nib is loaded out of the guest's own bundle",
          "b->guestBundle()" in body
          and "[bundle loadNibNamed:found owner:self options:nil]" in body, True)
    check("...the archived name first, then the class's own",
          "[(UIViewController*)self nibName]" in body
          and "guestVisibleClassName" in body, True)
    check("...and then the name without \"Controller\", which is UIKit's rule",
          '[one hasSuffix:@"Controller"]' in body
          and "[one substringToIndex:one.length - 10]" in body, True)
    # A nib that is not there is not an error: UIKit's own answer is still the
    # right one, and every app that never had a nib must be untouched. So is a
    # nib this side found and could not use -- a controller a storyboard made
    # carries the scene's view nib as its nibName and the storyboard's bundle
    # in an ivar this side cannot see, and UIKit loads it perfectly well from
    # there.
    check("...and UIKit's own -loadView runs when the bundle has no such nib",
          "class_getMethodImplementation(host, cmd)" in body
          and "sup(self, cmd);" in body, True)
    # The name a guest class is registered under is not the name it compiled.
    check("...the class name asked for is the guest's, not this side's",
          "class_getName" not in body, True)
    # A view out of the nib larger than the screen is brought down to it, as
    # UIKit of the day did on loading it: a guest whose one nib is 768x1004 and
    # whose -awakeFromNib sizes its game from the frame drew the iPad's
    # 2008x1536 into the phone's 1136x640.
    fit = src[src.index("static void fitArchivedViewToScreen(UIViewController* vc, NSString* nib) {"):]
    fit = fit[:fit.index("\n}\n")]
    check("a nib's view larger than the screen is brought down to it",
          ("fitArchivedViewToScreen((UIViewController*)self, found);" in body,
           "archivedViewSize(have.width, have.height, view.autoresizingMask, w, h, era, bar);" in fit,
           "if (fit.changed) view.frame = CGRectMake(0, 0, fit.width, fit.height);" in fit,
           'sscanf(spec, "%ux%u", &w, &h)' in fit),
          (True, True, True, True))
    # Against the surface, not the upright rectangle -[UIScreen bounds]
    # answers: the guest above is told upright bounds and draws into a
    # landscape surface, and its nib is measured against that. With one
    # exception, a guest built before 4.0, whose UIKit knew one screen and it
    # was upright; see below. Before: `const char* spec = screenOverride();`
    # for every guest.
    check("...to the surface, and to the upright screen it is told only for a guest built before 4.0",
          ("const bool era = archivedViewsFitTheUprightScreen(guestLinkedSdkTold()) &&\n"
           '                     !(off && strcmp(off, "0") == 0);' in fit
           and 'const char* off = getenv("IOS32_ARCHIVED_UPRIGHT");' in fit
           and "IOS32_ARCHIVED_UPRIGHT=0" in read_source("docs/debugging.md"),
           "const char* spec = era && screenBoundsUpright() ? screenBoundsOverride() : screenOverride();"
           in fit,
           fit.count("screenBoundsOverride"),
           "bool archivedViewsFitTheUprightScreen(double linked_sdk) { return linked_sdk < 4.0; }"
           in src),
          (True, True, 1, True))
    # ...along the sides its autoresizing mask lets follow, and no others. A
    # game's nib for the 4-inch phone is the screen in pixels, 1136x640 with
    # both sides fixed, and the game halves it itself as soon as it has it;
    # brought down to 568x320 first, the game was a quarter of the screen. A
    # nib for both families, 768x1004 with both sides flexible, is still the
    # phone's size before its game measures it.
    asked = ["1136x640/36@568x320", "768x1004/18@568x320", "1024x768/18@568x320",
             "480x628/34@568x320", "483x737/36@568x320", "600x600/18@568x320",
             "480x320/18@568x320", "2048x1536/36@1024x768"]
    r = subprocess.run([str(M32RUN), "--archived-view", *asked],
                       capture_output=True, text=True, timeout=30)
    got = {line.split("\t")[0]: line.split("\t")[1]
           for line in r.stdout.strip().splitlines() if "\t" in line}
    check("...only along the sides its autoresizing mask lets follow",
          [got.get(a) for a in asked],
          ["kept", "568x320", "568x320", "568x628", "kept", "568x320", "kept", "kept"])
    # A guest built before 4.0 is asked side by side, against the upright
    # screen: a nib drawn on its side, 480x320 with both sides flexible, came
    # out of loading 320x480 and was 480x320 again when UIKit turned its
    # controller. A guest that puts that view inside another the size of the
    # application frame was left 480x320 in a 320x480 parent; the turn stretched
    # it to 640x160 and its start button lay outside its parent. A guest built
    # since is asked as before, whichever way up the nib is.
    era = ["480x320/18@320x480/2.2", "480x320/18@320x480/0", "480x320/18@320x480/3.2",
           "480x320/18@320x480/4.0", "480x320/18@320x480/7.0", "480x320/18@320x480",
           "480x320/36@320x480/2.2", "480x320/2@320x480/2.2", "320x480/18@320x480/2.2",
           "320x460/18@320x480/2.2", "1024x768/18@768x1024/3.2", "768x1004/18@568x320/7.0"]
    r = subprocess.run([str(M32RUN), "--archived-view", *era],
                       capture_output=True, text=True, timeout=30)
    got = {line.split("\t")[0]: line.split("\t")[1]
           for line in r.stdout.strip().splitlines() if "\t" in line}
    # Before: "kept" for the first three and the last but one, with the SDK
    # read as part of nothing ("?").
    check("a nib on its side is brought upright for a guest built before 4.0, and for no other",
          [got.get(a) for a in era],
          ["320x480", "320x480", "320x480", "kept", "kept", "kept",
           "kept", "320x320", "kept", "kept", "768x1024", "568x320"])

    # A table its nib connected only a delegate to is given the controller as
    # its data source, as -[UITableViewController loadView] did after reading
    # the nib -- reading it here means UIKit's -loadView never runs. Without
    # it the table asks nobody for rows: one section, its header, and nothing
    # under it (a settings screen of twelve sections showed one title).
    give = src[src.index("static void giveNibTableItsController(id self) {"):]
    give = give[:give.index("\n}\n")]
    loaded = body[body.index("if ([(UIViewController*)self isViewLoaded]) {"):]
    loaded = loaded[:loaded.index("return;")]
    check("a nib's table without a data source gets the controller, as UIKit's -loadView gave it",
          ("giveNibTableItsController(self);" in loaded,
           loaded.index("giveNibTableItsController(self);")
           < loaded.index("fitArchivedViewToScreen((UIViewController*)self, found);")
           if "giveNibTableItsController(self);" in loaded else False,
           'objc_getClass("UITableViewController")' in give
           and "classDescendsFrom((const void*)object_getClass(self), tvc)" in give,
           "classDescendsFrom((const void*)object_getClass(view), [UITableView class])" in give,
           "table.dataSource == nil" in give and "table.delegate == nil" in give,
           "if (source) table.dataSource = (id<UITableViewDataSource>)self;" in give
           and "if (delegate) table.delegate = (id<UITableViewDelegate>)self;" in give),
          (True, True, True, True, True, True))

    # Only on view controllers, and never over a guest class's own override.
    install = src[src.index('if (Class vc = objc_getClass("UIViewController")) {'):]
    install = install[:install.index("if (fresh) {")]
    check("it is installed only on view controllers",
          "classDescendsFrom((const void*)cls, vc)" in install, True)
    check("...and never where a guest class above answers for itself",
          'guest_owns(sel_registerName("loadView"), (IMP)guestLoadView)' in install,
          True)
    # The guard walks superclasses and must not mistake this side's own IMP,
    # put there when that class was materialised, for the guest's.
    check("...and our own IMP up there is not mistaken for the guest's",
          "here != ours" in install, True)

    # And the raise UIKit's own -loadView makes is caught here, because this
    # frame is the only one that can. -[UIViewController
    # _loadViewFromNibNamed:bundle:] raises when the archived name is not in
    # the bundle it looks in, every frame between that raise and the guest is
    # UIKit's, and the process goes down -- which is what a guest does on iOS 27
    # when its nib stops decoding. A controller with no view is a screen the
    # guest cannot use either way; one of the two answers leaves the app
    # running.
    check("a raise from UIKit's own -loadView is caught here",
          "@try {" in body and "sup(self, cmd);" in body
          and "} @catch (NSException* e) {" in body, True)
    check("...and a controller still without a view is given an empty one",
          "if ([(UIViewController*)self isViewLoaded]) return;" in body
          and "[(UIViewController*)self setView:bare];" in body, True)
    check("...and a table view controller is given a table, not a plain view",
          'objc_getClass("UITableViewController")' in body, True)

    # A guest that needs the whole thing, and the two nib names it needs.
    staged = _staged("nibs_named_both_ways", "check_a_guest_nib_comes_from_the_guests_own_bundle")
    if staged:
        app, known = staged[0].parent, staged[1]
        check("the guest's first tab really is the controller its main nib names",
              known["first_tab"].encode() in (app / known["main_nib"]).read_bytes(), True)
        check("...and its nib really is named without \"Controller\", not after the class",
              (app / known["first_tab_nib"]).exists()
              and not (app / (known["first_tab"] + ".nib")).exists(), True)
        check("...while another tab's nib is named after its class",
              (app / known["named_after_its_class"]).exists(), True)


@tier("mac")
def check_a_smaller_archived_view_is_brought_up_to_the_application_frame() -> None:
    """A controller's view out of its nib smaller than the application frame is brought up to it.

    UIKit of iOS 3 to 6 set a controller's archived view to the application
    frame as it loaded it -- where its autoresizesArchivedViewToFullSize was
    on and no container was to size it -- smaller views as well as larger. A
    game made its first framebuffer from its nib's 320x460 view straight after
    [self view] in -awakeFromNib, in an app that hides the status bar, and
    chose its layout from that size: given 640x920 it took the iPad's and
    put its buttons below the bottom of a 1136-high screen. On a device the
    view was 320x480 or 320x568 by then, and the game chose the phone's.

    The probe's words say what the application frame needs: "nobar" a guest
    that hides the status bar, "bar" one that shows it, "full" a controller
    that wants full-screen layout, "off" one whose flag is off, "child" one a
    container sizes. Without a word, the shrinking half alone, as before.
    """
    if not M32RUN.exists():
        check("a smaller archived view is brought up to the application frame", "no m32run", "m32run")
        return
    def ask(cases, env=None):
        r = subprocess.run([str(M32RUN), "--archived-view", *cases], capture_output=True,
                           text=True, timeout=30, env=env)
        got = {line.split("\t")[0]: line.split("\t")[1]
               for line in r.stdout.strip().splitlines() if "\t" in line}
        return [got.get(c) for c in cases]
    # The game's view: 320x460 with both sides flexible, on the 4-inch and
    # the 3.5-inch screens, the bar hidden -> the whole screen. With the bar
    # shown the frame is 20 points short: on 320x480 that is the nib's own
    # 460 (kept), on 320x568 it is 548, the frame the device gave a
    # 4-inch app that showed its bar. A controller that wants its layout
    # under the bar gets the whole screen whatever the bar does.
    cases = ["320x460/18@320x568/nobar", "320x460/18@320x480/nobar",
             "320x460/18@320x480/bar", "320x460/18@320x568/bar",
             "320x460/18@320x568/bar/full",
             # Only along a flexible side: mask 0 holds both, mask 2 lets only
             # the width follow and the width is already the frame's, mask 16
             # lets the height follow.
             "320x460/0@320x568/nobar", "320x460/2@320x568/nobar", "320x460/16@320x568/nobar",
             "300x400/2@320x568/nobar", "300x400/36@320x568/nobar",
             # A controller whose flag is off, or a container's child, keeps
             # its view's size.
             "320x460/18@320x568/nobar/off", "320x460/18@320x568/nobar/child",
             # A view keeps its shape: a portrait nib on a landscape surface
             # is the upright frame, a landscape one the landscape frame, the
             # bar off the height of either.
             "320x460/18@568x320/nobar", "460x320/18@568x320/nobar",
             "480x300/18@568x320/bar", "320x460/18@568x320/bar",
             # An iPad nib on an iPad: 768x1004 is the frame with the bar.
             "768x1004/18@768x1024/bar", "768x1004/18@768x1024/nobar",
             # A guest built before 4.0 grows each side to the upright
             # screen's, as it is asked side by side.
             "320x460/18@320x480/2.2/nobar", "300x200/18@320x480/2.2/bar",
             # A view larger than the screen is still the shrinking half's.
             "768x1004/18@568x320/nobar", "1136x640/36@568x320/nobar",
             "480x320/18@320x480/2.2/nobar",
             # A word in the wrong place is no question.
             "320x460/18@320x568/full", "320x460/18@320x568/nobar/2.2"]
    check("a smaller archived view is brought up to the application frame, along its flexible sides",
          ask(cases),
          ["320x568", "320x480", "kept", "320x548", "320x568",
           "kept", "kept", "320x568", "320x400", "kept",
           "kept", "kept",
           "320x568", "568x320", "568x300", "320x548",
           "kept", "768x1024",
           "320x480", "320x460",
           "568x320", "kept", "320x480",
           "?", "?"])
    # The old questions, asked again with no word, answer as they did; the
    # same with the bar hidden are where the up half answers. Two of the old
    # twenty change then: a 480x320 landscape nib on the 4-inch landscape
    # surface, and a pre-4.0 guest's 320x460 with no bar.
    old = ["1136x640/36@568x320", "768x1004/18@568x320", "480x320/18@568x320",
           "320x460/18@320x480/2.2", "480x320/18@320x480/2.2"]
    check("...a question with no application frame is the shrinking half's, as before",
          (ask(old), ask([c + "/nobar" for c in old])),
          (["kept", "568x320", "kept", "kept", "320x480"],
           ["kept", "568x320", "568x320", "320x480", "320x480"]))
    # And the switch puts the shrinking half alone back for every view.
    switched = ["320x460/18@320x568/nobar", "320x460/18@320x568/bar", "480x320/18@568x320/nobar",
                "768x1004/18@568x320/nobar"]
    env = dict(os.environ, IOS32_ARCHIVED_GROW="0")
    check("...and IOS32_ARCHIVED_GROW=0 leaves every smaller view as it is",
          (ask(switched), ask(switched, env)),
          (["320x568", "320x548", "568x320", "568x320"], ["kept", "kept", "kept", "568x320"]))


@tier("anywhere")
def check_the_up_half_asks_the_bar_the_flag_and_the_container() -> None:
    """The up half is given the application frame the guest is in, and only for a controller UIKit fitted.

    The frame lacks the status bar where the guest shows one now -- its last
    -setStatusBarHidden:, or its Info.plist's word -- and the controller does
    not want full-screen layout; the controller's flag is UIKit's
    autoresizesArchivedViewToFullSize, which a nib that says nothing reads as
    on, read from the controller's archive as it is decoded (archivedViewResizes;
    run on Mac Catalyst's UIKit by objc_standins.py's
    check_a_controllers_archive_says_whether_its_view_is_resized); a
    controller with a parent, or a popover's content, is its container's to
    size. Before: fitArchivedViewToScreen asked none of them
    and archivedViewSize left a smaller view as it was.
    """
    src = read_source("core/src/bridge/objc_bridge.mm")
    fit = src[src.index("static void fitArchivedViewToScreen(UIViewController* vc, NSString* nib) {"):]
    fit = fit[:fit.index("\n}\n")]
    grow = src[src.index("double archivedViewGrowth(bool resizes, bool in_container, bool shows_bar, bool full_screen) {"):]
    grow = grow[:grow.index("\n}\n")]
    size = src[src.index("ArchivedViewSize archivedViewSize(double width, double height, unsigned long mask,"):]
    size = size[:size.index("\n}\n")]
    shows = src[src.index("bool ObjCBridge::guestShowsTheStatusBarNow() {"):]
    shows = shows[:shows.index("\n}\n")]
    # The container is asked through a helper the fit of a view -loadView
    # made asks too, and the twenty points are one answer for both.
    container = src[src.index("static bool aContainerSizesTheView(UIViewController* vc) {"):]
    container = container[:container.index("\n}\n")]
    bar = src[src.index("static double applicationFrameBar(bool shows_bar, bool full_screen) {"):]
    bar = bar[:bar.index("\n}\n")]
    check("the up half asks the status bar, the flag, full-screen layout and the container",
          ("b->guestShowsTheStatusBarNow()" in fit,
           "archivedViewGrowth(archivedViewResizes(vc), in_container," in fit,
           'controllerSays(vc, "wantsFullScreenLayout", false)' in fit,
           "const bool in_container = aContainerSizesTheView(vc);" in fit
           and "vc.parentViewController != nil" in container
           and "vc.modalPresentationStyle == UIModalPresentationPopover" in container,
           "archivedViewSize(have.width, have.height, view.autoresizingMask, w, h, era, bar);" in fit,
           fit.index("archivedViewGrowth(") < fit.index("archivedViewSize(") if "archivedViewGrowth(" in fit else False),
          (True, True, True, True, True, True))
    check("...the frame is twenty points short only for a shown bar and no full-screen layout",
          ('getenv("IOS32_ARCHIVED_GROW")' in grow,
           "if (!resizes || in_container) return -1;" in grow,
           "return applicationFrameBar(shows_bar, full_screen);" in grow
           and "return shows_bar && !full_screen ? 20 : 0;" in bar,
           "status_bar_set_hidden_ >= 0 ? status_bar_set_hidden_ == 0 : !guestHidesTheStatusBar()" in shows,
           "IOS32_ARCHIVED_GROW=0" in read_source("docs/debugging.md")),
          (True, True, True, True, True))
    # Only a view larger on no side grows, only along a flexible side, and
    # only up: the shrinking half below it is the one it was.
    check("...and it grows a smaller view along its flexible sides only, and only up",
          ("if (bar < 0) return out;" in size,
           "if ((mask & kFlexibleWidth) && width < frame_w) out.width = frame_w;" in size,
           "if ((mask & kFlexibleHeight) && height < frame_h) out.height = frame_h;" in size,
           "if (!per_axis && turned) std::swap(frame_w, frame_h);" in size,
           size.index("if (bar < 0) return out;") < size.index("if (mask & kFlexibleWidth) out.width = screen_w;")
           if "if (bar < 0) return out;" in size else False),
          (True, True, True, True, True))
    # And one line when a view is brought up, on a budget of its own.
    check("...and says so once a view is brought up, four times at most",
          ("static int grew = 0;" in fit and "if (fit.grown && grew++ < 4) {" in fit,
           "smaller than the %.0fx%.0f application" in fit),
          (True, True))


_MADE_VIEW_DRIVER = r"""// Written by tests/checks/objc_trampolines.py,
// check_uikit_makes_a_table_controllers_view_with_no_size_and_the_fit_gives_it_the_frame:
// what today's UIKit makes in -loadView for a controller with no nib, and the
// bridge's fit of it, cut from core/src/bridge/objc_bridge/call_guest.mm and
// run against Mac Catalyst's UIKit with classes made at run time, as the
// bridge makes every class of the guest's.
#import <UIKit/UIKit.h>
#include <objc/message.h>
#include <objc/runtime.h>
#include <cstdio>
#include <cstdlib>
#include <set>
#include <string>

namespace ios32 {
typedef unsigned char GuestBOOL;
}

//@@STRUCT@@

static const char* g_screen = "320x568";
const char* screenOverride() { return g_screen; }

// The session: whether the guest shows its bar, the budget of lines, what
// the guest was handed and which classes are its own.
struct ObjCBridge {
    bool shows = true;
    bool guestShowsTheStatusBarNow() { return shows; }
    std::set<const void*> handed, guests;
    uint32_t existingHandleFor(const void* o) const { return handed.count(o) ? 1 : 0; }
    bool isSynthesisedClass(const void* c) const { return guests.count(c) != 0; }
//@@SAID@@
};
static ObjCBridge* g_bridge;

//@@PURE@@

//@@CUT@@

static CGSize g_real_screen;
static int g_full_asked = 0;

static std::string describe(UIView* v) {
    const CGSize s = v.frame.size;
    char out[96];
    if (CGSizeEqualToSize(s, g_real_screen))
        snprintf(out, sizeof out, "the screen mask %lu", (unsigned long)v.autoresizingMask);
    else
        snprintf(out, sizeof out, "%gx%g mask %lu", s.width, s.height, (unsigned long)v.autoresizingMask);
    return out;
}

static Class guestClass(const char* name, Class super) {
    Class c = objc_allocateClassPair(super, name, 0);
    objc_registerClassPair(c);
    return c;
}

// A guest class's own -loadView: [super loadView], as the guest's super
// send reaches the framework class's method, then what the guest does after.
static Class guestClassWithItsOwnLoadView(const char* name, Class super, Class above,
                                          void (^after)(UIViewController*)) {
    Class c = guestClass(name, super);
    class_addMethod(c, @selector(loadView), imp_implementationWithBlock(^(UIViewController* self) {
        if (above) {
            struct objc_super up = {self, above};
            ((void (*)(struct objc_super*, SEL))objc_msgSendSuper)(&up, @selector(loadView));
        }
        if (after) after(self);
    }), "v@:");
    g_bridge->guests.insert((const void*)c);
    return c;
}

@interface Rows : NSObject <UITableViewDataSource>
@property int cells;
@end
@implementation Rows
- (NSInteger)numberOfSectionsInTableView:(UITableView*)t { return 1; }
- (NSInteger)tableView:(UITableView*)t numberOfRowsInSection:(NSInteger)s { return 3; }
- (UITableViewCell*)tableView:(UITableView*)t cellForRowAtIndexPath:(NSIndexPath*)p {
    ++_cells;
    return [[[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil] autorelease];
}
@end

static Class g_table, g_full_table, g_counting;

static UITableViewController* table(UITableViewStyle style = UITableViewStylePlain) {
    return [[g_table alloc] initWithStyle:style];
}

// What guestLoadView does with no nib: UIKit's own -loadView, then the fit.
static void fitted(const char* what, const char* screen, bool bar, UIViewController* vc,
                   void (^between)(UIViewController*) = nil) {
    g_screen = screen;
    g_bridge->shows = bar;
    [vc loadViewIfNeeded];
    if (between) between(vc);
    fitMadeViewToScreen(vc);
    printf("%s: %s\n", what, describe(vc.view).c_str());
}

int main() {
    @autoreleasepool {
        g_bridge = new ObjCBridge;
        g_real_screen = [UIScreen mainScreen].bounds.size;
        g_table = guestClass("GuestTable", [UITableViewController class]);
        // A guest's own -wantsFullScreenLayout, which answers a byte and
        // counts the times it is asked.
        g_full_table = guestClass("GuestFullScreenTable", [UITableViewController class]);
        class_addMethod(g_full_table, sel_registerName("wantsFullScreenLayout"),
                        imp_implementationWithBlock(^signed char(id self) { ++g_full_asked; return 1; }), "c@:");
        g_counting = guestClass("GuestCounting", [UIViewController class]);
        class_addMethod(g_counting, sel_registerName("wantsFullScreenLayout"),
                        imp_implementationWithBlock(^signed char(id self) { ++g_full_asked; return 0; }), "c@:");

        // UIKit's own, asked outside any window before any container sizes it.
        printf("UIKit, a table view controller, plain: %s\n",
               describe([[UITableViewController alloc] initWithStyle:UITableViewStylePlain].view).c_str());
        printf("UIKit, a table view controller, grouped: %s\n",
               describe([[UITableViewController alloc] initWithStyle:UITableViewStyleGrouped].view).c_str());
        printf("UIKit, a table view controller of a class made at run time: %s\n",
               describe(table().view).c_str());
        printf("UIKit, a view controller with no nib: %s\n",
               describe([[UIViewController alloc] initWithNibName:nil bundle:nil].view).c_str());
        printf("UIKit, a collection view controller: %s\n",
               describe([[UICollectionViewController alloc] initWithCollectionViewLayout:
                   [[UICollectionViewFlowLayout alloc] init]].view).c_str());
        printf("UIKit, a navigation controller's own view: %s\n",
               describe([[UINavigationController alloc] init].view).c_str());
        printf("UIKit, a tab bar controller's own view: %s\n",
               describe([[UITabBarController alloc] init].view).c_str());

        // A table added to a view of the guest's with no frame of its own:
        // as UIKit made it, and as the fit gives it.
        for (int fit = 0; fit < 2; ++fit) {
            g_screen = "768x1024";
            g_bridge->shows = true;
            UITableViewController* t = table();
            Rows* rows = [[Rows alloc] init];
            t.tableView.dataSource = rows;
            [t loadViewIfNeeded];
            if (fit) fitMadeViewToScreen(t);
            UIView* panel = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 768, 1024)];
            [panel addSubview:t.view];
            [t.tableView reloadData];
            [panel layoutIfNeeded];
            [t.tableView layoutIfNeeded];
            printf("a table %s, added with no frame: %d cells asked for, %s\n",
                   fit ? "fitted" : "as UIKit made it", rows.cells, describe(t.view).c_str());
        }

        fitted("a phone of 320x568 that shows the bar", "320x568", true, table());
        fitted("...that hides it, a grouped table", "320x568", false, table(UITableViewStyleGrouped));
        fitted("a phone of 320x480 that shows the bar", "320x480", true, table());
        fitted("an iPad of 768x1024 that shows the bar", "768x1024", true, table());
        fitted("...that hides it", "768x1024", false, table());
        fitted("an iPad on its side, 1024x768, that shows the bar", "1024x768", true, table());
        fitted("a controller that wants full-screen layout, the bar shown", "320x568", true,
               [[g_full_table alloc] initWithStyle:UITableViewStylePlain]);
        printf("...asked %d times\n", g_full_asked);
        fitted("a view whose mask is its own", "320x568", true, table(), ^(UIViewController* vc) {
            vc.view.autoresizingMask = UIViewAutoresizingFlexibleWidth;
        });
        fitted("a view with a width and no height", "320x568", true, table(), ^(UIViewController* vc) {
            vc.view.frame = CGRectMake(0, 0, 320, 0);
        });
        setenv("IOS32_LOADVIEW_FRAME", "0", 1);
        fitted("with IOS32_LOADVIEW_FRAME=0", "320x568", true, table());
        unsetenv("IOS32_LOADVIEW_FRAME");

        // Left alone: a view UIKit sized, the controller asked nothing.
        g_full_asked = 0;
        fitted("a view controller with no nib, sized by UIKit", "320x568", true,
               [[g_counting alloc] initWithNibName:nil bundle:nil]);
        fitted("a table UIKit had sized", "320x568", true, table(), ^(UIViewController* vc) {
            vc.view.frame = CGRectMake(0, 0, 100, 50);
        });
        printf("...the controllers asked %d times\n", g_full_asked);
        // ...and a controller a container is to size.
        UITableViewController* root = table();
        UINavigationController* nav = [[UINavigationController alloc] initWithRootViewController:root];
        fitted("a navigation controller's root", "320x568", true, root);
        // A tab bar controller sizes its selected child as it is given it.
        UITableViewController* tab = table();
        UITabBarController* tabs = [[UITabBarController alloc] init];
        tabs.viewControllers = @[ tab ];
        fitted("a tab bar controller's child", "320x568", true, tab);
        UITableViewController* child = table();
        UIViewController* parent = [[UIViewController alloc] init];
        [parent addChildViewController:child];
        fitted("a child of a controller of the guest's own", "320x568", true, child);
        UITableViewController* pop = table();
        pop.modalPresentationStyle = UIModalPresentationPopover;
        fitted("a popover's content", "320x568", true, pop);
        // One fitted before it is pushed is still the navigation
        // controller's to size when it lays the push out.
        nav.view.frame = CGRectMake(0, 0, 300, 400);
        [nav.view layoutIfNeeded];
        printf("...that root, once the navigation controller is laid out at 300x400: %s\n",
               describe(root.view).c_str());
        UITableViewController* early = table();
        fitted("a table fitted before it is pushed", "320x568", true, early);
        UINavigationController* later = [[UINavigationController alloc] initWithRootViewController:early];
        later.view.frame = CGRectMake(0, 0, 300, 400);
        [later.view layoutIfNeeded];
        printf("...once the navigation controller it is pushed on is laid out at 300x400: %s\n",
               describe(early.view).c_str());

        // A view the rule leaves alone asks the guest nothing: its own
        // -wantsFullScreenLayout is not sent for a container's child or
        // with the switch off.
        g_full_asked = 0;
        UITableViewController* full_root = [[g_full_table alloc] initWithStyle:UITableViewStylePlain];
        UINavigationController* full_nav = [[UINavigationController alloc] initWithRootViewController:full_root];
        fitted("a full-screen table, a navigation controller's root", "320x568", true, full_root);
        UITableViewController* full_child = [[g_full_table alloc] initWithStyle:UITableViewStylePlain];
        [[[UIViewController alloc] init] addChildViewController:full_child];
        fitted("...another controller's child", "320x568", true, full_child);
        UITableViewController* full_pop = [[g_full_table alloc] initWithStyle:UITableViewStylePlain];
        full_pop.modalPresentationStyle = UIModalPresentationPopover;
        fitted("...a popover's content", "320x568", true, full_pop);
        setenv("IOS32_LOADVIEW_FRAME", "0", 1);
        fitted("...with IOS32_LOADVIEW_FRAME=0", "320x568", true,
               [[g_full_table alloc] initWithStyle:UITableViewStylePlain]);
        unsetenv("IOS32_LOADVIEW_FRAME");
        printf("...the guest's -wantsFullScreenLayout asked %d times\n", g_full_asked);
        (void)full_nav;

        // A table view controller of the framework's own class that the
        // guest made: UIKit's -loadView, then the fit, for one the guest was
        // handed and whose classes are all the framework's alone.
        installFrameworkLoadViewFit();
        g_screen = "320x568";
        g_bridge->shows = true;
        {
            UITableViewController* bare = [[UITableViewController alloc] initWithStyle:UITableViewStylePlain];
            g_bridge->handed.insert(bare);
            UIView* v = bare.view;
            printf("a framework table controller the guest made, asked for its view: %s at %g,%g\n",
                   describe(v).c_str(), v.frame.origin.x, v.frame.origin.y);
            UITableViewController* by_table = [[UITableViewController alloc] initWithStyle:UITableViewStyleGrouped];
            g_bridge->handed.insert(by_table);
            printf("...a grouped one asked for its table: %s\n", describe(by_table.tableView).c_str());
            printf("...one the guest was not handed: %s\n",
                   describe([[UITableViewController alloc] initWithStyle:UITableViewStylePlain].view).c_str());
            UITableViewController* own = table();
            g_bridge->handed.insert(own);
            g_bridge->guests.insert((const void*)g_table);
            printf("...one of a guest class with no -loadView of its own, which guestLoadView sends "
                   "to UIKit's: %s\n", describe(own.view).c_str());
            UITableViewController* pushed = [[UITableViewController alloc] initWithStyle:UITableViewStylePlain];
            g_bridge->handed.insert(pushed);
            UINavigationController* on = [[UINavigationController alloc] initWithRootViewController:pushed];
            printf("...one pushed on a navigation controller before its view was asked for: %s\n",
                   describe(pushed.view).c_str());
            setenv("IOS32_LOADVIEW_FRAME", "0", 1);
            UITableViewController* off = [[UITableViewController alloc] initWithStyle:UITableViewStylePlain];
            g_bridge->handed.insert(off);
            printf("...with IOS32_LOADVIEW_FRAME=0: %s\n", describe(off.view).c_str());
            unsetenv("IOS32_LOADVIEW_FRAME");
            UIViewController* plain = [[UIViewController alloc] initWithNibName:nil bundle:nil];
            g_bridge->handed.insert(plain);
            printf("...a plain framework controller the guest made: %s\n", describe(plain.view).c_str());
            installFrameworkLoadViewFit();
            UITableViewController* twice = [[UITableViewController alloc] initWithStyle:UITableViewStylePlain];
            g_bridge->handed.insert(twice);
            printf("...the hook installed twice: %s\n", describe(twice.view).c_str());
            (void)on;
        }

        // A guest class whose own -loadView calls [super loadView], which
        // goes through UIKit's -[UITableViewController loadView] and its fit
        // and not through guestLoadView, and what the guest's -loadView then
        // does with the view; beside it, the plain and the collection view
        // controller, whose -loadView makes the screen's size for a subclass
        // as for the framework's class.
        {
            Class tvc = [UITableViewController class];
            auto made = [](Class k, bool handed = true) {
                UITableViewController* t = [[k alloc] initWithStyle:UITableViewStylePlain];
                if (handed) g_bridge->handed.insert(t);
                return t;
            };
            Class calls_super = guestClassWithItsOwnLoadView("GuestTableCallingSuper", tvc, tvc, nil);
            UIView* v = made(calls_super).view;
            printf("a guest table controller whose -loadView calls super, asked for its view: %s at %g,%g\n",
                   describe(v).c_str(), v.frame.origin.x, v.frame.origin.y);
            UITableViewController* grouped = [[calls_super alloc] initWithStyle:UITableViewStyleGrouped];
            g_bridge->handed.insert(grouped);
            printf("...one of that class, grouped, asked for its table: %s\n", describe(grouped.tableView).c_str());
            printf("...one UIKit made of it, which the guest was not handed: %s\n",
                   describe(made(calls_super, false).view).c_str());
            Class under = guestClass("GuestTableUnderOneCallingSuper", calls_super);
            g_bridge->guests.insert((const void*)under);
            printf("...a subclass of it with no -loadView: %s\n", describe(made(under).view).c_str());
            Class sizes = guestClassWithItsOwnLoadView("GuestTableSizingItsTable", tvc, tvc,
                                                       ^(UIViewController* self) {
                self.view.frame = CGRectMake(0, 0, 200, 100);
            });
            printf("...one whose -loadView then sizes the table itself: %s\n", describe(made(sizes).view).c_str());
            Class nought = guestClassWithItsOwnLoadView("GuestTableNoughtAgain", tvc, tvc,
                                                        ^(UIViewController* self) {
                self.view.frame = CGRectMake(0, 0, 0, 0);
            });
            printf("...one whose -loadView then makes it 0x0 itself: %s\n", describe(made(nought).view).c_str());
            Class replaces = guestClassWithItsOwnLoadView("GuestTableReplacingIt", tvc, tvc,
                                                          ^(UIViewController* self) {
                self.view = [[[UITableView alloc] initWithFrame:CGRectMake(0, 0, 0, 0) style:UITableViewStylePlain] autorelease];
            });
            printf("...one whose -loadView then puts a table of its own in its place: %s\n",
                   describe(made(replaces).view).c_str());
            Class own_view = guestClassWithItsOwnLoadView("GuestTableMakingItsOwn", tvc, nil,
                                                          ^(UIViewController* self) {
                self.view = [[[UITableView alloc] initWithFrame:CGRectMake(0, 0, 0, 0) style:UITableViewStylePlain] autorelease];
            });
            printf("...one whose -loadView makes its own table and never calls super: %s\n",
                   describe(made(own_view).view).c_str());
            UITableViewController* in_nav = made(calls_super);
            UINavigationController* nav_super = [[UINavigationController alloc] initWithRootViewController:in_nav];
            printf("...one of that class pushed on a navigation controller before its view was asked for: %s\n",
                   describe(in_nav.view).c_str());
            setenv("IOS32_LOADVIEW_FRAME", "0", 1);
            printf("...one of that class with IOS32_LOADVIEW_FRAME=0: %s\n",
                   describe(made(calls_super).view).c_str());
            unsetenv("IOS32_LOADVIEW_FRAME");
            Class plain_super = guestClassWithItsOwnLoadView("GuestControllerCallingSuper",
                                                             [UIViewController class],
                                                             [UIViewController class], nil);
            UIViewController* plain_one = [[plain_super alloc] initWithNibName:nil bundle:nil];
            g_bridge->handed.insert(plain_one);
            printf("UIKit, a view controller of a guest class whose -loadView calls super: %s\n",
                   describe(plain_one.view).c_str());
            Class grid_super = guestClassWithItsOwnLoadView("GuestCollectionCallingSuper",
                                                            [UICollectionViewController class],
                                                            [UICollectionViewController class], nil);
            UICollectionViewController* grid = [[grid_super alloc] initWithCollectionViewLayout:
                [[UICollectionViewFlowLayout alloc] init]];
            g_bridge->handed.insert(grid);
            printf("UIKit, a collection view controller of a guest class whose -loadView calls super: %s\n",
                   describe(grid.view).c_str());
            (void)nav_super;
        }

        // The next session says its own.
        g_bridge = new ObjCBridge;
        fitted("a table in the next session", "320x568", true, table());
    }
    return 0;
}
"""


def _made_view_answers() -> tuple[str, list[str], list[str]]:
    """The fit of a view -loadView made, cut out and run on Mac Catalyst: (error, stdout lines, log lines)."""
    objc = read_source("core/src/bridge/objc_bridge.mm")
    header = read_source("core/include/ios32/objc_bridge.h")
    sends = read_source("core/include/ios32/objc_bridge/sends_classes.h")

    def cut(text: str, head: str, end: str = "\n}\n") -> str:
        at = text.find(head)
        return text[at:text.index(end, at) + len(end)] if at >= 0 else ""
    iphone = [cut(objc, h) for h in (
        "static bool controllerSays(UIViewController* vc, const char* name, bool otherwise) {",
        "static bool aContainerSizesTheView(UIViewController* vc) {",
        "static void fitMadeViewToScreen(UIViewController* vc) {",
        "static void fitAFrameworkControllersMadeView(UIViewController* vc) {",
        "static void installFrameworkLoadViewFit(void) {")]
    pure = [cut(objc, h) for h in (
        "static double applicationFrameBar(bool shows_bar, bool full_screen) {",
        "double madeViewGrowth(bool in_container, bool shows_bar, bool full_screen) {",
        "MadeViewSize madeViewSize(double width, double height, unsigned screen_w, unsigned screen_h,")]
    struct = cut(header, "struct MadeViewSize {", "\n};\n")
    said = [line for line in sends.splitlines() if "madeViewSaid(int n)" in line or "made_views_said_ = 0;" in line]
    if not all(iphone) or not all(pure) or not struct or len(said) != 2:
        return "the fit is not where the cut looks for it", [], []
    sdk = subprocess.run(["xcrun", "--sdk", "macosx", "--show-sdk-path"],
                         capture_output=True, text=True).stdout.strip()
    frameworks = f"{sdk}/System/iOSSupport/System/Library/Frameworks"
    with tempfile.TemporaryDirectory() as tmp:
        program = Path(tmp) / "made_view.mm"
        program.write_text(_MADE_VIEW_DRIVER.replace("//@@STRUCT@@", struct)
                           .replace("//@@SAID@@", "\n".join(said))
                           .replace("//@@PURE@@", "\n".join(pure))
                           .replace("//@@CUT@@", "\n".join(iphone)))
        exe = Path(tmp) / "made_view"
        try:
            built = subprocess.run(
                ["xcrun", "clang++", "-std=c++17", "-fno-objc-arc", "-w",
                 "-target", f"{platform.machine()}-apple-ios17.0-macabi", "-isysroot", sdk,
                 "-iframework", frameworks, "-F", frameworks,
                 "-framework", "UIKit", "-framework", "Foundation", "-o", str(exe), str(program)],
                capture_output=True, text=True, timeout=600)
        except subprocess.TimeoutExpired:
            return "the fit took more than ten minutes to build", [], []
        if built.returncode != 0:
            return "the fit does not build: " + built.stderr.strip()[-3000:], [], []
        env = {k: v for k, v in os.environ.items() if k != "IOS32_LOADVIEW_FRAME"}
        try:
            ran = subprocess.run([str(exe)], capture_output=True, text=True, timeout=120, env=env)
        except subprocess.TimeoutExpired:
            return "the fit did not finish in two minutes", [], []
        logs = re.findall(r"(ios32: .*)$", ran.stderr, re.M)
        if ran.returncode != 0:
            return f"the fit exited {ran.returncode}: {ran.stderr.strip()[-2000:]}", ran.stdout.splitlines(), logs
        return "", ran.stdout.splitlines(), logs


@tier("mac")
def check_uikit_makes_a_table_controllers_view_with_no_size_and_the_fit_gives_it_the_frame() -> None:
    """Today's UIKit makes a code-built table controller's table 0x0; the fit gives it the application frame's size.

    Measured on Mac Catalyst's UIKit, outside any window and before any
    container sizes it: -[UITableViewController loadView] makes its table at
    0,0 0x0 with both sides flexible, plain or grouped, for a class made at
    run time as for UIKit's own, where a controller with no nib, a
    collection view controller and a navigation or tab bar controller's own
    view are the screen's size. A table that size, added to a view of the
    guest's with no frame of its own, is never asked for a cell. UIKit of iOS
    3 to 9 made it at the application frame, and a guest of the day sized a
    header from it and put it in its own panel with no frame.

    The fit (fitMadeViewToScreen, madeViewGrowth, madeViewSize) is cut from
    the bridge as it stands and run on UIKit's own views as guestLoadView runs
    it, after UIKit's -loadView: the screen the guest draws into, less twenty
    points where it shows a bar and the controller does not want full-screen
    layout, at the corner, the view's own mask kept; nothing for a view UIKit
    sized, whose controller is asked nothing; nothing for a navigation
    controller's root, another controller's child or a popover's content (a
    tab bar controller sizes its child itself as it is given it), and a table
    fitted before it is pushed is still sized by the navigation controller it
    is pushed on; nothing with IOS32_LOADVIEW_FRAME=0. Where it does nothing
    it asks the guest's own -wantsFullScreenLayout nothing. Each view given a
    size is said, four times a session, with its class and both sizes.
    """
    print("\nUIKit makes a table controller's view with no size, and the fit gives it the frame")
    error, lines, logs = _made_view_answers()
    check("the fit builds and runs with Mac Catalyst's UIKit", error, "")
    said = dict(line.split(": ", 1) for line in lines if ": " in line)
    measured = ["UIKit, a table view controller, plain", "UIKit, a table view controller, grouped",
                "UIKit, a table view controller of a class made at run time",
                "UIKit, a view controller with no nib", "UIKit, a collection view controller",
                "UIKit, a navigation controller's own view", "UIKit, a tab bar controller's own view"]
    check("UIKit makes a table controller's table 0x0, and the other views the screen's size, all flexible",
          [said.get(m) for m in measured],
          ["0x0 mask 18"] * 3 + ["the screen mask 18"] * 4)
    check("...and a table that size, added with no frame, is asked for no cell; fitted, for its three",
          (said.get("a table as UIKit made it, added with no frame"),
           said.get("a table fitted, added with no frame")),
          ("0 cells asked for, 0x0 mask 18", "3 cells asked for, 768x1004 mask 18"))
    given = ["a phone of 320x568 that shows the bar", "...that hides it, a grouped table",
             "a phone of 320x480 that shows the bar", "an iPad of 768x1024 that shows the bar",
             "...that hides it", "an iPad on its side, 1024x768, that shows the bar",
             "a controller that wants full-screen layout, the bar shown",
             "a view whose mask is its own", "a view with a width and no height",
             "with IOS32_LOADVIEW_FRAME=0"]
    check("the fit gives it the application frame's size, less the bar where the guest shows it, the mask its own",
          [said.get(g) for g in given],
          ["320x548 mask 18", "320x568 mask 18", "320x460 mask 18", "768x1004 mask 18",
           "768x1024 mask 18", "1024x748 mask 18", "320x568 mask 18",
           "320x548 mask 2", "320x548 mask 18", "0x0 mask 18"])
    check("...the full-screen controller's own answer asked once",
          [line for line in lines if line.startswith("...asked ")], ["...asked 1 times"])
    left = ["a view controller with no nib, sized by UIKit", "a table UIKit had sized",
            "a navigation controller's root", "a tab bar controller's child",
            "a child of a controller of the guest's own", "a popover's content",
            "...that root, once the navigation controller is laid out at 300x400",
            "a table fitted before it is pushed",
            "...once the navigation controller it is pushed on is laid out at 300x400"]
    check("...and leaves a view UIKit sized, asking nothing, and a container's child to its container",
          ([said.get(g) for g in left],
           [line for line in lines if line.startswith("...the controllers asked ")]),
          (["the screen mask 18", "100x50 mask 18", "0x0 mask 18", "the screen mask 18", "0x0 mask 18",
            "0x0 mask 18", "300x400 mask 18", "320x548 mask 18", "300x400 mask 18"],
           ["...the controllers asked 0 times"]))
    check("...nor the guest's own -wantsFullScreenLayout for a container's child or with the switch off",
          ([said.get(g) for g in ("a full-screen table, a navigation controller's root",
                                  "...another controller's child", "...a popover's content",
                                  "...with IOS32_LOADVIEW_FRAME=0")],
           [line for line in lines if line.startswith("...the guest's -wantsFullScreenLayout asked ")]),
          (["0x0 mask 18"] * 4, ["...the guest's -wantsFullScreenLayout asked 0 times"]))
    check("...and says so four times a session, with the class and both sizes",
          (len(logs), logs[0] if logs else None, logs[4] if len(logs) > 4 else None,
           said.get("a table in the next session")),
          (5, "ios32: GuestTable's view came out of UIKit's -loadView at 0,0 0x0; given 768x1004, "
              "the size UIKit of the day made it (the application frame's: the screen less the "
              "status bar), at the corner, 0,0; its autoresizing mask (18) is its own",
           "ios32: GuestTable's view came out of UIKit's -loadView at 0,0 0x0; given 320x548, "
           "the size UIKit of the day made it (the application frame's: the screen less the "
           "status bar), at the corner, 0,0; its autoresizing mask (18) is its own",
           "320x548 mask 18"))



@tier("mac")
def check_a_framework_table_controller_the_guest_made_is_given_the_frame() -> None:
    """A UITableViewController of the guest's whose table UIKit's own -loadView made gets the fit too.

    The fit of a view UIKit's -loadView made with no size ran from
    guestLoadView alone, which the bridge puts on the guest's own subclasses
    of UIViewController that have no -loadView of their own. A guest that
    made the framework's class itself -- [[UITableViewController alloc]
    initWithStyle:UITableViewStylePlain] -- or a subclass whose -loadView
    calls [super loadView], and asked it for its view before any window, got
    0,0 0x0, where an iPhone of iOS 9 answered 0,20 320x548 for both with the
    app linked against every SDK from 3.1 to 9.0 (tools/devprobe,
    UITableViewController.initWithStyle:plain.view.frame and
    UITableViewController.subclassWithItsOwnLoadView.initWithStyle:plain.view.frame).
    Now -[UITableViewController loadView] is followed, process-wide, by the
    fit for a controller the session's handle table names or of a class of
    the guest's own: the size the fit gives a guest class's view, at the
    corner, through its table as through its view, for a guest class's
    [super loadView] and a subclass of that class too; not one of the
    framework's class the guest was not handed (the launcher's own), not one
    a navigation controller is to size, nothing under IOS32_LOADVIEW_FRAME=0.
    What a guest's -loadView does after its [super loadView] -- a size of its
    own, 0x0 put back, a table of its own put in the place of UIKit's -- is
    the guest's, and a -loadView that makes its own table and never calls
    super is not fitted at all. The plain controller and the collection view
    controller, whose views come out the screen's size for the framework's
    class and for a subclass's [super loadView] alike, are not touched. Run
    on Mac Catalyst with the hook and the fit cut from the bridge: see
    _made_view_answers.
    """
    print("\na table controller of the guest's whose table UIKit's -loadView made is given the frame")
    error, lines, _ = _made_view_answers()
    check("the fit builds and runs with Mac Catalyst's UIKit", error, "")
    said = dict(line.split(": ", 1) for line in lines if ": " in line)
    check("a framework table controller the guest made is given the application frame's size, at "
          "the corner, asked for its view or its table",
          (said.get("a framework table controller the guest made, asked for its view"),
           said.get("...a grouped one asked for its table")),
          ("320x548 mask 18 at 0,0", "320x548 mask 18"))
    check("...and not one it was not handed, one a navigation controller sizes, or any under the switch",
          [said.get(k) for k in ("...one the guest was not handed",
                                 "...one pushed on a navigation controller before its view was asked for",
                                 "...with IOS32_LOADVIEW_FRAME=0")],
          ["0x0 mask 18"] * 3)
    check("...a guest class with no -loadView is fitted as its guestLoadView reaches UIKit's",
          said.get("...one of a guest class with no -loadView of its own, which guestLoadView sends to UIKit's"),
          "320x548 mask 18")
    check("a guest table controller whose -loadView calls [super loadView] is given the frame, at the "
          "corner, by its view or its table, handed or not, and so is a subclass of its class",
          [said.get(k) for k in ("a guest table controller whose -loadView calls super, asked for its view",
                                 "...one of that class, grouped, asked for its table",
                                 "...one UIKit made of it, which the guest was not handed",
                                 "...a subclass of it with no -loadView")],
          ["320x548 mask 18 at 0,0", "320x548 mask 18", "320x548 mask 18", "320x548 mask 18"])
    check("...what its -loadView does after super is the guest's, and a -loadView that never calls "
          "super is not fitted",
          [said.get(k) for k in ("...one whose -loadView then sizes the table itself",
                                 "...one whose -loadView then makes it 0x0 itself",
                                 "...one whose -loadView then puts a table of its own in its place",
                                 "...one whose -loadView makes its own table and never calls super")],
          ["200x100 mask 18", "0x0 mask 18", "0x0 mask 0", "0x0 mask 0"])
    check("...nor one a navigation controller sizes, nor any under the switch",
          [said.get(k) for k in ("...one of that class pushed on a navigation controller before its view "
                                 "was asked for",
                                 "...one of that class with IOS32_LOADVIEW_FRAME=0")],
          ["0x0 mask 18"] * 2)
    check("...and a plain or a collection view controller whose -loadView calls super is UIKit's, the "
          "screen's size, as the framework class's is",
          [said.get(k) for k in ("UIKit, a view controller of a guest class whose -loadView calls super",
                                 "UIKit, a collection view controller of a guest class whose -loadView "
                                 "calls super")],
          ["the screen mask 18"] * 2)
    check("...a plain framework controller is UIKit's, and the hook is put on once",
          (said.get("...a plain framework controller the guest made"),
           said.get("...the hook installed twice")),
          ("the screen mask 18", "320x548 mask 18"))
    src = read_source("core/src/bridge/objc_bridge.mm")
    bind = src[src.index("int ObjCBridge::bindClasses() {"):]
    bind = bind[:bind.index("\n#endif")]
    install = src[src.index("static void installFrameworkLoadViewFit(void) {"):]
    install = install[:install.index("\n}\n")]
    check("...installed by every session's bindClasses, on UITableViewController's own -loadView",
          ("installFrameworkLoadViewFit();" in bind,
           'objc_getClass("UITableViewController")' in install,
           "if (!class_addMethod(tvc, load, now, method_getTypeEncoding(m))) {" in install,
           "UIViewController" in install.replace("UIViewController* self", "")),
          (True, True, True, False))

@tier("mac")
def check_a_view_uikits_loadview_made_with_no_size_is_given_the_application_frame() -> None:
    """A view UIKit's -loadView made with a side of nought is given the application frame's size, and no other.

    UIKit of iOS 3 to 9 made a code-built controller's view at the
    application frame -- a table view controller's table at [[UIScreen
    mainScreen] applicationFrame] -- and a guest of the day could read
    [self view] after -initWithStyle:, size a header from it, and add the
    table to a panel of its own with no frame. Today's UIKit makes that table
    0x0 for its container to size, and in such a panel it stays 0x0 and asks
    for no cell: an iPad screen of a universal game showed an empty list.

    The probe's words say what the frame needs: "bar" a guest that shows the
    status bar, "nobar" one that hides it, then "full" a controller that
    wants full-screen layout, "child" one a container or a popover sizes.
    """
    if not M32RUN.exists():
        check("a view -loadView made with no size is given the application frame's size", "no m32run", "m32run")
        return

    def ask(cases, env=None):
        r = subprocess.run([str(M32RUN), "--made-view", *cases], capture_output=True,
                           text=True, timeout=30, env=env)
        got = {line.split("\t")[0]: line.split("\t")[1]
               for line in r.stdout.strip().splitlines() if "\t" in line}
        return [got.get(c) for c in cases]
    env = {k: v for k, v in os.environ.items() if k != "IOS32_LOADVIEW_FRAME"}
    # The phones and the iPad, the bar shown and hidden; a screen on its side
    # is the surface the guest draws into, the bar off its height.
    cases = ["0x0@320x568/bar", "0x0@320x568/nobar", "0x0@320x480/bar", "0x0@320x480/nobar",
             "0x0@768x1024/bar", "0x0@768x1024/nobar", "0x0@1024x768/bar", "0x0@568x320/nobar",
             # A controller that wants full-screen layout gets the whole
             # screen; a container's child or a popover's content is left.
             "0x0@320x568/bar/full", "0x0@768x1024/bar/child", "0x0@320x568/nobar/full/child",
             # Nought on one side is enough; a view UIKit sized, however
             # small, is kept.
             "320x0@320x568/bar", "0x548@320x568/bar", "320x548@320x568/bar", "1x1@768x1024/nobar",
             "960x600@320x568/bar",
             # Words out of place are no question.
             "0x0@320x568", "0x0@320x568/full", "0x0@320x568/bar/bar", "0x0@320x568/bar/full/full"]
    check("a view -loadView made with no size is given the application frame's size, on a phone and an iPad",
          ask(cases, env),
          ["320x548", "320x568", "320x460", "320x480",
           "768x1004", "768x1024", "1024x748", "568x320",
           "320x568", "kept", "kept",
           "320x548", "320x548", "kept", "kept",
           "kept",
           "?", "?", "?", "?"])
    switched = ["0x0@320x568/bar", "0x0@768x1024/nobar"]
    check("...and IOS32_LOADVIEW_FRAME=0 leaves it as UIKit made it, apart from IOS32_ARCHIVED_GROW",
          (ask(switched, dict(env, IOS32_LOADVIEW_FRAME="0")),
           ask(switched, dict(env, IOS32_ARCHIVED_GROW="0"))),
          (["kept", "kept"], ["320x548", "768x1024"]))


@tier("anywhere")
def check_the_made_view_fit_is_uikits_loadview_answer_and_no_other() -> None:
    """The fit runs where UIKit's own -loadView made the view, and not on a nib's.

    guestLoadView reads a guest controller's nib itself; only where there is
    none, or the nib gave no view, does UIKit's -loadView run -- and that is
    the view that may come out 0x0. A nib's view is the archived rule's
    (fitArchivedViewToScreen), and is not fitted twice. The fit asks the
    same frame the archived up half does -- the guest's bar now, the
    controller's full-screen layout, its container -- through the same
    helpers, with a switch of its own, and says each view it fits on a
    budget kept per session, not per process.
    """
    src = read_source("core/src/bridge/objc_bridge.mm")
    body = src[src.index("void guestLoadView(id self, SEL cmd) {"):]
    body = body[:body.index("\n#else")]
    nib = body[:body.index("// UIKit's own answer, which is still the right one whenever it has one.")]
    made = body[body.index("sup(self, cmd);"):]
    check("the fit is made after UIKit's own -loadView, once, and not on the nib's path",
          (body.count("fitMadeViewToScreen("), "fitMadeViewToScreen(" in nib,
           made.find("fitMadeViewToScreen((UIViewController*)self);")
           < made.find("if ([(UIViewController*)self isViewLoaded]) return;")
           if "fitMadeViewToScreen((UIViewController*)self);" in made else False),
          (1, False, True))
    fit = src[src.index("static void fitMadeViewToScreen(UIViewController* vc) {"):]
    fit = fit[:fit.index("\n}\n")]
    arch = src[src.index("static void fitArchivedViewToScreen(UIViewController* vc, NSString* nib) {"):]
    arch = arch[:arch.index("\n}\n")]
    grow = src[src.index("double madeViewGrowth(bool in_container, bool shows_bar, bool full_screen) {"):]
    grow = grow[:grow.index("\n}\n")]
    agrow = src[src.index("double archivedViewGrowth(bool resizes, bool in_container, bool shows_bar, bool full_screen) {"):]
    agrow = agrow[:agrow.index("\n}\n")]
    check("...asking the bar, full-screen layout and the container as the archived up half asks them",
          ("aContainerSizesTheView(vc)" in fit and "aContainerSizesTheView(vc)" in arch,
           "b->guestShowsTheStatusBarNow()" in fit,
           'controllerSays(vc, "wantsFullScreenLayout", false)' in fit,
           "return applicationFrameBar(shows_bar, full_screen);" in grow
           and "return applicationFrameBar(shows_bar, full_screen);" in agrow,
           'getenv("IOS32_LOADVIEW_FRAME")' in grow and "IOS32_ARCHIVED_GROW" not in grow,
           "if (in_container) return -1;" in grow,
           "screenOverride()" in fit and "screenBoundsOverride" not in fit),
          (True, True, True, True, True, True, True))
    # Nothing is asked of the controller for a view UIKit sized, a
    # container's child or with the switch off: a guest's
    # -wantsFullScreenLayout is the guest's code.
    def before(first: str, then: str) -> bool:
        return first in fit and then in fit and fit.index(first) < fit.index(then)
    check("...asking the guest nothing for a view UIKit sized, a container's child or with the switch off",
          (before("if (had.size.width > 0 && had.size.height > 0) return;", "controllerSays("),
           before("if (madeViewGrowth(in_container, false, false) < 0) return;", "controllerSays("),
           "const bool in_container = aContainerSizesTheView(vc);" in fit),
          (True, True, True))
    sends = read_source("core/include/ios32/objc_bridge/sends_classes.h")
    # The budget is the bridge's, kept where its other state is.
    member = sends.index("    int made_views_said_ = 0;") if "    int made_views_said_ = 0;" in sends else -1
    above = sends[:member] if member >= 0 else ""
    check("...and says each view it fits, four times a session",
          ("if (b && b->madeViewSaid(4)) {" in fit, "static int" not in fit,
           "bool madeViewSaid(int n) { return made_views_said_ < n ? ++made_views_said_, true : false; }"
           in sends,
           above.rfind("public:") < above.rfind("private:") if member >= 0 and "private:" in above
           else member >= 0 and "public:" not in above,
           "came out of UIKit's -loadView at %.0f,%.0f %.0fx%.0f; given " in fit
           and "at the corner, 0,0" in fit),
          (True, True, True, True, True))
    check("the switch and the line are in docs/debugging.md, the rule in docs/uikit.md",
          ("IOS32_LOADVIEW_FRAME=0" in read_source("docs/debugging.md"),
           "came out of UIKit's -loadView" in read_source("docs/debugging.md"),
           "fitMadeViewToScreen" in read_source("docs/uikit.md")),
          (True, True, True))


@tier("local")
def check_a_tab_keeps_the_name_its_nib_gave_it() -> None:
    """A guest's own title does not travel up to its tab bar item.

    -[UIViewController setTitle:] names the controller, and UIKit of this era
    carries that name up: a title set on the root of a navigation controller
    reaches the *navigation controller's* tab bar item, which is the one on the
    screen. iOS of the guest's own era did not -- a child's title stayed with
    the child and the tab kept whatever the nib gave it.

    The case is read out of a staged main nib here rather than described: a
    guest's tabs may be UITabBarSystemItems, so their names are UIKit's own and
    are not strings in the app at all. A tab's controller that sets a title
    meant for the navigation bar had the tab underneath it read that title
    where a phone of 2012 read the system item's name.

    Restored rather than refused, and only where there was a name to lose: a
    tab bar item with no title of its own is one whose name has always come
    from the controller.
    """
    print("\na tab keeps the name its nib gave it")
    src = read_source("core/src/bridge/objc_bridge.mm")
    body = src[src.index("void guestSetTitle(id self, SEL cmd, id title) {"):]
    body = body[:body.index("\n#else")]
    check("UIKit's own -setTitle: still runs", "if (sup) sup(self, cmd, title);" in body,
          True)
    check("...the item pinned is the navigation controller's, not the guest's own",
          "vc.navigationController" in body and "nav.tabBarItem" in body, True)
    check("...and a controller that is its own navigation controller pins nothing",
          "nav != (UIViewController*)vc" in body, True)
    check("a tab with no name of its own is left to take the controller's",
          "if (!was.length" in body, True)
    check("...and one that did not change is left alone",
          "[item.title isEqualToString:was]" in body, True)
    install = src[src.index('if (Class vc = objc_getClass("UIViewController")) {'):]
    install = install[:install.index("if (fresh) {")]
    check("it is installed only where the guest does not answer for itself",
          'guest_owns(sel_registerName("setTitle:"), (IMP)guestSetTitle)' in install,
          True)

    # The nib's own record of what the tabs are. A NIBArchive is a flat table
    # of objects, keys and values; this reads it rather than searching the file
    # for strings, because the point is which *system item* each tab is -- and
    # a system item is a number, not a name.
    staged = _staged("system_item_tabs", "check_a_tab_keeps_the_name_its_nib_gave_it")
    if not staged:
        return
    exe, known = staged
    nib = exe.parent / known["main_nib"]
    if not nib.exists():
        return
    import struct
    d = nib.read_bytes()
    check("it is a NIBArchive", d[:10] == b"NIBArchive", True)
    pos = 10
    def u32():
        nonlocal pos
        v = struct.unpack_from("<I", d, pos)[0]
        pos += 4
        return v
    u32(), u32()
    oc, oo, kc, ko, vc_, vo, cc, co = (u32() for _ in range(8))
    def varint(p):
        v = sh = 0
        while True:
            b = d[p]
            p += 1
            v |= (b & 0x7F) << sh
            sh += 7
            if b & 0x80:
                return v, p
    keys = []
    p = ko
    for _ in range(kc):
        n, p = varint(p)
        keys.append(d[p:p + n].decode())
        p += n
    classes = []
    p = co
    for _ in range(cc):
        n, p = varint(p)
        ex, p = varint(p)
        p += 4 * ex
        classes.append(d[p:p + n].rstrip(b"\0").decode())
        p += n
    sizes = {0: 1, 1: 2, 2: 4, 3: 8, 6: 4, 7: 8}
    vals = []
    p = vo
    for _ in range(vc_):
        ki, p = varint(p)
        t = d[p]
        p += 1
        v = None
        if t in sizes:
            v = int.from_bytes(d[p:p + sizes[t]], "little")
            p += sizes[t]
        elif t == 8:
            n, p = varint(p)
            v = d[p:p + n]
            p += n
        elif t == 10:
            p += 4
        vals.append((keys[ki], v))
    system_items = []
    p = oo
    for _ in range(oc):
        ci, p = varint(p)
        vi, p = varint(p)
        n, p = varint(p)
        if classes[ci] == "UITabBarItem":
            for k, v in vals[vi:vi + n]:
                if k == "UISystemItem":
                    system_items.append(v)
    # UITabBarSystemItem's numbers, as the nib archives them.
    check("the guest's tabs are the era's own system items",
          sorted(system_items) == known["system_items"], True)
    # And the name the first tab took instead is the app's, out of its binary.
    if exe.exists():
        raw = exe.read_bytes()
        check("...the name that replaced one of them is the app's own",
              known["title"].encode("utf-16-le") in raw, True)
        # The app may carry the system items' names of its own as well -- in a
        # setting of its own, say -- which is exactly why the tab bar was worth
        # reading out of the nib instead: what is on the tabs is UIKit's, and
        # the two are spelled the same.
        check("...while its own spelling of a system item's name belongs elsewhere",
              raw.count(known["system_item_name"].encode("utf-16-le"))
              > raw.count(known["title"].encode("utf-16-le")), True)


@tier("local")
def check_a_titled_section_keeps_its_height() -> None:
    """A section header with a title is as tall as the title needs.

    -[UITableView sectionHeaderHeight] is taken literally now: the header is
    that tall and the title is laid out against its bottom, so a value smaller
    than the title needs puts the label above the header and the scroll view
    clips it. UIKit of the guest's era treated the property as a floor and grew
    a titled header to fit.

    It is not a value an app of that era chose. Interface Builder archives 10.0
    for a grouped table because 10.0 is what it shows, and a staged nib of a
    grouped table with titled sections carries exactly that -- read out of the
    nib here rather than described. A first section's label ended up at
    y = -12 in a header 10 tall, so the top of the list was cut off, and a last
    section's footer was squashed under the cell above it.

    Answered per section rather than by moving the table's own property,
    because a section with no title is a plain gap and that gap is the number
    the app really did choose. Installed only on a class that answers for its
    titles and not for its heights: a guest that names a height means it.
    """
    print("\na titled section keeps its height")
    src = read_source("core/src/bridge/objc_bridge.mm")
    body = src[src.index("double guestSectionHeight(id self, SEL cmd,"):]
    body = body[:body.index("\n#else")]
    check("a section with a title is measured by UIKit",
          "return UITableViewAutomaticDimension;" in body, True)
    # And the other half, which is not a detail: with no title this has to
    # answer exactly what UIKit answers with no delegate method at all, or it
    # changes a layout it was never asked about. Returning the table's own
    # number put a grey band over the first row of a guest's plain table.
    check("...a plain table's untitled section gets nothing, as UIKit gives it",
          "if (tv.style != UITableViewStyleGrouped) return 0;" in body, True)
    check("...and a grouped one keeps the gap the app chose",
          "tv.sectionFooterHeight" in body and "tv.sectionHeaderHeight" in body,
          True)
    check("...header and footer are told apart by the selector, not by a flag",
          "cmd == @selector(tableView:heightForFooterInSection:)" in body, True)
    install = src[src.index('std::pair<const char*, IMP>{"Header"'):]
    install = install[:install.index("\n\n")]
    check("it is installed only where the class answers for its titles",
          'std::string("tableView:titleFor") + pair.first + "InSection:"' in install,
          True)
    check("...and never over a height the guest names itself",
          "implements(t) && !implements(h)" in install, True)
    # Read off the method lists, because a miss in class_getInstanceMethod is a
    # +resolveInstanceMethod: send -- the class's +initialize, at bind, before
    # the guest runs -- and a CALayer subclass's +needsDisplayForKey: answered
    # NO there for good.
    check("...the class being built counted as the guest's, though it is not in the set yet",
          "if (c != cls && !isSynthesisedClass((const void*)c))" in install, True)
    # And the encoding lookup every guest method's registration makes, which
    # on a metaclass sent +resolveClassMethod: to the guest's class above it.
    adds = src[src.index("int ObjCBridge::addGuestMethods("):]
    adds = adds[:adds.index("\n}\n")]
    check("the method registration reads the guest classes above it off their lists",
          "std::unordered_map<SEL, Method> above;" in adds
          and "else if (host_above) m = class_getInstanceMethod(host_above, sel);" in adds
          and "category ? target : class_getSuperclass(target), sel)" not in adds, True)
    check("...which is read off the guest's method lists, not asked of the runtime",
          "class_copyMethodList(c, &n)" in install
          and "!isSynthesisedClass((const void*)c))" in install, True)

    # The nib's own record. UISectionHeaderHeight is a value in the archive,
    # not a string, so this reads it rather than searching the file.
    staged = _staged("titled_grouped_sections", "check_a_titled_section_keeps_its_height")
    if not staged:
        return
    exe, known = staged
    nib = exe.parent / known["nib"]
    if not nib.exists():
        return
    import struct
    d = nib.read_bytes()
    pos = 10
    def u32():
        nonlocal pos
        v = struct.unpack_from("<I", d, pos)[0]
        pos += 4
        return v
    u32(), u32()
    oc, oo, kc, ko, vc_, vo, cc, co = (u32() for _ in range(8))
    def varint(p):
        v = sh = 0
        while True:
            b = d[p]
            p += 1
            v |= (b & 0x7F) << sh
            sh += 7
            if b & 0x80:
                return v, p
    keys = []
    p = ko
    for _ in range(kc):
        n, p = varint(p)
        keys.append(d[p:p + n].decode())
        p += n
    heights = []
    p = vo
    sizes = {0: 1, 1: 2, 2: 4, 3: 8, 6: 4, 7: 8}
    for _ in range(vc_):
        ki, p = varint(p)
        t = d[p]
        p += 1
        v = None
        if t == 6:
            v = struct.unpack_from("<f", d, p)[0]
        elif t == 7:
            v = struct.unpack_from("<d", d, p)[0]
        if t in sizes:
            p += sizes[t]
        elif t == 8:
            n, p = varint(p)
            p += n
        elif t == 10:
            p += 4
        if keys[ki] in ("UISectionHeaderHeight", "UISectionFooterHeight"):
            heights.append((keys[ki], v))
    check("the guest's nib really archives a 10-point header",
          ("UISectionHeaderHeight", known["header_height"]) in heights, True)
    check("...and a 10-point footer with it",
          ("UISectionFooterHeight", known["footer_height"]) in heights, True)
    # ...and the class really does answer for its titles and not its heights.
    # Read out of that one class's method list: the selector may be in the
    # binary either way, because another of the app's controllers can name a
    # height, and a search of the whole file says the opposite of the truth.
    mo = MachO(exe.read_bytes())
    def u32(a):
        b = mo.read(a, 4)
        return int.from_bytes(b, "little") if b and len(b) == 4 else 0
    def cstr(a):
        out = bytearray()
        for i in range(256):
            c = mo.read(a + i, 1)
            if not c or c == b"\0":
                break
            out += c
        return out.decode("utf8", "replace")
    sec = mo.section("__DATA", "__objc_classlist")
    selectors: list[str] = []
    for i in range(sec.size // 4 if sec else 0):
        cls = u32(sec.addr + i * 4)
        ro = u32(cls + 16) & ~3
        if cstr(u32(ro + 16)) != known["controller"]:
            continue
        ml = u32(ro + 20)
        entsize, n = u32(ml), u32(ml + 4)
        selectors = [cstr(u32(ml + 8 + k * entsize)) for k in range(n)]
        break
    check("its controller answers for its section titles",
          "tableView:titleForHeaderInSection:" in selectors, True)
    check("...and names no height of its own",
          any(s.startswith("tableView:heightFor") for s in selectors), False)


@tier("anywhere")
def check_a_move_that_moved_nothing_is_not_a_move() -> None:
    """A -touchesMoved: for a touch that is where the guest was told it is.

    A modern UITouch carries force, contact radius and tilt as well as a
    position, and iOS delivers -touchesMoved: when any of them changes. A
    finger resting on the glass therefore produces a stream of moves at exactly
    the position it was already at. The hardware these apps were built for
    reported a move when the touch moved and at no other time.

    A game that reads its input as edges is what the difference costs, and
    IOS32_SELWATCH is what says so. Such a game records a press and a move as
    two states of one touch, turns the record into an edge once a frame, and
    reads the edge once a frame. Six taps on the phone: five where
    -touchesMoved: arrived with no frame at all between it and -touchesBegan:,
    so the move overwrote the press before the game could see it, and all five
    did nothing; one with no move at all, three frames, which worked. The moved
    point is not near the pressed point -- it is the same bits in r2:r3 for
    both.

    Compared against what the guest was last told rather than against
    -previousLocationInView:. Those are not the same point: iOS revises a
    touch's estimated properties between deliveries, so the previous location
    differs in its low bits from the location the guest was handed, and the
    first version of this compared against it and never once fired.
    """
    print("\na move that moved nothing is not a move")
    src = read_source("core/src/bridge/objc_bridge.mm")
    body = src[src.index("bool touchSetMoved(id set) {"):]
    body = body[:body.index("\n}")]
    check("a touch is compared with where the guest was told it is",
          "g_touch_seen.find((__bridge const void*)touch)" in body
          and "[touch locationInView:nil]" in body
          and "sameToTheGuest(at, it->second)" in body, True)

    # ...and at the guest's precision, which is the whole of it: the two
    # deliveries differ in the host's doubles and are the same number by the
    # time they are narrowed for a 32-bit CGFloat.
    narrow = src[src.index("bool sameToTheGuest(CGPoint a, CGPoint b) {"):]
    narrow = narrow[:narrow.index("\n}")]
    check("...compared as the guest's own CGFloat, not as the host's double",
          "static_cast<float>(a.x) == static_cast<float>(b.x)" in narrow
          and "static_cast<float>(a.y) == static_cast<float>(b.y)" in narrow,
          True)
    check("...and not with -previousLocationInView:, which is a different point",
          "previousLocationInView" not in body, True)
    check("a touch nothing was recorded for is passed on",
          "if (it == g_touch_seen.end()) return true;" in body, True)
    check("an empty set is not a stationary one",
          "if (!touches.count) return true;" in body, True)
    check("...nor is anything that is not a touch",
          "if (![one isKindOfClass:[UITouch class]]) return true;" in body, True)
    check("...and a set with one touch that moved is a move",
          "moved = true;" in body and "return moved;" in body, True)
    check("...with the recorded point moved only when it did",
          "it->second = at;" in body
          and body.index("if (!sameToTheGuest") < body.index("it->second = at;"),
          True)

    seen = src[src.index("void noteTouchesDelivered(const char* selector, id set) {"):]
    seen = seen[:seen.index("\n}")]
    check("a began records where the guest was told",
          "g_touch_seen[(__bridge const void*)touch] =" in seen, True)
    check("...an ended forgets it",
          'strncmp(selector, "touchesEnded", 12) == 0' in seen
          and 'strncmp(selector, "touchesCancelled", 16) == 0' in seen
          and "g_touch_seen.erase((__bridge const void*)touch);" in seen, True)
    check("...and a leak cannot suppress a real move",
          "if (g_touch_seen.size() > 64) g_touch_seen.clear();" in seen, True)

    entry = src[src.index("void trampolineEntry(ffi_cif* cif, void* ret,"
                          " void** avalues, void* user) {"):]
    entry = entry[:entry.index("noteGuestDeath")]
    check("the guest is not called for a move that moved nothing",
          't->selector == "touchesMoved:withEvent:"' in entry
          and "if (!touchSetMoved(set)) {" in entry, True)
    check("...and it is dropped before the turn is asked for",
          entry.index("touchSetMoved") < entry.index("claimDisplayTick"), True)
    check("...leaving the return buffer as the raise path does",
          "t->shape->ret_fields.empty() ? sizeof(uint64_t)" in entry, True)
    check("...only where UIKit exists",
          "#if TARGET_OS_IPHONE" in entry, True)


@tier("anywhere")
def check_a_table_added_by_the_guest_loads_on_the_next_turn() -> None:
    """A table's counts asked inside the guest's -addSubview: wait a turn.

    iOS 27 loads a table as it moves into a window; the UIKit of the era did
    it at the first layout. A guest controller's -init adds its list, whose row
    count asks for the shared controller that -init has not finished making --
    and it recursed through every slice.
    """
    print("\na table added by the guest loads on the next turn")
    src = read_source("core/src/bridge/objc_bridge.mm")
    tramp = src[src.index("void trampolineCall(ffi_cif* cif, void* ret, void** avalues, Trampoline* t) {"):]
    tramp = tramp[:tramp.index("// -release from the frameworks on a guest instance")]
    check("trampolineCall answers a table's counts with none while the guest adds views, and reloads it later",
          ("t_guest_adding_views > 0" in tramp,
           't->selector == "numberOfSectionsInTableView:"' in tramp,
           't->selector == "tableView:numberOfRowsInSection:"' in tramp,
           "[now reloadData];" in tramp),
          (True, True, True, True))
    # Inside the guest's -addSubview:, so the weak table of tables to reload
    # is asked and written in a pool of its own: a weak table reads back what
    # it finds as a retain and an autorelease, into the guest's pool otherwise.
    pool = tramp.find("@autoreleasepool {\n                if (![pending containsObject:table]) {")
    check("...the tables waiting are asked and named in a pool of its own",
          0 <= pool < tramp.find("[pending addObject:table];"), True)
    check("...and both send paths count the guest's -addSubview: family",
          (src.count("const GuestAddsViews adding(sel_getName(sel));"),
           src.count("const GuestAddsViews adding(sel_name);"),
           'strncmp(sel, "insertSubview:", 14)' in src),
          (1, 1, True))


@tier("anywhere")
def check_kvc_and_settle_echoes_are_answered() -> None:
    """Two loops through the host that a guest getter set off.

    A guest's CAAnimation category -name may be [self valueForKey:@"name"];
    for an unset name today's Core Animation finds the category again. And a
    -view override may send [super view], whose settle re-insets the
    controller, which asks for -view again.
    """
    print("\nkvc and settle echoes are answered")
    src = read_source("core/src/bridge/objc_bridge.mm")
    tramp = src[src.index("void trampolineCall(ffi_cif* cif, void* ret, void** avalues, Trampoline* t) {"):]
    tramp = tramp[:tramp.index("// A framework calling a Foundation method a guest category took over gets")]
    check("a category getter asked again by KVC from inside itself is answered without the guest",
          ("t_guest_asking_kvc > 0 &&" in tramp, "kvc_echo_guard.inside = &inside;" in tramp,
           src.count("const GuestAsksKVC asking("), 'strcmp(sel, "valueForKey:") != 0' in src),
          (True, True, 2, True))
    check("...and a controller's settle does not run inside itself",
          ("static thread_local std::vector<void*> settling;" in src,
           "if (std::find(settling.begin(), settling.end(), receiver) != settling.end()) return;" in src),
          (True, True))


@tier("anywhere")
def check_a_nil_cell_is_answered_with_a_dequeued_blank() -> None:
    """A collection view's nil cell does not end the launcher.

    A data source that answers nil for a cell has UIKit raise out of its own
    layout. A collection view only takes a cell it dequeued, so the blank one
    is registered and dequeued.

    The answer is read once for a call, when the call is left. A guard that
    was filled by assigning another to it had that other destroyed on the
    spot, before the guest had run, and its check read the return slot as it
    was handed over: a word nothing had written. Where that word was zero a
    blank cell was dequeued, and said to have been given, for a data source
    that had not been asked yet. So the guard cannot be copied or assigned, is
    armed where it stands, and empties the slot as it is armed.
    """
    print("\na nil cell is answered with a dequeued blank")
    src = read_source("core/src/bridge/objc_bridge.mm")
    fn_ = src[src.index("static id blankCellFor(int kind, void** avalues) {"):]
    fn_ = fn_[:fn_.index("\n}\n")]
    tramp = src[src.index("void trampolineCall(ffi_cif* cif, void* ret, void** avalues, Trampoline* t) {"):]
    tramp = tramp[:tramp.index("// A table's counts asked while the guest is still putting it into a view")]
    guard = src[src.index("struct NilCellGuard {"):]
    guard = guard[:guard.index("\n};\n")]
    dtor = guard[guard.index("~NilCellGuard() {"):]
    check("the answer is read once, by the guard that was armed: it is not copied or assigned",
          ("NilCellGuard(const NilCellGuard&) = delete;" in guard,
           "NilCellGuard& operator=(const NilCellGuard&) = delete;" in guard,
           re.search(r"nil_cell\s*=[^=]", src) is not None,
           re.findall(r"nil_cell\.arm\(([^)]*)\);", tramp),
           src.count("nil_cell.arm(")),
          (True, True, False, ["ret, avalues, 2", "ret, avalues, 1"], 2))
    check("...out of a slot that was emptied when it was armed, and filled as before",
          ("void arm(void* slot, void** values, int which) {\n"
           "        *static_cast<id*>(slot) = nil;" in guard,
           "if (!kind || !ret || std::uncaught_exceptions()) return;\n"
           "        if (const id cell = *static_cast<id*>(ret)) {" in dtor,
           "*static_cast<id*>(ret) = blankCellFor(kind, avalues);" in dtor),
          (True, True, True))
    check("trampolineCall guards both cell callbacks, and a collection view's blank is dequeued",
          ("NilCellGuard nil_cell;" in tramp,
           't->selector == "collectionView:cellForItemAtIndexPath:"' in tramp,
           "registerClass:UICollectionViewCell.class forCellWithReuseIdentifier:kBlank" in fn_,
           "dequeueReusableCellWithReuseIdentifier:kBlank forIndexPath:ip" in fn_,
           "std::uncaught_exceptions()" in src),
          (True, True, True, True, True))
    # The weak table of the collection views it has registered for is asked
    # and written inside a layout the guest may have asked for, so in a pool
    # of its own: a weak table reads back what it finds as a retain and an
    # autorelease. The cell is answered outside it.
    pool = fn_.find("@autoreleasepool {")
    check("...the table of collection views registered for is asked in a pool of its own, and the "
          "cell is dequeued after it",
          (0 <= pool < fn_.find("[registered containsObject:cv]")
           < fn_.find("[registered addObject:cv];")
           < fn_.find("\n    }\n", pool)
           < fn_.find("return [cv dequeueReusableCellWithReuseIdentifier:")),
          True)


@tier("local")
def check_a_container_that_is_not_one_is_not_the_frameworks() -> None:
    """A guest's -navigationController that answers no navigation controller is not UIKit's.

    A view controller of the era could override -navigationController to
    answer an object of its own that only imitates one: a UIViewController
    subclass with the public methods. The UIKit it ran on sent the answer
    those and nothing else. Today's takes it for the class the getter is
    declared to return and sends it that class's private messages -- laying
    out safe areas it sends -_isLayingOutTopViewController -- which the
    imitation does not recognize, and the raise comes out of UIKit's layout
    above any frame of this bridge's.

    A framework asking is answered by the getter of the first class under the
    guest's where the guest's answer is not of the class: nil, for a
    controller no real container holds. The guest's own sends branch to its
    function and never see the guard; a send of its own that goes the long
    way, and anything under its -valueForKey:, is left its answer too.
    **m32run --containerkind** makes the two host classes this host lacks and
    asks all three ways; IOS32_CONTAINER_KIND=0 is the arm that hands a
    framework the imitation.

    The check is made once for a call, when the call is left. A guard that
    was filled by assigning another to it had that other destroyed on the
    spot, before the guest had run, and its check read the return slot as it
    was handed over: a word of the closure's frame that nothing had written.
    Where that word was two of the guest's side by side, object_getClass
    faulted on it and the launcher ended, on the first layout of a screen
    whose getter a framework asked. So the guard cannot be copied or assigned,
    is armed where it stands, empties the slot as it is armed, and asks the
    class of what it finds there by reading the isa, which refuses what is no
    object. It is armed only where the slot is one object pointer: a method
    of the name that answers anything else is not looked at.
    """
    print("\na container that is not one is not the frameworks'")
    src = read_source("core/src/bridge/objc_bridge.mm")
    table = src[src.index("static ContainerGetter g_container_getters[] = {"):]
    table = table[:table.index("\n};\n")]
    check("the getters and the classes their answers are taken for",
          [(g, k) for g, k in re.findall(r'\{"(\w+)", "(\w+)", sel_registerName\("\w+"\), Nil\}',
                                         table)],
          [("navigationController", "UINavigationController"),
           ("tabBarController", "UITabBarController"),
           ("splitViewController", "UISplitViewController"),
           ("parentViewController", "UIViewController")])
    check("...each selector registered once and compared as a pointer",
          (all(f'{{"{g}", "{k}", sel_registerName("{g}"), Nil}}' in table
               for g, k in (("navigationController", "UINavigationController"),
                            ("tabBarController", "UITabBarController"),
                            ("splitViewController", "UISplitViewController"),
                            ("parentViewController", "UIViewController"))),
           "if (g_container_getters[i].sel == sel) return i + 1;" in src),
          (True, True))
    guard = src[src.index("struct ContainerKindGuard {"):]
    guard = guard[:guard.index("\n};\n")]
    check("an answer that is nil or of the class is left, by the class chain and unmessaged",
          ("if (!which || !ret || std::uncaught_exceptions()) return;" in guard,
           "if (!answered || !g.cls) return;" in guard,
           "if (!answered_cls || classDescendsFrom(answered_cls, g.cls)) return;" in guard,
           re.search(r"\[\w+ isKindOfClass:", guard) is not None),
          (True, True, True, False))
    dtor = guard[guard.index("~ContainerKindGuard() {"):]
    check("...read once, by the guard that was armed: it is not copied or assigned",
          ("ContainerKindGuard(const ContainerKindGuard&) = delete;" in guard,
           "ContainerKindGuard& operator=(const ContainerKindGuard&) = delete;" in guard,
           re.search(r"container_kind\s*=[^=]", src) is not None,
           src.count("container_kind.arm(")),
          (True, True, False, 1))
    check("...out of a slot that was emptied when it was armed",
          ("void arm(ObjCBridge* bridge, void* slot, id receiver, uint8_t getter) {\n"
           "        *static_cast<id*>(slot) = nil;" in guard,
           dtor.count("static_cast<id*>(ret)"),
           "const id answered = *static_cast<id*>(ret);" in dtor,
           "*static_cast<id*>(ret) = theirs;" in dtor),
          (True, 2, True, True))
    check("...and its class asked by reading the isa, never of a word that may be no object",
          ("static const void* classOf(id obj) { return nativeClassOf((const void*)obj); }" in guard,
           "const void* answered_cls = classOf(answered);" in dtor,
           "theirs_cls = theirs ? classOf(theirs) : nullptr;" in dtor,
           re.findall(r"object_getClass\((\w+)\)", guard),
           "class_getName((Class)answered_cls), g.kind," in dtor),
          (True, True, True, ["self_obj"], True))
    check("...any other is answered by the first class under the guest's",
          ("while (native && b->isSynthesisedClass((const void*)native))\n"
           "            native = class_getSuperclass(native);" in guard,
           "b->displacedImplementation((const void*)self_obj, g.name)" in guard,
           "if (!imp && native && class_respondsToSelector(native, g.sel))\n"
           "                imp = class_getMethodImplementation(native, g.sel);" in guard,
           "if (imp) theirs = ((id (*)(id, SEL))imp)(self_obj, g.sel);" in guard),
          (True,) * 4)
    check("...once, and only with an answer that is of the class itself",
          ("if (answering == 0) {" in guard,
           "if (!classDescendsFrom(theirs_cls, g.cls)) theirs = nil;" in guard),
          (True, True))
    check("...and said once for a class and a getter",
          ("said.emplace((const void*)cls, which).second" in guard,
           "answered an object of class %s, which is no %s; " in guard),
          (True, True))
    tramp = src[src.index("void trampolineCall(ffi_cif* cif, void* ret, void** avalues, Trampoline* t) {"):]
    tramp = tramp[:tramp.index("// A table's counts asked while the guest is still putting it into a view")]
    arm = tramp[tramp.index("ContainerKindGuard container_kind;"):]
    arm = arm[:arm.index("NilCellGuard nil_cell;")]
    check("trampolineCall arms it for a method with no argument that answers an object",
          ("if (ret && self_obj && b && !t->block && !t->function && !t->imp_block) {" in arm,
           "if (t->shape->args.size() == 2 && t->shape->ret.is_object &&\n"
           "                !t->shape->ret.is_block && t->shape->ret_fields.empty() &&\n"
           "                cif->rtype == &ffi_type_pointer) {" in arm,
           "containerGetterNamed(t->selector)" in arm,
           "container_kind.arm(b, ret, self_obj, static_cast<uint8_t>(getter - 1));" in arm),
          (True,) * 4)
    check("...asking each trampoline's name once, and every other one a byte",
          ("uint8_t getter = t->container.load(std::memory_order_relaxed);" in arm,
           "t->container.store(getter, std::memory_order_relaxed);" in arm,
           arm.count("t->selector")),
          (True, True, 1))
    check("...not under the guest's -valueForKey:, nor for a send of its own, nor switched off",
          ("getter > 1 && t_guest_asking_kvc == 0 && !object_isClass(self_obj) &&" in arm,
           "containerKindGuarded() && !guestAsksContainer(self_obj, getter - 1)" in arm,
           'getenv("IOS32_CONTAINER_KIND")' in src),
          (True, True, True))
    check("a guest's send that reaches a framework's is on the list while it is out",
          (src.count("const GuestAsksContainer asking_container((void*)receiver, sel);"),
           "t_guest_asking_container.emplace_back(receiver, which);" in src,
           "if (on) t_guest_asking_container.pop_back();" in src),
          (2, True, True))
    check("the switch is written down",
          "`IOS32_CONTAINER_KIND=0`" in (ROOT / "docs/debugging.md").read_text(), True)
    if not PRIMARY_IMAGE.exists():
        check("the probe's app is staged", False, True)
        return

    def lines(switch: str | None) -> dict[str, str]:
        env = dict(os.environ)
        env.pop("IOS32_CONTAINER_KIND", None)
        if switch is not None:
            env["IOS32_CONTAINER_KIND"] = switch
        r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", "--containerkind"],
                           capture_output=True, text=True, env=env, timeout=120)
        if r.returncode != 0:
            raise SystemExit(f"m32run --containerkind failed:\n{r.stdout}\n{r.stderr}")
        out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
        out = out[out.find("a container that is not one"):]
        found = dict(re.findall(r"^  (\S.{0,26}?)\s\s+(\S.*)$", out, re.M))
        found["said"] = str(len(re.findall(r"answered an object of class \S+, which is no ", r.stderr)))
        return found

    on, off = lines(None), lines("0")
    check("the two arms are the two asked",
          (on.get("such an answer is checked"), off.get("such an answer is checked")),
          ("yes", "no"))
    check("the guest's own send goes to its method, before and after a framework asked",
          (on.get("sent by the guest, it is"), on.get("...and sent again, it is")),
          ("at its own method", "at its own method"))
    check("...and its -valueForKey: is answered its own object",
          on.get("asked by the guest's KVC"), "itself")
    check("a framework is answered by the class under the guest's, which is nil",
          (on.get("asked by a framework"), on.get("the tab bar's, by one")),
          ("nothing", "nothing"))
    check("an answer that is of the class is a framework's to have, as that class only",
          (on.get("a real one, by a framework"), on.get("...as a tab bar's")),
          ("itself", "nothing"))
    check("...each class and getter said once", on.get("said"), "3")
    check("a method of the name that answers two words is handed on as the guest gave them",
          (on.get("two words by that name"), off.get("two words by that name")),
          ("as the guest gave them", "as the guest gave them"))
    check("with IOS32_CONTAINER_KIND=0 a framework is handed the imitation, and nothing is said",
          (off.get("asked by a framework"), off.get("the tab bar's, by one"),
           off.get("...as a tab bar's"), off.get("asked by the guest's KVC"), off.get("said")),
          ("itself", "itself", "itself", "itself", "0"))


@tier("local")
def check_a_block_a_framework_passes_is_its_callers() -> None:
    """A host block passed to a method of the guest's is not kept by being passed.

    A framework calls a method of the guest's with a block. The bridge took a
    reference to every such block as it arrived -- a copy of one in a frame,
    a retain of one on the heap -- and held it for good, whatever the guest
    did with it. A caller that checks afterwards that its block is gone found
    that it was not: Swift hands a closure it passes as non-escaping to
    Objective-C as a block on the heap, lets go of it when the call returns
    and ends the process if the closure is still referenced, with "closure
    argument passed as @noescape to Objective-C has escaped". A guest's
    category on UIView that takes over +animateWithDuration:animations: and
    only calls the block was sent it by SwiftUI while the launcher was taking
    the guest's screen down.

    The block is the caller's unless the guest keeps it. A block in its
    caller's frame is called where it is and its literal stands for nothing
    once the call returns; each call forgets its own. A block on the heap is
    reached through a weak reference, so the guest can call it for as long as
    somebody keeps it and a framework that passes it again is handed the same
    literal. Where the guest keeps the literal -- a copy, a retain, a strong
    store, a capture -- the block is copied or retained then. A call through
    a literal whose block has gone is refused. Global blocks are kept, as
    before. IOS32_BLOCK_SCOPE=0 takes the reference on arrival.

    And a framework that sends a class method taking a block, which a guest
    category took over, is answered by the framework's own:
    IOS32_BLOCK_POLYFILL=0 hands it the guest's.

    **m32run --blockscope** passes blocks whose copy and dispose helpers
    count through guest methods that call them and that keep them, both ways.
    """
    print("\na block a framework passes the guest is its caller's")
    src = read_source("core/src/bridge/objc_bridge.mm")
    fn = src[src.index("uint32_t ObjCBridge::guestBlockForNative(void* block, const std::string& encoding,"):]
    fn = fn[:fn.index("\n}\n")]
    check("a block passed with a scope has no reference taken, in a frame or on the heap",
          ("const HostBlockPlace place = scope && nativeBlockScopeOn() ? hostBlockPlace(block)\n"
           "                                                                : HostBlockPlace::kOther;" in fn,
           "const bool scoped = place == HostBlockPlace::kFrame;" in fn,
           "const bool borrowed = place == HostBlockPlace::kHeap;" in fn,
           "if (!scoped && !borrowed) block = Block_copy(block);" in fn,
           fn.count("Block_copy("), "retain]" in fn),
          (True, True, True, True, 1, False))
    check("...a frame's literal listed in the call's scope, a heap one's block held weakly",
          ("scope->made.push_back(lit);" in fn,
           "objc_storeWeak(slot, (id)block);" in fn,
           "entry.weak = slot;" in fn,
           "if (scoped || borrowed) ++unowned_native_blocks_;" in fn),
          (True, True, True, True))
    check("...a heap block met again is the same one only while it is alive",
          ("if (same && known->second.weak) {" in fn,
           "same = live == block;" in fn,
           "if (known != native_blocks_.end() && (known->second.weak || known->second.scoped))\n"
           "            forgetNativeBlock(literal);" in fn),
          (True, True, True))
    place = src[src.index("static HostBlockPlace hostBlockPlace(void* block) {"):]
    place = place[:place.index("\n}\n")]
    check("where a block is is what the runtime asks, and its class read unmessaged",
          ("if (flags & kIsGlobal) return HostBlockPlace::kOther;" in place,
           "if (flags & kNeedsFree)" in place,
           "const void* cls = nativeClassOf(block);" in place,
           "ios32::stackBlockClass()" in place,
           "ios32::heapBlockClass()" in place,
           "object_getClass" in place),
          (True, True, True, True, True, False))
    keep = src[src.index("void ObjCBridge::keepUnownedNativeBlock(uint32_t literal) {"):]
    keep = keep[:keep.index("\n}\n")]
    check("a guest that keeps a frame's block has it copied then, and the literal stands for the copy",
          ("void* kept = Block_copy(frame);" in keep,
           "entry.block = kept;" in keep,
           "entry.scoped = false;" in keep,
           "native_block_addrs_[kept] = literal;" in keep),
          (True,) * 4)
    check("...and one that keeps a heap block keeps the reference the weak load hands over",
          ("if (!liveNativeBlock(entry, &retained)) return;" in keep,
           "entry.weak = nullptr;" in keep,
           keep.count("--unowned_native_blocks_;")),
          (True, True, 1))
    end = src[src.index("void ObjCBridge::endNativeBlockScope("):]
    end = end[:end.index("\n}\n")]
    forget = src[src.index("void ObjCBridge::forgetNativeBlock(uint32_t literal) {"):]
    forget = forget[:forget.index("\n}\n")]
    check("when the call returns, a frame's literal that was not kept is forgotten with its address",
          ("if (it != native_blocks_.end() && it->second.scoped) forgetNativeBlock(literal);" in end,
           "if (at != native_block_addrs_.end() && at->second == literal) native_block_addrs_.erase(at);" in forget,
           "native_blocks_.erase(it);" in forget,
           "memory_.write<uint32_t>(literal + 8, kDeadNativeBlock);" in forget,
           "Block_release" in end + forget),
          (True, True, True, True, False))
    hdr = (ROOT / "core/include/ios32/objc_bridge/contexts_queues_blocks.h").read_text()
    scope = hdr[hdr.index("struct NativeBlockScope {"):]
    scope = scope[:scope.index("\n    };\n")]
    check("...by the scope's destructor, which is not copied or assigned",
          ("if (bridge && !made.empty()) bridge->endNativeBlockScope(made);" in scope,
           "NativeBlockScope(const NativeBlockScope&) = delete;" in scope,
           "NativeBlockScope& operator=(const NativeBlockScope&) = delete;" in scope),
          (True, True, True))
    sweep = src[src.index("void ObjCBridge::sweepBorrowedNativeBlocks() {"):]
    sweep = sweep[:sweep.index("\n}\n")]
    check("the literals of heap blocks that have gone are cleared out as the table grows",
          ("if (borrowed_native_blocks_ >= borrowed_sweep_at_) sweepBorrowedNativeBlocks();" in fn,
           "if (!live) gone.push_back(literal);" in sweep,
           "borrowed_sweep_at_ = std::max<uint32_t>(64, borrowed_native_blocks_ * 2);" in sweep),
          (True, True, True))
    tramp = src[src.index("void trampolineCall(ffi_cif* cif, void* ret, void** avalues, Trampoline* t) {"):]
    tramp = tramp[:tramp.index("\n}\n")]
    check("trampolineCall has one scope for a call, made after the turn is taken",
          (tramp.count("ObjCBridge::NativeBlockScope native_block_scope;"),
           tramp.count("&native_block_scope)"),
           tramp.index("GuestTurn turn(*b,") < tramp.index("ObjCBridge::NativeBlockScope native_block_scope;")
           < tramp.index("b->guestBlockForNative(blk, nativeBlockSignature(blk),")
           < tramp.index("if (!b->callGuest(t->guest_imp, core, stack, &raw, &why)) {")),
          (1, 1, True))
    copy = src[src.index("bool ObjCBridge::blockCopyForGuest(uint32_t addr, uint32_t* out, bool told_a_block) {"):]
    check("the guest keeps a literal by a copy, a retain, a strong store or a capture",
          (copy.index("guestKeepsNativeBlock(addr);") < copy.index("uint32_t size = stackBlockSize(addr, told_a_block);"),
           "if (keeps) guestKeepsNativeBlock(recv_handle);" in src,
           'if (sym != "_objc_release" && sym != "_objc_releaseAndReturn")\n'
           "            guestKeepsNativeBlock(word);" in src,
           "guestKeepsNativeBlock(want);" in src,
           "objc.guestKeepsNativeBlock(object);" in read_source("core/src/bridge/libc_bridge.mm")),
          (True,) * 5)
    check("...asked of the table only while this side holds no reference to some block",
          "if (unowned_native_blocks_) keepUnownedNativeBlock(literal);" in hdr, True)
    trap = src[src.index('if (sym == "_ios32_native_block") {'):]
    trap = trap[:trap.index("const std::string enc = it->second.encoding;")]
    check("a call through a literal holds a borrowed block for its length",
          (": (id)liveNativeBlock(it->second, &retained);" in trap,
           "if (retained) held.block = block;" in trap,
           "~Held() { [block release]; }" in trap),
          (True, True, True))
    check("...and one whose block has gone is said and not made",
          ("memory_.read<uint32_t>(lit + 8) == kDeadNativeBlock" in trap,
           "after the block had gone, without having kept it" in trap,
           "returnToGuest(interpreter, 0);" in trap),
          (True, True, True))
    back = src[src.index("void* ObjCBridge::blockFor(uint32_t addr, const char* selector, bool hold) {"):]
    back = back[:back.index("auto have = blocks_.find(addr);")]
    check("a literal handed on to a framework is the block it stands for, with no reference taken",
          ("void* live = liveNativeBlock(nb->second, &retained);" in back,
           "if (retained) [(id)live release];\n            return live;" in back,
           "Block_copy" in back),
          (True, True, False))
    poly = src[src.index("bool ObjCBridge::classMethodTakingABlock(const void* meta, const void* sel) {"):]
    poly = poly[:poly.index("\n}\n")]
    found = src[src.index("void* ObjCBridge::displacedFoundationMethod(const void* receiver,"):]
    found = found[:found.index("\n}\n")]
    check("a class method that takes a block, taken over by a category, is the frameworks' own",
          ("classMethodTakingABlock((const void*)c, (const void*)sel)" in found,
           "if (!on || !class_isMetaClass((Class)meta)) return false;" in poly,
           'return types && strstr(types, "@?") != nullptr;' in poly),
          (True, True, True))
    doc = (ROOT / "docs/debugging.md").read_text()
    check("the switches are written down",
          ('getenv("IOS32_BLOCK_SCOPE")' in src, "`IOS32_BLOCK_SCOPE=0`" in doc,
           'getenv("IOS32_BLOCK_POLYFILL")' in poly, "`IOS32_BLOCK_POLYFILL=0`" in doc),
          (True,) * 4)
    if not PRIMARY_IMAGE.exists():
        check("the probe's app is staged", False, True)
        return

    def lines(switches: dict[str, str]) -> dict[str, str]:
        env = dict(os.environ)
        env.pop("IOS32_BLOCK_SCOPE", None)
        env.pop("IOS32_BLOCK_POLYFILL", None)
        env.update(switches)
        r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", "--blockscope"],
                           capture_output=True, text=True, env=env, timeout=120)
        if r.returncode != 0:
            raise SystemExit(f"m32run --blockscope failed:\n{r.stdout}\n{r.stderr}")
        out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
        out = out[out.find("a block a framework passes the guest"):]
        found = dict(re.findall(r"^  (\S.{0,34}?)\s\s+(\S.*)$", out, re.M))
        found["kept said"] = str(len(re.findall(r"the guest keeps a block its caller passed", r.stderr)))
        found["gone said"] = str(len(re.findall(r"after the block had gone, without having kept it",
                                                r.stderr)))
        found["theirs said"] = str(len(re.findall(
            r"the guest's category call:at: is its own; the frameworks are answered by theirs",
            r.stderr)))
        return found

    on = lines({})
    off = lines({"IOS32_BLOCK_SCOPE": "0", "IOS32_BLOCK_POLYFILL": "0"})
    check("the two arms are the two asked",
          (on.get("a block is its caller's"), on.get("a class method's is theirs"),
           off.get("a block is its caller's"), off.get("a class method's is theirs")),
          ("yes", "yes", "no", "no"))
    check("a guest that only calls a frame's block leaves it uncopied, and the guest's method ran",
          (on.get("called: the guest ran it"), on.get("called: copies"),
           on.get("called: the host's own ran")),
          ("1", "0", "0"))
    check("...and its literal stands for nothing once the call has returned",
          on.get("called: its literal still stands"), "no")
    check("...so a call through it afterwards is refused, and the block not run",
          (on.get("called: run afterwards"), on.get("called: refused afterwards")),
          ("0", "1"))
    check("...and the next block at the same place has a literal of its own",
          (on.get("again: a literal of its own"), on.get("again: the guest ran it")),
          ("yes", "1"))
    kept = "copies 1, ran 1, stands yes, runs afterwards yes"
    ways = ("_Block_copy", "objc_retainBlock", "objc_retain", "-copy", "-retain")
    check("a guest that keeps it has it copied once, and can call it afterwards",
          [on.get("kept by " + how) for how in ways], [kept] * 5)
    check("a heap block that is only called can be called while its caller keeps it",
          on.get("a heap block, called"),
          "ran 1, runs while it is held yes, the same literal yes")
    check("...and is destroyed when its caller lets go, which is what Swift checks",
          on.get("...and let go of by its caller"),
          "destroyed 1, stands no, ran 0, refused 1")
    check("...unless the guest kept it",
          on.get("a heap block, kept and let go of"),
          "destroyed 0, stands yes, runs afterwards yes")
    check("...each keep and each refusal said", (on.get("kept said"), on.get("gone said")),
          ("6", "2"))
    check("a call inside a call forgets its own block and leaves the outer one's",
          (on.get("nested: the inner block"), on.get("nested: the outer block"),
           on.get("nested: two literals")),
          ("ran 1, copies 0, forgotten on its return yes",
           "ran 1, copies 0, stood meanwhile yes, stands now no", "yes"))
    check("a framework sending a class method that takes a block is answered by its own",
          (on.get("a class method, by a framework"), on.get("theirs said")),
          ("the guest ran it 0, the host's own ran 1, copies 0", "1"))
    check("with IOS32_BLOCK_SCOPE=0 a frame's block is copied as it arrives, and kept",
          (off.get("called: copies"), off.get("called: its literal still stands"),
           off.get("called: run afterwards"), off.get("called: refused afterwards"),
           off.get("nested: the inner block")),
          ("1", "yes", "1", "0", "ran 1, copies 1, forgotten on its return no"))
    check("...a heap block is held after its caller lets go, which is what Swift objects to",
          (off.get("a heap block, called"), off.get("...and let go of by its caller"),
           off.get("a heap block, kept and let go of")),
          ("ran 1, runs while it is held yes, the same literal yes",
           "destroyed 0, stands yes, ran 1, refused 0",
           "destroyed 0, stands yes, runs afterwards yes"))
    check("...and a guest that keeps one does not have it copied twice, and nothing is said",
          ([off.get("kept by " + how) for how in ways], off.get("kept said"), off.get("gone said")),
          ([kept] * 5, "0", "0"))
    check("with IOS32_BLOCK_POLYFILL=0 the framework is handed the guest's class method",
          (off.get("a class method, by a framework"), off.get("theirs said")),
          ("the guest ran it 1, the host's own ran 0, copies 1", "0"))


@tier("anywhere")
def check_a_negative_table_height_is_answered_as_none() -> None:
    """A table height below zero does not end the launcher.

    A guest's delegate may answer -10 for a section header it shows without
    one. Today's UIKit raises "Invalid section header height" out of its own
    layout, above any frame of this bridge's. Answered as the least positive
    height; UITableViewAutomaticDimension, which is -1, is left as it is.

    The height is read once for a call, when the call is left, by a guard that
    cannot be copied or assigned and is armed where it stands: one assigned
    from another had that other's check run on the spot, on a slot the guest
    had not answered into.
    """
    print("\na negative table height is answered as none")
    src = read_source("core/src/bridge/objc_bridge.mm")
    guard = src[src.index("struct NegativeHeightGuard {"):]
    guard = guard[:guard.index("\n};\n")]
    tramp = src[src.index("void trampolineCall(ffi_cif* cif, void* ret, void** avalues, Trampoline* t) {"):]
    tramp = tramp[:tramp.index("// A table's counts asked while the guest is still putting it into a view")]
    check("trampolineCall guards the three height callbacks of a double return",
          ("NegativeHeightGuard negative_height;" in tramp,
           "cif->rtype == &ffi_type_double" in tramp,
           't->selector == "tableView:heightForHeaderInSection:"' in tramp,
           't->selector == "tableView:heightForFooterInSection:"' in tramp,
           't->selector == "tableView:heightForRowAtIndexPath:"' in tramp),
          (True,) * 5)
    check("...and answers below zero, but not the automatic dimension, as the least height",
          ("if (!(h < 0) || h == UITableViewAutomaticDimension) return;" in guard,
           "h = DBL_MIN;" in guard,
           "std::uncaught_exceptions()" in guard),
          (True, True, True))
    check("...read once, by the guard that was armed: it is not copied or assigned",
          ("NegativeHeightGuard(const NegativeHeightGuard&) = delete;" in guard,
           "NegativeHeightGuard& operator=(const NegativeHeightGuard&) = delete;" in guard,
           re.search(r"negative_height\s*=[^=]", src) is not None,
           re.findall(r'negative_height\.arm\(ret, "(\w+)"\);', tramp),
           src.count("negative_height.arm(")),
          (True, True, False, ["header", "footer", "row"], 3))
    check("...out of a slot that was emptied when it was armed",
          ("void arm(void* slot, const char* which) {\n"
           "        *static_cast<double*>(slot) = 0.0;" in guard,
           "double& h = *static_cast<double*>(ret);" in guard),
          (True, True))


@tier("mac")
def check_a_size_written_in_willrotate_is_put_back() -> None:
    """A size -willRotateToInterfaceOrientation: writes into its view is put back.

    UIKit of iPhone OS 3 to iOS 7 sent that callback and then made the turn,
    which set the root view's bounds to the window's turned size, so whatever
    the callback wrote there never showed. A game template of 2010 writes the
    screen's size times the content scale factor: 960x640 into a view of
    480x320 on a screen of scale two. Today's UIKit sends the callback from
    its own rotation of the scene and only resizes the window afterwards, and
    the view went through that resize and the launcher's settle by its
    autoresizing mask: 800x800, then 960x640 in a 480x320 window, a drawable of
    1920x1280 with the scene in the quarter the window does not show.

    The bridge's own telling of a controller had an arm for it, after its own
    send of the callback; UIKit's send comes through the trampoline and missed
    it. So the view is put back at the trampoline, whoever sent the callback,
    and that arm is gone. Which sizes are put back is a pure function, asked
    through **m32run --told-size**; IOS32_TOLD_SIZE=0 leaves them all.
    """
    print("\na size written in -willRotate is put back")
    src = read_source("core/src/bridge/objc_bridge.mm")
    guard = src[src.index("struct ToldSizeGuard {"):]
    guard = guard[:guard.index("\n};\n")]
    arm = guard[guard.index("    void arm(id controller) {"):]
    arm = arm[:arm.index("    ~ToldSizeGuard() {")]
    done = guard[guard.index("    ~ToldSizeGuard() {"):]
    tramp = src[src.index("void trampolineCall(ffi_cif* cif, void* ret, void** avalues, Trampoline* t) {"):]
    tramp = tramp[:tramp.index("// A table's counts asked while the guest is still putting it into a view")]
    check("trampolineCall guards a guest method of that name, declared before the guest is called",
          ("ToldSizeGuard told_size;" in tramp,
           "if (self_obj && !t->block && !t->function && !t->imp_block &&\n"
           '        t->selector == "willRotateToInterfaceOrientation:duration:") {\n'
           "        told_size.arm(self_obj);" in tramp,
           src.count("told_size.arm("),
           tramp.index("NegativeHeightGuard negative_height;")
           < tramp.index("ToldSizeGuard told_size;")),
          (True, True, 1, True))
    check("...read once, by the guard that was armed: it is not copied or assigned",
          ("ToldSizeGuard(const ToldSizeGuard&) = delete;" in guard,
           "ToldSizeGuard& operator=(const ToldSizeGuard&) = delete;" in guard,
           re.search(r"told_size\s*=[^=]", src) is not None),
          (True, True, False))
    check("...armed on the main thread for a controller whose view is level",
          ("![NSThread isMainThread]) return;" in arm,
           "if (![controller isKindOfClass:UIViewController.class]) return;" in arm,
           "UIView* v = ((UIViewController*)controller).viewIfLoaded;" in arm,
           "if (!v || !CGAffineTransformIsIdentity(v.transform)) return;" in arm),
          (True, True, True, True))
    check("...and the content of its window: held by it, or by something its size to half a point",
          ("holder == window ||" in arm,
           "(fabs(holder.bounds.size.width - window.bounds.size.width) < 0.5 &&" in arm,
           "fabs(holder.bounds.size.height - window.bounds.size.height) < 0.5);" in arm,
           "if (!content) return;" in arm),
          (True, True, True, True))
    check("...with the bounds and the centre it had, and the view kept for the length of the call",
          ("view = [v retain];" in arm, "bounds = v.bounds;" in arm, "center = v.center;" in arm,
           "[v release];" in done),
          (True, True, True, True))
    check("...and put back as the call is left, unless it is unwinding or the guest turned the view in it",
          ("if (!std::uncaught_exceptions() && CGAffineTransformIsIdentity(v.transform)) {" in done,
           "const CGPoint at = v.center;\n"
           "            if (isAFrameUIKitsTurnWroteOver(bounds.size.width, bounds.size.height,\n"
           "                                            center.x, center.y, left.width, left.height,\n"
           "                                            at.x, at.y)) {" in done,
           "isASizeUIKitsTurnWroteOver(" in done,
           "v.bounds = bounds;" in done, "v.center = center;" in done,
           "v.frame =" in guard, "v.transform =" in guard),
          (True, True, False, True, True, False, False))
    # The arm tellControllerWhichWayUp had for the same write is unreachable
    # behind the guard -- its own send goes through the same trampoline -- and
    # is gone with what it kept to know the write by.
    tell = src[src.index("void ObjCBridge::tellControllerWhichWayUp(void* receiver) {"):]
    tell = tell[:tell.index("\nvoid ObjCBridge::noteRegistration(")]
    check("...so the bridge's own telling keeps no size to compare and has no arm for it",
          ("told_view" in tell, "told_at" in tell,
           "turn(vc, @selector(willRotateToInterfaceOrientation:duration:), want, 0.0);" in tell,
           "see ToldSizeGuard" in tell),
          (False, False, True, True))
    back = [
        # The template's write on a screen of scale two, in a window the long
        # side across and in an upright one; a taller phone's; a tablet's.
        "480x320/960x640",
        "320x480/960x640",
        "568x320/1136x640",
        "768x1024/1536x2048",
        # One side alone, and by as little as half a point.
        "480x320/480x300",
        "480x320/480.5x320",
    ]
    stands = [
        # The size it had: the same template on a screen of scale one.
        "480x320/480x320",
        "320x480/320x480",
        # Less than half a point, and the dust a turn and back leaves.
        "480x320/480.4x320",
        "480x320/479.99999999999994x320",
        "479.99999999999994x319.99999999999994/480x320",
        # A view that had no size to put back.
        "0.0x0.0/480x320",
        "0.0x480/320x480",
        "320x0/320x480",
    ]
    asked = back + stands
    r = subprocess.run([str(M32RUN), "--told-size", *asked],
                       capture_output=True, text=True, timeout=30)
    got = {line.split("\t")[0]: line.split("\t")[1]
           for line in r.stdout.strip().splitlines() if "\t" in line}
    check("m32run --told-size: a side half a point or more from the size the view had is put back, and no other",
          [got.get(a) for a in asked], ["put back"] * len(back) + ["stands"] * len(stands))
    env = dict(os.environ, IOS32_TOLD_SIZE="0")
    r = subprocess.run([str(M32RUN), "--told-size", *asked],
                       capture_output=True, text=True, timeout=30, env=env)
    got = {line.split("\t")[0]: line.split("\t")[1]
           for line in r.stdout.strip().splitlines() if "\t" in line}
    check("...and IOS32_TOLD_SIZE=0 leaves every one",
          [got.get(a) for a in asked], ["stands"] * len(asked))
    # The place with the size. The same template on a screen of scale one
    # writes the size the view has with -setFrame:, from a rect whose origin it
    # never set, so the view's centre is wherever the stack put it. The turn
    # set the root view's centre as it set its bounds.
    moved = [
        # The size it had, two points to the right; and out of the window.
        "480x320@240,160/480x320@242,160",
        "480x320@240,160/480x320@560,33559504",
        "320x480@160,240/320x480@160,-4000000",
        # One coordinate alone, by as little as half a point; and no number.
        "480x320@240,160/480x320@240,160.5",
        "480x320@240,160/480x320@239.5,160",
        "480x320@240,160/480x320@nan,160",
        "480x320@240,160/480x320@240,inf",
        # A size written too, wherever the view was left.
        "480x320@240,160/960x640@240,160",
        "480x320@240,160/960x640@480,320",
    ]
    stays = [
        # Where it was, at the size it had: an origin of zero, as a rect made
        # from nothing has.
        "480x320@240,160/480x320@240,160",
        "320x480@160,240/320x480@160,240",
        # Less than half a point, and the dust a turn and back leaves.
        "480x320@240,160/480x320@240.4,159.6",
        "480x320@240,160/479.99999999999994x320@239.99999999999997,160",
        # A view that had no size to put back, wherever it went.
        "0.0x0.0@0,0/0.0x0.0@240,160",
        "0.0x480@0,240/0.0x480@160,240",
    ]
    placed = moved + stays
    r = subprocess.run([str(M32RUN), "--told-size", *placed],
                       capture_output=True, text=True, timeout=30)
    got = {line.split("\t")[0]: line.split("\t")[1]
           for line in r.stdout.strip().splitlines() if "\t" in line}
    check("m32run --told-size: a centre half a point or more from where the view was is put back with the size it kept, and one that did not move stands",
          [got.get(a) for a in placed], ["put back"] * len(moved) + ["stands"] * len(stays))
    r = subprocess.run([str(M32RUN), "--told-size", *placed],
                       capture_output=True, text=True, timeout=30, env=env)
    got = {line.split("\t")[0]: line.split("\t")[1]
           for line in r.stdout.strip().splitlines() if "\t" in line}
    check("...and IOS32_TOLD_SIZE=0 leaves those too",
          [got.get(a) for a in placed], ["stands"] * len(placed))
    decl = read_source("core/include/ios32/objc_bridge.h")
    check("...by a function of the bridge's that asks the size's own question first",
          ("bool isAFrameUIKitsTurnWroteOver(double before_w, double before_h," in decl,
           "    if (isASizeUIKitsTurnWroteOver(before_w, before_h, after_w, after_h)) return true;" in src),
          (True, True))
    doc = (ROOT / "docs" / "debugging.md").read_text()
    check("...which docs/debugging.md says",
          ("- `IOS32_TOLD_SIZE=0` leaves the size" in doc,
           "place it moved the view to, where the" in doc),
          (True, True))


@tier("anywhere")
def check_a_super_send_echo_reaches_the_framework() -> None:
    """An override re-entered from its own super send gets UIKit's answer.

    A guest's text field -setKeyboardType: is [super ...]; iOS 27's UITextField
    sends -setKeyboardType: to the field again, and the override recursed
    through every call slice.
    """
    print("\na super send echo reaches the framework")
    src = read_source("core/src/bridge/objc_bridge.mm")
    tramp = src[src.index("void trampolineCall(ffi_cif* cif, void* ret, void** avalues, Trampoline* t) {"):]
    tramp = tramp[:tramp.index("// A framework calling a Foundation method a guest category took over gets")]
    check("trampolineCall answers a super-send echo with the resolved implementation, once",
          ("!t_super_sends.empty()" in tramp, "ffi_call(cif, FFI_FN(it->imp), ret, avalues);" in tramp,
           "if (answering > 0) {" in tramp),
          (True, True, True))
    check("...and the ffi send path records the guest's super sends",
          "const GuestSendsSuper supering(super, (void*)receiver, sel_name, imp);" in src, True)
    # AppleGuice's -init on NSObject is reached by -[NSOperation
    # init]'s own [super init] -- the super chain going on, not a fresh send.
    # Taken for an echo, the inner -[NSOperation init] got nil from its super
    # and made its lock at nil + 0x78.
    fresh = src[src.index("bool sentAfresh(id self_obj, const Trampoline* t) {"):]
    fresh = fresh[:fresh.index("\n}\n")]
    guard = tramp[tramp.index("!t_super_sends.empty()"):]
    guard = guard[:guard.index("ffi_call(cif, FFI_FN(it->imp), ret, avalues);")]
    check("...only when a fresh send to the object would find this override",
          ("class_getMethodImplementation(cls, sel_registerName(t->selector.c_str())) ==" in fresh,
           "reinterpret_cast<IMP>(t->code);" in fresh,
           '"NSKVONotifying_", 15) == 0)' in fresh,
           "if (!sentAfresh(self_obj, t)) break;" in guard,
           guard.index("if (!sentAfresh(self_obj, t)) break;") < guard.index("if (answering > 0) {")),
          (True, True, True, True, True))
    check("...and an echo of the echo of an initialiser answers the object, not nil",
          ('t->shape->ret.is_object && t->selector.compare(0, 4, "init") == 0)' in guard
           and "*static_cast<id*>(ret) = self_obj;" in guard), True)


@tier("anywhere")
def check_an_initialiser_echo_reaches_the_framework() -> None:
    """A guest initialiser re-entered for the same object gets the framework's.

    A guest subclass of MPMediaQuery has -init as
    [self initWithFilterPredicates:nil]; iOS 27's MPMediaQuery sends -init back,
    and it went 61 slices deep.
    """
    print("\nan initialiser echo reaches the framework")
    src = read_source("core/src/bridge/objc_bridge.mm")
    tramp = src[src.index("void trampolineCall(ffi_cif* cif, void* ret, void** avalues, Trampoline* t) {"):]
    tramp = tramp[:tramp.index("// A framework calling a Foundation method a guest category took over gets")]
    check("an init* echo for the same object is answered by the native class's initialiser",
          ('t->selector.compare(0, 4, "init") == 0' in tramp,
           "ffi_call(cif, FFI_FN(class_getMethodImplementation(native, init_sel)), ret," in tramp,
           "init_echo_guard.inside = &inside;" in tramp),
          (True, True, True))


@tier("local")
def check_a_pointer_a_guest_method_returns_is_a_host_pointer() -> None:
    """A pointer a guest method answers a framework with can be read through.

    What the guest returns is a word of its own: an offset into its window.
    The trampoline handed a `^`, a `*` or a `:` return to the native caller
    as that number, so a class of the guest's under NSData whose -bytes
    answers its own buffer had Foundation's -getBytes:length: memmove from
    an address below the window, and the launcher died of it. A device's
    caller read the buffer.

    The return travels as the arguments do: the window's base plus the word,
    null for null, a token or a constant object of the image as its object,
    and a selector as the one its name registers. Back in the guest each is
    the word it was. A class of the guest's that implements -bytes is asked
    by the guest's own sends too, and CFDataGetBytePtr answers bytes that are
    in the window with where they are.

    **m32run --ptrreturn** puts Thumb methods on two classes under NSData
    and asks them from this side and from the guest's.
    """
    print("\na pointer a guest method returns is a host pointer")
    src = read_source("core/src/bridge/objc_bridge.mm")
    tramp = src[src.index("void trampolineCall(ffi_cif* cif, void* ret, void** avalues, Trampoline* t) {"):]
    tramp = tramp[tramp.index("guestStructToNative(t->shape->ret_fields, gbuf.data(), static_cast<uint8_t*>(ret));"):]
    tramp = tramp[:tramp.index("\n}\n")]
    arm = tramp[tramp.index("} else if (t->shape->ret.is_pointer) {"):]
    sel = arm[arm.index("} else if (t->shape->ret.is_selector) {"):]
    arm = arm[:arm.index("} else if (t->shape->ret.is_selector) {")]
    sel = sel[:sel.index("} else if (t->shape->ret.native == &ffi_type_sint64) {")]
    check("a pointer return is the window's base plus the word, null for null, a token its object",
          ("void* p = g ? static_cast<void*>(b->memory().host(g)) : nullptr;" in arm,
           "if (g && (ObjCBridge::isHandle(g) || b->isImageLiteral(g))) {" in arm,
           "if (void* o = b->objectFor(g)) p = o;" in arm,
           "*static_cast<void**>(ret) = p;" in arm),
          (True,) * 4)
    check("...after the object and block returns, before the integers",
          tramp.index("} else if (t->shape->ret.is_object || t->shape->ret.is_opaque) {")
          < tramp.index("} else if (t->shape->ret.is_pointer) {")
          < tramp.index("} else if (t->shape->ret.native == &ffi_type_sint64) {"), True)
    check("a selector return is the one its name registers, read inside its mapping",
          ("const uint32_t end = g ? b->memory().regionEnd(g) : 0;" in sel,
           "if (n && n < room) s = sel_registerName(name);" in sel,
           "*static_cast<SEL*>(ret) = s;" in sel),
          (True,) * 3)
    check("a guest class that implements -bytes is asked by the guest's sends",
          'classDescendsFrom(receiverNativeClass(), objc_getClass("NSData")) &&\n'
          "            !guestImplements((void*)receiver, sel_name)) {" in src, True)
    cg = read_source("core/src/bridge/cg_bridge.mm")
    get = cg[cg.index('if (sym == "_CFDataGetBytePtr" || sym == "_CFDataGetMutableBytePtr") {'):]
    get = get[:get.index("auto& mirrors = objc.cfDataMirrors();")]
    check("CFDataGetBytePtr answers bytes in the window with where they are",
          ("src + len <= memory.base() + GuestMemory::kAddressSpace) {" in get,
           "ret(static_cast<uint32_t>(src - memory.base()));" in get),
          (True, True))
    if not PRIMARY_IMAGE.exists():
        check("the probe's app is staged", False, True)
        return
    r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", "--ptrreturn"],
                       capture_output=True, text=True, timeout=120)
    if r.returncode != 0:
        raise SystemExit(f"m32run --ptrreturn failed:\n{r.stdout}\n{r.stderr}")
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
    out = out[out.find("a pointer a guest's method answers a framework with"):]
    got = {label: (want, was)
           for label, want, was in re.findall(r"^  (\S.*?) \((\d)\)\s+(\d)$", out, re.M)}

    def said(label: str) -> bool:
        want_got = got.get(label)
        return bool(want_got) and want_got[0] == want_got[1]

    check("-bytes reaches a framework as the buffer, not as the guest's word",
          (said("-bytes: the buffer, here"), said("...not the guest's bare word")), (True, True))
    check("...and Foundation reads through it",
          (said("-getBytes:length: copies them"), said("-isEqualToData: compares them")),
          (True, True))
    check("a C string is read, a token is its object, a selector the one registered, null null",
          (said("a C string: read"), said("a token: its object"),
           said("a selector: the one registered"), said("null: null")),
          (True,) * 4)
    check("the guest's own sends get its words back, an empty data's too",
          (said("the guest's send: its word"), said("the guest's send, empty: its word"),
           said("the guest's send of the token"), said("the guest's send of null")),
          (True,) * 4)
    check("CFDataGetBytePtr gives the guest the buffer's own address",
          said("CFDataGetBytePtr: its word"), True)


@tier("local")
def check_an_unsigned_block_is_messaged_and_held() -> None:
    """A guest block with no signature can be a receiver and an object held.

    A 2010 game engine's menu item keeps its block in an NSInvocation: it
    sends the block -methodSignatureForSelector: for a method its category
    put on NSObject and sets the block as the invocation's target. The
    compiler of that year set the signature flag and left the pointer null,
    and blockFor refuses a block whose shape nobody knows -- so the receiver
    was "guest bytes", and -setTarget: would have been handed the literal's
    own 32-bit bytes.

    Where the block is only messaged or held -- the receiver of a send, an
    argument declared `@` -- blockFor now wraps it with the one shape every
    block has, `v@?`; a call of that wrapper is logged once and runs the
    guest's invoke with the block alone. The wrapper is an Ios32HeldBlock,
    laid out as a block and of a class under NSObject: today's -[NSInvocation
    invoke] calls an NSBlock target through its invoke and never sends the
    selector, so the category's method would not run. An argument declared
    `@?` is the table's shape or nil, as before. **m32run --holdblocks** is
    the menu item's chain.
    """
    print("\na block with no signature is messaged and held")
    src = read_source("core/src/bridge/objc_bridge.mm")
    fn = src[src.index("void* ObjCBridge::blockFor(uint32_t addr, const char* selector, bool hold) {"):]
    fn = fn[:fn.index("\n}\n")]
    check("no signature and a holder: the block alone; no signature and a caller: nothing",
          ("const bool hold_only = signature.empty() && hold;" in fn,
           'if (hold_only) {\n        signature = "v@?";\n    } else if (signature.empty()) {' in fn,
           "t->unsigned_block = hold_only;" in fn,
           "wrapper->hold_only = hold_only;" in fn),
          (True,) * 4)
    check("a held wrapper is not handed to a caller, and is not counted as a second wrap",
          ("if (!had->hold_only || hold) return had;\n                held = true;" in fn,
           "if (!held && ++block_wraps_[site] > kWrappersPerSite) {" in fn),
          (True, True))
    check("a held wrapper is an object under NSObject, laid out as a block",
          ("wrapper->isa = hold_only ? (void*)[Ios32HeldBlock class]" in fn,
           "@interface Ios32HeldBlock : NSObject <NSCopying>" in src),
          (True, True))
    held = src[src.index("@implementation Ios32HeldBlock"):]
    held = held[:held.index("@end")]
    check("...kept for the process: retain, release and copy are nothing",
          ("- (id)retain {\n    return self;\n}" in held,
           "- (oneway void)release {\n}" in held,
           "- (id)copyWithZone:(NSZone*)zone {" in held),
          (True,) * 3)
    back = src[src.index('static Class held_block = objc_getClass("Ios32HeldBlock");'):]
    check("...and the guest's literal again on its way back",
          "obj_class == (const void*)held_block)) {\n"
          "            if (uint32_t guest = guestBlockAddress(obj)) return guest;" in back[:400],
          True)
    body = src[src.index("BridgeResult ObjCBridge::msgSendBody("):]
    check("a receiver and an argument declared an object are holders, on both send paths",
          ("if (void* host_block = blockFor(recv_handle, sel_name, /*hold=*/true))" in body,
           "if (void* w = blockFor(static_cast<uint32_t>(raw), sel_name, /*hold=*/true)) {" in body,
           "if (void* w = blockFor(obj_raw, sel_getName(sel), /*hold=*/true)) obj = w;" in src),
          (True,) * 3)
    # A block argument goes through scopedBlockFor, which is blockFor's with
    # no hold where it is not a send's own (see block_counts.mm).
    check("an argument declared a block is not",
          ("scopedBlockFor(static_cast<uint32_t>(raw), sel_name));" in body,
           "void* blk = scopedBlockFor(nextWord(), sel_getName(sel));" in src,
           "if (!t_wrapper_scope || !addr || !blocksCounted() || !blockWrappersCounted() ||\n"
           "        native_blocks_.count(addr))\n"
           "        return blockFor(addr, selector);" in src),
          (True, True, True))
    tramp = src[src.index("void trampolineCall(ffi_cif* cif, void* ret, void** avalues, Trampoline* t) {"):]
    check("a call of a held wrapper is said once",
          "if (t->unsigned_block && !t->unsigned_call_said.exchange(true)) {" in tramp[:1200],
          True)
    if not PRIMARY_IMAGE.exists():
        check("the probe's app is staged", False, True)
        return
    r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", "--holdblocks"],
                       capture_output=True, text=True, timeout=120)
    if r.returncode != 0:
        raise SystemExit(f"m32run --holdblocks failed:\n{r.stdout}\n{r.stderr}")
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
    out = out[out.find("a block with no signature, messaged and held"):]
    got = {label: want == was
           for label, want, was in re.findall(r"^  (\S.*?) \((\d)\)\s+(\d)$", out, re.M)}
    check("the literal is a block, and to be called it is still nothing",
          (got.get("the literal is a block of the guest's"),
           got.get("to be called, with no shape known: nothing"),
           got.get("held, and to be called with no shape known: nothing")),
          (True,) * 3)
    check("-methodSignatureForSelector: sent to it is answered by NSObject",
          (got.get("-methodSignatureForSelector: is answered"),
           got.get("...with the category method's three arguments"),
           got.get("...and NSObject's own, two")),
          (True,) * 3)
    check("-setTarget: holds a host object that is no NSBlock and is the literal again",
          (got.get("-setTarget: holds an object of this side's"),
           got.get("...that is not an NSBlock"),
           got.get("...which is the guest's literal again")),
          (True,) * 3)
    check("-invoke reaches the category's method with the literal as self, not the block",
          (got.get("-invoke runs the category's method on the literal"),
           got.get("...and does not call the block")), (True, True))
    check("called as a block, the guest's invoke gets the literal, and it is said once",
          (got.get("called as a block, the invoke gets the literal"),
           (r.stdout + r.stderr).count("has no signature and was wrapped to be held")),
          (True, 1))
    check("a selector that says the shape gets a block, the literal's wrapper from then on",
          (got.get("a selector that says its shape gets a block"),
           got.get("...which is the literal's wrapper from then on")),
          (True, True))


@tier("local")
def check_a_long_double_an_array_a_bitfield_and_a_union_have_trampolines() -> None:
    """A guest method with a `D`, an array parameter, bitfields or a union is carried.

    A method of the guest's whose encoding the trampolines cannot carry is
    left off the host's class: a framework cannot call it, the class does not
    respond to it, key-value coding and swizzling do not find it. Four shapes
    were refused that the guest's ABI passes in ways the trampoline already
    knows: a long double is a double in two words; an array parameter is a
    pointer; a run of bitfields is the bytes its bits take (APCS gives a
    bitfield's declared type no say), so NSDecimal is twenty bytes; and a
    union by value is the member that is the whole of it.

    A union or a struct with bitfields is held to the room the guest's
    compiler gave it in the frame, and a union to the size its own nesting
    gives, so that a C++ class and a union the flattening lays out short stay
    refused. **m32run --trampgaps** calls a method of each shape from this
    side and compares the guest's registers and stack.
    """
    print("\na long double, an array, a bitfield and a union have trampolines")
    src = read_source("core/src/bridge/objc_bridge.mm")
    parse = src[src.index("ArgType parseType(const char*& p) {"):]
    parse = parse[:parse.index("\n}\n")]
    check("a long double is a double of two words",
          "case 'D': t.native = &ffi_type_double; t.guest_size = 8; t.is_float = true; ++p; break;"
          in parse, True)
    check("an array parameter is a pointer that keeps its own encoding",
          ("case '[': {" in parse, "t.is_array = true;" in parse,
           "t.pointee_struct.assign(from, static_cast<size_t>(p - from));" in parse),
          (True,) * 3)
    ret = src[src.index("ArgType parseReturnType(const char*& p) {"):]
    check("...and is no return type", "if (t.is_array) t.ok = false;" in ret[:200], True)
    bits = src[src.index("bool flattenBitfields(const char*& p, std::vector<Field>& out, bool run) {"):]
    bits = bits[:bits.index("\n}\n")]
    check("a run of bitfields is bytes; a zero width or a run across a word is refused",
          ("if (n == 0) return false;" in bits,
           "if ((guest_bit + bits) % 32 + n > 32 || (native_bit + bits) % 32 + n > 32) return false;"
           in bits,
           "const uint32_t bytes = (bits + 7) / 8;" in bits,
           "for (uint32_t i = 0; i < bytes; ++i) out.push_back({'C', 1, 1});" in bits),
          (True,) * 4)
    shape = src[src.index("bool buildTrampolineShape(TrampolineShape& s, const std::string& encoding,"):]
    shape = shape[:shape.index("\n}\n")]
    check("a union at the top of a type is laid out, where its nesting gives the same size",
          ("if (c == '{' || c == '(') ++braces;" in shape,
           shape.count("if (*p == '{' || *p == '(') {"), "unionAgrees(at, f)" in shape,
           "return guestLayoutOf(q, false, &size, &align) && size == guestStructSize(fields);"
           in shape),
          (True, 2, True, True))
    check("a union or a struct with bitfields is held to its room in the guest's frame",
          ("held.push_back(*at == '(' || encodesBitfield(at, p));" in shape,
           "if (ok && offsets.size() >= 2 && offsets[0] == 0 && offsets[1] == 4) {" in shape,
           "if (room != size && room != ((size + 3) & ~3l)) ok = false;" in shape),
          (True,) * 3)
    tramp = src[src.index("void trampolineCall(ffi_cif* cif, void* ret, void** avalues, Trampoline* t) {"):]
    check("the caller's array is lent to the guest and copied back only if it was written",
          ("(pointeeStructFields(a, fields) || arrayArgumentFields(a, fields))) {" in tramp,
           "memcmp(sb.lent.data(), b->memory().host(sb.cell), sb.lent.size()) == 0)" in tramp),
          (True, True))
    if not PRIMARY_IMAGE.exists():
        check("the probe's app is staged", False, True)
        return
    r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", "--trampgaps"],
                       capture_output=True, text=True, timeout=120)
    if r.returncode != 0:
        raise SystemExit(f"m32run --trampgaps failed:\n{r.stdout}\n{r.stderr}")
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
    out = out[out.find("a guest's method with a long double, an array, a bitfield or a union"):]
    got = {label: want == was
           for label, want, was in re.findall(r"^  (\S.*?) \((\d)\)\s+(\d)$", out, re.M)}
    check("every method of the four shapes is on the host's class",
          got.get("every method is on the host's class"), True)
    check("a long double: r0 and r1 back, r2 and r3 in, or r3 and the stack",
          (got.get("a long double is returned from r0 and r1"),
           got.get("...and taken in r2 and r3"),
           got.get("...or in r3 and the stack, after an int")),
          (True,) * 3)
    check("an array: the guest's own as its address, the caller's lent and copied back",
          (got.get("an array of the guest's own arrives as its address"),
           got.get("the caller's array is read by the guest"),
           got.get("...and what the guest wrote is the caller's"),
           got.get("a constant array that is only read is not written")),
          (True,) * 4)
    check("bitfields: three bits in r0 and in a byte, a decimal's twenty bytes both ways",
          (got.get("three bits are returned in r0"), got.get("...and taken as one byte of a word"),
           got.get("a decimal's twenty bytes arrive in r2, r3 and the stack"),
           got.get("...and are returned through the pointer in r0")),
          (True,) * 4)
    check("a union: sixteen bytes in r2, r3 and the stack",
          got.get("a union's sixteen bytes arrive in r2, r3 and the stack"), True)
    check("...and returned through the pointer in r0",
          len(re.findall(r"^  \.\.\.and are returned through the pointer in r0 \(1\)\s+1$",
                         out, re.M)), 2)


@tier("local")
def check_a_small_struct_that_is_not_integer_like_is_returned_through_a_pointer() -> None:
    """A guest returns two shorts, two chars or a lone float through r0's pointer.

    iOS's armv7 ABI (APCS) returns a struct of four bytes or fewer in r0 only
    if it is integer-like: nothing addressable in it but at offset zero, and
    no floating point. Anything else comes back through a pointer the caller
    passes in r0, self in r1 -- what objc_msgSend_stret is. clang -target
    armv7-apple-ios5 says `sret` for {SS}, {CC}, {sc}, {f}, {[4c]}, {b1c},
    (if) and ({ss}i), and i8/i16/i32 for {C}, {S}, {i}, {^v}, {{i}},
    {b1b1b1}, {cb1} and (ic).

    The bridge chose by size alone: a guest's method that returns two shorts
    was entered with self in r0 and wrote its answer over the receiver's
    first word; a framework method's IMP handed to the guest was read the
    same way round. Both now ask returnedThroughPointer.
    **m32run --smallstret** calls a guest's method of each kind from this
    side and asks encodingReturnsStret of each encoding.
    """
    print("\na small struct that is not integer-like is returned through a pointer")
    src = read_source("core/src/bridge/objc_bridge.mm")
    like = src[src.index("bool integerLikeType(const char*& p) {"):]
    like = like[:like.index("\n}\n")]
    check("an array and a float are not integer-like; a member after another is not",
          ("if (*p == '[') {\n        skipAggregate(p);\n        return false;" in like,
           "return kind != 'f' && kind != 'd' && kind != 'D';" in like,
           "if (!is_union) {\n                if (had) like = false;\n                had = true;"
           in like),
          (True,) * 3)
    check("a bitfield cannot be addressed, so any number may come first",
          "if (!is_union) had = true;\n                continue;" in like, True)
    through = src[src.index("bool returnedThroughPointer(const char* enc, uint32_t guest_size) {"):]
    through = through[:through.index("\n}\n")]
    check("wider than a register, or not integer-like",
          ("if (guest_size > 4) return true;" in through,
           "return !integerLikeType(enc);" in through), (True, True))
    tramp = src[src.index("void trampolineCall(ffi_cif* cif, void* ret, void** avalues, Trampoline* t) {"):]
    check("a guest's method is given the buffer by that rule",
          ("if (t->shape->ret_through_pointer && !t->shape->ret_fields.empty()) {" in tramp,
           "s.ret_through_pointer = returnedThroughPointer(ret_at, s.ret.guest_size);" in src),
          (True, True))
    stret = src[src.index("bool ObjCBridge::encodingReturnsStret(const std::string& enc) {"):]
    stret = stret[:stret.index("\n}\n")]
    check("a framework's method handed to the guest is read by it too, at the guest's size",
          ("if (!guestTypeExtent(enc.c_str() + i, &guest_size, nullptr)) {" in stret,
           "return returnedThroughPointer(enc.c_str() + i, guest_size);" in stret),
          (True, True))
    if not PRIMARY_IMAGE.exists():
        check("the probe's app is staged", False, True)
        return
    r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", "--smallstret"],
                       capture_output=True, text=True, timeout=120)
    if r.returncode != 0:
        raise SystemExit(f"m32run --smallstret failed:\n{r.stdout}\n{r.stderr}")
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
    out = out[out.find("a struct of four bytes or fewer that a guest's method returns"):]
    lines = re.findall(r"^  (\S.*?) \((\d)\)\s+(\d)$", out, re.M)
    got = {label: want == was for label, want, was in lines}
    check("two shorts come back whole, self was in r1, and the receiver is untouched",
          (got.get("two shorts: the fields"),
           got.get("...self in r1, behind a pointer that is not self"),
           [want == was for label, want, was in lines
            if label == "...and the receiver's first word as it was"]),
          (True, True, [True, True]))
    check("two chars and a lone float the same way",
          (got.get("two chars: the fields, self in r1"),
           got.get("a float on its own: the field, self in r1")),
          (True, True))
    check("one int, one short and three bits still come back in r0",
          (got.get("one int: from r0, self in r0"), got.get("one short: from r0, self in r0"),
           got.get("three bits: from r0, self in r0")),
          (True,) * 3)
    check("every encoding asked is answered as armv7's compiler returns it",
          got.get("each encoding is answered as armv7's compiler returns it"), True)


@tier("local")
def check_a_guest_bool_is_a_bool_to_its_caller() -> None:
    """A BOOL a guest's method answers reaches this side's caller as 0 or 1.

    A guest's BOOL is a signed char, and YES is any byte that is not zero: a
    controller's -shouldAutorotateToInterfaceOrientation: written as
    `return orientation & supported;` answers 2 for the landscape whose bit is
    2, and UIKit on a 32-bit device turned the phone for it. On this side
    BOOL is bool. The trampoline wrote the guest's word, and `if (pending ||
    !accepts)` read the 2 as a refusal: the window was not turned as it was
    shown, the game measured its view upright during the launch and drew a
    landscape scene stretched two and a quarter times across.

    A trampoline whose registered return is `B` -- the host's declaration of
    the method, or a guest's C99 bool -- writes guestBoolAsThisSides, 0 or 1.
    One registered `c` hands the byte on, since nothing said it was a BOOL
    and -charValue answers 2 as 2. The calls this side makes by hand to ask a
    guest a BOOL read a byte and compare it with zero. **m32run
    --boolreturn** calls guest methods that answer 2, 0 and 0x100 under both
    spellings and reads the byte each trampoline hands back;
    IOS32_GUEST_BOOL=0 is the arm in which a `B` is the guest's word.
    """
    print("\na guest's BOOL is a bool to its caller")
    enc = read_source("core/src/bridge/objc_bridge.mm")
    check("a B is marked as a bool where an encoding is read, and a c is not",
          ("case 'B': t.native = &ffi_type_uchar; t.is_bool = true; ++p; break;" in enc,
           "case 'c': t.native = &ffi_type_schar; ++p; break;" in enc), (True, True))
    ret = enc[enc.index("    } else if (t->shape->ret.is_bool) {"):]
    ret = ret[:ret.index("    } else if (t->shape->ret.native == &ffi_type_sint64) {")]
    check("the trampoline's return writes a bool for it",
          "*static_cast<uint64_t*>(ret) = guestBoolAsThisSides(raw);" in ret, True)
    rule = enc[enc.index("uint64_t guestBoolAsThisSides(uint64_t raw) {"):]
    rule = rule[:rule.index("\n}\n")]
    check("the rule is the byte compared with zero, and has a switch",
          ("return (raw & 0xff) != 0 ? 1 : 0;" in rule,
           'getenv("IOS32_GUEST_BOOL")' in rule,
           "if (off) return static_cast<uint32_t>(raw);" in rule), (True, True, True))
    # The calls made by hand. None that may reach a guest's method reads a
    # bool out of it.
    rot = read_source("core/host/guest_runtime.mm")
    ask = rot[rot.index("static BOOL askGuestController(UIViewController* vc, SEL asks, "
                        "long orientation) {"):]
    ask = ask[:ask.index("\n}\n")]
    check("the rotation question reads the guest's byte",
          (ask.count("((GuestBOOL (*)(id, SEL, long))objc_msgSend)(vc, asks, orientation) != 0"),
           # Three sends: without a bridge, outright where UIKit answers for
           # the controller, and with the guest's turn held.
           "(BOOL (*)(id, SEL, long))" in ask), (3, False))
    check("...and so does the one put before the rotation callbacks",
          ("auto asks = (GuestBOOL (*)(id, SEL, long))objc_msgSend;" in enc,
           "auto asks = (BOOL (*)(id, SEL, long))objc_msgSend;" in enc), (True, False))
    check("the stand-ins' delegate questions read it too",
          (enc.count("((ios32::GuestBOOL (*)(id, SEL, id, id, NSInteger))objc_msgSend)("),
           enc.count("((ios32::GuestBOOL (*)(id, SEL, id, NSInteger))objc_msgSend)("),
           enc.count("((ios32::GuestBOOL (*)(id, SEL, id))objc_msgSend)(")), (2, 1, 1))
    check("no question put to a delegate by hand reads a bool",
          re.findall(r"\(\(BOOL \(\*\)\([^)]*\)\)objc_msgSend\)\(\s*(?:_delegate|d|vc)\b", enc + rot),
          [])
    if not PRIMARY_IMAGE.exists():
        check("the probe's app is staged", False, True)
        return

    def rows(env_changes: dict[str, str]) -> dict[str, str]:
        env = dict(os.environ)
        env.pop("IOS32_GUEST_BOOL", None)
        env.update(env_changes)
        r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", "--boolreturn"],
                           capture_output=True, text=True, env=env, timeout=120)
        if r.returncode != 0:
            raise SystemExit(f"m32run --boolreturn failed:\n{r.stdout}\n{r.stderr}")
        out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
        out = out[out.find("a BOOL a guest's method answers a framework with"):]
        return {k.strip(): v for k, v in re.findall(r"^  (\S.*?)\s\s+(-?\d+)$", out, re.M)}

    on = rows({})
    off = rows({"IOS32_GUEST_BOOL": "0"})
    check("a B method that answers 2 reaches its caller as 1",
          on.get("a B method that answers 2, as a byte (1)"), "1")
    check("...and the caller that asks `if (pending || !accepts)` is accepted",
          on.get("...asked `if (pending || !accepts)`: accepted (1)"), "1")
    check("...0 as 0, and a word whose low byte is zero as 0",
          (on.get("a B method that answers 0 (0)"),
           on.get("a B method that answers 0x100: its byte is zero (0)")), ("0", "0"))
    check("a method the guest spells c and the host declares B is a B",
          on.get("-isEqual:, c to the guest and B to NSObject (1)"), "1")
    check("a c method nothing declares answers the char it is",
          (on.get("a c method that answers 2: the char it is (2)"),
           off.get("a c method that answers 2: the char it is (2)")), ("2", "2"))
    check("the rule reads the byte: 0x80 yes, 0xffffff00 no, 1 yes",
          (on.get("the rule: 0x80 (1)"), on.get("the rule: 0xffffff00 (0)"),
           on.get("the rule: 1 (1)")), ("1", "0", "1"))
    check("IOS32_GUEST_BOOL=0 hands a B on as the guest's word",
          (off.get("a B method that answers 2, as a byte (1)"),
           off.get("-isEqual:, c to the guest and B to NSObject (1)"),
           off.get("the rule: 0x80 (1)")), ("2", "2", "128"))
