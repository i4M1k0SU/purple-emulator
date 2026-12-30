#!/usr/bin/env python3
"""Every app of a corpus, launched in turn and walked by the launcher's crawler.

    python3 -m tools.compat.crawl CORPUS... --udid SIM --out OUT [options]

For each app, in a fresh launcher process:

  1. its bundle is put in the launcher's Documents/apps with a converted image
     (one kept in OUT/images or made in build/apps from this same executable,
     by its size and CRC-32, or converted by the launcher itself the way a
     person's opening it does -- and kept in OUT/images for next time, with a record
     of the executable beside it), and its saved data is cleared so it starts
     the way it did the first time;
  2. the launcher is started with IOS32_AUTOLAUNCH naming it and IOS32_CRAWL
     set, and GuestCrawler walks it (ios32/GuestCrawler.swift);
  3. every time the crawler asks for a screenshot this takes one with simctl
     (or x86sim), turns it the way the interface is, and answers with the
     picture of where the guest drew, which is how the crawler tells two GL
     screens apart;
  4. the crawl's own log, the launcher's ios32.log and any crash record are
     kept under OUT/crawl/<key>/, and one verdict line goes to
     OUT/crawl/results.jsonl: how far the app got, what went wrong, and
     whether a server that is gone is what it stopped at (stages.py).

Apps are staged a batch at a time and removed again afterwards, because a few
hundred bundles do not fit on this disk at once (one app alone can be several
hundred megabytes in the simulator). Two apps that share a bundle identifier are never in one batch: the
launcher finds an app by identifier and would start the wrong one.

A process per app rather than one long run, because a crash then belongs to the
app that caused it. The other question -- what a run of many apps in one
process leaves behind -- is the one tools/sweep.py and the leak measurements
ask, and is kept apart from this.

Nothing here passes or fails an app. What comes out is evidence; reading it is
tools/compat/report.py's job and then a person's.

The simulator is one of this Mac's (--udid UDID, or booted), driven by simctl,
or a phone of x86Sim's on another host (--udid simbox:NAME), driven by its CLI
over ssh with the container's files seen through a mount and set up by the
IOS32_SIMBOX_* variables: see Simbox and docs/compat-survey.md.

The exit status: 0 once every app has its result; 2 when there is nothing to
crawl, the launcher is not installed, or the simulator is not set up as it must
be (a missing IOS32_SIMBOX_* variable is named); 3 when a batch was passed over
because staging it would have left less than --min-free-gb free; 4 when something stayed in front of
the launcher; 5 when the simulator's host, its container, or the mount of its
files did not answer for --host-patience seconds; 6 when --blank-streak apps in
a row drew nothing but one colour, which is the simulator's drawing gone and
not the apps'. After 4 and 5 the app that was running has no result, and after
6 none of the streak has, so --resume starts with them.
"""

from __future__ import annotations

import argparse
import json
import os
import plistlib
import re
import shlex
import shutil
import struct
import subprocess
import sys
import tempfile
import time
import zipfile
import zlib
from pathlib import Path, PurePosixPath

ROOT = Path(__file__).resolve().parents[2]
if str(ROOT) not in sys.path:
    sys.path.insert(0, str(ROOT))

from tools import packed_image  # noqa: E402
from tools.compat import stages  # noqa: E402
from tools.compat.corpus import (App, discover, extract, member_name, members,  # noqa: E402
                                 same_name)

HOST = "jp.i4m1k0su.ios32"


# --------------------------------------------------------------- simulator
#
# The simulator is chosen once, by --udid, and asked the same few things
# whichever it is: Simctl, one of this Mac's, through `xcrun simctl`; or
# Simbox (--udid simbox:NAME), a phone of x86Sim's on another host, through
# its CLI over ssh, with the container's files seen through a mount. What the
# crawl shelves, reads and writes is a path either way; a bundle, made or
# removed, is asked of the simulator (write_bundle, remove_tree,
# remove_images), since a mount pays a round trip for each of its files, and
# so is the walk's directory emptied for the next app (remove_crawl), which a
# mount can fail to empty.

def launched_pid(said: str) -> int | None:
    """The pid in a launch's answer, `BUNDLEID: PID` from simctl and x86sim alike."""
    m = re.search(r":\s*(\d+)\s*$", said.strip())
    return int(m.group(1)) if m else None


class Misconfigured(Exception):
    """A simulator that cannot be driven as it is set up: said, and the crawl exits 2."""


class HostGone(Exception):
    """The simulator, its host, its container, or the mount its files are seen
    through did not answer for as long as the crawl waits for one: not the
    app's doing. The crawl stops with exit 5 and records nothing for the app it
    was running."""


class ThisDisk:
    """A container on this Mac's own disk: its files written, removed and
    looked at in place, and always answering."""

    def write_bundle(self, dest: Path, write) -> None:
        """A bundle made at `dest` by write(path)."""
        write(dest)

    def remove_tree(self, path: Path) -> None:
        """A staged bundle removed, whatever the guest wrote into it."""
        remove_tree(path)

    def remove_images(self, path: Path) -> None:
        """A bundle's directory under Documents/images removed."""
        shutil.rmtree(path, ignore_errors=True)

    def remove_crawl(self, path: Path) -> None:
        """Documents/crawl removed, with what the last app's walk left in it.
        Whatever stays is run_one's to say (fresh_walk_directory)."""
        shutil.rmtree(path, ignore_errors=True)

    def reach(self, path: Path, waiting: bool = True) -> bool:
        return True

    def probe(self, path: Path) -> bool | None:
        return True


# Seconds: how long simctl may take over one command, and `sample` over a
# launcher. A launch on a Mac that is building something is a minute at the
# worst; one that has not come back in five never does.
SIMCTL_SECONDS = 300.0
SAMPLE_SECONDS = 60.0


class Simctl(ThisDisk):
    """A simulator of this Mac's, driven by `xcrun simctl` as it always was.

    A command that does not finish is the simulator not answering, and stops
    the crawl as a simbox host's silence does. One dialogue on the Mac's screen
    is enough: a debugger that asked for a password had every launch on every
    simulator wait behind it for as long as nobody answered."""

    def __init__(self, udid: str, run=None) -> None:
        self.udid = udid
        self.run = run or subprocess.run

    def simctl(self, *words: str, **how):
        try:
            return self.run(["xcrun", "simctl", *words], capture_output=True, text=True,
                            timeout=SIMCTL_SECONDS, **how)
        except subprocess.TimeoutExpired:
            raise HostGone(f"the simulator did not answer `simctl {words[0]}` for "
                           f"{SIMCTL_SECONDS:.0f} s") from None

    def container(self, host: str) -> Path | None:
        r = self.simctl("get_app_container", self.udid, host, "data")
        return Path(r.stdout.strip()) if r.returncode == 0 and r.stdout.strip() else None

    def terminate(self, host: str) -> None:
        self.simctl("terminate", self.udid, host)

    def launch(self, host: str, env: dict[str, str],
               arguments: list[str] | None = None) -> int | None:
        """Start the launcher with `env` in its environment and `arguments` on its
        command line (-AppleLanguages "(en)" and the like); its pid, if it said one."""
        child = {f"SIMCTL_CHILD_{k}": v for k, v in env.items()}
        r = self.simctl("launch", "--terminate-running-process", self.udid, host,
                        *(arguments or []), env={**os.environ, **child})
        return launched_pid(r.stdout)

    def bring_back(self, host: str) -> None:
        """Put the launcher in front again, as it is: a launch of a running app
        without --terminate-running-process activates the process there is."""
        self.simctl("launch", self.udid, host)

    def screenshot(self, path: Path, display: str | None) -> bool:
        which = [f"--display={display}"] if display else []
        r = self.simctl("io", self.udid, "screenshot", *which, str(path))
        return r.returncode == 0 and path.exists()

    def alive(self, pid: int | None) -> bool:
        # A simulator's processes are the Mac's own, so the Mac can ask.
        if not pid:
            return False
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            return False
        except PermissionError:
            return True
        return True

    def sample(self, pid: int, path: Path) -> None:
        """Where a stuck launcher is, from the outside, before it is ended: no
        more than a help, and done without where it does not come."""
        try:
            self.run(["sample", str(pid), "3", "-file", str(path)], capture_output=True,
                     timeout=SAMPLE_SECONDS)
        except subprocess.TimeoutExpired:
            print(f"sample did not answer for {SAMPLE_SECONDS:.0f} s", flush=True)

    def close(self) -> None:
        pass


SIMBOX = "simbox:"
# How x86sim is run on the host, in its container, unless IOS32_SIMBOX_EXEC
# says otherwise. Its last word is the program; the words before it run any
# command in the container, which is how the launcher's pid is asked after.
SIMBOX_EXEC = ("podman exec -i -e APPIMAGE_EXTRACT_AND_RUN=1 simbox "
               "/data/simbox/engine/x86sim/current/x86sim.AppImage")
# The ssh options the crawl adds after the person's own (IOS32_SIMBOX_SSH_OPTS,
# which come first and so win, ssh taking the first value it is given). Never
# a password prompt, which nobody is there to answer; a host that has stopped
# answering found out in seconds rather than at TCP's leisure; and one
# connection shared by every command, each of which would otherwise pay for
# its own handshake.
SSH_OWN = ["-o", "BatchMode=yes", "-o", "ConnectTimeout=15",
           "-o", "ServerAliveInterval=5", "-o", "ServerAliveCountMax=3",
           "-o", "ControlMaster=auto", "-o", "ControlPersist=60"]
# A Unix socket's path holds 104 bytes, and ssh makes the control socket under
# its path with 17 more (".XXXXXXXXXXXXXXXX") before it renames it; a longer
# one fails every command with exit 255, which would read as a host that does
# not answer. So the path is a fixed short name in a private directory, and
# held under this.
CONTROL_PATH_LONGEST = 80
CONTROL_DIR_PREFIX = "i32ssh-"
# Seconds: how long a host, or the mount, may go without answering before the
# crawl stops (--host-patience); one command's wait for its answer; one look
# at the mount's; and how often the launcher's pid is asked after.
HOST_PATIENCE = 360.0
SSH_SECONDS = 90.0
# The exit codes that are no answer: ssh's own failure, and podman's own
# ("container ... is not running", "no such container") for a command run in
# the container.
SSH_FAILED = 255
PODMAN_FAILED = 125
PROBE_SECONDS = 10.0
ALIVE_EVERY = 3.0
# A bundle's whole stream to the host: a big app is a few hundred megabytes.
SEND_SECONDS = 1800.0
# The Mac's tar, writing nothing of the Mac's own: no ._ AppleDouble member
# per file with an extended attribute (COPYFILE_DISABLE and
# --no-mac-metadata), no xattr, ACL or flag headers. The host's tar would
# write each ._ member into the bundle as a file.
PACK = ["tar", "--no-mac-metadata", "--no-xattrs", "--no-acls", "--no-fflags"]
# The walk's directory, the one path of its name the rm on the host takes: its
# parts under the volume, None where any one part may be (the device, and the
# container's UUID). See Simbox.refusal.
CONTAINERS_CRAWL = ("x86sim", "var", None, "data", "Containers", "Data", "Application", None,
                    "Documents", "crawl")


