"""libxml2, answered by the host's library, against the library itself.

An app of iOS 4 to 6 that links /usr/lib/libxml2.2.dylib walks libxml2's trees
as memory, at the 32-bit offsets its headers gave it, and some write them. The
host's libxml2 answers it through a copy of every tree in guest memory
(core/src/bridge/xml_bridge.mm); the launcher also ships libxml2 itself, built
for armv7, for an app that asks for a function the first does not answer.

tests/libxml2 is a 32-bit program that uses libxml2 the way such an app does:
every function answered here is called by it, it reads and writes the structs
by its own compiled-in offsets, and it writes down all it could tell. It is
built here against the iOS SDK's own headers and run twice, once with each
library, and what it wrote has to be the same.
"""

from __future__ import annotations

import contextlib
import difflib
import functools
import gzip
import io
import os
import re
import socket
import socketserver
import subprocess
import tempfile
import threading
import time
from concurrent.futures import ThreadPoolExecutor
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from xml.etree import ElementTree

from tests.harness import M32RUN, ROOT, check, launcher_model, launcher_view, read_source, shipped_libxml2, tier

_PROGRAM = ROOT / "tests/libxml2"

# What a program can tell the two libraries apart by, and why it may.
_KNOWN = [
    # xmlGenericError's own callers inside the library: with xmlParserError as
    # the handler of a context, libxml2 says "parser " and then "error : ".
    # The shipped build compares the handler with its own xmlParserError, whose
    # address its linker wrote without the bit that says Thumb, and never finds
    # them equal. A device's library does, as the host's.
    *[([f'{what}: "error: "'], [f'{what}: "parser "', f'{what}: "error : "'])
      for what in ("generic", "generic", "by the variable", "xmlGenericError", *["  generic"] * 3)],
    # ...and with it the input an error is in, which the one says in a piece.
    (['  generic: "Entity: line 1: "', r'  generic: "\n"'], [r'  generic: "Entity: line 1: \n"']),
    # Two text nodes side by side, which only a program makes: 2.9.13 joins
    # them in a copy of their parent, 2.9.14 copies both. Written out, the two
    # copies are the same.
    (["a copy of two texts side by side has 2"], ["a copy of two texts side by side has 1"]),
    # XPointer's string-range() is the bridge's own. 2.9.14 looks for text in a
    # node and gives up on a place, looks for a single letter for ever, and
    # reads address 0 for a place out of a variable: paths.c asks for those
    # only where the first of them has an answer.
    ([], ["  /shop/title/text() 3 to /shop/title/text() 6", "  /shop/title/text() 11 to /shop/title/text() 14",
          "xpointer(string-range(//title,'s'))",
          *(f"  /shop/title/text() {at} to /shop/title/text() {at}" for at in (3, 11, 15)),
          "xpointer(string-range(//title/text(),'o',2,1)[2])", "  /shop/title/text() 9 to /shop/title/text() 9",
          "xpointer($places[1])", "  null", "xpointer($places/range-to(//b))", "  null"]),
]

_FLAGS = ["-target", "armv7-apple-ios6.0", "-mthumb", "-Os", "-g0", "-fno-stack-protector", "-fno-vectorize",
          "-fno-slp-vectorize", "-fno-builtin", "-Wno-deprecated-declarations",
          "-Wno-incompatible-function-pointer-types"]


@functools.cache
def _sdk() -> str:
    return subprocess.run(["xcrun", "--sdk", "iphoneos", "--show-sdk-path"], capture_output=True, text=True,
                          check=True).stdout.strip()


def _clang(*args: str) -> subprocess.CompletedProcess:
    sdk = _sdk()
    return subprocess.run(["xcrun", "--sdk", "iphoneos", "clang", *_FLAGS, "-isysroot", sdk,
                           f"-I{sdk}/usr/include/libxml2", *args], capture_output=True, text=True)


def _done(r: subprocess.CompletedProcess) -> str:
    if r.returncode != 0:
        raise SystemExit(f"{' '.join(map(str, r.args))}\nfailed:\n{r.stdout[-2000:]}\n{r.stderr[-4000:]}")
    return r.stdout


