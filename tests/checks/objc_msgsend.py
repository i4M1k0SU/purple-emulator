"""The Objective-C bridge: msgSend and the sends it answers itself."""

from __future__ import annotations

import os
from pathlib import Path
import re
import struct
import subprocess
import sys
import tempfile

from tests.harness import M32RUN, PRIMARY_IMAGE, ROOT, asm_image, check, field, read_source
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


@tier("anywhere")
def check_a_name_in_a_log_is_written_as_text() -> None:
    """The file a nil answer was for is logged with %@, not %s of its UTF-8.

    NSLog reads a %s argument in the system encoding. A load that failed for
    a file named in kanji logged the name as MacRoman accents, and the name
    in the log could not be matched to anything in the bundle.
    """
    print("\na name in a log is written as text")
    src = read_source("core/src/bridge/objc_bridge.mm")
    i = src.index('NSLog(@"ios32:    [%s %s] returned nil (raw %#llx)')
    stmt = src[i:src.index(";", i)]
    check("the nil answer's file name is an object to the format",
          ('returned nil (raw %#llx)%s%@",' in stmt, 'named ? named : @""' in stmt,
           "UTF8String" in stmt), (True, True, False))


@tier("anywhere")
def check_emptied_windows_only() -> None:
    """A root controller shows again only a window this side hid.

    The guest emptying a window it had on screen is answered by hiding it, and
    the controller that follows shows it again. A window that has never been
    shown is in the same state -- hidden, no controller -- and a guest's window
    class may hand itself its controller from inside its own -setHidden:NO,
    before super. Shown again from here, through that override, it goes round
    until the guest's call depth runs out.
    """
    src = read_source("core/src/bridge/objc_bridge.mm")
    arm = src[src.index("std::vector<void*>* emptied = &emptied_windows_;"):]
    arm = arm[:arm.index("\n        });\n")]
    check("a window is shown again only if this side hid it",
          "mine != emptied->end()" in arm and
          "emptied->push_back((void*)window)" in arm, True)
    check("...through UIWindow's own -setHidden:, never the guest's",
          "window.hidden = " in arm, False)
    check("...whose implementation is UIWindow's",
          "class_getMethodImplementation([UIWindow class]" in arm, True)
    check("...and the list goes with the session",
          "emptied_windows_.clear();" in src, True)


@tier("local")
def check_a_window_let_go_of_comes_off_the_screen() -> None:
    """A window the guest made and gave back its last reference to is taken
    off the screen, and the controllers in it are told it went.

    A library puts a panel up in a window of its own and takes it down with
    `[[[self view] window] release]` and nothing else. On a device the window
    deallocated: it left the screen, and the controller of the view in it was
    sent -viewDidDisappear:, which is where the library tells the app its
    panel is done and the app shows its own window again. Here the handle
    table and adoptWindow hold every window for the session, so the release
    freed nothing: the panel's window stayed over everything, clear and
    hit-testing, and the app behind it stayed hidden.

    Which release is the last is counted two ways, because a window is one of
    two kinds of object. A UIWindow is a host object, and the ledger of the
    references the guest holds of those says when its count runs out. A window
    of a class of the guest's own -- which is what the library's panel is --
    is made in the guest's window and counted by nobody, so the bridge counts
    the guest's references to it from its +alloc.

    **m32run --protos** asks the half that has no UIKit in it -- which release
    is the last one, of either kind. The rest is read, because it needs a
    window.
    """
    print("\na window let go of comes off the screen")
    src = read_source("core/src/bridge/objc_bridge.mm")
    # Which release is the last: the ledger's count of a watched object going
    # to nothing, said by guestMayRelease to the caller on its own thread.
    may = src[src.index("bool ObjCBridge::guestMayRelease(const void* obj) {"):]
    may = may[:may.index("\n}\n")]
    check("the release that counts off a watched object says so, and whether it was the last",
          ("const bool last = --it->second == 0;" in may,
           "if (last) guest_owed_.erase(it);" in may,
           "if (!watched_for_last_.empty() && watched_for_last_.count(obj)) {" in may,
           may.index("t_gave_back_watched = nullptr;") < may.index("const bool last = ")
           < may.index("t_gave_back_watched = obj;") < may.index("t_gave_back_last = last;")),
          (True, True, True, True))
    # Only a window the guest made: its +alloc is in the ledger from the
    # first, where a nib's window is held by references it never heard of.
    owned = src[src.index("void ObjCBridge::noteOwnedResult(uint32_t receiver, uint32_t result,"):]
    owned = owned[:owned.index("\n}\n")]
    made = owned[owned.index("if (!init_family) {"):owned.index("if (result == receiver) return;")]
    check("a window the guest makes with +alloc is watched, and nothing else is",
          (made.index("guestTookReference(made);")
           < made.index('static Class window_class = objc_getClass("UIWindow");')
           < made.index("if (window_class && classDescendsFrom(nativeClassOf(made), window_class))")
           < made.index("watchForLastReference(made);"),
           src.count("watchForLastReference(")),
          (True, 2))
    own = src[src.index("void ObjCBridge::watchWindowOfTheGuestsOwn(uint32_t word) {"):]
    own = own[:own.index("\n}\n")]
    check("...and so is one of a class of the guest's own, unless the class counts for itself",
          (re.sub(r"\s+", " ", made).count(
              "id made = hostObject(result); if (!made) { watchWindowOfTheGuestsOwn(result); "
              "return; }"),
           "if (!window_class || !word || ledgered(word)) return;" in own,
           "if (!classDescendsFrom(nativeClassOf(obj), window_class)) return;" in own,
           re.sub(r"\s+", " ", own).count(
               'if (guestImplements(obj, "retain") || guestImplements(obj, "release") || '
               'guestImplements(obj, "autorelease")) return;'),
           own.index("guestImplements(obj,") < own.index("watchInstanceForLastReference(obj);"),
           src.count("watchInstanceForLastReference(")),
          (1, True, True, 1, True, 2))
    # The releases that reach the object at once, each after the ledger has
    # counted it; an autorelease ends the watch instead.
    arm = src[src.index("noteDeclinedRelease(receiver, class_getName(receiver_class), sel_name,"):]
    arm = arm[arm.index("return result;"):]
    arm = arm[:arm.index("\n    }\n")]
    flat = re.sub(r"\s+", " ", re.sub(r"//[^\n]*", "", arm))
    check("a counted -release asks, before the send goes on; a counted -autorelease ends the watch",
          flat.startswith(
              'return result; } else if (strcmp(sel_name, "release") == 0) { '
              "guestLetGoOfItsLast(receiver); } "
              'else if (strcmp(sel_name, "autorelease") == 0) { '
              "guestLeftItToAPool(receiver); } }"), True)
    # An instance of the guest's own is not the ledger's, and its retains and
    # releases go on to the object as they did: counted on the way past, and
    # only while one is watched.
    check("...and the three sent to an instance of the guest's own are counted on the way past",
          flat.count(
              "} else if (!super && !stret && receiver && "
              "(cs.more & CachedSel::kCountsReference) && "
              "any_watched_instances_.load(std::memory_order_relaxed) && "
              "!object_isClass(receiver)) { "
              'if (strcmp(sel_name, "retain") == 0) guestInstanceRetained(receiver); '
              'else if (strcmp(sel_name, "release") == 0) guestLetGoOfItsLast(receiver); '
              'else if (strcmp(sel_name, "autorelease") == 0) guestLeftItToAPool(receiver);'),
          1)
    cg = read_source("core/src/bridge/cg_bridge.mm")
    libc = read_source("core/src/bridge/libc_bridge.mm")
    check("...and so do objc_release, CFRelease, a typed release, a property's old value and a strong variable's",
          ("guestLetGoOfItsLast(obj);\n                        [obj release];" in src,
           "guestLeftItToAPool(obj);\n                        [obj autorelease];" in src,
           "const bool owed = ledgered(cpu.r[0]) && guestMayRelease(obj);\n"
           "                if (owed || !ledgered(cpu.r[0])) guestLetGoOfItsLast(obj);" in src,
           # CFRelease is the arm above alone: CoreGraphics' bridge has none.
           "objc.guestLetGoOfItsLast(p);" not in cg,
           "if (owed && (owns & kReleasesArgument)) guestLetGoOfItsLast(obj);\n"
           "            else if (owed) guestLeftItToAPool(obj);" in src,
           "guestLetGoOfItsLast(prev);\n                [prev release];" in src,
           "if (!ledgered(had)) guestLetGoOfItsLast(old);\n"
           "                if (!ledgered(had) || guestMayRelease(old)) [old release];" in src),
          (True, True, True, True, True, True, True))
    # A retain this never hears of would take a window down that the guest
    # still holds: every place that tells the ledger of a host object's
    # reference tells the count of a guest instance's.
    check("every way the guest takes a reference to its own instance is counted",
          ("if (ledgered(word)) guestTookReference(obj);\n"
           "                else guestInstanceRetained(obj);" in src,
           "if (ledgered(stored_token)) guestTookReference(kept);\n"
           "            else if (!copy) guestInstanceRetained(kept);" in src,
           "if (ledgered(value)) guestTookReference(obj);\n"
           "                else guestInstanceRetained(obj);" in src,
           "if (ledgered(want)) guestTookReference(fresh);\n"
           "            else guestInstanceRetained(fresh);" in src,
           "if (objc.ledgered(word)) objc.guestTookReference(p);\n"
           "            else objc.guestInstanceRetained(p);" in cg,
           "if (objc.ledgered(object)) objc.guestTookReference(o);\n"
           "                else objc.guestInstanceRetained(o);" in libc),
          (True, True, True, True, True, True))
    last = src[src.index("void ObjCBridge::guestLetGoOfItsLast(const void* obj) {"):]
    last = last[:last.index("\n}\n")]
    check("the last is acted on once: the object is watched no more, and one taken again in between is not it",
          (last.index("if (t_gave_back_watched != obj) {")
           < last.index("if (!instanceGaveBack(obj, false)) return;")
           < last.index("if (!t_gave_back_last) return;")
           < last.index("if (!watched_for_last_.erase(obj)) return;")
           < last.index("if (guest_owed_.count(obj)) {")
           < last.index("takeDownWindowLetGo(const_cast<void*>(obj));"),),
          (True,))
    gave = src[src.index("bool ObjCBridge::instanceGaveBack(const void* obj, bool to_a_pool) {"):]
    gave = gave[:gave.index("\n}\n")]
    check("...and an instance's count running out, or a pool taking a reference, ends its watch",
          (gave.index("if (!to_a_pool && w.refs.fetch_sub(1, std::memory_order_relaxed) > 1) "
                      "return false;")
           < gave.index("w.obj.store(nullptr, std::memory_order_release);")
           < gave.index("return !to_a_pool;"),
           "// Nor waited for any longer; see watchInstanceForLastReference.\n"
           "    instanceGaveBack(obj, true);" in src,
           "for (WatchedInstance& w : watched_instances_) w.obj.store(nullptr);" in src),
          (True, True, True))
    pool = src[src.index("void ObjCBridge::guestLeftItToAPool(const void* obj) {"):]
    pool = pool[:pool.index("\n}\n")]
    gone = src[src.index("void ObjCBridge::forgetHandle(uint32_t handle, void* obj) {"):]
    gone = gone[:gone.index("\n}\n")]
    check("the watch ends with an autorelease, with the object, and with the session",
          ("watched_for_last_.erase(obj);" in pool and "instanceGaveBack(obj, true);" in pool,
           "if (!watched_for_last_.empty()) watched_for_last_.erase(obj);" in gone,
           "std::unordered_set<const void*>().swap(watched_for_last_);" in src),
          (True, True, True))
    # What is done with the window; what becomes of it is
    # check_a_window_let_go_of_goes_with_its_controllers's to run.
    down = src[src.index("void ObjCBridge::takeDownWindowLetGo(void* window) {"):]
    down = down[:down.index("\n}\n")]
    check("only a window that was adopted, once, on a live session, and not with IOS32_RELEASED_WINDOW=0",
          ("if (!embedded_ || !window || shut_down_ || died_) return;" in down,
           'getenv("IOS32_RELEASED_WINDOW")' in down,
           down.index("guest_windows_.end(), window) == guest_windows_.end())")
           < down.index("let_go_windows_.push_back(window);")
           < down.index("tableLetsGoOf(window);")
           < down.index("if (windowIsHeldBeside(window, 1)) return;")
           < down.index("[(id)window release];"),
           re.sub(r"\s+", " ", down).count(
               "if (std::find(let_go_windows_.begin(), let_go_windows_.end(), window) != "
               "let_go_windows_.end()) return;")),
          (True, True, True, 1))
    check("one somebody else had is looked at at the end of each turn, after the handle table's references",
          "if (in_transition_turn_) return;\n                sweepTransientHandles();\n"
          "                sweepWindowsLetGo();" in src, True)
    trampoline = src[src.index("void trampolineCall(ffi_cif* cif,"):]
    check("...and what UIKit says to its controllers as it goes waits for its end, on the main thread",
          "if (!off_main && !t->block && !t->function &&\n"
          "        b->waitsForAWindowsEnd((const void*)self_obj, t->selector)) {" in trampoline, True)
    listed = src[src.index('strcmp(sel_name, "windows") == 0 && receiver && embedded_ &&'):]
    listed = re.sub(r"\s+", " ", listed[:listed.index("cpu.r[0] = handleFor((void*)own);")])
    check("it is none of -[UIApplication windows] from the release on",
          "if (std::find(let_go_windows_.begin(), let_go_windows_.end(), w) == let_go_windows_.end()) "
          "[own addObject:(id)w];" in listed, True)
    # The key window is not one the guest let go of, and one it shows again is
    # its own after all.
    key = src[src.index("// The last one made key, which is the one -makeKeyAndVisible last"):]
    key = key[:key.index("cpu.r[0] = handleFor(key);")]
    back = src[src.index("void ObjCBridge::windowCameBack(void* window) {"):]
    back = back[:back.index("\n}\n")]
    shown = src[src.index("adoptWindow((void*)receiver);"):]
    shown = shown[:shown.index("if (sel_name[0] == 'p') key_window_ = (void*)receiver;")]
    check("it is not the key window any more, until the guest shows it again",
          ("if (key_window_ == window) key_window_ = nullptr;" in down,
           "if (!let_go_windows_.empty() && letGo(key)) {" in key,
           "for (std::vector<void*>* list : {&let_go_windows_, &let_go_told_})" in back,
           re.sub(r"\s+", " ", shown).count(
               "if (!let_go_windows_.empty() && !(sel_name[3] == 'R' && cpu.r[2] == 0)) "
               "windowCameBack((void*)receiver);"),
           "let_go_windows_.clear();\n    let_go_told_.clear();" in src),
          (True, True, True, 1, True))
    r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--protos", "--classes", "0"],
                       capture_output=True, text=True, timeout=120)

    def said(what: str) -> str:
        m = re.search(re.escape(what) + r"\s+(-?\d+)\s*$", r.stdout, re.M)
        return m.group(1) if m else "missing"

    check("the release that gives back the last reference is the one, and is told once",
          (said("a release that leaves the guest a reference is not its last"),
           said("...the release of the last one is"),
           said("...and is told once, whatever is sent after")),
          ("0", "1", "1"))
    check("...an autorelease is a pool's, and ends the watch at any count",
          (said("an autorelease of the last is a pool's still"),
           said("...and no release after it is taken for the last"),
           said("...nor after an autorelease that was not the last")),
          ("0", "0", "0"))
    check("...an object nobody watches is nothing, and a CFRelease is the same release",
          (said("the last reference to an object nobody watches is nothing"),
           said("a CFRelease of the last is the same release")),
          ("0", "1"))
    check("an instance of the guest's own is counted from its +alloc, by message and by objc_retain",
          (said("a guest instance still held by the guest is not let go of"),
           said("...its last release is the one"), said("...told once"),
           said("...and never after an autorelease"),
           said("...by objc_release as by the message")),
          ("0", "1", "1", "0", "1"))


@tier("local")
def check_super_dealloc_runs_the_chain() -> None:
    """[super dealloc] enters a guest superclass's teardown before destructing.

    A guest of this era frees what it made in -dealloc and hands the rest on
    with [super dealloc]. The bridge answers that send itself -- NSObject's
    would free() an address inside the guest window -- and it used to destruct
    the instance there and then, which skipped every superclass that had a
    -dealloc of its own.

    The one skipped is the one that matters. In cocos2d it is -[CocosNode
    dealloc] that releases a node's children, so a scene whose own -dealloc is
    a single [super dealloc] never released its layer, and that layer's own
    teardown never ran.
    """
    src = read_source("core/src/bridge/objc_bridge.mm")
    i = src.index("    if (super && (cs.flags & CachedSel::kDealloc)) {")
    arm = src[i:src.index("not_super_dealloc:", i)]
    check("the super-dealloc arm walks up for a guest -dealloc",
          "for (Class c = start_class; c; c = class_getSuperclass(c)) {" in arm, True)
    check("...only through classes the bridge synthesised",
          "if (!isSynthesisedClass((const void*)c)) break;" in arm, True)
    check("...entering the guest's own implementation, self back in r0",
          "cpu.r[recv_reg] = recv_handle;" in arm and
          "cpu.pc() = up->second & ~1u;" in arm, True)
    check("...and the walk comes before the teardown, not after it",
          arm.index("guest_imps_.find") < arm.index("objc_destructInstance"), True)

    # A guest of that shape. Nothing synthetic: the shape is read out of the
    # binary that has it.
    staged = _staged("cocos2d_scene", "check_super_dealloc_runs_the_chain")
    if staged:
        app, known = staged
        img = ObjCImage(MachO(app.read_bytes()))
        by_name = {c.name: c for c in img.classes}
        scene = by_name.get(known["scene"])
        base = by_name.get("Scene")
        node = by_name.get("CocosNode")
        check("the guest's scene is a Scene, which is a CocosNode",
              scene is not None and scene.superclass_name == "Scene" and
              base is not None and base.superclass_name == "CocosNode", True)
        check("...the scene writes a -dealloc of its own",
              scene is not None and
              any(m.name == "dealloc" for m in scene.methods), True)
        check("...Scene, in between, writes none",
              base is not None and
              not any(m.name == "dealloc" for m in base.methods), True)
        check("...and CocosNode's is the one that releases the children",
              node is not None and
              any(m.name == "dealloc" for m in node.methods), True)


@tier("anywhere")
def check_an_image_lookup_is_a_host_call() -> None:
    """+[UIImage imageNamed:]'s own path calls UIKit outside the section.

    UIKit's lookup asks +[UIScreen mainScreen] for a scale under a lock of
    UIScreen's own, and that block calls back into the guest. A guest that
    loads an image on a thread of its own, while the main thread, holding the
    turn in -layoutSubviews, waits in -addSubview: for the same lock, stops
    there: the callback queues for the turn when the bridge does not know the
    worker is inside a host call, and neither moves again.
    """
    print("\nan image lookup is a host call")
    src = read_source("core/src/bridge/objc_bridge.mm")
    arm = src[src.index('(strcmp(sel_name, "imageNamed:") == 0 ||\n'
                        '             strcmp(sel_name, "applicationImageNamed:") == 0)) {\n'
                        '            NSString* name'):]
    arm = arm[:arm.index("returnToGuest(interpreter, handleFor(image));")]
    # +applicationImageNamed: is what a program written against a beta of the
    # iPhone SDK 2.0 calls +imageNamed:, and UIKit 2.x answered it. It reaches
    # the same arm -- the guest's bundle, its .lproj first -- and not the
    # host's +imageNamed:, which looks in the launcher's bundle and finds
    # nothing; sent on, it was an unknown selector and the first screen's
    # -viewDidLoad ended at its backdrop.
    check("the beta's name for the lookup is the same arm, on the class",
          'receiver == image_class &&\n            (strcmp(sel_name, "imageNamed:") == 0 ||'
          in src, True)
    said = src[src.index('result.error = std::string("unknown selector ")'):][:200]
    check("an unknown selector sent to a class is printed as +[",
          '(class_isMetaClass(cls) ? "+[" : "-[") + class_getName(cls)' in said, True)
    check("both UIKit lookups are inside a HostCall",
          ("const HostCall out(*this);" in arm,
           arm.index("const HostCall out(*this);") <
               arm.index("[UIImage imageWithContentsOfFile:path]"),
           arm.index("const HostCall out(*this);") <
               arm.index("[UIImage imageNamed:name")),
          (True, True, True))


@tier("anywhere")
def check_a_data_read_is_a_host_call() -> None:
    """The NSData arm reads a file or a URL outside the section.

    The arm that builds a data over guest memory reads its content with
    Foundation's own +dataWithContentsOfFile: / +dataWithContentsOfURL:, inside
    the trap. A URL read can ask a guest NSURLProtocol on the loader's thread,
    and it is a network round trip, so it lends the turn as well, as
    sendSynchronousRequest: does. Read inside the section, it holds the bridge
    for as long as the read takes while another thread waits to enter it.
    """
    print("\na data read is a host call")
    src = read_source("core/src/bridge/objc_bridge.mm")
    arm = src[src.index('strcmp(sel_name, "initWithBytes:length:") == 0)) {'):]
    arm = arm[:arm.index("id built = nil;")]
    file_read = arm.index("src = [NSData dataWithContentsOfFile:")
    url_read = arm.index("src = [NSData dataWithContentsOfURL:")
    file_scope = arm[arm.rindex("if (from_file", 0, file_read):file_read]
    check("a file's read is inside a HostCall",
          "const HostCall out(*this);" in file_scope, True)
    url_scope = arm[arm.rindex("if (from_url", 0, url_read):url_read]
    check("a URL's read lends the turn and is inside a HostCall",
          ("const LentGuestTurn lent(*this);" in url_scope,
           "const HostCall out(*this);" in url_scope,
           url_scope.index("const LentGuestTurn lent(*this);") <
               url_scope.index("const HostCall out(*this);")),
          (True, True, True))


@tier("anywhere")
def check_a_predicate_parse_is_a_host_call() -> None:
    """+[NSPredicate predicateWithFormat:]'s own paths parse outside the section.

    The parser holds a lock of NSPredicate's own while it validates key paths,
    and validating one calls back into the guest. Two guest threads building
    predicates at once are enough: the one inside the parse queues for the turn
    still holding the bridge, the main thread cannot enter it, and the other
    worker cannot get the lock.
    """
    print("\na predicate parse is a host call")
    src = read_source("core/src/bridge/objc_bridge.mm")
    for sel, said in (("predicateWithFormat: ", 'result.error = std::string(sel_name) + " " +\n'),
                      ("predicateWithFormat:arguments: ",
                       'result.error = std::string("predicateWithFormat:arguments: ")')):
        end = src.index(said)
        arm = src[src.rindex("@try {", 0, end):end]
        check(f"the {sel.strip()} parse is inside a HostCall",
              "const HostCall out(*this);" in arm and
              arm.index("const HostCall out(*this);") <
                  arm.index("[NSPredicate predicateWithFormat:"),
              True)


@tier("mac")
def check_a_list_of_objects_that_ends_at_nil_is_handed_over() -> None:
    """A framework method declared with `...` is handed the guest's whole list.

    The encoding of +[CIFilter filterWithName:keysAndValues:] stops at the
    first key, so the send was made with that one and the callee read the rest
    from this side's stack: CoreImage retained a word that was no object and the
    launcher went down with the app. +appearanceWhenContainedIn: and
    CoreImage's other lists were the same, and +[NSExpression
    expressionWithFormat:] read its arguments so.

    m32run --nillist sends them as a guest does, with other words after the nil."""
    print("\na list of objects that ends at nil is handed over")
    with tempfile.TemporaryDirectory() as tmp:
        image = asm_image(Path(tmp), "    .globl _nothing\n_nothing:\n    bx lr\n")
        r = subprocess.run([str(M32RUN), str(image), "--classes", "0", "--nillist"], capture_output=True, text=True,
                           timeout=300)
    said = dict(re.findall(r"^  (\w.*?): (.*)$", r.stdout[r.stdout.index("a list of objects that ends at nil"):], re.M))
    check("a class's list, through the registers and the stack",
          (said.get("one"), said.get("three"), said.get("fourteen")),
          ("a", "a b c", " ".join(f"n{i}" for i in range(14))))
    check("...one that is ended before it begins", said.get("none"), "")
    check("a filter's keys and values", said.get("a filter's contrast and saturation"), "2 0.5")
    check("an expression's format and its arguments", said.get("an expression"), "age + 3")
    check("a dialogue's titles and a collection's members from an override to the class above it",
          [said.get(f"{what} to super") for what in ("titles", "no titles", "members")], ["no a b", "no", "a b c"])
    check("a format and its arguments from an override to the class above it", said.get("a format to super"), "3% of b")
    check("a method of the name of a filter's that takes one object is sent the one",
          (r.returncode, said.get("a method of that name that takes one")), (0, "a"))


@tier("mac")
def check_an_initialiser_makes_the_kind_it_was_asked_for() -> None:
    """A list or a format read on this side makes what the allocation was for.

    Each was answered with the mutable kind, for an initialiser and for
    -stringByAppendingFormat: alike, and a mutable string's copy is another
    string. A publisher's page stored a path it had only been lent, asked for a
    string out of it and kept that: the same string on an iPhone 5, with the
    reference that the stored one lived by, and here another, so that the path
    was gone by the next turn and the page's read of it raised.

    m32run --nillist sends each to what +alloc of a class and of its mutable twin
    answers, and asks whether the copy of what comes back is the object itself."""
    print("\nan initialiser makes the kind it was asked for")
    with tempfile.TemporaryDirectory() as tmp:
        image = asm_image(Path(tmp), "    .globl _nothing\n_nothing:\n    bx lr\n")
        r = subprocess.run([str(M32RUN), str(image), "--classes", "0", "--nillist"], capture_output=True, text=True,
                           timeout=300)
    said = dict(re.findall(r"^  (\w.*?): (.*)$", r.stdout[r.stdout.index("a list of objects that ends at nil"):], re.M))
    line = "a and 7 more than that of them"
    for what, made in (
        ("NSString initWithFormat:", line), ("NSString initWithFormat:locale:", line),
        ("NSString initWithFormat:arguments:", line),
        ("NSArray initWithObjects:", "( a, b )"), ("NSArray initWithObjects:count:", "( a, b )"),
        ("nothing in an NSArray initWithObjects:", "( )"),
        ("NSSet initWithObjects:", "{( a )}"), ("NSSet initWithObjects:count:", "{( a )}"),
        ("NSOrderedSet initWithObjects:", "{( a, b )}"), ("NSOrderedSet initWithObjects:count:", "{( a, b )}"),
        ("NSDictionary initWithObjectsAndKeys:", "{ b = a; }"),
        ("NSDictionary initWithObjects:forKeys:count:", "{ b = a; }"),
    ):
        check(f"{what} its own copy, and another's of the mutable class", said.get(what),
              f"{made}, its own copy; {made}, its copy is another")
    check("a counted set counts what it was given", said.get("a counted set"), "2")
    check("-stringByAppendingFormat: answers a string that is its own copy, of a mutable one too",
          [said.get(f"appended to an {name}") for name in ("NSString", "NSMutableString")],
          [f"{line}b and 8 more than that of them, its own copy"] * 2)
    # An instance of a class of the guest's own is answered as it was: its
    # class's initialiser would be asked for members it reads as 32-bit words.
    src = read_source("core/src/bridge/objc_bridge.mm")
    check("...and none of it is asked of an instance of the guest's own class",
          (src.count("receiver, belongsToTheGuest(receiver)"), "if (guests || object_isClass(allocated)" in src,
           "if (guests || !text || object_isClass(allocated)" in src), (4, True, True))


@tier("anywhere")
def check_key_window_is_the_one_made_key() -> None:
    """-[UIApplication keyWindow] answers the window the guest made key.

    Not the last one adopted: a root controller set on a window adopts it too.
    A guest may show an overlay by -setHidden:NO alone, and its controller's
    -prefersStatusBarHidden may ask the key window's root for the controller on
    top and then ask that one -- itself, answered with the overlay.
    """
    print("\nthe key window")
    src = read_source("core/src/bridge/objc_bridge.mm")
    i = src.index('strcmp(sel_name, "keyWindow") == 0 && receiver &&')
    arm = src[i:i + 2500]
    key = src[src.index("void* ObjCBridge::guestKeyWindow() {"):]
    key = key[:key.index("\n}\n")]
    check("keyWindow answers the window last made key",
          "void* key = guestKeyWindow();" in arm and "key_window_ &&" in key
          and "cpu.r[0] = handleFor(key);" in arm, True)
    check("...which -makeKeyAndVisible and -makeKeyWindow name",
          "key_window_ = (void*)receiver;" in src and '"makeKeyWindow",' in src, True)
    check("...and the session forgets",
          "key_window_ = nullptr;" in src, True)
    # Three20's navigator takes the key window when there is one and makes its
    # own when there is not; the launcher's window is not the guest's.
    i = src.index('strcmp(sel_name, "keyWindow") == 0 && receiver && embedded_ &&')
    arm = src[i:i + 600]
    check("...and nil while the guest has made none, not the launcher's",
          ("guest_windows_.empty() &&" in arm, "cpu.r[0] = 0;" in arm), (True, True))
    # A guest may show its window by -setHidden:NO and a -makeKeyAndVisible
    # performed after a delay, which the run loop sends.
    i = src.index("const auto performs_show = [&] {")
    arm = src[i:src.index("// Which of them is key, for", i)]
    check("a window unhidden, or shown by a perform for later, is adopted too",
          ('(strcmp(sel_name, "setHidden:") == 0 && (cpu.r[2] & 0xFF) == 0)' in arm,
           'strncmp(sel_name, "performSelector:withObject:afterDelay:", 38) == 0' in arm,
           "(SEL)later.sel == @selector(makeKeyAndVisible)" in arm,
           "if (sel_name[0] == 'p') key_window_ = (void*)receiver;" in arm),
          (True, True, True, True))


@tier("anywhere")
def check_a_nil_subview_is_nothing() -> None:
    """addSubview: nil is a send that does nothing, as it was in the era.

    An app of the era adds a view whether or not there is one. Refused, the
    failure ends the method the send is in -- a -viewDidLoad, and a first
    screen that is never assembled.
    """
    print("\na nil subview")
    src = read_source("core/src/bridge/objc_bridge.mm")
    i = src.index("const bool nil_ok = sel_name[0] == 's';")
    arm = src[i:i + 1200]
    check("a nil word to addSubview:/insertSubview: returns before the refusal",
          "if (!nil_ok && !cpu.r[2]) {" in arm
          and arm.index("if (!nil_ok && !cpu.r[2]) {") < arm.index("id arg = (id)objectFor(cpu.r[2]);"),
          True)
    check("...answers the guest and is not forwarded",
          "returnToGuest(interpreter, 0);" in arm and "result.handled = true;" in arm, True)


@tier("anywhere")
def check_an_out_parameter_is_written_only_where_it_can_be() -> None:
    """A wide out parameter is copied back only when the callee wrote one and only where the guest can write.

    A guest may hand -writeToFile:atomically:encoding:error: an `error:`
    pointing into its own __text; a device's call, succeeding, never touches
    it, and an unconditional copy-back writes into a read-only page from bridge
    code and takes the launcher down. What the two paths of a send do is asked
    by check_a_slot_the_callee_left_alone_is_left.
    """
    print("\nan out parameter is written only where it can be")
    src = read_source("core/src/bridge/objc_bridge.mm")
    back = src[src.index("void takeOutCellBack("):]
    back = back[:back.index("\n}\n")]
    check("the copy-back skips a cell left as it was filled and an unwritable slot",
          ("if (now == out.was) return;" in back,
           "if (word == memory.read<uint32_t>(out.slot) || !memory.isWritable(out.slot)) return;" in back,
           back.index("isWritable") < back.index("memory.write<uint32_t>(out.slot, word);")),
          (True, True, True))
    check("...on both paths of a send, and nowhere else is a cell filled",
          (src.count("takeOutCellBack(*this, "), src.count("lendOutCell(*this, "), src.count("widenPointee(")),
          (2, 2, 2))
    # The cell is guest memory. A guest method reached from the host is given
    # its caller's own slot in its place (guestWordFor), and a word below 4 GiB
    # that is in one all the same is the guest's. Narrowed, such a word comes
    # back as a handle of a handle or of a guest address.
    fn = src[src.index("uint32_t narrowPointee(ObjCBridge& b, const ArgType& t, uint64_t v) {"):]
    fn = fn[:fn.index("\n}\n")]
    check("...and a word the guest wrote there comes back as itself",
          "if (t.pointee_object && v < (1ull << 32)) return static_cast<uint32_t>(v);" in fn
          and fn.index("v < (1ull << 32)") < fn.index("b.handleFor("),
          True)


@tier("anywhere")
def check_a_performed_block_is_a_block() -> None:
    """A guest block handed to a perform reaches the performed method as a block.

    The perform's own signature says `id`, and an id that is a guest block is
    otherwise its stand-in, which answers messages and cannot be called. A
    guest that performs -requestRecordPermission: with its completion block has
    AVAudioSession call the stand-in, which is signal 10.
    """
    print("\na performed block")
    src = read_source("core/src/bridge/objc_bridge.mm")
    i = src.index("} else if ((t.is_object || t.is_opaque) && i >= 3 && types[2].is_selector &&")
    arm = src[i:i + 1600]
    check("an object argument of a perform that is a guest block literal is made a block",
          'strncmp(sel_name, "performSelector", 15) == 0 &&' in arm
          and "isGuestBlockLiteral(static_cast<uint32_t>(raw))" in arm
          and "blockFor(static_cast<uint32_t>(raw), performed)" in arm, True)
    check("...before the ordinary object conversion",
          i < src.index("} else if (t.is_object || t.is_opaque) {\n            storage[i] = reinterpret_cast<uint64_t>(\n                objectFor(static_cast<uint32_t>(raw)));", i), True)


@tier("local")
def check_observed_objects_go_the_long_way() -> None:
    """A guest object under KVO is not reached by the guest-to-guest shortcut.

    -addObserver:forKeyPath: makes a subclass of the object's class, overrides
    the setter for that key in it, and points the object's isa at that class:
    the notification is not in the setter, it is in the class standing above
    it. Branching straight to the guest's own implementation -- which is what
    a guest-to-guest send does, because the arguments are already in the
    guest's layout -- walks past that class, so the setter runs, the value
    changes, and nothing is ever told.

    A guest whose view controller observes keys on one object, every one of
    them a plain synthesised setter, is the whole of that: the buttons reach
    the guest, the setters run, and the screen never changes once.
    """
    src = read_source("core/src/bridge/objc_bridge.mm")
    i = src.index("    // A guest method reached from guest code needs no marshalling")
    j = src.index("        // What the guest's own runtime would have found", i)
    gate = src[i:j]
    check("an observed receiver is named by the class the runtime builds",
          '"NSKVONotifying_", 15) == 0' in gate, True)
    check("...and it turns the guest-to-guest shortcut off for that send",
          "if ((!observed || stret || !observer_answers) &&" in gate, True)
    check("...ahead of the walk of the guest's own method lists, not after it",
          gate.index("const bool observed") < gate.index("observer_answers = false;")
          < gate.index("if ((!observed || stret || !observer_answers) &&"),
          True)
    # Only for a selector the observer's class answers itself: the setters it
    # overrides, -class, -dealloc. Every other send ends in the same guest
    # method either way, and the long way converts a struct argument through
    # NSInvocation, which traps on a union in one.
    own = gate[gate.index("bool observer_answers = false;"):
               gate.index("if ((!observed || stret || !observer_answers) &&")]
    check("...which is a selector in the observer's class's own list",
          ("class_copyMethodList(cls, &count)" in own,
           "observer_answers = method_getName(own[i]) == sel;" in own,
           "free(own);" in own,
           "if (observed && !stret) {" in own,
           "class_getMethodImplementation" not in own and "class_getInstanceMethod" not in own),
          (True, True, True, True, True))
    # But not for a struct return. The observer's class overrides setters,
    # which return nothing, and the long way reads a four-byte struct back out
    # of r0 -- while a C++ type with a constructor is returned through the
    # caller's buffer at any size, which only the guest's choice of
    # objc_msgSend_stret says. Taken the long way, a smart pointer returned
    # like that is written over the receiver's own isa.
    check("...except a struct-returning send, which still branches to the guest",
          "(!observed || stret || !observer_answers)" in gate, True)

    # A guest of that shape: its keys, all plain properties of the class whose
    # instance the view controller observes.
    staged = _staged("kvo_plain_setters", "check_observed_objects_go_the_long_way")
    if staged:
        app, known = staged
        mo = MachO(app.read_bytes())
        img = ObjCImage(mo)
        vc = next((c for c in img.classes if c.name == known["controller"]), None)
        logic = next((c for c in img.classes if c.name == known["observed"]), None)
        check("the guest's view controller observes something",
              vc is not None and
              "observeValueForKeyPath:ofObject:change:context:" in
              [m.name for m in vc.methods] and
              known["starts"] in [m.name for m in vc.methods], True)
        # The method that starts it is sends of
        # addObserver:forKeyPath:options:context: in a row, each with its key
        # path in the literal pool that follows.
        keys = []
        for at in known["key_path_literals"]:
            try:
                _, _, data, ln = struct.unpack("<4I", mo.read(at, 16))
                keys.append(mo.cstring(data))
            except Exception:
                pass
        check("...and the key paths are the watch itself",
              keys, known["key_paths"])
        setters = {m.name for m in logic.methods} if logic else set()
        check("...each of them a plain setter on the observed object, with no "
              "notification of its own to give",
              set(known["setters"]) <= setters, True)