def control_base(tmp: str) -> str:
    """Where ssh's control directory goes: the temporary directory when the
    socket's path fits under it, and /tmp when it does not (a TMPDIR deep in
    /var/folders, or a scratch directory, can be too long)."""
    longest = len(tmp.rstrip("/")) + len(f"/{CONTROL_DIR_PREFIX}XXXXXXXX/cm")
    return tmp if longest <= CONTROL_PATH_LONGEST else "/tmp"


def answers_within(argv: list[str], seconds: float) -> bool | None:
    """Whether a command succeeded, or None when it had not finished in
    `seconds`: it is then killed, and waited for only a moment, since one stuck
    in a file system may not go until the file system lets it."""
    try:
        p = subprocess.Popen(argv, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                             stderr=subprocess.DEVNULL)
    except OSError:
        return False
    try:
        return p.wait(timeout=seconds) == 0
    except subprocess.TimeoutExpired:
        p.kill()
        try:
            p.wait(timeout=1)
        except subprocess.TimeoutExpired:
            pass
        return None


class Simbox:
    """A phone of x86Sim's on another host, `--udid simbox:NAME`.

    Its CLI answers as simctl does (get_app_container, launch, terminate, io
    screenshot), run in its container over ssh; its paths are the container's,
    whose /data is a volume on the host (IOS32_SIMBOX_VOLUME) that the Mac sees
    through a mount (IOS32_SIMBOX_MOUNT): /data/REST in the container is
    VOLUME/REST on the host and MOUNT/REST here. A command's words are quoted
    for the remote shell, so an environment value or a launch argument holding
    spaces, brackets or quotes arrives as it was given.

    The crawl's files go through the mount -- its renames, its reads of the
    walk's lines and the log, a single image -- except a bundle's many files:
    through the mount each costs a round trip, a quarter of a second, and one
    app of 289 files took 75 s to stage. A bundle is made here and sent in one
    tar stream over ssh, and removed by one rm on the host, which takes only a
    staged bundle's path or its images', or the container's Documents/crawl
    when the mount has left something in it (refusal, remove_crawl).

    A host that does not answer -- ssh's own failure, exit 255, or no answer in
    SSH_SECONDS -- is asked again with a growing wait, and once it has gone
    unanswered for `patience` seconds every question raises HostGone at once.
    So is a container that is not running: a command run in it (through
    IOS32_SIMBOX_EXEC: x86sim's, and kill) that podman itself refuses, exit
    125, is no answer, where it read as one and made every app a false
    process-gone in seconds. A command run on the host itself (tar, rm,
    chmod) keeps its own meaning of every code but ssh's.
    The mount is looked at in a process of its own, with a timeout, because a
    call into a FUSE mount whose host has gone can block whoever makes it.
    """

    def __init__(self, phone: str, destination: str, options: list[str], mount: Path,
                 volume: str, prefix: list[str], control: str, *, made: str | None = None,
                 patience: float = HOST_PATIENCE, run=None, popen=None, sleep=None,
                 clock=None, look=None) -> None:
        self.phone, self.destination, self.options = phone, destination, options
        self.mount, self.volume = mount, volume
        self.prefix, self.control = prefix, control
        self.made = made                  # the control directory, if this made it
        self.patience = patience
        self.run = run or subprocess.run
        self.popen = popen or subprocess.Popen
        self.sleep = sleep or time.sleep
        self.clock = clock or time.monotonic
        self.look = look or answers_within
        self.gone: str | None = None
        self.asked: tuple[int, float, bool] | None = None   # pid, when, answer
        self.shots = 0
        self.said_sample = False

    # -- the host

    def ssh_command(self, remote: list[str]) -> list[str]:
        """The ssh command that runs `remote` on the host, its words quoted for
        the shell there: ssh hands the host one string, which that shell splits."""
        return ["ssh", *self.options, *SSH_OWN, "-o", f"ControlPath={self.control}",
                self.destination, shlex.join(remote)]

    def x86sim(self, *words: str) -> list[str]:
        return [*self.prefix, "--phone", self.phone, *words]

    def in_container(self, *words: str) -> list[str]:
        return [*self.prefix[:-1], *words]

    def patiently(self, what: str, attempt):
        """attempt() is (True, answer) or (False, why it did not answer); it is
        asked again with a growing wait until it answers, and once `what` has
        gone `patience` seconds without, the crawl's host is gone."""
        if self.gone:
            raise HostGone(self.gone)
        began = self.clock()
        wait = 2.0
        failed = False
        while True:
            answered, value = attempt()
            spent = self.clock() - began
            if answered:
                if failed:
                    print(f"simbox: {what} answered again after {spent:.0f} s", flush=True)
                return value
            if spent + wait > self.patience:
                self.gone = f"{what} did not answer for {spent:.0f} s ({value})"
                raise HostGone(self.gone)
            if not failed:
                print(f"simbox: {what} did not answer ({value}); asking again for up to "
                      f"{self.patience:.0f} s", flush=True)
                failed = True
            self.sleep(wait)
            wait = min(2 * wait, 30.0)

    def remote(self, words: list[str], seconds: float = SSH_SECONDS,
               lost: tuple[int, ...] = (SSH_FAILED,)):
        """`words` run on the host, and what they answered: a command that does
        not finish, and an exit code in `lost`, are the host not answering."""
        argv = self.ssh_command(words)

        def attempt():
            try:
                r = self.run(argv, capture_output=True, text=True, timeout=seconds,
                             stdin=subprocess.DEVNULL)
            except subprocess.TimeoutExpired:
                return False, f"no answer in {seconds:.0f} s"
            if r.returncode in lost:
                said = (r.stderr or "").strip().splitlines()
                return False, said[-1] if said else f"exit {r.returncode}"
            return True, r
        return self.patiently("the host", attempt)

    def boxed(self, words: list[str]):
        """`words`, made by x86sim or in_container, run in the container: there
        podman's own failure, exit 125 -- the container is stopped or gone --
        is no answer either, and is waited out as ssh's is."""
        return self.remote(words, lost=(SSH_FAILED, PODMAN_FAILED))

    # -- the mount

    def local(self, path: str) -> Path | None:
        """The Mac's path of a path in the container: /data/REST is MOUNT/REST."""
        try:
            return self.mount / PurePosixPath(path).relative_to("/data")
        except ValueError:
            return None

    def probe(self, path: Path) -> bool | None:
        """One look at `path` through the mount: whether it is there, or None
        when the look did not finish in PROBE_SECONDS."""
        return self.look(["stat", str(path)], PROBE_SECONDS)

    def reach(self, path: Path, waiting: bool = True) -> bool:
        """Whether `path` is there, the mount asked with a bounded look. A look
        that does not finish is the mount not answering, and is made again until
        the patience is spent; with `waiting`, so is a path that is not there,
        since a mount that has dropped says that too."""
        def attempt():
            there = self.probe(path)
            if there is None:
                return False, f"no answer in {PROBE_SECONDS:.0f} s"
            if not there and waiting:
                return False, "not there"
            return True, there
        return self.patiently(f"the mount ({path})", attempt)

    # -- the bundles

    def on_host(self, path: Path) -> str:
        """The host's path of a path under the mount: MOUNT/REST is VOLUME/REST."""
        return str(PurePosixPath(self.volume) / PurePosixPath(path).relative_to(self.mount))

    def refusal(self, target: str) -> str | None:
        """Why `target` may not be removed on the host, or None when it may.

        Only what the crawl stages: an absolute path in x86sim's devices on the
        volume whose last parts are Documents/apps/NAME.app or
        Documents/images/NAME_app, with no empty part (so no trailing slash or
        doubled one) and no . or .. anywhere; and the walk's directory, which
        is a container's Documents/crawl and nothing else of that name:
        x86sim/var/DEVICE/data/Containers/Data/Application/UUID/Documents/crawl
        under the volume, each of its parts but DEVICE and UUID as written. An
        rm -rf on the host reaches whatever the host's user can, so a path
        that is anything else is a mistake here, not a thing to remove.
        """
        if not target.startswith("/"):
            return "not absolute"
        parts = target[1:].split("/")
        if "" in parts:
            return "an empty part"
        if "." in parts or ".." in parts:
            return "a . or .. part"
        if not target.startswith(f"{self.volume}/x86sim/var/"):
            return f"not in {self.volume}/x86sim/var/"
        name = parts[-1]
        if parts[-3:-1] == ["Documents", "apps"] and name.endswith(".app") and len(name) > 4:
            return None
        if parts[-3:-1] == ["Documents", "images"] and name.endswith("_app") and len(name) > 4:
            return None
        inside = target[len(self.volume) + 1:].split("/")
        if len(inside) == len(CONTAINERS_CRAWL) and all(
                want is None or part == want for part, want in zip(inside, CONTAINERS_CRAWL)):
            return None
        return ("not Documents/apps/NAME.app, Documents/images/NAME_app or a container's "
                "Documents/crawl")

    def remove_on_host(self, path: Path) -> bool:
        """A staged bundle, its images or the walk's directory removed by rm on
        the host, and again after chmod -R u+rwX when a guest made a directory
        it may not read (see remove_tree). False, and nothing run, for a path
        refusal turns away."""
        try:
            target = self.on_host(path)
        except ValueError:
            target, why = str(path), f"not under the mount {self.mount}"
        else:
            why = self.refusal(target)
        if why:
            print(f"simbox: refused to remove {target} on the host: {why}", flush=True)
            return False
        if self.remote(["rm", "-rf", "--", target]).returncode != 0:
            self.remote(["chmod", "-R", "u+rwX", "--", target])
            self.remote(["rm", "-rf", "--", target])
        return True

    def remove_tree(self, path: Path) -> None:
        self.remove_on_host(path)

    def remove_images(self, path: Path) -> None:
        self.remove_on_host(path)

    def remove_crawl(self, path: Path) -> None:
        """Documents/crawl removed through the mount, and what the mount left
        removed by rm on the host, said.

        Through sshfs a file can outlive its unlink: libfuse, mounted without
        hard_remove, renames a file it believes is still open to
        .fuse_hidden* and unlinks that only at the file's release, and over
        FUSE-T's NFS the release of a file this Mac wrote -- the walk's ack --
        can reach it after the unlink. The directory then holds that file and
        the rmtree fails without a word; on the host the file is a file like
        any other. What still stays is run_one's to say.
        """
        shutil.rmtree(path, ignore_errors=True)
        if not os.path.lexists(path):
            return
        try:
            left = sorted(os.listdir(path))
        except OSError as e:
            left = [f"unlisted: {e.strerror or e}"]
        print(f"simbox: {path} was not emptied through the mount (it holds "
              f"{', '.join(left[:3]) or 'nothing listed'}{' and more' if len(left) > 3 else ''}); "
              f"removing it on the host", flush=True)
        self.remove_on_host(path)

    def write_bundle(self, dest: Path, write) -> None:
        """A bundle made by write(path) in a directory of this Mac's, sent to
        `dest` in one tar stream, and the Mac's copy removed."""
        with tempfile.TemporaryDirectory(prefix="ios32-stage-") as tmp:
            here = Path(tmp) / dest.name
            write(here)
            self.send(here, dest)

    def send(self, here: Path, dest: Path) -> None:
        """The directory `here` made `dest` on the host: tar here, its stream
        into tar on the host over the same ssh connection. OSError when either
        tar fails; HostGone as for any command."""
        unpack = self.ssh_command(["tar", "-C", self.on_host(dest.parent), "-xf", "-"])
        pack = [*PACK, "-C", str(here.parent), "-cf", "-", here.name]

        def attempt():
            p = self.popen(pack, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                           stdin=subprocess.DEVNULL, env={**os.environ, "COPYFILE_DISABLE": "1"})
            try:
                r = self.run(unpack, stdin=p.stdout, capture_output=True, text=True,
                             timeout=SEND_SECONDS)
            except subprocess.TimeoutExpired:
                return False, f"the bundle was not taken in {SEND_SECONDS:.0f} s"
            finally:
                # Whatever ssh did not read ends the Mac's tar with a broken pipe.
                p.stdout.close()
                p.wait()
            if r.returncode == SSH_FAILED:
                said = (r.stderr or "").strip().splitlines()
                return False, said[-1] if said else "ssh exit 255"
            return True, (r, p.returncode)

        r, packed = self.patiently("the host", attempt)
        if packed != 0:
            raise OSError(f"tar could not pack {here}")
        if r.returncode != 0:
            raise OSError(f"tar on the host could not unpack {dest.name}: "
                          f"{(r.stderr or '').strip()[-300:]}")

    # -- the questions

    def container(self, host: str) -> Path | None:
        if not self.reach(self.mount, waiting=False):
            raise Misconfigured(f"IOS32_SIMBOX_MOUNT ({self.mount}) is not there")
        r = self.boxed(self.x86sim("get_app_container", host, "data"))
        said = r.stdout.strip()
        if r.returncode != 0 or not said:
            return None
        here = self.local(said)
        if here is None:
            raise Misconfigured(f"x86sim's container for {host} is {said}, which is not "
                                f"under /data, the part of the container the mount shows")
        if not self.reach(here, waiting=False):
            raise Misconfigured(f"x86sim's container for {host} is {said}, and {here} is not "
                                f"there: is the container's /data mounted at IOS32_SIMBOX_MOUNT?")
        return here

    def terminate(self, host: str) -> None:
        # Exit 3, "found nothing to terminate", is an answer too.
        self.boxed(self.x86sim("terminate", host))

    def launch(self, host: str, env: dict[str, str],
               arguments: list[str] | None = None) -> int | None:
        """As Simctl's; the environment is given as --env K=V, one each."""
        words = ["launch", "--terminate-running-process"]
        for k, v in env.items():
            words += ["--env", f"{k}={v}"]
        r = self.boxed(self.x86sim(*words, host, *(arguments or [])))
        self.asked = None
        return launched_pid(r.stdout)

    def bring_back(self, host: str) -> None:
        """As Simctl's: a launch of the running app activates it."""
        self.boxed(self.x86sim("launch", host))

    def screenshot(self, path: Path, display: str | None) -> bool:
        """The newest frame, written by x86sim under the container's /data/home
        with a name of this phone's and this shot's, moved to `path` through the
        mount, and its file there removed whether or not the move worked."""
        tag = re.sub(r"[^A-Za-z0-9_-]", "_", self.phone)
        home = self.mount / "home"
        if self.shots == 0:
            # What a crawl of this phone that was stopped mid-shot left there.
            for old in home.glob(f"ios32-crawl.{tag}.*.png"):
                old.unlink(missing_ok=True)
        self.shots += 1
        name = f"ios32-crawl.{tag}.{os.getpid()}.{self.shots}.png"
        r = self.boxed(self.x86sim("io", "screenshot", f"/data/home/{name}"))
        there = home / name
        try:
            if r.returncode != 0:
                return False
            shutil.move(there, path, copy_function=shutil.copyfile)
            return path.exists()
        except OSError:
            return False
        finally:
            try:
                there.unlink(missing_ok=True)
            except OSError:
                pass

    def alive(self, pid: int | None) -> bool:
        """Whether the launcher's process is there, asked in the container (its
        pid is the container's) at most every ALIVE_EVERY seconds: the crawl's
        loop asks five times a second, and each answer is a round trip."""
        if not pid:
            return False
        now = self.clock()
        if self.asked and self.asked[0] == pid and now < self.asked[1]:
            return self.asked[2]
        r = self.boxed(self.in_container("kill", "-0", str(pid)))
        self.asked = (pid, self.clock() + ALIVE_EVERY, r.returncode == 0)
        return self.asked[2]

    def sample(self, pid: int, path: Path) -> None:
        """Not taken: `sample` reads this Mac's processes, and the launcher's
        is the other host's."""
        if not self.said_sample:
            print("simbox: no sample.txt is taken of a stuck launcher; it runs on "
                  "another host", flush=True)
            self.said_sample = True

    def close(self) -> None:
        """The shared connection ended and its directory removed."""
        if not self.made:
            return
        if os.path.exists(self.control):
            try:
                self.run(["ssh", "-o", f"ControlPath={self.control}", "-O", "exit",
                          self.destination], capture_output=True, timeout=10,
                         stdin=subprocess.DEVNULL)
            except (OSError, subprocess.TimeoutExpired):
                pass
        shutil.rmtree(self.made, ignore_errors=True)