def _symbols(objects: list[Path], *which: str) -> set[str]:
    """The names nm gives of the objects, C's alone."""
    said = _done(subprocess.run(["xcrun", "nm", "-j", *which, *map(str, objects)], capture_output=True, text=True))
    return {line for line in said.split() if line.startswith("_")}


def _stub(path: Path, install_name: str, names: set[str]) -> None:
    """A library to link an armv7 program against: the SDK's own have no armv7 in them any more."""
    path.write_text(f"--- !tapi-tbd\ntbd-version: 4\ntargets: [ armv7-ios ]\ninstall-name: '{install_name}'\n"
                    "current-version: 1281\nexports:\n  - targets: [ armv7-ios ]\n"
                    f"    symbols: [ {', '.join(sorted(names))} ]\n...\n")


@functools.cache
def _libxml2s() -> frozenset[str]:
    """Every name the SDK's libxml2 has: some of the oldest are a word like `comment`."""
    return frozenset(re.findall(r"\b_\w+", (Path(_sdk()) / "usr/lib/libxml2.tbd").read_text()))


class _Built:
    """The program, built in a folder of its own, with where it writes its transcript."""

    def __init__(self, folder: Path, *defines: str, only: tuple[str, ...] = ()):
        self.files = folder / "files"
        self.files.mkdir()
        sources = [_PROGRAM / f"{name}.c" for name in only] or \
            sorted(p for p in _PROGRAM.glob("*.c") if p.name != "layout.c")
        objects = [folder / f"{p.stem}.o" for p in sources]
        with ThreadPoolExecutor(3) as pool:
            for r in pool.map(lambda pair: _clang(f'-DFOLDER="{self.files}"', "-Dmain=guest_main", *defines,
                                                  "-c", str(pair[0]), "-o", str(pair[1])), zip(sources, objects)):
                _done(r)
        self.link(folder, objects)

    def link(self, folder: Path, objects: list[Path], also: frozenset[str] = frozenset()) -> None:
        """`also` is what is said to be libxml2's besides the names that are."""
        start = folder / "start.o"
        _done(_clang("-c", str(_PROGRAM / "start.s"), "-o", str(start)))
        objects = [start, *objects]
        wanted = _symbols(objects, "-u") - _symbols(objects, "-gU")
        self.uses = wanted & (_libxml2s() | also)
        _stub(folder / "libxml2.tbd", "/usr/lib/libxml2.2.dylib", self.uses)
        _stub(folder / "libSystem.tbd", "/usr/lib/libSystem.B.dylib", wanted - self.uses | {"dyld_stub_binder"})
        program = folder / "program"
        _done(_clang("-nostdlib", *map(str, objects), str(folder / "libSystem.tbd"), str(folder / "libxml2.tbd"),
                     "-o", str(program)))
        self.image = folder / "program.i32"
        _done(subprocess.run([str(M32RUN), "--build-image", str(program), str(self.image)],
                             capture_output=True, text=True))

    def run(self, *args: str, **env: str) -> tuple[list[str], str]:
        """What the program wrote down, and m32run's own output."""
        transcript = self.files / "transcript"
        for left in self.files.iterdir():
            left.unlink()
        r = subprocess.run([str(M32RUN), str(self.image), *args], capture_output=True, text=True, errors="replace",
                           timeout=600, env={**os.environ, **env})
        wrote = transcript.read_text(encoding="utf-8", errors="replace").splitlines() if transcript.exists() else []
        return wrote, re.sub(r"\033\[[0-9;]*m", "", r.stdout + r.stderr)


def _asked_of_servers() -> set[str]:
    """What tests/libxml2/servers.c uses, which the shipped library is built without."""
    with tempfile.TemporaryDirectory() as tmp:
        program = _Built(Path(tmp), '-DHTTP_AT="http://127.0.0.1:1"', '-DFTP_AT="127.0.0.1:1"', "-DFTP_PORT=1",
                         only=("main", "servers"))
    return program.uses


