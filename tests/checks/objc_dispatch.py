"""The Objective-C bridge: the imports dispatchBody answers."""

from __future__ import annotations

import os
from pathlib import Path
import re
import struct
import subprocess

from tests.harness import M32RUN, PRIMARY_IMAGE, ROOT, check, read_source
from tests.harness import tier  # noqa: E402
from tools import fixtures
from tools.m32 import MachO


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
def check_a_method_is_answered_for_its_holder() -> None:
    """method_get/setImplementation answer for the class whose list holds it.

    Not the class it was looked up from. A category may take
    -willMoveToSuperview: from UIImageView (UIView's Method), add its own to
    UIImageView, then ask the Method for "the original" -- and asked by (class,
    selector) it got its own addition back and recursed.
    """
    print("\na Method's own class")
    src = read_source("core/src/bridge/objc_bridge.mm")
    fn = src[src.index("void* ObjCBridge::methodHolder(const void* m) const {"):]
    fn = fn[:fn.index("\n}\n")]
    check("the holder is the class whose own list has the Method",
          "class_copyMethodList(c, &n)" in fn and "list[i] == (Method)m" in fn, True)
    case = src[src.index('if (sym == "_method_getImplementation" || sym == "_method_setImplementation" ||'):]
    case = case[:case.index("case 34: {")]
    check("...and both get and set ask about it",
          case.count("void* holder = methodHolder((const void*)m);") == 2 and
          "addGuestMethod(holder, sel_getName(method_getName(m))," in case, True)


@tier("anywhere")
def check_a_nameless_delegate_comes_from_the_application() -> None:
    """UIApplicationMain with an application class and no delegate class.

    A main() may name an application class and nil, and that class's -init
    makes the delegate and sets it; with no main nib either, the launch was
    refused as "no delegate class and no main nib delegate". The application is
    made first, and its delegate is the one launched.
    """
    print("\na nameless delegate comes from the application")
    src = read_source("core/src/bridge/objc_bridge.mm")
    i = src.index("auto makePrincipal = [&]() -> id {")
    arm = src[i:i + 2600]
    check("the application is made, and its delegate stands in for the nib's",
          ("app_delegate = (id)launched_delegate_;" in arm,
           "if (!from_nib) from_nib = app_delegate;" in arm,
           arm.index("makePrincipal()") < arm.index("if (!loadMainNib(&from_nib)) return r;")),
          (True, True, True))
    # The application's -setDelegate: went on to the launcher's own
    # UIApplication, and SwiftUI's was handed the guest's delegate.
    k = src.index('strcmp(sel_name, "setDelegate:") == 0 &&\n            classDescendsFrom(receiverNativeClass(), objc_getClass("UIApplication"))')
    sd = src[k:k + 600]
    check("...and the application's -setDelegate: is kept as the guest's, not the launcher's",
          ("launched_delegate_ = (void*)given;" in sd, "returnToGuest(interpreter, 0);" in sd),
          (True, True))
    # A guest's own -[UIApplication exit] may send -terminateWithSuccess, which
    # on the launcher's application ended the launcher.
    k = src.index('strcmp(sel_name, "terminateWithSuccess") == 0 ||')
    tw = src[k:k + 700]
    check("...and a guest asking the application to terminate ends only its session",
          ("ios32::noteGuestExited(0);" in tw, "return result;" in tw),
          (True, True))
    # And asked for by name through -performSelector:, which went past that
    # arm to the launcher's application: a guest's quit button may do that.
    k = src.index('(!strcmp(sel_getName(target), "terminateWithSuccess") ||')
    pf = src[k:k + 800]
    check("...by -performSelector: too",
          ("ios32::noteGuestExited(0);" in pf, "return result;" in pf,
           'objc_getClass("UIApplication")' in pf),
          (True, True, True))


@tier("anywhere")
def check_dispatch_once_waits_for_its_block() -> None:
    """dispatch_once marked its predicate done before the block ran, so a
    second thread arriving while the first was inside it went past and used a
    shared instance the block had not finished making. Latecomers now wait;
    the block's own thread re-entering it is still let through.

    The wait is waitForOnceRunner, which a function-local static's guard
    shares, and libc++'s std::call_once is this call under another name.
    """
    print("\ndispatch_once waits for its block")
    src = read_source("core/src/bridge/objc_bridge.mm")
    body = src[src.index('if (sym == "_dispatch_once" || sym == "_dispatch_once_f") {'):]
    body = body[:body.index("// ---- dispatch time")]
    check("running, done and not started are three states",
          ("constexpr uint32_t kOnceRunning = 1;" in body,
           "memory_.write<uint32_t>(pred, kOnceRunning);" in body,
           "b.memory_.write<uint32_t>(pred, ~0u);" in body),
          (True, True, True))
    check("...and a context that finds it running waits at the gate, unless it is put back to try again",
          ('waitForOnceRunner(interpreter, pred, "dispatch_once", [&] {' in body,
           "if (waited != OnceWait::Again) returnToGuest(interpreter, 0);" in body),
          (True, True))
    wait = src[src.index("ObjCBridge::OnceWait ObjCBridge::waitForOnceRunner("):]
    wait = wait[:wait.index("\n}\n")]
    check("...a guest thread that finds it running tries again after a yield",
          wait.index("libc_.requestYield();") < wait.index("return OnceWait::Again;")
          < wait.index("waitOnMain(interpreter, what, gate, 0.0, [&] { return !running(); });"),
          True)
    check("...and the context already running it is let through",
          wait.index("if (runner == (const void*)current_thread_) return OnceWait::Mine;")
          < wait.index("if (current_thread_) {"), True)
    check("std::call_once is dispatch_once_f by another name",
          '{"__ZNSt3__111__call_onceERVmPvPFvS2_E", "_dispatch_once_f", kSyncSame},' in src, True)


@tier("anywhere")
def check_main_is_entered_as_a_function() -> None:
    """An image linked against iOS 6 or later names main() with LC_MAIN, and
    dyld calls it with argc, argv, envp and the apple strings in r0..r3. The
    launch filled only the stack, which is what crt's start reads, and a
    guest's Unity walked argv+1 for argc-1 = 0xffffffff entries. dladdr
    answered nothing for any address, so il2cpp's image callback knew of no
    image at all.
    """
    print("\nmain entered as a function, and dladdr")
    rt = read_source("core/host/guest_runtime.mm")
    check("the launch passes argc, argv, envp and apple in registers",
          "{1u, kInitialSp + 4, kInitialSp + 12, kInitialSp + 12});" in rt, True)
    src = read_source("core/src/bridge/objc_bridge.mm")
    dl = src[src.index('    if (sym == "_dladdr") {'):]
    dl = dl[:dl.index("    }  // and on into case 16")]
    check("dladdr names the image, its header and the nearest export",
          ("headers[k].first == addr" in dl,
           "name = guestExecutablePath();" in dl,
           "memory_.write<uint32_t>(info + 4, header);" in dl,
           "returnToGuest(interpreter, 1);" in dl),
          (True, True, True, True))


@tier("local")
def check_dladdr_names_a_frameworks_code() -> None:
    """dladdr answers for an address that stands for a framework's code.

    The IMP of a framework's method, asked of the runtime, is a trap: an
    address the guest can branch to and nothing else. So is an imported C
    function's address. On a device both are inside a framework and dladdr
    says which one, by its path, and which symbol. dladdr answered 0 for any
    address outside the guest's own images and wrote nothing, and a caller
    that does not look at what dladdr returns -- an SDK of the era asks where
    -[NSFileManager fileExistsAtPath:] lives and compares dli_fname with
    Foundation's path -- made a string of whatever its stack held.

    m32run --dladdr asks as that caller asks: class_getMethodImplementation,
    then dladdr of the answer. The path is the device's of the guest's era,
    whatever the host calls the same framework, and the base is a stand-in
    mach_header, one per framework.
    """
    print("\ndladdr of an address that stands for a framework's code")
    r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", "--dladdr"],
                       capture_output=True, text=True)
    if r.returncode != 0:
        raise SystemExit(f"m32run --dladdr failed:\n{r.stdout}\n{r.stderr}")
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)

    def line(prefix: str) -> str:
        for ln in out.splitlines():
            if ln.strip().startswith(prefix):
                return ln.strip()[len(prefix):].strip()
        raise SystemExit(f"--dladdr said nothing about {prefix!r}")

    foundation = "/System/Library/Frameworks/Foundation.framework/Foundation"
    check("a framework method's IMP is a trap, and dladdr names its framework and its symbol",
          [line("the IMP is a trap:"),
           line("the IMP of -[NSFileManager fileExistsAtPath:]:")],
          ["yes",
           f'1, dli_fname "{foundation}", dli_sname "-[NSFileManager fileExistsAtPath:]", '
           "dli_saddr the address, dli_fbase a mach_header"])
    check("...the method last asked for, with one header for the framework",
          [line("the IMP of -[NSString lastPathComponent]:"),
           line("one framework, one header:")],
          [f'1, dli_fname "{foundation}", dli_sname "-[NSString lastPathComponent]", '
           "dli_saddr the address, dli_fbase a mach_header", "yes"])
    check("an imported C function's address names the library the guest bound it to",
          line("the address of NSLog:"),
          f'1, dli_fname "{foundation}", dli_sname "NSLog", dli_saddr the address, '
          "dli_fbase a mach_header")
    check("an address that is nothing is still not found, and nothing is written",
          line("an address in no image:"),
          '0, dli_fname "", dli_sname "", dli_saddr another, dli_fbase nothing')
    check("a path is spelled as a device of the era spelled it",
          [line("a Mac's path:"), line("a simulator runtime's path:"),
           line("a library's path:"), line("a path of no system image:")],
          [foundation, "/System/Library/Frameworks/UIKit.framework/UIKit",
           "/usr/lib/libobjc.A.dylib", '""'])
    src = read_source("core/src/bridge/objc_bridge.mm")
    check("both ways a guest asks for an IMP are remembered beside the trap they answer",
          (src.count("noteImpAsked(trap, from, asked);") == 2,
           "noteImpAsked(answer, target, gm_sel);" in src,
           "noteImpAsked(trap, from, asked);" in src),
          (True, True, True))