@tier("anywhere")
def check_a_guests_view_tree_can_be_pictured() -> None:
    """Anything that draws a guest's view tree got nothing where a film was.

    A UIImageView playing an animationImages sequence keeps its frames in a
    keyframe animation on the layer's contents and leaves the model empty --
    -image nil, layer.contents nil. The presentation shows the film; the model
    shows nothing. So everything that renders the *tree* rather than the glass
    -- a page curl, -renderInContext:, a printed page -- draws a blank where
    the picture is, and a view whose whole face is one of those draws as
    nothing at all.

    Measured, and the measurement is the other half of this: the walk reports
    what share of the outgoing page has ink in it, taken twice, once off the
    glass and once off the layer tree. A title screen that is one such film
    read 100% and 1%; a page of four still images read 100% and 100%. With the
    frame copied into the model both read 100%.

    That did not fix the curl it was found under -- the outgoing side of that
    transition is still the page being revealed, and where it is drawn from is
    still the open question -- so it is here on its own account: a guest's view
    tree that cannot be pictured is wrong wherever anything asks for a picture
    of it.
    """
    src = read_source("core/src/bridge/objc_bridge.mm")
    arm = src[src.index('if (strcmp(sel_name, "setAnimationTransition:forView:cache:") == 0'):]
    arm = arm[:arm.index("\n        }\n")]
    check("an animating image view's frame is copied into the model",
          "iv.layer.presentationLayer.contents" in arm
          and "iv.layer.contents = frame" in arm, True)
    check("...only where the model is empty and the film is running",
          "if (iv.layer.contents || !iv.isAnimating) continue;" in arm, True)
    check("...falling back to the first frame when there is no presentation",
          "iv.animationImages.firstObject.CGImage" in arm, True)
    # And the measurement, which is what says whether it worked.
    check("the outgoing page is measured off the glass and off the tree",
          "drawViewHierarchyInRect" in arm and "renderInContext" in arm, True)
    check("...as the share that has ink in it",
          "pictures as %d%% off the glass" in arm, True)
    # A transition on no view: UIKit takes it, and the walk began its list with
    # the nil and raised out of the guest's launch.
    check("...and none of it is done for a transition on no view",
          "if (anim_transition_said_ < 8 && anim_transition_view_) {" in arm, True)


@tier("anywhere")
def check_the_eras_transition_says_what_it_became() -> None:
    """What UIKit makes of +setAnimationTransition:forView:cache:, said once.

    The era's whole-screen change is a curl or a flip set on a class method
    around a block: begin, name the transition and the view, swap the
    subviews, commit. What it turns into now is a CATransition on that view's
    layer, and the two things that decide whether it looks right -- when it
    starts and what it has to draw -- are visible nowhere else. A screenshot
    cannot show it either: it is an animation, and by the time one is taken it
    is over.

    The failure these lines were written for is a page replaced instantly and
    *then* a translucent curl sweeping across the page that is already there.
    They say what the transition is -- its type, its duration, when it starts
    -- and what the outgoing view is, which is what differs between a
    transition that looks wrong and one that looks right: a single UIImageView
    playing an animationImages sequence keeps its frames in a keyframe
    animation on the layer's contents and leaves -image and the model contents
    both nil.

    Read on the following turn, because at the moment of the send the block
    has not been committed and the layer carries nothing yet.
    """
    src = read_source("core/src/bridge/objc_bridge.mm")
    check("the transition's view is remembered when it is named",
          "anim_transition_view_ = objectFor(cpu.r[3]);" in src, True)
    check("...and forgotten when a new block opens",
          "anim_transition_view_ = nullptr;" in src, True)
    # The diagnostic arm, not the one that runs the transition: both open on
    # -commitAnimations and the first is no longer the one this describes.
    arm = src[src.index('receiver == (id)objc_getClass("UIView") && anim_transition_view_ &&\n'
                        '            anim_transition_said_ < 8) {'):]
    arm = arm[:arm.index("\n        }\n")]
    check("what UIKit made of it is read on the next turn",
          "dispatch_async(dispatch_get_main_queue()" in arm, True)
    check("...and says the kind, the length and when it starts",
          all(s in arm for s in ("CATransition", "a.duration", "a.beginTime")), True)
    check("...bounded, because a game does this on every screen change",
          "anim_transition_said_ < 8" in arm, True)
    # Every selector an arm tests for has to be on the special-case list, or
    # the arm is never reached. Both of these were added with the arm.
    names = src[src.index("static bool msgSendSpecialName(const char* n) {"):]
    names = names[:names.index("\n}\n")]
    for sel in ("commitAnimations", "setAnimationTransition:forView:cache:"):
        check(f"{sel} is on the special-case list", f'"{sel}",' in names, True)


@tier("anywhere")
def check_play_says_where_it_came_from() -> None:
    """Every -play is counted; a few say which of the guest's loops made them.

    The counter has been there since a game whose whole soundtrack is a file
    and a -play read out of the sample counters as unbroken silence. A count
    answers "is it playing at all". It does not answer "why is it playing the
    same effect ten times a second", which is the other half of what goes wrong
    with sound -- and that one needs the call site.

    A game screen can take the count from about fifty to thousands within
    seconds and never stop, which is what the person at the phone hears as one
    button being hammered. The send is always the same line of the guest's
    sound manager; what differs, and what says which loop is doing it, is the
    chain above it.

    Outside the trace budget, for the reason the network lines are: sound
    starts long after a launch has spent it. The first dozen and then one in
    two hundred, because twelve would all be spent on the menu music before the
    loop that matters has started.
    """
    src = read_source("core/src/bridge/objc_bridge.mm")
    i = src.index("++player_starts_;")
    arm = src[i:i + 1600]
    check("the first few plays say where they came from",
          'audio: [%s play] #%llu from %#x' in arm, True)
    check("...with the guest's own call chain above the send",
          "guestCallChain(cpu.r[7])" in arm, True)
    check("...and a sample after that, for a loop that starts late",
          "player_starts_ % 200 == 0" in arm, True)
    check("...outside the trace budget, like the network lines",
          "trace_out_" not in arm, True)


@tier("local")
def check_guest_window_centre() -> None:
    """A guest window's -center is the middle of the space it is asked about.

    `inbound.center = [[view window] center]` is how an app of this era puts a
    whole screen in the middle of the display, and it worked because a window's
    two rectangles were the same one: the frame was {0,0,320,480} and so was
    the bounds. Here they are not. A guest window keeps the bounds the guest
    drew for and is fitted onto the display with a scale and an offset, so
    -center answers a point in the scene's coordinates -- which is then handed
    to -setCenter: on a view whose parent is 320 by 568. A screen placed that
    way came up 42 points right and 189 points down inside the window and
    hung off two edges.

    Only a window: a view's own -center is a real answer in a real parent, and
    only a window has a frame this side chose.
    """
    src = read_source("core/src/bridge/objc_bridge.mm")
    arm = src[src.index("    // A guest window's centre, in the space the guest"):]
    arm = arm[:arm.index("\n    // A window the guest has emptied")]
    check("the answer is the midpoint of the window's own bounds",
          "CGRectGetMidX(b)" in arm and "CGRectGetMidY(b)" in arm, True)
    check("...taken from bounds rather than from the frame this side set",
          ")receiver).bounds" in arm, True)
    check("...for a window this bridge adopted and nothing else",
          "guest_windows_.begin()" in arm, True)
    check("...answered through the caller's buffer when the send is a stret",
          "if (stret)" in arm and "cpu.r[0]" in arm, True)
    check("...and in r0/r1 when it is not, because the entry point is the "
          "compiler's choice",
          "cpu.r[1] = wy;" in arm, True)
    check("...as two 4-byte words, which is what a CGPoint is over there",
          "memcpy(&wx, &cx, 4)" in arm, True)

    # A guest that does it: a method of its own reads the window's centre and
    # sets the incoming view's to it.
    staged = _staged("window_centre", "check_guest_window_centre")
    if staged:
        app, known = staged
        mo = MachO(app.read_bytes())
        img = ObjCImage(mo)
        cls = next((c for c in img.classes if c.name == known["class"]), None)
        flip = next((m for m in cls.methods
                     if m.name.startswith(known["method_starts"])), None) if cls else None
        check("the guest centres a screen against its window",
              flip is not None, True)


@tier("local")
def check_nocopy() -> None:
    """The four "NoCopy" initialisers, driven with a pointer into the guest.

    Their contract is in two halves -- the object keeps the pointer it is given,
    and it frees that pointer when it is done -- and the second half cannot be
    kept for a guest address. The block came out of the guest's own arena;
    libmalloc never saw it, and the free aborts the process inside Foundation's
    own initialiser, three frames under a send the guest thinks succeeded.
    A guest that asks for one of these four can die there on every launch
    before it draws anything.

    So the block is lent instead: freeWhenDone:NO, which is the half that can be
    kept. What is pinned here is that each of the four answers with a real
    object of the right length, that the guest's own bytes are unchanged
    afterwards, and -- the whole point -- that the process is still running to
    say so. With the guard disabled this probe ends in SIGABRT on the
    zero-length case, which is the one such a guest passes.
    """
    print("\nnocopy")
    if not PRIMARY_IMAGE.exists():
        check("the nocopy probe's image is built", False, True)
        return
    r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", "--nocopy"],
                       capture_output=True, text=True)
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout + r.stderr)
    check("the probe runs to the end rather than aborting", r.returncode, 0)
    # -copy of a block literal on the stack comes back as a copy. In this image
    # the stack block's isa is a host class and the send takes the ordinary
    # path, so this guards that path; the refusal-path arm for an isa that is a
    # guest-heap word is pinned by check_a_stack_block_answers_copy.
    # A method signature measures returns in the guest's widths: Titanium's
    # KrollMethod keeps a proxy factory's answer only when the length is 4,
    # and with the host's 8 every Ti.UI.create... answered undefined.
    check("methodReturnLength is the guest's: an object is four, void nothing",
          field(out, r"methodReturnLength of an object return: (\d+, of a void one: \d+)", str),
          "4, of a void one: 0")
    # An NSMutableOrderedSet may be made from the array user defaults hand back;
    # iOS 6's Foundation read it, today's raises.
    check("an ordered set made from an array has the array's members",
          field(out, r"initWithOrderedSet: given an array: ([a-z0-9 ]+)", str), "3 members")
    # The variadic -initWithObjects: is NSSet's and NSOrderedSet's as well, and
    # the bridge built an array for all three: an ordered set came out an
    # NSMutableArray and -unionOrderedSet: raised.
    # ES 1.1's paletted textures expand to RGBA8, where PALETTE8_R5_G6_B5
    # once came back GL_INVALID_ENUM. The first texel of a four-bit texture
    # is the high nibble; each mip level follows the last.
    check("a paletted texture expands: four-bit, eight-bit with a mip level, and short data",
          (field(out, r"PALETTE4_RGBA8 3x1: ([0-9, ]+)", str),
           field(out, r"PALETTE8_R5_G6_B5 2x2 with its 1x1: ([^\n]+)", str),
           field(out, r"indices cut short: (\w+)", str)),
          ("16,239,1,201 32,223,2,202 240,15,15,215",
           "2 levels; 255,0,0,255 then 0,0,255,255, and 0,255,0,255", "refused"))
    check("a variadic -initWithObjects: answers the kind alloc was for",
          tuple(field(out, r"\[\[" + c + r" alloc\] initWithObjects:a, b, nil\]: ([A-Za-z_ ]+)", str)
                for c in ("NSMutableOrderedSet", "NSMutableSet", "NSMutableArray")),
          ("a kind of it",) * 3)
    check("-copy of a stack block literal answers a copy",
          field(out, r"-copy of a stack block literal: ([a-z ]+)", str), "a copy elsewhere")
    # A capacity of -1 is none, as it was to 32-bit CF: a guest's count less one
    # widens to four billion and CF aborts.
    check("-initWithCapacity: with the guest's -1 makes a dictionary",
          field(out, r"-initWithCapacity: with the guest's -1: ([a-z ]+)", str), "a dictionary")
    # UIKit's deferred -dealloc of a guest view reached the corpse it had
    # become at teardown, and NSObject's -dealloc freed window memory: the
    # launcher went down after the app had closed.
    check("a corpse's -dealloc frees nothing",
          field(out, r"a corpse's -dealloc: ([a-z ]+)", str), "frees nothing")
    # objectFor asked about a literal first must not make it the opaque
    # stand-in, which is kept by address: a guest copying several literals
    # in turn would copy the one stand-in instead of each of them.
    check("...and still does after objectFor was asked about it, which made no stand-in",
          (field(out, r"a literal objectFor was asked about: ([a-z -]+),", str),
           field(out, r"a literal objectFor was asked about: [a-z -]+, and -copy gives ([a-z ]+)", str)),
          ("no stand-in", "a copy elsewhere"))
    # A guest may call NSObject's own
    # -performSelector:withObject:afterDelay:inModes: past its override through
    # [NSObject instanceMethodForSelector:]; given a send trap for it, it finds
    # the override again until the stack runs out.
    m = re.search(r"NSObject's IMP for description says: (.+)", out)
    check("an IMP asked of a class runs that class's method",
          m.group(1) if m else None, "NSObject's")
    # A render loop of the era: `[pool drain]; [pool release];` each frame.
    check("a drained pool's -release is answered",
          field(out, r"a drained pool's -release: ([^\n]+)", str), "answered")
    # A render thread of the era: one pool made before the loop, `[pool drain]`
    # at the end of every frame and no release. The record of the drained pool
    # went with the second -drain and the third was a send to a dead handle,
    # which ended the thread. It stays until the -release.
    check("...and one drained every frame is answered each time, until its -release",
          field(out, r"one pool drained frame after frame: ([^\n]+)", str),
          "drain answered, drain answered, drain answered, retain self, autorelease answered, "
          "drain answered, release answered, drain refused")
    pools = read_source("core/src/bridge/objc_bridge.mm")
    k = pools.index("void ObjCBridge::noteDrainedPool(uint32_t handle) {")
    check("...and at the cap the record longest unasked is dropped, not all of them",
          ("drained_pools_.erase(drained_pool_order_.front());" in pools[k:k + 800],
           ") drained_pools_.clear();" in pools),
          (True, False))
    check("a tagged index path is messaged like any object",
          field(out, r"a tagged index path's -compare: ([^\n]+)", str), "answered -1")
    # The indexes are NSUIntegers, four bytes each in the guest.
    check("an index path's indexes cross at the guest's width, both ways",
          (field(out, r"an index path made from guest indexes: ([^\n]+)", str),
           field(out, r"-getIndexes: into the guest: ([^\n]+)", str)),
          ("{length = 3, path = 1 - 2 - 3}", "1 2 3, after it 0xeeeeeeee"))
    check("an index set's indexes and range cross at the guest's width",
          field(out, r"-getIndexes:maxCount:inIndexRange: gives ([^\n]+)", str),
          "3: 2 5 7, after it 0xeeeeeeee, range left 8+0")
    # Archived bytes read with -decodeBytesWithReturnedLength: were handed over
    # as a host address, and the guest faulted on it.
    check("a coder's bytes are copied where the guest can read them",
          (field(out, r'decodeBytesForKey:returnedLength: gives the guest "(.*)"', str),
           field(out, r'decodeBytesWithReturnedLength: gives the guest "(.*)"', str)),
          ("KEYED", "pln"))
    # Unless the guest answers -methodForSelector: itself: FoundationExtension
    # (under UI7Kit) returns a method object and sends it -implementation.
    objc_src = read_source("core/src/bridge/objc_bridge.mm")
    k = objc_src.index("bool guest_answers_itself = false;")
    arm = objc_src[k:k + 900]
    check("...unless the guest's own -methodForSelector: is there to answer",
          ("guest_imps_.count({(const void*)c, (const void*)sel})" in arm,
           "if (!stret && !guest_answers_itself" in arm),
          (True, True))
    # A DispatchQueue(label:) allocates OS_dispatch_queue, and the launcher
    # died in _os_object_retain on the bridge's own retain of it.
    # A guest may store class_replaceMethod's answer as a method's original
    # and branch to it; the answer was 1, which is pc 0.
    check("class_replaceMethod answers the implementation it replaced",
          "class_replaceMethod answers the class's own as a trap: yes, an inherited one as NULL: yes"
          in out, True)
    check("a dispatch class's alloc is a placeholder the guest may dispose of",
          "a dispatch class's alloc is a placeholder: yes, disposed of: yes" in out, True)
    # It is the process's: a reference written to the session's ledger for it
    # is one the session's end gives back, and the restart found it freed.
    objc_src = read_source("core/src/bridge/objc_bridge.mm")
    nor = objc_src[objc_src.index("void ObjCBridge::noteOwnedResult(uint32_t receiver, uint32_t result,"):]
    nor = nor[:nor.index("\n}\n")]
    check("...and is never written to the guest's ledger",
          "if (obj == (id)osObjectPlaceholder()) return nil;" in nor, True)
    for sel, want in (
        ("dataWithBytesNoCopy:length:", "NSConcreteData length 16"),
        ("dataWithBytesNoCopy:length:freeWhenDone:", "NSConcreteData length 16"),
        ("initWithBytesNoCopy:length:freeWhenDone:", "NSConcreteData length 16"),
    ):
        m = re.search(re.escape(sel) + r" -> (.+)", out)
        check(f"{sel} keeps the guest's bytes", m.group(1) if m else None, want)
    m = re.search(r"with a zero length -> (.+)", out)
    check("a zero length is answered rather than freed",
          m.group(1) if m else None, "_NSZeroData length 0")
    m = re.search(r"encoding:freeWhenDone: -> (.+)", out)
    check("the string form reads the guest's bytes",
          m.group(1) if m else None, "guest")
    # -initWithCStringNoCopy:length:freeWhenDone:, whose free came at the
    # session's end, from releaseHandles, on a guest address.
    # An NSRange read and written through a pointer is narrowed back, not
    # written sixteen bytes wide over the guest's eight.
    check("a struct through a pointer crosses at the guest's width",
          field(out, r"an effective range through a pointer: ([^\n]+)", str),
          "2+3, after it 0xeeeeeeee")
    m = re.search(r"initWithCStringNoCopy:length:freeWhenDone: -> (.+)", out)
    check("the C-string form of 2.0 lends the guest's bytes too",
          m.group(1) if m else None, "dig it")
    # FBAudienceNetwork builds an NSMutableString from bytes and edits it.
    check("a mutable string made from guest bytes can be edited",
          field(out, r"a mutable string from guest bytes: ([^\n]+)", str), "a-b-c, editable")
    check("the guest's buffer is left alone",
          "the guest's buffer is intact" in out, True)

    # ---- an NSInvocation the guest fills in itself
    #
    # -[NSInvocation setArgument:atIndex:] takes a bare `void *` and moves
    # sizeof(the argument's own type) bytes through it, and which type that is
    # comes from the invocation's signature, not from the send's. A guest word
    # is four and an id is eight, so Foundation read four bytes of guest memory
    # the guest never reserved -- and the word itself was a guest address
    # nothing had translated. A guest that puts one into an invocation and
    # hands it to +[NSTimer scheduledTimerWithTimeInterval:invocation:repeats:]
    # has -retainArguments send objc_retain to it. `fault at 0x40002400,
    # outside the guest`, in objc_retain, above this bridge's boundary: the
    # launcher goes with the app.
    #
    # Three claims, and the last is the one that used to end the process.
    m = re.search(r"invocation arg2 in (\w+) out (\w+) \((\w[\w ]*)\), "
                  r"arg3 in 0x40002400 out (\w+)", out)
    check("an object argument survives the round trip as itself",
          m and m.group(3), "same handle")
    # And the word that cannot be an object comes back as itself, for the
    # method it is meant for: see check_an_invocation_carries_a_word. It is refused
    # as the invocation's arguments are retained, below -- a retain cannot be
    # caught or taken back.
    check("...and so does a word that cannot be an object",
          m and m.group(4), "0x40002400")
    check("...and said so by name",
          "0x40002400, which cannot be an object" in out, True)
    # The call that did the killing, made for real against the invocation the
    # probe just filled in. "survived" is printed after it returns.
    check("retainArguments does not end the process",
          "retainArguments: survived" in out, True)
    # The return value is the same door with the return type deciding the
    # width. A guest read a request back with -getReturnValue: into a
    # four-byte local and got the low half of a host pointer.
    m = re.search(r"invocation return in (\w+) out (\w+) \((\w[\w ]*)\), "
                  r"the word after it (\w+)", out)
    check("an object return value survives the round trip as itself",
          m and m.group(3), "same handle")
    check("...written as one guest word, not eight bytes",
          m and m.group(4), "0xdeadbeef")

    # ---- an object written back through `NSDate **` on the invocation path
    #
    # A signature with a `d` in it goes through NSInvocation, and the `^d`
    # beside the `^@` in rangeOfUnit:startDate:interval:forDate: sends it
    # there. That path handed the callee the guest's own four-byte slot, so
    # the NSDate -- a tagged pointer -- arrived as its low half, a word that is
    # no object. Passed on to components:fromDate:toDate:options:, it ended
    # the host in objc_retain.
    m = re.search(r"rangeOfUnit:startDate:interval:forDate: answered (\d+) "
                  r"and wrote (.+)", out)
    check("an NSDate ** out parameter on the invocation path is an object",
          m and (m.group(1), m.group(2)), ("1", "__NSTaggedDate"))


@tier("local")
def check_a_pointer_to_a_real_double_is_the_guests_eight_bytes() -> None:
    """A `double *` argument is the guest's own eight bytes; a `CGFloat *`
    still gets a float.

    `^d` in an encoding is a CGFloat * as often as a double *, and every one
    was read as the first: the callee's double went through a cell of this
    side's width and came back narrowed to a float's four bytes, written into
    the low word of the guest's eight with the high word left as it was. A
    tempo of 150 that -[NSScanner scanDouble:] read came back as 5.56e-315,
    and -[NSCalendar rangeOfUnit:startDate:interval:forDate:]'s NSTimeInterval
    * the same way. Which selectors' pointers are a real double's, and which
    argument, is read out of the SDK headers into the generated table.

    **m32run --nocopy** hands each out parameter eight bytes of 0xA5 and a word
    of it after them: scanDouble: of "150.5" through NSInvocation (any send
    with a `d` in it) and as a super send (the libffi path), rangeOfUnit: for a
    day in January, and four floats to a method made under UIColor's
    -getRed:green:blue:alpha:, which writes four CGFloats. And scanDouble: on
    both paths into a double whose last four bytes are past the end of what is
    mapped, which goes over as nil: the cell the guest's address no longer
    goes through was where such a pointer became nil.
    """
    print("\na pointer to a real double is the guest's eight bytes")
    hdr = read_source("core/include/ios32/double_selectors.h")
    at = hdr.find("kSelectorsTakingRealDoublePointers[] = {")
    table = hdr[at:hdr.index("};", at)] if at >= 0 else ""
    check("the generated table has scanDouble: and rangeOfUnit:startDate:interval:forDate:, "
          "with the argument that is the double's",
          ('    {"scanDouble:", 0x1},\n' in table,
           '    {"rangeOfUnit:startDate:interval:forDate:", 0x4},\n' in table), (True, True))
    check("...and not getRed:green:blue:alpha:, whose four are CGFloats",
          (bool(table), '"getRed:green:blue:alpha:"' in table), (True, False))
    if not PRIMARY_IMAGE.exists():
        print("  (no image; skipped)")
        return
    r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", "--nocopy"],
                       capture_output=True, text=True, timeout=600)
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout + r.stderr)

    def wrote(what: str) -> str | None:
        m = re.search(rf"^  {re.escape(what)} answered (\d+) and wrote ([0-9a-f ]+)$", out, re.M)
        return m and f"{m.group(1)}: {m.group(2)}"

    # 150.5 is 0x4062d000_00000000; narrowed, 0x43168000 beside a5a5a5a5.
    check("scanDouble: through NSInvocation writes all eight bytes of 150.5, and no more",
          wrote("scanDouble: of 150.5"), "1: 00000000 4062d000 a5a5a5a5")
    check("...and so does the libffi path, as a super send",
          wrote("scanDouble: of 150.5 sent to super"), "1: 00000000 4062d000 a5a5a5a5")
    # A double with only four of its bytes mapped goes over as nil on both
    # paths, which the scanner answers YES to without writing; written through
    # from this side, it ended the host and these lines were never said.
    edge = r"scanDouble: into a double off the end of memory \(([a-z ]+)\)"
    check("a double with four bytes mapped is nil, through NSInvocation and as a super send",
          [m and m.groups() for m in (
              re.search(rf"^  {edge} answered (\d+) and left ([0-9a-f]+)$", out, re.M),
              re.search(rf"^  {edge} sent to super answered (\d+) and left ([0-9a-f]+)$",
                        out, re.M))],
          [("four bytes mapped", "1", "a5a5a5a5")] * 2)
    # 86400 is 0x40f51800_00000000; narrowed, 0x47a8c000.
    check("rangeOfUnit:startDate:interval:forDate: gives a day as 86400.0 in eight bytes",
          wrote("rangeOfUnit:startDate:interval:forDate: of a day"),
          "1: 00000000 40f51800 a5a5a5a5")
    check("getRed:green:blue:alpha: still writes four four-byte floats",
          wrote("getRed:green:blue:alpha:"),
          "1: 3e800000 3f000000 3f400000 3f800000 a5a5a5a5")


@tier("anywhere")
def check_a_performed_method_finds_what_the_device_left_in_its_registers() -> None:
    """A guest method reached by -performSelector: gets the device's leftovers.

    -[NSObject performSelector:withObject:] moves its arguments down a register
    and branches to objc_msgSend: the callee's r3 still holds the object. A game
    calls a method of two arguments that way and reads the second from r3; with
    a zero there its bubble was nil and it died half a second after a tap.
    """
    print("\na performed method finds what the device left in its registers")
    src = read_source("core/src/bridge/objc_bridge.mm")
    arm = src[src.index("std::vector<uint32_t> core_args{cpu.r[0], cpu.r[2]};"):]
    arm = arm[:arm.index("uint64_t out = 0;")]
    check("after -performSelector:, r2 still holds the selector and r3 is the caller's",
          "if (extra == 0) {\n                core_args.push_back(cpu.r[2]);\n"
          "                core_args.push_back(cpu.r[3]);" in arm, True)
    check("...and after -performSelector:withObject:, r3 still holds the object",
          "if (extra == 1) core_args.push_back(cpu.r[3]);" in arm, True)


@tier("anywhere")
def check_every_request_form_is_said() -> None:
    """The network line names the request for every form a guest uses.

    A game died on a reply from a server that answers differently today, and
    no line named what it had asked for: its network layer used
    -initWithRequest:delegate:startImmediately:, which the log did not cover.
    """
    print("\nevery form of a request is said")
    src = read_source("core/src/bridge/objc_bridge.mm")
    net = src[src.index("// What the guest asked the network for, and what came back"):]
    net = net[:net.index("} else if (strcmp(sel_name, \"statusCode\") == 0")]
    forms = ("connectionWithRequest:delegate:", "initWithRequest:delegate:",
             "initWithRequest:delegate:startImmediately:",
             "sendAsynchronousRequest:queue:completionHandler:",
             "sendSynchronousRequest:returningResponse:error:")
    check("each form a guest sends a request by is said with its URL",
          [f for f in forms if f'strcmp(sel_name, "{f}") == 0' not in net], [])


@tier("local")
def check_a_send_to_a_freed_instance_reads_no_argument() -> None:
    """A send to a freed instance is answered zero, and its arguments are not read.

    A freed guest instance's isa is the corpse class, which says of any
    selector that it takes four objects. A guest that still held one sent it a
    getter of no arguments, the send marshalled four words the caller never
    wrote, and one was an audio queue's opaque token: objectFor answered with
    what the token stands for, messageable() vouched for a host address
    unread, and the launcher ended in object_getClass.

    Two things are pinned. The send is answered before anything is marshalled,
    with zero, for what the corpse has no method of its own for. And the
    pointer behind an opaque token is an object only if it reads as one: it is
    nil where an object is wanted, while a Protocol -- minted the same way --
    is still the object it is. With either disabled the probe ends in SIGSEGV.
    """
    print("\na send to a freed instance reads no argument")
    if not PRIMARY_IMAGE.exists():
        check("the probe's image is built", False, True)
        return
    r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", "--nocopy"],
                       capture_output=True, text=True, errors="replace")
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout + r.stderr)
    check("the probe runs to the end rather than faulting", r.returncode, 0)
    check("an unknown selector sent to a freed instance answers zero",
          field(out, r"sent to a freed instance, over stray words: ([^\n]+)", str), "zero")
    check("...and says so, naming the selector and not an argument",
          "an instance already freed (Ios32Corpse); answered zero with its "
          "arguments unread" in out
          and "in or around Ios32Corpse" not in out, True)
    check("...while what the corpse implements is answered as before",
          field(out, r"-retain of it: ([^\n]+)", str), "itself")
    check("...and a struct return hands back the caller's buffer",
          field(out, r"\.\.\.and as a struct return: ([^\n]+)", str),
          "the caller's buffer")
    check("an opaque token that is no object is nil where an object goes",
          (field(out, r"-isEqual: given an opaque token: ([^\n]+)", str),
           field(out, r"-containsObject: given one: ([^\n]+)", str)),
          ("no", "no"))
    check("...and a token for a Protocol is still the protocol",
          field(out, r"given a protocol's token it was given before: ([^\n]+)", str), "yes")
    src = read_source("core/src/bridge/objc_bridge.mm")
    k = src.index("bool ObjCBridge::messageable(const void* obj) const {")
    body = src[k:src.index("\n}\n", k)]
    check("messageable() refuses the one host address it can name unread",
          "return !opaqueThatIsNoObject(obj);" in body, True)
    k = src.index("bool ObjCBridge::opaqueThatIsNoObject(const void* obj) const {")
    body = src[k:src.index("\n}\n", k)]
    check("...asking a bitmap first, and the careful read only of a minted pointer",
          (body.index("opaque_plain_bits_") < body.index("opaque_plain_.count(obj)")
           < body.index("return !isNativeObject(obj);")), True)


@tier("anywhere")
def check_a_nested_main_turn_is_named() -> None:
    """The launcher's SwiftUI flushes from a run-loop observer, so a nested turn
    on the main thread runs it again.

    Crash reports put NSRunLoop.flushObservers under __CFRunLoopDoObservers:
    SwiftUI's whole update -- layout, display list, the text metrics cache --
    runs from an observer. A guest that turns the main run loop from inside a
    callback runs that observer again, inside whatever was already running. An
    app that calls -[NSRunLoop runUntilDate:] on the main thread after
    -[NSURLConnection connectionWithRequest:delegate:] does exactly that.

    Only the four selectors that really turn one are named.
    sendBlocksOutsideTheGuest answers yes for a perform, a post and a lock as
    well -- they lend the turn for other reasons and turn nothing.
    """
    print("\na nested turn of the main run loop is named")
    src = read_source("core/src/bridge/objc_bridge.mm")
    # A thread of the guest's that runs the *main* run loop to drive a
    # connection it scheduled there -- Flurry's synchronous send -- runs its
    # own loop with the connection on it too: today's iOS runs nothing when
    # one thread runs another's loop, measured at eight million empty returns
    # a second, while the main thread waits on the lock that loop sits
    # inside.
    arm = src[src.index("// A connection a thread of the guest's puts on the main run loop"):]
    arm = arm[:arm.index("// A send that runs a run loop on the main thread")]
    check("a connection put on the main loop by another thread goes on its own too",
          ('!strcmp(sel_name, "scheduleInRunLoop:forMode:")' in arm,
           "(id)reinterpret_cast<void*>(storage[2]) == [NSRunLoop mainRunLoop]" in arm,
           "scheduleInRunLoop:[NSRunLoop currentRunLoop]" in arm), (True, True, True))
    check("...and that thread's run of the main loop is a bounded run of its own",
          ("receiver == [NSRunLoop mainRunLoop]" in arm,
           "storage[0] = reinterpret_cast<uint64_t>(here);" in arm,
           "[NSDate dateWithTimeIntervalSinceNow:0.25]" in arm), (True, True, True))
    body = src[src.index("void ObjCBridge::noteNestedMainTurn"):][:600]
    check("it is only said on the main thread",
          "if (![NSThread isMainThread]) return;" in body, True)
    at = src.index("Only the four that really turn one")
    body = src[at:at + 700]
    check("...and only for the selectors that turn one",
          '!strcmp(sel_name, "runUntilDate:")' in body
          and '!strcmp(sel_name, "acceptInputForMode:beforeDate:")' in body,
          True)
    check("the CFRunLoop arms say it too",
          'noteNestedMainTurn("CFRunLoopRunInMode"' in src
          and 'noteNestedMainTurn("CFRunLoopRun"' in src, True)
    # And lend the turn off the main thread, as the NSRunLoop sends do. A
    # guest thread that is pool / CFRunLoopRunInMode / drain for as long
    # as it lives holds the turn the main context needs for its first
    # screen.
    arms = [src[src.index(f'noteNestedMainTurn("{n}"'):][:1400]
            for n in ("CFRunLoopRunInMode", "CFRunLoopRun")]
    check("...and a guest thread's CFRunLoop turn lends the guest's turn",
          [("NSThread.isMainThread ? LentTurn{} : lendGuestTurn()" in a
            and "regainGuestTurn(lent);" in a) for a in arms],
          [True, True])
    # The boot itself runs from a timer, not from a main-queue block:
    # libdispatch does not drain the main queue again from inside one of its own
    # blocks, so a guest that turned the run loop inside its launch -- an SDK
    # waiting on a UIWebView -- turned one that could never deliver WebKit's
    # main-queue work, the crawl's walk, or the stall watch's heartbeat.
    launcher = read_source("ios32/LauncherModel.swift")
    shown = launcher.index("LaunchIndicatorWindow.show(title: app.title, for: app,")
    body = launcher[shown:shown + 2200]
    check("the boot is started by a common-mode timer rather than the main queue",
          ("RunLoop.main.add(start, forMode: .common)" in body,
           "DispatchQueue.main.async { self.boot(app, then: then) }" in body),
          (True, False))
    # IOS32_NONESTEDTURN answers the two void ones without turning anything.
    # An experiment, and the answer it gave is that the guest needs the turn:
    # it stops while it is still starting and calls runUntilDate:
    # eight million times in a minute, because what it is waiting for is
    # delivered by the loop it is no longer turning.
    body = src[at:at + 2200]
    check("the experiment switch is only the two void ones, main thread only",
          'getenv("IOS32_NONESTEDTURN")' in body
          and "no_turn && [NSThread isMainThread]" in body
          and '(!strcmp(sel_name, "run") || !strcmp(sel_name, "runUntilDate:"))'
          in body, True)


@tier("local")
def check_a_turn_inside_the_launch_takes_the_card_down() -> None:
    """A guest that never returns from its launch is not left under the card.

    The launcher's launch card -- a window at the alert level, with a dimmed
    backdrop -- came down when Ios32Runtime.launch returned. An engine of the
    iPhone OS 2 years runs its whole game loop inside
    -applicationDidFinishLaunching:, turning the main run loop itself once a
    frame, so for those the card stayed up for the session: the game ran
    dimmed behind a caption saying it was starting, and every touch a person
    made went to the card.

    The first nested turn of the main run loop during the launch is told to
    the host, once, and the card comes down there. The turn rather than a
    presented frame, because it is the only way a touch reaches a guest that
    has not returned -- and it is what a launch alert being waited on looks
    like too.

    **m32run --launchturn** counts the calls the hook gets; the launcher is
    Swift and built by Xcode, so its half is read.
    """
    print("\na turn inside the launch takes the card down")
    r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", "--launchturn"],
                       capture_output=True, text=True, timeout=120)
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
    at = out.find("a run loop turn inside the launch")
    said = dict(re.findall(r"^  (\S.{0,28}?)\s\s+(\S.*)$", out[at:], re.M)) if at >= 0 else {}
    # Before: there was no hook, and nothing was told at any of these.
    check("a turn with no launch open tells the host nothing, nor does opening one",
          (said.get("told with no launch open"), said.get("told as the launch opens")),
          ("0", "0"))
    check("the first turn inside the launch is told",
          said.get("told at the first turn"), "1")
    check("...and the turns after it are not told again",
          said.get("told after two more"), "1")
    check("...nor is a turn a thread of the guest's own takes",
          said.get("told by a worker's turn"), "1")
    check("a turn after the launch is over is told to nobody",
          said.get("told once the launch is over"), "1")
    check("the next launch is told of its own first turn, once",
          said.get("told in a second launch"), "2")
    src = read_source("core/src/bridge/objc_bridge.mm")
    body = src[src.index("void ObjCBridge::noteNestedMainTurn"):]
    body = body[:body.index("\n}\n")]
    # Marked as told before the hook runs, and ahead of the count that thins
    # the log lines out -- which returns early for most turns after the
    # eighth.
    check("the host is told before the log line's count, and marked before it is called",
          body.index("if (![NSThread isMainThread]) return;")
          < body.index("launch_turn_told_ = true;")
          < body.index("if (g_runs_in_launch_hook) g_runs_in_launch_hook();")
          < body.index("static uint64_t taken = 0;"), True)
    # Open for the run of the entry point and nothing else.
    host = read_source("core/host/guest_runtime.mm")
    opened = host.index("s->bridge->watchLaunchForTurns(true);")
    run = host.index("StopReason r = runGuest(s->image->entry(),")
    closed = host.index("s->bridge->watchLaunchForTurns(false);")
    check("the launch is open for the run of the entry point, after the initialisers",
          host.index("s->bridge->setInitialisersRunning(false);") < opened < run < closed
          and "runGuest(" not in host[opened:run], True)
    check("the runtime hands the hook to the launcher's block",
          ("setGuestRunsInLaunchHook(onGuestRunsInLaunch);" in host,
           "if (g_runs_in_launch_handler) g_runs_in_launch_handler();" in host,
           "+ (void)setRunsInLaunchHandler:(nullable void (^)(void))handler;"
           in read_source("core/host/guest_runtime.h")),
          (True, True, True))
    # The Swift side: the handler hides the card, on the main thread it was
    # called on, and is left before the launch it is for.
    launcher = read_source("ios32/LauncherModel.swift")
    at = launcher.index("Ios32Runtime.setRunsInLaunchHandler {")
    handler = launcher[at:at + 200]
    # First, and whatever the settle after it finds: see
    # check_a_launch_that_turns_the_loop_is_settled_there for the rest.
    check("the launcher's handler hides the card, on the main thread",
          re.sub(r"\s+", " ", handler).startswith(
              "Ios32Runtime.setRunsInLaunchHandler { [weak self] in MainActor.assumeIsolated { "
              "LaunchIndicatorWindow.hide() guard let self,"), True)
    check("...and is left before the launch begins",
          at < launcher.index("let ok = Ios32Runtime.launch(app,"), True)
    chrome = read_source("ios32/GuestChrome.swift")
    card = chrome[chrome.index("enum LaunchIndicatorWindow {"):]
    check("the card belongs to the main actor",
          "@MainActor\nenum LaunchIndicatorWindow {" in chrome, True)
    hide = card[card.index("    static func hide() {"):][:120]
    # The return of a launch that did come back hides it again, and finds no
    # window: forgotten first, so the second call does nothing.
    check("a second hide finds no window and does nothing",
          re.sub(r"\s+", " ", hide).startswith(
              " static func hide() { guard let w = window else { return } window = nil"),
          True)
    after = launcher[launcher.index("let ok = Ios32Runtime.launch(app,"):]
    after = after[:after.index("guard ok else {")]
    check("the return still hides it, for the launch that comes back",
          "starting = false" in after and "LaunchIndicatorWindow.hide()" in after, True)