def _twice() -> list[str]:
    """The functions two rows of the tables answer, of which a call finds either."""
    rows = re.findall(r'^    \{"(_\w+)", (?!k[A-Z]|reinterpret_cast)', read_source("core/src/bridge/xml_bridge.mm"), re.M)
    return sorted({name for name in rows if rows.count(name) > 1})


def _table() -> set[str]:
    """The functions and the variables core/src/bridge/xml_bridge has an answer for."""
    text = read_source("core/src/bridge/xml_bridge.mm")
    # One name in it is not libxml2's: scope.mm, kDefaultError.
    return {name for name in re.findall(r'^    \{"(_\w+)",', text, re.M) if not name.startswith("_ios32_")}


@tier("mac")
def check_the_two_libxml2s_tell_a_program_the_same() -> None:
    """The host's libxml2 behind the bridge, and the library itself as guest code, to one program.

    With IOS32_XMLCHECK=1 the bridge also compares its two copies of every
    tree after each call, and says where they differ.
    """
    print("\nlibxml2: the host's and the shipped one, to one program")
    with tempfile.TemporaryDirectory() as tmp:
        for folder in ("alone", "beside"):
            (Path(tmp) / folder).mkdir()
        program = _Built(Path(tmp) / "alone", "-DTREES=0", "-DSEEDS=20")
        shipped, log = program.run("--lib", str(shipped_libxml2()), "--run")
        check("with the shipped library, the program ran to its end",
              (shipped[-1:], "the transcript is written" in log), (["==== end"], True))
        host, log = program.run("--run", IOS32_XMLCHECK="1")
        check("with the host's, the program ran to its end",
              (host[-1:], "the transcript is written" in log, re.findall(r"no bridge for \S+", log)),
              (["==== end"], True, []))
        check("...and the tree the program sees and the host's said the same after every call",
              re.findall(r"ios32: after .*", log), [])
        # With other documents about, a call that goes over one reads that one
        # alone, and what was taken out of it by hand has to be thought of.
        beside, _ = _Built(Path(tmp) / "beside", "-DTREES=0", "-DSEEDS=20", "-DBESIDE=6000").run("--run")
        check("...and it says the same with a document beside it that is larger than all of its own",
              (beside[-1:], beside == host), (["==== end"], True))

        differ = [(shipped[a:b], host[c:d]) for what, a, b, c, d in
                  difflib.SequenceMatcher(None, shipped, host, autojunk=False).get_opcodes() if what != "equal"]
        check("every line but the ones two versions of libxml2 differ in is the same",
              sorted(differ), sorted(_KNOWN))
        check("...of several thousand, a tree changed at random twenty times over among them",
              (len(host) > 3500, sum(line.startswith("seed ") for line in host)), (True, 20))

        # The app is linked with the newest SDK, whose list says nothing of the
        # two that iOS 16's library does not export, and it would not start
        # there with either. As its 16.4 has it: xcrun dyld_info -exports, on
        # usr/lib/libxml2.2.dylib in the simulator's runtime.
        check("...and none of the bridge's own calls is of a name iOS 16 has not",
              sorted(_symbols([ROOT / "build/core/src/bridge/xml_bridge.o"], "-u") & {"_xmlErrMemory", "_xmlMemSize"}), [])
        check("no function is answered by two rows", _twice(), [])
        check("the program uses every function and every variable that is answered, or the one that asks servers does",
              sorted(_table() - program.uses - _asked_of_servers()), [])
        era = {line for line in (ROOT / "tests/data/libxml2-functions.txt").read_text().split("\n")
               if line.startswith("_")}
        check("...among them all that apps of the era were found to use",
              (sorted(era - program.uses), len(era)), ([], 237))
        check("...and the launch would leave this program the host's",
              re.findall(r"(?m)^  libxml2: (.*?) *$", log), ["the host's answers every name it binds"])


