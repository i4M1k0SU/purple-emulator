"""capstone and libffi: the git submodules they are, the release each is everywhere it is named, and what is built of them."""

from __future__ import annotations

from pathlib import Path
import importlib.metadata
import re
import subprocess
import tempfile

from tests.harness import M32RUN, ROOT, check
from tests.harness import tier  # noqa: E402

# The submodules: where each is checked out, where it is fetched from, its release, and the commit of that
# release's tag, which is what the superproject records for it. Moving one to another release is a change to
# its line here, to the gitlink, and to every place check_capstone_is_one_release_everywhere and
# check_the_libffi_headers_are_its_templates_filled_in read.
SUBMODULES = {
    "third_party/capstone": ("https://github.com/capstone-engine/capstone.git", "5.0.9",
                             "022575848782a4801fd150fdbc927effcbca0864"),
    "third_party/libffi": ("https://github.com/libffi/libffi.git", "v3.8.3",
                           "0051b11c99779f8aa9ea912919c8421dea3e7a24"),
}
CAPSTONE_RELEASE = SUBMODULES["third_party/capstone"][1]
LIBFFI_RELEASE = SUBMODULES["third_party/libffi"][1].removeprefix("v")


def _index(root: Path, paths: list[str]) -> list[tuple[str, str, str]]:
    """What the index records under `paths`: (mode, object, path) each, as `git ls-files -s` says it."""
    r = subprocess.run(["git", "ls-files", "-s", "--", *paths], cwd=root, capture_output=True, text=True)
    return [(m[1], m[2], m[3]) for m in re.finditer(r"(?m)^(\d+) ([0-9a-f]+) \d+\t(.+)$", r.stdout)]


def _gitmodules(root: Path) -> dict[str, dict[str, str]]:
    """.gitmodules, as {path: {key: value}} of each submodule."""
    r = subprocess.run(["git", "config", "--file", ".gitmodules", "--list"], cwd=root, capture_output=True,
                       text=True)
    by_name: dict[str, dict[str, str]] = {}
    for m in re.finditer(r"(?m)^submodule\.(.+)\.(\w+)=(.*)$", r.stdout):
        by_name.setdefault(m[1], {})[m[2]] = m[3]
    return {v.get("path", name): v for name, v in by_name.items()}


def _the_submodules_are_the_releases_chosen(root: Path = ROOT, index=_index) -> None:
    """capstone and libffi are git submodules, each at the commit of the release chosen, and checked out there.

    They used to be checked in as built static libraries -- capstone's for the Mac, the simulator and a
    device, libffi's for a device, with nothing that said how the second was made -- and the simulator
    and the Mac took the SDK's libffi, with headers copied from the Mac's SDK. Now each is its project's
    own repository at the commit of a release's tag (SUBMODULES), fetched from where .gitmodules says,
    and built by the Makefile. The superproject records the commit and nothing else of it: no file of
    either is tracked here. And where the suite runs, each is checked out at that commit, which is what
    the licence texts and the headers the checks read are of.
    """
    print("\ncapstone and libffi are submodules at the releases chosen")
    modules = _gitmodules(root)
    check(".gitmodules names the two, each with its upstream repository",
          {path: modules.get(path, {}).get("url") for path in sorted(set(modules) | set(SUBMODULES))},
          {path: url for path, (url, _release, _commit) in sorted(SUBMODULES.items())})
    recorded = index(root, list(SUBMODULES))
    check("the superproject records each as a commit (mode 160000), the commit of its release's tag, and no "
          "file of either",
          recorded, [("160000", commit, path) for path, (_url, _release, commit) in sorted(SUBMODULES.items())])
    heads = {}
    for path in SUBMODULES:
        if not (root / path / ".git").exists():
            heads[path] = "not checked out: git submodule update --init"
            continue
        r = subprocess.run(["git", "rev-parse", "HEAD"], cwd=root / path, capture_output=True, text=True)
        heads[path] = r.stdout.strip() or r.stderr.strip()
    check("...and each is checked out at that commit",
          heads, {path: commit for path, (_url, _release, commit) in SUBMODULES.items()})


@tier("anywhere")
def check_the_submodules_are_the_releases_chosen() -> None:
    _the_submodules_are_the_releases_chosen()