def simulator(udid: str, environ, display: str | None = None, control: str | None = None,
              run=None, **kw) -> Simctl | Simbox:
    """The simulator --udid names: `simbox:NAME`, configured by IOS32_SIMBOX_SSH
    (user@host), IOS32_SIMBOX_SSH_OPTS, IOS32_SIMBOX_MOUNT, IOS32_SIMBOX_VOLUME
    and IOS32_SIMBOX_EXEC, which are read from the environment because the host
    is nobody else's business; anything else is simctl's. Misconfigured says
    what is missing."""
    if not udid.startswith(SIMBOX):
        return Simctl(udid, run=run)
    phone = udid[len(SIMBOX):]
    if not phone:
        raise Misconfigured("--udid simbox:NAME needs the NAME of the phone")
    needed = {"IOS32_SIMBOX_SSH": "user@host",
              "IOS32_SIMBOX_MOUNT": "the Mac's path of the container's /data",
              "IOS32_SIMBOX_VOLUME": "the host's path of the container's /data"}
    missing = [f"{k} ({what})" for k, what in needed.items() if not environ.get(k, "").strip()]
    if missing:
        raise Misconfigured(f"--udid {udid} needs {' and '.join(missing)} set in the "
                            "environment; see docs/compat-survey.md")
    volume = environ["IOS32_SIMBOX_VOLUME"].strip().rstrip("/")
    if not volume.startswith("/") or {"", ".", ".."} & set(volume[1:].split("/")):
        raise Misconfigured(f"IOS32_SIMBOX_VOLUME ({environ['IOS32_SIMBOX_VOLUME']}) must be "
                            "the host's absolute path of the container's /data, with no "
                            "empty, . or .. part")
    if display:
        raise Misconfigured("--display is simctl's; an x86sim phone has one display")
    words = {}
    for k, default in (("IOS32_SIMBOX_SSH_OPTS", ""), ("IOS32_SIMBOX_EXEC", SIMBOX_EXEC)):
        try:
            words[k] = shlex.split(environ.get(k, "").strip() or default)
        except ValueError as e:
            raise Misconfigured(f"{k} does not split as a shell would: {e}") from None
    if len(words["IOS32_SIMBOX_EXEC"]) < 2:
        raise Misconfigured("IOS32_SIMBOX_EXEC is the command that runs a command in the "
                            "container followed by x86sim's program, two words at least")
    made = None
    if control is None:
        made = tempfile.mkdtemp(prefix=CONTROL_DIR_PREFIX,
                                dir=control_base(tempfile.gettempdir()))
        control = os.path.join(made, "cm")
    if len(control) > CONTROL_PATH_LONGEST:
        if made:
            shutil.rmtree(made, ignore_errors=True)
        raise Misconfigured(f"ssh's control socket would be {control}, {len(control)} bytes; "
                            f"a Unix socket's path holds 104 with ssh's 17 added while it "
                            f"is made, so it must be {CONTROL_PATH_LONGEST} at most")
    return Simbox(phone, environ["IOS32_SIMBOX_SSH"].strip(), words["IOS32_SIMBOX_SSH_OPTS"],
                  Path(environ["IOS32_SIMBOX_MOUNT"].strip()), volume,
                  words["IOS32_SIMBOX_EXEC"], control, made=made, run=run, **kw)


def lowering_revision() -> int:
    text = (ROOT / "core/include/ios32/image.h").read_text()
    return int(re.search(r"kLoweringRevision\s*=\s*(\d+)", text).group(1))


def image_revision(path: Path) -> int | None:
    """The lowering revision an image was made with: the word at 116 of its
    header, which in a packed image is 32 bytes into the file."""
    try:
        with open(path, "rb") as fh:
            fh.seek(116 + (packed_image.IMAGE_HEADER_AT if packed_image.is_packed(path) else 0))
            return struct.unpack("<I", fh.read(4))[0]
    except (OSError, struct.error):
        return None


def put_image(image: Path, dest: Path) -> None:
    """Puts an image where the launcher looks for one, packed: one that is not
    is no image to it, and its app is converted again."""
    if packed_image.is_packed(image):
        shutil.copyfile(image, dest)
    else:
        packed_image.pack(image, dest)


# ------------------------------------------------------------ screenshots

def pixel_size(path: Path) -> tuple[int, int]:
    out = subprocess.run(["sips", "-g", "pixelWidth", "-g", "pixelHeight", str(path)],
                         capture_output=True, text=True).stdout
    w = re.search(r"pixelWidth: (\d+)", out)
    h = re.search(r"pixelHeight: (\d+)", out)
    return (int(w.group(1)), int(h.group(1))) if w and h else (0, 0)


