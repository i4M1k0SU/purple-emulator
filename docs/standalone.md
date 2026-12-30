# A 32-bit app as an app of its own

On a jailbroken device a 32-bit app need not be opened from the launcher. The
system can install and start it like any other: its icon on the home screen,
its name, its identifier, its container. The app stays where the system put it
and as it was shipped, and where the system puts apps there is nothing else.
Among the jailbreak's files is a small bundle, which is that app to the
system; the device has the emulator once for all of them, and the process is
the app from its first instruction to its last. `tweak/standalone` makes the
bundle, on a Mac or on the device.

    /var/containers/Bundle/Application/<UUID>/
      X.app/                          X as it was shipped: nothing changed, nothing added

    <jailbreak>/var/mobile/Library/PurpleAddon/<X's identifier>/      (roothide: /Library/PurpleAddon/Bundles)
      X.app/                          what the system is told is X, and starts
        ios32                         a small program, which loads the host
        Info.plist                    the host's, with X's identity over it, and where X is
        Icon*.png                     X's icons
        Shipped, Assets.car           links to X.app and to its catalog of pictures
        xx.lproj/InfoPlist.strings    X's name in each language
        Settings.bundle               X's page in the Settings app, if it has one

`<jailbreak>` is where the jailbreak has its files: `/var/jb` where it is a rootless
one, which is what is said below, and elsewhere for the other kinds (`docs/addon.md`,
"The kinds of jailbreak").

## Where the host is

In the add-on's package, in `/var/jb/Library/PurpleAddon/ios32.app`: the
launcher's code and files, linked as a library (`MACH_O_TYPE=mh_dylib`, by
`tools/make_addon.sh`). The program in the bundle, `tweak/standalone/Start.swift`,
loads it and goes on as its `main`. A new package is so the host of every app
that is installed, the next time each is started, and none has to be installed
again, which would cost it its saves.

- The entitlements a process runs by are its program's, so that is signed for
  the app and has them all; the library's signature is the package's.
- `+[NSBundle mainBundle]` is the bundle made of the app, and the host's words,
  its copy of libxml2 and the note of its commit are not in it. They are asked
  for in the bundle the host was loaded from
  (`core/include/ios32/host_bundle.h`, `Bundle.host`), which in the launcher is
  the main one.
- What the system reads in the bundle it starts -- the `Info.plist`, the words
  for a permission, the program and its entitlements -- cannot be elsewhere, and
  a new package may have others. So as it is installed it makes those again
  in the bundle of each such app (`StandaloneBundle.make`, by
  `purple-addon-standalone --refresh` in `tweak/layout/DEBIAN/postinst`). What has
  not changed is not written.
- Without the package an app cannot start. It says so, and starts again once
  the package is back.

## Why nothing in the app is changed

It is the person's, as the store sold it, and two readers look closely:

- The app. It is told that `X.app` is its bundle, so it finds its own
  `Info.plist`, its own list of files and its own executable there, and nothing
  of the host's.
- iOS. An app from the store is encrypted, and the system decrypts a page by
  where it is in the file and by the `SC_Info` directory beside the executable.

A file put into it would be neither's, so there is none. Nor is there one beside
it: the container is the system's, and has what the system put there. What it
has to be told of the app differently is in the bundle, which is the add-on's.

## Where the bundle is

It is to be read by every program that shows an app or starts one, written by
`installd`, and left alone by the rest. On the iPad, under Dopamine, that leaves
one place, a directory of the add-on's in the jailbreak's home directory:

- Beside `/var/containers/Bundle/Application`, the program that draws the icons
  may not read, nor may three others.
- To `/var/jb/Applications` and `/var/jb/Library` `installd` may not write. And
  `uicache -a`, which package managers run, has the system forget every app under
  the first that is not directly in it.
- Under `/var/jb/var/mobile` the jailbreak lets every process read and `installd`
  write. The directory is `installd`'s own, so another app cannot write into it.
  The one it is in every app may write to, and one that meant harm could put
  another directory in its place.

Under roothide that place will not do. Its `/var` is outside what iOS runs programs
from, which its documents say of every program and library there. The rest of its files are
in a directory in `/var/containers/Bundle/Application`, where `installd` writes and apps are
run from, so the bundles are in `/Library/PurpleAddon/Bundles` among those. That is worked
out from the documents and not measured.

The system gives an app a container and a sandbox for being where it installs
apps. This program is not there and asks for them in its signature, as Apple's
own apps in `/Applications` do (`com.apple.private.security.container-required`).

