# The licences the app lists

Settings > Licenses lists the app's own licence and that of every part someone
else wrote. The list is generated. `licenses/licenses.toml` has an entry for the
app's own licence, first -- `LICENSE-APPSTORE.md`, `TRADEMARKS.md` and
`LICENSE`, shown in that order -- and one for every part of the app someone else
wrote -- capstone and libffi, the submodules under `third_party/`, the libxml2
the bundle ships as guest code, each crate of `rust/Cargo.lock` that is not the
workspace's, and the Rust standard library, which `libios32_core.a` carries --
with its version, the licence it is used under (for one offered under a choice,
the one that asks least of an app that ships it compiled, and why), what the app
does with it and where its text is read from.

`tools/licenses.py` copies each text into `licenses/<id>.txt` and writes them
all into `ios32/LicenseTexts.swift`, which the app compiles as it is: the
project's `ios32` folder is synchronised with the file system, so nothing in the
project names the file. The libraries and frameworks the project links from the
SDK are iOS's own and need no notice; the manifest lists them too, so that a new
one is looked at.

## The Rust standard library's notices

The standard library's notices are the toolchain's, kept as text in
`licenses/sources/rust-std/` -- 1.4 MB, 141 crates, most of it the same licences
again -- and the tool narrows and condenses them. Of the crates, it keeps those
the app carries: the ones std depends on in the library's own `Cargo.lock` that
the toolchain's standard library for `aarch64-apple-ios` and `-sim` has, at the
versions that lock pins (ten, in 1.100.1, where the notices also list the tools
that make the library's source, clap and regex, and other targets' crates,
SGX's, UEFI's, wasm's). The few the notices leave out -- addr2line, object,
miniz_oxide and what they use, the crates std's backtraces are read with -- are
given from the toolchain's own copy of their source, and every crate of that
standard library that std does not depend on is named in the manifest with why
the app does not carry it, so that one a new toolchain brings stops the tool.
Then each notice keeps its own lines, and a licence's standard text is printed
once: some 36 KB. The library's own terms and its in-tree files' are kept whole,
with the texts of the licences those files are under.

## libxml2's notices

libxml2's `Copyright` file covers every file but those with a notice of their
own; the head comments of the ones the guest library is built from (dict.c,
hash.c and list.c) are copied from the release into `licenses/sources/libxml2/`
and shown after it.

## Adding or updating a dependency

When a dependency is added or updated -- a crate, a folder under `third_party/`,
a library in `ios32/GuestLibraries/`, a library or framework in the project's
link flags:

```bash
python3.14 tools/licenses.py           # what has no entry or is stale; exit 1 if anything is
$EDITOR licenses/licenses.toml         # an entry for anything new: the file's head says what one has
python3.14 tools/licenses.py --write   # copy the texts again and write ios32/LicenseTexts.swift
```

A crate's text is read from cargo's own copy of it (`~/.cargo/registry/src`),
which a build of the Rust core fetches, so run `make` (or build the app) after
changing `Cargo.lock` and before the tool; it fetches nothing itself. It needs
Python 3.11 or later, for `tomllib`. The suite fails while anything is stale
(`check_the_licenses_cover_what_the_app_is_made_of`), and while `LICENSE` is not
the GPL's text as the FSF publishes it, which is never edited (the tool holds it
to its MD5).

## Moving to another Rust

The standard library's notices are a release's. `rust-toolchain.toml` names that
release, not a channel that moves by itself, and the tool asks `rustc --version`
-- without letting rustup install anything -- and says when
`licenses/sources/rust-std/rustc-version.txt` is another release's; where there
is no rustc to ask, that one question is skipped. To move to another, name it
there and copy the notices again from the toolchain,
`$(rustc --print sysroot)/share/doc/rust/`, and set the entry's `version`:
`COPYRIGHT-library.html` as plain text into `COPYRIGHT-library.txt`,
`licenses/MIT.txt`, `Unicode-3.0.txt`, `LLVM-exception.txt` and
`BSD-2-Clause.txt` beside it, and `rustc --version` into `rustc-version.txt`,
then `--write`. The narrowing reads the toolchain itself, as
`rustc --print sysroot` names it: the standard library under `lib/rustlib/<target>/lib/` for
each target the entry's `std_for` names, and the library's `Cargo.lock` and
vendored crates under `lib/rustlib/src/rust/library/`, which the `rust-src`
component `rust-toolchain.toml` names puts there. Without them, or with a crate
there that std does not depend on and the entry's `std_unlinked` does not name,
the tool says what is missing and makes nothing. The text has to keep the layout
the copy in the tree has -- the HTML's text, each notice's file name a line of
its own indented sixteen spaces, as a converter such as `textutil -convert txt`
gives it (the copy in the tree was converted outside the repository, by a tool
it does not record) -- and the tool says so when it finds no crate or no notice
in it.