def upright(path: Path, orientation: int, screen: list[float]) -> None:
    """Turn a screenshot the way the interface was, when simctl did not.

    `simctl io screenshot` has returned the display's own portrait framebuffer
    whatever the interface is doing, so a landscape app came out on its side
    (see ios32-rotate-the-screenshot in the project notes) -- and on the iPhone
    Duo it already came out turned. So the picture is turned only when its
    shape disagrees with the scene's, and by the interface orientation the
    crawler reported: landscapeRight (3) a quarter anticlockwise, landscapeLeft
    (4) a quarter clockwise.
    """
    w, h = pixel_size(path)
    if not w or not h or len(screen) != 2:
        return
    wants_landscape = screen[0] > screen[1]
    if wants_landscape == (w > h):
        return
    turn = {3: 270, 4: 90, 2: 180}.get(orientation)
    if turn:
        subprocess.run(["sips", "-r", str(turn), str(path)], capture_output=True)


def thumbnail(path: Path, longest: int = 256) -> list[list[float]] | None:
    """The picture's brightness, top row first, at most `longest` pixels across.

    Made by sips as a BMP, so nothing beyond the system is needed.
    """
    with tempfile.TemporaryDirectory() as tmp:
        bmp = Path(tmp) / "t.bmp"
        subprocess.run(["sips", "-Z", str(longest), "-s", "format", "bmp", str(path),
                        "--out", str(bmp)], capture_output=True)
        try:
            data = bmp.read_bytes()
        except OSError:
            return None
    if data[:2] != b"BM":
        return None
    offset = struct.unpack_from("<I", data, 10)[0]
    width, height = struct.unpack_from("<ii", data, 18)
    bpp = struct.unpack_from("<H", data, 28)[0]
    if bpp not in (24, 32) or width <= 0 or not height:
        return None
    step = bpp // 8
    row = (width * step + 3) & ~3
    grey: list[list[float]] = []
    for r in range(abs(height)):
        src = r if height < 0 else abs(height) - 1 - r   # positive height is bottom-up
        base = offset + src * row
        grey.append([0.114 * data[base + c * step] + 0.587 * data[base + c * step + 1]
                     + 0.299 * data[base + c * step + 2] for c in range(width)])
    return grey


def content_box(content: list[float] | None, screen: list[float],
                width: int, height: int) -> tuple[int, int, int, int]:
    """Where the guest drew, in a picture `width` by `height` of the whole scene.

    `content` is the crawler's drawn surface in the scene's points, x, y, width
    and height; without one, or with one that misses the picture, the whole.
    """
    whole = (0, 0, width, height)
    if not content or len(content) != 4 or len(screen) != 2 or screen[0] <= 0 or screen[1] <= 0:
        return whole
    sx, sy = width / screen[0], height / screen[1]
    x0 = max(0, min(width, round(content[0] * sx)))
    y0 = max(0, min(height, round(content[1] * sy)))
    x1 = max(0, min(width, round((content[0] + content[2]) * sx)))
    y1 = max(0, min(height, round((content[1] + content[3]) * sy)))
    if x1 - x0 < 9 or y1 - y0 < 8:
        return whole
    return x0, y0, x1, y1


def box_grid(grey: list[list[float]], box: tuple[int, int, int, int],
             across: int = 9, down: int = 8) -> list[list[float]]:
    """The mean brightness of each cell of `box` cut `across` by `down`."""
    x0, y0, x1, y1 = box
    out = []
    for r in range(down):
        ya, yb = y0 + (y1 - y0) * r // down, y0 + (y1 - y0) * (r + 1) // down
        line = []
        for c in range(across):
            xa, xb = x0 + (x1 - x0) * c // across, x0 + (x1 - x0) * (c + 1) // across
            cells = [v for y in range(ya, max(yb, ya + 1)) for v in grey[y][xa:max(xb, xa + 1)]]
            line.append(sum(cells) / len(cells))
        out.append(line)
    return out


def difference_hash(grid: list[list[float]]) -> int:
    """64 bits, one for each cell of a 9x8 grid brighter than the one to its right."""
    bits = 0
    for line in grid:
        for c in range(len(line) - 1):
            bits = (bits << 1) | (1 if line[c] > line[c + 1] else 0)
    return bits


def picture(path: Path, content: list[float] | None = None,
            screen: list[float] | None = None) -> tuple[int | None, float | None, str | None]:
    """The guest's picture as the crawler compares it: a 64-bit difference hash,
    how flat it is, and its 9x8 brightness grid as 72 hex bytes.

    Taken from where the guest drew, not the whole screen. An app is scaled
    into the middle of the scene with black on both sides (and the launcher's
    close button on one), and those edges were a fixed half of the hash: a
    game's menu and its rules page came to ten bits apart, the same screen.
    And averaged over each cell, where sips's own 9x8 shrink takes a few
    pixels from each and two pictures came out the same hash outright.

    The grid is what the crawler measures by -- the mean difference of its
    cells -- since a hash's bits flip at random on a dark, even background
    and a game drifting across one read as a new screen at every look. The
    flatness is the spread of its brightness: a black screen, a white one
    and a single colour all come out near zero.
    """
    grey = thumbnail(path)
    if not grey:
        return None, None, None
    grid = box_grid(grey, content_box(content, screen or [], len(grey[0]), len(grey)))
    flat = [v for line in grid for v in line]
    mean = sum(flat) / len(flat)
    spread = (sum((v - mean) ** 2 for v in flat) / len(flat)) ** 0.5
    return (difference_hash(grid), spread,
            "".join(f"{min(255, max(0, round(v))):02x}" for v in flat))


def ocr_tool(out: Path) -> Path | None:
    """tools/compat/ocr.swift, built once into OUT/.bin."""
    tool = out / ".bin" / "ocr"
    src = ROOT / "tools/compat/ocr.swift"
    if tool.exists() and tool.stat().st_mtime >= src.stat().st_mtime:
        return tool
    tool.parent.mkdir(parents=True, exist_ok=True)
    r = subprocess.run(["xcrun", "swiftc", "-O", str(src), "-o", str(tool)],
                       capture_output=True, text=True)
    if r.returncode != 0:
        print("ocr did not build; GL screens get the grid only:\n" + r.stderr[-1500:])
        return None
    return tool


# A button's text is short. Longer lines are a dialogue's message, a title or
# a copyright, and pressing them costs a step and finds nothing.
OCR_LONGEST = 12

# Except the way back off a drawn page, which says where it goes: "Return To
# Menu" is fourteen, and a rules page whose one button it is was a page the
# walk could not leave but by pressing points until one hit it.
WAY_BACK = re.compile(r"^(return|back|go back) to( the)?( main)? (menu|title)( screen)?$", re.I)


def pressable_text(text: str, conf: float) -> bool:
    """Whether a text read off a picture is offered as a button.

    And a word: a lone "5", "H" or "1/26" is a counter or a level, and one
    game's menu has a dozen of them.
    """
    text = text.strip()
    return (2 <= len(text) <= OCR_LONGEST or bool(WAY_BACK.match(text))) and conf >= 0.3 \
        and any(c.isalpha() for c in text)


def words(tool: Path | None, path: Path, screen: list[float]) -> list[tuple[float, float, str]]:
    """The short texts in an upright screenshot, as points in the scene the
    crawler measures in (`screen`, interface-oriented), and their words."""
    if not tool or len(screen) != 2:
        return []
    r = subprocess.run([str(tool), str(path)], capture_output=True, text=True)
    out = []
    for line in r.stdout.splitlines():
        box, _, text = line.partition("\t")
        text = text.strip()
        try:
            x, y, w, h, conf = (float(v) for v in box.split())
        except ValueError:
            continue
        if not pressable_text(text, conf):
            continue
        out.append(((x + w / 2) * screen[0], (y + h / 2) * screen[1], text))
    return out


def keep_small(path: Path) -> None:
    """The screenshot as a 1280-pixel JPEG, once its hash and words are taken.

    A simulator screenshot is a 2 MB PNG and a walk takes sixty: forty-odd
    megabytes an app, which for a corpus of five hundred is more disk than
    this Mac has. The sheet is drawn at 160 pixels a screen; a person opening
    one picture to read it needs a few hundred more, not twelve hundred.
    """
    small = path.with_suffix(".jpg")
    r = subprocess.run(["sips", "-s", "format", "jpeg", "-s", "formatOptions", "70",
                        "-Z", "1280", str(path), "--out", str(small)], capture_output=True)
    if r.returncode == 0 and small.exists():
        path.unlink(missing_ok=True)


# ---------------------------------------------------------------- staging

def batches(apps: list[App], size: int) -> list[list[App]]:
    """Groups of at most `size`, no two sharing an identifier or a directory name."""
    out: list[list[App]] = []
    for app in apps:
        for b in out:
            if len(b) < size and all(a.identifier != app.identifier
                                     and a.dirname() != app.dirname() for a in b):
                b.append(app)
                break
        else:
            out.append([app])
    return out


def image_dir(data: Path, dirname: str) -> Path:
    """Where the launcher keeps the image for the bundle `dirname` (X.app):
    Documents/images/X_app, outside the bundle. See imageDirectoryName."""
    stem = dirname[:-4] if dirname.endswith(".app") else dirname
    return data / "Documents/images" / f"{stem}_app"


def file_print(path: Path) -> tuple[int, int] | None:
    """A file's size and CRC-32, or None when it cannot be read."""
    crc = size = 0
    try:
        with open(path, "rb") as fh:
            while chunk := fh.read(1 << 20):
                crc, size = zlib.crc32(chunk, crc), size + len(chunk)
    except OSError:
        return None
    return size, crc


def executable_print(app: App) -> tuple[int, int] | None:
    """The size and CRC-32 of the executable staging `app` writes. An archive's
    central directory says both, so nothing of it is read."""
    if not app.archive:
        return file_print(app.binary())
    named = [m for m in members(app)
             if same_name(member_name(m)[len(app.inner):], app.executable)]
    exact = [m for m in named if member_name(m)[len(app.inner):] == app.executable]
    m = (exact or named or [None])[-1]
    return (m.file_size, m.CRC) if m else None


def recorded_print(image: Path) -> tuple[int, int] | None:
    """What keep_image wrote beside an image it kept, X.src beside X.i32: the
    size and CRC-32 of the executable the image was converted from."""
    try:
        size, crc = image.with_suffix(".src").read_text().split()
        return int(size), int(crc)
    except (OSError, ValueError):
        return None