@tier("anywhere")
def check_a_struct_return_is_checked_for_fit() -> None:
    """A struct return larger than the registers is written by the callee.

    libffi passes ret_buf as the hidden return pointer, and the callee writes as
    many bytes as *its own* declaration says -- not as many as the cif this side
    built. So a return type this side gets too small does not fail: it writes
    past the buffer into whatever the allocator put next, and the crash arrives
    later, in a framework's own object, with nothing to name a suspect. Host
    crashes have had that shape -- an isa that fails pointer authentication,
    in SwiftUI's text cache and in a UIKit block's destroy helper.

    The buffer already carried eight spare bytes. They are a canary now: the
    overflow is contiguous from the start of the struct, so anything that runs
    past rtype->size at all lands on them, and the send that did it is named.
    """
    print("\na struct return is checked against the size this side declared")
    src = read_source("core/src/bridge/objc_bridge.mm")
    at = src.index("The eight spare bytes are a canary")
    body = src[at:at + 2200]
    check("the canary is written and read back",
          "kReturnCanary" in body and "auto returnFitted = [&]" in body, True)
    check("...and the send is named when it does not fit",
          "wrote past the %u bytes this side said its " in body, True)
    check("every ffi_call in the send path checks it",
          src.count("returnFitted();") == 3, True)


@tier("anywhere")
def check_an_unwritable_out_parameter_is_nil() -> None:
    """An out parameter the guest cannot write is handed over as nil.

    A guest's log writer may give -writeToFile:atomically:encoding:error: an
    `error:` of 0xffff0100, which is not mapped. The bridge read what it
    pointed at to widen it for the host, and the read took the launcher down.
    """
    print("\nan unwritable out parameter is nil")
    src = read_source("core/src/bridge/objc_bridge.mm")
    asks = src[src.index("bool outSlotUnusable("):]
    asks = asks[:asks.index("\n}\n")]
    at = src.index("uint32_t cell = t.pointee && g ? wideArgSlot(i) : 0;")
    check("an unmapped or read-only out parameter goes over as nil",
          ("(m.regionEnd(g) < static_cast<uint64_t>(g) + 4 || !m.isWritable(g))" in asks,
           "if (outSlotUnusable(memory_, t, g)) g = 0;" in src[at - 900:at],
           "} else if (outSlotUnusable(memory_, t, g) || realDoublePointeeUnmapped(memory_, t, g)) {" in src),
          (True, True, True))


@tier("mac")
def check_a_slot_the_callee_left_alone_is_left() -> None:
    """A callee that writes nothing through an `error:` leaves the guest's word as it was.

    An iPhone 5's calls leave the slot alone when they succeed, but for a few
    that write nil (devprobe's fw.out). The bridge copied its own cell back
    whatever had happened to it, and a word that named no object went back as
    nil. A game passes the value of an error variable it never set for its
    address; the word there was the count of references an object of its own
    kept, and a file saved without fault wrote nil over it.

    A guest's own method, called by one of the host's that was given the cell,
    read the low half of a host pointer there and wrote four bytes of its
    eight: it is given the slot of the guest that made the call.

    m32run --outslots finds each slot holding nil, a word that names nothing
    and an object."""
    print("\na slot the callee left alone is left")
    with tempfile.TemporaryDirectory() as tmp:
        image = asm_image(Path(tmp), """
    .globl _more
_more:
    ldr r12, [r3]
    add r12, r12, #1
    str r12, [r3]
    mov r0, #1
    bx lr
""")
        r = subprocess.run([str(M32RUN), str(image), "--classes", "0", "--outslots"], capture_output=True, text=True,
                           timeout=300)
    said = dict(re.findall(r"^  (\S.*?): (.*)$", r.stdout[r.stdout.index("a slot the callee may answer through"):], re.M))
    left, nil, thing, error = ("left; left; left;", "left; nil; nil;", "the object; the object; the object;",
                               "an error; an error; an error;")
    check("a method that writes nothing, nil and an object",
          (r.returncode, said.get("leaves:out:"), said.get("nils:out:"), said.get("answers:out:")),
          (0, left, nil, thing))
    check("...and through NSInvocation",
          (said.get("leavesD:out:"), said.get("nilsD:out:"), said.get("answersD:out:")), (left, nil, thing))
    check("a number, written and not", (said.get("counts:out:"), said.get("countsNot:out:")), ("0x7; 0x7; 0x7;", left))
    check("a slot that is read-only or not mapped, on both paths", said.get("a slot that cannot be written"),
          "answered answered answered answered")
    check("a guest's method behind a host's is given the slot itself",
          (said.get("more:out:"), said.get("moreD:out:")), ("one more; one more; one more;",) * 2)
    check("...and so is an invocation's reader", said.get("an invocation's argument"),
          "the guest's own slot, and after the call the address it is")
    check("a C function that succeeds and one that fails",
          (said.get("CFURLResourceIsReachable, there"), said.get("CFURLResourceIsReachable, not there")), (left, error))
    check("...and one written by hand",
          (said.get("CFPropertyListCreateWithData, whole"), said.get("CFPropertyListCreateWithData, cut short")),
          (left, error))
    check("a file: URL that cannot be read fails as the loading system says it", said.get("a file that is not there"),
          "NSURLErrorDomain -1100, the response nil")
    check("a data detector that is made writes nil", said.get("a data detector"), "made, nil")


@tier("mac")
def check_an_invocation_carries_a_word():
    """An argument an invocation's signature says is an object can be a pointer
    into the guest's own memory or a number: the method casts it back, and
    cocos2d's CallFuncND sends one so. It was made nil, because -retainArguments
    of a word that is no object ends the launcher, and a game's method read
    through the nil.

    m32run --invocation-words gives an invocation four such words, reads each
    back, sends it to a guest's method that answers the word it was given,
    with an object in between, and retains the arguments; and sends it to a
    method that is not the guest's, and hands one to a timer."""
    print("\nan invocation carries a word that is no object")
    with tempfile.TemporaryDirectory() as tmp:
        image = asm_image(Path(tmp), """
    .globl _second
_second:
    mov r0, r3
    bx lr
""")
        r = subprocess.run([str(M32RUN), str(image), "--classes", "0", "--invocation-words"], capture_output=True,
                           text=True, timeout=300)
    check("the probe ran", r.returncode, 0)
    said = dict(re.findall(r"^  (\S.*?): (.*)$",
                           r.stdout[r.stdout.index("an invocation given a word that is no object"):], re.M))
    for what in ("an address in the guest's memory", "a small number", "a number", "an address nothing is at"):
        check(f"{what}: read back, sent, sent as an object, sent to another target; nil once retained, and after",
              said.get(what), "the word the word the object the word nil nil, a framework's method nil")
    check("a timer finds nil, and so does the method it is for", said.get("handed to a timer"), "nil nil")
    check("the guest is told it is an NSInvocation", said.get("its class"), "NSInvocation")


@tier("mac")
def check_a_view_taken_down_goes_at_its_release():
    """UIKit retains and autoreleases a view -removeFromSuperview takes out, so
    one the guest releases next lived to the pool. A game built against 4.2
    keeps its loading view in a variable that view's -dealloc sets to nil: it
    was set after the next one had been stored there, and the second was never
    taken down. A guest of before iOS 5 has its view go at its own -release.

    m32run --takendown sends the three messages to a class that does as UIKit
    does, to one whose superview held its only count and to one that raises on
    the way, for a guest of each SDK."""
    print("\na view taken out of its superview goes at its release")
    with tempfile.TemporaryDirectory() as tmp:
        image = asm_image(Path(tmp), "    .globl _nothing\n_nothing:\n    bx lr\n")
        said = {}
        for off in (False, True):
            env = {k: v for k, v in os.environ.items() if k != "IOS32_TAKEN_DOWN_AT_ONCE"}
            if off: env["IOS32_TAKEN_DOWN_AT_ONCE"] = "0"
            r = subprocess.run([str(M32RUN), str(image), "--classes", "0", "--takendown"], capture_output=True,
                               text=True, timeout=300, env=env)
            said[off] = dict(re.findall(r"^  built against (\S+): (.*)$", r.stdout, re.M))
            check("the probe ran" + (" with the switch off" if off else ""), r.returncode, 0)
    release, pool = "gone at the release;", "gone at the pool;"
    for sdk in ("0.0", "4.2", "4.3"):
        check(f"built against {sdk}: at the release, unless its superview alone held it",
              said[False].get(sdk), f"{release} {pool} {release}")
    for sdk in ("5.0", "9.0"):
        check(f"built against {sdk}: at the pool", said[False].get(sdk), f"{pool} {pool} {pool}")
    check("IOS32_TAKEN_DOWN_AT_ONCE=0: at the pool for all of them", set(said[True].values()),
          {f"{pool} {pool} {pool}"})
    # And the send itself is made while it stands.
    src = read_source(ROOT / "core/src/bridge/objc_bridge/msgsend_body_9.mm")
    check("the send is made inside it", src.index("const GuestTakesViewDown taking(receiver, sel_name);") <
          src.index("ffi_call(&cif, FFI_FN(imp), ret_buf.data(), values.data());"), True)


@tier("anywhere")
def check_a_refcount_send_is_answered_not_refused() -> None:
    """Refusing retain/release/dealloc fails the caller, which is a teardown.

    A send this side cannot vouch for is refused, and refusing fails the whole
    *call*: a guest -dealloc that releases something half way down ends there,
    so everything the rest of it would have undone stays done. A guest may
    have one of those -- a stand-in for a class this side never registered --
    and seconds after it, a fault in objc_retain inside FramePacing on a
    pointer nothing had unregistered.

    So the four memory-management selectors are answered the way the era's
    runtime would have: retain and autorelease give back the receiver, release
    and dealloc give back nothing, and the object is left whole. A leak is a
    much smaller wrong answer than a teardown that stops in the middle.
    """
    print("\na refcount send is answered rather than refused")
    src = read_source("core/src/bridge/objc_bridge.mm")
    at = src.index("has no class this side can vouch ")
    body = src[at - 3000:at + 2000]
    check("retain and autorelease give back the receiver",
          'gives_back_self =' in body and '"retain"' in body
          and '"autorelease"' in body, True)
    check("release and dealloc give back nothing",
          'gives_back_nothing =' in body and '"release"' in body
          and '"dealloc"' in body, True)
    check("...and the send is handled, not failed",
          "returnToGuest(interpreter, gives_back_self ? recv_handle : 0u)" in body, True)


@tier("anywhere")
def check_a_guest_dealloc_of_a_host_object_is_a_release() -> None:
    """A -dealloc the guest sends a framework's object lets its reference go.

    A guest may send -dealloc to the plist dictionaries it reads. On the phone
    of its day -[NSDictionary initWithContentsOfFile:] answered an object
    nobody else held, so the mistake cost nothing; here that initialiser leaves
    a reference in the autorelease pool (measured: rc 2 straight out of init)
    and the handle table holds two more, and the pool's release reached the
    freed dictionary when the perform the guest's loop runs in finally popped
    -- NSZombie named it -[__NSDictionaryI release], and IOS32_DICTWATCH caught
    the -dealloc at rc 4 from msgSendBody's ffi call. The guest's own instances
    are left to guestDealloc.
    """
    print("\na guest dealloc of a host object is a release")
    src = read_source("core/src/bridge/objc_bridge.mm")
    i = src.index('if (sel_name[0] == \'d\' && strcmp(sel_name, "dealloc") == 0 &&')
    arm = src[i:i + 1500]
    check("a framework object's -dealloc is the guest's reference released, once",
          ("!isGuestInstance(receiver)" in arm,
           "const bool owned = guestMayRelease(receiver);" in arm,
           "if (owned) [receiver release];" in arm,
           "returnToGuest(interpreter, 0);" in arm),
          (True, True, True, True))
    # Inside the ledger's own block, so that only a word the guest was handed
    # -- a handle, a shell -- is ever counted this way.
    ledger = src.rindex("ledgered(recv_handle) && ", 0, i)
    check("...and only for a word the ledger counts",
          src.index("if (strcmp(sel_name, \"retain\") == 0) {", i) > i and i - ledger < 4000,
          True)


@tier("anywhere")
def check_a_hopped_answer_outlives_the_main_queue() -> None:
    """An object a send made on the main thread answers is kept for the sender.

    A worker's UI send is made on the main queue, and what it answers there was
    autoreleased into that queue's pool -- which drains the moment the block is
    done, before the worker has read the word. A guest that makes its buttons
    with +buttonWithType: on a loading thread then sends -retain to a freed
    button. Each of the three hops retains an object answer inside the block
    and autoreleases it on the thread that asked.
    """
    print("\na hopped answer outlives the main queue")
    src = read_source("core/src/bridge/objc_bridge.mm")
    check("every hop keeps an object answer past the main queue's pool",
          (src.count("const bool answers_object = ret.is_object;"),
           src.count("const bool answers_object = inv.methodSignature.methodReturnType[0] == '@';"),
           len(re.findall(r"^ +\[made autorelease\];$", src, re.M))),
          (2, 1, 3))


@tier("anywhere")
def check_a_crawl_is_silent() -> None:
    """A crawl keeps the guest's sound from the speaker, and only that.

    The person at the machine had to stop the launcher by hand in the middle
    of a regression because nothing quietened it: the session is Playback,
    and the simulator's volume does not reach a host process. IOS32_CRAWL
    mutes (IOS32_MUTE overrides either way) at the last step of every path
    to the speaker, after the counters the regressions are read from.
    """
    print("\na crawl is silent")
    mute = read_source("core/include/ios32/audio_mute.h")
    check("IOS32_MUTE decides, and a crawl is silent by default",
          ('if (const char* v = std::getenv("IOS32_MUTE")) return std::strcmp(v, "0") != 0;' in mute,
           'return std::getenv("IOS32_CRAWL") != nullptr;' in mute),
          (True, True))
    au = read_source("core/src/bridge/audio_bridge.mm")
    render = au[au.index("OSStatus queuedRender("):]
    render = render[:render.index("\n}\n")]
    check("...the render callback zeroes what it hands CoreAudio, after counting it",
          (render.count("silenceIfMuted(data, flags);"),
           render.index("queue.consumed += got;") < render.rindex("silenceIfMuted(data, flags);")),
          (2, True))
    check("...an AudioQueue is turned down, and the guest's own volume held there",
          ("if (guestAudioMuted()) AudioQueueSetParameter(q->host, kAudioQueueParam_Volume, 0.0f);" in au,
           "if (id == kAudioQueueParam_Volume && guestAudioMuted()) v = 0.0f;" in au),
          (True, True))
    check("...and a system sound is not played, its completion still run",
          ("if (guestAudioMuted()) return true;" in au,
           "if (playAsTaptic(sound) || guestAudioMuted()) done();" in au),
          (True, True))
    al = read_source("core/src/bridge/al_bridge.mm")
    eng = read_source("core/src/al_engine.mm")
    # The engine's mixer is turned down where its engine is made, wherever the
    # listener's gain reaches it and as a context is made current -- the gain
    # is each context's -- all three through mixerVolume(), as the mixer's
    # master gain.
    check("...OpenAL's listener gain is zero on both backends",
          ("if (p == AL_GAIN && ios32::guestAudioMuted()) v = 0.0f;" in al,
           "if (made && tok && ios32::guestAudioMuted()) AL_Listenerf(AL_GAIN, 0.0f);" in al,
           "float mixerVolume() {\n    if (ios32::guestAudioMuted()) return 0.0f;" in eng,
           "void tellVolume() { ios32_almix_master(mix(), mixerVolume()); }" in eng,
           eng.count("tellVolume();"), eng.count("ios32_almix_master(")),
          (True, True, True, True, 3, 1))
    src = read_source("core/src/bridge/objc_bridge.mm")
    check("...and films, AVAudioPlayer and AVPlayer are muted, whatever the guest sets",
          ("if (ios32::guestAudioMuted()) _player.muted = YES;" in src,
           "cpu.r[2] = sel_name[3] == 'M' ? 1u : 0u;" in src,
           "((void (*)(id, SEL, BOOL))objc_msgSend)((id)receiver, @selector(setMuted:), YES);" in src),
          (True, True, True))
    # A zero the framework would ignore (see the listener-gain probe in
    # check_survey_gaps): the mute's own zero goes through AL_Listenerf.
    check("...the zero reaches the framework as a gain it does not refuse",
          ("alListenerf(p, p == AL_GAIN && v == 0.0f ? kSilentListenerGain : v);" in al,
           "constexpr ALfloat kSilentListenerGain = 1e-7f;" in al),
          (True, True))
    # A player started by -playAtTime:, -setRate: or -playImmediatelyAtRate:
    # was neither muted nor remembered for shutdown; and the class is asked
    # only once the selector matches, since every send passes this way.
    start = src[src.index("const bool rate_start = "):]
    start = start[:start.index("++player_starts_;")]
    check("...and every spelling of a player's start is one, the class asked only then",
          ('strcmp(sel_name, "playAtTime:") == 0' in start,
           'strcmp(sel_name, "setRate:") == 0 && (cpu.r[2] & 0x7fffffffu) != 0' in start,
           'strcmp(sel_name, "playImmediatelyAtRate:") == 0' in start,
           "any_start && classDescendsFrom(nativeClassOf(receiver), objc_getClass(\"AVPlayer\"))" in start,
           "if (is_av_player || is_av_audio_player) {" in start),
          (True, True, True, True, True))


@tier("anywhere")
def check_four_refusals_of_todays_uikit_are_absorbed() -> None:
    """KVC on the placeholder label, NaN geometry, a scroll view's own
    recognizer's delegate and an unknown bar button style each raise in today's
    UIKit and were taken by the guest's. Five apps each stopped on one.
    """
    print("\nfour refusals of today's UIKit are absorbed")
    src = read_source("core/src/bridge/objc_bridge.mm")
    i = src.index("// Four things UIKit of today refuses by raising")
    arm = src[i:src.index("// A navigation controller pushed onto, or made the root of, another.")]
    later = src[src.index("// -initWithFrame: sent to a button +buttonWithType: already made,"):]
    later = later[:later.index("// A navigation controller pushed onto, or made the root of, another.")]
    # A view given to a second controller is let go of in the replaced
    # -[UIViewController setView:] alone (bind_classes.mm): the arm here sent
    # -_setViewDelegate:, which no runtime read (iOS 16.4, iOS 27.3, Mac
    # Catalyst 26.7) has. See
    # objc_standins.py's
    # check_a_view_for_a_second_controller_is_let_go_by_the_setter_alone.
    check("...and a made button's -initWithFrame:, with no arm for a view given to a second controller",
          ("if (!ios32AButtonWasMadeAlready(e)) @throw;" in later,
           "[(UIButton*)receiver setFrame:frame];" in later,
           "_setViewDelegate:" in later),
          (True, True, False))
    nil_arm = src[src.index("// Presenting nothing, which UIKit refuses"):]
    nil_arm = nil_arm[:nil_arm.index("// -initWithFrame: sent to a button")]
    check("...and presenting nil presents nothing",
          ("cpu.r[2] == 0 &&" in nil_arm, '"presentViewController:animated:completion:") == 0' in nil_arm),
          (True, True))
    check("each of the four has its arm",
          ('[path isEqualToString:@"_placeholderLabel.textColor"]' in arm,
           "field.attributedPlaceholder =" in arm,
           "std::isnan(f)" in arm,
           'strncmp(nativeClassName(receiver), "UIScrollView", 12) == 0' in arm,
           "cpu.r[3] = 0;  // UIBarButtonItemStylePlain" in arm),
          (True,) * 5)


@tier("anywhere")
def check_a_missing_class_is_sent_to_as_nil() -> None:
    """A send to a class this system lacks answers as a send to nil does.

    AOSNotifySession is a private class gone from today's system, and a guest
    may send it -respondsToSelector:; refused, the send ends its launch.
    """
    print("\na missing class is sent to as nil")
    src = read_source("core/src/bridge/objc_bridge.mm")
    i = src.index("if (Loader::isTrap(recv_handle)) {")
    arm = src[i:i + 900]
    check("an unresolved class trap returns zero and is handled",
          ("cpu.r[0] = 0;" in arm, "result.handled = true;" in arm,
           "is a send to nil" in arm),
          (True, True, True))


@tier("anywhere")
def check_a_stack_block_answers_copy() -> None:
    """-copy sent to a block literal on the stack is _Block_copy.

    NXOAuth2Connection (Everyplay's OAuth client) copies its handler blocks
    with -copy in -initWithRequest:...; refused as guest bytes, the send ends
    the -application:didFinishLaunchingWithOptions: it is made under.
    """
    print("\na stack block answers copy")
    src = read_source("core/src/bridge/objc_bridge.mm")
    i = src.index("if (!super && !stret && isGuestBlockLiteral(recv_handle)) {")
    arm = src[i:i + 2400]
    check("a literal's -copy is copied as objc_retainBlock copies it",
          ('if (!strcmp(sel_name, "copy") || !strcmp(sel_name, "copyWithZone:")) {' in arm,
           "blockCopyForGuest(recv_handle, &copy);" in arm,
           "returnToGuest(interpreter, copy);" in arm),
          (True, True, True))
    check("...after the global block and the counting sends are answered",
          arm.index("const bool keeps =") < arm.index("blockCopyForGuest(recv_handle, &copy);"),
          True)
    # And the message-form -copy says whether it handed back an earlier copy
    # and what the literal captured. A guest can be handed the same
    # copy back for each request, and only the captures can say whether
    # that is a stale hit or the same capture twice.
    i = src.index("const auto before = block_copies_.find(recv_handle);")
    said = src[i:i + 2400]
    check("...and the plain -copy line says reuse and captures",
          ("const uint32_t was = before != block_copies_.end() ? before->second.copy : 0;" in said,
           'copy == was ? " again" : ""' in said,
           "memory_.read<uint32_t>(recv_handle + off)" in said and "captures%s" in said,
           said.index("const auto before") < said.index("blockCopyForGuest(recv_handle, &copy)")),
          (True, True, True, True))


@tier("anywhere")
def check_a_nested_navigation_controller_is_held() -> None:
    """A navigation controller pushed onto another goes in inside a holder.

    UIKit of today raises "Pushing a navigation controller is not supported";
    iPhone OS 3 showed the inner stack. An app of that day may make one the
    root of another at launch.
    """
    print("\na nested navigation controller is held")
    src = read_source("core/src/bridge/objc_bridge.mm")
    i = src.index("// A navigation controller pushed onto, or made the root of, another.")
    arm = src[i:i + 2600]
    check("the inner one becomes the child of a plain controller, which is what is pushed",
          ('strcmp(sel_name, "initWithRootViewController:") == 0' in arm,
           '"pushViewController:animated:") == 0' in arm,
           "[holder addChildViewController:nav];" in arm,
           "cpu.r[2] = handleFor((void*)holder);" in arm),
          (True, True, True, True))


@tier("anywhere")
def check_a_managed_object_is_not_a_finished_sessions() -> None:
    """A guest method on an object Core Data made runs, with the handle as self.

    A fetched object is an instance of Core Data's own dynamic subclass of the
    entity class, made on the host. A guest method on one (a mogenerator
    `return [super objectID]`) was declined as the leftover of a finished
    session, and MagicalRecord was handed a nil object ID.
    """
    print("\na managed object is not a finished session's")
    src = read_source("core/src/bridge/objc_bridge.mm")
    i = src.index("// Nor a managed object, which Core Data makes itself")
    arm = src[i:i + 1500]
    check("the decline leaves out NSManagedObject's descendants",
          ("classDescendsFrom((const void*)cls, managed_object)" in arm,
           "belongs to a finished session" in arm),
          (True, True))


@tier("anywhere")
def check_a_compare_past_the_end_answers_as_cf_did() -> None:
    """A range past the receiver's end compares, as CFString did, instead of raising.

    CFStringCompareWithOptions checked the range only in a debug CF, and a
    tagged pointer string raises on it now. A guest that compares at a running
    offset raises through applicationDidFinishLaunching:, and its window is
    never made.
    """
    print("\na compare past the end answers as CF did")
    src = read_source("core/src/bridge/objc_bridge.mm")
    arm = src[src.index("// -compare:options:range: and -compare:options:range:locale: with a range"):]
    arm = arm[:arm.index("// +[AVAudioPlayer new] and -[AVAudioPlayer init]")]
    check("both spellings, for a host string only",
          ('strcmp(sel_name, "compare:options:range:") == 0' in arm,
           'strcmp(sel_name, "compare:options:range:locale:") == 0' in arm,
           "!isSynthesisedClass(string_class)" in arm),
          (True, True, True))
    check("...a tagged string's class asked of the runtime, which nativeClassOf cannot read",
          ("(reinterpret_cast<uintptr_t>(receiver) >> 63)" in arm,
           "? (const void*)object_getClass((id)receiver)" in arm,
           "classDescendsFrom(string_class, [NSString class])" in arm),
          (True, True, True))
    check("the range is the two stack words, and only one past the end is answered",
          ("memory_.read<uint32_t>(cpu.sp())" in arm,
           "memory_.read<uint32_t>(cpu.sp() + 4)" in arm,
           "if (host_string && loc + len > length && [other isKindOfClass:[NSString class]])" in arm),
          (True, True, True))
    check("the part past the end reads as NULs, no more than the argument can decide",
          ("stringWithCharacters:&nul length:1" in arm,
           "((NSString*)other).length + 1" in arm,
           "std::max(loc, length)" in arm),
          (True, True, True))
    gate = src[src.index("static bool msgSendSpecialName(const char* n) {"):]
    gate = gate[:gate.index("for (const char* s : kNames)")]
    check("...and the gate lets both through",
          ('"compare:options:range:",' in gate, '"compare:options:range:locale:",' in gate),
          (True, True))
    check("the locale is the third stack word, and the answer a signed guest word",
          ("objectFor(memory_.read<uint32_t>(cpu.sp() + 8))" in arm,
           "static_cast<uint32_t>(static_cast<int32_t>(answer))" in arm,
           "result.handled = true;" in arm),
          (True, True, True))


def _string_bytes(**env: str) -> dict[str, str]:
    """What `m32run --stringbytes` said, by label."""
    import os
    base = {k: v for k, v in os.environ.items() if k != "IOS32_STRING_BYTES_PAST_END"}
    r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--stringbytes", "--classes", "0"],
                       capture_output=True, text=True, timeout=300,
                       env={**base, "IOS32_TRACE": "0", **env})
    if r.returncode != 0:
        raise SystemExit(f"m32run --stringbytes failed:\n{r.stdout}\n{r.stderr}")
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
    out = out[out.index("a string's bytes over a range that runs past its end"):]
    return dict(re.findall(r"^  (\S.{0,32}?)\s\s+(\S.*)$", out, re.M))


@tier("local")
def check_a_strings_bytes_past_the_end_answer_as_cf_did() -> None:
    """A range past the receiver's end gives its bytes and NULs, as CFString did.

    A guest reads its system version and its model name with -getBytes:
    maxLength:usedLength:encoding:options:range:remainingRange: and one range
    for both, forty characters from the start, into a buffer it has zeroed.
    CFStringGetBytes tested the range only in a debug CF and the bytes came
    out with the string's own NUL after them; a tagged pointer string raises
    on it now. The guest raised from its frame timer at the top of its
    loading, every tick, and never drew a second frame.

    m32run --stringbytes sends the message as the guest does, to a tagged
    string, to one on the heap and to a string class of the guest's own.
    IOS32_STRING_BYTES_PAST_END=0 sends each on as it came.
    """
    print("\na string's bytes past the end answer as CF did")
    got = _string_bytes()
    check("the strings asked are a tagged pointer and one on the heap",
          (got.get("the short string is tagged"), got.get("the copy is one on the heap")),
          ("yes", "yes"))
    whole = "r0 1; 39 2e 33 2e 35 00*35 ee*4; nothing round it"
    answered = {
        "as the guest asks": whole,
        "...with both out-parameters": whole + "; used 40; left {40, 0}",
        "a string on the heap":
            "r0 1; 69 50 68 6f 6e 65 00*34 ee*4; nothing round it; used 40; left {40, 0}",
        # Bytes are counted, not characters: three for the two it has, and
        # thirty-seven of the thirty-eight past them.
        "a character of two bytes":
            "r0 1; 68 c3 a9 00*37 ee*4; nothing round it; used 40; left {39, 1}",
        "a buffer of three": "r0 1; 39 2e 33 ee*41; nothing round it; used 3; left {3, 37}",
        "a range from the middle":
            "r0 1; 2e 35 00*38 ee*4; nothing round it; used 40; left {43, 0}",
        "a range that ends at the end":
            "r0 1; 00*4 ee*40; nothing round it; used 4; left {9, 0}",
        "sixteen bits a character":
            "r0 1; 39 00 2e 00 33 00 2e 00 35 00*31 ee*4; nothing round it; "
            "used 40; left {20, 20}",
    }
    check("the characters it has, then NULs while the buffer allows, and YES",
          {k: got.get(k) for k in answered}, answered)
    inside = "r0 1; 2e 33 2e ee*41; nothing round it; used 3; left {4, 0}"
    raised = "sent on, and raised for the range; ee*44; nothing round it; used and left not written"
    as_before = {
        "a range inside the string": inside,
        "a range that starts past the end": raised,
    }
    check("a range inside the string and one starting past the end go on as they came",
          {k: got.get(k) for k in as_before}, as_before)
    check("a string class of the guest's own is asked itself",
          (got.get("a string class of the guest's"), got.get("...asked the same")),
          ("made", "sent on, and raised; ee*44; nothing round it; used and left not written"))
    off = _string_bytes(IOS32_STRING_BYTES_PAST_END="0")
    # The two on the heap do not raise without it: this CF copies on past the
    # end, and what it copies after the NUL is the heap's.
    tagged = [k for k in answered if k not in ("a string on the heap", "a character of two bytes")]
    check("without the rule each of those sent to a tagged string raises, as it did",
          {k: off.get(k) for k in tagged},
          {k: raised if k != "as the guest asks"
           else "sent on, and raised for the range; ee*44; nothing round it" for k in tagged})
    check("...and the rest are as they are with it",
          {k: off.get(k) for k in as_before}, as_before)
    src = read_source("core/src/bridge/objc_bridge.mm")
    arm = src[src.index("// -getBytes:maxLength:usedLength:encoding:options:range:remainingRange:\n"
                        "        // with a range that runs past the end of the receiver."):]
    arm = arm[:arm.index("// An ordered set made from an array.")]
    check("the arm is for a host string in the launcher, a tagged one's class asked of the runtime",
          ("if (embedded_ && !super && !stret &&" in arm,
           "? (const void*)object_getClass((id)receiver)" in arm,
           "classDescendsFrom(string_class, [NSString class]) &&" in arm,
           "!isSynthesisedClass(string_class);" in arm,
           "answersBytesPastTheEnd()" in arm),
          (True,) * 5)
    check("...only for a range that starts in the string and ends past it, neither word negative",
          ("if (host_string && loc <= length && loc + len > length &&" in arm,
           "loc + len <= 0x7FFFFFFFull && max <= 0x7FFFFFFFull &&" in arm),
          (True, True))
    check("...the out-parameters written only where the guest gave a place for them",
          ("if (used_at) {" in arm, "if (left_at) {" in arm,
           "return !at || (memory_.isWritable(at) &&" in arm),
          (True, True, True))
    # Outside the arms that exist only on a device, or the probe above asks
    # nothing: the part of msgSend it is in has no such condition round it.
    before = src[:src.index("// -getBytes:maxLength:usedLength:encoding:options:range:"
                            "remainingRange:\n        // with a range that runs past")]
    check("...built for the harness too, not only for a device",
          before.count("#if TARGET_OS_IPHONE") + before.count("#if !TARGET_OS_IPHONE")
          + before.count("#ifdef") + before.count("#ifndef") + before.count("#if defined")
          + before.count("#if __has") - before.count("#endif") >= 0, True)
    gate = src[src.index("static bool msgSendSpecialName(const char* n) {"):]
    gate = gate[:gate.index("for (const char* s : kNames)")]
    check("...and the gate lets the selector through",
          '"getBytes:maxLength:usedLength:encoding:options:range:remainingRange:",' in gate, True)
    check("IOS32_STRING_BYTES_PAST_END=0 is read once and is in the notes",
          ('getenv("IOS32_STRING_BYTES_PAST_END")' in src,
           "`IOS32_STRING_BYTES_PAST_END=0`" in (ROOT / "docs" / "debugging.md").read_text()),
          (True, True))


def _data_bytes(**env: str) -> dict[str, str]:
    """What `m32run --databytes` said, by label."""
    import os
    base = {k: v for k, v in os.environ.items() if k != "IOS32_DATA_BYTES_PAST_END"}
    r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--databytes", "--classes", "0"],
                       capture_output=True, text=True, timeout=300,
                       env={**base, "IOS32_TRACE": "0", **env})
    if r.returncode != 0:
        raise SystemExit(f"m32run --databytes failed:\n{r.stdout}\n{r.stderr}")
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
    out = out[out.index("a data's bytes over a range that runs past its end"):]
    return dict(re.findall(r"^  (\S.{0,32}?)\s\s+(\S.*)$", out, re.M))