@tier("anywhere")
def check_an_exchange_reaches_the_guest_to_guest_table() -> None:
    """method_exchangeImplementations is followed by the table guest sends read.

    A send from guest code to a method the guest wrote branches straight to its
    guest_imps_ entry and never asks libobjc, so after an exchange the entry
    still named the method's old body. Three20 exchanges -[UIViewController
    dealloc] with -ttdealloc, which ends in [self ttdealloc] meaning the
    original. A guest that carries it recursed off the bottom of its stack on
    the first controller it released.
    """
    print("\nan exchange reaches the guest-to-guest table")
    src = read_source("core/src/bridge/objc_bridge.mm")
    i = src.index('if (sym == "_method_exchangeImplementations") {')
    arm = src[i:src.index("case 33:", i)]
    check("the runtime is exchanged first", "method_exchangeImplementations(a, b);" in arm, True)
    check("...then each entry is read back from the IMP the runtime now holds",
          "method_getImplementation(m)" in arm and "realm->standing((const void*)now)" in arm, True)
    check("...naming the guest function behind a trampoline",
          "guest_imps_[key] = t->guest_imp;" in arm, True)
    check("...and dropped where the IMP is the framework's",
          "guest_imps_.erase(key);" in arm, True)
    check("...keyed by the class whose own list holds the Method",
          "return (Class)methodHolder((const void*)m);" in arm and
          "const Class holder = holders[which];" in arm, True)
    # The second half: a framework class keeps an exchange past the session.
    # Relaunched, a guest's category re-aimed its trampoline over the swapped-in
    # original, both methods answered with that one trampoline, and its own swap
    # exchanged it with itself.
    check("an exchange on a framework class is remembered",
          "if (on_host) host_exchanges_.push_back({(const void*)a, (const void*)b});" in arm, True)
    down = src[src.index("void ObjCBridge::shutdown() {"):]
    down = down[:down.index("category_displaced_.clear();")]
    check("...and undone at shutdown, latest first, before the categories are put back",
          "for (size_t i = host_exchanges_.size(); i > 0; --i) {" in down
          and down.index("host_exchanges_.size(); i > 0") < down.index("for (const auto& d : category_displaced_)"),
          True)
    # What was put in an exchanged method's place, for its declared types, is
    # taken out again before the exchange it was put there after is undone.
    check("...each once what was set over it since is out of the way",
          down.index("stoodBefore(i);") < down.index("method_exchangeImplementations((Method)host_exchanges_[i - 1].first,"),
          True)
    # And a method touched both ways -- exchanged, then replaced over the
    # exchanged one -- came out of those two passes crossed: a networking
    # library's -af_resume exchanged with -[NSURLSessionTask resume] and a crash
    # reporter's replacement of -resume left -resume on the dead session's
    # -af_resume, and the relaunch's -af_resume called itself until its stack
    # ran out. Each framework method is set, last, to what the session found.
    check("an exchange writes down what both methods were before it",
          ("const IMP before[2] = {method_getImplementation(a), method_getImplementation(b)};" in arm,
           arm.index("const IMP before[2]") < arm.index("method_exchangeImplementations(a, b);"),
           "noteBefore((const void*)holders[which]," in arm),
          (True, True, True))
    note = src[src.index("void ObjCBridge::noteDisplaced("):]
    note = note[:note.index("\n}\n")]
    before = src[src.index("void ObjCBridge::noteBefore("):]
    before = before[:before.index("\n}\n")]
    check("...as does every category and replacement, the first touch alone kept",
          ("noteBefore(cls, sel, was);" in note,
           "if (d.cls == cls && d.sel == sel) return;" in before,
           "classPrefix()" in before),
          (True, True, True))
    down = src[src.index("void ObjCBridge::shutdown() {"):]
    down = down[:down.index("session_before_.clear();") + 1]
    check("...and the shutdown sets each one back last, on the class's own Method",
          ("for (const auto& d : session_before_) {" in down,
           down.index("category_displaced_.clear();") < down.index("for (const auto& d : session_before_) {"),
           "method_setImplementation(own, (IMP)d.was);" in down,
           "class_copyMethodList((Class)d.cls, &n);" in down),
          (True, True, True, True))


@tier("local")
def check_variable_bindings_names_are_a_string() -> None:
    """NSDictionaryOfVariableBindings is handed an NSString, not a C string.

    The macro writes `@"a, b"` and the compiler emits the address of the
    CFString literal itself -- four words whose first is the isa the loader
    binds. Reading bytes at that address spelled out whatever that pointer
    happened to be, and @(...) answers nil for bytes that are not UTF-8; the
    dictionary subscript then raised "key cannot be nil".

    An app can fail to start at all because of it. An -initWithCoder: that asks
    for NSDictionaryOfVariableBindings of one of its views runs while the main
    nib is being decoded, and the raise came back out through -[UIClassSwapper
    initWithCoder:] with the app's first screen half built.
    """
    src = read_source("core/src/bridge/objc_bridge.mm")
    arm = src[src.index('if (sym == "__NSDictionaryOfVariableBindings") {'):]
    arm = arm[:arm.index("\n        returnToGuest(interpreter,")]
    check("the names come from the object at that address",
          "objectFor(cpu.r[0])" in arm, True)
    check("...asked whether it is a string before it is asked anything else",
          "messageable(named)" in arm
          and arm.index("messageable(named)") < arm.index("isKindOfClass:"), True)
    check("...and the bytes are read only when this side knows nothing there",
          "} else if (!named) {" in arm
          and "guestString(cpu.r[0])" in arm, True)
    check("...with a name that is not text refused rather than subscripted",
          "if (!key) break;" in arm, True)

    # The literal a guest passes, read out of its bundle: a CFString whose
    # first word is the isa, which is what made the old reading garbage.
    staged = _staged("variable_bindings", "check_variable_bindings_names_are_a_string")
    if staged:
        app, known = staged
        mo = MachO(app.read_bytes())
        # The -initWithCoder: that binds it builds the literal's address from
        # a movw/movt pair and the pc of the add before it.
        at = known["movw_movt"] + known["add_pc"]
        try:
            isa, _flags, data, ln = struct.unpack("<4I", mo.read(at, 16))
        except Exception:
            isa, data, ln = 1, 0, 0
        check("the guest passes a CFString, not a C string",
              isa == 0 and ln == known["length"], True)
        check("...whose text is the view it is binding",
              mo.cstring(data) if data else "", known["text"])