def cached_image(app: App, images: Path, revision: int) -> Path | None:
    """A converted image of `app`'s own executable at today's lowering revision,
    if one exists.

    Of its own executable, by size and CRC-32, and not by a name. An image
    used to be offered for the key in OUT/images and for the bundle's name in
    build/apps, and the launcher takes a staged image as the bundle's: two
    versions of a game whose bundle has the name of an edition `make apps`
    converts were run on that edition's code, under their own identifiers and
    over their own resources, and their results said nothing of it. So an
    image kept under the key is used when the record beside it names this
    executable, and build/apps/X.app's when apps/X.app's executable -- what it
    was made from -- is this one and the image is not older than it.
    """
    want = executable_print(app)
    if want is None:
        return None
    candidates = []
    kept = images / f"{app.key}.i32"
    if recorded_print(kept) == want:
        candidates.append(kept)
    made_from = ROOT / "apps" / app.dirname() / app.executable
    made = ROOT / "build/apps" / app.dirname() / "guest.i32"
    if made.exists() and file_print(made_from) == want and \
            made.stat().st_mtime >= made_from.stat().st_mtime:
        candidates.append(made)
    if not app.archive:
        candidates.append(app.bundle() / "guest.i32")
    for candidate in candidates:
        if candidate.exists() and image_revision(candidate) == revision:
            return candidate
    return None


def named_keys(apps: list[App], keys: Path) -> list[App]:
    """`apps` called by the keys a list gives their sources.

    The list is JSON lines with "key" and "source", such as a set's
    apps.jsonl. discover() calls a second archive whose path spells an earlier
    one's key KEY-2, so what an app is called depends on what else is under
    the root: a farm holding only that second archive called it KEY, and its
    crawl went into the results, and into its directory, as the other
    archive's. Named by the list, a farm calls each app what its set does. By
    the real path, since a farm holds links. An app the list does not name is
    said and left out: it has no key to be recorded under.
    """
    by_source = {}
    for line in keys.read_text().splitlines():
        if line.strip():
            d = json.loads(line)
            by_source[os.path.realpath(d["source"])] = d["key"]
    out = []
    for a in apps:
        key = by_source.get(os.path.realpath(a.source))
        if key is None:
            print(f"{a.key}: {a.source} is not in {keys}; left out", flush=True)
            continue
        a.key = key
        out.append(a)
    return out


def listed_as(app: App) -> str:
    """The identifier the launcher lists the app under, and calls its directories.

    The catalog (runtime_catalog_install.mm) takes CFBundleIdentifier unless it
    is empty, holds a separator or begins with a dot, and the bundle's own name
    otherwise, because it builds the guest's paths from it. The crawl asked for
    the archive's identifier as it stood, so an app whose Info.plist names
    `.com.example.game` was never found in the list and never started, and its
    data was looked for under a directory the launcher never made.
    """
    i = app.identifier or ""
    if not i or "/" in i or i.startswith("."):
        name = app.dirname()
        return name[:-4] if name.endswith(".app") else name
    return i


def installed(data: Path) -> dict[str, str]:
    """What the launcher already holds, directory name -> bundle identifier.

    Someone put these there -- a person's own apps, or the ones a regression
    check runs -- and the crawl is a visitor: it runs one in place and leaves
    it, rather than replacing it with the corpus's copy and deleting both.
    """
    out = {}
    for plist in (data / "Documents/apps").glob("*/Info.plist"):
        try:
            with open(plist, "rb") as fh:
                out[plist.parent.name] = plistlib.load(fh).get("CFBundleIdentifier", "")
        except Exception:
            out[plist.parent.name] = ""
    return out


SHELF = "Documents/crawl-shelf"
# The same for the app's temporary directory, which is the container's
# tmp/<identifier> rather than anything under Documents/data. A file left there
# by one run is still there for the next, where a device would have started a
# fresh install with none: a guest can find a half-made named share from an
# earlier run and read its empty header as the share's size.
TMP_SHELF = "Documents/crawl-shelf-tmp"
STAGED = "Documents/crawl-staged.txt"


def note_staged(data: Path, names: list[str]) -> None:
    """Which bundles in Documents/apps are this run's, written before they are
    staged, so a run that is stopped halfway does not leave them looking like
    a person's installs to the next one."""
    (data / STAGED).write_text("".join(n + "\n" for n in names))


RUNNING = "Documents/crawl-running.txt"


def note_running(data: Path, identifier: str) -> None:
    """Which app is being walked and whether it had saved data of its own,
    so a run killed in the middle of it does not leave that app's crawl-made
    data behind as if it had always been there."""
    had = (data / SHELF / identifier).exists()
    had_tmp = (data / TMP_SHELF / identifier).exists()
    (data / RUNNING).write_text(f"{identifier}\n{'shelved' if had else 'fresh'}\n"
                                f"{'shelved' if had_tmp else 'fresh'}\n")


def forget_running(data: Path) -> None:
    """At the start of a run: the data a killed run's app made, if it was fresh."""
    marker = data / RUNNING
    if not marker.exists():
        return
    lines = marker.read_text().splitlines()
    if len(lines) >= 2 and lines[1] == "fresh" and lines[0] and "/" not in lines[0]:
        shutil.rmtree(data / "Documents/data" / lines[0], ignore_errors=True)
    if len(lines) >= 3 and lines[2] == "fresh" and lines[0] and "/" not in lines[0]:
        shutil.rmtree(data / "tmp" / lines[0], ignore_errors=True)
    marker.unlink()


def remove_tree(path: Path) -> None:
    """Remove a staged bundle and whatever the guest wrote into it, all of it.

    shutil.rmtree cannot list a directory its owner may not read, and with
    ignore_errors it says nothing and leaves that directory -- and the bundle
    around it, which the next run of the same app finds in the way of its
    staging (`assert not dest.exists()`), stopping the whole crawl. A guest
    makes such a directory itself: one created its save folder inside its own
    bundle with mode 0, which a device refuses on the read-only bundle and this
    side's writable one allows. So the owner's permissions are put back on
    every directory under the path, and the removal tried again.
    """
    shutil.rmtree(path, ignore_errors=True)
    if not os.path.lexists(path) or os.path.islink(path):
        return
    try:
        os.chmod(path, 0o700)
    except OSError:
        pass
    # Top down, so each directory is opened up before the walk lists it.
    for root, dirs, _ in os.walk(path):
        for d in dirs:
            p = os.path.join(root, d)
            if not os.path.islink(p):
                try:
                    os.chmod(p, 0o700)
                except OSError:
                    pass
    shutil.rmtree(path, ignore_errors=True)


def unstage_leftovers(data: Path, sim: ThisDisk | Simbox | None = None) -> None:
    """Remove what a stopped run staged and never took away."""
    sim = sim or ThisDisk()
    listed = data / STAGED
    if not listed.exists():
        return
    for name in listed.read_text().splitlines():
        if name and "/" not in name:
            sim.remove_tree(data / "Documents/apps" / name)
            sim.remove_images(image_dir(data, name))
    listed.unlink()


def shelve(data: Path, identifier: str) -> None:
    """Move an app's saved data aside so it starts the way it did the first
    time, without deleting what a person or an earlier check left there."""
    saved = data / "Documents/data" / identifier
    if saved.exists():
        (data / SHELF).mkdir(parents=True, exist_ok=True)
        saved.rename(data / SHELF / identifier)
    scratch = data / "tmp" / identifier
    if scratch.exists():
        (data / TMP_SHELF).mkdir(parents=True, exist_ok=True)
        scratch.rename(data / TMP_SHELF / identifier)


def unshelve(data: Path) -> None:
    """Put every shelved app's data back, over whatever the crawl made of it.
    Run after each app and at the start, which also mends a run that was
    killed between the two."""
    for shelf, home in ((data / SHELF, data / "Documents/data"),
                        (data / TMP_SHELF, data / "tmp")):
        if not shelf.exists():
            continue
        for held in shelf.iterdir():
            live = home / held.name
            if live.exists():
                shutil.rmtree(live)
            held.rename(live)
        shelf.rmdir()


def stage(app: App, data: Path, images: Path, revision: int,
          damaged: list[str] | None = None, sim: ThisDisk | Simbox | None = None) -> Path:
    """The bundle, in the launcher's Documents/apps, with a usable image.

    An archived app is written there straight out of its .ipa: the simulator's
    container is the one copy this Mac has to hold, and unpacking somewhere
    first would be a second. (A simbox's container is on another host, and its
    bundle is made here first and sent whole: see Simbox.) An app already there
    is never staged over; main runs it in place instead. Members the archive
    holds damaged are staged as far as they decode and added to `damaged`; see
    corpus.extract.
    """
    sim = sim or ThisDisk()
    dest = data / "Documents/apps" / app.dirname()
    assert not dest.exists(), dest
    dest.parent.mkdir(parents=True, exist_ok=True)

    def write(bundle: Path) -> None:
        if app.archive:
            extract(app, bundle, everything=True, damaged=damaged)
        else:
            subprocess.run(["ditto", str(app.bundle()), str(bundle)], check=True)
        # MIGRATION: an image the bundle itself carried (an earlier host's layout)
        # is not this run's to use: the launcher would move it out to images/X_app
        # and trust it. See docs/migrations.md.
        (bundle / "guest.i32").unlink(missing_ok=True)
    sim.write_bundle(dest, write)
    # Outside the bundle, where the launcher looks; with no record of what it
    # was built from, which the launcher writes the first time it lists it,
    # once it has seen that the image's header is of the executable there.
    # Only guest.i32 is kept, so an app that ships libraries in Frameworks is
    # converted again by the launcher (librariesAreCurrent), libraries and all.
    held = image_dir(data, app.dirname())
    sim.remove_images(held)
    img = cached_image(app, images, revision)
    if img:
        held.mkdir(parents=True, exist_ok=True)
        put_image(img, held / "guest.i32")
    return dest


def keep_image(app: App, staged: Path, images: Path, revision: int) -> None:
    """The launcher's own conversion, kept so the next run need not repeat it,
    with the executable it is of written beside it (see cached_image). One
    kept under the key for another executable, or with no record, is
    replaced."""
    img = image_dir(staged.parent.parent.parent, staged.name) / "guest.i32"
    mine = images / f"{app.key}.i32"
    built_from = executable_print(app)
    if img.exists() and image_revision(img) == revision and built_from \
            and not (mine.exists() and recorded_print(mine) == built_from):
        images.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(img, mine)
        mine.with_suffix(".src").write_text(f"{built_from[0]} {built_from[1]}\n")


# ------------------------------------------------------------------- run