A process may read its own bundle and no other. The program's signature therefore
names the one directory more it reads, the container the app is in
(`com.apple.security.exception.files.absolute-path.read-only`). The path is known
once the app is there, so that is when the bundle is made (`docs/addon.md`).

What the two give was measured on the iPad, by a program with these entitlements
in the jailbreak's home directory. It is in a container. The app's directory is
listed, read and mapped; it is not written to, nothing in it is mapped to be run,
and another app's is refused as before. The system decrypts for it as it does for
the app's own process, and passes its files on to the programs that play and show
them.

## What the bundle says

What the system itself reads of an app -- who it is, what it is called, its
icons, the URLs and documents it opens, what it does in the background -- is
copied into the bundle's `Info.plist`. Everything else there is the host's: the
minimum iOS version, the screens and orientations, which the host answers for as
the launcher does.
`identityKeys` in `tweak/standalone/Standalone.swift` is the list. A key of the
list the app does not have is taken away and not left the host's, file sharing
above all: it would show a person a Documents directory the app never offered.

What the person is asked in is the app's own words, in the language they read if
it has them there: under the key for what is asked, or under the one that asked
for the same before it, since an app of iOS 6 has `NSLocationUsageDescription`
and the system now reads `NSLocationWhenInUseUsageDescription`. Where the app has
none the add-on's are used, in English and Japanese (`Purpose`): the app is
older than the key, and iOS ends a process that asks without words. An app from
before iOS 4 may call a language's directory `Japanese.lproj`; the bundle has one
of each language, `ja.lproj`.

## The menu of its icon

A long press on the icon (a firm press on a phone with 3D Touch) has the app's own
items, which an app can have since iOS 9, and after them two that the launcher's
menu has too: **Architecture**, with the slice the app is converted from below it,
and **Convert again**. All are shortcut items of the bundle's `Info.plist`, which
the home screen shows by itself (`HomeMenu.swift`).

- An item of this kind always starts the app. **Architecture** does no more than
  that.
- **Convert again** asks first, as the launcher does: before the app starts, or
  over it where it is running. The image is then deleted, and the app starts and
  is converted behind the progress bar; a running one ends its session and starts
  again in the same process (`ios32/StandaloneMenu.swift`,
  `LauncherModel.restart(convertingAgain:)`). An app that has no image yet starts
  without the question.
- The architecture has to be known as the bundle is made, which is before anything
  is converted. It is worked out by the converter's order of the slices, passing
  over one the system cannot decrypt. The converter also passes over a slice that
  is damaged, which this does not see.
- The app's own are those of its `Info.plist` and those it sets as it runs
  (`UIApplication.shortcutItems`). The one a person chooses reaches it as a URL
  does: in its launch options, and by
  `-application:performActionForShortcutItem:completionHandler:`.
- The home screen draws the pictures, and looks for them in the bundle it knows.
  One an app names as it runs is known to nobody before, so none are copied: the
  bundle has a link to the app's directory and one to its `Assets.car`. An item
  names a picture that is a file by way of the first (`Shipped/<name>`), which the
  bundle's `Info.plist` and the host see to, and one in the catalog as it did.
- The home screen shows four of an app's items, and drops what is over. The
  add-on's two would be among the four, so a part of it in SpringBoard has them come
  after (`docs/addon.md`). Where that is not loaded, the first four of all are
  shown: those the app was shipped with, the add-on's, those it set.

## What the host does differently

It is the launcher's code. A main bundle whose `Info.plist` says where an app is,
under `PurpleAddonApp`, is what makes a process a standalone app
(`standaloneAppsRoot` in `core/host/guest_runtime/host_places.mm`,
`+[Ios32Runtime isStandalone]`); the launcher's never does.

- **The screen.** `StandaloneView` instead of the list. The app starts as the
  scene comes up, converting itself the first time, and when it ends the
  process ends with the status it gave. There is no × button, and no strip of
  the screen kept for one. The app does not slide in as it does over the list,
  since the system has opened it with an animation of its own: the 0.35 s are
  waited only where the screen has yet to turn.
- **Leaving it.** Until iOS 4 an app that was left was over: it was told
  `-applicationWillTerminate:`, and that is where one of the time saves. iOS
  went on ending an app built before 4.0 so, and one with
  `UIApplicationExitsOnSuspend`, and here such an app ends too
  (`core/include/ios32/leaving.h`). In the background it would be told nothing
  before the system takes its process away; one game, whose first save of a
  run is of a match it has not set up yet, could not start again after that.
  Turning the screen off is not leaving, though iOS tells an app the same of
  both. Which it was, the home screen says to who asks it, by names Apple does
  not document, so it is asked in the build with `IOS32_ADDON=1` alone. Any
  other app goes to the background, as it did.
