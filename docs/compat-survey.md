# The compatibility survey

A change to the interpreter or the bridges is a change to every app at once, and
one app at a time is no way to know what it did to the others. The survey asks
the same questions of every app there is, in three passes, and hands what it
finds to a reader in the order it should be read.

| | asks | without running | writes |
|---|---|---|---|
| `tools/compat/static_survey.py` | what each app imports, links and lowers | yes | `OUT/static/` |
| `tools/compat/crawl.py` + `ios32/GuestCrawler.swift` | what each app does when it is started and pressed | no | `OUT/crawl/` |
| `tools/compat/report.py` | both, read back worst first | yes | `OUT/report/` |

The first pass is for every app, always: it is cheap and it already names most
of what the second pass would trip over. The second is for whatever the first
cannot see -- a bridge that answers wrongly, a selector this side does not
implement, an instruction that lowers to the wrong thing, a screen that never
comes up. The third is where a person, or Claude, takes over: it counts how far
the apps got, puts each app in the first category that fits and draws each
app's screenshots onto one page.

## Running it

```
python3 -m tools.compat.static_survey CORPUS... --out OUT [--simd] [--resume]
python3 -m tools.compat.crawl --corpus OUT/static/corpus.json --udid SIM --out OUT
python3 -m tools.compat.report --out OUT
```

`--simd` disassembles every binary, which for a big app is a minute and up to
two and a half gigabytes. On a Mac short of memory that comes out of swap, and
swap comes out of the disk -- four at once took the free space from 11 GB to
3.7 GB -- so it runs one app per process, one at a time unless `--jobs` says
otherwise, starts nothing while the disk is under `--min-free-gb`, and writes
each app's result as it lands; `--resume` picks up where a stopped run left
off. Use a Python that has capstone -- `--simd` disassembles with it. On this Mac
that is `/opt/homebrew/bin/python3.14`: the shell's own `python3` does not see
it, and Homebrew's `python3` moved on to 3.15, which has none.

A crawl of part of a set -- a farm of links to some of its archives -- takes
`--keys FILE`, JSON lines with `key` and `source` such as the set's
`apps.jsonl`. A key is spelled from an archive's path, and the second archive
to spell one is called `KEY-2`, so read by itself a farm holding only that
second one calls it `KEY` and its results go under the other archive's name.
With `--keys` each app is called what the list calls its source (by real
path), and one the list does not name is said and left out. Every row of
`results.jsonl` carries `source`, the real path of what was crawled.