@tier("local")
def check_a_datas_bytes_past_the_end_answer_as_the_era_did() -> None:
    """A range past a data's end gives the bytes it has and zeroes, and no raise.

    A guest of 2008 reads each of its font files into a data, takes a length
    from the file's first two bytes and sends -getBytes:range: for that many
    bytes from offset three: one more than the file has. It has no handler
    and does it at the top of its start-up, so the Foundation it ran on
    answered; today's raises NSRangeException for any range that ends past
    the end, the start-up stopped there and nothing was ever drawn.

    m32run --databytes sends the message as the guest does, with the range's
    location in r3 and its length on the stack, to the kinds of data a guest
    is handed and to a data class of the guest's own.
    IOS32_DATA_BYTES_PAST_END=0 sends each on as it came.
    """
    print("\na data's bytes past the end answer as the era did")
    got = _data_bytes()
    one_past = "returned; 308 of its bytes, 1 zeroes; nothing round them"
    answered = {
        "as the guest asks": one_past,
        "...of a data held inline": one_past,
        "...of a mutable data": one_past,
        "...of a data of CF's": one_past,
        "a range that starts at the end": "returned; 0 of its bytes, 4 zeroes; nothing round them",
        "far more than the data has":
            "returned; 11 of its bytes, 4085 zeroes; nothing round them",
        # No further than the mapping the buffer is in, whatever was asked.
        "a buffer at its mapping's end":
            "returned; 4 of its bytes, 0 zeroes; nothing round them",
    }
    check("the bytes it has, then zeroes up to the length asked and no further, and a return",
          {k: got.get(k) for k in answered}, answered)
    raised = "sent on, and raised for the range; 0 of its bytes, 0 zeroes; nothing round them"
    as_before = {
        "the whole data": "returned; 311 of its bytes, 0 zeroes; nothing round them",
        "a range inside the data": "returned; 308 of its bytes, 0 zeroes; nothing round them",
        "a range that starts past the end": raised,
        "a length negative as an integer": raised,
    }
    check("a range inside the data and one starting past the end go on as they came",
          {k: got.get(k) for k in as_before}, as_before)
    check("a data class of the guest's own is asked itself",
          (got.get("a data class of the guest's"), got.get("...asked the same")),
          ("made", "sent on, and raised; 0 of its bytes, 0 zeroes; nothing round them"))
    off = _data_bytes(IOS32_DATA_BYTES_PAST_END="0")
    check("without the rule each of those raises, as it did, and nothing is written",
          {k: off.get(k) for k in answered}, {k: raised for k in answered})
    check("...and the rest are as they are with it",
          {k: off.get(k) for k in as_before}, as_before)
    src = read_source("core/src/bridge/objc_bridge.mm")
    arm = src[src.index("// -getBytes:range: with a range that runs past the end of the data."):]
    arm = arm[:arm.index("// An ordered set made from an array.")]
    check("the arm is for a host data in the launcher, never a super send",
          ('if (embedded_ && !super && !stret && strcmp(sel_name, "getBytes:range:") == 0 &&'
           in arm,
           "classDescendsFrom(data_class, [NSData class]) &&" in arm,
           "!isSynthesisedClass(data_class);" in arm,
           "answersDataBytesPastTheEnd()" in arm),
          (True,) * 4)
    check("...only for a range that starts in the data and ends past it, into a buffer "
          "that can be written",
          ("if (host_data && loc <= length && loc + len > length &&" in arm,
           "loc + len <= 0x7FFFFFFFull && buffer && memory_.isWritable(buffer)) {" in arm),
          (True, True))
    check("...the location from r3 and the length from the stack, and no more written "
          "than was asked or than the mapping has",
          ("const uint64_t loc = cpu.r[3];" in arm,
           "const uint64_t len = memory_.read<uint32_t>(cpu.sp());" in arm,
           "const uint64_t room = std::min<uint64_t>(len, memory_.regionEnd(buffer) - buffer);"
           in arm,
           "if (room) memory_.writeBytes(buffer, bytes.data(), room);" in arm),
          (True,) * 4)
    gate = src[src.index("static bool msgSendSpecialName(const char* n) {"):]
    gate = gate[:gate.index("for (const char* s : kNames)")]
    check("...and the gate lets the selector through", '"getBytes:range:",' in gate, True)
    check("IOS32_DATA_BYTES_PAST_END=0 is read once and is in the notes",
          ('getenv("IOS32_DATA_BYTES_PAST_END")' in src,
           "`IOS32_DATA_BYTES_PAST_END=0`" in (ROOT / "docs" / "debugging.md").read_text()),
          (True, True))


@tier("local")
def check_the_string_encodings_are_a_list_the_guest_can_read() -> None:
    """+[NSString availableStringEncodings] answers an array in guest memory.

    The method answers the address of a list the framework keeps for the life
    of the process, zero-ended, and nothing in its `r^Q` says how far it
    runs: the guest was handed the low half of a host address. One that walks
    the list while it sets up its text read through it and faulted before its
    first frame.

    m32run --stringencodings sends it as the guest does, to NSString and to
    NSMutableString, and walks what r0 points at; and asks CoreFoundation's
    list, which is written by the same code and ends at the invalid encoding.
    """
    print("\nthe string encodings are a list the guest can read")
    r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--stringencodings", "--classes", "0"],
                       capture_output=True, text=True, timeout=300)
    if r.returncode != 0:
        raise SystemExit(f"m32run --stringencodings failed:\n{r.stdout}\n{r.stderr}")
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
    out = out[out.index("the encodings a string converts, as a list the guest can read"):]
    got = dict(re.findall(r"^  (\S.*?)\s\s+(\S.*)$", out, re.M))
    walked = "ended, more than eight; has 0x4; has 0x1"
    check("NSString's list is mapped, ends at a zero and has UTF-8 and ASCII in it",
          got.get("NSString's"), walked)
    check("it is the same list the second time", got.get("asked again, the same list"), "yes")
    check("a class under NSString answers the same", got.get("a class under it"), walked)
    check("CoreFoundation's list still ends at the invalid encoding",
          got.get("CoreFoundation's"), "ended, more than eight; has 0x8000100; has 0")
    src = read_source("core/src/bridge/objc_bridge.mm")
    check("the list is the session's and is dropped with it",
          ("uint32_t string_encodings_ = 0;" in
           read_source("core/include/ios32/objc_bridge.h"),
           "    string_encodings_ = 0;\n" in src),
          (True, True))


@tier("anywhere")
def check_a_search_whose_range_wraps_answers_not_found() -> None:
    """A search range whose end wraps 32 bits answers {NSNotFound, 0}, as the era did.

    A word wrap that steps one past the end asks for {length + 1, 0xffffffff}.
    NSMaxRange of that wrapped back to the length in a 32-bit NSUInteger and
    CF searched nothing; today's NSString raises, and the raise ended a launch
    before its window was made.
    """
    print("\na search whose range wraps answers not found")
    src = read_source("core/src/bridge/objc_bridge.mm")
    arm = src[src.index("// -rangeOfString:options:range: and -rangeOfString:options:range:locale:"):]
    arm = arm[:arm.index("// +[AVAudioPlayer new] and -[AVAudioPlayer init]")]
    check("both spellings, returned through the caller's buffer, for a host string only",
          ('strcmp(sel_name, "rangeOfString:options:range:") == 0' in arm,
           'strcmp(sel_name, "rangeOfString:options:range:locale:") == 0' in arm,
           "embedded_ && !super && stret &&" in arm,
           "!isSynthesisedClass(string_class)" in arm,
           "? (const void*)object_getClass((id)receiver)" in arm),
          (True, True, True, True, True))
    check("the range is read past the options word that stret moves onto the stack",
          ("memory_.read<uint32_t>(cpu.sp() + 4)" in arm, "memory_.read<uint32_t>(cpu.sp() + 8)" in arm),
          (True, True))
    check("only a range that wraps, ending inside the string, is answered",
          ("loc + len > 0xFFFFFFFFull" in arm, "((loc + len) & 0xFFFFFFFFull) <= length" in arm),
          (True, True))
    check("the answer is {NSNotFound, 0} in the guest's buffer, which goes back in r0",
          ("memory_.write<uint32_t>(buf, 0x7FFFFFFFu);" in arm, "memory_.write<uint32_t>(buf + 4, 0u);" in arm,
           "returnToGuest(interpreter, buf);" in arm, "result.handled = true;" in arm),
          (True, True, True, True))
    gate = src[src.index("static bool msgSendSpecialName(const char* n) {"):]
    gate = gate[:gate.index("for (const char* s : kNames)")]
    check("...and the gate lets both through",
          ('"rangeOfString:options:range:",' in gate, '"rangeOfString:options:range:locale:",' in gate),
          (True, True))


@tier("anywhere")
def check_an_empty_resource_name_is_the_resource_directory() -> None:
    """-pathForResource:@"" ofType:nil on the guest's bundle answers its resource directory.

    A game framework of 2009 takes its resource root from that call, keeping
    it up to its last '/'. Today's NSBundle answers nil there, so the root was
    "" and every file was opened relative to the launcher's directory; the
    game used a font that had never loaded and died on it.
    """
    print("\nan empty resource name is the resource directory")
    src = read_source("core/src/bridge/objc_bridge.mm")
    at = src.index('strcmp(sel_name, "pathForResource:ofType:") == 0) {')
    arm = src[at:src.index("guestResource(name, type)", at)]
    check("an empty name with no type is answered before NSBundle is asked",
          ("[name isKindOfClass:NSString.class] && !name.length &&" in arm,
           "(!type || ([type isKindOfClass:NSString.class] && !type.length))" in arm),
          (True, True))
    check("...as the guest's short path to its resource directory, with a '/' after it",
          ("((NSBundle*)guest_bundle_).resourcePath" in arm,
           '[guestShortPath(root) stringByAppendingString:@"/"]' in arm,
           "result.handled = true;" in arm),
          (True, True, True))


@tier("anywhere")
def check_a_missing_main_nib_is_gone_on_without() -> None:
    """A main nib the bundle does not have is skipped, as iPhone OS 3 skipped it.

    Apps whose Info.plist kept the template's NSMainNibFile after their window
    came to be made in code launched from the delegate class they hand
    UIApplicationMain; UIKit raises on the missing nib now, and they never
    started.
    """
    print("\na missing main nib is gone on without")
    src = read_source("core/src/bridge/objc_bridge.mm")
    at = src.index('NSString* nib = guestInfoKey(bundle, @"NSMainNibFile");')
    body = src[at:src.index("[bundle loadNibNamed:nib owner:owner options:nil]", at)]
    check("the bundle is asked for the nib first, the way UIKit asks",
          ('![bundle pathForResource:nib ofType:@"nib"] &&' in body,
           "![bundle pathForResource:nib ofType:nil]" in body),
          (True, True))
    check("...and without it the launch goes on, with no delegate from a nib",
          "going on without it, as iPhone OS 3 did\", nib);\n                return true;" in body, True)


@tier("anywhere")
def check_nsinvocation_is_not_given_a_union() -> None:
    """A signature with a union in it is refused before NSInvocation sees it.

    +[NSMethodSignature signatureWithObjCTypes:] raises for a union by value;
    for one inside a struct it makes the signature, and -setArgument:atIndex:
    traps, which takes the launcher down with no @catch to see it. One argument
    that is a struct of unions is enough.
    """
    print("\nNSInvocation is not given a union")
    src = read_source("core/src/bridge/objc_bridge.mm")
    has = src[src.index("static bool encodingHasUnion(const char* p) {"):]
    has = has[:has.index("\n}\n")]
    check("a union is a parenthesis outside a struct's name and a quoted name",
          ("if (*p == '(') return true;" in has,
           "while (*p && *p != '=' && *p != '}') ++p;" in has,
           "while (*p && *p != '\"') ++p;" in has),
          (True, True, True))
    fn = src[src.index("BridgeResult ObjCBridge::msgSendInvocation("):]
    fn = fn[:fn.index("\n}\n")]
    check("the invocation path refuses it before making a signature",
          ("if (encodingHasUnion(plain.c_str())) {" in fn,
           fn.index("encodingHasUnion(plain.c_str())") < fn.index("[NSMethodSignature signatureWithObjCTypes:plain.c_str()]"),
           'result.error = std::string("NSInvocation cannot take the union in -")' in fn),
          (True, True, True))

    # The same walk in Python, on the encodings that decide it.
    def has_union(e: str) -> bool:
        i = 0
        while i < len(e):
            c = e[i]
            if c == '"':
                j = e.find('"', i + 1)
                i = len(e) if j < 0 else j + 1
                continue
            if c == '{':
                i += 1
                while i < len(e) and e[i] not in "=}":
                    i += 1
                continue
            if c == '(':
                return True
            i += 1
        return False
    # A struct by value whose strings are a union deep inside it, among C++
    # names, arrays and a pointer to a struct.
    nested = ("v80@0:4{Credentials={Name=(?=*^{NameBuffer})}{Name=(?=*^{NameBuffer})}"
              "iii{Token=i{Name=(?=*^{NameBuffer})}}{Token=i{Name=(?=*^{NameBuffer})}}"
              "{FixedId<10>=[10C]}{FixedId<20>=[20C]}^{Cipher}}8")
    check("a union nested in a struct by value, a union by value, a C++ name and a quoted class",
          (has_union(nested), has_union("v12@0:4(U=*i)8"),
           has_union("v12@0:4{function<void (int)>=^v}8"),
           has_union('v12@0:4@"Foo(Bar)"8'), has_union("{CGRect={CGPoint=ff}{CGSize=ff}}8@0:4")),
          (True, True, False, False, False))


@tier("anywhere")
def check_a_window_hides_uikits_own_views() -> None:
    """A window's subviews leave out the views UIKit puts there by itself.

    UIKit of today adds _UITouchFallbackView to every window. A guest that
    sends a selector of its own to each of its window's subviews stops on that
    one. The guest is answered without any private _UI view, wrapper or not.
    """
    print("\na window hides UIKit's own views")
    src = read_source("core/src/bridge/objc_bridge.mm")
    i = src.index('static Class shadow = objc_getClass("UIDropShadowView");')
    arm = src[i:i + 2400]
    general = src[src.index("// And any other view's, for the same reason: UIKit of today puts"):]
    general = general[:general.index("// -[UIFont leading], which meant the line height")]
    check("...and every other view's subviews leave them out too",
          ("classDescendsFrom(receiverNativeClass(), [UIView class])" in general,
           "if (!uikits(v)) [out addObject:v];" in general),
          (True, True))
    tagged = src[src.index("// -viewWithTag: the same way: a private view's tag is 0"):]
    tagged = tagged[:tagged.index("// -[UIFont leading], which meant the line height")]
    check("...and -viewWithTag: never answers with one, but searches inside it",
          ("if (!uikits && v.tag == tag) return v;" in tagged,
           "for (UIView* s in v.subviews)" in tagged),
          (True, True))
    pred = src[src.index("static bool uikitPrivateView(const void* view) {"):]
    pred = pred[:pred.index("\n}\n")]
    check("UIKit's private views are its _UI ones and its Swift ones",
          ("n[0] == '_' && n[1] == 'U' && n[2] == 'I'" in pred, 'strstr(n, "5UIKit")' in pred),
          (True, True))
    check("a private _UI view rewrites the answer and is left out of it",
          ("uikitPrivateView((const void*)v)" in arm,
           "[v isKindOfClass:transition]) || uikits(v)) wrapped = true;" in arm,
           "if (uikits(v)) continue;" in arm),
          (True, True, True))


@tier("anywhere")
def check_a_guest_resolver_is_asked() -> None:
    """A send nothing answers is resolved by the guest's own resolver first.

    libobjc asks +resolveInstanceMethod: (or +resolveClassMethod:) before it
    forwards, and MagicalRecord's shorthand is a resolver swizzled onto
    NSManagedObject that maps an entity class's +findAll to +MR_findAll. Not
    asked, the guest stops on "unknown selector findAll". Only a resolver of
    the guest's, bounded, and before forwarding.
    """
    print("\na guest resolver is asked")
    src = read_source("core/src/bridge/objc_bridge.mm")
    i = src.index("static SEL resolve_class = @selector(resolveClassMethod:);")
    arm = src[i:i + 1800]
    check("the guest's own resolver is asked, and a YES makes the send again",
          ("guest_imps_.find({(const void*)c, (const void*)resolver})" in arm,
           "resolving < 2" in arm,
           "if (retry) again = msgSendBody(interpreter, false, stret, false, cs);" in arm),
          (True, True, True))
    check("...before forwarding and before the unknown selector",
          i < src.index("static SEL forward_sel = @selector(forwardingTargetForSelector:);") <
          src.index('result.error = std::string("unknown selector ")'), True)


@tier("anywhere")
def check_a_guest_forwarding_target_is_asked() -> None:
    """A send nothing answers goes where the guest's forwardingTargetForSelector: says.

    The runtime asks it before giving up, and a library may give its settings
    class a +forwardingTargetForSelector: that hands every class-level setter
    to the shared instance: such a send ended a launch as an unknown selector.
    Only the guest's own, only to another object, and bounded for two that
    forward to each other.
    """
    print("\na guest forwarding target is asked")
    src = read_source("core/src/bridge/objc_bridge.mm")
    i = src.index("static SEL forward_sel = @selector(forwardingTargetForSelector:);")
    arm = src[i:i + 1400]
    check("the guest's own forwarder is asked, and the send made again to its answer",
          ("guest_imps_.count({(const void*)c, (const void*)forward_sel})" in arm,
           "target != receiver && messageable(target)" in arm,
           "forwarding < 4" in arm,
           "return again;" in arm,
           i < src.index('result.error = std::string("unknown selector ")')),
          (True, True, True, True, True))


@tier("anywhere")
def check_the_launchers_windows_are_not_the_guests() -> None:
    """-[UIApplication windows] is the guest's, and the launcher's root is left alone.

    UIKit lists every window of every scene, the launcher's among them, so a
    guest walking the list for a root controller was handed the launcher's
    SwiftUI host. A guest that does that from its interpreter thread asks it
    for -view, and the bridge then fitted that view to the guest's screen from
    the worker -- "Call must be made on main thread" out of CoreAnimation, and
    the launcher with it. Three things: the list is the guest's own, the
    post-processing of a controller's -view never touches a launcher
    controller, and it runs on the main thread as the send itself did.
    """
    print("\nthe launcher's windows are not the guest's")
    src = read_source("core/src/bridge/objc_bridge.mm")
    i = src.index('strcmp(sel_name, "windows") == 0 && receiver && embedded_ &&')
    arm = src[i:i + 900]
    check("-windows is answered with the guest's own windows",
          "for (void* w : guest_windows_)\n" in arm and "[own addObject:(id)w];" in arm, True)
    check("...less those it has let go of",
          "if (std::find(let_go_windows_.begin(), let_go_windows_.end(), w) ==\n"
          "                let_go_windows_.end())" in arm, True)
    post = src[src.index("(cs.flags & CachedSel::kControllerView) && !isLauncherController(receiver)"):]
    post = post[:post.index("if (cs.flags & CachedSel::kBarLook)")]
    check("...a launcher controller's -view is not fitted to the guest",
          "fitControllerView(receiver);" in post, True)
    check("...and a guest's is fitted on the main thread",
          "        if ([NSThread isMainThread]) {\n            HostCall outside(*this);\n"
          "            settle();\n" in post
          and "            runOnMainThread(settle);" in post, True)
    fn = src[src.index("bool ObjCBridge::isLauncherController(void* receiver) const {"):]
    fn = fn[:fn.index("\n}\n")]
    check("...where launcher means off the guest's windows and holding nothing of the guest's",
          "guest_windows_.end()" in fn and "guestOwnsController(receiver)" in fn, True)


@tier("mac")
def check_a_controls_recognizers_are_the_guests() -> None:
    """-gestureRecognizers of a control answers the ones the guest added.

    A new UIButton of iOS 3.2 to 6 answered nil: a control had no recognizers
    but the app's. Today's UIKit puts its own on a button, a single tap among
    them, and a guest that looks for a single-tap recognizer the view already
    has before making one added its target to UIKit's, which never fired for
    it: a menu of four buttons that answered no press.

    The guest's own are said at its -addGestureRecognizer: and unsaid at its
    -removeGestureRecognizer:, and the answer is the view's list less the
    rest, nil when that is none. Which classes is one function in the core,
    asked through **m32run --guest-recognizers**; the rest is read, because
    the host has no UIKit to send to.
    """
    print("\na control's recognizers are the guest's")
    src = read_source("core/src/bridge/objc_bridge.mm")
    arm = src[src.index('        (strcmp(sel_name, "gestureRecognizers") == 0 ||\n'):]
    head = src[:src.index('        (strcmp(sel_name, "gestureRecognizers") == 0 ||\n')]
    head = head[head.rindex("\n    if ("):]
    arm = arm[:arm.index('strcmp(sel_name, "exit") == 0 && receiver == (id)[NSThread class]')]
    flat = re.sub(r"\s+", " ", arm)
    gate = read_source("core/src/bridge/objc_bridge.mm")
    gate = gate[gate.index("static bool msgSendLateName("):]
    gate = gate[:gate.index("for (const char* s : kNames)")]
    check("the three sends are let into the late arms, and only for a guest in the launcher",
          ('"gestureRecognizers",' in gate, '"addGestureRecognizer:",' in gate,
           '"removeGestureRecognizer:",' in gate,
           "(cs.more & CachedSel::kLateCase) && !stret && receiver && embedded_ &&" in head),
          (True, True, True, True))
    check("...of a control, by the classes the core's function names",
          ('strcmp(sel_name, "addGestureRecognizer:") == 0 || '
           'strcmp(sel_name, "removeGestureRecognizer:") == 0) && '
           'classDescendsFrom(nativeClassOf(receiver), objc_getClass("UIControl"))) {' in flat,
           "names[named++] = class_getName(c);" in arm,
           "if (answersOnlyTheGuestsRecognizers(names, named)) {" in arm),
          (True, True, True))
    check("an added recognizer is marked with its view and a removed one unmarked, "
          "validated and not asked, and the send goes on",
          ('if (g && classDescendsFrom(nativeClassOf(g), '
           'objc_getClass("UIGestureRecognizer"))) {' in flat,
           "sel_name[0] == 'a' ? [NSValue valueWithPointer:(void*)receiver] : nil," in arm,
           arm.index("if (sel_name[0] != 'g') {") < arm.index("objc_setAssociatedObject(")
           < arm.index("} else {") < arm.index("return {true, {}};"),
           arm.count("return {true, {}};")),
          (True, True, True, 1))
    check("the answer is the view's own list less what the guest did not add to it, nil when none",
          ('NSArray* all = ((NSArray* (*)(id, SEL))objc_msgSend)( '
           '(id)receiver, sel_registerName("gestureRecognizers"));' in flat,
           "if (!to || [to pointerValue] != (void*)receiver) continue;" in arm,
           "cpu.r[0] = own ? handleFor((void*)[NSArray arrayWithArray:own]) : 0;" in arm,
           # Nothing of UIKit's is taken off the view by the arm itself.
           "removeGestureRecognizer:]" in arm),
          (True, True, True, False))
    core = read_source("core/src/bridge/objc_bridge.mm")
    fn = core[core.index("bool answersOnlyTheGuestsRecognizers("):]
    fn = fn[:fn.index("\n}\n")]
    check("IOS32_GUEST_RECOGNIZERS=0 answers UIKit's list for every class",
          ('const char* v = getenv("IOS32_GUEST_RECOGNIZERS");' in fn,
           "return v && *v == '0';" in fn, "if (off || !class_names) return false;" in fn),
          (True, True, True))
    asked = [
        # A button, a control of the guest's own under one, and a bare control.
        "UIButton/UIControl/UIView/UIResponder/NSObject",
        "MenuButton/UIButton/UIControl/UIView/UIResponder/NSObject",
        "UISlider/UIControl/UIView/UIResponder/NSObject",
        # A plain view, which answers nil by itself; a scroll view and a table,
        # whose pan and pinch a guest walks; a text view; and the text field,
        # a control that keeps its text interaction's.
        "UIView/UIResponder/NSObject",
        "UIScrollView/UIView/UIResponder/NSObject",
        "UITableView/UIScrollView/UIView/UIResponder/NSObject",
        "UITextView/UIScrollView/UIView/UIResponder/NSObject",
        "UITextField/UIControl/UIView/UIResponder/NSObject",
        "SearchField/UITextField/UIControl/UIView/UIResponder/NSObject",
        # Not a view at all.
        "NSObject",
    ]
    r = subprocess.run([str(M32RUN), "--guest-recognizers", *asked],
                       capture_output=True, text=True, timeout=30)
    got = {line.split("\t")[0]: line.split("\t")[1]
           for line in r.stdout.strip().splitlines() if "\t" in line}
    check("the guest's own for a control and what descends from one, less the text field",
          [got.get(a) for a in asked], ["own"] * 3 + ["all"] * 7)
    r = subprocess.run([str(M32RUN), "--guest-recognizers", *asked],
                       capture_output=True, text=True, timeout=30,
                       env={**os.environ, "IOS32_GUEST_RECOGNIZERS": "0"})
    got = {line.split("\t")[0]: line.split("\t")[1]
           for line in r.stdout.strip().splitlines() if "\t" in line}
    check("...and the whole list for every one of them with the switch off",
          [got.get(a) for a in asked], ["all"] * 10)
    docs = (ROOT / "docs/debugging.md").read_text()
    check("the switch is in docs/debugging.md",
          "`IOS32_GUEST_RECOGNIZERS=0`" in docs and "--guest-recognizers" in docs, True)


@tier("anywhere")
def check_a_perform_onto_an_ended_thread_is_not_made() -> None:
    """performSelector:onThread: onto a thread that is gone is not made.

    A guest's -applicationWillTerminate: may perform its shutdown on a thread
    of its own and wait; that thread has been stopped by the teardown, and
    Foundation faults reading its pthread. An ended thread, or any thread but
    this one and the main one once the session is closing, is answered as a
    perform that did nothing.
    """
    print("\na perform onto an ended thread is not made")
    src = read_source("core/src/bridge/objc_bridge.mm")
    i = src.index('strncmp(sel_name, "performSelector:onThread:", 25) == 0) {\n        id target')
    arm = src[i:i + 1400]
    check("an ended thread, or another once the session is closing, is not performed onto",
          "going_away_.load(std::memory_order_relaxed) || ((NSThread*)target).isFinished" in arm
          and "target != [NSThread currentThread] && target != [NSThread mainThread]" in arm, True)


@tier("anywhere")
def check_game_center_sign_in_is_refused() -> None:
    """Game Center is told the person declined, and shows no sign-in screen.

    GameKit hands an authenticate handler the system's own Apple Account
    sign-in screen to present; a guest that presents it ends inside UIKit.
    Refused the way the address book and the music library are: the handler is
    called with no screen and GKErrorCancelled, which is what a phone said when
    the person dismissed its sign-in. GKErrorNotAuthenticated is a score
    report's answer, not authenticate's: a guest goes on after a cancel and may
    ask to try again, for ever, after anything else.
    """
    print("\nGame Center sign-in is refused")
    src = read_source("core/src/bridge/objc_bridge.mm")
    i = src.index('strcmp(sel_name, "setAuthenticateHandler:") == 0 ||')
    check("a standalone app, which is the app Game Center knows, is not refused: its sign-in and the two screens of iOS 4 "
          "are the system's",
          (src[:i].endswith("if (!super && !stret && !processIsTheGuest() &&\n            ("),
           'if (!processIsTheGuest() && (strcmp(want, "GKLeaderboardViewController") == 0 ||' in src,
           "inline bool processIsTheGuest() { return hostDefaultsPlace() != nil; }"
           in (ROOT / "core/include/ios32/host_defaults.h").read_text()), (True, True, True))
    arm = src[i:]
    arm = arm[:arm.index("++messages_;")]
    check("both authenticate spellings are answered on GKLocalPlayer",
          'strcmp(sel_name, "authenticateWithCompletionHandler:") == 0' in arm
          and 'objc_getClass("GKLocalPlayer")' in arm, True)
    check("...with no screen and GKErrorCancelled, the person's no",
          ("constexpr NSInteger kGKErrorCancelled = 2;" in arm,
           "code:kGKErrorCancelled" in arm,
           "kGKErrorNotAuthenticated" in arm,
           "const bool ios4_call = sel_name[0] == 'a';" in arm
           and "if (!ios4_call) args.push_back(0);  // the screen, which is none" in arm),
          (True, True, False, True))
    # Told inside the call, a guest that sets down it is waiting once the call
    # has returned waits for an answer it has had.
    later = arm[arm.index("dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 1500 * NSEC_PER_MSEC),"):]
    check("...later on the main queue, the handler kept until it has been told",
          ("retainGuestBlock(block, false, &held)" in arm,
           arm.count("callGuestPointer("),
           "self_bridge->callGuestPointer(invoke, args, {}, nullptr, &failed);" in later,
           "if (held) ObjCBridge::releaseGuestBlockLaterIn(self_bridge, session, kept);" in later),
          (True, 1, True, True))
    helper = src[src.index("static bool msgSendSpecialName("):]
    helper = helper[:helper.index("\n}\n")]
    check("...and the gate knows both names",
          '"setAuthenticateHandler:",' in helper
          and '"authenticateWithCompletionHandler:",' in helper, True)
    # A guest may hand the iOS 4 call an empty block and wait on its loading
    # scene for GKPlayerAuthenticationDidChangeNotificationName.
    post = later[later.index("callGuestPointer("):]
    check("...and the iOS 4 call is followed, after its handler, by the notification",
          ("dispatch_get_main_queue(), ^{" in later,
           "if (self_bridge->shut_down_) return;" in later,
           "if (!ios4_call) return;" in post,
           '"GKPlayerAuthenticationDidChangeNotificationName"' in post,
           "object:player];" in post),
          (True,) * 5)


@tier("anywhere")
def check_a_non_object_is_nil_to_a_non_collection() -> None:
    """A word that could not be an object reaches a non-collection as nil.

    The older rule -- name it and hand it over -- was made for containers,
    which may be holding plain pointers the guest asked them to. No other
    receiver can keep one in an object slot, and one handed to NSCalendar
    as a date ended the launcher in objc_retain.
    """
    print("\na non-object is nil to a non-collection")
    src = read_source("core/src/bridge/objc_bridge.mm")
    i = src.index("// Except to a receiver that is not a collection, where a word")
    arm = src[i:i + 3200]
    check("a word that could not be an object is nil to anything but a collection",
          "cannotBeAnObject(reinterpret_cast<void*>(storage[i]))) {" in arm
          and "!holdsPlainPointers(receiver)" in arm and "storage[i] = 0;" in arm, True)


@tier("anywhere")
def check_the_guests_own_application() -> None:
    """A UIApplication subclass the guest names gets an instance of its own.

    There is one UIApplication in a process, the launcher's, and
    -[UIApplication init] raises for a second -- which ends a guest that is its
    own delegate. Another keeps its state in ivars of its subclass and sends
    its own selectors to the application, which was the launcher's. So the
    subclass is made without UIApplication's -init, its [super init] answers
    itself, +sharedApplication answers it to the guest, and what its own
    classes do not implement is asked of the launcher's application.
    """
    print("\nthe guest's own application")
    src = read_source("core/src/bridge/objc_bridge.mm")
    fn = src[src.index("void* ObjCBridge::makeGuestApplication(void* cls_v) {"):]
    fn = fn[:fn.index("\n}\n")]
    check("the subclass is made without UIApplication's -init",
          "id app = [cls alloc];" in fn
          and "if (own != class_getMethodImplementation([UIApplication class], @selector(init))) {" in fn,
          True)
    main = src[src.index("// The principal class, where the guest named one of its own --"):]
    main = main[:main.index("launched_delegate_ = (void*)delegate;")]
    check("...for the principal class and for a delegate that is the application",
          "makeGuestApplication((void*)pcls);" in main
          and "app = (id)makeGuestApplication((void*)cls);" in main, True)
    arm = src[src.index("// The guest's own UIApplication: +sharedApplication answers it, its"):]
    arm = arm[:arm.index("#endif")]
    check("...+sharedApplication answers it, and its [super init] answers itself",
          'strcmp(sel_name, "sharedApplication") == 0 && object_isClass(receiver)' in arm
          and 'receiver == app && strcmp(sel_name, "init") == 0 && start_class &&' in arm
          and "class_getMethodImplementation(start_class, @selector(init)) == host_init) {" in arm,
          True)
    check("...and it is the argument the lifecycle callbacks are given",
          src.count("guest_application_ ? (UIApplication*)guest_application_") == 2
          and "guest_application_ ? (id)guest_application_" in src, True)
    check("...and what it does not implement goes to the launcher's application",
          "if (mine == base && base != class_getMethodImplementation([NSObject class], sel)) {" in arm
          and "cpu.r[recv_reg] = recv_handle;" in arm, True)


@tier("anywhere")
def check_a_document_is_given_a_url_with_a_path() -> None:
    """-[UIDocument initWithFileURL:] with a file URL that has no path.

    A game gives the UIDocument its saves live in
    [NSURL URLWithString:@"file://<its publisher's host>"]: a file URL with a
    host and an empty path, made in -viewDidLoad on every launch of a game that
    shipped for iOS 6. UIDocument.h says an *empty* URL raises
    NSInvalidArgumentException and nothing about this one. Today's UIDocument
    raises for it from inside -- Foundation standardises such a URL to nil, and
    the nil reaches -[NSURL initFileURLWithPath:isDirectory:] -- which ended
    -viewDidLoad before the engine was made.

    The document is handed a file URL with a path, in the guest's temporary
    directory and named for the host; the guest keeps its own URL. UIKit is
    not in the host build, so this reads the arm.
    """
    print("\na document is given a URL with a path")
    src = read_source("core/src/bridge/objc_bridge.mm")
    arm = src[src.index('static const Class document_class = objc_getClass("UIDocument");'):]
    arm = arm[:arm.index("// A nib whose landscape twin the bundle does not have.")]
    check("only a UIDocument's -initWithFileURL:, and only a file URL whose path is empty",
          ('strcmp(sel_name, "initWithFileURL:") == 0 &&' in arm,
           "[(id)receiver isKindOfClass:document_class]) {" in arm,
           "[(NSURL*)asked isFileURL] &&" in arm,
           "![(NSURL*)asked path].length) {" in arm),
          (True, True, True, True))
    check("...is sent on with a URL in the guest's tmp that keeps the host's name",
          ("guestContainerPath(NSTemporaryDirectory())" in arm,
           'stringByAppendingPathComponent:host.length ? host : @"document"];' in arm,
           "if (standin) cpu.r[2] = handleFor((void*)standin);" in arm,
           "result.handled = true;" in arm),
          (True, True, True, False))
    gate = src[src.index("static bool msgSendLateName("):]
    gate = gate[:gate.index("\n}\n")]
    check("...and the selector is one the late arms are asked about",
          '"initWithFileURL:",' in gate, True)


@tier("anywhere")
def check_repeated_init() -> None:
    """A view initialised twice, which UIKit stopped allowing.

    -[UIView initWithFrame:] raises NSInternalInconsistencyException, "View was
    already initialized", when the receiver already has its UIKit half. That
    assertion is newer than these apps, and an app can depend on its absence:
    its view comes out of a nib -- alloc, initWithCoder:, layerClass, layer --
    and the code that installs it then sends -initWithFrame: to that same
    instance.

    What the raise costs is the whole of the app, and it is worth writing down
    because none of it looks like a view being initialised twice. Everything
    after the init in that function does not happen, and for an EAGLView of
    this era what comes after the init is the context and
    -renderbufferStorage:fromDrawable:. So no layer is ever given to the colour
    renderbuffer, no render pass can open, and every draw is lost for want of a
    pass while the game runs its loop at sixty frames a second against a black
    screen.

    Both send paths, because which one a message takes is decided by its
    signature: -initWithFrame: carries a struct and goes through NSInvocation,
    -init and -initWithCoder: do not and go through libffi.
    """
    print("\ninitialised twice")
    src = read_source("core/src/bridge/objc_bridge.mm")
    check("the assertion is recognised by its own text",
          'ios32::frameworkExceptionSays(raised, @selector(reason), @"View was already initialized",'
          in src and "NSAnchoredSearch))\n        return false;" in src
          and 'if (strncmp(sel_getName(sel), "init", 4) != 0) return false;' in src,
          True)
    check("...and answered with the receiver, which is what the old runtime did",
          src.count("ios32AnswerRepeatedInit(receiver, sel, raised)") == 2, True)
    # -init sent to a class: +[NSObject init] returned self, and today's raises.
    # A guest's -loadView may send it to a class of its own.
    check("...and -init sent to a class is answered with the class",
          ("object_isClass(receiver) && sel == @selector(init) &&" in src,
           'ios32::frameworkExceptionSays(raised, @selector(reason), @"cannot init a class object",'
           in src),
          (True, True))
    check("...on the NSInvocation path, with the frame the caller asked for",
          "[inv setReturnValue:&self_again];" in src
          and "[(UIView*)receiver setFrame:frame];" in src, True)
    check("...and on the libffi path, in the buffer the normal path reads",
          "memcpy(ret_buf.data(), &self_again," in src, True)
    # A second -initWithCoder: was the decode on the runtime these apps were
    # written for. A GL view whose -initWithCoder: is [super init] and then
    # [super initWithCoder:] kept the empty frame of the first, was never laid
    # out and never made its framebuffer: every draw went nowhere under the
    # archived window's white. The archive's geometry is applied where the
    # receiver is answered, on both paths.
    apply = src[src.index("void ios32ApplyRepeatedCoderInit(id receiver, SEL sel, id coder) {"):]
    apply = apply[:apply.index("\n}\n")]
    check("a second -initWithCoder: on a view applies the archive's geometry",
          ("if (sel != @selector(initWithCoder:) || !receiver || object_isClass(receiver)) return;"
           in apply,
           "![receiver isKindOfClass:UIView.class]) return;" in apply,
           'view.bounds = [archive decodeCGRectForKey:@"UIBounds"];' in apply,
           'view.center = [archive decodeCGPointForKey:@"UICenter"];' in apply,
           '[archive decodeIntegerForKey:@"UIAutoresizingMask"];' in apply,
           apply.index('@"UIBounds"') < apply.index('@"UICenter"')),
          (True, True, True, True, True, True))
    check("...each key only when the archive has it, the plain properties too",
          (apply.count("if ([archive containsValueForKey:") == 8,
           all(f'containsValueForKey:@"{k}"]' in apply
               for k in ("UIHidden", "UIOpaque", "UIAlpha", "UITag", "UIBackgroundColor"))),
          (True, True))
    ffi = src[src.index("    if (raised && ios32AnswerRepeatedInit(receiver, sel, raised)) {\n"
                        "        [raised autorelease];\n"
                        "        raised = nil;\n"
                        "        // The receiver, in the return buffer"):]
    ffi = ffi[:ffi.index("memcpy(ret_buf.data(), &self_again,")]
    inv = src[src.index("        // And what the archive says, for a second -initWithCoder:."):]
    inv = inv[:inv.index("[inv setReturnValue:&self_again];")]
    check("...on the libffi path and on the NSInvocation path",
          ("ios32ApplyRepeatedCoderInit(receiver, sel, (id)objectFor(cpu.r[recv_reg + 2]));"
           in ffi,
           "[inv getArgument:&coder atIndex:2];" in inv
           and "ios32ApplyRepeatedCoderInit(receiver, sel, coder);" in inv),
          (True, True))