LOG_SIGNALS = {
    # What the runtime says when something is missing or wrong, by category.
    # The first group are emulator gaps and are what this survey is for; the
    # rest are context.
    "unimplemented": r"unimplemented import (\S+)",
    "no_bridge": r"no bridge for (\S+)",
    "not_lowered": r"(no IR at pc[^\n]*|SIMD not lowered[^\n]*)",
    # The runtime's own spelling as well as Foundation's: without it an
    # `unknown selector` is filed under whatever else the log says, a dead
    # server's error as like as not.
    "unrecognized": r"(unrecognized selector sent to [^\n]{0,120}|unknown selector [^\n]{0,120})",
    "uncaught": r"ios32: (uncaught[^\n]{0,160})",
    "raised": r"ios32: ([^\n]{0,80} raised[^\n]{0,120})",
    "failed": r"ios32: ([^\n]{0,100} FAILED[^\n]{0,100})",
    # onGuestDeath's line begins with the app's identifier, which has no space
    # in it; a guest's own selector called `died:` is traced as `<- guest
    # died: = ...` and is a game's player dying, not the app.
    "died": r"ios32: (\S+ died: [^\n]{0,120})",
    "stall": r"ios32: (the main thread (?:has not returned|did not take)[^\n]{0,120})",
    "gl_error": r"ios32: +(GL error [^\n]{0,100})",
    "stopped": r"guest stopped before launching: ([^\n]{0,160})",
    "network": r"ios32: net: failed -- ([^\n]{0,160})",
    "url_refused": r"ios32: crawl: openURL: ([^\n]{0,120}) refused",
    "left_app": r"ios32: crawl: (the launcher went to the background[^\n]{0,40})",
}


# What the end of a session says about everything that was still running when
# it was ended: true, and nothing to do with the app.
NOISE = re.compile(r"the session ended while it was running")


def read_signals(log: str) -> dict[str, dict]:
    out: dict[str, dict] = {}
    for name, pattern in LOG_SIGNALS.items():
        hits = [h.strip() for h in re.findall(pattern, log) if not NOISE.search(h)]
        if hits:
            distinct = list(dict.fromkeys(hits))
            out[name] = {"count": len(hits), "distinct": distinct[:20]}
            if name == "stall":
                # How long the longest was. Five seconds is a loading screen
                # on a slow phone; a minute is a main thread that is not
                # coming back.
                secs = [int(m) for h in hits for m in re.findall(r"for (\d+) s", h)]
                out[name]["longest"] = max(secs, default=0)
    return out


# A guest that is quiet because it is working. The walk runs on the main
# thread, and a main thread inside a long load says nothing to the crawl for
# as long as the load takes: an engine that decodes its music into memory
# before its first frame took five and a half minutes of it, interpreted, and
# was called stuck at five. What tells that from a guest that will never come
# back is in the log. The stall watch says every few seconds whether the guest
# ran anything ("so it is looping"), which a loop that waits for ever says
# too; the progress line beside it has the guest's malloc arena and its object
# heap, and those only move while something is being loaded.
STALL_SAYS = re.compile(r"ios32: the main thread has not returned to its run loop for "
                        r"[^\n]*?The guest has run (\d+) steps[^\n]*?, so it is ([a-z, ]+)\.")
PROGRESS_SAYS = re.compile(r"ios32: \d+ callbacks, \d+ messages, (\d+) guest steps,[^\n]*? "
                           r"heap (\d+)/\d+, objects (\d+)/\d+,")
# How much of the log's end is read for the two lines: a stall report and
# what it prints under itself is a few kilobytes, and a busy guest's own
# lines come between.
WORK_TAIL = 256 << 10


def work_mark(tail: str) -> tuple[int, int, int] | None:
    """What the end of a log says a looping guest has done so far.

    (guest steps, malloc arena in use, object heap in use) from the last
    progress line, or None when the last stall report does not say the guest
    is looping with steps run -- it is blocked, or the main thread is
    returning and there is no report -- or there is no progress line yet.
    """
    stalls = STALL_SAYS.findall(tail)
    if not stalls or stalls[-1][1] != "looping" or int(stalls[-1][0]) == 0:
        return None
    lines = PROGRESS_SAYS.findall(tail)
    if not lines:
        return None
    steps, heap, objects = (int(n) for n in lines[-1])
    return steps, heap, objects


class StillWorking:
    """Whether a quiet guest has been seen to work, and when it last was.

    look() is handed the end of the log now and then. The guest worked between
    two looks when both say it is looping and, from one to the next, its
    steps rose and so did its malloc arena or its object heap. Steps alone are
    not work: a main thread polling a flag nobody will set runs them for ever.
    """

    def __init__(self) -> None:
        self.seen: tuple[int, int, int] | None = None
        self.at: float | None = None

    def look(self, tail: str, now: float) -> None:
        mark = work_mark(tail)
        was, self.seen = self.seen, mark
        if mark is None or was is None:
            return
        if mark[0] > was[0] and (mark[1] > was[1] or mark[2] > was[2]):
            self.at = now


def no_progress(now: float, last_line: float, worked_at: float | None,
                quiet: float, cap: float) -> bool:
    """Whether a crawl that has said nothing since last_line is stuck.

    Quiet for `quiet` seconds with no work seen in them; or quiet for `cap`,
    whatever the guest is doing.
    """
    silent = now - last_line
    if silent > max(quiet, cap):
        return True
    since = silent if worked_at is None else min(silent, now - worked_at)
    return since > quiet


def log_tail(path: Path, keep: int = WORK_TAIL) -> str:
    try:
        with open(path, "rb") as f:
            f.seek(0, 2)
            f.seek(max(0, f.tell() - keep))
            return f.read().decode("utf-8", errors="replace")
    except OSError:
        return ""


# The reason of an app that was not run because the walk's directory could not
# be emptied for it: the last app's lines, or a file the mount kept, would be
# read as its own.
WALK_DIRECTORY_IN_THE_WAY = "crawl-directory-not-emptied"


def fresh_walk_directory(sim: ThisDisk | Simbox, crawl: Path) -> str | None:
    """Documents/crawl made anew, empty, for the next app; or, when it could
    not be, why. It is removed through the simulator (remove_crawl), and one
    that is still there is the app's result, not the end of the crawl: a
    FileExistsError here stopped a crawl after 11 apps of 20."""
    sim.remove_crawl(crawl)
    try:
        crawl.mkdir(parents=True)
    except OSError as e:
        try:
            left = sorted(os.listdir(crawl))
        except OSError:
            left = []
        held = (f"; it holds {', '.join(left[:3])}{' and more' if len(left) > 3 else ''}"
                if left else "")
        return f"{crawl} could not be emptied ({type(e).__name__}: {e.strerror or e}){held}"
    return None


def not_run(app: App, outdir: Path, reason: str, why: str) -> dict:
    """The result of an app the crawl did not launch, for a reason of its own:
    recorded as any other, so the crawl goes on and the row says why."""
    return {"key": app.key, "source": os.path.realpath(app.source),
            "identifier": app.identifier, "name": app.name,
            "end": "not-launched", "reason": reason, "message": [why],
            "presses": 0, "screens": 0, "signals": {}, "dir": str(outdir)}


# What a launcher built without the crawler logs when it is asked for a crawl (LauncherModel,
# sayTheCrawlerIsNotBuilt).
NO_CRAWLER = "IOS32_CRAWL is set, but this build has no crawler"


def run_one(app: App, args, data: Path, outdir: Path, spec: str) -> dict:
    # The launcher first, so nothing is writing the data that is moved next.
    args.sim.terminate(args.host)
    docs = data / "Documents"
    crawl = docs / "crawl"
    for p in (docs / "ios32.log", docs / "ios32-crash.txt"):
        p.unlink(missing_ok=True)
    in_the_way = fresh_walk_directory(args.sim, crawl)
    if in_the_way:
        print(f"  {app.key}: not run -- {in_the_way}", flush=True)
        return not_run(app, outdir, WALK_DIRECTORY_IN_THE_WAY, in_the_way)
    ident = listed_as(app)
    if not args.keep_data:
        shelve(data, ident)
        note_running(data, ident)
    try:
        return _run(app, args, data, outdir, spec)
    finally:
        # A host that has gone raises here, and what follows is left for
        # mend_after_a_lost_host: see main.
        args.sim.terminate(args.host)
        if not args.keep_data:
            # What the crawl made goes; what was there before comes back.
            if not (data / SHELF / ident).exists():
                shutil.rmtree(docs / "data" / ident, ignore_errors=True)
            if not (data / TMP_SHELF / ident).exists():
                shutil.rmtree(data / "tmp" / ident, ignore_errors=True)
            unshelve(data)
            (data / RUNNING).unlink(missing_ok=True)


