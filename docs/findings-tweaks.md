# Findings: MobileSubstrate tweaks under Purple Emulator

A Theos tweak is an armv7 dylib with a constructor. Purple Emulator loads
anything in `Documents/mods/<bundle id>/dylib` ahead of the app's own
libraries and runs its initialisers before the app's, so a tweak arrives
exactly where it expects to be. The directory is made from the app's
long-press menu (Create mod folder). A standalone app of the add-on's also
loads the tweaks the jailbreak has installed for it (`docs/addon.md`,
"Tweaks"). Everything below was learned from one: a
loader of extra content for a game, written against `%hook`/`%orig` in Logos,
with its logic in Swift.

## What a tweak compiles down to

Logos emits, per `%hook` block, one call in a constructor:

    MSHookMessageEx(Class cls, SEL sel, IMP hook, IMP *old)

and `%orig` is a call through `*old`. That is the whole interface — a tweak
that hooks four methods makes four of these and nothing else. So answering one
symbol is the difference between a dylib whose initialisers run and a dylib
that does anything.

`MSHookFunction`, the function-level sibling, is **not** implemented and says
so in the log. It rewrites the first instructions of a native function, and
the functions it would be pointed at here are this side's compiled arm64 code
rather than anything in the guest's image. A tweak can hook methods, not
functions.

## Hooking the app's own class

Straightforward, and it works. The class was built by this side out of the
guest's `class_t`, its methods are guest addresses, and `guest_imps_` already
holds them:

* `old` is the guest's own implementation, looked up before the replacement.
  `%orig` branches straight to it, at no cost.
* A second tweak hooking the same method gets the first tweak's
  implementation, which is the chaining MSHookMessageEx promises.
* The lookup walks the superclass chain, because the send path does.

## Hooking a framework class

Three separate things had to be true, and none of them were.

**`class_addMethod` refuses to replace.** It adds an override of a
superclass's implementation but will not displace one the class itself
declares — which is exactly the case a hook is for. It refused *silently*:
`guest_imps_` recorded the hook and the class kept its own method, so the two
halves disagreed and the hook could only ever run for sends that came through
this bridge. The log said it out loud and nobody read it:

    ios32: cannot add setFrameInterval: to CADisplayLink (v24@0:8q16)

`addGuestMethod` now takes a `replace` flag and uses `class_replaceMethod`
when it is set. `class_replaceMethod` and `method_setImplementation` set it
too; `class_addMethod` keeps its own semantics.

**The send was declined as a dead session's.** A guest method whose receiver
is a handle is normally the leftover of a session that has ended, and the send
path refuses it. A guest *category* on a framework class is the exception, and
is registered in `category_hosts_` — a hook is the same exception and was not:

    ios32: -[CADisplayLink setFrameInterval:] belongs to a finished session; declined

**`%orig` could not be a send.** The displaced implementation is a host
address, so there is no width at which guest code could branch to it. Handing
back the `objc_msgSend` trap instead — which is what this used to do — is
worse than useless: installing the hook is precisely what makes an ordinary
send find the hook, so `%orig` would come straight back and never stop.

What it does now is a swizzle. Before the replacement goes in, the
implementation being displaced is added to the same class under a selector of
its own (`ios32orig_-CADisplayLink_setFrameInterval:`), and `old` becomes a
trap that re-sends under that name. The alias send is marshalled by the
ordinary path, so struct arguments, struct returns and 32-to-64-bit widening
all keep working without this knowing anything about the signature.

The alias is remembered for the *process*, not the session, because the class
is the host's own and outlives every session: a relaunch must find the alias
its first launch installed rather than add a second one holding the first
session's replacement as though it were the original.

**And the replacement is taken out again when the session ends.** A category's
addition can be left on a framework class — nothing outside the guest sends a
selector the guest invented — but a replacement is the opposite case.
`-[CADisplayLink setFrameInterval:]` is sent by the next app and by UIKit
itself, and a stale one points the whole process at guest code from a session
that is over. `shutdown` copies the alias's implementation back.

## Swift

A tweak written in Swift cannot run its Swift half, and this is not a gap that
can be closed here.

A tweak whose hooks are Objective-C and whose logic is Swift gets as far as
its Swift: the hooks run, `%orig` runs, what the tweak reads is read. Then a
hook sends a message to a class of the tweak's own that is written in Swift,
and:

    ios32: unimplemented import _swift_getInitializedObjCClass
    ios32: guest mainLoop FAILED: no bridge for _swift_getInitializedObjCClass

`_swift_getInitializedObjCClass` is now answered — a class here is brought up
when its image is read, so it is its own answer, the same as
`_swift_getObjCClassMetadata`. It only moves the failure. Of such a tweak's
undefined symbols, **most are the Swift standard library** (`_$sSS...`,
`_$s10Foundation...`) and more are the Swift runtime. Those are functions and
data inside `libswiftCore`, not entry points a bridge could answer.

And there is no `libswiftCore` to load. Swift 5's ABI-stable runtime shipped
64-bit only, so an armv7 slice built against it links against a stub and then
has nothing to resolve. On a modern jailbroken phone the tweak's **arm64**
slice resolves against `/usr/lib/swift`, which is why it works there and not
here. The nearest 32-bit Swift runtime is the one an app of 2016 ships in its
own `Frameworks/` — armv7, but Swift 2/3 (`__T` mangling), which is a
different ABI entirely.

So: **a tweak's Objective-C runs; its Swift does not.** The log says so once,
in words, the first time a Swift symbol goes unanswered. A tweak that needs to
work here should be written in Objective-C.

## Building one

`tools/inject/build.sh` builds a `.c` into an armv7 dylib this emulator loads,
against a hand-written `libSystem.tbd` — no SDK ships armv7 libraries any
more. `tools/inject/inject_hook.c` is a tweak's whole shape in C: two hooks on
framework classes, each calling through to what it displaced. A real Theos
build works too: its dylib loads straight out of
`.theos/_/Library/MobileSubstrate/DynamicLibraries/` with no repackaging.