@tier("anywhere")
def check_web_view_subviews() -> None:
    """The scroll view a UIWebView kept at subviews[0].

    -scrollView arrived in iOS 5. Before it, the way to stop a web view
    bouncing was [[web subviews] objectAtIndex:0], and an app of the era writes
    that straight after -setScalesPageToFit:, in a -viewDidLoad. The stand-in
    is a WKWebView underneath and is built lazily, so at that moment it had no
    subviews at all: the guest's -objectAtIndex:0 raised "index 0 beyond bounds
    for empty array" out through viewDidLoad and the app stopped on the screen
    before.

    Two facts. The array is answered in the bridge rather than by overriding
    -subviews on the class, because UIKit walks that array for layout, hit
    testing and drawing and the scroll view is a subview of the WKWebView
    rather than of this view -- the era's shape is right for the guest and a
    lie to anything that means the real tree. And the selector has to be in
    msgSendSpecialName or the send never reaches the arm at all.
    """
    print("\na web view's subviews")
    src = read_source("core/src/bridge/objc_bridge.mm")
    check("the era's shape is answered to the guest",
          'strcmp(sel_name, "subviews") == 0 &&' in src
          and 'objc_getClass("Ios32WebView")' in src
          and "if (scroll) [out addObject:scroll];" in src, True)
    check("...and the selector reaches the special cases at all",
          '        "subviews",\n' in src, True)
    # And only the guest: nothing UIKit asks for itself comes through msgSend.
    check("...only through the guest's own send, not by an override",
          "- (NSArray<UIView*>*)subviews" not in src, True)


@tier("anywhere")
def check_a_merged_model_is_the_guests() -> None:
    """+[NSManagedObjectModel mergedModelFromBundles:nil] reads the guest's bundle.

    nil means the main bundle, which here is the launcher's and has no model. A
    guest then merges nothing, finds no entity, and its launch ends on "A fetch
    request must have an entity".
    """
    print("\na merged model is the guest's")
    src = read_source("core/src/bridge/objc_bridge.mm")
    at = src.index('(strcmp(sel_name, "mergedModelFromBundles:") == 0 ||')
    body = src[at - 200:at + 1400]
    check("a nil bundle list is answered with the guest's bundle",
          ("cpu.r[2] == 0" in body, "NSArray* bundles = @[(NSBundle*)guest_bundle_];" in body,
           '"mergedModelFromBundles:forStoreMetadata:") == 0' in body), (True, True, True))


@tier("anywhere")
def check_the_screen_mode_is_the_guests_screen() -> None:
    """-[UIScreenMode size] is the guest's screen in pixels.

    An app of the era picked its layout by matching the mode against the
    screens it knew. Handed the simulator's 1206x2622, such an app matches
    none, builds no view, and fails in -addSubview: with nil.
    """
    print("\nthe screen mode is the guest's screen")
    src = read_source("core/src/bridge/objc_bridge.mm")
    at = src.index("(cs.flags & CachedSel::kScreenModeSize) &&")
    body = src[at:at + 900]
    check("the mode's size is the bounds times the scale, into the caller's buffer",
          ("screen_mode_class))" in body, "const float px[2] = {w * scale, h * scale};" in body,
           "memory_.writeBytes(cpu.r[0], px, sizeof px);" in body,
           "if (!super && stret && (cs.flags & CachedSel::kScreenModeSize)" in src),
          (True, True, True, True))


@tier("anywhere")
def check_a_listening_guest_hears_the_orientation_once() -> None:
    """A guest that listens for device orientation is told it once, and again after a new begin.

    A device posts one UIDeviceOrientationDidChangeNotification after
    -beginGeneratingDeviceOrientationNotifications, once it knows which way up
    it is. Nothing here generates them. A guest that shows its window from its
    handler for that notification, in a dispatch_once, draws frame after frame
    into a window that never comes on screen. A guest that ended every begin
    and begins again is told again (its orientation went from Unknown back to
    the one it is shown in): see check_the_device_orientation_is_unknown_once_ended.

    The one the launch asked for comes at the end of the launch, ahead of the
    guest's first frame. Posted a moment after the call instead, it came first
    or second by how long the launch took: a game whose launch was shorter than
    the moment loaded for a second and a half in its first frame, showed its
    sign-in at the end of it, and only then heard which way up it was and gave
    its window a new root controller, which took the sign-in away. It draws
    nothing until that screen is answered. A guest that has no observer yet
    keeps the moment, so that one added after the launch still hears it.
    """
    print("\na listening guest hears the orientation once")
    src = read_source("core/src/bridge/objc_bridge.mm")
    at = src.index("if (embedded_ && !super && !stret && (!device_orientation_posted_ || begun_again) &&")
    body = src[at:at + 1500]
    check("the first listen schedules one post, for the session that asked",
          ('"beginGeneratingDeviceOrientationNotifications") == 0' in body,
           "isEqual:UIDeviceOrientationDidChangeNotification]" in body,
           "if (self_bridge->shut_down_) return;" in body,
           "device_orientation_owed_ = true;" in body and
           "self_bridge->payOwedOrientation();" in body),
          (True, True, True, True))
    pay = src[src.index("void ObjCBridge::payOwedOrientation() {"):]
    pay = pay[:pay.index("\n}")]
    check("...which is posted once, whoever comes to it first",
          (0 < pay.find("if (!device_orientation_owed_) return;")
             < pay.find("device_orientation_owed_ = false;")
             < pay.find("postNotificationName:UIDeviceOrientationDidChangeNotification"),
           src.count("postNotificationName:UIDeviceOrientationDidChangeNotification")),
          (True, 1))
    end = src[src.index("void ObjCBridge::tellTheOrientationTheLaunchAskedFor() {"):]
    end = end[:end.index("\n}")]
    runtime = read_source("core/host/guest_runtime.mm")
    settle = runtime[runtime.index("+ (void)layOutGuestWindows {"):]
    settle = settle[:settle.index("\n}")]
    check("...the end of the launch, once it is laid out and drawn, for a guest that observes it",
          ("device_orientation_observed_" in end and "payOwedOrientation();" in end,
           0 < settle.find("bridge->displayGuestWindows();")
             < settle.find("bridge->tellTheOrientationTheLaunchAskedFor();")),
          (True, True))
    check("...and both selectors reach the special cases",
          ('"beginGeneratingDeviceOrientationNotifications",' in src,
           '"addObserver:selector:name:object:",' in src), (True, True))


@tier("anywhere")
def check_a_protocol_as_a_receiver() -> None:
    """A send whose receiver is @protocol(Foo) rather than an object.

    @protocol(Foo) is the address of a protocol_t the guest's own image
    carries, and the word an object keeps its isa in is zero in every one of
    them -- libobjc fills that in when it reads the image and this side
    deliberately never does, because the record is a 32-bit layout the host
    runtime must not be handed. So messageable() said no and the send was
    refused, and a refused send ends the callback it was in.

    That can be the whole of a black screen. Muneris keeps the protocol a
    broadcast goes to in an ivar and retains it, and where +[Muneris
    application:didFinishLaunchingWithOptions:] is the first statement of the
    app's own delegate method, one retain ends that method before its view
    controller, its navigation controller, its -setRootViewController: and its
    -makeKeyAndVisible. An adopted window with nothing in it. The same store is
    reached from five lifecycle callbacks and ends every one.

    Reference counting is answered here rather than forwarded, because the
    caller stores what -retain returns and hands that same word to
    -conformsToProtocol: later, where readProtocolArg answers for the address.
    A host Protocol handed back instead would be a different word than the one
    the image carries.

    Guarded three ways, because every word about to be refused reaches this
    code and most of them really are guest bytes: a readable name where a
    protocol_t keeps one, the zero isa, and the size field -- the one field of
    the record that describes the structure rather than the declaration.
    Anything else keeps today's refusal, so this can only turn refusals into
    answers and never the other way about.
    """
    print("\na protocol as a receiver")
    src = read_source("core/src/bridge/objc_bridge.mm")
    check("a refused receiver is asked whether it is a protocol",
          "const ProtocolArg proto = readProtocolArg(recv_handle);" in src, True)
    check("...only with a name, a zero isa and a self-described size",
          "memory_.read<uint32_t>(recv_handle) == 0;" in src
          and "size == 40 || size == 44 || size == 48 || size == 52" in src, True)
    check("...reference counting answers with the guest's own word",
          "cpu.r[0] = itself ? recv_handle : (counted ? UINT32_MAX : 0u);" in src,
          True)
    check("...and everything else goes to a host Protocol of the same name",
          "if (!host) host = (Protocol*)hostProtocolForGuest(proto.guest, 0);" in src
          and "if (host) receiver = (id)host;" in src, True)
    # Made with what it incorporates, which conformsToProtocol: reads: a class
    # conforms to whatever its protocols conform to. Firebase's
    # FIRInstallations declares FIRInstallationsInstanceProvider <FIRLibrary>,
    # and with it registered empty FIRApp raised at launch.
    helper = src[src.index("void* ObjCBridge::hostProtocolForGuest(uint32_t entry, int depth) {"):]
    helper = helper[:helper.index("\n}\n")]
    check("...made with the protocols the guest's declaration incorporates, before it is registered",
          (helper.index("protocol_addProtocol(made, inner);") < helper.index("objc_registerProtocol(made);"),
           "memory_.read<uint32_t>(entry + 8)" in helper,
           "Protocol* p = (Protocol*)hostProtocolForGuest(entry, 0);" in src),
          (True, True, True))
    # The refusal has to still be there: this adds an answer ahead of it, it
    # does not replace it.
    check("...with the refusal still behind it",
          src.count("is guest bytes rather than an object, sending") >= 1, True)


@tier("local")
def check_a_missing_landscape_nib_falls_back() -> None:
    """A nib whose landscape twin the bundle does not have.

    OpenFeint builds its nib names by inserting "Landscape" -- the format
    string in the binary is literally "%@ControllerLandscape%@". A guest may
    ship most of those beside their portrait twins and leave one out, and the
    one left out can be the one its first screen asks for.

    -[NSBundle loadNibNamed:owner:options:] raises for a nib that is not there,
    and that raise ends the guest call it is in -- which can be the method that
    takes a panel down. Then the panel stays on the screen for ever and what is
    underneath it cannot be reached: its close button does nothing, every time.

    The name without "Landscape" is given instead, when that one is in the
    bundle and the asked-for one is not. What the guest then gets is its own
    screen laid out the other way round -- it comes up sideways in a landscape
    window, which is not pretty and is a great deal better than a modal the app
    can never dismiss.

    Narrow on purpose: only a name that contains "Landscape", only when the
    bundle does not have it, and only when stripping it names something the
    bundle does have.

    Settled since: the device asked for the landscape name too. OpenFeint's
    loader of that era asks for it, gets nil from iPhone OS 3, and asks for
    the portrait one itself -- see check_a_missing_nib_answers_nil.
    """
    print("\na missing landscape nib falls back")
    src = read_source("core/src/bridge/objc_bridge.mm")
    check("a missing landscape nib is answered with its portrait twin",
          'strcmp(sel_name, "loadNibNamed:owner:options:") == 0 &&' in src, True)
    check("...only when the bundle really does not have it",
          '![bundle pathForResource:name ofType:@"nib"]' in src
          and '[bundle pathForResource:plain ofType:@"nib"]' in src, True)
    check("...and only by taking the word out",
          '[name stringByReplacingOccurrencesOfString:@"Landscape"' in src, True)
    check("...with the selector in the special-case list",
          '        "loadNibNamed:owner:options:",' in src, True)

    # A bundle of the shape the rule is written for.
    staged = _staged("openfeint_nibs", "check_a_missing_landscape_nib_falls_back")
    if staged:
        app, known = staged[0].parent, staged[1]
        names = {p.name for p in app.glob("*.nib")}
        land = {n for n in names if "Landscape" in n}
        check("the guest really ships a landscape set", len(land) >= known["landscape_nibs_at_least"], True)
        check("...and really is missing the one its approval screen asks for",
              known["missing"] not in names
              and known["portrait"] in names, True)


@tier("local")
def check_a_missing_nib_answers_nil() -> None:
    """A nib the bundle does not have at all is answered nil, as iPhone OS 3 did.

    OpenFeint's controller loader of 2009-10 sends -loadNibNamed: for
    "<name>ControllerLandscapeOf" and then "<name>ControllerOf", with no
    existence check and no @catch, and builds "OF<name>Controller" in code
    only when both come back empty. Its tabbed dashboard has no nib, so the
    dashboard was two misses and then the class: nil twice on the phones it
    was written for, and a raise here that ended the tap that opened it.
    """
    print("\na missing nib answers nil")
    src = read_source("core/src/bridge/objc_bridge.mm")
    at = src.index('strcmp(sel_name, "loadNibNamed:owner:options:") == 0 &&')
    body = src[at:src.index('"initWithNibName:bundle:"', at)]
    check("a nib the bundle does not have is answered nil without UIKit",
          '![bundle pathForResource:name ofType:@"nib"] &&' in body
          and "![bundle pathForResource:name ofType:nil]" in body
          and "returnToGuest(interpreter, 0);" in body
          and "result.handled = true;" in body, True)
    check("...after the landscape twin has had its turn, and asking for the twin",
          body.index("cpu.r[2] = handleFor((void*)plain);")
          < body.index("name = plain;")
          < body.index("returnToGuest(interpreter, 0);"), True)

    # A guest of the shape the rule is written for: the loader's three names
    # are in the binary, the class is, and neither nib is in the bundle.
    staged = fixtures.app("openfeint_nibs")
    if staged is None:
        print("  \033[33mskip\033[0m no staged app plays openfeint_nibs")
    else:
        app = staged.parent
        exe = staged.read_bytes()
        check("the staged OpenFeint guest asks landscape, portrait, then the class",
              all(s in exe for s in (b"%@ControllerLandscape%@\0",
                                     b"%@Controller%@\0", b"%@%@Controller\0",
                                     b"OFTabbedDashboardController\0")), True)
        check("...and its bundle has no nib for the tabbed dashboard",
              [p.name for p in app.glob("TabbedDashboardController*.nib")], [])


@tier("anywhere")
def check_a_waited_perform_answers_the_workers_ui_sends() -> None:
    """The main thread's waitUntilDone:YES perform runs the worker's UI hops.

    A guest that starts its worker that way has the worker's every UI send wait
    ten seconds for a main thread that is waiting for it.
    """
    print("\na waited perform answers the worker's UI sends")
    src = read_source("core/src/bridge/objc_bridge.mm")
    i = src.index('strcmp(sel_name, "performSelector:onThread:withObject:waitUntilDone:") == 0 &&\n        [NSThread isMainThread]')
    arm = src[i:i + 2600]
    check("queued without waiting, waited for while the hops run",
          ("waitUntilDone:NO];" in arm,
           "runPendingMainHops();" in arm,
           "const LentTurn lent = lendGuestTurn();" in arm,
           "((NSThread*)thread).isFinished ||" in arm),
          (True, True, True, True))
    check("...and the job signals even when the perform raises",
          "} @finally {\n        dispatch_semaphore_signal(done_);" in src, True)


@tier("anywhere")
def check_an_invocation_send_leaves_nothing_in_the_guest_pool() -> None:
    """The invocation path's own signature and invocation are released on the
    way out, not autoreleased into the guest's pool.

    A guest thread may open one pool for good and send +[NSThread
    sleepForTimeInterval:0] hundreds of thousands of times a second; what each
    send left behind came to 15 GB of host heap in seventy seconds.
    """
    print("\nan invocation send leaves nothing in the guest pool")
    src = read_source("core/src/bridge/objc_bridge.mm")
    fn = src[src.index("BridgeResult ObjCBridge::msgSendInvocation("):]
    fn = fn[:fn.index("\n}\n")]
    check("signature and invocation are made in a pool of their own, retained, and released by a guard",
          ("[[NSMethodSignature signatureWithObjCTypes:plain.c_str()] retain]" in fn,
           "[[receiver methodSignatureForSelector:sel] retain]" in fn,
           "inv = [[NSInvocation invocationWithMethodSignature:sig] retain];" in fn,
           "} owned{sig, inv};" in fn,
           fn.index("@autoreleasepool {") < fn.index("[inv setTarget:receiver];"),
           "NSInvocation* inv = [NSInvocation invocationWithMethodSignature:sig];" in fn),
          (True, True, True, True, True, False))


@tier("anywhere")
def check_a_view_a_raise_came_out_of_is_kept() -> None:
    """A view a UIKit raise unwound through is kept for the process.

    UIKit's fallback trait environment is saved and restored around an update,
    and a raise skips the restore; a raise out of -endUpdates leaves a table
    view there, it is freed with the session, and the launcher's tab bar faults
    on it.
    """
    print("\na view a raise came out of is kept")
    src = read_source("core/src/bridge/objc_bridge.mm")
    helper = src[src.index("static void keepAfterRaise(id receiver) {"):]
    helper = helper[:helper.index("\n}\n")]
    # The libffi path in its own tail, and the NSInvocation path, the typed
    # struct call and a send the libffi path took over in the one they share.
    raised = src[src.index("BridgeResult ObjCBridge::hostSendRaised("):]
    raised = raised[:raised.index("\n}\n")]
    check("every send path keeps the receiver of a raise, if it is a view, on the main thread",
          (src.count("NSException* e = [raised autorelease];\n        keepAfterRaise(receiver);"),
           "    keepAfterRaise(receiver);\n" in raised,
           src.count("hostSendRaised(interpreter, "),
           "[receiver isKindOfClass:[UIView class]]" in helper,
           "[NSThread isMainThread]" in helper),
          (1, True, 3, True, True))


@tier("anywhere")
def check_an_initialised_mutable_data_is_the_guests() -> None:
    """-[NSMutableData initWithLength:] is built over guest memory for real.

    It sent -initWithBytesNoCopy:length:freeWhenDone:NO to the placeholder, and
    a mutable data does not keep that buffer: its storage was the host's,
    -mutableBytes answered a copy and -bytes refreshed the copy over what the
    guest had written. A guest that draws every texture into -mutableBytes and
    reads it back through -bytes uploads nothing but zeros.
    """
    print("\nan initialised mutable data is the guest's")
    src = read_source("core/src/bridge/objc_bridge.mm")
    i = src.index('(strcmp(sel_name, "initWithLength:") == 0 ||')
    arm = src[i:i + 2000]
    check("the placeholder's init answers an Ios32GuestData",
          ("if (receiverNativeClass() == placeholder) {" in arm,
           "built = [[Ios32GuestData alloc] initWithGuestBlock:addr" in arm,
           "length:by_length ? len : 0" in arm),
          (True, True, True))
    # GTM's HTML escaping (PlayHaven) writes through
    # -mutableBytes of +dataWithCapacity: before it sets a length; answered 0,
    # it wrote to the null page.
    gd = src[src.index("uint32_t ObjCBridge::guestData(void* data_v) {"):]
    gd = gd[:gd.index("\n}\n")]
    check("...and an empty one made with a capacity answers its block, not null",
          ("if (object_getClass(data) == guest_data && [(Ios32GuestData*)data ios32Room])\n"
           "            return [(Ios32GuestData*)data ios32GuestAddress];" in gd,
           gd.index("ios32Room]") < gd.index("const uint8_t* host_bytes"),
           src.count("[(Ios32GuestData*)built ios32SetRoom:len];"),
           src.count("[(Ios32GuestData*)built ios32SetRoom:want];"),
           "    _len = want;\n    _room = want;\n}" in src),
          (True, True, 1, 1, True))


@tier("anywhere")
def check_a_named_animation_callback_is_kept() -> None:
    """A selector the guest set, and this side used to erase.

    In the guest's day, naming a delegate was the whole of asking to be told
    how an animation ended: UIKit sent animationWillStart:context: and
    animationDidStop:finished:context: by those names. It no longer does, so
    setAnimationDelegate: fills them in -- and it filled them in
    unconditionally, including with NULL when the delegate did not implement
    them by name.

    A guest may set its own selector first and the delegate second. When its
    delegate has no animationDidStop:finished:context:, the arm set the
    did-stop selector to NULL and erased the one the guest had set one message
    earlier: the animation plays, and what was to follow it never begins -- for
    ever, and with nothing in the log to say so. A guest that sets the delegate
    first never shows it.

    So the fill-in happens only where the guest has not said what it wants. A
    block opens clean at +beginAnimations:context:, and an app that relies on
    by-name delivery names no selector, so its flags stay false and nothing
    about it changes.
    """
    print("\na named animation callback is kept")
    src = read_source("core/src/bridge/objc_bridge.mm")
    head = read_source("core/include/ios32/objc_bridge.h")
    check("what the guest named in this block is remembered",
          "bool anim_start_named_ = false;" in head
          and "bool anim_stop_named_ = false;" in head, True)
    check("...the block opens clean",
          'strcmp(sel_name, "beginAnimations:context:") == 0 &&' in src
          and "anim_start_named_ = anim_stop_named_ = false;" in src, True)
    check("...a selector the guest set is recorded",
          'anim_stop_named_ = cpu.r[2] != 0;' in src
          and 'anim_start_named_ = cpu.r[2] != 0;' in src, True)
    check("...and the fill-in is skipped where it was",
          "if (!anim_start_named_) {" in src and "if (!anim_stop_named_) {" in src,
          True)
    # Every selector an arm names has to be flagged, or the arm is dead.
    for sel in ("beginAnimations:context:", "setAnimationDidStopSelector:",
                "setAnimationWillStartSelector:"):
        check(f"...and {sel} is in the special-case list",
              f'        "{sel}",' in src, True)


@tier("local")
def check_what_the_era_allowed_of_a_pad(): 
    """A padding index that is out of range, which Foundation used to allow.

    -[NSString stringByPaddingToLength:withString:startingAtIndex:] raises "out
    of range padIndex" when the index is not inside the pad string. An app may
    pad with a string of one character and pass [self length] - 1, so that
    every receiver of two characters or more is out of range -- on its launch
    path, at every launch it ever had. Foundation of 2010 did not raise here;
    the app shipped.

    Clamped ahead of the send rather than answered from the raise, because both
    send paths reach the one place and neither can put the arguments back
    afterwards. Only when it would have raised: an index already inside the pad
    goes the ordinary way, and an empty pad string is left alone because
    Foundation raises for that too and nothing here knows what to answer
    instead.
    """
    print("\nwhat the era allowed of a pad")
    src = read_source("core/src/bridge/objc_bridge.mm")
    check("the padding index is clamped rather than raised on",
          'strcmp(sel_name,\n                   "stringByPaddingToLength:withString:startingAtIndex:") == 0'
          in src and "startingAtIndex:at % room]" in src, True)
    check("...only when it would have raised",
          "if (room && at >= room) {" in src, True)
    # Every arm of that block must name a selector the cached-selector list
    # knows, or the arm is dead -- which is what happened the first time this
    # was written.
    check("...and the selector is in the special-case list",
          '"stringByPaddingToLength:withString:startingAtIndex:",' in src, True)

    # A guest that does this. Read out of the image rather than trusted: the
    # whole justification is that the index cannot be in range.
    staged = _staged("one_character_pad", "check_what_the_era_allowed_of_a_pad")
    if staged:
        exe, known = staged
        import struct, sys
        sys.path.insert(0, str(ROOT / "tools"))
        from m32.macho import MachO
        m = MachO(exe.read_bytes(), str(exe))
        isa, flags, ptr, ln = struct.unpack("<IIII", m.read(known["pad_literal"], 16))
        check("...and the guest's pad string really is one character",
              ln == 1, True)


@tier("anywhere")
def check_an_uninitialised_controller_is_initialised() -> None:
    """A view controller sent something before any initialiser gets -init.

    Today's UIKit populates a controller's trait collection in -init and raises
    from -view without it. A guest may send -view to [UIViewController alloc]
    directly.
    """
    print("\nan uninitialised controller is initialised first")
    src = read_source("core/src/bridge/objc_bridge.mm")
    note = src[src.index("void ObjCBridge::noteFreshController(uint32_t word) {"):]
    note = note[:note.index("\n}\n")]
    body = src[src.index("BridgeResult ObjCBridge::msgSendBody("):]
    first = body[body.index("g_fresh_controllers.erase((const void*)receiver)") - 300:]
    first = first[:first.index("((id(*)(id, SEL))objc_msgSend)(receiver, @selector(init));") + 80]
    check("an alloc of a controller is noted and its first non-init send inits it",
          ("if (!super && (cs.flags & CachedSel::kAllocCall)) noteFreshController(cpu.r[0]);" in src,
           "classDescendsFrom(nativeClassOf(made), controller)" in note,
           "!(cs.flags & CachedSel::kInitFamily)) {" in first,
           "g_fresh_controllers.clear();" in src),
          (True, True, True, True))
    # Taken off only by UIKit's own designated initialisers, so a guest -init
    # that never calls up still gets one.
    check("...and only UIKit's designated initialisers take one off the record",
          ("SEL by_nib = @selector(initWithNibName:bundle:);" in src,
           "SEL by_coder = @selector(initWithCoder:);" in src,
           src.count("freshControllerInitialised((__bridge const void*)self);")),
          (True, True, 2))


@tier("anywhere")
def check_the_device_orientation_is_unknown_once_ended() -> None:
    """-[UIDevice orientation] is Unknown once the guest has ended its notifications.

    A guest may begin them for its intro film and end them when it finishes;
    answered with a landscape after that, its first frame turns an engine that
    does not exist yet.
    """
    print("\nthe device orientation is unknown once the guest has ended it")
    src = read_source("core/src/bridge/objc_bridge.mm")
    check("begins and ends are counted, and an ended count answers Unknown",
          ("++device_orientation_begun_;" in src,
           "--device_orientation_begun_ == 0) {" in src,
           "say = device_orientation_ended_ ? UIDeviceOrientationUnknown\n" in src,
           ": (UIDeviceOrientation)deviceToldAsItIs();" in src,
           '"endGeneratingDeviceOrientationNotifications",' in src),
          (True, True, True, True, True))
    check("...and a begin after the end posts the change again, as the device's first reading would",
          ("begun_again = device_orientation_ended_;" in src,
           "(!device_orientation_posted_ || begun_again) &&" in src,
           src.index("begun_again = device_orientation_ended_;") < src.index("device_orientation_ended_ = false;")),
          (True, True, True))


@tier("anywhere")
def check_a_tables_data_source_is_the_guests() -> None:
    """A guest asking a table for its data source gets the one it gave.

    Today's UITableView can answer -dataSource with a _UIFilteredDataSource of
    its own, and a guest's cells send selectors of the guest's own to what they
    are answered. What the rule answers is run on Mac Catalyst's UIKit in
    objc_standins.py's check_a_tables_data_source_is_the_one_behind_uikits_stand_in;
    this holds that the arms ask it, and only of what is not the guest's.
    """
    print("\na table's data source is the guest's")
    src = read_source("core/src/bridge/objc_bridge.mm")
    arm = src[src.index('if (!super && !stret && strcmp(sel_name, "dataSource") == 0 &&'):]
    arm = arm[:arm.index("return result;")]
    noted = src[src.index('if (!super && !stret && strcmp(sel_name, "setDataSource:") == 0 &&'):]
    noted = noted[:noted.index("\n        }\n")]
    check("what the guest gives is noted on the table, by address alone, and the send goes on",
          ("objc_setAssociatedObject((id)receiver, &kIos32GuestDataSource, (id)objectFor(cpu.r[2]),"
           in noted, "OBJC_ASSOCIATION_ASSIGN" in noted, "result.handled" in noted),
          (True, True, False))
    check("...and what the table answers is looked behind, unless it is the guest's own object",
          ("guests = isSynthesisedClass((const void*)c);" in arm,
           "id behind = guests ? given" in arm and "Ios32DataSourceBehind(" in arm,
           "objc_getAssociatedObject((id)receiver, &kIos32GuestDataSource)" in arm,
           "return messageable((const void*)o);" in arm,
           '"_UIFiltered"' in src, "class_copyIvarList(c, &n);" in arm),
          (True, True, True, True, False, False))


@tier("anywhere")
def check_a_mutable_string_from_guest_bytes_is_mutable() -> None:
    """-[NSMutableString initWithBytesNoCopy:...] answers a string that can be edited."""
    print("\na mutable string from guest bytes is mutable")
    src = read_source("core/src/bridge/objc_bridge.mm")
    check("an NSMutableString placeholder is answered with a mutable copy",
          ("const bool mutable_wanted =" in src,
           "built = [[NSMutableString alloc] initWithBytes:bytes" in src),
          (True, True))


@tier("anywhere")
def check_a_dash_pattern_crosses_at_the_guests_width() -> None:
    """UIBezierPath's dash pattern is an array of CGFloats, four bytes each in the guest."""
    print("\na dash pattern crosses at the guest's width")
    src = read_source("core/src/bridge/objc_bridge.mm")
    arm = src[src.index('(strcmp(sel_name, "setLineDash:count:phase:") == 0 ||'):]
    arm = arm[:arm.index("#endif")]
    check("set widens each length and get narrows them back",
          ("wide[i] = memory_.read<float>(pattern + static_cast<uint32_t>(i) * 4);" in arm,
           "memory_.write<float>(pattern + static_cast<uint32_t>(i) * 4," in arm,
           "if (count_at) memory_.write<uint32_t>(count_at, static_cast<uint32_t>(n));" in arm),
          (True, True, True))


@tier("anywhere")
def check_a_main_thread_perform_wait_is_bounded() -> None:
    """The main thread's wait for a guest thread's perform gives up after half a minute.

    A guest's renderer thread may never take the perform after a restart, and
    without a bound the main thread waits for the rest of the crawl.
    """
    print("\na main thread perform wait is bounded")
    src = read_source("core/src/bridge/objc_bridge.mm")
    arm = src[src.index("Ios32ThreadPerform* job = [[Ios32ThreadPerform alloc] init];"):]
    arm = arm[:arm.index("regainGuestTurn(lent);")]
    check("the loop leaves after 30 s with a line that says so",
          ("if (-[began timeIntervalSinceNow] > 30.0) {" in arm,
           "the main thread goes on without it" in arm),
          (True, True))


@tier("anywhere")
def check_a_plain_container_performs_on_guest_objects() -> None:
    """-makeObjectsPerformSelector: on a null-callbacks container sends to each guest object.

    A maps SDK keeps a GMSVectorMapView's observers in a CFSet made with null
    callbacks; the host messaged the guest words themselves.
    """
    print("\na plain container performs on guest objects")
    src = read_source("core/src/bridge/objc_bridge.mm")
    arm = src[src.index("if (!super && !stret && holdsPlainPointers((const void*)receiver) &&"):]
    arm = arm[:arm.index("// A table's data source is the object the guest gave it.")]
    check("each word becomes the object it names before the send, outside the bridge",
          ("CFSetGetValues((CFSetRef)cf, words.data());" in arm,
           "CFArrayGetValues((CFArrayRef)cf, CFRangeMake(0, n), words.data());" in arm,
           "id obj = each ? (id)objectFor(g) : nil;" in arm,
           "HostCall out(*this);" in arm),
          (True, True, True, True))
    names = src[src.index("static bool msgSendSpecialName(const char* n) {"):][:6000]
    check("...and both selectors reach the special arms",
          ('"makeObjectsPerformSelector:",' in names,
           '"makeObjectsPerformSelector:withObject:",' in names),
          (True, True))


@tier("anywhere")
def check_a_block_runs_the_guests_category_on_itself() -> None:
    """A guest category method sent to a guest block literal runs with the literal as self.

    cocos2d sends -performBlockOnThread:withObject:waitUntilDone: to the block
    it runs; refused as "guest bytes", that is a main loop refused every frame.
    Anything else goes to the host block the literal stands for.
    """
    print("\na block runs the guest's category on itself")
    src = read_source("core/src/bridge/objc_bridge.mm")
    i = src.index("// Anything else the guest sends a block is a method it added to")
    arm = src[i:src.index("if (!receiverIsObject()) {", i)]
    check("a guest IMP found from __NSGlobalBlock__ up is entered as is; otherwise the host block",
          ("static Class const global_block = ios32::globalBlockClass();" in arm,
           "auto it = guest_imps_.find({(const void*)c, (const void*)sel});" in arm,
           "cpu.pc() = it->second & ~1u;" in arm,
           "if (void* host_block = blockFor(recv_handle, sel_name, /*hold=*/true))\n"
           "                receiver = (id)host_block;" in arm),
          (True, True, True, True))


@tier("anywhere")
def check_a_guest_string_goes_over_as_a_host_copy() -> None:
    """A Swift runtime string handed to the host goes as a host copy.

    An NSURL keeps the Swift string storage it was made from; CFNetwork asks
    its scheme on a dispatch worker, -length is declined there and answered 0,
    and the substring raises out of the launcher. An app's own NSString
    subclass keeps its identity.
    """
    print("\na guest string goes over as a host copy")
    src = read_source("core/src/bridge/objc_bridge.mm")
    i = src.index("// A Swift String's native storage goes over as a host copy of")
    arm = src[i:i + 2500]
    runtime = src[src.index("bool ObjCBridge::isSwiftRuntimeClass(const void* cls) const {"):]
    runtime = runtime[:runtime.index("\n}\n")]
    check("immutable Swift runtime strings only, copied and released after the send",
          ("isSynthesisedClass((const void*)oc) && classDescendsFrom((const void*)oc, ns_string) &&" in arm,
           "!classDescendsFrom((const void*)oc, ns_mutable_string) &&" in arm,
           "isSwiftRuntimeClass((const void*)oc)) {" in arm,
           "if (id copy = [[NSString alloc] initWithString:(NSString*)o]) {" in arm,
           "string_copies.objects.push_back(copy);" in arm,
           "for (id o : objects) [o release];" in src),
          (True, True, True, True, True, True))
    check("a Swift runtime class is one a libswift image holds, or descends from one",
          ("c = class_getSuperclass(c)" in runtime,
           "own->second < kLibraryBase) continue;" in runtime,
           'lib->installName().compare(0, 8, "libswift") == 0' in runtime),
          (True, True, True))


@tier("anywhere")
def check_an_app_group_has_a_container() -> None:
    """containerURLForSecurityApplicationGroupIdentifier: answers a directory.

    The guest was entitled to its group and the launcher is entitled to none; a
    Core Data store that lives in the group container raises on a nil URL.
    """
    print("\nan app group has a container")
    src = read_source("core/src/bridge/objc_bridge.mm")
    arm = src[src.index('strcmp(sel_name, "containerURLForSecurityApplicationGroupIdentifier:") == 0'):]
    arm = arm[:arm.index("result.handled = true;")]
    check("the group gets Library/AppGroup/<identifier> in the guest's container, made on asking",
          ('stringByAppendingPathComponent:@"Library/AppGroup"]' in arm,
           "createDirectoryAtPath:dir" in arm,
           "[group rangeOfString:@\"/\"].location == NSNotFound" in arm,
           "[NSURL fileURLWithPath:dir isDirectory:YES]" in arm),
          (True, True, True, True))


@tier("anywhere")
def check_a_persistent_container_finds_the_guests_model() -> None:
    """NSPersistentContainer by name looks in the guest's bundle.

    It finds its model the way mergedModelFromBundles:nil does, in the main
    bundle -- the launcher's. The container then comes back nil, and an
    NSFetchedResultsController raises on the nil context.
    """
    print("\na persistent container finds the guest's model")
    src = read_source("core/src/bridge/objc_bridge.mm")
    arm = src[src.index('strcmp(sel_name, "persistentContainerWithName:") == 0)) {'):]
    arm = arm[:arm.index("// Counted, for -[UIDevice orientation] below.")]
    check("the guest bundle's .momd or .mom goes to initWithName:managedObjectModel:",
          ('url = [b URLForResource:name withExtension:@"momd"]' in arm,
           '?: [b URLForResource:name withExtension:@"mom"];' in arm,
           'sel_registerName("initWithName:managedObjectModel:")' in arm),
          (True, True, True))


@tier("anywhere")
def check_a_guest_root_over_its_own_view_appears() -> None:
    """A root the guest set over a view it had already put in the window.

    An app that ran on iOS 3 and 4 alike adds its controller's view to the
    window and then sets the same controller as the window's root. Done after
    -makeKeyAndVisible, the window is on the screen, and UIKit takes the
    assignment for a move: two -viewWillAppear:s, "Unbalanced calls to
    begin/end appearance transitions", and no -viewDidAppear: -- so whatever
    the guest starts only from there never starts. The bridge closes the cycle
    the way adoptGuestRoots does for a root it adopts in that state: one
    balanced pair a turn later.
    """
    print("\na guest root over its own view")
    src = read_source("core/src/bridge/objc_bridge.mm")
    head = ('strcmp(sel_name, "setRootViewController:") == 0 && receiver &&\n'
            '        std::find(guest_windows_.begin(), guest_windows_.end(),')
    arm = src[src.index(head):]
    arm = arm[:arm.index("\n    }\n")]
    check("only a shown window whose child is already that view",
          "moved = !window.hidden && controller.isViewLoaded &&\n"
          "                            controller.view.superview == window &&\n"
          "                            window.rootViewController != controller;"
          in arm, True)
    pair = arm[arm.index("dispatch_async(dispatch_get_main_queue(), ^{"):]
    check("...a turn later, on a live session, while it is still the root",
          pair.index("if (self_bridge->shut_down_) return;")
          < pair.index("window.rootViewController != controller")
          < pair.index("[controller beginAppearanceTransition:YES animated:NO];"),
          True)
    check("...and as a balanced pair",
          "[controller beginAppearanceTransition:YES animated:NO];\n"
          "                    [controller endAppearanceTransition];" in pair, True)
    # And a root UIKit told it will appear and never that it did, which is
    # what a visible nib window's root became once UIKit wrapped it for an
    # iPad: closed with the same pair, a quarter of a second on, only if the
    # trampoline saw -viewWillAppear: and nothing after it, and named by its
    # address so that no block holds a guest's controller past its session.
    stuck = arm[arm.index("dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 4),"):]
    # The pair made a turn later for a root over its own view too: UIKit now and
    # then let it pass without a word, and the game never started.
    check("every root is looked at again, the one the pair was made for among them",
          "            }\n            if (messageable(vc) && [vc isKindOfClass:[UIViewController class]]) {\n"
          in arm[arm.index("if (moved) {"):arm.index("dispatch_after(")], True)
    check("a root left appearing is completed once UIKit has had its chance",
          ("if (!self_bridge->appearing_.count(wanted)) return;" in stuck,
           "UIViewController* controller = window.rootViewController;" in stuck,
           "[controller beginAppearanceTransition:YES animated:NO];\n"
           "                    [controller endAppearanceTransition];" in stuck),
          (True, True, True))
    check("...and one UIKit still leaves appearing is sent -viewDidAppear: here, once",
          "if (self_bridge->appearing_.count(wanted)) {" in stuck
          and "[controller viewDidAppear:NO];" in stuck, True)
    tramp = read_source("core/src/bridge/objc_bridge/trampoline_call.mm")
    note = src[src.index("void ObjCBridge::noteAppearanceCall("):]
    note = note[:note.index("\n}\n")]
    check("...as the trampoline hears it: will-appear opens, did-appear, a disappearance or dealloc closes",
          ("b->noteAppearanceCall(self_obj, t->selector);" in tramp,
           'if (selector == "viewWillAppear:") {' in note,
           'selector == "viewWillDisappear:" || selector == "viewDidDisappear:" ||\n'
           '               selector == "dealloc") {\n        appearing_.erase(controller);' in note),
          (True, True, True))


