"""The Objective-C bridge: the guest turn, threads, mutexes, the stall watch and dispatch queues."""

from __future__ import annotations

import os
import platform
from pathlib import Path
import re
import subprocess
import tempfile

from tests.checks.objc_classes import _FOUNDATION_STUB, _class_image
from tests.harness import M32RUN, PRIMARY_IMAGE, ROOT, asm_image, check, fixture, read_source
from tests.harness import fixture_values, tier  # noqa: E402
from tools.m32 import MachO
from tools.m32 import ObjCImage
from tools.source_unit import read_unit


@tier("local")
def check_uninitialised_view_controllers() -> None:
    """A guest view controller that never called [super init] gets one anyway.

    A guest's -init may store what it needs and return self, with no super send
    in it. In 2013 that was untidy and nothing more: UIViewController's ivars
    stayed zero and -view went straight to the -loadView the subclass wrote.
    Modern UIKit checks the trait collection first and raises, so the first
    message to one of these throws.

    The initialiser is run at the point of use rather than at +allocWithZone:,
    so a guest that does chain is initialised once, by its own code, in its own
    order -- and it is the host class's designated initialiser reached by
    implementation, because -[UIViewController init] sends
    -initWithNibName:bundle: back through the guest's override at a moment the
    guest believes it is already built.
    """
    src = read_source("core/src/bridge/objc_bridge.mm")
    hdr = read_source("core/include/ios32/objc_bridge.h")

    fn = src[src.index("void ObjCBridge::hostInitIfRaw("):]
    fn = fn[:fn.index("\n}\n")]
    check("the host half is given -initWithNibName:bundle: by implementation",
          "class_getMethodImplementation(" in fn and
          "@selector(initWithNibName:bundle:)" in fn, True)
    check("...never -init, which would re-enter the guest's own override",
          "@selector(init)" in fn, False)
    check("...on the nearest class the host owns, not the guest's own",
          "isSynthesisedClass" in fn, True)
    check("...and only when that class is a view controller",
          'objc_getClass("UIViewController")' in fn, True)
    check("...with an initialiser of the guest's own dropping the mark instead",
          'strncmp(sel_name, "init", 4) == 0' in fn, True)
    # The mark says the guest never sent an initialiser through this bridge,
    # which is not the same as nobody having initialised the object: UIKit
    # decodes a controller out of a nib and sends it -view without coming
    # anywhere near this file. Reading the mark alone, a controller out of a nib
    # was given a second initialiser with no nib name in it.
    check("...and only when the host half is still exactly as +alloc left it",
          "class_getInstanceSize(host)" in fn and
          "if (bytes[i]) return;" in fn, True)

    # Both places that build a guest instance mark it, and only view
    # controllers are marked: a mark per allocation would be a set the size of
    # every object the session ever made.
    check("+allocWithZone: for a synthesised class marks what it made",
          "noteUninitialised(made, cls)" in src, True)
    check("...and so does class_createInstance, which is the other one",
          "noteUninitialised(memory_.host(addr), cls)" in src, True)
    mark = src[src.index("void ObjCBridge::noteUninitialised("):]
    mark = mark[:mark.index("\n}\n")]
    check("...but only for a view controller",
          'objc_getClass("UIViewController")' in mark, True)

    # An object being torn down is not one to initialise: a guest -dealloc
    # hands self to a framework, and that is an object argument like any other.
    dealloc = src[src.index("void guestDealloc(id self, SEL cmd) {"):]
    dealloc = dealloc[:dealloc.index("\n}\n")]
    check("a teardown drops the mark before the guest's own dealloc runs",
          "forgetUninitialised(self)" in dealloc, True)
    check("...and a freed block carries nothing forward",
          "forgetUninitialised(obj)" in
          src[src.index("void ObjCBridge::recycleInstance("):][:1200], True)

    # Spent on the last line before the send leaves for a framework -- and for
    # object arguments too, because UIKit sends -view to a controller it is
    # handed without going anywhere near this bridge. Both are read in the
    # send's own body: a helper elsewhere in the bridge may look a method up
    # in the same words.
    body = src.index("BridgeResult ObjCBridge::msgSendBody(")
    spend = src.index("hostInitIfRaw(receiver, (const void*)cls, sel_name);", body)
    call = src.index("Method m = class_getInstanceMethod(cls, sel);", body)
    check("the mark is spent before the message reaches the framework",
          spend < call, True)
    check("...and on an object handed over as an argument as well",
          "hostInitIfRaw(o, object_getClass((id)o), nullptr)" in src, True)
    check("the set is by address, which is why the class is asked again",
          "std::unordered_set<const void*> uninitialised_;" in hdr, True)

    # A guest of the kind it is written for: a view controller whose -init is
    # a few sends and a return, with no objc_msgSendSuper anywhere in it.
    app = fixture("init_without_super")
    known = fixture_values("check_uninitialised_view_controllers") if app.exists() else None
    if known is not None:
        mo = MachO(app.read_bytes())
        img = ObjCImage(mo)
        cls = next((c for c in img.classes
                    if c.name == known["controller"]), None)
        check("the guest's controller is a UIViewController subclass",
              cls is not None and cls.superclass_name == "UIViewController", True)
        init = next((m for m in cls.methods if m.name == "init"), None) if cls else None
        check("...whose -init is one of the ones with an initialiser to answer for",
              init is not None, True)
        if init is not None:
            asm = subprocess.run(
                ["otool", "-tvV", "-arch", "armv7", str(app)],
                capture_output=True, text=True).stdout
            starts = sorted({m.addr for c in img.classes for m in c.methods})
            end = next((a for a in starts if a > init.addr), init.addr + 0x100)
            body = [ln for ln in asm.split("\n")
                    if re.match(r"^[0-9a-f]{8}\t", ln)
                    and init.addr <= int(ln[:8], 16) < end]
            check("...and it never sends to super",
                  any("objc_msgSendSuper" in ln for ln in body), False)


@tier("anywhere")
def check_a_slot_is_reused_only_once_its_thread_has_gone() -> None:
    """createThread joins a recycled slot's host thread only after it exited.

    The join is made inside the section. A slot can be marked done while its
    host thread is still in a send, waiting to re-enter the bridge after a
    host call: the join waited for it and it waited for the section.
    """
    print("\nreusing a guest thread's slot")
    src = read_source("core/src/bridge/objc_bridge.mm")
    fn = src[src.index("uint32_t ObjCBridge::createThread(uint32_t start, uint32_t arg, uint32_t queue, bool joinable) {"):]
    fn = fn[:fn.index("\n}\n")]
    check("a done slot whose host thread has not exited is passed over",
          "threads_[i].exited.load(std::memory_order_acquire) == 0" in fn and
          fn.index("exited.load") < fn.index("threads_[slot].host.detach();"), True)
    # And the thread is let go of, not joined: past hostedThreadMain it still
    # runs pthread's TSD destructors, and Foundation posts
    # NSThreadWillExitNotification from one -- to a guest observer in one
    # app, which waited for the section the join was holding.
    check("...and a reused slot's thread is detached rather than joined",
          "threads_[slot].host.join();" not in fn, True)
    main = src[src.index("void ObjCBridge::hostedThreadMain(GuestThread* t) {"):]
    main = main[:main.index("\n}\n")]
    check("...and a hosted thread says so as its very last act",
          main.rstrip().endswith("t->exited.store(1, std::memory_order_release);"), True)


@tier("anywhere")
def check_a_nearer_framework_method_wins() -> None:
    """The runtime's lookup stops at the first class whose own list has the
    selector. A guest that adds -[NSObject initWithCoder:] had a view's
    [super initWithCoder:] reach it past UIView's own; the category set nil
    for an int property, KVC raised, and the launcher died under -addSubview:.
    """
    print("\na framework class nearer the receiver than a guest category")
    src = read_source("core/src/bridge/objc_bridge.mm")
    walk = src[src.index("            if (isForwardTrap(it->second)) break;"):]
    walk = walk[:walk.index("++messages_;")]
    check("the guest method found above the start is passed over for a nearer one",
          "if (c != cls &&\n                nearerClassDefines(" in walk, True)
    fn = src[src.index("bool ObjCBridge::nearerClassDefines("):]
    fn = fn[:fn.index("\n}\n")]
    check("...asked of framework classes only, by comparing Methods",
          ("if (isSynthesisedClass((const void*)k)) continue;" in fn,
           "class_getInstanceMethod(sup, sel) != m" in fn), (True, True))


@tier("anywhere")
def check_an_ended_threads_stack_is_its_own() -> None:
    """A guest thread that has ended answers an empty stack at its own stack's top.

    A Boehm collector that reads the registers of a pool thread that has
    exited was told sp 0x34100000 -- the main stack's top -- and scanned from
    there to the thread's own top at 0x52345ffc, into unmapped memory.
    """
    print("\nan ended thread's stack is its own")
    src = read_source("core/src/bridge/objc_bridge.mm")
    body = src[src.index("const CpuState* ObjCBridge::machThreadRegisters(uint32_t port) {"):]
    body = body[:body.index("ObjCBridge::MachThreadPort ObjCBridge::describeMachThreadPort(")]
    check("an idle context with a stack of its own reads sp at that stack's top; one without, the main top",
          ("if (!t->stack_base) return &idle;" in body,
           "own.sp() = t->stack_base + kGuestThreadStackSize;" in body,
           "c.sp() = kGuestStackTop;" in body,
           body.index("if (!t->stack_base) return &idle;") < body.index("return &t->interpreter->cpu();")),
          (True, True, True, True))


@tier("local")
def check_no_weak_target_on_a_dying_object() -> None:
    """A control's target is weak now, and it was not.

    -[UIControl addTarget:action:forControlEvents:] stores its target weakly.
    In 2011 it was unsafe_unretained: taking one cost nothing, and an app of
    that era reconfigures its controls wherever it likes -- including in
    -dealloc, where the object it hands over is itself. objc_storeWeak on an
    object in the middle of deallocation is an _objc_fatal, not an exception,
    so nothing this side can catch it: the launcher goes down with the app.

    A view released by an autorelease pool drain, whose -dealloc calls
    -addTarget:action:forControlEvents: with self, is all it takes: libobjc
    ended the process every time.

    The window is opened in the trampoline and not in guestDealloc, because
    that is only one of the ways in: UIKit releasing the last reference calls
    the class's own -dealloc IMP, which is the trampoline, and the abort came
    down exactly that path.
    """
    src = read_source("core/src/bridge/objc_bridge.mm")
    hdr = read_source("core/include/ios32/objc_bridge.h")
    check("the trampoline opens a window for a -dealloc",
          't->selector == "dealloc"' in src and "DeallocScope" in src, True)
    check("...closed by a scope guard, so a raise inside it still closes",
          "~DeallocScope() { b.leaveDealloc(obj); }" in src, True)
    check("...counted, because -dealloc chains through the guest's own classes",
          "std::unordered_map<const void*, uint32_t> deallocating_;" in hdr, True)
    fn = src[src.index("bool ObjCBridge::weakTargetIsDying("):]
    fn = fn[:fn.index("\n}\n")]
    check("addTarget: asks whether its target is one of those",
          "deallocating(target)" in fn, True)
    check("...and the send is dropped rather than forwarded",
          "returnToGuest(interpreter, 0);" in
          src[src.index("weakTargetIsDying(cpu.r[2], receiver)"):][:400], True)
    check("...only when something is actually deallocating",
          "deallocating_.empty()" in fn, True)
    # And a controller's -view is not settled while the controller is in its
    # own -dealloc: telling it which way is up takes a weak reference to it,
    # and a guest of this era asks for [self view] there to take it apart.
    check("a dying controller's -view is not settled",
          "if ((cs.flags & CachedSel::kControllerView) && !isLauncherController(receiver) &&\n"
          "        !deallocating(receiver)) {" in src, True)

    # A guest of the kind that needs it: a UIView subclass with its own -dealloc.
    app = fixture("dealloc_sets_a_target")
    known = fixture_values("check_no_weak_target_on_a_dying_object") if app.exists() else None
    if known is not None:
        mo = MachO(app.read_bytes())
        img = ObjCImage(mo)
        landing = next((c for c in img.classes if c.name == known["view"]), None)
        check("the guest's view class has a -dealloc of its own",
              landing is not None
              and "dealloc" in [m.name for m in landing.methods], True)
        check("...and the app sends -addTarget:action:forControlEvents:",
              "addTarget:action:forControlEvents:" in img.selectors, True)


@tier("local")
def check_the_guest_is_told_it_is_going_away() -> None:
    """Closing a session tells the guest, so an app that saves then can.

    The four lifecycle notifications are forwarded when the *launcher* moves
    between foreground and background. Closing a guest is neither: the session
    was torn down where it stood and the guest was told nothing at all -- so an
    app whose only save is in -applicationWillTerminate: never wrote anything,
    and everything it did that session went with it.

    The delegate's own methods and not the notifications. Posting
    UIApplicationDidEnterBackgroundNotification would reach the host's
    frameworks as well as the guest's observers, and telling AVAudioSession and
    UIKit that the launcher is going away when it is not is a bigger claim than
    this needs to make.
    """
    src = read_source("core/src/bridge/objc_bridge.mm")
    fn = src[src.index("void ObjCBridge::tellGuestItIsGoingAway() {"):]
    fn = fn[:fn.index("\n}\n")]
    check("the guest is told in iOS's own order",
          fn.index("applicationWillResignActive:")
          < fn.index("applicationDidEnterBackground:")
          < fn.index("applicationWillTerminate:"), True)
    check("...through the delegate and not by posting a system notification",
          "postNotificationName" not in fn, True)
    check("...only while there is a live guest to tell",
          "if (shut_down_ || died_ || !launched_delegate_) return;" in fn, True)
    check("...stopping the moment it dies under one of them",
          "if (died_) break;" in fn, True)
    check("...and a raise on the way out does not stop the teardown",
          "@catch (NSException* e)" in fn, True)

    runtime = read_source("core/host/guest_runtime.mm")
    stop = runtime[runtime.index("+ (void)stop {"):]
    stop = stop[:stop.index("shutdown();")]
    check("...said before the bridge is shut down, while the guest can run",
          "tellGuestItIsGoingAway();" in stop, True)

    # And what the telling starts: from here the main thread is in the
    # teardown and will not come back to its run loop, so a UI send a guest
    # worker makes from a thread of its own has nobody to hand it to.
    #
    # A guest whose -applicationDidEnterBackground: dispatches a block to a
    # global queue, where the block asks its own view controller for -view,
    # has the hop for it posted to a main thread that is at that moment
    # inside this very call and then inside the join waiting for that
    # worker. The hop waited kMainHopGiveUp and the worker could not finish
    # until it gave up, so every close of such a guest took ten seconds before
    # the launcher's list came back. Measured after: seventy-one
    # milliseconds, start of "stopping" to "after stopping".
    check("...and the flag that says so is set first of all",
          fn.index("going_away_.store(true") < fn.index("if (shut_down_"),
          True)
    check("...set by a teardown that does not tell the guest either",
          "going_away_.store(true, std::memory_order_relaxed);"
          in src[src.index("void ObjCBridge::shutdown() {"):
                 src.index("stopStallWatch();")], True)
    hop = src[src.index("bool ObjCBridge::runOnMainThread("):]
    hop = hop[:hop.index("\n}\n")]
    check("...and a hop stops waiting for a main thread that is in the teardown",
          "const bool going = going_away_.load(std::memory_order_relaxed);"
          in hop
          and "const double slice = going ? kMainHopLastSlice : kMainHopSlice;"
          in hop
          and "if (!going && waited < kMainHopGiveUp) {" in hop, True)
    # One slice and not none: the block is posted before the turn is lent, so
    # a main thread that was already idle may have taken it, and that race is
    # the one case where waiting is the right answer.
    check("...after one short slice, because the main thread may have it",
          "static constexpr double kMainHopLastSlice = 0.05;"
          in read_source("core/include/ios32/objc_bridge.h"), True)
    # And a send that has given up on a main thread in the teardown is
    # dropped, not made here: a -setIdleTimerDisabled: from a guest's worker
    # as the session closed tripped FrontBoard's queue assertion.
    gone = hop[hop.index("if (going_away_.load(std::memory_order_relaxed)) {"):]
    gone = gone[:gone.index("} else {")]
    check("...and a send that gave up on it is dropped rather than made off the main thread",
          ("work();" in gone, "so it was dropped" in gone), (False, True))
    # And a perform for later asked for on the way out is not queued: on a
    # device the process ends first, and here such a perform
    # ran after the teardown and ended the launcher in ___forwarding___.
    later = src[src.index("// And a perform for later asked for on the way out"):]
    later = later[:later.index("// The call as libffi was told of it when the shape was read.")]
    check("...and a perform for later asked for on the way out is not queued",
          ("going_away_.load(std::memory_order_relaxed)" in later,
           '"performSelectorOnMainThread:withObject:waitUntilDone:", 53) == 0 &&' in later,
           "(storage[4] & 0xFF) == 0" in later,
           '"performSelector:withObject:afterDelay:", 38) == 0' in later,
           "returnToGuest(interpreter, 0);" in later),
          (True, True, True, True, True))

    # And the goodbye itself is bounded. These three run guest code on the
    # main thread *before* shut_down_ is set -- on purpose, so an app that
    # saves in -applicationWillTerminate: still can -- so the abandonment
    # that stops a frame timer from holding the teardown does not cover
    # them, and one that does not return holds the main thread with the
    # whole teardown behind it.
    #
    # A guest whose -applicationWillTerminate: shuts Mono down was one. The
    # launcher did not come back at all: four minutes inside
    # `_pthread_cond_timedwait`, and still going when the run was ended by hand.
    # Measured after: 2.33 s from "stopping" to "after stopping", and the next
    # app launched. (Why it did not return was found later and is pinned in
    # check_libm: a div shim that answered through the wrong registers gave
    # every Mono timed wait a garbage deadline. The budget stays as the
    # backstop.)
    check("...and a goodbye that does not return is cut short",
          "static constexpr double kGoingAwayBudget = 2.0;" in
          read_source("core/include/ios32/objc_bridge.h")
          and "going_away_until_.store(CFAbsoluteTimeGetCurrent() + "
              "kGoingAwayBudget," in src, True)
    # Per callback and not for the three together, so that a slow first one
    # cannot spend the budget of the one an app of this era saves in.
    tell = src[src.index("void ObjCBridge::tellGuestItIsGoingAway() {"):]
    tell = tell[:tell.index("\n}\n")]
    check("...each with its own budget, inside the loop",
          tell.index("for (const char* name :")
          < tell.index("going_away_until_.store(CFAbsoluteTimeGetCurrent()")
          < tell.index("((void (*)(id, SEL, id))imp)"), True)
    check("...and cleared when the telling is over",
          "going_away_until_.store(0.0, std::memory_order_relaxed);" in tell,
          True)
    # Stopped where a guest call can be stopped safely, which is the same
    # place shut_down_ stops one: at a slice or a bridge call.
    run = src[src.index("            if (shut_down_) {"):]
    run = run[:run.index("if (r == StopReason::StepLimit) {")]
    check("...at the same safe point the session's own end uses",
          "going_away_until_.load(std::memory_order_relaxed);" in run
          and "overran_going_away = true;" in run, True)
    check("...and said as its own reason, not as the session ending",
          '"it was still running when the session\'s goodbye "' in src, True)
    # And on what the budget was spent. The FAILED line said only that it was,
    # and for a guest running Mono the answer was the whole bug: cut every time at
    # `_pthread_cond_timedwait`, under Mono's
    # mono_thread_suspend_all_other_threads -- a wait of a hundred
    # milliseconds that had lasted minutes. The deadline line is what turned
    # that into a diagnosis: `its deadline is 3959571971.292, 2168063396.063 s
    # from now`. A wait that will not end can be a deadline nobody computed
    # rather than a signal nobody sent, and only the deadline says which.
    overran = run[run.index("overran_going_away = true;"):]
    check("...and a goodbye that is cut short says where it stood",
          "reportGoingAwayOverrun(nested);" in overran[:overran.index("break;")],
          True)
    report = src[src.index("void ObjCBridge::reportGoingAwayOverrun("):]
    report = report[:report.index("\n}\n")]
    check("...with its call chain, every live thread, and a timed wait's deadline",
          "guestCallChain(c.r[7])" in report
          and '!strcmp(at, "_pthread_cond_timedwait")' in report
          and '"ios32:   its deadline is %.3f, %.3f s from now"' in report
          and "for (size_t slot = 0; slot < threads_.size(); ++slot)" in report,
          True)
    # And a goodbye waiting outside the guest is held to the same budget.
    # A guest's -applicationWillResignActive: can wait on a thread's
    # condition for a stop whose perform is declined once the session is
    # closing; the main thread stood in -[NSCondition wait] for five minutes,
    # because only a slice ever looked at the budget.
    over = src[src.index("bool ObjCBridge::goodbyeOverran() const {"):]
    over = over[:over.index("\n}\n")]
    cond = src[src.index("bool ObjCBridge::waitGuestCondition("):]
    cond = cond[:cond.index("\n}\n")]
    hops = src[src.index("bool ObjCBridge::waitOnMainServingHops("):]
    hops = hops[:hops.index("\n}\n")]
    after = src[src.index('result.error = "the session ended while this send waited outside the guest";\n'
                          "        return result;\n    }\n    // And one that waited"):]
    after = after[:after.index("// And what it answered.")]
    check("...and so is a goodbye's wait outside the guest, and the send is abandoned after it",
          ("going_away_until_.load(std::memory_order_relaxed);" in over and
               "until != 0.0 && CFAbsoluteTimeGetCurrent() > until" in over,
           cond.index("if (guest_loops_stopped_.load(std::memory_order_acquire)) break;") <
               cond.index("if (goodbyeOverran()) break;") <
               cond.index("signalled = [cond waitUntilDate:"),
           hops.count("!goodbyeOverran()") == 5,
           "if (blocks && goodbyeOverran()) {" in after and
               '"the goodbye ran out of time while this send waited outside the guest"' in after),
          (True, True, True, True))
    # And so is its wait for a guest mutex a thread of the guest's own holds,
    # which had no bound at all: the holder runs on a core of its own and was
    # trusted to come back. A guest's audio thread can decode with its lock
    # held, in a loop that ends only when the decoder has produced the
    # stream's whole length, and a decoder that stops a little short never
    # lets go; a -applicationWillTerminate: that asked for that lock and the main thread
    # stood in this wait for five minutes. Not taken over when the budget
    # goes -- the holder is running, and two contexts in one section is
    # worse -- but given up, and the call abandoned as a send's is.
    hosted = src[src.index("if (mutexHeldByHostedThread(addr)) {"):]
    hosted = hosted[:hosted.index("// ---- (3) the main context")]
    tail = hosted[hosted.index("            if (got) {\n                if (got <= 1) {"):]
    gone = tail[tail.index("if (goodbyeOverran()) {"):]
    check("...and so is a goodbye's wait for a mutex a guest thread holds, abandoned rather than taken",
          (hosted.index("if (!mutexHeldByHostedThread(addr)) break;") <
               hosted.index("if (goodbyeOverran()) break;") <
               hosted.index('NSLog(@"ios32: main has waited %.0f s for guest mutex'),
           "goodbye_cut_short_.store(true, std::memory_order_relaxed);" in gone and
               '"the goodbye ran out of time while main waited for a guest "' in gone and
               "return true;" in gone,
           "m.owner.exchange" in gone, "returnToGuest(" in gone),
          (True, True, False, False))
    # And a goodbye cut short is the last one told: one was abandoned in
    # -[NSCondition wait] holding the condition's lock, and the next goodbye
    # asked for that lock on the same thread for good.
    tell = src[src.index("void ObjCBridge::tellGuestItIsGoingAway() {"):]
    tell = tell[:tell.index("\n}\n")]
    check("...and once one is cut short the rest are not told",
          (tell.index("goodbye_cut_short_.store(false, std::memory_order_relaxed);") <
               tell.index("for (const char* name : {") <
               tell.index("if (goodbye_cut_short_.load(std::memory_order_relaxed)) {") <
               tell.index("((void (*)(id, SEL, id))imp)(delegate, sel, app);"),
           "goodbye_cut_short_.store(true, std::memory_order_relaxed);" in after,
           "overran_going_away = true;\n                goodbye_cut_short_.store(true" in src),
          (True, True, True))

    # And the teardown that follows does not wait for the stall watch to
    # finish a nap. shutdown() joins that thread before anything else, and it
    # slept a whole second between looks whatever it was told -- up to a
    # second of nothing in every close. A close measured 0.78 s of it between
    # the guest's -applicationWillTerminate: returning and the first hosted thread
    # being asked to stop, out of a close of 2.0 s. With the wake the first
    # thread is asked in the same millisecond, and the close took 1.49 s.
    watch = src[src.index("void ObjCBridge::startStallWatch() {"):]
    watch = watch[:watch.index("\n}\n")]
    stop_watch = src[src.index("void ObjCBridge::stopStallWatch() {"):]
    stop_watch = stop_watch[:stop_watch.index("\n}\n")]
    check("the stall watch sleeps on something its stop can wake",
          "stall_watch_wake_.wait_for(lock, std::chrono::seconds(1)" in watch
          and "std::this_thread::sleep_for(std::chrono::seconds(1));" not in watch,
          True)
    check("...and the stop sets the flag under its lock, then wakes it",
          stop_watch.index("std::lock_guard<std::mutex> lock(stall_watch_mu_);")
          < stop_watch.index("stall_watch_stop_.store(true")
          < stop_watch.index("stall_watch_wake_.notify_all();")
          < stop_watch.index("stall_watch_.join();"), True)

    # A guest of the kind it is for: a delegate with -applicationWillTerminate:
    # and NSUserDefaults, and nothing else that writes.
    app = fixture("saves_only_on_terminate")
    known = fixture_values("check_the_guest_is_told_it_is_going_away") if app.exists() else None
    if known is not None:
        mo = MachO(app.read_bytes())
        img = ObjCImage(mo)
        d = next((c for c in img.classes if c.name == known["delegate"]), None)
        check("the guest saves in -applicationWillTerminate: and nowhere else",
              d is not None
              and "applicationWillTerminate:" in [m.name for m in d.methods]
              and "applicationDidEnterBackground:" not in [m.name for m in d.methods],
              True)
        check("...into NSUserDefaults",
              "standardUserDefaults" in img.selectors
              and "synchronize" in img.selectors, True)


@tier("anywhere")
def check_held_count_is_checked() -> None:
    """The hint that decides whether the turn may be offered checks itself.

    offerGuestTurn refuses to hand the turn to a framework thread while this
    context is inside one of the guest's own mutexes, because that thread
    shares the main context's identity and would walk into the same section on
    `owner == self`. The count it reads is kept by incrementing on the way in
    and decrementing on the way out, with both halves resolving *which*
    counter to touch through current_thread_ rather than through the identity
    the mutex is recorded under -- so a pair that straddles a change of
    context lands on two counters, the decrement saturates at zero on one, and
    the increment stays on the other for ever.

    A hint that only grows stops being a hint: every offer is refused for the
    rest of the run, and a callback waiting to be delivered never gets in.

    That was the theory, and it was wrong -- the scan counted 14 against a
    claimed 14 over a whole launch and corrected nothing; il2cpp really does
    hold a dozen mutexes continuously. The check stays because the failure it
    looks for is silent and permanent, and once a second it costs 4,096
    relaxed loads.
    """
    src = read_source("core/src/bridge/objc_bridge.mm")
    check("the offer asks what is really held rather than believing the count",
          "correctHeldCount(contextId(), mine)" in src, True)
    check("the scan is bounded to once a second",
          "if (now - held_count_checked_ < 1.0) return said;" in src, True)
    # A scan that cannot see the overflow map must not correct downward from
    # it: undercounting there would offer a real holder aside.
    check("a context with anything in the overflow map is left alone",
          "if (!mutex_overflow_.empty()) return said;" in src, True)
    check("and the session says what the scan saw, agreeing or not",
          "the held count was wrong %llu times" in src, True)


@tier("anywhere")
def check_turn_tenure() -> None:
    """A caller refused the turn does not make the next one wait to find out.

    A framework thread calling into the guest waits two seconds for the turn
    and then declines. While the guest is inside a call that will not come
    back -- a load can hold it for fifty seconds -- every one of
    those waits runs out, and the caller is a libdispatch worker. The device
    log has it exactly: 1,645 declines of one block over fifty seconds, 33 a
    second, two seconds each. Steady state is 66 workers held and the process
    had 64 threads, which is the limit, so the queue was full of threads
    waiting for an answer the first of them had already been given -- and the
    host's own work queued behind them.

    The wait is now per tenure of the turn rather than per caller: the first
    waiter still waits the whole two seconds, and once it has run out every
    later caller finding the same holder still there declines at once.

    That is only correct while a tenure means what it says. Every claim of
    the turn has to start a new one, or a waiter refused against a holder
    that has since gone away goes on being refused against its successor --
    a callback dropped for a reason that stopped being true. There are two
    places that claim it, and both are counted here rather than trusted.
    """
    src = read_source("core/src/bridge/objc_bridge.mm")
    claims = [m.start() for m in re.finditer(r"turn_owner_ = &turn_token_;", src)]
    check("the turn is claimed in exactly the two known places", len(claims), 2)
    check("every claim starts a new tenure",
          [i for i in claims if "++turn_tenure_" not in src[i:i + 400]], [])

    # And the shortcut is keyed on the tenure, not on a bare flag: a bare one
    # would never clear.
    check("a caller refused without waiting is one the tenure was refused to",
          "if (!patient && turn_waited_out_ == turn_tenure_) {" in src, True)
    # And the shortcut is only ever right when losing the callback costs
    # nothing, so a delivery the framework makes once opts out of it. See
    # declineIsFatal: NSURLConnection hands over its bytes exactly once, and
    # a guest's loading screen can wait on a semaphore for them.
    check("a delivery the framework makes once does not take the shortcut",
          "bool declineIsFatal(const std::string& sel)" in src, True)
    check("...and waits far longer than the ordinary bound",
          ("const bool waits_it_out = patient || own_thread != OwnThreadCall::kNone;" in src,
           "waits_it_out ? 60.0 : kCallbackTurnWait,\n                   waits_it_out);" in src),
          (True, True))
    once = src[src.index("kOnce[] = {"):]
    once = once[:once.index("};")]
    named = re.findall(r'"([^"]+)"', once)
    # Three families, and each of them is a delivery that happens once: the
    # bytes of a URL load, the application's own lifecycle, and the message an
    # engine is started from. A Unity guest is the second and third at once --
    # its controller can be declined -applicationDidBecomeActive: and then
    # -startUnity:, and an engine that misses the message it starts from never
    # runs a frame. A closed list, because "losing this one costs nothing" is
    # the rule the shortcut is built on and every exception to it has to be
    # argued for by name.
    kLifecycle = ("application:didFinishLaunchingWithOptions:",
                  "applicationDidFinishLaunching:",
                  "applicationDidBecomeActive:",
                  "applicationWillResignActive:",
                  "applicationDidEnterBackground:",
                  "applicationWillEnterForeground:",
                  "applicationWillTerminate:")
    check("the list is the deliveries that are said once, and no more",
          [n for n in named
           if not (n.startswith("connection:") or n == "connectionDidFinishLoading:"
                   or n.startswith("URLSession:") or n in kLifecycle
                   or n == "startUnity:")], [])
    check("with NSURLConnection's three among them",
          all(n in named for n in ("connection:didReceiveResponse:",
                                   "connection:didReceiveData:",
                                   "connectionDidFinishLoading:")), True)
    check("...the whole of the application's lifecycle",
          all(n in named for n in kLifecycle), True)
    check("...and the one an engine starts from",
          "startUnity:" in named, True)
    # And the body of a thread the guest started, named by the send that
    # started it: one such body was declined behind a load
    # and never ran, and the loading screen waited on it for good.
    fatal = src[src.index("bool declineIsFatal(const std::string& sel)"):]
    fatal = fatal[:fatal.index("\n}\n")]
    check("a thread's body is said once too",
          "return isThreadBody(sel);" in fatal, True)
    starts = src[src.index("// A send that starts a thread on one of the guest's methods"):]
    starts = starts[:starts.index("bool say_perform")]
    check("...named by every send that starts one",
          all(n in starts for n in ("detachNewThreadSelector:toTarget:withObject:",
                                    "performSelectorInBackground:withObject:",
                                    "initWithTarget:selector:object:",
                                    "performSelector:onThread:")), True)
    check("the tenure is recorded only when a wait actually ran out",
          "turn_waited_out_ = turn_tenure_;" in src, True)
    # ...and only a callback's whole wait. The idle pump asks for four
    # milliseconds when an audio buffer is due; a game loop that is a thread
    # body offering the turn every four let one run out, and every touch
    # after it was declined at once.
    hdr = read_source("core/include/ios32/objc_bridge.h")
    check("...after a callback's whole wait, not a pump's four milliseconds",
          ("constexpr double kCallbackTurnWait = 2.0;" in hdr,
           "if (seconds >= kCallbackTurnWait) turn_waited_out_ = turn_tenure_;" in src),
          (True, True))
    # And a caller declined at once is heard all the same: it is not counted
    # as waiting, and a holder lends only to somebody counted, so a holder
    # whose call never returns kept the tenure, and the shortcut, for good.
    take = src[src.index("bool ObjCBridge::takeGuestTurn("):]
    take = take[:take.index("\n}\n")]
    hand = src[src.index("bool ObjCBridge::handOverGuestTurn(bool waits) {"):]
    hand = hand[:hand.index("\n}\n")]
    check("a caller declined at once asks the holder to lend",
          ("turn_asked_.store(true, std::memory_order_relaxed);" in take,
           "const bool asked = turn_asked_.exchange(false, std::memory_order_relaxed);" in hand,
           "guest_turn_wanted_.load(std::memory_order_relaxed) == 0 && !asked" in hand),
          (True, True, True))
    # The full wait is still there for the first caller.
    check("the first caller against a tenure still waits",
          "turn_free_.wait_for(guest_lock_," in src, True)