def _capstone_is_one_release_everywhere(root: Path = ROOT) -> None:
    """capstone is one release -- the submodule's -- in every place that names or holds one.

    The lowering is byte for byte what one release of capstone answers, and the Python tools and the
    Rust lowering are held to each other as the same decoder, so there is one release: the one the
    submodule is checked out at (SUBMODULES). Its headers say it (CS_API_MAJOR, CS_API_MINOR,
    CS_VERSION_EXTRA, with CS_NEXT_VERSION the major's own, which is the API the binding is written
    for); the Python tools' binding is pip's package of it, as its metadata says (the binding's own
    `capstone.__version__` is numbers written into its source, which 5.0.9 left at 5.0.7); the Rust
    build script holds Linux's to it (`const CAPSTONE`); the C++ asserts it of the headers
    (capstone_abi.h); continuous integration installs it, on Linux and on macOS; and the README,
    AGENTS.md, docs/building.md and the licence screen say it.
    """
    print("\ncapstone is one release everywhere")
    header = (root / "third_party/capstone/include/capstone/capstone.h")
    said = dict(re.findall(r"(?m)^#define (CS_API_MAJOR|CS_API_MINOR|CS_NEXT_VERSION|CS_VERSION_EXTRA) (\d+)$",
                           header.read_text())) if header.exists() else {}
    headers = f"{said.get('CS_API_MAJOR')}.{said.get('CS_API_MINOR')}.{said.get('CS_VERSION_EXTRA')}"
    try:
        pip = importlib.metadata.version("capstone")
    except importlib.metadata.PackageNotFoundError:
        pip = "not installed"
    build_rs = (root / "rust/crates/ios32-lower/build.rs").read_text()
    abi = (root / "core/src/lower/capstone_abi.h").read_text()
    ci = (root / ".github/workflows/tests.yml").read_text()
    notes = {n: (root / n).read_text() for n in ("README.md", "AGENTS.md", "docs/building.md")}
    manifest = (root / "licenses/licenses.toml").read_text()
    places = {
        "the submodule's headers": headers,
        "...whose CS_NEXT_VERSION is its major": said.get("CS_NEXT_VERSION") == said.get("CS_API_MAJOR"),
        "pip's capstone": pip,
        "build.rs": re.findall(r'(?m)^const CAPSTONE: &str = "([^"]+)";$', build_rs),
        "capstone_abi.h": re.findall(r"CS_VERSION_MAJOR == (\d+) && CS_VERSION_MINOR == (\d+) && "
                                     r"CS_VERSION_EXTRA == (\d+)", abi),
        "the workflow's two pip installs": re.findall(r"pip install capstone==(\S+)", ci),
        "the notes": {n: sorted(set(re.findall(r"(?i)capstone(?:`? module,|`|==| )\s*(\d+\.\d+\.\d+)", text)))
                      for n, text in notes.items()},
        "licenses.toml": re.findall(r'(?m)^id = "capstone"\nname = "Capstone"\nversion = "([^"]+)"$', manifest),
    }
    release = CAPSTONE_RELEASE
    check(f"each says {release}, the release the submodule is checked out at",
          places,
          {"the submodule's headers": release, "...whose CS_NEXT_VERSION is its major": True,
           "pip's capstone": release, "build.rs": [release],
           "capstone_abi.h": [tuple(release.split("."))],
           "the workflow's two pip installs": [release, release], "the notes": dict.fromkeys(notes, [release]),
           "licenses.toml": [release]})
    check("...and Linux's build script asks pip's metadata for it, not the binding's own word",
          ("print(importlib.metadata.version('capstone'))" in build_rs, "print(capstone.__version__)" in build_rs),
          (True, False))


@tier("anywhere")
def check_capstone_is_one_release_everywhere() -> None:
    _capstone_is_one_release_everywhere()


def _filled_in(template: str, values: dict[str, str]) -> str:
    """A configure template with each @NAME@ of `values` put in."""
    for name, value in values.items():
        template = template.replace(f"@{name}@", value)
    return template