@tier("anywhere")
def check_system_ui_in_a_guest_session() -> None:
    """Four faults of system interface inside a guest, from one phone session.

    - A store's back button at the top left was gone and still took the tap.
      It is a plain -initWithTitle:style:target:action: item, and the
      sweep hid the shared glass behind every item; on iOS 27 a plain title or
      an image is drawn as part of that glass, so hiding it hides them.
      Measured in that bar: a plain title and an image vanish, a done-style
      title survives, and all of them show with the glass left on.
    - A guest's panel crashed the launcher when it closed. Its -dealloc fills
      its labels in again, the description text view schedules a selection
      update, and that update walked up into the panel's recycled block --
      because UIKit's own -dealloc never runs for an instance of a
      synthesised class, so nothing took its subviews out.
    - The mail composer's Cancel sheet showed and took no touch. The
      composer is moved to the dialogue window now, with the share sheet and
      the alerts, and the guest's own dismissal is sent on to it.
    - The first WKWebView in the process reserved two gigabytes of address
      space for good, after which the next heavy app's image could not be
      mapped on the phone.
    """
    print("\nsystem interface in a guest session")
    chrome = read_source("ios32/GuestChrome.swift")
    items = chrome[chrome.index("private static func settleItems("):]
    items = items[:items.index("\n    }\n")]
    check("only an item with a view of its own loses the shared glass",
          "item.hidesSharedBackground = item.customView != nil" in items
          and "item.hidesSharedBackground = true" not in items, True)

    src = read_source("core/src/bridge/objc_bridge.mm")
    detach = src[src.index("static void detachGuestViewForTeardown(id self) {"):]
    detach = detach[:detach.index("\n}\n")]
    check("a guest view's subviews are taken out before its block is recycled",
          ("removeFromSuperview" in detach, "setDelegate:nil" in detach),
          (True, True))
    dealloc = src[src.index("void guestDealloc(id self, SEL cmd) {"):]
    dealloc = dealloc[:dealloc.index("\n}\n")]
    check("...on guestDealloc's own teardown",
          dealloc.index("detachGuestViewForTeardown(self);")
          < dealloc.index("objc_destructInstance(self);"), True)
    sup = src[src.index("// `[super dealloc]` from a guest class would reach NSObject's dealloc"):]
    sup = sup[:sup.index("not_super_dealloc:")]
    check("...and on the [super dealloc] path",
          sup.index("detachGuestViewForTeardown(receiver);")
          < sup.index("objc_destructInstance(receiver);"), True)
    # And a controller's view lets go of the controller: -[UIViewController
    # dealloc] is what clears the view's pointer back, and it never runs here.
    # A guest took its view out of the window in its own -dealloc and UIKit
    # took a weak reference to the dying controller.
    back = src[src.index("static void detachControllerFromItsView(id vc) {"):]
    back = back[:back.index("\n}\n")]
    check("a dying guest controller's view stops naming it",
          ('class_getInstanceVariable(view_class, "_viewDelegate")' in back,
           "object_setIvar(view, back, nil)" in back,
           "@selector(viewIfLoaded)" in back and "@selector(view)" not in back),
          (True, True, True))
    # And the controllers below it stop naming it too: a guest navigation
    # controller went back to the heap with a live child whose
    # _parentViewController still named it, and UIKit climbed to it for the
    # child's window when the launcher laid the child out. The ivar names are
    # UIKit's own (read with class_getInstanceVariable on Mac Catalyst).
    kids = src[src.index("static void detachControllerFromItsChildren(id vc, Class vc_class) {"):]
    kids = kids[:kids.index("\n}\n")]
    check("...and its children and presented controllers stop naming it",
          ('class_getInstanceVariable(vc_class, "_parentViewController")' in kids,
           'class_getInstanceVariable(vc_class, "_parentModalViewController")' in kids,
           'class_getInstanceVariable(vc_class, "_childModalViewControllers")' in kids,
           "@selector(childViewControllers)" in kids,
           "if (object_getIvar(below, slot) == vc) object_setIvar(below, slot, nil);" in kids,
           "detachControllerFromItsChildren(vc, vc_class);" in back),
          (True,) * 6)
    check("...on every teardown path, and before a guest -dealloc runs",
          ("detachControllerFromItsView(self);" in detach,
           "if (in_dealloc) detachControllerFromItsView(self_obj);" in src),
          (True, True))
    # ...and when the session has ended and the guest's -dealloc is refused:
    # a guest released a controller in applicationWillTerminate:,
    # and the window's teardown moved its view into weak_register_no_lock.
    gone = src[src.index("if (b && (b->isShutDown() || b->isDead())) {"):]
    gone = gone[:gone.index("const uint64_t n = b->refusedAfterDeath();")]
    check("...and when the session has ended and the -dealloc is refused",
          'if (self_obj && t->selector == "dealloc") detachControllerFromItsView((id)self_obj);'
          in gone, True)

    # The composers are the first of the host's screens Ios32SideOf names,
    # whatever IOS32_HOST_SCREENS says, and the arm moves what it names with
    # Ios32MoveFromTheGuest, which keeps the guest's controller on it; what
    # the rest of the list does is check_a_host_screen_goes_up_on_the_hosts_side's.
    side = src[src.index("static Ios32ScreenSide Ios32SideOf(Class cls, UIViewController* vc) {"):]
    side = side[:side.find("    for (const char* name : kIos32HostScreenClasses) {")]
    arm = src[src.index("const Ios32ScreenSide side =\n"):]
    arm = arm[:arm.index("// What the screen then needs")]
    move = src[src.index("static void Ios32MoveFromTheGuest(UIViewController* shown, id from, "):]
    move = move[:move.index("\n}\n")]
    # Named before the switch is asked, whatever it says.
    check("the composers go up in the dialogue window",
          ('"MFMailComposeViewController"' in side,
           '"MFMessageComposeViewController"' in side,
           0 <= side.find("return kIos32AHostScreen;")
           < side.find("if (!Ios32HostScreensWanted()) return kIos32TheGuestsOwn;"),
           "Ios32MoveFromTheGuest(vc, (id)receiver, host, sel_name);" in arm,
           0 <= move.find("objc_setAssociatedObject(shown, &kIos32MovedFrom, from, "
                          "OBJC_ASSOCIATION_ASSIGN);")
           < move.find("if (!Ios32HostScreensWanted()) return;")),
          (True, True, True, True, True))
    dismiss = src[src.index("// The dismissal, and the question, for a screen of the host's that was"):]
    dismiss = dismiss[:dismiss.index("// A modal from 2011 covered the screen.")]
    check("...and the guest's dismissal reaches them there",
          all(k in dismiss for k in ('"dismissModalViewControllerAnimated:"',
                                     '"dismissViewControllerAnimated:completion:"',
                                     '"modalViewController"',
                                     '"presentedViewController"',
                                     "Ios32ScreenMovedFrom(receiver, &now)")), True)
    gate = src[src.index("static bool msgSendSpecialName(const char* n) {"):]
    gate = gate[:gate.index("};")]
    check("...through the special-case gate",
          all(f'"{k}"' in gate for k in ("dismissModalViewControllerAnimated:",
                                          "dismissViewControllerAnimated:completion:",
                                          "modalViewController",
                                          "presentedViewController")), True)

    rt = read_source("core/host/guest_runtime.mm")
    ctor = rt[rt.index("__attribute__((constructor)) static void keepWebKitsReservationsSmall() {"):]
    ctor = ctor[:ctor.index("\n}\n")]
    check("WebKit and JavaScriptCore start small, unless told otherwise from outside",
          ('setenv("Malloc", "1", 0);' in ctor, 'setenv("JSC_useJIT", "0", 0);' in ctor),
          (True, True))
    # The Structure heap: two gigabytes on an arm64e phone, which the simulator
    # never shows, and JavaScriptCore asserts the size it is given is a power of
    # two -- a value that is not would end the process at the first web view.
    heap = re.search(r'setenv\("JSC_structureHeapSizeInKB", "(\d+)", 0\);', ctor)
    kb = int(heap.group(1)) if heap else 0
    check("...its Structure heap the 512 MB every device but an arm64e phone gets",
          (kb, kb > 0 and kb & (kb - 1) == 0), (512 * 1024, True))
    # And the process is let have more of it. An arm64e phone gave the
    # launcher 8.6 GB to map in, four of them the guest's window, and a run of
    # six apps used the rest up; with the entitlement the kernel lifts the
    # limit instead. Every configuration, because a Release archive is what a
    # tester gets -- and Release-JIT, the build with the JIT, is Release.
    import plistlib
    ents = (ROOT / "ios32/ios32.entitlements").read_bytes()
    check("the launcher asks for the extended address space",
          plistlib.loads(ents).get("com.apple.developer.kernel.extended-virtual-addressing"),
          True)
    proj = (ROOT / "ios32.xcodeproj/project.pbxproj").read_text()
    check("...in Debug, in Release and in Release-JIT, and not as a resource of the synchronised folder",
          (proj.count("CODE_SIGN_ENTITLEMENTS = ios32/ios32.entitlements;"),
           "\t\t\t\tios32.entitlements,\n" in proj), (3, True))


@tier("anywhere")
def check_a_token_is_its_object_behind_a_void_pointer() -> None:
    """A handle the guest passes where the encoding says `void *`.

    CFTypeRef encodes as `^v`, and -[CATextLayer setFont:] takes one. The '^'
    argument translated every word as an address in the guest window, so a
    handle -- which nothing is ever mapped at -- reached QuartzCore as base +
    handle, and CFEqual took an alignment fault reading it: one `textLayer.font
    = [font fontName]` ended the session. The object goes instead, on both send
    paths and into a guest-built invocation; and since a `void *` is also every
    context pointer, whatever went out as an object comes back as the same
    token, on every road back.
    """
    print("\na token behind a void pointer")
    src = read_source("core/src/bridge/objc_bridge.mm")
    head = read_source("core/include/ios32/objc_bridge.h")
    check("the table can be asked for a handle without making one",
          ("uint32_t existingHandleFor(const void* obj) const;" in head,
           "uint32_t ObjCBridge::existingHandleFor(const void* obj) const {" in src),
          (True, True))
    body = src[src.index("uint32_t ObjCBridge::existingHandleFor(const void* obj) const {"):]
    body = body[:body.index("\n}\n")]
    check("...and it only looks", ("handles_.find(" in body, "emplace" in body,
                                   "push_back" in body), (True, False, False))

    ffi = src[src.index("} else if (t.is_pointer && (isHandle(static_cast<uint32_t>(raw)) ||"):]
    ffi = ffi[:ffi.index("} else if (t.is_pointer) {")]
    check("a handle in a '^' argument is the object it stands for",
          "objectFor(g)" in ffi, True)
    check("...and a dead one keeps the old translation",
          "memory_.host(g)" in ffi, True)
    # And a constant string the image carries, handed to
    # -[CATextLayer setFont:]: the layer kept the window address as its font
    # and the next -setFont: died comparing against it in CFEqual.
    check("...and so is a constant string of the image's",
          "image_objects_.count(static_cast<uint32_t>(raw))" in src[
              src.index("} else if (t.is_pointer && (isHandle("):][:200], True)
    inv = src[src.index("        if (t.is_pointer) {\n            uint32_t g = nextWord();"):]
    inv = inv[:inv.index("continue;")]
    check("...on the invocation path too", "objectFor(g)" in inv, True)
    setarg = src[src.index("cell = word ? reinterpret_cast<uint64_t>(memory_.host(word))"):]
    setarg = setarg[:setarg.index("} else if (t.guest_size == 8) {")]
    check("...and into an invocation the guest built", "objectFor(word)" in setarg, True)

    tramp = src[src.index("            // Except a pointer that still lies inside the guest window"):]
    tramp = tramp[:tramp.index("if (a.is_float) {")]
    check("a token comes back to a callback as the token",
          "b->existingHandleFor(p)" in tramp, True)
    ret = src[src.index("    } else if (ret.is_pointer &&\n"):]
    ret = ret[:ret.index("    } else if (ret.is_pointer) {")]
    check("...and as a return value", "existingHandleFor(" in ret, True)
    invret = src[src.index("    } else if (*ret_enc == '*') {"):]
    invret = invret[:invret.index("} else if (ret_size >= 8 && (*ret_enc == 'q'")]
    check("...and as an invocation's return value", "existingHandleFor(" in invret, True)
    getarg = src[src.index("                    } else if (t.is_pointer &&\n                               existingHandleFor("):]
    getarg = getarg[:getarg.index("memory_.write<uint32_t>(gptr, word);")]
    check("...and out of an invocation the guest reads", "existingHandleFor(" in getarg, True)


@tier("anywhere")
def check_the_compat_survey() -> None:
    """The compatibility survey: what it may do to a guest, and what it may not.

    tools/compat/ walks a few hundred apps with nobody watching, which is the
    one setting where a harness that does something it should not is not
    noticed until it has done it to all of them. So the rules are held here
    rather than trusted to a comment.
    """
    print("\ncompatibility survey")
    crawler = read_source("ios32/GuestCrawler.swift")
    touch = read_source("ios32/CrawlTouch.m")
    model = read_source("ios32/LauncherModel.swift")
    objc = read_source("core/src/bridge/objc_bridge.mm")
    # Only when asked, and only through the autolaunch: a launcher started by a
    # person never walks anything.
    # Twice in it: when the app says it is up, and 45 seconds in for an app
    # that never says so. Every start is under the IOS32_CRAWL guard, and all
    # of them are inside autolaunch.
    auto = model[model.index("func autolaunch("):]
    auto = auto[:auto.index("\n    func ", 1)]
    check("the crawl runs only under IOS32_CRAWL, from the autolaunch",
          'ProcessInfo.processInfo.environment["IOS32_CRAWL"]' in crawler
          and model.count("GuestCrawler.start(") == auto.count("GuestCrawler.start(") == 2
          and auto.count("if let spec = GuestCrawler.requested {") == 2, True)
    # Reading a guest view is what UIKit does on every layout pass; setting
    # one from outside a turn sends the guest's delegate methods from nowhere,
    # and a scroll view's delegate crashed of it. Every change goes in as a
    # press.
    setters = [s for s in ("setContentOffset", ".contentOffset =", ".isHidden =",
                           ".frame =", ".text =", ".alpha =", "setValue(")
               if s in crawler]
    check("...and changes nothing in a guest view but by pressing it", setters, [])
    # Money and data are not pressed, whatever the button is called.
    check("...never presses what buys or deletes",
          "!Self.dangerous($0.label)" in crawler
          and "購入" in crawler and "削除" in crawler, True)
    # Nor what quits: a quit button and a terms alert's Decline both call
    # exit(0), which ends the walk rather than the screen. The pattern is
    # read out of the source and asked, ICU and re agreeing on what it uses;
    # the anchors keep 編集終了, "Exit Tutorial" and "Decline All".
    body = crawler[crawler.index("private static let destructive = try! NSRegularExpression("):]
    body = body[:body.index("options:")]
    body = "\n".join(line.split("//")[0] for line in body.splitlines())
    destructive = re.compile("".join(re.findall(r'"((?:[^"\\]|\\.)*)"', body)).replace("\\\\", "\\"), re.I)
    stops = ["終了", "ゲームを終了", "出る", "Quit", "Exit Game", "Decline", "DISAGREE",
             "I Disagree", "Don't Agree", "同意しない", "購入する", "Forgot your password?", "忘れた？"]
    goes = ["Forgotten Hills", "忘れた森", "編集終了", "Exit Tutorial", "外に出る", "Agree", "I Agree", "同意する", "OK",
            "Decline All", "Start"]
    check("...nor what quits the app, a terms alert's Decline among them",
          ([s for s in stops if not destructive.search(s)],
           [g for g in goes if destructive.search(g)]), ([], []))
    # A real touch is built only from pieces that are there, and says which
    # are not instead of crashing on the first one a new iOS moved.
    check("...makes a real touch only from private pieces it has asked for",
          "if (!NSThread.isMainThread || !window || [self missingPieces].count) return NO;"
          in touch and "_setLocationInWindow:resetPrevious:" in touch, True)
    # The App Store and Safari would put another app in front of the walk.
    check("...and opens no URL outside the app while it walks",
          'static const bool crawling = getenv("IOS32_CRAWL") != nullptr;' in objc
          and "crawl: openURL: %@ refused" in objc, True)
    # One reading of what the bridges answer, shared by the census and the
    # survey: two copies would disagree the first time one was fixed.
    survey = read_source("tools/compat/static_survey.py")
    census_src = read_source("tools/census.py")
    check("the static survey asks census.py's own filter",
          "answers = census.Answers()" in survey
          and "answers.missing(bundle)" in survey
          and "answers = Answers()" in census_src
          and "missing = answers.missing(app)" in census_src, True)
    # A launch that began and never let the crawl start is cut, rather than
    # waited out for the boot timeout's quarter of an hour; the boot timeout
    # is for conversion, which is over once the guest's bundle line is out.
    driver = read_source("tools/compat/crawl.py")
    check("...a launch that began and never let the crawl start is called hung",
          '"ios32: guest bundle is " in log.read_text(errors="replace")' in driver
          and 'end = "hung-at-launch"' in driver
          and '"--launch-timeout", type=float, default=240' in driver, True)
    # The driver never stages two apps the launcher would confuse.
    sys.path.insert(0, str(ROOT))
    from tools.compat.crawl import batches  # noqa: PLC0415
    from tools.compat.corpus import App  # noqa: PLC0415

    def app(key, ident, path):
        return App(key=key, path=path, source=path, identifier=ident, name=key,
                   version="1", executable="x")
    groups = batches([app("a", "jp.x", "/c/A.app"), app("b", "jp.x", "/c/B.app"),
                      app("c", "jp.y", "/d/A.app"), app("d", "jp.z", "/d/D.app")], 10)
    check("...and its batches never hold two apps one identifier or name could mean",
          [[a.key for a in g] for g in groups], [["a", "d"], ["b", "c"]])
    # A launch can carry the launcher's command line: an app that reads the
    # language and gives up on one it does not ship is run in another with
    # -AppleLanguages, without changing anything the next app would see.
    import tools.compat.crawl as _crawl  # noqa: PLC0415
    seen_argv: list[list[str]] = []

    class _Done:
        stdout = "jp.example: 4242\n"

    def _fake_run(argv, **_kw):
        seen_argv.append(list(argv))
        return _Done()
    _sim = _crawl.Simctl("U", run=_fake_run)
    pids = (_sim.launch("jp.host", {"K": "V"}, ["-AppleLanguages", "(en)"]),
            _sim.launch("jp.host", {}))
    check("...and a launch passes its arguments after the app, and none when there are none",
          (pids, [a[-3:] for a in seen_argv]),
          ((4242, 4242), [["jp.host", "-AppleLanguages", "(en)"],
                          ["--terminate-running-process", "U", "jp.host"]]))
    check("...and the driver hands --launch-arg to the launch",
          ('ap.add_argument("--launch-arg", action="append", default=[],' in driver,
           '}, args.launch_arg)' in driver), (True, True))
    # And a corpus's folder of turned-away archives is not looked in.
    import plistlib as _plist
    import tempfile as _tmp
    from tools.compat.corpus import discover  # noqa: PLC0415
    with _tmp.TemporaryDirectory() as d:
        root = Path(d)
        for where in ("A.app", "invalid/B.app"):
            bundle = root / where
            bundle.mkdir(parents=True)
            (bundle / "Info.plist").write_bytes(_plist.dumps(
                {"CFBundleIdentifier": "jp." + bundle.stem, "CFBundleExecutable": "x"}))
            (bundle / "x").write_bytes(b"")
        found = discover([root], root / "cache", [root / "invalid"])
    check("...and a folder of rejected archives can be left out of the corpus",
          [a.identifier for a in found], ["jp.A"])
    # An .ipa is read where it is. The first corpus is 13 GB of archives on a
    # USB drive and this Mac has a few gigabytes free, so the static questions
    # get a scratch copy of the binaries alone, gone when they are answered.
    import zipfile as _zip
    from tools.compat.corpus import materialized  # noqa: PLC0415
    with _tmp.TemporaryDirectory() as d:
        root = Path(d)
        ipa = root / "corpus" / "One.ipa"
        ipa.parent.mkdir()
        with _zip.ZipFile(ipa, "w") as z:
            z.writestr("Payload/One.app/Info.plist", _plist.dumps(
                {"CFBundleIdentifier": "jp.one", "CFBundleExecutable": "One"}))
            z.writestr("Payload/One.app/One", b"\0" * 16)
            z.writestr("Payload/One.app/Frameworks/libx.dylib", b"\0" * 16)
            z.writestr("Payload/One.app/big.png", b"\0" * 4096)
        found = discover([root / "corpus"])
        written_on_discovery = sorted(p.name for p in root.rglob("*") if p.is_file())
        with materialized(found[0], root / "scratch") as bundle:
            during = sorted(str(p.relative_to(bundle)) for p in bundle.rglob("*")
                            if p.is_file())
        after = sorted(p.name for p in (root / "scratch").rglob("*") if p.is_file())
    check("...an archived app is found without unpacking it",
          ([a.identifier for a in found], written_on_discovery),
          (["jp.one"], ["One.ipa"]))
    check("...and read through a scratch copy of its binaries, removed afterwards",
          (during, after), (["Frameworks/libx.dylib", "Info.plist", "One"], []))
    # A member whose name is UTF-8 with the archive's UTF-8 flag clear -- as
    # this era's archives held them -- is written under that name, as the
    # launcher's installer writes it, not zipfile's code page 437 reading of
    # the bytes. A sound named in half-width katakana came out as "∩╜╣..."
    # and the guest's -pathForResource: found nothing. zipfile sets the flag on
    # any name it writes that is not ASCII, so the name goes in as a
    # placeholder of the same length and its bytes are put in afterwards.
    from tools.compat.corpus import extract  # noqa: PLC0415
    kana = "snd_ｻﾝﾌﾟﾙ.mp3".encode("utf-8")
    placeholder = b"q" * len(kana)
    with _tmp.TemporaryDirectory() as d:
        root = Path(d)
        ipa = root / "corpus" / "Two.ipa"
        ipa.parent.mkdir()
        with _zip.ZipFile(ipa, "w") as z:
            z.writestr("Payload/Two.app/Info.plist", _plist.dumps(
                {"CFBundleIdentifier": "jp.two", "CFBundleExecutable": "Two"}))
            z.writestr("Payload/Two.app/Two", b"\0" * 16)
            z.writestr("Payload/Two.app/" + placeholder.decode(), b"sound")
        ipa.write_bytes(ipa.read_bytes().replace(placeholder, kana))
        flags = [m.flag_bits & 0x800 for m in _zip.ZipFile(ipa).infolist()]
        found = discover([root / "corpus"])
        out = extract(found[0], root / "out" / found[0].dirname(), everything=True)
        written = sorted(p.name for p in out.iterdir())
    check("...and a UTF-8 name the archive does not flag is written as UTF-8, as the launcher writes it",
          (flags, written), ([0, 0, 0], ["Info.plist", "Two", "snd_ｻﾝﾌﾟﾙ.mp3"]))


@tier("anywhere")
def check_a_fitted_windows_frame_is_the_guests_screen() -> None:
    """-frame and -setFrame: on a guest window the launcher turned are in the guest's screen.

    -[UIView setFrame:] divides by the view's transform, so a guest's [window
    setFrame:[[UIScreen mainScreen] bounds]] on a window fitted at 0.523 gave
    it 1467x1956 bounds and its EAGLView a renderbuffer that size.
    """
    print("\na fitted window's frame is the guest's screen")
    hdr = read_source("core/include/ios32/objc_bridge.h")
    src = read_source("core/src/bridge/objc_bridge.mm")
    arm = src[src.index("    // A window's frame, in the guest's own screen."):]
    arm = arm[:arm.index("    // Fast enumeration. The guest hands over")]
    check("-frame and -setFrame: are flagged, and the arm is for guest windows that carry a transform",
          ('if (is("frame") || is("setFrame:")) c.flags |= CachedSel::kWindowFrame;' in src,
           "kWindowFrame = 1u << 30," in hdr,
           "std::find(guest_windows_.begin(), guest_windows_.end(), (void*)receiver) !=" in arm,
           "Ios32WindowIsFitted((UIWindow*)receiver)" in arm,
           "[NSThread isMainThread]" in arm),
          (True, True, True, True, True))
    # Where that puts the window, and what -frame then is, is run by
    # check_a_window_the_app_turned_is_where_the_device_has_it.
    check("...and both go by the guest's screen",
          ("Ios32GuestFramesItsWindow(w, CGRectMake(x, y, fw, fh));" in arm,
           "const CGRect f = Ios32GuestsFrameOf(w);" in arm,
           "w.frame =" in arm),
          (True, True, False))


@tier("anywhere")
def check_a_gl_views_scale_is_the_one_it_is_drawn_at() -> None:
    """A guest GL view whose scale was never chosen answers -contentScaleFactor with 1, and the chosen one otherwise.

    The backend draws it at CAEAGLLayer's default of 1, but UIKit gives the
    view the screen's 3 again when it moves to a window. A guest that sizes its
    viewport by the scale was told 3 and set a 2304x3072 viewport on its
    768x1024 drawable.
    """
    print("\na GL view's scale is the one it is drawn at")
    mg = read_source("core/src/metal_gl.mm")
    fn = mg[mg.index("float metalGlViewEAGLDefaultScale(void* view_ptr) {"):]
    fn = fn[:fn.index("\n}\n")]
    check("only a guest's own view, on the backend's layer: the scale it chose, or the default",
          ("[v isKindOfClass:[GLKView class]]) return 0.0f;" in fn,
           "if (![layer isKindOfClass:[CAMetalLayer class]] || layer.delegate != v) return 0.0f;" in fn,
           "const CGFloat chosen = scaleChosenFor(layer);" in fn,
           "return static_cast<float>(chosen > 0 ? chosen : eaglDefaultScaleOf((UIView*)v));" in fn,
           "float metalGlViewEAGLDefaultScale(void*) { return 0.0f; }" in mg),
          (True, True, True, True, True))
    src = read_source("core/src/bridge/objc_bridge.mm")
    arm = src[src.index("    // A GL view's scale, as it is drawn."):]
    arm = arm[:arm.index("    // A controller's layout guides")]
    # 1, or the guest screen's for a view that draws itself; see
    # check_a_gl_view_that_draws_itself_has_the_guest_screens_scale.
    check("...and the guest's -contentScaleFactor is answered that scale in r0",
          ('strcmp(sel_name, "contentScaleFactor") == 0 &&' in arm,
           "(drawn_at = metalGlViewEAGLDefaultScale((void*)receiver)) > 0.0f) {" in arm,
           "memcpy(&cpu.r[0], &drawn_at, 4);" in arm),
          (True, True, True))


@tier("anywhere")
def check_uikit_is_settled_outside_the_section() -> None:
    """The bridge's own UIKit changes after a send are made outside its section.

    Moving a view waits for Foundation's KVO lock (-[CALayer setPosition:]
    reaches NSKeyValueWillChangeWithPerThreadPendingNotifications). A guest
    thread can hold that lock inside a host call of its own -- -[NSOperation
    init] asking the guest class a KVO question -- and need the section to
    answer it. Settled inside the section, that is a hang at launch: the main
    thread moving a view inside the section and a guest operation waiting for
    the section inside the KVO lock.
    """
    print("\nUIKit is settled outside the section")
    src = read_source("core/src/bridge/objc_bridge.mm")
    arm = src[src.index("    if ((cs.flags & CachedSel::kControllerView) && !isLauncherController(receiver) &&\n"
                        "        !deallocating(receiver)) {"):]
    arm = arm[:arm.index("    if (cs.flags & CachedSel::kBarLook) {")]
    check("a controller's view is settled on the main thread with the section given up",
          ("        if ([NSThread isMainThread]) {\n            HostCall outside(*this);\n"
           "            settle();\n" in arm,
           "            runOnMainThread(settle);" in arm),
          (True, True))
    win = src[src.index("    if (embedded_ && !super && (cs.flags & CachedSel::kWindowFrame) &&"):]
    win = win[:win.index("// Framed as the upright screen, it may be one the launcher")]
    check("...and a fitted guest window is moved with it given up too",
          "HostCall outside(*this);\n                    Ios32GuestFramesItsWindow(w," in win, True)
    hop = src[src.index("bool ObjCBridge::runOnMainThread(void (^work)(void)) {"):]
    hop = hop[:hop.index("    MainHop* hop = new MainHop();")]
    check("...and so is everything run on the main thread for the bridge, as its hop lends the turn",
          "    if ([NSThread isMainThread]) {" in hop and
          hop.index("HostCall outside(*this);") < hop.index("work();"), True)
    hdr = read_source("core/include/ios32/objc_bridge.h")
    check("...which gives up only this thread's own depth",
          ("    static thread_local int bridge_depth_;" in hdr,
           "    static thread_local int host_call_depth_;" in hdr),
          (True, True))


@tier("local")
def check_the_era_turns_its_own_page() -> None:
    """+setAnimationTransition:forView:cache: is run from this side.

    What UIKit makes of it now is a CATransition on that view's layer, and its
    outgoing page is the page that has *already arrived*: the curl turns a copy
    of the new page over the new page, so what a person sees is the screen
    switching and then a shadow sweeping across it.

    Three explanations were tried and measured away before this one was
    written. The guest's block is not loose: it is open for one to two
    milliseconds with no run loop turn inside it, so the swap and the
    transition go into the same transaction. The guest's own quarter turn is
    not it: giving UIKit the unrotated superview instead changed nothing. And
    this file's own measurements were not disturbing it: with the whole
    diagnostic off the frames are the same. Those three are why the transition
    is taken over rather than nudged.

    So the picture of the outgoing page is taken at
    -setAnimationTransition:forView:cache:, while it is still the page on the
    screen, and UIKit is told there is no transition. At -commitAnimations the
    picture goes on top of whatever the guest swapped in, and on the turn after
    that it comes off under a page curl -- which leaves CoreAnimation with
    exactly the two states the era's API promised.
    """
    print("\nthe era turns its own page")
    src = read_source("core/src/bridge/objc_bridge.mm")
    check("the guest's duration is read where it is set",
          'if (strcmp(sel_name, "setAnimationDuration:") == 0 &&' in src, True)
    check("...and the selector reaches the arm at all",
          '"setAnimationDuration:",' in src, True)
    # A block that names no duration means UIKit's default, not the last one's.
    begin = src[src.index('if (strcmp(sel_name, "beginAnimations:context:") == 0 &&'):]
    begin = begin[:begin.index("\n        }")]
    check("...and a new block forgets the last one's duration",
          "anim_duration_ = 0.0;" in begin, True)

    arm = src[src.index('if (strcmp(sel_name, "setAnimationTransition:forView:cache:") == 0 &&'):]
    arm = arm[:arm.index("\n            // ...and what it has to make")]
    check("the outgoing page is pictured before the guest changes anything",
          "[v drawViewHierarchyInRect:v.bounds afterScreenUpdates:NO]" in arm, True)
    check("...and UIKit is told there is no transition",
          "cpu.r[2] = 0;  // UIViewAnimationTransitionNone" in arm, True)
    check("...only for the four the era had",
          "kind >= 1 && kind <= 4" in arm, True)
    check("...and never for a view that is not on the screen",
          "v && v.window" in arm, True)
    check("...with a way to turn it off",
          'getenv("IOS32_ERACURL")' in arm, True)

    commit = src[src.index("        // ...and the other end of it: the old page goes on top"):]
    commit = commit[:commit.index('if (strcmp(sel_name, "commitAnimations") == 0 &&\n            receiver == (id)objc_getClass("UIView") && anim_transition_view_ &&')]
    check("the old page goes on top of the new one at commit",
          "[v addSubview:page];" in commit, True)
    check("...and comes off under a curl on the turn after",
          "dispatch_async(dispatch_get_main_queue(), ^{\n                Ios32TurnTheEraPage(v, page, kind, seconds);"
          in commit, True)
    # How it looks, against the CATransition this side made itself before, is
    # run on Mac Catalyst's UIKit in objc_standins.py's
    # check_the_eras_page_turn_is_uikits_own_transition.
    turn = src[src.index("static void Ios32TurnTheEraPage(UIView* v, UIView* page, int kind, double seconds) {"):]
    turn = turn[:turn.index("\n}\n")]
    check("...curling the way the guest asked, through UIKit's own transition",
          ("[UIView transitionWithView:v" in turn, "[page removeFromSuperview];" in turn,
           '@"pageCurl"' in src or '@"pageUnCurl"' in src or '@"oglFlip"' in src),
          (True, True, False))
    check("...and a block that never commits does not leave it there",
          "dispatch_after(" in commit and "if (page.superview)" in commit, True)

    # A guest that turns its pages so really does use the era's call.
    exe = fixtures.app("page_transition")
    if exe is None:
        print("  \033[33mskip\033[0m no staged app plays page_transition")
    else:
        raw = exe.read_bytes()
        check("the guest really sends the era's transition",
              b"setAnimationTransition:forView:cache:" in raw, True)
        check("...and really names a duration with it",
              b"setAnimationDuration:" in raw, True)


@tier("anywhere")
def check_an_index_the_app_left_on_its_stack() -> None:
    """-insertSubview:atIndex: out of range is clamped, not refused.

    A guest may switch screens by walking the parent's subviews for the
    outgoing view's index and inserting the incoming one there. A path that
    never finds it -- the outgoing view is not nil and its superview is not the
    parent -- leaves the index local unwritten, and the send reads whatever
    that stack slot held. It is the app's own bug and it shipped, because on
    the hardware it shipped on that slot held something small.

    Here it holds whatever this interpreter last left there. A large negative
    index UIKit refuses outright: the game loads its textures, runs its
    entities at sixty frames a second and draws into a view that is in no
    window, so it can be neither seen nor touched -- which is the whole of a
    "black screen". A large positive one UIKit clamps, which is why the same
    path can work for one screen and not for another.

    So the index is clamped rather than the app's stack guessed at: an in-range
    index is untouched, and an out-of-range one lands where the era's own
    tolerance put it instead of losing the view.
    """
    print("\nan index the app left on its stack")
    src = read_source("core/src/bridge/objc_bridge.mm")
    at = src.index('strcmp(sel_name, "insertSubview:atIndex:") == 0')
    body = src[at:src.index("\n#endif", at)]
    check("only that selector, and only on a view",
          "types.size() == 4" in body
          and "[(id)receiver isKindOfClass:[UIView class]]" in body, True)
    check("...compared against the parent's own count",
          "((UIView*)receiver).subviews.count" in body, True)
    check("...a negative index becomes the first place",
          "asked < 0 ? 0 : count" in body, True)
    check("...and an in-range one is left alone",
          "if (asked < 0 || asked > count) {" in body, True)
    check("...said out loud, on a budget",
          "clamped" in body and "++said <= 8" in body, True)
    check("...only where UIKit exists",
          src[src.rindex("#if TARGET_OS_IPHONE", 0, at):at].count("#endif") == 0,
          True)


@tier("anywhere")
def check_a_bar_sizes_its_custom_view() -> None:
    """A custom view a bar holds is not resized by its own -sizeToFit.

    iOS 26 puts a bar button item's custom view in a _UITAMICAdaptorView, which
    sets its frame on every pass (44 points wide at the least). A custom view
    that answers with [self sizeToFit] in its own -layoutSubviews goes round
    with it on the main thread for the rest of the session.
    """
    print("\na bar sizes its custom view")
    objc = read_source("core/src/bridge/objc_bridge.mm")
    i = objc.index('strcmp(sel_name, "sizeToFit") == 0 &&')
    arm = objc[i:i + 900]
    names = objc[objc.index("static bool msgSendSpecialName(const char* n) {"):]
    names = names[:names.index("};")]
    check("-sizeToFit inside a bar's adaptor is answered without resizing, and is a special name",
          ('strcmp(object_getClassName(holder), "_UITAMICAdaptorView") == 0' in arm,
           "returnToGuest(interpreter, 0);" in arm, '"sizeToFit",' in names),
          (True, True, True))