@tier("anywhere")
def check_a_waited_call_is_looked_up_again() -> None:
    """A native call that waited for the turn runs what its method is now.

    The runtime looks a method up when the call is made, and on a device the
    lookup and the run are one moment. Here a framework's thread that calls into
    the guest waits for the turn first, and the guest can move the method
    meanwhile. A guest that exchanges -objectAtIndex: with a method of its own
    in two +load methods -- two copies of one category, so the pair cancels
    out -- can have a framework thread's -objectAtIndex: arrive between the two. It waited
    out the second exchange, then ran the guest's method, whose send of its own
    name meant the original and now named itself, until the stack ran out.

    So a call that waited is looked up again from the receiver's classes, and
    where none of them reaches the trampoline it came in by any longer, what
    they reach answers it. A send to super, and an alias of an old body, still
    reach it from above the receiver's class, so neither is touched; the probe
    in probes_bridge.py checks those answers on real classes.
    """
    print("\na waited call is looked up again")
    src = read_source("core/src/bridge/objc_bridge.mm")
    take = src[src.index("bool ObjCBridge::takeGuestTurn("):]
    take = take[:take.index("\n}\n")]
    check("a first take says whether it waited",
          ("turn_was_waited_for_ = false;" in take,
           take.index("turn_was_waited_for_ = false;") < take.index("if (turn_owner_) {"),
           "turn_was_waited_for_ = true;" in take,
           take.index("return false;\n        }\n        turn_was_waited_for_ = true;") > 0,
           take.index("turn_was_waited_for_ = true;") < take.index("turn_owner_ = &turn_token_;")),
          (True, True, True, True, True))
    call = src[src.index("void trampolineCall(ffi_cif* cif, void* ret, void** avalues, Trampoline* t) {"):]
    call = call[:call.index("\n}\n")]
    at = call.index("callMovedWhileWaiting(b, t, self_obj, cif, ret, avalues)) return;")
    check("a trampoline asks after the turn and before any bridge state",
          (call.index("GuestTurn turn(*b,") < at, at < call.index("BridgeSection section(*b);"),
           "if (turn.held() && callMovedWhileWaiting(" in call),
          (True, True, True))
    helper = src[src.index("bool callMovedWhileWaiting(ObjCBridge* b, const Trampoline* t,"):]
    helper = helper[:helper.index("\n}\n")]
    check("...for a method's own call at the first take, not a block's or a function's",
          ("if (!self_obj || t->imp_block || t->block || t->function || cif->nargs < 2) return false;"
           in helper,
           "if (!b->ownsGuestTurn() || !ObjCBridge::turnWasWaitedFor()) return false;" in helper),
          (True, True))
    check("...and answers by what the class has now",
          ("movedWhileWaiting((const void*)self_obj, (const void*)sent, t->code)" in helper,
           "ffi_call(cif, FFI_FN(now), ret, avalues);" in helper),
          (True, True))
    moved = src[src.index("void* movedWhileWaiting(const void* self_v,"):]
    moved = moved[:moved.index("\n}\n")]
    check("every class up the chain is asked before the call is called moved",
          ("for (Class k = cls; k; k = class_getSuperclass(k)) {" in moved,
           "if (method_getImplementation(m) == mine) return nullptr;" in moved),
          (True, True))
    check("...and no method, or the forwarder, leaves the call as it was",
          "if (!now || now == mine || (void*)now == forwarder) return nullptr;" in moved, True)


# local: it reads the processor's counters, which a CI runner's virtual machine does not have.
@tier("local")
def check_a_cpu_census_says_which_host_thread_spent_the_processor() -> None:
    """The log says, every ten seconds, which host thread spent the processor.

    The launcher's readout is the process's CPU time over the wall clock, one
    number, and the rest of what the log counts is guest instructions. One
    game read about sixty per cent of a core with the JIT and forty
    interpreted, while its log said the JIT had run 93.9% of the guest's
    instructions inside blocks and the harness says a block costs a third of
    what the interpreter does. Nothing said which host thread had spent the
    difference: a guest thread, the main thread in the bridge, the audio
    unit's, a queue of the renderer's.

    So the stall watch takes a census beside the progress line: task_threads
    for the threads there are, THREAD_BASIC_INFO for what each has spent,
    THREAD_IDENTIFIER_INFO for the number one census is taken from the next
    by. A thread is named by what this side knows -- the main thread, a guest
    thread's slot and start routine, a callback's context -- and otherwise by
    its pthread's name or the label of the queue it is draining.

    m32run --cpucensus takes it by hand over threads whose spending is known:
    a guest thread going round a loop, a named host thread that does nothing
    else, a queue's block that works a quarter of the time, and the probe's
    own thread asleep; then with the named thread gone and another begun.

    And a share of the processor is time, not work: the system runs a light
    thread on the efficiency cores or at a lower clock, and the same work
    then takes more of a core. The same scene of the same game read 55-60%
    with the JIT and 40-47% interpreted, the guest doing the same work by
    the progress line, and the line could not say whether the JIT's process
    had done more or had been run slower. So the line ends with what the
    process did over the same window: instructions retired and cycles a
    second (task_inspect, TASK_INSPECT_BASIC_COUNTS), instructions a cycle,
    cycles over its CPU time -- the clock it ran at -- the share of that
    time on the performance cores and the processor's energy as milliwatts
    (task_info, TASK_POWER_INFO_V2: total_user and total_system, task_ptime,
    task_energy). The probe takes one census more, first, of the process
    asleep, to read the others against.
    """
    print("\nthe CPU census by host thread")
    src = read_source("core/src/bridge/objc_bridge.mm")
    hdr = read_source("core/include/ios32/objc_bridge.h")
    census = src[src.index("std::string ObjCBridge::cpuCensus() const {"):]
    census = census[:census.index("\n}\n")]
    asked = census[census.index("task_threads(mach_task_self(), &threads, &count)"):]
    check("the census asks the process for its threads, what each has spent and the number that is the thread's",
          ("thread_info(threads[i], THREAD_BASIC_INFO," in asked, "thread_info(threads[i], THREAD_IDENTIFIER_INFO," in asked,
           "s.at.id = ident.thread_id;" in asked, "s.queue_slot = ident.dispatch_qaddr;" in asked),
          (True, True, True, True))
    # Every right task_threads handed out and the list they came in, on the
    # one way out there is once it has answered.
    check("...and gives back each right and the list, whatever it found",
          ("    for (mach_msg_type_number_t i = 0; i < count; ++i) mach_port_deallocate(mach_task_self(), threads[i]);\n"
           "    vm_deallocate(mach_task_self(), reinterpret_cast<vm_address_t>(threads), count * sizeof(thread_act_t));\n"
           "    return line;" in asked, asked.split("!= KERN_SUCCESS) return {};", 1)[1].count("return {};"),
           asked.count("return line;")),
          (True, 0, 1))
    name = src[src.index("std::string ObjCBridge::cpuCensusNameOf("):]
    name = name[:name.index("\n}\n")]
    label = src[src.index("static std::string queueLabelAt(uint64_t slot) {"):]
    label = label[:label.index("\n}\n")]
    counts = src[src.index("static CpuCensusCounts cpuCensusCountsNow() {"):]
    counts = counts[:counts.index("\n}\n")]
    since = src[src.index("static std::string cpuCensusCountsSince("):]
    since = since[:since.index("\n}\n")]
    # The census runs while every guest thread runs. The bridge's section, the
    # turn and a guest mutex are each something a guest thread can be holding
    # for as long as it likes.
    check("it takes one mutex, its own, and nothing a guest thread can hold",
          (re.findall(r"std::(?:lock_guard|unique_lock)<[^>]+> \w+\((\w+)\)",
                      census + name + label + counts + since),
           [w for w in ("BridgeSection", "guest_lock_", "enterBridge", "turn_mutex_", "TurnHolder", "dispatch_sync",
                        "os_unfair_lock", "pthread_mutex")
            if w in census + name + label + counts + since]),
          (["g_cpu_census_mutex"], []))
    # What the process did, from two calls a census, each the process's own
    # and of the public headers (mach/task.h, mach/task_inspect.h,
    # mach/task_info.h).
    check("the census asks the process what it did: instructions retired and cycles, and its CPU time, the part "
          "of it on the performance cores and the processor's energy",
          ("task_inspect(mach_task_self(), TASK_INSPECT_BASIC_COUNTS," in counts,
           "now.instructions = counts.instructions;" in counts and "now.cycles = counts.cycles;" in counts,
           "task_info(mach_task_self(), TASK_POWER_INFO_V2, reinterpret_cast<task_info_t>(&power), &n);" in counts,
           "now.time = power.cpu_energy.total_user + power.cpu_energy.total_system;" in counts,
           "now.performance_told = n >= TASK_POWER_INFO_V2_COUNT;" in counts
           and "now.performance = power.task_ptime;" in counts,
           "#if defined(__arm__) || defined(__arm64__)\n            now.energy = power.task_energy;\n#endif" in counts),
          (True, True, True, True, True, True))
    # Each call under a flag of its own, which its refusal sets beside the
    # one line the log gets of it.
    check("a call that is refused is said once, not made again, and its parts are left out",
          (counts.count("if (!g_cpu_counts_refused) {"), counts.count("g_cpu_counts_refused = true;"),
           counts.count("if (!g_cpu_power_refused) {"), counts.count("g_cpu_power_refused = true;"),
           counts.count("NSLog(@\"ios32: cpu: task_inspect(TASK_INSPECT_BASIC_COUNTS) answered %d (%s): "),
           counts.count("NSLog(@\"ios32: cpu: task_info(TASK_POWER_INFO_V2) answered %d (%s): "),
           "const bool counted = was.counted && now.counted &&" in since,
           "const bool powered = was.powered && now.powered &&" in since),
          (1, 1, 1, 1, 1, 1, True, True))
    said_at = census.index("    if (!first && over > 0.0) {")
    kept_at = census.index("    g_cpu_census_last.clear();")
    check("it is the end of the line, over the line's own window, and the first census of a session keeps it and "
          "says nothing",
          (census.count("line += cpuCensusCountsSince(g_cpu_census_counts, counts, over);"),
           said_at < census.index("line += cpuCensusCountsSince(") < kept_at
           < census.index("    g_cpu_census_counts = counts;"),
           "    return line;" in census[kept_at:]),
          (1, True, True))
    check("a thread is named by what this side knows -- the main thread, a guest thread's slot and start, a "
          "context's -- and else by its pthread's name or its queue's label",
          ('if (thread_id == g_main_thread_id) return "main";' in name,
           'snprintf(said, sizeof said, "guest thread %zu (%#x)", i, t.start);' in name,
           't.thread_body ? "a thread body\'s" : "a callback\'s"' in name,
           "pthread_from_mach_thread_np(port)" in name and "pthread_getname_np(pthread, text, sizeof text)" in name,
           "if (host.empty()) host = queueLabelAt(queue_slot);" in name),
          (True, True, True, True, True))
    # The queue is another thread's and may be gone by the time it is read.
    check("...the label read through the kernel: the thread's slot, the queue's first word and the label's bytes",
          (label.count("readOwnMemory("), "vm_read_overwrite(mach_task_self()," in src), (4, True))
    check("a context says which host thread it is on: a hosted thread for its life, an adopted slot while it is "
          "adopted",
          ("    pthread_threadid_np(nullptr, &t->host_thread);\n" in src, "    t->host_thread = 0;\n" in src,
           "    pthread_threadid_np(nullptr, &t.host_thread);\n" in src, "        t->host_thread = 0;\n" in src,
           "        uint64_t host_thread = 0;\n" in hdr),
          (True, True, True, True, True))
    watch = src[src.index("void ObjCBridge::startStallWatch() {"):]
    watch = watch[:watch.index("\n}\n")]
    check("the stall watch takes it every ten seconds of a session, and the first of a session is not said",
          ("constexpr double kCpuCensusEvery = 10.0;" in src,
           "                if (census_at == 0.0) {\n                    (void)cpuCensus();\n"
           "                    census_at = now;\n"
           "                } else if (now - census_at >= kCpuCensusEvery) {\n"
           "                    logCpuCensus();\n                    census_at = now;\n" in watch,
           "            } else {\n                census_at = 0.0;\n            }\n" in watch),
          (True, True, True))
    notes = " ".join(read_source("docs/debugging.md").split())
    check("the notes say what the line is, how to read it beside the readout, and name the probe",
          ("ios32: cpu: 58.2% of a core over the last 10.0 s (user 51.0, system 7.2); by thread: main 21.4," in notes,
           "under the readout's" in notes, "`m32run --cpucensus <addr>`" in notes), (True, True, True))
    check("...and how to read its end: that a share of the processor is time and not work, what the efficiency "
          "cores and a lower clock do to it, what to compare between the JIT and the interpreter, and why it is "
          "the process's and not a thread's",
          ("; the process: 1512.4 M instructions and 688.9 M cycles a second, 2.20 instructions a cycle, 1.21 GHz "
           "over its CPU time, 31.5% of that time on the performance cores, 402.7 mW" in notes,
           "### Time is not work" in read_source("docs/debugging.md"),
           "**CPU % is time, not work.**" in notes,
           "instructions retired, cycles and energy for the same scene" in notes,
           "no public call gives a thread's" in notes, "nanojoules" in notes),
          (True, True, True, True, True, True))

    if not M32RUN.exists():
        print("  \033[33mskip\033[0m m32run is not built")
        return
    sdk = subprocess.run(["xcrun", "-sdk", "iphoneos", "--find", "clang"], capture_output=True, text=True)
    if sdk.returncode != 0:
        print("  \033[33mskip\033[0m no iphoneos SDK to build armv7 with")
        return
    # A thread's start routine that goes round r0 times, and for a count of
    # nought four thousand million: four hundred and three instructions a
    # turn, and it touches no memory but its stack. The probe's thread is
    # still in it when the probe ends, in the interpreter and in the JIT.
    asm = r"""
    .syntax unified
    .text
    .arm
    .globl _burn
    .align 2
_burn:
    push {r4-r6, lr}
    mov r4, r0
1:
    mov r5, #100
2:
    add r6, r6, r5
    eor r6, r6, r6, lsr #3
    subs r5, r5, #1
    bne 2b
    subs r4, r4, #1
    bne 1b
    mov r0, #0
    pop {r4-r6, pc}
"""
    with tempfile.TemporaryDirectory() as tmp:
        tmp = Path(tmp)
        (tmp / "b.s").write_text(asm)
        r = subprocess.run(
            ["xcrun", "-sdk", "iphoneos", "clang", "-arch", "armv7",
             "-miphoneos-version-min=8.0", "-dynamiclib", "-nostdlib",
             "-Wl,-no_adhoc_codesign", "-install_name", "@executable_path/b.dylib",
             str(ROOT / "tools/inject/libSystem.tbd"), str(tmp / "b.s"),
             "-o", str(tmp / "b.dylib")],
            capture_output=True, text=True)
        if r.returncode != 0:
            check("the armv7 probe builds", r.stderr.strip()[-800:], "")
            return
        r = subprocess.run([str(M32RUN), "--build-image", str(tmp / "b.dylib"), str(tmp / "b.i32")],
                           capture_output=True, text=True)
        if r.returncode != 0:
            check("the probe lowers", r.stderr.strip()[-800:], "")
            return
        burn = next((int(l.split()[0], 16) for l in subprocess.run(
            ["nm", str(tmp / "b.dylib")], capture_output=True, text=True).stdout.splitlines()
            if l.endswith(" T _burn")), 0)
        env = {k: v for k, v in os.environ.items() if k != "IOS32_HOTARM"}
        out = subprocess.run([str(M32RUN), str(tmp / "b.i32"), "--classes", "0", "--cpucensus", f"{burn:#x}"],
                             capture_output=True, text=True, env=env, timeout=120)
    said = out.stdout.splitlines()

    def line_after(what: str) -> str:
        at = next((i for i, l in enumerate(said) if l.startswith("  " + what)), None)
        return said[at + 1].strip() if at is not None and at + 1 < len(said) else ""

    shape = re.compile(r"^ios32: cpu: (\d+\.\d)% of a core over the last (\d+\.\d) s \(user (\d+\.\d), "
                       r"system (\d+\.\d)\); by thread: (.*) \(the (\d+) busiest of (\d+) threads; the rest "
                       r"(\d+\.\d)\)(?:; the process: (.*))?$")
    # The end of the line, a part at a time and in this order, each there
    # or not.
    parts = (("instructions", r"(\d+\.\d) M instructions and \d+\.\d M cycles a second"),
             ("cycles", r"\d+\.\d M instructions and (\d+\.\d) M cycles a second"),
             ("a cycle", r"(\d+\.\d\d) instructions a cycle"),
             ("GHz", r"(\d+\.\d\d) GHz over its CPU time"),
             ("performance", r"(\d+\.\d)% of that time on the performance cores"),
             ("mW", r"(\d+\.\d) mW"))

    def read_process(tail: str):
        """What the line says of the process, by part; None if any of it is not one of the parts."""
        did = {}
        left = tail.split(", ") if tail else []
        for what, how in parts:
            if left and (m := re.fullmatch(how, left[0])):
                did[what] = float(m[1])
                if what != "instructions":
                    left.pop(0)
        return did if not left else None

    def read(line: str):
        """A census line as its numbers and its threads by name."""
        m = shape.match(line)
        if not m:
            return None
        threads = {}
        for part in m[5].split(", "):
            who, _, share = part.rpartition(" ")
            # A census in which no thread spent anything names `none`.
            if who:
                threads[who] = float(share)
        return {"total": float(m[1]), "over": float(m[2]), "user": float(m[3]), "system": float(m[4]),
                "named": int(m[6]), "of": int(m[7]), "rest": float(m[8]), "threads": threads,
                "process": read_process(m[9] or "")}

    slot = re.search(rf"ios32: guest thread (\d+)(?: \(reused\))?: start {burn:#x} ", out.stderr)
    guest = f"guest thread {slot[1]} ({burn:#x})" if slot else "no guest thread was made"
    first = read(line_after("the census after 0.4 s:"))
    check("the probe runs, the first census says nothing, and the next is the line",
          (out.returncode, "  the first census says nothing" in said, first is not None),
          (0, True, True))
    if first is None:
        print("\n".join(said[-12:]))
        return
    check("the line adds up: user and system are the total, and the threads named and the rest are too",
          (abs(first["user"] + first["system"] - first["total"]) <= 0.2,
           abs(sum(first["threads"].values()) + first["rest"] - first["total"]) <= 0.1 * (first["named"] + 2),
           0.3 <= first["over"] <= 1.5, first["named"] == len(first["threads"]) <= 8 <= first["of"] + 4),
          (True, True, True, True))
    # Each of these went round for the whole of the census, a core each where
    # the machine had them to give; a fifth of one is a thread that was named
    # and was the busy one it is said to be.
    check("the guest thread is named by its slot and its start routine, and spent most of a core",
          (guest in first["threads"], first["threads"].get(guest, 0.0) > 20.0), (True, True))
    check("a host thread is named by its pthread's name, and a queue's by the queue's label",
          (first["threads"].get("ios32.census.spin", 0.0) > 20.0,
           2.0 < first["threads"].get("ios32.census.queue", 0.0) < 80.0), (True, True))
    check("the thread that slept through it is not among the busy ones",
          first["threads"].get("main", 0.0) < 20.0, True)
    second = read(line_after("the census 0.3 s on, one thread gone and one new:"))
    check("a thread that has gone is not owed and one that is new counts from nothing",
          (second is not None and "ios32.census.spin" not in second["threads"],
           second is not None and second["threads"].get("ios32.census.late", 0.0) > 20.0,
           second is not None and second["threads"].get("ios32.census.late", 0.0) <= 115.0),
          (True, True, True))
    # What the process did. Over the first census two threads went round for
    # all of it and a third for a quarter, on whatever cores the machine
    # gave: thousands of millions of instructions a second where the
    # sleeping process ran next to none. A clock is between an efficiency
    # core's lowest and what no core of these reaches.
    asleep = read(line_after("the census over 0.3 s asleep:"))
    did = first["process"] or {}
    idle = (asleep or {}).get("process") or {}
    check("the census of the process asleep is a line too, and both end with what the process did, part by part",
          (asleep is not None and asleep["process"] is not None, first["process"] is not None,
           asleep is not None and asleep["total"] < 20.0),
          (True, True, True))
    check("with threads going round, the process retired instructions and spent cycles, at a sane number of "
          "instructions a cycle and a clock between a few hundred MHz and 6 GHz",
          (did.get("instructions", 0.0) > 100.0, did.get("cycles", 0.0) > 100.0,
           0.05 <= did.get("a cycle", 0.0) <= 12.0, 0.3 <= did.get("GHz", 0.0) <= 6.0),
          (True, True, True, True))
    # What the line says is the two counts over the window and their
    # quotient, to the figures it gives.
    check("...and its instructions a cycle are its instructions over its cycles",
          abs(did.get("instructions", 0.0) / max(did.get("cycles", 0.0), 1e-9) - did.get("a cycle", -1.0)) <= 0.02,
          True)
    check("the census over the threads going round says more instructions and more cycles than the one asleep",
          ("instructions" in idle and "cycles" in idle,
           did.get("instructions", 0.0) > 20.0 * idle.get("instructions", 1e18),
           did.get("cycles", 0.0) > 20.0 * idle.get("cycles", 1e18)),
          (True, True, True))
    # task_energy is in the structure for arm64 alone, and this side of it
    # an arm64 Mac counts it and the time on the performance cores.
    if platform.machine() == "arm64":
        check("on arm64 the line says the share of its CPU time on the performance cores and the processor's "
              "power: a share is of a hundred, and going round takes more power than sleeping",
              (0.0 <= did.get("performance", -1.0) <= 100.0, did.get("mW", 0.0) > 10.0,
               "mW" in idle and did.get("mW", 0.0) > 5.0 * idle["mW"]),
              (True, True, True))
    else:
        check("where the structure has no energy the line says none", "mW" in did, False)
    took = next((float(m[1]) for l in said for m in [re.match(r"  a census took (\d+) us$", l)] if m), None)
    busy = read(line_after("the census over those censuses:"))
    check("two hundred censuses more leave no right held, cost a fraction of a millisecond each of a ten-second "
          "period, and the thread that took them is the main thread by name",
          (any(re.match(r"  rights held on this thread's port after 200 censuses more: as before \(\d+, \d+\)$", l)
               for l in said),
           took is not None and took < 20_000,
           busy is not None and busy["threads"].get("main", 0.0) > 20.0),
          (True, True, True))


@tier("anywhere")
def check_progress_heartbeat() -> None:
    """The line that says whether the guest is alive, and who it was silent for.

    logProgress is the line anybody reads first -- callbacks, messages, guest
    steps, GL calls -- and it was called from one place: the callback
    trampoline, every five hundred entries. A guest whose game loop runs on a
    thread of its own makes no callbacks, so it never printed at all.

    That is not a cosmetic gap. A sweep that read this line for its verdict
    called half the guests it ran "quiet"; some of those were at a million
    and a half guest steps at the time, and their per-thread dumps said so in
    the same log. The line whose whole job is to say "still running" was
    silent for exactly the guests that make the question worth asking.

    So the stall watch prints one when the count has not, and only then -- an
    app that does make callbacks has to read exactly as it did before, or every
    measurement taken against this line stops comparing.
    """
    print("\nthe progress line")
    src = read_source("core/src/bridge/objc_bridge.mm")
    check("logProgress stamps when it last ran",
          "g_last_progress_at.store(CFAbsoluteTimeGetCurrent()," in src, True)
    check("...and the watch prints one when the count has not",
          "now - g_last_progress_at.load(std::memory_order_relaxed) >=" in src
          and "logProgress(g_trampoline_calls);" in src, True)
    # And the count it prints is the live one. A mirror written by logProgress
    # reports what it was the last time logProgress ran, which for a guest that
    # only ever reaches the watch is zero for ever: a guest was said to have
    # made "0 callbacks" in the same log that had a call into its app
    # delegate in it. The counter is at file scope for that reason.
    check("...and the count it prints is the live one, not a mirror",
          "g_last_progress_calls" not in src
          and "uint64_t g_trampoline_calls = 0;" in src, True)
    check("...and only while a session is live",
          re.search(r"if \(session_live_\.load\(std::memory_order_relaxed\) "
                    r"&& !shut_down_ &&\s*\n\s*now - g_last_progress_at",
                    src) is not None, True)
    # It sums every interpreter and not only the nested one, which is the same
    # fact one layer down: guest_steps_ is incremented in callGuest alone, so
    # on its own it cannot see a worker thread either.
    check("...and the count it prints is every thread's",
          "for (const GuestThread& t : threads_) steps += t.stepsSoFar();"
          in src, True)
    # The spin report beside it had the same shape of untested claim. "The
    # guest has run N steps without a single GL call" is a symptom only for a
    # guest that draws with GL: one that draws through UIKit never makes a call
    # in its life, so the line fired on it for ever: such guests were
    # reported a dozen times each in one sweep, each with `0 GL calls` in the
    # same log and each waiting for a finger.
    check("...and a guest is only said to have stopped drawing if it started",
          "asks == spin_asks && asks > 0" in src, True)


@tier("anywhere")
def check_a_thread_at_a_mutex_is_still() -> None:
    """The two questions about a context's stillness have to agree.

    One decides whether a stop can be granted and the other whether the
    registers may be read, and a context still enough for the first is still
    enough for the second. Both listed a condition variable, a semaphore and a
    sleep; neither listed a guest mutex, though a thread waiting for one has
    stopped at a trap exactly as the other three have.

    What it costs is not a stop granted late. Boehm answers a refusal with
    ABORT("thread_get_state failed") -- and when that lands inside Unity's
    player loop it leaves the re-entry flag set, so every frame afterwards
    prints "PlayerLoop called recursively!" and draws nothing.
    """
    print("\na thread waiting for a mutex is still")
    src = read_source("core/src/bridge/objc_bridge.mm")
    grant = src[src.index("bool ObjCBridge::machThreadSuspend("):]
    grant = grant[:grant.index("\n}\n")]
    read = src[src.index("ObjCBridge::MachThreadPort ObjCBridge::describeMachThreadPort("):]
    read = read[:read.index("\n}\n")]
    for name, body in (("the stop", grant), ("the read", read)):
        check(f"{name} counts a guest mutex as still",
              "t->wait_cond || t->wait_sem || t->wait_mutex" in body, True)
    for name, body in (("the stop", grant), ("the read", read)):
        check(f"{name} counts a context inside a host call as still",
              "in_host_call" in body, True)
    # The same list in both, which is the point.
    check("...and neither has one the other lacks",
          all(w in grant and w in read
              for w in ("wait_cond", "wait_sem", "wait_mutex", "sleep_until",
                        "in_host_call")), True)


@tier("anywhere")
def check_a_render_callback_waits_for_the_start() -> None:
    """A render callback is not called before CoreAudio first asks.

    A guest can set its callback, initialise the unit, build its engine's
    write pipe, and only then start the output. The pump asked the callback
    for a slice ahead the moment it was set, the callback followed the pipe
    while it was still null, and the guest died at launch.
    """
    print("\na render callback waits for the start")
    src = read_source("core/src/bridge/audio_bridge.mm")
    body = src[src.index("void AudioBridge::pumpChannel(RenderChannel& ch,"):]
    head = body[:body.index("const uint32_t kSliceFrames")]
    check("the pump waits for the host's first pull",
          "if (ch.pull_frames.load(std::memory_order_relaxed) == 0) return;" in head,
          True)
    # And then runs as a device's audio thread would, mid-call: a guest may poll
    # its engine with trylock and unlock alone, and the engine runs in the
    # render callback.
    objc = read_source("core/src/bridge/objc_bridge.mm")
    offer = objc[objc.index("bool ObjCBridge::offerGuestTurn(bool pump) {"):]
    offer = offer[:offer.index("\n}\n")]
    safe = offer[offer.index("if (depth == 0) {"):offer.index("} else {", offer.index("if (depth == 0) {"))]
    check("...and a mid-call offer with no guest mutex held pumps it",
          "if (!current_thread_) pumpAudioOnce();" in safe, True)
    # And one that finds the context mid-section leaves it owed to the unlock
    # that ends the section: a poll can hold its mutex across most of each turn
    # round its loop, and 467 of 479 offers measured landed inside it.
    locked = offer[offer.index("++guest_turn_offers_locked_;"):]
    locked = locked[:locked.index("}")]
    slow = objc[objc.index("            if (dropGuestMutex(addr, self)) {"):]
    slow = slow[:slow.index("returnToGuest(interpreter, 0);")]
    check("...or, inside a guest mutex, at the unlock that leaves none held",
          ("audio_at_unlock_.store(true, std::memory_order_relaxed);" in locked,
           "audio_at_unlock_.exchange(false, std::memory_order_relaxed)" in slow,
           "pumpAudioOnce();" in slow),
          (True, True, True))
    # Inside a mutex the main context lends the turn all the same to waiters
    # that each have a context of their own; a guest's loader can spin
    # holding one while a thread of its own waits for the turn. The vsync and the
    # render pump stay behind the no-mutex test, and a waiter with no context
    # of its own (the main identity's borrower) still stops the loan.
    lend = offer[offer.index("} else if (!current_thread_ && pthread_main_np() &&"):]
    lend = lend[:lend.index("} else {")]
    take = objc[objc.index("bool ObjCBridge::takeGuestTurn(double seconds, bool patient) {"):]
    take = take[:take.index("\n}\n")]
    tramp = objc[objc.index("const bool patient = !answering_own_call && declineIsFatal(t->selector);"):]
    tramp = tramp[:tramp.index("if (!turn.held() && !answering_own_call) {")]
    check("...and, inside one, lends it to waiters that each have a context of their own",
          ("guest_turn_wanted_borrowed_.load(std::memory_order_relaxed) == 0" in lend and
               "!turn_asked_.load(std::memory_order_relaxed)" in lend and
               "handed = handOverGuestTurn(false);" in lend and
               "topUpGuestVsync();" not in lend and "pumpRender" not in lend and
               "pumpAudioOnce" not in lend,
           take.count("const bool borrows = !haveGuestContext() && !pthread_main_np();") == 1 and
               take.count("--guest_turn_wanted_borrowed_;") == 1,
           objc.count("if (borrows) ++guest_turn_wanted_borrowed_;") == 2 and
               objc.count("if (borrows) --guest_turn_wanted_borrowed_;") == 2,
           tramp.index("early.on = b->adoptCallbackContext(body);") <
               tramp.index("GuestTurn turn(*b,") and
               "(!answering_own_call && isThreadBody(t->selector));" in tramp and
               "if ((body || own_thread == OwnThreadCall::kState) && !pthread_main_np() &&"
               in tramp),
          (True, True, True, True))
    # And a context with an identity and a host thread of its own lends it
    # from inside one to anybody: no waiter reads as that context, so a mutex
    # it holds is somebody else's to whoever gets in. A game loop on a thread
    # of its own took a mutex, posted a method to the main thread and left the
    # main thread to release it there; the method and every touch after it
    # were declined. Counted or declined without a wait, which
    # handOverGuestTurn reads itself, and still without the nested calls.
    own = offer[offer.index("} else if (current_thread_ && own_host_thread_) {"):]
    own = own[:own.index("} else {")]
    check("...and a context of its own, inside one, lends it to any waiter",
          ("handed = handOverGuestTurn(false);" in own and
               "if (handed) ++guest_turn_offers_lent_own_;" in own and
               "guest_turn_wanted_borrowed_" not in own and
               "topUpGuestVsync();" not in own and "pumpRender" not in own and
               "pumpAudioOnce" not in own,
           offer.index("} else if (!current_thread_ && pthread_main_np() &&") <
               offer.index("} else if (current_thread_ && own_host_thread_) {") <
               offer.index("++guest_turn_offers_locked_;"),
           "(unsigned long long)guest_turn_offers_lent_own_," in objc),
          (True, True, True))


@tier("anywhere")
def check_callbacks_are_entered_by_their_pointer() -> None:
    """A function the guest hands over is entered in the set its bit 0 names.

    The bridges stored a callback exactly as the guest gave it and then called
    it with the bit stripped, which leaves the instruction set to the image's
    map -- for a function reached only through a pointer, the sweep's guess.
    An audio render callback that is ARM, in a region the sweep had read as
    Thumb, was entered by address, ran one halfword as Thumb and stopped with
    no code two bytes on, on every render. callGuestPointer is the qsort
    comparator's fix, and every callback a bridge stores is a pointer of that
    kind.
    """
    print("\ncallbacks are entered by their pointer")
    import re as _re
    left = []
    for path in sorted((ROOT / "core/src/bridge").glob("*.mm")):
        for m in _re.finditer(r"callGuest\(([^,()]+) & ~1u,", read_unit(path)):
            left.append((path.name, m.group(1)))
    # Two remain, and should: an address the loader resolved for a symbol is
    # not a pointer the guest held, and carries no bit of its own.
    check("no bridge strips bit 0 from a pointer it enters",
          sorted(set(left)), [("objc_bridge.mm", "real")])
    audio = read_source("core/src/bridge/audio_bridge.mm")
    check("...and a guest thread starts where its pointer says",
          ("t.start = start;" in read_source("core/src/bridge/objc_bridge.mm"),
           read_source("core/src/bridge/objc_bridge.mm").count(
               "interpreter->callPointer(t->start, {t->arg},")), (True, 1))
    check("...and every audio callback is entered by pointer",
          ("callGuest(" in audio.replace("callGuestPointer(", ""),
           audio.count("callGuestPointer(")), (False, 14))


@tier("anywhere")
def check_an_initialiser_that_left_a_controller_raw_marks_it_again() -> None:
    """A host -init that reached only a guest override leaves the controller marked.

    A guest's override of -initWithNibName:bundle: can be nothing but `bx lr`;
    -[UIViewController init] sends it there, UIKit's own initialiser never
    runs, and -view raised "missing its initial trait collection". The mark
    the -init send spent is put back when the host half is still all zero.
    """
    print("\nan initialiser that left a controller raw marks it again")
    src = read_source("core/src/bridge/objc_bridge.mm")
    fn = src[src.index("void ObjCBridge::remarkIfStillRaw(uint32_t word) {"):]
    fn = fn[:fn.index("\n}\n")]
    check("only a synthesised controller whose host half is all zero is marked",
          ("!isSynthesisedClass(cls) || !classDescendsFrom(cls, vc)" in fn,
           "if (bytes[i]) return;" in fn,
           "uninitialised_.insert(obj);" in fn),
          (True, True, True))
    tail = src[src.index("if (!super && (cs.flags & CachedSel::kAllocCall)) noteFreshController(cpu.r[0]);"):]
    tail = tail[:tail.index("\n}\n")]
    check("...after every init-family send the host completed",
          "if (cs.flags & CachedSel::kInitFamily) remarkIfStillRaw(cpu.r[0]);" in tail, True)