def _the_libffi_headers_are_its_templates_filled_in(root: Path = ROOT) -> None:
    """third_party/libffi-config is what libffi's configure would make for an arm64 Apple system, of the submodule's own templates.

    The release's tag has no configure and none of what it makes, and the library is built without
    it, so the three headers configure makes are kept by hand: ffi.h, its template
    include/ffi.h.in with six values put in; fficonfig.h, every template configure.ac defines
    answered for arm64 Apple systems; and ffitarget.h, which configure copies from src/aarch64 and
    which here includes that file. Each says why at its head. Held here to the submodule, so that a
    new release whose templates moved fails until the headers are made again: ffi.h is the template
    filled in with what configure.ac and configure.host say for aarch64-apple, below its own head
    comment and nothing else; fficonfig.h answers every name configure.ac defines or tests for,
    closures come from a trampoline table and nothing else, and its version is configure.ac's.
    """
    print("\nthe libffi headers are its templates filled in")
    config = root / "third_party/libffi-config"
    libffi = root / "third_party/libffi"
    configure = (libffi / "configure.ac").read_text() if (libffi / "configure.ac").exists() else ""
    host = (libffi / "configure.host").read_text() if (libffi / "configure.host").exists() else ""
    version = (re.findall(r"AC_INIT\(\[libffi\],\[([^\]]+)\]", configure) or [""])[0]
    numbers = [int(n) for n in re.findall(r"\d+", version)[:3]] or [0, 0, 0]
    target = re.search(r"\n  aarch64\*-\*-\*\)\n\tTARGET=(\w+);", host)
    table = re.search(r"\*arm\*-apple-\* \| aarch64-apple-\*\)\n\s+FFI_EXEC_TRAMPOLINE_TABLE=1\n", configure)
    check("configure.ac and configure.host say for aarch64-apple: AARCH64, a trampoline table, and the "
          "release's version",
          (version, target[1] if target else None, table is not None), (LIBFFI_RELEASE, "AARCH64", True))
    values = {"VERSION": version, "TARGET": "AARCH64", "HAVE_LONG_DOUBLE": "0", "FFI_EXEC_TRAMPOLINE_TABLE": "1",
              "FFI_VERSION_STRING": version,
              "FFI_VERSION_NUMBER": str(numbers[0] * 10000 + numbers[1] * 100 + numbers[2])}
    ffi_h = (config / "ffi.h").read_text() if (config / "ffi.h").exists() else ""
    template = (libffi / "include/ffi.h.in").read_text() if (libffi / "include/ffi.h.in").exists() else ""
    start = ffi_h.find(template[:template.find("\n") + 1]) if template else -1
    head = ffi_h[:start] if start > 0 else ""
    check("ffi.h is the submodule's include/ffi.h.in with configure's six values in, below a head comment "
          "that names each",
          (start > 0 and ffi_h[start:] == _filled_in(template, values),
           head.startswith("/*") and head.rstrip().endswith("*/") and head.count("*/") == 1,
           [name for name in values if f"@{name}@" not in head], "@" in ffi_h[start:] if start > 0 else True),
          (True, True, [], False))
    check("...and ffitarget.h is the submodule's src/aarch64/ffitarget.h, included",
          re.findall(r'(?m)^#include "([^"]+)"$', (config / "ffitarget.h").read_text())
          if (config / "ffitarget.h").exists() else [], ["../libffi/src/aarch64/ffitarget.h"])
    fficonfig = (config / "fficonfig.h").read_text() if (config / "fficonfig.h").exists() else ""
    names = set(re.findall(r"AC_DEFINE\(\[?(\w+)", configure))
    for funcs in re.findall(r"AC_CHECK_FUNCS\(\[?([\w ]+)\]?\)", configure):
        names |= {"HAVE_" + f.upper() for f in funcs.split()}
    for headers in re.findall(r"AC_CHECK_HEADERS\(\[?([\w/. ]+)\]?\)", configure):
        names |= {"HAVE_" + re.sub(r"[/.]", "_", h).upper() for h in headers.split()}
    for typ in re.findall(r"AC_CHECK_SIZEOF\(\[?([\w ]+)\]?\)", configure):
        names.add("SIZEOF_" + typ.strip().replace(" ", "_").upper())
    answered = set(re.findall(r"(?m)^(?:/\* )?#\s*(?:define|undef)\s+(\w+)", fficonfig))
    check("fficonfig.h answers every name configure.ac defines or tests for",
          (len(names) > 25, sorted(names - answered)), (True, []))
    defined = dict(re.findall(r"(?m)^#define (\w+) (.+)$", fficonfig))
    check("...a closure is a slot of a trampoline table and of nothing else, and the version is configure.ac's",
          ({k: defined.get(k) for k in ("FFI_EXEC_TRAMPOLINE_TABLE", "FFI_EXEC_STATIC_TRAMP", "FFI_MMAP_EXEC_WRIT",
                                        "PACKAGE_VERSION", "VERSION", "SYMBOL_UNDERSCORE")}),
          {"FFI_EXEC_TRAMPOLINE_TABLE": "1", "FFI_EXEC_STATIC_TRAMP": None, "FFI_MMAP_EXEC_WRIT": None,
           "PACKAGE_VERSION": f'"{version}"', "VERSION": f'"{version}"', "SYMBOL_UNDERSCORE": "1"})
    manifest = (root / "licenses/licenses.toml").read_text()
    check("...and the licence screen says the same release",
          re.findall(r'(?m)^id = "libffi"\nname = "libffi"\nversion = "([^"]+)"$', manifest), [LIBFFI_RELEASE])