- **The app's files** are where a device had them: Documents, Library and tmp
  of the container are the app's, so a backup restored to it has the saves in
  the right place.
- **The host's files** are in `Library/ios32`: the converted image,
  the mods, the logs, and the media directory, which a device kept outside the
  container.
- **Preferences.** Below.
- **The person's photos, music, contacts, calendars and reminders.** The launcher
  refuses them all (see [bridge.md](bridge.md)), since the system would ask in
  its name, once, for every app it runs. Here the system asks in the app's name
  and Settings has the answer among every other app's, so the guest is given the
  frameworks' own classes (`stores_of_the_system.mm`) and the address book's own
  functions (`address_book.mm`). An app from before iOS 6 reads the calendars and
  the address book without asking: the person is asked as it opens one, and it
  waits, as iOS 6 had it wait. What an iPhone 5 had not, and what takes an
  entitlement, is refused as in the launcher: the step counter, speech, Siri, the
  homes.
- **What comes from outside.** A URL of the app's or a document it opens, from
  another app, is told to its delegate, or is among its launch options where it
  was started for it (`handed_from_outside.mm`). So is a notification it
  scheduled, as it comes due and as the person taps it.
- **Notifying.** An app from before iOS 8 scheduled a notification and wrote a
  number on its icon without asking. The person is asked the first time it does,
  and what it does meanwhile is done after the answer, as iOS 8 had it. There is
  no push: the signature has no `aps-environment`, and an app that registers for
  it is told so.
- **The devices near it.** iOS lets an app look for the services its
  `Info.plist` names. Those of a standalone app are in its code, which is
  encrypted when the bundle is made; so the signature has the entitlement for
  any (`com.apple.developer.networking.multicast`).
- **Being heard in the background.** An app that declares `audio` goes on
  playing through OpenAL when it is left, as it did (docs/audio.md).
- **The keychain, a group of apps and iCloud.** Below.
- **What is bought in the app.** Below.
- **Game Center.** The launcher answers a sign-in with the person's no, a
  moment after the call has returned as Game Center's answer came, and has a
  notice for the leaderboards, since Game Center goes by the identifier of
  the process. Here that is the app's, so both go to the system
  (`processIsTheGuest`), and the signature has the entitlement they need.

## What a start waits for

Every start of a standalone app is a new process, and what a process does once is
then done at each. Measured on an iPad6,4 with iPadOS 16.7, the first number with
nothing read since the system came up and the second with everything:

| what was asked | was | is |
|---|---|---|
| is this address a class: every class of the process, each time an image had come | 1.0 s, 0.07 s | the one class, by its name (`isRegisteredClass`) |
| what a protocol says of a method: every protocol | 0.64 s, 0.10 s | read off the main thread as the host starts (`readProtocolsAhead`) |
| is a framework a tweak's filter names in the process: a bundle of every image | 0.40 s, 0.13 s | the images' names |
| UIWebView's initialiser, which woke JavaScriptCore | 0.19 s, 0.13 s | the method alone |

The launcher has the first, the second and the fourth too, once.

## Preferences

In the launcher a guest's preferences are a plist this host writes
(`Ios32UserDefaults`). In a standalone app the same path,
`Library/Preferences/<id>.plist`, belongs to the preferences daemon too, since
the process has the app's identifier. Two writers of one file lose each
other's keys, so there the class asks the daemon to keep the store:

- It is read from the domain of the app's identifier as the app starts.
- A change sends the keys that changed, and no others. A framework in the
  process may have written one of its own beside them.
- What somebody else changed is taken over as the app comes back to the front,
  before it is told, and at `-synchronize`: the Settings app writes there. Of a
  key both sides changed, the app's value stays.

What a guest sees of the class -- a container read back that it may write into,
how a string reads as a number -- is the same in both. The host's own settings
are in a domain of their own, `jp.i4m1k0su.ios32.standalone`
(`core/include/ios32/host_defaults.h`), or they would be in every
`-dictionaryRepresentation` the app asks for. What is not set there is read
from the add-on's domain, `jp.i4m1k0su.purple-addon`, which its page in the
Settings app writes for every standalone app at once (`docs/addon.md`). That
domain is in no container, so the signature entitles the app to read it.

A suite (`-initWithSuiteName:`, `-addSuiteNamed:`) is a store of its own, by its
own name: in the launcher a file beside the guest's preferences, in a standalone
app the daemon's domain of that name, which for a group of apps is the group's.