@tier("anywhere")
def check_no_queued_block_runs_inside_a_framework_call() -> None:
    """The FIFO is not drained from inside a framework call that is not a run loop turn.

    -[CALayer init] holds QuartzCore's class-description lock
    while it asks the guest's layer class about itself; a trap there pumped,
    a drained block made a web view, and its -[CALayer init] waited on the
    same lock on the same thread for ever.
    """
    print("\nno queued block runs inside a framework call")
    src = read_source("core/src/bridge/objc_bridge.mm")
    drain = src[src.index("void ObjCBridge::runQueuedBlocks(bool from_wait, bool main_too) {"):]
    drain = drain[:drain.index("\n}\n")]
    check("the drain declines inside a framework call unless a run loop or a wait asked",
          "if (!from_wait && host_call_depth_ > g_run_loop_turns) return;" in drain, True)
    wait = src[src.index("void ObjCBridge::pumpDuringGuestWait() {"):]
    wait = wait[:wait.index("\n}\n")]
    check("...a guest wait drains anyway, and run loop turns are counted at all three sends",
          ("runQueuedBlocks(true);" in wait,
           src.count("const LoopTurn turning(") >= 3),
          (True, True))


@tier("anywhere")
def check_every_taker_of_the_turn_takes_the_bridge() -> None:
    """Whoever takes the turn takes the section too, and a sync drains what was there.

    The turn stopped being the mutex when guest threads got host threads of
    their own: those interpret without it and take the section per trap, so
    queued_blocks_ is only safe to touch under the section. The dispatch_sync
    hop to the main thread and the main queue's drain inside a turn took the
    turn alone; a guest that posts to the main queue in a loop from one
    thread while another syncs onto it had the launcher die in free() inside
    deque::erase. That same loop kept runQueue draining for a minute, because
    it ran whatever arrived while it ran, not what the sync went behind.
    """
    print("\nevery taker of the turn takes the bridge")
    src = read_source("core/src/bridge/objc_bridge.mm")
    sites = []
    at = src.find("GuestTurn turn(")
    while at >= 0:
        section = src.find("BridgeSection section(", at)
        between = src[at:section] if section >= 0 else src[at:]
        code = "\n".join(l for l in between.splitlines() if not l.lstrip().startswith("//"))
        sites.append(section >= 0 and len(between) < 2500 and
                     "queued_blocks_" not in code and "runQueue" not in code)
        at = src.find("GuestTurn turn(", at + 1)
    check("every GuestTurn in the bridge is followed by its BridgeSection",
          (len(sites) >= 5, all(sites)), (True, True))
    hop = src[src.index('if (sym == "_dispatch_sync" || sym == "_dispatch_barrier_sync") {'):]
    hop = hop[:hop.index("returnToGuest(interpreter, 0);")]
    check("...the dispatch_sync hop takes it before it walks the FIFO",
          hop.index("BridgeSection section(*self_);") < hop.index("self_->runQueue(q);"), True)
    drain = src[src.index("void ObjCBridge::drainMainQueueInTurn(const void* mode) {"):]
    drain = drain[:drain.index("\n}\n")]
    check("...and so does the main queue's drain inside a turn",
          drain.index("BridgeSection section(*self_);") < drain.index("self_->runQueuedBlocks(true, true);"),
          True)
    rq = src[src.index("void ObjCBridge::runQueue(uint32_t queue) {"):]
    rq = rq[:rq.index("\n}\n")]
    check("runQueue runs only what the queue was owed when it began",
          ("for (;;)" in rq,
           "std::count_if(queued_blocks_.begin(), queued_blocks_.end(), owedNow)" in rq,
           "owed; --owed)" in rq),
          (False, True, True))


@tier("anywhere")
def check_a_hosted_thread_waits_for_a_queue_out_of_the_bridge() -> None:
    """A sync from a hosted guest thread waits without the bridge or the turn.

    The block it waits for runs on another host thread and needs both for each
    trap. A dispatch_barrier_sync held the bridge while the block it was
    behind sat at its next send.
    """
    print("\na hosted thread waits for a queue out of the bridge")
    src = read_source("core/src/bridge/objc_bridge.mm")
    fn = src[src.index("void ObjCBridge::waitForQueueBlockOut(uint32_t queue) {"):]
    fn = fn[:fn.index("\nvoid ObjCBridge::runQueue(uint32_t queue) {")]
    hosted = fn[fn.index("if (current_thread_ && current_thread_->hosted) {"):]
    hosted = hosted[:hosted.index("    for (uint64_t spin = 0;; ++spin) {")]
    check("it yields the turn each round and never pumps",
          ("yieldGuestTurn(0.001);" in hosted, "pumpThreads" not in hosted,
           fn.index("current_thread_->hosted") < fn.index("if (!pumping_) pumpThreads();")),
          (True, True, True))


@tier("anywhere")
def check_a_thread_gives_back_before_it_is_done() -> None:
    """A guest thread drains what it autoreleased before it says it is done.

    createThread recycles a finished slot by joining its host thread, and it
    does that holding the turn -- safe only because a thread that has set
    `done` takes nothing afterwards. Its autorelease pool broke that: left to
    pthread_exit, the pool is drained by a TLS destructor, a guest object in it
    is a -release that waits for the turn, and the turn is the joiner's.
    One guest stopped there for good, with its main thread queued behind the
    two. So the guest's whole life on the thread is inside a pool of its own,
    and CoreAnimation's leftovers are committed before `done` as well.
    """
    print("\na thread gives back before it is done")
    src = read_source("core/src/bridge/objc_bridge.mm")
    fn = src[src.index("void ObjCBridge::hostedThreadMain(GuestThread* t) {"):]
    fn = fn[:fn.index("\n}\n")]
    done = fn.index("t->done = true;")
    check("the thread's pool is drained before `done`",
          "@autoreleasepool {" in fn[:done] and "}  // the pool" in fn[:done], True)
    check("...and CoreAnimation's leftovers are committed before it too",
          "[CATransaction flush];" in fn[:done] and "[CATransaction flush];" not in fn[done:],
          True)


@tier("anywhere")
def check_a_dead_guest_thread_says_where(): 
    """The report of a guest thread's death, which used to name only the shim.

    A guest thread that dies is the only trace of itself: the app then hangs,
    and nothing further mentions it. The line said what the bridge refused --
    "the tree's links are not mapped guest memory" -- and not one word about
    which of the guest's own functions was walking that tree.

    A worker that dies in a loop leaves the main thread spinning for ever on
    the mutex it was still holding, and without the name finding the loop means
    counting function entries by hand. The pc and the link register name it,
    and r7 is a frame pointer in every one of these images, so the chain above
    it is free.

    The hosted runner's report; the cooperative pump had the other, and went
    with it in 2026-12.
    """
    print("\na dead guest thread says where")
    src = read_source("core/src/bridge/objc_bridge.mm")
    check("the death report carries the pc and the link register",
          src.count('@"ios32: guest thread stopped: %s (pc %#x, lr %#x)%s"') == 1,
          True)
    # Asked of each report rather than of the file. Counting the walk's own
    # spelling across the whole of objc_bridge.mm answered this question only
    # for as long as the death reports were the only two places a guest
    # thread's frame pointer was walked from -- the stall watch names every
    # live thread the same way now, and the count went to two with both
    # reports still carrying it.
    report = '@"ios32: guest thread stopped: %s (pc %#x, lr %#x)%s"'
    walked = 0
    at = src.find(report)
    while at >= 0:
        if "guestCallChain(" in src[at:at + 260]:
            walked += 1
        at = src.find(report, at + 1)
    check("...and the frames above it", walked == 1, True)


# Twenty thousand callbacks in a moment: a comparator of the guest's, asked by the framework's sort.
_SORTS_AT_LENGTH = """
@interface NSObject { Class isa; }
@end
@interface NSNumber : NSObject
+ (id)numberWithInt:(int)value;
- (int)intValue;
@end
@interface NSMutableArray : NSObject
+ (id)array;
- (void)addObject:(id)o;
- (void)sortUsingFunction:(int (*)(id, id, void *))order context:(void *)context;
@end
static int asked;
static int order(id a, id b, void *context) {
    asked++;
    int one = [a intValue], other = [b intValue];
    return one < other ? -1 : one > other;
}
int sorts(void) {
    id all = [NSMutableArray array];
    for (unsigned i = 0, n = 1; i < 2000; i++) [all addObject:[NSNumber numberWithInt:(n = n * 48271u % 2147483647u) >> 8]];
    [all sortUsingFunction:order context:0];
    return asked > 10000;
}
"""


@tier("mac")
def check_the_progress_line_is_not_written_more_than_once_a_second() -> None:
    """The count prints the progress every five hundred callbacks, and not again within a second.

    A puzzle game's worker asks the main thread for its next frame and waits for it, over and over; with a page of
    a social SDK's up the frame is nothing, and that was eighty thousand callbacks a second and a hundred and sixty
    blocks of the progress. One walk's log had ten thousand of them, a hundred and sixty thousand lines."""
    print("\nthe progress line, of a guest called back without end")
    with tempfile.TemporaryDirectory() as tmp:
        stub = _FOUNDATION_STUB.replace("dyld_stub_binder ]", "dyld_stub_binder, _objc_msgSend ]").replace(
            "NSOperation ]", "NSNumber, NSMutableArray ]")
        image = _class_image(Path(tmp), _SORTS_AT_LENGTH, stub)
        names = subprocess.run(["xcrun", "nm", str(Path(tmp) / "a.dylib")], capture_output=True, text=True).stdout
        at = re.search(r"^([0-9a-f]+) . _sorts$", names, re.M)
        r = subprocess.run([str(M32RUN), str(image), "--classes", "0", "--linked-sdk", "8.0", "--guestcall", "0x" + at[1]],
                           capture_output=True, text=True, timeout=120)
        counts = [int(n) for n in re.findall(r"ios32: (\d+) callbacks, \d+ messages, ", r.stderr)]
        check("more than ten thousand callbacks were made",
              re.search(r"returned .*0x1$", re.sub(r"\033\[[0-9;]*m", "", r.stdout), re.M) is not None, True)
        check("...and the count has said so, a few times at the most", (len(counts) > 0, len(counts) <= 5), (True, True))


@tier("mac")
def check_a_dead_guest_thread_says_what_it_stopped_at() -> None:
    """The line about a thread that ended at an instruction names it, and says "touching" of a fault alone.

    A browser's worker ran into the BKPT of a check of its own. The line said "unsupported IR op at 0x19644e touching
    0", of an instruction the interpreter knows and of an address nothing had touched."""
    print("\na dead guest thread says what it stopped at")
    bodies = {"bkpt": "bkpt #0", "udf": "udf #0", "a load": "mov r1, #0x40\n    ldr r0, [r1]"}
    said = {}
    with tempfile.TemporaryDirectory() as tmp:
        for name, body in bodies.items():
            image = asm_image(Path(tmp), f"""
    .globl _makesOne
_makesOne:
    push {{r7, lr}}
    sub sp, sp, #8
    mov r0, sp
    mov r1, #0
    adr r2, _body
    mov r3, #0
    bl _pthread_create
    movw r0, #0x86a0
    movt r0, #1
    bl _usleep
    add sp, sp, #8
    pop {{r7, pc}}
_body:
    {body}
    bx lr
""", """--- !tapi-tbd
tbd-version: 4
targets:         [ armv7-ios ]
install-name:    '/usr/lib/libpthread.dylib'
exports:
  - targets:     [ armv7-ios ]
    symbols:     [ _pthread_create, _usleep ]
...
""")
            names = subprocess.run(["xcrun", "nm", str(Path(tmp) / "a.dylib")], capture_output=True, text=True).stdout
            at = re.search(r"^([0-9a-f]+) . _makesOne$", names, re.M)
            r = subprocess.run([str(M32RUN), str(image), "--classes", "0", "--linked-sdk", "8.0", "--guestcall",
                                "0x" + at[1]], capture_output=True, text=True, timeout=120)
            line = re.search(r"guest thread stopped: (.*?) at 0x[0-9a-f]+(.*?) ?\(sp ", r.stderr)
            said[name] = line and line[1] + line[2]
    check("an instruction of the guest's own by its name, and an address only where one was touched", said,
          {"bkpt": "unsupported IR op (BKPT)", "udf": "undefined instruction",
           "a load": "guest memory fault touching 0x40"})


@tier("anywhere")
def check_the_main_context_is_still_while_it_waits() -> None:
    """A context that cannot be read is a context a collector answers with abort.

    Boehm stops the world and asks every thread for its registers. Purple
    Emulator says the honest thing about a guest thread already -- one sitting
    on a condition variable, a semaphore, a guest mutex or a sleep is not
    executing, and its registers are the ones it stopped with -- but the main
    context counted as "running" unless it had reached a park point, and the
    wait for a guest mutex is not one.

    A Mono guest on the phone is the report, and one run of its log has the
    whole chain in order: a guest thread inside GC_stop_world at _thread_suspend; the
    main context five seconds into waiting for the Mono lock that thread holds;
    the stop asked of the main context withdrawn because it "did not reach a
    trap in 2.00 s"; `thread_get_state refused ... names the main context,
    running`; and then `guest called abort` out of Boehm.

    The main context in that wait is holding neither the bridge nor the turn
    and is standing at the trap that brought it in, so its registers are the
    guest's own and do not move. It says so now, for the length of the wait --
    and a stop asked for while the wait is on is honoured to its end rather
    than dropped the moment the mutex comes free, because the collector is
    reading those registers.
    """
    print("\nthe main context is still while it waits")
    src = read_source("core/src/bridge/objc_bridge.mm")
    hdr = read_source("core/include/ios32/objc_bridge.h")
    check("the main context says it is standing still while it waits",
          "class MainParked {" in src
          and "void ObjCBridge::holdMainStill(Interpreter& interpreter, bool still) {"
          in src
          and "void holdMainStill(Interpreter& interpreter, bool still);" in hdr, True)
    # Both of the main context's waits, because a collector asks whenever it
    # asks: the one that sleeps behind a holder with a core of its own, and the
    # one that retries against any other holder.
    check("...in both of the waits it has",
          src.count("const MainParked parked(*this, interpreter);"), 2)
    check("...and a stop asked for during one is honoured to its end",
          "if (main_suspends_.load(std::memory_order_acquire) > 0) {\n"
          "        parkMainContext(interpreter);" in src, True)
    # And it costs nothing where nothing reads it.
    check("...and none of it happens with the Mach answers off",
          "const bool on_ = machThreadsHonest();" in src, True)


@tier("local")
def check_the_stall_watch_sees_a_call_still_running() -> None:
    """The stall watch counts a call's slices, not only finished calls.

    A guest can measure its text for two minutes inside one call; every
    heartbeat said "0 steps ... blocked", and the same comparison decides
    whether the turn is taken back.
    """
    print("\nthe stall watch sees a call still running")
    src = read_source("core/src/bridge/objc_bridge.mm")
    hdr = read_source("core/include/ios32/objc_bridge.h")
    check("each slice boundary counts, and the watch reads both counts",
          ("std::atomic<uint64_t> slice_steps_{0};" in hdr,
           "slice_steps_.fetch_add(nested.steps() - *steps_told, std::memory_order_relaxed);\n"
           "    *steps_told = nested.steps();\n"
           "    // A Mach stop asked for on the main context" in src,
           "last_steps = guest_steps_ + slice_steps_.load(std::memory_order_relaxed);" in src,
           "const uint64_t steps =\n                guest_steps_ + slice_steps_.load(std::memory_order_relaxed);\n"
           "            // And the traps," in src),
          (True, True, True, True))
    # And the count is said over the seconds it covers, not as "the last
    # second": the watch speaks every five.
    check("...and says the count over the time it covers",
          ('traps in the last %.0f s, so it is %s.' in src,
           "last_steps_at > 0.0 ? now - last_steps_at : quiet," in src),
          (True, True))
    # And a call that traps before any slice ends -- a loader raising and
    # catching its way through its scripts -- is counted at its traps, a
    # slice's worth at a time: the watch said "has run 6726 steps" of a call
    # that ran three thousand million.
    call = src[src.index("StopReason ObjCBridge::runGuestCall("):]
    call = call[:call.index("BridgeResult br = dispatch(nested, nested.stopImport());")]
    check("a call that traps before a slice ends is counted at its traps, a slice's worth at a time",
          ("            if (r != StopReason::ImportTrap) break;\n" in call,
           "            if (nested.steps() - run.steps_told >= kGuestSlice) {\n"
           "                slice_steps_.fetch_add(nested.steps() - run.steps_told, std::memory_order_relaxed);\n"
           "                run.steps_told = nested.steps();\n"
           "            }\n" in call,
           call.index("if (r != StopReason::ImportTrap) break;")
           < call.index("if (nested.steps() - run.steps_told >= kGuestSlice) {")),
          (True, True, True))
    # And the calls of a GuestCalls, each short, told a slice's worth at a
    # time between two: guest_steps_ hears of them only when they end.
    each = src[src.index("bool ObjCBridge::makeGuestCall("):]
    each = each[:each.index("\n}\n")]
    check("...and the calls of a GuestCalls between two, a slice's worth at a time",
          "if (nested.steps() - c.steps_told_ >= kGuestSlice) {\n"
          "            atGuestSliceEnd(nested, c.slot_, &c.steps_told_, /*park=*/false);" in each, True)
    if not PRIMARY_IMAGE.exists():
        check("the probe's app is staged", False, True)
        return
    r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", "--turnwatch"],
                       capture_output=True, text=True)
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout + r.stderr)
    m = re.search(r"a call of (\d+) steps that traps every 404 (\w+); (\w+) traps taken; "
                  r"counted while it ran: ([\w ]+)\n", out)
    # Before: "none of it".
    check("...which m32run --turnwatch runs: 808004 steps and 2000 traps in one call",
          m.groups() if m else None,
          ("808004", "returned", "2000", "all but the last slice"))


@tier("local")
def check_a_loop_answered_trap_restarts_the_callback_budget() -> None:
    """A callback that calls memcpy now and then is not one that is stuck.

    The callback budget cuts a callback that has run four thousand million
    steps without returning to native code, and what moved it was a trap that
    went through dispatch. memcpy, the string and divide helpers and the SjLj
    pair are answered inside the interpreter's loop now, and only every
    4096th of those reaches dispatch. A guest that compresses eight megabytes
    with zlib at level nine inside a display-link callback runs eleven
    thousand million steps with a few hundred memcpys and nothing else: it
    was cut half-way, as stuck, and what it had half done faulted afterwards.

    The interpreter counts the traps it answers itself, and the budget is
    restarted where that count has moved. Driven through **m32run
    --turnwatch** under IOS32_CALLBACK_BUDGET, which names a budget a test
    can reach.
    """
    print("\na trap the loop answered restarts the callback budget")
    cpu = read_source("core/include/ios32/cpu.h")
    run = read_source("core/src/interpreter/run.cpp")
    src = read_source("core/src/bridge/objc_bridge.mm")
    check("the interpreter counts the traps its loop answers, and the count is never taken",
          ("uint64_t fastTrapsAnswered() const { return fast_answered_; }" in cpu,
           "    ++fast_traps_;\n    ++fast_answered_;\n" in run,
           cpu.count("fast_answered_ = 0;"), run.count("fast_answered_")),
          (True, True, 1, 1))
    call = src[src.index("StopReason ObjCBridge::runGuestCall("):]
    call = call[:call.index("BridgeResult br = dispatch(nested, nested.stopImport());")]
    each = src[src.index("bool ObjCBridge::makeGuestCall("):]
    each = each[:each.index("\n}\n")]
    # Before: the budget was compared with nothing looked at first.
    restart = ("                if (nested.fastTrapsAnswered() != run.fast_seen) {\n"
               "                    run.fast_seen = nested.fastTrapsAnswered();\n"
               "                    run.budget_from = nested.steps();\n"
               "                }\n"
               "                if (nested.steps() - run.budget_from >= budget) {\n")
    check("the budget is restarted at a slice's end where that count has moved, before it is compared, "
          "and each call's starts from its own first step",
          (restart in call, "run.fast_seen = nested.fastTrapsAnswered();" in each,
           "run.budget_from = nested.steps();" in each,
           "const uint64_t budget = callbackBudget();" in call, "kCallbackBudget" in call),
          (True, True, True, True, False))
    check("...and IOS32_CALLBACK_BUDGET names another budget, read once",
          ('const char* v = getenv("IOS32_CALLBACK_BUDGET");' in src,
           "return n ? static_cast<uint64_t>(n) : kCallbackBudget;" in src),
          (True, True))
    if not PRIMARY_IMAGE.exists():
        check("the probe's app is staged", False, True)
        return

    def asked(who: str = "a callback", **more: str) -> list:
        env = {k: v for k, v in os.environ.items()
               if k not in ("IOS32_CALLBACK_BUDGET", "IOS32_ARITH_FAST")}
        r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", "--turnwatch"],
                           capture_output=True, text=True, timeout=300,
                           env={**env, "IOS32_CALLBACK_BUDGET": "20000000", **more})
        out = re.sub(r"\033\[[0-9;]*m", "", r.stdout + r.stderr)
        return re.findall(who + r" that ([^:\n]+): ([^\n]+)\n", out)

    want = [("spins 10M steps and calls memcpy, 8 times", "returned 42"),
            ("spins 10M steps 8 times and calls nothing", "step limit"),
            ("spins 30M steps and calls memcpy, 3 times", "step limit")]
    # Before: the first was a step limit too.
    check("under a budget of 20M steps, a memcpy every 10M keeps a callback alive; none, or one every 30M, does not",
          asked(), want)
    check("...and the same with memcpy sent through the bridge (IOS32_ARITH_FAST=0)",
          asked(IOS32_ARITH_FAST="0"), want)
    # main() and what comes before it are not callbacks and had a loop of
    # their own, in which only a trap that stopped the run started the budget
    # again. An app whose runtime starts up inside main(), before there is a
    # delegate, computes for two thousand million steps between two of those
    # and was given up on as one that did not launch.
    check("the launch goes by the same rule: main() is not given up on while it calls out",
          (asked("a launch"), asked("a launch", IOS32_ARITH_FAST="0")), (want, want))
    host = read_source("core/host/guest_runtime.mm")
    host = host[host.index("StopReason runGuest(uint32_t addr, uint64_t budget, Interpreter* out,"):]
    check("...which is what the launcher runs it by",
          "return runServingTraps(*out, addr, args, budget, [&](uint32_t import) {" in host[:host.index("\n}\n")], True)


@tier("local")
def check_a_thread_body_is_not_cut_by_the_callback_budget() -> None:
    """The body of a thread the guest started runs past the callback budget.

    The budget cuts a callback that has run four thousand million steps with no
    trap served, to free a framework that waits for its answer. Nobody waits
    for the return of a thread's body -- NSThread's, an operation's,
    performSelectorInBackground:'s -- and a thread made with pthread_create is
    never cut; one made through Foundation was. A game's network thread polls
    its flags in a loop that sleeps nowhere until the game says quit, and
    another's builds its tables for longer than the budget: both were cut
    half-way, "step limit", and what they had half done was lost.

    A body keeps its slices and its turns and ends with the session. Driven
    through **m32run --turnwatch** under IOS32_CALLBACK_BUDGET: the same spin
    as a body and as a callback on a lent thread.
    """
    print("\na thread's body is not cut by the callback budget")
    src = read_source("core/src/bridge/objc_bridge.mm")
    call = src[src.index("StopReason ObjCBridge::runGuestCall("):]
    call = call[:call.index("BridgeResult br = dispatch(nested, nested.stopImport());")]
    over = call[call.index("                if (nested.steps() - run.budget_from >= budget) {\n"):]
    over = over[:over.index("atGuestSliceEnd(")]
    # Before: `if (nested.steps() - budget_from >= budget) break;`, whoever ran.
    check("past the budget a callback is cut and a thread's body is not, and its count starts again",
          ("if (!current_thread_ || !current_thread_->thread_body) break;" in over,
           "run.budget_from = nested.steps();" in over,
           over.index("thread_body) break;") < over.index("run.budget_from = nested.steps();")),
          (True, True, True))
    check("...said once for the call, and the end of the session still ends it",
          ("if (!body_over_budget) {\n                        body_over_budget = true;" in over,
           "a body, kept running" in over,
           "bool body_over_budget = false;" in call,
           call.index("if (shut_down_) {") < call.index("thread_body) break;")),
          (True, True, True, True))
    if not PRIMARY_IMAGE.exists():
        check("the probe's app is staged", False, True)
        return
    env = {k: v for k, v in os.environ.items() if k != "IOS32_CALLBACK_BUDGET"}
    r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", "--turnwatch"],
                       capture_output=True, text=True, timeout=300,
                       env={**env, "IOS32_CALLBACK_BUDGET": "20000000"})
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout + r.stderr)
    got = dict(re.findall(r"  (a thread's body|a lent thread's callback) that spins 10M steps "
                          r"8 times and calls nothing: ([^\n]+)\n", out))
    # Before: "step limit" for both.
    check("under a budget of 20M steps, a body that spins 80M steps and calls nothing returns",
          got.get("a thread's body"), "returned 42")
    check("...and the same spin as a callback on a lent thread is still cut",
          got.get("a lent thread's callback"), "step limit")
    check("...and the body says it passed the budget, once",
          len(re.findall(r"a thread's body has run \d+ steps with no trap served, at 0x[0-9a-f]+: "
                         r"a callback is cut there; a body, kept running", out)), 1)


@tier("local")
def check_the_stall_watch_takes_the_turn_from_a_gone_thread_only() -> None:
    """A guest that only traps is looping, and a living thread keeps its turn.

    A main thread went round a guest loop that sends a message every few
    instructions for thirty-nine seconds. Each run of the interpreter stops at
    the trap, so no slice ended and no call returned, and both step counts the
    watch reads stood still: every line said "0 steps ... blocked, not
    looping". At twenty seconds the watch took the turn from that thread, which
    was running the guest at the time -- with a second thread waiting, two
    would then have been inside the guest at once.

    The watch is a thread of the launcher's and is not built into m32run, so
    the probe drives what it decides with -- stallVerdict and
    reclaimTurnFromGoneThread -- and the source is read for the watch using
    them.
    """
    print("\nthe stall watch takes the turn from a gone thread only")
    r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", "--turnwatch"],
                       capture_output=True, text=True)
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout + r.stderr)
    # Before: "ran 0 steps ..." was all the watch read, and that alone is
    # "blocked, not looping" -- the probe prints that reading beside this one.
    loop = re.search(r"a holder that only takes traps ran (\d+) steps and took (\w+) traps "
                     r"in 50 ms: the watch calls it ([\w, ]+)\n"
                     r"  \(\d+ traps; by the steps alone it would be ([\w, ]+)\)", out)
    check("a holder that takes traps and ends no slice is looping, by its traps",
          loop.groups() if loop else None,
          ("0", "some", "looping", "blocked, not looping"))
    # Before: "taken from the living thread: yes; somebody else got in beside
    # it: yes".
    living = re.search(r"held a minute by the watch's count, was taken from the living "
                       r"thread: (\w+); somebody else got in beside it: (\w+)", out)
    check("its turn is not taken, however long it is held, and nobody gets in beside it",
          living.groups() if living else None, ("no", "no"))
    check("...and the watch says so instead, once",
          len(re.findall(r"the thread is still in the process, so the turn is left with it",
                         out)), 1)
    gone = re.search(r"ran no destructor is (\w+); the turn was free before the watch "
                     r"asked: (\w+); taken back from the gone thread: (\w+); free "
                     r"after: (\w+)", out)
    check("a turn left by a thread that is gone is taken back, at once",
          gone.groups() if gone else None, ("gone", "no", "yes", "yes"))
    check("...and a free turn is nobody's to take",
          "with the turn free the watch takes nothing: yes" in out, True)
    src = read_source("core/src/bridge/objc_bridge.mm")
    watch = src[src.index("void ObjCBridge::startStallWatch() {"):]
    watch = watch[:watch.index("void ObjCBridge::stopStallWatch() {")]
    check("the watch reads the traps beside the steps, and says both",
          ("const uint64_t traps = trap_seq_.load(std::memory_order_relaxed);" in watch,
           "last_traps = traps;" in watch,
           "last_traps = trap_seq_.load(std::memory_order_relaxed);" in watch),
          (True, True, True))
    # And what it calls the guest is the main context's own traps: the line is
    # about a main thread that has not come back. A guest's streaming
    # thread can poll two hundred thousand times a second beside a main thread
    # standing in Core Animation's wait: "0 steps ... 5,167,678 traps ... so
    # it is looping". Before: "looping" for the poller, by every thread's.
    poll = re.search(r"a thread of the guest's own that only takes traps took (\w+) in 50 ms, "
                     r"(\w+) of them the main context's: the watch calls it ([\w, ]+)\n"
                     r"  \(by every thread's traps it would be ([\w, ]+)\)", out)
    check("a thread of the guest's own that polls does not make the main thread a looping one",
          poll.groups() if poll else None,
          ("some", "none", "blocked, not looping", "looping"))
    check("...the verdict is made of the main context's traps, counted where its trap is noted",
          ("const uint64_t main_traps = main_trap_seq_.load(std::memory_order_relaxed);" in watch,
           "stallVerdict(steps - last_steps, main_traps - last_main_traps)," in watch,
           "last_main_traps = main_traps;" in watch,
           "last_main_traps = main_trap_seq_.load(std::memory_order_relaxed);" in watch,
           "    if (!current_thread_) {\n"
           "        main_trap_pc_.store(interpreter.cpu().r[14], std::memory_order_relaxed);" in src,
           src.index("if (!current_thread_) {\n        main_trap_pc_.store(")
           < src.index("main_trap_seq_.store(main_trap_seq_.load(std::memory_order_relaxed) + 1,")
           < src.index("// Which imports that interpreter may answer inside its own loop.")),
          (True, True, True, True, True, True))
    # Whether anything moved, which only ever leaves a turn where it is, stays
    # every thread's.
    check("...the line says how many of the traps were the main thread's, and `moved` is all of them",
          ("%llu of \"\n                  @\"those traps were the main thread's." in watch,
           "const bool moved = steps != last_steps || traps != last_traps;" in watch),
          (True, True))
    check("...every trap is counted, before anything answers it",
          src.index("trap_seq_.store(trap_seq_.load(std::memory_order_relaxed) + 1,")
          < src.index("if (const void* sync = cxxSyncAliasFor(import_index))"), True)
    check("...and a guest going round is asked what it is sending",
          "if (traps != last_traps) reportSendsSinceLast();" in watch, True)
    reclaim = src[src.index("bool ObjCBridge::reclaimTurnFromGoneThread("):]
    reclaim = reclaim[:reclaim.index("\n}\n")]
    # No clock on the way to the taking: the one test that returns before it
    # is the kernel's list, and the holder is asked about again under the
    # section the turn changes hands in.
    taking = reclaim[reclaim.index("    BridgeSection section(*this);"):]
    check("the turn is taken on the kernel's answer alone, asked again under the section",
          ("if (threadStillExists(tid)) {" in reclaim,
           "kAbandonedTurnSeconds" in taking,
           "if (!turn_owner_ || turn_owner_tid_.load(std::memory_order_relaxed) != tid)"
           in taking),
          (True, False, True))