A corpus is any mix of `.app` bundles, `.ipa` files and directories holding
either. An `.ipa` is read where it is and never unpacked whole: the static pass
writes an app's Info.plist, executable and libraries to a scratch directory
(`--scratch`, the system's temporary directory by default) for as long as it
reads them, and the crawl writes the bundle straight into the simulator's
container. This Mac has a few gigabytes free and a corpus can be many times
that. `--exclude DIR`
keeps a directory under a root out of it -- the folder a corpus keeps its
encrypted and 64-bit-only archives in, for one. Every app gets a
key from its place in the corpus -- not its bundle identifier, which repeats
across versions -- and that key names every file written about it.

The launcher has to be installed on the simulator first. The crawl stages its
apps there a batch at a time (`--batch`, default 10), moves each app's saved
data aside before it runs so every app starts the way it did the first time
(`--keep-data` to leave it), and afterwards puts that data back and removes the
batch. A batch that would leave less than `--min-free-gb` (default 4) free is passed
over: one app of a gigabyte is no reason to leave the rest. `--resume` takes up what
was passed over.

The launcher may already hold apps a person installed, with their saved games.
The crawl is a visitor there: an app it finds installed is run in place and
left installed, an app whose identifier is installed under another name is
skipped (the launcher would start the other one), and saved data is moved to
`Documents/crawl-shelf` for the run, never deleted. What a batch staged is
listed in `Documents/crawl-staged.txt` first, so a crawl that is stopped
halfway is tidied by the next one rather than mistaken for a person's installs.

The crawl's exit status:

| status | |
|---|---|
| 0 | every app has its result |
| 2 | nothing to crawl, the launcher is not installed on the simulator, or the simulator is not set up as it must be (a missing variable is named) |
| 3 | a batch was passed over, because staging it would have left less than `--min-free-gb` free; run again with `--resume` for it |
| 4 | something -- a system dialogue -- stayed in front of the launcher; answer it and run again with `--resume` |
| 5 | the simulator's host, its container, or the mount of its files did not answer for `--host-patience` seconds (360); see below |
| 6 | `--blank-streak` apps in a row drew one colour and nothing else: the simulator's drawing is gone; see below |

After 4 and 5 the app that was running has no row in `results.jsonl`, so
`--resume` starts with it. An app the crawl could not set up a run for is not
the crawl's end: it has a row saying why, and the crawl goes on to the next --
an archive that will not unpack, `stopped/damaged-archive`, and a walk
directory (`Documents/crawl`) that could not be emptied of the last app's
files, `not-launched/crawl-directory-not-emptied`, with what it holds in its
`message`.

A simulator can go on running apps while every picture of it is a single
colour, and a crawl that does not notice uses the set up on it: each app gets a
row saying it drew nothing, and `--resume` passes over it. So the row of an app
at stage 1 (below) is held back until another app draws. When `--blank-streak`
(default 5) of them wait, the crawl says which they are and stops with 6, with
none of them in `results.jsonl`: look at a picture, start the simulator again,
and `--resume` runs them again. A streak that ends sooner, or that the end of
the crawl cuts short, is written as it is. An app that did not start, or could
not be run, neither ends a streak nor counts in one. Five, because in some
27,000 results of simulators that drew, a crawl of a whole set never had more
than two such apps in a row, and three only where the apps had been picked for
drawing nothing; all but two of the 92 crawls that ran on a simulator that did
not draw would have stopped there, and those two were of four apps each. A
set that does hold five such apps in a row goes on with `--blank-streak 0`,
which never stops.

### A simulator on another host

`--udid simbox:NAME` crawls on phone NAME of x86Sim on another machine -- a
Linux PC whose iOS simulators run in a rootless podman container -- instead of
one of this Mac's, so more crawls can run at once. The launcher is installed
there as on a Mac. The crawl runs x86sim's CLI in the container over ssh
(`get_app_container`, `launch` with `--env K=V` for each variable, `terminate`,
`io screenshot`), and reaches the container's files through a mount of its
`/data` volume. Everything about the host is in the environment, never in the
tree:

| variable | |
|---|---|
| `IOS32_SIMBOX_SSH` | `user@host` |
| `IOS32_SIMBOX_SSH_OPTS` | more ssh options, split as a shell would (`-o IdentityAgent=/path`). They come before the crawl's own, and ssh keeps the first value it is given, so they win |
| `IOS32_SIMBOX_MOUNT` | the Mac's path of the container's `/data`: `/data/REST` there is `MOUNT/REST` here |
| `IOS32_SIMBOX_VOLUME` | the host's path of the same volume (podman's `.../volumes/NAME/_data`): `/data/REST` is `VOLUME/REST` there |
| `IOS32_SIMBOX_EXEC` | optional: how x86sim is run in the container, `podman exec -i -e APPIMAGE_EXTRACT_AND_RUN=1 simbox /data/simbox/engine/x86sim/current/x86sim.AppImage` unless it says otherwise. Its last word is the program; the words before it run `kill -0 PID` in the container, which is how the launcher's pid is asked after |

A missing one stops the crawl with exit 2, naming it. Each command's words are
quoted for the host's shell, so `--env` values and `--launch-arg` words with
spaces, brackets or quotes (`-AppleLanguages "(ja)"`) arrive as given.