@tier("local")
def check_host_threads() -> None:
    """Guest threads on host threads of their own, and the pump that does not run them.

    A guest thread was once a suspended interpreter advanced in bites by
    whoever called pumpThreads. It has a host thread instead, which runs it
    start to finish: the same interpreter, the same shims, the same park
    protocol -- a shim asks for a yield and leaves the pc on the trap -- and
    only a different answer to who re-enters it.

    That is what the probe is built around, and it needs no threshold to see:
    **m32run --hthreads never pumps.** A hosted thread finishes with no pump
    anywhere in the process. (Until 2026-12 the cooperative scheduler,
    IOS32_GUEST_THREADS=0, was run beside it as the arm that had to finish
    nothing at all; it is gone.)

    Two bodies, because the interpreter runs the image's own lowered code and
    nothing written at run time, so a start routine here can only be an import
    trap -- the constraint --threads works under too:

      * the pthread_self trap. The thread's exit value is what pthread_self
        answered on that thread, so it has to be the identity pthread_create
        handed out. A host thread that did not bind its context answers with
        the main context's identity, and the guest's own per-thread record then
        has four threads writing through one block. Run one at a time: the body
        is over in microseconds, so four at once would have the first slot
        recycled into the fourth thread and two of them would share an identity
        honestly.
      * the usleep trap. It parks the thread, so this is the whole mechanism
        end to end -- bind, run, park, wake, retry, exit -- and it is what makes
        the concurrency readable without trusting a counter the code under test
        keeps. Four threads each sleeping 300 ms take one sleep between them on
        four cores and four sleeps anywhere else. Sleeping rather than
        computing, so a loaded machine does not blur the two.

    The peak count is reported beside them and is deliberately *not* the proof:
    it says four contexts had host threads at once, which a scheduler could
    report while still running them one at a time. The wall clock cannot be
    faked that way.

    Exclusion between two hosted threads is not re-tested here. A hosted thread
    sets own_host_thread_, which is the same branch adoptGuestContext sets and
    the same branch check_guest_mutex already drives with two host threads and
    a 4 KB witness.
    """
    print("\nguest threads on host threads")
    if not PRIMARY_IMAGE.exists():
        check("the host-thread probe's app is staged", False, True)
        return

    r = subprocess.run(
        [str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", "--hthreads"],
        capture_output=True, text=True, timeout=300,
    )
    if r.returncode != 0:
        raise SystemExit(f"m32run --hthreads failed:\n{r.stdout}\n{r.stderr}")
    on = re.sub(r"\033\[[0-9;]*m", "", r.stdout + r.stderr)

    ident = re.compile(r"(\d+) threads on the pthread_self trap, one at a time: "
                       r"(\d+) finished without a pump")
    own = re.compile(r"(\d+) of (\d+) answered pthread_self with their own identity")
    m, o = ident.search(on), own.search(on)
    check("every guest thread finished with nothing pumping it",
          m and m.group(2), m and m.group(1))
    check("...each answering pthread_self with its own identity",
          o and o.group(1), o and o.group(2))

    sleep = re.compile(r"(\d+) threads sleeping (\d+) us each: (\d+) finished "
                       r"without a pump, in (\d+) ms \(one sleep is (\d+) ms\)")
    m = sleep.search(on)
    check("every sleeping thread woke and exited", m and m.group(3), m and m.group(1))
    # The concurrency claim, and the only one made on the clock. Four threads
    # of one sleep each is 1200 ms run one at a time; the bound is three
    # sleeps, which is far enough from both to mean something on a machine
    # under load and still be a fact about parallelism.
    check("...all four sleeps inside three sleeps' wall clock",
          m and int(m.group(4)) < 3 * int(m.group(5)), True)
    distinct = re.search(r"(\d+) of (\d+) had identities of their own", on)
    check("...and four live threads had four identities",
          distinct and distinct.group(1), distinct and distinct.group(2))

    # A thread that ends runs the destructor of each key it left a value
    # under, and leaves the key null: Mono takes each thread out of its list
    # in one, and a recycled slot's next thread, with the same pthread_self,
    # was found still listed -- a worker asserted in mono-threads.c and the
    # collector then spun trying to stop a thread long gone.
    d = re.search(r"a key destructor on the way out: finished (\w+), block freed (\w+), "
                  r"slot left (0x\w+|0)", on)
    check("a thread's key destructor runs on its way out, and its value is cleared",
          d and (d.group(1), d.group(2), d.group(3)), ("yes", "yes", "0"))

    peak = re.compile(r"(\d+) parks answered, peak (\d+) with host threads")
    m = peak.search(on)
    # A park is the yield-and-retry protocol running on a host thread. Zero of them would mean the sleeping half never
    # took the path it was written for.
    check("the park protocol ran on the host threads", m and int(m.group(1)) > 0, True)
    check("...and four contexts held host threads at once", m and m.group(2), "4")
    # sleep(3) in whole seconds is honoured on a worker as usleep is: one
    # guest's eviction thread respawned itself four million times when it was
    # answered at once.
    whole = re.search(r"a thread sleeping 1 s with sleep\(\): (\w+) after (\d+) ms", on)
    check("a worker's sleep(1) sleeps a second",
          whole and (whole.group(1), int(whole.group(2)) >= 900), ("finished", True))
    # A fault on a thread of its own goes to the guest's SIGSEGV handler, as
    # one in a callback does. Mono's null check is a load it expects to fault;
    # a hosted thread reported it and ended, and the collector then spun
    # stopping a worker that was still in its list.
    seg = re.search(r"a null load on a thread of its own \(0x\w+\): finished (\w+), "
                    r"handed to the guest's handler (\w+)", on)
    check("a null load on a hosted thread is handed to the guest's SIGSEGV handler",
          seg and (seg.group(1), seg.group(2)), ("yes", "yes"))
    # And a worker's Mach receive, which LibcBridge answers as a timeout and
    # a server loop goes round again on: held on the clock like a sleep, a
    # quarter second without MACH_RCV_TIMEOUT and its own milliseconds with
    # it. Answered at once, a receive thread made 2.3 million calls a heartbeat.
    src = read_source("core/src/bridge/objc_bridge.mm")
    park = src[src.index("// ---- sleeping, on a worker"):]
    park = park[:park.index("// The five remaining bridges, tried in turn")]
    # Which import is which is read off its name once, at load: asked on the
    # trap, it was seven compares in front of every GL call.
    waits = src[src.index("uint8_t ObjCBridge::waitsOfImport(const std::string& name) {"):]
    waits = waits[:waits.index("\n}\n")]
    check("...and a worker's mach_msg receive is parked on the clock as well",
          ("const bool mach_receive = waits == kWaitsMach && (cpu.r[1] & 0x2u);" in park,
           'if (sym == "_mach_msg" || sym == "_mach_msg_overwrite") return kWaitsMach;' in waits,
           "memory_.read<uint32_t>(cpu.sp() + 4) / 1e3" in park,
           ": 0.25;" in park,
           "const bool sleep_call = waits == kWaitsSleep;" in park
           and 'sym == "_usleep" || sym == "_nanosleep" || sym == kSleepForSymbol || sym == "_sleep" ||\n'
           '        sym == "_mach_wait_until")\n        return kWaitsSleep;' in waits
           and "(sleep_call || mach_receive)) {" in park),
          (True, True, True, True, True))
    check("...each import's kind read once, at load or at a late trap's first call, and the name asked "
          "only of one not read",
          ("__atomic_store_n(&import_waits_[i], waitsOfImport(s), __ATOMIC_RELAXED);" in src,
           "import_waits_.assign(room, kWaitsUnread);" in src,
           "if (waits == kWaitsUnread) waits = waitsOfImport(sym);" in park,
           [s for s in ('sym == "_mach_msg"', 'sym == "_nanosleep"', 'sym == "_mach_wait_until" ||')
            if s in park]),
          (True, True, True, []))
    # ...and mach_wait_until, whose deadline is in mach_absolute_time's ticks,
    # parked on the clock the same way.
    check("...and a worker's mach_wait_until is held to its deadline",
          ("const uint64_t deadline = cpu.r[0] | (static_cast<uint64_t>(cpu.r[1]) << 32);" in park,
           "return static_cast<double>(deadline - ticks)" in park),
          (True, True))
    # ...and one that asked for no timeout and sends nothing is held for good,
    # as a device holds it. Answered as a timeout, Unity's Mono asserted
    # `result == MACH_MSG_SUCCESS` in its exception server and aborted.
    check("...and a receive with no timeout is never answered on a worker",
          ("const bool mach_receive_forever = mach_receive && !(cpu.r[1] & 0x100u) && "
           "!(cpu.r[1] & 0x1u);" in park,
           "if (mach_receive_forever && now() >= t->sleep_until) t->sleep_until = now() + want;"
           in park),
          (True, True))
    # ...whatever the clock says between the re-arm and the test: a guest's
    # exception server fell through to the timeout, seconds in, when the
    # thread lost the CPU between two readings of it.
    check("...even when the clock moves between the re-arm and the test",
          "if (mach_receive_forever || now() < t->sleep_until) {" in park, True)


@tier("anywhere")
def check_a_semaphore_name_given_back() -> None:
    """sem_unlink takes the name; sem_close and neither of them take the count.

    POSIX is explicit -- the name goes at once and the semaphore lives until
    every process holding it has closed it -- and it is the whole of a very
    common idiom: open with O_CREAT|O_EXCL, unlink immediately, go on using the
    descriptor. Unity's Runtime/Threads/Semaphore.h does exactly that. Ending
    the count in unlink left the port naming nothing, so every wait and post on
    it answered SEM_FAILED and the thread on the other side of the handshake
    was never released.

    And a name nobody gives back. FMOD names its semaphore after the address of
    the object that owns it -- "org.fmod.sem-a218d300" -- and calls neither
    sem_unlink nor sem_close, ever. When the owner is freed and the allocator
    hands the address out again, the create collides with a name whose
    semaphore nothing can reach, and a guest may ask for the same one hundreds
    of times in a row. So a create over a name no thread is parked on
    takes the name; one somebody is waiting on is still refused, because that
    one has a live user and handing it over would strand them.
    """
    print("\na semaphore name given back")
    libc = read_source("core/include/ios32/libc_bridge.h")
    src = read_source("core/src/bridge/objc_bridge.mm")
    check("unlinking takes the name and leaves the count",
          "void semaphoreUnlink(const std::string& name) "
          "{ named_semaphores_.erase(name); }" in libc, True)
    check("...and closing a descriptor takes neither",
          'if (sym == "_sem_close") {' in src
          and "// A descriptor and nothing else. Neither this nor sem_unlink ends the"
          in src, True)
    check("a create over a name nobody waits on takes it",
          "const uint32_t old = libc_.semaphoreNamed(want);" in src
          and "if (t.wait_sem == old) { waited_on = true; break; }" in src
          and "if (old && !waited_on) {" in src, True)
    check("...and one somebody waits on is still refused",
          "that name is taken \"\n                      @\"and something is waiting on it"
          in src, True)


@tier("anywhere")
def check_an_autorelease_pool_is_per_thread() -> None:
    """A pool belongs to the thread that pushed it, so the stack must too.

    An autorelease pool is per thread. One shared stack answered the token test
    against whatever thread pushed last: a guest thread's pop was refused for
    the rest of the run whenever the main thread had pushed since, so its pool
    never drained and everything in it was held for the life of the session.
    The same lesson the trampolines taught -- state a trampoline reads has to
    be the calling thread's.
    """
    print("\nan autorelease pool stack is the pushing thread's")
    hdr = read_source("core/include/ios32/objc_bridge.h")
    check("the stack is reached through an accessor",
          "static std::vector<void*>& guestPoolStack();" in hdr
          and "std::vector<void*> pool_stack_;" not in hdr, True)
    src = read_source("core/src/bridge/objc_bridge.mm")
    body = src[src.index("std::vector<void*>& ObjCBridge::guestPoolStack()"):][:400]
    check("...and it is thread_local",
          "static thread_local std::vector<void*> mine;" in body, True)
    check("push and pop both use it",
          "guestPoolStack().push_back(token);" in src
          and "auto& pools = guestPoolStack();" in src
          and "pool_stack_" not in src, True)


@tier("anywhere")
def check_a_texture_cache_on_the_metal_backend() -> None:
    """CoreVideo's OpenGL ES texture cache answers on the Metal backend.

    The real cache is built inside an EAGLContext and refuses one of Metal's
    ("not a valid sharegroup", -6662). Everyplay asserts on that in
    -allocVideoBuffers with its own context current, and the guest drew through
    nothing after it. The cache is a token there and its textures are ordinary
    GL names filled from the pixel buffer; the other backend still gets the
    real cache.
    """
    print("\na texture cache on the Metal backend")
    src = read_source("core/src/bridge/objc_bridge.mm")
    i = src.index('if (strncmp(sym.c_str(), "_CVOpenGLESTexture", 18) == 0) {')
    arm = src[i:i + 7000]
    check("the cache is a stand-in on the Metal backend and the real one otherwise",
          ("if (metalGlActive()) {" in arm,
           "[[Ios32TextureCache alloc] init]" in arm,
           "CVOpenGLESTextureCacheCreate(" in arm),
          (True, True, True))
    check("...its textures are GL names filled from the pixel buffer",
          ("ios32::cacheTextureFromPixelBuffer(" in arm,
           "t->name_ = name;" in arm,
           'sym == "_CVOpenGLESTextureGetName"' in arm),
          (True, True, True))
    # Entered at the case the arm is in, which is what the entry table is for.
    for name in ("_CVOpenGLESTextureCacheCreate",
                 "_CVOpenGLESTextureCacheCreateTextureFromImage",
                 "_CVOpenGLESTextureGetName"):
        check(f"{name} enters at the case that answers it",
              f'{{"{name}", 138}},' in src, True)
    gl = read_source("core/src/bridge/gles_bridge.mm")
    j = gl.index("uint32_t cacheTextureFromPixelBuffer(")
    body = gl[j:j + 4000]
    check("...uploaded row by row, complete without mipmaps, and the binding put back",
          ("CVPixelBufferGetBytesPerRow" in body,
           "GL_TEXTURE_MIN_FILTER, GL_LINEAR" in body,
           "GL_CLAMP_TO_EDGE" in body,
           "glBindTexture(GL_TEXTURE_2D, static_cast<GLuint>(was));" in body),
          (True, True, True, True))
    # And a released texture is deleted later, under the renderer's lock, by a
    # call that has a context current.
    check("...and a released texture is deleted the next time one is made",
          ("g_cache_doomed.push_back(name);" in gl,
           "glDeleteTextures(static_cast<GLsizei>(doomed.size()), doomed.data());" in body),
          (True, True))


@tier("anywhere")
def check_a_cache_texture_is_its_pixel_buffer() -> None:
    """A texture cache's texture of a one-plane BGRA buffer is the buffer.

    A recorder makes a pixel buffer, asks the cache for a texture of it, draws
    each frame into that texture and appends the buffer to its movie. The real
    cache's texture is the buffer's memory, so what is drawn is what is
    appended. Filled once from the buffer, the stand-in's was a copy, and the
    movie would have been the buffer's first contents over and over.
    """
    print("\na cache texture is its pixel buffer")
    gl = read_source("core/src/bridge/gles_bridge.mm")
    j = gl.index("uint32_t cacheTextureFromPixelBuffer(")
    body = gl[j:gl.index("// The buffer's rows as they are, packed to the width GL reads", j)]
    check("one plane of four-byte texels is made a view of the buffer",
          ("if (plane == 0 && texel == 4) {" in body,
           "if (metalGlTextureFromPixelBuffer(name, pb)) {" in body,
           "g_cache_views[name] = pb;" in body),
          (True, True, True))
    check("...with the binding put back, and a refusal deleting the name and copying",
          (body.count("glBindTexture(GL_TEXTURE_2D, static_cast<GLuint>(was));") == 2,
           "glDeleteTextures(1, &name);" in body),
          (True, True))
    check("...and a released texture is no longer a view of anything",
          "g_cache_views.erase(name);" in gl, True)
    # Read by the guest: what has been drawn is committed first.
    k = gl.index("void cachePixelBufferWillBeRead(void* pixel_buffer) {")
    will = gl[k:gl.index("\n}\n", k)]
    check("a buffer some texture is a view of has the drawing committed before it is read",
          ("viewed |= pb == pixel_buffer;" in will,
           "if (!viewed) return;" in will,
           "GlLock gl_lock;" in will,
           "metalGlCommitDrawn();" in will),
          (True, True, True, True))
    mtl = read_source("core/src/metal_gl.mm")
    m = mtl.index("bool metalGlTextureFromPixelBuffer(uint32_t name, void* pixel_buffer) {")
    fn = mtl[m:mtl.index("\n}\n", m)]
    check("the Metal texture is made on the buffer's IOSurface",
          ("IOSurfaceRef surface = CVPixelBufferGetIOSurface(pb);" in fn,
           "[s.device newTextureWithDescriptor:d iosurface:surface plane:0];" in fn,
           "d.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;" in fn),
          (True, True, True))
    check("...only for one plane of 32BGRA or 32RGBA",
          ("if (CVPixelBufferIsPlanar(pb)) return false;" in fn,
           "case kCVPixelFormatType_32BGRA: fmt = MTLPixelFormatBGRA8Unorm; break;" in fn,
           "case kCVPixelFormatType_32RGBA: fmt = MTLPixelFormatRGBA8Unorm; break;" in fn,
           "default: return false;" in fn),
          (True, True, True, True))
    check("...and marked as another's storage",
          ("t.external = true;" in fn, "bool external = false;" in mtl),
          (True, True))
    # A whole-image upload swaps a texture for a fresh one when the old one may
    # still be read by the frame in flight. A view swapped that way is no longer
    # the buffer's.
    check("a view of a buffer is never swapped for a fresh texture",
          "if (s.enc && !t.cube && !t.external && level == 0 && x == 0 && y == 0 && w == t.w &&"
          in mtl, True)
    # Off the device there is no Metal backend and nothing to view.
    check("...and off-device both answer nothing",
          ("bool metalGlTextureFromPixelBuffer(uint32_t, void*) { return false; }" in mtl,
           "void metalGlCommitDrawn() {}" in mtl,
           "void cachePixelBufferWillBeRead(void*) {}" in gl),
          (True, True, True))


@tier("anywhere")
def check_an_application_can_be_its_own_delegate() -> None:
    """A UIApplication subclass that implements the launch is its delegate.

    iPhone OS 2's shape: an app names its delegate, a subclass of
    UIApplication, as the principal class, no delegate class, and a main nib
    with nothing but File's Owner. It stopped before launching.
    """
    print("\nan application can be its own delegate")
    src = read_source("core/src/bridge/objc_bridge.mm")
    i = src.index("id principal = embedded_ ? makePrincipal() : nil;")
    arm = src[i:i + 1800]
    check("the principal application is the delegate when it implements the launch",
          ('guestImp((void*)principal, "applicationDidFinishLaunching:")' in arm,
           "from_nib = principal;" in arm,
           arm.index("from_nib = principal;") < arm.index('"UIApplicationMain: no delegate class')),
          (True, True, True))
    # And a delegate that has nothing to say of the launch leaves it to the application, as a device does (the
    # probe's fw_application): a game of iPhone OS 2 has a bare NSObject in its main nib for one, and stood at
    # "Loading..." for ever.
    send = src[src.index("    auto sendLaunchCallback = [&](id delegate, "):]
    send = send[:send.index("\n    };\n")]
    asked = send[send.index("if (id const own = (id)guest_application_;"):]
    check("...or when the delegate has a method for neither way of the launch",
          ("own && ![delegate respondsToSelector:with_options] && ![delegate respondsToSelector:plain] &&" in asked,
           "(guestImplements(own, sel_getName(with_options)) || guestImplements(own, sel_getName(plain)))) {" in asked,
           asked.index("delegate = own;") < asked.index("if ([delegate respondsToSelector:with_options]) {")
           < asked.index("launch_result_ = fn(delegate, with_options, app, options);")),
          (True, True, True))
    check("...of the launch alone: what comes before it is the delegate's",
          send.index("fn(delegate, will_finish, app, options);") < send.index("if (id const own = "), True)


@tier("anywhere")
def check_the_trap_histogram_counts_inside_itself() -> None:
    """A trap on an import added after classification is counted inside the array.

    The histogram was sized once, to the import table as it was classified,
    and Loader::trapForSymbol appends to the table for every name looked up
    at run time. dispatchBody counted every trap once the stall watch turned
    counting on, and a later import's count landed on the heap past the
    array: two guests' pointers read one byte late, and Guard Malloc stopped
    the increment itself. Each count is bounded, inline or by a caller that
    checks a table sized the same -- and the tables are now as long as the
    import table can get, so a later import is counted too; see
    check_a_late_import_is_classified_at_its_first_call.
    """
    print("\nthe trap histogram counts inside itself")
    src = read_source("core/src/bridge/objc_bridge.mm")
    sites = [i for i in range(len(src))
             if src.startswith("sym_hits_[import_index].fetch_add(1", i)]
    body = src.index("bool ObjCBridge::dispatchUnlocked(")
    mutex = src.index("const MutexOp op = mutex_op_[import_index];")
    late = [i for i in sites if i > body + 2000]
    check("three counting sites: the guest-mutex path, the unlocked path, dispatchBody",
          (len(sites), len(late)), (3, 1))
    line = src[src.rindex("\n", 0, src.rindex("\n", 0, late[0])) + 1:late[0]]
    check("dispatchBody's is bounded by the histogram's own length",
          "if (counting_traps_.load(std::memory_order_relaxed) && "
          "import_index < sym_hits_.size())" in line, True)
    check("...the other two by their callers, against tables sized with it",
          ("if (!slow && import_index < unlocked_.size()) {" in src,
           "if (!slow && import_index < mutex_op_.size()) {" in src,
           "if (at_load) unlocked_.assign(room, Unlocked::No);" in src,
           "if (at_load) mutex_op_.assign(room, MutexOp::No);" in src,
           "std::vector<std::atomic<uint64_t>> fresh(room);" in src,
           mutex < sites[0]),
          (True, True, True, True, True, True))
    interpreter = read_source("core/src/interpreter.cpp")
    fast = interpreter[interpreter.index("bool Interpreter::fastImport(uint32_t import_index) {"):]
    fast = fast[:fast.index("fast_.hits[import_index]")]
    check("...and the interpreter's by the fast table, which is no longer than it",
          ("if (import_index >= fast_.count) return false;" in fast,
           "t.count = static_cast<uint32_t>(interpreter_fast_.size());" in src,
           "if (at_load) interpreter_fast_.assign(room, FastImport::No);" in src),
          (True, True, True))


@tier("local")
def check_a_late_import_is_classified_at_its_first_call() -> None:
    """An import made at run time is classified like one made at the load.

    A guest may import only dlopen, dlsym and exit and bind every other
    function itself, asking dlsym for each. dlsym answers a
    function this side bridges with a trap made on the spot, past the end of
    the import table as it was loaded. What an import's name decides was read
    once, at the load, into tables of that length: where it enters
    LibcBridge::call and dispatch's own chain, whether it is answered without
    the lock or in the interpreter's loop, which mutex operation it is, its
    count in the histogram. So every call such a guest made walked libc's
    chain from the top with the section taken, strcmp and memcpy stopped the
    loop each time, and the heartbeat counted almost none of its millions of
    traps.

    The tables are as long as the import table can get -- the loader reserves
    room for its run-time traps -- and a late trap's entries are filled in at
    its first call, which dispatch tells by the spin kind it reads first.
    **m32run --lateimport** asks _dlsym for two names its app does not import.
    """
    print("\nan import made at run time is classified at its first call")
    src = read_source("core/src/bridge/objc_bridge.mm")
    hdr = read_source("core/include/ios32/objc_bridge.h")
    fn = src[src.index("void ObjCBridge::classifyImports(uint32_t late) {"):]
    fn = fn[:fn.index("\n}\n")]
    check("every table is as long as the import table can get, and sized only at the load",
          ("const size_t room = loader_.imports().capacity();" in fn,
           sorted(re.findall(r"if \(at_load\) (\w+)\.assign\(room,", fn)),
           "libc_entry_.assign(room, 0);" in fn, "objc_entry_.assign(room, 0);" in fn,
           "std::vector<std::atomic<uint64_t>> fresh(room);" in fn,
           "loader_.imports().size()," in fn or ".assign(loader_.imports().size()" in fn),
          (True, ["import_kinds_", "interpreter_fast_", "mutex_op_", "spin_kind_", "unlocked_"], True, True, True,
           False))
    check("...and every loop over the imports reads the ones asked for",
          (fn.count("for (size_t i = first; i < last; ++i) {"),
           fn.count("for (size_t i = first; mutex_fast_ && i < last; ++i) {"),
           "i < loader_.imports().size(); ++i" in fn, "i < unlocked_.size(); ++i" in fn),
          (5, 1, False, False))
    check("a late trap starts unread, and the spin kind that says so is written last",
          ("if (at_load) spin_kind_.assign(room, kSpinUnread);" in fn,
           fn.index("spin_kind_.assign(room, kSpinUnread)")
           > max(fn.index("mutex_op_.assign(room"), fn.index("fresh(room)"),
                 fn.index("interpreter_fast_.assign(room")),
           "static constexpr uint8_t kSpinUnread = 0xFF;" in hdr),
          (True, True, True))
    door = src[src.index("BridgeResult ObjCBridge::dispatch(Interpreter& interpreter, uint32_t import_index) {"):]
    door = door[:door.index("\n}\n")]
    check("dispatch reads it before anything else and classifies the trap first",
          ("if (__builtin_expect(spin == kSpinUnread, 0)) {\n"
           "        classifyLateImport(import_index);" in door,
           door.index("classifyLateImport(import_index);") < door.index("dispatchCore(")),
          (True, True))
    late = src[src.index("void ObjCBridge::classifyLateImport(uint32_t import_index) {"):]
    late = late[:late.index("\n}\n")]
    check("...which is the load's classification, for that one",
          "classifyImports(import_index);" in late, True)
    if not PRIMARY_IMAGE.exists():
        check("the probe's app is staged", False, True)
        return
    r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", "--lateimport"],
                       capture_output=True, text=True, timeout=120)
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
    got = dict(re.findall(r"^  (\S.{0,43}?)\s\s+(\S.*)$",
                          out[out.find("an import made at run time"):], re.M))
    check("dlsym's answer for a name the app does not import is a trap made after the load",
          got.get("dlsym answers a trap made after the load"), "yes")
    # Before: 1 stop, and then 5 of 5.
    check("its first call goes the long way, and every one after is answered in the loop",
          (got.get("its first call through the loop"), got.get("five more")),
          ("1 stops, the answer right", "0 stops, the answers right"))
    # Before: the top, both times.
    check("...and a libc name enters the chain at its own case from its first call on",
          (got.get("where it enters before its first call"), got.get("...and after it")),
          ("the top", "the case its name has"))