@tier("anywhere")
def check_a_frame_says_who_spent_it() -> None:
    """A frame rate cannot tell a guest that is working from one that is waiting.

    A guest can present two thirds of a frame a second while its camera
    chain runs at twenty-nine and a worker of its own runs flat out. Two
    completely different faults produce that line. Either the game loop really
    is running a hundred million interpreted instructions per frame -- in which
    case the answer is the engine -- or it is running almost none and waiting,
    in which case the answer is whatever this side is doing to the main context.
    The rate is the same number either way, and nothing else in the log splits
    it.

    guest_steps_ is the main context's own count, kept in callGuest, and every
    guest thread keeps its own in its Interpreter -- the progress line already
    adds them up for exactly that reason. Differenced across two presents they
    are the frame, split into what the game loop ran and what everybody else ran
    while it did.

    Counted at presentRenderbuffer:, beside the increment that already happens
    there: it is the one boundary both backends answer and it is the guest
    saying the frame is finished.
    """
    print("\na frame says who spent it")
    src = read_source("core/src/bridge/objc_bridge.mm")
    hdr = read_source("core/include/ios32/objc_bridge.h")
    check("the frame cost is taken where the frame is counted",
          "presented_.fetch_add(1, std::memory_order_relaxed);\n"
          "            noteFrameCost();" in src, True)
    body = src[src.index("void ObjCBridge::noteFrameCost() {"):]
    body = body[:body.index("\n}\n")]
    # The split is the point. Main alone would be satisfied by a line that
    # cannot tell a busy worker from an idle machine.
    check("...and it is a split, not a total",
          "for (const GuestThread& t : threads_) others += t.stepsSoFar();" in body
          and "const uint64_t main_steps = guest_steps_;" in body, True)
    # A slot's Interpreter is made fresh when a thread starts into it, so the
    # sum over the slots drops every time one is recycled -- thirty times a
    # second on a guest whose camera queue hands each frame's block to a
    # thread of its own. Differenced, that read as negative: the line printed
    # "18446744073647459764 instructions on the other threads".
    # And of the main context's own instructions, the ones that are not the
    # game loop at all. The camera's delegate runs on the main thread from the
    # pump, so it is charged to the main context exactly as the game loop is
    # and there is no telling the two apart from outside -- which matters when
    # a guest delivers twenty-eight camera frames a second and presents one and
    # a half.
    check("...with the camera's delegate told apart from the game loop",
          "const uint64_t before = guest_steps_;" in src
          and "camera_steps_ += guest_steps_ - before;" in src
          and "%llu of them the camera's delegate" in src, True)
    check("...over slots whose previous occupants are still counted",
          "uint64_t others = retired_thread_steps_;" in body
          and "if (slot < threads_.size()) retired_thread_steps_ +="
              " threads_[slot].stepsSoFar();" in src, True)
    # The same sum the progress line has always printed, which had the same
    # hole and was quietly under-reporting the guest's own work.
    check("...and the progress line counts them too",
          "uint64_t steps = guest_steps_ + retired_thread_steps_;" in src, True)
    check("...differenced against the frame before",
          "const uint64_t dmain = main_steps - was_main;" in body
          and "const uint64_t dother = others - was_others;" in body, True)
    # The first present has nothing to difference against, and its "since 1970"
    # interval would read as a frame that took fifty-six years.
    check("...with the first present taken as a mark and not a frame",
          "if (then == 0.0) return;" in body, True)
    # A guest at sixty frames a second must not put sixty lines a second in the
    # log, and a slow frame means nothing without a fast one to compare it to.
    check("...printing the slow frames, and a sample of the rest",
          "if (dt < 0.1 && frames_seen_ > 4 && frames_seen_ % 300 != 0) return;"
          in body, True)
    # The state moves before the early returns, or a skipped line would make the
    # next one measure two frames and call it one.
    mark = body.index("last_frame_at_ = now;")
    check("...and the mark is moved before anything can return",
          mark < body.index("if (dt < 0.1"), True)
    # The split says the guest was waiting; the census says what for. The
    # stall threshold cannot be the one to ask -- a guest at two thirds of a
    # frame a second is not wedged and never trips it -- and the heartbeat is
    # twenty seconds apart, so it lands wherever it lands.
    check("...and a slow frame asks the pump for the thread census",
          "if (dt >= 0.25 && now - last_pump_report_ >= 2.0)"
          " report_after_frame_ = true;" in body
          and "if (report_after_frame_) {" in src
          and "report_after_frame_ = false;" in src, True)
    # And where those instructions went, which is the question the split
    # raises and cannot answer. The self-armed profile fires on a call that
    # runs two hundred million instructions without returning, because that is
    # a stall; a frame is not one, so the one call that sets the frame rate was
    # the one the profile never looked at.
    check("...and a slow frame is profiled over the frame, not over a stall",
          "armFrameProfile(current_);" in src
          and "reportFrameProfile(current_);" in src
          and "if (current_ && !profile_ended && dt >= frame_profile_after &&\n"
              "        now - last_frame_profile_ >= 10.0) {" in src
          and 'getenv("IOS32_FRAMEPROF_MS")' in src
          and ": 250.0;" in src, True)
    check("...and the roll-up lists eight functions unless IOS32_HOTTOP says how many, at most 64",
          ('getenv("IOS32_HOTTOP")' in read_source("core/src/interpreter.cpp"),
           "return static_cast<size_t>(n < 1 ? 8 : n > 64 ? 64 : n);" in read_source("core/src/interpreter.cpp"),
           "for (size_t i = 0; i < top.size() && i < listed; ++i) {" in read_source("core/src/interpreter.cpp")),
          (True, True, True))
    # Armed at one present and ended at the next, whatever that frame cost, so
    # the count is a frame. The end sat past the return that skips a fast
    # frame's line, and a profile armed on a slow frame stayed armed until the
    # next slow one or the three hundredth: under the JIT, ten seconds of the
    # main context interpreted, a profiled slice running in the facilities'
    # loop rather than in blocks.
    end_at = body.index("reportFrameProfile(current_);")
    check("...armed at one present and ended at the next, a fast frame or a slow one",
          (end_at < body.index("if (then == 0.0) return;"),
           end_at < body.index("if (dt < 0.1"),
           end_at < body.index("armFrameProfile(current_);"),
           body.count("reportFrameProfile(") == 1),
          (True, True, True, True))
    check("the frame's own counters are the bridge's",
          "double last_frame_at_ = 0.0;" in hdr
          and "uint64_t last_frame_main_ = 0;" in hdr
          and "uint64_t last_frame_others_ = 0;" in hdr
          and "void noteFrameCost();" in hdr, True)


@tier("anywhere")
def check_a_yield_gives_way() -> None:
    """sched_yield returned at once and gave way to nobody.

    The shim answers _usleep, _sleep, _nanosleep and _sched_yield by setting
    `yield_` and returning. That flag ends a *pumped* slice, and ObjCBridge's
    own note says as much where it clears it -- "a yield asked for on the main
    thread is not ours". So on the main context the call did nothing at all.

    That was right while the premise beside the guest mutexes held: one guest
    context live at a time, giving way only at an explicit sleep. It stopped
    being right when guest threads got host threads of their own.

    An engine that takes boost::detail::spinlock is what it costs:
    boost's spin calls sched_yield and then nanosleep(1us) as it backs off;
    with both answered instantly the main context spins at interpreter speed.
    The device's own profile names it -- boost::detail::spinlock::lock and
    boost::detail::yield are seventy-six per cent of a 385-million instruction
    callback -- while the display sits at one frame a second with eighty-eight
    million instructions charged to each one.

    Two things are owed at that point and only one of them is the turn. The
    device's counters say the turn is barely contended at all: four hand-overs
    in a session against two thousand spins. So the thread holding that
    spinlock is short of something the main context *delivers* rather than
    something it holds -- a queued block, a UI send remade on the main thread, a
    camera frame -- and none of those move while the main context spins,
    because a spin is not a run loop.
    """
    print("\na yield gives way")
    libc = read_source("core/src/bridge/libc_bridge.mm")
    # mach_wait_until is one more sleep, and joins the same arm.
    at = libc.index('sym == "_sched_yield" || sym == "_mach_wait_until") {')
    body = libc[at:libc.index("ret32(cpu, 0);", at)]
    check("the sleep shims still end a pumped slice", "yield_ = true;" in body, True)
    check("...and now hand the turn to anyone blocked on it",
          "objc.handOverGuestTurn();" in body, True)
    check("...and pump, because the turn is not the only thing owed",
          "objc.pumpDuringGuestWait();" in body, True)
    src = read_source("core/src/bridge/objc_bridge.mm")
    pump = src[src.index("void ObjCBridge::pumpDuringGuestWait() {"):]
    pump = pump[:pump.index("\n}\n")]
    # The main context's pump, and never from inside itself: it runs guest
    # threads and queued blocks, and a block that reached here would otherwise
    # re-enter the pump that is running it.
    check("the pump is the main context's and never re-entered",
          "if (current_thread_ || pumping_ || shut_down_ || died_) {" in pump,
          True)
    # This is the innermost instruction of a loop that runs millions of times a
    # frame. Unlimited, the cure would cost more than the disease.
    check("...and is rate-limited, because a spin calls it a million times",
          "if (now - last < 0.001) {" in pump, True)
    # The size of the spin, said out loud. A guest that sleeps to pace itself
    # makes a handful of these a second; one spinning on a lock makes millions,
    # and without the number there is no way to tell which a run was -- or
    # whether a fix for it moved anything.
    check("...counting how big the spin was and how much of it was answered",
          "noteGuestWait(true);" in pump and "noteGuestWait(false);" in pump
          and "guest sleeps and yields, %llu of them pumped" in src, True)
    check("...and turns the whole crank while it is there",
          all(w in pump for w in ("pumpThreads();", "reapThreadedQueues();",
                                  "runQueuedBlocks(true);", "runHostWork();",
                                  "deliverCameraFrame();")), True)


@tier("anywhere")
def check_the_death_report_reads_only_guest_memory() -> None:
    """The report of a guest thread's death, which used to take the host with it.

    When a guest thread dies, the registers are printed and then the memory
    two of them point at, because a fault address on its own says which offset
    was added and not which pointer it was added to. The bounds test on those
    two registers was a range check, and a range check is not a mapping check:
    0xdead007c is inside the range and is not guest memory, so reading it is a
    read of the guest base plus that on the host -- and bridge code runs with
    the fault handler down.

    A guest could die there. A guest thread stopped with a poison word in a
    register, and the report of that death faulted at 0x3dead007c and took the
    launcher with it after 170 frames -- a diagnostic killing the process it
    was diagnosing.

    Both ends checked, because a base inside a region says nothing about the
    thirty-two bytes after it.
    """
    print("\nthe death report reads only guest memory")
    src = read_source("core/src/bridge/objc_bridge.mm")
    check("the report checks the words are mapped, not just in range",
          "if (!memory_.isMapped(base) ||\n            static_cast<uint64_t>(base) + 0x20 > memory_.regionEnd(base)) {"
          in src, True)
    check("...and says so rather than printing nothing",
          '@"ios32:   [%#x] is not mapped guest memory", base' in src, True)


@tier("anywhere")
def check_a_park_listens_for_what_can_end_it() -> None:
    """A parked hosted thread is woken by what can end its wait.

    A sleep ends on the clock and an unsignalled condition wait on a signal
    or its deadline. A timed worker went round its trap 2.5 million times a
    second: its relative deadline was read afresh at every
    entry and never came due, while its park ended at once on the first.

    And the signal a condition wait listens for is one to its own condition,
    or to one sharing its cell of a small table: a guest that posted a
    semaphore of its own a hundred and eighty thousand times a second had
    every thread parked on any other condition go round its trap for each.
    """
    print("\na park listens for what can end it")
    src = read_source("core/src/bridge/objc_bridge.mm")
    park = src[src.index("void ObjCBridge::parkHostedThread(GuestThread& t) {"):]
    park = park[:park.index("\n}\n")]
    check("a sleep and an unsignalled condition wait ignore mutex releases",
          ("const bool clock_only = t.sleep_until > 0.0;" in park,
           "const bool on_signal = !clock_only && t.wait_cond && !t.wait_reacquiring;" in park,
           "if (clock_only) return false;" in park,
           "return libc_.condSignalsNear(wait_cond) != signals;" in park,
           "libc_.condSignals() != signals" in park),
          (True, True, True, True, False))
    check("...the snapshot is taken at the trap, and a reacquiring wait still listens",
          ("t.wait_reacquiring = woken || expired();" in src,
           "t.wait_signals = libc_.condSignalsNear(cond);" in src,
           "t.wait_reacquiring = false;" in src),
          (True, True, True))
    # A relative wait re-entered keeps the deadline it began with, and a wait
    # that is over bar its mutex does not end its park on that deadline.
    check("...a re-entered wait keeps its first deadline, and a due one sleeps",
          ("if (timed && t.wait_cond == cond && t.wait_deadline > 0.0)" in src,
           "deadline = t.wait_deadline;" in src,
           "const double deadline = t.wait_reacquiring ? 0.0 : t.wait_deadline;" in park),
          (True, True, True))
    libc = read_source("core/src/bridge/libc_bridge.mm")
    sig = libc[libc.index('if (sym == "_pthread_cond_signal" || sym == "_pthread_cond_broadcast") {'):]
    sig = sig[:sig.index("ret32(cpu, 0);")]
    check("...and every signal is counted where a park can read it",
          ("cond_signals_.fetch_add(1, std::memory_order_release)" in sig,
           "cond_cells_[condCell(cv)].fetch_add(1, std::memory_order_release);" in sig),
          (True, True))


@tier("local")
def check_a_semaphore_park_ends_on_its_post() -> None:
    """A thread parked on a semaphore is woken by a post to it, and not by a mutex.

    A park is a wait of one two-millisecond slice that something may end
    early. A guest mutex being let go of ended every park in the process,
    whatever it was a park on, and a semaphore post ended none: the waiter
    found it at the end of its slice. A managed runtime's five pool threads
    sat in _semaphore_wait while its main thread loaded a scene, nine or ten
    thousand unlocks a second, and each went round its trap for every one --
    a hundred and fifty thousand times in five seconds, each time through
    the bridge the main thread was working in.

    A release now wakes the parked threads only when a park it can end is
    under way -- not a sleep, not a wait for a signal, not a wait on a
    semaphore -- and a post wakes a thread parked on a semaphore at once.
    The slice is still the bound on anything missed.

    **m32run --hthreads** parks a thread on a semaphore and lets a mutex go
    a hundred thousand times: the parks made meanwhile are at most one a
    slice (five in 14 ms where this was written; 2392 with the old wake).
    Then it posts, twenty-one times over, and times the thread to its end:
    the median was 36 microseconds, and 1.5 ms left to the slice. The bounds
    are one park a slice and two to spare, and a median under half a
    millisecond, which a loaded host moves less than it moves a single
    wake. IOS32_PARK_WAKE=0 is the arm that has to lose both.
    """
    print("\na semaphore park ends on its post")
    src = read_source("core/src/bridge/objc_bridge.mm")
    park = src[src.index("void ObjCBridge::parkHostedThread(GuestThread& t) {"):]
    park = park[:park.index("\n}\n")]
    check("a park on a semaphore listens for posts to it, and is not one a release can end",
          ("const bool on_release = !clock_only && !on_signal && !on_sem;" in park,
           "return libc_.semaphorePostsNear(park_sem) != sem_posts;" in park,
           "if (on_release) parked_for_release_.fetch_add(1, std::memory_order_relaxed);" in park,
           "if (on_sem) parked_on_sem_.fetch_add(1, std::memory_order_seq_cst);" in park),
          (True, True, True, True))
    freed = src[src.index("void ObjCBridge::guestMutexFreed() {"):]
    freed = freed[:freed.index("\n}\n")]
    check("a release wakes the parked threads only for a park it can end",
          "(parkWakeOn() ? parked_for_release_ : parked_now_).load(std::memory_order_relaxed))"
          in freed, True)
    check("all three kinds of semaphore count from the trap and tell the park of a post",
          (src.count("guestSemaphorePosted();"),
           src.count("park_sem_posts = libc_.semaphorePostsNear(")),
          (3, 3))
    check("the switch is in docs/debugging.md",
          "`IOS32_PARK_WAKE=0`" in read_source("docs/debugging.md"), True)
    if not PRIMARY_IMAGE.exists():
        check("the probe's app is staged", False, True)
        return

    def run(env_changes: dict) -> tuple:
        env = dict(os.environ)
        env.pop("IOS32_PARK_WAKE", None)
        env.update(env_changes)
        r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", "--hthreads"],
                           capture_output=True, text=True, env=env, timeout=300)
        if r.returncode != 0:
            raise SystemExit(f"m32run --hthreads failed:\n{r.stdout}\n{r.stderr}")
        out = re.sub(r"\033\[[0-9;]*m", "", r.stdout + r.stderr)
        parks = re.search(r"a thread parked on a semaphore while a mutex is let go (\d+) "
                          r"times: (\d+) parks in (\d+) ms \((\d+) slices\), (.*)", out)
        post = re.search(r"a post to the semaphore a thread is parked on: (\d+) of 21 "
                         r"ended, the median (\d+) us after the post", out)
        return parks, post

    def measured() -> tuple:
        (parks, post), (old_parks, old_post) = run({}), run({"IOS32_PARK_WAKE": "0"})
        if not (parks and post and old_parks and old_post):
            return None
        print(f"       ({parks.group(2)} parks in {parks.group(3)} ms and a median of "
              f"{post.group(2)} us; with IOS32_PARK_WAKE=0 {old_parks.group(2)} parks in "
              f"{old_parks.group(3)} ms and {old_post.group(2)} us)")
        return (parks.group(1), parks.group(5),
                int(parks.group(2)) <= int(parks.group(4)) + 2,
                post.group(1), int(post.group(2)) < 500,
                int(old_parks.group(2)) > 10 * (int(old_parks.group(4)) + 2),
                old_post.group(1), int(old_post.group(2)) >= 500)

    want = ("100000", "still waiting", True, "21", True, True, "21", True)
    got = measured()
    if got != want:
        # On the clock, and another suite may be running beside this one.
        print("       (once more)")
        got = measured()
    check("a mutex let go 100000 times ends no park on a semaphore: one park a slice",
          got and got[:3], want[:3])
    check("a post ends the park: the median of 21 under half a millisecond",
          got and got[3:5], want[3:5])
    check("with IOS32_PARK_WAKE=0 the releases end it, and the post waits for the slice",
          got and got[5:], want[5:])


@tier("anywhere")
def check_a_main_turn_drains_the_main_queue() -> None:
    """A run loop the guest turns on the main thread runs the main queue's work.

    A guest can dispatch a block to the main queue from
    -application:didFinishLaunchingWithOptions: and spin
    -runMode:beforeDate: until the block has run; with nothing to run
    it the launch never returned. A device drains the main
    queue from inside that loop. The host's own main queue does as much where
    the launch did not begin in one of its blocks; where it did, that queue
    serves nobody until the launch is over, and this is what runs the block.
    """
    print("\na main turn drains the main queue")
    src = read_source("core/src/bridge/objc_bridge.mm")
    fn = src[src.index("void ObjCBridge::drainMainQueueInTurn(const void* mode) {"):]
    fn = fn[:fn.index("\n}\n")]
    check("posted into the turn, on the main thread, only when the main queue is owed work",
          ("if (!pthread_main_np() || shut_down_ || died_) return;" in fn,
           "CFRunLoopPerformBlock(CFRunLoopGetMain()," in fn,
           "self_->runQueuedBlocks(true, true);" in fn),
          (True, True, True))
    check("...from all three ways the guest turns the main run loop",
          (src.count("drainMainQueueInTurn(mode ? (CFStringRef)mode : kCFRunLoopDefaultMode);"),
           src.count("drainMainQueueInTurn(kCFRunLoopDefaultMode);"),
           src.count("drainMainQueueInTurn([mode isKindOfClass:[NSString class]]")),
          (1, 1, 1))


# The code of the --mainqueue probe's blocks: see core/host/m32run/probe_mainqueue.cpp.
_MAIN_QUEUE_BLOCKS = """
    .globl _record
_record:
    ldr r1, [r0, #20]
    ldr r2, [r0, #24]
1:  ldrex r3, [r1]
    add r3, r3, #1
    strex r12, r3, [r1]
    cmp r12, #0
    bne 1b
    str r3, [r2]
    bx lr
    .globl _turns
_turns:
    push {r4, lr}
    mov r4, r0
    bl _record
    ldr r0, [r4, #0x20]
    ldr r1, [r4, #0x24]
    ldr r2, [r4, #0x28]
    mov r3, #0
    ldr r12, [r4, #0x30]
    blx r12
    add r0, r4, #0x40
    bl _record
    pop {r4, pc}
"""


@tier("mac")
def check_the_main_queue_is_served_at_the_run_loop() -> None:
    """A block given to the main queue runs when the main thread is back at its run loop.

    The bridge's pump ran it: at the guest's traps, in its waits and at the
    end of each of its callbacks, which is in the middle of whatever the main
    thread was doing. One dispatched from the launch callback ran before
    UIApplicationDidFinishLaunchingNotification and
    -applicationDidBecomeActive:, where an iPhone 5 on iOS 9 ran it after both,
    after the first layout and after the timers that were due
    (tools/devprobe's fw.launch.order). Each block has a place of its own on
    the host's main queue now, so it also keeps its order among the operations
    of +[NSOperationQueue mainQueue].

    The block itself is run from the loop and not in that place, and so is a
    send a worker has made on the main thread: one that turned the loop until
    its dialogue was answered kept the host's queue from being served for as
    long, and with it the launcher.

    m32run --mainqueue asks it of an image of two functions."""
    print("\nthe main queue is served at the run loop")
    with tempfile.TemporaryDirectory() as tmp:
        image = asm_image(Path(tmp), _MAIN_QUEUE_BLOCKS)
        r = subprocess.run([str(M32RUN), str(image), "--classes", "0", "--mainqueue"], capture_output=True,
                           text=True, timeout=300)
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
    said = dict(re.findall(r"^  (\S.*?): ((?:yes|no).*)$", out[out.index("the main queue's place in the run loop"):], re.M))
    check("not in the main thread's sleep, by the pump, or at the end of a callback",
          (said.get("run in the main thread's sleep"), said.get("run by the pump"),
           said.get("run at the end of a callback")), ("no", "no", "no, which ran: yes"))
    check("...but in the next turn of the run loop, the guest's own turns included",
          (said.get("run in a turn of the run loop"), said.get("run in a turn the guest asked for")), ("yes", "yes"))
    check("...in its order among a framework's operations there",
          said.get("a block, an operation's and another ran in the order they came"), "yes")
    check("so are a queue's that is aimed at it, a dispatch_after's and a timer's",
          (said.get("an aimed queue's, a dispatch_after's and a timer's run in a sleep"),
           said.get("...and in a turn after it")), ("no no no", "yes yes yes"))
    check("one the loop's pump has left to run sleeps as long as it asks to",
          said.get("a block that sleeps, run at the run loop, slept"), "yes")
    check("a block that turns the loop itself is ended before the next begins",
          (r.returncode, said.get("a block that turned the loop ended before the next began")), (0, "yes"))
    check("...and the host's main queue is served while it does, as while a worker's send made there does",
          (said.get("the host's main queue was served inside it"),
           said.get("served inside a worker's send that turned the loop")), ("yes", "yes"))


@tier("anywhere")
def check_a_call_chain_is_not_walked_after_the_session() -> None:
    """A refused call's frames are not walked once the session has ended.

    A guest thread back from a sleep while the next launch emptied the window
    was refused, rightly, and the line saying so walked its frames through a
    span table that still called the old pages mapped. The walk now reads with
    vm_read_overwrite (m32run --protos walks into a closed page), and is not
    taken at all once the window may be the next app's.
    """
    print("\na call chain is not walked after the session")
    turn = read_source("core/src/bridge/objc_bridge/turn.mm")
    # The walk is one function, which the chain, the dying host's line and the
    # guest's own backtrace() all read with.
    fn = turn[turn.index("static size_t walkGuestFrames("):]
    fn = fn[:fn.index("\n}\n")]
    chain = turn[turn.index("std::string ObjCBridge::guestCallChain(uint32_t fp) const {"):]
    chain = chain[:chain.index("\n}\n")]
    check("the walk reads each frame with vm_read_overwrite, not through the span table",
          ("vm_read_overwrite(mach_task_self()" in fn, "memory_.read<uint32_t>" in fn + chain,
           "memory_.isMapped(fp)" in fn + chain,
           "guestFrameReturns(fp, 0, kAnyFrame, frames, 24);" in chain),
          (True, False, False, True))
    guest = read_source("core/src/bridge/objc_bridge/call_guest.mm")
    check("...and a refused call's reason gets the frames only while the session runs",
          "if (!shut_down_) *why += guestCallChain(nested.cpu().r[7]);" in guest, True)
    threads = read_source("core/src/bridge/objc_bridge/progress_threads.mm")
    check("...and so does a guest thread's last line",
          'shut_down_ ? "" : guestCallChain(t->interpreter->cpu().r[7]).c_str());' in threads, True)


@tier("anywhere")
def check_a_guest_thread_has_a_devices_stack() -> None:
    """A guest thread's stack is the 512 KB a device gave a secondary thread.

    It was half that, with nothing under it: a thread that went deeper than a
    quarter of a megabyte wrote into whatever the malloc arena had put below.
    pthread_attr_getstacksize answers with the same number.
    """
    print("\na guest thread has a device's stack")
    hdr = read_source("core/include/ios32/objc_bridge.h")
    check("a guest thread is given 512 KB",
          "constexpr uint32_t kGuestThreadStackSize = 512u << 10;" in hdr, True)
    libc = read_source("core/src/bridge/libc_bridge/call_env_pthread_iconv_regex.mm")
    check("...and pthread_attr_getstacksize says so",
          '"_pthread_attr_getstacksize" ? kGuestThreadStackSize : 4096' in libc, True)