# A closure and a call through the libffi built for the Mac: what the bridge does with it, in one program.


@tier("anywhere")
def check_the_libffi_headers_are_its_templates_filled_in() -> None:
    _the_libffi_headers_are_its_templates_filled_in()
_CLOSURE = r"""
#include <ffi.h>
#include <stdio.h>

static int mul(int a, int b) { return a * b; }

static void add(ffi_cif* cif, void* ret, void** args, void* user) {
    (void)cif;
    *(ffi_arg*)ret = *(int*)args[0] + *(int*)args[1] + *(int*)user;
}

int main(void) {
    ffi_cif cif;
    ffi_type* types[2] = {&ffi_type_sint, &ffi_type_sint};
    if (ffi_prep_cif(&cif, FFI_DEFAULT_ABI, 2, &ffi_type_sint, types) != FFI_OK) return 1;
    int a = 6, b = 7;
    void* values[2] = {&a, &b};
    ffi_arg product = 0;
    ffi_call(&cif, (void (*)(void))mul, &product, values);
    void* code = NULL;
    ffi_closure* closure = ffi_closure_alloc(sizeof(ffi_closure), &code);
    int bias = 100;
    if (!closure || ffi_prep_closure_loc(closure, &cif, add, &bias, code) != FFI_OK) return 2;
    int (*sum)(int, int) = (int (*)(int, int))code;
    printf("%s call %d closure %d table %d apart %d\n", ffi_get_version(), (int)product, sum(2, 3),
           closure->trampoline_table != NULL, (void*)closure != code);
    ffi_closure_free(closure);
    return 0;
}
"""


def _build_version(lib: Path) -> list[tuple[str, str]]:
    """The platform and minimum OS of every object of a static library, as otool reads them, once each."""
    r = subprocess.run(["otool", "-l", str(lib)], capture_output=True, text=True)
    return sorted(set(re.findall(r"cmd LC_BUILD_VERSION\n\s+cmdsize \d+\n\s+platform (\d+)\n\s+minos (\S+)",
                                 r.stdout)))