@tier("anywhere")
def check_store_strong_asks_before_it_retains() -> None:
    """objc_storeStrong retains and releases only what is an object.

    A guest stored a word off its own stack in a strong slot, after a proxy of
    its own failed to capture a return value, and the retain took the launcher
    down. objc_retain already asks messageable() first; so does
    objc_storeStrong now, for the new value and for the one it replaces.
    """
    print("\nobjc_storeStrong asks before it retains")
    src = read_source("core/src/bridge/objc_bridge.mm")
    fn = src[src.index('if (sym == "_objc_storeStrong") {'):]
    fn = fn[:fn.index("}  // and on into case 135")]
    check("the new value is retained only if it is an object",
          "if (fresh && !messageable(fresh)) fresh = nil;" in fn, True)
    check("...and the old one released only if it was",
          "if (old && !messageable(old)) old = nil;" in fn, True)


@tier("anywhere")
def check_main_nib_objects_live_with_the_app() -> None:
    """The main nib's own objects are held for the session, as UIKit held them.

    A guest object that nothing points at but a table, which holds its data
    source and delegate without retaining, lives in the main nib alone. Left to
    the autoreleased array, such a controller went at the first drain, and its
    list raised "missing its initial trait collection" when UIKit walked to the
    recycled block.
    """
    print("\nmain nib objects live with the app")
    src = read_source("core/src/bridge/objc_bridge.mm")
    i = src.index('NSString* nib = guestInfoKey(bundle, @"NSMainNibFile");')
    # To the next paragraph rather than a count of characters, which the
    # check for a missing main nib ahead of it once pushed this out of.
    arm = src[i:src.index("// The window in the main nib is the app's entire screen", i)]
    check("the guest's own top-level objects are retained",
          "for (id obj in top) {\n                    [obj retain];\n" in arm, True)
    # A host object's is written down as the guest's, since the handle table
    # keeps nothing of its own past the turn.
    check("...and a host object is, as one the guest took a reference of",
          "if (!isSynthesisedClass((const void*)object_getClass(obj)) &&\n"
          "                        ledgered(handleFor((void*)obj)))\n"
          "                        guestTookReference((const void*)obj);" in arm, True)