@tier("anywhere")
def check_an_emptied_window_is_shown_by_a_view() -> None:
    """A window hidden because the guest emptied it comes back with a view.

    A guest may set its window's controller to nil when one screen is done,
    then -addSubview: the next straight into the window. The window hidden at
    the nil stayed hidden over what was added.
    """
    print("\nan emptied window is shown by a view")
    objc = read_source("core/src/bridge/objc_bridge.mm")
    i = objc.index("the guest put a view into a window it had emptied; shown again")
    arm = objc[i - 1400:i + 100]
    check("-addSubview:/-insertSubview: on a window this side hid shows it again",
          ('strncmp(sel_name, "addSubview", 10) == 0' in arm,
           'strncmp(sel_name, "insertSubview", 13) == 0' in arm,
           "emptied->erase(mine);" in arm,
           "((void (*)(id, SEL, BOOL))hide)(window, @selector(setHidden:), NO);" in arm),
          (True, True, True, True))


@tier("anywhere")
def check_a_view_hidden_before_init_stays_hidden() -> None:
    """-setHidden:YES sent before -initWithFrame: is kept and put on the made view.

    An ad SDK's popup hid itself first thing in its -init, before calling
    super's -initWithFrame:, and unhid itself when an ad came. The era's
    UIKit kept the flag on the view; today's keeps it on the layer, which a
    view has none of before it is initialised, so the send did nothing. The
    popup came up shown -- clear, screen-sized and over the game's result
    screen -- and took every tap there while answering none.
    """
    print("\na view hidden before init stays hidden")
    src = read_source("core/src/bridge/objc_bridge.mm")
    i = src.index("static const char kHiddenBeforeInit = 0;")
    arm = src[i:src.index("// A GL view the guest puts straight into one of its windows", i)]
    check("a -setHidden:YES on a view with no layer yet is marked on the view",
          ("const bool made = ((id (*)(id, SEL))layer_of)((id)receiver, @selector(layer)) != nil;" in arm,
           "if (!made && hide) {" in arm,
           "objc_setAssociatedObject((id)receiver, &kHiddenBeforeInit, @YES," in arm),
          (True, True, True))
    check("...and a later -setHidden: on the made view replaces it",
          "objc_setAssociatedObject((id)receiver, &kHiddenBeforeInit, nil," in arm, True)
    check("...and it is put on the view at the first add that touches it once it has a layer",
          ('strncmp(sel_name, "addSubview", 10) == 0' in arm,
           'strncmp(sel_name, "insertSubview", 13) == 0' in arm,
           "for (id view : {(id)receiver, (id)objectFor(cpu.r[2])}) {" in arm,
           "((void (*)(id, SEL, BOOL))set_hidden)(view, @selector(setHidden:), YES);" in arm),
          (True, True, True, True))
    check("...through UIView's own -layer and -setHidden:, not the guest's overrides",
          ("class_getMethodImplementation([UIView class], @selector(layer))" in arm,
           "class_getMethodImplementation([UIView class], @selector(setHidden:))" in arm),
          (True, True))
    # Both selectors reach msgSendBody's special cases at all.
    sels = read_source("core/src/bridge/objc_bridge/selectors_slots_settings.mm")
    check("...and both selectors are special cases",
          ('"setHidden:",' in sels, '"addSubview:",' in sels), (True, True))


@tier("anywhere")
def check_a_perform_for_later_the_receiver_cannot_answer_is_not_queued() -> None:
    """A delayed perform of a selector a host object does not answer is dropped.

    It comes due from a run loop timer or the main queue, with nothing of the
    guest's on the stack, so the raise it ends in is caught by nothing and ends
    the launcher. A guest's quit button may perform -terminate: on the
    UIApplication after a delay.
    """
    print("\na perform for later the receiver cannot answer is not queued")
    src = read_source("core/src/bridge/objc_bridge.mm")
    arm = src[src.index("// And a perform for later of a selector the receiver does not answer,"):]
    arm = arm[:arm.index("    // The call as libffi was told of it when the shape was read.")]
    check("the four perform-for-later sends are looked at",
          all(s in arm for s in ('"performSelector:withObject:afterDelay:", 38',
                                 '"performSelectorOnMainThread:withObject:waitUntilDone:", 53',
                                 '"performSelector:onThread:withObject:waitUntilDone:", 50',
                                 '"performSelectorInBackground:withObject:", 39')), True)
    check("...and one the receiver does not answer is not queued, unless its class is the guest's",
          ("guests = isSynthesisedClass((const void*)c);" in arm,
           "if (wanted && !guests && ![(id)receiver respondsToSelector:wanted]) {" in arm,
           "returnToGuest(interpreter, 0);" in arm), (True, True, True))
    quit = src[src.index("static dispatch_once_t quit_once;"):]
    quit = quit[:quit.index("\n    });\n")]
    check("...and the application answers -terminate: where UIKit has none, doing nothing",
          ('if (!app || class_respondsToSelector(app, @selector(terminate:))) return;' in quit,
           'class_addMethod(app, @selector(terminate:), quit, "v@:@");' in quit), (True, True))


@tier("anywhere")
def check_a_delayed_perform_is_cancelled_at_the_teardown() -> None:
    """What the guest asked to be performed later is cancelled when it stops.

    A perform holds its target until it fires. A guest's -dealloc may give
    its last reference to an object back as a delayed -release; left pending,
    it fired in the next session after the teardown had given that same
    reference back, and the perform's own release found the object gone.
    m32run --protos cancels a recorded perform and passes over a dead address.
    """
    print("\na delayed perform is cancelled at the teardown")
    # Before the send parts for NSInvocation: the delay is a double, so every
    # such send goes that way, and the note was first made on the libffi path
    # alone, where none of them came. m32run --protos sends one as a guest does.
    body = read_source("core/src/bridge/objc_bridge/msgsend_body_8.mm")
    check("a perform for later is noted as it is queued, before the paths part",
          body.index('strncmp(sel_name, "performSelector:withObject:afterDelay:", 38) == 0)\n'
                     "        noteDelayedPerform(receiver);") <
          body.index("return msgSendInvocation(interpreter,"), True)
    down = read_source("core/src/bridge/objc_bridge/class_lookup_appearance_shutdown.mm")
    fn = down[down.index("void ObjCBridge::shutdown() {"):]
    check("...and the stop cancels every one still pending",
          "if (const size_t cancelled = cancelDelayedPerforms())" in fn, True)
    chrome = read_source("core/src/bridge/objc_bridge/run_loop_chrome.mm")
    fn = chrome[chrome.index("size_t ObjCBridge::cancelDelayedPerforms() {"):]
    fn = fn[:fn.index("\n}\n")]
    check("...asking of each address without a message whether it is an object",
          fn.index("if (!isNativeObject(t)) continue;") <
          fn.index("[NSObject cancelPreviousPerformRequestsWithTarget:(id)t];"), True)


@tier("local")
def check_an_observation_tag_stays_the_guests() -> None:
    """-setObservationInfo: from the guest, where NSObject would answer it,
    is kept by the bridge per session, never in Foundation's table.

    A guest tagged a movie player through its observation info. Foundation's
    table is process-wide, keyed by address, and forgets nothing: the next
    app's NSProgress at that address had KVO retain the stale guest word.
    """
    print("\nan observation tag stays the guest's")
    src = read_source("core/src/bridge/objc_bridge.mm")
    arm = src[src.index('strcmp(sel_name, "setObservationInfo:") == 0 ||'):]
    arm = arm[:arm.index("return result;")]
    stop = src[src.index("void ObjCBridge::shutdown() {"):]
    stop = stop[:stop.index("\n}\n")]
    check("only where the class has NSObject's own, kept in the bridge, and cleared at the stop",
          ("class_getMethodImplementation(cls, setting ? set_sel : get_sel) ==" in arm,
           "guest_observation_info_[(const void*)receiver] = cpu.r[2];" in arm,
           "ffi_call" not in arm,
           '"setObservationInfo:",' in src and '"observationInfo",' in src,
           stop.rstrip().endswith("guest_observation_info_.clear();\n    }")),
          (True, True, True, True, True))
    r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--protos", "--classes", "0"],
                       capture_output=True, text=True, timeout=120)
    m = re.search(r"an observation tag stays the guest's \(1\)\s+(-?\d+)", r.stdout)
    check("...and the guest reads its word back while NSObject's answer stays empty",
          m.group(1) if m else "missing", "1")


@tier("local")
def check_a_file_handles_descriptor_is_lent() -> None:
    """A descriptor -[NSFileHandle fileDescriptor] answers can be read.

    A runtime opened its content with +fileHandleForReadingAtPath: and read
    the descriptor with read(2), which the libc bridge refused with EBADF: it
    answered only for descriptors it handed over itself, and this one
    Foundation opened. The runtime never read a byte and its stage stayed
    empty. The number is now lent to the guest as the handle gives it out,
    and never closed from this side -- the handle owns it.
    """
    print("\na file handle's descriptor is lent")
    src = read_source("core/src/bridge/objc_bridge.mm")
    arm = src[src.index('strcmp(sel_name, "fileDescriptor") == 0 &&'):]
    arm = arm[:arm.index("return result;")]
    libc = read_source("core/src/bridge/libc_bridge.mm")
    check("lent where the receiver is a file handle, and named in the special list",
          ('objc_getClass("NSFileHandle")' in arm, "libc_.lendDescriptor(fd);" in arm,
           '"fileDescriptor",' in src),
          (True, True, True))
    check("...owned for reading and writing, closed by nobody here",
          ("|| lentToGuest(fd); };" in libc, "lent_.clear();" in libc,
           "lent_.erase(fd);" in libc),
          (True, True, True))
    r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--protos", "--classes", "0"],
                       capture_output=True, text=True, timeout=120)
    def said(label: str) -> str:
        m = re.search(re.escape(label) + r"\s+(-?\d+)", r.stdout)
        return m.group(1) if m else "missing"
    check("read(2) on the lent number reads the file",
          said("a file handle's descriptor reads the file (1)"), "1")
    check("...and the guest's close forgets the loan and leaves the handle's descriptor open",
          said("...and a guest close forgets it, leaving it open (1)"), "1")


def _plain_struct(**env: str) -> tuple[dict[str, str], str]:
    """What `m32run --plainstruct` said, by label, and all of it."""
    import os
    r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--plainstruct", "--classes", "0"],
                       capture_output=True, text=True, timeout=300,
                       env={**os.environ, "IOS32_TRACE": "0", **env})
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
    out = out[out.find("a struct of doubles, asked for with no arguments"):]
    return dict(re.findall(r"^  (\S.{0,26}?)\s\s+(\S.*)$", out, re.M)), out


@tier("local")
def check_glkit_and_coremotion_time_intervals_are_doubles() -> None:
    """GLKViewController's clocks and CoreMotion's intervals come back in r0
    and r1, and a GLKView stand-in's present counts as a frame.

    The encoding of -timeSinceLastUpdate says `d`, as a CGFloat's does, and the
    selector was on no list of real doubles: the header list is read from the
    SDK and GLKit and CoreMotion were not among the headers. The answer was
    narrowed to a float in r0, the guest read r0 and r1 as a double near
    1e-307, and a guest stepping its fade by that never showed its picture.
    m32run --realdoubles sends a class made there those selectors.
    """
    print("\nGLKit's and CoreMotion's time intervals are doubles")
    gen = read_source("tools/generate_double_selectors.py")
    check("the generator reads GLKit's and CoreMotion's headers",
          ('"<GLKit/GLKit.h>",' in gen, '"<CoreMotion/CoreMotion.h>",' in gen), (True, True))
    check("...and says which selectors one class means as a double and another as a CGFloat",
          "def collisions(found: dict[str, set[str]]) -> dict[str, list[str]]:" in gen, True)
    hdr = read_source("core/include/ios32/double_selectors.h")
    returns = hdr[hdr.index("kSelectorsReturningRealDouble[] = {"):]
    returns = returns[:returns.index("};")]
    takes = hdr[hdr.index("kSelectorsTakingRealDouble[] = {"):]
    takes = takes[:takes.index("};")]
    check("the four clocks and the update intervals are in the list",
          [n for n in ("timeSinceLastUpdate", "timeSinceLastDraw", "timeSinceFirstResume",
                       "timeSinceLastResume", "accelerometerUpdateInterval",
                       "gyroUpdateInterval", "deviceMotionUpdateInterval", "roll", "yaw")
           if f'    "{n}",\n' not in returns], [])
    check("...and their setters in the other",
          [n for n in ("setAccelerometerUpdateInterval:", "setGyroUpdateInterval:",
                       "setDeviceMotionUpdateInterval:", "setMagnetometerUpdateInterval:")
           if f'    "{n}",\n' not in takes], [])
    eagl = read_source("core/src/metal_gl.mm")
    disp = eagl[eagl.index("- (void)display {", eagl.index("@implementation Ios32GLKView")):]
    disp = disp[:disp.index("\n}\n")]
    bridge = read_source("core/include/ios32/objc_bridge.h")
    check("a GLKView stand-in's present is counted as a frame, after it",
          ("void notePresentedFrame() { presented_.fetch_add(1, std::memory_order_relaxed); }"
           in bridge,
           disp.index("ios32::metalGlPresent();") < disp.index("bridge->notePresentedFrame();")),
          (True, True))
    if not PRIMARY_IMAGE.exists():
        print("  (no image; skipped)")
        return
    r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--realdoubles", "--classes", "0"],
                       capture_output=True, text=True, timeout=300)
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
    out = out[out.find("a time interval answered in two registers"):]
    said = dict(re.findall(r"^  (\S.{0,26}?)\s\s+(\S.*)$", out, re.M))
    double = "a double: r0 00000000 r1 3fd00000"
    check("each clock and interval is answered as a double, 0.25 in r0 and r1",
          {n: said.get(n) for n in ("timeSinceLastUpdate", "timeSinceLastDraw",
                                    "timeSinceFirstResume", "timeSinceLastResume",
                                    "accelerometerUpdateInterval",
                                    "deviceMotionUpdateInterval", "roll", "yaw")},
          {n: double for n in ("timeSinceLastUpdate", "timeSinceLastDraw",
                               "timeSinceFirstResume", "timeSinceLastResume",
                               "accelerometerUpdateInterval",
                               "deviceMotionUpdateInterval", "roll", "yaw")})
    check("...a CGFloat still as a float in r0",
          said.get("contentScaleFactor"), "a float: r0 3e800000")
    check("...and an interval the guest sets arrives whole",
          said.get("an interval set"), "0.015625")


@tier("local")
def check_a_plain_struct_return_is_a_typed_call() -> None:
    """A size, a point or a rectangle asked for with no arguments skips NSInvocation.

    A guest walks a picture a pixel at a time with [image size] in the loop's
    condition: objc_msgSend_stret, a CGSize back, twenty million times before
    its first screen. Every struct return went through NSInvocation -- a
    signature and an invocation made for each send -- and that send read the
    receiver's isa through the kernel three times as well.

    A send with nothing after _cmd whose answer is one to eight doubles on this
    side is made as a typed call instead, narrowed into the buffer the guest
    gave. m32run --plainstruct makes a class with a method of each shape and
    sends each as a guest does, with and without IOS32_NOPLAINSTRUCT: the
    answers are the same both ways, nothing is written outside the struct, each
    method runs once a send, a raise is the same failed send, and anything
    else -- integers, an argument -- still goes through NSInvocation.
    """
    print("\na plain struct return is a typed call")
    if not PRIMARY_IMAGE.exists():
        print("  (no image; skipped)")
        return
    fast, fast_out = _plain_struct()
    slow, slow_out = _plain_struct(IOS32_NOPLAINSTRUCT="1")
    typed = {
        "size": "320.5 480.25",
        "center": "-1.5 0.00100000005",
        "frame": "1.5 2.5 3.5 4.5",
        "contentInset": "20 0 44 0.5",
        "transform": "0 1 -1 0 160.25 240.75",
        "size of a subclass": "320.5 480.25",
        "size of the class": "768 1024",
        "size again": "320.5 480.25",
        "three doubles": "0.25 0.5 0.75",
        # A Method given another body is read again.
        "size with another body": "1 2",
        "size with the first again": "320.5 480.25",
    }
    for label, want in typed.items():
        check(f"{label}, as a typed call", fast.get(label), f"{want}; ran 1; typed call")
        check("...and through NSInvocation", slow.get(label), f"{want}; ran 1; invocation")
    untouched = {
        # NSUInteger 7 and 9 as two guest words, read here as floats.
        "a range": "9.80908925e-45 1.26116862e-44; ran 1; invocation",
        "a size with an argument": "25 50; ran 1; invocation",
        "a method that raises":
            "declined: exception from -[Ios32ProbePlainStruct raisingSize]: "
            "the probe's method raised; ran 1; invocation",
    }
    for label, want in untouched.items():
        check(f"{label} is answered as it was", (fast.get(label), slow.get(label)),
              (want, want))
    check("nothing is written outside the struct, either way",
          ("+overrun" in fast_out, "+overrun" in slow_out), (False, False))
    check("no receiver is the same answer both ways",
          fast.get("no receiver") == slow.get("no receiver")
          and fast.get("no receiver", "").endswith("ran 0; invocation"), True)

    def cost(out: str) -> tuple[bool, int, int, float]:
        m = re.search(r"(\d+) sends of -size, three times: all answered, ran (\d+), "
                      r"(\d+) typed calls, last 320.5 480.25", out)
        u = re.search(r"ns a send outside the kernel: (\d+)", out)
        if not m or not u:
            return (False, 0, 0, 0.0)
        return (int(m.group(2)) == 3 * int(m.group(1)), int(m.group(1)),
                int(m.group(3)), float(u.group(1)))
    f_ok, f_n, f_typed, f_ns = cost(fast_out)
    s_ok, _, s_typed, s_ns = cost(slow_out)
    check("a hundred thousand sends, three times, each run once and answered",
          (f_ok, s_ok, f_typed == 3 * f_n, s_typed), (True, True, True, 0))
    # Outside the kernel, because the isa reads both ways make are a trap each
    # and most of the clock's answer on a busy machine: 650 ns against 1500.
    print(f"  ns a send outside the kernel: {f_ns:.0f} typed, {s_ns:.0f} through NSInvocation")
    check("the typed call costs under two thirds of the invocation",
          f_ns > 0 and f_ns * 1.5 < s_ns, True)
    src = read_source("core/src/bridge/objc_bridge.mm")
    fn = src[src.index("bool ObjCBridge::msgSendPlainStruct("):]
    fn = fn[:fn.index("\n}\n")]
    check("a guest's method, a blocking send, a main-thread hop and an init are declined",
          ("plain = !realm->standing((const void*)imp);" in fn,
           "if (sendBlocksOutsideTheGuest(receiver, sel_name, no_words)) return false;" in fn,
           "mainThreadOnlyReceiver(receiver)" in fn,
           'if (strncmp(sel_name, "init", 4) == 0) return false;' in fn,
           "const HostCall out(*this);" in fn,
           "result = hostSendRaised(interpreter, receiver_v, sel_v, (void*)[raised autorelease]);" in fn),
          (True, True, True, True, True, True))
    body = read_source("core/src/bridge/objc_bridge/msgsend_body_8.mm")
    check("it is tried where the send parts for NSInvocation, and not for a super send",
          body.index('if (!super && (stret || strpbrk(enc, "{fd") != nullptr)) {')
          < body.index("if (stret && msgSendPlainStruct(interpreter, (void*)receiver, (void*)sel, (void*)m,")
          < body.index("return msgSendInvocation(interpreter,"), True)
    six = read_source("core/src/bridge/objc_bridge/msgsend_body_6.mm")
    check("a -size is not read for its class a third time",
          ('classDescendsFrom((const void*)receiver_class, screen_mode_class)' in six,
           'static Class const screen_mode_class = objc_getClass("UIScreenMode");' in six),
          (True, True))



def _typed_float(**env: str) -> str:
    """What `m32run --typedfloat` said, from its first heading on."""
    import os
    r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--typedfloat", "--classes", "0"],
                       capture_output=True, text=True, timeout=300,
                       env={**os.environ, "IOS32_TRACE": "0", "IOS32_TYPEDFLOAT_ITERS": "3000",
                            **env})
    if r.returncode != 0:
        raise SystemExit(f"m32run --typedfloat failed:\n{r.stdout}\n{r.stderr}")
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
    return out[out.find("floats, doubles and geometry sent to a framework's method"):]


@tier("local")
def check_a_send_of_floats_and_geometry_is_not_an_invocation() -> None:
    """A send with a float, a double or a geometry struct in it goes the libffi way.

    Every send with an `f`, a `d` or a brace in its encoding went through
    NSInvocation: a signature and an invocation made for each one. That is
    -setCenter:, -setFrame:, -setAlpha: and every time interval, about a send
    in seven while an app starts. The libffi path already widened a CGFloat,
    laid a struct out in this side's widths and narrowed the answer, for a
    super send, which NSInvocation cannot make.

    A send whose arguments and return are all objects, classes, selectors,
    integers, floats, doubles, structs of CGFloats or an NSRange now goes that
    way, decided once a Method (ObjCBridge::sendIsTyped). A pointer, a block,
    a long double, a struct of anything else, an init, a perform and the
    thread's sleep stay NSInvocation's. **m32run --typedfloat** makes a class
    with a method of each shape and sends each as a guest does, printing the
    bits that arrived and the bits that came back; with
    IOS32_TYPED_FLOAT_SENDS=0 the same text comes out and every one of the
    sends is an NSInvocation.
    """
    print("\na send of floats and geometry is not an invocation")
    body = read_source("core/src/bridge/objc_bridge/msgsend_body_8.mm")
    gate = body[body.index('if (!super && (stret || strpbrk(enc, "{fd") != nullptr)) {'):]
    gate = gate[:gate.index("\n    }\n")]
    check("the Method is asked where the send parts for NSInvocation, after the plain struct",
          (gate.index("if (stret && msgSendPlainStruct(") < gate.index("!sendIsTyped((void*)m, (void*)sel, enc))")
           < gate.index("return msgSendInvocation(interpreter,"),
           "(cs.more & CachedSel::kLateCase) ||" in gate,
           "CachedSel::kVariadicFormat | CachedSel::kVariadicCollection |" in gate),
          (True, True, True))
    src = read_source("core/src/bridge/objc_bridge.mm")
    nine = read_source("core/src/bridge/objc_bridge/msgsend_body_9.mm")
    fn = src[src.index("bool ObjCBridge::sendIsTyped("):]
    fn = fn[:fn.index("\n}\n")]
    check("the answer is kept with the Method's encoding, body and selector",
          "if (shape.enc == enc && shape.imp == (const void*)imp && shape.sel == sel_v)" in fn,
          True)
    check("an encoding that is not the Method's own, an init, a perform and the sleep are left",
          ("if (method_getTypeEncoding(m) != enc) return false;" in fn,
           'strncmp(name, "init", 4) == 0' in fn,
           'strncmp(name, "performSelector", 15) == 0' in fn,
           'strcmp(name, "sleepForTimeInterval:") == 0' in fn),
          (True, True, True, True))
    check("...and a guest's method, and every letter the path is not known to carry",
          ("if (realm->standing((const void*)imp)) return false;" in fn,
           '} else if (strchr("cCsSiIBlLqQfd#:", *p)) {' in fn,
           "if (f.kind != 'd' || f.native_size != 8 || f.guest_size != 4) return false;" in fn,
           "if (*p == '?' || *p == '\"') return false;" in fn),
          (True, True, True, True))
    check("the switch, the invocation's own diagnostic and the plain struct's switch turn it off",
          ('getenv("IOS32_TYPED_FLOAT_SENDS")' in fn, 'getenv("IOS32_INVWATCH") != nullptr' in fn,
           'getenv("IOS32_NOPLAINSTRUCT") != nullptr' in fn),
          (True, True, True))
    check("a raise out of one is what NSInvocation's was",
          "if (typed_send) return hostSendRaised(interpreter, (void*)receiver, (void*)sel, (void*)e);"
          in nine, True)
    inv = src[src.index("BridgeResult ObjCBridge::msgSendInvocation("):]
    inv = inv[:inv.index("\n}\n")]
    check("an invocation is counted, and both ways say the same of a struct handed back",
          ("++invocation_sends_;" in inv,
           "noteStructReturned(interpreter, (void*)receiver, (void*)sel, guest.data(), guest_size);"
           in inv,
           "noteStructReturned(interpreter, (void*)receiver, (void*)sel, guest.data(), guest_size);"
           in nine,
           'NSLog(@"ios32: TOUCH %s -> {%g %g}%@", sel_getName(sel), f[0], f[1],' in
           src[src.index("void ObjCBridge::noteStructReturned("):
               src.index("BridgeResult ObjCBridge::msgSendInvocation(")]),
          (True, True, True, True))
    doc = (ROOT / "docs/debugging.md").read_text()
    check("the switch is documented", "- `IOS32_TYPED_FLOAT_SENDS=0` " in doc, True)
    if not PRIMARY_IMAGE.exists():
        check("the probe's app is staged", False, True)
        return
    on, off = _typed_float(), _typed_float(IOS32_TYPED_FLOAT_SENDS="0")
    ways = "which way they went"
    check("every bit delivered and returned is the same text both ways",
          (ways in on, on[:on.find(ways)] == off[:off.find(ways)]), (True, True))
    said = dict(re.findall(r"^  (\S.{0,28}?)\s\s+(\S.*)$", on[:on.find(ways)], re.M))
    want = {
        # 0.3f widened, and 0.7 narrowed.
        "a CGFloat set": "arrived 3fd3333340000000; answered nothing; ran 1",
        "a CGFloat asked": "arrived nothing; answered r0 3f333333; ran 1",
        "two CGFloats, one back":
            "arrived 3ff8000000000000 c002000000000000; answered r0 c0580000; ran 1",
        # -1234.56789 and 86400.125 in r0 and r1; f1 is the date handed over.
        "an interval asked": "arrived nothing; answered r0 84f4c6e7 r1 c0934a45; ran 1",
        "an interval since a date": "arrived f1; answered r0 00000000 r1 40f51802; ran 1",
        "an interval added": "arrived 3f90000000000000; answered object f0; ran 1",
        # r3 and the first stack word.
        "an interval behind an object": "arrived f1 d4e0007780e22b0d; answered object f1; ran 1",
        "a float": "arrived 40490fdb; answered r0 3fc90fdb; ran 1",
        "a point set": "arrived 4064100000000000 c06e080000000000; answered nothing; ran 1",
        "a rectangle set":
            "arrived 3ff8000000000000 4004000000000000 4074000000000000 407e000000000000; "
            "answered nothing; ran 1",
        "a point for a point":
            "arrived 4025000000000000 4034800000000000 f1; answered 412c0000 41a20000; ran 1",
        "a rectangle inset":
            "arrived 0 0 4074000000000000 407e000000000000 4034000000000000 4020000000000000 "
            "4046000000000000 4021000000000000; answered 41000000 41a00000 4397c000 43d00000; "
            "ran 1",
        "a size for a size":
            "arrived 4059000000000000 3ff0000000000000; answered 42055555 3eaaaaab; ran 1",
        "an affine transform":
            "arrived 3ff0000000000000 3fe0000000000000 bfe0000000000000 4000000000000000 "
            "4064000000000000 406e000000000000; answered 40000000 bf000000 3f000000 3f800000 "
            "43708000 43208000; ran 1",
        # NSNotFound in a range's location is the guest's own.
        "a range for a range": "arrived 7 9; answered 00000010 7fffffff; ran 1",
        "an index within a range": "arrived f1 3 fffffffffffffff0; answered r0 00000004; ran 1",
        "integers of each width":
            "arrived 64 c8 4d2 fffffffffffed02f fffffffffffffffb 1 3ff8000000000000; "
            "answered r0 ffffffd6; ran 1",
        "a flag for a CGFloat": "arrived 8000000000000000; answered r0 00000000; ran 1",
        "a flag for another": "arrived 39b4484c00000000; answered r0 00000001; ran 1",
        "a method that raises":
            "arrived nothing; declined: exception from -[Ios32ProbeTypedFloat probeRaise:]: "
            "the probe's method raised; ran 1",
        "a CGFloat of the class": "arrived 3ff8000000000000; answered r0 40400000; ran 1",
        # A Method given another body is read again.
        "a CGFloat of another body": "arrived nothing; answered r0 3e000000; ran 1",
        "a CGFloat of the first again": "arrived nothing; answered r0 3f333333; ran 1",
        # And what is left to NSInvocation still arrives.
        "a float written through": "arrived 3fe0000000000000; answered nothing; ran 1",
        "...and what was written": "40000000",
        "a long double":
            "arrived 4004000000000000 4008000000000000; answered nothing; ran 1",
        "an init with a CGFloat": "arrived 4000000000000000; answered object f0; ran 1",
        "a sleep's interval": "arrived 3fe0000000000000; answered nothing; ran 1",
        "a coordinate of doubles":
            "arrived 4041d84189374bc7 406176226809d495; answered nothing; ran 1",
    }
    check("...and is what was sent",
          {k: said.get(k) for k in want if said.get(k) != want[k]}, {})
    m3d = said.get("a 3D transform", "")
    check("sixteen CGFloats arrive in order and come back doubled, last first",
          (m3d.startswith("arrived 3fc0000000000000 3ff2000000000000 "),
           m3d.endswith("402e400000000000; answered 41f20000 41e20000 41d20000 41c20000 41b20000 "
                        "41a20000 41920000 41820000 41640000 41440000 41240000 41040000 40c80000 "
                        "40880000 40100000 3e800000; ran 1")),
          (True, True))
    check("nothing is written outside a struct's buffer, and every send returns, either way",
          [w for w in ("+overrun", "+r0 moved", "+not returned") if w in on or w in off], [])

    def went(out: str) -> dict[str, tuple[int, int]]:
        return {k: (int(n), int(i)) for k, n, i in re.findall(
            r"^  (sends of the .*?)\s\s+(\d+), (\d+) of them an NSInvocation$",
            out, re.M)}
    check("none of the typed shapes' sends is an NSInvocation, where all of them were",
          (went(on).get("sends of the typed shapes"), went(off).get("sends of the typed shapes")),
          ((26, 0), (26, 26)))
    check("the shapes left to NSInvocation are its own either way",
          (went(on).get("sends of the shapes left"), went(off).get("sends of the shapes left")),
          ((5, 5), (5, 5)))
    # The three answers the two ways give differently: the libffi path's are
    # what a send with no float in it has always had.
    def differing(out: str) -> dict[str, str]:
        part = out[out.find("where the two ways answer differently"):out.find("what one costs")]
        return dict(re.findall(r"^  (\S.{0,28}?)\s\s+(\S.*)$", part, re.M))
    said, said_off = differing(on), differing(off)
    differ = {
        "a negative char and short":
            ("arrived fffffffffffffffd c8 fffffffffffffb2e 7 9 0 3ff8000000000000; "
             "answered r0 ffffffd6; ran 1",
             "arrived fd c8 fb2e 7 9 0 3ff8000000000000; answered r0 ffffffd6; ran 1"),
        "a negative char back": ("arrived nothing; answered r0 fffffffd; ran 1",
                                 "arrived nothing; answered r0 000000fd; ran 1"),
        "NSNotFound for a range": ("arrived nothing; answered r0 7fffffff; ran 1",
                                   "arrived nothing; answered r0 ffffffff; ran 1"),
    }
    for label, (typed, invoked) in differ.items():
        check(f"{label} is extended as a send without a float always was",
              (said.get(label), said_off.get(label)), (typed, invoked))

    def cost(out: str) -> dict[str, tuple[bool, int, float]]:
        rows = re.findall(r"^  (\S.{0,28}?)\s\s+(\d+) sends, three times: all answered, "
                          r"ran (\d+), (\d+) an NSInvocation, \d+ laid out; ns a send: (\d+), "
                          r"outside the kernel: (\d+)$", out, re.M)
        return {k: (int(ran) == 3 * int(n), int(inv) // int(n), float(user))
                for k, n, ran, inv, _, user in rows}
    c_on, c_off = cost(on), cost(off)
    kinds = ("a CGFloat set", "a CGFloat asked", "an interval asked", "a point set",
             "a rectangle set", "a point for a point", "a range for a range")
    check("three thousand sends of each, three times, each run once and none an invocation",
          [k for k in kinds if c_on.get(k, (False, 1, 0.0))[:2] != (True, 0)], [])
    check("...and every one an invocation with the switch off",
          [k for k in kinds if c_off.get(k, (False, 0, 0.0))[:2] != (True, 3)], [])
    # Said, not asserted: the machine may be busy.
    for k in ("nothing marshalled",) + kinds:
        if k in c_on and k in c_off:
            print(f"  ns a send outside the kernel, {k}: {c_on[k][2]:.0f} typed, "
                  f"{c_off[k][2]:.0f} through NSInvocation")


@tier("local")
def check_a_sends_call_is_laid_out_once() -> None:
    """The libffi path reads a send's encoding and lays its call out once.

    Every send that reached libffi parsed its Method's encoding a type at a
    time, flattened each struct in it into a vector of fields, built a libffi
    type for each, and had ffi_prep_cif lay the call out -- and all of that
    is the encoding's, the same for every send of the method. A send with a
    rectangle in it paid for it in allocations: the struct table, a vector a
    struct, the element lists.

    What the encoding says is a SendShape, read the first time a signature is
    sent with a given set of widths and kept for the process; a Method's own
    is found again by the Method, compared by its encoding, its body, the
    selector and the name the selector was exchanged with. **m32run
    --typedfloat** sends a method a thousand times and counts the calls laid
    out (ObjCBridge::sendCifsPrepared): one, where there were a thousand; none
    for a second method spelled the same or for the first given another body.
    """
    print("\na send's call is laid out once")
    src = read_source("core/src/bridge/objc_bridge.mm")
    build = src[src.index("void buildSendShape(SendShape& s, const char* enc,"):]
    build = build[:build.index("\n}\n")]
    check("the shape is where the encoding is read and the call laid out, and is counted",
          ("s.ret = parseReturnType(p);" in build,
           "ArgType t = parseType(p);" in build,
           build.index("g_send_cifs_prepared.fetch_add(1, std::memory_order_relaxed);")
           < build.index("if (ffi_prep_cif(&s.cif, FFI_DEFAULT_ABI,"),
           src.count("g_send_cifs_prepared.fetch_add(")),
          (True, True, True, 1))
    check("...with what was wrong kept for an encoding that could not be read",
          [w for w in ("cannot lay out struct return in '", "unsupported return type in encoding '",
                       "cannot lay out struct argument in '",
                       "unsupported argument type in encoding '",
                       's.error = "encoding is missing self/_cmd";',
                       's.error = "ffi_prep_cif failed";') if w not in build], [])
    table = src[src.index("const SendShape* sendShape(const char* enc, const SendWidths& w) {"):]
    table = table[:table.index("\n}\n")]
    check("shapes are kept by the encoding's text and the four widths, for the process",
          ("static auto& shapes = *new std::unordered_map<std::string, "
           "std::unique_ptr<SendShape>>;" in table,
           "w.ll_args << 2 | w.ll_ret << 3));" in table,
           "std::lock_guard<std::mutex> held(lock);" in table,
           "shapes.erase" in src or "shapes.clear" in src),
          (True, True, True, False))
    asked = src[src.index("const void* ObjCBridge::sendShapeFor("):]
    asked = asked[:asked.index("\n}\n")]
    check("a Method's own encoding is found by the Method, compared before it is believed",
          ("if (!method_v || !own_encoding) {\n        return sendShape(enc, widths(" in asked,
           "const bool same = sent.shape && sent.enc == enc && sent.imp == imp && "
           "sent.sel == sel_v &&\n                      sent.exchanged == exchanged;" in asked,
           "if (same && (!asks || sent.cls == cls)) return sent.shape;" in asked,
           "if (same && sent.guest == entry) {" in asked),
          (True, True, True, True))
    eight = read_source("core/src/bridge/objc_bridge/msgsend_body_8.mm")
    nine = read_source("core/src/bridge/objc_bridge/msgsend_body_9.mm")
    check("msgSendBody asks for it, an encoding the receiver was asked for by its text",
          ("sendShapeFor((void*)m, (void*)sel, enc, forwarded.empty(), sel_name, exchanged,"
           in eight,
           eight.index("if (!shape.ret_fields.empty() && !stret) {")
           < eight.index("if (!shape.error.empty()) {")),
          (True, True))
    check("...and parses nothing and lays nothing out itself",
          [w for w in ("parseType(p)", "parseReturnType(p)", "flattenStruct(p,", "ffi_prep_cif(")
           if w in eight[eight.index("sendShapeFor((void*)m,"):] or w in nine], [])
    check("the call is made through the shape's cif, which the send does not write",
          "ffi_cif& cif = has_list ? listed_cif : const_cast<ffi_cif&>(shape.cif);" in nine, True)
    if not PRIMARY_IMAGE.exists():
        check("the probe's app is staged", False, True)
        return
    on, off = _typed_float(), _typed_float(IOS32_TYPED_FLOAT_SENDS="0")

    def laid(out: str) -> dict[str, tuple[int, int]]:
        part = out[out.find("how often a call is laid out"):out.find("what one costs")]
        return {k: (int(ran), int(n)) for k, ran, n in re.findall(
            r"^  (\S.{0,28}?)\s\s+1000 sends, all answered, ran (\d+): laid out (\d+)$",
            part, re.M)}
    check("a thousand sends of a method lay its call out once, where each send did",
          laid(on).get("a method of floats"), (1000, 1))
    check("...a second method spelled the same lays nothing out, nor the first with another body",
          (laid(on).get("another spelled the same"), laid(on).get("the first with another body")),
          ((1000, 0), (1000, 0)))
    check("...and a send with no float in it, which was never an invocation, the same either way",
          (laid(on).get("a method of integers"), laid(off).get("a method of integers")),
          ((1000, 1), (1000, 1)))
    check("an NSInvocation lays nothing out here",
          (laid(off).get("a method of floats"), laid(off).get("another spelled the same")),
          ((1000, 0), (1000, 0)))
    # And the sends timed after their caches are warm lay nothing out at all.
    rows = re.findall(r"^  (\S.{0,28}?)\s\s+\d+ sends, three times: all answered, ran \d+, "
                      r"\d+ an NSInvocation, (\d+) laid out; ", on, re.M)
    check("nine thousand sends of each timed shape lay nothing out",
          (len(rows), [k for k, n in rows if int(n)]), (8, []))


@tier("local")
def check_a_send_reads_the_receivers_isa_once() -> None:
    """A send to a framework's object reads the receiver's isa once.

    The class of a receiver on the host's heap is read through
    vm_read_overwrite, the one read that cannot fault, and that is a trap into
    the kernel: about half a microsecond, where the rest of an ordinary send is
    less. A send made it four times -- for the census at the top, for the class
    the method is looked up on, and twice more to learn that the receiver was
    not a collection being handed a word that is no object, under a selector
    that hands it nothing.

    The first read is kept for the send and the lookup uses it; a special case
    that sends the receiver something on its way through forgets it, and a
    receiver in the guest's window, whose first word this side rewrites, is
    read every time as it was. The two collection tests ask the selector before
    the class. m32run --plainstruct counts the reads over three hundred
    thousand sends of each kind, which a busy machine cannot blur the way it
    blurs a clock.
    """
    print("\na send reads the receiver's isa once")
    if not PRIMARY_IMAGE.exists():
        print("  (no image; skipped)")
        return
    _, out = _plain_struct()
    for what in ("-probeSelf", "-size"):
        m = re.search(rf"(\d+) sends of {what}, three times: all answered, ran (\d+)\n", out)
        check(f"a hundred thousand sends of {what}, three times, each run once and answered",
              bool(m) and int(m.group(2)) == 3 * int(m.group(1)), True)
        r = re.search(rf"isa reads through the kernel, a send of {what}: ([\d.]+)", out)
        t = re.search(rf"ns a send of {what}: (\d+)", out)
        reads = float(r.group(1)) if r else 0.0
        print(f"  {what}: {reads:.2f} isa reads and {t.group(1) if t else '?'} ns a send")
        # One, and a little over for whatever another thread of the process
        # read meanwhile: the count is the process's. It was 4 and 2.
        check(f"...and one read of the isa a send of {what}, not one for each question",
              0.99 <= reads <= 1.2, True)
    src = read_source("core/src/bridge/objc_bridge.mm")
    keep = src[src.index("auto receiverNativeClass = [&]() -> const void* {"):]
    keep = keep[:keep.index("auto forgetReceiverClass = [&] { receiver_isa.cls = nullptr; };")]
    check("the class is kept only outside the guest's window, for the pointer it was read from",
          ("if (p >= memory_.base() && p < memory_.base() + GuestMemory::kAddressSpace) {\n"
           "            return r == stored_isa ? nullptr : nativeClassOf(r);" in keep,
           "if (!receiver_isa.cls || receiver_isa.of != r) {" in keep),
          (True, True))
    # Outside the window the census asks receiverNativeClass, which keeps
    # what it read; inside, the word read to see whether the guest wrote it
    # is the census's too.
    check("the census and the lookup ask for the same read",
          ("            census_class = receiverNativeClass();" in src,
           "            if (p != stored_isa) census_class = nativeClassInIsa(isa, false);" in src,
           "const SendKey key{census_class, sel_name};" in src,
           "const void* rc = receiverNativeClass();\n"
           "        if (rc && (!receiverClassWasKept() || isRegisteredClass(rc))) {\n"
           "            receiver_class = (Class)const_cast<void*>(rc);" in src,
           src.index("const SendKey key{census_class, sel_name};")
           < src.index("receiver_class = (Class)const_cast<void*>(rc);")),
          (True, True, True, True, True))
    # Between the two, nothing reads the receiver's class behind the kept one:
    # a special case that asked nativeClassOf(receiver) itself would be a read
    # the count above only sees for the selectors the probe sends.
    between = src[src.index("auto forgetReceiverClass = [&]"):
                  src.index("receiver_class = (Class)const_cast<void*>(rc);")]
    check("...and no special case between them reads it for itself",
          ("nativeClassOf(receiver)" in between,
           "nativeClassOf((const void*)receiver)" in between),
          (False, False))
    check("a special case that sends the receiver something forgets the class",
          ("forgetReceiverClass();\n            adoptWindow((void*)receiver);" in between,
           "forgetReceiverClass();\n            NSArray* real = [(UIView*)receiver subviews];"
           in between,
           "forgetReceiverClass();\n                if (id use = (id)seedStoreOptions("
           in between,
           "forgetReceiverClass();\n            askForLocationAccess((id)receiver);" in between,
           between.count("forgetReceiverClass();") >= 22),
          (True, True, True, True, True))
    check("the two collection tests ask the selector before the class",
          ("const void* rc = must[0] || must[1] ? nativeClassOf(receiver) : nullptr;" in src,
           "const void* rc = objects_range || objects_all || objects_keys\n"
           "                             ? nativeClassOf(receiver)\n"
           "                             : nullptr;" in src),
          (True, True))


def _guest_bytes(**env: str) -> dict[str, str]:
    """What `m32run --guestbytes` said, by label."""
    import os
    base = {k: v for k, v in os.environ.items() if k != "IOS32_GUEST_BYTES_SEND"}
    r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--guestbytes", "--classes", "0"],
                       capture_output=True, text=True, timeout=300,
                       env={**base, "IOS32_TRACE": "0", **env})
    if r.returncode != 0:
        raise SystemExit(f"m32run --guestbytes failed:\n{r.stdout}\n{r.stderr}")
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
    out = out[out.index("bytes that are an object only to the guest"):]
    return dict(re.findall(r"^  (\S.{0,34}?)\s\s+(\S.*)$", out, re.M))