## The keychain

In the launcher a guest's keychain is a list this host writes in the guest's
directory, in the clear: the system's would be the launcher's, one for all of
them. In a standalone app the four `SecItem` calls go to the system
(`systemKeychain` in `core/host/guest_runtime/host_places.mm`,
`ObjCBridge::setGuestKeychain`). What is in it is encrypted and protected as the
app asked, is not lost when the app empties its Library, and is there again when
the app is deleted and installed anew, as on any device.

The system files an item under a group, and gives it to who has that group in the
signature. The app's own signature names its groups by the team that made it,
`<team>.<identifier>` and what it shares with the team's other apps. Those are
read out of it as the bundle is made (`tweak/standalone/Entitlements.swift`) and
are in the bundle's signature in the same order, since an item that names no group
goes to the first. So the app finds what the maker's other apps left it, and what a
backup brought. The program's own
`application-identifier` stays without a team: Game Center, the preferences and
the container go by it. That the two may differ was tried on the iPad: an item
added with no group named went to the team's.

The signature is read by `installd`, as root, out of whatever somebody installed.
A group of another team, or of every one, is left out: a profile of Apple's gives
an app none, and a signature nobody vouches for may claim any. An app that names
no team has the identifier's group alone, and is refused one it asks for by a
team's name, as it would be on a device signed so.

Where the system refuses the process altogether (`errSecMissingEntitlement` for an
item nobody has, asked once as the app starts), the guest has the launcher's kind
of store, in `Library/ios32/Keychain`.

## A group of apps, and iCloud

An app may share a directory and preferences with the maker's other apps, and a
small store of keys and values with the person's other devices. The system gives
both by names in the signature, `com.apple.security.application-groups` and
`com.apple.developer.ubiquity-kvstore-identifier`, so those too are read out of
the app's own and are in the bundle's. A group's name says nothing of a team, so
it is taken as it is; a store is taken only of the app's own team.

- `-containerURLForSecurityApplicationGroupIdentifier:` is asked of the system,
  and `Library/AppGroup/<group>`, which the launcher's guest has, is for a group
  the system does not answer for.
- `NSUbiquitousKeyValueStore` is Foundation's own where iCloud keeps a store for
  the process, which is asked once, as the app first names the class
  (`iCloudKeepsAStore`). What the app keeps there goes to the person's iCloud
  account, and the app's present version, if it kept the store's name, reads the
  same one. Elsewhere it is this host's file, as in the launcher.

That the preferences of a group's name are in the group's directory, and that a
store has a representation for a process with the name and none for one without,
was tried on iOS 16.4 in the simulator. The simulator has no account: what comes
from another device was not tried.

Documents in iCloud and CloudKit are not connected.

## What is bought in the app

In the launcher StoreKit is a stand-in: a request has made-up products and a
payment fails, since a store would be asked in the launcher's name. A standalone
app is, to the system, the app the App Store sold. So its products, with their
prices, whether payments are allowed, and the restoring of what was bought are
the system's own answers (`letTheStoreThrough` in
`core/src/bridge/objc_bridge/purchases.mm`).

A payment is charged to the person, and is not sent unless they have turned
purchases on, on the add-on's page in the Settings app (`addon.purchases`, off
until then; `purchasesReachTheStore`). It then has the system's own sheet, and
the person's answer to it, before anything is bought. With the switch off the
payment fails as one that is not allowed, and its error says where the switch
is. It is read at each payment. `-[SKPaymentQueue addPayment:]` is the one method
replaced for it: read in iOS 16.4's StoreKit, it is the only one that hands a
payment to the system, those begun on the app's page in the App Store included.

## An app that is still encrypted

An app from the App Store is encrypted for the account that bought it, and the
converter needs the instructions. The system decrypts them, a page as it is
touched, on a device that account is signed in to; and iPadOS 16.7 does so for
a 32-bit app too, though it has not run one since iOS 11. So the host asks it:
the call dyld maps an encrypted library with, on the executable where it lies
in `X.app`, and what this process is then let read goes to the converter
(`tweak/standalone/Decryption.swift`, `executableBytes` in
`core/host/guest_runtime/executable_bytes.mm`). Nobody's protection is taken
apart: where the system refuses, the app is refused.

- The app stays as it was bought. The decrypted instructions are in the
  memory of the process while it converts and are written nowhere; what is
  written is the converted image, in the app's own container.
- Apple publishes no such call, so it is in one build alone, made with
  `IOS32_ADDON=1`. The launcher that is published refuses an encrypted app, as
  it always has.

What was measured on the iPad, with 16 KiB pages:

- No privilege is needed. The process of the app itself, in its sandbox, is
  answered.
- It goes by the file as it was bought. The same bytes in a file laid out
  another way are refused, or decrypted to noise.
- A page is decrypted whole, and the system knows it by its place in the file.
  One that begins before the slice does, and so holds the end of what comes
  before it, is not answered with an error: it is not answered. The
  thread waits in the kernel, its process cannot end, and the home screen,
  which waits for that, opens nothing more. So such a page is never asked for,
  and the answer to any other is waited for on a thread of its own, for 20
  seconds.

A linker from before 2013 begins a slice of a file of several on any 4 KiB, and
its code may then begin in a page the slice does not. Where a slice begins is
what the file's headers say, and the system takes their word for it. So such a
slice is asked for in a copy of the file that says it begins lower, with its
header there and every byte of its code where it was
(`tweak/standalone/MovedSlice.swift`). The copy is as encrypted as the file, has
a copy of `SC_Info` beside it, shares its blocks with the file, and is gone when
the slice has been read.

The copy is not in the app's container. The system's own program that decrypts,
`fairplayd`, is kept from reading a file in any, and refuses one there
(`ENOMEM`); it does read an app where it is installed, and the person's caches. So
each app has a directory there while it needs one, and its signature names that
one alone
(`com.apple.security.exception.files.absolute-path.read-write`,
`tweak/standalone/CopiesDirectory.swift`). An app may not read what is in
`SC_Info` either, by the same sandbox, but may copy it by sharing its blocks,
which it can on the volume both are on. Both were measured on the iPad, by a
program with these entitlements.

What the system wants of such a copy was found by files with a part of them
zeroed or moved:

- The first time it sees a file it reads the universal header, and the header and
  the signature of every slice, and refuses the file (`ENOMEM`) if one of those
  is not what was signed. The rest it does not look at before it is asked for it.
  So the header goes to the highest page of 4 KiB that is neither past the
  code's page nor any of those.
- Where the signature is counts from where the slice begins, and has to be
  changed with it; so does where the code is, though nothing was seen to ask.
- It remembers a file by its path. A copy that is to be looked at afresh has to
  have a path of its own.
- A copy of the slice alone, as a file of one slice, is refused, and so is one of
  the page in a program of 64 bits.

The first slice of a file of several is the one this does not help: it is at
0x1000, and what is before it is the universal header. It is passed over, and
the next slice is as good, or better. An app of one slice begins at 0 and has
no such page, and one aligned to 16 KiB has none either.

## Making one

    make build/standalone
    build/standalone X.app ios32.app DIRECTORY  # makes DIRECTORY/<X's identifier>/X.app

`ios32.app` is the host as the package has it, which `tools/make_addon.sh`
leaves in `tweak/.theos/_/var/jb/Library/PurpleAddon`, or in `tweak/.theos/_/Library`
for a jailbreak that is not rootless; the device has to have
the package too. It refuses an app that has a 64-bit slice, which iOS runs
itself. On a device nobody runs it: `installd` does it as an app is installed.

The bundle is signed, ad hoc and for the app's identifier: its executable only
(`tweak/standalone/Signature.swift`), since the system takes who a process is from the
entitlements there. The app keeps the signature it came with. The bundle's is
made by code of our own because a device has no `codesign`, and iOS runs what has
one only where a jailbreak lets it.

On the rootless jailbreak this was tried on (an iPad with an A9X, on iPadOS
16.7), an ad hoc signature with `get-task-allow` and `dynamic-codesigning` is
enough for the JIT: the kernel has the process as debugged from the start, and
the code buffer is made without a debugger attaching. `csops` does not say so.
Dopamine has a part in every process that takes the flag out of its answer unless
the program is where apps are installed, and this one is not. So the add-on's
build asks the kernel past it (`tweak/standalone/codesigning.h`).

From the A12 on a process has the flag only once the jailbreak set it. Where the
kernel has none, the host asks the jailbreak for it, once, by the function
Dopamine's own library has for that; another jailbreak has no such library, and the
kernel's answer stands. On the iPad an app's sandbox lets it ask, and
it is told that it was done; what follows on an A12 or later nobody has tried.

Dopamine's setting `Allow JIT in Apps` goes by where a program is too, and so does
not decide over these apps. The engine can be chosen on the add-on's page
(`docs/addon.md`). Where there is no flag the JIT waits for a debugger
(`docs/architecture.md`), and the app runs with the interpreter, which is slower.
So it does on iOS 26 and later, where the buffer is made through a debugger that is
attached.