@tier("anywhere")
def check_the_principal_class_comes_from_the_plist() -> None:
    """UIApplicationMain with no principal class named takes NSPrincipalClass.

    An app may name its application class in its Info.plist and nowhere else.
    Its view controllers send that application a selector of its own, and its
    main nib connects the application's `window` outlet. With the launcher's
    own application standing in for both, the first was an unknown selector,
    the second made the nib raise, and the app never launched.
    """
    print("\nthe principal class comes from the plist")
    src = read_source("core/src/bridge/objc_bridge.mm")
    body = src[src.index("auto makePrincipal = [&]() -> id {"):]
    body = body[:body.index("return (id)makeGuestApplication((void*)pcls);")]
    check("an unnamed principal class is read from NSPrincipalClass",
          'principal_obj = guestInfoKey((NSBundle*)guest_bundle_, @"NSPrincipalClass");'
          in body, True)
    owner = src[src.index("@implementation Ios32NibOwner"):]
    owner = owner[:owner.index("@end")]
    check("...and the main nib's other outlets go to that application",
          ("- (void)setValue:(id)value forUndefinedKey:(NSString*)key {" in owner,
           "[self.application setValue:value forKey:key];" in owner,
           "owner.application = (id)guest_application_;" in src), (True, True, True))
    # And the owner lives as long as the UIApplication it stands for did. A
    # web view's delegate outlet, connected to File's Owner, held the owner
    # without retaining it; the owner went at the first drain and the web
    # view's first navigation read the freed block as its delegate's class.
    load = src[src.index("Ios32NibOwner* owner = [[[Ios32NibOwner alloc] init] autorelease];"):]
    load = load[:300]
    stop = src[src.index("void ObjCBridge::shutdown() {"):]
    stop = stop[:stop.index("\n}\n")]
    check("...and the owner is kept for the process, its application let go at the session's end",
          ("[mainNibOwners() addObject:owner];" in load,
           "static NSMutableArray* owners = [[NSMutableArray alloc] init];" in src,
           "for (Ios32NibOwner* owner in mainNibOwners()) owner.application = nil;" in stop),
          (True, True, True))


@tier("anywhere")
def check_a_deadlock_is_broken_at_the_main_context() -> None:
    """Two unbounded waits, opposite order: a cycle nothing could see.

    Ownership of a guest mutex is real, and how a context that cannot have one
    waits is three different answers. Two of them had no bound, each for a good
    reason: a holder on a host thread of its own does reach its unlock, so the
    main context may wait for it, and a guest thread with a core of its own may
    wait for anything. Neither reason survives the other one being true at the
    same time -- main holding A and wanting B while the holder of B wants A is
    a cycle, and a cycle is a deadlock however either half got there.

    It shows as a loading that never ends: main on one mutex wanting another,
    a loader thread holding the second and wanting the first, both waits
    growing a second at a time with the guest on its loading screen at fifteen
    frames a second and nothing else wrong anywhere.

    So each context records what it is blocked on while it is blocked, and the
    main context -- the one that must not stop, because its wait holds the run
    loop, the pump and the screen -- asks after every warning whether the
    holder is waiting for something it holds. That is the whole test: a cycle,
    not a timeout. The section is then taken over exactly as branch (3) takes
    one over past its bound, which is the same judgement already made there.

    Not yet seen to fire: the load that produced the cycle stopped producing it
    once the camera it was waiting behind began delivering frames, which is
    itself a hint about what the loader thread was holding that lock for. Kept
    because a hang with no bound is the one failure that leaves nothing to read.
    """
    print("\na deadlock is broken at the main context")
    src = read_source("core/src/bridge/objc_bridge.mm")
    hdr = read_source("core/include/ios32/objc_bridge.h")
    check("a blocked context records what it is blocked on",
          "class MutexWaiting {" in src
          and "LockCount waits_for;" in hdr
          and "LockCount main_waits_for_;" in hdr, True)
    check("...on both of the waits that have no bound",
          src.count("const MutexWaiting waiting(") == 2, True)
    check("...and either half can be asked about",
          "uint32_t ObjCBridge::contextWaitingFor(uint32_t identity) {" in src
          and "if (identity == main_identity_) {" in src, True)
    # The test is the cycle and not the clock: a long section is not a
    # deadlock, and taking one over because it was slow is how two contexts
    # end up inside one critical section for no reason at all.
    check("the breaker is keyed on the cycle, not on a timeout",
          "if (!theirs || guestMutexOwner(theirs) != self) continue;" in src, True)
    check("...and says so where it takes the section",
          "a deadlock; main takes" in src, True)


@tier("anywhere")
def check_a_main_context_cond_wait_waits_for_its_signal() -> None:
    """A pthread condition wait on the main context hands the turn over until it is signalled.

    A guest may run its simulation on a worker in lock step with the frame and
    wait for the worker's signal with no predicate loop; back after one
    handover, the frame drew while a step was reallocating the vector it
    walked.
    """
    print("\na main context cond wait waits for its signal")
    src = read_source("core/src/bridge/objc_bridge.mm")
    hdr = read_source("core/include/ios32/objc_bridge.h")
    i = src.index('if (sym == "_pthread_cond_wait" || sym == "_pthread_cond_timedwait" ||')
    body = src[i:i + 22000]
    main = body[body.index("const uint32_t held_mtx = cpu.r[1];"):]
    main = main[:main.index("returnToGuest(interpreter, expired() ? kETimedOut : 0u);")]
    check("the generation is read before the mutex is released and anything handed over",
          (main.index("const uint64_t gen_at_wait = libc_.condGeneration(cond);")
           < main.index("handOverGuestTurn();"),
           main.index("const uint64_t gen_at_wait = libc_.condGeneration(cond);")
           < main.index("dropHeldCount(main_locks_);")),
          (True, True))
    check("...and the turn is handed over until it moves, the deadline passes or the bound runs out",
          ("while (libc_.condGeneration(cond) == gen_at_wait && !expired() &&" in main,
           "CFAbsoluteTimeGetCurrent() < give_up) {" in main,
           "const double give_up = began + kMainCondWaitSeconds;" in main,
           "const LentTurn lent = lendGuestTurn();" in main,
           "regainGuestTurn(lent);" in main),
          (True, True, True, True, True))
    check("...before the mutex is taken back",
          main.index("while (libc_.condGeneration(cond) == gen_at_wait")
          < main.index("if (held_depth) {\n            const uint32_t self = contextId();"),
          True)
    check("...bounded at half a second, and a wait that ran out is said",
          ("constexpr double kMainCondWaitSeconds = 0.5;" in hdr,
           "uint64_t main_cond_waits_given_up_ = 0;" in hdr,
           "++main_cond_waits_given_up_;" in main,
           "} else if (++main_cond_waits_signalled_ <= 4) {" in main),
          (True, True, True, True))


@tier("anywhere")
def check_a_run_time_delegate_class_is_found_under_the_apps_prefix() -> None:
    """UIApplicationMain finds a delegate class the guest made at run time.

    MonoTouch makes AppDelegate with objc_allocateClassPair, which registers it
    under the app's own prefix.
    """
    print("\na run-time delegate class is found under the app's prefix")
    src = read_source("core/src/bridge/objc_bridge.mm")
    look = src[src.index("Class cls = (Class)classForGuestName(want);"):]
    look = look[:look.index("#if TARGET_OS_IPHONE")]
    check("the app's own prefix is asked before the bare and old-style names",
          (look.index("objc_getClass((classPrefix() + want).c_str())") <
           look.index("objc_getClass(want.c_str())")),
          True)


@tier("anywhere")
def check_a_main_queue_block_waits_for_a_once() -> None:
    """A main-queue block is not drained from inside a dispatch_once block.

    An -init may run in a once and wait there for its worker threads; the wait
    pumped, a main-queue block asked +sharedInstance, and the once (the main
    thread's own) answered it as a recursion with nil.
    """
    print("\na main-queue block waits for a once")
    src = read_source("core/src/bridge/objc_bridge.mm")
    once = src[src.index('if (sym == "_dispatch_once" || sym == "_dispatch_once_f") {'):]
    once = once[:once.index("// ---- dispatch time")]
    check("the once counts itself for this thread while its block runs",
          ("++onces_here_;" in once, "--onces_here_;" in once,
           once.index("++onces_here_;") < once.index("callGuestBlock(0, cpu.r[1]);")),
          (True, True, True))
    # That the drain leaves the main queue's blocks while it does is
    # check_a_category_on_a_framework_class_is_put_back's.