The mount is sshfs (FUSE-T's sshfs 2.9), with caching off so the lines the walk
appends to `crawl.jsonl` and the log are seen as they are written:

```
sshfs -o cache=no,reconnect,noappledouble,noattrcache,attr_timeout=0,entry_timeout=0,negative_timeout=0,hard_remove \
      [-o ssh_command='ssh IOS32_SIMBOX_SSH_OPTS'] user@host:VOLUME MOUNT
```

With attribute caching on, an appended line was seen about 15 s late; with
these options, within 0.3 s. `hard_remove` has an unlink remove the file:
without it libfuse renames a file it believes is still open to `.fuse_hidden*`
and removes that only at the file's release, which over FUSE-T's NFS can come
after the unlink of a file the Mac wrote, and the crawl then found the walk's
directory it had emptied still holding one. The options of
`IOS32_SIMBOX_SSH_OPTS` reach sshfs through `-o ssh_command=...`.

The crawl's renames, its reads of the walk's lines and the log, the screenshots
and a single image go through the mount. A bundle does not: through the mount
each file costs a round trip, and an app of a few hundred files took over a
minute to stage. It is
made in a temporary directory on the Mac and sent as one `tar` stream over ssh
into `VOLUME/.../Documents/apps` -- the Mac's tar told to write nothing of its
own (no `._` file per extended attribute, which the host's tar would write into
the bundle) -- and removed by one `rm -rf` on the host, with `chmod -R u+rwX`
and `rm` again for a directory a guest made unreadable. That `rm` takes only a
path under `VOLUME/x86sim/var/` ending in `Documents/apps/NAME.app` or
`Documents/images/NAME_app`, or a container's walk directory,
`VOLUME/x86sim/var/DEVICE/data/Containers/Data/Application/UUID/Documents/crawl`
and no other path of that name, with no empty, `.` or `..` part, and refuses
anything else. A guest's saved data (`Documents/data`, `tmp`) is still moved
and removed through the mount, and so is the walk's directory before each app;
what the mount leaves in that directory -- a `.fuse_hidden*` file, on a mount
without `hard_remove` -- is said and removed by that `rm` on the host.

Every ssh command shares one connection (ControlMaster), whose socket is a
short name in a private directory: a Unix socket's path holds 104 bytes, ssh
adds 17 while it makes one, and a longer path fails every command with exit 255
-- so one longer than 80 bytes is refused with exit 2 before anything runs. The
launcher's pid is asked after at most every 3 s, not at each of the crawl's five
looks a second. A screenshot is written under the container's `/data/home` with
a name of the phone's and the shot's, moved to OUT, and removed there whether or
not the move worked. `sample` is not taken: the launcher is the other host's
process, so a stuck app has no `sample.txt`. `--display` is refused; a phone
has one display.

A host that does not answer -- ssh's own failure (exit 255) or a command that
does not finish -- is asked again, with a wait growing to 30 s, for
`--host-patience` seconds (360: a busy host has gone four minutes without
answering and come back). So is a container that is not running: a command
run in it through `IOS32_SIMBOX_EXEC` (x86sim's, and `kill -0`) that podman
itself refuses, exit 125 ("container ... is not running", "no such
container"), is no answer either -- taken as one, it left launch without a pid
and made every app a `process-gone` within seconds. A command run on the host
itself (`tar`, `rm`, `chmod`) keeps its own meaning of every code but ssh's. Past that the crawl stops with exit 5 and writes no
result for the app it was running, so `--resume` runs it again. The mount is
looked at by `stat` in a process of its own with a 10 s timeout, at the start
and before each batch, because a call into a FUSE mount whose host has gone can
block the process that makes it; one that does not answer stops the crawl the
same way, and one that answers that it is not there at the start is the
setting's mistake, exit 2. On exit 5 the crawl puts the running app's saved data
back if the mount still answers; the bundles the batch staged stay listed in
`Documents/crawl-staged.txt`, and the next run removes them before it starts.

A simulator of this Mac's is asked with a limit too: a `simctl` that has not
finished in 300 s stops the crawl with the same exit 5, and a `sample` of a stuck
launcher that has not in 60 s is done without. Nothing need be wrong with the
simulator. A debugger attached to anything on the Mac while `DevToolsSecurity`
says that developer mode is disabled asks for a password, and until somebody
answers, or for as long as the screen is locked, every launch and every `sample`
waits behind the question.

## The crawl

The walk is the launcher's crawler, which is in a build only when it is asked
for: `IOS32_CRAWLER=1` on the xcodebuild line (it presses with UIKit's private
setters, so the launcher a person runs has none). A launcher built without it
logs `IOS32_CRAWL is set, but this build has no crawler` when asked for a walk,
and `crawl.py` stops at that line rather than wait out every app.

`IOS32_CRAWL` turns the autolaunch into a walk. Once the app is up the launcher
reads the guest's windows, picks something on the screen it has not pressed
yet, presses it, waits for the screen to hold still, and writes down what it did
and what came of it. Its settings ride in the variable as `key=value,...`;
`crawl.py` passes the common ones as options:

| setting | meaning | default |
|---|---|---|
| `steps` | presses before stopping | 60 |
| `seconds` | wall-clock budget once the app is up | 240 |
| `boot` | seconds to leave the app alone first | 4 |
| `settle` | seconds the view tree must hold still | 1.2 |
| `patience` | longest wait for it to | 6 |
| `motion` | longest wait, once the tree holds, for the guest's animations to end | 3 |
| `restarts` | times to start the app again when it is stuck | 1 |
| `stuck` | presses in a row that change nothing before giving up on a screen; a drawn one that is all the walk has found is pressed to the last of its close grid first | 6 |
| `seed` | the order of equally good choices | 1 |

What it presses, best first: the buttons of an alert (which is modal, so
nothing else is offered while one is up), controls, table and collection cells,
the links of a web page (read by a script in a world of its own; none in a
form, none that leaves for another app), views with a tap recogniser, the words
on a GL or self-drawn surface, guest views that read their own touches, and a
grid of points over GL surfaces and over big self-touching views. A part that a
view in front of it takes the touch of is left out. Within the best kind it
takes one it has not pressed on this screen, forward before back. When
everything here has been pressed it takes a way back -- a navigation bar's
leading button, or a title like 戻る or Cancel -- or, when there is none,
whatever it has seen lead to a screen it left with something on it not pressed,
by the fewest presses. When there is no such way either, and the screen is one
the app draws itself, it presses up to four places there twice over, half a
second apart, words first: a menu a game draws often takes the first touch as a
choice and the second as the answer. Only then does it start the app again. And
where nothing is left after that and it has found fewer than six screens, it
goes back once to those it gave up on after `stuck` presses, and presses them
to the last of their close grids.

A field or a text view with the keyboard up is given a name, key by key: the
delegate is asked about each, as the keyboard asks it, and about the return
key.

The words are read off each screenshot by the driver (`tools/compat/ocr.swift`,
Vision, Japanese and English) and handed back with the picture's hash, one
`text<TAB>x<TAB>y<TAB>word` line each, in the scene's points. Nothing on a GL
surface says where its buttons are, and the grid alone misses a game's whose
buttons are 25 points tall and sit between the grid's rows: the walk presses
six times, sees one screen and gives up. Almost every game button
has a word on it. Only short ones are kept (two to twelve characters, with a
letter or kana in them), and only those that land inside the drawn view, which
leaves out the launcher's own close button. `--no-ocr` turns this off.

A screen whose candidates are used up is given `dwell` seconds (60) from when it
was first seen before the app is started again, because a press that changes
nothing on a loading screen is not news: an app's first start can unpack
behind a spinner for over a minute. And while the launcher is not the app in front --
the simulator is shared -- the walk waits rather than pressing and photographing
something else.

A screen is known by its view tree and its controller chain. A GL screen is the
same tree whether it shows the title or the game, so for a screen that is
mostly GL the screenshot's hash is part of its identity; the driver computes it
and hands it back with each screenshot.

The walk reads a screen before its picture is taken and presses after the
picture comes back, which is a second and a half on a quiet host and several
seconds on a busy one. So just before it presses it looks again at what it
picked: still in its window, shown, taking touches all the way up, and under
the point. If it is not -- a toolbar that hides itself three seconds after it
was shown has gone by the time a slow picture returns, and the press would
land on the page under it -- nothing is pressed, and the screen is marked as
one that does not last as long as its picture: the next time it comes, it is
pressed as soon as it holds still, with the words of its first picture and no
new one (its state line says `"pictured": false`). That is done once a screen;
a pick that has gone even then is pressed anyway. A GL screen, whose key needs
its picture, is always pictured.

The tree it waits on is the model's, where an animation puts things from its
first frame: a page sliding in reads as still the whole time it slides, and
UIKit gives a view an animation is moving no touches unless the animation
allows them. So once the tree has held for `settle`, the walk also waits for
the guest's animations to end -- any layer in the guest's windows with an
animation that has begun, has not ended, lasts under ten seconds and does not
repeat -- for at most `motion` seconds more; a spinner or a minute-long
progress bar is not waited for. When the guest is still animating after
`motion`, the walk presses anyway and its log has a note saying so.

The press is a real touch, made through `-[UIApplication sendEvent:]` the way
KIF makes one (`ios32/CrawlTouch.m`), so it goes through hit testing, the
recognisers and the responder chain like a person's. Where a private piece that
needs is missing, the first line of `crawl.jsonl` names it and the crawl falls
back to what UIKit itself would have called for the touch: a control's actions,
a table's selection, an alert's handler. Views that only take real touches are
then reported as `unpressable`.

It never changes a guest view by setting it. It never presses a title that buys,
deletes or reaches someone outside the simulator (購入, 課金, 削除, リセット,
ログアウト; 送信, 投稿, 報告, シェア, 招待, 注文, 予約 and the rest, and their English).
An app whose server is still alive would otherwise get a report or a post from
the crawl. While it
walks, a guest's `openURL:` to anything outside the app is refused and logged,
because the App Store or Safari in front of the launcher would leave every later
screenshot showing them.

## What comes out

```
OUT/static/corpus.json        the apps, as found (archives by path)
OUT/static/apps/KEY.json      one app's binary, bundle and unanswered imports
OUT/static/summary.md         gaps ranked by how many apps they stop
OUT/crawl/results.jsonl       one verdict per app, appended as it goes (--resume)
OUT/crawl/KEY/crawl.jsonl     the walk: start, state, shot, press, restart, ended
OUT/crawl/KEY/ios32.log       the launcher's log, with a line per press in it
OUT/crawl/KEY/shots/NNN.png   a screenshot per step, turned upright
OUT/crawl/KEY/sample.txt      where the process was, when it stopped making progress (a Mac's simulator)
OUT/report/triage.md          every app in its category, gaps ranked by apps
OUT/report/sheets/KEY.jpg     an app's screenshots on one page
```

### How far an app got

An app is judged by its pictures and by what came of each press, not by how many
screens the walk counted: a guest that animates goes from one to the next with
nobody pressing, and one that draws a single colour has view trees that differ
all the same. `tools/compat/stages.py` works it out, the crawl writes it into the
app's row, and the report works it out from `crawl.jsonl` and the log for a row
from before that.

| `stage` | |
|---|---|
| 0 | it did not start, hung at its launch, or no picture of it was taken |
| 1 | every picture is one colour (the brightness of its 9x8 grid spreads less than 3) |
| 2 | it draws, and no press changed anything |
| 3 | presses change it, and it has fewer than four looks |
| 4 | it has four looks or more |

A look is a picture whose hash is more than 10 of 64 bits from every look before
it (`looks`), leaving out pictures of one colour. A press is answered when,
before the next one, there is a screen with another key than the pressed one's,
or a picture more than 10 bits from the last one before the press (`answered`).

What went wrong is listed beside the stage, in `defects`: an app can get to
stage 4 and die there.

| defect | |
|---|---|
| `died` | the process went, or the runtime said the guest died |
| `hung` | the main thread stayed away from its run loop for 30 s or more, the walk stopped making progress or ran out of time, or the launch hung |
| `unimplemented`, `no_bridge`, `not_lowered`, `unrecognized`, `uncaught` | the runtime said it met something it does not implement: an import, a call with no bridge, an instruction, a selector, an exception nothing caught |
| `odd-aspect` | the view the guest draws in has, in most of the pictures, the shape of no device's screen (3:2, 4:3 or 16:9, either way up), nor the host's own, nor a square; `aspect` has it. A hint only: some guests make their view so, as one that leaves the status bar's 20 points out does |

### An app whose server is gone

Many of these apps ask a server for something before they go on, and the server
no longer exists. Stopping there is what the app does on a phone today, so it is
the right behaviour and no fault of the emulator's. An app at stage 1, 2 or 3,
with no defect but `odd-aspect`, whose log has a failed request to a server of
its own, is set apart as `server`, and `held_by_server` in its row has the first
one or two failures, each with its code and its address without the query:

```
host not found (-1003): http://game.example.com/start
HTTP 404: http://game.example.com/config
```

That is a guess. The log says that the request failed, not that the app was
waiting for it, so look at the request and at the app's sheet before believing
it. What the log can tell apart, and what is counted:

- The bridge's `net:` lines have each request (`GET ADDRESS`), the status the
  guest read (`200 ADDRESS`), and the errors it was handed or asked about
  (`NSURLErrorDomain -1003`). A failure is a status of 400 or over, or an error
  of a name that does not resolve, a connection refused, lost or timed out, a
  certificate, a redirect, or an answer that cannot be read. A row's `network`
  signal alone is not one: it has errors of every kind, and no statuses.
- Not counted, for no server is behind them: a request the guest cancelled,
  something that is no address, the host being offline, a file, Game Center, the
  store, and ASIHTTPRequest's "Unable to create read stream", which is this
  side giving the guest no stream.
- Not counted either: services an app only has beside it -- advertising,
  statistics, crash reports, notices, score boards (`SIDE_SERVICES`, and what is
  called `ads`, `stats`, `tracking` and the like in an address). They are the
  first to have gone, many apps ask one, and few wait for it; counted, they more
  than doubled the apps set apart, with whatever the emulator stopped among them.
- A failure that reaches the guest another way -- a web view's error it does not
  ask about, a socket of its own (`IOS32_NETWATCH=1` logs those),
  `dataWithContentsOfURL:` answering nil -- leaves no line, nor does one after
  the few dozen lines the bridge writes of a guest's network. Such an app stays
  at its stage.

### The categories

`triage.md` begins with how many apps got to each stage and how many have each
defect. Then each app is in the first category that fits: a defect, in the order
above; `stage 0` to `stage 3`, for an app nothing says more about; `server`;
`stage 4`, which is an app that works as far as a crawl can tell; and `not
measured`, for one that was not run or whose walk is gone. An app with several
defects is named under each. `odd-aspect` has a list of its own, and its apps are
in their category as well. What the runtime says it cannot do is certainly the
emulator's.

## Reading it

Start with the gap table in `triage.md`: one missing import that stops forty
apps is one fix. Then each category in order, with the app's sheet open beside
it -- a page of small screens is enough to tell a dialogue that never closed
from a game that is waiting, and a black screen from a dark one. The log has a
`crawl: step N` line before whatever the runtime said about that press.

## Not yet

- The touch synthesis is KIF's recipe, and on iOS 27 it is `real`: the first
  crawl, on 2026-10-25, said so in its first line for every app.
- No text is typed, nothing is dragged or swiped, and there is one finger. A
  name entry drawn in GL (a first screen that asks for one) is as far as a
  walk goes.
- A screen's identity is its tree and its picture, so a novel game whose text
  advances under the same picture reads as a screen that did not change.
- An iPhone Duo has two displays; pass `--display` for the one that is on.
- On a simbox, a host that stops answering for less than `--host-patience`
  is waited for, and the app's own limits (`--quiet`, the boot and launch
  timeouts) count that time too: a long stall can end an app as
  `no-progress`. And while an app runs, the walk's lines are read through
  the mount five times a second; a mount that stalls then holds the crawl
  for as long as sshfs itself waits.
- Apps whose servers are gone mostly stop at their first dialogue. They are
  `server`, not failures, but the walk behind that dialogue is short.
