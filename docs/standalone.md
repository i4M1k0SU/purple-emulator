# A 32-bit app as an app of its own

On a jailbroken device a 32-bit app need not be opened from the launcher. It
can be made into a bundle the system installs and starts like any other: its
icon on the home screen, its name, its identifier, its container. The bundle
carries the app and the emulator, and the process is that app from its first
instruction to its last. `tweak/standalone` makes one, on a Mac or on the
device.

    X.app/                          what the system starts
      ios32                         the host's executable, and its other files
      Info.plist                    the host's, with X's identity over it
      Icon*.png                     X's icons
      xx.lproj/InfoPlist.strings    X's name in each language
      Guest/X.app/                  X as it was shipped

## Why the app is carried whole

Nothing in `Guest/X.app` is changed, because two readers look closely:

- The app. It is told that directory is its bundle, so it finds its own
  `Info.plist`, its own list of files and its own executable there, and nothing
  of the host's.
- iOS. An app from the store is encrypted, and the system decrypts a page by
  where it is in the file and by the `SC_Info` directory beside the executable.

What the system itself reads of an app -- who it is, what it is called, its
icons, the URLs and documents it opens, what it does in the background, its
words for a permission -- is copied into the outer `Info.plist`. Everything
else there is the host's: the minimum iOS version, the screens and
orientations, which the host answers for as the launcher does.
`StandaloneInfo` in `tweak/standalone/standalone.m` has the list. A key of the
list the app does not have is taken away and not left the host's, file sharing
above all: it would show a person a Documents directory the app never offered.

## What the host does differently

It is the launcher's code, built once. A `Guest` directory with an app in it,
in the main bundle, is what makes a process a standalone app
(`standaloneAppsRoot` in `core/host/guest_runtime/host_places.mm`,
`+[Ios32Runtime isStandalone]`); a launcher has none.

- **The screen.** `StandaloneView` instead of the list. The app starts as the
  scene comes up, converting itself the first time, and when it ends the
  process ends with the status it gave. There is no × button, and no strip of
  the screen kept for one.
- **The app's files** are where a device had them: Documents, Library and tmp
  of the container are the app's, so a backup restored to it has the saves in
  the right place.
- **The host's files** are in `Library/Purple Emulator`: the converted image,
  the mods, the logs, and what a device kept outside the container -- the
  keychain, the media directory.
- **Preferences.** Below.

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
`-dictionaryRepresentation` the app asks for.

## Making one

    make build/standalone
    build/standalone X.app ios32.app Out.app

`ios32.app` is a device build of the scheme `ios32 JIT`. It refuses an app that
has a 64-bit slice, which iOS runs itself, and a bundle that carries an app
already. The result has to be signed: the outer executable only, with an
`application-identifier` that is the app's. `Guest/X.app` keeps the signature it
came with.

On the rootless jailbreak this was tried on (an iPad on iPadOS 16.7), an ad hoc
signature with `get-task-allow` and `dynamic-codesigning` is enough for the
JIT: the process is marked as debugged from the start, and the code buffer is
made without a debugger attaching.