@tier("anywhere")
def check_the_main_nibs_delegate_is_the_apps_once_connected() -> None:
    """The main nib's delegate answers -[UIApplication delegate] from its connection on.

    A nib makes every connection before it sends -awakeFromNib. A view
    controller may build its framebuffer in -awakeFromNib and record the screen
    size through [[UIApplication sharedApplication] delegate], which was nil
    until the whole nib had been read: the screen stayed 0x0.
    """
    print("\nthe main nib's delegate is the app's once connected")
    src = read_source("core/src/bridge/objc_bridge.mm")
    owner = src[src.index("@implementation Ios32NibOwner"):]
    owner = owner[:owner.index("@end")]
    check("the owner reports the connection as it is made",
          "if (self.connected) self.connected(delegate);" in owner, True)
    load = src[src.index("auto loadMainNib = [&](id* nib_delegate) -> bool {"):]
    load = load[:load.index("auto makePrincipal")]
    check("...and the main nib records it as the launched delegate, before the nib is read",
          ("owner.connected = ^(id connected) {" in load,
           load.index("owner.connected = ^(id connected) {")
           < load.index("top = [bundle loadNibNamed:nib owner:owner options:nil];"),
           "launched_delegate_ = (void*)[connected retain];" in load),
          (True, True, True))
    # Whether or not there is a delegate already. UIApplicationMain may have
    # been handed a class, and made an instance of it, before the nib was
    # read; the nib's connection is the application's -setDelegate: all the
    # same, and a controller's -awakeFromNib that keeps the delegate it finds
    # kept the named instance, which the nib's class is no relation of.
    block = load[load.index("owner.connected = ^(id connected) {"):]
    block = block[:block.index("};")]
    check("...replacing one UIApplicationMain made from a class it was handed",
          ("if (connected && connected != (id)launched_delegate_)" in block,
           "!launched_delegate_" in block),
          (True, False))
    named = src[src.index("launching the named delegate without it"):]
    named = named[:named.index("launched_ = true;")]
    check("...held once: the launch takes the connected one as it is",
          ("delegate = nib_delegate;" in named,
           "delegate = [nib_delegate retain];" in named,
           "if ((id)launched_delegate_ != delegate)" in named),
          (True, False, True))
    check("...and a nib that raised leaves the named one the delegate",
          named.index("launched_delegate_ = (void*)delegate;")
          < named.index("if (nib_delegate && nib_delegate != delegate) {"), True)


@tier("anywhere")
def check_getsectdata_answers_from_the_image() -> None:
    """getsectdata finds a section of the main executable.

    A guest's script machine may read its scripts out of a section of its own,
    and stopped on the missing bridge.
    """
    print("\ngetsectdata answers from the image")
    src = read_source("core/src/bridge/objc_bridge.mm")
    arm = src[src.index('if (sym == "_getsectdata" || sym == "_getsectdatafromheader") {'):]
    arm = arm[:arm.index("return r;")]
    check("both spellings are routed and answered from the image's sections",
          ('{"_getsectdata", 26},' in src,
           '{"_getsectdatafromheader", 26},' in src,
           "->findSection(seg, sect)" in arm,
           "memory_.write<uint32_t>(size_out, size);" in arm),
          (True, True, True, True))


@tier("anywhere")
def check_will_finish_launching_comes_first() -> None:
    """-application:willFinishLaunchingWithOptions: is sent, and first.

    iOS 6 added it, and UIKit sends it before whichever of the other two the
    delegate has. An app with no main storyboard key may build its window there
    -- "Main" or "Main-iPad", then -makeKeyAndVisible -- so with nothing
    sending it the launch ended with the launcher's own windows only.
    """
    print("\nwillFinishLaunching")
    src = read_source("core/src/bridge/objc_bridge.mm")
    send = src[src.index("    auto sendLaunchCallback = [&](id delegate, "):]
    send = send[:send.index("\n    };\n")]
    check("sent when the delegate has it, before the did-finish pair",
          send.index('sel_registerName("application:willFinishLaunchingWithOptions:");')
          < send.index("if ([delegate respondsToSelector:will_finish]) {")
          < send.index("fn(delegate, will_finish, app, options);")
          < send.index('sel_registerName("application:didFinishLaunchingWithOptions:");')
          < send.index('SEL plain = sel_registerName("applicationDidFinishLaunching:");'),
          True)
    check("...and it does not decide the launch's result",
          "launch_result_ = fn(delegate, will_finish" not in send, True)


@tier("local")
def check_the_launch_notification_follows_the_launch_callback() -> None:
    """UIApplicationDidFinishLaunchingNotification is posted for a guest's launch.

    UIKit posts it when the delegate has been told of the launch -- by either
    method, or by neither -- and before -applicationDidBecomeActive:. It had
    posted it once, for the launcher, before any guest was loaded, and nothing
    posted it for a guest. A category's +load that subscribes to it and makes
    its objects in the handler, as a game engine's plugins do, never ran the
    handler, and what was sent to those objects later went to nil.

    m32run listens for it as anything in the process does and says how often
    it came and how many calls into the guest were under way when it did.
    IOS32_LAUNCH_NOTIFICATION=0 leaves it unposted.
    """
    import os
    print("\nthe launch notification")
    src = read_source("core/src/bridge/objc_bridge.mm")
    send = src[src.index("    auto sendLaunchCallback = [&](id delegate, "):]
    send = send[:send.index("\n    };\n")]
    post = send.index('postNotificationName:@"UIApplicationDidFinishLaunchingNotification"')
    check("posted after whichever launch method the delegate has",
          send.index("launch_result_ = fn(delegate, with_options, app, options);")
          < send.index("fn(delegate, plain, app);") < post, True)
    check("...the application its object, and what the app was started for its userInfo",
          "object:app\n                        userInfo:options];" in send[post:post + 200], True)
    check("...and then a URL it was started for is opened, unless the delegate said it had seen to that",
          (post < send.index("if (NSURL* url = open_it ? options[UIApplicationLaunchOptionsURLKey] : nil)"),
           "open_it = fn(delegate, will_finish, app, options);" in send,
           "open_it = open_it && launch_result_;" in send), (True, True, True))
    check("...and so is it told of an item of its icon's menu",
          post < send.index("if (id item = open_it ? options[UIApplicationLaunchOptionsShortcutItemKey] : nil) "
                            "tellGuestOfItem((void*)item);"), True)
    check("...and no way out of the callbacks goes round it",
          re.findall(r"\breturn\b[^;]*;", send[:post]),
          ["return !(v && v[0] == '0' && !v[1]);",
           "return;"])
    check("...the one return before it being the switch's and a dead session's",
          "if (!post_did_finish || shut_down_ || died_) return;" in send[:post], True)
    for call in ("sendLaunchCallback(from_nib);", "sendLaunchCallback(delegate, ^{"):
        at = src.index(call)
        check("didBecomeActive is paid after it",
              "payOwedBecomeActive();" in src[at:at + 500], True)
    if not (M32RUN.exists() and PRIMARY_IMAGE.exists()):
        print("  (no m32run or image: the launch is not run)")
        return

    def heard(**env: str) -> tuple[int, int] | None:
        base = {k: v for k, v in os.environ.items() if k != "IOS32_LAUNCH_NOTIFICATION"}
        r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", "--run"],
                           capture_output=True, text=True, env={**base, **env})
        m = re.search(r"launch notification posted (\d+) time\(s\), with (\d+) guest call",
                      r.stdout)
        return (int(m.group(1)), int(m.group(2))) if m else None

    check("a launch posts it once, when the callback has returned", heard(), (1, 0))
    check("IOS32_LAUNCH_NOTIFICATION=0: not posted",
          (heard(IOS32_LAUNCH_NOTIFICATION="0") or (None,))[0], 0)


@tier("anywhere")
def check_an_inherited_method_is_exchanged_on_the_class_asked() -> None:
    """An exchange of a method a framework class no longer owns stays on it.

    A guest may exchange -[UINavigationBar drawRect:] and -layoutSubviews with
    category methods of its own. UINavigationBar inherits both from UIView
    today, so class_getInstanceMethod found UIView's and the exchange went into
    every view, the launcher's own included: its SwiftUI navigation bar
    recursed through the guest's method until the stack ran out. The method is
    first given to the class the guest named and that copy is exchanged.
    """
    print("\nan inherited method is exchanged on the class asked")
    src = read_source("core/src/bridge/objc_bridge.mm")
    arm = src[src.index('if (sym == "_method_exchangeImplementations") {'):]
    arm = arm[:arm.index("method_exchangeImplementations(a, b);")]
    fn = src[src.index("const void* ObjCBridge::methodOfTheClassAsked(const void* m, bool give) {"):]
    fn = fn[:fn.index("\n}\n")]
    check("a framework class's inherited method is copied onto it before the exchange",
          ("const Class asked = owner == method_owner_.end() ? nullptr : (Class)owner->second;" in fn,
           "asked == holder || isSynthesisedClass((const void*)asked)" in fn,
           "class_addMethod(asked, sel, method_getImplementation((Method)m), method_getTypeEncoding((Method)m))" in fn,
           all(f"{m} = (Method)methodOfTheClassAsked((const void*){m}, true);" in arm for m in "ab")),
          (True, True, True, True))
    # And the original it calls through class_getMethodImplementation is the
    # exchanged body itself, under an alias, not a send of whatever selector
    # the caller passes: a guest calls it with @selector(layoutSubviews).
    i = src.index('if (sym == "_class_getMethodImplementation" ||')
    gmi = src[i:i + 7000]
    check("...and class_getMethodImplementation of an exchanged method answers that body",
          ("body_before_.find((const void*)m);" in gmi and "answer = trapForAlias(alias, types);" in gmi,
           'snprintf(made, sizeof made, "ios32impl_%c%s_%s_%lx",' in src,
           'const std::string trap = "_ios32_msgorig_" + alias;' in src,
           "std::map<std::tuple<const void*, const void*, const void*>, std::string> g_impl_aliases;" in src),
          (True, True, True, True))


@tier("anywhere")
def check_the_guest_does_not_list_the_aliases() -> None:
    """class_copyMethodList leaves out the aliases this side put on a class.

    A framework method's implementation is answered by putting the original
    under an alias on the class, and the alias stays for the process. A guest
    that takes the implementation of every method it can list took the first
    launch's aliases as well on the second, each answer made an alias of an
    alias, and the trap reserve ran out.
    """
    print("\nthe guest's method list leaves out this side's aliases")
    src = read_source("core/src/bridge/objc_bridge.mm")
    arm = src[src.index('if (sym == "_class_copyMethodList") {'):]
    arm = arm[:arm.index("returnToGuest(interpreter, arr);")]
    at_copy = arm.index("Method* list = cls ? class_copyMethodList(cls, &n) : nullptr;")
    at_skip = arm.index('if (strncmp(name, "ios32orig_", 10) == 0 || strncmp(name, "ios32impl_", 10) == 0 ||\n'
                        '                strncmp(name, "ios32own_", 9) == 0 || strncmp(name, "setIos32own_", 12) == 0)')
    at_count = arm.index("memory_.write<uint32_t>(out, n);")
    check("the aliases are taken out before the count and the array are written",
          (at_copy < at_skip < at_count,
           "list[kept++] = list[i];" in arm[at_skip:at_count],
           "n = kept;" in arm[at_skip:at_count]),
          (True, True, True))
    # Each family is this side's, and named so by the code that makes them.
    check("...and those are the names the aliases are made with",
          ('snprintf(made, sizeof made, "ios32orig_%c%s_%s",' in src,
           'snprintf(made, sizeof made, "ios32impl_%c%s_%s_%lx",' in src,
           'return "ios32own_" + (accessor.back()' in src and '"set" + capital(ownKey(name)) + ":"' in src),
          (True, True, True))


