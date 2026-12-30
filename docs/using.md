# Using Purple Emulator

What the launcher does with an app once it is given one, where an app's files
are, and what Settings offer. The names of buttons and settings are given in
English here; the launcher is in Japanese on a device set to Japanese.

## Adding and opening an app

The apps are a grid of icons. To add one, press **Edit** and then **＋** (Add)
and pick an `.ipa` or a `.app`, or open an `.ipa` from the Files app or a share
sheet. The executable has to be decrypted and to carry a 32-bit ARM slice; one
that is encrypted, or 64-bit only, is refused with a reason.

An app arrives without an image and is converted the first time it is opened,
behind a progress bar. It is converted again by itself when a newer Purple
Emulator converts differently, or when its bundle has been replaced; **Convert
again** in the icon's menu does it by hand.

A long press on an icon (a firm press on a phone with 3D Touch) opens its menu.
A finger kept on the icon a second after the menu has come up -- a second and a
half from the touch -- closes the menu and puts the grid in edit mode, as the
home screen does. There each icon has a badge that deletes it, asking whether
the app's settings and other data go with it (**Delete only the app** or
**Delete everything**). A tap anywhere off the icons, or going to Settings, ends
edit mode, as **Done** does.

## While an app runs

The **✕** asks whether to stop the app (**Stop**) or to restart it
(**Restart**). A restart goes straight to the launch screen and its progress
bar, without the list. Where the ✕ lies over the app's picture, or over a screen
of the system's that the app opened and that reaches its corner, such as the
camera, it is pressed by a hold of two seconds, so a tap there is still the
app's or the screen's.

On the iPhone Duo closed, and open and turned, the ✕ is in the system's vertical
bar beside the app, where the ＋ is while editing. Open and upright, it is at the
right end of the launcher's bar in the status bar's row above the app, with
nothing else of the launcher's there. A tap there asks, a notice the app has up
included.

A running app turns with the device where it said it would on a device of its
own day: between the two landscapes for any landscape app, upside down only on
an iPad. One that starts upright and names a landscape is turned to the way the
device is held as soon as it has launched ([uikit.md](uikit.md), "A device
turned after the launch"). One that turns itself, with a button of its own for
the whole screen, takes the launcher with it until the device is next turned.

## Where files are

All of it is in the launcher's `Documents`, which the Files app shows.

| Path | What |
| --- | --- |
| `apps/X.app` | The app, as it was added. |
| `images/` | What was made of the apps. It can be made again, and is not backed up ([image-format.md](image-format.md)). |
| `data/<bundle id>/Documents`, `.../Library` | The app's own files. |
| `data/<bundle id>/Keychain` | Its keychain. |
| `mods/<bundle id>/` | Files that stand in for the app's own; see below. |
| `ios32.log` | The log. **Send the logs** in Settings shares it. |

Files written by an older host under `documents`, `library` and
`Library/Keychain` are moved on the app's next launch
([migrations.md](migrations.md)).

### Mods

**Create mod folder** in an icon's menu makes `mods/<bundle id>/`; a launch never
does. In it, `app` stands in for files of the bundle, `Documents` and `Library`
for files of the app's own directories, and a MobileSubstrate tweak goes in
`dylib` ([findings-tweaks.md](findings-tweaks.md)).

## Settings

Each setting says under it what it does. What needs more words than fit there:

### Show system information

It puts up to three numbers over a running app, sampled twice a second and not
at all while the switch is off: one line at the top left of an upright screen,
three at the bottom right of a turned one.

- `FPS: 60`: the pictures the app finished in a second.
- `CPU: 50%`: the processor time the app used, with one core as 100%. It is time
  and not work, so the same work reads higher on the efficiency cores or at a low
  clock.
- `GPU: 50%`: the share of the time the GPU spent on what the Metal renderer
  handed it, from Metal's own times. There is no GPU line under OpenGL ES, where
  nothing an app may ask says what it spent.

The log says more, every ten seconds of a running app: which host thread spent
the processor time, and the instructions, cycles, clock and power behind it
([debugging.md](debugging.md)).

### How apps run: the JIT

The setting is there in a build with the JIT ([building.md](building.md), "The
two builds") wherever the process can run code it generated. On a phone or an
iPad that takes two things:

- **A copy signed for development**, with a development certificate and profile
  of your own Apple ID, as AltStore and SideStore sign. That signature gives the
  copy `get-task-allow`, without which no debugger can attach to it: Settings
  then have no **How apps run** at all, and everything is interpreted.
- **StikDebug** on the device, with its `universal.js` script on iOS 26 and
  later. A process runs code it generated only after a debugger has attached to
  it.

Then:

1. Open Purple Emu. Under **How apps run**, Settings show **JIT** /
   **Interpreter** with Interpreter chosen and greyed. Apps run interpreted
   meanwhile.
2. Press **Open StikDebug** under the picker. It opens StikDebug with a request
   to attach to this very process
   (`stikdebug://enable-jit?bundle-id=...&pid=...`, and on iOS 26 and later
   `&script-name=universal.js`: the script that answers an app's request to have
   its JIT memory prepared, which the app makes as soon as it sees the debugger;
   StikDebug is then sent away by the app itself). The button is there only
   while the JIT is waiting and only where StikDebug is installed. Attaching
   StikDebug to Purple Emu from StikDebug's own list comes to the same.
3. Back in the app the button has gone and the picker can be changed, with JIT
   chosen unless Interpreter was. Nothing is relaunched, and apps launched from
   then on run in the JIT. The setting follows what the process can do, not what
   was pressed.

The log says each step as it is taken (`ios32: JIT on this device: ...`,
`ios32: JIT: ...`), so a log that stops short says where. The launch says which
engine ran, and why, on the line `ios32: engine: ...`; where a session that ran
in the JIT ends, the line `ios32: <bundle id>'s JIT is gone with its image: ...`
says what it did ([debugging.md](debugging.md) says how to read both).
`IOS32_ENGINE=jit|interpreter` in the environment beats the setting.

Do not run such a build under Xcode's own debugger on iOS 26 and later: it is a
debugger attached, it is asked, and it stops there and answers nothing.

### Licenses

The app's own licence first, then what the app is made of that someone else
wrote, each with its version and the licence it is used under, and its text a
tap away. A text is shown by its paragraphs, not by the lines it was published
in, and can be selected and copied as shown ([licences.md](licences.md) says how
the list is made).