def _run(app: App, args, data: Path, outdir: Path, spec: str) -> dict:
    sim = args.sim
    docs = data / "Documents"
    crawl = docs / "crawl"
    shots = outdir / "shots"
    shots.mkdir(parents=True, exist_ok=True)

    # And whatever --env asked for: a diagnostic switch (IOS32_FFIWATCH and
    # the like) for the run that is meant to see it.
    extra = dict(kv.split("=", 1) for kv in args.env if "=" in kv)
    pid = sim.launch(args.host, {
        **extra,
        "IOS32_AUTOLAUNCH": listed_as(app),
        "IOS32_AUTOLAUNCH_DWELL": "36000",
        "IOS32_CRAWL": spec,
    }, args.launch_arg)
    began = time.time()
    events: list[dict] = []
    seen = 0
    started = None
    # When the guest itself began: the line the launcher writes once the app is
    # converted and its bundle is the guest's. Conversion is what the boot
    # timeout is sized for, and it is over by then.
    launched_at = None
    last_line = time.time()
    working = StillWorking()
    next_work_look = 0.0
    next_look = began + 5
    end = "timeout"
    # When to put the launcher back in front, after the walk said a press took
    # it out of the app; see GuestCrawler's `leaving`.
    bring_back_at = None
    while True:
        now = time.time()
        lines = []
        jl = crawl / "crawl.jsonl"
        if jl.exists():
            text = jl.read_text(errors="replace")
            lines = text.splitlines()[seen:]
            if text and not text.endswith("\n") and lines:
                lines = lines[:-1]    # half a line: read it next time
        for line in lines:
            seen += 1
            last_line = now
            try:
                ev = json.loads(line)
            except json.JSONDecodeError:
                continue
            events.append(ev)
            if ev.get("event") == "start":
                started = now
            elif ev.get("event") == "left":
                bring_back_at = now + 1.5
            elif ev.get("event") == "shot":
                step = ev.get("step", 0)
                path = shots / f"{step:03d}.png"
                # Answered by the request's own number. A walk asks again at
                # the same step while it waits and after a restart, and an
                # answer naming the step was taken by the next request before
                # this picture existed. A crawler built before the number
                # sends only the step, and is answered by it.
                ticket = ev.get("shot", step)
                answer = f"{ticket}\n"
                if sim.screenshot(path, args.display):
                    upright(path, ev.get("orientation", 0), ev.get("screen", []))
                    bits, spread, grid = picture(path, ev.get("content"), ev.get("screen", []))
                    ev["picture"] = {"hash": f"{bits:016x}" if bits is not None else None,
                                     "spread": spread}
                    if bits is not None:
                        answer = f"{ticket} {bits:016x} {grid}\n"
                    # Where the words are, for a screen UIKit cannot describe:
                    # a line each after the hash. The crawler uses them only on
                    # a GL or self-drawn surface.
                    found = words(args.ocr, path, ev.get("screen", []))
                    ev["words"] = [t for _, _, t in found]
                    answer += "".join(f"text\t{x:.1f}\t{y:.1f}\t{t}\n" for x, y, t in found)
                    if args.jpeg:
                        keep_small(path)
                (crawl / "ack").write_text(answer)
        if any(e.get("event") == "stopped" for e in events):
            end = "stopped"
            break
        if bring_back_at is not None and now >= bring_back_at:
            bring_back_at = None
            sim.bring_back(args.host)
        if not sim.alive(pid) and now - began > 5:
            end = "process-gone"
            break
        if started is None and now - began > args.boot_timeout:
            end = "never-started"
            break
        # The autolaunch says so when it will never start the crawl -- no app
        # by that identifier, or a conversion that failed -- and waiting out
        # the boot timeout for it would be a quarter of an hour per app.
        if started is None and now >= next_look:
            next_look = now + 5
            log = docs / "ios32.log"
            said = log.read_text(errors="replace")[-20000:] if log.exists() else ""
            if "autolaunch: no app here is" in said or "did not convert; skipped" in said:
                end = "not-launched"
                break
            # A launcher built without the crawler (IOS32_CRAWLER=0, the
            # default) says so once and is no use to any app after this one.
            if NO_CRAWLER in said:
                end = "no-crawler"
                break
            # Read whole until the line is found: it comes after the class
            # binding, which is thousands of lines, so the tail has usually
            # moved past it by the first look.
            if launched_at is None and log.exists() and \
                    "ios32: guest bundle is " in log.read_text(errors="replace"):
                launched_at = now
        # A guest that began and never let the crawl start. The crawler starts
        # itself 45 s in even when the app's own launch has not finished, so
        # past this the main thread is not coming back -- stuck on a guest
        # mutex held for good, or spinning on a condition -- and
        # waiting out the boot timeout cost a quarter of an hour each.
        if started is None and launched_at is not None and \
                now - launched_at > args.launch_timeout:
            end = "hung-at-launch"
            break
        if started is not None and now - started > args.seconds + args.boot + 180:
            end = "timeout"
            break
        # The log's end, every ten seconds of a silence: see StillWorking.
        if started is not None and now - last_line > 30 and now >= next_work_look:
            next_work_look = now + 10
            before = working.at
            working.look(log_tail(docs / "ios32.log"), now)
            if before is None and working.at is not None and now - last_line > args.quiet / 2:
                print(f"  {app.key}: quiet for {now - last_line:.0f} s but loading; "
                      f"waiting up to {args.quiet_cap:.0f} s", flush=True)
        if started is not None and no_progress(now, last_line, working.at,
                                               args.quiet, args.quiet_cap):
            end = "no-progress"
            break
        time.sleep(0.2)

    if end in ("no-progress", "timeout", "never-started", "hung-at-launch") and sim.alive(pid):
        # Where it is stuck, from the outside, before the process is ended:
        # the in-process watchdog says that it is and `sample` says where.
        sim.sample(pid, outdir / "sample.txt")
    time.sleep(1)
    sim.terminate(args.host)
    if end == "no-crawler":
        raise SystemExit(f"{app.key}: the launcher on the simulator was built without the crawler; "
                         "build it with IOS32_CRAWLER=1 (docs/compat-survey.md, \"The crawl\")")

    for name in ("ios32.log", "ios32-crash.txt"):
        src = docs / name
        if src.exists():
            copy_bounded(src, outdir / name)
    (outdir / "crawl.jsonl").write_text(
        "".join(json.dumps(e, ensure_ascii=False) + "\n" for e in events))
    log = (outdir / "ios32.log").read_text(errors="replace") if (
        outdir / "ios32.log").exists() else ""
    v = verdict(app, end, events, log, outdir)
    # The log once its signals are read, compressed: a busy guest writes tens
    # of megabytes of them, and they are read again only by a person.
    big = outdir / "ios32.log"
    if args.jpeg and big.exists() and big.stat().st_size > 1 << 20:
        import gzip
        with open(big, "rb") as src, gzip.open(str(big) + ".gz", "wb") as dst:
            shutil.copyfileobj(src, dst)
        big.unlink()
    return v


# A log is kept whole up to this, and past it as its head and its tail. A guest
# whose failing callback is retried in a loop can write a line a microsecond:
# one wrote 1.9 GB in four minutes, the copy of it filled the disk, and
# the crawl died with ENOSPC. What the verdict reads is near the start (the
# launch) and the end (the death), and the middle of a flood is the same line.
LOG_KEEP = 64 << 20


def copy_bounded(src: Path, dst: Path, keep: int = LOG_KEEP) -> None:
    size = src.stat().st_size
    if size <= keep:
        shutil.copyfile(src, dst)
        return
    half = keep // 2
    with open(src, "rb") as f, open(dst, "wb") as out:
        out.write(f.read(half))
        out.write(f"\n[crawl: {size - 2 * half} bytes of the middle left out]\n".encode())
        f.seek(size - half)
        out.write(f.read(half))


def verdict(app: App, end: str, events: list[dict], log: str, outdir: Path) -> dict:
    from tools.sweep import verdict as sweep_verdict

    crash = (outdir / "ios32-crash.txt").read_text(errors="replace") if (
        outdir / "ios32-crash.txt").exists() else ""
    ended = next((e for e in reversed(events) if e.get("event") == "ended"), {})
    start = next((e for e in events if e.get("event") == "start"), {})
    states = [e for e in events if e.get("event") == "state"]
    presses = [e for e in events if e.get("event") == "press"]
    pictures = [e.get("picture") or {} for e in events if e.get("event") == "shot"]
    flat = sum(1 for p in pictures if p.get("spread") is not None and p["spread"] < 3)
    changed = sum(1 for a, b in zip(states, states[1:]) if a.get("key") != b.get("key"))
    frames = [s.get("frames", 0) for s in states]
    row = {
        "key": app.key, "source": os.path.realpath(app.source),
        "identifier": app.identifier, "name": app.name,
        "end": end,                                  # how the driver saw it end
        "reason": ended.get("reason", ""),           # how the crawler did
        "message": ended.get("message", ["", ""]),   # the launcher's, if it said one
        "touch": start.get("touch", ""), "missing_touch": start.get("missing", []),
        "presses": len(presses),
        "unpressable": sum(1 for p in presses if p.get("via") == "unpressable"),
        "screens": len({s.get("key") for s in states}),
        "changes": changed,
        "flat_shots": flat, "shots": len(pictures),
        "frames": frames[-1] if frames else None,
        "gl": max((s.get("gl", 0) for s in states), default=0),
        "launch": sweep_verdict(log, crash),
        "signals": read_signals(log),
        "crash": crash.strip()[:400],
        "dir": str(outdir),
    }
    return {**row, **stages.judge(row, events, lambda: log)}


# How many apps in a row may draw nothing but one colour before it is taken
# for the simulator's drawing and not theirs. A simulator can go on running
# apps while every picture of it is a single colour, and crawls that did not
# see it ran some 1700 apps like that. In the 27,000 results of the crawls
# before this whose simulators drew, no more than two came in a row, and three
# only where the apps had been picked for drawing nothing.
BLANK_STREAK = 5


class Results:
    """results.jsonl, with the rows of a streak of blank apps held back.

    A row at stage 1 -- every picture one colour -- waits until another app
    draws, which says the simulator does, or until the crawl ends. When
    `limit` of them wait, add() answers True and they are dropped: nothing was
    learnt of those apps, so none has a result and --resume runs them again,
    as it does the app a lost host was running. An app that did not start, or
    was not run, says nothing either way. A limit of 0 holds nothing back.
    """

    def __init__(self, path: Path, limit: int) -> None:
        self.path = path
        self.limit = limit
        self.held: list[dict] = []

    def write(self, rows: list[dict]) -> None:
        with open(self.path, "a") as fh:
            fh.writelines(json.dumps(r, ensure_ascii=False) + "\n" for r in rows)

    def add(self, row: dict) -> bool:
        if self.limit and row.get("stage") == 1:
            self.held.append(row)
            return len(self.held) >= self.limit
        if row.get("stage"):
            self.release()
        self.write([row])
        return False

    def drop(self) -> list[str]:
        """The keys of the rows that waited, which are gone."""
        keys = [r["key"] for r in self.held]
        self.held = []
        return keys

    def release(self) -> None:
        if self.held:
            self.write(self.held)
            self.held = []


# ------------------------------------------------------------------- main