@tier("local")
def check_guest_thread_stacks_are_below_the_main_stack() -> None:
    """A guest thread's stack is below the main context's, later threads lower.

    That is a device's layout: the main thread's stack is the highest stack in
    the process and each thread made afterwards is given one underneath it.
    The stacks here came out of the malloc arena, which is above the main
    stack, and a guest relied on the order without knowing it: its runtime
    rewrites a Boehm collector's GC_stackbottom to the running thread's own
    stack base at every switch, and the collector scans the main thread's
    record from that thread's sp up to GC_stackbottom. On a device the pair is
    low above high and empty. With the worker's stack above the main stack it
    ran up through the main stack and into the first unmapped page; the
    collecting worker died holding the runtime's baton and the main thread
    waited on its condition for ever.

    **m32run --tstacks** keeps three threads alive, makes a fourth whose body
    is the pthread_get_stackaddr_np trap -- its exit value is what the shim
    answered on that thread -- and reads the three's registers the way a
    collector reads another thread, parked and then ended. The first thread a
    process makes stands directly under the slices, and the fourth is three
    stacks further down.
    """
    print("\nguest thread stacks are below the main stack")
    hdr = read_source("core/include/ios32/objc_bridge.h")
    env: dict[str, int] = {}

    def const(name: str) -> int:
        m = re.search(rf"constexpr uint32_t {name} =\s*([^;]+);", hdr)
        assert m, name
        # A C suffix on a literal and nothing else: a blanket strip of `u`
        # would rename every constant with one in it.
        expr = re.sub(r"\b(0x[0-9a-fA-F]+|\d+)u\b", r"\1", m.group(1))
        env[name] = eval(expr, {}, env)  # noqa: S307 -- our own header
        return env[name]

    for name in ("kGuestStackSize", "kGuestStackTop", "kGuestThreadStackSize",
                 "kGuestThreadStackSlots", "kCallStackSlice", "kCallStackDepth",
                 "kCallStackSize", "kCallStackBase", "kGuestThreadStackTop",
                 "kGuestThreadStackRegion", "kGuestThreadStackBase"):
        const(name)
    size, slots = env["kGuestThreadStackSize"], env["kGuestThreadStackSlots"]
    top, base = env["kGuestThreadStackTop"], env["kGuestThreadStackBase"]
    image = read_source("core/include/ios32/image.h")
    lib = re.search(r"constexpr uint32_t kLibraryBase = (0x[0-9a-fA-F]+)u;\s*"
                    r"constexpr uint32_t kLibrarySize = (\d+)u << (\d+);", image)
    assert lib
    lib_end = int(lib.group(1), 16) + (int(lib.group(2)) << int(lib.group(3)))
    ident = read_source("core/include/ios32/objc_bridge/identity_session.h")
    pools = [int(re.search(rf"static constexpr size_t {n} = (\d+);", ident).group(1))
             for n in ("kMaxGuestThreads", "kMaxAdoptedContexts")]

    check("the stacks' region ends where the main context's stacks begin",
          hex(top), hex(env["kCallStackBase"]))
    check("...holds a stack for every slot of the thread table",
          (slots, top - base), (sum(pools), sum(pools) * size))
    check("...and begins above the libraries",
          base >= lib_end, True)
    check("the header refuses to build any other way",
          ("static_assert(guestThreadStackBase(0) + kGuestThreadStackSize <= kCallStackBase," in hdr,
           "kGuestThreadStackBase >= kLibraryBase + kLibrarySize," in hdr),
          (True, True))

    threads = read_source("core/src/bridge/objc_bridge.mm")
    make = threads[threads.index("uint32_t ObjCBridge::createThread("):]
    make = make[:make.index("\n}\n")]
    check("a thread's stack is its slot's, so a recycled slot keeps its own",
          "t.stack_base = guestThreadStackBase(static_cast<uint32_t>(slot));" in make,
          True)
    check("...and is no longer a block of the malloc arena",
          "heap().alloc(kThreadStack)" in make, False)
    check("...with the table and the region kept the same size",
          "static_assert(kMaxGuestThreads + kMaxAdoptedContexts == kGuestThreadStackSlots,"
          in make, True)
    check("the region is mapped whole when the bridge is made",
          "memory_.mapRange(kGuestThreadStackBase, kGuestThreadStackRegion, "
          "kProtRead | kProtWrite, &err);" in threads, True)
    check("a frame address is recognised on a thread's stack too",
          ("return addr >= kGuestThreadStackBase && addr < kGuestStackTop;" in hdr,
           threads.count("onGuestStack(") >= 5,
           "a >= kGuestThreadStackBase && a < kGuestThreadStackTop" in threads),
          (True, True, True))

    if not PRIMARY_IMAGE.exists():
        check("the thread-stack probe's app is staged", False, True)
        return
    r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", "--tstacks"],
                       capture_output=True, text=True, timeout=300)
    if r.returncode != 0:
        raise SystemExit(f"m32run --tstacks failed:\n{r.stdout}\n{r.stderr}")
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout + r.stderr)

    m = re.search(r"the region is (0x\w+)\.\.(0x\w+), (\d+) stacks of (0x\w+); "
                  r"the main context's stacks are (0x\w+)\.\.(0x\w+)", out)
    check("the probe sees the layout the header gives",
          m and tuple(int(g, 0) for g in m.groups()),
          (base, top, slots, size, env["kCallStackBase"], env["kGuestStackTop"]))
    m = re.search(r"mapped from its base up to (0x\w+)", out)
    check("the stacks and the main context's are one mapped run, with no hole",
          m and int(m.group(1), 16) >= env["kGuestStackTop"], True)
    m = re.search(r"with 3 threads alive, the next thread's "
                  r"pthread_get_stackaddr_np: (0x\w+) \(finished\)", out)
    asked = int(m.group(1), 16) if m else 0
    check("the fourth thread's pthread_get_stackaddr_np is three stacks under the first's",
          hex(asked), hex(top - 3 * size))
    check("...which is below every address of the main context's stacks",
          0 < asked <= env["kCallStackBase"], True)
    m = re.search(r"a thread's pthread_get_stacksize_np: (0x\w+)", out)
    check("...and its pthread_get_stacksize_np is one stack",
          m and m.group(1), hex(size))
    parked = [int(x, 16) for x in re.findall(r"sleeper \d is parked with sp (0x\w+)", out)]
    check("three live threads stand in the three stacks under the slices, in order",
          [(top - 1 - sp) // size for sp in parked], [0, 1, 2])
    check("...each lower than the one made before it",
          parked == sorted(parked, reverse=True) and len(set(parked)) == 3, True)
    ended = [int(x, 16) for x in re.findall(r"sleeper \d ended with sp (0x\w+)", out)]
    check("an ended thread reads as empty at the top of its own stack",
          [hex(sp) for sp in ended], [hex(top - i * size) for i in range(3)])


@tier("anywhere")
def check_a_main_cond_wait_takes_a_workers_ui_send() -> None:
    """The main context's wait on a condition runs the UI sends workers post.

    A worker's UI send is remade on the main thread, posted to the main queue
    and listed for the main context's waits. The wait on a guest condition was
    not one of the waits that looked at the list, so a worker that sent a UI
    message while the main context waited for that worker's signal sat out the
    whole give-up -- ten seconds a send -- and then made the send on its own
    thread, where UIKit promises nothing.
    """
    print("\na main cond wait takes a worker's UI send")
    src = read_source("core/src/bridge/objc_bridge.mm")
    at = src.index("const double give_up = began + kMainCondWaitSeconds;")
    loop = src[at:]
    loop = loop[:loop.index("regainGuestTurn(lent);")]
    check("the wait's loop runs the pending hops, on the main context only",
          "if (!current_thread_ && !shut_down_) runPendingMainHops();" in loop, True)
    check("...before it pumps, and before the turn is lent",
          loop.index("runPendingMainHops();") < loop.index("pumpThreads(false);")
          < loop.index("const LentTurn lent = lendGuestTurn();"), True)
    # That the sleeping wait takes them under the same guard is
    # check_a_category_on_a_framework_class_is_put_back's.


@tier("anywhere")
def check_a_thread_wait_does_not_sleep_through_a_signal_before_it() -> None:
    """A guest thread's condition wait sees a signal sent while it waited to enter.

    The wait is registered at the generation the cond has when the bridge
    gets round to it, and a guest thread's park has no spurious wakeups. A
    trap that waited milliseconds for the bridge while another context
    broadcast its cond slept through that broadcast for good: a runtime that
    passes a baton by setting a word and broadcasting the next thread's cond,
    and checks the word with no lock held, ended with every context waiting.
    The count is taken as the trap arrives, before the bridge's section, and
    a wait that would begin after a signal since then returns as a spurious
    wakeup with its mutex never let go of.
    """
    print("\na thread wait does not sleep through a signal before it")
    src = read_source("core/src/bridge/objc_bridge.mm")
    head = src[src.index("BridgeResult ObjCBridge::dispatchBody(Interpreter& interpreter, uint32_t import_index"):]
    head = head[:head.index("const Sym sym(loader_.imports()[import_index].symbol);")]
    check("the count is taken as the trap arrives, before the section",
          head.index("arriving->trap_signals = libc_.condSignals();")
          < head.index("BridgeSection section(*this);"), True)
    arm = src[src.index("if (t.wait_cond != cond && libc_.condSignals() != t.trap_signals) {"):]
    arm = arm[:arm.index("return r;")]
    check("...and a wait that would begin after a signal since returns at once, as spurious",
          ("returnToGuest(interpreter, 0);" in arm, "++spurious_wakes_;" in arm,
           "wait_mutex" not in arm), (True, True, True))
    reg = src[src.index("if (t.wait_cond != cond && libc_.condSignals() != t.trap_signals) {"):]
    check("...before the wait is registered or its mutex released",
          reg.index("return r;") < reg.index("t.wait_gen = libc_.condGeneration(cond);"), True)
    # And a stop asked for the main context while it waits on a condition:
    # it parks there, as at a trap, or a collector on a worker withdraws the
    # stop and asks again for ever.
    at = src.index("const double give_up = began + kMainCondWaitSeconds;")
    loop = src[at:]
    loop = loop[:loop.index("regainGuestTurn(lent);")]
    check("a main cond wait parks for a stop asked of it, with the turn lent",
          ("main_suspends_.load(std::memory_order_acquire) > 0" in loop,
           "parkMainContext(interpreter);" in loop,
           loop.index("const LentTurn parked = lendGuestTurn();")
           < loop.index("parkMainContext(interpreter);")
           < loop.index("regainGuestTurn(parked);")),
          (True, True, True))


@tier("local")
def check_a_real_time_thread_has_the_core_to_itself() -> None:
    """A context stands aside for a real-time thread above it, as one core made it.

    Until the iPad 2 every device had one core, and on one core a thread the
    guest made SCHED_FIFO above the thread that wakes it ran the moment it was
    runnable and until it blocked. A guest could be written on that. One
    game's thread class sleeps with `lock; pthread_cond_wait; unlock` and no
    predicate and wakes with a bare pthread_cond_signal; its workers are
    SCHED_FIFO at 47 over a main thread at 31, so every signal landed on a
    worker already asleep. Here the threads run side by side: the main thread
    signalled a file loader still on its way to its wait, the signal was lost,
    and the loader slept for good with a request queued.

    Keeping such a signal for the next wait on its condition was tried and is
    wrong: the same game starts a thread paused, clears the flag and signals,
    and the thread -- here not yet at its predicated wait -- skipped that wait
    and took the kept signal at the next one, a wait for permission to start
    that it had no reason to skip.

    So the scheduling is kept, and a context below a real-time thread waits
    at the three points that code leans on: until a thread it raised or made
    above itself first reaches a wait; before a signal, for a thread that last
    slept on that same condition and is running -- on its way back to it; and
    after a signal, until a thread it woke is in a wait again. Nowhere else:
    hundreds of guests give a mixer a real-time priority and run beside it, so
    an unlock is no such point, and a running thread that last slept on some
    other condition is not waited for. Bounded by a cap, with a thread that
    runs the cap out three times running not waited for again; and only for a
    guest linked before iPhone OS 4.3.

    **m32run --rtsched** holds each thread it makes short of its first
    instruction until the bridge stands aside for it or the probe lets it go
    (ObjCBridge::holdThreadStartsForProbe): the gap one core left between a
    thread being made and its being run, which a host thread of its own
    otherwise passes in microseconds. Until 2026-12 the cooperative scheduler
    was what held it there, a thread running only when pumped; that scheduler
    is gone, and the hold asks the same questions of the threads there are.
    """
    print("\na real-time thread has the core to itself")
    if not PRIMARY_IMAGE.exists():
        check("the real-time probe's app is staged", False, True)
        return

    def run(handoff: bool = True) -> dict[str, str]:
        env = dict(os.environ)
        env.pop("IOS32_RT_HANDOFF", None)
        if not handoff:
            env["IOS32_RT_HANDOFF"] = "0"
        r = subprocess.run(
            [str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", "--rtsched"],
            capture_output=True, text=True, env=env, timeout=120,
        )
        if r.returncode != 0:
            raise SystemExit(f"m32run --rtsched failed:\n{r.stdout}\n{r.stderr}")
        out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
        out = out[out.find("real-time priority on one core"):]
        return dict(re.findall(r"^  (\S.{0,26}?)\s\s+(\S.*)$", out, re.M))

    def counted(handoffs: int, waits: int, expiries: int) -> str:
        return f"{handoffs} hand-overs, {waits} waits, {expiries} out of time"

    held, lost = run(), run(handoff=False)
    check("the probe is asked with and without the hand-over",
          (held.get("hand-overs are"), lost.get("hand-overs are")), ("yes", "no"))
    # (a) pthread_setschedparam(T, SCHED_FIFO, 47) from the main context.
    check("a thread raised above its maker is at its wait when the call returns",
          (held.get("a: raised, at its wait"), held.get("a: counted")),
          ("yes", counted(0, 1, 0)))
    check("...and with IOS32_RT_HANDOFF=0 it has not run at all",
          (lost.get("a: raised, at its wait"), lost.get("a: counted")),
          ("no", counted(0, 0, 0)))
    # (b) pthread_cond_signal from the main context.
    check("a signal to it returns with the thread run to its end",
          (held.get("b: signalled, on return"), held.get("b: counted")),
          ("woke, returning 0", counted(1, 0, 0)))
    check("...where without the hand-over the signal found nobody",
          lost.get("b: signalled, on return"), "asleep")
    # (c) the misfire: nothing is kept for a waiter that comes later.
    check("an ordinary thread is owed nothing for a signal sent before it waited",
          (held.get("c: signal, then the thread"), held.get("c: signal on its way"),
           held.get("c: counted")),
          ("asleep", "asleep", counted(0, 0, 0)))
    # (d) the loader: a worker that has slept on its condition, is running,
    # and goes back to its wait as the main context signals.
    check("a real-time thread on its way back to its wait is waited for, then signalled",
          (held.get("d: on its way, counted"), held.get("d: on its way, the signal")),
          (counted(1, 1, 0), "delivered"))
    check("...and without the hand-over that signal is lost, as it was",
          (lost.get("d: on its way, counted"), lost.get("d: on its way, the signal")),
          (counted(0, 0, 0), "lost"))
    # (h) the same thread, running, and a signal to some other condition.
    check("...but not for a signal to a condition it did not last sleep on",
          held.get("h: another cond, counted"), counted(0, 0, 0))
    # (g) a mutex.
    check("an unlock waits for nobody, a real-time thread on the mutex or not",
          (held.get("g: unlock, counted"), held.get("g: unlocked, on return"),
           held.get("g: unlocked, later")),
          (counted(0, 0, 0), "asleep", "woke, returning 0"))
    # (e) the link date.
    check("an image linked at 4.3 or later gets none of it",
          (held.get("e: 4.3, at its wait"), held.get("e: 4.3, on return"),
           held.get("e: 4.3, counted")),
          ("no", "asleep", counted(0, 0, 0)))
    # (f) the spinner.
    check("a real-time thread that never stops costs the cap three times",
          (held.get("f: spinner, three raises"), held.get("f: each cost the cap")),
          (counted(0, 3, 3), "yes"))
    check("...and is not waited for after that",
          (held.get("f: not waited for now"), held.get("f: the fourth")),
          ("yes", counted(0, 0, 0)))
    check("...nor by a signal to a condition it never slept on",
          held.get("f: a signal beside it"), counted(0, 0, 0))
    check("...nor ever, without the hand-over",
          (lost.get("f: spinner, three raises"), lost.get("f: not waited for now")),
          (counted(0, 0, 0), "no"))
    check("nothing above was asleep for any other reason",
          (held.get("left asleep at the end"), lost.get("left asleep at the end")),
          ("0", "0"))
    # The hold is the probe's: nothing the app runs turns it on.
    holders = sorted(
        str(p.relative_to(ROOT)) for d in ("core/src", "core/host/guest_runtime", "ios32")
        for p in (ROOT / d).rglob("*")
        if p.suffix in (".mm", ".cpp", ".h", ".swift", ".m")
        and "holdThreadStartsForProbe(true)" in p.read_text(errors="replace"))
    check("...and nothing but the probe holds a thread short of its start", holders, [])

    src = read_source("core/src/bridge/objc_bridge.mm")
    libc = read_source("core/src/bridge/libc_bridge.mm")
    shim = libc[libc.index('if (sym == "_pthread_cond_signal" || sym == "_pthread_cond_broadcast") {'):]
    shim = shim[:shim.index("ret32(cpu, 0);")]
    check("a signal waits for a thread on its way back before it moves the count",
          (shim.index("if (real_time) objc.rtSettleCond(interpreter, cv);") < shim.index("++cond_gen_[cv];")
           < shim.index("if (real_time) objc.rtHandOffCond(interpreter, cv);"),
           "const bool real_time = objc.rtActive();" in shim),
          (True, True))
    fast = src[src.index("bool ObjCBridge::fastGuestMutex(Interpreter& interpreter, uint32_t import_index,"):]
    fast = fast[:fast.index("bool ObjCBridge::dispatchUnlocked(")]
    mutexes = src[src.index("bool ObjCBridge::dispatchGuestMutex(Interpreter& interpreter, const Sym& sym,"):]
    mutexes = mutexes[:mutexes.index("// ---- (3a) the main context, against a holder that has a host thread")]
    check("an unlock is not a hand-over point, on the fast path or the slow one",
          ("rtActive" in fast, "rt_threads_" in fast, "rtWait(" in mutexes,
           "rtActive" in mutexes),
          (False, False, False, False))
    settle = src[src.index("void ObjCBridge::rtSettleCond(Interpreter& interpreter, uint32_t cond) {"):]
    settle = settle[:settle.index("void ObjCBridge::rtHandOffCond(")]
    check("only a thread that last slept on the condition is on its way to it",
          ("if (t.last_cond != cond) continue;" in settle,
           "t.last_cond = cond;" in src),
          (True, True))
    raised = src[src.index("bool ObjCBridge::setThreadSched(Interpreter& interpreter, uint32_t thread,"):]
    raised = raised[:raised.index("void ObjCBridge::rtSettleCond(")]
    check("a raise waits for the thread raised and no other",
          "rtWait(interpreter, {{t, false, 0}});" in raised, True)
    wait = src[src.index("void ObjCBridge::rtWait(Interpreter& interpreter, const std::vector<RtTarget>& watched) {"):]
    wait = wait[:wait.index("bool ObjCBridge::threadWaitingOn(")]
    check("the wait has a cap, serves the main thread's hops, and lends the turn",
          ("const double give_up = CFAbsoluteTimeGetCurrent() + kRtHandoffCap;" in wait,
           "if (!shut_down_) runPendingMainHops();" in wait,
           wait.index("const LentTurn lent = lendGuestTurn();")
           < wait.index("rt_cv_.wait_for(") < wait.index("regainGuestTurn(lent);")),
          (True, True, True))
    check("...and is not made from a callback's lent thread",
          "if (self && self->adopted && !self->thread_body) return;" in wait, True)
    check("the hand-over is the link date's, unless IOS32_RT_HANDOFF says otherwise",
          ("if (rt_env_ >= 0) return rt_env_ != 0;" in src,
           "return guestSingleCoreEra();" in src,
           "setGuestSingleCoreEra(guestLinkedBefore(app.directory, 4.3));"
           in read_source("core/host/guest_runtime.mm")),
          (True, True, True))


def _probe_lines(flag: str, title: str, env_changes: dict[str, str],
                 widest: int = 27) -> dict[str, str]:
    """The `  label  value` lines one m32run probe prints under its title."""
    env = dict(os.environ)
    for name in ("IOS32_OWN_THREAD_MAIN", "IOS32_MUTEX_WAIT_HOPS", "IOS32_MAIN_SLEEP_HOPS",
                 "IOS32_THREAD_SHELL", "IOS32_PUMP_HERE",
                 "IOS32_GEN_SECTION", "IOS32_ALIAS_BLOCKS", "IOS32_MAIN_SLEEPS",
                 "IOS32_ONCE_PERFORM_WAITS", "IOS32_NOTRAPOFFER"):
        env.pop(name, None)
    env.update(env_changes)
    r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", flag],
                       capture_output=True, text=True, env=env, timeout=120)
    if r.returncode != 0:
        raise SystemExit(f"m32run {flag} failed:\n{r.stdout}\n{r.stderr}")
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
    out = out[out.find(title):]
    return dict(re.findall(rf"^  (\S.{{0,{widest - 1}}}?)\s\s+(\S.*)$", out, re.M))


@tier("local")
def check_a_main_of_the_guests_own_thread_class_is_a_body() -> None:
    """The -main of a guest NSThread or NSOperation subclass is not declined.

    A thread's body was known by the selector a send names, as
    -detachNewThreadSelector: names one. A guest class that descends from
    NSThread and overrides -main names nothing -- it sends -start and
    Foundation sends -main on the new thread -- and neither does one that
    descends from NSOperation and is handed to a queue. Each waited a
    callback's two seconds for the turn and was declined: an engine whose
    launch spins inside a guest mutex until its thread is up lends the turn
    from there only to a waiter with a context of its own, and was ended by
    the step limit; an operation of the guest's never ran, and the -isFinished its
    queue then read was declined as well, which reads as NO.

    Such a -main is a body as it arrives, by the receiver's class and the
    thread it arrives on, and the state a queue reads of an operation waits
    for the guest as a delivery made once does. **m32run --ownmain** holds the
    turn past a callback's wait and then a guest mutex past a callback's wait
    for one; IOS32_OWN_THREAD_MAIN=0 is the arm that is declined.
    """
    print("\na -main of the guest's own thread class is a body")
    src = read_source("core/src/bridge/objc_bridge.mm")
    kind = src[src.index("OwnThreadCall ownThreadCall(const std::string& sel, id self_obj) {"):]
    kind = kind[:kind.index("\n}\n")]
    check("the receiver is asked by its class chain and its thread, never messaged",
          ("classDescendsFrom(cls, operation_class)" in kind,
           "classDescendsFrom(cls, thread_class)" in kind,
           "self_obj == (id)[NSThread currentThread]" in kind,
           "isKindOfClass" in kind, "respondsToSelector" in kind),
          (True, True, True, False, False))
    check("...an operation's state is a callback that waits, and not a body",
          "kind = state ? OwnThreadCall::kState : OwnThreadCall::kBody;" in kind, True)
    call = src[src.index("const bool patient = !answering_own_call && declineIsFatal(t->selector);"):]
    call = call[:call.index("if (!turn.held() && !answering_own_call) {")]
    check("only a method's, off the main thread and off the guest's own",
          "!answering_own_call && !t->block && !t->function && !t->imp_block &&\n"
          "                !pthread_main_np() && !b->haveGuestContext()" in call, True)
    check("...it takes its context before the turn, and only a body is marked",
          (call.index("ownThreadCall(t->selector, self_obj)")
           < call.index("early.on = b->adoptCallbackContext(body);")
           < call.index("GuestTurn turn(*b,"),
           "if (early.on && body) b->markThreadBody();" in call),
          (True, True))
    if not PRIMARY_IMAGE.exists():
        check("the probe's app is staged", False, True)
        return
    title = "a -main on a thread made for it"
    on = _probe_lines("--ownmain", title, {})
    off = _probe_lines("--ownmain", title, {"IOS32_OWN_THREAD_MAIN": "0"})
    check("the two arms are the two asked",
          (on.get("such a -main is a body"), off.get("such a -main is a body")),
          ("yes", "no"))
    check("an NSThread subclass's -main runs on -start, as a context of its own",
          (on.get("thread: ended"), on.get("thread: -main ran")),
          ("yes", "yes, as a context of its own"))
    check("...and waits for a guest mutex as a thread does, not as a callback",
          on.get("thread: its mutex"), "after the unlock")
    check("an NSOperation subclass's -main is run by a queue the same way",
          (on.get("operation: left the queue"), on.get("operation: -main ran"),
           on.get("operation: its mutex")),
          ("yes", "yes, as a context of its own", "after the unlock"))
    check("the guest's -isFinished is answered off its thread as the guest answers it",
          (on.get("isFinished, by the guest"), on.get("isFinished, off its thread")),
          ("YES", "YES"))
    check("...and nothing was declined", on.get("declined"), "0")
    check("with IOS32_OWN_THREAD_MAIN=0 neither -main runs, and both threads end",
          (off.get("thread: ended"), off.get("thread: -main ran"),
           off.get("operation: left the queue"), off.get("operation: -main ran")),
          ("yes", "no", "yes", "no"))
    check("...-isFinished reads NO, and all three were declined",
          (off.get("isFinished, by the guest"), off.get("isFinished, off its thread"),
           off.get("declined")),
          ("YES", "NO", "3"))


# A thread that makes one call: the first five words of its record are the arguments, the sixth is what to call, the
# seventh tells it to, and it says in the eighth that it has begun. It does not end: what it started is asked about.
_THREAD_THAT_STARTS_ANOTHER = """
    .globl _maker
_maker:
    push {r4, r5, r6, lr}
    sub sp, sp, #8
    mov r4, r0
    mov r0, #1
    str r0, [r4, #28]
1:  ldr r0, [r4, #24]
    cmp r0, #0
    beq 1b
    ldr r0, [r4, #16]
    str r0, [sp]
    ldr r5, [r4, #20]
    ldm r4, {r0, r1, r2, r3}
    blx r5
2:  ldr r0, [r4, #32]
    cmp r0, #0
    beq 2b
    add sp, sp, #8
    pop {r4, r5, r6, pc}
"""


@tier("mac")
def check_a_new_thread_begins_behind_the_main_one() -> None:
    """A thread an old guest starts beside a main thread at work begins when that one stops.

    Measured on an iPhone 5 with one core left to the two (tools/devprobe, fw_thread_start): the main thread's
    priority is 47 and a new NSThread's 31, and the thread ran 43 to 365 ms on, or as the main thread slept. A
    game started the thread it draws from in -applicationDidBecomeActive: and drew from its view's first
    -layoutSubviews as well. Side by side, both took the first step of its loading, which then never ended.

    A thread of pthread_create's waits too, which that phone's did not: another game makes its own in
    -applicationDidFinishLaunching: and sets the same things up in -applicationDidBecomeActive:, and each read what the
    other had not made yet.

    One that another thread of the guest's starts waits for nothing. On that phone it ran before its maker had gone on
    (fw_thread_pair). A game's drawing thread starts one for the network where none has said that it runs: held for the
    main thread, it had not a frame later, the game started a second, and one of the two died of what both wrote.
    """
    print("\na new thread begins behind the main one")
    with tempfile.TemporaryDirectory() as tmp:
        image = asm_image(Path(tmp), _THREAD_THAT_STARTS_ANOTHER)
        said = {
            arm: _image_probe_lines(image, "--startsbehind", "a thread started by a main thread at work", **env)
            for arm, env in (("asked", {}), ("off", {"IOS32_STARTS_BEHIND_MAIN": "0"}))
        }
    on = said["asked"]
    check("it begins as the main thread waits, or its run loop goes to sleep",
          (on.get("a sleep of the guest's"), on.get("the run loop sleeps")),
          ("as the main thread stopped", "as the main thread stopped"))
    check("...at once beside a run loop asleep", on.get("the run loop asleep"), "at once")
    check("...and in the end beside a main thread that never stops, the next ones at once",
          (on.get("beside work"), on.get("another beside the same work"), on.get("another right after a rest")),
          ("a quarter of a second on", "at once", "at once"))
    check("one of the main thread's priority or more waits for nothing, nor does a later guest's",
          (on.get("a higher priority"), on.get("linked for two cores")), ("at once", "at once"))
    check("a thread of pthread_create's begins behind it as well",
          [on.get("pthread_create" + how) for how in ("", ", a sleep", " for two cores")],
          ["a quarter of a second on", "as the main thread stopped", "at once"])
    check("...or as it is given the main thread's priority", on.get("pthread_create, raised"),
          "as the main thread stopped")
    check("...and what a queue runs does not wait", on.get("a function for a queue"), "at once")
    check("nor does a thread that another thread of the guest's starts, whichever way",
          [on.get(f"a thread's {how}") for how in ("pthread_create", "-start", "detach", "background perform", "operation",
                                                   "list of operations")], ["at once"] * 6)
    check("...where the main thread's own does, for an object a thread has started something of before",
          on.get("its own background perform"), "a quarter of a second on")
    check("...and an operation made of a target and a selector is known by its target", on.get("...made of a target"),
          "at once")
    check("IOS32_STARTS_BEHIND_MAIN=0 starts each at once", set(said["off"].values()), {"at once"})
    turn = read_source("core/src/bridge/objc_bridge/turn.mm")
    offer = turn[turn.index("bool ObjCBridge::offerGuestTurn(bool pump) {"):]
    check("the offer at the end of a slice is no wait of the main thread's",
          ("handOverGuestTurn()" in offer[:offer.index("\n}\n")], offer.count("handOverGuestTurn(false)") > 0), (False, True))
    life = read_source("core/src/bridge/objc_bridge/lifecycle_native_classes.mm")
    check("...and its run loop sleeps after everything it does before that",
          "kCFRunLoopBeforeWaiting | kCFRunLoopAfterWaiting, true, LONG_MAX," in life, True)


@tier("local")
def check_a_perform_the_guest_asked_for_once_waits() -> None:
    """A perform the guest queued for the main thread is not dropped after two seconds.

    -performSelector:withObject:afterDelay: and -performSelectorOnMainThread:
    queue one delivery, and the run loop makes it through the method's
    trampoline: a callback like any other, which waited two seconds for the
    turn and was declined, and after it every other was refused at once for as
    long as the same holder went on. A launch that asks for the rest of its
    initialisation that way while a worker has the guest never finished. The selectors such a send names wait as a delivery made once
    does, on the main thread. **m32run --onceperform** holds the turn on
    another thread for longer than a callback waits, with a perform nobody of
    the guest's asked for due ahead of the guest's own, and
    IOS32_ONCE_PERFORM_WAITS=0 is the arm that has to lose.
    """
    print("\na perform the guest asked for once waits for the guest")
    src = read_source("core/src/bridge/objc_bridge.mm")
    fatal = src[src.index("bool declineIsFatal(const std::string& sel)"):]
    fatal = fatal[:fatal.index("\n}\n")]
    check("a perform the guest queued is a delivery made once",
          "if (oncePerformWaits(sel)) return true;" in fatal, True)
    waits = src[src.index("bool oncePerformWaits(const std::string& sel) {"):]
    waits = waits[:waits.index("\n}\n")]
    check("...on the main thread, and until one has waited its minute and lost",
          ("pthread_main_np()" in waits, "!g_once_perform_lost.load(" in waits), (True, True))
    tramp = src[src.index("const bool patient = !answering_own_call && declineIsFatal(t->selector);"):]
    check("...which the decline says, and the main thread's next entry takes back",
          ("if (patient) notePatientDecline(t->selector);" in tramp,
           "if (turn.held()) noteMainHasTheTurn();" in tramp), (True, True))
    # Named where the delayed send is noted for the teardown: its delay is a
    # double, so it never reaches the arm that names a thread's body.
    named = src[src.index("// And the selector it names, with the one a perform onto the main thread"):]
    named = named[:named.index("// Whether this send would have been NSInvocation's and goes on below")]
    check("named by both sends, before the two paths part",
          ('"performSelector:withObject:afterDelay:", 38' in named,
           '"performSelectorOnMainThread:withObject:waitUntilDone:", 53' in named,
           "noteOncePerform(sel_getName((SEL)later.sel));" in named), (True, True, True))

    title = "a perform the guest asked for once"
    on = _probe_lines("--onceperform", title, {}, widest=35)
    off = _probe_lines("--onceperform", title, {"IOS32_ONCE_PERFORM_WAITS": "0"}, widest=35)
    check("the two arms are the two asked",
          (on.get("such a perform waits"), off.get("such a perform waits")), ("yes", "no"))
    check("a callback nobody asked for is declined after its two seconds, as it was",
          (on.get("a callback nobody asked for ran"), off.get("a callback nobody asked for ran")),
          ("no", "no"))
    check("the guest's perform behind it waits for the holder and runs",
          (on.get("the perform behind it ran"), on.get("declined on the main thread")),
          ("yes", "1"))
    check("...where it was refused at once",
          (off.get("the perform behind it ran"), off.get("declined on the main thread")),
          ("no", "2"))
    check("the same selector on another thread is a callback still",
          (on.get("the same selector off the main ran"), on.get("declined off the main thread"),
           off.get("declined off the main thread")),
          ("no", "1", "1"))
    check("a perform onto the main thread waits the same way",
          (on.get("a perform onto the main thread ran"),
           on.get("declined on the main thread then")), ("yes", "0"))
    check("...where it was declined",
          (off.get("a perform onto the main thread ran"),
           off.get("declined on the main thread then")), ("no", "1"))


@tier("local")
def check_a_main_wait_takes_a_workers_ui_send() -> None:
    """The main context's mutex wait and its sleeps run the UI sends workers post.

    A UI send from a guest thread is remade on the main thread and waited for;
    after ten seconds it is made on the thread that sent it, where UIKit
    promises nothing. Two of the main context's waits did not look at the
    list. Its wait for a guest mutex a hosted thread holds looked at the mutex
    once a second: a guest whose game thread sends to UIKit with a mutex
    held, and whose main thread asks for that mutex, waited out the ten
    seconds on every such send -- and died, or drew its menu in pieces. And
    +[NSThread sleepForTimeInterval:] is Foundation's sleep: a launch that
    polls in one while a thread of its own sends to UIKit did the same.

    The mutex wait is made in hundredths of a second with the hops run
    between them, the turn still lent, and no hop run while a stop asked of
    the main context stands. A sleep the main context sends is slept by the
    bridge in the same passes. **m32run --mainhops** makes the send from a
    thread that holds the mutex the main context is waiting for;
    IOS32_MUTEX_WAIT_HOPS=0 and IOS32_MAIN_SLEEP_HOPS=0 are the arms that wait.
    """
    print("\na main wait takes a worker's UI send")
    src = read_source("core/src/bridge/objc_bridge.mm")
    arm = src[src.index("// ---- (3a) the main context, against a holder that has a host thread"):]
    arm = arm[:arm.index("// ---- (3) the main context, against any other holder\n")]
    check("the mutex wait is in slices, with the report still once a second",
          ("lk, std::chrono::duration<double>(kMutexHopSlice), [&] {" in arm,
           "if (CFAbsoluteTimeGetCurrent() - began < round * kMutexStallWarn) continue;" in arm,
           "constexpr double kMutexHopSlice = 0.01;"
           in read_source("core/include/ios32/objc_bridge.h")),
          (True, True, True))
    wait = arm[arm.index("const LentTurn lent = lendGuestTurn();"):]
    check("...the hops are run between them with the turn still lent",
          wait.index("mutex_free_.wait_for(") < wait.index("runPendingMainHops();")
          < wait.index("regainGuestTurn(lent);"), True)
    hops = arm[arm.index("if (!got && serves_hops && !shut_down_ &&"):]
    hops = hops[:hops.index("runPendingMainHops();")]
    check("...and not once the mutex is had, nor at a teardown",
          "!stop_threads_.load(std::memory_order_relaxed) && mainHopsPending()) {" in hops,
          True)
    check("...nor while main is published as standing still, which is put back after",
          (wait.index("if (published) holdMainStill(interpreter, false);")
           < wait.index("runPendingMainHops();")
           < wait.index("if (published) holdMainStill(interpreter, true);")
           < wait.index("main_waits_for_.store(addr, std::memory_order_seq_cst);")
           < wait.index("regainGuestTurn(lent);")), True)
    check("...and the two ends the wait had are asked every slice, before the clock",
          arm.index("if (!mutexHeldByHostedThread(addr)) break;")
          < arm.index("if (goodbyeOverran()) break;")
          < arm.index("< round * kMutexStallWarn) continue;"), True)
    nap = src[src.index("bool ObjCBridge::sleepOnMainServingHops(void* receiver_ptr, const char* sel,"):]
    nap = nap[:nap.index("\n}\n")]
    check("a sleep is the bridge's only for the main context, and only NSThread's",
          ("if (current_thread_ || !pthread_main_np()) return false;" in nap,
           "if ((__bridge id)receiver_ptr != (id)[NSThread class]) return false;" in nap),
          (True, True))
    check("...slept in passes, the hops first, and ended by the session or a goodbye",
          (nap.index("if (!shut_down_) runPendingMainHops();")
           < nap.index("if (left <= 0 || shut_down_ || goodbyeOverran()) break;")
           < nap.index("usleep("),
           "const NSTimeInterval pass = 0.01;" in nap),
          (True, True))
    check("both paths a send takes ask it: an interval is a double, a date is not",
          ("!sleepOnMainServingHops((__bridge void*)receiver, sel_getName(sel),\n"
           "                                                 &nap, nullptr)" in src,
           "!sleepOnMainServingHops(\n"
           "                     (__bridge void*)receiver, sel_name, nullptr," in src),
          (True, True))
    if not PRIMARY_IMAGE.exists():
        check("the probe's app is staged", False, True)
        return
    title = "UI sends while the main context waits"
    # The arm that waits lasts the whole of the give-up, so it is started
    # first and read last.
    env = dict(os.environ)
    env.update({"IOS32_MUTEX_WAIT_HOPS": "0", "IOS32_MAIN_SLEEP_HOPS": "0"})
    waiting = subprocess.Popen([str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", "--mainhops"],
                               stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
                               env=env)
    try:
        on = _probe_lines("--mainhops", title, {})
        out, err = waiting.communicate(timeout=120)
    finally:
        if waiting.poll() is None:
            waiting.kill()
    if waiting.returncode != 0:
        raise SystemExit(f"m32run --mainhops failed:\n{out}\n{err}")
    out = re.sub(r"\033\[[0-9;]*m", "", out)
    off = dict(re.findall(r"^  (\S.{0,26}?)\s\s+(\S.*)$", out[out.find(title):], re.M))
    check("the two arms are the two asked",
          (on.get("a mutex wait runs them"), on.get("a sleep runs them"),
           off.get("a mutex wait runs them"), off.get("a sleep runs them")),
          ("yes", "yes", "no", "no"))
    check("a send from the thread whose mutex main waits for is made by main, at once",
          (on.get("a: the send, mutex held"), on.get("a: main got the mutex")),
          ("by the main context, inside a second", "inside a second"))
    check("...where without it the send waits out the give-up and is made off main",
          (off.get("a: the send, mutex held"), off.get("a: main got the mutex")),
          ("on the worker's thread, after seconds", "after seconds"))
    check("a send made while main sleeps for an interval is made inside the sleep",
          (on.get("b: the send, in a sleep"), on.get("b: the sleep lasted"),
           on.get("b: and the send was made")),
          ("made by the time it ended", "its interval",
           "by the main context, inside a second"))
    check("...and while it sleeps until a date",
          (on.get("c: the send, until a date"), on.get("c: the sleep lasted")),
          ("made by the time it ended", "its interval"))
    check("...where Foundation's sleep leaves it waiting, either way",
          (off.get("b: the send, in a sleep"), off.get("b: the sleep lasted"),
           off.get("c: the send, until a date")),
          ("still waiting", "its interval", "still waiting"))
    check("a libc sleep on the main context pumps, and took the send before and after",
          (on.get("d: the send, usleep polled"), off.get("d: the send, usleep polled")),
          ("made while it polled", "made while it polled"))


@tier("local")
def check_a_main_sleep_is_waited_out() -> None:
    """A libc sleep on the main context lasts as long as it asked, and serves.

    usleep, nanosleep, sleep and mach_wait_until came back at once on the main
    context, and pumped. That was the only possible answer while guest threads
    were interpreters the main context advanced from its own pump: a main
    context asleep was every thread asleep. With a host thread to each of them
    it made a wait into a spin. An engine's main thread can wait for its
    loader with a millisecond's sleep in a loop, for the minutes the loader
    spends decoding a level; here that loop went round a quarter of a
    million times a second, each turn a trap and a mutex pair, on a core the
    loader could have had.

    A sleep of a millisecond or more is waited out now, under host threads: a
    millisecond at a time with the turn and the bridge lent, the pump turned
    between passes as often as the spin turned it, a collector's stop
    honoured, and over at once when a worker posts the main thread a UI send
    or the main queue a block -- which is run, and the sleep comes back
    short. Under a millisecond is still a yield, because a spinlock's backoff
    is a microsecond and means "now". **m32run --mainsleep** drives it;
    IOS32_MAIN_SLEEPS=0 is the sleep that comes back at once.
    """
    print("\na main context's sleep is waited out")
    src = read_source("core/src/bridge/objc_bridge.mm")
    head = src[src.index("    // ---- sleeping, on the main context\n"):]
    head = head[:head.index("waitOutMainSleep(interpreter, want);") + 40]
    check("only the main context's, outside the pump, a millisecond up",
          ("if (!current_thread_ && sleep_call && !pumping_ && !shut_down_ &&\n"
           "        pthread_main_np() && mainSleeps()) {" in head,
           "if (want >= 0.001) waitOutMainSleep(interpreter, want);" in head), (True, True))
    wait = src[src.index("void ObjCBridge::waitOutMainSleep(Interpreter& interpreter, double seconds) {"):]
    wait = wait[:wait.index("\n}\n")]
    check("it pumps first, as the sleep that came back at once did",
          wait.index("pumpDuringGuestWait();") < wait.index("while (!shut_down_"), True)
    loop = wait[wait.index("while (!shut_down_ && !died_ && !goodbyeOverran()) {"):]
    check("...then waits a millisecond at a time with the turn and the bridge lent",
          (loop.index("const LentTurn lent = lendGuestTurn();")
           < loop.index("main_sleep_cv_.wait_for(")
           < loop.index("regainGuestTurn(lent);")
           < loop.index("pumpDuringGuestWait();"),
           "std::chrono::duration<double>(left < 0.001 ? left : 0.001)" in loop), (True, True))
    check("...parks for a collector that asked the world to stop",
          loop.index("parkMainContext(interpreter);") < loop.index("main_sleep_cv_.wait_for("), True)
    check("...and is ended by a hop listed or a block queued for the main context, but by none of the main queue's",
          ("return main_sleep_wakes_.load(std::memory_order_seq_cst) != wakes;" in loop,
           "main_hops_.push_back({hop, (void*)[work copy]});\n    }\n"
           "    // A main context asleep in a libc sleep runs it now rather than at the\n"
           "    // end of its pass. See waitOutMainSleep.\n    wakeMainSleep();" in src,
           "if (queue == main_queue_ || targetsMainQueue(queue)) askMainQueue();\n    else wakeMainSleep();" in src),
          (True, True, True))
    check("the switch is in docs/debugging.md",
          "`IOS32_MAIN_SLEEPS=0`" in read_source("docs/debugging.md"), True)
    if not PRIMARY_IMAGE.exists():
        check("the probe's app is staged", False, True)
        return
    title = "the main context's sleeps"
    on = _probe_lines("--mainsleep", title, {}, widest=37)
    off = _probe_lines("--mainsleep", title, {"IOS32_MAIN_SLEEPS": "0"}, widest=37)
    word = lambda d, k: d.get(k, "").split(" (")[0]
    check("the two arms are the two asked",
          (on.get("a sleep is waited out"), off.get("a sleep is waited out")),
          ("yes", "no"))
    print(f"       200 x 1 ms: {on.get('a: 200 sleeps of 1 ms took')}; sends: "
          f"{on.get('a: sends made meanwhile')}, slowest {on.get('a: the slowest of them waited')}")
    check("two hundred sleeps of a millisecond take their time",
          word(on, "a: 200 sleeps of 1 ms took"), "their time")
    m = re.match(r"(\d+), (\d+) by the main context", on.get("a: sends made meanwhile", ""))
    # One every ten milliseconds for at least a hundred and fifty: a loaded
    # host stretches the sleeps and so makes more of them, not fewer.
    check("...and a worker's sends in that time are made by the main context, promptly",
          (bool(m) and int(m.group(1)) >= 10 and m.group(1) == m.group(2),
           word(on, "a: the slowest of them waited")), (True, "under 50 ms"))
    check("...where the sleep that came back at once took none and made none",
          (word(off, "a: 200 sleeps of 1 ms took"), off.get("a: sends made meanwhile")),
          ("less", "0, 0 by the main context"))
    print(f"       100000 x 1 us: {on.get('b: 100000 sleeps of 1 us took')}")
    check("a sleep of a microsecond is still a yield, either way",
          (word(on, "b: 100000 sleeps of 1 us took"), word(off, "b: 100000 sleeps of 1 us took")),
          ("under a second", "under a second"))
    check("a long sleep is ended by a send, which is made",
          (word(on, "c: 300 ms with a send at 50 lasted"), on.get("c: and the send")),
          ("until the send", "was made by the main context by then"))
    check("...and lasts its time with nothing to run",
          word(on, "d: 100 ms with nothing to run lasted"), "its time")


@tier("local")
def check_a_signal_between_two_passes_is_owed() -> None:
    """A signal sent while a guest's condition wait is between two passes is not lost.

    -[NSCondition wait] sent by the guest is waited in passes, a hundredth of
    a second on the main thread and half a second on a thread of the guest's,
    so that the session's end can end it. A waiter whose pass has timed out is
    out of the condition's queue until it has the condition's lock back, and a
    signaller that holds the lock across that moment signals nobody. Here it
    can hold it long: its own -lock lent the turn, and with the lock taken it
    waits for the turn back. A game whose main thread and present thread hand
    a frame back and forth through two such conditions stopped with both in
    -wait, on its second frame.

    Every condition waited on here counts its waiters and the signals owed
    them; -signal and -broadcast are counted where NSCondition takes them, so
    a signal performed on another thread or sent by a timer counts too. A
    waiter takes one that is owed at the end of a pass, whichever way the pass
    ended. **m32run --condsignal** holds the lock across the end of a pass
    before it signals; IOS32_COND_OWED=0 is the arm that loses the signal.
    """
    print("\na signal between two passes of a condition wait is owed")
    src = read_source("core/src/bridge/objc_bridge.mm")
    wait = src[src.index("bool ObjCBridge::waitGuestCondition(void* receiver_ptr, const char* sel,"):]
    wait = wait[:wait.index("\n}\n")]
    check("a waiter is counted for the length of its wait, and asks at the end of each pass",
          (wait.index("OwedWaiter waiter((const void*)cond);")
           < wait.index("signalled = [cond waitUntilDate:")
           < wait.index("if (waiter.take()) signalled = YES;")
           < wait.index("if (signalled) break;")
           < wait.index("if (main) runPendingMainHops();")), True)
    owed = src[src.index("void oweConditionWaiters(const void* cond, bool all) {"):]
    owed = owed[:owed.index("struct OwedWaiter {")]
    check("a signal owes one waiter at most as many as wait, a broadcast all of them",
          ("if (all) it->second.owed = it->second.waiting;" in owed,
           "else if (it->second.owed < it->second.waiting) ++it->second.owed;" in owed,
           "if (it == g_owed.end()) return;" in owed), (True, True, True))
    check("...counted in front of NSCondition's own two methods, before each is made",
          ("method_setImplementation(s, (IMP)countedConditionSignal);" in owed,
           "method_setImplementation(b, (IMP)countedConditionBroadcast);" in owed,
           owed.index("oweConditionWaiters((const void*)self, false);")
           < owed.index("(g_condition_signal)(self, _cmd);"),
           owed.index("oweConditionWaiters((const void*)self, true);")
           < owed.index("(g_condition_broadcast)(self, _cmd);")),
          (True, True, True, True))
    if not PRIMARY_IMAGE.exists():
        check("the probe's app is staged", False, True)
        return
    title = "a signal sent between two passes of a wait"

    def lines(env_changes: dict[str, str]) -> dict[str, str]:
        env = dict(os.environ)
        env.pop("IOS32_COND_OWED", None)
        env.update(env_changes)
        r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", "--condsignal"],
                           capture_output=True, text=True, env=env, timeout=120)
        if r.returncode != 0:
            raise SystemExit(f"m32run --condsignal failed:\n{r.stdout}\n{r.stderr}")
        out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
        return dict(re.findall(r"^  (\S.{0,30}?)\s\s+(\S.*)$", out[out.find(title):], re.M))

    on = lines({})
    off = lines({"IOS32_COND_OWED": "0"})
    check("the two arms are the two asked",
          (on.get("a missed signal is owed"),
           off.get("a missed signal is owed")), ("yes", "no"))
    check("main returns for a signal sent with the lock held across a pass",
          (on.get("a: main, lock held 30 ms"), on.get("b: main, the guest's signal")),
          ("for the signal", "for the signal"))
    check("...and -waitUntilDate: answers YES for it",
          on.get("d: main, until a date"), "for the signal, YES")
    check("...and a thread of the guest's, whose passes are half a second",
          on.get("e: a thread, lock held 500 ms"), "for the signal")
    lost = "only for the one sent to let it go"
    check("without it each of those is lost, and the wait lasts until another is sent",
          (off.get("a: main, lock held 30 ms"), off.get("b: main, the guest's signal"),
           off.get("d: main, until a date"), off.get("e: a thread, lock held 500 ms")),
          (lost, lost, lost + ", YES", lost))
    check("a signal sent at once reached the queue before and after",
          (on.get("c: main, signalled at once"), off.get("c: main, signalled at once")),
          ("for the signal", "for the signal"))
    check("one signal is one return: nothing is owed a wait made after it",
          (on.get("f: a wait with nothing sent"), on.get("f: and the next, signalled")),
          ("answered NO at its date", "returned YES inside a second"))
    check("...and of two waiters in the queue one returns, until a broadcast",
          (on.get("g: two waiters, one signal"), on.get("g: and a broadcast")),
          ("1 returned", "2 returned"))



@tier("local")
def check_a_second_thread_waits_at_each_gate_the_first_is_inside() -> None:
    """Four answers keep a second guest thread out while a first is inside.

    They were written when the guest's threads took turns on one context, so
    that two of them were never inside the same section, and every guest
    thread now runs on a host thread of its own. flockfile and funlockfile
    were answered with nothing and ftrylockfile not at all; the mutex
    shared_ptr's atomic functions take was locked and unlocked with nothing;
    std::call_once marked its flag done before it ran the function, so that a
    second caller went on with what the function had not finished making; and
    a function-local static's guard answered "run the initialiser" to every
    caller until the first one had finished it.

    The first two are the guest's mutex now, keyed by the stream's handle and
    by the one cell __get_sp_mut hands out, through the same alias table as
    libc++'s std::mutex; and once the guest has locked a stream itself, every
    stdio call on a stream takes that stream's lock for its length, ahead of
    the bridge's section, so that a plain fputs waits while another thread
    holds the stream. call_once is dispatch_once_f under another name, and the
    guard is answered beside dispatch_once with the same wait.

    **m32run --oneatatime** asks each of them from the main context and from
    two contexts of their own on host threads of their own, and reads whether
    the second asker had come back 300 ms after it asked, while the first
    could not have finished. IOS32_GUEST_MUTEX=0 is the arm in which the
    stream and the shared_ptr mutex have to be seen to let it in.
    """
    print("\na second thread waits at each gate the first is inside")
    src = read_source("core/src/bridge/objc_bridge.mm")
    table = src[src.index("constexpr CxxSyncAlias kCxxSync[] = {"):]
    table = table[:table.index("\n};")]
    rows = re.findall(r'\{"([^"]+)", (nullptr|"[^"]+"), (\w+)(?:, (\w+))?\}', table)
    alias = {name: (target.strip('"'), form, arg) for name, target, form, arg in rows}
    check("the stream locks and the shared_ptr mutex are the guest's mutex, call_once is dispatch_once_f",
          [alias.get(n) for n in ("_flockfile", "_funlockfile", "_ftrylockfile",
                                  "__ZNSt3__18__sp_mut4lockEv", "__ZNSt3__18__sp_mut6unlockEv",
                                  "__ZNSt3__111__call_onceERVmPvPFvS2_E")],
          [("_pthread_mutex_lock", "kSyncStream", ""), ("_pthread_mutex_unlock", "kSyncStream", ""),
           ("_pthread_mutex_trylock", "kSyncStream", ""), ("_pthread_mutex_lock", "kSyncSame", ""),
           ("_pthread_mutex_unlock", "kSyncSame", ""), ("_dispatch_once_f", "kSyncSame", "")])
    streams = {n: a for n, (_, form, a) in alias.items() if form == "kStreamCall"}
    check("the stdio calls that lock their stream name it, and none of them is an unlocked one",
          (len(streams) > 40, streams.get("_fputs"), streams.get("_fwrite"), streams.get("_printf"),
           streams.get("_perror"),
           [n for n in streams if "unlocked" in n or n in ("___srget", "___swbuf")]),
          (True, "kStreamR1", "kStreamR3", "kStreamStdout", "kStreamStderr", []))
    libc = read_source("core/src/bridge/libc_bridge.mm")
    check("...and each of them is a call LibcBridge answers, so the table names nothing unanswered",
          sorted(n for n in streams if f'sym == "{n}"' not in libc), [])
    check("LibcBridge no longer answers any of them itself",
          [n for n in ("_flockfile", "_funlockfile", "__ZNSt3__18__sp_mut4lockEv",
                       "__ZNSt3__111__call_onceERVmPvPFvS2_E", "___cxa_guard_acquire",
                       "___cxa_guard_release", "___cxa_guard_abort", "__ZNSt3__15mutex4lockEv")
           if f'"{n}"' in libc], [])
    head = src[src.index("BridgeResult ObjCBridge::dispatchBody(Interpreter& interpreter, uint32_t import_index) {"):]
    head = head[:head.index("BridgeSection section(*this);")]
    check("a stdio call takes its stream's lock ahead of the section, once a stream has been locked, "
          "and a holder declared ahead of the section lets it go",
          (head.index("} stream_hold{*this, interpreter};")
           < head.index("if (!isStreamCall(sync)) return dispatchCxxSync(interpreter, sync);")
           < head.index("if (__builtin_expect(stream_locks_.load(std::memory_order_relaxed), 0)) {")
           < head.index("if (!takeStreamLock(interpreter, sync, &stream_hold.stream, &waited)) return waited;"),
           "if (__builtin_expect(stream != 0, 0)) bridge.dropStreamLock(interpreter, stream);" in head),
          (True, True))
    take = src[src.index("bool ObjCBridge::takeStreamLock("):]
    take = take[:take.index("\n}\n")]
    check("...taken every time rather than only when another seems to hold it, and the call's registers kept",
          ("BridgeResult r = pthreadAs(interpreter, \"_pthread_mutex_lock\", {stream}, &finished);" in take,
           "for (int i = 0; i < 4; ++i) cpu.r[i] = saved[i];" in take,
           "if (LibcBridge::fileIndex(stream) >= LibcBridge::kFileHandleSlots) return true;" in take),
          (True, True, True))
    guard = src[src.index('if (sym.compare(0, 13, "___cxa_guard_") == 0) {'):]
    guard = guard[:guard.index("}  // and on into case 75")]
    check("a static's guard waits at the gate dispatch_once waits at, and a release or an abort strikes the "
          "runner out",
          ('waitForOnceRunner(interpreter, guard, "a static\'s initialiser", running);' in guard,
           "once_runners_[guard] = (const void*)current_thread_;" in guard,
           guard.count("strike_out();"), "if (waited == OnceWait::Mine) break;" in guard),
          (True, True, 1, True))
    if not PRIMARY_IMAGE.exists():
        check("the probe's app is staged", False, True)
        return
    title = "one context at a time"

    def lines(env_changes: dict[str, str]) -> dict[str, str]:
        env = dict(os.environ)
        env.pop("IOS32_GUEST_MUTEX", None)
        env.update(env_changes)
        r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", "--oneatatime"],
                           capture_output=True, text=True, env=env, timeout=180)
        if r.returncode != 0:
            raise SystemExit(f"m32run --oneatatime failed:\n{r.stdout}\n{r.stderr}")
        out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
        return dict(re.findall(r"^  (\S.{0,60}?)\s\s+(\S.*)$", out[out.find(title):], re.M))

    on = lines({})
    off = lines({"IOS32_GUEST_MUTEX": "0"})
    check("the two arms are the two asked",
          (on.get("the guest's mutex excludes"), off.get("the guest's mutex excludes")), ("yes", "no"))
    waited = lambda v: (v or "").split(",")[0]  # noqa: E731
    check("a stream another context holds: ftrylockfile is refused, flockfile and a plain fputs wait",
          (on.get("ftrylockfile on a stream another holds"),
           waited(on.get("flockfile on a stream another holds")),
           waited(on.get("a plain fputs on a stream another holds"))),
          ("refused", "waited", "waited"))
    check("...while the holder's own fputs goes through, and nothing is held afterwards",
          ((on.get("the holder's own fputs") or "").isdigit(), on.get("the stream afterwards")), (True, "free"))
    check("shared_ptr's mutex is one cell, held once locked, and a second locker waits",
          (on.get("one mutex for every pointer"), on.get("held once locked"),
           waited(on.get("__sp_mut::lock while another holds it")), on.get("the mutex afterwards")),
          ("yes", "yes", "waited", "free"))
    check("with the guest's mutex a no-op, each of those lets the second asker in",
          (off.get("ftrylockfile on a stream another holds"),
           waited(off.get("flockfile on a stream another holds")),
           waited(off.get("a plain fputs on a stream another holds")),
           off.get("held once locked"), waited(off.get("__sp_mut::lock while another holds it"))),
          ("took", "went in at once", "went in at once", "no", "went in at once"))
    check("a second call_once waits for the function the first is running",
          (on.get("call_once while another runs the function"), on.get("the flag afterwards")),
          ("waited for it", "done"))
    check("a static's guard: one runner, a second asker waits and then finds it made, or runs it after an "
          "abort; the runner asking again is let through; the main context waits where it is",
          (on.get("the first to ask runs the initialiser"), on.get("a second asker while it runs"),
           on.get("a second asker, the first aborting"), on.get("the runner asking again"),
           on.get("the main context asking while it runs"), on.get("the guards afterwards")),
          ("1", "waited, 0", "waited, 1", "1", "waited, 0", "1 1 1 1"))


def _image_probe_lines(image: Path, probe: str, title: str, **env_changes: str) -> dict[str, str]:
    """What an m32run probe that prints a label and a value a line says, by label."""
    env = {k: v for k, v in os.environ.items() if k != "IOS32_GUEST_MUTEX"} | env_changes
    r = subprocess.run([str(M32RUN), str(image), "--classes", "0", probe],
                       capture_output=True, text=True, env=env, timeout=180)
    if r.returncode != 0:
        raise SystemExit(f"m32run {probe} failed:\n{r.stdout}\n{r.stderr}")
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
    return dict(re.findall(r"^  (\S.{0,60}?)\s\s+(\S.*)$", out[out.find(title):], re.M))


# A thread that pushes two cleanup handlers, as pthread_cleanup_push's macro does, and calls what its
# record says until it is told to leave; see core/host/m32run/probe_threadends.cpp for the record.
_THREAD_THAT_WAITS = """
    .globl _waits
_waits:
    push {r4, r5, r6, lr}
    mov r4, r0
    sub sp, sp, #24
    ldr r3, [r4, #28]
    blx r3
    mov r5, r0
    ldr r6, [r5, #4]
    ldr r1, [r4, #48]
    str r1, [sp]
    str r4, [sp, #4]
    str r6, [sp, #8]
    ldr r1, [r4, #52]
    str r1, [sp, #12]
    str r4, [sp, #16]
    mov r2, sp
    str r2, [sp, #20]
    add r2, sp, #12
    str r2, [r5, #4]
    ldr r3, [r4, #32]
    cmp r3, #0
    beq 1f
    ldr r0, [r4, #36]
    mov r1, #0
    blx r3
1:  mov r0, #1
    str r0, [r4, #16]
2:  ldr r0, [r4, #20]
    cmp r0, #0
    bne 3f
    ldr r0, [r4, #4]
    ldr r1, [r4, #8]
    ldr r2, [r4, #12]
    ldr r3, [r4]
    blx r3
    b 2b
3:  str r6, [r5, #4]
    mov r0, #1
    str r0, [r4, #40]
    mov r0, #9
    add sp, sp, #24
    pop {r4, r5, r6, pc}
    .globl _inner
_inner:
    ldr r1, [r0, #44]
    add r1, r1, #1
    str r1, [r0, #44]
    str r1, [r0, #24]
    bx lr
    .globl _outer
_outer:
    ldr r1, [r0, #44]
    add r1, r1, #1
    str r1, [r0, #44]
    str r1, [r0, #56]
    bx lr
"""


@tier("mac")
def check_a_thread_is_asked_after_and_cancelled() -> None:
    """pthread_kill with 0 says whether a thread runs, and pthread_cancel ends one that waits.

    Both were answered 0 and did nothing. A guest that asks after its
    recording worker before it makes another was told that one ran, every
    time, and never made its first; one that ends a worker by cancelling and
    joining it stayed in the join for good, the worker in its wait. The
    refusals of pthread_join and pthread_detach were 0 too, and
    pthread_setcancelstate left the old state unwritten.

    A cancelled thread ends in the next cancellation point it calls or is in,
    with PTHREAD_CANCELED (1) for its joiner, its cleanup handlers run, the
    last pushed first, and its mutex back if the call is a wait on a condition.

    m32run --threadends asks it of threads of a start routine made here, and
    the Devprobe cases os_threads_named and os_threads_cancelled ask the same
    of a device, whose answers these are."""
    print("\na thread asked after, and cancelled")
    title = "which thread, and a thread cancelled"
    with tempfile.TemporaryDirectory() as tmp:
        said = _image_probe_lines(asm_image(Path(tmp), _THREAD_THAT_WAITS), "--threadends", title)
    check("pthread_kill with 0 tells a thread that runs from one that ended, joined or not",
          said.get("pthread_kill with 0"),
          "running 0, ended ESRCH, joined ESRCH, detached ESRCH, self 0, none ESRCH")
    check("...and refuses what is no signal", said.get("pthread_kill with no signal"),
          "-1 EINVAL, 32 EINVAL, 99 EINVAL, none and 99 EINVAL")
    check("pthread_join refuses no thread, itself and one joined or detached",
          said.get("pthread_join refused"), "none ESRCH, self EDEADLK, again ESRCH, detached ESRCH")
    check("pthread_detach refuses no thread, one joined and one detached",
          said.get("pthread_detach"), "none ESRCH, joined ESRCH, running 0, again EINVAL, joined then EINVAL")
    check("a thread cancelled after it ended is joined with its own value",
          said.get("cancelled after it ended"), "0, joined 0 with 3, none ESRCH")
    check("the state and the type are answered as they were, and what is neither is refused",
          said.get("its state"), "was 1, then 0, its type 2, neither EINVAL EINVAL")
    ended = "ended, joined 0 with 1, handlers 1 2"
    check("a thread cancelled in a wait ends there, its handlers run",
          [said.get(f"cancelled in {w}") for w in ("usleep", "sem_wait", "a read of a pipe", "pthread_join",
                                                   "pthread_testcancel")], [ended] * 5)
    check("...in a wait on a condition with its mutex back",
          said.get("cancelled in a condition wait"), ended + ", its mutex held")
    went = "went on, joined 0 with 9, handlers 0 0"
    check("one that makes no such call goes on, and so does one that does not let itself be cancelled",
          (said.get("cancelled in no such call"), said.get("cancelled refusing it")), (went, went))


@tier("mac")
def check_synchronized_keeps_a_second_thread_out() -> None:
    """@synchronized excludes, an atomic C++ copy is one thread's, an atomic getter's answer is kept.

    objc_sync_enter and objc_sync_exit were answered with nothing, from when
    the guest's threads took turns on one context and none could arrive while
    another was inside. Each has run on a host thread of its own since, so
    that a map view's tile service, which guards its array with
    @synchronized(self), had its worker empty the array while the main thread
    walked it. objc_copyCppObjectAtomic ran the copy with nobody kept out, and
    an atomic getter answered a pointer that the setter on another thread
    released before the caller could retain it.

    They are the guest's mutex now, through the alias table: a recursive one
    lent to the object's word for as long as somebody is inside or waiting, as
    the runtime's own list lends its locks. nil goes in and out and says 0;
    leaving a section one is not in says -1 (OBJC_SYNC_NOT_OWNING_THREAD_ERROR).
    The Devprobe cases objc_synchronized and objc_atomic_property are the same
    questions asked of a device, whose answers these are.

    **m32run --oneatatime** asks with a second context on a host thread of its
    own, and IOS32_GUEST_MUTEX=0 is the arm that has to let it in.
    """
    print("\n@synchronized keeps a second thread out")
    src = read_source("core/src/bridge/objc_bridge.mm")
    fast = src[src.index("kObjCEntry"):]
    fast = fast[:fast.index("\n};")]
    check("none of the three is answered by the dispatch switch, which would answer it as nothing",
          [n for n in ("_objc_sync_enter", "_objc_sync_exit", "_objc_copyCppObjectAtomic")
           if f'"{n}"' in fast], [])
    title = "one context at a time"
    with tempfile.TemporaryDirectory() as tmp:
        image = asm_image(Path(tmp), "    .globl _f\n_f:  bx lr\n")
        on = _image_probe_lines(image, "--oneatatime", title)
        off = _image_probe_lines(image, "--oneatatime", title, IOS32_GUEST_MUTEX="0")
    waited = lambda v: (v or "").split(",")[0]  # noqa: E731
    second = ("@synchronized on an object another is in", "the main context on an object another is in",
              "a copy while another copies")
    check("the two arms are the two asked",
          (on.get("the guest's mutex excludes"), off.get("the guest's mutex excludes")), ("yes", "no"))
    check("a second thread waits, on the object and at a copy, and so does the main context",
          [waited(on.get(k)) for k in second], ["waited"] * 3)
    check("...and with the guest's mutex a no-op each goes in at once",
          [waited(off.get(k)) for k in second], ["went in at once"] * 3)
    check("nil says 0, a section never entered and another thread's say -1, deeper in and another object say 0",
          [on.get(k) for k in ("@synchronized(nil), in and out", "out of a section never entered",
                               "another thread's way out", "the same thread, deeper in",
                               "another object's section meanwhile", "...and out again")],
          ["0 0", "-1", "-1", "0", "0", "0"])
    check("a lock is lent while it is used: two were made for all of that and none is still out",
          on.get("locks made, and still lent"), "2, 0")
    check("an atomic getter's answer is the ivar's, held until the pool it was asked in goes; a plain one's is not",
          (on.get("a getter's answer is the ivar's"), on.get("references a getter adds: plain, atomic, the pool gone")),
          ("yes", "0 1 0"))
    check("...and one whose caller is about to take it back has a reference before it does, and the one after",
          on.get("...to a caller taking it back: before, after, released"), "1 1 0")


_SET_WAIT_NAME: dict[tuple[str, str | None], dict[str, str]] = {}


def _set_wait_name_lines() -> dict[str, str]:
    """What m32run --setwaitname says, label by label: run once per binary and engine."""
    key = (str(M32RUN), os.environ.get("IOS32_ENGINE"))
    if key not in _SET_WAIT_NAME:
        r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", "--setwaitname"],
                           capture_output=True, text=True, timeout=180)
        if r.returncode != 0:
            raise SystemExit(f"m32run --setwaitname failed:\n{r.stdout}\n{r.stderr}")
        out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
        out = out[out.find("a set, a block wait and a name, each thread's"):]
        _SET_WAIT_NAME[key] = dict(re.findall(r"^  (\S.{0,60}?)\s\s+(\S.*)$", out, re.M))
    return _SET_WAIT_NAME[key]