@tier("mac")
def check_the_structs_are_the_ones_the_headers_declare() -> None:
    """Every offset the bridge reads and writes a guest's struct at, against libxml2's headers for armv7."""
    print("\nlibxml2: the 32-bit layouts")
    state = read_source("core/src/bridge/xml_bridge.mm")
    rows = re.findall(r"^    IOS32_XML_FIELD\((\w+), (\d+), \w+, ([\w.]+)", state, re.M)
    check("the table of fields is found, a row to each", (len(rows) > 150, len(rows)),
          (True, len(re.findall(r"^ *IOS32_XML_FIELD\(", state, re.M))))
    with tempfile.TemporaryDirectory() as tmp:
        def compiled(rows: list[tuple[str, str, str]]) -> list[str]:
            (Path(tmp) / "fields.inc").write_text("".join(f"FIELD({s}, {at}, {f})\n" for s, at, f in rows))
            return re.findall(r"error: .*", _clang(f"-I{tmp}", "-fsyntax-only", str(_PROGRAM / "layout.c")).stderr)

        check("every row is where the compiler puts the field", compiled(rows), [])
        moved = [(s, str(int(at) + 4), f) if i == 5 else (s, at, f) for i, (s, at, f) in enumerate(rows)]
        check("...which one moved by a word is not", len(compiled(moved)), 1)


@tier("anywhere")
def check_an_object_is_found_by_what_is_behind_it() -> None:
    """The bridge asks for a guest's object by the host's address at every call of a parser whose input the guest was
    given, so it does not look through all there are: a thousand parsers left open took each call the time of a
    thousand. The index it has for that is right for as long as what is behind an object is written in one place."""
    print("\nlibxml2: an object is found by what is behind it")
    text = read_source("core/src/bridge/xml_bridge.mm")

    def body(head: str) -> str:
        return text[text.index(head):].split("\n}\n", 1)[0]
    check("nothing is looked through for it", ("by_host.equal_range(host)" in body("Handle* XmlState::handleFor("),
                                               ": handles)" in body("Handle* XmlState::handleFor(")), (True, False))
    # The other is a document's table, which is not among them.
    check("what is behind one is written in one place",
          (re.findall(r"\b(?:h|made|handle)(?:->|\.)host = [^=].*", text),
           len(re.findall(r"make_unique<Handle>\(\)", text))),
          (["h.host = host;", "h->host = const_cast<void*>(host);"], 3))
    check("...and an object that goes, goes from there too",
          ("standFor(*h, nullptr);\n    handles.erase(at);" in body("void XmlState::drop("),
           text.count("handles.erase("), "by_host.clear();\n    handles.clear();" in text, text.count(" handles.clear()")),
          (True, 1, True, 1))


@tier("mac")
def check_a_session_leaves_nothing_of_libxml2s() -> None:
    """What an app never freed, given back when it is closed.

    The program leaves one of everything -- trees whose links it wrote itself
    among them -- 501 times, and 1001 times. m32run --end ends the session as
    the launcher does, and counts the blocks the process made and did not
    free: one left behind each time would be five hundred more. Two long runs,
    and not a long one beside a single time, which would also count what the
    frameworks make for themselves at the first of everything.
    """
    print("\nlibxml2: what a closed app leaves")
    left, sizes = [], []
    for times in (501, 1001):
        with tempfile.TemporaryDirectory() as tmp:
            program = _Built(Path(tmp), f"-DUNFREED={times}", only=("main", "unfreed"))
            wrote, log = program.run("--end")
            m = re.search(r"the run left (-?\d+) blocks of the host's, and (-?\d+) once the session was over", log)
            check(f"{times} of everything, left", (wrote[-1:], m is not None), (["==== end"], True))
            left.append((int(m.group(1)), int(m.group(2))) if m else (0, 0))
            sizes.append("".join(re.findall(r"the most of those by size: (.*)", log)))
            check("...and no function of the program's is entered to free it",
                  re.findall(r"ios32 guest: .*(?:was entered|was written to).*", log), [])
    while_it_ran, once_over = (more - fewer for fewer, more in zip(*left))
    check("five hundred more are many blocks more while it runs",
          "many" if while_it_ran > 250000 else left, "many")
    check("...and not one to each once it is over", "few" if abs(once_over) < 250 else (left, sizes), "few")