def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(prog="crawl", description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("roots", nargs="*", type=Path,
                    help=".app bundles, .ipa files, or directories holding them")
    ap.add_argument("--corpus", type=Path,
                    help="a corpus.json written by static_survey, instead of roots")
    ap.add_argument("--udid", required=True,
                    help="the simulator, or 'booted'; simbox:NAME for a phone of x86Sim's "
                         "on another host, set up by the IOS32_SIMBOX_* variables")
    ap.add_argument("--host", default=HOST)
    ap.add_argument("--out", type=Path, required=True)
    ap.add_argument("--keys", type=Path,
                    help="JSON lines with \"key\" and \"source\" (a set's apps.jsonl): each "
                         "app is called by the key the list gives its source, and one the "
                         "list does not name is left out")
    ap.add_argument("--only", nargs="*", default=[], help="keys or bundle identifiers")
    ap.add_argument("--exclude", type=Path, action="append", default=[],
                    help="a directory under a root not to look in (repeatable)")
    ap.add_argument("--resume", action="store_true",
                    help="skip apps that already have a result in OUT/crawl")
    ap.add_argument("--batch", type=int, default=10,
                    help="apps staged at once (they are removed after each batch)")
    ap.add_argument("--min-free-gb", type=float, default=4.0,
                    help="pass over a batch that would leave less free")
    ap.add_argument("--keep-data", action="store_true",
                    help="do not clear each app's saved data before it runs")
    ap.add_argument("--display", default=None,
                    help="simctl's --display for screenshots (an iPhone Duo has two)")
    ap.add_argument("--steps", type=int, default=60)
    ap.add_argument("--seconds", type=float, default=240)
    ap.add_argument("--boot", type=float, default=4)
    ap.add_argument("--restarts", type=int, default=1)
    ap.add_argument("--seed", type=int, default=1)
    ap.add_argument("--crawl", default="", help="extra IOS32_CRAWL settings, k=v,...")
    ap.add_argument("--env", action="append", default=[],
                    help="extra launcher environment, K=V (repeatable)")
    ap.add_argument("--launch-arg", action="append", default=[],
                    help="an argument for the launcher's command line (repeatable); "
                         "another language is --launch-arg=-AppleLanguages "
                         "--launch-arg='(en)' -- the = keeps the dash from reading as an option")
    ap.add_argument("--no-keep-images", action="store_true",
                    help="do not keep the launcher's conversions in OUT/images (a big "
                         "corpus's images are more than this disk has)")
    ap.add_argument("--png", dest="jpeg", action="store_false",
                    help="keep the full-size PNG screenshots and the logs as they are, "
                         "instead of JPEGs and gzipped logs")
    ap.add_argument("--no-ocr", action="store_true",
                    help="do not read the words in each screenshot (GL screens then "
                         "get only the grid)")
    ap.add_argument("--boot-timeout", type=float, default=900,
                    help="seconds to wait for the crawl to start; a big app is "
                         "converted by the launcher first")
    ap.add_argument("--launch-timeout", type=float, default=240,
                    help="seconds after the guest itself began (its bundle line in "
                         "the log) to wait for the crawl to start before calling "
                         "the launch hung")
    ap.add_argument("--quiet", type=float, default=300,
                    help="seconds without a crawl event before the app is called stuck; "
                         "a restart of a big app is a minute or two of silence")
    ap.add_argument("--quiet-cap", type=float, default=900,
                    help="seconds without a crawl event before an app whose log shows "
                         "it still loading (looping, with its heaps growing) is "
                         "called stuck all the same")
    ap.add_argument("--blank-streak", type=int, default=BLANK_STREAK,
                    help="stop with exit 6 when this many apps in a row drew one colour "
                         "only, which is the simulator's drawing gone; 0 never stops")
    ap.add_argument("--host-patience", type=float, default=HOST_PATIENCE,
                    help="seconds a simbox host, its container or the mount of its files "
                         "may go without answering before the crawl stops with exit 5")
    args = ap.parse_args(argv)

    try:
        args.sim = simulator(args.udid, os.environ, display=args.display,
                             patience=args.host_patience)
    except Misconfigured as e:
        print(f"crawl: {e}")
        return 2
    try:
        return crawl_corpus(args)
    except Misconfigured as e:
        print(f"crawl: {e}")
        return 2
    except HostGone as e:
        print(f"crawl: stopped -- {e}. Nothing is recorded for the app that was running; "
              f"run again with --resume once the host answers.", flush=True)
        return 5
    finally:
        args.sim.close()


def crawl_corpus(args) -> int:
    """main's work once the simulator is chosen: every app, a batch at a time.
    Its exits are main's (0, 2, 3, 4 and 6); a host that is gone and a simulator
    set up wrongly are raised to main, which says them as 5 and 2."""
    sim = args.sim
    if args.corpus:
        apps = [App(**d) for d in json.loads(args.corpus.read_text())]
    else:
        apps = discover(args.roots, exclude=args.exclude)
    if args.keys:
        apps = named_keys(apps, args.keys)
    if args.only:
        want = set(args.only)
        apps = [a for a in apps if a.key in want or a.identifier in want]
    out = args.out / "crawl"
    out.mkdir(parents=True, exist_ok=True)
    results = out / "results.jsonl"
    if args.resume and results.exists():
        done = {json.loads(l)["key"] for l in results.read_text().splitlines() if l.strip()}
        apps = [a for a in apps if a.key not in done]
    if not apps:
        print("nothing to crawl")
        return 2

    data = sim.container(args.host)
    if not data:
        print(f"{args.host} is not installed on {args.udid}")
        return 2
    forget_running(data)
    unshelve(data)
    unstage_leftovers(data, sim)
    present = installed(data)
    in_use = {ident: name for name, ident in present.items() if ident}
    runnable = []
    for a in apps:
        other = in_use.get(a.identifier)
        if other is not None and other != a.dirname():
            # The launcher finds an app by identifier; with two of them it
            # would start whichever it met first.
            print(f"{a.key}: skipped -- {a.identifier} is already installed as {other}")
            continue
        runnable.append(a)
    apps = runnable
    revision = lowering_revision()
    args.ocr = None if args.no_ocr else ocr_tool(args.out)
    images = args.out / "images"
    spec = ",".join(f"{k}={v}" for k, v in (
        ("steps", args.steps), ("seconds", args.seconds), ("boot", args.boot),
        ("restarts", args.restarts), ("seed", args.seed)))
    if args.crawl:
        spec += "," + args.crawl

    groups = batches(apps, args.batch)
    print(f"{len(apps)} apps in {len(groups)} batches; IOS32_CRAWL={spec}")
    recorded = Results(results, args.blank_streak)
    try:
        return crawl_batches(args, groups, data, present, images, revision, spec, recorded)
    finally:
        # Fewer blank apps than make a streak are what they look like.
        recorded.release()


def crawl_batches(args, groups: list[list[App]], data: Path, present: dict[str, str],
                  images: Path, revision: int, spec: str, recorded: Results) -> int:
    """Each batch staged, run and removed; exits 0, 3, 4 and 6."""
    sim = args.sim
    out = args.out / "crawl"
    passed_over = 0
    for n, group in enumerate(groups, 1):
        need = sum(sum(m.file_size for m in members(a)) if a.archive else
                   sum(f.stat().st_size for f in a.bundle().rglob("*") if f.is_file())
                   for a in group if a.dirname() not in present)
        # A mount whose host has gone blocks the first call into it, here.
        sim.reach(data)
        free = shutil.disk_usage(data).free
        if free - need < args.min_free_gb * 2**30:
            print(f"batch {n}: {free / 2**30:.1f} GB free and {need / 2**30:.1f} GB to "
                  f"stage would leave less than {args.min_free_gb} GB; passed over", flush=True)
            passed_over += 1
            continue
        note_staged(data, [a.dirname() for a in group if a.dirname() not in present])
        # One archive that will not unpack is that app's result, not the end of
        # the crawl: one stopped a whole resume on "invalid stored block
        # lengths" half way through writing itself out.
        staged: dict[str, Path] = {}
        damaged: set[str] = set()
        # The members an app was staged without in full, by app: its result
        # says so, because a sound that never plays or a picture that is half
        # there is otherwise read as the runtime's fault.
        damaged_members: dict[str, list[str]] = {}
        for a in group:
            if a.dirname() in present:
                continue
            try:
                names: list[str] = []
                staged[a.key] = stage(a, data, images, revision, damaged=names, sim=sim)
                if names:
                    damaged_members[a.key] = names
            except (zlib.error, zipfile.BadZipFile, EOFError, OSError) as e:
                sim.remove_tree(data / "Documents/apps" / a.dirname())
                sim.remove_images(image_dir(data, a.dirname()))
                damaged.add(a.key)
                v = {"key": a.key, "source": os.path.realpath(a.source),
                     "identifier": a.identifier, "name": a.name,
                     "end": "stopped", "reason": "damaged-archive",
                     "message": [f"{type(e).__name__}: {e}"], "presses": 0,
                     "screens": 0, "signals": {}, "preinstalled": False}
                recorded.add(v)
                print(f"[{n}/{len(groups)}] {a.key}: stopped/damaged-archive "
                      f"0 presses, 0 screens ({type(e).__name__}: {e})", flush=True)
        try:
            for app in group:
                if app.key in damaged:
                    continue
                outdir = out / app.key
                shutil.rmtree(outdir, ignore_errors=True)
                outdir.mkdir(parents=True)
                t0 = time.time()
                try:
                    v = run_one(app, args, data, outdir, spec)
                except HostGone:
                    print(f"[{n}/{len(groups)}] {app.key}: not recorded -- the simulator's "
                          f"host stopped answering", flush=True)
                    raise
                v["wall"] = round(time.time() - t0, 1)
                if v["reason"] == "not-in-front":
                    # Something the walk cannot answer is in front of the
                    # launcher -- a system dialogue -- and every app after this
                    # one would wait on it too. Not recorded, so --resume
                    # starts here.
                    print(f"[{n}/{len(groups)}] {app.key}: the launcher stayed behind "
                          f"something else for 30 s -- most likely a system dialogue on "
                          f"the simulator. Answer it, then run again with --resume.",
                          flush=True)
                    return 4
                v["preinstalled"] = app.key not in staged
                if app.key in damaged_members:
                    v["damaged_members"] = damaged_members[app.key]
                if app.key in staged and not args.no_keep_images:
                    keep_image(app, staged[app.key], images, revision)
                streak = recorded.add(v)
                sig = ",".join(sorted(v["signals"]))
                hurt = len(v.get("damaged_members", []))
                hurt_note = f", {hurt} damaged member{'s' if hurt != 1 else ''}" if hurt else ""
                how_far = f", stage {v['stage']}" if "stage" in v else ""
                held = ", held by its server" if v.get("held_by_server") else ""
                print(f"[{n}/{len(groups)}] {app.key}: {v['end']}/{v['reason'] or '-'} "
                      f"{v['presses']} presses, {v['screens']} screens{how_far}{held}"
                      f"{' signals ' + sig if sig else ''}{hurt_note}", flush=True)
                if streak:
                    blank = recorded.drop()
                    print(f"crawl: stopped -- the last {len(blank)} apps drew one colour and "
                          f"nothing else, which is what a simulator whose drawing is gone "
                          f"shows of every app. Nothing is recorded for them: "
                          f"{', '.join(blank)}. Look at one of their pictures and start the "
                          f"simulator again, then run again with --resume, which runs them "
                          f"again; if they do draw nothing, --blank-streak 0 goes on.",
                          flush=True)
                    return 6
        finally:
            try:
                sim.terminate(args.host)
                # Only what this run put there; an app it found installed stays.
                for path in staged.values():
                    sim.remove_tree(path)
                    sim.remove_images(image_dir(data, path.name))
                (data / STAGED).unlink(missing_ok=True)
            except HostGone:
                mend_after_a_lost_host(sim, data)
                raise
    if passed_over:
        print(f"crawl: {passed_over} of {len(groups)} batches passed over for want of room; "
              f"run again with --resume for them")
        return 3
    return 0


def mend_after_a_lost_host(sim: ThisDisk | Simbox, data: Path) -> None:
    """What can be put right of a run whose host stopped answering.

    Every question of the host now raises at once, so neither the launcher
    nor what the batch staged can be removed, and the mount is likely gone
    with the host: one bounded look at it, and if it answers, the running
    app's crawl-made data goes and the shelved data comes back, as the start
    of the next run would do. The staged bundles stay listed in
    Documents/crawl-staged.txt, which that start removes.
    """
    if sim.probe(data) is not True:
        print("crawl: the container's files do not answer either; the next run puts "
              "back what this one moved aside before it starts", flush=True)
        return
    forget_running(data)
    unshelve(data)
    print("crawl: the app's saved data is back in place; what the batch staged is left "
          f"for the next run to remove ({STAGED})", flush=True)


if __name__ == "__main__":
    raise SystemExit(main())