@tier("local")
def check_a_future_is_set_under_its_states_mutex() -> None:
    """<future>'s set takes the shared state's mutex, so it cannot land between a waiter's look and its wait.

    promise<void>::set_value, set_exception and a promise's end set the
    state's ready bit and broadcast its condition with the state's mutex
    untaken. They are answered ahead of the bridge's section, so a setter on
    another host thread could set and broadcast after a waiter had found the
    bit clear and before its condition wait was registered; a guest thread's
    wait has no spurious wakeups, and that waiter slept until its park's cap
    sent it back to look -- the main context for half a second. Now the
    setter takes the mutex around the set and the broadcast, as libc++'s
    does, and a setter whose lock has to wait changes nothing until it is let
    in. And a waiter whose wait was woken finishes the wait -- takes the mutex
    back -- before it looks at the bit, where it used to look first and walk
    out without the mutex, still registered on the condition.

    **m32run --setwaitname** holds a waiter in that moment (a hold only that
    probe sets) while a second context sets the value, once with a thread
    waiting and once with the main context, and reads whether the setter was
    kept out; it has a __sub_wait woken and reads whose the lock is
    afterwards, and a promise end while the mutex is held. Against the old
    answer every one of those lines read the other way.
    """
    print("\na future is set under its state's mutex")
    src = read_source("core/src/bridge/objc_bridge.mm")
    fn = src[src.index("BridgeResult ObjCBridge::dispatchCxxFuture("):]
    fn = fn[:fn.index("\n}\n")]
    setter = fn[fn.index("        case kFutSet: {"):fn.index("        case kFutPromiseEnd: {")]
    end = fn[fn.index("        case kFutPromiseEnd: {"):fn.index("        case kFutAssign: {")]
    lock, unlock = "if (!call.lock(st + kStateMutex)) return call.again();", "call.unlock(st + kStateMutex);"
    check("the setter takes the mutex first, is put back unchanged when it has to wait, and lets go of it "
          "before a promise's end gives up its owner",
          (setter.index(lock) < setter.index("if (satisfied(st)) {")
           < setter.index('call.libc("__ZNSt13exception_ptraSERKS_", {st + kStateException, came[1]}, &why);')
           < setter.index("else makeReady(st);") < setter.rindex(unlock),
           end.index(lock) < end.index("makeReady(st);") < end.index(unlock)
           < end.index("memory_.write<uint32_t>(came[0], 0);") < end.index("release(st)")),
          (True, True))
    wait = src[src.index("    bool holdUntil(uint32_t mutex, uint32_t cv, Ready ready, uint8_t turn = 0) {"):]
    wait = wait[:wait.index("\n    }\n")]
    check("a waiter finishes a wait it was woken in before it looks at the bit, and looks and waits holding "
          "the mutex",
          wait.index("if (reached == waiting) {") < wait.index("if (!lock(mutex)) return false;")
          < wait.index("if (ready()) return true;") < wait.index("bridge.atWaitersGap();")
          < wait.index("setPhase(woken ? holding : waiting);"), True)
    held = [str(p.relative_to(ROOT)) for p in sorted((ROOT / "core").rglob("*"))
            if p.suffix in (".h", ".mm", ".cpp") and "holdFutureWaitForProbe(" in p.read_text(errors="replace")]
    check("the hold in that moment is armed by the probe and by nothing else",
          held, ["core/host/m32run/probe_setwaitname.cpp", "core/include/ios32/objc_bridge/dispatch_camera_turn.h"])
    if not PRIMARY_IMAGE.exists():
        check("the probe's app is staged", False, True)
        return
    on = _set_wait_name_lines()
    check("a __sub_wait woken by a set returns holding the lock it came in with, and waiting on nothing",
          ((on.get("__sub_wait, woken by a set") or "").split(",")[0], on.get("...the lock it returns with"),
           on.get("...still registered on the condition")),
          ("waited", "the waiter's", "no"))
    check("a set waits while a thread is between its look and its wait, and the waiter is woken",
          (on.get("set while a thread is between its look and its wait"), on.get("...the waiter"),
           on.get("...the state's mutex afterwards")),
          ("waited for the wait", "0", "free"))
    check("...and while the main context is, whose wait then ends at once rather than at its bound",
          (on.get("set while the main context is in that gap"), on.get("...its wait ended")),
          ("waited for the wait", "promptly, 0"))
    check("a promise's end waits for the mutex, changes nothing meanwhile, and gives up one owner",
          (on.get("a promise's end while the state's mutex is held"), on.get("...the state while it waited"),
           on.get("...owners given up, the promise, the state")),
          ("waited", "untouched", "1, emptied, ready"))


