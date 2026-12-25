# The add-on for a jailbroken device

`tweak/` is a package for a rootless jailbreak on iOS 16 or later. With it a
32-bit app is installed from where any app is, the App Store included, and is
started from its own icon. Purple Emulator itself is not on the home screen:
the package has it, and each app loads it from there (`docs/standalone.md`).

    tools/make_addon.sh   # build/addon/PurpleAddon-<version>-build<number>-rootless-<commit>.deb

It needs [Theos](https://theos.dev) in `$THEOS` or `~/theos`, with its
`iPhoneOS16.5.sdk`, and `ldid` and `xz`. Continuous integration makes the package
beside the .ipa, for a release and whenever somebody asks
(`.github/workflows/release.yml`). Its version is that of the Purple Emulator in
it, the project's `MARKETING_VERSION`: `tweak/Makefile` reads it in the host it
packs, and neither `tweak/control` nor the page's `Info.plist` says one.

The package has the host once, in `/var/jb/Library/PurpleAddon/ios32.app`, so
that a new package is a new host for the apps that are installed already, and
four parts that are loaded into Apple's programs. Each does the one thing that
program has in the way, and leaves what it decides otherwise alone.

| Part | Loaded into | What it does |
| --- | --- | --- |
| `PurpleAddonInstall` | `installd` | makes a 32-bit app a standalone app as it is installed |
| `PurpleAddonStore` | `appstored` | does not end a download because the app is 32-bit |
| `PurpleAddonStoreFront` | the App Store app | shows and offers a 32-bit app like any other |
| `PurpleAddonSettings` | the Settings app | the launcher's settings, for every standalone app |

What is said below of Apple's programs was read in those of iPadOS 16.7.16.
Another release may do otherwise: a method that is not there is not hooked,
and the app is then refused as it is without the add-on. Those of iOS 16.4, as
the simulator has them, have every class, method and variable that is asked
for by name here.

Those programs are `arm64` before the A12 and `arm64e` from it on, and one of
the second kind loads nothing that is `arm64` alone. So each of the four parts
has both. What is a process of its own -- an app with the host it loads, and
the program that makes one -- is `arm64` on every device.

It is in use on an iPad with an A9X. Nobody has tried it on a device with an A12
or later yet: there is the `arm64e` half of each part, whose own code the checks
run on a Mac that can (`tests/checks/addon.py`), and no more than that is known.

## Installing

Whatever an app is packed as, `installd` unpacks it and asks
`-[MIInstaller _bundleInDirectory:withBundleID:error:]` for the app in the
directory. Before that is answered, a directory whose app is 32-bit alone is
made to hold a standalone app of the same name. All that `installd` then
verifies, places and registers is the 64-bit one, whose identifier and version
are the app's, so what comes with it -- the store's metadata, an update of an
app that is installed -- fits it.

One thing does not: `SC_Info`, the files that say whose the encryption is. They
belong to the executable they are named after, which is the carried one, so the
methods of `MIExecutableBundle` that read, write and check them are answered by
the bundle inside.

The signature is ad hoc, which `installd` refuses. AppSync Unified has it
accepted, and the package depends on it.

## The App Store

The store's servers sell a 32-bit app to an iPad on iPadOS 16.7 and hand it
out, for an account that has it. It is the device that stops one, in two
programs.

- **`appstored`** drops it from what a purchase came back with, and tells the
  person that the app's developer has to update it. Each app in the answer is
  a `StoreItem`, and the ones with no 64-bit code no longer say so when they
  are taken in (`tweak/store/purchase.h`). It also keeps `supports_32bit_only`
  with a download and ends one that has it before anything is fetched; read,
  that is now no.
- **The App Store app** draws its pages by a script it fetches from Apple. The
  script leaves out of a list an app the servers call `is32bitOnly` or
  `requires32bit`, and disables its button. It asks for each by name in one
  place, and the two names are changed as it is loaded
  (`tweak/store/script.h`), whether the app evaluates it as text or, once it
  has it in a file, has JavaScriptCore read it from there.
  `ASDPurchaseHistoryApp`, by which `appstored` tells it of one purchase, is
  asked too.

Signing in and buying are the store's own, unchanged, and so is what is said to
the servers.

The list of what the account has bought is the way to a 32-bit app. The store
no longer appears to list one that is 32-bit alone: in December 2026 a search
found none, and what the servers do not send the add-on cannot show.

Restoring a device from a backup downloads its apps by another part of
`appstored`, which asks the same of each and is not changed: a 32-bit app is
left out of it, and is had again from the list of what was bought.

## Tweaks

A tweak for a 32-bit app is installed as any tweak is, as a package for the
jailbreak with its library and the property list of the same name in
`/var/jb/Library/MobileSubstrate/DynamicLibraries`. The jailbreak's own loader
passes it by: the process is the host's, of 64 bits. So the host reads the same
directory as the app starts, takes those whose `Filter` fits the app and that
have 32-bit ARM code (`tweak/standalone/tweaks.h`), and loads them into the
guest as it does a dylib a person put in `mods/<id>/dylib`, ahead of those.
What a tweak can do there is in `docs/findings-tweaks.md`: Objective-C methods
are hooked, functions are not, and nothing in Swift runs.

- The filter is read by Substrate's rules: `Bundles`, `Executables`, `Classes`,
  `CoreFoundationVersion` and `Mode`. The identifier and the executable's name
  are the app's own, not the host's. A class is asked of the frameworks alone,
  because the app's are not there yet.
- Built with Theos, the package wants `THEOS_PACKAGE_SCHEME = rootless`, `armv7`
  in `ARCHS`, and a deployment target of an iOS that had 32-bit apps:
  `iphone:clang:16.5:8.0` builds, and one of 15.0 does not.
- `-marm` in the tweak's `CFLAGS`, with the linker of a present Xcode. Xcode 27's
  loses the low bit of a pointer to a Thumb function in `__mod_init_func`, in a
  method list and in a block, and the function is then entered as ARM code: the
  log has `injected initialiser 0 of 4 at ...: supervisor call`, and a phone of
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
change up the next time it is started. The switch for tweaks is the page's own,
`addon.withoutTweaks`, with its words in `tweak/settings/Addon.xcstrings`.

In the Settings app the main bundle is that app's, so a word of the sections
goes through `localised`, a literal too: SwiftUI would look one up there by
itself and show its Japanese to everybody. And the page is compiled by Xcode over
its own SDK and not by Theos over the older one, whose SwiftUI a present
compiler cannot read (`tweak/Makefile`).

The page's icon is Purple Emulator's. The Settings app draws it as it is given,
so `tweak/settings/icon.swift` cuts the corners as it makes the three sizes,
each time the package is built.