@tier("local")
def check_runtime_metadata_is_not_asked_whether_it_is_an_object() -> None:
    """A Method, an Ivar and an objc_property_t are handed over without the object test.

    A token for a host pointer is asked, when it is made, whether the pointer
    is an object: the first word is read as an isa and looked up among the
    registered classes, and a word nothing has seen is answered from the
    runtime's whole class list. A property's first word is its name, so one
    class_copyPropertyList cost a class list per property, and a guest that
    walked its class chain up to NSObject spent seconds inside one call while
    its main thread waited for the turn. **m32run --protos** lists a class
    made on the spot and NSObject, and counts the class lists read.
    """
    print("\nruntime metadata is handed over without asking whether it is an object")
    src = read_source("core/src/bridge/objc_bridge.mm")
    fn = src[src.index("uint32_t ObjCBridge::metadataHandle(const void* p) {"):]
    fn = fn[:fn.index("\n}\n")]
    check("a metadata token is minted without the object test",
          ("isNativeObject" in fn, "return mintOpaque(p, " in fn), (False, True))
    method = src[src.index("uint32_t ObjCBridge::methodHandle("):]
    method = method[:method.index("\n}\n")]
    check("a Method's token is one", "return metadataHandle(m);" in method, True)
    # Each handler that answers with the runtime's own record of a class. A
    # Protocol is an object and still goes through opaqueHandle.
    check("the handlers that answer a property or an ivar mint one",
          (src.count("metadataHandle(props[i])"), src.count("metadataHandle(propertyOf("),
           src.count("metadataHandle(ivars[i])"), src.count("metadataHandle(iv)"),
           "opaqueHandle(protos[i])" in src, "returnToGuest(interpreter, opaqueHandle(p));" in src),
          (2, 1, 1, 3, True, True))
    # NSObject lists no property to an app linked before iOS 8.
    r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--protos", "--classes", "0", "--linked-sdk", "8.0"],
                       capture_output=True, text=True, timeout=120)

    def said(what: str) -> int:
        m = re.search(re.escape(what) + r"\s+(-?\d+)\s*$", r.stdout, re.M)
        return int(m.group(1)) if m else -1

    check("a made class's 24 properties are listed, each a token",
          (said("properties listed of a class made now (24)"), said("each is a token (1)")),
          (24, 1))
    check("...for at most one read of the class list",
          0 <= said("...and the class lists read for them (0 or 1)") <= 1, True)
    check("its methods and ivars and three records asked by name likewise",
          (said("its methods listed (24)"), said("its ivars listed (24)"),
           0 <= said("...and the class lists read for those and three asked by name (0 or 1)") <= 1),
          (24, 24, True))
    nso = re.findall(r"^  \.\.\.and the class lists read for them \(0 or 1\)\s+(\d+)\s*$",
                     r.stdout, re.M)
    check("NSObject's properties and methods likewise",
          (said("NSObject has properties and methods to list (1)"),
           len(nso) == 2 and int(nso[1]) <= 1),
          (1, True))
    check("a property's and an ivar's token are still no object where an object goes",
          (said("a property's token is no object (1)"), said("...nor an ivar's (1)"),
           said("...and -isEqual: given one answers no (0)")),
          (1, 1, 0))
    check("...and a protocol's is one", said("a protocol's token is an object (1)"), 1)


@tier("anywhere")
def check_an_imp_asked_of_a_superclass_sends_from_it() -> None:
    """A framework body asked of a class a guest class below overrides is that class's.

    The plain answer, the send trap, looks the selector up from the receiver.
    A weak-reference library of this era gives a subclass of each class it
    watches a -release of its own, and that -release calls
    class_getMethodImplementation(realSuperclass, @selector(release)) with the
    instance of the subclass -- so the send found the subclass's -release again
    and the main stack ran out. Where a guest class below has the selector, the
    answer is the trap -methodForSelector: answers, which sends from the class
    asked the way objc_msgSendSuper does.
    """
    print("\nan IMP asked of a superclass sends from it")
    src = read_source("core/src/bridge/objc_bridge.mm")
    i = src.index('if (sym == "_class_getMethodImplementation" ||')
    gmi = src[i:]
    gmi = gmi[:gmi.index("returnToGuest(interpreter, answer);")]
    at_alias = gmi.index("answer = trapForAlias(alias, types);")
    at_from = gmi.index(": overriddenBelow((const void*)target, (const void*)gm_sel);")
    at_plain = gmi.index("if (!answer)\n                answer = loader_.trapForSymbol(")
    check("after the exchanged alias and before the plain send, an override below sends from the class",
          (at_alias < at_from < at_plain,
           'const void* below = answer || sym != "_class_getMethodImplementation"' in gmi[at_from - 200:at_from],
           'answer = loader_.trapForSymbol(std::string("_ios32_imp_from$") +' in gmi[at_from:at_plain],
           "(class_isMetaClass(target) ? \"+\" : \"\") +" in gmi[at_from:at_plain],
           "if (types && *types != '{') {" in gmi[at_from:at_plain]),
          (True, True, True, True, True))
    # The trap it answers with is the one -methodForSelector: has: a super send
    # from the class it names.
    trap = src[src.index('if (sym.compare(0, 16, "_ios32_imp_from$") == 0) {'):]
    trap = trap[:trap.index("return msgSend(interpreter, true, false, false);") + 50]
    check("...the trap is a super send from the class it names",
          ("Class from = meta ? objc_getMetaClass(name + 1) : objc_getClass(name);" in trap,
           "memory_.write<uint32_t>(sup + 4, handleFor((void*)from));" in trap),
          (True, True))
    # Whether a guest class below has the selector: strictly below, read
    # through an index by selector that is built again when guest_imps_ grows.
    fn = src[src.index("const void* ObjCBridge::overriddenBelow(const void* cls, const void* sel) {"):]
    fn = fn[:fn.index("\n}\n")]
    check("...strictly below, through an index kept with guest_imps_'s size",
          ("if (overrides_indexed_ != guest_imps_.size()) {" in fn,
           "overrides_by_sel_[key.second].push_back(key.first);" in fn,
           "if (c == cls) continue;" in fn,
           "for (Class up = class_getSuperclass((Class)c); up; up = class_getSuperclass(up))" in fn,
           "if ((const void*)up == cls) return c;" in fn),
          (True, True, True, True, True))


@tier("anywhere")
def check_an_instance_the_runtime_makes() -> None:
    """NSAllocateObject builds in the guest heap, as class_createInstance does.

    The two are the same operation under two names -- a class, extra bytes, and
    a zone that has meant nothing since the 64-bit runtime -- and only one of
    them was hand-written. The other was generated, so it called the real
    function: the instance came out of the host's malloc, where no 32-bit
    pointer can name it, and the guest was handed a handle instead. Its own
    methods are then refused, because an instance of a synthesised class
    arriving as a handle is otherwise one from a session that has ended.

    A guest that builds its model with NSClassFromString and NSAllocateObject
    had -init on it declined -- so the model was nil for the whole session and
    every button reached the guest and sent to nothing.

    Claiming the symbol moves it out of the generated table, which is what the
    overlap check requires; check_generated_bridges tests that guarantee from
    the other end.
    """
    print("\nan instance the runtime makes")
    src = read_source("core/src/bridge/objc_bridge.mm")
    check("both names answer the same case",
          'if (sym == "_class_createInstance" || sym == "_NSAllocateObject") {'
          in src, True)
    # And that case is the one the entry table sends it to. A name the table
    # does not list enters the chain at 0 and still arrives, but slowly and by
    # accident rather than by statement.
    check("...and the entry table says so",
          '{"_NSAllocateObject", 50},' in src, True)
    case = re.search(
        r'if \(sym == "_class_createInstance" \|\| sym == "_NSAllocateObject"\) \{'
        r"(.*?)\n    \}", src, re.S)
    body = case.group(1) if case else ""
    check("...allocating out of the guest heap",
          "addr = allocGuest(size);" in body
          and "objc_constructInstance(cls, memory_.host(addr))" in body, True)
    gen = read_source("core/src/bridge/generated_bridges.mm")
    check("...and the generator no longer writes one of its own",
          "_NSAllocateObject" in gen, False)
    refused = (ROOT / "docs/generated_bridges_refused.txt").read_text()
    check("...having refused it to the hand-written bridge",
          "_NSAllocateObject" in refused, True)


_suspend_out: str | None = None


def suspend_probe() -> str:
    """What `m32run --suspend` prints, standard error and all.

    Run once and kept: three checks read it, and it takes half a minute, most
    of it waits for resumes made seconds later on purpose."""
    global _suspend_out
    if _suspend_out is None:
        r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--suspend", "--classes", "0"],
                           capture_output=True, text=True, timeout=300)
        out = re.sub(r"\033\[[0-9;]*m", "", r.stdout + r.stderr)
        if r.returncode != 0:
            raise SystemExit(f"m32run --suspend failed:\n{out}")
        _suspend_out = out
    return _suspend_out


def _said(out: str, prefix: str, then: str | None = None):
    """What follows `prefix` on its line of the --suspend probe -- and, given
    `then`, what follows that on the line straight after it, the two together."""
    pattern = r"(?m)^  " + re.escape(prefix) + r"(.*)$"
    if then is not None:
        pattern += r"\n  " + re.escape(then) + r"(.*)$"
    m = re.search(pattern, out)
    if not m:
        return None
    return tuple(g.strip() for g in m.groups()) if then is not None else m.group(1).strip()