def _list_of(items: int) -> bytes:
    """A document of that many items, with namespaces declared at the top and on the way."""
    inside = "".join(f"<l:item id='{i}'><l:name>item {i}</l:name>"
                     f"<m:more xmlns:m='urn:more{i % 7}' m:k='v'>text</m:more></l:item>" for i in range(items))
    return f"<l:list xmlns:l='urn:list'>{inside}</l:list>".encode()


class _SlowServer(BaseHTTPRequestHandler):
    """Two documents, a tenth of one every hundredth of a second: whole.xml, and broken.xml, which breaks off."""

    whole = _list_of(300)
    broken = whole[:len(whole) * 2 // 3] + b"</wrong>"

    def do_GET(self) -> None:
        body = self.whole if self.path == "/whole.xml" else self.broken
        self.send_response(200)
        self.send_header("Content-Type", "text/xml")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        step = len(body) // 10 + 1
        for i in range(0, len(body), step):
            self.wfile.write(body[i:i + step])
            self.wfile.flush()
            time.sleep(0.01)

    def log_message(self, *args: object) -> None:
        pass


@tier("mac")
def check_the_other_threads_run_while_a_server_is_waited_for() -> None:
    """A document read from a slow server by one thread while another makes and frees trees.

    libxml2 makes and frees nodes as the bytes come in, and says so to the
    bridge, whose account of the trees is the session's. Done without the turn
    it was done under the other thread's hands, and the program died of it.
    """
    print("\nlibxml2: a slow server, and a thread that does not wait for it")
    server = ThreadingHTTPServer(("127.0.0.1", 0), _SlowServer)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    try:
        with tempfile.TemporaryDirectory() as tmp:
            program = _Built(Path(tmp), f'-DREMOTE="http://127.0.0.1:{server.server_port}"', only=("main", "remote"))
            wrote, _ = program.run("--run")
    finally:
        server.shutdown()
        server.server_close()
    # What the document has, counted here: a reader stops at each beginning,
    # text and end.
    stops = [(event, e) for event, e in ElementTree.iterparse(io.BytesIO(_SlowServer.whole), ("start", "end"))]
    elements = sum(event == "start" for event, _ in stops)
    named = sum(e.tag.startswith("{urn:list}") for _, e in stops)
    order: list[tuple[str, ElementTree.Element]] = []
    for event, e in stops:
        order.append((event, e))
        if event == "start" and e.text:
            order.append(("text", e))
    expanded = sum(len(list(e.iter())) - 1 for event, e in order[49::50] if event == "start")
    heard = len(re.findall(rb"<[lm]:[^<>]*>", _SlowServer.broken))
    once = [f"a document: {elements} elements",
            "the other thread ran meanwhile: yes",
            f"a reader: {len(order)} nodes, {named} of the namespace, {expanded} in the ones expanded",
            f"a broken one: null, {heard} heard, {heard} in their place, error 77"]
    check("each document is read whole, four times over, and the other thread's trees are whole too",
          wrote, ["==== remote", *once * 4, "==== end"])


class _Http(BaseHTTPRequestHandler):
    """A server that says who it is, moves a document, keeps one for some, and says back what it is sent."""

    doc = "<?xml version='1.0'?><d>a text</d>".encode()
    kept: dict[str, bytes] = {}

    def _answer(self, code: int, body: bytes = b"", **headers: str) -> None:
        self.send_response(code)
        for name, value in headers.items():
            self.send_header(name.replace("_", "-"), value)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self) -> None:
        if self.path in ("/doc.xml", "/slow"):
            time.sleep(0.3 if self.path == "/slow" else 0)
            self._answer(200, self.doc, Content_Type="text/xml; charset=ISO-8859-1")
        elif self.path == "/moved":
            host, port = self.server.server_address[:2]
            self._answer(302, Location=f"http://{host}:{port}/doc.xml")
        elif self.path == "/secret":
            self._answer(401, WWW_Authenticate='Basic realm="here"')
        elif self.path in self.kept:
            self._answer(200, self.kept[self.path])
        elif self.path.startswith("http://"):
            self._answer(200, f"asked for {self.path}".encode())
        else:
            self._answer(404)

    def _sent(self) -> None:
        sent = self.rfile.read(int(self.headers.get("Content-Length") or 0))
        if self.path == "/echo":
            self._answer(200, f"{self.command} {self.headers.get('X-Own')} {sent!r}".encode(), Content_Type="text/plain")
        else:
            self.kept[self.path] = sent
            self._answer(200)

    do_POST = do_PUT = _sent

    def log_message(self, *args: object) -> None:
        pass


