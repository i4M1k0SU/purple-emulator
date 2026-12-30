# The add-on for a jailbroken device

`tweak/` is a package for a jailbroken device on iOS 16 or later. With it a
32-bit app is installed from where any app is, the App Store included, and is
started from its own icon. Purple Emulator itself is not on the home screen:
the package has it, and each app loads it from there (`docs/standalone.md`).

    tools/make_addon.sh   # build/addon/PurpleAddon-<version>-build<number>-rootless-<commit>.deb
    tools/make_addon.sh rootful roothide   # ...and one for each kind of jailbreak that is named

It needs [Theos](https://theos.dev) in `$THEOS` or `~/theos`, with its
`iPhoneOS16.5.sdk`, and `ldid` and `xz`. Continuous integration makes the package
beside the .ipa, for a release and whenever somebody asks
(`.github/workflows/release.yml`). Its version is that of the Purple Emulator in
it, the project's `MARKETING_VERSION`: `tweak/Makefile` reads it in the host it
packs, and neither `tweak/control` nor the page's `Info.plist` says one.

The package has the host once, in `/Library/PurpleAddon/ios32.app` of the
jailbreak's files, so that a new package is a new host for the apps that are
installed already, and five parts that are loaded into Apple's programs. Each does the one thing that
program has in the way, and leaves what it decides otherwise alone.

| Part | Loaded into | What it does |
| --- | --- | --- |
| `PurpleAddonInstall` | `installd` | has a 32-bit app installed as it is, and the system told of the bundle made of it |
| `PurpleAddonHome` | SpringBoard | does not count the add-on's two items in the menu of an app's icon among the four it shows of the app's |
| `PurpleAddonStore` | `appstored` | does not end a download because the app is 32-bit |
| `PurpleAddonStoreFront` | the App Store app | shows and offers a 32-bit app like any other, with a label |
| `PurpleAddonSettings` | the Settings app | the launcher's settings, for every standalone app |

All but the last are a Logos file each (`tweak/PurpleAddon*.x`), which says where the
program is hooked and asks it by its own classes, and Swift for what is worked out
and done (`tweak/standalone`, `tweak/store`), of which SpringBoard's has none. Theos
builds both, as the `_FILES` of one part, with the SDK of iOS 16.5: a name of Swift's
own library that is of a later one (`BitwiseCopyable`, `count(where:)`) is not there.
It uses the system's Swift libraries, in `/usr/lib/swift`, and the package carries
none: `tools/make_addon.sh` makes no package of a part that asks for another.

What is said below of Apple's programs was read in those of iPadOS 16.7.16.
Another release may do otherwise: a method that is not there is not hooked,
and the app is then refused as it is without the add-on. Those of iOS 16.4, as
the simulator has them, have every class, method and variable that is asked
for by name here.

Those programs are `arm64` before the A12 and `arm64e` from it on, and one of
the second kind loads nothing that is `arm64` alone. So each of the five parts
has both. What is a process of its own -- an app with the host it loads, and
the program that makes one -- is `arm64` on every device.

It is in use on an iPad with an A9X. Nobody has tried it on a device with an A12
or later yet: there is the `arm64e` half of each part, whose own code the checks
run on a Mac that can (`tests/checks/addon.py`), and no more than that is known.

## The kinds of jailbreak

They differ in where the files of a package go, and so in the path of each:

| | A file `/x` of the package is | Architecture |
| --- | --- | --- |
| rootless | `/var/jb/x` | `iphoneos-arm64` |
| rootful | `/x` | `iphoneos-arm` |
| roothide | `/var/containers/Bundle/Application/.jbroot-<16 digits>/x`, with other digits each time the device is jailbroken | `iphoneos-arm64e` |

A package is made for one of them (`THEOS_PACKAGE_SCHEME`), and nothing in
`tweak/` or the host spells such a path out:

- Objective-C asks `ROOT_PATH_NS`, and Swift asks `ROOT_PATH` through
  `tweak/standalone/rootpath.h`. They are Theos's (`rootless.h`), which asks
  libroot; in [roothide's Theos](https://github.com/roothide/theos), which a
  package for roothide is made with, they are its `jbroot()`.
- The host is built by Xcode, once for all of them. The program that loads it hands
  it the same question (`tweak/standalone/hostroot.h`), before it goes on as its
  `main`.
- `postinst` and `postrm` are run as they are, by a shell that is among those files.
  They say `@THEOS_PACKAGE_INSTALL_PREFIX@`, in whose place `tweak/Makefile` puts what
  Theos puts before the paths of the package: `/var/jb`, or nothing. For roothide
  nothing is right too, whose own shell and tools take `/x` for the file of the
  jailbreak.
- One path is asked otherwise, that of the bundles as `installd` is to find them: see
  "What LaunchServices is told" below.

Two things are otherwise for roothide, by [its own
documents](https://github.com/roothide/Developer). iOS runs nothing that is under the
`/var` of its files, so the bundles of the apps are in `/Library/PurpleAddon/Bundles`
there and in `/var/mobile/Library/PurpleAddon` for the other two: `PURPLE_BUNDLES` in
`tweak/Makefile`, and `docs/standalone.md`, "Where the bundle is". And a program of a
package is in a sandbox unless its signature asks for none, which that of
`purple-addon-standalone` does.

`/var/jb` in what follows is a rootless jailbreak's. That is the only kind this has
been on a device with. For a rootful one the package is built with Theos and looked at,
and whether `installd` may write to `/var/mobile/Library/PurpleAddon` there, and the
programs that show an app read it, nobody has tried. For roothide its paths and
scripts are checked against stand-ins of its Theos (`tests/checks/addon.py`,
`tests/checks/standalone.py`), and no more than that is known. A release has the
rootless package alone.

## Installing

The app goes the way of any other. `installd` unpacks it, checks it, moves it
to a container of its own and tells LaunchServices what is there, and none of
that changes a byte of it or adds a file to its container. In four places what
`installd` asks cannot be answered of a 32-bit app, and is answered of the bundle
made of it (`docs/standalone.md`). There is one while the app is being installed,
in the directory it was unpacked to, which `installd` takes away, and then the one
that stays, in `/var/jb/var/mobile/Library/PurpleAddon`:

- **Whether the device can run it.** `installd` looks at the file
  `-[MIExecutableBundle executableURL]` names, which is then the bundle's
  program.
- **Who signed it.** The system takes the app's entitlements from its signature,
  and a 32-bit app's is of a kind iOS no longer reads (`The code signature
  version is no longer supported`). `+[MICodeSigningVerifier
  codeSigningVerifierForBundle:]` is handed the bundle, whose signature the
  process will have. It is ad hoc, which `installd` refuses; AppSync Unified has
  it accepted, and the package depends on it.
- **What is inside it.** The extensions and frameworks of a late 32-bit app are
  32-bit too, and the system would refuse the app for the first of them. The
  lists of them are empty.
- **What LaunchServices is told.** `-[MIInstalledInfoGatherer
  bundleRecordWithError:]` makes the record of an app, as it is installed and
  whenever the database is made again. The app is where it stays by then, so
  this is where its bundle is made or brought up to the package, and the record
  is the bundle's: its path, its program, its entitlements. The home screen, the
  Settings app and the program that starts apps all go by that record, so none
  of them is touched. `installd` reads the bundle by way of `/var/jb` and is
  told where it really is after: it drops `/private` from the front of a path,
  and there is no `/preboot` (`PurpleInstalledApps.way(to:)`). `ROOT_PATH_NS` can
  give the path that does not work, so the way is by the prefix Theos gives the
  package, and by the macro where it gives none: those paths begin with `/var`. A
  bundle it does not take is removed, so that the app is seen to be without one.

Everything else is the app's own: its identifier and version, what comes with it
from the store, and `SC_Info`, the files that say whose the encryption is, which
`installd` finds by the app's directory and its executable's name. An app that a
bundle cannot be made for is left to the system, which refuses it as it did.

The bundle is not in the app's container, so `installd` is had to keep the two
together:

- An update goes to a new container. The bundle is by the app's identifier, and
  is made of the app that is there now.
- When an app is deleted (`-[MIUninstaller
  performUninstallationByRevokingTemporaryReference:error:]`), every bundle whose
  app is no longer there goes.
- As `installd` starts, those go too, and a 32-bit app without a bundle gets one
  and is told of again. That is the case after the jailbreak's files were taken
  away and put back.
- LaunchServices and the home screen keep what a bundle's `Info.plist` and words
  said when they were told of the app. A new package brings the bundles up to
  itself as it is installed, and `installd`, which starts again after that, tells of
  each one that is no longer what the system was told of. An extended attribute on
  the bundle's directory says that it was, and where the bundle was then
  (`StandaloneBundle.isTold`): the files of roothide have another path each time the
  device is jailbroken, and the record of an app is a path.

An app has its bundle and is still not on the home screen if the system made its
list of apps again while the device was not jailbroken: `installd` had no add-on
then. Installing the app again, or removing its directory in
`/var/jb/var/mobile/Library/PurpleAddon` and installing the package again, tells
the system anew. This has not been seen, only read.

The simulator's `installd` of iOS 16.4 goes the same way with this part loaded
into it, as was tried with made-up apps: installed, updated, started and deleted,
with an extension inside and without, and had their bundles made again after those
were lost. Only there, `simctl install` of a `.app`
over an installed one fails: it sends what differs from the bundle the system
names, which is not the app. An `.ipa` is sent whole. And it has no `/var/jb`
that leads to `/private/preboot`, so what `installd` makes of such a path is
seen on a device alone.

## The home screen

SpringBoard makes the menu of an icon of what it has of the app's shortcut items:
those of the `Info.plist` first, then those the app set as it ran, and four at most.
The add-on's two are in the `Info.plist` (`docs/standalone.md`), so an app that has more
than two of its own would lose the rest. The one method that takes the four is hooked
(`tweak/PurpleAddonHome.x`): it is given the app's own alone, and the add-on's are put
after what it answers. For an app without them it does what it did.

SpringBoard takes this up when it is started again. The package does not do that by
itself: it asks the package manager to offer it (`tweak/layout/DEBIAN/postinst`). Until
then, and on a system that has no such method, the four are of them all.

## The App Store

The store's servers sell a 32-bit app to an iPad on iPadOS 16.7 and hand it
out, for an account that has it. It is the device that stops one, in two
programs.

- **`appstored`** drops it from what a purchase came back with, and tells the
  person that the app's developer has to update it. Each app in the answer is
  a `StoreItem`, and the ones with no 64-bit code no longer say so when they
  are taken in (`tweak/store/Purchase.swift`). It also keeps `supports_32bit_only`
  with a download and ends one that has it before anything is fetched; read,
  that is now no.
- **The App Store app** draws its pages by a script it fetches from Apple. The
  script leaves out of a list an app the servers call `is32bitOnly` or
  `requires32bit`, and disables its button. It asks for each by name in one
  place, and the two names are changed as it is loaded
  (`tweak/store/StoreScript.swift`), whether the app evaluates it as text or, once it
  has it in a file, has JavaScriptCore read it from there.
  `ASDPurchaseHistoryApp`, by which `appstored` tells it of one purchase, is
  asked too.

Signing in and buying are the store's own, unchanged, and so is what is said to
the servers.

The App Store app tells a 32-bit app from the others (`tweak/store/StoreLabel.swift`). Its
name begins with `[32-bit]`, in every language, and its button is tinted in the
purple of the Purple Emulator's icon, which is the colour of the cloud that
downloads an app again. "Get" and "Open" are drawn in colours of their own.

- The names are changed where they come in: in what the script takes from the
  servers, by a `JSON.parse` that labels the apps that are said to be 32-bit
  only, and in `ASDPurchaseHistoryApp`. What `appstored` is told to get goes by
  its own name, which is what the home screen shows meanwhile.
- A button is found by its class, of which the store's app has one and the
  program that shows the page of one app another. It says which app it is for
  only to Swift: the add-on reads the number by the names of its fields
  (`Mirror`), and where a later App Store has others, the button keeps its colour.

The list of what the account has bought is the way to a 32-bit app. The store
no longer appears to list one that is 32-bit alone: in December 2026 a search
found none, and what the servers do not send the add-on cannot show.

Restoring a device from a backup downloads its apps by another part of
`appstored`, which asks the same of each and is not changed: a 32-bit app is
left out of it, and is had again from the list of what was bought.

## Tweaks

A tweak for a 32-bit app is installed as any tweak is, as a package for the
jailbreak with its library and the property list of the same name in
`/Library/MobileSubstrate/DynamicLibraries` of the jailbreak's files. The jailbreak's own loader
passes it by: the process is the host's, of 64 bits. So the host reads the same
directory as the app starts, takes those whose `Filter` fits the app and that
have 32-bit ARM code (`tweak/standalone/Tweaks.swift`), and loads them into the
guest as it does a dylib a person put in `mods/<id>/dylib`, ahead of those.
What a tweak can do there is in `docs/findings-tweaks.md`: Objective-C methods
are hooked, functions are not, and nothing in Swift runs.

- The filter is read by Substrate's rules: `Bundles`, `Executables`, `Classes`,
  `CoreFoundationVersion` and `Mode`. The identifier and the executable's name
  are the app's own, not the host's. A class is asked of the frameworks alone,
  because the app's are not there yet.
- Built with Theos, the package wants the `THEOS_PACKAGE_SCHEME` of the jailbreak, `armv7`
  in `ARCHS`, and a deployment target of an iOS that had 32-bit apps:
  `iphone:clang:16.5:8.0` builds, and one of 15.0 does not.
- `-marm` in the tweak's `CFLAGS`, with the linker of a present Xcode. Xcode 27's
  loses the low bit of a pointer to a Thumb function in `__mod_init_func`, in a
  method list and in a block, and the function is then entered as ARM code: the
  log has `NAME: initialiser 0 of 4 at ...: supervisor call`, and a phone of
  the time would have crashed. ARM code has no such bit to lose. A package
  built in its time is right as it is.
- No `arm64` slice beside it. The jailbreak's loader would load that one into
  the host, by the same filter, and what it hooks of UIKit would be hooked
  twice. A page in the Settings app is a bundle of its own, and is `arm64`,
  with `arm64e` beside it for an A12 or later.
- A tweak for every app (`com.apple.UIKit`) that has both is left to the
  jailbreak's loader, which has its 64-bit half in the host already. With
  32-bit code alone it is loaded into the guest.
- An app a tweak keeps from starting has a way out: the add-on's page has a
  switch that leaves all of them out.

The launcher does not read that directory, on a jailbroken device either.

## The settings

The page is the launcher's own settings: `tweak/settings/PurpleAddonSettings.swift`
is compiled with the launcher's model and sections (`ios32/SettingsModel.swift`,
`ios32/SettingsSections.swift`) and has the launcher's words, so a setting is
written once. What is there writes to the add-on's domain, and an app takes a
change up the next time it is started. Two switches are the page's own, with
their words in `tweak/settings/Addon.xcstrings`: `addon.withoutTweaks`, and
`addon.purchases`, by which what is bought in an app is bought
([standalone.md](standalone.md)). The second is in the place of the launcher's
for payments, which the page does not show: that one says what an app is told
where nothing can be bought, and an app takes no notice of it here.

In the Settings app the main bundle is that app's, so a word of the sections
goes through `localised`, a literal too: SwiftUI would look one up there by
itself and show its Japanese to everybody. And the page is built with Xcode's own
SDK and not the older one, whose SwiftUI a present compiler cannot read, so it is
a subproject with a Makefile of its own (`tweak/settings/Makefile`).

The page's icon is Purple Emulator's. The Settings app draws it as it is given,
so `tweak/settings/icon.swift` cuts the corners as it makes the three sizes,
each time the package is built.