@tier("local")
def check_a_suspended_queue_starts_nothing_until_its_resume() -> None:
    """A queue the guest has suspended starts no block until the resume that
    takes its count to nothing, as libdispatch holds one back.

    A block given to a serial queue of the guest's went straight out to a
    thread of its own (startAsyncBlock), and only the drains asked whether
    its queue was suspended. A measurement app that suspends a serial queue,
    gives it a block, lets an object go and then resumes it read "release,
    resume, block ran" on an iPhone 5 of iOS 9 and "release, block ran,
    resume" here. Now every way a block reaches a queue asks the suspend
    count of the queue and of every queue up its target chain
    (queueSuspended), the resume puts out what was held (queueResumed), a
    dispatch_sync waits for the resume as it waits for a block out, and a
    source cancelled before its first resume runs its cancel handler only
    once it is resumed. The main queue and the global queues are neither
    suspended nor resumed, as libdispatch returns from both calls at once for
    its global objects; and a resume of a queue that is not suspended, which
    libdispatch ends the process for, is said and ignored.

    m32run --suspend asks it through the guest's imports, with blocks that
    are guest code numbering themselves from one count and a resume this
    thread numbers from the same, so that "after the resume" is the order of
    two numbers.

    A dispatch_sync made from a main-queue block -- where the measurement
    app's runner starts each case -- returned at once, the drain's latch
    being set (runQueue), so the app read "sync, returned, resume" where the
    device read "resume, async, sync, returned". The sync now waits wherever
    it is made, and the main thread's wait runs what a device's pool or
    worker would meanwhile -- a source's handler the FIFO holds for the main
    drain, a worker's UI send -- and no main-queue block; a worker's wait no
    longer holds the main drain off. A global queue's dispatch_after, which
    the FIFO held for the main drain too, goes to a thread of its own since
    2026-12-17, handed out by the wait's reap.

    A block given to a serial queue that has blocks due on the FIFO goes
    behind them, which a block given to a queue a drain has just resumed
    asks: the resume puts nothing out inside a drain.
    """
    print("\na suspended queue starts nothing until its resume")
    if not PRIMARY_IMAGE.exists():
        check("the image the probe is run with is staged", False, True)
        return
    said = _said
    out = suspend_probe()
    check("an async block on a suspended serial queue waits for the resume",
          said(out, "a block given to a suspended serial queue has run before the resume: ",
               "...and after it: "),
          ("no", "yes, numbered after the resume: yes"))
    check("...put out by the resume itself, with no pump between",
          said(out, "...put out by the resume, with no pump between: "), "yes")
    check("...and a barrier block behind it runs after it",
          said(out, "a barrier block given behind it runs after it: "), "yes")
    check("a block given behind one its serial queue still owes does not go out past it",
          said(out, "a block given behind a dispatch_after that is due runs after it: "),
          "yes")
    check("a suspend nests: one resume of two leaves the block held",
          said(out, "suspended twice and resumed once, the block has run: ",
               "...and resumed again: "), ("no", "yes"))
    check("an over-resume leaves the queue running and the count where it was",
          said(out, "a resume of a queue not suspended leaves it running: ",
               "...and a suspend after it still holds: "),
          ("yes", "yes, until its resume: yes"))
    check("...and is said once, of that queue alone",
          len(re.findall(r"dispatch_resume of 0x[0-9a-f]+, which is not suspended", out)), 1)
    check("a dispatch_after whose time has passed waits for the resume",
          said(out, "dispatch_after on a suspended queue, its time passed, has run before "
                    "the resume: ",
               "...and after it: "), ("no", "yes"))
    check("a block already running ends, and the one behind it waits for the resume",
          said(out, "a block running when its queue is suspended ends: ",
               "...and the one behind it waits for the resume: "), ("yes", "yes"))
    check("a queue aimed at a suspended queue is held with it",
          said(out, "a block on a queue whose target is suspended has run before the resume: ",
               "...and after it: "), ("no", "yes"))
    check("a group's block and the group's notify wait, and run in that order",
          said(out, "a group's block on a suspended queue, and the group's notify, have run "
                    "before the resume: ",
               "...and after it, the block first: "), ("no, no", "yes"))
    check("a timer source fires only once it is resumed",
          said(out, "a timer source never resumed has fired: ",
               "...and resumed: "), ("no", "yes"))
    check("a data source delivers only once it is resumed",
          said(out, "a data source never resumed, data merged, has run its handler: ",
               "...and resumed: "), ("no", "yes"))
    check("a source cancelled before its first resume runs its cancel handler at the "
          "resume, and never its event handler",
          said(out, "a source cancelled before its first resume has run its cancel handler: ",
               "...and resumed: "), ("no", "yes, and its event handler never: yes"))
    check("a dispatch_sync onto a suspended queue waits for another thread's resume",
          said(out, "a dispatch_sync onto a suspended queue returns before the resume: ",
               "...and its block runs after the block the suspend held, behind the "
               "resume: "), ("no", "yes"))
    # The shape a measurement app's runner has, which the direct one above
    # does not: the sync made from a main-queue block the drain is running.
    check("a dispatch_sync from a main-queue block waits for a guest thread's resume",
          said(out, "a dispatch_sync from a main-queue block onto a suspended queue returns "
                    "before the resume: ",
               "...and its block runs after the block the suspend held, behind the "
               "resume: "), ("no", "yes"))
    check("...and the main-queue block behind it runs only once it has returned",
          said(out, "...and the main-queue block behind it runs once it has returned: "), "yes")
    check("...and waits for a resume a global queue's dispatch_after makes on a thread of "
          "its own, which the wait's reap hands it",
          said(out, "a dispatch_sync from a main-queue block, resumed by a dispatch_after on "
                    "a global queue, returns before the resume: ",
               "...and runs behind the resume and the held block: "), ("no", "yes"))
    check("a guest thread's dispatch_sync waits for a resume a main-queue block makes",
          said(out, "a guest thread's dispatch_sync, resumed by a main-queue block, runs "
                    "behind the resume and the held block: "), "yes")
    check("a main-thread dispatch_sync waits for a worker whose UI send it makes meanwhile",
          said(out, "a dispatch_sync on the main thread, resumed by a worker after a UI send "
                    "of its own, runs behind the resume and the held block: ",
               "...and the send was made by the main context while it waited: "),
          ("yes", "yes"))
    check("...and runs no main-queue block while it waits",
          said(out, "...and a main-queue block given before it has not run while it waited: "),
          "yes")
    check("a block given to a queue a drain has just resumed does not go out past the block "
          "the resume let go",
          said(out, "a block given to a queue a main-queue block has just resumed runs after "
                    "the block the resume let go: "), "yes")
    check("the main queue and a global queue are not suspended",
          said(out, "the main queue suspended runs its block at the next drain: ",
               "a global queue suspended runs its block: "), ("yes", "yes"))


@tier("local")
def check_a_dispatch_sync_waits_for_its_queues_resume_however_long() -> None:
    """A dispatch_sync onto a suspended queue waits for the resume as long as it
    takes, and the session's end ends the wait.

    waitForQueueBlockOut gave a wait for a resume the five seconds it gives a
    block out on another thread, and then went on without it: the sync block
    ran ahead of the blocks the suspend held, while the queue was still
    suspended. An iPhone of iOS 9 waits for the resume however long it takes,
    and for good if none comes. The wait for a resume now has no bound; the
    five seconds are the out block's alone, counted only while nothing holds
    the queue. What ends it is the session's end at any step of the teardown
    -- shut_down_, a guest that died, the hosted threads being stopped, a
    goodbye whose budget is spent -- since quitting has to work whatever the
    guest waits for. It is said once in the log at five seconds, and again
    when the resume lets it go.

    m32run --suspend waits six seconds from the main thread and from a guest
    thread at once, each queue resumed by a guest thread that sleeps first;
    waits in a goodbye whose budget, of a second, runs out; and ends the
    session under a guest thread's wait.
    """
    print("\na dispatch_sync waits for its queue's resume however long it takes")
    if not PRIMARY_IMAGE.exists():
        check("the image the probe is run with is staged", False, True)
        return
    said = _said
    out = suspend_probe()
    check("a main-thread dispatch_sync waits six seconds for the resume, past the five it "
          "once gave up at",
          said(out, "a dispatch_sync on the main thread onto a suspended queue resumed six "
                    "seconds later returns before the resume: ",
               "...and its block runs after the block the suspend held, behind the resume: "),
          ("no", "yes, having waited more than five seconds: yes"))
    check("...and a guest thread's does too",
          said(out, "a guest thread's dispatch_sync onto a suspended queue resumed six seconds "
                    "later runs behind the resume and the held block: "), "yes")
    check("...each said once at five seconds, and once more when it is let go",
          (len(re.findall(r"dispatch_sync on queue 0x[0-9a-f]+ has waited 5 s for the resume "
                          r"of a suspended queue", out)),
           len(re.findall(r"dispatch_sync on queue 0x[0-9a-f]+ is let go after \d+\.\d s", out)),
           "for the resume of a suspended queue and is going on without it" in out),
          (2, 2, False))
    check("a main-thread wait that never ends otherwise ends with a goodbye whose time is spent",
          said(out, "a main-thread dispatch_sync onto a suspended queue never resumed, inside a "
                    "goodbye, ends when the goodbye's time is spent: ",
               "...and the block the suspend holds has not run: "), ("yes", "yes"))
    check("a guest thread's wait that never ends otherwise ends with the session, which stops "
          "the thread at once",
          said(out, "a guest thread's dispatch_sync onto a suspended queue never resumed is "
                    "still waiting: ",
               "...and the session's end stops it at once: "),
          ("yes", "yes, the queue's blocks not run: yes"))
    check("...and no hosted thread is left to finish on its own",
          "has not stopped (guest pc" in out, False)


@tier("local")
def check_a_dispatch_after_goes_to_its_queue_when_its_time_comes() -> None:
    """A dispatch_after's block goes to its queue when its time comes, as a
    dispatch_async's does, and so to a thread of its own for a serial or
    global queue.

    The block waited on the FIFO at the place it was given, and the main
    thread's drain ran it once due, whatever its queue
    (QueuedBlock::wants_thread was false for it): a serial or global queue's
    dispatch_after ran on the main thread, where a device runs it on a thread
    of its pool, and a serial queue's ran ahead of a block given to the queue
    after it and before its time. libdispatch makes a dispatch_after a timer
    that gives the block to its queue when it fires. Now one on any queue
    but the main queue waits timed (QueuedBlock::timed), which no drain runs
    and no thread is handed, and startTimedBlocks gives it to its queue
    through startAsyncBlock when its time comes, earliest first, from every
    reap, dispatch_async and dispatch_sync: on a thread for a serial or
    global queue, behind the queue's other blocks, held by a suspend, on the
    main thread for a queue aimed at the main queue. A time already come is
    a dispatch_async at once. The main queue's waits on the FIFO as before.

    m32run --suspend's blocks say whether they ran on the main thread
    (pthread_main_np, through the guest's trap) beside the number they take.
    """
    print("\na dispatch_after goes to its queue when its time comes")
    if not PRIMARY_IMAGE.exists():
        check("the image the probe is run with is staged", False, True)
        return
    said = _said
    out = suspend_probe()
    check("a serial queue's dispatch_after runs on a thread that is not the main one",
          said(out, "a dispatch_after on a serial queue runs on a thread that is not the main "
                    "one: "), "yes")
    check("...and a global queue's",
          said(out, "...on a global queue: "), "yes")
    check("...and the main queue's and a queue aimed at it on the main thread",
          said(out, "...and on the main queue and a queue aimed at it, on the main thread: "),
          "yes, yes")
    check("a serial queue's dispatch_after joins the queue at its time: after a block given "
          "right after it, before one given after its time",
          said(out, "a dispatch_after on a serial queue busy past its time runs after the async "
                    "block given right after it and before the one given after its time: ",
               "...on a thread that is not the main one: "), ("yes", "yes"))
    check("a suspended queue's dispatch_after waits for the resume, and then runs on a thread "
          "ahead of a block given after its time",
          said(out, "a dispatch_after on a suspended serial queue, its time passed, runs before "
                    "the resume: ",
               "...and after it, on a thread that is not the main one, ahead of a block given "
               "after its time: "), ("no", "yes"))