class _Ftp(socketserver.StreamRequestHandler):
    """As much of a server for FTP as a client that reads asks for: a folder with two files."""

    files = {"a.xml": b"<a>of a folder</a>", "b.xml": b"<b/>"}
    lines = {"a.xml": "-rw-r--r--   1 one      many           18 Jan  5  2010 a.xml",
             "b.xml": "-rw-------   2 other    many            4 Feb 16 12:34 b.xml"}

    def _say(self, line: str) -> None:
        self.wfile.write(f"{line}\r\n".encode())

    def _send(self, body: bytes) -> None:
        self._say("150 here it comes")
        line, _ = self.listening.accept()
        with line, contextlib.suppress(OSError):
            line.sendall(body)
            line.shutdown(socket.SHUT_WR)
            # Not before the client is done with it. libxml2 that finds both
            # lines at once takes the first, waits 15 s for the second to
            # arrive, which it has, and hangs up.
            line.settimeout(30)
            while line.recv(64):
                pass
        self.listening.close()
        self._say("226 that is all")

    def handle(self) -> None:
        self._say("220-a server")
        self._say("220 ready")
        for raw in self.rfile:
            word, _, rest = raw.decode().strip().partition(" ")
            name = rest.rsplit("/", 1)[-1]
            match word.upper():
                case "USER": self._say("331 and the password")
                case "PASS": self._say("230 come in")
                case "TYPE": self._say("200 so it is")
                case "CWD": self._say("250 there" if rest in ("/dir", "/dir/") else "550 no such folder")
                case "SITE": self._say("200 on to there")
                case "DELE": self._say("250 gone" if name in self.files else "550 no such file")
                case "PASV" | "EPSV" as how:
                    self.listening = socket.create_server(("127.0.0.1", 0))
                    port = self.listening.getsockname()[1]
                    self._say(f"227 at (127,0,0,1,{port >> 8},{port & 255})" if how == "PASV" else f"229 at (|||{port}|)")
                case "LIST":
                    lines = [line for file, line in self.lines.items() if name in ("", "-L", file)]
                    self._send("".join(f"{line}\r\n" for line in lines).encode())
                case "RETR": self._send(self.files[name])
                case "QUIT":
                    # A client that is closed does not wait for it.
                    with contextlib.suppress(OSError):
                        self._say("221 goodbye")
                    return
                case _: self._say("500 what?")