@tier("local")
def check_the_guests_own_bytes_run_the_guests_methods() -> None:
    """Bytes whose first word is a class of the guest's own are sent its methods.

    libobjc asks nothing of an object but that its first word is a class. The
    blocks runtimes apps linked into themselves before the system had one make
    every block literal out of that: the literal's isa is a class the app
    defines, whose -copy, -retain and -release call the runtime's C functions
    on self as a struct. The send was refused as "guest bytes rather than an
    object", which ended the callback that built the block.

    m32run --guestbytes lays three classes out as an image holds them and
    sends bytes that carry one what a guest sends: with the default the
    class's own method is entered with the bytes as self and the bytes are
    left as they were, NSObject's questions about the isa are answered, and a
    selector only an object could answer is still refused, with the class
    named. A class with an ivar is not run on bytes, a zero after the isa in
    the heap is still an instance made by hand, and in a frame it is not.
    objc_setProperty sends such a value the guest's -copyWithZone: or -retain
    and what it held -release, and _Block_copy moves a literal of such a class
    out of its frame. With IOS32_GUEST_BYTES_SEND=0 each is what it was.
    """
    print("\nthe guest's own bytes run the guest's own methods")
    if not PRIMARY_IMAGE.exists():
        print("  (no image; skipped)")
        return
    on = _guest_bytes()
    off = _guest_bytes(IOS32_GUEST_BYTES_SEND="0")
    check("the probe's classes are made, either way",
          (on.get("the classes"), off.get("the classes")), ("made", "made"))
    check("the switch is read",
          (on.get("such sends are answered"), off.get("such sends are answered")),
          ("yes", "no"))
    refused = "declined: is guest bytes rather than an object, sending "
    check("a method of the class's own is entered with the bytes as self",
          on.get("a method of the class's own"),
          "the guest's method at +0, self the bytes, answered 0x22000000")
    check("...and refused without",
          off.get("a method of the class's own", "").startswith(refused + "probeWord"), True)
    check("its -retain and -release count in the bytes, which stay the guest's",
          (on.get("retain", "").startswith("the guest's method at +0x20, self the bytes"),
           on.get("...the count in the bytes after"),
           on.get("release", "").startswith("the guest's method at +0x30, self the bytes"),
           on.get("...and after the release"),
           on.get("the isa is still the guest's")),
          (True, "0x22000001", True, "0x22000000", "yes"))
    check("...and neither runs without",
          (off.get("...the count in the bytes after"), off.get("...and after the release")),
          ("0x22000000", "0x22000000"))
    check("what NSObject answers from the isa and the address is answered",
          (on.get("self"), on.get("autorelease"), on.get("class"),
           on.get("isKindOfClass: its class"), on.get("isKindOfClass: NSObject"),
           on.get("isKindOfClass: NSString"), on.get("isMemberOfClass: NSObject"),
           on.get("respondsToSelector: its own"), on.get("respondsToSelector: nobody's")),
          ("itself", "itself", "its class", "answered here 0x1", "answered here 0x1",
           "answered here 0", "answered here 0", "answered here 0x1", "answered here 0"))
    description = on.get("description", "")
    check("what only an object could answer is refused, with the class named",
          (description.startswith(refused + "description; its isa is the guest's own "),
           "Ios32ProbeOwnBytes, which has no method of the guest's for it" in description,
           "its isa is the guest's own" in off.get("description", "")),
          (True, True, False))
    check("a copy of the class record is the class",
          on.get("the isa a copy of the record"),
          "the guest's method at +0, self the bytes, answered 0x40000000")
    check("a class with an ivar is not run on bytes",
          (on.get("a class with an ivar", "").startswith(refused + "probeWord"),
           "its isa is the guest's own" in on.get("a class with an ivar", "")),
          (True, False))
    # The hand-made instance is unchanged in the heap; in a frame the bytes
    # are left as they are and the method reads the zero.
    check("a zero after the isa in the heap is still made an instance, either way",
          (on.get("a zero after the isa", "").endswith("as an instance"),
           on.get("...its isa afterwards"),
           off.get("a zero after the isa", "").endswith("as an instance"),
           off.get("...its isa afterwards")),
          (True, "the host's", True, "the host's"))
    check("...and in a frame it is the guest's bytes",
          (on.get("a zero after the isa, in a frame"),
           on.get("...the frame's isa afterwards")),
          ("the guest's method at +0, self the bytes, answered 0", "the guest's"))
    check("objc_setProperty keeps what the guest's -copyWithZone: answered",
          (on.get("a copy property given the bytes"),
           off.get("a copy property given the bytes")),
          ("holds what -copyWithZone: answered", "holds the bytes it was given"))
    check("...and sends -retain to what it is given and -release to what it held",
          (on.get("a retain property given others"),
           off.get("a retain property given others")),
          ("holds them; their count 0x2, the count of what it held 0",
           "holds them; their count 0x1, the count of what it held 0x1"))
    check("a word only asked about is still no block, either way",
          (on.get("such a literal, only asked about"),
           off.get("such a literal, only asked about")),
          ("not a block this side copies", "not a block this side copies"))
    check("_Block_copy moves such a literal out of its frame",
          (on.get("_Block_copy of it"), off.get("_Block_copy of it")),
          ("moved to the heap; its isa the guest's, captured 0x5a5a5a5a",
           "the literal itself, still in its frame"))
    check("...and the copy is sent the guest's methods",
          on.get("...and a send to the copy"),
          "the guest's method at +0, self the bytes, answered 0x50000000")
    # The source: the arm sits after the hand-made instance and before the
    # refusal, and counts the send as every other arm does.
    src = read_source(ROOT / "core/src/bridge/objc_bridge.mm")
    opens = "    // Bytes the guest laid out itself and wrote one of its own classes into,"
    arm = src[src.index(opens):]
    arm = arm[:arm.index("        // A guest block is an object to the guest")]
    check("the arm is behind the hand-made instance and ahead of the refusal",
          (src.index("    // An instance the guest made by hand:") < src.index(opens)
           < src.index("is guest bytes rather than an object, sending"),
           "if (!super) bytes_class = guestBytesClass(recv_handle);" in arm,
           "++messages_;\n                ++guest_bytes_sends_;" in arm,
           "cpu.pc() = imp & ~1u;" in arm),
          (True, True, True, True))
    check("the switch is IOS32_GUEST_BYTES_SEND",
          'getenv("IOS32_GUEST_BYTES_SEND")' in src, True)


@tier("local")
def check_an_alias_is_classified_as_the_selector_it_stands_for() -> None:
    """A displaced original sent under its alias waits as the original does.

    A guest that replaces a framework method and calls through to the
    original is answered with a send of the alias the original was given.
    Whether a send waits for another thread, and so lends the turn, is read
    off the selector's name, and the alias's name is not the selector's: a
    guest's replacement of
    -performSelector:onThread:withObject:waitUntilDone:modes: that calls
    through from a worker waited for the main thread and kept the turn. The
    main thread's perform was declined against it, and what the guest meant
    to run there never ran.

    The classifier reads an alias as the selector it stands for. **m32run
    --aliasblocks** asks it under both names; IOS32_ALIAS_BLOCKS=0 is the arm
    that reads the alias's own.
    """
    print("\nan alias is classified as the selector it stands for")
    src = read_source("core/src/bridge/objc_bridge.mm")
    blocks = src[src.index("bool sendBlocksOutsideTheGuest(id receiver, const char* sel,"):]
    blocks = blocks[:blocks.index("\n}\n")]
    check("the alias is resolved before anything reads the name",
          blocks.index("if (const char* real = selectorAnAliasStandsFor(sel)) sel = real;")
          < min(blocks.index("strcmp(sel,"), blocks.index("waitUntilDoneArg(sel)")), True)
    check("both kinds of alias say what they stand for where they are made",
          ("noteAliasStandsFor(made, was == body_before_.end() ? (const void*)sel : was->second.sel);" in src,
           "noteAliasStandsFor(made, sel);\n"
           "    return g_impl_aliases.emplace(key, made).first->second.c_str();" in src,
           src.count("g_hook_aliases.emplace("), src.count("g_impl_aliases.emplace(")),
          (True, True, 1, 1))
    check("the switch is in docs/debugging.md",
          "`IOS32_ALIAS_BLOCKS=0`" in read_source("docs/debugging.md"), True)
    if not PRIMARY_IMAGE.exists():
        check("the probe's app is staged", False, True)
        return

    def lines(env_changes: dict) -> dict:
        import os  # noqa: PLC0415
        env = dict(os.environ)
        env.pop("IOS32_ALIAS_BLOCKS", None)
        env.update(env_changes)
        r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", "--aliasblocks"],
                           capture_output=True, text=True, env=env, timeout=120)
        if r.returncode != 0:
            raise SystemExit(f"m32run --aliasblocks failed:\n{r.stdout}\n{r.stderr}")
        out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
        out = out[out.find("a displaced perform, sent under its alias"):]
        return dict(re.findall(r"^  (\S.{0,26}?)\s\s+(\S.*)$", out, re.M))

    on, off = lines({}), lines({"IOS32_ALIAS_BLOCKS": "0"})
    check("a perform that waits for the main thread waits under its alias too",
          (on.get("under its own selector"), on.get("under the alias")),
          ("waits", "waits"))
    check("...and on the main thread, where it is called inline, it does not",
          on.get("...on the main thread"), "does not wait")
    check("with IOS32_ALIAS_BLOCKS=0 the alias is read by its own name and keeps the turn",
          (off.get("under its own selector"), off.get("under the alias")),
          ("waits", "does not wait"))


@tier("local")
def check_a_lock_on_a_core_data_object_lends_the_turn() -> None:
    """-lock sent to a context or a coordinator waits with the turn lent.

    Code written before a managed object context had a queue of its own
    shares one context between threads and wraps every use in
    [context lock] ... [context unlock], or in the coordinator's. That
    -lock is a wait for whichever thread holds it. The classifier's lock arm
    listed six classes and answered "does not wait" for any other receiver,
    before the Core Data arm, which lends for every other send to a context,
    was reached. A guest whose operation thread takes the context's lock and
    lends the turn inside a fetch, while its main thread, saving on the way
    out, takes the turn and waits for the lock with it, moved no more.

    The lock arm passes a receiver it does not list on to the arms below,
    and lists the coordinator. **m32run --lockblocks** asks the classifier;
    IOS32_CONTEXT_LOCK=0 is the arm that answers no from the lock arm.
    """
    print("\na lock on a Core Data object lends the turn")
    src = read_source("core/src/bridge/objc_bridge.mm")
    blocks = src[src.index("bool sendBlocksOutsideTheGuest(id receiver, const char* sel,"):]
    blocks = blocks[:blocks.index("\n}\n")]
    arm = blocks[blocks.index("static const char* const kWaitsOnALock[] = {"):]
    arm = arm[:arm.index('if (strcmp(sel, "addOperations:waitUntilFinished:") == 0) {')]
    check("the lock arm answers for the coordinator and passes other receivers on",
          ("if (coordinator && kind(coordinator)) return true;\n            break;" in arm,
           arm.count("return false;"), arm.count("if (!asks_on) return false;")),
          (True, 1, 1))
    check("the Core Data arm is below it, and answers for a context whatever it is sent",
          blocks.index('static Class moc = objc_getClass("NSManagedObjectContext");')
          > blocks.index("static const char* const kWaitsOnALock[] = {"), True)
    check("the switch is in docs/debugging.md",
          "`IOS32_CONTEXT_LOCK=0`" in read_source("docs/debugging.md"), True)
    if not PRIMARY_IMAGE.exists():
        check("the probe's app is staged", False, True)
        return

    def lines(env_changes: dict) -> dict:
        import os  # noqa: PLC0415
        env = dict(os.environ)
        env.pop("IOS32_CONTEXT_LOCK", None)
        env.update(env_changes)
        r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", "--lockblocks"],
                           capture_output=True, text=True, env=env, timeout=120)
        if r.returncode != 0:
            raise SystemExit(f"m32run --lockblocks failed:\n{r.stdout}\n{r.stderr}")
        out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
        out = out[out.find("a lock taken on a Core Data object"):]
        return dict(re.findall(r"^  (\S+)\s\s+(\S.*)$", out, re.M))

    names = ("NSManagedObjectContext", "NSPersistentStoreCoordinator", "NSLock", "NSObject")
    on, off = lines({}), lines({"IOS32_CONTEXT_LOCK": "0"})
    check("-lock waits on a context and on a coordinator, as on an NSLock; not on a plain object",
          tuple(on.get(n) for n in names),
          ("waits", "waits", "waits", "does not wait"))
    check("with IOS32_CONTEXT_LOCK=0 a context's -lock and a coordinator's keep the turn",
          tuple(off.get(n) for n in names),
          ("does not wait", "does not wait", "waits", "does not wait"))


@tier("local")
def check_work_waited_for_on_other_threads_lends_the_turn() -> None:
    """A send that hands work to other threads and waits for it lends the turn.

    -[NSOperationQueue addOperations:waitUntilFinished:] is an add and a wait
    under one name, and the classifier knew the two apart and not together. An
    app's analytics SDK adds an operation from a block of another queue and
    waits for it so; the operation saves to Core Data, which lends the turn,
    and never had it back from the block that waited holding it. The main
    thread was refused at every callback after that and the app stayed in its
    launch. A concurrent enumeration or sort is the same shape: the guest's
    block is called on several threads and the send comes back after all of
    them.

    **m32run --lockblocks** asks the classifier each of them, with the flag
    that makes it wait up and down.
    """
    print("\nwork waited for on other threads lends the turn")
    src = read_source("core/src/bridge/objc_bridge.mm")
    serve = src[src.index("bool ObjCBridge::waitOnMainServingHops(void* receiver_ptr, const char* sel,"):]
    serve = serve[:serve.index("\n}\n")]
    add = serve[serve.index('strcmp(sel, "addOperations:waitUntilFinished:") == 0'):]
    check("on the main thread the operations are added, and waited for with the hops served",
          0 < add.find("addOperations:added waitUntilFinished:NO];") < add.find("!op.isFinished")
          < add.find("runPendingMainHops();"), True)
    if not PRIMARY_IMAGE.exists():
        check("the probe's app is staged", False, True)
        return
    r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", "--lockblocks"],
                       capture_output=True, text=True, timeout=120)
    if r.returncode != 0:
        raise SystemExit(f"m32run --lockblocks failed:\n{r.stdout}\n{r.stderr}")
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
    out = out[out.find("work handed to other threads and waited for"):]
    said = dict(re.findall(r"^  (\S.*?)\s\s+(waits|does not wait|no such class)$", out, re.M))
    waits = {name for name, answer in said.items() if answer == "waits"}
    check("each waits with its flag up",
          sorted(waits),
          ["a sort, concurrent", "entries, concurrent", "objects at indexes, concurrent",
           "objects, concurrent", "operations, waited for"])
    check("...and not with it down, nor for a class that only has the name",
          sorted(name for name, answer in said.items() if answer == "does not wait"),
          ["a sort, stable", "another class, concurrent", "objects at indexes, in order",
           "objects, in order", "objects, reversed", "operations, another class",
           "operations, not waited for"])


@tier("local")
def check_a_known_selector_does_not_walk_the_guests_method_lists() -> None:
    """A send to a method the bridge has a record of reads no method list.

    A send from guest code to one of the guest's own methods is branched to:
    nothing is converted. msgSendBody asks two things on the way. The guest's
    own method lists, read out of guest memory a name at a time
    (guestImpByWalking), because a class made from a Swift image does not
    always give its methods up to the registration; and guest_imps_, what the
    bridge recorded as each class was registered. The lists' answer is taken
    only where neither guest_imps_ nor guest_imps_withdrawn_ has the selector
    anywhere up the receiver's classes -- an exchange that gave a method a
    framework's body must not be answered out of the image's list -- and the
    lists were read first, on every send, and the answer dropped.

    What that cost depends on the receiver. An instance of a registered class
    carries the host's isa, eight bytes, and the walk read its low half as a
    class_t: nothing is mapped there as a rule and it stopped at once. A class
    carries its metaclass's address, and every class method a guest sent
    itself read the metaclass's list as far as the method -- a string copied
    out of guest memory and compared for each name before it.

    Whether the selector is known is asked first, and the lists are walked
    where it is not. **m32run --sendwalks** lays classes out as an image holds
    them, sends each a thousand times as guest code does and counts the walks
    and the names read; then a method only the list holds and an object whose
    class was never made, which the lists still answer. Before: a thousand
    walks for each of the first four, and seven thousand names for a class
    method that is seventh on its list.
    """
    print("\na known selector does not walk the guest's method lists")
    src = read_source("core/src/bridge/objc_bridge.mm")
    at = src.index("        // What the guest's own runtime would have found, before what this\n")
    arm = src[at:src.index("            // A class whose method an exchange gave a framework body defines", at)]
    check("whether the selector is known is asked of both maps, before the walk",
          ("guest_imps_.count(k) != 0 || guest_imps_withdrawn_.count(k) != 0" in arm,
           arm.index("guest_imps_withdrawn_.count(k)") < arm.index("guestImpByWalking(")),
          (True, True))
    check("the lists are walked only where it is not, and their answer is the method",
          ("if (!known_at && !super && !isHandle(recv_handle) && !Loader::isTrap(recv_handle) &&"
           in arm,
           arm.count("guestImpByWalking("),
           "cpu.pc() = imp & ~1u;" in arm),
          (True, 1, True))
    check("the registered methods are looked up from the class that has the entry",
          "for (Class c = known_at; c; c = class_getSuperclass(c)) {" in arm, True)
    if not PRIMARY_IMAGE.exists():
        check("the probe's app is staged", False, True)
        return
    r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", "--sendwalks"],
                       capture_output=True, text=True, timeout=120)
    if r.returncode != 0:
        raise SystemExit(f"m32run --sendwalks failed:\n{r.stdout}\n{r.stderr}")
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
    out = out[out.find("what a send from guest code to a guest's own method reads on the way"):]
    said: dict[str, tuple[int, ...]] = {}
    for part in re.split(r"^ (?=\S)", out, flags=re.M)[1:]:
        head, _, rest = part.partition("\n")
        said[head.strip()] = tuple(
            int(n) for n in re.findall(r"^  \S.*?\s\s+(\d+)$", rest, re.M))
    # Each: how many of the thousand arrived at the method, the walks, the names read.
    for what in ("an instance, a method of its class (1000 sends)",
                 "an instance of the subclass, the method it inherits (1000 sends)",
                 "the class, a method of its metaclass (1000 sends)",
                 "the subclass, the class method it inherits (1000 sends)",
                 "...and the method the bridge does know, after it (1000 sends)"):
        check(f"{what}: every one arrives, no list walked, no name read",
              said.get(what), (1000, 0, 0))
    check("a method only the class's list holds is found by walking it, every send",
          said.get("the class, a method only its list holds (1000 sends)"), (1000, 1000, 3000))
    check("an object whose class was never made is answered from its lists, every send",
          said.get("an object whose class was never made, its method (1000 sends)"),
          (1000, 1000, 2000))
    check("the probe says how long a hundred thousand sends took, which nothing asserts",
          len(re.findall(r"^  timing: .* 100000 sends: [0-9.]+ ms, \d+ ns a send$", out, re.M)),
          4)


def _send_walks(**env: str) -> tuple[dict[str, tuple[int, ...]], str]:
    """What `m32run --sendwalks` counted, by heading, and all it said."""
    r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", "--sendwalks"],
                       capture_output=True, text=True, timeout=120, env={**os.environ, **env})
    if r.returncode != 0:
        raise SystemExit(f"m32run --sendwalks failed:\n{r.stdout}\n{r.stderr}")
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
    out = out[out.find("what a send from guest code to a guest's own method reads on the way"):]
    said: dict[str, tuple[int, ...]] = {}
    for part in re.split(r"^ (?=\S)", out, flags=re.M)[1:]:
        head, _, rest = part.partition("\n")
        said[head.strip()] = tuple(
            int(n) for n in re.findall(r"^  \S.*?\s\s+(\d+)$", rest, re.M))
    return said, out


@tier("local")
def check_a_registered_class_is_read_without_the_kernel() -> None:
    """The isa of a class the runtime registered is read where it stands.

    readIsa reads a receiver's first word without being able to fault. Inside
    the guest's window that is a load, once the page is known readable;
    outside it, it is vm_read_overwrite, a trap into the kernel and about half
    a microsecond. A class is outside the window -- the guest's own classes
    are the stand-ins this side registered, on the host's heap or in an image
    -- so every class method and every +alloc a guest sent paid the trap,
    which was three quarters of what such a send cost.

    A class in isRegisteredClass's set is the runtime's record of it and is
    never given back while it is there: the guest's objc_disposeClassPair
    keeps the class. readIsa peeks at the set -- without counting, without
    reading the runtime's list, without remembering a no -- and loads the word
    of a class it finds. An instance on the host's heap is never in the set
    and is read through the kernel, once a send, as it was.
    **m32run --sendwalks** sends a guest's class, its subclass and a
    framework's class a thousand messages each and counts the reads.
    IOS32_CLASS_ISA_DIRECT=0 sends a class's read through the kernel again.
    """
    print("\na registered class is read without the kernel")
    src = read_source("core/src/bridge/objc_bridge.mm")
    body = src[src.index("static bool readIsa(const void* obj, uintptr_t* out) {"):]
    body = body[:body.index("uint64_t ObjCBridge::isaKernelReads() {")]
    check("readIsa peeks at the set of registered classes, after the window and before the trap",
          ("if (class_direct && isRegisteredClass(obj, false, true)) {" in body,
           body.index("w->readable(at - base, sizeof *out)")
           < body.index("isRegisteredClass(obj, false, true)")
           < body.index("g_isa_kernel_reads.fetch_add(1")),
          (True, True))
    ask = src[src.index("static bool isRegisteredClass(const void* cls, bool note = false, "
                        "bool peek = false) {"):]
    ask = ask[:ask.index("if (!note) g_class_asks.fetch_add(1")]
    check("a peek answers from the set as it stands: not counted, the list not read",
          "    if (peek) {\n        std::lock_guard<std::mutex> lock(mutex);\n"
          "        return classes.count(cls) != 0;\n    }\n" in ask, True)
    check("the guest's objc_disposeClassPair keeps the class, so none leaves the set that way",
          "NSLog(@\"ios32: the guest disposes of a class; it is kept, because \"" in src, True)
    if not PRIMARY_IMAGE.exists():
        check("the probe's app is staged", False, True)
        return
    kinds = ("the class, a method of its metaclass: what the kernel read (1000 sends)",
             "the subclass, the class method it inherits: what the kernel read (1000 sends)",
             "a framework's class, +class: what the kernel read (1000 sends)")
    said, _ = _send_walks()
    for what in kinds:
        check(f"{what}: every one arrives, and the kernel reads no isa", said.get(what),
              (1000, 0))
    said, _ = _send_walks(IOS32_CLASS_ISA_DIRECT="0")
    for what in kinds:
        check(f"IOS32_CLASS_ISA_DIRECT=0: {what}: one read a send, as it was", said.get(what),
              (1000, 1000))
    # And the receiver the set does not hold: see
    # check_a_send_reads_the_receivers_isa_once, which is the other half.
    _, out = _plain_struct()
    r = re.search(r"isa reads through the kernel, a send of -probeSelf: ([\d.]+)", out)
    check("an instance on the host's heap is still read through the kernel, once a send",
          bool(r) and 0.99 <= float(r.group(1)) <= 1.2, True)


@tier("local")
def check_a_send_asks_once_whether_its_receiver_is_an_object() -> None:
    """Whether the receiver is an object is asked once a send.

    msgSendBody has six blocks, one after another, for a receiver that is no
    object: a protocol the guest messages, an instance whose isa the guest
    wrote itself, one it made by hand, the guest's own bytes with a class of
    its own first, a block literal, and the refusal. Each opened with
    messageable(receiver), which for a receiver in the guest's window reads its
    first word and asks isRegisteredClass about it -- a lock and a lookup. An
    ordinary send, whose receiver is an object, asked six times to be told yes
    six times.

    A yes is kept for the send (receiverIsObject): nothing runs between the
    blocks but their own bodies, which a yes skips. A no is asked again each
    time, since the blocks replace the receiver, write its first word and
    register classes. And the class the send is looked up on, read a line
    above by nativeClassOf -- which answers only a class isRegisteredClass has
    that moment said yes to -- is not asked about again where it was read
    there rather than kept from the top of the send.

    **m32run --sendwalks** counts the asks over a thousand sends to an
    instance in the guest's window: ten thousand or nine before, four thousand
    or three now. The odd thousand is objectFor's, which asks once more where
    the low half of the class's address happens to be mapped guest memory, and
    where a class is put is the host's from run to run.
    """
    print("\na send asks once whether its receiver is an object")
    src = read_source("core/src/bridge/objc_bridge.mm")
    body = src[src.index("BridgeResult ObjCBridge::msgSendBody("):]
    body = body[:body.index("\n}\n")]
    at = body.index("    auto receiverIsObject = [&] {\n")
    check("the answer is kept where it is yes, and asked again where it is no",
          "    bool receiver_is_object = false;\n"
          "    auto receiverIsObject = [&] {\n"
          "        if (!receiver_is_object)\n"
          "            receiver_is_object = (const void*)receiver != stored_isa && messageable(receiver);\n"
          "        return receiver_is_object;\n"
          "    };\n" in body, True)
    refusal = body.index('"receiver %#x is guest bytes rather than an object, sending %s "')
    check("the six blocks ask the kept answer, and none of them asks messageable() itself",
          (body[at:refusal].count("!receiverIsObject()"),
           body[at:refusal].count("messageable(receiver)"),
           body[:at].count("messageable(receiver)")),
          (6, 1, 0))
    check("a class read on the line above is not asked about again; one that was kept is",
          ("    auto receiverClassWasKept = [&] {\n"
           "        return receiver_isa.cls && receiver_isa.of == (const void*)receiver;\n"
           "    };\n" in body,
           "if (rc && (!receiverClassWasKept() || isRegisteredClass(rc))) {" in body),
          (True, True))
    if not PRIMARY_IMAGE.exists():
        check("the probe's app is staged", False, True)
        return
    said, _ = _send_walks()
    for what in ("an instance, a method of its class: what was asked (1000 sends)",
                 "an instance of the subclass, the method it inherits: what was asked "
                 "(1000 sends)"):
        got = said.get(what) or (0, 0)
        print(f"  {what}: {got[1]} asks")
        check(f"{what}: every one arrives, and three or four asks a send where there were nine",
              (got[0], 3000 <= got[1] <= 4000), (1000, True))
    got = said.get("the class, a method of its metaclass: what was asked (1000 sends)") or (0, 0)
    check("a class is asked about twice a send, at the top and where the send is looked up",
          got, (1000, 2000))


@tier("local")
def check_a_selector_no_guest_method_has_asks_no_class() -> None:
    """A send of a selector no guest method has asks no class for one.

    A send is the guest's own method's where guest_imps_ has the selector for
    a class up the receiver's chain, and is kept from the guest's method lists
    where guest_imps_withdrawn_ has it. msgSendBody asked both maps at each
    class from the receiver's up, two searches of a tree a class, before it
    did anything else with the send -- and a send to a framework's object is
    nearly always of a selector the guest has no method for on any class, so
    every class said no.

    guest_imp_sels_ is every selector that has ever been a key's in either
    map, added to by each place that writes one and never taken from. The
    selector is asked of it first, and a no is the answer for the whole chain.
    It is a superset: a selector whose entries have gone is still in it and
    walks the chain as it did.

    **m32run --sendwalks** makes a class of the host's two below NSObject and
    sends an instance a selector nothing of the guest's has, a thousand times:
    three thousand classes asked before, none now. A selector a guest class
    has too still asks the three, and the guest's own sends still arrive.
    """
    print("\na selector no guest method has asks no class")
    src = read_source("core/src/bridge/objc_bridge.mm")
    at = src.index("        // What the guest's own runtime would have found, before what this\n")
    arm = src[at:src.index("            // A class whose method an exchange gave a framework body defines", at)]
    check("the selector is asked of the set before any class is asked of the maps",
          ("        Class known_at = nil;\n"
           "        if (guest_imp_sels_.count((const void*)sel) != 0) {\n"
           "            for (Class c = cls; c && !known_at; c = class_getSuperclass(c)) {\n"
           in arm,
           arm.count("guest_imps_withdrawn_.count(k)")),
          (True, 1))
    # Every writer. An entry is put into guest_imps_ by assignment and into
    # guest_imps_withdrawn_ by insert, nowhere else and no other way; one that
    # puts back what a refused class_addMethod displaced writes a key the same
    # function has noted already.
    everything = src + read_source("core/include/ios32/objc_bridge.h")
    writes = re.findall(r"^.*\bguest_imps_\[[^\n]*\] = [^\n]*$", everything, re.M)
    withdrawn = re.findall(r"^.*\bguest_imps_withdrawn_\.(?:insert|emplace)\([^\n]*$",
                           everything, re.M)
    check("the places that write a guest method's entry, or a withdrawn one",
          (sorted(w.strip() for w in writes), [w.strip() for w in withdrawn]),
          (["guest_imps_[key] = imp;", "guest_imps_[key] = t->guest_imp;",
            "guest_imps_[{(const void*)target, (const void*)sel}] = imp;",
            "if (had_imp) guest_imps_[key] = old_imp;"],
           ["guest_imps_withdrawn_.insert(key);"]))
    check("...each notes its selector first, and the put-back is of a key noted above it",
          ("noteGuestImpSelector(key.second);\n    guest_imps_[key] = imp;" in everything,
           "noteGuestImpSelector(key.second);\n"
           "                    guest_imps_[key] = t->guest_imp;" in everything,
           "noteGuestImpSelector((const void*)sel);\n"
           "        guest_imps_[{(const void*)target, (const void*)sel}] = imp;" in everything,
           "noteGuestImpSelector(key.second);\n"
           "                    guest_imps_withdrawn_.insert(key);" in everything,
           everything.index("noteGuestImpSelector(key.second);\n    guest_imps_[key] = imp;")
           < everything.index("if (had_imp) guest_imps_[key] = old_imp;")),
          (True, True, True, True, True))
    check("nothing is taken from the set",
          re.findall(r"guest_imp_sels_(?:\.(?!count\b|insert\b)\w+| = )", everything), [])
    if not PRIMARY_IMAGE.exists():
        check("the probe's app is staged", False, True)
        return
    said, _ = _send_walks()
    check("a framework's object, a selector no guest method has: answered, no class asked",
          said.get("a framework's object, a selector no guest method has: the classes asked "
                   "(1000 sends)"), (1000, 0))
    check("...a selector a guest class has too: answered, its three classes asked a send",
          said.get("a framework's object, a selector a guest class has too: the classes asked "
                   "(1000 sends)"), (1000, 3000))
    check("a guest's instance still arrives at the method it inherits, two classes asked",
          said.get("an instance of the subclass, the method it inherits: the classes asked "
                   "(1000 sends)"), (1000, 2000))
    check("...and a class at its class method, one",
          said.get("the class, a method of its metaclass: the classes asked (1000 sends)"),
          (1000, 1000))