_CXX_THREADS = r"""// Written by tests/checks/objc_threads.py, check_the_cxx_librarys_threads_answer_as_the_macs_own_do.
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstdio>
#include <exception>
#include <future>
#include <memory>
#include <mutex>
#include <shared_mutex>
#include <string>
#include <thread>
#define ASK extern "C" __attribute__((used, visibility("default"))) int
using namespace std::chrono;
using std::launch;
using std::thread;
// What a call threw: a future_error's number, or 9 for anything else.
template <class F> static int threw(F f) {
    try {
        f();
        return 0;
    } catch (const std::future_error& e) {
        return e.code().category() == std::future_category() ? e.code().value() : 8;
    } catch (...) {
        return 9;
    }
}
static std::atomic<int> alive;
struct Counted {
    int it = 7;
    Counted() { alive++; }
    Counted(const Counted&) { alive++; }
    ~Counted() { alive--; }
};
template <class F> static bool now(const F& f) { return f.wait_for(seconds(0)) == std::future_status::ready; }
static std::string text() { return "more than a short string can hold"; }

ASK asked_async() {
    int ran = 0;
    std::future<void> v = std::async(launch::async, [&] { ran++; });
    v.get();
    std::future<int> n = std::async(launch::async, [] { return 42; });
    return ran * 100 + n.get() + 1000 * v.valid() + 1000 * n.valid();
}
// Run by the first to wait for it, once, and there.
ASK asked_deferred() {
    int ran = 0;
    std::future<void> v = std::async(launch::deferred, [&] { ran++; });
    const int before = ran, status = v.wait_for(seconds(0)) == std::future_status::deferred;
    v.get();
    std::future<int> n = std::async(launch::deferred, [&] { return ++ran + 5; });
    n.wait();
    const int out = before * 1000 + status * 100 + ran * 10 + n.get();
    std::shared_future<int> s = std::async(launch::deferred, [&] {
        std::this_thread::sleep_for(milliseconds(10));
        return ++ran;
    }).share();
    int a = 0, b = 0;
    thread one([&] { a = s.get(); }), other([&] { b = s.get(); });
    one.join();
    other.join();
    return (out * 10 + a) * 10 + b + 100000 * threw([&] { std::async(launch::deferred, [] { throw 1; }).get(); });
}
ASK asked_thrown() {
    int got = 0;
    std::future<void> v = std::async(launch::async, [] { throw 7; });
    try { v.get(); } catch (int x) { got = x; }
    std::future<std::string> s = std::async(launch::async, []() -> std::string { throw text(); });
    try { s.get(); } catch (const std::string& x) { got += 10 * (x == text()); }
    return got + 100 * v.valid();
}
// A value is ended as often as it is made and an exception too, and so is what an async function holds.
ASK asked_counts() {
    {
        std::promise<Counted> p;
        std::future<Counted> f = p.get_future();
        p.set_exception(std::make_exception_ptr(3));
        threw([&] { f.get(); });
    }
    int out = alive;
    {
        std::promise<void> p;
        std::future<void> f = p.get_future();
        p.set_exception(std::make_exception_ptr(Counted()));
        try { f.get(); } catch (const Counted&) { out += 10 * (alive == 1); }
    }
    out += 100 * alive;
    {
        std::promise<void> p;
        std::shared_future<void> f = p.get_future().share(), g = f;
        p.set_exception(std::make_exception_ptr(Counted()));
        for (int i = 0; i < 2; i++) try { (i ? f : g).get(); } catch (const Counted&) { out += 1000 * (alive == 1); }
    }
    {
        Counted c;
        std::async(launch::async, [c] {}).get();
        std::future<void> never = std::async(launch::deferred, [c] {}), left = std::async(launch::async, [c] {});
    }
    return out + 10000 * alive;
}
// By several threads at once, and out of a handler; what is unwound on the way may be all that held it.
ASK asked_thrown_again() {
    int out = 0;
    {
        const std::exception_ptr e = std::make_exception_ptr(Counted());
        std::atomic<int> whole{0};
        thread all[4];
        for (auto& t : all)
            t = thread([&] {
                for (int i = 0; i < 100; i++)
                    try { std::rethrow_exception(e); } catch (const Counted& c) { whole += c.it == 7; }
            });
        for (auto& t : all) t.join();
        out = whole + 1000 * (alive == 1);
    }
    std::exception_ptr kept;
    try {
        const std::exception_ptr only = std::make_exception_ptr(Counted());
        std::rethrow_exception(only);
    } catch (const Counted&) {
        try { throw; } catch (...) { kept = std::current_exception(); }
        out += 2000 * (alive == 1);
    }
    try { std::rethrow_exception(std::move(kept)); } catch (const Counted& c) { out += 10000 * c.it; }
    return out + 100000 * alive;
}
ASK asked_nested() {
    int out = 0;
    try {
        try { throw Counted(); } catch (...) { std::throw_with_nested(text()); }
    } catch (const std::string& s) {
        out = s == text();
        try { std::rethrow_if_nested(s); } catch (const Counted&) { out += 20; }
        try { throw; } catch (const std::nested_exception& n) {
            try { n.rethrow_nested(); } catch (const Counted& c) { out += 100 * c.it; }
        }
    }
    return out + 1000 * alive;
}
ASK asked_broken() {
    std::future<void> v;
    std::future<int> n;
    {
        std::promise<void> p;
        std::promise<int> q;
        v = p.get_future();
        n = q.get_future();
    }
    return now(v) * 100 + threw([&] { v.get(); }) * 10 + threw([&] { n.get(); });
}
ASK asked_wrongly() {
    std::promise<void> p, moved(std::move(p));
    int out = threw([&] { p.get_future(); });
    out = out * 10 + threw([&] { p.set_value(); });
    out = out * 10 + threw([&] { std::future<void> a = moved.get_future(), b = moved.get_future(); });
    moved.set_value();
    out = out * 10 + threw([&] { moved.set_value(); });
    return out * 10 + threw([&] { moved.set_exception(std::make_exception_ptr(1)); });
}
ASK asked_shared() {
    std::promise<void> p;
    std::shared_future<void> f = p.get_future().share(), g, h;
    g = f;
    h = g;
    g = g;
    f = std::shared_future<void>();
    std::atomic<int> in{0};
    thread a([=, &in] { h.wait(); in++; }), b([=, &in] { g.get(); in++; });
    std::this_thread::sleep_for(milliseconds(20));
    const int before = in;
    p.set_value();
    a.join();
    b.join();
    return before * 1000 + in * 100 + f.valid() * 10 + (g.valid() && h.valid() && now(g));
}
ASK asked_task() {
    std::packaged_task<int(int)> t([](int x) { if (x < 0) throw x; return x * 2; });
    std::future<int> f = t.get_future();
    t(21);
    int out = f.get();
    t.reset();
    f = t.get_future();
    t(-5);
    try { f.get(); } catch (int x) { out = out * 10 - x; }
    std::packaged_task<void()> v([] {});
    std::future<void> g = v.get_future();
    thread(std::move(v)).join();
    g.get();
    return out;
}
// Ready as the thread ends and not before.
template <class T, class Set> static int at_exit(Set set) {
    std::promise<T> p;
    std::shared_future<T> f = p.get_future().share(), g = f;
    int in = 9;
    thread t([&] {
        set(p);
        in = now(g);
        std::this_thread::sleep_for(milliseconds(10));
        in = (in * 10 + now(g)) * 10 + threw([&] { set(p); });
    });
    const int what = threw([&] { f.get(); });
    t.join();
    return in * 10 + what;
}
ASK asked_at_exit() {
    return (at_exit<void>([](auto& p) { p.set_value_at_thread_exit(); }) * 100 +
            at_exit<int>([](auto& p) { p.set_value_at_thread_exit(4); })) * 100 +
           at_exit<void>([](auto& p) { p.set_exception_at_thread_exit(std::make_exception_ptr(6)); });
}
ASK asked_notify_at_exit() {
    std::mutex m;
    std::condition_variable c;
    bool done = false;
    int held = 9;
    thread t([&] {
        std::unique_lock<std::mutex> l(m);
        done = true;
        std::notify_all_at_thread_exit(c, std::move(l));
        held = l.owns_lock();
        thread([&] { held = held * 10 + m.try_lock(); }).join();  // the thread's until it ends
    });
    std::unique_lock<std::mutex> l(m);
    const bool in_time = c.wait_for(l, seconds(20), [&] { return done; });
    l.unlock();
    t.join();
    const bool free = m.try_lock();
    if (free) m.unlock();
    return held * 100 + in_time * 10 + free;
}
template <class M> static int timed() {
    M m;
    int out = 0, got = 0, sum = 0;
    m.lock();
    thread([&] { out = m.try_lock() * 10 + m.try_lock_for(milliseconds(15)); }).join();
    std::atomic<bool> in{false};
    thread t([&] {
        in = true;
        got = m.try_lock_for(seconds(20));
        if (got) m.unlock();
    });
    while (!in) std::this_thread::yield();
    std::this_thread::sleep_for(milliseconds(10));
    m.unlock();
    t.join();
    thread all[4];
    for (auto& a : all)
        a = thread([&] {
            for (int i = 0; i < 500; i++) {
                m.lock();
                sum++;
                m.unlock();
            }
        });
    for (auto& a : all) a.join();
    return (out * 10 + got) * 10000 + sum;
}
ASK asked_timed() { return timed<std::timed_mutex>(); }
ASK asked_recursive_timed() {
    std::recursive_timed_mutex m;
    m.lock();
    m.lock();
    const int again = m.try_lock() + m.try_lock_for(milliseconds(1));
    int other = 0;
    auto look = [&] {
        thread([&] {
            const bool got = m.try_lock();
            other = other * 10 + got;
            if (got) m.unlock();
        }).join();
    };
    for (int i = 0; i < 3; i++) m.unlock();
    look();
    m.unlock();
    look();
    return timed<std::recursive_timed_mutex>() + 1000000 * (again * 100 + other);
}
ASK asked_readers() {
    std::shared_timed_mutex m;
    int out = 0;
    m.lock_shared();
    thread([&] {
        out = m.try_lock_shared();
        if (out) m.unlock_shared();
        out = (out * 10 + m.try_lock()) * 10 + m.try_lock_for(milliseconds(10));
    }).join();
    m.unlock_shared();
    m.lock();
    thread([&] { out = (out * 10 + m.try_lock_shared()) * 10 + m.try_lock_shared_for(milliseconds(10)); }).join();
    m.unlock();
    int a = 0, b = 0;
    std::atomic<int> torn{0}, inside{0};
    thread all[6];
    for (int k = 0; k < 6; k++)
        all[k] = thread([&, k] {
            for (int i = 0; i < 300; i++)
                if (k < 2) {
                    m.lock();
                    a++;
                    torn += inside != 0;
                    b++;
                    m.unlock();
                } else {
                    m.lock_shared();
                    inside++;
                    torn += a != b;
                    inside--;
                    m.unlock_shared();
                }
        });
    for (auto& t : all) t.join();
    return out * 10000 + torn * 1000 + a;
}
// A reader that has waited for a writer, and a writer for a reader.
ASK asked_turns_of_readers() {
    std::shared_timed_mutex m;
    std::atomic<int> order{0};
    int writer = 0, reader = 0;
    m.lock_shared();
    thread w([&] { m.lock(); writer = ++order; std::this_thread::sleep_for(milliseconds(20)); ++order; m.unlock(); });
    while (m.try_lock_shared()) m.unlock_shared();  // until the writer waits
    thread r([&] { m.lock_shared(); reader = ++order; m.unlock_shared(); });
    std::this_thread::sleep_for(milliseconds(10));
    const int before = order;
    m.unlock_shared();
    w.join();
    r.join();
    return before * 100 + writer * 10 + reader;
}
// Each waiter has the time it gave: three of them a moment, which nobody wakes, beside three that are woken all along.
ASK asked_deadlines() {
    std::mutex m[2];
    std::condition_variable c[2];
    std::atomic<int> late{0}, at_work{3};
    thread all[6];
    for (int k = 0; k < 6; k++)
        all[k] = thread([&, k] {
            const int one = k < 3;
            for (int i = 0; one ? i < 4000 && !late : at_work > 0; i++) {
                std::unique_lock<std::mutex> l(m[one]);
                const auto from = steady_clock::now();
                c[one].wait_for(l, one ? microseconds(1) : seconds(5));
                if (one && steady_clock::now() - from > seconds(3)) late++;
            }
            if (one) at_work--;
        });
    thread ends([&] {
        for (int k = 0; k < 3; k++) all[k].join();
    });
    while (at_work) c[0].notify_all();
    ends.join();
    for (int k = 3; k < 6; k++) all[k].join();
    return late;
}
// A weak_ptr copied, made a strong one and let go of on several threads; part of the counting is the app's own code.
static std::atomic<int> blocks;
template <class T> struct Counts {
    using value_type = T;
    Counts() {}
    template <class U> Counts(const Counts<U>&) {}
    T* allocate(size_t n) { blocks++; return std::allocator<T>().allocate(n); }
    void deallocate(T* at, size_t n) { blocks--; std::allocator<T>().deallocate(at, n); }
    template <class U> bool operator==(const Counts<U>&) const { return true; }
    template <class U> bool operator!=(const Counts<U>&) const { return false; }
};
ASK asked_weak() {
    std::shared_ptr<Counted> it = std::allocate_shared<Counted>(Counts<Counted>());
    std::weak_ptr<Counted> weak = it;
    std::atomic<int> missed{0};
    thread all[4];
    for (auto& t : all)
        t = thread([&] {
            for (int i = 0; i < 4000; i++) {
                std::weak_ptr<Counted> another = weak;
                std::shared_ptr<Counted> one = another.lock(), two = one, three = it;
                missed += !two;
            }
        });
    for (auto& t : all) t.join();
    const int owners = (int)it.use_count();
    it.reset();
    const int out = missed * 10000 + owners * 1000 + alive * 100 + blocks * 10 + !weak.lock();
    weak.reset();
    return out * 10 + blocks;
}
#if !__arm__
#define SAY(what) printf("asked_" #what " %d\n", asked_##what());
int main() {
    SAY(async) SAY(deferred) SAY(thrown) SAY(counts) SAY(thrown_again) SAY(nested) SAY(broken) SAY(wrongly) SAY(shared)
    SAY(task) SAY(at_exit) SAY(notify_at_exit) SAY(timed) SAY(recursive_timed) SAY(readers) SAY(turns_of_readers)
    SAY(deadlines) SAY(weak)
}
#endif
"""


@tier("mac")
def check_the_cxx_librarys_threads_answer_as_the_macs_own_do() -> None:
    """std::async, promises and futures, the timed mutexes and what a thread puts off to its end, in a program of ours.

    The same source is built for the Mac, over the system's libc++, and for an armv7 guest, whose every import is this
    side's answer; what the one says the other has to. More than half of these were not answered at all: an app's
    std::async<void> or std::shared_timed_mutex stopped its thread. And of those that were, a deferred function was
    waited for for good and never run; a state that ended with an exception destroyed a value that was never made; a
    promise that ended unkept said nothing of it; a second get_future or set_value was let pass; and a value set for
    the thread's end was there at once. An exception thrown again was one object with the first throw of it, gone when
    what held it was unwound on the way to the handler, and ended by the first of two threads to leave theirs."""
    print("\nlibc++'s threads, answered as the Mac's own libc++ does")
    stub = ("--- !tapi-tbd\ntbd-version: 4\ntargets: [ armv7-ios ]\ninstall-name: '/usr/lib/%s.dylib'\nexports:\n"
            "  - targets: [ armv7-ios ]\n    symbols: [ %s ]\n...\n")
    with tempfile.TemporaryDirectory() as tmp:
        where = Path(tmp)
        (where / "a.cpp").write_text(_CXX_THREADS)
        cxx = ["clang++", "-std=c++17", "-O2", "-w", str(where / "a.cpp")]
        phone = ["xcrun", "-sdk", "iphoneos"]
        # The headers' own calls are weak in the object: every one it does not define is the library's.
        for argv in (["xcrun", *cxx, "-o", str(where / "mac")],
                     [*phone, *cxx, "-arch", "armv7", "-miphoneos-version-min=8.0", "-fno-stack-protector", "-c", "-o",
                      str(where / "a.o")]):
            r = subprocess.run(argv, capture_output=True, text=True, timeout=300)
            check(f"the program builds for {'a guest' if '-c' in argv else 'the Mac'}", (r.returncode, r.stderr[-400:]),
                  (0, ""))
        wanted = subprocess.run(["xcrun", "nm", "-uj", str(where / "a.o")], capture_output=True, text=True).stdout.split()
        cxxs = [n for n in wanted if n.startswith(("__Z", "___cxa", "___gxx"))]
        (where / "libc++.tbd").write_text(stub % ("libc++.1", ", ".join(cxxs)))
        (where / "libSystem.tbd").write_text(stub % ("libSystem.B", ", ".join(sorted(set(wanted) - set(cxxs)))))
        subprocess.run([*phone, "clang", "-arch", "armv7", "-miphoneos-version-min=8.0", "-dynamiclib", "-nostdlib",
                        "-Wl,-no_adhoc_codesign", "-install_name", "@executable_path/a.dylib", str(where / "a.o"),
                        str(where / "libc++.tbd"), str(where / "libSystem.tbd"), "-o", str(where / "a.dylib")],
                       check=True, capture_output=True, timeout=120)
        subprocess.run([str(M32RUN), "--build-image", str(where / "a.dylib"), str(where / "a.i32")], check=True,
                       capture_output=True, timeout=120)
        said = subprocess.run([str(where / "mac")], capture_output=True, text=True, timeout=120).stdout
        want = {k: int(v) for k, v in re.findall(r"^asked_(\w+) (-?\d+)$", said, re.M)}
        names = subprocess.run(["xcrun", "nm", str(where / "a.dylib")], capture_output=True, text=True).stdout
        at = {n: a for a, n in re.findall(r"^([0-9a-f]+) . _asked_(\w+)$", names, re.M)}
        # Each in a run of its own: one that waits for good keeps its own answer back and no other's.
        for name, value in want.items():
            try:
                r = subprocess.run([str(M32RUN), str(where / "a.i32"), "--classes", "0", "--guestcall", "0x" + at[name]],
                                   capture_output=True, text=True, errors="replace", timeout=90)
                ends = re.findall(r"^  call 0x[0-9a-f]+  (.*)$", re.sub(r"\033\[[0-9;]*m", "", r.stdout), re.M)
                word = re.fullmatch(r"returned (?:guest memory )?(0x[0-9a-f]+|zero)", ends[0]) if ends else None
                got = int(word[1].replace("zero", "0"), 0) if word else (ends or [r.stderr[-300:]])[0]
            except subprocess.TimeoutExpired:
                got = "no answer in 90 s"
            check(f"the guest's {name.replace('_', ' ')}", got, value)
        check("every one of them was asked", (len(want) > 15, sorted(at)), (True, sorted(want)))


@tier("local")
def check_a_block_wait_waits_for_the_block() -> None:
    """dispatch_block_wait waits until its block has run, wherever it was put.

    It drained the FIFO's queue 0 and answered 0 whatever had become of the
    block, which was a wait when every queued block ran on one context. A
    block on a queue with a thread of its own was not waited for at all. Now
    the block is looked for wherever a submitted block can be -- the FIFO,
    out on a thread that has not ended, inside callGuestBlock, behind a
    group's notify -- and the wait answers 0 once it is in none of them, and
    49 (KERN_OPERATION_TIMED_OUT) past its deadline, at once for
    DISPATCH_TIME_NOW. A guest thread is put back to try the trap again, as at
    a semaphore; the main context waits where it is (waitOnMain), for ten
    seconds at most where the guest set no deadline. A block never submitted is
    still done at once, because one the guest called itself cannot be told
    from it.

    **m32run --setwaitname** holds a block open on a serial queue of its own
    (its invoke is pthread_mutex_lock on a mutex the probe holds) and waits
    for it from a thread and from the main context. Against the old answer
    every wait came back at once with 0.
    """
    print("\na block wait waits for the block")
    src = read_source("core/src/bridge/objc_bridge.mm")
    wait = src[src.index('        if (sym == "_dispatch_block_wait") {'):]
    wait = wait[:wait.index('        if (sym == "_dispatch_group_wait") {')]
    check("done once it is owed nowhere, timed out at once for NOW, put back on a thread, waited for on main",
          (wait.index("if (!blockStillOwed(block)) return answer(0);")
           < wait.index("if (when == kNow) return answer(kTimedOut);")
           < wait.index("if (GuestThread* t = current_thread_) {")
           < wait.index('if (waitOnMain(interpreter, "a block", block, deadline,'),
           "t->wait_block_deadline = deadline;" in wait, "runQueue(0);" in wait),
          (True, True, True))
    owed = src[src.index("bool ObjCBridge::blockStillOwed(uint32_t block) {"):]
    owed = owed[:owed.index("\n}\n")]
    check("owed: on the FIFO, out on a thread not yet done, being run, or behind a group's notify",
          ("for (const QueuedBlock& b : queued_blocks_)" in owed,
           "if (out.block == block && !guestThreadDone(out)) return true;" in owed,
           "if (blocks_running_.count(block)) return true;" in owed,
           "for (const GroupWaiter& w : waiting)" in owed),
          (True, True, True, True))
    run = src[src.index("void ObjCBridge::callGuestBlock(uint32_t queue, uint32_t block, uint32_t group) {"):]
    run = run[:run.index("\n}\n")]
    check("callGuestBlock says what it is running for as long as it runs it",
          run.index("++blocks_running_[block];") < run.index("if (!callGuest(invoke, {block}, {}, nullptr, &why)) {")
          < run.index("blocks_running_.erase(running);"), True)
    if not PRIMARY_IMAGE.exists():
        check("the probe's app is staged", False, True)
        return
    on = _set_wait_name_lines()
    check("a thread waits for a block out on a thread until it ends; NOW and a deadline time out",
          (on.get("a thread's wait for a block out on a thread"), on.get("...and with DISPATCH_TIME_NOW"),
           on.get("...and with 100 ms")),
          ("waited, 0", "49", "49, after them"))
    check("the main context waits for it too, times out at a deadline, and gives up at its bound",
          (on.get("the main context's wait for a block out on a thread"),
           on.get("...one that does not end, with 50 ms"), on.get("...and with none")),
          ("waited, 0", "49", "0, at its bound"))
    check("a block that has finished, and one never submitted, are done at once",
          (on.get("a block that has finished"), on.get("a block never submitted")), ("0, at once", "0, at once"))


@tier("mac")
def check_a_wait_lasts_until_the_work_is_done() -> None:
    """A wait for another thread's work ends when the work does, on the main context too.

    dispatch_group_wait drained the FIFO and answered whether that had
    emptied the group: "timed out", at once, for a block out on a thread of
    its own, however long the caller had said it would wait. The main
    context's wait on a semaphore gave up after a quarter of a second (a
    dispatch one), fifty milliseconds (a Mach one) or four thousand looks (a
    POSIX one), and the guest went on to use what was not there yet. The
    bounds were from when the guest's threads ran only inside those loops.

    All of them, dispatch_block_wait and dispatch_once are one wait now
    (waitOnMain): until the thing is done or the guest's own deadline, and for
    ten seconds where it set none, said in the log. And a group counts what
    was submitted to it: it was looked up by the block, so a block submitted
    to a group twice left it once and the group was never empty again.

    **m32run --mainwaits** makes each wait while another thread needs 600 ms,
    from the main context and from a thread.
    """
    print("\na wait lasts until the work is done")
    src = read_source("core/src/bridge/objc_bridge.mm")
    wait = src[src.index("bool ObjCBridge::waitOnMain("):]
    wait = wait[:wait.index("\n}\n")]
    check("between two looks the main context runs the sends made on it, parks for a collector and pumps",
          ("runPendingMainHops();" in wait, "parkMainContext(interpreter);" in wait,
           "pumpThreads();" in wait, "reapThreadedQueues();" in wait), (True,) * 4)
    check("...ending with the session, and at ten seconds where the guest set no deadline",
          ("if (stop_threads_.load(std::memory_order_relaxed) || goodbyeOverran()) break;" in wait,
           "began >= kMainWaitGiveUp" in wait,
           "constexpr double kMainWaitGiveUp = 10.0;" in read_source("core/include/ios32/objc_bridge.h")),
          (True, True, True))
    check("six waits are that one", src.count("waitOnMain(interpreter, "), 6)
    with tempfile.TemporaryDirectory() as tmp:
        image = asm_image(Path(tmp), "    .globl _f\n_f:  bx lr\n")
        said = _image_probe_lines(image, "--mainwaits", "waits for another thread's work")
    for who in ("the main thread", "another"):
        check(f"{who}: a group's wait lasts until its block has run, and its deadlines are kept",
              said.get(f"dispatch_group_wait for ever, {who}"),
              "waited, 0; now 49; in 100 ms 49 in its time; empty 0")
        check("...and a block submitted twice, and to a second group, leaves each as often",
              said.get(f"one block in a group twice and in another, {who}"), "0, 0")
        check("...a dispatch semaphore's until the post, which it takes, and nothing is owed after it",
              said.get(f"dispatch_semaphore_wait for ever, {who}"),
              "waited, 0; then now 49; after a signal 0")
        check("...a Mach semaphore's too, and a timed one ends in its time",
              (said.get(f"semaphore_wait, {who}"), said.get(f"semaphore_timedwait of 200 ms, {who}")),
              ("waited, 0", "in its time, 49"))
        check("...and a POSIX one's", said.get(f"sem_wait, {who}"), "waited, 0")


@tier("local")
def check_each_thread_has_a_name_of_its_own() -> None:
    """pthread_setname_np names the calling thread and pthread_getname_np reads the thread it is given.

    There was one name for the whole process: getname answered the last name
    anybody had set, on any thread, written when the guest's threads took
    turns on one context. Now each context keeps its own -- a thread's in its
    GuestThread, cleared when a new thread has the slot, the main context's
    beside it -- read by the pthread_t pthread_self answers; one that names no
    context reads "" as every thread read before any name was set; and a name
    is kept to the 63 bytes a device keeps. A guest thread with a host thread
    of its own names that host thread too.

    **m32run --setwaitname** has the main context and two threads of their own
    name themselves and read each other's. Against the old answer every one
    read the last name set.
    """
    print("\neach thread has a name of its own")
    libc = read_source("core/src/bridge/libc_bridge.mm")
    names = libc[libc.index('    if (sym == "_pthread_setname_np" || sym == "_pthread_getname_np") {'):]
    names = names[:names.index("    }  // and on into case 298")]
    check("LibcBridge asks the ObjC bridge, which knows which context is calling",
          ("objc.setThreadName(name);" in names, "objc.threadName(thread)" in names, "threadname" in names,
           "if (name.size() > kNameMax) name.resize(kNameMax);" in names),
          (True, True, False, True))
    src = read_source("core/src/bridge/objc_bridge.mm")
    setter = src[src.index("void ObjCBridge::setThreadName(const std::string& name) {"):]
    setter = setter[:setter.index("\n}\n")]
    check("a hosted thread names its own host thread too, and no other",
          "if (t->hosted && !t->adopted && t->host_thread == self) pthread_setname_np(name.c_str());" in setter,
          True)
    adopt = src[src.index("uint32_t ObjCBridge::adoptGuestContext("):]
    adopt = adopt[:adopt.index("\n}\n")]
    check("a context lent to a callback starts with no name", "t.name.clear();" in adopt, True)
    if not PRIMARY_IMAGE.exists():
        check("the probe's app is staged", False, True)
        return
    on = _set_wait_name_lines()
    check("each context reads its own name and the others', whoever asks",
          (on.get("a name before any is set"), on.get("the main context's, read by itself"),
           on.get("a thread's, read by the main context"), on.get("another thread's, read by the main context"),
           on.get("a thread's own, read by itself"), on.get("the main context's, read by a thread")),
          ("''", "'the main one'", "'worker a'", "'worker b'", "'worker a'", "'the main one'"))
    check("a pthread_t that names no thread reads as unnamed, and a long name is kept to 63 bytes",
          (on.get("a pthread_t that names no thread"), on.get("a name longer than a device keeps")),
          ("''", "63 bytes kept"))


@tier("local")
def check_a_thread_the_guest_did_not_make_keeps_its_word() -> None:
    """A guest's thread class reads its ivars off the main thread's NSThread, and finds them.

    +[NSThread currentThread] answers the framework's own NSThread on the main
    thread, and an engine can keep each thread's context in an ivar of its
    NSThread subclass whichever thread it is on: it writes the main thread's
    there at launch and reads the current thread's back at every switch. On a
    device the word lands in the slack of the object's allocation. A handle
    has the next handle's word behind it, so what came back was a class; the
    engine walked the handle table as that thread's list, round the
    metaclasses, until the step limit ended the launch with the engine's one
    mutex held, and its threads then waited for that mutex for good.

    A thread object the guest did not make is a shell with room for the
    guest's largest thread class, where the guest has one with ivars -- as a
    managed object of a guest class is one, for the same reason. **m32run
    --threadshell** writes the word and makes sixty-four objects before it
    reads it; IOS32_THREAD_SHELL=0 is the arm that reads something else.
    """
    print("\na thread the guest did not make keeps the word its class put there")
    src = read_source("core/src/bridge/objc_bridge.mm")
    room = src[src.index("uint32_t ObjCBridge::plainThreadShellBytes(const void* cls) const {"):]
    room = room[:room.index("\n}\n")]
    check("only NSThread and what the framework keeps below it, never a class of the guest's",
          (room.index("if (isSynthesisedClass((const void*)k)) return 0;")
           < room.index("if (k == thread) return guest_thread_bytes_;"),
           room.rstrip().endswith("return 0;")),
          (True, True))
    check("...and only for a guest with a thread class that declares something",
          ("if (!classDescendsFrom(own, thread)) continue;" in room,
           "free(class_copyIvarList((Class)own, &declared));" in room,
           "if (declared) most = std::max(most, class_getInstanceSize((Class)own));" in room),
          (True, True, True))
    check("...read again only when the guest has more classes than it had, and asked first",
          room.index("if (guest_thread_classes_seen_ != synthesised_classes_.size()) {")
          < room.index("if (!guest_thread_bytes_) return 0;")
          < room.index("for (Class k = (Class)cls; k; k = class_getSuperclass(k)) {"), True)
    check("...and again when a class made at run time is given an ivar or a superclass",
          src.count("guest_thread_classes_seen_ = SIZE_MAX;"), 2)
    give = src[src.index("uint32_t ObjCBridge::handleFor(void* obj) {"):]
    give = give[:give.index("\n}\n")]
    check("such an object is given a shell, after the table has been asked for a handle",
          (give.index("auto it = handles_.find(obj);")
           < give.index("(object_shells_.count(obj) || plainThreadShellBytes(obj_class))) {"),
           "if (!swift_present_ && obj_class &&\n"
           "        (object_shells_.count(obj) || plainThreadShellBytes(obj_class))) {\n"
           "        if (uint32_t shell = guestShellFor(obj)) return shell;" in give),
          (True, True))
    shell = src[src.index("uint32_t ObjCBridge::guestShellFor(void* obj) {"):]
    shell = shell[:shell.index("\n}\n")]
    check("...with the guest's class's room and not NSThread's",
          shell.index("bytes = memory_.read<uint32_t>(isa + 28);")
          < shell.index("bytes = std::max(bytes, plainThreadShellBytes(cls));")
          < shell.index("const uint32_t shell = allocGuest(bytes);"), True)
    if not PRIMARY_IMAGE.exists():
        check("the probe's app is staged", False, True)
        return
    title = "a word kept in a thread the guest did not make"
    on = _probe_lines("--threadshell", title, {})
    off = _probe_lines("--threadshell", title, {"IOS32_THREAD_SHELL": "0"})
    check("the two arms are the two asked, and the class has its ivar in both",
          (on.get("such a thread has room"), off.get("such a thread has room"),
           on.get("the class has an ivar"), off.get("the class has an ivar")),
          ("yes", "no", "yes", "yes"))
    check("a guest with no thread class is given a handle for a thread, as it was",
          (on.get("with no thread class yet"), off.get("with no thread class yet")),
          ("a handle", "a handle"))
    check("with one, the main thread's object is a block of the guest's, the same each time",
          (on.get("the main thread's object"), on.get("asked again")),
          ("a block of the guest's", "the same"))
    check("...the word its class's ivar put there is read back after 64 more objects",
          on.get("the word, read back"), "as written")
    check("...and it is still the thread: the host's object, and it answers -isMainThread",
          on.get("it is still the thread"), "yes")
    check("an instance of the guest's own class is the guest's block, as it was",
          (on.get("an instance of the class"), off.get("an instance of the class")),
          ("a block of the guest's", "a block of the guest's"))
    check("another thread the guest did not make has a block of its own, and reads zero",
          (on.get("another such thread's"), on.get("...and its word")),
          ("a block of the guest's", "zero"))
    check("with IOS32_THREAD_SHELL=0 the object is a handle and the word is another's",
          (off.get("the main thread's object"), off.get("asked again"),
           off.get("the word, read back"), off.get("another such thread's")),
          ("a handle", "the same", "something else", "a handle"))


@tier("local")
def check_a_turn_lent_from_inside_a_pump_comes_back() -> None:
    """A turn lent from inside a pump is given back by whoever took it.

    The main context runs the guest's queue callbacks from its audio pump, and
    a callback may make a call that lends the turn -- AudioQueueStop does. One
    engine's game loop is the body of a thread of its own and never waits
    while the app is active, so the offer its slices make is the only point
    at which it gives a turn back. The offer refused while a pump was running
    anywhere in the process, and the pump that was running was the one the
    main thread was waiting inside: the loop kept the turn for good, the main
    thread never came back to its run loop, and every touch after the first
    button sound went nowhere.

    A pump is marked twice now. The latch is the process's and keeps a second
    pump from starting on any thread; the count is the thread's, and is what
    an offer reads. **m32run --pumplend** lends the turn from inside a pump to
    a holder that only offers; IOS32_PUMP_HERE=0 is the arm in which it does
    not come back.
    """
    print("\na turn lent from inside a pump comes back")
    src = read_source("core/src/bridge/objc_bridge.mm")
    offer = src[src.index("bool ObjCBridge::offerGuestTurn(bool pump) {"):]
    offer = offer[:offer.index("\n}\n")]
    check("the offer refuses on a pump of its own thread, and on the latch only when asked to",
          ("if (pumps_here_ > 0 || (!pumpHereOnly() && (pumping_ || pumping_audio_))) {"
           in offer,
           "if (pumping_ || pumping_audio_) {" in offer),
          (True, False))
    # The latch is still what a second pump is refused on, on any thread, and
    # it is set in one place for each kind.
    audio = src[src.index("template <typename F> bool ObjCBridge::asAudioPump(F&& body) {"):]
    audio = audio[:audio.index("\n}\n")]
    check("the audio pump is latched in one place, and counted on its thread there",
          (src.count("pumping_audio_.exchange(true"),
           len(re.findall(r"pumping_audio_ = true|pumping_audio_\.store\(true", src)),
           "if (pumping_audio_.exchange(true, std::memory_order_acq_rel)) return false;"
           in audio,
           "PumpHere here;" in audio,
           src.count("audio_.pumpRender(*this, memory_, libc_.heap());")),
          (1, 0, True, True, 1))
    threads = src[src.index("void ObjCBridge::pumpThreads(bool paced, bool main_too) {"):]
    threads = threads[:threads.index("\n}\n")]
    check("pumpThreads still declines on its latch, and counts itself on its thread",
          ("if (shut_down_ || died_ || pumping_) return;" in threads,
           src.count("pumping_ = true;"),
           threads.index("pumping_ = true;") < threads.index("std::optional<PumpHere> pump_here(std::in_place);")
           < threads.index("pumpDispatchSources();"),
           threads.count("pumping_ = false;")),
          (True, 1, True, 1))
    # Every guest thread runs on a host thread of its own (the cooperative scheduler that took a bite of each in
    # turn from here went in 2026-12), so what a pump does is the guest work that is not a thread.
    check("...paces itself, then does the four kinds of work that are not a thread and makes its report, in that "
          "order, and has the main queue's blocks run once it is over",
          (0 <= threads.find("if (shut_down_ || died_ || pumping_) return;")
           < threads.find("if (paced && now - last_pump_time_ < kPumpInterval) return;")
           < threads.find("pumping_ = true;")
           < threads.find("pumpDispatchSources();")
           < threads.find("runQueuedBlocks();")
           < threads.find("runHostWork();")
           < threads.find("deliverCameraFrame();")
           < threads.find("if (report) {")
           < threads.find("pump_here.reset();")
           < threads.find("pumping_ = false;")
           < threads.find("if (main_too) runQueuedBlocks(false, true);")),
          True)
    idle = src[src.index("void ObjCBridge::idlePump() {"):]
    idle = idle[:idle.index("\n}\n")]
    check("...and the idle pump is that pump, asked twice", idle.count("pumpThreads(false, main_too);"), 2)
    head = read_source("core/include/ios32/objc_bridge.h")
    check("the latches are atomics and the count is the thread's",
          ("std::atomic<bool> pumping_{false};" in head,
           "std::atomic<bool> pumping_audio_{false};" in head,
           "static thread_local int pumps_here_;" in head),
          (True, True, True))
    # What a loan takes off the record it puts back, so that a stall report
    # names whoever has the turn and not whoever last took it by name.
    lend = src[src.index("ObjCBridge::LentTurn ObjCBridge::lendGuestTurn() {"):]
    lend = lend[:lend.index("\n}\n")]
    regain = src[src.index("void ObjCBridge::regainGuestTurn(LentTurn held) {"):]
    regain = regain[:regain.index("\n}\n")]
    check("a loan takes the holder's name off the record, and the regain puts it back",
          ("held.holder = turn_holder_.exchange(nullptr, std::memory_order_relaxed);" in lend,
           "turn_holder_.store(held.holder, std::memory_order_relaxed);" in regain,
           regain.index("noteTurnOwner();")
           < regain.index("turn_holder_.store(held.holder, std::memory_order_relaxed);")),
          (True, True, True))
    check("...and a regain from inside a pump that does not end says so",
          ("if (pumps_here_ == 0) {" in regain,
           "turn_free_.wait_for(guest_lock_," in regain,
           "a turn lent from inside a pump has not come back" in regain),
          (True, True, True))
    if not PRIMARY_IMAGE.exists():
        check("the probe's app is staged", False, True)
        return
    title = "a turn lent from inside a pump"
    on = _probe_lines("--pumplend", title, {})
    off = _probe_lines("--pumplend", title, {"IOS32_PUMP_HERE": "0"})
    check("the two arms are the two asked",
          (on.get("an offer asks this thread"), off.get("an offer asks this thread")),
          ("yes", "no"))
    check("the pump ran and the holder took the loan, in both",
          (on.get("the pump ran what was asked"), on.get("the holder took the loan"),
           off.get("the pump ran what was asked"), off.get("the holder took the loan")),
          ("yes", "yes", "yes", "yes"))
    check("a turn lent from inside a pump comes back, with no offer refused as mid-pump",
          (on.get("lent in a pump, came back"), on.get("...refused as mid-pump")),
          ("yes", "none"))
    check("...an offer from inside this thread's own pump is still refused",
          on.get("its own pump's offer"), "refused")
    check("...and outside the pump the same offer hands the turn over and gets it back",
          on.get("outside the pump"), "handed over")
    check("with IOS32_PUMP_HERE=0 it does not come back, and the offers are refused as mid-pump",
          (off.get("lent in a pump, came back"), off.get("...refused as mid-pump"),
           off.get("its own pump's offer")),
          ("no", "some", "refused"))