@tier("mac")
def check_the_clients_for_servers_say_what_they_were_told() -> None:
    """libxml2's own clients for HTTP and FTP, against two servers of this check's.

    The shipped library is built without them, so the second program is the
    same source built for the Mac, which the host's library answers with
    nothing between them.
    """
    print("\nlibxml2: the clients for HTTP and FTP, and a module")
    http = ThreadingHTTPServer(("127.0.0.1", 0), _Http)
    ftp = socketserver.ThreadingTCPServer(("127.0.0.1", 0), _Ftp)
    ftp.daemon_threads = True
    for server in (http, ftp):
        threading.Thread(target=server.serve_forever, daemon=True).start()
    port = ftp.server_address[1]
    try:
        with tempfile.TemporaryDirectory() as tmp:
            defines = (f'-DHTTP_AT="http://127.0.0.1:{http.server_port}"', f'-DFTP_AT="127.0.0.1:{port}"',
                       f"-DFTP_PORT={port}")
            program = _Built(Path(tmp), *defines, only=("main", "servers"))
            wrote, _ = program.run("--run")
            own = Path(tmp) / "own"
            (own / "files").mkdir(parents=True)
            sdk = _done(subprocess.run(["xcrun", "--sdk", "macosx", "--show-sdk-path"], capture_output=True, text=True))
            _done(subprocess.run(
                ["xcrun", "clang", "-w", "-isysroot", sdk.strip(), f"-I{sdk.strip()}/usr/include/libxml2",
                 f'-DFOLDER="{own}/files"', *defines, str(_PROGRAM / "main.c"), str(_PROGRAM / "servers.c"), "-lxml2",
                 "-o", str(own / "program")], capture_output=True, text=True))
            subprocess.run([str(own / "program")], capture_output=True, timeout=120)
            mac = (own / "files/transcript").read_text().splitlines()
    finally:
        for server in (http, ftp):
            server.shutdown()
            server.server_close()
    check("a program of the Mac's own ran to its end, and was answered",
          (mac[-1:], sum("<d>a text</d>" in line for line in mac), sum("of a folder" in line for line in mac)),
          (["==== end"], 6, 5))
    check("a 32-bit one behind the bridge heard the same",
          list(difflib.unified_diff(mac, wrote, lineterm="", n=0)), [])


@tier("mac")
def check_libxml2s_time_grows_with_the_document() -> None:
    """The copies a tree is kept in, and what looking for the guest's writes costs, on four times the document.

    What is quadratic takes sixteen times as long, however often it is run. The
    best of three runs, because the machine has other work, and of up to nine
    where one of them looks slow: a runner of GitHub's gave the larger document
    no undisturbed run in three.
    """
    print("\nlibxml2: a document of 4,000 items and one of 16,000")
    with tempfile.TemporaryDirectory() as tmp:
        program = _Built(Path(tmp), "-DSPEED", "-DMORE=16000", only=("main", "speed"))
        best: dict[tuple[str, int], float] = {}

        # Below a millisecond there is nothing to compare.
        def slow() -> dict[str, tuple[float, float]]:
            return {w: (best[w, 4000], best[w, 16000]) for w, items in list(best)
                    if items == 16000 and (w, 4000) in best and best[w, 16000] > 10 * max(best[w, 4000], 1.0)}

        for turn in range(9):
            if turn >= 3 and not slow():
                break
            for line in program.run("--run")[0]:
                m = re.match(r"(.+), (\d+): ([\d.]+) ms$", line)
                if m:
                    key = (m.group(1), int(m.group(2)))
                    best[key] = min(best.get(key, 1e9), float(m.group(3)))
        what = [name for name, items in best if items == 16000]
        check("each of the ways a document is used was timed at both sizes",
              (len(what) >= 12, [w for w in what if (w, 4000) not in best]), (True, []))
        check("none takes ten times as long", slow(), {})


_ASKS_FOR = """
#include <libxml/parser.h>
// No version of the library has it.
void* xmlNothingOfTheKind(xmlDocPtr d);
int main(void) {
    xmlDocPtr d = xmlReadMemory("<a/>", 4, 0, 0, 0);
    void* p = %s;
    xmlFreeDoc(d);
    return p != 0;
}
"""