def _capstone_and_libffi_are_built_for_each_sdk(root: Path = ROOT) -> None:
    """`make third-party` builds capstone and libffi for the Mac, the simulator and a device, and libffi's closures come from a trampoline table.

    The Makefile builds each from its submodule into build/third_party/<SDK>/ -- macos for m32run, the
    check tools and the Rust side's tests, iphoneos and iphonesimulator for the app -- at the
    deployment target of what links it: macOS 26.0, and the project's IPHONEOS_DEPLOYMENT_TARGET. capstone
    is the files capstone's own Makefile compiles for ARM alone; libffi is built with
    FFI_EXEC_TRAMPOLINE_TABLE, so that a closure is a slot of a page of trampolines that is the
    library's own text and a device makes one without the right to map code: every slice defines that
    page, and the closures' object uses it. m32run links both from there, and libffi from nowhere
    else -- not the SDK's. And on the Mac the library calls a function and makes a closure that runs,
    whose code is not the closure's own memory.
    """
    print("\ncapstone and libffi are built for each SDK")
    r = subprocess.run(["make", "-s", "third-party"], cwd=root, capture_output=True, text=True, timeout=900)
    # What the compilers said: a warning or an error of the sources' is the check's business, and a note of
    # the Makefile's own about the machine it runs on (which python3 it found) is not.
    said = [line for line in r.stderr.splitlines() if re.search(r"\b(?:warning|error):", line)]
    check("make third-party builds the six libraries, and the compilers say nothing", (r.returncode, said[:5]), (0, []))
    out = root / "build/third_party"
    project = (root / "ios32.xcodeproj/project.pbxproj").read_text()
    deployment = sorted(set(re.findall(r"IPHONEOS_DEPLOYMENT_TARGET = ([\d.]+);", project)))
    want_os = {"macos": [("1", "26.0")], "iphoneos": [("2", deployment[0] if deployment else "?")],
               "iphonesimulator": [("7", deployment[0] if deployment else "?")]}
    check("...each for its platform, at macOS 26.0 and the project's one deployment target for iOS",
          ({sdk: [_build_version(out / sdk / f"lib{name}.a") for name in ("capstone", "ffi")] for sdk in want_os},
           deployment),
          ({sdk: [v, v] for sdk, v in want_os.items()}, ["16.0"]))
    members = {sdk: {name: subprocess.run(["ar", "-t", str(out / sdk / f"lib{name}.a")], capture_output=True,
                                          text=True).stdout.split()
                     for name in ("capstone", "ffi")} for sdk in want_os}
    check("...capstone of its core and its ARM part alone, libffi of the sources Makefile.am names for aarch64",
          members, {sdk: {"capstone": ["__.SYMDEF", "SORTED", "cs.o", "utils.o", "SStream.o", "MCInstrDesc.o",
                                       "MCRegisterInfo.o", "MCInst.o", "Mapping.o", "ARMDisassembler.o",
                                       "ARMInstPrinter.o", "ARMMapping.o", "ARMModule.o"],
                          "ffi": ["__.SYMDEF", "SORTED", "prep_cif.o", "types.o", "raw_api.o", "java_raw_api.o",
                                  "closures.o", "tramp.o", "ffi.o", "sysv.o"]} for sdk in want_os})
    table = {}
    for sdk in want_os:
        nm = subprocess.run(["nm", "-A", str(out / sdk / "libffi.a")], capture_output=True, text=True).stdout
        table[sdk] = (re.findall(r"\.a:(\w+\.o): [0-9a-f]+ T _ffi_closure_trampoline_table_page$", nm, re.M),
                      re.findall(r"\.a:(\w+\.o):\s+U _ffi_closure_trampoline_table_page$", nm, re.M))
    check("...and every libffi has the trampoline table's page, which its closures use",
          table, {sdk: (["sysv.o"], ["closures.o"]) for sdk in want_os})
    if not M32RUN.exists():
        print("  \033[33mskip\033[0m no m32run")
        return
    linked = subprocess.run(["otool", "-L", str(M32RUN)], capture_output=True, text=True).stdout
    nm = subprocess.run(["nm", str(M32RUN)], capture_output=True, text=True).stdout
    check("m32run carries both, and links no libffi of the system's",
          ([s for s in ("_cs_disasm", "_ffi_call", "_ffi_closure_trampoline_table_page")
            if not re.search(r"(?m)^[0-9a-f]+ [Tt] " + s + "$", nm)], "libffi" in linked), ([], False))
    with tempfile.TemporaryDirectory() as tmp:
        source, exe = Path(tmp) / "closure.c", Path(tmp) / "closure"
        source.write_text(_CLOSURE)
        built = subprocess.run(["xcrun", "--sdk", "macosx", "clang", "-target", "arm64-apple-macos26.0", "-Wall",
                                f"-I{root / 'third_party/libffi-config'}", "-o", str(exe), str(source),
                                str(out / "macos/libffi.a")], capture_output=True, text=True, timeout=300)
        ran = subprocess.run([str(exe)], capture_output=True, text=True, timeout=60) if built.returncode == 0 \
            else None
    check("...and on the Mac it calls a function and makes a closure from the table, apart from its code",
          (built.stderr.strip(), ran.returncode if ran else None, ran.stdout.strip() if ran else None),
          ("", 0, f"{LIBFFI_RELEASE} call 42 closure 105 table 1 apart 1"))


@tier("mac")
def check_capstone_and_libffi_are_built_for_each_sdk() -> None:
    _capstone_and_libffi_are_built_for_each_sdk()