@tier("local")
def check_a_holder_whose_calls_are_slow_lends_the_turn() -> None:
    """A guest call offers its turn at any trap once a waiter has waited 4 ms.

    A game built its shaders on a thread of its own while the main thread
    showed its opening film. Each call was the host's compiler, so the thread
    made two thousand a second and hardly a step between them: the 4096th trap
    and the end of a slice, the two places a call offers its turn, came round
    once in eight seconds. The main thread waited its two for a touch and was
    refused, and what came after was refused at once -- the film's end among
    it, a notification that is posted once. The game stood behind the film's
    last picture until it was closed.

    **m32run --slowcalls** is that thread: a loop of one message that takes the
    host fifteen milliseconds.
    """
    print("\na holder whose calls are slow lends the turn")
    src = read_source("core/src/bridge/objc_bridge.mm")
    check("the offer at a trap is made by the count, or once it is overdue",
          "((++dispatch_traps & (kDispatchPump - 1)) == 0 || turnOfferIsOverdue())" in src,
          True)
    if not PRIMARY_IMAGE.exists():
        check("the probe's app is staged", False, True)
        return
    title = "a holder whose every call is the host's work"
    on = _probe_lines("--slowcalls", title, {})
    off = _probe_lines("--slowcalls", title, {"IOS32_NOTRAPOFFER": "1"})
    check("the main thread is let in between two calls",
          (on.get("the holder was sending"), on.get("the main thread got in"),
           on.get("...within five sends"), on.get("the holder's call ended")),
          ("yes", "yes", "yes", "well"))
    check("with IOS32_NOTRAPOFFER=1 it waits its second and is refused",
          (off.get("the holder was sending"), off.get("the main thread got in"),
           off.get("the holder's call ended")),
          ("yes", "no", "well"))


@tier("local")
def check_a_framework_call_that_waits_is_made_outside_the_bridge() -> None:
    """A generated forward makes its SDK call outside the bridge's section.

    A guest can write a request to a stream it has just opened, from a
    thread of its own. The write waits inside CoreFoundation for the connection, and
    the generated forward made it holding the section and the turn. The guest
    had also replaced -objectAtIndex: of the framework's array, and the
    threads that open a connection -- the socket manager, the connection
    queue -- each called it and stood in enterBridge, which has no bound,
    behind the writer that was waiting for them.

    With the write made outside, the same guest stopped in the close of the
    stream's read side: a close takes the socket off its run loop and waits
    for the lock the socket manager's thread holds, and that thread was
    waiting to enter the bridge. Which call of a stream, a
    socket, a host or a net service takes which lock is the framework's
    business, so the rule is the family and not a list.

    A function whose name begins with one of the generator's OUTSIDE prefixes
    makes its SDK call outside the section, and with the turn lent, as a send
    that waits does, unless it makes the object or reads one word of it; so
    does one listed in WAITS. What reads the guest's words and writes the
    answer is left inside. cg_bridge/network.mm, which answers the read side,
    the hosts and the net services by hand, makes every such call through the
    same door. The rest are made inside as they were: leaving the section is
    a mutex round trip. **m32run --streamwait** makes a write that has to
    wait for its reader and asks whether a framework thread gets in meanwhile,
    and **m32run --streamfamily** asks it of every other call of a stream and
    of a socket's invalidation, each stopped at a gate as it would be at a
    lock; IOS32_GEN_SECTION=1 is the arm in which it does not.
    """
    print("\na framework call that waits is made outside the bridge")
    head = read_source("core/include/ios32/generated_marshal.h")
    outside = head[head.index("Ret callOutside(Frame& f, Ret (*fn)(Ps...), Arguments<Ps...>& args, "):]
    outside = outside[outside.index("{\n") + 2:outside.index("\n}\n")]
    check("a call of a family is made through the one door, and no other call is",
          [line.strip() for line in outside.splitlines()],
          ["if (!f.outside()) return fn(get<I>(args)...);",
           "const OutsideTheBridge out(f.objc(), f.waits());", "return fn(get<I>(args)...);"])
    door = read_source("core/include/ios32/objc_bridge.h")
    door = door[door.index("class OutsideTheBridge {"):]
    by_hand = door[door.index("decltype(auto) callOutsideTheBridge(ObjCBridge& bridge, bool waits,"):]
    by_hand = by_hand[by_hand.index("{\n") + 2:by_hand.index("\n}\n")]
    door = door[:door.index("\n};\n")]
    # Members end in the order opposite to the one they are declared in.
    check("the door gives the section up, and the turn first where the call waits",
          (door.index("if (callsInsideTheSection()) return;")
           < door.index("if (waits) lent_.emplace(bridge);") < door.index("out_.emplace(bridge);"),
           door.index("std::optional<LentGuestTurn> lent_;") < door.index("std::optional<HostCall> out_;"),
           [line.strip() for line in by_hand.splitlines()]),
          (True, True, ["const OutsideTheBridge out(bridge, waits);", "return call();"]))
    # Every SDK call a generated forward makes goes through it: the two in
    # callOutside itself are the only bare ones left.
    check("no generated forward calls the SDK any other way",
          (head.count("fn(get<I>(args)...)"), head.count("detail::callOutside(f, fn, args, ")),
          (2, 5))
    # What is written back is written with the section held again: after the
    # call's own statement, which is where the scope inside callOutside ends.
    invoke = head[head.index("void invoke(Ret (*fn)(Ps...), Frame& f) {"):]
    invoke = invoke[:invoke.index("\n}\n")]
    check("the slots and copies are flushed after the call has come back inside",
          (invoke.count("detail::callOutside(f, fn, args, "), invoke.count("f.flushMirrors();"),
           all(invoke.index("f.flushSlots();", at) > at
               for at in [m.start() for m in re.finditer(r"detail::callOutside\(f, fn, args, ",
                                                         invoke)])),
          (3, 3, True))
    # Written back with the guest's map asked about again: the call ran
    # outside the section, where another thread may have changed it.
    check("...and each asks again whether the guest still has the memory",
          ("detail::Writer back(f, out.base());" in invoke,
           "if (count && (fr.memory().regionEnd(guest) < static_cast<uint64_t>(guest) + span ||"
           in head,
           "memory_.regionEnd(at) >= static_cast<uint64_t>(at) + 4) {" in head),
          (True, True, True))
    said = {}
    for kind, says in (("WAITS", "f.waitsForAnotherThread();"),
                       ("OUTSIDE", "f.madeOutsideTheSection();")):
        macro = head[head.index(f"#define IOS32_GEN_{kind}(fn, ...)"):]
        macro = macro[:macro.index("\n\n")]
        said[kind] = says in macro and macro.index(says) < macro.index("::ios32::gen::invoke<")
    check("a function of a family, and one that waits, says so before the call",
          (said, "void waitsForAnotherThread() { outside_ = waits_ = true; }" in head,
           "void madeOutsideTheSection() { outside_ = true; }" in head),
          ({"WAITS": True, "OUTSIDE": True}, True, True))

    # The generator's rule, read out of it and asked of what it emitted.
    gen = read_source("core/src/bridge/generated_bridges.mm")
    tool = read_source("tools/generate_bridges.py")

    def names_in(start: str, close: str) -> list[str]:
        body = tool[tool.index(start):]
        return re.findall(r'"(\w+)"', re.sub(r'": "[^"]*"', '"', body[:body.index(close)]))
    families = tuple(names_in("\nOUTSIDE = (", ")\n"))
    listed = names_in("\nWAITS = {", "\n}\n")
    at_once = set(names_in("\nAT_ONCE = {", "\n}\n"))
    check("the families are streams, sockets, hosts and net services",
          sorted(families),
          ["CFHost", "CFNetService", "CFNetServiceBrowser", "CFNetServiceMonitor",
           "CFReadStream", "CFSocket", "CFStream", "CFWriteStream"])

    def waits(name: str) -> bool:
        if name in listed:
            return True
        if not name.startswith(families) or name in at_once or name.endswith("GetTypeID"):
            return False
        rest = name[max(len(f) for f in families if name.startswith(f)):]
        return not rest.startswith("Create")
    emitted = dict((name, kind) for kind, name in
                   re.findall(r"^IOS32_GEN(|_AS|_CB|_WAITS|_OUTSIDE)\((\w+),", gen, re.M))
    of_a_family = [n for n in emitted if n.startswith(families)]
    check("every generated call of a family is made outside the section",
          (len(of_a_family) > 40,
           [n for n in of_a_family if emitted[n] not in ("_WAITS", "_OUTSIDE")]),
          (True, []))
    check("...with the turn lent unless it makes the object or reads one word of it",
          ([n for n in emitted if (emitted[n] == "_WAITS") != waits(n)],
           [n for n in emitted if (emitted[n] == "_OUTSIDE")
            != (n.startswith(families) and not waits(n))],
           [n for n in at_once if emitted.get(n) != "_OUTSIDE"]),
          ([], [], []))
    check("...so a close, an open, a property and a connection lend it, and a create does not",
          [emitted.get(n) for n in ("CFWriteStreamWrite", "CFWriteStreamClose", "CFWriteStreamOpen",
                                    "CFWriteStreamCopyProperty", "CFWriteStreamScheduleWithRunLoop",
                                    "CFSocketSetAddress", "CFSocketConnectToAddress",
                                    "CFMessagePortSendRequest", "CFStreamCreateBoundPair",
                                    "CFWriteStreamGetTypeID", "CFSocketGetNative")],
          ["_WAITS"] * 8 + ["_OUTSIDE"] * 3)
    check("...and the generator refuses one that also takes a callback, whose thunk runs inside",
          'raise SystemExit(f"{e[\'name\']}: a callback and a call made outside")' in tool, True)

    # The hand-written half: every framework call of a family in
    # cg_bridge/network.mm is the body of a `waiting` or an `outside`, which
    # are that door with and without the turn lent.
    net = read_source("core/src/bridge/cg_bridge.mm")
    net = net[net.index("bool CgBridge::network(const std::string& sym_name,"):]
    net = net[:net.index("\n    return false;\n}\n")]
    check("the hand-written bridges have the same two ways out",
          ("auto waiting = [&](auto&& call) -> decltype(auto) {\n"
           "        return callOutsideTheBridge(objc, true, call);" in net,
           "auto outside = [&](auto&& call) -> decltype(auto) {\n"
           "        return callOutsideTheBridge(objc, false, call);" in net),
          (True, True))
    code = re.sub(r"//[^\n]*", lambda m: " " * len(m.group(0)), net)
    spans = {"waiting": [], "outside": []}
    for m in re.finditer(r"\b(waiting|outside)\(\s*\[&\]", code):
        depth, at = 0, m.end(1)
        while True:
            depth += {"(": 1, ")": -1}.get(code[at], 0)
            at += 1
            if depth == 0:
                break
        spans[m.group(1)].append((m.start(), at))
    how = {}
    for m in re.finditer(r"(?<![\w\"])((?:CFReadStream|CFWriteStream|CFStream|CFHost|CFNetService)"
                         r"\w+)\(", code):
        name = m.group(1)
        if name.endswith("GetTypeID"):
            continue
        way = next((w for w, ranges in spans.items()
                    if any(a <= m.start() < b for a, b in ranges)), "inside")
        how.setdefault(name, set()).add(way)
    # A stream over bytes the guest keeps is made in another file and shares
    # nothing with a thread; everything here goes through the door.
    check("every stream, host and net service call written by hand is made outside",
          (len(how) > 50, sorted(n for n, ways in how.items() if "inside" in ways)),
          (True, []))
    check("...with the turn lent unless it makes the object",
          (sorted(n for n, ways in how.items() if ("waiting" in ways) != waits(n)),
           sorted(n for n, ways in how.items() if len(ways) != 1)),
          ([], []))
    check("...the close and the open among them, and no read keeps the turn for bytes at hand",
          (how.get("CFReadStreamClose"), how.get("CFReadStreamOpen"), how.get("CFReadStreamRead"),
           how.get("CFHostStartInfoResolution"), how.get("CFNetServiceResolveWithTimeout"),
           "if (CFReadStreamHasBytesAvailable(rs)) {" in net),
          ({"waiting"}, {"waiting"}, {"waiting"}, {"waiting"}, {"waiting"}, False))
    check("the switch is in docs/debugging.md",
          "`IOS32_GEN_SECTION=1`" in read_source("docs/debugging.md"), True)
    turn = read_source("core/src/bridge/objc_bridge.mm")
    enter = turn[turn.index("bool ObjCBridge::enterBridge() {"):]
    enter = enter[:enter.index("\n}\n")]
    check("a wait to enter the bridge names the last import trap",
          ("the last import trap was %s," in enter,
           "last_trap_import_.load(std::memory_order_relaxed)" in enter),
          (True, True))
    if not PRIMARY_IMAGE.exists():
        check("the probe's app is staged", False, True)
        return
    title = "a framework call that waits, made from the guest"
    on = _probe_lines("--streamwait", title, {})
    off = _probe_lines("--streamwait", title, {"IOS32_GEN_SECTION": "1"})
    check("the two arms are the two asked",
          (on.get("the SDK call is made"), off.get("the SDK call is made")),
          ("outside the section", "inside the section"))
    check("the write had to wait, in both",
          (on.get("the pair's buffer was full"), off.get("the pair's buffer was full")),
          ("yes", "yes"))
    check("a framework thread gets into the bridge while the write waits",
          (on.get("a framework thread got in"), on.get("...in a tenth of a second")),
          ("while the write waited", "yes"))
    check("...and the write is answered by what that thread then did",
          (on.get("the write answered"), on.get("drained by the watchdog")),
          ("16", "no"))
    check("with IOS32_GEN_SECTION=1 it is shut out until the write is over",
          (off.get("a framework thread got in"), off.get("...in a tenth of a second"),
           off.get("drained by the watchdog"), off.get("the write answered")),
          ("only after the write", "no", "yes", "16"))

    # The rest of the family, each call stopped at a gate as at a lock.
    title = "a stream's and a socket's calls, made from the guest"
    on = _probe_lines("--streamfamily", title, {}, widest=37)
    off = _probe_lines("--streamfamily", title, {"IOS32_GEN_SECTION": "1"}, widest=37)
    asked = sorted(k for k in on if k.startswith("CF"))
    by_hand = [k for k in asked if k.startswith("CFReadStream")]
    check("the two arms are the two asked, of the same calls",
          (on.get("the SDK call is made"), off.get("the SDK call is made"),
           sorted(k for k in off if k.startswith("CF")) == asked),
          ("outside the section", "inside the section", True))
    check("a close, an open, a property and a schedule are asked on both sides, and a socket",
          (len(by_hand), len(asked) - len(by_hand),
           [k for k in ("CFReadStreamClose", "CFReadStreamOpen", "CFReadStreamCopyProperty",
                        "CFReadStreamSetProperty", "CFReadStreamScheduleWithRunLoop",
                        "CFReadStreamUnscheduleFromRunLoop", "CFReadStreamGetStatus",
                        "CFReadStreamHasBytesAvailable", "CFWriteStreamClose",
                        "CFWriteStreamOpen", "CFWriteStreamCopyProperty",
                        "CFWriteStreamSetProperty", "CFWriteStreamScheduleWithRunLoop",
                        "CFWriteStreamUnscheduleFromRunLoop", "CFWriteStreamGetStatus",
                        "CFWriteStreamCanAcceptBytes", "CFSocketInvalidate")
            if k not in asked]),
          (10, 11, []))
    check("every one of them lets a framework thread in while it waits",
          ([k for k in asked if on[k] != "let a framework thread in"],
           on.get("calls that let it in")),
          ([], f"{len(asked)} of {len(asked)}"))
    check("with IOS32_GEN_SECTION=1 every one of them shuts it out",
          ([k for k in asked if off[k] != "shut it out"], off.get("calls that let it in")),
          ([], f"0 of {len(asked)}"))


@tier("anywhere")
def check_a_draw_callback_on_its_own_thread_sends_in_place() -> None:
    """Inside a draw callback a thread runs itself, UIKit sends are made in place.

    A game draws its board with Core Graphics by sending -display to a layer
    from a thread of its own. Core Animation calls -drawLayer:inContext: back
    on that thread, and the guest's method asks its window for -bounds. A
    UIKit send from a thread that is not the main one is carried to the main
    thread -- which was in its own transaction's commit, waiting for what
    Core Animation holds while the game's thread draws that very layer. So
    the send waited for a thread that was waiting for its sender: "8 s
    waiting for the main thread to take a UI send", then "did not take a UI
    send in 10 s", after which runOnMainThread makes the send where it is.
    Eight times in a minute and a half. On the device -bounds answered on the
    calling thread.

    A thread-local depth is raised around the guest's method for the four
    draw callbacks when the trampoline is entered off the main thread, and
    the three places that carry a send to the main thread read it.
    IOS32_DRAW_SENDS_IN_PLACE=0 carries them again. The conditions are
    UIKit's and are not compiled on the host the suite runs on, so this reads
    the source.
    """
    print("\na draw callback on a thread of its own sends in place")
    src = read_source("core/src/bridge/objc_bridge.mm")
    sel = src[src.index("static bool drawCallbackSelector(const char* sel) {"):]
    sel = sel[:sel.index("\n}\n")]
    check("the draw callbacks are the four Core Animation makes",
          sorted(re.findall(r'!strcmp\(sel, "([^"]+)"\)', sel)),
          ["displayLayer:", "drawInContext:", "drawLayer:inContext:", "drawRect:"])
    inside = src[src.index("[[maybe_unused]] static bool insideOwnDrawCallback() {"):]
    inside = inside[:inside.index("\n}\n")]
    check("the depth is the thread's own, and IOS32_DRAW_SENDS_IN_PLACE=0 reads it as zero",
          ("static thread_local uint32_t t_own_draw_callback = 0;" in src,
           'getenv("IOS32_DRAW_SENDS_IN_PLACE")' in inside,
           "return in_place && t_own_draw_callback != 0;" in inside),
          (True, True, True))
    scope = src[src.index("struct OwnDrawCallbackScope {"):]
    scope = scope[:scope.index("\n};\n")]
    check("...raised and lowered by a scope",
          ("if (on) ++t_own_draw_callback;" in scope, "if (on) --t_own_draw_callback;" in scope),
          (True, True))
    tramp = src[src.index("void trampolineCall(ffi_cif* cif, void* ret, void** avalues, Trampoline* t) {"):]
    raised = tramp.index("const OwnDrawCallbackScope own_draw(off_main && !t->block && !t->function &&\n"
                         "                                        drawCallbackSelector(t->selector.c_str()));")
    check("it is raised only off the main thread, for a method, around the guest's run",
          (tramp.index("const bool off_main = ![NSThread isMainThread];") < raised
           < tramp.index("if (!b->callGuest(t->guest_imp, core, stack, &raw, &why)) {"),
           src.count("OwnDrawCallbackScope own_draw(")), (True, 1))
    carried = [m.start() for m in re.finditer(r"mainThreadOnlyReceiver\(receiver\) \|\|", src)]
    reads = [src[max(0, at - 120):at] for at in carried]
    check("each of the three conditions that carry a send to the main thread reads it",
          (len(carried), ["!insideOwnDrawCallback()" in r for r in reads]),
          (3, [True, True, True]))
    # The variadic initialisers (an alert's, a sheet's) are sent with plain
    # objc_msgSend, not through the ffi path, and carry themselves to the main
    # thread the same way when their receiver is a view.
    variadic = src[src.index("// On the main thread, as the ffi path makes every send to a view"):]
    check("...and so does the variadic initialisers' hop",
          "if (![NSThread isMainThread] && !insideOwnDrawCallback() &&\n"
          "                mainThreadOnlyReceiver(receiver)) {" in variadic[:1500], True)
    # The rounded button of an app's day, which this side makes itself.
    rounded = src[src.index('strcmp(sel_name, "buttonWithType:") == 0 && object_isClass(receiver)'):]
    check("...and so does the making of an old rounded button",
          "if (![NSThread isMainThread] && !insideOwnDrawCallback()) {" in rounded[:600], True)
    check("...and nothing else does",
          src.count("insideOwnDrawCallback()"), 6)


@tier("local")
def check_a_unified_thread_state_has_its_header() -> None:
    """thread_get_state answers the unified form to a caller with room for it.

    Flavour 1 has been ARM_UNIFIED_THREAD_STATE since the 64-bit state
    arrived, and the kernels of iOS 8 and later answer a count of
    ARM_UNIFIED_THREAD_STATE_COUNT -- seventy words, the whole of
    arm_unified_thread_state_t -- in that form: a header that says
    ARM_THREAD_STATE32 and seventeen, the registers eight bytes in, the rest
    zero, and seventy for the count. Every question was answered with the
    seventeen words from the front and a count of seventeen. A collector that
    stops its threads by port and knows both forms asks which kernel it is on
    by CoreFoundation's version, which here is the host's and says "8 or
    later"; it asked with seventy, read the stopped thread's r0 where the
    header's flavour is, and aborted on anything but 9 in the middle of its
    first collection.

    The kernel decides by the count alone, so a caller that asks with
    seventeen, or by flavour 9, is answered as it was; and so is one with room
    for more than seventy, which is the 32-bit kernel's rule and what a caller
    from before the form expects. thread_set_state takes the form back.
    **m32run --threadstate** parks a guest thread in a sleep and asks about it
    through dispatch; IOS32_THREAD_STATE_UNIFIED=0 is the arm with no unified
    form.
    """
    print("\na unified thread state has its header")
    libc = read_source("core/src/bridge/libc_bridge.mm")
    get = libc[libc.index('    if (sym == "_thread_get_state") {'):]
    get = get[:get.index('    if (sym == "_thread_set_state") {')]
    check("the form is the count's: seventy words asked with flavour 1, and the switch",
          ("unified_on && flavour == kArmThreadState && room == kUnifiedWords;" in get,
           "constexpr uint32_t kWords = 17, kUnifiedWords = 70;" in get,
           'getenv("IOS32_THREAD_STATE_UNIFIED")' in get), (True, True, True))
    writer = get[get.index("auto writeState = [&](const uint32_t* r, uint32_t cpsr) {"):]
    writer = writer[:writer.index("        };\n")]
    check("one writer: zeroes, the header, the registers behind it, the count",
          (0 < writer.find("memory.write<uint32_t>(out + i * 4, 0);")
           < writer.find("memory.write<uint32_t>(out + 0, kArmThreadState32);")
           < writer.find("memory.write<uint32_t>(out + 4, kWords);")
           < writer.find("at = out + 8;")
           < writer.find("memory.write<uint32_t>(at + i * 4, r[i]);")
           < writer.find("memory.write<uint32_t>(count_at, state_words);")), True)
    check("...used for a thread stopped in an exception and for a parked one",
          (get.count("writeState(stopped.r,"), get.count("writeState(c->r, cpsr);"),
           get.count("memory.write<uint32_t>(out + i * 4, c->r[i]);"),
           get.count("memory.write<uint32_t>(out + i * 4, stopped.r[i]);")),
          (1, 1, 0, 0))
    check("both check the room the form needs",
          ("const uint32_t words = flavour == kArmExceptionState ? kExceptionWords : state_words;"
           in get,
           "!range(out, state_words * 4) || room < kWords" in get), (True, True))
    put = libc[libc.index('    if (sym == "_thread_set_state") {'):]
    put = put[:put.index("\n    }\n")]
    check("thread_set_state reads the registers behind the header of the same form",
          ("unified_on && flavour == kArmThreadState && count == kUnifiedWords;" in put,
           "const uint32_t in = unified ? given + 8 : given;" in put,
           "memory.read<uint32_t>(given) == kArmThreadState64" in put), (True, True, True))
    check("the switch is in docs/debugging.md",
          "`IOS32_THREAD_STATE_UNIFIED=0`" in read_source("docs/debugging.md"), True)
    if not PRIMARY_IMAGE.exists():
        check("the thread-state probe's app is staged", False, True)
        return

    def run(unified: str | None) -> dict[str, str]:
        env = dict(os.environ)
        env.pop("IOS32_THREAD_STATE_UNIFIED", None)
        env["IOS32_MACHTHREADS"] = "1"
        if unified is not None:
            env["IOS32_THREAD_STATE_UNIFIED"] = unified
        r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", "--threadstate"],
                           capture_output=True, text=True, env=env, timeout=120)
        if r.returncode != 0:
            raise SystemExit(f"m32run --threadstate failed:\n{r.stdout}\n{r.stderr}")
        out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
        return dict(re.findall(r"^  ([^:\n]+): (.*)$", out, re.M))

    plain = ("returned 0, count 17, first words {r0}, sp at word 13, cpsr 0x30, "
             "the rest none, past the count untouched")

    def plain_of(got: dict[str, str]) -> str:
        # r0 and r1 of the sleeper, which every plain answer begins with.
        m = re.search(r"first words (0x\w+ \w+),", got.get("flavour 1, room for 17", ""))
        return plain.format(r0=m.group(1) if m else "?")

    on = run(None)
    check("room for 17 is the registers from the front, sp at word 13",
          on.get("flavour 1, room for 17"), plain_of(on))
    check("room for 70 is the unified form: 9 and 17, sp at word 15, the rest zero, count 70",
          on.get("flavour 1, room for 70"),
          "returned 0, count 70, first words 0x9 0x11, sp at word 15, cpsr 0x30, "
          "the rest zero, past the count untouched")
    check("flavour 9 is the registers from the front whatever the room",
          on.get("flavour 9, room for 70"), plain_of(on))
    check("...and so is room for more than the form",
          on.get("flavour 1, room for 144"), plain_of(on))
    check("room for fewer than seventeen is refused, and nothing is written",
          on.get("flavour 1, room for 16"),
          "returned 4, count 16, first words 0xa5a5a5a5 0xa5a5a5a5, sp at word neither, "
          "cpsr 0xa5a5a5a5, the rest none, past the count untouched")
    check("a word set in the unified form is the thread's, and its sp is not the header's",
          on.get("set in the unified form"), "returned 0, r4 is the word written, sp is kept")
    check("...a header that says the 64-bit state is refused",
          on.get("set with a header that says the 64-bit state"), "returned 4")
    check("...and the plain form still sets",
          on.get("...and put back in the plain form"), "r4 is its own again")
    check("the thread went on from its sleep", on.get("the sleeper finished"), "yes")
    off = run("0")
    check("IOS32_THREAD_STATE_UNIFIED=0 answers seventeen words to all of them",
          [off.get(f"flavour {f}, room for {n}") for f, n in ((1, 17), (1, 70), (9, 70), (1, 144))],
          [plain_of(off)] * 4)
    check("...and does not try the form back",
          off.get("set in the unified form"), "not tried, the answer was not in it")


@tier("local")
def check_a_stop_is_bounded_by_its_askers_absence() -> None:
    """A stopped context waits for its resume for as long as its asker is at work.

    thread_suspend has no bound on a device: the thread is stopped until
    thread_resume. The bound a stopped context has here is for what a device
    does not have -- a guest that goes on after the thread that asked for the
    stop has died, where an abort ends one context and not the process -- and
    it ran from the stop: five seconds, and the context let itself go. A
    collector still marking at five seconds, on a large heap or a busy host,
    had its threads start again under it.

    A stopped context records who asked, and a context counts the stops it has
    asked for and not lifted. The bound runs only while the asker is not at
    work: it has ended, it is out of the call it asked in (callGuest puts the
    count back on every way out), or it is itself waiting for a lock, a
    condition or a semaphore. The main context's park keeps a ceiling of
    twelve bounds, because the launcher is behind it.

    **m32run --stopbound** has one guest thread stop another and run on for
    three bounds, and one stop another and end. IOS32_LONGEST_STOP shortens
    the bound for it; IOS32_STOP_WHILE_ASKED=0 is the arm that times the stop.
    """
    print("\na stop is bounded by its asker's absence")
    src = read_source("core/src/bridge/objc_bridge.mm")
    work = src[src.index("bool ObjCBridge::stopAskerAtWork(uint32_t who) {"):]
    work = work[:work.index("\n}\n")]
    check("an asker is at work with stops outstanding, not ended, and not waiting",
          (0 < work.find("if (!stopBoundIsTheAskers() || !who) return false;")
           < work.find("if (who == 1) return main_stops_asked_.load(std::memory_order_acquire) > 0;")
           < work.find("if (a.stops_asked.load(std::memory_order_acquire) == 0) return false;")
           < work.find("if (a.done && !a.adopted) return false;")
           < work.find("return !(a.suspend_parked.load(std::memory_order_acquire) != 0 || a.wait_cond ||\n"
                       "             a.wait_sem || a.wait_mutex);"),
           'getenv("IOS32_STOP_WHILE_ASKED")' in src), (True, True))
    ask = src[src.index("bool ObjCBridge::machThreadSuspend(uint32_t port) {"):]
    ask = ask[:ask.index("\n}\n")]
    check("a stop records who asked, for the main context and for a thread",
          (ask.count("stopsAskedBy(stopAsker()).fetch_add(1, std::memory_order_acq_rel);"),
           "main_stopped_by_.store(stopAsker(), std::memory_order_release);" in ask,
           "t->stopped_by.store(stopAsker(), std::memory_order_release);" in ask),
          (2, True, True))
    lift = src[src.index("void ObjCBridge::machThreadResume(uint32_t port) {"):]
    lift = lift[:lift.index("\n}\n")]
    check("...and a resume takes it off the asker's count",
          ("stopLifted(main_stopped_by_.load(std::memory_order_acquire));" in lift,
           "stopLifted(t->stopped_by.load(std::memory_order_acquire));" in lift), (True, True))
    begin = src[src.index("bool ObjCBridge::beginGuestCalls(GuestCalls& c) {"):]
    begin = begin[:begin.index("Interpreter& nested = c.nested_.emplace(*img_, memory_, loader_);")]
    each = src[src.index("bool ObjCBridge::makeGuestCall("):]
    each = each[:each.index("nested.readyForAnotherCall();")]
    leave = src[src.index("void ObjCBridge::leaveGuestCalls(GuestCalls& c) {"):]
    leave = leave[:leave.index("\n}\n")]
    put_back = ("if (c.asked_->load(std::memory_order_acquire) > c.asked_before_)\n"
                "            c.asked_->store(c.asked_before_, std::memory_order_release);")
    check("a call that ends with stops of its own standing puts the count back, each call of a GuestCalls too",
          ("c.asked_ = &stopsAskedBy(stopAsker());" in begin,
           "c.asked_before_ = c.asked_->load(std::memory_order_acquire);" in begin,
           put_back in each,
           "if (c.asked_ && c.asked_->load(std::memory_order_acquire) > c.asked_before_)\n"
           "        c.asked_->store(c.asked_before_, std::memory_order_release);" in leave),
          (True, True, True, True))
    check("...and so do a thread's end and a slot's next occupant",
          ("        t->done = true;\n"
           "        // And whatever it had stopped has nobody to lift it; see\n"
           "        // stopAskerAtWork.\n"
           "        t->stops_asked.store(0, std::memory_order_release);" in src,
           "    t.stops_asked.store(0, std::memory_order_relaxed);" in src), (True, True))
    hosted = src[src.index("void ObjCBridge::hostedThreadMain(GuestThread* t) {"):]
    hosted = hosted[hosted.index("const double longest = longestStop();"):]
    hosted = hosted[:hosted.index("t->suspend_parked.store(0, std::memory_order_release);")]
    check("a guest thread's park moves its deadline while the asker is at work",
          (0 < hosted.find("if (stopAskerAtWork(t->stopped_by.load(std::memory_order_acquire))) {\n"
                           "                    until = now + longest;\n"
                           "                } else if (now >= until) {")
           < hosted.find("t->suspends.store(0, std::memory_order_release);"),
           "!stop_threads_.load(std::memory_order_relaxed)" in hosted), (True, True))
    park = src[src.index("void ObjCBridge::parkMainContext(Interpreter& interpreter) {"):]
    park = park[:park.index("\n}\n")]
    check("the main context's park does too, under a ceiling of twelve bounds",
          (0 < park.find("stopAskerAtWork(main_stopped_by_.load(std::memory_order_acquire));")
           < park.find("if (asker_at_work) until = now + longest;")
           < park.find("if (now >= until || now >= began + kCeilingBounds * longest) {"),
           "constexpr double kCeilingBounds = 12.0;" in park), (True, True))
    bound = src[src.index("double ObjCBridge::longestStop() {"):]
    bound = bound[:bound.index("\n}\n")]
    check("the bound is five seconds, or IOS32_LONGEST_STOP",
          ("constexpr double kLongestStop = 5.0;" in bound,
           'getenv("IOS32_LONGEST_STOP")' in bound,
           src.count("constexpr double kLongestStop = 5.0;")), (True, True, 1))
    doc = read_source("docs/debugging.md")
    check("both switches are in docs/debugging.md",
          ("`IOS32_STOP_WHILE_ASKED=0`" in doc, "`IOS32_LONGEST_STOP=" in doc), (True, True))
    if not PRIMARY_IMAGE.exists():
        check("the stop-bound probe's app is staged", False, True)
        return

    def run(while_asked: str | None) -> dict[str, str]:
        env = dict(os.environ)
        env.pop("IOS32_STOP_WHILE_ASKED", None)
        env["IOS32_MACHTHREADS"] = "1"
        env["IOS32_LONGEST_STOP"] = "0.6"
        if while_asked is not None:
            env["IOS32_STOP_WHILE_ASKED"] = while_asked
        r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", "--stopbound"],
                           capture_output=True, text=True, env=env, timeout=120)
        if r.returncode != 0:
            raise SystemExit(f"m32run --stopbound failed:\n{r.stdout}\n{r.stderr}")
        out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
        return dict(re.findall(r"^  ([^:\n]+): (.*)$", out, re.M))

    on = run(None)
    check("a thread stops another and goes on running",
          on.get("a thread stops another and goes on running"), "the stop was taken")
    check("...three bounds on, the stopped thread is stopped still",
          on.get("three bounds on, the asker still running"), "the thread is still stopped")
    check("...and goes on when the asker lifts the stop",
          on.get("the asker lifts the stop and returns"), "both finished yes")
    check("a thread whose asker ended is let go when the bound is up",
          (on.get("a thread stops another and ends"), on.get("...and the thread it stopped")),
          ("the asker finished yes", "let go when the bound was up"))
    off = run("0")
    check("IOS32_STOP_WHILE_ASKED=0 lets the first go under its asker",
          off.get("three bounds on, the asker still running"),
          "the thread is running again, and has finished")
    check("...and the second as before",
          off.get("...and the thread it stopped"), "let go when the bound was up")