@tier("mac")
def check_an_app_gets_the_library_that_answers_it_whole() -> None:
    """The launch's question: is there a libxml2 function this app binds that the host's side does not answer.

    LibcBridge::unansweredLibxml2 is what runtime_launch.mm decides by, and
    m32run prints what it says of an image.
    """
    print("\nlibxml2: which of the two an app gets")
    with tempfile.TemporaryDirectory() as tmp:
        shipped = Path(tmp) / "libxml2.dylib"
        shipped.write_bytes(gzip.decompress((ROOT / "ios32/GuestLibraries/libxml2.2.guestlib").read_bytes()))
        # Those of the SDK's that the release has, so that a later SDK's own
        # additions, which no app of the era binds, are not asked for.
        both = _libxml2s() & _symbols([shipped], "-gU")
    check("the SDK's libxml2 and the shipped one have most of their names in common", len(both) > 1500, True)
    every = "".join(f"extern char {name[1:]};\n" for name in sorted(both)) + \
        "const void* const all[] = {" + ", ".join(f"&{name[1:]}" for name in sorted(both)) + "};\n" + \
        "int main(void) { return all[0] == 0; }\n"
    answered = ["the host's answers every name it binds"]
    for what, text, want in (("only what is answered", _ASKS_FOR % "0", answered),
                             ("every name there is", every, answered),
                             ("a function that is not", _ASKS_FOR % "xmlNothingOfTheKind(d)",
                              ["not answered by the host's: _xmlNothingOfTheKind"])):
        with tempfile.TemporaryDirectory() as tmp:
            source, program = Path(tmp) / "asks.c", _Built.__new__(_Built)
            source.write_text(text)
            _done(_clang("-Dmain=guest_main", "-c", str(source), "-o", f"{tmp}/asks.o"))
            program.link(Path(tmp), [Path(tmp) / "asks.o"], frozenset({"_xmlNothingOfTheKind"}))
            r = subprocess.run([str(M32RUN), str(program.image)], capture_output=True, text=True)
            check(f"an app that asks for {what}", re.findall(r"(?m)^  libxml2: (.*?) *$", r.stdout), want)

    runtime = read_source("core/host/guest_runtime.mm")
    i = runtime.index('if (!strcmp(shipped.install_name, "libxml2.2.dylib")) {')
    gate = runtime[i:runtime.index("NSString* src = [hostBundle() pathForResource:", i)]
    check("the launch asks it of the app and of every library it brought, and with an answer to all loads no copy",
          ("LibcBridge::unansweredLibxml2(*s->image, unanswered);" in gate,
           "for (const Image* lib : s->libraries) LibcBridge::unansweredLibxml2(*lib, unanswered);" in gate,
           "if (host && unanswered.empty()) {" in gate, gate.count("continue;"),
           "launcher's own copy is loaded instead" in gate),
          (True, True, True, 1, True))
    check("...by the person's choice, which is Automatic until they make another, and IOS32_LIBXML2 before it",
          ('const char* which = getenv("IOS32_LIBXML2");' in gate,
           'const bool host = which ? !strcmp(which, "host") : g_host_libxml2;' in gate,
           "BOOL g_host_libxml2 = YES;" in runtime,
           "+ (void)setHostLibxml2:(BOOL)host { g_host_libxml2 = host; }" in runtime),
          (True, True, True, True))
    model = launcher_model()
    i = model.index("        Ios32Runtime.setExpandedScreen(want)")
    check("...which the launcher hands over before every launch, and puts back with the other settings",
          ("Ios32Runtime.setHostLibxml2(libxml2 == .automatic)"
           in model[i:model.index("let ok = Ios32Runtime.launch(app,", i)],
           "libxml2 = Self.saved(Self.libxml2Key, or: .automatic)" in model,
           "choose(libxml2: .automatic)" in model[model.index("func resetSettings()"):model.index("var settingsAreDefault")],
           "&& libxml2 == .automatic" in model[model.index("var settingsAreDefault"):],
           'private static let libxml2Key = "setting.libxml2"' in model),
          (True, True, True, True, True))
    view = launcher_view()
    check("...from a section of its own on the settings screen",
          ("        libxml2Section\n" in view[:view.index("private var executionSection")],
           'Picker("libxml2",' in view,
           "ForEach(Libxml2Choice.allCases) { Text($0.label).tag($0) }" in view),
          (True, True, True))
    check("...with Automatic before Bundled, each by the number it was saved by before it had that name",
          re.findall(r"(?m)^    case (\w+) = (\d)$", model.split("enum Libxml2Choice", 1)[1].split("\n}\n", 1)[0]),
          [("automatic", "1"), ("bundled", "0")])
